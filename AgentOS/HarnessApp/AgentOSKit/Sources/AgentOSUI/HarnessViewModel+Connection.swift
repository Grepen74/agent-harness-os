import AgentOSCore
import Foundation

extension HarnessViewModel {
    public func connect(_ connection: any HarnessClientConnection, tracker: any HarnessTicketActions) async {
        disconnect()
        state = WorkingState()
        readiness = nil
        await updateConnection(connection, tracker: tracker)
    }

    /// Switches trackers while retaining the same ledger and request handler.
    public func updateConnection(_ connection: any HarnessClientConnection, tracker: any HarnessTicketActions) async {
        self.connection = connection
        ticketActions = tracker
        await refreshConnection()
    }

    public func disconnect() {
        connectionID = UUID()
        connection = nil
        ticketActions = nil
        settings = nil
    }

    public func refreshConnection() async {
        guard let connection else { return }
        let id = connectionID
        let snapshot = await connection.snapshot()
        let currentSettings = await connection.currentSettings()
        guard connectionID == id else { return }
        tickets = snapshot.tickets
        if snapshot.state.asOf >= state.asOf {
            state = snapshot.state
            if let scan = snapshot.state.readiness { readiness = scan }
        }
        settings = currentSettings
    }

    public func setRunning(_ running: Bool) async { await send(.setRunning(running)) }

    public func changeSettings(_ edits: [HarnessSettingEdit]) async { await send(.changeSettings(edits)) }

    @discardableResult
    public func send(_ command: HarnessRequest.Command) async -> Bool {
        guard let connection else {
            reject("The harness isn't connected. Wait for it to finish opening, then try again.")
            return false
        }
        let id = connectionID
        let request = HarnessRequest(version: HarnessRequest.currentVersion, id: UUID(),
                                     command: command, actor: .human(you))
        let reply = await connection.send(request)
        guard connectionID == id else { return false }
        guard reply.id == request.id else {
            reject("The harness replied to a different request. Check its state before trying again.")
            return false
        }
        switch reply.outcome {
        case .rejected(let reason):
            reject(reason)
            return false
        case .result(let result):
            if command == .verifyChain {
                do { chain = try JSONDecoder().decode(ChainReport.self, from: result) }
                catch {
                    reject("Couldn't read the chain report: \(error)")
                    return false
                }
            }
            if case .changeSettings = command {
                let currentSettings = await connection.currentSettings()
                guard connectionID == id else { return false }
                settings = currentSettings
            } else {
                await refreshConnection()
            }
            guard connectionID == id else { return false }
            await refreshLedger(from: connection)
            return true
        }
    }

    func mutateTicket(_ operation: (any HarnessTicketActions) async -> Void) async -> Bool {
        guard let ticketActions else { return false }
        let id = connectionID
        await operation(ticketActions)
        let problems = await ticketActions.takeProblems()
        guard connectionID == id else { return true }
        for problem in problems { recordProblem("Tracker: \(problem)") }
        await refreshConnection()
        return true
    }

    private func recordProblem(_ message: String) {
        activity.insert("⚠️ \(message)", at: 0)
        if activity.count > 300 { activity.removeLast() }
    }

    private func reject(_ reason: String) {
        requestRejection = reason
        recordProblem(reason)
    }
}
