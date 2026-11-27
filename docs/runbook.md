---
title: Migration runbook
description: Step-by-step procedure to migrate a VM between Azure regions with Migrate-VmCrossRegion.ps1, including validation, rollback and cleanup
ms.date: 2026-11-09
ms.topic: how-to
keywords:
  - runbook
  - cutover
  - rollback
  - azure vm
estimated_reading_time: 10
---

## Migration phases

| Phase | Goal                                   | VM downtime |
|-------|----------------------------------------|-------------|
| 1     | Prepare permissions and target network | None        |
| 2     | Dry run                                | None        |
| 3     | Initial sync (full copy)               | None        |
| 4     | Delta syncs (optional, repeatable)     | None        |
| 5     | Cutover                                | Yes         |
| 6     | Validate the target VM                 | n/a         |
| 7     | Post-migration tasks                   | n/a         |
| 8     | Cleanup                                | None        |

Phases 3 and 4 are safe to run during business hours. The script only creates snapshots on the source side, and the copy runs inside Azure storage.

## Permissions

The identity that runs the script needs the following access. The roles in the last column are a mapping from the operations the script performs. They were not verified with a least-privilege account, so check them with `-WhatIf` and a first sync before the real window.

| Scope                     | Needed for                                                                           | Built-in roles that should cover it                    |
|---------------------------|--------------------------------------------------------------------------------------|--------------------------------------------------------|
| Source resource group     | Read VM, disks, NICs                                                                 | Reader                                                 |
| Source resource group     | Create and delete snapshots                                                          | Disk Snapshot Contributor                              |
| Source resource group     | Deallocate the VM at cutover (not needed with `-WaitForOsShutdown` or `-NoShutdown`) | Virtual Machine Contributor                            |
| Target resource group     | Create snapshots, disks, NICs and the VM                                             | Disk Snapshot Contributor, Virtual Machine Contributor |
| Target subnet             | `Microsoft.Network/virtualNetworks/subnets/join/action`                              | Network Contributor scoped to the subnet               |
| Target NSG, if used       | `Microsoft.Network/networkSecurityGroups/join/action`                                | Network Contributor scoped to the NSG                  |
| Target public IP, if used | `Microsoft.Network/publicIPAddresses/join/action`                                    | Network Contributor scoped to the public IP            |

Virtual Machine Contributor inside the resource group should also cover NIC creation there. The join permission is the one that is usually missing when the VNet lives in a shared resource group. Request it before the migration window.

The preflight reads the target VNet to check the subnet region. If you lack read access to the VNet, the script warns and continues, so the first sign of a missing join permission is a failure during cutover. Ask for read access too.

## Phase 1: prepare

1. Sign in and select the subscription:

   ```powershell
   az login
   az account set --subscription <subscription-name-or-id>
   ```

2. Create the target resource group if it does not exist. The script does not create it.
3. Create or identify the target VNet and subnet in the target region.
4. If the VM needs them, create the NSG and public IP in the target region.
   * The script does not copy NSG rules. Recreate the rules you need.
   * A public IP is a new address. Plan the DNS and firewall changes.
   * Attach an NSG whenever you attach a public IP. Otherwise the VM can be exposed.
5. If the source is a Trusted Launch Windows VM, check for BitLocker inside the guest and save the recovery key:

   ```powershell
   manage-bde -status
   manage-bde -protectors -get C:
   ```

6. Confirm that the VM size exists in the target region and that you have vCPU quota. The preflight checks this unless you pass `-SkipSkuCheck`. To pick another size, add `-TargetVmSize`. The new size must support the VM generation, Premium storage and any encryption at host setting.
7. Decide the target names. The script takes every name as a parameter and does not rename anything for you.

## Phase 2: dry run

Define the parameters (see the [parameter reference](parameters.md)) and run with `-WhatIf`:

```powershell
.\Migrate-VmCrossRegion.ps1 @common -Cutover -WhatIf
```

Using `-Cutover` with `-WhatIf` exercises the strictest checks, including the NIC and subnet parameters. Review the output:

* No `[ERROR]` lines, and `Preflight passed.` appears
* The `[WARN]` lines, which list what the script does not migrate
* The printed `az vm create` command shows the expected size, zone, security type, license type, NIC and disks

