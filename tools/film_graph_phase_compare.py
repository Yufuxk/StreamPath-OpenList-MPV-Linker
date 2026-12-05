"""比较影片关系图谱标题区在 1/8 物理像素平移下的栅格化稳定性。

用法：
    python tools/film_graph_phase_compare.py BASE.json CANDIDATE.json [--out DIR]

输入为 film_graph_profile.dart 的 `phase` 模式写出的 JSON 与同目录 PNG。
输出针对两种实现的逐帧统计：像素值随相位的线性拟合残差（越小说明字形
不再随亚像素相位改变形状）、相邻相位残差、文字区锐度，以及放大对比图。
"""

from __future__ import annotations

import argparse
import json
import pathlib

import numpy as np
from PIL import Image, ImageDraw


def load_shots(path: pathlib.Path) -> tuple[dict, list[dict]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    shots = []
    for shot in data["shots"]:
        image = np.asarray(
            Image.open(path.parent / shot["png"]).convert("L"), dtype=np.float64
        )
        shots.append(
            {
                "name": shot["name"],
                "image": image,
                "card": shot["card"],
            }
        )
    return data, shots


def bilinear_shift(image: np.ndarray, dy: float, dx: float) -> np.ndarray:
    """把图像平移 (dy, dx) 后重新采样，边缘用复制填充。"""
    height, width = image.shape
    iy, ix = int(np.floor(dy)), int(np.floor(dx))
    fy, fx = dy - iy, dx - ix
    pad = np.pad(image, ((2, 2), (2, 2)), mode="edge")
    ys = np.arange(height) + iy + 2
    xs = np.arange(width) + ix + 2
    a = pad[ys[:, None], xs[None, :]]
    b = pad[ys[:, None], (xs + 1)[None, :]]
    c = pad[(ys + 1)[:, None], xs[None, :]]
    d = pad[(ys + 1)[:, None], (xs + 1)[None, :]]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy


def align(shots: list[dict]) -> list[np.ndarray]:
    """把每帧按卡片位移对齐回第 0 帧的坐标。"""
    base = shots[0]["card"]
    aligned = []
    for shot in shots:
        card = shot["card"]
        dx = base["left"] - card["left"]
        dy = base["top"] - card["top"]
        aligned.append(bilinear_shift(shot["image"], dy, dx))
    return aligned


def text_roi(card: dict, images: list[np.ndarray]) -> tuple[int, int, int, int]:
    scale = card["width"] / 144.0
    left = card["left"] + 9 * scale
    right = card["left"] + 135 * scale
    top = card["top"] + (216 - 12 - 80) * scale
    bottom = card["top"] + (216 - 12) * scale
    x0, x1 = int(np.floor(left)), int(np.ceil(right))
    y0, y1 = int(np.floor(top)), int(np.ceil(bottom))
    band = np.maximum.reduce([image[y0:y1, x0:x1] for image in images])
    rows = np.where((band > 110).sum(axis=1) > 0)[0]
    cols = np.where((band > 110).sum(axis=0) > 0)[0]
    if rows.size == 0 or cols.size == 0:
        raise SystemExit("text ROI not found")
    return (
        x0 + int(cols[0]),
        y0 + int(rows[0]),
        x0 + int(cols[-1]) + 1,
        y0 + int(rows[-1]) + 1,
    )


def metrics(images: list[np.ndarray], roi: tuple[int, int, int, int]) -> dict:
    x0, y0, x1, y1 = roi
    stack = np.stack([image[y0:y1, x0:x1] for image in images])
    count = stack.shape[0]
    center = np.arange(count, dtype=np.float64) - (count - 1) / 2
    mean = stack.mean(axis=0)
    slope = (stack * center[:, None, None]).sum(axis=0) / (center**2).sum()
    predicted = mean[None, :, :] + slope[None, :, :] * center[:, None, None]
    residual = np.sqrt(((stack - predicted) ** 2).mean(axis=0))
    lit = stack.max(axis=0) > 110
    steps = np.sqrt(((stack[1:] - stack[:-1]) ** 2).mean(axis=(1, 2)))
    base = stack[0]
    gradient = np.zeros_like(base)
    gradient[:, :-1] += np.abs(np.diff(base, axis=1))
    gradient[:-1, :] += np.abs(np.diff(base, axis=0))
    # 只统计横向强边缘：海报是横向色带，标题笔画才有明显的水平梯度。
    horizontal = np.zeros_like(base)
    horizontal[:, :-1] = np.abs(np.diff(base, axis=1))
    text = (horizontal > 25) & (base > 120)
    return {
        "linearFitMean": float(residual[lit].mean()),
        "linearFitP95": float(np.percentile(residual[lit], 95)),
        "linearFitMax": float(residual[lit].max()),
        "stepRms": [float(value) for value in steps],
        "stepRmsMean": float(steps.mean()),
        "sharpness": float(gradient[lit].mean()),
        "textSharpness": float(horizontal[text].mean()) if text.any() else 0.0,
        "textEdgePixels": int(text.sum()),
        "textLuminance": float(base[base > 150].mean()) if (base > 150).any() else 0.0,
        "peak": float(base.max()),
        "litPixels": int(lit.sum()),
        "roi": [int(v) for v in roi],
    }


def strip(images: list[np.ndarray], roi: tuple[int, int, int, int], path: pathlib.Path, title: str) -> None:
    x0, y0, x1, y1 = roi
    crops = [Image.fromarray(image[y0:y1, x0:x1].astype(np.uint8)) for image in images]
    width, height = crops[0].size
    zoom = 3
    out = Image.new("RGB", (width * zoom, (height * zoom + 4) * len(crops)), (24, 24, 24))
    draw = ImageDraw.Draw(out)
    for index, crop in enumerate(crops):
        out.paste(crop.resize((width * zoom, height * zoom), Image.NEAREST), (0, index * (height * zoom + 4)))
    draw.text((4, 2), title, fill=(255, 96, 96))
    out.save(path)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("baseline", type=pathlib.Path)
    parser.add_argument("candidate", type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path, default=None)
    args = parser.parse_args()
    out = args.out or args.candidate.parent
    out.mkdir(parents=True, exist_ok=True)
    report = {}
    for key, path in (("baseline", args.baseline), ("candidate", args.candidate)):
        data, shots = load_shots(path)
        report[key] = {"dpr": data.get("dpr"), "axes": {}}
        for axis in ("x", "y"):
            selected = [shot for shot in shots if shot["name"].startswith(axis)]
            selected.sort(key=lambda shot: int(shot["name"][1:]))
            aligned = align(selected)
            roi = text_roi(selected[0]["card"], aligned)
            report[key]["axes"][axis] = metrics(aligned, roi)
            strip(aligned, roi, out / f"strip-{key}-{axis}.png", f"{key}-{axis}")
            # 相邻相位差分放大图
            x0, y0, x1, y1 = roi
            diffs = [
                np.abs(aligned[i + 1][y0:y1, x0:x1] - aligned[i][y0:y1, x0:x1])
                for i in range(len(aligned) - 1)
            ]
            stacked = np.concatenate([np.clip(d * 5, 0, 255) for d in diffs], axis=0)
            image = Image.fromarray(stacked.astype(np.uint8))
            width, height = image.size
            image.resize((width * 3, height * 3), Image.NEAREST).save(
                out / f"diff-{key}-{axis}.png"
            )
    print(json.dumps(report, indent=2, ensure_ascii=False))
    (out / "phase-report.json").write_text(
        json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8"
    )
    for axis in ("x", "y"):
        base = report["baseline"]["axes"][axis]
        cand = report["candidate"]["axes"][axis]
        print(
            f"{axis}: linearFit {base['linearFitMean']:.2f} -> {cand['linearFitMean']:.2f} "
            f"({(cand['linearFitMean'] / base['linearFitMean'] - 1) * 100:+.0f}%)  "
            f"stepRms {base['stepRmsMean']:.2f} -> {cand['stepRmsMean']:.2f}  "
            f"sharpness {base['sharpness']:.1f} -> {cand['sharpness']:.1f}"
        )


if __name__ == "__main__":
    main()
