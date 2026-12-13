"""ONNX -> CoreML 转换（coremltools 9.x 版本）。

**重要：coremltools 9.0 移除了 ONNX 直转支持。**
实测报错：
  ValueError: Unrecognized value of argument "source": onnx.
  It must be one of ["auto", "tensorflow", "pytorch", "milinternal"].

所以必须走 ONNX -> PyTorch -> CoreML 两跳：
  onnx --[onnx2torch]--> torch.nn.Module --[ct.convert]--> .mlpackage

在 Mac 上跑：
  pip install coremltools onnx onnx2torch torch
  python convert_coreml.py --model 640.onnx --out VisionAim640.mlpackage

Linux 上也能跑（coremltools 有 manylinux wheel），但产物要在 Mac 上验证。
"""
from __future__ import annotations

import argparse
import os
import sys

import numpy as np


def convert_via_torch(onnx_path, out_path, imgsz=None, quantize=False,
                      verbose=True):
    """ONNX -> PyTorch -> CoreML。

    为什么要两跳：
      coremltools 9.x 不再接受 source="onnx"。
      onnx2torch 把 ONNX 图翻译成等价的 torch.nn.Module，
      再用 coremltools 的 pytorch 路径转换。
    """
    import coremltools as ct
    import onnx
    import torch
    from onnx2torch import convert as o2t_convert

    # ---- 读输入尺寸
    m = onnx.load(onnx_path)
    dims = [d.dim_value for d in m.graph.input[0].type.tensor_type.shape.dim]
    S = imgsz or (dims[2] if len(dims) >= 4 else 640)
    if verbose:
        print(f"[1/5] 模型 {os.path.basename(onnx_path)}")
        print(f"      输入 shape={dims}  用 imgsz={S}")

    # ---- ONNX -> torch
    if verbose:
        print("[2/5] ONNX -> PyTorch (onnx2torch)")
    torch_model = o2t_convert(onnx_path)
    torch_model.eval()

    # ---- 验证 torch 版与 ONNX 输出一致（同一份权重，只验形状）
    dummy = torch.zeros(1, 3, S, S, dtype=torch.float32)
    with torch.no_grad():
        y = torch_model(dummy)
    if isinstance(y, (list, tuple)):
        y = y[0]
    if verbose:
        print(f"      torch 输出 shape={tuple(y.shape)}  dtype={y.dtype}")

    # ---- torch -> CoreML
    if verbose:
        print("[3/5] PyTorch -> CoreML (MLProgram / FLOAT16)")
    mlmodel = ct.convert(
        torch.jit.trace(torch_model, dummy),
        inputs=[ct.TensorType(name="images",
                              shape=(1, 3, S, S),
                              dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS15,
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
    )

    mlmodel.short_description = f"YOLO26 三角洲手游 检测 imgsz={S}"
    mlmodel.author = "redteam"
    mlmodel.version = "1.0"
    mlmodel.input_description["images"] = "RGB NCHW float32, letterbox 到 imgsz"
    # 输出名不能写死：coremltools 会把源模型输出重命名成 var_<id>，
    # 具体 id 随模型图变化。按 spec 里的实际名字设描述，否则抛
    # AttributeError: No feature with name var_1.
    try:
        spec = mlmodel.get_spec()
        outs = [o.name for o in spec.description.output]
        if outs:
            mlmodel.output_description[outs[0]] = \
                "300x6: x1,y1,x2,y2,conf,cls (相对 imgsz)"
            if verbose:
                print(f"      输出名 {outs}")
    except Exception as e:
        if verbose:
            print(f"      设输出描述跳过: {e}")

    if verbose:
        print("[4/5] 保存")
    mlmodel.save(out_path)
    if verbose:
        print(f"      -> {out_path}")
        sz = sum(os.path.getsize(os.path.join(dp, f))
                 for dp, _, fs in os.walk(out_path) for f in fs)
        print(f"      大小 {sz / 1e6:.1f} MB")

    # ---- int8 量化（可选）
    if quantize:
        if verbose:
            print("[4.5] int8 量化")
        from coremltools.optimize.coreml import (OpLinearQuantizerConfig,
                                                 OptimizationConfig,
                                                 linear_quantize_weights)
        cfg = OptimizationConfig(
            global_config=OpLinearQuantizerConfig(
                mode="linear_symmetric", dtype="int8",
                granularity="per_channel"))
        q = linear_quantize_weights(mlmodel, cfg)
        qp = out_path.replace(".mlpackage", "_int8.mlpackage")
        q.save(qp)
        if verbose:
            print(f"      -> {qp}")

    # ---- 验证
    if verbose:
        print("[5/5] 验证")
    try:
        loaded = ct.models.MLModel(out_path)
        spec = loaded.get_spec()
        print(f"      输入 {[i.name for i in spec.description.input]}")
        print(f"      输出 {[o.name for o in spec.description.output]}")
        r = loaded.predict({"images": np.zeros((1, 3, S, S), np.float32)})
        k = list(r.keys())[0]
        arr = np.array(r[k])
        print(f"      实跑 {k} -> {arr.shape}")
    except Exception as e:
        print(f"      验证跳过（{type(e).__name__}）: {e}")

    print("\n完成。把 .mlpackage 拖进 Xcode 工程，或用 iTunes 文件共享放进 Documents。")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True,
                    help="onnx 路径，或 128/256/320/416/640/960")
    ap.add_argument("--out", required=True, help="输出 .mlpackage")
    ap.add_argument("--imgsz", type=int, default=None)
    ap.add_argument("--quantize", action="store_true")
    a = ap.parse_args()

    path = a.model
    if not os.path.exists(path):
        for cand in (f"{path}.onnx",
                     os.path.join("models", f"{path}.onnx"),
                     os.path.join(os.path.expanduser("~"), "models", f"{path}.onnx"),
                     os.path.join("..", "models", f"{path}.onnx")):
            if os.path.exists(cand):
                path = cand
                break
        else:
            print(f"找不到模型: {a.model}")
            return 1

    try:
        import coremltools
    except ImportError:
        print("缺 coremltools: pip install coremltools onnx onnx2torch torch")
        return 1

    print(f"coremltools {coremltools.__version__}")
    return convert_via_torch(path, a.out, a.imgsz, a.quantize)


if __name__ == "__main__":
    sys.exit(main())
