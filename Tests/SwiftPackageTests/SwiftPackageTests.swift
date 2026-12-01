import Foundation
import UnzipKit
import XCTest

final class SwiftPackageTests: XCTestCase {
    func testExtractExistingArchive() throws {
        XCTAssertGreaterThan(UnzipKitVersionNumber, 0)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Greeting", withExtension: "zip"))
        let archive = try UZKArchive(url: url)
        XCTAssertEqual(try archive.extractData(fromFile: "hello.txt"), Data("Hello from ZIP!\n".utf8))
    }

    func testWriteReopenAndExtract() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("Hello, UnzipKit!".utf8)
        let properties = ZipFileProperties("folder/hello.txt")
        XCTAssertEqual(properties.permissions, 0o644)
        XCTAssertEqual(properties.compressionMethod, .default)
        XCTAssertTrue(properties.overwriteIfInArchive)

        try UZKArchive(url: url).write(data, props: properties)
        let archive = try UZKArchive(url: url)
        XCTAssertEqual(try archive.listFilenames(), [properties.fullFilePath])
        XCTAssertEqual(try archive.extractData(fromFile: properties.fullFilePath), data)

        let replacement = Data("Updated".utf8)
        try archive.write(replacement, props: properties)
        XCTAssertEqual(try archive.listFilenames(), [properties.fullFilePath])
        XCTAssertEqual(try archive.extractData(fromFile: properties.fullFilePath), replacement)
    }
}
