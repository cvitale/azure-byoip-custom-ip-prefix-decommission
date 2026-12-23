#Requires -Version 7.2
<#
.SYNOPSIS
Phased BYOIP decommissioning with Azure CLI, inventory, and approvals.
.DESCRIPTION
Without a phase switch, the script only inventories resources. -Full selects every phase.
-WhatIf reads Azure and saves local reports without making Azure changes.
Supports only unified IPv4 Custom IP Prefix resources (prefixType Singular).
Inventories every supplied subscription ID, including the Custom IP Prefix subscription.
Does not delete VNet subnets, NICs, IP configurations, or private IP addresses.
Detach and IP/prefix deletion use at most ThrottleLimit concurrent jobs.
Bindings on the same NIC and all phases run sequentially. Automatic retries are disabled.
Displays overall and per-operation progress; Azure wait durations are indeterminate.
.PARAMETER ThrottleLimit
Maximum concurrent jobs for the first three phases; defaults to 8.
Set to 1 for serial execution. On the first error, no new jobs are started;
in-flight jobs are awaited and all later phases are blocked.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [string] $CustomIpPrefixId,
    [Parameter(Mandatory)]
    [string] $ExpectedCidr,
    [Parameter(Mandatory)]
    [string] $ExpectedLocation,
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string[]] $SubscriptionIds,
    [switch] $Inventory,
    [switch] $DetachPublicIps,
    [switch] $DeletePublicIps,
    [switch] $DeletePublicIpPrefixes,
    [switch] $Decommission,
    [switch] $Deprovision,
    [switch] $DeleteCustomIpPrefix,
    [switch] $Full,
    [ValidateRange(1, [int]::MaxValue)] [int] $ThrottleLimit = 8,
    [string] $OutputDirectory = (Join-Path $PSScriptRoot 'decommission-reports'),
    [ValidateRange(1, 1440)] [int] $TimeoutMinutes = 360,
    [ValidateRange(1, 300)] [int] $PollSeconds = 30
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$apiVersion = '2023-11-01'
$phaseOrder = @('DetachPublicIps', 'DeletePublicIps', 'DeletePublicIpPrefixes', 'Decommission', 'Deprovision', 'DeleteCustomIpPrefix')
$selected = @($phaseOrder | Where-Object { $PSBoundParameters.ContainsKey($_) -and $PSBoundParameters[$_] })
if ($Full -and ($selected.Count -gt 0 -or $Inventory)) {
    throw '-Full cannot be combined with phase switches or -Inventory.'
}
if ($Inventory -and $selected.Count -gt 0) { throw '-Inventory cannot be combined with phase switches.' }
if ($Full) { $selected = $phaseOrder }
if ($CustomIpPrefixId -notmatch '^/subscriptions/([0-9a-f-]{36})/resourceGroups/([^/]+)/providers/Microsoft\.Network/customIpPrefixes/([^/]+)$') {
    throw 'CustomIpPrefixId must be the full resource ID of a Custom IP Prefix.'
}
$subscriptionId = $Matches[1]
$SubscriptionIds = @(@($subscriptionId) + @($SubscriptionIds) | ForEach-Object {
    if ($_ -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw "Invalid subscription ID: $_"
    }
    $_.ToLowerInvariant()
} | Select-Object -Unique)
$CustomIpPrefixId = $CustomIpPrefixId.TrimEnd('/')
$azCommand = Get-Command az -ErrorAction Stop
$azLauncherArguments = @()
if ($IsWindows -and $azCommand.CommandType -eq 'Application' -and [IO.Path]::GetExtension($azCommand.Source) -ieq '.cmd') {
    # The CMD wrapper interprets '&' and '%' in ARM nextLinks; invoke the same entry point without a shell.
    $azPython = [IO.Path]::GetFullPath((Join-Path (Split-Path $azCommand.Source) '..\python.exe'))
    if (-not (Test-Path -LiteralPath $azPython -PathType Leaf)) {
        throw "Azure CLI's bundled Python was not found: $azPython. Repair the Azure CLI installation for Windows."
    }
    $azCommand = Get-Command $azPython -ErrorAction Stop
    $azLauncherArguments = @('-IBm', 'azure.cli')
}
$runDirectory = Join-Path ([IO.Path]::GetFullPath($OutputDirectory)) ("{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($runDirectory)
$journalPath = Join-Path $runDirectory 'journal.jsonl'
$journalSync = [object]::new()
$workContext = $null
$progressActivity = if ($WhatIfPreference) { 'BYOIP decommission simulation' } else { 'BYOIP decommission' }
$progressLabel = if ($WhatIfPreference) { 'simulated' } else { 'completed' }

function Write-Journal {
    param([string] $Event, $Detail)
    $entry = @{ timeUtc = [datetime]::UtcNow.ToString('o'); event = $Event; detail = $Detail }
    if ($workContext) { $entry.work = $workContext }
    $line = $entry | ConvertTo-Json -Depth 50 -Compress
    [Threading.Monitor]::Enter($journalSync)
    try { [IO.File]::AppendAllText($journalPath, $line + [Environment]::NewLine) }
    finally { [Threading.Monitor]::Exit($journalSync) }
}

function Get-SubscriptionForId {
    param([string] $Id)
    if ($Id -notmatch '^(?:https://management\.azure\.com)?/subscriptions/([0-9a-f-]{36})(?:/|\?|$)') {
        throw "Cannot determine subscription from resource path: $Id"
    }
    $idSubscription = $Matches[1]
    if ($idSubscription -notin $SubscriptionIds) {
        throw "Subscription is outside the configured scope: $idSubscription"
    }
    return $idSubscription
}

function Get-CommandSubscription {
    param([string[]] $Arguments)
    $explicitIndex = [array]::IndexOf($Arguments, '--subscription')
    if ($explicitIndex -ge 0) {
        return Get-SubscriptionForId "/subscriptions/$($Arguments[$explicitIndex + 1])"
    }
    foreach ($option in @('--ids', '--url')) {
        $index = [array]::IndexOf($Arguments, $option)
        if ($index -ge 0) { return Get-SubscriptionForId $Arguments[$index + 1] }
    }
    throw 'Command has no explicit subscription or resource ID/URL.'
}

function Invoke-AzJson {
    param([string[]] $Arguments)
    # Local stderr redirection must also work during WhatIf.
    # Azure writes are only allowed from the caller's approved branch.
    $WhatIfPreference = $false
    $errorPath = Join-Path $runDirectory ("az-stderr-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    $commandSubscription = Get-CommandSubscription $Arguments
    $subscriptionArguments = if ('--subscription' -in $Arguments) { @() } else { @('--subscription', $commandSubscription) }
    try {
        $output = & $azCommand @azLauncherArguments @Arguments @subscriptionArguments --only-show-errors --output json 2> $errorPath
        $exitCode = $LASTEXITCODE
        $stderr = [IO.File]::ReadAllText($errorPath)
        if ($exitCode -ne 0) {
            throw "Azure CLI exit=$exitCode, az $($Arguments -join ' '): $stderr"
        }
        if ($stderr.Trim()) { Write-Warning $stderr }
        $text = $output -join [Environment]::NewLine
        if ($text.Trim()) { return ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 }
    } finally {
        [IO.File]::Delete($errorPath)
    }
}

function Get-ArmCollection {
    param([string] $Path)
    $url = "https://management.azure.com$Path"
    do {
        $page = Invoke-AzJson @('rest', '--method', 'get', '--url', $url)
        if ($null -eq $page -or -not $page.ContainsKey('value')) { throw "Invalid ARM response: $url" }
        foreach ($item in $page.value) { $item }
        $url = $page.nextLink
        if ($url -and -not $url.StartsWith('https://management.azure.com/', [StringComparison]::OrdinalIgnoreCase)) {
            throw "ARM nextLink is not allowed: $url"
        }
    } while ($url)
}

function Get-NetworkResource {
    param([string] $Id)
    Invoke-AzJson @('rest', '--method', 'get', '--url', "https://management.azure.com${Id}?api-version=$apiVersion")
}

function ConvertTo-IPv4Number {
    param([string] $Address)
    $ip = [Net.IPAddress]::Parse($Address)
    if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw "IPv4 address required: $Address" }
    $bytes = $ip.GetAddressBytes()
    return [uint64]$bytes[0] * 16777216 + [uint64]$bytes[1] * 65536 + [uint64]$bytes[2] * 256 + [uint64]$bytes[3]
}

function Get-IPv4Range {
    param([string] $Cidr)
    if ($Cidr -notmatch '^([^/]+)/([0-9]|[12][0-9]|3[0-2])$') { throw "Invalid IPv4 CIDR: $Cidr" }
    $number = ConvertTo-IPv4Number $Matches[1]
    $size = [uint64][math]::Pow(2, 32 - [int]$Matches[2])
    if ($number % $size -ne 0) { throw "CIDR does not start on a network boundary: $Cidr" }
    return @{ Start = $number; End = $number + $size - 1 }
}

$targetRange = Get-IPv4Range $ExpectedCidr
function Test-InTargetRange {
    param([string] $Address)
    if (-not $Address -or $Address.Contains(':')) { return $false }
    $number = ConvertTo-IPv4Number $Address
    return $number -ge $targetRange.Start -and $number -le $targetRange.End
}

function Get-Inventory {
    $customs = @(
        foreach ($scanId in $SubscriptionIds) {
            Get-ArmCollection "/subscriptions/$scanId/providers/Microsoft.Network/customIPPrefixes?api-version=$apiVersion"
        }
    )
    $targets = @($customs | Where-Object { $_.id -ieq $CustomIpPrefixId })
    if ($targets.Count -gt 1) { throw 'Custom IP Prefix duplicato nella risposta ARM.' }
    $target = if ($targets.Count) { $targets[0] } else { $null }
    $prefixes = @(
        foreach ($scanId in $SubscriptionIds) {
            Get-ArmCollection "/subscriptions/$scanId/providers/Microsoft.Network/publicIPPrefixes?api-version=$apiVersion"
        }
    ) | Where-Object {
        $_.properties.customIPPrefix.id -ieq $CustomIpPrefixId
    }
    $prefixes = @($prefixes)
    $prefixIds = @{}
    foreach ($prefix in $prefixes) { $prefixIds[$prefix.id] = $true }
    $ips = @(
        foreach ($scanId in $SubscriptionIds) {
            Get-ArmCollection "/subscriptions/$scanId/providers/Microsoft.Network/publicIPAddresses?api-version=$apiVersion"
        }
    ) | Where-Object {
        (Test-InTargetRange $_.properties.ipAddress) -or
        ($_.properties.publicIPPrefix.id -and $prefixIds.ContainsKey($_.properties.publicIPPrefix.id))
    }
    $ips = @($ips)
    $ipIds = @{}
    foreach ($ip in $ips) { $ipIds[$ip.id] = $true }
    $nics = @(
        foreach ($scanId in $SubscriptionIds) {
            Get-ArmCollection "/subscriptions/$scanId/providers/Microsoft.Network/networkInterfaces?api-version=$apiVersion"
        }
    )
    $bindings = @(
        foreach ($nic in $nics) {
            foreach ($config in $nic.properties.ipConfigurations) {
                if ($config.properties.publicIPAddress.id -and $ipIds.ContainsKey($config.properties.publicIPAddress.id)) {
                    @{
                        NicId = $nic.id; ConfigId = $config.id; ConfigName = $config.name
                        PublicIpId = $config.properties.publicIPAddress.id
                        PrivateIp = $config.properties.privateIPAddress
                        PrivateAllocation = $config.properties.privateIPAllocationMethod
                        SubnetId = $config.properties.subnet.id
                        Primary = $config.properties.primary
                    }
                }
            }
        }
    )
    $involvedNics = @($nics | Where-Object { $nicId = $_.id; @($bindings | Where-Object { $_.NicId -ieq $nicId }).Count -gt 0 })
    return @{
        CapturedUtc = [datetime]::UtcNow.ToString('o'); SubscriptionId = $subscriptionId
        SubscriptionIds = $SubscriptionIds
        Subscriptions = @(
            foreach ($scanId in $SubscriptionIds) {
                @{
                    Id = $scanId
                    PublicIps = @($ips | Where-Object { (Get-SubscriptionForId $_.id) -eq $scanId }).Count
                    Bindings = @($bindings | Where-Object { (Get-SubscriptionForId $_.NicId) -eq $scanId }).Count
                    PublicIpPrefixes = @($prefixes | Where-Object { (Get-SubscriptionForId $_.id) -eq $scanId }).Count
                }
            }
        )
        TargetId = $CustomIpPrefixId; ExpectedCidr = $ExpectedCidr; CustomPrefix = $target
        PublicIpPrefixes = $prefixes; PublicIps = $ips; Bindings = $bindings; Nics = $involvedNics
        Children = @($customs | Where-Object { $_.properties.customIpPrefixParent.id -ieq $CustomIpPrefixId })
    }
}

function Save-Snapshot {
    param($State, [string] $Name)
    [IO.File]::WriteAllText((Join-Path $runDirectory "$Name.json"), ($State | ConvertTo-Json -Depth 100))
    $rows = @(
        foreach ($ip in $State.PublicIps) {
            $bindings = @($State.Bindings | Where-Object { $_.PublicIpId -ieq $ip.id })
            [pscustomobject]@{
                PublicIpId = $ip.id; Address = $ip.properties.ipAddress
                PublicIpPrefixId = $ip.properties.publicIPPrefix.id
                IpConfigurationId = $ip.properties.ipConfiguration.id
                NicId = ($bindings.NicId -join ';')
                PrivateIp = ($bindings.PrivateIp -join ';')
                SubnetId = ($bindings.SubnetId -join ';')
            }
        }
    )
    if ($rows.Count) {
        [IO.File]::WriteAllLines((Join-Path $runDirectory "$Name.csv"), [string[]]($rows | ConvertTo-Csv -NoTypeInformation))
    }
}

function Assert-Inventory {
    param($State)
    $target = $State.CustomPrefix
    if (-not $target) {
        if ($State.PublicIps.Count -or $State.PublicIpPrefixes.Count -or $State.Children.Count) {
            throw 'Target is absent but scoped resources remain. Manual intervention is required.'
        }
        return
    }
    if ($target.properties.cidr -cne $ExpectedCidr -or $target.location -ine $ExpectedLocation) {
        throw "Unexpected target identity: CIDR=$($target.properties.cidr), location=$($target.location)."
    }
    if ($target.properties.prefixType -ine 'Singular' -or $target.properties.customIpPrefixParent.id -or $State.Children.Count) {
        throw 'Unsupported non-unified/Singular model: STOP. Global/regional requires a separate runbook; no parent or child is modified.'
    }
    if ($target.properties.provisioningState -notin @('Succeeded', 'Updating')) {
        throw "Invalid provisioning state: $($target.properties.provisioningState); $($target.properties.failedReason)"
    }
    if ($target.properties.commissionedState -notin @('Commissioned', 'CommissionedNoInternetAdvertise', 'Decommissioning', 'Provisioned', 'Deprovisioning', 'Deprovisioned')) {
        throw "Unsupported commissioned state: $($target.properties.commissionedState)"
    }
    foreach ($reference in $target.properties.publicIpPrefixes) {
        if ($reference.id -inotIn @($State.PublicIpPrefixes.id)) { throw "Public IP Prefix was not inventoried: $($reference.id)" }
    }
    foreach ($prefix in $State.PublicIpPrefixes) {
        $range = Get-IPv4Range $prefix.properties.ipPrefix
        if ($range.Start -lt $targetRange.Start -or $range.End -gt $targetRange.End) { throw "Prefix is outside the target CIDR: $($prefix.id)" }
        if ($prefix.properties.natGateway.id) { throw "Prefix is associated with a NAT Gateway: $($prefix.id). Manual detachment is required." }
        foreach ($reference in $prefix.properties.publicIPAddresses) {
            if ($reference.id -inotIn @($State.PublicIps.id)) { throw "Public IP was not inventoried: $($reference.id)" }
        }
    }
    foreach ($ip in $State.PublicIps) {
        if (-not (Test-InTargetRange $ip.properties.ipAddress)) { throw "Derived IP has no valid address in the CIDR: $($ip.id)" }
        $owner = $ip.properties.publicIPPrefix.id
        if ($owner) { $null = Get-SubscriptionForId $owner }
        if ($owner -and $owner -inotIn @($State.PublicIpPrefixes.id)) { throw "IP is associated with a prefix outside the target: $($ip.id)" }
        foreach ($property in @('natGateway', 'linkedPublicIPAddress', 'servicePublicIPAddress')) {
            if ($ip.properties[$property].id) { throw "Unsupported IP dependency ($property): $($ip.id)" }
        }
        $binding = @($State.Bindings | Where-Object { $_.PublicIpId -ieq $ip.id })
        $association = $ip.properties.ipConfiguration.id
        if ($binding.Count -gt 1 -or ($binding.Count -and -not $association) -or ($association -and ($binding.Count -ne 1 -or $binding[0].ConfigId -ine $association))) {
            throw "Unsupported non-NIC association or inconsistent inventory: $($ip.id) -> $association"
        }
    }
}

function Assert-Access {
    param([string] $Id, [string] $Action)
    $scope = ($Id -split '/providers/')[0]
    if (-not $script:permissionCache.ContainsKey($scope)) {
        $script:permissionCache[$scope] = @(Get-ArmCollection "${scope}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01")
    }
    $permissions = $script:permissionCache[$scope]
    $allowed = $false
    foreach ($permission in $permissions) {
        $includes = @($permission.actions | Where-Object { $Action -like $_ }).Count -gt 0
        $excludes = @($permission.notActions | Where-Object { $Action -like $_ }).Count -gt 0
        if ($includes -and -not $excludes) { $allowed = $true }
    }
    if (-not $allowed) {
        $permissions = @(Get-ArmCollection "${Id}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01")
        foreach ($permission in $permissions) {
            if (@($permission.actions | Where-Object { $Action -like $_ }).Count -and
                -not @($permission.notActions | Where-Object { $Action -like $_ }).Count) { $allowed = $true }
        }
    }
    if (-not $allowed) { throw "Required permission not verified: $Action on $Id" }
}

function Get-ResourceLocks {
    param([string] $Id)
    $script:lockCache | Where-Object {
        $scope = $_.id -replace '/providers/Microsoft.Authorization/locks/[^/]+$', ''
        $Id -ieq $scope -or $Id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase) -or
        $scope.StartsWith("$Id/", [StringComparison]::OrdinalIgnoreCase)
    }
}

