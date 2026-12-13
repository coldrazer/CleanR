import XCTest
import CleanRKit

/// Integration tests for stopping processes.
///
/// Every test spawns its own `/bin/sleep` and only ever touches that. Nothing
/// here stops a process the user was running.
final class ProcessControlTests: XCTestCase {

    private func spawnSleep() throws -> (process: Process, pid: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        return (process, process.processIdentifier)
    }

    private func waitForExit(_ pid: Int32, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !ProcessControl.isAlive(pid) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !ProcessControl.isAlive(pid)
    }

    func testStopTerminatesASpawnedProcess() throws {
        let (process, pid) = try spawnSleep()
        defer { if process.isRunning { process.terminate() } }

        let path = ProcessControl.executablePath(pid)
        XCTAssertNotNil(path, "proc_pidpath should resolve a process we just spawned")

        try ProcessControl.stop(pid: pid, expectedPath: path)

        XCTAssertTrue(waitForExit(pid), "SIGTERM should have ended the sleep")
    }

    /// The pid-reuse guard: if the executable behind the pid is not what we
    /// recorded, nothing may be signalled.
    func testStopRefusesWhenPathDoesNotMatch() throws {
        let (process, pid) = try spawnSleep()
        defer { if process.isRunning { process.terminate() } }

        XCTAssertThrowsError(
            try ProcessControl.stop(pid: pid, expectedPath: "/definitely/not/this/path")
        ) { error in
            XCTAssertEqual(error as? ProcessControlError, .pathChanged)
        }

        XCTAssertTrue(ProcessControl.isAlive(pid), "the process must be untouched")
    }

    func testStopEscalatesWhenTermIsIgnored() throws {
        // `trap '' TERM` makes the shell ignore SIGTERM, so only the SIGKILL
        // escalation can end it.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; sleep 600"]
        try process.run()
        let pid = process.processIdentifier
        defer { if process.isRunning { kill(pid, SIGKILL) } }

        let path = ProcessControl.executablePath(pid)
        try ProcessControl.stop(pid: pid, expectedPath: path)

        XCTAssertTrue(waitForExit(pid, timeout: 6), "SIGKILL escalation should have ended it")
    }

    // MARK: - Paths

    func testAppBundlePathFindsTheOutermostBundle() {
        // A nested helper must reopen as the app that owns it, not as itself.
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/"
            + "Google Chrome Framework.framework/Versions/159/Helpers/"
            + "Google Chrome Helper (Aperitif).app/Contents/MacOS/Google Chrome Helper (Aperitif)"

        XCTAssertEqual(
            ProcessControl.appBundlePath(fromExecutable: helper),
            "/Applications/Google Chrome.app"
        )
    }

    func testAppBundlePathIsNilForPlainExecutables() {
        XCTAssertNil(ProcessControl.appBundlePath(fromExecutable: "/usr/local/bin/llama-server"))
        XCTAssertNil(ProcessControl.appBundlePath(fromExecutable: "/bin/bash"))
    }

    func testAncestorPIDsWalkUpWithoutLooping() {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let ancestors = ProcessControl.ancestorPIDs(of: selfPID)

        XCTAssertFalse(ancestors.isEmpty, "a test process always has a parent")
        XCTAssertFalse(ancestors.contains(selfPID), "a process is not its own ancestor")
    }

    func testStoppedProcessKnowsWhetherItCanRestart() {
        let restartable = StoppedProcess(
            pid: 1, name: "App", executablePath: "/Applications/App.app/Contents/MacOS/App",
            appBundlePath: "/Applications/App.app", agentLabel: nil, agentPlistPath: nil
        )
        XCTAssertTrue(restartable.isRestartable)

        let bare = StoppedProcess(
            pid: 2, name: "bare", executablePath: "/usr/local/bin/thing",
            appBundlePath: nil, agentLabel: nil, agentPlistPath: nil
        )
        XCTAssertFalse(bare.isRestartable, "a bare executable has no supported restart path")
    }
}
