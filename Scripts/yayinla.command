#!/bin/zsh
# Dağıtılabilir Memory.app üretir: Release derlemesi, Developer ID imzası, noter onayı.
# Gerekenler: "Developer ID Application" sertifikası ve bir kez çalıştırılmış
#   xcrun notarytool store-credentials memory-notary
# Çalışan uygulamaya ve Applications klasörüne dokunmaz; hiçbir yere yayımlamaz.
set -eu
setopt pipefail
project=${0:A:h:h}
out=$project/.build/release
cd $project

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ { print $2; exit }')
[[ -n $identity ]] || { print "Developer ID Application sertifikası bulunamadı."; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
zip=$out/Memory-$version.zip
[[ -e $zip ]] && { print "$zip zaten var; sürümü artırın veya dosyayı taşıyın."; exit 1; }
mkdir -p $out

print "Release derlemesi..."
xcodebuild -project Memory.xcodeproj -scheme Memory -configuration Release \
    -derivedDataPath $out/DerivedData \
    OTHER_SWIFT_FLAGS="\$(inherited) -file-prefix-map $project=." \
    clean build > $out/build.log || { print "Derleme başarısız: $out/build.log"; exit 1; }
app=$out/DerivedData/Build/Products/Release/Memory.app

print "İmzalanıyor..."
# Hata ayıklama kayıtları derleyen Mac'in klasör yollarını taşır; imzadan önce çıkarılır.
strip -S $app/Contents/MacOS/Memory
codesign --force --options runtime --timestamp --sign $identity $app
codesign --verify --strict $app

print "Apple'a gönderiliyor (birkaç dakika sürebilir)..."
upload=$out/yukleme-$$.zip
ditto -c -k --keepParent $app $upload
xcrun notarytool submit $upload --keychain-profile memory-notary --wait | tee $out/notary.log
grep -q 'status: Accepted' $out/notary.log || {
    print "Onaylanmadı. Ayrıntı: xcrun notarytool log <id> --keychain-profile memory-notary"
    exit 1
}
xcrun stapler staple $app
spctl --assess --type execute --verbose=2 $app
ditto -c -k --keepParent $app $zip
print "\nHazır: $zip"
shasum -a 256 $zip
