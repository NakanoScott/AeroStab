#!/usr/bin/env python3
"""
AeroStab SAM 2 Video Predictor Worker (Apple Silicon MPS / CUDA / CPU).
Segments the selected target aircraft as an instance mask across all frames
(with positive target clicks/box + optional negative wingman clicks) and
outputs pure semantic-mask centroids for translation-only stabilization.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import numpy as np


def emit_progress(cur: int, total: int, msg: str):
    print(f"PROGRESS {cur} {total} {msg}", flush=True)


def extract_jpeg_frames(ffmpeg: str, video: str, out_dir: str, max_width: int, orig_w: int, orig_h: int, trim_start: int, trim_end: int):
    scale = min(1.0, float(max_width) / max(1.0, float(orig_w)))
    tw = max(64, (int(round(orig_w * scale)) // 2) * 2)
    th = max(64, (int(round(orig_h * scale)) // 2) * 2)

    if trim_end >= trim_start and (trim_start > 0 or trim_end >= 0):
        vf = f"trim=start_frame={trim_start}:end_frame={trim_end + 1},setpts=PTS-STARTPTS,scale={tw}:{th}"
    else:
        vf = f"scale={tw}:{th}"

    cmd = [
        ffmpeg, "-nostdin", "-v", "error",
        "-i", video,
        "-map", "0:v:0",
        "-fps_mode", "passthrough",
        "-vf", vf,
        "-q:v", "3",
        os.path.join(out_dir, "%06d.jpg"),
    ]
    subprocess.run(cmd, check=True)
    files = sorted(f for f in os.listdir(out_dir) if f.endswith(".jpg"))
    return len(files), tw, th


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--video", required=True)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--keyframes", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--checkpoint", required=True)
    parser.add_argument("--model-cfg", default="configs/sam2.1/sam2.1_hiera_small.yaml")
    parser.add_argument("--width", type=int, required=True)
    parser.add_argument("--height", type=int, required=True)
    parser.add_argument("--trim-start", type=int, default=0)
    parser.add_argument("--trim-end", type=int, default=-1)
    parser.add_argument("--max-width", type=int, default=1024)
    args = parser.parse_args()

    import torch
    from sam2.build_sam import build_sam2_video_predictor

    if torch.backends.mps.is_available():
        device = torch.device("mps")
    elif torch.cuda.is_available():
        device = torch.device("cuda")
    else:
        device = torch.device("cpu")

    with open(args.keyframes, "r", encoding="utf-8") as f:
        keyframes = json.load(f)

    if not keyframes:
        raise RuntimeError("No keyframes provided.")

    tmp_frames = tempfile.mkdtemp(prefix="aerostab_sam2_frames_")
    try:
        emit_progress(0, 100, "提取 SAM 2 视频帧序列...")
        n_frames, tw, th = extract_jpeg_frames(
            args.ffmpeg, args.video, tmp_frames, args.max_width, args.width, args.height, args.trim_start, args.trim_end
        )
        if n_frames == 0:
            raise RuntimeError("No frames extracted from video.")

        sx = float(tw) / float(args.width)
        sy = float(th) / float(args.height)
        trim_offset = max(0, args.trim_start)

        emit_progress(5, n_frames, f"加载 SAM 2 模型 ({device})...")
        predictor = build_sam2_video_predictor(args.model_cfg, args.checkpoint, device=device)

        with torch.inference_mode():
            state = predictor.init_state(video_path=tmp_frames)

            keyframe_indices = set()
            for kf in keyframes:
                fidx = max(0, min(n_frames - 1, int(kf["frameIndex"]) - trim_offset))
                keyframe_indices.add(fidx)
                cx = float(kf["centerX"]) * sx
                cy = float(kf["centerY"]) * sy
                bw = float(kf.get("boxWidth", 80)) * sx
                bh = float(kf.get("boxHeight", 80)) * sy

                points = [[cx, cy]]
                labels = [1]
                for neg in kf.get("negativePoints", []):
                    points.append([float(neg["x"]) * sx, float(neg["y"]) * sy])
                    labels.append(0)

                box = np.array([
                    max(0.0, cx - bw * 0.5),
                    max(0.0, cy - bh * 0.5),
                    min(float(tw - 1), cx + bw * 0.5),
                    min(float(th - 1), cy + bh * 0.5),
                ], dtype=np.float32)

                predictor.add_new_points_or_box(
                    inference_state=state,
                    frame_idx=fidx,
                    obj_id=1,
                    points=np.array(points, dtype=np.float32),
                    labels=np.array(labels, dtype=np.int32),
                    box=box,
                )

            masks_by_frame = {}

            def collect_propagation(reverse: bool, label: str):
                for out_frame_idx, out_obj_ids, out_mask_logits in predictor.propagate_in_video(
                    state, reverse=reverse
                ):
                    if 1 in out_obj_ids:
                        idx = list(out_obj_ids).index(1)
                        mask = (out_mask_logits[idx] > 0.0).cpu().numpy().squeeze()
                        masks_by_frame[int(out_frame_idx)] = mask
                    if len(masks_by_frame) % 5 == 0:
                        emit_progress(len(masks_by_frame), n_frames, label)

            collect_propagation(reverse=False, label="SAM 2 正向语义掩膜追踪中...")
            min_kf = min(keyframe_indices)
            if min_kf > 0:
                collect_propagation(reverse=True, label="SAM 2 反向补齐片头掩膜中...")

        # Convert semantic masks to pure centroid coordinates (with inertial linear fallback on occluded frames)
        results = []
        last_valid_x = float(keyframes[0]["centerX"])
        last_valid_y = float(keyframes[0]["centerY"])
        last_vx, last_vy = 0.0, 0.0
        last_bw = float(keyframes[0].get("boxWidth", 80))
        last_bh = float(keyframes[0].get("boxHeight", 80))

        for f in range(n_frames):
            mask = masks_by_frame.get(f)
            if mask is not None and mask.any():
                ys, xs = np.nonzero(mask)
                cx = float(xs.mean()) / sx
                cy = float(ys.mean()) / sy
                bw = float(xs.max() - xs.min() + 4) / sx
                bh = float(ys.max() - ys.min() + 4) / sy
                last_vx = 0.7 * last_vx + 0.3 * (cx - last_valid_x)
                last_vy = 0.7 * last_vy + 0.3 * (cy - last_valid_y)
                last_valid_x, last_valid_y = cx, cy
                last_bw, last_bh = bw, bh
                results.append({
                    "frameIndex": trim_offset + f,
                    "rawX": cx,
                    "rawY": cy,
                    "boxWidth": bw,
                    "boxHeight": bh,
                    "confidence": 0.96,
                    "isCoasting": False,
                    "isKeyframe": f in keyframe_indices,
                })
            else:
                # Brief full occlusion: coast along momentum
                last_valid_x += last_vx
                last_valid_y += last_vy
                last_vx *= 0.95
                last_vy *= 0.95
                results.append({
                    "frameIndex": trim_offset + f,
                    "rawX": last_valid_x,
                    "rawY": last_valid_y,
                    "boxWidth": last_bw,
                    "boxHeight": last_bh,
                    "confidence": 0.20,
                    "isCoasting": True,
                    "isKeyframe": f in keyframe_indices,
                })

        with open(args.output, "w", encoding="utf-8") as f:
            json.dump(results, f)
        emit_progress(n_frames, n_frames, "SAM 2 语义追踪完成")
    finally:
        shutil.rmtree(tmp_frames, ignore_errors=True)


if __name__ == "__main__":
    main()