## Phase 3: initial sync

```powershell
.\Migrate-VmCrossRegion.ps1 @common
```

The script creates one incremental snapshot per disk in the source region, starts the cross-region copy, and polls until every copy reports 100%. The first copy transfers the written blocks of each disk, so the duration depends on how much data the disks hold. Progress appears in the console as `Copy <disk>: <percent>%`.

If your session ends, the copy keeps running in Azure. Check it with:

```powershell
az snapshot show -g <target-rg> -n <snapshot-name> --query completionPercent
```

Wait until it reads 100 before you start the next run.

## Phase 4: delta syncs

Run the same command again at any time:

```powershell
.\Migrate-VmCrossRegion.ps1 @common
```

Each run creates a new snapshot per disk and copies only the blocks changed since the previous copy. Run a delta sync shortly before the maintenance window so the final delta at cutover is small. Do not run `-CleanupSnapshots` between syncs, because it removes the base that the next delta builds on.

To confirm that deltas work, compare the sizes of the first and second target snapshots in the portal. The second should be much smaller.

## Phase 5: cutover

Schedule a maintenance window and notify the application owners.

```powershell
.\Migrate-VmCrossRegion.ps1 @common -Cutover
```

The script then:

1. Asks for confirmation and deallocates the source VM. Downtime starts here. (With `-WaitForOsShutdown` it waits for you to stop the OS instead, and never deallocates.)
2. Creates the final incremental snapshots and copies them to the target region.
3. Creates the target disks from the final snapshots.
4. Creates the NICs.
5. Creates the VM and checks that provisioning succeeded.

