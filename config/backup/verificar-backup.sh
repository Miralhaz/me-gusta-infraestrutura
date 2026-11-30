#!/bin/bash
# =============================================================================
# MeGusta - Verificação de idade/falha do backup (cron diário no bastion-a)
# =============================================================================
# Uso: verificar-backup.sh
# Sai 0 se os backups estão dentro do limite; sai 1 e publica no SNS caso
# o marcador de último sucesso ou o full mais recente estejam envelhecidos.
# =============================================================================

set -Eeuo pipefail

CONF="${BACKUP_CONF:-/etc/megusta-backup/backup.env}"
[[ -r "$CONF" ]] || { echo "ERRO: configuracao nao encontrada: $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
export TZ=UTC

STATE_FILE="${STATE_FILE:-/bckp/db/.last_backup}"
LOG_FILE="${LOG_FILE:-/var/log/megusta-backup.log}"
MAX_IDADE_BACKUP="${MAX_IDADE_BACKUP_DIAS:-8}"
MAX_IDADE_FULL="${MAX_IDADE_FULL_DIAS:-32}"
LOG_RETENCAO_DIAS="${LOG_RETENCAO_DIAS:-14}"

log()  { printf '%s [verificar-backup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

alertar() {
    local mensagem="$1"
    if [[ -z "${SNS_TOPIC_ARN:-}" ]]; then
        log "AVISO: SNS_TOPIC_ARN nao definido; alerta nao publicado"
        return 0
    fi
    aws sns publish --topic-arn "$SNS_TOPIC_ARN" \
        --subject "MeGusta backup ATENCAO" --message "$mensagem" >/dev/null 2>&1 \
        || log "AVISO: nao foi possivel publicar alerta no SNS"
}

idade_dias() {
    local arquivo="$1" agora mtime
    [[ -f "$arquivo" ]] || { printf '%s' '—'; return 0; }
    agora="$(date -u +%s)"
    mtime="$(stat -c %Y "$arquivo")"
    printf '%s' "$(( (agora - mtime) / 86400 ))"
}

PROBLEMAS=()
if [[ ! -f "$STATE_FILE" ]]; then
    PROBLEMAS+=("marcador $STATE_FILE ausente: nenhum backup concluiu com sucesso")
    IDADE="—"
else
    IDADE="$(idade_dias "$STATE_FILE")"
    if (( IDADE > MAX_IDADE_BACKUP )); then
        PROBLEMAS+=("ultimo backup bem-sucedido ha ${IDADE} dias (limite ${MAX_IDADE_BACKUP})")
    fi
fi

ULTIMO_FULL="$(find /bckp/db/full -type f -name '*.gpg' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | head -1 | cut -d' ' -f2- || true)"
if [[ -z "$ULTIMO_FULL" ]]; then
    PROBLEMAS+=("nenhum dump full encontrado em /bckp/db/full")
    IDADE_FULL="—"
else
    IDADE_FULL="$(idade_dias "$ULTIMO_FULL")"
    if [[ "$IDADE_FULL" != "—" && "$IDADE_FULL" -gt "$MAX_IDADE_FULL" ]]; then
        PROBLEMAS+=("full mais recente ha ${IDADE_FULL} dias (limite ${MAX_IDADE_FULL})")
    fi
fi

# Logs antigos do job tambem seguem a retencao de 2 semanas.
if [[ -d /bckp/logs ]]; then
    find /bckp/logs -type f -mtime "+${LOG_RETENCAO_DIAS}" -delete 2>/dev/null \
        || log "AVISO: falha ao limpar /bckp/logs"
fi

if (( ${#PROBLEMAS[@]} > 0 )); then
    MSG="Verificacao de backup em $(hostname) as $(date -u +%Y-%m-%dT%H:%M:%SZ) UTC encontrou problema(s): $(IFS='; '; printf '%s' "${PROBLEMAS[*]}"). Log: $LOG_FILE"
    log "ALERTA: ${PROBLEMAS[*]}"
    alertar "$MSG"
    exit 1
fi

log "OK: ultimo backup ha ${IDADE} dia(s); full mais recente ha ${IDADE_FULL} dia(s); limites ${MAX_IDADE_BACKUP}d/${MAX_IDADE_FULL}d"
