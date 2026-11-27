import SwiftUI
import TaipoCore
import TaipoIME
import TaipoVoiceIPC
import UIKit

/// The keyboard extension (Spec 009, Spec 037): hosts the SwiftUI keyboard, talks to the host app's
/// text field through `UITextDocumentProxy`, and forwards voice events to `KeyboardVoiceController`.
/// It never reads the text field's identity (OD8) and uses no private API (OD16).
final class KeyboardViewController: UIInputViewController {
    private var model: KeyboardModel?
    private var statusTimer: Timer?
    private let notifier = DarwinNotifier()

    override func viewDidLoad() {
        super.viewDidLoad()
        let model = KeyboardModel(controller: self, notifier: notifier)
        self.model = model
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: self))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        // Behavior 2: 330 pt, fixed by a constraint (priority 999); 300 pt cut off the candidate bar.
        let height = view.heightAnchor.constraint(equalToConstant: KeyboardMetrics.height)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            height,
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        // Behavior 6: the callback is ignored while the keyboard is hidden (KeyboardVoiceController).
        notifier.observe(.resultReady) { [weak self] in self?.model?.resultReady() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model?.appeared()
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.refreshStatus() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        statusTimer?.invalidate()
        statusTimer = nil
        model?.disappeared()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        model?.hostChanged()
    }

    /// IV41: what each responder above this controller is.
    func responderKinds() -> [ResponderKind] {
        responders().map { $0 is UIApplication ? .application : $0 is UIScene ? .scene : .other }
    }

    /// Behavior 4: `UIApplication` with an `NSDictionary`, else `UIScene` with nil options
    /// (`UIScene` takes `UISceneOpenExternalURLOptions`, so a dictionary crashes; Stage 0 report 4.3).
    func open(_ route: OpenRoute, _ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        let target: UIResponder?
        let options: AnyObject?
        switch route {
        case .application: target = responders().first { $0 is UIApplication }; options = NSDictionary()
        case .scene: target = responders().first { $0 is UIScene }; options = nil
        case .none: return
        }
        guard let target, target.responds(to: selector) else { return }
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, AnyObject?, (@convention(block) (Bool) -> Void)?) -> Void
        let function = unsafeBitCast(target.method(for: selector), to: OpenURL.self)
        function(target, selector, url as NSURL, options, nil)
    }

    private func responders() -> [UIResponder] {
        var chain: [UIResponder] = []
        var next: UIResponder? = self
        while let responder = next {
            chain.append(responder)
            next = responder.next
        }
        return chain
    }
}

/// `UITextDocumentProxy` as Taipo's `TextTarget`.
final class ProxyTarget: TextTarget {
    private let proxy: () -> UITextDocumentProxy
    init(proxy: @escaping () -> UITextDocumentProxy) { self.proxy = proxy }

    func insert(_ string: String) { proxy().insertText(string) }
    func setMarked(_ string: String) {
        proxy().setMarkedText(string, selectedRange: NSRange(location: (string as NSString).length, length: 0))
    }
    func unmark() { proxy().unmarkText() }
    func deleteBackward() { proxy().deleteBackward() }
    func moveCursor(by offset: Int) { proxy().adjustTextPosition(byCharacterOffset: offset) }
}

@MainActor
final class KeyboardModel: ObservableObject {
    /// IV6: iOS rebuilds this view controller on return in the same process; memory outlives it.
    static let voiceMemory = KeyboardVoiceMemory()
    @Published private(set) var candidates: [String] = []
    @Published private(set) var status = ""
    @Published private(set) var banner: KeyboardVoiceBanner = .none
    /// Owner decision I: the voice key shows 「停」 while a recording is live.
    @Published private(set) var recordingLive = false
    private var bridge: KeyboardBridge?
    private let target: ProxyTarget
    private var pauseWork: DispatchWorkItem?
    private var voice: KeyboardVoiceController!

    init(controller: KeyboardViewController, notifier: DarwinNotifier) {
        target = ProxyTarget(proxy: { [unowned controller] in controller.textDocumentProxy })
        do {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let decoder = try Decoder(lexicon: Lexicon.bundled(),
                                      userDictionaryURL: support.appendingPathComponent("Taipo/user.json"))
            // OD6: the MVP keyboard does not learn.
            bridge = KeyboardBridge(session: CompositionSession(decoder: decoder, isLearningEnabled: { false }),
                                    target: target)
        } catch {
            status = "詞庫載入失敗"
        }
        let settings = VoiceSettings(defaults: UserDefaults(suiteName: "group.com.unknowntpo.taipo.ios") ?? .standard)
        voice = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { [unowned controller] in controller.hasFullAccess },
            store: {
                FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.unknowntpo.taipo.ios")
                    .map { VoiceStore(container: DirectoryContainer(url: $0.appendingPathComponent("voice"))) }
            },
            s2Enabled: { settings.s2Enabled },
            now: { Date().timeIntervalSince1970 },
            newSessionID: { UUID().uuidString },
            responders: { [unowned controller] in controller.responderKinds() },
            open: { [unowned controller] route, url in controller.open(route, url) },
            notifier: notifier,
            insert: { [weak self] text in self?.target.insert(text) },
            commitComposition: { [weak self] in self?.bridge?.commitComposition(); self?.update() }),
            memory: KeyboardModel.voiceMemory)
    }

    func press(_ key: Key) {
        guard let bridge else {
            // No lexicon: behave like a plain keyboard (Spec 009 K7).
            switch key {
            case let .char(c): target.insert(String(c))
            case .space: target.insert(" ")
            case .enter: target.insert("\n")
            case .backspace: target.deleteBackward()
            default: break
            }
            return
        }
        bridge.press(key)
        update()
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.bridge?.pause()
                self?.update()
            }
        }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func tap(_ index: Int) {
        bridge?.tapCandidate(index)
        update()
    }

    func voiceKey() { voice.voiceKeyTapped(); syncVoice() }
    func insertResult() { voice.insertButtonTapped(); syncVoice() }
    func appeared() { voice.viewWillAppear(); voice.refreshStatus(); syncVoice() }
    func disappeared() { voice.viewDidDisappear() }
    func resultReady() { voice.resultReadySignal(); syncVoice() }
    func refreshStatus() { voice.refreshStatus(); syncVoice() }

    private func syncVoice() {
        banner = voice.banner
        recordingLive = voice.isRecordingLive
    }

    /// The host moved the cursor or changed text itself: drop the composition.
    func hostChanged() {}

    var bannerText: String? {
        switch banner {
        case .none, .insertResult: nil
        case .needsFullAccess: "語音需要完整取用：設定 → 一般 → 鍵盤 → 鍵盤 → Taipo → 允許完整取用"
        case .containerUnavailable: "語音無法使用（共用容器）"
        case .cannotOpen: "無法開啟 Taipo"
        case .recording: "錄音中，按「停」結束"
        case .recognizing: "辨識中…"
        case .interrupted: "語音中斷"
        case let .error(code): switch code {
            case .micDenied: "麥克風權限被拒"
            case .modelUnavailable: "語音模型無法載入"
            case .tooShort: "錄音太短"
            case .empty: "沒有辨識到文字"
            default: "語音錯誤：\(code.rawValue)"
            }
        }
    }

    private func update() {
        guard let session = bridge?.session else { return }
        candidates = session.buffer.isEmpty ? [] : Array(session.displayCandidates.prefix(12))
    }
}