If a step fails, fix the cause and rerun the same command. The script reuses the disks and NICs it already created and takes a new final snapshot. Read [resume behavior](how-it-works.md#resume-behavior) before you rerun after you started the source VM again.

### Cutover with an OS shutdown

Use `-WaitForOsShutdown` when the source VM must stay allocated. Deallocating a VM releases its source-region resources: dynamic public and private IPs are released, and the host capacity is given back. A VM whose guest OS is shut down from inside reports `VM stopped` and keeps all of them.

```powershell
.\Migrate-VmCrossRegion.ps1 @common -Cutover -WaitForOsShutdown -WhatIf   # review first
.\Migrate-VmCrossRegion.ps1 @common -Cutover -WaitForOsShutdown -SourceShutdownTimeoutSeconds 300
```

Sequence:

1. Run the last delta sync a few minutes before the window so the final copy is small.
2. Start the cutover command. The script shows the preflight, asks for confirmation and then prints a prompt to shut the OS down.
3. Stop the application, then shut the guest OS down from inside it, for example `shutdown /s /t 0` on Windows.
4. The script polls the power state every 10 seconds until Azure reports `VM stopped`, then takes the final snapshots, copies them and builds the target as usual.

Do not use `az vm stop`, `az vm deallocate` or the portal Stop button. They deallocate the VM, which is what this option avoids. If the script sees the VM deallocate while it waits, it stops with an error and creates nothing.

The wait lasts 120 seconds by default. Azure can take a short while to report `VM stopped` after the guest powers off, so set `-SourceShutdownTimeoutSeconds` to what your shutdown needs (10 to 86400). When the wait times out, the script stops before it creates any snapshot, disk, NIC or VM. The source VM stays as it is, so you can rerun.

| Source state when the script starts | Behavior                                                                                     |
|-------------------------------------|----------------------------------------------------------------------------------------------|
| `VM running`                        | Asks for confirmation, prompts you to shut the OS down, and waits                            |
| `VM stopping`                       | Waits                                                                                        |
| `VM stopped`                        | Continues at once                                                                            |
| `VM deallocated`                    | Warns that the resources are already released and continues, because the snapshots are valid |

A plain `-Cutover` (without `-WaitForOsShutdown`) on a source that is already `VM stopped` deallocates it, and prints a warning first. Use `-WaitForOsShutdown` whenever the source must stay allocated.

Because the guest shut down cleanly, the snapshots hold a consistent file system and no application is writing to the disks. The disks are still snapshotted one after another, which is harmless with nothing writing.

After the cutover the source VM stays stopped but allocated, so it still bills for compute. The script prints these commands:

```powershell
az vm start -g <source-rg> -n <source-vm>        # rollback
az vm deallocate -g <source-rg> -n <source-vm>   # release the resources when you no longer need them
```

Run the deallocate only when you accept that dynamic IPs and the reserved capacity in the source region are released. To keep an address across a later deallocation, use a static IP.

`-WaitForOsShutdown` cannot be combined with `-NoShutdown`.

### Cutover without shutdown

Add `-NoShutdown` to take the final snapshots while the source VM keeps running:

```powershell
.\Migrate-VmCrossRegion.ps1 @common -Cutover -NoShutdown -WhatIf   # review the warnings first
.\Migrate-VmCrossRegion.ps1 @common -Cutover -NoShutdown
```

The source VM is not deallocated, so it has no downtime from the script. That convenience has consequences you accept when you use it:

* The snapshots are crash-consistent, as if the VM lost power at that moment. Applications that recover from a crash (most databases and journaling file systems) start fine, but anything cached in memory is lost.
* Writes made after the snapshots are not in the target. The script logs the UTC time window in which the snapshots were taken, so you know the cut-off.
* The disks are snapshotted one after another, so they are captured seconds to minutes apart (46 seconds in our test). Volumes that span disks, or applications with data and log on separate disks, can be inconsistent.
* The target VM starts while the source is still running. Both carry the same hostname, SID, domain computer account and scheduled jobs, so only one of them may serve users or run jobs.

To reduce the risk, stop the application (not the VM) before the final snapshot, and keep the source stopped or isolated after the switch.

When the run finishes, the script reminds you that the source is still running. Switch your users to the target, then stop the source yourself:

```powershell
az vm deallocate -g <source-rg> -n <source-vm>
```

If you need writes made after the snapshots, deallocate the source, delete the target VM and its disks, and rerun the cutover without `-NoShutdown`. The script blocks a rerun that would reuse disks from an earlier live attempt, because those disks are stale.

For a Windows VM that is domain-joined or part of a cluster, test the target in an isolated network first.

## Phase 6: validate

* Sign in to the target VM and confirm that the OS boots and that BitLocker does not ask for a recovery key.
* Check that data disks are online with the expected volumes and files.
* Test the application and its network paths using the new private IP, and the public IP if you attached one.
* Compare the source and target VM configuration, paying attention to the Windows patch settings (see [known limitations](how-it-works.md#known-limitations)).

## Phase 7: post-migration tasks

The script does not migrate the following, so redo them on the target VM:

* VM extensions such as Azure Monitor Agent, Guest Configuration, Defender for Endpoint and Site Recovery
* Managed identities and their role assignments
* Backup protection, auto-shutdown schedule and maintenance configuration assignment
* Windows patch mode and assessment settings
* Boot diagnostics
* DNS records, firewall allow-lists, load balancer members and monitoring alert targets

## Rollback

Until you delete the source VM, the rollback is to start it again:

```powershell
az vm start -g <source-rg> -n <source-vm>
```

Then remove or ignore the target VM. If you restart the source VM and it writes new data, treat any target disks the script already created as stale (see [resume behavior](how-it-works.md#resume-behavior)).

## Phase 8: cleanup

Delete the temporary snapshots once you validated the target and no longer need to resync:

```powershell
.\Migrate-VmCrossRegion.ps1 @common -CleanupSnapshots -WhatIf   # preview the list
.\Migrate-VmCrossRegion.ps1 @common -CleanupSnapshots
```

Cleanup deletes only snapshots tagged by this migration, on both the source and target side. It refuses to run while a copy is still in progress, and it refuses when the target VM does not exist unless you add `-Force`.

The script never deletes the source VM, its disks, NIC or other resources. Decommission them yourself after the agreed retention period.

To abandon a migration before cutover, run cleanup with `-Force`. A later sync then starts with a full copy.

## Rehearsal

Run the whole procedure in a test subscription or on a non-critical VM first. A rehearsal reveals permission gaps, quota limits and application behavior without risk to production. Reuse the same parameter file for production and change only the names, IDs and regions.
