#requires -Version 5.1
# pingpongman - PowerShell adaptation of https://github.com/upa/deadman.
#
# MIT License
#
# Copyright (c) 2018  Interop Tokyo ShowNet NOC team
# Copyright (c) 2024 Phil Huang (pichuang)
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
# Only this file is required. Search for Setting below to edit your targets.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'AsyncMode', Justification = 'Legacy switch intentionally has no effect.')]
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$ConfigFile,
    [Alias('s')][ValidateRange(1, 2147483647)][int]$Scale = 10,
    [Alias('a')][switch]$AsyncMode,
    [switch]$Sync,
    [Alias('b')][switch]$BlinkArrow,
    [Alias('l')][string]$LogDir,
    [ValidateRange(0.01, 86400)][double]$Interval = 1,
    [ValidateRange(0.01, 86400)][Nullable[double]]$Timeout,
    [Alias('h')][switch]$Help
)

# ==================== Setting ====================
# Edit the targets below, save this file, then run it. No .conf file is needed.
# An explicit -ConfigFile replaces these settings; no file is loaded by default.
$script:EmbeddedConfig = @'
# Format: name HOST [via=tcp|http|https|dns port=N] [options] [parameter]
localhost 127.0.0.1
localhost-v6 ::1
---
blackair-icmp  ifconfig.blackair.io
blackair-tcp   ifconfig.blackair.io via=tcp port=443
blackair-http  ifconfig.blackair.io/,200 via=http port=80
blackair-https ifconfig.blackair.io via=https port=443 cert=verify
blackair-https ifconfig.blackair.io/ip,. via=https port=443 cert=verify
---
# Intentional DNS failure: the reserved .invalid name has no A records.
fail-dns 1.1.1.1 via=dns port=53 no-such-host.invalid,*
# Intentional wrong port: expect refusal/timeout unless a service uses port 81.
# Fix by using the service's actual port (443 for the successful TCP sample).
fail-port ifconfig.blackair.io via=tcp port=81
---
# Uncomment and replace these endpoints for your environment.
# database db.example.com via=tcp port=1433
# health localhost/health,200 via=http port=8080
# blocked 192.0.2.1 via=tcp port=443 expect=fail
'@
# ================== End Setting ==================

$script:HttpWireEncoding = [Text.Encoding]::GetEncoding(28591)
$script:AcceptAnyProbeCertificate = $null
$script:ConnectCompletionCallback = & {
    # An interpreted .NET delegate records completion without a PowerShell runspace.
    $task = [Linq.Expressions.Expression]::Parameter([Threading.Tasks.Task], 'task')
    $state = [Linq.Expressions.Expression]::Parameter([object], 'state')
    $clock = [Linq.Expressions.Expression]::Convert($state, [Diagnostics.Stopwatch])
    $stop = [Linq.Expressions.Expression]::Call($clock, 'Stop', [type[]]@())
    $awaiter = [Linq.Expressions.Expression]::Call($task, 'GetAwaiter', [type[]]@())
    $result = [Linq.Expressions.Expression]::Call($awaiter, 'GetResult', [type[]]@())
    [Linq.Expressions.Expression]::Lambda([Action[Threading.Tasks.Task, object]],
        [Linq.Expressions.Expression]::Block([Linq.Expressions.Expression[]]@($stop, $result)),
        [Linq.Expressions.ParameterExpression[]]@($task, $state)).Compile($true)
}

enum PingErrorCode { Success = 0; Failed = -1 }

class PingResult {
    [bool]$Success = $false
    [PingErrorCode]$ErrorCode = [PingErrorCode]::Failed
    [double]$RTT = 0
    [int]$TTL = 0
    [int]$StatusCode = 0
    [string]$Detail = 'Not probed'
    PingResult() {}
    PingResult([bool]$success, [PingErrorCode]$code, [double]$rtt, [int]$ttl) {
        $this.Success = $success
        $this.ErrorCode = $code
        $this.RTT = $rtt
        $this.TTL = $ttl
    }
}

class Separator {}

class PingTarget {
    [string]$Name
    [string]$LogName
    [string]$Address
    [string]$Protocol = 'icmp'
    [int]$TcpPort = 0
    [string]$Path
    [string]$ExpectedResponse
    [string]$Expect = 'ok'
    [string]$Cert
    [string]$Sni
    [string]$DnsName
    [string]$DnsPrefix
    [byte[]]$DnsQuestion
    [bool]$State = $false
    [int]$Sent = 0
    [int]$Loss = 0
    [double]$LossRate = 0
    [double]$RTT = 0
    [double]$Total = 0
    [double]$Average = 0
    [int]$TTL = 0
    [int]$StatusCode = 0
    [string]$Detail = 'Not probed'
    [int]$RttScale = 10
    [int]$HistoryLimit = 256
    [System.Collections.Generic.List[string]]$ResultHistory
    # One retained operation per target bounds uncancellable legacy DNS work.
    [object]$Pending

