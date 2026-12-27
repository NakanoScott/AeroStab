# AeroStab 模块架构与设计规范指南 (`MODULE_GUIDE.md`)

> 适用仓库：`/Users/nakanoscott/.gemini/antigravity/scratch/AeroStab`  
> 目标平台：macOS 14.0+（Apple Silicon ARM64 原生优化，实测环境 macOS 15.2 / Apple M1 Max / Swift 6.0.3 / FFmpeg 9.0.2）  
> 核心定位：**超长焦航展战斗机纯平移防抖 & 10-bit/12-bit 原始 Log 无损直出工作站**

---

## 1. 核心架构不变量（Architectural Invariants）

在修改或扩展任何模块时，**必须严格遵守**以下五条系统级红线：

1. **纯 X/Y 平移防抖（Translation Only）**：
   - 数学与像素重采样层严格只做水平/垂直平移 `(dx, dy)` 与均匀居中缩放 `scale >= 1.0`。
   - **绝对禁止**引入旋转（Rotation）、错切（Shear）或透视（Perspective）矩阵，防止战斗机桶滚/大过载机动与尾喷口热浪引发果冻扭曲。
2. **10-bit / 12-bit 原始 Log 零还原直出**：
   - 导出管线（`LogExportEngine` + `CAeroCore`）必须在原始 10-bit/12-bit 平面 YUV（`yuv422p10le` / `yuv420p10le` / `yuv444p12le`）上直接插值，**绝不经 8-bit RGB、绝不套用任何 LUT、绝不触发 `pc ↔ tv` 动态范围压缩**。
   - `aero_apply_log_preview_rgba`（S-Log3 / N-Log / 通用 Log 监看辅助）**仅限预览视口**，物理隔离于导出路径之外。
3. **预览、追踪、导出三端严格帧号对齐**：
   - 预览（`PreviewFrameStore`）使用精确有理数 `CMTime(value: frame * fpsDen, timescale: fpsNum)` 且 `requestedTimeTolerance = .zero`；FFmpeg 裁剪均采用 `trim=start_frame=A:end_frame=B+1,setpts=PTS-STARTPTS`。
   - 任意 ±1 帧错位都会导致防抖偏移 `dx[k]` 作用到第 `k±1` 帧画面上，使手震翻倍。
4. **子进程管道与 FFmpeg 9.0 安全规范**：
   - 所有通过 `Foundation.Process` 启动的 `ffmpeg` 必须携带 `-nostdin` 且 `proc.standardInput = FileHandle.nullDevice`（避免后台无 TTY 触发 `SIGTTIN` 阻塞在帧 0）。
   - 必须使用 `-fps_mode passthrough`（FFmpeg 9.0 已移除 `-vsync 0`）。
   - 所有长管道必须异步排空 `stderr` 或重定向至 `FileHandle.nullDevice`。
5. **坐标系统一约定**：
   - 追踪与稳定坐标均采用**原片全分辨率像素坐标**，原点在左上角（`X` 向右为正，`Y` 向下为正）。
   - 图像平移量定义：`dx = smoothX - rawX`，`dy = smoothY - rawY`（正值代表图像内容向右/向下平移）。
   - 导出 DaVinci Resolve Fusion `.setting` 时转换为左下角归一化坐标：`Center.X = 0.5 + (dx * S) / W`，`Center.Y = 0.5 - (dy * S) / H`。

---

## 2. 系统分层与数据流架构

