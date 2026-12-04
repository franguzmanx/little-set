#!/bin/bash
# Build a local/fork signed app ("Little Set OSS.app") with its CoreMediaIO virtual camera extension.
# Before running: set DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER in camera/project.yml.
# This script never deletes or overwrites /Applications/Little Set.app.
set -euo pipefail
cd "$(dirname "$0")"
if grep -q "YOUR_TEAM_ID" project.yml; then
    echo "Edit camera/project.yml and replace YOUR_TEAM_ID with your Apple Developer Team ID first." >&2
    exit 1
fi
xcodegen -s project.yml
xcodebuild \
    -project LittleSetCamera.xcodeproj \
    -scheme LittleSetOSS \
    -configuration Release \
    -derivedDataPath build \
    -allowProvisioningUpdates \
    CURRENT_PROJECT_VERSION="$(date +%s)"
APP_PATH="$(pwd)/build/Build/Products/Release/Little Set OSS.app"
echo ""
echo "Build succeeded: $APP_PATH"
echo "macOS requires Camera Extensions to launch from /Applications. To install your fork build:"
echo "  cp -R \"$APP_PATH\" \"/Applications/Little Set OSS.app\""
echo "  open -n \"/Applications/Little Set OSS.app\" --args \"$(cd .. && pwd)/examples/sample-room\""
