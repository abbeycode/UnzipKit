import XCTest

final class ArchiveListingTests: XCTestCase {
    @MainActor
    func testListsFilesInBundledArchive() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["List files in archive"].tap()

        let listing = app.textViews.firstMatch
        XCTAssertEqual(listing.value as? String, "Test File A.txt\nTest File B.jpg\nTest File C.m4a",
                       listing.debugDescription)
    }
}
