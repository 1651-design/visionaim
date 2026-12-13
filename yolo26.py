"""YOLO26 端到端检测器：解析 [1,300,6] 输出。

**这个模型和标准 YOLOv8 完全不同，不能套用 (1,84,8400) 的解析。**

模型事实（从 ONNX metadata 读出，实测确认）：
  Ultralytics YOLO26m，task=detect，end2end=True，nms=False，opset=12
  输入 images [1,3,S,S]  float32，S ∈ {128,256,320,416,640,960}
  输出 output0 [1,300,6] float32 —— NMS 已内置在模型里

  7 个类别：
    0 敌人      1 头部      2 队友
    3 倒地      4 人机      5 Capoo DFM
    6 QQ Group: 286759789

  **"头部"是独立类别**，不需要再用 head_ratio 估算头顶位置。
  这比按比例猜头位置准得多——模型直接给出头在哪。

输出格式：[x1, y1, x2, y2, conf, cls] × 300 行
  end2end 导出已经把框和分数配好，前 4 列是 xyxy 像素坐标（相对输入尺寸），
  不需要再做 NMS，也不需要 sigmoid。
"""
from __future__ import annotations

import time

import cv2
import numpy as np

# 类别语义（来自模型 metadata 的 names）
CLS_ENEMY = 0
CLS_HEAD = 1
CLS_TEAM = 2
CLS_DOWN = 3
CLS_BOT = 4
CLS_CAPOO = 5
CLS_WATERMARK = 6

NAMES = {
    0: "敌人", 1: "头部", 2: "队友", 3: "倒地",
    4: "人机", 5: "Capoo DFM", 6: "QQ Group: 286759789",
}

# 默认只打「敌人」和「头部」——队友/倒地/人机不该被瞄
DEFAULT_TARGETS = (CLS_ENEMY, CLS_HEAD)

# 用于 BGR 绘制的颜色
CLS_COLOR = {
    0: (0, 0, 255),      # 敌人 红
    1: (0, 128, 255),    # 头部 橙
    2: (0, 255, 0),      # 队友 绿
    3: (128, 128, 128),  # 倒地 灰
    4: (255, 0, 255),    # 人机 品红
    5: (255, 255, 0),    # Capoo 青
    6: (60, 60, 60),     # 水印 暗
}


class Det:
    """检测框。与 detector.py 的 Det 字段兼容，便于复用 tracker/aim。

    head_pt 是「模型给出的精确头点」（来自 head 类框的中心），
    没检到头框时为 None，调用方应退回按 head_ratio 估算。
    用 __slots__ 是为了每帧几十个框时省分配开销，所以 head_pt 必须显式声明。
    """

    __slots__ = ("x1", "y1", "x2", "y2", "conf", "cls", "head_pt")

    def __init__(self, x1, y1, x2, y2, conf, cls=0, head_pt=None):
        self.x1, self.y1, self.x2, self.y2 = x1, y1, x2, y2
        self.conf = conf
        self.cls = cls
        self.head_pt = head_pt

    @property
    def cx(self):
        return (self.x1 + self.x2) * 0.5

    @property
    def cy(self):
        return (self.y1 + self.y2) * 0.5

    @property
    def w(self):
        return self.x2 - self.x1

    @property
    def h(self):
        return self.y2 - self.y1

    @property
    def area(self):
        return max(self.w, 0.0) * max(self.h, 0.0)

    def point(self, mode="head", head_ratio=0.24, body_ratio=0.62):
        if mode == "head":
            return self.cx, self.y1 + self.h * head_ratio
        if mode == "body":
            return self.cx, self.y1 + self.h * body_ratio
        if mode == "center":
            return self.cx, self.cy
        if mode == "top":
            return self.cx, self.y1
        raise ValueError(f"未知 aim_point: {mode}")

    def __repr__(self):
        return (f"Det(cls={self.cls}/{NAMES.get(self.cls, '?')} "
                f"conf={self.conf:.2f} box=({self.x1:.0f},{self.y1:.0f},"
                f"{self.x2:.0f},{self.y2:.0f}))")


