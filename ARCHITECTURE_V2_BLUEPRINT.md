# AeroStab V2 架构重构与产品升级总蓝图 (`ARCHITECTURE_V2_BLUEPRINT.md`)

> **写给接手开发的 AI 工程师（GPT 6.3 Astra）**  
> 本文件是 AeroStab 从 V1 原型迈向 **V2 商业级航空/航展长焦防抖工作站** 的总纲领。  
> 在动手写任何代码前，请先通读本文档与 [`MODULE_GUIDE.md`](./MODULE_GUIDE.md)，明确哪些 **V1 坚实底子必须保留**、为什么 **V1 的追踪与交互路线必须大改**，以及 **V2 在算法架构、渲染管线、使用逻辑、稳定效果可视化与 UI 美观度上的完整升级方案**。

---

## 0. 项目定位、范围收敛与 V2 重构核心动因

### 0.1 产品定位与战略范围收敛（必读！）
- **这是一个什么软件？**
  - **AeroStab 是一款专门为「航展拍摄的战斗机飞行画面」进行超长焦防抖处理的 macOS 原生专业软件**（适配 400mm–800mm+ 手持/独脚架追拍、4K 60/120fps 相机直出素材）。
- **重要战略范围收敛（做减法，先把核心场景做到极致！）**：
  - 早期构想曾希望支持「战斗机被云层/僚机/障碍物完全遮挡后，靠惯性预测在数秒内不丢追」，但实践验证该问题复杂度极高，不仅难以稳定落地，反而让追踪状态机极其臃肿并引入误触发跳变风险。
  - **V2 当前阶段明确放弃“长达数秒遮挡下的盲猜惯性续追”目标，聚焦做好「完全无遮挡、战斗机未跑出画面」条件下的极致防抖！**
  - 请 GPT 6.3 Astra 在架构与 UI 上果断做减法：把全部工程与算法算力集中砸在无遮挡场景的**零漂移锁定、亚像素零微抖、抗大滚转与远近尺度变化、电影级丝滑运镜、直观可视化指示**上，不要为了“长时遮挡盲猜”去堆砌脆弱的状态机或复杂的遮挡排除工具。

### 0.2 两大不可妥协的产品核心刚需（必须作为一等公民打磨到极致）
1. **刚需一：应用内视频裁剪（先截取头尾废片，再防抖导出）**
   - 航展跟拍原片的**片头（起镜寻机、剧烈晃动、失焦）和片尾（战机飞远、收镜停机）通常都是不需要的废片**。
   - 软件必须将 **「应用内片段裁剪（In/Out Trim）」作为核心前置工作流**：导入视频后，用户可直接通过时间线上极其顺手的头尾裁剪手柄或 `I` / `O` 快捷键，先把想要的战斗机飞行精华区间截取出来（支持“仅播截取段”循环预览、头尾裁剪区清晰压暗隔离）。
   - **后续的所有识别、追踪、防抖计算与导出，均严格仅作用于用户截取出来的目标片段**——既大幅提升追踪与导出速度，又彻底避免片头片尾出框/剧烈晃动帧污染整段的防抖裁切比例！
   - *(V1 已在底层打通 `trim=start_frame=A:end_frame=B+1` 精确帧级追踪、音画同步裁剪导出与入出点手柄，V2 需将其交互手感进一步升级到 QuickTime / Final Cut Pro 级别。)*
2. **刚需二：直接导出无损 10-bit 4:2:2 原始 Log 视频（零动态范围与暗部细节损耗）**
   - 当用户拍摄的是 **Log 格式视频（Sony S-Log3、Nikon N-Log、Apple Log、Canon C-Log 等）** 时，软件必须具备**直接导出无损级 10-bit 4:2:2 原始 Log 视频**的能力（如 Apple ProRes 422 HQ / ProRes 4444、H.265 10-bit 4:2:2 Master）。
   - **画质底线绝对不可动摇**：**绝不对画面动态范围、高光宽容度、暗部细节造成任何劣化或影响**——全程禁止转 8-bit、禁止烘焙任何还原 LUT、禁止触发 `Full ↔ Video` 范围压缩、禁止压黑暗部或裁切超白高光，并原样继承源素材色彩标签（`primaries / trc / colorspace / range`）与无损音轨，确保导出的防抖成片可直接进达芬奇 / Final Cut Pro 无缝调色。
   - *(V1 的 `CAeroCore` 10/12-bit 平面重采样内核与 `LogExportEngine` 已打好坚实底子并经过 `ffprobe` 及像素级检验，V2 必须 100% 守护并持续强化。)*
3. **刚需三：输入 Log 素材自动识别并加载还原 LUT（仅用于监看预览与模型分析，绝对不进入导出）**
   - 用户导入 Log 视频时，软件应自动解析容器与相机私有元数据（如 Sony `NonRealTimeMeta` / 伴随 XML、Apple QuickTime Log 标签、Nikon/Canon/Panasonic/Fuji 元数据等），自动匹配并加载对应的 Rec.709 还原 LUT（同时支持用户导入自定义 `.cube` 文件、配置机型默认 LUT 映射，并按 `L` 键一键开关对比）。
   - **严格双路复用、导出物理隔离**：自动加载的还原 LUT **仅服务于 ① Metal 实时监看视口（告别灰片审片）与 ② AI 检测/光流分析输入流（大幅提升灰片战机对比度与识别追踪精度）**；在代码接口与数据流层面与导出管线 **100% 物理隔离**，绝对不会对导出的原始 Log 成片产生任何影响。

### 0.3 其他核心体验诉求
- **严格纯 X/Y 平移防抖（默认关闭旋转/透视）**：杜绝战斗机桶滚/大过载机动与尾喷热浪造成的果冻扭曲。
- **直觉化的使用逻辑与专业级视觉体验**：参考同类优秀闭源航空防抖软件，在无遮挡场景下提供清晰的**自动飞机识别框**与直观的**后期稳定效果指示器**，整体 UI 具备 Apple Pro Apps / DaVinci Resolve / Gyroflow 级别的精致质感。

### 0.4 V1 为什么必须大改？（复盘 V1 技术路线的根本局限）
V1 已经把 macOS 原生 `.app` 骨架和 10-bit Log 无损渲染管线做得很扎实，但 **V1 的追踪与交互技术路线从起点就选偏了**：

1. **核心追踪路线选偏：以「单块灰度补丁帧间 LK 光流」为主追踪器（`AircraftTracker.swift` + `aero_core.c`）**
   - V1 用 `aero_pyramid_lk_track` 对上一帧的单个矩形补丁（`28..84px`）做纯 2-DOF 平移对齐。这在真实航空实拍中存在四个结构性硬伤（哪怕完全无遮挡、飞机不出框）：
     - **无法抵抗尺度变化（Approach / Departure）**：飞机由远及近在几秒内像素尺寸可变化 3×–10×，固定大小补丁要么退化成纯灰机身噪点，要么溢出包进背景云层/树木。
     - **无法抵抗 3D 姿态翻转（Roll / Pitch / Yaw）**：战机滚转、通场仰拍转尾追时，机身投影拓扑持续剧变，帧间模板相关性迅速崩溃。
     - **必然存在累积漂移（Random Walk）**：差分追踪 `frame[t-1] -> frame[t]` 会把每帧微小误差不断积分，几秒后准星逐渐滑到机尾甚至天空。
     - **辅助轮廓算法过于脆弱**：`aero_sky_silhouette_track` 基于 ROI 边缘环 RGB 颜色统计做连通域泛洪，只要背景出现积云、逆光雾霾、山体、跑道或树林就会瞬间失效；而 `AircraftTracker.swift` 中传入的 `enableANEMask` 参数和 `InertialKalman.swift` 目前甚至已是**未接入的遗留代码**。
   - **V1 追踪入口丢掉了对比度**：`AircraftTracker.swift` 直接把 10-bit 灰片 Log 解码成未拉伸的 8-bit `rgba`，`aero_rgba_to_track_luma` 又只做线性灰度转换，导致低反差 S-Log3/N-Log 隐身涂装战机的梯度极弱。
