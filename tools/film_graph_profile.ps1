param(
    [Parameter(Mandatory)][string]$Bundle,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_-]+$')][string]$Label,
    [ValidateRange(12, 2000)][int]$Count = 200,
    [ValidateRange(1, 30)][int]$Seconds = 22,
    [ValidateRange(1, 10)][int]$Repeat = 3,
    [ValidateRange(0, 30)][int]$Cycles = 0,
    [ValidateSet('production', 'widget', 'picture', 'texture', 'image', 'rect', 'clip')]
    [string]$Mode = 'production',
    [switch]$Visual,
    [string]$PresentMon
)

$ErrorActionPreference = 'Stop'
$Bundle = (Resolve-Path -LiteralPath $Bundle).Path
if ((Split-Path $Bundle -Leaf) -notlike 'graph-profile-lab-*') {
    throw 'Use a copied graph-profile-lab-* Windows bundle'
}
$executable = Join-Path $Bundle 'streampath.exe'
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
if ($PresentMon) { $PresentMon = (Resolve-Path -LiteralPath $PresentMon).Path }
if ($Cycles -gt 0 -and ($Mode -ne 'production' -or $PresentMon)) {
    throw 'Lifecycle runs require the production fixture without ETW'
}

foreach ($index in 1..$Repeat) {
    $run = "$Label-$index"
    if ($Visual) { $run += '-visual' }
    $name = "$Count-$run"
    $probeArgs = @($Count, $run, $Seconds, $Cycles)
    $failure = "failure-$name.log"
    if ($Mode -ne 'production') {
        $name = "render-$Mode-$name"
        $probeArgs = @('render', $Mode, $Count, $Seconds, $run)
        $failure = 'failure-render.log'
    }
    $timings = Join-Path $Bundle "$name.json"
    if (Test-Path -LiteralPath $timings) { throw "Run label already exists: $name" }
    # 被测窗口需要参与桌面合成；仅将 ETW 采集器隐藏。
    $process = Start-Process -FilePath $executable -WorkingDirectory $Bundle `
        -ArgumentList $probeArgs -WindowStyle Normal -PassThru
    $capture = $null
    $traceName = "StreamPathGraph-$($process.Id)"
    try {
        if ($PresentMon) {
            $output = Join-Path $OutputDirectory "$name-etw.csv"
            $captureArgs = @(
                '--process_id', $process.Id, '--terminate_on_proc_exit',
                '--timed', 120, '--terminate_after_timed',
                '--no_console_stats', '--no_track_input', '--qpc_time_ms',
                '--session_name', $traceName,
                '--output_file', ('"{0}"' -f $output)
            )
            $capture = Start-Process -FilePath $PresentMon -ArgumentList $captureArgs `
                -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput (Join-Path $OutputDirectory "$name-etw-console.log") `
                -RedirectStandardError (Join-Path $OutputDirectory "$name-etw.log")
        }
        if (!$process.WaitForExit(130000 + $Cycles * ($Seconds + 3) * 1000)) {
            throw "Probe timed out: $name"
        }
        if ($process.ExitCode -ne 0) {
            $failurePath = Join-Path $Bundle $failure
            if (Test-Path -LiteralPath $failurePath) {
                Copy-Item -LiteralPath $failurePath -Destination (Join-Path $OutputDirectory "$name-failure.log")
            }
            throw "Probe $name exited with code $($process.ExitCode)"
        }
        Copy-Item -LiteralPath $timings -Destination $OutputDirectory
        if ($Visual) {
            Get-ChildItem -LiteralPath $Bundle -Filter "$name-*.png" -File |
                Copy-Item -Destination $OutputDirectory
        }
        Write-Output "Recorded $name (PID $($process.Id))"
    } finally {
        if (!$process.HasExited) { Stop-Process -Id $process.Id }
        if ($capture -and !$capture.WaitForExit(5000)) {
            Stop-Process -Id $capture.Id
        }
        if ($capture) {
            & $PresentMon --session_name $traceName --terminate_existing_session 2>&1 |
                Out-File -LiteralPath (Join-Path $OutputDirectory "$name-etw-cleanup.log")
        }
    }
}