    PingTarget([string]$name, [string]$address) {
        $this.Name = $name
        $this.LogName = $name
        $this.Address = $address
        $this.ResultHistory = [System.Collections.Generic.List[string]]::new()
    }
    [string] GetResultChar([PingResult]$result) {
        if (-not $result.Success) { return 'X' }
        if ($this.RttScale -le 0) { throw 'RTT scale must be positive.' }
        if ($result.RTT -ge (7.0 * $this.RttScale)) { return '8' }
        $bucket = [int][Math]::Floor([Math]::Max(0.0, $result.RTT) / $this.RttScale)
        return [string]($bucket + 1)
    }
    [string] GetDisplayAddress([int]$limit) {
        $head = ''
        $tail = ''
        if ($this.Expect -eq 'fail') { $head = '!' }
        if ($this.TcpPort -gt 0) {
            $tail = ":$($this.TcpPort)"
            if ($this.Address.Contains(':')) { $head += '['; $tail = ']' + $tail }
        }
        $addressWidth = [Math]::Max(0, $limit - $head.Length - $tail.Length)
        $text = $this.Address
        if ($text.Length -gt $addressWidth) {
            if ($addressWidth -le 2) { $text = '.' * $addressWidth }
            else {
                $left = [int][Math]::Ceiling(($addressWidth - 2) / 2.0)
                $right = $addressWidth - 2 - $left
                $text = $text.Substring(0, $left) + '..' + $text.Substring($text.Length - $right)
            }
        }
        return $head + $text + $tail
    }
    [void] ConsumeResult([PingResult]$result) {
        $this.Sent++
        $this.State = $result.Success
        $this.StatusCode = $result.StatusCode
        $this.Detail = $result.Detail
        $this.RTT = 0
        $this.TTL = 0
        if ($this.Expect -eq 'fail') {
            $this.State = -not $result.Success
            if ($result.Success) { $this.Detail = 'Unexpected success' }
            else { $this.Detail = "Expected failure: $($result.Detail)" }
        } elseif ($result.Success) {
            $this.RTT = $result.RTT
            $this.TTL = $result.TTL
        }
        if ($this.State) {
            $this.Total += $this.RTT
        } else {
            $this.Loss++
        }
        $successes = $this.Sent - $this.Loss
        if ($successes -gt 0) { $this.Average = $this.Total / $successes }
        $this.LossRate = 100.0 * $this.Loss / $this.Sent
        $historyChar = 'X'
        if ($this.State) {
            if ($this.Expect -eq 'fail') { $historyChar = '-' }
            else { $historyChar = $this.GetResultChar($result) }
        }
        $this.ResultHistory.Insert(0, $historyChar)
        if ($this.HistoryLimit -lt 1) { throw 'History limit must be positive.' }
        if ($this.ResultHistory.Count -gt $this.HistoryLimit) {
            $this.ResultHistory.RemoveRange($this.HistoryLimit, $this.ResultHistory.Count - $this.HistoryLimit)
        }
    }
    [void] Refresh() {
        $this.State = $false
        $this.Sent = 0
        $this.Loss = 0
        $this.LossRate = 0
        $this.RTT = 0
        $this.Total = 0
        $this.Average = 0
        $this.TTL = 0
        $this.StatusCode = 0
        $this.Detail = 'Not probed'
        $this.ResultHistory.Clear()
    }
}

function Get-DnsQuestion {
    param([string]$Name)
    $question = [System.Collections.Generic.List[byte]]::new()
    foreach ($label in ($Name -creplace '\.$', '' -split '\.')) {
        if ($label.Length -lt 1 -or $label.Length -gt 63) { throw 'Invalid DNS label length.' }
        $question.Add([byte]$label.Length)
        $question.AddRange([Text.Encoding]::ASCII.GetBytes($label))
    }
    $question.Add(0)
    if ($question.Count -gt 255) { throw 'DNS query name exceeds 255 wire bytes.' }
    $question.AddRange([byte[]]@(0, 1, 0, 1))
    return ,$question.ToArray()
}

