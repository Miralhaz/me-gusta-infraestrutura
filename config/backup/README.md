# Backup automatizado do MySQL — MeGusta

Política adotada: **3-2-1** (sem quarta cópia imutável — Object Lock fora do escopo).

| Cópia | Onde | Como é gerada |
|---|---|---|
| Original | `megusta_database_data` em `database-a` | stack Swarm (produção) |
| Cópia local | `/bckp/db/full/<data>/` e `/bckp/db/incremental/<data>/` no bastion-a | mesmo job de backup, antes do upload |
| Cópia off-site | `s3://megusta-backup/full/<data>/` e `/incremental/<data>/` | `aws s3 cp` com SSE-S3 |
| Cópia na estação | `%USERPROFILE%\megusta-backups\` no Windows | `sincronizar-backup-local.ps1`, agendado |

Mídias distintas: volume local do bastion (EBS) e S3. Todo arquivo é cifrado com GPG (RSA-4096) e acompanhado
de `.sha256`; o job valida o checksum **depois** de baixar o objeto do S3, cobrindo corrupção na transferência.

## Escopo, RPO e RTO

- **Escopo**: `mysqldump --all-databases` (inclui `megusta`, usuários, grants e tabelas do sistema). Não inclui
  código das aplicações, `config/` nem uploads — esses já estão versionados no repositório de infraestrutura.
- **RPO**: 7 dias. O full mensal é a base; os incrementais semanais capturam os binlogs desde o backup anterior.
- **RTO alvo**: 30 minutos para o conjunto completo (full + incrementais). Meça no primeiro teste com
  `time megusta-restore.sh ... --apply --yes --check` e ajuste a meta documentada se necessário.
- **Retenção**: S3 — incrementais 28 dias, fulls 365 dias, versões antigas 30 dias (lifecycle gerenciado pelo
  Terraform). Local — os mesmos 28/365 dias aplicados pelo job em `/bckp/db`. Logs do job — 14 dias via
  logrotate.

O MySQL já roda com `log-bin=mysql-bin` e `binlog-format=ROW`. A retenção dos binlogs foi elevada de 7 para 14
dias em `config/docker/config/mysql/custom.cnf` para cobrir o ciclo semanal; **é necessário rebuild da imagem
`megusta-database`** (`./deploy-swarm.sh --rebuild`) para o novo valor entrar em vigor.

## Agendamento

| Job | Cron (UTC, bastion-a) | Conteúdo |
|---|---|---|
| Incremental | `59 23 * * 0` | domingo 23:59 — binlogs desde o último backup bem-sucedido |
| Full | `0 0 1 * *` | dia 01, 00:00 — `mysqldump --all-databases --single-transaction` |
| Verificação | `0 6 * * *` | diária — idade do marcador e do full; alerta SNS se fora do limite |
| Logrotate | diário | `/var/log/megusta-backup.log` com `rotate 14` |
| Copia local (Windows) | diaria `00:30` e diaria `03:00` | `aws s3 sync` + validacao SHA256 (idempotente; 2 gatilhos diarios, compativel com PS 5.1) |

O marcador `/bckp/db/.last_backup` só é atualizado após upload **e** verificação do checksum no S3. Se um job
falhar, o próximo incremental parte do último ponto válido e um alerta é publicado no SNS.

O setup confirma (e ajusta, se necessário) o timezone do bastion para **UTC** e grava `TZ=UTC` no cron. Sem isso
os horários de 23:59/00:00 não corresponderiam aos do bucket e da estação Windows.

## Instalação única (BASTION-A)

Pré-requisitos: credenciais AWS válidas no bastion (`LabInstanceProfile`), bucket
`megusta-backup` existente, tópico SNS `megusta-alerts` criado pelo Terraform e `config/` já copiada
para `/home/ubuntu/config`.

```bash
# LOCAL — renovar credenciais se aws sts falhar
aws configure
aws configure set aws_session_token "<SESSION_TOKEN>"