2. **缺少真正的「语义级飞机检测」**：
   - 用户必须手动寻找合适帧，再小心翼翼地避开机翼/尾喷去画机身核心框，体验割裂且极度依赖人工操作技巧。
   - 优秀闭源竞品能做到「无遮挡时稳如磐石 + 清晰飞机识别框」，核心原因在于它们采用了 **深度学习语义检测/分割（零漂移宏观锚点） + 亚像素运动估计（高精度微观对齐）** 的融合范式，而不是纯手工单块像素模板匹配。
3. **平滑器与裁切策略过于初级（`TrajectorySmoother.swift`）**：
   - 仅采用固定窗口高斯/SG 滤波 + 事后 `tanh` 压限 + 全片静态固定缩放。一次 0.2 秒的跟拍偏框就会迫使整段素材统一放大裁切；缺乏全局带约束优化（L1/QP 最优相机路径）和动态平滑缩放（Dynamic Zoom）。
4. **预览渲染管线存在 CPU 瓶颈与交互割裂（`PreviewFrameStore.swift` + `ViewportCanvasView.swift`）**：
   - 每次预览 Log 监看辅助都在 Swift 中用 CPU 双重循环交换 `B <-> R` 通道，再生成 `CGImage`，最后靠 SwiftUI `.offset()` + `.scaleEffect()` 模拟防抖。
   - 无法流畅承载高刷 4K60 实时着色的防抖预览、无法提供「防抖安全框全景视口」「机身 2×/4× 放大镜（Loupe）」「自定义 `.cube` 监看 LUT」等专业视觉反馈。
5. **UI 美观度与工作流停留在「工程师表单原型」阶段**：
   - 侧栏文字说明过多、默认 SwiftUI 控件堆叠、缺乏影视后期软件的视觉层次、无时间线缩略图与抖动热力图、无清晰的「后期稳定效果指示」、无多素材批处理队列。

---

## 1. 我们已经打下的坚实底子（V1 资产盘点与分级处置）

以下资产已经过实测验证（包含端到端数学与 `ffprobe` 校验），**V2 重构请严格按三级策略继承与改造，不要推倒重做已经完美的基础设施**：

### 1.1 🟢 必须保留并严守不变量的核心资产（Keep & Protect）

| 模块 / 文件 | 已验证能力 | V2 处置策略 |
| :--- | :--- | :--- |
| [`Sources/CAeroCore/aero_core.c`](./Sources/CAeroCore/aero_core.c) (`aero_resample_plane16` / `plane8`) | C 语言 + GCD 多核并行可分离 10-bit/12-bit 平面重采样（Catmull-Rom Bicubic / Lanczos-3 + SplitMix32 TPDF Sub-LSB 防断层微抖动 + 零位移位精确 `memcpy` 直通）。实测 10-bit 亮度均值漂移仅 `0.21/1023`，超白高光 `>940` 完整保留。 | **核心保留**。作为 10/12-bit 导出精度基准（后续可新增 Metal GPU 10/12-bit 导出加速路径，并与 C 内核保持像素级精度对齐）。 |
| [`Sources/AeroStab/Core/LogExportEngine.swift`](./Sources/AeroStab/Core/LogExportEngine.swift) | 原始 10/12-bit YUV 管道直出（ProRes 422 LT/422/422 HQ/4444、H.265 10-bit 4:2:2 `libx265` / 4:2:0 `hevc_videotoolbox` `hvc1`）；VideoToolbox 硬件预检与无损软编自动回退；原色彩标签（`primaries`/`trc`/`colorspace`/`range`）与无损音轨直拷；精确截取片段导出；导出后自动 `ffprobe` 校验报告。 | **核心保留并扩展**。可扩展支持每帧动态缩放 `scale[t]`（当前为全片常量 `appliedScale`）、批量队列导出、自定义输出目录/命名模板。 |
| [`Sources/AeroStab/Core/VideoProbeService.swift`](./Sources/AeroStab/Core/VideoProbeService.swift) | 解析 `ffprobe` JSON，精确提取有理数帧率（`fpsNum/fpsDen`）、位深、色度子采样、色彩标签、时间码与相机 Log 曲线推断（S-Log3 / N-Log / Apple Log / C-Log / V-Log / F-Log / D-Log）。 | **核心保留**。可补充检测旋转元数据（`rotation` side_data）与 VFR 变帧率告警。 |
| [`Sources/AeroStab/Core/FusionExporter.swift`](./Sources/AeroStab/Core/FusionExporter.swift) | 生成 DaVinci Resolve Fusion 纯平移 `.setting`（`Angle = 0`，`XYPath` 逐帧精确坐标，剪贴板 `⌘V` 直贴）与 CSV 遥测导出。 | **核心保留并扩展**。支持动态 `Size` 关键帧（若启用动态缩放）以及可选 JSON 工程/轨迹持久化。 |
| [`Sources/AeroStab/Core/FFmpegLocator.swift`](./Sources/AeroStab/Core/FFmpegLocator.swift) | 自动探测 `ffmpeg` / `ffprobe`（App Bundle → `/opt/homebrew/bin` → `/usr/local/bin` → `PATH`）。 | **核心保留**。 |
| [`scripts/build_app.sh`](./scripts/build_app.sh) & [`scripts/generate_icon.swift`](./scripts/generate_icon.swift) | 一键 ARM64 Release 编译、自动绕过 macOS CLT 15→16 `SwiftBridging` VFS 冲突、纯 CoreGraphics 原生 `.icns` 封装、`.app` 组装与 Ad-hoc 签名。 | **核心保留并扩展**。V2 集成 CoreML 模型时，在此脚本中增加 `xcrun coremlcompiler compile` 将 `.mlpackage` 编译为 `.mlmodelc` 打入 `AeroStab.app/Contents/Resources/`。 |
| [`scripts/run_verification_suite.py`](./scripts/run_verification_suite.py) & `AeroStab --self-test` | 零第三方 Python 依赖的端到端自动化验收脚本（合成 10-bit 4:2:2 BT.2020 Log 滚转+编队素材 → 自动跑追踪、平滑、ProRes/HEVC 10-bit 导出、截取导出、`ffprobe` & 10-bit 像素值校验）。 | **核心保留并升级**。V2 应扩充更多逼真压测场景（见第 6 节）。 |

### 1.2 🟡 需要大幅升级改造的模块（Upgrade & Refactor）

| 模块 / 文件 | V1 现状 | V2 改造目标 |
| :--- | :--- | :--- |
| [`Sources/AeroStab/Core/TrajectorySmoother.swift`](./Sources/AeroStab/Core/TrajectorySmoother.swift) | 高斯/SG 滤波 + 事后 `tanh` 压限 + 全片固定缩放 | 升级为 **全局约束最优相机路径求解器（L1/QP Jerk 最小化）** + **平滑动态缩放（Dynamic Zoom）** + **构图锚点（居中/三分法/机头留白）** + **全套稳定量化指标计算**。 |
| [`Sources/AeroStab/Core/PreviewFrameStore.swift`](./Sources/AeroStab/Core/PreviewFrameStore.swift) | CPU BGRA 缓存 + CPU 通道交换 LUT + 单帧近似 `-ss` 回退 | 升级为 **Metal GPU 纹理管线（`CVPixelBuffer` → `MTLTexture`）** + 精确帧索引对齐（杜绝 Long-GOP `±1` 帧偏差）+ 异步缩略图胶片条生成。 |
| [`Sources/AeroStab/ViewModels/WorkspaceViewModel.swift`](./Sources/AeroStab/ViewModels/WorkspaceViewModel.swift) | 单文件三步状态机 | 升级为支持 **自动首帧检测候选框、实时追踪可视化、多模式视口指示、Undo/Redo、多素材批处理队列、项目状态保存** 的清晰架构（建议按领域拆分为多个 Controller/Service，避免 1000+ 行巨型 ViewModel）。 |
| [`Sources/AeroStab/Views/*`](./Sources/AeroStab/Views) | 基础暗色 SwiftUI 表单式界面 | **全面重设计**：Metal 高刷视口、专业 NLE 布局、可视化稳定指示系统、自定义精密交互控件（详见第 4、5 节）。 |

