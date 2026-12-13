import Foundation
import AppKit
import CleanRKit

public struct OptimizationModule: ScanModule {
    public let id = "optimization"
    public var name: String { L10n.tr("优化", "Optimization", "Оптимизация") }
    public let category = ModuleCategory.performance

    public init() {}

    public func scan() async -> [ScanResult] {
        []
    }
}

// MARK: - Unified Auto-Start Model

public struct AutoStartItem: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public let bundleIdentifier: String?
    public let programPath: String?
    public let configFilePath: String?
    public let sourceType: SourceType
    public let isSystem: Bool
    public var isEnabled: Bool
    /// Whether launchd will start this job on its own at login.
    ///
    /// Distinct from `isEnabled`: an on-demand agent can be enabled and still
    /// never start by itself. Most local inference servers are exactly that —
    /// `RunAtLoad: false`, started by hand — so a toggle that said "starts at
    /// login" for them would be a lie.
    public var startsAtLogin: Bool
    /// Whether launchd currently has the job loaded in the GUI domain.
    public var isLoaded: Bool
    /// Whether the job has a running process right now.
    public var isRunning: Bool

    public enum SourceType: String, Sendable, CaseIterable {
        case loginItem
        case launchAgent
        case launchDaemon

        public var localizedName: String {
            switch self {
            case .loginItem:    return L10n.tr("登录项", "Login Item", "Объект входа")
            case .launchAgent:  return L10n.tr("启动代理", "Launch Agent", "Агент запуска")
            case .launchDaemon: return L10n.tr("启动守护进程", "Launch Daemon", "Демон запуска")
            }
        }
    }

    public var hasConfigFile: Bool {
        guard let p = configFilePath else { return false }
        return !p.isEmpty
    }

    public var hasAppPath: Bool {
        guard let p = programPath else { return false }
        return !p.isEmpty
    }
}

// MARK: - Unified Auto-Start Manager

public final class AutoStartManager: @unchecked Sendable {
    public init() {}

    // MARK: Public API

    public func getItems() -> [AutoStartItem] {
        var seen = Set<String>()
        let all = getLoginItems() + getLaunchAgents() + getLaunchDaemons()
        return all.filter { item in
            let key = item.bundleIdentifier ?? item.name
            if seen.contains(key) { return false }
            seen.insert(key)
            return true
        }
    }

    public func getLoginItems() -> [AutoStartItem] {
        loadLoginItemsViaSystemEvents()
    }

    public func getLaunchAgents() -> [AutoStartItem] {
        var agents: [AutoStartItem] = []
        agents.append(contentsOf: scanPlistDir(MCConstants.userLaunchAgents, type: .launchAgent, isSystem: false))
        agents.append(contentsOf: scanPlistDir(MCConstants.systemLaunchAgents, type: .launchAgent, isSystem: true))
        return agents
    }

    public func getLaunchDaemons() -> [AutoStartItem] {
        scanPlistDir(MCConstants.systemLaunchDaemons, type: .launchDaemon, isSystem: true)
    }

    // MARK: Toggle

    public enum ToggleError: Error {
        case systemItemReadOnly
        case unreadablePlist
        case sfltoolFailed(String)
    }

    public func toggleItem(_ item: AutoStartItem, enabled: Bool) throws {
        switch item.sourceType {
        case .loginItem:
            guard let bid = item.bundleIdentifier else { return }
            try toggleLoginItem(bundleId: bid, enabled: enabled)
        case .launchAgent, .launchDaemon:
            try togglePlistItem(item, enabled: enabled)
        }
    }

    // MARK: Run now / stop now

    /// Starts a launch agent immediately, without changing whether it starts
    /// at login. On-demand agents — which is what most local inference
    /// servers are — can only be brought up this way.
    public func startNow(_ item: AutoStartItem) throws {
        guard !item.isSystem else { throw ToggleError.systemItemReadOnly }
        guard item.sourceType != .loginItem else { return }
        let label = item.bundleIdentifier ?? item.name
        do {
            try LaunchdControl.kickstart(label)
        } catch {
            guard let plist = item.configFilePath else { throw error }
            try LaunchdControl.bootstrap(plistPath: plist)
            try LaunchdControl.kickstart(label)
        }
    }

