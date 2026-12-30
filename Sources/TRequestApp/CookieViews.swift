import SwiftUI

/// 响应头 tab 顶部的「Set-Cookie（N 条）」小节：可折叠，逐条显示 `name = value`（太长截断，悬停看原文）
/// 与属性摘要（Path / Domain / 过期 / Secure / HttpOnly / SameSite）；解析失败的条目原样显示并标「未解析」。
/// 纯展示：数据来自 `ResponseCookieSupport.rows(...)`，这里不碰 jar、不写盘。
struct ResponseCookieSection: View {
    let rows: [ResponseCookieRow]
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(ResponseCookieSupport.title(count: rows.count))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .help(expanded
                ? L10n.t("收起 Set-Cookie 详情", "Collapse Set-Cookie details")
                : L10n.t("展开 Set-Cookie 详情", "Expand Set-Cookie details"))

            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(rows) { row in
                            ResponseCookieRowView(row: row)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: 170)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// 一条 `Set-Cookie` 的展示行。
struct ResponseCookieRowView: View {
    let row: ResponseCookieRow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if row.parsed {
                    Text("\(row.name) = \(row.displayValue)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text(row.raw)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(L10n.t("未解析", "Unparsed"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .stroke(Color.orange.opacity(0.5), lineWidth: 1)
                        )
                }
                Spacer(minLength: 0)
            }
            if !row.attributes.isEmpty {
                Text(row.attributes.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .help(row.raw)
    }
}
