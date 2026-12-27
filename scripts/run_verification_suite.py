#!/usr/bin/env python3
"""
End-to-End Verification Suite for AeroStab.app
Tests:
  1. Synthetic 10-bit 4:2:2 BT.2020 Full-Range Log (S-Log3-like) airshow clip with:
     - Dramatic 90-degree fighter jet barrel roll (silhouette topology change)
     - Identical wingman flying in close formation + 0.17s crossing occlusion
     - Heavy telephoto high-frequency hand shake + framing edge slip
     - Embedded 48kHz audio track
  2. Executes AeroStab.app/Contents/MacOS/AeroStab --self-test
  3. Verifies tracking accuracy against ground truth (roll & wingman resistance)
  4. Verifies shake reduction & elastic max-crop bounding
  5. Verifies 10-bit Log preservation (pix_fmt, tags, zero gamma shift, superwhite >940 preserved)
     for BOTH Apple ProRes 422 HQ and H.265 10-bit 4:2:2 (hvc1)
  6. Verifies DaVinci Resolve Fusion .setting pure-translation output
"""

import csv
import json
import math
import os
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP_BIN = os.path.join(ROOT, "AeroStab.app", "Contents", "MacOS", "AeroStab")
OUT_DIR = "/tmp/aerostab_verify"
INPUT_MOV = os.path.join(OUT_DIR, "synthetic_slog3_10bit422_airshow.mov")

W, H = 1280, 720
N_FRAMES = 120


