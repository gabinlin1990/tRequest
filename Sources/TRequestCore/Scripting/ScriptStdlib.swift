import Foundation
import CryptoKit
import Security

/// 脚本沙箱内置模块（0.4）：`require('<name>')` 白名单 + 原生运算桥。
///
/// 安全边界（见 `docs/SECURITY.md` / `docs/ARCHITECTURE.md` §3）：
/// - `require` 只认白名单里的 6 个内置模块（`crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`），
///   其它一律抛错并列出可用模块；**不提供**文件 / 进程 / 网络 / 动态加载能力；
/// - 模块对象全部在预置 JS 层用 `Object.create(null)` 现造，函数是普通 JS 闭包，只经现有 native 桥接操作
///   （`call(op, args)`）取结果，不把任何 Swift / 宿主对象暴露给脚本；
/// - 原生运算（摘要 / HMAC / 随机数 / URL 解析 / JSONPath）只在 Swift 侧算完返回字符串 / JSON 文本，
///   输入长度有上限（`maxCryptoInputBytes` / `maxJSONPathInputBytes`），防大字符串把内存吃光；
/// - 超时仍走 `ScriptEngine` 的 `JSContextGroupSetExecutionTimeLimit`（fail-closed），不新增线程 / 定时器。
public enum ScriptStdlib {

    /// 白名单模块名（`require()` 接受的参数；`node:` 前缀会被剥掉再匹配）。
    public static let moduleNames = ["crypto-js", "crypto", "assert", "url", "jsonpath", "querystring"]

    /// 单次摘要 / HMAC / 字节输入上限（4 MiB）——超过直接报错，不截断（截断会把签名算错）。
    public static let maxCryptoInputBytes = 4 * 1024 * 1024
    /// `jsonpath.query` 输入的 JSON 文本上限（8 MiB）。
    public static let maxJSONPathInputBytes = 8 * 1024 * 1024
    /// `crypto.randomBytes(n)` 的 `n` 上限（1 MiB）。
    public static let maxRandomBytes = 1024 * 1024

