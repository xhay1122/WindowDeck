import ApplicationServices
import CoreGraphics
import Foundation

/// 辅助功能相关的私有符号（位于 HIServices，随 ApplicationServices 已加载）。
enum AXPrivate {
    typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    static let getWindowFn = PrivateSymbols.resolve(PrivateSymbols.defaultHandle, "_AXUIElementGetWindow", as: GetWindowFn.self)

    /// AX 窗口元素 → CGWindowID。
    static func windowID(of element: AXUIElement) -> CGWindowID? {
        guard let fn = getWindowFn else { return nil }
        var id: CGWindowID = 0
        guard fn(element, &id) == .success, id != 0 else { return nil }
        return id
    }
}
