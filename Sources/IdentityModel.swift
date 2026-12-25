import Foundation

// What is said about a process. How sure Memory is about an identification is not a statement about
// whether closing it is safe: nothing here feeds recommendations, protection or termination.

enum Confidence: Int, Comparable {
    case unknown, likely, verified

    var label: String {
        switch self {
        case .unknown: "Belirlenemedi"
        case .likely: "Muhtemel"
        case .verified: "Doğrulandı"
        }
    }

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

struct Claim<Value> {
    let value: Value
    let confidence: Confidence

    init(_ value: Value, _ confidence: Confidence) {
        self.value = value
        self.confidence = confidence
    }
}

enum ProcessFamily: String, CaseIterable {
    case app, appHelper, systemService, claudeCode, codex, mcpServer, node, python, java, matlab
    case buildTool, virtualMachine, container, shell, other
}

/// What the process is for, and what ending it may do.
enum TaskKind: CaseIterable {
    case application, windowDrawing, graphics, network, audio, appHelper, crashReporter, appTool, service, system
    case claudeSession, codex, mcpServer, notebook, devServer, webServer, build, test, check, projectCommand
    case packageInstall, script, matlab, matlabEngine, matlabBatch, matlabWorker, debugger, virtualMachine
    case container, shell, unknown

    var purpose: String {
        switch self {
        case .application: "Kullandığın uygulamanın kendisi."
        case .windowDrawing: "Uygulamanın pencere içeriğini çizer."
        case .graphics: "Uygulamanın görüntüsünü ekrana hazırlar."
        case .network: "Uygulamanın internet bağlantılarını yürütür."
        case .audio: "Uygulamanın sesini işler."
        case .appHelper: "Bir uygulamanın arka plandaki yardımcısı."
        case .crashReporter: "Uygulama çökerse rapor hazırlar."
        case .appTool: "Bir uygulamayla birlikte gelen araç."
        case .service: "Uygulamalara arka planda hizmet verir."
        case .system: "macOS’un arka plan işi."
        case .claudeSession: "Claude Code’un bir görev yürüten oturumu."
        case .codex: "Codex’in çalışan parçası."
        case .mcpServer: "Yapay zekâ araçlarına ek yetenek sağlayan yardımcı program."
        case .notebook: "Not defterindeki kodu çalıştırır."
        case .devServer: "Geliştirilen siteyi veya uygulamayı bilgisayarında yayınlar."
        case .webServer: "Bilgisayarında bağlantı bekleyen bir sunucu."
        case .build: "Kaynak koddan program üretir."
        case .test: "Kodun doğru çalıştığını sınar."
        case .check: "Kodu hata ve biçim açısından denetler."
        case .projectCommand: "Projede tanımlı bir komutu çalıştırır."
        case .packageInstall: "Yazılım paketi kurar veya günceller."
        case .script: "Bir program dosyasını çalıştırır."
        case .matlab: "MATLAB hesaplama ortamı."
        case .matlabEngine: "Başka bir programın kullandığı MATLAB."
        case .matlabBatch: "Kendi başına ilerleyen bir MATLAB işi."
        case .matlabWorker: "MATLAB’ın paralel hesap yardımcısı."
        case .debugger: "Çalışan bir programı hata ayıklamak için inceler."
        case .virtualMachine: "Bilgisayarın içinde ayrı bir bilgisayar çalıştırır."
        case .container: "Konteyner altyapısını çalıştırır."
        case .shell: "Komut yazılan terminal oturumu."
        case .unknown: "Amacı belirlenemedi."
        }
    }

