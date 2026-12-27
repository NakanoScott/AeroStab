import Foundation
import SwiftUI
import AppKit
import Combine
import QuartzCore
import UniformTypeIdentifiers

enum CanvasInteractionTool: String, CaseIterable, Identifiable {
    case pickTarget = "锁定目标"
    case addCorrection = "AdjustTrack 修正"
    case markExclusion = "排除僚机/遮挡区"

    var id: String { rawValue }
}

enum ViewportPreviewMode: String, CaseIterable, Identifiable {
    case original = "原片"
    case stabilized = "防抖预览"
    case splitCompare = "分屏对比"

    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case track = "① 选片与追踪"
    case stabilize = "② 防抖调优"
    case export = "③ 导出 Log"

    var id: String { rawValue }
}

enum StabilizationQuickPreset {
    case airshowPan
    case ultraSmooth
    case lockDown
}

@MainActor
final class WorkspaceViewModel: ObservableObject {

    // MARK: - Video & Preview State
    @Published var metadata: VideoMetadata?
    @Published var currentFrameIndex: Int = 0
    @Published var currentPreviewImage: CGImage?
    @Published var isPlaying: Bool = false
    @Published var logPreviewAssist: LogPreviewAssistMode = .off {
        didSet { reloadCurrentFrame() }
    }
    @Published var previewMode: ViewportPreviewMode = .original
    @Published var splitRatio: Double = 0.5
    @Published var showCropGuide: Bool = true
    @Published var showTrajectoryHUD: Bool = true

    // MARK: - Trim Range (入点 / 出点 截取片段)
    @Published var trimStartFrame: Int = 0
    @Published var trimEndFrame: Int = 0
    @Published var loopTrimRangeOnly: Bool = true

    // MARK: - Interaction & Tracking State
    @Published var activeTool: CanvasInteractionTool = .pickTarget
    @Published var activeTab: InspectorTab = .track
    @Published var trackingEngine: TrackingEngineMode = .aeroMaskHybrid
    @Published var enableANEMask: Bool = true
    @Published var trackingMaxWidth: Int = 1280

    @Published var keyframes: [TrackKeyframe] = []
    @Published var exclusionZones: [ExclusionZone] = []
    @Published var trackedSamples: [TrackSample] = []

    @Published var isTracking: Bool = false
    @Published var trackingProgress: Double = 0
    @Published var trackingStatusText: String = ""

    // MARK: - Stabilization State
    @Published var stabConfig: StabilizationConfig = StabilizationConfig() {
        didSet { recomputeStabilization() }
    }
    @Published var solution: StabilizationSolution?

    // MARK: - Export State
    @Published var exportConfig: ExportConfig = ExportConfig()
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportFPS: Double = 0
    @Published var exportStatusText: String = ""
    @Published var lastExportReport: ExportVerificationReport?
    @Published var showExportSheet: Bool = false
    @Published var showSAM2Sheet: Bool = false

    // MARK: - Banners & Alerts
    @Published var errorMessage: String?
    @Published var toastMessage: String?

    private var frameStore: PreviewFrameStore?
    private var activeTracker: AircraftTracker?
    private var activeExporter: LogExportEngine?

    // Clock-synchronized playback & coalesced scrubbing state
    private var playbackTimer: Timer?
    private var playOriginTime: CFTimeInterval = 0
    private var playOriginFrame: Int = 0
    private var isPlaybackCatchingUp: Bool = false
    private let frameDecodeQueue = DispatchQueue(label: "AeroStab.FrameDecode", qos: .userInteractive)
    private var pendingSeekFrame: Int?
    private var isSeekWorkerActive: Bool = false

    // MARK: - Computed Helpers

    var totalFrames: Int {
        max(1, metadata?.estimatedFrameCount ?? 1)
    }

    var isTrimmed: Bool {
        metadata != nil && (trimStartFrame > 0 || trimEndFrame < max(0, totalFrames - 1))
    }

