#
#	HetrixTools Server Monitoring Agent
#	Copyright 2015 - 2026 @  HetrixTools
#	For support, please open a ticket on our website https://hetrixtools.com
#
#
#		DISCLAIMER OF WARRANTY
#
#	The Software is provided "AS IS" and "WITH ALL FAULTS," without warranty of any kind, 
#	including without limitation the warranties of merchantability, fitness for a particular purpose and non-infringement. 
#	HetrixTools makes no warranty that the Software is free of defects or is suitable for any particular purpose. 
#	In no event shall HetrixTools be responsible for loss or damages arising from the installation or use of the Software, 
#	including but not limited to any indirect, punitive, special, incidental or consequential damages of any character including, 
#	without limitation, damages for loss of goodwill, work stoppage, computer failure or malfunction, or any and all other commercial damages or losses. 
#	The entire risk as to the quality and performance of the Software is borne by you, the user.
#
#		END OF DISCLAIMER OF WARRANTY

# Script path
$ScriptPath = Split-Path -Parent $MyInvocation.MyCommand.Path

# Agent Version (do not change)
$Version = "2.2.1"

# Load configuration file
$ConfigFile = "$ScriptPath\hetrixtools.cfg"

# Debug log
$debugLog = "$ScriptPath\debug.log"

# Script start time
$ScriptStartTime = Get-Date -Format '[yyyy-MM-dd HH:mm:ss]'

# Read the configuration file
$ConfigLines = @(Get-Content $ConfigFile)

# Function to parse the configuration file
function Get-ConfigValue {
    param (
        [Parameter(Mandatory=$true)]
        [string]$Key,
        [string]$DefaultValue = $null,
        [switch]$Required
    )
    
    # Match the key at the start of the line while allowing optional whitespace around '='
    $line = $ConfigLines | Where-Object { $_ -match "^\s*$Key\s*=" }
    if ($line) {
        $parts = $line.Split('=', 2)
        if ($parts.Count -gt 1) {
            return $parts[1].Trim().Trim('"', "'")
        }
    }
    if ($Required.IsPresent) {
        Write-Error "Required config key '$Key' not found in $ConfigFile"
        exit 1
    }
    return $DefaultValue
}

# Function to encode a string to base64
function Encode-Base64 {
    param (
        [string]$InputString
    )
    
    # Return an empty string if the input is null or empty
    if ([string]::IsNullOrEmpty($InputString)) {
        return ""
    }
    
    # Convert the string to bytes
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($InputString)
    
    # Convert the bytes to a base64 string
    $base64String = [Convert]::ToBase64String($bytes)
    
    return $base64String
}

function Check-ProcessOrService {
    param (
        [Parameter(Mandatory=$true)]
        [string]$Name
    )
	
	$Name = $Name -replace '\.exe$', ''
    
    # Check if the given name is a running process
    if (Get-Process -Name $Name -ErrorAction SilentlyContinue) {
        return 1
    }
    # If not a running process, check if it is a running service
    elseif (Get-Service -Name $Name -ErrorAction SilentlyContinue) {
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($service.Status -eq 'Running') {
            return 1
        } else {
            return 0
        }
    } 
    # If neither a running process nor a running service
    else {
        return 0
    }
}

# Calculate a counter value between two samples
function Get-CounterValue {
    param(
        $First,
        $Last
    )

    if ($null -eq $First -or $null -eq $Last -or $Last.Base -le $First.Base) {
        return 0
    }
    $value = 100 * ($Last.Value - $First.Value) / ($Last.Base - $First.Base)
    if ($First.Idle) {
        $value = 100 - $value
    }
    return [math]::Round([math]::Max($value, 0), 2)
}

# Retrieve the current CPU and disk time counters
function Get-CounterSamples {
    $samples = @{}
    # Counter objects: 238 (Processor), 234 (PhysicalDisk)
    $counters = @{ 238 = 6; 234 = 200 }
    $data = [byte[]][Microsoft.Win32.Registry]::PerformanceData.GetValue('238 234')
    $object = [BitConverter]::ToInt32($data, 24)
    for ($i = [BitConverter]::ToInt32($data, 28); $i -gt 0; $i--) {
        $objectIndex = [BitConverter]::ToInt32($data, $object + 12)
        if ($counters.ContainsKey($objectIndex)) {
            # Find where the counter and the one after it (its base) are stored
            $counter = $object + [BitConverter]::ToInt32($data, $object + 8)
            for ($n = [BitConverter]::ToInt32($data, $object + 32); $n -gt 1; $n--) {
                if ([BitConverter]::ToInt32($data, $counter + 4) -eq $counters[$objectIndex]) { break }
                $counter += [BitConverter]::ToInt32($data, $counter)
            }
            $valueOffset = [BitConverter]::ToInt32($data, $counter + 36)
            $baseOffset = [BitConverter]::ToInt32($data, $counter + [BitConverter]::ToInt32($data, $counter) + 36)

            # Find the _Total instance
            $instance = $object + [BitConverter]::ToInt32($data, $object + 4)
            for ($n = [BitConverter]::ToInt32($data, $object + 40); $n -gt 0; $n--) {
                $name = [System.Text.Encoding]::Unicode.GetString($data, $instance + [BitConverter]::ToInt32($data, $instance + 16), [BitConverter]::ToInt32($data, $instance + 20)).TrimEnd([char]0)
                $block = $instance + [BitConverter]::ToInt32($data, $instance)
                if ($name -eq '_Total') {
                    $value = [double][BitConverter]::ToInt64($data, $block + $valueOffset)
                    if ($objectIndex -eq 238) {
                        $samples['CPU'] = [pscustomobject]@{ Value = $value; Base = [double][BitConverter]::ToInt64($data, 72); Idle = $true }
                    } else {
                        $samples['Disk'] = [pscustomobject]@{ Value = $value; Base = [double][BitConverter]::ToInt64($data, $block + $baseOffset); Idle = $false }
                    }
                    break
                }
                $instance = $block + [BitConverter]::ToInt32($data, $block)
            }
        }
        $object += [BitConverter]::ToInt32($data, $object)
    }
    return $samples
}

