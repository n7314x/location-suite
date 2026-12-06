#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$root/ios/TLocation/idevice"
revision=63713ea2100660dc7066ee0e8d962858026f97aa
base="https://raw.githubusercontent.com/StikDebug/StikDebug/$revision/StikDebug/idevice"
mkdir -p "$destination"

fetch_verified() {
  local name="$1" expected="$2" temporary
  if [[ -f "$destination/$name" ]] &&
     [[ "$(shasum -a 256 "$destination/$name" | awk '{print $1}')" == "$expected" ]]; then
    return
  fi
  temporary="$(mktemp "$destination/.download.XXXXXX")"
  if ! curl --fail --location --silent --show-error --retry 3 --connect-timeout 15 --max-time 300 --output "$temporary" "$base/$name"; then
    rm -f "$temporary"
    return 1
  fi
  if [[ "$(shasum -a 256 "$temporary" | awk '{print $1}')" != "$expected" ]]; then
    echo "idevice FFI integrity check failed: $name" >&2
    rm -f "$temporary"
    return 1
  fi
  mv "$temporary" "$destination/$name"
}

fetch_verified idevice.h 696286794e8cf1c18a91d4dab5046cef4d9bae352f5e7a1ad33fbc0ba30d7ab4
fetch_verified libidevice_ffi.a 4db23fe1d342927b9480bb9a8577f219994365621dc28aa0018e23ea1990ecc8
echo "Verified idevice FFI dependency from StikDebug $revision"
