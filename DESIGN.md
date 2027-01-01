# Windows 11 macOS-Edition ISO Builder Kit: Technical Specification

**Status: LOCKED v1.0** (2026-12-28, Systems Architect)
**Project root (durable):** `/workspace/win11-macos-iso/`
**Kit archive:** `/workspace/win11-macos-iso/artifacts/win11-macos-iso-kit.zip`

---

## 0. Hard Constraints (apply to every file in the kit)

1. **Legit and $0 only.** The base is an official Microsoft Windows 11 x64 ISO that the user downloads from https://www.microsoft.com/software-download/windows11. The kit never bundles, downloads, or redistributes Windows itself. No pirated or pre-activated images. No KMS, HWID, MAS, or any other activation bypass. No paid software (MyDockFinder and similar are banned). No closed-source mystery binaries.
2. **Activation stays untouched.** `autounattend.xml` contains **no** `<ProductKey>`, no `SkipAutoActivation`, and nothing that touches licensing. Windows keeps its normal digital-license/activation flow.
3. **Windows Update and Windows Defender integrity invariant.** `autounattend.xml` and every debloat, post-install, setup, toggle, and uninstall script **must not** disable, strip, pause, or weaken:
   - **Windows Update:** `wuauserv`, `UsoSvc`, `WaaSMedicSvc`, `NoAutoUpdate`, `AUOptions`, `HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate`.
   - **Microsoft Defender / Windows Security:** `WinDefend`, `DisableAntiSpyware`, `DisableRealtimeMonitoring`, `Microsoft.SecHealthUI`, and tamper protection.
   - **SmartScreen:** `EnableSmartScreen`, `SmartScreenEnabled`.
   - **Windows Firewall:** `mpssvc`, `EnableFirewall=0`, `Set-NetFirewallProfile -Enabled False`.
   - **No Defender exclusions:** no `Add-MpPreference`, and no `ExclusionPath` / `ExclusionProcess` / `ExclusionExtension` keys.
   - The only firewall changes allowed are **narrow, named inbound rules** (`New-NetFirewallRule`), all limited to the **Private profile only**: OpenSSH TCP 22 (`OpenSSH-Server-In-TCP`, also narrowed to Private if the Windows OpenSSH capability install creates it during the kit's run; a rule that existed before the kit ran is left unchanged), LocalSend TCP+UDP 53317 scoped to `localsend_app.exe` (`Win11MacOS-LocalSend-TCP-53317`, `Win11MacOS-LocalSend-UDP-53317`), and, only when LAN mode is explicitly enabled, the agent-control port (`Win11MacOS-AgentControl-LAN`, TCP 8765). Firewall profiles are never disabled.
4. **No system-file patching.** Never modify `imageres.dll`, `shell32.dll`, or any other protected system file. Never break SFC or Windows Update. Icons and cursors are changed only through per-user registry overrides and files.
5. **Reversible.** Every change is snapshotted first, and one command reverts it.
6. **Supply chain.** Use official winget IDs or verified official GitHub release assets only, over HTTPS, with SHA-256 checks for anything downloaded outside winget.

---

## 1. Verification Record (checked live on 2026-12-28)

### 1.1 Linux box toolchain

| Tool | State at start | Now / how to get it | Used for |
|---|---|---|---|
| `python3` 3.13.5 (+ `lxml` 6.2.1) | installed | installed | XML validation, asset generation, agent-control tests |
| `uv` 0.13.8 | installed | installed | Creates the QA venv for pinned Python deps (pip is **not** installed system-wide) |
| `curl`, `git`, `unzip`, `sha256sum` | installed | installed | Downloads, checksums |
| `xorriso` 1.5.6 | missing | installed during design (apt) | Reading and inspecting ISOs, El Torito reports, ISO9660 level 3 fallback |
| `genisoimage` 1.1.11 | missing | installed during design (apt) | **Linux ISO repack with UDF** (see section 4) |
| `7z` (7-Zip 25.01) | missing | installed during design (apt `7zip`) | Extracting the source ISO, listing ISO contents |
| `xmllint` | missing | installed during design (apt `libxml2-utils`) | XML well-formedness |
| `zip` | missing | installed during design (apt) | Kit packaging |
| `shellcheck` 0.10.0 | missing | installed during design (apt) | Bash lint |
| `pwsh` | missing | not installed | PowerShell AST checks. QA falls back to a static check, or installs pwsh if available |
| `tkinter` | missing | not installed (`python3-tk`) | Not needed: HUD state logic is decoupled from tkinter |
| `bsdtar`, `mtools`, `qemu-system-x86_64`, `oscdimg` | missing | not needed on Linux | oscdimg is Windows-ADK only |

DevOps documents `sudo apt-get install -y xorriso genisoimage 7zip libxml2-utils zip shellcheck` as the prerequisite line. Scripts must fail with a clear message naming the missing tool.

### 1.2 Component verification (winget-pkgs manifests cloned from `microsoft/winget-pkgs`, plus GitHub release feeds)

| Component | Verified winget ID | Latest seen | Official source | License | Notes |
|---|---|---|---|---|---|
| Dock + top menu bar | `Seelen.SeelenUI` | 2.9.0 (2026-12-24) | https://github.com/eythaann/Seelen-UI | **AGPL-3.0** | Tauri app. Needs WebView2, which ships with Windows 11. Min OS 10.0.17763. Installers: MSIX or NSIS |
| Spotlight launcher (Alt+Space) | `Flow-Launcher.Flow-Launcher` | 2.1.4 | https://github.com/Flow-Launcher/Flow.Launcher | MIT | Default hotkey is `Alt + Space` (source: `Settings.cs`). User-scope install |
| Alternative launcher | `Microsoft.PowerToys` (PowerToys Run) | 0.103.3551 stable | https://github.com/microsoft/PowerToys | MIT | Run defaults to Alt+Space but is **disabled by default**. Command Palette defaults to Win+Alt+Space |
| Window tiling | `Microsoft.PowerToys` (FancyZones) | same | same | MIT | FancyZones is enabled by default in PowerToys |
| Live Text equivalent | `Microsoft.PowerToys` (Text Extractor) | same | same | MIT | Default activation is **Win+Shift+T** (Microsoft docs) |
| macOS cursors | none (GitHub release) | v2.0.1 (2024-05-05) | https://github.com/ful1e5/apple_cursor | GPL-3.0 | Assets `macOS-Windows.zip` (sha256 `64a2c74780908954a2ec497f67919709280ebb8ebdf3e3b9336bac071589c9de`) and `macOS-White-Windows.zip` (sha256 `241585cf0f2476fc89b1fc6f6a773e06749ae35cff55f6a0daed5722a3b1c794`). Each has Regular, Large, and Extra-Large folders with `install.inf` and `uninstall.bat` |
| Auto dark/light + dynamic wallpaper | **`ArminOsaj.AutoDarkMode`** | 11.1.1.1 | https://github.com/AutoDarkMode/Windows-Auto-Night-Mode | GPL-3.0 | **Correction:** the ID `Armin2208.WindowsAutoDarkMode` does **not** exist in winget-pkgs. Use `ArminOsaj.AutoDarkMode`. Config is `%APPDATA%\AutoDarkMode\config.yaml` (confirmed in source `AdmConfigBuilder.cs`), PascalCase YAML keys |
| Screenshot tool | `Flameshot.Flameshot` | 15.0.0 | https://github.com/flameshot-org/flameshot | GPL-3.0 | win64 MSI, machine scope. Config `%APPDATA%\flameshot\flameshot.ini` (Qt UserScope IniFormat, org/app `flameshot`). `startupLaunch` writes `HKCU\...\CurrentVersion\Run` |
| Instant file search | `voidtools.Everything` | 1.4.1.1032 | https://www.voidtools.com/ | MIT (winget manifest), freeware | Stable 1.4.x. Do not use `.Alpha` / `.Beta`. CLI switches `-install-service` and `-startup` are documented by voidtools |
| Python runtime | `Python.Python.3.12` | 3.12.10 | https://www.python.org/ | PSF-2.0 | **The single Python ID used across the whole spec** |
| Windows Terminal | `Microsoft.WindowsTerminal` | 1.25.3551.0 | Microsoft | MIT | |
| Git | `Git.Git` | 2.56.1.2 | https://gitforwindows.org/ | GPL-2.0 | |
| Node.js LTS | `OpenJS.NodeJS.LTS` | 26.15.1 | https://nodejs.org/ | MIT | |
| PowerShell 7 (optional) | `Microsoft.PowerShell` | 7.7.1.0 | Microsoft | MIT | Optional. Kit scripts target Windows PowerShell 5.1 |
| WebView2 (dependency only) | `Microsoft.EdgeWebView2Runtime` | 159.x | Microsoft | Proprietary (Microsoft) | Preinstalled on Windows 11. Only a repair fallback, never removed |
| OpenSSH Server | Windows capability `OpenSSH.Server~~~~0.0.1.0` | in-box | Microsoft | in-box | `Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0` |

**Config paths verified from source:**
- Seelen UI: `%APPDATA%\com.seelen.seelen-ui\settings.json`. The Tauri identifier is `com.seelen.seelen-ui`, and `app_data_dir` resolves to Roaming. Logs are in `%LOCALAPPDATA%\com.seelen.seelen-ui\logs\`. User themes go in `...\themes` and icon packs in `...\iconpacks`.
- Flow Launcher: `%APPDATA%\FlowLauncher\Settings\Settings.json`. The `Hotkey` default is `Alt + Space`. `StartFlowLauncherOnSystemStartup` defaults to `false`. Plugin settings live in `%APPDATA%\FlowLauncher\Settings\Plugins\<PluginAssemblyName or Name>\Settings.json`, so the Explorer plugin uses `...\Plugins\Flow.Launcher.Plugin.Explorer\Settings.json` (confirm the folder name after first launch).
- PowerToys: `%LOCALAPPDATA%\Microsoft\PowerToys\settings.json` (module enable map `enabled`), `%LOCALAPPDATA%\Microsoft\PowerToys\FancyZones\settings.json`, `custom-layouts.json`, and `applied-layouts.json`.
- Auto Dark Mode: `%APPDATA%\AutoDarkMode\config.yaml`.
- Flameshot: `%APPDATA%\flameshot\flameshot.ini`.

**Seelen UI behavior verified from source (v2.9.0):**
- The dock widget `@seelen/weg` is enabled by default. While it is enabled, Seelen hides the native Windows taskbar and restores it when the dock is disabled or Seelen exits. **The kit therefore does not need to edit `StuckRects3` to hide the taskbar.** It still snapshots `StuckRects3` for safety.
- The top toolbar `@seelen/fancy-toolbar` is enabled by default. The tiling window manager `@seelen/window-manager` is disabled by default and stays disabled, because FancyZones handles tiling.
- `season_events` defaults to `true`. On event dates Seelen temporarily replaces the active theme and wallpaper. **The kit sets `seasonEvents: false`** so the bundled wallpapers are not overridden.
- Seelen registers its own logon Scheduled Tasks (`Seelen UI Service`) for startup. Uninstalling Seelen removes them.

**Decision: minimal moving parts.** Seelen UI alone provides the macOS-style dock, the top menu bar, native-taskbar hiding, and dark/light theming. **Do not add YASB, Windhawk, or ExplorerPatcher.** Extra shell hooks would fight Seelen over the taskbar and add breakage risk on 24H2/25H2 updates.

### 1.3 Python packages for the Agent Control Layer (PyPI, latest on 2026-12-28)

| Package | Version | License | Requires |
|---|---|---|---|
| `fastapi` | 0.169.1 | MIT | >=3.11 |
| `uvicorn` | 0.58.0 | BSD-3-Clause | >=3.11 |
| `mcp` (official Python SDK, https://github.com/modelcontextprotocol/python-sdk) | 2.4.1 | MIT | >=3.11 |
| `pydantic` | 2.14.4 | MIT | >=3.10 |
| `mss` | 10.2.0 | MIT | >=3.9 |
| `Pillow` | 13.0.0 | MIT-CMU | >=3.11 |
| `pyautogui` | 0.9.54 | BSD | last release 2023; wrap behind backend |
| `pywinauto` | 0.6.9 | BSD-3-Clause | Windows only |
| `psutil` | 7.2.2 | BSD-3-Clause | |
| dev/test: `pytest` 9.2.0 (MIT), `httpx` 0.29.0 (BSD) | | | |

**MCP SDK v2 API note:** in `mcp` 2.x the high-level server class is `from mcp.server import MCPServer`. It replaces the older `FastMCP` import path. It supports `run(transport="stdio"|"sse"|"streamable-http")` and exposes `streamable_http_app()` / `sse_app()` Starlette apps that can be mounted inside FastAPI. It ships `TransportSecuritySettings` (DNS-rebinding Host/Origin protection) and a request body limit middleware. Backend pins `mcp==2.4.1` and codes against the v2 API.

### 1.4 ISO tooling findings (tested on this box)
- **xorriso 1.5.6 cannot write UDF.** Neither native nor mkisofs-emulation mode offers `-udf`. It does write ISO9660 level 3, and a test confirmed that a 4,509,925,376-byte `install.wim` survives (>4 GB, multi-extent). It produces a correct dual BIOS+UEFI El Torito catalog when the EFI image is given with `-e`.
- **genisoimage 1.1.11 with `-udf` writes a UDF bridge.** The image contained `BEA01` / `NSR02` / `TEA01` descriptors, and 7z reported `Type = Udf`. A dual-boot test produced El Torito image 1 = BIOS `/boot/etfsboot.com` and image 2 = UEFI `/efi/microsoft/boot/efisys.bin`. **Caveat:** with `-eltorito-platform efi` placed before the alt-boot image, genisoimage failed with "Invalid node - 'efi'". Omit that flag, because `-e` already marks the entry as EFI.
- **Conclusion:** on Linux the primary repacker is `genisoimage -udf` (UDF 1.02 bridge + ISO9660 L3, matching Microsoft media). `xorriso` is the fallback (ISO9660 L3, no UDF) and the inspection tool (`-report_el_torito`).

### 1.5 Unattended-setup findings
- **BypassNRO is gone.** Microsoft removed the `OOBE\BYPASSNRO` script during 2025, and later removed `ms-cxh:localonly`. **The kit does not rely on BypassNRO.** The local account is created declaratively by `autounattend.xml` (`UserAccounts/LocalAccounts` + `OOBE/HideOnlineAccountScreens=true`).
- `ProtectYourPC=3` turns off Express settings. It does not disable Defender services.
- `SetupComplete.cmd` (`%WINDIR%\Setup\Scripts\SetupComplete.cmd`) runs with **local system** permissions after Windows is installed. Microsoft notes it is disabled when OEM product keys are used (except Enterprise/Server), and it must never reboot. The kit therefore treats SetupComplete as **machine staging only** and puts a fallback trigger in FirstLogon.
- `FirstLogonCommands` run after logon, before the desktop appears, in the context of the logged-on user. They need an administrator account when UAC is enabled, which the kit's local account is.

---

## 2. Directory Layout

```
/workspace/win11-macos-iso/
├── DESIGN.md                         # this spec (LOCKED v1.0)
├── README.md                         # user guide: build, install, revert, agent-control usage, security advice
├── LICENSE-THIRD-PARTY.md            # licenses of bundled third-party assets (cursors GPL-3.0 notice, etc.)
├── checksums.sha256                  # SHA-256 of every kit file + pinned download hashes
├── iso-overlay/                      # merged into the extracted Windows ISO root
│   ├── autounattend.xml
│   └── sources/
│       └── $OEM$/
│           ├── $$/Setup/Scripts/SetupComplete.cmd          # -> %WINDIR%\Setup\Scripts\SetupComplete.cmd (SYSTEM)
│           └── $1/Win11MacOS/                              # -> C:\Win11MacOS\
│               ├── kit.json                                # kit version, theme default, feature flags (agent control)
│               ├── scripts/
│               │   ├── FirstLogon-Setup.ps1
│               │   ├── Apply-MacOSTheme.ps1
│               │   ├── Invoke-LightDebloat.ps1
│               │   ├── Switch-ThemeMode.ps1
│               │   ├── Install-AgentControl.ps1
│               │   ├── Toggle-AgentControl.ps1
│               │   ├── Enable-OpenSSH.ps1
│               │   ├── Start-BrowserDebug.ps1
│               │   ├── Uninstall-AgentControl.ps1
│               │   ├── Uninstall-MacOSTheme.ps1
│               │   └── lib/Common.psm1                     # logging, snapshot helpers, winget wrapper, PATH refresh
│               ├── assets/
│               │   ├── wallpapers/macos-wave-light.png, macos-wave-dark.png
│               │   ├── cursors/macOS-Windows.zip, macOS-White-Windows.zip  (vendored, or downloaded + hash-checked)
│               │   ├── icons/                              # user-level .ico overrides (original art)
│               │   ├── sounds/chime.wav, alert.wav, trash-empty.wav, shutter.wav
│               │   └── configs/
│               │       ├── seelen/settings.json
│               │       ├── launcher/Settings.json, explorer-plugin-Settings.json
│               │       ├── autodarkmode/config.yaml
│               │       ├── powertoys/settings.json
│               │       ├── powertoys/fancyzones/settings.json, custom-layouts.json
│               │       └── flameshot/flameshot.ini
│               └── agent-control/                          # -> C:\Win11MacOS\agent-control\
│                   ├── requirements.txt                    # pinned runtime deps
│                   ├── requirements-dev.txt                # pytest, httpx
│                   ├── config.default.json
│                   ├── agent_control/
│                   │   ├── __init__.py, __main__.py, app.py (FastAPI factory), mcp_server.py
│                   │   ├── auth.py, middleware.py (host/origin/body/rate), audit.py, config.py, state.py
│                   │   ├── notify.py, webhook.py (SSRF-safe), schemas.py
│                   │   └── backends/{__init__.py, protocol.py, windows.py, mock.py, crossfs.py}
│                   └── hud/
│                       ├── hud_state.py                    # pure state machine + metrics formatting (Linux-testable)
│                       ├── hud_client.py                   # polls /api/v1/status with bearer token
│                       └── hud_app.py                      # tkinter frameless pill (Windows GUI)
├── assets/                           # Frontend source copies; staged into iso-overlay by package-kit.sh
│   ├── wallpapers/  cursors/  icons/  sounds/
│   └── configs/{seelen,launcher,autodarkmode,powertoys/fancyzones,flameshot}/
├── scripts/
│   ├── build-iso.sh                  # Linux/WSL repack
│   ├── Build-Win11MacOSIso.ps1       # Windows repack (oscdimg)
│   ├── package-kit.sh                # stages assets, builds zip + checksums
│   ├── create-test-iso.sh            # synthetic Windows-11-shaped ISO fixture
│   └── generate-assets.py            # original wallpapers + sounds generator
├── tests/
│   ├── run-all.sh                    # runs the 5 passes + stress
│   ├── test-iso-builder.sh
│   ├── validate-xml.py
│   ├── validate-scripts.sh
│   ├── check-security-policy.py      # WU/Defender/SmartScreen/Firewall/activation/winget-pin policy scan
│   ├── validate-configs.py           # JSON/YAML/INI config validation
│   └── agent_control/                # pytest suites (unit, REST, MCP, auth, HUD, notify/approval, SSRF, stress)
└── artifacts/
    ├── win11-macos-iso-kit.zip
    └── win11-macos-iso-kit.zip.sha256
```

Never use top-level `dist/`, `build/`, `out/`, `coverage/`, or `target/`. Temporary extraction goes to `mktemp -d` (for example under `/tmp`) or `artifacts/work/`, and is deleted afterwards. Built ISOs go to `artifacts/`.

Runtime layout on the installed machine:
```
C:\Win11MacOS\
├── kit.json, scripts\, assets\
├── backup\state.json + *.reg exports + config file copies
├── logs\setupcomplete.log, first-logon.log, apply-theme.log, uninstall.log, agent-audit.jsonl
└── agent-control\ (venv\, agent_control\, hud\, config.json, secrets\token)
```

---

## 3. Verified $0 Open-Source / Official Component Stack

| Role | Tool | winget ID | Source | License | Config path |
|---|---|---|---|---|---|
| Dock + top menu bar + taskbar hiding + theming | Seelen UI 2.9.0 | `Seelen.SeelenUI` | github.com/eythaann/Seelen-UI | AGPL-3.0 | `%APPDATA%\com.seelen.seelen-ui\settings.json` |
| Spotlight launcher (Alt+Space) | Flow Launcher 2.1.4 | `Flow-Launcher.Flow-Launcher` | github.com/Flow-Launcher/Flow.Launcher | MIT | `%APPDATA%\FlowLauncher\Settings\Settings.json` |
| Instant file search in launcher | Everything 1.4.1.1032 | `voidtools.Everything` | voidtools.com | MIT / freeware | Everything service + Flow Explorer plugin settings |
| Window tiling (Rectangle/Magnet style) | PowerToys FancyZones | `Microsoft.PowerToys` | github.com/microsoft/PowerToys | MIT | `%LOCALAPPDATA%\Microsoft\PowerToys\FancyZones\` |
| Live Text equivalent | PowerToys Text Extractor (Win+Shift+T) | `Microsoft.PowerToys` | same | MIT | `%LOCALAPPDATA%\Microsoft\PowerToys\settings.json` |
| Auto dark/light + dynamic wallpaper | Auto Dark Mode 11.1.1.1 | `ArminOsaj.AutoDarkMode` | github.com/AutoDarkMode/Windows-Auto-Night-Mode | GPL-3.0 | `%APPDATA%\AutoDarkMode\config.yaml` |
| Screenshot + annotation (Print Screen) | Flameshot 15.0.0 | `Flameshot.Flameshot` | github.com/flameshot-org/flameshot | GPL-3.0 | `%APPDATA%\flameshot\flameshot.ini` |
| Cursors | macOS cursors v2.0.1 | n/a | github.com/ful1e5/apple_cursor releases | GPL-3.0 | `HKCU\Control Panel\Cursors` |
| Wallpapers | generated original 4K light/dark | n/a | `scripts/generate-assets.py` | kit-owned, original | `C:\Win11MacOS\assets\wallpapers\` |
| Sounds | generated original WAVs | n/a | `scripts/generate-assets.py` | kit-owned, original | `HKCU\AppEvents\Schemes` |
| Agent runtime | Python 3.12 | `Python.Python.3.12` | python.org | PSF-2.0 | `C:\Win11MacOS\agent-control\venv` |
| Agent-ready runtime | Windows Terminal | `Microsoft.WindowsTerminal` | Microsoft | MIT | |
| Agent-ready runtime | Git | `Git.Git` | gitforwindows.org | GPL-2.0 | |
| Agent-ready runtime | Node.js LTS | `OpenJS.NodeJS.LTS` | nodejs.org | MIT | |
| Remote shell | OpenSSH Server | capability `OpenSSH.Server~~~~0.0.1.0` | Microsoft | in-box | `%ProgramData%\ssh\sshd_config` |

**Install command contract (every winget call):**
```powershell
winget install --id <ID> --exact --accept-package-agreements --accept-source-agreements --silent --disable-interactivity
```
Pinned IDs: `Seelen.SeelenUI`, `Flow-Launcher.Flow-Launcher`, `Microsoft.PowerToys`, `ArminOsaj.AutoDarkMode`, `Flameshot.Flameshot`, `voidtools.Everything`, `Python.Python.3.12`, `Microsoft.WindowsTerminal`, `Git.Git`, `OpenJS.NodeJS.LTS`.

**PATH refresh** (same PowerShell session, right after installs):
```powershell
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
```

### 3.1 Rejected / Disallowed
- **MyDockFinder**: paid.
- **Any activation tool**: KMS, HWID/MAS, pre-activated ISOs, `SkipAutoActivation`.
- **System DLL patchers and theme patchers** that modify `imageres.dll` / `shell32.dll` or need signature bypasses.
- **ExplorerPatcher, StartAllBack, and Windhawk shell mods**: ExplorerPatcher and Windhawk hook Explorer and break across 24H2/25H2 updates. StartAllBack is paid. Seelen UI covers the need.
- **YASB**: not needed, since Seelen provides the top bar.
- **Apple copyrighted assets**: wallpapers, sounds, and icon art taken from macOS. All kit art and audio is original.
- **PowerToys as the primary launcher**: PowerToys Run is off by default and PowerToys is a heavier suite. It is still installed for FancyZones and Text Extractor, with PowerToys Run left disabled so it does not fight Flow Launcher for Alt+Space.

### 3.2 UX feature mapping
| Target UX | Implementation |
|---|---|
| Dock | Seelen `@seelen/weg`: `enabled: true`, `mode: "MinContent"`, `position: "Bottom"`, `hideMode: "OnOverlap"` |
| Top menu bar | Seelen `@seelen/fancy-toolbar`: `enabled: true`, `position: "Top"` |
| Stock taskbar hidden | Automatic while the Seelen dock is enabled. Uninstall removes/stops Seelen, which restores the taskbar |
| Spotlight Alt+Space | Flow Launcher `Hotkey: "Alt + Space"`. Flow registers a global hotkey, so the focused window's Alt+Space system menu does not open while Flow is running |
| Instant file search | Everything service + Flow Explorer plugin set to the Everything engine |
| Window tiling | PowerToys FancyZones layouts Halves / Thirds / Quadrants / Centered, Shift-drag, Win+Arrow override |
| Screenshot | Flameshot on Print Screen |
| Live Text | PowerToys Text Extractor, Win+Shift+T |
| Icons | User-level only: `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID\{CLSID}\DefaultIcon` for This PC / Recycle Bin / user folder desktop icons, `desktop.ini` folder icons in the user profile, and Seelen icon packs. No system DLL edits |
| Cursors | Copy the chosen `macOS-Regular-Windows` files to `C:\Win11MacOS\assets\cursors\macos\` and write the HKCU cursor values directly. **Do not run the vendor `install.inf`**, because it writes an `HKLM\...\RunOnce\Setup` entry and copies into `%WINDIR%\Cursors` |
| Dark/light | `kit.json: theme = "dark"|"light"` sets `AppsUseLightTheme` / `SystemUsesLightTheme`. Auto Dark Mode then switches theme and wallpaper on schedule |
| Sounds | Original `Win11MacOS` sound scheme |
| Light debloat | Allowlist only (see section 5.4) |

---

## 4. Bootable UEFI + BIOS ISO Repacking Contract

### 4.1 Pipeline (both platforms)
1. Validate the input: it must be a file, `sources/install.wim` or `sources/install.esd` must exist, and `boot/etfsboot.com` and `efi/microsoft/boot/efisys.bin` must exist. Optionally compare the SHA-256 against a user-supplied value.
   - v1.2: validate the optional build flags before extracting the ISO (see 4.5). `--drivers` / `-DriversPath` must name an existing folder with at least one `.inf` file. `--trim-editions` / `-TrimEditions` requires `--edition` / `-Edition`.
2. Extract to a temp dir: `7z x -y -o"$WORK" "$SRC_ISO"`. Alternative: `xorriso -osirrox on -indev "$SRC_ISO" -extract / "$WORK"`.
   - v1.2: if an edition was requested, resolve it against the extracted `sources/install.wim` or `sources/install.esd`. With trimming enabled, export the chosen image to a temporary file in the staged tree, verify it, and only then replace the staged image (see 4.5).
3. Merge the overlay: copy `iso-overlay/autounattend.xml` to `$WORK/autounattend.xml` and `iso-overlay/sources/$OEM$/` to `$WORK/sources/$OEM$/`. If the ISO already has `sources/$OEM$`, merge without deleting existing content.
   - v1.2: set the edition in the staged `$WORK/autounattend.xml` only (see 5.1). If a driver folder was given, copy its contents recursively to `$WORK/$WinPEDriver$/`, merging with any existing `$WinPEDriver$` folder without deleting its content.
4. Repack (see 4.2 / 4.3).
   - v1.2: no change to the repack command. A trimmed image that is still over 4 GB uses the same ISO9660 level 3 / UDF handling.
5. Verify: El Torito catalog has BIOS + UEFI entries, `autounattend.xml` and `sources/$OEM$/...` are present with matching checksums, and `sources/install.wim` size equals the source size.
   - v1.2: with trimming, the size compared is that of the verified trimmed image in the staged tree.
6. Write `<out>.sha256` and delete the temp dir (trap on EXIT).

### 4.2 Linux / WSL (primary: genisoimage with UDF)
```bash
genisoimage -o "$OUT_ISO" \
  -iso-level 3 -udf \
  -J -joliet-long -r \
  -V "WIN11_MACOS" \
  -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
  -eltorito-alt-boot -e efi/microsoft/boot/efisys.bin -no-emul-boot \
  "$WORK"
```
- Do **not** add `-eltorito-platform efi`. It broke the build in testing.
- `-udf` produces the UDF 1.02 bridge (`NSR02`) that Microsoft media uses.
- Optional: if `efi/microsoft/boot/efisys_noprompt.bin` exists, it can replace `efisys.bin` to skip "Press any key to boot from CD/DVD". The default keeps the stock prompt behavior of the source ISO.

**Fallback (xorriso, ISO9660 level 3, no UDF):**
```bash
xorriso -as mkisofs -o "$OUT_ISO" \
  -iso-level 3 -J -joliet-long -r -V "WIN11_MACOS" \
  -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
  -eltorito-alt-boot -e efi/microsoft/boot/efisys.bin -no-emul-boot \
  "$WORK"
```
Level 3 stores files over 4 GB as multiple extents, which was verified. Print a warning that the output has no UDF bridge. `build-iso.sh --repacker auto|genisoimage|xorriso` defaults to `auto` (genisoimage if present).

macOS hosts: genisoimage/xorriso via Homebrew, same flags as Linux. WSL uses the Linux path.

v1.2 optional dependency: wimlib (`wimlib-imagex`) is needed on Linux, WSL and macOS only for `--edition` and `--trim-editions`. Install it with `sudo apt-get install -y wimtools` (Debian/Ubuntu) or `brew install wimlib` (macOS). If either flag is used without wimlib, the bash builder stops and names the missing tool and the install command. Driver scanning and the unattend change also use python3.

### 4.3 Windows (oscdimg from the Windows ADK Deployment Tools)
```powershell
& oscdimg.exe -m -o -u2 -udfver102 -lWIN11_MACOS `
  "-bootdata:2#p0,e,b$Work\boot\etfsboot.com#pEF,e,b$Work\efi\microsoft\boot\efisys.bin" `
  "$Work" "$OutIso"
```
`-u2` gives UDF + ISO9660, `-udfver102` selects UDF 1.02, `-m` ignores the size limit, and `-o` deduplicates. `p0` is the BIOS platform and `pEF` is the EFI platform. Extraction on Windows uses `Mount-DiskImage` + copy, or 7-Zip if installed.

v1.2: Windows uses the built-in DISM module: `Get-WindowsImage` to read images and `Export-WindowsImage` to trim. `wimlib-imagex.exe` on `PATH` is an optional fallback for export. If wimlib is on `PATH`, image metadata and the detailed file list are read with wimlib; otherwise the DISM cmdlets are used.

### 4.4 Synthetic fixture and QA checks (Linux)
`scripts/create-test-iso.sh <fixture.iso>` builds a roughly 5-10 MB Windows-11-shaped ISO:
- `boot/etfsboot.com`: 4 KiB stub. `efi/microsoft/boot/efisys.bin`: 1,474,560-byte stub (1.44 MB).
- `sources/boot.wim` and `sources/install.wim`: dummy files. `--large` makes a sparse `install.wim` over 4 GB for the size test.
- `setup.exe`, `bootmgr`, `efi/boot/bootx64.efi`: small stubs.
- Built with the same genisoimage dual-boot + UDF command as 4.2.
- v1.2 `--multi-image`: uses wimlib to build a real 3-image `sources/install.wim` with images named `Windows 11 Home`, `Windows 11 Pro` and `Windows 11 Education`. Each image has distinct files and `EDITIONID` (`Core`, `Professional`, `Education`), `ARCH`, version and language metadata. `--multi-image --esd` writes the same images as a solid `sources/install.esd`. Neither option can be combined with `--large`, and `--esd` requires `--multi-image`. Without these options the fixture output is unchanged.

`tests/test-iso-builder.sh` then runs `build-iso.sh` on the fixture with the real `iso-overlay/` and asserts:
- (a) `xorriso -indev <out.iso> -report_el_torito plain` shows `El Torito boot img : 1 BIOS` pointing at `/boot/etfsboot.com` and `2 UEFI` pointing at `/efi/microsoft/boot/efisys.bin`.
- (b) UDF is present: the bytes contain `BEA01` and `NSR02`, or `7z l -slt` reports `Type = Udf`. ISO9660 level 3 is confirmed by a >4 GB `install.wim` keeping its exact size (`--large`).
- (c) `/autounattend.xml`, `/sources/$OEM$/$$/Setup/Scripts/SetupComplete.cmd`, and `/sources/$OEM$/$1/Win11MacOS/...` exist, and their SHA-256 matches the overlay source. Watch out for case and for `$` quoting in shell.
- (d) `xmllint --noout` passes on `autounattend.xml`, and the script syntax checks pass (see section 8).

A real boot test needs a VM on a Windows-capable host. That is out of scope for this Linux box (no QEMU), so it is listed as a manual acceptance step in the README.

### 4.5 v1.2 optional build flags (both platforms)
Both builders implement the same flags with the same defaults. All three are **off by default**, and a build without them produces the v1.1 output layout.

| Bash | PowerShell | Default | Purpose |
|---|---|---|---|
| `--drivers <dir>` | `-DriversPath <dir>` | off | Copy a driver folder to `$WinPEDriver$/` at the ISO root |
| `--edition <name\|index>` | `-Edition <name\|index>` | off | Preselect the Windows edition for Setup |
| `--trim-editions` | `-TrimEditions` | off | Keep only the chosen edition in the image |

- **Driver folder:** only used when the flag is given; `<kit>/drivers/` is not picked up automatically. The folder contents are copied recursively to `$WinPEDriver$/` at the ISO root, where Windows Setup loads drivers by itself. This is the only change. Drivers never modify `install.wim` or `boot.wim`: no offline DISM `/Add-Driver`, `Add-WindowsDriver` or wimlib update.
  - The build fails if the folder does not exist, is not a folder, or contains no `.inf` file (extension matched case-insensitively).
  - Files other than `.inf`, `.sys`, `.cat`, `.dll`, `.bin`, `.ini`, `.dat` and similar driver payloads (for example `.exe`, `.txt`, `.xml`, `.cab`, firmware files) produce a warning, and the build continues.
  - Symlinks that escape the folder (including directory links and junctions), broken symlinks, symlink loops, special files and `..` path components are rejected. Symlinks that stay inside the folder are copied as regular files.
  - The build logs the number of `.inf` files, the total file count and the total size. Bash quotes the `$WinPEDriver$` name and does not use `eval`.
- **Edition selection:** the value is matched against the image `NAME` in `sources/install.wim` or `sources/install.esd`: the whole name must match, ignoring case. A numeric value selects that image index. If there is no match, or several images match, the build fails; an unknown edition lists the available index/name pairs. Without trimming, the image file itself is unchanged. The edition is written to the staged unattend file as described in 5.1.
- **Single-edition trim:** opt-in, and an error without an edition. Only the chosen index is exported, unchanged. Bash uses `wimlib-imagex export` with the source compression type and chunk size (LZX for a standard WIM, XPRESS, or none). Windows uses `Export-WindowsImage`, with wimlib as a fallback.
  - An `install.esd` input stays `install.esd` and stays solid (LZMS). Windows exports it with recovery compression. Nothing is converted between WIM and ESD.
  - Verification: the exported file must contain exactly one image. Its image XML metadata must match the original index: `NAME`, `DESCRIPTION`, `EDITIONID`, version/build, `ARCH`, languages, `FILECOUNT`, `DIRCOUNT`, `TOTALBYTES` and the other `WINDOWS` fields. The full file list must also match, including attributes, sizes and content hashes (`wimlib-imagex dir --detailed`, or read-only mounting on Windows without wimlib).
  - Any mismatch fails the build. The log shows the chosen edition, the size before and after, and the bytes saved. The staged unattend file still selects the edition by its unchanged `/IMAGE/NAME`.
- **Reversibility:** all changes are made in the temporary staging tree. The original Microsoft ISO and the `iso-overlay/` templates are never modified. To revert, rebuild from the original ISO without these flags.

---

## 5. Unattended Setup Contract (`autounattend.xml` + `$OEM$`)

### 5.1 Passes
| Pass | Responsibility |
|---|---|
| `windowsPE` | `Microsoft-Windows-International-Core-WinPE` language/locale (parameterized, default `en-US`). Optional disk configuration is **off by default**, so the user picks the disk interactively and nothing is wiped automatically. `Microsoft-Windows-Setup/UserData/AcceptEula=true`. **No ProductKey.** |
| `specialize` | `ComputerName` optional (`*` or a fixed name). Nothing that touches WU, Defender, SmartScreen, Firewall, or activation |
| `oobeSystem` | `Microsoft-Windows-Shell-Setup`: `UserAccounts/LocalAccounts` creates one local administrator (name from a build parameter, default `User`; password empty by default for VM use, with the user prompted to set one later). `OOBE`: `HideOnlineAccountScreens=true`, `HideEULAPage=true`, `HideOEMRegistrationScreen=true`, `HideWirelessSetupInOOBE=false` (network is needed for winget), `ProtectYourPC=3`. `FirstLogonCommands` launch `FirstLogon-Setup.ps1` |

Skeleton (Backend finalizes; namespaces `urn:schemas-microsoft-com:unattend` and `...:wcm`):
```xml
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage>
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <UserData><AcceptEula>true</AcceptEula></UserData>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <UserAccounts><LocalAccounts>
        <LocalAccount wcm:action="add">
          <Name>User</Name><Group>Administrators</Group>
          <Password><Value></Value><PlainText>true</PlainText></Password>
        </LocalAccount>
      </LocalAccounts></UserAccounts>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\FirstLogon-Setup.ps1</CommandLine>
          <Description>Win11 macOS-Edition first logon setup</Description>
        </SynchronousCommand>
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
```
An empty local-account password is written as an empty `<Value>`. Backend confirms the exact encoding Windows expects on a VM run. Build parameters (`--username`, `--locale`, `--theme dark|light`, `--agent-control` / `--no-agent-control`) are substituted by the build scripts into a copy of the template, never by editing the source template in place.

**v1.2 edition selection (staged copy only).** When `--edition` / `-Edition` is given, the bash builder (Python ElementTree) or the PowerShell builder (`[xml]`) adds the following to `$WORK/autounattend.xml`, under the `windowsPE` pass, in the `Microsoft-Windows-Setup` component. `iso-overlay/autounattend.xml` is never edited. The unattend namespace (`urn:schemas-microsoft-com:unattend`) and the `wcm` attributes are preserved. If `ImageInstall` already exists, its `MetaData` is replaced with this single entry.

```xml
<ImageInstall>
  <OSImage>
    <InstallFrom>
      <MetaData wcm:action="add">
        <Key>/IMAGE/NAME</Key>
        <Value>Windows 11 Pro</Value>
      </MetaData>
    </InstallFrom>
    <WillShowUI>OnError</WillShowUI>
  </OSImage>
</ImageInstall>
```

- `Value` is the exact image `NAME` read from the WIM, also when the user gave a numeric index or enabled trimming.
- No `ProductKey`, `DiskConfiguration`, `InstallTo` or `InstallToAvailablePartition` is written. If the staged file already contains `ProductKey`, `DiskConfiguration`, `InstallTo`, `InstallToAvailablePartition`, or `WillShowUI=Never`, the build fails. Activation and disk selection therefore keep their normal behavior: the user still picks the disk.
- Sources: Microsoft documents `/IMAGE/NAME` in [MetaData](https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-setup-imageinstall-osimage-installfrom-metadata). [InstallTo](https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-setup-imageinstall-osimage-installto) says a disk must be specified for unattended installations. [WillShowUI](https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-setup-imageinstall-osimage-willshowui) gives `OnError` as the default.

### 5.2 SetupComplete.cmd vs FirstLogon
**`SetupComplete.cmd` (SYSTEM):**
- Creates `C:\Win11MacOS\logs\` and writes `setupcomplete.log`.
- Verifies that `C:\Win11MacOS\scripts` and `assets` were staged by `$OEM$\$1`. If not, logs an error.
- Writes `C:\Win11MacOS\state\staged.flag`.
- Runs **machine-level** safe debloat only (`Remove-AppxProvisionedPackage` for the allowlist in 5.4), so new users also get the clean image.
- Does **not** run winget, does not touch HKCU, does not start GUI apps, and **never reboots**.
- Reason: SYSTEM has no interactive desktop, no user profile, and no reliable App Installer/winget registration at that point.

**`FirstLogonCommands` -> `FirstLogon-Setup.ps1` (interactive user, elevated admin):**
- Starts `Start-Transcript` to `C:\Win11MacOS\logs\first-logon.log`.
- If `staged.flag` is missing, runs the machine-staging steps itself (fallback for the OEM-key caveat).
- Waits for network and winget: retries `winget --version` up to 30 times, 10 s apart. If App Installer is missing, tries `Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe`.
- Installs the pinned packages in this order: runtimes (`Microsoft.WindowsTerminal`, `Git.Git`, `Python.Python.3.12`, `OpenJS.NodeJS.LTS`), then UX (`Seelen.SeelenUI`, `Flow-Launcher.Flow-Launcher`, `Microsoft.PowerToys`, `ArminOsaj.AutoDarkMode`, `Flameshot.Flameshot`, `voidtools.Everything`). It refreshes PATH after installs and records each installed ID in `backup\state.json` under `installedByKit` (only packages that were **not** already installed).
- Configures Everything: `Everything.exe -install-service` (needs admin, which FirstLogon has), then starts `Everything.exe -startup`.
- Calls `Apply-MacOSTheme.ps1 -Theme <kit.json theme>`.
- If `kit.json.agentControl.enabled = true` (default **true** for this edition, switchable at build time with `--no-agent-control`), calls `Install-AgentControl.ps1` and `Enable-OpenSSH.ps1`. Both are idempotent.
- Creates Desktop and Start Menu shortcuts: "Switch Theme Mode", "Toggle Agent Control", and "Uninstall macOS Theme".
- Is idempotent: a `first-logon.done` marker prevents re-running, and `-Force` overrides it.

### 5.3 Theme application (`Apply-MacOSTheme.ps1`)
Order: **snapshot -> debloat (user scope) -> stage assets -> apply**.
1. Snapshot (5.5).
2. Copy wallpapers, cursors, icons, and sounds to `C:\Win11MacOS\assets\`.
3. Stop Seelen, Flow, PowerToys, Auto Dark Mode, and Flameshot if running. Write configs:
   - Seelen `settings.json`: dock and toolbar enabled, window manager disabled, `seasonEvents: false`.
   - Flow `Settings.json`: `Hotkey = "Alt + Space"`, `StartFlowLauncherOnSystemStartup = true`, theme `Win11Light` or a dark theme matching the mode.
   - Flow Explorer plugin `Settings.json`: `IndexSearchEngine = "Everything"` and `PathEnumerationEngine = "Everything"`. The plugin bundles the Everything SDK and talks to the running Everything instance. (Flow's default engine is Windows Index, so this change is required.)
   - PowerToys `settings.json`: `enabled.FancyZones = true`, `enabled.TextExtractor = true`, `enabled.PowerToys Run = false`.
   - FancyZones `settings.json` and `custom-layouts.json`.
   - Auto Dark Mode `config.yaml`.
   - Flameshot `flameshot.ini` with `startupLaunch=true`.
4. Registry: theme, wallpaper, cursors, icons, `PrintScreenKeyForSnippingEnabled=0`, and the sound scheme.
5. Restart Explorer, then launch Seelen, Flow, PowerToys, Auto Dark Mode, and Flameshot.

**FancyZones layouts** (`custom-layouts.json` root `custom-zone-sets`, each entry `uuid`, `name`, `type`, `info`):
- **Halves**: grid, 1 row x 2 columns, `columns-percentage [5000,5000]`.
- **Thirds**: grid, 1 x 3, `[3333,3334,3333]`.
- **Quadrants**: grid, 2 x 2.
- **Centered**: `canvas` type with one zone around 60% x 70%, centered.
- Percentages are in 1/10000 units. UUIDs are fixed constants in the kit.
- `settings.json`: `fancyzones_shiftDrag = true` and `fancyzones_overrideSnapHotkeys = true`, so Win+Arrow moves between zones.
- `applied-layouts.json` is keyed by monitor device IDs, which differ per machine. The kit does **not** ship it. The user picks a layout once in the FancyZones editor (Win+Shift+`), and the README explains this. Backend may optionally generate it at runtime from enumerated monitors.

