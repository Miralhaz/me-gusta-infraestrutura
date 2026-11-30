# Manual de homologação da infraestrutura

Documento entregue ao operador de infraestrutura: provisionamento AWS por OpenTofu, deploy do stack no
Docker Swarm, verificação do consumer de e-mail/RabbitMQ, teste de carga com JMeter no bastion, operação do
Data Lake (Glue e Athena) e backup automatizado do MySQL.

| Arquivo | Conteúdo |
|---|---|
| `Manual-Homologacao-Infraestrutura-MeGusta.pdf` | documento final, A4, 31 páginas |
| `src/manual.md` | fonte do conteúdo (edite aqui) |
| `src/render.py` | converte o Markdown em HTML com o CSS de impressão |

## Regenerar o PDF

Requisitos: Python 3 com `pip install markdown` e Google Chrome.

```powershell
# na raiz do repositório me-gusta-infraestrutura
$root = (Resolve-Path ".\manual-homologacao").Path
python "$root\src\render.py"

& "C:\Program Files\Google\Chrome\Application\chrome.exe" --headless=new --disable-gpu `
  --no-pdf-header-footer --virtual-time-budget=20000 `
  --print-to-pdf="$root\Manual-Homologacao-Infraestrutura-MeGusta.pdf" `
  "file:///$($root -replace '\\','/')/src/manual.html"
```

O Chrome grava o PDF de forma assíncrona: aguarde a mensagem `bytes written to file` antes de abrir o arquivo.
