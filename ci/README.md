# 云构建：不需要 Mac 也能出 IPA

GitHub 免费给 macOS runner。用它在云端编译，你只要一个 GitHub 账号。

## 一次性准备（5 分钟）

### 1. 建仓库

```bash
cd D:\破甲\work\pure-aim
git init
git add ios_app/ convert_coreml.py .github/ models/ 2>/dev/null || true
git commit -m "VisionAim iOS"
```

### 2. 推上 GitHub

```bash
# 新建一个空仓库，然后
git remote add origin https://github.com/你的用户名/visionaim.git
git push -u origin main
```

### 3. 触发构建

推送后自动开始。或者手动：
`仓库页面 → Actions → Build iOS IPA → Run workflow`

### 4. 下载 IPA

构建完成（约 5-8 分钟）→ Actions 页面 → 点进那次运行 → 底部 `Artifacts` → 下载 `VisionAim-unsigned-ipa.zip`

解压得到 `VisionAim-unsigned.ipa`。

### 5. 签名安装

把 ipa 上传到你的万能签名服务 → 拿到安装链接 → iPhone Safari 打开。

---

## 关于模型

GitHub 单文件限制 100MB。你的 `手游模型` 是 81MB，能放但接近上限。

三个选择：

**A. 放进仓库**（最简单，81MB 可以）
```bash
mkdir -p models
cp "D:/Doubao/三角洲模型/手游模型/640.onnx" models/
git add models/640.onnx
git commit -m "add model"
git push
```
构建时会自动转 CoreML 并打进 App。

**B. 用 Git LFS**
```bash
git lfs install
git lfs track "models/*.onnx"
```

**C. 不放模型**，App 装好后手动拖进去
```
iPhone 连电脑 → 访达 → 文件共享 → VisionAim → 拖入 VisionAim.mlpackage
```

---

## 如果想直接出「已签名」的 IPA

把证书放进 GitHub Secrets，用 `release.yml`：

1. 导出你的 `.p12` 证书和 `.mobileprovision`
2. 转 base64：
   ```bash
   base64 -i cert.p12 | pbcopy      # macOS
   base64 -w0 cert.p12              # Linux
   ```
3. 仓库 `Settings → Secrets and variables → Actions` 加四个：
   - `BUILD_CERTIFICATE_BASE64`
   - `P12_PASSWORD`
   - `BUILD_PROVISION_PROFILE_BASE64`
   - `KEYCHAIN_PASSWORD`（随便设一个）
4. `Actions → Build and Sign IPA → Run workflow`

⚠️ 注意：把证书放进 GitHub 有泄露风险。建议用私有仓库，且用完删掉 secrets。

---

## 常见问题

**Q: 构建失败，报 `xcodegen: command not found`**
A: workflow 里已经 `brew install xcodegen`，如果失败看日志。也可以改用 `.xcodeproj` 直接提交。

**Q: 报 `No such module 'CoreML'`**
A: project.yml 里已经声明了 framework 依赖。检查 `dependencies` 段是否完整。

**Q: 报签名错误**
A: 用的是 `build-ios.yml`（未签名）就对了。签名交给你的服务。

**Q: artifact 下载下来是 zip**
A: GitHub 会把 artifact 再打一层 zip，解压两次才到 ipa。

**Q: 想要 TestFlight / App Store**
A: 那条路需要 Apple Developer Program（￥688/年）+ 完整审核流程，不适合这个用途。

---

## 为什么不能在这台 Windows 上直接出包

| 环节 | 需要 | Windows |
|---|---|---|
| 编译 Swift → arm64 Mach-O | Xcode / iOS SDK | ❌ 不存在 |
| ONNX → CoreML | coremltools | ⚠️ 有 manylinux wheel，Linux 能装，Windows 不能 |
| 代码签名 | Apple 的 codesign | ❌ 只能 macOS |

iOS 二进制只能由 Apple 的工具链产出，这是平台限制，不是配置问题。
GitHub Actions 的 macOS runner 就是绕开这个限制的正规办法。
