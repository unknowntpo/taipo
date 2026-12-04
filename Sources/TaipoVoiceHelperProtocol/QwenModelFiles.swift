// Spec 034 Behavior 15: the Qwen3-ASR model directory rules, shared by the IME's pre-check, the
// settings app and TaipoQwenHelper (this target is symlinked into Packages/TaipoQwenHelper), so the
// three never drift apart. No MLX, no logging.
import Darwin
import Foundation

public enum QwenModelFiles {
    /// Files `mlx-audio-swift` v0.2.1 `Qwen3ASRModel.fromModelDirectory` reads, plus at least one
    /// `.safetensors` file. Without `tokenizer_config.json` the library still writes a `tokenizer.json`,
    /// but with 0 added tokens, and that model never works (Stage 2 verifier B1).
    public static let required = ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json"]
    public static let weightsPattern = "*.safetensors"
    /// Written by the library on the first load; a cache, not a model file.
    public static let tokenizerCache = "tokenizer.json"
    /// Standalone quantization metadata file shipped by `moona3k/mlx-qwen3-asr-*-4bit` checkpoints
    /// (e.g., `bits`, `group_size`, `audio_tower_bits`) when quantization is not embedded in `config.json`.
    public static let quantizationConfigName = "quantization_config.json"
    /// The helper's own Metal shaders, next to the IME's resources.
    public static let metallibName = "TaipoQwenHelper.metallib"

