<div class="cover">
  <div class="cover-kicker">Documento técnico · uso interno</div>
  <h1 class="cover-title">Manual de Homologação e Configuração da Infraestrutura</h1>
  <div class="cover-sub">MeGusta · AWS us-east-1 · Docker Swarm · JMeter</div>

  <table class="meta">
    <tr><th>Versão</th><td>1.2</td></tr>
    <tr><th>Data</th><td>28 de novembro de 2026</td></tr>
    <tr><th>Repositório</th><td><code>me-gusta-infraestrutura</code> (branch <code>main</code>)</td></tr>
    <tr><th>Abrangência</th><td>Provisionamento AWS, implantação do stack no Swarm, consumer de e-mail/RabbitMQ, teste de carga, Data Lake (Glue/Athena) e backup do MySQL</td></tr>
    <tr><th>Público</th><td>Administrador de infraestrutura com acesso à conta AWS do projeto</td></tr>
  </table>

  <div class="cover-note">
    <p><strong>Ambiente de referência</strong></p>
    <p>Região <code>us-east-1</code>, VPC <code>10.0.0.0/24</code>, 7 instâncias EC2, 1 Application Load Balancer,
    1 NAT Gateway e stack Docker Swarm <code>megusta</code> com 5 serviços. Os comandos foram validados nesse
    ambiente; nomes de recursos, zonas e faixas de IP são fixos no código Terraform.</p>
  </div>
</div>

# 1. Escopo e convenções

Este manual descreve, na ordem de execução, o caminho completo para colocar o ambiente MeGusta no ar na AWS
do projeto e homologá-lo: provisionamento por OpenTofu, configuração do Docker Swarm, deploy do stack,
verificação do consumer de alertas, teste de carga com JMeter, limpeza dos dados gerados e backup do MySQL.

Não faz parte do escopo: alteração do código das aplicações e alta disponibilidade do broker/banco — o ambiente
usa um broker RabbitMQ único e um MySQL single-instance por decisão de arquitetura. O Data Lake (ETL, Glue e
Athena) é operado na seção 12; o backup na seção 15. Detalhes de schema e divergências de modelagem permanecem
em `config/README-glue-athena.md`.

## 1.1 Convenções

| Marca | Significado |
|---|---|
| **LOCAL** | Estação de trabalho do operador, com o repositório clonado, credenciais AWS e a chave SSH privada |
| **BASTION** | `megusta-prod-us1-bastion-host-a`, sessão como `root` (`sudo su -`) |
| `<...>` | Valor a substituir; vem de um `tofu output`, do console AWS ou da saída do próprio comando |
| Etapa | Bloco sequencial; a ordem entre etapas é obrigatória |

A ordem das etapas 1 a 6 é obrigatória: o deploy do stack (etapa 3) roda antes do join dos nós (etapa 4)
e deixa os serviços em `Pending` até que os labels existam. Isso é esperado, não é falha.

## 1.2 Mapa de arquivos

| Caminho | Conteúdo |
|---|---|
| `Terraform-full/` | Provisionamento AWS (rede, computação, storage, Glue, Lambda, monitoramento) |
| `Terraform-full/terraform.tfvars` | Variáveis do ambiente — **não versionado** |
| `Terraform-full/terraform.tfstate` | Estado do OpenTofu — **não versionado nem descartável** |
| `Terraform-full/megusta-key` | Chave SSH privada das instâncias — **não versionada** |
| `config/` | Scripts de deploy, compose do stack, Dockerfiles, assets e `.env` |
| `config/docker/docker-compose.yml` | Definição dos 5 serviços, redes, volumes e placement |
| `config/.env` | Credenciais SMTP/SES do consumer — **não versionado** |
| `config/loadtest/` | Plano JMeter, scripts de carga, análise e manutenção do banco |

# 2. Arquitetura do ambiente

## 2.1 Topologia

| Nó | Tipo | Subnet | Papel no Swarm | Serviços |
|---|---|---|---|---|
| `megusta-prod-us1-bastion-host-a` | t3.medium | pública (az-a) | manager leader | registry local `:5000`, build das imagens |
| `megusta-prod-us1-bastion-host-b` | t3.medium | pública (az-b) | manager | — |
| `megusta-prod-us1-web-a` | t3.small | privada (az-a) | worker `role=web` | frontend (1 réplica) |
| `megusta-prod-us1-web-b` | t3.small | privada (az-b) | worker `role=web` | frontend (1 réplica) |
| `megusta-prod-us1-backend-a` | t3.medium | privada (az-a) | worker `role=backend` | backend + consumer |
| `megusta-prod-us1-backend-b` | t3.medium | privada (az-b) | worker `role=backend` | backend + consumer |
| `megusta-prod-us1-database-a` | t3.medium | privada (az-a) | worker `role=database` | MySQL (1 réplica) |

O RabbitMQ não tem nó dedicado: sobe 1 réplica em qualquer worker (`node.role == worker`), com volume
próprio. Apenas os bastions têm IP público e recebem SSH da internet; os workers só aceitam SSH a partir
do security group do bastion. Todo tráfego de saída dos nós privados passa pelo NAT Gateway.

## 2.2 Caminho da requisição

```text
navegador / JMeter
      |
      v
ALB  megusta-prod-us1-alb  :80  (target group HTTP :80, health check GET /health a cada 30 s)
      |
      v
nginx do host em web-a / web-b  :80  (user_data)
      |  proxy_pass http://127.0.0.1:8080
      v
container frontend (nginx)  :8080 publicado em modo host
      |  /api/*  ->  http://backend:8080  (rede overlay megusta-net, prefixo /api removido)
      v
backend Spring Boot (2 réplicas)
      |  jdbc:mysql://database:3306/megusta
      v
MySQL (database-a)
```

O `/health` é servido pelo `location /health` do nginx do container frontend; o nginx do host apenas
encaminha toda requisição (`location /`) para `127.0.0.1:8080`. O backend não expõe `/health`. O consumer
não publica porta: consome a fila `megusta.email.alertas` e envia e-mail por SMTP.

## 2.3 Serviços do stack

| Serviço | Réplicas | Placement | Porta | Observação |
|---|---|---|---|---|
| `megusta_frontend` | 2 | `node.labels.role == web` | host `:8080` (container `:80`) | SPA + reverse proxy `/api` |
| `megusta_backend` | 2 | `node.labels.role == backend` | interna `:8080` | publica alertas no RabbitMQ |
| `megusta_consumer` | 2 | `node.labels.role == backend` | — | consome fila e envia e-mail |
| `megusta_database` | 1 | `node.labels.role == database` (worker) | overlay `:3306` | sem porta publicada no host |
| `megusta_rabbitmq` | 1 | `node.role == worker` | overlay `:5672` e `:15672` | broker único |

Rede: `megusta-net` (overlay, `attachable: true`). Volumes: `megusta_rabbitmq_data`, `megusta_rabbitmq_logs`,
`megusta_mysql_data`.

## 2.4 Portas e Security Groups

| Origem | Destino | Porta | Finalidade |
|---|---|---|---|
| `bastion_allowed_cidr` | bastions | 22/TCP | SSH administrativo |
| internet | ALB | 80 e 443/TCP | acesso público |
| internet | web-a / web-b | 80 e 443/TCP | tráfego do ALB |
| SG do bastion | todos os nós | 22/TCP | SSH do operador para os workers |
| SG do web | backends | 8080/TCP | chamadas da API |
| SG do backend | database-a | 3306/TCP | MySQL |
| nós do Swarm (CIDR da VPC) | nós do Swarm | 2377/TCP, 7946/TCP+UDP, 4789/UDP | join, gossip e overlay VXLAN |
| CIDR da VPC | bastion-a | 5000/TCP | registry local de imagens |
| SG do backend (self) | backend | 5672, 5671, 15672, 25672, 4369 | RabbitMQ (AMQP, UI, Erlang) |

O consumer usa a mesma rede overlay do broker; não há regra de security group específica para ele.

## 2.5 Credenciais e arquivos sensíveis

