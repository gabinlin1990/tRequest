import Foundation

/// 环境列表的增删改（纯逻辑，不碰磁盘）：id 保留、重名自动编号、统一排序。
///
/// 磁盘读写走 `ProjectStore`（`listEnvironments()` / `save(environment:)` / `delete(environmentID:)`）。
/// 这里只处理内存里的 `[APIEnvironment]`，供 App 的环境编辑器与测试使用。
public enum EnvironmentEditing {
    /// 新建环境的默认名字。
    public static let defaultName = "新环境"

    /// 与 `ProjectStore.listEnvironments()` 相同的排序：按名称本地化排序。
    public static func sorted(_ environments: [APIEnvironment]) -> [APIEnvironment] {
        environments.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 生成不重名的环境名：`base` 已被占用时追加「 2」「 3」…
    ///
    /// - 名字去两端空白；空名回退 `defaultName`。
    /// - `excluding` 是正在改名的那条环境自己：它现在占的名字不算冲突（改回原名 / 只改大小写不会莫名加编号）。
    public static func uniqueName(_ base: String, in environments: [APIEnvironment], excluding: UUID? = nil) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = trimmed.isEmpty ? defaultName : trimmed
        let taken = Set(
            environments
                .filter { $0.id != excluding }
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        if !taken.contains(stem) { return stem }
        var suffix = 2
        while taken.contains("\(stem) \(suffix)") {
            suffix += 1
        }
        return "\(stem) \(suffix)"
    }

    /// 新建一个环境（名字自动去重，id 新生成）。
    public static func makeEnvironment(
        named name: String = defaultName,
        in environments: [APIEnvironment],
        variables: [KeyValueItem] = []
    ) -> APIEnvironment {
        APIEnvironment(name: uniqueName(name, in: environments), variables: variables)
    }

    /// 在列表末尾新建一个环境并返回它。
    @discardableResult
    public static func addEnvironment(
        named name: String = defaultName,
        to environments: inout [APIEnvironment],
        variables: [KeyValueItem] = []
    ) -> APIEnvironment {
        let environment = makeEnvironment(named: name, in: environments, variables: variables)
        environments.append(environment)
        return environment
    }

    /// 重命名环境：去空白，空名忽略；重名自动编号；名字没变返回 false。id 不变。
    @discardableResult
    public static func renameEnvironment(id: UUID, to newName: String, in environments: inout [APIEnvironment]) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = environments.firstIndex(where: { $0.id == id }) else { return false }
        let unique = uniqueName(trimmed, in: environments, excluding: id)
        guard environments[index].name != unique else { return false }
        environments[index].name = unique
        return true
    }

    /// 从列表里移除环境并返回被移除的那条；找不到返回 nil。id 保持不变，调用方用它删 `environments/<id>.json`。
    @discardableResult
    public static func removeEnvironment(id: UUID, from environments: inout [APIEnvironment]) -> APIEnvironment? {
        guard let index = environments.firstIndex(where: { $0.id == id }) else { return nil }
        return environments.remove(at: index)
    }

    /// 在列表里按 id 找环境。
    public static func environment(withID id: UUID, in environments: [APIEnvironment]) -> APIEnvironment? {
        environments.first { $0.id == id }
    }

    /// 载入项目时恢复「上次选中的环境」：本地状态里存的 id 还在就选它，否则「无环境」（nil）。
    /// 不自动改选别的环境——避免无意间把请求发到用户没选的环境。
    public static func restoredSelection(storedID: UUID?, in environments: [APIEnvironment]) -> UUID? {
        guard let storedID, environments.contains(where: { $0.id == storedID }) else { return nil }
        return storedID
    }
}
