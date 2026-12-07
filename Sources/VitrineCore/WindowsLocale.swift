import Foundation

/// Language tags for Windows Setup's answer file. Setup's language pages are skipped only when the
/// answer file names a UI language the installer image actually has; a localized ISO (zh-TW, de-DE…)
/// usually has just its own, so the language has to come from the ISO rather than be fixed.
public enum WindowsLocale {
    public static let fallback = "en-US"

    /// Normalizes a language tag to Windows' spelling (`zh-tw` → `zh-TW`, `sr-latn-rs` → `sr-Latn-RS`),
    /// or nil when it isn't one. Tags go into the answer file, so anything else is refused.
    public static func normalized(_ tag: String) -> String? {
        let parts = tag.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isLetter } }),
              (2...3).contains(parts[0].count) else { return nil }
        var out = [parts[0].lowercased()]
        for p in parts.dropFirst() {
            switch p.count {
            case 2: out.append(p.uppercased())                                  // region
            case 4: out.append(p.prefix(1).uppercased() + p.dropFirst().lowercased()) // script
            default: return nil
            }
        }
        guard out.count == 2 || (parts[1].count == 4 && parts[2].count == 2) else { return nil }
        return out.joined(separator: "-")
    }

    /// The UI languages listed in an installer's `sources\lang.ini` (`[Available UI Languages]`),
    /// normalized, in file order. The file is plain ASCII with CRLF line ends on Microsoft's ISOs;
    /// UTF-16 (with a byte-order mark) is accepted too.
    public static func availableLanguages(langIni data: Data) -> [String] {
        let text: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16) ?? ""
        } else {
            text = String(decoding: data, as: UTF8.self)
        }
        var inSection = false
        var found: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inSection = line.lowercased() == "[available ui languages]"
                continue
            }
            guard inSection, !line.isEmpty, !line.hasPrefix(";") else { continue }
            let key = line.split(separator: "=", maxSplits: 1).first.map(String.init) ?? line
            if let tag = normalized(key), !found.contains(tag) { found.append(tag) }
        }
        return found
    }

    /// The UI language for unattended setup out of the languages an ISO offers: en-US when it is
    /// among them (what Vitrine always used), otherwise the first; nil when none are known.
    public static func preferred(from available: [String]) -> String? {
        available.contains(fallback) ? fallback : available.first
    }

    /// Windows language ID (`0404` for zh-TW), or nil when macOS doesn't know the tag.
    public static func languageID(_ tag: String) -> String? {
        let id = CFLocaleIdentifier(rawValue: tag.replacingOccurrences(of: "-", with: "_") as CFString)
        let lcid = CFLocaleGetWindowsLocaleCodeFromLocaleIdentifier(id) & 0xFFFF
        return lcid == 0 ? nil : String(format: "%04x", lcid)
    }

    /// Input locales for a UI language: the US keyboard layout under that language first, then the
    /// language's own input (an IME such as zh-TW's Bopomofo as the default would turn typed Latin
    /// text and passwords into composition). Naming the US layout as `<language>:00000409` rather than
    /// en-US keeps en-US out of the user's language list, where it would rank above the UI language.
    public static func inputLocale(forUILanguage ui: String) -> String {
        if ui == fallback { return fallback }
        guard let id = languageID(ui) else { return "\(fallback);\(ui)" }
        return "\(id):00000409;\(ui)"
    }
}
