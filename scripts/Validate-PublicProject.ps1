[CmdletBinding(DefaultParameterSetName='WorkingTree')]
param(
    [Parameter(Mandatory,ParameterSetName='Revision')]
    [ValidateNotNullOrEmpty()][string]$Revision,
    [Parameter(Mandatory,ParameterSetName='Index')]
    [switch]$Staged,
    [Parameter(Mandatory,ParameterSetName='Result')]
    [string]$ResultJson
)
$ErrorActionPreference='Stop'

$taskSecretPatterns=@(
    '-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----',
    '(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})',
    '(?<!\d)\d{6}(?:-\d{6}){7}(?!\d)',
    '(?i)[A-Z]:[\\/]Users[\\/][A-Za-z0-9_. -]+[\\/]',
    '(?i)/home/[A-Za-z0-9_.-]+/',
    'S-1-5-21-\d+-\d+-\d+-\d+',
    'eui\.[a-fA-F0-9]{16}',
    'sk-[A-Za-z0-9_-]{24,}'
)
function Assert-PublicText([string]$Text,[string]$Path) {
    if($Text.Contains([string][char]0)) { throw ('Binary content in public file: '+$Path) }
    foreach($pattern in $taskSecretPatterns) {
        if($Text -match $pattern) { throw ('Possible private data in '+$Path+'; inspect locally without printing the match.') }
    }
}

function Assert-ResultKeys($Value,[string[]]$Keys,[string]$Path) {
    if($Value -isnot [pscustomobject]) { throw "Aggregate $Path must be a JSON object." }
    $actual=@($Value.PSObject.Properties.Name)
    if($actual.Count -ne $Keys.Count -or @(Compare-Object $Keys $actual -CaseSensitive).Count) {
        throw "Aggregate $Path has unexpected fields."
    }
}

function Assert-ResultText($Value,[string]$Path) {
    if($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) {
        throw "Aggregate $Path must be nonempty text."
    }
    Assert-PublicText $Value 'docs/results.json'
}

function Get-ResultNumber($Value,[string]$Path) {
    if($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and $Value -isnot [decimal]) {
        throw "Aggregate $Path must be a JSON number."
    }
    $number=[double]$Value
    if([double]::IsNaN($number) -or [double]::IsInfinity($number)) {
        throw "Aggregate $Path must be finite."
    }
    return $number
}