### 1.3 🔴 建议淘汰或降级为兜底的模块（Replace / Demote）

| 模块 / 文件 | 处置建议 |
| :--- | :--- |
| [`Sources/AeroStab/Core/AircraftTracker.swift`](./Sources/AeroStab/Core/AircraftTracker.swift) 中的 `SinglePassTrackerState`（单块 LK + `aero_sky_silhouette_track` 仲裁状态机） | **由全新 V2 追踪引擎取代**。当前 `bridgeCoastedGaps` 的切线过冲 Bug（见旧版 `HANDOFF.md`）无需再花精力修补旧状态机，直接用 V2 的 **CoreML 语义检测 + 稀疏多点光流/相位相关 + 全局互补融合求解器** 彻底替代。旧 `aero_pyramid_lk_track` 可仅保留为无模型/手动小目标（极远处黑点）模式下的可选工具。 |
| [`Sources/AeroStab/Core/InertialKalman.swift`](./Sources/AeroStab/Core/InertialKalman.swift) | 当前为未调用死代码；V2 如在 ByteTrack/OC-SORT 关联层需要卡尔曼框预测，请按 `(cx, cy, w, h, vx, vy, vw, vh)` 或 `(cx, cy, s, r, ...)` 重新实现干净的标准目标追踪卡尔曼滤波器。 |
| [`Sources/AeroStab/Core/SAM2Bridge.swift`](./Sources/AeroStab/Core/SAM2Bridge.swift) & [`Resources/sam2_tracker_worker.py`](./Resources/sam2_tracker_worker.py) | 保留作为**可选高端外挂引擎**（适合极端穿云/复杂地景遮挡的发烧友），但**绝对不再作为默认路线**——默认核心引擎必须 **100% 原生内置、零 Python 环境配置、打开即用**。 |

---

## 2. 系统级绝对红线（Architectural Invariants — V2 仍须严格遵守）

无论 V2 重构幅度多大，以下 **五条红线不可破坏**：

1. **默认严格纯 X/Y 平移防抖（Translation Only）**：
   - 导出重采样层默认只做水平/垂直平移 `(dx[t], dy[t])` + 均匀缩放 `scale[t] >= 1.0`，**默认禁止旋转、错切、透视形变**。（若未来作为独立实验开关提供“微幅地平线滚转补偿”，默认必须为 `OFF` 且显式标注。）
2. **10-bit / 12-bit 原始 Log 零还原直出**：
   - 导出管线必须在原始 10-bit/12-bit 平面 YUV（`yuv422p10le` / `yuv420p10le` / `yuv444p12le`）或等价浮点无损管线中运算，**绝不经 8-bit RGB、绝不烘焙任何监看 LUT、绝不触发 `pc ↔ tv` 范围压缩**。
   - **追踪端与预览端可以且必须做 Log 对比度/Rec.709 还原增强**，但必须在代码结构上与导出管线**物理隔离**。
3. **预览、检测/追踪、导出三端严格帧号对齐**：
   - 任何 `±1` 帧错位都会把第 `k` 帧的防抖补偿 `(dx[k], dy[k])` 作用到第 `k±1` 帧画面上，使手震直接翻倍。
   - 统一使用精确有理数 `CMTime(value: frame * fpsDen, timescale: fpsNum)`（`tolerance = .zero`）及 FFmpeg `trim=start_frame=A:end_frame=B+1,setpts=PTS-STARTPTS`。
4. **FFmpeg 9.0.2 与子进程安全规范**：
   - 本机 FFmpeg 版本为 **9.0.2**（已彻底移除 `-vsync`），必须使用 `-fps_mode passthrough`。
   - 所有 `Foundation.Process` 启动的 `ffmpeg` 必须带 `-nostdin` 且 `proc.standardInput = FileHandle.nullDevice`，并异步排空或屏蔽 `stderr`。
   - 必须保留 `LogExportEngine` 中的 VideoToolbox 硬件编码预检与软编自动回退逻辑（沙盒内 XPC 会返回 `-12908`，宿主机正常生效）。
5. **坐标系统一**：
   - 内部全部使用**原片全分辨率像素坐标**（原点左上角，`X` 向右、`Y` 向下）。
   - 平移量定义：`dx = smoothX - rawX`，`dy = smoothY - rawY`（正值表示画面向右/向下平移）。
   - Fusion 导出转换：`Center.X = 0.5 + (dx * S) / W`，`Center.Y = 0.5 - (dy * S) / H`。

---

## 3. V2 核心技术路线大改方案（复现并超越闭源竞品）

用户观察到的闭源软件现象极其关键：
> *「在完全没有物体遮挡飞机，飞机没有跑出画面的情况下，可以拥有非常好的效果……我们只能看到他确实也有飞机的识别框和后期的稳定效果指示。」*

要实现「**全过程有精准飞机识别框 + 绝不漂移 + 亚像素零微抖 + 丝滑运镜**」，现代计算机视觉与视频防抖领域最成熟、在 Apple Silicon（M1 Max 64GB）上最能发挥碾压级性能的架构是：

> **V2 核心范式：Macro-Micro 双层感知 + 全局互补轨迹融合 + 全局约束最优路径求解 + Metal 实时渲染**

```mermaid
flowchart LR
    subgraph IN["1. 输入与双路解码"]
        SRC["原始 10/12-bit Log 素材"]
        D_TRK["追踪专用流\n(Log→Rec.709 对比度归一化\n精确帧号对齐)"]
        D_EXP["导出专用流\n(原始 10/12-bit YUV 直通\n零 LUT / 零截断)"]
    end

    subgraph SENSE["2. Macro-Micro 双层感知引擎 (Apple Silicon ANE + CPU/GPU)"]
        MACRO["Macro 层: 零漂移语义定位\nCoreML YOLO11 / YOLO11-Seg (ANE)\n+ ByteTrack/OC-SORT 多机关联\n输出: 飞机识别框 B_t & 语义质心 z_det(t)"]
        MICRO["Micro 层: 亚像素级帧间位移\n框内掩膜多点 KLT + RANSAC 纯平移\n(互补: 掩膜 FFT 相位相关)\n输出: Δp_micro(t) (精度 <0.05px)"]
    end

    subgraph FUSE["3. 离线全局互补融合 (Global Factor-Graph / Tridiagonal Solve)"]
        SOLVE_P["全局最小二乘融合\n低频锚定 Macro (零漂移)\n高频跟随 Micro (零框体呼吸抖动)\n人工关键帧硬约束 (<1ms 求解)"]
    end

    subgraph STAB["4. 最优相机路径防抖求解器"]
        OPT["L1/QP 约束路径优化\n最小化 Jerk + 边界硬约束\n支持: 静态裁切 / 动态平滑缩放 / 构图留白"]
        IND["后期稳定效果指标引擎\n稳定度评分 / 残余抖动 / 裁切压力图"]
    end

    subgraph OUT["5. Metal 实时视口 & 10-bit 无损导出"]
        MTL["MTKView 实时预览\n识别框 HUD / 防抖安全框全景\n机身放大镜 / 自定义 .cube LUT"]
        EXP["CAeroCore / Metal\n10/12-bit YUV 直出\nProRes / H.265 10-bit / Fusion"]
    end

    SRC --> D_TRK & D_EXP
    D_TRK --> MACRO & MICRO
    MACRO --> MICRO
    MACRO & MICRO --> SOLVE_P --> OPT --> IND
    OPT --> MTL & EXP
    D_EXP --> EXP
```

