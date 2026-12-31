# Third-Party Licenses

The Win11 macOS-Edition kit does not redistribute Windows. Most third-party apps are
installed at first logon from official winget packages or official GitHub releases, so
their own license terms apply to the installed copies. The kit vendors the cursor
manifest (download URLs and SHA-256 hashes) and generates its own original wallpapers,
icons, and sounds.

Licenses below were checked against each project's repository or package manifest.

## Desktop apps

| Component | Project | License |
|---|---|---|
| Seelen UI | <https://github.com/eythaann/Seelen-UI> | AGPL-3.0-or-later |
| Flow Launcher | <https://github.com/Flow-Launcher/Flow.Launcher> | MIT |
| Microsoft PowerToys (FancyZones, Text Extractor, Quick Accent, Keyboard Manager, Awake) | <https://github.com/microsoft/PowerToys> | MIT |
| Auto Dark Mode (`ArminOsaj.AutoDarkMode`) | <https://github.com/AutoDarkMode/Windows-Auto-Night-Mode> | GPL-3.0 |
| Flameshot | <https://github.com/flameshot-org/flameshot> ([License section](https://github.com/flameshot-org/flameshot/blob/HEAD/README.md#license)) | Main code: GPL-3.0-or-later. Logo: Free Art License 1.3. Button icons: Apache-2.0 (Google Material Design Icons). Source: https://github.com/flameshot-org/flameshot/blob/HEAD/README.md#license |
| Everything | <https://www.voidtools.com/> ([License.txt](https://www.voidtools.com/License.txt)) | MIT (MIT license text published by voidtools under the heading "Everything"; the file does not print a license name; other components listed there have their own licenses). See https://www.voidtools.com/License.txt |
| Files | <https://github.com/files-community/Files> ([LICENSE-MIT](https://github.com/files-community/Files/blob/HEAD/LICENSE-MIT), [LICENSE-MPL](https://github.com/files-community/Files/blob/HEAD/LICENSE-MPL)) | MIT and MPL-2.0 — dual license files shipped upstream; see repo |
| QuickLook | <https://github.com/QL-Win/QuickLook> | Main app: GPL-3.0 ([LICENSE-GPL.txt](https://github.com/QL-Win/QuickLook/blob/HEAD/LICENSE-GPL.txt)). SDK: 0BSD ([SDK/LICENSE](https://github.com/QL-Win/QuickLook/blob/HEAD/SDK/LICENSE)). QuickLook.Common: MIT ([QuickLook.Common/LICENSE](https://github.com/QL-Win/QuickLook/blob/HEAD/QuickLook.Common/LICENSE)) |
| ModernFlyouts | <https://github.com/ModernFlyouts-Community/ModernFlyouts> | MIT |
| Windows Terminal | <https://github.com/microsoft/terminal> | MIT |
| Oh My Posh | <https://github.com/JanDeDobbeleer/oh-my-posh> | MIT |
| JetBrainsMono Nerd Font | <https://github.com/JetBrains/JetBrainsMono>, <https://github.com/ryanoasis/nerd-fonts> | JetBrains Mono: SIL Open Font License 1.1. Nerd Fonts patcher and glyphs: MIT (Nerd Fonts also bundles glyphs under other licenses; see its LICENSE) |
| AltAppSwitcher | <https://github.com/hdlx/AltAppSwitcher> | MIT |
| App Installer (winget) v1.30.320 (`winget-app-installer`) | <https://github.com/microsoft/winget-cli> ([LICENSE at v1.30.320](https://github.com/microsoft/winget-cli/blob/v1.30.320/LICENSE)) | MIT. Downloaded at first logon from the official microsoft/winget-cli v1.30.320 release; the kit does not bundle the package. |
| App Installer dependencies v1.30.320 (`winget-app-installer-deps`: Microsoft.VCLibs.140.00 14.0.33519.0, Microsoft.VCLibs.140.00.UWPDesktop 14.0.33728.0, Microsoft.WindowsAppRuntime.1.8 8000.616.304.0) | <https://github.com/microsoft/winget-cli/releases/tag/v1.30.320> (`DesktopAppInstaller_Dependencies.zip`) | Microsoft Software License Terms. The dependencies zip and the three x64/x86/arm64 appx packages contain no license-terms file; the Windows App Runtime package contains only Store license XML (`MSIX/main_license.xml`, `MSIX/singleton_license.xml`). VCLibs: [Microsoft Visual C++ 2015-2022 Runtime license terms](https://visualstudio.microsoft.com/license-terms/vs2022-cruntime/). Windows App Runtime: [Microsoft Windows App SDK license terms](https://www.nuget.org/packages/Microsoft.WindowsAppSDK/1.8.251003001/License) (the Windows App SDK source repository LICENSE is MIT, which is not the license shipped for the runtime package). Downloaded at first logon from the official release; the kit does not bundle these packages. |
| Bulk Crap Uninstaller (`Klocman.BulkCrapUninstaller`) | <https://github.com/BCUninstaller/Bulk-Crap-Uninstaller> (formerly Klocman/Bulk-Crap-Uninstaller) | Apache-2.0 |
| NanaZip (`M2Team.NanaZip`) | <https://github.com/M2Team/NanaZip> | NanaZip code: MIT. Bundled 7-Zip code: 7-Zip License (LGPL, with the unRAR restriction for some code). Logo: CC BY-ND 4.0 |
| LocalSend | <https://github.com/localsend/localsend> ([LICENSE](https://github.com/localsend/localsend/blob/HEAD/LICENSE)) | Apache-2.0 |
| Ditto | <https://github.com/sabrogden/Ditto> ([LICENSE](https://github.com/sabrogden/Ditto/blob/HEAD/LICENSE)) | GPL-3.0 |
| Mica For Everyone | <https://github.com/MicaForEveryone/MicaForEveryone> ([LICENSE](https://github.com/MicaForEveryone/MicaForEveryone/blob/HEAD/LICENSE)) | MIT |
| ImageGlass | <https://github.com/d2phap/ImageGlass> ([LICENSE](https://github.com/d2phap/ImageGlass/blob/HEAD/LICENSE)) | GPL-3.0 for the source code and the free ImageGlass Classic edition. The paid ImageGlass Pro edition has separate terms. The ImageGlass name and logo are trademarks of Duong Dieu Phap and are not covered by the GPL |
| Git for Windows | <https://gitforwindows.org/> | GPL-2.0 |
| Node.js LTS | <https://nodejs.org/> | MIT |
| Microsoft Edge WebView2 Runtime (preinstalled dependency of Seelen UI) | Microsoft | Proprietary (Microsoft software license) |

