#Requires -Version 5.1
<#
.SYNOPSIS
    Migrates an Azure VM to another region using incremental snapshots (Azure CLI based).

.DESCRIPTION
    Works with any VM, any number of data disks and any region pair. The VM is discovered
    dynamically; all target names/IDs are passed as parameters, so the same script is used for QA and PROD.

    Three modes (mutually exclusive):

      (default)          SYNC     Creates incremental snapshots of every disk in the source region, copies them
                                  to the target region (--copy-start) and waits for the copy to finish.
                                  The source VM keeps running. Run it as often as you like; every run after
                                  the first one only transfers the delta.
      -Cutover           CUTOVER  Deallocates the source VM, takes + copies the final delta, creates the target
                                  disks, NICs and VM (attach existing disks). The source VM is NOT deleted.
                                  Add -NoShutdown to leave the source VM running (see the warning below).
                                  Add -WaitForOsShutdown to keep the source allocated: you shut the OS down,
                                  the script waits for 'VM stopped' and never deallocates.
      -CleanupSnapshots  CLEANUP  Deletes only the temporary snapshots created by this script for this migration
                                  (source and target side). Nothing else is ever deleted.

    Use -WhatIf for a dry run: all read-only checks run against Azure, every mutating az command is only printed.

    Scope: VM + disks + NICs. NSG / public IP / subnet / disk encryption set must already exist in the target
    and are passed as IDs. Extensions, user-assigned identities, availability sets, backup, auto-shutdown and
    ASR are NOT recreated (they are listed in the preflight report).

.PARAMETER WaitForOsShutdown
    Only with -Cutover. For sources that must stay allocated (dynamic IPs and host capacity are released by a
    deallocation). The script never deallocates the source. It asks you to shut the guest OS down, polls until
    Azure reports 'VM stopped', and then takes the final snapshots from the cleanly stopped disks. The source stays
    stopped but allocated, so it keeps billing compute until you deallocate it. Cannot be combined with -NoShutdown.
    If the source is already stopped the script continues at once. If it is already deallocated the script warns
    (resources are already released) and continues.

.PARAMETER SourceShutdownTimeoutSeconds
    Only with -WaitForOsShutdown. How long to wait for the source to reach 'VM stopped' (default 120). On timeout
    the script stops before it creates any snapshot, disk, NIC or VM.

.PARAMETER NoShutdown
    Only with -Cutover. Takes the final snapshots while the source VM keeps running instead of deallocating it first.
    The target VM is built from crash-consistent snapshots (as after a power loss) and does not contain writes made after
    the snapshots. The disks are snapshotted one after another, so they are not captured at the same instant.
    The target VM starts while the source is still running: two copies of the same machine (same hostname, SID, domain
    identity, scheduled jobs) are live until you stop one. Use it for stateless or tolerant workloads, or stop the
    application yourself before the final snapshot.

.PARAMETER TargetDataDiskNames
    Target data disk names ordered by LUN (lowest LUN first). Count must match the source data disk count.

.PARAMETER TargetNicNames
    Target NIC names, one per source NIC, in order: primary NIC first, then the order shown in the preflight report.

.PARAMETER TargetSubnetIds
    Full subnet resource IDs, one per NIC (same order as -TargetNicNames). The subnet must be in -TargetLocation.

.PARAMETER TargetNsgIds
    Optional. One per NIC, same order. Use '' to skip a NIC.

.PARAMETER TargetPublicIpIds
    Optional. One per NIC, same order. Use '' to skip a NIC.

.PARAMETER TargetPrivateIps
    Optional static private IPs, one per NIC. Use '' for dynamic allocation.

.PARAMETER TargetZone
    Optional availability zone (1, 2 or 3). Omit for a regional (non-zonal) VM.

.PARAMETER SnapshotResourceGroup
    Resource group (in the source subscription/region) that holds the temporary source snapshots.
    Defaults to -SourceResourceGroup. Keep it constant between runs so snapshots stay an incremental chain.

.EXAMPLE
    # 1) Initial copy (repeat to sync deltas while the VM keeps running)
    $common = @{
        SourceResourceGroup = 'rg-app-prod-westeurope-001'
        SourceVmName        = 'vm-app-prod-weu-001'
        TargetResourceGroup = 'rg-app-prod-germanywestcentral-001'
        TargetLocation      = 'germanywestcentral'
        TargetVmName        = 'vm-app-prod-gwc-001'
        TargetZone          = '1'
        TargetOsDiskName    = 'vm-app-prod-gwc-001_OsDisk'
        TargetDataDiskNames = @('disk-app-prod-gwc-001')
        TargetNicNames      = @('nic-app-prod-gwc-001')
        TargetSubnetIds     = @('/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>')
    }
    .\Migrate-VmCrossRegion.ps1 @common -WhatIf      # dry run
    .\Migrate-VmCrossRegion.ps1 @common              # sync
    # 2) Cutover (downtime starts here)
    .\Migrate-VmCrossRegion.ps1 @common -Cutover
    # 3) After validating the target VM
    .\Migrate-VmCrossRegion.ps1 @common -CleanupSnapshots
