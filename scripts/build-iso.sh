#!/usr/bin/env bash
# build-iso.sh - Linux / WSL / macOS bootable ISO builder for the Win11 macOS-Edition kit.
#
# Injects iso-overlay/autounattend.xml and iso-overlay/sources/$OEM$/ into an official
# Microsoft Windows 11 x64 ISO and writes a UEFI + BIOS bootable ISO.
# Primary repacker: genisoimage -udf (UDF 1.02 bridge). Fallback: xorriso (ISO9660 level 3).
# See DESIGN.md section 4.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

SRC_ISO=""
OUT_ISO=""
OVERLAY_DIR="${KIT_ROOT}/iso-overlay"
ENGINE="auto"
NO_PROMPT=0
VERIFY_ONLY=0
EXPECTED_SHA256=""
KIT_USERNAME=""
KIT_LOCALE=""
KIT_THEME=""
KIT_AGENT=""
DRIVERS_DIR=""
EDITION=""
TRIM_EDITIONS=0
EDITION_INDEX=""
EDITION_NAME=""

WORK=""
VERIFY_DIR=""
USED_ENGINE=""
EFI_IMAGE_REL="efi/microsoft/boot/efisys.bin"

log()  { printf '[build-iso] %s\n' "$*"; }
warn() { printf '[build-iso] WARNING: %s\n' "$*" >&2; }
die()  { printf '[build-iso] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: build-iso.sh --input <Win11.iso> [options]

Injects iso-overlay/autounattend.xml and iso-overlay/sources/$OEM$/ into an official
Microsoft Windows 11 x64 ISO and writes a UEFI + BIOS bootable ISO.

Options:
  -i, --input PATH        Source Windows 11 x64 ISO (required, unless --verify-only)
  -o, --output PATH       Output ISO (default: <kit>/artifacts/Win11-macOS-Edition.iso)
      --overlay DIR       Overlay directory (default: <kit>/iso-overlay)
      --engine NAME       auto | genisoimage | xorriso (default: auto = genisoimage if present)
      --repacker NAME     Alias of --engine (name used in DESIGN.md section 4.2)
      --no-prompt         Use efi/microsoft/boot/efisys_noprompt.bin for the UEFI entry
                          (skips "Press any key to boot from CD or DVD")
      --verify            Run the post-build verification (always on; kept for compatibility)
      --verify-only       Only verify an existing output ISO given with --output
      --sha256 HEX        Fail unless the source ISO has this SHA-256
      --username NAME     Local account name written into a COPY of autounattend.xml
      --locale TAG        Locale (for example en-US) written into a COPY of autounattend.xml
      --theme MODE        dark | light, written into a COPY of kit.json
      --agent-control     Enable the agent control layer in a COPY of kit.json
      --no-agent-control  Disable the agent control layer in a COPY of kit.json
      --drivers DIR       Copy DIR recursively to $WinPEDriver$ at the ISO root, where
                          Windows Setup loads drivers from (default: off; <kit>/drivers is
                          not picked up automatically). DIR must contain at least one .inf
      --edition NAME|N    Install the edition whose image NAME matches exactly (case is
                          ignored), or image index N, by setting /IMAGE/NAME in a COPY of
                          autounattend.xml. Disk selection stays interactive. Needs wimlib
      --trim-editions     With --edition: keep only the chosen image in sources/install.wim
                          (or install.esd) and verify it against the original (default: off)
  -h, --help              Show this help

Build parameters are substituted only in the temporary copy. The overlay templates are
never edited. Placeholders recognised: {{KIT_USERNAME}}, {{KIT_LOCALE}}, {{KIT_THEME}},
{{KIT_AGENT_CONTROL}}. Without placeholders, --username replaces the <Name> of the
autounattend LocalAccount and --locale replaces the WinPE/oobeSystem locale values.

Prerequisites (Debian/Ubuntu): sudo apt-get install -y genisoimage xorriso 7zip
Prerequisites (macOS):         brew install cdrtools xorriso p7zip
Optional: wimlib (Debian/Ubuntu: sudo apt-get install -y wimtools; macOS: brew install wimlib),
needed only for --edition and --trim-editions.
EOF
}