# Get the name of a drive status code
function Get-DriveStatusName {
    param(
        [hashtable]$Names,
        $Code,
        [string]$DefaultName
    )

    if ($Code -ne $null -and $Names.ContainsKey([int]$Code)) {
        return $Names[[int]$Code]
    }
    return $DefaultName
}

# Get the MAC addresses of a network adapter
function Get-AdapterMacs {
    param(
        $Adapter
    )

    $macs = @()
    foreach ($address in @($Adapter.PermanentAddress) + @($Adapter.NetworkAddresses)) {
        $mac = ("$address" -replace '[^0-9A-Fa-f]', '').ToUpper()
        if ($mac.Length -eq 12 -and $mac -ne '000000000000') {
            $macs += $mac
        }
    }
    return $macs
}

# Get the active network adapters to monitor by default
function Get-ActiveNetworkInterfaces {
    param(
        $Adapters
    )

    $active = @($Adapters | Where-Object { $_.InterfaceOperationalStatus -eq 1 -and -not $_.Hidden })

    # Skip adapters that share their MAC address with a Hyper-V network adapter (accelerated networking)
    $hyperVMacs = @{}
    foreach ($adapter in ($active | Where-Object { $_.DriverName -match 'netvsc\w*\.sys$' })) {
        foreach ($mac in (Get-AdapterMacs -Adapter $adapter)) {
            $hyperVMacs[$mac] = $true
        }
    }

    $names = @()
    foreach ($adapter in $active) {
        $skip = $false
        if ($adapter.DriverName -notmatch 'netvsc\w*\.sys$') {
            foreach ($mac in (Get-AdapterMacs -Adapter $adapter)) {
                if ($hyperVMacs.ContainsKey($mac)) {
                    $skip = $true
                }
            }
        }
        if (-not $skip) {
            $names += $adapter.Name
        }
    }
    return $names
}

# Retrieve current byte counters for all network adapters
function Get-NicStatistics {
    $stats = @{}
    try {
        foreach ($stat in (Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetAdapterStatisticsSettingData -ErrorAction Stop)) {
            $stats[$stat.Name] = $stat
        }
    } catch {
    }
    return $stats
}

# Retrieve current byte counters for a network adapter, trying multiple
# providers when the adapter statistics are unavailable.
function Get-NicBytes {
    param(
        [Parameter(Mandatory)][string]$Name
    )

    try {
        $stat = $NicStatistics[$Name]
        if ($stat -eq $null) { throw "No statistics" }
        return [pscustomobject]@{ RX = [int64]$stat.ReceivedBytes; TX = [int64]$stat.SentBytes }
    } catch {
        try {
            $nic = $NetAdapters | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
            if ($nic -eq $null) { throw "No adapter" }
            $normTarget = ($nic.InterfaceDescription -replace '[^A-Za-z0-9]', '').ToUpper()
            $raw = Get-CimInstance -ClassName Win32_PerfRawData_Tcpip_NetworkInterface |
                Where-Object {
                    $curr = ($_.Name -replace '[^A-Za-z0-9]', '').ToUpper()
                    $curr -eq $normTarget -or $_.Name -like "*$($nic.InterfaceDescription)*" -or $_.Name -like "*$Name*"
                } | Select-Object -First 1
            if ($raw) {
                $rx = $raw.PSObject.Properties['BytesReceivedPerSec'].Value
                if ($rx -eq $null) { $rx = $raw.PSObject.Properties['BytesReceivedPersec'].Value }
                $tx = $raw.PSObject.Properties['BytesSentPerSec'].Value
                if ($tx -eq $null) { $tx = $raw.PSObject.Properties['BytesSentPersec'].Value }
                if ($rx -ne $null -and $tx -ne $null) {
                    return [pscustomobject]@{ RX = [int64]$rx; TX = [int64]$tx }
                }
            }
        } catch {
            try {
                $counterBase = "\\Network Interface($Name)"
                $c = Get-Counter -Counter @("$counterBase\\Bytes Received/sec", "$counterBase\\Bytes Sent/sec") -ErrorAction Stop
                $rx = ($c.CounterSamples | Where-Object { $_.Path -like '*Bytes Received/sec' }).RawValue
                $tx = ($c.CounterSamples | Where-Object { $_.Path -like '*Bytes Sent/sec' }).RawValue
                if ($rx -ne $null -and $tx -ne $null) {
                    return [pscustomobject]@{ RX = [int64]$rx; TX = [int64]$tx }
                }
            } catch {
            }
        }
    }

    return [pscustomobject]@{ RX = $null; TX = $null }
}

function Test-IsNonLoopbackAddress {
    param(
        [string]$Address
    )

    if ([string]::IsNullOrWhiteSpace($Address)) {
        return $false
    }

    $normalized = $Address.Trim().Trim('[', ']')

    if ($normalized -match '^(127\.)') {
        return $false
    }
    if ($normalized -match '^(::1|::ffff:127\.|0:0:0:0:0:0:0:1)$') {
        return $false
    }
    if ($normalized -match '^fe80:') {
        return $false
    }

    return $true
}

