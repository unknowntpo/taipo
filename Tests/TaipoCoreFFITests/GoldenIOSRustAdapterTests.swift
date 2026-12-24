// Spec 079 CP1: Full 64/64 iPhone and shared-core golden contract via real UniFFI (`TaipoRustCore`).
// Never reads `contracts/composition-golden/ios/pending_divergences.json`: every case must pass.
// Handles every `Effect::Learn` directly on the Apple side (no Rust `Driver`).
import Foundation
import TaipoCore
import TaipoRustCore
import XCTest

final class GoldenIOSRustAdapterTests: XCTestCase {
    private struct MockModel {
        let beam: [String: [String]]
        let sync: [String: String]
        let forced: [String: [String]]
        let scores: [String: [Float]]
        let lexicon: String

        static func load(contractsDir: URL) throws -> MockModel {
            let data = try Data(contentsOf: contractsDir.appendingPathComponent("mock/ios.json"))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            func stringListMap(_ key: String) throws -> [String: [String]] {
                let raw = try XCTUnwrap(obj[key] as? [String: Any], "missing \(key)")
                var out: [String: [String]] = [:]
                for (k, v) in raw {
                    out[k] = try XCTUnwrap(v as? [String], "bad list for \(key).\(k)")
                }
                return out
            }
            let syncRaw = try XCTUnwrap(obj["sync"] as? [String: String])
            let scoresRaw = try XCTUnwrap(obj["scores"] as? [String: [Any]])
            var scores: [String: [Float]] = [:]
            for (k, arr) in scoresRaw {
                scores[k] = try arr.map { elem in
                    guard let num = elem as? NSNumber else {
                        throw NSError(domain: "CP1", code: 1, userInfo: [NSLocalizedDescriptionKey: "non-number score"])
                    }
                    return num.floatValue
                }
            }
            let lex = try XCTUnwrap(obj["lexicon_zh"] as? String)
            return MockModel(
                beam: try stringListMap("beam"),
                sync: syncRaw,
                forced: try stringListMap("forced"),
                scores: scores,
                lexicon: lex
            )
        }

        func decode(_ req: RustCompositionDecodeRequest) -> [RustCompositionReplyRow] {
            let rows: [String]
            if let p = req.forcedPrefix {
                rows = forced["\(p)|\(req.keys)"] ?? []
            } else if req.purpose == .commitWait {
                rows = sync[req.keys].map { [$0] } ?? []
            } else {
                rows = beam[req.keys] ?? []
            }
            let whole = req.forcedPrefix == nil
            return rows.map { text in
                let margins: [Float]? = whole ? scores["\(req.keys)|\(text)"] : nil
                return RustCompositionReplyRow(text: text, margins: margins)
            }
        }
    }

    private struct Snapshot: Equatable {
        let preedit: String
        let committed: [String]
        let candidates: [String]
        let segments: [String]
        let lockedText: String
        let keys: String
    }

    private final class CaseRunner {
        let core: RustCompositionCore
        let guarded: GuardedPersonalMemoryStore
        let token: PersonalMemoryReadToken
        let mock: MockModel
        var display: RustCompositionDisplayState
        var committed: [String] = []
        var cancelled: Set<UInt64> = []
        var hold: Bool = false
        var held: RustCompositionDecodeRequest?
        var lastConsumed: Bool = true
        var lastEffects: [RustCompositionEffect] = []
        var lastToken: UInt64?
        var snapshots: [String: Snapshot] = [:]
        var errors: [String] = []
        var learnEffectsCount: Int = 0

        init(core: RustCompositionCore, guarded: GuardedPersonalMemoryStore, token: PersonalMemoryReadToken, mock: MockModel) {
            self.core = core
            self.guarded = guarded
            self.token = token
            self.mock = mock
            self.display = core.display()
        }

        private func lockedText(_ d: RustCompositionDisplayState) -> String {
            d.grains.prefix(d.locked).map(\.text).joined()
        }

