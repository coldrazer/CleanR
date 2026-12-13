import Foundation
import AppKit
import Darwin

/// A process this app stopped, kept so it can be started again.
///
/// Stopping a process is only half the operation — the user asked to be able
/// to start it again, and a pid on its own cannot do that. This carries the
/// two things that make a restart possible: the `.app` bundle to reopen, or the
/// launchd label to kickstart.
public struct StoppedProcess: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let pid: Int32
    public let name: String
    public let executablePath: String?
    /// Outermost `.app` bundle containing the executable, when there is one.
    public let appBundlePath: String?
    public let agentLabel: String?
    public let agentPlistPath: String?
    public let stoppedAt: Date

    public init(
        id: UUID = UUID(),
        pid: Int32,
        name: String,
        executablePath: String?,
        appBundlePath: String?,
        agentLabel: String?,
        agentPlistPath: String?,
        stoppedAt: Date = Date()
    ) {
        self.id = id
        self.pid = pid
        self.name = name
        self.executablePath = executablePath
        self.appBundlePath = appBundlePath
        self.agentLabel = agentLabel
        self.agentPlistPath = agentPlistPath
        self.stoppedAt = stoppedAt
    }

    /// Whether this record can actually be restarted.
    public var isRestartable: Bool {
        (agentLabel?.isEmpty == false) || (appBundlePath?.isEmpty == false)
    }
}

public enum ProcessControlError: Error, LocalizedError, Equatable {
    case pathChanged
    case signalFailed(Int32)
    case notRestartable(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .pathChanged:
            return L10n.tr(
                "该进程已变化，已取消操作。",
                "That process changed since it was listed, so nothing was stopped.",
                "Процесс изменился с момента показа, ничего не остановлено."
            )
        case .signalFailed(let code):
            return L10n.tr(
                "无法停止该进程（错误 \(code)）。",
                "Could not stop that process (error \(code)).",
                "Не удалось остановить процесс (ошибка \(code))."
            )
        case .notRestartable(let name):
            return L10n.tr(
                "\(name) 无法重新启动：它既不是应用，也不属于启动项。",
                "\(name) cannot be restarted: it is neither an app nor a startup item.",
                "\(name) нельзя перезапустить: это ни приложение, ни объект автозапуска."
            )
        case .launchFailed(let detail):
            return L10n.tr(
                "启动失败：\(detail)",
                "Launch failed: \(detail)",
                "Не удалось запустить: \(detail)"
            )
        }
    }
}

/// Stopping and restarting processes.
public enum ProcessControl {
    // MARK: - Process facts

    public static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(MAXPATHLEN))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    public static func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let parent = Int32(bitPattern: info.pbi_ppid)
        return parent > 0 ? parent : nil
    }

    /// Every pid from `pid` up to launchd.
    ///
    /// Used to keep a bulk stop from taking down the Terminal or shell that
    /// launched CleanR — those are ancestors of this process, not of the rows
    /// being acted on.
    public static func ancestorPIDs(of pid: Int32) -> Set<Int32> {
        var ancestors: Set<Int32> = []
        var current = pid
        // A malformed or recycled chain could loop; 64 hops is far beyond any
        // real process tree depth and bounds the walk.
        for _ in 0..<64 {
            guard current > 1, let parent = parentPID(current), parent != current else { break }
            guard !ancestors.contains(parent) else { break }
            ancestors.insert(parent)
            current = parent
        }
        return ancestors
    }

    /// The outermost `.app` bundle containing `path`, if any.
    ///
    /// Outermost on purpose: a helper like
    /// `Google Chrome.app/Contents/Frameworks/…/Google Chrome Helper.app/…`
    /// must reopen as Chrome, not as the detached helper.
    public static func appBundlePath(fromExecutable path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        let bundle = String(path[path.startIndex..<range.upperBound]).dropLast()
        return bundle.isEmpty ? nil : String(bundle)
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        // EPERM means the process exists but belongs to someone else.
        return errno == EPERM
    }

    // MARK: - Stop

    /// Sends SIGTERM, escalating to SIGKILL if the process ignores it.
    ///
    /// The pid is re-verified against `expectedPath` both before SIGTERM and
    /// before the escalation. Pids are recycled, and without that second check
    /// a process that exits cleanly and has its pid reused within the grace
    /// window would be killed in its place.
    public static func stop(
        pid: Int32,
        expectedPath: String?,
        graceSeconds: Double = 2.0
    ) throws {
        if let expectedPath, !expectedPath.isEmpty {
            guard executablePath(pid) == expectedPath else { throw ProcessControlError.pathChanged }
        }

        guard kill(pid, SIGTERM) == 0 else {
            throw ProcessControlError.signalFailed(errno)
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSeconds) {
            guard isAlive(pid) else { return }
            if let expectedPath, !expectedPath.isEmpty, executablePath(pid) != expectedPath {
                return
            }
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Start

    /// Starts a previously stopped process again.
    ///
    /// A launchd job is restarted through launchctl; anything else is reopened
    /// as its `.app` bundle. A bare executable with neither has no supported
    /// restart path, and saying so is better than guessing a command line.
    public static func start(_ item: StoppedProcess) async throws {
        if let label = item.agentLabel, !label.isEmpty {
            do {
                try LaunchdControl.kickstart(label)
                return
            } catch {
                // A job that was booted out cannot be kickstarted; reload it
                // from its plist first.
                guard let plist = item.agentPlistPath, !plist.isEmpty else {
                    throw ProcessControlError.launchFailed(String(describing: error))
                }
                try LaunchdControl.bootstrap(plistPath: plist)
                try LaunchdControl.kickstart(label)
                return
            }
        }

        guard let bundle = item.appBundlePath, !bundle.isEmpty else {
            throw ProcessControlError.notRestartable(item.name)
        }
        guard FileManager.default.fileExists(atPath: bundle) else {
            throw ProcessControlError.notRestartable(item.name)
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: bundle),
                configuration: configuration
            )
        } catch {
            throw ProcessControlError.launchFailed(error.localizedDescription)
        }
    }
}
