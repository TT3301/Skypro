#!/bin/bash
# install_vhid.sh — One-click installer for Skypro Kernel Virtual HID (Karabiner DriverKit v9.0.0)
# Every installed system path (support dir, bridge binary, logs, LaunchDaemon labels & plists)
# is UUID-randomized at install time so zero static paths exist outside /Applications/Skypro.app.
# Usage: sudo ./scripts/install_vhid.sh [--skip-activate] [--reinstall-driver] [local .pkg path]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SKIP_ACTIVATE=0
REINSTALL_DRIVER=0
PKG_ARG=""

for arg in "$@"; do
  if [[ "$arg" == "--skip-activate" ]]; then
    SKIP_ACTIVATE=1
  elif [[ "$arg" == "--reinstall-driver" ]]; then
    REINSTALL_DRIVER=1
  elif [[ "$arg" == --* ]]; then
    echo "ERROR: unknown option: $arg" >&2
    exit 1
  elif [[ -z "$PKG_ARG" ]]; then
    PKG_ARG="$arg"
  fi
done

PKG_VER="9.0.0"
PKG_NAME="Karabiner-DriverKit-VirtualHIDDevice-${PKG_VER}.pkg"
PKG_URL="https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/raw/main/dist/${PKG_NAME}"
# Pinned integrity + signing identity for Karabiner-DriverKit-VirtualHIDDevice v9.0.0.
# The download URL above is mutable; this SHA-256 and the Developer ID Installer team check in
# verify_karabiner_pkg() are the security boundary. When upgrading PKG_VER, update BOTH constants
# together after verifying the new notarized package with shasum + pkgutil --check-signature.
KARABINER_PKG_SHA256="854caad5ccd5bbcd06614bb7421b2202f328816cc3a14cb0a7fbb80c680fcc24"
KARABINER_TEAM_ID="G43BCU2T37"
KARABINER_DAEMON="/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/Applications/Karabiner-VirtualHIDDevice-Daemon.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Daemon"
KARABINER_MGR="/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
MANIFEST_PLIST="/Library/Preferences/com.skypro.app.plist"
TMP_STAGE_DIR=""
KARABINER_PKG_INSTALLED=0
PREV_KARABINER_PKG_INSTALLED=0
NEED_KARABINER_PKG=0
PKG_STAGED=""
BRIDGE_SRC=""
SUPPORT_DIR=""
LOG_DIR=""
KPLIST=""
BPLIST=""
SUPPORT_DIR_CREATED=0
LOG_DIR_CREATED=0
KPLIST_CREATED=0
BPLIST_CREATED=0
MANIFEST_UUID_WRITTEN=0

cleanup_tmp() {
  if [[ -n "${TMP_STAGE_DIR:-}" && -d "${TMP_STAGE_DIR:-}" ]]; then
    rm -rf -- "$TMP_STAGE_DIR" || true
  fi
}

# Clean up only paths created by this run if it fails before the final manifest records them.
cleanup_failed_install() {
  local rc="$1"
  [[ "$rc" -ne 0 ]] || return 0
  [[ "$MANIFEST_UUID_WRITTEN" -eq 0 ]] || return 0
  if [[ "$BPLIST_CREATED" -eq 1 && -n "$BPLIST" ]]; then
    launchctl bootout system "$BPLIST" 2>/dev/null || true
    rm -f -- "$BPLIST" || true
  fi
  if [[ "$KPLIST_CREATED" -eq 1 && -n "$KPLIST" ]]; then
    launchctl bootout system "$KPLIST" 2>/dev/null || true
    rm -f -- "$KPLIST" || true
  fi
  if [[ "$LOG_DIR_CREATED" -eq 1 && -n "$LOG_DIR" ]]; then
    rm -rf -- "$LOG_DIR" || true
  fi
  if [[ "$SUPPORT_DIR_CREATED" -eq 1 && -n "$SUPPORT_DIR" ]]; then
    rm -rf -- "$SUPPORT_DIR" || true
  fi
}

