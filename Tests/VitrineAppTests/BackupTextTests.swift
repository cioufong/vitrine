import Foundation
import XCTest
@testable import VitrineApp
@testable import VitrineCore
@testable import VitrineQEMU
@testable import VitrineVZ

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
        .noPermission("/a/Private"), .readOnlyDisk("/Volumes/Disc"), .diskTooLarge("huge.img", size: 65 << 40), .diskSizeUnknown("odd.img"),
    ]

    private func texts(_ bundle: Bundle) -> [String] {
        let stages: [VMBackup.Progress.Stage] = [.preparing, .writing, .checking]
        // One statement for each: Swift 6.2 can't type-check them as one sum.
        var all: [String] = notes.flatMap { BackupText.lines(for: $0, vm: "box", bundle: bundle) }
        all += [BackupText.reviewWarning(bundle: bundle), BackupText.clipboardNote(bundle: bundle), BackupText.acceleration3DNote(bundle: bundle)]
        all += errors.map { BackupText.message(for: $0, bundle: bundle) }
        all += VMBackup.Readable.allCases.map { BackupText.label(for: $0, bundle: bundle) }
        for stage in stages {
            all.append(BackupProgress.exportLabel(stage, bundle: bundle))
            all.append(BackupProgress.restoreLabel(stage, bundle: bundle))
        }
        let blockers: [VMExportSession.Blocker] = [.inUse, .suspended, .unfinished]
        all += blockers.map { VMExportSession.text(for: $0, bundle: bundle) }
        return all
    }

    func testEverythingIsTranslated() throws {
        let source = texts(english)
        XCTAssertEqual(notes.flatMap { BackupText.lines(for: $0, vm: "box", bundle: english) }.count, notes.count + 3)
        for language in ["ja", "zh-Hans", "zh-Hant"] {
            let translated = texts(try Catalog.bundle(language))
            for (a, b) in zip(source, translated) {
                XCTAssertNotEqual(a, b, "not in \(language)")
                XCTAssertFalse(b.contains("%"), b)
                // The values come along.
                for value in ["docs", "/a/disk.img", "lab", "en0", "2222", "32", "64 GB", "8 GB", "--gdb", "box.vitrinebackup", "Private", "Disc", "huge.img", "odd.img", "65 TB", "64 TB"] where a.contains(value) {
                    XCTAssertTrue(b.contains(value), "\(language): \(b)")
                }
            }
        }
    }

    func testDetailsOfTheEngineComeAlong() {
        XCTAssertEqual(BackupText.message(for: BackupError.damaged("the file is cut\u{1B}[2J short"), bundle: english), "The backup is damaged.\nThe file is cut[2J short.")
        XCTAssertEqual(BackupText.message(for: VitrineError.unsupported("the VM needs x"), bundle: english).last, ".")
    }

    /// Said of a restored VM only when they are on.
    func testWhatStaysOnIsSaid() throws {
        let vm = try VMBundle.create(at: FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-text-\(UUID()).vitrinevm"),
                                     config: VMConfig(name: "box", guestOS: .linux))
        defer { try? FileManager.default.removeItem(at: vm.url) }
        for (clipboard, threeD) in [(false, false), (true, false), (false, true), (true, true)] {
            var config = try vm.loadConfig()
            config.features.clipboard = clipboard
            config.display.acceleration3D = threeD
            try vm.saveConfig(config)
            XCTAssertEqual(BackupText.notes(for: .init(bundle: vm, notes: []), bundle: english),
                           (clipboard ? [BackupText.clipboardNote(bundle: english)] : []) + (threeD ? [BackupText.acceleration3DNote(bundle: english)] : []))
        }
    }

    func testLongListsAreCut() {
        let line = BackupText.lines(for: .sharesLeftOut((1...5000).map { "folder\($0)" }), vm: "box", bundle: english)[0]
        XCTAssertTrue(line.contains("folder20, …") && !line.contains("folder21"), line)
    }

    /// Texts that send the user somewhere name the place as the window and the menu do.
    func testPlacesHaveTheNamesTheAppShows() throws {
        for language in ["en", "ja", "zh-Hans", "zh-Hant"] {
            let b = language == "en" ? english : try Catalog.bundle(language)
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

            check(BackupText.reviewWarning(bundle: b), options, quoted(.shareClipboard), pane(.graphics), quoted(.acceleration3D))
            check(BackupText.acceleration3DNote(bundle: b), pane(.graphics), quoted(.acceleration3D))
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
            // The engine's, which the app shows in English.
            if language == "en" {
                check(VMConfig.DisplayConfig.basicFramebufferImportNote, pane(.disk), pane(.graphics))
                check(UTMImporter.sharedFolderNote, options)
                check(QEMUMachine.missing3DRuntime(for: "box"), pane(.graphics))
            }
        }
    }
}
