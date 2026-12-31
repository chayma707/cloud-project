# VMware host agent
#
# Small HTTP service that runs on the Windows host, next to VMware Workstation.
# The backend container cannot execute Windows programs, so it calls this agent,
# and the agent drives VMware with its official command-line tools:
#   vmrun.exe                - list, start, stop, reset, suspend, clone, delete
#   vmware-vdiskmanager.exe  - create and enlarge virtual disks
#
# Requests are handled one at a time, so two operations can never touch the
# same VM simultaneously. Compatible with Windows PowerShell 5.1.

param([string]$EnvFile = (Join-Path $PSScriptRoot '..\.env'))

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- configuration
if (-not (Test-Path -LiteralPath $EnvFile)) {
    throw "Configuration file not found: $EnvFile. Run setup.ps1 first."
}
$Config = @{}
foreach ($line in [IO.File]::ReadAllLines((Resolve-Path -LiteralPath $EnvFile).ProviderPath)) {
    if ($line -match '^\s*([A-Z_]+)\s*=\s*(.*?)\s*$') { $Config[$Matches[1]] = $Matches[2].Trim('"') }
}
function Get-Setting($Name, $Default) {
    if ($Config[$Name]) { return $Config[$Name] }
    return $Default
}

$Port        = [int](Get-Setting 'AGENT_PORT' '8765')
$Token       = Get-Setting 'AGENT_TOKEN' ''
$VmRoot      = Get-Setting 'VM_ROOT' (Join-Path $HOME 'VM-Platform')
$UbuntuIso   = Get-Setting 'UBUNTU_ISO' ''
$TemplateVmx = Get-Setting 'TEMPLATE_VMX' ''
$StartMode   = Get-Setting 'START_MODE' 'nogui'
$VmwareDir   = Get-Setting 'VMWARE_DIR' 'C:\Program Files (x86)\VMware\VMware Workstation'
$VmRun       = Join-Path $VmwareDir 'vmrun.exe'
$DiskTool    = Join-Path $VmwareDir 'vmware-vdiskmanager.exe'

if ($Token.Length -lt 32) { throw 'AGENT_TOKEN is missing or shorter than 32 characters. Run setup.ps1.' }
if ($StartMode -notin 'gui', 'nogui') { throw 'START_MODE must be gui or nogui.' }
foreach ($tool in $VmRun, $DiskTool) {
    if (-not (Test-Path -LiteralPath $tool)) { throw "VMware tool not found: $tool. Check VMWARE_DIR." }
}
$VmRoot = [IO.Path]::GetFullPath($VmRoot).TrimEnd('\')
New-Item -ItemType Directory -Force -Path $VmRoot | Out-Null

# --------------------------------------------------------------------- helpers
# Errors carry an HTTP status so the user sees a precise message.
function Stop-Request([int]$Status, [string]$Message) {
    $e = New-Object System.InvalidOperationException($Message)
    $e.Data['Status'] = $Status
    throw $e
}

function Invoke-Tool([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec = 60, [string]$TimeoutMessage = '') {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        if ($TimeoutMessage) { Stop-Request 504 $TimeoutMessage }
        Stop-Request 504 "VMware did not finish within $TimeoutSec seconds."
    }
    # A started VM can inherit the output pipe, so do not wait forever for it.
    [void]$out.Wait(2000)
    [void]$err.Wait(500)
    $text = ''
    if ($out.IsCompleted) { $text += $out.Result }
    if ($err.IsCompleted) { $text += $err.Result }
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $text.Trim() }
}

function Invoke-VmRun([string[]]$Arguments, [int]$TimeoutSec = 60, [string]$TimeoutMessage = '') {
    $r = Invoke-Tool $VmRun (@('-T', 'ws') + $Arguments) $TimeoutSec $TimeoutMessage
    if ($r.Code -ne 0) {
        Stop-Request 502 ('VMware error: ' + ($r.Text -replace '^Error:\s*', ''))
    }
    return $r.Text
}

# Latin-1 maps every byte to one character, so unknown text survives a rewrite.
$Latin1 = [Text.Encoding]::GetEncoding(28591)

