#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
.SYNOPSIS
    Offline Pester tests for Migrate-VmCrossRegion.ps1. They never call Azure and need no az login.

.DESCRIPTION
    * Helper functions are loaded from the script through its AST, so the script itself is not executed.
    * Parameter validation is tested by running the script in a child process with argument combinations that
      fail before the first Azure call.
    * A small hygiene test checks that the repository files contain no real-looking GUIDs or e-mail addresses.

.EXAMPLE
    Invoke-Pester -Path .\tests -Output Detailed
#>

BeforeAll {
    $script:ScriptPath = (Resolve-Path (Join-Path $PSScriptRoot '..\Migrate-VmCrossRegion.ps1')).Path
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:Pwsh = (Get-Process -Id $PID).Path

    $tokens = $null
    $parseErrors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$parseErrors)
    $script:ParseErrors = @($parseErrors)

    # Load only the side-effect free helpers
    $helperNames = 'Normalize-Location', 'Test-PowerStateQuiescent', 'Get-Indexed', 'Split-ResourceId',
    'Get-TagArgs', 'Get-SnapshotName', 'Get-SnapshotId', 'Get-MigrationTags'
    foreach ($name in $helperNames) {
        $definition = $script:Ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
        if (-not $definition) { throw "Function '$name' not found in the script." }
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    # Variables and a logger stub that the helpers read from the script scope
    $Stamp = '20260101000000'
    $SourceVmName = 'vm-source'
    $TargetVmName = 'vm-target'
    $script:LogLines = New-Object System.Collections.Generic.List[string]
    function Write-Log { param([string]$Message, [string]$Level = 'INFO') $script:LogLines.Add("[$Level] $Message") }

    # Mandatory parameters, so that the failure under test is the only one
    $script:BaseArgs = @(
        '-SourceResourceGroup', 'rg-source', '-SourceVmName', 'vm-source',
        '-TargetResourceGroup', 'rg-target', '-TargetLocation', 'germanywestcentral', '-TargetVmName', 'vm-target'
    )

    function Invoke-ScriptProcess {
        param([string[]]$ExtraArgs)
        $output = & $script:Pwsh -NoProfile -NonInteractive -File $script:ScriptPath @script:BaseArgs @ExtraArgs 2>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}

Describe 'Script structure' {
    It 'parses without syntax errors' {
        $script:ParseErrors | Should -BeNullOrEmpty
    }

    It 'declares the three mode parameter sets' {
        $command = Get-Command $script:ScriptPath
        $command.Parameters['Cutover'].ParameterSets.Keys | Should -Contain 'Cutover'
        $command.Parameters['CleanupSnapshots'].ParameterSets.Keys | Should -Contain 'Cleanup'
        $command.ParameterSets.Name | Should -Contain 'Sync'
    }

    It 'limits the cutover options to the Cutover parameter set' {
        $command = Get-Command $script:ScriptPath
        foreach ($name in 'NoShutdown', 'WaitForOsShutdown', 'SourceShutdownTimeoutSeconds') {
            $command.Parameters[$name].ParameterSets.Keys | Should -Be @('Cutover')
        }
    }

    It 'validates the numeric ranges' {
        $command = Get-Command $script:ScriptPath
        $range = $command.Parameters['SourceShutdownTimeoutSeconds'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }
        $range.MinRange | Should -Be 10
        $range.MaxRange | Should -Be 86400
    }

    It 'has comment-based help with a synopsis and examples' {
        $help = Get-Help $script:ScriptPath -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        @($help.examples.example).Count | Should -BeGreaterThan 0
    }

    It 'has a parseable example script for every file in examples' {
        $files = Get-ChildItem (Join-Path $script:RepoRoot 'examples') -Filter '*.ps1'
        $files | Should -Not -BeNullOrEmpty
        foreach ($file in $files) {
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
            @($errors).Count | Should -Be 0 -Because $file.Name
        }
    }
}

Describe 'Helper functions' {
    Context 'Normalize-Location' {
        It 'removes spaces and lowercases' {
            Normalize-Location 'Germany West Central' | Should -Be 'germanywestcentral'
        }
    }

    Context 'Test-PowerStateQuiescent' {
        It 'treats <State> as quiescent: <Expected>' -ForEach @(
            @{ State = 'VM stopped'; Expected = $true }
            @{ State = 'VM deallocated'; Expected = $true }
            @{ State = 'VM running'; Expected = $false }
            @{ State = 'VM starting'; Expected = $false }
            @{ State = 'VM stopping'; Expected = $false }
            @{ State = 'VM deallocating'; Expected = $false }
            @{ State = 'unknown'; Expected = $false }
        ) {
            Test-PowerStateQuiescent $State | Should -Be $Expected
        }
    }

    Context 'Get-Indexed' {
        It 'returns the value at the index' {
            Get-Indexed @('a', 'b') 1 | Should -Be 'b'
        }
        It 'returns null for an empty entry' {
            Get-Indexed @('a', '') 1 | Should -BeNullOrEmpty
        }
        It 'returns null when the index is out of range' {
            Get-Indexed @('a') 3 | Should -BeNullOrEmpty
        }
        It 'returns null for a null list' {
            Get-Indexed $null 0 | Should -BeNullOrEmpty
        }
    }

    Context 'Split-ResourceId' {
        It 'splits a resource ID into subscription, resource group and name' {
            $id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.Compute/disks/disk-a'
            $parts = Split-ResourceId $id
            $parts.Subscription | Should -Be '00000000-0000-0000-0000-000000000001'
            $parts.ResourceGroup | Should -Be 'rg-a'
            $parts.Name | Should -Be 'disk-a'
        }
        It 'throws for a value that is not a resource ID' {
            { Split-ResourceId 'not-an-id' } | Should -Throw
        }
    }

    Context 'Get-SnapshotName' {
        It 'builds the name from the prefix, the disk name and the run stamp' {
            Get-SnapshotName 'disk1' | Should -Be 'mig-disk1-20260101000000'
        }
        It 'stays within the 80 character snapshot name limit' {
            $name = Get-SnapshotName ('d' * 200)
            $name.Length | Should -BeLessOrEqual 80
            $name | Should -Match '-20260101000000$'
        }
    }

    Context 'Get-SnapshotId' {
        It 'builds the snapshot resource ID' {
            Get-SnapshotId 'sub1' 'rg1' 'snap1' | Should -Be '/subscriptions/sub1/resourceGroups/rg1/providers/Microsoft.Compute/snapshots/snap1'
        }
    }

    Context 'Get-MigrationTags' {
        It 'returns the five migration tags' {
            $tags = Get-MigrationTags 'disk1' 'source'
            $tags.Keys | Sort-Object | Should -Be @('mig-disk', 'mig-role', 'mig-src-vm', 'mig-stamp', 'mig-target')
            $tags['mig-src-vm'] | Should -Be 'vm-source'
            $tags['mig-target'] | Should -Be 'vm-target'
            $tags['mig-role'] | Should -Be 'source'
        }
    }

    Context 'Get-TagArgs' {
        BeforeEach { $script:LogLines.Clear() }

        It 'copies source tags and appends the extra tags' {
            $source = [pscustomobject]@{ env = 'qa'; owner = 'team-a' }
            $result = Get-TagArgs $source @{ 'mig-role' = 'disk' }
            $result | Should -Contain 'env=qa'
            $result | Should -Contain 'owner=team-a'
            $result | Should -Contain 'mig-role=disk'
        }
        It 'skips tags whose name or value would break argument passing' {
            $source = [pscustomobject]@{ ok = 'yes'; bad = 'a&b' }
            $result = Get-TagArgs $source @{}
            $result | Should -Contain 'ok=yes'
            $result | Should -Not -Contain 'bad=a&b'
            ($script:LogLines -join "`n") | Should -Match "Skipping tag 'bad'"
        }
        It 'works without source tags' {
            $result = Get-TagArgs $null @{ 'mig-role' = 'source' }
            @($result).Count | Should -Be 1
            $result | Should -Contain 'mig-role=source'
        }
    }
}

Describe 'Parameter validation (child process, no Azure calls)' {
    It 'rejects -NoShutdown without -Cutover' {
        $r = Invoke-ScriptProcess @('-NoShutdown')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'can only be used together with -Cutover'
    }

    It 'rejects -WaitForOsShutdown without -Cutover' {
        $r = Invoke-ScriptProcess @('-WaitForOsShutdown')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'can only be used together with -Cutover'
    }

    It 'rejects -WaitForOsShutdown together with -NoShutdown' {
        $r = Invoke-ScriptProcess @('-Cutover', '-WaitForOsShutdown', '-NoShutdown')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'cannot be combined'
    }

    It 'rejects -SourceShutdownTimeoutSeconds without -WaitForOsShutdown' {
        $r = Invoke-ScriptProcess @('-Cutover', '-SourceShutdownTimeoutSeconds', '30')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'only be used together with -WaitForOsShutdown'
    }

    It 'rejects a shutdown timeout below the minimum' {
        $r = Invoke-ScriptProcess @('-Cutover', '-WaitForOsShutdown', '-SourceShutdownTimeoutSeconds', '5')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'SourceShutdownTimeoutSeconds'
    }

    It 'rejects an invalid availability zone' {
        $r = Invoke-ScriptProcess @('-TargetZone', '4')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'TargetZone'
    }

    It 'rejects -Cutover together with -CleanupSnapshots' {
        $r = Invoke-ScriptProcess @('-Cutover', '-CleanupSnapshots')
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'Parameter set cannot be resolved'
    }
}

Describe 'Repository hygiene' {
    BeforeAll {
        $script:TextFiles = Get-ChildItem $script:RepoRoot -Recurse -File -Include '*.ps1', '*.md', '*.json', '.gitignore' |
        Where-Object { $_.FullName -notmatch '[\\/](\.git|logs|TestResults)[\\/]' }
    }

    It 'contains no GUIDs other than the all-zero placeholders' {
        foreach ($file in $script:TextFiles) {
            $guids = Select-String -Path $file.FullName -Pattern '\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b' -AllMatches |
            ForEach-Object { $_.Matches.Value } |
            Where-Object { $_ -notmatch '^0{8}-0{4}-0{4}-0{4}-0{11}[0-9]$' }
            @($guids).Count | Should -Be 0 -Because "$($file.Name) should only use placeholder GUIDs"
        }
    }

    It 'contains no e-mail addresses' {
        foreach ($file in $script:TextFiles) {
            $mails = Select-String -Path $file.FullName -Pattern '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' -AllMatches |
            ForEach-Object { $_.Matches.Value }
            @($mails).Count | Should -Be 0 -Because $file.Name
        }
    }
}
