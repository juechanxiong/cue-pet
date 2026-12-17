#!/bin/bash
set -euo pipefail

LAUNCH_APP=1
for arg in "$@"; do
  case "$arg" in
    --no-launch)
      LAUNCH_APP=0
      ;;
    -h|--help)
      echo "Usage: ./build.sh [--no-launch]"
      echo "  --no-launch   Build, sign, and install /Applications/CuePet.app without launching it"
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$arg'. Run './build.sh --help' for usage." >&2
      exit 1
      ;;
  esac
done

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: Xcode Command Line Tools required. Run: xcode-select --install" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="CuePet"
BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
INSTALL_APP="/Applications/${APP_NAME}.app"
AGY_PLUGIN_DST="$HOME/.gemini/config/plugins/harness-pet-bridge"
SIGN_CERT_NAME="HarnessPet Local Signer"
HARNESS_PET_DIR="$HOME/.harness-pet"
SIGN_KEYCHAIN="$HARNESS_PET_DIR/signing.keychain-db"
SIGN_KC_PASS_FILE="$HARNESS_PET_DIR/.signing_kc_pass"

# Non-interactive timeout wrapper so unexpected GUI prompts never hang a headless build
run_noninteractive() {
  local timeout_sec="$1"
  shift
  /usr/bin/python3 - "$timeout_sec" "$@" << 'PYEOF'
import subprocess, sys
timeout_sec = float(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
try:
    sys.exit(proc.wait(timeout=timeout_sec))
except subprocess.TimeoutExpired:
    proc.kill()
    proc.wait()
    sys.exit(124)
PYEOF
}

find_signer_hash() {
  local kc="$1"
  if [ ! -f "$kc" ]; then
    return 0
  fi
  local out=""
  local hash=""
  out="$(security find-identity -v -p codesigning "$kc" 2>/dev/null || true)"
  hash="$(printf '%s\n' "$out" | awk -v name="\"$SIGN_CERT_NAME\"" '$0 ~ name && !found {print $2; found=1}')"
  if [ -z "$hash" ]; then
    out="$(security find-identity -p codesigning "$kc" 2>/dev/null || true)"
    hash="$(printf '%s\n' "$out" | awk -v name="\"$SIGN_CERT_NAME\"" '$0 ~ name && !found {print $2; found=1}')"
  fi
  printf '%s' "$hash"
}

ensure_keychain_in_search_list() {
  local kc="$1"
  local existing=()
  local line=""
  while IFS= read -r line; do
    line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')"
    if [ -n "$line" ]; then
      if [ "$line" = "$kc" ]; then
        return 0
      fi
      existing+=("$line")
    fi
  done < <(security list-keychains -d user 2>/dev/null || true)
  if [ "${#existing[@]}" -gt 0 ]; then
    security list-keychains -d user -s "${existing[@]}" "$kc" >/dev/null 2>&1 || true
  else
    security list-keychains -d user -s "$HOME/Library/Keychains/login.keychain-db" "$kc" >/dev/null 2>&1 || true
  fi
}

