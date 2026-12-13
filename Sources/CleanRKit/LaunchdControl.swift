import Foundation

/// Thin, testable wrapper over `launchctl` for the user GUI domain.
///
/// Only the `gui/<uid>` domain is ever touched. System daemons live in
/// `system/` and need root, so they stay read-only in the UI — this type has
/// no API that could reach them.
public enum LaunchdControl {
    public enum Failure: Error, Equatable {
        case commandFailed(String)
        case notLoaded(String)
    }

    /// `gui/<uid>` — the per-user login session domain.
    public static var userDomain: String { "gui/\(getuid())" }

    // MARK: - Parsers (pure, unit-tested)

    /// Parses `launchctl list` output into label → pid.
    ///
    /// The first column is `-` for a loaded job with no running process, which
    /// is the normal state for an on-demand agent that has exited. Those labels
    /// are still present and still startable, so they are kept with a nil pid
    /// rather than dropped.
    public static func parseList(_ output: String) -> [String: Int32?] {
        var result: [String: Int32?] = [:]
        for line in output.components(separatedBy: .newlines) {
            let fields = line.components(separatedBy: "\t")
            guard fields.count >= 3 else { continue }
            let label = fields[2].trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, label != "Label" else { continue }
            if let pid = Int32(fields[0]) {
                result.updateValue(pid, forKey: label)
            } else {
                // `result[label] = nil` would *remove* the key: on a dictionary
                // of optionals Swift treats a nil assignment as a deletion, so
                // every idle job would silently vanish and report as not loaded.
                result.updateValue(nil, forKey: label)
            }
        }
        return result
    }

    /// Parses `launchctl print-disabled <domain>` into the set of disabled labels.
    ///
    /// Labels absent from this listing are enabled — launchd only records
    /// overrides — so an empty result means "nothing is disabled", not "we
    /// failed to read".
    public static func parseDisabled(_ output: String) -> Set<String> {
        var disabled: Set<String> = []
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("=>") else { continue }
            let parts = trimmed.components(separatedBy: "=>")
            guard parts.count == 2 else { continue }
            let label = parts[0]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let state = parts[1].trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, state == "disabled" else { continue }
            disabled.insert(label)
        }
        return disabled
    }

    // MARK: - Queries

    public static func jobPIDs() -> [String: Int32?] {
        guard let output = try? run(["list"]).stdout else { return [:] }
        return parseList(output)
    }

    public static func disabledLabels() -> Set<String> {
        guard let output = try? run(["print-disabled", userDomain]).stdout else { return [] }
        return parseDisabled(output)
    }

    // MARK: - Mutations

    /// Marks a job enabled or disabled in launchd's override database.
    ///
    /// This is what actually stops a job from starting at login; editing the
    /// `Disabled` key in the plist alone does not affect an already-loaded job.
    public static func setEnabled(_ label: String, enabled: Bool) throws {
        try runChecked([enabled ? "enable" : "disable", "\(userDomain)/\(label)"])
    }

    /// Loads a job from its plist so launchd knows about it.
    public static func bootstrap(plistPath: String) throws {
        try runChecked(["bootstrap", userDomain, plistPath])
    }

    /// Unloads a job, stopping it if it is running.
    ///
    /// A job that is already unloaded exits non-zero; that is not an error
    /// worth surfacing, because the caller's intent ("make sure it is not
    /// running") is satisfied either way.
    public static func bootout(label: String) {
        _ = try? run(["bootout", "\(userDomain)/\(label)"])
    }

    /// Starts a loaded job immediately.
    public static func kickstart(_ label: String) throws {
        try runChecked(["kickstart", "-p", "\(userDomain)/\(label)"])
    }

    // MARK: - Runner

    @discardableResult
    static func run(_ arguments: [String]) throws -> (status: Int32, stdout: String) {
        let result = try BoundedProcess.runSynchronously("/bin/launchctl", arguments)
        return (result.status, String(decoding: result.stdout, as: UTF8.self))
    }

    private static func runChecked(_ arguments: [String]) throws {
        let result = try run(arguments)
        guard result.status == 0 else {
            throw Failure.commandFailed(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