| Item | Onde fica | Observação |
|---|---|---|
| Senha do MySQL | `config/docker/docker-compose.yml` | laboratório: `megusta_admin` / `sptech`, base `megusta` |
| Usuário do RabbitMQ | `config/docker/docker-compose.yml` | `admin` / `admin`, vhost `/` |
| Credenciais SMTP | `config/.env` (permissão `600`) | fora do versionamento; entram no container como `MAIL_*` |
| Chave SSH | `Terraform-full/megusta-key` (permissão `400`) | não versionada; cópia no bastion-a |
| Estado do OpenTofu | `Terraform-full/terraform.tfstate` | sem backend remoto; não descartar |

<div class="warn"><strong>Atenção.</strong> Não há backend remoto de state: o <code>terraform.tfstate</code> é a
única fonte de verdade. Faça backup antes de qualquer apply e nunca o apague para “recomeçar” — sem state, o
destroy deixa recursos órfãos na conta.</div>

# 3. Pré-requisitos

## 3.1 Estação de trabalho

| Ferramenta | Versão mínima | Verificação |
|---|---|---|
| OpenTofu | 1.5 | `tofu version` |
| AWS CLI v2 | 2.x | `aws --version` |
| OpenSSH | 8.x | `ssh -V` |
| Git | 2.x | `git --version` |

As credenciais do laboratório AWS Academy expiram. Renove-as antes de cada sessão de apply:

```bash
aws configure                      # Access Key ID, Secret Access Key, região us-east-1
aws configure set aws_session_token "<SESSION_TOKEN>"
aws sts get-caller-identity        # confirma conta e credencial ativa
```

## 3.2 Recursos que precisam existir antes do apply

1. **Buckets S3** — o Terraform os consome como *data sources* (a política da conta bloqueia criação via IaC).
   Crie os quatro, com versionamento e criptografia AES256. No bucket de backup, versionamento, AES256 e
   retenção também são gerenciados por `Terraform-full/storage.tf` (seção 15):

```bash
for b in megusta-raw-us-east-1 megusta-trusted-us-east-1 megusta-curated-us-east-1 megusta-backup-us-east-1; do
  aws s3api create-bucket --bucket "$b" --region us-east-1 || true
  aws s3api put-bucket-versioning --bucket "$b" --versioning-configuration Status=Enabled
  aws s3api put-bucket-encryption --bucket "$b" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
done
```

2. **Par de chaves SSH** — `Terraform-full/megusta-key` (privada) e `megusta-key.pub` (pública). O Terraform
   registra a pública na AWS; a privada é usada no acesso e enviada ao bastion para alcançar os workers.

3. **Instance profile** — `LabInstanceProfile` precisa existir na conta (fornecido pelo laboratório).

4. **Repositórios das aplicações** — `Miralhaz/me-gusta-frontend`, `me-gusta-backend`, `me-gusta-database`
   e `me-gusta-microsservico` devem estar acessíveis por HTTPS (públicos). O build roda no bastion-a.

# 4. Etapa 1 — Provisionamento da AWS

## 4.1 Variáveis

```bash
cd me-gusta-infraestrutura/Terraform-full
cp terraform.tfvars.example terraform.tfvars
```

Conteúdo mínimo do `terraform.tfvars`:

```hcl
bastion_allowed_cidr      = "<SEU_IP>/32"
db_root_password          = "<senha_root_do_mysql>"
db_password               = "<senha_do_usuario_mysql>"
glue_service_role_arn     = "arn:aws:iam::<ACCOUNT_ID>:role/LabRole"
public_key_path           = "./megusta-key.pub"
lab_instance_profile_name = "LabInstanceProfile"
sns_email                 = "<email_para_alarmes>"
api_login                 = "admin@megusta.com"
api_password              = "<senha_de_um_usuario_valido_da_api>"
enable_ses_email_identity = false
```

| Variável | Efeito |
|---|---|
| `bastion_allowed_cidr` | faixa liberada para SSH nos bastions; use o IP do operador com `/32` |
| `db_root_password`, `db_password`, `db_name`, `db_user` | exigidas pelo módulo; o container MySQL do stack usa as credenciais do compose |
| `public_key_path` | chave pública registrada como key pair `megusta-prod-us1-key` |
| `lab_instance_profile_name` | instance profile de todas as instâncias |
| `sns_email` | assinatura do tópico SNS dos alarmes do CloudWatch (requer confirmação por e-mail) |
| `api_login`, `api_password` | credenciais usadas pela Lambda de export no `POST /login` |
| `enable_ses_email_identity` | `false` no AWS Academy (a role bloqueia gestão do SES); o envio usa SMTP |
| `ses_email_identities` | identidades verificadas no SES, quando `enable_ses_email_identity = true` |

## 4.2 Aplicação

```bash
tofu init
tofu validate
tofu plan -out=tfplan
tofu apply tfplan
```

Tempo típico: 6 a 10 minutos. O `apply` cria VPC, 7 subnets, Internet Gateway, NAT Gateway + EIP, 7 instâncias,
EFS (mount targets nas subnets web), ALB + target group, tópico SNS, dashboard e alarmes CloudWatch, database
do Glue Catalog, crawlers, jobs, workgroup do Athena e a função Lambda de export.

Alterações em `user_data`, tipo de instância ou disco **recriam** a instância. Os dois bastions são recriados
quando o `user_data` muda — nesse caso, o IP público e os arquivos enviados precisam ser refeitos (etapa 2).

## 4.3 Outputs

```bash
tofu output
tofu output -raw bastion_host_a_public_ip
tofu output -raw alb_dns_name
```

| Output | Uso |
|---|---|
| `bastion_host_a_public_ip` | acesso SSH e túneis |
| `bastion_host_b_public_ip` | acesso alternativo ao segundo manager |
| `alb_dns_name` | endereço público da aplicação e alvo do teste de carga |
| `web_server_a_private_ip`, `web_server_b_private_ip` | join dos workers web |
| `backend_a_private_ip`, `backend_b_private_ip` | join dos workers backend |
| `database_a_private_ip` | join do worker de banco |
| `sns_topic_arn` | verificação da assinatura de e-mail dos alarmes |
| `lambda_export_function_name` | invocação manual da Lambda |

O IP privado do bastion-b não é exposto como output; obtenha-o no console EC2 (Private IPv4) ou pelo
inventário da etapa 4.

## 4.4 Verificações imediatas

```bash
# assinatura do SNS: deve estar "confirmed", não "PendingConfirmation"
aws sns list-subscriptions-by-topic --region us-east-1 \
  --topic-arn "$(tofu output -raw sns_topic_arn)" \
  --query 'Subscriptions[].SubscriptionArn' --output text
```

O e-mail de confirmação do SNS chega em `sns_email`. Sem a confirmação, os alarmes do CloudWatch não notificam.

<div class="note">As instâncias executam <code>user_data</code> no primeiro boot (hostname, Docker, Docker Compose,
AWS CLI, Fluent Bit, nginx). Aguarde a conclusão antes de qualquer deploy.</div>

# 5. Etapa 2 — Acesso e transferência para o bastion-a

## 5.1 Acesso

```bash
chmod 400 Terraform-full/megusta-key
BASTION_A_IP=$(tofu -chdir=Terraform-full output -raw bastion_host_a_public_ip)
ssh -i Terraform-full/megusta-key ubuntu@$BASTION_A_IP
```

## 5.2 Envio da chave e da pasta `config/`

**LOCAL**, na raiz do repositório:

```bash
scp -i Terraform-full/megusta-key Terraform-full/megusta-key ubuntu@$BASTION_A_IP:/home/ubuntu/
scp -r -i Terraform-full/megusta-key config ubuntu@$BASTION_A_IP:/home/ubuntu/
```

A chave no bastion é necessária para o SSH nos workers privados (o security group só aceita SSH vindo do
bastion). A pasta `config/` não está publicada no GitHub; o `scp` é o único caminho.

## 5.3 Preparação da sessão

**BASTION**:

```bash
sudo su -
cd /home/ubuntu/config
chmod +x *.sh
./fix-eol.sh                  # normaliza CRLF -> LF em scripts, Dockerfiles e configs
cloud-init status --wait      # aguarda o user_data terminar
docker version --format '{{.Server.Version}}'
docker compose version || docker-compose --version
```

