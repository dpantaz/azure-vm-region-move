---
title: How it works
description: Design of Migrate-VmCrossRegion.ps1, including the snapshot flow, preflight checks, resource naming and tags, resume behavior and known limitations
ms.date: 2026-11-09
ms.topic: concept
keywords:
  - incremental snapshots
  - design
  - limitations
estimated_reading_time: 9
---

## Design goals

* One script for any VM, any number of disks and any region pair, with every environment-specific value passed as a parameter
* Minimal downtime, by moving the bulk of the data while the source VM runs
* Nothing in the source environment is changed or deleted
* Safe to rerun after an interruption
* Azure CLI only, so the script runs wherever `az` runs

## Flow

```mermaid
sequenceDiagram
    participant S as Script
    participant Src as Source region
    participant Tgt as Target region
    Note over S,Tgt: Sync (repeatable, VM running)
    S->>Src: Incremental snapshot of each disk
    S->>Tgt: Create incremental snapshot with copy-start
    Src-->>Tgt: Copy changed blocks inside Azure
    S->>Tgt: Poll completionPercent until 100
    Note over S,Tgt: Cutover
    S->>Src: Deallocate source VM (or wait for the OS shutdown, never deallocate)
    S->>Src: Final incremental snapshots
    S->>Tgt: Copy final snapshots, wait for 100
    S->>Tgt: Create disks from snapshots
    S->>Tgt: Create NICs
    S->>Tgt: Create VM with attached disks
```

## Snapshots and delta sync

For every disk the script creates an incremental snapshot in the source region. It then creates a second incremental snapshot in the target region that uses the source snapshot as its source and the `--copy-start` option. The copy runs inside Azure, so it does not use the VM's CPU, network or disk throughput and it does not depend on the machine that runs the script. The script polls `completionPercent` on the target snapshot until it reaches 100.

Microsoft documents incremental snapshots as differential: each snapshot stores only the changes since the previous snapshot of the same disk, and a cross-region copy transfers only those changes after the first one. That is why later syncs and the final cutover copy are small. Microsoft does not document every detail of how the chain is tracked, so the script keeps the inputs stable: the same source snapshot resource group, the same target resource group and the same disk names between runs. To verify a delta, compare the sizes of the first and later target snapshots.

A snapshot of a running VM is crash-consistent, as if power was lost at that moment. The sync copies are therefore not used to start a VM directly. At cutover the script deallocates the source VM first, so the final snapshots hold a quiescent disk state and the target VM is built from those.

With `-NoShutdown` the script skips the deallocation and builds the target from snapshots of the live disks. The result is a crash-consistent target that misses writes made after the snapshots, with disks captured one after another rather than at the same instant. The script tags the disks it builds with `mig-src-power` so that a later run can tell which kind they are.

## Source power states

The script reads the source power state from the instance view (`az vm get-instance-view`). A deallocated VM and a stopped VM are different in Azure:

| State            | Guest OS | Compute billing | Source-region resources                          |
|------------------|----------|-----------------|--------------------------------------------------|
| `VM running`     | Running  | Yes             | Kept                                             |
| `VM stopped`     | Off      | Yes             | Kept (dynamic IPs and host capacity stay)        |
| `VM deallocated` | Off      | No              | Released (dynamic IPs are released)              |

The script treats `VM stopped` and `VM deallocated` as quiescent, because nothing writes to the disks. Every other state (running, starting, stopping) counts as live.

| Cutover option       | What the script does to the source              | State when snapshots are taken | Consistency                            |
|----------------------|-------------------------------------------------|--------------------------------|----------------------------------------|
| none                 | Deallocates it                                  | `VM deallocated`               | Clean shutdown, all writes included    |
| `-WaitForOsShutdown` | Nothing. You shut the OS down, the script waits | `VM stopped`                   | Clean shutdown, all writes included    |
| `-NoShutdown`        | Nothing                                         | `VM running`                   | Crash-consistent, later writes missing |

