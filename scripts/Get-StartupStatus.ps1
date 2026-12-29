# Read-only diagnostic. Missing/unavailable information is null, not an Off result.
param([ValidateRange(1,365)][int]$BootHistoryDays=14)

$ErrorActionPreference='Stop'
if($env:OS -ne 'Windows_NT') { throw 'This startup diagnostic requires Windows.' }

function ConvertFrom-NvidiaGpuRows([string[]]$Rows) {
    foreach($row in ($Rows | ConvertFrom-Csv -Header name,driver_version,display_active,pci_device_id,vram_mib)) {
        $driverVersion=([string]$row.driver_version).Trim()
        if($driverVersion -notmatch '^\d+(?:\.\d+)+$') { $driverVersion=$null }

        $displayActive=$null
        switch(([string]$row.display_active).Trim()) {
            'Enabled' { $displayActive=$true }
            'Disabled' { $displayActive=$false }
        }

        $deviceId=([string]$row.pci_device_id).Trim()
        $pciId=$null
        if($deviceId -match '^0x([0-9a-f]{4})([0-9a-f]{4})$') {
            # NVIDIA reports the device ID first and the vendor ID second.
            $pciId=('{0}:{1}' -f $Matches[2],$Matches[1]).ToLowerInvariant()
        }
        $vram=0
        if(-not [int]::TryParse(([string]$row.vram_mib).Trim(),[ref]$vram) -or $vram -le 0) { $vram=$null }

        [pscustomobject]@{
            name=([string]$row.name).Trim()
            driver_version=$driverVersion
            display_active=$displayActive
            pci_id=$pciId
            vram_mib=$vram
        }
    }
}

