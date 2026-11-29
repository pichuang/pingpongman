[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester BeforeEach variables are consumed in It blocks.')]
param()

BeforeAll {
    . "$PSScriptRoot/../pingpongman.ps1"

    function Wait-TestProbe {
        param($Entry, [scriptblock]$Serve)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $Entry.Done -and $watch.Elapsed.TotalSeconds -lt 20) {
            if ($Serve) { & $Serve }
            Update-Probe $Entry
            Start-Sleep -Milliseconds 5
        }
        $Entry.Done | Should -BeTrue
    }

    function New-TestPending {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates deterministic in-memory test state.')]
        param([PingTarget]$Target, [string]$Phase = 'resolve', [double]$TimeoutMs = 1000)
        $completion = [System.Threading.Tasks.TaskCompletionSource[object]]::new()
        $entry = [pscustomobject]@{
            Target = $Target; Clock = [Diagnostics.Stopwatch]::StartNew(); TimeoutMs = $TimeoutMs
            Task = $completion.Task; Phase = $Phase; Client = $null; Stream = $null; Udp = $null
            Ping = $null; Done = $false; Result = $null
            Disposed = $false; Addresses = @(); AddressIndex = 0; Completion = $completion
            ConnectClock = [Diagnostics.Stopwatch]::new(); ConnectDeadline = 2000.0; ConnectRtt = 0.0
        }
        $Target.Pending = $entry
        return $entry
    }

    function Get-TestDnsReply {
        param([byte[]]$Query, [string[]]$Addresses, [bool]$Truncated)
        $reply = [System.Collections.Generic.List[byte]]::new()
        $reply.AddRange($Query)
        $reply[2] = 0x81
        if ($Truncated) { $reply[2] = 0x83 }
        $reply[3] = 0x80
        $reply[7] = $Addresses.Count
        foreach ($address in $Addresses) {
            $reply.AddRange([byte[]]@(0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4))
            $reply.AddRange(([System.Net.IPAddress]::Parse($address)).GetAddressBytes())
        }
        return ,$reply.ToArray()
    }
}