function Read-PingPongManConfig {
    [CmdletBinding(DefaultParameterSetName = 'File')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'File')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Text')][AllowEmptyString()][string]$Text,
        [ValidateRange(1, 2147483647)][int]$RttScale = 10
    )
    $source = 'EmbeddedConfig'
    if ($PSCmdlet.ParameterSetName -eq 'File') {
        $source = $Path
        $Text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
    }
    $targets = [System.Collections.Generic.List[object]]::new()
    $names = @{}
    $lineNumber = 0
    foreach ($raw in ($Text -split '\r?\n')) {
        $lineNumber++
        $line = ($raw -replace ';\s*#.*$', '').Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $context = "${source}:${lineNumber}"
        if ($line -match '[^\x20-\x7e\t]') { throw "${context}: Use printable ASCII only." }
        if ($line -match '^-{3,}$') { $targets.Add([Separator]::new()); continue }
        $parts = $line -split '\s+'
        if ($parts.Count -lt 2) { throw "${context}: Expected name HOST [via=TYPE port=N]." }
        $name = $parts[0]
        if ($name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$' -or
            $name.EndsWith('.') -or $name -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
            throw "${context}: Invalid target name '$name' (use a safe filename, 1..64 ASCII characters)."
        }
        $names[$name] = $true
        $options = @{}
        $parameter = $null
        for ($index = 2; $index -lt $parts.Count; $index++) {
            $option = $parts[$index]
            $pair = $option -split '=', 2
            if ($pair.Count -eq 1) {
                if ($null -ne $parameter) { throw "${context}: Expected at most one positional parameter." }
                $parameter = $option
            } else {
                $key = $pair[0]
                if ($key -cnotin @('via', 'port', 'cert', 'expect')) {
                    throw "${context}: Unsupported option '$key'; use via=TYPE port=N for service checks."
                }
                if ($options.ContainsKey($key)) { throw "${context}: Duplicate option '$key'." }
                $options[$key] = $pair[1]
            }
        }
        $address = $parts[1]
        if ($address -match '^[a-z][a-z0-9+.-]*://') {
            throw "${context}: URLs are not supported; use HOST/PATH,CODE via=http port=N or HOST[/PATH,TEXT] via=https port=N."
        }
        $protocol = 'icmp'
        $port = 0
        if ($options.ContainsKey('via')) {
            $protocol = $options.via
            if ($protocol -cnotin @('tcp', 'http', 'https', 'dns')) {
                throw "${context}: Unsupported via='$protocol'; omit via= for ICMP or use via=tcp|http|https|dns port=N."
            }
            if (-not $options.ContainsKey('port') -or $options.port -notmatch '^0*([0-9]{1,5})$' -or
                -not [int]::TryParse($Matches[1], [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
                throw "${context}: via=$protocol requires an explicit port=1..65535."
            }
        } elseif ($options.ContainsKey('port')) {
            throw "${context}: port= requires via=tcp|http|https|dns."
        }
        $expect = 'ok'
        if ($options.ContainsKey('expect')) {
            $expect = $options.expect
            if ($expect -cnotin @('ok', 'fail')) { throw "${context}: expect= must be ok or fail." }
        }
        if ($options.ContainsKey('cert') -and $protocol -ne 'https') {
            throw "${context}: cert= requires via=https."
        }
        if ($null -ne $parameter -and $protocol -notin @('https', 'dns')) {
            throw "${context}: $protocol does not accept a positional parameter."
        }

        $path = ''
        $expectedResponse = ''
        $slash = $address.IndexOf('/')
        if ($protocol -eq 'http' -or ($protocol -eq 'https' -and $slash -ge 0)) {
            $comma = $address.IndexOf(',', [Math]::Max(0, $slash))
            if ($slash -lt 1 -or $comma -le $slash -or $comma -eq ($address.Length - 1)) {
                $syntax = 'HOST/PATH,CODE'
                if ($protocol -eq 'https') { $syntax = 'HOST/PATH,TEXT' }
                throw "${context}: via=$protocol requires $syntax."
            }
            $path = $address.Substring($slash, $comma - $slash)
            $expectedResponse = $address.Substring($comma + 1)
            if ($protocol -eq 'http' -and $expectedResponse -notmatch '^[1-5][0-9]{2}$') {
                throw "${context}: via=http requires an expected status code from 100 to 599."
            }
            $address = $address.Substring(0, $slash)
        } elseif ($slash -ge 0) {
            throw "${context}: Paths are only allowed with via=http or via=https."
        }
        if ($address.StartsWith('[') -or $address.EndsWith(']')) {
            if ($port -eq 0 -or $address -notmatch '^\[([^\[\]]*:[^\[\]]*)\]$') {
                throw "${context}: Brackets are only allowed around IPv6 service addresses."
            }
            $address = $Matches[1]
        }
        $ip = $null
        if (-not [System.Net.IPAddress]::TryParse($address, [ref]$ip) -and (
            $address -match '[:/\\\[\]?#@,=]' -or [Uri]::CheckHostName($address) -ne [UriHostNameType]::Dns -or
            $address -match '^[\d.]+$')) {
            throw "${context}: Invalid hostname or IP address '$address'."
        }
        $target = [PingTarget]::new($name, $address)
        $target.Protocol = $protocol
        $target.TcpPort = $port
        $target.Path = $path
        $target.ExpectedResponse = $expectedResponse
        $target.Expect = $expect
        $target.RttScale = $RttScale
        if ($protocol -eq 'https') {
            $target.Cert = 'skip'
            if ($options.ContainsKey('cert')) {
                if ($options.cert -cnotin @('verify', 'skip')) { throw "${context}: cert= must be verify or skip." }
                $target.Cert = $options.cert
            }
            if ($parameter -like '*,*') { throw "${context}: via=https expects one SNI name without commas." }
            $target.Sni = $parameter
        } elseif ($protocol -eq 'dns') {
            if ($parameter -notmatch '^([^,]+),([^,]+)$') {
                throw "${context}: via=dns requires a NAME,PREFIX parameter."
            }
            $target.DnsName = $Matches[1]
            $target.DnsPrefix = $Matches[2]
            try { $target.DnsQuestion = Get-DnsQuestion $target.DnsName }
            catch {
                throw "${context}: via=dns requires a valid query name. $($_.Exception.Message)"
            }
        }
        $targets.Add($target)
    }
    if ($names.Count -eq 0) { throw "${source}: No monitoring targets configured." }
    # Reserve original names so a duplicate suffix cannot steal another row's log.
    $logNames = @{}
    foreach ($name in $names.Keys) { $logNames[$name] = $true }
    $seenNames = @{}
    foreach ($target in $targets) {
        if ($target -isnot [PingTarget]) { continue }
        $name = $target.Name
        if (-not $seenNames.ContainsKey($name)) { $seenNames[$name] = $true; continue }
        $suffix = 2
        do {
            $candidate = "$name-$suffix"
            $suffix++
        } while ($logNames.ContainsKey($candidate))
        $target.LogName = $candidate
        $logNames[$candidate] = $true
    }
    return ,$targets
}

function Get-DnsUInt16 {
    param([byte[]]$Packet, [int]$Offset)
    return ([int]$Packet[$Offset] -shl 8) -bor $Packet[$Offset + 1]
}

function Get-DnsNameEnd {
    param([byte[]]$Packet, [int]$Offset)
    while ($Offset -lt $Packet.Length) {
        $length = $Packet[$Offset]
        if ($length -eq 0) { return ($Offset + 1) }
        if (($length -band 0xc0) -eq 0xc0 -and $Offset + 1 -lt $Packet.Length) {
            $pointer = (Get-DnsUInt16 $Packet $Offset) -band 0x3fff
            if ($pointer -ge 12 -and $pointer -lt $Offset) { return ($Offset + 2) }
        }
        if ($length -gt 63) { break }
        $Offset += 1 + $length
    }
    throw 'Invalid DNS response name.'
}

function Test-DnsProbeReply {
    param([byte[]]$Packet, [byte[]]$Query, [string]$Prefix)
    if ($Packet.Length -lt 12 -or (Get-DnsUInt16 $Packet 0) -ne (Get-DnsUInt16 $Query 0) -or
        ((Get-DnsUInt16 $Packet 2) -band 0xfa0f) -ne 0x8000 -or (Get-DnsUInt16 $Packet 4) -ne 1) {
        return $false
    }
    $answers = Get-DnsUInt16 $Packet 6
    $offset = (Get-DnsNameEnd $Packet 12) + 4
    $found = $false
    for ($i = 0; $i -lt $answers; $i++) {
        $offset = Get-DnsNameEnd $Packet $offset
        if ($offset + 10 -gt $Packet.Length) { return $false }
        $kind = Get-DnsUInt16 $Packet $offset
        $recordClass = Get-DnsUInt16 $Packet ($offset + 2)
        $length = Get-DnsUInt16 $Packet ($offset + 8)
        $offset += 10
        if ($offset + $length -gt $Packet.Length) { return $false }
        if ($kind -eq 1 -and $recordClass -eq 1) {
            if ($length -ne 4) { return $false }
            $address = $Packet[$offset..($offset + 3)] -join '.'
            if ($Prefix -ne '*' -and -not $address.StartsWith($Prefix, [StringComparison]::Ordinal)) { return $false }
            $found = $true
        }
        $offset += $length
    }
    return $found
}

function Initialize-DnsProbe {
    param($Entry)
    $question = $Entry.Target.DnsQuestion
    $query = [byte[]]::new(12 + $question.Length)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($query) }
    finally { $rng.Dispose() }
    [Array]::Clear($query, 2, 10)
    $query[2] = 1 # RD
    $query[5] = 1 # QDCOUNT
    $question.CopyTo($query, 12)
    $frame = [byte[]]::new($query.Length + 2)
    $frame[0] = $query.Length -shr 8
    $frame[1] = $query.Length -band 0xff
    $query.CopyTo($frame, 2)
    $Entry.DnsQuery = $query
    $Entry.Phase = 'dns-write'
    $Entry.Task = $Entry.Stream.WriteAsync($frame, 0, $frame.Length)
}