cleanup_on_exit() {
  local rc=$?
  trap - EXIT
  cleanup_tmp
  cleanup_failed_install "$rc" || true
  exit "$rc"
}
trap cleanup_on_exit EXIT

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Please run with sudo: sudo $0"
  exit 1
fi

new_uuid() {
  uuidgen | tr '[:upper:]' '[:lower:]'
}

read_pref() {
  if [[ -f "$MANIFEST_PLIST" && ! -L "$MANIFEST_PLIST" ]]; then
    /usr/libexec/PlistBuddy -c "Print :$1" "$MANIFEST_PLIST" 2>/dev/null || true
  fi
}

write_root_plist() {
  local dest="$1"
  local tmp="${dest}.tmp.$$"
  umask 022
  cat > "$tmp"
  chown root:wheel "$tmp"
  chmod 644 "$tmp"
  mv -f -- "$tmp" "$dest"
}

is_valid_uuid_plist() {
  local p="${1:-}"
  local re='^/Library/LaunchDaemons/com\.local\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.plist$'
  [[ "$p" =~ $re ]]
}

is_valid_uuid_support_dir() {
  local p="${1:-}"
  local re='^/Library/Application Support/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  [[ "$p" =~ $re ]]
}

is_valid_uuid_log_dir() {
  local p="${1:-}"
  local re='^/Library/Logs/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  [[ "$p" =~ $re ]]
}

is_valid_uuid_endpoint_file() {
  local p="${1:-}"
  local re='^/Library/Application Support/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  [[ "$p" =~ $re ]]
}

# Strictly validate endpoint file content: accepts either root-owned SUPPORT_DIR/b.sock
# or legacy /tmp/.<uuidv4>.sock.
is_valid_bridge_sock_path() {
  local p="${1:-}"
  local re_tmp='^/tmp/\.[0123456789abcdef]{8}-[0123456789abcdef]{4}-4[0123456789abcdef]{3}-[89ab][0123456789abcdef]{3}-[0123456789abcdef]{12}\.sock$'
  local re_sup='^/Library/Application Support/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/b\.sock$'
  [[ "$p" =~ $re_tmp || "$p" =~ $re_sup ]]
}

verify_karabiner_pkg() {
  local pkg="$1"
  if [[ ! -f "$pkg" || -L "$pkg" ]]; then
    echo "ERROR: Karabiner driver package not found." >&2
    return 1
  fi
  local actual
  if ! actual="$(shasum -a 256 -- "$pkg" | awk '{print $1}')"; then
    echo "ERROR: failed to compute SHA-256 of Karabiner driver package." >&2
    return 1
  fi
  if [[ "$actual" != "$KARABINER_PKG_SHA256" ]]; then
    echo "ERROR: Karabiner driver package SHA-256 mismatch (expected ${KARABINER_PKG_SHA256}, got ${actual})." >&2
    return 1
  fi
  local sig=""
  if ! sig="$(pkgutil --check-signature "$pkg" 2>&1)"; then
    echo "ERROR: pkgutil --check-signature failed for Karabiner driver package." >&2
    printf '%s\n' "$sig" | grep -E 'Status:|Notarization:|Developer ID|TeamIdentifier' >&2 || true
    return 1
  fi
  if ! printf '%s\n' "$sig" | grep -Eq 'Status:[[:space:]]*signed by a developer certificate issued by Apple for distribution' || \
     ! printf '%s\n' "$sig" | grep -Eq "Developer ID Installer:.*\(${KARABINER_TEAM_ID}\)"; then
    echo "ERROR: Karabiner driver package is not signed by the expected Developer ID Installer (team ${KARABINER_TEAM_ID})." >&2
    printf '%s\n' "$sig" | grep -E 'Status:|Notarization:|Developer ID|TeamIdentifier' >&2 || true
    return 1
  fi
  return 0
}

