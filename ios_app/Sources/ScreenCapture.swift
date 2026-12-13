
import Foundation
import ReplayKit
import UIKit
// VTCreateCGImageFromCVPixelBuffer 在 VideoToolbox 里，
// CVPixelBufferGetImageBuffer 在 CoreVideo 里。不 import 会报
// "cannot find 'VTCreateCGImageFromCVPixelBuffer' in scope"。
import VideoToolbox
import CoreVideo

/// 采集本机屏幕帧。
///
/// 两条路：
///   1. 进程内采集（RPScreenRecorder.startCapture）：只能拿到**自己 App** 的画面。
///      用于本 App 内渲染游戏画面/回放的场景，也用于红队验证。
///   2. Broadcast Upload Extension：系统级录屏，能拿到整屏，
///      但需要用户在控制中心手动开启录屏，且扩展进程独立。
///
/// 检测规则对应：
///   - 路 1 会触发 UIScreen.isCaptured？不会（自己进程内录自己不触发）
///   - 路 2 会触发 UIScreen.isCaptured = true（红队规则 P-08 命中）
final class ScreenCapture: NSObject, RPScreenRecorderDelegate {
    private let recorder = RPScreenRecorder.shared()
    private var running = false
    var onFrame: ((CGImage) -> Void)?
    var onError: ((Error) -> Void)?
    private(set) var fps: Double = 0
    private var frameCount = 0
    private var lastTick = CFAbsoluteTimeGetCurrent()

    var isRunning: Bool { running }

    func start() throws {
        guard recorder.isAvailable else {
            throw NSError(domain: "cap", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "屏幕录制不可用"])
        }
        recorder.isMicrophoneEnabled = false
        recorder.delegate = self
        running = true

        recorder.startCapture { [weak self] sample, type, err in
            guard let self = self else { return }
            if let err = err { self.onError?(err); return }
            guard type == .video, let buf = sample as? CMSampleBuffer,
                  let px = CMSampleBufferGetImageBuffer(buf) else { return }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(px, options: nil, imageOut: &image)
            guard let img = image else { return }

            self.frameCount += 1
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.lastTick >= 1.0 {
                self.fps = Double(self.frameCount) / (now - self.lastTick)
                self.frameCount = 0
                self.lastTick = now
            }
            self.onFrame?(img)
        }
    }

    func stop() {
        running = false
        recorder.stopCapture { _ in }
    }

    func screenRecorder(_ r: RPScreenRecorder,
                        didStopRecordingWithError error: any Error,
                        previewViewController: RPPreviewViewController?) {
        running = false
        onError?(error)
    }
}