function Initialize-HttpProbe {
    param($Entry)
    $target = $Entry.Target
    $address = $target.Address
    if ($address.Contains(':')) { $address = "[$address]" }
    $request = [Text.Encoding]::ASCII.GetBytes(
        "GET $($target.Path) HTTP/1.1`r`nHost: ${address}:$($target.TcpPort)`r`nConnection: close`r`n`r`n")
    $Entry.Http = @{
        Phase = 'status'; Text = ''; Tail = ''; Status = 0; HeaderBytes = 0
        Chunked = $false; ContentLength = -1L; Remaining = -1L
    }
    $Entry.Buffer = [byte[]]::new(4096)
    $Entry.Phase = 'http-write'
    $Entry.Task = $Entry.Stream.WriteAsync($request, 0, $request.Length)
}

function Read-HttpProbeResponse {
    param($Entry, [int]$Count)
    $http = $Entry.Http
    if ($Count -eq 0) {
        $detail = 'Incomplete HTTP response'
        if ($http.Phase -eq 'body' -and -not $http.Chunked -and $http.Remaining -lt 0) { $detail = 'HTTPS text not found' }
        Complete-Probe $Entry -Detail $detail -StatusCode $http.Status
        return
    }
    $http.Text += $script:HttpWireEncoding.GetString($Entry.Buffer, 0, $Count)
    while ($http.Text.Length -gt 0) {
        if ($http.Phase -eq 'body') {
            $take = $http.Text.Length
            if ($http.Remaining -ge 0) { $take = [int][Math]::Min([long]$take, $http.Remaining) }
            $data = $http.Tail + $http.Text.Substring(0, $take)
            $needle = $Entry.Target.ExpectedResponse
            if ($data.Contains($needle)) {
                Complete-Probe $Entry -Detail 'HTTPS 200' -StatusCode 200 -Success $true -Rtt $Entry.ConnectRtt
                return
            }
            $tailSize = [Math]::Min($needle.Length - 1, $data.Length)
            $http.Tail = $data.Substring($data.Length - $tailSize)
            $http.Text = $http.Text.Substring($take)
            if ($http.Remaining -ge 0) { $http.Remaining -= $take }
            if ($http.Remaining -eq 0) {
                if (-not $http.Chunked) { break }
                $http.Phase = 'chunk-end'
            }
            continue
        }
        $lineEnd = $http.Text.IndexOf("`r`n", [StringComparison]::Ordinal)
        $lineBytes = $lineEnd + 2
        if ($lineEnd -lt 0) { $lineBytes = $http.Text.Length }
        if ($http.HeaderBytes + $lineBytes -gt 65536) { throw 'HTTP metadata exceeds 64 KiB.' }
        if ($lineEnd -lt 0) { return }
        $line = $http.Text.Substring(0, $lineEnd)
        $http.Text = $http.Text.Substring($lineEnd + 2)
        switch ($http.Phase) {
            status {
                if ($line -cnotmatch '^HTTP/1\.[01] ([0-9]{3})(?: |$)') { throw 'Invalid HTTP response status line.' }
                $http.Status = [int]$Matches[1]
                if ($Entry.Target.Protocol -eq 'http' -or $http.Status -ne 200) {
                    $success = $Entry.Target.Protocol -eq 'http' -and $http.Status -eq [int]$Entry.Target.ExpectedResponse
                    Complete-Probe $Entry -Detail "HTTP $($http.Status)" -StatusCode $http.Status -Success $success -Rtt $Entry.ConnectRtt
                    return
                }
                $http.Phase = 'headers'
            }
            headers {
                $http.HeaderBytes += $lineBytes
                if ($line.Length -eq 0) {
                    $http.HeaderBytes = 0
                    $http.Phase = 'body'
                    if ($http.Chunked) { $http.Phase = 'chunk-size' }
                    else { $http.Remaining = $http.ContentLength }
                } elseif ($line -match '^Transfer-Encoding:\s*(.*)$') {
                    $http.Chunked = $Matches[1].TrimEnd().EndsWith('chunked', [StringComparison]::OrdinalIgnoreCase)
                } elseif ($line -match '^Content-Length:\s*([0-9]+)\s*$') {
                    $http.ContentLength = [long]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
                } elseif ($line -notmatch '^[^:]+:' -or $line -match '^Content-Length:') {
                    throw 'Invalid HTTP response header.'
                }
            }
            'chunk-size' {
                $size = ($line -split ';', 2)[0].Trim()
                $http.Remaining = [long]::Parse($size, [Globalization.NumberStyles]::AllowHexSpecifier)
                if ($http.Remaining -lt 0) { throw 'Invalid HTTP chunk size.' }
                $http.Phase = 'body'
            }
            'chunk-end' {
                if ($line.Length -ne 0) { throw 'Invalid HTTP chunk terminator.' }
                $http.Phase = 'chunk-size'
            }
        }
        if ($http.Phase -eq 'body' -and $http.Remaining -eq 0) { break }
    }
    if ($http.Phase -eq 'body' -and $http.Remaining -eq 0) {
        Complete-Probe $Entry -Detail 'HTTPS text not found' -StatusCode 200
    }
}

function Initialize-ProbeConnect {
    param($Entry)
    $address = $Entry.Addresses[$Entry.AddressIndex]
    $Entry.Client = [System.Net.Sockets.TcpClient]::new($address.AddressFamily)
    $Entry.Phase = 'tcp'
    $Entry.ConnectClock = [Diagnostics.Stopwatch]::StartNew()
    $task = $Entry.Client.ConnectAsync($address, $Entry.Target.TcpPort)
    $Entry.Task = $task.ContinueWith($script:ConnectCompletionCallback, $Entry.ConnectClock,
        [Threading.CancellationToken]::None, [Threading.Tasks.TaskContinuationOptions]::ExecuteSynchronously,
        [Threading.Tasks.TaskScheduler]::Default)
}

function Initialize-ResolvedProbe {
    param($Entry)
    if ($Entry.Addresses.Count -eq 0) { throw 'DNS returned no addresses.' }
    $remaining = $Entry.TimeoutMs - $Entry.Clock.Elapsed.TotalMilliseconds
    if ($remaining -le 0) {
        Complete-Probe $Entry -Detail 'Timeout'
        return
    }
    if ($Entry.Target.Protocol -eq 'icmp') {
        $Entry.Ping = [System.Net.NetworkInformation.Ping]::new()
        $Entry.Phase = 'icmp'
        $Entry.Clock.Start()
        $Entry.Task = $Entry.Ping.SendPingAsync($Entry.Addresses[0], [int][Math]::Ceiling($remaining))
    } else {
        $Entry.Clock.Start()
        $Entry.ConnectDeadline = $Entry.Clock.Elapsed.TotalMilliseconds + 2000
        Initialize-ProbeConnect $Entry
    }
}

