import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import IOKit
import IOKit.ps

/// GPU utilisation from the graphics accelerator's published performance statistics.
enum GPUUsageSource {
    static func read() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator)
            == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }

        var busiest: Double?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dictionary = properties?.takeRetainedValue() as? [String: Any],
                  let statistics = dictionary["PerformanceStatistics"] as? [String: Any],
                  let utilization = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue
            else { continue }
            // Macs with two GPUs report each; the busier one is the number that matters.
            busiest = max(busiest ?? 0, min(100, max(0, utilization)))
        }
        return busiest
    }
}

/// Cumulative network byte counters, from the same routing-table query `netstat -ib` uses.
enum NetworkCounterSource {
    struct Counters: Equatable {
        var received: UInt64
        var sent: UInt64
    }

    struct InterfaceCounters: Equatable {
        var name: String
        var received: UInt64
        var sent: UInt64
        /// The kernel's interface index. An interface destroyed and recreated under the same name can come back
        /// with another index; its counters then start over and are not compared with the old ones.
        var index: UInt16 = 0

        fileprivate var identity: String {
            "\(self.name)#\(self.index)"
        }
    }

    static func read() -> [InterfaceCounters]? {
        self.interfaces()
    }

    /// Bytes moved between two readings, per direction.
    ///
    /// Traffic through a VPN shows up twice: once on the tunnel (`utun*`) and once, encrypted, on the
    /// physical interface (`en*`). Each group's traffic in the interval is worked out first, then the
    /// larger group wins per direction. That avoids double counting, still gives a figure on systems
    /// whose Wi-Fi driver reports no received bytes, and never compares one group's lifetime total
    /// with another's. An interface that is new since the previous reading has no baseline and counts
    /// as zero; a counter that went backwards (interface reset) counts as zero.
    ///
    /// The larger group is a lower bound when some traffic is counted only by the physical interface and some
    /// only by a tunnel, and stacked tunnels can count the same bytes twice. A driver that counts nothing in one
    /// direction is caught by the reader's stall check and reported as unavailable rather than as zero.
    static func transferred(from previous: [InterfaceCounters], to current: [InterfaceCounters]) -> Counters {
        let before = Dictionary(previous.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        func delta(prefix: String) -> Counters {
            current.filter { $0.name.hasPrefix(prefix) }.reduce(Counters(received: 0, sent: 0)) { total, item in
                guard let old = before[item.identity] else { return total }
                return Counters(
                    received: total.received &+ Self.increase(from: old.received, to: item.received),
                    sent: total.sent &+ Self.increase(from: old.sent, to: item.sent))
            }
        }
        let physical = delta(prefix: "en")
        let tunnels = delta(prefix: "utun")
        return Counters(
            received: max(physical.received, tunnels.received),
            sent: max(physical.sent, tunnels.sent))
    }

    private static func increase(from previous: UInt64, to current: UInt64) -> UInt64 {
        current >= previous ? current - previous : 0
    }

    static func interfaces() -> [InterfaceCounters]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return nil }

        var result: [InterfaceCounters] = []
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let messageLength = Int(header.ifm_msglen)
                guard messageLength > 0 else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var nameBuffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(info.ifm_index), &nameBuffer) != nil {
                        let nameBytes = nameBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                        result.append(InterfaceCounters(
                            name: String(decoding: nameBytes, as: UTF8.self),
                            received: info.ifm_data.ifi_ibytes,
                            sent: info.ifm_data.ifi_obytes,
                            index: info.ifm_index))
                    }
                }
                offset += messageLength
            }
        }
        return result
    }

    /// Bytes per second for `bytes` moved over `interval` seconds.
    static func rate(bytes: UInt64, interval: TimeInterval) -> Double? {
        guard interval > 0, interval.isFinite else { return nil }
        return Double(bytes) / interval
    }
}

enum BatterySource {
    static func read() -> SystemBatteryStatus? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                as? [String: Any],
                (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue,
                maximum > 0
            else { continue }
            let isCharging = (description[kIOPSIsChargingKey] as? Bool) ?? false
            let isPluggedIn = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let minutesKey = isCharging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            // The system reports -1 while it is still working out an estimate.
            let minutes = (description[minutesKey] as? NSNumber)?.intValue
            return SystemBatteryStatus(
                percent: current / maximum * 100,
                isCharging: isCharging,
                isPluggedIn: isPluggedIn,
                minutesRemaining: minutes.flatMap { $0 > 0 && (isCharging || !isPluggedIn) ? $0 : nil })
        }
        return nil
    }
}

enum DiskSource {
    static func read() -> (total: UInt64, available: UInt64)? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0,
              let available = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return (UInt64(total), UInt64(max(0, available)))
    }
}

enum OutputVolumeSource {
    static func read() -> (volume: Double, isMuted: Bool)? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var deviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &deviceAddress, 0, nil, &size, &device) == noErr,
            device != kAudioObjectUnknown
        else { return nil }

        var volume = Float32(0)
        size = UInt32(MemoryLayout<Float32>.size)
        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        // Some outputs (HDMI displays, some DACs) have no software volume.
        guard AudioObjectGetPropertyData(device, &volumeAddress, 0, nil, &size, &volume) == noErr else { return nil }

        var muted = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let hasMute = AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &muted) == noErr
        return (Double(min(1, max(0, volume))), hasMute && muted != 0)
    }
}

/// Recent readings for the widgets that draw a trend.
public struct SystemStatsHistory: Equatable, Sendable {
    public static let capacity = 40

    public private(set) var cpu: [Double] = []
    public private(set) var networkDown: [Double] = []
    public private(set) var networkUp: [Double] = []

    public init() {}

    public mutating func append(_ snapshot: SystemStatsSnapshot) {
        Self.push(snapshot.cpuUsage, onto: &self.cpu)
        Self.push(snapshot.networkDownRate, onto: &self.networkDown)
        Self.push(snapshot.networkUpRate, onto: &self.networkUp)
    }

    private static func push(_ value: Double?, onto series: inout [Double]) {
        guard let value else { return }
        series.append(value)
        if series.count > Self.capacity {
            series.removeFirst(series.count - Self.capacity)
        }
    }
}
