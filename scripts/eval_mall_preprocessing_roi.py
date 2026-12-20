"""Evaluate zero-dependency brightness normalization (pure Kotlin/Swift-compatible),
CLAHE upper-bound, upper-half signage ROI, dual-channel fusion, and blur gating
across 6 Hong Kong shopping mall POV videos (720 frames).

Only anonymized numeric metrics are written to the output JSON.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import time

from ai_edge_litert.interpreter import Interpreter
import cv2
import numpy as np

EXPECTED_MODEL_SHA256 = (
    "bbbb4c51a55a53905af1daec995ca1aae355046f8839bb8c9f5ce9271394bc40"
)


def load_embedder(model_path: Path) -> Interpreter:
    raw = model_path.read_bytes()
    actual = hashlib.sha256(raw).hexdigest()
    if actual != EXPECTED_MODEL_SHA256:
        raise RuntimeError(f"Model SHA-256 mismatch: {actual}")
    interp = Interpreter(model_path=str(model_path), num_threads=4)
    interp.allocate_tensors()
    return interp


def crop_portrait(bgr: np.ndarray, shift_frac: float = 0.0) -> np.ndarray:
    h, w = bgr.shape[:2]
    if w <= h:
        return bgr
    crop_w = max(1, int(round(h * 9.0 / 16.0)))
    center_x0 = (w - crop_w) // 2
    shift_px = int(round(crop_w * shift_frac))
    x0 = max(0, min(w - crop_w, center_x0 + shift_px))
    return bgr[:, x0 : x0 + crop_w]


def preprocess_raw(rgb224: np.ndarray) -> np.ndarray:
    return rgb224


def preprocess_norm_pure(rgb224: np.ndarray) -> np.ndarray:
    """Zero-dependency luma normalization easily portable to ~20 lines of Kotlin/Swift.

    1. Compute Rec.601 luma Y per pixel.
    2. Compute 2nd & 98th percentile luma (histogram on 256 bins in Kotlin/Swift).
    3. Stretch Y to [0, 255] and apply mild auto-gamma toward target mean 0.50.
    4. Scale RGB channels proportionally by Y_new / max(Y_old, 1) to preserve hue.
    """
    f = rgb224.astype(np.float32)
    y = 0.299 * f[..., 0] + 0.587 * f[..., 1] + 0.114 * f[..., 2]
    p2, p98 = np.percentile(y, (2.0, 98.0))
    span = max(float(p98 - p2), 16.0)
    y_norm = np.clip((y - p2) / span, 1e-4, 1.0)
    mean_y = float(np.mean(y_norm))
    if 0.05 < mean_y < 0.95:
        gamma = np.clip(np.log(0.5) / np.log(mean_y), 0.45, 2.2)
        y_target = np.power(y_norm, gamma) * 255.0
    else:
        y_target = y_norm * 255.0
    scale = y_target / np.maximum(y, 1.0)
    scale = np.clip(scale, 0.2, 4.0)
    out = np.clip(f * scale[..., None], 0.0, 255.0)
    return out.astype(np.uint8)


_CLAHE = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))


def preprocess_clahe_lab(rgb224: np.ndarray) -> np.ndarray:
    lab = cv2.cvtColor(rgb224, cv2.COLOR_RGB2LAB)
    lab[..., 0] = _CLAHE.apply(lab[..., 0])
    return cv2.cvtColor(lab, cv2.COLOR_LAB2RGB)


def embed_portrait(
    interp: Interpreter,
    portrait_bgr: np.ndarray,
    prep: str = "raw",
    top_frac: float = 1.0,
) -> np.ndarray:
    if top_frac < 1.0:
        h = portrait_bgr.shape[0]
        portrait_bgr = portrait_bgr[: max(1, int(round(h * top_frac))), :]
    rgb = cv2.cvtColor(portrait_bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (224, 224), interpolation=cv2.INTER_LINEAR)
    if prep == "norm_pure":
        resized = preprocess_norm_pure(resized)
    elif prep == "clahe_lab":
        resized = preprocess_clahe_lab(resized)
    inp = (resized.astype(np.float32) / 127.5 - 1.0)[None, ...]
    in_idx = interp.get_input_details()[0]["index"]
    out_idx = interp.get_output_details()[0]["index"]
    interp.set_tensor(in_idx, inp)
    interp.invoke()
    vec = interp.get_tensor(out_idx)[0].astype(np.float32)
    return vec / float(np.linalg.norm(vec))


def apply_degradation(bgr_full: np.ndarray, mode: str) -> np.ndarray:
    if mode == "yaw_shift_12pct":
        return crop_portrait(bgr_full, shift_frac=0.12)
    p = crop_portrait(bgr_full)
    if mode == "occlusion_30pct":
        out = p.copy()
        h, w = out.shape[:2]
        # Passing pedestrian covering 30% of lower-right quadrant
        out[int(h * 0.35) :, int(w * 0.54) :] = 64
        return out
    if mode == "motion_blur":
        k = np.zeros((11, 11), dtype=np.float32)
        k[5, :] = 1.0 / 11.0
        return cv2.filter2D(p, -1, k)
    if mode == "low_light":
        return np.clip(p.astype(np.float32) * 0.45, 0, 255).astype(np.uint8)
    return p


def laplacian_sharpness(portrait_bgr: np.ndarray) -> float:
    gray = cv2.cvtColor(
        cv2.resize(portrait_bgr, (224, 224), interpolation=cv2.INTER_LINEAR),
        cv2.COLOR_BGR2GRAY,
    )
    return float(cv2.Laplacian(gray, cv2.CV_64F).var())


def match_single(
    query: np.ndarray,
    landmark_views: list[np.ndarray],
    max_dist: float,
    min_gap: float,
) -> tuple[int | None, float]:
    dists = [float(np.min(1.0 - views @ query)) for views in landmark_views]
    order = np.argsort(dists)
    best, second = dists[order[0]], dists[order[1]]
    if best > max_dist or (second - best) < min_gap:
        return None, best
    return int(order[0]), best


def match_dual(
    q_full: np.ndarray,
    q_top: np.ndarray,
    lm_full: list[np.ndarray],
    lm_top: list[np.ndarray],
    max_dist: float,
    min_gap: float,
    fusion: str = "min",
) -> tuple[int | None, float]:
    dists = []
    for vf, vt in zip(lm_full, lm_top):
        df = float(np.min(1.0 - vf @ q_full))
        dt = float(np.min(1.0 - vt @ q_top))
        if fusion == "min":
            dists.append(min(df, dt))
        else:
            dists.append(0.5 * (df + dt))
    order = np.argsort(dists)
    best, second = dists[order[0]], dists[order[1]]
    if best > max_dist or (second - best) < min_gap:
        return None, best
    return int(order[0]), best


def eval_clean_and_cross(
    mall_embs_a: dict[str, np.ndarray],
    mall_embs_b: dict[str, np.ndarray] | None,
    max_dist: float,
    min_gap: float,
    fusion: str = "single",
    stride: int = 12,
) -> dict[str, float | int]:
    tp = fp = pos_tot = 0
    neg_tot = neg_fp = 0
    two_tp = two_fp = two_tot = 0
    cross_pairs = cross_two_fp = 0
    names = list(mall_embs_a.keys())

    for name in names:
        ea = mall_embs_a[name]
        eb = mall_embs_b[name] if mall_embs_b is not None else None
        n = len(ea)
        lm_idx = list(range(3, n - 3, stride))
        va = [ea[[i - 1, i]] for i in lm_idx]  # 2-view enrollment
        vb = [eb[[i - 1, i]] for i in lm_idx] if eb is not None else None

        def _match(src_a: np.ndarray, src_b: np.ndarray | None, idx: int) -> int | None:
            if fusion == "single":
                m, _ = match_single(src_a[idx], va, max_dist, min_gap)
                return m
            assert src_b is not None and vb is not None
            m, _ = match_dual(src_a[idx], src_b[idx], va, vb, max_dist, min_gap, fusion)
            return m

        for k, idx in enumerate(lm_idx):
            for off in (-2, 1):
                pos_tot += 1
                m = _match(ea, eb, idx + off)
                if m == k:
                    tp += 1
                elif m is not None:
                    fp += 1
            two_tot += 1
            m1 = _match(ea, eb, idx - 1)
            m2 = _match(ea, eb, idx + 1)
            if m1 == k and m2 == k:
                two_tp += 1
            elif m1 is not None and m1 == m2:
                two_fp += 1

        for other_name in names:
            if other_name == name:
                continue
            oa = mall_embs_a[other_name]
            ob = mall_embs_b[other_name] if mall_embs_b is not None else None
            for qi in range(0, len(oa), 3):
                neg_tot += 1
                if _match(oa, ob, qi) is not None:
                    neg_fp += 1
            for qi in range(0, len(oa) - 1, 2):
                cross_pairs += 1
                m1 = _match(oa, ob, qi)
                m2 = _match(oa, ob, qi + 1)
                if m1 is not None and m1 == m2:
                    cross_two_fp += 1

    return {
        "singleRecall": round(tp / max(1, pos_tot), 4),
        "singleWrongFp": fp,
        "singleCrossFpr": round(neg_fp / max(1, neg_tot), 4),
        "twoFrameRecall": round(two_tp / max(1, two_tot), 4),
        "twoFrameWrongFp": two_fp,
        "twoFrameCrossFpr": round(cross_two_fp / max(1, cross_pairs), 5),
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--videos-dir",
        type=Path,
        default=Path("dataset_pipeline/review_artifacts/mall_video_eval"),
    )
    parser.add_argument(
        "--model",
        type=Path,
        default=Path("app/assets/models/route_landmark_embedder.tflite"),
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=Path("verification/mall-preprocessing-roi-eval-20261220.json"),
    )
    args = parser.parse_args()

    t0 = time.time()
    interp = load_embedder(args.model)

    # 1. Decode 1 fps frames once
    mall_raw_frames: dict[str, list[np.ndarray]] = {}
    for vp in sorted(args.videos_dir.glob("*.mp4")):
        cap = cv2.VideoCapture(str(vp))
        src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
        step = max(1, int(round(src_fps / 1.0)))
        frames: list[np.ndarray] = []
        idx = 0
        while True:
            ok, frame = cap.read()
            if not ok:
                break
            if idx % step == 0:
                frames.append(frame)
            idx += 1
        cap.release()
        mall_raw_frames[vp.stem] = frames

    # 2. Extract embeddings for 4 representations
    reps: dict[str, dict[str, np.ndarray]] = {
        "raw_full": {},
        "norm_pure_full": {},
        "norm_pure_top60": {},
        "clahe_lab_full": {},
    }
    for name, frames in mall_raw_frames.items():
        portraits = [crop_portrait(f) for f in frames]
        reps["raw_full"][name] = np.stack(
            [embed_portrait(interp, p, "raw", 1.0) for p in portraits], axis=0
        )
        reps["norm_pure_full"][name] = np.stack(
            [embed_portrait(interp, p, "norm_pure", 1.0) for p in portraits], axis=0
        )
        reps["norm_pure_top60"][name] = np.stack(
            [embed_portrait(interp, p, "norm_pure", 0.60) for p in portraits], axis=0
        )
        reps["clahe_lab_full"][name] = np.stack(
            [embed_portrait(interp, p, "clahe_lab", 1.0) for p in portraits], axis=0
        )

    # 3. Evaluate clean + cross-mall (2-view enrollment, 0.30/0.09)
    clean_eval = {
        "raw_full_030_009": eval_clean_and_cross(
            reps["raw_full"], None, 0.30, 0.09, "single"
        ),
        "norm_pure_full_030_009": eval_clean_and_cross(
            reps["norm_pure_full"], None, 0.30, 0.09, "single"
        ),
        "clahe_lab_full_030_009": eval_clean_and_cross(
            reps["clahe_lab_full"], None, 0.30, 0.09, "single"
        ),
        "norm_pure_top60_030_009": eval_clean_and_cross(
            reps["norm_pure_top60"], None, 0.30, 0.09, "single"
        ),
        "dual_norm_pure_min_030_009": eval_clean_and_cross(
            reps["norm_pure_full"], reps["norm_pure_top60"], 0.30, 0.09, "min"
        ),
        "dual_norm_pure_avg_030_009": eval_clean_and_cross(
            reps["norm_pure_full"], reps["norm_pure_top60"], 0.30, 0.09, "avg"
        ),
    }

    # 4. Evaluate degradations across all strategies (single-view enrollment for strict apples-to-apples with Exp 5)
    modes = ["yaw_shift_12pct", "occlusion_30pct", "motion_blur", "low_light"]
    deg_eval: dict[str, dict] = {}
    clean_sharpness: list[float] = []
    blur_sharpness: list[float] = []

    for mode in modes:
        stats = {
            k: {"tp": 0, "fp": 0, "tot": 0, "dists": []}
            for k in [
                "raw_full",
                "norm_pure_full",
                "clahe_lab_full",
                "norm_pure_top60",
                "dual_norm_pure_min",
                "dual_norm_pure_avg",
            ]
        }
        for name, frames in mall_raw_frames.items():
            n = len(frames)
            lm_idx = list(range(3, n - 3, 12))
            views = {
                rk: [reps[rk][name][[i]] for i in lm_idx]
                for rk in reps
            }
            for k, idx in enumerate(lm_idx):
                q_idx = idx + 1
                deg_p = apply_degradation(frames[q_idx], mode)
                if mode == "motion_blur":
                    clean_sharpness.append(laplacian_sharpness(crop_portrait(frames[q_idx])))
                    blur_sharpness.append(laplacian_sharpness(deg_p))

                q_raw = embed_portrait(interp, deg_p, "raw", 1.0)
                q_npf = embed_portrait(interp, deg_p, "norm_pure", 1.0)
                q_npt = embed_portrait(interp, deg_p, "norm_pure", 0.60)
                q_clh = embed_portrait(interp, deg_p, "clahe_lab", 1.0)

                for key, qv, vlist in [
                    ("raw_full", q_raw, views["raw_full"]),
                    ("norm_pure_full", q_npf, views["norm_pure_full"]),
                    ("clahe_lab_full", q_clh, views["clahe_lab_full"]),
                    ("norm_pure_top60", q_npt, views["norm_pure_top60"]),
                ]:
                    m, d = match_single(qv, vlist, 0.30, 0.09)
                    stats[key]["tot"] += 1
                    stats[key]["dists"].append(d)
                    if m == k:
                        stats[key]["tp"] += 1
                    elif m is not None:
                        stats[key]["fp"] += 1

                for fusion_mode, key in [
                    ("min", "dual_norm_pure_min"),
                    ("avg", "dual_norm_pure_avg"),
                ]:
                    m, d = match_dual(
                        q_npf,
                        q_npt,
                        views["norm_pure_full"],
                        views["norm_pure_top60"],
                        0.30,
                        0.09,
                        fusion_mode,
                    )
                    stats[key]["tot"] += 1
                    stats[key]["dists"].append(d)
                    if m == k:
                        stats[key]["tp"] += 1
                    elif m is not None:
                        stats[key]["fp"] += 1

        deg_eval[mode] = {
            key: {
                "recall": round(s["tp"] / max(1, s["tot"]), 4),
                "fp": s["fp"],
                "medianDist": round(float(np.median(s["dists"])), 4),
            }
            for key, s in stats.items()
        }

    # 5. Blur gate separability analysis
    blur_gate = {
        "cleanSharpnessP10": round(float(np.percentile(clean_sharpness, 10)), 2),
        "cleanSharpnessMedian": round(float(np.median(clean_sharpness)), 2),
        "blurSharpnessMedian": round(float(np.median(blur_sharpness)), 2),
        "blurSharpnessP90": round(float(np.percentile(blur_sharpness, 90)), 2),
    }

    result = {
        "evaluationType": "6-mall-preprocessing-and-roi-verification",
        "date": "2026-12-20",
        "totalFrames": sum(len(v) for v in mall_raw_frames.values()),
        "elapsedSec": round(time.time() - t0, 1),
        "cleanAndCrossMall_2view": clean_eval,
        "degradationStressTest_030_009": deg_eval,
        "blurGateSharpness": blur_gate,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