function New-Probe {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Read-only network probe, no persistent target changes.')]
    param([PingTarget]$Target, [Nullable[double]]$TimeoutSeconds)
    if ($null -ne $Target.Pending) { throw "Probe for '$($Target.Name)' is still finishing." }
    if ($null -eq $TimeoutSeconds) {
        if ($Target.Protocol -eq 'icmp') { $TimeoutSeconds = 2 }
        else { $TimeoutSeconds = 3 }
    }
    $entry = [pscustomobject]@{
        Target = $Target; Clock = [Diagnostics.Stopwatch]::new()
        TimeoutMs = $TimeoutSeconds * 1000; Task = $null; Phase = 'resolve'
        Client = $null; Stream = $null; Ping = $null; Udp = $null
        Done = $false; Result = $null; Disposed = $false
        Addresses = @(); AddressIndex = 0; ConnectClock = $null; ConnectDeadline = 0.0; ConnectRtt = 0.0
        Buffer = $null; Received = 0; DnsQuery = $null; DnsUdpPassed = $false; Http = $null
    }
    $Target.Pending = $entry
    try {
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($Target.Address, [ref]$ip)) {
            $entry.Addresses = @($ip)
            Initialize-ResolvedProbe $entry
        } else {
            $entry.Clock.Start()
            $entry.Task = [System.Net.Dns]::GetHostAddressesAsync($Target.Address)
        }
    } catch {
        Complete-Probe $entry -Detail $_.Exception.GetBaseException().Message
    }
    return $entry
}

function Close-ProbeResource {
    param($Entry)
    if ($Entry.Disposed) { return }
    foreach ($resource in @($Entry.Client, $Entry.Stream, $Entry.Ping, $Entry.Udp)) {
        if ($null -ne $resource) { $resource.Dispose() }
    }
    $Entry.Disposed = $true
}

function Clear-ProbeTask {
    param($Entry)
    if ($null -ne $Entry.Task -and -not $Entry.Task.IsCompleted) { return $false }
    if ($null -ne $Entry.Task -and $Entry.Task.IsFaulted) { $null = $Entry.Task.Exception }
    if ([object]::ReferenceEquals($Entry.Target.Pending, $Entry)) { $Entry.Target.Pending = $null }
    return $true
}

function Complete-Probe {
    param($Entry, [string]$Detail, [bool]$Success = $false, [int]$StatusCode = 0, [int]$TTL = -1,
        [double]$Rtt = 0)
    if ($Entry.Done) { return }
    $Entry.Clock.Stop()
    $result = [PingResult]::new()
    $result.Success = $Success
    if ($Success) {
        $result.ErrorCode = [PingErrorCode]::Success
        $result.RTT = $Rtt
        $result.TTL = $TTL
    }
    $result.Detail = $Detail
    $result.StatusCode = $StatusCode
    $Entry.Result = $result
    $Entry.Done = $true
    Close-ProbeResource $Entry
    $null = Clear-ProbeTask $Entry
}

function Initialize-ProbeHandshake {
    param($Entry)
    $serverName = $Entry.Target.Sni
    if (-not $serverName) { $serverName = $Entry.Target.Address }
    if ($Entry.Target.Cert -eq 'skip') {
        if ($null -eq $script:AcceptAnyProbeCertificate) {
            # Use a .NET delegate without a PowerShell scriptblock on the TLS callback thread.
            $callback = [System.Net.Security.RemoteCertificateValidationCallback]
            $parameters = @($callback.GetMethod('Invoke').GetParameters() | ForEach-Object {
                [System.Linq.Expressions.Expression]::Parameter($_.ParameterType)
            })
            $script:AcceptAnyProbeCertificate = [System.Linq.Expressions.Expression]::Lambda(
                $callback, [System.Linq.Expressions.Expression]::Constant($true),
                [System.Linq.Expressions.ParameterExpression[]]$parameters).Compile($true)
        }
        $Entry.Stream = [System.Net.Security.SslStream]::new($Entry.Stream, $false, $script:AcceptAnyProbeCertificate)
    } else {
        $Entry.Stream = [System.Net.Security.SslStream]::new($Entry.Stream, $false)
    }
    $Entry.Phase = 'tls'
    $Entry.Task = $Entry.Stream.AuthenticateAsClientAsync($serverName, $null, [System.Security.Authentication.SslProtocols]::None, $false)
}

