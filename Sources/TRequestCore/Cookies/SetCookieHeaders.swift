import Foundation

/// 从 `HTTPURLResponse.allHeaderFields` 里收集 **多条** `Set-Cookie` 头。
///
/// 为什么需要：`HTTPResponse.headers` 是 `[String: String]`，同名头只能留一条；而一个响应可以带多条
/// `Set-Cookie`。`URLResponse.allHeaderFields` 是字典，`Foundation`（CFNetwork）会把重复的 `Set-Cookie`
/// 用 `, ` 拼成**一个**值（`Set-Cookie: a=1; Path=/, b=2; Path=/`）——不能简单 `components(separatedBy: ", ")`，
/// 因为 `Expires=Wed, 21 Oct 2015 07:28:00 GMT` 里也有逗号。
///
/// 规则：只在**引号外**、且逗号后面紧跟「合法的 cookie 名 + `=`」（名字里不允许空白 / `;` / `,` / `=`）时才切。
/// `Wed, 21 Oct 2015 07:28:00 GMT; Path=/` 的 `21 Oct 2015 07:28:00 GMT` 不是 `name=` 形式 → 不切。
public enum SetCookieHeaders {
    /// 从 `allHeaderFields` 里按名字（大小写不敏感）挑出 `Set-Cookie` 的值，逐条拆开返回。
    /// 保序：字典里先遇到的 key 先出（`allHeaderFields` 本身是字典，同名不同大小写 key 的先后不保证）。
    public static func collect(from allHeaderFields: [AnyHashable: Any]) -> [String] {
        var values: [String] = []
        for (key, value) in allHeaderFields {
            let name = (key as? String) ?? "\(key)"
            guard name.caseInsensitiveCompare("Set-Cookie") == .orderedSame else { continue }
            let text = (value as? String) ?? "\(value)"
            values.append(contentsOf: splitCombined(text))
        }
        return values
    }

    /// 把可能被合并成一条的 `Set-Cookie` 值拆回多条（逗号分隔，但跳过 `Expires` 日期里的逗号 / 引号里的逗号）。
    /// 本来就只有一条时原样返回（去两端空白，丢掉空串）。
    public static func splitCombined(_ value: String) -> [String] {
        let chars = Array(value)
        var pieces: [String] = []
        var start = 0
        var inQuotes = false
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "\"" {
                inQuotes.toggle()
                index += 1
                continue
            }
            if char == ",", !inQuotes, startsNewCookie(after: index, in: chars) {
                let piece = String(chars[start..<index]).trimmingCharacters(in: .whitespaces)
                if !piece.isEmpty { pieces.append(piece) }
                start = index + 1
            }
            index += 1
        }
        let tail = String(chars[start...]).trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { pieces.append(tail) }
        return pieces
    }

    /// 逗号后是不是一条新 cookie 的开头（`name=`；名字是合法 token，且 `=` 之前没有空白 / `;` / `,`）。
    private static func startsNewCookie(after commaIndex: Int, in chars: [Character]) -> Bool {
        var index = commaIndex + 1
        while index < chars.count, chars[index] == " " || chars[index] == "\t" {
            index += 1
        }
        let nameStart = index
        while index < chars.count {
            let char = chars[index]
            if char == "=" {
                return index > nameStart
            }
            if char == ";" || char == "," || char == " " || char == "\t" || char == "\"" {
                return false
            }
            index += 1
        }
        return false
    }
}
