---
title: Contributing
description: How to report problems and propose changes to Migrate-VmCrossRegion.ps1
---

## Contributing

This is a small, single-purpose utility maintained on a best-effort basis. Issues and pull requests are welcome, but there is no support commitment and no response time guarantee.

## Reporting a problem

Open an issue and include:

* What you ran (the parameters, with names and IDs replaced by placeholders) and what you expected
* The relevant lines of the log file, with subscription IDs, resource IDs and resource names removed
* The versions you used: `$PSVersionTable.PSVersion` and `az version`

Do not paste subscription IDs, tenant IDs, IP addresses, resource IDs, customer names or secrets. Run logs contain these values. For a security problem, follow [SECURITY.md](SECURITY.md) instead of opening a public issue.

## Proposing a change

1. Open an issue first for anything larger than a small fix, so the approach can be agreed.
2. Keep the change focused. The script is intentionally one file that drives the Azure CLI.
3. Do not change what `-WhatIf` or the confirmation prompts protect without discussing it. Any command that creates, changes or deletes a resource must go through `Invoke-Az ... -Mutating`, so that `-WhatIf` prints it and does not run it.
4. Update the documentation and `CHANGELOG.md` when behavior changes. Examples must use only placeholder values and must match the script's parameters.
5. Run the offline tests and make sure they pass:

   ```powershell
   Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser   # once
   Invoke-Pester -Path .\tests -Output Detailed
   ```

   The tests do not call Azure. If you change behavior that they cannot reach, describe how you verified it, and against which kind of resources.

## Content rules

* No real subscription IDs, tenant IDs, resource names, IP addresses, e-mail addresses, customer names or credentials, in code, documentation, examples or commit history. The hygiene test catches some of these, not all.
* Describe tested behavior accurately. Do not claim support for scenarios that were not run.

By submitting a contribution you agree that it is licensed under the [MIT License](LICENSE) of this repository, and that you have the right to contribute it. Do not submit code that you copied from a source with an incompatible license or that you are not allowed to share.
