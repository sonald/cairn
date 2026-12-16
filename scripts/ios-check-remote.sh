#!/usr/bin/env bash
# The caller supplies a disposable Linux test account with Integration/project.
# This starts sandboxed servers and clears this fixture's iOS analysis cache.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 7 ]]; then
    echo "Usage: $0 simulator-udid host port user absolute-test-key-path SHA256:host-key absolute-fixture-directory" >&2
    exit 2
fi
simulator=$1
shift
derived=${CAIRN_IOS_DERIVED:-"$PWD/iOS/.build/DerivedData"}
xcodegen generate --spec iOS/project.yml
xcodebuild -quiet -project iOS/Cairn.xcodeproj -scheme Cairn -configuration Debug \
    -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build
products="$derived/Build/Products/Debug-iphonesimulator"
objects="$derived/Build/Intermediates.noindex/Cairn.build/Debug-iphonesimulator/Cairn.build/Objects-normal/arm64"
# Use the exact C grammar objects and Swift modules compiled for the app.
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -package-name Cairn \
    -I "$products" -L "$products" -I iOS/Modules -I Sources/CLibGit2 \
    -Xcc -ISources/CTreeSitter/include -Xcc -IiOS/.build/git2/iphonesimulator/include \
    -L iOS/.build/git2/iphonesimulator/lib \
    iOS/Cairn/Remote/{RemoteAnalysis,SSHConnection,SFTPSnapshot}.swift iOS/Integration/RemoteCheck.swift \
    "$objects"/{lib,parser-*,scanner-*}.o \
    -lCodeInsightCore -lCodeInsightEngine -lCodeInsightGit -lCodeInsightExact -lCodeInsightGoExtractor \
    -lCodeInsightPythonExtractor -lCodeInsightRustExtractor -lCodeInsightTypeScriptExtractor \
    -lTreeSitterKit -lCSSH2 -lssl -lsqlite3 -lz -liconv -lgit2 -o "$derived/RemoteCheck"
xcrun simctl spawn "$simulator" "$derived/RemoteCheck" "$@"
