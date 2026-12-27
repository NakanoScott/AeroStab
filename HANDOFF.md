# AeroStab AI 交接文档 (`HANDOFF.md`)

> 最后更新时间：2026-12-27  
> 仓库路径：`/Users/nakanoscott/.gemini/antigravity/scratch/AeroStab`  
> **🔥 V2 架构重构与产品升级总蓝图（最高优先级必读！）**：[`ARCHITECTURE_V2_BLUEPRINT.md`](./ARCHITECTURE_V2_BLUEPRINT.md)  
> **现有 V1 模块与代码规范参考**：[`MODULE_GUIDE.md`](./MODULE_GUIDE.md)

---

> [!IMPORTANT]
> **战略转向与范围聚焦通知（给 GPT 6.3 Astra）**：  
> 1. **产品定位与战略收敛**：AeroStab 专为**航展拍摄的战斗机飞行画面**防抖而生。经评估，放弃早期「被遮挡后靠惯性在数秒内不丢追」的高难设计，**V2 先把「完全无遮挡、飞机未跑出画面」的场景做到商业级极致**，不再在 V1 复杂的单块 LK + 遮挡滑行状态机上小修小补。  
> 2. **两大核心刚需（必须作为一等公民打磨与守护）**：  
>    - **应用内视频裁剪**：头尾废片先截取掉，再对精华片段执行防抖与导出；  
>    - **无损 10-bit 4:2:2 原始 Log 直出**：完整保留 Log 动态范围、高光宽容度与暗部细节，绝不转 8-bit 或烘焙 LUT。  
> 3. **请先完整阅读 [`ARCHITECTURE_V2_BLUEPRINT.md`](./ARCHITECTURE_V2_BLUEPRINT.md)**，按其 **Phase 0 → Phase 6** 路线图推进（CoreML 自动飞机识别框 + 掩膜内多点 KLT/相位相关 + 离线全局互补轨迹融合 + L1/QP 最优路径与动态缩放 + Metal 视口与后期稳定效果可视化指示系统 + 专业级 UI 重构）。  
> 下方内容仅作为 **V1 代码现状快照与历史调试记录** 保留供参考；旧版 P0-1（V1 单块 LK 跳变 Bug）可随 V2 追踪引擎替换一并淘汰，无需在旧状态机上过度投入。

---

## 1. V1 当前项目状态快照（已打下的底子）

AeroStab 已完成完整 macOS 原生 `.app` 应用开发，涵盖用户全部核心需求与三轮迭代优化：
- **已完成并验证通过的功能**：
  1. **10-bit / 12-bit 原始 Log 零还原直出**：支持 ProRes（422 LT / 422 / 422 HQ / 4444）与 H.265 10-bit（4:2:2 `libx265` / 4:2:0 `hevc_videotoolbox`，`hvc1`），实测 10-bit 亮度均值漂移仅 `0.21–0.23 / 1023`，高光 `1019` 与 BT.2020/bt2020-10/bt2020nc 标签及原音轨完整保留。
  2. **纯 X/Y 平移平滑与防出框弹性裁切**：零相位高斯 / Savitzky-Golay 滤波 + `tanh` 弹性最大裁切上限 + DaVinci Resolve Fusion `.setting` 一键复制粘贴。
  3. **截取中间一段（入点 `I` / 出点 `O`）**：时间线手柄拖拽、按钮/快捷键、追踪裁剪、10-bit Log 与同步音频裁剪导出、Fusion 相对帧 `[0..N-1]` 均已端到端验证通过（实测 `f20–95` 精确输出 76 帧）。
  4. **高速流畅播放与时间线点击跳转**：`PreviewFrameStore` 升级为 360 帧 BGRA + 240 帧 `CGImage` 双级缓存 + `AVAssetReader`/持久 FFmpeg 流式预解码（实测含 S-Log3 监看 LUT 吞吐 **213.9 fps**）+ 60Hz 墙钟同步播放 + 原生 AppKit `TimelineTrackNSView` 单击即跳。
  5. **三步向导式 UI 重构**：顶栏精简，侧栏重构为 `① 选片追踪 → ② 防抖调优 → ③ 导出 Log`，新增一键场景预设与高级选项折叠。
  6. **全新 C 语言金字塔 IRLS Huber Lucas-Kanade 追踪内核**：已在 `Sources/CAeroCore/aero_core.c` 与 `Sources/AeroStab/Core/AircraftTracker.swift` 落盘编译，但**存在 1 个 P0 待修 Bug（见下方第 2 节）**。

