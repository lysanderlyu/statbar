#!/bin/bash
set -euo pipefail

APP_NAME="StatBar"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if [ -w /Applications ]; then
  APP_DIR="/Applications/$APP_NAME.app"
else
  APP_DIR="$HOME/Applications/$APP_NAME.app"
fi
NO_OPEN=0

for arg in "$@"; do
  case "$arg" in
    --no-open) NO_OPEN=1 ;;
    -h|--help)
      echo "Usage: ./install.sh [--no-open]"
      exit 0
      ;;
  esac
done

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Xcode Command Line Tools first: xcode-select --install" >&2
  exit 1
fi

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "Info.plist" "$APP_DIR/Contents/Info.plist"

swiftc -swift-version 5 -O "main.swift" \
  -o "$APP_DIR/Contents/MacOS/$APP_NAME.new" \
  -framework Cocoa -framework SwiftUI -framework IOKit -framework ServiceManagement -framework CoreVideo

mv "$APP_DIR/Contents/MacOS/$APP_NAME.new" "$APP_DIR/Contents/MacOS/$APP_NAME"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

# Ad-hoc signing keeps local rebuilds launchable on Apple Silicon.
/usr/bin/codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "Installed: $APP_DIR"

if [ "$NO_OPEN" = 1 ]; then
  exit 0
fi

# If the old process is still running, tell the user instead of killing anything.
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  echo "$APP_NAME is already running; quit it from the menu bar (right-click -> Quit) and reopen:"
  echo "  open \"$APP_DIR\""
else
  open "$APP_DIR"
fi
