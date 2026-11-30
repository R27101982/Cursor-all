#Requires -Version 5.1
# Morning 09:00: one Pachca message for the latest backup run.
# Counts done and failed jobs. Names are listed only for jobs that did not finish.

$ErrorActionPreference = 'Stop'

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogDir     = 'C:\Users\admin\Desktop\BackupUsers\BackupBatch\BackupBatchLogs'
$ConfigPath = Join-Path $ScriptDir 'pachca-config.ps1'
$Sender     = Join-Path $ScriptDir 'Send-PachcaMessage.ps1'

if (-not (Test-Path -LiteralPath $LogDir)) {
    throw "Log folder not found: $LogDir"
}
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Missing $ConfigPath"
}
if (-not (Test-Path -LiteralPath $Sender)) {
    throw "Missing $Sender"
}

. $ConfigPath

function Get-LatestReportFile([string]$Folder) {
    $files = @()
    $last = Join-Path $Folder 'last-backup-report.json'
    if (Test-Path -LiteralPath $last) {
        $files += Get-Item -LiteralPath $last
    }
    $files += @(Get-ChildItem -LiteralPath $Folder -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'backup-report_*.json' })
    return @($files | Sort-Object LastWriteTime, FullName -Descending | Select-Object -First 1)
}

function Get-Clock([string]$Stamp) {
    if ($Stamp -match '\s(\d{2}:\d{2}:\d{2})$') { return $Matches[1] }
    if ($Stamp -match '^(\d{2}:\d{2}:\d{2})$') { return $Matches[1] }
    if ($Stamp) { return $Stamp }
    return '00:00:00'
}

function Get-FailReason($Job) {
    $clean = @()
    foreach ($e in @($Job.Errors)) {
        if (-not $e) { continue }
        $text = [string]$e
        if ($text -match 'sync\.ffs_lock|sync\.ffs_db') { continue }
        $clean += $text.Trim()
    }
    if ($clean.Count -eq 0) { return 'no details' }
    $reason = ($clean | Select-Object -First 2) -join '; '
    if ($reason.Length -gt 240) { $reason = $reason.Substring(0, 240) }
    return $reason
}

$reportFile = Get-LatestReportFile $LogDir
if (-not $reportFile) {
    throw "No backup report in $LogDir"
}

Write-Host ("Using report {0} (written {1})" -f $reportFile.FullName, $reportFile.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))

$report = Get-Content -LiteralPath $reportFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
$jobs = @($report.Jobs | Where-Object { $_ -and $_.User })
$done = @($jobs | Where-Object { $_.Status -eq 'OK' })
$failed = @($jobs | Where-Object { $_.Status -ne 'OK' })

$okMark   = [System.Char]::ConvertFromUtf32(0x1F7E2)
$failMark = [System.Char]::ConvertFromUtf32(0x1F534)

$date = [string]$report.RunDate
if (-not $date) { $date = $reportFile.LastWriteTime.ToString('yyyy-MM-dd') }
$start = Get-Clock ([string]$report.StartedLocal)
$duration = 0
if ($null -ne $report.DurationSec) { $duration = [int]$report.DurationSec }

$mark = $okMark
if ($failed.Count -gt 0 -or $jobs.Count -eq 0) { $mark = $failMark }
$failedLine = "Failed: {0} {1}" -f $failed.Count, $mark

$blocks = New-Object System.Collections.Generic.List[string]
if ($PachcaNotifyPrefix) { $blocks.Add($PachcaNotifyPrefix) | Out-Null }

$summary = @(
    ("Date: {0}" -f $date)
    ("Time: {0} ({1}s)" -f $start, $duration)
    ("Done: {0}" -f $done.Count)
    $failedLine
) -join "`n"
$blocks.Add($summary) | Out-Null

if ($jobs.Count -eq 0) {
    $blocks.Add(("Errors: no backup jobs in {0}" -f $reportFile.Name)) | Out-Null
}

foreach ($j in ($failed | Sort-Object User)) {
    $block = @(
        ("User: {0}" -f $j.User)
        ("Errors: {0}" -f (Get-FailReason $j))
    ) -join "`n"
    $blocks.Add($block) | Out-Null
}

$text = ($blocks -join "`n`n")
& $Sender -Message $text -ConfigPath $ConfigPath
Write-Host 'Morning Pachca report sent.'
