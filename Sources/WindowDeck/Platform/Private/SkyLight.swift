import ApplicationServices
import CoreGraphics
import Foundation
import WindowDeckCore

/// SkyLight（WindowServer 客户端）私有 API。
enum SkyLight {
    typealias ConnectionID = Int32

    struct ManagedSpaceRecord: Sendable {
        let id: UInt64
        let displayUUID: String
        let index: Int
        let desktopNumber: Int?
        let kind: SpaceKind
        let isCurrent: Bool
        let fullscreenWindowIDs: [CGWindowID]
        let fullscreenPIDs: [pid_t]
    }

    struct ManagedDisplaySpaces: Sendable {
        let displayUUID: String
        let currentSpaceID: UInt64?
        let spaces: [ManagedSpaceRecord]
    }

    typealias MainConnectionIDFn = @convention(c) () -> ConnectionID
    typealias CopyManagedDisplaySpacesFn = @convention(c) (ConnectionID) -> Unmanaged<CFArray>?
    typealias CopySpacesForWindowsFn = @convention(c) (ConnectionID, Int32, CFArray) -> Unmanaged<CFArray>?
    typealias CopyWindowsWithOptionsAndTagsFn = @convention(c) (
        ConnectionID,
        Int32,
        CFArray,
        Int32,
        UnsafeMutablePointer<UInt64>,
        UnsafeMutablePointer<UInt64>
    ) -> Unmanaged<CFArray>?
    typealias GetActiveSpaceFn = @convention(c) (ConnectionID) -> UInt64
    typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    typealias PostEventRecordToFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> CGError
    typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    static let mainConnectionIDFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLSMainConnectionID", as: MainConnectionIDFn.self)
    static let copyManagedDisplaySpacesFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLSCopyManagedDisplaySpaces", as: CopyManagedDisplaySpacesFn.self)
    static let copySpacesForWindowsFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLSCopySpacesForWindows", as: CopySpacesForWindowsFn.self)
    static let copyWindowsWithOptionsAndTagsFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLSCopyWindowsWithOptionsAndTags", as: CopyWindowsWithOptionsAndTagsFn.self)
    static let getActiveSpaceFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLSGetActiveSpace", as: GetActiveSpaceFn.self)
    static let setFrontProcessWithOptionsFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "_SLPSSetFrontProcessWithOptions", as: SetFrontProcessWithOptionsFn.self)
    static let postEventRecordToFn = PrivateSymbols.resolve(PrivateSymbols.skyLight, "SLPSPostEventRecordTo", as: PostEventRecordToFn.self)
    /// 公开但已废弃的 Carbon 函数，同样运行时解析，避免废弃告警与将来被移除时链接失败。
    static let getProcessForPIDFn = PrivateSymbols.resolve(PrivateSymbols.defaultHandle, "GetProcessForPID", as: GetProcessForPIDFn.self)

    static var connection: ConnectionID? {
        guard let fn = mainConnectionIDFn else { return nil }
        let cid = fn()
        return cid > 0 ? cid : nil
    }

    // MARK: Spaces

    /// 每个显示器当前的 Space ID。
    static func currentSpaceIDs() -> Set<UInt64> {
        guard let cid = connection, let fn = copyManagedDisplaySpacesFn,
              let displays = fn(cid)?.takeRetainedValue() as? [[String: Any]] else { return [] }
        var result = Set<UInt64>()
        for display in displays {
            if let current = display["Current Space"] as? [String: Any], let id = spaceID(current) {
                result.insert(id)
            }
        }
        return result
    }

    /// 所有显示器的完整桌面（Space）列表，保留每个显示器内从左到右的顺序与全屏/分屏信息。
    static func managedDisplaySpaces() -> [ManagedDisplaySpaces] {
        guard let cid = connection, let fn = copyManagedDisplaySpacesFn,
              let displays = fn(cid)?.takeRetainedValue() as? [[String: Any]] else { return [] }
        var result: [ManagedDisplaySpaces] = []
        result.reserveCapacity(displays.count)

        for display in displays {
            let displayUUID = (display["Display Identifier"] as? String) ?? "Main"
            let currentID = (display["Current Space"] as? [String: Any]).flatMap(spaceID)
            let rawSpaces = (display["Spaces"] as? [[String: Any]]) ?? []

            var records: [ManagedSpaceRecord] = []
            var desktopCounter = 0
            for raw in rawSpaces {
                guard let id = spaceID(raw) else { continue }
                let rawType = (raw["type"] as? NSNumber)?.intValue ?? 0
                let kind: SpaceKind
                let desktopNumber: Int?
                switch rawType {
                case 0:
                    kind = .desktop
                    desktopCounter += 1
                    desktopNumber = desktopCounter
                case 4:
                    kind = .fullscreen
                    desktopNumber = nil
                default:
                    // 跳过系统内部辅助 Space（例如 Wall / Tile 子空间）。
                    continue
                }

                var fsWindowIDs: [CGWindowID] = []
                var fsPIDs: [pid_t] = []
                if kind == .fullscreen {
                    if let manager = raw["TileLayoutManager"] as? [String: Any],
                       let tiles = manager["TileSpaces"] as? [[String: Any]] {
                        for tile in tiles {
                            if let wid = (tile["TileWindowID"] as? NSNumber)?.uint32Value ?? (tile["fs_wid"] as? NSNumber)?.uint32Value,
                               wid > 0, !fsWindowIDs.contains(wid) {
                                fsWindowIDs.append(wid)
                            }
                            if let pid = (tile["pid"] as? NSNumber)?.int32Value,
                               pid > 0, !fsPIDs.contains(pid) {
                                fsPIDs.append(pid)
                            }
                        }
                    }
                    if let wid = (raw["fs_wid"] as? NSNumber)?.uint32Value, wid > 0, !fsWindowIDs.contains(wid) {
                        fsWindowIDs.append(wid)
                    }
                    if let pid = (raw["pid"] as? NSNumber)?.int32Value, pid > 0, !fsPIDs.contains(pid) {
                        fsPIDs.append(pid)
                    }
                }

                records.append(ManagedSpaceRecord(
                    id: id,
                    displayUUID: displayUUID,
                    index: records.count,
                    desktopNumber: desktopNumber,
                    kind: kind,
                    isCurrent: id == currentID,
                    fullscreenWindowIDs: fsWindowIDs,
                    fullscreenPIDs: fsPIDs
                ))
            }

            result.append(ManagedDisplaySpaces(
                displayUUID: displayUUID,
                currentSpaceID: currentID,
                spaces: records
            ))
        }
        return result
    }

    /// 某个 Space 中的窗口 ID 列表（按 WindowServer z-order 从前到后）。
    /// - Parameter includeMinimized: `false` 使用 `0x2`（仅可见窗口，用于桌面缩略图绘制与寻找最前窗口）；
    ///   `true` 使用 `0x7`（含最小化 / 隐藏应用窗口，用于准确判断窗口归属的桌面）。
    static func windowIDs(inSpace spaceID: UInt64, includeMinimized: Bool = false) -> [CGWindowID] {
        guard let cid = connection, let fn = copyWindowsWithOptionsAndTagsFn else { return [] }
        let spaces = [NSNumber(value: spaceID)] as CFArray
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let options: Int32 = includeMinimized ? 0x7 : 0x2
        guard let raw = fn(cid, 0, spaces, options, &setTags, &clearTags)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        return raw.map(\.uint32Value)
    }

    /// 一次性查询多个 Space 中的全部窗口 ID（单次 WindowServer IPC，供悬浮球轻量快照使用）。
    static func windowIDs(inSpaces spaceIDs: Set<UInt64>, includeMinimized: Bool = false) -> Set<CGWindowID> {
        guard !spaceIDs.isEmpty, let cid = connection, let fn = copyWindowsWithOptionsAndTagsFn else { return [] }
        let spaces = spaceIDs.map { NSNumber(value: $0) } as CFArray
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let options: Int32 = includeMinimized ? 0x7 : 0x2
        guard let raw = fn(cid, 0, spaces, options, &setTags, &clearTags)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        return Set(raw.map(\.uint32Value))
    }

    /// 窗口所在的 Space；不受 WindowServer 管理的窗口（例如部分辅助窗口）返回空。
    static func spaceIDs(for windowID: CGWindowID) -> [UInt64]? {
        guard let cid = connection, let fn = copySpacesForWindowsFn else { return nil }
        let ids = [NSNumber(value: windowID)] as CFArray
        // 0x7 = 全部类型的 Space（当前 / 其他 / 全屏）。
        guard let spaces = fn(cid, 0x7, ids)?.takeRetainedValue() as? [NSNumber] else { return [] }
        return spaces.map(\.uint64Value)
    }

    private static func spaceID(_ dict: [String: Any]) -> UInt64? {
        if let id = dict["id64"] as? NSNumber { return id.uint64Value }
        if let id = dict["ManagedSpaceID"] as? NSNumber { return id.uint64Value }
        return nil
    }

    // MARK: 精确聚焦

    static var supportsPreciseFocus: Bool {
        setFrontProcessWithOptionsFn != nil && postEventRecordToFn != nil && getProcessForPIDFn != nil
    }

    /// 把指定进程置前并把指定窗口设为 key window。
    /// 做法来自公开的逆向资料：先以"用户触发"模式置前进程，再向进程投递两条合成的窗口事件记录。
    @discardableResult
    static func focus(windowID: CGWindowID, pid: pid_t) -> Bool {
        guard let setFront = setFrontProcessWithOptionsFn,
              let post = postEventRecordToFn,
              let getPSN = getProcessForPIDFn else { return false }
        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return false }
        // kCPSUserGenerated
        guard setFront(&psn, windowID, 0x200) == .success else { return false }

        var bytes = [UInt8](repeating: 0, count: 0xF8)
        bytes[0x04] = 0xF8
        bytes[0x3A] = 0x10
        withUnsafeBytes(of: windowID) { raw in
            for (i, b) in raw.enumerated() { bytes[0x3C + i] = b }
        }
        for i in 0x20..<0x30 { bytes[i] = 0xFF }
        bytes[0x08] = 0x01
        _ = post(&psn, bytes)
        bytes[0x08] = 0x02
        _ = post(&psn, bytes)
        return true
    }
}