---

### 3.1 追踪引擎重构：Macro-Micro 双层架构（核心突破）

#### 第一步：输入 Log 自动识别 & 双路隔离还原 LUT（立竿见影的监看与精度倍增器）
- **问题**：一方面，用户审片与裁剪时不希望一直盯着低反差灰片；另一方面，视觉检测模型与角点/光流检测器都是在标准 sRGB/Rec.709 分布上训练与调参的，直接喂 S-Log3 / N-Log 灰片会导致检测置信度骤降、小目标漏检、特征点稀疏。
- **多级精准自动识别（升级 `VideoProbeService` / 新增 `LogProfileDetector`）**：
  1. **精确容器与伴随元数据解析**：除 `ffprobe` 标准色彩标签外，轻量解析 MP4/MOV 私有原子（如 Sony `NonRealTimeMeta` XML / `uuid`、QuickTime `mdta` 的 `com.apple.proapps.log` / `com.apple.quicktime.camera.log`、XMP）及同目录 Sony Sidecar `*.XML`，精确判定 `S-Log3 / S-Gamut3.Cine`、`N-Log`、`Apple Log`、`C-Log2/3`、`V-Log`、`F-Log/F-Log2`、`D-Log`，避免仅凭机身型号字符串把普通 Rec.709 误判为 Log。
  2. **自动挂载与自定义覆写**：命中 Log 曲线后，自动为**预览视口**与**追踪分析流**挂载内置高精度科学还原 LUT（3D `.cube` / 精确解析曲线），并支持用户导入自定义 `.cube` 文件、保存“某曲线/机型默认使用此 LUT”映射，以及按 `L` 键瞬时开关对比。
  3. **导出端绝对物理隔离**：导出管线（`LogExportEngine` + `CAeroCore`）接口不接收任何 LUT 参数，始终直读原片 10/12-bit 平面 YUV，确保自动 LUT 绝不影响导出成片。

#### 第二步：Macro 层 —— 原生 CoreML 语义飞机检测与多机关联（提供「飞机识别框」与零漂移锚点）
- **核心选型（开箱即用、零 Python 依赖、跑在 ANE 神经引擎）**：
  - 集成 **YOLO11s（或 YOLO11n / YOLO11s-seg）CoreML 模型（`.mlpackage` 编译为 `.mlmodelc`）**，通过 macOS 原生 `CoreML` + `Vision` (`VNCoreMLRequest`) 在 **Apple Neural Engine (ANE)** 上推理。
  - **性能预期**：在 M1 Max 上，FP16 量化版 `yolo11n` / `yolo11s`（640×640 输入）推理速度可达 **150–350 fps**（单帧仅 3–6ms！），一段 5 秒 60fps（300 帧）的航展素材只需 **~1.5 秒**即可跑完全片检测！
  - **类别聚焦**：COCO 预训练权重原生包含 `class 4 = airplane`（同时对远距离极小战机可做 `bird/kite` 弱回退提示，或支持用户后期替换航展微调权重 `.mlpackage`）。
  - **为什么强烈建议优先评估 `YOLO11-Seg`（实例分割版）**：
    - 普通目标检测框（BBox）在飞机大角度斜飞（45° 对角线）时，矩形框内有 >60% 是天空/云层，且机翼翻滚会让 BBox 中心与机身重心产生几像素几何偏移。
    - `YOLO11-Seg` 除了输出精准识别框，还同步输出 **逐像素飞机实例掩膜（Mask）**！掩膜质心（或主轴加权机身核心）在翻滚时比外接矩形框稳定得多，而且能把 **Micro 层的光流特征点严格限定在飞机本体像素上，100% 排除背景云层与热浪**！
- **多分辨率/远距离小目标策略（Adaptive Crop-Zoom Detection）**：
  - 4K 画面里远处的战斗机可能只有 `40×20 px`，直接把 4K 缩到 `640×640` 会丢失目标。
  - **两级检测**：
    1. 首帧扫描或丢检重寻：全图检测（必要时做 2×2 切片 SAHI-lite 扫描远景小机）。
    2. 连续追踪帧：以预测位置为中心截取 **动态自适应正方形 ROI（例如 `max(3.5 * boxSize, 480px)`，且不超原图边界）** 送入 640×640 CoreML 推理！这样哪怕 4K 里的远程小战机在模型眼里也是清晰大目标，精度飙升！
- **多机编队 ID 关联（ByteTrack / OC-SORT）**：
  - 每帧检测可能返回多架飞机（编队/双机/背景民航）。
  - 用 **OC-SORT / ByteTrack**（IoU + 中心距离 + 尺寸相似度 + 运动方向一致性代价矩阵 + 匈牙利匹配）持续锁定用户选中的目标 ID，杜绝跳追到邻近僚机。
  - 如果画面中完全没有其他飞机且无遮挡，最高分匹配天然就是唯一目标。

#### 第三步：Micro 层 —— 亚像素帧间位移估计（彻底消灭检测框抖动！）
- **核心认知（切记！）**：
  - 单独把 YOLO 检测框中心 `(cx, cy)` 拿去做防抖是**不够的**！因为检测网络存在网格量化、NMS 波动以及滚转时翼尖进出边缘，raw bbox 中心会有 **±1.5 到 ±4 px 的高频「框体呼吸抖动」**。
  - 闭源竞品能做到画面如钉在屏幕上般丝滑，关键在于用 **亚像素级帧间位移测量** 消除框体呼吸！
- **Micro 层双算法组合（C / Accelerate / Metal 原生实现，极快）**：
  1. **主测量器：掩膜内稀疏多特征点 KLT + RANSAC / Huber-IRLS 纯平移估计**
     - 在第 `t-1` 帧目标飞机内部（若为 Seg 掩膜则做 2px 形态学腐蚀；若为 BBox 则取中心 70% 核心椭圆区域 + 高梯度筛选，避开平坦天空），用 **Shi-Tomasi / Harris 角点检测** 均匀采 40–120 个高响应特征点（重点落在座舱盖、进气道、机身涂装、机徽、机翼根部）。
     - 用 **双向金字塔 Lucas-Kanade** 追踪每个特征点到第 `t` 帧（带前向-后向闭环误差 `fbErr < 0.8px` 过滤）。
     - 对所有有效点位移 $\{(\Delta x_i, \Delta y_i)\}$ 做 **RANSAC / Huber-IRLS 加权中位数**，直接得到严格 2-DOF 纯平移帧间位移 $(\Delta x_{\text{micro}}, \Delta y_{\text{micro}})$ 及其内点率 `inlierRatio`！
     - **优势**：
       - **天然抗滚转/缩放**：即使机翼在形变或微缩放，只要机身核心有 30%+ 刚性特征点，RANSAC 就能精确锁定纯平移中心，精度达 **0.02–0.08 px**！
       - **天然抗背景云/山体干扰**：背景点移动速度与飞机截然不同，被掩膜 + RANSAC 双重剔除。
       - **天然抗尾喷热浪**：热浪区域像素畸变不一致，直接被 Huber/RANSAC 降权为离群点。
  2. **互补测量器：掩膜加权 FFT 相位相关（Accelerate `vDSP` 2D FFT）**
     - 当飞机极速通场产生严重运动模糊（角点变少）或机身涂装极度光滑无纹理时，对目标 ROI（加 Hanning 窗与飞机掩膜权重）做 2D FFT 相位相关 + 亚像素抛物线/质心峰值拟合，作为 Micro 位移的稳健补充。

