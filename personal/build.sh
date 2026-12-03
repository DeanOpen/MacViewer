#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
python3 personal/check-upstream.py
# Native Apple Silicon by default. Set MACVIEWER_UNIVERSAL=1 for distribution.
bash_mode="${1:-release}"
if [[ "$bash_mode" != release && "$bash_mode" != debug ]]; then
  echo "Usage: personal/build.sh [release|debug]" >&2
  exit 2
fi
./scripts/package_app.sh "$bash_mode"
app_directory="$project_root/dist/MacViewer.app"
/usr/libexec/PlistBuddy -c 'Add :MacViewerPersonalBuild bool true' "$app_directory/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName MacViewer Personal' "$app_directory/Contents/Info.plist"
signing_identity="$(cat "$project_root/dist/.macviewer-signing-identity")"
codesign --force --sign "$signing_identity" --timestamp=none "$app_directory"
codesign --verify --deep --strict "$app_directory"
echo "Bản cá nhân đã sẵn sàng: $app_directory"
