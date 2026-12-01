# Read-only diagnostic. Missing/unavailable information is null, not an Off result.
param([ValidateRange(1,365)][int]$BootHistoryDays=14)

$ErrorActionPreference='Stop'
if($env:OS -ne 'Windows_NT') { throw 'This startup diagnostic requires Windows.' }

function Get-BenchmarkReference([string]$Path,[string[]]$NvidiaRows) {
    $data=Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $platform=$data.platform
    foreach($field in @('laptop','gpu','driver','unlocker')) {
        if($platform.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($platform.$field)) {
            throw 'Published benchmark metadata is incomplete.'
        }
    }
    if($data.schema_version -ne 1 -or $null -eq $data.verified_at_utc) {
        throw 'Published benchmark metadata is unsupported.'
    }

    # The public GPU name can include a VRAM suffix absent from nvidia-smi.
    $gpuName=$platform.gpu.Trim() -replace ',\s*\d+(?:\.\d+)?\s+(?:GB|GiB)$',''
    $observedDriver=$null
    $driverMatches=$null
    $matchingGpus=@($NvidiaRows | ConvertFrom-Csv -Header name,driver,display_active |
        Where-Object { ([string]$_.name).Trim() -ieq $gpuName })
    if($matchingGpus.Count -eq 1) {
        $driver=([string]$matchingGpus[0].driver).Trim()
        if($driver -match '^\d+(?:\.\d+)+$') {
            $observedDriver=$driver
            $driverMatches=$driver -ceq $platform.driver.Trim()
        }
    }

    return [ordered]@{
        verified_at_utc=([datetimeoffset]$data.verified_at_utc).ToUniversalTime().ToString('o')
        laptop=$platform.laptop
        gpu=$platform.gpu
        unlocker=$platform.unlocker
        benchmark_driver=$platform.driver
        observed_driver=$observedDriver
        driver_matches=$driverMatches
    }
}

$taskPrincipal=New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$taskAdmin=$taskPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$taskNotes=New-Object 'System.Collections.Generic.List[string]'
$taskSB=$null; $taskSBVerified=$false; $taskBL=$null; $taskEncrypted=$null; $taskIntegrity=$null; $taskFastStartup=$null; $taskGPU=@()
if($taskAdmin) {
    try { $taskSB=Confirm-SecureBootUEFI; $taskSBVerified=$true } catch { $taskNotes.Add('UEFI Secure Boot query unavailable.') }
    try { $taskVolume=Get-BitLockerVolume -MountPoint $env:SystemDrive; $taskBL=$taskVolume.ProtectionStatus.ToString(); $taskEncrypted=$taskVolume.EncryptionPercentage } catch { $taskNotes.Add('BitLocker query unavailable.') }
} else {
    try { $taskValue=(Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name UEFISecureBootEnabled).UEFISecureBootEnabled; if($null -ne $taskValue){$taskSB=([int]$taskValue -eq 1)} } catch { $taskNotes.Add('Secure Boot registry status unavailable.') }
    $taskNotes.Add('Use an Administrator shell for verified UEFI and BitLocker queries.')
}
try { $taskDG=Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard; if($taskDG){$taskIntegrity=(@($taskDG.SecurityServicesRunning) -contains 2)} } catch { $taskNotes.Add('Memory Integrity status unavailable.') }
try { $taskValue=(Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled).HiberbootEnabled; if($null -ne $taskValue){$taskFastStartup=([int]$taskValue -eq 1)} } catch { $taskNotes.Add('Fast Startup status unavailable.') }
try {
    $taskSmi=Get-Command nvidia-smi -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $taskRows=@(& $taskSmi.Source --query-gpu=name,driver_version,display_active --format=csv,noheader)
    if($LASTEXITCODE -ne 0) { throw 'GPU query failed.' }; $taskGPU=$taskRows
} catch { $taskNotes.Add('NVIDIA GPU status unavailable.') }

$taskBenchmarkReference=$null
try {
    $taskResultPath=Join-Path (Split-Path $PSScriptRoot -Parent) 'docs/results.json'
    $taskBenchmarkReference=Get-BenchmarkReference $taskResultPath $taskGPU
    if($null -eq $taskBenchmarkReference.observed_driver) {
        $taskNotes.Add('A live driver version could not be identified for the benchmark GPU.')
    }
} catch { $taskNotes.Add('Published benchmark reference unavailable.') }

# These events record which protector Windows used to start. They include no
# current protection state and do not count prompts that were never completed.
$taskHistoryStart=[DateTime]::UtcNow.AddDays(-$BootHistoryDays)
$taskBootEvents=@()
$taskBootHistoryAvailable=$true
$taskBootHistory=$null
try {
    $taskBootEvents=@(Get-WinEvent -FilterHashtable @{
        LogName='System'
        ProviderName='Microsoft-Windows-BitLocker-Driver'
        Id=24711,24652
        StartTime=$taskHistoryStart
    } -ErrorAction Stop)
} catch {
    if($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound,*') {
        $taskBootHistoryAvailable=$false
        $taskNotes.Add('BitLocker startup event history unavailable.')
    }
}
if($taskBootHistoryAvailable) {
    $taskTpmStarts=@($taskBootEvents | Where-Object Id -eq 24711 | Sort-Object TimeCreated -Descending)
    $taskRecoveryStarts=@($taskBootEvents | Where-Object Id -eq 24652 | Sort-Object TimeCreated -Descending)
    $taskBootHistory=[ordered]@{
        window_start_utc=$taskHistoryStart.ToString('o')
        tpm_v2_starts=$taskTpmStarts.Count
        recovery_password_starts=$taskRecoveryStarts.Count
        latest_tpm_v2_start_utc=$(if($taskTpmStarts.Count) { $taskTpmStarts[0].TimeCreated.ToUniversalTime().ToString('o') })
        latest_recovery_password_start_utc=$(if($taskRecoveryStarts.Count) { $taskRecoveryStarts[0].TimeCreated.ToUniversalTime().ToString('o') })
    }
}

[ordered]@{
    administrator=$taskAdmin
    secure_boot=$taskSB
    secure_boot_uefi_command_verified=$taskSBVerified
    bitlocker_protection=$taskBL
    encryption_percent=$taskEncrypted
    memory_integrity=$taskIntegrity
    fast_startup_enabled=$taskFastStartup
    gpu=$taskGPU
    notes=@($taskNotes.ToArray())
    note='Status flags do not establish the unlock; use throughput and firmware evidence.'
    bitlocker_boot_history=$taskBootHistory
    benchmark_reference=$taskBenchmarkReference
} | ConvertTo-Json -Depth 4
