import Foundation

/// What a command in a guest printed, as text.
public enum GuestText {
    /// Lines that aren't UTF-8 are read in the Windows code page that `codePage` returns, which is only called if there are any.
    public static func decode(_ data: Data, codePage: () -> UInt32?) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard let page = codePage() else { return String(decoding: data, as: UTF8.self) }
        let encoding = CFStringConvertWindowsCodepageToEncoding(page)
        guard encoding != kCFStringEncodingInvalidId else { return String(decoding: data, as: UTF8.self) }
        let windows = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
        return data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { line in
            String(data: line, encoding: .utf8) ?? String(data: line, encoding: windows) ?? String(decoding: line, as: UTF8.self)
        }.joined(separator: "\n")
    }
}
