import Darwin
import Foundation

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

/// The hottest sensor on the chip, in °C. macOS has no public call for this: the HID event functions used
/// here are in IOKit but not in the SDK, so any one of them may be gone in a later release, and then there
/// is simply no number. No root. The sensors are named by the hardware, not documented.
final class ChipTemperature: @unchecked Sendable {
    static let shared = ChipTemperature()

    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias Match = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias Services = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias Property = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias Event = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias Value = @convention(c) (AnyObject, Int32) -> Double

    private static let temperatureEvent: Int64 = 15

    private let lock = NSLock()
    private var prepared = false
    private var client: AnyObject?
    private var sensors: [AnyObject] = []
    private var copyEvent: Event?
    private var floatValue: Value?

    func read() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if !prepared {
            prepared = true
            prepare()
        }
        guard let copyEvent, let floatValue else { return nil }
        return Self.hottest(sensors.compactMap { sensor in
            guard let event = copyEvent(sensor, Self.temperatureEvent, 0, 0)?.takeRetainedValue() else { return nil }
            return floatValue(event, Int32(Self.temperatureEvent << 16))
        })
    }

    /// An absent sensor answers with a large negative number.
    static func hottest(_ values: [Double]) -> Double? {
        values.filter { $0 > 0 && $0 < 150 }.max()
    }

    private func prepare() {
        guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let create = symbol("IOHIDEventSystemClientCreate", as: Create.self),
              let match = symbol("IOHIDEventSystemClientSetMatching", as: Match.self),
              let copyServices = symbol("IOHIDEventSystemClientCopyServices", as: Services.self),
              let copyProperty = symbol("IOHIDServiceClientCopyProperty", as: Property.self),
              let event = symbol("IOHIDServiceClientCopyEvent", as: Event.self),
              let value = symbol("IOHIDEventGetFloatValue", as: Value.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        // Apple's vendor page, temperature sensors.
        _ = match(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let services = copyServices(client)?.takeRetainedValue() as [AnyObject]? ?? []
        sensors = services.filter {
            (copyProperty($0, "Product" as CFString)?.takeRetainedValue() as? String)?.contains("tdie") == true
        }
        self.client = client
        copyEvent = event
        floatValue = value
    }
}
