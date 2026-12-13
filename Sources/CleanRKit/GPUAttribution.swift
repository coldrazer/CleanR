import Foundation
import IOKit

/// One read of the Apple Silicon GPU driver's submission counters.
public struct GPUSample: Equatable, Sendable {
    /// PID that most recently submitted work to the GPU, or nil when the
    /// driver does not expose one (Intel Macs, or a read that failed).
    public let lastSubmitterPID: Int32?
    /// Whole-GPU device utilisation, 0...100.
    public let deviceUtilization: Double

    public init(lastSubmitterPID: Int32?, deviceUtilization: Double) {
        self.lastSubmitterPID = lastSubmitterPID
        self.deviceUtilization = deviceUtilization
    }

    public static let unavailable = GPUSample(lastSubmitterPID: nil, deviceUtilization: 0)
}

/// Rolling window of GPU submitter observations.
///
/// The driver only names the *most recent* submitter, so a single read says
/// nothing about share — it just says who touched the GPU last. Sampling
/// repeatedly and counting how often each PID holds that slot approximates
/// relative activity. It is a frequency proxy, not GPU time: a process that
/// submits one huge frame reads the same as one that submits many tiny ones.
/// The UI must label it that way.
public struct GPUAttributionWindow: Sendable {
    public let capacity: Int
    private var samples: [Int32?] = []

    public init(capacity: Int = 40) {
        self.capacity = max(1, capacity)
    }

    public mutating func record(_ pid: Int32?) {
        samples.append(pid)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
    }

    /// Fraction of recorded samples in which each PID was the last submitter.
    ///
    /// Samples with no submitter (nil) still count toward the denominator, so
    /// an idle GPU dilutes every share toward zero rather than inflating the
    /// one process that happened to submit last.
    public var shares: [Int32: Double] {
        guard !samples.isEmpty else { return [:] }
        var counts: [Int32: Int] = [:]
        for pid in samples.compactMap({ $0 }) {
            counts[pid, default: 0] += 1
        }
        let total = Double(samples.count)
        return counts.mapValues { Double($0) / total }
    }

    public var isEmpty: Bool { samples.isEmpty }
}

/// Reads the GPU driver's counters straight from the IOKit registry.
///
/// Deliberately sudoless: `powermetrics --show-process-gpu` is the precise
/// per-process GPU-time tool but needs root, and a cleaning utility has no
/// business asking for it on every refresh. The registry node exposes the same
/// counters to any process that can see the device.
public enum GPUReader {
    /// Class name of the accelerator node on Apple Silicon. `IOServiceMatching`
    /// matches subclasses too, so this resolves `AGXAcceleratorG17X` and its
    /// siblings without hard-coding a generation.
    static let acceleratorClass = "AGXAccelerator"

    public static func sample() -> GPUSample {
        guard let matching = IOServiceMatching(acceleratorClass) else { return .unavailable }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return .unavailable }
        defer { IOObjectRelease(service) }

        var raw: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = raw?.takeRetainedValue() as? [String: Any] else {
            return .unavailable
        }

        var submitter: Int32?
        if let agc = properties["AGCInfo"] as? [String: Any],
           let value = agc["fLastSubmissionPID"] as? NSNumber {
            submitter = value.int32Value
        }

        var utilization = 0.0
        if let stats = properties["PerformanceStatistics"] as? [String: Any],
           let value = stats["Device Utilization %"] as? NSNumber {
            utilization = value.doubleValue
        }

        return GPUSample(lastSubmitterPID: submitter, deviceUtilization: utilization)
    }
}
