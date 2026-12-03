import CryptoKit
import Foundation
import Security

// MARK: - The app's own signature

/// The signing identity macOS binds this app's privacy grants to. A grant made for one identity does not match a
/// build signed with another, so a change here explains a lost Accessibility grant, and is the reason to ask again.
struct DockSignatureFingerprint: Equatable, Sendable {
    /// The Team ID, when Apple issued the signing certificate.
    var teamID: String?
    /// SHA-256 of the signing (leaf) certificate, in hex.
    var leafSHA256: String?
    /// The code directory hash, kept only for a signature without a certificate (ad-hoc), which macOS treats as a
    /// new app whenever the code changes.
    var codeHash: String?

    init?(teamID: String? = nil, leafSHA256: String? = nil, codeHash: String? = nil) {
        self.teamID = teamID.flatMap { $0.isEmpty ? nil : $0 }
        self.leafSHA256 = leafSHA256.flatMap { $0.isEmpty ? nil : $0 }
        self.codeHash = codeHash.flatMap { $0.isEmpty ? nil : $0 }
        guard self.teamID != nil || self.leafSHA256 != nil || self.codeHash != nil else { return nil }
    }

    private enum Field: String, CaseIterable {
        case team, leaf, cdhash
    }

    private var fields: [(Field, String)] {
        Field.allCases.compactMap { field in
            let value = switch field {
            case .team: self.teamID
            case .leaf: self.leafSHA256
            case .cdhash: self.codeHash
            }
            return value.map { (field, $0) }
        }
    }

    /// The form kept in user defaults: `team=… leaf=…`.
    var storageValue: String {
        self.fields.map { "\($0.0.rawValue)=\($0.1)" }.joined(separator: " ")
    }

    init?(storageValue: String) {
        var values: [Field: String] = [:]
        for part in storageValue.split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2, let field = Field(rawValue: pair[0]) else { return nil }
            values[field] = pair[1]
        }
        self.init(teamID: values[.team], leafSHA256: values[.leaf], codeHash: values[.cdhash])
    }

    /// For the log: short prefixes of the team and hashes, never a certificate's name.
    var logDescription: String {
        self.fields.map { field, value in "\(field.rawValue) \(value.prefix(field == .team ? 4 : 8))…" }
            .joined(separator: ", ")
    }

    // MARK: Reading

    /// This running app's signature, or nil when it cannot be read. Reads the code signature only (`SecCode`):
    /// no Keychain item and no prompt.
    static func current() -> DockSignatureFingerprint? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return self.read(staticCode)
    }

    /// The signature of the code at `url`.
    static func read(at url: URL) -> DockSignatureFingerprint? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        return self.read(staticCode)
    }

    private static func read(_ staticCode: SecStaticCode) -> DockSignatureFingerprint? {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let info = information as? [String: Any]
        else { return nil }
        // The certificates come from the signature itself, leaf first.
        let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        return DockSignatureFingerprint(
            teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
            leafSHA256: leaf.map { self.hex(SHA256.hash(data: SecCertificateCopyData($0) as Data)) },
            codeHash: leaf == nil ? (info[kSecCodeInfoUnique as String] as? Data).map { self.hex($0) } : nil)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
