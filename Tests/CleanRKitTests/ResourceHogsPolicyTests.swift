import XCTest
import CleanRKit

final class ResourceHogsPolicyTests: XCTestCase {

    private func hog(
        pid: Int32,
        name: String,
        cpu: Double,
        memory: UInt64,
        bundleID: String? = "com.example.app",
        path: String? = "/Applications/Example.app/Contents/MacOS/Example",
        uid: UInt32 = 501,
        agentLabel: String? = nil,
        isUserAgent: Bool = false,
        gpuShare: Double = 0
    ) -> ResourceHogSnapshot {
        ResourceHogSnapshot(
            pid: pid,
            name: name,
            cpuPercent: cpu,
            memoryBytes: memory,
            bundleIdentifier: bundleID,
            executablePath: path,
            uid: uid,
            agentLabel: agentLabel,
            isUserAgent: isUserAgent,
            gpuShare: gpuShare
        )
    }

    // MARK: - Ranking

    func testRankedByCPUPutsHighestFirstAndRespectsLimit() {
        let input = [
            hog(pid: 1, name: "Low", cpu: 5, memory: 1_000),
            hog(pid: 2, name: "High", cpu: 80, memory: 500),
            hog(pid: 3, name: "Mid", cpu: 20, memory: 2_000),
        ]

        let ranked = ResourceHogsPolicy.ranked(input, sortBy: .cpu, limit: 2)

        XCTAssertEqual(ranked.map(\.name), ["High", "Mid"])
    }

    func testRankedByMemoryPutsLargestFirst() {
        let input = [
            hog(pid: 1, name: "Small", cpu: 90, memory: 100),
            hog(pid: 2, name: "Large", cpu: 1, memory: 9_000_000_000),
        ]

        let ranked = ResourceHogsPolicy.ranked(input, sortBy: .memory, limit: 10)

        XCTAssertEqual(ranked.map(\.name), ["Large", "Small"])
    }

    func testRankedByGPUPutsHighestShareFirst() {
        let input = [
            hog(pid: 1, name: "Idle", cpu: 90, memory: 100, gpuShare: 0),
            hog(pid: 2, name: "Render", cpu: 1, memory: 100, gpuShare: 0.75),
            hog(pid: 3, name: "Light", cpu: 1, memory: 100, gpuShare: 0.25),
        ]

        let ranked = ResourceHogsPolicy.ranked(input, sortBy: .gpu, limit: 10)

        XCTAssertEqual(ranked.map(\.name), ["Render", "Light", "Idle"])
    }

    // MARK: - Legacy bundle-id check

