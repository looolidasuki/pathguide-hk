"""Offline calibration of Android MobileNetV3-small landmark thresholds on mall POV videos.

Matches RouteLandmarkPlugin.kt preprocessing 1:1:
  - Upright RGB frame (optionally center-cropped to 9:16 portrait to simulate chest-mounted phone)
  - Bilinear resize to 224x224
  - Normalize pixel / 127.5 - 1.0 (float32)
  - Run app/assets/models/route_landmark_embedder.tflite -> 1024-d L2-normalized embedding
  - Distance = 1.0 - dot(a, b) in [0, 2]

All video files remain in .gitignore'd dataset_pipeline/review_artifacts/.
Only anonymized numeric statistics are written to the output JSON report.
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
        raise RuntimeError(
            f"Model SHA-256 mismatch: expected {EXPECTED_MODEL_SHA256}, got {actual}"
        )
    interp = Interpreter(model_path=str(model_path), num_threads=4)
    interp.allocate_tensors()
    return interp


def embed_frame(interp: Interpreter, bgr: np.ndarray, portrait_crop: bool) -> np.ndarray:
    h, w = bgr.shape[:2]
    if portrait_crop and w > h:
        crop_w = max(1, int(round(h * 9.0 / 16.0)))
        x0 = (w - crop_w) // 2
        bgr = bgr[:, x0 : x0 + crop_w]
    rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (224, 224), interpolation=cv2.INTER_LINEAR)
    inp = (resized.astype(np.float32) / 127.5 - 1.0)[None, ...]
    in_idx = interp.get_input_details()[0]["index"]
    out_idx = interp.get_output_details()[0]["index"]
    interp.set_tensor(in_idx, inp)
    interp.invoke()
    vec = interp.get_tensor(out_idx)[0].astype(np.float32)
    norm = float(np.linalg.norm(vec))
    if norm <= 0.0 or not np.isfinite(norm):
        raise RuntimeError("Invalid embedding norm")
    return vec / norm


def sample_video_embeddings(
    interp: Interpreter,
    video_path: Path,
    fps_target: float = 1.0,
    portrait_crop: bool = True,
) -> tuple[np.ndarray, list[float], float]:
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Cannot open video: {video_path}")
    src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    step = max(1, int(round(src_fps / fps_target)))
    embeddings: list[np.ndarray] = []
    timestamps: list[float] = []
    frame_idx = 0
    t0 = time.perf_counter()
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        if frame_idx % step == 0:
            embeddings.append(embed_frame(interp, frame, portrait_crop=portrait_crop))
            timestamps.append(frame_idx / src_fps)
        frame_idx += 1
    cap.release()
    elapsed_ms = (time.perf_counter() - t0) * 1000.0 / max(1, len(embeddings))
    return np.stack(embeddings, axis=0), timestamps, elapsed_ms


def quantiles(arr: np.ndarray) -> dict[str, float]:
    if arr.size == 0:
        return {}
    return {
        "count": int(arr.size),
        "min": round(float(np.min(arr)), 4),
        "p01": round(float(np.quantile(arr, 0.01)), 4),
        "p05": round(float(np.quantile(arr, 0.05)), 4),
        "p10": round(float(np.quantile(arr, 0.10)), 4),
        "p50": round(float(np.quantile(arr, 0.50)), 4),
        "p90": round(float(np.quantile(arr, 0.90)), 4),
        "p95": round(float(np.quantile(arr, 0.95)), 4),
        "max": round(float(np.max(arr)), 4),
    }


def evaluate_localization(
    mall_embs: dict[str, np.ndarray],
    max_dist: float,
    min_gap: float,
    landmark_stride: int = 12,
) -> dict[str, float | int]:
    """Simulate MallNavigation.matchViews across all malls.

    Every `landmark_stride` seconds, 1 frame is enrolled as a recorded landmark.
    - Positive queries: frames at ±1s around each landmark (true label = that landmark).
    - Hard negative queries (same mall): frames midway (at +5..+7s) or other malls.
    """
    tp = fp = fn_dist = fn_ambig = 0
    neg_total = neg_fp = neg_ambig = 0
    names = list(mall_embs.keys())

    for name in names:
        embs = mall_embs[name]
        n = len(embs)
        lm_indices = list(range(2, n - 2, landmark_stride))
        if len(lm_indices) < 3:
            continue
        refs = embs[lm_indices]  # (K, 1024)

        # Positive queries: ±1s from each landmark
        for k, idx in enumerate(lm_indices):
            for q_idx in (idx - 1, idx + 1):
                dists = 1.0 - refs @ embs[q_idx]
                order = np.argsort(dists)
                best, second = float(dists[order[0]]), float(dists[order[1]])
                if best > max_dist:
                    fn_dist += 1
                elif second - best < min_gap:
                    fn_ambig += 1
                elif int(order[0]) == k:
                    tp += 1
                else:
                    fp += 1

        # Cross-mall negative queries (simulates wrong floor / unmapped area)
        for other_name in names:
            if other_name == name:
                continue
            other = mall_embs[other_name]
            for q_idx in range(0, len(other), 3):
                dists = 1.0 - refs @ other[q_idx]
                order = np.argsort(dists)
                best, second = float(dists[order[0]]), float(dists[order[1]])
                neg_total += 1
                if best <= max_dist:
                    if second - best < min_gap:
                        neg_ambig += 1
                    else:
                        neg_fp += 1

    pos_total = tp + fp + fn_dist + fn_ambig
    return {
        "maxDistance": max_dist,
        "minGap": min_gap,
        "posTotal": pos_total,
        "tp": tp,
        "posWrongLandmarkFp": fp,
        "posRejectedByDistance": fn_dist,
        "posRejectedAsAmbiguous": fn_ambig,
        "posRecall": round(tp / max(1, pos_total), 4),
        "crossMallNegTotal": neg_total,
        "crossMallFalseAccept": neg_fp,
        "crossMallAmbiguousReject": neg_ambig,
        "crossMallFpr": round(neg_fp / max(1, neg_total), 4),
    }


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
        default=Path("verification/mall-video-threshold-eval-20261220.json"),
    )
    parser.add_argument("--portrait-crop", action="store_true", default=True)
    args = parser.parse_args()

    interp = load_embedder(args.model)
    videos = sorted(args.video_dir.glob("*.mp4"))
    if not videos:
        raise SystemExit(f"No .mp4 files found in {args.video_dir}")

    mall_embs: dict[str, np.ndarray] = {}
    per_video: dict[str, dict] = {}
    pos_1s_all, pos_2s_all, mid_all, far_same_all = [], [], [], []

    for vp in videos:
        name = vp.stem
        embs, ts, ms = sample_video_embeddings(
            interp, vp, fps_target=1.0, portrait_crop=args.portrait_crop
        )
        mall_embs[name] = embs
        sim = embs @ embs.T
        dist = 1.0 - sim
        n = len(embs)
        d1 = np.array([dist[i, i + 1] for i in range(n - 1)])
        d2 = np.array([dist[i, i + 2] for i in range(n - 2)])
        d_mid = np.array(
            [dist[i, j] for i in range(n) for j in range(i + 5, min(n, i + 9))]
        )
        d_far = np.array(
            [dist[i, j] for i in range(n) for j in range(i + 20, n)]
        )
        pos_1s_all.append(d1)
        pos_2s_all.append(d2)
        mid_all.append(d_mid)
        far_same_all.append(d_far)
        per_video[name] = {
            "frames": n,
            "durationSec": round(ts[-1] - ts[0], 1) if len(ts) >= 2 else 0.0,
            "embedMsPerFrameHost": round(ms, 2),
            "samePos1s": quantiles(d1),
            "samePos2s": quantiles(d2),
            "farSameMall20sPlus": quantiles(d_far),
        }

    # Cross-mall negative distances
    cross_all = []
    names = list(mall_embs.keys())
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            d = 1.0 - mall_embs[names[i]] @ mall_embs[names[j]].T
            cross_all.append(d.ravel())

    grid = []
    for max_d in (0.25, 0.30, 0.35, 0.40, 0.45):
        for gap in (0.05, 0.07, 0.09, 0.12):
            grid.append(evaluate_localization(mall_embs, max_d, gap))

    current = evaluate_localization(mall_embs, 0.35, 0.09)
    report = {
        "evaluationType": "offline-mall-video-mobilenetv3-threshold-calibration",
        "date": "2026-12-20",
        "model": str(args.model).replace("\\", "/"),
        "modelSha256": EXPECTED_MODEL_SHA256,
        "preprocess": "center-9x16-portrait-crop + bilinear-224x224-rgb-pm1-v1"
        if args.portrait_crop
        else "full-frame-bilinear-224x224-rgb-pm1-v1",
        "caveat": "Offline video benchmark only; no pedometer/IMU stillness or VoiceOver/TalkBack timing. Does not replace real-device CF1-CF4 acceptance.",
        "perVideo": per_video,
        "aggregateDistances": {
            "samePos1s": quantiles(np.concatenate(pos_1s_all)),
            "samePos2s": quantiles(np.concatenate(pos_2s_all)),
            "midCorridor5to8s": quantiles(np.concatenate(mid_all)),
            "farSameMall20sPlus": quantiles(np.concatenate(far_same_all)),
            "crossMallNegatives": quantiles(np.concatenate(cross_all)),
        },
        "currentAndroidProfile": current,
        "thresholdGrid": grid,
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps({
        "aggregate": report["aggregateDistances"],
        "currentAndroidProfile": current,
    }, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
