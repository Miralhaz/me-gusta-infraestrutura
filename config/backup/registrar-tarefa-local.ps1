# =============================================================================
# MeGusta - Registro unico da tarefa Windows de copia local do backup
# =============================================================================
# Executar uma vez, como Administrador, na estacao do operador:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\registrar-tarefa-local.ps1
# Gatilhos: diario as 00:30 (apos o full do dia 01, 00:00 UTC) e diario as 03:00
# (cobre o incremental de domingo, 23:59 UTC). Sync e idempotente.
# =============================================================================

$ErrorActionPreference = 'Stop'

$script = (Resolve-Path -Path (Join-Path $PSScriptRoot 'sincronizar-backup-local.ps1')).Path
$argument = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $script

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
# Daily (compativel com PowerShell 5.1; -Monthly nao existe nesse cmdlet).
# 00:30 cobre o full do dia 01 (00:00 UTC) e 03:00 cobre o incremental de domingo (23:59 UTC).
$triggerPosFull = New-ScheduledTaskTrigger -Daily -At '00:30'
$triggerPosIncremental = New-ScheduledTaskTrigger -Daily -At '03:00'
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest

Unregister-ScheduledTask -TaskName 'MeGusta-Backup-Local' -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName 'MeGusta-Backup-Local' -Action $action -Trigger @($triggerPosFull, $triggerPosIncremental) -Principal $principal -Description 'Copia local e validacao SHA256 dos backups MeGusta' -Force | Out-Null

Write-Host "Tarefa 'MeGusta-Backup-Local' registrada."
Write-Host "Executar agora: Start-ScheduledTask -TaskName 'MeGusta-Backup-Local'"
Write-Host "Historico: Get-ScheduledTaskInfo -TaskName 'MeGusta-Backup-Local'"
