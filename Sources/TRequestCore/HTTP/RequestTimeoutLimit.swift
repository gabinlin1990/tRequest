import Foundation

/// 全局「请求超时（秒）」偏好（`requestTimeoutSeconds`）的取值范围与读取兜底。
///
/// 设置窗（`--settings-helper` 里的 `SettingsWindowModel`）与主进程（`AppModel` 发送 / SSE / WebSocket / Runner
/// 读偏好处）共用这一份规则，避免两边各写一个魔数：
/// - **可写范围**：`1...3600` 秒（含端点）。超出范围 / 非有限值：helper 拒绝写入并提示；主进程读取时兜底。
/// - **默认**：60 秒（没设置过 / 旧值不合法时）。
/// - **旧数据兜底**（`effective(_:)`）：非有限或 ≤ 0 → 默认 60；大于上限 → 夹到 3600；小于下限 → 夹到 1
///   （旧版本没有上限校验，偏好里可能留着 `30303030` 这类值；读出来不能让请求「永远不超时」）。
public enum RequestTimeoutLimit {

    /// 默认超时秒数（与设置窗文案「默认 60 秒」一致；Core 里 `HTTPClient.send(timeout:)` 等默认值同值）。
    public static let defaultSeconds: TimeInterval = 60

    /// 允许的秒数范围：1…3600 秒。
    public static let range: ClosedRange<TimeInterval> = 1...3600

    /// 是否是可写入的合法值（有限且落在 `range` 内）。
    public static func isAllowed(_ seconds: TimeInterval) -> Bool {
        seconds.isFinite && range.contains(seconds)
    }

    /// 读到的偏好值（或任何来源的全局超时）→ 实际生效的秒数：合法原样返回，不合法按下表兜底。
    ///
    /// - 非有限（NaN / ±∞）或 ≤ 0 → `defaultSeconds`（60）
    /// - 大于 `range.upperBound` → `range.upperBound`（3600）
    /// - 小于 `range.lowerBound`（> 0 的极小值）→ `range.lowerBound`（1）
    public static func effective(_ stored: TimeInterval) -> TimeInterval {
        guard stored.isFinite, stored > 0 else { return defaultSeconds }
        return min(max(stored, range.lowerBound), range.upperBound)
    }
}
