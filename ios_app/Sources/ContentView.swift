
import SwiftUI
import CoreML

struct ContentView: View {
    @StateObject private var engine = Engine()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Text("VisionAim 红队验证样本")
                    .font(.headline).foregroundColor(.white)

                Group {
                    row("模型", engine.modelName)
                    row("推理尺寸", "\(engine.imgsz)")
                    row("计算单元", engine.computeUnits)
                    row("采集帧率", String(format: "%.1f fps", engine.fps))
                    row("推理耗时", String(format: "%.1f ms", engine.inferMs))
                    row("检测数", "\(engine.nDet)")
                    row("状态", engine.state)
                    row("开火次数", "\(engine.fireCount)")
                }
                .font(.system(.footnote, design: .monospaced))

                HStack(spacing: 12) {
                    Button(engine.running ? "停止" : "开始") {
                        engine.toggle()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("加载模型") { engine.loadModel() }
                        .buttonStyle(.bordered)
                }

                if let img = engine.preview {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 320)
                        .border(Color.gray)
                }
                Spacer()
            }
            .padding()
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundColor(.gray)
            Spacer()
            Text(v).foregroundColor(.white)
        }
        .frame(maxWidth: 320)
    }
}

@MainActor
final class Engine: ObservableObject {
    @Published var modelName = "-"
    @Published var imgsz = 0
    @Published var computeUnits = "-"
    @Published var fps: Double = 0
    @Published var inferMs: Double = 0
    @Published var nDet = 0
    @Published var state = "idle"
    @Published var fireCount = 0
    @Published var preview: UIImage?
    @Published var running = false

    private var yolo: Yolo26?
    private var cap: ScreenCapture?
    private var aim = AimController()
    private var inject = Injector()
    private var lastT = 0.0
    private var lastDraw = 0.0

    func loadModel() {
        // 模型从 Documents 目录读（用 iTunes 文件共享拖进去）
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        guard let url = try? FileManager.default
            .contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "mlmodelc" || $0.pathExtension == "mlpackage" })
        else {
            state = "没找到模型，先把 .mlpackage 拖进 Documents"
            return
        }
        do {
            let m = try Yolo26(modelURL: url, imgsz: 640)
            yolo = m
            modelName = url.lastPathComponent
            imgsz = m?.imgsz ?? 0
            computeUnits = "ANE+GPU+CPU"
            state = "模型已加载"
        } catch {
            state = "加载失败 \(error.localizedDescription)"
        }
    }

    func toggle() {
        if running { stop() } else { start() }
    }

    func start() {
        guard yolo != nil else { state = "先加载模型"; return }
        inject.setupVirtualController()
        let c = ScreenCapture()
        c.onFrame = { [weak self] img in
            Task { @MainActor in self?.onFrame(img) }
        }
        c.onError = { [weak self] e in
            Task { @MainActor in self?.state = "采集错误 \(e.localizedDescription)" }
        }
        do {
            try c.start()
            cap = c
            running = true
            state = "运行中"
        } catch {
            state = "启动失败 \(error.localizedDescription)"
        }
    }

    func stop() {
        cap?.stop()
        cap = nil
        inject.releaseStick()
        inject.teardown()
        running = false
        state = "已停止"
    }

    private func onFrame(_ img: CGImage) {
        guard let yolo = yolo else { return }
        let now = CACurrentMediaTime()
        let dt = now - lastT
        lastT = now

        let t0 = CACurrentMediaTime()
        var dets = yolo.detect(img)
        inferMs = (CACurrentMediaTime() - t0) * 1000
        if dt > 0 { fps = 1.0 / dt }
        nDet = dets.count

        let act = aim.compute(dets: dets, frameW: Float(img.width),
                              frameH: Float(img.height), engaged: true, now: now)
        state = act.state

        // 归一化后推摇杆
        if act.dx != 0 || act.dy != 0 {
            let nx = act.dx / 120.0
            let ny = act.dy / 120.0
            inject.move(dx: nx, dy: ny)
        } else {
            inject.releaseStick()
        }
        if act.adsPress { inject.press("right") }
        if act.adsRelease { inject.release("right") }
        if act.firePress { inject.press("left"); fireCount += 1 }
        if act.fireRelease { inject.release("left") }

        // 预览（限速 4fps，别拖慢主循环）
        if now - lastDraw > 0.25 {
            lastDraw = now
            preview = draw(img, dets, act)
        }
    }

    private func draw(_ img: CGImage, _ dets: [Yolo26.Det],
                      _ act: AimController.Action) -> UIImage? {
        let size = CGSize(width: img.width, height: img.height)
        UIGraphicsBeginImageContext(size)
        defer { UIGraphicsEndImageContext() }
        UIImage(cgImage: img).draw(in: CGRect(origin: .zero, size: size))
        guard let ctx = UIGraphicsGetCurrentContext() else { return nil }
        for d in dets {
            UIColor(red: 0, green: 1, blue: 0, alpha: 0.9).setStroke()
            ctx.stroke(CGRect(x: CGFloat(d.x1), y: CGFloat(d.y1),
                              width: CGFloat(d.w), height: CGFloat(d.h)), width: 2)
        }
        let cx = size.width / 2, cy = size.height / 2
        ctx.setStrokeColor(UIColor.orange.cgColor)
        ctx.move(to: CGPoint(x: cx, y: cy))
        ctx.addLine(to: act.targetPt)
        ctx.strokePath()
        return UIGraphicsGetImageFromCurrentImageContext()
    }
}