With `-WaitForOsShutdown` the script polls every 10 seconds until the state is `VM stopped`, within `-SourceShutdownTimeoutSeconds`. It aborts without creating anything when the wait times out, and when it sees the VM deallocate while waiting, because that means source resources are being released. If the source is already stopped it continues at once, and if it is already deallocated it warns and continues. The script never runs `az vm stop` or `az vm deallocate` in this mode.

The first copy transfers the written blocks of each disk, not the provisioned size. Blocks that were written and later deleted still count until the guest trims them.

## Naming and tags

Snapshots are named `mig-<target disk name>-<UTC timestamp>`, where the timestamp has the form `yyyyMMddHHmmss`. The name is shortened to stay within the 80-character limit. Every run uses one timestamp for all disks.

Resources created by the script carry these tags, in addition to the tags copied from the source:

| Tag             | Value                                                                      |
|-----------------|----------------------------------------------------------------------------|
| `mig-src-vm`    | Name of the source VM                                                      |
| `mig-target`    | Name of the target VM                                                      |
| `mig-disk`      | Target disk or NIC name the resource belongs to                            |
| `mig-role`      | `source` or `target` for snapshots, `disk` for disks, `nic` for NICs       |
| `mig-stamp`     | Timestamp of the run that created the resource                             |
| `mig-src-power` | Disks only: source state at build time: `live`, `stopped` or `deallocated` |

The script uses these tags to recognize its own resources. Cleanup deletes only snapshots whose `mig-src-vm` and `mig-target` match your parameters and whose `mig-role` is `source` or `target`. The target VM also gets the tags `mig-target` and `migrated-from`.

Tags whose name or value contain characters that break argument passing through the Azure CLI on Windows (`& | < > ^ % "`) are skipped with a warning.

## Preflight checks

The preflight runs in sync and cutover modes before anything is created. Every problem is collected, printed, and the run stops if any is an error.

Source checks:

* The VM exists and uses managed disks
* No ephemeral OS disk, shared disk or Confidential VM disk
* A disk encryption set requires `-TargetDiskEncryptionSetId`
* Ultra Disk or Premium SSD v2 requires `-TargetZone`
* The number of target disk, NIC and subnet names matches the source layout

Target checks:

* The target resource group exists and the target region differs from the source region
* The target VM name is free
* Target disks and NICs either do not exist or carry this script's tags
* Each subnet ID is valid, the VNet is in the target region and the subnet exists
* NSGs, public IPs and the disk encryption set exist in the target region
* The VM size is offered in the region and zone, is not restricted for the subscription and fits the vCPU quota (skipped with `-SkipSkuCheck`)

Warnings, which do not stop the run:

* Extensions, managed identity, availability set, backup, auto-shutdown, maintenance configuration and ASR that are not migrated
* A Trusted Launch source, because the vTPM state does not travel with the disk
* Spot priority on the source
* An unreadable target VNet, in which case the subnet check is skipped
* An encryption at host source when the feature is not registered in the target subscription

## What the target inherits

| Resource | Setting                                    | Handling                                                              |
|----------|--------------------------------------------|-----------------------------------------------------------------------|
| Disk     | SKU, size                                  | Same as the source                                                    |
| Disk     | Zone                                       | From `-TargetZone`                                                    |
| Disk     | OS type, Hyper-V generation, security type | Inherited from the snapshot. Passed explicitly only if missing        |
| Disk     | IOPS and throughput                        | Copied for Ultra Disk and Premium SSD v2                              |
| Disk     | Encryption                                 | Platform key by default, or the disk encryption set you pass          |
| Disk     | Tags                                       | Source tags plus migration tags                                       |
| NIC      | Accelerated networking, IP forwarding      | Copied from the corresponding source NIC                              |
| NIC      | Subnet, NSG, public IP, private IP         | From the parameters                                                   |
| VM       | Size                                       | Source size or `-TargetVmSize`                                        |
| VM       | License type                               | Copied                                                                |
| VM       | Trusted Launch, secure boot, vTPM          | Copied                                                                |
| VM       | Encryption at host                         | Copied                                                                |
| VM       | Data disk LUN, caching, write accelerator  | Copied                                                                |
| VM       | OS disk caching                            | Set after creation if it differs from the source                      |
| VM       | Zone                                       | From `-TargetZone`                                                    |
| VM       | Tags                                       | Source tags plus `mig-target` and `migrated-from`                     |

