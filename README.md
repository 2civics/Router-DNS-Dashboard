# Router DNS Dashboard

[![PowerShell Gallery](https://img.shields.io/powershellgallery/v/Router_DNSDashboard?label=PowerShell%20Gallery&color=0078D6&cacheSeconds=3600)](https://www.powershellgallery.com/packages/Router_DNSDashboard/)
[![GitHub Release](https://img.shields.io/github/v/release/2civics/Router-DNS-Dashboard?label=GitHub%20Release&color=2EA44F&cacheSeconds=3600)](https://github.com/2civics/Router-DNS-Dashboard/releases/latest)
[![PowerShell 5.1 | 7.x](https://img.shields.io/badge/PowerShell-5.1%20%7C%207.x-5391FE)](https://www.powershellgallery.com/packages/Router_DNSDashboard/)
[![Platform Windows](https://img.shields.io/badge/Platform-Windows%2010%20%7C%2011-0078D6)](https://github.com/2civics/Router-DNS-Dashboard)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

A Windows desktop dashboard (PowerShell + WPF) that connects to your router over SSH and gives you a live look at how well your DNS caching is actually working, where forwarded lookups go, how WireGuard clients reach router DNS, and what your firewall is doing on ports `53`, `853`, and `443`.

No agents to install on your router, no browser tabs, and no hardcoded personal IPs or keys in the script. On first launch it prompts you for your router's SSH details and saves them locally on your PC.

---

<img width="1216" height="783" alt="Screenshot 2026-12-13 135458" src="https://github.com/user-attachments/assets/4d689ad8-447f-43a0-9261-9c55e2750342" />

---

## What It Shows

* **Cache Efficiency & Traffic Split**
  * **Cache Hit Ratio** radial gauge with status indicator.
  * **Cached (Local) Hits**, **Forwarded Upstream Queries**, **Total Queries**, cache limits, insertions, evictions/expirations, and memory usage.
  * **DoT / DoH Blocked Packets** counter pulled from firewall drop/reject rules on ports `853` and `443`.
* **Upstreams & Cache Engine**
  * Lists upstream resolvers, query counts, percentage share, retries, failures, and detected roles (e.g., local encrypted proxies like `dnsproxy` on `127.0.0.1#5453`, AdGuard Home, Cloudflare, Quad9, Google DNS, or router connectivity probes).
  * Shows active port `53` / proxy listeners and effective resolver configuration directives.
* **WireGuard DNS Path**
  * Displays `wg show` peer status (active vs. idle, allowed IPs, latest handshake, transfer).
  * Checks whether your DNS resolver is bound on port `53` for WireGuard interfaces.
  * Lists WireGuard-related firewall/NAT rules with live packet/byte counters and active port-`53` flows (`conntrack` or `pf` states).
* **DNS Firewall Audit (53 / 853 / 443)**
  * Searchable table of all DNS-related firewall and NAT rules across `nftables`, `iptables`/`ip6tables`, or BSD `pf`.
* **Raw Router Snapshot**
  * Full raw output from the remote SSH probe for quick troubleshooting.
* **Built-In Quality-of-Life Features**
  * Auto-detects Windows **Dark / Light mode** with a manual toggle button.
  * Multi-router **Profile Manager** with an SSH key file browser.
  * Configurable **Auto-Refresh** (`Off`, `15s`, `30s`, `60s`).
  * **Copy** button that formats a clean plain-text summary report to your clipboard.
  * Terminates any in-flight `ssh.exe` process cleanly when you close the window.

---

## Supported Routers & Engines

The remote probe uses standard POSIX `sh` over SSH and automatically detects what the router is running:

| Platform / Firmware | DNS Engine | Firewall & NAT | Live Port-53 Flows | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **GL.iNet 4.x / OpenWrt <= 21.02** | `dnsmasq` | `iptables` / `ip6tables` | `/proc/net/nf_conntrack` | Works out of the box |
| **GL.iNet `op24` / OpenWrt 22.03 - 24.10+** | `dnsmasq` | `nftables` (`fw4`) | `/proc/net/nf_conntrack` | Automatically prefers `nft -a list ruleset` |
| **Asuswrt-Merlin / ASUS / DD-WRT / FreshTomato** | `dnsmasq` | `iptables` / `ip6tables` | `/proc/net/nf_conntrack` or `ip_conntrack` | Reads `/tmp/syslog.log` or `/var/log/messages` |
| **Ubiquiti UniFi OS / EdgeOS** | `dnsmasq` | `nftables` or `iptables` | `conntrack -L` or `/proc` | Enable `sudo -n` if not logging in as `root` |
| **OPNsense / pfSense (FreeBSD)** | `Unbound` | `pf` (`pfctl -vvsr` + `pfctl -vvsn`) | `pfctl -ss` | Uses `unbound-control` + `sockstat` (see notes below) |
| **AdGuard Home on `:53`** | `AdGuard Home` | `nftables` / `iptables` / `pf` | Conntrack / `pfctl` | Reads upstreams from `config.yaml` and `/control/stats` if unauthenticated |

### What Is Not Supported
* **MikroTik RouterOS** (no POSIX `sh` shell and no `dnsmasq`/`Unbound`-style cache hit counters).
* **Locked ISP / retail consumer routers** without root/admin SSH access.

---

## Requirements

* **Windows 10** or **Windows 11**
* **Windows PowerShell 5.1** or **PowerShell 7.x**
* **Windows OpenSSH Client (`ssh.exe`)** (built into Windows 10/11)
* **Key-based SSH access** configured on your router (the script uses `BatchMode=yes`, so password prompts are disabled)

---

## Installation & First Run

### Option 1: Install from the PowerShell Gallery

```powershell
Install-Script -Name Router_DNSDashboard -Scope CurrentUser
```

Then run it from any PowerShell terminal:

```powershell
Router_DNSDashboard
```

### Option 2: Download from GitHub

Download `Router_DNSDashboard.ps1` from the [v1.0.0 Release](https://github.com/2civics/Router-DNS-Dashboard/releases/latest) or clone the repository:

```powershell
git clone https://github.com/2civics/Router-DNS-Dashboard.git
cd Router-DNS-Dashboard
.\Router_DNSDashboard.ps1
```

## Installation (Windows Installer & Executable)

Download the latest Windows installer (`*-Setup-*.exe`) from the **[Latest Release](https://github.com/2civics/Router-DNS-Dashboard/releases/latest)** page.

- **Native `.exe` launcher:** Installs a standard Windows executable with Start Menu (and optional Desktop) shortcuts—no manual script execution required.
- **Automatic PowerShell 7.x setup:** Requires **PowerShell 7.x**. If it isn't installed on your PC, the installer will prompt to download and install it for you automatically (via `winget` or the official PowerShell GitHub release).
- **Open-source transparency:** The installer also places the original `.ps1` source script (along with `LICENSE` and `README.md`) inside the installation directory (`%LOCALAPPDATA%\Programs\<AppName>`), so you can inspect, audit, or run the script directly anytime.
---

### First-Time Setup

On your first launch, the **First-Time Setup** window opens automatically and asks for:
* **Profile Name** (e.g. `Home Router`, `Travel Brume`, `OPNsense Box`)
* **Router IP / Hostname**
* **SSH Port** (default `22`)
* **SSH Username** (`root`, `admin`, etc.)
* **Private Key Path** (click **Browse...** to pick your key, or leave blank if you use `ssh-agent` or `~/.ssh/config`)
* **`sudo -n` toggle** (for non-root SSH accounts that have passwordless `sudo`)

Profiles are stored per Windows user at:

```text
%APPDATA%\RouterDnsDashboard\profiles.json
```

---

## Command-Line Arguments

| Parameter | Description |
| :--- | :--- |
| `-ShowConsole` | Keeps the PowerShell console window visible behind the GUI for debugging. |

Example:

```powershell
.\Router_DNSDashboard.ps1 -ShowConsole
```

---

## Creating a Desktop Shortcut (Hidden Console Window)

When you run a WPF script from a normal shortcut, Windows briefly flashes (or leaves open) a terminal window unless launched hidden. You have two easy ways to create a clean one-click Desktop shortcut:

### Method 1: Using PowerShell Desktop Shortcut Creator (GUI)

If you don't want to mess with shortcut flags by hand, you can use my [**PowerShell Desktop Shortcut Creator**](https://github.com/2civics/PowerShell-Desktop-Shortcut-Creator) — a dark-mode GUI built specifically for creating `.lnk` desktop shortcuts with a hidden console window for PowerShell scripts.

1. Download or install **PowerShell Desktop Shortcut Creator** from https://github.com/2civics/PowerShell-Desktop-Shortcut-Creator.
2. Browse to `Router_DNSDashboard.ps1`:
   * **PowerShell 7 Gallery install location:** `%USERPROFILE%\Documents\PowerShell\Scripts\Router_DNSDashboard.ps1`
   * **PowerShell 5.1 Gallery install location:** `%USERPROFILE%\Documents\WindowsPowerShell\Scripts\Router_DNSDashboard.ps1`
   * **Manual GitHub download:** wherever you saved `Router_DNSDashboard.ps1`
3. Choose your PowerShell runtime (`powershell.exe` or `pwsh.exe`), enable the hidden console option, and create the shortcut on your Desktop.

### Method 2: Pure PowerShell Command

Run one of the snippets below in PowerShell to create a Desktop shortcut that launches cleanly with no visible console window.

**For Windows PowerShell 5.1 (`powershell.exe`):**

```powershell
# Adjust $ScriptPath if you saved the script somewhere else
$ScriptPath = "$env:USERPROFILE\Documents\WindowsPowerShell\Scripts\Router_DNSDashboard.ps1"
$ShortcutPath = "$env:USERPROFILE\Desktop\Router DNS Dashboard.lnk"

$WshShell = New-Object -ComObject WScript.Shell
$Shortcut = $WshShell.CreateShortcut($ShortcutPath)
$Shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$Shortcut.Arguments = "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`""
$Shortcut.WorkingDirectory = Split-Path -Path $ScriptPath -Parent
$Shortcut.WindowStyle = 7
$Shortcut.Description = "Router DNS Dashboard"
$Shortcut.Save()
```

**For PowerShell 7 (`pwsh.exe`):**

```powershell
# Adjust $ScriptPath if you saved the script somewhere else
$ScriptPath = "$env:USERPROFILE\Documents\PowerShell\Scripts\Router_DNSDashboard.ps1"
$ShortcutPath = "$env:USERPROFILE\Desktop\Router DNS Dashboard.lnk"

$WshShell = New-Object -ComObject WScript.Shell
$Shortcut = $WshShell.CreateShortcut($ShortcutPath)
$Shortcut.TargetPath = (Get-Command pwsh.exe).Source
$Shortcut.Arguments = "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`""
$Shortcut.WorkingDirectory = Split-Path -Path $ScriptPath -Parent
$Shortcut.WindowStyle = 7
$Shortcut.Description = "Router DNS Dashboard"
$Shortcut.Save()
```

*(Setting `$Shortcut.WindowStyle = 7` launches the host process minimized/hidden right from Explorer before `-WindowStyle Hidden` and the script's own console-hide call take over, preventing the brief console flash.)*

---

## Tips, Tricks & Troubleshooting

* **GL.iNet & OpenWrt Dropbear Key Location:**
  OpenWrt and GL.iNet use Dropbear for SSH, which looks for root's authorized keys in `/etc/dropbear/authorized_keys` — **not** `/root/.ssh/authorized_keys`. Make sure permissions are `chmod 700 /etc/dropbear` and `chmod 600 /etc/dropbear/authorized_keys`.
* **Passphrase-Protected SSH Keys:**
  Because SSH runs in `BatchMode=yes`, it will fail with `Permission denied` if your key has a passphrase that isn't loaded yet. Start the Windows OpenSSH Agent and add your key once:
  ```powershell
  Set-Service ssh-agent -StartupType Automatic
  Start-Service ssh-agent
  ssh-add "$env:USERPROFILE\.ssh\your_private_key"
  ```
* **GL.iNet AdGuard Home Users:**
  If *"AdGuard Home Handle Client Requests"* is enabled on GL.iNet, AdGuard Home answers port `53` directly instead of `dnsmasq`. The dashboard detects this automatically instead of showing bogus `0%` `dnsmasq` stats. If AdGuard's web UI has authentication enabled, `/control/stats` won't accept unauthenticated local requests, though configured upstreams from `config.yaml` are still displayed.
* **Unbound on pfSense / OPNsense:**
  Make sure **Enable Control** (`control-enable: yes`) is enabled in Unbound so `unbound-control stats_noreset` can return cache hit/miss counters.
* **pfSense Console Menu Caveat:**
  On OPNsense, `root` handles non-interactive `sh -s` directly. On pfSense, `root`/`admin` normally forces the interactive console menu even over non-interactive SSH. Create a dedicated pfSense user with `/bin/sh` as its shell and passwordless `sudo`, then check **`Run remote probe with 'sudo -n sh -s'`** in the profile settings.
* **Quick Firewall Audit Filters:**
  In the **DNS Firewall Audit (53 / 853 / 443)** tab, type `853` or `443` to verify DoT/DoH blocking rules, `wg` to isolate WireGuard DNS redirects, or `DROP` / `REJECT` to see what's actively catching rogue DNS traffic.
* **Resetting Your Profiles:**
  Delete `%APPDATA%\RouterDnsDashboard\profiles.json` and relaunch the app to trigger the First-Time Setup dialog again.

  ## Release Notes

### What's New in v1.0.5

- **Code signing:** Now signed with Microsoft Azure Artifact Signing (Authenticode).
- **No functional changes:** Same code and behavior as the previous version—this patch bump is strictly to ship the signed release.

## 1.0.3 - ASUS and multi-profile SSH connection fixes

- Fix a connection crash on ASUS routers (such as the ZenWiFi XT8) and Entware setups by using the router's built-in system shell
- Fix SSH login failures when using a router-specific private key file alongside other saved keys on Windows

## 1.0.2 - DNS Redirected (Port 53) counter

- Add DNS Redirected counter to track port 53 bypass attempts intercepted via NAT (iptables, nftables, and BSD pf)
- Include DNS Redirected count in the UI summary bar and copied clipboard report
- Switch bottom stat bar from UniformGrid to proportional Grid so Memory / Avg never clips at smaller widths

### 1.0.1 - Bug fixes and audit improvements

- Fix DoT/DoH blocked packet counter for OpenWrt fw3/fw4 jump/zone targets, nft/ipset DoH/DoT sets, and pf port lists
- Add Source and Destination IP columns (and search filtering + numeric Pkts sorting) to DNS Firewall Audit
- Fix AdGuard Home HTTP port detection, multi-instance dnsmasq SIGUSR1 log selection, and nftables parser edge cases
- Cancel in-flight SSH poll cleanly when switching or saving router profiles; save profiles as UTF-8

### v1.0.0 — Initial Release
* **Live DNS Cache Dashboard:** Radial Cache Hit Ratio gauge, local vs. forwarded query breakdown, insertions, evictions/expirations, memory stats, and DoT/DoH blocked packet counters.
* **Auto-Detection Across Router Platforms:** Automatically identifies OS/firmware, DNS engine, and firewall without manual configuration:
  * **Routers / OS:** GL.iNet (4.x & `op24`), OpenWrt (19.x–24.10+), Asuswrt-Merlin, DD-WRT, FreshTomato, UniFi OS / EdgeOS, OPNsense, and pfSense.
  * **DNS Engines:** `dnsmasq` (`SIGUSR1` stats via `logread`, `journalctl`, or syslog), `Unbound` (`unbound-control`), and `AdGuard Home` port-`53` detection.
  * **Firewalls & Flows:** `nftables` (`fw4`), `iptables` / `ip6tables` (`fw3`), and BSD `pf` (`pfctl`), plus live port-`53` flows (`nf_conntrack`, `conntrack -L`, or `pfctl -ss`).
* **WireGuard DNS Path Inspection:** Shows `wg show` peer status, verifies port-`53` listener bindings for WireGuard clients, and surfaces WireGuard DNS firewall/NAT packet counters.
* **Searchable DNS Firewall Audit & Raw Snapshot:** Filter firewall/NAT rules across ports `53`, `853`, and `443`, or inspect the full raw SSH probe output.
* **First-Time Setup & Profile Manager:** Prompts on first launch (no hardcoded router IPs or keys) and saves profiles per user to `%APPDATA%\RouterDnsDashboard\profiles.json` with an SSH key browser and optional `sudo -n` support.
* **Desktop Polish:** Auto-detects Windows Dark/Light mode with a live toggle, auto-refresh (`Off`, `15s`, `30s`, `60s`), clipboard summary export, `-ShowConsole` debug switch, and clean `ssh.exe` teardown on exit.

---

## License

Licensed under the [MIT License](LICENSE) — Copyright (c) 2026 Danny Wareham (`waresoft` / `2civics`).
