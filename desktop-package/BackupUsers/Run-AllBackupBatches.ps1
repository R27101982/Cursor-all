#Requires -Version 5.1
# Night run (00:00): run ALL BatchRun*.ffs_batch in BackupBatch, one by one.
# Writes last-backup-report.json for morning Pachca. Does NOT send to Pachca.
#
# Important: FreeFileSync often hangs on sync.ffs_lock dialogs. This script:
# 1) forces AutoClose + IgnoreErrors in each .ffs_batch before run
# 2) kills a hung FreeFileSync (no CPU progress) and continues the queue

$ErrorActionPreference = 'Stop'

# --- configure ---
$BatchDir     = 'C:\Users\admin\Desktop\BackupUsers\BackupBatch'
$FreeFileSync = 'C:\Program Files\FreeFileSync\FreeFileSync.exe'
$LogDir       = 'C:\Users\admin\Desktop\BackupUsers\BackupBatch\BackupBatchLogs'
$TimeoutSec   = 6 * 60 * 60
$IdleHangSec  = 180   # if FFS CPU does not grow for this long -> treat as hung dialog
$GapSec       = 3
$ReportPath   = Join-Path $LogDir 'last-backup-report.json'
# --- end configure ---

if (-not (Test-Path -LiteralPath $FreeFileSync)) { throw "FreeFileSync not found: $FreeFileSync" }
if (-not (Test-Path -LiteralPath $BatchDir)) { throw "Batch folder not found: $BatchDir" }
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$runLog = Join-Path $LogDir ("run_{0}.log" -f $stamp)
$startedAt = Get-Date
$jobs = New-Object System.Collections.Generic.List[object]

function Write-Log([string]$Message) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $runLog -Value $line -Encoding UTF8
    Write-Host $line
}

function Stop-FreeFileSync {
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -like 'FreeFileSync*' -or $_.ProcessName -like 'ffs_*' } |
        ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
    Start-Sleep -Seconds 1
}

function Get-UserFromBatchName([string]$BaseName) {
    if ($BaseName -match '(?i)^BatchRun(.+)$') { return $Matches[1] }
    return $BaseName
}

function Test-IsBenignSourceError([string]$Text) {
    if (-not $Text) { return $true }
    if ($Text -match 'sync\.ffs_lock') { return $true }
    if ($Text -match 'sync\.ffs_db') { return $true }
    if ($Text -match 'ERROR_ACCESS_DENIED' -and $Text -match 'sync\.ffs_') { return $true }
    return $false
}

