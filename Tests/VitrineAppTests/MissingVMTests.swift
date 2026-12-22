import Foundation
import XCTest
@testable import VitrineApp
import VitrineCore

/// VMs whose folder went away while Vitrine knew them.
@MainActor
final class MissingVMTests: XCTestCase {
    func testAVMRemovedOutsideTheAppIsForgotten() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vitrine-missing-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let before = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.path, 1)
        defer {
            if let before { setenv("VITRINE_HOME", before, 1) } else { unsetenv("VITRINE_HOME") }
            try? fm.removeItem(at: root)
        }
        var made: [VMBundle] = []
        for name in ["gone", "kept"] {
            made.append(try VMBundle.create(at: root.appendingPathComponent("\(name).vitrinevm"),
                                            config: VMConfig(name: name, guestOS: .linux, cpuCount: 2, memoryMiB: 2048)))
        }
        let model = AppModel()
        XCTAssertNotNil(model.controller(for: made[0]))
        let kept = try XCTUnwrap(model.controller(for: made[1]))
        XCTAssertFalse(made[0].isMissing)

        try fm.removeItem(at: made[0].url)
        model.refresh()
        XCTAssertTrue(made[0].isMissing)
        XCTAssertNil(model.controller(for: made[0]), "its windows must see that it is gone")
        XCTAssertTrue(model.controller(for: made[1]) === kept)

        // A VM that is there but can't be read is not missing: its window says so and stays.
        try Data("{".utf8).write(to: made[1].configURL)
        XCTAssertFalse(made[1].isMissing)
    }
}