        private func commitCount(_ effects: [RustCompositionEffect]) -> Int {
            effects.reduce(0) { acc, fx in
                if case .commit = fx { return acc + 1 }
                return acc
            }
        }

        /// Sends one event through the real UniFFI adapter without Rust `Driver`: handles `Learn` once on Apple side,
        /// validates every `CancelDecode`, and drives `Decode` synchronously unless `hold` is active.
        func send(_ event: RustCompositionEvent) -> RustCompositionStep {
            var allEffects: [RustCompositionEffect] = []
            var queue: [RustCompositionEvent] = [event]
            var latestDisplay = display
            var sent: Set<UInt64> = []
            var cancelledNow: Set<UInt64> = []

            while !queue.isEmpty {
                let nextEvent = queue.removeFirst()
                let pendingBefore = core.pendingID()
                let step = core.handle(nextEvent, clock: guarded.readClock())
                latestDisplay = step.display
                for fx in step.effects {
                    allEffects.append(fx)
                    switch fx {
                    case let .commit(text):
                        committed.append(text)
                    case let .decode(req):
                        sent.insert(req.id)
                        if hold {
                            held = req
                        } else {
                            let rows = mock.decode(req)
                            queue.append(.decodeReply(id: req.id, rows: rows))
                        }
                    case let .cancelDecode(id):
                        if pendingBefore != id && !sent.contains(id) {
                            errors.append("CancelDecode(\(id)) names no live decode: \(step.effects)")
                        }
                        if !cancelledNow.insert(id).inserted {
                            errors.append("CancelDecode(\(id)) emitted twice: \(step.effects)")
                        }
                        cancelled.insert(id)
                    case let .learn(keys, text, context):
                        learnEffectsCount += 1
                        if guarded.matchesCurrentToken(token) {
                            _ = try? guarded.record(
                                keys: keys,
                                text: text,
                                precedingText: context,
                                language: nil,
                                newWord: nil,
                                persist: true
                            )
                        }
                    case .passThrough, .sendReady:
                        break
                    }
                }
            }

            display = latestDisplay
            return RustCompositionStep(display: latestDisplay, effects: allEffects)
        }

        func user(_ event: RustCompositionEvent, endCheck: String? = nil) throws {
            let ends = core.endsDraft(event)
            let pendingBefore = core.pendingID()
            let step = send(event)
            let endReadyToken: UInt64? = step.effects.compactMap { fx in
                if case let .sendReady(token, .endOfDraft) = fx { return token }
                return nil
            }.first

            switch (ends, endReadyToken) {
            case let (true, .some(token)):
                var want: [RustCompositionEffect] = pendingBefore.map { [.cancelDecode(id: $0)] } ?? []
                want.append(.sendReady(token: token, kind: .endOfDraft))
                if step.effects != want {
                    errors.append("end-of-draft effects \(step.effects) != \(want)")
                }
            case (true, .none):
                errors.append("ends_draft tap without SendReady(EndOfDraft): \(step.effects)")
            case (false, .some):
                errors.append("SendReady(EndOfDraft) from non-ending event: \(step.effects)")
            case (false, .none):
                break
            }

            lastConsumed = step.display.consumed
            lastEffects = step.effects

            let readies: [(UInt64, RustCompositionSendKind)] = step.effects.compactMap { fx in
                if case let .sendReady(token, kind) = fx { return (token, kind) }
                return nil
            }
            if endCheck != nil && readies.isEmpty {
                throw fail("end_check without SendReady")
            }
            guard let (token, kind) = readies.first else { return }
            if readies.count > 1 {
                throw fail("\(readies.count) SendReady in one step")
            }
            lastToken = token
            if step.display.sendWait != RustCompositionSendWait(token: token, kind: kind) {
                throw fail("send_wait \(String(describing: step.display.sendWait)) != \(token)/\(kind)")
            }
            if commitCount(step.effects) > 0 {
                throw fail("Commit next to SendReady")
            }
            if kind == .endOfDraft {
                let hasUnexpected = step.effects.contains { fx in
                    switch fx {
                    case .sendReady, .cancelDecode: return false
                    default: return true
                    }
                }
                if hasUnexpected {
                    throw fail("end-of-draft step has unexpected effects: \(step.effects)")
                }
                if core.keys().isEmpty {
                    throw fail("end-of-draft step dropped the draft")
                }
                if endCheck == "reject_second" {
                    let rej = send(.sendRejected(token: token))
                    if !rej.effects.isEmpty || core.keys().isEmpty {
                        throw fail("SendRejected changed the draft or sent \(rej.effects)")
                    }
                    return
                }
            } else if endCheck != nil {
                throw fail("end_check on a Confirm wait")
            }

            let shown = display.preedit
            let picked = send(.sendPicked(token: token))
            let hasDecode = picked.effects.contains { if case .decode = $0 { return true }; return false }
            if commitCount(picked.effects) != 1 || hasDecode || !core.keys().isEmpty || committed.last != shown {
                throw fail("SendPicked must commit \(shown) once and clear: \(picked.effects)")
            }
            // Replay spent token: must be a complete no-op.
            let replay = send(.sendPicked(token: token))
            if !replay.effects.isEmpty {
                throw fail("spent token replay sent \(replay.effects)")
            }
        }