When LUNs are not contiguous from 0, the script attaches the data disks one by one with their original LUNs after the VM is created.

## Resume behavior

Every mode is safe to rerun.

Sync reruns always create a new set of snapshots with a new timestamp.

A cutover rerun behaves as follows:

* If the source VM is already deallocated, the script skips the shutdown. With `-WaitForOsShutdown` it also continues at once when the source is already stopped.
* It takes a new final snapshot, which is cheap because the source VM is off.
* Disks and NICs that the script created earlier are reused with a warning. The script confirms the tags but does not check how old their data is, except for the cases below.
* If the target VM already exists, the preflight stops the run.

With `-NoShutdown` the source keeps writing, so the preflight stops the run when a target disk from an earlier attempt exists. A normal cutover that follows a live attempt stops too, when it finds disks tagged `mig-src-power=live`. In both cases, delete the stale disks and rerun. Disks created by earlier versions of the script have no such tag and are reused as before.

> [!WARNING]
> If you restarted the source VM between two cutover attempts and it wrote new data, the target disks from the first attempt are stale. Delete those disks (and the NICs if you want them rebuilt) before you rerun the cutover, so the script recreates them from the new final snapshot.

If the script or your session stops while a copy is running, the copy continues in Azure. Check `completionPercent` on the target snapshot and rerun the same command when it reaches 100.

Cleanup stops if any tagged snapshot is still copying.

## Logging

Each run writes a timestamped log to a `logs` folder next to the script, or to the path in `-LogPath`. The log contains the same lines as the console, including every printed or executed `az` command. Logs contain resource names and subscription IDs, so treat them as internal and keep them out of source control (the repository's `.gitignore` excludes them).

## Known limitations

* Windows patch settings are not carried over. In testing, a source with patch mode `AutomaticByOS` produced a target with patch mode `Manual`, because the VM is created from an attached disk. Review and reapply the patch mode and assessment mode on the target.
* Extensions, managed identities, availability sets, proximity placement groups, capacity reservations, backup, auto-shutdown, maintenance configuration, ASR and boot diagnostics are not migrated.
* The script does not set computer name, admin credentials or the image reference on the target VM. The guest OS keeps its own values.
* Only the first IP configuration of a NIC is recreated. Secondary IP configurations are not.
* The script does not create resource groups, VNets, subnets, NSGs or public IPs, and it does not copy NSG rules.
* Public and private IP addresses change in the target region unless you specify static private IPs.
* The vTPM state of Trusted Launch VMs does not travel with the disk. A guest that depends on it, for example BitLocker with a TPM protector, can ask for a recovery key.
* Reused target disks are not checked for staleness, except for the `-NoShutdown` cases described in [resume behavior](#resume-behavior). Restarting the source VM between two normal cutover attempts still leaves stale disks.
* `-WaitForOsShutdown` was run for real against the Belgium Central to Denmark East test pair. The script waited while the guest was shut down from inside, saw `VM running`, `VM stopping` and `VM stopped`, and built the target. The source ended in `VM stopped` (never deallocated), and all 13 test files matched their checksums on the target. The timeout path (nothing created, exit code 1) was tested as well. We did not test a source that is already deallocated, or a VM that is deallocated by someone while the script waits.
* `-NoShutdown` was run once against the same pair. Every file written before the final snapshot was present and matched its checksum on the target. Writes made after the snapshots were not tested.
* Not every region pair or disk type supports cross-region incremental copy. When Azure rejects a copy, the script stops with Azure's error message.
* Testing covered one Windows Server 2022 Trusted Launch VM. See the [testing status](../README.md#testing-status) for what is untested.

## Cost considerations

Snapshots are billed for their stored size in both regions until you run cleanup. The first copy stores the written blocks of each disk, and every later snapshot adds only the changed blocks. Check the current Azure pricing for managed disk snapshots and for any data transfer charge that applies to your region pair before a large migration.
