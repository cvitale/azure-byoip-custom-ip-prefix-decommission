# Azure BYOIP Custom IP Prefix decommissioning

A PowerShell script for inventorying and safely decommissioning a unified IPv4
Custom IP Prefix in Azure. The workflow checks dependencies, permissions, locks,
and resource changes before each approved phase. It does not modify VNet
subnets, NICs, IP configurations, or private IP addresses.

## Requirements

- PowerShell 7.2 or later
- Azure CLI
- Access to the target subscription and every subscription containing related
  network resources; all subscriptions must be enabled and in the same tenant

## Configure and preview

Sign in to the correct tenant, then provide the target resource ID, expected
CIDR and Azure region, and all subscriptions to scan. Use your own values
locally; do not commit real environment identifiers.

> **Authentication tip:** For Custom IP Prefix decommissioning, consider using
> a service principal or a user account with no group memberships. This may
> help avoid a known issue with this operation.

```powershell
az login --tenant '<tenant-id>'

$target = @{
    CustomIpPrefixId = '/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.Network/customIpPrefixes/<prefix-name>'
    ExpectedCidr = '<ipv4-cidr>'
    ExpectedLocation = '<azure-region>'
    SubscriptionIds = @('<subscription-id>', '<dependency-subscription-id>')
}

# Read-only inventory
.\Invoke-PublicPrefixDecommission.ps1 @target -Inventory

# Simulate all phases; no Azure writes are made
.\Invoke-PublicPrefixDecommission.ps1 @target -Full -WhatIf
```

Replace every placeholder before running the commands. The target subscription
is included automatically; `SubscriptionIds` must also include every
subscription that may contain dependent resources.

## Execute

After reviewing the inventory and simulated plan, run one phase at a time or
select all phases with `-Full`:

```powershell
.\Invoke-PublicPrefixDecommission.ps1 @target -DetachPublicIps
.\Invoke-PublicPrefixDecommission.ps1 @target -DeletePublicIps
.\Invoke-PublicPrefixDecommission.ps1 @target -DeletePublicIpPrefixes
.\Invoke-PublicPrefixDecommission.ps1 @target -Decommission
.\Invoke-PublicPrefixDecommission.ps1 @target -Deprovision
.\Invoke-PublicPrefixDecommission.ps1 @target -DeleteCustomIpPrefix
```

Every mutating phase requires a separate interactive confirmation. These
operations can disrupt production connectivity and may be irreversible. Confirm
the change window, private/out-of-band management access, BGP/ROA coordination,
and recovery plan before execution. The script supports only unified
`prefixType=Singular` prefixes; it stops on unsupported models or dependencies.

Reports are written to `decommission-reports` by default. They may contain
resource topology and addressing details; keep them private. This directory is
excluded from Git.

## Run offline tests

```powershell
pwsh -NoProfile -File .\Test-PublicPrefixDecommission.ps1
```

The offline test suite uses a local Azure CLI mock and does not connect to Azure.
