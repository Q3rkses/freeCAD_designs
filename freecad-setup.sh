#!/usr/bin/env bash
# FreeCAD (AppImage) with a working 3Dconnexion SpaceMouse, in one go.
#
#   ./freecad-setup.sh                 install, or update to the latest release
#   ./freecad-setup.sh --no-buttons    skip the interactive button mapping
#   ./freecad-setup.sh --buttons-only  only (re)map the SpaceMouse buttons
#   ./freecad-setup.sh --keep-backup   keep the snap backup after a successful run
#
# Steps
#   1. spacenavd: installs the SpaceMouse daemon (apt, dnf, pacman, zypper) and
#      enables it. Applications reach the device through its socket /run/spnav.sock.
#   2. AppImage: downloads the latest official FreeCAD AppImage to ~/Applications,
#      checks it contains libspnav, removes older FreeCAD AppImages there, and
#      installs a menu entry with the FreeCAD icon (rofi, wofi, GNOME, KDE, ...).
#   3. Snap: if the FreeCAD snap is installed (built without SpaceMouse support),
#      backs up ~/snap/freecad, removes the snap, and ports its settings, addons,
#      CAM tools and preference packs into the AppImage FreeCAD (snap paths fixed).
#   4. Buttons: asks you to press each SpaceMouse button and maps it to a FreeCAD
#      command (views, fit, undo/redo, a real rotation lock via a small macro).
#   5. Deletes the snap backup if everything above succeeded.
#
# Only touches: the FreeCAD snap and its ~/snap/freecad, FreeCAD AppImages in
# ~/Applications, FreeCAD's config/data dirs (~/.config/FreeCAD, ~/.local/share/FreeCAD),
# its menu entry and icon. Replaced files are kept as *.before-port / *.before-buttons.
# Your FreeCAD documents are never touched.
set -euo pipefail

do_buttons=1; buttons_only=0; keep_backup=0
for arg in "$@"; do
  case $arg in
    --no-buttons) do_buttons=0 ;;
    --buttons-only) buttons_only=1 ;;
    --keep-backup) keep_backup=1 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option $arg (see --help)"; exit 1 ;;
  esac
done

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*"; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*"; exit 1; }

apps=~/Applications
appimage=$apps/FreeCAD.AppImage
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if pgrep -x -i freecad >/dev/null 2>&1; then
  die "FreeCAD is running, close it first (it rewrites its settings when it exits)"
fi

# Extracts the few files needed from an AppImage (no FUSE needed); sets $mnt
extract_from_appimage() {
  local p
  mkdir -p "$work/extract"
  for p in 'org.freecad.FreeCAD.desktop' 'org.freecad.FreeCAD.svg' 'usr/lib/libspnav.so*' \
           'usr/share/icons/hicolor/*/apps/org.freecad.FreeCAD.png'; do
    (cd "$work/extract" && "$1" --appimage-extract "$p" >/dev/null 2>&1) || true
  done
  mnt=$work/extract/squashfs-root
  [[ -f "$mnt/org.freecad.FreeCAD.desktop" ]] || die "could not read $1 (broken download? delete it and rerun)"
}

# Asks the AppImage FreeCAD for its (versioned) config, data and macro dirs
probe_dirs() {
  local probe=$work/probe.py answer=$work/probe.out
  cat > "$probe" <<EOF
import FreeCAD
with open("$answer", "w") as f:
    f.write("CONFIG=" + FreeCAD.getUserConfigDir() + "\\n")
    f.write("DATA=" + FreeCAD.getUserAppDataDir() + "\\n")
    f.write("MACRO=" + FreeCAD.getUserMacroDir(True) + "\\n")
EOF
  timeout -k 10 120 "$appimage" freecadcmd "$probe" </dev/null >/dev/null 2>&1 || true
  config=$(sed -n 's/^CONFIG=//p' "$answer" 2>/dev/null | head -1); config=${config%/}
  data=$(sed -n 's/^DATA=//p' "$answer" 2>/dev/null | head -1); data=${data%/}
  macro=$(sed -n 's/^MACRO=//p' "$answer" 2>/dev/null | head -1); macro=${macro%/}
  [[ -n "$config" && -n "$data" ]] || die "could not ask FreeCAD for its settings dirs"
  macro=${macro:-$data/Macro}
  mkdir -p "$config" "$data" "$macro"
}