function Assert-NoLocks {
    param([string] $Id)
    $locks = @(Get-ResourceLocks $Id)
    if ($locks.Count) {
        $details = @($locks | ForEach-Object { "$($_.id) [level=$($_.properties.level)]" }) -join ', '
        throw "Lock found in scope: $details; resource=$Id. It will not be removed automatically."
    }
}

function Assert-PhaseAccess {
    param($State, [string] $Phase)
    $resources = switch ($Phase) {
        'DetachPublicIps' { @($State.Nics) }
        'DeletePublicIps' { @($State.PublicIps) }
        'DeletePublicIpPrefixes' { @($State.PublicIpPrefixes) }
        default { @($State.CustomPrefix) }
    }
    $verb = if ($Phase -like 'Delete*') { 'delete' } else { 'write' }
    foreach ($resource in $resources) {
        if (-not $resource) { continue }
        Assert-Access $resource.id "$($resource.type)/$verb"
        Assert-NoLocks $resource.id
    }
}

function Reset-AccessChecks {
    param($State, [string] $ReportName)
    $script:permissionCache = @{}
    $script:lockCache = @(
        foreach ($scanId in $SubscriptionIds) {
            Get-ArmCollection "/subscriptions/$scanId/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
        }
    )
    $rows = @(
        $resources = @(@($State.CustomPrefix) + @($State.PublicIpPrefixes) + @($State.PublicIps) + @($State.Nics) + @($State.Children) |
            Where-Object { $_ } | Sort-Object -Property { $_.id } -Unique)
        foreach ($resource in $resources) {
            foreach ($lock in (Get-ResourceLocks $resource.id)) {
                $scope = $lock.id -replace '/providers/Microsoft.Authorization/locks/[^/]+$', ''
                $relationship = if ($resource.id -ieq $scope) { 'Direct' } elseif ($resource.id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)) { 'Inherited' } else { 'Descendant' }
                [pscustomobject][ordered]@{
                    ResourceId = $resource.id; LockId = $lock.id; Name = $lock.name
                    Level = $lock.properties.level; Scope = $scope
                    Relationship = $relationship; Notes = $lock.properties.notes
                }
            }
        }
    )
    [IO.File]::WriteAllText((Join-Path $runDirectory "$ReportName-locks.json"), (ConvertTo-Json -InputObject $rows -Depth 20))
    $csv = if ($rows.Count) { @($rows | ConvertTo-Csv -NoTypeInformation) } else { @('"ResourceId","LockId","Name","Level","Scope","Relationship","Notes"') }
    [IO.File]::WriteAllLines((Join-Path $runDirectory "$ReportName-locks.csv"), [string[]]$csv)
    Write-Journal 'LocksChecked' @{ report = $ReportName; affectedResources = @($rows.ResourceId | Select-Object -Unique).Count; findings = $rows }
    if ($rows.Count) {
        foreach ($group in ($rows | Group-Object LockId)) {
            $lock = $group.Group[0]
            Write-Warning "LOCK: $($lock.Name) [$($lock.Level)]; scope=$($lock.Scope); affected resources=$($group.Count); id=$($lock.LockId)"
        }
        Write-Host "Per-resource lock details: $ReportName-locks.json / $ReportName-locks.csv"
    } else {
        Write-Host 'Lock check complete: no locks found on scoped resources.'
    }
}