    var trimFrameCount: Int {
        max(1, trimEndFrame - trimStartFrame + 1)
    }

    var trimSummaryText: String {
        guard let meta = metadata else { return "" }
        let dur = Double(trimFrameCount) / max(1.0, meta.fps)
        return String(format: "%04d–%04d (%d 帧 • %.2fs)", trimStartFrame, trimEndFrame, trimFrameCount, dur)
    }

    var activeSamplesInTrimRange: [TrackSample] {
        guard !trackedSamples.isEmpty else { return [] }
        return trackedSamples.filter { $0.frameIndex >= trimStartFrame && $0.frameIndex <= trimEndFrame }
    }

    var currentTrackSample: TrackSample? {
        guard !trackedSamples.isEmpty else { return nil }
        let baseIdx = trackedSamples[0].frameIndex
        let local = currentFrameIndex - baseIdx
        if local >= 0 && local < trackedSamples.count && trackedSamples[local].frameIndex == currentFrameIndex {
            return trackedSamples[local]
        }
        return trackedSamples.first(where: { $0.frameIndex == currentFrameIndex })
    }

    var currentStabFrame: StabilizationFrame? {
        solution?.frame(atSourceIndex: currentFrameIndex)
    }

    var currentTimecodeString: String {
        timecodeString(for: currentFrameIndex)
    }

    func timecodeString(for frameIndex: Int) -> String {
        guard let meta = metadata else { return "00:00.00" }
        let sec = Double(max(0, frameIndex)) / max(1.0, meta.fps)
        let mins = Int(sec) / 60
        let rem = sec - Double(mins * 60)
        return String(format: "%02d:%05.2f", mins, rem)
    }

    var averageConfidence: Double {
        let active = activeSamplesInTrimRange
        guard !active.isEmpty else { return 0 }
        let sum = active.reduce(0.0) { $0 + $1.confidence }
        return sum / Double(active.count)
    }

    // MARK: - Video Loading