    /// Stops a running launch agent, leaving its login setting alone.
    public func stopNow(_ item: AutoStartItem) {
        guard !item.isSystem, item.sourceType != .loginItem else { return }
        LaunchdControl.bootout(label: item.bundleIdentifier ?? item.name)
    }

    // MARK: Open in Finder

    public func openConfigInFinder(_ item: AutoStartItem) {
        guard let path = item.configFilePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    public func openAppInFinder(_ item: AutoStartItem) {
        guard let path = item.programPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - Login Items Acquisition

    /// Read login items from System Settings → General → Login Items & Extensions
    /// via System Events (AppleScript). This is the only reliable API on macOS 15+
    /// — sfltool dumpbtm only returns system-level items (UID -2), and the old
    /// backgrounditems.btm plist path no longer exists.
    private func loadLoginItemsViaSystemEvents() -> [AutoStartItem] {
        // Emits a self-verifying payload: a `C\t<count>` header then one
        // `#<index>\t<name>\t<tab-delimited fields>` line per item. See
        // `LoginItemsOutput` for why the fields must not be re-derived from
        // osascript's own record rendering. `tab` / `linefeed` are AppleScript
        // constants — the language does not interpret \t inside a string.
        let script = """
        tell application "System Events"
            set itemList to every login item
            set outText to "C" & tab & (count of itemList)
            set idx to 0
            repeat with loginItem in itemList
                set idx to idx + 1
                set itemPath to ""
                try
                    set itemPath to path of loginItem
                end try
                set outText to outText & linefeed & "#" & idx & tab & (name of loginItem) & tab & itemPath & tab & ((hidden of loginItem) as text)
            end repeat
            return outText
        end tell
        """

        let output: String
        do {
            let result = try BoundedProcess.runSynchronously("/usr/bin/osascript", ["-e", script])
            guard result.status == 0 else { return [] }
            output = String(decoding: result.stdout, as: UTF8.self)
        } catch {
            return []
        }

        return parseOsascriptLoginItems(output)
    }

    /// Maps the System Events records (see `LoginItemsOutput`) to rows.
    private func parseOsascriptLoginItems(_ output: String) -> [AutoStartItem] {
        // A payload that does not verify is treated as "no login items", never
        // as a partially-trusted list: an app can name itself whatever it likes,
        // and a row derived from a forged name would delete someone else's
        // login item when toggled.
        guard let records = LoginItemsOutput.parse(output) else { return [] }
        var items: [AutoStartItem] = []
        for record in records {
            let bundleId = record.name
            let path = record.path

            let displayName: String
            let resolvedPath: String?
            if let p = path, FileManager.default.fileExists(atPath: p) {
                var raw = FileManager.default.displayName(atPath: p)
                if raw.hasSuffix(".app") {
                    raw = String(raw.dropLast(4))
                }
                displayName = raw
                resolvedPath = p
            } else {
                displayName = bundleId
                resolvedPath = resolveAppPath(bundleId: bundleId, path: path)
            }

            items.append(AutoStartItem(
                name: displayName,
                bundleIdentifier: bundleId,
                programPath: resolvedPath,
                configFilePath: path,
                sourceType: .loginItem,
                isSystem: false,
                isEnabled: true,
                startsAtLogin: true,
                isLoaded: true,
                isRunning: false
            ))
        }
        return items
    }

    @available(*, deprecated, message: "sfltool dumpbtm only shows system-level items, not user login items")
    public func reloadLoginItemsViaSfltool() -> [AutoStartItem] { [] }

    // MARK: - Launch Agents / Daemons Acquisition

    private func scanPlistDir(_ dir: URL, type: AutoStartItem.SourceType, isSystem: Bool) -> [AutoStartItem] {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }

        // launchd's own state, consulted once per scan rather than per plist.
        // The `Disabled` key in a plist only matters at load time; launchd
        // keeps a separate override database that wins for an already-loaded
        // job. Reading the plist alone showed jobs the user had disabled with
        // `launchctl disable` as still enabled.
        let jobPIDs = LaunchdControl.jobPIDs()
        let disabledLabels = LaunchdControl.disabledLabels()

        var items: [AutoStartItem] = []
        for url in contents where url.pathExtension == "plist" {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }

            let label = plist["Label"] as? String ?? url.deletingPathExtension().lastPathComponent
            let program: String?
            if let prog = plist["Program"] as? String {
                program = prog
            } else if let args = plist["ProgramArguments"] as? [String] {
                program = args.first
            } else {
                program = nil
            }
            let disabledInPlist = plist["Disabled"] as? Bool ?? false

            // RunAtLoad and KeepAlive are what actually make a job start on
            // its own. Both are frequently absent, and absence means "no".
            let runAtLoad = plist["RunAtLoad"] as? Bool ?? false
            let keepAlive: Bool = {
                switch plist["KeepAlive"] {
                case let flag as Bool: return flag
                case let dict as [String: Any]: return !dict.isEmpty
                default: return false
                }
            }()

            // Resolve a human-readable name
            let name: String
            if let progPath = program, let displayName = resolveAppNameFromPath(progPath) {
                name = displayName
            } else {
                name = label
            }

            let isLoaded = jobPIDs[label] != nil
            let isRunning = (jobPIDs[label] ?? nil) != nil

            items.append(AutoStartItem(
                name: name,
                bundleIdentifier: label,
                programPath: program,
                configFilePath: url.path,
                sourceType: type,
                isSystem: isSystem,
                isEnabled: !disabledInPlist && !disabledLabels.contains(label),
                startsAtLogin: runAtLoad || keepAlive,
                isLoaded: isLoaded,
                isRunning: isRunning
            ))
        }
        return items
    }

