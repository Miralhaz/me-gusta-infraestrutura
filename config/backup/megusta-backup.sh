#!/bin/bash
# =============================================================================
# MeGusta - Backup do MySQL (full mensal + incremental semanal via binlog)
# Executado por cron no bastion-a, como root.
# =============================================================================
# Uso: megusta-backup.sh --mode full|--mode incremental
# Saida: /bckp/db/<modo>/<AAAA-MM-DD>/ e s3://<bucket>/<modo>/<AAAA-MM-DD>/
# Falhas publicam alerta em SNS_TOPIC_ARN (topico megusta-alerts).
# =============================================================================

set -Eeuo pipefail

CONF="${BACKUP_CONF:-/etc/megusta-backup/backup.env}"
[[ -r "$CONF" ]] || { echo "ERRO: configuracao nao encontrada: $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
export GNUPGHOME="${GNUPGHOME:-/etc/megusta-backup/gnupg}"
export TZ=UTC

LOG_FILE="${LOG_FILE:-/var/log/megusta-backup.log}"
RETENCAO_INCREMENTAL="${LOCAL_RETENTION_INCREMENTAL_DAYS:-28}"
RETENCAO_FULL="${LOCAL_RETENTION_FULL_DAYS:-365}"

log()  { printf '%s [backup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

alertar() {
    local assunto="$1" mensagem="$2"
    if [[ -z "${SNS_TOPIC_ARN:-}" ]]; then
        log "AVISO: SNS_TOPIC_ARN nao definido; alerta nao publicado ($assunto)"
        return 0
    fi
    aws sns publish --topic-arn "$SNS_TOPIC_ARN" --subject "$assunto" \
        --message "$mensagem" >/dev/null 2>&1 \
        || log "AVISO: nao foi possivel publicar alerta no SNS ($assunto)"
}

erro() {
    local motivo="$*"
    log "ERRO: $motivo" >&2
    alertar "MeGusta backup FALHOU" \
        "Job de backup falhou em $(hostname) as $(date -u +%Y-%m-%dT%H:%M:%SZ) UTC. Motivo: $motivo. Log: $LOG_FILE"
    exit 1
}
trap 'erro "falha inesperada na linha $LINENO"' ERR

MODE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)         MODE="${2:-}"; shift 2 ;;
        --full)         MODE="full"; shift ;;
        --incremental)  MODE="incremental"; shift ;;
        *)              erro "opcao desconhecida: $1" ;;
    esac
done
[[ "$MODE" == "full" || "$MODE" == "incremental" ]] || erro "use --mode full ou --mode incremental"

log "iniciando mode=$MODE (timezone=$(date +%Z))"
for cmd in docker aws gpg gzip sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || erro "comando ausente: $cmd"
done
aws sts get-caller-identity >/dev/null 2>&1 || erro "credenciais AWS invalidas no bastion"
aws s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || erro "bucket $S3_BUCKET inacessivel"
gpg --list-keys "$GPG_RECIPIENT" >/dev/null 2>&1 || erro "chave publica GPG nao encontrada: $GPG_RECIPIENT"

DISK_USE="$(df -P /bckp | awk 'NR==2 {gsub(/%/, "", $5); print $5}')"
[[ -n "$DISK_USE" && "$DISK_USE" -lt 90 ]] || erro "disco /bckp em ${DISK_USE}%: libere espaco antes do backup"

docker run --rm --network "$DB_NETWORK" -e MYSQL_PWD="$DB_ROOT_PASS" "$DB_CLIENT_IMAGE" \
    mysqladmin -h "$DB_HOST" -u "$DB_ROOT_USER" ping >/dev/null 2>&1 \
    || erro "MySQL em $DB_HOST nao responde"

NOW_UTC="$(date -u +'%Y-%m-%d %H:%M:%S')"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
DAY="$(date -u +%F)"
WORK="/bckp/db/tmp/$TS"
FINAL="/bckp/db/$MODE/$DAY"
mkdir -p "$WORK" "$FINAL" /bckp/logs
trap 'rm -rf "$WORK"' EXIT

if [[ "$MODE" == "full" ]]; then
    log "gerando dump completo (todos os bancos)"
    docker run --rm --network "$DB_NETWORK" \
        -e MYSQL_PWD="$DB_ROOT_PASS" \
        -e DB_HOST="$DB_HOST" \
        -e DB_ROOT_USER="$DB_ROOT_USER" \
        -v "$WORK:/backup" "$DB_CLIENT_IMAGE" \
        bash -lc 'mysqldump -h "$DB_HOST" -u "$DB_ROOT_USER" --all-databases \
            --single-transaction --routines --triggers --events \
            --quick --hex-blob --master-data=2 | gzip > /backup/dump.sql.gz'
    SRC="$WORK/dump.sql.gz"
    NAME="megusta-full_${TS}.sql.gz"
