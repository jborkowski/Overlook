# Release and verification recipes for Overlook (me.thebo.Overlook).

team_id := "ATQ45662TX"

# Store Apple notarization credentials in the macOS login Keychain (one-time setup).
setup-notary apple_id profile="overlook-notary":
    xcrun notarytool store-credentials "{{profile}}" --apple-id "{{apple_id}}" --team-id "{{team_id}}"

# Build, thin to arm64, sign with Developer ID, notarize, staple, package DMG/ZIP, and upload GitHub Release.
release-arm64 version="1.5.0" identity="" notary_profile="overlook-notary":
    #!/usr/bin/env bash
    set -euo pipefail

    sign_id="{{identity}}"
    if [[ -z "$sign_id" ]]; then
        sign_id="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.*({{team_id}})\)".*/\1/p' | head -n 1)"
    fi
    if [[ -z "$sign_id" ]]; then
        echo "Error: no Developer ID Application certificate found for team {{team_id}}." >&2
        echo "Create one in Xcode -> Settings -> Accounts -> Manage Certificates -> + -> Developer ID Application." >&2
        exit 1
    fi
    if ! xcrun notarytool history --keychain-profile "{{notary_profile}}" >/dev/null 2>&1; then
        echo "Error: notarization keychain profile '{{notary_profile}}' is not configured." >&2
        echo "Run: just setup-notary <your-apple-id>" >&2
        exit 1
    fi

    stage=".build/release/stage"
    app="$stage/Overlook.app"
    dmg=".build/release/Overlook-{{version}}-arm64.dmg"
    zip=".build/release/Overlook-{{version}}-arm64.zip"
    entitlements=".build/release/developer-id.entitlements"

    xcodebuild build -project Overlook.xcodeproj -scheme Overlook -configuration Release \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath .build/release/DerivedData \
        -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO

    rm -rf "$stage" .build/release/dmg "$dmg" "$zip"
    mkdir -p "$stage" .build/release/dmg
    ditto .build/release/DerivedData/Build/Products/Release/Overlook.app "$app"

    # Drop any development provisioning profile and use unrestricted Hardened Runtime entitlements
    # so AMFI and notarization pass without a Developer ID provisioning profile.
    rm -f "$app/Contents/embedded.provisionprofile"
    cat > "$entitlements" <<'PLIST'
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.app-sandbox</key>
        <false/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
    </dict>
    </plist>
    PLIST

    webrtc="$app/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"
    if [[ "$(lipo -archs "$webrtc")" != "arm64" ]]; then
        lipo -thin arm64 "$webrtc" -output "${webrtc}.arm64"
        mv "${webrtc}.arm64" "$webrtc"
    fi

    codesign --force --options runtime --timestamp --sign "$sign_id" \
        "$app/Contents/Frameworks/WebRTC.framework/Versions/A"
    codesign --force --options runtime --timestamp --entitlements "$entitlements" \
        --sign "$sign_id" "$app"
    codesign --verify --deep --strict --verbose=2 "$app"

    ditto "$app" .build/release/dmg/Overlook.app
    ln -s /Applications .build/release/dmg/Applications
    hdiutil create -quiet -volname Overlook -srcfolder .build/release/dmg -format UDZO "$dmg"
    hdiutil verify -quiet "$dmg"
    codesign --force --timestamp --sign "$sign_id" "$dmg"

    xcrun notarytool submit "$dmg" --keychain-profile "{{notary_profile}}" --wait
    xcrun stapler staple "$dmg"
    xcrun stapler staple "$app"
    xcrun stapler validate "$dmg"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=4 "$app"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg"

    ditto -c -k --keepParent "$app" "$zip"

    git tag -f "v{{version}}"
    git push -f origin "v{{version}}"
    if gh release view "v{{version}}" --repo jborkowski/Overlook >/dev/null 2>&1; then
        gh release upload "v{{version}}" --repo jborkowski/Overlook --clobber "$dmg" "$zip"
    else
        gh release create "v{{version}}" --repo jborkowski/Overlook \
            --title "Overlook v{{version}} (macOS 27 arm64)" \
            --notes "Signed with Developer ID Application ({{team_id}}) and notarized by Apple. Build for macOS 27+ Apple Silicon." \
            "$dmg" "$zip"
    fi
    rm -rf .build/release

