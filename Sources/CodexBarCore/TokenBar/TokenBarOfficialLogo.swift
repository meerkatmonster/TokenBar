import Foundation

/// Official brand-kit artwork that Best Dock Energy draws, byte for byte as published, for the providers whose
/// owners' guidelines allow it. Every other provider draws a monogram. Sources, dates and the rules followed are in
/// docs/token-bar.md ("Provider icons").
public enum TokenBarOfficialLogo: String, CaseIterable, Sendable {
    /// OpenAI's Blossom from https://openai.com/brand/ ("OpenAI logos" kit). OpenAI's Codex kit has only the
    /// Blossom-and-wordmark lockup, and the guidelines let the Blossom stand alone where a symbol is needed.
    case openAIBlossom

    public struct File: Equatable, Sendable {
        /// The file name in the kit and in the app's resources, without the extension.
        public let name: String
        public let fileExtension: String
        public let sha256: String
    }

    /// The providers this artwork identifies: OpenAI's own services only. Azure OpenAI is Microsoft's service and keeps
    /// its monogram.
    public static func logo(for provider: UsageProvider) -> TokenBarOfficialLogo? {
        switch provider {
        case .codex, .openai: .openAIBlossom
        default: nil
        }
    }

    /// For light backgrounds. The kit's only colours are black and white; nothing else may be applied.
    public var onLight: File {
        switch self {
        case .openAIBlossom:
            File(
                name: "OAI_OpenAI-Blossom_Black",
                fileExtension: "svg",
                sha256: "75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a")
        }
    }

    /// For dark backgrounds.
    public var onDark: File {
        switch self {
        case .openAIBlossom:
            File(
                name: "OAI_OpenAI-Blossom_White",
                fileExtension: "svg",
                sha256: "01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285")
        }
    }

    /// Every file a Best Dock Energy package may carry; packaging rejects any other logo.
    public static var allFiles: [File] {
        self.allCases.flatMap { [$0.onLight, $0.onDark] }
    }
}
