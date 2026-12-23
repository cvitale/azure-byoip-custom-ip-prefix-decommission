#Requires -Version 7.2
[CmdletBinding()]
param([switch] $SkipPollingTimeout)

# Offline test: the az function below prevents access to the real CLI.
$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'Invoke-PublicPrefixDecommission.ps1'
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("byoip-tests-" + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($testRoot)
$sub = '11111111-1111-1111-1111-111111111111'
$testCidr = '198.51.100.0/24'
$testRegion = 'eastus'
$base = "/subscriptions/$sub/resourceGroups/test-rg/providers/Microsoft.Network"
$target = "$base/customIPPrefixes/test-custom"
$prefix = "$base/publicIPPrefixes/test-prefix"
$nic = "$base/networkInterfaces/firewall"
$pip = "$base/publicIPAddresses/test-ip"
$config = "$nic/ipConfigurations/secondary"
$oldAz = Get-Item Function:\az -ErrorAction SilentlyContinue
$oldReadHost = Get-Item Function:\Read-Host -ErrorAction SilentlyContinue
$oldWriteProgress = Get-Item Function:\Write-Progress -ErrorAction SilentlyContinue
$oldFixture = [AppDomain]::CurrentDomain.GetData('ByoipOfflineFixture')

function New-Fixture {
    if ($global:ByoipTest.WriteGate) { $global:ByoipTest.WriteGate.Dispose() }
    $global:ByoipTest = @{
        Target = @{ id = $target; type = 'Microsoft.Network/customIPPrefixes'; etag = 'custom-v1'; location = $testRegion
            properties = @{ cidr = $testCidr; prefixType = 'Singular'; provisioningState = 'Succeeded'; commissionedState = 'Commissioned' } }
        Prefixes = @(@{ id = $prefix; type = 'Microsoft.Network/publicIPPrefixes'; etag = 'prefix-v1'
            properties = @{ ipPrefix = '198.51.100.0/24'; customIPPrefix = @{ id = $target } } })
        Ips = @(
            @{ id = $pip; type = 'Microsoft.Network/publicIPAddresses'; etag = 'ip-v1'
                properties = @{ ipAddress = '198.51.100.1'; publicIPPrefix = @{ id = $prefix }; ipConfiguration = @{ id = $config } } },
            @{ id = "$base/publicIPAddresses/unbound"; type = 'Microsoft.Network/publicIPAddresses'; etag = 'unbound-v1'
                properties = @{ ipAddress = '198.51.100.254'; publicIPPrefix = @{ id = $prefix } } },
            @{ id = "$base/publicIPAddresses/unrelated"; type = 'Microsoft.Network/publicIPAddresses'; etag = 'unrelated-v1'
                properties = @{ ipAddress = '198.51.101.0' } }
        )
        Nics = @(@{ id = $nic; type = 'Microsoft.Network/networkInterfaces'; etag = 'nic-v1'
            properties = @{ ipConfigurations = @(
                @{ id = "$nic/ipConfigurations/primary"; name = 'primary'
                    properties = @{ primary = $true; privateIPAddress = '10.0.0.4'; privateIPAllocationMethod = 'Static'; subnet = @{ id = 'private-subnet' } } },
                @{ id = $config; name = 'secondary'
                    properties = @{ primary = $false; privateIPAddress = '10.0.0.5'; privateIPAllocationMethod = 'Static'
                        subnet = @{ id = 'private-subnet' }; publicIPAddress = @{ id = $pip } } }
            ) } })
        Writes = [Collections.Generic.List[string]]::new()
        Prompts = [Collections.Generic.List[string]]::new()
        Locks = @(); Denied = $false; Refuse = $false; Drift = $false; Pending = $false
        Failure = $false; CorruptPrivate = $false; PageReads = 0; PollReads = 0; PollCompleteAfter = 0
        SubscriptionIds = @($sub)
        Reads = [Collections.Generic.List[string]]::new()
        UnavailableSubscription = ''; DeniedSubscription = ''; OtherTenantSubscription = ''
        LockReadFailure = $false; LockOnApproval = $false
        Sync = [object]::new(); WriteGate = $null
        Active = 0; MaxActive = 0; ActiveResources = @{}; MaxPerResource = 0
        Starts = [Collections.Generic.List[string]]::new()
        StderrPaths = [Collections.Generic.List[string]]::new()
        FailIds = @{}; WaitForFailureKey = ''
        Progress = [Collections.Generic.List[object]]::new()
    }
    [AppDomain]::CurrentDomain.SetData('ByoipOfflineFixture', $global:ByoipTest)
}

function global:Read-Host {
    param([string] $Prompt)
    $global:ByoipTest.Prompts.Add($Prompt)
    if ($global:ByoipTest.Drift) { $global:ByoipTest.Nics[0].etag = 'changed-during-prompt' }
    if ($global:ByoipTest.LockOnApproval) {
        $global:ByoipTest.Locks = @(@{ id = "$($global:ByoipTest.Nics[0].id)/providers/Microsoft.Authorization/locks/late-lock"; name = 'late-lock'; properties = @{ level = 'ReadOnly' } })
    }
    if ($global:ByoipTest.Refuse) { return 'NO' }
    if ($Prompt -notmatch "'([^']+)' exactly to approve") { throw "Unexpected prompt: $Prompt" }
    return $Matches[1]
}

function global:Write-Progress {
    param([int] $Id, [int] $ParentId = -1, [string] $Activity, [string] $Status,
        [int] $PercentComplete = -1, [switch] $Completed)
    $global:ByoipTest.Progress.Add([pscustomobject]@{
        Id = $Id; ParentId = $ParentId; Activity = $Activity; Status = $Status
        PercentComplete = $PercentComplete; Completed = [bool]$Completed
    })
}

function global:az {
    $a = @($args)
    $global:LASTEXITCODE = 0
    $s = [AppDomain]::CurrentDomain.GetData('ByoipOfflineFixture')
    if (-not $s) { throw 'Offline fixture is missing; the real CLI is not allowed.' }
    $isWrite = $a[0] -eq 'network'
    $registered = $false
    try {
        [Threading.Monitor]::Enter($s.Sync)
        try {
            $s.StderrPaths.Add([string]$errorPath)
            if ($isWrite) {
                $idIndex = [array]::IndexOf($a, '--ids')
                $key = if ($idIndex -ge 0) { $a[$idIndex + 1] } else { $a[[array]::IndexOf($a, '--nic-name') + 1] }
                $key = $key.ToLowerInvariant()
                $s.Active++
                $registered = $true
                $s.MaxActive = [math]::Max($s.MaxActive, $s.Active)
                $s.ActiveResources[$key]++
                $s.MaxPerResource = [math]::Max($s.MaxPerResource, $s.ActiveResources[$key])
                $s.Starts.Add($key)
                if ($s.WriteGate -and $s.WriteGate.CurrentCount -gt 0) { $null = $s.WriteGate.Signal() }
            }
        } finally { [Threading.Monitor]::Exit($s.Sync) }
        if ($isWrite -and $s.WriteGate -and -not $s.WriteGate.Wait(10000)) {
            throw 'Barrier timeout: operations are not running concurrently.'
        }
        if ($isWrite -and $key -eq $s.WaitForFailureKey) {
            $deadline = [datetime]::UtcNow.AddSeconds(10)
            do {
                [Threading.Monitor]::Enter($journalSync)
                try { $failed = [IO.File]::ReadAllText($journalPath).Contains('"WorkFailed"') }
                finally { [Threading.Monitor]::Exit($journalSync) }
                if ($failed) { break }
                if ([datetime]::UtcNow -ge $deadline) { throw 'Timed out waiting for the concurrent failure.' }
                Start-Sleep -Milliseconds 10
            } while ($true)
        }
        [Threading.Monitor]::Enter($s.Sync)
        try {
    if ($isWrite -and $s.FailIds.ContainsKey($key)) {
        $s.Writes.Add($a -join ' ')
        $global:LASTEXITCODE = $s.FailIds[$key]
        Write-Error "mock-error-$global:LASTEXITCODE" -ErrorAction Continue
        return
    }
    if ($s.Failure) { $global:LASTEXITCODE = 9; return }
    $subscriptionIndex = [array]::IndexOf($a, '--subscription')
    if ($subscriptionIndex -lt 0 -or @($a | Where-Object { $_ -eq '--subscription' }).Count -ne 1 -or $a[$subscriptionIndex + 1] -notin $s.SubscriptionIds) {
        throw 'Explicit subscription is missing or incorrect.'
    }
    $callSubscription = $a[$subscriptionIndex + 1]
    if ($callSubscription -eq $s.UnavailableSubscription) { $global:LASTEXITCODE = 7; return }
    $result = $null
    if (($a[0..1] -join ' ') -eq 'account show') {
        $result = @{ id = $callSubscription; state = 'Enabled'; environmentName = 'AzureCloud'
            tenantId = $(if ($callSubscription -eq $s.OtherTenantSubscription) { 'other-tenant' } else { 'test-tenant' }); name = 'offline-test' }
    } elseif ($a[0] -eq 'rest') {
        if ($a[2] -ne 'get') { throw 'Unexpected REST write.' }
        $url = $a[[array]::IndexOf($a, '--url') + 1]
        $path = ([uri]$url).AbsolutePath
        if ($path -notlike "/subscriptions/$callSubscription/*") { throw 'CLI subscription does not match the REST target.' }
        $s.Reads.Add($path)
        if ($path -like '*/Microsoft.Authorization/permissions') {
            $result = @{ value = @(@{ actions = @('Microsoft.Network/*'); notActions = @() }) }
            if ($s.Denied -or $callSubscription -eq $s.DeniedSubscription) { $result.value[0].notActions = @('Microsoft.Network/publicIPAddresses/delete') }
        } elseif ($path -like '*/Microsoft.Authorization/locks') {
            if ($s.LockReadFailure) { $global:LASTEXITCODE = 8; return }
            $result = @{ value = @($s.Locks | Where-Object { $_.id -like "/subscriptions/$callSubscription/*" }) }
        } elseif ($path -match '/providers/Microsoft.Network/(customIPPrefixes|publicIPPrefixes|publicIPAddresses|networkInterfaces)$') {
            $kind = $Matches[1]
            $items = switch ($kind) {
                'customIPPrefixes' { if ($s.Target) { $s.Target } }
                'publicIPPrefixes' { $s.Prefixes }
                'publicIPAddresses' { $s.Ips }
                'networkInterfaces' { $s.Nics }
            }
            $items = @($items | Where-Object { $_.id -like "/subscriptions/$callSubscription/*" })
            $result = @{ value = @($items) }
            if ($kind -eq 'publicIPAddresses' -and @($items).Count -gt 1) {
                if (([uri]$url).Query -like '*%24skiptoken=*') {
                    if (-not $url.EndsWith('&%24skiptoken=opaque%2fvalue%2btoken%3d%3d', [StringComparison]::Ordinal)) {
                        throw 'nextLink was modified or the pagination token is invalid.'
                    }
                    $s.PageReads++
                    $result.value = @($items)[1..(@($items).Count - 1)]
                } else {
                    $result.value = @(@($items)[0])
                    $result.nextLink = "$url&%24skiptoken=opaque%2fvalue%2btoken%3d%3d"
                }
            }
        } elseif ($path -eq $s.Target.id) {
            if ($s.Pending) { $s.PollReads++ }
            if ($s.PollCompleteAfter -gt 0 -and $s.PollReads -ge $s.PollCompleteAfter) {
                $s.Target.properties.commissionedState = 'Provisioned'
            }
            $result = $s.Target
        } elseif (@($s.Nics | Where-Object { $_.id -eq $path }).Count -eq 1) {
            $result = @($s.Nics | Where-Object { $_.id -eq $path })[0]
        } else { throw "Unmocked GET request: $url" }
    } elseif ($a[0] -eq 'network') {
        $text = $a -join ' '
        $idIndex = [array]::IndexOf($a, '--ids')
        if ($idIndex -ge 0 -and $a[$idIndex + 1] -notlike "/subscriptions/$callSubscription/*") {
            throw 'CLI subscription does not match the resource being modified.'
        }
        $s.Writes.Add($text)
        if ($text -like 'network nic ip-config update *') {
            foreach ($required in @('--resource-group', '--nic-name', '--name', '--public-ip-address')) {
                if ($required -notin $a) { throw "Missing CLI parameter: $required" }
            }
            if ('--ids' -in $a -or $a[[array]::IndexOf($a, '--public-ip-address') + 1] -cne 'null') {
                throw 'NIC command does not match the documented CLI syntax.'
            }
            $nicName = $a[[array]::IndexOf($a, '--nic-name') + 1]
            $groupName = $a[[array]::IndexOf($a, '--resource-group') + 1]
            $configName = $a[[array]::IndexOf($a, '--name') + 1]
            $nicId = "/subscriptions/$callSubscription/resourceGroups/$groupName/providers/Microsoft.Network/networkInterfaces/$nicName"
            $writeNic = @($s.Nics | Where-Object { $_.id -ieq $nicId })
            if ($writeNic.Count -ne 1) { throw 'Detach sent to the wrong NIC or subscription.' }
            $writeConfig = @($writeNic[0].properties.ipConfigurations | Where-Object { $_.name -eq $configName })
            if ($writeConfig.Count -ne 1) { throw 'IP configuration not found.' }
            $writeIp = @($s.Ips | Where-Object { $_.id -ieq $writeConfig[0].properties.publicIPAddress.id })
            if ($writeIp.Count -ne 1) { throw 'Public IP not found.' }
            $null = $writeConfig[0].properties.Remove('publicIPAddress')
            $writeNic[0].etag = [guid]::NewGuid().ToString()
            $null = $writeIp[0].properties.Remove('ipConfiguration')
            $writeIp[0].etag = [guid]::NewGuid().ToString()
            if ($s.CorruptPrivate) { $writeConfig[0].properties.privateIPAddress = '10.0.0.99' }
        } elseif ($text -like 'network public-ip delete *') {
            $id = $a[[array]::IndexOf($a, '--ids') + 1]
            $s.Ips = @($s.Ips | Where-Object { $_.id -ne $id })
        } elseif ($text -like 'network public-ip prefix delete *') {
            $id = $a[[array]::IndexOf($a, '--ids') + 1]
            $s.Prefixes = @($s.Prefixes | Where-Object { $_.id -ne $id })
            if ($s.Target) { $s.Target.properties.publicIpPrefixes = @($s.Target.properties.publicIpPrefixes | Where-Object { $_.id -ne $id }) }
        } elseif ($text -like 'network custom-ip prefix update *') {
            $state = $a[[array]::IndexOf($a, '--state') + 1]
            $s.Target.properties.commissionedState = if ($s.Pending) { 'Decommissioning' } elseif ($state -eq 'decommission') { 'Provisioned' } else { 'Deprovisioned' }
            $s.Target.etag = "custom-$state"
        } elseif ($text -like 'network custom-ip prefix delete *') {
            $s.Target = $null
        } else { throw "Unmocked write request: $text" }
    } else { throw "Unmocked CLI command: $($a -join ' ')" }
    if ($null -ne $result) { $result | ConvertTo-Json -Depth 100 -Compress }
        } finally { [Threading.Monitor]::Exit($s.Sync) }
    } finally {
        if ($registered) {
            [Threading.Monitor]::Enter($s.Sync)
            try { $s.Active--; $s.ActiveResources[$key]-- } finally { [Threading.Monitor]::Exit($s.Sync) }
        }
    }
}

function Assert-Test {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw "TEST FAILED: $Message" }
}

