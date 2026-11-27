---
title: Parameter reference
description: Reference for every parameter of Migrate-VmCrossRegion.ps1, which mode requires it, defaults, and worked examples
ms.date: 2026-11-09
ms.topic: reference
keywords:
  - parameters
  - powershell
  - azure cli
estimated_reading_time: 7
---

## Modes

A run is a sync unless you pass one of the mode switches. The switches are mutually exclusive.

| Mode    | Switch              | Purpose                                                  |
|---------|---------------------|----------------------------------------------------------|
| Sync    | none                | Create incremental snapshots and copy them to the target |
| Cutover | `-Cutover`          | Final sync, then build the target disks, NICs and VM     |
| Cleanup | `-CleanupSnapshots` | Delete the temporary snapshots of this migration         |

`-WhatIf` works with every mode. Read-only checks still run against Azure and each mutating command is printed instead of executed.

`-NoShutdown` is a modifier of `-Cutover`, not a separate mode. It skips the deallocation and takes the final snapshots from the running source VM. The script rejects `-NoShutdown` without `-Cutover`. If the source VM is already stopped or deallocated, the script does not stop it and takes the snapshots as they are.

`-WaitForOsShutdown` is the other modifier of `-Cutover`. It never deallocates the source: you shut the guest OS down and the script waits for the state `VM stopped`. It cannot be combined with `-NoShutdown`, and it is rejected without `-Cutover`.

## Source parameters

| Parameter               | Required | Description                                                                               |
|-------------------------|----------|-------------------------------------------------------------------------------------------|
| `-SourceResourceGroup`  | Always   | Resource group of the source VM                                                           |
| `-SourceVmName`         | Always   | Name of the source VM                                                                     |
| `-SourceSubscriptionId` | No       | Subscription of the source VM. Defaults to the current `az` subscription                  |
| `-SnapshotResourceGroup`| No       | Resource group for the temporary source snapshots. Defaults to `-SourceResourceGroup`     |

Keep `-SnapshotResourceGroup` the same between runs so the snapshots stay one incremental chain.

## Target parameters

| Parameter                    | Required            | Description                                                              |
|------------------------------|---------------------|--------------------------------------------------------------------------|
| `-TargetResourceGroup`       | Always              | Existing resource group that receives snapshots, disks, NICs and VM      |
| `-TargetLocation`            | Always              | Target region name, for example `germanywestcentral`                     |
| `-TargetVmName`              | Always              | Name of the target VM. Also identifies the migration in snapshot tags    |
| `-TargetSubscriptionId`      | No                  | Subscription for the target. Defaults to the source subscription         |
| `-TargetZone`                | No                  | Availability zone `1`, `2` or `3`. Omit for a non-zonal VM               |
| `-TargetVmSize`              | No                  | VM size in the target. Defaults to the source size                       |
| `-TargetOsDiskName`          | Sync and cutover    | Name of the target OS disk                                               |
| `-TargetDataDiskNames`       | Sync and cutover    | Target data disk names ordered by LUN, lowest first                      |
| `-TargetDiskEncryptionSetId` | If source uses one  | Resource ID of a disk encryption set in the target region                |

The number of names in `-TargetDataDiskNames` must equal the number of source data disks. Disk names also form the snapshot names, so keep them identical between runs.

`-TargetZone` is required when a source disk is Ultra Disk or Premium SSD v2.

## Network parameters

Network parameters are lists with one entry per source NIC. Order them primary NIC first, in the order the preflight report prints the NICs. Use `''` to skip an entry in an optional list.

| Parameter            | Required               | Description                                                       |
|----------------------|------------------------|-------------------------------------------------------------------|
| `-TargetNicNames`    | Cutover                | Names of the NICs to create                                       |
| `-TargetSubnetIds`   | Cutover                | Full resource IDs of the target subnets, one per NIC              |
| `-TargetNsgIds`      | No                     | Resource IDs of existing NSGs in the target region, one per NIC   |
| `-TargetPublicIpIds` | No                     | Resource IDs of existing public IPs in the target region          |
| `-TargetPrivateIps`  | No                     | Static private IPs. An empty entry means dynamic allocation       |

A sync run does not need the NIC parameters. If you pass them anyway, their count must match the source NIC count.

A multi-NIC example:

```powershell
TargetNicNames     = @('nic-app-gwc-001', 'nic-app-gwc-002')
TargetSubnetIds    = @($subnetA, $subnetB)
TargetNsgIds       = @($nsgA, '')
TargetPublicIpIds  = @($pip, '')
TargetPrivateIps   = @('', '10.20.2.10')
```

