[CmdletBinding(DefaultParameterSetName='Protected')]
param(
    [Parameter(ParameterSetName='Protected')][ValidateNotNullOrEmpty()][string]$LocalReportPath,
    [Parameter(Mandatory,ParameterSetName='Short')][ValidateNotNullOrEmpty()][string]$ShortComparisonPath
)
$ErrorActionPreference='Stop'
$taskRoot=Split-Path $PSScriptRoot -Parent

function Assert-ExportableRun($Report) {
    if($Report.status -eq 'stopped') {
        throw 'Stopped-run diagnostics are private and cannot be exported.'
    }
}

# A short comparison is a separate, manually reviewed observation. Only emit
# numeric summaries. Never follow embedded paths or replace the protected run.
function Get-ShortNumber($Value) {
    if($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and $Value -isnot [decimal]) {
        throw 'Expected a JSON number in the short comparison.'
    }
    $n=[double]$Value
    if([double]::IsNaN($n) -or [double]::IsInfinity($n)) { throw 'Non-finite short result.' }
    return $n
}

function Get-ShortMedian($Mode,[int]$Count) {
    if((Get-ShortNumber $Mode.operations_per_round) -ne $Count -or
        $Mode.round_tflops -isnot [array] -or $Mode.round_tflops.Count -ne 3) {
        throw 'Short comparison requires three rounds with the expected sample counts.'
    }
    $rates=@($Mode.round_tflops | ForEach-Object { Get-ShortNumber $_ } | Sort-Object)
    if($rates[0] -le 0 -or $rates[1] -ne (Get-ShortNumber $Mode.median_tflops)) {
        throw 'Invalid short comparison median or round throughput.'
    }
    return $rates[1]
}

if($PSCmdlet.ParameterSetName -eq 'Short') {
    $short=Get-Content -LiteralPath $ShortComparisonPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-ExportableRun $short
    if($short -isnot [pscustomobject] -or $short.driver -isnot [string] -or
        $short.driver -cnotmatch '\A[0-9]{3}\.[0-9]{2}\z' -or
        $short.fp16_hash_match -isnot [bool] -or -not $short.fp16_hash_match -or
        (Get-ShortNumber $short.unlocked_timings_checked) -ne 66 -or
        (Get-ShortNumber $short.stock_fp16_timings_checked) -ne 180 -or
        (Get-ShortNumber $short.unlocked_thermal_or_brake_flags) -ne 0) {
        throw 'Short comparison evidence is incomplete or inconsistent.'
    }
    $stock=Get-ShortMedian $short.stock_first_ten_fp16 10
    $fp16=Get-ShortMedian $short.unlocked.fp16 10
    $bf16=Get-ShortMedian $short.unlocked.bf16 10
    $fp32=Get-ShortMedian $short.unlocked.fp32_control 2
    $gain=100*($fp16/$stock-1)
    $peakC=Get-ShortNumber $short.unlocked_peak_c
    $peakW=Get-ShortNumber $short.unlocked_peak_power_reading_w
    if($peakC -le 0 -or $peakC -ge 60 -or $peakW -le 0 -or
        [math]::Abs($gain-(Get-ShortNumber $short.fp16_gain_percent)) -gt 0.0001) {
        throw 'Invalid short comparison gain or telemetry.'
    }
    $culture=[Globalization.CultureInfo]::InvariantCulture
    [string]::Format($culture,'Short test on driver {0}. Peak readings were {1} C and {2:F2} W.',$short.driver,$peakC,$peakW)
    ''
    '| Mode | Stock TFLOPS | Unlocked TFLOPS | Change |'
    '| --- | ---: | ---: | ---: |'
    [string]::Format($culture,'| FP16, first 10 per round | {0:F2} | {1:F2} | {2:+0.0;-0.0;0.0}% |',$stock,$fp16,$gain)
    [string]::Format($culture,'| BF16 | Unavailable | {0:F2} | Unavailable |',$bf16)
    [string]::Format($culture,'| Strict FP32 | Unavailable | {0:F2} | Unavailable |',$fp32)
    return
}