        private func tap(_ event: RustCompositionEvent, check: String?) throws {
            let ends = core.endsDraft(event)
            switch check {
            case "reject_first":
                if !ends {
                    throw fail("reject_first on a tap that does not end draft")
                }
            case "reject_second", nil:
                if check != nil && !ends {
                    throw fail("reject_second on a tap that does not end draft")
                }
                let before = committed.count
                try user(event, endCheck: check)
                if ends && check == nil && committed.count != before + 1 {
                    throw fail("end-of-draft send did not commit once")
                }
            case let other?:
                throw fail("unknown end_check \(other)")
            }
        }

        private func withHold(_ event: RustCompositionEvent, purpose: RustCompositionPurpose) throws {
            held = nil
            hold = true
            defer { hold = false }
            try user(event)
            guard let h = held, h.purpose == purpose else {
                throw fail("expected held \(purpose), got \(String(describing: held))")
            }
        }

        private func snapshot() -> Snapshot {
            Snapshot(
                preedit: display.preedit,
                committed: committed,
                candidates: display.candidates.map(\.text),
                segments: display.segments,
                lockedText: lockedText(display),
                keys: core.keys()
            )
        }

        func runStep(op: String, value: Any) throws {
            let rev = display.revision
            switch op {
            case "type":
                guard let str = value as? String else { throw fail("type expects string") }
                for ch in str {
                    try user(.key(ch: String(ch), touch: nil))
                }
            case "key":
                guard let k = value as? String else { throw fail("key expects string") }
                let ev: RustCompositionEvent
                switch k {
                case "Backspace": ev = .backspace
                case "Space": ev = .key(ch: " ", touch: nil)
                case "Esc": ev = .cancel
                case "Enter": ev = .confirm
                default:
                    guard k.count == 1 else { throw fail("unknown key \(k)") }
                    ev = .key(ch: k, touch: nil)
                }
                try user(ev)
            case "flush":
                try user(.pause)
            case "pause":
                held = nil
                hold = true
                defer { hold = false }
                try user(.pause)
            case "deliver":
                guard let req = held else { throw fail("deliver: nothing held") }
                held = nil
                let rows = mock.decode(req)
                try user(.decodeReply(id: req.id, rows: rows))
            case "fail":
                guard let req = held else { throw fail("fail: nothing held") }
                try user(.decodeFailed(id: req.id))
            case "lock":
                guard let text = value as? String else { throw fail("lock expects string") }
                if !display.segments.contains(text) {
                    throw fail("segment \(text) not shown: \(display.segments)")
                }
                try user(.tapSegment(revision: rev, text: text))
            case "homophone":
                let text: String
                let check: String?
                if let s = value as? String {
                    text = s
                    check = nil
                } else if let dict = value as? [String: Any], let t = dict["text"] as? String {
                    text = t
                    check = dict["end_check"] as? String
                } else {
                    throw fail("invalid homophone payload")
                }
                if !display.homophones.contains(text) {
                    throw fail("homophone \(text) not shown: \(display.homophones)")
                }
                try tap(.tapHomophone(revision: rev, text: text), check: check)
            case "pick":
                guard let dict = value as? [String: Any],
                      let at = dict["at"] as? Int,
                      let text = dict["text"] as? String else {
                    throw fail("invalid pick payload")
                }
                let ev = RustCompositionEvent.pickCharacter(revision: rev, index: at - 1, text: text)
                if (dict["hold"] as? Bool) == true {
                    try withHold(ev, purpose: .recompute)
                } else {
                    try tap(ev, check: dict["end_check"] as? String)
                }
            case "confirm":
                try user(.confirm)
            case "confirm_hold":
                try withHold(.confirm, purpose: .commitWait)
            case "choose":
                guard let text = value as? String else { throw fail("choose expects string") }
                let targetScalars = Array(text.unicodeScalars)
                guard let row = display.candidates.first(where: { Array($0.text.unicodeScalars) == targetScalars }) else {
                    throw fail("candidate \(text) not shown: \(display.candidates)")
                }
                try user(.chooseCandidate(revision: rev, text: row.text, kind: row.kind))
            case "flick":
                guard let s = value as? String else { throw fail("flick expects string") }
                let d: RustCompositionDir
                switch s {
                case "left": d = .left
                case "right": d = .right
                case "up": d = .up
                case "down": d = .down
                default: throw fail("unknown flick \(s)")
                }
                try user(.flick(d))
            case "step":
                guard let s = value as? String else { throw fail("step expects string") }
                let side: RustCompositionSide
                switch s {
                case "left": side = .left
                case "right": side = .right
                default: throw fail("unknown step \(s)")
                }
                try user(.step(side))
            case "segment_prefix":
                guard let b = value as? Bool else { throw fail("segment_prefix expects bool") }
                try user(.setSegmentPrefix(b))
            case "secure":
                guard let b = value as? Bool else { throw fail("secure expects bool") }
                try user(.setSecure(b))
            case "field_lost":
                try user(.fieldLost)
            case "send_picked":
                guard let token = lastToken else { throw fail("send_picked: no SendReady yet") }
                let s = send(.sendPicked(token: token))
                if !s.effects.isEmpty {
                    throw fail("stale SendPicked sent \(s.effects)")
                }
            case "seed":
                guard let dict = value as? [String: Any],
                      let k = dict["keys"] as? String,
                      let t = dict["text"] as? String else {
                    throw fail("invalid seed payload")
                }
                _ = try guarded.record(keys: k, text: t, precedingText: "", language: nil, newWord: nil, persist: true)
            case "forget":
                guard let dict = value as? [String: Any],
                      let k = dict["keys"] as? String,
                      let t = dict["text"] as? String else {
                    throw fail("invalid forget payload")
                }
                let nfcT = t.precomposedStringWithCanonicalMapping
                let ids = guarded.listEntries()
                    .filter { $0.keys == k && $0.text.precomposedStringWithCanonicalMapping == nfcT }
                    .map(\.id)
                guard ids.count == 1 else {
                    throw fail("forget matched \(ids.count) entries")
                }
                _ = try guarded.forget(entryID: ids[0], addTombstone: true, tombstoneID: nil, persist: true)
            case "reload":
                try guarded.applySyncEvent(.init(opcode: .resetAll), persist: false)
            case "snapshot":
                guard let name = value as? String else { throw fail("snapshot expects string") }
                snapshots[name] = snapshot()
            case "expect":
                guard let dict = value as? [String: Any] else { throw fail("expect expects object") }
                try expect(dict)
            default:
                throw fail("unknown step op \(op)")
            }
        }

