import XCTest
@testable import LimitlyCore

final class CaffeinatePolicyTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func testOffNeverHolds() {
        XCTAssertFalse(CaffeinatePolicy.shouldStayAwake(mode: .off, lastWrites: [.claude: now], now: now))
    }

    func testAlwaysHoldsWithoutActivity() {
        XCTAssertTrue(CaffeinatePolicy.shouldStayAwake(mode: .always, lastWrites: [:], now: now))
    }

    func testWhileWorkingNeedsSomeActivity() {
        XCTAssertFalse(CaffeinatePolicy.shouldStayAwake(mode: .whileWorking, lastWrites: [:], now: now))
    }

    func testWhileWorkingHoldsWithinGraceOfLatestAgent() {
        let writes: [AgentID: Date] = [.claude: now.addingTimeInterval(-3600), .codex: now.addingTimeInterval(-60)]
        XCTAssertTrue(CaffeinatePolicy.shouldStayAwake(mode: .whileWorking, lastWrites: writes, now: now, grace: 600))
    }

    func testWhileWorkingReleasesAfterGrace() {
        let writes: [AgentID: Date] = [.claude: now.addingTimeInterval(-600)]
        XCTAssertFalse(CaffeinatePolicy.shouldStayAwake(mode: .whileWorking, lastWrites: writes, now: now, grace: 600))
    }

    func testNextCheckIsGraceExpiry() {
        let writes: [AgentID: Date] = [.claude: now.addingTimeInterval(-100)]
        XCTAssertEqual(CaffeinatePolicy.nextCheck(mode: .whileWorking, lastWrites: writes, now: now, grace: 600), now.addingTimeInterval(500))
        XCTAssertNil(CaffeinatePolicy.nextCheck(mode: .always, lastWrites: writes, now: now, grace: 600))
        XCTAssertNil(CaffeinatePolicy.nextCheck(mode: .whileWorking, lastWrites: [.claude: now.addingTimeInterval(-700)], now: now, grace: 600))
    }
}