function Update-Probe {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Polls read-only network I/O.')]
    param($Entry)
    if ($Entry.Done) { $null = Clear-ProbeTask $Entry; return }
    $elapsed = $Entry.Clock.Elapsed.TotalMilliseconds
    # Check completion before deadlines: a task that finished in time must not be
    # reported as a timeout just because the main loop polled it late.
    $completed = $null -ne $Entry.Task -and $Entry.Task.IsCompleted
    if (-not $completed) {
        # Ping owns the remaining timeout once sent; a second timer can discard its reply.
        if ($Entry.Phase -eq 'icmp') { return }
        if ($elapsed -ge $Entry.TimeoutMs) {
            Complete-Probe $Entry -Detail 'Timeout'
            return
        }
        if ($Entry.Phase -eq 'tcp' -and $elapsed -ge $Entry.ConnectDeadline) {
            Complete-Probe $Entry -Detail 'TCP connect timeout'
            return
        }
        return
    }
    try {
        if ($Entry.Phase -eq 'tcp' -and ($Entry.Task.IsFaulted -or $Entry.Task.IsCanceled)) {
            if ($Entry.AddressIndex + 1 -lt $Entry.Addresses.Count) {
                $null = $Entry.Task.Exception
                $Entry.Client.Dispose()
                $Entry.Client = $null
                $Entry.AddressIndex++
                Initialize-ProbeConnect $Entry
                return
            }
        }
        $value = $Entry.Task.GetAwaiter().GetResult()
        switch ($Entry.Phase) {
            resolve {
                $Entry.Addresses = @($value)
                Initialize-ResolvedProbe $Entry
            }
            icmp {
                $ttl = -1
                if ($null -ne $value.Options) { $ttl = $value.Options.Ttl }
                Complete-Probe $Entry -Detail $value.Status.ToString() -TTL $ttl -Rtt $value.RoundtripTime `
                    -Success ($value.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
            }
            tcp {
                $Entry.ConnectRtt = $Entry.ConnectClock.Elapsed.TotalMilliseconds
                if ($Entry.Target.Protocol -eq 'tcp') {
                    Complete-Probe $Entry -Detail 'Connected' -Success $true -Rtt $Entry.ConnectRtt
                } else {
                    $Entry.Stream = $Entry.Client.GetStream()
                    switch ($Entry.Target.Protocol) {
                        https { Initialize-ProbeHandshake $Entry }
                        http { Initialize-HttpProbe $Entry }
                        dns { Initialize-DnsProbe $Entry }
                        default { throw "Unexpected TCP probe type '$($Entry.Target.Protocol)'." }
                    }
                }
            }
            tls {
                if ($Entry.Target.Path) { Initialize-HttpProbe $Entry }
                else { Complete-Probe $Entry -Detail 'TLS handshake succeeded' -Success $true -Rtt $Entry.ConnectRtt }
            }
            'http-write' {
                $Entry.Phase = 'http-read'
                $Entry.Task = $Entry.Stream.ReadAsync($Entry.Buffer, 0, $Entry.Buffer.Length)
            }
            'http-read' {
                Read-HttpProbeResponse $Entry $value
                if (-not $Entry.Done) { $Entry.Task = $Entry.Stream.ReadAsync($Entry.Buffer, 0, $Entry.Buffer.Length) }
            }
            'dns-write' {
                $peer = $Entry.Client.Client.RemoteEndPoint
                $Entry.Udp = [System.Net.Sockets.UdpClient]::new($peer.AddressFamily)
                $Entry.Udp.Connect($peer)
                $Entry.Phase = 'dns-send'
                $Entry.Task = $Entry.Udp.SendAsync($Entry.DnsQuery, $Entry.DnsQuery.Length)
            }
            'dns-send' {
                $Entry.Phase = 'dns-udp'
                $Entry.Task = $Entry.Udp.ReceiveAsync()
            }
            'dns-udp' {
                $Entry.DnsUdpPassed = Test-DnsProbeReply $value.Buffer $Entry.DnsQuery $Entry.Target.DnsPrefix
                $Entry.Buffer = [byte[]]::new(2)
                $Entry.Phase = 'dns-size'
                $Entry.Task = $Entry.Stream.ReadAsync($Entry.Buffer, 0, 2)
            }
            { $_ -in @('dns-size', 'dns-body') } {
                if ($value -eq 0) { throw 'Incomplete DNS TCP response.' }
                $Entry.Received += $value
                if ($Entry.Received -eq $Entry.Buffer.Length) {
                    if ($Entry.Phase -eq 'dns-body') {
                        $tcpPassed = Test-DnsProbeReply $Entry.Buffer $Entry.DnsQuery $Entry.Target.DnsPrefix
                        $passed = $Entry.DnsUdpPassed -and $tcpPassed
                        $detail = 'DNS answers matched'
                        if (-not $passed) { $detail = "DNS answer mismatch (UDP=$($Entry.DnsUdpPassed), TCP=$tcpPassed)" }
                        Complete-Probe $Entry -Detail $detail -Success $passed -Rtt $Entry.ConnectRtt
                        return
                    }
                    $size = Get-DnsUInt16 $Entry.Buffer 0
                    if ($size -lt 12) { throw 'Invalid DNS TCP message length.' }
                    $Entry.Buffer = [byte[]]::new($size)
                    $Entry.Received = 0
                    $Entry.Phase = 'dns-body'
                }
                $Entry.Task = $Entry.Stream.ReadAsync($Entry.Buffer, $Entry.Received, $Entry.Buffer.Length - $Entry.Received)
            }
            default { throw "Unknown probe phase '$($Entry.Phase)'." }
        }
    } catch {
        Complete-Probe $Entry -Detail $_.Exception.GetBaseException().Message
    }
}

class ConsoleUI {
    [int]$Width = 80
    [int]$Height = 24
    [int]$Offset = 0
    [int]$Capacity = 19
    [bool]$Quit = $false
    [bool]$Reset = $false
    [int]$Step = 0

    [void] SetSize([int]$width, [int]$height, [int]$rowCount) {
        $this.Width = [Math]::Max(1, $width)
        $this.Height = [Math]::Max(1, $height)
        $this.Capacity = [Math]::Max(0, $height - 5)
        $this.Clamp($rowCount)
    }
    [void] Clamp([int]$rowCount) {
        if ($this.Capacity -eq 0) { $this.Offset = 0; return }
        $this.Offset = [Math]::Max(0, [Math]::Min($this.Offset, [Math]::Max(0, $rowCount - $this.Capacity)))
    }
    [void] HandleKey([ConsoleKeyInfo]$key, [int]$rowCount) {
        switch ($key.Key) {
            UpArrow { $this.Offset-- }
            DownArrow { $this.Offset++ }
            K { $this.Offset-- }
            J { $this.Offset++ }
            PageUp { $this.Offset -= $this.Capacity }
            PageDown { $this.Offset += $this.Capacity }
            Home { $this.Offset = 0 }
            End { $this.Offset = $rowCount - $this.Capacity }
            R { $this.Reset = $true }
            Q { $this.Quit = $true }
            C {
                if (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0) { $this.Quit = $true }
            }
        }
        $this.Clamp($rowCount)
    }
    [string] Fit([string]$text) {
        $text = $text -replace '[^\x20-\x7e]', '?'
        $length = [Math]::Max(0, $this.Width - 1)
        if ($text.Length -gt $length) { return $text.Substring(0, $length) }
        return $text.PadRight($length)
    }
    [string[]] Render([object[]]$targets, [int]$scale, [bool]$blink) {
        $this.Clamp($targets.Count)
        $lines = [System.Collections.Generic.List[string]]::new()
        if ($this.Height -lt 6) {
            $lines.Add($this.Fit('Window too short. Enlarge to 6 rows. Q quit'))
            while ($lines.Count -lt ($this.Height - 1)) { $lines.Add($this.Fit('')) }
            return $lines.ToArray()
        }
        $lines.Add($this.Fit('pingpongman - ICMP / TCP / HTTP / HTTPS / DNS'))
        $lines.Add($this.Fit("Up/Down j/k PgUp/PgDn Home/End | R reset | Q quit | Scale ${scale}ms"))
        $first = 0
        if ($targets.Count -gt 0) { $first = $this.Offset + 1 }
        $last = [Math]::Min($targets.Count, $this.Offset + $this.Capacity)
        $lines.Add($this.Fit("Rows $first-$last/$($targets.Count); 1..8 RTT, X failure, - expected failure"))
        $nameWidth = 4
        $addressNeed = 7
        foreach ($t in $targets) {
            if ($t -is [Separator]) { continue }
            $nameWidth = [Math]::Max($nameWidth, $t.Name.Length)
            $addressNeed = [Math]::Max($addressNeed, $t.GetDisplayAddress(40).Length)
        }
        $nameWidth = [Math]::Min(20, $nameWidth)
        $addressWidth = 0
        if ($this.Width -ge 80) { $addressWidth = [Math]::Min($addressNeed, [Math]::Max(0, $this.Width - 51 - $nameWidth)) }
        if ($this.Width -lt 60) {
            $lines.Add($this.Fit('NAME  LOSS% RTT/STATUS AVG SNT'))
        } else {
            $heading = '  ' + 'NAME'.PadRight($nameWidth) + ' PROTO LOSS% RTT/STATUS      AVG    SNT HISTORY'
            if ($addressWidth -gt 0) { $heading = $heading.Insert(3 + $nameWidth, 'ADDRESS'.PadRight($addressWidth) + ' ') }
            $lines.Add($this.Fit($heading))
        }
        for ($i = $this.Offset; $i -lt $last; $i++) {
            $target = $targets[$i]
            if ($target -is [Separator]) {
                $lines.Add($this.Fit(('-' * [Math]::Max(0, $this.Width - 1))))
                continue
            }
            $status = '-'
            if ($target.Sent -gt 0) {
                if ($target.State) { $status = '{0:F1}ms' -f $target.RTT }
                else { $status = $target.Detail }
                if ($target.StatusCode -gt 0 -and $target.Expect -eq 'ok' -and $target.State) {
                    $status = "$($target.StatusCode) $status"
                }
            }
            if ($status.Length -gt 12) { $status = $status.Substring(0, 12) }
            $marker = ' '
            if ($null -ne $target.Pending -and -not $target.Pending.Done -and
                (-not $blink -or $this.Step % 2 -eq 0)) { $marker = '>' }
            $name = $target.Name
            if ($name.Length -gt $nameWidth) { $name = $name.Substring(0, $nameWidth) }
            if ($this.Width -lt 60) {
                $text = '{0} {1:F0}% {2} {3:F1} {4} {5}' -f $name, $target.LossRate, $status, $target.Average, $target.Sent, ($target.ResultHistory -join '')
            } else {
                $text = '{0} {1} {2,-5} {3,3:F0}% {4,-12} {5,6:F1} {6,6} {7}' -f `
                    $marker, $name.PadRight($nameWidth), $target.Protocol, $target.LossRate, $status, $target.Average, $target.Sent, ($target.ResultHistory -join '')
                if ($addressWidth -gt 0) {
                    $address = $target.GetDisplayAddress($addressWidth)
                    $text = $text.Insert(3 + $nameWidth, $address.PadRight($addressWidth) + ' ')
                }
            }
            $lines.Add($this.Fit($text))
        }
        while ($lines.Count -lt ($this.Height - 1)) { $lines.Add($this.Fit('')) }
        return $lines.ToArray()
    }
}

