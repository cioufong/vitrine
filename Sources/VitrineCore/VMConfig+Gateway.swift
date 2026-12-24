import Foundation

public extension VMConfig.NetworkConfig {
    /// `gateway` mode: where the VM's own gateway (`vitrine-gateway`, docs/networking.md) lets it connect.
    struct Gateway: Codable, Equatable, Sendable {
        /// A route this Vitrine doesn't know fails to decode, like an unknown mode: it must not become a wider one.
        public enum Route: String, Codable, Sendable, CaseIterable {
            /// Nowhere.
            case offline
            /// Only to the sites in `allow`.
            case allowlist
        }
        public var route: Route
        /// "example.com" is that name, "*.example.com" every name below it.
        public var allow: [String]?

        public init(route: Route, allow: [String]? = nil) {
            self.route = route
            self.allow = allow
        }

        public static let maxSites = 1000

        /// Sites separated by commas, spaces or line breaks, in the form `allow` keeps.
        public static func sites(in text: String) -> [String] {
            var seen = Set<String>()
            return text.split { $0 == "," || $0.isWhitespace }.map(canonical).filter { seen.insert($0).inserted }
        }

        static func canonical(_ site: Substring) -> String {
            let s = site.lowercased()
            return s.hasSuffix(".") ? String(s.dropLast()) : s
        }

        /// The gateway checks the same (gateway/internal/gw/policy.go), and has the last word.
        public static func isSite(_ site: String) -> Bool {
            let name = site.hasPrefix("*.") ? String(site.dropFirst(2)) : site
            guard (1...253).contains(name.utf8.count) else { return false }
            let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
            let dash = UInt8(ascii: "-")
            let isRight = labels.allSatisfy { label in
                (1...63).contains(label.count) && label.first != dash && label.last != dash && label.allSatisfy {
                    (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == dash || $0 == UInt8(ascii: "_")
                }
            }
            // An address isn't a name: nothing would ever be looked up for it.
            return isRight && labels.last?.allSatisfy { (0x30...0x39).contains($0) } == false
        }

        func validate() throws {
            let sites = allow ?? []
            switch route {
            case .offline:
                guard sites.isEmpty else { throw VitrineError.invalidConfig("an offline VM can't have allowed sites") }
            case .allowlist:
                guard !sites.isEmpty else { throw VitrineError.invalidConfig("name at least one site the VM may reach, or choose Offline") }
                guard sites.count <= Self.maxSites else { throw VitrineError.invalidConfig("more than \(Self.maxSites) allowed sites") }
                if let bad = sites.first(where: { !Self.isSite($0) }) {
                    throw VitrineError.invalidConfig("“\(bad.prefix(100))” is not a site's name; write example.com, or *.example.com for the names below it")
                }
            }
        }
    }
}