if(-not $PSBoundParameters.ContainsKey('LocalReportPath')) {
    $LocalReportPath=Join-Path $taskRoot 'test-v2.1.11/startup-final-verification.json'
}
if(-not (Test-Path -LiteralPath $LocalReportPath -PathType Leaf)) { Write-Output 'No private final report; retained the published aggregate.'; return }
$taskReport=Get-Content -LiteralPath $LocalReportPath -Raw | ConvertFrom-Json
Assert-ExportableRun $taskReport
if($taskReport.State -isnot [string] -or $taskReport.State -ne 'Complete') { throw 'Only a completed protected-startup report may be exported.' }
$taskRestart=$taskReport.ProtectedRestart
$taskSecurity=$taskReport.Security
if($taskRestart.UserConfirmedNoRecoveryPrompt -isnot [bool]) {
    throw 'Recovery confirmation must be Boolean.'
}
if(@($taskSecurity.TPMPCRProfiles).Count -ne 1) {
    throw 'An unambiguous TPM profile is required.'
}
# Select the public fields and preserve their types for validation.
$taskCompletedUtc=([datetimeoffset]$taskReport.CompletedUtc).ToUniversalTime()
$taskPublic=[ordered]@{
    schema_version=1
    verified_at_utc=$taskCompletedUtc.ToString('o')
    platform=[ordered]@{
        laptop=$taskReport.Computer
        gpu=$taskReport.GPU
        driver=$taskReport.Driver
        unlocker=$taskReport.UnlockerVersion
    }
    setup=[ordered]@{
        automatic_startup=$taskReport.AutomaticStartupVerified
        usb_required=$taskReport.USBRequired
        graphics_mode=$taskReport.GraphicsMode
        fast_startup_enabled=$taskReport.WindowsFastStartupEnabled
        secure_boot=$taskSecurity.SecureBoot
        bitlocker_protection=$taskSecurity.BitLockerProtection
        encryption_percent=$taskSecurity.EncryptionPercentage
        memory_integrity=$taskSecurity.MemoryIntegrity
        shim_verification=$taskSecurity.ShimSignatureVerificationActive
        tpm_pcrs=@($taskSecurity.TPMPCRProfiles[0].PCRs)
        pcr_policy_manually_modified=$taskSecurity.PCRPolicyManuallyModified
    }
    validation=[ordered]@{
        protected_restart_before=$taskRestart.Before
        protected_restart_after=$taskRestart.After
        recovery_prompt_observed=(-not $taskRestart.UserConfirmedNoRecoveryPrompt)
        suspension_requested=$taskRestart.AgentRequestedSuspension
        numerical_checks=$taskReport.NumericalChecks
    }
    performance=@($taskReport.Performance | ForEach-Object {
        [ordered]@{
            mode=$_.Mode
            stock_tflops=$_.StockTFLOPS
            unlocked_tflops=$_.SecureBootTFLOPS
            gain_percent=$_.GainPercent
            sample_hash_matched=$_.SampleHashMatches
        }
    })
    observations=[ordered]@{
        peak_temperature_c=$taskReport.PeakTemperatureC
        peak_power_w=$taskReport.PeakPowerW
        thermal_slowdown_samples=$taskReport.ThermalSlowdownSamples
        gpu_whea_warnings_errors=$taskReport.GPUOrWHEAWarningsErrors
        known_warning=$taskReport.KnownWarning
    }
    limitations=@($taskReport.Limitations)
}

$taskText=(($taskPublic | ConvertTo-Json -Depth 8 -WarningAction Stop) -replace "`r`n","`n")+"`n"
& (Join-Path $PSScriptRoot 'Validate-PublicProject.ps1') -ResultJson $taskText

$taskDestination=Join-Path $taskRoot 'docs/results.json'
$taskDocs=Get-Item -LiteralPath (Split-Path $taskDestination -Parent) -Force
if(-not $taskDocs.PSIsContainer -or ($taskDocs.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'The public results directory must be a regular directory.'
}
$taskComparable=$taskPublic | ConvertTo-Json -Depth 8 -Compress
$taskExists=Test-Path -LiteralPath $taskDestination
if($taskExists) {
    $taskCurrent=Get-Item -LiteralPath $taskDestination -Force
    if($taskCurrent.PSIsContainer -or ($taskCurrent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The public aggregate must be a regular file.'
    }
    $taskExisting=Get-Content -LiteralPath $taskDestination -Raw | ConvertFrom-Json
    # PS7 can decode date strings automatically; PS5 leaves them as strings.
    $taskExistingUtc=([datetimeoffset]$taskExisting.verified_at_utc).ToUniversalTime()
    if($taskExistingUtc -gt $taskCompletedUtc) { Write-Output 'Retained the newer published aggregate.'; return }
    $taskExisting.verified_at_utc=$taskExistingUtc.ToString('o')
    if(($taskExisting | ConvertTo-Json -Depth 8 -Compress) -ceq $taskComparable) { Write-Output 'Sanitized aggregate already current; no file rewrite.'; return }
}

# Write the complete validated data before switching the public file into place.
$taskScratch=Join-Path $taskRoot '.local/tmp'
foreach($dir in @((Join-Path $taskRoot '.local'),$taskScratch)) {
    if(-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $item=Get-Item -LiteralPath $dir -Force
    if(-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Export scratch must not traverse a link.'
    }
}
$taskTemp=Join-Path $taskScratch ('results-'+[guid]::NewGuid().ToString('N')+'.json.tmp')
$taskOwnsTemp=$false
try {
    $taskStream=[IO.File]::Open($taskTemp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    $taskOwnsTemp=$true
    try {
        $taskBytes=[Text.Encoding]::UTF8.GetBytes($taskText)
        $taskStream.Write($taskBytes,0,$taskBytes.Length)
        $taskStream.Flush($true)
    } finally { $taskStream.Dispose() }
    if($taskExists) {
        [IO.File]::Replace($taskTemp,$taskDestination,[NullString]::Value)
    } else {
        [IO.File]::Move($taskTemp,$taskDestination)
    }
} finally {
    if($taskOwnsTemp -and [IO.File]::Exists($taskTemp)) { [IO.File]::Delete($taskTemp) }
}
Write-Output 'Sanitized aggregate results updated.'
