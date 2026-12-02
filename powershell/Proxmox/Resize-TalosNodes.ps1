#Requires -Modules powershell-yaml, Posh-SSH
<#
.SYNOPSIS
    Sets the vCPU count and RAM of existing Proxmox Talos VMs to what environment.yaml says
    (cpu / memoryGB of the node group, or of the node itself when set there). One node at a time:
    drain, shut down, qm set, start, Ready, uncordon, then etcd (control plane) or Longhorn (worker)
    healthy before the next. Nodes that already match are skipped.

.PARAMETER Nodes
    Only these hostnames. Default: every Proxmox node in environment.yaml.

.EXAMPLE
    .\Resize-TalosNodes.ps1 -EnvironmentFile "C:\configs\environment.yaml" -Nodes talos-worker-05,talos-worker-06
#>
param(
    [Parameter(Mandatory)]
    [string]$EnvironmentFile,

    [string[]]$Nodes = @(),

    # Minutes to wait for a graceful Talos shutdown before the VM is stopped hard (it is drained by then).
    [int]$ShutdownTimeoutMinutes = 10
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot ".." "TalosHelper") -Force

# "pwsh script.ps1 -Nodes a,b" from another shell passes ONE string "a,b": split it.
$Nodes = @($Nodes | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if (-not (Test-Path $EnvironmentFile -PathType Leaf)) {
    Write-Error "Environment file not found: $EnvironmentFile`nPoint -EnvironmentFile directly at your environment yaml file"
    exit 1
}
$EnvironmentFile = (Resolve-Path $EnvironmentFile).Path
$ConfigsPath = Split-Path $EnvironmentFile -Parent
$config = Get-TalosEnvironment -Path $EnvironmentFile

Write-TalosBanner "Resize Talos Nodes (Proxmox)"

$px = $config.proxmox
if (-not $px) { Write-Error "No 'proxmox' section found in environment.yaml"; exit 1 }
$sshUser = $px.sshUser ?? 'root'

$tc = (Resolve-Path (Join-Path $ConfigsPath $config.talos.talosConfigPath)).Path
$kc = (Resolve-Path (Join-Path $ConfigsPath $config.talos.kubeconfigPath)).Path

function Invoke-Talos { & talosctl --talosconfig $tc @args }
function Invoke-Kube  { & kubectl --kubeconfig $kc @args }

$cpGroup = $config.cluster.controlplane
$wGroup  = $config.cluster.worker
$cpNodes = @($cpGroup.nodes)
$all = @($cpNodes | ForEach-Object { [pscustomobject]@{ Node = $_; IsCp = $true;  Group = $cpGroup } }) +
       @(@($wGroup.nodes) | ForEach-Object { [pscustomobject]@{ Node = $_; IsCp = $false; Group = $wGroup } })

if ($Nodes.Count -gt 0) {
    $unknown = $Nodes | Where-Object { $_ -notin @($all | ForEach-Object { $_.Node.hostname }) }
    if ($unknown) { Write-Error "Not found in environment.yaml: $($unknown -join ', ')"; exit 1 }
    $all = @($all | Where-Object { $Nodes -contains $_.Node.hostname })
}
$all = @($all | Where-Object { (Get-TalosNodeHypervisor -Config $config -Node $_.Node) -eq 'proxmox' })
if ($all.Count -eq 0) { Write-TalosWarn "No Proxmox nodes selected"; exit 0 }

# ─── Step 1: Current vs wanted ───────────────────────────────────────────────
Write-TalosStep 1 "Current vs wanted (from environment.yaml)"

$vmCache = @{}
function Get-ProxmoxVm {
    param([string]$PveHost, [string]$Name)
    if (-not $vmCache.ContainsKey($PveHost)) {
        $json = Invoke-ProxmoxSsh -SshHost $PveHost -User $sshUser -Command "pvesh get /cluster/resources --type vm --output-format json"
        $vmCache[$PveHost] = @((($json -join "`n") | ConvertFrom-Json))
    }
    return $vmCache[$PveHost] | Where-Object { $_.name -eq $Name } | Select-Object -First 1
}

$plan = @()
foreach ($t in $all) {
    $node    = $t.Node
    $pveHost = $px.locations.($node.location).host
    $vm = Get-ProxmoxVm -PveHost $pveHost -Name $node.hostname
    if (-not $vm) { throw "No Proxmox VM named $($node.hostname) found (via $pveHost)" }

    $qmConfig = (Invoke-ProxmoxSsh -SshHost $pveHost -User $sshUser -Command "qm config $($vm.vmid)") -join "`n"
    $curMemMiB = [int]([regex]::Match($qmConfig, '(?m)^memory:\s*(\d+)').Groups[1].Value)
    $curCores  = [int]([regex]::Match($qmConfig, '(?m)^cores:\s*(\d+)').Groups[1].Value)
    $wantMemMiB = [int](($node.memoryGB ?? $t.Group.memoryGB) * 1024)
    $wantCores  = [int]($node.cpu ?? $t.Group.cpu)

    $change = ($curMemMiB -ne $wantMemMiB) -or ($curCores -ne $wantCores)
    Write-TalosInfo ("{0,-18} vmid {1,-5} {2,2} -> {3,2} vCPU   {4,3} -> {5,3} GB   {6}" -f $node.hostname, $vm.vmid,
        $curCores, $wantCores, [math]::Round($curMemMiB / 1024), [math]::Round($wantMemMiB / 1024),
        $(if ($change) { 'CHANGE' } else { 'ok, skipped' }))
    if ($change) {
        $plan += [pscustomobject]@{ T = $t; PveHost = $pveHost; Vmid = $vm.vmid; MemMiB = $wantMemMiB; Cores = $wantCores }
    }
}

if ($plan.Count -eq 0) { Write-TalosSuccess "Every selected node already matches environment.yaml"; exit 0 }
Write-Host ""
Write-TalosWarn "Each node is drained and shut down (its pods move to the other nodes while it is off)."
if ((Read-Host "Resize these $($plan.Count) node(s), one at a time? [y/N]") -notmatch '^(y|yes|j|ja)$') { exit 0 }

function Wait-LonghornHealthy {
    Invoke-Kube get namespace longhorn-system 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return }
    $deadline = (Get-Date).AddMinutes(60)
    while ($true) {
        $json = (Invoke-Kube -n longhorn-system get volumes.longhorn.io -o json) -join "`n"
        $bad = @(($json | ConvertFrom-Json).items | Where-Object { $_.status.state -eq 'attached' -and $_.status.robustness -ne 'healthy' })
        if ($bad.Count -eq 0) { return }
        if ((Get-Date) -gt $deadline) { throw "Timed out waiting for Longhorn volumes to become healthy ($($bad.Count) not healthy)" }
        Write-TalosInfo "Waiting for $($bad.Count) Longhorn volume(s) to be healthy..."
        Start-Sleep -Seconds 30
    }
}

