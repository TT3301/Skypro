#!/bin/bash
# Exercise scripts/bundle_driver.sh without building the app or hitting the network.
set -euo pipefail
script="$(cd "$(dirname "$0")/.." && pwd)/scripts/bundle_driver.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir resources output
name="Karabiner-DriverKit-VirtualHIDDevice-9.0.0.pkg"

# 1) SKIP_BUNDLE_PKG=1 with no cache exits cleanly and copies nothing.
export SKIP_BUNDLE_PKG=1
bash "$script" output
[[ ! -e "output/$name" ]]

# 2) Real macOS verifier rejects a 0-byte/corrupt cached file even when SKIP_BUNDLE_PKG=1.
touch "resources/$name"
if bash "$script" output 2>/dev/null; then exit 1; fi
[[ ! -e "output/$name" ]]
rm "resources/$name"

# 3) Simulate interrupted transfers, SHA-256 mismatch, bad team signature, and valid signed package.
curl() {
  touch requested
  printf '%s' "$payload" > "${!#}"
  [[ "$payload" != "partial" ]]
}
shasum() {
  if [[ "$payload" == "badhash" ]]; then
    echo "0000000000000000000000000000000000000000000000000000000000000000  $3"
  else
    echo "854caad5ccd5bbcd06614bb7421b2202f328816cc3a14cb0a7fbb80c680fcc24  $3"
  fi
}
pkgutil() {
  [[ "$1" == "--check-signature" ]] || return 1
  if [[ "$payload" == "badteam" ]]; then
    echo "Status: signed by a developer certificate issued by Apple for distribution"
    echo "1. Developer ID Installer: Other Team (WRONGTEAM0)"
    return 0
  fi
  if [[ "$payload" == "signed" ]]; then
    echo "Status: signed by a developer certificate issued by Apple for distribution"
    echo "1. Developer ID Installer: Fumihiko Takayama (G43BCU2T37)"
    return 0
  fi
  return 1
}
export -f curl shasum pkgutil
export SKIP_BUNDLE_PKG=0 payload

for payload in partial badhash invalid badteam; do
  if bash "$script" output 2>/dev/null; then
    echo "FAIL: expected bundle_driver.sh to reject payload=$payload" >&2
    exit 1
  fi
  [[ -f requested && ! -e "resources/$name" && ! -e "output/$name" ]]
  ! compgen -G 'resources/.driver.*' >/dev/null || exit 1
  rm requested
done

# 4) Valid download caches atomically and copies into output.
payload=signed
bash "$script" output
cmp "resources/$name" "output/$name"
rm requested "output/$name"

# 5) Subsequent run uses verified cache without calling curl.
bash "$script" output
[[ ! -e requested ]]

# 6) Root fallback package is also verified and copied without calling curl.
mv "resources/$name" .
rm "output/$name"
bash "$script" output
cmp "$name" "output/$name"
[[ ! -e requested ]]

echo "  [PASS] Driver packaging (atomic cache + SHA-256 + Developer ID Installer) assertions"
