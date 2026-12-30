import Foundation

/// `.trequest/secrets.json` 的内容：**secret 变量**（`KeyValueItem.isSecret == true`）的真值。
///
/// secret 变量的值不进仓库文件（不进 Git）：`environments/<id>.json` / `collections/<id>.json` 里
/// secret 条目的 `value` 写空串，真值只存在本机 `.trequest/secrets.json`（`.trequest/` 已 gitignore；
/// 目录 0700、文件 0600）。`ProjectStore` 保存环境 / 集合时自动拆分（`strippingSecrets`），
/// 载入时按条目 `id` 合并回内存（`fillingSecrets`）——运行期 `{{key}}` 解析到真值。
///
/// 文件结构：
/// ```json
/// {
///   "schemaVersion": 1,
///   "secrets": {
///     "<所属环境 / 集合的 id>": {
///       "<变量条目的 id>": "明文值"
///     }
///   }
/// }
/// ```
/// - 外层 key：变量所属的仓库文件 id（`APIEnvironment.id` / `CollectionGroup.id` 的 UUID 字符串）。
///   一个集合文件里的集合级变量、所有分组变量、所有请求级变量都属于这个集合的作用域。
/// - 内层 key：变量条目 `KeyValueItem.id`（UUID 字符串）——改变量名不丢 secret，同层重名也不串。
/// - 值为空串的条目不写（不留垃圾）。
public struct ProjectSecrets: Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    /// 作用域（环境 / 集合 id）→（变量条目 id → 明文值）。
    public var secrets: [String: [String: String]]

    public init(schemaVersion: Int = ProjectSecrets.currentSchemaVersion, secrets: [String: [String: String]] = [:]) {
        self.schemaVersion = schemaVersion
        self.secrets = secrets
    }

    public var isEmpty: Bool { secrets.values.allSatisfy(\.isEmpty) }

    /// 取某个作用域下某个变量条目的 secret 真值。
    public func secret(scope: UUID, itemID: UUID) -> String? {
        secrets[scope.uuidString]?[itemID.uuidString]
    }

    /// 某个作用域的全部 secret（[变量条目 id: 明文]）。
    public func scopeValues(_ scope: UUID) -> [String: String] {
        secrets[scope.uuidString] ?? [:]
    }

    /// 某个作用域在文件里有没有记录。
    public func hasScope(_ scope: UUID) -> Bool {
        secrets[scope.uuidString] != nil
    }

    /// 用给定映射**替换**整个作用域（保存时用：删掉的 secret 条目随之清掉）；空映射 = 删除该作用域。
    /// 值为空串的条目不写。
    public mutating func replaceScope(_ scope: UUID, with values: [String: String]) {
        let cleaned = values.filter { !$0.value.isEmpty }
        if cleaned.isEmpty {
            secrets.removeValue(forKey: scope.uuidString)
        } else {
            secrets[scope.uuidString] = cleaned
        }
    }

    /// 删除整个作用域（删环境 / 删集合时用）。
    public mutating func removeScope(_ scope: UUID) {
        secrets.removeValue(forKey: scope.uuidString)
    }
}

extension ProjectSecrets: Codable {
    enum CodingKeys: String, CodingKey {
        case schemaVersion, secrets
    }

    /// 容忍解码：缺字段 / 坏类型一律回退（schemaVersion 默认 1，secrets 默认空表），不崩。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        self.secrets = (try? container.decodeIfPresent([String: [String: String]].self, forKey: .secrets)) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(secrets, forKey: .secrets)
    }
}

/// `.trequest/secrets.json` 的文件读写（原子写、目录 0700 / 文件 0600；读损坏文件回退空表）。
public struct ProjectSecretStore {
    /// 文件名（在项目 `.trequest/` 下）。
    public static let fileName = "secrets.json"

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// 项目根 → `<root>/.trequest/secrets.json`。
    public init(projectRoot: URL) {
        self.fileURL = projectRoot
            .appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true)
            .appendingPathComponent(Self.fileName)
    }

    /// 读取：文件缺失 / 损坏 / 结构不对一律回退空表（不抛错、不记告警）。
    public func load() -> ProjectSecrets {
        guard let data = try? Data(contentsOf: fileURL) else { return ProjectSecrets() }
        return (try? JSONCoding.decode(ProjectSecrets.self, from: data)) ?? ProjectSecrets()
    }

    /// 原子写入（同目录临时文件 + 替换），并收紧权限：目录 0700、文件 0600。
    public func save(_ secrets: ProjectSecrets) throws {
        let fileManager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONCoding.encode(secrets)
            let tempURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
            do {
                try data.write(to: tempURL, options: .atomic)
                SecureFilePermissions.hardenDirectory(directory)
                SecureFilePermissions.hardenFile(tempURL)
                if fileManager.fileExists(atPath: fileURL.path) {
                    _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
                } else {
                    try fileManager.moveItem(at: tempURL, to: fileURL)
                }
                SecureFilePermissions.hardenFile(fileURL)
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
        } catch {
            throw ProjectStoreError.writeFailed(fileURL, error.localizedDescription)
        }
    }
}