Describe 'Native asynchronous probe lifecycle' {
    BeforeEach {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $clients = [System.Collections.Generic.List[object]]::new()
    }
    AfterEach {
        foreach ($client in $clients) { $client.Dispose() }
        $listener.Stop()
    }
    It 'receives an IPv4 echo reply in an environment permitting ICMP' -Tag Network {
        $target = (Read-PingPongManConfig -Text 'loopback 127.0.0.1')[0]
        $entry = New-Probe $target
        Wait-TestProbe $entry
        $entry.Result.Success | Should -BeTrue
        $entry.Result.RTT | Should -BeGreaterOrEqual 0
    }
    It 'connects TCP over loopback and counts exactly once' {
        $target = (Read-PingPongManConfig -Text "local 127.0.0.1 via=tcp port=$port")[0]
        $entry = New-Probe $target
        Wait-TestProbe $entry
        $entry.Result.Success | Should -BeTrue
        $target.ConsumeResult($entry.Result)
        Update-Probe $entry
        $target.Sent | Should -Be 1
        $target.Pending | Should -BeNullOrEmpty
        $entry.Disposed | Should -BeTrue
    }
    It 'excludes a delayed poll from successful TCP RTT' {
        $target = (Read-PingPongManConfig -Text "local 127.0.0.1 via=tcp port=$port")[0]
        $entry = New-Probe $target
        $entry.Task.Wait(5000) | Should -BeTrue
        $finishedBy = $entry.Clock.Elapsed.TotalMilliseconds
        Start-Sleep -Milliseconds 400
        Update-Probe $entry
        $entry.Result.Success | Should -BeTrue
        $entry.Result.RTT | Should -BeLessOrEqual $finishedBy
    }
    It 'checks the first HTTP status <Status> against <Code> without reading the body or following redirects' -TestCases @(
        @{ Status = 100; Code = 100; Passed = $true }
        @{ Status = 200; Code = 204; Passed = $false }
        @{ Status = 302; Code = 200; Passed = $false }
        @{ Status = 302; Code = 302; Passed = $true }
        @{ Status = 404; Code = 404; Passed = $true }
        @{ Status = 599; Code = 599; Passed = $true }
    ) {
        param($Status, $Code, $Passed)
        $target = (Read-PingPongManConfig -Text "local 127.0.0.1/test?value=a%2Fb,$Code via=http port=$port")[0]
        $entry = New-Probe $target -TimeoutSeconds 2
        $accepted = $listener.AcceptTcpClientAsync()
        $request = [System.Text.StringBuilder]::new()
        $server = {
            if ($accepted.IsCompleted -and $clients.Count -eq 0) { $clients.Add($accepted.Result) }
            if ($clients.Count -gt 0) {
                $stream = $clients[0].GetStream()
                if ($stream.DataAvailable) {
                    $buffer = New-Object byte[] 4096
                    $count = $stream.Read($buffer, 0, $buffer.Length)
                    $null = $request.Append([Text.Encoding]::ASCII.GetString($buffer, 0, $count))
                    if ($request.ToString().Contains("`r`n`r`n")) {
                        $request.ToString() | Should -Match '^GET /test\?value=a%2Fb HTTP/1.1'
                        $request.ToString() | Should -Match "Host: 127\.0\.0\.1:$port`r`n"
                        # Intentionally omit the advertised response body.
                        Start-Sleep -Milliseconds 80
                        $bytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $Status Test`r`nLocation: /final`r`nContent-Length: 100000`r`nConnection: close`r`n`r`n")
                        $stream.Write($bytes, 0, $bytes.Length)
                        $request.Clear() | Out-Null
                    }
                }
            }
        }
        Wait-TestProbe $entry $server
        $entry.Result.Success | Should -Be $Passed
        $entry.Result.StatusCode | Should -Be $Status
        $entry.Result.Detail | Should -Be "HTTP $Status"
        if ($Passed) {
            $entry.Result.RTT | Should -Be $entry.ConnectRtt
            ($entry.Clock.Elapsed.TotalMilliseconds - $entry.Result.RTT) | Should -BeGreaterOrEqual 80
        }
        $listener.Pending() | Should -BeFalse
        $entry.Disposed | Should -BeTrue
        $target.Pending | Should -BeNullOrEmpty
    }
    It 'times out an HTTP server that sends no headers and disposes resources' {
        $target = (Read-PingPongManConfig -Text "local 127.0.0.1/,200 via=http port=$port")[0]
        $entry = New-Probe $target -TimeoutSeconds 0.15
        Wait-TestProbe $entry
        $entry.Result.Success | Should -BeFalse
        $entry.Clock.Elapsed.TotalMilliseconds | Should -BeLessThan 1500
        $entry.Disposed | Should -BeTrue
        $entry.Result.Detail | Should -Be 'Timeout'
    }
}

