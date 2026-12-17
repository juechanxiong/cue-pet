import Foundation
import JavaScriptCore

/// Decodes Zstandard (.zstd) buffers using bundled fzstd inside macOS's native JavaScriptCore.
/// Zero external binary dependencies; thread-safe via dedicated serial queue.
final class ZstdDecoder {
    static let shared = ZstdDecoder()

    private static let base64Chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    private static let base64LookupTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for (idx, scalar) in base64Chars.unicodeScalars.enumerated() {
            table[Int(scalar.value)] = UInt8(idx)
        }
        return table
    }()

    /// Hoisted JS bridge script: precomputes Base64 lookup & char-code tables once at context setup
    /// and encodes output in 12KB (16K-char) chunks via `String.fromCharCode.apply` + `.join('')`
    /// to eliminate O(n^2) per-byte string concatenation on multi-megabyte `.zstd` session files.
    private static let bridgeScript: String = {
        let lookupCSV = base64LookupTable.map(String.init).joined(separator: ",")
        return """
        (function() {
            var B64_CHARS = '\(base64Chars)';
            var B64_LOOKUP = new Uint8Array([\(lookupCSV)]);
            var B64_CODES = new Uint8Array(64);
            for (var i = 0; i < 64; i++) {
                B64_CODES[i] = B64_CHARS.charCodeAt(i);
            }
            var CHUNK_TRIPLETS = 4096;
            var CHUNK_BYTES = CHUNK_TRIPLETS * 3;
            var reusableChunk = new Array(CHUNK_TRIPLETS * 4);

            function decodeBase64ToBytes(b64) {
                var len = b64.length;
                if (len === 0) return new Uint8Array(0);
                var pad = 0;
                if (b64.charCodeAt(len - 1) === 61) pad++;
                if (len > 1 && b64.charCodeAt(len - 2) === 61) pad++;
                var bufLen = ((len * 3) >> 2) - pad;
                var bytes = new Uint8Array(bufLen);
                var p = 0;
                for (var i = 0; i < len; i += 4) {
                    var e1 = B64_LOOKUP[b64.charCodeAt(i)];
                    var e2 = B64_LOOKUP[b64.charCodeAt(i + 1)];
                    var e3 = B64_LOOKUP[b64.charCodeAt(i + 2)];
                    var e4 = B64_LOOKUP[b64.charCodeAt(i + 3)];
                    bytes[p++] = (e1 << 2) | (e2 >> 4);
                    if (p < bufLen) bytes[p++] = ((e2 & 15) << 4) | (e3 >> 2);
                    if (p < bufLen) bytes[p++] = ((e3 & 3) << 6) | (e4 & 63);
                }
                return bytes;
            }

            function encodeBytesToBase64(bytes) {
                var n = bytes.length;
                if (n === 0) return '';
                var parts = [];
                var offset = 0;
                while (offset + CHUNK_BYTES <= n) {
                    var k = 0;
                    var end = offset + CHUNK_BYTES;
                    for (var i = offset; i < end; i += 3) {
                        var b1 = bytes[i];
                        var b2 = bytes[i + 1];
                        var b3 = bytes[i + 2];
                        reusableChunk[k++] = B64_CODES[b1 >> 2];
                        reusableChunk[k++] = B64_CODES[((b1 & 3) << 4) | (b2 >> 4)];
                        reusableChunk[k++] = B64_CODES[((b2 & 15) << 2) | (b3 >> 6)];
                        reusableChunk[k++] = B64_CODES[b3 & 63];
                    }
                    parts.push(String.fromCharCode.apply(null, reusableChunk));
                    offset = end;
                }
                var rem = n - offset;
                if (rem > 0) {
                    var tailLen = (((rem + 2) / 3) | 0) * 4;
                    var tail = new Array(tailLen);
                    var tk = 0;
                    for (var j = offset; j < n; j += 3) {
                        var tb1 = bytes[j];
                        var has2 = (j + 1) < n;
                        var has3 = (j + 2) < n;
                        var tb2 = has2 ? bytes[j + 1] : 0;
                        var tb3 = has3 ? bytes[j + 2] : 0;
                        tail[tk++] = B64_CODES[tb1 >> 2];
                        tail[tk++] = B64_CODES[((tb1 & 3) << 4) | (tb2 >> 4)];
                        tail[tk++] = has2 ? B64_CODES[((tb2 & 15) << 2) | (tb3 >> 6)] : 61;
                        tail[tk++] = has3 ? B64_CODES[tb3 & 63] : 61;
                    }
                    parts.push(String.fromCharCode.apply(null, tail));
                }
                return parts.length === 1 ? parts[0] : parts.join('');
            }

            globalThis.decodeZstdBase64 = function(b64) {
                try {
                    var bytes = decodeBase64ToBytes(b64);
                    var out = fzstd.decompress(bytes);
                    return encodeBytesToBase64(out);
                } catch (e) {
                    return null;
                }
            };
        })();
        """
    }()

    private let queue = DispatchQueue(label: "com.agy.harnesspet.zstd")
    private var context: JSContext?
    private var ready = false

    private init() {
        queue.sync {
            setupContext()
        }
    }

    private func setupContext() {
        let candidates: [URL] = [
            Bundle.main.resourceURL?.appendingPathComponent("vendor/fzstd.umd.js"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("assets/vendor/fzstd.umd.js"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/profiles/desktop/node_modules/fzstd/umd/index.js"),
        ].compactMap { $0 }

        guard let jsURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let script = try? String(contentsOf: jsURL, encoding: .utf8),
              let ctx = JSContext() else {
            return
        }

        ctx.evaluateScript("var globalThis = this; var self = this;")
        ctx.evaluateScript(script)
        ctx.evaluateScript(Self.bridgeScript)
        if let fn = ctx.objectForKeyedSubscript("decodeZstdBase64"), !fn.isUndefined {
            self.context = ctx
            self.ready = true
        }
    }

    func decompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        return queue.sync {
            if !ready { setupContext() }
            guard ready, let ctx = context,
                  let fn = ctx.objectForKeyedSubscript("decodeZstdBase64") else {
                return nil
            }
            let b64 = data.base64EncodedString()
            guard let outVal = fn.call(withArguments: [b64]),
                  outVal.isString,
                  let outB64 = outVal.toString() else {
                return nil
            }
            if outB64.isEmpty { return Data() }
            return Data(base64Encoded: outB64)
        }
    }
}
