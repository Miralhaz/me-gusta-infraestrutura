#!/bin/bash
# =============================================================================
# MeGusta - Instalacao unica do backup no bastion-a (executar como root)
# =============================================================================
# Uso (no bastion-a): sudo /home/ubuntu/config/backup/setup-backup.sh
# Cria diretorios, chave GPG, configuracao, scripts, cron, logrotate e executa
# um full inicial. Alertas de falha/idade usam o topico SNS megusta-alerts.
# =============================================================================

set -Eeuo pipefail

log()  { printf '%s [setup-backup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
erro() { log "ERRO: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || erro "execute como root (sudo)"

SRC="$(cd "$(dirname "$0")" && pwd)"
COMPOSE="/home/ubuntu/config/docker/docker-compose.yml"
CONF_DIR="/etc/megusta-backup"
GNUPGHOME="$CONF_DIR/gnupg"
GPG_UID="MeGusta Backup <backup@megusta.local>"

for cmd in docker aws gpg install sha256sum logrotate; do
    command -v "$cmd" >/dev/null 2>&1 || erro "comando ausente: $cmd"
done
[[ -f "$COMPOSE" ]] || erro "compose nao encontrado: $COMPOSE"

log "conferindo timezone do bastion (crons e S3 usam UTC)"
if command -v timedatectl >/dev/null 2>&1; then
    TZ_ATUAL="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    log "timezone atual: ${TZ_ATUAL:-desconhecido}"
    if [[ -n "$TZ_ATUAL" && "$TZ_ATUAL" != "UTC" && "$TZ_ATUAL" != "Etc/UTC" ]]; then
        timedatectl set-timezone UTC >/dev/null 2>&1 \
            && log "timezone ajustado para UTC" \
            || log "AVISO: ajuste manualmente com: sudo timedatectl set-timezone UTC"
    fi
else
    log "AVISO: timedatectl ausente; confirme que o relogio do bastion esta em UTC"
fi

log "preparando diretorios"
mkdir -p /bckp/app /bckp/db /bckp/logs "$GNUPGHOME"
id -u backup >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d /bckp backup
chown -R backup:backup /bckp
chmod -R 750 /bckp
chmod 700 "$GNUPGHOME"
export GNUPGHOME

log "gerando/verificando par de chaves GPG RSA-4096"
gerar_chave_gpg() {
    gpg --batch --pinentry-mode loopback --generate-key <<'GPGEOF'
%no-protection
Key-Type: RSA
Key-Length: 4096
Key-Usage: sign,cert
Subkey-Type: RSA
Subkey-Length: 4096
Subkey-Usage: encrypt
Name-Real: MeGusta Backup
Name-Email: backup@megusta.local
Expire-Date: 0
%commit
GPGEOF
}
if ! gpg --list-secret-keys "$GPG_UID" >/dev/null 2>&1; then
    gerar_chave_gpg
fi
KEYID="$(gpg --list-secret-keys --with-colons "$GPG_UID" | awk -F: '$1=="fpr" {print $10; exit}')"
[[ -n "$KEYID" ]] || erro "nao foi possivel obter a fingerprint da chave"
# Confirma que a chave consegue cifrar (detecta chave quebrada de execucao anterior)
if ! printf ok | gpg --batch --yes --trust-model always --encrypt --recipient "$KEYID" --armor -o /dev/null >/dev/null 2>&1; then
    log "chave existente inutilizavel para cifragem; recriando"
    gpg --batch --yes --delete-secret-and-public-keys "$KEYID" || true
    gerar_chave_gpg
    KEYID="$(gpg --list-secret-keys --with-colons "$GPG_UID" | awk -F: '$1=="fpr" {print $10; exit}')"
    [[ -n "$KEYID" ]] || erro "nao foi possivel obter a fingerprint da chave apos recriar"
fi
gpg --batch --yes --armor --export "$KEYID" > "$CONF_DIR/backup-public.asc"
gpg --batch --yes --pinentry-mode loopback --passphrase '' --armor \
    --export-secret-keys "$KEYID" > "$CONF_DIR/backup-private.asc"
chmod 644 "$CONF_DIR/backup-public.asc"
chmod 600 "$CONF_DIR/backup-private.asc"

DB_ROOT_PASS="$(sed -n 's/.*MYSQL_ROOT_PASSWORD=\([^ ]*\).*/\1/p' "$COMPOSE" | head -1)"
[[ -n "$DB_ROOT_PASS" ]] || erro "nao foi possivel ler MYSQL_ROOT_PASSWORD do compose"

if [[ -z "${SNS_TOPIC_ARN:-}" ]]; then
    ACC="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
    REG="${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null || true)}}"
    REG="${REG:-us-east-1}"
    if [[ -n "$ACC" && "$ACC" != "None" ]]; then
        SNS_TOPIC_ARN="arn:aws:sns:${REG}:${ACC}:megusta-alerts"
    fi
fi

log "gravando $CONF_DIR/backup.env"
cat > "$CONF_DIR/backup.env" <<EOF
S3_BUCKET=megusta-backup
DB_HOST=database
DB_NETWORK=megusta-net
DB_ROOT_USER=root
DB_ROOT_PASS=${DB_ROOT_PASS}
DB_NAME=megusta
DB_CLIENT_IMAGE=mysql:8.0
STATE_FILE=/bckp/db/.last_backup
GPG_RECIPIENT=${KEYID}
GNUPGHOME=${GNUPGHOME}
SNS_TOPIC_ARN=${SNS_TOPIC_ARN:-}
LOG_FILE=/var/log/megusta-backup.log
LOCAL_RETENTION_INCREMENTAL_DAYS=28
LOCAL_RETENTION_FULL_DAYS=365
MAX_IDADE_BACKUP_DIAS=8
MAX_IDADE_FULL_DIAS=32
LOG_RETENCAO_DIAS=14
EOF
chmod 600 "$CONF_DIR/backup.env"

log "instalando scripts em /usr/local/bin"
install -m 750 "$SRC/megusta-backup.sh"   /usr/local/bin/megusta-backup.sh
install -m 750 "$SRC/megusta-restore.sh"  /usr/local/bin/megusta-restore.sh
install -m 750 "$SRC/verificar-backup.sh" /usr/local/bin/verificar-backup.sh

log "instalando rotacao de log em /etc/logrotate.d/megusta-backup (14 dias)"
install -m 644 "$SRC/megusta-backup.logrotate" /etc/logrotate.d/megusta-backup

log "instalando crontab em /etc/cron.d/megusta-backup"
cat > /etc/cron.d/megusta-backup <<'EOF'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
TZ=UTC
# Incremental: todo domingo as 23:59 (UTC)
59 23 * * 0 root /usr/local/bin/megusta-backup.sh --mode incremental >> /var/log/megusta-backup.log 2>&1
# Full: dia 01 de cada mes, as 00:00 (UTC)
0 0 1 * * root /usr/local/bin/megusta-backup.sh --mode full >> /var/log/megusta-backup.log 2>&1
# Idade/falha do backup: todos os dias as 06:00 (UTC)
0 6 * * * root /usr/local/bin/verificar-backup.sh >> /var/log/megusta-backup.log 2>&1
EOF
chmod 644 /etc/cron.d/megusta-backup

log "executando backup full inicial (baseline)"
/usr/local/bin/megusta-backup.sh --mode full
/usr/local/bin/verificar-backup.sh

log "instalacao concluida"
log "chave publica:  $CONF_DIR/backup-public.asc"
log "chave privada:  $CONF_DIR/backup-private.asc (chmod 600, mantida no bastion)"
log "fingerprint:    $KEYID"
log "topico SNS:     ${SNS_TOPIC_ARN:-nao resolvido (alerta desativado)}"
log "cron:           /etc/cron.d/megusta-backup"
log "log:            /var/log/megusta-backup.log (logrotate: 14 dias)"
log "validar:        megusta-restore.sh --full \$(ls -t /bckp/db/full/*/*.gpg | head -1)"
