import Foundation

/// An unlock belongs to one process and one foreground visit.
struct ProcessIdentity: Hashable {
    let pid: Int32
    let launchedAt: Date?
}

struct LockSession {
    private var authorizedProcesses: Set<ProcessIdentity> = []
    private var windows: [ProcessIdentity: Set<UInt32>] = [:]
    // Only the initial handoff may wait for activation. A departure event
    // always revokes it immediately, including between two timer ticks.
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

    // A Dock reopen can replace the last window without changing PID or focus.
    // Empty snapshots before the first window appears are normal at launch.
    mutating func observeWindows(_ ids: Set<UInt32>?, for process: ProcessIdentity) {
        guard allows(process), let ids else { return }
        if let previous = windows[process], previous.isDisjoint(with: ids) {
            revoke(process)
        } else if !ids.isEmpty {
            windows[process] = ids
        }
    }

    mutating func leaveForeground(_ process: ProcessIdentity) {
        // Hiding the target for authentication also emits hide/deactivate.
        // That must not cancel the in-flight request.
        if allows(process) { revoke(process) }
    }

    mutating func retainAuthorizations(for processes: Set<ProcessIdentity>) {
        authorizedProcesses.formIntersection(processes)
        windows = windows.filter { processes.contains($0.key) }
        activatingUntil = activatingUntil.filter { processes.contains($0.key) }
    }

    mutating func revoke(_ process: ProcessIdentity? = nil) {
        if let process {
            windows[process] = nil
            authorizedProcesses.remove(process)
            activatingUntil[process] = nil
            guard pendingProcess == process else { return }
        } else {
            windows.removeAll()
            authorizedProcesses.removeAll()
            activatingUntil.removeAll()
        }
        pendingProcess = nil
        requestID = nil
    }
}

/// Only successful authentication may initiate a foreground camera launch.
/// Workspace activation can arrive before the openApplication completion.
struct PhotoBoothLaunch {
    static let bundleID = "com.apple.PhotoBooth"
    let request: UUID
    let url: URL

    func matches(_ token: UUID?, bundleID: String?, url: URL?) -> Bool {
        token == request && bundleID == Self.bundleID && url?.standardizedFileURL == self.url.standardizedFileURL
    }
}

/// Only the first interception of a newly started system Photo Booth can
/// interrupt camera startup. Never restart a resumed app or a menu launch.
struct CameraStartup {
    let monitoringStarted: Date
    private var lastSeen: ProcessIdentity?

    init(monitoringStarted: Date = Date()) {
        self.monitoringStarted = monitoringStarted
    }

    mutating func markRunning(_ process: ProcessIdentity) { lastSeen = process }

    mutating func intercepted(_ process: ProcessIdentity, url: URL?, now: Date = Date()) -> Bool {
        defer { lastSeen = process }
        guard process != lastSeen, let date = process.launchedAt, date >= monitoringStarted,
              url?.standardizedFileURL.path == "/System/Applications/Photo Booth.app" else { return false }
        return (0...3).contains(now.timeIntervalSince(date))
    }
}