map_buttons() {
  [[ -t 0 ]] || { warn "no terminal, skipping the button mapping"; return 0; }
  say "SpaceMouse buttons"
  [[ -f "$config/user.cfg" ]] || die "no $config/user.cfg"
  python3 "$work/buttons.py" --config "$config/user.cfg" --macro-dir "$macro"
}

# the interactive button mapper, written to a temp file when needed
write_button_tool() {
cat > "$work/buttons.py" <<'PYEOF'
#!/usr/bin/env python3
"""Maps SpaceMouse buttons to FreeCAD commands.

You press each button when asked; the script records the number spacenavd
reports for it and writes the mapping into FreeCAD's user.cfg. That way it works
whatever numbering the driver uses, on any machine and any 3Dconnexion model.

Run by freecad-setup.sh (embedded there). Standalone use:
    buttons.py                  interactive, FreeCAD's newest user.cfg
    buttons.py --config FILE    a specific user.cfg (--macro-dir DIR for its macro dir)
    buttons.py --test           only print button numbers as you press

FreeCAD must be closed (it rewrites user.cfg on exit). The old file is kept as
user.cfg.before-buttons. Change the layout in LAYOUT below (in freecad-setup.sh), or later in
FreeCAD under Tools > Customize > Spaceball Buttons.

Alt, Shift and Ctrl are modifier keys on the device. FreeCAD commands cannot act
as modifiers, so they are left unmapped unless you give them a command here.

The lock button gets a real rotation lock: FreeCAD has no command for it, so the
script installs a small macro (SpaceMouse_RotationLock.FCMacro) that toggles
"Enable Rotations" (Tools > Customize > Spaceball Motion) and registers it as a
macro command. FreeCAD rereads that setting on every motion of the cap, so the
lock takes effect at once; the status bar says whether rotation is on or locked.
"""
import argparse
import glob
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET

# button label on the device -> FreeCAD command ("" = leave unmapped)
LAYOUT = [
    ("Menu", "Std_DlgCustomize"),          # opens the dialog where buttons are set
    ("Fit", "Std_ViewFitAll"),
    ("T (top)", "Std_ViewTop"),
    ("R (right)", "Std_ViewRight"),
    ("F (front)", "Std_ViewFront"),
    ("rotate view (round arrow)", "Std_ViewRotateRight"),
    ("1", "Std_ViewIsometric"),
    ("2", "Std_ViewFitSelection"),
    ("3", "Std_Undo"),
    ("4", "Std_Redo"),
    ("Esc", "Std_SelBack"),                # step back in the selection history
    ("Alt", ""),
    ("Shift", ""),
    ("Ctrl", ""),
    ("lock (rotation lock)", "macro:rotation_lock"),
]

# macros the layout can use as "macro:<key>": file name, menu text, code
MACROS = {
    "rotation_lock": ("SpaceMouse_RotationLock.FCMacro", "SpaceMouse rotation lock", """\
# Toggles SpaceMouse rotation (Tools > Customize > Spaceball Motion > Enable Rotations).
# Installed by spacemouse-freecad-buttons.py.
import FreeCAD
params = FreeCAD.ParamGet("User parameter:BaseApp/Spaceball/Motion")
enabled = not params.GetBool("Rotations", True)
params.SetBool("Rotations", enabled)
message = "SpaceMouse rotation " + ("on" if enabled else "LOCKED (pan and zoom only)")
FreeCAD.Console.PrintMessage(message + "\\n")
try:
    import FreeCADGui
    FreeCADGui.getMainWindow().statusBar().showMessage(message, 3000)
except Exception:
    pass
"""),
}

SOCKETS = ["/run/spnav.sock", "/var/run/spnav.sock"]
EVENT = struct.Struct("8i")  # spacenavd protocol 0: type (0 motion, 1 press, 2 release), data...


def connect():
    for path in SOCKETS:
        if os.path.exists(path):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(path)
            return s
    sys.exit("spacenavd is not running (no /run/spnav.sock): sudo systemctl start spacenavd")


def presses(sock, timeout):
    """Yields button numbers of presses; None if the user pressed Enter or on timeout."""
    buf = b""
    while True:
        ready, _, _ = select.select([sock, sys.stdin], [], [], timeout)
        if not ready:
            yield None
            continue
        if sys.stdin in ready:
            sys.stdin.readline()
            yield None
            continue
        chunk = sock.recv(4096)
        if not chunk:
            sys.exit("spacenavd closed the connection")
        buf += chunk
        while len(buf) >= EVENT.size:
            data = EVENT.unpack(buf[:EVENT.size])
            buf = buf[EVENT.size:]
            if data[0] == 1:
                yield data[1]


def find_config():
    cfgs = sorted(glob.glob(os.path.expanduser("~/.config/FreeCAD/*/user.cfg")) +
                  glob.glob(os.path.expanduser("~/.config/FreeCAD/user.cfg")) +
                  glob.glob(os.path.expanduser("~/.FreeCAD/user.cfg")),
                  key=os.path.getmtime)
    if not cfgs:
        sys.exit("no FreeCAD user.cfg found, start and close FreeCAD once, or pass --config")
    return cfgs[-1]


def group(parent, name):
    for child in parent.findall("FCParamGroup"):
        if child.get("Name") == name:
            return child
    return ET.SubElement(parent, "FCParamGroup", Name=name)


MACRO_DIR = None  # set by --macro-dir


def macro_dir(cfg_path, root):
    """FreeCAD's user macro dir: the MacroPath setting, else the versioned default
    (~/.config/FreeCAD/<v>/user.cfg -> ~/.local/share/FreeCAD/<v>/Macro)."""
    if MACRO_DIR:
        return MACRO_DIR
    for text in root.iter("FCText"):
        if text.get("Name") == "MacroPath" and text.text and os.path.isdir(text.text):
            return text.text
    version = os.path.basename(os.path.dirname(cfg_path))
    data = os.path.expanduser("~/.local/share/FreeCAD")
    return os.path.join(data, version, "Macro") if version.startswith("v") else os.path.join(data, "Macro")


def install_macro(cfg_path, root, key):
    """Writes the macro file and registers it as a Std_Macro_<n> command; returns the command name."""
    filename, menu, code = MACROS[key]
    folder = macro_dir(cfg_path, root)
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, filename), "w") as f:
        f.write(code)
    macros = root
    for name in ["Root", "BaseApp", "Macro", "Macros"]:
        macros = group(macros, name)
    existing = {g.get("Name"): g for g in macros.findall("FCParamGroup")}
    for name, g in existing.items():  # reuse the command if it is registered already
        if any(t.get("Name") == "Script" and t.text == filename for t in g.findall("FCText")):
            return name
    n = 0
    while f"Std_Macro_{n}" in existing:
        n += 1
    g = ET.SubElement(macros, "FCParamGroup", Name=f"Std_Macro_{n}")
    for field, value in [("Script", filename), ("Menu", menu), ("Tooltip", menu), ("WhatsThis", menu),
                         ("Statustip", menu), ("Pixmap", ""), ("Accel", "")]:
        ET.SubElement(g, "FCText", Name=field).text = value
    ET.SubElement(g, "FCBool", Name="System", Value="0")
    return f"Std_Macro_{n}"


