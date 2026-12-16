import Foundation

public enum TokenBarMonogram {
    public static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        guard let first = words.first else { return "?" }
        let letters = words.count == 1 ? String(first.prefix(2)) : String(words.prefix(2).compactMap(\.first))
        return String(letters.uppercased().prefix(2))
    }
}
