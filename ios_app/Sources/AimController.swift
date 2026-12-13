
import Foundation
import CoreGraphics

/// 瞄准控制器。与 PC 版 aim_ios.py 算法逐行对应。
final class AimController {
    struct Action {
        var dx: Float = 0, dy: Float = 0
        var adsPress = false, adsRelease = false
        var firePress = false, fireRelease = false
        var state = "idle"
        var errorPx: Float = 0
        var targetPt = CGPoint.zero
        var onTarget = false
    }

    var fovRadius: Float = 300
    var adsFov: Float = 190
    var speed: Float = 0.34
    var adsSpeed: Float = 0.46
    var adsScale: Float = 0.62
    var maxStep: Float = 40
    var smooth: Float = 0.52
    var deadzone: Float = 2.5
    var humanize = true
    var jitter: Float = 1.3
    var pauseProb: Float = 0.03
    var headRatio: Float = 0.24

    var triggerBot = true
    var trigDelay: Double = 0.21
    var trigDelayJit: Double = 0.095
    var trigHold: Double = 0.075
    var trigHoldJit: Double = 0.035
    var trigPx: Float = 9.0

    private var prev = CGPoint.zero
    private var paused = false
    private var ads = false
    private var firing = false
    private var adsSince: Double = 0
    private var onTargetSince: Double = 0
    private var lastFire: Double = 0
    private var holdUntil: Double = 0

    var isAds: Bool { ads }

    private func drawDelay() -> Double {
        guard trigDelayJit > 0 else { return trigDelay }
        return max(0.005, trigDelay + Double.random(in: -trigDelayJit...trigDelayJit))
    }
    private func drawHold() -> Double {
        guard trigHoldJit > 0 else { return trigHold }
        return max(0.008, trigHold + Double.random(in: -trigHoldJit...trigHoldJit))
    }

    func compute(dets: [Yolo26.Det], frameW: Float, frameH: Float,
                 engaged: Bool, now: Double) -> Action {
        var act = Action()
        let cx = frameW * 0.5, cy = frameH * 0.5

        guard engaged, let t = pick(dets, cx: cx, cy: cy) else {
            return idle(&act, now: now)
        }

        // 头点优先：模型直接给了「头部」类，比按比例算准
        let tx = t.cx
        let ty: Float = (t.cls == Yolo26.clsHead) ? t.cy : (t.y1 + t.h * headRatio)
        let dist = hypotf(tx - cx, ty - cy)

        if dist > fovRadius { return idle(&act, now: now) }

        if !ads && dist <= adsFov {
            ads = true
            adsSince = now
            act.adsPress = true
        }
        act.state = ads ? "ads" : "hip"
        act.errorPx = dist
        act.targetPt = CGPoint(x: CGFloat(tx), y: CGFloat(ty))

        let scale = ads ? adsScale : 1.0
        let spd = ads ? adsSpeed : speed
        let ex = (tx - cx) * scale
        let ey = (ty - cy) * scale

        if dist <= deadzone {
            prev = .zero
            act.onTarget = true
        } else {
            // 拆成多步：混合 Float 与 CGFloat 的长表达式会让 Swift
            // 类型检查器超时（error: unable to type-check in reasonable time）
            let k1: Float = spd * (1 - smooth)
            let k2: Float = smooth
            let px: Float = Float(prev.x)
            let py: Float = Float(prev.y)
            var mx: Float = ex * k1 + px * k2
            var my: Float = ey * k1 + py * k2
            if humanize {
                if Float.random(in: 0..<1) < pauseProb { paused = true }
                if paused {
                    if Float.random(in: 0..<1) < 0.5 { paused = false }
                    else { mx = 0; my = 0 }
                }
                if mx != 0 || my != 0 {
                    mx += Float.random(in: -jitter...jitter)
                    my += Float.random(in: -jitter...jitter)
                }
            }
            let mag = hypotf(mx, my)
            if mag > maxStep {
                let s = maxStep / mag
                mx *= s; my *= s
            }
            var dx = mx.rounded(), dy = my.rounded()
            prev = CGPoint(x: CGFloat(dx), y: CGFloat(dy))
            if dx == 0 && dy == 0 {
                dx = ex > 0 ? 1 : -1
                dy = ey > 0 ? 1 : -1
            }
            act.dx = dx; act.dy = dy
        }

        trigger(&act, err: dist, now: now)
        return act
    }

    /// 选靶。
    ///
    /// 头部类必须优先——不是「略微加权」，而是分层：
    /// 先在所有头部框里选最近的；没有头部框才退回敌人框。
    /// 原因是头部框小、中心离准星天然比身体框远，任何基于距离的
    /// 加权都会让身体框赢，结果就是瞄身体不瞄头。
    private func pick(_ dets: [Yolo26.Det], cx: Float, cy: Float) -> Yolo26.Det? {
        var heads: [Yolo26.Det] = []
        for d in dets where d.cls == Yolo26.clsHead {
            if hypotf(d.cx - cx, d.cy - cy) <= fovRadius { heads.append(d) }
        }
        if !heads.isEmpty {
            return heads.min { hypotf($0.cx - cx, $0.cy - cy) < hypotf($1.cx - cx, $1.cy - cy) }
        }

        var best: Yolo26.Det?
        var bestD = Float.greatestFiniteMagnitude
        for d in dets {
            let dd = hypotf(d.cx - cx, d.cy - cy)
            if dd > fovRadius { continue }
            if dd < bestD { bestD = dd; best = d }
        }
        return best
    }

    private func trigger(_ act: inout Action, err: Float, now: Double) {
        guard triggerBot, ads else { return }
        let on = err <= trigPx
        if on {
            if onTargetSince == 0 { onTargetSince = now }
        } else {
            onTargetSince = 0
        }

        if firing {
            if now >= holdUntil {
                act.fireRelease = true
                firing = false
                lastFire = now
                act.state = "fire"
            } else {
                act.state = "fire"
            }
            return
        }
        guard on, onTargetSince > 0,
              now - onTargetSince >= drawDelay(),
              now - lastFire >= 0.14 else { return }

        act.firePress = true
        firing = true
        holdUntil = now + drawHold()
        act.state = "fire"
    }

    private func idle(_ act: inout Action, now: Double) -> Action {
        if ads { act.adsRelease = true; ads = false }
        if firing { act.fireRelease = true; firing = false }
        prev = .zero
        paused = false
        onTargetSince = 0
        act.state = "idle"
        return act
    }
}
