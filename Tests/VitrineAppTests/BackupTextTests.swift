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
        .noPermission("/a/Private"), .readOnlyDisk("/Volumes/Disc"),
    ]

    private func texts(_ bundle: Bundle) -> [String] {
        let stages: [VMBackup.Progress.Stage] = [.preparing, .writing, .checking]
        return notes.flatMap { BackupText.lines(for: $0, vm: "box", bundle: bundle) }
            + [BackupText.reviewWarning(bundle: bundle), BackupText.clipboardNote(bundle: bundle)]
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
                for value in ["docs", "/a/disk.img", "lab", "en0", "2222", "32", "64 GB", "8 GB", "--gdb", "box.vitrinebackup", "Private", "Disc"] where a.contains(value) {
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

    /// Texts that send the user somewhere name the place as the window and the menu do.
    func testPlacesHaveTheNamesTheAppShows() throws {
        for language in ["en", "ja", "zh-Hans", "zh-Hant"] {
            var b = english
            if language != "en" {
                guard let path = Bundle.module.path(forResource: language, ofType: "lproj") else {
                    throw XCTSkip("this toolchain doesn't compile Localizable.xcstrings into \(language).lproj")
                }
                b = try XCTUnwrap(Bundle(path: path))
            }
            // How each language writes a way through the window.
            func way(_ names: String...) -> String {
                switch language {
                case "en": names.joined(separator: " ▸ ")
                case "zh-Hans": names.map { "“\($0)”" }.joined(separator: "▸")
                default: names.map { "「\($0)」" }.joined(separator: "▸")
                }
            }
            func quoted(_ name: UIName) -> String { language == "ja" || language == "zh-Hant" ? "「\(name.text(bundle: b))」" : "“\(name.text(bundle: b))”" }
            func pane(_ item: HardwareItem) -> String { way(UIName.configuration.text(bundle: b), ConfigTab.hardware.title(bundle: b), item.title(bundle: b)) }
            let options = way(UIName.configuration.text(bundle: b), ConfigTab.options.title(bundle: b))
            func check(_ text: String, _ places: String...) {
                for place in places { XCTAssertTrue(text.contains(place), "\(language): “\(place)” isn't in: \(text)") }
                // Nothing else is named.
                XCTAssertEqual(text.filter { $0 == "▸" }.count, places.joined().filter { $0 == "▸" }.count, text)
            }
            func texts(_ note: VMBackup.Note) -> [String] { BackupText.lines(for: note, vm: "box", bundle: b) }

            check(BackupText.reviewWarning(bundle: b), options, quoted(.shareClipboard))
            check(BackupText.clipboardNote(bundle: b), options, quoted(.shareClipboard))
            check(texts(.sharesLeftOut(["docs"]))[0], options)
            check(texts(.externalFilesLeftOut(["/x"]))[0],
                  language == "en" ? "“\(UIName.attachUSBImage.text(bundle: b))” in the \(UIName.devicesMenu.text(bundle: b)) menu"
                      : way(UIName.devicesMenu.text(bundle: b), UIName.attachUSBImage.text(bundle: b)))
            for (old, new) in [(VMBackup.Note.NetworkMode.network, VMBackup.Note.NetworkMode.nat), (.network, .none), (.bridged, .nat), (.hostOnly, .nat)] {
                check(texts(.networkReplaced(old, name: "lab", by: new))[0], pane(.network))
            }
            check(texts(.portForwardsKept([.init(hostPort: 2222, guestPort: 22)]))[0], pane(.network))
            check(texts(.portForwardsLeftOut([.init(hostPort: 2222, guestPort: 22)]))[0], pane(.network))
            check(texts(.cpusReduced(from: 32, to: 9))[0], pane(.cpu))
            check(texts(.memoryReduced(fromMiB: 65536, toMiB: 8192))[0], pane(.cpu))
            let off = texts(.turnedOff([.microphone, .startWithVitrine, .connectNewUSBDevices, .gdbPort]))
            check(off[0], pane(.sound))
            check(off[1], options, quoted(.startWithVitrine))
            check(off[2], pane(.usb))
            check(off[3])
            // Not about backups.
            let basicDisplay = try XCTUnwrap(ImportIssueText.localized(.basicDisplay, plan: nil, bundle: b))
            check(basicDisplay, pane(.disk), pane(.graphics))
            XCTAssertTrue(basicDisplay.contains(UIName.basicDisplay.text(bundle: b)), basicDisplay)
            check(NetworksSettingsView.networksHelp(bundle: b), pane(.network))
        }
    }
}
