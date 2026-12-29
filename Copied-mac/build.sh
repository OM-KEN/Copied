#!/bin/bash
set -euo pipefail

APP_NAME="Copied"
BUILD_DIR=".build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
FRAMEWORKS_DIR="$APP_BUNDLE/Contents/Frameworks"
RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"
SPARKLE_FRAMEWORK_SRC="Vendor/Sparkle/Sparkle.framework"
SPARKLE_FRAMEWORK_DST="$FRAMEWORKS_DIR/Sparkle.framework"
SPARKLE_LICENSE_SRC="Vendor/licenses/Sparkle-LICENSE.txt"
FINGERPRINT="$BUILD_DIR/.source_fingerprint"
VERSION_FILE="VERSION"
VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ VERSION must use MAJOR.MINOR.PATCH (found: $VERSION)" >&2
    exit 1
fi

SOURCES=(
    ClipboardCopyCombo.swift
    ClipboardPipeline.swift
    ClipboardContentEnrichment.swift
    TemporaryTextExport.swift
    CopyGesturePermissionPolicy.swift
    CopyGestureEventSequence.swift
    CopyGestureStateMachine.swift
    MouseButtonRecordingStateMachine.swift
    AppLanguage.swift
    ContentKind.swift
    ContentDetection.swift
    ClipboardDetectionDisplayFacts.swift
    RelativeDateDescription.swift
    KeyboardShortcutSettings.swift
    QuickTriggerModifierKeyPolicy.swift
    QuickTriggerStateMachine.swift
    QuickTriggerCoordinator.swift
    AppUpdateModels.swift
    AppUpdateService.swift
    ImportantUpdateWindowController.swift
    FeedbackSupport.swift
    ApplicationRelauncher.swift
    PluginActionTemplate.swift
    PluginRuntimeSafety.swift
    PluginManifest.swift
    PluginAction.swift
    PluginLoader.swift
    DetectionRegistry.swift
    EntityDetectorWarmUp.swift
    MathExpressionEvaluator.swift
    Detectors/ColorDetector.swift
    Detectors/URLDetector.swift
    Detectors/PhoneNumberDetector.swift
    Detectors/EmailDetector.swift
    Detectors/FilePathDetector.swift
    Detectors/MathExpressionDetector.swift
    Detectors/DateTimeDetector.swift
    Detectors/ChineseCharDetector.swift
    Detectors/EnglishPhraseDetector.swift
    Detectors/HTMLDetector.swift
    Detectors/SwiftDetector.swift
    Detectors/PythonDetector.swift
    Detectors/JavaScriptDetector.swift
    Detectors/CSSDetector.swift
    TypeSettingsView.swift
    CopiedApp.swift
    AppFilterSettings.swift
    ClipboardTextPolicy.swift
    ClipboardPollingPolicy.swift
    PopupPresentationSettings.swift
    PopupFilterSettingsView.swift
    CopySoundFeedback.swift
    LitheIntegration.swift
    ClipboardMonitor.swift
    SourceAppDetector.swift
    BlacklistSourceAppAction.swift
    ClipboardAction.swift
    GlobalMouseEventTapRecoveryPolicy.swift
    GlobalMouseEventCoordinator.swift
    CopyGestureManager.swift
    FilePreviewGenerator.swift
    DictionaryLookupService.swift
    LookupAction.swift
    AppFilterView.swift
    SettingsView.swift
    ToastCommand.swift
    ToastPanel.swift
    MetadataAutoScrollMetrics.swift
    ToastView.swift
    ToastCopyComboView.swift
    ToastViewModel.swift
    LastToastStore.swift
    ToastWindowController.swift
    LightReminderController.swift
)
test -d Copied.icon/Assets
ICON_FILES=(Copied.icon/icon.json)
while IFS= read -r -d '' asset; do
    ICON_FILES+=("$asset")
done < <(find Copied.icon/Assets -type f -print0)

RESOURCES=(Info.plist Localizable.xcstrings "${ICON_FILES[@]}")