function Ensure-BatchUnattended([string]$BatchPath) {
    # Make the job unattended: ignore errors + auto-close, so FFS never waits for a click.
    # ErrorDialog only accepts Show/Cancel - any other value makes FFS reject the config.
    try {
        [xml]$xml = Get-Content -LiteralPath $BatchPath -Encoding UTF8
    } catch {
        Write-Log ("WARN cannot read XML {0}: {1}" -f $BatchPath, $_.Exception.Message)
        return
    }

    $root = $xml.DocumentElement
    if (-not $root) { return }

    $changed = $false

    $errors = $root.SelectSingleNode('Errors')
    if (-not $errors) {
        $errors = $xml.CreateElement('Errors')
        [void]$root.AppendChild($errors)
        $changed = $true
    }
    if ($errors.GetAttribute('Ignore') -ne 'true') { $errors.SetAttribute('Ignore', 'true'); $changed = $true }
    if (-not $errors.GetAttribute('Retry')) { $errors.SetAttribute('Retry', '0'); $changed = $true }
    if (-not $errors.GetAttribute('Delay')) { $errors.SetAttribute('Delay', '5'); $changed = $true }

    $batch = $root.SelectSingleNode('Batch')
    if (-not $batch) {
        $batch = $xml.CreateElement('Batch')
        [void]$root.AppendChild($batch)
        $changed = $true
    }

    $prog = $batch.SelectSingleNode('ProgressDialog')
    if (-not $prog) {
        $prog = $xml.CreateElement('ProgressDialog')
        [void]$batch.AppendChild($prog)
        $changed = $true
    }
    if ($prog.GetAttribute('Minimized') -ne 'true') { $prog.SetAttribute('Minimized', 'true'); $changed = $true }
    if ($prog.GetAttribute('AutoClose') -ne 'true') { $prog.SetAttribute('AutoClose', 'true'); $changed = $true }

    $errDlg = $batch.SelectSingleNode('ErrorDialog')
    if (-not $errDlg) {
        $errDlg = $xml.CreateElement('ErrorDialog')
        [void]$batch.AppendChild($errDlg)
        $changed = $true
    }
    if ($errDlg.InnerText -ne 'Show' -and $errDlg.InnerText -ne 'Cancel') {
        $errDlg.InnerText = 'Show'
        $changed = $true
    }

    # Versioning and the backup copy must use the local disk. \\LS1\Backup goes
    # through the share, which denies creating folders, so FreeFileSync skips the overwrite.
    $localBackup = 'C:\Users\admin\Desktop\Backup'
    $sharePrefix = '\\LS1\Backup'
    foreach ($node in @($root.SelectNodes('//VersioningFolder') + $root.SelectNodes('//Pair/Right'))) {
        $text = [string]$node.InnerText
        if (-not $text) { continue }
        if (-not $text.StartsWith($sharePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $node.InnerText = $localBackup + $text.Substring($sharePrefix.Length)
        Write-Log ("     local path {0}" -f $node.InnerText)
        $changed = $true
    }

    if (-not $changed) {
        Write-Log '     batch already unattended (no change)'
        return
    }

    $backup = $BatchPath + '.bak'
    if (-not (Test-Path -LiteralPath $backup)) {
        Copy-Item -LiteralPath $BatchPath -Destination $backup -Force
        Write-Log ("     original saved as {0}" -f $backup)
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = $utf8NoBom
    $settings.Indent = $true
    $writer = [System.Xml.XmlWriter]::Create($BatchPath, $settings)
    try {
        $xml.Save($writer)
    } finally {
        $writer.Dispose()
    }

    try {
        [xml]$check = Get-Content -LiteralPath $BatchPath -Encoding UTF8
        if (-not $check.DocumentElement) { throw 'empty document' }
        Write-Log '     patched unattended flags (IgnoreErrors + AutoClose)'
    } catch {
        Copy-Item -LiteralPath $backup -Destination $BatchPath -Force
        Write-Log ("WARN patch invalid, restored original: {0}" -f $_.Exception.Message)
    }
}

function Get-FreeFileSyncProcesses {
    return @(Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -like 'FreeFileSync*' -or $_.ProcessName -like 'ffs_*' })
}

function Wait-FreeFileSyncProcess {
    # Waits for the started PID AND any other FreeFileSync process it may have spawned,
    # otherwise the next Stop-FreeFileSync would kill a sync that is still running.
    param(
        [Parameter(Mandatory=$true)]$Process,
        [int]$TimeoutSec,
        [int]$IdleHangSec
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastCpu = -1.0
    $idleSince = Get-Date

    while ($true) {
        if ((Get-Date) -ge $deadline) { return 'TIMEOUT' }

        $alive = $false
        try {
            $Process.Refresh()
            $alive = -not $Process.HasExited
        } catch { $alive = $false }

        $others = @(Get-FreeFileSyncProcesses)
        if (-not $alive -and $others.Count -eq 0) { return 'EXIT' }

        $cpu = 0.0
        if ($alive) {
            try { $cpu += [double]$Process.TotalProcessorTime.TotalSeconds } catch { }
        }
        foreach ($o in $others) {
            try { $cpu += [double]$o.TotalProcessorTime.TotalSeconds } catch { }
        }

        if ($cpu -gt ($lastCpu + 0.05)) {
            $lastCpu = $cpu
            $idleSince = Get-Date
        } elseif (((Get-Date) - $idleSince).TotalSeconds -ge $IdleHangSec) {
            return 'HUNG'
        }

        Start-Sleep -Seconds 5
    }
}

function Invoke-FfsBatch {
    param(
        [Parameter(Mandatory=$true)][string]$BatchPath,
        [Parameter(Mandatory=$true)][string]$Tag
    )

    $outFile = Join-Path $LogDir ("ffs_{0}_{1}.out.txt" -f $Tag, $stamp)
    $errFile = Join-Path $LogDir ("ffs_{0}_{1}.err.txt" -f $Tag, $stamp)
    $t0 = Get-Date

    # FFS writes its JSON result to stdout; redirects require -NoNewWindow
    $p = Start-Process -FilePath $FreeFileSync `
        -ArgumentList ("`"{0}`"" -f $BatchPath) `
        -RedirectStandardOutput $outFile `
        -RedirectStandardError $errFile `
        -PassThru `
        -NoNewWindow

    if (-not $p) { throw 'Start-Process returned null' }
    Write-Log ("     started PID {0}" -f $p.Id)

    $waitResult = Wait-FreeFileSyncProcess -Process $p -TimeoutSec $TimeoutSec -IdleHangSec $IdleHangSec
    Write-Log ("     wait result: {0}" -f $waitResult)

    $exitCode = -1
    if ($waitResult -eq 'EXIT' -or $waitResult -eq 'GONE') {
        try { $p.WaitForExit() } catch { }
        try {
            if ($null -ne $p.ExitCode) { $exitCode = [int]$p.ExitCode }
        } catch { $exitCode = -1 }
        $meaning = switch ($exitCode) {
            0 { 'success' }
            1 { 'warnings' }
            2 { 'errors' }
            3 { 'cancelled' }
            -1 { 'unknown' }
            default { 'unknown' }
        }
        Write-Log ("     exit code {0} ({1}), {2}s" -f $exitCode, $meaning, [int]((Get-Date) - $t0).TotalSeconds)
    }

    return [pscustomobject]@{
        Wait     = $waitResult
        ExitCode = $exitCode
        OutFile  = $outFile
        ErrFile  = $errFile
        Seconds  = [int]((Get-Date) - $t0).TotalSeconds
    }
}

function Read-FfsResultJson([string]$OutFile) {
    # FreeFileSync prints the real result as JSON on stdout. The process exit code
    # stays empty (-1) for this GUI program, so the JSON is the result that counts.
    if (-not (Test-Path -LiteralPath $OutFile)) { return $null }
    $raw = Get-Content -LiteralPath $OutFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $raw) { $raw = Get-Content -LiteralPath $OutFile -Raw -Encoding Default -ErrorAction SilentlyContinue }
    if (-not $raw) { return $null }
    $raw = $raw.TrimStart([char]0xFEFF).Trim()
    $start = $raw.IndexOf('{')
    $end = $raw.LastIndexOf('}')
    if ($start -lt 0 -or $end -le $start) { return $null }
    try {
        return ($raw.Substring($start, $end - $start + 1) | ConvertFrom-Json)
    } catch {
        Write-Log ("     WARN result JSON unreadable: {0}" -f $_.Exception.Message)
        return $null
    }
}

function Get-FfsLogProblems([string]$LogFile) {
    # Reads the HTML/text log of THIS job only. Returns whether the file was read
    # and the error lines that are not the expected read-only lock/database noise.
    $none = [pscustomobject]@{ Found = $false; Problems = @() }
    if (-not $LogFile) { return $none }
    if (-not (Test-Path -LiteralPath $LogFile)) { return $none }

    $raw = Get-Content -LiteralPath $LogFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $raw) { $raw = Get-Content -LiteralPath $LogFile -Raw -Encoding Default -ErrorAction SilentlyContinue }
    if (-not $raw) { return $none }

    $text = $raw -replace '(?s)<script[^>]*>.*?</script>', '' -replace '(?s)<style[^>]*>.*?</style>', ''
    $text = $text -replace '<[^>]+>', "`n"
    $text = [System.Net.WebUtility]::HtmlDecode($text)

    $ruErr = -join ([char[]]@(0x043E,0x0448,0x0438,0x0431))
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($text -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t) { continue }
        $isError = $t -match '(?i)error' -or $t -match $ruErr -or $t -match 'ERROR_[A-Z0-9_]+'
        if (-not $isError) { continue }
        if (Test-IsBenignSourceError $t) { continue }
        if ($t.Length -gt 240) { $t = $t.Substring(0, 240) }
        if ($found -notcontains $t) { $found.Add($t) | Out-Null }
        if ($found.Count -ge 8) { break }
    }
    return [pscustomobject]@{ Found = $true; Problems = $found.ToArray() }
}

function Get-FfsOutcome($Data, $LogInfo) {
    # success / warning with zero errors is a completed sync.
    # error is a failure, unless every logged error is the ignored lock noise.
    if (-not $Data -or -not $Data.syncResult) {
        return [pscustomobject]@{ Status = 'FAIL'; Messages = @('FreeFileSync returned no result') }
    }
    $result = [string]$Data.syncResult
    $errors = 0
    if ($null -ne $Data.errors) { $errors = [int]$Data.errors }

    if ($result -eq 'cancelled') {
        return [pscustomobject]@{ Status = 'FAIL'; Messages = @('Synchronization was cancelled') }
    }
    if ($result -eq 'success' -or ($result -eq 'warning' -and $errors -eq 0)) {
        return [pscustomobject]@{ Status = 'OK'; Messages = @() }
    }
    if ($LogInfo -and $LogInfo.Found -and @($LogInfo.Problems).Count -eq 0) {
        return [pscustomobject]@{ Status = 'OK'; Messages = @() }
    }
    if ($LogInfo -and @($LogInfo.Problems).Count -gt 0) {
        return [pscustomobject]@{ Status = 'FAIL'; Messages = @($LogInfo.Problems) }
    }
    return [pscustomobject]@{
        Status   = 'FAIL'
        Messages = @(("FreeFileSync reported {0} errors" -f $errors))
    }
}

function Measure-FfsResult([string]$OutFile) {
    $data = Read-FfsResultJson $OutFile
    $logInfo = $null
    if ($data) {
        $total = 0
        $done = 0
        $warn = 0
        $err = 0
        if ($null -ne $data.totalItems) { $total = [int]$data.totalItems }
        if ($null -ne $data.processedItems) { $done = [int]$data.processedItems }
        if ($null -ne $data.warnings) { $warn = [int]$data.warnings }
        if ($null -ne $data.errors) { $err = [int]$data.errors }
        Write-Log ("     result={0} errors={1} warnings={2} copied={3}/{4} time={5}s" -f `
            $data.syncResult, $err, $warn, $done, $total, $data.totalTimeSec)
        if ($data.logFile) { $logInfo = Get-FfsLogProblems ([string]$data.logFile) }
    } else {
        Write-Log '     result JSON missing'
    }
    $outcome = Get-FfsOutcome $data $logInfo
    return [pscustomobject]@{
        Status   = $outcome.Status
        Messages = @($outcome.Messages)
        Data     = $data
    }
}

Write-Log ("START batch folder: {0}" -f $BatchDir)

$allBatch = @(Get-ChildItem -LiteralPath $BatchDir -File -ErrorAction Stop |
    Where-Object { $_.Extension -match '^\.ffs_batch$' })
$batches = @($allBatch | Where-Object { $_.BaseName -like 'BatchRun*' } | Sort-Object Name)

Write-Log ("Found .ffs_batch total: {0}" -f $allBatch.Count)
if ($allBatch.Count -gt 0) {
    Write-Log ("All batch files: {0}" -f (($allBatch | ForEach-Object { $_.Name }) -join ', '))
}
Write-Log ("Queue ({0}): {1}" -f $batches.Count, (($batches | ForEach-Object { $_.Name }) -join ', '))

if ($batches.Count -eq 0) {
    Write-Log 'No BatchRun*.ffs_batch files to run'
}

$index = 0
foreach ($b in $batches) {
    $index++
    $user = Get-UserFromBatchName $b.BaseName
    Write-Log ("RUN [{0}/{1}] {2} (user {3})" -f $index, $batches.Count, $b.FullName, $user)
    $jobStart = Get-Date

    $rawErrors = New-Object System.Collections.Generic.List[string]
    $status = 'FAIL'
    $exitCode = -1
    $syncResult = ''
    $copiedItems = $null
    $seenItems = $null

    try {
        Stop-FreeFileSync
        Start-Sleep -Seconds $GapSec

        Ensure-BatchUnattended -BatchPath $b.FullName

        $run = Invoke-FfsBatch -BatchPath $b.FullName -Tag $b.BaseName
        $waitResult = $run.Wait
        $exitCode = $run.ExitCode
        $outFile = $run.OutFile
        $errFile = $run.ErrFile

        # A run that exits in a few seconds without the result JSON was rejected
        # (bad config). Restore the saved original and try once more.
        $backup = $b.FullName + '.bak'
        if ($waitResult -eq 'EXIT' -and -not (Read-FfsResultJson $outFile) -and
            $run.Seconds -lt 20 -and (Test-Path -LiteralPath $backup)) {
            Write-Log ("     failed in {0}s - restoring original config and retrying" -f $run.Seconds)
            Copy-Item -LiteralPath $backup -Destination $b.FullName -Force
            Stop-FreeFileSync
            Start-Sleep -Seconds $GapSec
            $run = Invoke-FfsBatch -BatchPath $b.FullName -Tag ($b.BaseName + '_retry')
            $waitResult = $run.Wait
            $exitCode = $run.ExitCode
            $outFile = $run.OutFile
            $errFile = $run.ErrFile
        }

        if ($waitResult -eq 'HUNG' -or $waitResult -eq 'TIMEOUT') {
            Write-Log ("     {0} - stop FreeFileSync and continue queue" -f $waitResult)
            Stop-FreeFileSync
        }

        $judged = Measure-FfsResult $outFile
        $status = $judged.Status
        foreach ($m in @($judged.Messages)) {
            if ($m) { $rawErrors.Add([string]$m) | Out-Null }
        }
        if ($judged.Data) {
            $syncResult = [string]$judged.Data.syncResult
            if ($null -ne $judged.Data.processedItems) { $copiedItems = [int]$judged.Data.processedItems }
            if ($null -ne $judged.Data.totalItems) { $seenItems = [int]$judged.Data.totalItems }
        } elseif ($waitResult -eq 'HUNG' -or $waitResult -eq 'TIMEOUT') {
            $rawErrors.Add(("FreeFileSync {0} before writing a result" -f $waitResult)) | Out-Null
        }

        if ($status -eq 'OK') {
            Write-Log ("OK   {0} {1} copied={2}/{3}" -f $b.Name, $syncResult, $copiedItems, $seenItems)
        } else {
            Write-Log ("FAIL {0} {1}" -f $b.Name, $syncResult)
            foreach ($m in (@($judged.Messages) | Select-Object -First 5)) {
                Write-Log ("     ! {0}" -f $m)
            }
        }
    } catch {
        $status = 'FAIL'
        $msg = $_.Exception.Message
        $rawErrors.Add($msg) | Out-Null
        Write-Log ("ERROR {0}: {1}" -f $b.Name, $msg)
        Stop-FreeFileSync
    }

    Stop-FreeFileSync
    Start-Sleep -Seconds $GapSec

    $sec = [int]((Get-Date) - $jobStart).TotalSeconds
    $jobs.Add([pscustomobject]@{
        User          = $user
        Batch         = $b.Name
        Status        = $status
        ExitCode      = $exitCode
        SyncResult    = $syncResult
        CopiedItems   = $copiedItems
        SeenItems     = $seenItems
        DurationSec   = $sec
        StartedLocal  = $jobStart.ToString('yyyy-MM-dd HH:mm:ss')
        FinishedLocal = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Errors        = @($rawErrors | Where-Object { -not (Test-IsBenignSourceError $_) })
        IgnoredNoise  = @($rawErrors | Where-Object { Test-IsBenignSourceError $_ })
    }) | Out-Null
}

$finishedAt = Get-Date
$failCount = @($jobs | Where-Object { $_.Status -ne 'OK' }).Count

$report = [pscustomobject]@{
    Server        = $env:COMPUTERNAME
    RunDate       = $startedAt.ToString('yyyy-MM-dd')
    StartedLocal  = $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
    FinishedLocal = $finishedAt.ToString('yyyy-MM-dd HH:mm:ss')
    DurationSec   = [int]($finishedAt - $startedAt).TotalSeconds
    JobsTotal     = $jobs.Count
    JobsFailed    = $failCount
    RunLog        = $runLog
    Jobs          = $jobs.ToArray()
}

$json = $report | ConvertTo-Json -Depth 8
Set-Content -LiteralPath $ReportPath -Value $json -Encoding UTF8
$datedReport = Join-Path $LogDir ("backup-report_{0}.json" -f $startedAt.ToString('yyyy-MM-dd'))
Set-Content -LiteralPath $datedReport -Value $json -Encoding UTF8

Write-Log ("REPORT {0}" -f $ReportPath)
Write-Log ("DONE jobs={0} failed={1}" -f $jobs.Count, $failCount)
Write-Log 'EXIT'

if ($failCount -gt 0) { exit 1 } else { exit 0 }
