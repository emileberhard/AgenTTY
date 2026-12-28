nonisolated enum AgenTTYAutomaticSetupMode: Equatable, Sendable {
    case recommended
    case directOnly

    var command: String {
        switch self {
        case .recommended:
            return "npx -y @agentty-app/pair"
        case .directOnly:
            return "npx -y @agentty-app/pair --direct-only"
        }
    }
}