function Get-ListeningPorts {
    param(
        [int]$MaxPorts = 30
    )

    $ports = New-Object 'System.Collections.Generic.HashSet[int]'

    try {
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        foreach ($listener in $listeners) {
            if (-not (Test-IsNonLoopbackAddress -Address $listener.Address.ToString())) { continue }
            [void]$ports.Add([int]$listener.Port)
        }
    } catch {
        try {
            $netstatOutput = netstat -an | Select-String -Pattern 'LISTENING'
            foreach ($line in $netstatOutput) {
                if ($line.Line -match '^\s*TCP\s+(\S+):(\d+)\s+\S+\s+LISTENING') {
                    $address = $matches[1]
                    $port = [int]$matches[2]
                    if (-not (Test-IsNonLoopbackAddress -Address $address)) { continue }
                    [void]$ports.Add($port)
                }
            }
        } catch {
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Failed to auto-detect listening ports: $($_.Exception.Message)"}
        }
    }

    $sorted = @()
    foreach ($port in $ports) {
        $sorted += $port
    }
    if ($sorted.Count -gt 0) {
        $sorted = $sorted | Sort-Object
        $sorted = @($sorted)
    }
    if ($sorted.Count -gt $MaxPorts) {
        $sorted = $sorted[0..($MaxPorts - 1)]
    }

    return $sorted
}

function Get-PortConnectionSample {
    param(
        [int[]]$Ports
    )

    $result = @{}
    if (-not $Ports -or $Ports.Count -eq 0) {
        return $result
    }

    foreach ($port in $Ports) {
        $result["$port"] = 0
    }

    $targetSet = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($port in $Ports) {
        [void]$targetSet.Add($port)
    }

    try {
        $connections = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections()
        foreach ($conn in $connections) {
            if ($conn.State -ne [System.Net.NetworkInformation.TcpState]::Established) { continue }
            $localPort = [int]$conn.LocalEndPoint.Port
            if (-not $targetSet.Contains($localPort)) { continue }
            if (-not (Test-IsNonLoopbackAddress -Address $conn.LocalEndPoint.Address.ToString())) { continue }
            $key = "$localPort"
            $result[$key]++
        }
    } catch {
        try {
            $netstatLines = netstat -an | Select-String -Pattern 'ESTABLISHED'
            foreach ($line in $netstatLines) {
                if ($line.Line -match '^\s*TCP\s+(\S+):(\d+)\s+(\S+):(\d+)\s+ESTABLISHED') {
                    $address = $matches[1]
                    $port = [int]$matches[2]
                    if (-not $targetSet.Contains($port)) { continue }
                    if (-not (Test-IsNonLoopbackAddress -Address $address)) { continue }
                    $key = "$port"
                    $result[$key]++
                }
            }
        } catch {
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Failed to sample port connections: $($_.Exception.Message)"}
        }
    }

    return $result
}

