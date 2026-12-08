#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"
python="$(command -v python3)"
if [ "${1:-}" = --build ]; then
    app='Auto Zoom Privacy Verifier.app'
    if [ -e "$app" ]; then
        printf '%s\n' 'Verifier already exists. Move the old app aside before rebuilding and granting access again.' >&2
        exit 1
    fi
    staging="$(mktemp -d "$PWD/.verifier.XXXXXXXX")"
    trap 'rm -rf "$staging"' EXIT
    bundle="$staging/$app"
    mkdir -p "$bundle/Contents/MacOS" "$staging/cache"
    /usr/bin/swiftc -O -module-cache-path "$staging/cache" zoom_accessibility.swift \
        -o "$bundle/Contents/MacOS/zoom_accessibility"
    cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.keith.autozoom.privacy-verifier</string>
    <key>CFBundleExecutable</key><string>zoom_accessibility</string>
    <key>CFBundleName</key><string>Auto Zoom Privacy Verifier</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
</dict></plist>
PLIST
    /usr/bin/codesign --force --sign - "$bundle"
    /bin/mv "$bundle" "$app"
fi
if [ -f config.json ]; then
    "$python" auto_zoom.py --dry-run
fi
/usr/bin/plutil -lint com.keith.autozoom.plist
"$python" -B -m unittest discover -s tests -v
if [ "${1:-}" = --calendar ]; then
    "$python" -B tests/calendar_probe.py
fi
