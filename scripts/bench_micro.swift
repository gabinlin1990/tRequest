// Core JSON 微基准（由 scripts/bench.sh 编译，链接 .build/release 的 TRequestCore 构建产物）。
// 生成一份约 200 KB 的紧凑 JSON，量 JSONTools 的 prettyJSON / tokenize / tokenizeRanges /
// validateJSON / minifyJSON 单次耗时（毫秒）与该进程峰值内存。
// 输出一行 JSON 到 stdout。
import Foundation
import TRequestCore

func nowNS() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func makeJSON(targetBytes: Int = 200_000) -> String {
    var items: [String] = []
    var size = 24
    var i = 0
    while size < targetBytes {
        i += 1
        let tags: String
        switch i % 3 {
        case 0: tags = "[\"alpha\",\"beta\",\"gamma\"]"
        case 1: tags = "[\"alpha\",\"beta\"]"
        default: tags = "[\"alpha\"]"
        }
        let score = 50 + (i * 37) % 50
        let item = "{\"id\":\(i),\"name\":\"用户\(String(format: "%04d", i))\",\"email\":\"user\(String(format: "%04d", i))@example.com\",\"active\":\(i % 3 == 0 ? "false" : "true"),\"score\":\(score).25,\"tags\":\(tags),\"note\":\"tRequest benchmark fixture xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}"
        items.append(item)
        size += item.utf8.count + 1
    }
    return "{\"code\":0,\"total\":\(items.count),\"items\":[\(items.joined(separator: ","))]}"
}

func stats(_ values: [Double]) -> [String: Double] {
    let sorted = values.sorted()
    let median = sorted[sorted.count / 2]
    let mean = values.reduce(0, +) / Double(values.count)
    return [
        "min": (sorted.first! * 1000).rounded() / 1000,
        "median": (median * 1000).rounded() / 1000,
        "mean": (mean * 1000).rounded() / 1000,
        "max": (sorted.last! * 1000).rounded() / 1000,
    ]
}

func measure(_ iterations: Int, _ body: () -> Void) -> [String: Double] {
    var times: [Double] = []
    for _ in 0..<iterations {
        let start = nowNS()
        body()
        let elapsed = Double(nowNS() - start) / 1_000_000.0
        times.append(elapsed)
    }
    return stats(times)
}

let text = makeJSON()
let jsonBytes = text.utf8.count
let iterations = 15

// 预热（首次调用会把页 / 字体 / 分配器热身）
_ = JSONTools.prettyJSON(text)
_ = JSONTools.tokenize(text)
_ = JSONTools.tokenizeRanges(text)
_ = JSONTools.validateJSON(text)

var prettySize = 0
var prettyResult: String?
let pretty = measure(iterations) {
    prettyResult = JSONTools.prettyJSON(text)
    prettySize = prettyResult?.utf8.count ?? 0
}
prettyResult = nil

var minifySize = 0
var minifyResult: String?
let minify = measure(iterations) {
    minifyResult = JSONTools.minifyJSON(text)
    minifySize = minifyResult?.utf8.count ?? 0
}
minifyResult = nil

var tokenCount = 0
let tokenize = measure(iterations) {
    tokenCount = JSONTools.tokenize(text).count
}
let tokenizeRanges = measure(iterations) {
    tokenCount = JSONTools.tokenizeRanges(text).count
}
let validate = measure(iterations) {
    _ = JSONTools.validateJSON(text)
}

var usage = rusage()
getrusage(RUSAGE_SELF, &usage)
let maxRSSMB = Double(usage.ru_maxrss) / 1_048_576.0

let result: [String: Any] = [
    "json_bytes": jsonBytes,
    "iterations": iterations,
    "pretty_bytes": prettySize,
    "minify_bytes": minifySize,
    "token_count": tokenCount,
    "prettyJSON_ms": pretty,
    "minifyJSON_ms": minify,
    "tokenize_ms": tokenize,
    "tokenizeRanges_ms": tokenizeRanges,
    "validateJSON_ms": validate,
    "max_rss_mb": (maxRSSMB * 100).rounded() / 100,
]
let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
