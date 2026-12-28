import Foundation
import OSLog

nonisolated enum EsmaLog {
    static let app = Logger(subsystem: "dev.tuist.agentty", category: "app")
    static let ghostty = Logger(subsystem: "dev.tuist.agentty", category: "ghostty")
    static let notifications = Logger(subsystem: "dev.tuist.agentty", category: "notifications")
    static let ssh = Logger(subsystem: "dev.tuist.agentty", category: "ssh")
    static let terminal = Logger(subsystem: "dev.tuist.agentty", category: "terminal")
}

nonisolated enum EsmaDiagnostics {
    static func elapsedMilliseconds(
        since startNanoseconds: UInt64,
        nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> UInt64 {
        guard nowNanoseconds >= startNanoseconds else { return 0 }
        return (nowNanoseconds - startNanoseconds) / 1_000_000
    }
}
