#!/bin/sh
# Build the signed app with its camera extension and install to /Applications (macOS only loads camera extensions from there).
# Before running: set DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER in camera/project.yml.
set -e
cd "$(dirname "$0")"
if grep -q "YOUR_TEAM_ID" project.yml; then
    echo "Edit camera/project.yml and replace YOUR_TEAM_ID with your Apple Developer Team ID first." >&2
    exit 1
fi
xcodegen -s project.yml
xcodebuild -project LittleSetCamera.xcodeproj -scheme LittleSetApp -configuration Release -derivedDataPath build -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$(date +%s)" | grep -E "error|BUILD"
rm -rf "/Applications/Little Set.app"
cp -R "build/Build/Products/Release/Little Set.app" /Applications/
echo "Installed to '/Applications/Little Set.app'."