        func expect(_ dict: [String: Any]) throws {
            let d = display
            let cands = d.candidates.map(\.text)
            var errs: [String] = []
            func check(_ ok: Bool, _ msg: String) {
                if !ok { errs.append(msg) }
            }
            for (k, v) in dict {
                switch k {
                case "preedit":
                    let want = v as! String
                    check(d.preedit == want, "preedit \(d.preedit) != \(want)")
                case "committed":
                    let want = v as! [String]
                    check(committed == want, "committed \(committed) != \(want)")
                case "locked_text":
                    let want = v as! String
                    let l = lockedText(d)
                    check(l == want, "locked_text \(l) != \(want)")
                case "keys":
                    let want = v as! String
                    let got = core.keys()
                    check(got == want, "keys \(got) != \(want)")
                case "segments_contain":
                    let want = v as! [String]
                    let ok = want.isEmpty ? d.segments.isEmpty : want.allSatisfy { d.segments.contains($0) }
                    check(ok, "segments \(d.segments) vs \(want)")
                case "framed_text":
                    let framed: String? = d.framed ? d.grains[d.caret - 1].text : nil
                    let want: String? = (v is NSNull) ? nil : (v as? String)
                    check(framed == want, "framed \(String(describing: framed)) != \(String(describing: want))")
                case "caret":
                    let want = v as! Int
                    check(d.caret == want, "caret \(d.caret) != \(want)")
                case "candidates_first":
                    let want: String? = (v is NSNull) ? nil : (v as? String)
                    check(cands.first == want, "candidates \(cands) first != \(String(describing: want))")
                case "candidates_prefix":
                    let want = v as! [String]
                    check(Array(cands.prefix(want.count)) == want, "candidates \(cands) prefix != \(want)")
                case "candidates_contain":
                    let want = v as! [String]
                    check(want.allSatisfy { cands.contains($0) }, "candidates \(cands) lack \(want)")
                case "candidates_not_contain":
                    let want = v as! [String]
                    check(want.allSatisfy { !cands.contains($0) }, "candidates \(cands) hold \(want)")
                case "preedit_starts_with":
                    let want = v as! String
                    check(d.preedit.hasPrefix(want), "preedit \(d.preedit) !starts \(want)")
                case "preedit_not_contain":
                    let want = v as! [String]
                    check(want.allSatisfy { !d.preedit.contains($0) }, "preedit \(d.preedit) holds \(want)")
                case "handled":
                    let want = v as! Bool
                    let passed = lastEffects.contains { if case .passThrough = $0 { return true }; return false }
                    check(lastConsumed == want, "handled \(lastConsumed) != \(want)")
                    if want {
                        check(!passed, "handled but PassThrough in \(lastEffects)")
                    }
                case "user_dict_entries":
                    let want = v as! Int
                    let n = guarded.listEntries().count
                    check(n == want, "user_dict_entries \(n) != \(want)")
                case "entries":
                    let wantRaw = v as! [[String]]
                    let want = wantRaw.map { "\($0[0])|\($0[1])" }.sorted()
                    let got = guarded.listEntries().map { "\($0.keys)|\($0.text)" }.sorted()
                    check(got == want, "entries \(got) != \(want)")
                case "learned":
                    let map = v as! [String: Any]
                    for (keys, val) in map {
                        let got = guarded.bestMatch(keys: keys, precedingText: "")?.text
                        let want: String? = (val is NSNull) ? nil : (val as? String)
                        check(got == want, "learned[\(keys)] \(String(describing: got)) != \(String(describing: want))")
                    }
                case "held":
                    if v is NSNull {
                        check(held == nil, "held \(String(describing: held)) != nil")
                    } else if let obj = v as? [String: Any] {
                        let pStr = obj["purpose"] as! String
                        let wantPurpose: RustCompositionPurpose
                        switch pStr {
                        case "Pause": wantPurpose = .pause
                        case "Recompute": wantPurpose = .recompute
                        case "CommitWait": wantPurpose = .commitWait
                        default: wantPurpose = .lock
                        }
                        let wantPrefix: String? = (obj["forced_prefix"] is NSNull) ? nil : (obj["forced_prefix"] as? String)
                        check(
                            held?.purpose == wantPurpose && held?.forcedPrefix == wantPrefix,
                            "held \(String(describing: held)) != (\(wantPurpose), \(String(describing: wantPrefix)))"
                        )
                    } else {
                        check(false, "invalid held expectation")
                    }
                case "held_stale":
                    let want = v as! Bool
                    let stale = held.map { core.pendingID() != $0.id } ?? false
                    check(stale == want, "held_stale \(stale) != \(want)")
                case "held_cancelled":
                    let want = v as! Bool
                    let c = held.map { cancelled.contains($0.id) && core.pendingID() != $0.id } ?? false
                    check(c == want, "held_cancelled \(c) != \(want)")
                case "same_as":
                    let name = v as! String
                    let now = snapshot()
                    if let snap = snapshots[name] {
                        check(snap == now, "same_as \(name): \(snap) != \(now)")
                    } else {
                        check(false, "no snapshot \(name)")
                    }
                default:
                    check(false, "unknown expectation \(k)")
                }
            }
            if !errs.isEmpty {
                throw fail(errs.joined(separator: "; "))
            }
        }