<div class="warn"><strong>CRLF.</strong> Arquivos editados no Windows chegam com <code>\r\n</code> e quebram de duas
formas: <code>bad interpreter: /bin/bash^M</code> ao executar scripts e falha silenciosa de build nos
<code>*.Dockerfile</code> (sintoma: quase tudo em <code>0/N</code> e só o RabbitMQ <code>1/1</code>). Use
transferência em modo binário e rode <code>./fix-eol.sh</code> após qualquer envio.</div>

# 6. Etapa 3 — Inicialização do Swarm e primeiro deploy

## 6.1 Configuração do consumer (`config/.env`)

O `deploy-swarm.sh` aborta antes do build se as variáveis obrigatórias do consumer não estiverem definidas.
Crie o arquivo antes do primeiro deploy:

```bash
cd /home/ubuntu/config
cp .env.example .env
chmod 600 .env
nano .env
```

Configuração SMTP (padrão do laboratório):

```dotenv
MAIL_TRANSPORT=smtp
SMTP_HOST=smtp.gmail.com
SMTP_PORT=587
SMTP_USERNAME=<conta_que_envia@gmail.com>
SMTP_PASSWORD=<senha_de_app>
SMTP_FROM=<conta_que_envia@gmail.com>
SMTP_AUTH=true
SMTP_STARTTLS=true
SMTP_SSL=false
ALERTA_EMAIL_TO=<destinatario_de_teste>
```

| Variável | Obrigatória | Observação |
|---|---|---|
| `MAIL_TRANSPORT` | sim | `smtp` no AWS Academy; `ses` só em conta com permissão de SES |
| `SMTP_HOST` | sim | ex.: `smtp.gmail.com`, `smtp.office365.com` |
| `SMTP_PORT` | não | padrão `587`; use `465` apenas com `SMTP_SSL=true` |
| `SMTP_USERNAME` | sim¹ | conta autenticada no servidor SMTP |
| `SMTP_PASSWORD` | sim¹ | no Gmail, senha de app (a senha da conta não funciona) |
| `SMTP_FROM` | sim | remetente exibido; normalmente igual ao usuário |
| `ALERTA_EMAIL_TO` | não | redireciona todos os alertas para um endereço; deixar vazio em produção |

¹ Obrigatória apenas quando `SMTP_AUTH=true`.

Senhas com `$`, `#` ou espaço devem ir entre aspas simples: `SMTP_PASSWORD='abcd efgh ijkl mnop'`.

## 6.2 Deploy

**BASTION**, em `/home/ubuntu/config`, como root:

```bash
./deploy-swarm.sh --rebuild --sync-github
```

O script executa, nesta ordem:

1. valida Docker, Docker Compose e o arquivo `docker/docker-compose.yml`;
2. inicializa o Swarm no bastion-a como manager leader (se ainda não estiver ativo);
3. grava `insecure-registries` em `/etc/docker/daemon.json`, reinicia o Docker e sobe o registry local na
   porta `5000` (dados em `/opt/megusta/registry`);
4. emite e imprime os tokens de join;
5. clona/atualiza os 4 repositórios em `/opt/megusta/src` (`--sync-github`);
6. valida as variáveis do consumer e aborta antes do build se faltar alguma;
7. copia `Dockerfile`, `nginx.conf` e assets de `config/docker/` para os repositórios e aplica o patch
   transitório `config/patches/consumer-email.patch` quando o consumer do repositório ainda é a versão
   WhatsApp (o patch força rebuild da imagem);
8. constrói e publica as 5 imagens em `<IP_PRIVADO_MANAGER>:5000`;
9. aponta o compose para as imagens do registry e executa `docker stack deploy` do stack `megusta`.

Acompanhe a saída até o final. O script imprime os dois tokens de join:

```text
Manager: SWMTKN-1-...
Worker:  SWMTKN-1-...
Manager IP (privado): 10.0.0.x
Registry: http://10.0.0.x:5000
```

Anote os quatro valores: são usados na etapa 4.

## 6.3 Estado esperado após o deploy

```bash
docker stack services megusta
```

Os serviços aparecem com `0/2` ou `0/1` e a mensagem final do script pode indicar timeout. Isso é esperado:
sem os workers no Swarm e sem labels, o `placement` não encontra destino. A etapa 4 resolve.

# 7. Etapa 4 — Join dos nós e labels

## 7.1 Inventário de IPs

**LOCAL** (ou console EC2 → Private IPv4):

```bash
aws ec2 describe-instances --region us-east-1 \
  --filters "Name=tag:Name,Values=megusta-prod-us1-*" \
  --query "Reservations[].Instances[].{nome: Tags[?Key=='Name']|[0].Value, privado: PrivateIpAddress, publico: PublicIpAddress}" \
  --output table
```

## 7.2 Variáveis no bastion-a

**BASTION**:

```bash
KEY=/home/ubuntu/megusta-key
JOIN=/home/ubuntu/config/join-swarm.sh
MGR_IP="<IP_PRIVADO_DO_BASTION_A>"
MGR_TOKEN="<MANAGER_TOKEN>"
WRK_TOKEN="<WORKER_TOKEN>"
```

## 7.3 Segundo manager

```bash
scp -i $KEY $JOIN ubuntu@<IP_PRIVADO_BASTION_B>:/home/ubuntu/
ssh -i $KEY ubuntu@<IP_PRIVADO_BASTION_B> \
  "sudo bash /home/ubuntu/join-swarm.sh $MGR_IP $MGR_TOKEN manager"
```

## 7.4 Workers

Repita para `web-a`, `web-b`, `backend-a`, `backend-b` e `database-a`:

```bash
scp -i $KEY $JOIN ubuntu@<IP_PRIVADO_DO_WORKER>:/home/ubuntu/
ssh -i $KEY ubuntu@<IP_PRIVADO_DO_WORKER> \
  "sudo bash /home/ubuntu/join-swarm.sh $MGR_IP $WRK_TOKEN worker"
```

O `join-swarm.sh` grava `/etc/docker/daemon.json` com `insecure-registries` (registry do manager e
`localhost:5000`), valida o JSON, reinicia o Docker, testa o registry e executa
`docker swarm join --token`.

O papel vem do token, não de uma flag: `docker swarm join` não aceita `--role`.

## 7.5 Conferência

```bash
docker node ls
```

Esperado: 7 nós, `bastion-host-a` como `Leader`, `bastion-host-b` como `Reachable`, os cinco workers
`Ready`/`Active`.

## 7.6 Labels

```bash
cd /home/ubuntu/config
./label-nodes.sh
```

O script aplica `az` e `role` em cada hostname. Confira:

```bash
docker node ls --format "table {{.Hostname}}\t{{.ManagerStatus}}"
docker node inspect <hostname> --format '{{range $k, $v := .Spec.Labels}}{{$k}}={{$v}} {{end}}'
```

| Hostname | Labels |
|---|---|
| `megusta-prod-us1-bastion-host-a` | `az=az-a`, `role=manager` |
| `megusta-prod-us1-bastion-host-b` | `az=az-b`, `role=manager` |
| `megusta-prod-us1-web-a` | `az=az-a`, `role=web` |
| `megusta-prod-us1-web-b` | `az=az-b`, `role=web` |
| `megusta-prod-us1-backend-a` | `az=az-a`, `role=backend` |
| `megusta-prod-us1-backend-b` | `az=az-b`, `role=backend` |
| `megusta-prod-us1-database-a` | `az=az-a`, `role=database` |

Com os labels aplicados, o scheduler agenda as tasks pendentes em 1 a 2 minutos. Se o script avisar
“nó não encontrado”, o hostname do nó difere do esperado — o hostname é definido no `user_data`, no boot;
a correção é recriar a instância.

# 8. Etapa 5 — Verificação do stack

## 8.1 Serviços e tasks

```bash
docker stack services megusta
docker stack ps megusta --no-trunc | grep -v Running
```

Esperado:

| Serviço | Réplicas |
|---|---|
| `megusta_frontend` | 2/2 |
| `megusta_backend` | 2/2 |
| `megusta_consumer` | 2/2 |
| `megusta_database` | 1/1 |
| `megusta_rabbitmq` | 1/1 |

