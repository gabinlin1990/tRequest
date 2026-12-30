import SwiftUI

/// 入门引导 sheet（4 页：本地优先 / 项目即文件夹 / 30 秒上手 / 还能做什么）。
/// 首启自动弹一次（`AppModel.presentOnboardingIfNeeded()`），之后可从帮助菜单或欢迎页再次打开。
struct OnboardingSheet: View {
    @EnvironmentObject private var model: AppModel
    /// 当前页下标（0 起）。
    @State private var pageIndex = 0

    private var pages: [OnboardingPage] { OnboardingContent.pages }

    var body: some View {
        let pages = self.pages
        let index = min(max(pageIndex, 0), max(pages.count - 1, 0))
        VStack(spacing: 0) {
            if !pages.isEmpty {
                pageContent(pages[index])
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, 36)
                    .padding(.top, 26)
                    .padding(.bottom, 14)
            }
            Divider()
            bottomBar(index: index, count: pages.count)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: 520, height: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { pageIndex = 0 }
    }

    // MARK: - 单页内容

    @ViewBuilder
    private func pageContent(_ page: OnboardingPage) -> some View {
        VStack(spacing: 12) {
            Image(systemName: page.symbol)
                .font(.system(size: 30, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(height: 36)
            Text(page.title)
                .font(.title2.weight(.semibold))
            Text(page.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(page.bullets.enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.accentColor)
                        Text(bullet)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: 420, alignment: .leading)
            .padding(.top, 2)
            if let footnote = page.footnote {
                Text(footnote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 底部：页码点 + 导航 / 快捷入口

    private func bottomBar(index: Int, count: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(0..<max(count, 0), id: \.self) { i in
                    Button {
                        pageIndex = i
                    } label: {
                        Capsule(style: .continuous)
                            .fill(i == index ? Color.accentColor : Color(nsColor: .tertiaryLabelColor).opacity(0.5))
                            .frame(width: i == index ? 16 : 6, height: 6)
                            .padding(.vertical, 5)
                            .padding(.horizontal, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("第 \(i + 1) 页", "Page \(i + 1)"))
                }
            }
            Spacer(minLength: 8)
            if index < count - 1 {
                Button(L10n.t("关闭", "Close")) {
                    model.dismissOnboarding(markSeen: true)
                }
                .keyboardShortcut(.cancelAction)
            }
            if index > 0 {
                Button(L10n.t("上一步", "Back")) {
                    pageIndex = max(index - 1, 0)
                }
            }
            if index < count - 1 {
                Button(L10n.t("下一步", "Next")) {
                    pageIndex = min(index + 1, count - 1)
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n.t("新建项目…", "New Project…")) {
                    finish { model.createProject() }
                }
                Button(L10n.t("打开项目…", "Open Project…")) {
                    finish { model.openProject() }
                }
                Button(L10n.t("完成", "Done")) {
                    model.dismissOnboarding(markSeen: true)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    /// 关掉引导并标记已看，然后（等 sheet 收起后）执行快捷入口动作。
    private func finish(then action: @escaping @MainActor () -> Void) {
        model.dismissOnboarding(markSeen: true)
        Task { @MainActor in
            action()
        }
    }
}
