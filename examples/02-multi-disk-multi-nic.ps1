#Requires -Version 5.1
<#
.SYNOPSIS
    Example: migrate a VM with several data disks and two NICs.

.DESCRIPTION
    Shows how the list parameters line up with the source layout:
      * -TargetDataDiskNames has one name per source data disk, ordered by LUN (lowest first).
      * The NIC lists have one entry per source NIC, primary NIC first. The preflight output prints the
        source NICs in that order, so run the DryRun action once and compare.
      * In the optional lists, '' skips an entry (here: the second NIC gets no NSG and no public IP, and
        the first NIC keeps a dynamic private IP).

    Edit the placeholder values, then run one action at a time. The default action is DryRun.

.PARAMETER Action
    DryRun, Sync, Cutover or Cleanup. See 01-single-vm-sync-and-cutover.ps1 for what each one does.

.EXAMPLE
    .\02-multi-disk-multi-nic.ps1 -Action DryRun
#>
[CmdletBinding()]
param(
    [ValidateSet('DryRun', 'Sync', 'Cutover', 'Cleanup')]
    [string]$Action = 'DryRun'
)

$script = Join-Path $PSScriptRoot '..\Migrate-VmCrossRegion.ps1'

$subnetBase = '/subscriptions/<subscription-id>/resourceGroups/<network-rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets'

$common = @{
    SourceResourceGroup = 'rg-app-source-001'
    SourceVmName        = 'vm-app-source-002'
    TargetResourceGroup = 'rg-app-target-001'
    TargetLocation      = 'germanywestcentral'
    TargetVmName        = 'vm-app-target-002'
    TargetZone          = '2'
    TargetOsDiskName    = 'vm-app-target-002_OsDisk'
    TargetDataDiskNames = @('disk-app-target-002-data0', 'disk-app-target-002-data1', 'disk-app-target-002-data2')

    TargetNicNames      = @('nic-app-target-002-primary', 'nic-app-target-002-backend')
    TargetSubnetIds     = @("$subnetBase/<frontend-subnet>", "$subnetBase/<backend-subnet>")
    TargetNsgIds        = @('/subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.Network/networkSecurityGroups/<nsg>', '')
    TargetPublicIpIds   = @('', '')
    TargetPrivateIps    = @('', '10.20.2.10')
}

switch ($Action) {
    'DryRun'  { & $script @common -Cutover -WhatIf }
    'Sync'    { & $script @common }
    'Cutover' { & $script @common -Cutover }
    'Cleanup' { & $script @common -CleanupSnapshots }
}