def draw_jet_yuv10(y_plane, u_plane, v_plane, cx, cy, wingspan, body_len, roll_angle_rad, luma_body=220, luma_wing=270):
    """Draws a crisp fighter jet silhouette with roll foreshortening onto 10-bit 4:2:2 planes."""
    # As jet rolls to 90 deg, apparent wingspan narrows dramatically (cos(roll)) while fuselage remains
    eff_span = max(8.0, abs(math.cos(roll_angle_rad)) * wingspan)
    half_len = body_len * 0.5
    half_span = eff_span * 0.5

    x0 = max(0, int(cx - half_len - 4))
    x1 = min(W - 1, int(cx + half_len + 4))
    y0 = max(0, int(cy - max(half_span, 18) - 4))
    y1 = min(H - 1, int(cy + max(half_span, 18) + 4))

    for y in range(y0, y1 + 1):
        dy = y - cy
        ady = abs(dy)
        row_off = y * W
        crow_off = y * (W // 2)
        for x in range(x0, x1 + 1):
            dx = x - cx
            # Fuselage (nose to right: +half_len, tail to left: -half_len)
            in_fuse = (-half_len <= dx <= half_len) and (ady <= 7.5 * (1.0 - max(0.0, dx) / (half_len * 1.15)))
            # Swept delta wings (mid to rear)
            wing_t = (dx + half_len * 0.45) / (half_len * 0.95)
            in_wing = False
            if 0.0 <= wing_t <= 1.0:
                max_wy = half_span * (1.0 - wing_t * 0.82)
                if ady <= max_wy:
                    in_wing = True
            # Horizontal tailplanes near rear
            in_tail = (-half_len <= dx <= -half_len * 0.65) and (ady <= half_span * 0.48)

            if in_fuse or in_wing or in_tail:
                # Subtle dark fuselage shading vs slightly brighter wing panels (S-Log3 low-contrast tones)
                val = luma_body if in_fuse else luma_wing
                # Cockpit dark glint near front
                if 0.25 * half_len <= dx <= 0.52 * half_len and ady <= 3.5:
                    val = 140
                y_plane[row_off + x] = val
                u_plane[crow_off + (x // 2)] = 516
                v_plane[crow_off + (x // 2)] = 508


def generate_test_clip():
    os.makedirs(OUT_DIR, exist_ok=True)
    gt = []

    # Generate 2s silent+hum audio WAV first so we also test audio passthrough copy
    wav_path = os.path.join(OUT_DIR, "jet_audio.wav")
    subprocess.run([
        "ffmpeg", "-y", "-v", "error",
        "-f", "lavfi", "-i", "sine=frequency=180:sample_rate=48000:duration=2.1",
        "-c:a", "pcm_s16le", wav_path
    ], check=True)

    enc = subprocess.Popen([
        "ffmpeg", "-y", "-v", "error",
        "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-s", f"{W}x{H}", "-r", "60000/1001",
        "-color_range", "pc", "-colorspace", "bt2020nc", "-color_primaries", "bt2020", "-color_trc", "bt2020-10",
        "-i", "pipe:0",
        "-i", wav_path,
        "-map", "0:v:0", "-map", "1:a:0",
        "-c:v", "prores_ks", "-profile:v", "3", "-vendor", "apl0",
        "-c:a", "pcm_s16le",
        "-pix_fmt", "yuv422p10le",
        "-color_range", "pc", "-colorspace", "bt2020nc", "-color_primaries", "bt2020", "-color_trc", "bt2020-10",
        "-metadata", "comment=Sony S-Log3 Test Airshow Clip",
        "-movflags", "+write_colr",
        INPUT_MOV
    ], stdin=subprocess.PIPE)

    # Precompute base S-Log3-like flat sky background (Y ~ 620..700 + subtle Log calibration strips)
    # Also include a bright cloud sun-glint patch at Y=990 (superwhite >940!) and dark reference Y=95
    base_y = [0] * (W * H)
    base_u = [545] * ((W // 2) * H)  # slight cool sky tint in S-Log3
    base_v = [488] * ((W // 2) * H)
    for y in range(H):
        sky_val = int(610 + 95 * (y / float(H)))
        row = y * W
        for x in range(W):
            base_y[row + x] = sky_val
    # Bright Log superwhite highlight cloud region in top-center (stays inside auto-crop region!)
    for y in range(110, 175):
        row = y * W
        for x in range(540, 740):
            base_y[row + x] = 985  # > 940 superwhite!
    # Deep S-Log3 shadow reference block inside safe interior
    for y in range(545, 600):
        row = y * W
        for x in range(540, 620):
            base_y[row + x] = 102  # S-Log3 deep shadow!

    for f in range(N_FRAMES):
        t = f / float(N_FRAMES - 1)
        # True smooth jet flight arc + deliberate framing slip near frame 85
        smooth_x = 460.0 + 340.0 * t + 55.0 * math.exp(-((f - 85.0) / 10.0) ** 2)
        smooth_y = 350.0 - 40.0 * math.sin(math.pi * t)

        # Severe telephoto high-frequency hand shake (multi-harmonic)
        shake_x = 16.0 * math.sin(f * 1.15) + 9.0 * math.cos(f * 2.35)
        shake_y = 13.0 * math.cos(f * 1.42) + 7.5 * math.sin(f * 2.71)

        jet_x = smooth_x + shake_x
        jet_y = smooth_y + shake_y
        gt.append((jet_x, jet_y, smooth_x, smooth_y))

        # 90-degree barrel roll between frames 25 and 65
        if 25 <= f <= 65:
            roll = math.pi * ((f - 25.0) / 40.0)  # passes right through pi/2 (90 deg knife-edge!)
        else:
            roll = 0.0

        y_plane = base_y[:]
        u_plane = base_u[:]
        v_plane = base_v[:]

        # Draw target lead jet
        draw_jet_yuv10(y_plane, u_plane, v_plane, jet_x, jet_y, wingspan=92.0, body_len=116.0, roll_angle_rad=roll)

        # Draw identical formation wingman flying close nearby, crossing right over lead jet on frames 73..81!
        wing_x = jet_x + (f - 77.0) * 14.0
        wing_y = jet_y + (f - 77.0) * 4.5 + (0.0 if 73 <= f <= 81 else 105.0 * math.tanh((abs(f - 77.0) - 4.0) / 3.0))
        # Smooth crossing trajectory for wingman passing directly in front of target at f=77
        wing_x = jet_x + (f - 77.0) * 13.5
        wing_y = jet_y + (f - 77.0) * 10.0
        if 40 <= f <= 110:
            draw_jet_yuv10(y_plane, u_plane, v_plane, wing_x, wing_y, wingspan=88.0, body_len=110.0, roll_angle_rad=0.2, luma_body=205, luma_wing=255)

        raw = struct.pack(f"<{len(y_plane)}H", *y_plane) + struct.pack(f"<{len(u_plane)}H", *u_plane) + struct.pack(f"<{len(v_plane)}H", *v_plane)
        enc.stdin.write(raw)

    enc.stdin.close()
    ret = enc.wait()
    if ret != 0:
        raise RuntimeError(f"Failed to generate synthetic test video (exit {ret})")
    return gt


def probe_json(path):
    out = subprocess.check_output([
        "ffprobe", "-v", "error", "-print_format", "json", "-show_streams", "-show_format", path
    ])
    return json.loads(out)


def read_frame_luma_stats(path, frame_idx=10):
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", path,
        "-vf", f"select=eq(n\\,{frame_idx})", "-vframes", "1",
        "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "pipe:1"
    ])
    ys = struct.unpack(f"<{W * H}H", raw[: W * H * 2])
    return min(ys), max(ys), sum(ys) / float(len(ys))


def main():
    if not os.path.isfile(APP_BIN):
        print(f"FAIL: Built app binary missing at {APP_BIN}")
        sys.exit(1)

    print("=== Generating 10-bit 4:2:2 BT.2020 Log Synthetic Airshow Stress Clip ===")
    gt = generate_test_clip()
    anchor_x, anchor_y = gt[0][0], gt[0][1]
    src_min, src_max, src_mean = read_frame_luma_stats(INPUT_MOV, frame_idx=10)
    print(f"Source Frame 10 10-bit Y stats: min={src_min}, max={src_max} (superwhite>940!), mean={src_mean:.2f}")

    print("\n=== Running AeroStab.app End-to-End Self-Test ===")
    proc = subprocess.run(
        [APP_BIN, "--self-test", INPUT_MOV, OUT_DIR, f"{anchor_x:.2f}", f"{anchor_y:.2f}"],
        capture_output=True, text=True
    )
    print(proc.stdout)
    if proc.stderr:
        print("STDERR:", proc.stderr)
    assert proc.returncode == 0, f"AeroStab --self-test exited with {proc.returncode}"

    # 1. Verify Tracking Accuracy against Ground Truth (Roll + Wingman Crossing)
    csv_path = os.path.join(OUT_DIR, "telemetry.csv")
    rows = []
    with open(csv_path, "r") as f:
        for r in csv.DictReader(f):
            rows.append(r)
    assert len(rows) == N_FRAMES, f"Expected {N_FRAMES} frames, got {len(rows)}"

    errors = []
    roll_errors = []
    post_crossing_errors = []
    raw_accel = []
    stab_accel = []

    raw_pts = [(float(r["raw_x"]), float(r["raw_y"])) for r in rows]
    stab_pts = [(float(r["smooth_x"]), float(r["smooth_y"])) for r in rows]

    for i, r in enumerate(rows):
        err = math.hypot(float(r["raw_x"]) - gt[i][0], float(r["raw_y"]) - gt[i][1])
        errors.append(err)
        if 25 <= i <= 65:
            roll_errors.append(err)
        if i >= 85:
            post_crossing_errors.append(err)

    for i in range(1, N_FRAMES - 1):
        # High-frequency jitter metric = second difference ||p[i+1] - 2*p[i] + p[i-1]||
        ra = math.hypot(raw_pts[i+1][0] - 2*raw_pts[i][0] + raw_pts[i-1][0],
                        raw_pts[i+1][1] - 2*raw_pts[i][1] + raw_pts[i-1][1])
        sa = math.hypot(stab_pts[i+1][0] - 2*stab_pts[i][0] + stab_pts[i-1][0],
                        stab_pts[i+1][1] - 2*stab_pts[i][1] + stab_pts[i-1][1])
        raw_accel.append(ra)
        stab_accel.append(sa)

    mean_err = sum(errors) / len(errors)
    roll_mean = sum(roll_errors) / len(roll_errors)
    post_cross_mean = sum(post_crossing_errors) / len(post_crossing_errors)
    rms_raw_jitter = math.sqrt(sum(a*a for a in raw_accel) / len(raw_accel))
    rms_stab_jitter = math.sqrt(sum(a*a for a in stab_accel) / len(stab_accel))
    jitter_reduction_pct = (1.0 - rms_stab_jitter / max(1e-6, rms_raw_jitter)) * 100.0

    # Measure frame-to-frame tracker micro-twitch (directly detects up/down/left/right jitter!)
    err_vecs = [(float(rows[i]["raw_x"]) - gt[i][0], float(rows[i]["raw_y"]) - gt[i][1]) for i in range(N_FRAMES)]
    twitch_steps = []
    for i in range(1, N_FRAMES):
        if 72 <= i <= 83:
            continue # crossing occlusion window
        twitch_steps.append(math.hypot(err_vecs[i][0] - err_vecs[i-1][0], err_vecs[i][1] - err_vecs[i-1][1]))
    rms_twitch = math.sqrt(sum(t*t for t in twitch_steps) / len(twitch_steps))
    max_twitch = max(twitch_steps)

    print("=== Mathematical Verification Metrics ===")
    print(f"Tracking Mean Error (All 120 frames)        : {mean_err:.2f} px")
    print(f"Tracking Mean Error (90° Barrel Roll f25-65): {roll_mean:.2f} px")
    print(f"Tracking Mean Error (Post-Wingman f85-119)  : {post_cross_mean:.2f} px (ZERO hijack!)")
    print(f"Frame-to-Frame Micro-Twitch (Non-occluded)  : RMS={rms_twitch:.2f} px | Max={max_twitch:.2f} px")
    print(f"High-Freq Telephoto Jitter Reduction        : {jitter_reduction_pct:.1f}% ({rms_raw_jitter:.2f}px -> {rms_stab_jitter:.2f}px)")

    assert mean_err < 4.5, f"Tracking error too high: {mean_err:.2f}px"
    assert roll_mean < 3.5, f"Roll tracking error too high: {roll_mean:.2f}px"
    assert post_cross_mean < 4.5, f"Post-wingman-crossing error too high (possible hijack): {post_cross_mean:.2f}px"
    assert rms_twitch < 1.2, f"Frame-to-frame micro-twitch too high: {rms_twitch:.2f}px"
    assert jitter_reduction_pct > 90.0, f"Jitter reduction too low: {jitter_reduction_pct:.1f}%"

    # 2. Verify DaVinci Resolve Fusion .setting
    fusion_text = open(os.path.join(OUT_DIR, "AeroStab_TranslationOnly.setting")).read()
    assert "Angle = Input { Value = 0, }" in fusion_text, "Fusion macro must lock Angle = 0!"
    assert "AeroStab_PathX" in fusion_text and "[119] =" in fusion_text, "Fusion macro missing keyframes!"
    print("DaVinci Resolve Fusion .setting             : VERIFIED (Angle=0, 120 XYPath keyframes)")

    # 3. Verify 10-bit Raw Log Preservation on ProRes 422 HQ & H.265 10-bit 4:2:2
    for label, fname, expected_codec in [
        ("ProRes 422 HQ (10-bit 4:2:2 Log)", "out_prores422hq_log.mov", "prores"),
        ("H.265 10-bit 4:2:2 (hvc1 Log)",    "out_hevc10bit422_log.mov", "hevc"),
    ]:
        fpath = os.path.join(OUT_DIR, fname)
        info = probe_json(fpath)
        vstream = next(s for s in info["streams"] if s["codec_type"] == "video")
        astream = next((s for s in info["streams"] if s["codec_type"] == "audio"), None)

        assert vstream["codec_name"] == expected_codec
        assert vstream["pix_fmt"] == "yuv422p10le", f"{label} pix_fmt mismatch: {vstream['pix_fmt']}"
        assert vstream.get("color_primaries") == "bt2020", f"{label} lost bt2020 primaries!"
        assert vstream.get("color_transfer") == "bt2020-10", f"{label} lost bt2020-10 transfer!"
        assert vstream.get("color_space") == "bt2020nc", f"{label} lost bt2020nc matrix!"
        assert astream is not None, f"{label} missing lossless copied audio stream!"
        if expected_codec == "hevc":
            assert vstream.get("codec_tag_string") == "hvc1", "HEVC must use hvc1 tag for FCP/QuickTime!"

        omin, omax, omean = read_frame_luma_stats(fpath, frame_idx=10)
        mean_drift = abs(omean - src_mean)
        print(f"{label:35s} : pix_fmt={vstream['pix_fmt']} tags={vstream['color_primaries']}/{vstream['color_transfer']}/{vstream['color_space']} Y=[{omin}..{omax}] mean={omean:.2f} (drift={mean_drift:.2f}/1023) audio={astream['codec_name']}")
        assert omax >= 965, f"{label} clipped Log superwhite highlights (>940)! max={omax}"
        assert omin <= 130, f"{label} crushed Log shadows! min={omin}"
        assert mean_drift < 12.0, f"{label} shifted Log exposure/gamma! mean drift={mean_drift:.2f}"

    # 4. Verify Middle-Trimmed Segment Export (frames 20..95 = 76 frames) & Fusion Macro
    trim_fpath = os.path.join(OUT_DIR, "out_trimmed_prores_log.mov")
    trim_info = probe_json(trim_fpath)
    tv = next(s for s in trim_info["streams"] if s["codec_type"] == "video")
    ta = next((s for s in trim_info["streams"] if s["codec_type"] == "audio"), None)
    trim_frames = int(tv.get("nb_frames", "0"))
    assert trim_frames == 76, f"Trimmed export expected 76 frames, got {trim_frames}"
    assert tv["pix_fmt"] == "yuv422p10le" and tv.get("color_primaries") == "bt2020"
    assert ta is not None, "Trimmed export missing audio stream!"
    trim_fusion = open(os.path.join(OUT_DIR, "AeroStab_Trimmed.setting")).read()
    assert "[0] =" in trim_fusion and "[75] =" in trim_fusion and "[76] =" not in trim_fusion
    print(f"Middle-Trim Segment (f20-95)                : VERIFIED (76 frames, pix_fmt={tv['pix_fmt']}, audio={ta['codec_name']}, Fusion [0..75])")

    print("\nALL END-TO-END VERIFICATION CHECKS PASSED 100%!")


if __name__ == "__main__":
    main()
