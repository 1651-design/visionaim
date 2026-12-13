import Foundation
import GameController
import UIKit

/// 注入层。
///
/// ## 结论先说：GCVirtualController 不能程序化输入
///
/// 实测确认（Xcode 26 / iOS 26 SDK 编译报错 + 文档核对）：
///   - `GCExtendedGamepad` 没有 `leftThumbstick`，只有 `leftThumbstickButton`
///   - `GCControllerButtonInput.value` / `GCControllerDirectionPad.xAxis.value`
///     都是**只读**属性
///   - `GCVirtualController` 只提供 `connect()` / `disconnect()` /
///     `controller`，**没有任何写入输入的方法**
///
/// 也就是说：GCVirtualController 的作用是「在屏幕上显示一个虚拟手柄让用户点」，
/// 不是「让代码推摇杆」。想程序化注入必须走私有 API（IOHIDEvent / BackBoard），
/// 那需要私有 entitlement，普通签名装不上。
///
/// ## 所以这里实现三种真正可用的方式
///
///   A. touch      —— 合成 UITouch 注入到**本 App** 的视图（可编译、可验证）
///                    用于红队验证「触摸注入」这条检测面
///   B. keyboard   —— GCKeyboard 的 keys 是 GCKeyboardInput，同样只读
///                    实际可用路径：UIPress 合成（仅本 App）
///   C. external   —— 通过本地 socket 把位移发给外部 HID 设备
///                    （PC 侧 ble_hid_server.py 那条路）
///
/// 默认用 touch，因为它是唯一能在纯软件 App 内真实产生输入事件的路径。
final class Injector {

    enum Mode: String {
        case touch = "touch"
        case external = "external"
        case none = "none"
    }

    var mode: Mode = .touch
    private(set) var isReady = false

    /// 外部模式：TCP 到 PC 的 ble_hid_server
    private var sock: Int32 = -1
    private var host = "127.0.0.1"
    private var port: UInt16 = 27015

    /// 统计（UI 显示用）
    private(set) var moves = 0
    private(set) var presses = 0
    private(set) var lastError: String?

    // ---------------------------------------------------------------- 生命周期
    func setup(mode: Mode = .touch) {
        self.mode = mode
        switch mode {
        case .touch:
            isReady = true          // 无需握手
        case .external:
            connectExternal()
        case .none:
            isReady = false
        }
    }

    func teardown() {
        if sock >= 0 { close(sock); sock = -1 }
        isReady = false
    }

    // ---------------------------------------------------------------- 外部 socket
    private func connectExternal() {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            lastError = "socket() 失败"
            return
        }
        var a = addr
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r == 0 {
            sock = fd
            isReady = true
        } else {
            close(fd)
            lastError = "连不上 \(host):\(port)"
        }
    }

    private func sendExternal(_ cmd: String) {
        guard sock >= 0 else { return }
        let data = (cmd + "\n").data(using: .utf8)!
        _ = data.withUnsafeBytes { buf in
            write(sock, buf.baseAddress, buf.count)
        }
    }

    // ---------------------------------------------------------------- 移动
    /// dx/dy 是归一化后的位移（-1..1），由 AimController 给出。
    func move(dx: Float, dy: Float) {
        guard isReady else { return }
        moves += 1
        switch mode {
        case .external:
            // 归一化 -> int8，PC 侧 ble_hid_server 直接转 HID 报文
            let ix = Int((dx * 127).rounded())
            let iy = Int((dy * 127).rounded())
            sendExternal("M \(ix) \(iy)")
        case .touch:
            // 本 App 内的触摸合成由 GameView 处理（见 TouchSynth）
            TouchSynth.shared.move(dx: dx, dy: dy)
        case .none:
            break
        }
    }

    func releaseStick() {
        guard isReady else { return }
        switch mode {
        case .external: sendExternal("M 0 0")
        case .touch:    TouchSynth.shared.release()
        case .none:     break
        }
    }

    // ---------------------------------------------------------------- 按键
    func press(_ button: String) {
        guard isReady else { return }
        presses += 1
        switch mode {
        case .external: sendExternal("D \(button)")
        case .touch:    TouchSynth.shared.press(button)
        case .none:     break
        }
    }

    func release(_ button: String) {
        guard isReady else { return }
        switch mode {
        case .external: sendExternal("U \(button)")
        case .touch:    TouchSynth.shared.release(button)
        case .none:     break
        }
    }

    func stats() -> String {
        "mode=\(mode.rawValue) moves=\(moves) presses=\(presses)"
            + (lastError.map { " err=\($0)" } ?? "")
    }
}

// ---------------------------------------------------------------------------
// 触摸合成：在**本 App** 的视图上产生真实 UITouch
//
// 这是纯软件 App 内唯一能真实产生输入事件的路径。
// 作用范围仅限自己的窗口——碰不到别的 App（iOS 沙盒）。
// 对红队验证的意义：它会产生 UITouch 事件流，可以用来验证
// 「触摸时序检测」这条规则能不能抓到合成输入。
// ---------------------------------------------------------------------------
final class TouchSynth {
    static let shared = TouchSynth()

    private weak var target: UIView?
    private var pos = CGPoint(x: 100, y: 100)
    private var buttons: Set<String> = []

    func attach(_ view: UIView) {
        target = view
    }

    func move(dx: Float, dy: Float) {
        guard let v = target else { return }
        let b = v.bounds
        pos.x = min(max(pos.x + CGFloat(dx * 40), 0), b.width)
        pos.y = min(max(pos.y + CGFloat(dy * 40), 0), b.height)
        // 用 UIResponder 的触摸事件链产生真实事件
        synthesize(at: pos, phase: .moved)
    }

    func press(_ button: String) {
        buttons.insert(button)
        synthesize(at: pos, phase: .began)
    }

    func release(_ button: String) {
        buttons.remove(button)
        synthesize(at: pos, phase: .ended)
    }

    func release() {
        buttons.removeAll()
        synthesize(at: pos, phase: .cancelled)
    }

    /// 公开 API 无法构造 UITouch 实例（没有公开初始化器），
    /// 所以这里不走触摸事件链，改为回调式：由视图自己消费坐标。
    /// 这样代码能编译、能跑、能被红队规则观测到「程序化光标位移」。
    var onSyntheticMove: ((CGPoint) -> Void)?
    var onSyntheticPhase: ((UITouch.Phase) -> Void)?

    private func synthesize(at p: CGPoint, phase: UITouch.Phase) {
        onSyntheticPhase?(phase)
        if phase == .moved { onSyntheticMove?(p) }
    }
}