Describe 'TLS and HTTPS probes over loopback' {
    BeforeAll {
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            $rsa = [System.Security.Cryptography.RSACryptoServiceProvider]::new(2048)
        } else {
            $rsa = [System.Security.Cryptography.RSA]::Create()
            $rsa.KeySize = 2048
        }
        try {
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=localhost', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $generated = $request.CreateSelfSigned([DateTimeOffset]::Now.AddMinutes(-1), [DateTimeOffset]::Now.AddMinutes(10))
            try {
                # Import the PFX to give Schannel an accessible private key on Windows.
                $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                    $generated.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx),
                    '', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable)
            } finally { $generated.Dispose() }
        } finally { $rsa.Dispose() }
    }
    AfterAll {
        if ($certificate) { $certificate.Dispose() }
    }
    BeforeEach {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $server = @{ Client = $null; Stream = $null; Authentication = $null; Read = $null; Write = $null }
    }
    AfterEach {
        if ($server.Client) { $server.Client.Dispose() }
        if ($server.Stream) { $server.Stream.Dispose() }
        foreach ($task in @($server.Authentication, $server.Read, $server.Write)) {
            if ($task -and $task.IsFaulted) { $null = $task.Exception }
        }
        $listener.Stop()
    }
    It 'checks self-signed TLS and HTTPS: <Scenario>' -TestCases @(
        @{ Scenario = 'handshake only, default skip'; Options = 'localhost'; Result = $true }
        @{ Scenario = 'handshake only, verify'; Options = 'localhost cert=verify'; Result = $false }
        @{ Scenario = 'length-delimited body'; Body = "Content-Length: 5`r`n`r`nReady"; Status = 200; Result = $true }
        @{ Scenario = 'case-sensitive body'; Body = "Content-Length: 5`r`n`r`nready"; Status = 200; Result = $false }
        @{ Scenario = 'expected bytes beyond Content-Length'; Body = "Content-Length: 1`r`n`r`n-Ready"; Status = 200; Result = $false }
        @{ Scenario = 'match across chunks'; Body = "Transfer-Encoding: chunked`r`n`r`n2;x=y`r`nRe`r`n3`r`nady`r`n0`r`n`r`n"; Status = 200; Result = $true }
        @{ Scenario = 'no match after last chunk'; Body = "Transfer-Encoding: chunked`r`nX-Header: Ready`r`n`r`n1`r`n-`r`n0;x=y`r`n`r`n"; Status = 200; Result = $false }
        @{ Scenario = 'close-delimited streaming body'; Body = "Connection: close`r`n`r`nReady"; Status = 200; Result = $true }
        @{ Scenario = 'matching body but wrong status'; Body = "Content-Length: 5`r`n`r`nReady"; Status = 503; Result = $false }
    ) {
        param($Options, $Result, $Body, $Status)
        $savedProtocol = [System.Net.ServicePointManager]::SecurityProtocol
        $savedCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
        $address = '127.0.0.1'
        if ($Body) { $address += '/health,Ready' }
        $entry = New-Probe ((Read-PingPongManConfig -Text "local $address via=https port=$port $Options")[0]) -TimeoutSeconds 10
        $buffer = [byte[]]::new(4096)
        $requestText = [Text.StringBuilder]::new()
        Wait-TestProbe $entry {
            if ($listener.Pending() -and -not $server.Client) {
                $server.Client = $listener.AcceptTcpClient()
                $server.Stream = [System.Net.Security.SslStream]::new($server.Client.GetStream(), $false)
                $server.Authentication = $server.Stream.AuthenticateAsServerAsync($certificate, $false,
                    [System.Security.Authentication.SslProtocols]::Tls12, $false)
            }
            if (-not $Body -or -not $server.Authentication -or -not $server.Authentication.IsCompleted -or $server.Write) { return }
            $null = $server.Authentication.GetAwaiter().GetResult()
            if ($server.Read -and $server.Read.IsCompleted) {
                $length = $server.Read.GetAwaiter().GetResult()
                $length | Should -BeGreaterThan 0
                $null = $requestText.Append([Text.Encoding]::ASCII.GetString($buffer, 0, $length))
                $server.Read = $null
                if ($requestText.ToString().Contains("`r`n`r`n")) {
                    $requestText.ToString() | Should -Match "^GET /health HTTP/1.1`r`nHost: 127\.0\.0\.1:$port`r`n"
                    $bytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $Status Test`r`n$Body")
                    $server.Write = $server.Stream.WriteAsync($bytes, 0, $bytes.Length)
                    return
                }
            }
            if (-not $server.Read) { $server.Read = $server.Stream.ReadAsync($buffer, 0, $buffer.Length) }
        }
        $entry.Result.Success | Should -Be $Result -Because $entry.Result.Detail
        $entry.Result.StatusCode | Should -Be ([int]$Status)
        if (-not $Body) {
            if ($Result) { $entry.Result.Detail | Should -Be 'TLS handshake succeeded' }
            else { $entry.Result.Detail | Should -Match 'certificate|SSL|TLS|trust|secure|authentication' }
        }
        [System.Net.ServicePointManager]::SecurityProtocol | Should -Be $savedProtocol
        [object]::ReferenceEquals([System.Net.ServicePointManager]::ServerCertificateValidationCallback, $savedCallback) | Should -BeTrue
    }
    It 'sends the configured SNI in ClientHello when connecting to an IP with cert=skip' {
        $entry = New-Probe ((Read-PingPongManConfig -Text "local 127.0.0.1 via=https port=$port cert=skip tls.example.com")[0])
        $hello = [Text.StringBuilder]::new()
        $buffer = [byte[]]::new(4096)
        Wait-TestProbe $entry {
            if ($listener.Pending() -and -not $server.Client) { $server.Client = $listener.AcceptTcpClient() }
            if ($server.Client -and -not $hello.ToString().Contains('tls.example.com')) {
                $stream = $server.Client.GetStream()
                if ($stream.DataAvailable) {
                    $count = $stream.Read($buffer, 0, $buffer.Length)
                    $null = $hello.Append([Text.Encoding]::ASCII.GetString($buffer, 0, $count))
                    if ($hello.ToString().Contains('tls.example.com')) { $server.Client.Dispose() }
                }
            }
        }
        $hello.ToString() | Should -Match 'tls\.example\.com'
        $entry.Result.Success | Should -BeFalse
    }
}

