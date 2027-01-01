#!/bin/bash
# Builds 1Shot and installs it in ~/Applications.
#
# Usage: bash build.sh [--universal] [--no-open]
#   (no options)  Build for this Mac's own processor, install and start the app.
#   --universal   Build one app that runs natively on both Apple silicon and Intel Macs.
#   --no-open     Install only: don't start the app, or restart it if it is running.
#
# Which Macs it covers
# - Every Apple silicon Mac (M1 and later, all variants) runs the same arm64 code, so there is nothing to
#   choose per chip. We deliberately don't tune for the chip we build on (no -mcpu=native or the like):
#   an app built on a newer chip could then crash on an older one.
# - The app runs on macOS 13 and later. Building it needs the macOS 26 SDK, because of Liquid Glass.
#
# The script works with the bash 3.2 that comes with macOS, and needs nothing beyond Apple's own tools.
set -e
# Also stop on unset variables, and when any command in a pipeline fails
set -uo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/1Shot.app"
SOURCES=(main.swift LiquidGlass.swift ScreenshotPreview.swift ZoomableImage.swift PaneResizing.swift MovePrompt.swift FileHistory.swift MoveBar.swift WindowDragging.swift InstantScreenshots.swift)
MIN_MACOS="13.0"   # oldest macOS the app runs on
MIN_SDK=26         # oldest SDK that knows the Liquid Glass APIs

fail() { echo "Error: $*" >&2; exit 1; }

# --- Options ---
UNIVERSAL=false
OPEN=true
for option in "$@"; do
  case "$option" in
    --universal) UNIVERSAL=true ;;
    --no-open) OPEN=false ;;
    -h|--help) echo "Usage: bash build.sh [--universal] [--no-open]"; exit 0 ;;
    *) fail "Unknown option '$option'. Usage: bash build.sh [--universal] [--no-open]" ;;
  esac
done

# --- Checks: fail early, with a message that says what to do ---
[ "$(uname -s)" = "Darwin" ] || fail "1Shot can only be built on a Mac."
# With sudo, the app could end up in the wrong home folder or belong to root
[ "$(id -u)" -ne 0 ] || fail "Run this script without sudo."
for file in "${SOURCES[@]}"; do
  [ -f "$file" ] || fail "Source file $file is missing."
done
xcode-select -p >/dev/null 2>&1 || fail "Apple's developer tools are missing. Install them with: xcode-select --install"
# Not silenced: if this fails (e.g. the Xcode license isn't accepted yet), Apple's own message says why
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)" || fail "The macOS SDK can't be used; see the message above."
[ "${SDK_VERSION%%.*}" -ge "$MIN_SDK" ] || fail "Found the macOS $SDK_VERSION SDK, but 1Shot needs $MIN_SDK or later. Update Xcode or the Command Line Tools."

# --- Architectures ---
# In a terminal that runs under Rosetta, uname claims that an Apple silicon Mac is an Intel one. This
# sysctl tells the truth; it doesn't exist on Intel Macs, hence the fallback.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
  NATIVE_ARCH="arm64"
else
  NATIVE_ARCH="$(uname -m)"
fi
if $UNIVERSAL; then ARCHS=(arm64 x86_64); else ARCHS=("$NATIVE_ARCH"); fi

# --- Staging ---
# Everything is built in a temporary folder first, so a failed build never damages the installed app.
# It is next to the final location, hence on the same disk, so moving the app into place is instant.
mkdir -p "$(dirname "$APP")"
WORK="$(mktemp -d "$(dirname "$APP")/.1Shot-build.XXXXXX")"
STAGED="$WORK/1Shot.app"
PIDS=()
cleanup() {
  # Stop compilers that are still running. The odd ${...+...} form is needed because bash 3.2 treats an
  # empty array as unset.
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "$pid" 2>/dev/null || true; done
  # Interrupted halfway through the swap below: put the previous app back
  if [ -d "$WORK/previous.app" ] && [ ! -e "$APP" ]; then mv "$WORK/previous.app" "$APP" || return; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$STAGED/Contents/MacOS"

# --- Compile ---
# -O optimizes for speed, and -whole-module-optimization lets that work across the source files.
# With --universal the two architectures are compiled at the same time.
echo "Building 1Shot for ${ARCHS[*]} (macOS $SDK_VERSION SDK)..."
for arch in "${ARCHS[@]}"; do
  xcrun --sdk macosx swiftc -O -whole-module-optimization -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" "${SOURCES[@]}" -o "$WORK/1Shot-$arch" &
  PIDS+=("$!")
done
# Wait for each one separately: a plain `wait` would hide failures
BUILT=true
for pid in "${PIDS[@]}"; do wait "$pid" || BUILT=false; done
PIDS=()
$BUILT || fail "Compiling failed. The installed app, if any, was not changed."

# Combine the results into one executable (with a single architecture, this is just a copy)
BINARIES=()
for arch in "${ARCHS[@]}"; do BINARIES+=("$WORK/1Shot-$arch"); done
xcrun lipo -create "${BINARIES[@]}" -output "$STAGED/Contents/MacOS/1Shot"

# LSMinimumSystemVersion makes an older macOS explain why the app can't be opened.
cat > "$STAGED/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>1Shot</string>
  <key>CFBundleIdentifier</key><string>local.1shot</string>
  <key>CFBundleName</key><string>1Shot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

# --- Sign and verify ---
# Apple silicon refuses to run unsigned code. "-" is an ad-hoc signature, which needs no developer account.
codesign --force --sign - "$STAGED"
plutil -lint -s "$STAGED/Contents/Info.plist"
codesign --verify --strict "$STAGED"
xcrun lipo "$STAGED/Contents/MacOS/1Shot" -verify_arch "${ARCHS[@]}" || fail "The built app lacks an architecture."

# --- Install ---
# Swap the new app in. If that fails or is interrupted, cleanup puts the previous one back.
if [ -e "$APP" ]; then mv "$APP" "$WORK/previous.app"; fi
mv "$STAGED" "$APP"

if $OPEN; then
  # If 1Shot is already running, `open` would only bring up the old version, so quit that first
  if pkill -x -U "$(id -u)" 1Shot; then
    # Give it up to 5 seconds to quit
    for _ in {1..50}; do
      pgrep -x -U "$(id -u)" 1Shot >/dev/null || break
      sleep 0.1
    done
  fi
  open "$APP"
fi
echo "Installed to $APP. Press Control+Option+S."
