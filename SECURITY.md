---
title: Security policy
description: How to report a security problem in Migrate-VmCrossRegion.ps1
---

## Security policy

This is a community-maintained sample, not an official Microsoft product. Security reports are handled on a best-effort basis, with no response time guarantee.

## Supported versions

No version has been released yet. Only the latest code on the default branch is considered for fixes.

## Reporting a vulnerability in this script

Do not open a public issue for a security problem.

Use GitHub's private vulnerability reporting for this repository (the Security tab, then "Report a vulnerability"), if it is enabled. Otherwise open an issue that asks for a private contact channel and contains no technical details.

Include what the problem is, how it could be exploited, and which version or commit you looked at. Do not include real subscription IDs, resource IDs, credentials or customer data.

## Vulnerabilities in Azure services

A weakness in Azure itself or in the Azure CLI is not something this repository can fix. Report it to the Microsoft Security Response Center at <https://msrc.microsoft.com/create-report>.

## What to keep in mind when you use the script

* It runs with the permissions of your current `az` session and creates, and in cleanup mode deletes, Azure resources. Review the code and rehearse in a non-production subscription.
* It does not sign in, store credentials or send data anywhere except through the Azure CLI to Azure Resource Manager.
* Run logs contain resource names, subscription IDs and resource IDs. Keep them private.
* It copies source resource tags to the target resources, so do not keep secrets in tags.
