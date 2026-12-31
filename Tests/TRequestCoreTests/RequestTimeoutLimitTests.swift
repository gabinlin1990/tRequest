import XCTest
@testable import TRequestCore

/// 全局「请求超时（秒）」偏好的取值范围 / 读取兜底（`RequestTimeoutLimit`）。
final class RequestTimeoutLimitTests: XCTestCase {

    func testRangeAndDefault() {
        XCTAssertEqual(RequestTimeoutLimit.defaultSeconds, 60)
        XCTAssertEqual(RequestTimeoutLimit.range.lowerBound, 1)
        XCTAssertEqual(RequestTimeoutLimit.range.upperBound, 3600)
    }

    func testIsAllowedAcceptsOnlyFiniteValuesInsideRange() {
        XCTAssertTrue(RequestTimeoutLimit.isAllowed(1))
        XCTAssertTrue(RequestTimeoutLimit.isAllowed(30))
        XCTAssertTrue(RequestTimeoutLimit.isAllowed(60))
        XCTAssertTrue(RequestTimeoutLimit.isAllowed(3600))
        XCTAssertTrue(RequestTimeoutLimit.isAllowed(12.5))

        XCTAssertFalse(RequestTimeoutLimit.isAllowed(0))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(-1))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(0.5))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(3600.01))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(30_303_030), "旧版本能写进去的无上限值必须拒绝")
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(.nan))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(.infinity))
        XCTAssertFalse(RequestTimeoutLimit.isAllowed(-.infinity))
    }

    func testEffectivePassesThroughAllowedValues() {
        XCTAssertEqual(RequestTimeoutLimit.effective(1), 1)
        XCTAssertEqual(RequestTimeoutLimit.effective(30), 30)
        XCTAssertEqual(RequestTimeoutLimit.effective(60), 60)
        XCTAssertEqual(RequestTimeoutLimit.effective(3600), 3600)
        XCTAssertEqual(RequestTimeoutLimit.effective(12.5), 12.5)
    }

    func testEffectiveFallsBackToDefaultForMissingOrNonPositiveValues() {
        // 没设置过（UserDefaults.double 缺键 = 0）
        XCTAssertEqual(RequestTimeoutLimit.effective(0), 60)
        XCTAssertEqual(RequestTimeoutLimit.effective(-3), 60)
        XCTAssertEqual(RequestTimeoutLimit.effective(.nan), 60)
        XCTAssertEqual(RequestTimeoutLimit.effective(.infinity), 60)
        XCTAssertEqual(RequestTimeoutLimit.effective(-.infinity), 60)
    }

    func testEffectiveClampsOutOfRangeStoredValues() {
        // 旧版本没有上限校验留下的值：不能让请求「永远不超时」
        XCTAssertEqual(RequestTimeoutLimit.effective(30_303_030), 3600)
        XCTAssertEqual(RequestTimeoutLimit.effective(3600.5), 3600)
        // 大于 0 但小于下限：夹到 1 秒
        XCTAssertEqual(RequestTimeoutLimit.effective(0.5), 1)
    }
}