function Assert-PublicResultJson([string]$Json) {
    if([Text.Encoding]::UTF8.GetByteCount($Json) -gt 262144) { throw 'Oversized public aggregate.' }
    Assert-PublicText $Json 'docs/results.json'
    if(-not $Json.TrimStart([char]0xfeff).TrimStart().StartsWith('{',[StringComparison]::Ordinal)) {
        throw 'The public aggregate must be a JSON object.'
    }
    try { $data=$Json | ConvertFrom-Json } catch { throw 'The public aggregate must be valid JSON.' }
    Assert-ResultKeys $data @('schema_version','verified_at_utc','platform','setup','validation','performance','observations','limitations') 'root'
    Assert-ResultKeys $data.platform @('laptop','gpu','driver','unlocker') 'platform'
    Assert-ResultKeys $data.setup @('automatic_startup','usb_required','graphics_mode','fast_startup_enabled','secure_boot','bitlocker_protection','encryption_percent','memory_integrity','shim_verification','tpm_pcrs','pcr_policy_manually_modified') 'setup'
    Assert-ResultKeys $data.validation @('protected_restart_before','protected_restart_after','recovery_prompt_observed','suspension_requested','numerical_checks') 'validation'
    Assert-ResultKeys $data.observations @('peak_temperature_c','peak_power_w','thermal_slowdown_samples','gpu_whea_warnings_errors','known_warning') 'observations'
    if((Get-ResultNumber $data.schema_version 'schema_version') -ne 1) { throw 'Unsupported aggregate result version.' }

    # PowerShell 7 can parse timestamp strings into DateTime automatically.
    $time=$data.verified_at_utc
    if($time -is [datetime]) {
        if($time.Kind -eq [DateTimeKind]::Unspecified) { throw 'Aggregate verified_at_utc requires a time zone.' }
    } else {
        $parsed=[datetimeoffset]::MinValue
        if($time -isnot [string] -or $time -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})$' -or
            -not [datetimeoffset]::TryParse($time,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$parsed)) {
            throw 'Aggregate verified_at_utc requires a valid timestamp with a time zone.'
        }
    }

    foreach($name in @('laptop','gpu','driver','unlocker')) { Assert-ResultText $data.platform.$name "platform.$name" }
    Assert-ResultText $data.setup.graphics_mode 'setup.graphics_mode'
    Assert-ResultText $data.validation.numerical_checks 'validation.numerical_checks'
    foreach($name in @('automatic_startup','usb_required','fast_startup_enabled','secure_boot','memory_integrity','shim_verification','pcr_policy_manually_modified')) {
        if($data.setup.$name -isnot [bool]) { throw "Aggregate setup.$name must be Boolean." }
    }
    foreach($name in @('recovery_prompt_observed','suspension_requested')) {
        if($data.validation.$name -isnot [bool]) { throw "Aggregate validation.$name must be Boolean." }
    }
    if(-not $data.setup.automatic_startup -or -not $data.setup.secure_boot -or -not $data.setup.memory_integrity -or -not $data.setup.shim_verification -or
        $data.setup.bitlocker_protection -isnot [string] -or $data.setup.bitlocker_protection -ne 'On' -or
        (Get-ResultNumber $data.setup.encryption_percent 'setup.encryption_percent') -ne 100 -or
        $data.validation.protected_restart_before -isnot [string] -or $data.validation.protected_restart_before -ne 'On' -or
        $data.validation.protected_restart_after -isnot [string] -or $data.validation.protected_restart_after -ne 'On' -or
        $data.validation.recovery_prompt_observed -or $data.validation.suspension_requested) {
        throw 'The aggregate requires a completed, fully protected restart.'
    }
    $pcrs=$data.setup.tpm_pcrs
    if($pcrs -isnot [array] -or -not $pcrs.Count) { throw 'The aggregate requires a TPM PCR list.' }
    $seenPcrs=[Collections.Generic.HashSet[int]]::new()
    foreach($pcr in $pcrs) {
        $number=Get-ResultNumber $pcr 'setup.tpm_pcrs'
        if($number -lt 0 -or $number -gt 23 -or $number -ne [Math]::Truncate($number) -or -not $seenPcrs.Add([int]$number)) {
            throw 'The aggregate TPM PCR list must contain distinct indices from 0 through 23.'
        }
    }

    if($data.performance -isnot [array] -or $data.performance.Count -ne 3) {
        throw 'The three matched benchmark modes are required.'
    }
    $seenModes=@()
    foreach($mode in $data.performance) {
        Assert-ResultKeys $mode @('mode','stock_tflops','unlocked_tflops','gain_percent','sample_hash_matched') 'performance entry'
        if($mode.mode -isnot [string] -or @('fp16','bf16','fp32_control') -cnotcontains $mode.mode -or $seenModes -ccontains $mode.mode) {
            throw 'The three matched benchmark modes are required.'
        }
        $seenModes+=$mode.mode
        if($mode.sample_hash_matched -isnot [bool] -or -not $mode.sample_hash_matched) { throw 'Matched numerical checks are required.' }
        $stock=Get-ResultNumber $mode.stock_tflops 'performance.stock_tflops'
        $unlocked=Get-ResultNumber $mode.unlocked_tflops 'performance.unlocked_tflops'
        $gain=Get-ResultNumber $mode.gain_percent 'performance.gain_percent'
        if($stock -le 0 -or $unlocked -le 0) { throw 'Benchmark throughput must be positive.' }
        $expectedGain=($unlocked / $stock - 1) * 100
        if([double]::IsInfinity($expectedGain) -or [Math]::Abs($gain-$expectedGain) -gt 1e-8) {
            throw "Benchmark gain does not match the saved throughput for $($mode.mode)."
        }
    }

    foreach($name in @('peak_temperature_c','peak_power_w')) {
        if($null -ne $data.observations.$name) { $null=Get-ResultNumber $data.observations.$name "observations.$name" }
    }
    foreach($name in @('thermal_slowdown_samples','gpu_whea_warnings_errors')) {
        if($null -eq $data.observations.$name) { continue }
        $count=Get-ResultNumber $data.observations.$name "observations.$name"
        if($count -lt 0 -or $count -ne [Math]::Truncate($count)) { throw "Aggregate observations.$name must be a nonnegative count." }
    }
    if($null -ne $data.observations.known_warning) {
        if($data.observations.known_warning -isnot [string]) { throw 'Aggregate observations.known_warning must be text when present.' }
        Assert-PublicText $data.observations.known_warning 'docs/results.json'
    }
    if($data.limitations -isnot [array]) { throw 'Aggregate limitations must be a list.' }
    foreach($item in $data.limitations) { Assert-ResultText $item 'limitations entry' }
}

