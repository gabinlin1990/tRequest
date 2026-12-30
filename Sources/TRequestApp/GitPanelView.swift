import SwiftUI
import AppKit
import TRequestCore

/// Git 面板窗口（菜单「文件 → Git…」⇧⌘G / 侧栏底部 Git 条打开）。
///
/// 原生克制的一个窗口：顶栏（当前分支 + ↑/↓ + 拉取 / 获取 / 推送 / 刷新）、冲突提示条（只提示不自动解决，
/// 可「中止合并」）、左侧变更列表 + 提交区 + 分支区 + 最近提交、右侧 diff。
/// 窗口写法参考 `HistoryWindow` / `RunnerWindow`（独立 NSWindow；关窗即释放宿主与视图状态，重开重建，见 `AuxiliaryWindowHost`）。
/// 状态都在 `AppModel`（`gitState` / `gitDiff` / `gitCommitMessage` 等），关掉窗口再开会重新刷新。
@MainActor
enum GitWindow {
    static let windowIdentifier = "tRequest.git"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: GitPanelView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = "Git"
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 1040, height: 680))
        candidate.minSize = NSSize(width: 820, height: 520)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉 Git 窗口（关窗即释放；测试 / 关停用）。
    static func close() {
        host?.window.close()
    }
}

struct GitPanelView: View {
    @EnvironmentObject private var model: AppModel
    /// 分支列表里选中待切换的分支名（本地名或 `origin/xxx`）。
    @State private var selectedBranchName: String?
    @State private var showNewBranchSheet = false
    @State private var newBranchName = ""

