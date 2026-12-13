
import argparse
import os
import sys
import numpy as np

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="onnx 路径或 128/256/320/416/640/960")
    ap.add_argument("--out", required=True, help="输出 .mlpackage 路径")
    ap.add_argument("--imgsz", type=int, default=None)
    ap.add_argument("--quantize", action="store_true", help="额外做 int8 量化")
    a = ap.parse_args()

    import coremltools as ct
    import onnx

    path = a.model
    if not os.path.exists(path):
        cand = os.path.join(r"D:\Doubao\三角洲模型\手游模型", f"{path}.onnx")
        # Mac 上换成本地路径
        cand = os.path.join(os.path.expanduser("~"), "models", f"{path}.onnx")
        if os.path.exists(cand):
            path = cand
        else:
            print(f"找不到模型: {a.model}")
            return 1

    # 从 onnx 读输入尺寸
    m = onnx.load(path)
    dims = [d.dim_value for d in m.graph.input[0].type.tensor_type.shape.dim]
    imgsz = a.imgsz or dims[2]
    print(f"[1/4] 模型 {os.path.basename(path)}  输入 {dims}  用 imgsz={imgsz}")

    # 转 CoreML
    print("[2/4] 转换中（MLProgram / FLOAT16）...")
    mlmodel = ct.convert(
        path,
        source="onnx",
        inputs=[ct.TensorType(name="images", shape=(1, 3, imgsz, imgsz),
                              dtype=np.float32)],
        outputs=[ct.TensorType(name="output0", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS15,
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
    )

    mlmodel.short_description = f"YOLO26 三角洲手游 目标检测 imgsz={imgsz}"
    mlmodel.author = "redteam"
    mlmodel.version = "1.0"
    mlmodel.input_description["images"] = "RGB NCHW float32, 已 letterbox 到 imgsz"
    mlmodel.output_description["output0"] = "300x6: x1,y1,x2,y2,conf,cls (相对 imgsz)"

    print("[3/4] 保存")
    mlmodel.save(a.out)
    print(f"      -> {a.out}")

    if a.quantize:
        print("[3.5] int8 量化...")
        from coremltools.optimize.coreml import (OpLinearQuantizerConfig,
                                                 OptimizationConfig,
                                                 linear_quantize_weights)
        cfg = OptimizationConfig(
            global_config=OpLinearQuantizerConfig(
                mode="linear_symmetric", dtype="int8", granularity="per_channel"))
        q = linear_quantize_weights(mlmodel, cfg)
        qpath = a.out.replace(".mlpackage", "_int8.mlpackage")
        q.save(qpath)
        print(f"      -> {qpath}")

    print("[4/4] 验证")
    try:
        import coremltools as ct2
        loaded = ct2.models.MLModel(a.out)
        print("      输入:", loaded.get_spec().description.input)
        print("      输出:", loaded.get_spec().description.output)
        # 用零输入跑一次
        out = loaded.predict({"images": np.zeros((1, 3, imgsz, imgsz), np.float32)})
        k = list(out.keys())[0]
        print(f"      实跑 {k} -> {np.array(out[k]).shape}")
    except Exception as e:
        print(f"      验证跳过: {e}")

    print("\n完成。下一步：")
    print("  1. 把 .mlpackage 拖进 Xcode 工程（会自动编译成 .mlmodelc）")
    print("  2. 或用 iTunes 文件共享拖进 App 的 Documents 目录")
    print("  3. App 里 loadModel() 会自动找 .mlpackage / .mlmodelc")
    return 0

if __name__ == "__main__":
    sys.exit(main())