    func testCanQuitRejectsOwnAppAndShellProcesses() {
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: MCConstants.bundleIdentifier))
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: MCConstants.menuBundleIdentifier))
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: "com.apple.finder"))
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: "com.apple.dock"))
        XCTAssertTrue(ResourceHogsPolicy.canQuit(bundleIdentifier: "com.google.Chrome"))
    }

    /// The old rule returned true here, which made every background process
    /// stoppable the moment non-GUI processes joined the list. Unknown now
    /// means protected.
    func testCanQuitRejectsUnknownBundleID() {
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: nil),
                       "an unknown bundle id must fail closed")
        XCTAssertFalse(ResourceHogsPolicy.canQuit(bundleIdentifier: ""),
                       "an empty bundle id must fail closed")
    }

    // MARK: - Stop decision

    func testStopDecisionAllowsUserApplication() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "Chrome", cpu: 40, memory: 1, bundleID: "com.google.Chrome"),
            selfPID: 999
        )
        XCTAssertEqual(decision, .allowed)
    }

    func testStopDecisionBlocksKernelAndLaunchd() {
        XCTAssertEqual(
            ResourceHogsPolicy.stopDecision(hog(pid: 0, name: "kernel_task", cpu: 1, memory: 1), selfPID: 999),
            .blocked(.criticalProcess)
        )
        XCTAssertEqual(
            ResourceHogsPolicy.stopDecision(hog(pid: 1, name: "launchd", cpu: 1, memory: 1), selfPID: 999),
            .blocked(.criticalProcess)
        )
    }

    func testStopDecisionBlocksSelfAndAncestors() {
        XCTAssertEqual(
            ResourceHogsPolicy.stopDecision(hog(pid: 999, name: "CleanR", cpu: 1, memory: 1), selfPID: 999),
            .blocked(.selfProcess)
        )
        XCTAssertEqual(
            ResourceHogsPolicy.stopDecision(
                hog(pid: 888, name: "Terminal", cpu: 1, memory: 1),
                selfPID: 999,
                ancestors: [888, 777]
            ),
            .blocked(.ancestorProcess)
        )
    }

    func testStopDecisionBlocksSystemPaths() {
        for path in ["/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
                     "/usr/libexec/secinitd",
                     "/usr/sbin/diskmanagementd",
                     "/sbin/launchd"] {
            let decision = ResourceHogsPolicy.stopDecision(
                hog(pid: 500, name: "System", cpu: 1, memory: 1, bundleID: nil, path: path),
                selfPID: 999
            )
            XCTAssertEqual(decision, .blocked(.systemPath), "expected \(path) to be blocked")
        }
    }

    func testStopDecisionBlocksRootOwnedProcesses() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "Helper", cpu: 1, memory: 1, bundleID: nil,
                path: "/Applications/Helper.app/Contents/MacOS/Helper", uid: 0),
            selfPID: 999
        )
        XCTAssertEqual(decision, .blocked(.rootOwned))
    }

    func testStopDecisionBlocksUnknownExecutablePath() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "Mystery", cpu: 1, memory: 1, bundleID: nil, path: nil),
            selfPID: 999
        )
        XCTAssertEqual(decision, .blocked(.notOnAllowlist))
    }

    func testStopDecisionBlocksPathsOutsideTheAllowlist() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "Odd", cpu: 1, memory: 1, bundleID: nil, path: "/opt/other/thing"),
            selfPID: 999
        )
        XCTAssertEqual(decision, .blocked(.notOnAllowlist))
    }

    /// A user launch agent execs whatever its plist says — commonly `/bin/bash`
    /// wrapping a script — so the path allowlist alone would refuse to stop the
    /// very inference servers this feature exists for.
    func testStopDecisionAllowsUserLaunchAgentDespiteShellPath() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "llama-server", cpu: 1, memory: 1, bundleID: nil,
                path: "/bin/bash", agentLabel: "com.sentinel.qwen4-llama-server", isUserAgent: true),
            selfPID: 999
        )
        XCTAssertEqual(decision, .allowed)
    }

    /// A system job's label is not a free pass: only agents the user installed
    /// themselves are vouched for.
    func testStopDecisionBlocksNonUserAgentWithShellPath() {
        let decision = ResourceHogsPolicy.stopDecision(
            hog(pid: 500, name: "system-job", cpu: 1, memory: 1, bundleID: nil,
                path: "/bin/bash", agentLabel: "com.apple.something", isUserAgent: false),
            selfPID: 999
        )
        XCTAssertEqual(decision, .blocked(.notOnAllowlist))
    }

    func testRowsMarkProtectedProcessesAsNotStoppable() {
        let rows = ResourceHogsPolicy.rows(from: [
            hog(pid: 501, name: "Chrome", cpu: 40, memory: 1, bundleID: "com.google.Chrome"),
            hog(pid: 502, name: "Finder", cpu: 5, memory: 1, bundleID: "com.apple.finder"),
            hog(pid: 503, name: "CleanR", cpu: 2, memory: 1, bundleID: MCConstants.bundleIdentifier),
        ], sortBy: .cpu, limit: 10, selfPID: 999)

        XCTAssertEqual(rows.map(\.canQuit), [true, false, false])
    }

    // MARK: - Bulk stop

    func testBulkStopTargetsOnlyStoppableHogs() {
        let rows = ResourceHogsPolicy.rows(from: [
            hog(pid: 10, name: "Busy", cpu: 40, memory: 1),
            hog(pid: 11, name: "Quiet", cpu: 1, memory: 1),
            hog(pid: 12, name: "System", cpu: 90, memory: 1, bundleID: nil,
                path: "/usr/libexec/thing"),
        ], sortBy: .cpu, limit: 10, selfPID: 999)

        let targets = ResourceHogsPolicy.bulkStopTargets(rows, cpuThreshold: 5)

        XCTAssertEqual(targets.map(\.snapshot.name), ["Busy"],
                       "quiet and system processes must never be bulk-stopped")
    }

    func testBulkStopIncludesGPUOnlyHogs() {
        let rows = ResourceHogsPolicy.rows(from: [
            hog(pid: 10, name: "Idle CPU, busy GPU", cpu: 0.5, memory: 1, gpuShare: 0.4),
            hog(pid: 11, name: "Nothing", cpu: 0.5, memory: 1, gpuShare: 0),
        ], sortBy: .cpu, limit: 10, selfPID: 999)

        let targets = ResourceHogsPolicy.bulkStopTargets(rows, cpuThreshold: 5)

        XCTAssertEqual(targets.map(\.snapshot.name), ["Idle CPU, busy GPU"])
    }
}