## Cutover source handling

These parameters work only with `-Cutover`. Without any of them the script deallocates the source VM.

| Parameter                       | Default | Description                                                                                                        |
|---------------------------------|---------|--------------------------------------------------------------------------------------------------------------------|
| `-WaitForOsShutdown`            | off     | Never deallocate. Wait for the guest OS to be shut down from inside, until the state is `VM stopped`               |
| `-SourceShutdownTimeoutSeconds` | 120     | Wait limit for `-WaitForOsShutdown` (10 to 86400). On timeout the script stops and creates nothing                 |
| `-NoShutdown`                   | off     | Snapshot the running source VM. Crash-consistent target, two live copies. Not combinable with `-WaitForOsShutdown` |

`-SourceShutdownTimeoutSeconds` is rejected unless `-WaitForOsShutdown` is set.

## Behavior switches and tuning

| Parameter             | Default | Description                                                                                     |
|-----------------------|---------|-------------------------------------------------------------------------------------------------|
| `-Force`              | off     | Skip confirmation prompts. In cleanup, also allow deletion when the target VM is missing        |
| `-SkipSkuCheck`       | off     | Skip the VM size, zone and quota check, which takes about two minutes                           |
| `-CopyTimeoutMinutes` | 720     | Maximum wait for the snapshot copy (1 to 4320). The copy continues in Azure on timeout          |
| `-PollSeconds`        | 30      | Seconds between progress checks (5 to 600)                                                      |
| `-LogPath`            | auto    | Log file path. Default is `logs\Migrate-<target VM>-<mode>-<timestamp>.log` beside the script   |
| `-WhatIf`             | off     | Dry run                                                                                         |
| `-Confirm`            | n/a     | Accepted by PowerShell but has no effect. The script uses its own prompts, which `-Force` skips |

## Examples

Cross-subscription sync with a different VM size and a zone:

```powershell
$common = @{
    SourceSubscriptionId = '00000000-0000-0000-0000-000000000001'
    SourceResourceGroup  = 'rg-app-prod-westeurope-001'
    SourceVmName         = 'vm-app-prod-weu-001'
    TargetSubscriptionId = '00000000-0000-0000-0000-000000000002'
    TargetResourceGroup  = 'rg-app-prod-germanywestcentral-001'
    TargetLocation       = 'germanywestcentral'
    TargetVmName         = 'vm-app-prod-gwc-001'
    TargetVmSize         = 'Standard_D4s_v5'
    TargetZone           = '2'
    TargetOsDiskName     = 'vm-app-prod-gwc-001_OsDisk'
    TargetDataDiskNames  = @('disk-app-prod-gwc-001-data0', 'disk-app-prod-gwc-001-data1')
    TargetNicNames       = @('nic-app-prod-gwc-001')
    TargetSubnetIds      = @('/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-net-gwc/providers/Microsoft.Network/virtualNetworks/vnet-gwc/subnets/snet-app')
    TargetNsgIds         = @('/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-app-prod-germanywestcentral-001/providers/Microsoft.Network/networkSecurityGroups/nsg-app-gwc')
}
.\Migrate-VmCrossRegion.ps1 @common
```

Cross-subscription migration has not been tested. Both subscriptions must be reachable with the same `az` login.

Cutover that keeps the source VM allocated, with a 5 minute shutdown window:

```powershell
.\Migrate-VmCrossRegion.ps1 @common -Cutover -WaitForOsShutdown -SourceShutdownTimeoutSeconds 300
```

Minimal sync, with no network parameters:

```powershell
$sync = @{
    SourceResourceGroup = 'rg-app-prod-westeurope-001'
    SourceVmName        = 'vm-app-prod-weu-001'
    TargetResourceGroup = 'rg-app-prod-germanywestcentral-001'
    TargetLocation      = 'germanywestcentral'
    TargetVmName        = 'vm-app-prod-gwc-001'
    TargetOsDiskName    = 'vm-app-prod-gwc-001_OsDisk'
    TargetDataDiskNames = @('disk-app-prod-gwc-001')
}
.\Migrate-VmCrossRegion.ps1 @sync
```

Abandon a migration and delete its snapshots when the target VM does not exist:

```powershell
.\Migrate-VmCrossRegion.ps1 @sync -CleanupSnapshots -Force
```

## Exit codes and logs

The script exits with code 0 on success and 1 on any failure, including a failed preflight. The error text appears in the console and in the log file. In cleanup mode the preflight is skipped, and only the source and target names are used to find the snapshots.
