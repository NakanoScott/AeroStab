import SwiftUI
import AppKit

struct SAM2SetupSheetView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var pythonPath: String = SAM2Bridge.shared.pythonPath
    @State private var checkpointPath: String = SAM2Bridge.shared.checkpointPath
    @State private var modelConfig: String = SAM2Bridge.shared.modelConfigName
    @State private var status: SAM2Bridge.EnvironmentStatus = SAM2Bridge.shared.checkEnvironment()
    @State private var copiedNotice: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "cpu.fill")
                    .font(.system(size: 20))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meta SAM 2 视频 AI 引擎配置 (可选外挂)")
                        .font(.system(size: 15, weight: .bold))
                    Text("在 Apple Silicon (MPS GPU) 上运行 Meta SAM 2.1 进行实例级战机掩膜追踪。内置 AeroMask 引擎无需此配置即可离线使用。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            // Status Card
            HStack(spacing: 10) {
                Image(systemName: status.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(status.isReady ? .green : .orange)
                    .font(.system(size: 18))
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.isReady ? "SAM 2 引擎已就绪" : "SAM 2 尚未就绪")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(status.summary)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("重新检测") {
                    saveAndCheck()
                }
                .controlSize(.small)
            }
            .padding(11)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            // Paths Form
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Python 解释器路径 (含 torch + sam2)")
                        .font(.system(size: 11.5, weight: .medium))
                    HStack {
                        TextField("/Users/.../.aerostab-sam2/bin/python", text: $pythonPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                        Button("浏览...") { browseFile(target: .python) }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("SAM 2 权重文件 (.pt)")
                        .font(.system(size: 11.5, weight: .medium))
                    HStack {
                        TextField("/Users/.../.aerostab-sam2/checkpoints/sam2.1_hiera_small.pt", text: $checkpointPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                        Button("浏览...") { browseFile(target: .checkpoint) }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("模型配置名 (model_cfg)")
                        .font(.system(size: 11.5, weight: .medium))
                    Picker("", selection: $modelConfig) {
                        Text("sam2.1_hiera_tiny.yaml (最快)").tag("configs/sam2.1/sam2.1_hiera_tiny.yaml")
                        Text("sam2.1_hiera_small.yaml (推荐平衡)").tag("configs/sam2.1/sam2.1_hiera_small.yaml")
                        Text("sam2.1_hiera_base_plus.yaml (高精)").tag("configs/sam2.1/sam2.1_hiera_base_plus.yaml")
                        Text("sam2.1_hiera_large.yaml (极限)").tag("configs/sam2.1/sam2.1_hiera_large.yaml")
                    }
                    .labelsHidden()
                }
            }

            // Copyable Terminal Setup Script
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("终端一键配置脚本 (M1 Max PyTorch MPS)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Button(copiedNotice ? "已复制!" : "复制安装命令") {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(SAM2Bridge.setupShellSnippet, forType: .string)
                        copiedNotice = true
                    }
                    .controlSize(.small)
                }

                ScrollView {
                    Text(SAM2Bridge.setupShellSnippet)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.9))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 112)
                .padding(8)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                Spacer()
                Button("保存并关闭") {
                    saveAndCheck()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
            }
        }
        .padding(20)
        .frame(width: 580)
        .preferredColorScheme(.dark)
    }

    private enum BrowseTarget { case python, checkpoint }

    private func browseFile(target: BrowseTarget) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            switch target {
            case .python: pythonPath = url.path
            case .checkpoint: checkpointPath = url.path
            }
            saveAndCheck()
        }
    }

    private func saveAndCheck() {
        SAM2Bridge.shared.pythonPath = pythonPath.trimmingCharacters(in: .whitespacesAndNewlines)
        SAM2Bridge.shared.checkpointPath = checkpointPath.trimmingCharacters(in: .whitespacesAndNewlines)
        SAM2Bridge.shared.modelConfigName = modelConfig
        status = SAM2Bridge.shared.checkEnvironment()
    }
}
