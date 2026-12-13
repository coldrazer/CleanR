import XCTest
import CleanRKit

final class GPUAttributionTests: XCTestCase {

    func testEmptyWindowHasNoShares() {
        let window = GPUAttributionWindow(capacity: 10)
        XCTAssertTrue(window.isEmpty)
        XCTAssertTrue(window.shares.isEmpty)
    }

    func testSharesAreFractionsOfAllSamples() {
        var window = GPUAttributionWindow(capacity: 4)
        window.record(100)
        window.record(100)
        window.record(200)
        window.record(200)

        let shares = window.shares
        XCTAssertEqual(shares[100], 0.5)
        XCTAssertEqual(shares[200], 0.5)
    }

    /// A nil sample means "nobody submitted". It must still count in the
    /// denominator, so an idle GPU dilutes every share toward zero instead of
    /// crediting the last process to touch it with 100%.
    func testIdleSamplesDiluteShares() {
        var window = GPUAttributionWindow(capacity: 4)
        window.record(100)
        window.record(nil)
        window.record(nil)
        window.record(nil)

        XCTAssertEqual(window.shares[100], 0.25)
    }

    func testWindowEvictsOldestBeyondCapacity() {
        var window = GPUAttributionWindow(capacity: 2)
        window.record(1)
        window.record(2)
        window.record(3)

        let shares = window.shares
        XCTAssertNil(shares[1], "oldest sample must be evicted")
        XCTAssertEqual(shares[2], 0.5)
        XCTAssertEqual(shares[3], 0.5)
    }

    func testCapacityIsClampedToAtLeastOne() {
        var window = GPUAttributionWindow(capacity: 0)
        XCTAssertEqual(window.capacity, 1)
        window.record(7)
        XCTAssertEqual(window.shares[7], 1.0)
    }

    /// The real read must never crash or hang on this machine, whatever the
    /// GPU is. The values are not asserted — an Intel Mac has no AGX node and
    /// legitimately returns `.unavailable`.
    func testLiveReadReturnsAValue() {
        let sample = GPUReader.sample()
        XCTAssertGreaterThanOrEqual(sample.deviceUtilization, 0)
        XCTAssertLessThanOrEqual(sample.deviceUtilization, 100)
    }
}
