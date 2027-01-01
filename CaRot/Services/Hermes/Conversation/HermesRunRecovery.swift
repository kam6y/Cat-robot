import Foundation

/// Only an explicit unknown status means the server has lost the execution owner.
struct HermesUnknownRun: Error {
    let run: HermesRunState
}

/// An ephemeral confirmation is tied to one account, conversation and execution.
struct HermesRunRecovery {
    let id = UUID()
    let connection: HermesConnection
    let epoch: UInt64
    let runID: String
    let sessionID: String?
    var execution: HermesExecution?

    var state: ConversationMemoryState {
        .interrupted(resolutionID: execution == nil ? nil : id)
    }

    init(run: HermesRunState, connection: HermesConnection, epoch: UInt64) {
        self.connection = connection
        self.epoch = epoch
        self.runID = run.runID
        sessionID = run.sessionID
        if let sessionID, HermesIdentifier.isValid(sessionID), run.status == .unknown { execution = run.execution }
    }
}

/// Count from the first transport failure. A slow request can itself take up to 15 seconds.
struct HermesTransportOutage {
    private var since: Date?

    mutating func exhausted(after error: Error, at now: Date) -> Bool {
        guard case HermesClientError.transport = error else { since = nil; return false }
        guard let since else { since = now; return false }
        return now.timeIntervalSince(since) >= 15
    }
}
