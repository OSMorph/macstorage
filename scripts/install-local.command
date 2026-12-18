#!/bin/bash
# Builds this source folder and installs it as "MacStorage Preview" in ~/Applications, then opens
# it with sample data (--demo). Double-click it in Finder or run it in Terminal. Safe to run again.
# The preview has its own bundle ID and path, so a regular MacStorage install is left alone.
# It's signed ad hoc on this Mac: no certificate, no Privacy & Security changes.
#
# Source revision shown in the bundle: $MACSTORAGE_REVISION if set, else git, else the first line
# of a REVISION file next to Package.swift (for exports without .git), else "unknown".
set -euo pipefail

name="MacStorage Preview"
bundle_id="io.github.osmorph.macstorage.preview"
apps="$HOME/Applications"
dest="$apps/$name.app"
src=$(cd "$(dirname "$0")/.." && pwd -P)
stage="" swap=""

fail() { echo "install-local: $*" >&2; exit 1; }
cleanup() {
  local status=$?
  if [ "$status" -ne 0 ] && [ -n "$swap" ] && [ -d "$swap/previous.app" ]; then
    if [ ! -e "$dest" ] && [ ! -L "$dest" ] && mv "$swap/previous.app" "$dest"; then
      echo "Restored the previous preview." >&2
    else
      echo "The previous preview is safe at $swap/previous.app." >&2
      swap=""
    fi
  fi
  if [ -n "$swap" ]; then rm -rf "$swap"; fi
  if [ -n "$stage" ]; then rm -rf "$stage"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
check_destination() {
  [ ! -L "$dest" ] || fail "'$dest' is a link. Move it away, then try again."
  if [ -e "$dest" ]; then
    [ "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist" 2>/dev/null)" = "$bundle_id" ] ||
      fail "'$dest' exists but isn't a MacStorage Preview. Move it away, then try again."
  fi
  # Match only the executable, never this check's own command line.
  local running
  running=$(ps -axww -o command= | awk -v path="$dest/Contents/MacOS/" 'index($0, path) == 1 { print "yes" }') ||
    fail "couldn't check whether MacStorage Preview is running."
  [ -z "$running" ] || fail "MacStorage Preview is open. Quit it, then try again."
}

# Prerequisites
[ "$(uname -s)" = Darwin ] || fail "this installs a Mac app; run it on macOS 15 or later."
[ "$(id -u)" != 0 ] || fail "run it as your regular user, not root or sudo."
os=$(sw_vers -productVersion)
[ "${os%%.*}" -ge 15 ] || fail "needs macOS 15 or later (this Mac has $os)."
[ -f "$src/Package.swift" ] && [ -f "$src/scripts/bundle-app.sh" ] ||
  fail "keep this script in the scripts folder of the macstorage source ($src doesn't look like it)."
[ -x "$src/scripts/bundle-app.sh" ] || fail "scripts/bundle-app.sh needs execute permission. Use a source copy that preserves permissions."
xcode-select -p >/dev/null 2>&1 ||
  fail "needs Xcode 16 or later, or the Command Line Tools: run 'xcode-select --install', then try again."
swift_major=$({ swift --version 2>&1 || true; } | sed -n 's/.*Swift version \([0-9][0-9]*\).*/\1/p' | head -n 1)
[ "${swift_major:-0}" -ge 6 ] ||
  fail "needs Swift 6 or later (found '${swift_major:-none}'): install Xcode 16 or newer Command Line Tools."
check_destination

# Source revision
revision=${MACSTORAGE_REVISION:-}
if [ -z "$revision" ] && command -v git >/dev/null 2>&1 && [ "$(git -C "$src" rev-parse --show-toplevel 2>/dev/null)" = "$src" ]; then
  revision=$(git -C "$src" rev-parse --short=7 HEAD)
  [ -z "$(git -C "$src" status --porcelain)" ] || revision="$revision+changes"
fi
if [ -z "$revision" ] && [ -f "$src/REVISION" ]; then revision=$(head -n 1 "$src/REVISION"); fi
revision=${revision:-unknown}
case $revision in *[!0-9A-Za-z._+-]*) fail "revision may only use letters, digits and . _ + -" ;; esac
[ "${#revision}" -le 40 ] || fail "revision '$revision' is longer than 40 characters."

