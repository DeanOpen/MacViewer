import Foundation

/// Cleans IDs and passwords typed or pasted from chat apps and email, where
/// they arrive with spaces, labels, line breaks and invisible characters.
enum PersonalCredentials {
    private static let invisible: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}", "\u{00AD}"]
    private static let labelWords: Set<String> = [
        "id", "ma", "mã", "uv", "ultraviewer", "ultra", "viewer", "your", "la", "là", "cua", "của",
        "may", "máy", "so", "số", "partner",
    ]

    /// Full-width digits (some input methods) become ASCII; nothing else is kept.
    static func cleanID(_ text: String) -> String {
        String(text.unicodeScalars.compactMap { scalar -> Character? in
            if (0xFF10...0xFF19).contains(scalar.value) { return Character(UnicodeScalar(scalar.value - 0xFF10 + 48)!) }
            return scalar.isASCII && CharacterSet.decimalDigits.contains(scalar) ? Character(scalar) : nil
        })
    }

    /// No whitespace or invisible characters, and no leading "Pass:" / "Mật khẩu:" label.
    static func cleanPassword(_ text: String) -> String {
        var value = String(text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace && !invisible.contains($0) })
        if let range = value.range(of: #"^(?i)(mậtkhẩu|matkhau|password|passwd|pass|pwd|pw|mk)[:=]"#, options: .regularExpression) {
            value.removeSubrange(range)
        }
        return value
    }

    /// The ID and password in a pasted message, when they can be told apart.
    static func parse(_ text: String) -> (id: String?, password: String?) {
        var rest = String(text.precomposedStringWithCanonicalMapping.filter { !invisible.contains($0) })
        rest = String(rest.unicodeScalars.map { scalar -> Character in
            (0xFF10...0xFF19).contains(scalar.value) ? Character(UnicodeScalar(scalar.value - 0xFF10 + 48)!) : Character(scalar)
        })

        var password: String?
        let labeled = #"(?i)(mật\s*khẩu|mat\s*khau|password|passwd|pass|pwd|pw|mk)\s*[:=]?\s*([^\s,;|/]+)"#
        if let match = rest.range(of: labeled, options: .regularExpression),
           let value = rest[match].range(of: #"[^\s,;|/:=]+$"#, options: .regularExpression) {
            password = cleanPassword(String(rest[match][value]))
            rest.removeSubrange(match)
        }

        var id: String?
        for pattern in [#"(?<!\d)\d{1,3}(?:[ \-.]\d{3}){2,3}(?!\d)"#, #"(?<!\d)\d{8,10}(?!\d)"#] {
            if let match = rest.range(of: pattern, options: .regularExpression) {
                let digits = cleanID(String(rest[match]))
                if (8...10).contains(digits.count) {
                    id = digits
                    rest.removeSubrange(match)
                    break
                }
            }
        }

        if password == nil, id != nil {
            // Only an unambiguous single leftover word counts as the password.
            let words = rest.components(separatedBy: CharacterSet(charactersIn: " \t\r\n,;|/-:=()"))
                .filter { !$0.isEmpty && !labelWords.contains($0.lowercased()) }
            if words.count == 1 { password = cleanPassword(words[0]) }
        }
        return (id, password?.isEmpty == true ? nil : password)
    }

    /// `parse` for a password field. A password being typed has no spaces, so
    /// only text with them is read as a message; otherwise a password such as
    /// "a12345678" would be taken for an ID and replace the one entered.
    static func parsePasswordInput(_ text: String) -> (id: String?, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: \.isWhitespace) else { return (nil, nil) }
        return parse(text)
    }

    /// Groups of three from the right, as UltraViewer shows IDs.
    static func grouped(_ id: String) -> String {
        var groups: [String] = []
        var remaining = Substring(id)
        while !remaining.isEmpty {
            groups.insert(String(remaining.suffix(3)), at: 0)
            remaining = remaining.dropLast(3)
        }
        return groups.joined(separator: " ")
    }
}
