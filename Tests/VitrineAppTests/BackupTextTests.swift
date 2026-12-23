import Foundation
import XCTest
@testable import VitrineApp
@testable import VitrineCore

/// What the sheets say about backups, in every language the app ships.
final class BackupTextTests: XCTestCase {
    private let english = Bundle(for: BackupTextTests.self) // has no strings: the catalog's English keys come back

    private let notes: [VMBackup.Note] = [
        .newIdentity, .sharesLeftOut(["docs"]), .externalFilesLeftOut(["/a/disk.img"]),
        .networkReplaced(.network, name: "lab", by: .nat), .networkReplaced(.network, name: "lab", by: .none),
        .networkReplaced(.bridged, name: "en0", by: .nat), .networkReplaced(.hostOnly, name: "", by: .nat),
        .portForwardsKept([.init(hostPort: 2222, guestPort: 22)]), .portForwardsLeftOut([.init(hostPort: 2222, guestPort: 22)]),
        .turnedOff([.microphone, .startWithVitrine, .connectNewUSBDevices, .gdbPort]),
        .cpusReduced(from: 32, to: 9), .memoryReduced(fromMiB: 65536, toMiB: 8192), .notProtected,
    ]
    private let errors: [BackupError] = [
        .notABackup, .needsPassword, .wrongPasswordOrDamaged, .damaged(""), .newerVersion(2), .passwordTooShort,
        .noSpace(needed: 5 << 30), .exists("/a/box.vitrinebackup"), .inUse("busy"), .suspended("box"), .tooBigForDisk("/Volumes/FAT"),
    ]

    private func texts(_ bundle: Bundle) -> [String] {
        let stages: [VMBackup.Progress.Stage] = [.preparing, .writing, .checking]
        return notes.flatMap { BackupText.lines(for: $0, vm: "box", bundle: bundle) }
            + errors.map { BackupText.message(for: $0, bundle: bundle) }
            + VMBackup.Readable.allCases.map { BackupText.label(for: $0, bundle: bundle) }
            + stages.flatMap { [BackupProgress.exportLabel($0, bundle: bundle), BackupProgress.restoreLabel($0, bundle: bundle)] }
            + [VMExportSession.Blocker.inUse, .suspended, .unfinished].map { VMExportSession.text(for: $0, bundle: bundle) }
    }

    func testEverythingIsTranslated() throws {
        let source = texts(english)
        XCTAssertEqual(notes.flatMap { BackupText.lines(for: $0, vm: "box", bundle: english) }.count, notes.count + 3)
        for language in ["ja", "zh-Hans", "zh-Hant"] {
            guard let path = Bundle.module.path(forResource: language, ofType: "lproj") else {
                throw XCTSkip("this toolchain doesn't compile Localizable.xcstrings into \(language).lproj")
            }
            let translated = texts(try XCTUnwrap(Bundle(path: path)))
            for (a, b) in zip(source, translated) {
                XCTAssertNotEqual(a, b, "not in \(language)")
                XCTAssertFalse(b.contains("%"), b)
                // The values come along.
                for value in ["docs", "/a/disk.img", "lab", "en0", "2222", "32", "64 GB", "8 GB", "--gdb", "box.vitrinebackup"] where a.contains(value) {
                    XCTAssertTrue(b.contains(value), "\(language): \(b)")
                }
            }
        }
    }

    func testDetailsOfTheEngineComeAlong() {
        XCTAssertEqual(BackupText.message(for: BackupError.damaged("the file is cut\u{1B}[2J short"), bundle: english), "The backup is damaged.\nThe file is cut[2J short.")
        XCTAssertEqual(BackupText.message(for: VitrineError.unsupported("the VM needs x"), bundle: english).last, ".")
    }

    func testLongListsAreCut() {
        let line = BackupText.lines(for: .sharesLeftOut((1...5000).map { "folder\($0)" }), vm: "box", bundle: english)[0]
        XCTAssertTrue(line.contains("folder20, …") && !line.contains("folder21"), line)
    }
}
