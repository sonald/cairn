#!/usr/bin/env bash
# Local opt-in benchmark. Requires the same Apple Development identity and
# bundle ID as the installed Cairn. Does not copy sign-in data or preferences.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product codeinsight-app -Xswiftc -DJOURNEY_EVAL
bin="$(swift build --show-bin-path -Xswiftc -DJOURNEY_EVAL)"
app="$PWD/.build/journey-eval/Cairn.app"
mkdir -p "$app/Contents/"{MacOS,Resources,Helpers}
cp "$bin/codeinsight-app" "$app/Contents/MacOS/"
cp .build/cairn-ai/release/cairn-ai "$app/Contents/Helpers/"
cp -R "$bin"/CodeInsight_CodeInsight*.bundle "$app/Contents/Resources/"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.cairn.Cairn</string>
<key>CFBundleName</key><string>Cairn Journey Evaluation</string>
<key>CFBundleExecutable</key><string>codeinsight-app</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
identity="$(security find-identity -p codesigning -v | awk '/Apple Development:/{print $2;exit}')"
test -n "$identity"
codesign -f -s "$identity" "$app/Contents/Helpers/cairn-ai"
codesign -f -s "$identity" "$app"
codesign --verify --deep "$app"
codesign -dr - /Applications/Cairn.app 2>&1 | grep '^designated' > .build/journey-eval/installed.req
codesign -dr - "$app" 2>&1 | grep '^designated' | cmp - .build/journey-eval/installed.req
