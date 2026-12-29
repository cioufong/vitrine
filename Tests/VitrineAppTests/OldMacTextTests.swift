import XCTest
@testable import VitrineApp
import VitrineCore

final class OldMacTextTests: XCTestCase {
    private let disc = URL(fileURLWithPath: "/tmp/Tiger.dmg")

    private func texts(_ b: Bundle) -> [String] {
        var all: [String] = []
        for system in VMConfig.OldMacSystem.allCases {
            let suspended = OldMacSuspended(name: "G4", system: system)
            all += [BackupText.message(for: suspended, bundle: b), VMExportSession.text(for: .suspended, oldMac: system, bundle: b)]
            for restart in [false, true] {
                all.append(OldMacText.title("G4", restart: restart, bundle: b))
                all.append(OldMacText.advice(system, restart: restart, problem: "why", bundle: b))
            }
        }
        let reasons: [OldMacDisc.Refusal.Reason] = [.missing, .unreadable, .empty, .dmg, .rawCopy, .notAMacDisc]
        return all + reasons.map { OldMacText.message(for: .init(reason: $0, url: disc), bundle: b) }
    }

    func testEveryTextIsTranslated() throws {
        let english = texts(.main)
        for language in ["ja", "zh-Hans", "zh-Hant"] {
            for (e, t) in zip(english, texts(try Catalog.bundle(language))) {
                XCTAssertNotEqual(e, t, language)
                XCTAssertFalse(t.contains("%"), t)
            }
        }
        XCTAssertTrue(english.allSatisfy { !$0.contains("%") })
    }

    func testADmgSaysHowToConvertIt() throws {
        let command = "hdiutil convert '/tmp/Tiger.dmg' -format UDTO -o '/tmp/Tiger'"
        for b in [Bundle.main, try Catalog.bundle("zh-Hant")] {
            let text = VMMoveText.message(for: OldMacDisc.Refusal(reason: .dmg, url: disc), bundle: b)
            XCTAssertTrue(text.contains("Tiger.dmg ") && text.hasSuffix(command), text)
        }
    }

    func testMemoryIsWithinWhatTheSystemTakes() {
        XCTAssertEqual(VMConfig.OldMacSystem.os9.memoryChoices, [128, 256, 384, 512, 768, 1024])
        XCTAssertEqual(VMConfig.OldMacSystem.osx.memoryChoices.first, 256)
        for system in VMConfig.OldMacSystem.allCases { XCTAssertTrue(system.memoryChoices.contains(system.defaultMemoryMiB)) }
    }

    func testTheAssistantFollowsTheSystem() {
        var settings = NewVMSettings()
        settings.suggestOldMac(.osx)
        settings.oldMacMemoryMiB.value = 2048
        settings.suggestOldMac(.os9)
        XCTAssertEqual(settings.name.value, "Mac OS 9")
        XCTAssertEqual(settings.oldMacMemoryMiB.value, 1024, "Mac OS 9 takes no more")
        XCTAssertEqual(settings.oldMacDiskGB.value, 10)
        settings.suggestMacOS()
        XCTAssertEqual(settings.memoryGB.value, 8, "an old Mac's sizes don't carry over")
        XCTAssertEqual(settings.diskGB.value, 80)
    }

    func testNoSoundItem() {
        XCTAssertFalse(HardwareItem.items(for: .oldMac(name: "a", system: .os9)).contains(.sound))
        XCTAssertEqual(HardwareItem.items(for: VMConfig(name: "a", guestOS: .linux, cpuCount: 1, memoryMiB: 1024)), HardwareItem.allCases)
    }
}