def write_mapping(path, mapping):
    tree = ET.parse(path)
    for number, (label, command) in mapping.items():
        if command.startswith("macro:"):
            name = install_macro(path, tree.getroot(), command[len("macro:"):])
            mapping[number] = (label, name)
            print(f"  {label}: macro installed as {name}")
    node = tree.getroot()
    for name in ["Root", "BaseApp", "Spaceball", "Buttons"]:
        node = group(node, name)
    node.clear()
    node.set("Name", "Buttons")
    for number, (label, command) in sorted(mapping.items()):
        g = ET.SubElement(node, "FCParamGroup", Name=str(number))
        ET.SubElement(g, "FCText", Name="Command").text = command
        ET.SubElement(g, "FCText", Name="Description").text = label
    shutil.copy2(path, path + ".before-buttons")
    ET.indent(tree, "  ")
    tree.write(path, encoding="UTF-8", xml_declaration=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", help="FreeCAD user.cfg to change")
    ap.add_argument("--macro-dir", help="FreeCAD's user macro dir")
    ap.add_argument("--test", action="store_true", help="only print the numbers of pressed buttons")
    args = ap.parse_args()
    global MACRO_DIR
    MACRO_DIR = args.macro_dir

    sock = connect()
    if args.test:
        print("Press buttons, Ctrl+C to stop.")
        for number in presses(sock, None):
            if number is not None:
                print(f"button {number}")
        return

    if subprocess.run(["pgrep", "-x", "-i", "freecad"], capture_output=True).returncode == 0:
        sys.exit("FreeCAD is running, close it first (it overwrites user.cfg when it exits)")
    path = args.config or find_config()
    print(f"FreeCAD settings: {path}")
    print("Press each button when asked. Enter skips a button (e.g. if your model lacks it).\n")

    mapping = {}
    events = presses(sock, None)
    for label, command in LAYOUT:
        print(f"  press  {label:<28}", end="", flush=True)
        number = next(events)
        if number is None:
            print("skipped")
            continue
        if number in mapping:
            print(f"button {number} again, already used for {mapping[number][0]}; skipped")
            continue
        mapping[number] = (label, command)
        print(f"button {number:>2}  ->  {command or '(unmapped)'}")

    if not mapping:
        sys.exit("nothing recorded, user.cfg unchanged")
    write_mapping(path, mapping)
    print(f"\nWritten. Old settings kept as {path}.before-buttons")
    print("Start FreeCAD; change commands under Tools > Customize > Spaceball Buttons.")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\naborted, user.cfg unchanged")
PYEOF
}
write_button_tool