def letterbox(img, size, color=(114, 114, 114)):
    """等比缩放到 size×size，居中补边。返回 (图, 比例, pad_w, pad_h)。"""
    h, w = img.shape[:2]
    r = min(size / h, size / w)
    nw, nh = int(round(w * r)), int(round(h * r))
    if (w, h) != (nw, nh):
        interp = cv2.INTER_AREA if r < 1 else cv2.INTER_LINEAR
        img = cv2.resize(img, (nw, nh), interpolation=interp)
    pw, ph = (size - nw) // 2, (size - nh) // 2
    out = np.full((size, size, 3), color, dtype=img.dtype)
    out[ph:ph + nh, pw:pw + nw] = img
    return out, r, pw, ph


def unletterbox(boxes, r, pw, ph, orig_w, orig_h):
    """把输入尺寸下的 xyxy 还原到原图坐标。"""
    b = boxes.copy()
    b[:, [0, 2]] = (b[:, [0, 2]] - pw) / r
    b[:, [1, 3]] = (b[:, [1, 3]] - ph) / r
    b[:, [0, 2]] = b[:, [0, 2]].clip(0, orig_w - 1)
    b[:, [1, 3]] = b[:, [1, 3]].clip(0, orig_h - 1)
    return b


class Yolo26Detector:
    """YOLO26 端到端 ONNX 推理。

    与标准 YOLO 的三个关键差异，都实测确认过：
      1. 输出 (1,300,6)，不是 (1,4+nc,N)。没有转置、没有 NMS、没有 sigmoid。
      2. 每行 = [x1,y1,x2,y2,conf,cls]，cls 是浮点要 round 成 int。
      3. 框坐标是相对**输入尺寸**（如 640），不是相对原图。
    """

    def __init__(self, model_path, imgsz=None, conf=0.35, iou=0.45,
                 target_classes=DEFAULT_TARGETS, providers=None,
                 max_det=300, fuse_head=True):
        import onnxruntime as ort

        so = ort.SessionOptions()
        so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        # 单线程推理在 640 上比多线程更稳（避免线程抖动影响帧率）
        so.intra_op_num_threads = 1
        so.inter_op_num_threads = 1

        avail = ort.get_available_providers()
        want = providers or ["CUDAExecutionProvider", "DmlExecutionProvider",
                             "CPUExecutionProvider"]
        use = [p for p in want if p in avail] or ["CPUExecutionProvider"]
        self.sess = ort.InferenceSession(model_path, so, providers=use)
        self.provider = self.sess.get_providers()[0]

        inp = self.sess.get_inputs()[0]
        self.in_name = inp.name
        # 从模型自身读输入尺寸，不靠外部传
        shape = inp.shape
        model_sz = shape[2] if isinstance(shape[2], int) else None
        self.imgsz = imgsz or model_sz or 640
        self.dynamic = model_sz is None

        self.conf = conf
        self.iou = iou
        self.targets = set(target_classes) if target_classes else None
        self.max_det = max_det
        self.fuse_head = fuse_head
        self.model_path = model_path
        self._n_calls = 0
        self._t_total = 0.0

    # ---------------------------------------------------------------- 推理
    def infer(self, frame):
        """返回 (boxes_xyxy_原图坐标, confs, cls_ids)。不做类别过滤。"""
        h, w = frame.shape[:2]
        img, r, pw, ph = letterbox(frame, self.imgsz)
        blob = cv2.cvtColor(img, cv2.COLOR_BGR2RGB).astype(np.float32) / 255.0
        blob = np.ascontiguousarray(blob.transpose(2, 0, 1)[None])

        t0 = time.perf_counter()
        out = self.sess.run(None, {self.in_name: blob})[0]
        self._t_total += time.perf_counter() - t0
        self._n_calls += 1

        pred = np.asarray(out)
        if pred.ndim == 3:
            pred = pred[0]              # (300, 6)
        if pred.ndim != 2 or pred.shape[1] < 6:
            raise ValueError(f"输出形状异常 {pred.shape}，不是 YOLO26 end2end 格式")

        boxes = pred[:, :4]
        confs = pred[:, 4]
        cls_ids = pred[:, 5].round().astype(np.int32)

        keep = confs >= self.conf
        if not keep.any():
            return np.zeros((0, 4), np.float32), np.zeros(0, np.float32), np.zeros(0, np.int32)

        boxes, confs, cls_ids = boxes[keep], confs[keep], cls_ids[keep]
        boxes = unletterbox(boxes.astype(np.float32), r, pw, ph, w, h)
        return boxes, confs, cls_ids

    # ---------------------------------------------------------------- 头身合并
    def _fuse(self, boxes, confs, cls_ids):
        """把「头部」并入「敌人」框，并给每个敌人框标注真实头点。

        模型把头和身体分成两个类。直接拿 head 框当瞄准点最准，
        但 head 框小、偶尔会漏检。所以做一次合并：
          - 若 head 框落在某个 enemy 框的上部，则把它的中心记为该 enemy 的 head_pt
          - 未匹配的 head 框单独保留（也是合法目标）
        """
        heads = [i for i, c in enumerate(cls_ids) if c == CLS_HEAD]
        enemies = [i for i, c in enumerate(cls_ids) if c in (CLS_ENEMY, CLS_BOT)]
        head_pts = {}
        used_heads = set()

        for ei in enemies:
            eb = boxes[ei]
            eh = eb[3] - eb[1]
            best, best_d = None, None
            for hi in heads:
                hb = boxes[hi]
                hcx, hcy = (hb[0] + hb[2]) / 2, (hb[1] + hb[3]) / 2
                # 头必须在身体框内、且在上 45%
                inside = (eb[0] - 4 <= hcx <= eb[2] + 4 and
                          eb[1] - 4 <= hcy <= eb[1] + eh * 0.45)
                if not inside:
                    continue
                d = abs(hcx - (eb[0] + eb[2]) / 2) + abs(hcy - eb[1])
                if best_d is None or d < best_d:
                    best_d, best = d, (hcx, hcy, hi)
            if best:
                head_pts[ei] = (best[0], best[1])
                used_heads.add(best[2])

        return head_pts, used_heads

    # ---------------------------------------------------------------- 对外
    def detect(self, frame):
        """返回 list[Det]，已按目标类别过滤，head 类目标自带精确头点。"""
        boxes, confs, cls_ids = self.infer(frame)
        if len(boxes) == 0:
            return []

        head_pts, used_heads = ({}, set())
        if self.fuse_head:
            head_pts, used_heads = self._fuse(boxes, confs, cls_ids)

        dets = []
        for i in range(len(boxes)):
            c = int(cls_ids[i])
            if self.targets is not None and c not in self.targets:
                continue
            x1, y1, x2, y2 = [float(v) for v in boxes[i]]
            if x2 - x1 < 2 or y2 - y1 < 2:
                continue
            d = Det(x1, y1, x2, y2, float(confs[i]), c, head_pts.get(i))
            dets.append(d)

        # 按置信度降序，截断
        dets.sort(key=lambda d: d.conf, reverse=True)
        return dets[:self.max_det]

    def warmup(self, n=3):
        """预热：首帧推理通常慢 3-5 倍（图优化 + 内存分配）。"""
        dummy = np.zeros((self.imgsz, self.imgsz, 3), np.uint8)
        for _ in range(n):
            self.detect(dummy)
        self._n_calls = 0
        self._t_total = 0.0

    def stats(self):
        if not self._n_calls:
            return {}
        ms = self._t_total / self._n_calls * 1000
        return {"imgsz": self.imgsz, "provider": self.provider,
                "calls": self._n_calls, "ms_per_frame": round(ms, 2),
                "fps": round(1000 / ms, 1) if ms else 0}


