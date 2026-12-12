#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST_DIR="$ROOT_DIR/dist"
INSTALL_DIR="$HOME/Applications"
BUILD_ONLY=false
INSTALL_LAUNCH_AGENT=false
TARGETS=()

usage() {
  cat <<'EOF'
All Things Monitor - macOS Installer

Usage:
  ./install.sh [options] [targets...]

Targets:
  all           Build and install all four monitors (default)
  antigravity   Antigravity Monitor (Gemini / Antigravity)
  chatgpt       ChatGPT Monitor (ChatGPT desktop app)
  grok          Grok Monitor (Grok Bot desktop app)
  youtube       YouTube Monitor (YouTube captions in Chrome / PWA)

Options:
  --build-only     Compile apps into ./dist without installing to ~/Applications
  --autostart      Also install LaunchAgents to auto-start selected apps at login
  -h, --help       Show this help message

Examples:
  ./install.sh all
  ./install.sh chatgpt youtube
  ./install.sh --autostart all
  ./install.sh --build-only all
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build-only)
      BUILD_ONLY=true
      shift
      ;;
    --autostart)
      INSTALL_LAUNCH_AGENT=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    all|antigravity|chatgpt|grok|youtube)
      TARGETS+=("$1")
      shift
      ;;
    *)
      echo "Unknown option or target: $1"
      usage
      exit 1
      ;;
  esac
done

if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=("all")
fi

EXPANDED=()
for t in "${TARGETS[@]}"; do
  if [[ "$t" == "all" ]]; then
    EXPANDED=("antigravity" "chatgpt" "grok" "youtube")
    break
  else
    EXPANDED+=("$t")
  fi
done

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: swiftc not found. Please install Xcode Command Line Tools first:"
  echo "  xcode-select --install"
  exit 1
fi

mkdir -p "$DIST_DIR"
if [[ "$BUILD_ONLY" == false ]]; then
  mkdir -p "$INSTALL_DIR"
fi

install_launch_agent() {
  local bundle_id="$1"
  local app_name="$2"
  local bin_name="$3"
  local plist_dir="$HOME/Library/LaunchAgents"
  local plist_path="$plist_dir/$bundle_id.plist"
  mkdir -p "$plist_dir"
  cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$bundle_id</string>
    <key>ProgramArguments</key>
    <array>
        <string>$INSTALL_DIR/$app_name.app/Contents/MacOS/$bin_name</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
  plutil -lint "$plist_path" >/dev/null
  launchctl bootout "gui/$(id -u)/$bundle_id" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$plist_path" 2>/dev/null || true
  echo "  LaunchAgent installed: $plist_path"
}

build_app() {
  local key="$1"
  local src_dir=""
  local app_name=""
  local bin_name=""
  local bundle_id=""
  local swift_files=()
  local test_files=()

  case "$key" in
    antigravity)
      src_dir="$ROOT_DIR/antigravity-monitor"
      app_name="Antigravity Monitor"
      bin_name="Antigravity Monitor"
      bundle_id="com.openclose.antigravitymonitor"
      swift_files=("$src_dir/TranscriptCore.swift" "$src_dir/EdgeTTSPlayer.swift" "$src_dir/AntigravityStreamReader.swift" "$src_dir/main.swift")
      test_files=("$src_dir/TranscriptCore.swift" "$src_dir/tests/transcript_tests.swift")
      ;;
    chatgpt)
      src_dir="$ROOT_DIR/chatgpt-monitor"
      app_name="ChatGPT Monitor"
      bin_name="ChatGPT Monitor"
      bundle_id="com.openclose.chatgptmonitor"
      swift_files=("$src_dir/TrackerCore.swift" "$ROOT_DIR/antigravity-monitor/EdgeTTSPlayer.swift" "$src_dir/main.swift")
      test_files=("$src_dir/TrackerCore.swift" "$src_dir/tests/tracker_tests.swift")
      ;;
    grok)
      src_dir="$ROOT_DIR/grok-monitor"
      app_name="Grok Monitor"
      bin_name="Grok Monitor"
      bundle_id="com.openclose.grokmonitor"
      swift_files=("$ROOT_DIR/antigravity-monitor/EdgeTTSPlayer.swift" "$src_dir/main.swift")
      ;;
    youtube)
      src_dir="$ROOT_DIR/youtube-monitor"
      app_name="YouTube Monitor"
      bin_name="YouTube Monitor"
      bundle_id="com.openclose.youtubemonitor"
      swift_files=("$src_dir/CaptionCore.swift" "$ROOT_DIR/antigravity-monitor/EdgeTTSPlayer.swift" "$src_dir/main.swift")
      test_files=("$src_dir/CaptionCore.swift" "$src_dir/tests/caption_tests.swift")
      ;;
  esac

  echo "==> Building $app_name..."

  if [[ ${#test_files[@]} -gt 0 ]]; then
    local test_bin="$DIST_DIR/${key}_tests"
    swiftc -O "${test_files[@]}" -o "$test_bin"
    "$test_bin"
    rm -f "$test_bin"
  fi

  local app_bundle="$DIST_DIR/$app_name.app"
  rm -rf "$app_bundle"
  mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources"
  cp "$src_dir/Info.plist" "$app_bundle/Contents/Info.plist"
  if [[ -f "$ROOT_DIR/antigravity-monitor/edge_tts_worker.py" ]]; then
    cp "$ROOT_DIR/antigravity-monitor/edge_tts_worker.py" "$app_bundle/Contents/Resources/edge_tts_worker.py"
  fi

  swiftc -O "${swift_files[@]}" \
    -framework Cocoa \
    -framework Carbon \
    -framework ApplicationServices \
    -framework AVFoundation \
    -o "$app_bundle/Contents/MacOS/$bin_name"

  codesign --force --deep --sign - "$app_bundle" >/dev/null 2>&1 || true
  echo "  Built: $app_bundle"

  if [[ "$BUILD_ONLY" == false ]]; then
    rm -rf "$INSTALL_DIR/$app_name.app"
    cp -R "$app_bundle" "$INSTALL_DIR/$app_name.app"
    echo "  Installed: $INSTALL_DIR/$app_name.app"
    if [[ "$INSTALL_LAUNCH_AGENT" == true ]]; then
      install_launch_agent "$bundle_id" "$app_name" "$bin_name"
    fi
  fi
}

for target in "${EXPANDED[@]}"; do
  build_app "$target"
done

echo ""
echo "Done!"
if [[ "$BUILD_ONLY" == false ]]; then
  echo "Apps installed to: $INSTALL_DIR"
  echo "Note: ChatGPT Monitor, Grok Monitor, and YouTube Monitor require macOS Accessibility permission"
  echo "(System Settings -> Privacy & Security -> Accessibility)."
  echo "Antigravity Monitor requires no Accessibility permission."
fi
