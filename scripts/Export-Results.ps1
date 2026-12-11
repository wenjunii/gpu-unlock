param([string]$LocalReportPath=(Join-Path (Split-Path $PSScriptRoot -Parent) 'test-v2.1.11/startup-final-verification.json'))
$ErrorActionPreference='Stop'
$taskRoot=Split-Path $PSScriptRoot -Parent
if(-not (Test-Path -LiteralPath $LocalReportPath -PathType Leaf)) { Write-Output 'No private final report; retained the published aggregate.'; return }
$taskReport=Get-Content -LiteralPath $LocalReportPath -Raw | ConvertFrom-Json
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
