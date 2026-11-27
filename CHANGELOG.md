---
title: Changelog
description: Notable changes to Migrate-VmCrossRegion.ps1
---

## Changelog

All notable changes to this project are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). No version has been released yet.

## [Unreleased]

### Added

* `Migrate-VmCrossRegion.ps1`, which migrates an Azure VM to another region with incremental snapshots and the Azure CLI
* Sync mode: incremental snapshots copied to the target region while the source VM keeps running
* `-Cutover`: final copy, then target disks, NICs and VM
* `-NoShutdown`: take the final copy from the running source VM
* `-WaitForOsShutdown` and `-SourceShutdownTimeoutSeconds`: wait for the guest OS to stop and never deallocate the source VM
* `-CleanupSnapshots`: delete the temporary snapshots of a migration
* `-WhatIf` dry run, preflight checks, run logs and resume behavior based on resource tags
* Documentation in `docs/`, example scripts in `examples/` and offline Pester tests in `tests/`
* MIT license