**Auto Dark Mode config** (PascalCase keys):
```yaml
AutoThemeSwitchingEnabled: true
AppsSwitch:
  Enabled: true
SystemSwitch:
  Enabled: true
Location:
  Enabled: false        # true = real sunrise/sunset via Windows location; needs location permission
Sunrise: "07:00"
Sunset: "20:00"
WallpaperSwitch:
  Enabled: true
  Component:
    TypeLight: Global
    TypeDark: Global
    Position: Fill
    GlobalWallpaper:
      Light: C:\Win11MacOS\assets\wallpapers\macos-wave-light.png
      Dark: C:\Win11MacOS\assets\wallpapers\macos-wave-dark.png
```
With `Location.Enabled: false`, the switch uses the fixed `Sunrise` / `Sunset` times. Setting it to `true` gives real sunrise/sunset but depends on Windows location permission. Frontend validates the exact YAML shape against Auto Dark Mode 11.x on a VM. `Switch-ThemeMode.ps1 -Mode dark|light|auto` provides manual override: manual modes postpone or disable auto switching through the ADM config, and `auto` re-enables it.

**Flameshot:** `flameshot.ini` sets `startupLaunch=true`, `savePath=<User>\Desktop` (resolved at apply time), and `savePathFixed=false`. Flameshot's Windows build checks `HKCU\Control Panel\Keyboard\PrintScreenKeyForSnippingEnabled` and offers to disable the Snipping Tool binding. The kit sets it to `0` up front, so Print Screen reaches Flameshot.

