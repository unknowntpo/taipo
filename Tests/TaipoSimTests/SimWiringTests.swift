// Spec 055 SM18: the simulator is built like the shipping keyboards. The iOS keyboard cannot be compiled here, so its
// source is read. A red test means: look at the change, and change `SimRunner.swift` or `SimPhone.swift` with it.
import Foundation
import Testing
import TaipoCore
import TaipoIME
@testable import TaipoSim

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

private func squeezed(_ text: some StringProtocol) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

/// The arguments of the only `CompositionSession(` call in `text`, by label.
func sessionArguments(_ text: String) throws -> [String: String] {
    let lines = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    let calls = lines.components(separatedBy: "= CompositionSession(")
    try #require(calls.count == 2, "one call expected, found \(calls.count - 1)")
    var parts = [""], depth = 0
    for ch in calls[1] {
        if ")]}".contains(ch) { depth -= 1 }
        if depth < 0 { break }
        if "([{".contains(ch) { depth += 1 }
        if ch == ",", depth == 0 { parts.append("") } else { parts[parts.count - 1].append(ch) }
    }
    var result: [String: String] = [:]
    for part in parts {
        let colon = try #require(part.firstIndex(of: ":"))
        result[squeezed(part[..<colon])] = squeezed(part[part.index(after: colon)...])
    }
    return result
}

