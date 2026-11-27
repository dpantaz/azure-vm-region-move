---
title: Examples
description: Ready-to-edit wrapper scripts for Migrate-VmCrossRegion.ps1 with placeholder values
---

## Examples

Each script holds a parameter set with placeholder values and runs one action, selected with `-Action`. The default is `DryRun`, which only reads from Azure and prints the commands that a real run would execute.

| Script                                 | Scenario                                                                                                  |
|----------------------------------------|-----------------------------------------------------------------------------------------------------------|
| `01-single-vm-sync-and-cutover.ps1`    | One OS disk and one data disk, target in availability zone 1, default cutover that deallocates the source |
| `02-multi-disk-multi-nic.ps1`          | Three data disks and two NICs, with NSG and static private IP handled per NIC                             |
| `03-cutover-keep-source-allocated.ps1` | Cutover with `-WaitForOsShutdown`, so the source VM is never deallocated                                  |

## Before you run an example

1. Replace every placeholder in angle brackets (`<subscription-id>`, `<network-rg>`, `<vnet>`, `<subnet>`) and the example resource names with your own values.
2. Make sure the target resource group, VNet and subnet already exist in the target region.
3. Sign in and select the subscription:

   ```powershell
   az login
   az account set --subscription <subscription-id-or-name>
   ```

4. Run the dry run and read the output:

   ```powershell
   .\examples\01-single-vm-sync-and-cutover.ps1 -Action DryRun
   ```

## Typical sequence

```powershell
.\examples\01-single-vm-sync-and-cutover.ps1 -Action DryRun    # read-only
.\examples\01-single-vm-sync-and-cutover.ps1 -Action Sync      # real, source keeps running, repeat as needed
.\examples\01-single-vm-sync-and-cutover.ps1 -Action Cutover   # real, source VM is deallocated
.\examples\01-single-vm-sync-and-cutover.ps1 -Action Cleanup   # real, deletes the temporary snapshots
```

The `Sync`, `Cutover` and `Cleanup` actions change Azure resources. The `Cutover` action stops the source VM after a confirmation prompt. See the [runbook](../docs/runbook.md) for the full procedure.

> [!NOTE]
> The examples were checked against the script's parameters and parse without errors. They were not run against real resources with these placeholder values. Run logs go to a `logs` folder next to `Migrate-VmCrossRegion.ps1`.

To keep a copy with your real values, name it `my-<something>.ps1`. `.gitignore` excludes files with that prefix.
