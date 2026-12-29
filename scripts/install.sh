#!/usr/bin/env bash
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "vox requires an Apple Silicon Mac (macOS arm64)." >&2
  exit 1
fi

APP_DIR="$HOME/Applications/Vox.app"
CLI_LINK="$HOME/.local/bin/vox"
CONFIG_DIR="$HOME/.config/vox"
CONFIG_FILE="$CONFIG_DIR/config.json"
MODELS_DIR="$HOME/.local/share/vox/models"
PLIST_PATH="$HOME/Library/LaunchAgents/com.local.vox.plist"
LOG_FILE="$HOME/Library/Logs/vox.log"

RELEASE_ZIP_URL="https://github.com/vee1e/vox/releases/latest/download/Vox-macos-arm64.zip"
GGUF_URL="https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/parakeet-unified-en-0.6b-Q8_0.gguf"
ANE_URL="https://huggingface.co/veele/parakeet-unified-en-0.6b-ane/resolve/main/parakeet-unified-en-0.6b.ane.tar.gz"

SKIP_APP=0
for arg in "$@"; do
  case "$arg" in
    --models-only) SKIP_APP=1 ;;
    -h|--help)
      echo "Usage: install.sh [--models-only]"
      exit 0
      ;;
  esac
done

mkdir -p "$HOME/Applications" "$HOME/.local/bin" "$CONFIG_DIR" "$MODELS_DIR" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

if [ "$SKIP_APP" -eq 0 ]; then
  echo "Installing Vox.app..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  curl -fL --progress-bar "$RELEASE_ZIP_URL" -o "$TMP_DIR/Vox.zip"
  ditto -x -k "$TMP_DIR/Vox.zip" "$TMP_DIR"
  rm -rf "$APP_DIR"
  mv "$TMP_DIR/Vox.app" "$APP_DIR"
  xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
  codesign --force --sign - --identifier com.local.vox "$APP_DIR" >/dev/null 2>&1 || true
  ln -sf "$APP_DIR/Contents/MacOS/vox" "$CLI_LINK"
fi

if [ ! -f "$MODELS_DIR/parakeet-unified-en-0.6b-Q8_0.gguf" ]; then
  echo "Downloading Parakeet Q8_0 model (698 MB) from Hugging Face..."
  curl -fL --progress-bar "$GGUF_URL" -o "$MODELS_DIR/parakeet-unified-en-0.6b-Q8_0.gguf.part"
  mv "$MODELS_DIR/parakeet-unified-en-0.6b-Q8_0.gguf.part" "$MODELS_DIR/parakeet-unified-en-0.6b-Q8_0.gguf"
else
  echo "Parakeet Q8_0 model already installed."
fi

if [ ! -f "$MODELS_DIR/parakeet-unified-en-0.6b.ane/T60.mlmodelc/weights/weight.bin" ] || [ ! -f "$MODELS_DIR/parakeet-unified-en-0.6b.ane/T144.mlmodelc/weights/weight.bin" ]; then
  echo "Downloading Apple Neural Engine CoreML buckets (1.0 GB) from Hugging Face..."
  curl -fL --progress-bar "$ANE_URL" | tar -xz -C "$MODELS_DIR"
else
  echo "Apple Neural Engine buckets already installed."
fi

if [ ! -f "$CONFIG_FILE" ]; then
  cat > "$CONFIG_FILE" <<'EOF'
{
  "model": "~/.local/share/vox/models/parakeet-unified-en-0.6b-Q8_0.gguf",
  "ane_dir": "~/.local/share/vox/models/parakeet-unified-en-0.6b.ane",
  "mic_uid": "BuiltInMicrophoneDevice",
  "minimal_punctuation": true,
  "lowercase": true,
  "clean_fillers": true,
  "sounds": true,
  "sound_volume": 0.35,
  "double_tap_lock": true,
  "vocabulary": [],
  "replacements": {}
}
EOF
  echo "Created default config at $CONFIG_FILE"
fi

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.vox</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP_DIR/Contents/MacOS/vox</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>MallocSpaceEfficient</key>
    <string>1</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$LOG_FILE</string>
  <key>StandardErrorPath</key>
  <string>$LOG_FILE</string>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/com.local.vox" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl kickstart -k "gui/$UID_NUM/com.local.vox"

echo ""
echo "vox is installed and running."
echo "Approve Microphone when prompted, and enable Vox in Privacy & Security -> Accessibility."
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