function Invoke-Scenario {
    param([string] $Name, [hashtable] $Parameters, [string] $ExpectedError)
    $errorText = $null
    $ByoipTest.Progress.Clear()
    try {
        & $scriptPath -CustomIpPrefixId $target -ExpectedCidr $testCidr -ExpectedLocation $testRegion `
            -SubscriptionIds $ByoipTest.SubscriptionIds -OutputDirectory (Join-Path $testRoot $Name) @Parameters -Confirm:$false 6>$null
    } catch { $errorText = $_.Exception.Message }
    $script:lastErrorText = $errorText
    if ($ExpectedError) {
        Assert-Test ($errorText -like "*$ExpectedError*") "$Name : expected '$ExpectedError', received '$errorText'"
    } else { Assert-Test (-not $errorText) "$Name : $errorText" }
    Write-Host "PASS $Name"
}

function New-ParallelFixture {
    param([int] $NicCount = 4, [int] $BindingsPerNic = 2)
    New-Fixture
    $unrelated = $ByoipTest.Ips[2]
    $ByoipTest.Prefixes[0].properties.ipPrefix = '198.51.100.0/25'
    $ByoipTest.Prefixes += @{
        id = "$base/publicIPPrefixes/second"; type = 'Microsoft.Network/publicIPPrefixes'; etag = 'prefix-second-v1'
        properties = @{ ipPrefix = '198.51.100.128/25'; customIPPrefix = @{ id = $target } }
    }
    $ByoipTest.Target.properties.publicIpPrefixes = @($ByoipTest.Prefixes | ForEach-Object { @{ id = $_.id } })
    $ByoipTest.Nics = @()
    $ByoipTest.Ips = @($unrelated)
    for ($i = 0; $i -lt $NicCount; $i++) {
        $nicId = "$base/networkInterfaces/firewall-$i"
        $configs = @(@{
            id = "$nicId/ipConfigurations/primary"; name = 'primary'
            properties = @{ primary = $true; privateIPAddress = "10.0.$i.4"; privateIPAllocationMethod = 'Static'; subnet = @{ id = 'private-subnet' } }
        })
        for ($j = 0; $j -lt $BindingsPerNic; $j++) {
            $ipId = "$base/publicIPAddresses/ip-$i-$j"
            $configId = "$nicId/ipConfigurations/public-$j"
            $configs += @{
                id = $configId; name = "public-$j"
                properties = @{ primary = $false; privateIPAddress = "10.0.$i.$($j + 5)"; privateIPAllocationMethod = 'Static'
                    subnet = @{ id = 'private-subnet' }; publicIPAddress = @{ id = $ipId } }
            }
            $ByoipTest.Ips += @{
                id = $ipId; type = 'Microsoft.Network/publicIPAddresses'; etag = "ip-$i-$j-v1"
                properties = @{ ipAddress = "198.51.100.$(if ($i % 2 -eq 0) { 1 + [int]($i / 2) * $BindingsPerNic + $j } else { 129 + [int]($i / 2) * $BindingsPerNic + $j })"
                    publicIPPrefix = @{ id = $ByoipTest.Prefixes[$i % 2].id }; ipConfiguration = @{ id = $configId } }
            }
        }
        $ByoipTest.Nics += @{
            id = $nicId; type = 'Microsoft.Network/networkInterfaces'; etag = "nic-$i-v1"
            properties = @{ ipConfigurations = $configs }
        }
    }
}

function Set-UnboundFixture {
    foreach ($item in $ByoipTest.Ips) { $null = $item.properties.Remove('ipConfiguration') }
    foreach ($item in $ByoipTest.Nics) {
        foreach ($ipConfig in $item.properties.ipConfigurations) { $null = $ipConfig.properties.Remove('publicIPAddress') }
    }
}

try {
    New-ParallelFixture
    $ByoipTest.WriteGate = [Threading.CountdownEvent]::new(2)
    Invoke-Scenario 'parallel-full' @{ Full = $true; ThrottleLimit = 2 } ''
    Assert-Test ($ByoipTest.MaxActive -eq 2 -and $ByoipTest.MaxPerResource -eq 1) 'Actual concurrency is limited to two, with no simultaneous jobs on the same NIC.'
    Assert-Test ($ByoipTest.Active -eq 0 -and -not $ByoipTest.Target -and $ByoipTest.Ips.Count -eq 1) 'All workers finished, the target was removed, and the unrelated IP was preserved.'
    $overall = @($ByoipTest.Progress | Where-Object { $_.Id -eq 0 -and -not $_.Completed -and $_.PercentComplete -ge 0 })
    Assert-Test (($overall.PercentComplete -join ',') -eq '0,16,33,50,66,83,100') 'Overall progress covers all six phases through verified completion.'
    foreach ($phase in @('DetachPublicIps', 'DeletePublicIps', 'DeletePublicIpPrefixes')) {
        $updates = @($ByoipTest.Progress | Where-Object { $_.Activity -eq $phase -and $_.ParentId -eq 0 -and -not $_.Completed -and $_.PercentComplete -ge 0 })
        $total = if ($phase -eq 'DeletePublicIpPrefixes') { 2 } else { 8 }
        Assert-Test ($updates[0].PercentComplete -eq 0 -and $updates[-1].PercentComplete -eq 100 -and $updates[-1].Status -like "$total/$total *") 'Parallel progress counts operations, including every binding on the same NIC.'
        Assert-Test (-not @($updates | Where-Object { $_.PercentComplete -gt 100 -or $_.PercentComplete -lt 0 }).Count) 'Operation percentages remain within the valid range.'
    }
    Assert-Test ($ByoipTest.Progress[-2].Id -eq 1 -and $ByoipTest.Progress[-2].Completed -and $ByoipTest.Progress[-1].Id -eq 0 -and $ByoipTest.Progress[-1].Completed) 'Both progress bars close after success.'
    foreach ($item in $ByoipTest.Nics) {
        Assert-Test ($item.properties.ipConfigurations.Count -eq 3) 'No IP configuration was deleted.'
        Assert-Test (-not @($item.properties.ipConfigurations | Where-Object { $_.properties.publicIPAddress.id }).Count) 'All public IP bindings were detached.'
    }
    $report = Get-ChildItem (Join-Path $testRoot 'parallel-full') -Recurse -Filter journal.jsonl
    $events = @(Get-Content $report.FullName | ForEach-Object { $_ | ConvertFrom-Json })
    $commandPhases = @($events | Where-Object { $_.event -eq 'CommandStarted' -and $_.work } | ForEach-Object { $_.work.phase })
    Assert-Test (($commandPhases -join ',') -eq ((@('DetachPublicIps') * 8 + @('DeletePublicIps') * 8 + @('DeletePublicIpPrefixes') * 2) -join ',')) 'Dependent phases never overlap.'
    Assert-Test (@($events | Where-Object { $_.event -eq 'WorkCompleted' }).Count -eq 14) 'Journal includes the outcome of every job.'
    Assert-Test (@($ByoipTest.StderrPaths | Select-Object -Unique).Count -eq $ByoipTest.StderrPaths.Count) 'Each CLI call uses a separate stderr file.'
    Assert-Test (-not @(Get-ChildItem (Split-Path $report.FullName) -Filter 'az-stderr-*.txt').Count) 'Temporary stderr files are cleaned up.'

    New-ParallelFixture -NicCount 2
    Invoke-Scenario 'serial-throttle' @{ DetachPublicIps = $true; ThrottleLimit = 1 } ''
    Assert-Test ($ByoipTest.MaxActive -eq 1 -and $ByoipTest.Writes.Count -eq 4) 'Concurrency limit 1 is serial and processes every binding.'
    $updates = @($ByoipTest.Progress | Where-Object { $_.Activity -eq 'DetachPublicIps' -and -not $_.Completed -and $_.PercentComplete -ge 0 })
    Assert-Test (($updates.PercentComplete -join ',') -eq '0,25,50,75,100') 'Serial progress updates after each verified binding, not only after each NIC.'

    New-ParallelFixture
    Set-UnboundFixture
    $ByoipTest.WriteGate = [Threading.CountdownEvent]::new(3)
    Invoke-Scenario 'parallel-delete-ips' @{ DeletePublicIps = $true; ThrottleLimit = 3 } ''
    Assert-Test ($ByoipTest.MaxActive -eq 3 -and $ByoipTest.Ips.Count -eq 1) 'IP deletions run concurrently within the configured limit.'

    $ByoipTest.WriteGate.Dispose()
    $ByoipTest.WriteGate = [Threading.CountdownEvent]::new(2)
    $ByoipTest.MaxActive = 0
    Invoke-Scenario 'parallel-delete-prefixes' @{ DeletePublicIpPrefixes = $true; ThrottleLimit = 2 } ''
    Assert-Test ($ByoipTest.MaxActive -eq 2 -and $ByoipTest.Prefixes.Count -eq 0) 'Prefix deletions run concurrently within the configured limit.'

    New-ParallelFixture
    Set-UnboundFixture
    $failedIps = @($ByoipTest.Ips | Where-Object { $_.properties.ipAddress -ne '198.51.101.0' } | Select-Object -First 2)
    $ByoipTest.FailIds[$failedIps[0].id.ToLowerInvariant()] = 91
    $ByoipTest.FailIds[$failedIps[1].id.ToLowerInvariant()] = 92
    $ByoipTest.WriteGate = [Threading.CountdownEvent]::new(2)
    Invoke-Scenario 'parallel-failure' @{ DeletePublicIps = $true; DeletePublicIpPrefixes = $true; ThrottleLimit = 2 } 'Phase DeletePublicIps failed'
    Assert-Test ($ByoipTest.Starts.Count -eq 2 -and $ByoipTest.Active -eq 0 -and $ByoipTest.Prompts.Count -eq 1) 'The first error stops the queue and later phases while both workers are awaited.'
    Assert-Test ($lastErrorText -like '*mock-error-91*' -and $lastErrorText -like '*mock-error-92*') 'Both errors are reported.'
    Assert-Test (-not @($ByoipTest.Progress | Where-Object { -not $_.Completed -and $_.PercentComplete -gt 0 }).Count) 'Failed jobs and unverified phases do not advance progress.'
    Assert-Test ($ByoipTest.Progress[-2].Completed -and $ByoipTest.Progress[-1].Completed) 'Progress bars close after a concurrent error.'
    $report = Get-ChildItem (Join-Path $testRoot 'parallel-failure') -Recurse -Filter journal.jsonl
    $events = @(Get-Content $report.FullName | ForEach-Object { $_ | ConvertFrom-Json })
    $failures = @($events | Where-Object { $_.event -eq 'WorkFailed' })
    Assert-Test ($failures.Count -eq 2 -and -not @($events | Where-Object { $_.event -in @('Verified', 'Finished') }).Count) 'Journal records both failures and no false successes.'
    foreach ($failure in $failures) {
        $code = $ByoipTest.FailIds[$failure.work.resourceId.ToLowerInvariant()]
        $otherCode = if ($code -eq 91) { 92 } else { 91 }
        Assert-Test ($failure.detail -like "*mock-error-$code*" -and $failure.detail -notlike "*mock-error-$otherCode*") 'Stderr is attributed to the correct resource without cross-contamination.'
    }
    $ByoipTest.FailIds = @{}
    $ByoipTest.WriteGate.Dispose()
    $ByoipTest.WriteGate = $null
    Invoke-Scenario 'parallel-failure-resume' @{ DeletePublicIps = $true; DeletePublicIpPrefixes = $true; ThrottleLimit = 2 } ''
    Assert-Test ($ByoipTest.Ips.Count -eq 1 -and $ByoipTest.Prefixes.Count -eq 0) 'Resuming after failure does not modify unrelated resources.'

    New-ParallelFixture
    Set-UnboundFixture
    $pendingIps = @($ByoipTest.Ips | Where-Object { $_.properties.ipAddress -ne '198.51.101.0' } | Select-Object -First 2)
    $ByoipTest.FailIds[$pendingIps[0].id.ToLowerInvariant()] = 93
    $ByoipTest.WaitForFailureKey = $pendingIps[1].id.ToLowerInvariant()
    $ByoipTest.WriteGate = [Threading.CountdownEvent]::new(2)
    Invoke-Scenario 'parallel-drain' @{ DeletePublicIps = $true; DeletePublicIpPrefixes = $true; ThrottleLimit = 2 } 'mock-error-93'
    Assert-Test ($ByoipTest.Starts.Count -eq 2 -and $ByoipTest.Active -eq 0 -and $ByoipTest.Prompts.Count -eq 1) 'The queue stops while already-started work completes after a failure.'
    Assert-Test ($pendingIps[1].id -notin $ByoipTest.Ips.id -and $pendingIps[0].id -in $ByoipTest.Ips.id) 'Partial result is preserved: successful work is not rolled back.'
    $ByoipTest.FailIds = @{}
    $ByoipTest.WaitForFailureKey = ''
    $ByoipTest.WriteGate.Dispose()
    $ByoipTest.WriteGate = $null
    $writesBeforeResume = $ByoipTest.Writes.Count
    Invoke-Scenario 'parallel-drain-resume' @{ DeletePublicIps = $true; DeletePublicIpPrefixes = $true; ThrottleLimit = 2 } ''
    Assert-Test ($ByoipTest.Writes.Count - $writesBeforeResume -eq 9 -and $ByoipTest.Ips.Count -eq 1) 'Resume does not repeat completed deletions.'

    New-ParallelFixture
    Invoke-Scenario 'parallel-whatif' @{ Full = $true; WhatIf = $true; ThrottleLimit = 4 } ''
    Assert-Test ($ByoipTest.Starts.Count -eq 0 -and $ByoipTest.Prompts.Count -eq 0) 'Parallel WhatIf starts no mutating workers and requests no approvals.'
    $overall = @($ByoipTest.Progress | Where-Object { $_.Id -eq 0 -and -not $_.Completed -and $_.PercentComplete -ge 0 })
    Assert-Test ($overall[-1].PercentComplete -eq 100 -and $overall[-1].Activity -like '*simulation*' -and $overall[-1].Status -like '*simulated*') 'WhatIf reports progress only for simulated phases.'
    Assert-Test (-not @($ByoipTest.Progress | Where-Object { $_.Id -eq 1 -and -not $_.Completed -and $_.PercentComplete -ge 0 }).Count) 'WhatIf does not invent Azure operation progress.'
    Invoke-Scenario 'invalid-throttle' @{ DetachPublicIps = $true; ThrottleLimit = 0 } 'ThrottleLimit'

    New-Fixture
    Invoke-Scenario 'inventory' @{} ''
    Assert-Test ($ByoipTest.Writes.Count -eq 0 -and $ByoipTest.PageReads -gt 0) 'Inventory is read-only and follows pagination.'
    $report = Get-ChildItem (Join-Path $testRoot 'inventory') -Recurse -Filter inventory.json
    $snapshot = Get-Content $report.FullName -Raw | ConvertFrom-Json
    Assert-Test ($snapshot.PublicIps.Count -eq 2) 'CIDR boundary: include .100.254 and excludes .101.0.'
    $lockReport = Get-ChildItem (Join-Path $testRoot 'inventory') -Recurse -Filter inventory-locks.json
    Assert-Test ((Get-Content $lockReport.FullName -Raw | ConvertFrom-Json).Count -eq 0) 'Inventory without locks produces an empty report.'

    New-Fixture
    $ByoipTest.Locks = @(
        @{ id = "$pip/providers/Microsoft.Authorization/locks/pip-delete"; name = 'pip-delete'; properties = @{ level = 'CanNotDelete'; notes = 'Change approval required' } },
        @{ id = "/subscriptions/$sub/resourceGroups/test-rg/providers/Microsoft.Authorization/locks/rg-readonly"; name = 'rg-readonly'; properties = @{ level = 'ReadOnly' } },
        @{ id = "$config/providers/Microsoft.Authorization/locks/config-lock"; name = 'config-lock'; properties = @{ level = 'CanNotDelete' } },
        @{ id = "/subscriptions/$sub/resourceGroups/test-rg-other/providers/Microsoft.Authorization/locks/outside"; name = 'outside'; properties = @{ level = 'ReadOnly' } }
    )
    Invoke-Scenario 'inventory-lock-details' @{ Inventory = $true } ''
    $lockReport = Get-ChildItem (Join-Path $testRoot 'inventory-lock-details') -Recurse -Filter inventory-locks.json
    $findings = @(Get-Content $lockReport.FullName -Raw | ConvertFrom-Json)
    Assert-Test ($findings.Count -eq 7) 'Report includes all applicable locks and excludes scopes with similar prefixes.'
    $direct = @($findings | Where-Object { $_.LockId -like '*/pip-delete' })
    Assert-Test ($direct.Count -eq 1 -and $direct[0].ResourceId -eq $pip -and $direct[0].Level -eq 'CanNotDelete' -and
        $direct[0].Scope -eq $pip -and $direct[0].Relationship -eq 'Direct' -and $direct[0].Notes -eq 'Change approval required') 'Direct lock details are complete.'
    Assert-Test (@($findings | Where-Object { $_.Relationship -eq 'Inherited' }).Count -eq 5) 'Resource group lock is reported for every affected resource.'
    Assert-Test (@($findings | Where-Object { $_.Relationship -eq 'Descendant' -and $_.ResourceId -eq $nic }).Count -eq 1) 'IP configuration lock is reported on the NIC.'
    $csvReport = Get-ChildItem (Join-Path $testRoot 'inventory-lock-details') -Recurse -Filter inventory-locks.csv
    Assert-Test (@(Import-Csv $csvReport.FullName).Count -eq $findings.Count -and $ByoipTest.Writes.Count -eq 0) 'CSV matches the JSON report and inventory remains read-only with locks.'
    Invoke-Scenario 'whatif-lock-details' @{ Full = $true; WhatIf = $true } 'Lock found'
    Assert-Test ($ByoipTest.Writes.Count -eq 0 -and $ByoipTest.Prompts.Count -eq 0) 'WhatIf is blocked by locks without an operational prompt.'

    New-Fixture
    $ByoipTest.LockReadFailure = $true
    Invoke-Scenario 'inventory-lock-read-failure' @{ Inventory = $true } 'Azure CLI exit=8'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'A lock read error is not treated as absence of locks.'

    New-Fixture
    $ByoipTest.LockOnApproval = $true
    Invoke-Scenario 'lock-added-during-approval' @{ DetachPublicIps = $true } 'Lock found'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'A lock added during approval is detected before any write.'

    New-Fixture
    Invoke-Scenario 'whatif-full' @{ Full = $true; WhatIf = $true } ''
    Assert-Test ($ByoipTest.Writes.Count -eq 0 -and $ByoipTest.Prompts.Count -eq 0) 'WhatIf makes no writes and requests no operational approvals.'
    Assert-Test (@(Get-ChildItem (Join-Path $testRoot 'whatif-full') -Recurse -Filter 'plan-*.json').Count -eq 6) 'WhatIf creates a plan for all six phases.'

    New-Fixture
    Invoke-Scenario 'full' @{ Full = $true } ''
    Assert-Test ($ByoipTest.Prompts.Count -eq 6 -and $ByoipTest.Writes.Count -eq 7) 'Full requests six approvals and executes seven commands.'
    Assert-Test (-not $ByoipTest.Target -and $ByoipTest.Ips.Count -eq 1) 'Target is deleted and the unrelated IP is preserved.'
    Assert-Test ($ByoipTest.Nics[0].properties.ipConfigurations.Count -eq 2 -and $ByoipTest.Nics[0].properties.ipConfigurations[1].properties.privateIPAddress -eq '10.0.0.5') 'IP configuration and private address are preserved.'

    Invoke-Scenario 'full-rerun' @{ Full = $true } ''
    Assert-Test ($ByoipTest.Writes.Count -eq 7) 'Rerunning against an already deleted target makes no writes.'

    New-Fixture
    Invoke-Scenario 'delete-before-detach' @{ DeletePublicIps = $true } 'Detach all Public IPs from NICs first.'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'Dependencies prevent premature deletion.'

    New-Fixture
    $ByoipTest.Refuse = $true
    Invoke-Scenario 'refusal' @{ Full = $true } 'was not approved'
    Assert-Test ($ByoipTest.Writes.Count -eq 0 -and $ByoipTest.Prompts.Count -eq 1) 'Refusal stops Full even with Confirm:false.'
    Assert-Test ($ByoipTest.Progress[-2].Completed -and $ByoipTest.Progress[-1].Completed -and
        -not @($ByoipTest.Progress | Where-Object { -not $_.Completed -and $_.PercentComplete -gt 0 }).Count) 'Refusal closes progress bars without marking phases complete.'

    New-Fixture
    $ByoipTest.Drift = $true
    Invoke-Scenario 'drift' @{ DetachPublicIps = $true } 'Inventory changed during approval'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'Inventory drift during approval prevents changes.'

    New-Fixture
    $ByoipTest.Denied = $true
    Invoke-Scenario 'permissions' @{ Full = $true; WhatIf = $true } 'Required permission not verified'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'notActions restrictions are not bypassed.'

    New-Fixture
    $ByoipTest.Locks = @(@{ id = "/subscriptions/$sub/providers/Microsoft.Authorization/locks/change-freeze" })
    Invoke-Scenario 'inherited-lock' @{ Full = $true } 'Lock found'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'An inherited lock blocks execution before the first write.'

    New-Fixture
    $ByoipTest.Locks = @(@{ id = "/subscriptions/$sub/resourceGroups/other-rg/providers/Microsoft.Authorization/locks/unrelated" })
    Invoke-Scenario 'unrelated-lock' @{ DetachPublicIps = $true; WhatIf = $true } ''

    New-Fixture
    $ByoipTest.Target.properties.prefixType = 'Parent'
    Invoke-Scenario 'global-regional' @{ Full = $true } 'Unsupported non-unified/Singular model'

    New-Fixture
    $ByoipTest.Ips[0].properties.ipConfiguration.id = "$base/loadBalancers/lb/frontendIPConfigurations/front"
    Invoke-Scenario 'unsupported-consumer' @{ Full = $true } 'Unsupported non-NIC association'

    New-Fixture
    $ByoipTest.Prefixes[0].properties.natGateway = @{ id = "$base/natGateways/nat" }
    Invoke-Scenario 'nat-gateway' @{ Full = $true } 'NAT Gateway'

    New-Fixture
    $ByoipTest.Target.properties.cidr = '198.51.100.0/25'
    Invoke-Scenario 'wrong-cidr' @{ Full = $true } 'Unexpected target identity'

    New-Fixture
    $ByoipTest.CorruptPrivate = $true
    Invoke-Scenario 'private-ip-integrity' @{ Full = $true } 'preservation check failed'
    Assert-Test ($ByoipTest.Writes.Count -eq 1) 'NIC verification failure prevents deletion phases.'

    New-Fixture
    $ByoipTest.Failure = $true
    Invoke-Scenario 'cli-failure' @{ Full = $true; WhatIf = $true } 'Azure CLI exit=9'

    New-Fixture
    Invoke-Scenario 'standalone-deprovision' @{ Deprovision = $true; WhatIf = $true } 'Delete all scoped Public IPs first.'

    New-Fixture
    $ByoipTest.Ips = @($ByoipTest.Ips | Where-Object { $_.properties.ipAddress -eq '198.51.101.0' })
    $ByoipTest.Prefixes = @()
    $null = $ByoipTest.Nics[0].properties.ipConfigurations[1].properties.Remove('publicIPAddress')
    $ByoipTest.Target.properties.commissionedState = 'Deprovisioned'
    Invoke-Scenario 'whatif-completed-states' @{ Full = $true; WhatIf = $true } ''
    $plans = @(Get-ChildItem (Join-Path $testRoot 'whatif-completed-states') -Recurse -Filter 'plan-*.json')
    $updates = @($plans | Where-Object { $_.Name -in @('plan-Decommission.json', 'plan-Deprovision.json') } |
        ForEach-Object { Get-Content $_.FullName -Raw } | Where-Object { $_ -like '*update*' })
    Assert-Test ($updates.Count -eq 0 -and $ByoipTest.Writes.Count -eq 0) 'WhatIf does not plan already-completed transitions.'
    foreach ($plan in $plans) {
        $json = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText($plan.FullName))
        Assert-Test ($json.RootElement.ValueKind -eq [Text.Json.JsonValueKind]::Array) 'Plans are always serialized as JSON arrays, including empty plans.'
        $json.Dispose()
    }

    New-Fixture
    Invoke-Scenario 'prefix-delete-before-ip-delete' @{ DeletePublicIpPrefixes = $true; WhatIf = $true } 'Delete all scoped Public IPs first.'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'Single-phase WhatIf does not assume unselected phases have run.'

    $crossSub = '22222222-2222-2222-2222-222222222222'
    function Set-CrossSubscriptionFixture {
        New-Fixture
        $ByoipTest.SubscriptionIds = @($sub, $crossSub, '33333333-3333-3333-3333-333333333333', '44444444-4444-4444-4444-444444444444')
        foreach ($kind in @('Prefixes', 'Ips', 'Nics')) {
            $json = ConvertTo-Json -InputObject $ByoipTest[$kind] -Depth 100
            $ByoipTest[$kind] = @(($json.Replace($sub, $crossSub)) | ConvertFrom-Json -AsHashtable -Depth 100)
        }
        $ByoipTest.Prefixes[0].properties.customIPPrefix.id = $target
        $ByoipTest.Target.properties.publicIpPrefixes = @(@{ id = $ByoipTest.Prefixes[0].id })
    }

    Set-CrossSubscriptionFixture
    Invoke-Scenario 'cross-subscription-whatif' @{ Full = $true; WhatIf = $true } ''
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'Multi-subscription WhatIf makes no writes.'
    $report = Get-ChildItem (Join-Path $testRoot 'cross-subscription-whatif') -Recurse -Filter inventory.json
    $snapshot = Get-Content $report.FullName -Raw | ConvertFrom-Json
    Assert-Test ($snapshot.SubscriptionIds.Count -eq 4 -and $snapshot.PublicIps.Count -eq 2 -and $snapshot.Bindings.Count -eq 1) 'Inventory aggregates resources without duplicates.'
    foreach ($scanId in $ByoipTest.SubscriptionIds) {
        foreach ($kind in @('customIPPrefixes', 'publicIPPrefixes', 'publicIPAddresses', 'networkInterfaces', 'Microsoft.Authorization/locks')) {
            Assert-Test (@($ByoipTest.Reads | Where-Object { $_ -like "/subscriptions/$scanId/*/$kind" }).Count -gt 0) "Scans $kind in $scanId."
        }
    }
    Assert-Test ($ByoipTest.PageReads -gt 0) 'Pagination works in the derived subscription.'

    Set-CrossSubscriptionFixture
    Invoke-Scenario 'cross-subscription-full' @{ Full = $true } ''
    Assert-Test ($ByoipTest.Writes.Count -eq 7 -and $ByoipTest.Prompts.Count -eq 6 -and -not $ByoipTest.Target) 'Full modifies each resource in its own subscription.'
    Assert-Test ($ByoipTest.Ips.Count -eq 1) 'Unrelated IP is preserved in the derived subscription.'

    Set-CrossSubscriptionFixture
    $ByoipTest.Locks = @(@{ id = "/subscriptions/$crossSub/providers/Microsoft.Authorization/locks/prod-freeze" })
    Invoke-Scenario 'cross-subscription-lock' @{ Full = $true } 'Lock found'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'A lock in the derived subscription blocks every write.'

    Set-CrossSubscriptionFixture
    $ByoipTest.DeniedSubscription = $crossSub
    Invoke-Scenario 'cross-subscription-permissions' @{ Full = $true; WhatIf = $true } 'Required permission not verified'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'RBAC is checked in the correct subscription.'

    Set-CrossSubscriptionFixture
    $ByoipTest.UnavailableSubscription = $crossSub
    Invoke-Scenario 'cross-subscription-unavailable' @{ Full = $true; WhatIf = $true } 'Azure CLI exit=7'
    Assert-Test ($ByoipTest.Writes.Count -eq 0) 'An inaccessible subscription is not ignored.'

    Set-CrossSubscriptionFixture
    $ByoipTest.OtherTenantSubscription = $crossSub
    Invoke-Scenario 'cross-subscription-tenant' @{ Full = $true } 'same tenant'

    Set-CrossSubscriptionFixture
    $ByoipTest.Target.properties.publicIpPrefixes[0].id = '/subscriptions/55555555-5555-5555-5555-555555555555/resourceGroups/outside/providers/Microsoft.Network/publicIPPrefixes/outside'
    Invoke-Scenario 'cross-subscription-outside-scope' @{ Full = $true } 'not inventoried'
    Assert-Test ($ByoipTest.Writes.Count -eq 0 -and @($ByoipTest.Reads | Where-Object { $_ -like '*55555555*' }).Count -eq 0) 'Out-of-scope dependencies block execution without expanding scope.'

    New-Fixture
    Invoke-Scenario 'detach-only' @{ DetachPublicIps = $true } ''
    Assert-Test ($ByoipTest.Writes.Count -eq 1 -and $ByoipTest.Ips.Count -eq 3) 'A single switch does not start later phases.'
    Invoke-Scenario 'delete-only' @{ DeletePublicIps = $true } ''
    Assert-Test ($ByoipTest.Ips.Count -eq 1 -and $ByoipTest.Prefixes.Count -eq 1) 'Deleting IPs alone does not delete the prefix.'

    New-Fixture
    Set-UnboundFixture
    $ByoipTest.Ips = @($ByoipTest.Ips[2])
    $ByoipTest.Prefixes = @()
    $ByoipTest.Target.properties.commissionedState = 'Decommissioning'
    $ByoipTest.Pending = $true
    $ByoipTest.PollCompleteAfter = 3
    Invoke-Scenario 'prefix-poll-progress' @{ Decommission = $true; PollSeconds = 1 } ''
    $updates = @($ByoipTest.Progress | Where-Object { $_.Id -eq 1 -and -not $_.Completed -and $_.Status -like 'Waiting for Provisioned*' })
    Assert-Test ($updates.Count -eq 2 -and -not @($updates | Where-Object { $_.PercentComplete -ne -1 }).Count) 'Azure waits display the current state with indeterminate progress, not fabricated percentages.'
    Assert-Test ($updates[0].Status -like '*Decommissioning*' -and $updates[-1].Status -like '*Provisioned*' -and $ByoipTest.Writes.Count -eq 0) 'Polling updates without resubmitting in-progress transitions.'

    if (-not $SkipPollingTimeout) {
    $ByoipTest.PollCompleteAfter = 0
    $ByoipTest.Target.properties.commissionedState = 'Decommissioning'
    $ByoipTest.Prefixes = @()
    $ByoipTest.Pending = $true
    Invoke-Scenario 'async-resume' @{ Decommission = $true; PollSeconds = 1; TimeoutMinutes = 1 } 'Timeout'
    Assert-Test ($ByoipTest.PollReads -gt 1 -and $ByoipTest.Writes.Count -eq 0) 'Asynchronous resume polls without resubmitting the update.'
    }
    Write-Host 'All offline tests passed.'
} finally {
    if ($global:ByoipTest.WriteGate) { $global:ByoipTest.WriteGate.Dispose() }
    [AppDomain]::CurrentDomain.SetData('ByoipOfflineFixture', $oldFixture)
    Remove-Item Function:\az
    Remove-Item Function:\Read-Host
    Remove-Item Function:\Write-Progress
    if ($oldAz) { Set-Item Function:\az $oldAz.ScriptBlock }
    if ($oldReadHost) { Set-Item Function:\Read-Host $oldReadHost.ScriptBlock }
    if ($oldWriteProgress) { Set-Item Function:\Write-Progress $oldWriteProgress.ScriptBlock }
    Remove-Variable ByoipTest -Scope Global -ErrorAction SilentlyContinue
    # This path was created by the test and contains no user files.
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
