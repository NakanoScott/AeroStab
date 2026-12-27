import SwiftUI
import AppKit

struct TelemetryTimelineView: View {
    @ObservedObject var vm: WorkspaceViewModel
    @State private var showOffsetMode: Bool = false
    @State private var hoverFraction: Double? = nil

    var body: some View {
        VStack(spacing: 8) {
            // Transport, Trim & Telemetry Header Bar
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Button { vm.seek(to: vm.trimStartFrame) } label: {
                        Image(systemName: "backward.end.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("回到入点 / 片头")

                    Button { vm.stepFrame(-1) } label: {
                        Image(systemName: "chevron.left.to.line")
                    }
                    .buttonStyle(.borderless)
                    .help("上一帧 (←)")

                    Button { vm.togglePlayback() } label: {
                        Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 16)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.14, green: 0.62, blue: 0.92))
                    .controlSize(.small)
                    .help("播放 / 暂停 (Space)")

                    Button { vm.stepFrame(1) } label: {
                        Image(systemName: "chevron.right.to.line")
                    }
                    .buttonStyle(.borderless)
                    .help("下一帧 (→)")

                    Button { vm.seek(to: vm.trimEndFrame) } label: {
                        Image(systemName: "forward.end.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("跳至出点 / 片尾")
                }

                Divider().frame(height: 16)

                // Current Timecode & Frame
                HStack(spacing: 7) {
                    Text(vm.currentTimecodeString)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Text(String(format: "帧 %04d / %04d", vm.currentFrameIndex, max(0, vm.totalFrames - 1)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                Divider().frame(height: 16)

                // Trim Controls (截取中间一段)
                HStack(spacing: 6) {
                    Button {
                        vm.setTrimInToCurrent()
                    } label: {
                        Label("设入点", systemImage: "bracket.square")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.metadata == nil)
                    .help("将当前帧设为截取入点 (快捷键 I)")

                    Button {
                        vm.setTrimOutToCurrent()
                    } label: {
                        Label("设出点", systemImage: "bracket.square.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.metadata == nil)
                    .help("将当前帧设为截取出点 (快捷键 O)")

                    if vm.metadata != nil {
                        Text(vm.isTrimmed ? "截取: \(vm.trimSummaryText)" : "全片: \(vm.trimFrameCount) 帧")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(vm.isTrimmed ? Color(red: 0.22, green: 0.84, blue: 0.98) : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                (vm.isTrimmed ? Color.cyan.opacity(0.14) : Color.white.opacity(0.06)),
                                in: RoundedRectangle(cornerRadius: 5)
                            )

                        if vm.isTrimmed {
                            Toggle("仅播截取段", isOn: $vm.loopTrimRangeOnly)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 10.5))

                            Button("重置全片") {
                                vm.resetTrimRange()
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                        }
                    }
                }

                Spacer()

                if vm.solution != nil {
                    Picker("", selection: $showOffsetMode) {
                        Text("轨迹曲线").tag(false)
                        Text("纯平移 DX/DY").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 195)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)

            // Interactive Oscilloscope + Trim Range + Click-to-Seek Native Mouse Track
            GeometryReader { geo in
                let totalDenom = Double(max(1, vm.totalFrames - 1))
                let inFrac = Double(vm.trimStartFrame) / totalDenom
                let outFrac = Double(vm.trimEndFrame) / totalDenom
                let inX = CGFloat(inFrac) * geo.size.width
                let outX = CGFloat(outFrac) * geo.size.width
                let playX = CGFloat(Double(vm.currentFrameIndex) / totalDenom) * geo.size.width

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(red: 0.06, green: 0.07, blue: 0.09))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.white.opacity(0.09), lineWidth: 1)
                        )

                    Canvas { ctx, size in
                        drawOscilloscope(ctx: &ctx, size: size)
                    }
                    .allowsHitTesting(false)

                    // Dim regions outside [trimStartFrame, trimEndFrame]
                    if vm.metadata != nil && vm.isTrimmed {
                        if inX > 0 {
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: max(0, inX), height: geo.size.height)
                                .allowsHitTesting(false)
                        }
                        if outX < geo.size.width {
                            Rectangle()
                                .fill(Color.black.opacity(0.58))
                                .frame(width: max(0, geo.size.width - outX), height: geo.size.height)
                                .offset(x: outX)
                                .allowsHitTesting(false)
                        }
                    }

                    // Active Trim Region Top & Bottom Border Rails + Draggable In/Out Tabs
                    if vm.metadata != nil {
                        let spanW = max(2, outX - inX)
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(vm.isTrimmed ? Color.cyan.opacity(0.85) : Color.white.opacity(0.18))
                                .frame(width: spanW, height: 2)
                            Spacer()
                            Rectangle()
                                .fill(vm.isTrimmed ? Color.cyan.opacity(0.85) : Color.white.opacity(0.18))
                                .frame(width: spanW, height: 2)
                        }
                        .frame(height: geo.size.height)
                        .offset(x: inX)
                        .allowsHitTesting(false)

                        // In Handle [
                        trimHandleTab(isIn: true, active: vm.isTrimmed)
                            .offset(x: max(0, inX - 6))
                            .allowsHitTesting(false)

                        // Out Handle ]
                        trimHandleTab(isIn: false, active: vm.isTrimmed)
                            .offset(x: min(geo.size.width - 12, outX - 6))
                            .allowsHitTesting(false)
                    }

                    // Hover Hairline & Target Frame Preview Pill
                    if let hf = hoverFraction, vm.metadata != nil {
                        let hx = CGFloat(hf) * geo.size.width
                        let hoverFrame = Int(round(hf * totalDenom))
                        Rectangle()
                            .fill(Color.white.opacity(0.32))
                            .frame(width: 1, height: geo.size.height)
                            .offset(x: hx)
                            .allowsHitTesting(false)

                        Text("\(hoverFrame) • \(vm.timecodeString(for: hoverFrame))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 4))
                            .offset(x: min(max(4, hx - 42), max(4, geo.size.width - 96)), y: -geo.size.height * 0.5 + 13)
                            .allowsHitTesting(false)
                    }

                    // Playhead vertical needle
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 1.5, height: geo.size.height)
                        .offset(x: playX)
                        .allowsHitTesting(false)

                    // Playhead top diamond cap
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1))
                        .offset(x: playX - 5, y: -geo.size.height * 0.5 + 5)
                        .allowsHitTesting(false)

                    // Native AppKit Click-to-Seek + Trim Handle Drag Overlay
                    if vm.metadata != nil {
                        TimelineMouseOverlay(
                            totalFrames: vm.totalFrames,
                            trimStartFrame: vm.trimStartFrame,
                            trimEndFrame: vm.trimEndFrame,
                            onSeek: { frame in
                                vm.stopPlayback()
                                vm.seek(to: frame)
                            },
                            onDragTrimStart: { frame in
                                vm.stopPlayback()
                                vm.setTrimStart(frame)
                                vm.seek(to: vm.trimStartFrame)
                            },
                            onDragTrimEnd: { frame in
                                vm.stopPlayback()
                                vm.setTrimEnd(frame)
                                vm.seek(to: vm.trimEndFrame)
                            },
                            onHoverFraction: { frac in
                                hoverFraction = frac
                            }
                        )
                    }
                }
            }
            .frame(height: 86)
            .padding(.horizontal, 14)
        }
        .padding(.vertical, 10)
        .background(Color(red: 0.086, green: 0.094, blue: 0.122))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func trimHandleTab(isIn: Bool, active: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(active ? Color.cyan : Color.white.opacity(0.42))
                .frame(width: 12, height: 86)
                .opacity(0.24)
            RoundedRectangle(cornerRadius: 2.5)
                .fill(active ? Color(red: 0.22, green: 0.84, blue: 0.98) : Color.white.opacity(0.65))
                .frame(width: 8, height: 24)
                .overlay(
                    Text(isIn ? "[" : "]")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .foregroundColor(.black)
                )
        }
    }

    private func drawOscilloscope(ctx: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let plotH = h - 14 // bottom 14pt reserved for confidence/keyframe strip

        // Subtle horizontal midline
        var midLine = Path()
        midLine.move(to: CGPoint(x: 0, y: plotH * 0.5))
        midLine.addLine(to: CGPoint(x: w, y: plotH * 0.5))
        ctx.stroke(midLine, with: .color(Color.white.opacity(0.07)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

        let total = max(1, vm.totalFrames - 1)

        if let sol = vm.solution, sol.frames.count >= 2 {
            let frames = sol.frames
            let n = frames.count
            // Map each tracked/stabilized frame to its TRUE source timeline X coordinate!
            let xOfFrame: (Int) -> CGFloat = { srcFrameIdx in
                CGFloat(Double(srcFrameIdx) / Double(total)) * w
            }

            if showOffsetMode {
                let maxAbs = max(10.0, max(sol.maxAbsDX, sol.maxAbsDY) * 1.15)
                let yOf: (Double) -> CGFloat = { v in
                    CGFloat(0.5 - (v / (2.0 * maxAbs))) * (plotH - 12) + 6
                }
                var dxPath = Path()
                var dyPath = Path()
                for i in 0..<n {
                    let px = xOfFrame(frames[i].frameIndex)
                    let pDx = CGPoint(x: px, y: yOf(frames[i].dx))
                    let pDy = CGPoint(x: px, y: yOf(frames[i].dy))
                    if i == 0 { dxPath.move(to: pDx); dyPath.move(to: pDy) }
                    else { dxPath.addLine(to: pDx); dyPath.addLine(to: pDy) }
                }
                ctx.stroke(dxPath, with: .color(Color(red: 0.22, green: 0.74, blue: 0.97)), lineWidth: 1.5)
                ctx.stroke(dyPath, with: .color(Color(red: 0.98, green: 0.65, blue: 0.22)), lineWidth: 1.5)
            } else {
                let minX = frames.map(\.rawX).min() ?? 0
                let maxX = max(minX + 10, frames.map(\.rawX).max() ?? 10)
                let minY = frames.map(\.rawY).min() ?? 0
                let maxY = max(minY + 10, frames.map(\.rawY).max() ?? 10)

                let normX: (Double) -> CGFloat = { v in CGFloat(1.0 - (v - minX) / (maxX - minX)) * (plotH - 14) + 7 }
                let normY: (Double) -> CGFloat = { v in CGFloat(1.0 - (v - minY) / (maxY - minY)) * (plotH - 14) + 7 }

                var rawXPath = Path(), smXPath = Path()
                var rawYPath = Path(), smYPath = Path()
                for i in 0..<n {
                    let px = xOfFrame(frames[i].frameIndex)
                    let rx = CGPoint(x: px, y: normX(frames[i].rawX))
                    let sx = CGPoint(x: px, y: normX(frames[i].smoothX))
                    let ry = CGPoint(x: px, y: normY(frames[i].rawY))
                    let sy = CGPoint(x: px, y: normY(frames[i].smoothY))
                    if i == 0 {
                        rawXPath.move(to: rx); smXPath.move(to: sx)
                        rawYPath.move(to: ry); smYPath.move(to: sy)
                    } else {
                        rawXPath.addLine(to: rx); smXPath.addLine(to: sx)
                        rawYPath.addLine(to: ry); smYPath.addLine(to: sy)
                    }
                }
                ctx.stroke(rawXPath, with: .color(Color.cyan.opacity(0.32)), lineWidth: 1.0)
                ctx.stroke(rawYPath, with: .color(Color.orange.opacity(0.32)), lineWidth: 1.0)
                ctx.stroke(smXPath, with: .color(Color(red: 0.22, green: 0.74, blue: 0.97)), lineWidth: 1.8)
                ctx.stroke(smYPath, with: .color(Color(red: 0.98, green: 0.65, blue: 0.22)), lineWidth: 1.8)
            }

            // Bottom Confidence & Occlusion Coasting Strip
            let segW = max(1.5, w / CGFloat(max(1, total)))
            for i in 0..<n {
                let f = frames[i]
                let barColor: Color
                if f.isCoasting {
                    barColor = Color.orange
                } else if f.confidence >= 0.65 {
                    barColor = Color(red: 0.06, green: 0.75, blue: 0.50).opacity(0.85)
                } else {
                    barColor = Color.yellow.opacity(0.8)
                }
                ctx.fill(
                    Path(CGRect(x: xOfFrame(f.frameIndex), y: plotH + 4, width: segW + 0.5, height: 6)),
                    with: .color(barColor)
                )
            }
        } else {
            // Subtle frame ruler ticks before tracking
            let ticks = 32
            for t in 0...ticks {
                let x = CGFloat(t) / CGFloat(ticks) * w
                let tickH: CGFloat = (t % 4 == 0) ? 14 : 7
                var p = Path()
                p.move(to: CGPoint(x: x, y: h - tickH))
                p.addLine(to: CGPoint(x: x, y: h))
                ctx.stroke(p, with: .color(Color.white.opacity(0.14)), lineWidth: 1)
            }
        }

        // Draw Keyframe Diamonds
        for kf in vm.keyframes {
            let x = CGFloat(Double(kf.frameIndex) / Double(total)) * w
            let cy = plotH + 7
            var diamond = Path()
            diamond.move(to: CGPoint(x: x, y: cy - 5))
            diamond.addLine(to: CGPoint(x: x + 5, y: cy))
            diamond.addLine(to: CGPoint(x: x, y: cy + 5))
            diamond.addLine(to: CGPoint(x: x - 5, y: cy))
            diamond.closeSubpath()
            ctx.fill(diamond, with: .color(kf.isCorrection ? Color.yellow : Color.green))
        }
    }
}

// MARK: - Native AppKit Click-to-Seek & Trim-Handle Mouse Responder

private struct TimelineMouseOverlay: NSViewRepresentable {
    let totalFrames: Int
    let trimStartFrame: Int
    let trimEndFrame: Int
    let onSeek: (Int) -> Void
    let onDragTrimStart: (Int) -> Void
    let onDragTrimEnd: (Int) -> Void
    let onHoverFraction: (Double?) -> Void

    func makeNSView(context: Context) -> TimelineTrackNSView {
        let view = TimelineTrackNSView()
        updateView(view)
        return view
    }

    func updateNSView(_ nsView: TimelineTrackNSView, context: Context) {
        updateView(nsView)
    }

    private func updateView(_ view: TimelineTrackNSView) {
        view.totalFrames = totalFrames
        view.trimStartFrame = trimStartFrame
        view.trimEndFrame = trimEndFrame
        view.onSeek = onSeek
        view.onDragTrimStart = onDragTrimStart
        view.onDragTrimEnd = onDragTrimEnd
        view.onHoverFraction = onHoverFraction
    }
}

final class TimelineTrackNSView: NSView {
    var totalFrames: Int = 1
    var trimStartFrame: Int = 0
    var trimEndFrame: Int = 0
    var onSeek: ((Int) -> Void)?
    var onDragTrimStart: ((Int) -> Void)?
    var onDragTrimEnd: ((Int) -> Void)?
    var onHoverFraction: ((Double?) -> Void)?

    private enum DragMode {
        case none
        case playhead
        case trimIn
        case trimOut
    }

    private var dragMode: DragMode = .none
    private var trackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let frac = max(0.0, min(1.0, Double(pt.x) / max(1.0, Double(bounds.width))))
        onHoverFraction?(frac)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverFraction?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let w = max(1.0, Double(bounds.width))
        let denom = Double(max(1, totalFrames - 1))
        let inX = (Double(trimStartFrame) / denom) * w
        let outX = (Double(trimEndFrame) / denom) * w
        let clickX = Double(pt.x)

        let distIn = abs(clickX - inX)
        let distOut = abs(clickX - outX)
        let handleRadius: Double = 11.0

        if distIn <= handleRadius && distIn <= distOut {
            dragMode = .trimIn
        } else if distOut <= handleRadius {
            dragMode = .trimOut
        } else {
            dragMode = .playhead
        }

        dispatchAction(atX: clickX, width: w)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let w = max(1.0, Double(bounds.width))
        let frac = max(0.0, min(1.0, Double(pt.x) / w))
        onHoverFraction?(frac)
        dispatchAction(atX: Double(pt.x), width: w)
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = .none
    }

    private func dispatchAction(atX x: Double, width w: Double) {
        let frac = max(0.0, min(1.0, x / w))
        let targetFrame = Int(round(frac * Double(max(0, totalFrames - 1))))
        switch dragMode {
        case .playhead, .none:
            onSeek?(targetFrame)
        case .trimIn:
            onDragTrimStart?(targetFrame)
        case .trimOut:
            onDragTrimEnd?(targetFrame)
        }
    }
}
