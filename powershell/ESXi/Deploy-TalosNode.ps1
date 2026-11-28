#Requires -Modules VCF.PowerCLI, powershell-yaml
<#
.SYNOPSIS
    Deploys Talos nodes on a standalone ESXi host (no vCenter) and joins them to the cluster.

.DESCRIPTION
    For every node whose location is defined under esxi.locations in environment.yaml (or only
    the ones given with -Nodes): generate its machine config, import the Talos OVA directly on the
    host, pin node.mac on the VM's NIC (so the static address in the config binds to it), inject
    the config via guestinfo, grow the OS disk and power on.

    This is for ADDING nodes to a running cluster (e.g. the etcd witness control plane). A
    control plane node joins etcd by itself when it boots with its machine config: no bootstrap.
    The node must reach the cluster endpoint (talos.vip:50001/6443) and the other control planes
    (2379-2380) from its own subnet before it can join.

    node.mac is required and must be in the range ESXi accepts for manually assigned MACs:
    00:50:56:00:00:00 - 00:50:56:3f:ff:ff.

    Per-node overrides in environment.yaml: cpu, memoryGB, diskGB (else the role's value), and the
    network overrides from TalosHelper (gateway, subnetPrefix, nameservers, vip: false, bgp: false).

.PARAMETER Nodes
    Only these hostnames. Default: every node with an esxi.locations location.

.PARAMETER OvaPath
    Use this OVA instead of downloading the one matching schematic.vmwareId/version.

.EXAMPLE
    .\ESXi\Deploy-TalosNode.ps1 -EnvironmentFile ..\..\..\netdc\talos-configs\environment.yaml -Nodes talos-cp-07
#>
param(
    [Parameter(Mandatory)]
    [string]$EnvironmentFile,

    [string[]]$Nodes = @(),
    [string]$OvaPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot ".." "TalosHelper") -Force

if (-not (Test-Path $EnvironmentFile -PathType Leaf)) {
    Write-Error "Environment file not found: $EnvironmentFile"
    exit 1
}
$EnvironmentFile = (Resolve-Path $EnvironmentFile).Path
$ConfigsPath = Split-Path $EnvironmentFile -Parent
$config = Get-TalosEnvironment -Path $EnvironmentFile

Write-TalosBanner "Deploy Talos Node (ESXi)"

if (-not $config.esxi -or -not $config.esxi.locations) {
    Write-Error "No 'esxi.locations' section in environment.yaml"
    exit 1
}
$esxiUser = $config.esxi.user ?? 'root'

# ─── Select nodes ────────────────────────────────────────────────────────────
Write-TalosStep 1 "Selecting nodes"

$candidates = @($config.cluster.controlplane.nodes | ForEach-Object { [pscustomobject]@{ Node = $_; Role = 'controlplane' } }) +
              @($config.cluster.worker.nodes       | ForEach-Object { [pscustomobject]@{ Node = $_; Role = 'worker' } })
if ($Nodes.Count -gt 0) {
    $unknown = $Nodes | Where-Object { $_ -notin @($candidates | ForEach-Object { $_.Node.hostname }) }
    if ($unknown) { Write-Error "Not found in environment.yaml: $($unknown -join ', ')"; exit 1 }
}
$targets = @($candidates | Where-Object {
    (Get-TalosNodeHypervisor -Config $config -Node $_.Node) -eq 'esxi' -and
    ($Nodes.Count -eq 0 -or $Nodes -contains $_.Node.hostname)
})
if ($targets.Count -eq 0) {
    Write-Error "No nodes to deploy: none have a location under esxi.locations"
    exit 1
}
foreach ($t in $targets) {
    $n = $t.Node
    if (-not $n.mac) { Write-Error "$($n.hostname): node.mac is required (ESXi range 00:50:56:00:00:00-00:50:56:3f:ff:ff)"; exit 1 }
    if ($n.mac.ToLower() -notmatch '^00:50:56:[0-3][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$') {
        Write-Error "$($n.hostname): mac $($n.mac) is outside the range ESXi accepts for manual MACs (00:50:56:00:00:00 - 00:50:56:3f:ff:ff)"
        exit 1
    }
    Write-TalosSuccess "$($n.hostname) ($($t.Role))  ip=$($n.ip)  location=$($n.location)  mac=$($n.mac)"
}

# ─── Machine configs ─────────────────────────────────────────────────────────
Write-TalosStep 2 "Generating machine configs"

$configFiles = @{}
foreach ($t in $targets) {
    $configFiles[$t.Node.hostname] = New-TalosNodeConfigFromEnvironment -Config $config -Node $t.Node -Role $t.Role -ConfigsPath $ConfigsPath
    Write-TalosSuccess "$($t.Node.hostname).yaml"
}

# ─── OVA ─────────────────────────────────────────────────────────────────────
Write-TalosStep 3 "Talos OVA"

if ($OvaPath) {
    if (-not (Test-Path $OvaPath -PathType Leaf)) { Write-Error "OVA not found: $OvaPath"; exit 1 }
    $ova = (Resolve-Path $OvaPath).Path
}
else {
    $cacheDir = Join-Path ([System.IO.Path]::GetTempPath()) "talos-ova"
    if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir | Out-Null }
    $ova = Join-Path $cacheDir "$($config.schematic.libraryItemName).ova"
    if (Test-Path $ova) {
        Write-TalosInfo "Using cached $ova"
    }
    else {
        Write-TalosInfo "Downloading $($config.schematic.ovaUrl)"
        $part = "$ova.part"
        $curl = (Get-Command curl -ErrorAction SilentlyContinue)?.Source
        if ($curl) {
            & $curl -L --fail -o $part $config.schematic.ovaUrl
            if ($LASTEXITCODE -ne 0) { Write-Error "curl exited with code $LASTEXITCODE"; exit 1 }
        }
        else {
            Invoke-WebRequest -Uri $config.schematic.ovaUrl -OutFile $part
        }
        Move-Item -Path $part -Destination $ova
    }
}
Write-TalosSuccess "OVA: $ova"

