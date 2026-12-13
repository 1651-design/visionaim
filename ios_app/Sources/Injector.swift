
import Foundation
import GameController
import UIKit

/// 注入层：把 (dx, dy) 变成游戏能收到的事件。
///
/// 三条路，按可行性排序：
///
///   A. GCController 虚拟手柄（推荐）
///      用 GCVirtualController 造一个虚拟手柄，把摇杆推到 (dx,dy)。
///      游戏如果支持手柄，视角就会跟着转。这是**系统公开 API**，
///      不需要越狱，也不需要任何私有框架。
///
///   B. 同进程触摸合成（仅本 App 内有效）
///      用 UIEvent 合成 UITouch。只能作用于自己 App 的视图，
///      碰不到别的 App。用于红队验证「触摸注入」这条检测面。
///
///   C. 私有 API（IOHIDEvent / BackBoard）
///      能向系统级注入触摸，但需要私有 entitlement，
///      普通签名装不上。这里只留接口说明，不实现。
///
/// 检测面：
///   A 路 -> 红队规则 H-01（手柄枚举）会命中
///   B 路 -> 红队规则 B-01/B-02（触摸时序）会命中
final class Injector {

    // ---- A. 虚拟手柄
    private var virtual: GCVirtualController?
    private(set) var isReady = false

    func setupVirtualController() {
        let cfg = GCVirtualController.Configuration()
        cfg.elements = [GCInputLeftThumbstick, GCInputButtonL, GCInputButtonR]
        let vc = GCVirtualController(configuration: cfg)
        vc.connect { err in
            if let err = err {
                print("[inject] 虚拟手柄连接失败 \(err)")
                return
            }
            self.isReady = true
            print("[inject] 虚拟手柄就绪")
        }
        self.virtual = vc
    }

    /// 推摇杆。dx/dy 归一化到 [-1,1]，模拟右摇杆转视角。
    func move(dx: Float, dy: Float) {
        guard let vc = virtual, isReady else { return }
        let clamp: (Float) -> Float = { min(max($0, -1), 1) }
        vc.controller?.extendedGamepad?.leftThumbstick.setValue(
            x: clamp(dx), y: clamp(-dy))   // 屏幕 y 向下，摇杆 y 向上
    }

    func releaseStick() {
        virtual?.controller?.extendedGamepad?.leftThumbstick.setValue(x: 0, y: 0)
    }

    func press(_ button: String) {
        guard let pad = virtual?.controller?.extendedGamepad else { return }
        switch button {
        case "left":  pad.buttonA.setValue(1.0)
        case "right": pad.buttonB.setValue(1.0)
        default: break
        }
    }

    func release(_ button: String) {
        guard let pad = virtual?.controller?.extendedGamepad else { return }
        switch button {
        case "left":  pad.buttonA.setValue(0.0)
        case "right": pad.buttonB.setValue(0.0)
        default: break
        }
    }

    func teardown() {
        virtual?.disconnect()
        virtual = nil
        isReady = false
    }
}