function Get-VmStatus {
    param([string]$PveHost, [int]$Vmid)
    $out = (Invoke-ProxmoxSsh -SshHost $PveHost -User $sshUser -Command "qm status $Vmid") -join ''
    return ($out -replace '^status:\s*', '').Trim()
}

# ─── Step 2: Resize ──────────────────────────────────────────────────────────
Write-TalosStep 2 "Resizing"

$done = @()
foreach ($p in $plan) {
    $node = $p.T.Node
    $via  = (@($cpNodes | Where-Object { $_.hostname -ne $node.hostname }))[0].ip

    Write-Host ""
    Write-TalosInfo "$($node.hostname) (vmid $($p.Vmid) on $($p.PveHost)) -> $($p.Cores) vCPU, $([math]::Round($p.MemMiB / 1024)) GB"

    if (-not $p.T.IsCp) { Wait-LonghornHealthy }

    Invoke-Kube drain $node.hostname --ignore-daemonsets --delete-emptydir-data --timeout=15m
    if ($LASTEXITCODE -ne 0) { throw "Drain of $($node.hostname) failed - stopping (nothing changed on this node)" }

    Write-TalosInfo "Shutting down $($node.hostname)..."
    Invoke-Talos -e $via -n $node.ip shutdown --wait=false 2>&1 | Out-Null
    $deadline = (Get-Date).AddMinutes($ShutdownTimeoutMinutes)
    while ((Get-VmStatus -PveHost $p.PveHost -Vmid $p.Vmid) -ne 'stopped') {
        if ((Get-Date) -gt $deadline) {
            Write-TalosWarn "No graceful shutdown after $ShutdownTimeoutMinutes min - stopping the VM hard (it is drained)"
            Invoke-ProxmoxSsh -SshHost $p.PveHost -User $sshUser -Command "qm stop $($p.Vmid)" | Out-Null
            break
        }
        Start-Sleep -Seconds 5
    }

    # balloon 0: with PCI passthrough all guest RAM is pinned anyway; no ballooning.
    Invoke-ProxmoxSsh -SshHost $p.PveHost -User $sshUser -Command "qm set $($p.Vmid) --memory $($p.MemMiB) --balloon 0 --cores $($p.Cores)" | Out-Null
    Invoke-ProxmoxSsh -SshHost $p.PveHost -User $sshUser -Command "qm start $($p.Vmid)" | Out-Null
    Write-TalosInfo "Started with the new size, waiting for Ready..."

    Start-Sleep -Seconds 30   # let the node go NotReady first, so the wait below sees the new boot
    Invoke-Kube wait --for=condition=Ready "node/$($node.hostname)" --timeout=15m
    if ($LASTEXITCODE -ne 0) { throw "$($node.hostname) did not become Ready - node is still cordoned" }
    Invoke-Kube uncordon $node.hostname | Out-Null

    $memTotal = ((Invoke-Talos -e $via -n $node.ip read /proc/meminfo) | Select-String '^MemTotal:\s+(\d+)').Matches.Groups[1].Value
    Write-TalosInfo ("Guest sees {0:N1} GB RAM" -f ([double]$memTotal / 1024 / 1024))

    if ($p.T.IsCp) {
        $members = @(Invoke-Talos -e $via -n $via etcd members | Select-Object -Skip 1 | Where-Object { $_.Trim() })
        if ($members.Count -ne $cpNodes.Count) { Write-TalosWarn "etcd has $($members.Count) members, expected $($cpNodes.Count)" }
    }
    else {
        Wait-LonghornHealthy
    }

    Write-TalosSuccess "$($node.hostname) resized"
    $done += $node.hostname
}

Write-TalosSummary -Title "Resize Complete" -Lines @(
    "Resized:  $($done -join ', ')"
)