/// Every property of the session that is set after it was made.
func sessionProperties(_ text: String) -> [String: String] {
    Dictionary(text.matches(of: #/\bsession\??\.(\w+) = ([^=\n]+)/#).map { (String($0.1), squeezed($0.2)) }, uniquingKeysWith: { "\($0) | \($1)" })
}

@MainActor @Suite struct SimWiringTests {
    private static let keyboard = "iOS/Keyboard/KeyboardViewController.swift"

    @Test("SM18: the iOS session of the simulator has the settings and properties of the shipping keyboard, no more and no less")
    func sm18IOSNames() throws {
        let shipped = try source(Self.keyboard), simulated = try source("Sources/TaipoSim/SimRunner.swift")
        // `punctuationStyle`: the keyboard leaves it out and so reads the user's settings; the simulator must read none.
        #expect(Set(try sessionArguments(simulated).keys) == Set(try sessionArguments(shipped).keys).union(["punctuationStyle"]))
        // `onGuardFired` only reports to the simulator.
        #expect(Set(sessionProperties(simulated).keys).subtracting(["onGuardFired"]) == Set(sessionProperties(shipped).keys))
        #expect(sessionProperties(shipped) == ["usesConfirmedDraftRail": "true", "maySend": "{ [weak self] in MainActor.assumeIsolated { self?.maySendDraft ?? true } }"])
        #expect(SimConfig().usesConfirmedDraftRail)
        #expect(sessionProperties(simulated)["usesConfirmedDraftRail"] == "runner.config.usesConfirmedDraftRail")
        #expect(sessionProperties(simulated)["maySend"] == "{ [unowned phone] in MainActor.assumeIsolated { phone.gate.knowsField } }")
        // Spec 053 MF22: the keyboard of a scenario is always on screen and its link is never cut, so `mayReachHost` stays true there.
        #expect(shipped.contains("private var maySendDraft: Bool { isClosing || (mayReachHost && focusGate.knowsField) }"))
        #expect(squeezed(shipped).contains("var mayReachHost: Bool { guard let controller else { return false } return !controller.isHostLinkCut && !controller.isOffScreen }"))
    }

    @Test("SM18: what each iOS setting is made of has not changed since it was copied")
    func sm18IOSValues() throws {
        let shipped = try source(Self.keyboard)
        #expect(try sessionArguments(shipped) == [
            "decoder": "decoder",
            "isLearningEnabled": "{ false }",
            "wholeSentenceKey2Text": "{ [weak self] in MainActor.assumeIsolated { self.map { $0.isKey2TextActive || $0.keepsDraftWhole } ?? false } }",
            "isSecureInput": "{ [weak self] in MainActor.assumeIsolated { self?.isSecureInput ?? false } }",
            "keepPunctuationInComposition": "{ [weak self] in MainActor.assumeIsolated { self?.isTrialEnabled(.punctuationStays) ?? false } }",
            "spacesMixedText": "true",
            "keepsShownTextWhileEditing": "true",
        ])
        #expect(squeezed(shipped).contains("isTrialEnabled(.punctuationStays) && !isSecureInput && bridge?.session.isWholeSentenceDraft == true"))
        let trials = try source("iOS/Shared/GboardTrialSettings.swift")
        #expect(squeezed(trials).contains("case .punctuationStays: \(Drive.punctuationStaysByDefault) default: true }"))
    }

    @Test("SM18: what each iOS setting of the simulator is made of has not changed either")
    func sm18IOSSimulated() throws {
        #expect(try sessionArguments(try source("Sources/TaipoSim/SimRunner.swift")) == [
            "decoder": "decoder",
            "isLearningEnabled": "{ learning }",
            "punctuationStyle": "{ .defaults }",
            "wholeSentenceKey2Text": "{ [unowned phone] in MainActor.assumeIsolated { !phone.isSecure && (hasModel || (stays && phone.bridge?.session.isWholeSentenceDraft == true)) } }",
            "isSecureInput": "{ [unowned phone] in MainActor.assumeIsolated { phone.isSecure } }",
            "keepPunctuationInComposition": "{ stays }",
            "spacesMixedText": "true",
            "keepsShownTextWhileEditing": "true",
        ])
    }

    @Test("SM18: the settings of the simulator do what they say: iOS learns only when told to, and a password field asks no model")
    func sm18Behavior() throws {
        #expect(squeezed(try source("Sources/TaipoSim/SimRunner.swift")).contains("let learning = c.learning ?? config.learning ?? (profile == .mac)"))
        for learning in [false, true] {
            let drive = try Drive(runner: try runner(nil), profile: .ios, learning: learning, seeds: [], model: SimKey2Text(table: ["su3cl3": ["你好", "妳好"]]))
            defer { drive.cleanUp() }
            drive.type("su3cl3")
            for action in ["pause", "select:2"] { drive.perform(action) }
            #expect(drive.committed == "妳好")
            #expect((drive.decoder.learnedMatch(for: "su3cl3", precedingText: "")?.text == "妳好") == learning)
        }
        for (field, asks) in [("ordinary", true), ("secure", false), ("quiet-secure", false)] {
            let mock = MockModel(["su3cl3": ["妳好"]])
            let r = try runner(mock) { $0.profile = .ios; $0.mode = .fastEnter }
            _ = try r.run(SimCase(id: "s", keys: "", actions: [field, "type:su3cl3", "wait:120", "enter"]))
            #expect(mock.calls.isEmpty == !asks, "\(field): \(mock.calls)")
        }
    }

    @Test("SM18: the time limits are the shipping ones")
    func sm18Times() throws {
        let shipped = try source(Self.keyboard), mac = try source("Sources/TaipoIMEApp/main.swift")
        #expect(squeezed(shipped).contains("private func schedulePauseConversion() { pauseWork?.cancel() pauseWork = later(\(Double(SimPhone.pauseMs) / 1000)) { model in"))
        #expect(shipped.contains("beamSize: 1, timeout: \(Double(SimPhone.commitWaitMs) / 1000))?.candidateTexts.first"))
        #expect(shipped.contains("forcedPrefix: request.prefix, timeout: \(Double(SimPhone.commitWaitMs) / 1000))?.first"))
        #expect(shipped.contains("static let recomputeTimeout: TimeInterval = \(SimPhone.recomputeTimeoutMs / 1000)\n"))
        #expect(mac.contains("asyncAfter(deadline: .now() + \(Double(Drive.macPauseMs) / 1000), execute: work)"))
        #expect(Drive.macCommitWaitMs == 200)
        #expect(shipped.contains("static let railHomophoneLimit = \(SimPhone.homophoneLimit)\n"))
        #expect(try source("iOS/Shared/IOSKey2TextSettings.swift").contains("public static let defaultBeamSize = \(SimConfig.iosMaxBeam)\n"))
        #expect(try source("iOS/Shared/IOSKey2TextEngine.swift").contains("let clampedBeam = min(max(beamSize, 1), \(SimConfig.iosMaxBeam))\n"))
    }

    @Test("SM18: the Mac app and the simulator build the session in the same function, which reads the user's switches only when it is told where")
    func sm18Mac() throws {
        for path in ["Sources/TaipoIMEApp/main.swift", "Sources/TaipoSim/SimRunner.swift"] {
            #expect(try source(path).contains(".macOS("), "\(path)")
        }
        #expect(!(try source("Sources/TaipoIMEApp/main.swift")).contains("CompositionSession("))
        // As shipped: a mark stays in the draft, and Enter sends all of it.
        let result = try runner(nil).run(SimCase(id: "mark", keys: "su3cl3?", actions: []))
        #expect(result.commit.isEmpty && result.pending == "你好？")
    }

    @Test("SM18: the check is red for a setting that is missing, new or different")
    func sm18TheCheckSees() throws {
        let text = "let session = CompositionSession(\n decoder: decoder,\n // a, b: c\n isSecureInput: { a(1, 2) }\n)\nsession.usesConfirmedDraftRail = true\n"
        let arguments = try sessionArguments(text)
        #expect(arguments == ["decoder": "decoder", "isSecureInput": "{ a(1, 2) }"])
        #expect(try sessionArguments(text.replacingOccurrences(of: "decoder,", with: "decoder, new: { true },")).keys.contains("new"))
        #expect(sessionProperties(text) == ["usesConfirmedDraftRail": "true"])
        #expect(sessionProperties(text + "session.other = false\n").count == 2)
    }

    @Test("SM19: on iOS a mark stays in the draft only with the trial on")
    func sm19PunctuationStays() throws {
        for (stays, sent) in [(nil, ["你好？"]), (false, ["你好？"]), (true, [])] as [(Bool?, [String])] {
            let result = try runner(nil)
                .run(SimCase(id: "mark", keys: "su3cl3", actions: ["pause", "type:?"], profile: .ios, expectCommits: sent,
                             punctuationStays: stays, modelAnswers: ["su3cl3": ["你好"]]))
            #expect(result.passed, "\(String(describing: stays)): \(result.failures)")
        }
    }
}