Para uma task que não sobe:

```bash
docker service ps megusta_<servico> --no-trunc
docker service logs megusta_<servico> --tail 100
```

## 8.2 Saúde interna (rede overlay)

```bash
docker run --rm --network megusta-net curlimages/curl -sS http://frontend/health
docker run --rm --network megusta-net curlimages/curl -sS http://backend:8080/v3/api-docs
docker run --rm --network megusta-net curlimages/curl -sS -o /dev/null -w '%{http_code}\n' http://frontend/api/insumos
```

Respostas esperadas: `healthy`, o JSON do OpenAPI e `401`/`403` para `/api/insumos` sem token — o que
invalida é `502`/`504`.

## 8.3 Banco e broker

```bash
docker service logs megusta_database --tail 50 | grep -i 'ready for connections'
docker service logs megusta_rabbitmq --tail 50 | grep -i 'Server startup complete'
docker run --rm --network megusta-net curlimages/curl -sS -u admin:admin http://rabbitmq:15672/api/overview
```

O RabbitMQ precisa registrar `started TCP listener on [::]:5672` e `Server startup complete`. O log não
pode parar em `Importing concurrently 1 users...` (ver seção 14).

# 9. Etapa 6 — Endpoint público e smoke tests

## 9.1 Disponibilidade

**LOCAL**:

```bash
ALB_DNS=$(tofu -chdir=Terraform-full output -raw alb_dns_name)
curl -sS -o /dev/null -w '%{http_code}\n' "http://$ALB_DNS/health"
curl -sS "http://$ALB_DNS/health"
curl -sS -o /dev/null -w '%{http_code}\n' "http://$ALB_DNS/"
curl -sS -o /dev/null -w '%{http_code}\n' "http://$ALB_DNS/v3/api-docs"
```

Esperado: `200` em todos; corpo `healthy` no `/health`.

## 9.2 Targets do ALB

```bash
aws elbv2 describe-target-health --region us-east-1 \
  --target-group-arn "$(aws elbv2 describe-target-groups --region us-east-1 \
      --names megusta-prod-us1-tg --query 'TargetGroups[0].TargetGroupArn' --output text)" \
  --query 'TargetHealthDescriptions[].TargetHealth.State' --output text
```

Esperado: `healthy healthy` (web-a e web-b). O health check é `GET /health` a cada 30 s, com 3 sucessos
para considerar saudável.

## 9.3 Cadastro ponta a ponta

O `POST /api/usuarios` é público e grava no MySQL. Use o prefixo `carga-smoke-` para que a limpeza
(seção 11.5) encontre o registro:

```bash
EMAIL="carga-smoke-$(date +%Y%m%dT%H%M%S)@exemplo.com"
curl -sS -i -X POST "http://$ALB_DNS/api/usuarios" \
  -H 'Content-Type: application/json' \
  -d "{\"nome\":\"Homologacao Infra\",\"email\":\"$EMAIL\",\"senha\":\"Carga@2026\",\"telefone\":\"(11) 90000-0001\"}"
```

Esperado: `HTTP/1.1 201`. `409` indica e-mail já cadastrado; `400`, payload fora da validação de senha
(mínimo 8 caracteres, maiúscula, minúscula, número e caractere especial).

# 10. Etapa 7 — Consumer de e-mail e RabbitMQ

## 10.1 Contrato

```text
exchange   megusta.estoque          (TopicExchange durável, declarado no startup)
routing    alerta.estoque
fila       megusta.email.alertas    (durável, declarada pelo consumer)
DLX/DLQ    megusta.email.alertas.dlx / megusta.email.alertas.dlq
```

A topologia é criada pelo próprio consumer ao subir. O backend declara o exchange, mas abre a conexão AMQP
somente no primeiro publish — não conte com ele para criar a fila. Se o consumer não sobe, o exchange não
existe e a API de publicação do RabbitMQ responde `404 no exchange 'megusta.estoque' in vhost '/'`.

O consumer lê `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD` e `MAIL_FROM`. O `config/.env`
fornece `SMTP_*`; o mapeamento é feito no `docker-compose.yml`:

```yaml
- MAIL_HOST=${SMTP_HOST:-}
- MAIL_PORT=${SMTP_PORT:-587}
- MAIL_USERNAME=${SMTP_USERNAME:-}
- MAIL_PASSWORD=${SMTP_PASSWORD:-}
- MAIL_FROM=${MEGUSTA_EMAIL_FROM:-}
```

O `deploy-swarm.sh` resolve `MEGUSTA_EMAIL_FROM` antes do deploy (`MEGUSTA_EMAIL_FROM` > `SES_FROM` >
`SMTP_FROM`), porque o Docker Compose não suporta interpolação aninhada.

## 10.2 Verificação

```bash
docker service ls --filter name=megusta_consumer
docker service inspect megusta_consumer \
  --format '{{range .Spec.TaskTemplate.ContainerSpec.Env}}{{println .}}{{end}}' \
  | grep -E '^(MAIL_|RABBITMQ_)'
docker service logs megusta_consumer --tail 100 \
  | grep -iE 'Configure MAIL_HOST|Created new connection|listener|Started AlertaEstoqueConsumer'
```

Critérios: `2/2`, `MAIL_HOST` preenchido com o host SMTP e ausência de `Configure MAIL_HOST` no log.

## 10.3 Publicação de teste

**BASTION**:

```bash
cat > /tmp/alerta.json <<'JSON'
{
  "properties": {},
  "routing_key": "alerta.estoque",
  "payload": "{\"email\":\"<destinatario>@exemplo.com\",\"alertas\":[{\"nome\":\"Farinha\",\"codigoInsumo\":\"INS001\",\"qtdAtual\":2.0,\"estoqueMinimo\":5.0}]}",
  "payload_encoding": "string"
}
JSON

docker run --rm --network megusta-net -v /tmp/alerta.json:/alerta.json:ro curlimages/curl \
  -sS -u admin:admin -H 'Content-Type: application/json' \
  --data-binary @/alerta.json \
  'http://rabbitmq:15672/api/exchanges/%2F/megusta.estoque/publish'
```

Esperado: `{"routed":true}`. Em seguida:

```bash
docker service logs megusta_consumer --since 5m | grep -i 'aceito'
```

A mensagem `E-mail de alerta de estoque aceito para <destinatario>` confirma o consumo; o envio efetivo
depende do SMTP aceitar a mensagem. Falhas após 3 tentativas vão para `megusta.email.alertas.dlq`.

## 10.4 Interface do RabbitMQ (sem expor porta pública)

O management plugin escuta em `15672` apenas na rede interna. Publique-o temporariamente no bastion e
acesse por túnel SSH:

```bash
# BASTION
docker run -d --name rabbitmq-ui --network megusta-net -p 15672:15672 \
  alpine/socat tcp-listen:15672,fork,reuseaddr tcp-connect:rabbitmq:15672

# LOCAL
ssh -i Terraform-full/megusta-key -L 15672:localhost:15672 ubuntu@$BASTION_A_IP
# navegador: http://localhost:15672  (admin / admin)

# remover depois do uso
docker rm -f rabbitmq-ui
```

# 11. Etapa 8 — Teste de carga

## 11.1 Modelo de carga

O plano `config/loadtest/jmx/megusta-carga.jmx` usa três grupos de threads, todos com scheduler de 120 s; a
navegação e o cadastro usam ramp de 30 s, a sonda usa ramp de 5 s e um timer de vazão de 6 amostras/min:

| Grupo | Amostra | Threads | Comportamento |
|---|---|---|---|
| TG 01 | `GET /` | 10 | navegação na SPA; think time 300–1100 ms |
| TG 02 | `POST /api/usuarios` | 10 | cadastro; think time 100–1500 ms; CSV sem reciclagem |
| TG 03 | `GET /health` | 1 | sonda de baixa frequência (referência do ALB) |

O CSV de cadastro tem cabeçalho `nome,email,senha,telefone`, e-mails únicos com prefixo por timestamp e
senha válida (`Carga@2026`). O número de linhas padrão é `threads_cadastro × duracao × 2`.

## 11.2 Execução