```mermaid
flowchart TD
    subgraph UI["SwiftUI / AppKit 表现层 (Sources/AeroStab/Views)"]
        MW["MainWorkspaceView\n顶栏 & 主布局"]
        VP["ViewportCanvasView\n视口渲染 / 分屏对比 / 框选 HUD"]
        TL["TelemetryTimelineView\nTimelineTrackNSView 点击跳转 / 入出点 / 示波器"]
        IS["InspectorSidebarView\n三步向导侧栏 (选片追踪 -> 防抖 -> 导出)"]
        ES["ExportSheetView / SAM2SetupSheetView"]
    end

    subgraph VM["状态协调层 (ViewModels)"]
        WVM["WorkspaceViewModel (@MainActor)\n视频状态 / 裁剪区间 / 60Hz 墙钟播放 / 追踪与导出调度"]
    end

    subgraph CORE["Swift 核心引擎层 (Sources/AeroStab/Core)"]
        PROBE["VideoProbeService\nffprobe 元数据 & Log 识别"]
        PREV["PreviewFrameStore\n360帧 BGRA 缓存 / AVAssetReader + FFmpeg 流式预解码"]
        TRK["AircraftTracker\n零抽动 LK 差分追踪 / 双向 AdjustTrack / 遮挡桥接"]
        SM["TrajectorySmoother\n零相位高斯 / SG 滤波 / 弹性最大裁切保护"]
        EXP["LogExportEngine\n10/12-bit YUV 管道 / VideoToolbox + 软编回退 / 导出校验"]
        FUS["FusionExporter\nDaVinci .setting 宏 & CSV"]
        SAM["SAM2Bridge\nPython MPS 外挂协议"]
    end

    subgraph NATIVE["C / GCD 原生计算内核 (Sources/CAeroCore)"]
        C_LK["aero_pyramid_lk_track / aero_match_ref_patch\n3层金字塔 W-ZNCC + IRLS Huber 高斯-牛顿 + 前后向校验"]
        C_SIL["aero_sky_silhouette_track\n天空自适应连通域轮廓分割"]
        C_RES["aero_resample_plane16 / plane8\nGCD 多线程可分离 Bicubic/Lanczos3 + TPDF 微抖动"]
        C_LUT["aero_apply_log_preview_rgba\n仅预览用 Log 监看 LUT"]
    end

    subgraph EXT["外部运行时 / 框架"]
        FF["FFmpeg / FFprobe 9.x\nProRes / H.265 10-bit / 音频直拷"]
        AV["AVFoundation / AppKit / Vision"]
        PY["Resources/sam2_tracker_worker.py\nMeta SAM 2.1 (PyTorch MPS)"]
    end

    UI <--> WVM
    WVM --> PROBE & PREV & TRK & SM & EXP & FUS
    TRK --> C_LK & C_SIL & SAM & FF
    EXP --> C_RES & FF & PROBE
    PREV --> C_LUT & AV & FF
    SAM --> PY
```

---

## 3. 目录结构与模块清单