**Sound scheme:** copy WAVs to `C:\Win11MacOS\assets\sounds\`. Create `HKCU\AppEvents\Schemes\Names\Win11MacOS` (default value "Win11 macOS"). Set `HKCU\AppEvents\Schemes\Apps\.Default\<Event>\Win11MacOS` default value to the WAV path: `SystemNotification` -> `chime.wav`, `SystemAsterisk` -> `chime.wav`, `SystemExclamation` -> `alert.wav`, `EmptyRecycleBin` -> `trash-empty.wav`, `SystemDefault` -> `chime.wav`. Set the `HKCU\AppEvents\Schemes` default value to `Win11MacOS`. Sounds are synthesized by `scripts/generate-assets.py` (pure Python `wave` + `math`): soft sine chime with exponential decay, a gentle two-tone alert, filtered-noise whoosh, and a short click shutter. All are 44.1 kHz 16-bit PCM, under 1.5 s.

### 5.4 Light debloat allowlist
Remove (current user + provisioned), only if present:
`Clipchamp.Clipchamp`, `Microsoft.BingNews`, `Microsoft.BingWeather`, `Microsoft.MicrosoftSolitaireCollection`, `MicrosoftTeams` (consumer), `MSTeams`, `Microsoft.GetHelp`, `Microsoft.Getstarted`, `Microsoft.MicrosoftOfficeHub`, `Microsoft.People`, `Microsoft.WindowsFeedbackHub`, `Microsoft.WindowsMaps`, `Microsoft.ZuneMusic`, `Microsoft.ZuneVideo`, `Microsoft.PowerAutomateDesktop`, `Microsoft.Todos`, `Microsoft.549981C3F5F10` (Cortana).

**Never remove:** `Microsoft.WindowsStore`, `Microsoft.StorePurchaseApp`, `Microsoft.DesktopAppInstaller`, `Microsoft.WindowsTerminal`, `Microsoft.WindowsNotepad`, `Microsoft.ScreenSketch`, `Microsoft.SecHealthUI`, `Microsoft.Paint`, `Microsoft.WindowsCalculator`, `Microsoft.Windows.Photos`, `Microsoft.MicrosoftEdge.Stable`, WebView2 runtime, and anything matching `*VCLibs*`, `*UI.Xaml*`, `*WindowsAppRuntime*`, `*NET.Native*`.

The code enforces this as an allowlist intersected with a hard denylist. Every removal is logged, and removed package names go into `state.json`. Removed Store apps can be reinstalled from the Store. The uninstaller attempts re-registration from provisioned content where possible and otherwise lists what to reinstall. Debloat never touches Windows Update, Defender, SmartScreen, or Firewall (section 0.3).

### 5.5 Backup / restore contract
Before the first change, `Apply-MacOSTheme.ps1` writes `C:\Win11MacOS\backup\state.json` (schema version, timestamp, user SID) plus `reg export` files. If `state.json` already exists, it is **not** overwritten, which keeps the snapshot idempotent.

| Item | Captured |
|---|---|
| Taskbar | `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StuckRects3`, `HKCU\...\Explorer\Advanced` values `TaskbarAl`, `TaskbarDa`, `TaskbarMn`, `ShowTaskViewButton`, `TaskbarSd`, `SearchboxTaskbarMode` |
| Theme | `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`: `AppsUseLightTheme`, `SystemUsesLightTheme`, `ColorPrevalence` |
| Wallpaper | `HKCU\Control Panel\Desktop`: `WallPaper`, `WallpaperStyle`, `TileWallpaper`, and the TranscodedWallpaper path |
| Cursors | `HKCU\Control Panel\Cursors`: default value (scheme) plus all cursor values (`Arrow, Help, AppStarting, Wait, Crosshair, IBeam, NWPen, No, SizeNS, SizeWE, SizeNWSE, SizeNESW, SizeAll, UpArrow, Hand, Pin, Person`) and any others present |
| Desktop icons | `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel` and `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID\*` / `HKCU\Software\Classes\CLSID\*` overrides touched by the kit |
| Screenshot key | `HKCU\Control Panel\Keyboard\PrintScreenKeyForSnippingEnabled` (value or "absent") |
| Sounds | `HKCU\AppEvents\Schemes` default value (prior scheme name) |
| Startup | `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` values added by the kit (Flow, Flameshot, Auto Dark Mode) |
| Config files | Copies of pre-existing Seelen, Flow, PowerToys, FancyZones (`settings.json`, `custom-layouts.json`, `applied-layouts.json`), Auto Dark Mode, and Flameshot configs, or a "did not exist" marker |
| Packages | `winget list` snapshot, `installedByKit` list, removed Appx list |
| Agent/SSH | Whether OpenSSH Server was already installed, prior `sshd` start type, prior `sshd_config` copy, pre-existing firewall rules |

### 5.6 Uninstall (`Uninstall-MacOSTheme.ps1`)
One command, run elevated:
1. Call `Uninstall-AgentControl.ps1` unless `-KeepAgentControl` is given. `-RemoveAgentControl` is accepted as an explicit alias.
2. Stop Seelen UI (this restores the native taskbar), Flow Launcher, PowerToys, Auto Dark Mode, Flameshot, and the HUD.
3. Remove kit-created startup entries and shortcuts.
4. Uninstall kit-installed winget packages (`installedByKit`), including Auto Dark Mode, Flameshot, and Everything if the kit installed them. Flags: `-KeepPowerToys`, `-KeepAllApps`.
5. Restore registry values from `backup\*.reg` / `state.json`, including taskbar, theme, wallpaper, cursors, icons, and `PrintScreenKeyForSnippingEnabled`. Restore the prior sound scheme and delete the `Win11MacOS` scheme keys. Restore config files, or delete kit-written ones that did not exist before.
6. Restart `explorer.exe`. Leave `C:\Win11MacOS\backup` and `C:\Win11MacOS\state` in place unless `-Purge` is given. Logs are kept; `Uninstall-AgentControl.ps1 -PurgeLogs` deletes them.
7. Result: stock Windows 11 appearance. The script is idempotent and safe to run twice.

---

## 5a. v1.1 Desktop Additions

Implemented in `scripts/lib/Extras.psm1`. Before changing anything, the kit snapshots the affected files, registry values, and firewall rules into `backup/state.json` (`extras`) and `backup/extras/`. `Uninstall-MacOSTheme.ps1` restores them and removes kit-installed apps (`installedByKit`) unless `-KeepAllApps` or, for PowerToys, `-KeepPowerToys` is used. Config paths below are relative to `assets/configs/` unless noted.

| Feature | Config source | Snapshot and uninstall | Security constraints |
|---|---|---|---|
| Cmd shortcuts (opt-in, off by default) | `powertoys/keyboardmanager/cmd-shortcuts.json`; `Toggle-CmdShortcuts.ps1 -Enable \| -Disable \| -Status` | Snapshots the Keyboard Manager `default.json` and the PowerToys Keyboard Manager setting. Disable and uninstall remove only the kit's remaps | Adds only 12 left-Alt remaps and leaves Alt+Tab unchanged. Never restores the whole file over the user's own remaps; user remaps win on conflicts |
| Hot corners | `C:\Win11MacOS\hotcorners\config.json` (shipped default); `Toggle-HotCorners.ps1` | Records that the kit created the logon task **Win11MacOS Hot Corners**. Uninstall stops the helper and removes that task, leaving the user's `config.json` edits alone | Invalid config values fall back to disabled. Current-user, limited-run-level logon task. Ignored while a mouse button is held or a fullscreen app is focused |
| Ditto | `ditto/ditto-settings.json`, `ditto/ditto.reg` | Snapshots `HKCU\Software\Ditto` values and the `HKCU` Run value; restores both | Max 500 clips, 10 MB per clip, 30-day expiry. Excludes 10 password managers: KeePass, KeePassXC, 1Password, Bitwarden, Dashlane, LastPass, Proton Pass, NordPass, Enpass, Keeper. Browser-extension and some Store-app password managers are not covered; Ditto stores clips in plaintext |
| Mica For Everyone 2.x | `micaforeveryone/default.json` | Snapshots the packaged app's `LocalState\settings.json` and the `HKCU` Run value; restores both | Uses Mica For Everyone 2.x; 23 process exclusions. No system-file patching |
| ImageGlass | `imageglass/igconfig.json`; extension list in `Set-XImageGlass` | Snapshots the `HKCU` ImageGlass registration and ImageGlass 10 config; restores them | Registers ImageGlass for the current user under `HKCU` only. Never runs `--ig-set-default-viewer` and never touches `UserChoice`; the user picks ImageGlass in Settings > Default apps, which the kit opens |
| LocalSend | `Set-XLocalSendFirewall` in `Extras.psm1` | Records the two kit-owned firewall rules; uninstall removes those rules | Inbound TCP+UDP 53317, only `localsend_app.exe`, Private profile only |
| Natural scrolling | `Set-XNaturalScrolling` in `Extras.psm1` | Snapshots each `FlipFlopWheel` value and the precision touchpad `ScrollDirection`; restores exact original values or removes values the kit created | Applies to mice and precision touchpads. Does not change ownership of registry keys |
| PowerToys Awake | `powertoys/settings.json` (`Awake: true`) | Snapshots and restores the PowerToys settings | Enables the module only; the user chooses when to keep the PC awake. Does not change power plans |

---

## 6. AI Agent OS Control Layer (opt-in, preconfigured)

### 6.1 Placement and runtime
- Installed under `C:\Win11MacOS\agent-control\` by `Install-AgentControl.ps1` during FirstLogon: `Python.Python.3.12`, then `py -3.12 -m venv venv` (or `python -m venv`), then `venv\Scripts\python -m pip install -r requirements.txt` with **exact `==` pins**.
- **Scheduled Tasks, interactive session, not a Windows Service:**
  - `Win11MacOS Agent Control`: trigger at logon of the installing user, principal that user with **RunLevel HighestAvailable**, `LogonType Interactive`, action `venv\Scripts\pythonw.exe -m agent_control`.
  - `Win11MacOS Agent HUD`: same principal, launches `pythonw.exe -m hud.hud_app`.
  - **Why not a Session 0 service:** services run in Session 0, which is isolated from the interactive desktop. From Session 0 the process cannot capture the user's desktop, cannot inject mouse or keyboard input (`SendInput` targets the caller's session), and cannot drive UI Automation against the user's windows. An interactive logon task runs inside the user's session, where those APIs work. HighestAvailable gives elevation for admin operations without a UAC prompt at each call.

### 6.2 Network and auth hardening
- Default bind `127.0.0.1:8765`. LAN binding (`0.0.0.0` or a specific interface) only when `config.json: lan_enabled = true`, set via `Toggle-AgentControl.ps1 -EnableLan`. That adds one named firewall rule `Win11MacOS-AgentControl-LAN` (TCP 8765, Private profile only). `-LocalhostOnly` removes it.
- **Bearer token:** `secrets.token_bytes(32)` (256-bit), stored base64url in `C:\Win11MacOS\agent-control\secrets\token`. Created at install, never hardcoded, never logged. ACL via `icacls <file> /inheritance:r /grant:r "<USER>:(R)" "SYSTEM:(F)"`, with the directory locked the same way. Compared with `hmac.compare_digest`. Missing or invalid token -> `401 Unauthorized` with `WWW-Authenticate: Bearer`.
- **Host header validation:** allow only `127.0.0.1:<port>` and `localhost:<port>`. In LAN mode, also allow only the configured interface IP/hostname allowlist. Anything else -> `403` (DNS-rebinding defense).
- **Origin check:** any request with an `Origin` header that is not same-origin loopback -> `403`. Never emit `Access-Control-Allow-Origin: *`, and send no CORS headers by default.
- **Body cap:** default 2 MB (configurable) -> `413 Payload Too Large`.
- **Rate limiting:** sliding window per client. Default 120 req/min for normal endpoints and 20 req/min for heavy ones (shell, screenshots, approval) -> `429 Too Many Requests` with `Retry-After`.
- **Audit log:** every action goes to `C:\Win11MacOS\logs\agent-audit.jsonl` through `RotatingFileHandler` (10 MB, `backupCount=5`). Fields: `ts` (UTC ISO-8601), `request_id`, `client_ip`, `endpoint` or `mcp_tool`, `args` (sanitized), `status` / `exit_code`, `duration_ms`. Redact `Authorization`, tokens, passwords, private keys, and any key matching `(?i)(token|secret|password|passwd|authorization|api[_-]?key|private[_-]?key)`.
- **Input validation:** non-shell endpoints never invoke a shell. They use structured Python/Win32 APIs or `subprocess.run(argv, shell=False)`. Only `/api/v1/shell/exec` / `shell_exec` runs PowerShell or CMD, with an explicit `shell: "powershell"|"cmd"` enum. Registry access is limited to hives `HKCU` and `HKLM`. Paths reject NUL bytes and are normalized. Reads and searches are size-bounded.
- **Timeouts:** per-command default 30 s, max 300 s. On timeout the whole process tree is killed (`taskkill /T /F /PID` on Windows, process group on POSIX).

### 6.3 Platform backend abstraction (Linux testability)
```python
class BackendProtocol(Protocol):
    def shell_exec(self, shell: str, command: str, elevated: bool, timeout: float) -> ExecResult: ...
    def screenshot(self, window_id: str | None) -> bytes: ...          # PNG
    def mouse(self, action: str, **kw) -> None: ...
    def keyboard(self, action: str, **kw) -> None: ...
    def windows(self, action: str, **kw) -> Any: ...                  # list/focus/resize
    def uia_tree(self, window_id: str, depth: int) -> dict: ...
    def uia_invoke(self, element_id: str, action: str) -> Any: ...
    def processes(self, action: str, **kw) -> Any: ...
    def services(self, action: str, **kw) -> Any: ...
    def registry(self, action: str, **kw) -> Any: ...
    def notify(self, title: str, message: str, level: str, sound: bool) -> None: ...
    def request_approval(self, title: str, message: str, action_summary: str, timeout: float) -> str: ...
    def metrics(self) -> dict: ...                                    # psutil; works cross-platform
