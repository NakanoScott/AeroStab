import SwiftUI

struct MainWorkspaceView: View {
    @ObservedObject var vm: WorkspaceViewModel

    var body: some View {
        VStack(spacing: 0) {
            studioTopBar

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ViewportCanvasView(vm: vm)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    TelemetryTimelineView(vm: vm)
                }

                InspectorSidebarView(vm: vm)
            }
        }
        .background(Color(red: 0.055, green: 0.062, blue: 0.078))
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if let toast = vm.toastMessage {
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.12, green: 0.15, blue: 0.20).opacity(0.96), in: Capsule())
                    .overlay(Capsule().stroke(Color.cyan.opacity(0.55), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .padding(.top, 58)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .alert("操作提示", isPresented: Binding(
            get: { vm.errorMessage != nil },
            set: { if !$0 { vm.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { vm.errorMessage = nil }
        } message: {
            Text(vm.errorMessage ?? "")
        }
        .sheet(isPresented: $vm.showExportSheet) {
            ExportSheetView(vm: vm)
        }
        .sheet(isPresented: $vm.showSAM2Sheet) {
            SAM2SetupSheetView()
        }
    }

    private var studioTopBar: some View {
        HStack(spacing: 12) {
            // Left: Brand + Open Video + Clip Metadata Pill
            HStack(spacing: 8) {
                Image(systemName: "scope")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Color(red: 0.22, green: 0.74, blue: 0.97))
                Text("AeroStab")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)

                Button {
                    vm.openVideoDialog()
                } label: {
                    Label("打开视频", systemImage: "folder")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let meta = vm.metadata {
                HStack(spacing: 6) {
                    Text(meta.url.lastPathComponent)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 185, alignment: .leading)

                    Text("\(meta.resolutionString) • \(meta.formattedFPS)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.secondary)

                    Text(meta.colorSummaryBadge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(meta.isHighBitDepthOrLog ? .orange : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (meta.isHighBitDepthOrLog ? Color.orange.opacity(0.15) : Color.white.opacity(0.08)),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }

            Spacer()

            // Center-Right: Clean Primary Preview Switcher & Log Monitor Assist
            if vm.metadata != nil {
                Picker("", selection: $vm.previewMode) {
                    ForEach(ViewportPreviewMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 215)
                .controlSize(.small)
                .disabled(vm.solution == nil)
                .help("在原片、防抖后和分屏对比视图间切换")

                Divider().frame(height: 18)

                // Log Preview Monitoring Assist (Strictly Preview-Only!)
                HStack(spacing: 5) {
                    Image(systemName: "eye")
                        .font(.system(size: 11))
                        .foregroundColor(vm.logPreviewAssist == .off ? .secondary : .orange)
                    Picker("监看", selection: $vm.logPreviewAssist) {
                        ForEach(LogPreviewAssistMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 132)
                    .controlSize(.small)
                }
                .help("仅用于监看灰片 Log 素材，绝不影响导出文件色彩数值")

                // Subtle HUD Visibility Toggles
                HStack(spacing: 4) {
                    Toggle(isOn: $vm.showTrajectoryHUD) {
                        Image(systemName: "viewfinder")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("显示/隐藏目标追踪准星与轨迹")

                    Toggle(isOn: $vm.showCropGuide) {
                        Image(systemName: "crop")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("原片模式下显示自动裁切参考框")
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Color(red: 0.082, green: 0.090, blue: 0.118))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1)
        }
    }
}
