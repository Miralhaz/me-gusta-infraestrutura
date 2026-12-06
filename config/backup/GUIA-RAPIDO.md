# Guia rápido — subir e validar backups (uso pessoal)

Anotações minhas para executar e conferir os backups do MySQL sem precisar reler o manual inteiro.
Os comandos marcados com **LOCAL** rodam no Windows; os demais rodam no **BASTION-A** (`ssh` como `ubuntu`,
depois `sudo su -`).

## Onde cada cópia fica

| Cópia | Caminho |
|---|---|
| Local no bastion | `/bckp/db/full/<AAAA-MM-DD>/` e `/bckp/db/incremental/<AAAA-MM-DD>/` |
| Off-site (S3) | `s3://megusta-backup/full/<AAAA-MM-DD>/` e `/incremental/<AAAA-MM-DD>/` |
| Windows | `%USERPROFILE%\megusta-backups\` |

Cada backup é um par de arquivos: `*.sql.gz.gpg` (dump cifrado com GPG) e `*.sql.gz.gpg.sha256`.

## 1. Subir os backups do jeito normal (o job já faz upload)

O upload para o S3 acontece dentro do próprio job. Para rodar na mão no **BASTION-A**:

```bash
# full (todos os bancos)
megusta-backup.sh --mode full

# incremental (binlogs desde o último backup válido)
megusta-backup.sh --mode incremental
```

Acompanhar:

```bash
tail -f /var/log/megusta-backup.log
```

Saída esperada no fim: `OK: s3://megusta-backup/<modo>/<data>/...gpg`, o caminho da cópia local e o
tamanho em bytes. O marcador `/bckp/db/.last_backup` só é atualizado se o upload **e** a verificação do checksum
no S3 passarem.

Conferir o que chegou no bucket:

```bash
aws s3 ls --recursive s3://megusta-backup/ | tail -20
```

## 2. Subir um arquivo manualmente (quando o `.gpg` já existe)

Use quando eu tiver o arquivo pronto em mãos e quiser colocá-lo no bucket. O prefixo tem que ser
`full/<AAAA-MM-DD>/` ou `incremental/<AAAA-MM-DD>/` — é o que o lifecycle e o restore esperam.

```bash
cd /caminho/onde/esta/o/arquivo

# 1) gerar (ou regerar) o checksum
sha256sum meu-backup.sql.gz.gpg > meu-backup.sql.gz.gpg.sha256

# 2) subir o par com criptografia SSE-S3
aws s3 cp meu-backup.sql.gz.gpg \
  "s3://megusta-backup/full/2026-12-01/meu-backup.sql.gz.gpg" --sse AES256
aws s3 cp meu-backup.sql.gz.gpg.sha256 \
  "s3://megusta-backup/full/2026-12-01/meu-backup.sql.gz.gpg.sha256" --sse AES256
```

Atenção: **não** sobrescreva `/bckp/db/.last_backup` na mão. Se for um full novo e válido, rode
`megusta-restore.sh` para validar antes de qualquer coisa; o incremental seguinte deve partir do último ponto
bom, não de um upload manual não testado.

## 3. Validar se houve corrupção (sem restaurar nada)

### No bastion — o teste principal

```bash
FULL=$(ls -t /bckp/db/full/*/*.gpg | head -1)
INCS=$(ls -t /bckp/db/incremental/*/*.gpg | head -4 | tac)

megusta-restore.sh --full "$FULL" $(for f in $INCS; do printf -- '--incr %q ' "$f"; done)
```

Isso valida, em cada arquivo: `.sha256`, descriptografia com a chave GPG do bastion e `gzip -t`.
Saída esperada: `validacao OK: 1 full + N incrementais` e `modo verificacao: nenhum dado foi restaurado`.

### Conferir o checksum de um arquivo específico

```bash
cd /bckp/db/full/<AAAA-MM-DD>
sha256sum --check meu-backup.sql.gz.gpg.sha256
# esperado: meu-backup.sql.gz.gpg: OK
```

### Conferir o objeto que está no S3 (pega corrupção de transferência)

```bash
TMP=$(mktemp -d)
aws s3 cp "s3://megusta-backup/full/<AAAA-MM-DD>/meu-backup.sql.gz.gpg" "$TMP/"
aws s3 cp "s3://megusta-backup/full/<AAAA-MM-DD>/meu-backup.sql.gz.gpg.sha256" "$TMP/"
cd "$TMP" && sha256sum --check meu-backup.sql.gz.gpg.sha256
```

Se der `FAILED`, o arquivo no bucket está corrompido ou foi sobrescrito: reenvie o par a partir do original
válido, nunca "conserte" o `.sha256`.

### Teste manual de descriptografia e gzip

```bash
gpg --batch --pinentry-mode loopback --passphrase '' \
  --decrypt meu-backup.sql.gz.gpg > /tmp/teste.sql.gz
gzip -t /tmp/teste.sql.gz && echo "gzip OK"
rm -f /tmp/teste.sql.gz
```

### No Windows — cópia local

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\sincronizar-backup-local.ps1
```

Sucesso: `OK: N arquivo(s) com SHA256 validado`. Qualquer divergência aborta com `CORRUPCAO DETECTADA`.

## 4. Teste de restauração de verdade (mede o RTO)

Em ambiente de teste — **não rode `--apply` em produção sem janela de manutenção**:

```bash
time megusta-restore.sh --full "$FULL" \
  --incr "$INC_MAIS_ANTIGO" --incr "$INC_MAIS_RECENTE" \
  --apply --yes --check
```

A ordem dos incrementais é do mais antigo para o mais novo. O `--check` mostra a contagem de linhas de
`usuario`, `fogazza`, `entrada_estoque` e `saida_estoque` antes e depois; as contagens têm que bater com as da
origem. O tempo do `time` é o RTO real.

## 5. Problemas comuns

| Sintoma | O que fazer |
|---|---|
| `credenciais AWS invalidas no bastion` | renovar o token do laboratório; conferir `aws sts get-caller-identity` |
| `bucket ... inacessivel` | conferir o nome/região do bucket e a role `LabInstanceProfile` |
| `checksum do objeto no S3 falhou` | reenviar o par `.gpg`/`.sha256`; o backup não foi marcado como válido |
| `sem backup anterior em /bckp/db/.last_backup` | rodar primeiro `megusta-backup.sh --mode full` |
| `Incremental gerado vazio` | binlogs expiraram; rodar um full e confirmar o rebuild com 14 dias de binlog |
| Alerta `MeGusta backup ATENCAO` | ver `verificar-backup.sh` e `/var/log/megusta-backup.log`; checar idade do `.last_backup` |
| Restore falha na descriptografia | confirmar que a chave privada está em `/etc/megusta-backup/backup-private.asc` |

## 6. Checklist rápido

- [ ] Credenciais AWS válidas (`aws sts get-caller-identity`)
- [ ] `verificar-backup.sh` retorna `OK`
- [ ] `aws s3 ls --recursive s3://megusta-backup/` mostra o backup mais recente
- [ ] `megusta-restore.sh` (sem `--apply`) terminou com `validacao OK`
- [ ] `sha256sum --check` do arquivo local e do objeto baixado do S3 deu `OK`
- [ ] Cópia Windows terminou com `OK: N arquivo(s) com SHA256 validado`
- [ ] Restauração de teste com `--check` e contagens iguais; RTO anotado
