import Foundation

/// Postman `pm.*` 脚本兼容垫片的 JS 源码（迁移入口）。
///
/// 设计约束（见 `docs/ARCHITECTURE.md` §3「Postman `pm.*` 兼容垫片」）：
/// - 只活在预置 JS 层：所有读写都走现有 native 桥接操作（`env.*` / `context.*` / `request.*` /
///   `response.*` / `assert.record`），不新增任何宿主能力（没有文件 / 进程 / 网络 / 新宿主对象）；
/// - `pm` 及其子对象一律 `Object.create(null)` 建（无原型链），脚本 `pm.variables.set("__proto__", …)`
///   只当普通字符串键写进 Swift 侧字典，不会污染 `Object.prototype`，也拿不到任何 native 函数引用；
/// - 失败语义对齐现有 `assert.*` 收集模型：`pm.expect` 在 `pm.test` 回调里 throw（被 `pm.test` 捕获记一条失败），
///   在顶层则直接记一条失败断言并继续执行；`pm.response.to.have.status` 不满足时只记失败断言、不 throw；
///   `pm.response.json()` 对非法 / 截断的响应体 throw（与 Postman 一致，在 `pm.test` 内则记该测试失败）。
enum PmShim {

    /// JS 安装器：`(call, hostError, logWith, withRequest, withResponse, withPmRequest) -> void`。
    /// 由 `ScriptSession.preludeSource` 在沙箱里调用，定义 `globalThis.pm` 与 `globalThis.postman`。
    static let source = #"""
    (function (call, hostError, logWith, withRequest, withResponse, withPmRequest) {
      "use strict";

      function makeNullObject() { return Object.create(null); }

      function writeOutcome(name, passed, message, actual, expected, kind) {
        try {
          call("assert.record", [
            String(name),
            !!passed,
            String(message),
            actual === undefined || actual === null ? null : String(actual),
            expected === undefined || expected === null ? null : String(expected),
            kind ? String(kind) : "pmTest"
          ]);
        } catch (ignored) {}
      }

      function shorten(text, limit) {
        var value = String(text);
        if (value.length <= limit) return value;
        return value.slice(0, limit) + "…";
      }

      function describe(value) {
        if (typeof value === "string") return JSON.stringify(value);
        if (value === undefined) return "undefined";
        if (value === null) return "null";
        if (typeof value === "number" || typeof value === "boolean") return String(value);
        if (typeof value === "function") return "[Function]";
        if (typeof value === "object") {
          try {
            var text = JSON.stringify(value);
            if (typeof text === "string") return shorten(text, 160);
          } catch (ignored) {}
        }
        try { return shorten(String(value), 160); } catch (ignored2) { return "[object]"; }
      }

      function deepEqual(left, right) {
        if (left === right) return true;
        if (typeof left === "number" && typeof right === "number" && left !== left && right !== right) return true;
        if (left === null || right === null || typeof left !== "object" || typeof right !== "object") return false;
        var leftIsArray = Array.isArray(left);
        var rightIsArray = Array.isArray(right);
        if (leftIsArray !== rightIsArray) return false;
        if (leftIsArray) {
          if (left.length !== right.length) return false;
          for (var i = 0; i < left.length; i++) {
            if (!deepEqual(left[i], right[i])) return false;
          }
          return true;
        }
        var leftKeys = Object.keys(left);
        var rightKeys = Object.keys(right);
        if (leftKeys.length !== rightKeys.length) return false;
        for (var j = 0; j < leftKeys.length; j++) {
          var key = leftKeys[j];
          if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
          if (!deepEqual(left[key], right[key])) return false;
        }
        return true;
      }

      function valueType(value) {
        if (value === null) return "null";
        if (Array.isArray(value)) return "array";
        return typeof value;
      }

      // 嵌套 pm.test 时用深度计数：>0 表示当前在某个 pm.test 回调里，pm.expect 失败要 throw 让 pm.test 捕获。
      var testDepth = 0;

      function expectationFailure(negated, positiveMessage, negativeMessage, actualDesc, expectedDesc) {
        var message = negated ? negativeMessage : positiveMessage;
        if (testDepth > 0) {
          var error = new Error(message);
          error.pmExpectation = true;
          error.pmActual = actualDesc;
          error.pmExpected = expectedDesc;
          throw error;
        }
        writeOutcome("pm.expect", false, "pm.expect 断言失败：" + message, actualDesc, expectedDesc, "pmTest");
      }

      function makeExpectation(actual, negated, deep) {
        var self = makeNullObject();

        function check(condition, positiveMessage, negativeMessage, expectedDesc) {
          var ok = negated ? !condition : condition;
          if (ok) return self;
          expectationFailure(negated, positiveMessage, negativeMessage, describe(actual), expectedDesc);
          return self;
        }

        self.equal = function (expected) {
          var matched = deep ? deepEqual(actual, expected) : actual === expected;
          var label = deep ? " 深度等于 " : " 等于 ";
          return check(matched,
            "期望 " + describe(actual) + label + describe(expected),
            "期望 " + describe(actual) + (deep ? " 不深度等于 " : " 不等于 ") + describe(expected),
            describe(expected));
        };
        self.eq = self.equal;
        self.eql = function (expected) {
          return check(deepEqual(actual, expected),
            "期望 " + describe(actual) + " 深度等于 " + describe(expected),
            "期望 " + describe(actual) + " 不深度等于 " + describe(expected),
            describe(expected));
        };
        Object.defineProperty(self, "ok", {
          get: function () {
            return check(!!actual,
              "期望 " + describe(actual) + " 为真值（truthy）",
              "期望 " + describe(actual) + " 为假值（falsy）",
              undefined);
          }
        });
        Object.defineProperty(self, "true", {
          get: function () {
            return check(actual === true,
              "期望为 true，实际 " + describe(actual),
              "期望不为 true，实际 " + describe(actual),
              "true");
          }
        });
        Object.defineProperty(self, "false", {
          get: function () {
            return check(actual === false,
              "期望为 false，实际 " + describe(actual),
              "期望不为 false，实际 " + describe(actual),
              "false");
          }
        });
        self.include = function (item) {
          var contained = false;
          if (typeof actual === "string") {
            contained = typeof item === "string" && actual.indexOf(item) >= 0;
          } else if (Array.isArray(actual)) {
            for (var i = 0; i < actual.length; i++) {
              if (actual[i] === item || deepEqual(actual[i], item)) { contained = true; break; }
            }
          } else if (actual !== null && typeof actual === "object" && item !== null && typeof item === "object") {
            contained = true;
            var keys = Object.keys(item);
            for (var j = 0; j < keys.length; j++) {
              var k = keys[j];
              if (!Object.prototype.hasOwnProperty.call(actual, k) || !deepEqual(actual[k], item[k])) {
                contained = false;
                break;
              }
            }
          }
          return check(contained,
            "期望 " + describe(actual) + " 包含 " + describe(item),
            "期望 " + describe(actual) + " 不包含 " + describe(item),
            describe(item));
        };
        self.contain = self.include;
        self.includes = self.include;
        self.property = function (name, value) {
          var key = String(name);
          var hasProperty = actual !== null && actual !== undefined &&
            (typeof actual === "object" || typeof actual === "function") &&
            Object.prototype.hasOwnProperty.call(actual, key);
          var hasExpectedValue = arguments.length >= 2;
          var matched = hasProperty && (!hasExpectedValue || deepEqual(actual[key], value));
          var positive;
          if (!hasProperty) {
            positive = "期望 " + describe(actual) + " 具有属性 " + key;
          } else if (hasExpectedValue && !matched) {
            positive = "期望 " + describe(actual) + " 的属性 " + key + " 等于 " + describe(value) +
              "，实际为 " + describe(actual[key]);
          } else {
            positive = "期望 " + describe(actual) + " 具有属性 " + key;
          }
          var negative = hasExpectedValue
            ? "期望 " + describe(actual) + " 不具有属性 " + key + " = " + describe(value)
            : "期望 " + describe(actual) + " 不具有属性 " + key;
          var expectedDesc = hasExpectedValue ? "属性 " + key + " = " + describe(value) : "属性 " + key;
          return check(matched, positive, negative, expectedDesc);
        };
        self.above = function (expected) {
          var matched = typeof actual === "number" && typeof expected === "number" && actual > expected;
          return check(matched,
            "期望 " + describe(actual) + " 大于 " + describe(expected),
            "期望 " + describe(actual) + " 不大于 " + describe(expected),
            describe(expected));
        };
        self.greaterThan = self.above;
        self.below = function (expected) {
          var matched = typeof actual === "number" && typeof expected === "number" && actual < expected;
          return check(matched,
            "期望 " + describe(actual) + " 小于 " + describe(expected),
            "期望 " + describe(actual) + " 不小于 " + describe(expected),
            describe(expected));
        };
        self.lessThan = self.below;
        function checkType(type) {
          var expectedType = String(type);
          var actualType = valueType(actual);
          return check(actualType === expectedType,
            "期望类型为 " + expectedType + "，实际类型为 " + actualType,
            "期望类型不为 " + expectedType + "，实际类型为 " + actualType,
            expectedType);
        }
        self.a = function (type) { return checkType(type); };
        self.an = function (type) { return checkType(type); };

        var chainNames = ["to", "be", "been", "is", "that", "which", "and", "has", "have", "with", "at", "of", "same", "but", "does", "still", "also"];
        for (var c = 0; c < chainNames.length; c++) {
          Object.defineProperty(self, chainNames[c], { get: function () { return self; } });
        }
        Object.defineProperty(self, "not", { get: function () { return makeExpectation(actual, !negated, deep); } });
        Object.defineProperty(self, "deep", { get: function () { return makeExpectation(actual, negated, true); } });
        return self;
      }

      function makeStore(prefix) {
        var store = makeNullObject();
        store.get = function (key) { return call(prefix + ".get", [String(key)]); };
        store.set = function (key, value) { return call(prefix + ".set", [String(key), String(value)]); };
        store.unset = function (key) { return call(prefix + ".unset", [String(key)]); };
        store.has = function (key) { return call(prefix + ".has", [String(key)]); };
        return store;
      }

      // pm.variables → context（脚本级变量）；get / has 找不到时回退到 env（环境变量）。
      var pmVariables = makeNullObject();
      pmVariables.get = function (key) {
        var value = call("context.get", [String(key)]);
        if (value === null || value === undefined) return call("env.get", [String(key)]);
        return value;
      };
      pmVariables.set = function (key, value) { return call("context.set", [String(key), String(value)]); };
      pmVariables.unset = function (key) { return call("context.unset", [String(key)]); };
      pmVariables.has = function (key) {
        if (call("context.has", [String(key)])) return true;
        return call("env.has", [String(key)]);
      };

      // pm.collectionVariables → 集合级变量（只读快照：当前集合的启用的变量；没有集合上下文时就是空表）。
      // 读（get / has）走 native collection.*；写（set / unset）不支持（脚本改不了项目集合），首次写记一条 warning。
      var collectionWriteWarningLogged = false;
      function warnCollectionVariablesReadOnly() {
        if (collectionWriteWarningLogged) return;
        collectionWriteWarningLogged = true;
        logWith(["[pm] pm.collectionVariables 只读：tRequest 脚本不能修改集合变量（已忽略写入；要改运行时变量请用 pm.environment 或 pm.variables）"]);
      }
      var pmCollectionVariables = makeNullObject();
      pmCollectionVariables.get = function (key) { return call("collection.get", [String(key)]); };
      pmCollectionVariables.has = function (key) { return call("collection.has", [String(key)]) === true; };
      pmCollectionVariables.set = function () { warnCollectionVariablesReadOnly(); return undefined; };
      pmCollectionVariables.unset = function () { warnCollectionVariablesReadOnly(); return false; };

      // pm.request：映射 request 桥（前置脚本 + 传入请求快照的后置脚本）。
      var pmRequest = null;
      if (withPmRequest) {
        pmRequest = makeNullObject();
        Object.defineProperty(pmRequest, "url", {
          get: function () {
            var raw = String(call("request.getUrl", []));
            var url = makeNullObject();
            url.raw = raw;
            url.toString = function () { return raw; };
            return url;
          }
        });
        Object.defineProperty(pmRequest, "method", {
          get: function () { return call("request.getMethod", []); }
        });
        Object.defineProperty(pmRequest, "body", {
          get: function () {
            if (!call("request.isBodyEditable", [])) {
              logWith(["[pm] pm.request.body 仅支持 raw / 空请求体；form / multipart / binary 请求体返回 null"]);
              return null;
            }
            var raw = String(call("request.getBody", []));
            var body = makeNullObject();
            body.raw = raw;
            body.mode = "raw";
            body.toString = function () { return raw; };
            return body;
          }
        });
        var pmRequestHeaders = makeNullObject();
        pmRequestHeaders.get = function (name) { return call("request.getHeader", [String(name)]); };
        pmRequestHeaders.has = function (name) { return call("request.hasHeader", [String(name)]); };
        pmRequestHeaders.set = function (name, value) { call("request.setHeader", [String(name), String(value)]); };
        pmRequestHeaders.upsert = function (name, value) { call("request.setHeader", [String(name), String(value)]); };
        pmRequestHeaders.add = function (name, value) { call("request.setHeader", [String(name), String(value)]); };
        pmRequestHeaders.remove = function (name) { return call("request.removeHeader", [String(name)]); };
        pmRequestHeaders.toObject = function () { return call("request.getHeaders", []); };
        pmRequest.headers = pmRequestHeaders;
      }

      // pm.response：仅后置脚本（withResponse）。
      var pmResponse = null;
      function checkResponseStatus(expected) {
        var actual = call("response.getStatus", []);
        var expectedText = String(expected);
        var ok = false;
        if (typeof expected === "number") {
          ok = expected === actual;
        } else if (typeof expected === "string") {
          var trimmed = expected.replace(/^\s+|\s+$/g, "");
          if (/^[0-9]+$/.test(trimmed)) {
            ok = parseInt(trimmed, 10) === actual;
          } else {
            ok = trimmed.toLowerCase() === String(call("response.getStatusText", [])).toLowerCase();
          }
        }
        if (ok) return;
        writeOutcome(
          "status",
          false,
          "期望状态码 " + expectedText + "，实际 " + actual,
          String(actual),
          expectedText,
          "statusEquals"
        );
      }
      if (withResponse) {
        pmResponse = makeNullObject();
        Object.defineProperty(pmResponse, "code", { get: function () { return call("response.getStatus", []); } });
        Object.defineProperty(pmResponse, "status", { get: function () { return call("response.getStatusText", []); } });
        Object.defineProperty(pmResponse, "responseTime", { get: function () { return call("response.getDurationMs", []); } });
        pmResponse.size = function () {
          var body = call("response.getBodyByteCount", []);
          var header = call("response.getHeaderByteCount", []);
          var size = makeNullObject();
          size.body = body;
          size.header = header;
          size.total = body + header;
          return size;
        };
        var pmResponseHeaders = makeNullObject();
        pmResponseHeaders.get = function (name) { return call("response.getHeader", [String(name)]); };
        pmResponseHeaders.has = function (name) { return call("response.getHeader", [String(name)]) !== null; };
        pmResponseHeaders.all = function () { return call("response.getHeaders", []); };
        pmResponse.headers = pmResponseHeaders;
        pmResponse.text = function () { return call("response.getBody", []); };
        pmResponse.json = function () {
          if (call("response.isBodyTruncated", [])) {
            throw hostError("pm.response.json() 失败：响应体超过读取上限已截断，无法解析完整 JSON");
          }
          var text = call("response.getBody", []);
          try {
            return JSON.parse(text);
          } catch (parseError) {
            throw hostError("pm.response.json() 失败：响应体不是合法 JSON（" + (parseError && parseError.message ? parseError.message : String(parseError)) + "）");
          }
        };
        var pmResponseHave = makeNullObject();
        pmResponseHave.status = function (expected) { checkResponseStatus(expected); };
        var pmResponseTo = makeNullObject();
        pmResponseTo.have = pmResponseHave;
        pmResponse.to = pmResponseTo;
      }

      function errorMessage(error) {
        if (error && typeof error === "object") {
          try {
            if (error.message !== undefined && error.message !== null) return String(error.message);
          } catch (ignored) {}
        }
        return String(error);
      }

      function pmTest(name, fn) {
        var rawName = name === undefined || name === null ? "" : String(name).replace(/^\s+|\s+$/g, "");
        var label = rawName.length > 0 ? rawName : "pm.test";
        if (typeof fn !== "function") {
          writeOutcome(label, false, "pm.test 需要传入测试回调函数", undefined, undefined, "pmTest");
          return;
        }
        testDepth++;
        try {
          fn();
        } catch (error) {
          testDepth--;
          var actual;
          var expected;
          try {
            if (error && error.pmExpectation === true) {
              actual = error.pmActual;
              expected = error.pmExpected;
            }
          } catch (ignored) {}
          writeOutcome(label, false, errorMessage(error), actual, expected, "pmTest");
          return;
        }
        testDepth--;
        writeOutcome(label, true, "测试通过", undefined, undefined, "pmTest");
      }

      var pm = makeNullObject();
      pm.variables = pmVariables;
      pm.environment = makeStore("env");
      pm.globals = makeStore("context");
      pm.collectionVariables = pmCollectionVariables;
      if (pmRequest !== null) pm.request = pmRequest;
      if (pmResponse !== null) pm.response = pmResponse;
      pm.test = pmTest;
      pm.expect = function (actual) { return makeExpectation(actual, false, false); };
      globalThis.pm = pm;

      // postman.setNextRequest：Runner 顺序控制在宿主侧，脚本层 no-op + 记一条 warning。
      var postman = makeNullObject();
      postman.setNextRequest = function (name) {
        logWith(["[pm] postman.setNextRequest 暂不支持（请求顺序由 tRequest Runner 控制），已忽略：" + (name === undefined || name === null ? "" : String(name))]);
      };
      globalThis.postman = postman;
    })
    """#
}
