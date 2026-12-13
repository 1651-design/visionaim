#!/bin/bash
# =============================================================================
# iOS 一键构建：从源码到可安装 IPA
# 必须在 macOS 上跑（Xcode 是唯一能产出 iOS Mach-O 二进制的工具链）
#
# 用法：
#   ./build_ios.sh                    # 自动探测签名方式
#   ./build_ios.sh --team ABCDE12345  # 指定开发团队
#   ./build_ios.sh --unsigned         # 只出未签名 IPA，交给签名服务
#   ./build_ios.sh --model 640        # 同时转 CoreML 并塞进 App
#
# 产物：dist/VisionAim.ipa
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

RED='\033[0;31m'; GRN='\033[0;32m'; YEL='\033[0;33m'; NC='\033[0m'
info() { echo -e "${GRN}[+]${NC} $*"; }
warn() { echo -e "${YEL}[!]${NC} $*"; }
die()  { echo -e "${RED}[x]${NC} $*"; exit 1; }

TEAM=""
UNSIGNED=0
MODEL_SIZE=""
MODEL_PATH=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --team)     TEAM="$2"; shift 2 ;;
        --unsigned) UNSIGNED=1; shift ;;
        --model)    MODEL_SIZE="$2"; shift 2 ;;
        --model-path) MODEL_PATH="$2"; shift 2 ;;
        -h|--help)  sed -n '2,20p' "$0"; exit 0 ;;
        *) die "未知参数 $1" ;;
    esac
done

# ---------------------------------------------------------------- 0. 环境检查
info "检查环境"
[[ "$(uname)" == "Darwin" ]] || die "必须在 macOS 上运行（当前 $(uname)）"

if ! xcode-select -p >/dev/null 2>&1; then
    die "没装 Xcode 命令行工具。执行: xcode-select --install"
fi
info "Xcode $(xcodebuild -version 2>/dev/null | head -1)"

command -v xcodegen >/dev/null 2>&1 || {
    warn "缺 xcodegen，尝试用 brew 安装"
    command -v brew >/dev/null 2>&1 || die "没装 Homebrew。先装: https://brew.sh"
    brew install xcodegen
}

# ---------------------------------------------------------------- 1. 模型
if [[ -n "$MODEL_SIZE" || -n "$MODEL_PATH" ]]; then
    info "转换模型到 CoreML"
    SRC="${MODEL_PATH:-$HOME/models/${MODEL_SIZE}.onnx}"
    [[ -f "$SRC" ]] || die "找不到模型: $SRC"

    python3 -c "import coremltools" 2>/dev/null || {
        warn "装 coremltools（约 200MB，首次较慢）"
        python3 -m pip install --quiet coremltools onnx onnxruntime
    }

    OUT="Sources/VisionAim.mlpackage"
    python3 convert_coreml.py --model "$SRC" --out "$OUT"
    info "模型 -> $OUT"
fi

# ---------------------------------------------------------------- 2. 工程
info "生成 Xcode 工程"
xcodegen generate --quiet

# ---------------------------------------------------------------- 3. 编译
info "编译（Release / arm64）"
BUILD_ARGS=(
    -project VisionAim.xcodeproj
    -scheme VisionAim
    -configuration Release
    -sdk iphoneos
    -derivedDataPath build
    ARCHS=arm64
    ONLY_ACTIVE_ARCH=NO
    ENABLE_BITCODE=NO
)

if [[ $UNSIGNED -eq 1 ]]; then
    warn "未签名模式：产物需交给签名服务"
    BUILD_ARGS+=(
        CODE_SIGNING_ALLOWED=NO
        CODE_SIGNING_REQUIRED=NO
        CODE_SIGN_IDENTITY=""
    )
