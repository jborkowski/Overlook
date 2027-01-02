# Release and verification recipes for Overlook (me.thebo.Overlook).

team_id := "ATQ45662TX"

# Run Swift package tests across all test packages.
test:
    swift test --package-path Packages/OverlookFoundation
    swift test --package-path Packages/OverlookDevice
    swift test --package-path Packages/OverlookInput
    swift test --package-path Packages/OverlookStreaming
    swift test --package-path Packages/OverlookUI

# Run audio & microphone pipeline benchmarks (e.g. 'just audio-benchmark --offline' or '--host rizokvm').
audio-benchmark *args="--offline":
    swift run --package-path Packages/OverlookStreaming -c release AudioPipelineBenchmark {{args}}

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

# Clone gl-inet/glkvm, apply & compile the 3 HID .pyc files for Python 3.12, back up originals on /userdata, deploy via tar-over-ssh, restart S98kvmd, and verify health.
comet-deploy host="root@glkvm.local":
    #!/usr/bin/env bash
    set -euo pipefail

    host="{{host}}"
    remote_site="/usr/lib/python3.12/site-packages"
    backup_dir="/userdata/kvmd-hid-backup"
    patch_file="{{justfile_directory()}}/contrib/glkvm-hid/glkvm-low-latency-hid.patch"
    hid_pyc_files=(
        "kvmd/plugins/hid/otg/keyboard.pyc"
        "kvmd/plugins/hid/otg/mouse.pyc"
        "kvmd/plugins/hid/otg/device.pyc"
    )

    workdir="$(mktemp -d)"
    trap 'rm -rf "$workdir"' EXIT

    echo "Cloning gl-inet/glkvm (shallow) into temp workspace..."
    git clone --quiet --depth 1 https://github.com/gl-inet/glkvm.git "$workdir/glkvm"

    echo "Compiling unpatched server.py and applying HID patch..."
    PYTHONDONTWRITEBYTECODE=1 uv run --python 3.12 python -B - "$workdir" <<'PY'
    import hashlib, pathlib, py_compile, sys
    w = pathlib.Path(sys.argv[1])
    srv = w / "glkvm/kvmd/apps/kvmd/server.py"
    srv_pyc = w / "server.unpatched.pyc"
    py_compile.compile(str(srv), cfile=str(srv_pyc), dfile="kvmd/apps/kvmd/server.py", optimize=0, invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
    print(hashlib.sha256(srv_pyc.read_bytes()[16:]).hexdigest())
    PY
    server_unpatched_hash="$(PYTHONDONTWRITEBYTECODE=1 uv run --python 3.12 python -B -c "import hashlib, pathlib; print(hashlib.sha256(pathlib.Path('$workdir/server.unpatched.pyc').read_bytes()[16:]).hexdigest())")"

    git -C "$workdir/glkvm" apply "$patch_file"

    hashes="$(PYTHONDONTWRITEBYTECODE=1 uv run --python 3.12 python -B - "$workdir" "${hid_pyc_files[@]}" <<'PY'
    import hashlib, pathlib, py_compile, sys
    w = pathlib.Path(sys.argv[1])
    out = w / "out"
    digests = []
    for rel_pyc in sys.argv[2:]:
        rel_py = rel_pyc[:-1]
        src = w / "glkvm" / rel_py
        dst = out / rel_pyc
        dst.parent.mkdir(parents=True, exist_ok=True)
        py_compile.compile(str(src), cfile=str(dst), dfile=rel_py, optimize=0, invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
        digests.append(hashlib.sha256(dst.read_bytes()[16:]).hexdigest())
    print(" ".join(digests))
    PY
    )"

    echo "Checking device bytecode state and refreshing /userdata backup if unpatched on $host..."
    ssh "$host" "python3 -B - '$remote_site' '$backup_dir' '$server_unpatched_hash' '$hashes' '${hid_pyc_files[*]}'" <<'REMOTE_PY'
    import hashlib, pathlib, shutil, sys

    remote_site = pathlib.Path(sys.argv[1])
    backup_dir = pathlib.Path(sys.argv[2])
    expected_server_hash = sys.argv[3]
    patched_hashes = sys.argv[4].split()
    hid_files = sys.argv[5].split()

    def code_sha256(path: pathlib.Path) -> str:
        return hashlib.sha256(path.read_bytes()[16:]).hexdigest()

    server_pyc = remote_site / "kvmd/apps/kvmd/server.pyc"
    if server_pyc.is_file() and code_sha256(server_pyc) == expected_server_hash:
        print("Note: device server.pyc matches gl-inet/glkvm main, but default comet-deploy deploys only the 3 HID .pyc files.")
    else:
        print("Skipping server.pyc (device bytecode diverges from gl-inet/glkvm main; Overlook does not require server.py changes).")

    needs_backup = False
    for rel, patched_digest in zip(hid_files, patched_hashes):
        cur = remote_site / rel
        if not cur.is_file():
            raise SystemExit(f"Missing expected device file: {cur}")
        if code_sha256(cur) != patched_digest:
            needs_backup = True

    if needs_backup:
        tmp_backup = backup_dir.with_name(backup_dir.name + ".tmp")
        if tmp_backup.exists():
            shutil.rmtree(tmp_backup)
        for rel in hid_files:
            dst = tmp_backup / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(remote_site / rel, dst)
        if backup_dir.exists():
            shutil.rmtree(backup_dir)
        tmp_backup.rename(backup_dir)
        print(f"Backed up original HID .pyc files to {backup_dir}")
    else:
        print(f"Device HID .pyc files already match patched bytecode; keeping existing backup at {backup_dir}")
    REMOTE_PY

    echo "Deploying 3 patched HID .pyc files to $host via tar over SSH..."
    COPYFILE_DISABLE=1 tar --no-xattrs --format ustar -C "$workdir/out" -cf - "${hid_pyc_files[@]}" | ssh "$host" "tar -xf - -C '$remote_site'"

    just _comet-restart-and-check "$host"

# Restore original HID .pyc files from /userdata/kvmd-hid-backup, restart S98kvmd, and verify health on a Comet device.
comet-rollback host="root@glkvm.local":
    #!/usr/bin/env bash
    set -euo pipefail

    host="{{host}}"
    remote_site="/usr/lib/python3.12/site-packages"
    backup_dir="/userdata/kvmd-hid-backup"
    hid_pyc_files=(
        "kvmd/plugins/hid/otg/keyboard.pyc"
        "kvmd/plugins/hid/otg/mouse.pyc"
        "kvmd/plugins/hid/otg/device.pyc"
    )

    echo "Restoring original HID .pyc files on $host from $backup_dir..."
    ssh "$host" "python3 -B - '$remote_site' '$backup_dir' '${hid_pyc_files[*]}'" <<'REMOTE_PY'
    import pathlib, shutil, sys

    remote_site = pathlib.Path(sys.argv[1])
    backup_dir = pathlib.Path(sys.argv[2])
    hid_files = sys.argv[3].split()

    pairs = []
    for rel in hid_files:
        nested = backup_dir / rel
        flat = backup_dir / pathlib.Path(rel).name
        src = nested if nested.is_file() else flat
        if not src.is_file():
            raise SystemExit(f"Missing backup file: {nested} (or {flat})")
        pairs.append((src, remote_site / rel))
    for src, dst in pairs:
        shutil.copy2(src, dst)
    print("Restored original HID .pyc files")
    REMOTE_PY

    just _comet-restart-and-check "$host"

_comet-restart-and-check host:
    #!/usr/bin/env bash
    set -euo pipefail

    host="{{host}}"
    echo "Restarting kvmd (/etc/init.d/S98kvmd) on $host..."
    ssh "$host" "/etc/init.d/S98kvmd restart"

    echo "Running kvmd health check on $host..."
    ssh "$host" '
        set -eu
        i=0
        code=""
        while [ "$i" -lt 15 ]; do
            if pgrep -f "[/]kvmd" >/dev/null 2>&1; then
                code="$(curl -ksS -o /dev/null -w "%{http_code}" https://127.0.0.1/api/info || curl -sS -o /dev/null -w "%{http_code}" http://127.0.0.1/api/info || true)"
                if [ "$code" = "200" ] || [ "$code" = "401" ]; then
                    echo "kvmd healthy (HTTP $code)"
                    exit 0
                fi
            fi
            i=$((i + 1))
            sleep 1
        done
        echo "kvmd health check failed (last HTTP code: ${code:-none})" >&2
        exit 1
    '
