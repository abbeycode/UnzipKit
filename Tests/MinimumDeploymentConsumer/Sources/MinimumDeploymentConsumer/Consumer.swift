import Foundation
import UnzipKit

public func filenames(in archiveURL: URL) throws -> [String] {
    try UZKArchive(url: archiveURL).listFilenames()
}