# Build Release arm64 and install directly into /Applications without notarizing or browser quarantine.
install identity="":
    #!/usr/bin/env bash
    set -euo pipefail

    sign_id="{{identity}}"
    if [[ -z "$sign_id" ]]; then
        sign_id="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.*({{team_id}})\)".*/\1/p' | head -n 1)"
    fi
    use_dev_id=true
    if [[ -z "$sign_id" ]]; then
        use_dev_id=false
        sign_id="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:.*({{team_id}})\)".*/\1/p' | head -n 1)"
    fi
    if [[ -z "$sign_id" ]]; then
        echo "Error: no Developer ID Application or Apple Development certificate found for team {{team_id}}." >&2
        exit 1
    fi

    stage=".build/install/stage"
    app="$stage/Overlook.app"
    rm -rf .build/install
    mkdir -p "$stage"

    if [[ "$use_dev_id" == "true" ]]; then
        xcodebuild build -project Overlook.xcodeproj -scheme Overlook -configuration Release \
            -destination 'platform=macOS,arch=arm64' \
            -derivedDataPath .build/install/DerivedData \
            -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
            ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
        ditto .build/install/DerivedData/Build/Products/Release/Overlook.app "$app"
        rm -f "$app/Contents/embedded.provisionprofile"
        entitlements=".build/install/developer-id.entitlements"
        cat > "$entitlements" <<'PLIST'
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.app-sandbox</key>
        <false/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
    </dict>
    </plist>
    PLIST
    else
        xcodebuild build -project Overlook.xcodeproj -scheme Overlook -configuration Release \
            -destination 'platform=macOS,arch=arm64' \
            -derivedDataPath .build/install/DerivedData \
            -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
            ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -allowProvisioningUpdates
        ditto .build/install/DerivedData/Build/Products/Release/Overlook.app "$app"
        entitlements=".build/install/resolved.entitlements"
        codesign -d --entitlements :- "$app" > "$entitlements" 2>/dev/null || cp Overlook/Overlook.entitlements "$entitlements"
        if grep -q '\$(' "$entitlements"; then
            echo "Error: unresolved build placeholder found in entitlements." >&2
            exit 1
        fi
    fi

    webrtc="$app/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"
    if [[ "$(lipo -archs "$webrtc")" != "arm64" ]]; then
        lipo -thin arm64 "$webrtc" -output "${webrtc}.arm64"
        mv "${webrtc}.arm64" "$webrtc"
    fi

    codesign --force --options runtime --timestamp --sign "$sign_id" \
        "$app/Contents/Frameworks/WebRTC.framework/Versions/A"
    codesign --force --options runtime --timestamp --entitlements "$entitlements" \
        --sign "$sign_id" "$app"
    codesign --verify --deep --strict --verbose=2 "$app"

    rm -rf /Applications/Overlook.app
    ditto "$app" /Applications/Overlook.app
    rm -rf .build/install
    echo "Installed /Applications/Overlook.app (signed with: $sign_id)"

# Sample CPU, idle wakeups, and memory for a running Overlook process.
profile-energy:
    #!/usr/bin/env bash
    set -euo pipefail
    pid="$(pgrep -x Overlook || true)"
    if [[ -z "$pid" ]]; then
        echo "Overlook is not running. Launch Overlook first and rerun 'just profile-energy'." >&2
        exit 1
    fi
    top -l 6 -s 10 -stats pid,command,cpu,idlew,mem -pid "$pid"
    echo ""
    echo "For detailed Apple Silicon power measurements, run:"
    echo '  sudo powermetrics --samplers tasks,gpu_power,cpu_power --show-process-energy -i 5000 -n 6 | grep -A 5 -B 1 -E "Overlook|GPU Power|Package Power"'