```
- `WindowsBackend` uses mss, Pillow, pyautogui/SendInput, pywinauto, psutil, and WinRT toasts. GUI libraries are imported lazily, so importing the package on Linux never fails.
- `MockBackend` is deterministic and records calls. It is used for auth, protocol, pause/kill, notify/approval, and stress tests.
- `CrossPlatformFSBackend` implements real filesystem and process operations with psutil on Linux, for realistic FS tests.
- Selection: `AGENT_CONTROL_BACKEND=auto|windows|mock|crossfs`. `auto` picks windows on `win32` and mock elsewhere.

### 6.4 REST API and MCP tools (same schemas, one service layer)
All endpoints require the bearer token. MCP is served at `/mcp` (Streamable HTTP, mounted from `MCPServer.streamable_http_app()`) and optionally over stdio (`python -m agent_control --stdio`) for local clients. Legacy SSE (`/sse`) is optional.

| Capability | REST | MCP tool | Mutating? |
|---|---|---|---|
| Status + metrics | `GET /api/v1/status` | `agent_status` | no |
| Pause / resume / kill | `POST /api/v1/control/pause`, `/resume`, `/kill` | `agent_pause`, `agent_resume`, `agent_kill` | control |
| Shell | `POST /api/v1/shell/exec` `{shell, command, elevated, timeout, cwd}` -> `{exit_code, stdout, stderr, timed_out}` | `shell_exec` | yes |
| Screenshot (desktop or window, PNG/base64) | `GET /api/v1/screen/capture?window_id=&format=png\|base64` | `screen_capture` | no |
| Mouse | `POST /api/v1/input/mouse` `{action: move\|click\|double_click\|right_click\|drag\|scroll, x, y, ...}` | `mouse_control` | yes |
| Keyboard | `POST /api/v1/input/keyboard` `{action: type\|hotkey\|press, text\|keys}` | `keyboard_control` | yes |
| Windows / UIA | `GET /api/v1/windows`, `POST /api/v1/windows/{focus\|resize\|move}`, `GET /api/v1/uia/tree`, `POST /api/v1/uia/invoke` | `window_list`, `window_focus`, `window_resize`, `uia_tree`, `uia_invoke` | list/tree no; others yes |
| Filesystem | `GET /api/v1/fs/read\|list\|search`, `PUT /api/v1/fs/write`, `DELETE /api/v1/fs/delete` | `fs_read`, `fs_list`, `fs_search`, `fs_write`, `fs_delete` | read/list/search no; write/delete yes |
| Processes / services | `GET /api/v1/processes`, `POST /api/v1/processes/{start\|kill}`, `GET /api/v1/services`, `POST /api/v1/services/{start\|stop}` | `process_list`, `process_start`, `process_kill`, `service_list`, `service_control` | lists no; others yes |
| Registry / settings | `GET /api/v1/registry/read`, `POST /api/v1/registry/write\|delete` | `registry_read`, `registry_write`, `registry_delete` | read no; others yes |
| Notification | `POST /api/v1/notify` | `agent_notify` | yes (shows UI) |
| Approval | `POST /api/v1/approval` | `agent_request_approval` | yes (shows UI) |

Elevated shell: the server already runs elevated (HighestAvailable). `elevated: true` is accepted only when the process token is elevated, otherwise it returns `403` with `elevation_unavailable`.

**`GET /api/v1/status` response:**
```json
{
  "state": "idle | connected | active | paused | stopped",
  "active_action": "shell_exec",
  "version": "1.0.0",
  "uptime_s": 1234,
  "connected_clients": 1,
  "lan_enabled": false,
  "pending_approvals": 0,
  "system_metrics": { "cpu_percent": 7.5, "ram_percent": 42.1, "net_up_kbps": 12.3, "net_down_kbps": 88.0 }
}
```
Network rates are computed from the delta of `psutil.net_io_counters()` between samples.

### 6.5 Pause, kill, and Live Agent HUD
- **Pause** (`POST /api/v1/control/pause`): all **mutating** REST endpoints and MCP tools fail closed with `423 Locked` and body `{"error": "agent_paused"}`. Still reachable while paused: `GET /api/v1/status`, read-only endpoints, `POST /api/v1/control/resume`, and `POST /api/v1/control/kill`.
- **Approval and notify while paused:** `/api/v1/approval` returns `423 agent_paused`. It never queues or auto-approves. `/api/v1/notify` is also blocked while paused (`423`), because it is a UI action.
- **Resume** returns to the previous running state.
- **Kill** (`POST /api/v1/control/kill`): cancels running tasks, terminates tracked subprocess trees, resolves pending approvals as `denied`, writes a `kill` audit event, responds `200 {"state":"stopped"}`, then triggers a graceful Uvicorn shutdown.
- **HUD** (`agent-control/hud/`): a tkinter frameless, always-on-top toolwindow pill (`overrideredirect(True)`, `-topmost`, and on Windows `WS_EX_TOOLWINDOW` via ctypes) placed at the top center. Zero extra runtimes: it uses the installed Python 3.12. It reads the ACL-locked token file and polls `GET /api/v1/status` on `127.0.0.1:8765` every 1-2 s. It shows a color dot and label: Idle (gray), Connected (blue), `Active: <action>` (green), Paused (amber), Stopped/unreachable (red). It also shows compact iStat-style meters from `system_metrics`: `CPU %`, `RAM %`, up `net_up_kbps`, down `net_down_kbps`. Buttons: Pause/Resume and Kill-Switch (Kill asks for confirmation).
- The HUD is launched by its own interactive Scheduled Task alongside the server task, and is stopped and removed by `Toggle-AgentControl.ps1 -Disable` and `Uninstall-AgentControl.ps1`.
- `hud_state.py` is pure Python with no tkinter import. It maps status JSON to `HudView{label, color, metrics_text, buttons}` and handles unreachable -> Stopped. It is unit-tested on Linux. `tkinter` is not installed on this box, which is another reason to keep the state logic decoupled. Windows Python 3.12 from python.org includes tkinter.

### 6.6 Notifications and approvals
- `POST /api/v1/notify` `{title (<=120 chars), message (<=1000 chars), level: info|success|warning|error, sound: bool=false}` -> `202 {"delivered": true, "request_id": ...}`. Windows toast via WinRT `Windows.UI.Notifications.ToastNotificationManager` (PowerShell/WinRT bridge or Python WinRT). Fallback is a small Tk toast. `sound=true` plays the kit's `chime.wav` (info/success) or `alert.wav` (warning/error).
- `POST /api/v1/approval` `{title, message, action_summary, timeout_seconds=60 (1..300)}` shows a modal Approve/Deny dialog in the interactive session. Response: `{"decision": "approved"|"denied"|"timeout", "decided_at": "<UTC ISO>", "request_id": "..."}`. **Timeout is fail-closed**: it returns `timeout` and never approves. If no interactive session is available, or the dialog cannot be shown, it returns `denied`. At most 3 approvals can be pending at once; more get `429`. Every decision is audited.

### 6.7 Optional webhook forwarding (SSRF-safe)
- `config.json: webhook_url = null` by default. When set, notify and approval results are forwarded as JSON.
- Validation, run on **every** dispatch:
  1. Scheme must be `https://`. Reject `http`, `file`, `ftp`, and others. Reject embedded credentials (`user:pass@`). Port must be 443 or an explicit port >= 1024.
  2. Resolve with `socket.getaddrinfo` **before** connecting. Check **every** resolved address with `ipaddress`. Reject loopback (`127.0.0.0/8`, `::1`), private (`10/8`, `172.16/12`, `192.168/16`), link-local / cloud metadata (`169.254/16`, `fe80::/10`), CGNAT (`100.64/10`), multicast, reserved, unspecified, IPv6 ULA (`fc00::/7`), and IPv4-mapped IPv6 (`::ffff:0:0/96`, unmapped and re-checked). The simplest robust rule is to require `is_global` and additionally reject the listed ranges.
  3. Connect to the validated IP (pin), and **disable redirects** (`follow_redirects=False`). Connect and read timeout is 5 s. The payload never contains the local bearer token. Failures are logged and never block the local response.

