#!/bin/bash
# Builds this fork (Maccy + the hub's password vault) and installs it in
# ~/Applications. Ad-hoc signed: no Apple developer account. After each build
# macOS asks once more for the keychain item "stuff-vault-backup".
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild -project Maccy.xcodeproj -scheme Maccy -configuration Release \
  -derivedDataPath build -scmProvider system \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -skipMacroValidation -skipPackagePluginValidation \
  -packageAuthorizationProvider netrc \
  PRODUCT_BUNDLE_IDENTIFIER=it.zhango.maccy \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  PROVISIONING_PROFILE_SPECIFIER= \
  build | grep -E "error:|BUILD (SUCCEEDED|FAILED)"

app=build/Build/Products/Release/Maccy.app
# Embedded frameworks (Sparkle) keep their vendor's Team ID; macOS refuses
# to load them into an ad-hoc app, so they get the same ad-hoc signature,
# without the hardened runtime (its library validation rejects ad-hoc code).
find "$app/Contents/Frameworks" -depth \( -name "*.framework" -o -name "*.xpc" -o -name "*.app" \) \
  -exec codesign --force --sign - --preserve-metadata=identifier {} \;
codesign --force --sign - --preserve-metadata=identifier,entitlements "$app"
osascript -e 'quit app "Maccy"' 2>/dev/null || true
rm -rf $HOME/Applications/Maccy.app
cp -R "$app" $HOME/Applications/Maccy.app
open $HOME/Applications/Maccy.app
echo "Installed $HOME/Applications/Maccy.app"
