import XCTest
@testable import TieDown

final class AppTabTests: XCTestCase {
    private let staffMore = AppTab.more(for: .staff)

    func testUnknownPermissionsShowEverything() {
        XCTAssertEqual(AppTab.visible(staffMore, permissions: nil), staffMore)
    }

    func testAllPermissionShowsEverything() {
        XCTAssertEqual(AppTab.visible(staffMore, permissions: ["all"]), staffMore)
    }

    func testHidesReportsWithoutViewReport() {
        // The local manager role's permissions: invoices and products, no reports.
        let ids = AppTab.visible(staffMore, permissions: ["View Invoice", "View Products"]).map(\.id)
        XCTAssertFalse(ids.contains("reports"))
        XCTAssertTrue(ids.contains("invoices"))
        XCTAssertTrue(ids.contains("products"))
        // Entries without a required permission always stay.
        XCTAssertTrue(ids.contains("orders"))
        XCTAssertTrue(ids.contains("profile"))
    }

    func testShowsReportsWithViewReport() {
        let ids = AppTab.visible(staffMore, permissions: ["View Report"]).map(\.id)
        XCTAssertTrue(ids.contains("reports"))
        XCTAssertFalse(ids.contains("invoices"))
    }
}
