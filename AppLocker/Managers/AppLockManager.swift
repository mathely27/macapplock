import AppKit
import ApplicationServices
import Combine
import LocalAuthentication
import SwiftUI
import os

@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()

    @Published private(set) var protectedApps: [ProtectedApp] = []
    @Published private(set) var isMonitoring = false
    @Published private(set) var hasAccessibilityPermission = false
    @Published var statusMessage: String?

    private let appsKey = "ProtectedApps"
    private var observers: [NSObjectProtocol] = []
    private var screenObservers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var session = LockSession()
    private var context: LAContext?
    private var authenticationID: UUID?
    private var menuRequest: UUID? {
        didSet { if menuRequest == nil { cameraLaunch = nil } }
    }
    private var cameraStartup = CameraStartup()
    private var cameraLaunch: PhotoBoothLaunch?
    private var pendingApp: NSRunningApplication?
    private var windowObservers: [pid_t: AXObserver] = [:]
    private var sessionIsActive = true
    private var requestedAccessibilityPrompt = false
    private let logger = Logger(subsystem: "com.applock.AppLocker", category: "Protection")

    private init() {
        if let data = UserDefaults.standard.data(forKey: appsKey),
           let saved = try? JSONDecoder().decode([ProtectedApp].self, from: data) {
            var seen = Set<String>()
            protectedApps = saved.filter {
                $0.bundleIdentifier != Bundle.main.bundleIdentifier && seen.insert($0.bundleIdentifier).inserted
            }
        }
        // Never enter workspace/TCC callbacks inside static singleton creation.
        // Missing permission can request a dashboard, whose ContentView accesses
        // shared again. Defer until initialization and app launch have completed.
        DispatchQueue.main.async { [weak self] in self?.startMonitoring() }
    }

    var isPresentingLock: Bool { pendingApp != nil || menuRequest != nil }

    private func identity(_ app: NSRunningApplication) -> ProcessIdentity {
        ProcessIdentity(pid: app.processIdentifier, launchedAt: app.launchDate)
    }

    private func isProtected(_ app: NSRunningApplication) -> Bool {
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }
        return protectedApps.contains { $0.bundleIdentifier == app.bundleIdentifier && $0.isEnabled }
    }

    func checkAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        if hasAccessibilityPermission != trusted {
            hasAccessibilityPermission = trusted
        }
    }

    func requestAccessibilityPermission() {
        checkAccessibilityPermission()
        guard !hasAccessibilityPermission else { return }

        if !requestedAccessibilityPrompt {
            requestedAccessibilityPrompt = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }

        let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        if let settings, NSWorkspace.shared.open(settings) { return }
        statusMessage = "Open System Settings → Privacy & Security → Accessibility and enable AppLocker."
    }

    private func saveApps() {
        do { UserDefaults.standard.set(try JSONEncoder().encode(protectedApps), forKey: appsKey) }
        catch { statusMessage = "Could not save your protected apps: \(error.localizedDescription)" }
    }

    func addApp(_ app: ProtectedApp) {
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier,
              !protectedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
        protectedApps.append(app)
        saveApps()
        scan()
    }

    func removeApp(id: UUID) {
        guard let app = protectedApps.first(where: { $0.id == id }) else { return }
        authenticate(reason: "Remove protection from \(app.name)") { [weak self] success in
            guard let self, success else { return }
            self.protectedApps.removeAll { $0.id == id }
            self.saveApps()
            self.protectionChanged(for: app.bundleIdentifier)
        }
    }

    func toggleApp(id: UUID) {
        guard let app = protectedApps.first(where: { $0.id == id }) else { return }
        let change: (Bool) -> Void = { [weak self] success in
            guard let self, success,
                  let index = self.protectedApps.firstIndex(where: { $0.id == id }) else { return }
            self.protectedApps[index].isEnabled = !app.isEnabled
            self.saveApps()
            self.protectionChanged(for: app.bundleIdentifier)
        }
        if app.isEnabled { authenticate(reason: "Disable protection for \(app.name)", completion: change) }
        else { change(true) }
    }

    private func protectionChanged(for bundleIdentifier: String) {
        if pendingApp?.bundleIdentifier == bundleIdentifier {
            cancelPendingAuthentication()
        }
        scan()
    }

    var hasActiveProtection: Bool { protectedApps.contains { $0.isEnabled } }

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    // Hide immediately. AX registration can block while an app launches.
                    if app.isActive && !app.isHidden {
                        self?.intercept(app, explicitOpen: true)
                    } else if self?.pendingApp == app && !app.isHidden {
                        app.hide()
                    }
                    self?.watchWindows(of: app)
                }
            })
        }
        for name in [NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didHideApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          self.isProtected(app), self.session.allows(self.identity(app)) else { return }
                    self.session.leaveForeground(self.identity(app))
                    if app.isActive && !app.isHidden {
                        // A fast reopen may already be frontmost when this event arrives.
                        self.intercept(app, explicitOpen: true)
                    } else if !app.isHidden {
                        app.hide()
                    }
                }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let process = self.identity(app)
                if self.pendingApp.map({ self.identity($0) }) == process { self.cancelPendingAuthentication() }
                self.session.revoke(process)
                self.removeWindowObserver(app.processIdentifier)
            }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sessionIsActive = false
                    self?.cancelPendingAuthentication()
                    self?.session.revoke()
                }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sessionIsActive = true
                    self?.session.revoke()
                    self?.scan()
                }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        screenObservers.append(distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionIsActive = false
                self?.cancelPendingAuthentication()
                self?.session.revoke()
            }
        })
        screenObservers.append(distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionIsActive = true
                self?.session.revoke()
                self?.scan()
            }
        })
        timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
        RunLoop.main.add(timer!, forMode: .common)
        scan()
    }

    func stopMonitoring() {
        isMonitoring = false
        cancelPendingAuthentication()
        session.revoke()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        screenObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        screenObservers.removeAll()
        timer?.invalidate()
        timer = nil
        for pid in Array(windowObservers.keys) { removeWindowObserver(pid) }
    }

    private func scan() {
        guard isMonitoring, sessionIsActive else { return }
        checkAccessibilityPermission()
        let apps = NSWorkspace.shared.runningApplications.filter { isProtected($0) && !$0.isTerminated }
        let pids = Set(apps.map(\.processIdentifier))
        for pid in Array(windowObservers.keys) where !pids.contains(pid) { removeWindowObserver(pid) }
        for app in apps { watchWindows(of: app) }

        session.retainAuthorizations(for: Set(apps.map(identity)))
        if let pendingApp, pendingApp.isTerminated || !isProtected(pendingApp) {
            cancelPendingAuthentication()
        }
        for app in apps {
            if session.updateFocus(identity(app), active: app.isActive && !app.isHidden) {
                app.hide()
            }
        }
        // Background launches stay locked without stealing focus or killing unsaved work.
        if let front = NSWorkspace.shared.frontmostApplication { intercept(front) }
    }

    private func intercept(_ app: NSRunningApplication, explicitOpen: Bool = false) {
        guard isMonitoring, sessionIsActive, app.isActive, !app.isHidden, !app.isTerminated, isProtected(app) else { return }
        let process = identity(app)
        if let pendingApp, pendingApp.isTerminated {
            cancelPendingAuthentication()
        }
        if cameraLaunch?.matches(menuRequest, bundleID: app.bundleIdentifier, url: app.bundleURL) == true {
            finishCameraLaunch(app)
            return
        }
        if session.allows(process) {
            session.updateFocus(process, active: true)
            let ids = visibleWindowIDs(of: app)
            session.observeWindows(ids, for: process)
            guard !session.allows(process), ids?.isEmpty == false else { return }
        } else if !explicitOpen && !WindowVisibility.shouldIntercept(explicitOpen: false,
            accessibilityWindowCount: usableWindows(of: app)?.count,
            visibleWindowCount: visibleWindowIDs(of: app)?.count) { return }
        // Keep every protected app hidden while an authentication is pending.
        if isPresentingLock || authenticationID != nil {
            app.hide()
            return
        }
        // NSRunningApplication.hide and LocalAuthentication do not depend on AX.
        guard let request = session.begin(process) else { return }
        logger.notice("Presenting lock for \(app.bundleIdentifier ?? "unknown", privacy: .public)")
        let coldCamera = app.bundleIdentifier == PhotoBoothLaunch.bundleID
            && cameraStartup.intercepted(process, url: app.bundleURL)
        pendingApp = app
        app.hide()
        preparePrompt(request, target: app) { [weak self] in
            self?.unlock(app, request: request, process: process, coldCamera: coldCamera)
        }
    }

    private func preparePrompt(_ request: UUID, target: NSRunningApplication?, present: @escaping () -> Void) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // A windowless AppLocker may never report isActive. Let macOS present
        // authentication on the next main-loop turn regardless of focus.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session.requestID == request || self.menuRequest == request else { return }
            guard self.isMonitoring, self.sessionIsActive,
                  target.map({ !$0.isTerminated && self.isProtected($0) && self.pendingApp == $0 }) ?? true else {
                self.cancelPendingAuthentication()
                return
            }
            present()
        }
    }

    // The authentication UI can take focus while a launching app creates more
    // windows. Keep checking that specific process even when it isn't frontmost.
    private func keepHidden(_ app: NSRunningApplication, request: UUID) {
        guard session.requestID == request, pendingApp == app, !app.isTerminated else { return }
        if !app.isHidden || (visibleWindowIDs(of: app)?.count ?? 0) > 0 { app.hide() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.keepHidden(app, request: request)
        }
    }

    private func unlock(_ app: NSRunningApplication, request: UUID, process: ProcessIdentity, coldCamera: Bool) {
        guard authenticationID == nil, session.requestID == request,
              pendingApp.map({ identity($0) }) == process else { return }
        logger.notice("Starting authentication for \(app.bundleIdentifier ?? "unknown", privacy: .public)")
        authenticate(reason: "Unlock \(app.localizedName ?? "protected app")") { [weak self, weak app] success in
            guard let self, let app, self.session.requestID == request else { return }
            let accepted = success && self.isMonitoring && self.sessionIsActive && !app.isTerminated && self.isProtected(app)
            self.logger.notice("Authentication completed accepted=\(accepted)")
            if !accepted {
                // Leave the app locked. Clicking it again starts a fresh prompt.
                self.cancelPendingAuthentication()
                return
            }
            guard self.session.finish(request, process: process, success: true) else { return }
            self.pendingApp = nil
            // Only restart a new instance we hid during its first launch.
            // Never force quit, and never terminate on cancellation.
            if coldCamera, app.isHidden, !app.isActive, self.identity(app) == process,
               let url = app.bundleURL,
               let item = self.protectedApps.first(where: { $0.bundleIdentifier == PhotoBoothLaunch.bundleID && $0.isEnabled }) {
                self.session.revoke(process)
                self.menuRequest = request
                let requested = app.terminate()
                self.waitForCameraExit(app, item: item, url: url, token: request, retries: requested ? 60 : 0)
                return
            }
            self.reveal(app, process: process)
        }
        // Start the native prompt before doing any WindowServer queries.
        keepHidden(app, request: request)
    }

    private func reveal(_ app: NSRunningApplication, process: ProcessIdentity) {
        if app.bundleIdentifier == PhotoBoothLaunch.bundleID {
            // A hidden Photo Booth may still be initializing its camera. Send one
            // normal reopen event instead of unhide + activate during launch.
            reopenCamera(app, process: process, retries: 30)
            return
        }
        let hasExistingWindow = self.applicationWindows(of: app)?.isEmpty == false
        app.unhide()
        if hasExistingWindow, app.activate(options: [.activateIgnoringOtherApps]) {
            (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded()
            return
        }
        reopen(app, process: process)
    }

    private func reopenCamera(_ app: NSRunningApplication, process: ProcessIdentity, retries: Int) {
        guard isMonitoring, sessionIsActive, !app.isTerminated, identity(app) == process,
              isProtected(app), session.allows(process) else {
            (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded()
            return
        }
        if !app.isFinishedLaunching && retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.reopenCamera(app, process: process, retries: retries - 1)
            }
            return
        }
        reopen(app, process: process)
    }

    private func reopen(_ app: NSRunningApplication, process: ProcessIdentity) {
        // activate() can return false during an asynchronous handoff.
        // Reopen the existing process through Launch Services instead.
        if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] opened, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    defer { (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded() }
                    guard self.isProtected(app), self.session.allows(process) else { return }
                    if let error {
                        self.session.revoke(process)
                        app.hide()
                        self.statusMessage = "Could not open \(app.localizedName ?? "the app"): \(error.localizedDescription)"
                    } else if let opened, self.identity(opened) != process {
                        self.session.revoke(process)
                        self.intercept(opened, explicitOpen: true)
                    }
                }
            }
        } else {
            _ = app.activate(options: [.activateIgnoringOtherApps])
            (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded()
        }
    }

    private func waitForCameraExit(_ app: NSRunningApplication, item: ProtectedApp, url: URL,
                                   token: UUID, retries: Int) {
        guard menuRequest == token else { return }
        guard isMonitoring, sessionIsActive, protectedApps.contains(item) else {
            cancelPendingAuthentication()
            return
        }
        if app.isTerminated {
            // Start in the foreground exactly like Unlock & Open. A separate
            // user launch during shutdown must authenticate for itself.
            guard NSRunningApplication.runningApplications(withBundleIdentifier: item.bundleIdentifier)
                .allSatisfy({ $0.isTerminated }) else {
                cancelPendingAuthentication()
                scan()
                return
            }
            openAuthenticated(item, url: url, token: token)
        } else if retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.waitForCameraExit(app, item: item, url: url, token: token, retries: retries - 1)
            }
        } else {
            // Respect a refused quit. Restore only the verified original process.
            let process = identity(app)
            menuRequest = nil
            guard let request = session.begin(process),
                  session.finish(request, process: process, success: true) else { return }
            reveal(app, process: process)
        }
    }

    private func finishCameraLaunch(_ app: NSRunningApplication) {
        guard cameraLaunch?.matches(menuRequest, bundleID: app.bundleIdentifier, url: app.bundleURL) == true,
              isMonitoring, sessionIsActive, !app.isTerminated, isProtected(app) else {
            cancelPendingAuthentication()
            return
        }
        menuRequest = nil
        let process = identity(app)
        cameraStartup.markRunning(process)
        if !session.allows(process), let request = session.begin(process) {
            session.finish(request, process: process, success: true)
        }
        (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded()
    }

    // This path authenticates before launching, so even the first frame of a
    // cold launch cannot precede the password prompt.
    func openFromMenu(_ item: ProtectedApp) {
        guard isMonitoring, sessionIsActive, !isPresentingLock, authenticationID == nil,
              protectedApps.contains(item), item.isEnabled,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: item.bundleIdentifier) else { return }
        let token = UUID()
        menuRequest = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 65) { [weak self] in
            if self?.menuRequest == token { self?.cancelPendingAuthentication() }
        }
        preparePrompt(token, target: nil) { [weak self] in
            self?.authenticate(reason: "Unlock \(item.name)") { [weak self] success in
                guard let self, self.menuRequest == token else { return }
                guard success, self.protectedApps.contains(item) else {
                    self.cancelPendingAuthentication()
                    return
                }
                self.openAuthenticated(item, url: url, token: token)
            }
        }
    }

    private func openAuthenticated(_ item: ProtectedApp, url: URL, token: UUID) {
        guard menuRequest == token, isMonitoring, sessionIsActive, protectedApps.contains(item) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.menuRequest == token { self?.cancelPendingAuthentication() }
        }
        let config = NSWorkspace.OpenConfiguration()
        let camera = item.bundleIdentifier == PhotoBoothLaunch.bundleID
        if camera {
            self.cameraLaunch = PhotoBoothLaunch(request: token, url: url)
        }
        config.activates = camera
        config.hides = !camera
        config.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self, self.menuRequest == token else { return }
                guard error == nil, let app, !app.isTerminated, self.sessionIsActive,
                      app.bundleIdentifier == item.bundleIdentifier, self.isProtected(app) else {
                    self.cancelPendingAuthentication()
                    return
                }
                if camera {
                    self.finishCameraLaunch(app)
                    return
                }
                let process = self.identity(app)
                self.menuRequest = nil
                self.session.revoke(process)
                guard let request = self.session.begin(process),
                      self.session.finish(request, process: process, success: true) else { return }
                self.reveal(app, process: process)
            }
        }
    }

    // A fresh context is created for every request. No grace period and no cached Touch ID.
    func authenticate(reason: String, completion: @escaping (Bool) -> Void) {
        guard authenticationID == nil else {
            statusMessage = "Finish the current authentication first."
            completion(false)
            return
        }
        let id = UUID()
        authenticationID = id
        let context = LAContext()
        self.context = context
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.authenticationID == id else { return }
            self.authenticationID = nil
            self.context?.invalidate()
            self.context = nil
            completion(false)
        }
        context.localizedCancelTitle = "Cancel"
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            self.context = nil
            authenticationID = nil
            statusMessage = error?.localizedDescription ?? "Mac authentication is unavailable. Protection remains locked."
            completion(false)
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] success, _ in
            DispatchQueue.main.async {
                guard let self, self.authenticationID == id else { return }
                self.context = nil
                self.authenticationID = nil
                completion(success)
            }
        }
    }

    private func cancelPendingAuthentication() {
        menuRequest = nil
        authenticationID = nil
        context?.invalidate()
        context = nil
        if let pendingApp {
            if isProtected(pendingApp) { pendingApp.hide() }
            session.revoke()
        }
        pendingApp = nil
        (NSApp.delegate as? AppDelegate)?.restoreBackgroundModeIfNeeded()
    }

    // MARK: Window lifecycle (Dock reopen can use the same PID without a new activation)
    private func visibleWindowIDs(of app: NSRunningApplication) -> Set<CGWindowID>? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return Set(windows.compactMap { info -> CGWindowID? in
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == app.processIdentifier,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double, width >= 64,
                  let height = bounds["Height"] as? Double, height >= 64,
                  let id = info[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return id
        })
    }

    private func applicationWindows(of app: NSRunningApplication) -> [AXUIElement]? {
        guard hasAccessibilityPermission else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows
    }

    private func usableWindows(of app: NSRunningApplication) -> [AXUIElement]? {
        applicationWindows(of: app)?.filter { window in
            var minimized: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized)
            return (minimized as? Bool) != true
        }
    }

    private func watchWindows(of app: NSRunningApplication) {
        guard hasAccessibilityPermission, isProtected(app), !app.isTerminated else { return }
        let pid = app.processIdentifier
        guard windowObservers[pid] == nil else { return }
        var observer: AXObserver?
        let result = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            let manager = Unmanaged<AppLockManager>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async { manager.scan() }
        }, &observer)
        guard result == .success, let observer else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.1)
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXWindowCreatedNotification, kAXApplicationActivatedNotification] {
            AXObserverAddNotification(observer, element, notification as CFString, pointer)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        windowObservers[pid] = observer
    }

    private func removeWindowObserver(_ pid: pid_t) {
        if let observer = windowObservers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }
}