#>
[CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Sync')]
param(
    [Parameter(Mandatory)][string]$SourceResourceGroup,
    [Parameter(Mandatory)][string]$SourceVmName,
    [string]$SourceSubscriptionId,

    [Parameter(Mandatory)][string]$TargetResourceGroup,
    [Parameter(Mandatory)][string]$TargetLocation,
    [Parameter(Mandatory)][string]$TargetVmName,
    [string]$TargetSubscriptionId,
    [ValidateSet('1', '2', '3')][string]$TargetZone,
    [string]$TargetVmSize,

    [string]$TargetOsDiskName,
    [string[]]$TargetDataDiskNames = @(),
    [string]$TargetDiskEncryptionSetId,

    [string[]]$TargetNicNames = @(),
    [string[]]$TargetSubnetIds = @(),
    [string[]]$TargetNsgIds = @(),
    [string[]]$TargetPublicIpIds = @(),
    [string[]]$TargetPrivateIps = @(),

    [string]$SnapshotResourceGroup,

    [Parameter(ParameterSetName = 'Cutover')][switch]$Cutover,
    [Parameter(ParameterSetName = 'Cutover')][switch]$NoShutdown,
    [Parameter(ParameterSetName = 'Cutover')][switch]$WaitForOsShutdown,
    [Parameter(ParameterSetName = 'Cutover')][ValidateRange(10, 86400)][int]$SourceShutdownTimeoutSeconds = 120,
    [Parameter(ParameterSetName = 'Cleanup')][switch]$CleanupSnapshots,

    [switch]$Force,
    [switch]$SkipSkuCheck,
    [ValidateRange(1, 4320)][int]$CopyTimeoutMinutes = 720,
    [ValidateRange(5, 600)][int]$PollSeconds = 30,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0

# -WhatIf is handled by the script itself (mutating az calls are only printed); keep internal cmdlets (logging, temp files) working
$script:DryRun = [bool]$WhatIfPreference
$WhatIfPreference = $false
if ($NoShutdown -and -not $Cutover) { throw '-NoShutdown can only be used together with -Cutover.' }
if ($WaitForOsShutdown -and -not $Cutover) { throw '-WaitForOsShutdown can only be used together with -Cutover.' }
if ($WaitForOsShutdown -and $NoShutdown) { throw '-WaitForOsShutdown and -NoShutdown cannot be combined: one waits for the source to stop, the other snapshots it while it runs.' }
if ($PSBoundParameters.ContainsKey('SourceShutdownTimeoutSeconds') -and -not $WaitForOsShutdown) { throw '-SourceShutdownTimeoutSeconds can only be used together with -WaitForOsShutdown.' }
$Mode = if ($Cutover) { 'Cutover' } elseif ($CleanupSnapshots) { 'Cleanup' } else { 'Sync' }
$script:LiveCutover = $false
$script:SourceStopped = $false
$script:SourcePowerAtSnapshot = ''
$script:SnapshotWindowUtc = ''
$Stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')

if (-not $LogPath) {
    $logDir = Join-Path $PSScriptRoot 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
    $LogPath = Join-Path $logDir ("Migrate-{0}-{1}-{2}.log" -f $TargetVmName, $Mode, $Stamp)
}

#region helpers
function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR', 'OK', 'WHATIF', 'STEP')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = switch ($Level) { 'WARN' { 'Yellow' } 'ERROR' { 'Red' } 'OK' { 'Green' } 'WHATIF' { 'Cyan' } 'STEP' { 'Magenta' } default { 'Gray' } }
    Write-Host $line -ForegroundColor $color
    Add-Content -LiteralPath $LogPath -Value $line
}

function Invoke-Az {
    param(
        [Parameter(Mandatory, Position = 0)][string[]]$AzArgs,
        [switch]$Mutating,
        [switch]$AllowFail,
        [int]$Retries = 2
    )
    $display = 'az ' + (($AzArgs | ForEach-Object { if ($_ -match '\s') { "'$_'" } else { $_ } }) -join ' ')
    if ($Mutating -and $script:DryRun) {
        Write-Log $display 'WHATIF'
        return $null
    }
    $all = @($AzArgs) + @('--only-show-errors', '-o', 'json')
    $attempt = 0
    while ($true) {
        $attempt++
        $errFile = [System.IO.Path]::GetTempFileName()
        try {
            $out = & az @all 2>$errFile
            $code = $LASTEXITCODE
            $err = [string](Get-Content -Raw -LiteralPath $errFile -ErrorAction SilentlyContinue)
        }
        finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }

        if ($code -eq 0) { break }
        $transient = $err -match 'timed out|Timeout|TooManyRequests|ServerBusy|InternalServerError|Connection (reset|aborted)|\b(429|502|503)\b'
        if ($transient -and $attempt -le $Retries) {
            Write-Log "Transient error, retrying ($attempt/$Retries): $($err.Trim())" 'WARN'
            Start-Sleep -Seconds (15 * $attempt)
            continue
        }
        if ($AllowFail) { return $null }
        throw "Command failed (exit $code): $display`n$($err.Trim())"
    }
    $text = (@($out) -join "`n").Trim()
    if (-not $text) { return $null }
    return (ConvertFrom-Json -InputObject $text)
}

function Confirm-Action {
    param([string]$Message)
    if ($Force -or $script:DryRun) { return $true }
    return ((Read-Host "$Message [y/N]") -match '^(y|yes)$')
}

function Normalize-Location([string]$Location) { return ($Location -replace '\s', '').ToLowerInvariant() }

# Power states in which nothing writes to the disks. Anything else (running, starting, stopping) counts as live.
function Test-PowerStateQuiescent([string]$State) { return ($State -in @('VM stopped', 'VM deallocated')) }

function Get-SourcePowerState {
    $iv = Invoke-Az @('vm', 'get-instance-view', '-g', $SourceResourceGroup, '-n', $SourceVmName, '--subscription', $script:SrcSub)
    $ps = @($iv.instanceView.statuses) | Where-Object { $_.code -like 'PowerState/*' } | Select-Object -First 1
    if ($ps) { return [string]$ps.displayStatus }
    return 'unknown'
}

function Get-Indexed {
    param([string[]]$Values, [int]$Index)
    if ($null -eq $Values -or $Values.Count -le $Index) { return $null }
    $v = $Values[$Index]
    if ([string]::IsNullOrWhiteSpace($v)) { return $null }
    return $v
}

function Split-ResourceId {
    param([string]$Id)
    if ($Id -match '(?i)^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/[^/]+/[^/]+/([^/]+)') {
        return [pscustomobject]@{ Subscription = $Matches[1]; ResourceGroup = $Matches[2]; Name = $Matches[3] }
    }
    throw "Not a valid resource ID: $Id"
}

function Get-TagArgs {
    param($SourceTags, [hashtable]$Extra)
    $pairs = New-Object System.Collections.Generic.List[string]
    if ($SourceTags) {
        foreach ($p in $SourceTags.PSObject.Properties) {
            $value = [string]$p.Value
            # characters that break argument passing through az.cmd
            if (($p.Name + $value) -match '[&|<>^%"]') { Write-Log "Skipping tag '$($p.Name)' (unsupported characters)." 'WARN'; continue }
            $pairs.Add(('{0}={1}' -f $p.Name, $value))
        }
    }
    foreach ($k in $Extra.Keys) { $pairs.Add(('{0}={1}' -f $k, $Extra[$k])) }
    return , @($pairs)
}

function Get-SnapshotName {
    param([string]$DiskName)
    $maxBase = 80 - 'mig-'.Length - 1 - $Stamp.Length
    $base = if ($DiskName.Length -gt $maxBase) { $DiskName.Substring(0, $maxBase) } else { $DiskName }
    return "mig-$base-$Stamp"
}

function Get-SnapshotId {
    param([string]$Subscription, [string]$ResourceGroup, [string]$Name)
    return "/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.Compute/snapshots/$Name"
}

function Get-MigrationTags {
    param([string]$DiskName, [string]$Role)
    return @{
        'mig-src-vm' = $SourceVmName
        'mig-target' = $TargetVmName
        'mig-disk'   = $DiskName
        'mig-role'   = $Role
        'mig-stamp'  = $Stamp
    }
}
#endregion

#region preflight
function Initialize-Context {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI (az) not found in PATH.' }
    $acct = Invoke-Az @('account', 'show') -AllowFail
    if (-not $acct) { throw "Not logged in. Run 'az login' first." }

    $script:SrcSub = if ($SourceSubscriptionId) { $SourceSubscriptionId } else { $acct.id }
    $script:TgtSub = if ($TargetSubscriptionId) { $TargetSubscriptionId } else { $script:SrcSub }
    foreach ($s in @($script:SrcSub, $script:TgtSub) | Select-Object -Unique) {
        if (-not (Invoke-Az @('account', 'show', '--subscription', $s) -AllowFail)) { throw "Subscription '$s' is not accessible with the current login." }
    }
    $script:SnapRg = if ($SnapshotResourceGroup) { $SnapshotResourceGroup } else { $SourceResourceGroup }
    Write-Log "Mode=$Mode DryRun=$($script:DryRun) SourceSub=$($script:SrcSub) TargetSub=$($script:TgtSub) Log=$LogPath"
}