        private func fail(_ msg: String) -> NSError {
            NSError(domain: "CP1", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func repoRoot() -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("contracts/composition-golden/ios/cases.json").path) {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return dir
    }

    func testCP1Full64GoldenCasesOverRealUniFFI() throws {
        // "CP1: 64/64 golden iOS and shared-core cases via real UniFFI without pending_divergences.json"
        XCTAssertTrue(TaipoRustCoreInfo.isLinked, "CP1: TaipoRustCoreInfo.isLinked must be true")

        let contractsDir = repoRoot().appendingPathComponent("contracts/composition-golden")
        let mock = try MockModel.load(contractsDir: contractsDir)
        let casesData = try Data(contentsOf: contractsDir.appendingPathComponent("ios/cases.json"))
        let rootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: casesData) as? [String: Any])
        let list = try XCTUnwrap(rootObj["cases"] as? [[String: Any]])

        XCTAssertEqual(list.count, 64, "CP1: expected exactly 64 golden cases")

        let expectedIDs: Set<String> = Set(
            (1...45).map { String(format: "IOS-%02d", $0) }
                + (1...10).map { String(format: "CASE-%02d", $0) }
                + (1...9).map { String(format: "SHELL-%02d", $0) }
        )
        var seenIDs: Set<String> = []
        let allowedCaseKeys: Set<String> = [
            "id", "group", "description", "force", "config", "mock_model", "steps", "expect", "source", "control"
        ]
        let allowedConfigKeys: Set<String> = ["profile", "segment_prefix", "learning"]

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-cp1-golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fixedClock = Date(timeIntervalSince1970: 1_800_000_000.0)
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        var failures: [String] = []