if($PSCmdlet.ParameterSetName -eq 'Result') {
    Assert-PublicResultJson $ResultJson
    return
}

$taskRoot=[IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent))
$taskGitRoot=(& git -C $taskRoot rev-parse --show-toplevel) -join ''
if($LASTEXITCODE -ne 0 -or [IO.Path]::GetFullPath($taskGitRoot) -ine $taskRoot) { throw 'Refusing validation against another Git root.' }
function Invoke-ValidationGit([string[]]$GitArguments) {
    $taskResult=@(& git --no-optional-locks --no-replace-objects -C $taskRoot @GitArguments)
    if($LASTEXITCODE -ne 0) { throw 'Git object inspection failed.' }
    return $taskResult
}
$taskRevisionSHA=$null
if($Revision) {
    if($Revision -notmatch '^(?!-)[A-Za-z0-9_./-]+$') { throw 'Invalid revision name.' }
    $taskRevisionSHA=(Invoke-ValidationGit -GitArguments @('rev-parse','--verify',($Revision+'^{commit}'))) -join ''
    if($taskRevisionSHA -notmatch '^(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})$') { throw 'Invalid commit object.' }
}

$taskBlobIds=$null
$taskLocation='working tree'
if($taskRevisionSHA -or $Staged) {
    if($Staged) {
        $taskEntries=@(Invoke-ValidationGit -GitArguments @('ls-files','--stage'))
        $taskEntryPattern='^100(?:644|755) (?<oid>[a-f0-9]{40}|[a-f0-9]{64}) 0\t(?<path>.+)$'
        $taskLocation='staged index'
    } else {
        $taskEntries=@(Invoke-ValidationGit -GitArguments @('ls-tree','-r','--full-tree',$taskRevisionSHA))
        $taskEntryPattern='^100(?:644|755) blob (?<oid>[a-f0-9]{40}|[a-f0-9]{64})\t(?<path>.+)$'
        $taskLocation='commit '+$taskRevisionSHA
    }
    $taskBlobIds=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach($taskEntry in $taskEntries) {
        if($taskEntry -cnotmatch $taskEntryPattern) { throw ('Expected regular public files in the '+$taskLocation+'.') }
        $taskBlobIds.Add($Matches['path'],$Matches['oid'])
    }
}

