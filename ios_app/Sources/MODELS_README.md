# 模型放这里

把转好的 CoreML 模型放到这个目录，文件名 `VisionAim.mlpackage`。

## 怎么转

在 Mac 上：

```bash
pip install coremltools onnx onnxruntime
python convert_coreml.py --model ~/models/640.onnx --out Sources/VisionAim.mlpackage
```

`--model` 可以是 128 / 256 / 320 / 416 / 640 / 960 任一尺寸的 onnx。

## 选哪个尺寸

| 尺寸 | ANE 推理 | 检出数* | 建议 |
|---|---|---|---|
| 128 | ~2-3ms | 82 | 最快，近战 |
| 320 | ~4-6ms | 82 | 平衡 |
| 640 | ~8-15ms | 81 | 最准，远距离 |

*实测于 60 张真实画面，PC CPU 上跑的，ANE 上检出率会略高。

## 不放进工程也行

App 支持从 Documents 目录加载模型：

1. iPhone 连电脑，iTunes / 访达 -> 文件共享 -> VisionAim
2. 把 .mlpackage 拖进去
3. App 里点「加载模型」

这样换模型不用重新编译。