**BASTION** (fora dos containers da aplicação):

```bash
cd /home/ubuntu/config/loadtest
chmod +x scripts/*.sh
docker pull justb4/jmeter:5.5
./scripts/rodar-carga.sh --host "<ALB_DNS>" --checar-servicos
```

O script:

1. valida `http://<ALB_DNS>/health` e aborta se não responder `200`;
2. gera `usuarios.csv` e grava o prefixo em `usuarios.csv.prefixo`;
3. executa o plano em container (`--network host`), gravando em `resultados/<timestamp>-<host>/`;
4. gera o dashboard HTML (`-e -o`) e roda a análise do JTL;
5. imprime a tabela de latência/erros/vazão e o comando de limpeza.

Parâmetros relevantes:

| Parâmetro | Padrão | Uso |
|---|---|---|
| `--host` | — | DNS do ALB (obrigatório) |
| `--threads` | 10 | threads de `GET /` |
| `--threads-cadastro` | 10 | threads de `POST /api/usuarios` |
| `--threads-saude` | 1 | threads da sonda `/health` |
| `--duracao` | 120 | duração em segundos |
| `--ramp` | 30 | ramp-up em segundos |
| `--usuarios` | `threads_cadastro × duracao × 2` | linhas do CSV |
| `--prefixo` | `carga-<timestamp>` | prefixo dos e-mails |
| `--max-erro-pct` | 2 | limite de erro para o resumo |
| `--max-p95-ms` | 5000 | limite de p95 para o resumo |
| `--docker-user` | — | `UID:GID` do container, evita arquivos `root:root` |

O script retorna código `2` quando `--max-erro-pct` ou `--max-p95-ms` são violados; as evidências continuam
gravadas. Não rode o JMeter dentro dos containers da aplicação: a disputa por CPU invalida a medição.

## 11.3 Evidências e dashboard

Cada execução gera `parametros.txt`, `usuarios.csv`, `usuarios.csv.prefixo`, `resultados.jtl`, `jmeter.log`,
`analise.txt` e `html/index.html`. Para consultar o dashboard sem baixar arquivos:

```bash
# BASTION
cd /home/ubuntu/config/loadtest/resultados/<run>
python3 -m http.server 8000 --bind 127.0.0.1

# LOCAL
ssh -i Terraform-full/megusta-key -L 8000:localhost:8000 ubuntu@$BASTION_A_IP
# navegador: http://localhost:8000/html/
```

## 11.4 Análise

```bash
cd /home/ubuntu/config/loadtest
python3 scripts/analisar-jtl.py resultados/<run>/resultados.jtl --formato markdown
```

Formatos: `texto` (padrão), `markdown` (tabela pronta para relatório) e `json`. O analisador reporta por
amostra: total, erros, percentual de erro, média, p50, p90, p95, p99, mínimo, máximo, requisições por segundo
e distribuição de códigos HTTP.

## 11.5 Persistência e limpeza

O banco não publica porta; os scripts sobem um cliente `mysql:8.0` efêmero na rede `megusta-net` e conectam
em `database:3306`. Rodam no manager, com o stack ativo, e usam `megusta_admin`/`sptech` por padrão
(sobrescreva com `DB_USER`, `DB_PASS`, `DB_NAME` se as credenciais mudarem).

```bash
cd /home/ubuntu/config/loadtest
RUN=$(ls -d resultados/<run>)

# quantos usuários a execução criou (deve igualar o número de respostas 201)
./scripts/contar-usuarios.sh --padrao "$(cat "$RUN/usuarios.csv.prefixo")-%@exemplo.com"

# dry-run da remoção
./scripts/limpar-usuarios.sh --prefixo "$(cat "$RUN/usuarios.csv.prefixo")"

# remoção efetiva (também remove referências em entrada_estoque/saida_estoque)
./scripts/limpar-usuarios.sh --prefixo "$(cat "$RUN/usuarios.csv.prefixo")" --yes

# confirmação: esperado 0
./scripts/contar-usuarios.sh --padrao "$(cat "$RUN/usuarios.csv.prefixo")-%@exemplo.com"
```

O usuário criado no smoke test do endpoint público (seção 9.3) usa o prefixo `carga-smoke-` e não entra no
CSV da carga. Remova-o separadamente:

```bash
./scripts/contar-usuarios.sh --padrao 'carga-smoke-%@exemplo.com'
./scripts/limpar-usuarios.sh --padrao 'carga-smoke-%@exemplo.com' --yes
```

A limpeza é deliberadamente manual, para que a contagem pós-teste sirva como evidência. Ela recusa padrões
que não terminem em `@exemplo.com` e prefixos fora do charset `[A-Za-z0-9._-]`.

## 11.6 Critérios de aceite e linha de base

| Critério | Limite | Como medir |
|---|---|---|
| Erros HTTP | ≤ 2% das amostras | coluna `%Err` do `analise.txt` |
| p95 do cadastro | ≤ 5000 ms | linha `02 POST /api/usuarios` |
| p95 da navegação | ≤ 1000 ms | linha `01 GET /` |
| Vazão do cadastro | ≥ 1 req/s | coluna `req/s` da linha de cadastro |
| Usuários no banco | igual ao número de `201` | `contar-usuarios.sh` |
| `/health` durante o teste | sempre `200` | sonda TG 03 + targets do ALB |

Execução de referência (17/11/2026, 10+10+1 threads, 120 s, ramp 30 s):

| Métrica | Valor |
|---|---|
| Amostras | 2.536 |
| Erros | 0 (0,00%) |
| `POST /api/usuarios` | 1.060 amostras, todas `201`, p95 217 ms, 8,84 req/s |
| `GET /` | 1.474 amostras, p95 3 ms |
| Vazão total | 21,16 req/s |
| Persistência | 1.060 linhas em `usuario` |
| `GET /health` | 2 amostras, ambas `200` |

A sonda TG 03 produz poucas amostras por execução; para a afirmação “serviço saudável durante o teste”,
use como evidência principal o estado dos serviços e os targets do ALB (`describe-target-health`), e a
sonda como confirmação pontual.

# 12. Data Lake: ETL, Glue e Athena

Três buckets S3 (criados na seção 3.2) sustentam o Data Lake, com dois fluxos independentes: dados de
vendas/estoque vindos da Lambda e logs vindos do Fluent Bit. O Glue cataloga e transforma; o Athena consulta.
Não há Glue Trigger nem Workflow — os três jobs só rodam por `start-job-run`.

## 12.1 Pipeline e ordem

| Etapa | Recurso | Gatilho (UTC) | Entrada → saída |
|---|---|---|---|
| 1 | Lambda `megusta-export-estoque` | EventBridge `cron(0 3 * * ? *)` | API → `s3://megusta-raw-us-east-1/raw/megusta/<recurso>/ano=AAAA/mes=MM/dia=DD/` (CSV) |
| 2 | Fluent Bit (`user_data`) | contínuo | logs → `s3://megusta-raw-us-east-1/logs/<tag>/AAAA/MM/DD/HH/` (JSON gzip) |
| 3 | crawler `megusta-raw-crawler` | `cron(0 6 * * ? *)` | cataloga o bucket RAW |
| 4 | job `megusta-raw-to-trusted` | manual | `raw/project-data/` → `trusted/project-data/` (Parquet/snappy, `overwrite`, `ano`/`mes`) |
| 5 | crawler `megusta-trusted-crawler` | `cron(0 8 * * ? *)` | cataloga o bucket TRUSTED |
| 6 | job `megusta-trusted-to-curated` | manual | `trusted/project-data/` → agregações em `curated/` |
| 7 | crawler `megusta-curated-crawler` | `cron(0 10 * * ? *)` | cataloga o bucket CURATED |
| 8 | job `megusta-logs-bronze-to-silver` | manual | `raw/logs/` → `trusted/logs/` (Parquet/gzip, `append`, `year`/`month`/`day`/`hour`) |
| 9 | crawler `megusta-logs-crawler` | `cron(0 */6 * * ? *)` | cataloga `raw/logs/` |

A ordem 4 → 6 é obrigatória; o job 8 é independente. Os jobs não têm trigger: dispare manualmente, respeitando
a ordem de cada pipeline (12.5).

