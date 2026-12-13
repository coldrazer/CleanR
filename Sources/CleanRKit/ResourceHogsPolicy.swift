import Foundation

/// Snapshot of a running process for the Optimization → Resource Hogs list.
/// Pure data — collected by `ProcessStatsCollector`, ranked here.
public struct ResourceHogSnapshot: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let cpuPercent: Double
    public let memoryBytes: UInt64
    public let bundleIdentifier: String?
    /// Path of the running executable, from `proc_pidpath`. nil when the kernel
    /// refuses it (another user's process, or one that has already exited).
    public let executablePath: String?
    /// Owning user id. Root-owned processes are never stoppable from here.
    public let uid: UInt32
    /// launchd job label when this pid is a job's main process.
    public let agentLabel: String?
    /// True when `agentLabel` came from the user's own `~/Library/LaunchAgents`
    /// rather than a system or third-party job.
    public let isUserAgent: Bool
    /// Share of recent GPU-submission polls this process held (0...1).
    /// A frequency proxy, not GPU time — see `GPUAttributionWindow`.
    public let gpuShare: Double

    public init(
        pid: Int32,
        name: String,
        cpuPercent: Double,
        memoryBytes: UInt64,
        bundleIdentifier: String?,
        executablePath: String? = nil,
        uid: UInt32 = 501,
        agentLabel: String? = nil,
        isUserAgent: Bool = false,
        gpuShare: Double = 0
    ) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.bundleIdentifier = bundleIdentifier
        self.executablePath = executablePath
        self.uid = uid
        self.agentLabel = agentLabel
        self.isUserAgent = isUserAgent
        self.gpuShare = gpuShare
    }
}

/// Why a process may not be stopped.
public enum StopDecision: Equatable, Sendable {
    case allowed
    case blocked(BlockReason)

    public enum BlockReason: String, Sendable, Equatable {
        /// kernel_task, launchd, or any pid the kernel reserved.
        case criticalProcess
        /// CleanR itself — stopping it mid-clean is nonsense.
        case selfProcess
        /// A parent of CleanR (Terminal, the shell that launched it).
        case ancestorProcess
        /// Finder, Dock, WindowServer, loginwindow and friends.
        case protectedBundleID
        /// Executable lives under /System, /usr/libexec, /usr/sbin or /sbin.
        case systemPath
        /// Executable is not under any location this app is willing to touch.
        case notOnAllowlist
        /// Owned by root.
        case rootOwned
    }

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    public var reason: BlockReason? {
        if case .blocked(let reason) = self { return reason }
        return nil
    }
}

/// A ranked row ready for the Resource Hogs UI, including whether Stop is
/// allowed and why not when it isn't.
public struct ResourceHogRow: Equatable, Sendable, Identifiable {
    public var id: Int32 { snapshot.pid }
    public let snapshot: ResourceHogSnapshot
    public let decision: StopDecision

    public init(snapshot: ResourceHogSnapshot, decision: StopDecision) {
        self.snapshot = snapshot
        self.decision = decision
    }

    public var canQuit: Bool { decision.isAllowed }
}

/// Pure ranking and stop-safety for Resource Hogs (issue #51).
public enum ResourceHogsPolicy {
    public enum SortKey: String, Sendable, CaseIterable {
        case cpu
        case memory
        case gpu
    }

    /// Bundle IDs we never offer a Stop button for. Quitting Finder/Dock
    /// bricks the desktop session; quitting ourselves mid-clean is nonsense.
    public static let neverQuitBundleIDs: Set<String> = [
        MCConstants.bundleIdentifier,
        MCConstants.menuBundleIdentifier,
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.WindowServer",
        "com.apple.systemuiserver",
    ]

    /// Executable prefixes that are always off-limits.
    public static let protectedPathPrefixes: [String] = [
        "/System/",
        "/usr/libexec/",
        "/usr/sbin/",
        "/sbin/",
        "/Library/Apple/",
        "/private/var/db/",
    ]