    var body: some View {
        Group {
            if model.projectURL == nil {
                ContentUnavailableView {
                    Label(L10n.t("没有打开项目", "No Project Open"), systemImage: "folder")
                } description: {
                    Text(L10n.t("先在主窗口新建或打开一个项目；项目目录就是一个 Git 仓库。", "Create or open a project in the main window first — the project folder is the Git repository."))
                }
            } else if !model.gitEnabled && model.gitState == nil {
                notRepositoryView
            } else {
                switch model.gitState {
                case nil, .some(.idle), .some(.loading):
                    loadingView
                case .some(.failed(let text)):
                    failedView(text)
                case .some(.loaded(let status, let branches, let commits)):
                    loadedView(status: status, branches: branches, commits: commits)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .onAppear { model.refreshGitStatus() }
        .sheet(isPresented: $showNewBranchSheet) { newBranchSheet }
    }

    // MARK: - 空 / 加载 / 错误状态

    private var loadingView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(L10n.t("正在读取 Git 状态…", "Reading Git status…"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notRepositoryView: some View {
        ContentUnavailableView {
            Label(L10n.t("当前项目不是 Git 仓库", "This Project Is Not a Git Repository"), systemImage: "arrow.triangle.branch")
        } description: {
            Text(L10n.t("Git 面板只操作「项目目录自己就是 Git 仓库根」的项目。可以在项目目录里执行 git init，或用「新建项目…」创建自带 Git 仓库的项目。", "The Git panel only works when the project folder itself is the Git repository root. Run git init inside the project folder, or use New Project… to create one with Git set up."))
        } actions: {
            Button(L10n.t("重新检查", "Check Again")) { model.refreshGitStatus() }
        }
    }

    private func failedView(_ text: String) -> some View {
        ContentUnavailableView {
            Label(L10n.t("无法读取 Git 状态", "Unable to Read Git Status"), systemImage: "exclamationmark.triangle")
        } description: {
            Text(text)
                .textSelection(.enabled)
        } actions: {
            Button(L10n.t("重试", "Retry")) { model.refreshGitStatus() }
        }
    }

    // MARK: - 已加载：整体布局

    private func loadedView(status: GitStatus, branches: [GitBranch], commits: [GitCommit]) -> some View {
        VStack(spacing: 0) {
            headerBar(status: status)
            Hairline()
            if !status.conflicted.isEmpty {
                conflictBanner(files: status.conflicted)
                Hairline()
            }
            if model.gitPullMergeHint {
                mergeHintBanner
                Hairline()
            }
            HSplitView {
                leftColumn(status: status, branches: branches, commits: commits)
                    .frame(minWidth: 300, idealWidth: 340, maxWidth: 440, maxHeight: .infinity)
                diffPane(status: status)
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
            if let note = model.gitOperationNote {
                Hairline()
                operationNoteBar(note)
            }
        }
    }

    // MARK: - 顶栏

    private func headerBar(status: GitStatus) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(.secondary)
            Text(branchTitle(status))
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .lineLimit(1)
            let aheadBehind = GitTimeFormat.aheadBehind(
                ahead: status.ahead,
                behind: status.behind,
                hasUpstream: status.upstream != nil
            )
            if !aheadBehind.isEmpty {
                Text(aheadBehind)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(L10n.t("相对上游的领先（↑）/ 落后（↓）提交数", "Commits ahead (↑) / behind (↓) upstream"))
            }
            if let upstream = status.upstream {
                Text("→ \(upstream)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.gitBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                model.refreshGitStatus()
            } label: {
                Label(L10n.t("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
            .help(L10n.t("重新读取 Git 状态", "Reload Git status"))
            .disabled(model.gitBusy)

            Menu {
                Button(L10n.t("仅快进（默认）", "Fast-forward only (default)")) {
                    Task { await model.gitPull(strategy: .ffOnly) }
                }
                Button(L10n.t("合并并拉取…", "Merge and Pull…")) {
                    Task { await model.gitPull(strategy: .merge) }
                }
            } label: {
                Label(L10n.t("拉取", "Pull"), systemImage: "arrow.down.circle")
            }
            .help(status.upstream == nil ? L10n.t("当前分支没有上游分支，无法拉取", "This branch has no upstream, so it can't be pulled") : L10n.t("从上游拉取（默认仅快进；不能快进时可改用合并拉取）", "Pull from upstream (fast-forward only by default; use Merge and Pull when that isn't possible)"))
            .disabled(model.gitBusy || status.upstream == nil)

            Button {
                Task { await model.gitFetch() }
            } label: {
                Label(L10n.t("获取", "Fetch"), systemImage: "arrow.triangle.2.circlepath")
            }
            .help(L10n.t("git fetch：抓取远端更新，不改工作区", "git fetch: fetch remote updates without touching the working tree"))
            .disabled(model.gitBusy)

            Button {
                Task { await model.gitPushFromPanel() }
            } label: {
                Label(pushTitle(status), systemImage: "arrow.up.circle")
            }
            .help(status.upstream == nil ? L10n.t("首次推送：git push --set-upstream（顺带建立上游）", "First push: git push --set-upstream (also sets the upstream)") : L10n.t("git push 到上游（不提供 --force）", "git push to the upstream (no --force)"))
            .disabled(model.gitBusy || status.detachedHEAD)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func branchTitle(_ status: GitStatus) -> String {
        if status.detachedHEAD { return L10n.t("（detached HEAD）", "(detached HEAD)") }
        return status.branch ?? L10n.t("（未知分支）", "(unknown branch)")
    }

    private func pushTitle(_ status: GitStatus) -> String {
        status.upstream == nil ? L10n.t("推送并设上游", "Push and Set Upstream") : L10n.t("推送", "Push")
    }

    // MARK: - 提示条

    private func conflictBanner(files: [String]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("存在合并冲突（\(files.count) 个文件）：\(GitErrorText.fileList(files))", "Merge conflicts in \(files.count) file(s): \(GitErrorText.fileList(files))"))
                    .font(.callout.weight(.medium))
                Text(L10n.t("已保留冲突标记、未自动解决——请手动编辑文件解决后用终端 / git 收尾，或点「中止合并」恢复到合并前。", "Conflict markers are left in place and nothing was resolved automatically — edit the files and finish in a terminal / git, or click Abort Merge to go back to the pre-merge state."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.t("中止合并", "Abort Merge")) {
                Task { await model.gitAbortMerge() }
            }
            .disabled(model.gitBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14))
    }

    private var mergeHintBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.triangle.merge")
                .foregroundStyle(.orange)
            Text(L10n.t("无法快进拉取：本地与远端已分叉。可以改用「合并并拉取」——出现冲突只提示，不会自动合并。", "Can't fast-forward: the local and remote branches have diverged. Use Merge and Pull instead — conflicts are reported, never merged for you."))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(L10n.t("合并并拉取", "Merge and Pull")) {
                Task { await model.gitPull(strategy: .merge) }
            }
            .disabled(model.gitBusy)
            Button(L10n.t("忽略", "Dismiss")) {
                model.dismissGitPullMergeHint()
            }
            .buttonStyle(.link)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
    }

    private func operationNoteBar(_ note: String) -> some View {
        HStack(spacing: 8) {
            Text(note)
                .font(.caption)
                .lineLimit(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                model.gitOperationNote = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(L10n.t("关闭提示", "Dismiss message"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: - 左列：变更 / 提交 / 分支 / 最近提交

    private func leftColumn(status: GitStatus, branches: [GitBranch], commits: [GitCommit]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                changesSection(status: status)
                Hairline()
                commitSection(status: status)
                Hairline()
                branchSection(branches)
                Hairline()
                commitHistorySection(commits)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func changesSection(status: GitStatus) -> some View {
        let rows = GitChangeList.rows(from: status)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(L10n.t("变更（\(rows.count)）", "Changes (\(rows.count))"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !status.hasConflicts {
                    Button(L10n.t("全部暂存", "Stage All")) {
                        Task { await model.gitStageAll() }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(model.gitBusy || !GitChangeList.hasStageableChanges(status))
                    .help(L10n.t("git add -A（.trequest/ 等被 .gitignore 忽略的不会进来）", "git add -A (anything ignored by .gitignore, such as .trequest/, stays out)"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)

            if rows.isEmpty {
                Text(L10n.t("工作区干净，没有改动。", "Working tree clean — no changes."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            } else {
                ForEach(GitChangeSection.allCases, id: \.self) { section in
                    let sectionRows = rows.filter { $0.section == section }
                    if !sectionRows.isEmpty {
                        Text(L10n.t("\(section.title)（\(sectionRows.count)）", "\(section.title) (\(sectionRows.count))"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, 4)
                        ForEach(sectionRows) { row in
                            changeRow(row)
                        }
                    }
                }
            }
        }
        .padding(.bottom, 6)
    }

    private func changeRow(_ row: GitChangeRow) -> some View {
        let isSelected = model.gitSelectedChange?.id == row.id
        return HStack(spacing: 6) {
            Text(row.section.badge)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor(row.section))
                .frame(width: 16, height: 16)
                .background(badgeColor(row.section).opacity(0.16), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            Text(row.path)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if row.section.canStage {
                Button(L10n.t("暂存", "Stage")) {
                    Task { await model.gitStage(paths: [row.path]) }
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(model.gitBusy)
            } else if row.section.canUnstage {
                Button(L10n.t("取消暂存", "Unstage")) {
                    Task { await model.gitUnstage(paths: [row.path]) }
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(model.gitBusy)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.gitSelectedChange = row }
        .contextMenu {
            if row.section.canStage {
                Button(L10n.t("暂存", "Stage")) { Task { await model.gitStage(paths: [row.path]) } }
            }
            if row.section.canUnstage {
                Button(L10n.t("取消暂存", "Unstage")) { Task { await model.gitUnstage(paths: [row.path]) } }
            }
            if row.section == .conflicted {
                Text(L10n.t("冲突文件需手动编辑解决", "Conflicted files must be resolved by hand"))
            }
        }
        .help(row.path)
    }

    private func badgeColor(_ section: GitChangeSection) -> Color {
        switch section {
        case .conflicted: return .orange
        case .staged: return .green
        case .modified: return .blue
        case .untracked: return .secondary
        }
    }

    private func commitSection(status: GitStatus) -> some View {
        let stagedCount = status.staged.count
        let trimmedEmpty = model.gitCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("提交", "Commit"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextEditor(text: $model.gitCommitMessage)
                .font(.system(size: 12))
                .frame(height: 72)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .overlay(alignment: .topLeading) {
                    if model.gitCommitMessage.isEmpty {
                        Text(L10n.t("提交信息（第一行是标题）", "Commit message (first line is the title)"))
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(model.gitBusy)
                .accessibilityLabel(L10n.t("提交信息", "Commit message"))
            HStack(spacing: 8) {
                Text(stagedCount > 0 ? L10n.t("已暂存 \(stagedCount) 个文件", "\(stagedCount) file(s) staged") : L10n.t("还没有暂存的改动", "Nothing staged yet"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("提交已暂存", "Commit Staged")) {
                    Task { await model.gitCommit() }
                }
                .disabled(model.gitBusy || trimmedEmpty || stagedCount == 0)
                .help(trimmedEmpty ? L10n.t("先填提交信息", "Enter a commit message first") : (stagedCount == 0 ? L10n.t("先暂存要提交的文件", "Stage the files you want to commit first") : L10n.t("提交暂存区的改动（git commit -m）", "Commit the staged changes (git commit -m)")))
            }
        }
        .padding(10)
    }

    private func branchSection(_ branches: [GitBranch]) -> some View {
        let local = branches.filter { !$0.isRemote }
        let remote = branches.filter { $0.isRemote }
        let selected = branches.first { $0.name == selectedBranchName }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(L10n.t("分支", "Branches"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("新建分支…", "New Branch…")) {
                    newBranchName = ""
                    showNewBranchSheet = true
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(model.gitBusy)
            }
            ForEach(local + remote, id: \.name) { branch in
                branchRow(branch, isSelected: branch.name == selectedBranchName)
            }
            HStack(spacing: 8) {
                Text(selected == nil ? L10n.t("选一个分支再点切换（远端分支会创建同名本地跟踪分支）", "Pick a branch, then click Switch (a remote branch gets a local tracking branch with the same name)") : L10n.t("已选：\(selected?.name ?? "")", "Selected: \(selected?.name ?? "")"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button(L10n.t("切换", "Switch")) {
                    guard let selected else { return }
                    Task { await model.gitSwitch(to: selected) }
                }
                .disabled(model.gitBusy || selected == nil || selected?.isCurrent == true)
            }
            .padding(.top, 3)
        }
        .padding(10)
    }

    private func branchRow(_ branch: GitBranch, isSelected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: branch.isCurrent ? "checkmark" : (isSelected ? "circle.inset.filled" : "circle"))
                .font(.system(size: 10))
                .foregroundStyle(branch.isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 14)
            Text(branch.name)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            if branch.isRemote {
                Text(L10n.t("远端", "remote"))
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { selectedBranchName = branch.name }
        .help(branch.isRemote
            ? L10n.t("远端跟踪分支 \(branch.name)：切换会在本地创建同名跟踪分支并切过去（git switch \(GitBranchSupport.checkoutName(for: branch))）", "Remote tracking branch \(branch.name): switching creates a local tracking branch with the same name and checks it out (git switch \(GitBranchSupport.checkoutName(for: branch)))")
            : branch.name)
    }

    private func commitHistorySection(_ commits: [GitCommit]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("最近提交", "Recent Commits"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if commits.isEmpty {
                Text(L10n.t("还没有提交。", "No commits yet."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(commits, id: \.hash) { commit in
                    HStack(alignment: .top, spacing: 6) {
                        Text(commit.shortHash)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 56, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(commit.subject)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Text("\(commit.authorName) · \(GitTimeFormat.relative(commit.date))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .help("\(commit.shortHash)  \(commit.authorName) <\(commit.authorEmail)>\n\(commit.dateISO8601)\n\(commit.subject)")
                }
            }
        }
        .padding(10)
    }

    // MARK: - 右列：diff

    private func diffPane(status: GitStatus) -> some View {
        VStack(spacing: 0) {
            diffHeader
            Hairline()
            diffBody
        }
    }

    private var diffHeader: some View {
        HStack(spacing: 6) {
            if let row = model.gitSelectedChange {
                Text(row.section.badge)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(badgeColor(row.section))
                    .frame(width: 16, height: 16)
                    .background(badgeColor(row.section).opacity(0.16), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                Text(row.path)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(row.staged ? L10n.t("暂存区 ↔ HEAD", "Staged ↔ HEAD") : L10n.t("工作区 ↔ 暂存区", "Working Tree ↔ Staged"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                Text("Diff")
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var diffBody: some View {
        switch model.gitDiff {
        case .none:
            diffPlaceholder(L10n.t("从左侧选一个改动文件查看 diff。", "Select a changed file on the left to see its diff."))
        case .hint(let text):
            diffPlaceholder(text)
        case .loading:
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.t("正在读取 diff…", "Reading diff…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(_, _, let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(L10n.t("读取 diff 失败", "Couldn't Read Diff"), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .loaded(_, _, let text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                diffPlaceholder(L10n.t("没有差异（可能只是文件模式等元数据变化）。", "No differences (maybe only metadata changed, such as file mode)."))
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(GitDiffText.attributed(text))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func diffPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 新建分支 sheet

    private var newBranchSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("新建分支", "New Branch"))
                .font(.headline)
            Text(L10n.t("从当前 HEAD 新建并立即切换（git switch --create）。分支名会先经过校验（不能以 - 开头、不能含空格等）。", "Create a branch from the current HEAD and switch to it right away (git switch --create). The name is validated first — it can't start with - or contain spaces."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(L10n.t("分支名", "Branch name"), text: $newBranchName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { createBranch() }
            HStack {
                Spacer()
                Button(L10n.t("取消", "Cancel")) { showNewBranchSheet = false }
                Button(L10n.t("新建并切换", "Create and Switch")) { createBranch() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private func createBranch() {
        let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        showNewBranchSheet = false
        Task { await model.gitCreateBranch(name: name) }
    }
}

/// diff 文本着色：加行绿、减行红、区块头青、文件头加粗次要色、上下文默认色。
enum GitDiffText {
    static func attributed(_ diff: String) -> AttributedString {
        var result = AttributedString()
        let addition = Color(nsColor: .systemGreen)
        let deletion = Color(nsColor: .systemRed)
        let hunk = Color(nsColor: .systemTeal)
        let header = Color(nsColor: .secondaryLabelColor)
        for line in GitDiffSupport.lines(from: diff) {
            var piece = AttributedString(line.text + "\n")
            switch line.kind {
            case .addition:
                piece.foregroundColor = addition
            case .deletion:
                piece.foregroundColor = deletion
            case .hunk:
                piece.foregroundColor = hunk
            case .fileHeader:
                piece.foregroundColor = header
                piece.font = .system(size: 11, weight: .semibold, design: .monospaced)
            case .meta:
                piece.foregroundColor = header
            case .context:
                break
            }
            result.append(piece)
        }
        return result
    }
}

/// 侧栏底部的 Git 状态条：当前分支 + 改动数 / 冲突数；点开 Git 面板（没有项目 / 非仓库时不显示）。
struct SidebarGitBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            GitWindow.show(model: model)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(branchText)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let summary = changeSummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("打开 Git 面板 (⇧⌘G)", "Open the Git panel (⇧⌘G)"))
    }

    private var branchText: String {
        guard let status = model.gitState?.loadedStatus else { return "Git" }
        if status.detachedHEAD { return "detached HEAD" }
        return status.branch ?? "Git"
    }

    private var changeSummary: String? {
        guard let status = model.gitState?.loadedStatus else { return nil }
        if status.hasConflicts { return L10n.t("冲突 \(status.conflicted.count)", "\(status.conflicted.count) conflicts") }
        let count = GitChangeList.rows(from: status).count
        return count > 0 ? L10n.t("\(count) 处改动", "\(count) changes") : L10n.t("干净", "Clean")
    }
}