<div class="note">A Lambda grava os CSVs de estoque em <code>raw/megusta/</code>, mas o job
<code>raw-to-trusted</code> lê <code>raw/project-data/</code> (<code>RAW_PROJECT_PREFIX</code>). Na configuração
atual, esses CSVs ficam no RAW catalogados pelo crawler; o TRUSTED/CURATED é alimentado pelo CSV de vendas em
<code>project-data/</code>.</div>

## 12.2 Pré-requisitos

| Item | Verificação |
|---|---|
| Credenciais AWS | `aws sts get-caller-identity` (seção 3.1) |
| Role do Glue | `glue_service_role_arn` definido no `terraform.tfvars`; sem default, crawler e job falham |
| Credenciais da API | `api_login`/`api_password` de usuário real do banco, usadas pela Lambda no `POST /login` |
| Backend no ar | ALB respondendo `/health` (seção 9) |
| Buckets | RAW, TRUSTED e CURATED com versionamento e AES256 (seção 3.2) |

**LOCAL**, para conferir os nomes criados pelo Terraform:

```bash
tofu -chdir=Terraform-full output | grep -E 'glue_(database|raw|trusted|curated|logs)|athena_|lambda_'
```

## 12.3 Ingestão pela Lambda

**LOCAL**:

```bash
FUNCTION=$(tofu -chdir=Terraform-full output -raw lambda_export_function_name)
aws lambda invoke --function-name "$FUNCTION" --region us-east-1 \
  --cli-binary-format raw-in-base64-out --payload '{}' /tmp/lambda-out.json
cat /tmp/lambda-out.json
aws s3 ls "s3://megusta-raw-us-east-1/raw/megusta/" --recursive | tail -8
```

Esperado: retorno com o resumo por recurso e um CSV por recurso (`insumos`, `entradas-estoque`,
`saidas-estoque`, `fornecedores`) em `raw/megusta/<recurso>/ano=AAAA/mes=MM/dia=DD/`. Falha no `POST /login`
aborta a execução inteira; falha em um recurso não impede os demais. Logs em `/aws/lambda/megusta-export-estoque`.

## 12.4 Crawlers

**LOCAL**:

```bash
for c in megusta-raw-crawler megusta-trusted-crawler megusta-curated-crawler megusta-logs-crawler; do
  aws glue start-crawler --name "$c" --region us-east-1
done

aws glue get-crawler --name megusta-raw-crawler --region us-east-1 \
  --query 'Crawler.[State,LastCrawl.Status,LastCrawl.ErrorMessage]' --output table
```

`State` volta a `READY` ao terminar e `LastCrawl.Status` deve ser `SUCCEEDED`. Crawler apenas registra tabela e
partições no Glue Catalog (`megusta_datalake`); não transforma dados. O crawler de logs aponta para
`raw/logs/`; a tabela `logs_silver` é criada pelo job, não por ele.

## 12.5 Jobs Glue

**LOCAL**, um job por vez:

```bash
JOB=megusta-raw-to-trusted
RUN=$(aws glue start-job-run --job-name "$JOB" --region us-east-1 --query JobRunId --output text)

aws glue get-job-run --job-name "$JOB" --run-id "$RUN" --region us-east-1 \
  --query 'JobRun.[JobRunState,ErrorMessage,ExecutionTime]' --output table

aws logs tail /aws-glue/jobs/output --follow --region us-east-1
aws logs tail /aws-glue/jobs/logs-v2 --follow --region us-east-1
```

Estados: `STARTING` → `RUNNING` → `SUCCEEDED` / `FAILED` / `TIMEOUT` / `STOPPED`. Aguarde `SUCCEEDED` antes de
disparar o próximo job do mesmo pipeline.

| Job | Workers | Efeito |
|---|---|---|
| `megusta-raw-to-trusted` | 2× G.1X | normaliza `raw/project-data/` e grava Parquet em `trusted/project-data/` com `overwrite` |
| `megusta-trusted-to-curated` | 4× G.1X | gera `vendas_estado_mes`, `vendas_categoria_mes`, `vendas_cliente` e `vendas_diaria` |
| `megusta-logs-bronze-to-silver` | 2× G.1X | normaliza `raw/logs/` e grava `trusted/logs/` com `append` |

Para interromper: `aws glue batch-stop-job-run --job-name <job> --job-run-ids <run-id> --region us-east-1`.

<div class="warn"><code>megusta-trusted-to-curated</code> não trata entrada ausente: falha se
<code>trusted/project-data/</code> não existir. <code>megusta-logs-bronze-to-silver</code> usa
<code>append</code> — rodar duas vezes sobre o mesmo período duplica registros.</div>

## 12.6 Athena

O workgroup `megusta-analytics` impõe configuração: resultados em `s3://megusta-curated-us-east-1/athena-results/`,
criptografia SSE-S3 e corte de 10 GiB por query — consultas amplas em `logs_silver` são canceladas, então filtre
por partição.

**LOCAL**:

```bash
QID=$(aws athena start-query-execution --work-group megusta-analytics \
  --query-string "SELECT * FROM megusta_datalake.project_data_trusted LIMIT 10" \
  --region us-east-1 --query QueryExecutionId --output text)

aws athena get-query-execution --query-execution-id "$QID" --region us-east-1 \
  --query 'QueryExecution.Status.[State,StateChangeReason]' --output table

aws athena get-query-results --query-execution-id "$QID" --region us-east-1
```

Não é preciso `--result-configuration`: o workgroup define o destino. Consultas de conferência:

```sql
SHOW TABLES IN megusta_datalake;
SHOW PARTITIONS megusta_datalake.logs_silver;

SELECT estado, sum(receita_total) AS receita
FROM megusta_datalake.vendas_estado_mes
GROUP BY estado
ORDER BY receita DESC;
```

As partições de `logs_silver` são `string` (`year = '2026'`); as de `project_data_trusted` e `vendas_*` são
`int` (`ano = 2026`). Os named queries `megusta-logs-table` e `megusta-project-data-table` são modelos de DDL
não executados: o de logs declara CSV, enquanto o job grava Parquet — como as tabelas usam `IF NOT EXISTS`,
quem rodar primeiro define o formato. Execute o job antes de qualquer named query.

## 12.7 Catálogo e tabelas

| Tabela | Criada por | Formato | Partições |
|---|---|---|---|
| `project_data_trusted` | job `raw-to-trusted` | Parquet/snappy | `ano`, `mes` |
| `vendas_trusted` | job `raw-to-trusted` (legado) | Parquet/snappy | `ano`, `mes` |
| `logs_silver` | job `logs-bronze-to-silver` | Parquet/gzip | `year`, `month`, `day`, `hour` |
| `vendas_estado_mes` | job `trusted-to-curated` | Parquet | `ano`, `mes` |
| `vendas_categoria_mes` | job `trusted-to-curated` | Parquet | `ano`, `mes` |
| `vendas_cliente` | job `trusted-to-curated` | Parquet | `estado` |
| `vendas_diaria` | job `trusted-to-curated` | Parquet | `ano`, `mes` |
| tabelas do RAW | crawler `megusta-raw-crawler` | inferido | inferido |

Os jobs criam as tabelas com `CREATE EXTERNAL TABLE IF NOT EXISTS` e rodam `MSCK REPAIR TABLE` para registrar
partições; se a tabela já existir, o comando não altera o schema. As tabelas do RAW recebem nomes automáticos
derivados do prefixo — liste-as com `SHOW TABLES IN megusta_datalake`.

# 13. Operação

## 13.1 Atualização do stack

```bash
cd /home/ubuntu/config
./deploy-swarm.sh --rebuild --sync-github     # rebuild das 5 imagens + deploy
./deploy-swarm.sh                             # reaproveita as imagens do registry
```

Para atualizar um único serviço:

```bash
docker service update --force megusta_backend
docker service update --force megusta_consumer
```

## 13.2 Diagnóstico

```bash
docker stack services megusta
docker stack ps megusta --no-trunc
docker service logs -f megusta_frontend
docker service logs -f megusta_backend
docker service logs -f megusta_consumer
docker service logs -f megusta_database
docker service logs -f megusta_rabbitmq
docker node ls
```

