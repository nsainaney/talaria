# Talaria for the Mac: the full app with the menu bar call recorder inside it, as a disk image
# that installs on any Mac.
#
# One-time setup on the Mac that builds it:
#   1. A "Developer ID Application" certificate for the team in the login keychain
#      (created by the Account Holder at developer.apple.com › Certificates, from a request file
#      made in Keychain Access on this Mac).
#   2. Notarization credentials saved under the name below:
#      xcrun notarytool store-credentials svi-app-notary --team-id BF583KFN69 --apple-id <you>
#   3. The Developer ID provisioning profile for com.sainaney.talaria (Mac Catalyst) saved as
#      tools/mac-release/Talaria.provisionprofile. Without it the app cannot use the Keychain.

sign_id := env("TALARIA_SIGN_ID", "Developer ID Application")
notary_profile := env("TALARIA_NOTARY_PROFILE", "svi-app-notary")

derived := justfile_directory() / "DerivedData"
built := derived / "Build/Products/Release-maccatalyst/Talaria.app"
dist := justfile_directory() / "dist"
release := justfile_directory() / "tools/mac-release"

# List the recipes.
default:
    @just --list

# Compile the Mac app, unsigned. Signing happens in `dmg`, so no Xcode account or profile is needed.
build:
    xcodebuild -project talaria.xcodeproj -scheme talaria -configuration Release \
        -destination 'generic/platform=macOS,variant=Mac Catalyst' \
        -derivedDataPath '{{derived}}' CODE_SIGNING_ALLOWED=NO -quiet build

# Build, sign, package as dist/Talaria.dmg, and notarize it.
dmg: build
    #!/usr/bin/env bash
    set -euo pipefail
    id='{{sign_id}}'
    profile='{{release}}/Talaria.provisionprofile'
    test -f "$profile" || { echo "Missing $profile (the Developer ID provisioning profile for com.sainaney.talaria)."; exit 1; }
    stage="$(mktemp -d)"
    trap 'rm -rf "$stage"' EXIT
    app="$stage/Talaria.app"
    ditto '{{built}}' "$app"
    helper="$app/Contents/Helpers/TalariaRecorder.app"
    test -d "$helper" || { echo "The recorder is missing from the build."; exit 1; }
    # The profile is what lets the app use the Keychain and its app group.
    cp "$profile" "$app/Contents/embedded.provisionprofile"

    sign() { codesign --force --options runtime --timestamp --sign "$id" "$@"; }

    # Inside out: bundled code first, then the recorder, then the app around them.
    find "$app/Contents" \( -name '*.dylib' -o -name '*.framework' -o -name '*.appex' \) -print0 |
        while IFS= read -r -d '' item; do sign "$item"; done
    sign --entitlements '{{release}}/TalariaRecorder.entitlements' "$helper"
    sign --entitlements '{{release}}/Talaria.entitlements' "$app"
    codesign --verify --deep --strict "$app"

    mkdir -p '{{dist}}'
    dmg='{{dist}}/Talaria.dmg'
    ln -s /Applications "$stage/Applications"
    hdiutil create -quiet -volname Talaria -srcfolder "$stage" -ov -format UDZO "$dmg"
    codesign --force --timestamp --sign "$id" "$dmg"
    xcrun notarytool submit "$dmg" --keychain-profile '{{notary_profile}}' --wait
    xcrun stapler staple "$dmg"
    echo "Built and notarized $dmg"
