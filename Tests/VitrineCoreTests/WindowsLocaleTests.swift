import XCTest
@testable import VitrineCore

final class WindowsLocaleTests: XCTestCase {
    /// sources/lang.ini byte for byte from Windows11_Client_arm64_zh-tw_26300_9457.iso.
    let zhTWLangIni = Data("\r\n[Available UI Languages]\r\nzh-tw = 3\r\n\r\n[Fallback Languages]\r\nzh-tw = en-us\r\n".utf8)

    func testReadsTheZhTWInstallerLanguage() {
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: zhTWLangIni), ["zh-TW"])
        XCTAssertEqual(WindowsLocale.preferred(from: ["zh-TW"]), "zh-TW")
    }

    func testFallbackSectionIsNotAUILanguage() {
        // en-us appears only as zh-tw's fallback, which Setup cannot be answered with.
        XCTAssertFalse(WindowsLocale.availableLanguages(langIni: zhTWLangIni).contains("en-US"))
    }

    func testSeveralLanguagesPreferEnUSThenTheFirst() {
        let multi = Data("[Available UI Languages]\nde-de = 3\nen-us = 3\n".utf8)
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: multi), ["de-DE", "en-US"])
        XCTAssertEqual(WindowsLocale.preferred(from: ["de-DE", "en-US"]), "en-US")
        XCTAssertEqual(WindowsLocale.preferred(from: ["de-DE", "fr-FR"]), "de-DE")
        XCTAssertNil(WindowsLocale.preferred(from: []))
    }

    func testUTF16LangIni() {
        var data = Data([0xFF, 0xFE])
        data.append("[Available UI Languages]\r\nja-jp = 3\r\n".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: data), ["ja-JP"])
    }

    func testMissingSectionOrGarbageGivesNothing() {
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: Data()), [])
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: Data("[Fallback Languages]\nzh-tw = en-us\n".utf8)), [])
        let hostile = Data("[Available UI Languages]\n<x>-y = 3\nen-US</UILanguage> = 3\n../etc = 1\n".utf8)
        XCTAssertEqual(WindowsLocale.availableLanguages(langIni: hostile), [])
    }

    func testNormalization() {
        XCTAssertEqual(WindowsLocale.normalized("zh-tw"), "zh-TW")
        XCTAssertEqual(WindowsLocale.normalized(" EN-us "), "en-US")
        XCTAssertEqual(WindowsLocale.normalized("sr-latn-rs"), "sr-Latn-RS")
        for bad in ["", "en", "en_US", "e-US", "en-USA", "en-US-x", "zh-TW;en-US", "en-1", "ja-JP<"] {
            XCTAssertNil(WindowsLocale.normalized(bad), bad)
        }
    }

    func testInputLocaleKeepsTheUSLayoutFirst() {
        XCTAssertEqual(WindowsLocale.inputLocale(forUILanguage: "en-US"), "en-US")
        XCTAssertEqual(WindowsLocale.inputLocale(forUILanguage: "zh-TW"), "0404:00000409;zh-TW")
        XCTAssertEqual(WindowsLocale.inputLocale(forUILanguage: "de-DE"), "0407:00000409;de-DE")
        XCTAssertEqual(WindowsLocale.languageID("sr-Latn-RS"), "241a")
        XCTAssertNil(WindowsLocale.languageID("xx-YY"))
        XCTAssertEqual(WindowsLocale.inputLocale(forUILanguage: "xx-YY"), "en-US;xx-YY")
    }
}
