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
            String(data: line, encoding: .utf8) ?? String(data: line, encoding: windows) ?? characters(in: Array(line), windows)
        }.joined(separator: "\n")
    }

    /// For a line with something the code page doesn't have, which `String` refuses as a whole: only that is lost.
    private static func characters(in line: [UInt8], _ encoding: String.Encoding) -> String {
        var text = "", i = 0
        while i < line.count {
            // One byte or, in the code pages for Chinese, Japanese and Korean, two.
            if let one = String(data: Data(line[i...i]), encoding: encoding), !one.isEmpty {
                text += one
                i += 1
            } else if i + 1 < line.count, let two = String(data: Data(line[i...i + 1]), encoding: encoding), !two.isEmpty {
                text += two
                i += 2
            } else {
                text += "\u{fffd}"
                // 0x81 to 0xFE begin a character of two bytes.
                i += i + 1 < line.count && (0x81...0xfe).contains(line[i]) && line[i + 1] >= 0x80 ? 2 : 1
            }
        }
        return text
    }
}
