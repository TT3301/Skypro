#!/bin/bash
# bundle_driver.sh — Atomically fetch, verify (SHA-256 + Apple notarized Developer ID Installer),
# and bundle Karabiner-DriverKit-VirtualHIDDevice into Skypro.app/Contents/Resources/.
# Run from the repository root before signing the app.
set -euo pipefail

destination="${1:?Missing app resources directory}"
name="Karabiner-DriverKit-VirtualHIDDevice-9.0.0.pkg"
cache="resources/$name"

# Pinned integrity + signing identity for Karabiner-DriverKit-VirtualHIDDevice v9.0.0.
# Update BOTH constants together (here and in scripts/install_vhid.sh) when upgrading the driver.
KARABINER_PKG_SHA256="854caad5ccd5bbcd06614bb7421b2202f328816cc3a14cb0a7fbb80c680fcc24"
KARABINER_TEAM_ID="G43BCU2T37"

verify() {
  local pkg="$1"
  local actual
  if ! actual="$(shasum -a 256 "$pkg" | awk '{print $1}')"; then
    echo "Driver SHA-256 computation failed: $pkg" >&2
    exit 1
  fi
  if [[ "$actual" != "$KARABINER_PKG_SHA256" ]]; then
    echo "Driver SHA-256 mismatch for $pkg (expected ${KARABINER_PKG_SHA256}, got ${actual}). Remove or replace the invalid package and retry." >&2
    exit 1
  fi
  local sig=""
  if ! sig="$(pkgutil --check-signature "$pkg" 2>&1)"; then
    echo "Driver signature check failed: $pkg. Remove or replace the invalid package and retry." >&2
    printf '%s\n' "$sig" >&2
    exit 1
  fi
  if ! printf '%s\n' "$sig" | grep -Eq 'Status:[[:space:]]*signed by a developer certificate issued by Apple for distribution' || \
     ! printf '%s\n' "$sig" | grep -Eq "Developer ID Installer:.*\(${KARABINER_TEAM_ID}\)"; then
    echo "Driver package $pkg is not signed by expected Developer ID Installer (team ${KARABINER_TEAM_ID})." >&2
    printf '%s\n' "$sig" >&2
    exit 1
  fi
}

source_pkg="$cache"
if [[ -f "$cache" ]]; then
  verify "$cache"
elif [[ -f "$name" ]]; then
  source_pkg="$name"
  verify "$source_pkg"
elif [[ "${SKIP_BUNDLE_PKG:-0}" == "1" ]]; then
  exit 0
else
  # Keep incomplete or tampered downloads out of the cache, including on interruption.
  mkdir -p resources
  tmp="$(mktemp -d resources/.driver.XXXXXX)"
  trap 'rm -rf -- "$tmp"' EXIT
  echo "Downloading notarized $name for offline bundling..."
  curl -fsSL --retry 3 "https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/raw/main/dist/$name" -o "$tmp/$name"
  verify "$tmp/$name"
  mv -f -- "$tmp/$name" "$cache"
fi

cp -- "$source_pkg" "$destination/$name"
echo "Bundled offline driver: $destination/$name"