if (( buttons_only )); then
  [[ -x "$appimage" ]] || die "no $appimage yet, run without --buttons-only first"
  probe_dirs
  map_buttons
  exit 0
fi

# --- 1. spacenavd -------------------------------------------------------------------
say "1/5  SpaceMouse daemon (spacenavd)"
if command -v spacenavd >/dev/null 2>&1 && ldconfig -p | grep -q 'libfuse.so.2'; then
  echo "already installed"
elif command -v apt-get >/dev/null; then
  # waits up to 15 min if automatic updates hold the apt lock
  sudo apt-get -o DPkg::Lock::Timeout=900 update -qq
  sudo apt-get -o DPkg::Lock::Timeout=900 install -y spacenavd
  # FUSE 2 lets AppImages run directly (libfuse2t64 on Ubuntu 24.04+)
  sudo apt-get -o DPkg::Lock::Timeout=900 install -y libfuse2t64 2>/dev/null ||
    sudo apt-get -o DPkg::Lock::Timeout=900 install -y libfuse2 2>/dev/null || true
elif command -v dnf >/dev/null; then
  sudo dnf install -y spacenavd fuse-libs
elif command -v pacman >/dev/null; then
  sudo pacman -S --needed --noconfirm spacenavd fuse2
elif command -v zypper >/dev/null; then
  sudo zypper install -y spacenavd libfuse2
else
  die "unknown package manager, install spacenavd by hand (https://spacenav.sourceforge.net)"
