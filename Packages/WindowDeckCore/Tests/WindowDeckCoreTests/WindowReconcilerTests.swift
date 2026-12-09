import CoreGraphics
import Testing
@testable import WindowDeckCore

@Suite("WindowReconciler")
struct WindowReconcilerTests {
    private func makeWindow(
        id: CGWindowID,
        pid: pid_t = 100,
        isMinimized: Bool = false,
        isOnCurrentSpace: Bool = true,
        capabilities: WindowCapabilities = .all
    ) -> WindowInfo {
        WindowInfo(
            id: id,
            pid: pid,
            title: "Win \(id)",
            frame: CGRect(x: 0, y: 0, width: 480, height: 452),
            isMinimized: isMinimized,
            isOnCurrentSpace: isOnCurrentSpace,
            capabilities: capabilities
        )
    }

    @Test func dropsVanishedWindowsForUnresponsiveApp() {
        let windows = [makeWindow(id: 1), makeWindow(id: 2)]
        let sys: [CGWindowID: SystemWindowState] = [
            1: SystemWindowState(id: 1, pid: 100, isOnscreen: true, spaceIDs: [5]),
        ]
        let result = WindowReconciler.reconcile(
            windows: windows,
            pid: 100,
            isHidden: false,
            isUnresponsive: true,
            systemWindows: sys,
            currentSpaces: [5]
        )
        #expect(result.keepIDs == [1])
        #expect(!result.needsAXRefresh)
    }

    @Test func dropsOrderedOutUnresponsiveWindowOnCurrentSpace() {
        let windows = [makeWindow(id: 121746)]
        let sys: [CGWindowID: SystemWindowState] = [
            121746: SystemWindowState(id: 121746, pid: 100, isOnscreen: false, spaceIDs: [5]),
        ]
        let result = WindowReconciler.reconcile(
            windows: windows,
            pid: 100,
            isHidden: false,
            isUnresponsive: true,
            systemWindows: sys,
            currentSpaces: [5]
        )
        #expect(result.keepIDs.isEmpty)
    }

    @Test func keepsMinimizedHiddenAndOtherSpaceUnresponsiveWindows() {
        let minimized = makeWindow(id: 1, isMinimized: true)
        let otherSpace = makeWindow(id: 2, isOnCurrentSpace: false)
        let sys: [CGWindowID: SystemWindowState] = [
            1: SystemWindowState(id: 1, pid: 100, isOnscreen: false, spaceIDs: [5]),
            2: SystemWindowState(id: 2, pid: 100, isOnscreen: false, spaceIDs: [99]),
        ]
        let result = WindowReconciler.reconcile(
            windows: [minimized, otherSpace],
            pid: 100,
            isHidden: false,
            isUnresponsive: true,
            systemWindows: sys,
            currentSpaces: [5]
        )
        #expect(result.keepIDs == [1, 2])

        let hiddenAppWindow = makeWindow(id: 3)
        let hiddenResult = WindowReconciler.reconcile(
            windows: [hiddenAppWindow],
            pid: 100,
            isHidden: true,
            isUnresponsive: true,
            systemWindows: [3: SystemWindowState(id: 3, pid: 100, isOnscreen: false, spaceIDs: [5])],
            currentSpaces: [5]
        )
        #expect(hiddenResult.keepIDs == [3])
    }

    @Test func flagsResponsiveAppForAXRefreshWhenWindowMissingFromSystemList() {
        let windows = [makeWindow(id: 10)]
        let result = WindowReconciler.reconcile(
            windows: windows,
            pid: 100,
            isHidden: false,
            isUnresponsive: false,
            systemWindows: [:],
            currentSpaces: [5]
        )
        #expect(result.keepIDs == [10])
        #expect(result.needsAXRefresh)
    }

    @Test func dropsMismatchedPIDOrZeroAlphaOrNonZeroLayer() {
        let windows = [makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3)]
        let sys: [CGWindowID: SystemWindowState] = [
            1: SystemWindowState(id: 1, pid: 999, isOnscreen: true),
            2: SystemWindowState(id: 2, pid: 100, layer: 20, isOnscreen: true),
            3: SystemWindowState(id: 3, pid: 100, alpha: 0, isOnscreen: true),
        ]
        let result = WindowReconciler.reconcile(
            windows: windows,
            pid: 100,
            isHidden: false,
            isUnresponsive: true,
            systemWindows: sys,
            currentSpaces: [5]
        )
        #expect(result.keepIDs.isEmpty)
    }

    @Test func dropsReadOnlyOtherSpaceWindowWhenMissingFromSystemList() {
        let readOnly = makeWindow(id: 42, isOnCurrentSpace: false, capabilities: [])
        let result = WindowReconciler.reconcile(
            windows: [readOnly],
            pid: 100,
            isHidden: false,
            isUnresponsive: false,
            systemWindows: [:],
            currentSpaces: [5]
        )
        #expect(result.keepIDs.isEmpty)
    }
}