ImageGlass: The kit does not redistribute ImageGlass. It installs ImageGlass through winget (`DuongDieuPhap.ImageGlass`) from the official upstream source, and the user receives it under upstream's terms. The kit includes only a configuration file for ImageGlass.

## Cursors

| Component | Project | License |
|---|---|---|
| apple_cursor v2.0.1 (`macOS-Windows.zip`, `macOS-White-Windows.zip`) | <https://github.com/ful1e5/apple_cursor> | GPL-3.0 |

The cursor files are downloaded from the official release and checked against the
SHA-256 hashes in `assets/cursors/manifest.json`. They are installed per user through
`HKCU\Control Panel\Cursors`; the vendor `install.inf` is not run. GPL-3.0 requires
that recipients can get the corresponding source, which is available from the project
repository above.

## Kit-owned assets

| Asset | Source | License |
|---|---|---|
| Wallpapers `macos-wave-light.png`, `macos-wave-dark.png` | `scripts/generate-assets.py` | Original work of this kit |
| Sounds `chime.wav`, `alert.wav`, `trash-empty.wav`, `shutter.wav` | `scripts/generate-assets.py` | Original work of this kit |
| Desktop and folder icons | `assets/icons/` | Original work of this kit |

No Apple wallpapers, sounds, icons, or other Apple copyrighted assets are included.

## AI Agent OS Control runtime