function Write-ProbeLog {
    param([string]$Directory, [PingTarget]$Target)
    $record = [string]::Format([Globalization.CultureInfo]::InvariantCulture,
        '{0:yyyy-MM-dd HH:mm:ss.ffffff} {1:R} {2:R} {3}', [DateTime]::Now, $Target.RTT, $Target.Average, $Target.Sent)
    [IO.File]::AppendAllText([IO.Path]::Combine($Directory, $Target.LogName),
        $record + [Environment]::NewLine, [Text.Encoding]::ASCII)
}

function New-MonitorState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Initializes monitoring and the requested log directory.')]
    param([object[]]$Targets, [bool]$Concurrent = $true, [double]$IntervalSeconds = 1,
        [Nullable[double]]$TimeoutSeconds, [string]$LogDirectory)
    if ($LogDirectory) {
        $directory = New-Item -ItemType Directory -Path $LogDirectory -Force -ErrorAction Stop
        if ($directory -isnot [IO.DirectoryInfo]) { throw 'LogDir must be a filesystem directory.' }
        $LogDirectory = $directory.FullName
    }
    return [pscustomobject]@{
        Targets = @($Targets | Where-Object { $_ -is [PingTarget] }); Concurrent = $Concurrent
        IntervalMs = $IntervalSeconds * 1000; TimeoutSeconds = $TimeoutSeconds; LogDirectory = $LogDirectory
        Active = [System.Collections.Generic.List[object]]::new()
        Queue = [System.Collections.Generic.Queue[object]]::new()
        Clock = [Diagnostics.Stopwatch]::StartNew(); NextRound = 0.0
    }
}

function Stop-MonitorProbe {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Disposes owned read-only probe operations.')]
    param($Monitor)
    foreach ($target in $Monitor.Targets) {
        if ($null -ne $target.Pending) {
            $entry = $target.Pending
            Complete-Probe $entry -Detail 'Stopped'
            $null = Clear-ProbeTask $entry
        }
    }
    $Monitor.Active.Clear()
    $Monitor.Queue.Clear()
}

function Invoke-MonitorTick {
    param($Monitor, [switch]$Reset)
    $logTargets = $null
    if ($Monitor.LogDirectory) { $logTargets = [System.Collections.Generic.List[PingTarget]]::new() }
    if ($Reset) {
        Stop-MonitorProbe $Monitor
        foreach ($target in $Monitor.Targets) { $target.Refresh() }
        $Monitor.NextRound = $Monitor.Clock.Elapsed.TotalMilliseconds
    }
    foreach ($target in $Monitor.Targets) {
        if ($null -ne $target.Pending -and $target.Pending.Done) { Update-Probe $target.Pending }
    }
    if ($Monitor.Active.Count -eq 0 -and $Monitor.Queue.Count -eq 0 -and
        $Monitor.Clock.Elapsed.TotalMilliseconds -ge $Monitor.NextRound) {
        $Monitor.NextRound = $Monitor.Clock.Elapsed.TotalMilliseconds + $Monitor.IntervalMs
        foreach ($target in $Monitor.Targets) { $Monitor.Queue.Enqueue($target) }
    }
    while ($Monitor.Queue.Count -gt 0 -and ($Monitor.Concurrent -or $Monitor.Active.Count -eq 0)) {
        $target = $Monitor.Queue.Dequeue()
        if ($null -ne $target.Pending) {
            $result = [PingResult]::new()
            $result.Detail = 'Previous probe still finishing'
            $target.ConsumeResult($result)
            if ($null -ne $logTargets) { $logTargets.Add($target) }
            continue
        }
        $Monitor.Active.Add((New-Probe $target -TimeoutSeconds $Monitor.TimeoutSeconds))
    }
    for ($i = $Monitor.Active.Count - 1; $i -ge 0; $i--) {
        $entry = $Monitor.Active[$i]
        Update-Probe $entry
        if ($entry.Done) {
            $entry.Target.ConsumeResult($entry.Result)
            if ($null -ne $logTargets) { $logTargets.Add($entry.Target) }
            $Monitor.Active.RemoveAt($i)
        }
    }
    foreach ($target in $logTargets) { Write-ProbeLog $Monitor.LogDirectory $target }
}

