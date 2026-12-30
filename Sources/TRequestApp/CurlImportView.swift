import SwiftUI
import AppKit
import TRequestCore

/// 「导入 cURL」窗口（文件菜单打开）：粘贴一条 curl 命令 → 解析成请求 → 加进当前集合并选中。
/// 窗口写法参考 `EnvironmentManagerWindow`（独立 NSWindow；关窗即释放，重开重建，见 `AuxiliaryWindowHost`）。
@MainActor
enum CurlImportWindow {
    private static let windowIdentifier = "tRequest.curlImport"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: CurlImportView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("导入 cURL", "Import cURL")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable]
        candidate.setContentSize(NSSize(width: 660, height: 420))
        candidate.minSize = NSSize(width: 520, height: 320)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉导入窗口（关窗即释放：`commandText` 里的整条 cURL 一起丢）。
    static func close() {
        host?.window.close()
    }
}

struct CurlImportView: View {
    @EnvironmentObject private var model: AppModel
    @State private var commandText = ""
    @State private var status: Status = .idle

    private enum Status: Equatable {
        case idle
        case failure([String])
        case imported(requestName: String, collectionName: String, warnings: [String])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("粘贴一条 curl 命令", "Paste a curl command"))
                .font(.headline)
            Text(L10n.t("支持多行续行、引号转义，以及 -X / -H / -d / --data-raw / --data-urlencode / -F / -G / --json / -u / -A / -e / -I 等常用选项。不支持的选项会列在下面，不会报错。", "Handles multi-line continuations, quoted escapes, and common options such as -X / -H / -d / --data-raw / --data-urlencode / -F / -G / --json / -u / -A / -e / -I. Unsupported options are listed below without failing the import."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            CodeEditor(
                text: $commandText,
                fontSize: 12,
                placeholder: "curl -X POST 'https://api.example.com/v1/users' \\\n  -H 'Content-Type: application/json' \\\n  -d '{\"name\": \"alice\"}'",
                highlight: .none
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            statusView

            HStack(spacing: 8) {
                Text(L10n.t("导入到当前选中请求所在的集合；没有选中就放到第一个集合（没有集合会新建「默认集合」）。", "Imports into the collection of the selected request; with nothing selected it uses the first collection (a “Default Collection” is created if there are none)."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(L10n.t("关闭", "Close")) {
                    CurlImportWindow.close()
                }
                Button(L10n.t("导入", "Import")) {
                    importCommand()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 320)
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .idle:
            EmptyView()
        case .failure(let errors):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(errors.enumerated()), id: \.offset) { _, error in
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .imported(let requestName, let collectionName, let warnings):
            VStack(alignment: .leading, spacing: 4) {
                Label(L10n.t("已导入「\(requestName)」到集合「\(collectionName)」", "Imported “\(requestName)” into collection “\(collectionName)”"), systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func importCommand() {
        switch model.importCurl(commandText) {
        case .imported(_, let requestName, let collectionName, let warnings):
            status = .imported(requestName: requestName, collectionName: collectionName, warnings: warnings)
        case .failed(let errors):
            status = .failure(errors)
        }
    }
}
