#!/bin/zsh
set -eu
project=${0:A:h:h}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/memory-verification.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
fixture="$scratch/MemoryQuitFixture.app"
mkdir -p "$fixture/Contents/MacOS"
cat > "$fixture/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.maligunes.Memory.QuitFixture</string>
<key>CFBundleExecutable</key><string>MemoryQuitFixture</string>
<key>CFBundleName</key><string>MemoryQuitFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun swiftc -parse-as-library -module-cache-path "$scratch/cache" -O "$project/Tests/Fixture.swift" \
    -o "$fixture/Contents/MacOS/MemoryQuitFixture"
/usr/bin/codesign --force --sign - "$fixture"
xcrun swiftc -parse-as-library -module-cache-path "$scratch/cache" -O "$project/Tests/Verify.swift" \
    "$project/Sources/"{SystemMemory,Processes,ProcessDetails,Applications,Recommendations,Termination,Activity,Signals,CommandFacts,IdentitySources,IdentityModel,IdentityRules,Identification,Detectors,Scoring,SessionModel,Preferences,PanelModel,PanelBuilder,PanelState}.swift \
    "$project/Tests/VerifyIdentity.swift" \
    "$project/Tests/VerifyDetectors.swift" \
    "$project/Tests/VerifyScoring.swift" \
    "$project/Tests/VerifySessions.swift" \
    "$project/Tests/VerifyWatch.swift" \
    "$project/Tests/VerifyPreferences.swift" \
    "$project/Tests/PanelFixtures.swift" \
    "$project/Tests/VerifyPanel.swift" -o "$scratch/verify"
if [[ ${1:-} == --* ]]; then
    "$scratch/verify" "$@"
else
    "$scratch/verify" "$fixture"
fi
