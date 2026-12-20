"""Deep feasibility & architecture optimization benchmark across 6 Hong Kong malls.

Evaluates:
  1. Baseline: current single-frame MobileNetV3-small global embedding (1 - cos)
  2. Exp A: Temporal 2-frame confirmation (actual MallNavigation state-machine bar)
  3. Exp B: Multi-view enrollment (2 views per landmark vs 1 view)
  4. Exp C: Zero-retrain Domain Mean-Centering (anisotropy removal on mall embeddings)
  5. Exp D: Chest-mounted phone degradation stress test (yaw shift, 30% occlusion,
            motion blur, low light)

All source videos remain in .gitignore'd dataset_pipeline/review_artifacts/.
Only anonymized numeric statistics are written to the output JSON.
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


def embed_bgr(interp: Interpreter, bgr: np.ndarray) -> np.ndarray:
    rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (224, 224), interpolation=cv2.INTER_LINEAR)
    inp = (resized.astype(np.float32) / 127.5 - 1.0)[None, ...]
    in_idx = interp.get_input_details()[0]["index"]
    out_idx = interp.get_output_details()[0]["index"]
    interp.set_tensor(in_idx, inp)
    interp.invoke()
    vec = interp.get_tensor(out_idx)[0].astype(np.float32)
    return vec / float(np.linalg.norm(vec))


def apply_degradation(bgr: np.ndarray, mode: str) -> np.ndarray:
    if mode == "yaw_shift_12pct":
        return crop_portrait(bgr, shift_frac=0.12)
    p = crop_portrait(bgr)
    if mode == "occlusion_30pct":
        out = p.copy()
        h, w = out.shape[:2]
        # Simulate a passing pedestrian/arm covering 30% of right-bottom quadrant
        out[int(h * 0.35) :, int(w * 0.54) :] = 64
        return out
    if mode == "motion_blur":
        k = np.zeros((11, 11), dtype=np.float32)
        k[5, :] = 1.0 / 11.0
        return cv2.filter2D(p, -1, k)
    if mode == "low_light":
        return np.clip(p.astype(np.float32) * 0.45, 0, 255).astype(np.uint8)
    return p


def sample_video(
    interp: Interpreter, video_path: Path, fps_target: float = 1.0
) -> tuple[np.ndarray, list[np.ndarray]]:
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Cannot open {video_path}")
    src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    step = max(1, int(round(src_fps / fps_target)))
    embs: list[np.ndarray] = []
    frames: list[np.ndarray] = []
    idx = 0
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        if idx % step == 0:
            embs.append(embed_bgr(interp, crop_portrait(frame)))
            frames.append(frame)
        idx += 1
    cap.release()
    return np.stack(embs, axis=0), frames


def l2_center(embs: np.ndarray, mean_vec: np.ndarray) -> np.ndarray:
    centered = embs - mean_vec[None, :]
    norms = np.linalg.norm(centered, axis=1, keepdims=True)
    return centered / np.maximum(norms, 1e-8)


def match_landmark(
    query: np.ndarray,
    landmark_views: list[np.ndarray],
    max_dist: float,
    min_gap: float,
) -> tuple[int | None, str]:
    """Match query against K landmarks (each landmark has 1 or more views)."""
    dists = [float(np.min(1.0 - views @ query)) for views in landmark_views]
    order = np.argsort(dists)
    best, second = dists[order[0]], dists[order[1]]
    if best > max_dist:
        return None, "dist"
    if second - best < min_gap:
        return None, "ambig"
    return int(order[0]), "ok"


def eval_single_frame(
    mall_embs: dict[str, np.ndarray],
    max_dist: float,
    min_gap: float,
    multi_view: bool = False,
    stride: int = 12,
) -> dict[str, float | int]:
    tp = fp = fn_d = fn_a = 0
    neg_total = neg_fp = neg_a = 0
    same_hard_total = same_hard_fp = 0
    names = list(mall_embs.keys())

    for name in names:
        embs = mall_embs[name]
        n = len(embs)
        lm_idx = list(range(3, n - 3, stride))
        if len(lm_idx) < 3:
            continue
        views = [
            embs[[i - 1, i]] if multi_view else embs[[i]] for i in lm_idx
        ]
        # Positive queries: +1s and +2s (or -2s and +1s for multi_view)
        for k, idx in enumerate(lm_idx):
            q_offsets = (-2, 1) if multi_view else (-1, 1)
            for off in q_offsets:
                m, reason = match_landmark(embs[idx + off], views, max_dist, min_gap)
                if m == k:
                    tp += 1
                elif m is not None:
                    fp += 1
                elif reason == "dist":
                    fn_d += 1
                else:
                    fn_a += 1

        # Same-mall mid-corridor hard negatives (halfway between landmarks: +6s)
        for idx in lm_idx[:-1]:
            mid = idx + stride // 2
            if mid < n:
                same_hard_total += 1
                m, _ = match_landmark(embs[mid], views, max_dist, min_gap)
                if m is not None:
                    same_hard_fp += 1

        # Cross-mall negatives (wrong floor / unmapped building)
        for other_name in names:
            if other_name == name:
                continue
            other = mall_embs[other_name]
            for qi in range(0, len(other), 3):
                neg_total += 1
                m, reason = match_landmark(other[qi], views, max_dist, min_gap)
                if m is not None:
                    neg_fp += 1
                elif reason == "ambig":
                    neg_a += 1

    pos_total = tp + fp + fn_d + fn_a
    return {
        "maxDistance": max_dist,
        "minGap": min_gap,
        "multiView": multi_view,
        "posTotal": pos_total,
        "tp": tp,
        "wrongLandmarkFp": fp,
        "posRecall": round(tp / max(1, pos_total), 4),
        "sameMallMidFalseTrigger": same_hard_fp,
        "sameMallMidTotal": same_hard_total,
        "crossMallNegTotal": neg_total,
        "crossMallFalseAccept": neg_fp,
        "crossMallFpr": round(neg_fp / max(1, neg_total), 4),
    }


def eval_two_frame_confirm(
    mall_embs: dict[str, np.ndarray],
    max_dist: float,
    min_gap: float,
    multi_view: bool = False,
    stride: int = 12,
) -> dict[str, float | int]:
    """Simulate MallNavigation's 2-consecutive-frame confirmation rule."""
    tp = fp = fn = 0
    cross_pairs = cross_fp = 0
    names = list(mall_embs.keys())

    for name in names:
        embs = mall_embs[name]
        n = len(embs)
        lm_idx = list(range(3, n - 3, stride))
        if len(lm_idx) < 3:
            continue
        views = [
            embs[[i - 1, i]] if multi_view else embs[[i]] for i in lm_idx
        ]
        # Positive 2-frame window: (idx-1, idx+1) or (idx+1, idx+2) -> use (idx-1, idx+1)
        for k, idx in enumerate(lm_idx):
            m1, _ = match_landmark(embs[idx - 1], views, max_dist, min_gap)
            m2, _ = match_landmark(embs[idx + 1], views, max_dist, min_gap)
            if m1 == k and m2 == k:
                tp += 1
            elif m1 is not None and m1 == m2:
                fp += 1
            else:
                fn += 1

        # Cross-mall consecutive 2-frame pairs (t, t+1)
        for other_name in names:
            if other_name == name:
                continue
            other = mall_embs[other_name]
            for qi in range(0, len(other) - 1, 2):
                cross_pairs += 1
                m1, _ = match_landmark(other[qi], views, max_dist, min_gap)
                m2, _ = match_landmark(other[qi + 1], views, max_dist, min_gap)
                if m1 is not None and m1 == m2:
                    cross_fp += 1

    pos_total = tp + fp + fn
    return {
        "maxDistance": max_dist,
        "minGap": min_gap,
        "multiView": multi_view,
        "posWindows": pos_total,
        "confirmedTp": tp,
        "confirmedWrongLandmarkFp": fp,
        "twoFrameRecall": round(tp / max(1, pos_total), 4),
        "crossMallPairs": cross_pairs,
        "crossMallConfirmedFp": cross_fp,
        "crossMallConfirmedFpr": round(cross_fp / max(1, cross_pairs), 5),
    }


