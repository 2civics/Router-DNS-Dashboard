<#PSScriptInfo

.VERSION 1.0.4

.GUID be258963-0c05-4b09-bd95-100092ef9ab7

.AUTHOR waresoft

.COMPANYNAME waresoft

.COPYRIGHT Licensed under the MIT License -- Copyright (c) 2026 Danny Wareham (waresoft / 2civics)

.TAGS Router DNS WireGuard OpenWrt GLiNet pfSense OPNsense UniFi Merlin dnsmasq Unbound AdGuardHome nftables iptables Firewall Dashboard WPF SSH Networking Windows

.LICENSEURI https://opensource.org/licenses/MIT

.PROJECTURI https://github.com/2civics/Router-DNS-Dashboard

.RELEASENOTES
1.0.4
- Now signed with Microsoft Azure Artifact Signing (Authenticode). No functional changes from the previous version.

1.0.3 - ASUS and multi-profile SSH connection fixes
- Fix a connection crash on ASUS routers (such as the ZenWiFi XT8) and Entware setups by using the router's built-in system shell
- Fix SSH login failures when using a router-specific private key file alongside other saved keys on Windows

1.0.2 - DNS Redirected (Port 53) counter
- Add DNS Redirected counter to track port 53 bypass attempts intercepted via NAT (iptables, nftables, and BSD pf)
- Include DNS Redirected count in the UI summary bar and copied clipboard report
- Switch bottom stat bar from UniformGrid to proportional Grid so Memory / Avg never clips at smaller widths

1.0.1 - Bug fixes and audit improvements
- Fix DoT/DoH blocked packet counter for OpenWrt fw3/fw4 jump/zone targets, nft/ipset DoH/DoT sets, and pf port lists
- Add Source and Destination IP columns (and search filtering + numeric Pkts sorting) to DNS Firewall Audit
- Fix AdGuard Home HTTP port detection, multi-instance dnsmasq SIGUSR1 log selection, and nftables parser edge cases
- Cancel in-flight SSH poll cleanly when switching or saving router profiles; save profiles as UTF-8

1.0.0 - Initial release
- Live DNS cache hit ratio gauge, local vs. upstream breakdown, and resolver table
- Auto-detects GL.iNet, OpenWrt (fw3/fw4), Asuswrt-Merlin, DD-WRT, FreshTomato, UniFi OS, EdgeOS, pfSense, and OPNsense
- Supports dnsmasq, Unbound, and AdGuard Home detection, plus nftables, iptables, and BSD pf rules
- WireGuard DNS path inspection, searchable DNS firewall audit (53/853/443), and raw snapshot view
- First-run connection prompt and multi-router profile storage in %APPDATA%\RouterDnsDashboard
- Windows Dark/Light theme auto-detection with toggle and clean SSH process teardown on exit

#>

<#
.SYNOPSIS
    Universal Router DNS Cache & WireGuard Dashboard (WPF)
.DESCRIPTION
    A Windows desktop app that connects to your router over SSH to show how well DNS caching is working, where lookups are sent, WireGuard VPN activity, and DNS firewall rules. Auto-detects GL.iNet, OpenWrt, Merlin, UniFi, and pfSense/OPNsense, saves multiple router profiles, and adapts to Dark or Light mode.








.PARAMETER ShowConsole
    Keep the PowerShell console visible for debugging.
#>

param(
    [switch]$ShowConsole
)

$ErrorActionPreference = 'Stop'

# ==============================================================================
# ENSURE STA THREAD FOR WPF (Required in both PS 5.1 and 7.x)
# ==============================================================================
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    $exePath = (Get-Process -Id $PID).MainModule.FileName
    $argList = @('-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($ShowConsole) {
        $argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-ShowConsole')
    }
    Start-Process -FilePath $exePath -ArgumentList $argList
    exit
}

# ==============================================================================
# WIN32 INTEROP: HIDE CONSOLE + DYNAMIC DARK/LIGHT TITLE BAR (C# 5)
# ==============================================================================
if (-not ([System.Management.Automation.PSTypeName]'RouterNativeUIv4').Type) {
    $nativeCode = @'
using System;
using System.Runtime.InteropServices;

public static class RouterNativeUIv4 {
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetConsoleWindow();

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("dwmapi.dll", PreserveSig = true)]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    public static void HideConsole() {
        IntPtr h = GetConsoleWindow();
        if (h != IntPtr.Zero) {
            ShowWindow(h, 0);
        }
    }

    public static void SetTitleBarTheme(IntPtr hwnd, bool isDark) {
        if (hwnd == IntPtr.Zero) {
            return;
        }
        int useDark = isDark ? 1 : 0;
        if (DwmSetWindowAttribute(hwnd, 20, ref useDark, sizeof(int)) != 0) {
            DwmSetWindowAttribute(hwnd, 19, ref useDark, sizeof(int));
        }
        int captionColor = isDark ? 0x0017110D : 0x00F8F5F3;
        int textColor    = isDark ? 0x00FCF6F0 : 0x002A170F;
        DwmSetWindowAttribute(hwnd, 35, ref captionColor, sizeof(int));
        DwmSetWindowAttribute(hwnd, 36, ref textColor, sizeof(int));
    }
}
'@
    Add-Type -TypeDefinition $nativeCode -Language CSharp
}

if (-not $ShowConsole) {
    [RouterNativeUIv4]::HideConsole()
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

function Show-FatalDialog {
    param([string]$Title, [string]$Message)
    try {
        [void][System.Windows.MessageBox]::Show(
            $Message,
            $Title,
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Error
        )
    } catch {}
}

# ==============================================================================
# PROFILE PERSISTENCE (%APPDATA%\RouterDnsDashboard\profiles.json)
# No personal defaults are embedded in this script; first run prompts the user.
# ==============================================================================
$script:ProfileDir  = Join-Path -Path $env:APPDATA -ChildPath 'RouterDnsDashboard'
$script:ProfileFile = Join-Path -Path $script:ProfileDir -ChildPath 'profiles.json'

function Load-RouterProfiles {
    $list = New-Object System.Collections.Generic.List[object]
    $activeName = ''

    if (Test-Path -LiteralPath $script:ProfileFile) {
        try {
            $raw = Get-Content -LiteralPath $script:ProfileFile -Raw -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json
                if ($null -ne $parsed -and $null -ne $parsed.Profiles) {
                    foreach ($p in @($parsed.Profiles)) {
                        if ($null -eq $p -or [string]::IsNullOrWhiteSpace($p.RouterHost)) { continue }
                        $list.Add([PSCustomObject]@{
                            Name           = if ([string]::IsNullOrWhiteSpace($p.Name)) { [string]$p.RouterHost } else { [string]$p.Name }
                            RouterHost     = [string]$p.RouterHost
                            RouterUser     = if ([string]::IsNullOrWhiteSpace($p.RouterUser)) { 'root' } else { [string]$p.RouterUser }
                            RouterPort     = if ($null -ne $p.RouterPort -and [int]$p.RouterPort -gt 0) { [int]$p.RouterPort } else { 22 }
                            SshKeyPath     = if ($null -eq $p.SshKeyPath) { '' } else { [string]$p.SshKeyPath }
                            UseSudo        = [bool]$p.UseSudo
                            TimeoutSeconds = if ($null -ne $p.TimeoutSeconds -and [int]$p.TimeoutSeconds -ge 5) { [int]$p.TimeoutSeconds } else { 18 }
                        })
                    }
                    if ($list.Count -gt 0) {
                        $activeName = if ([string]::IsNullOrWhiteSpace($parsed.ActiveProfile)) { $list[0].Name } else { [string]$parsed.ActiveProfile }
                    }
                }
            }
        } catch {}
    }

    return [PSCustomObject]@{
        ActiveProfile = $activeName
        Profiles      = $list
    }
}

function Save-RouterProfiles {
    param($Store)
    try {
        if (-not (Test-Path -LiteralPath $script:ProfileDir)) {
            [void](New-Item -ItemType Directory -Path $script:ProfileDir -Force)
        }
        $payload = [PSCustomObject]@{
            ActiveProfile = $Store.ActiveProfile
            Profiles      = @($Store.Profiles.ToArray())
        }
        $json = $payload | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $script:ProfileFile -Value $json -Encoding UTF8
    } catch {}
}

# ==============================================================================
# THEME DETECTION & PALETTE DEFINITIONS
# ==============================================================================
function Get-WindowsAppTheme {
    try {
        $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        if (Test-Path -LiteralPath $regPath) {
            $props = Get-ItemProperty -LiteralPath $regPath -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue
            if ($null -ne $props -and $null -ne $props.AppsUseLightTheme) {
                if ([int]$props.AppsUseLightTheme -eq 1) { return 'Light' }
                return 'Dark'
            }
        }
    } catch {}
    return 'Dark'
}

$ThemePalettes = @{
    Dark = @{
        BgBase         = '#0D1117'
        BgCard         = '#161B22'
        BgElevated     = '#1C2330'
        BgInput        = '#12171E'
        BgRaw          = '#0B0F14'
        BgGridAlt      = '#161C26'
        BgGridHover    = '#1F2937'
        BgGridSelect   = '#1E3A5F'
        BgTrack        = '#21262D'
        BgLogo         = '#162333'
        BorderLogo     = '#1F4068'
        BorderSubtle   = '#2A3441'
        BorderInput    = '#30363D'
        GridLine       = '#21262D'
        TextPrimary    = '#F0F6FC'
        TextBody       = '#E6EDF3'
        TextSecondary  = '#8B949E'
        TextMuted      = '#6E7681'
        TextCode       = '#C9D1D9'
        TextRaw        = '#9FB3C8'
        TextSelect     = '#FFFFFF'
        AccentCyan     = '#38BDF8'
        AccentEmerald  = '#34D399'
        AccentAmber    = '#FBBF24'
        AccentViolet   = '#A78BFA'
        AccentCoral    = '#F87171'
        BtnGhostBg     = '#1C2330'
        BtnGhostHover  = '#263042'
        BtnGhostFg     = '#C9D1D9'
        WgBannerBg     = '#171626'
        WgBannerBorder = '#3B3166'
        WgChipBg       = '#221E3A'
        WgChipBorder   = '#4C3F85'
        WgChipFg       = '#C4B5FD'
    }
    Light = @{
        BgBase         = '#F3F5F8'
        BgCard         = '#FFFFFF'
        BgElevated     = '#EEF2F6'
        BgInput        = '#F8FAFC'
        BgRaw          = '#F8FAFC'
        BgGridAlt      = '#F8FAFC'
        BgGridHover    = '#E2E8F0'
        BgGridSelect   = '#DBEAFE'
        BgTrack        = '#E2E8F0'
        BgLogo         = '#E0F2FE'
        BorderLogo     = '#7DD3FC'
        BorderSubtle   = '#D8DEE9'
        BorderInput    = '#CBD5E1'
        GridLine       = '#E2E8F0'
        TextPrimary    = '#0F172A'
        TextBody       = '#1E293B'
        TextSecondary  = '#475569'
        TextMuted      = '#64748B'
        TextCode       = '#1E293B'
        TextRaw        = '#334155'
        TextSelect     = '#0F172A'
        AccentCyan     = '#0284C7'
        AccentEmerald  = '#059669'
        AccentAmber    = '#D97706'
        AccentViolet   = '#7C3AED'
        AccentCoral    = '#DC2626'
        BtnGhostBg     = '#FFFFFF'
        BtnGhostHover  = '#E2E8F0'
        BtnGhostFg     = '#1E293B'
        WgBannerBg     = '#F5F3FF'
        WgBannerBorder = '#C4B5FD'
        WgChipBg       = '#EDE9FE'
        WgChipBorder   = '#A78BFA'
        WgChipFg       = '#5B21B6'
    }
}

# ==============================================================================
# UNIVERSAL POSIX REMOTE PROBE SCRIPT (BusyBox ash / dash / bash / FreeBSD sh)
# ==============================================================================
$RemoteShellScript = @'
echo "===PLATFORM==="
echo "OS_KERNEL=$(uname -s 2>/dev/null)"
echo "OS_ARCH=$(uname -m 2>/dev/null)"
echo "HOSTNAME=$(uname -n 2>/dev/null)"
echo "EPOCH_NOW=$(date +%s 2>/dev/null)"
[ -r /etc/openwrt_release ] && cat /etc/openwrt_release 2>/dev/null
[ -r /etc/glversion ] && echo "GL_VERSION=$(cat /etc/glversion 2>/dev/null)"
[ -r /proc/gl_hw_info ] && echo "GL_HW=$(cat /proc/gl_hw_info 2>/dev/null)"
[ -r /etc/version ] && echo "PFSENSE_VER=$(cat /etc/version 2>/dev/null)"
if command -v opnsense-version >/dev/null 2>&1; then
    echo "OPNSENSE_VER=$(opnsense-version 2>/dev/null)"
fi
if [ -r /etc/os-release ]; then
    grep -E "^(PRETTY_NAME|ID|VERSION_ID)=" /etc/os-release 2>/dev/null
fi
if [ -d /etc/unifi-os ] || [ -d /usr/lib/unifi ]; then
    echo "UNIFI_OS=1"
fi
if command -v ubnt-device-info >/dev/null 2>&1; then
    echo "UBNT_MODEL=$(ubnt-device-info model 2>/dev/null)"
fi
if command -v nvram >/dev/null 2>&1; then
    echo "NVRAM_PROD=$(nvram get productid 2>/dev/null)"
    echo "NVRAM_MODEL=$(nvram get model 2>/dev/null)"
    echo "NVRAM_FIRM=$(nvram get firmver 2>/dev/null)"
    echo "NVRAM_BUILD=$(nvram get buildno 2>/dev/null)"
    echo "NVRAM_EXT=$(nvram get extendno 2>/dev/null)"
    echo "NVRAM_DDWRT=$(nvram get DD_BOARD 2>/dev/null)"
fi

echo "===SYSINFO==="
[ -r /proc/uptime ] && echo "PROC_UPTIME=$(cat /proc/uptime 2>/dev/null)"
[ -r /proc/loadavg ] && echo "PROC_LOAD=$(cat /proc/loadavg 2>/dev/null)"
if command -v sysctl >/dev/null 2>&1; then
    echo "BSD_BOOT=$(sysctl -n kern.boottime 2>/dev/null)"
    echo "BSD_LOAD=$(sysctl -n vm.loadavg 2>/dev/null)"
fi
echo "UPTIME_CMD=$(uptime 2>/dev/null)"

echo "===DNS_PROCS==="
DM_PIDS=$(pgrep -x dnsmasq 2>/dev/null || pidof dnsmasq 2>/dev/null)
UB_PIDS=$(pgrep -x unbound 2>/dev/null || pidof unbound 2>/dev/null)
AGH_PIDS=$(pgrep -f AdGuardHome 2>/dev/null || pidof AdGuardHome 2>/dev/null)
echo "DM_PIDS=$DM_PIDS"
echo "UB_PIDS=$UB_PIDS"
echo "AGH_PIDS=$AGH_PIDS"

echo "===LISTENERS==="
if command -v sockstat >/dev/null 2>&1; then
    sockstat -l -4 -6 2>/dev/null | grep -E ":(53|5353|5453|3053|853|953)([^0-9]|$)"
else
    (ss -tulnp 2>/dev/null || netstat -tulnp 2>/dev/null || netstat -tuln 2>/dev/null) | grep -E ":(53|5353|5453|3053|853)([^0-9]|$)"
fi

echo "===DNSMASQ_STATS==="
if [ -n "$DM_PIDS" ]; then
    for p in $DM_PIDS; do
        kill -USR1 "$p" 2>/dev/null || kill -10 "$p" 2>/dev/null
    done
    sleep 1
    DM_LOG=""
    if command -v logread >/dev/null 2>&1; then
        DM_LOG=$(logread 2>/dev/null | grep "dnsmasq" | tail -n 250)
    fi
    if [ -z "$DM_LOG" ] && command -v journalctl >/dev/null 2>&1; then
        DM_LOG=$(journalctl -t dnsmasq -n 250 --no-pager 2>/dev/null)
        if [ -z "$DM_LOG" ]; then
            DM_LOG=$(journalctl -u dnsmasq -n 250 --no-pager 2>/dev/null)
        fi
    fi
    if [ -z "$DM_LOG" ]; then
        for lf in /tmp/syslog.log /var/log/syslog /var/log/messages /tmp/var/log/messages /var/log/dnsmasq.log; do
            if [ -r "$lf" ]; then
                FOUND_LOG=$(grep "dnsmasq" "$lf" 2>/dev/null | tail -n 250)
                if [ -n "$FOUND_LOG" ]; then
                    DM_LOG="$FOUND_LOG"
                    break
                fi
            fi
        done
    fi
    [ -n "$DM_LOG" ] && printf '%s\n' "$DM_LOG"
fi