OWNED_WORK=""
OWNED_VERIFY_DIR=""
# Remove only temporary directories created by this script.
# shellcheck disable=SC2317 # Invoked by traps.
cleanup() {
  local rc=$? cleanup_dir cleanup_base cleanup_allowed
  if [[ $# -gt 0 ]]; then
    rc="$1"
  fi
  trap - EXIT
  trap '' INT TERM
  set +e
  for cleanup_dir in "${OWNED_WORK:-}" "${OWNED_VERIFY_DIR:-}"; do
    [[ -n "$cleanup_dir" ]] || continue
    cleanup_allowed=0
    if [[ "$cleanup_dir" == /tmp/?* ]]; then
      cleanup_allowed=1
    else
      # Respect an explicitly configured temporary base, only for this script's own directory.
      cleanup_base="${TMPDIR:-}"
      if [[ "$cleanup_base" == /* && "$cleanup_base" != / && "$cleanup_dir" == "${cleanup_base%/}"/?* ]]; then
        cleanup_allowed=1
      fi
    fi
    case "$cleanup_dir/" in
      */../*|*/./*) cleanup_allowed=0 ;;
    esac
    if [[ "$cleanup_allowed" -eq 1 && -d "$cleanup_dir" && ! -L "$cleanup_dir" ]]; then
      chmod -R u+rwx -- "$cleanup_dir" 2>/dev/null || true
      rm -rf -- "$cleanup_dir" || true
    fi
  done
  exit "$rc"
}
trap cleanup EXIT INT TERM
# Pass the conventional signal status to the same cleanup handler.
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

need_arg() {
  # need_arg <option> <remaining-count>
  [[ "$2" -ge 2 ]] || die "option $1 needs a value"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -i|--input)        need_arg "$1" $#; SRC_ISO="$2"; shift 2 ;;
      --input=*)         SRC_ISO="${1#*=}"; shift ;;
      -o|--output)       need_arg "$1" $#; OUT_ISO="$2"; shift 2 ;;
      --output=*)        OUT_ISO="${1#*=}"; shift ;;
      --overlay)         need_arg "$1" $#; OVERLAY_DIR="$2"; shift 2 ;;
      --overlay=*)       OVERLAY_DIR="${1#*=}"; shift ;;
      --engine|--repacker)
                         need_arg "$1" $#; ENGINE="$2"; shift 2 ;;
      --engine=*|--repacker=*)
                         ENGINE="${1#*=}"; shift ;;
      --no-prompt)       NO_PROMPT=1; shift ;;
      --verify)          shift ;;
      --verify-only)     VERIFY_ONLY=1; shift ;;
      --sha256)          need_arg "$1" $#; EXPECTED_SHA256="$2"; shift 2 ;;
      --sha256=*)        EXPECTED_SHA256="${1#*=}"; shift ;;
      --username)        need_arg "$1" $#; KIT_USERNAME="$2"; shift 2 ;;
      --username=*)      KIT_USERNAME="${1#*=}"; shift ;;
      --locale)          need_arg "$1" $#; KIT_LOCALE="$2"; shift 2 ;;
      --locale=*)        KIT_LOCALE="${1#*=}"; shift ;;
      --theme)           need_arg "$1" $#; KIT_THEME="$2"; shift 2 ;;
      --theme=*)         KIT_THEME="${1#*=}"; shift ;;
      --agent-control)   KIT_AGENT="true"; shift ;;
      --no-agent-control) KIT_AGENT="false"; shift ;;
      --drivers)         need_arg "$1" $#; DRIVERS_DIR="$2"; shift 2 ;;
      --drivers=*)       DRIVERS_DIR="${1#*=}"; [[ -n "${DRIVERS_DIR}" ]] || die "option --drivers needs a value"; shift ;;
      --edition)         need_arg "$1" $#; EDITION="$2"; shift 2 ;;
      --edition=*)       EDITION="${1#*=}"; [[ -n "${EDITION}" ]] || die "option --edition needs a value"; shift ;;
      --trim-editions)   TRIM_EDITIONS=1; shift ;;
      -h|--help)         usage; exit 0 ;;
      *)                 usage >&2; die "unknown argument: $1" ;;
    esac
  done
}

validate_params() {
  case "${ENGINE}" in
    auto|genisoimage|xorriso) ;;
    *) die "--engine must be auto, genisoimage, or xorriso (got '${ENGINE}')" ;;
  esac
  if [[ -n "${KIT_USERNAME}" && ! "${KIT_USERNAME}" =~ ^[A-Za-z0-9._-]{1,20}$ ]]; then
    die "--username may only contain letters, digits, '.', '_' or '-' (max 20)"
  fi
  if [[ -n "${KIT_LOCALE}" && ! "${KIT_LOCALE}" =~ ^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$ ]]; then
    die "--locale must look like en-US"
  fi
  if [[ -n "${KIT_THEME}" && "${KIT_THEME}" != "dark" && "${KIT_THEME}" != "light" ]]; then
    die "--theme must be dark or light"
  fi
  if [[ -n "${EXPECTED_SHA256}" && ! "${EXPECTED_SHA256}" =~ ^[A-Fa-f0-9]{64}$ ]]; then
    die "--sha256 must be 64 hex characters"
  fi
  validate_edition_flags
  validate_drivers
}


# ---------------------------------------------------------------------------
# v1.2 feature 13: driver drop-in folder -> $WinPEDriver$ at the ISO root.
# Drivers are only copied there. install.wim and boot.wim are never modified.
# ---------------------------------------------------------------------------

DRIVER_SCAN_PY=$(cat <<'PY'
# Shared driver-folder scanner, embedded into build-iso.sh.
import os
import shutil
import stat
import sys

ALLOWED_EXT = {
    ".inf", ".sys", ".cat", ".dll", ".bin", ".ini", ".dat", ".exe", ".txt",
    ".xml", ".json", ".cab", ".mof", ".pnf", ".din", ".vp", ".vxd", ".drv",
    ".ocx", ".cpl", ".mui", ".nls", ".efi", ".rom", ".hex", ".fw", ".sig",
    ".cer", ".man", ".mum",
}


def fail(msg):
    print("[build-iso] ERROR: " + msg, file=sys.stderr)
    sys.exit(1)


def warn(msg):
    print("[build-iso] WARNING: " + msg, file=sys.stderr)


def inside(root, path):
    try:
        return os.path.commonpath([root, path]) == root
    except ValueError:
        return False


def scan(root):
    root_real = os.path.realpath(root)
    files = []      # (relative path, absolute source path)
    dirs = []       # relative dirs
    inf_count = 0
    total = 0
    odd = []
    stack = [("", root)]
    seen_dirs = set()
    while stack:
        rel, cur = stack.pop()
        real_cur = os.path.realpath(cur)
        if real_cur in seen_dirs:
            fail("--drivers contains a symlink loop at: " + (rel or "."))
        seen_dirs.add(real_cur)
        try:
            entries = sorted(os.listdir(cur))
        except OSError as e:
            fail("--drivers folder cannot be read: %s (%s)" % (cur, e))
        for name in entries:
            if name in (".", ".."):
                continue
            p = os.path.join(cur, name)
            r = name if not rel else rel + "/" + name
            if ".." in r.split("/"):
                fail("--drivers contains a path traversal component: " + r)
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                if not os.path.exists(p):
                    fail("--drivers contains a broken symlink: " + r)
                target = os.path.realpath(p)
                if not inside(root_real, target):
                    fail("--drivers contains a symlink that escapes the folder: %s -> %s" % (r, os.readlink(p)))
                st = os.stat(p)
            if stat.S_ISDIR(st.st_mode):
                dirs.append(r)
                stack.append((r, p))
            elif stat.S_ISREG(st.st_mode):
                files.append((r, p))
                total += st.st_size
                ext = os.path.splitext(name)[1].lower()
                if ext == ".inf":
                    inf_count += 1
                elif ext not in ALLOWED_EXT:
                    odd.append(r)
            else:
                fail("--drivers contains a special file (not a regular file or folder): " + r)
    return files, dirs, inf_count, total, odd


def main():
    root = sys.argv[1]
    mode = sys.argv[2] if len(sys.argv) > 2 else "--check"
    files, dirs, inf_count, total, odd = scan(root)
    if inf_count == 0:
        fail("--drivers folder contains no .inf file: " + root)
    if odd:
        shown = ", ".join(odd[:10]) + (" ..." if len(odd) > 10 else "")
        warn("--drivers contains %d file(s) that are not typical driver payloads: %s" % (len(odd), shown))
    if mode == "--check":
        print("[build-iso] Drivers folder OK: %d .inf file(s), %d file(s), %d bytes in %s" % (inf_count, len(files), total, root))
        return
    dest = sys.argv[3]
    os.makedirs(dest, exist_ok=True)
    for d in dirs:
        os.makedirs(os.path.join(dest, *d.split("/")), exist_ok=True)
    for r, p in files:
        target = os.path.join(dest, *r.split("/"))
        if os.path.lexists(target):
            os.remove(target)
        shutil.copyfile(p, target)
        shutil.copymode(p, target)
    print("[build-iso] Copied drivers to $WinPEDriver$: %d .inf file(s), %d file(s), %d bytes" % (inf_count, len(files), total))


main()
PY
)

run_driver_scan() {
  # run_driver_scan <--check|--copy> [dest]
  printf '%s\n' "${DRIVER_SCAN_PY}" | python3 - "${DRIVERS_DIR}" "$@"
}

validate_drivers() {
  [[ -n "${DRIVERS_DIR}" ]] || return 0
  command -v python3 >/dev/null 2>&1 || die "python3 is required for --drivers"
  [[ -e "${DRIVERS_DIR}" || -L "${DRIVERS_DIR}" ]] || die "--drivers folder not found: ${DRIVERS_DIR}"
  [[ -d "${DRIVERS_DIR}" ]] || die "--drivers is not a folder: ${DRIVERS_DIR}"
  DRIVERS_DIR="$(cd -- "${DRIVERS_DIR}" && pwd -P)"
  run_driver_scan --check || die "--drivers validation failed: ${DRIVERS_DIR}"
}

stage_drivers() {
  local work="$1" dest
  [[ -n "${DRIVERS_DIR}" ]] || return 0
  dest="${work}/\$WinPEDriver\$"
  if [[ -e "${dest}" && ! -d "${dest}" ]]; then
    die "\$WinPEDriver\$ exists in the source ISO but is not a folder"
  fi
  if [[ -d "${dest}" ]]; then
    log "Source ISO already has \$WinPEDriver\$; merging without deleting existing content"
  fi
  run_driver_scan --copy "${dest}" || die "copying drivers to \$WinPEDriver\$ failed"
}

# ---------------------------------------------------------------------------
# v1.2 feature 14: edition selection and optional single-edition trim.
# ---------------------------------------------------------------------------

WIM_EDITIONS_PY=$(cat <<'PY'
# Edition lookup and trim verification, embedded into build-iso.sh.
import os
import subprocess
import sys
import xml.etree.ElementTree as ET


def fail(msg):
    print("[build-iso] ERROR: " + msg, file=sys.stderr)
    sys.exit(1)


def wim_xml(path, index=None):
    cmd = ["wimlib-imagex", "info", path]
    if index is not None:
        cmd.append(str(index))
    cmd.append("--xml")
    out = subprocess.run(cmd, capture_output=True)
    if out.returncode != 0:
        fail("wimlib-imagex info failed for %s: %s" % (path, out.stderr.decode("utf-8", "replace").strip()))
    data = out.stdout
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        text = data.decode("utf-16")
    else:
        text = data.decode("utf-8", "replace")
    return ET.fromstring(text.lstrip("\ufeff"))


def images(path):
    root = wim_xml(path)
    result = []
    for img in root.findall("IMAGE"):
        name = img.findtext("NAME") or ""
        result.append((int(img.get("INDEX")), name, img))
    return result


def listing(names):
    return "; ".join("%d: %s" % (i, n if n else "(unnamed)") for i, n, _ in names)


def resolve(path, wanted):
    imgs = images(path)
    if not imgs:
        fail("no images found in " + path)
    if wanted.isdigit():
        idx = int(wanted)
        for i, n, _ in imgs:
            if i == idx:
                if not n:
                    fail("image index %d has no NAME, so /IMAGE/NAME cannot select it" % idx)
                return idx, n, imgs
        fail("--edition index %d does not exist in %s. Available images: %s" % (idx, os.path.basename(path), listing(imgs)))
    hits = [(i, n) for i, n, _ in imgs if n.lower() == wanted.lower()]
    if len(hits) == 1:
        return hits[0][0], hits[0][1], imgs
    if len(hits) > 1:
        fail("--edition '%s' matches more than one image (%s); use a numeric index" % (wanted, ", ".join(str(i) for i, _ in hits)))
    fail("--edition '%s' was not found in %s. Available images: %s" % (wanted, os.path.basename(path), listing(imgs)))


def meta_fields(img):
    fields = {}
    for tag in ("NAME", "DESCRIPTION", "DIRCOUNT", "FILECOUNT", "TOTALBYTES", "HARDLINKBYTES"):
        el = img.find(tag)
        if el is not None:
            fields[tag] = (el.text or "").strip()
    win = img.find("WINDOWS")
    if win is not None:
        def walk(node, prefix):
            for child in node:
                p = prefix + "/" + child.tag
                if len(child):
                    walk(child, p)
                else:
                    fields[p] = (child.text or "").strip()
        walk(win, "WINDOWS")
    for tag in ("FLAGS", "DISPLAYNAME", "DISPLAYDESCRIPTION"):
        el = img.find(tag)
        if el is not None:
            fields[tag] = (el.text or "").strip()
    # Normalize optional metadata identically on both sides, as the PowerShell
    # builder does. Missing/empty on both sides is equal; present on one side only
    # remains a mismatch.
    for key in ("DESCRIPTION", "DIRCOUNT", "FILECOUNT", "TOTALBYTES",
                "WINDOWS/EDITIONID", "WINDOWS/ARCH", "WINDOWS/INSTALLATIONTYPE",
                "WINDOWS/PRODUCTTYPE", "WINDOWS/VERSION", "WINDOWS/VERSION/MAJOR",
                "WINDOWS/VERSION/MINOR", "WINDOWS/VERSION/BUILD", "WINDOWS/VERSION/SPBUILD",
                "WINDOWS/VERSION/SPLEVEL"):
        if key in fields and fields[key] == "":
            del fields[key]
    language_keys = [k for k in fields if k == "WINDOWS/LANGUAGES" or k.startswith("WINDOWS/LANGUAGES/")]
    if not any(fields[k] for k in language_keys):
        for k in language_keys:
            del fields[k]
    return fields


def detailed(path, index):
    out = subprocess.run(["wimlib-imagex", "dir", path, str(index), "--detailed"], capture_output=True)
    if out.returncode != 0:
        fail("wimlib-imagex dir failed for %s: %s" % (path, out.stderr.decode("utf-8", "replace").strip()))
    data = out.stdout
    text = data.decode("utf-16") if data[:2] in (b"\xff\xfe", b"\xfe\xff") else data.decode("utf-8", "replace")
    entries = {}
    cur = None
    keep = ("Full Path", "Attributes", "Short Name", "Link Group ID", "Link Count")
    for line in text.splitlines():
        if "=" not in line:
            continue
        key, _, val = line.partition("=")
        key = key.strip()
        val = val.strip()
        if key == "Full Path":
            cur = val
            entries[cur] = {"Full Path": val}
        elif cur is not None and (key in keep or key in ("Hash", "Uncompressed size")):
            entries[cur][key + ("#%d" % len(entries[cur]) if key in entries[cur] else "")] = val
    return entries


def verify(src, index, dst):
    problems = []
    dst_imgs = images(dst)
    if len(dst_imgs) != 1:
        problems.append("trimmed image contains %d images, expected exactly 1" % len(dst_imgs))
    src_imgs = {i: img for i, _, img in images(src)}
    if index not in src_imgs:
        problems.append("source index %d not found" % index)
    if problems:
        return problems
    a = meta_fields(src_imgs[index])
    b = meta_fields(dst_imgs[0][2])
    for k in sorted(set(a) | set(b)):
        if a.get(k, '(absent)') != b.get(k, '(absent)'):
            problems.append("metadata %s differs: original '%s', trimmed '%s'" % (k, a.get(k, '(absent)'), b.get(k, '(absent)')))
    la = detailed(src, index)
    lb = detailed(dst, dst_imgs[0][0])
    if set(la) != set(lb):
        missing = sorted(set(la) - set(lb))
        extra = sorted(set(lb) - set(la))
        if missing:
            problems.append("files missing from trimmed image: " + ", ".join(missing[:10]))
        if extra:
            problems.append("extra files in trimmed image: " + ", ".join(extra[:10]))
    diff = 0
    for p in sorted(set(la) & set(lb)):
        if la[p] != lb[p]:
            diff += 1
            if diff <= 10:
                problems.append("file entry differs: " + p)
    print("[build-iso] Trim verification compared %d metadata fields and %d file entries" % (len(set(a) | set(b)), len(la)))
    return problems


def main():
    mode = sys.argv[1]
    if mode == "resolve":
        idx, name, imgs = resolve(sys.argv[2], sys.argv[3])
        print("%d\t%s\t%d" % (idx, name, len(imgs)))
    elif mode == "verify":
        problems = verify(sys.argv[2], int(sys.argv[3]), sys.argv[4])
        if problems:
            for p in problems:
                print("[build-iso] ERROR: trim verification: " + p, file=sys.stderr)
            sys.exit(1)
        print("[build-iso] Trim verification passed: the exported image matches the original index")
    else:
        fail("unknown mode " + mode)


main()
PY
)

SET_EDITION_PY=$(cat <<'PY'
# Adds ImageInstall/OSImage/InstallFrom/MetaData (/IMAGE/NAME) to the STAGED autounattend.xml.
import sys
import xml.etree.ElementTree as ET

NS = "urn:schemas-microsoft-com:unattend"
WCM = "http://schemas.microsoft.com/WMIConfig/2002/State"


def fail(msg):
    print("[build-iso] ERROR: " + msg, file=sys.stderr)
    sys.exit(1)


def q(tag):
    return "{%s}%s" % (NS, tag)


def local(tag):
    return tag.rsplit("}", 1)[-1]


def main():
    path, name = sys.argv[1], sys.argv[2]
    raw = open(path, "rb").read()
    bom = raw.startswith(b"\xef\xbb\xbf")
    ET.register_namespace("", NS)
    ET.register_namespace("wcm", WCM)
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as e:
        fail("staged autounattend.xml is not well-formed: %s" % e)
    if root.tag != q("unattend"):
        fail("staged autounattend.xml root is not <unattend> in the unattend namespace")

    for el in root.iter():
        if local(el.tag) == "ProductKey":
            fail("staged autounattend.xml contains a ProductKey element; refusing to continue")

    settings = None
    for s in root.findall(q("settings")):
        if s.get("pass") == "windowsPE":
            settings = s
            break
    if settings is None:
        fail("staged autounattend.xml has no windowsPE pass")
    comp = None
    for c in settings.findall(q("component")):
        if c.get("name") == "Microsoft-Windows-Setup":
            comp = c
            break
    if comp is None:
        comp = ET.Element(q("component"), {
            "name": "Microsoft-Windows-Setup",
            "processorArchitecture": "amd64",
            "publicKeyToken": "31bf3856ad364e35",
            "language": "neutral",
            "versionScope": "nonSxS",
        })
        settings.append(comp)

    if comp.find(q("DiskConfiguration")) is not None:
        fail("staged autounattend.xml defines DiskConfiguration; --edition keeps disk selection interactive and will not combine with it")

    image_install = comp.find(q("ImageInstall"))
    if image_install is None:
        image_install = ET.Element(q("ImageInstall"))
        # Schema order: ImageInstall comes before UpgradeData and UserData.
        idx = len(comp)
        for i, child in enumerate(comp):
            if local(child.tag) in ("UpgradeData", "UserData"):
                idx = i
                break
        comp.insert(idx, image_install)
    os_image = image_install.find(q("OSImage"))
    if os_image is None:
        os_image = ET.SubElement(image_install, q("OSImage"))
    for forbidden in ("InstallTo", "InstallToAvailablePartition"):
        if os_image.find(q(forbidden)) is not None:
            fail("staged autounattend.xml sets OSImage/%s, which would automate disk selection; --edition keeps it interactive" % forbidden)
    install_from = os_image.find(q("InstallFrom"))
    if install_from is None:
        install_from = ET.Element(q("InstallFrom"))
        os_image.insert(0, install_from)

    metas = install_from.findall(q("MetaData"))
    if metas:
        meta = metas[0]
        for extra in metas[1:]:
            install_from.remove(extra)
    else:
        meta = ET.SubElement(install_from, q("MetaData"))
    meta.set("{%s}action" % WCM, "add")
    key = meta.find(q("Key"))
    if key is None:
        key = ET.SubElement(meta, q("Key"))
    key.text = "/IMAGE/NAME"
    value = meta.find(q("Value"))
    if value is None:
        value = ET.SubElement(meta, q("Value"))
    value.text = name

    will = os_image.find(q("WillShowUI"))
    if will is None:
        will = ET.SubElement(os_image, q("WillShowUI"))
        will.text = "OnError"
    elif (will.text or "").strip() == "Never":
        fail("staged autounattend.xml sets OSImage/WillShowUI=Never, which would hide the disk selection UI")

    ET.indent(root, space="  ")
    body = ET.tostring(root, encoding="unicode", short_empty_elements=False)
    text = '<?xml version="1.0" encoding="utf-8"?>\n' + body + "\n"
    data = text.encode("utf-8")
    if bom:
        data = b"\xef\xbb\xbf" + data
    with open(path, "wb") as f:
        f.write(data)
    print("[build-iso] Staged autounattend.xml selects edition /IMAGE/NAME = %s (disk selection stays interactive)" % name)


main()
PY
)

require_wimlib() {
  command -v wimlib-imagex >/dev/null 2>&1 || die "--edition / --trim-editions need wimlib (wimlib-imagex). Install it with: sudo apt-get install -y wimtools (Debian/Ubuntu) or brew install wimlib (macOS)"
  command -v python3 >/dev/null 2>&1 || die "python3 is required for --edition / --trim-editions"
}

validate_edition_flags() {
  if [[ "${TRIM_EDITIONS}" -eq 1 && -z "${EDITION}" ]]; then
    die "--trim-editions needs --edition <name|index>"
  fi
  if [[ -n "${EDITION}" ]]; then
    EDITION="${EDITION#"${EDITION%%[![:space:]]*}"}"
    EDITION="${EDITION%"${EDITION##*[![:space:]]}"}"
    [[ -n "${EDITION}" ]] || die "--edition needs a non-empty name or index"
    require_wimlib
  fi
}

image_is_solid() {
  # A solid (ESD) archive stores file data in solid resources, which
  # wimlib-imagex info --blobs lists as "Solid resource" entries.
  wimlib-imagex info "$1" --blobs 2>/dev/null | grep -q 'Solid resource'
}

resolve_edition() {
  local img="$1" res
  res="$(printf '%s\n' "${WIM_EDITIONS_PY}" | python3 - resolve "${img}" "${EDITION}")" || exit 1
  IFS=$'\t' read -r EDITION_INDEX EDITION_NAME _ <<< "${res}"
  [[ -n "${EDITION_INDEX}" && -n "${EDITION_NAME}" ]] || die "could not resolve --edition '${EDITION}'"
  log "Edition selected: index ${EDITION_INDEX}, name '${EDITION_NAME}' (from --edition '${EDITION}')"
}

trim_editions() {
  local work="$1" img="$2"
  local src="${work}/${img}"
  local dir base tmp before after comp chunk
  dir="$(dirname -- "${src}")"
  base="$(basename -- "${src}")"
  tmp="${dir}/.trim-${base}"
  rm -f -- "${tmp}"
  before="$(file_size "${src}")"

  comp="$(wimlib-imagex info "${src}" | awk -F: '/^Compression:/ {gsub(/^[ \t]+/, "", $2); print $2; exit}')"
  chunk="$(wimlib-imagex info "${src}" | awk -F: '/^Chunk Size:/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  local -a opts=()
  case "${comp}" in
    LZX|LZMS|XPRESS) opts+=("--compress=${comp}") ;;
    None)            opts+=("--compress=none") ;;
    *)               warn "unknown source compression '${comp}'; keeping the wimlib default" ;;
  esac
  [[ -n "${chunk}" ]] && opts+=("--chunk-size=${chunk}")
  if image_is_solid "${src}"; then
    opts+=("--solid")
    log "Trim: source ${img} is solid (ESD); the trimmed file stays solid"
  fi
  log "Trim: exporting only index ${EDITION_INDEX} ('${EDITION_NAME}') from ${img} (${comp:-unknown} compression)"
  wimlib-imagex export "${src}" "${EDITION_INDEX}" "${tmp}" "${opts[@]}" >/dev/null || die "wimlib-imagex export failed for ${img}"

  # Test-only hook, documented for the test suite: damage the export on purpose.
  if [[ "${WIN11MACOS_TEST_CORRUPT_TRIM:-}" == "1" ]]; then
    warn "TEST ONLY: WIN11MACOS_TEST_CORRUPT_TRIM=1 is set; damaging the trimmed image"
    printf 'corrupt\n' > "${work}/.trim-corrupt.txt"
    wimlib-imagex update "${tmp}" 1 --command="add ${work}/.trim-corrupt.txt /trim-corrupt.txt" >/dev/null || die "test corruption failed"
    rm -f -- "${work}/.trim-corrupt.txt"
  fi

  if ! printf '%s\n' "${WIM_EDITIONS_PY}" | python3 - verify "${src}" "${EDITION_INDEX}" "${tmp}"; then
    rm -f -- "${tmp}"
    die "trimmed ${img} does not match the original index ${EDITION_INDEX}; build stopped"
  fi
  mv -f -- "${tmp}" "${src}"
  after="$(file_size "${src}")"
  log "Trim: ${img} now has 1 image; size ${before} -> ${after} bytes (saved $((before - after)) bytes)"
}

apply_edition_unattend() {
  local work="$1"
  [[ -n "${EDITION}" ]] || return 0
  printf '%s\n' "${SET_EDITION_PY}" | python3 - "${work}/autounattend.xml" "${EDITION_NAME}" || die "could not set the edition in the staged autounattend.xml"
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -- "$1" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available"
  fi
}

file_size() {
  if stat -c %s -- "$1" >/dev/null 2>&1; then
    stat -c %s -- "$1"
  else
    stat -f %z -- "$1"
  fi
}

abspath() {
  # Absolute path of a (possibly not yet existing) file; parent dir must exist or be creatable.
  local p="$1" dir base
  dir="$(dirname -- "${p}")"
  base="$(basename -- "${p}")"
  mkdir -p -- "${dir}"
  printf '%s/%s\n' "$(cd -- "${dir}" && pwd -P)" "${base}"
}

# Find a path relative to a root, case-insensitively. Prints the real relative path.
find_ci() {
  local rel="$2" cur="$1" comp found
  local -a comps=()
  local IFS='/'
  read -r -a comps <<< "${rel}"
  unset IFS
  local out=""
  for comp in "${comps[@]}"; do
    [[ -n "${comp}" ]] || continue
    found=""
    if [[ -e "${cur}/${comp}" ]]; then
      found="${comp}"
    else
      local entry
      while IFS= read -r -d '' entry; do
        entry="${entry##*/}"
        if [[ "$(lower "${entry}")" == "$(lower "${comp}")" ]]; then found="${entry}"; break; fi
      done < <(find "${cur}" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
    fi
    [[ -n "${found}" ]] || return 1
    cur="${cur}/${found}"
    if [[ -z "${out}" ]]; then out="${found}"; else out="${out}/${found}"; fi
  done
  printf '%s\n' "${out}"
}

extract_iso() {
  local iso="$1" dest="$2"
  mkdir -p -- "${dest}"
  if command -v 7z >/dev/null 2>&1; then
    log "Extracting with 7z"
    7z x -y -bso0 -bsp0 "-o${dest}" "${iso}" >/dev/null || die "7z failed to extract ${iso}"
  elif command -v bsdtar >/dev/null 2>&1; then
    log "Extracting with bsdtar"
    bsdtar -xf "${iso}" -C "${dest}" || die "bsdtar failed to extract ${iso}"
  elif command -v xorriso >/dev/null 2>&1; then
    log "Extracting with xorriso -osirrox"
    xorriso -osirrox on -indev "${iso}" -extract / "${dest}" >/dev/null 2>&1 \
      || die "xorriso failed to extract ${iso}"
  else
    die "no extraction tool found. Install 7-Zip (7z), bsdtar, or xorriso"
  fi
  chmod -R u+rwx -- "${dest}" || die "could not make extracted files writable"
}

select_engine() {
  case "${ENGINE}" in
    auto)
      if command -v genisoimage >/dev/null 2>&1; then USED_ENGINE="genisoimage"
      elif command -v xorriso >/dev/null 2>&1; then USED_ENGINE="xorriso"
      else die "neither genisoimage nor xorriso is installed (apt-get install genisoimage xorriso)"
      fi ;;
    genisoimage)
      command -v genisoimage >/dev/null 2>&1 || die "genisoimage requested but not installed"
      USED_ENGINE="genisoimage" ;;
    xorriso)
      command -v xorriso >/dev/null 2>&1 || die "xorriso requested but not installed"
      USED_ENGINE="xorriso" ;;
  esac
  log "Repacker: ${USED_ENGINE}"
}

apply_build_params() {
  local unattend="$1" kitjson="$2"
  [[ -n "${KIT_USERNAME}${KIT_LOCALE}${KIT_THEME}${KIT_AGENT}" ]] || return 0
  command -v python3 >/dev/null 2>&1 || die "python3 is required for build parameters"
  python3 - "${unattend}" "${kitjson}" "${KIT_USERNAME}" "${KIT_LOCALE}" "${KIT_THEME}" "${KIT_AGENT}" <<'PY'
import json, re, sys
unattend, kitjson, username, locale, theme, agent = sys.argv[1:7]

def read(p):
    with open(p, "r", encoding="utf-8-sig") as f:
        return f.read()

def write(p, s):
    with open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

xml = read(unattend)
changed = []

def placeholder(text, name, value):
    token = "{{" + name + "}}"
    if value and token in text:
        return text.replace(token, value), True
    return text, False

xml, hit = placeholder(xml, "KIT_USERNAME", username)
if hit:
    changed.append("username placeholder")
elif username:
    new, n = re.subn(
        r"(<LocalAccount\b[^>]*>.*?<Name>)[^<]*(</Name>)",
        lambda m: m.group(1) + username + m.group(2),
        xml, count=1, flags=re.S)
    new = re.sub(
        r"(<LocalAccount\b[^>]*>.*?<DisplayName>)[^<]*(</DisplayName>)",
        lambda m: m.group(1) + username + m.group(2),
        new, count=1, flags=re.S)
    if n == 0:
        sys.exit("autounattend.xml has no <LocalAccount><Name> to set --username")
    xml = new
    changed.append("LocalAccount name")

xml, hit = placeholder(xml, "KIT_LOCALE", locale)
if hit:
    changed.append("locale placeholder")
elif locale:
    tags = "SetupUILanguage|InputLocale|SystemLocale|UILanguage|UserLocale"
    pat = re.compile(r"(<(" + tags + r")>)\s*[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*\s*(</\2>)")
    xml, n = pat.subn(lambda m: m.group(1) + locale + m.group(3), xml)
    # <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage> is covered by UILanguage.
    if n == 0:
        sys.exit("autounattend.xml has no locale elements to set --locale")
    changed.append("locale (%d values)" % n)

write(unattend, xml)

import os
if os.path.exists(kitjson):
    raw = read(kitjson)
    raw2, h1 = placeholder(raw, "KIT_THEME", theme)
    raw2, h2 = placeholder(raw2, "KIT_AGENT_CONTROL", agent)
    data = json.loads(raw2)
    if theme and not h1:
        data["theme"] = theme
    if agent and not h2:
        ac = data.get("agentControl")
        if not isinstance(ac, dict):
            ac = {}
        ac["enabled"] = (agent == "true")
        data["agentControl"] = ac
    if theme or agent:
        write(kitjson, json.dumps(data, indent=2) + "\n")
        changed.append("kit.json")
elif theme or agent:
    print("[build-iso] WARNING: kit.json not found in overlay; --theme/--agent-control not applied", file=sys.stderr)

print("[build-iso] Build parameters applied to: " + (", ".join(changed) if changed else "nothing"))
PY
}

merge_overlay() {
  local work="$1"
  local ov_unattend ov_oem sources_rel oem_name dest_oem
  [[ -d "${OVERLAY_DIR}" ]] || die "overlay directory not found: ${OVERLAY_DIR}"
  ov_unattend="${OVERLAY_DIR}/autounattend.xml"
  [[ -f "${ov_unattend}" ]] || die "overlay is missing autounattend.xml: ${ov_unattend}"
  if [[ -L "${ov_unattend}" ]]; then
    die "overlay autounattend.xml is a symbolic link; refusing to copy it"
  fi
  python3 "${SCRIPT_DIR}/check-baseline-release.py" --root "${KIT_ROOT}" --overlay "${OVERLAY_DIR}" || die "Test-only baseline answer file guard failed"
  ov_oem="${OVERLAY_DIR}/sources/\$OEM\$"
  [[ -d "${ov_oem}" ]] || die "overlay is missing sources/\$OEM\$/: ${ov_oem}"

  cp -f -- "${ov_unattend}" "${work}/autounattend.xml"

  sources_rel="$(find_ci "${work}" "sources" || true)"
  [[ -n "${sources_rel}" ]] || sources_rel="sources"
  mkdir -p -- "${work}/${sources_rel}"
  oem_name="$(find_ci "${work}/${sources_rel}" "\$OEM\$" || true)"
  if [[ -n "${oem_name}" ]]; then
    log "Source ISO already has sources/\$OEM\$; merging without deleting existing content"
  else
    oem_name="\$OEM\$"
  fi
  dest_oem="${work}/${sources_rel}/${oem_name}"
  mkdir -p -- "${dest_oem}"
  cp -Rf -- "${ov_oem}/." "${dest_oem}/"
  chmod -R u+rwX -- "${dest_oem}" "${work}/autounattend.xml"

  local kitjson
  kitjson="$(find_ci "${dest_oem}" "\$1/Win11MacOS/kit.json" || true)"
  if [[ -n "${kitjson}" ]]; then kitjson="${dest_oem}/${kitjson}"; else kitjson="${dest_oem}/\$1/Win11MacOS/kit.json"; fi
  apply_build_params "${work}/autounattend.xml" "${kitjson}"
}

has_large_file() {
  local f
  f="$(find "$1" -type f -size +4095M -print -quit 2>/dev/null || true)"
  [[ -n "${f}" ]]
}

repack() {
  local work="$1" out="$2"
  local -a large=()
  rm -f -- "${out}"
  if [[ "${USED_ENGINE}" == "genisoimage" ]]; then
    if has_large_file "${work}"; then
      large=(-allow-limited-size)
      log "File larger than 4 GB detected; adding -allow-limited-size"
    fi
    # DESIGN.md 4.2: never pass -eltorito-platform efi to genisoimage.
    genisoimage -o "${out}" \
      -iso-level 3 -udf "${large[@]}" \
      -J -joliet-long -r \
      -V "WIN11_MACOS" \
      -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
      -eltorito-alt-boot -e "${EFI_IMAGE_REL}" -no-emul-boot \
      "${work}" || die "genisoimage failed"
  else
    warn "xorriso fallback: output is ISO9660 level 3 without a UDF bridge"
    xorriso -as mkisofs -o "${out}" \
      -iso-level 3 -J -joliet-long -r -V "WIN11_MACOS" \
      -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
      -eltorito-alt-boot -e "${EFI_IMAGE_REL}" -no-emul-boot \
      "${work}" || die "xorriso failed"
  fi
  [[ -s "${out}" ]] || die "repacker produced no output"
}

# Compare every file under the overlay $OEM$ tree with the same path in the extracted ISO.
compare_oem_tree() {
  local ov_oem="$1" extracted_oem="$2" problems=0 count=0 f rel
  while IFS= read -r -d '' f; do
    rel="${f#"${ov_oem}"/}"
    count=$((count + 1))
    if [[ ! -f "${extracted_oem}/${rel}" ]]; then
      warn "missing in ISO: sources/\$OEM\$/${rel}"
      problems=$((problems + 1))
    elif [[ "$(sha256_of "${f}")" != "$(sha256_of "${extracted_oem}/${rel}")" ]]; then
      warn "checksum mismatch in ISO: sources/\$OEM\$/${rel}"
      problems=$((problems + 1))
    fi
  done < <(find "${ov_oem}" -type f -print0)
  if [[ "${count}" -eq 0 ]]; then
    warn "overlay sources/\$OEM\$ contains no files"
    problems=$((problems + 1))
  fi
  log "Checked ${count} overlay \$OEM\$ files"
  return "${problems}"
}

verify_iso() {
  local iso="$1" reference_work="$2"
  local fails=0 report efi_expected
  command -v xorriso >/dev/null 2>&1 || die "--verify needs xorriso (El Torito report)"
  [[ -f "${iso}" ]] || die "ISO to verify not found: ${iso}"

  report="$(xorriso -indev "${iso}" -report_el_torito plain 2>/dev/null || true)"
  if grep -Eq 'El Torito boot img : +1 +BIOS' <<< "${report}" \
     && grep -Eq 'El Torito img path : +1 +/[Bb][Oo][Oo][Tt]/[Ee][Tt][Ff][Ss][Bb][Oo][Oo][Tt]\.[Cc][Oo][Mm]' <<< "${report}"; then
    log "El Torito image 1: BIOS boot/etfsboot.com OK"
  else
    warn "El Torito BIOS boot entry missing or not boot/etfsboot.com"; fails=$((fails + 1))
  fi
  efi_expected="${EFI_IMAGE_REL//\//\\/}"
  if grep -Eq 'El Torito boot img : +2 +UEFI' <<< "${report}" \
     && grep -Eiq "El Torito img path : +2 +/${efi_expected}" <<< "${report}"; then
    log "El Torito image 2: UEFI ${EFI_IMAGE_REL} OK"
  elif [[ "${VERIFY_ONLY}" -eq 1 ]] && grep -Eq 'El Torito boot img : +2 +UEFI' <<< "${report}" \
     && grep -Eiq 'El Torito img path : +2 +/efi/microsoft/boot/efisys(_noprompt)?\.bin' <<< "${report}"; then
    log "El Torito image 2: UEFI efisys image OK"
  else
    warn "El Torito UEFI boot entry missing or not ${EFI_IMAGE_REL}"; fails=$((fails + 1))
  fi

  if command -v 7z >/dev/null 2>&1 && 7z l -slt "${iso}" 2>/dev/null | grep -Eq '^Type = Udf'; then
    log "UDF bridge present (7z reports Type = Udf)"
  elif grep -aq 'NSR02' -- "${iso}"; then
    log "UDF bridge present (NSR02 descriptor)"
  else
    warn "no UDF bridge detected (expected for the xorriso fallback, not for genisoimage)"
  fi

  VERIFY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/win11macos-verify.XXXXXX")"
  OWNED_VERIFY_DIR="$VERIFY_DIR"
  extract_iso "${iso}" "${VERIFY_DIR}"

  local unattend oem_rel
  unattend="$(find_ci "${VERIFY_DIR}" "autounattend.xml" || true)"
  if [[ -n "${unattend}" ]]; then
    log "autounattend.xml present in ISO"
    if [[ -n "${reference_work}" ]]; then
      if [[ "$(sha256_of "${VERIFY_DIR}/${unattend}")" == "$(sha256_of "${reference_work}/autounattend.xml")" ]]; then
        log "autounattend.xml checksum matches the injected copy"
      else
        warn "autounattend.xml checksum differs from the injected copy"; fails=$((fails + 1))
      fi
    elif [[ -f "${OVERLAY_DIR}/autounattend.xml" && -z "${KIT_USERNAME}${KIT_LOCALE}" ]]; then
      if [[ "$(sha256_of "${VERIFY_DIR}/${unattend}")" == "$(sha256_of "${OVERLAY_DIR}/autounattend.xml")" ]]; then
        log "autounattend.xml checksum matches the overlay"
      else
        warn "autounattend.xml differs from the overlay (build parameters may have been used)"
      fi
    fi
    if command -v xmllint >/dev/null 2>&1; then
      if xmllint --noout "${VERIFY_DIR}/${unattend}" 2>/dev/null; then
        log "autounattend.xml is well-formed XML"
      else
        warn "autounattend.xml is not well-formed XML"; fails=$((fails + 1))
      fi
    fi
  else
    warn "autounattend.xml missing from ISO"; fails=$((fails + 1))
  fi

  oem_rel="$(find_ci "${VERIFY_DIR}" "sources/\$OEM\$" || true)"
  if [[ -n "${oem_rel}" && -d "${VERIFY_DIR}/${oem_rel}" ]]; then
    log "sources/\$OEM\$ present in ISO"
    local setup_complete kit_root_rel
    setup_complete="$(find_ci "${VERIFY_DIR}/${oem_rel}" "\$\$/Setup/Scripts/SetupComplete.cmd" || true)"
    kit_root_rel="$(find_ci "${VERIFY_DIR}/${oem_rel}" "\$1/Win11MacOS" || true)"
    if [[ -n "${setup_complete}" ]]; then
      log "sources/\$OEM\$/\$\$/Setup/Scripts/SetupComplete.cmd present"
    else
      warn "SetupComplete.cmd missing under sources/\$OEM\$/\$\$/Setup/Scripts"; fails=$((fails + 1))
    fi
    if [[ -n "${kit_root_rel}" ]]; then
      log "sources/\$OEM\$/\$1/Win11MacOS present"
    else
      warn "sources/\$OEM\$/\$1/Win11MacOS missing"; fails=$((fails + 1))
    fi
    if [[ -d "${OVERLAY_DIR}/sources/\$OEM\$" ]]; then
      local p=0
      compare_oem_tree "${OVERLAY_DIR}/sources/\$OEM\$" "${VERIFY_DIR}/${oem_rel}" || p=$?
      if [[ "${p}" -eq 0 ]]; then
        log "All overlay \$OEM\$ files present with matching checksums"
      elif [[ -n "${KIT_THEME}${KIT_AGENT}" || "${VERIFY_ONLY}" -eq 1 ]]; then
        warn "${p} \$OEM\$ file(s) differ from the overlay (expected only if --theme/--agent-control was used)"
      else
        fails=$((fails + p))
      fi
    fi
  else
    warn "sources/\$OEM\$ missing from ISO"; fails=$((fails + 1))
  fi

  if [[ -n "${reference_work}" ]]; then
    local img
    for img in install.wim install.esd; do
      local a b
      a="$(find_ci "${reference_work}" "sources/${img}" || true)"
      [[ -n "${a}" ]] || continue
      b="$(find_ci "${VERIFY_DIR}" "sources/${img}" || true)"
      if [[ -z "${b}" ]]; then
        warn "sources/${img} missing from output ISO"; fails=$((fails + 1))
      elif [[ "$(file_size "${reference_work}/${a}")" == "$(file_size "${VERIFY_DIR}/${b}")" ]]; then
        log "sources/${img} size preserved ($(file_size "${VERIFY_DIR}/${b}") bytes)"
      else
        warn "sources/${img} size changed"; fails=$((fails + 1))
      fi
    done
  fi

  chmod -R u+rwx -- "${VERIFY_DIR}" 2>/dev/null || true
  rm -rf -- "${VERIFY_DIR}"
  VERIFY_DIR=""
  return "${fails}"
}

main() {
  parse_args "$@"
  validate_params

  if [[ -z "${OUT_ISO}" ]]; then
    OUT_ISO="${KIT_ROOT}/artifacts/Win11-macOS-Edition.iso"
  fi

  if [[ "${VERIFY_ONLY}" -eq 1 ]]; then
    local vf=0
    OUT_ISO="$(abspath "${OUT_ISO}")"
    verify_iso "${OUT_ISO}" "" || vf=$?
    if [[ "${vf}" -eq 0 ]]; then log "Verification passed: ${OUT_ISO}"; exit 0; fi
    die "verification failed with ${vf} problem(s): ${OUT_ISO}"
  fi

  [[ -n "${SRC_ISO}" ]] || { usage >&2; die "--input is required"; }
  [[ -f "${SRC_ISO}" ]] || die "input ISO not found: ${SRC_ISO}"
  SRC_ISO="$(cd -- "$(dirname -- "${SRC_ISO}")" && pwd -P)/$(basename -- "${SRC_ISO}")"
  OUT_ISO="$(abspath "${OUT_ISO}")"
  [[ "${SRC_ISO}" != "${OUT_ISO}" ]] || die "output must not overwrite the input ISO"

  if [[ -n "${EXPECTED_SHA256}" ]]; then
    local actual
    actual="$(sha256_of "${SRC_ISO}")"
    if [[ "$(lower "${actual}")" != "$(lower "${EXPECTED_SHA256}")" ]]; then
      die "source ISO SHA-256 mismatch: expected ${EXPECTED_SHA256}, got ${actual}"
    fi
    log "Source ISO SHA-256 matches"
  fi

  select_engine

  WORK="$(mktemp -d "${TMPDIR:-/tmp}/win11macos-build.XXXXXX")"
  OWNED_WORK="$WORK"
  extract_iso "${SRC_ISO}" "${WORK}"

  local install_img boot_img efi_img
  install_img="$(find_ci "${WORK}" "sources/install.wim" || true)"
  [[ -n "${install_img}" ]] || install_img="$(find_ci "${WORK}" "sources/install.esd" || true)"
  [[ -n "${install_img}" ]] || die "input is not a Windows installation ISO: sources/install.wim or sources/install.esd not found"
  boot_img="$(find_ci "${WORK}" "boot/etfsboot.com" || true)"
  [[ -n "${boot_img}" ]] || die "input ISO is missing boot/etfsboot.com (BIOS boot image)"
  efi_img="$(find_ci "${WORK}" "efi/microsoft/boot/efisys.bin" || true)"
  [[ -n "${efi_img}" ]] || die "input ISO is missing efi/microsoft/boot/efisys.bin (UEFI boot image)"
  log "Input looks like a Windows installation ISO (${install_img})"

  if [[ -n "${EDITION}" ]]; then
    resolve_edition "${WORK}/${install_img}"
    if [[ "${TRIM_EDITIONS}" -eq 1 ]]; then
      trim_editions "${WORK}" "${install_img}"
    fi
  fi

  if [[ "${NO_PROMPT}" -eq 1 ]]; then
    local noprompt
    noprompt="$(find_ci "${WORK}" "efi/microsoft/boot/efisys_noprompt.bin" || true)"
    [[ -n "${noprompt}" ]] || die "--no-prompt requested but efi/microsoft/boot/efisys_noprompt.bin is not in the source ISO"
    EFI_IMAGE_REL="${noprompt}"
    log "UEFI boot image: ${EFI_IMAGE_REL} (no prompt)"
  else
    EFI_IMAGE_REL="${efi_img}"
  fi

  # Boot image paths are passed relative to the ISO root; they must be the canonical names.
  [[ "${boot_img}" == "boot/etfsboot.com" ]] || warn "BIOS boot image has unusual case: ${boot_img}"

  merge_overlay "${WORK}"
  apply_edition_unattend "${WORK}"
  stage_drivers "${WORK}"
  repack "${WORK}" "${OUT_ISO}"

  local vf=0
  verify_iso "${OUT_ISO}" "${WORK}" || vf=$?
  if [[ "${vf}" -ne 0 ]]; then
    rm -f -- "${OUT_ISO}"
    die "verification failed with ${vf} problem(s); output removed"
  fi

    local sum
  sum="$(sha256_of "${OUT_ISO}")"
  printf '%s  %s\n' "${sum}" "$(basename -- "${OUT_ISO}")" > "${OUT_ISO}.sha256"
  log "Wrote ${OUT_ISO}"
  log "SHA-256 ${sum}  (saved to ${OUT_ISO}.sha256)"
  log "Done. Flash with Rufus/Ventoy or boot it in a VM."
}

main "$@"
