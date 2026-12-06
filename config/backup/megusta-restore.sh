#!/bin/bash
# =============================================================================
# MeGusta - Validacao e restauracao de backup do MySQL
# =============================================================================
# Uso:
#   megusta-restore.sh --full <full.sql.gz.gpg> [--incr <inc.sql.gz.gpg> ...]
#   megusta-restore.sh --full <...> [--incr <...>] --apply --yes --check
# Sem --apply, o script apenas valida checksum, descriptografia e integridade.
# --check imprime a contagem de linhas das tabelas principais antes/apos aplicar.
# =============================================================================

set -Eeuo pipefail

CONF="${BACKUP_CONF:-/etc/megusta-backup/backup.env}"
[[ -r "$CONF" ]] || { echo "ERRO: configuracao nao encontrada: $CONF" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONF"
export GNUPGHOME="${GNUPGHOME:-/etc/megusta-backup/gnupg}"

log()  { printf '%s [restore] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
erro() { log "ERRO: $*" >&2; exit 1; }

FULL=""
INCREMENTAIS=()
APPLY=false
CONFIRM=false
CHECK=false
DB_NAME="${DB_NAME:-megusta}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --full)       FULL="${2:-}"; shift 2 ;;
        --incr)       INCREMENTAIS+=("${2:-}"); shift 2 ;;
        --apply)      APPLY=true; shift ;;
        --yes)        CONFIRM=true; shift ;;
        --check)      CHECK=true; shift ;;
        *)            erro "opcao desconhecida: $1" ;;
    esac
done
[[ -n "$FULL" ]] || erro "informe --full <arquivo.gpg>"

TMP="$(mktemp -d /bckp/db/tmp/restore.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

validar() {
    local enc="$1" base saida dir esperado real
    base="$(basename "$enc" .gpg)"
    [[ -f "$enc" ]] || erro "arquivo nao encontrado: $enc"
    if [[ -f "${enc}.sha256" ]]; then
        dir="$(dirname "$enc")"
        esperado="$(awk '{print $1; exit}' "${enc}.sha256")"
        real="$(cd "$dir" && sha256sum "$(basename "$enc")" | awk '{print $1}')"
        [[ "$esperado" == "$real" ]] || erro "checksum falhou: $enc"
    else
        log "AVISO: sem arquivo .sha256 para $enc"
    fi
    saida="$TMP/$base"
    gpg --batch --yes --pinentry-mode loopback --passphrase '' --decrypt "$enc" > "$saida" \
        || erro "descriptografia falhou: $enc"
    [[ -s "$saida" ]] || erro "arquivo descriptografado vazio: $enc"
    gzip -t "$saida" || erro "gzip -t falhou: $enc"
    printf '%s\n' "$saida"
}

contar_linhas() {
    local fase="$1"
    log "contagem de linhas (${fase}) em ${DB_HOST}/${DB_NAME}:"
    docker run --rm --network "$DB_NETWORK" \
        -e MYSQL_PWD="$DB_ROOT_PASS" \
        "$DB_CLIENT_IMAGE" \
        mysql --batch -h "$DB_HOST" -u "$DB_ROOT_USER" \
        -e "SELECT 'usuario' AS tabela, COUNT(*) AS linhas FROM ${DB_NAME}.usuario UNION ALL SELECT 'fogazza', COUNT(*) FROM ${DB_NAME}.fogazza UNION ALL SELECT 'entrada_estoque', COUNT(*) FROM ${DB_NAME}.entrada_estoque UNION ALL SELECT 'saida_estoque', COUNT(*) FROM ${DB_NAME}.saida_estoque;" \
        || erro "nao foi possivel contar linhas (${fase})"
}

FULL_DEC="$(validar "$FULL")"
DECS=("$FULL_DEC")
for f in "${INCREMENTAIS[@]}"; do
    DECS+=("$(validar "$f")")
done
log "validacao OK: 1 full + ${#INCREMENTAIS[@]} incrementais"

if [[ "$CHECK" == true ]]; then
    contar_linhas "antes"
fi

if [[ "$APPLY" != true ]]; then
    log "modo verificacao: nenhum dado foi restaurado"
    exit 0
fi
[[ "$CONFIRM" == true ]] || erro "restauracao exige --apply --yes"

log "restaurando dump completo (isso sobrescreve os bancos)"
docker run --rm --network "$DB_NETWORK" \
    -e MYSQL_PWD="$DB_ROOT_PASS" \
    -e DB_HOST="$DB_HOST" \
    -e DB_ROOT_USER="$DB_ROOT_USER" \
    -v "$TMP:/backup" "$DB_CLIENT_IMAGE" \
    bash -lc 'gzip -dc "/backup/$(basename "$1")" | mysql --binary-mode=1 -h "$DB_HOST" -u "$DB_ROOT_USER"' \
    _ "$(basename "$FULL_DEC")"

for dec in "${DECS[@]:1}"; do
    log "aplicando incremental: $(basename "$dec")"
    docker run --rm --network "$DB_NETWORK" \
        -e MYSQL_PWD="$DB_ROOT_PASS" \
        -e DB_HOST="$DB_HOST" \
        -e DB_ROOT_USER="$DB_ROOT_USER" \
        -v "$TMP:/backup" "$DB_CLIENT_IMAGE" \
        bash -lc 'gzip -dc "/backup/$(basename "$1")" | mysql --binary-mode=1 -h "$DB_HOST" -u "$DB_ROOT_USER"' \
        _ "$(basename "$dec")"
done

if [[ "$CHECK" == true ]]; then
    contar_linhas "depois"
fi
log "restauracao concluida: 1 full + ${#INCREMENTAIS[@]} incrementais"
