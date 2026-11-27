#Requires -Version 5.1
<#
.SYNOPSIS
    Example: migrate a VM with one OS disk and one data disk into an availability zone.

.DESCRIPTION
    Edit the placeholder values in $common, then run one action at a time. The default action is DryRun,
    which only reads from Azure and prints the commands a real run would execute.

    Sign in first:  az login ; az account set --subscription <subscription-id-or-name>

.PARAMETER Action
    DryRun   Preflight plus every command that a cutover would run, nothing is changed
    Sync     Incremental snapshot copy while the source VM keeps running (repeat as often as needed)
    Cutover  Deallocates the source VM, copies the final delta and builds the target VM
    Cleanup  Deletes the temporary snapshots of this migration

.EXAMPLE
    .\01-single-vm-sync-and-cutover.ps1 -Action DryRun
    .\01-single-vm-sync-and-cutover.ps1 -Action Sync
    .\01-single-vm-sync-and-cutover.ps1 -Action Cutover
    .\01-single-vm-sync-and-cutover.ps1 -Action Cleanup
#>
[CmdletBinding()]
param(
    [ValidateSet('DryRun', 'Sync', 'Cutover', 'Cleanup')]
    [string]$Action = 'DryRun'
)

$script = Join-Path $PSScriptRoot '..\Migrate-VmCrossRegion.ps1'

$common = @{
    SourceResourceGroup = 'rg-app-source-001'
    SourceVmName        = 'vm-app-source-001'
    TargetResourceGroup = 'rg-app-target-001'
    TargetLocation      = 'germanywestcentral'
    TargetVmName        = 'vm-app-target-001'
    TargetZone          = '1'
    TargetOsDiskName    = 'vm-app-target-001_OsDisk'
    TargetDataDiskNames = @('disk-app-target-001-data0')
    TargetNicNames      = @('nic-app-target-001')
    TargetSubnetIds     = @('/subscriptions/<subscription-id>/resourceGroups/<network-rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>')
}

switch ($Action) {
    'DryRun'  { & $script @common -Cutover -WhatIf }
    'Sync'    { & $script @common }
    'Cutover' { & $script @common -Cutover }
    'Cleanup' { & $script @common -CleanupSnapshots }
}