    var impact: String {
        switch self {
        case .application: "Uygulama kapanır; kaydedilmemiş işler kaybolabilir."
        case .windowDrawing: "Uygulamanın bir penceresi boşalabilir veya yeniden yüklenebilir."
        case .graphics: "Uygulamanın görüntüsü bozulabilir veya uygulama kapanabilir."
        case .network: "Uygulamanın internet bağlantısı kesilebilir."
        case .audio: "Uygulamanın sesi kesilebilir."
        case .appHelper, .appTool, .service: "Bağlı uygulama bu işlevi kaybedebilir veya hata verebilir."
        case .crashReporter: "Uygulamanın çökme raporları hazırlanamayabilir."
        case .system: "macOS’un bir parçası; sistem işlevleri aksayabilir."
        case .claudeSession: "Bu Claude Code oturumu durur; süren görev yarıda kalır."
        case .codex: "Codex’in süren görevi yarıda kalabilir."
        case .mcpServer: "Bağlı yapay zekâ aracı bu yardımcının yeteneklerine erişemez."
        case .notebook: "Not defterindeki değişkenler kaybolur."
        case .devServer: "Bilgisayarında açtığın geliştirme sayfası çalışmaz olur."
        case .webServer: "Bu sunucuya bağlanan sayfalar veya programlar yanıt alamaz."
        case .build: "Süren derleme yarıda kalır."
        case .test: "Süren testler yarıda kalır."
        case .check: "Süren denetim yarıda kalır."
        case .projectCommand, .script: "Yaptığı iş yarıda kalabilir."
        case .packageInstall: "Kurulum yarım kalabilir ve paketler bozulabilir."
        case .matlab: "Kaydedilmemiş değişkenler ve süren hesaplar kaybolur."
        case .matlabEngine: "Bağlı program MATLAB bağlantısını kaybeder."
        case .matlabBatch, .matlabWorker: "Süren hesap yarıda kalır."
        case .debugger: "Hata ayıklama oturumu ve incelenen program durabilir."
        case .virtualMachine: "Sanal bilgisayar aniden kapanır; içindeki kaydedilmemiş veriler kaybolabilir."
        case .container: "Çalışan konteynerler durabilir."
        case .shell: "Bu terminalde çalışan komutlar durabilir."
        case .unknown: "Etkisi bilinmiyor, bağlı oturum etkilenebilir."
        }
    }
}

/// Which kinds of source an answer came from. Codes only: no values.
struct EvidenceKind: OptionSet {
    let rawValue: UInt16

    static let executablePath = Self(rawValue: 1 << 0)
    static let commandLine = Self(rawValue: 1 << 1)
    static let configuredServer = Self(rawValue: 1 << 2)
    static let extensionFolder = Self(rawValue: 1 << 3)
    static let sessionFile = Self(rawValue: 1 << 4)
    static let projectFile = Self(rawValue: 1 << 5)
    static let workingDirectory = Self(rawValue: 1 << 6)
    static let processTree = Self(rawValue: 1 << 7)
    static let responsibleProcess = Self(rawValue: 1 << 8)
    static let port = Self(rawValue: 1 << 9)
    static let namePattern = Self(rawValue: 1 << 10)
}

struct Launcher: Equatable {
    let name: String
    /// nil for the macOS service manager.
    let pid: pid_t?
}

struct ProcessIdentityInfo {
    var family: ProcessFamily
    var kind: TaskKind
    var taskName: Claim<String>
    var app: Claim<String>? = nil
    var bundleID: String? = nil
    var project: Claim<String>? = nil
    var launcher: Claim<Launcher>? = nil
    var ports: [UInt16] = []
    var evidence: EvidenceKind = []

    var purpose: Claim<String> { Claim(kind.purpose, kind == .unknown ? .unknown : taskName.confidence) }
    var impact: Claim<String> { Claim(kind.impact, kind == .unknown ? .unknown : taskName.confidence) }

    var title: String { project.map { taskName.value + " · " + $0.value } ?? taskName.value }

    static func unidentified(_ family: ProcessFamily = .other, name: String = "Belirlenemeyen görev") -> Self {
        Self(family: family, kind: .unknown, taskName: Claim(name, .unknown))
    }
}

/// Open descriptors of one process by type. Counts only: no paths or addresses.
struct OpenFiles: Equatable {
    var files = 0
    var connections = 0
    var channels = 0
    var other = 0

    var summary: String {
        "\(files) dosya, \(connections) bağlantı, \(channels) iletişim kanalı, \(other) diğer"
    }
}
