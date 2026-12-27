import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ViewportCanvasView: View {
    @ObservedObject var vm: WorkspaceViewModel

    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var isDropTargeted: Bool = false

    var body: some View {
        ZStack {
            Color(red: 0.055, green: 0.062, blue: 0.078)

            if let meta = vm.metadata {
                GeometryReader { geo in
                    let videoRect = aspectFitRect(
                        contentSize: CGSize(width: meta.width, height: meta.height),
                        containerSize: geo.size
                    )

                    ZStack {
                        // Video Frame Layer (Original / Stabilized / Split Compare)
                        videoSurface(meta: meta, videoRect: videoRect)
                            .frame(width: videoRect.width, height: videoRect.height)
                            .clipped()
                            .overlay(
                                RoundedRectangle(cornerRadius: 2)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
                            )
                            .position(x: videoRect.midX, y: videoRect.midY)

                        // Interactive Tactical HUD Overlay
                        hudOverlay(meta: meta, videoRect: videoRect)

                        // Split-Screen Interactive Handle
                        if vm.previewMode == .splitCompare && vm.solution != nil {
                            splitDividerHandle(videoRect: videoRect)
                        }

                        // Corner Telemetry Badges
                        cornerStatusBadges(meta: meta)
                            .padding(12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                        // Bottom-right Guarantee Pill
                        HStack(spacing: 8) {
                            if vm.logPreviewAssist != .off {
                                Label("仅预览辅助 • 导出仍为原始 Log", systemImage: "eye.trianglebadge.exclamationmark")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(Color(red: 0.98, green: 0.75, blue: 0.14))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.72), in: Capsule())
                                    .overlay(Capsule().stroke(Color.orange.opacity(0.45), lineWidth: 1))
                            }
                            Label("纯 X/Y 平移 • 旋转 0° • 零形变", systemImage: "lock.shield.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Color(red: 0.22, green: 0.74, blue: 0.97))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.72), in: Capsule())
                                .overlay(Capsule().stroke(Color.cyan.opacity(0.35), lineWidth: 1))
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                    .contentShape(Rectangle())
                    .gesture(canvasDragGesture(meta: meta, videoRect: videoRect))
                }
            } else {
                emptyDropZone
            }

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(Color.cyan.opacity(0.08))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let first = providers.first else { return false }
            _ = first.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    vm.loadVideo(url: url)
                }
            }
            return true
        }
    }

    // MARK: - Video Surface (Original / Stabilized / Split)

    @ViewBuilder
    private func videoSurface(meta: VideoMetadata, videoRect: CGRect) -> some View {
        if let cgImage = vm.currentPreviewImage {
            let baseImage = Image(decorative: cgImage, scale: 1.0)
                .resizable()
                .interpolation(.high)
                .frame(width: videoRect.width, height: videoRect.height)

            switch vm.previewMode {
            case .original:
                baseImage

            case .stabilized:
                stabilizedLayer(baseImage: baseImage, meta: meta, videoRect: videoRect)

            case .splitCompare:
                ZStack {
                    // Right side: Stabilized
                    stabilizedLayer(baseImage: baseImage, meta: meta, videoRect: videoRect)

                    // Left side: Original clipped to splitRatio
                    baseImage
                        .mask(
                            HStack(spacing: 0) {
                                Rectangle()
                                    .frame(width: max(0, videoRect.width * vm.splitRatio))
                                Spacer(minLength: 0)
                            }
                        )
                }
            }
        } else {
            ZStack {
                Color.black
                ProgressView()
                    .controlSize(.regular)
            }
        }
    }

    @ViewBuilder
    private func stabilizedLayer<V: View>(baseImage: V, meta: VideoMetadata, videoRect: CGRect) -> some View {
        if let sol = vm.solution, let frame = vm.currentStabFrame {
            let sx = videoRect.width / Double(max(1, meta.width))
            let sy = videoRect.height / Double(max(1, meta.height))
            // SwiftUI offset followed by scaleEffect matches CAeroCore pre-scale translation + centered uniform zoom!
            baseImage
                .offset(x: frame.dx * sx, y: frame.dy * sy)
                .scaleEffect(sol.appliedScale, anchor: .center)
        } else {
            baseImage
        }
    }

    // MARK: - Tactical HUD Overlay

    @ViewBuilder
    private func hudOverlay(meta: VideoMetadata, videoRect: CGRect) -> some View {
        let sx = videoRect.width / Double(max(1, meta.width))
        let sy = videoRect.height / Double(max(1, meta.height))
        let toScreen: (Double, Double) -> CGPoint = { vx, vy in
            if vm.previewMode == .stabilized, let sol = vm.solution, let st = vm.currentStabFrame {
                let cx = Double(meta.width) * 0.5
                let cy = Double(meta.height) * 0.5
                let tx = cx + (vx + st.dx - cx) * sol.appliedScale
                let ty = cy + (vy + st.dy - cy) * sol.appliedScale
                return CGPoint(x: videoRect.minX + tx * sx, y: videoRect.minY + ty * sy)
            } else {
                return CGPoint(x: videoRect.minX + vx * sx, y: videoRect.minY + vy * sy)
            }
        }

        Canvas { ctx, _ in
            // 1. Safe Auto-Crop Guide Box (visible in Original mode when tracked)
            if vm.showCropGuide && vm.previewMode == .original, let sol = vm.solution, sol.appliedScale > 1.001 {
                let invS = 1.0 / sol.appliedScale
                let cw = videoRect.width * invS
                let ch = videoRect.height * invS
                let st = vm.currentStabFrame
                let shiftX = (st?.dx ?? 0) * sx
                let shiftY = (st?.dy ?? 0) * sy
                let cropRect = CGRect(
                    x: videoRect.midX - cw * 0.5 - shiftX,
                    y: videoRect.midY - ch * 0.5 - shiftY,
                    width: cw,
                    height: ch
                )
                ctx.stroke(
                    Path(cropRect),
                    with: .color(Color.cyan.opacity(0.65)),
                    style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])
                )
            }

            // 2. Motion Trail Tail (last 24 frames relative to tracked range)
            if vm.showTrajectoryHUD, let firstSample = vm.trackedSamples.first {
                let localCur = vm.currentFrameIndex - firstSample.frameIndex
                let startIdx = max(0, localCur - 24)
                let endIdx = min(vm.trackedSamples.count - 1, localCur)
                if localCur >= 0 && endIdx > startIdx {
                    var path = Path()
                    for i in startIdx...endIdx {
                        let s = vm.trackedSamples[i]
                        let pt = toScreen(s.rawX, s.rawY)
                        if i == startIdx { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                    ctx.stroke(path, with: .color(Color.cyan.opacity(0.55)), lineWidth: 1.8)
                }
            }

            // 3. Active Exclusion Zones (Red dashed boxes)
            for zone in vm.exclusionZones where vm.currentFrameIndex >= zone.startFrame && vm.currentFrameIndex <= zone.endFrame {
                let p0 = toScreen(zone.rect.minX, zone.rect.minY)
                let p1 = toScreen(zone.rect.maxX, zone.rect.maxY)
                let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y), width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
                ctx.fill(Path(r), with: .color(Color.red.opacity(0.14)))
                ctx.stroke(Path(r), with: .color(Color.red.opacity(0.85)), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }

            // 4. Negative Wingman Points
            for kf in vm.keyframes {
                for neg in kf.negativePoints {
                    let pt = toScreen(Double(neg.x), Double(neg.y))
                    let crossSize: CGFloat = 6
                    var xPath = Path()
                    xPath.move(to: CGPoint(x: pt.x - crossSize, y: pt.y - crossSize))
                    xPath.addLine(to: CGPoint(x: pt.x + crossSize, y: pt.y + crossSize))
                    xPath.move(to: CGPoint(x: pt.x + crossSize, y: pt.y - crossSize))
                    xPath.addLine(to: CGPoint(x: pt.x - crossSize, y: pt.y + crossSize))
                    ctx.stroke(xPath, with: .color(.red), lineWidth: 2)
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20)),
                        with: .color(Color.red.opacity(0.75)),
                        lineWidth: 1.2
                    )
                }
            }

            // 5. Current Target Reticle (Tracked sample OR placed keyframe)
            if vm.showTrajectoryHUD {
                if let sample = vm.currentTrackSample {
                    let c = toScreen(sample.rawX, sample.rawY)
                    let scaleMult = (vm.previewMode == .stabilized) ? (vm.solution?.appliedScale ?? 1.0) : 1.0
                    let bw = sample.boxWidth * sx * scaleMult
                    let bh = sample.boxHeight * sy * scaleMult
                    let reticleColor: Color = sample.isKeyframe
                        ? Color(red: 0.06, green: 0.78, blue: 0.51)
                        : (sample.isCoasting ? Color.orange : Color(red: 0.22, green: 0.74, blue: 0.97))
                    drawTacticalReticle(ctx: &ctx, center: c, width: bw, height: bh, color: reticleColor)
                } else if let kf = vm.keyframes.first(where: { $0.frameIndex == vm.currentFrameIndex }) ?? vm.keyframes.first {
                    let c = toScreen(kf.centerX, kf.centerY)
                    let bw = kf.boxWidth * sx
                    let bh = kf.boxHeight * sy
                    drawTacticalReticle(ctx: &ctx, center: c, width: bw, height: bh, color: Color(red: 0.06, green: 0.78, blue: 0.51))
                }
            }

            // 6. Live Drag Rubber-Band Selection Box
            if let s = dragStart, let e = dragCurrent {
                let r = CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y))
                let c: Color = (vm.activeTool == .markExclusion) ? .red : .green
                ctx.fill(Path(r), with: .color(c.opacity(0.12)))
                ctx.stroke(Path(r), with: .color(c), style: StrokeStyle(lineWidth: 1.8, dash: [6, 4]))
            }
        }
        .allowsHitTesting(false)
    }

    private func drawTacticalReticle(ctx: inout GraphicsContext, center: CGPoint, width: Double, height: Double, color: Color) {
        let w = max(24, width)
        let h = max(24, height)
        let r = CGRect(x: center.x - w * 0.5, y: center.y - h * 0.5, width: w, height: h)
        let corner = min(14.0, min(w, h) * 0.28)

        // Subtle bounding frame
        ctx.stroke(Path(r), with: .color(color.opacity(0.32)), lineWidth: 1)

        // Aerospace corner brackets
        var brackets = Path()
        // Top-left
        brackets.move(to: CGPoint(x: r.minX, y: r.minY + corner))
        brackets.addLine(to: CGPoint(x: r.minX, y: r.minY))
        brackets.addLine(to: CGPoint(x: r.minX + corner, y: r.minY))
        // Top-right
        brackets.move(to: CGPoint(x: r.maxX - corner, y: r.minY))
        brackets.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        brackets.addLine(to: CGPoint(x: r.maxX, y: r.minY + corner))
        // Bottom-right
        brackets.move(to: CGPoint(x: r.maxX, y: r.maxY - corner))
        brackets.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        brackets.addLine(to: CGPoint(x: r.maxX - corner, y: r.maxY))
        // Bottom-left
        brackets.move(to: CGPoint(x: r.minX + corner, y: r.maxY))
        brackets.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        brackets.addLine(to: CGPoint(x: r.minX, y: r.maxY - corner))

        ctx.stroke(brackets, with: .color(color), lineWidth: 2.2)

        // Center precision crosshair
        var cross = Path()
        cross.move(to: CGPoint(x: center.x - 10, y: center.y))
        cross.addLine(to: CGPoint(x: center.x - 3, y: center.y))
        cross.move(to: CGPoint(x: center.x + 3, y: center.y))
        cross.addLine(to: CGPoint(x: center.x + 10, y: center.y))
        cross.move(to: CGPoint(x: center.x, y: center.y - 10))
        cross.addLine(to: CGPoint(x: center.x, y: center.y - 3))
        cross.move(to: CGPoint(x: center.x, y: center.y + 3))
        cross.addLine(to: CGPoint(x: center.x, y: center.y + 10))
        ctx.stroke(cross, with: .color(color), lineWidth: 1.6)
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)), with: .color(color))
    }

    // MARK: - Split Divider

    private func splitDividerHandle(videoRect: CGRect) -> some View {
        let xPos = videoRect.minX + videoRect.width * vm.splitRatio
        return ZStack {
            Rectangle()
                .fill(Color.cyan)
                .frame(width: 2, height: videoRect.height)
                .position(x: xPos, y: videoRect.midY)

            HStack(spacing: 6) {
                Text("原片")
                Image(systemName: "arrow.left.and.right")
                Text("防抖")
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.cyan, in: Capsule())
            .shadow(color: .black.opacity(0.4), radius: 4)
            .position(x: xPos, y: videoRect.minY + 26)
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let rel = (val.location.x - videoRect.minX) / max(1, videoRect.width)
                    vm.splitRatio = max(0.05, min(0.95, rel))
                }
        )
    }

    // MARK: - Corner Telemetry Badges

    private func cornerStatusBadges(meta: VideoMetadata) -> some View {
        HStack(spacing: 8) {
            if vm.activeTool == .addCorrection {
                HStack(spacing: 8) {
                    Label("修正模式：直接点击当前帧中的战机机身中心", systemImage: "diamond.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.black)
                    Button("退出") { vm.activeTool = .pickTarget }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.yellow, in: RoundedRectangle(cornerRadius: 8))
            } else if vm.activeTool == .markExclusion {
                HStack(spacing: 8) {
                    Label("排除模式：拖框标出干扰僚机或遮挡物", systemImage: "nosign")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                    Button("完成") { vm.activeTool = .pickTarget }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.88), in: RoundedRectangle(cornerRadius: 8))
            } else if let st = vm.currentStabFrame, let sol = vm.solution {
                HStack(spacing: 10) {
                    Text(String(format: "补偿 DX %+05.1f  DY %+05.1f px", st.dx, st.dy))
                    Text(String(format: "裁切 %.1f%% (%.2fx)", sol.cropPercent, sol.appliedScale))
                    if let s = vm.currentTrackSample {
                        Text(s.isCoasting ? "惯性滑行" : "已锁定")
                            .foregroundColor(s.isCoasting ? .orange : .green)
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.14), lineWidth: 1))
            } else if vm.keyframes.filter({ $0.frameIndex >= vm.trimStartFrame && $0.frameIndex <= vm.trimEndFrame }).isEmpty {
                Label("第 1 步：先在下方时间线选好片段，再在画面中「框选」或「点击」战机机身", systemImage: "scope")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.cyan.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.cyan.opacity(0.75), lineWidth: 1))
            } else {
                Label("第 2 步：已锁定目标 — 点击右侧「开始追踪战机」即可自动防抖", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.green)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.55), lineWidth: 1))
            }
        }
    }

    // MARK: - Canvas Drag / Click Interaction

    private func canvasDragGesture(meta: VideoMetadata, videoRect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard videoRect.contains(value.startLocation) else { return }
                if dragStart == nil { dragStart = value.startLocation }
                dragCurrent = clampPoint(value.location, to: videoRect)
            }
            .onEnded { value in
                defer {
                    dragStart = nil
                    dragCurrent = nil
                }
                guard let start = dragStart else { return }
                let end = clampPoint(value.location, to: videoRect)

                let pStart = screenToVideo(start, meta: meta, videoRect: videoRect)
                let pEnd = screenToVideo(end, meta: meta, videoRect: videoRect)
                let dragDist = hypot(end.x - start.x, end.y - start.y)

                switch vm.activeTool {
                case .pickTarget, .addCorrection:
                    let isCorr = (vm.activeTool == .addCorrection)
                    if dragDist < 8 {
                        // Smart single-click box (~4.5% of frame width, auto-refined by AeroMask silhouette!)
                        let smartSize = max(56.0, Double(meta.width) * 0.048)
                        vm.setTargetBox(
                            centerX: pEnd.x,
                            centerY: pEnd.y,
                            boxW: smartSize,
                            boxH: smartSize,
                            isCorrection: isCorr
                        )
                    } else {
                        let minX = min(pStart.x, pEnd.x)
                        let maxX = max(pStart.x, pEnd.x)
                        let minY = min(pStart.y, pEnd.y)
                        let maxY = max(pStart.y, pEnd.y)
                        vm.setTargetBox(
                            centerX: (minX + maxX) * 0.5,
                            centerY: (minY + maxY) * 0.5,
                            boxW: maxX - minX,
                            boxH: maxY - minY,
                            isCorrection: isCorr
                        )
                    }

                case .markExclusion:
                    if dragDist < 10 {
                        vm.addNegativeWingmanPoint(x: pEnd.x, y: pEnd.y)
                    } else {
                        let rect = CGRect(
                            x: min(pStart.x, pEnd.x),
                            y: min(pStart.y, pEnd.y),
                            width: abs(pEnd.x - pStart.x),
                            height: abs(pEnd.y - pStart.y)
                        )
                        vm.addExclusionZone(rect: rect)
                    }
                }
            }
    }

    private func screenToVideo(_ pt: CGPoint, meta: VideoMetadata, videoRect: CGRect) -> CGPoint {
        let nx = (pt.x - videoRect.minX) / max(1, videoRect.width)
        let ny = (pt.y - videoRect.minY) / max(1, videoRect.height)
        var vx = nx * Double(meta.width)
        var vy = ny * Double(meta.height)

        // If user clicks while viewing Stabilized mode, invert the pure-translation + uniform-scale transform cleanly!
        if vm.previewMode == .stabilized, let sol = vm.solution, let st = vm.currentStabFrame {
            let cx = Double(meta.width) * 0.5
            let cy = Double(meta.height) * 0.5
            vx = cx + (vx - cx) / max(1e-6, sol.appliedScale) - st.dx
            vy = cy + (vy - cy) / max(1e-6, sol.appliedScale) - st.dy
        }
        return CGPoint(x: vx, y: vy)
    }

    private func clampPoint(_ pt: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: max(rect.minX, min(rect.maxX, pt.x)),
            y: max(rect.minY, min(rect.maxY, pt.y))
        )
    }

    private func aspectFitRect(contentSize: CGSize, containerSize: CGSize) -> CGRect {
        let pad: CGFloat = 14
        let availW = max(1, containerSize.width - pad * 2)
        let availH = max(1, containerSize.height - pad * 2)
        let aspect = contentSize.width / max(1, contentSize.height)
        let containerAspect = availW / availH
        let w: CGFloat
        let h: CGFloat
        if aspect > containerAspect {
            w = availW
            h = availW / aspect
        } else {
            h = availH
            w = availH * aspect
        }
        return CGRect(
            x: (containerSize.width - w) * 0.5,
            y: (containerSize.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    // MARK: - Empty State Dropzone

    private var emptyDropZone: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .fill(Color.cyan.opacity(0.10))
                    .frame(width: 84, height: 84)
                Circle()
                    .stroke(Color.cyan.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 84, height: 84)
                Image(systemName: "airplane.departure")
                    .font(.system(size: 34, weight: .light))
                    .foregroundColor(Color(red: 0.22, green: 0.74, blue: 0.97))
            }

            VStack(spacing: 6) {
                Text("AeroStab 超长焦航展防抖工作站")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white)
                Text("拖入战斗机 Log 素材 (.mov / .mp4 / .mxf) 或点击下方按钮打开")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 14) {
                featureChip(icon: "lock.rotation.open", title: "纯 X/Y 平移防抖", desc: "禁用旋转与透视，根绝滚转果冻扭曲")
                featureChip(icon: "viewfinder.circle", title: "语义掩膜 + 惯性跟随", desc: "滚转不丢追，多机编队抗漂移")
                featureChip(icon: "film.stack", title: "10-bit 原始 Log 直出", desc: "H.265 & ProRes 零 LUT 还原")
            }
            .padding(.top, 4)

            Button {
                vm.openVideoDialog()
            } label: {
                Label("打开航展视频素材 (⌘O)", systemImage: "folder.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.14, green: 0.62, blue: 0.92))
            .controlSize(.large)
        }
        .padding(36)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.09, green: 0.10, blue: 0.13))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .padding(40)
    }

    private func featureChip(icon: String, title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundColor(Color(red: 0.22, green: 0.74, blue: 0.97))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }
            Text(desc)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 196, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }
}