# Function to get the Custom Variables file path (inside the agent folder only)
function Get-CustomVarsPath {
    param (
        [string]$FileName
    )

    try {
        if ([string]::IsNullOrWhiteSpace($FileName) -or [System.IO.Path]::IsPathRooted($FileName)) {
            return $null
        }
        $baseDir = [System.IO.Path]::GetFullPath($ScriptPath).TrimEnd('\')
        $filePath = [System.IO.Path]::GetFullPath((Join-Path $baseDir $FileName))
        if (-not $filePath.StartsWith("$baseDir\", [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
            return $null
        }
        # Links are not followed
        $item = $filePath
        while ($item.Length -gt $baseDir.Length) {
            if ((Get-Item -LiteralPath $item -Force -ErrorAction Stop).Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                return $null
            }
            $item = [System.IO.Path]::GetDirectoryName($item)
        }
        return $filePath
    } catch {
        return $null
    }
}

# Configs
$SID = Get-ConfigValue -Key "SID" -Required
$CollectEveryXSeconds = Get-ConfigValue -Key "CollectEveryXSeconds" -DefaultValue "3"
$NetworkInterfaces = Get-ConfigValue -Key "NetworkInterfaces" -DefaultValue ""
$CheckServices = Get-ConfigValue -Key "CheckServices" -DefaultValue ""
$ConnectionPorts = Get-ConfigValue -Key "ConnectionPorts" -DefaultValue ""
$CheckDriveHealth = Get-ConfigValue -Key "CheckDriveHealth" -DefaultValue "0"
$CustomVars = Get-ConfigValue -Key "CustomVars" -DefaultValue "custom_variables.json"
$OutgoingPings = Get-ConfigValue -Key "OutgoingPings" -DefaultValue ""
$OutgoingPingsCount = Get-ConfigValue -Key "OutgoingPingsCount" -DefaultValue "20"
$DEBUG = Get-ConfigValue -Key "DEBUG" -DefaultValue "0"
$PingProcesses = @()

if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Starting HetrixTools Agent v$Version"}

# If SID is empty, exit
if ([string]::IsNullOrEmpty($SID)) {
    Write-Host "SID is empty. Exiting..."
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') SID is empty"}
    exit 1
}

# Start timers
$START = [datetime]::UtcNow
$tTIMEDIFF = 0

# Get current minute
$M = [int](Get-Date -Format 'mm')

# If minute is empty, set it to 0
if (-not $M) {
    $M = 0
}

# Clear debug log every day at midnight
if ((Get-Date).Hour -eq 0 -and (Get-Date).Minute -eq 0) {
    if (Test-Path $debugLog) {
        Remove-Item -Path $debugLog -Force
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Debug log cleared."}
    }
}

# Outgoing PING
if (-not [string]::IsNullOrEmpty($OutgoingPings)) {
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') OutgoingPings: $OutgoingPings"}

    $pingExe = Join-Path $env:SystemRoot 'System32\ping.exe'
    if (-not (Test-Path $pingExe)) { $pingExe = 'ping.exe' }

    $OutgoingPingsArray = $OutgoingPings -split '\|'
    foreach ($entry in $OutgoingPingsArray) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $parts = $entry -split ',', 2
        if ($parts.Count -lt 2) { continue }
        $targetName = $parts[0].Trim()
        $pingTarget = $parts[1].Trim()
        if ([string]::IsNullOrWhiteSpace($targetName) -or [string]::IsNullOrWhiteSpace($pingTarget)) { continue }
        $pingCount = 0
        if ($OutgoingPingsCount -match '^\d+$') { $pingCount = [int]$OutgoingPingsCount }
        if ($targetName -notmatch '^[A-Za-z0-9._-]+$' -or $pingTarget -notmatch '^[A-Za-z0-9.:_-]+$' -or $pingCount -lt 10 -or $pingCount -gt 40) {
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Invalid PING target or count value: $entry"}
            continue
        }
        try {
            $pingInfo = New-Object System.Diagnostics.ProcessStartInfo
            $pingInfo.FileName = $pingExe
            $pingInfo.Arguments = "$pingTarget -n $pingCount -w 1000"
            $pingInfo.UseShellExecute = $false
            $pingInfo.RedirectStandardOutput = $true
            $pingProcess = [System.Diagnostics.Process]::Start($pingInfo)
            $PingProcesses += [pscustomobject]@{ Name = $targetName; Target = $pingTarget; Process = $pingProcess; Output = $pingProcess.StandardOutput.ReadToEndAsync() }
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Started PING process ID $($pingProcess.Id) for $targetName ($pingTarget)"}
        } catch {
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Failed to start PING process for $targetName ($pingTarget): $($_.Exception.Message)"}
        }
    }
}

# Network adapters
$NetAdapters = @()
try {
    $NetAdapters = @(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetAdapter -ErrorAction Stop)
} catch {
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network adapters error: $($_.Exception.Message)"}
}

# Network interfaces
if (-not [string]::IsNullOrEmpty($NetworkInterfaces)) {
    # Use the network interfaces specified in settings
    $NetworkInterfacesArray = $NetworkInterfaces -split ','
} else {
    # Automatically detect the network interfaces
    $NetworkInterfacesArray = @(Get-ActiveNetworkInterfaces -Adapters $NetAdapters)
}

if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Interfaces: $($NetworkInterfacesArray -join ', ')"}

# Connection ports
$ConnectionPortsArray = @()
[int[]]$ConnectionPortsInt = @()
$Connections = @{}
$PortSampleCount = 0

if (-not [string]::IsNullOrWhiteSpace($ConnectionPorts)) {
    $ConnectionPortsArray = $ConnectionPorts -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' }
    if ($ConnectionPortsArray.Count -gt 0) {
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Using configured connection ports: $($ConnectionPortsArray -join ', ')"} 
    } elseif ($DEBUG -eq "1") {
        Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') No valid ports found in ConnectionPorts setting"
    }
} else {
    $autoPorts = Get-ListeningPorts
    if ($autoPorts.Count -gt 0) {
        $ConnectionPortsArray = $autoPorts | ForEach-Object { "$_" }
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Auto detected connection ports: $($ConnectionPortsArray -join ', ')"}
    } elseif ($DEBUG -eq "1") {
        Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') No external connection ports detected"
    }
}

if ($ConnectionPortsArray.Count -gt 0) {
    $ConnectionPortsInt = $ConnectionPortsArray | ForEach-Object { [int]$_ }
    foreach ($port in $ConnectionPortsArray) {
        $Connections[$port] = 0
    }
} elseif ($DEBUG -eq "1") {
    Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Port connection monitoring disabled (no ports configured or detected)"
}

# Initial network usage
$aRX = @{}
$aTX = @{}
$NicStatistics = Get-NicStatistics

# Loop through network interfaces
foreach ($NIC in $NetworkInterfacesArray) {
    try {
        $stats = Get-NicBytes -Name $NIC
        if ($stats.RX -ne $null) {
            $aRX[$NIC] = $stats.RX
            $aTX[$NIC] = $stats.TX
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Stats: $NIC - RX: $($aRX[$NIC]) - TX: $($aTX[$NIC])"}
        }
    } catch {
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Error: $NIC"}
    }
}

if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Stats: $($aRX -join ', ') - $($aTX -join ', ')"}

# Check processes/services
if (-not [string]::IsNullOrEmpty($CheckServices)) {
    $SRVCSR = @{}
    $CheckServicesArray = $CheckServices -split ','
    foreach ($serviceName in $CheckServicesArray) {
        $serviceStatus = Check-ProcessOrService -Name $serviceName
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Service: $serviceName - Status: $serviceStatus"}
        if ($SRVCSR.ContainsKey($serviceName)) {
            $SRVCSR[$serviceName] += $serviceStatus
        } else {
            $SRVCSR[$serviceName] = $serviceStatus
        }
    }
}

# Calculate how many data sample loops
$RunTimes = [math]::Floor(60 / $CollectEveryXSeconds)

if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') RunTimes: $RunTimes"}

# Start the CPU and disk time counters
$cpuSample = $null
$diskSample = $null
try {
    $counterSamples = Get-CounterSamples
    $cpuSample = $counterSamples['CPU']
    $diskSample = $counterSamples['Disk']
} catch {
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU and disk counters error: $($_.Exception.Message)"}
}
$cpuLast = $cpuSample
$diskLast = $diskSample
$cpuPrev = $cpuSample
$diskPrev = $diskSample
$cpuFirst = $null
$diskFirst = $null

# Collect data loop
$LoopStart = [datetime]::UtcNow
for ($X = 1; $X -le $RunTimes; $X++) {
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Start Loop: $X"}

    # Wait for the next data sample
    $loopWait = ($LoopStart.AddSeconds($X * $CollectEveryXSeconds) - [datetime]::UtcNow).TotalMilliseconds
    if ($loopWait -ge 1) {
        Start-Sleep -Milliseconds $loopWait
    }

    # Retrieve CPU and Disk usage
    $cpuUsage = 0
    $diskTime = 0
    try {
        $counterSamples = Get-CounterSamples
        if ($null -ne $counterSamples['CPU']) {
            $cpuUsage = Get-CounterValue -First $cpuPrev -Last $counterSamples['CPU']
            $cpuPrev = $counterSamples['CPU']
        }
        if ($null -ne $counterSamples['Disk']) {
            $diskTime = Get-CounterValue -First $diskPrev -Last $counterSamples['Disk']
            $diskPrev = $counterSamples['Disk']
        }
    } catch {
    }

    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Usage: $cpuUsage - Disk Time: $diskTime"}

    if ($ConnectionPortsInt.Count -gt 0) {
        $connectionSample = Get-PortConnectionSample -Ports $ConnectionPortsInt
        foreach ($port in $ConnectionPortsArray) {
            if ($connectionSample.ContainsKey($port)) {
                $Connections[$port] += $connectionSample[$port]
            }
        }
        $PortSampleCount++
        if ($DEBUG -eq "1") {
            $sampleDebug = ($ConnectionPortsArray | ForEach-Object {
                $value = if ($connectionSample.ContainsKey($_)) { $connectionSample[$_] } else { 0 }
                "$_,$value"
            }) -join ';'
            Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Port sample: $sampleDebug"
        }
    }

    # Check if the minute has changed, so we can end the loop
    $MM = [int](Get-Date -Format 'mm')

    # If minute is empty or zero, set it to 0
    if (-not $MM) {
        $MM = 0
    }

    # CPU and disk usage are measured between the first and the last data sample of the minute
    if ($X -eq 1 -or $MM -eq $M) {
        if ($null -eq $cpuFirst) {
            $cpuFirst = $cpuPrev
        } else {
            $cpuSample = $cpuFirst
        }
        if ($null -eq $diskFirst) {
            $diskFirst = $diskPrev
        } else {
            $diskSample = $diskFirst
        }
        $cpuLast = $cpuPrev
        $diskLast = $diskPrev
    }

    # Compare the current minute with the initial minute ($M)
    if ($MM -ne $M) {
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Break Loop: $X"}
        break
    }
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') End Loop: $X"}
}

# Get Win32_OperatingSystem
$Win32_OperatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem

# Get the OS name
$osName = $Win32_OperatingSystem.Caption
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') OS Name: $osName"}
$osName = Encode-Base64 -InputString $osName

# Get the OS version
$osVersion = $Win32_OperatingSystem.Version
$buildLabEx = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion").BuildLabEx
if ($buildLabEx) {
    $osVersion += ",$buildLabEx"
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') OS Version: $osVersion"}
$osVersion = Encode-Base64 -InputString $osVersion

# Get the hostname
$hostname = $env:COMPUTERNAME
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Hostname: $hostname"}
$hostname = Encode-Base64 -InputString $hostname

# Get current time
$time = Get-Date -Format "yyyy-MM-dd HH:mm:ss zzz"
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Time: $time"}
$time = Encode-Base64 -InputString $time

# Get Reboot Required
$needsRestart = "0"
if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
    $needsRestart = "1"
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Reboot Required: $needsRestart"}

# Get the system uptime
$uptime = $Win32_OperatingSystem.LastBootUpTime
$uptime = [math]::Round((New-TimeSpan -Start $uptime -End (Get-Date)).TotalSeconds, 0)
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Uptime: $uptime"}

# Get the CPU information
$sysInfo = Get-CimInstance -ClassName Win32_Processor -Property Name, NumberOfCores, NumberOfLogicalProcessors, CurrentClockSpeed

# Get the CPU model
$cpuModel = $sysInfo[0].Name
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Model: $cpuModel"}
$cpuModel = Encode-Base64 -InputString $cpuModel

# Get the CPU sockets
$cpuSockets = ($sysInfo | Measure-Object).Count
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Sockets: $cpuSockets"}

# Get the number of CPU cores
$cpuCores = $sysInfo.NumberOfCores
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Cores: $cpuCores"}

# Get the number of CPU threads
$cpuThreads = $sysInfo.NumberOfLogicalProcessors
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Threads: $cpuThreads"}

# Get the CPU Frequency
$cpuFreq = [math]::Round(($sysInfo | Measure-Object -Property CurrentClockSpeed -Average).Average)
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Frequency: $cpuFreq"}

# Calculate CPU Usage
$cpuUsage = Get-CounterValue -First $cpuSample -Last $cpuLast
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CPU Usage: $cpuUsage"}

# Get the disk I/O wait time
$diskTime = Get-CounterValue -First $diskSample -Last $diskLast
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disk Time: $diskTime"}

# Get the total RAM
$totalMemory = $Win32_OperatingSystem.TotalVisibleMemorySize * 1024
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Total Memory: $totalMemory"}

# Get the free RAM
$freeMemory = $Win32_OperatingSystem.FreePhysicalMemory * 1024
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Free Memory: $freeMemory"}

# Calculate used memory
$usedMemory = $totalMemory - $freeMemory
$usedMemory = [math]::Round(($usedMemory / $totalMemory) * 100, 2)
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Used Memory: $usedMemory"}

# Get swap (paging file) information
$swapInfo = Get-CimInstance -ClassName Win32_PageFileUsage

# Get the total swap size
$totalSwapSize = ($swapInfo | Measure-Object -Property AllocatedBaseSize -Sum).Sum * 1024 * 1024
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Total Swap Size: $totalSwapSize"}

# Get the used swap size
$usedSwapSize = ($swapInfo | Measure-Object -Property CurrentUsage -Sum).Sum * 1024 * 1024
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Used Swap Size: $usedSwapSize"}

# Calculate swap usage percentage
if($totalSwapSize -and $usedSwapSize -and ($totalSwapSize -is [int] -or $totalSwapSize -is [double]) -and ($usedSwapSize -is [int] -or $usedSwapSize -is [double])) {
    $swapUsage = [math]::Round(($usedSwapSize / $totalSwapSize) * 100, 2)
} else {
    $swapUsage = 0
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Swap Usage: $swapUsage"}

# Get disk information and usage details
$disksInfo = Get-CimInstance -ClassName Win32_LogicalDisk | Where-Object { $_.DriveType -eq 3 }
$allDiskData = @()
foreach ($disk in $disksInfo) {
    try {
        $diskUsage = Get-PSDrive -Name $disk.DeviceID.Substring(0,1)
        $totalSize = $disk.Size
        $usedSize = $disk.Size - $disk.FreeSpace

        # Format and add the disk data
        $diskData = "$($disk.DeviceID),$($totalSize),$($usedSize),$($disk.FreeSpace)"
        $allDiskData += $diskData
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disk Data: $diskData"}
    } catch {
        # Ignore any errors for unavailable disks
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disk Error: $disk"}
    }
}

# Join all disk data into a single string
$disks = ($allDiskData -join ';') + ';'
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disks: $disks"}
$disks = Encode-Base64 -InputString $disks

# Disk Health
$DH = ""
if ($CheckDriveHealth -eq "1") {
    $driveMediaTypes = @{ 0 = "Unspecified"; 3 = "HDD"; 4 = "SSD"; 5 = "SCM" }
    $driveMediaTypeDefault = "Unspecified"
    if ([Environment]::OSVersion.Version.Major -lt 10) {
        # Names used by older Windows versions
        $driveMediaTypes = @{ 0 = "UnSpecified"; 3 = "HDD"; 4 = "SSD" }
        $driveMediaTypeDefault = "UnSpecified"
    }
    $driveHealthStatuses = @{ 0 = "Healthy"; 1 = "Warning"; 2 = "Unhealthy"; 5 = "Unknown" }
    $driveOperationalStatuses = @{
        1 = "Other"; 2 = "OK"; 3 = "Degraded"; 4 = "Stressed"; 5 = "Predictive Failure"; 6 = "Error"
        7 = "Non-Recoverable Error"; 8 = "Starting"; 9 = "Stopping"; 10 = "Stopped"; 11 = "In Service"
        12 = "No Contact"; 13 = "Lost Communication"; 14 = "Aborted"; 15 = "Dormant"
        16 = "Supporting Entity in Error"; 17 = "Completed"; 18 = "Power Mode"; 19 = "Relocating"
        53252 = "Failed Media"; 53253 = "Split"; 53254 = "Stale Metadata"; 53255 = "IO Error"
        53256 = "Unrecognized Metadata"; 53269 = "Removing From Pool"; 53270 = "In Maintenance Mode"
        53271 = "Updating Firmware"; 53272 = "Device Hardware Error"; 53273 = "Not Usable"
        53274 = "Transient Error"; 53276 = "Starting Maintenance Mode"; 53277 = "Stopping Maintenance Mode"
        53285 = "Threshold Exceeded"; 53286 = "Abnormal Latency"
    }
    $CheckDriveHealth = Get-CimInstance -Namespace root/Microsoft/Windows/Storage -ClassName MSFT_PhysicalDisk
    foreach ($disk in $CheckDriveHealth) {
        $wearLevel = 0
        $powerCycleCount = 0
        $powerOnHours = 0
        $unsafeShutdownCount = 0
        $writeErrorsTotal = 0
        $writeErrorsCorrected = 0
        $writeErrorsUncorrected = 0
        $temperature = 0
        try {
            $reliabilityData = Get-CimAssociatedInstance -InputObject $disk -ResultClassName MSFT_StorageReliabilityCounter
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disk Health: $($disk.DeviceID) - $($reliabilityData.Wear) - $($reliabilityData.PowerCycleCount) - $($reliabilityData.PowerOnHours) - $($reliabilityData.StartStopCycleCount) - $($reliabilityData.WriteErrorsTotal) - $($reliabilityData.WriteErrorsCorrected) - $($reliabilityData.WriteErrorsUncorrected) - $($reliabilityData.Temperature)"}
            if ($reliabilityData) {
                $wearLevel = $reliabilityData.Wear
                $powerCycleCount = $reliabilityData.PowerCycleCount
                $powerOnHours = $reliabilityData.PowerOnHours
                $unsafeShutdownCount = $reliabilityData.StartStopCycleCount
                $writeErrorsTotal = $reliabilityData.WriteErrorsTotal
                $writeErrorsCorrected = $reliabilityData.WriteErrorsCorrected
                $writeErrorsUncorrected = $reliabilityData.WriteErrorsUncorrected
                $temperature = $reliabilityData.Temperature
            }
        } catch {
            # Ignore any errors for unavailable disks
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Disk Health Error: $disk"}
        }
        $mediaType = Get-DriveStatusName -Names $driveMediaTypes -Code $disk.CimInstanceProperties['MediaType'].Value -DefaultName $driveMediaTypeDefault
        $healthStatus = Get-DriveStatusName -Names $driveHealthStatuses -Code $disk.CimInstanceProperties['HealthStatus'].Value -DefaultName "Unknown"
        $operationalStatus = @()
        foreach ($status in $disk.CimInstanceProperties['OperationalStatus'].Value) {
            $statusName = Get-DriveStatusName -Names $driveOperationalStatuses -Code $status -DefaultName ""
            if ($statusName) {
                $operationalStatus += $statusName
            } else {
                $operationalStatus = @("Unknown") + $operationalStatus
            }
        }
        $DH += "$($disk.DeviceId),$mediaType,$($disk.FriendlyName),$($disk.SerialNumber),$operationalStatus,$healthStatus,$wearLevel,$powerCycleCount,$powerOnHours,$unsafeShutdownCount,$writeErrorsTotal,$writeErrorsCorrected,$writeErrorsUncorrected,$temperature;"
    }
    $DH = Encode-Base64 -InputString $DH
}

# Total network usage and IP addresses
$RX = 0
$TX = 0
$NICS = ""
$IPv4 = ""
$IPv6 = ""
$tTIMEDIFF = ([datetime]::UtcNow - $START).TotalSeconds
$NicStatistics = Get-NicStatistics
$NetIPAddresses = @()
try {
    $NetIPAddresses = @(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetIPAddress -ErrorAction Stop)
} catch {
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') IP addresses error: $($_.Exception.Message)"}
}
# Loop through network interfaces
foreach ($NIC in $NetworkInterfacesArray) {
    try {
        $adapterStats = Get-NicBytes -Name $NIC

        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Stats: $NIC - RX: $($adapterStats.RX) - TX: $($adapterStats.TX)"}

        if ($adapterStats.RX -ne $null) {
            $rxDiff = $adapterStats.RX - $aRX[$NIC]
            $RX = [math]::Round($rxDiff / $tTIMEDIFF, 0)

            $txDiff = $adapterStats.TX - $aTX[$NIC]
            $TX = [math]::Round($txDiff / $tTIMEDIFF, 0)

            # Add the RX and TX values to the string
            $NICS += "$NIC,$RX,$TX;"

            # Individual NIC IP addresses
            $ipv4Addresses = ($NetIPAddresses | Where-Object { $_.InterfaceAlias -eq $NIC -and $_.AddressFamily -eq 2 } | Where-Object {
                ($_ -ne $null) -and ($_.IPAddress -match '^(?!10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.)')
            }).IPAddress -join ","
            if ($NetAdapters | Where-Object { $_.Name -eq $NIC }) {
                $ipv6Addresses = ($NetIPAddresses | Where-Object { $_.InterfaceAlias -eq $NIC -and $_.AddressFamily -eq 23 } | Where-Object {
                    ($_ -ne $null) -and ($_.IPAddress -notmatch '^(fe80::|fd00::|fc00::)')
                }).IPAddress -join ","
                if (!$ipv6Addresses) {
                    $ipv6Addresses = ""
                }
            } else {
                $ipv6Addresses = ""
            }
            $IPv4 += "$NIC,$ipv4Addresses;"
            $IPv6 += "$NIC,$ipv6Addresses;"
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Stats: $NIC - RX: $RX - TX: $TX - IPv4: $ipv4Addresses - IPv6: $ipv6Addresses"}
        }
    } catch {
        # Ignore any errors for unavailable NICs
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Network Error: $NIC"}
    }
}
$NICS = Encode-Base64 -InputString $NICS
$IPv4 = Encode-Base64 -InputString $IPv4
$IPv6 = Encode-Base64 -InputString $IPv6

$CONN = ""
if ($ConnectionPortsArray.Count -gt 0) {
    foreach ($port in $ConnectionPortsArray) {
        $average = if ($PortSampleCount -gt 0) {
            [math]::Round($Connections[$port] / $PortSampleCount, 0)
        } else {
            0
        }
        $CONN += "$port,$average;"
    }
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Port connections: $CONN"}
    $CONN = Encode-Base64 -InputString $CONN
}

# Check processes/services
$SRVCS = ""
if (-not [string]::IsNullOrEmpty($CheckServices)) {
    foreach ($serviceName in $CheckServicesArray) {
        $serviceStatus = Check-ProcessOrService -Name $serviceName
        if ($SRVCSR.ContainsKey($serviceName)) {
            $SRVCSR[$serviceName] += $serviceStatus
        } else {
            $SRVCSR[$serviceName] = $serviceStatus
        }
        # Append to the SRVCS string based on the status
        if ($SRVCSR[$serviceName] -eq 0) {
            $SRVCS += "$serviceName,0;"
        } else {
            $SRVCS += "$serviceName,1;"
        }
    }
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Services: $SRVCS"}
$SRVCS = Encode-Base64 -InputString $SRVCS

# Outgoing PING
$OPING = ""
if ($PingProcesses.Count -gt 0) {
    $pingTimeout = 30
    if ($OutgoingPingsCount -match '^\d+$') {
        $countForTimeout = [int]$OutgoingPingsCount
        if ($countForTimeout -gt 0) {
            $pingTimeout = [math]::Min(60, $countForTimeout + 10)
        }
    }
    if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Waiting for PING processes (timeout ${pingTimeout}s)"}
    $pingDeadline = [datetime]::UtcNow.AddSeconds($pingTimeout)
    $pingJoined = ""
    foreach ($ping in $PingProcesses) {
        try {
            $pingWait = [int][math]::Max(0, ($pingDeadline - [datetime]::UtcNow).TotalMilliseconds)
            if (-not $ping.Process.WaitForExit($pingWait)) {
                if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') PING process $($ping.Process.Id) timed out"}
                $ping.Process.Kill()
                continue
            }
            $pingOutput = $ping.Output.Result -split "`r?`n"
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') PING_OUTPUT:`n$($pingOutput -join "`n")"}

            $packetLoss = $null
            foreach ($line in $pingOutput) {
                if ($line -match '\((\d+)%') {
                    $packetLoss = $matches[1]
                    break
                }
            }
            if ([string]::IsNullOrEmpty($packetLoss)) {
                if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Unable to extract packet loss"}
                continue
            }

            $avgRtt = 0
            foreach ($line in $pingOutput) {
                if ($line -match 'Average\s*=\s*(\d+)ms') {
                    $avgRtt = [int]$matches[1] * 1000
                    break
                }
            }
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') PACKET_LOSS: $packetLoss - AVG_RTT: $avgRtt"}

            $pingJoined += "$($ping.Name),$($ping.Target),$packetLoss,$avgRtt;"
        } catch {
            if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') PING error for $($ping.Name): $($_.Exception.Message)"}
        }
    }
    $OPING = Encode-Base64 -InputString $pingJoined
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') OPING: $OPING"}

# Custom Variables
$CV = ""
$CustomVarsPath = Get-CustomVarsPath -FileName $CustomVars
if ($CustomVarsPath) {
    try {
        if (([System.IO.FileInfo]$CustomVarsPath).Length -le 262144) {
            $CV = Encode-Base64 -InputString ([System.IO.File]::ReadAllText($CustomVarsPath))
        }
    } catch {
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Failed to read Custom Variables: $($_.Exception.Message)"}
    }
}
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') CV: $CV"}

# Create a custom object with all the data
$Data = [PSCustomObject]@{
    version = $Version
    SID = $SID
    os = $osName
    kernel = $osVersion
    hostname = $hostname
    time = $time
    reqreboot = $needsRestart
    uptime = $uptime
    cpumodel = $cpuModel
    cpusockets = $cpuSockets
    cpucores = $cpuCores
    cputhreads = $cpuThreads
    cpuspeed = $cpuFreq
    cpu = $cpuUsage
    wa = $diskTime
    ramsize = $totalMemory
    ram = $usedMemory
    ramswapsize = $totalSwapSize
    ramswap = $swapUsage
    disks = $disks
    nics = $NICS
    ipv4 = $IPv4
    ipv6 = $IPv6
    conn = $CONN
    serv = $SRVCS
    cust = $CV
    oping = $OPING
    dh = $DH
}

# Convert the custom object to JSON
$Data = $Data | ConvertTo-Json
if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Data: $Data"}

# Send the data a few seconds into the next minute
$postWait = ($START.AddTicks(-($START.Ticks % [TimeSpan]::TicksPerMinute)).AddSeconds(63) - [datetime]::UtcNow).TotalMilliseconds
if ($postWait -ge 1) {
    Start-Sleep -Milliseconds $postWait
}
$APIURL = "https://sm.hetrixtools.net/win/"
$Headers = @{}
$ContentType = 'application/json; charset=utf-8'
$MaxRetries = 3
$Timeout = 15
$RetryCount = 0
$Success = $false
while ($RetryCount -lt $MaxRetries -and -not $Success) {
    try {
        $startTime = Get-Date
        $Response = Invoke-RestMethod -Uri $APIURL -Method Post -Headers $Headers -ContentType $ContentType -Body $Data -TimeoutSec $Timeout -ErrorAction Stop
        $endTime = Get-Date
        $responseTime = [math]::Round(($endTime - $startTime).TotalMilliseconds, 0)
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Response: $Response | Status: 200 | Time: ${responseTime}ms"}
        $Success = $true
    } catch {
        $errorMessage = "Exception: $($_.Exception.Message)"
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
            $errorMessage += " | Status Code: $statusCode"
        }
        if ($_.Exception.InnerException) {
            $errorMessage += " | Inner Exception: $($_.Exception.InnerException.Message)"
        }
        if ($DEBUG -eq "1") {Add-Content -Path $debugLog -Value "$ScriptStartTime-$(Get-Date -Format '[yyyy-MM-dd HH:mm:ss]') Error: $errorMessage | Attempt: $($RetryCount + 1) of $MaxRetries"}
        $RetryCount++
        if ($RetryCount -ne $MaxRetries) {
            Start-Sleep -Seconds 1
        }
    }
}