    func openVideoDialog() {
        let panel = NSOpenPanel()
        panel.title = "选择航展视频素材 (支持 10-bit Log MOV / MP4 / MXF)"
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, UTType(filenameExtension: "mxf") ?? .movie, UTType(filenameExtension: "mkv") ?? .movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            loadVideo(url: url)
        }
    }

    func loadVideo(url: URL) {
        stopPlayback()
        frameStore?.clearCache()
        errorMessage = nil
        lastExportReport = nil

        do {
            let meta = try VideoProbeService.probe(url: url)
            self.metadata = meta
            let store = PreviewFrameStore(metadata: meta)
            self.frameStore = store
            self.currentFrameIndex = 0
            self.trimStartFrame = 0
            self.trimEndFrame = max(0, meta.estimatedFrameCount - 1)
            self.keyframes = []
            self.exclusionZones = []
            self.trackedSamples = []
            self.solution = nil
            self.previewMode = .original
            self.activeTool = .pickTarget
            self.activeTab = .track

            // Auto-select sensible default monitoring assist (preview only!) and matching Log export preset
            self.logPreviewAssist = meta.detectedLogProfile.suggestedPreviewAssist
            if meta.chromaSubsampling == "4:4:4" && meta.bitDepth >= 12 {
                self.exportConfig.preset = .prores4444
            } else if meta.chromaSubsampling == "4:2:2" || meta.isHighBitDepthOrLog {
                self.exportConfig.preset = .prores422HQ
            }

            // Default smooth window ~ 0.75s scaled to clip FPS
            self.stabConfig.smoothWindowFrames = max(15, min(120, round(meta.fps * 0.75)))

            reloadCurrentFrame()
            // Warm up first ~3 seconds in background immediately so pressing Play is instant!
            store.setPlayheadHint(0)
            store.ensurePrefetchStream(fromFrame: 0, throughFrame: min(trimEndFrame, 180))
            showToast("已载入 \(url.lastPathComponent) — \(meta.colorSummaryBadge)")
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    // MARK: - Trim Range Controls (截取中间一段)

    func setTrimInToCurrent() {
        guard metadata != nil else { return }
        setTrimStart(currentFrameIndex)
        showToast("已设入点 [ 帧 \(trimStartFrame) (\(timecodeString(for: trimStartFrame)))")
    }

    func setTrimOutToCurrent() {
        guard metadata != nil else { return }
        setTrimEnd(currentFrameIndex)
        showToast("已设出点 ] 帧 \(trimEndFrame) (\(timecodeString(for: trimEndFrame)))")
    }

    func setTrimStart(_ frame: Int) {
        guard metadata != nil else { return }
        let maxStart = max(0, trimEndFrame - 1)
        let clamped = max(0, min(maxStart, frame))
        if clamped != trimStartFrame {
            trimStartFrame = clamped
            onTrimRangeChanged()
        }
    }

    func setTrimEnd(_ frame: Int) {
        guard metadata != nil else { return }
        let minEnd = min(max(0, totalFrames - 1), trimStartFrame + 1)
        let clamped = max(minEnd, min(max(0, totalFrames - 1), frame))
        if clamped != trimEndFrame {
            trimEndFrame = clamped
            onTrimRangeChanged()
        }
    }

    func resetTrimRange() {
        guard metadata != nil else { return }
        trimStartFrame = 0
        trimEndFrame = max(0, totalFrames - 1)
        onTrimRangeChanged()
        showToast("已重置为整段素材 (0–\(trimEndFrame))")
    }

    private func onTrimRangeChanged() {
        if trackedSamples.isEmpty {
            solution = nil
            return
        }
        guard let firstTracked = trackedSamples.first?.frameIndex,
              let lastTracked = trackedSamples.last?.frameIndex else {
            solution = nil
            return
        }
        if trimStartFrame >= firstTracked && trimEndFrame <= lastTracked {
            recomputeStabilization()
        } else {
            // Trim expanded outside previously tracked frames -> require re-tracking new bounds
            solution = nil
        }
    }

    // MARK: - Smooth Playback & Instant Click-to-Seek

    func seek(to frame: Int) {
        guard metadata != nil else { return }
        let clamped = max(0, min(totalFrames - 1, frame))
        currentFrameIndex = clamped
        frameStore?.setPlayheadHint(clamped)
        if isPlaying {
            playOriginTime = CACurrentMediaTime()
            playOriginFrame = clamped
        }
        reloadCurrentFrame()
    }

    func stepFrame(_ delta: Int) {
        stopPlayback()
        seek(to: currentFrameIndex + delta)
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            startPlayback()
        }
    }

    func startPlayback() {
        guard let meta = metadata, let store = frameStore else { return }

        let rangeStart = loopTrimRangeOnly ? trimStartFrame : 0
        let rangeEnd = loopTrimRangeOnly ? trimEndFrame : max(0, totalFrames - 1)
        guard rangeEnd >= rangeStart else { return }

        if currentFrameIndex < rangeStart || currentFrameIndex >= rangeEnd {
            currentFrameIndex = rangeStart
        }

        isPlaying = true
        isPlaybackCatchingUp = false
        playOriginTime = CACurrentMediaTime()
        playOriginFrame = currentFrameIndex

        store.setPlayheadHint(currentFrameIndex)
        store.ensurePrefetchStream(fromFrame: currentFrameIndex, throughFrame: rangeEnd)

        let tickInterval = 1.0 / min(60.0, max(24.0, meta.fps))
        playbackTimer?.invalidate()
        let timer = Timer(timeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.advancePlaybackTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }

    private func advancePlaybackTick() {
        guard isPlaying, let meta = metadata, let store = frameStore else { return }

        let rangeStart = loopTrimRangeOnly ? trimStartFrame : 0
        let rangeEnd = loopTrimRangeOnly ? trimEndFrame : max(0, totalFrames - 1)
        let rangeLen = max(1, rangeEnd - rangeStart + 1)

        let now = CACurrentMediaTime()
        let elapsed = max(0.0, now - playOriginTime)
        let frameAdvance = Int(floor(elapsed * meta.fps))
        let offset = ((playOriginFrame - rangeStart) + frameAdvance) % rangeLen
        let targetFrame = rangeStart + max(0, offset)

        store.setPlayheadHint(targetFrame)

        // Wrap prefetcher cleanly back to rangeStart when nearing loop end
        if rangeEnd - targetFrame < 24 {
            store.ensurePrefetchStream(fromFrame: rangeStart, throughFrame: rangeEnd)
        } else {
            store.ensurePrefetchStream(fromFrame: targetFrame, throughFrame: rangeEnd)
        }

        // Fast zero-latency cache hit path!
        if let cached = store.cachedPreviewImage(frameIndex: targetFrame, logAssist: logPreviewAssist) {
            if currentFrameIndex != targetFrame {
                currentFrameIndex = targetFrame
                currentPreviewImage = cached
            }
            return
        }

        // Cache miss (cold-start or rapid wrap): decode single frame without piling up queue
        guard !isPlaybackCatchingUp else { return }
        isPlaybackCatchingUp = true
        let assist = logPreviewAssist
        frameDecodeQueue.async { [weak self] in
            let img = store.loadPreviewImage(frameIndex: targetFrame, logAssist: assist)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isPlaybackCatchingUp = false
                guard self.isPlaying else { return }
                if let img {
                    self.currentFrameIndex = targetFrame
                    self.currentPreviewImage = img
                    // Re-anchor wall clock if cold decode took >1 frame so we don't skip frames!
                    self.playOriginTime = CACurrentMediaTime()
                    self.playOriginFrame = targetFrame
                }
            }
        }
    }

    func stopPlayback() {
        isPlaying = false
        isPlaybackCatchingUp = false
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    func reloadCurrentFrame() {
        guard let store = frameStore else { return }
        let frame = currentFrameIndex
        let assist = logPreviewAssist

        // Instant zero-latency update when frame is already in RAM cache
        if let cached = store.cachedPreviewImage(frameIndex: frame, logAssist: assist) {
            currentPreviewImage = cached
            return
        }

        // Coalesced scrubbing: always decode only the latest requested frame, never backlog!
        pendingSeekFrame = frame
        guard !isSeekWorkerActive else { return }
        isSeekWorkerActive = true

        frameDecodeQueue.async { [weak self] in
            while true {
                var targetFrame: Int?
                var targetAssist: LogPreviewAssistMode = .off
                DispatchQueue.main.sync { [weak self] in
                    guard let self else { return }
                    targetFrame = self.pendingSeekFrame
                    self.pendingSeekFrame = nil
                    targetAssist = self.logPreviewAssist
                }
                guard let f = targetFrame else { break }

                let img = store.loadPreviewImage(frameIndex: f, logAssist: targetAssist)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if let img, self.pendingSeekFrame == nil {
                        self.currentPreviewImage = img
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isSeekWorkerActive = false
                if let leftover = self.pendingSeekFrame {
                    self.pendingSeekFrame = nil
                    self.seek(to: leftover)
                } else if !self.isPlaying {
                    // Gently pre-buffer 45 frames ahead of paused cursor for instant step/play
                    let lookaheadEnd = min(self.trimEndFrame, self.currentFrameIndex + 45)
                    store.ensurePrefetchStream(fromFrame: self.currentFrameIndex, throughFrame: lookaheadEnd)
                }
            }
        }
    }

    // MARK: - Target Selection, AdjustTrack Keyframes & Exclusion Zones

    func setTargetBox(centerX: Double, centerY: Double, boxW: Double, boxH: Double, isCorrection: Bool) {
        guard let meta = metadata else { return }
        let cx = max(4, min(Double(meta.width - 5), centerX))
        let cy = max(4, min(Double(meta.height - 5), centerY))
        let bw = max(36, min(Double(meta.width) * 0.6, boxW))
        let bh = max(36, min(Double(meta.height) * 0.6, boxH))

        if currentFrameIndex < trimStartFrame || currentFrameIndex > trimEndFrame {
            showToast("提示：当前帧不在截取区间 [\(trimStartFrame)–\(trimEndFrame)] 内")
        }

        if !isCorrection {
            if trackedSamples.isEmpty {
                keyframes = [TrackKeyframe(
                    frameIndex: currentFrameIndex,
                    centerX: cx, centerY: cy,
                    boxWidth: bw, boxHeight: bh,
                    isCorrection: false
                )]
            } else {
                upsertKeyframe(TrackKeyframe(
                    frameIndex: currentFrameIndex,
                    centerX: cx, centerY: cy,
                    boxWidth: bw, boxHeight: bh,
                    isCorrection: true
                ))
            }
        } else {
            upsertKeyframe(TrackKeyframe(
                frameIndex: currentFrameIndex,
                centerX: cx, centerY: cy,
                boxWidth: bw, boxHeight: bh,
                isCorrection: true
            ))
            activeTool = .pickTarget
            showToast("已添加第 \(currentFrameIndex) 帧修正点，点击右侧「根据修正点重算」即可更新轨迹")
        }
    }

    func applyQuickPreset(_ preset: StabilizationQuickPreset) {
        let fps = max(24.0, metadata?.fps ?? 60.0)
        switch preset {
        case .airshowPan:
            stabConfig.mode = .smoothSpring
            stabConfig.kernel = .gaussian
            stabConfig.smoothWindowFrames = max(20, min(90, round(fps * 0.75)))
            stabConfig.smoothStrength = 1.0
            stabConfig.enableMaxCropLimit = true
            stabConfig.maxCropPercent = 10.0
            stabConfig.cropMode = .autoStatic
            showToast("已应用「航展跟拍推荐」预设（低裁切、自然跟拍运镜）")
        case .ultraSmooth:
            stabConfig.mode = .smoothSpring
            stabConfig.kernel = .gaussian
            stabConfig.smoothWindowFrames = max(45, min(140, round(fps * 1.4)))
            stabConfig.smoothStrength = 1.0
            stabConfig.enableMaxCropLimit = true
            stabConfig.maxCropPercent = 15.0
            stabConfig.cropMode = .autoStatic
            showToast("已应用「极限丝滑」预设（强力过滤超长焦抖动）")
        case .lockDown:
            stabConfig.mode = .lockDown
            stabConfig.lockToFrameCenter = false
            stabConfig.cropMode = .autoStatic
            showToast("已应用「死锁居中」预设（将战机稳稳锁定在构图位）")
        }
    }

    private func upsertKeyframe(_ kf: TrackKeyframe) {
        if let idx = keyframes.firstIndex(where: { $0.frameIndex == kf.frameIndex }) {
            var existing = kf
            existing.negativePoints = keyframes[idx].negativePoints
            keyframes[idx] = existing
        } else {
            keyframes.append(kf)
            keyframes.sort { $0.frameIndex < $1.frameIndex }
        }
    }

    func addNegativeWingmanPoint(x: Double, y: Double) {
        if let idx = keyframes.firstIndex(where: { $0.frameIndex == currentFrameIndex }) {
            keyframes[idx].negativePoints.append(CGPoint(x: x, y: y))
            showToast("已在第 \(currentFrameIndex) 帧标记僚机排除点")
        } else if !keyframes.isEmpty {
            keyframes[0].negativePoints.append(CGPoint(x: x, y: y))
            showToast("已添加僚机排除点")
        } else {
            showToast("请先点击锁定目标战机，再标记僚机排除区")
        }
    }

    func addExclusionZone(rect: CGRect) {
        guard rect.width >= 12 && rect.height >= 12 else { return }
        let start = max(0, currentFrameIndex - 15)
        let end = min(totalFrames - 1, currentFrameIndex + 30)
        exclusionZones.append(ExclusionZone(startFrame: start, endFrame: end, rect: rect))
        showToast("已添加遮挡排除区 (帧 \(start)–\(end))")
    }

    func removeKeyframe(_ kf: TrackKeyframe) {
        keyframes.removeAll { $0.id == kf.id }
    }

    func clearExclusions() {
        exclusionZones.removeAll()
        for i in keyframes.indices {
            keyframes[i].negativePoints.removeAll()
        }
        showToast("已清除全部排除区与负提示点")
    }

    // MARK: - Tracking Execution (Respects Trim Range)

    func startTracking() {
        guard let meta = metadata else { return }
        let activeKFs = keyframes.filter { $0.frameIndex >= trimStartFrame && $0.frameIndex <= trimEndFrame }
        guard !activeKFs.isEmpty else {
            if keyframes.isEmpty {
                errorMessage = "请先在视频画面中点击或框选目标战斗机。"
            } else {
                errorMessage = "当前截取区间 [帧 \(trimStartFrame)–\(trimEndFrame)] 内没有锁定点，请在该区间内点击战机锁定目标。"
            }
            return
        }
        stopPlayback()
        frameStore?.stopPrefetchStream()
        errorMessage = nil
        isTracking = true
        trackingProgress = 0
        trackingStatusText = "初始化追踪引擎..."

        let tracker = AircraftTracker()
        self.activeTracker = tracker

        let kfs = activeKFs
        let excl = self.exclusionZones
        let engine = self.trackingEngine
        let tStart = self.trimStartFrame
        let tEnd = self.trimEndFrame
        let maxW = self.trackingMaxWidth
        let useANE = self.enableANEMask

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let samples = try tracker.trackClip(
                    metadata: meta,
                    keyframes: kfs,
                    exclusionZones: excl,
                    engine: engine,
                    trimStartFrame: tStart,
                    trimEndFrame: tEnd,
                    trackingMaxWidth: maxW,
                    enableANEMask: useANE,
                    onProgress: { prog in
                        Task { @MainActor [weak self] in
                            self?.trackingProgress = prog.fraction
                            self?.trackingStatusText = prog.stageText
                        }
                    }
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.trackedSamples = samples
                    self.isTracking = false
                    self.activeTracker = nil
                    self.recomputeStabilization()
                    self.previewMode = .stabilized
                    self.activeTab = .stabilize
                    if self.currentFrameIndex < self.trimStartFrame || self.currentFrameIndex > self.trimEndFrame {
                        self.seek(to: self.trimStartFrame)
                    }
                    let coasted = samples.filter { $0.isCoasting }.count
                    self.showToast("追踪完成 (\(samples.count) 帧 • 惯性滑行 \(coasted) 帧) — 已切换至防抖实时预览")
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isTracking = false
                    self.activeTracker = nil
                    if case AeroError.cancelled = error {
                        self.showToast("已取消追踪")
                    } else {
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func cancelTracking() {
        activeTracker?.cancel()
    }

    // MARK: - Real-Time Smoothing & Auto-Crop

    func recomputeStabilization() {
        guard let meta = metadata else {
            solution = nil
            return
        }
        let slice = activeSamplesInTrimRange
        guard !slice.isEmpty else {
            solution = nil
            return
        }
        solution = TrajectorySmoother.solve(
            samples: slice,
            metadata: meta,
            config: stabConfig
        )
    }

    // MARK: - 10-bit Log Video Export

    func beginExportWithSavePanel() {
        guard let meta = metadata, let sol = solution, !sol.frames.isEmpty else {
            errorMessage = "请先完成目标追踪，再导出防抖视频。"
            return
        }
        stopPlayback()
        frameStore?.stopPrefetchStream()

        let panel = NSSavePanel()
        panel.title = isTrimmed ? "导出截取片段原始 Log 防抖视频 (帧 \(sol.trimStartFrame)–\(sol.trimEndFrame))" : "导出未经还原的原始 Log 防抖视频"
        let ext = exportConfig.preset.isProRes ? "mov" : exportConfig.containerExtension
        let stem = meta.url.deletingPathExtension().lastPathComponent
        let tag = exportConfig.preset.isProRes ? "AeroStab_Log_ProRes" : "AeroStab_Log_H265_10bit"
        let trimSuffix = isTrimmed ? "_f\(sol.trimStartFrame)-\(sol.trimEndFrame)" : ""
        panel.nameFieldStringValue = "\(stem)_\(tag)\(trimSuffix).\(ext)"
        panel.allowedContentTypes = ext == "mp4" ? [.mpeg4Movie] : [.quickTimeMovie]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        startExport(to: outURL, metadata: meta, solution: sol)
    }

    private func startExport(to outputURL: URL, metadata: VideoMetadata, solution: StabilizationSolution) {
        errorMessage = nil
        lastExportReport = nil
        isExporting = true
        exportProgress = 0
        exportFPS = 0
        exportStatusText = "准备 10-bit Log 纯平移渲染管线..."
        showExportSheet = true

        let exporter = LogExportEngine()
        self.activeExporter = exporter
        let cfg = self.exportConfig

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let report = try exporter.export(
                    metadata: metadata,
                    solution: solution,
                    config: cfg,
                    outputURL: outputURL,
                    onProgress: { prog in
                        Task { @MainActor [weak self] in
                            self?.exportProgress = prog.fraction
                            self?.exportFPS = prog.fps
                            self?.exportStatusText = prog.stageText
                        }
                    }
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isExporting = false
                    self.activeExporter = nil
                    self.exportProgress = 1.0
                    self.lastExportReport = report
                    self.exportStatusText = "导出并校验完成！"
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isExporting = false
                    self.activeExporter = nil
                    if case AeroError.cancelled = error {
                        self.showExportSheet = false
                        self.showToast("已取消导出")
                    } else {
                        self.showExportSheet = false
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func cancelExport() {
        activeExporter?.cancel()
    }

    // MARK: - DaVinci Resolve Fusion & Telemetry Export

    func copyFusionMacroToClipboard() {
        guard let meta = metadata, let sol = solution, !sol.frames.isEmpty else {
            errorMessage = "请先完成目标追踪。"
            return
        }
        FusionExporter.copyFusionNodeToClipboard(metadata: meta, solution: sol)
        showToast("已复制 DaVinci Resolve Fusion 纯平移节点，在 Fusion 节点区按 ⌘V 即可粘贴！")
    }

    func saveFusionMacroFile() {
        guard let meta = metadata, let sol = solution, !sol.frames.isEmpty else {
            errorMessage = "请先完成目标追踪。"
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出 DaVinci Resolve Fusion .setting 节点文件"
        let stem = meta.url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem)_AeroStab_TranslationOnly.setting"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            let content = FusionExporter.generateFusionSetting(metadata: meta, solution: sol)
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                showToast("已导出 Fusion .setting 文件：\(url.lastPathComponent)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func saveCSVTelemetry() {
        guard let meta = metadata, let sol = solution, !sol.frames.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "导出轨迹遥测 CSV"
        let stem = meta.url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem)_AeroStab_Telemetry.csv"
        if panel.runModal() == .OK, let url = panel.url {
            let csv = FusionExporter.generateCSV(solution: sol)
            do {
                try csv.write(to: url, atomically: true, encoding: .utf8)
                showToast("已导出轨迹 CSV：\(url.lastPathComponent)")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.toastMessage == message {
                self.toastMessage = nil
            }
        }
    }
}
