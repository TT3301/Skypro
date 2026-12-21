#!/bin/bash
# uninstall_vhid.sh — Complete one-click uninstaller for Skypro Kernel Virtual HID & UUID LaunchDaemons
# Usage: sudo ./scripts/uninstall_vhid.sh [--skip-deactivate] [--driver-only]
set -euo pipefail

SKIP_DEACTIVATE=0
DRIVER_ONLY=0
for arg in "$@"; do
  if [[ "$arg" == "--skip-deactivate" ]]; then
    SKIP_DEACTIVATE=1
  elif [[ "$arg" == "--driver-only" ]]; then
    DRIVER_ONLY=1
  else
    echo "ERROR: unknown option: $arg" >&2
    exit 1
  fi
done

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Please run with sudo: sudo $0"
  exit 1
fi

KARABINER_MGR="/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
MANIFEST_PLIST="/Library/Preferences/com.skypro.app.plist"

read_pref() {
  if [[ -f "$MANIFEST_PLIST" && ! -L "$MANIFEST_PLIST" ]]; then
    /usr/libexec/PlistBuddy -c "Print :$1" "$MANIFEST_PLIST" 2>/dev/null || true
  fi
}

is_truthy() {
  case "${1:-}" in
    true|TRUE|1|YES|yes) return 0 ;;
    *) return 1 ;;
  esac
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

# Read the install manifest once; keep $MANIFEST_PLIST intact until Step 5 succeeds so a partial
# failure never loses SDInstallKarabinerPkgInstalled ownership tracking.
UUID_BPLIST="$(read_pref SDInstallBridgePlist)"
UUID_KPLIST="$(read_pref SDInstallKarabinerPlist)"
UUID_SUPPORT="$(read_pref SDInstallSupportDir)"
UUID_LOG="$(read_pref SDInstallLogDir)"
UUID_EP="$(read_pref SDInstallEndpointFile)"
UUID_KARABINER_PKG_INSTALLED="$(read_pref SDInstallKarabinerPkgInstalled)"

echo "=== [1/5] Deactivating Karabiner DriverKit system extension ==="
if ! is_truthy "$UUID_KARABINER_PKG_INSTALLED"; then
  echo "Karabiner driver package was not installed by Skypro; leaving any existing extension untouched."
elif [[ "$SKIP_DEACTIVATE" -eq 0 && -x "$KARABINER_MGR" ]]; then
  CONSOLE_USER="$(stat -f%Su /dev/console 2>/dev/null || true)"
  if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "loginwindow" ]]; then
    CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || true)"
    if [[ -n "$CONSOLE_UID" ]]; then
      launchctl asuser "$CONSOLE_UID" "$KARABINER_MGR" deactivate 2>/dev/null || "$KARABINER_MGR" deactivate || true
    else
      "$KARABINER_MGR" deactivate || true
    fi
  else
    "$KARABINER_MGR" deactivate || true
  fi
  sleep 1
fi

echo "=== [2/5] Stopping and removing UUID & legacy LaunchDaemons ==="
for plist in "$UUID_BPLIST" "$UUID_KPLIST"; do
  if is_valid_uuid_plist "$plist" && [[ -f "$plist" && ! -L "$plist" ]]; then
    launchctl bootout system "$plist" 2>/dev/null || true
    rm -f -- "$plist"
  fi
done
for plist in \
  "/Library/LaunchDaemons/com.skypro.hidbridge.plist" \
  "/Library/LaunchDaemons/com.skypro.karabiner-vhid-daemon.plist" \
  "/Library/LaunchDaemons/com.skydriver.hidbridge.plist" \
  "/Library/LaunchDaemons/com.skydriver.karabiner-vhid-daemon.plist"; do
  if [[ -f "$plist" && ! -L "$plist" ]]; then
    launchctl bootout system "$plist" 2>/dev/null || true
    rm -f -- "$plist"
  fi