    /// Names (never paths) missing from `directory`, `*.safetensors` when no weights file is there.
    public static func missing(in directory: URL) -> [String] {
        var missing = required.filter { access(directory.appendingPathComponent($0).path, F_OK) != 0 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        if !names.contains(where: { $0.hasSuffix(".safetensors") }) { missing.append(weightsPattern) }
        return missing
    }

    /// `<Contents>/Resources/TaipoQwenHelper.metallib` for `<Contents>/Helpers/TaipoQwenHelper`.
    public static func metallibURL(executablePath: String) -> URL {
        URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources").appendingPathComponent(metallibName)
    }

    /// How many bytes of `tokenizer.json` the stale check reads. The library writes `added_tokens`
    /// within the first 100 bytes (`Qwen3ASR.swift`, `generateTokenizerJSONIfMissing`).
    static let tokenizerHeadBytes = 4096

    /// Spec 034 Behavior 15 rule: `tokenizer.json` is a cache. One whose `added_tokens` is empty was
    /// generated without `tokenizer_config.json` and is broken. Absent means not stale.
    public static func isStaleTokenizer(in directory: URL) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: directory.appendingPathComponent(tokenizerCache).path) else {
            return false
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: tokenizerHeadBytes)) ?? Data()
        let text = String(decoding: head, as: UTF8.self).filter { !$0.isWhitespace }
        return text.contains(#""added_tokens":[]"#)
    }

    /// Removes a stale `tokenizer.json` so the library writes it again from `tokenizer_config.json`.
    /// Returns false only when a stale file is there and cannot be removed.
    public static func discardStaleTokenizer(in directory: URL) -> Bool {
        guard isStaleTokenizer(in: directory) else { return true }
        return (try? FileManager.default.removeItem(at: directory.appendingPathComponent(tokenizerCache))) != nil
    }

    /// True when `tokenizer.json` is there (a stale one is removed first by `discardStaleTokenizer`).
    public static func hasTokenizerCache(in directory: URL) -> Bool {
        access(directory.appendingPathComponent(tokenizerCache).path, F_OK) == 0
    }

    /// True when a standalone `quantization_config.json` exists alongside `config.json`.
    public static func hasStandaloneQuantizationConfig(in directory: URL) -> Bool {
        access(directory.appendingPathComponent(quantizationConfigName).path, F_OK) == 0
    }

    // MARK: Stage 5 (Owner decisions D3, D4, 2026-11-25)

    /// D3: the audio-encoder 8-bit directory, made locally by `scripts/qwen/make-audio8-model.py`
    /// next to the 4-bit one (`models/mlx-community-Qwen3-ASR-0.6B-4bit`), which stays untouched.
    public static let audio8DirectoryName = "Qwen3-ASR-0.6B-4bit-audio8"
    /// Written last by the script, so a half-written directory has none.
    public static let manifestName = "taipo-model.json"
    public static let audio8Variant = "audio_tower-8bit"
    static let weightsName = "model.safetensors"

    /// D3 file check: the required files, `tokenizer.json` (without it the helper falls back to the
    /// library's loader, which does not quantize `audio_tower` and fails), the manifest with
    /// `variant` = `audio_tower-8bit`, and a `model.safetensors` whose size equals the manifest's
    /// `model_bytes`. No hash per launch.
    public static func isValidAudio8(_ directory: URL) -> Bool {
        guard missing(in: directory).isEmpty, hasTokenizerCache(in: directory),
              let data = FileManager.default.contents(atPath: directory.appendingPathComponent(manifestName).path),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["variant"] as? String == audio8Variant,
              let expected = (manifest["model_bytes"] as? NSNumber)?.int64Value,
              let size = (try? FileManager.default.attributesOfItem(
                  atPath: directory.appendingPathComponent(weightsName).path))?[.size] as? NSNumber
        else { return false }
        return size.int64Value == expected
    }

    /// D3: the directory a launch uses: the 8-bit one when valid, else the 4-bit one.
    public static func preferredDirectory(fourBit: URL, audio8: URL) -> URL {
        isValidAudio8(audio8) ? audio8 : fourBit
    }

    /// The `*.safetensors` files in `directory`, sorted by name.
    public static func weightFiles(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".safetensors") }.sorted().map { directory.appendingPathComponent($0) }
    }

    /// Tensor bytes of the weights, split into the audio encoder (`audio_tower.`) and the rest
    /// (text decoder, embedding, norms). Read from the safetensors headers, before MLX runs.
    public struct WeightBytes: Equatable, Sendable {
        public let audioEncoder: Int
        public let other: Int
        public init(audioEncoder: Int, other: Int) {
            self.audioEncoder = audioEncoder
            self.other = other
        }
    }

    /// The largest safetensors header read (the 4-bit model's is about 0.2 MB).
    static let maxHeaderBytes: UInt64 = 16 << 20

    /// nil when a file is missing or a header is malformed. The `thinker.` prefix is ignored, as in
    /// `Qwen3ASRModel.sanitize`.
    public static func weightBytes(files: [URL]) -> WeightBytes? {
        var encoder = 0, other = 0
        for file in files {
            guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
            defer { try? handle.close() }
            guard let size = try? handle.read(upToCount: 8), size.count == 8 else { return nil }
            let length = size.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            guard length > 0, length <= maxHeaderBytes, let header = try? handle.read(upToCount: Int(length)),
                  header.count == Int(length),
                  let json = try? JSONSerialization.jsonObject(with: header) as? [String: Any] else { return nil }
            for (key, value) in json where key != "__metadata__" {
                guard let entry = value as? [String: Any], let offsets = entry["data_offsets"] as? [NSNumber],
                      offsets.count == 2, offsets[1].intValue >= offsets[0].intValue else { return nil }
                let bytes = offsets[1].intValue - offsets[0].intValue
                let name = key.hasPrefix("thinker.") ? String(key.dropFirst("thinker.".count)) : key
                if name.hasPrefix("audio_tower.") { encoder += bytes } else { other += bytes }
            }
        }
        return WeightBytes(audioEncoder: encoder, other: other)
    }

    /// D4: MLX `memoryLimit` = the tensor bytes of the weights loaded so far + this margin. With the
    /// 4-bit model fully loaded (708,124,672 B) this gives 800.1 MB, the setting G that Stages 0–4
    /// measured; with the 8-bit encoder (537,490,432 B) 629.5 MB, the memory study's E8 setting.
    public static let memoryLimitMarginBytes = 92_000_000

    public static func memoryLimitBytes(residentWeightBytes: Int) -> Int {
        max(0, residentWeightBytes) + memoryLimitMarginBytes
    }
}