| Component | Project | License |
|---|---|---|
| Python 3.12 | <https://www.python.org/> | PSF-2.0 |
| FastAPI | <https://github.com/fastapi/fastapi> | MIT |
| Uvicorn | <https://github.com/Kludex/uvicorn> | BSD-3-Clause |
| MCP Python SDK (`mcp`) | <https://github.com/modelcontextprotocol/python-sdk> | MIT |
| Starlette | <https://github.com/Kludex/starlette> | BSD-3-Clause |
| Pydantic | <https://github.com/pydantic/pydantic> | MIT |
| AnyIO | <https://github.com/agronholm/anyio> | MIT |
| HTTPX | <https://github.com/encode/httpx> | BSD-3-Clause |
| psutil | <https://github.com/giampaolo/psutil> | BSD-3-Clause |
| mss 10.2.0 (Windows only) | <https://github.com/BoboTiG/python-mss> | MIT |
| Pillow 13.0.0 (Windows only) | <https://github.com/python-pillow/Pillow> | MIT-CMU |
| pyautogui 0.9.54 (Windows only) | <https://github.com/asweigart/pyautogui> | BSD-3-Clause |
| pywinauto 0.6.9 (Windows only) | <https://github.com/pywinauto/pywinauto> | BSD-3-Clause |
| Playwright (optional; `Start-BrowserDebug.ps1` can use an installed Playwright Chromium) | <https://github.com/microsoft/playwright-python> | Apache-2.0 |
| OpenSSH Server | Windows in-box capability | Microsoft (in-box component) |

Windows-only screenshot and desktop automation dependencies, with copyright notices
taken from the license files of their pinned source distributions:

- mss 10.2.0: Copyright (c) 2013-2026, Mickaël 'Tiger-222' Schoentgen
- Pillow 13.0.0: Copyright © 1997-2011 by Secret Labs AB<br>Copyright © 1995-2011 by Fredrik Lundh and contributors<br>Copyright © 2010 by Jeffrey 'Alex' Clark and contributors
- pyautogui 0.9.54: Copyright (c) 2014, Al Sweigart<br>All rights reserved.
- pywinauto 0.6.9: Copyright (c) 2017, Mark Mc Mahon and Contributors<br>All rights reserved.

Direct runtime dependencies are listed in
`iso-overlay/sources/$OEM$/$1/Win11MacOS/agent-control/requirements.txt`.
The full set of installed runtime versions is pinned with hashes in
`iso-overlay/sources/$OEM$/$1/Win11MacOS/agent-control/requirements.lock`.

## Transitive runtime dependencies

These dependencies are locked for Windows x64 with CPython 3.12. Agent Control installs the exact versions and SHA-256 hashes in `agent-control/requirements.lock`; `agent-control/requirements.txt` lists the direct dependencies.

