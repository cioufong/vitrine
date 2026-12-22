import Foundation

/// A Vitrine version number such as 0.4.2.
public struct ReleaseVersion: Comparable, Hashable, CustomStringConvertible, Sendable {
    public let parts: [Int]

    /// Two to four dot-separated numbers, optionally after a "v" (the release tags); nil for anything
    /// else, e.g. the 3D runtime's tags.
    public init?(_ text: String) {
        let fields = (text.hasPrefix("v") ? String(text.dropFirst()) : text)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(fields.count) else { return nil }
        var parts: [Int] = []
        for f in fields {
            guard (1...6).contains(f.count), f.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(f) else { return nil }
            parts.append(n)
        }
        while parts.count > 2, parts.last == 0 { parts.removeLast() } // 0.5.0 is 0.5
        self.parts = parts
        description = fields.joined(separator: ".")
    }

    public let description: String

    public static func == (a: Self, b: Self) -> Bool { a.parts == b.parts }
    public func hash(into h: inout Hasher) { h.combine(parts) }
    public static func < (a: Self, b: Self) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

/// The latest published release, as GitHub's API describes it.
public struct Release: Equatable, Sendable {
    public static let latestURL = URL(string: "https://api.github.com/repos/cioufong/vitrine/releases/latest")!

    public let version: ReleaseVersion
    /// Markdown.
    public let notes: String

    public init(version: ReleaseVersion, notes: String) {
        self.version = version
        self.notes = notes
    }

    /// Built from the version, not taken from the response.
    public var page: URL { URL(string: "https://github.com/cioufong/vitrine/releases/tag/v\(version)")! }

    public static func parse(_ data: Data) throws -> Release {
        struct Response: Decodable { let tag_name: String; let body: String? }
        let r = try JSONDecoder().decode(Response.self, from: data)
        guard let version = ReleaseVersion(r.tag_name) else {
            throw VitrineError.invalidConfig("the latest release has no version number")
        }
        return Release(version: version, notes: String((r.body ?? "").prefix(20_000)))
    }
}

public enum ReleaseCheck {
    public static let interval: TimeInterval = 24 * 3600

    /// Automatic checks run at most once a day. A date in the future (the clock was changed) counts as due.
    public static func isDue(last: Date?, now: Date = Date()) -> Bool {
        guard let last, last <= now else { return true }
        return now.timeIntervalSince(last) >= interval
    }
}