| 路径 | 职责说明 |
| :--- | :--- |
| `Package.swift` | SwiftPM 工程描述（供 Xcode/工具链参考；实际发布打包走 `scripts/build_app.sh`） |
| `Sources/CAeroCore/include/aero_core.h` | C 内核公开头文件（重采样、轮廓、NCC、金字塔 IRLS LK、预览 LUT、掩膜统计） |
| `Sources/CAeroCore/include/module.modulemap` | Clang 模块映射，支持 Swift 直接 `import CAeroCore` |
| `Sources/CAeroCore/aero_core.c` | 高性能 C/GCD 计算核心（`-O3 -ffast-math` ARM64 编译，约 1515 行） |
| `Sources/AeroStab/AeroStabApp.swift` | App 入口（`@main AeroStabLauncher`）、全局快捷键菜单、CLI 自检模式 `--self-test` |
| `Sources/AeroStab/Models/VideoMetadata.swift` | `VideoMetadata`、`DetectedLogProfile`、`LogPreviewAssistMode` |
| `Sources/AeroStab/Models/TrackModels.swift` | `TrackingEngineMode`、`TrackKeyframe`、`ExclusionZone`、`TrackSample`、`StabilizationSolution`、`StabilizationConfig` |
| `Sources/AeroStab/Models/ExportSettings.swift` | `ExportCodecPreset`、`ExportConfig`、`ColorTagPolicy`、`ExportVerificationReport` |
| `Sources/AeroStab/Core/FFmpegLocator.swift` | 自动定位 `ffmpeg` / `ffprobe`（App Bundle → Homebrew Apple Silicon → `/usr/local` → `PATH`） |
| `Sources/AeroStab/Core/VideoProbeService.swift` | 解析 `ffprobe` JSON，提取精确有理数帧率、位深、色度子采样、色彩标签与相机 Log 曲线推断 |
| `Sources/AeroStab/Core/PreviewFrameStore.swift` | 双级 LRU 缓存（360 帧 BGRA + 240 帧 `CGImage`）、`AVAssetReader`/持久 FFmpeg 顺序预解码流 |
| `Sources/AeroStab/Core/InertialKalman.swift` | 独立 X/Y 恒加速度 6 状态卡尔曼滤波器（保留作为运动建模组件） |
| `Sources/AeroStab/Core/AircraftTracker.swift` | 核心追踪状态机：单遍流式前向追踪、多关键帧双向余弦融合、遮挡惯性滑行与三次 Hermite 桥接 |
| `Sources/AeroStab/Core/TrajectorySmoother.swift` | 纯平移轨迹平滑（奇反射零相位高斯 / Savitzky-Golay 三次多项式）、弹性最大裁切约束、最小缩放求解 |
| `Sources/AeroStab/Core/LogExportEngine.swift` | 原始 10/12-bit YUV 解码 → C 重采样 → ProRes / H.265 10-bit 编码 + 硬件预检回退 + 导出后 `ffprobe` 校验 |
| `Sources/AeroStab/Core/FusionExporter.swift` | 生成 DaVinci Resolve Fusion 纯平移 `.setting` 节点（支持剪贴板 `⌘V` 直贴）与 CSV 遥测 |
| `Sources/AeroStab/Core/SAM2Bridge.swift` | 本地 Python/PyTorch MPS 环境检测、JSON 协议通信与进度流解析 |
| `Sources/AeroStab/ViewModels/WorkspaceViewModel.swift` | `@MainActor` 单一状态源，驱动视口、时间线、裁剪区间、60Hz 播放循环、追踪与导出异步任务 |
| `Sources/AeroStab/Views/MainWorkspaceView.swift` | 顶栏（打开素材 / 原片-防抖-分屏切换 / 监看 LUT / HUD 开关）与三区暗色工作台布局 |
| `Sources/AeroStab/Views/ViewportCanvasView.swift` | 交互式视频画布（实时仿射防抖预览、可拖拽分屏对比、战机准星/轨迹/裁切框 HUD、拖拽导入） |
| `Sources/AeroStab/Views/TelemetryTimelineView.swift` | 走带控制、入出点裁剪控件、轨迹/位移示波器 + 原生 AppKit `TimelineTrackNSView` 单击跳转与手柄拖拽 |
| `Sources/AeroStab/Views/InspectorSidebarView.swift` | 三步向导式侧栏（`① 选片追踪` → `② 防抖调优` → `③ 导出 Log`）与可折叠高级选项 |
| `Sources/AeroStab/Views/ExportSheetView.swift` | 导出进度与 `ffprobe` 10-bit Log 校验报告弹窗 |
| `Sources/AeroStab/Views/SAM2SetupSheetView.swift` | SAM 2 Python/权重路径配置与一键复制终端安装脚本弹窗 |
| `Resources/sam2_tracker_worker.py` | 随 `.app` 打包的 Meta SAM 2.1 Video Predictor Python 工作进程 |
| `scripts/build_app.sh` | 一键 Release ARM64 编译、VFS 冲突绕过、图标生成、`.app` 组装与 Ad-hoc 签名 |
| `scripts/generate_icon.swift` | 纯 CoreGraphics 绘制矢量 Squircle 图标并直接封装原生 Apple `.icns` 容器 |
| `scripts/run_verification_suite.py` | 端到端压力测试：合成 10-bit 4:2:2 BT.2020 Log 滚转+编队交叉素材，自动校验精度、微抽动与 Log 数值保真度 |

---

## 4. 关键子系统设计方案

### 4.1 零抽动亚像素追踪引擎 (`CAeroCore` + `AircraftTracker`)
针对长焦航展痛点（滚转形变、低反差 Log 灰片、尾喷热浪、多机编队交叉）：
- **主测量器（连续亚像素差分对齐）**：
  - `aero_pyramid_lk_track` 对 `prevGray` 在精确浮点 `(cleanPrevX, cleanPrevY)` 处双线性采样（消除整数取整锯齿），先经 3 层高斯金字塔加权 ZNCC 全局搜索（覆盖 `±110 px` 单帧剧烈手震），再做 12 次 **IRLS Huber 鲁棒逆组合高斯-牛顿** 迭代（2-DOF 纯平移），自动压低热浪/云层边缘离群像素权重。
  - 每帧执行 **前向-后向闭环一致性校验（Forward-Backward Error）** 辅助判别遮挡。
