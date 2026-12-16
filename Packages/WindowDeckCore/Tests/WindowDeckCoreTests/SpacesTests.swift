import CoreGraphics
import Foundation
import Testing
@testable import WindowDeckCore

@Suite("Spaces")
struct SpacesTests {
    @Test func layoutCentersItemsWithoutOverlap() {
        let result = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 3,
            containerWidth: 1920,
            screenAspect: 16.0 / 9.0,
            topSafeInset: 24,
            showsFilterReset: false
        ))
        #expect(result.items.count == 3)
        #expect(!result.needsHorizontalScroll)
        #expect(result.resetPillFrame == nil)
        #expect(result.barHeight > 24 + SpacesBarLayout.defaultThumbnailHeight)

        // Desktop items remain centered on the full screen while the + button stays pinned at the far right edge.
        let leftMargin = result.items.first!.thumbnailFrame.minX
        let rightMargin = 1920 - result.items.last!.thumbnailFrame.maxX
        #expect(abs(leftMargin - rightMargin) <= 1.5)
        let addBtn = result.addButtonFrame!
        #expect(addBtn.maxX == 1920 - SpacesBarLayout.addButtonRightMargin)
        #expect(addBtn.minX > result.items.last!.thumbnailFrame.maxX)
        #expect(result.scrollViewportWidth < addBtn.minX)

        // Strict horizontal ordering and zero overlap between thumbnails and labels.
        for i in 0..<(result.items.count - 1) {
            #expect(result.items[i].thumbnailFrame.maxX < result.items[i + 1].thumbnailFrame.minX)
            #expect(result.items[i].labelFrame.maxX <= result.items[i + 1].labelFrame.minX)
        }

        // Single desktop stays centered with + button pinned on the far right edge.
        let single = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 1, containerWidth: 1440, showsAddButton: true))
        #expect(single.items.count == 1)
        #expect(single.addButtonFrame != nil)
        #expect(abs(single.items[0].thumbnailFrame.minX - (1440 - single.items[0].thumbnailFrame.maxX)) <= 1.5)
        #expect(single.addButtonFrame!.maxX == 1440 - SpacesBarLayout.addButtonRightMargin)

        // Add button can be disabled cleanly.
        let withoutAdd = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 2, containerWidth: 1440, showsAddButton: false))
        #expect(withoutAdd.addButtonFrame == nil)
    }

    @Test func layoutShrinksThenScrollsForManySpaces() {
        let medium = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 9,
            containerWidth: 1440,
            screenAspect: 16.0 / 10.0,
            topSafeInset: 24
        ))
        #expect(medium.items.count == 9)
        #expect(!medium.needsHorizontalScroll)
        #expect(medium.thumbnailSize.height < SpacesBarLayout.defaultThumbnailHeight)
        #expect(medium.thumbnailSize.height >= SpacesBarLayout.minThumbnailHeight)

        let huge = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 20,
            containerWidth: 1280,
            screenAspect: 16.0 / 9.0,
            topSafeInset: 24
        ))
        #expect(huge.items.count == 20)
        #expect(huge.needsHorizontalScroll)
        #expect(huge.contentWidth > 1280)
        #expect(huge.thumbnailSize.height == SpacesBarLayout.minThumbnailHeight)
    }

    @Test func layoutReservesResetPillWhenFiltered() {
        let plain = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 3, containerWidth: 1440, showsFilterReset: false))
        let filtered = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 3, containerWidth: 1440, showsFilterReset: true))
        #expect(filtered.resetPillFrame != nil)
        #expect(filtered.barHeight > plain.barHeight)
        #expect(filtered.resetPillFrame!.minY >= filtered.items[0].labelFrame.maxY)
    }

    @Test func miniWindowProjectionMapsAndClipsCorrectly() {
        let screen = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        let thumb = CGSize(width: 200, height: 100)

        let full = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: 200, y: 100, width: 1000, height: 500),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(full == CGRect(x: 20, y: 10, width: 100, height: 50))

        // Offscreen window on another display returns nil.
        let otherDisplay = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: -1600, y: 0, width: 800, height: 600),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(otherDisplay == nil)

        // Tiny sliver after clipping returns nil.
        let sliver = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: 1990, y: 100, width: 400, height: 300),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(sliver == nil)
    }

    @Test func snapshotResolvesDisplaySpacesAndMainFallback() {
        let s1 = SpaceInfo(id: 5, displayUUID: "DISP-A", index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true, windowIDs: [10])
        let s2 = SpaceInfo(id: 6, displayUUID: "DISP-A", index: 1, desktopNumber: 2, kind: .desktop, isCurrent: false, windowIDs: [20])
        let s3 = SpaceInfo(id: 7, displayUUID: "DISP-B", index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true, windowIDs: [30])
        let w1 = WindowInfo(id: 10, pid: 1, title: "A", frame: .zero, isOnCurrentSpace: true, spaceIDs: [5])
        let w2 = WindowInfo(id: 20, pid: 1, title: "B", frame: .zero, isOnCurrentSpace: false, spaceIDs: [6])
        let w3 = WindowInfo(id: 30, pid: 2, title: "C", frame: .zero, isOnCurrentSpace: true, spaceIDs: [7])
        let w4 = WindowInfo(id: 40, pid: 1, title: "Minimized", frame: .zero, isMinimized: true, isOnCurrentSpace: true, spaceIDs: [])

        let snap = CatalogSnapshot(
            apps: [],
            windows: [10: w1, 20: w2, 30: w3, 40: w4],
            frontmostPID: 1,
            spaces: [s2, s1, s3],
            currentSpaceIDs: [5, 7]
        )

        #expect(snap.spaces(forDisplayUUID: "disp-a").map(\.id) == [5, 6])
        #expect(snap.spaces(forDisplayUUID: "DISP-B").map(\.id) == [7])

        let allIDs: Set<CGWindowID> = [10, 20, 30, 40]
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .allSpaces, snapshot: snap) == allIDs)
        // Per-screen currentSpace (display A's current space 5): keeps space 5 + unmanaged current-space minimized window, excludes space 6 and display B's space 7.
        #expect(SpaceWindowFilter.filter(windowIDs: [10, 20, 40], filter: .currentSpace, currentSpaceID: 5, snapshot: snap) == [10, 40])
        // All-on-mouse-screen currentSpace (currentSpaceID == nil): keeps every display's current space (10, 30, 40), excludes space 6 (20).
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .currentSpace, currentSpaceID: nil, snapshot: snap) == [10, 30, 40])
        // Explicit non-current space filter (space 6): strictly space 6.
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .space(6), snapshot: snap) == [20])
        // Explicit current space filter (space 5): keeps space 5 + unmanaged current-space window.
        #expect(SpaceWindowFilter.filter(windowIDs: [10, 20, 40], filter: .space(5), snapshot: snap) == [10, 40])

        // Spans-displays ("Main") fallback.
        let mainSnap = CatalogSnapshot(
            apps: [],
            windows: [:],
            frontmostPID: nil,
            spaces: [
                SpaceInfo(id: 1, displayUUID: "Main", index: 0, desktopNumber: 1, isCurrent: true),
                SpaceInfo(id: 2, displayUUID: "Main", index: 1, desktopNumber: 2, isCurrent: false),
            ],
            currentSpaceIDs: [1]
        )
        #expect(mainSnap.spaces(forDisplayUUID: "ANY-UUID").map(\.id) == [1, 2])
    }

    @Test func shortcutResolverHandlesSwitchFilterAndAdjacency() {
        let s1 = SpaceInfo(id: 1, displayUUID: "A", index: 0, desktopNumber: 1, isCurrent: true)
        let s2 = SpaceInfo(id: 2, displayUUID: "A", index: 1, desktopNumber: 2, isCurrent: false)
        let s3 = SpaceInfo(id: 3, displayUUID: "A", index: 2, kind: .fullscreen, isCurrent: false, title: "Presentation.key")
        let spaces = [s1, s2, s3]

        // Default currentSpace + switchSpace mode:
        // - digit switches
        // - Option+digit filters another space, or toggles current space to allSpaces
        // - 0 toggles between currentSpace and allSpaces
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == .switchTo(s2))
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.space(2)))
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .space(2), defaultFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .allSpaces, clickAction: .switchSpace, optionPressed: false) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .space(2), clickAction: .switchSpace, optionPressed: false) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: [s1], activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == nil)
        #expect(SpaceShortcutResolver.resolveDigit(5, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == nil)

        // When global other-space display is disabled, 0 resets an explicit space filter back to currentSpace, and is no-op on currentSpace.
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .currentSpace, canShowAllSpaces: false, clickAction: .switchSpace, optionPressed: false) == nil)
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .space(2), canShowAllSpaces: false, clickAction: .switchSpace, optionPressed: false) == .setFilter(.currentSpace))

        // filterThenSwitch mode: first press filters, second press on same space switches (current space switches/dismisses immediately when already showing currentSpace).
        #expect(SpaceShortcutResolver.resolveDigit(3, spaces: spaces, activeFilter: .currentSpace, clickAction: .filterThenSwitch, optionPressed: false) == .setFilter(.space(3)))
        #expect(SpaceShortcutResolver.resolveDigit(3, spaces: spaces, activeFilter: .space(3), clickAction: .filterThenSwitch, optionPressed: false) == .switchTo(s3))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .space(3), clickAction: .filterThenSwitch, optionPressed: false) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .currentSpace, clickAction: .filterThenSwitch, optionPressed: false) == .switchTo(s1))

        // Adjacent navigation.
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: 1) == s2)
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: -1) == nil)
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: 1, activeFilter: .space(2)) == s3)
    }

    @Test func deckSpaceSettingsDefaultAndRoundTrip() throws {
        // Legacy JSON (including removed autoHideSingleSpace key) decodes cleanly with sensible defaults.
        let legacy = Data(#"{"deck":{"contentPeek":40,"autoHideSingleSpace":true}}"#.utf8)
        let decoded = try SettingsCodec.decode(legacy)
        #expect(decoded.deck.contentPeek == 40)
        #expect(decoded.deck.showSpacesBar == true)
        #expect(decoded.deck.defaultSpaceScope == .currentSpace)
        #expect(decoded.deck.spaceClickAction == .switchSpace)

        var custom = AppSettings()
        custom.deck.showSpacesBar = false
        custom.deck.defaultSpaceScope = .allSpaces
        custom.deck.spaceClickAction = .filterThenSwitch
        let roundTripped = try SettingsCodec.decode(try SettingsCodec.encode(custom))
        #expect(roundTripped.deck == custom.deck)
    }
}