# Clean up any previous UUID-based or legacy fixed-path installation before installing fresh UUIDs
cleanup_previous() {
  local old_bplist old_kplist old_support old_log old_ep old_sock prev_kpkg
  # Preserve package ownership recorded by a previous Skypro install across reinstall.
  prev_kpkg="$(read_pref SDInstallKarabinerPkgInstalled)"
  if [[ "$prev_kpkg" == "true" || "$prev_kpkg" == "1" || "$prev_kpkg" == "YES" ]]; then
    PREV_KARABINER_PKG_INSTALLED=1
  fi
  old_bplist="$(read_pref SDInstallBridgePlist)"
  old_kplist="$(read_pref SDInstallKarabinerPlist)"
  old_support="$(read_pref SDInstallSupportDir)"
  old_log="$(read_pref SDInstallLogDir)"
  old_ep="$(read_pref SDInstallEndpointFile)"

  for pl in "$old_bplist" "$old_kplist"; do
    if is_valid_uuid_plist "$pl" && [[ -f "$pl" && ! -L "$pl" ]]; then
      launchctl bootout system "$pl" 2>/dev/null || true
      rm -f -- "$pl"
    fi
  done
  for pl in \
    "/Library/LaunchDaemons/com.skypro.hidbridge.plist" \
    "/Library/LaunchDaemons/com.skypro.karabiner-vhid-daemon.plist" \
    "/Library/LaunchDaemons/com.skydriver.hidbridge.plist" \
    "/Library/LaunchDaemons/com.skydriver.karabiner-vhid-daemon.plist"; do
    if [[ -f "$pl" && ! -L "$pl" ]]; then
      launchctl bootout system "$pl" 2>/dev/null || true
      rm -f -- "$pl"
    fi
  done

  if is_valid_uuid_endpoint_file "$old_ep" && [[ -f "$old_ep" && ! -L "$old_ep" ]]; then
    old_sock="$(tr -d '[:space:]' < "$old_ep" 2>/dev/null || true)"
    if is_valid_bridge_sock_path "$old_sock" && [[ -S "$old_sock" && ! -L "$old_sock" ]]; then
      rm -f -- "$old_sock" 2>/dev/null || true
    fi
  fi
  if is_valid_uuid_support_dir "$old_support" && [[ -d "$old_support" && ! -L "$old_support" ]]; then
    pkill -f -- "$old_support" 2>/dev/null || true
    rm -rf -- "$old_support"
  fi
  pkill -x SkyproHIDBridge 2>/dev/null || true
  pkill -x SkyProHIDBridge 2>/dev/null || true
  pkill -x SkyDriverHIDBridge 2>/dev/null || true
  # Do NOT kill the shared Karabiner daemon by name here: an unrelated Karabiner installation may
  # own that process. Our own UUID LaunchDaemon was already stopped via launchctl bootout above.
  if is_valid_uuid_log_dir "$old_log" && [[ -d "$old_log" && ! -L "$old_log" ]]; then
    rm -rf -- "$old_log"
  fi
  rm -f -- "$MANIFEST_PLIST"
  if [[ -S /tmp/skydriver_vhid.sock && ! -L /tmp/skydriver_vhid.sock ]]; then
    rm -f -- /tmp/skydriver_vhid.sock
  fi
  rm -rf -- "/Library/Application Support/SkyPro" "/Library/Logs/SkyPro" \
            "/Library/Application Support/SkyDriver" "/Library/Logs/SkyDriver"
}

# Resolve SkyproHIDBridge BEFORE touching any previous working installation.
for cand in \
  "$DIR/../MacOS/SkyproHIDBridge" \
  "$DIR/SkyproHIDBridge" \
  "$DIR/../SkyproHIDBridge" \
  "$DIR/../Skypro.app/Contents/MacOS/SkyproHIDBridge" \
  "$DIR/../MacOS/SkyProHIDBridge" \
  "$DIR/../SkyPro.app/Contents/MacOS/SkyProHIDBridge"; do
  if [[ -x "$cand" && -f "$cand" && ! -L "$cand" ]]; then
    BRIDGE_SRC="$cand"
    break
  fi
