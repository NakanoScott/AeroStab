import SwiftUI
import AppKit
import CAeroCore

@main
struct AeroStabLauncher {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--self-test") {
            let exitCode = AeroStabSelfTest.run(args: args)
            exit(exitCode)
        }
        AeroStabApp.main()
    }
}

struct AeroStabApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var vm = WorkspaceViewModel()

    var body: some Scene {
        WindowGroup("AeroStab — 超长焦航展纯平移防抖 & 10-bit Log 工作站") {
            MainWorkspaceView(vm: vm)
                .frame(minWidth: 1140, minHeight: 720)
                .onAppear {
                    // Support passing a video file path on launch or Open With from Finder
                    if let path = appDelegate.pendingOpenURL {
                        vm.loadVideo(url: path)
                        appDelegate.pendingOpenURL = nil
                    }
                    appDelegate.onOpenFile = { url in
                        Task { @MainActor in
                            vm.loadVideo(url: url)
                        }
                    }
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1400, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开航展视频素材...") {
                    vm.openVideoDialog()
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("导出原始 Log 防抖视频...") {
                    vm.beginExportWithSavePanel()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(vm.solution == nil || vm.isExporting)

                Button("复制 DaVinci Fusion 纯平移节点") {
                    vm.copyFusionMacroToClipboard()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(vm.solution == nil)
            }

            CommandMenu("播放与追踪") {
                Button(vm.isPlaying ? "暂停" : "播放") {
                    vm.togglePlayback()
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(vm.metadata == nil)

                Button("上一帧") { vm.stepFrame(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(vm.metadata == nil)

                Button("下一帧") { vm.stepFrame(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(vm.metadata == nil)

                Divider()

                Button("设为截取入点 [") { vm.setTrimInToCurrent() }
                    .keyboardShortcut("i", modifiers: [])
                    .disabled(vm.metadata == nil)

                Button("设为截取出点 ]") { vm.setTrimOutToCurrent() }
                    .keyboardShortcut("o", modifiers: [])
                    .disabled(vm.metadata == nil)

                Button("跳至入点") { vm.seek(to: vm.trimStartFrame) }
                    .keyboardShortcut("[", modifiers: [])
                    .disabled(vm.metadata == nil)

                Button("跳至出点") { vm.seek(to: vm.trimEndFrame) }
                    .keyboardShortcut("]", modifiers: [])
                    .disabled(vm.metadata == nil)

                Button("重置截取全片") { vm.resetTrimRange() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!vm.isTrimmed)

                Divider()

                Button("开始目标追踪") {
                    vm.startTracking()
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(vm.metadata == nil || vm.keyframes.isEmpty || vm.isTracking)

                Button("配置 SAM 2 Python MPS 环境...") {
                    vm.showSAM2Sheet = true
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var pendingOpenURL: URL?
    var onOpenFile: ((URL) -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        if let handler = onOpenFile {
            handler(first)
        } else {
            pendingOpenURL = first
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

// MARK: - Automated End-to-End Pipeline Self-Test (`AeroStab --self-test <video> <outDir>`)

enum AeroStabSelfTest {
    static func run(args: [String]) -> Int32 {
        guard let idx = args.firstIndex(of: "--self-test"), args.count > idx + 2 else {
            fputs("Usage: AeroStab --self-test <inputVideoPath> <outputDir> [anchorX anchorY]\n", stderr)
            return 2
        }
        let inputURL = URL(fileURLWithPath: args[idx + 1])
        let outDir = URL(fileURLWithPath: args[idx + 2])
        let anchorX = args.count > idx + 3 ? (Double(args[idx + 3]) ?? 640.0) : 640.0
        let anchorY = args.count > idx + 4 ? (Double(args[idx + 4]) ?? 360.0) : 360.0

        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

            print("[1/5] Probing input 10-bit Log clip: \(inputURL.lastPathComponent)"); fflush(stdout)
            let meta = try VideoProbeService.probe(url: inputURL)
            print("      \(meta.resolutionString) @ \(meta.rationalFPSString) fps, pix_fmt=\(meta.pixFmt), bitDepth=\(meta.bitDepth), primaries=\(meta.colorPrimaries ?? "nil"), trc=\(meta.colorTransfer ?? "nil"), space=\(meta.colorSpace ?? "nil"), range=\(meta.colorRange ?? "nil"), log=\(meta.detectedLogProfile.rawValue)")

            print("[2/5] Running AeroMask Hybrid Tracking (roll + wingman + occlusion resilience)...")
            let kf = TrackKeyframe(frameIndex: 0, centerX: anchorX, centerY: anchorY, boxWidth: 110, boxHeight: 70)
            let tracker = AircraftTracker()
            let samples = try tracker.trackClip(
                metadata: meta,
                keyframes: [kf],
                exclusionZones: [],
                engine: .aeroMaskHybrid,
                trackingMaxWidth: 1280,
                enableANEMask: true,
                onProgress: { _ in }
            )
            let avgConf = samples.reduce(0.0) { $0 + $1.confidence } / Double(max(1, samples.count))
            let coasted = samples.filter(\.isCoasting).count
            print(String(format: "      Tracked %d frames | avgConf=%.2f | coasted=%d", samples.count, avgConf, coasted))

            print("[3/5] Computing Pure Translation-Only Smooth Spring Stabilization...")
            var stabCfg = StabilizationConfig()
            stabCfg.mode = .smoothSpring
            stabCfg.kernel = .gaussian
            stabCfg.smoothWindowFrames = 30
            stabCfg.enableMaxCropLimit = true
            stabCfg.maxCropPercent = 12.0
            let solution = TrajectorySmoother.solve(samples: samples, metadata: meta, config: stabCfg)
            print(String(format: "      appliedScale=%.4fx | crop=%.2f%% | maxDX=%.1fpx | maxDY=%.1fpx | rmsRemoved=%.1fpx | edgeClamped=%d",
                         solution.appliedScale, solution.cropPercent, solution.maxAbsDX, solution.maxAbsDY, solution.rmsShakeRemovedPx, solution.edgeClampedFrameCount))

            // Export CSV & Fusion .setting
            let csvURL = outDir.appendingPathComponent("telemetry.csv")
            try FusionExporter.generateCSV(solution: solution).write(to: csvURL, atomically: true, encoding: .utf8)
            let fusionURL = outDir.appendingPathComponent("AeroStab_TranslationOnly.setting")
            try FusionExporter.generateFusionSetting(metadata: meta, solution: solution).write(to: fusionURL, atomically: true, encoding: .utf8)
            print("      Wrote Fusion macro & CSV telemetry.")

            let exporter = LogExportEngine()

            print("[4/5] Exporting Raw Log ProRes 422 HQ (10-bit 4:2:2)...")
            var proresCfg = ExportConfig()
            proresCfg.preset = .prores422HQ
            let proresURL = outDir.appendingPathComponent("out_prores422hq_log.mov")
            let proresReport = try exporter.export(metadata: meta, solution: solution, config: proresCfg, outputURL: proresURL, onProgress: { _ in })
            print("      ProRes Verified: codec=\(proresReport.verifiedCodec) profile=\(proresReport.verifiedProfile) pix_fmt=\(proresReport.verifiedPixFmt) bits=\(proresReport.verifiedBitDepth) primaries=\(proresReport.verifiedColorPrimaries) trc=\(proresReport.verifiedColorTransfer) space=\(proresReport.verifiedColorSpace) frames=\(proresReport.frameCount)")

            print("[5/5] Exporting Raw Log H.265 10-bit 4:2:2 Master (hvc1)...")
            var hevcCfg = ExportConfig()
            hevcCfg.preset = .hevc10Bit422
            hevcCfg.hevcCRF = 12
            hevcCfg.hevcSpeedPreset = "veryfast"
            let hevcURL = outDir.appendingPathComponent("out_hevc10bit422_log.mov")
            let hevcReport = try exporter.export(metadata: meta, solution: solution, config: hevcCfg, outputURL: hevcURL, onProgress: { _ in })
            print("      H.265 Verified: codec=\(hevcReport.verifiedCodec) profile=\(hevcReport.verifiedProfile) pix_fmt=\(hevcReport.verifiedPixFmt) bits=\(hevcReport.verifiedBitDepth) primaries=\(hevcReport.verifiedColorPrimaries) trc=\(hevcReport.verifiedColorTransfer) space=\(hevcReport.verifiedColorSpace) range=\(hevcReport.verifiedColorRange) frames=\(hevcReport.frameCount)")

            // [6/6] Middle-segment Trim Range test (frames 20...95 -> 76 frames) + PreviewFrameStore streaming test
            if meta.estimatedFrameCount >= 100 && samples.count >= 96 {
                let trimStart = 20
                let trimEnd = 95
                let s20 = samples[trimStart]
                let trimKF = TrackKeyframe(frameIndex: trimStart, centerX: s20.rawX, centerY: s20.rawY, boxWidth: s20.boxWidth, boxHeight: s20.boxHeight)
                let trimSamples = try tracker.trackClip(
                    metadata: meta,
                    keyframes: [trimKF],
                    exclusionZones: [],
                    engine: .aeroMaskHybrid,
                    trimStartFrame: trimStart,
                    trimEndFrame: trimEnd,
                    trackingMaxWidth: 1280,
                    enableANEMask: true,
                    onProgress: { _ in }
                )
                let trimSol = TrajectorySmoother.solve(samples: trimSamples, metadata: meta, config: stabCfg)
                let trimURL = outDir.appendingPathComponent("out_trimmed_prores_log.mov")
                let trimReport = try exporter.export(metadata: meta, solution: trimSol, config: proresCfg, outputURL: trimURL, onProgress: { _ in })
                let trimFusion = FusionExporter.generateFusionSetting(metadata: meta, solution: trimSol)
                try trimFusion.write(to: outDir.appendingPathComponent("AeroStab_Trimmed.setting"), atomically: true, encoding: .utf8)
                print("      Trim Test (f20..95) Verified: tracked=\(trimSamples.count) frames, exported=\(trimReport.frameCount) frames, pix_fmt=\(trimReport.verifiedPixFmt)")

                // Also benchmark PreviewFrameStore sequential prefetcher throughput
                let store = PreviewFrameStore(metadata: meta)
                let t0 = Date()
                store.setPlayheadHint(trimStart)
                store.ensurePrefetchStream(fromFrame: trimStart, throughFrame: trimEnd)
                var loaded = 0
                for f in trimStart...trimEnd {
                    if store.loadPreviewImage(frameIndex: f, logAssist: .sLog3) != nil {
                        loaded += 1
                    }
                }
                let dt = max(0.001, Date().timeIntervalSince(t0))
                print(String(format: "      PreviewFrameStore Playback Benchmark: %d/%d frames ready in %.2fs (%.1f fps)", loaded, trimEnd - trimStart + 1, dt, Double(loaded) / dt))
            }

            print("SELF-TEST PASSED!")
            return 0
        } catch {
            fputs("SELF-TEST FAILED: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