## 13.3 Registry local

**BASTION**:

```bash
curl -s http://<IP_PRIVADO_MANAGER>:5000/v2/_catalog
curl -s http://<IP_PRIVADO_MANAGER>:5000/v2/megusta-frontend/tags/list
```

## 13.4 Manutenção de nó e disco

```bash
docker node update --availability drain megusta-prod-us1-backend-a   # esvazia o nó
docker node update --availability active megusta-prod-us1-backend-a  # devolve ao agendamento
docker system prune -af                                              # libera cache de build e imagens antigas
```

O bastion-a acumula camadas de build e execuções de carga; sem `prune` periódico o build falha por disco.

## 13.5 Encerramento do ambiente

**LOCAL**:

```bash
cd me-gusta-infraestrutura
tofu -chdir=Terraform-full destroy
```

O destroy remove instâncias, EFS, ALB, NAT, EIPs, SNS, Glue e Lambda. Os quatro buckets S3 são *data sources* e
permanecem (com o conteúdo, inclusive os backups). Alternativa para reduzir custo sem perder o ambiente: parar
as instâncias EC2 pelo console — o ALB continua cobrando.

# 14. Falhas conhecidas

| Sintoma | Causa | Ação |
|---|---|---|
| Serviço `Pending` / `no suitable node` | labels ausentes | `./label-nodes.sh` e conferir `docker node inspect` |
| Quase tudo em `0/N`, só RabbitMQ `1/1` | Dockerfiles com CRLF; build falhou | `./fix-eol.sh`, `docker system prune -af`, redeploy com `--rebuild` |
| `bad interpreter: /bin/bash^M` | CRLF no script | `./fix-eol.sh` (ou `sed -i 's/\r$//' *.sh`) |
| `docker-compose não encontrado` | `user_data` não executou | instância anterior ao último apply; recriar a instância |
| `insecure registry :5000 is not valid: invalid host ""` | `daemon.json` gravado sem IP | reescrever `/etc/docker/daemon.json` com o IP privado do manager e `systemctl restart docker` |
| Consumer `0/2` com `Configure MAIL_HOST` | `SMTP_*` vazios ou `.env` não carregado | preencher `config/.env` e redeployar |
| Publish retorna `404 no exchange` | consumer não subiu; topologia inexistente | subir o consumer e repetir o publish |
| RabbitMQ `1/1` mas `5672` recusa e log para em `Importing concurrently` | imagem antiga com `management.load_definitions` | rebuild da imagem `megusta-rabbitmq` + `docker service update --force` |
| `disk resource limit alarm set` no RabbitMQ | limite relativo de disco acima do disco real | `rabbitmq.conf` usa limites absolutos (256 MB); manter |
| Backend para de reiniciar | `restart_policy` com `max_attempts: 3` | `docker service update --force megusta_backend` |
| `MessageRejected` / `AccessDenied` no SES | identidade não verificada ou role sem permissão | usar `MAIL_TRANSPORT=smtp` no laboratório |
| `MailAuthenticationException` no consumer | senha SMTP inválida (Gmail exige senha de app) | corrigir `SMTP_PASSWORD` e redeployar |
| `MailSendException` / timeout SMTP | egress ou porta incorreta | confirmar NAT/egress e `SMTP_PORT`/`SMTP_SSL` |
| `No space left on device` no bastion | JTL, dashboards e camadas antigas | remover execuções antigas e `docker system prune -af` |
| `409` no JTL do teste de carga | CSV de e-mails reaproveitado | gerar novo CSV/novo prefixo |
| `AccessDenied ... voc-cancel-cred` no apply | credenciais do laboratório expiradas | renovar em AWS Details, `aws configure` e repetir |
| JMeter não escreve em `resultados/` | volume com dono `root` | `--docker-user "$(id -u):$(id -g)"` |
| Crawler/job falha com `InvalidInputException: Role ... is invalid` | `glue_service_role_arn` vazio ou sem `glue.amazonaws.com` na trusted policy | preencher o ARN no `terraform.tfvars`, aplicar e repetir |
| `megusta-trusted-to-curated` falha com `AnalysisException` | `trusted/project-data/` não existe (job anterior falhou ou não rodou) | executar `raw-to-trusted` até `SUCCEEDED` antes |
| Query Athena cancelada com `Query exhausted resources at this scale factor` | corte de 10 GiB do workgroup em varredura ampla de `logs_silver` | filtrar por `year`/`month`/`day`/`hour` na cláusula `WHERE` |
| Backup aborta com `AccessDenied` no `megusta-backup-us-east-1` | credenciais do laboratório expiradas ou role sem `s3:PutObject` | renovar as credenciais e repetir; conferir `aws sts get-caller-identity` |
| Incremental gerado vazio | binlogs expirados antes do domingo ou `.last_backup` apagado | executar `--mode full` e deixar os 14 dias de retenção de binlog vigorarem após o rebuild |
| `checksum do objeto no S3 falhou` | corrupção na transferência ou objeto sobrescrito | repetir o job; não atualizar `.last_backup` até o checksum passar |
| Alerta `MeGusta backup ATENCAO` por e-mail | marcador com mais de 8 dias ou full com mais de 32 dias | checar `/var/log/megusta-backup.log`, executar `--mode full` e confirmar `verificar-backup.sh` |

# 15. Backup e recuperação

A política adotada é **3-2-1**: produção em `database-a`, cópia local em `/bckp/db` no bastion-a (disco EBS) e
cópia off-site em `s3://megusta-backup-us-east-1/`. A estação do operador mantém uma quarta cópia sincronizada
do S3 por conveniência. Todo arquivo é cifrado com GPG (RSA-4096) e acompanhado de `.sha256`.

| Cópia | Local | Formato |
|---|---|---|
| Produção | `megusta_database_data` em `database-a` | InnoDB, binlog ROW |
| Local (rápida) | `/bckp/db/full/` e `/bckp/db/incremental/`, por data, no bastion-a | `.sql.gz.gpg` + `.sha256` |
| Off-site | `s3://megusta-backup-us-east-1/full/` e `/incremental/`, por data | SSE-S3 + `.sha256` |
| Estação | `%USERPROFILE%\megusta-backups\` | cópia do S3 com SHA256 validado |

**RPO:** 7 dias (full mensal mais incrementais semanais). **RTO alvo:** 30 minutos; medir no primeiro teste com
`time megusta-restore.sh ... --apply --yes --check`. Retenção: S3 — incrementais 28 dias, fulls 365 dias,
versões antigas 30 dias; local — 28/365 dias aplicados pelo job em `/bckp/db`; logs do job — 14 dias.

## 15.1 Instalação única

Pré-requisitos: bucket `megusta-backup-us-east-1` criado (seção 3.2), tópico SNS `megusta-alerts` criado pelo
Terraform, `config/` em `/home/ubuntu/config` no bastion-a e credenciais AWS válidas no instance profile. O MySQL
já usa `log-bin=mysql-bin`; a retenção dos binlogs foi elevada para 14 dias em
`config/docker/config/mysql/custom.cnf` — exige `./deploy-swarm.sh --rebuild` para vigorar na instância em
execução.

**LOCAL**:

```bash
aws sts get-caller-identity
scp -r -i Terraform-full/megusta-key config/backup ubuntu@<BASTION_A_IP>:/home/ubuntu/config/
```

**BASTION**:

```bash
sudo /home/ubuntu/config/backup/setup-backup.sh
timedatectl
```

O setup confirma e ajusta o timezone do bastion para **UTC** (os crons e o S3 usam UTC), cria
`/bckp/{app,db,logs}`, o usuário `backup`, a chave GPG, `/etc/megusta-backup/backup.env`, instala
`megusta-backup.sh`, `megusta-restore.sh` e `verificar-backup.sh` em `/usr/local/bin`, grava
`/etc/cron.d/megusta-backup`, instala a rotação de log em `/etc/logrotate.d/megusta-backup` e executa um
**full inicial** seguido da verificação. A chave privada fica em `/etc/megusta-backup/backup-private.asc`
(`600`) e permanece no bastion, conforme decisão do projeto. Depois disso não há ação manual periódica.

## 15.2 Agendamento

| Job | Cron (UTC) | Ação |
|---|---|---|
| Incremental | `59 23 * * 0` | domingo 23:59 — binlogs desde o último backup válido |
| Full | `0 0 1 * *` | dia 01, 00:00 — `mysqldump --all-databases --single-transaction` |
| Verificação | `0 6 * * *` | diária — idade do marcador e do full; alerta SNS se fora do limite |
| Estação | diária `03:00` e dia 01 `00:30` | `aws s3 sync` + verificação SHA256 no Windows |

O marcador `/bckp/db/.last_backup` só é gravado após upload **e** verificação do checksum no S3; uma execução
falha não desloca a janela do próximo incremental e publica um alerta em `megusta-alerts`. Log em
`/var/log/megusta-backup.log`, rotacionado diariamente com 14 versões comprimidas.

**BASTION** — disparo manual, se necessário:

```bash
megusta-backup.sh --mode full
megusta-backup.sh --mode incremental
verificar-backup.sh
tail -f /var/log/megusta-backup.log
```

## 15.3 Cópia na estação (LOCAL / Windows)

Instalação única, em PowerShell administrativo, dentro de `config/backup`:

```powershell
.\registrar-tarefa-local.ps1
Start-ScheduledTask -TaskName 'MeGusta-Backup-Local'
Get-ScheduledTaskInfo -TaskName 'MeGusta-Backup-Local'
```

Execução imediata:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\sincronizar-backup-local.ps1
```

