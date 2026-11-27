#Requires -Version 5.1
<#
.SYNOPSIS
    Example: cut over without deallocating the source VM (-WaitForOsShutdown).

.DESCRIPTION
    Use this when the source VM must stay allocated, because deallocating releases its dynamic IPs and host
    capacity in the source region. The script never deallocates the source. During the Cutover action it asks
    you to shut the guest OS down from inside (for example 'shutdown /s /t 0' on Windows), waits until Azure
    reports 'VM stopped', and then takes the final snapshots.

    Do not stop the VM with 'az vm stop', 'az vm deallocate' or the portal Stop button: those deallocate it.

    Run a Sync first, ideally shortly before the maintenance window, so that the final copy is small.
    The source VM stays stopped but allocated afterwards and keeps billing for compute until you deallocate it.

    Edit the placeholder values, then run one action at a time. The default action is DryRun.

.PARAMETER Action
    DryRun, Sync, Cutover or Cleanup. See 01-single-vm-sync-and-cutover.ps1 for what each one does.

.PARAMETER ShutdownTimeoutSeconds
    How long the Cutover action waits for the guest OS to stop (10 to 86400). Default 300 here.
    On timeout the script stops before it creates anything.

.EXAMPLE
    .\03-cutover-keep-source-allocated.ps1 -Action DryRun
    .\03-cutover-keep-source-allocated.ps1 -Action Cutover -ShutdownTimeoutSeconds 600
#>
[CmdletBinding()]
param(
    [ValidateSet('DryRun', 'Sync', 'Cutover', 'Cleanup')]
    [string]$Action = 'DryRun',

    [ValidateRange(10, 86400)]
    [int]$ShutdownTimeoutSeconds = 300
)

$script = Join-Path $PSScriptRoot '..\Migrate-VmCrossRegion.ps1'

$common = @{
    SourceResourceGroup = 'rg-app-source-001'
    SourceVmName        = 'vm-app-source-003'
    TargetResourceGroup = 'rg-app-target-001'
    TargetLocation      = 'germanywestcentral'
    TargetVmName        = 'vm-app-target-003'
    TargetOsDiskName    = 'vm-app-target-003_OsDisk'
    TargetDataDiskNames = @('disk-app-target-003-data0')
    TargetNicNames      = @('nic-app-target-003')
    TargetSubnetIds     = @('/subscriptions/<subscription-id>/resourceGroups/<network-rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>')
}

switch ($Action) {
    'DryRun'  { & $script @common -Cutover -WaitForOsShutdown -SourceShutdownTimeoutSeconds $ShutdownTimeoutSeconds -WhatIf }
    'Sync'    { & $script @common }
    'Cutover' { & $script @common -Cutover -WaitForOsShutdown -SourceShutdownTimeoutSeconds $ShutdownTimeoutSeconds }
    'Cleanup' { & $script @common -CleanupSnapshots }
}
