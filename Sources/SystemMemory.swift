import Darwin
import Foundation
import IOKit

enum Pressure: Int32 {
    case normal = 1, warning = 2, critical = 4

    var title: String {
        switch self {
        case .normal: "Normal"
        case .warning: "Yüksek"
        case .critical: "Kritik"
        }
    }
}

struct SystemMemory {
    let total: UInt64
    let used: UInt64?
    let compressed: UInt64?
    let swap: UInt64?
    let pressure: Pressure?

    var percent: Int? {
        guard let used, total > 0 else { return nil }
        return Int((Double(used) / Double(total) * 100).rounded())
    }

    static func collect(fallbackPressure: Pressure?) -> Self {
        var vm = vm_statistics64_data_t()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride)
        let expectedCount = count
        let result = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(expectedCount)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }

        var used: UInt64?
        var compressed: UInt64?
        let total = ProcessInfo.processInfo.physicalMemory
        if result == KERN_SUCCESS, count == expectedCount,
           host_page_size(host, &pageSize) == KERN_SUCCESS {
            let anonymous = UInt64(vm.internal_page_count)
            let purgeable = UInt64(vm.purgeable_count)
            let appPages = anonymous > purgeable ? anonymous - purgeable : 0
            compressed = UInt64(vm.compressor_page_count) * UInt64(pageSize)
            let inUse = (appPages + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * UInt64(pageSize)
            // Activity Monitor includes RAM reserved outside the VM page pool in Memory Used.
            var usable: UInt64 = 0
            var size = MemoryLayout.size(ofValue: usable)
            if sysctlbyname("hw.memsize_usable", &usable, &size, nil, 0) == 0,
               size == MemoryLayout.size(ofValue: usable), usable > 0, usable <= total, inUse <= usable {
                used = inUse + (total - usable)
            }
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout.size(ofValue: swap)
        let swapOK = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
            && swapSize == MemoryLayout.size(ofValue: swap)

        var level: Int32 = 0
        var levelSize = MemoryLayout.size(ofValue: level)
        let levelOK = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0
            && levelSize == MemoryLayout.size(ofValue: level)

        return Self(total: total, used: used, compressed: compressed, swap: swapOK ? swap.xsu_used : nil,
                    pressure: (levelOK ? Pressure(rawValue: level) : nil) ?? fallbackPressure)
    }
}

/// What the menu bar item says, apart from how it is drawn.
struct MenuStatus: Equatable {
    let percent: Int?
    let pressure: Pressure?

    init(_ memory: SystemMemory?) {
        percent = memory?.percent
        pressure = memory?.pressure
    }

    var label: String { percent.map { "\($0)%" } ?? "—" }

    var symbol: String {
        switch pressure {
        case .normal, nil: "memorychip"
        case .warning: "exclamationmark.triangle"
        case .critical: "exclamationmark.triangle.fill"
        }
    }

    var toolTip: String {
        "Memory · " + (pressure.map { "Bellek baskısı: \($0.title) · " } ?? "") + "Bellek kullanımı \(label)"
    }

    var accessibilityLabel: String {
        let level = switch pressure {
        case .normal: "bellek baskısı normal, "
        case .warning: "bellek baskısı yüksek, "
        case .critical: "bellek baskısı kritik, "
        case nil: ""
        }
        return "Memory, \(level)bellek kullanımı \(label)"
    }
}

/// Decides when the menu bar item is drawn again: when the percentage or the pressure changes.
struct MenuStatusChange {
    private(set) var last: MenuStatus?

    /// The new status, or nil when nothing the item shows has changed.
    mutating func take(_ memory: SystemMemory?) -> MenuStatus? {
        let status = MenuStatus(memory)
        guard status != last else { return nil }
        last = status
        return status
    }
}

/// The mean over the processor and graphics cores at work, in °C, from the system management controller. No root. macOS has
/// no public call for this and the sensors are not documented, so where none answers there is no number.
/// The HID sensors named "PMU tdie" are not used: they stay near 60 °C while the cores pass 100 °C.
final class ChipTemperature: @unchecked Sendable {
    static let shared = ChipTemperature()

    /// The controller's 80-byte request and answer, by the offsets of its fields.
    private struct Message {
        static let size = 80
        var bytes = [UInt8](repeating: 0, count: size)

        subscript(offset: Int) -> UInt32 {
            get { bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) } }
            set { bytes.withUnsafeMutableBytes { $0.storeBytes(of: newValue, toByteOffset: offset, as: UInt32.self) } }
        }
        var key: UInt32 { get { self[0] } set { self[0] = newValue } }
        var valueSize: UInt32 { get { self[28] } set { self[28] = newValue } }
        var valueType: UInt32 { self[32] }
        var result: UInt8 { bytes[40] }
        var command: UInt8 { get { bytes[42] } set { bytes[42] = newValue } }
        var index: UInt32 { get { self[44] } set { self[44] = newValue } }
        /// Numbers of type "flt " are in the machine's byte order, the key count is big-endian.
        var value: UInt32 { self[48] }
    }

    private static let readValue: UInt8 = 5, keyAtIndex: UInt8 = 8, readInfo: UInt8 = 9

    private let lock = NSLock()
    private var prepared = false
    private var connection: io_connect_t = 0
    private var sensors: [UInt32] = []

    func read() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if !prepared {
            prepared = true
            prepare()
        }
        return Self.average(sensors.compactMap { value(of: $0, size: 4) }.map { Double(Float(bitPattern: $0)) })
    }

    /// Not the hottest: one core waking for a moment moves that by 20 °C while the rest of the chip stays put.
    /// A core that is switched off answers with less than 10 and is left out.
    static func average(_ values: [Double]) -> Double? {
        let awake = values.filter { $0 > 15 && $0 < 150 }
        return awake.isEmpty ? nil : awake.reduce(0, +) / Double(awake.count)
    }

    /// Performance cores (Tp), efficiency cores (Te) and graphics (Tg). Not Tf: on an M2 Pro one of those
    /// always answers 109.
    static func isCore(_ key: UInt32) -> Bool {
        ["Tp", "Te", "Tg"].contains { code($0 + "\0\0") >> 16 == key >> 16 }
    }

    static func code(_ name: String) -> UInt32 { name.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func send(_ request: Message) -> Message? {
        var answer = Message()
        var size = Message.size
        let status = IOConnectCallStructMethod(connection, 2, request.bytes, Message.size, &answer.bytes, &size)
        return status == kIOReturnSuccess && answer.result == 0 ? answer : nil
    }

    private func value(of key: UInt32, size: UInt32) -> UInt32? {
        var request = Message()
        request.key = key
        request.valueSize = size
        request.command = Self.readValue
        return send(request)?.value
    }

    /// The names are listed once; after that only the cores are read.
    private func prepare() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess,
              let count = value(of: Self.code("#KEY"), size: 4)?.byteSwapped else { return }
        sensors = (0..<min(count, 10_000)).compactMap { index in
            var request = Message()
            request.command = Self.keyAtIndex
            request.index = index
            guard let key = send(request)?.key, Self.isCore(key) else { return nil }
            request = Message()
            request.command = Self.readInfo
            request.key = key
            guard let info = send(request), info.valueType == Self.code("flt "), info.valueSize == 4 else { return nil }
            return key
        }
    }
}