function Read-Vmx([string]$Path) {
    $values = @{}
    foreach ($line in [IO.File]::ReadAllLines($Path, $Latin1)) {
        if ($line -match '^\s*([^#=\s]+)\s*=\s*"(.*)"\s*$') { $values[$Matches[1]] = $Matches[2] }
    }
    return $values
}

function Set-VmxValues([string]$Path, [hashtable]$Changes) {
    $kept = foreach ($line in [IO.File]::ReadAllLines($Path, $Latin1)) {
        $key = ($line -split '=', 2)[0].Trim()
        if (-not $Changes.ContainsKey($key)) { $line }
    }
    $added = foreach ($key in $Changes.Keys) { '{0} = "{1}"' -f $key, $Changes[$key] }
    [IO.File]::WriteAllLines($Path, [string[]](@($kept) + @($added)), $Latin1)
}

function Get-DiskPath([string]$VmxPath, [hashtable]$Vmx) {
    foreach ($key in ($Vmx.Keys | Sort-Object)) {
        if ($key -match '^(scsi|sata|nvme|ide)\d+:\d+\.fileName$' -and $Vmx[$key] -like '*.vmdk') {
            return [IO.Path]::Combine((Split-Path -Parent $VmxPath), $Vmx[$key])
        }
    }
    return $null
}

# Reads the capacity of a disk from its header (single file) or descriptor (split).
function Get-DiskGb([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 0 }
    $buffer = New-Object byte[] 65536
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try { $count = $fs.Read($buffer, 0, $buffer.Length) } finally { $fs.Dispose() }
    [double]$sectors = 0
    if ($count -ge 20 -and [Text.Encoding]::ASCII.GetString($buffer, 0, 4) -eq 'KDMV') {
        $sectors = [BitConverter]::ToUInt64($buffer, 12)
    } else {
        $text = $Latin1.GetString($buffer, 0, $count)
        foreach ($m in [regex]::Matches($text, '(?m)^RW\s+(\d+)\s')) { $sectors += [double]$m.Groups[1].Value }
    }
    return [math]::Round($sectors * 512 / 1GB, 1)
}

# ------------------------------------------------------------------------- VMs
# A managed VM is <VM_ROOT>\<name>\<name>.vmx. Nothing outside VM_ROOT is touched.
function Get-VmxPath([string]$Name) {
    if ($Name -cnotmatch '^[A-Za-z][A-Za-z0-9-]{1,38}[A-Za-z0-9]$') { Stop-Request 400 'Invalid VM name.' }
    return Join-Path (Join-Path $VmRoot $Name) "$Name.vmx"
}

function Get-ExistingVmx([string]$Name) {
    $path = Get-VmxPath $Name
    if (-not (Test-Path -LiteralPath $path)) { Stop-Request 404 "VM '$Name' was not found." }
    return $path
}

function Get-RunningPaths {
    return @((Invoke-VmRun @('list')) -split "`r?`n" | Select-Object -Skip 1 | ForEach-Object { $_.Trim() })
}

function Get-VmState([string]$Path, [hashtable]$Vmx, [string[]]$Running) {
    if ($Running -contains $Path) { return 'powered_on' }
    $saved = $Vmx['checkpoint.vmState']
    if ($saved -and (Test-Path -LiteralPath ([IO.Path]::Combine((Split-Path -Parent $Path), $saved)))) { return 'suspended' }
    return 'powered_off'
}

# vmrun answers "installed" or "running" when Tools is, or was, active in this VM, and
# "unknown" otherwise. A VM that is still booting can match: the 60 s limit covers that.
# It exits non-zero for some states, so only its text is read.
function Test-ToolsRunning([string]$Path) {
    return (Invoke-Tool $VmRun @('-T', 'ws', 'checkToolsState', $Path) 15).Text -match '^(installed|running)'
}

