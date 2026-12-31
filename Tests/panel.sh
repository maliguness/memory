#!/bin/zsh
set -eu
project=${0:A:h:h}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/memory-panel.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
app="$scratch/MemoryPanelTest.app"
mkdir -p "$app/Contents/MacOS"
sed -e 's/$(EXECUTABLE_NAME)/MemoryPanelTest/' -e 's/$(PRODUCT_NAME)/MemoryPanelTest/g' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/local.maligunes.Memory.PanelTest/' \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/27.0/' "$project/Info.plist" > "$app/Contents/Info.plist"
xcrun swiftc -parse-as-library -module-cache-path "$scratch/cache" -O -D MEMORY_UI_TEST \
    "$project"/Sources/*.swift -o "$app/Contents/MacOS/MemoryPanelTest"
/usr/bin/codesign --force --sign - "$app"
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
"$app/Contents/MacOS/MemoryPanelTest" "$fixture"
