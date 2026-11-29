BeforeAll { . "$PSScriptRoot/../pingpongman.ps1" }

Describe 'Strict configuration parser' {
    It 'shares one parser for embedded text and optional files' {
        $text = "# comment`nlocal`t127.0.0.1`n---`ntcp ::1 via=tcp port=443`nhttp localhost/a?x=1#fragment,200 via=http port=8080`nhttps example.com via=https port=443"
        $path = Join-Path $TestDrive 'targets.conf'
        Set-Content -LiteralPath $path -Value $text -Encoding UTF8
        $fromText = Read-PingPongManConfig -Text $text -RttScale 20
        $fromFile = Read-PingPongManConfig -Path $path -RttScale 20
        $fromText.Count | Should -Be 5
        $fromFile.Count | Should -Be 5
        ($fromText[1] -is [Separator]) | Should -BeTrue
        $fromFile[2].TcpPort | Should -Be 443
        $fromFile[2].Address | Should -Be '::1'
        $fromFile[3].Protocol | Should -Be 'http'
        $fromFile[3].Address | Should -Be 'localhost'
        $fromFile[3].Path | Should -Be '/a?x=1#fragment'
        $fromFile[4].Protocol | Should -Be 'https'
        foreach ($target in $fromFile) {
            if ($target -is [PingTarget]) { $target.RttScale | Should -Be 20 }
        }
    }

    It 'keeps the existing ICMP and via=tcp syntax' {
        $targets = Read-PingPongManConfig -Text "dns 8.8.8.8`nv6 2001:db8::1`nservice localhost via=tcp port=65535"
        $targets[0].Protocol | Should -Be 'icmp'
        $targets[1].Address | Should -Be '2001:db8::1'
        $targets[2].TcpPort | Should -Be 65535
    }

    It 'normalizes the same shared fixture as the Python parser' {
        $targets = Read-PingPongManConfig -Path "$PSScriptRoot/fixtures/shared-syntax.conf"
        $normalized = foreach ($target in $targets) {
            if ($target -is [Separator]) { '---'; continue }
            $port = ''
            if ($target.TcpPort -gt 0) { $port = $target.TcpPort }
            @($target.Name, $target.Address, $target.Protocol, $port, $target.Path, $target.ExpectedResponse,
                $target.Cert, $target.Sni, $target.DnsName, $target.DnsPrefix, $target.Expect) -join '|'
        }
        ($normalized -join "`n") | Should -BeExactly (@(
            'echo|192.0.2.1|icmp||||||||ok'
            'echo-v6|2001:db8::1|icmp||||||||ok'
            '---'
            'connect|service.example.com|tcp|1|||||||fail'
            'status|2001:db8::2|http|65535|/health/live?value=a%2Fb|204|||||ok'
            'tls|tls.example.com|https|443|||skip||||ok'
            'tls-sni|192.0.2.10|https|8443|||skip|tls.example.com|||ok'
            'body|2001:db8::3|https|443|/health?a=b|a=b,ready|verify|tls.example.com|||ok'
            'resolve|192.0.2.53|dns|53|||||query.example.com|192.0.2.|ok'
            'resolve-any|2001:db8::53|dns|53|||||query.example.com.|*|fail'
        ) -join "`n")
    }

    It 'keeps duplicate display names independent and avoids case-insensitive log filename collisions' {
        $targets = Read-PingPongManConfig -Text "same localhost/,200 via=http port=80`nSAME localhost/ip,200 via=http port=80`n---`nsame-2 ::1`nsame localhost/other,404 via=http port=80"
        ($targets | Where-Object { $_ -is [PingTarget] }).Count | Should -Be 4
        $targets[0].LogName | Should -Be 'same'
        $targets[1].LogName | Should -Be 'SAME-3'
        $targets[3].LogName | Should -Be 'same-2'
        $targets[4].LogName | Should -Be 'same-4'
        $result = [PingResult]::new()
        $targets[1].ConsumeResult($result)
        $targets[1].Loss | Should -Be 1
        $targets[0].Sent | Should -Be 0
        $targets[4].ResultHistory.Count | Should -Be 0
    }

    It 'rejects malformed or unsupported settings with source and line context: <Line>' -TestCases @(
        @{ Line = 'host' }
        @{ Line = 'host localhost source=eth0' }
        @{ Line = 'host localhost via=ssh' }
        @{ Line = 'host localhost via=snmp' }
        @{ Line = 'host localhost netns=ns' }
        @{ Line = 'host localhost vrf=blue' }
        @{ Line = 'host localhost relay=other' }
        @{ Line = 'host localhost via=tcp' }
        @{ Line = 'host localhost/,200 via=http' }
        @{ Line = 'host localhost via=https' }
        @{ Line = 'host localhost via=icmp' }
        @{ Line = 'host localhost via=dns query.example.com,*' }
        @{ Line = 'host localhost via=tcp port=0' }
        @{ Line = 'host localhost via=tcp port=65536' }
        @{ Line = 'host localhost via=tcp port=abc' }
        @{ Line = 'host localhost via=tcp port=+80' }
        @{ Line = 'host localhost via=tcp port=' }
        @{ Line = 'host localhost port=443' }
        @{ Line = 'host localhost via=tcp port=80 port=443' }
        @{ Line = 'host localhost via=' }
        @{ Line = 'host localhost expect=FAIL' }
        @{ Line = 'host localhost expect=fail expect=ok' }
        @{ Line = 'host localhost garbage' }
        @{ Line = 'host localhost/path via=tcp port=80' }
        @{ Line = 'host localhost/path' }
        @{ Line = 'host localhost via=tcp port=80 param' }
        @{ Line = 'host localhost/,200 via=http port=80 param' }
        @{ Line = 'host localhost via=http port=80' }
        @{ Line = 'host localhost/health via=http port=80' }
        @{ Line = 'host localhost/,99 via=http port=80' }
        @{ Line = 'host localhost/,600 via=http port=80' }
        @{ Line = 'host localhost/,200,ok via=http port=80' }
        @{ Line = 'host localhost:80/,200 via=http port=80' }
        @{ Line = 'host localhost/health, via=https port=443' }
        @{ Line = 'host /health,ready via=https port=443' }
        @{ Line = 'host localhost via=https port=443 one two' }
        @{ Line = 'host localhost via=https port=443 one,two' }
        @{ Line = 'host localhost via=https port=443 cert=maybe' }
        @{ Line = 'host localhost via=https port=443 cert=' }
        @{ Line = 'host localhost via=tcp port=443 cert=skip' }
        @{ Line = 'host localhost cert=verify' }
        @{ Line = 'host localhost via=dns port=53' }
        @{ Line = 'host localhost via=dns port=53 query.example.com,' }
        @{ Line = 'host localhost via=dns port=53 query.example.com,*,extra' }
        @{ Line = 'host localhost via=dns port=53 query..example.com,*' }
        @{ Line = 'host 999.1.1.1' }
        @{ Line = '../escape localhost' }
        @{ Line = 'NUL localhost' }
        @{ Line = 'COM1.log localhost' }
        @{ Line = 'host. localhost' }
    ) {
        param($Line)
        $text = "# header`n$Line"
        { Read-PingPongManConfig -Text $text } | Should -Throw '*EmbeddedConfig:2:*'
    }

    It 'reports how to migrate removed forms: <Line>' -TestCases @(
        @{ Line = 'host https://example.com/'; Hint = '*HOST/PATH,CODE*' }
        @{ Line = 'host http://example.com:8080/health via=http port=8080'; Hint = '*HOST/PATH,CODE*' }
        @{ Line = 'host localhost via=icmp'; Hint = '*omit via= for ICMP*' }
        @{ Line = 'host localhost via=https'; Hint = '*explicit port=1..65535*' }
    ) {
        param($Line, $Hint)
        $text = "# header`n$Line"
        $message = "*EmbeddedConfig:2:*$Hint"
        { Read-PingPongManConfig -Text $text } | Should -Throw $message
    }

    It 'rejects configurations with no real targets' {
        foreach ($text in @('', '# comment', "---`n---")) {
            { Read-PingPongManConfig -Text $text } | Should -Throw '*No monitoring targets*'
        }
    }

    It 'reports external file context and missing files as errors' {
        $path = Join-Path $TestDrive 'bad.conf'
        Set-Content -LiteralPath $path -Value "# comment`nhost localhost via=ssh"
        { Read-PingPongManConfig -Path $path } | Should -Throw '*bad.conf:2:*'
        { Read-PingPongManConfig -Path (Join-Path $TestDrive 'missing.conf') } | Should -Throw
    }
}