done
pkill -x SkyproHIDBridge 2>/dev/null || true
pkill -x SkyProHIDBridge 2>/dev/null || true
pkill -x SkyDriverHIDBridge 2>/dev/null || true
# Do NOT kill the shared Karabiner daemon by name here: an unrelated Karabiner installation may
# own that process. Skypro's own UUID LaunchDaemon was already stopped via launchctl bootout above.

echo "=== [3/5] Removing UUID support directories, randomized sockets, and logs ==="
if is_valid_uuid_endpoint_file "$UUID_EP" && [[ -f "$UUID_EP" && ! -L "$UUID_EP" ]]; then
  SOCK_PATH="$(tr -d '[:space:]' < "$UUID_EP" 2>/dev/null || true)"
  if is_valid_bridge_sock_path "$SOCK_PATH" && [[ -S "$SOCK_PATH" && ! -L "$SOCK_PATH" ]]; then
    rm -f -- "$SOCK_PATH" 2>/dev/null || true
  fi
fi
for ep in \
  "/Library/Application Support/SkyPro/.vhid_endpoint" \
  "/Library/Application Support/SkyDriver/.vhid_endpoint"; do
  if [[ -f "$ep" && ! -L "$ep" ]]; then
    SOCK_PATH="$(tr -d '[:space:]' < "$ep" 2>/dev/null || true)"
    if is_valid_bridge_sock_path "$SOCK_PATH" && [[ -S "$SOCK_PATH" && ! -L "$SOCK_PATH" ]]; then
      rm -f -- "$SOCK_PATH" 2>/dev/null || true
    fi
  fi
done

if is_valid_uuid_support_dir "$UUID_SUPPORT" && [[ -d "$UUID_SUPPORT" && ! -L "$UUID_SUPPORT" ]]; then
  pkill -f -- "$UUID_SUPPORT" 2>/dev/null || true
  rm -rf -- "$UUID_SUPPORT"
fi
if is_valid_uuid_log_dir "$UUID_LOG" && [[ -d "$UUID_LOG" && ! -L "$UUID_LOG" ]]; then
  rm -rf -- "$UUID_LOG"
fi
if [[ -S /tmp/skydriver_vhid.sock && ! -L /tmp/skydriver_vhid.sock ]]; then
  rm -f -- /tmp/skydriver_vhid.sock
fi
rm -rf -- "/Library/Application Support/SkyPro" "/Library/Logs/SkyPro"
rm -rf -- "/Library/Application Support/SkyDriver" "/Library/Logs/SkyDriver"

