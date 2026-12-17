# Taipo for Linux: architecture

v0.2 runs every typing rule and the Key2Text model in one native library, `libtaipo_core`
(Rust, `rust/taipo-core`, C ABI in `rust/taipo-core/include/taipo_core.h`). Two thin adapters use it:
the IBus engine (C) and the Fcitx5 addon (C++). The Python package stays as the behavior reference,
the fallback engine, the settings app, the voice helper and the model tools.

## 1. Stack

```
 app (GTK/Qt/Electron, Wayland or X11)
   │  IBus or Fcitx5 protocol (keys, content purpose / capability, preedit, candidates, commit)
   ▼
 ibus-daemon ─▶ bin/ibus-engine-taipo ─exec─▶ libexec/taipo-ibus-engine   (C, GObject IBusEngine)
 fcitx5      ─▶ fcitx5-taipo.so                                           (C++, InputMethodEngineV2)
                     │  taipo_core.h
                     ▼
               libtaipo_core (Rust)
                 ├─ composer.rs   state machine (from composer.py; Red Lines A/B, learning, paging, voice hotkey,
                 │                and the native-only review mode: segment/character focus, retype, Vim keys)
                 ├─ guards.rs, text.rs, lexicon.rs, userdict.rs, config.rs, paths.rs
                 ├─ service.rs    one per process: Key2Text worker, timer thread, wake fd, config, dictionary,
                 │                voice helper process
                 └─ k2t/          pure-Rust Key2Text v4.2: TPK1 weight pack (memmap2, int8), encoder,
                                  KV-cache step decoder, Greedy / Beam, byte-level vocabulary
                     │ spawn on first hold-to-talk, JSON lines, exits after 5 idle minutes
                     ▼
               bin/taipo-voice-helper (Python: pw-record/parecord → sherpa-onnx Qwen3-ASR → OpenCC s2twp)

 bin/taipo-settings (GTK4 + Libadwaita) ──writes──▶ ~/.config/taipo/config.json ◀──reads on focus-in── core
```

No Python, ONNX Runtime or HF `tokenizers` runs in the input-method process. The Python engine
(`src/taipo_linux/engine.py`, ONNX Runtime) still works: `TAIPO_ENGINE=python`, or a root without the
native build.

### Threads and latency

- Adapter main loop (GLib / Fcitx5 event loop): keys, UI updates. It watches one fd
  (`taipo_service_fd`); when it is readable the adapter calls `taipo_service_drain` and
  `taipo_core_dispatch` on every live core.
- `taipo-k2t` worker: one job at a time. A newer job cancels the running one at its next decoder step.
  Matmuls are split over a small spin-then-park pool (2 threads by default, `TAIPO_K2T_THREADS`).
- `taipo-timers`: the 150 ms pause timer and the voice hold threshold.
- Enter before the pause result: the learned entry or verbatim-first rule (0 ms); otherwise Greedy
  within 200 ms; otherwise the raw keys (fail-open).
- A Rust panic never crosses the C ABI (`catch_unwind`; the release profile unwinds). This matters for
  Fcitx5, which loads the core in-process.

### Key2Text without ONNX Runtime

`taipo-models k2t pack` (`src/taipo_linux/k2t_pack.py`) converts the fp32 ONNX pair once into a TPK1
pack: matrix weights as per-row symmetric int8 stored `[out, in]`, embeddings int8 per row, norms and
positional tables f32, the conv layers unfolded to matrices, and the output vocabulary as a byte table.
The pack is a build artifact next to the models and is never in git. `--verify` compares a numpy
forward pass with ONNX Runtime fp32 (fp32: logits within 4e-5).

Kernels: activations are quantized per row to int8; int8 × int8 dot products use AVX-VNNI
(`vpdpbusd`, the N150 has it), else AVX2, else scalar (arm64 dev machines). Attention, softmax and the
log-probabilities stay in f32/f64. GELU uses a rational tanh (error < 2e-6). Decoding is a line-by-line
port of `k2t.py`: masked ids, top-k with ties on the lowest id, length penalty 1.2, early stop, output
filter, keystroke-coverage rerank.

### Behavior contract

`tests/fixtures/` holds the frozen truth every implementation is checked against:

| Fixture | Content | Run by |
| --- | --- | --- |
| `composer_cases.json` | 46 composer cases (Red Lines A/B, learning, debug-log privacy, homophones, paging, verbatim, voice hotkey, stale results, panel click) | `pytest tests/test_contract.py` (Python + Rust via ctypes), `cargo test` (`tests/contract.rs`) |
| `guards.json`, `k2t_text.json` | shell guards; tone-space strip, output filter, rerank | same |
| `k2t_golden_v42.json`, `k2t_probes.json` | 42 probes: Greedy and Beam=4 outputs of the macOS CoreML v4.2 model | `cargo test` with `TAIPO_K2T_PACK`, `taipo-k2t golden`, `tools/parity_bench.py` |

The fixtures were generated from the Python reference. A new rule changes the Python reference and
the fixture first, then the Rust port.

### Module boundaries and tests

