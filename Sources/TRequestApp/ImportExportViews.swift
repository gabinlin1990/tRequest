import SwiftUI
import TRequestCore

/// 导入预览 / 结果 sheet（OpenAPI、Postman 集合、Postman 环境共用，挂在 ContentView 上）。
///
/// 成功时列出将要新建的集合（名字 / 请求数）与环境、warnings，点「导入」写入项目（可 ⌘Z 撤销集合）；
/// 解析失败时列出错误，只有「关闭」。
struct ImportPreviewSheet: View {
    @EnvironmentObject private var model: AppModel
    let plan: ImportPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: plan.isSuccess ? "tray.and.arrow.down" : "xmark.octagon.fill")
                    .foregroundStyle(plan.isSuccess ? Color.accentColor : Color.red)
                Text(L10n.t("导入 \(plan.kind.displayName)", "Import \(plan.kind.displayName)"))
                    .font(.headline)
                Spacer(minLength: 8)
                Text(plan.sourceName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if plan.isSuccess {
                successBody
            } else {
                failureBody
            }

            Divider()

            HStack(spacing: 8) {
                if plan.isSuccess {
                    Text(L10n.t("集合写入后可 ⌘Z 撤销；环境写入后不进撤销栈。", "Collections can be undone with ⌘Z; environments aren't added to the undo stack."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if plan.isSuccess {
                    Button(L10n.t("取消", "Cancel")) {
                        model.dismissImportPreview()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(L10n.t("导入", "Import")) {
                        model.confirmImportPreview()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(L10n.t("关闭", "Close")) {
                        model.dismissImportPreview()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 540, height: 400, alignment: .topLeading)
    }

    // MARK: 成功

    private var successBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !plan.title.isEmpty {
                Text(plan.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
            }
            Text(plan.summaryText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !plan.collections.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("将新建的集合", "Collections to Create"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(plan.collections) { collection in
                                HStack(spacing: 6) {
                                    Image(systemName: "folder")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(collection.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(L10n.t("\(collection.flattenedRequests().count) 个请求", "\(collection.flattenedRequests().count) request(s)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !plan.environments.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("将新建的环境", "Environments to Create"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(plan.environments) { environment in
                                HStack(spacing: 6) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(environment.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(L10n.t("\(environment.variables.count) 个变量", "\(environment.variables.count) variable(s)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !plan.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("提示（\(plan.warnings.count)）", "Warnings (\(plan.warnings.count))"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: 失败

    private var failureBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(plan.errors.enumerated()), id: \.offset) { _, error in
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                ForEach(Array(plan.warnings.enumerated()), id: \.offset) { _, warning in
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
}

/// 导出 OpenAPI sheet：选「当前项目」或某个集合 → 选保存位置 → 写 JSON → 展示写入操作数与 warnings。
struct OpenAPIExportSheet: View {
    @EnvironmentObject private var model: AppModel
    let state: OpenAPIExportSheetState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("导出 OpenAPI", "Export OpenAPI"))
                .font(.headline)
            Text(L10n.t("把项目或单个集合导出成 OpenAPI 3.0.3 JSON。敏感请求头 / 敏感参数值不会写进文件，导出器给出的提示会列在下面。", "Export the project or a single collection as OpenAPI 3.0.3 JSON. Sensitive headers and parameter values aren't written to the file; anything the exporter flags is listed below."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let outcome = state.outcome {
                outcomeView(outcome)
            } else {
                scopeForm
            }

            Divider()

            HStack(spacing: 8) {
                if state.outcome == nil, let error = state.errorMessage {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                if state.outcome != nil {
                    Button(L10n.t("完成", "Done")) {
                        model.dismissExportSheet()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(state.isExporting ? L10n.t("正在导出…", "Exporting…") : L10n.t("选择位置并导出…", "Choose Location and Export…")) {
                        model.chooseOpenAPIExportDestination()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isExporting || (state.selectedScope?.requestCount ?? 0) == 0)
                    Button(L10n.t("取消", "Cancel")) {
                        model.dismissExportSheet()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(state.isExporting)
                }
            }
        }
        .padding(18)
        .frame(width: 540, height: 380, alignment: .topLeading)
    }

    private var scopeForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.t("导出范围", "Export Scope"), selection: Binding(
                get: { state.selectedScopeID },
                set: { model.updateOpenAPIExportScope($0) }
            )) {
                ForEach(state.scopes) { scope in
                    Text(L10n.t("\(scope.title)（\(scope.requestCount) 个请求）", "\(scope.title) (\(scope.requestCount) request(s))")).tag(scope.id)
                }
            }
            .disabled(state.isExporting)

            if (state.selectedScope?.requestCount ?? 0) == 0 {
                Label(L10n.t("这个范围里还没有请求，换个范围或先添加请求。", "This scope has no requests — pick another scope or add requests first."), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if state.isExporting {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("正在导出并写盘…", "Exporting and writing to disk…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func outcomeView(_ outcome: OpenAPIExportOutcome) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                outcome.operationCount > 0
                    ? L10n.t("已导出 \(outcome.operationCount) 个操作", "Exported \(outcome.operationCount) operation(s)")
                    : L10n.t("已写出文件，但没有可写入的操作", "File written, but there were no operations to write"),
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout)
            .foregroundStyle(outcome.operationCount > 0 ? Color.green : Color.orange)
            Text(outcome.destinationPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if !outcome.warnings.isEmpty {
                Text(L10n.t("导出提示（\(outcome.warnings.count)）", "Export Warnings (\(outcome.warnings.count))"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(outcome.warnings.enumerated()), id: \.offset) { _, warning in
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(L10n.t("没有需要提示的问题。", "Nothing to flag."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
