import XCTest
import CleanRKit

final class LaunchdControlTests: XCTestCase {

    // MARK: - launchctl list

    func testParseListReadsRunningAndIdleJobs() {
        let output = """
        PID\tStatus\tLabel
        1234\t0\tcom.example.running
        -\t0\tcom.example.idle
        99\t1\tcom.example.failed
        """

        let jobs = LaunchdControl.parseList(output)

        XCTAssertEqual(jobs["com.example.running"] ?? nil, 1234)
        // A loaded job with no process is `-`; it must survive as a key with a
        // nil pid, because it is still startable.
        XCTAssertNotNil(jobs["com.example.idle"])
        XCTAssertNil(jobs["com.example.idle"] ?? nil)
        XCTAssertEqual(jobs["com.example.failed"] ?? nil, 99)
    }

    func testParseListSkipsHeaderAndBlankLines() {
        let output = "PID\tStatus\tLabel\n\n"
        XCTAssertTrue(LaunchdControl.parseList(output).isEmpty)
    }

    // MARK: - print-disabled

    func testParseDisabledCollectsOnlyDisabledLabels() {
        let output = """
        disabled services = {
        \t"com.docker.helper" => enabled
        \t"com.adobe.GC.AGM" => disabled
        \t"com.apple.Siri.agent" => disabled
        }
        """

        let disabled = LaunchdControl.parseDisabled(output)

        XCTAssertEqual(disabled, ["com.adobe.GC.AGM", "com.apple.Siri.agent"])
        XCTAssertFalse(disabled.contains("com.docker.helper"))
    }

    func testParseDisabledOnEmptyOutputMeansNothingDisabled() {
        XCTAssertTrue(LaunchdControl.parseDisabled("").isEmpty)
    }

    // MARK: - Live calls

    /// `launchctl list` and `print-disabled` are read-only, so exercising them
    /// against the real system is safe and catches a parser that only works on
    /// hand-written fixtures.
    func testLiveQueriesReturnWithoutThrowing() {
        let jobs = LaunchdControl.jobPIDs()
        XCTAssertFalse(jobs.isEmpty, "a logged-in GUI session always has launchd jobs")

        // Every parsed value must be either a real pid or an explicit nil.
        for (label, pid) in jobs {
            XCTAssertFalse(label.isEmpty)
            if let pid { XCTAssertGreaterThan(pid, 0) }
        }

        _ = LaunchdControl.disabledLabels()
    }

    func testUserDomainIsTheGuiSession() {
        XCTAssertTrue(LaunchdControl.userDomain.hasPrefix("gui/"))
    }
}
