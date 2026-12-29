#!/bin/bash
set -euo pipefail

PROJECT_DIR=$(cd "$(dirname "$0")" && pwd -P)
cd "$PROJECT_DIR"

VERSION=$(tr -d '[:space:]' < VERSION)
DMG_PATH=".build/Copied-$VERSION.dmg"
ARCHIVES_DIR=".build/sparkle-archives"
GENERATE_APPCAST="Vendor/Sparkle/bin/generate_appcast"
KEYCHAIN_ACCOUNT="com.copied.app"
NOTES_FILE=""
CRITICAL=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes)
            NOTES_FILE="${2:-}"
            if [[ -z "$NOTES_FILE" || ! -f "$NOTES_FILE" ]]; then
                echo "Missing or unreadable --notes file: $NOTES_FILE" >&2
                exit 2
            fi
            shift 2
            ;;
        --critical)
            CRITICAL=true
            shift
            ;;
        *)
            echo "Usage: $0 [--notes <release-notes.md>] [--critical]" >&2
            exit 2
            ;;
    esac
done

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "VERSION must use MAJOR.MINOR.PATCH." >&2
    exit 1
fi

if [[ ! -x "$GENERATE_APPCAST" ]]; then
    echo "Missing Sparkle generate_appcast tool at $GENERATE_APPCAST" >&2
    exit 1
fi

if [[ ! -f "$DMG_PATH" ]]; then
    echo "Missing DMG at $DMG_PATH. Run ./create-dmg.sh first." >&2
    exit 1
fi

mkdir -p "$ARCHIVES_DIR"
cp "$DMG_PATH" "$ARCHIVES_DIR/Copied-$VERSION.dmg"
if [[ -n "$NOTES_FILE" ]]; then
    cp "$NOTES_FILE" "$ARCHIVES_DIR/Copied-$VERSION.md"
fi
if [[ -f "appcast.xml" ]]; then
    cp "appcast.xml" "$ARCHIVES_DIR/appcast.xml"
fi

ARGS=(
    --account "$KEYCHAIN_ACCOUNT"
    --embed-release-notes
    --download-url-prefix "https://github.com/OM-KEN/Copied/releases/download/v${VERSION}/"
    --link "https://github.com/OM-KEN/Copied/releases/tag/v${VERSION}"
    --versions "$VERSION"
    --maximum-deltas 5
    -o "$PROJECT_DIR/appcast.xml"
)
if [[ "$CRITICAL" == true ]]; then
    ARGS+=(--critical-update-version "")
fi

"$GENERATE_APPCAST" "${ARGS[@]}" "$ARCHIVES_DIR"

# Normalize each item's GitHub Release download URL to its own v<VERSION> tag
# because generate_appcast applies --download-url-prefix across all archived items.
python3 - "$PROJECT_DIR/appcast.xml" <<'PY'
import re, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()
text = re.sub(
    r"releases/download/v[^/]+/Copied-([0-9]+\.[0-9]+\.[0-9]+)\.dmg",
    r"releases/download/v\1/Copied-\1.dmg",
    text,
)
text = re.sub(
    r"releases/download/v[^/]+/Copied([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+\.[0-9]+\.[0-9]+)\.delta",
    r"releases/download/v\1/Copied\1-\2.delta",
    text,
)
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY

echo "Updated appcast.xml for Copied $VERSION"
DELTA_FILES=("$ARCHIVES_DIR/Copied${VERSION}-"*.delta)
if [[ -e "${DELTA_FILES[0]}" ]]; then
    echo "Generated delta updates (upload alongside $DMG_PATH to GitHub Release v$VERSION):"
    for delta in "${DELTA_FILES[@]}"; do
        echo "  $delta"
    done
else
    echo "No delta files generated yet (keep previous Copied-*.dmg files in $ARCHIVES_DIR for incremental deltas on future releases)."
fi