test -s "$SPARKLE_FRAMEWORK_SRC/Versions/B/Sparkle"
test -s "$SPARKLE_LICENSE_SRC"
SPARKLE_FILES=(
    "$SPARKLE_FRAMEWORK_SRC/Versions/B/Sparkle"
    "$SPARKLE_FRAMEWORK_SRC/Versions/B/Resources/Info.plist"
    "$SPARKLE_LICENSE_SRC"
)

# build.sh 自身和 SVG 源文件也纳入指纹
BUILD_FILES=(build.sh Copied.svg VERSION)

echo "🔨 Building Copied..."

# ── Fingerprint check (skip compilation if nothing changed) ──
NPROC=$(sysctl -n hw.ncpu)
NEW_FP=$(shasum -a 256 "${SOURCES[@]}" "${RESOURCES[@]}" "${BUILD_FILES[@]}" "${SPARKLE_FILES[@]}" | LC_ALL=C sort | shasum -a 256)
OLD_FP=$(cat "$FINGERPRINT" 2>/dev/null || echo "")

if [[ "$NEW_FP" == "$OLD_FP" ]] && [[ -f "$MACOS_DIR/$APP_NAME" ]]; then
    echo "   no changes, skipping compilation"
    exit 0
fi

# ── Clean & compile ─────────────────────────────────────────
rm -f "$FINGERPRINT"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR/Licenses"

swiftc -O \
    -num-threads "$NPROC" \
    -o "$MACOS_DIR/$APP_NAME" \
    -target arm64-apple-macosx14.0 \
    -F Vendor/Sparkle \
    -framework SwiftUI \
    -framework AppKit \
    -framework QuickLookThumbnailing \
    -framework ImageIO \
    -framework ServiceManagement \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "${SOURCES[@]}"

# Copy Info.plist
cp Info.plist "$APP_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP_BUNDLE/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$APP_BUNDLE/Contents/Info.plist"

# Menu bar icon — strip white background (template image for dark/light mode)
sed '/fill="white"/d' Copied.svg > "$RESOURCES_DIR/Copied-menu.svg"

# Compile String Catalog → en/zh-Hans/zh-Hant .lproj resources
xcrun xcstringstool compile Localizable.xcstrings \
  --output-directory "$RESOURCES_DIR"

# Compile Liquid Glass app icon (macOS 26+ .icon → Assets.car + legacy .icns)
xcrun actool Copied.icon --compile "$RESOURCES_DIR" \
  --output-format human-readable-text \
  --notices --warnings \
  --app-icon Copied \
  --include-all-app-icons \
  --enable-on-demand-resources NO \
  --development-region zh-Hans \
  --target-device mac \
  --minimum-deployment-target 14.0 \
  --platform macosx \
  --output-partial-info-plist /tmp/copied-icon-plist.plist

# Embed Sparkle framework and third-party license
ditto "$SPARKLE_FRAMEWORK_SRC" "$SPARKLE_FRAMEWORK_DST"
cp "$SPARKLE_LICENSE_SRC" "$RESOURCES_DIR/Licenses/Sparkle-LICENSE.txt"

# Sign inside-out with Apple Development certificate (stable TCC identity across rebuilds)
SIGN_IDENTITY="${COPIED_SIGN_IDENTITY:-Apple Development}"
codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FRAMEWORK_DST/Versions/B/XPCServices/Installer.xpc"
codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FRAMEWORK_DST/Versions/B/XPCServices/Downloader.xpc"
codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FRAMEWORK_DST/Versions/B/Autoupdate"
codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FRAMEWORK_DST/Versions/B/Updater.app"
codesign --force --sign "$SIGN_IDENTITY" "$SPARKLE_FRAMEWORK_DST"
codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

# Store fingerprint for next build
echo "$NEW_FP" > "$FINGERPRINT"

echo ""
echo "✅ Build complete!"
echo "   App: $APP_BUNDLE"
echo ""
echo "   运行:  open $APP_BUNDLE"
echo "   或直接双击 Finder 中的 Copied.app"