function Get-SourceModel {
    Write-Log "Reading source VM '$SourceVmName' ..." 'STEP'
    $vm = Invoke-Az @('vm', 'show', '-d', '-g', $SourceResourceGroup, '-n', $SourceVmName, '--subscription', $script:SrcSub)
    if (-not $vm) { throw "Source VM '$SourceVmName' not found." }

    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    $osd = $vm.storageProfile.osDisk
    if (-not $osd.managedDisk) { $errors.Add('Source VM uses unmanaged disks (not supported).') }
    if ($osd.PSObject.Properties['diffDiskSettings'] -and $osd.diffDiskSettings) { $errors.Add('Ephemeral OS disks cannot be snapshotted.') }
    if ($vm.PSObject.Properties['priority'] -and $vm.priority -eq 'Spot') { $warnings.Add('Source VM is Spot; the target VM will be created as regular priority.') }

    $osDisk = Invoke-Az @('disk', 'show', '--ids', $osd.managedDisk.id)
    $dataDisks = @()
    foreach ($dd in @($vm.storageProfile.dataDisks | Sort-Object lun)) {
        $d = Invoke-Az @('disk', 'show', '--ids', $dd.managedDisk.id)
        $dataDisks += [pscustomobject]@{
            Lun = [int]$dd.lun; Caching = $dd.caching
            WriteAccelerator = [bool]($dd.PSObject.Properties['writeAcceleratorEnabled'] -and $dd.writeAcceleratorEnabled)
            Disk = $d; TargetName = $null
        }
    }
    $allDisks = @($osDisk) + @($dataDisks | ForEach-Object { $_.Disk })
    foreach ($d in $allDisks) {
        if ($d.PSObject.Properties['maxShares'] -and $d.maxShares -and $d.maxShares -gt 1) { $errors.Add("Disk '$($d.name)' is a shared disk (not supported).") }
        if ($d.PSObject.Properties['securityProfile'] -and $d.securityProfile -and $d.securityProfile.securityType -like 'ConfidentialVM*') { $errors.Add("Disk '$($d.name)' is a Confidential VM disk (not supported).") }
        if ($d.sku.name -in @('UltraSSD_LRS', 'PremiumV2_LRS')) {
            $warnings.Add("Disk '$($d.name)' is $($d.sku.name): cross-region snapshot support is limited; verify the copy succeeds.")
            if (-not $TargetZone) { $errors.Add("Disk '$($d.name)' is $($d.sku.name) and requires -TargetZone.") }
        }
        $hasDes = $d.PSObject.Properties['encryption'] -and $d.encryption -and $d.encryption.PSObject.Properties['diskEncryptionSetId'] -and $d.encryption.diskEncryptionSetId
        if ($hasDes -and -not $TargetDiskEncryptionSetId) { $errors.Add("Disk '$($d.name)' uses a disk encryption set; supply -TargetDiskEncryptionSetId (set must be in the target region).") }
    }

    # Parameter / source layout consistency
    if (-not $TargetOsDiskName) { $errors.Add('-TargetOsDiskName is required.') }
    if ($TargetDataDiskNames.Count -ne $dataDisks.Count) { $errors.Add("-TargetDataDiskNames has $($TargetDataDiskNames.Count) entries but source has $($dataDisks.Count) data disk(s) (LUNs: $((@($dataDisks | ForEach-Object { $_.Lun })) -join ','))") }
    else { for ($i = 0; $i -lt $dataDisks.Count; $i++) { $dataDisks[$i].TargetName = $TargetDataDiskNames[$i] } }

    # NICs, primary first
    $nicRefs = @($vm.networkProfile.networkInterfaces)
    $nics = @()
    foreach ($ref in $nicRefs) {
        $n = Invoke-Az @('network', 'nic', 'show', '--ids', $ref.id)
        $isPrimary = [bool]($n.PSObject.Properties['primary'] -and $n.primary)
        if ($ref.PSObject.Properties['primary'] -and $ref.primary) { $isPrimary = $true }
        $nics += [pscustomobject]@{ Nic = $n; Primary = $isPrimary }
    }
    $nics = @($nics | Sort-Object { -not $_.Primary })
    # NIC/subnet details are only needed to build the VM, so a plain sync does not require them
    if ($Mode -eq 'Cutover') {
        if ($TargetNicNames.Count -ne $nics.Count) { $errors.Add("-TargetNicNames has $($TargetNicNames.Count) entries but source VM has $($nics.Count) NIC(s).") }
        if ($TargetSubnetIds.Count -ne $nics.Count) { $errors.Add("-TargetSubnetIds has $($TargetSubnetIds.Count) entries but source VM has $($nics.Count) NIC(s).") }
    }
    else {
        if ($TargetNicNames.Count -gt 0 -and $TargetNicNames.Count -ne $nics.Count) { $errors.Add("-TargetNicNames has $($TargetNicNames.Count) entries but source VM has $($nics.Count) NIC(s).") }
        if ($TargetSubnetIds.Count -gt 0 -and $TargetSubnetIds.Count -ne $nics.Count) { $errors.Add("-TargetSubnetIds has $($TargetSubnetIds.Count) entries but source VM has $($nics.Count) NIC(s).") }
    }
    foreach ($pair in @(@('TargetNsgIds', $TargetNsgIds), @('TargetPublicIpIds', $TargetPublicIpIds), @('TargetPrivateIps', $TargetPrivateIps))) {
        if ($pair[1].Count -gt 0 -and $pair[1].Count -ne $nics.Count) { $errors.Add("-$($pair[0]) must be empty or have one entry per NIC ($($nics.Count)).") }
    }

    # Informational: things that are not migrated
    $ext = @(Invoke-Az @('vm', 'extension', 'list', '-g', $SourceResourceGroup, '--vm-name', $SourceVmName, '--subscription', $script:SrcSub) -AllowFail)
    if ($ext.Count -gt 0 -and $ext[0]) { $warnings.Add("Extensions NOT migrated: $((@($ext | ForEach-Object { $_.name })) -join ', ')") }
    if ($vm.identity) { $warnings.Add("Managed identity ($($vm.identity.type)) NOT migrated.") }
    if ($vm.availabilitySet) { $warnings.Add("Source availability set '$((Split-ResourceId $vm.availabilitySet.id).Name)' NOT recreated (use -TargetZone).") }
    $warnings.Add('Backup, auto-shutdown, maintenance configuration assignments and ASR replication are NOT migrated.')
    if ($osDisk.PSObject.Properties['securityProfile'] -and $osDisk.securityProfile -and $osDisk.securityProfile.securityType -eq 'TrustedLaunch') {
        $warnings.Add('Trusted Launch: vTPM state does not travel with the disk; BitLocker/vTPM-bound secrets may need recovery.')
    }

    return [pscustomobject]@{
        Vm = $vm; OsDisk = $osDisk; DataDisks = $dataDisks; Nics = $nics
        Errors = $errors; Warnings = $warnings
        Size = if ($TargetVmSize) { $TargetVmSize } else { $vm.hardwareProfile.vmSize }
        OsType = $osd.osType
    }
}