else
    [[ -s "$STATE_FILE" ]] || erro "sem backup anterior em $STATE_FILE: rode --mode full primeiro"
    LAST="$(tr -d '\r\n' < "$STATE_FILE")"
    log "gerando incrementais desde $LAST"
    docker run --rm --network "$DB_NETWORK" -e MYSQL_PWD="$DB_ROOT_PASS" "$DB_CLIENT_IMAGE" \
        mysql -h "$DB_HOST" -u "$DB_ROOT_USER" -e 'FLUSH BINARY LOGS;' >/dev/null

    START="$(date -u -d "$LAST + 1 second" +'%Y-%m-%d %H:%M:%S')"
    docker run --rm --network "$DB_NETWORK" \
        -e MYSQL_PWD="$DB_ROOT_PASS" \
        -e DB_HOST="$DB_HOST" \
        -e DB_ROOT_USER="$DB_ROOT_USER" \
        -e START="$START" \
        -e STOP="$NOW_UTC" \
        -v "$WORK:/backup" "$DB_CLIENT_IMAGE" \
        bash -lc 'mysqlbinlog --read-from-remote-server --protocol=tcp \
            -h "$DB_HOST" -u "$DB_ROOT_USER" \
            --start-datetime="$START" --stop-datetime="$STOP" \
            --result-file=/backup/dump.sql'
    gzip -9 "$WORK/dump.sql"
    SRC="$WORK/dump.sql.gz"
    NAME="megusta-incremental_${TS}.sql.gz"
fi

[[ -s "$SRC" ]] || erro "dump gerado vazio: $SRC"
gzip -t "$SRC" || erro "dump corrompido (gzip -t falhou)"

gpg --batch --yes --trust-model always --encrypt \
    --recipient "$GPG_RECIPIENT" --output "$WORK/${NAME}.gpg" "$SRC"
(cd "$WORK" && sha256sum "${NAME}.gpg" > "${NAME}.gpg.sha256")
(cd "$WORK" && sha256sum --check "${NAME}.gpg.sha256" >/dev/null) || erro "checksum local falhou"

KEY="s3://${S3_BUCKET}/${MODE}/${DAY}/${NAME}"
aws s3 cp "$WORK/${NAME}.gpg" "${KEY}.gpg" --sse AES256 >/dev/null
aws s3 cp "$WORK/${NAME}.gpg.sha256" "${KEY}.gpg.sha256" --sse AES256 >/dev/null

# Confere o objeto que chegou ao S3, não apenas o arquivo local.
mkdir -p "$WORK/verify"
aws s3 cp "${KEY}.gpg" "$WORK/verify/${NAME}.gpg" >/dev/null
aws s3 cp "${KEY}.gpg.sha256" "$WORK/verify/${NAME}.gpg.sha256" >/dev/null
(
    trap - ERR
    cd "$WORK/verify"
    sha256sum --check "${NAME}.gpg.sha256" >/dev/null
) || erro "checksum do objeto no S3 falhou"

mv "$WORK/${NAME}.gpg" "$FINAL/${NAME}.gpg"
mv "$WORK/${NAME}.gpg.sha256" "$FINAL/${NAME}.gpg.sha256"
printf '%s\n' "$NOW_UTC" > "$STATE_FILE"

# Retenção da cópia local (o S3 tem lifecycle próprio; aqui limitamos o EBS do bastion).
limpar_locais() {
    local removidos=0 n
    if [[ -d /bckp/db/incremental ]]; then
        n="$(find /bckp/db/incremental -mindepth 2 -maxdepth 2 -type d -mtime "+${RETENCAO_INCREMENTAL}" -prune | wc -l)"
        removidos=$((removidos + n))
        find /bckp/db/incremental -mindepth 2 -maxdepth 2 -type d -mtime "+${RETENCAO_INCREMENTAL}" -prune \
            -exec rm -rf {} + 2>/dev/null || log "AVISO: falha ao remover incrementais locais antigos"
    fi
    if [[ -d /bckp/db/full ]]; then
        n="$(find /bckp/db/full -mindepth 2 -maxdepth 2 -type d -mtime "+${RETENCAO_FULL}" -prune | wc -l)"
        removidos=$((removidos + n))
        find /bckp/db/full -mindepth 2 -maxdepth 2 -type d -mtime "+${RETENCAO_FULL}" -prune \
            -exec rm -rf {} + 2>/dev/null || log "AVISO: falha ao remover fulls locais antigos"
    fi
    if [[ -d /bckp/db/tmp ]]; then
        find /bckp/db/tmp -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null \
            || log "AVISO: falha ao limpar /bckp/db/tmp"
    fi
    log "retencao local: incrementais ${RETENCAO_INCREMENTAL}d, fulls ${RETENCAO_FULL}d (${removidos} diretorio(s) removido(s))"
}
limpar_locais

log "OK: ${KEY}.gpg"
log "copia local: $FINAL/${NAME}.gpg"
log "tamanho: $(stat -c %s "$FINAL/${NAME}.gpg") bytes"