Saída esperada: `OK: N arquivo(s) com SHA256 validado`. Qualquer divergência aborta com `CORRUPCAO DETECTADA`.

## 15.4 Verificação de integridade

**BASTION**, sem restaurar nada:

```bash
FULL=$(ls -t /bckp/db/full/*/*/*.gpg | head -1)
INCS=$(ls -t /bckp/db/incremental/*/*/*.gpg | head -4 | tac)
megusta-restore.sh --full "$FULL" $(for f in $INCS; do printf -- '--incr %q ' "$f"; done)
```

O comando valida `.sha256`, descriptografia com a chave privada e `gzip -t` de cada arquivo. O job de backup já
faz o mesmo check no objeto baixado do S3, cobrindo corrupção na transferência. Saída esperada:
`validacao OK: 1 full + N incrementais` e `modo verificacao: nenhum dado foi restaurado`.

## 15.5 Restauração e RTO

```bash
# validar (padrão, sem aplicar)
megusta-restore.sh --full "$FULL" --incr "$INC_MAIS_ANTIGO" --incr "$INC_MAIS_RECENTE"

# aplicar em ambiente de teste — sobrescreve os bancos
time megusta-restore.sh --full "$FULL" --incr "$INC_MAIS_ANTIGO" --incr "$INC_MAIS_RECENTE" --apply --yes --check
```

A ordem dos incrementais é do mais antigo para o mais novo. O `--check` imprime a contagem de `usuario`,
`fogazza`, `entrada_estoque` e `saida_estoque` antes e depois da aplicação — as contagens devem coincidir com as
do ambiente de origem. O tempo medido define o RTO real; registre-o se ficar acima de 30 min.

## 15.6 Monitoramento, retenção e política

**BASTION**:

```bash
verificar-backup.sh                                   # sai 1 e alerta se o backup envelheceu
stat -c '%y %n' /bckp/db/.last_backup                 # idade do ultimo sucesso
sudo logrotate -f /etc/logrotate.d/megusta-backup     # forca a rotacao (14 dias)
timedatectl                                           # confirma UTC
```

`verificar-backup.sh` alerta quando não há marcador, o último sucesso tem mais de 8 dias ou o full mais recente
tem mais de 32 dias. A limpeza local (28/365 dias) roda ao final de cada backup bem-sucedido; o script de
verificação também remove arquivos em `/bckp/logs` com mais de 14 dias.

A política é **3-2-1 apenas**: não há Object Lock nem cópia offline da chave GPG. O bucket foi criado
manualmente sem imutabilidade e não é possível habilitá-la depois; versionamento e retenção de 30 dias das
versões antigas reduzem o risco de sobrescrita, mas não substituem imutabilidade.

# Anexo A — Checklist de homologação

**Provisionamento**

- [ ] Credenciais AWS válidas (`aws sts get-caller-identity`)
- [ ] Quatro buckets S3 criados com versionamento e AES256 (inclusive `megusta-backup-us-east-1`)
- [ ] `terraform.tfvars` preenchido; `megusta-key.pub` presente
- [ ] `tofu init`, `validate`, `plan` e `apply` concluídos
- [ ] Assinatura do SNS confirmada por e-mail
- [ ] `bastion_host_a_public_ip` e `alb_dns_name` obtidos

**Deploy**

- [ ] `megusta-key` e `config/` copiados ao bastion-a
- [ ] `cloud-init status --wait` concluído e Docker operacional
- [ ] `config/.env` criado com `MAIL_TRANSPORT=smtp`, `SMTP_HOST`, `SMTP_FROM` e credenciais
- [ ] `./deploy-swarm.sh --rebuild --sync-github` executado até o fim
- [ ] Tokens de manager e worker anotados
- [ ] bastion-b no Swarm como manager; cinco workers como worker
- [ ] `./label-nodes.sh` aplicado nos 7 nós
- [ ] `docker stack services megusta`: 2/2, 2/2, 2/2, 1/1, 1/1

**Validação**

- [ ] `/health` responde `200` com corpo `healthy`
- [ ] `GET /` retorna `200`
- [ ] Targets do ALB `healthy` (web-a e web-b)
- [ ] `POST /api/usuarios` retorna `201`
- [ ] `docker service logs megusta_consumer` sem `Configure MAIL_HOST`
- [ ] Publish em `megusta.estoque` retorna `{"routed":true}`
- [ ] Log do consumer registra `E-mail de alerta de estoque aceito`

**Teste de carga**

- [ ] `rodar-carga.sh` executado com stack saudável
- [ ] `analise.txt` dentro dos critérios (erros ≤ 2%, p95 cadastro ≤ 5000 ms)
- [ ] Dashboard acessado por túnel SSH
- [ ] Contagem no banco igual ao número de `201`
- [ ] `limpar-usuarios.sh --yes` executado e contagem zerada
- [ ] Usuários `carga-smoke-%@exemplo.com` removidos

**Data Lake**

- [ ] Lambda `megusta-export-estoque` invocada sem erro e CSVs em `raw/megusta/` (seção 12.3)
- [ ] Quatro crawlers em `LastCrawl.Status = SUCCEEDED` (seção 12.4)
- [ ] `megusta-raw-to-trusted` e `megusta-trusted-to-curated` em `SUCCEEDED`, nesta ordem (seção 12.5)
- [ ] `SHOW TABLES IN megusta_datalake` lista as sete tabelas do pipeline e as do RAW (seção 12.6)
- [ ] Consulta Athena retorna linhas em `project_data_trusted` ou `vendas_estado_mes`

**Backup**

- [ ] `setup-backup.sh` executado no bastion-a; full inicial em `/bckp/db/full/` e no S3 (seção 15.1)
- [ ] `timedatectl` do bastion em UTC e `TZ=UTC` em `/etc/cron.d/megusta-backup` (seção 15.1)
- [ ] Crons de incremental domingo 23:59, full dia 01 00:00 e verificação diária 06:00 (seção 15.2)
- [ ] Chave privada GPG em `/etc/megusta-backup/backup-private.asc` com modo `600` (seção 15.1)
- [ ] `SNS_TOPIC_ARN` resolvido para `megusta-alerts` e alerta de teste recebido (seção 15.6)
- [ ] `/etc/logrotate.d/megusta-backup` com `rotate 14` (seção 15.6)
- [ ] Tarefa `MeGusta-Backup-Local` registrada na estação e última execução sem `CORRUPCAO DETECTADA` (seção 15.3)
- [ ] `megusta-restore.sh` validou full + incrementais sem aplicar (seção 15.4)
- [ ] Restauração de teste cronometrada com `--check` e contagens iguais (seção 15.5)