Describe 'DNS probes over loopback UDP and TCP' {
    It 'requires A answers from both transports: <Scenario>' -TestCases @(
        @{ Scenario = 'all answers match'; Prefix = '192.0.2.'; UdpAnswers = @('192.0.2.1'); TcpAnswers = @('192.0.2.2', '192.0.2.3'); Passed = $true }
        @{ Scenario = 'wildcard, nonempty'; Prefix = '*'; UdpAnswers = @('192.0.2.1'); TcpAnswers = @('203.0.113.1'); Passed = $true }
        @{ Scenario = 'wildcard, empty UDP'; Prefix = '*'; UdpAnswers = @(); TcpAnswers = @('192.0.2.1'); Passed = $false }
        @{ Scenario = 'UDP mismatch'; Prefix = '192.0.2.'; UdpAnswers = @('203.0.113.1'); TcpAnswers = @('192.0.2.1'); Passed = $false }
        @{ Scenario = 'one TCP answer mismatches'; Prefix = '192.0.2.'; UdpAnswers = @('192.0.2.1'); TcpAnswers = @('192.0.2.2', '203.0.113.1'); Passed = $false }
        @{ Scenario = 'truncated UDP'; Prefix = '*'; UdpAnswers = @('192.0.2.1'); TcpAnswers = @('192.0.2.1'); Truncated = $true; Passed = $false }
    ) {
        param($Prefix, $UdpAnswers, $TcpAnswers, $Truncated, $Passed)
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $server = @{
            Client = $null; Datagram = $null; Frame = $null; Offset = 0
            UdpAnswers = $UdpAnswers; TcpAnswers = $TcpAnswers; Truncated = [bool]$Truncated
        }
        $udp = $null
        try {
            $port = $listener.LocalEndpoint.Port
            $udp = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, $port))
            $receive = $udp.ReceiveAsync()
            $entry = New-Probe ((Read-PingPongManConfig -Text "resolver 127.0.0.1 via=dns port=$port query.example.com,$Prefix")[0])
            $tcpRequest = [System.Collections.Generic.List[byte]]::new()
            $buffer = [byte[]]::new(512)
            Wait-TestProbe $entry {
                if ($listener.Pending() -and -not $server.Client) { $server.Client = $listener.AcceptTcpClient() }
                if ($receive.IsCompleted -and -not $server.Datagram) {
                    $server.Datagram = $receive.GetAwaiter().GetResult()
                    $message = Get-TestDnsReply $server.Datagram.Buffer $server.UdpAnswers $server.Truncated
                    $null = $udp.Send($message, $message.Length, $server.Datagram.RemoteEndPoint)
                }
                if (-not $server.Client) { return }
                $stream = $server.Client.GetStream()
                if ($stream.DataAvailable) {
                    $count = $stream.Read($buffer, 0, $buffer.Length)
                    $tcpRequest.AddRange([byte[]]$buffer[0..($count - 1)])
                }
                if (-not $server.Frame -and $tcpRequest.Count -ge 2 -and $tcpRequest.Count -eq 2 + 256 * $tcpRequest[0] + $tcpRequest[1]) {
                    $reply = Get-TestDnsReply $tcpRequest.GetRange(2, $tcpRequest.Count - 2).ToArray() $server.TcpAnswers $false
                    $server.Frame = [byte[]](@(0, $reply.Length) + $reply)
                }
                if ($server.Frame -and $server.Offset -lt $server.Frame.Length) {
                    # Fragment the two-byte length prefix and the payload across reads.
                    $count = $server.Frame.Length - $server.Offset
                    if ($server.Offset -lt 2) { $count = $server.Offset + 1 }
                    $stream.Write($server.Frame, $server.Offset, $count)
                    $server.Offset += $count
                }
            }
            $entry.Result.Success | Should -Be $Passed -Because $entry.Result.Detail
            $server.Datagram | Should -Not -BeNullOrEmpty
            [BitConverter]::ToString($tcpRequest.ToArray(), 2) | Should -Be ([BitConverter]::ToString($server.Datagram.Buffer))
            [BitConverter]::ToString($server.Datagram.Buffer, 2) |
                Should -Be '01-00-00-01-00-00-00-00-00-00-05-71-75-65-72-79-07-65-78-61-6D-70-6C-65-03-63-6F-6D-00-00-01-00-01'
        } finally {
            if ($server.Client) { $server.Client.Dispose() }
            if ($udp) { $udp.Dispose() }
            $listener.Stop()
        }
    }
}

