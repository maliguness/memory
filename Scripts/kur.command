#!/bin/zsh
# Bu Mac'e kurar: Release derlemesi, doğrulama, Applications klasöründeki Memory.app ile değiştirme.
# Önceki kopya, yenisinin açıldığı görülmeden silinmez; bir adım başarısız olursa geri konur.
# Yalnız kendi oluşturduğu yedekleri siler (.build/kur-yedekler). Çalışan Memory'yi sormadan kapatmaz.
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

# Saniyeye süreç numarası eklenir: art arda iki çalıştırma aynı adı üretmez.
tarih=$(date +%Y%m%d-%H%M%S)-$$
app=$hedef/Memory.app
yeni=$app.yeni-$tarih
onceki=$app.onceki-$tarih
bozuk=$app.bozuk-$tarih
program=$app/Contents/MacOS/Memory
derlenen=.build/DerivedData/Build/Products/Release/Memory.app
# Bu betiğin oluşturduğu yedeklerin listesi; listede olmayan hiçbir kopya silinmez.
liste=.build/kur-yedekler

# 0: kurulu kopyaya dokunulmadı, 1: eskisi ayrılıyor, 2: yenisi yerine konuyor, 3: bitti.
# Her değer, anlattığı taşımadan önce yazılır; geri_al hangisinin yapıldığını dosyalara bakarak anlar.
# Aynı klasöre aynı anda yalnız bir kurulum dokunur.
kilit=$hedef/.Memory-kur.kilit
kilitli=0
asama=0
geri_al() {
    setopt localoptions noerrexit
    # Geri alma yarıda kesilmez.
    trap '' INT TERM HUP
    if (( asama == 2 )) && [[ -e $app ]]; then
        if mv $app $bozuk; then
            print -r -- $bozuk >> $liste
        else
            print -r -- "Yeni kopya kenara alınamadı: $app. Önceki kopya duruyor: $onceki"
        fi
    fi
    if (( asama == 1 || asama == 2 )) && [[ -e $onceki || -L $onceki ]]; then
        if [[ -e $app || -L $app ]] || ! mv $onceki $app; then
            print -r -- "Önceki kopya geri konamadı: $onceki"
        elif ! codesign --verify --strict $app; then
            print -r -- "Önceki kopya geri kondu ama doğrulanamadı: $app"
        fi
    fi
    rm -rf -- $yeni
    asama=0
    if (( kilitli )); then rmdir $kilit; kilitli=0; fi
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
mkdir $kilit 2> /dev/null || dur "Başka bir kurulum sürüyor. Sürmüyorsa bu klasörü silin: $kilit"
kilitli=1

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

# Var olan bir klasörün içine taşınmasın diye adların boş olduğu baştan görülür.
for yol in $yeni $onceki $bozuk; do
    [[ ! -e $yol && ! -L $yol ]] || { yeni=; dur "Geçici ad dolu: $yol. Yeniden çalıştırın."; }
done

# Aynı birime kopyalanır ki yerine konması tek bir taşıma olsun.
ditto $derlenen $yeni
codesign --verify --strict $yeni || dur $gecersiz

if [[ -z $deneme ]]; then
    baska_kopya_yok
    if calisiyor; then
        yanit=
        read "yanit?Çalışan Memory kapatılsın mı? (evet yazın): " || true
        [[ $yanit == evet ]] || dur "Onay verilmedi; kurulum yapılmadı."
        baska_kopya_yok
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
if [[ -e $app || -L $app ]]; then
    asama=1
    mv $app $onceki
fi
[[ -n $deneme && ${MEMORY_KUR_DUR:-} == 6 ]] && kill -TERM $$
asama=2
mv $yeni $app

if [[ -n $deneme ]]; then denetim=(${=MEMORY_KUR_DOGRULA:-true}); else denetim=(acildi); fi
if ! $denetim; then
    geri_al
    if [[ -e $app && ! -e $onceki && ! -L $onceki ]] && codesign --verify --strict $app; then
        [[ -n $deneme ]] || open $app || true
        dur "Yeni kopya açılamadı; önceki kopya geri kondu. Bozuk kopya: $bozuk"
    fi
    dur "Yeni kopya açılamadı. Bozuk kopya: $bozuk"
fi
asama=3

# Bu betiğin daha önce ayırdığı kopyalar silinir; az önce ayrılan yedek ve listede olmayanlar kalır.
kalan=()
if [[ -f $liste ]]; then
    for yol in ${(f)"$(<$liste)"}; do
        [[ -e $yol ]] || continue
        if [[ $yol == $app.(onceki|bozuk)-* && $yol != $onceki ]] && rm -rf -- $yol; then continue; fi
        kalan+=($yol)
    done
fi
[[ -e $onceki ]] && kalan+=($onceki)
print -rl -- $kalan > $liste
sonuc="Kuruldu: Memory $surum ($yapi)."
[[ -e $onceki ]] && sonuc+=" Önceki kopya: $onceki"
print -r -- $sonuc
