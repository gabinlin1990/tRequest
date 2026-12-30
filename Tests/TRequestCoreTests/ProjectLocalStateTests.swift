import XCTest
@testable import TRequestCore

/// `.trequest/state.json` 的本地状态模型：`ProjectLocalState` + `RunnerDraftState`（批量运行配置草稿）。
final class ProjectLocalStateTests: XCTestCase {

    func testRunnerDraftStateRoundTrip() throws {
        let draft = RunnerDraftState(
            collectionID: UUID(),
            requestIDs: [UUID(), UUID()],
            environmentID: UUID(),
            concurrency: 12,
            stopOnFirstFailure: true
        )
        let data = try JSONCoding.encode(draft)
        let decoded = try JSONCoding.decode(RunnerDraftState.self, from: data)
        XCTAssertEqual(decoded, draft)
    }

    func testRunnerDraftStateClampsAndToleratesBadFields() throws {
        // 逐字段类型不对 / 越界 → 回退默认值（不崩）。
        let json = """
        {
          "collectionID": "not-a-uuid",
          "requestIDs": "oops",
          "environmentID": 42,
          "concurrency": 999,
          "stopOnFirstFailure": "yes"
        }
        """
        let decoded = try JSONCoding.decode(RunnerDraftState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.collectionID)
        XCTAssertEqual(decoded.requestIDs, [])
        XCTAssertNil(decoded.environmentID)
        XCTAssertEqual(decoded.concurrency, RunnerConfiguration.defaultConcurrency, "越界并发回退默认")
        XCTAssertFalse(decoded.stopOnFirstFailure)

        XCTAssertEqual(RunnerDraftState(concurrency: 0).concurrency, RunnerConfiguration.defaultConcurrency)
        XCTAssertEqual(RunnerDraftState(concurrency: -3).concurrency, RunnerConfiguration.defaultConcurrency)
        XCTAssertEqual(RunnerDraftState(concurrency: 32).concurrency, 32)
        XCTAssertEqual(RunnerDraftState(concurrency: 1).concurrency, 1)
        XCTAssertEqual(RunnerDraftState(concurrency: 33).concurrency, RunnerConfiguration.defaultConcurrency)

        // 缺字段的草稿（只写了布尔）也能解码。
        let partial = try JSONCoding.decode(RunnerDraftState.self, from: Data(#"{"stopOnFirstFailure":true}"#.utf8))
        XCTAssertEqual(partial, RunnerDraftState(stopOnFirstFailure: true))
    }

    func testProjectLocalStateRoundTripWithRunnerDraft() throws {
        let draft = RunnerDraftState(
            collectionID: UUID(),
            requestIDs: [UUID()],
            environmentID: UUID(),
            concurrency: 5,
            stopOnFirstFailure: true
        )
        let state = ProjectLocalState(
            selectedEnvironmentID: UUID(),
            contextVariables: ["token": "abc"],
            runnerDraft: draft
        )
        let data = try JSONCoding.encode(state)
        let decoded = try JSONCoding.decode(ProjectLocalState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.runnerDraft, draft)
    }

    func testProjectLocalStateWithoutRunnerDraftOmitsKeyAndDecodesNil() throws {
        let state = ProjectLocalState(selectedEnvironmentID: UUID(), contextVariables: ["a": "b"])
        let data = try JSONCoding.encode(state)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("runnerDraft"), "没保存过草稿时不写键（旧 state.json 形状不变）")
        let decoded = try JSONCoding.decode(ProjectLocalState.self, from: data)
        XCTAssertNil(decoded.runnerDraft)
        XCTAssertEqual(decoded, state)

        // 旧版本 state.json（没有 runnerDraft 键）照常解码。
        let old = """
        {"schemaVersion": 1, "selectedEnvironmentID": null, "contextVariables": {"k": "v"}}
        """
        let oldDecoded = try JSONCoding.decode(ProjectLocalState.self, from: Data(old.utf8))
        XCTAssertNil(oldDecoded.runnerDraft)
        XCTAssertEqual(oldDecoded.contextVariables, ["k": "v"])
    }

    func testProjectLocalStateCorruptRunnerDraftFallsBackToNilKeepingOtherFields() throws {
        let json = """
        {
          "schemaVersion": 1,
          "selectedEnvironmentID": null,
          "contextVariables": {"k": "v"},
          "runnerDraft": ["not", "an", "object"]
        }
        """
        let decoded = try JSONCoding.decode(ProjectLocalState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.runnerDraft, "坏掉的 runnerDraft 当作没存")
        XCTAssertEqual(decoded.contextVariables, ["k": "v"], "其它字段不受影响")
    }
}