# Import-VApp -Source <.ova> fails against a standalone ESXi host ("Invalid URI: The hostname could
# not be parsed", a PowerCLI bug since 6.5; it works through vCenter). An OVA is a tar archive:
# unpack it once and import the .ovf instead.
$ovaDir = Join-Path (Split-Path $ova -Parent) ([System.IO.Path]::GetFileNameWithoutExtension($ova) + '.ovf-dir')
$ovfFile = if (Test-Path $ovaDir) { Get-ChildItem -Path $ovaDir -Filter *.ovf | Select-Object -First 1 }
if (-not $ovfFile) {
    if (Test-Path $ovaDir) { Remove-Item $ovaDir -Recurse -Force }
    New-Item -ItemType Directory -Path $ovaDir | Out-Null
    & tar -xf $ova -C $ovaDir
    if ($LASTEXITCODE -ne 0) { Write-Error "Could not unpack $ova with tar (exit $LASTEXITCODE)"; exit 1 }
    $ovfFile = Get-ChildItem -Path $ovaDir -Filter *.ovf | Select-Object -First 1
}
if (-not $ovfFile) { Write-Error "No .ovf found in $ova"; exit 1 }
Write-TalosSuccess "OVF: $($ovfFile.FullName)"

# ─── Deploy ──────────────────────────────────────────────────────────────────
$created = @()
$step = 4
foreach ($t in $targets) {
    $node = $t.Node
    $role = if ($t.Role -eq 'controlplane') { $config.cluster.controlplane } else { $config.cluster.worker }
    $loc  = $config.esxi.locations.($node.location)
    $cpu  = [int]($node.cpu      ?? $role.cpu)
    $mem  = [int]($node.memoryGB ?? $role.memoryGB)
    $disk = [int]($node.diskGB   ?? $role.diskGB)

    Write-TalosStep $step "$($node.hostname) on $($loc.server)"
    $step++

    # Pass the connection OBJECT to -Server: some cmdlets (Get-OvfConfiguration) cannot cast a string.
    $viServer = Connect-TalosEsxi -Server $loc.server -User $esxiUser
    $vmHost = Get-VMHost -Server $viServer

    $ds = Get-Datastore -Server $viServer -Name $loc.datastore -ErrorAction SilentlyContinue
    if (-not $ds) {
        $have = (Get-Datastore -Server $viServer | ForEach-Object { $_.Name }) -join ', '
        Write-Error "Datastore '$($loc.datastore)' not found on $($loc.server). Available: $have`nFix esxi.locations.$($node.location).datastore"
        exit 1
    }
    $pg = Get-VirtualPortGroup -Server $viServer -VMHost $vmHost -Name $loc.portgroup -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pg) {
        $have = (Get-VirtualPortGroup -Server $viServer -VMHost $vmHost | ForEach-Object { $_.Name }) -join ', '
        Write-Error "Portgroup '$($loc.portgroup)' not found on $($loc.server). Available: $have`nFix esxi.locations.$($node.location).portgroup"
        exit 1
    }
    if (Get-VM -Server $viServer -Name $node.hostname -ErrorAction SilentlyContinue) {
        Write-Error "VM $($node.hostname) already exists on $($loc.server) - remove it (Remove-TalosNode.ps1) before redeploying"
        exit 1
    }
    Write-TalosSuccess "Datastore $($ds.Name), portgroup $($pg.Name), $cpu vCPU, $mem GB RAM, $disk GB disk"

    # Map every network in the OVF onto the node's portgroup, otherwise the import needs one named
    # exactly like the OVF's ("VM Network").
    $importArgs = @{
        Source            = $ovfFile.FullName
        Name              = $node.hostname
        VMHost            = $vmHost
        Datastore         = $ds
        DiskStorageFormat = 'Thin'
        Server            = $viServer
        Force             = $true
    }
    try {
        $ovf = Get-OvfConfiguration -Ovf $ovfFile.FullName -Server $viServer
        foreach ($p in @($ovf.NetworkMapping.PSObject.Properties | Where-Object { $_.Value -and $_.Value.PSObject.Properties['Value'] })) {
            $p.Value.Value = $pg.Name
        }
        $importArgs.OvfConfiguration = $ovf
    }
    catch {
        Write-TalosWarn "Could not read the OVF network mapping ($($_.Exception.Message)); importing with the default mapping"
    }

    Write-TalosInfo "Importing OVA (this uploads ~100+ MB to the host)"
    $vm = Import-VApp @importArgs

    Write-TalosInfo "Setting resources and NIC"
    Set-VM -VM $vm -NumCpu $cpu -MemoryGB $mem -Confirm:$false | Out-Null

    $hd = Get-HardDisk -VM $vm | Select-Object -First 1
    $currentGB = [int][math]::Ceiling($hd.CapacityGB)
    if ($disk -gt $currentGB) {
        Write-TalosInfo "Growing OS disk: $currentGB GB -> $disk GB"
        Set-HardDisk -HardDisk $hd -CapacityGB $disk -Confirm:$false | Out-Null
    }

    $nic = Get-NetworkAdapter -VM $vm | Select-Object -First 1
    if (-not $nic) { Write-Error "$($node.hostname): the OVA has no network adapter"; exit 1 }
    Set-NetworkAdapter -NetworkAdapter $nic -NetworkName $pg.Name -MacAddress $node.mac.ToLower() -StartConnected:$true -Confirm:$false | Out-Null
    $nic = Get-NetworkAdapter -VM $vm | Select-Object -First 1
    if ($nic.MacAddress.ToLower() -ne $node.mac.ToLower()) {
        Write-Error "$($node.hostname): NIC has MAC $($nic.MacAddress), expected $($node.mac) - the machine config binds the IP to node.mac"
        exit 1
    }
    Write-TalosSuccess "NIC $($nic.MacAddress) on $($pg.Name)"

    Write-TalosInfo "Injecting machine config via guestinfo"
    $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($configFiles[$node.hostname]))
    New-AdvancedSetting -Entity $vm -Name "guestinfo.talos.config" -Value $b64 -Force -Confirm:$false | Out-Null
    New-AdvancedSetting -Entity $vm -Name "disk.enableUUID" -Value "TRUE" -Force -Confirm:$false | Out-Null

    Write-TalosInfo "Powering on"
    Start-VM -VM $vm | Out-Null
    Write-TalosSuccess "$($node.hostname) deployed and powered on"
    $created += "$($node.hostname) ($($node.ip), $($loc.server))"
}

# ─── Wait for Talos ──────────────────────────────────────────────────────────
Write-TalosStep $step "Waiting for Talos API (50000)"
foreach ($t in $targets) {
    $ip = $t.Node.ip
    $deadline = (Get-Date).AddMinutes(8)
    $up = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-Connection -TargetName $ip -TcpPort 50000 -TimeoutSeconds 3 -ErrorAction SilentlyContinue) { $up = $true; break }
        Start-Sleep -Seconds 5
    }
    if ($up) { Write-TalosSuccess "$($t.Node.hostname) answers on ${ip}:50000" }
    else { Write-TalosWarn "$($t.Node.hostname) did not answer on ${ip}:50000 within 8 minutes (route/firewall from this machine? check the VM console on the host)" }
}

Write-TalosSummary "Node Deployed" @(
    "VMs created and powered on:",
    ($created | ForEach-Object { "  $_" }),
    "",
    "A control plane node joins etcd on its own. Verify (from a machine that reaches the cluster):",
    "  talosctl --talosconfig talosfiles/talosconfig etcd members",
    "  kubectl get nodes",
    "",
    "Only then add/remove other control planes (Remove-TalosNode.ps1 refuses to go below 3 members)."
)