function Get-BenchmarkReference([string]$Path,[object[]]$GpuInventory) {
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
    $matchingGpus=@($GpuInventory | Where-Object Name -eq $gpuName)
    if($matchingGpus.Count -eq 1 -and $matchingGpus[0].driver_version) {
        $observedDriver=$matchingGpus[0].driver_version
        $driverMatches=$observedDriver -ceq $platform.driver.Trim()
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

function Get-BootEventNumber($Event,[string]$Field) {
    # Limit output to expected integer fields. Never serialize the event XML.
    try {
        $xml=[xml]$Event.ToXml()
        $matchesForField=@($xml.Event.EventData.Data | Where-Object { $_.Name -ceq $Field })
        if($matchesForField.Count -ne 1) { return $null }
        $text=$matchesForField[0].'#text'
        if($text -cmatch '^[0-9]{1,10}$') { return [long]$text }
    } catch { return $null }
    return $null
}

function Get-CurrentBootStatus([datetime]$StartedUtc,[object[]]$BootEvents) {
    $windowEnd=$StartedUtc.AddMinutes(1)
    $matchingEvents=@(foreach($event in $BootEvents) {
        if($event.TimeCreated -isnot [datetime]) { continue }
        $eventUtc=$event.TimeCreated.ToUniversalTime()
        if($eventUtc -ge $StartedUtc -and $eventUtc -le $windowEnd) { $event }
    })
    # Windows PowerShell 5.1 can serialize an empty pipeline as {} instead of null.
    $status=[ordered]@{
        started_at_utc=$StartedUtc.ToString('o')
        bitlocker_protector=$null
        bitlocker_event_id=$null
        bitlocker_event_utc=$null
        bitlocker_input_ms=$null
        pcr_mismatch=$null
    }
    $inputEvents=@($matchingEvents | Where-Object Id -eq 32)
    if($inputEvents.Count -eq 1) {
        $status.bitlocker_input_ms=Get-BootEventNumber $inputEvents[0] 'BitlockerUserInputTime'
    }
    $mismatches=@($matchingEvents | Where-Object { $_.Id -in 24706,24707 })
    if($mismatches.Count -eq 1) {
        $event=$mismatches[0]
        $index=Get-BootEventNumber $event 'MismatchedPcr'
        $expected=Get-BootEventNumber $event 'ExpectedEventsCount'
        $observed=Get-BootEventNumber $event 'ObservedEventsCount'
        if($null -ne $index -and $index -le 23 -and $null -ne $expected -and $null -ne $observed) {
            $status.pcr_mismatch=[ordered]@{
                index=$index
                expected_events=$expected
                observed_events=$observed
            }
        }
    }
    $protectors=@($matchingEvents | Where-Object { $_.Id -in 24711,24652 })
    if($protectors.Count -ne 1) { return $status }

    $matchedEvent=$protectors[0]
    switch($matchedEvent.Id) {
        24711 { $status.bitlocker_protector='tpm_v2' }
        24652 { $status.bitlocker_protector='recovery_password' }
        default { return $status }
    }
    $status.bitlocker_event_id=$matchedEvent.Id
    $status.bitlocker_event_utc=$matchedEvent.TimeCreated.ToUniversalTime().ToString('o')
    return $status
}

$taskPrincipal=New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$taskAdmin=$taskPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$taskNotes=New-Object 'System.Collections.Generic.List[string]'
$taskSB=$null; $taskSBVerified=$false; $taskBL=$null; $taskEncrypted=$null; $taskIntegrity=$null; $taskFastStartup=$null; $taskGPU=@()
$taskGpuInventory=@()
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
    $taskRows=@(& $taskSmi.Source --query-gpu=name,driver_version,display_active,pci.device_id,memory.total --format=csv,noheader,nounits)
    if($LASTEXITCODE -eq 0) {
        # Preserve the original three-column strings for existing consumers.
        $taskGPU=@($taskRows -replace '(?:,[^,]*){2}$','')
    } else {
        $taskRows=@(& $taskSmi.Source --query-gpu=name,driver_version,display_active --format=csv,noheader)
        if($LASTEXITCODE -ne 0) { throw 'GPU query failed.' }
        $taskGPU=$taskRows
        $taskNotes.Add('NVIDIA PCI device ID and VRAM queries unavailable.')
    }
    $taskGpuInventory=@(ConvertFrom-NvidiaGpuRows $taskRows)
} catch { $taskNotes.Add('NVIDIA GPU status unavailable.') }

$taskBenchmarkReference=$null
try {
    $taskResultPath=Join-Path (Split-Path $PSScriptRoot -Parent) 'docs/results.json'
    $taskBenchmarkReference=Get-BenchmarkReference $taskResultPath $taskGpuInventory
    if($null -eq $taskBenchmarkReference.observed_driver) {
        $taskNotes.Add('A live driver version could not be identified for the benchmark GPU.')
    }
} catch { $taskNotes.Add('Published benchmark reference unavailable.') }

# These events record which protector Windows used to start. They include no
# current protection state and do not count prompts that were never completed.
$taskHistoryStart=[DateTime]::UtcNow.AddDays(-$BootHistoryDays)
$taskStartedUtc=$null
try {
    $taskLastBoot=(Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime).LastBootUpTime
    if($taskLastBoot -isnot [datetime]) { throw 'Windows startup time is missing.' }
    $taskStartedUtc=$taskLastBoot.ToUniversalTime()
} catch { $taskNotes.Add('Windows startup time unavailable.') }

# Extend the query when the current boot predates the requested history.
$taskEventStart=$taskHistoryStart
if($taskStartedUtc -and $taskStartedUtc -lt $taskEventStart) { $taskEventStart=$taskStartedUtc }
$taskBootEvents=@()
$taskBootHistoryAvailable=$true
$taskBootHistory=$null
try {
    $taskBootEvents=@(Get-WinEvent -FilterHashtable @{
        LogName='System'
        ProviderName='Microsoft-Windows-BitLocker-Driver'
        Id=24711,24652,24706,24707
        # Get-WinEvent expects local filter times. Compare returned events in UTC.
        StartTime=$taskEventStart.ToLocalTime()
    } -ErrorAction Stop)
} catch {
    if($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound,*') {
        $taskBootHistoryAvailable=$false
        $taskNotes.Add('BitLocker startup event history unavailable.')
    }
}
if($taskBootHistoryAvailable) {
    $taskHistoryEvents=@($taskBootEvents | Where-Object {
        $_.TimeCreated -is [datetime] -and $_.TimeCreated.ToUniversalTime() -ge $taskHistoryStart
    })
    $taskTpmStarts=@($taskHistoryEvents | Where-Object Id -eq 24711 | Sort-Object TimeCreated -Descending)
    $taskRecoveryStarts=@($taskHistoryEvents | Where-Object Id -eq 24652 | Sort-Object TimeCreated -Descending)
    $taskBootHistory=[ordered]@{
        window_start_utc=$taskHistoryStart.ToString('o')
        tpm_v2_starts=$taskTpmStarts.Count
        recovery_password_starts=$taskRecoveryStarts.Count
        latest_tpm_v2_start_utc=$null
        latest_recovery_password_start_utc=$null
    }
    if($taskTpmStarts.Count) {
        $taskBootHistory.latest_tpm_v2_start_utc=$taskTpmStarts[0].TimeCreated.ToUniversalTime().ToString('o')
    }
    if($taskRecoveryStarts.Count) {
        $taskBootHistory.latest_recovery_password_start_utc=$taskRecoveryStarts[0].TimeCreated.ToUniversalTime().ToString('o')
    }
}

$taskCurrentBoot=$null
if($taskStartedUtc) {
    $taskInputEvents=@()
    try {
        $taskInputEvents=@(Get-WinEvent -FilterHashtable @{
            LogName='System'
            ProviderName='Microsoft-Windows-Kernel-Boot'
            Id=32
            StartTime=$taskStartedUtc.ToLocalTime()
            EndTime=$taskStartedUtc.AddMinutes(1).ToLocalTime()
        } -ErrorAction Stop)
    } catch {
        if($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound,*') {
            $taskNotes.Add('BitLocker input timing unavailable.')
        }
    }
    $taskCurrentBoot=Get-CurrentBootStatus $taskStartedUtc ($taskBootEvents+$taskInputEvents)
    if($taskBootHistoryAvailable -and $null -eq $taskCurrentBoot.bitlocker_protector) {
        $taskNotes.Add('A BitLocker protector event could not be uniquely matched to the current Windows boot.')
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
    gpu_inventory=$taskGpuInventory
    notes=@($taskNotes.ToArray())
    note='Status flags do not establish the unlock; use throughput and firmware evidence.'
    bitlocker_boot_history=$taskBootHistory
    benchmark_reference=$taskBenchmarkReference
    current_boot=$taskCurrentBoot
} | ConvertTo-Json -Depth 4
