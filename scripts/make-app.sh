#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_DIR="${CAIRN_OUTPUT_DIR:-$REPO_ROOT/.build/distribution}"
# Default: this Mac's Apple Development certificate, else ad-hoc. A
# certificate keeps the app's identity across rebuilds, so the Keychain's
# "Always Allow" for its saved keys holds; ad-hoc changes it every build.
SIGNING_IDENTITY="${CAIRN_CODESIGN_IDENTITY:-}"
BUNDLE_IDENTIFIER="${CAIRN_BUNDLE_IDENTIFIER:-dev.cairn.Cairn}"
NOTARY_PROFILE="${CAIRN_NOTARY_PROFILE:-}"
APPLE_ID="${CAIRN_NOTARY_APPLE_ID:-}"
TEAM_ID="${CAIRN_NOTARY_TEAM_ID:-}"
PASSWORD="${CAIRN_NOTARY_PASSWORD:-}"

usage() {
    echo "usage: $0 [--output DIR] [--signing-identity IDENTITY] [--bundle-id ID]"
    echo "          [--notary-profile PROFILE | --apple-id ID --team-id ID --password VALUE]"
}

# Parse arguments first so --help works before any libgit2 check.
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) OUTPUT_DIR="$2"; shift 2 ;;
        --signing-identity) SIGNING_IDENTITY="$2"; shift 2 ;;
        --bundle-id) BUNDLE_IDENTIFIER="$2"; shift 2 ;;
        --notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
        --apple-id) APPLE_ID="$2"; shift 2 ;;
        --team-id) TEAM_ID="$2"; shift 2 ;;
        --password) PASSWORD="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null |
        awk '/"Apple Development: / && !found { print $2; found=1 }')" || SIGNING_IDENTITY=""
    SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
fi

# Release bundles default to the vendored static, network-off libgit2 so the
# shipped app carries no SSH/TLS stack (the audit-tool security story). Requires
# scripts/vendor-libgit2.sh to have staged Vendor/libgit2 first; override with
# CAIRN_LIBGIT2=brew only for local dev bundles.
if [[ -z "${CAIRN_LIBGIT2:-}" ]]; then
    if [[ -f "$REPO_ROOT/Vendor/libgit2/lib/libgit2.a" ]]; then
        export CAIRN_LIBGIT2=vendored
    else
        echo "make-app: Vendor/libgit2 missing; run scripts/vendor-libgit2.sh for a" >&2
        echo "          static network-off release bundle, or set CAIRN_LIBGIT2=brew." >&2
        exit 1
    fi
fi

