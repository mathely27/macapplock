import XCTest
@testable import AppLockerCore

final class LockSessionTests: XCTestCase {
    let whatsapp = ProcessIdentity(pid: 101, launchedAt: Date(timeIntervalSince1970: 1))
    let other = ProcessIdentity(pid: 202, launchedAt: Date(timeIntervalSince1970: 2))

    func testQuittingRequiresFreshAuthenticationOnRelaunch() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        XCTAssertTrue(session.finish(request, process: whatsapp, success: true))
        XCTAssertTrue(session.allows(whatsapp))
        session.revoke(whatsapp)
        XCTAssertFalse(session.allows(whatsapp))
        let relaunched = ProcessIdentity(pid: 303, launchedAt: Date(timeIntervalSince1970: 3))
        XCTAssertFalse(session.allows(relaunched))
        XCTAssertNotNil(session.begin(relaunched))
    }

    func testCancelingAnotherPromptDoesNotRevokeUnrelatedProcess() {
        var session = LockSession()
        let first = session.begin(whatsapp)!
        XCTAssertTrue(session.finish(first, process: whatsapp, success: true))
        let second = session.begin(other)!
        XCTAssertTrue(session.allows(whatsapp))
        XCTAssertTrue(session.finish(second, process: other, success: false))
        XCTAssertTrue(session.allows(whatsapp))
        let retry = session.begin(other)!
        XCTAssertTrue(session.finish(retry, process: other, success: true))
        session.retainAuthorizations(for: [other])
        XCTAssertFalse(session.allows(whatsapp))
        XCTAssertTrue(session.allows(other))
    }

    func testDuplicateNotificationsDoNotCreateConcurrentPrompts() {
        var session = LockSession()
        XCTAssertNotNil(session.begin(whatsapp))
        XCTAssertNil(session.begin(whatsapp))
        XCTAssertNil(session.begin(other))
        XCTAssertFalse(session.allows(other))
    }

    func testCancellationDoesNotUnlockAndAllowsRetry() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        XCTAssertTrue(session.finish(request, process: whatsapp, success: false))
        XCTAssertFalse(session.allows(whatsapp))
        XCTAssertNotNil(session.begin(whatsapp))
    }

    func testStaleSuccessAfterSleepOrTerminationCannotUnlock() {
        var session = LockSession()
        let stale = session.begin(whatsapp)!
        session.revoke()
        let fresh = session.begin(whatsapp)!
        XCTAssertFalse(session.finish(stale, process: whatsapp, success: true))
        XCTAssertFalse(session.allows(whatsapp))
        XCTAssertTrue(session.finish(fresh, process: whatsapp, success: true))
    }

    func testReusedPIDDoesNotInheritAnUnlock() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        let replacement = ProcessIdentity(pid: whatsapp.pid, launchedAt: Date(timeIntervalSince1970: 99))
        XCTAssertFalse(session.allows(replacement))
        session.revoke(other) // late termination from an unrelated process
        XCTAssertTrue(session.allows(whatsapp))
    }

    func testSuccessIsBoundToTheRequestedProcess() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        XCTAssertFalse(session.finish(request, process: other, success: true))
        XCTAssertFalse(session.allows(other))
        XCTAssertFalse(session.allows(whatsapp))
    }

    func testSwitchAwayRelocksEvenWhenWhatsAppKeepsRunning() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        XCTAssertFalse(session.updateFocus(whatsapp, active: false, now: 0))
        XCTAssertFalse(session.updateFocus(whatsapp, active: true))
        XCTAssertTrue(session.updateFocus(whatsapp, active: false))
        XCTAssertNotNil(session.begin(whatsapp))
    }

    func testFailedActivationExpiresWithoutGrantingPermanentAccess() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        XCTAssertTrue(session.updateFocus(whatsapp, active: false, now: .infinity))
        XCTAssertFalse(session.allows(whatsapp))
    }

    func testImmediateHideOrDeactivateBeforeFirstPollRequiresNewRequest() {
        var session = LockSession()
        for _ in 0..<1000 {
            let request = session.begin(whatsapp)!
            session.leaveForeground(whatsapp) // AppLocker hides it for the prompt
            XCTAssertTrue(session.finish(request, process: whatsapp, success: true))
            session.leaveForeground(whatsapp)
            XCTAssertFalse(session.allows(whatsapp))
        }
    }

    func testLastWindowClosesThenSameWindowReopensWithoutFocusChange() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        session.observeWindows([], for: whatsapp)
        session.observeWindows([12], for: whatsapp)
        session.observeWindows(nil, for: whatsapp)
        XCTAssertTrue(session.allows(whatsapp))
        session.observeWindows([], for: whatsapp)
        session.observeWindows([12], for: whatsapp)
        XCTAssertNotNil(session.begin(whatsapp))
    }

    func testReplacementBetweenPollsRequiresPromptButExtraWindowDoesNot() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        session.observeWindows([1], for: whatsapp)
        session.observeWindows([1, 2], for: whatsapp)
        session.observeWindows([2], for: whatsapp)
        XCTAssertTrue(session.allows(whatsapp))
        session.observeWindows([3], for: whatsapp)
        XCTAssertNotNil(session.begin(whatsapp))
    }

    func testRelaunchBeforeOldTerminationNotification() {
        var session = LockSession()
        let request = session.begin(whatsapp)!
        session.finish(request, process: whatsapp, success: true)
        let fresh = session.begin(other)!
        session.revoke(whatsapp)
        XCTAssertTrue(session.finish(fresh, process: other, success: true))
    }
}

final class PhotoBoothLaunchTests: XCTestCase {
    let token = UUID()
    let url = URL(fileURLWithPath: "/System/Applications/Photo Booth.app")
    func testOnlyAuthenticatedPhotoBoothMatches() {
        let launch = PhotoBoothLaunch(request: token, url: url)
        XCTAssertTrue(launch.matches(token, bundleID: "com.apple.PhotoBooth", url: url))
        XCTAssertFalse(launch.matches(token, bundleID: "net.whatsapp.WhatsApp", url: url))
        XCTAssertFalse(launch.matches(token, bundleID: "com.apple.PhotoBooth", url: URL(fileURLWithPath: "/tmp/Other.app")))
    }
    func testCancelledOrReplacedRequestCannotAuthorizeCamera() {
        let launch = PhotoBoothLaunch(request: token, url: url)
        XCTAssertFalse(launch.matches(nil, bundleID: "com.apple.PhotoBooth", url: url))
        XCTAssertFalse(launch.matches(UUID(), bundleID: "com.apple.PhotoBooth", url: url))
    }
}

final class CameraResumeTests: XCTestCase {
    func testResumeDoesNotReopenAnAlreadyVisibleCamera() {
        XCTAssertEqual(CameraResume.action(authorized: true, active: false, hidden: true), .activate)
        XCTAssertEqual(CameraResume.action(authorized: true, active: true, hidden: false), .none)
        XCTAssertEqual(CameraResume.action(authorized: true, active: false, hidden: false, attempted: true), .none)
        XCTAssertEqual(CameraResume.action(authorized: true, active: false, hidden: true, attempted: true), .restoreHidden)
    }

    func testRevokedAuthorizationCannotRestoreCamera() {
        for attempted in [false, true] {
            XCTAssertEqual(CameraResume.action(authorized: false, active: false, hidden: true, attempted: attempted), .none)
        }
    }
}