function Get-VmInfo([string]$Path, [string[]]$Running) {
    $vmx = Read-Vmx $Path
    $cpu = 1; if ($vmx['numvcpus']) { $cpu = [int]$vmx['numvcpus'] }
    $mem = 0; if ($vmx['memsize']) { $mem = [int]$vmx['memsize'] }
    $os = $vmx['guestinfo.platform.os']; if (-not $os) { $os = $vmx['guestOS'] }
    $state = Get-VmState $Path $vmx $Running
    $tools = $false
    if ($state -eq 'powered_on') { $tools = Test-ToolsRunning $Path }
    return @{
        name = [IO.Path]::GetFileNameWithoutExtension($Path); os = $os; cpu = $cpu; memory_mb = $mem
        disk_gb = Get-DiskGb (Get-DiskPath $Path $vmx); state = $state; tools_running = $tools
        source = $vmx['guestinfo.platform.source']
    }
}

function Get-AllVms {
    $running = Get-RunningPaths
    $list = foreach ($dir in Get-ChildItem -LiteralPath $VmRoot -Directory) {
        $path = Join-Path $dir.FullName ($dir.Name + '.vmx')
        if (Test-Path -LiteralPath $path) { Get-VmInfo $path $running }
    }
    return @{ vms = @($list) }
}

function Get-OneVm([string]$Path) { return Get-VmInfo $Path (Get-RunningPaths) }

function Assert-PoweredOff([string]$Path, [string]$Action) {
    $state = Get-VmState $Path (Read-Vmx $Path) (Get-RunningPaths)
    if ($state -ne 'powered_off') {
        Stop-Request 409 "The VM must be powered off before you can $Action (current state: $($state -replace '_', ' '))."
    }
    if (Test-Path -LiteralPath "$Path.lck") {
        Stop-Request 409 "This VM is open in VMware Workstation. Close its tab there before you $Action."
    }
}

