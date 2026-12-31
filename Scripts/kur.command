#!/bin/zsh
# Bu Mac'e kurar: Release derlemesi, doğrulama, Applications klasöründeki Memory.app ile değiştirme.
# Önceki kopya, yenisinin açıldığı görülmeden silinmez; bir adım başarısız olursa geri konur.
# Ağa çıkmaz, root istemez; imzaya, tercihlere, giriş öğesine ve izinlere dokunmaz.
# Sınama (yalnız MEMORY_KUR_HEDEF verilince; çalışan Memory'ye dokunmaz):
#   MEMORY_KUR_HEDEF=<klasör>    değiştirme o klasörde yapılır
#   MEMORY_KUR_DOGRULA=<komut>   açılış denetiminin yerine çalışır
#   MEMORY_KUR_DUR=6             betik değiştirmenin ortasında kendini keser
set -eu
setopt pipefail
project=${0:A:h:h}
deneme=${MEMORY_KUR_HEDEF:-}
hedef=${${deneme:-/Applications}:A}
[[ $hedef == /Applications ]] && deneme=
cd $project

tarih=$(date +%Y%m%d-%H%M%S)
app=$hedef/Memory.app
yeni=$app.yeni
onceki=$app.onceki-$tarih
bozuk=$app.bozuk-$tarih
program=$app/Contents/MacOS/Memory
derlenen=.build/DerivedData/Build/Products/Release/Memory.app

# 0: kurulu kopyaya dokunulmadı, 1: eskisi ayrılıyor, 2: yenisi yerine konuyor, 3: bitti.
# Her değer, anlattığı taşımadan önce yazılır; geri_al hangisinin yapıldığını dosyalara bakarak anlar.
asama=0
geri_al() {
    setopt localoptions noerrexit
    # Geri alma yarıda kesilmez.
    trap '' INT TERM HUP
    if (( asama == 2 )) && [[ -e $app ]]; then mv $app $bozuk; fi
    if (( asama == 1 || asama == 2 )) && [[ -e $onceki ]]; then
        [[ ! -e $app ]] && mv $onceki $app || print -r -- "Önceki kopya geri konamadı: $onceki"
    fi
    rm -rf -- $yeni
    asama=0
}
# zsh, bir işlevin içinde set -e ile biten betikte çıkış tuzağını çalıştırmaz: geri alınması
# gereken komutlar işlev dışında durur, işlevler yalnız dur ile bitirir.
trap geri_al EXIT
trap 'geri_al; exit 130' INT TERM HUP

dur() {
    print -r -- "$1"
    exit 1
}
calisanlar() {
    ps -axo comm= | sed -n '\#/Memory\.app/Contents/MacOS/Memory$#p'
}
calisiyor() {
    local -a yollar
    yollar=(${(f)"$(calisanlar)"})
    (( ${yollar[(Ie)$program]} ))
}
baska_kopya_yok() {
    local -a yollar
    yollar=(${(f)"$(calisanlar)"})
    yollar=(${yollar:#$program})
    (( $#yollar == 0 )) || dur "Memory başka yerden çalışıyor: $yollar[1]. Önce onu kapatın, sonra yeniden çalıştırın."
}
acildi() {
    open $app || return 1
    repeat 20; do
        if calisiyor; then
            sleep 2
            calisiyor
            return
        fi
        sleep 0.5
    done
    return 1
}
bilgi() {
    /usr/libexec/PlistBuddy -c "Print :$1" $derlenen/Contents/Info.plist 2> /dev/null
}

[[ -d $hedef && -w $hedef ]] || dur "Uygulamalar klasörüne yazılamıyor; kurulum yapılmadı."
[[ -n $deneme ]] || baska_kopya_yok

print "Release derlemesi..."
mkdir -p .build
xcodebuild -project Memory.xcodeproj -scheme Memory -configuration Release \
    -derivedDataPath .build/DerivedData build > .build/kur.log 2>&1 || dur "Derleme başarısız: .build/kur.log"

gecersiz="Derlenen uygulama doğrulanamadı; kurulum yapılmadı."
[[ -x $derlenen/Contents/MacOS/Memory ]] || dur $gecersiz
codesign --verify --strict $derlenen || dur $gecersiz
[[ $(bilgi CFBundleIdentifier) == local.maligunes.Memory ]] || dur $gecersiz
surum=$(bilgi CFBundleShortVersionString) || dur $gecersiz
yapi=$(bilgi CFBundleVersion) || dur $gecersiz

# Aynı birime kopyalanır ki yerine konması tek bir taşıma olsun.
rm -rf -- $yeni
ditto $derlenen $yeni
codesign --verify --strict $yeni || dur $gecersiz

if [[ -z $deneme ]]; then
    baska_kopya_yok
    if calisiyor; then
        print "Çalışan Memory kapatılıyor..."
        # Arka planda: macOS izin sorarsa betik onu beklemez.
        osascript -e 'tell application id "local.maligunes.Memory" to quit' > /dev/null &
        repeat 20; do
            calisiyor || break
            sleep 0.5
        done
        ! calisiyor || dur "Memory kapanmadı. Menü çubuğundan açıp Ayarlar → “Memory’den çık” deyin, sonra yeniden çalıştırın."
    fi
fi

print "Yerine konuyor..."
if [[ -e $app ]]; then
    asama=1
    mv $app $onceki
fi
[[ -n $deneme && ${MEMORY_KUR_DUR:-} == 6 ]] && kill -TERM $$
asama=2
mv $yeni $app

if [[ -n $deneme ]]; then denetim=(${=MEMORY_KUR_DOGRULA:-true}); else denetim=(acildi); fi
if ! $denetim; then
    geri_al
    if [[ -e $app ]]; then
        [[ -n $deneme ]] || open $app || true
        dur "Yeni kopya açılamadı; önceki kopya geri kondu. Bozuk kopya: $bozuk"
    fi
    dur "Yeni kopya açılamadı. Bozuk kopya: $bozuk"
fi
asama=3

# Kalan yedek az önce ayrılandır; ada göre sonuncusu, elle adlandırılmış ya da saati ileri bir kopya olabilir.
yedekler=($hedef/Memory.app.onceki-*(N))
if [[ -e $onceki ]]; then eskiler=(${yedekler:#$onceki}); else eskiler=($yedekler[1,-2]); fi
rm -rf -- $eskiler $hedef/Memory.app.bozuk-*(N) || print "Eski kopyaların bir kısmı silinemedi."
sonuc="Kuruldu: Memory $surum ($yapi)."
[[ -e $onceki ]] && sonuc+=" Önceki kopya: $onceki"
print -r -- $sonuc