### 6.8 OpenSSH Server
`Enable-OpenSSH.ps1` (elevated FirstLogon):
- `Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0` if not installed.
- `Set-Service sshd -StartupType Automatic; Start-Service sshd`.
- Before installing, record in `backup\state.json` whether `OpenSSH-Server-In-TCP` exists (`openSsh.firewallRuleExisted`); later runs keep the first snapshot. If the rule is missing afterwards, create it for TCP 22 with `-Profile Private`. If installing the Windows OpenSSH capability created the rule during the kit's run, narrow it to Private. If the rule existed before the kit ran, leave it unchanged.
- Harden `%ProgramData%\ssh\sshd_config` (back up the original first): `PubkeyAuthentication yes`, `PasswordAuthentication no`, `PermitEmptyPasswords no`. Add `AllowUsers <installing user>`. Keep the default `Match Group administrators` -> `AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys` block, and document that admin users' keys go in `administrators_authorized_keys` with ACL restricted to Administrators + SYSTEM. Validate with `sshd -t` before restarting.
- The kit never generates or stores user SSH private keys. The user adds their own public key.

### 6.9 Toggle / kill-switch script
`Toggle-AgentControl.ps1` (Desktop + Start Menu shortcut):
- No args: prints status. `-Enable` / `-Disable`: enables or disables both Scheduled Tasks (server + HUD) and starts or stops them.
- `-EnableLan` / `-LocalhostOnly`: changes bind and the LAN firewall rule, then restarts the server.
- `-RotateToken`: generates a new 256-bit token, rewrites the file with the same ACL, and restarts the server. Old tokens stop working immediately.
- It never touches firewall profiles, only the kit's named rule.

