# =============================================================================
# MeGusta - Registro unico da tarefa Windows de copia local do backup
# =============================================================================
# Executar uma vez, como Administrador, na estacao do operador:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\registrar-tarefa-local.ps1
# Gatilhos: diario as 03:00 (cobre o incremental de domingo 23:59) e dia 01 as
# 00:30 (apos o full da meia-noite).
# =============================================================================

$ErrorActionPreference = 'Stop'

$script = (Resolve-Path -Path (Join-Path $PSScriptRoot 'sincronizar-backup-local.ps1')).Path
$argument = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $script

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
$diario = New-ScheduledTaskTrigger -Daily -At '03:00'
$mensal = New-ScheduledTaskTrigger -Monthly -DaysOfMonth 1 -At '00:30'

$task = New-ScheduledTask -Action $action -Trigger @($diario, $mensal) -Description 'Copia local e validacao SHA256 dos backups MeGusta'

Unregister-ScheduledTask -TaskName 'MeGusta-Backup-Local' -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName 'MeGusta-Backup-Local' -InputObject $task -RunLevel Highest | Out-Null

Write-Host "Tarefa 'MeGusta-Backup-Local' registrada."
Write-Host "Executar agora: Start-ScheduledTask -TaskName 'MeGusta-Backup-Local'"
Write-Host "Historico: Get-ScheduledTaskInfo -TaskName 'MeGusta-Backup-Local'"