done
if [[ -z "$BRIDGE_SRC" ]]; then
  echo "ERROR: SkyproHIDBridge executable not found; run ./build.sh first." >&2
  exit 1
fi

# Resolve, stage into a root-only 0700 temp directory (eliminating TOCTOU between verification and
# installer), and cryptographically verify the Karabiner driver package BEFORE removing any
# previous Skypro installation.
NEED_KARABINER_PKG=0
if [[ "$REINSTALL_DRIVER" -eq 1 || ! -x "$KARABINER_DAEMON" || ! -x "$KARABINER_MGR" ]]; then
  NEED_KARABINER_PKG=1
  TMP_STAGE_DIR="$(mktemp -d /tmp/skypro-vhid.XXXXXX)"
  chown root:wheel "$TMP_STAGE_DIR"
  chmod 700 "$TMP_STAGE_DIR"
  PKG_STAGED="${TMP_STAGE_DIR}/${PKG_NAME}"

  PKG_SRC=""
  if [[ -n "$PKG_ARG" ]]; then
    if [[ ! -f "$PKG_ARG" ]]; then
      echo "ERROR: specified Karabiner driver package not found: $PKG_ARG" >&2
      exit 1
    fi
    PKG_SRC="$PKG_ARG"
  elif [[ -f "$DIR/$PKG_NAME" ]]; then
    PKG_SRC="$DIR/$PKG_NAME"
  elif [[ -f "$DIR/../Resources/$PKG_NAME" ]]; then
    PKG_SRC="$DIR/../Resources/$PKG_NAME"
  elif [[ -f "$DIR/../$PKG_NAME" ]]; then
    PKG_SRC="$DIR/../$PKG_NAME"
  fi

  if [[ -n "$PKG_SRC" ]]; then
    cp -- "$PKG_SRC" "$PKG_STAGED"
  else
    echo "Downloading notarized Karabiner driver package..."
    curl -fsSL --retry 2 "$PKG_URL" -o "$PKG_STAGED"
  fi
  chown root:wheel "$PKG_STAGED"
  chmod 600 "$PKG_STAGED"

  if ! verify_karabiner_pkg "$PKG_STAGED"; then
    echo "ERROR: refusing to install unverified Karabiner driver package." >&2
    exit 1
  fi
fi

cleanup_previous

# If a previous Skypro installation owned the Karabiner package, persist ownership immediately
# so a mid-install failure cannot lose the ownership flag.
if [[ "$PREV_KARABINER_PKG_INSTALLED" -eq 1 ]]; then
  write_root_plist "$MANIFEST_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>SDInstallKarabinerPkgInstalled</key>
    <true/>
</dict>
</plist>
EOF
fi

# Resolve the console GUI user once: used for extension activation and HID bridge --allow-uid.
CONSOLE_USER="$(stat -f%Su /dev/console 2>/dev/null || true)"
CONSOLE_UID=""
if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "loginwindow" ]]; then
  CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || true)"
fi
if [[ -z "$CONSOLE_UID" && -n "${SUDO_UID:-}" && "${SUDO_UID:-0}" != "0" ]]; then
  CONSOLE_UID="$SUDO_UID"
fi
if [[ -n "$CONSOLE_UID" && ! "$CONSOLE_UID" =~ ^[0-9]+$ ]]; then
  CONSOLE_UID=""
fi