- **零漂移温和锚定（防止长期漂移且杜绝模式切换跳变）**：
  - 优先用关键帧参考块 `refPatch`（`aero_match_ref_patch`）施加限幅弹簧微拉（`<= 0.65 px/帧`）。
  - 滚转导致参考块相关性下降时，在 `.aeroMaskHybrid` 模式下利用 `aero_sky_silhouette_track` 施加更轻柔的低频居中牵引（`<= 0.45 px/帧`），并在新姿态稳定后以精确亚像素插值缓慢混合更新 `refPatch`。
- **编队交叉合并保护与遮挡桥接**：
  - 当检测到单机包络面积/外框突增（两机重叠合并）时触发惯性滑行（`Coast`），**冻结 `prevGray` 为遮挡前最后一帧干净画面**，避免被前景穿越的僚机劫持；重新锁定后由 `bridgeCoastedGaps` 自动执行三次 Hermite 曲线桥接。
- **双向多关键帧 AdjustTrack**：
  - 当存在多个修正关键帧或首个锁定帧大于截取入点 `trimStartFrame` 时，自动进入 `trackBidirectionalMultiKeyframe`，相邻关键帧间分别前向、反向追踪，并以置信度加权升余弦曲线 `0.5 - 0.5*cos(πu)` 无缝融合。

### 4.2 纯平移平滑与弹性最大裁切 (`TrajectorySmoother`)
- **两种稳定模式**：
  - `smoothSpring`（推荐）：使用**奇对称端点反射**（`2*x[0] - x[k]`，保留片头片尾匀速摇镜速度、无边界回弹）的零相位高斯滤波或 Savitzky-Golay 三次多项式滤波。
  - `lockDown`：死锁至首帧构图位或画面正中。
- **防出框大裁切保护（类 FCP 弹性弹簧）**：
  - `applyElasticSpringLimit` 在超过 `maxCropPercent` 预算时，先对超限部分做 3 轮低频高斯平滑回拉（只弯曲低频构图，不把高频手震放回画面），最后经 `tanh` 软膝盖封顶。
- **数学严格无黑边缩放公式**：
  $$\text{maxShiftNorm} = \max\left(\frac{2(\max|dx| + 1.5)}{W},\ \frac{2(\max|dy| + 1.5)}{H}\right),\quad \text{scale}_{\min} = \frac{1}{1 - \text{maxShiftNorm}}$$

### 4.3 10-bit / 12-bit 原始 Log 渲染管线 (`LogExportEngine` + `aero_resample_plane16`)
- **独立平面可分离重采样**：
  - `aero_resample_plane16` 对 `Y`、`U`、`V` 三个 `uint16_t` 平面分别按对应色度子采样比例（`dx / subX, dy / subY`）做两遍可分离插值（水平 + 垂直），由 `dispatch_apply`（GCD）多核并行。
  - 支持 **Catmull-Rom Bicubic**（无振铃，推荐保 Log 高光）与 **Lanczos-3**，可选确定性 SplitMix32 **TPDF Sub-LSB 微抖动**（`±0.45 LSB` 消除 10-bit 蓝天色带）。
  - 零位移且 `scale == 1.0` 时走 `memcpy` 位精确直通路径。
- **编码预设与硬件回退**：
  - Apple ProRes：`422 LT / 422 / 422 HQ`（10-bit 4:2:2 `p210le` / `yuv422p10le`）、`4444`（12-bit 4:4:4 `p416le` / `yuv444p12le`）。优先预检 `prores_videotoolbox`，失败自动无损回退 `prores_ks`。
  - H.265 10-bit：`Main422-10`（`libx265`, `yuv422p10le`, `hvc1`）保留完整 4:2:2 Log 色度；`Main10`（`hevc_videotoolbox`, `p010le`, `hvc1`，不可用时回退 `libx265`）。
- **色彩标签与音频/裁剪同步**：
  - 默认 `mirrorSource` 严格镜像原素材合法的 `color_primaries` / `color_trc` / `colorspace` / `color_range`，写入 `+write_colr+faststart` 与 x265 VUI 参数。
  - 若存在截取区间，视频端采用 `trim=start_frame=A:end_frame=B+1,setpts=PTS-STARTPTS`，音频端通过二次输入 `-ss <startSec> -t <durSec> -c:a copy -shortest` 实现零重编码音画同步。

