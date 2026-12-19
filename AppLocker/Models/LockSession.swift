import Foundation

/// An unlock belongs to one process and one foreground visit.
struct ProcessIdentity: Hashable {
    let pid: Int32
    let launchedAt: Date?
}

struct LockSession {
    private var authorizedProcesses: Set<ProcessIdentity> = []
    // Allow the asynchronous unhide/activation to finish before polling for departure.
    private var activatingUntil: [ProcessIdentity: TimeInterval] = [:]
    private var pendingProcess: ProcessIdentity?
    private(set) var requestID: UUID?

    mutating func begin(_ process: ProcessIdentity) -> UUID? {
        guard requestID == nil, !allows(process) else { return nil }
        pendingProcess = process
        let id = UUID()
        requestID = id
        return id
    }

    @discardableResult
    mutating func finish(_ id: UUID, process: ProcessIdentity, success: Bool) -> Bool {
        guard requestID == id, pendingProcess == process else { return false }
        requestID = nil
        pendingProcess = nil
        if success {
            authorizedProcesses.insert(process)
            activatingUntil[process] = ProcessInfo.processInfo.systemUptime + 3
        }
        return true
    }

    func allows(_ process: ProcessIdentity) -> Bool {
        authorizedProcesses.contains(process)
    }

    @discardableResult
    mutating func updateFocus(_ process: ProcessIdentity, active: Bool,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard allows(process) else { return false }
        if active {
            activatingUntil[process] = nil
            return false
        }
        if let deadline = activatingUntil[process], now < deadline { return false }
        revoke(process)
        return true
    }

    mutating func retainAuthorizations(for processes: Set<ProcessIdentity>) {
        authorizedProcesses.formIntersection(processes)
        activatingUntil = activatingUntil.filter { processes.contains($0.key) }
    }

    mutating func revoke(_ process: ProcessIdentity? = nil) {
        if let process {
            authorizedProcesses.remove(process)
            activatingUntil[process] = nil
            guard pendingProcess == process else { return }
        } else {
            authorizedProcesses.removeAll()
            activatingUntil.removeAll()
        }
        pendingProcess = nil
        requestID = nil
    }
}