# Generate fresh per-installation UUIDs for every path outside /Applications/Skypro.app
SUPPORT_UUID="$(new_uuid)"
BIN_UUID="$(new_uuid)"
EP_UUID="$(new_uuid)"
LOG_DIR_UUID="$(new_uuid)"
BRIDGE_LOG_UUID="$(new_uuid)"
BRIDGE_OUT_UUID="$(new_uuid)"
BRIDGE_ERR_UUID="$(new_uuid)"
KARABINER_OUT_UUID="$(new_uuid)"
KARABINER_ERR_UUID="$(new_uuid)"
BRIDGE_LABEL="com.local.$(new_uuid)"
KARABINER_LABEL="com.local.$(new_uuid)"

SUPPORT_DIR="/Library/Application Support/${SUPPORT_UUID}"
BRIDGE_DST="${SUPPORT_DIR}/${BIN_UUID}"
EP_FILE="${SUPPORT_DIR}/.${EP_UUID}"
# Place the production bridge socket inside root-owned SUPPORT_DIR (72 bytes < 104 sun_path max)
# so non-root users cannot pre-create or squat on the socket path in /tmp.
BRIDGE_SOCK="${SUPPORT_DIR}/b.sock"
LOG_DIR="/Library/Logs/${LOG_DIR_UUID}"
BRIDGE_LOG="${LOG_DIR}/${BRIDGE_LOG_UUID}.log"
BRIDGE_OUT="${LOG_DIR}/${BRIDGE_OUT_UUID}.log"
BRIDGE_ERR="${LOG_DIR}/${BRIDGE_ERR_UUID}.log"
KARABINER_OUT="${LOG_DIR}/${KARABINER_OUT_UUID}.log"
KARABINER_ERR="${LOG_DIR}/${KARABINER_ERR_UUID}.log"
KPLIST="/Library/LaunchDaemons/${KARABINER_LABEL}.plist"
BPLIST="/Library/LaunchDaemons/${BRIDGE_LABEL}.plist"

SUPPORT_DIR_CREATED=1
LOG_DIR_CREATED=1
mkdir -p "$SUPPORT_DIR" "$LOG_DIR"
chown root:wheel "$SUPPORT_DIR" "$LOG_DIR"
chmod 755 "$SUPPORT_DIR"
chmod 700 "$LOG_DIR"

echo "=== [1/4] Checking/installing Karabiner-DriverKit-VirtualHIDDevice v${PKG_VER} ==="
KARABINER_PKG_INSTALLED=0
if [[ "$NEED_KARABINER_PKG" -eq 1 ]]; then
  echo "Installing verified Karabiner DriverKit package..."
  installer -pkg "$PKG_STAGED" -target /
  KARABINER_PKG_INSTALLED=1
  write_root_plist "$MANIFEST_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>SDInstallKarabinerPkgInstalled</key>
    <true/>
</dict>
</plist>
EOF
else
  if [[ "$PREV_KARABINER_PKG_INSTALLED" -eq 1 ]]; then
    KARABINER_PKG_INSTALLED=1
  fi
  echo "Karabiner VirtualHIDDevice already installed; skipping .pkg."
fi

echo "=== [2/4] DriverKit system extension activation ==="
if [[ "$SKIP_ACTIVATE" -eq 0 ]]; then
  echo "Requesting DriverKit system extension activation..."
  if [[ -n "$CONSOLE_UID" ]]; then
    launchctl asuser "$CONSOLE_UID" "$KARABINER_MGR" activate 2>/dev/null || "$KARABINER_MGR" activate || true
  else
    "$KARABINER_MGR" activate || true
  fi
else
  echo "--skip-activate specified; activation will be triggered from Skypro GUI session."
fi

echo "=== [3/4] Installing UUID-randomized Karabiner Daemon LaunchDaemon ==="
# If a standalone Karabiner-Elements LaunchDaemon is already active and we did not install the
# package, reuse it rather than spawning a competing second KeepAlive daemon on the same socket.
EXISTING_PQRS_DAEMON=0
if [[ "$NEED_KARABINER_PKG" -eq 0 && "$PREV_KARABINER_PKG_INSTALLED" -eq 0 ]]; then
  if launchctl print system/org.pqrs.service.daemon.Karabiner-VirtualHIDDevice-Daemon >/dev/null 2>&1; then
    EXISTING_PQRS_DAEMON=1
  fi