function Get-InventorySignature {
    param($State)
    @(@($State.CustomPrefix) + @($State.PublicIpPrefixes) + @($State.PublicIps) + @($State.Nics) + @($State.Children) |
        Where-Object { $_ } | Sort-Object -Property { $_.id } | ForEach-Object {
            if (-not $_.etag) { throw "Missing ETag: cannot check for concurrent changes on $($_.id)" }
            "$($_.id)|$($_.etag)"
        }) -join "`n"
}

function Get-DetachCommand {
    param($Binding)
    if ($Binding.NicId -notmatch '^/subscriptions/[^/]+/resourceGroups/([^/]+)/providers/Microsoft.Network/networkInterfaces/([^/]+)$') {
        throw "Unsupported NIC: $($Binding.NicId)"
    }
    ,@('network', 'nic', 'ip-config', 'update', '--resource-group', $Matches[1], '--nic-name', $Matches[2],
        '--name', $Binding.ConfigName, '--public-ip-address', 'null', '--subscription', (Get-SubscriptionForId $Binding.NicId))
}

function Assert-PhaseDependencies {
    param($State, [string] $Phase)
    if ($Phase -eq 'DeletePublicIps') {
        if ($State.Bindings.Count -or @($State.PublicIps | Where-Object { $_.properties.ipConfiguration.id }).Count) {
            throw 'Detach all Public IPs from NICs first.'
        }
    }
    if ($Phase -in @('DeletePublicIpPrefixes', 'Decommission', 'Deprovision', 'DeleteCustomIpPrefix') -and $State.PublicIps.Count) {
        throw 'Delete all scoped Public IPs first.'
    }
    if ($Phase -in @('Decommission', 'Deprovision', 'DeleteCustomIpPrefix') -and $State.PublicIpPrefixes.Count) {
        throw 'Delete all derived Public IP Prefix resources first.'
    }
}