### 6.10 Agent control uninstall
`Uninstall-AgentControl.ps1` (also called from `Uninstall-MacOSTheme.ps1`):
- Stops the server and HUD, and unregisters both Scheduled Tasks.
- Removes the shortcuts and the `Win11MacOS-AgentControl-LAN` rule.
- With `-DisableOpenSSH`, restores the prior `sshd` state and config. If OpenSSH was installed by the kit, it can be removed with `Remove-WindowsCapability`. Default leaves OpenSSH as it was before the kit unless the flag is given.
- Deletes `C:\Win11MacOS\agent-control\`, including token and config. Audit logs are kept unless `-PurgeLogs`.
- Python, Git, Node, and Terminal are removed only by the main uninstaller, and only if the kit installed them.

### 6.11 Browser debugging helper
`Start-BrowserDebug.ps1 -Browser edge|chrome` launches the browser with `--remote-debugging-port=9222 --remote-debugging-address=127.0.0.1` and a **separate** `--user-data-dir` under `C:\Win11MacOS\agent-control\browser-profile`. It is manual and opt-in, never auto-started.

### 6.12 README connection examples (DevOps writes these)
```bash
TOKEN=$(...)  # contents of C:\Win11MacOS\agent-control\secrets\token
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8765/api/v1/status
curl -s -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"shell":"powershell","command":"Get-Date","timeout":30}' http://127.0.0.1:8765/api/v1/shell/exec
ssh <user>@<vm-host>
```
MCP client config:
```json
{ "mcpServers": { "win11-macos-agent": { "type": "http", "url": "http://127.0.0.1:8765/mcp",
  "headers": { "Authorization": "Bearer <token>" } } } }