        for c in list {
            let id = try XCTUnwrap(c["id"] as? String)
            XCTAssertTrue(seenIDs.insert(id).inserted, "CP1: duplicate case id \(id)")
            let unknownKeys = Set(c.keys).subtracting(allowedCaseKeys)
            XCTAssertTrue(unknownKeys.isEmpty, "CP1: \(id) unknown case keys \(unknownKeys)")
            XCTAssertEqual(c["mock_model"] as? String, "ios", "CP1: \(id) mock_model must be ios")

            let cfg = try XCTUnwrap(c["config"] as? [String: Any])
            let unknownCfgKeys = Set(cfg.keys).subtracting(allowedConfigKeys)
            XCTAssertTrue(unknownCfgKeys.isEmpty, "CP1: \(id) unknown config keys \(unknownCfgKeys)")

            let profile = (cfg["profile"] as? String) ?? "ios"
            let settings = RustCompositionSettings(
                segmentPrefix: (cfg["segment_prefix"] as? Bool) ?? false,
                learning: (cfg["learning"] as? Bool) ?? (profile == "mac")
            )

            let caseDir = tempBase.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
            let userURL = caseDir.appendingPathComponent("user.json")
            let guarded = try XCTUnwrap(provider.openGuarded(url: userURL, now: { fixedClock }))
            let handle = try XCTUnwrap(guarded.currentReadHandle())
            let core = try XCTUnwrap(RustCompositionCoreFactory.makeWithTsv(
                settings: settings,
                zhTsv: mock.lexicon,
                memoryHandle: handle,
                applier: .replaceAfterDecode
            ))
            let runner = CaseRunner(core: core, guarded: guarded, token: handle.token, mock: mock)

            do {
                let steps = try XCTUnwrap(c["steps"] as? [[String: Any]])
                for (i, stepObj) in steps.enumerated() {
                    guard stepObj.count == 1, let (op, val) = stepObj.first else {
                        throw NSError(domain: "CP1", code: 3, userInfo: [NSLocalizedDescriptionKey: "step \(i): one op per step"])
                    }
                    try runner.runStep(op: op, value: val)
                    if !runner.errors.isEmpty {
                        throw NSError(
                            domain: "CP1",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "step \(i + 1) (\(op)): \(runner.errors.joined(separator: "; "))"]
                        )
                    }
                    // Spec 078 CC13: IOS-45 edge Backspaces at step indices 74 and 81 must be consumed without PassThrough.
                    if id == "IOS-45" && (i == 74 || i == 81) {
                        let passed = runner.lastEffects.contains(.passThrough(key: .backspace))
                        if op != "key" || !runner.display.consumed || passed {
                            throw NSError(
                                domain: "CP1",
                                code: 5,
                                userInfo: [NSLocalizedDescriptionKey: "step index \(i): IOS-45 edge Backspace must be consumed without PassThrough"]
                            )
                        }
                    }
                }
                // M3 direct assertions (placed before expect so M3 failures report the direct Commit/Learn cause):
                // CASE-07 commits LINE with 0 Learn; CASE-08 commits lien with 1 Learn.
                if id == "CASE-07" {
                    XCTAssertEqual(runner.committed, ["LINE"], "CASE-07 must commit LINE")
                    XCTAssertEqual(runner.learnEffectsCount, 0, "CASE-07 must emit 0 Learn effects")
                } else if id == "CASE-08" {
                    XCTAssertEqual(runner.committed, ["lien"], "CASE-08 must commit lien")
                    XCTAssertEqual(runner.learnEffectsCount, 1, "CASE-08 must emit 1 Learn effect")
                }

                let finalExpect = try XCTUnwrap(c["expect"] as? [String: Any])
                try runner.expect(finalExpect)

                // Spec 078 CC3: IOS-40/41 preedit must start with 我沒, exclude 辦, and retain non-empty tail.
                if id == "IOS-40" || id == "IOS-41" {
                    let p = runner.display.preedit
                    if !(p.hasPrefix("我沒") && !p.contains("辦") && p != "我沒") {
                        throw NSError(
                            domain: "CP1",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "\(id): preedit \(p) must be 我沒 + non-empty tail without 辦"]
                        )
                    }
                }
            } catch {
                failures.append("\(id): \(error.localizedDescription)")
            }
            guarded.close()
        }

        XCTAssertEqual(seenIDs, expectedIDs, "CP1: exact 64 case ID set must match")
        XCTAssertTrue(failures.isEmpty, "CP1: \(failures.count)/64 failed:\n\(failures.joined(separator: "\n"))")

        // Unknown step op must fail (negative control on runner).
        let probeDir = tempBase.appendingPathComponent("unknown-op")
        try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
        let probeGuarded = try XCTUnwrap(provider.openGuarded(url: probeDir.appendingPathComponent("user.json"), now: { fixedClock }))
        let probeHandle = try XCTUnwrap(probeGuarded.currentReadHandle())
        let probeCore = try XCTUnwrap(RustCompositionCoreFactory.makeWithTsv(
            settings: .init(),
            zhTsv: mock.lexicon,
            memoryHandle: probeHandle,
            applier: .replaceAfterDecode
        ))
        let probeRunner = CaseRunner(core: probeCore, guarded: probeGuarded, token: probeHandle.token, mock: mock)
        XCTAssertThrowsError(try probeRunner.runStep(op: "not_a_real_op", value: true))
        probeGuarded.close()
    }
}