# Build, wrap, sign and check, all in a fresh private folder
stage=$(mktemp -d "${TMPDIR:-/tmp}/macstorage-preview.XXXXXX")
echo "Building $src (revision $revision). This can take a few minutes."

# Some Command Line Tools lack the compiler plugin their default SDK needs for SwiftUI's @State.
# Keep an explicit SDKROOT. Otherwise test the default first, then installed SDKs newest first.
with_sdk() {
  local selected=$1
  shift
  if [ -n "$selected" ]; then SDKROOT=$selected "$@"; else "$@"; fi
}
probe_swiftui() { with_sdk "$1" swiftc -swift-version 6 -typecheck "$stage/probe.swift"; }
installed_sdks() { # newest first
  local dev p v major minor
  dev=$(xcode-select -p)
  for p in "$dev"/SDKs/MacOSX[0-9]*.sdk "$dev"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX[0-9]*.sdk; do
    [ -d "$p" ] || continue
    v=${p##*/MacOSX}
    IFS=. read -r major minor _ <<< "${v%.sdk}"
    case $major$minor in *[!0-9]*) continue ;; esac
    printf '%s %s %s\n' "$major" "${minor:-0}" "$p"
  done | sort -k1,1nr -k2,2nr | cut -d ' ' -f 3-
}
sdk=""
if [ -z "${SDKROOT:-}" ]; then
  cat > "$stage/probe.swift" <<'SWIFT'
import SwiftUI
struct Probe: View {
    @State private var on = false
    var body: some View { Text(on ? "on" : "off") }
}
SWIFT
  if ! probe_swiftui "" 2> "$stage/probe.log"; then
    while IFS= read -r p; do
      if probe_swiftui "$p" 2>/dev/null; then sdk=$p; break; fi
    done < <(installed_sdks)
    if [ -z "$sdk" ]; then
      sed 's/^/  /' "$stage/probe.log" >&2
      fail "no macOS SDK in $(xcode-select -p) passed the SwiftUI check. Update Command Line Tools in Software Update, or finish Xcode setup and select its command line tools in Xcode Settings → Locations."
    fi
    echo "The default macOS SDK can't build SwiftUI apps with this Swift. Using $sdk."
  fi
fi

with_sdk "$sdk" swift build -c release --product MacStorage --package-path "$src" --scratch-path "$stage/build"
bin=$(with_sdk "$sdk" swift build -c release --package-path "$src" --scratch-path "$stage/build" --show-bin-path)
app=$("$src/scripts/bundle-app.sh" "$bin/MacStorage" "$name" "$bundle_id" "0.0.0-local" \
  "$(date -u +%Y%m%d.%H%M%S)" "$revision" "$stage")
codesign --force --sign - --identifier "$bundle_id" "$app"
verify() {
  codesign --verify --strict "$1" &&
    [ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" = "$bundle_id" ] &&
    codesign --display --verbose=2 "$1" 2>&1 | grep -Fx "Identifier=$bundle_id" >/dev/null
}
verify "$app" || fail "the new app didn't pass its signature check; nothing was installed."

# Copy next to the destination, check the copy, then swap it in. The previous preview is
# restored if anything fails before the new one is in place.
mkdir -p "$apps"
swap=$(mktemp -d "$apps/.macstorage-preview.XXXXXX")
ditto "$app" "$swap/new.app"
verify "$swap/new.app" || fail "the copied app didn't pass its signature check; nothing was replaced."
check_destination
if [ -e "$dest" ]; then mv "$dest" "$swap/previous.app"; fi
mv "$swap/new.app" "$dest"
if ! open "$dest" --args --demo; then
  mv "$dest" "$swap/failed.app"
  fail "couldn't open the preview. The new version wasn't installed."
fi
echo "Installed $dest (revision $revision). Opening it with sample data."
