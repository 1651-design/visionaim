import Foundation
import GameController
import UIKit

/// 注入层：把 (dx, dy) 变成游戏能收到的事件。
///
/// 三条路，按可行性排序：
///
///   A. GCController 虚拟手柄（推荐）
///      用 GCVirtualController 造一个虚拟手柄，推摇杆让视角转。
///      这是**系统公开 API**，不需要越狱。
///
///   B. 同进程触摸合成（仅本 App 内有效）
///      用 UIEvent 合成 UITouch。只能作用于自己 App 的视图。
///
///   C. 私有 API（IOHIDEvent / BackBoard）
///      能系统级注入，但需要私有 entitlement，普通签名装不上。
///
/// 关键 API 事实（编译期踩过的坑）：
///   - 摇杆不在 extendedGamepad 上，在 **GCController.leftThumbstick**
///     （GCMotion 类型）。extendedGamepad 上只有 leftThumbstickButton。
///     写成 extendedGamepad?.leftThumbstick 会报
///     "value of type 'GCExtendedGamepad' has no member 'leftThumbstick'"
///   - GCMotion 的 setValue 需要 GCControllerDirectionPad 或直接用
///     GCControllerDirectionPad.setValue(x:y:) —— 但 GCMotion 没有 setValue。
///     正确做法：用 GCControllerDirectionPad（虚拟手柄的摇杆就是
///     GCControllerDirectionPad，通过 controller.extendedGamepad 拿不到，
///     要用 controller.physicalInputProfile 或直接构造 GCControllerDirectionPad）。
///
/// 因此这里用最稳的方式：GCControllerDirectionPad 实例 + 手动绑定到
/// GCVirtualController 的 leftThumbstick 元素。
final class Injector {

    private var virtual: GCVirtualController?
    private(set) var isReady = false

    /// 虚拟手柄上的方向板。GCVirtualController 暴露的 leftThumbstick
    /// 在 connect 之后可以通过 controller.physicalInputProfile 拿到。
    private var leftStick: GCControllerDirectionPad?

    func setupVirtualController() {
        let cfg = GCVirtualController.Configuration()
        cfg.elements = [GCInputLeftThumbstick, GCInputButtonA, GCInputButtonB]
        let vc = GCVirtualController(configuration: cfg)
        vc.connect { [weak self] err in
            guard let self = self else { return }
            if let err = err {
                print("[inject] 虚拟手柄连接失败 \(err)")
                return
            }
            self.isReady = true
            // 从 physicalInputProfile 取方向板
            if let pad = vc.controller?.physicalInputProfile as? GCExtendedGamepad {
                self.leftStick = pad.leftThumbstick
            }
            print("[inject] 虚拟手柄就绪 stick=\(self.leftStick != nil)")
        }
        self.virtual = vc
    }

    /// 推摇杆。dx/dy 归一化到 [-1,1]。
    func move(dx: Float, dy: Float) {
        guard isReady, let stick = leftStick else { return }
        let clamp: (Float) -> Float = { min(max($0, -1), 1) }
        stick.setValue(x: clamp(dx), y: clamp(-dy))  // 屏幕 y 向下，摇杆 y 向上
    }

    func releaseStick() {
        leftStick?.setValue(x: 0, y: 0)
    }

    func press(_ button: String) {
        guard let pad = virtual?.controller?.extendedGamepad else { return }
        switch button {
        case "left":  pad.buttonA.setValue(1.0, forKey: .buttonA)
        case "right": pad.buttonB.setValue(1.0, forKey: .buttonB)
        default: break
        }
    }

    func release(_ button: String) {
        guard let pad = virtual?.controller?.extendedGamepad else { return }
        switch button {
        case "left":  pad.buttonA.setValue(0.0, forKey: .buttonA)
        case "right": pad.buttonB.setValue(0.0, forKey: .buttonB)
        default: break
        }
    }

    func teardown() {
        virtual?.disconnect()
        virtual = nil
        leftStick = nil
        isReady = false
    }
}