# BASTION-A — copiar a pasta de backup e instalar
scp -r -i Terraform-full/megusta-key config/backup ubuntu@<BASTION_A_IP>:/home/ubuntu/config/
sudo /home/ubuntu/config/backup/setup-backup.sh
```

O setup cria `/bckp/{app,db,logs}`, o usuário `backup`, a chave GPG, `/etc/megusta-backup/backup.env`, instala
os três scripts em `/usr/local/bin`, o cron em `/etc/cron.d/megusta-backup`, o logrotate em
`/etc/logrotate.d/megusta-backup` e dispara **um full inicial** seguido da verificação. Depois disso não há ação
manual: os crons e a tarefa no Windows cuidam do restante.

A chave privada permanece em `/etc/megusta-backup/backup-private.asc` (modo `600`) no bastion — decisão do
projeto. A pública está em `/etc/megusta-backup/backup-public.asc`.

Terraform: o bucket é *data source*; versionamento, AES256 e lifecycle passam a ser gerenciados por
`Terraform-full/storage.tf`. Rode `tofu apply` uma vez após o bucket existir.

## Cópia automática na máquina local (LOCAL / Windows)

Instalação única, em um PowerShell **como Administrador**, de dentro desta pasta:

```powershell
.\registrar-tarefa-local.ps1
Start-ScheduledTask -TaskName 'MeGusta-Backup-Local'
Get-ScheduledTaskInfo -TaskName 'MeGusta-Backup-Local'
```

A tarefa executa `sincronizar-backup-local.ps1`, que baixa todo o bucket para
`%USERPROFILE%\megusta-backups\` e compara o SHA256 de cada objeto com o `.sha256` correspondente. Para rodar
sem esperar o gatilho:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\sincronizar-backup-local.ps1
```

## Verificação de corrupção (BASTION-A)

O job já verifica local e remotamente. Para conferir um backup específico depois:

```bash
FULL=$(ls -t /bckp/db/full/*/*.gpg | head -1)
INCS=$(ls -t /bckp/db/incremental/*/*.gpg | head -4 | tac)

# valida checksum, descriptografia e gzip; NAO restaura nada
megusta-restore.sh --full "$FULL" $(for f in $INCS; do printf -- '--incr %q ' "$f"; done)
```

Saída esperada: `validacao OK: 1 full + N incrementais` e `modo verificacao: nenhum dado foi restaurado`.
Qualquer divergência de SHA256, falha de descriptografia ou `gzip -t` aborta com `ERRO`.

No Windows, a sincronização imprime `OK: N arquivo(s) com SHA256 validado`. Divergência aborta com
`CORRUPCAO DETECTADA`.

## Teste de restauração e RTO

Em ambiente de teste (nunca no de produção sem janela de manutenção), compare as contagens antes e depois:

```bash
time megusta-restore.sh --full "$FULL" --incr "$INC_MAIS_ANTIGO" --incr "$INC_MAIS_RECENTE" --apply --yes --check
```

O `--check` imprime `contagem de linhas (antes)` e `(depois)` para `usuario`, `fogazza`, `entrada_estoque` e
`saida_estoque`. As contagens precisam ser iguais às do ambiente de origem. O tempo medido no `time` é o RTO
real — registre-o no manual se ficar acima de 30 min.

## Monitoramento e limpeza

```bash
# verificação manual (a mesma do cron diário)
verificar-backup.sh

# idade do ultimo sucesso e do full
stat -c '%y %n' /bckp/db/.last_backup
ls -lt /bckp/db/full/*/*.gpg | head -3

# logs (14 dias)
sudo logrotate -f /etc/logrotate.d/megusta-backup
tail -f /var/log/megusta-backup.log

# confirmar fuso horario
timedatectl
```

`verificar-backup.sh` sai `1` e publica em `megusta-alerts` quando: não há marcador, o último sucesso tem mais de
8 dias ou o full mais recente tem mais de 32 dias. O job de backup publica o mesmo tópico imediatamente em caso
de falha. A limpeza local (28/365 dias) roda ao final de cada backup bem-sucedido; `verificar-backup.sh` também
remove arquivos em `/bckp/logs` com mais de 14 dias.

## Política adotada

3-2-1 apenas: produção + cópia local no bastion + cópia off-site no S3 (a estação Windows mantém uma quarta
cópia por conveniência, mas ela não é a base da política). Não há Object Lock nem cópia offline da chave GPG —
a chave fica no bastion, conforme decidido. Versionamento e retenção de 30 dias das versões antigas reduzem o
risco de sobrescrita, mas não substituem imutabilidade.