if [[ "${CAIRN_LIBGIT2:-}" == "vendored" ]]; then
    if [[ ! -f "$REPO_ROOT/Vendor/libgit2/lib/libgit2.a" ]]; then
        echo "make-app: CAIRN_LIBGIT2=vendored requires Vendor/libgit2; run scripts/vendor-libgit2.sh" >&2
        exit 1
    fi
    # An older vendoring bundled zlib without gzip, which broke remote gzip captures.
    # grep without -q reads all of nm's output, so pipefail cannot see SIGPIPE.
    if nm "$REPO_ROOT/Vendor/libgit2/lib/libgit2.a" 2>/dev/null | grep ' T _inflateInit2_$' >/dev/null; then
        echo "make-app: Vendor/libgit2 bundles its own zlib; re-run scripts/vendor-libgit2.sh" >&2
        exit 1
    fi
    # Refresh the CLibGit2 C target's generated public headers and shim (self-healing
    # after git clean -x or a vendored version bump).
    VENDORED_STAGE="$REPO_ROOT/Sources/CLibGit2Vendored"
    rm -rf "$VENDORED_STAGE"
    mkdir -p "$VENDORED_STAGE/include"
    cp -R "$REPO_ROOT/Vendor/libgit2/include"/* "$VENDORED_STAGE/include/"
    cp "$REPO_ROOT/Sources/CLibGit2/shim.h" "$VENDORED_STAGE/include/shim.h"
    cat > "$VENDORED_STAGE/shim.c" <<'EOF'
#include "shim.h"
EOF
    cat > "$VENDORED_STAGE/include/module.modulemap" <<'EOF'
module CLibGit2 [system] {
    header "shim.h"
    export *
}
EOF
fi

if [[ -n "$NOTARY_PROFILE" && ( -n "$APPLE_ID" || -n "$TEAM_ID" || -n "$PASSWORD" ) ]]; then
    echo "choose a notary profile or Apple ID credentials, not both" >&2
    exit 2
fi
if [[ -z "$NOTARY_PROFILE" && ( -n "$APPLE_ID" || -n "$TEAM_ID" || -n "$PASSWORD" ) ]] \
   && [[ -z "$APPLE_ID" || -z "$TEAM_ID" || -z "$PASSWORD" ]]; then
    echo "Apple ID notarization requires --apple-id, --team-id, and --password" >&2
    exit 2
fi

cd "$REPO_ROOT"
bash scripts/check-toolchain.sh
mkdir -p "$OUTPUT_DIR"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$REPO_ROOT/.build/clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$REPO_ROOT/.build/swift-module-cache}"

swift_options=()
if [[ -n "${CODEX_SANDBOX:-}" ]]; then
    swift_options=(
        --disable-sandbox
        --cache-path .build/cache
        --config-path .build/config
        --security-path .build/security
        --manifest-cache local
    )
fi

xcrun swiftc -parse-as-library \
    Sources/CodeInsightApp/CairnMark.swift scripts/make-icon.swift \
    -o .build/make-icon
.build/make-icon

swift build -c release --product codeinsight-app \
    ${swift_options[@]+"${swift_options[@]}"}
BIN_DIR="$(swift build -c release --show-bin-path \
    ${swift_options[@]+"${swift_options[@]}"})"
SOURCE_BINARY="$BIN_DIR/codeinsight-app"
test -x "$SOURCE_BINARY"

APP="$OUTPUT_DIR/Cairn.app"
ZIP="$OUTPUT_DIR/Cairn.zip"
rm -rf "$APP"
rm -f "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SOURCE_BINARY" "$APP/Contents/MacOS/codeinsight-app"
chmod 755 "$APP/Contents/MacOS/codeinsight-app"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# The AI helper (Rust, Helpers/cairn-ai) runs from Contents/Helpers.
mkdir -p "$APP/Contents/Helpers"
cp "$(bash scripts/build-ai-helper.sh | tail -1)" "$APP/Contents/Helpers/cairn-ai"
chmod 755 "$APP/Contents/Helpers/cairn-ai"
# SwiftPM resources must travel with the app, before signing it.
for target in CodeInsightApp CodeInsightAppModel CodeInsightReaderCore CodeInsightReaderUI; do
    resource_bundle="$BIN_DIR/CodeInsight_${target}.bundle"
    test -d "$resource_bundle"
    cp -R "$resource_bundle" "$APP/Contents/Resources/"
done
# Third-party notices for code linked into the binary. The base16 themes'
# LICENSE already travels inside the ReaderCore resource bundle.
licenses="$APP/Contents/Resources/Licenses"
mkdir -p "$licenses"
for grammar in CTreeSitter CTreeSitterGo CTreeSitterPython CTreeSitterRust CTreeSitterTypeScript; do
    cp "Sources/$grammar/LICENSE" "$licenses/$grammar-LICENSE"
done
cp Sources/CZstd/LICENSE "$licenses/zstd-LICENSE"
python3 scripts/ai-helper-notices.py "$licenses/cairn-ai"
if [[ "${CAIRN_LIBGIT2:-}" == "vendored" ]]; then
    cp Vendor/libgit2/LICENSE "$licenses/libgit2-LICENSE"
else
    # ponytail: dev bundles only; the other Homebrew dylibs' notices are not copied.
    cp "$(brew --prefix libgit2)/COPYING" "$licenses/libgit2-LICENSE"
fi

bundle_homebrew_dylibs() {
    local main_binary="$1"
    local frameworks="$APP/Contents/Frameworks"
    local -a queue=("$main_binary")
    local index=0
    mkdir -p "$frameworks"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$main_binary"

    while (( index < ${#queue[@]} )); do
        local binary="${queue[$index]}"
        index=$((index + 1))
        while IFS= read -r dependency; do
            local name destination
            name="$(basename "$dependency")"
            destination="$frameworks/$name"
            if [[ ! -e "$destination" ]]; then
                cp "$dependency" "$destination"
                chmod u+w "$destination"
                install_name_tool -id "@rpath/$name" "$destination"
                queue+=("$destination")
            fi
            install_name_tool -change "$dependency" "@rpath/$name" "$binary"
        done < <(otool -L "$binary" | awk 'NR > 1 { print $1 }' \
            | grep '^/opt/homebrew/' || true)
    done
}

if otool -L "$APP/Contents/MacOS/codeinsight-app" \
    | grep -q '^[[:space:]]*/opt/homebrew/'; then
    if [[ "${CAIRN_LIBGIT2:-}" == "vendored" ]]; then
        echo "make-app: vendored build must not reference Homebrew libraries:" >&2
        otool -L "$APP/Contents/MacOS/codeinsight-app" \
            | grep '^[[:space:]]*/opt/homebrew/' >&2
        exit 1
    fi
    echo "Bundling Homebrew dylibs (CAIRN_LIBGIT2=brew)."
    bundle_homebrew_dylibs "$APP/Contents/MacOS/codeinsight-app"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array><string>en</string><string>zh-Hans</string></array>
    <key>CFBundleName</key>
    <string>Cairn</string>
    <key>CFBundleDisplayName</key>
    <string>Cairn</string>
    <key>CFBundleExecutable</key>
    <string>codeinsight-app</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <!-- Placeholder: replace with the final reverse-DNS identifier before release. -->
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_IDENTIFIER</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>${CAIRN_VERSION:-0.8.0}</string>
    <key>CFBundleVersion</key>
    <string>${CAIRN_BUILD_VERSION:-1}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Project Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array><string>public.folder</string></array>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Shared Code Journey</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array><string>public.html</string></array>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>$BUNDLE_IDENTIFIER.journey</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLSchemes</key>
            <array><string>cairn</string></array>
        </dict>
    </array>