ensure_local_signer_cert() {
  local kc="$1"
  mkdir -p "$HARNESS_PET_DIR"

  if [ -f "$kc" ]; then
    if [ -f "$SIGN_KC_PASS_FILE" ]; then
      local saved_pass=""
      saved_pass="$(cat "$SIGN_KC_PASS_FILE" 2>/dev/null || true)"
      if [ -n "$saved_pass" ]; then
        security unlock-keychain -p "$saved_pass" "$kc" >/dev/null 2>&1 || true
      fi
    fi
    local existing_hash=""
    existing_hash="$(find_signer_hash "$kc")"
    if [ -n "$existing_hash" ]; then
      ensure_keychain_in_search_list "$kc"
      return 0
    fi
  fi

  echo "    Creating dedicated persistent signing keychain & certificate (${SIGN_CERT_NAME})..."
  local kc_pass=""
  if [ -f "$SIGN_KC_PASS_FILE" ]; then
    kc_pass="$(cat "$SIGN_KC_PASS_FILE" 2>/dev/null || true)"
  fi
  if [ -z "$kc_pass" ]; then
    kc_pass="hp-kc-$(uuidgen | tr -d '-')-$(uuidgen | tr -d '-')"
    (umask 077 && printf '%s' "$kc_pass" > "$SIGN_KC_PASS_FILE")
    chmod 600 "$SIGN_KC_PASS_FILE"
  fi

  if [ ! -f "$kc" ]; then
    run_noninteractive 10 security create-keychain -p "$kc_pass" "$kc" >/dev/null 2>&1 || return 1
  fi
  security set-keychain-settings "$kc" >/dev/null 2>&1 || true
  security unlock-keychain -p "$kc_pass" "$kc" >/dev/null 2>&1 || return 1

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/harnesspet-cert.XXXXXX")"
  local p12_pass="hp-p12-$(uuidgen | tr -d '-')"

  cat > "$tmpdir/openssl.cnf" << EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no

[dn]
CN = ${SIGN_CERT_NAME}

[ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

  local gen_ok=0
  if /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$tmpdir/key.pem" \
      -out "$tmpdir/cert.pem" \
      -days 3650 \
      -config "$tmpdir/openssl.cnf" >/dev/null 2>&1 \
    && /usr/bin/openssl pkcs12 -export \
      -inkey "$tmpdir/key.pem" \
      -in "$tmpdir/cert.pem" \
      -out "$tmpdir/signer.p12" \
      -name "$SIGN_CERT_NAME" \
      -passout "pass:${p12_pass}" >/dev/null 2>&1; then
    if run_noninteractive 12 security import "$tmpdir/signer.p12" \
        -k "$kc" \
        -P "$p12_pass" \
        -T /usr/bin/codesign \
        -T /usr/bin/security >/dev/null 2>&1 \
      && run_noninteractive 10 security set-key-partition-list \
        -S apple-tool:,apple:,codesign: \
        -s -k "$kc_pass" "$kc" >/dev/null 2>&1; then
      ensure_keychain_in_search_list "$kc"
      gen_ok=1
    fi
  fi

  rm -rf "$tmpdir"
  [ "$gen_ok" -eq 1 ] && [ -n "$(find_signer_hash "$kc")" ]
}

echo "==> 1. Preparing bundled assets..."
mkdir -p "$ROOT/assets/sprites" "$ROOT/assets/sounds" "$ROOT/assets/vendor" "$BUILD_DIR"

# Optional silent local fallback if bundled vendor fzstd library is absent
FZSTD_SRC="$HOME/.dsh/profiles/desktop/node_modules/fzstd/umd/index.js"
if [ -f "$FZSTD_SRC" ] && [ ! -f "$ROOT/assets/vendor/fzstd.umd.js" ]; then
  cp "$FZSTD_SRC" "$ROOT/assets/vendor/fzstd.umd.js" 2>/dev/null || true
fi

echo "==> 2. Compiling native Swift macOS app (${APP_NAME}.app) with -O..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/sprites" "$APP_BUNDLE/Contents/Resources/sounds" "$APP_BUNDLE/Contents/Resources/vendor"

SWIFT_SOURCES=(
  "$ROOT/src/Models.swift"
  "$ROOT/src/ZstdDecoder.swift"
  "$ROOT/src/SoundAndNotify.swift"
  "$ROOT/src/SpriteManager.swift"
  "$ROOT/src/SessionNavigator.swift"
  "$ROOT/src/PetStore.swift"
  "$ROOT/src/Monitors/AppFocusMonitor.swift"
  "$ROOT/src/Monitors/EventFileMonitor.swift"
  "$ROOT/src/Monitors/AntigravityMonitor.swift"
  "$ROOT/src/Monitors/DSHMonitor.swift"
  "$ROOT/src/Monitors/ZCodeMonitor.swift"
  "$ROOT/src/Monitors/CodexMonitor.swift"
  "$ROOT/src/Monitors/ClaudeMonitor.swift"
  "$ROOT/src/SpriteCanvasView.swift"
  "$ROOT/src/PetWindowController.swift"
  "$ROOT/src/main.swift"
)

swiftc -O \
  -framework AppKit \
  -framework Foundation \
  -framework QuartzCore \
  -framework ApplicationServices \
  -framework AVFoundation \
  -framework ImageIO \
  -framework Vision \
  -framework UniformTypeIdentifiers \
  -framework JavaScriptCore \
  -framework UserNotifications \
  -framework ServiceManagement \
  -lsqlite3 \
  "${SWIFT_SOURCES[@]}" \
  -o "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>CuePet</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIconName</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.agy.harnesspet</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>CuePet</string>
  <key>CFBundleDisplayName</key>
  <string>CuePet</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

if [ -f "$ROOT/assets/AppIcon.icns" ]; then
  cp "$ROOT/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
if compgen -G "$ROOT/assets/sprites/*.png" >/dev/null; then
  cp "$ROOT/assets/sprites/"*.png "$APP_BUNDLE/Contents/Resources/sprites/"
fi
cp "$ROOT/assets/sounds/"*.wav "$APP_BUNDLE/Contents/Resources/sounds/" 2>/dev/null || true
cp "$ROOT/assets/vendor/fzstd.umd.js" "$APP_BUNDLE/Contents/Resources/vendor/" 2>/dev/null || true

# Persistent local self-signed code signing via dedicated ~/.harness-pet/signing.keychain-db
# Signs strictly by exact SHA-1 fingerprint so duplicate CNs across keychains never collide,
# preserving designated certificate root across rebuilds so macOS Accessibility (TCC) stays permanently valid!
SIGNED_PERSISTENT=0
SIGN_HASH=""
if ensure_local_signer_cert "$SIGN_KEYCHAIN"; then
  SIGN_HASH="$(find_signer_hash "$SIGN_KEYCHAIN")"
  if [ -n "$SIGN_HASH" ] \
    && run_noninteractive 15 codesign --force --deep --keychain "$SIGN_KEYCHAIN" --sign "$SIGN_HASH" "$APP_BUNDLE" >/dev/null 2>&1; then
    SIGN_INFO="$(codesign -dvv "$APP_BUNDLE" 2>&1 || true)"
    if [[ "$SIGN_INFO" == *"Authority=${SIGN_CERT_NAME}"* ]]; then
      SIGNED_PERSISTENT=1
    fi
  fi
fi

if [ "$SIGNED_PERSISTENT" -eq 1 ]; then
  echo "    Signed ${APP_NAME}.app with persistent certificate '${SIGN_CERT_NAME}' (${SIGN_HASH}) from ${SIGN_KEYCHAIN}."
else
  echo "    ⚠️  Notice: Could not sign with '${SIGN_CERT_NAME}' in ${SIGN_KEYCHAIN}."
  echo "       Falling back to ad-hoc signature (--sign -) for this build..."
  codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "==> 3. Installing to ${INSTALL_APP}..."
pkill -x "${APP_NAME}" >/dev/null 2>&1 || true
pkill -x "HarnessPet" >/dev/null 2>&1 || true
rm -rf "/Applications/HarnessPet.app"
rm -rf "$INSTALL_APP"
cp -R "$APP_BUNDLE" "$INSTALL_APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_APP" >/dev/null 2>&1 || true
touch "$INSTALL_APP"

echo "==> 4. Installing Antigravity global hook plugin -> ${AGY_PLUGIN_DST}..."
mkdir -p "$AGY_PLUGIN_DST/hooks"
cp "$ROOT/hooks/antigravity-plugin/plugin.json" "$AGY_PLUGIN_DST/plugin.json"
cp "$ROOT/hooks/antigravity-plugin/hooks.json" "$AGY_PLUGIN_DST/hooks.json"
cp "$ROOT/hooks/antigravity-plugin/hooks/notify_pet.py" "$AGY_PLUGIN_DST/hooks/notify_pet.py"
chmod +x "$AGY_PLUGIN_DST/hooks/notify_pet.py"
chmod +x "$ROOT/hooks/claude-hook/claude_notify_pet.py"

if [ "$LAUNCH_APP" -eq 1 ]; then
  echo "==> Done! Launching ${INSTALL_APP}..."
  open "$INSTALL_APP"
else
  echo "==> Done! Installed ${INSTALL_APP} (--no-launch specified; skipping launch)."
fi
