# Windows 11 macOS-Edition ISO + AI Agent OS Control Kit

> **Preview:** main currently carries a preview of v1.2. v1.2 is still being tested (the VM install CI is not yet passing), so expect rough edges.

This kit turns an **official Microsoft Windows 11 x64 ISO** into a bootable
`Win11-macOS-Edition.iso`. After setup, Windows gets a macOS-style desktop built only
from free, open-source, or official tools, plus an optional **AI Agent OS Control**
layer that lets AI agents drive the machine through a local REST API, MCP, or SSH.

The kit does **not** contain Windows. You download the Windows ISO yourself from
Microsoft. It does not bundle, download, or redistribute Windows, and it does not
activate Windows or bypass activation. Windows keeps its normal activation flow.

> **Windows Update, `sfc /scannow`, and Windows Defender stay 100% intact.**
> The kit never disables, pauses, or weakens Windows Update, Microsoft Defender,
> SmartScreen, or Windows Firewall, adds no Defender exclusions, and never patches
> system files such as `imageres.dll` or `shell32.dll`. Every change is snapshotted
> first and can be reverted with one command.

---

## Contents

1. [What you need](#1-what-you-need)
2. [Build the ISO](#2-build-the-iso)
3. [Install](#3-install)
4. [The $0 desktop stack](#4-the-0-desktop-stack)
   - [Additional desktop features](#additional-desktop-features)
5. [AI Agent OS Control layer](#5-ai-agent-os-control-layer)
6. [Revert to stock Windows](#6-revert-to-stock-windows)
7. [Package the kit](#7-package-the-kit)
8. [Troubleshooting](#8-troubleshooting)

---

## 1. What you need

- An official Windows 11 x64 ISO from
  <https://www.microsoft.com/software-download/windows11>.
- One build machine:
  - **Windows 10/11** with Windows PowerShell 5.1 or PowerShell 7+, and
    `oscdimg.exe` from the **Windows ADK Deployment Tools**
    (<https://learn.microsoft.com/windows-hardware/get-started/adk-install>).
    If `oscdimg.exe` is missing, the script falls back to `xorriso` or `genisoimage` on `PATH`.
  - **Linux, WSL, or macOS** with `genisoimage` (primary), `xorriso` (fallback and
    verification), and `7z` (extraction). `bsdtar` or `xorriso` can extract instead of `7z`.
    `wimlib` is optional and only needed for `--edition` / `--trim-editions`
    (`sudo apt-get install -y wimtools`, or `brew install wimlib` on macOS). On Windows,
    the built-in DISM cmdlets are used, with `wimlib-imagex.exe` as an optional fallback.

  ```bash
  # Debian / Ubuntu / WSL
  sudo apt-get install -y genisoimage xorriso 7zip zip shellcheck libxml2-utils
  # macOS (Homebrew)
  brew install cdrtools xorriso p7zip
  ```

- To write the ISO to USB: [Rufus](https://rufus.ie/) or [Ventoy](https://www.ventoy.net/).
  Or boot it directly in a VM (Hyper-V, VirtualBox, VMware).
- Internet access during first logon, so winget can install the apps.

Optional: check the kit archive before use.

```bash
(cd artifacts && sha256sum -c win11-macos-iso-kit.zip.sha256)
sha256sum -c checksums.sha256
```

---

## 2. Build the ISO

Unzip the kit and open a terminal in the kit folder.

### Windows (PowerShell)

```powershell
.\scripts\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso
```

Output: `artifacts\Win11-macOS-Edition.iso` and `artifacts\Win11-macOS-Edition.iso.sha256`.

| Parameter | Meaning |
|---|---|
| `-InputIso <path>` | Official Windows 11 x64 ISO (required) |
| `-OutputIso <path>` | Output path (default `artifacts\Win11-macOS-Edition.iso`) |
| `-OverlayDir <path>` | Overlay folder (default `iso-overlay`) |
| `-Engine auto\|oscdimg\|xorriso\|genisoimage` | Repacker (default `auto`: oscdimg, then xorriso, then genisoimage) |
| `-NoPrompt` | Use `efisys_noprompt.bin` so UEFI boot skips "Press any key to boot from CD or DVD" |
| `-Verify` | Verification always runs; this switch just makes it explicit |
| `-Sha256 <hex>` | Fail unless the source ISO has this SHA-256 |
| `-Username <name>` | Local account name (default `User`) |
| `-Locale <tag>` | Setup locale, for example `en-US` or `de-DE` |
| `-Theme dark\|light` | Default theme written to `kit.json` |
| `-AgentControl` / `-NoAgentControl` | Enable or disable the agent layer in `kit.json` |
| `-DriversPath <dir>` | Copy a driver folder to `$WinPEDriver$` at the ISO root (default off; see [v1.2](#v12-driver-folder-and-edition-selection)) |
| `-Edition <name\|index>` | Preselect an edition by image name or index (default off) |
| `-TrimEditions` | With `-Edition`: keep only that edition in `install.wim` / `install.esd` (default off) |

If script execution is blocked, start it with
`powershell -ExecutionPolicy Bypass -File .\scripts\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso`.

### Linux / WSL / macOS

```bash
./scripts/build-iso.sh --input ~/Downloads/Win11_x64.iso
```

Output: `artifacts/Win11-macOS-Edition.iso` and `artifacts/Win11-macOS-Edition.iso.sha256`.

| Option | Meaning |
|---|---|
| `-i, --input <path>` | Official Windows 11 x64 ISO (required) |
| `-o, --output <path>` | Output path (default `artifacts/Win11-macOS-Edition.iso`) |
| `--overlay <dir>` | Overlay folder (default `iso-overlay`) |
| `--engine auto\|genisoimage\|xorriso` | Repacker (default `auto`: genisoimage, then xorriso). `--repacker` is an alias |
| `--no-prompt` | Use `efisys_noprompt.bin` for the UEFI boot entry |
| `--verify` | Verification always runs after a build |
| `--verify-only --output <iso>` | Only verify an ISO that was already built |
| `--sha256 <hex>` | Fail unless the source ISO has this SHA-256 |
| `--username`, `--locale`, `--theme`, `--agent-control`, `--no-agent-control` | Same as the PowerShell parameters |
| `--drivers <dir>` | Copy a driver folder to `$WinPEDriver$` at the ISO root (default off; see [v1.2](#v12-driver-folder-and-edition-selection)) |
| `--edition <name\|index>` | Preselect an edition by image name or index (default off; needs `wimlib`) |
| `--trim-editions` | With `--edition`: keep only that edition in `install.wim` / `install.esd` (default off) |
| `-h, --help` | Show help |

### What the build does

1. Checks that the input has `sources/install.wim` or `sources/install.esd`,
   `boot/etfsboot.com`, and `efi/microsoft/boot/efisys.bin`.
2. Extracts the ISO to a temporary folder.
3. Copies `iso-overlay/autounattend.xml` to the ISO root and merges
   `iso-overlay/sources/$OEM$/` into `sources/$OEM$/`. Build parameters change only
   the temporary copy; the overlay templates are never edited.
4. Rebuilds a **UEFI + BIOS** bootable ISO:
   - Linux primary: `genisoimage -udf` (UDF 1.02 bridge + ISO9660 level 3, so
     `install.wim` files over 4 GB keep their full size).
   - Linux fallback: `xorriso` (ISO9660 level 3, no UDF bridge; a warning is printed).
   - Windows primary: `oscdimg -u2 -udfver102` with dual BIOS (`p0`) and UEFI (`pEF`) boot.
5. Verifies the result: El Torito BIOS + UEFI boot entries, `autounattend.xml` and
   every `$OEM$` file present with matching SHA-256, and `install.wim` size unchanged.
   A failed verification deletes the output.
6. Writes `<output>.sha256` and deletes the temporary folder.

### v1.2: driver folder and edition selection

Both features are **off by default**. A build without these flags produces the same
layout as v1.1. The input ISO is only read, never modified.

#### Driver folder (`--drivers` / `-DriversPath`)

```bash
./scripts/build-iso.sh --input ~/Downloads/Win11_x64.iso --drivers ~/my-drivers
```

```powershell
.\scripts\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso -DriversPath C:\my-drivers
```

- The folder is copied recursively to `$WinPEDriver$` at the root of the new ISO.
  Windows Setup loads drivers from `$WinPEDriver$` by itself. Nothing is injected into
  `install.wim` or `boot.wim`: there is no offline DISM `/Add-Driver` and no wimlib change.
- The folder is **not** picked up automatically from `<kit>/drivers/`; pass the flag.
- The build fails if the folder does not exist or contains no `.inf` file (any case).
  It logs the number of `.inf` files and the total size.
- Files that are not typical driver payloads (anything other than `.inf`, `.sys`,
  `.cat`, `.dll`, `.bin`, `.ini`, `.dat`, `.exe`, `.txt`, `.xml`, `.cab` and similar)
  produce a warning, not an error.
- Symlinks that point outside the folder, broken symlinks, symlink loops and special
  files are rejected. Symlinks that stay inside the folder are copied as regular files.
- If the source ISO already has `$WinPEDriver$`, the drivers are merged into it.

#### Edition selection (`--edition` / `-Edition`)

```bash
./scripts/build-iso.sh --input ~/Downloads/Win11_x64.iso --edition "Windows 11 Pro"
./scripts/build-iso.sh --input ~/Downloads/Win11_x64.iso --edition 6 --trim-editions
```

```powershell
.\scripts\Build-Win11MacOSIso.ps1 -InputIso C:\ISO\Win11_x64.iso -Edition "Windows 11 Pro"
```

- The value is matched against the image `NAME` in `sources/install.wim` or
  `sources/install.esd`, exactly but ignoring case. A number selects that image index.
  If there is no match, the build stops and lists the available index/name pairs.
- On Linux and macOS this needs `wimlib` (`wimlib-imagex`). Without it the build stops
  with an install hint. On Windows the DISM `Get-WindowsImage` cmdlet is used, or
  `wimlib-imagex.exe` if that cmdlet is missing.
- The only change is in the **temporary copy** of `autounattend.xml`. The template in
  `iso-overlay/` is never edited. Under the `windowsPE` pass, in
  `Microsoft-Windows-Setup`, the build adds:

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

  `Value` is the exact image name read from the WIM. The unattend and `wcm`
  namespaces are kept.
- Disk selection stays interactive. No `DiskConfiguration`, `InstallTo` or
  `InstallToAvailablePartition` is written, so Setup still asks where to install
  Windows and nothing is wiped automatically. `InstallTo` documents that a disk and
  partition are only needed for unattended installations
  (<https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-setup-imageinstall-osimage-installto>),
  and `OnError` is the default `WillShowUI` value
  (<https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-setup-imageinstall-osimage-willshowui>).
  This has not yet been confirmed by a real Setup run in a VM.
- No product key element is added, and licensing and activation are not changed.
  Because the edition is chosen explicitly, Setup does not need a key to pick it.
  If the firmware holds a key for a different edition, Windows Setup can still ask
  which edition to install.

#### Single-edition trim (`--trim-editions` / `-TrimEditions`)

- Only valid together with `--edition` / `-Edition`; otherwise the build stops.
- Only the chosen image is exported, unchanged, to a new `install.wim`. Linux and
  macOS use `wimlib-imagex export` with the source compression type and chunk size.
  Windows uses `Export-WindowsImage`, with `wimlib-imagex.exe` as a fallback.
- If the input is `install.esd`, the output stays `install.esd` and stays solid
  (LZMS). Nothing is converted between WIM and ESD.
- The result is verified against the original index before it is used:
  - there must be exactly one image;
  - the image XML metadata must match (`NAME`, `DESCRIPTION`, `EDITIONID`,
    version/build, `ARCH`, languages, `FILECOUNT`, `DIRCOUNT`, `TOTALBYTES`, and the
    other `WINDOWS` fields);
  - the full file listing must match, including attributes, sizes and content hashes.

  Any mismatch stops the build. The build log shows the chosen edition and how many
  bytes the trim saved. Files over 4 GB are still handled by the existing ISO9660
  level 3 / UDF logic.
- After a trim, the staged `autounattend.xml` still selects the edition by
  `/IMAGE/NAME`, and the name is unchanged.

#### Reverting

Rebuild without `--drivers`, `--edition` and `--trim-editions`. The original
Microsoft ISO is never changed, so it can always be used again as the input.

#### Test fixture options

`scripts/create-test-iso.sh --multi-image` builds a real 3-image `install.wim` with
wimlib (Windows 11 Home, Pro and Education). Adding `--esd` writes it as a solid
`install.esd` instead. `tests/test-drivers-edition.sh` runs the v1.2 tests, and
`tests/check-builder-parity-v12.py` checks that both builders expose the same flags.

---

## 3. Install

1. **USB:** write `Win11-macOS-Edition.iso` with Rufus (GPT / UEFI, or MBR / BIOS) or
   copy it onto a Ventoy USB drive. **VM:** attach the ISO as the VM's DVD drive.
2. Boot from it. On UEFI you may see "Press any key to boot from CD or DVD"; press a key.
   Build with `--no-prompt` / `-NoPrompt` to skip that prompt.
3. Windows Setup runs unattended for language and EULA. **You choose the disk yourself.**
   The kit does not configure or wipe disks automatically.
4. OOBE creates a local administrator account named `User` (change it with
   `--username`) with an empty password, and hides the online-account screens.
   Set a password after setup.
5. At first logon, `FirstLogon-Setup.ps1` waits for the network and winget, installs
   the apps, applies the theme, and (by default) installs the agent control layer and
   key-only OpenSSH. Keep the machine online. Progress is logged in `C:\Win11MacOS\logs\`.

Manual acceptance: boot the ISO in a VM in both UEFI and BIOS mode before using it on
real hardware.

---

## 4. The $0 desktop stack

Everything below is free. Apps are installed with pinned official winget IDs
(`--exact`), or from version-pinned releases listed in `scripts/download-pins.json`
staged in `%ProgramData%\Win11MacOS\staging` (inheritance disabled; write access restricted
to SYSTEM and Administrators only; wiped in `finally` after install) with SHA-256 and
Authenticode publisher checks. Setup writes `C:\Win11MacOS\logs\trust-report.txt` as the primary
Trust Report, and a secondary copy `Win11MacOS Trust Report.txt` on your Desktop when that location is safe.
The report records each app's source, staging path, version, SHA-256, hash check, and signer.

| macOS feature | Tool | winget ID / source |
|---|---|---|
| Dock + top menu bar, taskbar hidden | Seelen UI | `Seelen.SeelenUI` |
| Spotlight search (Alt+Space) | Flow Launcher | `Flow-Launcher.Flow-Launcher` |
| Instant file search inside the launcher | Everything | `voidtools.Everything` |
| Window tiling (Rectangle/Magnet style), Live Text (Win+Shift+T), Quick Accent | PowerToys FancyZones, Text Extractor, Quick Accent | `Microsoft.PowerToys` |
| Cmd-style shortcuts (opt-in) | PowerToys Keyboard Manager | `Microsoft.PowerToys` |
| Keep the PC awake on demand | PowerToys Awake | `Microsoft.PowerToys` |
| AirDrop-style local file sharing | LocalSend | `LocalSend.LocalSend` |
| Clipboard history (Alt+Shift+V) | Ditto | `Ditto.Ditto` |
| Translucent windows | Mica For Everyone | `MicaForEveryone.MicaForEveryone` |
| Image viewer (Preview-style) | ImageGlass | `DuongDieuPhap.ImageGlass` |
| Natural scrolling | Windows mouse and touchpad settings | kit |
| Hot corners | Kit hot corners (`hotcorners/`) | kit |
| Auto dark/light mode + dynamic wallpaper | Auto Dark Mode | `ArminOsaj.AutoDarkMode` |
| Bundled 4K dynamic wallpapers (original art) | `macos-wave-light.png`, `macos-wave-dark.png` | kit |
| Screenshot + annotation on Print Screen | Flameshot | `Flameshot.Flameshot` |
| Finder-style file manager | Files | `FilesCommunity.Files` |
| Quick Look preview (Space) | QuickLook | `QL-Win.QuickLook` |
| macOS-style volume/brightness flyouts | ModernFlyouts | `ModernFlyouts.ModernFlyouts` |
| Terminal | Windows Terminal + Oh My Posh + JetBrainsMono Nerd Font | `Microsoft.WindowsTerminal`, `JanDeDobbeleer.OhMyPosh` |
| Alt-Tab style app switcher | AltAppSwitcher | `hdlx/AltAppSwitcher` GitHub release |
| App uninstaller | Bulk Crap Uninstaller | `Klocman.BulkCrapUninstaller` |
| Archive manager | NanaZip | `M2Team.NanaZip` |
| Cursors | apple_cursor (GPL-3.0), applied per user | `ful1e5/apple_cursor` release |
| Subtle custom sound scheme | Original WAVs (`chime`, `alert`, `trash-empty`, `shutter`) | kit |
| Ad-free lock screen and clean desktop | Turns off Windows spotlight/tips/suggested content on the lock screen; per-user desktop icon overrides | kit |

Notes:

- **Windows Update, `sfc /scannow`, and Windows Defender remain 100% intact.**
- PowerToys Run stays disabled so it does not compete with Flow Launcher for Alt+Space.
- FancyZones: open the layout editor with `Win+Shift+` ` and pick Halves, Thirds,
  Quadrants, or Centered once per monitor. Hold Shift while dragging to snap.
- Switch theme manually: Start Menu shortcut **Switch Theme Mode**, or
  `C:\Win11MacOS\scripts\Switch-ThemeMode.ps1 -Mode dark|light|auto`.
- Light debloat removes only an allowlist of consumer apps (news, weather, Solitaire,
  and similar). Store, App Installer, Terminal, Notepad, Photos, Edge, and security
  components are never removed.

### Additional desktop features

Each setting below is snapshotted before it changes, and `Uninstall-MacOSTheme.ps1`
reverts them (see [Revert to stock Windows](#6-revert-to-stock-windows)). Setup logs
for these features are in `C:\Win11MacOS\logs\extras.log`.

#### Cmd-style shortcuts (opt-in)

Cmd-style shortcuts are **off by default**. They use the **left Alt** key the way
macOS uses **Cmd**, through PowerToys Keyboard Manager. Alt+Tab is not remapped.

| You press | Windows receives |
|---|---|
| Left Alt+C | Ctrl+C (copy) |
| Left Alt+V | Ctrl+V (paste) |
| Left Alt+X | Ctrl+X (cut) |
| Left Alt+Z | Ctrl+Z (undo) |
| Left Alt+Left Shift+Z | Ctrl+Y (redo) |
| Left Alt+A | Ctrl+A (select all) |
| Left Alt+S | Ctrl+S (save) |
| Left Alt+F | Ctrl+F (find) |
| Left Alt+T | Ctrl+T (new tab) |
| Left Alt+W | Ctrl+W (close tab or window) |
| Left Alt+N | Ctrl+N (new window) |
| Left Alt+Q | Left Alt+F4 (close the active window) |

```powershell
C:\Win11MacOS\scripts\Toggle-CmdShortcuts.ps1 -Enable
C:\Win11MacOS\scripts\Toggle-CmdShortcuts.ps1 -Disable
C:\Win11MacOS\scripts\Toggle-CmdShortcuts.ps1 -Status
```

Start Menu > **Win11 macOS** > **Toggle Cmd Shortcuts** switches them on or off.
Running the script with no switch does the same.

The script only adds the 12 remaps above to
`%LOCALAPPDATA%\Microsoft\PowerToys\Keyboard Manager\default.json` and keeps your own
remaps. If one of your remaps already uses the same key combination, yours is kept and
the conflicting kit remap is skipped. `-Disable` removes only the kit's 12 remaps. It never restores the whole file over your own remaps.
PowerToys restarts to reload the changes.

#### Hot corners

| Corner | Default action |
|---|---|
| Top-left | Task View (**Win+Tab**) |
| Bottom-right | Show Desktop (**Win+D**) |

```powershell
C:\Win11MacOS\scripts\Toggle-HotCorners.ps1 -Enable
C:\Win11MacOS\scripts\Toggle-HotCorners.ps1 -Disable
C:\Win11MacOS\scripts\Toggle-HotCorners.ps1 -Status
```

Hot corners are **on by default** and apply to the primary monitor. Start Menu >
**Win11 macOS** > **Toggle Hot Corners**, or running the script with no switch, switches
them on or off. They run as the current user in the logon task **Win11MacOS Hot Corners**.
Corners are ignored while a mouse button is held or a fullscreen app is focused; leave
the corner and return to trigger it again.

Settings are in `C:\Win11MacOS\hotcorners\config.json`. The running helper reloads the
file automatically when it changes:

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `true` | Turns hot corners on or off |
| `corners` | `{ "top_left": "task_view", "bottom_right": "show_desktop" }` | Corner names: `top_left`, `top_right`, `bottom_left`, `bottom_right`. Actions: `task_view`, `show_desktop`. Remove a corner to turn it off |
| `threshold_px` | `4` | How close to the corner edge, in pixels, the pointer must be (minimum 1) |
| `dwell_ms` | `250` | How long the pointer must stay in the corner, in milliseconds |

Invalid config values disable hot corners until the file is corrected. Uninstalling
removes the hot corners scheduled task but leaves your edits to `config.json` alone.

Use `Toggle-HotCorners.ps1` to turn the feature off permanently, because it also stops
and disables the logon task. Its log is `C:\Win11MacOS\logs\hotcorners.log`.

#### LocalSend (AirDrop-style file sharing)

LocalSend sends files directly between devices on the same local network, without
uploading them to a cloud service, including LocalSend on iPhone, Mac, and Android.
The kit adds two inbound Windows Firewall rules,
`Win11MacOS-LocalSend-TCP-53317` and `Win11MacOS-LocalSend-UDP-53317`, for **TCP and
UDP 53317**. They apply only to `localsend_app.exe` and only on **Private** (home)
networks. Windows Firewall itself stays on.

#### Natural scrolling (mouse + touchpad)

The kit turns on natural scrolling for mice and precision touchpads. If the change does
not apply right away, sign out and back in, or unplug and reconnect the device.
Uninstalling restores the exact original registry values, or removes values that the kit
created.

#### Ditto clipboard history (Alt+Shift+V)

Press **Alt+Shift+V** to open Ditto clipboard history and paste an earlier clip.

- Up to **500** clips.
- Clips larger than **10 MB** are skipped.
- Clips expire after **30 days**.
- Copies from these 10 password managers are not saved: KeePass, KeePassXC, 1Password,
  Bitwarden, Dashlane, LastPass, Proton Pass, NordPass, Enpass, and Keeper.

> **Privacy note:** Ditto ignores the Windows clipboard format
> (`ExcludeClipboardContentFromMonitorProcessing`) that password managers use to hide
> copied passwords from clipboard history. The exclusion list above is what keeps those
> 10 apps' copies out of Ditto. The exclusions match desktop executable names, so they
> **do not cover** password managers used as **browser extensions**, or **some
> password managers installed as Microsoft Store apps**. Copies from those can be
> saved. Ditto also stores its clips **in plaintext in its local database**, so anyone
> who can read that database can read the clipboard history. If you use another desktop
> password manager, add its executable to `CopyAppExclude` under `HKCU\Software\Ditto`.

These settings are stored in `HKCU\Software\Ditto`, and Ditto starts automatically
when you sign in.

#### PowerToys Awake

The kit turns on the **Awake** module in PowerToys. Use its icon in the system tray to
keep the PC awake for a set time or indefinitely, or to return to the normal power plan.

#### Mica For Everyone (translucent windows)

The kit configures **Mica For Everyone 2.x**. By default, windows follow the system
light/dark mode and use a **Mica** backdrop, and the app starts automatically when you
sign in. The rules are copied to
`%LOCALAPPDATA%\Packages\<package family>\LocalState\settings.json`.

These 23 apps are excluded and keep their own appearance (process names from
`assets/configs/micaforeveryone/default.json`):

| Category | Excluded processes |
|---|---|
| Games and launchers | `steam`, `steamwebhelper`, `EpicGamesLauncher`, `Battle.net`, `EADesktop`, `GalaxyClient`, `RiotClientServices` |
| Windows | `explorer`, `Taskmgr` |
| Office | `WINWORD`, `EXCEL`, `POWERPNT`, `OUTLOOK`, `ONENOTE` |
| Code, chat, and media | `Code`, `Discord`, `Slack`, `Teams`, `ms-teams`, `Spotify` |
| Remote desktop and VM consoles | `mstsc`, `vmconnect` |
| Terminal | `WindowsTerminal` |

#### ImageGlass image viewer

The kit registers ImageGlass 10 for your user account only (under `HKCU`) for
`.jpg`, `.jpeg`, `.png`, `.gif`, `.bmp`, `.webp`, `.tif`, `.tiff`, `.heic`, and `.avif`.
It adds ImageGlass to each extension's `OpenWithProgids` list and registers its
`Capabilities` and `RegisteredApplications` entry, so ImageGlass appears as an available
viewer without changing the current default. To make ImageGlass the default, confirm your
choice once in **Settings > Default apps**, which the kit opens for you. The kit never
touches Windows' `UserChoice` keys. Uninstalling removes the kit's registration; if you had
picked ImageGlass, choose another image viewer there afterward.

#### Confirm on a Windows VM

Check these items on a Windows VM after installing:

- Natural scrolling on mice and touchpads.
- ImageGlass 10 per-user registration: it appears in Default apps and Open with without changing the current viewer.
- Mica For Everyone's settings path and auto-start.
- Ditto's registry settings and auto-start.
- Keyboard Manager reloading the remaps.
- The hot corners logon task, fullscreen detection, and toggle.
- LocalSend install detection.

---

## 5. AI Agent OS Control layer

> **Security warning:** this layer gives an agent full control of the machine:
> shell commands, files, registry, mouse, keyboard, screenshots, and UI automation.
> **Run full-control builds in a VM or on an isolated machine.** Keep the default
> localhost binding, and use Pause or the kill switch when the agent is not in use.
> To build without it, pass `--no-agent-control` / `-NoAgentControl`.

The layer is installed to `C:\Win11MacOS\agent-control\` and runs as two Scheduled
Tasks in your interactive logon session at **`-RunLevel Limited`** (non-elevated):
`Win11MacOS Agent Control` (server) and `Win11MacOS Agent HUD`. It listens on
**`127.0.0.1:8765`** by default. Shell execution (`/api/v1/shell/exec`) and Windows
service control are **disabled by default** (`shell_exec_enabled: false`,
`service_control_enabled: false`); opt in via `Toggle-AgentControl.ps1 -EnableShellExec`
(commands still never run elevated, and registry writes are limited to `HKCU`).

Every request needs the bearer token stored in
`C:\Win11MacOS\agent-control\secrets\token` (256-bit, ACL-locked to the installing user,
Administrators, and SYSTEM with no inheritance and a High mandatory integrity label,
never logged). The server also checks the `Host` and `Origin` headers, caps request
bodies at 2 MB, rate-limits clients, and writes an audit log to
`C:\Win11MacOS\logs\agent-audit.jsonl` with secrets redacted.

### REST API (curl)

PowerShell:

```powershell
$TOKEN = (Get-Content -Raw C:\Win11MacOS\agent-control\secrets\token).Trim()
curl.exe -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8765/api/v1/status
```

Bash / WSL / macOS / Linux (copy the token file to the client first, or use SSH):

```bash
TOKEN=$(cat token)   # contents of C:\Win11MacOS\agent-control\secrets\token
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8765/api/v1/status

curl -s -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"shell":"powershell","command":"Get-Date","timeout":30}' \
  http://127.0.0.1:8765/api/v1/shell/exec

curl -s -H "Authorization: Bearer $TOKEN" -o screen.png \
  "http://127.0.0.1:8765/api/v1/screen/capture?format=png"
```

| Capability | Endpoint |
|---|---|
| Status + CPU/RAM/network metrics | `GET /api/v1/status` |
| Pause / resume / kill | `POST /api/v1/control/pause`, `/api/v1/control/resume`, `/api/v1/control/kill` |
| Shell (PowerShell or CMD) | `POST /api/v1/shell/exec` |
| Screenshot | `GET /api/v1/screen/capture?window_id=&format=png\|base64` |
| Mouse / keyboard | `POST /api/v1/input/mouse`, `POST /api/v1/input/keyboard` |
| Windows / UI Automation | `GET /api/v1/windows`, `POST /api/v1/windows/{focus\|resize\|move}`, `GET /api/v1/uia/tree`, `POST /api/v1/uia/invoke` |
| Files | `GET /api/v1/fs/read\|list\|search`, `PUT /api/v1/fs/write`, `DELETE /api/v1/fs/delete` |
| Processes / services | `GET /api/v1/processes`, `POST /api/v1/processes/{start\|kill}`, `GET /api/v1/services`, `POST /api/v1/services/{start\|stop}` |
| Registry (HKCU, HKLM) | `GET /api/v1/registry/read`, `POST /api/v1/registry/write\|delete` |
| Notification / approval | `POST /api/v1/notify`, `POST /api/v1/approval` |

Common responses: `401` missing or wrong token, `403` bad Host/Origin, `413` body too
large, `423` agent paused, `429` rate limited (`Retry-After` header).

### MCP client config

MCP is served over Streamable HTTP at `http://127.0.0.1:8765/mcp`. For clients on the
same machine that launch a local process, stdio is also available:
`C:\Win11MacOS\agent-control\venv\Scripts\python.exe -m agent_control --stdio`
(working directory `C:\Win11MacOS\agent-control`).

Claude Desktop, Cursor, or any MCP client that supports HTTP servers with headers:

```json
{
  "mcpServers": {
    "win11-macos-agent": {
      "type": "http",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

Stdio form, for clients that only launch local commands:

```json
{
  "mcpServers": {
    "win11-macos-agent": {
      "command": "C:\\Win11MacOS\\agent-control\\venv\\Scripts\\python.exe",
      "args": ["-m", "agent_control", "--stdio"],
      "cwd": "C:\\Win11MacOS\\agent-control"
    }
  }
}
```

Replace `<token>` with the contents of the token file. Do not paste the token into
shared configs or commit it.

MCP tools match the REST API: `agent_status`, `agent_pause`, `agent_resume`,
`agent_kill`, `shell_exec`, `screen_capture`, `mouse_control`, `keyboard_control`,
`window_list`, `window_focus`, `window_resize`, `uia_tree`, `uia_invoke`, `fs_read`,
`fs_list`, `fs_search`, `fs_write`, `fs_delete`, `process_list`, `process_start`,
`process_kill`, `service_list`, `service_control`, `registry_read`, `registry_write`,
`registry_delete`, `agent_notify`, `agent_request_approval`.

If the MCP client runs on another computer, keep the server on localhost and reach it
through an SSH tunnel:

```bash
ssh -L 8765:127.0.0.1:8765 <user>@<vm-host>
```

### OpenSSH key-only login

OpenSSH Server is enabled by default for remote agent access and is controlled by `openSsh.enabled` in `kit.json` (default `true`). Set `"openSsh": { "enabled": false }` in `kit.json` before building to skip OpenSSH Server installation and hardening completely.

`Enable-OpenSSH.ps1` installs the in-box OpenSSH Server, immediately disables `sshd` and `OpenSSH-Server-In-TCP`, writes and validates (`sshd -t`) the hardened key-only `sshd_config`, locks down `%ProgramData%\ssh\administrators_authorized_keys` to `Administrators` and `SYSTEM`, and only then enables the Private-only rule and starts `sshd` (writing a hardening-confirmed marker). If first logon times out or fails before hardening is confirmed, `FirstLogon-Setup.ps1` kills only the script PID, keeps `sshd` disabled and the rule off, records `pending (contained)` in the Trust Report, and registers an elevated `Win11MacOS OpenSSH Reconcile` task to finish hardening on the next boot or logon (removed automatically once confirmed or on uninstall). It also
hardens `%ProgramData%\ssh\sshd_config`: `PubkeyAuthentication yes`,
`PasswordAuthentication no`, `PermitEmptyPasswords no`, and `AllowUsers` limited to the
installing user. It uses the inbound firewall rule `OpenSSH-Server-In-TCP` (TCP 22),
limited to the **Private** profile. If Windows creates this rule while the kit installs
the OpenSSH capability, the kit also narrows that rule to Private. If the rule already
existed before the kit ran, the kit records its original enabled state and profile beforehand,
then narrows that rule to **Private** and enables it only after hardening. Uninstall with
-DisableOpenSSH restores the recorded enabled state. It does not automatically restore a wider
profile; the original saved firewallRuleProfile is printed in the Trust Report and in the
Uninstall-AgentControl output so you can restore it by hand.

If the reconcile task cannot be registered, first logon does not start Enable-OpenSSH.ps1 and
records FAIL (reconcile task not registered). This is critical when an OpenSSH capability, the
sshd service, OpenSSH-Server-In-TCP, or an additional OpenSSH firewall rule is already present. During containment, other inbound allow rules for the
Windows sshd.exe program, and OpenSSH-named rules for local port 22, are also disabled and
verified. Those additional rules stay disabled; their original state is saved and printed so
you can restore them by hand.

The firewall rules the kit creates for OpenSSH, LocalSend, and the optional agent LAN
mode are all limited to the **Private** profile only. Windows Firewall stays on.

The kit never creates SSH keys for you. Add your own **public** key:

- The local account is an administrator, so Windows OpenSSH reads admin keys from
  `%ProgramData%\ssh\administrators_authorized_keys`. In an elevated PowerShell:

  ```powershell
  Add-Content -Path $env:ProgramData\ssh\administrators_authorized_keys -Value 'ssh-ed25519 AAAA... your-key'
  icacls "$env:ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F"
  Restart-Service sshd
  ```

- Then connect: `ssh <user>@<vm-host>`.

### Live Agent HUD

A small always-on-top pill at the top center of the screen shows what the agent is doing:

- Status dot and label: **Idle** (gray), **Connected** (blue), **Active: <action>**
  (green), **Paused** (amber), **Stopped / unreachable** (red).
- iStat-style meters: CPU %, RAM %, network up and down (KB/s), refreshed every 1-2 s
  from `GET /api/v1/status`.
- **Pause/Resume** and **Kill-Switch** buttons (Kill asks for confirmation).

While paused, mutating actions, notifications, and approvals fail closed with
`423 agent_paused`. Status, read-only calls, resume, and kill stay available.

### Notifications and approvals

```bash
curl -s -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"title":"Build finished","message":"All tests passed","level":"success","sound":true}' \
  http://127.0.0.1:8765/api/v1/notify

curl -s -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"title":"Delete folder?","message":"The agent wants to delete C:\\Temp\\old","action_summary":"fs_delete C:\\Temp\\old","timeout_seconds":60}' \
  http://127.0.0.1:8765/api/v1/approval
```

- `/api/v1/notify` shows a Windows toast and returns `202`. `level` is
  `info`, `success`, `warning`, or `error`. `sound: true` plays the kit chime or alert.
- `/api/v1/approval` shows an Approve/Deny dialog and returns
  `{"decision": "approved"|"denied"|"timeout", ...}`. A timeout, or no interactive
  session, **never approves**.
- **Optional webhook:** set `webhook_url` in `C:\Win11MacOS\agent-control\config.json`
  to forward notifications and approval results. It is `null` (off) by default. The
  webhook is SSRF-safe: only `https://` URLs, no credentials in the URL, every resolved
  address must be public (loopback, private, link-local/metadata, CGNAT, ULA, multicast,
  and IPv4-mapped ranges are rejected), the connection is pinned to the checked IP,
  redirects are disabled, and the local bearer token is never sent.

### Isolated Agent Browser Profile

Lets an agent drive a browser over the Chrome DevTools Protocol without touching your
personal browser profiles. It is manual and opt-in, and never starts automatically.

```powershell
# Launch Playwright Chromium, Chrome, or Edge with CDP on 127.0.0.1:9222 only
powershell -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\Start-BrowserDebug.ps1 -Browser auto
# -Browser auto|playwright|chrome|edge, -Port 9222

# Wipe and recreate the isolated profile (closes only browsers using that profile)
powershell -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\Reset-AgentBrowserProfile.ps1
```

The isolated profile lives in `%LOCALAPPDATA%\WinMacOS-Agent\browser-profile`.
The debugging port is bound to `127.0.0.1` only.

### Token rotation, pause, and kill switch

Use the **Toggle Agent Control** shortcut, or run elevated:

```powershell
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1                # status
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1 -Disable       # kill switch: stop server + HUD, disable tasks
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1 -Enable        # start again
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1 -RotateToken   # new 256-bit token; old tokens stop working
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1 -EnableLan     # opt-in LAN binding + named Private-profile rule
C:\Win11MacOS\scripts\Toggle-AgentControl.ps1 -LocalhostOnly # back to 127.0.0.1 and remove the LAN rule
```

After rotating, update the token in your MCP client and scripts. LAN mode is off by
default; prefer an SSH tunnel instead of exposing port 8765.

---

## 6. Revert to stock Windows

Run in an elevated PowerShell:

```powershell
# Remove the macOS theme and apps, and the agent control layer
powershell -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\Uninstall-MacOSTheme.ps1

# Remove only the agent control layer
powershell -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\Uninstall-AgentControl.ps1
```

`Uninstall-MacOSTheme.ps1` options: `-KeepAgentControl`, `-KeepPowerToys`,
`-KeepAllApps`, `-Purge` (also deletes `C:\Win11MacOS\backup` and
`C:\Win11MacOS\state`; logs are kept).

`Uninstall-AgentControl.ps1` options:

- `-DisableOpenSSH`: restores the previous OpenSSH configuration and startup type, and
  removes the OpenSSH firewall rule and OpenSSH Server if the kit added them. Without
  this option, OpenSSH is left as it is.
- `-PurgeLogs`: deletes the log files in `C:\Win11MacOS\logs`, including the agent audit log.
- `-PurgeBrowserProfile`: also deletes the isolated agent browser profile when run without elevation. If the uninstaller is elevated, it leaves the profile in place, completes the rest of the uninstall, and prints the command to run in a non-administrator PowerShell window.

By default, `Uninstall-MacOSTheme.ps1` does not remove OpenSSH. To remove both, run
`Uninstall-AgentControl.ps1 -DisableOpenSSH` first, while the backup still exists.

Both uninstallers stop and remove a pending 'Win11MacOS FirstLogon Resume' task and its
C:\Win11MacOS\state\first-logon.in-progress marker, and write
C:\Win11MacOS\state\first-logon.uninstalled.
FirstLogon-Setup.ps1 will not reapply the kit while that marker exists unless it is run
explicitly with -Force.

To reapply the kit on the same machine after an uninstall, an administrator must open an
elevated PowerShell window and run:

    powershell -ExecutionPolicy Bypass -File C:\Win11MacOS\scripts\FirstLogon-Setup.ps1 -Force

Running FirstLogon-Setup.ps1 without -Force, or signing in again, will not reapply the kit.
Uninstalling only Agent Control also stops any unfinished first-logon setup, including the
theme, until an administrator runs the -Force command.

The documented follow-up run of Uninstall-AgentControl.ps1 in a non-administrator PowerShell
window skips the elevated FirstLogon cleanup and removes the per-user Agent Control data.

FirstLogon-Setup.ps1 and both uninstallers share a named mutex for checking and changing
first-logon state. If the mutex cannot be acquired within 30 seconds, the script stops with
an error. FirstLogon-Setup.ps1 also checks the uninstall marker before each major step.

Both are idempotent. The uninstaller restores the snapshotted taskbar, theme,
wallpaper, cursors, icons, sounds, lock screen settings, and configs, and removes apps
the kit installed. The result is the stock Windows 11 appearance.

`Uninstall-MacOSTheme.ps1` reverts all of the additional desktop features:

| Feature | What uninstall reverts |
|---|---|
| Cmd-style shortcuts | Removes the kit's Alt-as-Cmd remappings, preserving your own remaps, and removes the Start Menu shortcut |
| LocalSend | Removes the kit's TCP and UDP 53317 firewall rules and uninstalls LocalSend if the kit installed it |
| Natural scrolling | Restores the exact original mouse and touchpad values. Sign out and back in, or reconnect the device, if needed |
| Ditto | Stops Ditto and restores its previous registry settings and auto-start; uninstalls Ditto if the kit installed it |
| PowerToys Awake | Restores the previous PowerToys settings; uninstalls PowerToys if the kit installed it, unless `-KeepPowerToys` or `-KeepAllApps` is used |
| Mica For Everyone | Stops Mica For Everyone and restores its previous settings and auto-start; uninstalls it if the kit installed it |
| ImageGlass | Removes the kit's `HKCU` ImageGlass registration and restores its settings; uninstalls ImageGlass if the kit installed it. The kit never set your default viewer, so if you picked ImageGlass in **Settings > Default apps**, choose another viewer there |
| Hot corners | Stops hot corners and removes the **Win11MacOS Hot Corners** logon task and Start Menu shortcut. Your `config.json` edits are left alone |

If any of these restore steps fail, the backup is kept and the uninstaller exits with
an error. Run `Uninstall-MacOSTheme.ps1` again as administrator to retry.

To turn off only the Cmd-style shortcuts or the hot corners without uninstalling, use
`Toggle-CmdShortcuts.ps1 -Disable` or `Toggle-HotCorners.ps1 -Disable`.

---

## 7. Package the kit

```bash
./scripts/package-kit.sh              # stage assets, validate, checksum, zip
./scripts/package-kit.sh --check-only # validate only (alias: --dry-run)
```

`package-kit.sh` copies `assets/` into
`iso-overlay/sources/$OEM$/$1/Win11MacOS/assets/`, fails with a list if any required
file is missing, scans for secrets and tokens, writes `checksums.sha256`, and builds
`artifacts/win11-macos-iso-kit.zip` plus `artifacts/win11-macos-iso-kit.zip.sha256`.

---

## 8. Troubleshooting

| Problem | What to do |
|---|---|
| `neither genisoimage nor xorriso is installed` | Install them (see [What you need](#1-what-you-need)) |
| `oscdimg.exe requested but not found` | Install the Windows ADK Deployment Tools, or use `-Engine xorriso` |
| `input is not a Windows installation ISO` | Use the official Windows 11 x64 ISO, not an extracted folder or another edition |
| UEFI does not boot the USB | Recreate the USB with Rufus in GPT/UEFI mode; check Secure Boot settings for your firmware |
| Apps missing after first logon | Check `C:\Win11MacOS\logs\first-logon.log`; connect to the internet and rerun `C:\Win11MacOS\scripts\FirstLogon-Setup.ps1 -Force` elevated |
| `401` from the API | Send `Authorization: Bearer <token>` with the current token (it changes after `-RotateToken`) |
| `423 agent_paused` | Resume from the HUD or `POST /api/v1/control/resume` |

Third-party licenses: see [LICENSE-THIRD-PARTY.md](LICENSE-THIRD-PARTY.md).