fi
sudo systemctl enable --now spacenavd >/dev/null 2>&1
sudo systemctl restart spacenavd   # picks up a receiver plugged in before the install
sleep 1
if lsusb 2>/dev/null | grep -q -i -E '3dconnexion|046d:c6[0-9a-f]{2}|256f:'; then
  lsusb | grep -i -E '3dconnexion|046d:c6[0-9a-f]{2}|256f:' | sed 's/^/  device: /'
else
  warn "no 3Dconnexion device found, plug in the mouse or receiver (the rest still works)"
fi
[[ -S /run/spnav.sock || -S /var/run/spnav.sock ]] && echo "  daemon running: /run/spnav.sock" ||
  warn "spacenavd socket missing, see: journalctl -u spacenavd -b"
ldconfig -p | grep -q 'libfuse.so.2' || export APPIMAGE_EXTRACT_AND_RUN=1

# --- 2. AppImage --------------------------------------------------------------------
say "2/5  FreeCAD AppImage"
arch=$(uname -m)
url=$(curl -fsSL https://api.github.com/repos/FreeCAD/FreeCAD/releases/latest |
      python3 -c "import json,sys; a=[x['browser_download_url'] for x in json.load(sys.stdin)['assets'] if x['name'].endswith('-Linux-$arch.AppImage')]; print(a[0] if a else '')")
[[ -n "$url" ]] || die "no FreeCAD AppImage for $arch in the latest release"
mkdir -p "$apps"
target=$apps/$(basename "$url")
if [[ -f "$target" ]]; then
  echo "latest release already here: $(basename "$target")"
else
  echo "downloading $(basename "$target")"
  curl -fL --progress-bar -o "$target.part" "$url"
  mv "$target.part" "$target"
fi
chmod +x "$target"
ln -sfn "$target" "$appimage"

extract_from_appimage "$target"
if ls "$mnt"/usr/lib/libspnav.so* >/dev/null 2>&1; then
  echo "  SpaceMouse support (libspnav): yes"
else
  warn "this FreeCAD build has no libspnav, the SpaceMouse will not work with it"
fi