fi

if [[ "$EXISTING_PQRS_DAEMON" -eq 1 ]]; then
  echo "Standalone Karabiner VirtualHID daemon already managed by org.pqrs; reusing it."
  KARABINER_LABEL=""
  KPLIST=""
else
  KPLIST_CREATED=1
  write_root_plist "$KPLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${KARABINER_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${KARABINER_DAEMON}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${KARABINER_OUT}</string>
    <key>StandardErrorPath</key>
    <string>${KARABINER_ERR}</string>
</dict>
</plist>
EOF
  launchctl bootout system "$KPLIST" 2>/dev/null || true
  launchctl bootstrap system "$KPLIST"
  launchctl kickstart -k "system/${KARABINER_LABEL}" || true
fi

echo "=== [4/4] Installing UUID-randomized HID Bridge LaunchDaemon ==="
cp -- "$BRIDGE_SRC" "$BRIDGE_DST"
chown root:wheel "$BRIDGE_DST"
chmod 755 "$BRIDGE_DST"

# Only the console GUI user may connect to the bridge socket (root peer is rejected otherwise).
ALLOW_UID_XML=""
if [[ -n "$CONSOLE_UID" ]]; then
  ALLOW_UID_XML="        <string>--allow-uid</string>
        <string>${CONSOLE_UID}</string>
"
else
  echo "Warning: could not determine console user; omitting --allow-uid (bridge falls back to /dev/console owner)." >&2
fi

BPLIST_CREATED=1
write_root_plist "$BPLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${BRIDGE_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BRIDGE_DST}</string>
        <string>--bridge-sock</string>
        <string>${BRIDGE_SOCK}</string>
        <string>--endpoint-file</string>
        <string>${EP_FILE}</string>
        <string>--log</string>
        <string>${BRIDGE_LOG}</string>
${ALLOW_UID_XML}    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${BRIDGE_OUT}</string>
    <key>StandardErrorPath</key>
    <string>${BRIDGE_ERR}</string>
</dict>
</plist>
EOF

if [[ "$KARABINER_PKG_INSTALLED" -eq 1 ]]; then
  KARABINER_PKG_INSTALLED_XML="<true/>"
else
  KARABINER_PKG_INSTALLED_XML="<false/>"
fi

# Atomically write UUID manifest XML plist (immune to partial reads and cfprefsd caching)
write_root_plist "$MANIFEST_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>SDInstallSupportDir</key>
    <string>${SUPPORT_DIR}</string>
    <key>SDInstallLogDir</key>
    <string>${LOG_DIR}</string>
    <key>SDInstallEndpointFile</key>
    <string>${EP_FILE}</string>
    <key>SDInstallBridgeLabel</key>
    <string>${BRIDGE_LABEL}</string>
    <key>SDInstallBridgePlist</key>
    <string>${BPLIST}</string>
    <key>SDInstallKarabinerLabel</key>
    <string>${KARABINER_LABEL}</string>
    <key>SDInstallKarabinerPlist</key>
    <string>${KPLIST}</string>
    <key>SDInstallKarabinerPkgInstalled</key>
    ${KARABINER_PKG_INSTALLED_XML}
</dict>
</plist>
EOF
MANIFEST_UUID_WRITTEN=1

launchctl bootout system "$BPLIST" 2>/dev/null || true
launchctl bootstrap system "$BPLIST"
launchctl kickstart -k "system/${BRIDGE_LABEL}" || true

sleep 1
echo "=== UUID-isolated installation complete ==="
if [[ -f "$EP_FILE" ]]; then
  echo "Active randomized bridge socket: $(cat "$EP_FILE")"
fi
