# Memory

Belleğinizi neyin kullandığını açıklayan ve onayınızla kapatmanızı sağlayan hafif bir macOS menü çubuğu uygulaması.

[English](README.md)

> **Beta.** Kişisel kullanım için geliştirildi. Uygulama ve süreç kapatabilir; kendi sorumluluğunuzda kullanın. Arayüz yalnız Türkçedir.

## Ne yapar

- Bellek baskısını, RAM doluluğunu, sıkıştırılmış belleği ve takası gösterir.
- Süreçleri uygulama ve proje olarak gruplar.
- Claude Code Desktop oturumlarını başlık, PID, alt süreçler, bellek ve durum ile listeler.
- Kapatılabilecek adaylar önerir. Hiçbir şeyi kendiliğinden kapatmaz; her kapatma onay ister.
- ChatGPT/Codex zincirini, sistem bileşenlerini ve kendi sürecini korur.

Bilerek kapalı olanlar: Claude uygulamasının tamamını kapatma ve tek bir Claude Desktop oturumunu sonlandırma.

## Gizlilik

- Veri cihaz dışına gönderilmez.
- Komut argümanları, ortam değişkenleri, anahtarlar ve konuşma içerikleri saklanmaz veya gösterilmez.
- Claude oturum kayıtları yalnız okunur, yazılmaz.
- Tercihler `~/Library/Application Support/local.maligunes.Memory/` altında tutulur.
- Tam Disk Erişimi isteğe bağlıdır. Root yetkisi kullanılmaz.

## Gereksinimler

Apple Silicon işlemcili Mac ve macOS 27.

## Kurulum

[Releases](https://github.com/maliguness/memory/releases) sayfasından zip dosyasını indirin, açın ve `Memory.app` dosyasını Uygulamalar klasörüne taşıyın. Uygulama Dock'ta değil menü çubuğunda görünür.

## Kaynaktan derleme

Xcode gerekir.

```bash
xcodebuild -project Memory.xcodeproj -scheme Memory -configuration Release -derivedDataPath .build/DerivedData build
```

Uygulama `.build/DerivedData/Build/Products/Release/Memory.app` konumuna derlenir.

Testler: `zsh Tests/run.sh` (yalnız kendi başlattığı deneme süreçlerini sonlandırır) ve `zsh Tests/panel.sh`.

## Bilinen sınırlar

- Çip sıcaklığı SDK'da belgelenmemiş IOKit HID işlevleriyle okunur; bulunamazsa yalnız ısıl durum gösterilir.
- Süreç sonlandırmada SDK'da belgelenmemiş `proc_signal_with_audittoken` işlevi kullanılır; bulunamazsa kapatma reddedilir. Bu yüzden App Store'a uygun değildir.
- Bildirimi kaçan ve iki örnekleme arasında açılıp bırakılan bir uygulama "kullanılmadı" sayılabilir.

## Lisans

[MIT](LICENSE)
