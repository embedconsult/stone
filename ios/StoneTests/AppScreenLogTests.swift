import XCTest
@testable import Stone

final class AppScreenLogTests: XCTestCase {
    func testPreviousExitFaultIncludesAppAndOpenTime() {
        let openedAt = Date(timeIntervalSince1970: 0)
        let marker: [String: Any] = ["name": "Example", "openedAt": openedAt]
        // The phone's own time zone and format, as the rest of the Hang Log.
        let shown = openedAt.formatted(date: .abbreviated, time: .standard)
        XCTAssertEqual(
            AppScreenLog.previousExitFault(marker),
            "Stone ended while Example was open and Stone was in front (opened at \(shown)). "
                + "If Stone quit by itself, iOS keeps a report under Settings > Privacy & Security > Analytics & Improvements > Analytics Data."
        )
    }

    func testPreviousExitFaultRequiresACompleteMarker() {
        XCTAssertNil(AppScreenLog.previousExitFault(nil))
        XCTAssertNil(AppScreenLog.previousExitFault(["name": "Example"]))
        XCTAssertNil(AppScreenLog.previousExitFault(["openedAt": Date(timeIntervalSince1970: 0)]))
    }
}