echo "===DNSMASQ_CONF==="
grep -hE "^(server=|cache-size=|interface=|listen-address=|no-resolv|bogus-priv|local-service|dns-forward-max)" \
    /tmp/etc/dnsmasq.conf* /etc/dnsmasq.conf /etc/dnsmasq.d/*.conf /run/dnsmasq.conf.d/*.conf /jffs/configs/dnsmasq.conf* /usr/local/etc/dnsmasq.conf 2>/dev/null | head -n 80

echo "===UNBOUND_STATS==="
UB_CONF=""
for ucf in /var/unbound/unbound.conf /usr/local/etc/unbound/unbound.conf /etc/unbound/unbound.conf /var/etc/unbound.conf; do
    if [ -r "$ucf" ]; then
        UB_CONF="$ucf"
        break
    fi
done
if [ -n "$UB_PIDS" ] && command -v unbound-control >/dev/null 2>&1; then
    if [ -n "$UB_CONF" ]; then
        unbound-control -c "$UB_CONF" stats_noreset 2>&1
    else
        unbound-control stats_noreset 2>&1
    fi
fi

echo "===UNBOUND_FORWARDS==="
if [ -n "$UB_PIDS" ] && command -v unbound-control >/dev/null 2>&1; then
    if [ -n "$UB_CONF" ]; then
        unbound-control -c "$UB_CONF" list_forwards 2>/dev/null
    else
        unbound-control list_forwards 2>/dev/null
    fi
fi

echo "===UNBOUND_CONF==="
if [ -n "$UB_CONF" ]; then
    grep -hE "^[[:space:]]*(interface:|port:|msg-cache-size:|rrset-cache-size:|forward-addr:|prefetch:|do-ip4:|do-ip6:|access-control:)" \
        "$UB_CONF" /var/unbound/*.conf /etc/unbound/unbound.conf.d/*.conf 2>/dev/null | head -n 60
fi

echo "===AGH_CONF==="
AGH_CFG=""
for acf in /etc/AdGuardHome/config.yaml /etc/adguardhome.yaml /etc/AdGuardHome.yaml /opt/AdGuardHome/AdGuardHome.yaml /opt/AdGuardHome/config.yaml /usr/local/etc/AdGuardHome.yaml /var/db/adguardhome/AdGuardHome.yaml; do
    if [ -r "$acf" ]; then
        AGH_CFG="$acf"
        break
    fi
done
if [ -n "$AGH_CFG" ]; then
    grep -E "^(bind_host:|bind_port:|  (bind_host|bind_port|address|port|cache_size|cache_ttl_min|cache_ttl_max):|    - [\"']?(https?://|tls://|quic://|sdns://|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|\[))" "$AGH_CFG" 2>/dev/null | head -n 50
fi

echo "===AGH_STATS==="
if [ -n "$AGH_PIDS" ] && [ -n "$AGH_CFG" ]; then
    AGH_HTTP_PORT=$(awk '
        /^bind_port:/ { gsub(/[^0-9]/, "", $2); if ($2 != "") { print $2; exit } }
        /^http:/ { in_http=1; next }
        in_http && /^[^ ]/ { in_http=0 }
        in_http && /^[[:space:]]+(address|port|bind_port):/ {
            val=$2
            sub(/.*:/, "", val)
            gsub(/[^0-9]/, "", val)
            if (val != "") { print val; exit }
        }
    ' "$AGH_CFG" 2>/dev/null)
    [ -z "$AGH_HTTP_PORT" ] && AGH_HTTP_PORT=3000
    if command -v curl >/dev/null 2>&1; then
        curl -s -m 2 "http://127.0.0.1:${AGH_HTTP_PORT}/control/stats" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- -T 2 "http://127.0.0.1:${AGH_HTTP_PORT}/control/stats" 2>/dev/null
    fi
    echo ""
fi

echo "===NET_ADDR==="
if command -v ip >/dev/null 2>&1; then
    ip -o -4 addr show 2>/dev/null
fi

echo "===IFCONFIG==="
ifconfig -a 2>/dev/null || ifconfig 2>/dev/null

echo "===WG_SHOW==="
if command -v wg >/dev/null 2>&1; then
    wg show 2>/dev/null
fi

NFT_OUT=""
HAS_NFT=0
if command -v nft >/dev/null 2>&1; then
    NFT_OUT=$(nft -a list ruleset 2>/dev/null)
    if printf '%s\n' "$NFT_OUT" | grep -q "table "; then
        HAS_NFT=1
        echo "===FW_NFT==="
        printf '%s\n' "$NFT_OUT"
    fi
fi
COLLECT_IPT=0
if [ "$HAS_NFT" -eq 0 ]; then
    COLLECT_IPT=1
elif command -v iptables >/dev/null 2>&1; then
    if iptables -V 2>/dev/null | grep -qv "nf_tables"; then
        COLLECT_IPT=1
    fi
fi
if [ "$COLLECT_IPT" -eq 1 ]; then
    if command -v iptables >/dev/null 2>&1; then
        echo "===FW_IPT_NAT==="
        iptables -t nat -L -n -v --line-numbers 2>/dev/null
        echo "===FW_IPT_FILTER==="
        iptables -L -n -v --line-numbers 2>/dev/null
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        echo "===FW_IP6T_NAT==="
        ip6tables -t nat -L -n -v --line-numbers 2>/dev/null
        echo "===FW_IP6T_FILTER==="
        ip6tables -L -n -v --line-numbers 2>/dev/null
    fi
fi

if command -v pfctl >/dev/null 2>&1; then
    echo "===FW_PF_FILTER==="
    pfctl -vvsr 2>/dev/null
    echo "===FW_PF_NAT==="
    pfctl -vvsn 2>/dev/null
    echo "===PF_STATES==="
    pfctl -ss 2>/dev/null | grep -E ":53([^0-9]|$)" | head -n 80
fi

echo "===CONNTRACK_DNS==="
if [ -r /proc/net/nf_conntrack ]; then
    grep "dport=53 " /proc/net/nf_conntrack 2>/dev/null | head -n 80
elif [ -r /proc/net/ip_conntrack ]; then
    grep "dport=53 " /proc/net/ip_conntrack 2>/dev/null | head -n 80
elif command -v conntrack >/dev/null 2>&1; then
    (conntrack -L -p udp --dport 53 2>/dev/null; conntrack -L -p tcp --dport 53 2>/dev/null) | head -n 80
fi
echo "===END==="
'@

# ==============================================================================
# HELPER FUNCTIONS (Pure ASCII, PS 5.1 & 7.x Safe)
# ==============================================================================
$script:BrushConv = New-Object System.Windows.Media.BrushConverter

function New-SolidBrush {
    param([string]$Hex)
    return $script:BrushConv.ConvertFromString($Hex)
}

function Format-IntComma {
    param([int64]$Value)
    return $Value.ToString('N0')
}

function Format-ByteCount {
    param([int64]$Bytes)
    if ($Bytes -ge 1073741824) { return ('{0:N1}G' -f ($Bytes / 1073741824.0)) }
    if ($Bytes -ge 1048576)    { return ('{0:N1}M' -f ($Bytes / 1048576.0)) }
    if ($Bytes -ge 1024)       { return ('{0:N1}K' -f ($Bytes / 1024.0)) }
    return ([string]$Bytes)
}

function Convert-ToInt64 {
    param($Value)
    if ($null -eq $Value) { return [int64]0 }
    if ($Value -is [int64]) { return $Value }
    if ($Value -is [int32]) { return [int64]$Value }
    $d = 0.0
    if ([double]::TryParse([string]$Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
        return [int64][Math]::Round($d)
    }
    return [int64]0
}

function Convert-IptCount {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return [int64]0 }
    $t = $Text.Trim().ToUpperInvariant()
    if ($t -match '^([0-9]+(?:\.[0-9]+)?)([KMGT]?)$') {
        $num = [double]$matches[1]
        switch ($matches[2]) {
            'K' { return [int64]($num * 1000.0) }
            'M' { return [int64]($num * 1000000.0) }
            'G' { return [int64]($num * 1000000000.0) }
            'T' { return [int64]($num * 1000000000000.0) }
            default { return [int64]$num }
        }
    }
    return [int64]0
}

function Convert-MaskToCidr {
    param([string]$Mask)
    if ([string]::IsNullOrWhiteSpace($Mask)) { return '24' }
    $m = $Mask.Trim()
    try {
        [uint32]$val = 0
        if ($m -match '^0x([0-9a-fA-F]{8})$') {
            $val = [Convert]::ToUInt32($matches[1], 16)
        } elseif ($m -match '^(\d+)\.(\d+)\.(\d+)\.(\d+)$') {
            $val = (([uint32]$matches[1]) -shl 24) -bor (([uint32]$matches[2]) -shl 16) -bor (([uint32]$matches[3]) -shl 8) -bor ([uint32]$matches[4])
        } else {
            return '24'
        }
        $bits = 0
        for ($i = 31; $i -ge 0; $i--) {
            if (($val -band ([uint32]1 -shl $i)) -ne 0) { $bits++ } else { break }
        }
        return [string]$bits
    } catch {}
    return '24'
}

function Format-DurationSeconds {
    param([double]$Seconds)
    if ($Seconds -lt 0) { return 'N/A' }
    $ts = [TimeSpan]::FromSeconds($Seconds)
    return ('{0}d {1}h {2}m' -f [int]$ts.TotalDays, $ts.Hours, $ts.Minutes)
}

function Get-UpstreamRole {
    param([string]$ServerAddr)
    if ([string]::IsNullOrWhiteSpace($ServerAddr)) { return 'Upstream Resolver' }
    if ($ServerAddr -like '127.0.0.1#5453*')  { return 'Encrypted Proxy (dnsproxy)' }
    if ($ServerAddr -like '127.0.0.1#3053*')  { return 'AdGuard Home (Local Proxy)' }
    if ($ServerAddr -like '127.0.0.1#5353*' -or $ServerAddr -like '127.0.0.1#5335*') { return 'Local Unbound / DoT Proxy' }
    if ($ServerAddr -like '127.0.0.1#*')      { return 'Local Loopback Resolver' }
    if ($ServerAddr -like '::1#*')            { return 'Local IPv6 Loopback' }
    if ($ServerAddr -like '114.114.114.114*') { return 'Router Firmware Probe (CN DNS)' }
    if ($ServerAddr -like '8.8.8.8*' -or $ServerAddr -like '8.8.4.4*') { return 'Google DNS / Router Probe' }
    if ($ServerAddr -like '1.1.1.1*' -or $ServerAddr -like '1.0.0.1*') { return 'Cloudflare DNS' }
    if ($ServerAddr -like '9.9.9.9*')         { return 'Quad9 DNS' }
    if ($ServerAddr -like '208.67.222.*' -or $ServerAddr -like '208.67.220.*') { return 'OpenDNS' }
    return 'Upstream Resolver'
}

function Parse-KvLines {
    param([string[]]$Lines)
    $map = @{}
    foreach ($ln in @($Lines)) {
        if ([string]::IsNullOrWhiteSpace($ln)) { continue }
        $idx = $ln.IndexOf('=')
        if ($idx -gt 0) {
            $k = $ln.Substring(0, $idx).Trim()
            $v = $ln.Substring($idx + 1).Trim()
            if ($v.Length -ge 2 -and (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'")))) {
                $v = $v.Substring(1, $v.Length - 2)
            }
            $map[$k] = $v
        }
    }
    return $map
}

function Parse-IptablesSection {
    param(
        [string[]]$Lines,
        [string]$TableName,
        [bool]$DefaultHasOpt
    )
    $rules = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines -or $Lines.Count -eq 0) {
        return ,$rules
    }

    $currentChain = ''
    $hasOptCol = $DefaultHasOpt

    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^Chain\s+(\S+)') {
            $currentChain = $matches[1]
            continue
        }
        if ($line -match '^\s*num\s+pkts') {
            $hasOptCol = ($line -match '\bopt\b')
            continue
        }

        if ($hasOptCol) {
            if ($line -match '^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*(.*)$') {
                $pktsNum = Convert-IptCount -Text $matches[2]
                $rules.Add([PSCustomObject]@{
                    Table      = $TableName
                    Chain      = $currentChain
                    Num        = $matches[1]
                    Packets    = $matches[2]
                    PacketsNum = $pktsNum
                    Bytes      = $matches[3]
                    Target     = $matches[4]
                    Proto      = $matches[5]
                    InIf       = $matches[7]
                    OutIf      = $matches[8]
                    Source     = $matches[9]
                    Dest       = $matches[10]
                    Details    = $matches[11].Trim()
                })
            }
        } else {
            if ($line -match '^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*(.*)$') {
                $pktsNum = Convert-IptCount -Text $matches[2]
                $rules.Add([PSCustomObject]@{
                    Table      = $TableName
                    Chain      = $currentChain
                    Num        = $matches[1]
                    Packets    = $matches[2]
                    PacketsNum = $pktsNum
                    Bytes      = $matches[3]
                    Target     = $matches[4]
                    Proto      = $matches[5]
                    InIf       = $matches[6]
                    OutIf      = $matches[7]
                    Source     = $matches[8]
                    Dest       = $matches[9]
                    Details    = $matches[10].Trim()
                })
            }
        }
    }
    return ,$rules
}

function Parse-NftablesSection {
    param([string[]]$Lines)

    $rules = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines -or $Lines.Count -eq 0) {
        return ,$rules
    }

    $curTable = ''
    $curChain = ''
    $inChain  = $false
    $depth    = 0
    $ruleNum  = 0

    foreach ($rawLine in $Lines) {
        if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }
        $line = $rawLine.Trim()

        $noComment = [System.Text.RegularExpressions.Regex]::Replace($line, 'comment\s+"[^"]*"', '')
        $openBr    = ([System.Text.RegularExpressions.Regex]::Matches($noComment, '\{')).Count
        $closeBr   = ([System.Text.RegularExpressions.Regex]::Matches($noComment, '\}')).Count

        if ($depth -eq 0 -and $line -match '^table\s+(\S+)\s+(\S+)\s*\{') {
            $curTable = ('nft ' + $matches[1] + ':' + $matches[2])
            $depth += ($openBr - $closeBr)
            continue
        }

        if ($depth -eq 1 -and $line -match '^chain\s+(\S+)\s*\{') {
            $curChain = $matches[1]
            $ruleNum  = 0
            $depth += ($openBr - $closeBr)
            $inChain  = ($depth -eq 2)
            continue
        }

        if ($inChain -and $depth -eq 2) {
            if ($line -eq '}') {
                $inChain  = $false
                $curChain = ''
                $depth += ($openBr - $closeBr)
                continue
            }
            if ($line -match '^type\s+\S+\s+hook\s+') {
                $depth += ($openBr - $closeBr)
                continue
            }

            $ruleNum++
            $pktsNum  = [int64]0
            $bytesNum = [int64]0
            if ($line -match '\bcounter\s+packets\s+(\d+)\s+bytes\s+(\d+)') {
                $pktsNum  = [int64]$matches[1]
                $bytesNum = [int64]$matches[2]
            }

            $inIf = '*'
            if ($line -match '\biifname\s+"([^"]+)"') { $inIf = $matches[1] }
            elseif ($line -match '\biifname\s+(\{[^}]+\}|\S+)') { $inIf = $matches[1] }
            elseif ($line -match '\biif\s+"([^"]+)"') { $inIf = $matches[1] }
            elseif ($line -match '\biif\s+(\{[^}]+\}|\S+)') { $inIf = $matches[1] }

            $outIf = '*'
            if ($line -match '\boifname\s+"([^"]+)"') { $outIf = $matches[1] }
            elseif ($line -match '\boifname\s+(\{[^}]+\}|\S+)') { $outIf = $matches[1] }
            elseif ($line -match '\boif\s+"([^"]+)"') { $outIf = $matches[1] }
            elseif ($line -match '\boif\s+(\{[^}]+\}|\S+)') { $outIf = $matches[1] }

            $proto = 'all'
            if ($line -match '\bmeta\s+l4proto\s+(\{[^}]+\}|\S+)') { $proto = $matches[1] }
            elseif ($line -match '\b(udp|tcp)\s+(?:dport|sport)\b') { $proto = $matches[1] }
            elseif ($line -match '\b(icmpv6|icmp)\b') { $proto = $matches[1] }

            $targetLine = [System.Text.RegularExpressions.Regex]::Replace($noComment, '\bprefix\s+"[^"]*"', '')
            $target = 'RULE'
            if ($targetLine -match '\b(jump|goto)\s+(\S+)') {
                $target = ($matches[1].ToUpperInvariant() + ':' + $matches[2])
            } elseif ($targetLine -match '\b(redirect|dnat|snat|masquerade|tproxy|accept|drop|reject|return)\b') {
                $target = $matches[1].ToUpperInvariant()
            }

            $srcIp = '*'
            if ($line -match '\bip6?\s+saddr\s+(!=\s*)?(\{[^}]+\}|\S+)') { $srcIp = ($matches[1] + $matches[2]).Trim() }
            $dstIp = '*'
            if ($line -match '\bip6?\s+daddr\s+(!=\s*)?(\{[^}]+\}|\S+)') { $dstIp = ($matches[1] + $matches[2]).Trim() }

            $cleanDetails = [System.Text.RegularExpressions.Regex]::Replace($line, '\bcounter\s+packets\s+\d+\s+bytes\s+\d+\s*', '')
            $cleanDetails = [System.Text.RegularExpressions.Regex]::Replace($cleanDetails, '\s*#\s*handle\s+\d+\s*$', '').Trim()

            $rules.Add([PSCustomObject]@{
                Table      = $curTable
                Chain      = $curChain
                Num        = [string]$ruleNum
                Packets    = (Format-IntComma $pktsNum)
                PacketsNum = $pktsNum
                Bytes      = (Format-ByteCount $bytesNum)
                Target     = $target
                Proto      = $proto
                InIf       = $inIf
                OutIf      = $outIf
                Source     = $srcIp
                Dest       = $dstIp
                Details    = $cleanDetails
            })
        }

        $depth += ($openBr - $closeBr)
        if ($depth -lt 2 -and $inChain) {
            $inChain  = $false
            $curChain = ''
        }
        if ($depth -lt 1) {
            $curTable = ''
            $depth    = 0
        }
    }
    return ,$rules
}

function Parse-PfSection {
    param(
        [string[]]$Lines,
        [string]$TableName
    )
    $rules = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Lines -or $Lines.Count -eq 0) {
        return ,$rules
    }

    $pending = New-Object System.Collections.Generic.List[object]
    $cur = $null

    foreach ($rawLine in $Lines) {
        if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }
        $line = $rawLine.Trim()

        if ($line -match '^@(\d+)(?:\(\d+\))?\s+(.+)$') {
            $cur = [PSCustomObject]@{
                Num      = $matches[1]
                RuleText = $matches[2].Trim()
                Packets  = [int64]0
                Bytes    = [int64]0
            }
            $pending.Add($cur)
            continue
        }

        if ($null -ne $cur -and $line -match 'Packets:\s+(\d+)\s+Bytes:\s+(\d+)') {
            $cur.Packets = [int64]$matches[1]
            $cur.Bytes   = [int64]$matches[2]
        }
    }

    foreach ($item in $pending) {
        $txt = $item.RuleText
        $target = 'RULE'
        if ($txt -match '^(block\s+(?:drop|return)|block|pass|match|no\s+rdr|no\s+nat|rdr|nat|binat|scrub|anchor)\b') {
            $target = $matches[1].ToUpperInvariant()
        }

        $inIf  = '*'
        $outIf = '*'
        if ($txt -match '\b(in|out)\b.*?\bon\s+(\{[^}]+\}|\S+)') {
            if ($matches[1] -eq 'in') { $inIf = $matches[2] } else { $outIf = $matches[2] }
        } elseif ($txt -match '\bon\s+(\{[^}]+\}|\S+)') {
            $inIf = $matches[1]
        }

        $proto = 'all'
        if ($txt -match '\bproto\s+(\{[^}]+\}|\S+)') {
            $proto = $matches[1]
        }

        $srcIp = '*'
        $dstIp = '*'
        if ($txt -match '\bfrom\s+(!?\s*\{[^}]+\}|\S+)\s+to\s+(!?\s*\{[^}]+\}|\S+)') {
            $srcIp = $matches[1].Trim()
            $dstIp = $matches[2].Trim()
        }

        $chain = 'pf rules'
        if ($txt -match 'label\s+"([^"]+)"') {
            $chain = $matches[1]
        } elseif ($TableName -eq 'PF NAT') {
            $chain = 'nat / rdr'
        }

        $rules.Add([PSCustomObject]@{
            Table      = $TableName
            Chain      = $chain
            Num        = $item.Num
            Packets    = (Format-IntComma $item.Packets)
            PacketsNum = $item.Packets
            Bytes      = (Format-ByteCount $item.Bytes)
            Target     = $target
            Proto      = $proto
            InIf       = $inIf
            OutIf      = $outIf
            Source     = $srcIp
            Dest       = $dstIp
            Details    = $txt
        })
    }

    return ,$rules
}

function Parse-DnsmasqStatBlock {
    param(
        [string[]]$Lines,
        [int]$StartIndex,
        [int]$EndIndex
    )
    $cacheSize  = [int64]0
    $evictions  = [int64]0
    $insertions = [int64]0
    $forwarded  = [int64]0
    $cachedHits = [int64]0
    $poolMem    = '0 / 0'
    $upstreams  = New-Object System.Collections.Generic.List[object]

    for ($i = $StartIndex; $i -le $EndIndex; $i++) {
        $line = $Lines[$i]
        if ($line -match 'cache size\s+(\d+),\s+(\d+)/(\d+)') {
            $cacheSize  = [int64]$matches[1]
            $evictions  = [int64]$matches[2]
            $insertions = [int64]$matches[3]
        }
        elseif ($line -match 'queries forwarded\s+(\d+),\s+queries answered locally\s+(\d+)') {
            $forwarded  = [int64]$matches[1]
            $cachedHits = [int64]$matches[2]
        }
        elseif ($line -match 'pool memory in use\s+(\d+),\s+max\s+(\d+)') {
            $poolMem = ('{0} / {1} bytes' -f $matches[1], $matches[2])
        }
        elseif ($line -match 'server\s+(\S+?):\s+queries sent\s+(\d+),\s+retried\s+(\d+),\s+failed\s+(\d+)') {
            $upstreams.Add([PSCustomObject]@{
                Server  = $matches[1]
                Sent    = [int64]$matches[2]
                Retried = [int64]$matches[3]
                Failed  = [int64]$matches[4]
                Share   = '0.0%'
                Role    = (Get-UpstreamRole -ServerAddr $matches[1])
            })
        }
        elseif ($line -match 'server\s+(\S+?):\s+queries sent\s+(\d+),\s+retried or failed\s+(\d+)') {
            $upstreams.Add([PSCustomObject]@{
                Server  = $matches[1]
                Sent    = [int64]$matches[2]
                Retried = [int64]$matches[3]
                Failed  = [int64]0
                Share   = '0.0%'
                Role    = (Get-UpstreamRole -ServerAddr $matches[1])
            })
        }
    }

    return [PSCustomObject]@{
        CacheSize  = $cacheSize
        Evictions  = $evictions
        Insertions = $insertions
        Forwarded  = $forwarded
        CachedHits = $cachedHits
        TotalHits  = ($cachedHits + $forwarded)
        PoolMem    = $poolMem
        Upstreams  = $upstreams
    }
}

function Parse-RouterTelemetry {
    param([string]$RawOutput)

    $sectionNames = @(
        'PLATFORM', 'SYSINFO', 'DNS_PROCS', 'LISTENERS',
        'DNSMASQ_STATS', 'DNSMASQ_CONF',
        'UNBOUND_STATS', 'UNBOUND_FORWARDS', 'UNBOUND_CONF',
        'AGH_CONF', 'AGH_STATS',
        'NET_ADDR', 'IFCONFIG', 'WG_SHOW',
        'FW_NFT', 'FW_IPT_NAT', 'FW_IPT_FILTER', 'FW_IP6T_NAT', 'FW_IP6T_FILTER',
        'FW_PF_FILTER', 'FW_PF_NAT', 'PF_STATES', 'CONNTRACK_DNS'
    )
    $sections = @{}
    foreach ($sn in $sectionNames) {
        $sections[$sn] = New-Object System.Collections.Generic.List[string]
    }

    $activeSection = $null
    $safeRaw = if ($null -eq $RawOutput) { '' } else { $RawOutput }
    $allLines = $safeRaw -split "`r?`n"

    foreach ($ln in $allLines) {
        if ($ln -match '^===([A-Z0-9_]+)===$') {
            $secName = $matches[1]
            if ($sections.ContainsKey($secName)) {
                $activeSection = $secName
            } else {
                $activeSection = $null
            }
            continue
        }
        if ($null -ne $activeSection) {
            $sections[$activeSection].Add($ln)
        }
    }

    # --- 1. Platform & System Info ---
    $plat   = Parse-KvLines -Lines ($sections['PLATFORM'].ToArray())
    $sys    = Parse-KvLines -Lines ($sections['SYSINFO'].ToArray())
    $dprocs = Parse-KvLines -Lines ($sections['DNS_PROCS'].ToArray())

    $hostname = if (-not [string]::IsNullOrWhiteSpace($plat['HOSTNAME'])) { $plat['HOSTNAME'] } else { 'Router' }
    $osKernel = if (-not [string]::IsNullOrWhiteSpace($plat['OS_KERNEL'])) { $plat['OS_KERNEL'] } else { 'Linux' }

    $platformLabel = $osKernel
    if (-not [string]::IsNullOrWhiteSpace($plat['GL_VERSION']) -or ($plat['DISTRIB_DESCRIPTION'] -like '*GL*')) {
        $ver = if (-not [string]::IsNullOrWhiteSpace($plat['GL_VERSION'])) { $plat['GL_VERSION'] } else { $plat['DISTRIB_RELEASE'] }
        $platformLabel = ('GL.iNet (' + $ver + ')')
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['DISTRIB_ID'])) {
        $platformLabel = ($plat['DISTRIB_ID'] + ' ' + $plat['DISTRIB_RELEASE']).Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['OPNSENSE_VER'])) {
        $platformLabel = $plat['OPNSENSE_VER']
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['PFSENSE_VER'])) {
        $platformLabel = ('pfSense ' + $plat['PFSENSE_VER'])
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['NVRAM_EXT']) -and $plat['NVRAM_EXT'] -match 'merlin|gnuton') {
        $platformLabel = ('Asuswrt-Merlin ' + $plat['NVRAM_BUILD'] + ' (' + $plat['NVRAM_PROD'] + ')')
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['NVRAM_DDWRT'])) {
        $platformLabel = ('DD-WRT (' + $plat['NVRAM_DDWRT'] + ')')
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['NVRAM_PROD'])) {
        $platformLabel = ('ASUS / Tomato (' + $plat['NVRAM_PROD'] + ')')
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['UNIFI_OS'])) {
        $m = if (-not [string]::IsNullOrWhiteSpace($plat['UBNT_MODEL'])) { ' ' + $plat['UBNT_MODEL'] } else { '' }
        $platformLabel = ('UniFi OS' + $m)
    } elseif (-not [string]::IsNullOrWhiteSpace($plat['PRETTY_NAME'])) {
        $platformLabel = $plat['PRETTY_NAME']
    }

    $uptimeStr = 'N/A'
    if (-not [string]::IsNullOrWhiteSpace($sys['PROC_UPTIME']) -and $sys['PROC_UPTIME'] -match '^([0-9]+(?:\.[0-9]+)?)') {
        $uptimeStr = Format-DurationSeconds -Seconds ([double]$matches[1])
    } elseif (-not [string]::IsNullOrWhiteSpace($sys['BSD_BOOT']) -and $sys['BSD_BOOT'] -match 'sec\s*=\s*(\d+)' -and $plat['EPOCH_NOW'] -match '^(\d+)$') {
        $bootSec = [double]$matches[1]
        $nowSec  = [double]$plat['EPOCH_NOW']
        if ($nowSec -gt $bootSec) {
            $uptimeStr = Format-DurationSeconds -Seconds ($nowSec - $bootSec)
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($sys['UPTIME_CMD']) -and $sys['UPTIME_CMD'] -match '\bup\s+(.+?),\s+(?:\d+\s+user|load average)') {
        $uptimeStr = $matches[1].Trim()
    }

    $loadAvg = 'N/A'
    if (-not [string]::IsNullOrWhiteSpace($sys['PROC_LOAD']) -and $sys['PROC_LOAD'] -match '^(\S+\s+\S+\s+\S+)') {
        $loadAvg = $matches[1]
    } elseif (-not [string]::IsNullOrWhiteSpace($sys['BSD_LOAD']) -and $sys['BSD_LOAD'] -match '([0-9\.]+)\s+([0-9\.]+)\s+([0-9\.]+)') {
        $loadAvg = ($matches[1] + ' ' + $matches[2] + ' ' + $matches[3])
    } elseif (-not [string]::IsNullOrWhiteSpace($sys['UPTIME_CMD']) -and $sys['UPTIME_CMD'] -match 'load averages?:\s*(.+)$') {
        $loadAvg = $matches[1].Trim()
    }

    # --- 2. Listeners & DNS Engine Detection ---
    $listeners   = New-Object System.Collections.Generic.List[string]
    $port53Owner = ''
    foreach ($l in $sections['LISTENERS']) {
        if (-not [string]::IsNullOrWhiteSpace($l)) {
            $lt = $l.Trim()
            $listeners.Add($lt)
            if ($lt -match ':53\b') {
                if ($lt -match '(?i)AdGuardHome') { $port53Owner = 'AdGuardHome' }
                elseif ($lt -match '(?i)\bunbound\b' -and $port53Owner -eq '') { $port53Owner = 'Unbound' }
                elseif ($lt -match '(?i)\bdnsmasq\b' -and $port53Owner -eq '') { $port53Owner = 'dnsmasq' }
            }
        }
    }

    $hasDmPid  = -not [string]::IsNullOrWhiteSpace($dprocs['DM_PIDS'])
    $hasUbPid  = -not [string]::IsNullOrWhiteSpace($dprocs['UB_PIDS'])
    $hasAghPid = -not [string]::IsNullOrWhiteSpace($dprocs['AGH_PIDS'])

    $ubStatsRaw = ($sections['UNBOUND_STATS'].ToArray() -join "`n")
    $hasUbStats = ($ubStatsRaw -match 'total\.num\.queries=')

    # Parse dnsmasq block (latest SIGUSR1 dump; prefer active DNS instance if a DHCP-only instance dumped right after)
    $dmLines = $sections['DNSMASQ_STATS'].ToArray()
    $dmStartIndices = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $dmLines.Count; $i++) {
        if ($dmLines[$i] -match 'cache size\s+\d+') {
            $dmStartIndices.Add($i)
        }
    }

    $dmCacheSize  = [int64]0
    $dmEvictions  = [int64]0
    $dmInsertions = [int64]0
    $dmForwarded  = [int64]0
    $dmCachedHits = [int64]0
    $dmTotalHits  = [int64]0
    $dmPoolMem    = '0 / 0'
    $dmUpstreams  = New-Object System.Collections.Generic.List[object]

    if ($dmStartIndices.Count -gt 0) {
        $lastIdxPos = $dmStartIndices.Count - 1
        $chosen = Parse-DnsmasqStatBlock -Lines $dmLines -StartIndex $dmStartIndices[$lastIdxPos] -EndIndex ($dmLines.Count - 1)
        if ($chosen.TotalHits -eq 0 -and $chosen.Upstreams.Count -eq 0 -and $dmStartIndices.Count -gt 1) {
            $lastStartLine = $dmStartIndices[$lastIdxPos]
            for ($k = $lastIdxPos - 1; $k -ge 0; $k--) {
                $candStart = $dmStartIndices[$k]
                if (($lastStartLine - $candStart) -gt 45) { break }
                $candEnd = $dmStartIndices[$k + 1] - 1
                $cand = Parse-DnsmasqStatBlock -Lines $dmLines -StartIndex $candStart -EndIndex $candEnd
                if ($cand.TotalHits -gt 0 -or $cand.Upstreams.Count -gt 0) {
                    $chosen = $cand
                    break
                }
            }
        }
        $dmCacheSize  = $chosen.CacheSize
        $dmEvictions  = $chosen.Evictions
        $dmInsertions = $chosen.Insertions
        $dmForwarded  = $chosen.Forwarded
        $dmCachedHits = $chosen.CachedHits
        $dmTotalHits  = $chosen.TotalHits
        $dmPoolMem    = $chosen.PoolMem
        $dmUpstreams  = $chosen.Upstreams
    }

    $dnsEngine     = 'dnsmasq'
    $engineNotice  = ''
    $dnsPidDisplay = if ($hasDmPid) { $dprocs['DM_PIDS'] } else { 'N/A' }
    $cacheSize     = $dmCacheSize
    $evictions     = $dmEvictions
    $insertions    = $dmInsertions
    $cachedHits    = $dmCachedHits
    $forwarded     = $dmForwarded
    $totalHits     = $dmTotalHits
    $poolMem       = $dmPoolMem
    $upstreams     = $dmUpstreams
    $confLines     = New-Object System.Collections.Generic.List[string]
    foreach ($c in $sections['DNSMASQ_CONF']) {
        if (-not [string]::IsNullOrWhiteSpace($c)) { $confLines.Add($c.Trim()) }
    }

    if ($port53Owner -eq 'AdGuardHome' -or ($hasAghPid -and -not $hasDmPid -and -not $hasUbPid)) {
        $dnsEngine     = 'AdGuard Home'
        $dnsPidDisplay = if ($hasAghPid) { $dprocs['AGH_PIDS'] } else { 'N/A' }
        $upstreams     = New-Object System.Collections.Generic.List[object]
        $confLines.Clear()
        foreach ($ac in $sections['AGH_CONF']) {
            if (-not [string]::IsNullOrWhiteSpace($ac)) {
                $t = $ac.Trim()
                $confLines.Add($t)
                if ($t -match '^-\s+(.+)$') {
                    $srv = $matches[1].Trim().Trim("'`"")
                    $upstreams.Add([PSCustomObject]@{
                        Server  = $srv
                        Sent    = [int64]0
                        Retried = [int64]0
                        Failed  = [int64]0
                        Share   = '-'
                        Role    = 'AdGuard Upstream'
                    })
                }
            }
        }

        $aghJsonRaw = ($sections['AGH_STATS'].ToArray() -join '').Trim()
        $aghParsed  = $null
        if ($aghJsonRaw.StartsWith('{')) {
            try { $aghParsed = $aghJsonRaw | ConvertFrom-Json } catch {}
        }

        if ($null -ne $aghParsed -and $null -ne $aghParsed.num_dns_queries) {
            $qTotal   = Convert-ToInt64 $aghParsed.num_dns_queries
            $qBlocked = (Convert-ToInt64 $aghParsed.num_blocked_filtering) +
                        (Convert-ToInt64 $aghParsed.num_replaced_safebrowsing) +
                        (Convert-ToInt64 $aghParsed.num_replaced_parental) +
                        (Convert-ToInt64 $aghParsed.num_replaced_safesearch)
            $hasCacheHitProp = ($null -ne $aghParsed.PSObject.Properties['num_cache_hits'])
            if ($hasCacheHitProp) {
                $cachedHits = Convert-ToInt64 $aghParsed.num_cache_hits
                $totalHits  = $qTotal
                $forwarded  = [Math]::Max([int64]0, ($totalHits - $cachedHits))
            } else {
                $cachedHits   = $qBlocked
                $totalHits    = $qTotal
                $forwarded    = [Math]::Max([int64]0, ($totalHits - $cachedHits))
                $engineNotice = 'AGH_BLOCK_MODE'
            }
            $insertions = $qBlocked
            $evictions  = 0
            if ($null -ne $aghParsed.avg_processing_time) {
                $poolMem = ('{0:N2} ms avg' -f ([double]$aghParsed.avg_processing_time * 1000.0))
            } else {
                $poolMem = 'AGH /control/stats'
            }
        } else {
            $cachedHits   = 0
            $forwarded    = 0
            $totalHits    = 0
            $insertions   = 0
            $evictions    = 0
            $poolMem      = 'Auth Required (Web UI)'
            $engineNotice = 'AGH_AUTH_LOCKED'
        }
    }
    elseif (($port53Owner -eq 'Unbound') -or ($hasUbPid -and ($hasUbStats -or ($dmTotalHits -eq 0 -and -not $hasDmPid)))) {
        $dnsEngine     = 'Unbound'
        $dnsPidDisplay = if ($hasUbPid) { $dprocs['UB_PIDS'] } else { 'N/A' }
        $ubMap         = Parse-KvLines -Lines ($sections['UNBOUND_STATS'].ToArray())
        $upstreams     = New-Object System.Collections.Generic.List[object]
        $confLines.Clear()
        foreach ($uc in $sections['UNBOUND_CONF']) {
            if (-not [string]::IsNullOrWhiteSpace($uc)) { $confLines.Add($uc.Trim()) }
        }

        if ($hasUbStats) {
            $ubHits   = if ($ubMap.ContainsKey('total.num.cachehits')) { Convert-ToInt64 $ubMap['total.num.cachehits'] } else { [int64]0 }
            $ubMiss   = if ($ubMap.ContainsKey('total.num.cachemiss')) { Convert-ToInt64 $ubMap['total.num.cachemiss'] } else { [int64]0 }
            $ubMsg    = if ($ubMap.ContainsKey('msg.cache.count'))     { Convert-ToInt64 $ubMap['msg.cache.count'] }     else { [int64]0 }
            $ubRr     = if ($ubMap.ContainsKey('rrset.cache.count'))   { Convert-ToInt64 $ubMap['rrset.cache.count'] }   else { [int64]0 }
            $ubExp    = if ($ubMap.ContainsKey('total.num.expired'))   { Convert-ToInt64 $ubMap['total.num.expired'] }   else { [int64]0 }
            $ubMemMsg = if ($ubMap.ContainsKey('mem.cache.message'))   { Convert-ToInt64 $ubMap['mem.cache.message'] }   else { [int64]0 }
            $ubMemRr  = if ($ubMap.ContainsKey('mem.cache.rrset'))     { Convert-ToInt64 $ubMap['mem.cache.rrset'] }     else { [int64]0 }

            $cachedHits = $ubHits
            $forwarded  = $ubMiss
            $totalHits  = $ubHits + $ubMiss
            $cacheSize  = $ubMsg + $ubRr
            $insertions = $ubMsg
            $evictions  = $ubExp
            $poolMem    = ('{0} + {1} (Msg+RRset)' -f (Format-ByteCount $ubMemMsg), (Format-ByteCount $ubMemRr))

            $fwdLines = @($sections['UNBOUND_FORWARDS'].ToArray())
            foreach ($fl in $fwdLines) {
                if ([string]::IsNullOrWhiteSpace($fl)) { continue }
                if ($fl -match '^\S+\s+IN\s+forward:\s*(.+)$') {
                    $targets = $matches[1].Trim() -split '\s+'
                    foreach ($t in $targets) {
                        if (-not [string]::IsNullOrWhiteSpace($t)) {
                            $upstreams.Add([PSCustomObject]@{
                                Server  = $t
                                Sent    = $ubMiss
                                Retried = [int64]0
                                Failed  = [int64]0
                                Share   = '-'
                                Role    = (Get-UpstreamRole -ServerAddr $t)
                            })
                        }
                    }
                }
            }
            if ($upstreams.Count -eq 0) {
                $upstreams.Add([PSCustomObject]@{
                    Server  = 'Recursive Root Hints'
                    Sent    = $ubMiss
                    Retried = [int64]0
                    Failed  = [int64]0
                    Share   = '100.0%'
                    Role    = 'Unbound Iterative Resolver'
                })
            }
        } else {
            $cachedHits   = 0
            $forwarded    = 0
            $totalHits    = 0
            $poolMem      = 'unbound-control unavailable'
            $engineNotice = 'UNBOUND_NO_CTRL'
        }
    }

    $hitRatio = if ($totalHits -gt 0) { [Math]::Round(($cachedHits / [double]$totalHits) * 100.0, 2) } else { 0.0 }
    $fwdRatio = if ($totalHits -gt 0) { [Math]::Round(($forwarded / [double]$totalHits) * 100.0, 2) } else { 0.0 }

    if ($dnsEngine -eq 'dnsmasq') {
        $totalUpstreamSent = [int64]0
        foreach ($u in $upstreams) { if ($null -ne $u) { $totalUpstreamSent += $u.Sent } }
        foreach ($u in $upstreams) {
            if ($null -ne $u -and $totalUpstreamSent -gt 0) {
                $pct = [Math]::Round(($u.Sent / [double]$totalUpstreamSent) * 100.0, 1)
                $u.Share = ('{0:N1}%' -f $pct)
            }
        }
    }

    # --- 3. Network Interfaces & WireGuard Peers ---
    $wgInterfaces = New-Object System.Collections.Generic.List[object]
    $wgPrefixes   = New-Object System.Collections.Generic.List[string]

    foreach ($line in $sections['NET_ADDR']) {
        if ($line -match '^\d+:\s+(\S+)\s+inet\s+([0-9\.]+)/(\d+)') {
            $ifName = $matches[1]
            $ipAddr = $matches[2]
            $cidr   = $matches[3]
            if ($ifName -match '(?i)^(wg|tun)') {
                $wgInterfaces.Add([PSCustomObject]@{
                    Interface = $ifName
                    IP        = $ipAddr
                    CIDR      = ($ipAddr + '/' + $cidr)
                })
                $octets = $ipAddr -split '\.'
                if ($octets.Count -eq 4) {
                    $pfx = ($octets[0] + '.' + $octets[1] + '.' + $octets[2] + '.')
                    if (-not $wgPrefixes.Contains($pfx)) { $wgPrefixes.Add($pfx) }
                }
            }
        }
    }

    if ($wgInterfaces.Count -eq 0 -and $sections['IFCONFIG'].Count -gt 0) {
        $curIf = ''
        foreach ($line in $sections['IFCONFIG']) {
            if ($line -match '^([a-zA-Z0-9_\.\-:]+):\s+flags=' -or $line -match '^([a-zA-Z0-9_\.\-:]+)\s+Link encap:') {
                $curIf = $matches[1]
                continue
            }
            if ($curIf -match '(?i)^(wg|tun)' -and $line -match '^\s+inet\s+(?:addr:)?([0-9\.]+).*?(?:netmask\s+|Mask:)(\S+)') {
                $ipAddr = $matches[1]
                $cidr   = Convert-MaskToCidr -Mask $matches[2]
                $wgInterfaces.Add([PSCustomObject]@{
                    Interface = $curIf
                    IP        = $ipAddr
                    CIDR      = ($ipAddr + '/' + $cidr)
                })
                $octets = $ipAddr -split '\.'
                if ($octets.Count -eq 4) {
                    $pfx = ($octets[0] + '.' + $octets[1] + '.' + $octets[2] + '.')
                    if (-not $wgPrefixes.Contains($pfx)) { $wgPrefixes.Add($pfx) }
                }
            }
        }
    }

    $wgPeers = New-Object System.Collections.Generic.List[object]
    $curIf   = ''
    $curPeer = $null
    foreach ($line in $sections['WG_SHOW']) {
        if ($line -match '^interface:\s*(\S+)') {
            $curIf = $matches[1]
            continue
        }
        if ($line -match '^peer:\s*(\S+)') {
            if ($null -ne $curPeer) { $wgPeers.Add($curPeer) }
            $fullKey  = $matches[1]
            $shortKey = if ($fullKey.Length -gt 14) { $fullKey.Substring(0, 14) + '...' } else { $fullKey }
            $curPeer = [PSCustomObject]@{
                Interface  = $curIf
                PeerKey    = $shortKey
                Endpoint   = '(none)'
                AllowedIPs = '-'
                Handshake  = 'Never'
                Transfer   = '-'
                Status     = 'IDLE'
            }
            continue
        }
        if ($null -ne $curPeer) {
            if ($line -match '^\s*endpoint:\s*(.+)$') {
                $curPeer.Endpoint = $matches[1].Trim()
            }
            elseif ($line -match '^\s*allowed ips:\s*(.+)$') {
                $allowedStr = $matches[1].Trim()
                $curPeer.AllowedIPs = $allowedStr
                foreach ($aTok in ($allowedStr -split ',\s*')) {
                    if ($aTok -match '^(\d+\.\d+\.\d+)\.\d+/(\d+)$' -and $matches[2] -ne '0') {
                        $pfx = $matches[1] + '.'
                        if (-not $wgPrefixes.Contains($pfx)) { $wgPrefixes.Add($pfx) }
                    }
                }
            }
            elseif ($line -match '^\s*latest handshake:\s*(.+)$') {
                $hs = $matches[1].Trim()
                $curPeer.Handshake = $hs
                if ($hs -match 'second' -and $hs -notmatch 'hour|day') {
                    $curPeer.Status = 'ACTIVE'
                } elseif ($hs -match '^([1-4])\s+minute' -and $hs -notmatch 'hour|day') {
                    $curPeer.Status = 'ACTIVE'
                } else {
                    $curPeer.Status = 'IDLE'
                }
            }
            elseif ($line -match '^\s*transfer:\s*(.+)$') {
                $curPeer.Transfer = $matches[1].Trim()
            }
        }
    }
    if ($null -ne $curPeer) { $wgPeers.Add($curPeer) }

    # --- 4. Firewall & NAT DNS Rules (nftables / iptables / pf) ---
    $fwEngines = New-Object System.Collections.Generic.List[string]
    $allRules  = New-Object System.Collections.Generic.List[object]

    if ($sections['FW_PF_FILTER'].Count -gt 0 -or $sections['FW_PF_NAT'].Count -gt 0) {
        $fwEngines.Add('pf (BSD)')
        $pfNat    = Parse-PfSection -Lines ($sections['FW_PF_NAT'].ToArray())    -TableName 'PF NAT'
        $pfFilter = Parse-PfSection -Lines ($sections['FW_PF_FILTER'].ToArray()) -TableName 'PF Filter'
        foreach ($r in $pfNat)    { if ($null -ne $r) { $allRules.Add($r) } }
        foreach ($r in $pfFilter) { if ($null -ne $r) { $allRules.Add($r) } }
    }
    if ($sections['FW_NFT'].Count -gt 0) {
        $fwEngines.Add('nftables')
        $nftRules = Parse-NftablesSection -Lines ($sections['FW_NFT'].ToArray())
        foreach ($r in $nftRules) { if ($null -ne $r) { $allRules.Add($r) } }
    }
    if ($sections['FW_IPT_NAT'].Count -gt 0 -or $sections['FW_IPT_FILTER'].Count -gt 0 -or $sections['FW_IP6T_NAT'].Count -gt 0 -or $sections['FW_IP6T_FILTER'].Count -gt 0) {
        $fwEngines.Add('iptables')
        $natRules    = Parse-IptablesSection -Lines ($sections['FW_IPT_NAT'].ToArray())     -TableName 'IPv4 NAT'    -DefaultHasOpt $true
        $filterRules = Parse-IptablesSection -Lines ($sections['FW_IPT_FILTER'].ToArray())  -TableName 'IPv4 Filter' -DefaultHasOpt $true
        $v6NatRules  = Parse-IptablesSection -Lines ($sections['FW_IP6T_NAT'].ToArray())    -TableName 'IPv6 NAT'    -DefaultHasOpt $false
        $v6Rules     = Parse-IptablesSection -Lines ($sections['FW_IP6T_FILTER'].ToArray()) -TableName 'IPv6 Filter' -DefaultHasOpt $false
        foreach ($r in $natRules)    { if ($null -ne $r) { $allRules.Add($r) } }
        foreach ($r in $filterRules) { if ($null -ne $r) { $allRules.Add($r) } }
        foreach ($r in $v6NatRules)  { if ($null -ne $r) { $allRules.Add($r) } }
        foreach ($r in $v6Rules)     { if ($null -ne $r) { $allRules.Add($r) } }
    }
    $fwEngine = if ($fwEngines.Count -gt 0) { ($fwEngines -join ' + ') } else { 'None' }

    $dnsRules     = New-Object System.Collections.Generic.List[object]
    $wgDnsRules   = New-Object System.Collections.Generic.List[object]
    $wgDnsPkts    = [int64]0
    $blockedPkts  = [int64]0
    $redirectPkts = [int64]0

    $dnsPattern = '(?i)(dpt:(?:53|853|443)\b|dports\s+[0-9,]*?(?:53|853|443)\b|\bdport\s+(?:\{[^}]*\b)?(?:domain|53|853|443|https)\b|\bport\s*=\s*(?:domain|53|853|443|https)\b|\bport\s+(?:domain|53|853|443|https)\b|\bport\s*(?:=\s*)?\{[^}]*\b(?:domain|53|853|443|https)\b|(?:redirect|dnat(?:\s+ip6?)?)\s+to\s+[^;\s]*:53\b|(?:^|[\s:.,;_/\-@"''!=])(?:dns(?:masq|crypt|filter|proxy|[46])?|doh[46]?|dot|adguard\w*|unbound|5453|5353|3053)(?:$|[\s:.,;_/\-"'']))'

    foreach ($r in $allRules) {
        if ($null -eq $r) { continue }
        $blob = ($r.Table + ' ' + $r.Chain + ' ' + $r.Target + ' ' + $r.InIf + ' ' + $r.OutIf + ' ' + $r.Source + ' ' + $r.Dest + ' ' + $r.Details)

        $isDns = ($blob -match $dnsPattern)
        $isWg  = ($blob -match '(?i)\b(?:tun_?wg\w*|wg[a-z0-9_]*|wireguard)\b')

        if ($isDns) {
            $dnsRules.Add($r)
        }
        if ($isWg -and ($isDns -or $r.Target -match '^(REDIRECT|DNAT|ACCEPT|REJECT|DROP|PASS|RDR|BLOCK|JUMP:|GOTO:)')) {
            $wgDnsRules.Add($r)
            if ($isDns) {
                $wgDnsPkts += $r.PacketsNum
            }
        }
    }

    $directBlockedChains  = @{}
    $directRedirectChains = @{}
    foreach ($r in $dnsRules) {
        if ($null -eq $r) { continue }
        $isJump = ($r.Target -match '^(?:JUMP|GOTO):')
        $isBlk  = ($r.Target -match '(?:^|[:_\-\s])(DROP|REJECT|BLOCK|TARPIT)(?:$|[:_\-\s])' -or $r.Target -match '^(LOGDROP|DROPLOG|LOGREJECT)$')
        $isRdr  = ($r.Target -match '(?:^|[:_\-\s])(REDIRECT|DNAT|RDR|TPROXY)(?:$|[:_\-\s])')
        if (-not $isJump -and $isBlk) {
            $directBlockedChains[($r.Table + '|' + $r.Chain)] = $true
        }
        if (-not $isJump -and $isRdr) {
            $directRedirectChains[($r.Table + '|' + $r.Chain)] = $true
        }
    }

    $port53Pattern = '(?i)(dpt:53\b|dports\s+[0-9,]*\b53\b|\bdport\s+(?:\{[^}]*\b)?(?:domain|53)\b|\bport\s*(?:=\s*)?(?:\{[^}]*\b)?(?:domain|53)\b|(?:redirect|dnat(?:\s+ip6?)?)\s+to\s+\S*:(?:domain|53)\b|\bredir\s+ports\s+53\b|\bto:\S*:53\b)'
    foreach ($r in $dnsRules) {
        if ($null -eq $r) { continue }
        $isBlk = ($r.Target -match '(?:^|[:_\-\s])(DROP|REJECT|BLOCK|TARPIT)(?:$|[:_\-\s])' -or $r.Target -match '^(LOGDROP|DROPLOG|LOGREJECT)$')
        if ($isBlk) {
            if ($r.Target -match '^(?:JUMP|GOTO):(.+)$') {
                $targetChainKey = ($r.Table + '|' + $matches[1])
                if ($directBlockedChains.ContainsKey($targetChainKey)) {
                    continue
                }
            }
            $blockedPkts += $r.PacketsNum
        }

        $isRdr = ($r.Target -match '(?:^|[:_\-\s])(REDIRECT|DNAT|RDR|TPROXY)(?:$|[:_\-\s])')
        if ($isRdr) {
            if ($r.Target -match '^(?:JUMP|GOTO):(.+)$') {
                $targetChainKey = ($r.Table + '|' + $matches[1])
                if ($directRedirectChains.ContainsKey($targetChainKey)) {
                    continue
                }
            }
            $rBlob = ($r.Target + ' ' + $r.Details)
            if ($rBlob -match $port53Pattern) {
                $redirectPkts += $r.PacketsNum
            }
        }
    }

    # --- 5. Active DNS Flows (Linux Conntrack OR BSD PF States) ---
    $conntrackFlows = New-Object System.Collections.Generic.List[object]
    $wgFlowCount = 0

    foreach ($line in $sections['CONNTRACK_DNS']) {
        if ($line -match '\b(udp|tcp)\b.*?src=(\S+)\s+dst=(\S+)\s+sport=(\d+)\s+dport=(53)\b.*?src=(\S+)\s+dst=(\S+)') {
            $proto  = $matches[1].ToUpperInvariant()
            $srcIp  = $matches[2]
            $dstIp  = $matches[3]
            $dport  = $matches[5]
            $repSrc = $matches[6]
            $zone   = 'LAN / Local'
            foreach ($pfx in $wgPrefixes) {
                if ($srcIp.StartsWith($pfx)) {
                    $zone = 'WIREGUARD'
                    $wgFlowCount++
                    break
                }
            }
            $handling = if ($dstIp -ne $repSrc) { 'Intercepted -> ' + $repSrc } else { 'Direct -> ' + $dstIp }
            $conntrackFlows.Add([PSCustomObject]@{
                Zone     = $zone
                Proto    = $proto
                ClientIP = $srcIp
                TargetIP = ($dstIp + ':' + $dport)
                Handled  = $handling
            })
        }
    }

    if ($conntrackFlows.Count -eq 0 -and $sections['PF_STATES'].Count -gt 0) {
        foreach ($line in $sections['PF_STATES']) {
            if ($line -match '\b(udp|tcp)\s+([0-9a-fA-F\.:]+):(\d+)(?:\s+\(([0-9a-fA-F\.:]+):(\d+)\))?\s+(->|<-)\s+([0-9a-fA-F\.:]+):(\d+)') {
                $proto   = $matches[1].ToUpperInvariant()
                $leftIp  = $matches[2]
                $leftPt  = $matches[3]
                $natIp   = $matches[4]
                $dir     = $matches[6]
                $rightIp = $matches[7]
                $rightPt = $matches[8]

                if ($dir -eq '<-') {
                    $srcIp = $rightIp
                    $dstIp = $leftIp
                    $dport = $leftPt
                } else {
                    $srcIp = if (-not [string]::IsNullOrWhiteSpace($natIp)) { $natIp } else { $leftIp }
                    $dstIp = $rightIp
                    $dport = $rightPt
                }
                if ($dport -ne '53') { continue }

                $zone = 'LAN / Local'
                foreach ($pfx in $wgPrefixes) {
                    if ($srcIp.StartsWith($pfx)) {
                        $zone = 'WIREGUARD'
                        $wgFlowCount++
                        break
                    }
                }
                $handling = if (-not [string]::IsNullOrWhiteSpace($natIp)) { 'NAT/RDR -> ' + $dstIp } else { 'Direct -> ' + $dstIp }
                $conntrackFlows.Add([PSCustomObject]@{
                    Zone     = $zone
                    Proto    = $proto
                    ClientIP = $srcIp
                    TargetIP = ($dstIp + ':' + $dport)
                    Handled  = $handling
                })
            }
        }
    }

    # --- 6. Port 53 WG Binding Check ---
    $wgListens = $false
    foreach ($l in $listeners) {
        if ($l -match '0\.0\.0\.0:53\b|:::53\b|\*:53\b') { $wgListens = $true }
        foreach ($wi in $wgInterfaces) {
            if ($l -like ('*' + $wi.IP + ':53*')) { $wgListens = $true }
        }
    }

    return [PSCustomObject]@{
        Hostname          = $hostname
        PlatformLabel     = $platformLabel
        DnsEngine         = $dnsEngine
        EngineNotice      = $engineNotice
        FwEngine          = $fwEngine
        Uptime            = $uptimeStr
        LoadAvg           = $loadAvg
        DnsPid            = $dnsPidDisplay
        CacheSize         = $cacheSize
        Evictions         = $evictions
        Insertions        = $insertions
        CachedHits        = $cachedHits
        Forwarded         = $forwarded
        TotalHits         = $totalHits
        HitRatio          = $hitRatio
        ForwardRatio      = $fwdRatio
        PoolMemory        = $poolMem
        Upstreams         = $upstreams.ToArray()
        WgInterfaces      = $wgInterfaces.ToArray()
        WgPeers           = $wgPeers.ToArray()
        WgDnsRules        = $wgDnsRules.ToArray()
        WgDnsPackets      = $wgDnsPkts
        WgDnsBound        = $wgListens
        WgActiveFlows     = $wgFlowCount
        BlockedDnsPackets = $blockedPkts
        RedirectedDnsPackets = $redirectPkts
        AllDnsRules       = $dnsRules.ToArray()
        ConntrackFlows    = $conntrackFlows.ToArray()
        Listeners         = $listeners.ToArray()
        DnsConfig         = $confLines.ToArray()
        RawOutput         = $safeRaw
    }
}

# ==============================================================================
# WPF XAML DEFINITION (Zero DynamicResource inside Triggers; explicit DataTemplates)
# ==============================================================================
[xml]$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Router DNS &amp; WireGuard Dashboard"
        Width="1230" Height="790" MinWidth="1040" MinHeight="660"
        WindowStartupLocation="CenterScreen"
        Background="{DynamicResource BgBase}" Foreground="{DynamicResource TextPrimary}"
        FontFamily="Segoe UI" SnapsToDevicePixels="True">

    <Window.Resources>
        <SolidColorBrush x:Key="BgBase" Color="#0D1117"/>
        <SolidColorBrush x:Key="BgCard" Color="#161B22"/>
        <SolidColorBrush x:Key="BgElevated" Color="#1C2330"/>
        <SolidColorBrush x:Key="BgInput" Color="#12171E"/>
        <SolidColorBrush x:Key="BgRaw" Color="#0B0F14"/>
        <SolidColorBrush x:Key="BgGridAlt" Color="#161C26"/>
        <SolidColorBrush x:Key="BgGridHover" Color="#1F2937"/>
        <SolidColorBrush x:Key="BgGridSelect" Color="#1E3A5F"/>
        <SolidColorBrush x:Key="BgTrack" Color="#21262D"/>
        <SolidColorBrush x:Key="BgLogo" Color="#162333"/>
        <SolidColorBrush x:Key="BorderLogo" Color="#1F4068"/>
        <SolidColorBrush x:Key="BorderSubtle" Color="#2A3441"/>
        <SolidColorBrush x:Key="BorderInput" Color="#30363D"/>
        <SolidColorBrush x:Key="GridLine" Color="#21262D"/>
        <SolidColorBrush x:Key="TextPrimary" Color="#F0F6FC"/>
        <SolidColorBrush x:Key="TextBody" Color="#E6EDF3"/>
        <SolidColorBrush x:Key="TextSecondary" Color="#8B949E"/>
        <SolidColorBrush x:Key="TextMuted" Color="#6E7681"/>
        <SolidColorBrush x:Key="TextCode" Color="#C9D1D9"/>
        <SolidColorBrush x:Key="TextRaw" Color="#9FB3C8"/>
        <SolidColorBrush x:Key="TextSelect" Color="#FFFFFF"/>
        <SolidColorBrush x:Key="AccentCyan" Color="#38BDF8"/>
        <SolidColorBrush x:Key="AccentEmerald" Color="#34D399"/>
        <SolidColorBrush x:Key="AccentAmber" Color="#FBBF24"/>
        <SolidColorBrush x:Key="AccentViolet" Color="#A78BFA"/>
        <SolidColorBrush x:Key="AccentCoral" Color="#F87171"/>
        <SolidColorBrush x:Key="BtnGhostBg" Color="#1C2330"/>
        <SolidColorBrush x:Key="BtnGhostHover" Color="#263042"/>
        <SolidColorBrush x:Key="BtnGhostFg" Color="#C9D1D9"/>
        <SolidColorBrush x:Key="WgBannerBg" Color="#171626"/>
        <SolidColorBrush x:Key="WgBannerBorder" Color="#3B3166"/>
        <SolidColorBrush x:Key="WgChipBg" Color="#221E3A"/>
        <SolidColorBrush x:Key="WgChipBorder" Color="#4C3F85"/>
        <SolidColorBrush x:Key="WgChipFg" Color="#C4B5FD"/>

        <Style x:Key="PrimaryBtn" TargetType="Button">
            <Setter Property="Background" Value="#0284C7"/>
            <Setter Property="Foreground" Value="#FFFFFF"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Padding" Value="13,7"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6">
                            <Grid>
                                <Border x:Name="hoverLayer" Background="#FFFFFF" Opacity="0" CornerRadius="6"/>
                                <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.14"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.06"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Opacity" Value="0.55"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="GhostBtn" TargetType="Button">
            <Setter Property="Background" Value="{DynamicResource BtnGhostBg}"/>
            <Setter Property="Foreground" Value="{DynamicResource BtnGhostFg}"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Padding" Value="10,6"/>
            <Setter Property="BorderBrush" Value="{DynamicResource BorderInput}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
                            <Grid>
                                <Border x:Name="hoverLayer" Background="{DynamicResource AccentCyan}" Opacity="0" CornerRadius="5"/>
                                <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.14"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.24"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="PillBtn" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
            <Setter Property="FontSize" Value="11"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="8,4"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="4">
                            <Grid>
                                <Border x:Name="hoverLayer" Background="{DynamicResource TextPrimary}" Opacity="0" CornerRadius="4"/>
                                <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.10"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="ComboBox">
            <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
            <Setter Property="Background" Value="{DynamicResource BtnGhostBg}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource BorderInput}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton x:Name="ToggleButton" Focusable="False" ClickMode="Press"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="{DynamicResource BtnGhostBg}" BorderBrush="{DynamicResource BorderInput}"
                                                BorderThickness="1" CornerRadius="6">
                                            <Grid>
                                                <Grid.ColumnDefinitions>
                                                    <ColumnDefinition Width="*"/>
                                                    <ColumnDefinition Width="22"/>
                                                </Grid.ColumnDefinitions>
                                                <Border x:Name="hoverLayer" Grid.ColumnSpan="2" Background="{DynamicResource AccentCyan}" Opacity="0" CornerRadius="5"/>
                                                <Path Grid.Column="1" HorizontalAlignment="Center" VerticalAlignment="Center"
                                                      Fill="{DynamicResource TextSecondary}" Data="M 0 0 L 4 4 L 8 0 Z"/>
                                            </Grid>
                                        </Border>
                                        <ControlTemplate.Triggers>
                                            <Trigger Property="IsMouseOver" Value="True">
                                                <Setter TargetName="hoverLayer" Property="Opacity" Value="0.12"/>
                                            </Trigger>
                                        </ControlTemplate.Triggers>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <TextBlock x:Name="ContentSite" IsHitTestVisible="False"
                                       Text="{Binding SelectedItem.Name, RelativeSource={RelativeSource TemplatedParent}, TargetNullValue='Select Router...', FallbackValue='Select Router...'}"
                                       Foreground="{DynamicResource TextPrimary}"
                                       Margin="10,0,24,0" VerticalAlignment="Center" HorizontalAlignment="Left"
                                       TextTrimming="CharacterEllipsis"/>
                            <Popup x:Name="PART_Popup" Placement="Bottom"
                                   IsOpen="{TemplateBinding IsDropDownOpen}"
                                   AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                                <Border MinWidth="{TemplateBinding ActualWidth}" MaxHeight="{TemplateBinding MaxDropDownHeight}"
                                        Margin="0,2,0,0" Background="{DynamicResource BgCard}"
                                        BorderBrush="{DynamicResource BorderInput}" BorderThickness="1" CornerRadius="6">
                                    <ScrollViewer SnapsToDevicePixels="True">
                                        <StackPanel IsItemsHost="True" KeyboardNavigation.DirectionalNavigation="Contained"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="ComboBoxItem">
            <Setter Property="Foreground" Value="{DynamicResource TextBody}"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Padding" Value="10,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBoxItem">
                        <Border Background="{TemplateBinding Background}">
                            <Grid>
                                <Border x:Name="hl" Background="{DynamicResource AccentCyan}" Opacity="0"/>
                                <ContentPresenter Margin="{TemplateBinding Padding}" VerticalAlignment="Center"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsHighlighted" Value="True">
                                <Setter TargetName="hl" Property="Opacity" Value="0.18"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="hl" Property="Opacity" Value="0.28"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CardBorder" TargetType="Border">
            <Setter Property="Background" Value="{DynamicResource BgCard}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource BorderSubtle}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="10"/>
            <Setter Property="Padding" Value="14"/>
        </Style>

        <Style TargetType="TabControl">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="BorderThickness" Value="0"/>
        </Style>

        <Style TargetType="TabItem">
            <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabItem">
                        <Grid Margin="0,0,6,0">
                            <Border x:Name="TabBg" Background="{DynamicResource BgCard}" Opacity="0" CornerRadius="4,4,0,0"/>
                            <Border Padding="14,8">
                                <ContentPresenter ContentSource="Header" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <Border x:Name="TabLine" Height="2" VerticalAlignment="Bottom" Background="{DynamicResource AccentCyan}" Opacity="0"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter TargetName="TabBg" Property="Opacity" Value="1"/>
                                <Setter TargetName="TabLine" Property="Opacity" Value="1"/>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="TabBg" Property="Opacity" Value="0.6"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="DataGrid">
            <Setter Property="Background" Value="{DynamicResource BgInput}"/>
            <Setter Property="Foreground" Value="{DynamicResource TextBody}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource BorderSubtle}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="RowBackground" Value="{DynamicResource BgInput}"/>
            <Setter Property="AlternatingRowBackground" Value="{DynamicResource BgGridAlt}"/>
            <Setter Property="HorizontalGridLinesBrush" Value="{DynamicResource GridLine}"/>
            <Setter Property="VerticalGridLinesBrush" Value="{DynamicResource BgElevated}"/>
            <Setter Property="HeadersVisibility" Value="Column"/>
            <Setter Property="GridLinesVisibility" Value="Horizontal"/>
            <Setter Property="AutoGenerateColumns" Value="False"/>
            <Setter Property="IsReadOnly" Value="True"/>
            <Setter Property="CanUserAddRows" Value="False"/>
            <Setter Property="CanUserDeleteRows" Value="False"/>
            <Setter Property="SelectionMode" Value="Single"/>
            <Setter Property="SelectionUnit" Value="FullRow"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="RowHeight" Value="28"/>
        </Style>

        <Style TargetType="DataGridColumnHeader">
            <Setter Property="Background" Value="{DynamicResource BgElevated}"/>
            <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Padding" Value="10,7"/>
            <Setter Property="BorderBrush" Value="{DynamicResource BorderSubtle}"/>
            <Setter Property="BorderThickness" Value="0,0,0,1"/>
        </Style>

        <Style TargetType="DataGridRow">
            <Setter Property="Foreground" Value="{DynamicResource TextBody}"/>
        </Style>

        <Style TargetType="DataGridCell">
            <Setter Property="Padding" Value="8,4"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="DataGridCell">
                        <Border Padding="{TemplateBinding Padding}" Background="{TemplateBinding Background}">
                            <ContentPresenter VerticalAlignment="Center"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid Margin="18,14,18,12">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- HEADER BAR -->
        <Grid Grid.Row="0" Margin="0,0,0,14">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>

            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                <Border Width="38" Height="38" CornerRadius="9" Background="{DynamicResource BgLogo}" BorderBrush="{DynamicResource BorderLogo}" BorderThickness="1" Margin="0,0,12,0">
                    <Canvas Width="24" Height="24">
                        <Ellipse Width="22" Height="22" Canvas.Left="1" Canvas.Top="1" Stroke="{DynamicResource AccentCyan}" StrokeThickness="2"/>
                        <Ellipse Width="10" Height="10" Canvas.Left="7" Canvas.Top="7" Fill="{DynamicResource AccentEmerald}"/>
                    </Canvas>
                </Border>
                <StackPanel VerticalAlignment="Center">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock x:Name="MainHeaderTitle" Text="ROUTER DNS &amp; WIREGUARD DASHBOARD" FontSize="16.5" FontWeight="Bold" Foreground="{DynamicResource TextPrimary}"/>
                        <Border x:Name="ConnBadge" Background="{DynamicResource BgElevated}" BorderBrush="{DynamicResource BorderSubtle}" BorderThickness="1" CornerRadius="10" Padding="8,2" Margin="10,0,0,0" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal">
                                <Ellipse x:Name="ConnDot" Width="7" Height="7" Fill="{DynamicResource AccentAmber}" Margin="0,0,6,0" VerticalAlignment="Center"/>
                                <TextBlock x:Name="ConnBadgeText" Text="SETUP" FontSize="10" FontWeight="Bold" Foreground="{DynamicResource AccentAmber}"/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                    <TextBlock x:Name="SubHeaderText" Text="No router configured - click Profiles to add a router" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,2,0,0"/>
                </StackPanel>
            </StackPanel>

            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                <ComboBox x:Name="CmbProfile" Width="155" Height="30" Margin="0,0,6,0" ToolTip="Select active router profile">
                    <ComboBox.ItemTemplate>
                        <DataTemplate>
                            <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                        </DataTemplate>
                    </ComboBox.ItemTemplate>
                </ComboBox>
                <Button x:Name="BtnProfiles" Content="Profiles" Style="{StaticResource GhostBtn}" Margin="0,0,8,0" ToolTip="Add, edit, or delete router SSH profiles"/>
                <Border Background="{DynamicResource BgCard}" BorderBrush="{DynamicResource BorderSubtle}" BorderThickness="1" CornerRadius="6" Padding="2" Margin="0,0,8,0">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock Text="AUTO:" FontSize="10" FontWeight="Bold" Foreground="{DynamicResource TextMuted}" VerticalAlignment="Center" Margin="5,0,3,0"/>
                        <Button x:Name="BtnAutoOff" Content="Off" Style="{StaticResource PillBtn}"/>
                        <Button x:Name="BtnAuto15"  Content="15s" Style="{StaticResource PillBtn}"/>
                        <Button x:Name="BtnAuto30"  Content="30s" Style="{StaticResource PillBtn}"/>
                        <Button x:Name="BtnAuto60"  Content="60s" Style="{StaticResource PillBtn}"/>
                    </StackPanel>
                </Border>
                <Button x:Name="BtnThemeToggle" Content="Light Mode" Style="{StaticResource GhostBtn}" Margin="0,0,6,0" ToolTip="Switch between Dark and Light themes"/>
                <Button x:Name="BtnCopyReport" Content="Copy" Style="{StaticResource GhostBtn}" Margin="0,0,6,0" ToolTip="Copy summary report to clipboard"/>
                <Button x:Name="BtnRefresh" Content="Refresh" Style="{StaticResource PrimaryBtn}"/>
            </StackPanel>
        </Grid>

        <!-- HERO TELEMETRY STRIP -->
        <Grid Grid.Row="1" Margin="0,0,0,14">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="235"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <!-- RADIAL CACHE HIT RATIO GAUGE -->
            <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,12,0">
                <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center">
                    <TextBlock x:Name="TxtGaugeTitle" Text="CACHE HIT RATIO" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,0,0,6"/>
                    <Grid Width="144" Height="144" HorizontalAlignment="Center">
                        <Canvas Width="144" Height="144">
                            <Ellipse Width="116" Height="116" Canvas.Left="14" Canvas.Top="14" Stroke="{DynamicResource BgTrack}" StrokeThickness="12"/>
                            <Path x:Name="GaugeArcPath" Stroke="{DynamicResource AccentEmerald}" StrokeThickness="12" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                        </Canvas>
                        <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
                            <TextBlock x:Name="TxtHitRatioBig" Text="--.-%" FontSize="26" FontWeight="Bold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
                            <TextBlock x:Name="TxtHitRatioSub" Text="of total hits" FontSize="10.5" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center"/>
                        </StackPanel>
                    </Grid>
                    <Border x:Name="HealthBadge" Background="{DynamicResource BgElevated}" CornerRadius="10" Padding="10,3" Margin="0,8,0,0" HorizontalAlignment="Center">
                        <TextBlock x:Name="TxtHealthLabel" Text="WAITING FOR DATA" FontSize="10.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                    </Border>
                </StackPanel>
            </Border>

            <!-- 4 KPI CARDS + STACKED RATIO BAR -->
            <Grid Grid.Column="1">
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>

                <UniformGrid Grid.Row="0" Columns="4" Margin="0,0,0,10">
                    <Border Style="{StaticResource CardBorder}" Margin="0,0,10,0" Padding="14,12">
                        <Grid>
                            <Border Width="4" CornerRadius="2" Background="{DynamicResource AccentEmerald}" HorizontalAlignment="Left" Margin="-14,-4,0,-4"/>
                            <StackPanel Margin="4,0,0,0">
                                <TextBlock x:Name="TxtKpi1Title" Text="CACHED HITS (LOCAL)" FontSize="10.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtCachedHits" Text="--" FontSize="25" FontWeight="Bold" Foreground="{DynamicResource AccentEmerald}" Margin="0,4,0,2"/>
                                <TextBlock x:Name="TxtCachedMeta" Text="Served instantly from RAM" FontSize="11" Foreground="{DynamicResource TextSecondary}"/>
                            </StackPanel>
                        </Grid>
                    </Border>

                    <Border Style="{StaticResource CardBorder}" Margin="0,0,10,0" Padding="14,12">
                        <Grid>
                            <Border Width="4" CornerRadius="2" Background="{DynamicResource AccentAmber}" HorizontalAlignment="Left" Margin="-14,-4,0,-4"/>
                            <StackPanel Margin="4,0,0,0">
                                <TextBlock x:Name="TxtKpi2Title" Text="FORWARDED UPSTREAM" FontSize="10.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtForwardedHits" Text="--" FontSize="25" FontWeight="Bold" Foreground="{DynamicResource AccentAmber}" Margin="0,4,0,2"/>
                                <TextBlock x:Name="TxtForwardedMeta" Text="Sent to upstream resolver" FontSize="11" Foreground="{DynamicResource TextSecondary}"/>
                            </StackPanel>
                        </Grid>
                    </Border>

                    <Border Style="{StaticResource CardBorder}" Margin="0,0,10,0" Padding="14,12">
                        <Grid>
                            <Border Width="4" CornerRadius="2" Background="{DynamicResource AccentCyan}" HorizontalAlignment="Left" Margin="-14,-4,0,-4"/>
                            <StackPanel Margin="4,0,0,0">
                                <TextBlock x:Name="TxtKpi3Title" Text="TOTAL DNS QUERIES" FontSize="10.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtTotalHits" Text="--" FontSize="25" FontWeight="Bold" Foreground="{DynamicResource AccentCyan}" Margin="0,4,0,2"/>
                                <TextBlock x:Name="TxtCacheCapacity" Text="Cache limit: --" FontSize="11" Foreground="{DynamicResource TextSecondary}"/>
                            </StackPanel>
                        </Grid>
                    </Border>

                    <Border Style="{StaticResource CardBorder}" Padding="14,12">
                        <Grid>
                            <Border Width="4" CornerRadius="2" Background="{DynamicResource AccentViolet}" HorizontalAlignment="Left" Margin="-14,-4,0,-4"/>
                            <StackPanel Margin="4,0,0,0">
                                <TextBlock x:Name="TxtKpi4Title" Text="WIREGUARD DNS HITS" FontSize="10.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtWgDnsHits" Text="--" FontSize="25" FontWeight="Bold" Foreground="{DynamicResource AccentViolet}" Margin="0,4,0,2"/>
                                <TextBlock x:Name="TxtWgPeersMeta" Text="Peers: -- | DNS Bound: --" FontSize="11" Foreground="{DynamicResource TextSecondary}"/>
                            </StackPanel>
                        </Grid>
                    </Border>
                </UniformGrid>

                <Border Grid.Row="1" Style="{StaticResource CardBorder}" Padding="14,12">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <Grid Grid.Row="0" Margin="0,0,0,8">
                            <TextBlock x:Name="TxtRatioSectionTitle" Text="CACHED VS. FORWARDED TRAFFIC DISTRIBUTION" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                            <TextBlock x:Name="TxtRatioSummary" Text="Cached: --%  |  Forwarded: --%" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextBody}" HorizontalAlignment="Right"/>
                        </Grid>

                        <Border Grid.Row="1" Height="16" Background="{DynamicResource BgTrack}" CornerRadius="8" ClipToBounds="True" Margin="0,0,0,10">
                            <Grid x:Name="RatioBarGrid">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition x:Name="ColCachedBar" Width="50*"/>
                                    <ColumnDefinition x:Name="ColForwardedBar" Width="50*"/>
                                </Grid.ColumnDefinitions>
                                <Border Grid.Column="0" Background="{DynamicResource AccentEmerald}"/>
                                <Border Grid.Column="1" Background="{DynamicResource AccentAmber}"/>
                            </Grid>
                        </Border>

                            <Grid Grid.Row="2">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0" Orientation="Horizontal" Margin="0,0,10,0">
                                <TextBlock x:Name="TxtBottomStat1Label" Text="Insertions: " FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtInsertions" Text="--" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}"/>
                            </StackPanel>
                            <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="0,0,10,0">
                                <TextBlock x:Name="TxtBottomStat2Label" Text="Evictions: " FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtEvictions" Text="--" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource AccentEmerald}"/>
                            </StackPanel>
                            <StackPanel Grid.Column="2" Orientation="Horizontal" Margin="0,0,10,0" ToolTip="Port 53 queries intercepted and redirected to local router DNS (bypass attempts)">
                                <TextBlock x:Name="TxtBottomStat5Label" Text="DNS Redirected: " FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtRedirectedPkts" Text="--" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource AccentCyan}"/>
                            </StackPanel>
                            <StackPanel Grid.Column="3" Orientation="Horizontal" Margin="0,0,12,0" ToolTip="Blocked DoT (853), DoH (443), and rogue DNS packets">
                                <TextBlock x:Name="TxtBottomStat3Label" Text="DoT/DoH Blocked: " FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtBlockedPkts" Text="--" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource AccentCoral}"/>
                            </StackPanel>
                            <StackPanel Grid.Column="4" Orientation="Horizontal">
                                <TextBlock x:Name="TxtBottomStat4Label" Text="Memory / Avg: " FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtPoolMem" Text="--" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextCode}"/>
                            </StackPanel>
                        </Grid>
                    </Grid>
                </Border>
            </Grid>
        </Grid>

        <!-- TABBED TELEMETRY WORKSPACE -->
        <TabControl Grid.Row="2" Margin="0,0,0,10">
            <TabItem Header="Upstreams &amp; Cache Engine">
                <Grid Margin="0,10,0,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="1.45*"/>
                        <ColumnDefinition Width="1*"/>
                    </Grid.ColumnDefinitions>

                    <Border Grid.Column="0" Style="{StaticResource CardBorder}" Margin="0,0,10,0" Padding="12">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <DockPanel Grid.Row="0" Margin="0,0,0,8">
                                <TextBlock x:Name="TxtUpstreamsPanelTitle" Text="UPSTREAM DNS SERVERS" FontSize="11.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}"/>
                                <TextBlock x:Name="TxtUpstreamsPanelSub" Text="Detected forwarders &amp; probes" FontSize="11" Foreground="{DynamicResource TextMuted}" HorizontalAlignment="Right"/>
                            </DockPanel>
                            <DataGrid x:Name="GridUpstreams" Grid.Row="1">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Upstream Server" Binding="{Binding Server}" Width="165"/>
                                    <DataGridTextColumn Header="Sent" Binding="{Binding Sent, StringFormat=N0}" Width="85"/>
                                    <DataGridTextColumn Header="Share" Binding="{Binding Share}" Width="65"/>
                                    <DataGridTextColumn Header="Retried" Binding="{Binding Retried, StringFormat=N0}" Width="68"/>
                                    <DataGridTextColumn Header="Failed" Binding="{Binding Failed, StringFormat=N0}" Width="62"/>
                                    <DataGridTextColumn Header="Detected Role" Binding="{Binding Role}" Width="*"/>
                                </DataGrid.Columns>
                            </DataGrid>
                        </Grid>
                    </Border>

                    <Border Grid.Column="1" Style="{StaticResource CardBorder}" Padding="12">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <TextBlock Grid.Row="0" Text="ACTIVE DNS LISTENERS (PORT 53 / PROXY)" FontSize="11.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
                            <TextBox x:Name="TxtListeners" Grid.Row="1" IsReadOnly="True" Background="{DynamicResource BgInput}" Foreground="{DynamicResource AccentCyan}"
                                     BorderBrush="{DynamicResource BorderSubtle}" FontFamily="Consolas" FontSize="11.5" Padding="8"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Margin="0,0,0,10"/>

                            <TextBlock x:Name="TxtConfPanelTitle" Grid.Row="2" Text="DNS RESOLVER DIRECTIVES" FontSize="11.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
                            <TextBox x:Name="TxtDnsmasqConf" Grid.Row="3" IsReadOnly="True" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextCode}"
                                     BorderBrush="{DynamicResource BorderSubtle}" FontFamily="Consolas" FontSize="11.5" Padding="8"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
                        </Grid>
                    </Border>
                </Grid>
            </TabItem>

            <TabItem Header="WireGuard DNS Path">
                <Grid Margin="0,10,0,0">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="0.9*"/>
                        <RowDefinition Height="1.1*"/>
                    </Grid.RowDefinitions>

                    <Border Grid.Row="0" Style="{StaticResource CardBorder}" Padding="12,10" Margin="0,0,0,10" Background="{DynamicResource WgBannerBg}" BorderBrush="{DynamicResource WgBannerBorder}">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0">
                                <TextBlock Text="HOW WIREGUARD LOOKUPS REACH ROUTER DNS" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource AccentViolet}"/>
                                <TextBlock x:Name="TxtWgPathSummary" Text="Scanning WireGuard interfaces, port 53 bindings, and firewall/NAT counters..." FontSize="12" Foreground="{DynamicResource TextBody}" Margin="0,3,0,0" TextWrapping="Wrap"/>
                            </StackPanel>
                            <Border Grid.Column="1" Background="{DynamicResource WgChipBg}" BorderBrush="{DynamicResource WgChipBorder}" BorderThickness="1" CornerRadius="6" Padding="10,6" VerticalAlignment="Center" Margin="12,0,0,0">
                                <TextBlock x:Name="TxtWgFlowCount" Text="Live WG Flows: 0" FontSize="11.5" FontWeight="Bold" Foreground="{DynamicResource WgChipFg}"/>
                            </Border>
                        </Grid>
                    </Border>

                    <Grid Grid.Row="1" Margin="0,0,0,10">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="1.25*"/>
                            <ColumnDefinition Width="1*"/>
                        </Grid.ColumnDefinitions>

                        <Border Grid.Column="0" Style="{StaticResource CardBorder}" Padding="10" Margin="0,0,10,0">
                            <Grid>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                </Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Text="WIREGUARD PEERS (WG SHOW)" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
                                <DataGrid x:Name="GridWgPeers" Grid.Row="1">
                                    <DataGrid.Columns>
                                        <DataGridTextColumn Header="IF" Binding="{Binding Interface}" Width="75"/>
                                        <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="65"/>
                                        <DataGridTextColumn Header="Allowed IPs" Binding="{Binding AllowedIPs}" Width="115"/>
                                        <DataGridTextColumn Header="Latest Handshake" Binding="{Binding Handshake}" Width="130"/>
                                        <DataGridTextColumn Header="Transfer" Binding="{Binding Transfer}" Width="*"/>
                                    </DataGrid.Columns>
                                </DataGrid>
                            </Grid>
                        </Border>

                        <Border Grid.Column="1" Style="{StaticResource CardBorder}" Padding="10">
                            <Grid>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                </Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Text="LIVE CONNTRACK / PF PORT-53 FLOWS" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
                                <DataGrid x:Name="GridConntrack" Grid.Row="1">
                                    <DataGrid.Columns>
                                        <DataGridTextColumn Header="Zone" Binding="{Binding Zone}" Width="88"/>
                                        <DataGridTextColumn Header="Proto" Binding="{Binding Proto}" Width="48"/>
                                        <DataGridTextColumn Header="Client IP" Binding="{Binding ClientIP}" Width="105"/>
                                        <DataGridTextColumn Header="DNS Handling" Binding="{Binding Handled}" Width="*"/>
                                    </DataGrid.Columns>
                                </DataGrid>
                            </Grid>
                        </Border>
                    </Grid>

                    <Border Grid.Row="2" Style="{StaticResource CardBorder}" Padding="10">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <TextBlock x:Name="TxtWgRulesTitle" Grid.Row="0" Text="WIREGUARD FIREWALL &amp; DNS REDIRECT / INPUT RULES" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
                            <DataGrid x:Name="GridWgRules" Grid.Row="1">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Table" Binding="{Binding Table}" Width="95"/>
                                    <DataGridTextColumn Header="Chain" Binding="{Binding Chain}" Width="150"/>
                                    <DataGridTextColumn Header="Pkts" Binding="{Binding Packets}" SortMemberPath="PacketsNum" Width="70"/>
                                    <DataGridTextColumn Header="Bytes" Binding="{Binding Bytes}" Width="68"/>
                                    <DataGridTextColumn Header="Target" Binding="{Binding Target}" Width="90"/>
                                    <DataGridTextColumn Header="In" Binding="{Binding InIf}" Width="75"/>
                                    <DataGridTextColumn Header="Out" Binding="{Binding OutIf}" Width="75"/>
                                    <DataGridTextColumn Header="Rule Details" Binding="{Binding Details}" Width="*"/>
                                </DataGrid.Columns>
                            </DataGrid>
                        </Grid>
                    </Border>
                </Grid>
            </TabItem>

            <TabItem Header="DNS Firewall Audit (53 / 853 / 443)">
                <Border Style="{StaticResource CardBorder}" Margin="0,10,0,0" Padding="12">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                        </Grid.RowDefinitions>
                        <Grid Grid.Row="0" Margin="0,0,0,8">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="280"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Grid.Column="0" x:Name="TxtFwAuditTitle" Text="ALL DNS-RELATED FIREWALL &amp; NAT RULES" FontSize="11.5" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
                            <TextBox x:Name="TxtFwFilter" Grid.Column="1" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}"
                                     BorderBrush="{DynamicResource BorderInput}" BorderThickness="1" Padding="8,5" FontSize="12"
                                     ToolTip="Filter by table, chain, port (53/853/443), target, source/dest IP, or interface"/>
                        </Grid>
                        <DataGrid x:Name="GridFirewallAll" Grid.Row="1">
                            <DataGrid.Columns>
                                <DataGridTextColumn Header="Table" Binding="{Binding Table}" Width="90"/>
                                <DataGridTextColumn Header="Chain" Binding="{Binding Chain}" Width="135"/>
                                <DataGridTextColumn Header="Pkts" Binding="{Binding Packets}" SortMemberPath="PacketsNum" Width="66"/>
                                <DataGridTextColumn Header="Bytes" Binding="{Binding Bytes}" Width="64"/>
                                <DataGridTextColumn Header="Target" Binding="{Binding Target}" Width="98"/>
                                <DataGridTextColumn Header="Proto" Binding="{Binding Proto}" Width="52"/>
                                <DataGridTextColumn Header="In" Binding="{Binding InIf}" Width="64"/>
                                <DataGridTextColumn Header="Out" Binding="{Binding OutIf}" Width="64"/>
                                <DataGridTextColumn Header="Source" Binding="{Binding Source}" Width="115"/>
                                <DataGridTextColumn Header="Destination" Binding="{Binding Dest}" Width="115"/>
                                <DataGridTextColumn Header="Details" Binding="{Binding Details}" Width="*" MinWidth="180"/>
                            </DataGrid.Columns>
                        </DataGrid>
                    </Grid>
                </Border>
            </TabItem>

            <TabItem Header="Raw Router Snapshot">
                <Border Style="{StaticResource CardBorder}" Margin="0,10,0,0" Padding="10">
                    <TextBox x:Name="TxtRawOutput" IsReadOnly="True" Background="{DynamicResource BgRaw}" Foreground="{DynamicResource TextRaw}"
                             BorderThickness="0" FontFamily="Consolas" FontSize="11.5"
                             VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" TextWrapping="NoWrap"/>
                </Border>
            </TabItem>
        </TabControl>

        <!-- BOTTOM STATUS BAR -->
        <Border Grid.Row="3" Background="{DynamicResource BgCard}" BorderBrush="{DynamicResource BorderSubtle}" BorderThickness="1" CornerRadius="6" Padding="12,6">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock x:Name="TxtStatusLeft" Grid.Column="0" Text="Ready." FontSize="11.5" Foreground="{DynamicResource TextSecondary}"/>
                <TextBlock x:Name="TxtStatusRight" Grid.Column="1" Text="PowerShell Ready" FontSize="11.5" Foreground="{DynamicResource TextMuted}"/>
            </Grid>
        </Border>
    </Grid>
</Window>
'@

# ==============================================================================
# BUILD WINDOW, LOAD PROFILES & RESOLVE CONTROLS
# ==============================================================================
$Window = $null
try {
    $xmlReader = New-Object System.Xml.XmlNodeReader $Xaml
    $Window    = [Windows.Markup.XamlReader]::Load($xmlReader)
} catch {
    Show-FatalDialog -Title 'Dashboard XAML Error' -Message ($_.Exception.ToString())
    exit 1
}

$Window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $e.Handled = $true
    Show-FatalDialog -Title 'Dashboard UI Error' -Message ($e.Exception.ToString())
})

$script:ProfileStore   = Load-RouterProfiles
$script:CurrentProfile = $null
if ($script:ProfileStore.Profiles.Count -gt 0) {
    foreach ($p in $script:ProfileStore.Profiles) {
        if ($p.Name -eq $script:ProfileStore.ActiveProfile) {
            $script:CurrentProfile = $p
            break
        }
    }
    if ($null -eq $script:CurrentProfile) {
        $script:CurrentProfile = $script:ProfileStore.Profiles[0]
        $script:ProfileStore.ActiveProfile = $script:CurrentProfile.Name
    }
}

$script:WindowHandle       = [IntPtr]::Zero
$script:CurrentTheme       = Get-WindowsAppTheme
$script:RefreshInProgress  = $false
$script:RefreshSeq         = 0
$script:ActiveRefreshSeq   = 0
$script:ActivePs           = $null
$script:AsyncResult        = $null
$script:SyncState          = [hashtable]::Synchronized(@{ SshPid = 0 })
$script:AllDnsRules        = @()
$script:LastReportText     = ''
$script:AutoIntervalSec    = 0
$script:HasData            = $false
$script:LastHitRatio       = 0.0
$script:LastEvictions      = [int64]0
$script:LastConnState      = if ($null -ne $script:CurrentProfile) { 'BUSY' } else { 'SETUP' }
$script:LastConnLabel      = if ($null -ne $script:CurrentProfile) { 'CONNECTING' } else { 'SETUP' }
$script:SuppressProfileEvt = $false
$script:LastEngineNotice   = ''

$ctrl = @{}
$controlNames = @(
    'MainHeaderTitle', 'ConnBadge', 'ConnDot', 'ConnBadgeText', 'SubHeaderText',
    'CmbProfile', 'BtnProfiles',
    'BtnAutoOff', 'BtnAuto15', 'BtnAuto30', 'BtnAuto60',
    'BtnThemeToggle', 'BtnCopyReport', 'BtnRefresh',
    'TxtGaugeTitle', 'GaugeArcPath', 'TxtHitRatioBig', 'TxtHitRatioSub', 'HealthBadge', 'TxtHealthLabel',
    'TxtKpi1Title', 'TxtCachedHits', 'TxtCachedMeta',
    'TxtKpi2Title', 'TxtForwardedHits', 'TxtForwardedMeta',
    'TxtKpi3Title', 'TxtTotalHits', 'TxtCacheCapacity',
    'TxtKpi4Title', 'TxtWgDnsHits', 'TxtWgPeersMeta',
    'TxtRatioSectionTitle', 'TxtRatioSummary', 'ColCachedBar', 'ColForwardedBar',
    'TxtBottomStat1Label', 'TxtInsertions',
    'TxtBottomStat2Label', 'TxtEvictions',
    'TxtBottomStat3Label', 'TxtBlockedPkts',
    'TxtBottomStat4Label', 'TxtPoolMem',
    'TxtBottomStat5Label', 'TxtRedirectedPkts',
    'TxtUpstreamsPanelTitle', 'TxtUpstreamsPanelSub', 'GridUpstreams',
    'TxtListeners', 'TxtConfPanelTitle', 'TxtDnsmasqConf',
    'TxtWgPathSummary', 'TxtWgFlowCount', 'GridWgPeers', 'GridConntrack', 'TxtWgRulesTitle', 'GridWgRules',
    'TxtFwAuditTitle', 'TxtFwFilter', 'GridFirewallAll', 'TxtRawOutput',
    'TxtStatusLeft', 'TxtStatusRight'
)
foreach ($name in $controlNames) {
    $ctrl[$name] = $Window.FindName($name)
}

function Sync-ProfileDropdown {
    $script:SuppressProfileEvt = $true
    try {
        $ctrl['CmbProfile'].ItemsSource = $null
        if ($script:ProfileStore.Profiles.Count -gt 0) {
            $ctrl['CmbProfile'].ItemsSource  = @($script:ProfileStore.Profiles.ToArray())
            $ctrl['CmbProfile'].SelectedItem = $script:CurrentProfile
            $ctrl['CmbProfile'].IsEnabled    = $true
        } else {
            $ctrl['CmbProfile'].IsEnabled    = $false
        }
    } finally {
        $script:SuppressProfileEvt = $false
    }

    if ($null -ne $script:CurrentProfile -and -not [string]::IsNullOrWhiteSpace($script:CurrentProfile.RouterHost)) {
        $ctrl['SubHeaderText'].Text = ('{0}@{1}:{2} | Auto-detecting platform, DNS, firewall & WireGuard' -f $script:CurrentProfile.RouterUser, $script:CurrentProfile.RouterHost, $script:CurrentProfile.RouterPort)
    } else {
        $ctrl['SubHeaderText'].Text = 'No router profile saved yet - click Profiles to enter connection info'
    }
}

Sync-ProfileDropdown
$ctrl['TxtStatusRight'].Text = ('PS {0}.{1} | Ready' -f $PSVersionTable.PSVersion.Major, $PSVersionTable.PSVersion.Minor)

# ==============================================================================
# THEME ENGINE + VECTOR GAUGE & BADGE UPDATERS
# ==============================================================================
function Update-RadialGauge {
    param([double]$Percent)

    $isLight = ($script:CurrentTheme -eq 'Light')
    $clamped = [Math]::Max(0.0, [Math]::Min(100.0, $Percent))

    if ($clamped -le 0.01) {
        $ctrl['GaugeArcPath'].Data = $null
        if (-not $script:HasData) {
            $ctrl['TxtHealthLabel'].Text       = 'WAITING FOR DATA'
            $ctrl['TxtHealthLabel'].Foreground = $Window.Resources['TextSecondary']
            $ctrl['HealthBadge'].Background    = $Window.Resources['BgElevated']
        } elseif ($script:LastEngineNotice -eq 'AGH_AUTH_LOCKED') {
            $fgHex = if ($isLight) { '#0369A1' } else { '#38BDF8' }
            $bgHex = if ($isLight) { '#E0F2FE' } else { '#112638' }
            $ctrl['TxtHealthLabel'].Text       = 'ADGUARD ON :53'
            $ctrl['TxtHealthLabel'].Foreground = New-SolidBrush $fgHex
            $ctrl['HealthBadge'].Background    = New-SolidBrush $bgHex
        } elseif ($script:LastEngineNotice -eq 'UNBOUND_NO_CTRL') {
            $fgHex = if ($isLight) { '#B45309' } else { '#FBBF24' }
            $bgHex = if ($isLight) { '#FEF3C7' } else { '#2B2311' }
            $ctrl['TxtHealthLabel'].Text       = 'ENABLE UNBOUND-CTL'
            $ctrl['TxtHealthLabel'].Foreground = New-SolidBrush $fgHex
            $ctrl['HealthBadge'].Background    = New-SolidBrush $bgHex
        } else {
            $fgHex = if ($isLight) { '#B45309' } else { '#FBBF24' }
            $bgHex = if ($isLight) { '#FEF3C7' } else { '#2B2311' }
            $ctrl['TxtHealthLabel'].Text       = 'CACHE WARMING UP'
            $ctrl['TxtHealthLabel'].Foreground = New-SolidBrush $fgHex
            $ctrl['HealthBadge'].Background    = New-SolidBrush $bgHex
        }
        return
    }

    $angle = ($clamped / 100.0) * 360.0
    if ($angle -ge 359.95) { $angle = 359.95 }

    $cx = 72.0
    $cy = 72.0
    $r  = 58.0
    $startPt = New-Object System.Windows.Point($cx, ($cy - $r))
    $rad     = ($angle - 90.0) * [Math]::PI / 180.0
    $endX    = $cx + ($r * [Math]::Cos($rad))
    $endY    = $cy + ($r * [Math]::Sin($rad))
    $endPt   = New-Object System.Windows.Point($endX, $endY)

    $arcSeg = New-Object System.Windows.Media.ArcSegment
    $arcSeg.Point          = $endPt
    $arcSeg.Size           = New-Object System.Windows.Size($r, $r)
    $arcSeg.IsLargeArc     = ($angle -gt 180.0)
    $arcSeg.SweepDirection = [System.Windows.Media.SweepDirection]::Clockwise

    $fig = New-Object System.Windows.Media.PathFigure
    $fig.StartPoint = $startPt
    $fig.Segments.Add($arcSeg)

    $geom = New-Object System.Windows.Media.PathGeometry
    $geom.Figures.Add($fig)
    $ctrl['GaugeArcPath'].Data = $geom

    if ($script:LastEngineNotice -eq 'AGH_BLOCK_MODE') {
        $strokeHex = if ($isLight) { '#7C3AED' } else { '#A78BFA' }
        $fgHex     = if ($isLight) { '#5B21B6' } else { '#C4B5FD' }
        $bgHex     = if ($isLight) { '#EDE9FE' } else { '#221E3A' }
        $labelText = 'ADGUARD BLOCK RATE'
    } elseif ($clamped -ge 50.0) {
        $strokeHex = if ($isLight) { '#059669' } else { '#34D399' }
        $fgHex     = if ($isLight) { '#047857' } else { '#34D399' }
        $bgHex     = if ($isLight) { '#DCFCE7' } else { '#132A23' }
        $labelText = 'EXCELLENT EFFICIENCY'
    } elseif ($clamped -ge 30.0) {
        $strokeHex = if ($isLight) { '#0284C7' } else { '#38BDF8' }
        $fgHex     = if ($isLight) { '#0369A1' } else { '#38BDF8' }
        $bgHex     = if ($isLight) { '#E0F2FE' } else { '#112638' }
        $labelText = 'SOLID CACHE RATE'
    } else {
        $strokeHex = if ($isLight) { '#D97706' } else { '#FBBF24' }
        $fgHex     = if ($isLight) { '#B45309' } else { '#FBBF24' }
        $bgHex     = if ($isLight) { '#FEF3C7' } else { '#2B2311' }
        $labelText = 'CACHE WARMING UP'
    }

    $ctrl['GaugeArcPath'].Stroke       = New-SolidBrush $strokeHex
    $ctrl['TxtHealthLabel'].Text       = $labelText
    $ctrl['TxtHealthLabel'].Foreground = New-SolidBrush $fgHex
    $ctrl['HealthBadge'].Background    = New-SolidBrush $bgHex
}

function Set-ConnectionBadge {
    param([string]$State, [string]$Label)
    $script:LastConnState = $State
    $script:LastConnLabel = $Label
    $isLight = ($script:CurrentTheme -eq 'Light')

    switch ($State) {
        'OK' {
            $bgHex  = if ($isLight) { '#DCFCE7' } else { '#132A23' }
            $bdHex  = if ($isLight) { '#86EFAC' } else { '#1F5E48' }
            $dotHex = if ($isLight) { '#059669' } else { '#34D399' }
            $fgHex  = if ($isLight) { '#047857' } else { '#34D399' }
        }
        'BUSY' {
            $bgHex  = if ($isLight) { '#E0F2FE' } else { '#112638' }
            $bdHex  = if ($isLight) { '#7DD3FC' } else { '#1E4E75' }
            $dotHex = if ($isLight) { '#0284C7' } else { '#38BDF8' }
            $fgHex  = if ($isLight) { '#0369A1' } else { '#38BDF8' }
        }
        'SETUP' {
            $bgHex  = if ($isLight) { '#FEF3C7' } else { '#2B2311' }
            $bdHex  = if ($isLight) { '#FCD34D' } else { '#6E531A' }
            $dotHex = if ($isLight) { '#D97706' } else { '#FBBF24' }
            $fgHex  = if ($isLight) { '#B45309' } else { '#FBBF24' }
        }
        default {
            $bgHex  = if ($isLight) { '#FEE2E2' } else { '#2D1518' }
            $bdHex  = if ($isLight) { '#FCA5A5' } else { '#6E282E' }
            $dotHex = if ($isLight) { '#DC2626' } else { '#F87171' }
            $fgHex  = if ($isLight) { '#B91C1C' } else { '#F87171' }
        }
    }

    $ctrl['ConnBadge'].Background     = New-SolidBrush $bgHex
    $ctrl['ConnBadge'].BorderBrush    = New-SolidBrush $bdHex
    $ctrl['ConnDot'].Fill             = New-SolidBrush $dotHex
    $ctrl['ConnBadgeText'].Foreground = New-SolidBrush $fgHex
    $ctrl['ConnBadgeText'].Text       = $Label
}

function Update-AutoRefreshButtons {
    param([int]$Seconds)
    $activeBg = New-SolidBrush '#0284C7'
    $activeFg = New-SolidBrush '#FFFFFF'
    $idleBg   = [System.Windows.Media.Brushes]::Transparent
    $idleFg   = $Window.Resources['TextSecondary']

    $map = @{
        0  = $ctrl['BtnAutoOff']
        15 = $ctrl['BtnAuto15']
        30 = $ctrl['BtnAuto30']
        60 = $ctrl['BtnAuto60']
    }
    foreach ($k in $map.Keys) {
        if ($k -eq $Seconds) {
            $map[$k].Background = $activeBg
            $map[$k].Foreground = $activeFg
        } else {
            $map[$k].Background = $idleBg
            $map[$k].Foreground = $idleFg
        }
    }
}

function Apply-Theme {
    param([string]$Mode)
    if ($Mode -ne 'Light') { $Mode = 'Dark' }
    $script:CurrentTheme = $Mode
    $palette = $ThemePalettes[$Mode]

    foreach ($key in $palette.Keys) {
        $Window.Resources[$key] = New-SolidBrush $palette[$key]
    }

    if ($script:WindowHandle -ne [IntPtr]::Zero) {
        try {
            [RouterNativeUIv4]::SetTitleBarTheme($script:WindowHandle, ($Mode -eq 'Dark'))
        } catch {}
    }

    $ctrl['BtnThemeToggle'].Content = if ($Mode -eq 'Dark') { 'Light Mode' } else { 'Dark Mode' }

    Set-ConnectionBadge -State $script:LastConnState -Label $script:LastConnLabel
    Update-RadialGauge -Percent $script:LastHitRatio
    if ($script:HasData) {
        if ($script:LastEvictions -gt 0) {
            $ctrl['TxtEvictions'].Foreground = $Window.Resources['AccentAmber']
        } else {
            $ctrl['TxtEvictions'].Foreground = $Window.Resources['AccentEmerald']
        }
    }
    Update-AutoRefreshButtons -Seconds $script:AutoIntervalSec
}

Apply-Theme -Mode $script:CurrentTheme

$Window.Add_SourceInitialized({
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
        $script:WindowHandle = $helper.Handle
        [RouterNativeUIv4]::SetTitleBarTheme($script:WindowHandle, ($script:CurrentTheme -eq 'Dark'))
    } catch {}
})

# ==============================================================================
# PROFILE MANAGER / FIRST-RUN SETUP DIALOG
# ==============================================================================
function Open-ProfileManagerDialog {
    param([switch]$FirstRun)

    [xml]$dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Router Connection Profiles"
        Width="680" Height="440" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner"
        Background="{DynamicResource BgBase}" Foreground="{DynamicResource TextPrimary}"
        FontFamily="Segoe UI">
    <Grid Margin="16">
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="210"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Grid Grid.Column="0" Margin="0,0,14,0">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <TextBlock Grid.Row="0" Text="SAVED ROUTERS" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,6"/>
            <ListBox x:Name="LstProfiles" Grid.Row="1"
                     Background="{DynamicResource BgCard}" Foreground="{DynamicResource TextBody}"
                     BorderBrush="{DynamicResource BorderSubtle}" BorderThickness="1" Padding="4">
                <ListBox.ItemTemplate>
                    <DataTemplate>
                        <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                    </DataTemplate>
                </ListBox.ItemTemplate>
            </ListBox>
            <UniformGrid Grid.Row="2" Columns="2" Margin="0,8,0,0">
                <Button x:Name="BtnAddProfile" Content="+ New" Padding="8,6" Margin="0,0,4,0" Cursor="Hand"
                        Background="{DynamicResource BtnGhostBg}" Foreground="{DynamicResource BtnGhostFg}" BorderBrush="{DynamicResource BorderInput}"/>
                <Button x:Name="BtnDelProfile" Content="Delete" Padding="8,6" Margin="4,0,0,0" Cursor="Hand"
                        Background="{DynamicResource BtnGhostBg}" Foreground="{DynamicResource AccentCoral}" BorderBrush="{DynamicResource BorderInput}"/>
            </UniformGrid>
        </Grid>

        <Border Grid.Column="1" Background="{DynamicResource BgCard}" BorderBrush="{DynamicResource BorderSubtle}" BorderThickness="1" CornerRadius="8" Padding="14">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock x:Name="TxtDlgHeading" Grid.Row="0" Text="SSH CONNECTION SETTINGS" FontSize="11" FontWeight="Bold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,10"/>

                <StackPanel Grid.Row="1">
                    <TextBlock Text="Profile Name" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                    <TextBox x:Name="EdName" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5" Margin="0,0,0,8"/>

                    <Grid Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="90"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Margin="0,0,8,0">
                            <TextBlock Text="Router IP / Hostname (Required)" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                            <TextBox x:Name="EdHost" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5"/>
                        </StackPanel>
                        <StackPanel Grid.Column="1">
                            <TextBlock Text="SSH Port" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                            <TextBox x:Name="EdPort" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5"/>
                        </StackPanel>
                    </Grid>

                    <Grid Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="90"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Margin="0,0,8,0">
                            <TextBlock Text="SSH Username (root, admin, etc.)" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                            <TextBox x:Name="EdUser" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5"/>
                        </StackPanel>
                        <StackPanel Grid.Column="1">
                            <TextBlock Text="Timeout (s)" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                            <TextBox x:Name="EdTimeout" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5"/>
                        </StackPanel>
                    </Grid>

                    <TextBlock Text="Private Key Path (leave blank to use ssh-agent or ~/.ssh/config)" FontSize="11.5" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,3"/>
                    <Grid Margin="0,0,0,10">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBox x:Name="EdKey" Grid.Column="0" Background="{DynamicResource BgInput}" Foreground="{DynamicResource TextPrimary}" CaretBrush="{DynamicResource AccentCyan}" BorderBrush="{DynamicResource BorderInput}" Padding="7,5" Margin="0,0,6,0"/>
                        <Button x:Name="BtnBrowseKey" Grid.Column="1" Content="Browse..." Padding="10,5" Cursor="Hand"
                                Background="{DynamicResource BtnGhostBg}" Foreground="{DynamicResource BtnGhostFg}" BorderBrush="{DynamicResource BorderInput}"/>
                    </Grid>

                    <CheckBox x:Name="ChkSudo" Content="Run remote probe with 'sudo -n sh -s' (for non-root users)" Foreground="{DynamicResource TextBody}" FontSize="12"/>
                </StackPanel>

                <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
                    <Button x:Name="BtnDlgCancel" Content="Cancel" Padding="14,6" Margin="0,0,8,0" Cursor="Hand"
                            Background="{DynamicResource BtnGhostBg}" Foreground="{DynamicResource BtnGhostFg}" BorderBrush="{DynamicResource BorderInput}"/>
                    <Button x:Name="BtnDlgSaveUse" Content="Save &amp; Connect" Padding="14,6" Cursor="Hand"
                            Background="#0284C7" Foreground="#FFFFFF" BorderThickness="0" FontWeight="SemiBold"/>
                </StackPanel>
            </Grid>
        </Border>
    </Grid>
</Window>
'@

    $r   = New-Object System.Xml.XmlNodeReader $dlgXaml
    $dlg = [Windows.Markup.XamlReader]::Load($r)
    $dlg.Owner = $Window

    $palette = $ThemePalettes[$script:CurrentTheme]
    foreach ($key in $palette.Keys) {
        $dlg.Resources[$key] = New-SolidBrush $palette[$key]
    }
    $dlg.Add_SourceInitialized({
        try {
            $h = (New-Object System.Windows.Interop.WindowInteropHelper($dlg)).Handle
            [RouterNativeUIv4]::SetTitleBarTheme($h, ($script:CurrentTheme -eq 'Dark'))
        } catch {}
    })

    $lst   = $dlg.FindName('LstProfiles')
    $txtHd = $dlg.FindName('TxtDlgHeading')
    $edN   = $dlg.FindName('EdName')
    $edH   = $dlg.FindName('EdHost')
    $edP   = $dlg.FindName('EdPort')
    $edU   = $dlg.FindName('EdUser')
    $edT   = $dlg.FindName('EdTimeout')
    $edK   = $dlg.FindName('EdKey')
    $bBrw  = $dlg.FindName('BtnBrowseKey')
    $chkS  = $dlg.FindName('ChkSudo')
    $bAdd  = $dlg.FindName('BtnAddProfile')
    $bDel  = $dlg.FindName('BtnDelProfile')
    $bCan  = $dlg.FindName('BtnDlgCancel')
    $bSave = $dlg.FindName('BtnDlgSaveUse')

    $workingList = New-Object System.Collections.Generic.List[object]
    foreach ($p in $script:ProfileStore.Profiles) {
        $workingList.Add([PSCustomObject]@{
            Name           = $p.Name
            RouterHost     = $p.RouterHost
            RouterUser     = $p.RouterUser
            RouterPort     = $p.RouterPort
            SshKeyPath     = $p.SshKeyPath
            UseSudo        = $p.UseSudo
            TimeoutSeconds = $p.TimeoutSeconds
        })
    }

    $isEmptyStart = ($workingList.Count -eq 0)
    if ($FirstRun -or $isEmptyStart) {
        $dlg.Title  = 'First-Time Setup - Enter Router Connection Info'
        $txtHd.Text = 'FIRST-TIME SETUP: ENTER YOUR ROUTER SSH DETAILS'
    }

    if ($workingList.Count -eq 0) {
        $workingList.Add([PSCustomObject]@{
            Name           = 'My Router'
            RouterHost     = ''
            RouterUser     = 'root'
            RouterPort     = 22
            SshKeyPath     = ''
            UseSudo        = $false
            TimeoutSeconds = 18
        })
    }

    $script:DlgActiveItem  = $null
    $script:DlgSuppressEvt = $false

    $saveFieldsToItem = {
        param($item)
        if ($null -eq $item) { return }
        $portVal = 22
        [void][int]::TryParse($edP.Text.Trim(), [ref]$portVal)
        if ($portVal -le 0 -or $portVal -gt 65535) { $portVal = 22 }

        $toVal = 18
        [void][int]::TryParse($edT.Text.Trim(), [ref]$toVal)
        if ($toVal -lt 5 -or $toVal -gt 120) { $toVal = 18 }

        $hostVal = $edH.Text.Trim()
        $item.Name           = if (-not [string]::IsNullOrWhiteSpace($edN.Text)) { $edN.Text.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($hostVal)) { $hostVal } else { 'My Router' }
        $item.RouterHost     = $hostVal
        $item.RouterPort     = $portVal
        $item.RouterUser     = if ([string]::IsNullOrWhiteSpace($edU.Text)) { 'root' } else { $edU.Text.Trim() }
        $item.TimeoutSeconds = $toVal
        $item.SshKeyPath     = $edK.Text.Trim()
        $item.UseSudo        = [bool]$chkS.IsChecked
    }

    $loadFieldsFromItem = {
        param($item)
        if ($null -eq $item) { return }
        $edN.Text = $item.Name
        $edH.Text = $item.RouterHost
        $edP.Text = [string]$item.RouterPort
        $edU.Text = $item.RouterUser
        $edT.Text = [string]$item.TimeoutSeconds
        $edK.Text = $item.SshKeyPath
        $chkS.IsChecked = [bool]$item.UseSudo
    }

    $refreshList = {
        param($selectItem)
        $script:DlgSuppressEvt = $true
        try {
            $lst.ItemsSource = $null
            $lst.ItemsSource = @($workingList.ToArray())
            if ($null -ne $selectItem) {
                $lst.SelectedItem = $selectItem
            } elseif ($workingList.Count -gt 0) {
                $lst.SelectedIndex = 0
            }
        } finally {
            $script:DlgSuppressEvt = $false
        }
    }

    $initialSelect = $workingList[0]
    if ($null -ne $script:CurrentProfile) {
        foreach ($w in $workingList) {
            if ($w.Name -eq $script:CurrentProfile.Name) {
                $initialSelect = $w
                break
            }
        }
    }

    & $refreshList $initialSelect
    $script:DlgActiveItem = $lst.SelectedItem
    & $loadFieldsFromItem $script:DlgActiveItem

    $lst.Add_SelectionChanged({
        if ($script:DlgSuppressEvt) { return }
        $nextSel = $lst.SelectedItem
        if ($null -ne $script:DlgActiveItem) {
            & $saveFieldsToItem $script:DlgActiveItem
            & $refreshList $nextSel
        }
        $script:DlgActiveItem = $lst.SelectedItem
        & $loadFieldsFromItem $script:DlgActiveItem
    })

    $bBrw.Add_Click({
        $ofd = New-Object Microsoft.Win32.OpenFileDialog
        $ofd.Title  = 'Select SSH Private Key'
        $ofd.Filter = 'All Files (*.*)|*.*|Private Keys (*.pem;*.key)|*.pem;*.key'
        $sshDir = Join-Path -Path $env:USERPROFILE -ChildPath '.ssh'
        if (Test-Path -LiteralPath $sshDir) {
            $ofd.InitialDirectory = $sshDir
        } else {
            $ofd.InitialDirectory = $env:USERPROFILE
        }
        if ($ofd.ShowDialog($dlg) -eq $true) {
            $edK.Text = $ofd.FileName
        }
    })

    $bAdd.Add_Click({
        if ($null -ne $script:DlgActiveItem) {
            & $saveFieldsToItem $script:DlgActiveItem
        }
        $newProf = [PSCustomObject]@{
            Name           = 'New Router'
            RouterHost     = ''
            RouterUser     = 'root'
            RouterPort     = 22
            SshKeyPath     = ''
            UseSudo        = $false
            TimeoutSeconds = 18
        }
        $workingList.Add($newProf)
        & $refreshList $newProf
        $script:DlgActiveItem = $newProf
        & $loadFieldsFromItem $newProf
        [void]$edH.Focus()
    })

    $bDel.Add_Click({
        if ($workingList.Count -le 1) { return }
        $sel = $lst.SelectedItem
        if ($null -ne $sel) {
            [void]$workingList.Remove($sel)
            & $refreshList $workingList[0]
            $script:DlgActiveItem = $lst.SelectedItem
            & $loadFieldsFromItem $script:DlgActiveItem
        }
    })

    $bCan.Add_Click({
        $dlg.DialogResult = $false
        $dlg.Close()
    })

    $bSave.Add_Click({
        if ($null -ne $script:DlgActiveItem) {
            & $saveFieldsToItem $script:DlgActiveItem
        }
        $sel = $script:DlgActiveItem
        if ($null -eq $sel -or [string]::IsNullOrWhiteSpace($sel.RouterHost)) {
            [void][System.Windows.MessageBox]::Show(
                $dlg,
                'Please enter a Router IP address or Hostname.',
                'Missing Router Host',
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Warning
            )
            [void]$edH.Focus()
            return
        }

        $finalList = New-Object System.Collections.Generic.List[object]
        foreach ($w in $workingList) {
            if (-not [string]::IsNullOrWhiteSpace($w.RouterHost)) {
                $finalList.Add($w)
            }
        }

        $script:ProfileStore.Profiles      = $finalList
        $script:CurrentProfile             = $sel
        $script:ProfileStore.ActiveProfile = $sel.Name
        Save-RouterProfiles -Store $script:ProfileStore
        Sync-ProfileDropdown

        $dlg.DialogResult = $true
        $dlg.Close()
    })

    if ($isEmptyStart) {
        $dlg.Add_ContentRendered({ [void]$edH.Focus() })
    }

    $res = $dlg.ShowDialog()
    if ($res -eq $true) {
        Stop-ActiveTelemetryRefresh
        $script:HasData      = $false
        $script:LastHitRatio = 0.0
        Update-RadialGauge -Percent 0.0
        Start-TelemetryRefresh
    }
}

# ==============================================================================
# UI DATA BINDING
# ==============================================================================
function Update-FirewallFilterView {
    $q = $ctrl['TxtFwFilter'].Text
    if ([string]::IsNullOrWhiteSpace($q)) {
        $ctrl['GridFirewallAll'].ItemsSource = @($script:AllDnsRules)
        $ctrl['TxtFwAuditTitle'].Text = ('ALL DNS-RELATED FIREWALL & NAT RULES ({0})' -f @($script:AllDnsRules).Count)
    } else {
        $needle = $q.Trim().ToLowerInvariant()
        $filtered = New-Object System.Collections.Generic.List[object]
        foreach ($r in $script:AllDnsRules) {
            if ($null -eq $r) { continue }
            $rowText = ($r.Table + ' ' + $r.Chain + ' ' + $r.Target + ' ' + $r.Proto + ' ' + $r.InIf + ' ' + $r.OutIf + ' ' + $r.Source + ' ' + $r.Dest + ' ' + $r.Details).ToLowerInvariant()
            if ($rowText.Contains($needle)) {
                $filtered.Add($r)
            }
        }
        $ctrl['GridFirewallAll'].ItemsSource = $filtered.ToArray()
        $ctrl['TxtFwAuditTitle'].Text = ('MATCHING DNS RULES ({0} of {1})' -f $filtered.Count, @($script:AllDnsRules).Count)
    }
}

function Apply-TelemetryToUI {
    param($Data)

    $script:HasData          = $true
    $script:LastHitRatio     = [double]$Data.HitRatio
    $script:LastEvictions    = [int64]$Data.Evictions
    $script:LastEngineNotice = [string]$Data.EngineNotice

    $ctrl['MainHeaderTitle'].Text = ($Data.Hostname.ToUpperInvariant() + ' DNS & WIREGUARD DASHBOARD')
    $ctrl['SubHeaderText'].Text   = ('{0}@{1}:{2} | {3} | DNS: {4} | Firewall: {5}' -f $script:CurrentProfile.RouterUser, $script:CurrentProfile.RouterHost, $script:CurrentProfile.RouterPort, $Data.PlatformLabel, $Data.DnsEngine, $Data.FwEngine)

    if ($Data.DnsEngine -eq 'Unbound') {
        $ctrl['TxtGaugeTitle'].Text          = 'UNBOUND CACHE HIT RATIO'
        $ctrl['TxtKpi1Title'].Text           = 'CACHE HITS (LOCAL)'
        $ctrl['TxtKpi2Title'].Text           = 'CACHE MISSES (RECURSED)'
        $ctrl['TxtRatioSectionTitle'].Text   = 'UNBOUND CACHE HIT VS. MISS DISTRIBUTION'
        $ctrl['TxtBottomStat1Label'].Text    = 'Msg Cache: '
        $ctrl['TxtBottomStat2Label'].Text    = 'Expired: '
        $ctrl['TxtBottomStat4Label'].Text    = 'Cache Mem: '
        $ctrl['TxtUpstreamsPanelTitle'].Text = 'UNBOUND FORWARDERS / RESOLVER MODE'
        $ctrl['TxtUpstreamsPanelSub'].Text   = 'From unbound-control list_forwards'
        $ctrl['TxtConfPanelTitle'].Text      = 'UNBOUND EFFECTIVE DIRECTIVES'
        $ctrl['TxtCachedMeta'].Text          = ('{0:N2}% answered from Unbound cache' -f $Data.HitRatio)
        $ctrl['TxtForwardedMeta'].Text       = ('{0:N2}% resolved upstream / root' -f $Data.ForwardRatio)
        $ctrl['TxtCacheCapacity'].Text       = ('Cached items (Msg+RRset): {0}' -f (Format-IntComma $Data.CacheSize))
    } elseif ($Data.DnsEngine -eq 'AdGuard Home') {
        if ($Data.EngineNotice -eq 'AGH_BLOCK_MODE') {
            $ctrl['TxtGaugeTitle'].Text        = 'ADGUARD BLOCK RATIO'
            $ctrl['TxtKpi1Title'].Text         = 'BLOCKED / FILTERED'
            $ctrl['TxtKpi2Title'].Text         = 'ALLOWED / UPSTREAM'
            $ctrl['TxtRatioSectionTitle'].Text = 'ADGUARD BLOCKED VS. ALLOWED QUERIES'
            $ctrl['TxtCachedMeta'].Text        = ('{0:N2}% blocked by AdGuard filters' -f $Data.HitRatio)
            $ctrl['TxtForwardedMeta'].Text     = ('{0:N2}% passed upstream' -f $Data.ForwardRatio)
        } else {
            $ctrl['TxtGaugeTitle'].Text        = 'ADGUARD HOME STATUS'
            $ctrl['TxtKpi1Title'].Text         = 'CACHED HITS (AGH)'
            $ctrl['TxtKpi2Title'].Text         = 'FORWARDED UPSTREAM'
            $ctrl['TxtRatioSectionTitle'].Text = 'ADGUARD QUERY DISTRIBUTION'
            $ctrl['TxtCachedMeta'].Text        = 'AdGuard Home owns port 53'
            $ctrl['TxtForwardedMeta'].Text     = 'Web UI auth blocks unauth /control/stats'
        }
        $ctrl['TxtBottomStat1Label'].Text    = 'Filtered: '
        $ctrl['TxtBottomStat2Label'].Text    = 'Evictions: '
        $ctrl['TxtBottomStat4Label'].Text    = 'AGH Latency: '
        $ctrl['TxtUpstreamsPanelTitle'].Text = 'ADGUARD CONFIGURED UPSTREAMS'
        $ctrl['TxtUpstreamsPanelSub'].Text   = 'Parsed from AdGuardHome config.yaml'
        $ctrl['TxtConfPanelTitle'].Text      = 'ADGUARD HOME DIRECTIVES'
        $ctrl['TxtCacheCapacity'].Text       = 'Port 53 owned by AdGuardHome'
    } else {
        $ctrl['TxtGaugeTitle'].Text          = 'CACHE HIT RATIO'
        $ctrl['TxtKpi1Title'].Text           = 'CACHED HITS (LOCAL)'
        $ctrl['TxtKpi2Title'].Text           = 'FORWARDED UPSTREAM'
        $ctrl['TxtRatioSectionTitle'].Text   = 'CACHED VS. FORWARDED TRAFFIC DISTRIBUTION'
        $ctrl['TxtBottomStat1Label'].Text    = 'Insertions: '
        $ctrl['TxtBottomStat2Label'].Text    = 'Evictions: '
        $ctrl['TxtBottomStat4Label'].Text    = 'Pool Memory: '
        $ctrl['TxtUpstreamsPanelTitle'].Text = 'UPSTREAM DNS SERVERS (FROM DNSMASQ)'
        $ctrl['TxtUpstreamsPanelSub'].Text   = 'Highlights dnsproxy + router probes'
        $ctrl['TxtConfPanelTitle'].Text      = 'DNSMASQ EFFECTIVE DIRECTIVES'
        $ctrl['TxtCachedMeta'].Text          = ('{0:N2}% answered locally from cache' -f $Data.HitRatio)
        $ctrl['TxtForwardedMeta'].Text       = ('{0:N2}% sent to upstream resolvers' -f $Data.ForwardRatio)
        $ctrl['TxtCacheCapacity'].Text       = ('Cache limit: {0} entries' -f (Format-IntComma $Data.CacheSize))
    }

    Update-RadialGauge -Percent $Data.HitRatio
    $ctrl['TxtHitRatioBig'].Text   = ('{0:N1}%' -f $Data.HitRatio)
    $ctrl['TxtHitRatioSub'].Text   = ('{0} of {1}' -f (Format-IntComma $Data.CachedHits), (Format-IntComma $Data.TotalHits))

    $ctrl['TxtCachedHits'].Text    = Format-IntComma $Data.CachedHits
    $ctrl['TxtForwardedHits'].Text = Format-IntComma $Data.Forwarded
    $ctrl['TxtTotalHits'].Text     = Format-IntComma $Data.TotalHits

    $ctrl['TxtWgDnsHits'].Text = Format-IntComma $Data.WgDnsPackets
    $activePeers = 0
    foreach ($p in @($Data.WgPeers)) {
        if ($null -ne $p -and $p.Status -eq 'ACTIVE') { $activePeers++ }
    }
    $boundLabel = if ($Data.WgDnsBound) { 'YES' } else { 'CHECK' }
    if (@($Data.WgInterfaces).Count -eq 0 -and @($Data.WgPeers).Count -eq 0) {
        $ctrl['TxtWgPeersMeta'].Text = 'No WireGuard detected'
    } else {
        $ctrl['TxtWgPeersMeta'].Text = ('Peers: {0}/{1} active | DNS Bound: {2}' -f $activePeers, @($Data.WgPeers).Count, $boundLabel)
    }

    $cWeight = if ($Data.TotalHits -gt 0) { [Math]::Max(1.0, $Data.HitRatio) } else { 50.0 }
    $fWeight = if ($Data.TotalHits -gt 0) { [Math]::Max(1.0, $Data.ForwardRatio) } else { 50.0 }
    $ctrl['ColCachedBar'].Width    = New-Object System.Windows.GridLength($cWeight, [System.Windows.GridUnitType]::Star)
    $ctrl['ColForwardedBar'].Width = New-Object System.Windows.GridLength($fWeight, [System.Windows.GridUnitType]::Star)
    $ctrl['TxtRatioSummary'].Text  = ('Local/Hit: {0:N2}% ({1})  |  Upstream/Miss: {2:N2}% ({3})' -f $Data.HitRatio, (Format-IntComma $Data.CachedHits), $Data.ForwardRatio, (Format-IntComma $Data.Forwarded))

    $ctrl['TxtInsertions'].Text    = Format-IntComma $Data.Insertions
    $ctrl['TxtEvictions'].Text     = Format-IntComma $Data.Evictions
    if ($Data.Evictions -gt 0) {
        $ctrl['TxtEvictions'].Foreground = $Window.Resources['AccentAmber']
    } else {
        $ctrl['TxtEvictions'].Foreground = $Window.Resources['AccentEmerald']
    }
    $ctrl['TxtBlockedPkts'].Text   = Format-IntComma $Data.BlockedDnsPackets
    $ctrl['TxtRedirectedPkts'].Text = Format-IntComma $Data.RedirectedDnsPackets
    $ctrl['TxtPoolMem'].Text       = $Data.PoolMemory

    $ctrl['GridUpstreams'].ItemsSource = @($Data.Upstreams)
    $ctrl['TxtListeners'].Text   = if (@($Data.Listeners).Count -gt 0) { ($Data.Listeners -join "`r`n") } else { '(No port 53/proxy listeners returned)' }
    $ctrl['TxtDnsmasqConf'].Text = if (@($Data.DnsConfig).Count -gt 0) { ($Data.DnsConfig -join "`r`n") } else { '(No resolver directives found)' }

    if (@($Data.WgInterfaces).Count -eq 0 -and @($Data.WgPeers).Count -eq 0) {
        $ctrl['TxtWgPathSummary'].Text = ('No active WireGuard interfaces detected on this router (Firewall: {0}).' -f $Data.FwEngine)
    } else {
        $parts = @()
        foreach ($wi in @($Data.WgInterfaces)) {
            if ($null -ne $wi) { $parts += ($wi.Interface + ' (' + $wi.CIDR + ')') }
        }
        $wgIfText = if ($parts.Count -gt 0) { ($parts -join ', ') } else { '(WG peers present; no IPv4 interface matched)' }
        $bindMsg  = if ($Data.WgDnsBound) { $Data.DnsEngine + ' is listening on port 53 for WireGuard clients' } else { 'Verify ' + $Data.DnsEngine + ' interface bindings for WireGuard' }
        $ctrl['TxtWgPathSummary'].Text = ('WG Interface(s): {0} | {1} | {2} WG rule(s) matched ({3} packets via {4}).' -f $wgIfText, $bindMsg, @($Data.WgDnsRules).Count, (Format-IntComma $Data.WgDnsPackets), $Data.FwEngine)
    }
    $ctrl['TxtWgFlowCount'].Text   = ('Live WG Port-53 Flows: {0}' -f $Data.WgActiveFlows)
    $ctrl['TxtWgRulesTitle'].Text  = ('WIREGUARD FIREWALL & DNS RULES ({0})' -f $Data.FwEngine.ToUpperInvariant())

    $ctrl['GridWgPeers'].ItemsSource   = @($Data.WgPeers)
    $ctrl['GridConntrack'].ItemsSource = @($Data.ConntrackFlows)
    $ctrl['GridWgRules'].ItemsSource   = @($Data.WgDnsRules)

    $script:AllDnsRules = @($Data.AllDnsRules)
    Update-FirewallFilterView

    $ctrl['TxtRawOutput'].Text = $Data.RawOutput

    $nowStr = (Get-Date).ToString('hh:mm:ss tt')
    $ctrl['TxtStatusLeft'].Text  = ('Host: {0}  |  OS: {1}  |  Uptime: {2}  |  Load: {3}  |  {4} PID: {5}' -f $Data.Hostname, $Data.PlatformLabel, $Data.Uptime, $Data.LoadAvg, $Data.DnsEngine, $Data.DnsPid)
    $ctrl['TxtStatusRight'].Text = ('Updated: {0}  |  PS {1}.{2}' -f $nowStr, $PSVersionTable.PSVersion.Major, $PSVersionTable.PSVersion.Minor)
    Set-ConnectionBadge -State 'OK' -Label 'ONLINE'

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('============================================================')
    [void]$sb.AppendLine(('ROUTER DNS & WIREGUARD REPORT ({0})' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')))
    [void]$sb.AppendLine('============================================================')
    [void]$sb.AppendLine(('Router Host       : {0} ({1}:{2})' -f $Data.Hostname, $script:CurrentProfile.RouterHost, $script:CurrentProfile.RouterPort))
    [void]$sb.AppendLine(('Platform / OS     : {0}' -f $Data.PlatformLabel))
    [void]$sb.AppendLine(('DNS / Firewall    : {0} | {1}' -f $Data.DnsEngine, $Data.FwEngine))
    [void]$sb.AppendLine(('Uptime / Load     : {0} | {1}' -f $Data.Uptime, $Data.LoadAvg))
    [void]$sb.AppendLine(('Local / Cache Hits: {0} ({1:N2}%)' -f (Format-IntComma $Data.CachedHits), $Data.HitRatio))
    [void]$sb.AppendLine(('Upstream / Misses : {0} ({1:N2}%)' -f (Format-IntComma $Data.Forwarded), $Data.ForwardRatio))
    [void]$sb.AppendLine(('Total DNS Queries : {0}' -f (Format-IntComma $Data.TotalHits)))
    [void]$sb.AppendLine(('WireGuard DNS Pkts: {0} | Active Peers: {1}/{2} | WG Bound: {3}' -f $Data.WgDnsPackets, $activePeers, @($Data.WgPeers).Count, $boundLabel))
    [void]$sb.AppendLine(('Blocked DoT/DoH   : {0} packets' -f (Format-IntComma $Data.BlockedDnsPackets)))
    [void]$sb.AppendLine(('DNS Redirected    : {0} packets' -f (Format-IntComma $Data.RedirectedDnsPackets)))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('--- Upstream Resolvers ---')
    foreach ($u in @($Data.Upstreams)) {
        if ($null -ne $u) {
            [void]$sb.AppendLine(('  {0,-24} Sent: {1,9} ({2,6})  Retried: {3}  Failed: {4}  [{5}]' -f $u.Server, (Format-IntComma $u.Sent), $u.Share, $u.Retried, $u.Failed, $u.Role))
        }
    }
    $script:LastReportText = $sb.ToString()
}

# ==============================================================================
# ASYNC SSH POLLING ENGINE (Tracks SSH PID for Guaranteed Cleanup on Exit)
# ==============================================================================
$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds(120)

$pollTimer.Add_Tick({
    if ($null -eq $script:AsyncResult -or -not $script:AsyncResult.IsCompleted) {
        return
    }
    $pollTimer.Stop()
    if ($script:ActiveRefreshSeq -ne $script:RefreshSeq) {
        return
    }

    $rawBackup = ''
    try {
        $result = $script:ActivePs.EndInvoke($script:AsyncResult)
        $sshRes = if ($null -ne $result -and $result.Count -gt 0) { $result[0] } else { $null }

        if ($null -eq $sshRes) {
            Set-ConnectionBadge -State 'ERR' -Label 'NO DATA'
            $ctrl['TxtStatusLeft'].Text = 'SSH runspace returned no output.'
        } elseif (-not $sshRes.Success) {
            Set-ConnectionBadge -State 'ERR' -Label 'SSH ERROR'
            $ctrl['TxtStatusLeft'].Text = $sshRes.ErrorMessage
            $ctrl['TxtRawOutput'].Text  = ("SSH ERROR:`r`n" + $sshRes.ErrorMessage + "`r`n`r`nSTDERR:`r`n" + $sshRes.StdErr)
        } else {
            $rawBackup = [string]$sshRes.StdOut
            $ctrl['TxtRawOutput'].Text = $rawBackup
            $parsed = Parse-RouterTelemetry -RawOutput $rawBackup
            Apply-TelemetryToUI -Data $parsed
        }
    } catch {
        $errLine = $_.InvocationInfo.ScriptLineNumber
        $errMsg  = $_.Exception.Message
        Set-ConnectionBadge -State 'ERR' -Label 'PARSE ERROR'
        $ctrl['TxtStatusLeft'].Text = ('Parse Error (line {0}): {1}' -f $errLine, $errMsg)
        $ctrl['TxtRawOutput'].Text  = ("PARSE ERROR AT LINE " + $errLine + ":`r`n" + $errMsg + "`r`n" + $_.ScriptStackTrace + "`r`n`r`n--- RAW STDOUT ---`r`n" + $rawBackup)
    } finally {
        $script:SyncState.SshPid = 0
        if ($null -ne $script:ActivePs) {
            $script:ActivePs.Dispose()
            $script:ActivePs = $null
        }
        $script:AsyncResult           = $null
        $script:RefreshInProgress     = $false
        $ctrl['BtnRefresh'].IsEnabled = $true
        $ctrl['BtnRefresh'].Content   = 'Refresh'
    }
})

function Stop-ActiveTelemetryRefresh {
    $script:RefreshSeq++
    $pollTimer.Stop()

    $activeSshPid = [int]$script:SyncState.SshPid
    if ($activeSshPid -gt 0) {
        try {
            $sshProc = Get-Process -Id $activeSshPid -ErrorAction SilentlyContinue
            if ($null -ne $sshProc -and $sshProc.ProcessName -eq 'ssh') {
                Stop-Process -Id $activeSshPid -Force -ErrorAction SilentlyContinue
            }
        } catch {}
        $script:SyncState.SshPid = 0
    }

    if ($null -ne $script:ActivePs) {
        try { $script:ActivePs.Stop() } catch {}
        try { $script:ActivePs.Dispose() } catch {}
        $script:ActivePs = $null
    }

    $script:AsyncResult           = $null
    $script:RefreshInProgress     = $false
    $ctrl['BtnRefresh'].IsEnabled = $true
    $ctrl['BtnRefresh'].Content   = 'Refresh'
}

function Start-TelemetryRefresh {
    if ($script:RefreshInProgress) { return }
    $cfg = $script:CurrentProfile
    if ($null -eq $cfg -or [string]::IsNullOrWhiteSpace($cfg.RouterHost)) {
        Set-ConnectionBadge -State 'SETUP' -Label 'NO PROFILE'
        $ctrl['TxtStatusLeft'].Text = 'No router configured. Click Profiles to enter connection details.'
        return
    }

    $script:RefreshSeq++
    $script:ActiveRefreshSeq      = $script:RefreshSeq
    $script:RefreshInProgress     = $true
    $ctrl['BtnRefresh'].IsEnabled = $false
    $ctrl['BtnRefresh'].Content   = 'Querying...'
    Set-ConnectionBadge -State 'BUSY' -Label 'POLLING'
    $ctrl['TxtStatusLeft'].Text = ('Querying {0}@{1}:{2} via SSH...' -f $cfg.RouterUser, $cfg.RouterHost, $cfg.RouterPort)

    $workerBlock = {
        param($prof, $remoteCmd, $sync)
        $proc = $null
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName               = 'ssh.exe'
            $psi.UseShellExecute        = $false
            $psi.CreateNoWindow         = $true
            $psi.RedirectStandardInput  = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError  = $true

            $argParts = New-Object System.Collections.Generic.List[string]
            $argParts.Add('-o BatchMode=yes')
            $argParts.Add('-o ConnectTimeout=8')
            $argParts.Add('-o ServerAliveInterval=5')
            $argParts.Add('-o ServerAliveCountMax=2')
            $argParts.Add(('-p ' + $prof.RouterPort))
            if (-not [string]::IsNullOrWhiteSpace($prof.SshKeyPath) -and (Test-Path -LiteralPath $prof.SshKeyPath)) {
                $argParts.Add('-o IdentitiesOnly=yes')
                $argParts.Add(('-i "' + $prof.SshKeyPath + '"'))
            }
            $argParts.Add(('"' + $prof.RouterUser + '@' + $prof.RouterHost + '"'))
            if ($prof.UseSudo) {
                $argParts.Add('"sudo -n /bin/sh -s"')
            } else {
                $argParts.Add('"/bin/sh -s"')
            }
            $psi.Arguments = ($argParts -join ' ')

            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $sync.SshPid = $proc.Id

            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()

            $unixScript = $remoteCmd.Replace("`r`n", "`n")
            $proc.StandardInput.Write($unixScript)
            $proc.StandardInput.Flush()
            $proc.StandardInput.Close()

            $exited = $proc.WaitForExit($prof.TimeoutSeconds * 1000)
            if (-not $exited) {
                try { $proc.Kill() } catch {}
                return [PSCustomObject]@{
                    Success      = $false
                    StdOut       = ''
                    StdErr       = 'SSH command timed out.'
                    ErrorMessage = 'SSH timed out. Check router reachability or ssh-agent passphrase.'
                }
            }

            $stdOut = $outTask.GetAwaiter().GetResult()
            $stdErr = $errTask.GetAwaiter().GetResult()
            $code   = $proc.ExitCode

            if ($code -ne 0 -and [string]::IsNullOrWhiteSpace($stdOut)) {
                $hint = 'SSH failed (exit ' + $code + '). If your key has a passphrase, load it with ssh-add.'
                if (-not [string]::IsNullOrWhiteSpace($stdErr)) {
                    $firstErr = ($stdErr -split "`r?`n")[0]
                    $hint = ('SSH failed: ' + $firstErr)
                }
                return [PSCustomObject]@{
                    Success      = $false
                    StdOut       = $stdOut
                    StdErr       = $stdErr
                    ErrorMessage = $hint
                }
            }

            return [PSCustomObject]@{
                Success      = $true
                StdOut       = $stdOut
                StdErr       = $stdErr
                ErrorMessage = ''
            }
        } catch {
            return [PSCustomObject]@{
                Success      = $false
                StdOut       = ''
                StdErr       = $_.Exception.ToString()
                ErrorMessage = ('Launch error: ' + $_.Exception.Message)
            }
        } finally {
            $sync.SshPid = 0
            if ($null -ne $proc) {
                try {
                    if (-not $proc.HasExited) { $proc.Kill() }
                } catch {}
                try { $proc.Dispose() } catch {}
            }
        }
    }

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($workerBlock).AddArgument($cfg).AddArgument($RemoteShellScript).AddArgument($script:SyncState)
    $script:ActivePs    = $ps
    $script:AsyncResult = $ps.BeginInvoke()
    $pollTimer.Start()
}

# ==============================================================================
# AUTO-REFRESH TIMER & EVENT WIRING
# ==============================================================================
$autoTimer = New-Object System.Windows.Threading.DispatcherTimer
$autoTimer.Add_Tick({ Start-TelemetryRefresh })

function Set-AutoRefreshMode {
    param([int]$Seconds)
    $script:AutoIntervalSec = $Seconds
    Update-AutoRefreshButtons -Seconds $Seconds

    if ($Seconds -gt 0) {
        $autoTimer.Interval = [TimeSpan]::FromSeconds($Seconds)
        $autoTimer.Start()
    } else {
        $autoTimer.Stop()
    }
}

$ctrl['CmbProfile'].Add_SelectionChanged({
    if ($script:SuppressProfileEvt) { return }
    $sel = $ctrl['CmbProfile'].SelectedItem
    if ($null -ne $sel) {
        Stop-ActiveTelemetryRefresh
        $script:CurrentProfile = $sel
        $script:ProfileStore.ActiveProfile = $sel.Name
        Save-RouterProfiles -Store $script:ProfileStore
        $ctrl['SubHeaderText'].Text = ('{0}@{1}:{2} | Auto-detecting platform, DNS, firewall & WireGuard' -f $sel.RouterUser, $sel.RouterHost, $sel.RouterPort)
        $script:HasData = $false
        $script:LastHitRatio = 0.0
        Update-RadialGauge -Percent 0.0
        Start-TelemetryRefresh
    }
})

$ctrl['BtnProfiles'].Add_Click({ Open-ProfileManagerDialog })
$ctrl['BtnAutoOff'].Add_Click({ Set-AutoRefreshMode -Seconds 0 })
$ctrl['BtnAuto15'].Add_Click({  Set-AutoRefreshMode -Seconds 15 })
$ctrl['BtnAuto30'].Add_Click({  Set-AutoRefreshMode -Seconds 30 })
$ctrl['BtnAuto60'].Add_Click({  Set-AutoRefreshMode -Seconds 60 })

$ctrl['BtnRefresh'].Add_Click({
    if ($null -eq $script:CurrentProfile -or [string]::IsNullOrWhiteSpace($script:CurrentProfile.RouterHost)) {
        Open-ProfileManagerDialog -FirstRun
    } else {
        Start-TelemetryRefresh
    }
})

$ctrl['BtnThemeToggle'].Add_Click({
    $nextMode = if ($script:CurrentTheme -eq 'Dark') { 'Light' } else { 'Dark' }
    Apply-Theme -Mode $nextMode
})

$ctrl['BtnCopyReport'].Add_Click({
    if (-not [string]::IsNullOrWhiteSpace($script:LastReportText)) {
        [System.Windows.Clipboard]::SetText($script:LastReportText)
        $ctrl['BtnCopyReport'].Content = 'Copied!'
        $resetTimer = New-Object System.Windows.Threading.DispatcherTimer
        $resetTimer.Interval = [TimeSpan]::FromSeconds(1.5)
        $resetTimer.Add_Tick({
            param($sender, $e)
            $ctrl['BtnCopyReport'].Content = 'Copy'
            $sender.Stop()
        })
        $resetTimer.Start()
    }
})

$ctrl['TxtFwFilter'].Add_TextChanged({ Update-FirewallFilterView })

$Window.Add_Loaded({
    try {
        Set-AutoRefreshMode -Seconds 0
        if ($null -eq $script:CurrentProfile -or [string]::IsNullOrWhiteSpace($script:CurrentProfile.RouterHost)) {
            Set-ConnectionBadge -State 'SETUP' -Label 'NO PROFILE'
            $ctrl['TxtStatusLeft'].Text = 'No router profile found. Enter connection details to start.'
            Open-ProfileManagerDialog -FirstRun
        } else {
            Start-TelemetryRefresh
        }
    } catch {
        Show-FatalDialog -Title 'Dashboard Startup Error' -Message ($_.Exception.ToString())
    }
})

$Window.Add_Closed({
    $autoTimer.Stop()
    Stop-ActiveTelemetryRefresh
})

try {
    [void]$Window.ShowDialog()
} catch {
    Show-FatalDialog -Title 'Dashboard Fatal Error' -Message ($_.Exception.ToString())
}


# SIG # Begin signature block
# MII9GQYJKoZIhvcNAQcCoII9CjCCPQYCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCADTKpMzpHV3wUw
# XkD043zBNqfVF2/a0gKKuqpgB5v0jaCCId4wggXMMIIDtKADAgECAhBUmNLR1FsZ
# lUgTecgRwIeZMA0GCSqGSIb3DQEBDAUAMHcxCzAJBgNVBAYTAlVTMR4wHAYDVQQK
# ExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jvc29mdCBJZGVu
# dGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRob3JpdHkgMjAy
# MDAeFw0yMDA0MTYxODM2MTZaFw00NTA0MTYxODQ0NDBaMHcxCzAJBgNVBAYTAlVT
# MR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jv
# c29mdCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRo
# b3JpdHkgMjAyMDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALORKgeD
# Bmf9np3gx8C3pOZCBH8Ppttf+9Va10Wg+3cL8IDzpm1aTXlT2KCGhFdFIMeiVPvH
# or+Kx24186IVxC9O40qFlkkN/76Z2BT2vCcH7kKbK/ULkgbk/WkTZaiRcvKYhOuD
# PQ7k13ESSCHLDe32R0m3m/nJxxe2hE//uKya13NnSYXjhr03QNAlhtTetcJtYmrV
# qXi8LW9J+eVsFBT9FMfTZRY33stuvF4pjf1imxUs1gXmuYkyM6Nix9fWUmcIxC70
# ViueC4fM7Ke0pqrrBc0ZV6U6CwQnHJFnni1iLS8evtrAIMsEGcoz+4m+mOJyoHI1
# vnnhnINv5G0Xb5DzPQCGdTiO0OBJmrvb0/gwytVXiGhNctO/bX9x2P29Da6SZEi3
# W295JrXNm5UhhNHvDzI9e1eM80UHTHzgXhgONXaLbZ7LNnSrBfjgc10yVpRnlyUK
# xjU9lJfnwUSLgP3B+PR0GeUw9gb7IVc+BhyLaxWGJ0l7gpPKWeh1R+g/OPTHU3mg
# trTiXFHvvV84wRPmeAyVWi7FQFkozA8kwOy6CXcjmTimthzax7ogttc32H83rwjj
# O3HbbnMbfZlysOSGM1l0tRYAe1BtxoYT2v3EOYI9JACaYNq6lMAFUSw0rFCZE4e7
# swWAsk0wAly4JoNdtGNz764jlU9gKL431VulAgMBAAGjVDBSMA4GA1UdDwEB/wQE
# AwIBhjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTIftJqhSobyhmYBAcnz1AQ
# T2ioojAQBgkrBgEEAYI3FQEEAwIBADANBgkqhkiG9w0BAQwFAAOCAgEAr2rd5hnn
# LZRDGU7L6VCVZKUDkQKL4jaAOxWiUsIWGbZqWl10QzD0m/9gdAmxIR6QFm3FJI9c
# Zohj9E/MffISTEAQiwGf2qnIrvKVG8+dBetJPnSgaFvlVixlHIJ+U9pW2UYXeZJF
# xBA2CFIpF8svpvJ+1Gkkih6PsHMNzBxKq7Kq7aeRYwFkIqgyuH4yKLNncy2RtNwx
# AQv3Rwqm8ddK7VZgxCwIo3tAsLx0J1KH1r6I3TeKiW5niB31yV2g/rarOoDXGpc8
# FzYiQR6sTdWD5jw4vU8w6VSp07YEwzJ2YbuwGMUrGLPAgNW3lbBeUU0i/OxYqujY
# lLSlLu2S3ucYfCFX3VVj979tzR/SpncocMfiWzpbCNJbTsgAlrPhgzavhgplXHT2
# 6ux6anSg8Evu75SjrFDyh+3XOjCDyft9V77l4/hByuVkrrOj7FjshZrM77nq81YY
# uVxzmq/FdxeDWds3GhhyVKVB0rYjdaNDmuV3fJZ5t0GNv+zcgKCf0Xd1WF81E+Al
# GmcLfc4l+gcK5GEh2NQc5QfGNpn0ltDGFf5Ozdeui53bFv0ExpK91IjmqaOqu/dk
# ODtfzAzQNb50GQOmxapMomE2gj4d8yu8l13bS3g7LfU772Aj6PXsCyM2la+YZr9T
# 03u4aUoqlmZpxJTG9F9urJh4iIAGXKKy7aIwggacMIIEhKADAgECAhMzAA5QoBzA
# 6RqoUzgTAAAADlCgMA0GCSqGSIb3DQEBDAUAMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBFT0MgQ0EgMDMwHhcNMjYxMjIzMDA0NTU1WhcNMjYxMjI2
# MDA0NTU1WjBdMQswCQYDVQQGEwJVUzELMAkGA1UECBMCcGExETAPBgNVBAcTCEFu
# bnZpbGxlMRYwFAYDVQQKEw1EYW5ueSBXYXJlaGFtMRYwFAYDVQQDEw1EYW5ueSBX
# YXJlaGFtMIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAiTAUMp6jgfJZ
# t2Obo1DtszAzjKqmTTOAUBiJdsKbK7j9/Ke3Li4xUsdYWAvYZJqHvZvd70caa1pY
# Fnk/4t4mVFeEhLrFSkLA3y9t/tiwFHsvaChOSsIEKo/u888ELANwjYVb24NMh2n5
# NR+zqrz3z91axyZiB0MBnRhM+Q2LegC9mzVTmyhKOMbQQTkObM/0sLxqeK+668xz
# H7FCepttVPUIBVYlo1G9EXzz0LeX9u0PhJLwQsLcshjBzP+Lw8+0jhvCCJAHXLnL
# Of21IGsDIqtgxLf0Nhj++QFGRcj601PbXzUhFINxS8GaUjxPZc7Nd0wwmVu6voe5
# Q9KotGxQkz3Amg93bL4qDwDfGQFF60z8ZuxXrLaC4t9D/OkCppisVSAAFgQfpR2N
# KfHzVzHHTwN7dqhyDACcsMIB67DBFq3q4ymAXBD75yF5bhGmZWZVVXuraRUrVJxU
# uq2mDExwiedKbVQysvoDVLlo3xLr/+3qYDNJertIjGZEaqX1YGe1AgMBAAGjggHW
# MIIB0jAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDA9BgNVHSUENjA0Bgor
# BgEEAYI3YQEABggrBgEFBQcDAwYcKwYBBAGCN2GCzMacVYPZpoJ1g5y2qSaCwfeU
# ZjAdBgNVHQ4EFgQU2wDWOZDbuEbBZaIuOqdy9w88onUwHwYDVR0jBBgwFoAUa16l
# NMMFxWJKIVqOq3NgYtSsY4UwZwYDVR0fBGAwXjBcoFqgWIZWaHR0cDovL3d3dy5t
# aWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSUQlMjBWZXJpZmll
# ZCUyMENTJTIwRU9DJTIwQ0ElMjAwMy5jcmwwdAYIKwYBBQUHAQEEaDBmMGQGCCsG
# AQUFBzAChlhodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01p
# Y3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEVPQyUyMENBJTIwMDMuY3J0
# MFQGA1UdIARNMEswSQYEVR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1p
# Y3Jvc29mdC5jb20vcGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wDQYJKoZIhvcN
# AQEMBQADggIBAC1kWY+lIQpI/hIsKkaJzsOqKLeXlASV3k0M48MwgzmSh5/vGU09
# RYMtqQI+t2mmcJr9166c4MOUD8IwHIxSGh+lvsT4K+eap81ExdG+Y/z/y2N33aAO
# C3s1rI2rSydMBjwDjF92uG/bDB1gYfXgQxWKosjfH14on3shIHZ14hB7+7+1+xTS
# Jevda7AmaVDpzwSyn9oeBw0wWj+7TibguPG2Ug5Zoy15/H2x3v3lIiuIz0SpFUaR
# YLKSID1ywn7FlPUP7rUrjoJkn3SI3RvBieZRgvgYIW29dSeWCOiDhiYyef35NSrU
# J28o15bfSXYDMd1stp3z2CjbfsuoJ4YyZTqd/Se/sazINYlIncVsj81uRgrpAMn8
# joNmPAXlPC+fV57wMLanoqssN+V8JMUougxZ4O2yqfsjBBwXF1IULm4Eg4B2V8DU
# WSrKlnVdHMHZFPgbFEo/7372AqjfU37/L0uvEZThEPbe5m1d/Hnz2C1g5oLf8pUx
# cpyMd57cN4v5XcyMQDxtbujlVr2lCXm2CUFydhWJjBsnK8dHtOy9zS+oL+66UKZt
# 8mvTafxOwrQ605P1C3jmkoqUbqFWOgb/ooUAP22nDnD1us9z6F/GWrNKQk/D/D5+
# fznpMk10LnIN076UhamQdPL8eLKtOwoFL5bboMuTGCU2nxkpMvNM3hR6MIIGnDCC
# BISgAwIBAgITMwAOUKAcwOkaqFM4EwAAAA5QoDANBgkqhkiG9w0BAQwFADBaMQsw
# CQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSswKQYD
# VQQDEyJNaWNyb3NvZnQgSUQgVmVyaWZpZWQgQ1MgRU9DIENBIDAzMB4XDTI2MTIy
# MzAwNDU1NVoXDTI2MTIyNjAwNDU1NVowXTELMAkGA1UEBhMCVVMxCzAJBgNVBAgT
# AnBhMREwDwYDVQQHEwhBbm52aWxsZTEWMBQGA1UEChMNRGFubnkgV2FyZWhhbTEW
# MBQGA1UEAxMNRGFubnkgV2FyZWhhbTCCAaIwDQYJKoZIhvcNAQEBBQADggGPADCC
# AYoCggGBAIkwFDKeo4HyWbdjm6NQ7bMwM4yqpk0zgFAYiXbCmyu4/fynty4uMVLH
# WFgL2GSah72b3e9HGmtaWBZ5P+LeJlRXhIS6xUpCwN8vbf7YsBR7L2goTkrCBCqP
# 7vPPBCwDcI2FW9uDTIdp+TUfs6q898/dWscmYgdDAZ0YTPkNi3oAvZs1U5soSjjG
# 0EE5DmzP9LC8anivuuvMcx+xQnqbbVT1CAVWJaNRvRF889C3l/btD4SS8ELC3LIY
# wcz/i8PPtI4bwgiQB1y5yzn9tSBrAyKrYMS39DYY/vkBRkXI+tNT2181IRSDcUvB
# mlI8T2XOzXdMMJlbur6HuUPSqLRsUJM9wJoPd2y+Kg8A3xkBRetM/GbsV6y2guLf
# Q/zpAqaYrFUgABYEH6UdjSnx81cxx08De3aocgwAnLDCAeuwwRat6uMpgFwQ++ch
# eW4RpmVmVVV7q2kVK1ScVLqtpgxMcInnSm1UMrL6A1S5aN8S6//t6mAzSXq7SIxm
# RGql9WBntQIDAQABo4IB1jCCAdIwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMC
# B4AwPQYDVR0lBDYwNAYKKwYBBAGCN2EBAAYIKwYBBQUHAwMGHCsGAQQBgjdhgszG
# nFWD2aaCdYOctqkmgsH3lGYwHQYDVR0OBBYEFNsA1jmQ27hGwWWiLjqncvcPPKJ1
# MB8GA1UdIwQYMBaAFGtepTTDBcViSiFajqtzYGLUrGOFMGcGA1UdHwRgMF4wXKBa
# oFiGVmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01pY3Jvc29m
# dCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEVPQyUyMENBJTIwMDMuY3JsMHQGCCsG
# AQUFBwEBBGgwZjBkBggrBgEFBQcwAoZYaHR0cDovL3d3dy5taWNyb3NvZnQuY29t
# L3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVkJTIwQ1MlMjBF
# T0MlMjBDQSUyMDAzLmNydDBUBgNVHSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcC
# ARYzaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRv
# cnkuaHRtMA0GCSqGSIb3DQEBDAUAA4ICAQAtZFmPpSEKSP4SLCpGic7Dqii3l5QE
# ld5NDOPDMIM5koef7xlNPUWDLakCPrdppnCa/deunODDlA/CMByMUhofpb7E+Cvn
# mqfNRMXRvmP8/8tjd92gDgt7NayNq0snTAY8A4xfdrhv2wwdYGH14EMViqLI3x9e
# KJ97ISB2deIQe/u/tfsU0iXr3WuwJmlQ6c8Esp/aHgcNMFo/u04m4LjxtlIOWaMt
# efx9sd795SIriM9EqRVGkWCykiA9csJ+xZT1D+61K46CZJ90iN0bwYnmUYL4GCFt
# vXUnlgjog4YmMnn9+TUq1CdvKNeW30l2AzHdbLad89go237LqCeGMmU6nf0nv7Gs
# yDWJSJ3FbI/NbkYK6QDJ/I6DZjwF5Twvn1ee8DC2p6KrLDflfCTFKLoMWeDtsqn7
# IwQcFxdSFC5uBIOAdlfA1FkqypZ1XRzB2RT4GxRKP+9+9gKo31N+/y9LrxGU4RD2
# 3uZtXfx589gtYOaC3/KVMXKcjHee3DeL+V3MjEA8bW7o5Va9pQl5tglBcnYViYwb
# JyvHR7Tsvc0vqC/uulCmbfJr02n8TsK0OtOT9Qt45pKKlG6hVjoG/6KFAD9tpw5w
# 9brPc+hfxlqzSkJPw/w+fn856TJNdC5yDdO+lIWpkHTy/HiyrTsKBS+W26DLkxgl
# Np8ZKTLzTN4UejCCBygwggUQoAMCAQICEzMAAAAVBT5uGY6TKdkAAAAAABUwDQYJ
# KoZIhvcNAQEMBQAwYzELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFU1pY3Jvc29mdCBD
# b3Jwb3JhdGlvbjE0MDIGA1UEAxMrTWljcm9zb2Z0IElEIFZlcmlmaWVkIENvZGUg
# U2lnbmluZyBQQ0EgMjAyMTAeFw0yNjAzMjYxODExMjhaFw0zMTAzMjYxODExMjha
# MFoxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# KzApBgNVBAMTIk1pY3Jvc29mdCBJRCBWZXJpZmllZCBDUyBFT0MgQ0EgMDMwggIi
# MA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDg9Ms9AqovDnMePvMOe+KybhCd
# 8+lokzYORlS3kBVXseecbyGwBcsenlm5bLtMGPjiIFLzBQF+ghlVV/U29q5GcdeE
# EBCHTTGhL2koIrLc4UrliMRcbv9mOMtR/l7/xAmv0Fx4BJHn1dHt37fvrBqXmKjK
# fGf5DpyO/+hnV7TEreMtS19iO+bjZ/9Hnpg3PCk0e7YSbRTFkx97FZwRWpC4s3Ne
# pRfRXQh/WMAj7JmsYeVZohi4TF5yW2JMrJZqwHcyzJZYtD2Hlno5ZEJkdiZcEaxH
# OobmwO06Z1J9c23ps9PGIhGaq1sKLEAz9Doc5rLkYWGteDrscKhAp2kIc/oYlH9I
# j6BkOqqgWINEkEtC8ZNG1Mak+h3o65aj0iQKmdxW7IZaHO5cuyoMi+KtYfXeIIg3
# sVIbS2EL8kUtsDGdEqNqAq/isqTi1jXqLe6iKp1ni1SPdvPW9G03CTsYF68b/yuI
# QRwbdoBCXemMNJCS0dorCRY4b2WAAy4ng7SANcEgrBgZf535+QfLU5hGzrKjIpbM
# abauWb5FKWUKkMsPcXFkXRWO4noKPm4KWlFypqOpbJ/KONVReIlxHQRegAOBzIhR
# B7gr9IDQ1sc2MgOgQ+xVGW4oq4HD0mfAiwiyLskZrkaQ7JoanYjBNcR9RS26YxAV
# bcBtLitFTzCIEg5ZdQIDAQABo4IB3DCCAdgwDgYDVR0PAQH/BAQDAgGGMBAGCSsG
# AQQBgjcVAQQDAgEAMB0GA1UdDgQWBBRrXqU0wwXFYkohWo6rc2Bi1KxjhTBUBgNV
# HSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcCARYzaHR0cDovL3d3dy5taWNyb3Nv
# ZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnkuaHRtMBkGCSsGAQQBgjcUAgQM
# HgoAUwB1AGIAQwBBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgwFoAU2UEp
# sA8PY2zvadf1zSmepEhqMOYwcAYDVR0fBGkwZzBloGOgYYZfaHR0cDovL3d3dy5t
# aWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSUQlMjBWZXJpZmll
# ZCUyMENvZGUlMjBTaWduaW5nJTIwUENBJTIwMjAyMS5jcmwwfQYIKwYBBQUHAQEE
# cTBvMG0GCCsGAQUFBzAChmFodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3Bz
# L2NlcnRzL01pY3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDb2RlJTIwU2lnbmlu
# ZyUyMFBDQSUyMDIwMjEuY3J0MA0GCSqGSIb3DQEBDAUAA4ICAQBdbiI8zwXLX8gl
# JEh/8Q22UMCUhWBO46Z9FPhwOR3mdlqRVLkYOon/MczUwrjDhx3X99SPH5PSflkG
# oTvnO9ZWHM5YFVYpO7NYuB+mfVSGAGZwiGOASWk0i2B7vn9nElJJmoiXxugfH5Yd
# BsrUgTt0AFNXkzmqTgk+S1Hxb1u/0HCqEHVZPk2A/6eJXYbtpRM5Fcz00jisUl9B
# RZgSebODV85bBzOveqyC3f0PnHCxRJNhMb8xP/sB/VI7pf2rheSV7zqUSv8vn/fI
# MblXeaVIlpqoq8SP9BJMjE/CoVXJxnkZQRM1Fa7kN9yztvReOhxSgPgpZx/Xl/jk
# wyEFVJTBfBp3sTgfIc/pmqv2ehtakL2AEj78EmOPQohxJT3wyX+P78GA25tLpAvz
# j3RMMHd8z18ZuuVi+60MAzGpOASH1L8Nlr3fZRZnQO+pyye2DCvYmHaIfdUgYJqn
# 7noxxGVv89+RaETh1tgCDvwNpFCSG7vl5A4ako+2fx409r9TWjXC7Oif1IQ5ZJzB
# 4Rf8GvBiHYjvMmHpledp1FGRLdSRFVpC3/OKpZY6avIqZp7+8pP/WQP903DdgrvA
# T6W4xPOBxXPa4tGksN3SuqJaiFYHSNyeBufn8iseujW4IbBSbHD4BPqbF3qZ+7nG
# 9d/d/G2/Lx4kH9cCmBfmsZdSkHmukDCCB54wggWGoAMCAQICEzMAAAAHh6M0o3ul
# jhwAAAAAAAcwDQYJKoZIhvcNAQEMBQAwdzELMAkGA1UEBhMCVVMxHjAcBgNVBAoT
# FU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjFIMEYGA1UEAxM/TWljcm9zb2Z0IElkZW50
# aXR5IFZlcmlmaWNhdGlvbiBSb290IENlcnRpZmljYXRlIEF1dGhvcml0eSAyMDIw
# MB4XDTIxMDQwMTIwMDUyMFoXDTM2MDQwMTIwMTUyMFowYzELMAkGA1UEBhMCVVMx
# HjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjE0MDIGA1UEAxMrTWljcm9z
# b2Z0IElEIFZlcmlmaWVkIENvZGUgU2lnbmluZyBQQ0EgMjAyMTCCAiIwDQYJKoZI
# hvcNAQEBBQADggIPADCCAgoCggIBALLwwK8ZiCji3VR6TElsaQhVCbRS/3pK+MHr
# JSj3Zxd3KU3rlfL3qrZilYKJNqztA9OQacr1AwoNcHbKBLbsQAhBnIB34zxf52bD
# pIO3NJlfIaTE/xrweLoQ71lzCHkD7A4As1Bs076Iu+mA6cQzsYYH/Cbl1icwQ6C6
# 5rU4V9NQhNUwgrx9rGQ//h890Q8JdjLLw0nV+ayQ2Fbkd242o9kH82RZsH3HEyqj
# AB5a8+Ae2nPIPc8sZU6ZE7iRrRZywRmrKDp5+TcmJX9MRff241UaOBs4NmHOyke8
# oU1TYrkxh+YeHgfWo5tTgkoSMoayqoDpHOLJs+qG8Tvh8SnifW2Jj3+ii11TS8/F
# GngEaNAWrbyfNrC69oKpRQXY9bGH6jn9NEJv9weFxhTwyvx9OJLXmRGbAUXN1U9n
# f4lXezky6Uh/cgjkVd6CGUAf0K+Jw+GE/5VpIVbcNr9rNE50Sbmy/4RTCEGvOq3G
# hjITbCa4crCzTTHgYYjHs1NbOc6brH+eKpWLtr+bGecy9CrwQyx7S/BfYJ+ozst7
# +yZtG2wR461uckFu0t+gCwLdN0A6cFtSRtR8bvxVFyWwTtgMMFRuBa3vmUOTnfKL
# sLefRaQcVTgRnzeLzdpt32cdYKp+dhr2ogc+qM6K4CBI5/j4VFyC4QFeUP2YAidL
# tvpXRRo3AgMBAAGjggI1MIICMTAOBgNVHQ8BAf8EBAMCAYYwEAYJKwYBBAGCNxUB
# BAMCAQAwHQYDVR0OBBYEFNlBKbAPD2Ns72nX9c0pnqRIajDmMFQGA1UdIARNMEsw
# SQYEVR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20v
# cGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wGQYJKwYBBAGCNxQCBAweCgBTAHUA
# YgBDAEEwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTIftJqhSobyhmYBAcn
# z1AQT2ioojCBhAYDVR0fBH0wezB5oHegdYZzaHR0cDovL3d3dy5taWNyb3NvZnQu
# Y29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJpZmljYXRp
# b24lMjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIwLmNybDCB
# wwYIKwYBBQUHAQEEgbYwgbMwgYEGCCsGAQUFBzAChnVodHRwOi8vd3d3Lm1pY3Jv
# c29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29mdCUyMElkZW50aXR5JTIwVmVy
# aWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRlJTIwQXV0aG9yaXR5JTIwMjAy
# MC5jcnQwLQYIKwYBBQUHMAGGIWh0dHA6Ly9vbmVvY3NwLm1pY3Jvc29mdC5jb20v
# b2NzcDANBgkqhkiG9w0BAQwFAAOCAgEAfyUqnv7Uq+rdZgrbVyNMul5skONbhls5
# fccPlmIbzi+OwVdPQ4H55v7VOInnmezQEeW4LqK0wja+fBznANbXLB0KrdMCbHQp
# bLvG6UA/Xv2pfpVIE1CRFfNF4XKO8XYEa3oW8oVH+KZHgIQRIwAbyFKQ9iyj4aOW
# eAzwk+f9E5StNp5T8FG7/VEURIVWArbAzPt9ThVN3w1fAZkF7+YU9kbq1bCR2YD+
# MtunSQ1Rft6XG7b4e0ejRA7mB2IoX5hNh3UEauY0byxNRG+fT2MCEhQl9g2i2fs6
# VOG19CNep7SquKaBjhWmirYyANb0RJSLWjinMLXNOAga10n8i9jqeprzSMU5ODmr
# MCJE12xS/NWShg/tuLjAsKP6SzYZ+1Ry358ZTFcx0FS/mx2vSoU8s8HRvy+rnXqy
# UJ9HBqS0DErVLjQwK8VtsBdekBmdTbQVoCgPCqr+PDPB3xajYnzevs7eidBsM71P
# INK2BoE2UfMwxCCX3mccFgx6UsQeRSdVVVNSyALQe6PT12418xon2iDGE81OGCre
# LzDcMAZnrUAx4XQLUz6ZTl65yPUiOh3k7Yww94lDf+8oG2oZmDh5O1Qe38E+M3vh
# KwmzIeoB1dVLlz4i3IpaDcR+iuGjH2TdaC1ZOmBXiCRKJLj4DT2uhJ04ji+tHD6n
# 58vhavFIrmcxghqRMIIajQIBATBxMFoxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVN
# aWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJRCBWZXJp
# ZmllZCBDUyBFT0MgQ0EgMDMCEzMADlCgHMDpGqhTOBMAAAAOUKAwDQYJYIZIAWUD
# BAIBBQCgXjAQBgorBgEEAYI3AgEMMQIwADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGC
# NwIBBDAvBgkqhkiG9w0BCQQxIgQgLQbYzaR61dg21hs/UxG/GFIt2/TKC2CGMHbz
# 7YutXPkwDQYJKoZIhvcNAQEBBQAEggGAhRMvE5y+K9OfU+YBh/u1nQGjC4cUotir
# cDAY6ht7x+TvcUJWnw5WSBroPBT1qkvt8wI8Vfw55ig1j+7A3iH25z3Puh47nIun
# KjLYn2zAl5AuD1bzpppwu7dAWpP2pbg9NkQLhLOPNNF942629QeyznI2sc5CH3jF
# rSYq23VLWsheA+PaeMkNj6Y7q22ISy0EOR41OLwQVLArAAtdMHX9oBDLfMPOqCDG
# v3xR7eTftpDHW6cy6cPQgmrTrvwyKPu/vgGgtXEmh8g6F65bOCFS+rEEN9MnYMfK
# FJjMoUqX1y0jWAIdk+JMcmgPwokeqr9OMCB+dZtS7jCmptjKgDt5e1yaI1rF6W4M
# vUyyACpBluHiwpPBOArU1s+O689xT9srnghri1RWhHjdVXyL9btcKwGXQiBVr12Q
# PG/rgCROHm1+g3wN54mgv6Ri5oTW84+yJ5UjUl/iz0XJJWSeVFDRJLzB4Fz2odJe
# pDqfH73BFQpgZeQMvsueHnw+5Y7/Ig5eoYIYETCCGA0GCisGAQQBgjcDAwExghf9
# MIIX+QYJKoZIhvcNAQcCoIIX6jCCF+YCAQMxDzANBglghkgBZQMEAgEFADCCAWIG
# CyqGSIb3DQEJEAEEoIIBUQSCAU0wggFJAgEBBgorBgEEAYRZCgMBMDEwDQYJYIZI
# AWUDBAIBBQAEIG/dkEA995dLD8VWE5R64g1oj8mqCNUoYGVIGyGFip/fAgZrKo+j
# A8MYEzIwMjYxMjIzMTAwNDU0LjMzNFowBIACAfSggeGkgd4wgdsxCzAJBgNVBAYT
# AlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1pY3Jvc29mdCBB
# bWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo3QTAw
# LTA1RTAtRDk0NzE1MDMGA1UEAxMsTWljcm9zb2Z0IFB1YmxpYyBSU0EgVGltZSBT
# dGFtcGluZyBBdXRob3JpdHmggg8hMIIHgjCCBWqgAwIBAgITMwAAAAXlzw//Zi7J
# hwAAAAAABTANBgkqhkiG9w0BAQwFADB3MQswCQYDVQQGEwJVUzEeMBwGA1UEChMV
# TWljcm9zb2Z0IENvcnBvcmF0aW9uMUgwRgYDVQQDEz9NaWNyb3NvZnQgSWRlbnRp
# dHkgVmVyaWZpY2F0aW9uIFJvb3QgQ2VydGlmaWNhdGUgQXV0aG9yaXR5IDIwMjAw
# HhcNMjAxMTE5MjAzMjMxWhcNMzUxMTE5MjA0MjMxWjBhMQswCQYDVQQGEwJVUzEe
# MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3Nv
# ZnQgUHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDCCAiIwDQYJKoZIhvcN
# AQEBBQADggIPADCCAgoCggIBAJ5851Jj/eDFnwV9Y7UGIqMcHtfnlzPREwW9ZUZH
# d5HBXXBvf7KrQ5cMSqFSHGqg2/qJhYqOQxwuEQXG8kB41wsDJP5d0zmLYKAY8Zxv
# 3lYkuLDsfMuIEqvGYOPURAH+Ybl4SJEESnt0MbPEoKdNihwM5xGv0rGofJ1qOYST
# Ncc55EbBT7uq3wx3mXhtVmtcCEr5ZKTkKKE1CxZvNPWdGWJUPC6e4uRfWHIhZcgC
# sJ+sozf5EeH5KrlFnxpjKKTavwfFP6XaGZGWUG8TZaiTogRoAlqcevbiqioUz1Yt
# 4FRK53P6ovnUfANjIgM9JDdJ4e0qiDRm5sOTiEQtBLGd9Vhd1MadxoGcHrRCsS5r
# O9yhv2fjJHrmlQ0EIXmp4DhDBieKUGR+eZ4CNE3ctW4uvSDQVeSp9h1SaPV8UWEf
# yTxgGjOsRpeexIveR1MPTVf7gt8hY64XNPO6iyUGsEgt8c2PxF87E+CO7A28TpjN
# q5eLiiunhKbq0XbjkNoU5JhtYUrlmAbpxRjb9tSreDdtACpm3rkpxp7AQndnI0Sh
# u/fk1/rE3oWsDqMX3jjv40e8KN5YsJBnczyWB4JyeeFMW3JBfdeAKhzohFe8U5w9
# WuvcP1E8cIxLoKSDzCCBOu0hWdjzKNu8Y5SwB1lt5dQhABYyzR3dxEO/T1K/BVF3
# rV69AgMBAAGjggIbMIICFzAOBgNVHQ8BAf8EBAMCAYYwEAYJKwYBBAGCNxUBBAMC
# AQAwHQYDVR0OBBYEFGtpKDo1L0hjQM972K9J6T7ZPdshMFQGA1UdIARNMEswSQYE
# VR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtp
# b3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wEwYDVR0lBAwwCgYIKwYBBQUHAwgwGQYJ
# KwYBBAGCNxQCBAweCgBTAHUAYgBDAEEwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSME
# GDAWgBTIftJqhSobyhmYBAcnz1AQT2ioojCBhAYDVR0fBH0wezB5oHegdYZzaHR0
# cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSWRl
# bnRpdHklMjBWZXJpZmljYXRpb24lMjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRo
# b3JpdHklMjAyMDIwLmNybDCBlAYIKwYBBQUHAQEEgYcwgYQwgYEGCCsGAQUFBzAC
# hnVodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29m
# dCUyMElkZW50aXR5JTIwVmVyaWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRl
# JTIwQXV0aG9yaXR5JTIwMjAyMC5jcnQwDQYJKoZIhvcNAQEMBQADggIBAF+Idsd+
# bbVaFXXnTHho+k7h2ESZJRWluLE0Oa/pO+4ge/XEizXvhs0Y7+KVYyb4nHlugBes
# nFqBGEdC2IWmtKMyS1OWIviwpnK3aL5JedwzbeBF7POyg6IGG/XhhJ3UqWeWTO+C
# zb1c2NP5zyEh89F72u9UIw+IfvM9lzDmc2O2END7MPnrcjWdQnrLn1Ntday7JSyr
# DvBdmgbNnCKNZPmhzoa8PccOiQljjTW6GePe5sGFuRHzdFt8y+bN2neF7Zu8hTO1
# I64XNGqst8S+w+RUdie8fXC1jKu3m9KGIqF4aldrYBamyh3g4nJPj/LR2CBaLyD+
# 2BuGZCVmoNR/dSpRCxlot0i79dKOChmoONqbMI8m04uLaEHAv4qwKHQ1vBzbV/nG
# 89LDKbRSSvijmwJwxRxLLpMQ/u4xXxFfR4f/gksSkbJp7oqLwliDm/h+w0aJ/U5c
# cnYhYb7vPKNMN+SZDWycU5ODIRfyoGl59BsXR/HpRGtiJquOYGmvA/pk5vC1lcnb
# eMrcWD/26ozePQ/TWfNXKBOmkFpvPE8CH+EeGGWzqTCjdAsno2jzTeNSxlx3glDG
# Jgcdz5D/AAxw9Sdgq/+rY7jjgs7X6fqPTXPmaCAJKVHAP19oEjJIBwD1LyHbaEgB
# xFCogYSOiUIr0Xqcr1nJfiWG2GwYe6ZoAF1bMIIHlzCCBX+gAwIBAgITMwAAAF3G
# OXhPQH0z/QAAAAAAXTANBgkqhkiG9w0BAQwFADBhMQswCQYDVQQGEwJVUzEeMBwG
# A1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQg
# UHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDAeFw0yNjA5MTcxODU3MjFa
# Fw0yNzA5MTQxODU3MjFaMIHbMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGlu
# Z3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBv
# cmF0aW9uMSUwIwYDVQQLExxNaWNyb3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScw
# JQYDVQQLEx5uU2hpZWxkIFRTUyBFU046N0EwMC0wNUUwLUQ5NDcxNTAzBgNVBAMT
# LE1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWUgU3RhbXBpbmcgQXV0aG9yaXR5MIIC
# IjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAnfeo3PEUD4ms6oOxxnr50+xX
# sYIC89uEGj2MMjXhwsmk31IRN7u7diRWxUr1PfVqZUQSwpJ0NlB4Np5ImpQ2wio7
# MbAEu7GT9fw2VlGJBdanG87gNKKRr91ipU6R+HS2vsmGSAkX1uKg/LAuUttZ9HMk
# 4IZPt2jyP/UsUxNB8MEsDb+1jVODSksDGZytN2ImF85UbZ84sAGzkIwapHjVjLIO
# cI07nfunp/8psYD+l4G6TTV+QI9KyBKpHGg945xF5Bju8jo7auPPnHvMSj2hzGfn
# ZKw8FlPqmAepuXClZRvpvtqHPLze6bgMLRIy9R/SGyb/T7723i9CavF5VxM11REB
# vBcNQtX1QvZ3zWqMPpk9u4sKgnacVVrB6V2+z1gl5PiaEbQ6k/7sii90m7buyp1n
# hPxtVaup3up25vs0kAOaOJPOnzG4uZCsB0NH8+EENAWCDP6PzxLnVmbKJwdydCRW
# 0Q8qL+SyIdJXMrKx85c4MTNr0hmnjmatRWP8lMij6edIYWPLxIWx5dJOYn4aVEmF
# 5GeFAoZRKxzPQw1jfUQnEA7xJ0+olpHbPfQbxi8k2BOLSlQzHR5vAa2q4X+X7KPg
# XV/PRIOYJnUuKSqmk0Sy2LEkfBrfZ9v35qpv5QYFH8DWGvShGglZsBuJMIXVLIyT
# 1siEJ89fYmAsMM39jM0CAwEAAaOCAcswggHHMB0GA1UdDgQWBBRD2wpdmU7wfh5W
# 7f3lqGjIf1rnuTAfBgNVHSMEGDAWgBRraSg6NS9IY0DPe9ivSek+2T3bITBsBgNV
# HR8EZTBjMGGgX6BdhltodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2Ny
# bC9NaWNyb3NvZnQlMjBQdWJsaWMlMjBSU0ElMjBUaW1lc3RhbXBpbmclMjBDQSUy
# MDIwMjAuY3JsMHkGCCsGAQUFBwEBBG0wazBpBggrBgEFBQcwAoZdaHR0cDovL3d3
# dy5taWNyb3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBQdWJsaWMl
# MjBSU0ElMjBUaW1lc3RhbXBpbmclMjBDQSUyMDIwMjAuY3J0MAwGA1UdEwEB/wQC
# MAAwFgYDVR0lAQH/BAwwCgYIKwYBBQUHAwgwDgYDVR0PAQH/BAQDAgeAMGYGA1Ud
# IARfMF0wUQYMKwYBBAGCN0yDfQEBMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cu
# bWljcm9zb2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTAIBgZngQwB
# BAIwDQYJKoZIhvcNAQEMBQADggIBAELIRPApwy7XbiTh4WhtQ6gKfJeKC1/pHJUN
# X+CMvvdgV8Feg7o4paA4m/pCs0+vNxB/LSQLrSzjZgJrhpRaATTi2ih2jaUcn12K
# axfa+BjVHMysfIYjGY9GhIlaZR1m+sPaktieppf8rIz/lX8+Wx7ozgaFEYnU076R
# 6tCbF3VxO5/BybUrXHMIMocNtQZ7eQtHcwE2wgotoGzmz0uU2gJiL7nWvl4fatCU
# ctOWBCYOH90rTvdUON0+VtABpas/mhXurQypBVWbITPirdcHiEqAe2KcUHMCeazB
# sUvhHfIsQ0KxHeIPADpYJkVRNMxBCighDoitsHLQX74/4cIk8xKPo6CQ5eY1AUIu
# WY6DiXQ4FmjVOg+gIEMieDyOQiukmMTdMc6YK3kYH/XbyxkSUKzs6Gr8HkkBZiU3
# syLke3CadevKdo/hFXSPZuLWWvV5hjo3ad8x4Pg3oWouH9vP+wmrrDzVKa/pnHRY
# RkCic+lJKCMc+4IFc8w9g5SCkoU+n4nCxgwCO68qPyacs1OGxlVq34wfwwdCILMR
# 7ctM5voCfP6r7G67X4PUfXW5DJwo6ZHed1zroRj4jIaxZ5L9INnuS9cValdwr+NY
# Im5nk5sQAJzBp7u6UbvyGbtWXYPNtx2Jvv8RNYTTzPqaFaJ2YzmaYOts5AbDvyRH
# 2vNhyZNKMYIHQzCCBz8CAQEweDBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWlj
# cm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lc3RhbXBpbmcgQ0EgMjAyMAITMwAAAF3GOXhPQH0z/QAAAAAAXTANBglg
# hkgBZQMEAgEFAKCCBJwwEQYLKoZIhvcNAQkQAg8xAgUAMBoGCSqGSIb3DQEJAzEN
# BgsqhkiG9w0BCRABBDAcBgkqhkiG9w0BCQUxDxcNMjYxMjIzMTAwNDU0WjAvBgkq
# hkiG9w0BCQQxIgQgLlApDX1uBXSgdqoxFWQMwWjNWnXohwp0pYULXiZXt2QwgbkG
# CyqGSIb3DQEJEAIvMYGpMIGmMIGjMIGgBCAtNWRLb+nz7kJioWWnRqK5hoUAQ15v
# 3MvrF73cxAJKXTB8MGWkYzBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9z
# b2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJTQSBU
# aW1lc3RhbXBpbmcgQ0EgMjAyMAITMwAAAF3GOXhPQH0z/QAAAAAAXTCCA14GCyqG
# SIb3DQEJEAISMYIDTTCCA0mhggNFMIIDQTCCAikCAQEwggEJoYHhpIHeMIHbMQsw
# CQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9u
# ZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSUwIwYDVQQLExxNaWNy
# b3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScwJQYDVQQLEx5uU2hpZWxkIFRTUyBF
# U046N0EwMC0wNUUwLUQ5NDcxNTAzBgNVBAMTLE1pY3Jvc29mdCBQdWJsaWMgUlNB
# IFRpbWUgU3RhbXBpbmcgQXV0aG9yaXR5oiMKAQEwBwYFKw4DAhoDFQC9p7q1tbGA
# zwdowGwPEcSazJaQ9aBnMGWkYzBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWlj
# cm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDANBgkqhkiG9w0BAQsFAAIFAO7VtuMwIhgP
# MjAyNjEyMjMwMjU2MzVaGA8yMDI2MTIyNDAyNTYzNVowdDA6BgorBgEEAYRZCgQB
# MSwwKjAKAgUA7tW24wIBADAHAgEAAgIOHTAHAgEAAgISWTAKAgUA7tcIYwIBADA2
# BgorBgEEAYRZCgQCMSgwJjAMBgorBgEEAYRZCgMCoAowCAIBAAIDB6EgoQowCAIB
# AAIDAYagMA0GCSqGSIb3DQEBCwUAA4IBAQAOYz1gD3dKBkIPaGZQ7yPpF42ytwHz
# bu2HEchfPZK1O41XQbEGSpDUfL48nF+Z4ERN8WmDGRLTUXu6hkE+PQlmPiX5o/yD
# UBCaVoGTsMwWYfee5yF1rd/kGkmmGiziTqexgaWbIxb/iEncTJG/FQI8V/Ey4jcN
# BfgfEvpyDO5P85bd0YEF97XdeIisMDahQSt8/njG/RV5SE74hK4rWtkTFsB8GD0c
# eHHbiB4ODsCXIlP6IKvczPMtAIHAxYOofM7hsCxCwc6itbbagxwaMFW89BuHpKEL
# PRnl7qD6O+tJxkBuG1TFAmsYmOp3Wq7mhjNl95gaE3hCarbHRwXswL/ZMA0GCSqG
# SIb3DQEBAQUABIICAJH8YiB68c2LA8KAfrlsMPHh6PxtERDm56adJB8n69ZnQnjI
# yANnqVL5CV5fle5aP3PuMAJzRTm7D6jbCLuM/WegG2EeTRXoF0wtdIzAL0J/sSgi
# 69k7YjNH7pF8bPOKpA4J1mbA7lgbchGfNGDHeZXIi4K9ClGUrgpjq5OIm8PA2F7y
# tLftKT/o81F2SuLZN6prqQ8P15xXEVJT6l1b25O2KLJF75w5J0llouhPgzJMx3Ma
# l4zQaojvNVtAt02wM2MR2FEWmW4NIB6+r+Jn06CzuD3N+c6OHcPNhRGP0XjOIXUN
# 5DfNPOr/bU+UNXYEpE40uF0qLAz20H2rGcTDuFmffg8A2LbMNbkA1q6Y2Mllg4Gz
# E29eL1YYRFiQmaEf0GwPQ7CmgeUw65bDkiiGaYJ4phmgZD3zJ8RK2ny7vuI1CXS7
# rfwII1OxkbigCJ+z13rc4wmLHJT7bIyXoxtnKwIO+uK3zwmg/7FHI6Z/WZOMpGlp
# wKoO6DbOLtFr0ypGvfJqPx7xaR/r0Pg0u6wA9AtvX7V19O49MkkZh0wR5tVgVgO0
# KGgzXw0GzxcUgKQ/9CYLD/QVvdzpeAvl8fHkb6aVI5cmWMhLiVunc92JaD0C4yR7
# SFGdiWg4QmhEbP+m+PFeUFdsumzdWEijjzjsoCaghe/R+X091EcmuNvedNNE
# SIG # End signature block

