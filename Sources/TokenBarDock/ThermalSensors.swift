import CoreFoundation
import Darwin
import Foundation
import IOKit.hidsystem

/// Reads die and battery temperatures from the HID thermal sensors.
///
/// Apple silicon has no public temperature API. Listing the sensors uses public IOKit; reading them
/// needs three private IOKit functions, which only `PrivateHIDEvents` touches. When any of those is
/// missing or returns something unexpected, the reading is lost and nothing else.
final class ThermalSensors {
    struct Reading: Equatable {
        var hottestDie: Double?
        var averageDie: Double?
        var battery: Double?
    }

    /// Vendor-defined usage page and usage that identify temperature sensors.
    private static let sensorUsagePage: UInt32 = 0xFF00
    private static let sensorUsage: UInt32 = 5

    private let events: PrivateHIDEvents?
    private var dieSensors: [IOHIDServiceClient] = []
    private var batterySensors: [IOHIDServiceClient] = []
    // Keeps the sensor services alive.
    private var client: IOHIDEventSystemClient?

    init() {
        guard let events = PrivateHIDEvents.load(), let client = events.makeClient(),
              let services = IOHIDEventSystemClientCopyServices(client) as? [AnyObject]
        else {
            self.events = nil
            return
        }
        self.events = events
        self.client = client

        for item in services {
            guard CFGetTypeID(item) == IOHIDServiceClientGetTypeID() else { continue }
            let service = unsafeDowncast(item, to: IOHIDServiceClient.self)
            guard IOHIDServiceClientConformsTo(service, Self.sensorUsagePage, Self.sensorUsage) != 0,
                  let name = IOHIDServiceClientCopyProperty(service, "Product" as CFString) as? String
            else { continue }
            let lowered = name.lowercased()
            if lowered.contains("tdie") {
                self.dieSensors.append(service)
            } else if lowered.contains("battery") {
                self.batterySensors.append(service)
            }
        }
    }

    func read() -> Reading {
        let dies = self.dieSensors.compactMap(self.temperature(of:))
        let batteries = self.batterySensors.compactMap(self.temperature(of:))
        return Reading(
            hottestDie: dies.max(),
            averageDie: dies.isEmpty ? nil : dies.reduce(0, +) / Double(dies.count),
            battery: batteries.max())
    }

    private func temperature(of service: IOHIDServiceClient) -> Double? {
        guard let value = self.events?.temperature(of: service) else { return nil }
        return Self.isPlausible(value) ? value : nil
    }

    /// Unpopulated sensors report junk such as -21°C; only believable readings count.
    static func isPlausible(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius > 0 && celsius < 130
    }
}

/// Looks up functions in the system IOKit image only.
enum IOKitSymbols {
    private static let imagePaths: Set<String> = [
        "/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit",
        "/System/Library/Frameworks/IOKit.framework/IOKit",
    ]

    /// The address of `name` when IOKit itself defines it; nil when IOKit is unavailable, the name is
    /// missing, or the name resolves to some other image.
    ///
    /// A handle-scoped `dlsym` also searches the images IOKit depends on, so the defining image is
    /// checked as well: a same-named symbol elsewhere is never used.
    static func resolve(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL),
              let address = dlsym(handle, name)
        else { return nil }
        var info = Dl_info()
        guard dladdr(address, &info) != 0, let file = info.dli_fname,
              self.imagePaths.contains(String(cString: file))
        else { return nil }
        return address
    }
}

/// The private IOKit HID event functions, and every cast to them.
///
/// Each type below is written against the function's C declaration in Apple's IOKitUser sources.
/// IOHIDEventSystemClientRef, IOHIDServiceClientRef and IOHIDEventRef are CF types; the first two
/// have public Swift types, and events are kept as `CFTypeRef` and checked against IOHIDEvent's type
/// ID before use. Create and Copy functions return a +1 reference, taken with `takeRetainedValue()`.
private struct PrivateHIDEvents {
    /// `IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator)`. Create rule.
    private typealias CreateClient = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    /// `IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type,
    /// int32_t options, int64_t timestamp)`. Copy rule.
    private typealias CopyEvent = @convention(c) (IOHIDServiceClient, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    /// `IOHIDFloat IOHIDEventGetFloatValue(IOHIDEventRef event, IOHIDEventField field)`. IOHIDFloat is
    /// `double` on 64-bit and IOHIDEventField is `uint32_t`. Get rule: nothing to release.
    private typealias GetFloatValue = @convention(c) (CFTypeRef, UInt32) -> Double
    /// `CFTypeID IOHIDEventGetTypeID(void)`.
    private typealias GetTypeID = @convention(c) () -> CFTypeID

    /// kIOHIDEventTypeTemperature, and its level field (event type << 16).
    private static let temperatureEventType: Int64 = 15
    private static let temperatureField = UInt32(15 << 16)

    private let createClient: CreateClient
    private let copyEvent: CopyEvent
    private let getFloatValue: GetFloatValue
    private let eventTypeID: CFTypeID

    static func load() -> PrivateHIDEvents? {
        guard let create = IOKitSymbols.resolve("IOHIDEventSystemClientCreate"),
              let copy = IOKitSymbols.resolve("IOHIDServiceClientCopyEvent"),
              let getFloat = IOKitSymbols.resolve("IOHIDEventGetFloatValue"),
              let getTypeID = IOKitSymbols.resolve("IOHIDEventGetTypeID")
        else { return nil }
        let eventTypeID = unsafeBitCast(getTypeID, to: GetTypeID.self)()
        // A type ID that is not a registered CF type means the function is not what it used to be.
        guard eventTypeID != 0, CFCopyTypeIDDescription(eventTypeID) != nil else { return nil }
        return PrivateHIDEvents(
            createClient: unsafeBitCast(create, to: CreateClient.self),
            copyEvent: unsafeBitCast(copy, to: CopyEvent.self),
            getFloatValue: unsafeBitCast(getFloat, to: GetFloatValue.self),
            eventTypeID: eventTypeID)
    }

    func makeClient() -> IOHIDEventSystemClient? {
        guard let client = self.createClient(kCFAllocatorDefault)?.takeRetainedValue(),
              CFGetTypeID(client) == IOHIDEventSystemClientGetTypeID()
        else { return nil }
        return unsafeDowncast(client, to: IOHIDEventSystemClient.self)
    }

    /// The sensor's current reading in degrees Celsius, or nil when it has no event to give.
    func temperature(of service: IOHIDServiceClient) -> Double? {
        guard let event = self.copyEvent(service, Self.temperatureEventType, 0, 0)?.takeRetainedValue(),
              CFGetTypeID(event) == self.eventTypeID
        else { return nil }
        return self.getFloatValue(event, Self.temperatureField)
    }
}