</dict>
</plist>
EOF

plutil -lint "$APP/Contents/Info.plist"

sign_args=(--force --sign "$SIGNING_IDENTITY" --options runtime)
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    sign_args+=(--timestamp=none)
else
    sign_args+=(--timestamp)
fi
if [[ -d "$APP/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' library; do
        codesign "${sign_args[@]}" "$library"
    done < <(find "$APP/Contents/Frameworks" -type f -name '*.dylib' -print0)
fi
codesign "${sign_args[@]}" "$APP/Contents/Helpers/cairn-ai"
app_sign_args=("${sign_args[@]}")
ADHOC_ENTITLEMENTS="$OUTPUT_DIR/.Cairn-ad-hoc.entitlements"
if [[ "$SIGNING_IDENTITY" == "-" && -d "$APP/Contents/Frameworks" ]]; then
    cat > "$ADHOC_ENTITLEMENTS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.disable-library-validation</key>
    <true/>
</dict>
</plist>
EOF
    app_sign_args+=(--entitlements "$ADHOC_ENTITLEMENTS")
fi
codesign "${app_sign_args[@]}" "$APP"
rm -f "$ADHOC_ENTITLEMENTS"
codesign --verify --strict --verbose=2 "$APP"
echo "signed with: $SIGNING_IDENTITY"

ditto -c -k --keepParent "$APP" "$ZIP"

notary_args=()
if [[ -n "$NOTARY_PROFILE" ]]; then
    notary_args=(--keychain-profile "$NOTARY_PROFILE")
elif [[ -n "$APPLE_ID" ]]; then
    notary_args=(--apple-id "$APPLE_ID" --team-id "$TEAM_ID" --password "$PASSWORD")
fi

if [[ ${#notary_args[@]} -gt 0 ]]; then
    if [[ "$SIGNING_IDENTITY" == "-" ]]; then
        echo "notarization requires a Developer ID signing identity" >&2
        exit 2
    fi
    xcrun notarytool submit "$ZIP" --wait "${notary_args[@]}"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
else
    echo "No notarization credentials; bundle is signed but not notarized."
fi

echo "app: $APP"
echo "zip: $ZIP"
