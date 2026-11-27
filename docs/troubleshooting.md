---
title: Troubleshooting
description: Errors and surprises encountered while testing Migrate-VmCrossRegion.ps1 and how to resolve them
ms.date: 2026-11-09
ms.topic: troubleshooting
keywords:
  - troubleshooting
  - errors
  - azure cli
estimated_reading_time: 6
---

## Preflight errors

### Target resource already exists

```text
Target disk 'xyz' already exists and was not created by this script.
```

A disk or NIC with that name exists without the script's `mig-target` tag. Choose another name, or remove the resource if it is a leftover. The script never reuses resources it did not create.

### Target VM already exists

The target VM name is taken. Pick a different name, or investigate if an earlier cutover already completed.

### Parameter count does not match the source

```text
-TargetDataDiskNames has 1 entries but source has 2 data disk(s) (LUNs: 0,1)
```

Supply one name per source data disk, ordered by LUN. The same rule applies to NIC names, subnet IDs and the optional NSG, public IP and private IP lists. The preflight output prints the source layout so you can match it.

### Subnet or VNet not verified

```text
Could not read VNet 'vnet-x' (not found or no permission); subnet region/existence NOT verified.
```

Your identity cannot read the VNet, which often happens when the VNet lives in a shared resource group. The run continues, but cutover fails later if you also lack the subnet join permission. Request read access and `Microsoft.Network/virtualNetworks/subnets/join/action` on the subnet. See [permissions](runbook.md#permissions).

### VM size not available or quota exceeded

The size is not offered in the region or zone, is restricted for the subscription, or the vCPU quota is too low. Pick another size with `-TargetVmSize`, another zone, or request quota. Add `-SkipSkuCheck` only if you verified the size another way.

## Errors during sync

### Copy takes a long time or the script times out

The script stops after `-CopyTimeoutMinutes` (default 720) but the copy keeps running in Azure. Check progress:

```powershell
az snapshot show -g <target-rg> -n <snapshot-name> --query completionPercent
```

Wait for 100, then rerun the command.

### Snapshot creation is denied

Check for Azure Policy or resource locks on the source resource group, and for the Disk Snapshot Contributor role. A failure here leaves the VM untouched.

## Errors during cutover

### Security type not supported for create option Copy

```text
Security Type 'TrustedLaunch' is not supported for CreateOption 'Copy'.
```

Older versions of the script passed `--security-type` when creating a disk from a snapshot. The disk inherits the security type from the snapshot, and the current script no longer passes it. Update to the latest version and rerun.

### OS caching not applicable with an attached disk

```text
invalid usage for storage profile: attach existing managed OS disk: not applicable: --os-caching
```

`az vm create` rejects `--os-disk-caching` together with `--attach-os-disk`. The current script sets the OS disk caching after the VM is created. Update to the latest version and rerun.

### Public IP creation fails with a feature registration error

```text
SubscriptionNotRegisteredForFeature ... Microsoft.Network/AllowBringYourOwnPublicIpAddress
```

We saw this when creating a Standard public IP in a test subscription. The script does not create public IPs, but you may hit it while preparing the target. Registering the feature and the Microsoft.Network provider is a subscription-wide change that needs the right to register features, so involve the subscription owner.

```powershell
az feature register --namespace Microsoft.Network --name AllowBringYourOwnPublicIpAddress
az provider register --namespace Microsoft.Network
```

### Cutover rerun and stale disks

A rerun reuses target disks that the script created earlier. If the source VM wrote data after those disks were built, delete the target disks first so they are rebuilt from the new final snapshot. See [resume behavior](how-it-works.md#resume-behavior).

### Target disk is stale or was built from a live snapshot

```text
Target disk 'xyz' exists from an earlier attempt and the source VM is still running, so its data is stale. Delete the disk or use another name.
Target disk 'xyz' was built from a snapshot of the running source VM. Delete it so it is rebuilt from the final snapshot.
```

The first message appears with `-NoShutdown` when a previous attempt already created the disk. The second appears when you run a normal cutover after a live one. Delete the listed disks (and the target VM, if it was created), then rerun. The script never deletes them for you.

### NoShutdown without Cutover

```text
-NoShutdown can only be used together with -Cutover.
```

Add `-Cutover`. The switch changes how the cutover works and has no effect on a sync.

### Timed out waiting for the source to stop

```text
Timed out after 120 s: the source VM is still 'VM running'. Nothing was created. Shut the OS down and rerun, or raise -SourceShutdownTimeoutSeconds.
```

With `-WaitForOsShutdown` the script waits for Azure to report `VM stopped`. The guest must shut down fully, and Azure then needs a short time to update the state. Raise `-SourceShutdownTimeoutSeconds` (for example 300), and start the shutdown as soon as the script prompts you. Nothing was created, so you can rerun the same command. If the guest never reaches `VM stopped`, check that the shutdown completed (a Windows restart or a hung shutdown does not stop the VM).

### Source was deallocated while waiting

```text
The source VM was deallocated (state 'VM deallocated') while waiting. Resources in the source region are being released.
```

Something deallocated the VM while the script waited, usually `az vm stop`, `az vm deallocate` or the portal Stop button. The script never does this itself. Start the VM again if you need its source-region resources, then rerun.

### WaitForOsShutdown with NoShutdown

```text
-WaitForOsShutdown and -NoShutdown cannot be combined
```

Choose one. `-WaitForOsShutdown` waits for you to stop the OS, and `-NoShutdown` snapshots the running VM.

### Cutover stopped after the source was deallocated

The source VM stays off. Either rerun the same `-Cutover` command to continue, or start the source again:

```powershell
az vm start -g <source-rg> -n <source-vm>
```

## Errors during cleanup

### Cleanup refuses to delete

```text
Target VM 'name' does not exist. Refusing to delete snapshots (use -Force to override).
```

This protects you from deleting the only copy of the data before the target VM exists. Add `-Force` if you are abandoning the migration on purpose.

### Snapshot copy still running

Cleanup stops when a tagged snapshot has not reached 100%. Wait for the copy to finish and rerun.

## After the migration

### Target VM asks for a BitLocker recovery key

The vTPM state of a Trusted Launch VM does not travel with the disk. Enter the recovery key that you saved before the cutover (see the [runbook](runbook.md#phase-1-prepare)).

### Windows updates stopped

The target VM may have patch mode `Manual`. See [known limitations](how-it-works.md#known-limitations) and reapply the patch settings.

### Extensions and monitoring are missing

The script does not migrate extensions. Redeploy them, or check whether Azure Policy deploys them automatically. See the post-migration list in the [runbook](runbook.md#phase-7-post-migration-tasks).

## Azure CLI tips on Windows

The Azure CLI on Windows runs through `az.cmd`. JMESPath queries that contain characters such as `{`, `}`, `|` or `&` can break when passed directly from PowerShell. For ad hoc commands, request JSON and filter with PowerShell instead:

```powershell
az vm show -g <rg> -n <vm> -o json | ConvertFrom-Json
```

The script already follows this pattern.
