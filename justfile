# Release and verification recipes for Overlook (me.thebo.Overlook).

team_id := "ATQ45662TX"

# Run Swift package tests across all test packages.
test:
    swift test --package-path Packages/OverlookFoundation
    swift test --package-path Packages/OverlookDevice
    swift test --package-path Packages/OverlookInput
    swift test --package-path Packages/OverlookStreaming
    swift test --package-path Packages/OverlookUI

# Store App Store Connect API key for Apple notarization in the macOS login Keychain (one-time setup).
setup-notary key key_id issuer profile="overlook-notary":
    xcrun notarytool store-credentials "{{profile}}" --key "{{key}}" --key-id "{{key_id}}" --issuer "{{issuer}}"

# Build, thin to arm64, sign (Developer ID + notarize, or Apple Development fallback), package DMG/ZIP, and upload GitHub Release.
release-arm64 version="1.8.0" identity="" notary_profile="overlook-notary":
    #!/usr/bin/env bash
    set -euo pipefail

    sign_id="{{identity}}"
    use_dev_id=false
    if [[ -n "$sign_id" ]]; then
        if [[ "$sign_id" == "Developer ID Application:"* ]] || \
           security find-identity -v -p codesigning | grep -F -- "$sign_id" | grep -q "Developer ID Application:"; then
            use_dev_id=true
        fi
    else
        sign_id="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.*({{team_id}})\)".*/\1/p' | head -n 1 || true)"
        if [[ -n "$sign_id" ]]; then
            use_dev_id=true
        else
            while IFS= read -r sha; do
                [[ -z "$sha" ]] && continue
                if security find-certificate -a -Z -p -c "Apple Development:" | awk -v target="$sha" '
                    /^SHA-1 hash:/ { match_sha = ($3 == target) }
                    /BEGIN CERTIFICATE/,/END CERTIFICATE/ { if (match_sha) print }
                ' | openssl x509 -noout -subject 2>/dev/null | grep -q "OU *= *{{team_id}}"; then
                    sign_id="$sha"
                    break
                fi
            done < <(security find-identity -v -p codesigning | awk '/"Apple Development:/ && length($2) == 40 { print $2 }')
        fi
    fi
    if [[ -z "$sign_id" ]]; then
        echo "Error: no Developer ID Application or Apple Development certificate found for team {{team_id}}." >&2
        exit 1
    fi
    if [[ "$use_dev_id" == "true" ]]; then
        if ! xcrun notarytool history --keychain-profile "{{notary_profile}}" >/dev/null 2>&1; then
            echo "Error: notarization keychain profile '{{notary_profile}}' is not configured." >&2
            echo "Run: just setup-notary <path-to-AuthKey.p8> <key-id> <issuer-id>" >&2
            exit 1
        fi
    else
        echo "Warning: no Developer ID Application certificate found for team {{team_id}}; signing with Apple Development ($sign_id, unnotarized)." >&2
    fi

    stage=".build/release/stage"
    app="$stage/Overlook.app"
    dmg=".build/release/Overlook-{{version}}-arm64.dmg"
    zip=".build/release/Overlook-{{version}}-arm64.zip"
    entitlements="Overlook/Overlook.entitlements"

    if grep -q '\$(' "$entitlements"; then
        echo "Error: unresolved build placeholder found in $entitlements." >&2
        exit 1
    fi

    xcodebuild build -project Overlook.xcodeproj -scheme Overlook -configuration Release \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath .build/release/DerivedData \
        -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=NO MARKETING_VERSION={{version}} CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO

    rm -rf "$stage" .build/release/dmg "$dmg" "$zip"
    mkdir -p "$stage" .build/release/dmg
    ditto .build/release/DerivedData/Build/Products/Release/Overlook.app "$app"

    # Drop any development provisioning profile so AMFI and notarization pass cleanly.
    rm -f "$app/Contents/embedded.provisionprofile"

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
    if [[ "$use_dev_id" == "true" ]]; then
        codesign --force --timestamp --sign "$sign_id" "$dmg"

        xcrun notarytool submit "$dmg" --keychain-profile "{{notary_profile}}" --wait
        xcrun stapler staple "$dmg"
        xcrun stapler staple "$app"
        xcrun stapler validate "$dmg"
        xcrun stapler validate "$app"
        spctl --assess --type execute --verbose=4 "$app"
        spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg"
        release_notes="Signed with Developer ID Application ({{team_id}}) and notarized by Apple. Build for macOS 27+ Apple Silicon."
    else
        release_notes="Signed with Apple Development ({{team_id}}, unnotarized). Build for macOS 27+ Apple Silicon."
    fi

    ditto -c -k --keepParent "$app" "$zip"

    git tag -f "v{{version}}"
    git push -f origin "v{{version}}"
    if gh release view "v{{version}}" --repo jborkowski/Overlook >/dev/null 2>&1; then
        gh release upload "v{{version}}" --repo jborkowski/Overlook --clobber "$dmg" "$zip"
    else
        gh release create "v{{version}}" --repo jborkowski/Overlook \
            --title "Overlook v{{version}} (macOS 27 arm64)" \
            --notes "$release_notes" \
            "$dmg" "$zip"
    fi
    rm -rf .build/release