```
**Security recommendation:** this layer grants full control of the machine. Run full-control builds in a VM or on an isolated machine, keep the default localhost binding, and use the kill switch or pause when not in use.

---

## 7. Work Split and File Ownership

| Owner | Files (exclusive) | Must honor |
|---|---|---|
| **Backend Engineer** | `iso-overlay/autounattend.xml`, `SetupComplete.cmd`, `scripts/*.ps1` and `lib/Common.psm1` under `$1/Win11MacOS/scripts/` (`FirstLogon-Setup.ps1`, `Apply-MacOSTheme.ps1`, `Invoke-LightDebloat.ps1`, `Switch-ThemeMode.ps1`, `Install-AgentControl.ps1`, `Toggle-AgentControl.ps1`, `Enable-OpenSSH.ps1`, `Start-BrowserDebug.ps1`, `Uninstall-AgentControl.ps1`, `Uninstall-MacOSTheme.ps1`), all of `agent-control/agent_control/**` including `/api/v1/status`, `/control/{pause,resume,kill}`, `/notify`, `/approval`, webhook SSRF guard, backends, `requirements*.txt` | Exact pinned winget IDs and flags. `ArminOsaj.AutoDarkMode` install/uninstall hooks. Flameshot install, `PrintScreenKeyForSnippingEnabled` toggle + backup/restore. Everything service setup. FancyZones + Flameshot config staging. Sound scheme registration + restore. Snapshot-before-change. Idempotency. Integrity invariant (0.3). All hardening in 6.2 |
| **Frontend Engineer** | `assets/wallpapers/` (`macos-wave-light.png`, `macos-wave-dark.png`, 3840x2160, original), `assets/sounds/` (`chime.wav`, `alert.wav`, `trash-empty.wav`, `shutter.wav`), `scripts/generate-assets.py`, `assets/configs/seelen/`, `assets/configs/launcher/` (incl. Explorer plugin Everything config), `assets/configs/autodarkmode/config.yaml`, `assets/configs/powertoys/settings.json`, `assets/configs/powertoys/fancyzones/`, `assets/configs/flameshot/flameshot.ini`, `assets/cursors/` manifest (URLs + SHA-256), `assets/icons/`, `agent-control/hud/**` (HUD pill UI, CPU/RAM/network meters, `hud_state.py`) | Original art and audio only. Config schemas from sections 3 and 5.3. HUD logic decoupled from tkinter |
| **DevOps & Infra** | `scripts/build-iso.sh`, `scripts/Build-Win11MacOSIso.ps1`, `scripts/package-kit.sh`, `README.md`, `LICENSE-THIRD-PARTY.md`, `checksums.sha256`, `artifacts/win11-macos-iso-kit.zip` | genisoimage UDF primary / xorriso fallback (section 4). Prerequisite install line. README agent connection examples (REST, MCP, SSH) + VM recommendation. Stages `assets/` into `iso-overlay/.../assets/`. No secrets in the zip |
| **QA & Testing** | `scripts/create-test-iso.sh`, `tests/**` | 5 passes + stress (section 8), including policy scan, pinned winget check, config validation, agent security suite, HUD, notify/approval, SSRF |
| **Code Reviewer & Security** | Review only, no owned source | Audit checklist (section 9) |

Interfaces: Backend reads Frontend configs by relative path from `C:\Win11MacOS\assets\configs\...`. DevOps packaging fails if any required file is missing. QA consumes the built zip.

---

## 8. QA Plan: 5 Automated Passes + Stress Test

`tests/run-all.sh` runs each pass **5 times** and fails on any failure or nondeterministic result.

1. **XML validation:** `xmllint --noout iso-overlay/autounattend.xml` plus `tests/validate-xml.py` (lxml). Checks namespaces, passes present, local account exists, `HideOnlineAccountScreens=true`, FirstLogon command path, and **no** `ProductKey`.
2. **ISO repack E2E on the synthetic fixture:** section 4.4 (a)-(d), with both genisoimage and xorriso paths, plus the `--large` >4 GB case.
3. **Script lint/syntax:** `shellcheck` and `bash -n` on all `.sh`. PowerShell: `pwsh` AST parse if available, otherwise a static structural check (balanced braces, no forbidden patterns). `python -m py_compile` on all Python.
4. **Config and policy validation:** `tests/validate-configs.py` parses every JSON (Seelen, Flow, PowerToys, FancyZones `settings.json` / `custom-layouts.json`), the Auto Dark Mode YAML, and `flameshot.ini`. It checks FancyZones layout entries have `uuid`, `name`, `type`, `info`, and that `flameshot.ini` has `startupLaunch=true`. `tests/check-security-policy.py` scans **every** XML, PS1, PSM1, CMD, SH, and PY file and fails on:
   - Anything disabling or weakening Windows Update, Defender, SmartScreen, or the Firewall (patterns in 0.3, including `Set-Service wuauserv`, `Stop-Service WinDefend`, `Set-MpPreference -DisableRealtimeMonitoring`).
   - `Add-MpPreference` or Defender exclusion keys.
   - Activation bypass indicators (`kms`, `hwid`, `massgrave`, `SkipAutoActivation`, `ProductKey`).
   - Paid or unofficial download hosts (anything other than github.com official repos, python.org, voidtools.com, and Microsoft).
   - **Pinned winget check:** every `winget install` in `FirstLogon-Setup.ps1` uses `--id <ID> --exact --accept-package-agreements --accept-source-agreements --silent`, and the IDs include `Microsoft.WindowsTerminal`, `Git.Git`, `Python.Python.3.12`, `OpenJS.NodeJS.LTS`, `Seelen.SeelenUI`, `Flow-Launcher.Flow-Launcher`, `Microsoft.PowerToys`, `ArminOsaj.AutoDarkMode`, `Flameshot.Flameshot`, and `voidtools.Everything`. It fails if `Armin2208.WindowsAutoDarkMode` appears.
   - Backup/restore coverage: `PrintScreenKeyForSnippingEnabled`, `AppEvents\Schemes`, cursor values, sound scheme, and FancyZones config copies appear in both the snapshot and the restore code.
5. **Agent control functional + security suite** (pytest, MockBackend, on Linux; venv via `uv venv` + `uv pip install -r requirements.txt -r requirements-dev.txt`):
   - Auth: missing token -> 401, wrong token -> 401, correct -> 200, with `WWW-Authenticate: Bearer`.
   - Host: bad `Host` / DNS-rebinding -> 403. Origin: cross-origin `Origin` -> 403, and no `Access-Control-Allow-Origin: *` anywhere.
   - Malformed input -> 400/422. Oversized body -> 413. Rate limit -> 429 + `Retry-After`.
   - Non-shell endpoints never spawn a shell (MockBackend asserts no shell invocation). Invalid hive or NUL path -> 422.
   - Command timeout kills the process tree. Localhost binding: server binds loopback unless LAN is enabled.
   - Audit: JSONL fields present, rotation happens at the size cap, tokens and Authorization are redacted.
   - Status/control: `/status` schema including `system_metrics`. Pause -> mutating endpoints and MCP tools return `423 agent_paused`, while status/resume/kill stay reachable. Resume restores. Kill under load terminates subprocesses and shuts down cleanly.
   - MCP protocol: initialize, `tools/list` contains every tool in 6.4, `tools/call` parity with REST, auth enforced on `/mcp`.
   - Notify: valid levels accepted, invalid level -> 422. Approval: approved, denied, and **timeout -> `"timeout"`** (fail-closed). Approval while paused -> 423.
   - Webhook SSRF: blocked `http://`, `127.0.0.1`, `169.254.169.254`, `10.0.0.1`, `192.168.1.1`, `100.64.0.1`, `[::1]`, `[fe80::1]`, `[fc00::1]`, IPv4-mapped loopback, credentials in URL, and redirect-to-private (redirects disabled).
   - HUD: `hud_state.py` state transitions for Idle/Connected/Active/Paused/Stopped/unreachable, and CPU/RAM/network metrics formatting.
   - Zip package verification: archive contents, checksums, and no secrets or tokens inside.

**v1.2 drivers and edition tests.** These are standalone and are not registered in `tests/run-all.sh`.

- `tests/test-drivers-edition.sh` runs `build-iso.sh` on the `create-test-iso.sh --multi-image` fixture, and `Build-Win11MacOSIso.ps1` too when `pwsh` is available (`PATH` or `/tmp/pwsh/pwsh`). It checks:
  - the default build has no `$WinPEDriver$` and keeps the overlay `autounattend.xml` byte-identical;
  - drivers land in `$WinPEDriver$/`, and `install.wim` / `boot.wim` hashes are unchanged; a folder without `.inf`, a missing folder and escaping symlinks fail; unusual files warn;
  - an unknown edition fails and lists the available names; name and numeric index selection write the correct `/IMAGE/NAME` with no product key, and the result passes `tests/validate-xml.py` and `tests/check-security-policy.py`;
  - trimming without an edition fails; trimming leaves exactly one image matching the source index; the `--esd` fixture stays a solid `install.esd`;
  - the overlay `autounattend.xml` and the source ISO are unchanged, and a missing wimlib gives a clear message.
- `tests/check-builder-parity-v12.py` is a static check that the PowerShell `param()` block and the bash option parsing and usage text expose the same v1.2 flags, default to off, and share the same validation messages. `tests/test-drivers-edition.sh` runs it at the end; it can also run on its own.
- `WIN11MACOS_TEST_CORRUPT_TRIM=1` is a **test-only** hook in both builders, never set in a release build. It adds a file to the trimmed export before verification, and the test asserts that verification fails and no output ISO remains.

**Stress test** (`tests/agent_control/test_stress.py`): heavy concurrency (for example 50-200 parallel clients), rapid bursts, large payloads around and above the cap, malformed and random requests, command timeouts, pause/resume flapping, approval timeouts under load, and kill-switch activation under load. Pass criteria: zero crashes, zero auth bypasses (every unauthenticated request rejected), bounded memory and handle growth, no orphaned subprocesses, and clean shutdown.

Manual acceptance (Windows VM, not on this box): install from the ISO, check OOBE local account, dock/top bar/launcher/Everything search/tiling/screenshot/theme switching/sounds, agent control from an MCP client, HUD, SSH key login, and full uninstall back to stock.

---

## 9. Code Reviewer & Security Audit Checklist
- [ ] Integrity invariant: no file disables or weakens Windows Update, Defender, SmartScreen, or Firewall. No Defender exclusions. `check-security-policy.py` passes.
- [ ] No activation bypass, no product key, no paid software, no system DLL patching.
- [ ] All winget IDs match section 3 and are pinned with `--exact`. Auto Dark Mode uses `ArminOsaj.AutoDarkMode`.
- [ ] Downloads are HTTPS-only from version-pinned URLs in `scripts/download-pins.json` (no `releases/latest`), staged in locked `%ProgramData%\Win11MacOS\staging` (no inheritance; SYSTEM/Administrators write only; wiped in `finally`), with mandatory SHA-256 verification, Authenticode publisher checks (`Get-AuthenticodeSignature`), and a primary Trust Report (`C:\Win11MacOS\logs\trust-report.txt`, with an optional Desktop copy named `Win11MacOS Trust Report.txt`).
- [ ] Snapshot happens before any change. Uninstall restores every snapshotted item (5.5), is idempotent, and leaves stock Windows.
- [ ] Agent control: localhost default, Host and Origin checks, 256-bit token with ACL, constant-time compare, 401/403/413/423/429 behavior, audit redaction and rotation, no shell outside `shell_exec`, timeouts with tree kill.
- [ ] Pause fails closed (423) on mutating calls, notify, and approval. Kill cancels work and shuts down cleanly.
- [ ] Approval fails closed on timeout or UI failure. Webhook SSRF guard covers all listed ranges, pins and disables redirects, and never leaks the token.
- [ ] Scheduled tasks run interactively at `-RunLevel Limited` (non-elevated) for the installing user only. No Session 0 service. Token ACL grants only the user, Administrators, and SYSTEM (no inheritance, High integrity label). `shell_exec` and `service_control` are disabled by default; elevation, HKLM writes, and HTTP API self-approval are blocked.
- [ ] OpenSSH is key-only, with a hardened `sshd_config` and only narrow firewall rules.
- [ ] Bundled art, icons, and sounds are original. Third-party licenses are listed.
- [ ] v1.2 drivers and edition selection: `tests/test-drivers-edition.sh` and `tests/check-builder-parity-v12.py` pass, `WIN11MACOS_TEST_CORRUPT_TRIM` is unset for release builds, and the staged unattend file has no product key and no automatic disk configuration.

---

## 10. Open Items for Implementation
- Confirm on a Windows 11 24H2/25H2 VM: unattend empty-password encoding, Seelen settings key names for the shipped version, Auto Dark Mode YAML shape, and the Flow Explorer plugin settings folder name after first launch (the plugin writes defaults on first run, so the kit writes config after launching Flow once, or ships a complete file).
- `pwsh` is not on the Linux box. QA uses the static fallback unless pwsh is installed.
- Real ISO boot testing requires a VM host.
- v1.2 `--edition` / `-Edition`: QA must confirm in a real Windows 11 VM run that, with only `OSImage/InstallFrom/MetaData` and `WillShowUI=OnError`, Setup installs the selected edition and still shows the interactive disk picker without wiping any disk automatically. Also confirm that drivers from `$WinPEDriver$/` load.