function Wait-PrefixState {
    param([string] $Desired, [string[]] $Pending, [string] $Phase)
    $deadline = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    do {
        $resource = Get-NetworkResource $CustomIpPrefixId
        $state = $resource.properties.commissionedState
        Write-Host "Custom IP Prefix: $state; provisioning=$($resource.properties.provisioningState)"
        Write-Progress -Id 1 -ParentId 0 -Activity $Phase -PercentComplete -1 `
            -Status "Waiting for $Desired; state: $state; provisioning: $($resource.properties.provisioningState)"
        if ($resource.properties.provisioningState -eq 'Failed' -or $state -match 'Failed') {
            throw "Operation failed: $state; $($resource.properties.failedReason)"
        }
        if ($state -eq $Desired -and $resource.properties.provisioningState -eq 'Succeeded') { return }
        if ($state -ne $Desired -and $state -notin $Pending) { throw "Unexpected state while waiting: $state" }
        if ([datetime]::UtcNow -ge $deadline) { throw "Timeout waiting for $Desired. Verify the state and rerun the same phase; no later phase was started." }
        Start-Sleep -Seconds $PollSeconds
    } while ($true)
}

function Get-PhaseCommands {
    param($State, [string] $Phase)
    switch ($Phase) {
        'DetachPublicIps' {
            foreach ($binding in $State.Bindings) {
                Get-DetachCommand $binding
            }
        }
        'DeletePublicIps' {
            foreach ($ip in $State.PublicIps) { ,@('network', 'public-ip', 'delete', '--ids', $ip.id) }
        }
        'DeletePublicIpPrefixes' {
            foreach ($prefix in $State.PublicIpPrefixes) { ,@('network', 'public-ip', 'prefix', 'delete', '--ids', $prefix.id) }
        }
        'Decommission' {
            if ($State.CustomPrefix.properties.commissionedState -in @('Commissioned', 'CommissionedNoInternetAdvertise')) {
                ,@('network', 'custom-ip', 'prefix', 'update', '--ids', $CustomIpPrefixId, '--state', 'decommission', '--no-wait')
            }
        }
        'Deprovision' {
            if ($State.CustomPrefix.properties.commissionedState -eq 'Provisioned') {
                ,@('network', 'custom-ip', 'prefix', 'update', '--ids', $CustomIpPrefixId, '--state', 'deprovision', '--no-wait')
            }
        }
        'DeleteCustomIpPrefix' { ,@('network', 'custom-ip', 'prefix', 'delete', '--ids', $CustomIpPrefixId) }
    }
}

function Invoke-VerifiedCommand {
    param([string[]] $Arguments)
    Write-Journal 'CommandStarted' $Arguments
    $null = Invoke-AzJson $Arguments
    Write-Journal 'CommandReturned' $Arguments
}

function Write-PhaseProgress {
    param([string] $Phase)
    $completed = $parallelState.Completed
    if ($completed -eq $parallelState.LastReported) { return }
    $parallelState.LastReported = $completed
    $total = $parallelState.Total
    $percent = if ($total) { [int][math]::Floor(100.0 * $completed / $total) } else { 100 }
    $status = if ($total) { "$completed/$total operations completed" } else { 'No operations required' }
    Write-Progress -Id 1 -ParentId 0 -Activity $Phase -Status $status -PercentComplete $percent
}

function Complete-PhaseOperation {
    param([string] $Phase)
    [Threading.Monitor]::Enter($parallelState.SyncRoot)
    try { $parallelState.Completed++ }
    finally { [Threading.Monitor]::Exit($parallelState.SyncRoot) }
    if (-not $isProgressWorker) { Write-PhaseProgress $Phase }
}

function Invoke-DetachBindings {
    param([object[]] $Bindings, [string] $Phase)
        foreach ($binding in $Bindings) {
            if ($parallelState.Failed) {
                throw [OperationCanceledException]::new("Detach stopped after another job failed: $($binding.NicId)")
            }
            $before = Get-NetworkResource $binding.NicId
            $config = @($before.properties.ipConfigurations | Where-Object { $_.id -ieq $binding.ConfigId })
            if ($config.Count -ne 1 -or $config[0].properties.publicIPAddress.id -ine $binding.PublicIpId) {
                throw "Association changed after inventory: $($binding.ConfigId)"
            }
            Invoke-VerifiedCommand (Get-DetachCommand $binding)
            $after = Get-NetworkResource $binding.NicId
            # Compare every configuration, removing only the expected public IP association.
            foreach ($item in $before.properties.ipConfigurations) {
                if ($item.id -ieq $binding.ConfigId) { $null = $item.properties.Remove('publicIPAddress') }
            }
            $beforeShape = @($before.properties.ipConfigurations | ForEach-Object {
                [ordered]@{ id = $_.id; privateIP = $_.properties.privateIPAddress; allocation = $_.properties.privateIPAllocationMethod
                    primary = $_.properties.primary; subnet = $_.properties.subnet.id; publicIP = $_.properties.publicIPAddress.id }
            }) | ConvertTo-Json -Depth 20 -Compress
            $afterShape = @($after.properties.ipConfigurations | ForEach-Object {
                [ordered]@{ id = $_.id; privateIP = $_.properties.privateIPAddress; allocation = $_.properties.privateIPAllocationMethod
                    primary = $_.properties.primary; subnet = $_.properties.subnet.id; publicIP = $_.properties.publicIPAddress.id }
            }) | ConvertTo-Json -Depth 20 -Compress
            if ($beforeShape -cne $afterShape) { throw "IP configuration/private address preservation check failed: $($binding.NicId)" }
            Complete-PhaseOperation $Phase
        }
}

function Get-PhaseWork {
    param($State, [string] $Phase)
    if ($Phase -eq 'DetachPublicIps') {
        foreach ($group in ($State.Bindings | Group-Object NicId)) {
            @{ Id = $group.Name; Bindings = @($group.Group) }
        }
    } else {
        foreach ($command in @(Get-PhaseCommands $State $Phase)) {
            @{ Id = $command[[array]::IndexOf($command, '--ids') + 1]; Arguments = $command }
        }
    }
}

function Invoke-PhaseWork {
    param([hashtable] $Work, [string] $Phase)
    $workContext = @{ phase = $Phase; resourceId = $Work.Id; workId = [guid]::NewGuid().ToString('N') }
    if ($parallelState.Failed) {
        Write-Journal 'WorkSkipped' 'Work not started because another job failed.'
        return
    }
    try {
        Write-Journal 'WorkStarted' $Work.Id
        if ($Phase -eq 'DetachPublicIps') {
            Invoke-DetachBindings $Work.Bindings $Phase
        } else {
            Invoke-VerifiedCommand $Work.Arguments
            Complete-PhaseOperation $Phase
        }
        Write-Journal 'WorkCompleted' $Work.Id
    } catch {
        $parallelState.Failed = $true
        Write-Journal 'WorkFailed' $_.Exception.Message
        throw
    }
}

function Invoke-PhaseWorkItems {
    param([object[]] $Work, [string] $Phase)
    $total = if ($Phase -eq 'DetachPublicIps') {
        [int](($Work | ForEach-Object { $_.Bindings.Count } | Measure-Object -Sum).Sum)
    } else { $Work.Count }
    $parallelState = [hashtable]::Synchronized(@{ Failed = $false; Completed = 0; Total = $total; LastReported = -1 })
    $isProgressWorker = $false
    Write-PhaseProgress $Phase
    $limit = [math]::Min($ThrottleLimit, $Work.Count)
    if ($limit -le 1) {
        foreach ($item in $Work) { Invoke-PhaseWork $item $Phase }
        return
    }
    $initialState = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in @('Write-Journal', 'Get-SubscriptionForId', 'Get-CommandSubscription', 'Invoke-AzJson',
        'Get-NetworkResource', 'Get-DetachCommand', 'Invoke-VerifiedCommand', 'Invoke-DetachBindings', 'Invoke-PhaseWork',
        'Complete-PhaseOperation')) {
        $initialState.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, (Get-Item "Function:\$name").Definition))
    }
    $launcher = $azCommand
    while ($launcher -is [Management.Automation.AliasInfo]) { $launcher = $launcher.ResolvedCommand }
    if ($launcher -is [Management.Automation.FunctionInfo]) {
        $initialState.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($launcher.Name, $launcher.Definition))
        $workerCommand = $launcher.Name
    } elseif ($launcher.CommandType -in @('Application', 'ExternalScript')) {
        $workerCommand = $launcher.Source
    } else {
        throw "Azure CLI launcher is not supported in workers: $($launcher.CommandType)"
    }
    $context = @{
        azCommand = $workerCommand; azLauncherArguments = $azLauncherArguments
        SubscriptionIds = $SubscriptionIds; apiVersion = $apiVersion
        runDirectory = $runDirectory; journalPath = $journalPath; journalSync = $journalSync
        parallelState = $parallelState; isProgressWorker = $true
    }
    foreach ($name in $context.Keys) {
        $initialState.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new($name, $context[$name], ''))
    }
    $pool = [runspacefactory]::CreateRunspacePool(1, $limit, $initialState, $Host)
    $running = [Collections.Generic.List[object]]::new()
    $failures = [Collections.Generic.List[string]]::new()
    $warnings = [Collections.Generic.List[string]]::new()
    $receive = {
        param($Entry)
        try { $null = $Entry.Pipeline.EndInvoke($Entry.Handle) }
        catch {
            $parallelState.Failed = $true
            $failures.Add("$($Entry.Id): $($_.Exception.Message)")
        } finally {
            foreach ($warning in $Entry.Pipeline.Streams.Warning) { $warnings.Add($warning.Message) }
            $Entry.Pipeline.Dispose()
        }
    }
    try {
        $pool.Open()
        $next = 0
        while (($next -lt $Work.Count -and -not $parallelState.Failed) -or $running.Count) {
            foreach ($entry in $running.ToArray()) {
                if ($entry.Handle.IsCompleted) {
                    $null = $running.Remove($entry)
                    & $receive $entry
                }
            }
            while ($next -lt $Work.Count -and $running.Count -lt $limit) {
                [Threading.Monitor]::Enter($parallelState.SyncRoot)
                try {
                    if ($parallelState.Failed) { break }
                    $pipeline = [powershell]::Create()
                    try {
                        $pipeline.RunspacePool = $pool
                        $null = $pipeline.AddScript({
                            param($Item, $Phase)
                            $ErrorActionPreference = 'Stop'
                            $PSNativeCommandUseErrorActionPreference = $false
                            Invoke-PhaseWork $Item $Phase
                        }.ToString()).AddArgument($Work[$next]).AddArgument($Phase)
                        $handle = $pipeline.BeginInvoke()
                    } catch {
                        $pipeline.Dispose()
                        throw
                    }
                    $running.Add(@{ Pipeline = $pipeline; Handle = $handle; Id = $Work[$next].Id })
                    $next++
                } finally { [Threading.Monitor]::Exit($parallelState.SyncRoot) }
            }
            Write-PhaseProgress $Phase
            if ($running.Count) { Start-Sleep -Milliseconds 20 }
        }
    } finally {
        $parallelState.Failed = $true
        foreach ($entry in $running) { & $receive $entry }
        $pool.Dispose()
    }
    Write-PhaseProgress $Phase
    foreach ($warning in $warnings) { Write-Warning $warning }
    if ($failures.Count) { throw "Phase $Phase failed: $($failures -join [Environment]::NewLine)" }
}

function Invoke-PhaseChanges {
    param($State, [string] $Phase)
    if ($Phase -in @('DetachPublicIps', 'DeletePublicIps', 'DeletePublicIpPrefixes')) {
        Invoke-PhaseWorkItems @(Get-PhaseWork $State $Phase) $Phase
        return
    }
    if ($Phase -in @('Decommission', 'Deprovision')) {
        $resource = Get-NetworkResource $CustomIpPrefixId
        $state = $resource.properties.commissionedState
        if ($Phase -eq 'Decommission') {
            if ($state -in @('Provisioned', 'Deprovisioning', 'Deprovisioned')) { return }
            if ($state -notin @('Commissioned', 'CommissionedNoInternetAdvertise', 'Decommissioning')) {
                throw "Decommission is not allowed from state $state."
            }
            if ($state -ne 'Decommissioning') {
                Invoke-VerifiedCommand @('network', 'custom-ip', 'prefix', 'update', '--ids', $CustomIpPrefixId, '--state', 'decommission', '--no-wait')
            }
            Wait-PrefixState 'Provisioned' @('Decommissioning', 'Commissioned', 'CommissionedNoInternetAdvertise') $Phase
        } else {
            if ($state -eq 'Deprovisioned') { return }
            if ($state -notin @('Provisioned', 'Deprovisioning')) { throw "Deprovision requires Provisioned; found $state." }
            if ($state -ne 'Deprovisioning') {
                Invoke-VerifiedCommand @('network', 'custom-ip', 'prefix', 'update', '--ids', $CustomIpPrefixId, '--state', 'deprovision', '--no-wait')
            }
            Wait-PrefixState 'Deprovisioned' @('Deprovisioning', 'Provisioned') $Phase
        }
        return
    }
    if ($Phase -eq 'DeleteCustomIpPrefix' -and (Get-NetworkResource $CustomIpPrefixId).properties.commissionedState -ne 'Deprovisioned') {
        throw 'DeleteCustomIpPrefix requires Deprovisioned.'
    }
    foreach ($command in @(Get-PhaseCommands $State $Phase)) { Invoke-VerifiedCommand $command }
}

try {
    Write-Progress -Id 0 -Activity $progressActivity -Status 'Initial inventory and checks' -PercentComplete -1
    Write-Host "Local reports: $runDirectory"
    $accounts = @(
        foreach ($scanId in $SubscriptionIds) {
            $scanAccount = Invoke-AzJson @('account', 'show', '--subscription', $scanId)
            if ($scanAccount.id -ine $scanId -or $scanAccount.state -ine 'Enabled' -or $scanAccount.environmentName -ne 'AzureCloud') {
                throw "Subscription is not enabled, does not match, or uses a cloud other than AzureCloud: $scanId"
            }
            Write-Host "Subscription: $($scanAccount.name) [$scanId]; tenant: $($scanAccount.tenantId)"
            $scanAccount
        }
    )
    if (@($accounts.tenantId | Select-Object -Unique).Count -ne 1) {
        throw 'All subscriptions must belong to the same tenant.'
    }
    Write-Journal 'Started' @{ target = $CustomIpPrefixId; phases = $selected; whatIf = [bool]$WhatIfPreference; accounts = $accounts; throttleLimit = $ThrottleLimit }
    $state = Get-Inventory
    Save-Snapshot $state 'inventory'
    Reset-AccessChecks $state 'inventory'
    Assert-Inventory $state
    Write-Host "CIDR $ExpectedCidr; Public IP: $($state.PublicIps.Count); associazioni NIC: $($state.Bindings.Count); Public IP Prefix: $($state.PublicIpPrefixes.Count)"
    foreach ($summary in $state.Subscriptions) {
        Write-Host "[$($summary.Id)] Public IP: $($summary.PublicIps); associazioni NIC: $($summary.Bindings); Public IP Prefix: $($summary.PublicIpPrefixes)"
    }
    if ($selected.Count -eq 0) {
        Write-Host 'Inventory only. No Azure changes; write permissions have not been verified.'
    }
    if ($selected.Count -gt 0 -and $state.CustomPrefix) {
        foreach ($phase in $selected) { Assert-PhaseAccess $state $phase }
        $null = Get-InventorySignature $state
    }
    $projected = $state | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable -Depth 100
    for ($phaseIndex = 0; $phaseIndex -lt $selected.Count; $phaseIndex++) {
        $phase = $selected[$phaseIndex]
        Write-Progress -Id 0 -Activity $progressActivity `
            -Status "$phaseIndex/$($selected.Count) phases $progressLabel; phase $($phaseIndex + 1): $phase" `
            -PercentComplete ([int][math]::Floor(100.0 * $phaseIndex / $selected.Count))
        Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Phase inventory and checks' -PercentComplete -1
        if (-not $WhatIfPreference) {
            $state = Get-Inventory
            Save-Snapshot $state "before-$phase"
            Assert-Inventory $state
            Reset-AccessChecks $state "before-$phase"
        }
        if (-not $state.CustomPrefix) {
            Write-Host "$phase : resource already absent and scope is empty."
            Write-Journal 'AlreadyAbsent' $phase
            continue
        }
        Assert-PhaseAccess $state $phase
        $effective = if ($WhatIfPreference) { $projected } else { $state }
        Assert-PhaseDependencies $effective $phase
        if ($phase -eq 'Deprovision' -and $effective.CustomPrefix.properties.commissionedState -notin @('Provisioned', 'Deprovisioning', 'Deprovisioned')) {
            throw 'Deprovision requires the Decommission phase to be completed.'
        }
        if ($phase -eq 'DeleteCustomIpPrefix' -and $effective.CustomPrefix.properties.commissionedState -ne 'Deprovisioned') {
            throw 'DeleteCustomIpPrefix requires the Deprovision phase to be completed.'
        }
        $commands = @(Get-PhaseCommands $effective $phase)
        [IO.File]::WriteAllText((Join-Path $runDirectory "plan-$phase.json"), (ConvertTo-Json -InputObject $commands -Depth 20))
        Write-Host "`nPHASE $phase - $($commands.Count) commands planned"
        if ($phase -in @('DetachPublicIps', 'DeletePublicIps', 'DeletePublicIpPrefixes')) {
            $workCount = @(Get-PhaseWork $effective $phase).Count
            Write-Host "Independent jobs: $workCount; maximum concurrency: $ThrottleLimit. Bindings on the same NIC remain sequential."
        }
        if ($phase -in @('Decommission', 'Deprovision')) {
            Write-Host "Current state: $($effective.CustomPrefix.properties.commissionedState). In-progress transitions are awaited; completed transitions are not resubmitted."
        }
        foreach ($command in $commands) {
            $suffix = if ('--subscription' -in $command) { '' } else { " --subscription $(Get-CommandSubscription $command)" }
            Write-Host "az $($command -join ' ')$suffix"
        }
        if ($WhatIfPreference) {
            Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Simulation: local plan only; no Azure changes' -PercentComplete -1
            $null = $PSCmdlet.ShouldProcess($CustomIpPrefixId, $phase)
            Write-Journal 'Simulated' $phase
            switch ($phase) {
                'DetachPublicIps' {
                    $projected.Bindings = @()
                    foreach ($ip in $projected.PublicIps) { $null = $ip.properties.Remove('ipConfiguration') }
                }
                'DeletePublicIps' { $projected.PublicIps = @() }
                'DeletePublicIpPrefixes' { $projected.PublicIpPrefixes = @() }
                'Decommission' {
                    if ($projected.CustomPrefix.properties.commissionedState -notin @('Deprovisioning', 'Deprovisioned')) {
                        $projected.CustomPrefix.properties.commissionedState = 'Provisioned'
                    }
                }
                'Deprovision' { $projected.CustomPrefix.properties.commissionedState = 'Deprovisioned' }
                'DeleteCustomIpPrefix' { $projected.CustomPrefix = $null }
            }
            continue
        }
        Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Waiting for approval' -PercentComplete -1
        $answer = Read-Host "PRODUCTION IMPACT / IRREVERSIBLE. Confirm the change window, private firewall management, and BGP/ROA coordination. Type '$phase $ExpectedCidr' exactly to approve"
        if ($answer -cne "$phase $ExpectedCidr") { throw "Phase $phase was not approved. Execution stopped." }
        if (-not $PSCmdlet.ShouldProcess($CustomIpPrefixId, $phase)) { throw "Phase $phase was cancelled. No later phase was executed." }
        Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Post-approval checks' -PercentComplete -1
        # Recheck after approval so no command uses inventory changed during the prompt.
        $fresh = Get-Inventory
        if ((Get-InventorySignature $fresh) -cne (Get-InventorySignature $state)) {
            throw 'Inventory changed during approval. Rerun the phase to review the updated plan.'
        }
        Assert-Inventory $fresh
        Assert-PhaseDependencies $fresh $phase
        Reset-AccessChecks $fresh "approved-$phase"
        Assert-PhaseAccess $fresh $phase
        Write-Journal 'Approved' $phase
        Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Running operations' -PercentComplete -1
        Invoke-PhaseChanges $fresh $phase
        Write-Progress -Id 1 -ParentId 0 -Activity $phase -Status 'Final phase verification' -PercentComplete -1
        $after = Get-Inventory
        Save-Snapshot $after "after-$phase"
        Assert-Inventory $after
        switch ($phase) {
            'DetachPublicIps' { if ($after.Bindings.Count) { throw 'NIC associations remain after detach.' } }
            'DeletePublicIps' { if ($after.PublicIps.Count) { throw 'Public IP resources remain after deletion.' } }
            'DeletePublicIpPrefixes' { if ($after.PublicIpPrefixes.Count) { throw 'Public IP Prefix resources remain after deletion.' } }
            'DeleteCustomIpPrefix' { if ($after.CustomPrefix) { throw 'Custom IP Prefix still exists after deletion.' } }
        }
        Write-Journal 'Verified' $phase
    }
    Write-Journal 'Finished' @{ whatIf = [bool]$WhatIfPreference }
    $progressStatus = if ($selected.Count) { "$($selected.Count)/$($selected.Count) phases $progressLabel" } else { 'Inventory complete' }
    Write-Progress -Id 0 -Activity $progressActivity -Status $progressStatus -PercentComplete 100
    if ($WhatIfPreference) { Write-Host 'Simulation complete. Earlier phase states were projected, not verified in Azure.' }
    Write-Host "Reports: $runDirectory"
} catch {
    Write-Journal 'Failed' $_.Exception.Message
    throw
} finally {
    Write-Progress -Id 1 -ParentId 0 -Activity 'Current phase' -Completed
    Write-Progress -Id 0 -Activity $progressActivity -Completed
}
