import SwiftUI
import AppKit

struct ExportSheetView: View {
    @ObservedObject var vm: WorkspaceViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: vm.isExporting ? "film.stack" : "checkmark.seal.fill")
                    .font(.system(size: 22))
                    .foregroundColor(vm.isExporting ? .cyan : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.isExporting ? "正在渲染 10-bit 原始 Log 防抖视频..." : "导出完成 • 原始 Log 校验通过")
                        .font(.system(size: 16, weight: .bold))
                    Text("纯 X/Y 平移零扭曲 • 零 LUT 还原 • 原样保留色彩与宽容度")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            if vm.isExporting {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: vm.exportProgress)
                        .tint(.cyan)
                    HStack {
                        Text(vm.exportStatusText)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "%.0f%% • %.1f fps", vm.exportProgress * 100, vm.exportFPS))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(.cyan)
                    }
                }
                .padding(14)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Spacer()
                    Button("取消导出", role: .destructive) {
                        vm.cancelExport()
                    }
                }
            } else if let report = vm.lastExportReport {
                VStack(alignment: .leading, spacing: 8) {
                    reportRow("输出文件", report.outputURL.lastPathComponent)
                    reportRow("实际编码器", report.actualEncoderUsed)
                    reportRow("校验编码 / Profile", "\(report.verifiedCodec.uppercased()) • \(report.verifiedProfile)")
                    reportRow("校验像素格式 / 位深", "\(report.verifiedPixFmt) (\(report.verifiedBitDepth)-bit)", accent: .green)
                    reportRow("色彩标签 (Primaries / TRC / Space)", "\(report.verifiedColorPrimaries) / \(report.verifiedColorTransfer) / \(report.verifiedColorSpace)", accent: .orange)
                    reportRow("动态范围 (Color Range)", report.verifiedColorRange)
                    reportRow("防抖缩放 / 裁切", String(format: "%.3fx (%.1f%%) • 纯平移无旋转", report.appliedScale, report.cropPercent))
                    reportRow("文件大小 / 耗时", "\(report.formattedFileSize) • \(String(format: "%.1fs", report.elapsedSeconds)) (\(report.frameCount) 帧)")

                    if let notice = report.fallbackNotice {
                        Divider()
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([report.outputURL])
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("完成") {
                        vm.showExportSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
        .preferredColorScheme(.dark)
    }

    private func reportRow(_ label: String, _ value: String, accent: Color = .white) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .frame(width: 175, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(accent)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}