#### 第四步：灵魂所在 —— 离线全局互补轨迹融合（Global Complementary Trajectory Fusion）
不要再写一堆 `if/else` 阈值切换状态机（V1 就是死在模式切换产生 117px 尖峰上）！  
视频防抖是**离线任务**，我们拥有整个片段的完整观测序列：
- **Macro 观测** $z_t = (z_{x,t}, z_{y,t})$，置信度权重 $w^{\text{det}}_t \ge 0$（零长期漂移，但有 ±2px 高频框体抖动）。
- **Micro 差分观测** $\Delta_t = (\Delta x_t, \Delta y_t)$（从帧 $t-1$ 到 $t$），置信度权重 $w^{\text{flow}}_t \ge 0$（高精度 0.05px，但长期积分会漂移）。
- **人工修正关键帧** $k_t$（可选），权重 $w^{\text{kf}}_t \gg 1$。

对 X 和 Y 轴分别求解以下**严格凸二次优化（等价于一个 $N \times N$ 对称正定三对角线性方程组 $A p = b$，用 Thomas 算法或 Accelerate LAPACK `dptsv_` 耗时 `< 0.5ms`！）**：

$$\min_{p_0, \dots, p_{N-1}} \sum_{t=0}^{N-1} w^{\text{det}}_t (p_t - z_t)^2 + \sum_{t=1}^{N-1} w^{\text{flow}}_t \big((p_t - p_{t-1}) - \Delta_t\big)^2 + \sum_{t \in \mathcal{K}} w^{\text{kf}}_t (p_t - k_t)^2$$

**直观理解这个公式为什么堪称「降维打击」**：
- 设置权重比例 $w^{\text{flow}} \gg w^{\text{det}}$（例如常规帧 $w^{\text{flow}} = 1.0 \cdot \text{inlierRatio}$，$w^{\text{det}} = 0.02 \sim 0.08 \cdot \text{detConf}$，对应一个约 5–12 帧的互补滤波截止频率）：
  - **高频段（逐帧微动）**：完全由 0.05px 精度的 Micro 光流主导，**彻底消除 YOLO 检测框的像素跳动与呼吸感**！
  - **低频段（跨秒长期位置）**：牢牢锚定在 YOLO / Seg 语义飞机中心，**无论滚转多少圈、缩放多少倍、追踪 10 分钟，绝对 0 漂移**！
  - **偶发单帧漏检/运动模糊的自然自愈（无需复杂的多秒遮挡盲猜状态机）**：在无遮挡航展场景下，若个别帧因极速运动模糊或逆光闪光导致单帧漏检，$w^{\text{det}}_t = 0$ 时光流继续无缝托底；若个别帧光流失准，$w^{\text{flow}}_t \to 0$ 时检测框无缝兜底；加入极小的二阶加速度正则项 $\epsilon \sum (p_{t+1} - 2p_t + p_{t-1})^2$ 即可在极短空白处给出平滑三次样条贯通，**彻底摆脱 V1 脆弱的遮挡惯性滑行状态机与过冲尖峰**！
  - **无缝融入 AdjustTrack 人工修正**：用户如果在任意帧点了一下修正点，只需把该帧 $w^{\text{kf}}_t = 10^4$，重解三对角矩阵 `< 1ms` 即刻全局丝滑更新，**甚至不需要重新解码视频做双向重追**！

#### 第五步：无模型兜底与高级引擎层次
- **默认引擎（Built-in V2 CoreML）**：`AeroVision AI`（内置 CoreML YOLO11-Seg/Det + 多点 KLT RANSAC + 全局互补融合）—— **零配置、开箱即用**。
- **极小目标 / 通用物体模式**：`Point-Flow Core`（无需语义类别限制，支持对远处几像素黑点、火箭、无人机、特殊涂装目标框选后运行多点 KLT + 相位相关 + Apple `VNTrackObjectRequest` 锚定）。
- **可选外挂模式**：`Meta SAM 2.1 (Python MPS)`（沿用现有桥接，供极端遮挡/复杂地面场景选配）。

---

### 3.2 防抖轨迹求解器升级（`TrajectorySmoother.swift`）

从 V1 的「简单高斯模糊 + `tanh` 硬压」升级为 **电影级防抖求解器**：

1. **全局带约束最优路径优化（L1 / Constrained QP Optimal Camera Path）**
   - 直接在优化目标中最小化输出相机轨迹的 **二阶加速度（消除晃动）+ 三阶加加速度 Jerk（消除急刹/启停顿挫，模拟液压云台手感）**，同时将最大允许偏移量 $|s_t - p_t| \le B_t$ 作为**显式约束**（可用轻量 ADMM / 投影梯度 / 迭代重加权最小二乘 IRLS 实现，纯 Swift + Accelerate 在 1000 帧上仅需 5–15ms）。
   - **好处**：
     - 保持匀速摇镜零滞后、转弯弧线如电影液压云台般自然。
     - 遇到边缘裁切预算限制时，优化器会**提前 0.5–1 秒平滑减速迎合边界**，彻底消灭“撞墙反弹感”和橡皮筋感。
2. **动态平滑缩放（Dynamic Zoom） vs. 静态裁切（Static Crop）**
   - **静态固定裁切（Static Crop）**：全片统一最小缩放倍率（适合对构图焦段一致性有强迫症的剪辑师）。
   - **动态平滑缩放（Dynamic Zoom，参考 Gyroflow — V2 强烈推荐默认可选）**：
     - 先算出每帧所需的瞬时最小安全缩放 $S_{\text{req}}(t) = \frac{1}{1 - \max(2(|dx_t|+1.5)/W,\ 2(|dy_t|+1.5)/H)}$。
     - 对 $S_{\text{req}}(t)$ 做 **非对称包络平滑（上包络 ≥ 原始需求，零黑边）**，限制最大变焦速度（例如每秒缩放变化 ≤ 3–5%，肉眼完全察觉不到呼吸感）。
     - **效果**：偶发一次手抖偏框时画面仅在那一瞬间轻微多裁 3–5%，其余 95% 时段维持几乎 1.02× 满画幅清晰度！
   - *注意*：启用动态缩放时，`StabilizationFrame` 需增加逐帧 `scale: Double` 字段，`LogExportEngine` 逐帧传入 `stabFrame.scale`，`FusionExporter` 为 `Size` 同样输出 `BezierSpline` 关键帧。
3. **航展专属构图模式（Framing Modes）**
   - **丝滑跟拍（Smooth Follow）**：保留摄影师原本的构图与运镜轨迹，仅剥离高频/中频超长焦抖动（最自然，裁切最小）。
   - **构图锁定（Target Lock-On）**：将飞机稳稳钉在指定构图点，支持：
     - 锁定在画面正中 `(0.5, 0.5)`；
     - 锁定在首帧构图位；
     - **自由拖拽构图靶心 / 自动机头留白（Lead-Room）**：用户可在视口中直接拖动「锁定目标点」，例如放在左三分线，让飞机朝右飞时前方留出电影级呼吸空间！
4. **更直觉的参数表达**：
   - 将晦涩的「平滑窗口：45 帧」升级为 **帧率无关的物理量**：**「平滑强度 / 阻尼时间（0.1s – 3.0s）」** 与 **「最大裁切上限（3% – 25%）」**，底层自动按视频 FPS 换算。

---

### 3.3 实时渲染与解码管线升级（Metal GPU Pipeline）

