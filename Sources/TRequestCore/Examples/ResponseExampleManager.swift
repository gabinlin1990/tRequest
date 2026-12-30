import Foundation

/// 一次「新增示例」的结果：新数组 + 新增的那条 + 淘汰条数 + 新数组的 JSON 总字节数。
public struct ResponseExampleAddOutcome: Equatable, Sendable {
    /// 作用后的示例数组（新增已加入，超上限时最旧的已淘汰）。
    public let examples: [ResponseExample]
    /// 实际加入的那条（正文已按 `maxBodyBytes` 收口）。
    public let added: ResponseExample
    /// 因条数 / 总字节上限被淘汰的旧示例条数（0 = 没超上限）。
    public let evictedCount: Int
    /// 作用后数组按项目 JSON（`JSONCoding.encode`）算的总字节数。
    public let totalBytes: Int

    public init(examples: [ResponseExample], added: ResponseExample, evictedCount: Int, totalBytes: Int) {
        self.examples = examples
        self.added = added
        self.evictedCount = evictedCount
        self.totalBytes = totalBytes
    }
}

/// `APIRequest.examples` 的增删改与上限控制（纯逻辑，不改磁盘；落盘 / 撤销由 App 的集合改动流程负责）。
///
/// 上限策略（`ResponseExampleLimits`：单请求 20 条 / 100 KB / 单条正文 16 KB）：
/// - **新增**：先把新示例正文按 `maxBodyBytes` 收口（UTF-8 前缀，不劈字符，截了标 `bodyTruncated`），追加到末尾；
///   然后**淘汰最旧的**（按 `savedAt` 升序，`savedAt` 相同按数组下标靠前先淘汰）直到条数 ≤ 20 且
///   JSON 总字节 ≤ 100 KB；**永远保留刚新增的那条**（即使它自己就超 100 KB，也只留它一条）。
///   淘汰是确定性的，结果进 `ResponseExampleAddOutcome.evictedCount`，App 可提示「已自动淘汰最旧的 N 条」。
/// - **删除**：按 id 删；没有这条时返回原数组（调用方比对条数判断是否删掉）。
/// - **重命名**：名字去首尾空白后为空 → 拒绝（返回 nil）；id 不存在 → nil；可重复，不强制唯一。
/// - **总字节**：`totalBytes` = `JSONCoding.encode(examples)` 的 UTF-8 字节数（含格式化缩进，与落盘体积一致）。
public enum ResponseExampleManager {

    /// 示例数组按项目 JSON 编码后的字节数（`JSONCoding.encode`：格式化 + 键排序，与 `collections/<id>.json` 一致）。
    public static func totalBytes(_ examples: [ResponseExample]) -> Int {
        (try? JSONCoding.encode(examples).count) ?? examples.reduce(0) { $0 + $1.bodyText.utf8.count + $1.name.utf8.count + 256 }
    }

    /// 把单条示例的正文按 `limits.maxBodyBytes` 收口（幂等）：超了就截 UTF-8 前缀、标 `bodyTruncated`、
    /// `bodyByteCount` 至少是截断前的正文大小（二进制占位 / 正常大小的示例原样返回）。
    public static func normalizedBody(_ example: ResponseExample, limits: ResponseExampleLimits = .default) -> ResponseExample {
        var copy = example
        let textBytes = copy.bodyText.utf8.count
        if textBytes > limits.maxBodyBytes {
            copy.bodyText = RequestHistorySlimming.utf8Prefix(copy.bodyText, maxBytes: limits.maxBodyBytes)
            copy.bodyTruncated = true
            copy.bodyByteCount = max(copy.bodyByteCount, textBytes)
        }
        if copy.bodyTruncated {
            copy.bodyByteCount = max(copy.bodyByteCount, copy.bodyText.utf8.count)
        }
        copy.omittedSensitiveHeaderCount = max(0, copy.omittedSensitiveHeaderCount)
        return copy
    }

    /// 只按条数 / 总字节上限淘汰（不改正文）：超出时从最旧的（`savedAt` 小；相同则下标靠前）开始删，`keeping` 指定的 id 永不删。
    public static func normalized(
        _ examples: [ResponseExample],
        limits: ResponseExampleLimits = .default,
        keeping: UUID? = nil
    ) -> [ResponseExample] {
        var list = examples
        var guardCount = list.count
        while guardCount > 0 {
            guardCount -= 1
            let overCount = list.count > limits.maxExamplesPerRequest
            let overBytes = totalBytes(list) > limits.maxTotalBytesPerRequest
            guard overCount || overBytes else { break }
            guard let index = oldestRemovableIndex(in: list, keeping: keeping) else { break }
            list.remove(at: index)
        }
        return list
    }

    /// 新增一条示例（追加 + 正文收口 + 超上限淘汰最旧）。
    public static func add(
        _ example: ResponseExample,
        to examples: [ResponseExample],
        limits: ResponseExampleLimits = .default
    ) -> ResponseExampleAddOutcome {
        var added = normalizedBody(example, limits: limits)
        // id 与已有条目撞了（手改文件 / 复用同一个 id）：换一个新 id，保证数组里 id 唯一。
        if examples.contains(where: { $0.id == added.id }) {
            added.id = UUID()
        }
        var list = examples
        list.append(added)
        let before = list.count
        list = normalized(list, limits: limits, keeping: added.id)
        return ResponseExampleAddOutcome(
            examples: list,
            added: added,
            evictedCount: before - list.count,
            totalBytes: totalBytes(list)
        )
    }

    /// 按 id 删除；没有这条时原样返回。
    public static func remove(id: UUID, from examples: [ResponseExample]) -> [ResponseExample] {
        guard examples.contains(where: { $0.id == id }) else { return examples }
        return examples.filter { $0.id != id }
    }

    /// 按 id 重命名（去首尾空白）：名字为空或 id 不存在返回 nil（不改）；允许与其它示例重名。
    public static func rename(id: UUID, name: String, in examples: [ResponseExample]) -> [ResponseExample]? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = examples.firstIndex(where: { $0.id == id }) else { return nil }
        var list = examples
        list[index].name = trimmed
        return list
    }

    /// 最旧的可淘汰下标：`savedAt` 最小；相同则下标靠前；`keeping` 指向的那条跳过。没有可淘汰的返回 nil。
    private static func oldestRemovableIndex(in list: [ResponseExample], keeping: UUID?) -> Int? {
        var best: Int?
        for index in list.indices {
            if let keeping, list[index].id == keeping { continue }
            guard let current = best else {
                best = index
                continue
            }
            let candidate = list[index]
            let incumbent = list[current]
            if candidate.savedAt < incumbent.savedAt {
                best = index
            }
        }
        return best
    }
}
