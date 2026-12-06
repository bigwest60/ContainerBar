import Foundation
import XCTest
@testable import ContainerBar

final class StorageInventoryTests: XCTestCase {
    func testMultipleStoresAndUnavailableEntries() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let first = base.appendingPathComponent("one")
        let second = base.appendingPathComponent("two")
        for root in [first, second] {
            let entry = root.appendingPathComponent("containers/shared")
            try fm.createDirectory(at: entry, withIntermediateDirectories: true)
            let json = #"{"id":"shared","image":{"reference":"example:latest"}}"#
            try Data(json.utf8).write(to: entry.appendingPathComponent("config.json"))
        }
        try fm.createDirectory(at: second.appendingPathComponent("containers/incomplete"),
                               withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: first)
        let missing = base.appendingPathComponent("unmounted")
        let paths = [first.path, alias.path, second.path, missing.path]
        let all = StorageInventory.read(folders: paths, activeRoot: nil)
        XCTAssertEqual(all.map(\.id), [first.path, second.path, missing.path])
        XCTAssertEqual(all.map { $0.containers.map(\.id) }, [["shared"], ["shared"], []])
        XCTAssertEqual(all[0].containers.first?.image?.reference, "example:latest")
        XCTAssertNil(all[0].notice)
        XCTAssertNotNil(all[1].notice)
        XCTAssertNotNil(all[2].notice)
        let inactive = StorageInventory.read(folders: paths, activeRoot: alias.path)
        XCTAssertEqual(inactive.map(\.id), [second.path, missing.path])
    }
}