- **打包产物同步状态（注意！）**：
  - 仓库内 `AeroStab.app`（`Dec 1 17:44`）：包含最新的 LK 追踪内核与三步向导式 UI。
  - 启动台 `/Applications/AeroStab.app`（旧版）：**尚未同步**最新一次改动，需在修复 P0 Bug 并跑通验证测试后重新覆盖同步。

---

## 2. 最高优先级待办任务（接手后立刻从这里开始）

### P0-1：排查并修复新 LK 追踪器中的单帧 `117.75 px` 跳变 Bug
- **现象与上次实测数据**（运行 `python3 scripts/run_verification_suite.py`）：
  ```text
  Tracking Mean Error (All 120 frames)        : 6.63 px     (断言要求 < 4.5 px -> 失败)
  Tracking Mean Error (90° Barrel Roll f25-65): 3.68 px     (断言要求 < 3.5 px)
  Tracking Mean Error (Post-Wingman f85-119)  : 0.26 px     (极佳！证明正常帧精度已达 0.26 px 亚像素级)
  Frame-to-Frame Micro-Twitch (Non-occluded)  : RMS=12.37 px | Max=117.75 px  <-- 关键线索！
  High-Freq Telephoto Jitter Reduction        : 90.0%
  ```
- **如何 10 秒定位**：
  1. 运行 `python3 scripts/run_verification_suite.py` 生成 `/tmp/aerostab_verify/telemetry.csv`。
  2. 打印 `err > 1.5` 或 `coasting == 1` 的帧（注意 Python 3.9 f-string 里不要放反斜杠）：
     ```bash
     python3 -c '
     import csv, math
     rows = list(csv.DictReader(open("/tmp/aerostab_verify/telemetry.csv")))
     for i, r in enumerate(rows):
         t = i / 119.0
         sx = 460.0 + 340.0 * t + 55.0 * math.exp(-((i - 85.0) / 10.0) ** 2)
         sy = 350.0 - 40.0 * math.sin(math.pi * t)
         gx = sx + 16.0 * math.sin(i * 1.15) + 9.0 * math.cos(i * 2.35)
         gy = sy + 13.0 * math.cos(i * 1.42) + 7.5 * math.sin(i * 2.71)
         rx, ry = float(r["raw_x"]), float(r["raw_y"])
         err = math.hypot(rx - gx, ry - gy)
         if err > 1.5 or r["coasting"] == "1":
             cf, co = float(r["confidence"]), r["coasting"]
             print(f"f={i:3d} gt=({gx:6.1f},{gy:6.1f}) trk=({rx:6.1f},{ry:6.1f}) err=({rx-gx:+6.2f},{ry-gy:+6.2f}) |e|={err:6.2f} conf={cf:.2f} coast={co}")
     '
     ```
