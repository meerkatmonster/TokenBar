import Foundation
import Security
import TokenBarPauseKit

// MARK: - Code-signing checks for pausing

/// What a running process's code signature must satisfy to be trusted by the pause allowlist.
enum AgentCodeRequirement: Sendable, Hashable {
    /// Signed with a Developer ID certificate issued to `team`, optionally with this signing identifier.
    case developerID(team: String, identifier: String?)
    /// Apple's own code (for `/usr/bin/login` and the system shells).
    case apple

    /// The code-requirement language form.
    var text: String {
        switch self {
        case let .developerID(team, identifier):
            // The standard Developer ID requirement, pinned to one team.
            var text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
                + "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
                + "certificate leaf[subject.OU] = \"\(team)\""
            if let identifier {
                text = "identifier \"\(identifier)\" and " + text
            }
            return text
        case .apple:
            return "anchor apple"
        }
    }
}

/// Checks running processes against code requirements. Injected so tests never touch the Security framework.
protocol AgentCodeVerifying: Sendable {
    /// True when the running process `identity` is validly signed and satisfies `requirement`.
    func process(_ identity: ProcessIdentity, satisfies requirement: AgentCodeRequirement) -> Bool
}

/// Asks the Security framework about the running process (SecCode), which consults the kernel's view of the
/// process's signature. This never prompts: it reads no Keychain item.
final class SecurityCodeVerifier: AgentCodeVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [CacheKey: Bool] = [:]
    private var requirements: [AgentCodeRequirement: SecRequirement] = [:]

    /// An `exec` keeps the pid and start time but replaces the image, so the executable path is part of the key.
    private struct CacheKey: Hashable {
        var identity: ProcessIdentity
        var path: String
        var requirement: AgentCodeRequirement
    }

    func process(_ identity: ProcessIdentity, satisfies requirement: AgentCodeRequirement) -> Bool {
        guard let path = SystemAgentProcessInspector().executablePath(identity.pid) else { return false }
        let key = CacheKey(identity: identity, path: path, requirement: requirement)
        if let cached = self.lock.withLock({ self.cache[key] }) { return cached }
        let result = self.check(identity, requirement: requirement)
        // Confirm the pid still names the same process and image, so the answer is not about a successor.
        guard KernelProcessTable.process(identity.pid)?.startTime == identity.startTime,
              SystemAgentProcessInspector().executablePath(identity.pid) == path
        else { return false }
        self.lock.withLock {
            if self.cache.count > 4096 { self.cache.removeAll() }
            self.cache[key] = result
        }
        return result
    }

    private func check(_ identity: ProcessIdentity, requirement: AgentCodeRequirement) -> Bool {
        guard identity.pid > 1, let compiled = self.compiled(requirement) else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: identity.pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return false
        }
        return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
    }

    private func compiled(_ requirement: AgentCodeRequirement) -> SecRequirement? {
        self.lock.withLock {
            if let existing = self.requirements[requirement] { return existing }
            var compiled: SecRequirement?
            guard SecRequirementCreateWithString(requirement.text as CFString, [], &compiled) == errSecSuccess,
                  let compiled
            else { return nil }
            self.requirements[requirement] = compiled
            return compiled
        }
    }
}