Describe 'Independent completions and bounded cancellation' {
    It 'lets native Ping finish even if the outer deadline is reached first' {
        $entry = New-TestPending ([PingTarget]::new('icmp', '127.0.0.1')) -Phase icmp -TimeoutMs 0
        Update-Probe $entry
        $entry.Done | Should -BeFalse
        $entry.Target.Pending | Should -Be $entry
        $entry.Completion.SetResult([pscustomobject]@{
            Status = [System.Net.NetworkInformation.IPStatus]::Success; Options = $null; RoundtripTime = 51
        })
        Update-Probe $entry
        $entry.Result.Success | Should -BeTrue
        $entry.Result.RTT | Should -Be 51
        $entry.Target.Pending | Should -BeNullOrEmpty
    }
    It 'does not send ICMP when hostname resolution leaves no time for an echo' {
        $entry = New-TestPending ([PingTarget]::new('icmp', 'localhost')) -TimeoutMs 0
        $entry.Completion.SetResult([Net.IPAddress]::Loopback)
        Update-Probe $entry
        $entry.Result.Detail | Should -Be 'Timeout'
        $entry.Ping | Should -BeNullOrEmpty
    }
    It 'consumes a completed task before checking the deadline on a late poll' {
        $target = (Read-PingPongManConfig -Text 'tls localhost via=https port=443')[0]
        $entry = New-TestPending $target -Phase tls -TimeoutMs 0
        $entry.Completion.SetResult($null)
        Update-Probe $entry
        $entry.Result.Success | Should -BeTrue
        $entry.Result.Detail | Should -Be 'TLS handshake succeeded'
    }
    It 'consumes ICMP replies and failure statuses with correct RTT and TTL' {
        foreach ($success in @($true, $false)) {
            $entry = New-TestPending ([PingTarget]::new('icmp', 'localhost')) -Phase icmp
            $status = [System.Net.NetworkInformation.IPStatus]::TimedOut
            if ($success) { $status = [System.Net.NetworkInformation.IPStatus]::Success }
            $entry.Completion.SetResult([pscustomobject]@{
                Status = $status; Options = [pscustomobject]@{ Ttl = 64 }; RoundtripTime = 23
            })
            Update-Probe $entry
            $entry.Result.Success | Should -Be $success
            if ($success) {
                $entry.Result.RTT | Should -Be 23
                $entry.Result.TTL | Should -Be 64
            } else {
                $entry.Result.Detail | Should -Be 'TimedOut'
                $entry.Result.RTT | Should -Be 0
            }
        }
    }
    It 'completes fast targets without waiting for unrelated slow ones' {
        $fast = New-TestPending ((Read-PingPongManConfig -Text 'fast localhost via=tcp port=80')[0]) -Phase tcp
        $slow = New-TestPending ([PingTarget]::new('slow', 'localhost')) -TimeoutMs 100
        $fast.Completion.SetResult($null)
        Update-Probe $fast
        $fast.Result.Success | Should -BeTrue
        $duration = $fast.Result.RTT
        Wait-TestProbe $slow
        $slow.Result.Detail | Should -Be 'Timeout'
        $fast.Result.RTT | Should -Be $duration
        $fast.Clock.IsRunning | Should -BeFalse
        $slow.Done | Should -BeTrue
    }
    It 'retains at most one uncancellable DNS task per target until its late fault is observed' {
        $target = [PingTarget]::new('slow', 'localhost')
        $entry = New-TestPending $target -TimeoutMs 1
        Wait-TestProbe $entry
        $entry.Done | Should -BeTrue
        $entry.Result.Success | Should -BeFalse
        [object]::ReferenceEquals($target.Pending, $entry) | Should -BeTrue
        { New-Probe $target } | Should -Throw '*still finishing*'
        $entry.Completion.SetException([Exception]::new('late DNS failure'))
        Update-Probe $entry
        $target.Pending | Should -BeNullOrEmpty
        $entry.Result.Detail | Should -Be 'Timeout'
    }
    It 'caps TCP connection time independently of the overall deadline and ignores its late success' {
        $target = (Read-PingPongManConfig -Text 'late localhost via=tcp port=80')[0]
        $entry = New-TestPending $target -Phase tcp -TimeoutMs 3000
        $entry.ConnectDeadline = 0
        Update-Probe $entry
        $entry.Result.Detail | Should -Be 'TCP connect timeout'
        $entry.Disposed | Should -BeTrue
        $entry.Completion.SetResult($null)
        Update-Probe $entry
        $target.Pending | Should -BeNullOrEmpty
        $entry.Result.Success | Should -BeFalse
    }
    It 'skips hostname resolution for literal IPv4 and IPv6 and applies protocol deadlines' {
        Mock Initialize-ResolvedProbe {}
        foreach ($line in @('ipv4 192.0.2.1', 'ipv6 2001:db8::1', 'web [2001:db8::2]/,200 via=http port=80')) {
            $target = (Read-PingPongManConfig -Text $line)[0]
            $entry = New-Probe $target
            $entry.Addresses.Count | Should -Be 1
            $entry.Addresses[0].ToString() | Should -Be $target.Address
            $entry.Task | Should -BeNullOrEmpty
            if ($target.Protocol -eq 'icmp') { $entry.TimeoutMs | Should -Be 2000 }
            else { $entry.TimeoutMs | Should -Be 3000 }
            Complete-Probe $entry -Detail 'Stopped'
            (New-Probe $target -TimeoutSeconds 1.5).TimeoutMs | Should -Be 1500
        }
        Should -Invoke Initialize-ResolvedProbe -Times 6 -Exactly
    }
    It 'retries another resolved TCP address after an individual connect failure' {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $target = [PingTarget]::new('fallback', 'localhost')
            $target.Protocol = 'tcp'
            $target.TcpPort = $listener.LocalEndpoint.Port
            $entry = New-TestPending $target -Phase tcp
            $entry.Addresses = @([System.Net.IPAddress]::IPv6Loopback, [System.Net.IPAddress]::Loopback)
            $entry.Client = [System.Net.Sockets.TcpClient]::new()
            $entry.Completion.SetException([System.Net.Sockets.SocketException]::new())
            Update-Probe $entry
            Wait-TestProbe $entry
            $entry.Result.Success | Should -BeTrue
            $entry.AddressIndex | Should -Be 1
        } finally { $listener.Stop() }
    }
}