else
    if [[ -n "$TEAM" ]]; then
        info "签名团队 $TEAM（自动查找证书）"
        BUILD_ARGS+=(
            DEVELOPMENT_TEAM="$TEAM"
            CODE_SIGN_STYLE=Automatic
            -allowProvisioningUpdates
        )
    else
        # 自动探测本机可用团队
        DETECTED=$(security find-identity -v -p codesigning 2>/dev/null \
                   | grep -oE '[0-9A-F]{10}' | head -1 || true)
        if [[ -n "$DETECTED" ]]; then
            info "自动探测到团队 $DETECTED"
            BUILD_ARGS+=(
                DEVELOPMENT_TEAM="$DETECTED"
                CODE_SIGN_STYLE=Automatic
                -allowProvisioningUpdates
            )
        else
            warn "没找到签名证书，回退到未签名模式"
            UNSIGNED=1
            BUILD_ARGS+=(
                CODE_SIGNING_ALLOWED=NO
                CODE_SIGNING_REQUIRED=NO
                CODE_SIGN_IDENTITY=""
            )
        fi
    fi
fi

xcodebuild "${BUILD_ARGS[@]}" build | tail -20

APP="build/Build/Products/Release-iphoneos/VisionAim.app"
[[ -d "$APP" ]] || die "编译产物不存在: $APP"
info "产物 $APP"

# ---------------------------------------------------------------- 4. 打包 IPA
info "打包 IPA"
mkdir -p dist
rm -rf Payload dist/VisionAim.ipa
mkdir -p Payload
cp -R "$APP" Payload/
# 清掉扩展属性，否则签名工具可能报错
xattr -cr Payload 2>/dev/null || true
(cd . && zip -qry dist/VisionAim.ipa Payload)
rm -rf Payload

SIZE=$(du -h dist/VisionAim.ipa | cut -f1)
SHA=$(shasum -a 256 dist/VisionAim.ipa | cut -d' ' -f1)
info "IPA  dist/VisionAim.ipa  $SIZE"
info "sha256  $SHA"

# ---------------------------------------------------------------- 5. 验证
info "验证包结构"
unzip -l dist/VisionAim.ipa | head -20
echo
if unzip -l dist/VisionAim.ipa | grep -q "Payload/VisionAim.app/Info.plist"; then
    info "结构正确：Payload/VisionAim.app/Info.plist 存在"
else
    die "结构错误：缺 Info.plist"
fi

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" \
            "$APP/Info.plist" 2>/dev/null || echo "?")
info "Bundle ID  $BUNDLE_ID"

# ---------------------------------------------------------------- 6. 安装
echo
echo "================================================================"
echo "下一步：装到 iPhone"
echo "================================================================"

if [[ $UNSIGNED -eq 1 ]]; then
    cat <<EOF
【未签名 IPA -> 交给签名服务（你说的万能签名）】
  1. 上传 dist/VisionAim.ipa 到你的签名服务
  2. Bundle ID 填：$BUNDLE_ID
  3. 拿签名后的 ipa，iPhone Safari 打开链接安装
  4. 设置 -> 通用 -> VPN与设备管理 -> 信任证书

【或本地免费签（7 天有效）】
  # 需要 iPhone 已连接并信任此电脑
  ios-deploy --bundle "$APP"
  # 或
  xcodebuild -project VisionAim.xcodeproj -scheme VisionAim \\
      -destination 'platform=iOS,id=<UDID>' -allowProvisioningUpdates test
EOF
else
    cat <<EOF
【已签名，直接装】
  # 方式 1：Xcode 直接跑（最快）
  open VisionAim.xcodeproj
  # 选你的设备 -> Cmd+R

  # 方式 2：命令行
  ios-deploy --bundle "$APP"
  # 没装的话: brew install ios-deploy

  # 方式 3：导出 ipa 用 Apple Configurator / 爱思助手
  open dist/

装完在 iPhone 上：
  设置 -> 通用 -> VPN与设备管理 -> 信任开发者
EOF
fi

echo
echo "App 内操作："
echo "  1. 加载模型（把 .mlpackage 用 iTunes 文件共享拖进 Documents）"
echo "  2. 点「开始」"
echo
info "完成"