# Build, install, and launch the Release app on the connected iPad.
ipad device=`just _ipad-device`: (ipad-install device) (ipad-launch device)

# Build and install the Release app without launching it.
ipad-install device=`just _ipad-device`:
    xcodebuild build -quiet -project Overlook.xcodeproj -scheme Overlook -configuration Release \
        -destination {{quote("platform=iOS,id=" + device)}} -derivedDataPath .build/ipad \
        -skipPackageUpdates -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
        GCC_GENERATE_DEBUGGING_SYMBOLS=NO ENABLE_DEBUG_DYLIB=NO COPY_PHASE_STRIP=YES STRIP_INSTALLED_PRODUCT=YES
    xcrun devicectl device install app --device {{quote(device)}} .build/ipad/Build/Products/Release-iphoneos/Overlook.app

# Launch the installed app without a debugger.
ipad-launch device=`just _ipad-device`:
    xcrun devicectl device process launch --device {{quote(device)}} me.thebo.Overlook

_ipad-device:
    #!/usr/bin/env python3
    import json, subprocess, sys

    devices = json.loads(subprocess.check_output(["xcrun", "xcdevice", "list", "--timeout", "3"]))
    ipads = [d for d in devices if d["available"] and not d["simulator"] and d["modelCode"].startswith("iPad")]
    if not ipads:
        sys.exit("No available iPad. Connect and unlock your iPad, then try again.")
    if len(ipads) > 1:
        for d in ipads:
            print(d["name"], d["identifier"], file=sys.stderr)
        sys.exit("Multiple iPads available. Pass a device ID, e.g. just ipad <id>.")
    print(ipads[0]["identifier"])

# Build, install, and launch the Release app on the connected Apple Vision Pro.
vision device=`just _vision-device`: (vision-install device) (vision-launch device)

# Build and install the Release app on Apple Vision Pro without launching it.
vision-install device=`just _vision-device`:
    xcodebuild build -quiet -project Overlook.xcodeproj -scheme Overlook -configuration Release \
        -destination {{quote("platform=visionOS,id=" + device)}} -derivedDataPath .build/vision \
        -skipPackageUpdates -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
        GCC_GENERATE_DEBUGGING_SYMBOLS=NO ENABLE_DEBUG_DYLIB=NO COPY_PHASE_STRIP=YES STRIP_INSTALLED_PRODUCT=YES
    xcrun devicectl device install app --device {{quote(device)}} .build/vision/Build/Products/Release-xros/Overlook.app

# Launch the installed app on Apple Vision Pro without a debugger.
vision-launch device=`just _vision-device`:
    xcrun devicectl device process launch --device {{quote(device)}} me.thebo.Overlook

_vision-device:
    #!/usr/bin/env python3
    import json, subprocess, sys

    devices = json.loads(subprocess.check_output(["xcrun", "xcdevice", "list", "--timeout", "3"]))
    visions = [
        d for d in devices
        if d["available"] and not d["simulator"]
        and (d.get("modelCode", "").startswith("RealityDevice") or d.get("platform") == "com.apple.platform.xros")
    ]
    if not visions:
        sys.exit("No available Apple Vision Pro. Connect and wake your Apple Vision Pro, then try again.")
    if len(visions) > 1:
        for d in visions:
            print(d["name"], d["identifier"], file=sys.stderr)
        sys.exit("Multiple Apple Vision Pro devices available. Pass a device ID, e.g. just vision <id>.")
    print(visions[0]["identifier"])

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