// MARK: - secret 变量的拆分 / 合并（写盘前拆、载入后合）

/// secret 变量拆分：把 `isSecret == true` 的条目值取出来（[变量条目 id: 明文]），条目 value 清空。
public enum SecretVariables {
    /// 就地拆分一组变量条目：secret 条目的值进 `secrets`（空值不记），条目 value 置空串。
    public static func strip(_ items: inout [KeyValueItem], into secrets: inout [String: String]) {
        for index in items.indices where items[index].isSecret {
            let value = items[index].value
            if !value.isEmpty {
                secrets[items[index].id.uuidString] = value
            }
            items[index].value = ""
        }
    }

    /// 把 secret 真值按条目 id 填回 secret 条目（缺失的保持空串；非 secret 条目不动）。
    public static func fill(_ items: inout [KeyValueItem], from secrets: [String: String]) {
        guard !secrets.isEmpty else { return }
        for index in items.indices where items[index].isSecret {
            if let value = secrets[items[index].id.uuidString] {
                items[index].value = value
            }
        }
    }
}

extension APIEnvironment {
    /// 拆出 secret 变量：返回（写仓库文件用的副本：secret 值写空串, [变量条目 id: 明文]）。
    /// 原值不变。导出 / 分享环境时也用它，明文永远不会出现在导出的 JSON 里。
    public func strippingSecrets() -> (environment: APIEnvironment, secrets: [String: String]) {
        var copy = self
        var secrets: [String: String] = [:]
        SecretVariables.strip(&copy.variables, into: &secrets)
        return (copy, secrets)
    }

    /// 把本机 secrets（[变量条目 id: 明文]）合并回 secret 变量。
    public func fillingSecrets(_ secrets: [String: String]) -> APIEnvironment {
        guard !secrets.isEmpty else { return self }
        var copy = self
        SecretVariables.fill(&copy.variables, from: secrets)
        return copy
    }
}

extension APIRequest {
    /// 拆出请求级 secret 变量（`variables`）；没有变量时原样返回、secrets 为空。
    public func strippingSecrets() -> (request: APIRequest, secrets: [String: String]) {
        guard var items = variables, !items.isEmpty else { return (self, [:]) }
        var secrets: [String: String] = [:]
        SecretVariables.strip(&items, into: &secrets)
        var copy = self
        copy.variables = items
        return (copy, secrets)
    }

    /// 把本机 secrets 合并回请求级 secret 变量。
    public func fillingSecrets(_ secrets: [String: String]) -> APIRequest {
        guard !secrets.isEmpty, var items = variables, !items.isEmpty else { return self }
        SecretVariables.fill(&items, from: secrets)
        var copy = self
        copy.variables = items
        return copy
    }
}

extension CollectionGroup {
    /// 拆出整棵集合树里的 secret 变量（集合级 + 各分组 + 各请求级 variables）：
    /// 返回（副本：secret 值写空串, [变量条目 id: 明文]）。原值不变。
    ///
    /// 集合文件里所有层级的 secret 都放在 `secrets.json` 的 **集合 id** 作用域下。
    public func strippingSecrets() -> (collection: CollectionGroup, secrets: [String: String]) {
        var secrets: [String: String] = [:]
        var copy = self
        copy.stripSecretsRecursively(into: &secrets)
        return (copy, secrets)
    }

    /// 把本机 secrets（[变量条目 id: 明文]）合并回整棵集合树里的 secret 变量。
    public func fillingSecrets(_ secrets: [String: String]) -> CollectionGroup {
        guard !secrets.isEmpty else { return self }
        var copy = self
        copy.fillSecretsRecursively(from: secrets)
        return copy
    }

    private mutating func stripSecretsRecursively(into secrets: inout [String: String]) {
        if var collectionVariables = variables, !collectionVariables.isEmpty {
            SecretVariables.strip(&collectionVariables, into: &secrets)
            variables = collectionVariables
        }
        for index in items.indices {
            switch items[index] {
            case .request(var request):
                if var requestVariables = request.variables, !requestVariables.isEmpty {
                    SecretVariables.strip(&requestVariables, into: &secrets)
                    request.variables = requestVariables
                }
                items[index] = .request(request)
            case .group(var group):
                group.stripSecretsRecursively(into: &secrets)
                items[index] = .group(group)
            }
        }
    }

    private mutating func fillSecretsRecursively(from secrets: [String: String]) {
        if var collectionVariables = variables, !collectionVariables.isEmpty {
            SecretVariables.fill(&collectionVariables, from: secrets)
            variables = collectionVariables
        }
        for index in items.indices {
            switch items[index] {
            case .request(var request):
                if var requestVariables = request.variables, !requestVariables.isEmpty {
                    SecretVariables.fill(&requestVariables, from: secrets)
                    request.variables = requestVariables
                }
                items[index] = .request(request)
            case .group(var group):
                group.fillSecretsRecursively(from: secrets)
                items[index] = .group(group)
            }
        }
    }
}
