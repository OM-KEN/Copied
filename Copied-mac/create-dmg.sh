#!/bin/bash
set -euo pipefail

# ── Config ──────────────────────────────────────────────────
APP_NAME="Copied"
VERSION=$(tr -d '[:space:]' < VERSION)
APP_PATH=".build/${APP_NAME}.app"
DMG_PATH=".build/${APP_NAME}-${VERSION}.dmg"
CHECKSUM_PATH="${DMG_PATH}.sha256"
SETTINGS_PY="dmg_settings.py"
BG_PNG="dmg_background.png"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ VERSION must use MAJOR.MINOR.PATCH (found: $VERSION)" >&2
    exit 1
fi

# ── 1. Build the app ────────────────────────────────────────
echo "🔨 Building ${APP_NAME} ${VERSION}..."
./build.sh

if [ ! -d "$APP_PATH" ]; then
    echo "❌ Build failed — $APP_PATH not found" >&2
    exit 1
fi

# ── 2. Check prerequisites ──────────────────────────────────
if ! python3 -c 'import sys; raise SystemExit(sys.version_info < (3, 10))' 2>/dev/null; then
    echo "❌ Python 3.10+ required. Run: brew install python" >&2
    exit 1
fi

if ! python3 -c 'from importlib.metadata import version; raise SystemExit(version("dmgbuild") != "1.6.7")' 2>/dev/null; then
    echo "❌ dmgbuild 1.6.7 required. Run: python3 -m pip install --upgrade --user --break-system-packages 'dmgbuild==1.6.7'" >&2
    exit 1
fi

if [ ! -f "$BG_PNG" ]; then
    echo "❌ DMG background not found: $BG_PNG" >&2
    exit 1
fi

echo "🎨 Using DMG background: $BG_PNG"

# ── 3. Build DMG with dmgbuild ───────────────────────────────
echo "💿 Creating DMG..."
rm -f "$DMG_PATH" "$CHECKSUM_PATH"

python3 -m dmgbuild -s "$SETTINGS_PY" \
    "$APP_NAME" \
    "$DMG_PATH"

# ── 4. Verify DMG contents & embedded signatures ─────────────
MOUNT_DIR=$(mktemp -d ".build/dmg-mount.XXXXXX")
IS_MOUNTED=false
cleanup() {
    if [[ "$IS_MOUNTED" == true ]]; then
        hdiutil detach "$MOUNT_DIR" >/dev/null 2>&1 || true
    fi
    case "$MOUNT_DIR" in
        .build/dmg-mount.*) /bin/rm -rf -- "$MOUNT_DIR" ;;
    esac
}
trap cleanup EXIT INT TERM

hdiutil verify "$DMG_PATH" >/dev/null
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_DIR" "$DMG_PATH" >/dev/null
IS_MOUNTED=true
test -d "$MOUNT_DIR/$APP_NAME.app"
test -L "$MOUNT_DIR/Applications"
test -f "$MOUNT_DIR/$APP_NAME.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
codesign --verify --deep --strict "$MOUNT_DIR/$APP_NAME.app/Contents/Frameworks/Sparkle.framework"
codesign --verify --deep --strict "$MOUNT_DIR/$APP_NAME.app"
MOUNTED_VERSION=$(plutil -extract CFBundleShortVersionString raw "$MOUNT_DIR/$APP_NAME.app/Contents/Info.plist")
[[ "$MOUNTED_VERSION" == "$VERSION" ]]
hdiutil detach "$MOUNT_DIR" >/dev/null
IS_MOUNTED=false

shasum -a 256 "$DMG_PATH" > "$CHECKSUM_PATH"

echo ""
echo "✅ DMG created: ${DMG_PATH}"
echo "   Size: $(du -sh "$DMG_PATH" | cut -f1)"
echo "   SHA-256: $(cat "$CHECKSUM_PATH")"
echo ""
echo "   双击 ${DMG_PATH} 即可测试安装体验。"