1. **用 `MTKView`（Metal）重构视口渲染（取代 SwiftUI `Image` + CPU BGRA 循环）**
   - **零拷贝视频纹理**：`AVAssetReader` 直接输出 `CVPixelBuffer`（通过 `CVMetalTextureCache` 零拷贝绑定到 `MTLTexture`）；FFmpeg 管道解码帧直接上传至纹理池。
   - **GPU 着色器一体化管线**：
     - 同一 Pass 完成：**精确亚像素 Bicubic/Lanczos 防抖重采样 `(dx, dy, scale)`** + **分屏滑动对比** + **防抖安全框全景半透明渲染** + **实时 Log 监看 LUT（内置 S-Log3 / N-Log / Apple Log / C-Log / V-Log 精确 1D/3D 科学曲线，并支持用户导入自定义 `.cube` 监看 LUT！）**。
     - 彻底移除 `PreviewFrameStore.swift` 第 427–439 行的 Swift CPU 逐像素 `B <-> R` 交换循环，4K 60fps 预览轻松跑满 120Hz ProMotion，CPU 占用大幅下降。
2. **修复长视频单帧 Seek 的 ±1 帧隐患**
   - V1 的 `PreviewFrameStore.decodeSingleFFmpeg` 在单帧擦洗时用近似 `-ss`，对 Sony XAVC / Nikon H.265 Long-GOP 素材可能出现 ±1 帧错位。
   - V2 统一使用精确帧映射策略（基于 `AVAssetReader` / 关键帧索引缓存 / 局部窗口解码），确保时间线上看到的每一帧都与追踪坐标、导出帧 **100% 严格一一对应**。

---

## 4. V2 软件使用逻辑重构（Workflow & UX）

目标：**把「工具参数堆砌」变成「打开即识别、一键即稳定、肉眼可验证」的丝滑航空影像工作流**。

### 4.1 端到端核心使用闭环（围绕「先裁剪 → 再识别防抖 → 无损 Log 直出」）

```text
[拖入单个/多个航展视频]
       │
       ▼
[1. 应用内先裁剪头尾废片 (In/Out)] ──► 时间线缩略图胶片条上直接拖拽 [ ] 手柄或按 I / O
       │                              切掉片头寻机/片尾飞远废片，仅保留精华战斗机机动段
       │                              （支持「仅播截取段」循环确认，后续只算这一段！）
       ▼
[2. 自动识别飞机 & 一键锁定制稳]  ──► 截取段画面自动浮现干净的「飞机识别框」(单机默认预选，多机点击即选)
       │                              点击「开始防抖」→ 视口实时跟随播放识别框贴紧机身 + 底部波形绘制
       │                              （聚焦无遮挡场景：零复杂遮挡工具干扰，M1 Max 上 300 帧约 2~4 秒！）
       ▼
[3. 实时防抖预览 & 效果可视化检验] ──► 自动切入防抖播放，直观查看「后期稳定效果指示」：
       │                              • 按住 `\` 键瞬时透视原片对比
       │                              • 切换「全景防抖框 / 防抖成片 / 分屏对比」
       │                              • 开启「机身 2×/4× 放大镜」肉眼验收零抽动
       │                              • 拖拽平滑滑块与裁切上限，毫秒级重算实时生效
       │                              • 时间线一键跳转「最抖/高裁切帧」微调
       ▼
[4. 无损 10-bit 4:2:2 Log 直出]   ──► 仅导出截取段！直出 ProRes 422 HQ / 4444 或 H.265 10-bit 4:2:2
                                      保留全部 Log 动态范围、暗部细节、色彩标签与无损音轨
                                      输出卡片给出绿色 10-bit 4:2:2 Log 校验徽章（亦支持 Fusion 节点）
```

> **UI 减法原则（呼应 V2 聚焦无遮挡场景）**：  
> - 主流程不再默认展示「多机遮挡排除区」「复杂的惯性滑行参数」「外部 Python SAM2 路径配置」等重度干扰项；把主界面空间和注意力 100% 让给 **① 裁剪截取精华段 → ② 自动飞机识别框锁定与稳定效果可视化 → ③ 无损 10-bit 4:2:2 Log 导出** 这条黄金路径。

### 4.2 必须重点打造的「飞机识别框」与「后期稳定效果指示」体系

这部分直接决定软件的**专业感、可信度与惊艳程度**（呼应闭源竞品的核心亮点）：

1. **飞机识别框 HUD（Aircraft Detection & Lock Reticle）**
   - **待选态（Auto-Detect）**：检测到画面中的飞机后，显示细锐圆角虚线/半透明角标框 + 顶部迷你标签（如 `AIRCRAFT #1 • 98%`），鼠标悬停时微亮并提示「点击锁定」。
   - **锁定/追踪态**：平滑过渡为**航空仪表风精密四角框（Corner Brackets）+ 机身中心十字星 + 可选半透明实例分割轮廓微光（若使用 Seg 模型）**。框体尺寸随飞机远近顺滑变化，状态色清晰区分：
     - 翠绿/青蓝：高置信锁定（Macro+Micro 双重锁定）
     - 琥珀黄：仅单通道/低置信度或短暂惯性滑行
     - 红色警告：丢检（自动在时间线标记以便人工补点）
   - **可随时一键切换纯净预览（`H` 键隐藏全部 HUD）**。

2. **四大「后期稳定效果指示器」（Post-Stabilization Effect Indicators）**
   - **指示器 ①：全景防抖安全框模式（Virtual Camera / Frame-in-Frame Mode — 强烈必做！）**
     - 这是顶级防抖软件最具震撼力的视觉模式：视口完整显示**正在剧烈抖动的原始画面（外圈压暗至 35% 亮度）**，同时在画面内部叠加一个**高亮度、带精密四角的「虚拟云台稳定窗口（Output Crop Window）」**（以及飞机到窗口中心的弹性牵引矢量线）。
     - 播放时用户肉眼可见：**外面的原始画面剧烈乱晃，而里面的输出裁切框像装在三轴陀螺仪上一样丝滑地包裹着飞机滑行！**
   - **指示器 ②：机身局部放大镜（Target Stabilization Loupe，可开关 2× / 3× / 4×）**
     - 浮动在视口右下角/右上角的可拖拽小窗，实时以防抖后的坐标为中心放大显示飞机机身，并附带极细的参考十字线。
     - **价值**：让用户在 1 秒内用肉眼验证防抖后飞机是否还存在哪怕 0.5 像素的高频微抽动！
   - **指示器 ③：量化稳定效果仪表盘（Stability Telemetry HUD）**
     - 精炼、克制、极具精密仪器感的核心指标卡（而非杂乱调试日志）：
       - **稳定度评分 / 抖动削减率**：例如 `抖动消除 94.8%`（附环形进度或前后对比条）
       - **残余抖动 RMS**：`原片 14.2 px → 稳定后 0.28 px`
       - **实时裁切与缩放**：`当前 1.07× (裁切 6.5%)` / `峰值 1.11× (9.9%)`（动态缩放时实时跳动，附安全阈值色带）
       - **纯平移锁标识**：简洁小徽章 `XY-ONLY • 0° ROLL • 10-BIT LOG`
   - **指示器 ④：时间线抖动对比波形 & 质量热力条（Timeline Stability Strip）**
     - 在时间线胶片条下方叠加一层高颜值双态曲线：
       - 半透明红色/橙色包络 = **原片高频手震能量**
       - 居中明亮青/绿色平滑线 = **稳定后残余抖动**（肉眼可见剧烈锯齿被熨成一条平滑直线！）
     - 底部细条为 **置信度 + 裁切压力热力条**，并在右侧提供「跳转下一处低置信/高裁切帧」快捷按钮。