function Test-PingPongManConsole {
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected -or
        [Console]::WindowWidth -le 0 -or [Console]::WindowHeight -le 0) {
        throw 'pingpongman needs an interactive console. Run in powershell.exe or pwsh, not ISE or redirected input/output.'
    }
    try { $null = [Console]::KeyAvailable }
    catch { throw 'pingpongman needs an interactive console with keyboard input (not PowerShell ISE).' }
}

function Start-PingPongMan {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Interactive read-only monitoring loop.')]
    param([object[]]$Targets, [bool]$Concurrent, [double]$IntervalSeconds, [Nullable[double]]$TimeoutSeconds,
        [int]$RttScale, [string]$LogDirectory, [bool]$Blink)
    Test-PingPongManConsole
    $ui = [ConsoleUI]::new()
    $original = @{
        CursorVisible = $null; ControlC = [Console]::TreatControlCAsInput
        Left = [Console]::CursorLeft; Top = [Console]::CursorTop
    }
    # Unix cannot query cursor visibility; leave it unchanged there.
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $original.CursorVisible = [Console]::CursorVisible
    }
    $monitor = New-MonitorState $Targets -Concurrent $Concurrent -IntervalSeconds $IntervalSeconds `
        -TimeoutSeconds $TimeoutSeconds -LogDirectory $LogDirectory
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $nextDraw = 0.0
    try {
        if ($null -ne $original.CursorVisible) { [Console]::CursorVisible = $false }
        [Console]::TreatControlCAsInput = $true
        [Console]::Clear()
        while (-not $ui.Quit) {
            $ui.SetSize([Console]::WindowWidth, [Console]::WindowHeight, $Targets.Count)
            while ([Console]::KeyAvailable) { $ui.HandleKey([Console]::ReadKey($true), $Targets.Count) }
            if ($ui.Quit) { break }
            Invoke-MonitorTick $monitor -Reset:$ui.Reset
            $ui.Reset = $false
            if ($clock.Elapsed.TotalMilliseconds -ge $nextDraw) {
                $ui.Step++
                $lines = $ui.Render($Targets, $RttScale, $Blink)
                for ($row = 0; $row -lt $lines.Count; $row++) {
                    # A resize can race a frame; retry with fresh dimensions.
                    try {
                        [Console]::SetCursorPosition(0, $row)
                        [Console]::Write($lines[$row])
                    } catch [ArgumentOutOfRangeException] {
                        Write-Debug 'Console resized during rendering.'
                        break
                    }
                }
                $nextDraw = $clock.Elapsed.TotalMilliseconds + 100
            }
            Start-Sleep -Milliseconds 10
        }
    } finally {
        Stop-MonitorProbe $monitor
        [Console]::TreatControlCAsInput = $original.ControlC
        if ($null -ne $original.CursorVisible) { [Console]::CursorVisible = $original.CursorVisible }
        [Console]::Clear()
        [Console]::SetCursorPosition([Math]::Min($original.Left, [Console]::BufferWidth - 1),
            [Math]::Min($original.Top, [Console]::BufferHeight - 1))
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($ConfigFile -match '^--?(help|\?)$') { $Help = $true }
    if ($Help) {
        @'
pingpongman - single-file host monitor (PowerShell 5.1 / 7+)
Ported from https://github.com/upa/deadman (MIT).
Probes: ICMP / TCP / HTTP / HTTPS / DNS.

Usage: .\pingpongman.ps1 [-ConfigFile path] [-Sync] [-Scale 10]
                     [-Interval 1] [-Timeout seconds] [-LogDir path] [-BlinkArrow]

No config file is needed: search for Setting near the top and edit its targets.
Non-ICMP targets require via=TYPE port=1..65535. URLs are not accepted.
Display names may repeat; each row keeps independent statistics and logs.
Examples:
  loopback 127.0.0.1
  service  service.example.com via=tcp port=443
  status   service.example.com/health,204 via=http port=80
  tls      service.example.com via=https port=443
  website  [2001:db8::1]/health,ready via=https port=443 cert=verify service.example.com
  resolver 192.0.2.53 via=dns port=53 example.com,*
  ---
Only ASCII names/UI are supported. # starts a full-line comment.

HTTP checks the first status code exactly, without following redirects.
HTTPS checks the TLS handshake, or status 200 and matching body text if a
path is given. cert=skip (default) does not validate the certificate.
cert=verify checks trust and name (SNI if supplied, otherwise HOST).
DNS requires A answers over both UDP and TCP matching the prefix (* for any).
expect=fail inverts the result; successes have zero RTT and '-' history.
Up/Down or j/k: scroll a row. PageUp/PageDown: scroll a page. Home/End: jump.
R: reset. Q/Ctrl+C: quit. RTT history: 1..8 on success, X on failure.
Concurrent by default. -Sync probes one at a time; -AsyncMode is compatibility-only.
Interval: minimum round-start spacing; slow rounds do not overlap.
Timeout: per-probe deadline including DNS (default 2s ICMP, 3s otherwise).
TCP connect is capped at 2s and only its duration is reported as RTT.
No modules, external tools, jobs, or compiled helper code are required.
'@
    } else {
        $targets = $null
        if ($ConfigFile) { $targets = Read-PingPongManConfig -Path $ConfigFile -RttScale $Scale }
        else { $targets = Read-PingPongManConfig -Text $script:EmbeddedConfig -RttScale $Scale }
        Start-PingPongMan -Targets $targets.ToArray() -Concurrent (-not $Sync.IsPresent) `
            -IntervalSeconds $Interval -TimeoutSeconds $Timeout -RttScale $Scale `
            -LogDirectory $LogDir -Blink $BlinkArrow.IsPresent
    }
}
