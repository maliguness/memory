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
"$app/Contents/MacOS/MemoryPanelTest"