    /// 内置模块 JS 源码（安装器：`(call, hostError) -> void`，定义 `globalThis.require`）。
    ///
    /// 只在预置 JS 层实现；所有宿主运算走已有 `call(op, args)` 桥接操作：
    /// `crypto.digest` / `crypto.hmac` / `crypto.randomBytes` / `crypto.randomUUID` /
    /// `url.parse` / `url.resolve` / `jsonpath.query`（见 `ScriptSession.perform`）。
    static let source = #"""
    (function (call, hostError) {
      "use strict";

      var MAX_CRYPTO_BYTES = \#(maxCryptoInputBytes);
      var MAX_JSONPATH_BYTES = \#(maxJSONPathInputBytes);
      var MAX_RANDOM_BYTES = \#(maxRandomBytes);
      var MODULE_LIST_TEXT = "\#(moduleNames.joined(separator: ", "))";

      function makeNullObject() { return Object.create(null); }

      function describeValue(value) {
        if (typeof value === "string") return JSON.stringify(value);
        if (value === undefined) return "undefined";
        if (value === null) return "null";
        if (typeof value === "number" || typeof value === "boolean") return String(value);
        if (typeof value === "function") return "[Function]";
        if (typeof value === "object") {
          try {
            var text = JSON.stringify(value);
            if (typeof text === "string") return text.length > 160 ? text.slice(0, 160) + "…" : text;
          } catch (ignored) {}
        }
        try { return String(value); } catch (ignored2) { return "[object]"; }
      }

      // ---------- 字节 / 编码工具（纯 JS，不碰宿主） ----------

      function utf8Encode(text) {
        var str = String(text);
        var out = [];
        for (var i = 0; i < str.length; i++) {
          var code = str.charCodeAt(i);
          if (code >= 0xd800 && code <= 0xdbff && i + 1 < str.length) {
            var next = str.charCodeAt(i + 1);
            if (next >= 0xdc00 && next <= 0xdfff) {
              code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
              i++;
            }
          }
          if (code < 0x80) {
            out.push(code);
          } else if (code < 0x800) {
            out.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
          } else if (code < 0x10000) {
            out.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
          } else {
            out.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 0x3f), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
          }
        }
        return new Uint8Array(out);
      }

      function utf8Decode(bytes) {
        var out = "";
        var i = 0;
        while (i < bytes.length) {
          var first = bytes[i++];
          var code;
          if (first < 0x80) {
            code = first;
          } else if (first >= 0xf0 && i + 2 < bytes.length) {
            code = ((first & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f);
          } else if (first >= 0xe0 && i + 1 < bytes.length) {
            code = ((first & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f);
          } else if (first >= 0xc0 && i < bytes.length) {
            code = ((first & 0x1f) << 6) | (bytes[i++] & 0x3f);
          } else {
            code = 0xfffd;
          }
          if (code > 0xffff) {
            code -= 0x10000;
            out += String.fromCharCode(0xd800 + (code >> 10), 0xdc00 + (code & 0x3ff));
          } else {
            out += String.fromCharCode(code);
          }
        }
        return out;
      }

      function latin1Encode(text) {
        var str = String(text);
        var out = new Uint8Array(str.length);
        for (var i = 0; i < str.length; i++) out[i] = str.charCodeAt(i) & 0xff;
        return out;
      }

      function latin1Decode(bytes) {
        var out = "";
        for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
        return out;
      }

      var HEX_CHARS = "0123456789abcdef";

      function hexEncode(bytes) {
        var out = "";
        for (var i = 0; i < bytes.length; i++) {
          var byte = bytes[i];
          out += HEX_CHARS.charAt(byte >> 4) + HEX_CHARS.charAt(byte & 0x0f);
        }
        return out;
      }

      function hexNibble(code) {
        if (code >= 48 && code <= 57) return code - 48;
        if (code >= 97 && code <= 102) return code - 87;
        if (code >= 65 && code <= 70) return code - 55;
        return -1;
      }

      function hexDecode(text) {
        var str = String(text);
        if (str.length % 2 !== 0) throw hostError("无效的十六进制字符串（长度为奇数）");
        var out = new Uint8Array(str.length / 2);
        for (var i = 0; i < out.length; i++) {
          var hi = hexNibble(str.charCodeAt(i * 2));
          var lo = hexNibble(str.charCodeAt(i * 2 + 1));
          if (hi < 0 || lo < 0) throw hostError("无效的十六进制字符串");
          out[i] = (hi << 4) | lo;
        }
        return out;
      }

      var BASE64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

      function base64Encode(bytes) {
        var out = "";
        var i = 0;
        while (i + 2 < bytes.length) {
          var triple = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
          out += BASE64_CHARS.charAt((triple >> 18) & 0x3f) + BASE64_CHARS.charAt((triple >> 12) & 0x3f) +
            BASE64_CHARS.charAt((triple >> 6) & 0x3f) + BASE64_CHARS.charAt(triple & 0x3f);
          i += 3;
        }
        var remaining = bytes.length - i;
        if (remaining === 1) {
          var one = bytes[i] << 16;
          out += BASE64_CHARS.charAt((one >> 18) & 0x3f) + BASE64_CHARS.charAt((one >> 12) & 0x3f) + "==";
        } else if (remaining === 2) {
          var two = (bytes[i] << 16) | (bytes[i + 1] << 8);
          out += BASE64_CHARS.charAt((two >> 18) & 0x3f) + BASE64_CHARS.charAt((two >> 12) & 0x3f) +
            BASE64_CHARS.charAt((two >> 6) & 0x3f) + "=";
        }
        return out;
      }

      var BASE64_LOOKUP = null;
      function base64Value(code) {
        if (BASE64_LOOKUP === null) {
          BASE64_LOOKUP = makeNullObject();
          for (var i = 0; i < BASE64_CHARS.length; i++) BASE64_LOOKUP[BASE64_CHARS.charAt(i)] = i;
        }
        var value = BASE64_LOOKUP[String.fromCharCode(code)];
        return value === undefined ? -1 : value;
      }

      function base64Decode(text) {
        var cleaned = String(text).replace(/[\s\r\n]/g, "").replace(/-/g, "+").replace(/_/g, "/");
        var padding = 0;
        while (cleaned.length > 0 && cleaned.charAt(cleaned.length - 1) === "=") {
          cleaned = cleaned.slice(0, -1);
          padding++;
        }
        if (cleaned.length % 4 === 1) throw hostError("无效的 Base64 字符串");
        var out = [];
        var i = 0;
        while (i < cleaned.length) {
          var c0 = base64Value(cleaned.charCodeAt(i));
          var c1 = base64Value(cleaned.charCodeAt(i + 1));
          var c2 = i + 2 < cleaned.length ? base64Value(cleaned.charCodeAt(i + 2)) : 0;
          var c3 = i + 3 < cleaned.length ? base64Value(cleaned.charCodeAt(i + 3)) : 0;
          if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) throw hostError("无效的 Base64 字符串");
          var triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
          out.push((triple >> 16) & 0xff);
          if (i + 2 < cleaned.length) out.push((triple >> 8) & 0xff);
          if (i + 3 < cleaned.length) out.push(triple & 0xff);
          i += 4;
        }
        return new Uint8Array(out);
      }

      function ensureByteCapacity(size, label) {
        if (size > MAX_CRYPTO_BYTES) {
          throw hostError("crypto 输入过大（" + size + " 字节，上限 " + MAX_CRYPTO_BYTES + " 字节）" + (label ? "：" + label : ""));
        }
      }

      // UTF-8 编码后的字节数（不真的编码）。纯 ASCII 走正则快路径（C 速扫描，不是逐字符 JS 循环），
      // 其它逐字符计数；口径与 utf8Encode 一致（代理对算 4 字节、落单代理项算 3 字节）。
      function utf8ByteLength(text) {
        var str = String(text);
        if (/^[\u0000-\u007f]*$/.test(str)) return str.length;
        var bytes = 0;
        for (var i = 0; i < str.length; i++) {
          var code = str.charCodeAt(i);
          if (code < 0x80) {
            bytes += 1;
          } else if (code < 0x800) {
            bytes += 2;
          } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < str.length) {
            var next = str.charCodeAt(i + 1);
            if (next >= 0xdc00 && next <= 0xdfff) { bytes += 4; i++; } else { bytes += 3; }
          } else {
            bytes += 3;
          }
        }
        return bytes;
      }

      // 输入块：utf8 字符串只记 { text, size }，摘要时直接把字符串交给 native 转字节
      //（不走 JS 里逐字节的 utf8Encode + hexEncode —— 4 MiB 输入光这两步在慢机 / 调试构建上就接近 2 秒脚本超时）；
      // 其它输入（字节数组 / WordArray / hex / base64 / latin1 字符串）照旧转成 { bytes, size }。
      function concatChunks(chunks) {
        var total = 0;
        for (var i = 0; i < chunks.length; i++) total += chunks[i].size;
        var out = new Uint8Array(total);
        var offset = 0;
        for (var j = 0; j < chunks.length; j++) {
          var chunk = chunks[j];
          var bytes = chunk.bytes !== undefined ? chunk.bytes : utf8Encode(chunk.text);
          out.set(bytes, offset);
          offset += bytes.length;
        }
        return out;
      }

      // 摘要桥接：只有一块且是纯文本 → 传字符串给 native（native 侧按 UTF-8 转字节并查上限）；
      // 空输入 / 多块 / 字节块仍走 hex 通道（crypto.digest / crypto.hmac）。
      function digestChunks(algorithm, chunks, label) {
        if (chunks.length === 1 && chunks[0].text !== undefined) {
          return call("crypto.digestText", [algorithm, chunks[0].text, label]);
        }
        return call("crypto.digest", [algorithm, hexEncode(concatChunks(chunks))]);
      }

      function hmacChunks(algorithm, keyBytes, chunks, label) {
        if (chunks.length === 1 && chunks[0].text !== undefined) {
          return call("crypto.hmacText", [algorithm, hexEncode(keyBytes), chunks[0].text, label]);
        }
        return call("crypto.hmac", [algorithm, hexEncode(keyBytes), hexEncode(concatChunks(chunks))]);
      }

      function isArrayBufferView(value) {
        return typeof ArrayBuffer !== "undefined" && ArrayBuffer.isView && ArrayBuffer.isView(value);
      }

      function numberArrayToBytes(list) {
        ensureByteCapacity(list.length, "");
        var out = new Uint8Array(list.length);
        for (var i = 0; i < list.length; i++) {
          var number = Number(list[i]);
          if (!(number >= 0 && number <= 255) || number !== Math.floor(number)) {
            throw hostError("字节数组的元素必须是 0–255 的整数（第 " + i + " 个为 " + describeValue(list[i]) + "）");
          }
          out[i] = number;
        }
        return out;
      }

      // ---------- CryptoJS WordArray 子集 ----------

      function isWordArray(value) {
        return value !== null && typeof value === "object" && Array.isArray(value.words) && typeof value.sigBytes === "number";
      }

      function wordArrayFromBytes(bytes) {
        var words = [];
        var sigBytes = bytes.length;
        for (var i = 0; i < sigBytes; i++) {
          words[i >>> 2] = (words[i >>> 2] | 0) | ((bytes[i] & 0xff) << (24 - (i % 4) * 8));
        }
        return makeWordArray(words, sigBytes);
      }

      function wordArrayFromWords(words, sigBytes) {
        var clean = [];
        for (var i = 0; i < words.length; i++) clean.push(Number(words[i]) | 0);
        var size = sigBytes === undefined || sigBytes === null ? clean.length * 4 : Math.max(0, Math.floor(Number(sigBytes)));
        if (!(size === size)) size = 0;
        ensureByteCapacity(size, "");
        return makeWordArray(clean, size);
      }

      function wordArrayToBytes(value) {
        var sigBytes = Math.max(0, Math.floor(Number(value.sigBytes)));
        if (!(sigBytes === sigBytes)) sigBytes = 0;
        ensureByteCapacity(sigBytes, "");
        var words = value.words;
        var out = new Uint8Array(sigBytes);
        for (var i = 0; i < sigBytes; i++) {
          var word = words[i >>> 2];
          if (word === undefined || word === null) word = 0;
          out[i] = (Number(word) >>> (24 - (i % 4) * 8)) & 0xff;
        }
        return out;
      }

      function makeWordArray(words, sigBytes) {
        var wa = makeNullObject();
        wa.words = words;
        wa.sigBytes = sigBytes;
        wa.toString = function (encoder) {
          if (encoder !== undefined && encoder !== null && typeof encoder.stringify === "function") {
            return encoder.stringify(wa);
          }
          return hexEncode(wordArrayToBytes(wa));
        };
        wa.concat = function (other) {
          var a = wordArrayToBytes(wa);
          var b = toBytes(other, "concat 参数");
          var joined = new Uint8Array(a.length + b.length);
          joined.set(a, 0);
          joined.set(b, a.length);
          return wordArrayFromBytes(joined);
        };
        wa.clone = function () {
          return makeWordArray(wa.words.slice(0), wa.sigBytes);
        };
        return wa;
      }

      /// 把字符串 / WordArray / 字节数组统一成字节（字符串按 UTF-8）。
      function toBytes(value, what) {
        if (value === undefined || value === null) {
          throw hostError("crypto 的 " + what + " 不能为空（需要字符串、WordArray 或字节数组）");
        }
        if (typeof value === "string") {
          var encoded = utf8Encode(value);
          ensureByteCapacity(encoded.length, what);
          return encoded;
        }
        if (isWordArray(value)) return wordArrayToBytes(value);
        if (value instanceof Uint8Array) {
          ensureByteCapacity(value.length, what);
          return value;
        }
        if (typeof ArrayBuffer !== "undefined") {
          if (value instanceof ArrayBuffer) {
            ensureByteCapacity(value.byteLength, what);
            return new Uint8Array(value);
          }
          if (isArrayBufferView(value)) {
            ensureByteCapacity(value.byteLength, what);
            return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
          }
        }
        if (Array.isArray(value)) return numberArrayToBytes(value);
        throw hostError("crypto 的 " + what + " 必须是字符串、WordArray 或字节数组（实际为 " + describeValue(value) + "）");
      }

      // ---------- CryptoJS 模块 ----------

      function createCryptoJSModule() {
        function encoderBytes(value) {
          return isWordArray(value) ? wordArrayToBytes(value) : toBytes(value, "值");
        }

        var encHex = makeNullObject();
        encHex.parse = function (text) { return wordArrayFromBytes(hexDecode(String(text))); };
        encHex.stringify = function (value) { return hexEncode(encoderBytes(value)); };

        var encBase64 = makeNullObject();
        encBase64.parse = function (text) { return wordArrayFromBytes(base64Decode(String(text))); };
        encBase64.stringify = function (value) { return base64Encode(encoderBytes(value)); };

        var encUtf8 = makeNullObject();
        encUtf8.parse = function (text) { return wordArrayFromBytes(utf8Encode(String(text))); };
        encUtf8.stringify = function (value) { return utf8Decode(encoderBytes(value)); };

        var encLatin1 = makeNullObject();
        encLatin1.parse = function (text) { return wordArrayFromBytes(latin1Encode(String(text))); };
        encLatin1.stringify = function (value) { return latin1Decode(encoderBytes(value)); };

        var WordArray = makeNullObject();
        WordArray.create = function (input, sigBytes) {
          if (input === undefined || input === null) return makeWordArray([], 0);
          if (isWordArray(input)) {
            return makeWordArray(input.words.slice(0), sigBytes === undefined ? input.sigBytes : sigBytes);
          }
          if (input instanceof Uint8Array) {
            ensureByteCapacity(input.length, "WordArray.create");
            return wordArrayFromBytes(input);
          }
          if (typeof ArrayBuffer !== "undefined" && (input instanceof ArrayBuffer || isArrayBufferView(input))) {
            var view = input instanceof ArrayBuffer ? new Uint8Array(input) : new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
            ensureByteCapacity(view.length, "WordArray.create");
            return wordArrayFromBytes(view);
          }
          if (Array.isArray(input)) return wordArrayFromWords(input, sigBytes);
          if (typeof input === "string") return wordArrayFromBytes(utf8Encode(input));
          throw hostError("WordArray.create 需要 Uint8Array / ArrayBuffer / words 数组（实际为 " + describeValue(input) + "）");
        };
        WordArray.random = function (byteCount) {
          var count = Math.floor(Number(byteCount));
          if (!(count >= 0) || count > MAX_RANDOM_BYTES) {
            throw hostError("WordArray.random 的字节数必须是 0–" + MAX_RANDOM_BYTES + " 的整数");
          }
          return wordArrayFromBytes(hexDecode(call("crypto.randomBytes", [count])));
        };

        // crypto-js 的输入块：utf8 字符串记成 { text, size }（摘要时交给 native 转字节）；其它按原路转成 { bytes, size }。
        function cryptoJSChunk(value, what) {
          if (typeof value === "string") return { text: value, size: utf8ByteLength(value) };
          var bytes = toBytes(value, what);
          return { bytes: bytes, size: bytes.length };
        }

        function digestWordArray(algorithm, message) {
          var chunk = cryptoJSChunk(message, "message");
          ensureByteCapacity(chunk.size, "message");
          return wordArrayFromBytes(hexDecode(digestChunks(algorithm, [chunk], "message")));
        }

        function hmacWordArray(algorithm, message, key) {
          var messageChunk = cryptoJSChunk(message, "message");
          ensureByteCapacity(messageChunk.size, "message");
          var keyBytes = toBytes(key, "key");
          return wordArrayFromBytes(hexDecode(hmacChunks(algorithm, keyBytes, [messageChunk], "message")));
        }

        function makeHasherInstance(algorithm) {
          var hasher = makeNullObject();
          hasher.algorithm = algorithm;
          var chunks = [];
          var total = 0;
          hasher.update = function (message) {
            var chunk = cryptoJSChunk(message, "message");
            ensureByteCapacity(chunk.size, "message");
            total += chunk.size;
            ensureByteCapacity(total, "update");
            chunks.push(chunk);
            return hasher;
          };
          hasher.finalize = function (message) {
            if (message !== undefined && message !== null) hasher.update(message);
            var hexResult = digestChunks(algorithm, chunks, "message");
            chunks = [];
            total = 0;
            return wordArrayFromBytes(hexDecode(hexResult));
          };
          return hasher;
        }

        function makeHasherAlgo(algorithm) {
          var algo = makeNullObject();
          algo.algorithm = algorithm;
          algo.create = function () { return makeHasherInstance(algorithm); };
          return algo;
        }

        var algo = makeNullObject();
        algo.MD5 = makeHasherAlgo("md5");
        algo.SHA1 = makeHasherAlgo("sha1");
        algo.SHA256 = makeHasherAlgo("sha256");
        algo.SHA512 = makeHasherAlgo("sha512");

        var HMAC = makeNullObject();
        HMAC.create = function (hasher, key) {
          var algorithm = null;
          if (typeof hasher === "string") {
            algorithm = hasher;
          } else if (hasher !== null && typeof hasher === "object" && typeof hasher.algorithm === "string") {
            algorithm = hasher.algorithm;
          }
          if (algorithm === null) {
            throw hostError("CryptoJS.algo.HMAC.create 的第一个参数需要 CryptoJS.algo.SHA256 之类的 hasher（或其名字）");
          }
          var keyBytes = toBytes(key, "key");
          var chunks = [];
          var total = 0;
          var api = makeNullObject();
          api.update = function (message) {
            var chunk = cryptoJSChunk(message, "message");
            ensureByteCapacity(chunk.size, "message");
            total += chunk.size;
            ensureByteCapacity(total, "update");
            chunks.push(chunk);
            return api;
          };
          api.finalize = function (message) {
            if (message !== undefined && message !== null) api.update(message);
            var hexResult = hmacChunks(algorithm, keyBytes, chunks, "message");
            chunks = [];
            total = 0;
            return wordArrayFromBytes(hexDecode(hexResult));
          };
          return api;
        };
        algo.HMAC = HMAC;

        var cryptoJS = makeNullObject();
        var enc = makeNullObject();
        enc.Hex = encHex;
        enc.Base64 = encBase64;
        enc.Utf8 = encUtf8;
        enc.Latin1 = encLatin1;
        cryptoJS.enc = enc;
        var lib = makeNullObject();
        lib.WordArray = WordArray;
        cryptoJS.lib = lib;
        cryptoJS.algo = algo;

        cryptoJS.MD5 = function (message) { return digestWordArray("md5", message); };
        cryptoJS.SHA1 = function (message) { return digestWordArray("sha1", message); };
        cryptoJS.SHA256 = function (message) { return digestWordArray("sha256", message); };
        cryptoJS.SHA512 = function (message) { return digestWordArray("sha512", message); };
        cryptoJS.HmacMD5 = function (message, key) { return hmacWordArray("md5", message, key); };
        cryptoJS.HmacSHA1 = function (message, key) { return hmacWordArray("sha1", message, key); };
        cryptoJS.HmacSHA256 = function (message, key) { return hmacWordArray("sha256", message, key); };
        cryptoJS.HmacSHA512 = function (message, key) { return hmacWordArray("sha512", message, key); };
        return cryptoJS;
      }

      // ---------- Node crypto 子集 ----------

      function normalizeDigestAlgorithm(name) {
        var raw = String(name === undefined || name === null ? "" : name).toLowerCase().replace(/[-_]/g, "");
        if (raw === "md5" || raw === "sha1" || raw === "sha256" || raw === "sha512") return raw;
        throw hostError("不支持的摘要算法「" + String(name) + "」（支持 sha256 / sha1 / sha512 / md5）");
      }

      function normalizeInputEncoding(encoding) {
        if (encoding === undefined || encoding === null) return "utf8";
        var raw = String(encoding).toLowerCase();
        if (raw === "utf8" || raw === "utf-8") return "utf8";
        if (raw === "hex") return "hex";
        if (raw === "base64") return "base64";
        if (raw === "latin1" || raw === "binary") return "latin1";
        throw hostError("不支持的输入编码「" + String(encoding) + "」（支持 utf8 / hex / base64 / latin1）");
      }

      function nodeInputToBytes(data, encoding) {
        if (data === undefined || data === null) throw hostError("crypto 输入不能为空");
        if (typeof data === "string") {
          var chosen = normalizeInputEncoding(encoding);
          var bytes;
          if (chosen === "utf8") bytes = utf8Encode(data);
          else if (chosen === "hex") bytes = hexDecode(data);
          else if (chosen === "base64") bytes = base64Decode(data);
          else bytes = latin1Encode(data);
          ensureByteCapacity(bytes.length, "输入");
          return bytes;
        }
        return toBytes(data, "输入");
      }

      // node crypto 的输入块：utf8 字符串记成 { text, size }（摘要时交给 native 转字节）；
      // 其它（hex / base64 / latin1 字符串、字节数组、WordArray）照旧立刻转成 { bytes, size }。
      function nodeInputChunk(data, encoding) {
        if (data === undefined || data === null) throw hostError("crypto 输入不能为空");
        if (typeof data === "string" && normalizeInputEncoding(encoding) === "utf8") {
          return { text: data, size: utf8ByteLength(data) };
        }
        var bytes = nodeInputToBytes(data, encoding);
        return { bytes: bytes, size: bytes.length };
      }

      function encodeDigestOutput(bytes, encoding) {
        if (encoding === undefined || encoding === null) return bytes;
        var raw = String(encoding).toLowerCase();
        if (raw === "hex") return hexEncode(bytes);
        if (raw === "base64") return base64Encode(bytes);
        if (raw === "latin1" || raw === "binary") return latin1Decode(bytes);
        throw hostError("不支持的输出编码「" + String(encoding) + "」（支持 hex / base64 / latin1；不传则返回 Uint8Array）");
      }

      function makeDigestObject(algorithm, hmacKey) {
        var alg = normalizeDigestAlgorithm(algorithm);
        var keyBytes = hmacKey === undefined ? null : nodeInputToBytes(hmacKey, undefined);
        var chunks = [];
        var total = 0;
        var finalized = false;
        var digestor = makeNullObject();
        digestor.algorithm = alg;
        digestor.update = function (data, inputEncoding) {
          if (finalized) throw hostError("digest() 之后不能再调用 update()");
          var chunk = nodeInputChunk(data, inputEncoding);
          total += chunk.size;
          ensureByteCapacity(total, "输入");
          chunks.push(chunk);
          return digestor;
        };
        digestor.digest = function (outputEncoding) {
          if (finalized) throw hostError("digest() 只能调用一次");
          finalized = true;
          var hexResult = keyBytes === null
            ? digestChunks(alg, chunks, "输入")
            : hmacChunks(alg, keyBytes, chunks, "输入");
          chunks = [];
          total = 0;
          return encodeDigestOutput(hexDecode(hexResult), outputEncoding);
        };
        return digestor;
      }

      function createNodeCryptoModule() {
        var crypto = makeNullObject();
        crypto.createHash = function (algorithm) { return makeDigestObject(algorithm, undefined); };
        crypto.createHmac = function (algorithm, key) {
          if (key === undefined || key === null) throw hostError("createHmac 需要传入密钥（字符串或字节数组）");
          return makeDigestObject(algorithm, key);
        };
        crypto.randomUUID = function () { return String(call("crypto.randomUUID", [])); };
        crypto.randomBytes = function (size, callback) {
          if (typeof callback === "function") throw hostError("randomBytes 不支持回调形式（同步返回 Uint8Array）");
          var count = Math.floor(Number(size));
          if (!(count >= 0) || count > MAX_RANDOM_BYTES) {
            throw hostError("randomBytes 的字节数必须是 0–" + MAX_RANDOM_BYTES + " 的整数");
          }
          return hexDecode(call("crypto.randomBytes", [count]));
        };
        return crypto;
      }

      // ---------- assert 模块 ----------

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

      function createAssertModule() {
        function failWith(message) {
          throw hostError("AssertionError [ERR_ASSERTION]: " + message);
        }
        function withMessagePrefix(message, text) {
          return message !== undefined && message !== null && String(message).length > 0 ? String(message) + "：" + text : text;
        }
        function assertModule(value, message) {
          if (value) return;
          failWith(withMessagePrefix(message, "期望值为真值，实际为 " + describeValue(value)));
        }
        assertModule.ok = assertModule;
        assertModule.equal = function (actual, expected, message) {
          // eslint-disable-next-line eqeqeq
          if (actual == expected) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " == " + describeValue(expected)));
        };
        assertModule.notEqual = function (actual, expected, message) {
          // eslint-disable-next-line eqeqeq
          if (actual != expected) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " != " + describeValue(expected)));
        };
        assertModule.strictEqual = function (actual, expected, message) {
          if (actual === expected) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " === " + describeValue(expected)));
        };
        assertModule.notStrictEqual = function (actual, expected, message) {
          if (actual !== expected) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " !== " + describeValue(expected)));
        };
        assertModule.deepEqual = function (actual, expected, message) {
          if (deepEqual(actual, expected)) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " 深度等于 " + describeValue(expected)));
        };
        assertModule.deepStrictEqual = assertModule.deepEqual;
        assertModule.notDeepEqual = function (actual, expected, message) {
          if (!deepEqual(actual, expected)) return;
          failWith(withMessagePrefix(message, "期望 " + describeValue(actual) + " 不深度等于 " + describeValue(expected)));
        };
        assertModule.ifError = function (error) {
          if (error !== null && error !== undefined) {
            failWith("期望没有错误，实际为 " + describeValue(error));
          }
        };
        assertModule.fail = function (message) {
          failWith(message !== undefined && message !== null ? String(message) : "assert.fail() 被调用");
        };
        assertModule.throws = function (fn, expected, message) {
          if (typeof fn !== "function") failWith("assert.throws 的第一个参数必须是函数");
          if (typeof expected === "string" && message === undefined) {
            message = expected;
            expected = undefined;
          }
          var caught = null;
          var threw = false;
          try {
            fn();
          } catch (error) {
            threw = true;
            caught = error;
          }
          if (!threw) {
            failWith(withMessagePrefix(message, "期望函数抛出异常，但它正常返回了"));
          }
          if (expected === undefined) return;
          if (expected instanceof RegExp) {
            var text = caught !== null && caught !== undefined && caught.message !== undefined ? String(caught.message) : String(caught);
            if (expected.test(text)) return;
            failWith(withMessagePrefix(message, "期望异常消息匹配 " + String(expected) + "，实际为 " + describeValue(text)));
          }
          if (typeof expected === "function") {
            if (caught instanceof expected) return;
            failWith(withMessagePrefix(message, "期望抛出 " + (expected.name || "指定类型") + " 的错误，实际为 " + describeValue(caught)));
          }
          if (typeof expected === "object" && expected !== null) {
            var keys = Object.keys(expected);
            for (var i = 0; i < keys.length; i++) {
              var key = keys[i];
              var actualValue = caught === null || caught === undefined ? undefined : caught[key];
              if (!deepEqual(actualValue, expected[key])) {
                failWith(withMessagePrefix(message, "期望异常属性 " + key + " 为 " + describeValue(expected[key]) + "，实际为 " + describeValue(actualValue)));
              }
            }
            return;
          }
          failWith("assert.throws 的第二个参数只支持 RegExp / 构造函数 / 对象 / 消息字符串");
        };
        assertModule.strict = assertModule;
        return assertModule;
      }

      // ---------- querystring 模块 ----------

      function createQuerystringModule(qs) {
        qs.escape = function (text) { return encodeURIComponent(String(text)); };
        qs.unescape = function (text) {
          try {
            return decodeURIComponent(String(text));
          } catch (ignored) {
            return String(text);
          }
        };
        qs.parse = function (text, sep, eq) {
          var result = makeNullObject();
          var input = String(text === undefined || text === null ? "" : text);
          if (input.length === 0) return result;
          var separator = sep === undefined ? "&" : String(sep);
          var equals = eq === undefined ? "=" : String(eq);
          var pairs = input.split(separator);
          for (var i = 0; i < pairs.length; i++) {
            var pair = pairs[i];
            if (pair.length === 0) continue;
            var index = pair.indexOf(equals);
            var rawKey = index >= 0 ? pair.slice(0, index) : pair;
            var rawValue = index >= 0 ? pair.slice(index + equals.length) : "";
            var key = qs.unescape(rawKey.replace(/\+/g, " "));
            var value = qs.unescape(rawValue.replace(/\+/g, " "));
            if (Object.prototype.hasOwnProperty.call(result, key)) {
              if (Array.isArray(result[key])) result[key].push(value);
              else result[key] = [result[key], value];
            } else {
              result[key] = value;
            }
          }
          return result;
        };
        qs.stringify = function (object, sep, eq) {
          if (object === null || object === undefined || typeof object !== "object") {
            throw hostError("querystring.stringify 需要传入对象");
          }
          var separator = sep === undefined ? "&" : String(sep);
          var equals = eq === undefined ? "=" : String(eq);
          var parts = [];
          var keys = Object.keys(object);
          for (var i = 0; i < keys.length; i++) {
            var key = keys[i];
            var value = object[key];
            var encodedKey = qs.escape(key);
            if (Array.isArray(value)) {
              for (var j = 0; j < value.length; j++) {
                parts.push(encodedKey + equals + qs.escape(value[j] === undefined || value[j] === null ? "" : String(value[j])));
              }
            } else if (value === undefined || value === null) {
              parts.push(encodedKey + equals);
            } else {
              parts.push(encodedKey + equals + qs.escape(String(value)));
            }
          }
          return parts.join(separator);
        };
        return qs;
      }

      var querystringModule = createQuerystringModule(makeNullObject());

      // ---------- url 模块 ----------

      function createUrlModule() {
        var nodeUrl = makeNullObject();
        nodeUrl.parse = function (raw, parseQueryString) {
          var parsed = JSON.parse(call("url.parse", [String(raw)]));
          var result = makeNullObject();
          result.protocol = parsed.protocol;
          result.slashes = parsed.slashes;
          result.auth = parsed.auth;
          result.host = parsed.host;
          result.port = parsed.port;
          result.hostname = parsed.hostname;
          result.hash = parsed.hash;
          result.search = parsed.search;
          result.pathname = parsed.pathname;
          result.path = parsed.path;
          result.href = parsed.href;
          result.query = (parseQueryString && parsed.query !== null)
            ? querystringModule.parse(parsed.query)
            : parsed.query;
          return result;
        };
        nodeUrl.format = function (object) {
          if (object === null || object === undefined || typeof object !== "object") {
            throw hostError("url.format 需要传入对象");
          }
          var protocol = object.protocol ? String(object.protocol) : "";
          if (protocol.length > 0 && protocol.charAt(protocol.length - 1) !== ":") protocol += ":";
          var hostname = object.hostname ? String(object.hostname) : "";
          var port = object.port !== undefined && object.port !== null && String(object.port).length > 0 ? String(object.port) : "";
          var host = object.host ? String(object.host) : (hostname.length > 0 ? hostname + (port.length > 0 ? ":" + port : "") : "");
          var auth = "";
          if (object.auth) auth = String(object.auth) + "@";
          else if (object.username) auth = String(object.username) + (object.password ? ":" + String(object.password) : "") + "@";
          var pathname = object.pathname !== undefined && object.pathname !== null ? String(object.pathname) : "";
          var search = "";
          if (object.search !== undefined && object.search !== null) {
            search = String(object.search);
            if (search.length > 0 && search.charAt(0) !== "?") search = "?" + search;
          } else if (object.query !== undefined && object.query !== null) {
            var queryText = typeof object.query === "string" ? object.query : querystringModule.stringify(object.query);
            search = queryText.length > 0 ? "?" + queryText : "";
          }
          var hash = object.hash ? String(object.hash) : "";
          if (hash.length > 0 && hash.charAt(0) !== "#") hash = "#" + hash;
          var slashes = object.slashes === true || protocol === "http:" || protocol === "https:" || protocol === "ws:" || protocol === "wss:" || protocol === "ftp:";
          return protocol + (slashes && host.length > 0 ? "//" : "") + auth + host + pathname + search + hash;
        };
        nodeUrl.resolve = function (from, to) {
          return String(call("url.resolve", [String(from), String(to)]));
        };

        function URLClass(input, base) {
          if (!(this instanceof URLClass)) throw hostError("url.URL 需要用 new 调用");
          var raw = String(input);
          if (base !== undefined && base !== null) raw = call("url.resolve", [String(base), raw]);
          var parsed = JSON.parse(call("url.parse", [raw]));
          var protocol = parsed.protocol === null ? "" : String(parsed.protocol);
          var hostname = parsed.hostname === null ? "" : String(parsed.hostname);
          var port = parsed.port === null ? "" : String(parsed.port);
          var pathname = parsed.pathname === null ? "" : String(parsed.pathname);
          if (pathname.length === 0 && hostname.length > 0) pathname = "/";
          var auth = parsed.auth === null ? "" : String(parsed.auth);
          var colon = auth.indexOf(":");
          var username = colon >= 0 ? auth.slice(0, colon) : auth;
          var password = colon >= 0 ? auth.slice(colon + 1) : "";
          this.protocol = protocol;
          this.hostname = hostname;
          this.port = port;
          this.host = hostname.length > 0 ? hostname + (port.length > 0 ? ":" + port : "") : "";
          this.pathname = pathname;
          this.search = parsed.search === null ? "" : String(parsed.search);
          this.hash = parsed.hash === null ? "" : String(parsed.hash);
          this.username = username;
          this.password = password;
          this.href = String(parsed.href);
          var isSpecial = protocol === "http:" || protocol === "https:" || protocol === "ws:" || protocol === "wss:" || protocol === "ftp:";
          this.origin = isSpecial && this.host.length > 0 ? protocol + "//" + this.host : "null";
          this.searchParams = createSearchParams(querystringModule.parse(this.search.charAt(0) === "?" ? this.search.slice(1) : this.search));
          this.toString = function () { return this.href; };
          this.toJSON = function () { return this.href; };
        }
        nodeUrl.URL = URLClass;
        nodeUrl.URLSearchParams = function URLSearchParamsClass(init) {
          if (!(this instanceof URLSearchParamsClass)) throw hostError("url.URLSearchParams 需要用 new 调用");
          return createSearchParams(querystringModule.parse(init === undefined || init === null ? "" : String(init).replace(/^\?/, "")));
        };
        return nodeUrl;
      }

      function createSearchParams(parsed) {
        var params = makeNullObject();
        var keys = Object.keys(parsed);
        function valuesFor(name) {
          var key = String(name);
          if (!Object.prototype.hasOwnProperty.call(parsed, key)) return [];
          return Array.isArray(parsed[key]) ? parsed[key] : [parsed[key]];
        }
        params.get = function (name) {
          var values = valuesFor(name);
          return values.length > 0 ? values[0] : null;
        };
        params.getAll = function (name) { return valuesFor(name); };
        params.has = function (name) { return Object.prototype.hasOwnProperty.call(parsed, String(name)); };
        params.keys = function () { return keys.slice(0); };
        params.toString = function () { return querystringModule.stringify(parsed); };
        return params;
      }

      // ---------- jsonpath 模块 ----------

      function createJsonPathModule() {
        var module = makeNullObject();
        module.query = function (object, path) {
          if (object === undefined || object === null) {
            throw hostError("jsonpath.query 的输入不能为 null / undefined");
          }
          var text;
          try {
            text = JSON.stringify(object);
          } catch (serializeError) {
            throw hostError("jsonpath.query 的输入无法序列化为 JSON：" + (serializeError && serializeError.message ? serializeError.message : String(serializeError)));
          }
          if (typeof text !== "string") throw hostError("jsonpath.query 的输入无法序列化为 JSON");
          if (text.length > MAX_JSONPATH_BYTES) {
            throw hostError("jsonpath.query 的输入过大（上限 " + MAX_JSONPATH_BYTES + " 字符）");
          }
          return JSON.parse(call("jsonpath.query", [text, String(path)]));
        };
        return module;
      }

      // ---------- require 白名单 ----------

      var factories = makeNullObject();
      factories["crypto-js"] = createCryptoJSModule;
      factories["crypto"] = createNodeCryptoModule;
      factories["assert"] = createAssertModule;
      factories["url"] = createUrlModule;
      factories["jsonpath"] = createJsonPathModule;
      factories["querystring"] = function () { return querystringModule; };

      var moduleCache = makeNullObject();

      function requireModule(name) {
        var original = name === undefined || name === null ? "undefined" : String(name);
        var key = original.replace(/^\s+|\s+$/g, "");
        if (key.indexOf("node:") === 0) key = key.slice(5);
        if (!Object.prototype.hasOwnProperty.call(factories, key)) {
          throw hostError("沙箱不支持 require('" + key + "')：tRequest 脚本只提供内置模块（" + MODULE_LIST_TEXT +
            "），没有文件 / 进程 / 网络能力，也不能加载外部 npm 包");
        }
        if (!Object.prototype.hasOwnProperty.call(moduleCache, key)) {
          moduleCache[key] = factories[key]();
        }
        return moduleCache[key];
      }

      globalThis.require = requireModule;
    })
    """#

    // MARK: - 原生运算（被 ScriptSession.perform 的 stdlib 桥接操作调用）

    enum StdlibError: Error, Equatable {
        case message(String)

        var text: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func describe(_ error: Error) -> String {
        if let stdlib = error as? StdlibError { return stdlib.text }
        return error.localizedDescription
    }

    /// `sha256` / `sha1` / `sha512` / `md5`（大小写、`-`、`_` 容忍）。
    private enum DigestAlgorithm {
        case md5, sha1, sha256, sha512

        init(name: String) throws {
            let normalized = name.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
            switch normalized {
            case "md5": self = .md5
            case "sha1": self = .sha1
            case "sha256": self = .sha256
            case "sha512": self = .sha512
            default:
                throw StdlibError.message("不支持的摘要算法「\(name)」（支持 sha256 / sha1 / sha512 / md5）")
            }
        }
    }

    static func digestHex(algorithm: String, data: Data) throws -> String {
        let algorithm = try DigestAlgorithm(name: algorithm)
        let digest: [UInt8]
        switch algorithm {
        case .sha256: digest = Array(SHA256.hash(data: data))
        case .sha1: digest = Array(Insecure.SHA1.hash(data: data))
        case .sha512: digest = Array(SHA512.hash(data: data))
        case .md5: digest = Array(Insecure.MD5.hash(data: data))
        }
        return encodeHex(digest)
    }

    static func hmacHex(algorithm: String, key: Data, data: Data) throws -> String {
        let algorithm = try DigestAlgorithm(name: algorithm)
        let mac: [UInt8]
        let symmetricKey = SymmetricKey(data: key)
        switch algorithm {
        case .sha256: mac = Array(HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey))
        case .sha1: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symmetricKey))
        case .sha512: mac = Array(HMAC<SHA512>.authenticationCode(for: data, using: symmetricKey))
        case .md5: mac = Array(HMAC<Insecure.MD5>.authenticationCode(for: data, using: symmetricKey))
        }
        return encodeHex(mac)
    }

    /// 把 JS 侧传来的 UTF-8 文本转成字节并检查上限（`crypto.digestText` / `crypto.hmacText` 用；`label` 只用于错误文案）。
    ///
    /// 大字符串不走 JS 侧的 `utf8Encode` + `hexEncode`（两步都是逐字节 JS 循环，hex 还会把数据翻倍，
    /// 4 MiB 输入在慢机 / 调试构建上要 ~2 秒，正好撞上 2 秒脚本超时）：直接在原生侧按 UTF-8 转字节。
    /// 落单代理项按 U+FFFD 处理（与 Node.js 一致；JS 侧 `utf8Encode` 对落单代理项按 3 字节编）。
    static func utf8Input(_ text: String, label: String) throws -> Data {
        let data = Data(text.utf8)
        if data.count > maxCryptoInputBytes {
            throw StdlibError.message("crypto 输入过大（\(data.count) 字节，上限 \(maxCryptoInputBytes) 字节）：\(label)")
        }
        return data
    }

    /// 把 JS 侧传来的十六进制字符串解成字节并检查上限（`label` 只用于错误文案）。
    static func decodeHexInput(_ hex: String, label: String) throws -> Data {
        guard hex.utf8.count % 2 == 0 else {
            throw StdlibError.message("crypto 桥接输入不是合法十六进制（\(label)）")
        }
        let byteCount = hex.utf8.count / 2
        if byteCount > maxCryptoInputBytes {
            throw StdlibError.message("crypto 输入过大（\(byteCount) 字节，上限 \(maxCryptoInputBytes) 字节）：\(label)")
        }
        guard let data = decodeHex(hex) else {
            throw StdlibError.message("crypto 桥接输入不是合法十六进制（\(label)）")
        }
        return data
    }

    static func randomHex(count: Int) throws -> String {
        guard count >= 0, count <= maxRandomBytes else {
            throw StdlibError.message("randomBytes 的字节数必须是 0–\(maxRandomBytes) 的整数（收到 \(count)）")
        }
        guard count > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in 0..<count {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return encodeHex(bytes)
    }

    static func randomUUID() -> String {
        UUID().uuidString.lowercased()
    }

    static func encodeHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: 0)
        for byte in bytes {
            out.append(alphabet[Int(byte >> 4)])
            out.append(alphabet[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decodeHex(_ hex: String) -> Data? {
        let utf8 = Array(hex.utf8)
        guard utf8.count % 2 == 0 else { return nil }
        var out = [UInt8](repeating: 0, count: utf8.count / 2)
        for index in 0..<out.count {
            guard let hi = nibble(utf8[index * 2]), let lo = nibble(utf8[index * 2 + 1]) else { return nil }
            out[index] = (hi << 4) | lo
        }
        return Data(out)
    }

    private static func nibble(_ code: UInt8) -> UInt8? {
        switch code {
        case 48...57: return code - 48
        case 97...102: return code - 87
        case 65...70: return code - 55
        default: return nil
        }
    }

    // MARK: - URL 解析（`url.parse` / `url.resolve`）

    /// Node `url.parse(str)` 的字段子集，JSON 文本返回给 JS 侧组装对象。
    static func urlParseJSON(_ raw: String) throws -> String {
        guard let components = URLComponents(string: raw) else {
            throw StdlibError.message("无法解析 URL：\(shortenedForError(raw))")
        }
        let scheme = components.scheme?.lowercased()
        let hasHost = components.host != nil
        var hostname: String?
        if let host = components.percentEncodedHost ?? components.host {
            hostname = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        }
        let port = components.port.map { String($0) }
        var host: String?
        if let hostname {
            host = port.map { "\(hostname):\($0)" } ?? hostname
        }
        var auth: String?
        if let user = components.percentEncodedUser ?? components.user {
            if let password = components.percentEncodedPassword ?? components.password {
                auth = "\(user):\(password)"
            } else {
                auth = user
            }
        }
        let rawPath = components.percentEncodedPath
        var pathname: String?
        if !rawPath.isEmpty {
            pathname = rawPath
        } else if hasHost {
            pathname = "/"
        }
        let query = components.percentEncodedQuery
        let search = query.map { "?" + $0 }
        let path: String?
        if let pathname {
            path = pathname + (search ?? "")
        } else {
            path = nil
        }
        let fragment = components.percentEncodedFragment
        let hash = fragment.map { "#" + $0 }

        let dictionary: [String: Any] = [
            "protocol": scheme.map { $0 + ":" } ?? NSNull(),
            "slashes": scheme != nil && hasHost,
            "auth": auth ?? NSNull(),
            "host": host ?? NSNull(),
            "port": port ?? NSNull(),
            "hostname": hostname ?? NSNull(),
            "hash": hash ?? NSNull(),
            "search": search ?? NSNull(),
            "query": query ?? NSNull(),
            "pathname": pathname ?? NSNull(),
            "path": path ?? NSNull(),
            "href": raw
        ]
        return try jsonText(dictionary)
    }

    static func urlResolve(base: String, relative: String) throws -> String {
        guard let baseURL = URL(string: base) else {
            throw StdlibError.message("url.resolve 的基准 URL 无法解析：\(shortenedForError(base))")
        }
        guard let resolved = URL(string: relative, relativeTo: baseURL) else {
            throw StdlibError.message("url.resolve 的相对 URL 无法解析：\(shortenedForError(relative))")
        }
        return resolved.absoluteString
    }

    private static func jsonText(_ dictionary: [String: Any]) throws -> String {
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys])
        } catch {
            throw StdlibError.message("内部错误：无法序列化桥接结果")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw StdlibError.message("内部错误：桥接结果不是 UTF-8 文本")
        }
        return text
    }

    private static func shortenedForError(_ text: String) -> String {
        guard text.count > 80 else { return text }
        return String(text.prefix(80)) + "…"
    }

    // MARK: - JSONPath（`jsonpath.query`）

    static func jsonPathQueryJSON(jsonText: String, path: String) throws -> String {
        let byteCount = jsonText.utf8.count
        guard byteCount <= maxJSONPathInputBytes else {
            throw StdlibError.message("jsonpath.query 的输入过大（\(byteCount) 字节，上限 \(maxJSONPathInputBytes) 字节）")
        }
        guard let root = JSONPathValue.parse(jsonText) else {
            throw StdlibError.message("jsonpath.query 的输入不是合法 JSON")
        }
        let values: [JSONPathValue]
        do {
            values = try JSONPath.values(at: path, in: root)
        } catch let error as JSONPathError {
            throw StdlibError.message("jsonpath 路径无效：\(error.message)")
        }
        return "[" + values.map { $0.jsonText }.joined(separator: ",") + "]"
    }
}
