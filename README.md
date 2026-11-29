# pingpongman

[![CI](https://github.com/pichuang/pingpongman/actions/workflows/ci.yml/badge.svg)](https://github.com/pichuang/pingpongman/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/pichuang/pingpongman/badge)](https://scorecard.dev/viewer/?uri=github.com/pichuang/pingpongman)

Real-time ICMP, TCP, HTTP, HTTPS and DNS monitoring in **one PowerShell file**.
Ported from [upa/deadman](https://github.com/upa/deadman), MIT licensed.
Uses built-in PowerShell commands and system .NET APIs only: no modules,
external executables, compiled helpers, jobs or third-party runtime dependencies.

[Traditional Chinese documentation](README.zh-tw.md)

## Python edition

The Python edition runs on macOS and Linux. Both editions use the same native
probe configuration and support `expect=fail`. Relay probes are Python-only.

```sh
python3 python/pingpongman -s 50 python/pingpongman.conf
```

[English documentation](python/README.md) · [Traditional Chinese documentation](python/README.zh-TW.md)

## Quick start

Download and copy **only [pingpongman.ps1](pingpongman.ps1)** to the destination machine.
Open it in a text editor, search for **`Setting`**, and edit the target rows
inside `$script:EmbeddedConfig` immediately after the script parameters.
Save the same file, then run it in an interactive PowerShell console:

```powershell
.\pingpongman.ps1
.\pingpongman.ps1 -Sync
.\pingpongman.ps1 -Interval 1 -Timeout 3 -Scale 20 -LogDir .\logs
.\pingpongman.ps1 -Help
```

**No `.conf` download is required.** The `Setting` block already includes all
targets and explanatory comments from the optional `pingpongman.conf` example,
including the Blackair and intentional failure examples.
Only if you prefer a separate file, `-ConfigFile .\pingpongman.conf` explicitly
replaces these embedded targets. No adjacent config file is loaded automatically.
Follow your organization's execution policy; no execution-policy changes are
required by the program.

## Requirements and Windows coverage

- Windows PowerShell **5.1** with **.NET Framework 4.7.2 or newer** (4.8 recommended),
  or a PowerShell **7+** release supported on your operating system.
- Interactive `powershell.exe` or `pwsh` console (legacy conhost, Windows Terminal,
  or VS Code terminal). PowerShell ISE and redirected input/output are unsupported
  and receive an explicit diagnostic.
- Working DNS, network routes, trusted HTTPS certificate roots and system TLS
  configuration. Firewalls and ICMP permissions can cause failed probes.
- No administrator privileges are required for ordinary TCP/HTTP probes.

| Environment | Coverage / prerequisites |
|---|---|
| Windows 10 / Windows 11 | Target consoles; manual console validation remains required |
| Windows Server 2016 | Ensure Windows PowerShell 5.1 and .NET prerequisites; manual validation required |
| Windows Server 2012 | Install WMF 5.1 and a supported .NET Framework first; manual validation required |
| Windows Server 2022 / 2025 | Automated Pester CI on Windows PowerShell 5.1 and PowerShell 7 |
| macOS / Linux with PowerShell 7 | Same .NET probe and console APIs; not proof of legacy Windows compatibility |

CI on Server 2022/2025 is **not** a substitute for testing the actual Windows
10/11/Server 2012/2016 machines and their console hosts. PowerShell 7 releases have
their own OS support boundaries; this project does not extend them. Old systems
also need appropriate patches, TLS settings and certificate roots for modern
HTTPS sites when using `cert=verify`.

### No garbled terminal characters

The script, help and UI are printable ASCII English. RTT history uses digits
`1..8`, not Unicode blocks. No `chcp`, font change, encoding mutation or ANSI
support is required. Console colors/encoding are left unchanged. Only console
cursor visibility (Windows) and Ctrl+C handling are changed while running,
then restored in `finally`.

## Targets

The embedded block and optional example config include `ifconfig.blackair.io`
as an example endpoint for ICMP, TCP, HTTP and HTTPS:

```text
blackair-icmp  ifconfig.blackair.io
blackair-tcp   ifconfig.blackair.io via=tcp port=443
blackair-http  ifconfig.blackair.io/,200 via=http port=80
blackair-https ifconfig.blackair.io via=https port=443 cert=verify
blackair-https ifconfig.blackair.io/ip,. via=https port=443 cert=verify
```

The two HTTPS rows check the TLS handshake and an `/ip` response containing a
dot (as in an IPv4 address), respectively. Public endpoint behavior and your
network's policies can differ; these examples are not automated test dependencies.

### Intentional failure examples

The embedded and optional example configurations also enable these targets so
you can compare successful probes with runtime failures:

```text
fail-dns  1.1.1.1 via=dns port=53 no-such-host.invalid,*
fail-port ifconfig.blackair.io via=tcp port=81
```

| Target | Expected cause | How to fix |
|---|---|---|
| `fail-dns` | The reserved `.invalid` name has no A records | Query a real name and use a resolver reachable over UDP and TCP |
| `fail-port` | Port 81 is intentionally different from the working TCP sample's port 443; a closed port refuses connections, while a firewall may cause a timeout | Use the actual service port, such as 443; check the listener, route and firewall |

A public port is not guaranteed to stay closed. These probes demonstrate
runtime failures (`X`) without preventing other targets from being monitored.

Runtime failures are different from **invalid configuration**. For example,
`bad-port localhost via=tcp port=70000` stops startup with a source/line error.
Malformed rows are not enabled in the example.

### Configuration syntax

The embedded block and optional config file use the same strict parser, with
space- or tab-delimited fields:

| Protocol | Syntax | Success |
|---|---|---|
| ICMP | `name HOST` | Echo reply |
| TCP | `name HOST via=tcp port=N` | TCP connection established |
| HTTP | `name HOST/PATH,CODE via=http port=N` | GET returns exactly `CODE` (100..599) |
| HTTPS | `name HOST via=https port=N [cert=verify\|skip] [SNI]` | TLS handshake succeeds |
| HTTPS | `name HOST/PATH,TEXT via=https port=N [cert=verify\|skip] [SNI]` | GET returns 200 and body contains `TEXT` (case-sensitive) |
| DNS | `name HOST via=dns port=N NAME,PREFIX` | Both UDP and TCP return A records, all matching `PREFIX`; `*` accepts any nonempty A answer |

- Set `port=N` explicitly (1..65535) for every non-ICMP probe. Omit `via=` for ICMP.
  URL schemes, missing ports and `via=icmp` are rejected with source and line number.
- Options and the single positional parameter (HTTPS SNI or DNS `NAME,PREFIX`) can
  appear in any order after the address. HTTPS starts the path at the first `/`
  and the expected text at the following first comma; HTTP uses the same split
  for its expected status. For IPv6 with a path, use `[2001:db8::1]/health,200`.
- `cert=skip` is the HTTPS default and does not authenticate the server. Use
  `cert=verify` to require a trusted certificate matching `SNI` or `HOST` if
  omitted. An explicit `SNI` is used even with `cert=skip`. Neither mode changes
  global TLS or certificate policy.
- `expect=ok` is the default. `expect=fail` inverts the entire probe: an expected
  failure is a success with zero RTT, and an unexpected success counts as loss.
- Blank lines and full-line `#` comments are ignored; `---` separates groups.
  Names can repeat but must use 1..64 ASCII letters, digits, `_`, `-` or `.`, start
  with a letter or digit, and not end in a dot or use Windows device names.
- Unsupported (including relay/source), duplicate and unknown options are errors.

## Probes and timing

ICMP reports the echo reply RTT. Service probes report only the successful
TCP connect time (polled at roughly 10 ms), not hostname lookup or the application
check. Connecting has a **2-second** limit; the default overall deadline,
including hostname lookup, is **1 second** for ICMP and **3 seconds** otherwise.
IP literals skip hostname lookup.

HTTP checks the first response status without reading a body or following redirects.
HTTPS with a path also reads the response body until it finds the expected text
or the response ends.

Targets are probed concurrently by default; `-Sync` probes them one at a time.
`-AsyncMode` is accepted for compatibility and has no effect.
`-Interval` (default **1 second**) is the minimum spacing
between round starts, not an extra delay after a slow round. Rounds never overlap.
Both modes poll keyboard input and resize while probes are pending.

Some old .NET DNS operations cannot be promptly cancelled. On timeout/reset their
results are discarded, owned network resources are closed, and at most **one**
unfinished task is retained per target. That target reports
`Previous probe still finishing` rather than accumulating new work. Late faults
are observed before retrying.

## Display and controls

| Key | Action |
|---|---|
| Up / Down or `k` / `j` | Scroll the target list one row |
| Page Up / Page Down | Scroll one page |
| Home / End | Jump to the first / last page |
| R | Cancel the current round and reset every target's statistics |
| Q / Ctrl+C | Stop probing, dispose owned resources and restore console state |

Headings and the visible row range remain fixed; all targets continue to be
probed even when offscreen. Separators scroll with the target list. Resizing
clamps the offset, clears stale rows and clips narrow screens. Address columns
are shown at 80+ columns: `host:port` for services, `[v6]:port` for IPv6 services,
and just the host for ICMP. Negative targets start with `!`. Very short
windows show an enlargement hint but still accept keys. Rendering leaves the
last column/row unused to avoid console auto-scroll.

`LOSS%` counts failed sends; `AVG` averages **successful** RTTs only; `SNT` counts
completed probes (including failures). Current RTT/TTL are cleared on failure,
and the failure detail or HTTP status replaces stale RTT. Pending probes show
`>`; `-BlinkArrow` blinks this marker.

History is newest first, bounded to the latest **256** results per target:
`min(8, floor(RTT / Scale) + 1)` for success, `X` for failure, and `-` for an expected failure.
With `-Scale 10`, 0..<10 ms is `1`, 10..<20 is `2`, and 70+ is `8`.

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `-ConfigFile` | Embedded targets | Optional config file; also accepted positionally |
| `-Scale`, `-s` | 10 | Positive integer RTT bucket width in milliseconds |
| `-Interval` | 1 | Round-start interval, 0.01..86400 seconds |
| `-Timeout` | 1 ICMP, 3 otherwise | Override the per-probe deadline, 0.01..86400 seconds |
| `-Sync` | Off | Probe sequentially |
| `-AsyncMode`, `-a` | No effect | Accepted for compatibility |
| `-BlinkArrow`, `-b` | Off | Blink pending probe markers |
| `-LogDir`, `-l` | None | Append per-target text logs |
| `-Help`, `-h` | Off | Show help (`--help` is also accepted) |

Each line is `yyyy-MM-dd HH:mm:ss.ffffff RTT AVG SNT`, in local time with
RTTs in milliseconds. There is no filename extension.
The first occurrence of a name uses `<name>`; duplicates get `-2`, `-3`,
etc. in configuration order, skipping names already used by any configured
label (case-insensitive). The two HTTPS samples therefore use
`blackair-https` and `blackair-https-2`, without mixing records.
Keep configuration order stable when appending across runs.
Log write failures stop monitoring with an error rather than silently losing
data.

## Development and verification

Pester and PSScriptAnalyzer are **development-only** dependencies:

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser
Install-Module PSScriptAnalyzer -Scope CurrentUser
Invoke-Pester ./tests/ -Output Detailed -ExcludeTag Network
Invoke-ScriptAnalyzer ./pingpongman.ps1 -Severity Error,Warning -ExcludeRule PSAvoidUsingWriteHost
Invoke-ScriptAnalyzer ./pingpongman.ps1 -Settings @{
    IncludeRules = @('PSUseCompatibleSyntax')
    Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') } }
}
```

Tests use deterministic task completions and controlled local TCP/HTTP/TLS/DNS
services, not public internet endpoints. Viewport/key tests need no real console.
The `Fuzz` tag covers generated parser and bounded-state cases. Real ICMP tests
are tagged `Network` because host permissions/firewalls vary.

Before delivery, manually check on the actual target Windows machines:
launch with only the script, each protocol including trusted/untrusted HTTPS,
Up/Down with more targets than rows, slow DNS/probes while scrolling, resize to
narrow/short windows, reset while busy, quit/Ctrl+C, and original console state.
Record the exact OS, PowerShell/.NET versions and console host; do not infer
this coverage from the CI runner names.

CI retains Windows Server 2022/2025 x PowerShell 5.1/7. Actions are SHA-pinned.
Development delivery uses `develop` -> PR to protected `main` and requires the
four configured Windows CI checks. A review is currently optional for solo
development; verify live protection settings before merging and never bypass them.
Release archives include the script, optional config/docs and MIT license.
Users need only the script, which includes the copyright and license notice.

## Provenance and change history

pingpongman is the PowerShell adaptation formerly named **deadman-pwsh**.
It is not a rename of the original Python project.

- **Original Python project:** [upa/deadman](https://github.com/upa/deadman),
  designed for Interop Tokyo ShowNet by the ShowNet NOC team. Its
  [commit history](https://github.com/upa/deadman/commits/master/) and
  [MIT license](https://github.com/upa/deadman/blob/master/LICENSE) remain upstream.
- **PowerShell adaptation:** began with
  [6c5286d](https://github.com/pichuang/pingpongman/commit/6c5286d) on 2026-03-30;
  [c8c0498](https://github.com/pichuang/pingpongman/commit/c8c0498) consolidated
  the program into one script on 2026-03-31.
- **Four-protocol rewrite:** [6120b68](https://github.com/pichuang/pingpongman/commit/6120b68)
  added HTTP/HTTPS, strict configuration, independent task deadlines, numeric
  ASCII history and target-list scrolling on 2026-11-27.
- **pingpongman rename:** the repository was renamed in place, retaining Git
  commit IDs, issues and pull requests. The runtime entry points are now
  `pingpongman.ps1` and optional `pingpongman.conf`; protocol behavior is unchanged.
  Historical commits and published release assets retain their original
  `deadman-pwsh` / `deadman.ps1` names rather than rewriting the past.

See this adaptation's [full history](https://github.com/pichuang/pingpongman/commits/main/).
Both the upstream copyright and existing PowerShell adaptation copyright are
preserved in [LICENSE](LICENSE) and in the distributable script.

## License and acknowledgements

[MIT License](LICENSE), with upstream attribution preserved.
Original Python design: [upa/deadman](https://github.com/upa/deadman) and the
Interop Tokyo ShowNet NOC team. See [SECURITY.md](SECURITY.md) for private
vulnerability reporting.