### 4.3 实用工作流加分项
- **按住 `\`（反斜杠）瞬时对比原片**：松手即恢复防抖画面（所有专业修图/后期软件的标准肌肉记忆，比点顶部按钮快十倍）。
- **视口滚轮缩放 & 空格拖拽画布**：方便在 4K 画面中精确点选极小战机或检查细节（双击复位适应窗口）。
- **多素材队列（Clip Queue / Batch Sidebar）**：航展摄影师一天会拍几十上百段素材；左侧可折叠的紧凑素材列表，支持一次拖入多段视频，逐一快速锁定（或单机素材全自动识别+防抖），最后一键**批量导出 10-bit Log**！
- **撤回 / 重做（`⌘Z` / `⌘⇧Z`）**：覆盖关键帧修改、入出点调整、参数预设切换。

---

## 5. V2 UI 美观度与视觉设计体系规范（Visual & Aesthetic Overhaul）

V1 的 UI 属于「能用的开发者工具」——默认 SwiftUI 按钮、偏厚的青/橙边框、冗长的段落说明文字、缺乏层次感。V2 需要彻底升级为 **Apple Pro Apps（Final Cut Pro / Motion）× DaVinci Resolve × 精密航空仪表** 的高质感暗色工作站。

### 5.1 视觉风格与色彩系统（克制、深邃、无偏色干扰）
航展后期需要审视 Log 色彩与暗部细节，UI 必须保持**中性深炭灰基底**，避免高饱和渐变喧宾夺主：
- **四级表面层级（Elevation）**：
  - `Canvas Base`（画布底色）：`#090B0E`（纯黑偏微冷中性灰，让视频画面成为视觉绝对主角）
  - `Chrome / Sidebar / Timeline`（面板主面）：`#12151B`
  - `Card / Elevated Group`（控件分组面）：`#1A1E27`
  - `Interactive Control / Pill`（按钮与浮动胶囊）：`#232834` + `1px rgba(255,255,255,0.07)` 极细内描边
- **克制的语义点缀色（只用于状态和焦点，绝不大面积铺底）**：
  - 主交互 / 锁定青蓝：`#38BDF8`（Sky Cyan）
  - 稳定达标 / 锁定绿：`#22C55E`（Emerald）
  - 10-bit Log 保护 / 警示琥珀：`#F59E0B`（Amber）
  - 丢检 / 排除警示红：`#F43F5E`（Rose）
- **字体与数字排版**：
  - UI 标签：SF Pro，字号层级克制（11pt 辅助 / 12pt 正文 / 13pt 区块标题），字重区分清晰。
  - **所有遥测数值（帧号、时间码、DX/DY、裁切%、FPS、RMS）**：强制使用 `.monospacedDigit()` / SF Mono，杜绝播放时数字宽度左右抖动！

### 5.2 空间布局重构（让视口占据 75%+ 面积）
- **一体化原生顶栏（Unified macOS Toolbar，`.windowStyle(.hiddenTitleBar)` + `.toolbar`）**：
  - 高度紧凑（44pt），左侧为极简品牌标 + 素材队列抽屉开关 + 当前文件名/规格胶囊（`4K 60fps • 10-bit 4:2:2 S-Log3`）。
  - 中央为视口核心模式分段器：`原片 | 防抖 | 全景框 | 分屏`。
  - 右侧仅留 3 个极简图标开关：`监看 LUT 下拉`、`放大镜 Loupe`、`HUD 显隐 (H)`。
- **主视口（Viewport — 视觉绝对中心）**：
  - 四周留呼吸边距，画面边缘加极细腻的 1px 暗框与轻微投影。
  - 取消大块遮挡画面的文字横幅，改为**底部居中/角落轻盈半透明磨砂胶囊（`.ultraThinMaterial`）**：
    - 仅在需要用户操作时给出极简引导（例如检测到飞机后轻提示「点击识别框锁定目标，或按 ⌘T 自动稳定」）。
- **专业级 NLE 底部时间线（110–130pt 紧凑高度）**：
  - 顶部走带栏：简洁走带键 + 大号等宽时间码 + 入出点 `[ ]` + `仅播截取段` + `跳至风险帧`。
  - 中部轨道区：**异步缩略图胶片条（Filmstrip）** 底层 + **抖动前后对比波形** 叠加层 + 醒目但利落的磁吸 `[ ]` 裁剪手柄 + 顶部带针尖的白色播放头。
  - 底部 6pt **追踪质量/置信度色带** + 关键帧菱形标记。
- **精炼右侧检视器（310–320px，告别「说明书式」长文本）**：
  - **去掉大段解释性废话**！用直观图标、紧凑数值、可视化小图和 Tooltip（`.help(...)`）替代卡片里的长句子。
  - **自定义高颜值专业滑块（Pro Scrubber Slider）**：
    - 细轨道 + 活跃色填充 + 右上角等宽数值（支持直接双击滑块复位默认值，避免默认 macOS 粗糙灰滑块）。
  - **清晰三段导航**（保留 `追踪` / `防抖` / `导出` 逻辑，但用精致的分段胶囊顶栏而非显得拥挤的带箭头圆圈步骤条），每个面板信息密度高、首屏不用大幅滚动即可完成 90% 核心操作。
  - **防抖效果可视化卡片**：在「防抖」面板顶部放一块醒目的 **2 栏 KPI 仪表块**（`抖动消除 95%` | `画面裁切 6.8%`），实时随滑块拖动丝滑动画更新。

---

## 6. 给 GPT 6.3 Astra 的分阶段实施路线图

建议严格按以下 **6 个里程碑** 推进，每完成一个阶段都编译运行并验证，不要一口气改碎全仓导致难以排查：

### Phase 0：基准升级与真实测试体系搭建
1. 检查当前环境与构建链路：`./scripts/build_app.sh` 确保正常编译。
2. 升级 [`scripts/run_verification_suite.py`](./scripts/run_verification_suite.py) 与 `--self-test`，新增更贴近真实航展的压测维度：
   - **尺度变化**：飞机尺寸从 0.5× 放大至 2.5×；
   - **背景复杂度**：加入渐变云层/柔和低对比度 S-Log3 灰片纹理；
   - **大振幅高频手震 + 轻度运动模糊**；
   - 输出新增量化指标：`Raw Shake RMS`、`Stabilized Residual RMS`、`Shake Reduction %`、`Micro-Twitch Max`、`10-bit Mean Drift`。

### Phase 1：自动 Log 识别与隔离还原 LUT + CoreML 飞机语义检测引擎 + 自动「飞机识别框」
1. 升级 `Core/VideoProbeService.swift`（或新增 `Core/LogProfileDetector.swift`）与内置科学还原 LUT 资源：
   - 补齐 Sony `NonRealTimeMeta`/Sidecar XML、Apple QuickTime Log 元数据与常见厂商 Log 曲线的精准探测，避免普通 Rec.709 误判；
   - 实现标准 `.cube` 3D LUT 解析器与内置常用 Log → Rec.709 还原表，导入 Log 素材时自动激活（仅作用于预览与追踪分析流，支持 `L` 键切换与用户自定义 `.cube` 映射，物理隔离于导出管线）。
2. 准备并内置轻量高精度 CoreML 飞机检测/分割模型（推荐 **`yolo11n-seg.mlpackage`** 或 **`yolo11s.mlpackage`**，FP16 量化，输入 `640×640`，支持 ANE；若计划公开发布/商业化，优先评估 Apache-2.0 / MIT 许可架构如 RT-DETR / RF-DETR / YOLOX 权重以规避 AGPL 风险）：
   - 在 `scripts/` 下提供一个可复现的模型导出脚本（或文档说明模型下载/转换步骤，注意本机系统默认 Python 3.9 无 torch，导出模型需在用户确认/独立 Python 环境或使用现成开源 CoreML 权重；同时代码必须支持**模型外置加载 + App Bundle 内置加载 + 无模型时优雅降级到 Vision/Point-Flow**，绝不因缺模型崩溃！）。
   - 更新 `scripts/build_app.sh`，若检测到模型包则通过 `xcrun coremlcompiler compile` 编译进 `AeroStab.app/Contents/Resources/`。