| Part | Tested by |
| --- | --- |
| `rust/taipo-core` | `cargo test`: kernels vs scalar reference, pool, top-k, contract fixtures, live driver (worker, timers, wake fd), voice helper process (stub script: JSON lines with request ids, busy replies, empty text on helper exit, session binding, a same-size config rewrite; also `taipo_k2t_validate`, the pack check taipo-setup runs) |
| `ibus/taipo-ibus-engine.c` | `tools/isolated_ibus_e2e.sh` (private ibus-daemon, 23 checks) |
| `fcitx5/src/session.*` | `fcitx5/tests/test_session.cpp` (Red Line A capability mapping, candidates and paging, learning, commit, click) |
| `fcitx5/src/taipo.*` | `fcitx5/e2e.sh`: in-process `fcitx::Instance` with the testfrontend addon (18 checks) |
| `src/taipo_linux/*` | `pytest tests` |

## 2. Measurements (Intel N150, Ubuntu 24.04, 2026-12-15)

Key2Text alone (`taipo-k2t golden`, 42 probes × 3 rounds, 2 threads):

| Weights | Pack size | Peak RSS (`VmHWM`) | Greedy p50 / p95 | Beam=4 p50 / p95 | Greedy mismatches | Beam=4 top-1 mismatches |
| --- | --- | --- | --- | --- | --- | --- |
| **int8 (default pack)** | 36.5 MB | 42.4 MB | 6.7 / 17.5 ms | 10.5 / 28.0 ms | 1 / 42 | 1 / 42 |
| int8, f32 lm_head (`int8_lmfp32`) | 50.7 MB | 55.8 MB | 9.1 / 24.3 ms | 14.0 / 36.6 ms | 2 / 42 | 1 / 42 |
| int4 (32-wide groups) | 25.2 MB | 30.9 MB | 10.0 / 27.5 ms | 23.2 / 58.5 ms | 4 / 42 | 4 / 42 |
| v0.1: ONNX Runtime int8_lmfp32 (Python) | 69 MB | 170 MB | 12.7 / 31.1 ms | 18.3 / 44.4 ms | 1 / 42 | 0 / 42 |

int4 saves 11 MB but fails the parity gate (at most 2 / 42), so it is not offered. The int4 latency
is not directly comparable: it has an AVX2 kernel but no VNNI kernel.

`taipo-models k2t pack` writes the int8 pack by default. The settings value `variant` keeps its v0.1
default `int8_lmfp32` (the Python engine still uses it). The native engines load
`k2t-v42-<variant>.tpk` and fall back to `k2t-v42-int8.tpk` when that pack is missing, so a default
install runs int8. The engine numbers below were measured that way, with only the int8 pack installed.

Whole input-method processes:

| Process | Peak RSS (`VmHWM`) |
| --- | --- |
| v0.1 Python IBus engine, private-daemon E2E | 192–193 MB |
| **v0.2 native IBus engine, same E2E (int8 pack)** | 48.3 MB |
| **v0.2 in-process Fcitx5 instance (Fcitx5 core + taipo addon + Key2Text, int8 pack)** | 49.3 MB |

Voice is not in these numbers: the recognizer (about 2.6 GB on the N150) lives in
`taipo-voice-helper`, which runs only while voice is used and exits after 5 idle minutes.

## 3. Distribution notes

- `taipo-ibus` (`packaging/build-deb.sh`): `/usr/lib/taipo` with the native engine, `lib/libtaipo_core.so`,
  the Python fallback, taipo-settings (with its launcher and icon), taipo-setup / taipo-uninstall,
  taipo-models, taipo-bootstrap, the voice helper, the public `zh.tsv` and the IBus component.
- Install and onboarding (`install.sh`, `taipo-setup`, the Setup page, Arch/Fedora templates): see
  [INSTALL-UX.md](INSTALL-UX.md). `postinst` runs as root and only prints `taipo-setup enable`.
- `fcitx5-taipo` (`packaging/build-fcitx5-deb.sh`): the addon (`libtaipo_core.a` linked in, its symbols
  hidden) and its two `.conf` files. It depends on `taipo-ibus` of the same version for `/usr/lib/taipo`.
- `packaging/build-native.sh` builds the native pieces with build paths remapped; both `.deb`s are
  reproducible (fixed mtimes, root ownership, sorted input).
- Key2Text weights are proprietary (`MODEL_LICENSE.md`). The release `taipo-ibus` bundles one pack
  (`build-deb.sh --bundle-model`) as `/usr/share/taipo/models/taipo-typing.tpk` with `MODEL_LICENSE.md`,
  and the engines load it with no user step. git and public CI stay weight-free: the default build has
  no model, and a developer installs one with `taipo-setup model install --model-path <file.tpk>` (or
  `--url` with a SHA-256), or converts one locally with `taipo-models k2t pack`. A user pack wins over
  the bundled one.
- The Qwen3-ASR weights are Apache-2.0 and are downloaded on demand with pinned SHA-256 values.
- Exporting ONNX from training checkpoints uses the private training code and is not part of this module.