# Clean per-user app residue using DROPPED privileges (sudo -H -u "$user") so root never follows
# user-controlled symlinks inside ~/Library. Best-effort only: never abort uninstall on failure.
cleanup_user_residue() {
  local user="$1"
  [[ -n "$user" && "$user" != "root" && "$user" != "loginwindow" ]] || return 0
  id "$user" >/dev/null 2>&1 || return 0

  local home=""
  home="$(dscl . -read "/Users/${user}" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p' | head -n 1 || true)"
  if [[ -z "$home" || "$home" != /* ]]; then
    home="/Users/${user}"
  fi
  home="${home%/}"
  [[ -n "$home" && "$home" != "/" && -d "$home" && ! -L "$home" ]] || return 0

  local log_uuid=""
  log_uuid="$(sudo -H -u "$user" /usr/bin/defaults read com.skypro.app SDLogDirUUID 2>/dev/null || true)"
  log_uuid="$(printf '%s' "$log_uuid" | tr -d '[:space:]"')"
  local pref_plist="${home}/Library/Preferences/com.skypro.app.plist"
  if [[ -z "$log_uuid" && ! -L "${home}/Library" && ! -L "${home}/Library/Preferences" && -f "$pref_plist" && ! -L "$pref_plist" ]]; then
    log_uuid="$(sudo -H -u "$user" /usr/libexec/PlistBuddy -c 'Print :SDLogDirUUID' "$pref_plist" 2>/dev/null || true)"
    log_uuid="$(printf '%s' "$log_uuid" | tr -d '[:space:]"')"
  fi

  # Only accept a safe UUID-shaped directory component (no slashes / traversal) and refuse symlinks.
  if [[ "$log_uuid" =~ ^[A-Za-z0-9-]{16,64}$ ]]; then
    local log_dir="${home}/Library/Logs/${log_uuid}"
    if [[ ! -L "${home}/Library" && ! -L "${home}/Library/Logs" && -d "$log_dir" && ! -L "$log_dir" ]]; then
      sudo -H -u "$user" /bin/rm -rf -- "$log_dir" 2>/dev/null || true
      echo "Removed per-user app log directory for ${user}."
    fi
  fi

  # Keys used in this domain: SDLogDirUUID, SDLogFileUUID, SDControlSocketUUID, SDControlSocketPath,
  # SDMirrorEnabled, SDInputMode, SDHumanizeMouse, SDAutoCheckUpdates, SDLanguageSetting.
  if sudo -H -u "$user" /usr/bin/defaults delete com.skypro.app >/dev/null 2>&1; then
    echo "Removed per-user com.skypro.app preferences for ${user}."
  elif [[ ! -L "${home}/Library" && ! -L "${home}/Library/Preferences" && -f "$pref_plist" && ! -L "$pref_plist" ]]; then
    sudo -H -u "$user" /bin/rm -f -- "$pref_plist" 2>/dev/null || true
  fi
}

echo "=== [4/5] Per-user app logs & preferences ==="
if [[ "$DRIVER_ONLY" -eq 1 ]]; then
  echo "--driver-only specified (in-app uninstall); keeping active Skypro app logs & preferences intact."
else
  CLEANED_USERS=" "
  for candidate_user in \
    "${SUDO_USER:-}" \
    "$(stat -f%Su /dev/console 2>/dev/null || true)"; do
    [[ -n "$candidate_user" && "$candidate_user" != "root" && "$candidate_user" != "loginwindow" ]] || continue
    case "$CLEANED_USERS" in
      *" ${candidate_user} "*) continue ;;
    esac
    CLEANED_USERS="${CLEANED_USERS}${candidate_user} "
    cleanup_user_residue "$candidate_user"
  done
fi

echo "=== [5/5] Removing Karabiner-DriverKit-VirtualHIDDevice files & receipt ==="
if is_truthy "$UUID_KARABINER_PKG_INSTALLED"; then
  KARABINER_UNINSTALL="/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/scripts/uninstall/remove_files.sh"
  cleanup_failed=0
  if [[ -x "$KARABINER_UNINSTALL" && ! -L "$KARABINER_UNINSTALL" ]] && ! "$KARABINER_UNINSTALL"; then
    echo "Karabiner file removal failed; continuing cleanup." >&2
    cleanup_failed=1
  fi
  rm -rf -- "/Applications/.Karabiner-VirtualHIDDevice-Manager.app"
  rm -rf -- "/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice"

  # The vendor uninstaller may already have removed the receipt.
  receipt="org.pqrs.Karabiner-DriverKit-VirtualHIDDevice"
  if ! receipts="$(pkgutil --pkgs)"; then
    echo "Could not check installed package receipts." >&2
    cleanup_failed=1
  elif grep -Fxq "$receipt" <<< "$receipts" && ! pkgutil --forget "$receipt"; then
    echo "Could not forget package receipt: $receipt" >&2
    cleanup_failed=1
  fi

  if [[ "$cleanup_failed" -ne 0 ]]; then
    exit 1
  fi
  echo "Removed Karabiner-DriverKit-VirtualHIDDevice installed by Skypro."
else
  echo "Karabiner-DriverKit-VirtualHIDDevice was not installed by Skypro; leaving existing installation and receipt intact."
fi

# Remove manifest only after Step 5 succeeds so retries never lose Karabiner ownership state.
rm -f -- "$MANIFEST_PLIST"
echo "=== Kernel Virtual HID & all UUID runtime files completely uninstalled ==="
