import SwiftUI
import UniformTypeIdentifiers

struct SourcesView: View {
    @EnvironmentObject private var sources: SourceManager
    @EnvironmentObject private var chrome: BottomChromeModel
    @State private var showImporter = false
    @State private var sourceURL = ""
    @State private var localError: String?

    var body: some View {
        List {
                Section("当前音源") {
                    if let stored = sources.stored {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(stored.name)
                                .font(.headline)
                            HStack(spacing: 8) {
                                if !stored.version.isEmpty {
                                    Text(stored.version.hasPrefix("v") ? stored.version : "v\(stored.version)")
                                }
                                if !stored.author.isEmpty { Text(stored.author) }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        if sources.isLoading {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在加载音源…")
                                    .foregroundStyle(.secondary)
                            }
                        } else if let info = sources.info {
                            LabeledContent("支持平台", value: info.supportedPlatforms.map(\.title).joined(separator: " / "))
                            LabeledContent("音质", value: info.qualitySummary.isEmpty ? "未知" : info.qualitySummary)
                            LabeledContent("状态", value: "已加载")
                        } else {
                            Label("未加载", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        ContentUnavailableView(
                            "还没有音源",
                            systemImage: "antenna.radiowaves.left.and.right"
                        )
                    }
                }

                Section("操作") {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入 LX 音源 (.js)", systemImage: "square.and.arrow.down")
                    }

                    if sources.stored != nil {
                        Button {
                            Task { await sources.reload() }
                        } label: {
                            Label("重新加载", systemImage: "arrow.clockwise")
                        }
                        .disabled(sources.isLoading)

                        Button {
                            Task {
                                switch await sources.checkUpdateOnLaunch() {
                                case .updated:
                                    TipCenter.shared.show("音源已更新到最新版本", symbol: "arrow.triangle.2.circlepath", tint: .green)
                                case .upToDate:
                                    TipCenter.shared.show("当前已是最新版本", symbol: "checkmark.circle.fill", tint: .green)
                                case .failed(let message):
                                    TipCenter.shared.error("检查更新失败：\(message)")
                                case .skipped:
                                    TipCenter.shared.error("当前音源不是通过链接导入的，无法检查更新")
                                }
                            }
                        } label: {
                            Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(sources.isLoading || !sources.canAutoUpdate)

                        Button(role: .destructive) {
                            TipCenter.shared.confirm("移除后需要重新导入音源才能播放，确定移除？", confirmTitle: "移除") {
                                sources.remove()
                            }
                        } label: {
                            Label("移除音源", systemImage: "trash")
                        }
                    }
                }

                Section {
                    TextField("https://…/lxmusic?key=…", text: $sourceURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                    Button {
                        Task {
                            await sources.importScript(fromRemote: sourceURL)
                            sourceURL = ""
                        }
                    } label: {
                        Label("从链接导入/更换音源", systemImage: "link")
                    }
                    .disabled(!isValidSourceURL || sources.isLoading)
                } header: {
                    Text("通过链接导入")
                }
            }

            .navigationTitle("音源")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "js") ?? .plainText]
            ) { result in
                switch result {
                case .success(let url):
                    Task { await sources.importScript(from: url) }
                case .failure(let error):
                    localError = error.localizedDescription
                }
            }

            .onChange(of: sources.errorMessage) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    sources.dismissError()
                }
            }
            .onChange(of: localError) { _, value in
                if let value, !value.isEmpty {
                    TipCenter.shared.error(value)
                    localError = nil
                }
            }
            .onChange(of: sources.stored) { _, value in
                if value == nil {
                    TipCenter.shared.show("已移除当前音源", symbol: "trash.circle.fill", tint: .orange)
                }
            }
    }

    private var isValidSourceURL: Bool {
        guard let url = URL(string: sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}
