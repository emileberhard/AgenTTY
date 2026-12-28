enum SSHLivenessTrigger: String {
    case foreground
    case path
    case swipe
    case select
    case create
    case poll
}

struct SSHLivenessCheck: Equatable {
    enum Outcome: String {
        case inbound
        case confirmed
        case failed
    }

    let outcome: Outcome
    let attempts: Int

    @MainActor
    static func run(
        receivedData: () -> Bool,
        probe: () async -> Bool
    ) async -> Self? {
        var attempts = 0
        while !Task.isCancelled {
            if receivedData() {
                return Self(outcome: .inbound, attempts: attempts)
            }
            guard attempts < 2 else {
                return Self(outcome: .failed, attempts: attempts)
            }
            attempts += 1
            if await probe() {
                return Self(outcome: .confirmed, attempts: attempts)
            }
        }
        return nil
    }
}
