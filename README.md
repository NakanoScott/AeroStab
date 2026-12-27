# 🚧 AeroStab `[WIP / 未完成项目 — 架构重构中]`

> [!CAUTION]
> ## ⚠️ 重要提示：本项目尚未完成，请勿作为成品软件下载使用！
> **STATUS: WORK IN PROGRESS (WIP) / ARCHIVAL PROTOTYPE — NOT READY FOR END USERS**
>
> - 本仓库目前**仅用于源代码托管与后续开发者接手进行 V2 架构大重构**。
> - **不提供任何可直接下载安装的成品 `.app` / `.dmg` / Release**。
> - 当前仓库中的 V1 原型代码**技术路线存在根本局限及已知追踪 Bug，无法直接满足正常使用需求**。请普通用户切勿尝试下载使用，以免浪费时间！

---

## 项目简介

**AeroStab** 是一个面向 **macOS（Apple Silicon）** 的**航展战斗机超长焦视频防抖 & 10-bit 4:2:2 原始 Log 无损工作站**研发项目。

### 目标核心能力（V2 规划方向）
1. **专注「无遮挡、战机未出框」的航展场景极致防抖**
   - 明确放弃高难度的“数秒完全遮挡盲猜惯性续追”，将全部算力聚焦在无遮挡航展跟拍的**零漂移、亚像素零微抖、抗大滚转与远近尺度变化**。
   - **严格纯 X/Y 平移防抖（Translation Only）**：禁止旋转、错切与透视形变，杜绝桶滚与尾喷热浪造成的果冻扭曲。
2. **应用内视频裁剪（先截取精华段，再防抖导出）**
   - 航展原片通常片头寻机、片尾飞远都是废片；支持先在应用内截取目标飞行区间，仅对截取段执行识别、防抖与导出。
3. **直接导出无损 10-bit 4:2:2 原始 Log 视频**
   - 针对 Sony S-Log3 / Nikon N-Log / Apple Log / Canon C-Log 等相机直出 Log 素材，直接在原始 10-bit / 12-bit 平面 YUV 上完成重采样并导出 **ProRes 422 HQ / 4444** 或 **H.265 10-bit 4:2:2**。
   - **绝不转 8-bit、绝不烘焙 LUT、绝不压缩动态范围、绝不破坏暗部细节与高光宽容度**，原样继承色彩标签与无损音轨。

---

## 致接手开发者（Developer Handoff）

如果你是接手继续开发的工程师或 AI 协作开发者，**请按以下顺序阅读仓库文档**：

1. **[`ARCHITECTURE_V2_BLUEPRINT.md`](./ARCHITECTURE_V2_BLUEPRINT.md)**（🔥 **最高优先级必读**）
   - 完整记录 V1 已打下的坚实底子（10-bit Log 导出管线、构建脚本等）、V1 单块光流路线的失败复盘、V2 架构大改方案（CoreML 自动飞机识别框 + 掩膜内稀疏多点 KLT/相位相关 + 全局互补轨迹融合 + L1/QP 最优路径与动态缩放 + Metal 视口与后期稳定效果可视化 + 专业级 UI 重构）及分阶段路线图。
2. **[`HANDOFF.md`](./HANDOFF.md)**
   - 项目现状快照、历史问题记录与本机环境避坑清单。
3. **[`MODULE_GUIDE.md`](./MODULE_GUIDE.md)**
   - V1 现有模块清单、数据流与五条系统级架构红线。

---

## 仓库结构（仅源码与开发文档，不含编译产物）

- `Sources/CAeroCore/` — C 语言 + GCD 多核 10-bit/12-bit 平面 YUV 重采样内核（已验证可保留）及 V1 旧追踪内核
- `Sources/AeroStab/` — SwiftUI / AppKit macOS 应用源码（`Models/`、`Core/`、`ViewModels/`、`Views/`）
- `Resources/sam2_tracker_worker.py` — 可选外部 SAM 2 Python MPS 桥接脚本
- `scripts/build_app.sh` — 本地开发者从源码构建脚本（macOS ARM64）
- `scripts/generate_icon.swift` — 矢量图标生成脚本
- `scripts/run_verification_suite.py` — 端到端自动化校验脚本（纯 Python 3.9 标准库）

> 再次提醒：本项目目前为 **未完成开发态（WIP）**，仅限开发者阅读、协作与二次重构使用。
