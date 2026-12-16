#!/bin/zsh
set -e

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

swift build -c release

app_dir="$project_dir/.build/IceMagicBuild.noindex/IceMagicPanel.app"
rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$project_dir/.build/arm64-apple-macosx/release/IceMagicPanel" "$app_dir/Contents/MacOS/IceMagicPanel"
cp "$project_dir/AppInfo.plist" "$app_dir/Contents/Info.plist"
cp "$project_dir/Assets/IceMagicPanel.icns" "$app_dir/Contents/Resources/IceMagicPanel.icns"
chmod +x "$app_dir/Contents/MacOS/IceMagicPanel"

# Prefer the persistent local identity when it exists. This keeps the
# Keychain access requirement stable across local updates without implying
# Apple Developer ID distribution or notarization.
signing_identity="${ICEMAGIC_SIGNING_IDENTITY:-}"
if [[ -z "$signing_identity" ]]; then
    signing_identity="$(security find-certificate -c 'IceMagicPanel Local Signing Identity' -Z 2>/dev/null | awk '/SHA-1 hash:/{print $3; exit}')"
fi

if [[ -n "$signing_identity" ]]; then
    echo "Signing with local IceMagicPanel identity"
    codesign --force --deep --sign "$signing_identity" --timestamp=none "$app_dir"
else
    echo "Local signing identity unavailable; using ad-hoc signature"
    codesign --force --deep --sign - --timestamp=none "$app_dir"
fi
codesign --verify --deep --strict "$app_dir"

echo "$app_dir"
