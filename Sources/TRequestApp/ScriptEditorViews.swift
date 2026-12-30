import SwiftUI
import TRequestCore

/// 「脚本」tab 里的两个脚本：前置 / 后置。
enum ScriptPhaseTab: String, CaseIterable, Identifiable {
    case pre = "前置脚本"
    case post = "后置脚本"

    var id: String { rawValue }

    /// 分段选择器上的标题（rawValue 是稳定标识，不随语言变）。
    var title: String {
        switch self {
        case .pre: return L10n.t("前置脚本", "Pre-request Script")
        case .post: return L10n.t("后置脚本", "Post-request Script")
        }
    }
}

/// 请求编辑区的「脚本」tab：前置 / 后置脚本各一个等宽编辑器（`CodeEditor`：行号、⌘F、撤销），
/// 底部显示运行时上下文变量数量与「清除上下文变量」按钮。
struct ScriptEditorTab: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @State private var phase: ScriptPhaseTab = .pre

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker(L10n.t("脚本阶段", "Script Phase"), selection: $phase) {
                    ForEach(ScriptPhaseTab.allCases) { item in
                        Text(phaseTitle(item)).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            Text(apiHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)

            CodeEditor(
                text: scriptBinding,
                fontSize: editorFontSize,
                placeholder: placeholder,
                highlight: .none
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 16)

            contextBar
        }
        .padding(.bottom, 14)
    }

    private var scriptBinding: Binding<String> {
        switch phase {
        case .pre:
            return $model.draftPreRequestScript
        case .post:
            return $model.draftPostResponseScript
        }
    }

    private func phaseTitle(_ item: ScriptPhaseTab) -> String {
        let text = item == .pre ? model.draftPreRequestScript : model.draftPostResponseScript
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasContent ? "\(item.title) •" : item.title
    }

    private var apiHint: String {
        switch phase {
        case .pre:
            return L10n.t("发送前运行：可用 request（method / url / headers / query / body）、env、context、credential(id)、console.log；脚本出错会中止发送。", "Runs before sending: request (method / url / headers / query / body), env, context, credential(id) and console.log are available; a script error aborts the send.")
        case .post:
            return L10n.t("收到响应后运行：可用 response（status / headers / body 前 64 KB）、context.set（传给下一个请求）、assert.*、console.log。", "Runs after the response arrives: response (status / headers / first 64 KB of body), context.set (passed to the next request), assert.* and console.log are available.")
        }
    }

    private var placeholder: String {
        switch phase {
        case .pre:
            return L10n.t(
                """
                // 例：发送前给请求加一个请求头，并把变量写进环境（仅本次请求生效）
                request.setHeader("X-Trace", "req-" + Math.random().toString(36).slice(2));
                console.log(request.method, request.url);
                """,
                """
                // Example: add a header before sending and write a value into the environment (this request only)
                request.setHeader("X-Trace", "req-" + Math.random().toString(36).slice(2));
                console.log(request.method, request.url);
                """
            )
        case .post:
            return L10n.t(
                """
                // 例：收到响应后从 JSON 里取 token 存入上下文，并断言状态码
                var data = JSON.parse(response.body);
                context.set("token", data.token);
                assert.status(200);
                """,
                """
                // Example: take a token from the JSON response into context, and assert the status code
                var data = JSON.parse(response.body);
                context.set("token", data.token);
                assert.status(200);
                """
            )
        }
    }

    private var contextBar: some View {
        HStack(spacing: 10) {
            Text(ScriptEditorSupport.contextSummary(model.contextVariables))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(L10n.t("脚本 context.set 写入的运行时上下文变量（跨请求保留，存在项目 .trequest/state.json，不进 Git）；同名时覆盖环境变量。", "Runtime context variables written by a script's context.set (kept across requests in the project's .trequest/state.json, outside Git); they override environment variables of the same name."))
            Spacer(minLength: 0)
            Button(L10n.t("清除上下文变量", "Clear Context Variables")) {
                model.clearContextVariables()
            }
            .controlSize(.small)
            .disabled(model.contextVariables.isEmpty)
            .help(L10n.t("清空所有共享的运行时上下文变量（环境菜单里也有「清空变量上下文」）", "Clear all shared runtime context variables (the Environment menu has “Clear Variable Context” too)"))
        }
        .padding(.horizontal, 16)
    }
}