- **最高概率根因排查清单**：
  1. **`bridgeCoastedGaps`（`AircraftTracker.swift` 约第 430–476 行）切线速度过冲**：
     `vx0 = ((pre.rawX - samples[prePrevIdx].rawX) / dtPre) * span` 在高频大振幅手震（±25px/帧）下，若 `pre` 刚好处于手震波峰、`prePrevIdx` 在波谷，乘以 `span`（~12 帧）后 Hermite 切线会瞬间过冲 **±100px**！应改用 `smoothPos`/线性插值或对切线做速度限幅（如 clamped to `±20 px/frame`），或直接用平缓线性/低通速度做 Hermite 桥接。
  2. **`isMergeNow` 进入/退出边界（`AircraftTracker.swift` 第 685–780 行）**：
     检查是否在第 72 帧或第 83 帧（测试脚本非遮挡统计窗口 `72 <= i <= 83` 的紧邻帧！）发生了 1 帧单点误匹配或 `ReLock` 跳变。
  3. **`aero_pyramid_lk_track` 粗搜索越界或偶发次峰（`aero_core.c` `pyramid_coarse_search`）**：
     当 `maxRadius = 110` 且僚机飞入搜索半径内时，Level 2（1/4 缩放）可能选到僚机作为全局最大值；可在 `pyramid_coarse_search` 中给距 `initX/initY` 较远的候选加轻微距离先验惩罚（如 `sc - 0.0008 * dist`）以抑制相同外观的远距离僚机次峰。
- **验收标准**：
  - `python3 scripts/run_verification_suite.py` **100% EXIT 0 通过**；
  - 重点关注 `Mean Error < 3.0 px`、`90° Barrel Roll < 2.5 px`、`Post-Wingman < 1.5 px`、`Frame-to-Frame Micro-Twitch RMS < 1.0 px` 且无单帧巨幅尖峰（`Max < 4.0 px`）。

### P0-2：修复验证通过后，重新构建并同步启动台 App
```bash
# 1. 重新编译、打包并签名
/Users/nakanoscott/.gemini/antigravity/scratch/AeroStab/scripts/build_app.sh

# 2. 跑通完整端到端测试套件
python3 /Users/nakanoscott/.gemini/antigravity/scratch/AeroStab/scripts/run_verification_suite.py

# 3. 同步至 /Applications 并刷新 LaunchServices（需要沙盒外权限）
rm -rf /Applications/AeroStab.app
ditto /Users/nakanoscott/.gemini/antigravity/scratch/AeroStab/AeroStab.app /Applications/AeroStab.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/AeroStab.app
codesign --verify --deep --strict /Applications/AeroStab.app
```

### P1：实拍航展 Log 素材专项增强（如用户继续反馈）
- **低反差 Log 追踪增强**：目前 `aero_rgba_to_track_luma` 是线性转换，若遇极灰的 S-Log3/N-Log 隐身涂装战机 + 雾霾背景，可在 `aero_pyramid_lk_track` 前对局部 ROI 增加自适应直方图/对比度拉伸或 Sobel 梯度幅值融合通道（仅用于追踪计算，不影响导出）。
- **用户实拍视频回归**：若用户提供一段真实航展素材片段，建议在 `AeroStab --self-test` 上实测帧间平滑度与稳定后视频视觉观感。
- **4K 60/120fps 播放性能进一步优化**：若 4K 10-bit 4:2:2 素材拖动/播放仍感吃力，可检查 `PreviewFrameStore.previewMaxWidth`（当前 `1024`，播放态可考虑动态降至 `854`、暂停态用 `1280`）以及 `streamViaFFmpeg` 中 `trim=start_frame` 在长视频后半段（>1000 帧）的跳过延迟问题（可对 >600 帧改用 `-ss` 粗跳关键帧策略）。

---

## 3. 开发环境与踩坑防雷手册（必读！）

1. **不要直接运行 `swift build`**：
   - 本机（无 `Xcode.app`，仅 CommandLineTools）在 `/Library/Developer/CommandLineTools/usr/include/swift/` 存在 CLT 15→16 升级残留的 `module.modulemap` 与 `bridging.modulemap` 冲突。
   - **永远使用 `./scripts/build_app.sh`**（它自动生成 `.build-release/clt_bridging_fix.yaml` VFS overlay 遮蔽冲突文件，并复用 `/tmp/swift_mod_cache_clean`）。
   - **首次冷构建模块缓存**（例如重启后 `/tmp/swift_mod_cache_clean` 被系统清空）需要 **约 60–90 秒**，属正常现象，切勿中途强杀并切勿删掉 `-wmo`（并行 `swift-frontend` 会死锁在 `.swiftmodule.lock` 上）。
