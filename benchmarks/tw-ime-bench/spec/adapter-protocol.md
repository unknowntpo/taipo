# TW-IME-Bench v0.1 Pluggable IME Adapter Protocol

`TW-IME-Bench` defines two complementary tracks so open-source engines, headless neural decoders, and closed-source system IMEs can all be measured fairly without mixing incomparable setups:

- **Track A (`A_headless_cli`)**: Persistent stdin/stdout JSONL protocol for headless IME binaries and library wrappers.
- **Track B (`B_macos_gui_replay`)**: Clean macOS VM / native text-view HID keystroke replay for system and closed-source GUI IMEs.

Tracks are always reported separately and never pooled into a single unlabelled rank.

---

## 1. Track A: Headless JSONL Protocol (`stdin` / `stdout`)

The benchmark runner launches an adapter process once and exchanges UTF-8 newline-delimited JSON objects (one request per line on `stdin`, one response per line on `stdout`). Keeping a single process alive avoids cold-start distortion and enables accurate `phys_footprint` / RSS measurement.

### 1.1 `init` Handshake

Runner → Adapter:
```json
{"cmd": "init", "profile": "chat", "isolation": "clean_no_user_dict", "top_k": 4}
```

Adapter → Runner:
```json
{
  "ok": true,
  "ime": "taipo-key2text",
  "version": "v2.0-int4-b4",
  "disk_mib": 41.21,
  "cold_load_ms": 117.4,
  "supports_context": false,
  "supports_learn": false,
  "isolation": "clean_no_user_dict",
  "user_dict": "/tmp/nonexistent-taipo-dict.json"
}
```

**Mandatory Isolation Rule**: When `isolation == "clean_no_user_dict"` (required for D1–D4), adapters MUST NOT read any personal user dictionary (such as `~/Library/Application Support/Taipo/user.json`). Adapters wrapping CLI tools that support `--user-dict` MUST explicitly pass `--user-dict /tmp/nonexistent-taipo-dict.json` (or an empty isolated temporary path).

### 1.2 `decode` Request

Runner → Adapter:
```json
{"cmd": "decode", "id": "twime-v0.1-d2-0001", "keys": "ji3e;/4rebase main ru,3ru.6j06conflict", "left_context": "", "top_k": 4}
```

Adapter → Runner:
```json
{
  "ok": true,
  "id": "twime-v0.1-d2-0001",
  "candidates": ["我剛 rebase main 解決完 conflict"],
  "latency_ms": 58.2,
  "latency_model": "whole_sentence_once"
}
```

- `candidates`: ranked list of decoded strings (`candidates[0]` is Top-1; up to `top_k` candidates).
- `latency_model`: `"whole_sentence_once"` or `"per_keystroke_incremental"`.

### 1.3 `learn` and `forget` (Optional, for D5)

Runner → Adapter:
```json
{"cmd": "learn", "left_context": "買了一個飯", "keys": "wj06", "target_text": "糰"}
{"cmd": "forget", "left_context": "買了一個飯", "keys": "wj06", "target_text": "糰"}
```

Adapter → Runner (if supported):
```json
{"ok": true}
```

Adapter → Runner (if unsupported):
```json
{"ok": false, "unsupported": true}
```

### 1.4 `stats` Request

Runner → Adapter:
```json
{"cmd": "stats"}
```

Adapter → Runner:
```json
{"ok": true, "peak_phys_footprint_mib": 99.81, "peak_rss_mib": 170.06, "decoded_count": 240}
```

---

## 2. Track B: macOS GUI Replay Protocol

For IMEs without a headless CLI (Apple Built-in Zhuyin, ZingIME, Going/Natural IME, etc.):

1. **Clean Isolated Environment**: Run inside a clean macOS VM snapshot (e.g., Tart / Virtualization.framework) or dedicated clean OS account. Restore snapshot between IMEs. For Apple Built-in Zhuyin, disable or reset dynamic learning caches before each batch.
2. **Minimal Plain-Text Host Window**: Use a dedicated plain-text `NSTextView` host with `isAutomaticQuoteSubstitutionEnabled`, `isAutomaticSpellingCorrectionEnabled`, `isAutomaticDashSubstitutionEnabled`, and `isAutomaticTextReplacementEnabled` all disabled.
3. **HID Keystroke Replay**: Translate `keys_dachen` into US ANSI virtual keycodes via `CGEventCreateKeyboardEvent` with explicit `Shift` timing (`15–25 ms/key` default) and disclose both direct-Return and post-settle (`150 ms`) modes if background reranking is used.

---

## 3. Mandatory Fairness Disclosure Card (8 Required Fields)

Every published benchmark result JSON MUST include a `fairness_card` object containing all 8 fields:

```json
{
  "track": "A_headless_cli",
  "network_access": "offline_only",
  "factory_defaults": true,
  "uses_left_context": false,
  "user_learning_state": "clean_empty",
  "leak_check_passed": true,
  "resource_footprint": {
    "disk_mib_macos": 41.21,
    "disk_mib_ios": 41.21,
    "steady_phys_footprint_mib": 95.0,
    "peak_phys_footprint_mib": 99.81,
    "peak_rss_mib": 170.06,
    "ios_60mib_eligible": false
  },
  "environment": {
    "chip": "Apple M1 Pro",
    "ram_gib": 32,
    "os_version": "macOS 15.x",
    "load1_range": [1.2, 2.4],
    "ime_version": "example-0.1",
    "commit_sha": "0000000"
  }
}
```
