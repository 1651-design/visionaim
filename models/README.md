# 模型目录

构建时会读 `models/<尺寸>.onnx` 并转成 CoreML 打进 App。

支持的尺寸：128 / 256 / 320 / 416 / 640 / 960

也可以不放模型，App 装好后用 iTunes 文件共享把 .mlpackage 拖进 Documents。