def eval_degradations(
    interp: Interpreter,
    mall_frames: dict[str, list[np.ndarray]],
    mall_embs: dict[str, np.ndarray],
    mean_vec: np.ndarray,
    stride: int = 12,
) -> dict[str, dict]:
    modes = ["yaw_shift_12pct", "occlusion_30pct", "motion_blur", "low_light"]
    out: dict[str, dict] = {}
    for mode in modes:
        base_tp = base_tot = base_fp = 0
        cent_tp = cent_tot = cent_fp = 0
        dists_clean: list[float] = []
        dists_deg: list[float] = []
        for name, frames in mall_frames.items():
            embs = mall_embs[name]
            embs_c = l2_center(embs, mean_vec)
            n = len(embs)
            lm_idx = list(range(3, n - 3, stride))
            if len(lm_idx) < 3:
                continue
            views_raw = [embs[[i]] for i in lm_idx]
            views_c = [embs_c[[i]] for i in lm_idx]
            for k, idx in enumerate(lm_idx):
                q_idx = idx + 1
                deg_img = apply_degradation(frames[q_idx], mode)
                q_raw = embed_bgr(interp, deg_img)
                q_c = l2_center(q_raw[None, :], mean_vec)[0]
                dists_clean.append(float(1.0 - embs[idx] @ embs[q_idx]))
                dists_deg.append(float(1.0 - embs[idx] @ q_raw))

                base_tot += 1
                m, _ = match_landmark(q_raw, views_raw, 0.30, 0.09)
                if m == k:
                    base_tp += 1
                elif m is not None:
                    base_fp += 1

                cent_tot += 1
                mc, _ = match_landmark(q_c, views_c, 0.45, 0.12)
                if mc == k:
                    cent_tp += 1
                elif mc is not None:
                    cent_fp += 1

        out[mode] = {
            "samples": base_tot,
            "cleanMedianDist": round(float(np.median(dists_clean)), 4),
            "degradedMedianDist": round(float(np.median(dists_deg)), 4),
            "medianShift": round(
                float(np.median(dists_deg) - np.median(dists_clean)), 4
            ),
            "baseline_030_009_recall": round(base_tp / max(1, base_tot), 4),
            "baseline_030_009_fp": base_fp,
            "meanCentered_045_012_recall": round(cent_tp / max(1, cent_tot), 4),
            "meanCentered_045_012_fp": cent_fp,
        }
    return out


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--video-dir",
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
        default=Path("verification/mall-architecture-feasibility-20261220.json"),
    )
    args = parser.parse_args()

    t0 = time.perf_counter()
    interp = load_embedder(args.model)
    videos = sorted(args.video_dir.glob("*.mp4"))
    if len(videos) < 3:
        raise SystemExit(f"Need at least 3 videos in {args.video_dir}")

    mall_embs: dict[str, np.ndarray] = {}
    mall_frames: dict[str, list[np.ndarray]] = {}
    for vp in videos:
        embs, frames = sample_video(interp, vp, fps_target=1.0)
        mall_embs[vp.stem] = embs
        mall_frames[vp.stem] = frames

    # Compute leave-one-mall-out or global mall domain mean vector for Exp C
    all_vecs = np.concatenate(list(mall_embs.values()), axis=0)
    mean_vec = np.mean(all_vecs, axis=0)
    mall_embs_centered = {
        k: l2_center(v, mean_vec) for k, v in mall_embs.items()
    }

    report = {
        "evaluationType": "6-mall-architecture-feasibility-and-optimization",
        "date": "2026-12-20",
        "malls": {k: len(v) for k, v in mall_embs.items()},
        "totalFrames": int(len(all_vecs)),
        "elapsedSec": round(time.perf_counter() - t0, 1),
        "exp1_baselineSingleFrame": {
            "current_035_009": eval_single_frame(mall_embs, 0.35, 0.09, False),
            "tighter_030_009": eval_single_frame(mall_embs, 0.30, 0.09, False),
        },
        "exp2_temporalTwoFrameConfirm": {
            "current_035_009": eval_two_frame_confirm(mall_embs, 0.35, 0.09, False),
            "tighter_030_009": eval_two_frame_confirm(mall_embs, 0.30, 0.09, False),
            "multiView_035_009": eval_two_frame_confirm(mall_embs, 0.35, 0.09, True),
            "multiView_030_009": eval_two_frame_confirm(mall_embs, 0.30, 0.09, True),
        },
        "exp3_multiViewSingleFrame": {
            "multiView_030_009": eval_single_frame(mall_embs, 0.30, 0.09, True),
            "multiView_035_009": eval_single_frame(mall_embs, 0.35, 0.09, True),
        },
        "exp4_domainMeanCentering": {
            "single_045_012": eval_single_frame(mall_embs_centered, 0.45, 0.12, False),
            "single_050_012": eval_single_frame(mall_embs_centered, 0.50, 0.12, False),
            "single_055_015": eval_single_frame(mall_embs_centered, 0.55, 0.15, False),
            "twoFrame_050_012": eval_two_frame_confirm(mall_embs_centered, 0.50, 0.12, False),
            "twoFrame_multiView_050_012": eval_two_frame_confirm(
                mall_embs_centered, 0.50, 0.12, True
            ),
        },
        "exp5_degradationStressTest": eval_degradations(
            interp, mall_frames, mall_embs, mean_vec
        ),
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
