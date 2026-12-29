# Offline tests for the event parser. Load only the pure functions so the
# diagnostic never queries Windows, NVIDIA tools, or real event logs here.
$ErrorActionPreference='Stop'
$source=Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Get-StartupStatus.ps1'
$tokens=$null
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
if($errors.Count) { throw 'Could not parse startup diagnostic.' }
foreach($name in 'Get-BootEventNumber','Get-PcrMismatch','Get-BitLockerBootHistory','Get-CurrentBootStatus') {
    $definitions=@($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -ceq $name
    })
    if($definitions.Count -ne 1) { throw "Missing or duplicate function $name" }
    . ([scriptblock]::Create($definitions[0].Extent.Text))
}

$start=[datetime]::new(2025,1,1,0,0,0,[DateTimeKind]::Utc)
function New-TestEvent([int]$Id,[int]$Offset,[string]$Fields='') {
    $record=[pscustomobject]@{
        Id=$Id
        TimeCreated=$start.AddSeconds($Offset)
        Xml="<Event><EventData>$Fields<Data Name='Other'>private-marker</Data></EventData></Event>"
    }
    $record | Add-Member -MemberType ScriptMethod -Name ToXml -Value { $this.Xml }
    return $record
}
function Assert-Condition([bool]$Condition,[string]$Message) {
    if(-not $Condition) { throw $Message }
}

$fields='<Data Name="MismatchedPcr">2</Data><Data Name="ExpectedEventsCount">3</Data><Data Name="ObservedEventsCount">0</Data>'
$events=@(
    New-TestEvent 24711 400
    New-TestEvent 24652 10
    New-TestEvent 24706 9 $fields
    New-TestEvent 32 4 '<Data Name="BitlockerUserInputTime">100</Data>'
    New-TestEvent 24711 100
    New-TestEvent 24652 -1
    New-TestEvent 24707 199 $fields
    New-TestEvent 24652 200
    New-TestEvent 24711 200
    New-TestEvent 24711 300
)
$history=Get-BitLockerBootHistory $start $events
Assert-Condition ($history.tpm_v2_starts -eq 4 -and $history.recovery_password_starts -eq 2) 'Wrong history window.'
Assert-Condition ($history.tpm_v2_starts_after_latest_recovery -eq 2) 'Count only strictly later TPM events.'
Assert-Condition ($history.pcr_mismatch_events -eq 2 -and $history.latest_pcr_mismatch.index -eq 2) 'Wrong PCR history.'
Assert-Condition ($history.latest_pcr_mismatch_utc -eq $start.AddSeconds(199).ToString('o')) 'History order matters.'
Assert-Condition ($history.latest_pcr_mismatch.observed_events -eq 0) 'A zero count is valid.'

$boot=Get-CurrentBootStatus $start $events
Assert-Condition ($boot.bitlocker_protector -eq 'recovery_password' -and $boot.bitlocker_input_ms -eq 100) 'Wrong first minute.'
Assert-Condition ($boot.pcr_mismatch.expected_events -eq 3) 'Missing current PCR data.'
Assert-Condition ((@($boot,$history) | ConvertTo-Json -Depth 5) -notmatch 'private-marker') 'Unexpected raw event data.'

$empty=Get-BitLockerBootHistory $start @()
Assert-Condition ($empty.pcr_mismatch_events -eq 0 -and $null -eq $empty.tpm_v2_starts_after_latest_recovery) 'Missing history became a recovery.'
$recent=Get-BitLockerBootHistory $start @((New-TestEvent 24652 0))
Assert-Condition ($recent.tpm_v2_starts_after_latest_recovery -eq 0) 'Missing zero after recovery.'
$tied=Get-BitLockerBootHistory $start ($events + (New-TestEvent 24706 199 $fields))
Assert-Condition ($null -eq $tied.latest_pcr_mismatch) 'Conflicting latest records must remain unknown.'
$ambiguous=Get-CurrentBootStatus $start ($events + (New-TestEvent 24711 60) + (New-TestEvent 24707 59 $fields))
Assert-Condition ($null -eq $ambiguous.bitlocker_protector -and $null -eq $ambiguous.pcr_mismatch) 'Ambiguous current boot.'
foreach($invalid in @($fields.Replace('>2<','>24<'),$fields.Replace('>3<','>x<'),($fields+$fields),'<broken>')) {
    $bad=Get-BitLockerBootHistory $start ($events + (New-TestEvent 24707 500 $invalid))
    Assert-Condition ($null -eq $bad.latest_pcr_mismatch) 'Malformed data must not fall back to an older PCR.'
}
Write-Output 'Offline startup history and current boot tests passed.'