    // MARK: - Helpers

    private func resolveAppName(bundleId: String, path: String?) -> String? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            return FileManager.default.displayName(atPath: url.path)
        }
        if let p = path {
            let expanded = (p as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return FileManager.default.displayName(atPath: expanded)
            }
        }
        return nil
    }

    private func resolveAppNameFromPath(_ path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else { return nil }
        return FileManager.default.displayName(atPath: expanded)
    }

    private func resolveAppPath(bundleId: String, path: String?) -> String? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            return url.path
        }
        if let p = path {
            let expanded = (p as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return expanded
            }
        }
        return nil
    }

    // MARK: - Toggle Implementations

    private func toggleLoginItem(bundleId: String, enabled: Bool) throws {
        // Use AppleScript via System Events to add/remove the login item.
        // This matches what System Settings → General → Login Items does.
        let script: String
        if enabled {
            // When enabling, we need the app path. Look it up from bundle ID.
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
                throw ToggleError.sfltoolFailed("Cannot find app for bundle ID: \(bundleId)")
            }
            // Escape backslash and double-quote so a path like /Apps/foo".app
            // cannot break out of the AppleScript string literal.
            let escapedPath = url.path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            script = """
            tell application "System Events"
                make new login item at end with properties {path:"\(escapedPath)", hidden:false}
            end tell
            """
        } else {
            let escapedId = bundleId
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            script = """
            tell application "System Events"
                delete login item "\(escapedId)"
            end tell
            """
        }

        let result = try BoundedProcess.runSynchronously("/usr/bin/osascript", ["-e", script])
        if result.status != 0 {
            let detail = String(decoding: result.stderr.isEmpty ? result.stdout : result.stderr, as: UTF8.self)
            throw ToggleError.sfltoolFailed(detail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Toggles a launch agent or daemon, keeping the plist and launchd in step.
    ///
    /// Writing the `Disabled` key alone was not enough: launchd ignores it for
    /// a job that is already loaded, so switching an agent off left it running
    /// and the next `launchctl list` still showed it. The plist is still
    /// updated so the change survives a reboot and is visible to anything else
    /// reading the file — the bootout/bootstrap pair is what makes it take
    /// effect now.
    private func togglePlistItem(_ item: AutoStartItem, enabled: Bool) throws {
        guard !item.isSystem else { throw ToggleError.systemItemReadOnly }
        guard let configPath = item.configFilePath else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ToggleError.unreadablePlist
        }
        plist["Disabled"] = !enabled
        let newData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try newData.write(to: URL(fileURLWithPath: configPath))

        let label = item.bundleIdentifier
            ?? URL(fileURLWithPath: configPath).deletingPathExtension().lastPathComponent

        if enabled {
            try LaunchdControl.setEnabled(label, enabled: true)
            // Re-load from the updated plist so launchd picks up the change.
            if !item.isLoaded {
                try LaunchdControl.bootstrap(plistPath: configPath)
            }
        } else {
            // Stop it first: disabling a loaded job does not stop it.
            LaunchdControl.bootout(label: label)
            try LaunchdControl.setEnabled(label, enabled: false)
        }
    }
}

