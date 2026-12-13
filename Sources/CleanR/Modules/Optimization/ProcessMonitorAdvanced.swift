import Foundation
import AppKit
import Darwin
import CleanRKit

/// Samples CPU, memory and GPU activity for every process on the machine.
///
/// Previously this walked `NSWorkspace.runningApplications`, which only lists
/// GUI apps. That hid the workloads that actually matter on this kind of Mac:
/// local inference servers, Docker's VM, python and node processes have no
/// `NSRunningApplication` record, so they never appeared in Resource Hogs and
/// could never be stopped from it. The list is now built from `proc_listpids`
/// and enriched with bundle ids where a GUI app does exist.
public actor ProcessStatsCollector {
    public struct ProcessStats: Identifiable, Sendable {
        public let id: Int32 // pid
        public let name: String
        public let cpuPercent: Double
        public let memoryBytes: UInt64
        public let isResponsive: Bool
        public let bundleIdentifier: String?
        public let executablePath: String?
        public let uid: UInt32
        public let agentLabel: String?
        public let isUserAgent: Bool
        public let gpuShare: Double
    }

    private var previousCPUTimes: [Int32: (user: UInt64, system: UInt64, timestamp: Date)] = [:]
    private var gpuWindow = GPUAttributionWindow()
    /// label → plist path, for jobs the user installed themselves.
    private var userAgentPlists: [String: String] = [:]
    /// pid → label for jobs currently loaded in the GUI domain.
    private var jobPIDs: [String: Int32?] = [:]

    public init() {}

    /// Refreshes the launchd snapshot used to label processes.
    ///
    /// `launchctl list` is a subprocess, so it runs on its own cadence rather
    /// than on every CPU sample.
    public func refreshLaunchdSnapshot() {
        jobPIDs = LaunchdControl.jobPIDs()
        userAgentPlists = Self.scanUserAgentPlists()
    }

    /// Label → plist path for everything in `~/Library/LaunchAgents`.
    private static func scanUserAgentPlists() -> [String: String] {
        let dir = MCConstants.userLaunchAgents
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else { return [:] }

        var result: [String: String] = [:]
        for url in contents where url.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let label = plist["Label"] as? String, !label.isEmpty else { continue }
            result[label] = url.path
        }
        return result
    }

    /// Plist path for a user launch agent label, if it is one.
    public func plistPath(forLabel label: String) -> String? {
        userAgentPlists[label]
    }

    public func getProcessStats() -> [ProcessStats] {
        // One GPU read per sample feeds the attribution window, so a single
        // poll of the driver still cannot name a "share".
        gpuWindow.record(GPUReader.sample().lastSubmitterPID)
        let gpuShares = gpuWindow.shares

        // GUI apps still give the friendliest names and the only bundle ids.
        var guiApps: [Int32: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guiApps[app.processIdentifier] = app
        }

        // pid → launchd label, inverted from launchctl's label → pid.
        var pidToLabel: [Int32: String] = [:]
        for (label, pid) in jobPIDs {
            if let pid, pid > 0 { pidToLabel[pid] = label }
        }

        var results: [ProcessStats] = []
        for pid in Self.allPIDs() {
            guard let bsd = Self.bsdInfo(pid) else { continue }
            let path = ProcessControl.executablePath(pid)
            let app = guiApps[pid]

            let label = pidToLabel[pid]
            let isUserAgent = label.map { userAgentPlists[$0] != nil } ?? false

            results.append(ProcessStats(
                id: pid,
                name: Self.displayName(path: path, comm: Self.commName(bsd), app: app),
                cpuPercent: cpuUsage(for: pid),
                memoryBytes: Self.memoryUsage(for: pid),
                isResponsive: app.map { !$0.isTerminated } ?? true,
                bundleIdentifier: app?.bundleIdentifier,
                executablePath: path,
                uid: bsd.pbi_uid,
                agentLabel: label,
                isUserAgent: isUserAgent,
                gpuShare: gpuShares[pid] ?? 0
            ))
        }

        return results.sorted { $0.cpuPercent > $1.cpuPercent }
    }

    public func getHungApps() -> [ProcessStats] {
        getProcessStats().filter { !$0.isResponsive }
    }

    public func getHeavyConsumers(cpuThreshold: Double = 50.0) -> [ProcessStats] {
        getProcessStats().filter { $0.cpuPercent > cpuThreshold }
    }

    /// Whole-GPU utilisation percentage from the last driver read.
    public func gpuDeviceUtilization() -> Double {
        GPUReader.sample().deviceUtilization
    }

    // MARK: - libproc

    private static func allPIDs() -> [Int32] {
        let estimate = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(estimate) / MemoryLayout<Int32>.size)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, estimate)
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<Int32>.size
        return Array(pids.prefix(count)).filter { $0 > 0 }
    }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func commName(_ info: proc_bsdinfo) -> String {
        // Copied to a local first: taking a pointer to a field of `info` while
        // also reading `MemoryLayout.size(ofValue:)` of that same field is an
        // exclusivity violation the compiler rejects.
        let comm = info.pbi_comm
        return withUnsafePointer(to: comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: comm)) {
                String(cString: $0)
            }
        }
    }

    /// Friendly name: the app's own name for GUI apps, the innermost `.app`
    /// bundle for helpers, otherwise the executable's basename.
    private static func displayName(path: String?, comm: String, app: NSRunningApplication?) -> String {
        if let localized = app?.localizedName, !localized.isEmpty { return localized }
        if let path, let range = path.range(of: ".app/", options: .backwards) {
            let bundle = path[path.startIndex..<range.lowerBound]
            if let slash = bundle.lastIndex(of: "/") {
                return String(bundle[bundle.index(after: slash)...])
            }
        }
        if let path, !path.isEmpty {
            return (path as NSString).lastPathComponent
        }
        return comm.isEmpty ? "pid" : comm
    }

    private func cpuUsage(for pid: Int32) -> Double {
        var taskInfo = proc_taskinfo()
        let size = MemoryLayout<proc_taskinfo>.size

        let result = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, Int32(size))
        guard result == size else { return 0 }

        let currentUser = taskInfo.pti_total_user
        let currentSystem = taskInfo.pti_total_system
        let now = Date()

        if let prev = previousCPUTimes[pid] {
            let elapsed = now.timeIntervalSince(prev.timestamp)
            guard elapsed > 0 else { return 0 }

            let userDiff = Double(currentUser - prev.user) / 1_000_000_000 // ns to s
            let sysDiff = Double(currentSystem - prev.system) / 1_000_000_000
            let cpuPercent = ((userDiff + sysDiff) / elapsed) * 100

            previousCPUTimes[pid] = (currentUser, currentSystem, now)
            return min(cpuPercent, 100.0 * Double(ProcessInfo.processInfo.activeProcessorCount))
        }

        previousCPUTimes[pid] = (currentUser, currentSystem, now)
        return 0
    }

    /// `task_for_pid` (the previous implementation here) requires the
    /// `com.apple.security.get-task-allow` entitlement — or root — to
    /// obtain another process's task port. Neither applies to a normal,
    /// hardened-runtime GUI app querying sibling apps, so it failed with
    /// KERN_FAILURE for essentially every process but our own, and every
    /// app in the "heavy consumers" / memory list silently showed 0 bytes.
    /// `proc_pid_rusage` goes through libproc instead (the same family of
    /// call already used for `cpuUsage` above via `proc_pidinfo`), which
    /// only needs to see the target process, not open its task port.
    private nonisolated static func memoryUsage(for pid: Int32) -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rawPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rawPtr)
            }
        }
        guard result == 0 else { return 0 }
        // Physical footprint rather than resident size: it excludes shared
        // clean pages, so a helper mapped into every app is not counted once
        // per process.
        return info.ri_phys_footprint
    }
}