function Get-PublicText([string]$RelativePath) {
    if($RelativePath -notmatch '^[A-Za-z0-9_./-]+$' -or $RelativePath -match '(^|/)\.\.(/|$)' -or [IO.Path]::IsPathRooted($RelativePath)) { throw 'Invalid public relative path.' }
    if($null -ne $taskBlobIds) {
        $taskObject=$null
        if(-not $taskBlobIds.TryGetValue($RelativePath,[ref]$taskObject)) { throw ('Missing public Git blob: '+$RelativePath) }
        $taskSize=[int64]((Invoke-ValidationGit -GitArguments @('cat-file','-s',$taskObject)) -join '')
        if($taskSize -gt 262144) { throw ('Oversized public blob: '+$RelativePath) }
        $taskInfo=New-Object Diagnostics.ProcessStartInfo
        $taskInfo.FileName=(Get-Command git -CommandType Application | Select-Object -First 1).Source
        $taskInfo.Arguments='--no-replace-objects -C "'+$taskRoot+'" cat-file blob '+$taskObject
        $taskInfo.UseShellExecute=$false; $taskInfo.CreateNoWindow=$true
        $taskInfo.RedirectStandardOutput=$true; $taskInfo.RedirectStandardError=$true
        $taskProcess=New-Object Diagnostics.Process; $taskProcess.StartInfo=$taskInfo
        $taskBuffer=New-Object IO.MemoryStream
        try {
            $null=$taskProcess.Start(); $taskProcess.StandardOutput.BaseStream.CopyTo($taskBuffer)
            $null=$taskProcess.StandardError.ReadToEnd(); $taskProcess.WaitForExit()
            if($taskProcess.ExitCode -ne 0 -or $taskBuffer.Length -ne $taskSize) { throw 'Git blob read failed.' }
            return (New-Object Text.UTF8Encoding($false,$true)).GetString($taskBuffer.ToArray())
        } finally { $taskProcess.Dispose(); $taskBuffer.Dispose() }
    }
    $taskItem=Get-Item -LiteralPath (Join-Path $taskRoot $RelativePath) -Force
    if($taskItem.PSIsContainer -or $taskItem.Length -gt 262144 -or ($taskItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('Invalid public file: '+$RelativePath) }
    $taskParent=$taskItem.Directory
    while($taskParent.FullName.Length -gt $taskRoot.Length) { if($taskParent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Public path traverses a link.' }; $taskParent=$taskParent.Parent }
    return (New-Object Text.UTF8Encoding($false,$true)).GetString([IO.File]::ReadAllBytes($taskItem.FullName))
}
$taskAllowed=Get-Content -LiteralPath (Join-Path $taskRoot 'public-files.json') -Raw | ConvertFrom-Json
if(@($taskAllowed).Count -ne @($taskAllowed | Select-Object -Unique).Count) { throw 'Publication allowlist has duplicate paths.' }
if($null -ne $taskBlobIds) {
    $taskVisible=@($taskBlobIds.Keys)
    $taskGitAllowed=(Get-PublicText 'public-files.json') | ConvertFrom-Json
    if(($taskAllowed -join "`n") -cne ($taskGitAllowed -join "`n")) { throw ('Publication allowlist in the '+$taskLocation+' requires manual review.') }
} else { $taskVisible=@(Invoke-ValidationGit -GitArguments @('ls-files','--cached','--others','--exclude-standard')) }
foreach($taskRel in $taskVisible) { if($taskAllowed -cnotcontains $taskRel) { throw ('Unlisted public Git candidate: '+$taskRel) } }
if(@(Compare-Object @($taskAllowed) @($taskVisible | Select-Object -Unique)).Count) { throw 'Public candidate tree is incomplete.' }
foreach($taskRel in $taskAllowed) {
    $taskText=Get-PublicText $taskRel
    if($taskRel -ceq 'docs/results.json') { Assert-PublicResultJson $taskText; continue }
    Assert-PublicText $taskText $taskRel
    if($taskRel.EndsWith('.ps1')) { $taskTokens=$null; $taskErrors=$null; [Management.Automation.Language.Parser]::ParseInput($taskText,[ref]$taskTokens,[ref]$taskErrors) | Out-Null; if($taskErrors.Count) { throw ('PowerShell parse error: '+$taskRel) } }
    if($taskRel.EndsWith('.json')) { $null=$taskText | ConvertFrom-Json }
}
# Accept only the project's simple manual-trigger form, rather than a blacklist
# of selected automatic events that could miss a different event name.
$taskWorkflow=Get-PublicText '.github/workflows/manual-validation.yml'
$taskLines=$taskWorkflow -split '\r?\n'; $taskOn=@(); $taskRootKeys=@()
for($taskIndex=0;$taskIndex -lt $taskLines.Count;$taskIndex++) {
    $taskLine=$taskLines[$taskIndex]
    if($taskLine -match '^\S' -and $taskLine -notmatch '^#') {
        if($taskLine -notmatch '^(name|on|permissions|concurrency|jobs):(?:\s|$)') { throw 'Unsupported workflow structure; review triggers manually.' }
        $taskRootKeys+=$Matches[1]
        if($Matches[1] -ceq 'on') { if($taskLine.Trim() -cne 'on:'){throw 'Actions must remain manual-only.'}; $taskOn+=$taskIndex }
    }
}
if($taskOn.Count -ne 1 -or @($taskRootKeys | Select-Object -Unique).Count -ne $taskRootKeys.Count) { throw 'Duplicate or missing workflow keys.' }
$taskEvents=@(for($taskIndex=$taskOn[0]+1;$taskIndex -lt $taskLines.Count;$taskIndex++) { $taskLine=$taskLines[$taskIndex]; if($taskLine -match '^\S'){break}; if($taskLine.Trim() -and $taskLine.Trim() -notmatch '^#'){$taskLine.Trim()} })
if($taskEvents.Count -ne 1 -or $taskEvents[0] -cne 'workflow_dispatch:') { throw 'Actions must remain manual-only.' }
$taskPython=Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if($taskPython -and $null -eq $taskBlobIds) {
    foreach($taskRel in $taskAllowed) {
        if(-not $taskRel.EndsWith('.py')) { continue }
        & $taskPython.Source -I -B -c 'import ast,pathlib,sys; ast.parse(pathlib.Path(sys.argv[1]).read_bytes())' (Join-Path $taskRoot $taskRel)
        if($LASTEXITCODE -ne 0) { throw ('Python source failed syntax validation: '+$taskRel) }
    }
}
Write-Output ('Validated '+@($taskAllowed).Count+' public files in the '+$taskLocation+'; private workspace excluded; Actions manual-only.')