    /// The only locations this app will stop a process from.
    ///
    /// An allowlist rather than a denylist: a denylist of "bad" system
    /// processes is impossible to keep complete, and the original rule
    /// (`canQuit` returned true for a nil bundle id) made every background
    /// process stoppable — including `kernel_task` — the moment non-GUI
    /// processes were added to the list. Anything not under one of these
    /// prefixes must be explicitly vouched for as a user launch agent.
    public static let stoppablePathPrefixes: [String] = [
        "/Applications/",
        "/opt/homebrew/",
        "/usr/local/",
        "/Users/",
        "/Volumes/",
    ]

    /// Legacy bundle-id-only check.
    ///
    /// Now fails closed: an unknown bundle id means "we cannot prove this is
    /// safe", which is the opposite of the original behaviour. Callers that
    /// have a path should use `stopDecision(_:selfPID:ancestors:)` instead —
    /// this cannot tell a background helper from a system daemon.
    public static func canQuit(bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier, !id.isEmpty else { return false }
        return !neverQuitBundleIDs.contains(id)
    }

    /// Full stop-safety decision for one process.
    ///
    /// - Parameters:
    ///   - selfPID: CleanR's own pid.
    ///   - ancestors: every pid on the chain from CleanR up to launchd.
    public static func stopDecision(
        _ snapshot: ResourceHogSnapshot,
        selfPID: Int32,
        ancestors: Set<Int32> = []
    ) -> StopDecision {
        if snapshot.pid <= 1 { return .blocked(.criticalProcess) }
        if snapshot.pid == selfPID { return .blocked(.selfProcess) }
        if ancestors.contains(snapshot.pid) { return .blocked(.ancestorProcess) }

        if let id = snapshot.bundleIdentifier, neverQuitBundleIDs.contains(id) {
            return .blocked(.protectedBundleID)
        }

        if snapshot.uid == 0 { return .blocked(.rootOwned) }

        // A job the user installed themselves is stoppable regardless of what
        // it execs: their llama-server agents run through `/bin/bash`, which
        // would otherwise fail the path allowlist and leave them unable to
        // stop the very processes they asked about.
        if snapshot.isUserAgent, let label = snapshot.agentLabel, !label.isEmpty {
            return .allowed
        }

        guard let path = snapshot.executablePath, !path.isEmpty else {
            return .blocked(.notOnAllowlist)
        }

        if protectedPathPrefixes.contains(where: { path.hasPrefix($0) }) {
            return .blocked(.systemPath)
        }

        guard stoppablePathPrefixes.contains(where: { path.hasPrefix($0) }) else {
            return .blocked(.notOnAllowlist)
        }

        return .allowed
    }

    public static func ranked(
        _ snapshots: [ResourceHogSnapshot],
        sortBy: SortKey,
        limit: Int
    ) -> [ResourceHogSnapshot] {
        let sorted: [ResourceHogSnapshot]
        switch sortBy {
        case .cpu:
            sorted = snapshots.sorted { $0.cpuPercent > $1.cpuPercent }
        case .memory:
            sorted = snapshots.sorted { $0.memoryBytes > $1.memoryBytes }
        case .gpu:
            sorted = snapshots.sorted { $0.gpuShare > $1.gpuShare }
        }
        guard limit >= 0 else { return sorted }
        return Array(sorted.prefix(limit))
    }

    public static func rows(
        from snapshots: [ResourceHogSnapshot],
        sortBy: SortKey,
        limit: Int,
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        ancestors: Set<Int32> = []
    ) -> [ResourceHogRow] {
        ranked(snapshots, sortBy: sortBy, limit: limit).map { snapshot in
            ResourceHogRow(
                snapshot: snapshot,
                decision: stopDecision(snapshot, selfPID: selfPID, ancestors: ancestors)
            )
        }
    }

    /// Rows a bulk "Stop All Hogs" would actually act on.
    ///
    /// Filters on CPU *or* GPU, then keeps only the stoppable ones, so the
    /// confirmation dialog can show the user exactly what is about to happen.
    public static func bulkStopTargets(
        _ rows: [ResourceHogRow],
        cpuThreshold: Double
    ) -> [ResourceHogRow] {
        rows.filter { row in
            guard row.canQuit else { return false }
            return row.snapshot.cpuPercent >= cpuThreshold || row.snapshot.gpuShare > 0
        }
    }
}