### 4.4 高速预览与原生时间线交互 (`PreviewFrameStore` + `TelemetryTimelineView`)
- **360 帧 BGRA + 240 帧 `CGImage` 双级缓存**：
  - 播放时调用 `ensurePrefetchStream` 启动单条顺序流（优先硬件 `AVAssetReader` BGRA，不支持的 10-bit 4:2:2 相机格式自动切至单条持久 FFmpeg 管道），并基于 `playheadHintFrame` 限流在播放头前 160 帧内。
  - `WorkspaceViewModel` 以 `CACurrentMediaTime()` 驱动 60Hz 播放循环，缓存命中时主线程零延迟刷帧；拖动擦洗采用 `pendingSeekFrame` 合并机制，避免堆积陈旧解码任务。
- **原生 AppKit 鼠标响应**：
  - `TimelineTrackNSView`（`acceptsFirstMouse = true`）接管时间线 `mouseDown` / `mouseDragged` / `mouseMoved`，实现单击即跳、11pt 吸附拖拽入出点 `[ ]` 手柄以及悬停帧号+时间码提示。

---

## 5. UI / UX 设计规范

- **专业暗色中性灰调色体系**（避免偏色干扰 Log 判断）：
  - 画布底色：`#0E1014`（`rgb(0.055, 0.062, 0.078)`）
  - 侧栏/底栏表面：`#16181F` ~ `#181A22`
  - 卡片容器：`#20232D` + `1px white@7%` 描边
  - 语义强调色：主交互/锁定 HUD 青色 `#38BDF8`、Log 直出/滑行警示琥珀色 `#F59E0B`、成功/关键帧翡翠绿 `#10B981`、排除区珊瑚红 `#F43F5E`
  - 所有帧号、时间码、位移 `DX/DY`、裁切百分比、码率强制使用 `.monospaced` 等宽字体。
- **三步向导 + 渐进式披露**：
  - 顶栏仅保留高频视觉控制（打开视频 / 原片-防抖-分屏 / 监看 LUT / HUD 开关）。
  - 右侧栏以顶部三步进度条（`① 选片追踪 → ② 防抖调优 → ③ 导出 Log`）引导，每步主视图只暴露 2–3 个直白核心操作与大主按钮，所有专业底层参数收进 `DisclosureGroup("高级...")`。
  - 修正模式与排除模式在画布左上角显示高对比度状态横幅，并在打完修正点后自动退出回普通模式，防止用户卡在特殊工具态。
- **快捷键规范**：
  - `⌘O` 打开素材 | `⌘E` 导出 Log | `⌘⇧C` 复制 Fusion 节点 | `⌘T` 开始追踪
  - `Space` 播放/暂停 | `←` / `→` 逐帧步进
  - `I` / `O` 设当前帧为入点/出点 | `[` / `]` 跳至入点/出点 | `⌘⇧R` 重置全片

---

## 6. 构建、打包与签名规范

- **标准构建脚本**：运行 `./scripts/build_app.sh`（输出签名后的 `AeroStab.app`）。
- **为何不直接用 `swift build`**：
  - 本机仅安装了 Xcode CommandLineTools（无完整 `Xcode.app`），且存在 Apple CLT 15→16 升级残留 bug：`/Library/Developer/CommandLineTools/usr/include/swift/` 下同时存在旧版 `module.modulemap`（2023）与新版 `bridging.modulemap`（2024），导致 `SwiftBridging` 模块重定义。
  - `build_app.sh` 自动检测该冲突并在 `.build-release/clt_bridging_fix.yaml` 生成临时 `-vfsoverlay` 遮蔽旧文件（**不修改系统目录**），同时复用 `/tmp/swift_mod_cache_clean` 缓存，单次增量编译约 15–25 秒。
- **图标生成**：`scripts/generate_icon.swift` 使用 `sRGB` `CGContext` 渲染全部尺寸并直接按 Apple ICNS FourCC（`icp4`..`ic14`）封装 `AppIcon.icns`，绕过 macOS 15 `iconutil` 的 DPI 误报。
- **发布至启动台**：需同步到 `/Applications/AeroStab.app` 并执行 `lsregister -f /Applications/AeroStab.app`。
