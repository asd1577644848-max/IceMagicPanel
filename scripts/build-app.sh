#!/bin/zsh
set -e

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

swift build -c release

app_dir="$project_dir/IceMagicPanel.app"
rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$project_dir/.build/arm64-apple-macosx/release/IceMagicPanel" "$app_dir/Contents/MacOS/IceMagicPanel"
cp "$project_dir/AppInfo.plist" "$app_dir/Contents/Info.plist"
chmod +x "$app_dir/Contents/MacOS/IceMagicPanel"

# Create a verifiable local app bundle. Distribution signing still requires a Developer ID.
codesign --force --deep --sign - --timestamp=none "$app_dir"
codesign --verify --deep --strict "$app_dir"

echo "$app_dir"