# menu entry + icon, from the AppImage's own desktop file
icons=~/.local/share/icons/hicolor
mkdir -p "$icons/scalable/apps" ~/.local/share/applications
cp "$mnt/org.freecad.FreeCAD.svg" "$icons/scalable/apps/org.freecad.FreeCAD.svg"
for png in "$mnt"/usr/share/icons/hicolor/*/apps/org.freecad.FreeCAD.png; do
  [[ -f "$png" ]] || continue
  size=$(basename "$(dirname "$(dirname "$png")")")
  mkdir -p "$icons/$size/apps" && cp "$png" "$icons/$size/apps/"
done
desktop=~/.local/share/applications/org.freecad.FreeCAD.desktop
exec_cmd="$appimage"
[[ "${APPIMAGE_EXTRACT_AND_RUN:-}" == 1 ]] && exec_cmd="env APPIMAGE_EXTRACT_AND_RUN=1 $appimage"
sed -e "s|^Exec=.*|Exec=$exec_cmd --single-instance %F|" \
    -e "s|^Icon=.*|Icon=$icons/scalable/apps/org.freecad.FreeCAD.svg|" \
    -e "/^TryExec=/d" "$mnt/org.freecad.FreeCAD.desktop" > "$desktop"
sed -i "/^Exec=/a TryExec=$appimage" "$desktop"
rm -f ~/.local/share/applications/freecad-appimage.desktop   # older entry of this script
update-desktop-database ~/.local/share/applications 2>/dev/null || true
gtk-update-icon-cache -q -t "$icons" 2>/dev/null || true
echo "  menu entry: $desktop"

# only FreeCAD release AppImages in ~/Applications other than the current one
for old in "$apps"/FreeCAD_*-Linux-*.AppImage "$apps"/FreeCAD_*-Linux-*.AppImage.part; do
  [[ -e "$old" && "$old" != "$target" ]] || continue
  echo "  removing old version: $(basename "$old")"
  rm -f -- "$old"
done

probe_dirs
echo "  settings: $config"
echo "  data:     $data"

# --- 3. snap -> AppImage --------------------------------------------------------------
say "3/5  FreeCAD snap"
backup=""
if snap list freecad >/dev/null 2>&1; then
  if [[ -d ~/snap/freecad ]]; then
    backup=~/FreeCAD-snap-backup-$(date +%Y%m%d-%H%M%S).tar.gz
    echo "backing up ~/snap/freecad to $backup"
    tar -czf "$backup" -C ~/snap freecad
    tar -tzf "$backup" >/dev/null || die "backup is unreadable, snap left installed"
  fi
  echo "removing the FreeCAD snap"
  sudo snap remove freecad
else
  echo "not installed, nothing to remove"
fi

if [[ -n "$backup" ]]; then
  echo "porting settings from the snap"
  tar -xzf "$backup" -C "$work" --exclude='freecad/common/.cache' --exclude='freecad/common/temp'
  src=$work/freecad/common
  for cfg in user.cfg system.cfg; do
    [[ -f "$src/$cfg" ]] || continue
    [[ -f "$config/$cfg" ]] && cp -p "$config/$cfg" "$config/$cfg.before-port"
    # snap paths: macro dir -> the AppImage's, gmsh/Elmer -> dropped so FreeCAD finds its own
    sed -e "s#<FCText Name=\"MacroPath\">[^<]*</FCText>#<FCText Name=\"MacroPath\">$macro</FCText>#" \
        -e '/<FCText Name="\(gmshExe\|elmerBinaryPath\|gridBinaryPath\)">\/snap\/freecad\//d' \
        -e "s#$HOME/snap/freecad/common#$data#g" \
        "$src/$cfg" > "$config/$cfg"
    echo "  $cfg"
  done
  if cp --help 2>/dev/null | grep -q -- "--update\[=UPDATE\]"; then nc=--update=none; else nc=-n; fi
  for d in Mod Material CamAssets SavedPreferencePacks; do
    [[ -d "$src/$d" ]] || continue
    mkdir -p "$data/$d"
    cp -a $nc "$src/$d/." "$data/$d/"
    echo "  $d/ ($(find "$src/$d" -type f | wc -l) files)"
  done
  find "$src" -maxdepth 1 -type f \( -name '*.FCMacro' -o -name '*.py' \) -exec cp $nc -t "$macro" {} + 2>/dev/null || true
  if grep -q '/snap/freecad' "$config/user.cfg"; then
    warn "these settings still mention the snap, check them in Preferences:"
    grep -o '<FC[A-Za-z]* Name="[^"]*">[^<]*/snap/freecad[^<]*' "$config/user.cfg" | sed 's/^/    /'
  fi
fi

# --- 4. buttons -----------------------------------------------------------------------
say "4/5  SpaceMouse buttons"
if (( do_buttons )); then
  if grep -q '<FCParamGroup Name="Buttons">' "$config/user.cfg" 2>/dev/null; then
    read -r -p "Buttons are mapped already. Map them again? [y/N] " answer
    [[ "$answer" == [yY]* ]] && map_buttons || echo "kept the current mapping"
  else
    map_buttons
  fi
else
  echo "skipped (--no-buttons)"
fi

# --- 5. cleanup -------------------------------------------------------------------------
say "5/5  Cleanup"
if [[ -n "$backup" ]] && (( ! keep_backup )); then
  rm -f -- "$backup"
  echo "snap backup deleted (everything succeeded)"
elif [[ -n "$backup" ]]; then
  echo "snap backup kept: $backup"
else
  echo "nothing to clean up"
fi

say "Done"
echo "Start FreeCAD from your app menu/launcher, or: $appimage"
echo "Rerun this script to update FreeCAD; --buttons-only to remap the buttons."
echo "Motion tuning: Tools > Customize > Spaceball Motion."
