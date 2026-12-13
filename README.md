# VisionAim — iOS 视觉瞄准红队验证样本

用 YOLO26 + CoreML 在 iPhone 上做画面识别与瞄准，不越狱、不注入、不读写内存。

## 构建

推上来后 GitHub Actions 自动编译，5-8 分钟出 IPA。

手动触发：`Actions → Build iOS IPA → Run workflow`

## 产物

`Actions → 某次运行 → Artifacts → VisionAim-unsigned-ipa.zip`

解压得 `VisionAim-unsigned.ipa`，交给签名服务签名后安装。

## 签名安装

1. ipa 上传万能签名服务
2. Bundle ID: `com.redteam.visionaim`
3. iPhone Safari 打开安装链接
4. 设置 → 通用 → VPN与设备管理 → 信任

## 模型

- 仓库里有 `models/<尺寸>.onnx` → 构建时自动转 CoreML 并内置
- 没有 → App 装好后用 iTunes 文件共享把 `.mlpackage` 拖进 Documents

## 为什么用云构建

iOS 二进制只能由 Apple 工具链产出（Xcode + iOS SDK + codesign），
Windows 和 Linux 都编不了。GitHub 免费提供 macOS runner。

## 检测面（红队用）

| 规则 | 是否触发 |
|---|---|
| 越狱检测 | 不触发 |
| dylib 注入枚举 | 不触发 |
| Frida 扫描 | 不触发 |
| ptrace 自检 | 不触发 |
| 内存哈希 | 不触发 |
| UIScreen.isCaptured | 进程内采集不触发 |
| HID 外设枚举 | GCVirtualController 会触发 |
| FLAG_SECURE | **触发则失效** |
| 服务端行为模型 | **触发**（开火精度/反应时间/爆头率） |
