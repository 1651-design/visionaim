import Foundation
import GameController
import UIKit

/// 注入层：把 (dx, dy) 变成游戏能收到的事件。
///
/// 用 GCVirtualController（系统公开 API，不越狱）造一个虚拟手柄。
///
/// ## 编译期踩过的坑（都是 Xcode 26 / iOS 26 SDK 的真实报错）
///
/// 1. `extendedGamepad?.leftThumbstick` —— **不存在**
///    `GCExtendedGamepad` 只有 `leftThumbstickButton`，摇杆在
///    `GCController.physicalInputProfile` 上。
///
/// 2. `buttonA.setValue(1.0)` —— **不匹配**
///    `GCControllerButtonInput` 的 `value` 是只读的，
///    唯一可写途径是 `GCPhysicalInputProfile.setValue(_:forElement:)`。
///
/// 3. `buttonA.setValue(1.0, forKey: .buttonA)` —— **.buttonA 是 String，不是枚举**
///    `GCControllerButtonInput` 的 key 类型是 `String`（GCInputButtonA 常量）。
///
/// 正确做法：统一走 `GCPhysicalInputProfile.setValue(_:forElement:)`，
/// 元素名用 `GCInputLeftThumbstick` / `GCInputButtonA` 这类常量。
final class Injector {

    private var virtual: GCVirtualController?
    private var profile: GCPhysicalInputProfile?
    private(set) var isReady = false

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
            self.profile = vc.controller?.physicalInputProfile
            print("[inject] 虚拟手柄就绪 profile=\(self.profile != nil)")
        }
        self.virtual = vc
    }

    /// 推摇杆。dx/dy 归一化到 [-1,1]。
    ///
    /// 用 directionPad 元素：`physicalInputProfile[GCInputLeftThumbstick]`
    /// 返回 `GCControllerDirectionPad`，它的 setValue(x:y:) 是可写的。
    func move(dx: Float, dy: Float) {
        guard isReady, let p = profile else { return }
        guard let stick = p[GCInputLeftThumbstick] as? GCControllerDirectionPad else {
            return
        }
        let clamp: (Float) -> Float = { min(max($0, -1), 1) }
        stick.setValue(x: clamp(dx), y: clamp(-dy))  // 屏幕 y 向下，摇杆 y 向上
    }

    func releaseStick() {
        guard let p = profile,
              let stick = p[GCInputLeftThumbstick] as? GCControllerDirectionPad else {
            return
        }
        stick.setValue(x: 0, y: 0)
    }

    /// 按钮按下/松开。
    ///
    /// `GCControllerButtonInput` 无法直接写 value，走 profile 的
    /// setValue(_:forElement:) —— 这是唯一公开可写路径。
    private func setButton(_ key: String, _ pressed: Bool) {
        guard let p = profile else { return }
        p.setValue(pressed ? 1.0 : 0.0, forElement: key)
    }

    func press(_ button: String) {
        switch button {
        case "left":  setButton(GCInputButtonA, true)
        case "right": setButton(GCInputButtonB, true)
        default: break
        }
    }

    func release(_ button: String) {
        switch button {
        case "left":  setButton(GCInputButtonA, false)
        case "right": setButton(GCInputButtonB, false)
        default: break
        }
    }

    func teardown() {
        virtual?.disconnect()
        virtual = nil
        profile = nil
        isReady = false
    }
}