| Component | Version | Project | License | Copyright |
|---|---|---|---|---|
| annotated-doc | 0.0.7 | <https://github.com/fastapi/annotated-doc> | MIT | Copyright (c) 2025 Sebastián Ramírez |
| annotated-types | 0.9.0 | <https://github.com/annotated-types/annotated-types> | MIT | Copyright (c) 2022 the contributors |
| attrs | 26.1.0 | <https://github.com/python-attrs/attrs> | MIT | Copyright (c) 2015 Hynek Schlawack and the attrs contributors |
| certifi | 2026.11.20 | <https://github.com/certifi/python-certifi> | MPL-2.0 | No copyright line in the license file |
| cffi | 2.1.1 | <https://github.com/python-cffi/cffi> | MIT-0 | No copyright line in the license file |
| click | 8.5.1 | <https://github.com/pallets/click/> | BSD-3-Clause | Copyright 2014 Pallets |
| comtypes | 1.5.1 | <https://github.com/enthought/comtypes> | MIT | Copyright (c) 2006-2013, Thomas Heller. ; Copyright (c) 2014, Comtypes Developers. |
| cryptography | 51.0.1 | <https://github.com/pyca/cryptography/> | Apache-2.0 OR BSD-3-Clause | Copyright (c) Individual contributors. |
| h11 | 0.16.0 | <https://github.com/python-hyper/h11> | MIT | Copyright (c) 2016 Nathaniel J. Smith <njs@pobox.com> and other contributors |
| httpcore | 1.0.9 | <https://github.com/encode/httpcore> | BSD-3-Clause | Copyright © 2020, [Encode OSS Ltd](https://www.encode.io/). |
| httpcore2 | 2.18.4 | <https://github.com/pydantic/httpx2> | BSD-3-Clause | Copyright © 2026 to present Pydantic Services Inc. and individual contributors. ; Copyright © 2020, [Encode OSS Ltd](https://www.encode.io/). |
| httpx2 | 2.18.4 | <https://github.com/pydantic/httpx2> | BSD-3-Clause AND MIT | Copyright © 2026 to present Pydantic Services Inc. and individual contributors. ; Copyright © 2019, [Encode OSS Ltd](https://www.encode.io/). |
| idna | 3.22 | <https://github.com/kjd/idna> | BSD-3-Clause | Copyright (c) 2013-2026, Kim Davies and contributors. |
| jsonschema | 4.26.0 | <https://github.com/python-jsonschema/jsonschema> | MIT | Copyright (c) 2013 Julian Berman |
| jsonschema-specifications | 2025.9.1 | <https://github.com/python-jsonschema/jsonschema-specifications> | MIT | Copyright (c) 2022 Julian Berman |
| mcp-types | 2.4.1 | <https://github.com/modelcontextprotocol/python-sdk> | MIT | Copyright (c) 2024 Anthropic, PBC |
| MouseInfo | 0.1.3 | <https://github.com/asweigart/mouseinfo> | GPL-3.0-or-later | No license file in the PyPI source distribution; upstream repository LICENSE.txt has no project-specific copyright line |
| opentelemetry-api | 1.46.2 | <https://github.com/open-telemetry/opentelemetry-python> | Apache-2.0 | No copyright line in the license file; source files state: Copyright The OpenTelemetry Authors |
| pycparser | 3.12 | <https://github.com/eliben/pycparser> | BSD-3-Clause | Copyright (c) 2008-2027, Eli Bendersky |
| pydantic_core | 2.50.5 | <https://github.com/pydantic/pydantic> | MIT | Copyright (c) 2022 Samuel Colvin |
| PyGetWindow | 0.0.9 | <https://github.com/asweigart/pygetwindow> | BSD-3-Clause | No license file in the PyPI source distribution; upstream repository LICENSE.txt states: Copyright (c) 2015, Al Sweigart |
| PyJWT | 2.15.1 | <https://github.com/jpadilla/pyjwt> | MIT | Copyright (c) 2015-2022 José Padilla |
| PyMsgBox | 2.0.1 | <https://github.com/asweigart/pymsgbox> | BSD-3-Clause | Copyright (c) 2014, Al Sweigart |
| pyperclip | 1.11.0 | <https://github.com/asweigart/pyperclip> | BSD-3-Clause | Copyright (c) 2014, Al Sweigart |
| PyRect | 0.2.0 | <https://github.com/asweigart/pyrect> | BSD-3-Clause | Copyright (c) 2018, Al Sweigart |
| PyScreeze | 1.0.1 | <https://github.com/asweigart/pyscreeze> | MIT | Copyright (c) 2014, Al Sweigart |
| python-multipart | 0.0.37 | <https://github.com/Kludex/python-multipart> | Apache-2.0 | No copyright line in the license file; source files state: Copyright 2012, Andrew Dunham |
| pytweening | 1.2.0 | <https://github.com/asweigart/pytweening> | MIT | Copyright (c) 2014, Al Sweigart |
| pywin32 | 312 | <https://github.com/mhammond/pywin32> | PSF-2.0 | Copyright (c) 1994-2008, Mark Hammond ; Copyright (c) 1996-2008, Greg Stein and Mark Hammond. |
| referencing | 0.37.0 | <https://github.com/python-jsonschema/referencing> | MIT | Copyright (c) 2022 Julian Berman |
| rpds-py | 2026.12.2 | <https://github.com/crate-py/rpds> | MIT | Copyright (c) 2023 Julian Berman |
| six | 1.17.0 | <https://github.com/benjaminp/six> | MIT | Copyright (c) 2010-2024 Benjamin Peterson |
| sse-starlette | 5.0.1 | <https://github.com/sysid/sse-starlette> | BSD-3-Clause | Copyright © 2020, [sysid](https://sysid.github.io/). |
| truststore | 0.10.5 | <https://github.com/sethmlarson/truststore> | MIT | Copyright (c) 2022 Seth Michael Larson |
| typing-extensions | 4.16.0 | <https://github.com/python/typing_extensions> | PSF-2.0 | Copyright (c) 2001, 2002, 2003, 2004, 2005, 2006, 2007, 2008, 2009, 2010, 2011, 2012, 2013, 2014, 2015, 2016, 2017, 2018, 2019, 2020, 2021, 2022, 2023 Python Software Foundation; All Rights Reserved |
| typing-inspection | 0.4.5 | <https://github.com/pydantic/typing-inspection> | MIT | Copyright (c) Pydantic Services Inc. 2025 to present |