/// 请求编辑区的「断言」tab：声明式断言规则列表（启用 / 类型 / 参数 / 删除）+ 添加按钮。
struct AssertionEditorTab: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.draftAssertions.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($model.draftAssertions) { $rule in
                            AssertionRuleRow(rule: $rule) {
                                model.draftAssertions.removeAll { $0.id == rule.id }
                            }
                            Hairline()
                        }
                    }
                }
            }
            Hairline()
            HStack {
                Button {
                    model.draftAssertions.append(ScriptEditorSupport.newRule())
                } label: {
                    Label(L10n.t("添加断言", "Add Assertion"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .help(L10n.t("添加一条声明式断言；发送后按顺序执行", "Add a declarative assertion; assertions run in order after sending"))
                Spacer()
                Text(L10n.t("发送后按顺序执行 · 共 \(model.draftAssertions.count) 条", "Run in order after sending · \(model.draftAssertions.count) total"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text(L10n.t("还没有断言：点 + 添加，或在「脚本」里用 assert.*", "No assertions yet: click + to add one, or use assert.* in a script"))
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                model.draftAssertions.append(ScriptEditorSupport.newRule())
            } label: {
                Label(L10n.t("添加断言", "Add Assertion"), systemImage: "plus")
            }
            .controlSize(.small)
        }
        .padding(16)
    }
}

/// 一条声明式断言规则的行：启用勾选 + 类型下拉 + 按类型显示的参数输入框 + 删除按钮。
struct AssertionRuleRow: View {
    @Binding var rule: AssertionRule
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle(L10n.t("启用", "Enabled"), isOn: $rule.enabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help(L10n.t("停用的断言发送后跳过、不出结果", "Disabled assertions are skipped after sending and produce no result"))

            Picker(L10n.t("断言类型", "Assertion Type"), selection: typeBinding) {
                ForEach(ScriptEditorSupport.assertionKindOptions(including: rule.type), id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .labelsHidden()
            .frame(width: 150)
            .help(L10n.t("断言类型", "Assertion type"))

            parameters
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDelete) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help(L10n.t("删除这条断言", "Delete this assertion"))
            .frame(width: 20)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .opacity(rule.enabled ? 1 : 0.55)
    }

    private var typeBinding: Binding<AssertionKind> {
        Binding(
            get: { rule.type },
            set: { newType in
                rule = ScriptEditorSupport.changingType(of: rule, to: newType)
            }
        )
    }

    // MARK: - 参数区（按断言类型显示对应输入框）

    @ViewBuilder
    private var parameters: some View {
        switch rule.type {
        case .statusEquals:
            HStack(spacing: 6) {
                Text(L10n.t("状态码", "Status code"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                numberField("200", text: intBinding(\.status))
            }
        case .statusIsOk:
            Text(L10n.t("2xx 都算通过", "Any 2xx passes"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .statusInRange:
            HStack(spacing: 6) {
                Text(L10n.t("最小", "Min"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                numberField("200", text: intBinding(\.minStatus))
                Text(L10n.t("最大", "Max"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                numberField("299", text: intBinding(\.maxStatus))
            }
        case .jsonPathExists:
            TextField("$.data.id", text: optionalStringBinding(\.path))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .help(L10n.t("JSONPath，例如 $.data.id 或 $.items[*].id", "JSONPath, for example $.data.id or $.items[*].id"))
        case .jsonPathEquals:
            HStack(spacing: 6) {
                TextField("$.code", text: optionalStringBinding(\.path))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: 180)
                Text("=")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(L10n.t("期望值（数字 / JSON / 字符串）", "Expected value (number / JSON / string)"), text: optionalStringBinding(\.expected))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .help(L10n.t("写 200、true、\"ok\" 或带引号的字符串；按 JSON 解析，解析不了按字符串比", "Write 200, true, \"ok\" or any JSON value; it is parsed as JSON and compared as a string if that fails"))
            }
        case .headerExists:
            TextField(L10n.t("响应头名，例如 Content-Type", "Response header name, for example Content-Type"), text: optionalStringBinding(\.header))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
        case .headerEquals:
            HStack(spacing: 6) {
                TextField(L10n.t("响应头名", "Response header name"), text: optionalStringBinding(\.header))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: 170)
                Text("=")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(L10n.t("期望值", "Expected value"), text: optionalStringBinding(\.expected))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
            }
        case .responseTime:
            HStack(spacing: 6) {
                Text(L10n.t("阈值", "Threshold"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                numberField("1000", text: doubleBinding(\.maxMs))
                Text("ms")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .bodyContains:
            TextField(L10n.t("响应体里要包含的文本", "Text the response body must contain"), text: optionalStringBinding(\.text))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
        case .fail:
            TextField(L10n.t("失败说明（可选）", "Failure message (optional)"), text: optionalStringBinding(\.text))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
        case .unknown(let raw):
            Text(L10n.t("不支持的断言类型「\(raw)」，执行时会记为失败", "Unsupported assertion type “\(raw)” — it will be recorded as a failure"))
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func numberField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .frame(width: 64)
    }

    // MARK: - 参数绑定（模型里是可选 Int / Double / String，界面是文本）

    private func intBinding(_ keyPath: WritableKeyPath<AssertionRule, Int?>) -> Binding<String> {
        Binding(
            get: { rule[keyPath: keyPath].map(String.init) ?? "" },
            set: { text in
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                rule[keyPath: keyPath] = trimmed.isEmpty ? nil : Int(trimmed)
            }
        )
    }

    private func doubleBinding(_ keyPath: WritableKeyPath<AssertionRule, Double?>) -> Binding<String> {
        Binding(
            get: {
                guard let value = rule[keyPath: keyPath] else { return "" }
                return value == value.rounded() ? String(Int64(value)) : String(value)
            },
            set: { text in
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                rule[keyPath: keyPath] = trimmed.isEmpty ? nil : Double(trimmed)
            }
        )
    }

    private func optionalStringBinding(_ keyPath: WritableKeyPath<AssertionRule, String?>) -> Binding<String> {
        Binding(
            get: { rule[keyPath: keyPath] ?? "" },
            set: { text in
                rule[keyPath: keyPath] = text
            }
        )
    }
}