function Test-TargetEnvironment {
    param($Model)
    $errors = $Model.Errors; $warnings = $Model.Warnings
    $tloc = Normalize-Location $TargetLocation

    Write-Log 'Checking target environment ...' 'STEP'
    $rg = Invoke-Az @('group', 'show', '-n', $TargetResourceGroup, '--subscription', $script:TgtSub) -AllowFail
    if (-not $rg) { $errors.Add("Target resource group '$TargetResourceGroup' does not exist.") }
    elseif ((Normalize-Location $rg.location) -ne $tloc) { $warnings.Add("Target RG is in '$($rg.location)', not '$TargetLocation' (allowed, resources still go to $TargetLocation).") }
    if ((Normalize-Location $Model.Vm.location) -eq $tloc) { $errors.Add('Target location equals the source location.') }

    # Target resource name collisions (resources created by this script are reusable)
    $existingVm = Invoke-Az @('vm', 'show', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--subscription', $script:TgtSub) -AllowFail
    if ($existingVm -and $Mode -ne 'Cleanup') { $errors.Add("Target VM '$TargetVmName' already exists.") }
    $script:TargetVmExists = [bool]$existingVm

    # A live (not deallocated) source keeps writing, so target disks left by an earlier attempt are stale.
    # Disks built from a live snapshot are also stale for a later cutover that deallocates the source first.
    $liveCutover = ($Mode -eq 'Cutover' -and $NoShutdown -and -not (Test-PowerStateQuiescent ([string]$Model.Vm.powerState)))
    $diskNames = @($TargetOsDiskName) + @($TargetDataDiskNames)
    foreach ($n in $diskNames | Where-Object { $_ }) {
        $d = Invoke-Az @('disk', 'show', '-g', $TargetResourceGroup, '-n', $n, '--subscription', $script:TgtSub) -AllowFail
        if (-not $d) { continue }
        if (-not (Test-CreatedByScript $d)) { $errors.Add("Target disk '$n' already exists and was not created by this script."); continue }
        if ($Mode -ne 'Cutover') { continue }
        $builtLive = $d.PSObject.Properties['tags'] -and $d.tags -and $d.tags.PSObject.Properties['mig-src-power'] -and $d.tags.'mig-src-power' -eq 'live'
        if ($liveCutover) { $errors.Add("Target disk '$n' exists from an earlier attempt and the source VM is still running, so its data is stale. Delete the disk or use another name.") }
        elseif ($builtLive) { $errors.Add("Target disk '$n' was built from a snapshot of the running source VM. Delete it so it is rebuilt from the final snapshot.") }
    }
    if ($liveCutover) {
        $warnings.Add('-NoShutdown: the source VM keeps running. The target is built from crash-consistent snapshots and misses writes made after them.')
        $warnings.Add('-NoShutdown: disks are snapshotted one after another, so multi-disk volumes (spanned or striped, databases with separate log disks) can be inconsistent.')
        $warnings.Add('-NoShutdown: the target VM starts while the source runs. Two live copies of the same machine (hostname, SID, domain account, scheduled jobs) must not both serve users.')
    }
    if ($Mode -eq 'Cutover' -and $WaitForOsShutdown) {
        $state = [string]$Model.Vm.powerState
        $warnings.Add("-WaitForOsShutdown: the source VM is never deallocated. Shut the guest OS down when the script asks (current state: '$state').")
        if ($state -eq 'VM deallocated') { $warnings.Add('-WaitForOsShutdown: the source is already deallocated, so its dynamic IPs and host capacity are already released. The script continues.') }
    }
    foreach ($n in @($TargetNicNames) | Where-Object { $_ }) {
        $x = Invoke-Az @('network', 'nic', 'show', '-g', $TargetResourceGroup, '-n', $n, '--subscription', $script:TgtSub) -AllowFail
        if ($x -and -not (Test-CreatedByScript $x)) { $errors.Add("Target NIC '$n' already exists and was not created by this script.") }
    }

    # Network references
    foreach ($sid in @($TargetSubnetIds) | Where-Object { $_ }) {
        if ($sid -notmatch '(?i)^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.Network/virtualNetworks/([^/]+)/subnets/([^/]+)$') { $errors.Add("Invalid subnet ID: $sid"); continue }
        $vSub = $Matches[1]; $vRg = $Matches[2]; $vName = $Matches[3]; $sName = $Matches[4]
        $vnet = Invoke-Az @('network', 'vnet', 'show', '-g', $vRg, '-n', $vName, '--subscription', $vSub) -AllowFail
        if (-not $vnet) { $warnings.Add("Could not read VNet '$vName' (not found or no permission); subnet region/existence NOT verified."); continue }
        if ((Normalize-Location $vnet.location) -ne $tloc) { $errors.Add("VNet '$($vnet.name)' is in '$($vnet.location)', not '$TargetLocation'.") }
        if (-not (@($vnet.subnets) | Where-Object { $_.name -eq $sName })) { $errors.Add("Subnet '$sName' not found in VNet '$($vnet.name)'.") }
    }
    foreach ($id in @($TargetNsgIds) | Where-Object { $_ }) {
        $x = Invoke-Az @('network', 'nsg', 'show', '--ids', $id) -AllowFail
        if (-not $x) { $errors.Add("NSG not found: $id") } elseif ((Normalize-Location $x.location) -ne $tloc) { $errors.Add("NSG '$($x.name)' is in '$($x.location)', not '$TargetLocation'.") }
    }
    foreach ($id in @($TargetPublicIpIds) | Where-Object { $_ }) {
        $x = Invoke-Az @('network', 'public-ip', 'show', '--ids', $id) -AllowFail
        if (-not $x) { $errors.Add("Public IP not found: $id") }
        else {
            if ((Normalize-Location $x.location) -ne $tloc) { $errors.Add("Public IP '$($x.name)' is in '$($x.location)', not '$TargetLocation'.") }
            if ($x.PSObject.Properties['ipConfiguration'] -and $x.ipConfiguration) { $warnings.Add("Public IP '$($x.name)' is already associated with a NIC (ok only on cutover resume).") }
        }
    }
    if ($TargetDiskEncryptionSetId) {
        $des = Invoke-Az @('disk-encryption-set', 'show', '--ids', $TargetDiskEncryptionSetId) -AllowFail
        if (-not $des) { $errors.Add("Disk encryption set not found: $TargetDiskEncryptionSetId") }
        elseif ((Normalize-Location $des.location) -ne $tloc) { $errors.Add("Disk encryption set is in '$($des.location)', not '$TargetLocation'.") }
    }

    # VM size / zone / quota
    if (-not $SkipSkuCheck) {
        Write-Log "Checking VM size '$($Model.Size)' availability and quota in $TargetLocation (can take a minute) ..."
        $skus = @(Invoke-Az @('vm', 'list-skus', '-l', $TargetLocation, '--size', $Model.Size, '--resource-type', 'virtualMachines', '--subscription', $script:TgtSub) -AllowFail)
        $sku = $skus | Where-Object { $_ -and $_.name -eq $Model.Size } | Select-Object -First 1
        if (-not $sku) { $errors.Add("VM size '$($Model.Size)' not offered in $TargetLocation.") }
        else {
            $zones = @($sku.locationInfo | ForEach-Object { $_.zones } | ForEach-Object { $_ })
            if ($TargetZone -and ($zones -notcontains $TargetZone)) { $errors.Add("VM size '$($Model.Size)' is not available in zone $TargetZone (zones: $($zones -join ','))") }
            foreach ($r in @($sku.restrictions)) {
                if (-not $r) { continue }
                $blocked = ($r.type -eq 'Location') -or ($r.type -eq 'Zone' -and $TargetZone -and (@($r.restrictionInfo.zones) -contains $TargetZone))
                if ($blocked) { $errors.Add("VM size '$($Model.Size)' is restricted for this subscription ($($r.reasonCode)).") }
            }
            $vcpus = [int](@($sku.capabilities) | Where-Object { $_.name -eq 'vCPUs' } | Select-Object -First 1).value
            $usage = @(Invoke-Az @('vm', 'list-usage', '-l', $TargetLocation, '--subscription', $script:TgtSub) -AllowFail)
            foreach ($u in $usage) {
                if (-not $u) { continue }
                if ($u.name.value -in @($sku.family, 'cores') -and ([int]$u.limit - [int]$u.currentValue) -lt $vcpus) {
                    $errors.Add("Insufficient quota '$($u.name.localizedValue)': need $vcpus vCPU, free $([int]$u.limit - [int]$u.currentValue).")
                }
            }
        }
    }
    $eah = Invoke-Az @('feature', 'show', '--namespace', 'Microsoft.Compute', '--name', 'EncryptionAtHost', '--subscription', $script:TgtSub) -AllowFail
    if ($Model.Vm.PSObject.Properties['securityProfile'] -and $Model.Vm.securityProfile -and $Model.Vm.securityProfile.encryptionAtHost -and (-not $eah -or $eah.properties.state -ne 'Registered')) {
        $warnings.Add('Source uses encryption at host but the EncryptionAtHost feature does not appear registered in the target subscription.')
    }
}

function Test-CreatedByScript {
    param($Resource)
    return [bool]($Resource.PSObject.Properties['tags'] -and $Resource.tags -and $Resource.tags.PSObject.Properties['mig-target'] -and $Resource.tags.'mig-target' -eq $TargetVmName)
}

function Show-Preflight {
    param($Model)
    Write-Log '--- Source layout ---' 'STEP'
    Write-Log ("VM: {0}  size={1}  os={2}  power={3}  zone={4}" -f $Model.Vm.name, $Model.Vm.hardwareProfile.vmSize, $Model.OsType, $Model.Vm.powerState, $(if ($Model.Vm.zones) { $Model.Vm.zones -join ',' } else { 'none' }))
    Write-Log ("OS disk : {0} ({1} GB, {2}) -> {3}" -f $Model.OsDisk.name, $Model.OsDisk.diskSizeGB, $Model.OsDisk.sku.name, $TargetOsDiskName)
    foreach ($d in $Model.DataDisks) { Write-Log ("LUN {0}   : {1} ({2} GB, {3}, cache={4}) -> {5}" -f $d.Lun, $d.Disk.name, $d.Disk.diskSizeGB, $d.Disk.sku.name, $d.Caching, $d.TargetName) }
    for ($i = 0; $i -lt $Model.Nics.Count; $i++) {
        $n = $Model.Nics[$i]
        Write-Log ("NIC {0}   : {1} primary={2} ip={3} -> {4}" -f $i, $n.Nic.name, $n.Primary, $n.Nic.ipConfigurations[0].privateIPAddress, (Get-Indexed $TargetNicNames $i))
    }
    foreach ($w in $Model.Warnings) { Write-Log $w 'WARN' }
    foreach ($e in $Model.Errors) { Write-Log $e 'ERROR' }
    if ($Model.Errors.Count -gt 0) { throw "Preflight failed with $($Model.Errors.Count) error(s). See log: $LogPath" }
    Write-Log 'Preflight passed.' 'OK'
}
#endregion

#region sync
function Start-DiskSync {
    param($Model)
    $items = @()
    $diskSpecs = @([pscustomobject]@{ Source = $Model.OsDisk; TargetName = $TargetOsDiskName }) +
    @($Model.DataDisks | ForEach-Object { [pscustomobject]@{ Source = $_.Disk; TargetName = $_.TargetName } })

    # 1) Source snapshots back-to-back to keep the disks as close in time as possible
    Write-Log "Creating incremental snapshots in the source region (stamp $Stamp) ..." 'STEP'
    $snapFirstUtc = (Get-Date).ToUniversalTime()
    foreach ($s in $diskSpecs) {
        $name = Get-SnapshotName $s.TargetName
        $tags = Get-TagArgs $null (Get-MigrationTags $s.TargetName 'source')
        Invoke-Az (@('snapshot', 'create', '-g', $script:SnapRg, '-n', $name, '--source', $s.Source.id, '--incremental', 'true',
                '-l', $Model.Vm.location, '--subscription', $script:SrcSub, '--tags') + $tags) -Mutating | Out-Null
        $items += [pscustomobject]@{
            DiskName = $s.TargetName; SnapName = $name
            SrcSnapId = Get-SnapshotId $script:SrcSub $script:SnapRg $name
            TgtSnapId = Get-SnapshotId $script:TgtSub $TargetResourceGroup $name
        }
    }

    # 2) Cross-region copy (delta against the previous copy of the same disk)
    # The run stamp is the script start time, so log when the snapshots were really taken (the data cut-off)
    $script:SnapshotWindowUtc = '{0:HH:mm:ss} to {1:HH:mm:ss} UTC' -f $snapFirstUtc, (Get-Date).ToUniversalTime()
    if (-not $script:DryRun) { Write-Log "Source snapshots were taken between $($script:SnapshotWindowUtc). That is the data cut-off." }
    Write-Log "Starting cross-region copy to $TargetLocation ..." 'STEP'
    foreach ($i in $items) {
        $tags = Get-TagArgs $null (Get-MigrationTags $i.DiskName 'target')
        Invoke-Az (@('snapshot', 'create', '-g', $TargetResourceGroup, '-n', $i.SnapName, '--source', $i.SrcSnapId, '--incremental', 'true',
                '--copy-start', 'true', '-l', $TargetLocation, '--subscription', $script:TgtSub, '--tags') + $tags) -Mutating | Out-Null
    }
    return , $items
}

function Wait-SnapshotCopy {
    param($Items)
    if ($script:DryRun) { Write-Log '[WhatIf] Would wait for all snapshot copies to reach 100%.' 'WHATIF'; return }
    $deadline = (Get-Date).AddMinutes($CopyTimeoutMinutes)
    $pending = @($Items)
    while ($pending.Count -gt 0) {
        $still = @()
        foreach ($i in $pending) {
            $s = Invoke-Az @('snapshot', 'show', '-g', $TargetResourceGroup, '-n', $i.SnapName, '--subscription', $script:TgtSub)
            if ($s.provisioningState -eq 'Failed') { throw "Snapshot copy failed for '$($i.SnapName)'." }
            $pct = if ($s.PSObject.Properties['completionPercent'] -and $null -ne $s.completionPercent) { [double]$s.completionPercent } else { $null }
            if ($null -eq $pct -and $s.provisioningState -eq 'Succeeded') { $pct = 100 }
            Write-Log ("Copy {0}: {1}%" -f $i.DiskName, $(if ($null -eq $pct) { '?' } else { [math]::Round($pct, 1) }))
            if ($null -eq $pct -or $pct -lt 100) { $still += $i }
        }
        $pending = $still
        if ($pending.Count -gt 0) {
            if ((Get-Date) -gt $deadline) { throw "Timed out after $CopyTimeoutMinutes min waiting for: $((@($pending | ForEach-Object { $_.DiskName })) -join ', '). Re-run to continue (copy keeps running in Azure)." }
            Start-Sleep -Seconds $PollSeconds
        }
    }
    Write-Log 'All snapshot copies completed.' 'OK'
}
#endregion

#region cutover
# Waits for the operator to shut the guest OS down. Never deallocates: the VM must stay allocated ('VM stopped')
# so the source region keeps its IPs and host capacity. Returns the power state the snapshots are taken in.
function Wait-SourceOsShutdown {
    $state = Get-SourcePowerState
    Write-Log "Source VM power state: '$state'."
    if ($state -eq 'VM stopped') { Write-Log 'Source VM is already stopped (still allocated).' 'OK'; return $state }
    if ($state -eq 'VM deallocated') {
        Write-Log 'Source VM is already deallocated: its dynamic IPs and host capacity are released. Continuing.' 'WARN'
        return $state
    }
    if ($script:DryRun) {
        Write-Log "[WhatIf] Would ask you to shut the guest OS down and wait up to $SourceShutdownTimeoutSeconds s for 'VM stopped'. The VM is never deallocated." 'WHATIF'
        return $state
    }
    if ($state -ne 'VM stopping') {
        Write-Log "Shut the guest OS of '$SourceVmName' down NOW (for example shutdown /s /t 0). Do not use 'az vm stop', 'az vm deallocate' or the portal Stop button." 'WARN'
        if (-not (Confirm-Action "Is the application stopped and are you ready to shut the OS down within $SourceShutdownTimeoutSeconds s?")) { throw 'Cutover cancelled by user.' }
    }
    Write-Log "Waiting up to $SourceShutdownTimeoutSeconds s for the source to report 'VM stopped' ..."
    $deadline = (Get-Date).AddSeconds($SourceShutdownTimeoutSeconds)
    while ($true) {
        Start-Sleep -Seconds 10
        $state = Get-SourcePowerState
        Write-Log "Source VM power state: '$state'."
        if ($state -eq 'VM stopped') { Write-Log 'Source VM stopped (still allocated).' 'OK'; return $state }
        if ($state -eq 'VM deallocated' -or $state -eq 'VM deallocating') {
            throw "The source VM was deallocated (state '$state') while waiting. Resources in the source region are being released. Start it again with 'az vm start' if you need them, then rerun."
        }
        if ((Get-Date) -gt $deadline) {
            throw "Timed out after $SourceShutdownTimeoutSeconds s: the source VM is still '$state'. Nothing was created. Shut the OS down and rerun, or raise -SourceShutdownTimeoutSeconds."
        }
    }
}

function Stop-SourceVm {
    param($Model)
    $state = [string]$Model.Vm.powerState
    if ($state -eq 'VM deallocated') { Write-Log 'Source VM already deallocated.'; return }
    if ($state -eq 'VM stopped') {
        Write-Log "Source VM is stopped but still allocated. Continuing will DEALLOCATE it and release its dynamic IPs and host capacity in the source region. To keep them, cancel and rerun with -WaitForOsShutdown." 'WARN'
    }
    Write-Log "Source VM power state: '$state'. It must be deallocated for the final sync (downtime starts)." 'WARN'
    if (-not (Confirm-Action "Deallocate source VM '$SourceVmName' now?")) { throw 'Cutover cancelled by user.' }
    Invoke-Az @('vm', 'deallocate', '-g', $SourceResourceGroup, '-n', $SourceVmName, '--subscription', $script:SrcSub) -Mutating | Out-Null
    if (-not $script:DryRun) { Write-Log 'Source VM deallocated.' 'OK' }
}

function New-TargetDisks {
    param($Model, $Items)
    $created = @{}
    $specs = @([pscustomobject]@{ Source = $Model.OsDisk; TargetName = $TargetOsDiskName; IsOs = $true }) +
    @($Model.DataDisks | ForEach-Object { [pscustomobject]@{ Source = $_.Disk; TargetName = $_.TargetName; IsOs = $false } })

    Write-Log 'Creating target managed disks from the final snapshots ...' 'STEP'
    foreach ($s in $specs) {
        $snap = $Items | Where-Object { $_.DiskName -eq $s.TargetName } | Select-Object -First 1
        $diskId = "/subscriptions/$($script:TgtSub)/resourceGroups/$TargetResourceGroup/providers/Microsoft.Compute/disks/$($s.TargetName)"
        $created[$s.TargetName] = $diskId
        $existing = Invoke-Az @('disk', 'show', '-g', $TargetResourceGroup, '-n', $s.TargetName, '--subscription', $script:TgtSub) -AllowFail
        if ($existing) { Write-Log "Disk '$($s.TargetName)' already exists (created by a previous run) - reusing." 'WARN'; continue }

        $src = $s.Source
        $a = @('disk', 'create', '-g', $TargetResourceGroup, '-n', $s.TargetName, '-l', $TargetLocation, '--subscription', $script:TgtSub,
            '--source', $snap.TgtSnapId, '--sku', $src.sku.name)
        if ($TargetZone) { $a += @('--zone', $TargetZone) }
        if ($s.IsOs) {
            # Security type (Trusted Launch) is inherited from the snapshot and is rejected on create-from-snapshot.
            # OS type and Hyper-V generation are also inherited; only pass them if the snapshot lacks them.
            $tgtSnap = Invoke-Az @('snapshot', 'show', '--ids', $snap.TgtSnapId) -AllowFail
            $snapHasOs = $tgtSnap -and $tgtSnap.PSObject.Properties['osType'] -and $tgtSnap.osType
            $snapHasGen = $tgtSnap -and $tgtSnap.PSObject.Properties['hyperVGeneration'] -and $tgtSnap.hyperVGeneration
            if (-not $snapHasOs) { $a += @('--os-type', $Model.OsType) }
            if (-not $snapHasGen -and $src.PSObject.Properties['hyperVGeneration'] -and $src.hyperVGeneration) { $a += @('--hyper-v-generation', $src.hyperVGeneration) }
        }
        if ($src.sku.name -in @('UltraSSD_LRS', 'PremiumV2_LRS')) {
            $a += @('--disk-iops-read-write', [string]$src.diskIOPSReadWrite, '--disk-mbps-read-write', [string]$src.diskMBpsReadWrite)
        }
        if ($TargetDiskEncryptionSetId) {
            $encType = if ($src.PSObject.Properties['encryption'] -and $src.encryption -and $src.encryption.type -ne 'EncryptionAtRestWithPlatformKey') { $src.encryption.type } else { 'EncryptionAtRestWithCustomerKey' }
            $a += @('--disk-encryption-set', $TargetDiskEncryptionSetId, '--encryption-type', $encType)
        }
        $a += '--tags'
        $diskTags = Get-MigrationTags $s.TargetName 'disk'
        $diskTags['mig-src-power'] = if ($script:LiveCutover) { 'live' } elseif ($script:SourceStopped) { 'stopped' } else { 'deallocated' }
        $a += Get-TagArgs $src.tags $diskTags
        Invoke-Az $a -Mutating | Out-Null
        Write-Log "Disk '$($s.TargetName)' created." 'OK'
    }
    return $created
}

function New-TargetNics {
    param($Model)
    $ids = @()
    Write-Log 'Creating target NICs ...' 'STEP'
    for ($i = 0; $i -lt $Model.Nics.Count; $i++) {
        $name = $TargetNicNames[$i]
        $src = $Model.Nics[$i].Nic
        $ids += "/subscriptions/$($script:TgtSub)/resourceGroups/$TargetResourceGroup/providers/Microsoft.Network/networkInterfaces/$name"
        $existing = Invoke-Az @('network', 'nic', 'show', '-g', $TargetResourceGroup, '-n', $name, '--subscription', $script:TgtSub) -AllowFail
        if ($existing) { Write-Log "NIC '$name' already exists (created by a previous run) - reusing." 'WARN'; continue }

        $a = @('network', 'nic', 'create', '-g', $TargetResourceGroup, '-n', $name, '-l', $TargetLocation, '--subscription', $script:TgtSub,
            '--subnet', $TargetSubnetIds[$i],
            '--accelerated-networking', ([string][bool]$src.enableAcceleratedNetworking).ToLowerInvariant())
        if ($src.PSObject.Properties['enableIPForwarding'] -and $src.enableIPForwarding) { $a += @('--ip-forwarding', 'true') }
        $nsg = Get-Indexed $TargetNsgIds $i; if ($nsg) { $a += @('--network-security-group', $nsg) }
        $pip = Get-Indexed $TargetPublicIpIds $i; if ($pip) { $a += @('--public-ip-address', $pip) }
        $ip = Get-Indexed $TargetPrivateIps $i; if ($ip) { $a += @('--private-ip-address', $ip) }
        $a += '--tags'
        $a += Get-TagArgs $src.tags (Get-MigrationTags $name 'nic')
        Invoke-Az $a -Mutating | Out-Null
        Write-Log "NIC '$name' created." 'OK'
    }
    return $ids
}

function New-TargetVm {
    param($Model, $DiskIds, $NicIds)
    Write-Log "Creating target VM '$TargetVmName' ..." 'STEP'
    $vm = $Model.Vm
    $osId = $DiskIds[$TargetOsDiskName]
    $a = @('vm', 'create', '-g', $TargetResourceGroup, '-n', $TargetVmName, '-l', $TargetLocation, '--subscription', $script:TgtSub,
        '--attach-os-disk', $osId, '--os-type', $Model.OsType, '--size', $Model.Size, '--nics') + $NicIds
    if ($TargetZone) { $a += @('--zone', $TargetZone) }
    # --os-disk-caching is rejected by 'az vm create' with an attached OS disk; it is aligned after creation below
    if ($vm.PSObject.Properties['licenseType'] -and $vm.licenseType) { $a += @('--license-type', $vm.licenseType) }
    if ($vm.PSObject.Properties['securityProfile'] -and $vm.securityProfile) {
        $sp = $vm.securityProfile
        if ($sp.PSObject.Properties['securityType'] -and $sp.securityType) {
            $a += @('--security-type', $sp.securityType)
            if ($sp.PSObject.Properties['uefiSettings'] -and $sp.uefiSettings) {
                $a += @('--enable-secure-boot', ([string][bool]$sp.uefiSettings.secureBootEnabled).ToLowerInvariant(), '--enable-vtpm', ([string][bool]$sp.uefiSettings.vTpmEnabled).ToLowerInvariant())
            }
        }
        if ($sp.PSObject.Properties['encryptionAtHost'] -and $sp.encryptionAtHost) { $a += @('--encryption-at-host', 'true') }
    }

    # Data disks: attach at creation when LUNs are 0..n-1, otherwise attach with explicit LUNs afterwards
    $contiguous = $true
    for ($i = 0; $i -lt $Model.DataDisks.Count; $i++) { if ($Model.DataDisks[$i].Lun -ne $i) { $contiguous = $false } }
    if ($Model.DataDisks.Count -gt 0 -and $contiguous) {
        $a += '--attach-data-disks'
        $a += @($Model.DataDisks | ForEach-Object { $DiskIds[$_.TargetName] })
        $a += '--data-disk-caching'
        $a += @($Model.DataDisks | ForEach-Object { '{0}={1}' -f $_.Lun, $(if ($_.Caching) { $_.Caching } else { 'None' }) })
    }
    $a += '--tags'
    $a += Get-TagArgs $vm.tags @{ 'migrated-from' = "$SourceResourceGroup-$SourceVmName"; 'mig-target' = $TargetVmName }
    Invoke-Az $a -Mutating | Out-Null

    if ($Model.DataDisks.Count -gt 0 -and -not $contiguous) {
        Write-Log 'Source data disk LUNs are not contiguous; attaching disks with explicit LUNs.' 'WARN'
        foreach ($d in $Model.DataDisks) {
            Invoke-Az @('vm', 'disk', 'attach', '-g', $TargetResourceGroup, '--vm-name', $TargetVmName, '--name', $DiskIds[$d.TargetName],
                '--lun', [string]$d.Lun, '--caching', $(if ($d.Caching) { $d.Caching } else { 'None' }), '--subscription', $script:TgtSub) -Mutating | Out-Null
        }
    }
    foreach ($d in @($Model.DataDisks | Where-Object { $_.WriteAccelerator })) {
        Invoke-Az @('vm', 'update', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--write-accelerator', ('{0}=true' -f $d.Lun), '--subscription', $script:TgtSub) -Mutating | Out-Null
    }
    if ($script:DryRun) {
        if ($vm.storageProfile.osDisk.caching) { Write-Log "[WhatIf] Would align OS disk caching to '$($vm.storageProfile.osDisk.caching)' if it differs after creation." 'WHATIF' }
        return
    }
    $new = Invoke-Az @('vm', 'show', '-d', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--subscription', $script:TgtSub)
    $wantCache = $vm.storageProfile.osDisk.caching
    if ($wantCache -and $new.storageProfile.osDisk.caching -ne $wantCache) {
        Write-Log "Setting OS disk caching to '$wantCache' (was '$($new.storageProfile.osDisk.caching)')." 'WARN'
        Invoke-Az @('vm', 'update', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--subscription', $script:TgtSub,
            '--set', "storageProfile.osDisk.caching=$wantCache") -AllowFail | Out-Null
        $new = Invoke-Az @('vm', 'show', '-d', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--subscription', $script:TgtSub)
    }
    Write-Log ("Target VM: provisioningState={0} power={1} zone={2} privateIp={3} publicIp={4}" -f $new.provisioningState, $new.powerState, $(if ($new.zones) { $new.zones -join ',' } else { 'none' }), $new.privateIps, $new.publicIps) 'OK'
    if ($new.provisioningState -ne 'Succeeded') { throw "Target VM provisioning state is '$($new.provisioningState)'." }
}
#endregion

#region cleanup
function Invoke-SnapshotCleanup {
    Write-Log 'Looking for temporary migration snapshots ...' 'STEP'
    $targets = @(
        [pscustomobject]@{ Rg = $script:SnapRg; Sub = $script:SrcSub; Side = 'source' },
        [pscustomobject]@{ Rg = $TargetResourceGroup; Sub = $script:TgtSub; Side = 'target' }
    )
    $found = @()
    foreach ($t in $targets) {
        $snaps = @(Invoke-Az @('snapshot', 'list', '-g', $t.Rg, '--subscription', $t.Sub) -AllowFail)
        foreach ($s in $snaps) {
            if (-not $s -or -not $s.PSObject.Properties['tags'] -or -not $s.tags) { continue }
            $tg = $s.tags
            if ($tg.PSObject.Properties['mig-target'] -and $tg.'mig-target' -eq $TargetVmName -and
                $tg.PSObject.Properties['mig-src-vm'] -and $tg.'mig-src-vm' -eq $SourceVmName -and
                $tg.PSObject.Properties['mig-role'] -and $tg.'mig-role' -in @('source', 'target')) {
                $found += [pscustomobject]@{ Name = $s.name; Rg = $t.Rg; Sub = $t.Sub; Side = $t.Side; Pct = $s.completionPercent }
            }
        }
    }
    if ($found.Count -eq 0) { Write-Log 'No migration snapshots found.' 'OK'; return }
    $found | ForEach-Object { Write-Log ("{0}: {1}/{2}" -f $_.Side, $_.Rg, $_.Name) }

    $busy = @($found | Where-Object { $null -ne $_.Pct -and [double]$_.Pct -lt 100 })
    if ($busy.Count -gt 0) { throw "Snapshot copy still running for: $((@($busy | ForEach-Object { $_.Name })) -join ', '). Try again later." }

    if (-not $script:TargetVmExists -and -not $Force) { throw "Target VM '$TargetVmName' does not exist. Refusing to delete snapshots (use -Force to override)." }
    if (-not (Confirm-Action "Delete these $($found.Count) snapshot(s)?")) { Write-Log 'Cleanup cancelled.' 'WARN'; return }
    foreach ($f in $found) {
        Invoke-Az @('snapshot', 'delete', '-g', $f.Rg, '-n', $f.Name, '--subscription', $f.Sub) -Mutating | Out-Null
        Write-Log "Deleted $($f.Side) snapshot $($f.Name)" 'OK'
    }
}
#endregion

#region main
try {
    Write-Log "Migrate-VmCrossRegion started: $SourceResourceGroup/$SourceVmName -> $TargetResourceGroup/$TargetVmName ($TargetLocation), mode=$Mode"
    Initialize-Context
    if ($Mode -eq 'Cleanup') {
        $script:TargetVmExists = [bool](Invoke-Az @('vm', 'show', '-g', $TargetResourceGroup, '-n', $TargetVmName, '--subscription', $script:TgtSub) -AllowFail)
    }
    else {
        $model = Get-SourceModel
        Test-TargetEnvironment $model
        Show-Preflight $model
    }

    switch ($Mode) {
        'Sync' {
            $items = Start-DiskSync $model
            Wait-SnapshotCopy $items
            Write-Log "Sync complete. Re-run for another delta sync, or add -Cutover when ready." 'OK'
        }
        'Cutover' {
            $script:LiveCutover = ($NoShutdown -and -not (Test-PowerStateQuiescent ([string]$model.Vm.powerState)))
            $script:SourcePowerAtSnapshot = [string]$model.Vm.powerState
            if ($script:LiveCutover) {
                Write-Log 'CUTOVER WITHOUT SHUTDOWN: the source VM keeps running and the final delta is taken from its live disks.' 'WARN'
                Write-Log 'The target will be crash-consistent and will miss every write made after the snapshots. Stop the application first if that matters.' 'WARN'
                if (-not (Confirm-Action "Proceed with cutover WITHOUT shutting down '$SourceVmName'?")) { throw 'Cutover cancelled by user.' }
            }
            else {
                if ($NoShutdown) {
                    # -NoShutdown means the script must not stop or deallocate the source, even when it is already stopped
                    Write-Log "CUTOVER: the source VM is already '$($script:SourcePowerAtSnapshot)'. The script does not stop or deallocate it." 'WARN'
                    if (-not (Confirm-Action 'Proceed with cutover?')) { throw 'Cutover cancelled by user.' }
                }
                elseif ($WaitForOsShutdown) {
                    Write-Log 'CUTOVER (OS shutdown): the source VM is never deallocated. You shut the guest OS down; the script waits for it.' 'WARN'
                    if (-not (Confirm-Action 'Proceed with cutover?')) { throw 'Cutover cancelled by user.' }
                    $script:SourcePowerAtSnapshot = Wait-SourceOsShutdown
                }
                else {
                    Write-Log 'CUTOVER: the source VM will be deallocated and the final delta copied.' 'WARN'
                    if (-not (Confirm-Action 'Proceed with cutover?')) { throw 'Cutover cancelled by user.' }
                    Stop-SourceVm $model
                    $script:SourcePowerAtSnapshot = 'VM deallocated'
                }
            }
            # Source stopped from the OS (still allocated). In a dry run the wait is only planned, so assume it succeeds.
            $script:SourceStopped = ($script:SourcePowerAtSnapshot -eq 'VM stopped') -or
            ($script:DryRun -and $WaitForOsShutdown -and $script:SourcePowerAtSnapshot -ne 'VM deallocated')
            $items = Start-DiskSync $model
            Wait-SnapshotCopy $items
            $diskIds = New-TargetDisks $model $items
            $nicIds = New-TargetNics $model
            New-TargetVm $model $diskIds $nicIds
            if ($script:LiveCutover) {
                Write-Log "Cutover complete. Source VM '$SourceVmName' is STILL RUNNING next to the new target VM '$TargetVmName'." 'WARN'
                Write-Log "The target holds the data as of the snapshots taken between $($script:SnapshotWindowUtc). Writes on the source after that are not in the target." 'WARN'
                Write-Log "Switch users to the target, then stop the source: 'az vm deallocate -g $SourceResourceGroup -n $SourceVmName'." 'INFO'
                Write-Log 'To capture later changes, deallocate the source, delete the target VM and disks, and rerun the cutover without -NoShutdown.' 'INFO'
            }
            elseif ($script:SourceStopped) {
                Write-Log "Cutover complete. Source VM '$SourceVmName' is STOPPED BUT STILL ALLOCATED (compute billing continues, source-region IPs and capacity are kept)." 'OK'
                Write-Log "Rollback: 'az vm start -g $SourceResourceGroup -n $SourceVmName'. To release the resources later: 'az vm deallocate -g $SourceResourceGroup -n $SourceVmName' (dynamic IPs are then released)." 'INFO'
                Write-Log 'After validation run again with -CleanupSnapshots.' 'INFO'
            }
            else {
                Write-Log "Cutover complete. Source VM '$SourceVmName' is left deallocated (not deleted)." 'OK'
                Write-Log "Rollback: 'az vm start -g $SourceResourceGroup -n $SourceVmName'. After validation run again with -CleanupSnapshots." 'INFO'
            }
        }
        'Cleanup' { Invoke-SnapshotCleanup }
    }
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log "Log file: $LogPath" 'INFO'
    exit 1
}
#endregion