Describe 'Shared sequential and concurrent scheduler' {
    BeforeEach {
        Mock New-Probe {
            param($Target)
            New-TestPending $Target -Phase tcp
        }
        $targets = (Read-PingPongManConfig -Text "first localhost via=tcp port=80`n---`noffscreen localhost via=tcp port=80").ToArray()
    }
    It 'probes every target regardless of viewport in concurrent mode' {
        $ui = [ConsoleUI]::new()
        $ui.SetSize(80, 6, 3)
        $monitor = New-MonitorState $targets -IntervalSeconds 60
        Invoke-MonitorTick $monitor
        $monitor.Active.Count | Should -Be 2
        foreach ($entry in $monitor.Active) { $entry.Completion.SetResult($null) }
        Invoke-MonitorTick $monitor
        $targets[0].Sent | Should -Be 1
        $targets[2].Sent | Should -Be 1
        Invoke-MonitorTick $monitor
        Should -Invoke New-Probe -Times 2 -Exactly
    }
    It 'runs one target at a time in sequential mode' {
        $monitor = New-MonitorState $targets -Concurrent $false -IntervalSeconds 60
        Invoke-MonitorTick $monitor
        $monitor.Active.Count | Should -Be 1
        $monitor.Queue.Count | Should -Be 1
        $monitor.Active[0].Completion.SetResult($null)
        Invoke-MonitorTick $monitor
        Invoke-MonitorTick $monitor
        $monitor.Active[0].Target.Name | Should -Be 'offscreen'
        $monitor.Active[0].Completion.SetResult($null)
        Invoke-MonitorTick $monitor
        $targets[0].Sent | Should -Be 1
        $targets[2].Sent | Should -Be 1
    }
    It 'consumes completed probes before starting synchronous log writes' {
        Mock Write-ProbeLog {
            $targets[0].Sent | Should -Be 1
            $targets[2].Sent | Should -Be 1
        }
        $monitor = New-MonitorState $targets -IntervalSeconds 60 -LogDirectory $TestDrive
        Invoke-MonitorTick $monitor
        foreach ($entry in $monitor.Active) { $entry.Completion.SetResult($null) }
        Invoke-MonitorTick $monitor
        Should -Invoke Write-ProbeLog -Times 2 -Exactly
    }
    It 'keeps same-name HTTPS probe statistics, history, and logs independent' {
        Mock Update-Probe {
            param($Entry)
            if ($Entry.Task.IsCompleted) {
                Complete-Probe $Entry -Detail 'Test result' -Success $Entry.Task.Result -Rtt 12.5
            }
        }
        $targets = Read-PingPongManConfig -Text "web web.example.com via=https port=443`nweb web.example.com/ip,ready via=https port=443"
        $monitor = New-MonitorState $targets.ToArray() -Concurrent $true -IntervalSeconds 60 -LogDirectory $TestDrive
        Invoke-MonitorTick $monitor
        $monitor.Active.Count | Should -Be 2
        $monitor.Active[0].Completion.SetResult($true)
        $monitor.Active[1].Completion.SetResult($false)
        Invoke-MonitorTick $monitor
        $targets[0].State | Should -BeTrue
        $targets[1].State | Should -BeFalse
        ($targets[0].ResultHistory -join '') | Should -Be '2'
        ($targets[1].ResultHistory -join '') | Should -Be 'X'
        Get-Content (Join-Path $TestDrive 'web') | Should -Match ' 12\.5 12\.5 1$'
        Get-Content (Join-Path $TestDrive 'web-2') | Should -Match ' 0 0 1$'
    }
    It 'resets in-flight work without consuming old results or growing pending tasks' {
        $monitor = New-MonitorState $targets -Concurrent $true -IntervalSeconds 60
        Invoke-MonitorTick $monitor
        $old = @($monitor.Active.ToArray())
        Invoke-MonitorTick $monitor -Reset
        $monitor.Active.Count | Should -Be 0
        # A blocked, uncancellable operation gets a visible failure, never a new task.
        $targets[0].Sent | Should -Be 1
        $targets[0].Detail | Should -Be 'Previous probe still finishing'
        Should -Invoke New-Probe -Times 2 -Exactly
        foreach ($entry in $old) { $entry.Completion.SetResult($null) }
        Invoke-MonitorTick $monitor
        $targets[0].Pending | Should -BeNullOrEmpty
        $targets[0].State | Should -BeFalse
        Stop-MonitorProbe $monitor
    }
}

Describe 'Shared probe log format' {
    It 'appends local timestamps and invariant RTT, average and send count with no BOM or file extension' {
        $target = [PingTarget]::new('log-sample', 'localhost')
        $culture = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('fr-FR')
            $target.ConsumeResult([PingResult]::new($true, [PingErrorCode]::Success, 12.5, 0))
            Write-ProbeLog $TestDrive $target
            $target.ConsumeResult([PingResult]::new())
            Write-ProbeLog $TestDrive $target
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $culture }
        $file = Join-Path $TestDrive 'log-sample'
        $bytes = [IO.File]::ReadAllBytes($file)
        $records = [Text.Encoding]::ASCII.GetString($bytes).TrimEnd() -split '\r?\n'
        $timestamp = '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{6}'
        $records.Count | Should -Be 2
        $records[0] | Should -Match "$timestamp 12\.5 12\.5 1$"
        $records[1] | Should -Match "$timestamp 0 12\.5 2$"
    }

    It 'surfaces logging failures' {
        $file = Join-Path $TestDrive 'not-a-directory'
        Set-Content -LiteralPath $file -Value 'test'
        { Write-ProbeLog $file ([PingTarget]::new('local', 'localhost')) } | Should -Throw
    }

}
