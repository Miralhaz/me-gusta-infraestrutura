# =============================================================================
# MeGusta - Copia local (Windows) dos backups do S3 + verificacao SHA256
# =============================================================================
# Executar na estacao do operador. Uso manual:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\sincronizar-backup-local.ps1
# Agendado: ver registrar-tarefa-local.ps1 / README.md desta pasta.
# =============================================================================

[CmdletBinding()]
param(
    [string]$Bucket  = 'megusta-backup',
    [string]$Destino = "$env:USERPROFILE\megusta-backups",
    [string]$Profile = ''
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    throw 'AWS CLI nao encontrada. Instale o AWS CLI v2 e execute aws configure.'
}

New-Item -ItemType Directory -Force -Path $Destino | Out-Null

$awsArgs = @('s3', 'sync', "s3://$Bucket/", $Destino)
if ($Profile) { $awsArgs += @('--profile', $Profile) }

Write-Host "[$(Get-Date -Format o)] [sync] s3://$Bucket/ -> $Destino"
& aws @awsArgs
if ($LASTEXITCODE -ne 0) { throw "aws s3 sync falhou com codigo $LASTEXITCODE" }

$checksums = Get-ChildItem -Path $Destino -Recurse -Filter '*.sha256' -File
if (-not $checksums) { throw 'Nenhum arquivo .sha256 encontrado; backup ainda nao foi executado.' }

$verificados = 0
foreach ($checksumFile in $checksums) {
    $linhas = Get-Content -LiteralPath $checksumFile.FullName
    foreach ($linha in $linhas) {
        if ([string]::IsNullOrWhiteSpace($linha)) { continue }
        $partes = $linha -split '\s+', 2
        if ($partes.Count -ne 2) { throw "Checksum malformado: $($checksumFile.FullName)" }

        $esperado = $partes[0].Trim().ToLowerInvariant()
        # Usa basename para tolerar .sha256 gerado com caminho absoluto no Linux.
        $nomeArquivo = (Split-Path -Leaf $partes[1].Trim()) -replace '^\*', ''
        $arquivo = Join-Path -Path $checksumFile.DirectoryName -ChildPath $nomeArquivo

        if (-not (Test-Path -LiteralPath $arquivo -PathType Leaf)) {
            throw "Arquivo do checksum ausente: $arquivo"
        }

        $real = (Get-FileHash -LiteralPath $arquivo -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($real -ne $esperado) {
            throw "CORRUPCAO DETECTADA: $arquivo (esperado $esperado, obtido $real)"
        }
        $verificados++
    }
}

Write-Host "[$(Get-Date -Format o)] [sync] OK: $verificados arquivo(s) com SHA256 validado"
