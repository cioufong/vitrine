import Foundation
import XCTest

/// The app's translations, read from the string catalog itself: SwiftPM compiles it into .lproj folders only with
/// newer toolchains than CI has, where it copies the file as it is.
enum Catalog {
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VitrineApp/Resources/Localizable.xcstrings")

    private struct File: Decodable {
        struct Entry: Decodable { var localizations: [String: Localization]? }
        struct Localization: Decodable { var stringUnit: Unit? }
        struct Unit: Decodable { var value: String }
        var strings: [String: Entry]
    }

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-catalog-\(UUID())")
    private static var bundles: [String: Bundle] = [:]

    /// The strings of one language, as a bundle to look them up in.
    static func bundle(_ language: String) throws -> Bundle {
        if let known = bundles[language] { return known }
        let strings = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).strings
            .compactMapValues { $0.localizations?[language]?.stringUnit?.value }
        XCTAssertFalse(strings.isEmpty, "the catalog has no \(language)")
        let resources = folder.appendingPathComponent("\(language).lproj")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        // Read when the first string is looked up.
        try PropertyListSerialization.data(fromPropertyList: strings, format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Localizable.strings"))
        let bundle = try XCTUnwrap(Bundle(path: resources.path))
        _ = bundle.localizedString(forKey: "", value: nil, table: nil)
        bundles[language] = bundle
        try FileManager.default.removeItem(at: folder)
        return bundle
    }
}
