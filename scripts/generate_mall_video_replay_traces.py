"""Generate anonymized per-frame distance traces from 6 Hong Kong mall POV videos
to drive the REAL production Dart `MallNavigation` state machine end-to-end.

Compares:
  1. legacy_raw: v1 unnormalized full-frame MobileNetV3-small (maxDistance 0.35)
  2. v2_norm_dual: v2 norm_pure + dual (full + top60) min-distance (maxDistance 0.30)
  3. v2_online_adapt: v2 + Framework 1 on-device multi-view reservoir adaptation

Scenarios per mall (6 malls x 4 scenarios = 24 full journeys):
  - clean_walk: interleaved live frames (never identical to enrolled keyframes)
  - low_light_walk: 0.45x brightness live walk
  - stationary_look_around: frozen steps at fork while viewing alternate branch
  - day3_hard_walk: low_light (0.45x) + 12% yaw shift, comparing static vs adapted reservoir

Only numeric distances/timestamps are written; raw videos stay in .gitignore'd artifacts.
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
    actual = hashlib.sha256(model_path.read_bytes()).hexdigest()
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


def preprocess_norm_pure(rgb224: np.ndarray) -> np.ndarray:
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
    scale = np.clip(y_target / np.maximum(y, 1.0), 0.2, 4.0)
    return np.clip(f * scale[..., None], 0.0, 255.0).astype(np.uint8)


def embed_single(
    interp: Interpreter,
    portrait_bgr: np.ndarray,
    use_norm: bool,
    top_frac: float = 1.0,
) -> np.ndarray:
    if top_frac < 1.0:
        h = portrait_bgr.shape[0]
        portrait_bgr = portrait_bgr[: max(1, int(round(h * top_frac))), :]
    rgb = cv2.cvtColor(portrait_bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (224, 224), interpolation=cv2.INTER_LINEAR)
    if use_norm:
        resized = preprocess_norm_pure(resized)
    inp = (resized.astype(np.float32) / 127.5 - 1.0)[None, ...]
    in_idx = interp.get_input_details()[0]["index"]
    out_idx = interp.get_output_details()[0]["index"]
    interp.set_tensor(in_idx, inp)
    interp.invoke()
    vec = interp.get_tensor(out_idx)[0].astype(np.float32)
    return vec / float(np.linalg.norm(vec))


def embed_v2_dual(interp: Interpreter, portrait_bgr: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    return (
        embed_single(interp, portrait_bgr, use_norm=True, top_frac=1.0),
        embed_single(interp, portrait_bgr, use_norm=True, top_frac=0.60),
    )


def dist_raw(q: np.ndarray, refs: list[np.ndarray]) -> float:
    return float(min(max(0.0, 1.0 - float(q @ r)) for r in refs))


def dist_dual(
    q: tuple[np.ndarray, np.ndarray],
    refs: list[tuple[np.ndarray, np.ndarray]],
) -> float:
    qf, qt = q
    return float(
        min(
            min(max(0.0, 1.0 - float(qf @ rf)), max(0.0, 1.0 - float(qt @ rt)))
            for rf, rt in refs
        )
    )


def degrade_frame(bgr: np.ndarray, mode: str) -> np.ndarray:
    if mode == "clean":
        return crop_portrait(bgr)
    if mode == "low_light":
        p = crop_portrait(bgr)
        return np.clip(p.astype(np.float32) * 0.45, 0, 255).astype(np.uint8)
    if mode == "day2_mild":
        p = crop_portrait(bgr, shift_frac=0.06)
        return np.clip(p.astype(np.float32) * 0.72, 0, 255).astype(np.uint8)
    if mode == "day3_hard":
        p = crop_portrait(bgr, shift_frac=0.12)
        return np.clip(p.astype(np.float32) * 0.45, 0, 255).astype(np.uint8)
    return crop_portrait(bgr)


def sample_at_timestamps(video_path: Path, timestamps_sec: list[float]) -> dict[float, np.ndarray]:
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"Cannot open {video_path}")
    fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    target_frames = {
        ts: min(total - 1, max(0, int(round(ts * fps)))) for ts in timestamps_sec
    }
    needed = set(target_frames.values())
    by_idx: dict[int, np.ndarray] = {}
    idx = 0
    max_idx = max(needed)
    while idx <= max_idx:
        ok, frame = cap.read()
        if not ok:
            break
        if idx in needed:
            by_idx[idx] = frame
        idx += 1
    cap.release()
    return {ts: by_idx[fidx] for ts, fidx in target_frames.items() if fidx in by_idx}


def build_mall_replay(interp: Interpreter, video_path: Path) -> dict:
    """Build a realistic 4-segment + 1-fork-branch mall route from a 120s video.

    Enrolled keyframes (exact timestamps):
      start_v : 4.0s
      seg1_app: 20.0s, seg1_end (fork1): 24.0s
      seg2_app: 44.0s, seg2_end (fork2): 48.0s
      seg3_app: 68.0s, seg3_end (node3): 72.0s
      seg4_app: 90.0s, seg4_end (shopA): 94.0s
      branch_app: 108.0s, branch_end (shopB): 112.0s  (alternate fork branch from fork1)

    Live replay polls every 0.8s around the journey (interleaved timestamps so
    query frames are NEVER identical to enrolled keyframes!):
      - Start confirmation: 3.6s, 4.4s (steps=0)
      - Walk seg1: 19.6s, 20.4s, 23.6s, 24.4s (steps increasing)
      - Walk seg2: 43.6s, 44.4s, 47.6s, 48.4s
      - Walk seg3: 67.6s, 68.4s, 71.6s, 72.4s
      - Walk seg4 to shopA door: 89.6s, 90.4s, 93.6s, 94.4s (last two stationary at door)
    """
    enroll_ts = {
        "v_start": 4.0,
        "v_s1_app": 20.0,
        "v_s1_end": 24.0,
        "v_s2_app": 44.0,
        "v_s2_end": 48.0,
        "v_s3_app": 68.0,
        "v_s3_end": 72.0,
        "v_s4_app": 90.0,
        "v_s4_end": 94.0,
        "v_br_app": 108.0,
        "v_br_end": 112.0,
    }
    # Live frames sampled at +/- 0.4s offset from enrolled keyframes (never identical!)
    # Plus intermediate corridor frames (12.0s, 36.0s, 60.0s, 82.0s) to test false triggers.
    walk_timeline: list[tuple[float, int, bool, str]] = [
        # (video_sec, cumulative_steps, is_door_stationary, phase_tag)
        (3.6, 0, False, "start"),
        (4.4, 0, False, "start"),
        (12.0, 5, False, "mid1"),
        (19.6, 10, False, "s1_app"),
        (20.4, 12, False, "s1_app"),
        (23.6, 15, False, "s1_end"),
        (24.4, 17, False, "s1_end"),
        (36.0, 22, False, "mid2"),
        (43.6, 27, False, "s2_app"),
        (44.4, 29, False, "s2_app"),
        (47.6, 32, False, "s2_end"),
        (48.4, 34, False, "s2_end"),
        (60.0, 39, False, "mid3"),
        (67.6, 44, False, "s3_app"),
        (68.4, 46, False, "s3_app"),
        (71.6, 49, False, "s3_end"),
        (72.4, 51, False, "s3_end"),
        (82.0, 56, False, "mid4"),
        (89.6, 61, False, "s4_app"),
        (90.4, 63, False, "s4_app"),
        (93.6, 66, True, "s4_end"),
        (94.4, 66, True, "s4_end"),
    ]
    # Stationary look-around at fork1: user reaches fork1, stops (steps=17),
    # then turns to view alternate branch frames (107.6s, 108.4s, 111.6s, 112.4s).
    look_around_extra_ts = [107.6, 108.4, 111.6, 112.4]

    all_ts = sorted(
        set(enroll_ts.values())
        | {t for t, _, _, _ in walk_timeline}
        | set(look_around_extra_ts)
    )
    frames = sample_at_timestamps(video_path, all_ts)

    # Compute enrolled templates (single-view baseline)
    enroll_raw: dict[str, list[np.ndarray]] = {}
    enroll_v2: dict[str, list[tuple[np.ndarray, np.ndarray]]] = {}
    for vid, ts in enroll_ts.items():
        p = crop_portrait(frames[ts])
        enroll_raw[vid] = [embed_single(interp, p, use_norm=False, top_frac=1.0)]
        enroll_v2[vid] = [embed_v2_dual(interp, p)]

    def make_walk_trace(
        mode: str,
        use_v2: bool,
        refs_raw: dict[str, list[np.ndarray]],
        refs_v2: dict[str, list[tuple[np.ndarray, np.ndarray]]],
    ) -> list[dict]:
        out = []
        sim_ms = 0
        for ts, steps, is_door, phase in walk_timeline:
            sim_ms += 800
            p = degrade_frame(frames[ts], mode)
            if use_v2:
                q = embed_v2_dual(interp, p)
                dists = {
                    vid: round(dist_dual(q, rlist), 5)
                    for vid, rlist in refs_v2.items()
                }
            else:
                q = embed_single(interp, p, use_norm=False, top_frac=1.0)
                dists = {
                    vid: round(dist_raw(q, rlist), 5)
                    for vid, rlist in refs_raw.items()
                }
            out.append(
                {
                    "timeMs": sim_ms,
                    "steps": steps,
                    "stationaryDoor": is_door,
                    "phase": phase,
                    "distances": dists,
                }
            )
        return out

    # Framework 1: Online On-Device Multi-View Self-Adaptation simulation
    # On Day 2 (mild shift), any frame that confidently matches a landmark
    # (best <= 0.30, gap >= 0.09) appends its live v2 embedding to that landmark's
    # reservoir (cap = 4 views per landmark).
    adapted_v2: dict[str, list[tuple[np.ndarray, np.ndarray]]] = {
        vid: list(rlist) for vid, rlist in enroll_v2.items()
    }
    adapted_added = 0
    for ts, _, _, _ in walk_timeline:
        p = degrade_frame(frames[ts], "day2_mild")
        q = embed_v2_dual(interp, p)
        scored = sorted(
            ((dist_dual(q, rlist), vid) for vid, rlist in adapted_v2.items()),
            key=lambda x: x[0],
        )
        best_d, best_vid = scored[0]
        second_d = scored[1][0]
        if best_d <= 0.30 and (second_d - best_d) >= 0.09:
            if len(adapted_v2[best_vid]) < 4:
                adapted_v2[best_vid].append(q)
                adapted_added += 1

    # Stationary look-around sequence (v2)
    look_frames = []
    sim_ms = 0
    for ts, steps, _, phase in walk_timeline[:7]:  # up to fork1 (s1_end)
        sim_ms += 800
        q = embed_v2_dual(interp, crop_portrait(frames[ts]))
        look_frames.append(
            {
                "timeMs": sim_ms,
                "steps": steps,
                "stationaryDoor": False,
                "phase": phase,
                "distances": {
                    vid: round(dist_dual(q, rlist), 5)
                    for vid, rlist in enroll_v2.items()
                },
            }
        )
    # Now freeze steps=17 and look into alternate branch
    for ts in look_around_extra_ts:
        sim_ms += 800
        q = embed_v2_dual(interp, crop_portrait(frames[ts]))
        look_frames.append(
            {
                "timeMs": sim_ms,
                "steps": 17,
                "stationaryDoor": False,
                "phase": "look_branch",
                "distances": {
                    vid: round(dist_dual(q, rlist), 5)
                    for vid, rlist in enroll_v2.items()
                },
            }
        )

    return {
        "mall": video_path.stem,
        "adaptedViewsAdded": adapted_added,
        "clean_legacy_raw": make_walk_trace("clean", False, enroll_raw, enroll_v2),
        "clean_v2_dual": make_walk_trace("clean", True, enroll_raw, enroll_v2),
        "low_light_legacy_raw": make_walk_trace("low_light", False, enroll_raw, enroll_v2),
        "low_light_v2_dual": make_walk_trace("low_light", True, enroll_raw, enroll_v2),
        "day3_hard_v2_static": make_walk_trace("day3_hard", True, enroll_raw, enroll_v2),
        "day3_hard_v2_adapted": make_walk_trace("day3_hard", True, enroll_raw, adapted_v2),
        "stationary_look_around_v2": look_frames,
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
        default=Path("dataset_pipeline/review_artifacts/mall_video_eval/replay_traces.json"),
    )
    args = parser.parse_args()

    t0 = time.time()
    interp = load_embedder(args.model)
    malls = []
    for vp in sorted(args.videos_dir.glob("*.mp4")):
        malls.append(build_mall_replay(interp, vp))

    payload = {
        "generatedAt": "2026-12-20",
        "elapsedSec": round(time.time() - t0, 1),
        "mallCount": len(malls),
        "malls": malls,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    print(f"Generated replay traces for {len(malls)} malls in {payload['elapsedSec']}s -> {args.out}")


if __name__ == "__main__":
    main()
