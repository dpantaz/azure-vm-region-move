---
title: Azure VM cross-region migration
description: PowerShell script that migrates an Azure VM to another region by copying its managed disks as incremental snapshots with the Azure CLI
keywords:
  - azure
  - virtual machines
  - region migration
  - incremental snapshots
  - azure cli
---

## Overview

`Migrate-VmCrossRegion.ps1` moves an Azure virtual machine to a different region. It copies every managed disk of the VM as incremental snapshots, then builds a new VM from the copies in the target region. The VM, its disks and its NICs are discovered at run time, so one script handles different VMs, disk layouts and region pairs. Every environment-specific value is a parameter.

The script drives the Azure CLI (`az`) only. It needs no PowerShell modules and no agent inside the VM. The source VM keeps running during the copy, and downtime starts only when you choose to cut over.

> [!WARNING]
> The script creates, and in cleanup mode deletes, Azure resources, and at cutover it can stop the source VM. Read [Impact on Azure resources](#impact-on-azure-resources), rehearse in a non-production subscription, and start with `-WhatIf`.

## Features

* Three modes: sync (default), `-Cutover` and `-CleanupSnapshots`
* Incremental sync: the first run copies the written blocks, later runs copy only the changes
* Multiple data disks and NICs are supported by design. Disk SKU, size, zone, caching, tags and Trusted Launch settings are carried over. Only a single data disk and a single NIC were tested
* Preflight checks before anything is created, including a dry run with `-WhatIf`
* Three ways to take the final copy: deallocate the source, wait for you to shut the guest OS down (`-WaitForOsShutdown`), or snapshot the running VM (`-NoShutdown`)
* Safe to rerun after an interruption: resources the script created earlier are recognized by tags
* Timestamped log file for every run

## How it works

| Mode    | Switch              | Source VM during the run                                      | What happens                                                          |
|---------|---------------------|---------------------------------------------------------------|-----------------------------------------------------------------------|
| Sync    | none (default)      | Keeps running                                                 | Takes incremental snapshots and copies them to the target region      |
| Cutover | `-Cutover`          | Deallocated, or stopped from the OS with `-WaitForOsShutdown` | Takes a final snapshot, builds the target disks, NICs and VM          |
| Cleanup | `-CleanupSnapshots` | Not touched                                                   | Deletes the temporary snapshots this script created for the migration |

A VM cannot be created straight from a snapshot, so the script creates managed disks from the copied snapshots, creates the NICs, and creates the VM with the disks attached. The design is described in [How it works](docs/how-it-works.md).

## Prerequisites

| Requirement        | Detail                                                                                                              |
|--------------------|---------------------------------------------------------------------------------------------------------------------|
| PowerShell         | 7 or later recommended. The script declares 5.1 as the minimum (`#Requires -Version 5.1`), but only 7.6 was tested  |
| Azure CLI          | `az` in the `PATH`. Tested with 2.92                                                                                |
| PowerShell modules | None                                                                                                                |
| Operating system   | Tested on Windows only                                                                                              |
| Azure              | A signed-in `az` session with the permissions below                                                                 |
| Target resources   | An existing resource group and subnet in the target region (NSG, public IP and disk encryption set if you use them) |

The script does not create resource groups, VNets, subnets, NSGs or public IPs.

## Azure permissions

The script has no permission model of its own. It runs with the identity of the current `az` session. These are the operations it performs, derived from its code.

| Scope                          | Operations                                                                                                                          |
|--------------------------------|-------------------------------------------------------------------------------------------------------------------------------------|
| Source resource group          | Read the VM, its instance view, extensions, disks and NICs                                                                          |
| Source snapshot resource group | Create snapshots, and delete them in cleanup mode                                                                                   |
| Source VM                      | Deallocate, only in a plain `-Cutover`                                                                                              |
| Target resource group          | Create snapshots, disks, NICs and the VM, and update the VM (OS disk caching, write accelerator, disk attach)                       |
| Target subnet                  | Join a NIC to the subnet (`Microsoft.Network/virtualNetworks/subnets/join/action`), plus read access to the VNet for the preflight  |
| Target NSG and public IP       | Read them and join a NIC to them, if you pass them                                                                                  |
| Target subscription            | Read VM SKUs and vCPU usage (skipped with `-SkipSkuCheck`) and the `EncryptionAtHost` feature state                                 |

The Azure built-in roles that should cover this are Reader, Virtual Machine Contributor and Disk Snapshot Contributor on the resource groups, and a role that includes the join actions on the network resources. This mapping comes from reading the operations. It was not verified with a least-privilege account, so validate it with `-WhatIf` before the real run.

## Installation

There is nothing to install. Clone or download the repository and run the script from its folder:

```powershell
git clone https://github.com/<your-account>/<repository>.git
Set-Location <repository>
```

If Windows blocks the downloaded script, review the code first and then unblock it:

```powershell
Unblock-File .\Migrate-VmCrossRegion.ps1
```

## Authentication

The script never signs in and never handles credentials. Sign in with the Azure CLI first and select the subscription:

```powershell
az login
az account set --subscription <subscription-id-or-name>
```

By default the script uses the current subscription for both source and target. Use `-SourceSubscriptionId` and `-TargetSubscriptionId` to name them explicitly. Testing used a single subscription and an interactive user sign-in.

## Usage

Define the parameters once and reuse them for every mode.

```powershell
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

.\Migrate-VmCrossRegion.ps1 @common -Cutover -WhatIf   # dry run, changes nothing
.\Migrate-VmCrossRegion.ps1 @common                    # sync, repeat as often as needed
.\Migrate-VmCrossRegion.ps1 @common -Cutover           # final copy, then builds the target VM
.\Migrate-VmCrossRegion.ps1 @common -CleanupSnapshots  # after you validated the target VM
```

Ready-to-edit versions are in [examples](examples/README.md). The full procedure, including validation and rollback, is in the [runbook](docs/runbook.md).

> [!IMPORTANT]
> Run at least one real sync before the cutover. A dry run shows that the checks pass, not that the real commands succeed, and a cutover without a prior sync copies all the data while the VM is down.

### Choosing how the source is handled at cutover

| Option               | What the script does to the source VM                                                           | Consistency of the target                  |
|----------------------|-------------------------------------------------------------------------------------------------|--------------------------------------------|
| none                 | Deallocates it                                                                                  | Clean shutdown, all writes included        |
| `-WaitForOsShutdown` | Nothing. You shut the guest OS down and the script waits for `VM stopped`. It never deallocates | Clean shutdown, all writes included        |
| `-NoShutdown`        | Nothing. Snapshots the running VM                                                               | Crash-consistent, later writes are missing |

Deallocating a VM releases its dynamic IPs and host capacity in the source region. Use `-WaitForOsShutdown` when the source must stay allocated. `-NoShutdown` leaves two copies of the same machine running, so only one of them may serve users.

## Parameter reference

The full reference, with defaults and examples, is in [docs/parameters.md](docs/parameters.md).

| Parameter                       | Used in                   | Description                                                                                      |
|---------------------------------|---------------------------|--------------------------------------------------------------------------------------------------|
| `-SourceResourceGroup`          | All modes                 | Resource group of the source VM (required)                                                       |
| `-SourceVmName`                 | All modes                 | Name of the source VM (required)                                                                 |
| `-SourceSubscriptionId`         | All modes                 | Source subscription. Defaults to the current `az` subscription                                   |
| `-TargetResourceGroup`          | All modes                 | Existing resource group for the snapshots, disks, NICs and VM (required)                         |
| `-TargetLocation`               | All modes                 | Target region name, for example `germanywestcentral` (required)                                  |
| `-TargetVmName`                 | All modes                 | Target VM name. It also identifies the migration in snapshot tags (required)                     |
| `-TargetSubscriptionId`         | All modes                 | Target subscription. Defaults to the source subscription                                         |
| `-TargetOsDiskName`             | Sync and cutover          | Name of the target OS disk                                                                       |
| `-TargetDataDiskNames`          | Sync and cutover          | Target data disk names ordered by LUN. The count must match the source                           |
| `-TargetNicNames`               | Cutover                   | One name per source NIC, primary NIC first                                                       |
| `-TargetSubnetIds`              | Cutover                   | One full subnet resource ID per NIC                                                              |
| `-TargetNsgIds`                 | Cutover, optional         | One NSG ID per NIC. Use `''` to skip an entry                                                    |
| `-TargetPublicIpIds`            | Cutover, optional         | One public IP ID per NIC. Use `''` to skip an entry                                              |
| `-TargetPrivateIps`             | Cutover, optional         | One static private IP per NIC. Use `''` for dynamic allocation                                   |
| `-TargetZone`                   | Cutover, optional         | Availability zone `1`, `2` or `3`. Omit for a non-zonal VM                                       |
| `-TargetVmSize`                 | Cutover, optional         | VM size in the target. Defaults to the source size                                               |
| `-TargetDiskEncryptionSetId`    | Cutover, optional         | Disk encryption set in the target region, required if a source disk uses one                     |
| `-SnapshotResourceGroup`        | All modes                 | Resource group for the source snapshots. Defaults to the source resource group                   |
| `-Cutover`                      | Mode                      | Final copy, then builds the target VM                                                            |
| `-NoShutdown`                   | With `-Cutover`           | Snapshot the running source VM                                                                   |
| `-WaitForOsShutdown`            | With `-Cutover`           | Wait for you to stop the guest OS, never deallocate                                              |
| `-SourceShutdownTimeoutSeconds` | With `-WaitForOsShutdown` | Seconds to wait for `VM stopped`. Default 120, range 10 to 86400                                 |
| `-CleanupSnapshots`             | Mode                      | Delete the temporary snapshots of this migration                                                 |
| `-Force`                        | All modes                 | Skip confirmation prompts. In cleanup mode it also allows deletion when the target VM is missing |
| `-SkipSkuCheck`                 | All modes                 | Skip the VM size, zone and quota check, which takes about two minutes                            |
| `-CopyTimeoutMinutes`           | All modes                 | Wait limit for the snapshot copy. Default 720, range 1 to 4320                                   |
| `-PollSeconds`                  | All modes                 | Seconds between progress checks. Default 30, range 5 to 600                                      |
| `-LogPath`                      | All modes                 | Log file path. Default is `logs\Migrate-<target VM>-<mode>-<timestamp>.log` next to the script   |
| `-WhatIf`                       | All modes                 | Dry run                                                                                          |

## Impact on Azure resources

The script changes Azure resources. In `-WhatIf` mode it makes read-only calls to Azure and writes only a local log file.

| Mode    | Created                                                                            | Changed or deleted                                                            |
|---------|------------------------------------------------------------------------------------|-------------------------------------------------------------------------------|
| Sync    | Incremental snapshots in the source and target regions, tagged `mig-*`             | Nothing                                                                       |
| Cutover | Another set of snapshots, then managed disks, NICs and the VM in the target region | Source VM is deallocated, unless `-NoShutdown` or `-WaitForOsShutdown` is set |
| Cleanup | Nothing                                                                            | Deletes only snapshots tagged for this source and target VM                   |

The script never deletes the source VM, its disks or its NICs. Snapshots and the running target VM cost money until you remove them.

### Dry run and confirmations

* `-WhatIf` is implemented by the script. All read-only checks run against Azure, and each command that would change something is printed with a `[WHATIF]` prefix.
* The script asks "Proceed with cutover?" at the start of every cutover. It asks again before it deallocates the source VM, and before it starts waiting for an OS shutdown. In cleanup mode it asks before it deletes the snapshots. `-Force` answers yes to all of them.
* `-Confirm` is accepted by PowerShell but has no effect. The script uses its own prompts.
* In cleanup mode the script refuses to delete anything while a snapshot copy is still running, and when the target VM does not exist unless you add `-Force`.

## Sample output

Abbreviated output of a sync, with the names replaced by placeholders. The preflight lines appear in sync and cutover modes.

```text
2026-01-01 10:00:00 [INFO] Migrate-VmCrossRegion started: rg-app-source-001/vm-app-source-001 -> rg-app-target-001/vm-app-target-001 (germanywestcentral), mode=Sync
2026-01-01 10:00:12 [STEP] --- Source layout ---
2026-01-01 10:00:12 [INFO] VM: vm-app-source-001  size=Standard_D2s_v3  os=Windows  power=VM running  zone=none
2026-01-01 10:00:12 [INFO] OS disk : vm-app-source-001_OsDisk (127 GB, Premium_LRS) -> vm-app-target-001_OsDisk
2026-01-01 10:00:12 [INFO] LUN 0   : disk-app-source-001 (32 GB, Premium_LRS, cache=None) -> disk-app-target-001-data0
2026-01-01 10:00:12 [INFO] NIC 0   : nic-app-source-001 primary=True ip=10.0.1.4 -> nic-app-target-001
2026-01-01 10:00:12 [WARN] Extensions NOT migrated: <extension names>
2026-01-01 10:00:12 [WARN] Backup, auto-shutdown, maintenance configuration assignments and ASR replication are NOT migrated.
2026-01-01 10:00:12 [OK] Preflight passed.
2026-01-01 10:00:12 [STEP] Creating incremental snapshots in the source region (stamp 20260101080000) ...
2026-01-01 10:00:30 [INFO] Source snapshots were taken between 08:00:12 to 08:00:30 UTC. That is the data cut-off.
2026-01-01 10:00:30 [STEP] Starting cross-region copy to germanywestcentral ...
2026-01-01 10:00:50 [INFO] Copy vm-app-target-001_OsDisk: 0%
2026-01-01 10:06:30 [INFO] Copy vm-app-target-001_OsDisk: 100%
2026-01-01 10:06:30 [OK] All snapshot copies completed.
2026-01-01 10:06:30 [OK] Sync complete. Re-run for another delta sync, or add -Cutover when ready.
```

## Limitations

* Tested with one Windows Server 2022 Trusted Launch VM (Gen2, one OS disk and one data disk) between two regions in a single test subscription. See [Testing status](#testing-status).
* Not migrated: VM extensions, managed identities, availability sets, proximity placement groups, backup, auto-shutdown, maintenance configuration assignments, ASR replication and boot diagnostics. The preflight lists some of these as warnings.
* Windows patch settings are not carried over. In testing, a source with patch mode `AutomaticByOS` produced a target with patch mode `Manual`. Review the patch settings on the target.
* The script does not set computer name, admin credentials or the image reference. The guest OS keeps its own values.
* Placement is limited to an availability zone (`-TargetZone`) or a regional VM. The script cannot create or attach an availability set.
* Only the first IP configuration of each NIC is recreated.
* Public and private IP addresses change in the target unless you pass static private IPs. NSG rules are not copied.
* The vTPM state of Trusted Launch VMs does not travel with the disk. A guest that depends on it, for example BitLocker with a TPM protector, can ask for a recovery key.
* Source disks that are shared, Confidential VM disks, ephemeral OS disks and unmanaged disks are rejected. Ultra Disk and Premium SSD v2 disks require `-TargetZone`, and their cross-region copy support is limited.
* Disk network access settings (`networkAccessPolicy`, `publicNetworkAccess`) are not copied. New snapshots and disks get the Azure defaults.
* Reused target disks from an earlier attempt are not checked for staleness, except in the `-NoShutdown` cases described in [How it works](docs/how-it-works.md#resume-behavior).

More detail is in [How it works](docs/how-it-works.md#known-limitations).

## Testing status

The script was run for real against a Windows Server 2022 Trusted Launch VM with one OS disk and one data disk, between two regions in one test subscription. These paths were exercised: sync, plain cutover, `-NoShutdown`, `-WaitForOsShutdown` (including the timeout path), a target in an availability zone, and cleanup. Test files on the data disk matched their checksums on the target VM.

The following are not tested:

* Linux VMs
* VMs with more than one NIC or more than one data disk
* Ultra Disk and Premium SSD v2 disks
* Disk encryption sets (customer-managed keys)
* Migration between two subscriptions
* Windows PowerShell 5.1 and non-Windows operating systems
* Least-privilege permissions

The repository includes [Pester tests](tests/Migrate-VmCrossRegion.Tests.ps1) for the parameter validation and the helper functions. They do not call Azure.

## Troubleshooting

| Symptom                                          | Likely cause and fix                                                                                        |
|--------------------------------------------------|-------------------------------------------------------------------------------------------------------------|
| `Not logged in. Run 'az login' first.`           | Sign in with `az login`, then `az account set`                                                              |
| `Preflight failed with N error(s)`               | Read the `[ERROR]` lines above it. They name the parameter or resource to fix                               |
| Subnet or VNet "NOT verified"                    | You cannot read the VNet. The run continues, but the cutover fails later without the subnet join permission |
| `Timed out after N s ... Nothing was created`    | `-WaitForOsShutdown` did not see `VM stopped` in time. Raise `-SourceShutdownTimeoutSeconds` and rerun      |
| Copy takes long or the script times out          | The copy keeps running in Azure. Check `completionPercent` on the target snapshot, then rerun               |
| `Target disk ... was not created by this script` | A disk with that name exists. Choose another name                                                           |
| `Refusing to delete snapshots`                   | The target VM does not exist. Add `-Force` if you are abandoning the migration                              |

More errors, with causes and fixes, are in [docs/troubleshooting.md](docs/troubleshooting.md).

## Security considerations

* Run logs contain resource names, subscription IDs and resource IDs. They are written to `logs\` and excluded by `.gitignore`. Do not attach them to public issues without removing those values.
* The script copies the tags of the source VM, disks and NICs to the matching target resources. Do not keep secrets in tags.
* Review the code before you run it with the permissions of your production subscription.

To report a security problem, see [SECURITY.md](SECURITY.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## Disclaimer

This is community-provided sample code. It is not an official Microsoft product or service, and Microsoft does not support it. It is provided as is, without warranty of any kind. You are responsible for testing it in a non-production environment and for the effect it has on your Azure resources, data and costs.

## License

This project is licensed under the [MIT License](LICENSE).