- MouseInfo 0.1.3: Required by PyAutoGUI. MouseInfo is GPL-3.0-or-later. MouseInfo is installed from PyPI on the user's machine at setup and is not distributed with the kit. It is licensed under GPL-3.0-or-later.
- PyGetWindow 0.0.9: The PyPI source distribution contains no license file; license details are from the upstream repository at https://github.com/asweigart/pygetwindow.
- PyMsgBox 2.0.1: The shipped LICENSE.txt is BSD 3-Clause, but a PyPI classifier for this release says GPL-3.0-or-later.
- pywin32 312: Some bundled pywin32 components have separate licenses; see the licenses folder in the wheel.

## Build-time only, not shipped

Build-time only, not shipped: these tools are downloaded from PyPI into the agent-control virtual environment on the user's machine. They install and build the locked runtime packages and remain in that virtual environment; the kit does not distribute them.

| Component | Version | Project | License | Copyright |
|---|---|---|---|---|
| packaging | 26.4 | <https://github.com/pypa/packaging> | Apache-2.0 OR BSD-2-Clause | Copyright (c) Donald Stufft and individual contributors. |
| pip | 26.3.1 | <https://github.com/pypa/pip> | MIT | Copyright (c) 2008-present The pip developers (see AUTHORS.txt file) |
| setuptools | 84.2.1 | <https://github.com/pypa/setuptools> | MIT | No copyright line in the license file |
| wheel | 0.48.0 | <https://github.com/pypa/wheel> | MIT | Copyright (c) 2012 Daniel Holth <dholth@fastmail.fm> and contributors |

## Development tools (not shipped)

These are the packages from `agent-control/requirements-dev.txt` and their dependencies, resolved for the same target. They are used for development and testing and are not shipped with the kit. typing-extensions is also a runtime dependency.

| Component | Version | Project | License | Copyright |
|---|---|---|---|---|
| colorama | 0.4.6 | <https://github.com/tartley/colorama> | BSD-3-Clause | Copyright (c) 2010 Jonathan Hartley |
| iniconfig | 2.3.1 | <https://github.com/pytest-dev/iniconfig> | MIT | Copyright (c) 2010 - 2023 Holger Krekel and others |
| packaging | 26.4 | <https://github.com/pypa/packaging> | Apache-2.0 OR BSD-2-Clause | Copyright (c) Donald Stufft and individual contributors. |
| pluggy | 1.7.0 | <https://github.com/pytest-dev/pluggy> | MIT | Copyright (c) 2015 holger krekel (rather uses bitbucket/hpk42) |
| Pygments | 2.21.1 | <https://github.com/pygments/pygments> | BSD-2-Clause | Copyright (c) 2006-2022 by the respective authors (see AUTHORS file). |
| pytest | 9.2.0 | <https://github.com/pytest-dev/pytest> | MIT | Copyright (c) 2004 Holger Krekel and others |
| pytest-asyncio | 1.5.0 | <https://github.com/pytest-dev/pytest-asyncio> | Apache-2.0 | No copyright line in the license file |
| typing-extensions | 4.16.0 | <https://github.com/python/typing_extensions> | PSF-2.0 | Copyright (c) 2001, 2002, 2003, 2004, 2005, 2006, 2007, 2008, 2009, 2010, 2011, 2012, 2013, 2014, 2015, 2016, 2017, 2018, 2019, 2020, 2021, 2022, 2023 Python Software Foundation; All Rights Reserved |

## Build tools (not included in the kit)

| Tool | License |
|---|---|
| genisoimage | GPL-2.0 |
| xorriso | GPL-3.0-or-later |
| 7-Zip | LGPL-2.1-or-later (with unRAR restriction) |
| oscdimg (Windows ADK) | Microsoft ADK license |