2. **FFmpeg 9.0 兼容性**：
   - 本机 `/opt/homebrew/bin/ffmpeg` 是 **FFmpeg 9.0.2**，**已彻底移除 `-vsync`**，必须统一用 `-fps_mode passthrough`。
   - 所有 `Process()` 调用 FFmpeg **必须**带 `-nostdin` 且 `proc.standardInput = FileHandle.nullDevice`，否则会无限阻塞在第一帧读取。
   - 不要在 `proc.run()` 之后手动 `close()` `outPipe.fileHandleForWriting`（`Foundation.Process` 内部已管理子端关闭）。
3. **Agent 沙盒与宿主机行为差异**：
   - 在 Agent 沙盒内运行测试时，`prores_videotoolbox` 与 `hevc_videotoolbox` 会返回 `-12908`（XPC 受限），`LogExportEngine` 的预检会自动无损回退到 `prores_ks` / `libx265`；用户双击 `/Applications/AeroStab.app` 正常运行时硬件编码器会正常生效。**切勿删除该硬件预检与回退机制**。
   - 同理，不要在沙盒内对 `/Applications` 直接写而不请求提权，也不要修改 `/Library/Developer/CommandLineTools`。
4. **Python 版本注意**：
   - 系统默认 `/usr/bin/python3` 为 **Python 3.9.6**（未安装 `numpy`/`torch`/`sam2`）。`run_verification_suite.py` 刻意仅依赖 Python 标准库，确保零外部依赖随时可跑；编写脚本时注意兼容 3.9 语法（如 f-string 表达式内不可含反斜杠）。
5. **Log 色彩保真红线**：
   - 严禁让导出路径经过 `AVAssetReader`/`CoreImage`/`NSImage`/OpenCV 8-bit，严禁在导出端调用 `aero_apply_log_preview_rgba`。每次改动 `LogExportEngine` 或 `aero_core.c` 后，务必用 `run_verification_suite.py` 校验 `pix_fmt=yuv422p10le`、色彩标签与 10-bit 均值漂移（`< 1.0 / 1023`）。

---

## 4. 关键代码入口速查

| 想要修改什么 | 直接查看文件与关键函数 |
| :--- | :--- |
| 亚像素 LK / 金字塔搜索 / 轮廓 / 10-bit 重采样 | `Sources/CAeroCore/aero_core.c` (`aero_pyramid_lk_track`, `pyramid_coarse_search`, `run_irls_lk_refinement`, `aero_sky_silhouette_track`, `aero_resample_plane16`) |
| 追踪仲裁、合并检测、Hermite 遮挡桥接、双向融合 | `Sources/AeroStab/Core/AircraftTracker.swift` (`SinglePassTrackerState.step`, `bridgeCoastedGaps`, `trackBidirectionalMultiKeyframe`) |
| 平滑滤波、弹性最大裁切、无黑边缩放 | `Sources/AeroStab/Core/TrajectorySmoother.swift` (`solve`, `applyElasticSpringLimit`) |
| 10-bit/12-bit Log 导出与编码器参数 | `Sources/AeroStab/Core/LogExportEngine.swift` (`export`, `selectEncoder`, `resolveColorTags`) |
| 播放流畅度、帧缓存、精确帧号对齐 | `Sources/AeroStab/Core/PreviewFrameStore.swift` & `WorkspaceViewModel.swift` (`startPlayback`, `advancePlaybackTick`, `reloadCurrentFrame`) |
| 时间线单击跳转、入出点手柄、示波器 | `Sources/AeroStab/Views/TelemetryTimelineView.swift` (`TimelineTrackNSView`) |
| 向导侧栏、一键预设、高级折叠 | `Sources/AeroStab/Views/InspectorSidebarView.swift` |
| CLI 自检与压力测试 | `Sources/AeroStab/AeroStabApp.swift` (`AeroStabSelfTest`) & `scripts/run_verification_suite.py` |
