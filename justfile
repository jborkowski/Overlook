# Release and verification recipes for Overlook (me.thebo.Overlook).

# Build, thin to arm64, sign with Apple Development (ATQ45662TX), package DMG/ZIP, and upload GitHub Release.
release-arm64 version="1.2.0" identity="5BDF839BECCCADF1DEC070617558E7CFD076261B":
    #!/usr/bin/env bash
    set -euo pipefail
    stage=".build/release/stage"
    app="$stage/Overlook.app"
    dmg=".build/release/Overlook-{{version}}-arm64.dmg"
    zip=".build/release/Overlook-{{version}}-arm64.zip"

    xcodebuild build -project Overlook.xcodeproj -scheme Overlook -configuration Release \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath .build/release/DerivedData \
        -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -allowProvisioningUpdates

    rm -rf "$stage" .build/release/dmg "$dmg" "$zip"
    mkdir -p "$stage" .build/release/dmg
    ditto .build/release/DerivedData/Build/Products/Release/Overlook.app "$app"

    # Preserve Xcode's resolved entitlements (application-identifier, team-identifier, keychain-access-groups).
    entitlements=".build/release/resolved.entitlements"
    codesign -d --entitlements :- "$app" > "$entitlements" 2>/dev/null || cp Overlook/Overlook.entitlements "$entitlements"
    if grep -q '\$(' "$entitlements"; then
        echo "Error: unresolved build placeholder found in entitlements:" >&2
        cat "$entitlements" >&2
        exit 1
    fi

    webrtc="$app/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"
    if [[ "$(lipo -archs "$webrtc")" != "arm64" ]]; then
        lipo -thin arm64 "$webrtc" -output "${webrtc}.arm64"
        mv "${webrtc}.arm64" "$webrtc"
    fi

    codesign --force --options runtime --timestamp --sign "{{identity}}" \
        "$app/Contents/Frameworks/WebRTC.framework/Versions/A"
    codesign --force --options runtime --timestamp --entitlements "$entitlements" \
        --sign "{{identity}}" "$app"
    codesign --verify --deep --strict --verbose=2 "$app"
    ! codesign -d --entitlements :- "$app" 2>/dev/null | grep -q '\$('

    ditto "$app" .build/release/dmg/Overlook.app
    ln -s /Applications .build/release/dmg/Applications
    hdiutil create -quiet -volname Overlook -srcfolder .build/release/dmg -format UDZO "$dmg"
    hdiutil verify -quiet "$dmg"
    ditto -c -k --keepParent "$app" "$zip"

    git tag -f "v{{version}}"
    git push -f origin "v{{version}}"
    if gh release view "v{{version}}" --repo jborkowski/Overlook >/dev/null 2>&1; then
        gh release upload "v{{version}}" --repo jborkowski/Overlook --clobber "$dmg" "$zip"
    else
        gh release create "v{{version}}" --repo jborkowski/Overlook \
            --title "Overlook v{{version}} (macOS 27 arm64)" \
            --notes "Signed with Apple Development (ATQ45662TX, unnotarized). Build for macOS 27+ Apple Silicon." \
            "$dmg" "$zip"
    fi
    rm -rf .build/release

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