3. 新建 `Core/AircraftDetector.swift`：
   - 封装基于自动 Log 还原 LUT 的追踪专用对比度归一化 + CoreML `VNCoreMLRequest` 推理 + NMS（聚焦 `airplane` 类别，支持自定义阈值与 ROI 放大二次精检）。
   - 视频加载或暂停在任意帧时，异步返回 `[DetectedAircraft]` 候选识别框列表。
4. 在视口中渲染可点击/悬停的自动「飞机识别框」。

### Phase 2：Macro-Micro 追踪引擎 & 全局互补轨迹融合（核心算法大换血）
1. 在 `Sources/CAeroCore/` 中实现高性能原生 Micro 运动测量内核（C + Accelerate / `vDSP`）：
   - `aero_detect_features_masked`（掩膜/核心区内均匀分布 Shi-Tomasi 角点提取）
   - `aero_sparse_klt_ransac_translation`（双向金字塔 KLT + 前后向误差剔除 + RANSAC / Huber-IRLS 2-DOF 纯平移位移估计，输出 `dx, dy, inlierCount, inlierRatio, medianResidual`）
   - `aero_masked_phase_correlation`（掩膜加权 2D FFT 相位相关，作为模糊/无纹理帧互补兜底）
2. 新建 `Core/MultiTargetAssociator.swift`（ByteTrack / OC-SORT 关联器，解决多机编队 ID 稳定锁定）。
3. 新建 `Core/TrajectoryFusionSolver.swift`：
   - 实现三对角线性方程组全局互补融合求解器（Macro 检测质心 + Micro 亚像素位移 + 人工关键帧硬约束 + 极小加速度正则）。
4. 重构 `Core/AircraftTracker.swift`，以新引擎作为默认引擎，跑通自动化验证套件，验证无遮挡场景下 **Mean Error < 1.5 px、Micro-Twitch RMS < 0.35 px、零漂移、零 100px 级跳变**。

### Phase 3：最优路径防抖求解器（L1/QP + 动态缩放 + 构图锚点）
1. 重构 `Core/TrajectorySmoother.swift`：
   - 实现带裁切硬约束的 Jerk 最小化最优路径优化器。
   - 实现平滑动态缩放（Dynamic Zoom，上包络平滑 + 最大变焦速率限制），并扩展 `StabilizationFrame` 支持每帧 `scale`。
   - 支持「丝滑跟拍 / 居中死锁 / 自定义构图靶心（机头留白）」。
   - 输出完整稳定度指标（`stabilityScore`, `shakeReductionPct`, `rawJitterRMS`, `residualJitterRMS`, `perFrameRawShake`, `perFrameResShake`, `perFrameCropPressure`）。
2. 同步升级 `Core/LogExportEngine.swift` 与 `Core/FusionExporter.swift` 以支持逐帧 `scale[t]`（动态缩放），并确保静态缩放模式下行为 100% 兼容。

### Phase 4：Metal GPU 实时视口渲染器 & 稳定效果可视化系统
1. 新建 `Views/MetalViewportView.swift`（`MTKView` + Metal Shaders `.metal`，编译打包进 `build_app.sh` 的 `default.metallib`）：
   - GPU 亚像素 Bicubic 防抖采样 + 分屏对比 + Log 监看 LUT（含 `.cube` 解析支持）。
   - 支持视口滚轮缩放、平移与双击复位。
2. 实现**全景防抖安全框模式（Frame-in-Frame）**与**机身局部放大镜（Loupe 2×/3×/4×）**。
3. 升级 `PreviewFrameStore.swift` 消除 CPU 像素拷贝与长视频 `-ss` 帧偏移隐患。

### Phase 5：V2 专业级 UI/UX 重构与批处理队列
1. 重写 `MainWorkspaceView.swift`、`InspectorSidebarView.swift`、`TelemetryTimelineView.swift`、`ViewportCanvasView.swift`：
   - 落地第 5 节完整视觉规范（Unified Toolbar、Pro 滑块、KPI 稳定仪表盘、Filmstrip 时间线 + 抖动对比波形 + 质量热力条 + 风险帧跳转、按住 `\` 原片透视）。
2. 增加可折叠左侧 **素材队列抽屉（Clip Queue）**，支持多段航展视频批量导入、单机一键自动识别防抖、批量 10-bit Log 导出。

### Phase 6：全链路回归验证与打包部署
1. 运行 `./scripts/build_app.sh` 编译并签名 `AeroStab.app`。
2. 运行升级后的 `python3 scripts/run_verification_suite.py`，确认追踪精度、防抖指标、10-bit Log 无损保真度、ProRes / H.265 10-bit / 截取导出 / Fusion `.setting` 100% 通过。
3. 同步发布至 `/Applications/AeroStab.app` 并执行 `lsregister` 与 `codesign --verify --deep --strict`。

---

## 7. 开发环境事实与避坑手册（务必牢记！）

1. **宿主机实测硬件与工具链**：
   - 芯片与内存：**Apple M1 Max / 64 GB Unified Memory**（极充裕的 ANE + GPU + 内存预算，完全可流畅运行 CoreML FP16 模型、Metal 4K 渲染与大帧缓存）。
   - 系统：**macOS 15.8.4 (Build 24H326)**。
   - 编译器：**Apple Swift 6.0.3**（CommandLineTools，无完整 `Xcode.app`）。
   - FFmpeg：**/opt/homebrew/bin/ffmpeg 9.0.2**（已移除 `-vsync`，必须用 `-fps_mode passthrough`）。
   - 系统 Python：`/usr/bin/python3` 为 **3.9.6**（无 numpy/torch；写验证脚本请保持纯标准库兼容 3.9）。
2. **构建必须走 `./scripts/build_app.sh`（不要直接 `swift build`）**：
   - 本机 `/Library/Developer/CommandLineTools/usr/include/swift/` 存在 CLT 15→16 残留的 `module.modulemap` 与 `bridging.modulemap` 冲突，`build_app.sh` 会自动生成 VFS overlay 遮蔽并复用 `/tmp/swift_mod_cache_clean`。
   - 保留 `-wmo`（避免多核并行 `swift-frontend` 死锁在 `.swiftmodule.lock`）。
   - **Metal 着色器编译提示**：在仅安装 CommandLineTools 的环境下，请先检查 `xcrun -sdk macosx metal` 是否可用；若不可用（缺少 Metal toolchain），可在运行时使用 `MTLDevice.makeLibrary(source:options:)` 直接从内嵌/打包的 `.metal` 源码字符串编译管线（macOS 原生支持且速度极快，零工具链依赖！）。
   - **CoreML 模型编译提示**：同理，若 `xcrun coremlcompiler` 在纯 CLT 环境下不可用，macOS 原生 `MLModel.compileModel(at:)` 可在运行时首次启动时将打包在 `Resources/` 内的 `.mlpackage` 直接编译并缓存到 `~/Library/Caches/com.aerostab.mac/`！**这是一个极其关键的纯 CLT 环境避坑技巧！**
3. **10-bit Log 校验绝不妥协**：
   - 任何涉及 `LogExportEngine`、`aero_core.c` 或 Metal 导出的改动，必须通过 `run_verification_suite.py` 的 `yuv422p10le`、`bt2020/bt2020-10/bt2020nc`、超白高光 `>940` 与 10-bit 亮度均值漂移 `< 1.0 / 1023` 检验。