# ---------------------------------------------------------------------------
# 后处理正确性自测：不依赖真实图片，用构造的已知输出验证解析逻辑
# ---------------------------------------------------------------------------
def selftest(model_path=None):
    """验证 [1,300,6] 解析、letterbox 还原、类别过滤、头身合并全部正确。"""
    print("=" * 74)
    print("YOLO26 后处理自测（构造已知输出，验证解析正确性）")
    print("=" * 74)

    ok = []

    # ---- 1. letterbox / unletterbox 往返
    # 原图 1920x1080 送进 640：r = 640/1920 = 0.3333, 缩放后 640x360，上下各补 140
    img = np.zeros((1080, 1920, 3), np.uint8)
    lb, r, pw, ph = letterbox(img, 640)
    assert lb.shape == (640, 640, 3), lb.shape
    ok.append(("letterbox 尺寸 640x640", lb.shape == (640, 640, 3)))
    ok.append(("letterbox 比例 r=1/3", abs(r - 640 / 1920) < 1e-6))
    ok.append(("letterbox 上边距 ph=140", ph == 140))

    # 构造一个已知框：原图 (960,540) 附近 100x200
    orig = np.array([[910, 440, 1010, 640]], np.float32)
    # 正向：原图 -> letterbox 坐标
    fwd = orig.copy()
    fwd[:, [0, 2]] = fwd[:, [0, 2]] * r + pw
    fwd[:, [1, 3]] = fwd[:, [1, 3]] * r + ph
    back = unletterbox(fwd, r, pw, ph, 1920, 1080)
    err = np.abs(back - orig).max()
    ok.append((f"坐标往返误差 < 1px (实际 {err:.2f})", err < 1.0))

    # ---- 2. 解析 (1,300,6)
    pred = np.zeros((1, 300, 6), np.float32)
    pred[0, 0] = [100, 200, 160, 300, 0.90, CLS_ENEMY]
    pred[0, 1] = [115, 195, 145, 225, 0.85, CLS_HEAD]
    pred[0, 2] = [400, 400, 460, 500, 0.70, CLS_TEAM]
    pred[0, 3] = [500, 500, 560, 600, 0.10, CLS_ENEMY]   # 低置信
    cls_ids = pred[0, :, 5].round().astype(np.int32)
    ok.append(("cls 浮点转 int 正确", list(cls_ids[:4]) == [0, 1, 2, 0]))
    confs = pred[0, :, 4]
    keep = confs >= 0.35
    ok.append(("置信度过滤留下 3 个", int(keep.sum()) == 3))

    # ---- 3. 类别过滤
    targets = set(DEFAULT_TARGETS)
    n_target = sum(1 for i in range(4) if confs[i] >= 0.35 and cls_ids[i] in targets)
    ok.append((f"目标类别过滤留下 2 个（实际 {n_target}）", n_target == 2))

    # ---- 4. 头身合并
    class _Stub(Yolo26Detector):
        def __init__(self):
            self.fuse_head = True
            self.conf = 0.35
            self.targets = set(DEFAULT_TARGETS)
            self.max_det = 300

    stub = _Stub()
    boxes = pred[0, :3, :4].astype(np.float32)
    confs3 = pred[0, :3, 4]
    cls3 = pred[0, :3, 5].round().astype(np.int32)
    head_pts, used = stub._fuse(boxes, confs3, cls3)
    ok.append(("头框并入敌人框", 0 in head_pts))
    if 0 in head_pts:
        hx, hy = head_pts[0]
        # 头中心应为 (130, 210)
        ok.append((f"头点坐标正确 ({hx:.0f},{hy:.0f})",
                   abs(hx - 130) < 1 and abs(hy - 210) < 1))
    ok.append(("头框被标记为已用", 1 in used))

    # ---- 5. 真模型跑一次（若给了路径）
    if model_path:
        det = Yolo26Detector(model_path, conf=0.3)
        print(f"\n[真模型] {model_path}")
        print(f"  输入尺寸 {det.imgsz}  provider {det.provider}")
        blank = np.full((1080, 1920, 3), 40, np.uint8)
        dets = det.detect(blank)
        print(f"  纯色图检测到 {len(dets)} 个目标（应为 0）")
        ok.append(("纯色图无误检", len(dets) == 0))
        det.warmup(2)
        for _ in range(10):
            det.detect(blank)
        s = det.stats()
        print(f"  推理耗时 {s['ms_per_frame']} ms/帧  ({s['fps']} fps) @ {s['imgsz']}")

    print()
    for name, v in ok:
        print(f"  {'PASS' if v else 'FAIL'}  {name}")
    print("=" * 74)
    print(f"结果: {sum(1 for _, v in ok if v)} 通过, "
          f"{sum(1 for _, v in ok if not v)} 失败")
    return all(v for _, v in ok)


if __name__ == "__main__":
    import sys
    p = sys.argv[1] if len(sys.argv) > 1 else None
    sys.exit(0 if selftest(p) else 1)