function New-Vm($Body) {
    $name = [string]$Body.name
    $path = Get-VmxPath $name
    $dir = Split-Path -Parent $path
    if (Test-Path -LiteralPath $dir) { Stop-Request 409 "A VM named '$name' already exists." }
    $cpu = [int]$Body.cpu; $mem = [int]$Body.memory_mb; $disk = [int]$Body.disk_gb

    if ($Body.source -eq 'template') {
        if (-not $TemplateVmx -or -not (Test-Path -LiteralPath $TemplateVmx)) {
            Stop-Request 409 'No Ubuntu 22.04 template is configured. Set TEMPLATE_VMX in .env or create from the ISO.'
        }
        $size = Get-DiskGb (Get-DiskPath $TemplateVmx (Read-Vmx $TemplateVmx))
        if ($disk -lt $size) { Stop-Request 400 "The disk must be at least $size GB, the size of the template disk." }
    } elseif ($Body.source -eq 'iso') {
        if (-not $UbuntuIso -or -not (Test-Path -LiteralPath $UbuntuIso)) {
            Stop-Request 409 'The Ubuntu 22.04 ISO was not found. Set UBUNTU_ISO in .env.'
        }
    } else { Stop-Request 400 "Source must be 'iso' or 'template'." }

    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        if ($Body.source -eq 'template') {
            [void](Invoke-VmRun @('clone', $TemplateVmx, $path, 'full', "-cloneName=$name") 900)
            if ($disk -gt $size) { Resize-Disk $path $disk }
            Set-VmxValues $path @{
                'displayName' = $name; 'numvcpus' = $cpu; 'cpuid.coresPerSocket' = $cpu; 'memsize' = $mem
                'guestinfo.platform.os' = 'Ubuntu 22.04 LTS'; 'guestinfo.platform.source' = 'template'
            }
        } else {
            # -t 0: growable single-file disk, so it only uses the space the guest fills.
            $r = Invoke-Tool $DiskTool @('-c', '-s', "${disk}GB", '-a', 'lsilogic', '-t', '0', (Join-Path $dir "$name.vmdk")) 120
            if ($r.Code -ne 0) { Stop-Request 502 "The virtual disk could not be created: $($r.Text)" }
            $lines = @(
                '.encoding = "UTF-8"'
                'config.version = "8"'
                'virtualHW.version = "21"'
                "displayName = `"$name`""
                'guestOS = "ubuntu-64"'
                'guestinfo.platform.os = "Ubuntu 22.04 LTS"'
                'guestinfo.platform.source = "iso"'
                "numvcpus = `"$cpu`""
                "cpuid.coresPerSocket = `"$cpu`""
                "memsize = `"$mem`""
                'pciBridge0.present = "TRUE"'
                'pciBridge4.present = "TRUE"'
                'pciBridge4.virtualDev = "pcieRootPort"'
                'pciBridge4.functions = "8"'
                'vmci0.present = "TRUE"'
                'scsi0.present = "TRUE"'
                'scsi0.virtualDev = "lsilogic"'
                'scsi0:0.present = "TRUE"'
                "scsi0:0.fileName = `"$name.vmdk`""
                'sata0.present = "TRUE"'
                'sata0:1.present = "TRUE"'
                'sata0:1.deviceType = "cdrom-image"'
                "sata0:1.fileName = `"$UbuntuIso`""
                'ethernet0.present = "TRUE"'
                'ethernet0.connectionType = "nat"'
                'ethernet0.virtualDev = "e1000"'
                'ethernet0.addressType = "generated"'
                'usb.present = "TRUE"'
                'floppy0.present = "FALSE"'
                'svga.present = "TRUE"'
                'msg.autoAnswer = "TRUE"'
            )
            [IO.File]::WriteAllLines($path, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
        }
    } catch {
        # Remove the half-created folder made above, so the name can be reused.
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    return Get-OneVm $path
}

function Resize-Disk([string]$VmxPath, [int]$NewGb) {
    $r = Invoke-Tool $DiskTool @('-x', "${NewGb}GB", (Get-DiskPath $VmxPath (Read-Vmx $VmxPath))) 300
    if ($r.Code -ne 0) { Stop-Request 502 "The disk could not be enlarged: $($r.Text)" }
}

function Update-Vm([string]$Name, $Body) {
    $path = Get-ExistingVmx $Name
    Assert-PoweredOff $path 'change its settings'
    if ($Body.disk_gb) {
        $current = Get-DiskGb (Get-DiskPath $path (Read-Vmx $path))
        if ([int]$Body.disk_gb -lt $current) { Stop-Request 400 "A disk can only be enlarged (current size: $current GB)." }
        if ([int]$Body.disk_gb -gt $current) { Resize-Disk $path ([int]$Body.disk_gb) }
    }
    $changes = @{}
    if ($Body.cpu) { $changes['numvcpus'] = [int]$Body.cpu; $changes['cpuid.coresPerSocket'] = [int]$Body.cpu }
    if ($Body.memory_mb) { $changes['memsize'] = [int]$Body.memory_mb }
    if ($changes.Count) { Set-VmxValues $path $changes }
    return Get-OneVm $path
}

function Remove-Vm([string]$Name) {
    $path = Get-ExistingVmx $Name
    Assert-PoweredOff $path 'delete it'
    [void](Invoke-VmRun @('deleteVM', $path) 120)
    # deleteVM may leave log files behind in the VM's own folder.
    $dir = Split-Path -Parent $path
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    return @{ deleted = $Name }
}

function Set-VmPower([string]$Name, [string]$Action) {
    $path = Get-ExistingVmx $Name
    $state = Get-VmState $path (Read-Vmx $path) (Get-RunningPaths)
    if ($Action -eq 'on') {
        if ($state -eq 'powered_on') { Stop-Request 409 'The VM is already powered on.' }
        [void](Invoke-VmRun @('start', $path, $StartMode) 120)
    } else {
        if ($state -ne 'powered_on') { Stop-Request 409 "The VM is not running (current state: $($state -replace '_', ' '))." }
        # Without VMware Tools, vmrun waits for minutes instead of failing: check first.
        if ($Action -in 'shutdown', 'reboot' -and -not (Test-ToolsRunning $path)) {
            Stop-Request 409 'VMware Tools is not running in this VM, so a clean shutdown or reboot is not possible. Use "Power off" or "Reset" instead.'
        }
        $slowGuest = 'The request was sent to Ubuntu, but it has not finished after 60 seconds. Check the VM status in a moment, or use "Power off" or "Reset".'
        switch ($Action) {
            'shutdown' { [void](Invoke-VmRun @('stop', $path, 'soft') 60 $slowGuest) }
            'reboot'   {
                # The request is delivered at once, but vmrun then waits for the whole next
                # boot. Allow 10 s for an immediate error, then report the request as sent.
                try { [void](Invoke-VmRun @('reset', $path, 'soft') 10) }
                catch { if ($_.Exception.Data['Status'] -ne 504) { throw } }
            }
            'off'      { [void](Invoke-VmRun @('stop', $path, 'hard')) }
            'reset'    { [void](Invoke-VmRun @('reset', $path, 'hard')) }
            'suspend'  { [void](Invoke-VmRun @('suspend', $path, 'hard') 120) }
            default    { Stop-Request 400 "Unknown power action '$Action'." }
        }
    }
    return Get-OneVm $path
}

function Get-Health {
    $minDisk = 0
    $hasTemplate = [bool]($TemplateVmx -and (Test-Path -LiteralPath $TemplateVmx))
    if ($hasTemplate) { $minDisk = Get-DiskGb (Get-DiskPath $TemplateVmx (Read-Vmx $TemplateVmx)) }
    return @{
        vmware_version = (Get-Item -LiteralPath $VmRun).VersionInfo.FileVersion
        iso_available = [bool]($UbuntuIso -and (Test-Path -LiteralPath $UbuntuIso))
        template_available = $hasTemplate; template_disk_gb = $minDisk
        host_cpus = [Environment]::ProcessorCount
    }
}

# ----------------------------------------------------------------- HTTP server
function Invoke-Route($Request) {
    $sent = [string]$Request.Headers['X-Agent-Token']
    if ($sent -cne $Token) { Stop-Request 401 'Invalid agent token.' }

    $body = $null
    if ($Request.HasEntityBody) {
        $reader = New-Object IO.StreamReader($Request.InputStream, [Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd() | ConvertFrom-Json
    }
    $route = $Request.HttpMethod + ' ' + $Request.Url.AbsolutePath
    if ($route -ceq 'GET /health') { return Get-Health }
    if ($route -ceq 'GET /vms') { return Get-AllVms }
    if ($route -ceq 'POST /vms') { return New-Vm $body }
    if ($route -cmatch '^PATCH /vms/([^/]+)$') { return Update-Vm $Matches[1] $body }
    if ($route -cmatch '^DELETE /vms/([^/]+)$') { return Remove-Vm $Matches[1] }
    if ($route -cmatch '^POST /vms/([^/]+)/power$') { return Set-VmPower $Matches[1] ([string]$body.action) }
    Stop-Request 404 'Unknown route.'
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")   # loopback only: not visible on the network
$listener.Start()
Write-Host "VMware host agent listening on http://localhost:$Port"
Write-Host "Managed VMs folder: $VmRoot"
Write-Host 'Press Ctrl+C to stop.'

try {
    while ($listener.IsListening) {
        # Waiting in short steps keeps Ctrl+C responsive.
        $pending = $listener.GetContextAsync()
        while (-not $pending.Wait(300)) { }
        $context = $pending.Result
        $status = 200
        try {
            $result = Invoke-Route $context.Request
        } catch {
            $status = 500
            if ($_.Exception.Data['Status']) { $status = [int]$_.Exception.Data['Status'] }
            $result = @{ error = $_.Exception.Message }
        }
        Write-Host ('{0:HH:mm:ss} {1} {2} -> {3}' -f (Get-Date), $context.Request.HttpMethod, $context.Request.Url.AbsolutePath, $status)
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 5 -Compress))
            $context.Response.StatusCode = $status
            $context.Response.ContentType = 'application/json; charset=utf-8'
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        } catch { Write-Host 'The client disconnected before the answer was sent.' }
    }
} finally {
    $listener.Close()
}
