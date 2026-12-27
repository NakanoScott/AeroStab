import SwiftUI

struct InspectorSidebarView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @State private var showAdvancedTrack: Bool = false
    @State private var showAdvancedStab: Bool = false
    @State private var showAdvancedExport: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // Guided 3-Stage Studio Stepper
            workflowStepper
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Divider().overlay(Color.white.opacity(0.08))

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch vm.activeTab {
                    case .track:
                        trackingPanel
                    case .stabilize:
                        stabilizationPanel
                    case .export:
                        exportPanel
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 348)
        .background(Color(red: 0.094, green: 0.102, blue: 0.132))
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1)
        }
    }

    // MARK: - Guided 3-Step Workflow Stepper

    private var workflowStepper: some View {
        HStack(spacing: 6) {
            stepButton(
                tab: .track,
                number: "1",
                title: "选片追踪",
                completed: vm.solution != nil
            )
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary.opacity(0.5))
            stepButton(
                tab: .stabilize,
                number: "2",
                title: "防抖调优",
                completed: vm.solution != nil && vm.activeTab == .export
            )
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary.opacity(0.5))
            stepButton(
                tab: .export,
                number: "3",
                title: "导出 Log",
                completed: vm.lastExportReport != nil
            )
        }
    }

    private func stepButton(tab: InspectorTab, number: String, title: String, completed: Bool) -> some View {
        let isSelected = (vm.activeTab == tab)
        return Button {
            vm.activeTab = tab
        } label: {
            HStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.cyan : (completed ? Color.green.opacity(0.85) : Color.white.opacity(0.14)))
                        .frame(width: 17, height: 17)
                    if completed && !isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.black)
                    } else {
                        Text(number)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(isSelected ? .black : .white)
                    }
                }
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(isSelected ? .white : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.cyan.opacity(0.16) : Color.white.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.cyan.opacity(0.6) : Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 1: Trim Range & Target Tracking

    private var trackingPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Card 1: Trim Sub-Clip (Optional, crystal clear)
            sectionCard(title: "第一步：截取所需片段（可选）", icon: "scissors") {
                if vm.metadata == nil {
                    Text("请先打开或拖入一段航展视频。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                } else {
                    HStack {
                        Text(vm.isTrimmed ? "已截取：\(vm.trimSummaryText)" : "当前：整段视频 (\(vm.trimFrameCount) 帧)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(vm.isTrimmed ? .cyan : .secondary)
                        Spacer()
                        if vm.isTrimmed {
                            Button("恢复全片") { vm.resetTrimRange() }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11))
                                .foregroundColor(.orange)
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            vm.setTrimInToCurrent()
                        } label: {
                            Label("设当前帧为起点 (I)", systemImage: "bracket.square")
                                .font(.system(size: 11))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            vm.setTrimOutToCurrent()
                        } label: {
                            Label("设当前帧为终点 (O)", systemImage: "bracket.square.fill")
                                .font(.system(size: 11))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Text("提示：也可直接在下方时间线上点击跳转，并拖动两侧青色 [ ] 手柄截取。")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
            }

            // Card 2: Target Locking
            let activeKFs = vm.keyframes.filter { $0.frameIndex >= vm.trimStartFrame && $0.frameIndex <= vm.trimEndFrame }
            sectionCard(title: "第二步：在画面中框选目标战机", icon: "scope") {
                if activeKFs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("在左侧画面中，围绕战斗机的**机身中段**拖一个紧贴的小框（或直接单击机身）。")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.88))
                        Text("建议避开细长翼尖与尾喷热浪，这样翻滚与大过载机动时最稳、零抽动。")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                } else {
                    ForEach(activeKFs) { kf in
                        HStack(spacing: 8) {
                            Image(systemName: kf.isCorrection ? "diamond.fill" : "checkmark.circle.fill")
                                .foregroundColor(kf.isCorrection ? .yellow : .green)
                                .font(.system(size: 12))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("帧 \(kf.frameIndex) \(kf.isCorrection ? "• 手动修正点" : "• 已锁定战机")")
                                    .font(.system(size: 11.5, weight: .medium))
                                Text(String(format: "位置 (%.0f, %.0f) • 框 %.0f×%.0f", kf.centerX, kf.centerY, kf.boxWidth, kf.boxHeight))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button { vm.seek(to: kf.frameIndex) } label: {
                                Image(systemName: "arrow.right.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("跳转至该帧")
                            Button { vm.removeKeyframe(kf) } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red.opacity(0.8))
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 2)
                    }

                    if !vm.activeSamplesInTrimRange.isEmpty {
                        Divider()
                        Button {
                            vm.activeTool = (vm.activeTool == .addCorrection) ? .pickTarget : .addCorrection
                        } label: {
                            Label(
                                vm.activeTool == .addCorrection ? "请在左侧画面点击战机机身..." : "某帧偏了？点击在此帧补打修正点",
                                systemImage: "diamond.fill"
                            )
                            .font(.system(size: 11))
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(vm.activeTool == .addCorrection ? .yellow : .secondary)
                        .controlSize(.small)
                    }
                }
            }

            // Primary Track / Refine Action
            if vm.isTracking {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: vm.trackingProgress)
                        .tint(.cyan)
                    HStack {
                        Text(vm.trackingStatusText)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                        Spacer()
                        Button("取消") { vm.cancelTracking() }
                            .controlSize(.small)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            } else {
                Button {
                    vm.startTracking()
                } label: {
                    HStack {
                        Image(systemName: activeKFs.count > 1 ? "arrow.triangle.2.circlepath" : "play.circle.fill")
                        Text(activeKFs.count > 1
                             ? "根据修正点双向重算轨迹"
                             : (vm.isTrimmed ? "开始追踪截取片段 (\(vm.trimFrameCount) 帧)" : "开始追踪战机"))
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.14, green: 0.62, blue: 0.92))
                .disabled(vm.metadata == nil || activeKFs.isEmpty)
            }

            if !vm.activeSamplesInTrimRange.isEmpty {
                sectionCard(title: "追踪结果概览", icon: "waveform.path.ecg") {
                    let active = vm.activeSamplesInTrimRange
                    let coasted = active.filter(\.isCoasting).count
                    metricRow("已追踪帧数", value: "\(active.count) 帧")
                    metricRow("平均锁定稳健度", value: String(format: "%.1f%%", vm.averageConfidence * 100), highlight: vm.averageConfidence >= 0.7 ? .green : .orange)
                    if coasted > 0 {
                        metricRow("惯性滑行抗遮挡", value: "\(coasted) 帧", highlight: .orange)
                    }
                    Button {
                        vm.activeTab = .stabilize
                    } label: {
                        HStack {
                            Text("下一步：调整防抖与预览")
                            Image(systemName: "arrow.right")
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }

            // Collapsible Advanced Tracking Settings
            DisclosureGroup(isExpanded: $showAdvancedTrack) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("追踪算法模式")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Picker("引擎", selection: $vm.trackingEngine) {
                            ForEach(TrackingEngineMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .labelsHidden()
                        Text(vm.trackingEngine.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if vm.trackingEngine == .sam2Python {
                        Button {
                            vm.showSAM2Sheet = true
                        } label: {
                            Label("配置 SAM 2 Python MPS 环境...", systemImage: "cpu")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack {
                        Text("追踪分辨率")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        Spacer()
                        Picker("", selection: $vm.trackingMaxWidth) {
                            Text("1280p 推荐").tag(1280)
                            Text("1920p 超高精").tag(1920)
                        }
                        .labelsHidden()
                        .frame(width: 125)
                    }

                    Divider()

                    HStack {
                        Button {
                            vm.activeTool = (vm.activeTool == .markExclusion) ? .pickTarget : .markExclusion
                        } label: {
                            Label(
                                vm.activeTool == .markExclusion ? "退出排除框选" : "框选僚机/遮挡排除区",
                                systemImage: "nosign"
                            )
                            .font(.system(size: 11))
                        }
                        .buttonStyle(.bordered)
                        .tint(vm.activeTool == .markExclusion ? .red : .secondary)
                        .controlSize(.small)
                        .disabled(vm.metadata == nil)

                        Spacer()

                        let negCount = vm.keyframes.reduce(0) { $0 + $1.negativePoints.count }
                        if !vm.exclusionZones.isEmpty || negCount > 0 {
                            Button("清除排除 (\(vm.exclusionZones.count + negCount))") {
                                vm.clearExclusions()
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 10.5))
                            .foregroundColor(.orange)
                        }
                    }
                }
                .padding(.top, 8)
            } label: {
                Label("高级追踪与多机排除选项", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.06), lineWidth: 1))
        }
    }

    // MARK: - Step 2: Pure Translation Stabilization & Crop

    private var stabilizationPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if vm.solution == nil {
                sectionCard(title: "尚未生成防抖轨迹", icon: "exclamationmark.circle") {
                    Text("请先在「① 选片追踪」中框选战斗机并点击「开始追踪战机」。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Button("返回第一步追踪") { vm.activeTab = .track }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .controlSize(.small)
                }
            }

            // One-Click Airshow Presets
            sectionCard(title: "一键场景预设", icon: "sparkles") {
                HStack(spacing: 6) {
                    presetPill(title: "航展跟拍", subtitle: "低裁切推荐", active: vm.stabConfig.mode == .smoothSpring && vm.stabConfig.maxCropPercent <= 11) {
                        vm.applyQuickPreset(.airshowPan)
                    }
                    presetPill(title: "极限丝滑", subtitle: "600mm强稳", active: vm.stabConfig.mode == .smoothSpring && vm.stabConfig.maxCropPercent > 11) {
                        vm.applyQuickPreset(.ultraSmooth)
                    }
                    presetPill(title: "死锁居中", subtitle: "钉死战机", active: vm.stabConfig.mode == .lockDown) {
                        vm.applyQuickPreset(.lockDown)
                    }
                }
            }

            // Core Simple Sliders
            sectionCard(title: "防抖平滑与裁切控制", icon: "slider.horizontal.3") {
                if vm.stabConfig.mode == .smoothSpring {
                    let fps = max(1.0, vm.metadata?.fps ?? 60.0)
                    let winSec = vm.stabConfig.smoothWindowFrames / fps
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("平滑程度")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text(String(format: "%.0f 帧 (%.2fs)", vm.stabConfig.smoothWindowFrames, winSec))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $vm.stabConfig.smoothWindowFrames, in: 5...180, step: 1)
                        HStack {
                            Text("更跟手 / 裁切小").font(.system(size: 9.5)).foregroundColor(.secondary)
                            Spacer()
                            Text("更丝滑 / 滤震强").font(.system(size: 9.5)).foregroundColor(.secondary)
                        }
                    }

                    Divider()

                    Toggle("防出框大裁切保护（推荐）", isOn: $vm.stabConfig.enableMaxCropLimit)
                        .font(.system(size: 12, weight: .medium))

                    if vm.stabConfig.enableMaxCropLimit {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("最大允许裁切")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(String(format: "≤ %.0f%%", vm.stabConfig.maxCropPercent))
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.green)
                            }
                            Slider(value: $vm.stabConfig.maxCropPercent, in: 3...25, step: 1)
                            Text("跟拍偏离中心时自动弹性回拉，避免整段画面被迫大幅放大裁切。")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    Toggle("强行锁定在画面正中心 (否则锁定在首帧构图位)", isOn: $vm.stabConfig.lockToFrameCenter)
                        .font(.system(size: 12))
                }
            }

            if let sol = vm.solution {
                sectionCard(title: "防抖效果实时数据", icon: "checkmark.shield.fill") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("实际画面裁切")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                            Text(String(format: "%.1f%% (%.2fx)", sol.cropPercent, sol.appliedScale))
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .foregroundColor(sol.cropPercent <= 12 ? .green : .orange)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("滤除手震振幅")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                            Text(String(format: "±%.1f px", sol.rmsShakeRemovedPx))
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .foregroundColor(.cyan)
                        }
                    }

                    Text("已锁定纯 X/Y 平移补偿：旋转 0°、透视 0°，绝无滚转果冻扭曲。")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }

                Button {
                    vm.activeTab = .export
                } label: {
                    HStack {
                        Text("效果满意，前往导出原始 Log")
                            .fontWeight(.semibold)
                        Image(systemName: "arrow.right")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.06, green: 0.68, blue: 0.48))
            }

            // Collapsible Advanced Stabilization Controls
            DisclosureGroup(isExpanded: $showAdvancedStab) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("模式", selection: $vm.stabConfig.mode) {
                        ForEach(StabilizationMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .labelsHidden()

                    if vm.stabConfig.mode == .smoothSpring {
                        Picker("平滑滤波核", selection: $vm.stabConfig.kernel) {
                            ForEach(SmoothingKernel.allCases) { k in
                                Text(k.rawValue).tag(k)
                            }
                        }
                        .labelsHidden()

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("防抖强度").font(.system(size: 11.5))
                                Spacer()
                                Text(String(format: "%.0f%%", vm.stabConfig.smoothStrength * 100))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.cyan)
                            }
                            Slider(value: $vm.stabConfig.smoothStrength, in: 0...1, step: 0.02)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("画幅裁切方式").font(.system(size: 11.5)).foregroundColor(.secondary)
                        Picker("裁切模式", selection: $vm.stabConfig.cropMode) {
                            ForEach(CropFramingMode.allCases) { c in
                                Text(c.rawValue).tag(c)
                            }
                        }
                        .labelsHidden()
                    }

                    if vm.stabConfig.cropMode == .manualScale {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("手动缩放倍率").font(.system(size: 11.5))
                                Spacer()
                                Text(String(format: "%.2fx", vm.stabConfig.manualScale))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.cyan)
                            }
                            Slider(value: $vm.stabConfig.manualScale, in: 1.0...1.6, step: 0.01)
                        }
                    }
                }
                .padding(.top, 8)
            } label: {
                Label("高级防抖与裁切参数", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.06), lineWidth: 1))
        }
    }

    // MARK: - Step 3: 10-bit Raw Log Export & DaVinci Fusion

    private var exportPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Raw Log Passthrough Guarantee Card
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "film.stack.fill")
                        .foregroundColor(.orange)
                    Text("原始 Log 未经还原直出保障")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                }
                Text("全程在 10-bit / 12-bit 原始 YUV 平面做纯平移防抖：绝不套用任何 LUT、绝不转 8-bit、原样保留 Log 色彩、宽容度与原音轨。")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let meta = vm.metadata {
                    Divider().overlay(Color.orange.opacity(0.25))
                    metricRow("源素材位深", value: meta.colorSummaryBadge, highlight: .orange)
                    metricRow("导出区间", value: vm.isTrimmed ? vm.trimSummaryText : "全片 (\(vm.trimFrameCount) 帧)", highlight: .cyan)
                }
            }
            .padding(11)
            .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.35), lineWidth: 1))

            sectionCard(title: "选择导出格式 (ProRes / H.265 10-bit)", icon: "arrow.up.doc.fill") {
                Picker("编码预设", selection: $vm.exportConfig.preset) {
                    ForEach(ExportCodecPreset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .labelsHidden()

                if vm.exportConfig.preset == .hevc10Bit422 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("画质控制 (CRF 越小画质越高)")
                                .font(.system(size: 11.5))
                            Spacer()
                            Text("CRF \(vm.exportConfig.hevcCRF)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(.cyan)
                        }
                        Slider(value: Binding(
                            get: { Double(vm.exportConfig.hevcCRF) },
                            set: { vm.exportConfig.hevcCRF = Int(round($0)) }
                        ), in: 10...22, step: 1)
                    }
                } else if vm.exportConfig.preset == .hevc10Bit420HW {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("目标码率 (VideoToolbox 硬件)")
                                .font(.system(size: 11.5))
                            Spacer()
                            Text("\(vm.exportConfig.hevcBitrateMbps) Mbps")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(.cyan)
                        }
                        Slider(value: Binding(
                            get: { Double(vm.exportConfig.hevcBitrateMbps) },
                            set: { vm.exportConfig.hevcBitrateMbps = Int(round($0)) }
                        ), in: 40...300, step: 10)
                    }
                }

                if vm.exportConfig.preset.isHEVC {
                    HStack {
                        Text("封装格式")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        Spacer()
                        Picker("", selection: $vm.exportConfig.containerExtension) {
                            Text("MOV (.mov)").tag("mov")
                            Text("MP4 (.mp4)").tag("mp4")
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                }
            }

            // Primary Log Video Export Button
            Button {
                vm.beginExportWithSavePanel()
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.up.fill")
                    Text(vm.isTrimmed ? "导出截取段原始 Log (\(vm.trimFrameCount) 帧)" : "导出原始 Log 防抖视频")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.06, green: 0.68, blue: 0.48))
            .disabled(vm.solution == nil || vm.isExporting)

            // Secondary One-Click Resolve Fusion Linkage
            Button {
                vm.copyFusionMacroToClipboard()
            } label: {
                Label("复制达芬奇 Fusion 纯平移节点 (⌘V 直贴)", systemImage: "doc.on.clipboard")
                    .font(.system(size: 11.5))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.bordered)
            .disabled(vm.solution == nil)

            // Collapsible Advanced Export & Metadata Options
            DisclosureGroup(isExpanded: $showAdvancedExport) {
                VStack(alignment: .leading, spacing: 10) {
                    if vm.exportConfig.preset == .hevc10Bit422 {
                        HStack {
                            Text("x265 速度档").font(.system(size: 11.5)).foregroundColor(.secondary)
                            Spacer()
                            Picker("", selection: $vm.exportConfig.hevcSpeedPreset) {
                                Text("极速 (veryfast)").tag("veryfast")
                                Text("快速 (fast)").tag("fast")
                                Text("标准 (medium)").tag("medium")
                            }
                            .labelsHidden()
                            .frame(width: 135)
                        }
                    }

                    if vm.exportConfig.preset.isProRes || vm.exportConfig.preset == .hevc10Bit420HW {
                        Toggle("优先 VideoToolbox 硬件编码", isOn: $vm.exportConfig.preferHardwareEncoder)
                            .font(.system(size: 11.5))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("亚像素插值滤镜").font(.system(size: 11)).foregroundColor(.secondary)
                        Picker("", selection: $vm.exportConfig.resamplingKernel) {
                            ForEach(ResamplingKernelChoice.allCases) { k in
                                Text(k.displayName).tag(k)
                            }
                        }
                        .labelsHidden()
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Log 色彩标签策略 (nclx / VUI)").font(.system(size: 11)).foregroundColor(.secondary)
                        Picker("", selection: $vm.exportConfig.colorTagPolicy) {
                            ForEach(ColorTagPolicy.allCases) { c in
                                Text(c.rawValue).tag(c)
                            }
                        }
                        .labelsHidden()
                    }

                    Toggle("10-bit 天空防断层微抖动 (TPDF Dither)", isOn: $vm.exportConfig.enableSubLSBDither)
                        .font(.system(size: 11.5))

                    Toggle("无损直拷原音轨与相机元数据", isOn: $vm.exportConfig.copyAudioAndMetadata)
                        .font(.system(size: 11.5))

                    Divider()

                    HStack(spacing: 8) {
                        Button { vm.saveFusionMacroFile() } label: {
                            Label("保存 .setting", systemImage: "doc.text").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.solution == nil)

                        Button { vm.saveCSVTelemetry() } label: {
                            Label("导出 CSV", systemImage: "tablecells").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.solution == nil)
                    }
                }
                .padding(.top, 8)
            } label: {
                Label("高级导出参数与文件导出", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.06), lineWidth: 1))
        }
    }

    // MARK: - Reusable Studio Card Helpers

    private func presetPill(title: String, subtitle: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(active ? .white : .white.opacity(0.82))
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundColor(active ? .cyan : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active ? Color.cyan.opacity(0.18) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(active ? Color.cyan.opacity(0.75) : Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func sectionCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(red: 0.22, green: 0.74, blue: 0.97))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 0.125, green: 0.136, blue: 0.176), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }

    private func metricRow(_ label: String, value: String, highlight: Color = .white) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(highlight)
        }
    }
}
