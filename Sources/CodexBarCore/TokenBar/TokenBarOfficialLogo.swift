import Foundation

/// Official brand-kit artwork that Best Dock Energy draws, byte for byte as published, only to identify its owner's
/// providers. Every other provider draws a monogram. Sources, dates, hashes and the rules followed are in
/// docs/token-bar.md ("Provider icons"); removing a file from `allFiles` brings the monogram back.
public enum TokenBarOfficialLogo: String, CaseIterable, Sendable {
    /// OpenAI's Blossom from https://openai.com/brand/ ("OpenAI logos" kit). OpenAI's Codex kit has only the
    /// Blossom-and-wordmark lockup, and the guidelines let the Blossom stand alone where a symbol is needed.
    case openAIBlossom
    /// Anthropic's Claude symbol (the Spark) from its press kit, https://www.anthropic.com/press-kit
    /// ("Claude logos/3 Claude Spark/SVG/Claude Spark - Clay.svg", saved under a name without spaces). The kit has
    /// it in one colour only, so the same file is drawn on light and dark backgrounds. Anthropic's guidelines ask
    /// for prior approval; the owner chose to ship without it (docs/token-bar.md, "Provider icons").
    case claudeSpark

    public struct File: Equatable, Sendable {
        /// The file name in the app's resources, without the extension.
        public let name: String
        public let fileExtension: String
        public let sha256: String
    }

    /// The providers each artwork identifies: OpenAI's own services, and Anthropic's Claude family. Azure OpenAI is
    /// Microsoft's service and keeps its monogram.
    public static func logo(for provider: UsageProvider) -> TokenBarOfficialLogo? {
        switch provider {
        case .codex, .openai: .openAIBlossom
        case .claude, .claudeplatform: .claudeSpark
        default: nil
        }
    }

    /// For light backgrounds. The kits' only colours are used as published; nothing else may be applied.
    public var onLight: File {
        switch self {
        case .openAIBlossom: Self.blossomBlack
        case .claudeSpark: Self.claudeSparkClay
        }
    }

    /// For dark backgrounds.
    public var onDark: File {
        switch self {
        case .openAIBlossom: Self.blossomWhite
        case .claudeSpark: Self.claudeSparkClay
        }
    }

    // Each file once: packaging reads this list (name, extension, SHA-256) as its allowlist.
    static let blossomBlack = File(
        name: "OAI_OpenAI-Blossom_Black",
        fileExtension: "svg",
        sha256: "75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a")
    static let blossomWhite = File(
        name: "OAI_OpenAI-Blossom_White",
        fileExtension: "svg",
        sha256: "01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285")
    static let claudeSparkClay = File(
        name: "Claude_Spark_Clay",
        fileExtension: "svg",
        sha256: "6d53db4be375e899c937c26cf16684a80d6e869b1928d72b37748bef2560e219")

    /// Every file a Best Dock Energy package may carry; packaging rejects any other logo.
    public static var allFiles: [File] {
        [self.blossomBlack, self.blossomWhite, self.claudeSparkClay]
    }
}