// MARK: - Backward-compatible Wrappers

public final class LoginItemsManager: @unchecked Sendable {
    public struct LoginItem: Identifiable, Sendable {
        public let id: UUID = UUID()
        public let name: String
        public let path: URL
        public let bundleIdentifier: String?
        public var isEnabled: Bool

        public var asAutoStartItem: AutoStartItem {
            AutoStartItem(
                name: name,
                bundleIdentifier: bundleIdentifier,
                programPath: path.path,
                configFilePath: path.path,
                sourceType: .loginItem,
                isSystem: false,
                isEnabled: isEnabled,
                startsAtLogin: true,
                isLoaded: true,
                isRunning: false
            )
        }
    }

    private let inner = AutoStartManager()
    public init() {}

    public func getLoginItems() -> [LoginItem] {
        // Old behaviour read LaunchAgents plists as "login items" — that was
        // incorrect.  Redirect to the new unified manager which actually reads
        // real macOS login items.  Launch agents are now under
        // LaunchAgentsManager / the unified AutoStartManager.
        inner.getLoginItems().map { item in
            LoginItem(
                name: item.name,
                path: URL(fileURLWithPath: item.configFilePath ?? item.programPath ?? ""),
                bundleIdentifier: item.bundleIdentifier,
                isEnabled: item.isEnabled
            )
        }
    }

    public func toggleItem(_ item: LoginItem, enabled: Bool) throws {
        try inner.toggleItem(item.asAutoStartItem, enabled: enabled)
    }
}

public final class LaunchAgentsManager: @unchecked Sendable {
    public struct LaunchAgent: Identifiable, Sendable {
        public let id: UUID = UUID()
        public let label: String
        public let path: URL
        public let program: String?
        public let isSystem: Bool
        public var isEnabled: Bool

        public var asAutoStartItem: AutoStartItem {
            AutoStartItem(
                name: label,
                bundleIdentifier: label,
                programPath: program,
                configFilePath: path.path,
                sourceType: .launchAgent,
                isSystem: isSystem,
                isEnabled: isEnabled,
                startsAtLogin: false,
                isLoaded: false,
                isRunning: false
            )
        }
    }

    private let inner = AutoStartManager()
    public init() {}

    public func getLaunchAgents() -> [LaunchAgent] {
        inner.getLaunchAgents().map { item in
            LaunchAgent(
                label: item.name,
                path: URL(fileURLWithPath: item.configFilePath ?? ""),
                program: item.programPath,
                isSystem: item.isSystem,
                isEnabled: item.isEnabled
            )
        }
    }

    public enum ToggleError: Error { case systemAgentReadOnly, unreadablePlist }

    public func toggleAgent(_ agent: LaunchAgent, enabled: Bool) throws {
        do {
            try inner.toggleItem(agent.asAutoStartItem, enabled: enabled)
        } catch AutoStartManager.ToggleError.systemItemReadOnly {
            throw ToggleError.systemAgentReadOnly
        } catch AutoStartManager.ToggleError.unreadablePlist {
            throw ToggleError.unreadablePlist
        } catch {
            throw ToggleError.unreadablePlist
        }
    }
}

// MARK: - Process Monitor

public final class ProcessMonitor: @unchecked Sendable {
    public struct ProcessInfo: Identifiable, Sendable {
        public let id: Int32
        public let name: String
        public let cpuUsage: Double
        public let memoryBytes: UInt64
        public let isResponsive: Bool
    }

    public init() {}

    public func getRunningApps() -> [ProcessInfo] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let name = app.localizedName, !app.isHidden else { return nil }
            return ProcessInfo(
                id: app.processIdentifier,
                name: name,
                cpuUsage: 0,
                memoryBytes: 0,
                isResponsive: !app.isTerminated
            )
        }
    }

    public func forceQuit(pid: Int32) {
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.forceTerminate()
        }
    }
}
