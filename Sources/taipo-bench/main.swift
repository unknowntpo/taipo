import AVFoundation
import Darwin
import Foundation
import TaipoCore
import TaipoIME
import TaipoDecision
import TaipoVoice
import TaipoSherpa

/// Budget measurements for Spec 001 (M1 latency, M2 memory, M3 load). Run with -c release.
func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.resident_size : 0
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

let mode = CommandLine.arguments.dropFirst().first ?? "all"
let before = residentBytes()
let t0 = now()
let lexicon = try Lexicon.bundled()
let loadMs = now() - t0
let memMB = Double(residentBytes() - before) / 1_048_576
let dict = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-bench-\(getpid()).json")
let decoder = try Decoder(lexicon: lexicon, userDictionaryURL: dict)

if mode == "load" || mode == "all" { print(String(format: "M3 load: %.1f ms (limit 300)", loadMs)) }
if mode == "memory" || mode == "all" { print(String(format: "M2 memory: %.1f MB (limit 50)", memMB)) }
if mode == "latency" || mode == "all" {
    let inputs = ["hrllo", "teh", "su3cl3", "ji3", "tupinh", "up ", "u4", "form", "su3cl3ji3",
                  "typingspeed", "5j4ek7", "hellowordl", "ji3cl3 ", "vu3fu3", "computerr"]
    var samples: [Double] = []
    for _ in 0..<50 {
        for input in inputs {
            let start = now()
            _ = decoder.decode(input, previousLanguage: nil)
            samples.append(now() - start)
        }
    }
    samples.sort()
    let p95 = samples[Int(Double(samples.count) * 0.95)]
    let worst = inputs.map { input -> (String, Double) in
        let s = now(); _ = decoder.decode(input, previousLanguage: nil); return (input, now() - s)
    }.max { $0.1 < $1.1 }!
    let sentence = "5k4ek7cl3vu;4u.32u03tricky"
    var longKeys: [Double] = []
    for _ in 0..<5 {
        // Spec 005 L4: the user's 47-key sentence typed key by key, with auto-commit.
        let typing = CompositionSession(decoder: decoder)
        for c in "rup wu0 2k7wu0 fu4cp3cl3cp3g4ck6tj ap6m/422j/4i" {
            let s = now(); _ = typing.handle(c == " " ? .space : .char(c)); longKeys.append(now() - s)
        }
        _ = typing.handle(.escape)
    }
    longKeys.sort()
    print(String(format: "L4 long sentence per keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d", longKeys[Int(Double(longKeys.count) * 0.95)], longKeys.last!, longKeys.count))
    var perKey: [Double] = []
    for _ in 0..<10 {
        let typing = CompositionSession(decoder: decoder)
        for c in sentence {
            let s = now(); _ = typing.handle(.char(c)); perKey.append(now() - s)
        }
        _ = typing.handle(.escape)
    }
    perKey.sort()
    print(String(format: "X11 mixed sentence per keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d", perKey[Int(Double(perKey.count) * 0.95)], perKey.last!, perKey.count))
    print(String(format: "M1 latency p95: %.2f ms (limit 10), max input \"%@\" %.2f ms, n=%d", p95, worst.0, worst.1, samples.count))
}

if mode == "session" || mode == "all" {
    let session = CompositionSession(decoder: decoder)
    let scripts: [[Key]] = ["su3cl3ji3", "hrllo", "5k4ek7", "typingspeed", "vu3cj0", "computerr"].map { $0.map(Key.char) }
    var samples: [Double] = []
    for _ in 0..<30 {
        for keys in scripts {
            for key in keys + [.down, .enter] {
                let start = now()
                _ = session.handle(key)
                samples.append(now() - start)
            }
        }
    }
    samples.sort()
    print(String(format: "I17 keystroke p95: %.2f ms (limit 16), n=%d", samples[Int(Double(samples.count) * 0.95)], samples.count))

    // Spec 036 CE27: ←, ↓ on a segment, a digit that locks it, then typing after the lock.
    let sentence: [Key] = Array("w8").map(Key.char) + [.space] + Array("y94ej/").map(Key.char) + [.space] + Array("m06n041j4").map(Key.char)
    let editing = sentence + [.left, .left, .left, .left, .down, .char("2"), .right] + Array("ji3cl3").map(Key.char) + [.enter]
    var editSamples: [Double] = []
    for _ in 0..<30 {
        for key in editing {
            let start = now()
            _ = session.handle(key)
            editSamples.append(now() - start)
        }
    }
    editSamples.sort()
    print(String(format: "CE27 editing keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d",
                 editSamples[Int(Double(editSamples.count) * 0.95)], editSamples.last!, editSamples.count))
}

if mode == "decision-smoke" {
    let started = now()
    let clef = try await ClefMini.load()
    print(String(format: "Clef-mini loaded in %.0f ms, resident %.0f MB", now() - started, Double(residentBytes()) / 1_048_576))
    for keys in ["5k4ek7is", "suecl3", "u4", "up ", "5k4ek7go", "vu,4vi,4"] {
        let candidates = Array(decoder.candidates(for: keys, previousLanguage: nil).filter { $0.source != .literal }.prefix(5))
        let s = now()
        let lm = try await clef.languageScores(context: "", texts: candidates.map(\.text))
        let choice = try await clef.choose(context: "", keys: keys, candidates: candidates)
        let row = zip(candidates, lm).map { String(format: "%@(%.1f)", $0.text, $1) }.joined(separator: " ")
        print(String(format: "%@ → %@  [%.0f ms]  %@", keys, choice.map { candidates[$0].text } ?? "-", now() - s, row))
    }
}

if mode == "decision" {
    // Spec 004 D7: top-1 accuracy, engine alone vs engine + Clef-mini, on a labeled corpus.
    let corpusPath = CommandLine.arguments.dropFirst(2).first ?? "Tests/TaipoDecisionTests/Cases/eval-corpus.tsv"
    let rows = try String(contentsOfFile: corpusPath, encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    let clef = try await ClefMini.load()
    let lambdas = [0.25, 0.5, 1.0, 2.0, 4.0]
    struct Tally { var n = 0, engine = 0, ambiguous = 0, oracle = 0; var model: [Int] }
    var tallies: [String: Tally] = [:]
    var latencies: [Double] = []
    for row in rows where row.count == 3 {
        let (keys, label, cls) = (row[0], row[1], row[2])
        let candidates = Array(decoder.candidates(for: keys, previousLanguage: nil).prefix(DecisionPolicy.maxCandidates))
        var t = tallies[cls] ?? Tally(model: Array(repeating: 0, count: lambdas.count))
        t.n += 1
        let engineRight = candidates.first?.text == label
        if engineRight { t.engine += 1 }
        if candidates.contains(where: { $0.text == label }) { t.oracle += 1 }
        let always = ProcessInfo.processInfo.environment["TAIPO_DECIDE_ALWAYS"] == "1"
        let asks = always
            ? candidates.count >= 2 && candidates[0].source != .partial && candidates[1].source != .literal
            : DecisionPolicy.isAmbiguous(candidates)
        if asks {
            t.ambiguous += 1
            let s = now()
            let lm = try await clef.languageScores(context: "", texts: candidates.map(\.text))
            latencies.append(now() - s)
            for (li, lambda) in lambdas.enumerated() {
                let totals = zip(candidates, lm).map { c, score in
                    c.source == .literal ? -Double.infinity : -Decoder.penalty(c.edits) + lambda * score
                }
                let best = totals.indices.max { totals[$0] < totals[$1] || (totals[$0] == totals[$1] && $0 > $1) }!
                if candidates[best].text == label { t.model[li] += 1 }
            }
        } else if engineRight {
            for li in lambdas.indices { t.model[li] += 1 }
        }
        tallies[cls] = t
    }
    latencies.sort()
    print("class      n   engine  " + lambdas.map { String(format: "λ=%-5.2f", $0) }.joined(separator: " ") + "  ambiguous  in-top5")
    for (cls, t) in tallies.sorted(by: { $0.key < $1.key }) {
        let pct = { (x: Int) in String(format: "%5.1f%%", 100 * Double(x) / Double(t.n)) }
        print("\(cls.padding(toLength: 9, withPad: " ", startingAt: 0)) \(String(format: "%4d", t.n))  \(pct(t.engine))  " + t.model.map(pct).joined(separator: "  ") + "   \(String(format: "%4d", t.ambiguous))     \(pct(t.oracle))")
    }
    if !latencies.isEmpty {
        print(String(format: "D13 decision latency p50 %.0f ms, p95 %.0f ms, n=%d", latencies[latencies.count / 2], latencies[Int(Double(latencies.count) * 0.95)], latencies.count))
    }
    print(String(format: "D14 resident with model: %.0f MB", Double(residentBytes()) / 1_048_576))
}

struct TaskMemoryStats {
    let physFootprintBytes: UInt64
    let residentBytesValue: UInt64
    let internalBytes: UInt64
    let compressedBytes: UInt64
}

func taskMemoryStats() -> TaskMemoryStats {
    var vmInfo = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &vmInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let footprint = kr == KERN_SUCCESS ? vmInfo.phys_footprint : 0
    let internalMem = kr == KERN_SUCCESS ? vmInfo.internal : 0
    let compressedMem = kr == KERN_SUCCESS ? vmInfo.compressed : 0
    return TaskMemoryStats(
        physFootprintBytes: footprint,
        residentBytesValue: residentBytes(),
        internalBytes: internalMem,
        compressedBytes: compressedMem
    )
}

func mib(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576.0 }
func decimalMB(_ bytes: UInt64) -> Double { Double(bytes) / 1_000_000.0 }

func printMemory(_ label: String) {
    let m = taskMemoryStats()
    let mlx = ClefMini.mlxMemoryStats()
    print(String(
        format: "MEM[%@] pid=%d phys_footprint=%.1f MiB (%.1f MB) rss=%.1f MiB (%.1f MB) internal=%.1f MiB compressed=%.1f MiB mlx_active=%.1f MiB mlx_cache=%.1f MiB mlx_peak=%.1f MiB",
        label,
        getpid(),
        mib(m.physFootprintBytes), decimalMB(m.physFootprintBytes),
        mib(m.residentBytesValue), decimalMB(m.residentBytesValue),
        mib(m.internalBytes),
        mib(m.compressedBytes),
        mib(UInt64(max(0, mlx.active))),
        mib(UInt64(max(0, mlx.cache))),
        mib(UInt64(max(0, mlx.peak)))
    ))
    fflush(stdout)
}

/// Nearest-rank percentile: index = ceil(n * p / 100) - 1.
func nearestRankPercentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p / 100.0)) - 1))
    return sorted[idx]
}

func printLatencySummary(_ label: String, samples: [Double]) {
    guard !samples.isEmpty else { return }
    let sorted = samples.sorted()
    let mean = samples.reduce(0, +) / Double(samples.count)
    print(String(
        format: "LAT[%@] n=%d mean=%.1f ms p50=%.1f ms p95=%.1f ms p99=%.1f ms min=%.1f ms max=%.1f ms (nearest-rank)",
        label,
        samples.count,
        mean,
        nearestRankPercentile(sorted, 50),
        nearestRankPercentile(sorted, 95),
        nearestRankPercentile(sorted, 99),
        sorted.first ?? 0,
        sorted.last ?? 0
    ))
    fflush(stdout)
}

struct SyntheticDecisionCase {
    let id: String
    let group: String
    let context: String
    let candidates: [String]
}

func syntheticVaryingCases() -> [SyntheticDecisionCase] {
    // 100% synthetic Taiwanese Mandarin + English engineering/everyday contexts (no user/private data).
    let freshSpecs: [(String, [String])] = [
        ("今天早上開完架構會議之後，我們決定先驗證", ["時序違規", "實序違規", "時序微規", "詩序違規", "時序為規"]),
        ("這條高速訊號線在佈線階段出現了明顯的", ["timing closure", "timing closer", "timing culture", "timming closure", "timing closures"]),
        ("系統啟動時如果沒有正確處理各個模組的", ["非同步重設", "非同步重設號", "飛同步重設", "非同步重設值", "非同步重置"]),
        ("請確認後端服務在收到超時通知後是否會觸發", ["API timeout", "API time out", "API timeup", "api timeoff", "API timer"]),
        ("為了避免多執行緒同時寫入共用佇列造成競爭，先檢查", ["lock contention", "luck contention", "log contention", "lock condition", "lock connection"]),
        ("昨天下午模擬結果出來之後，發現波形圖上面有", ["clock tree", "clock three", "clog tree", "clock true", "clock try"]),
        ("把這份規格文件整理好之後再送到團隊群組做", ["code review", "cold review", "code revive", "core review", "code reveal"]),
        ("如果前端音訊緩衝區沒有先做好端點偵測，容易產生", ["背景雜訊", "背景雜訊號", "背景雜事", "北景雜訊", "背景雜音"]),
        ("在低功耗模式下這顆晶片的待機漏電流仍然超過", ["規格上限", "歸格上限", "規格上現", "貴格上限", "規格尚限"]),
        ("我們把原本單一龐大的推論服務拆成兩個輕量的", ["micro service", "micro server", "macro service", "mike service", "micro services"]),
        ("當使用者切換到不同視窗的時候，輸入法要記得", ["焦點狀態", "交點狀態", "焦點狀太", "教點狀態", "焦點狀台"]),
        ("測試環境跑完三百筆驗證資料之後，再把紀錄送進", ["pipeline", "pipe line", "pipelining", "pine line", "paper line"]),
        ("因為這段程式碼直接呼叫系統底層的記憶體配置，需要", ["thread safety", "threat safety", "thread safely", "read safety", "thread save"]),
        ("下午與硬體團隊對接時，他們特別提醒要留意主時脈的", ["clock skew", "clock screw", "clog skew", "clock sky", "clock view"]),
        ("客戶回報這版韌體在連續待機三天後會偶發性的", ["重新啟動", "重星啟動", "從新啟動", "重新氣動", "重新啓動"]),
        ("這份設計文件已經清楚列出每一個元件的記憶體與", ["延遲預算", "顏遲預算", "延遲預散", "延池預算", "延遲羽算"]),
        ("在這個模組裡面，所有的感測器資料都要先經過", ["降噪濾波", "降噪慮波", "將噪濾波", "降照濾波", "降燥濾波"]),
        ("如果發現打包出來的執行檔缺少著色器資源，要先檢查", ["build script", "built script", "build scripts", "bill script", "build scrape"]),
        ("等下進會議室以前記得把筆記型電腦的電源模式切換成", ["省電設定", "省電射定", "生電設定", "省店設定", "省電攝定"]),
        ("這組測試案例專門用來檢查中英文混打與語音切換的", ["邊界條件", "編界條件", "邊介條件", "邊界條建", "變界條件"]),
        ("為了讓使用者糾正一次專有名詞就能記住，必須先建立", ["個人詞庫", "各人詞庫", "個人辭庫", "個人詞酷", "格人詞庫"]),
        ("當網路連線中斷的時候，所有本機語音識別功能依然要能", ["離線運作", "離現運作", "理線運作", "離線運做", "麗線運作"]),
        ("工程師在除錯器裡面看到暫存器數值不對，懷疑是", ["bus error", "buzz error", "base error", "bus arrow", "best error"]),
        ("新版編譯器開啟最高最佳化等級之後，這段迴圈會觸發", ["undefined behavior", "underlined behavior", "defined behavior", "undefined behaviors", "unrefined behavior"]),
        ("先把整個專案的相依套件鎖定在同一個版本，再來跑", ["regression test", "recreation test", "regression text", "aggressive test", "regression task"]),
        ("我們在量測記憶體佔用的時候，不能只看常駐集，還要看", ["phys footprint", "phase footprint", "fist footprint", "phys footprints", "physical print"]),
        ("這段音訊前處理函式庫會把麥克風採樣率統一轉換成", ["16 kHz", "16 kHzz", "60 kHz", "16 kg", "16 kH"]),
        ("如果模型載入時間超過兩秒鐘，使用者按鍵時就會感覺", ["明顯卡頓", "名顯卡頓", "明顯卡盾", "明現卡頓", "明顯卡鈍"]),
        ("因為這顆驗證平台只配置了十六 gigabytes 記憶體，所以需要", ["量化壓縮", "量話壓縮", "亮化壓縮", "量化鴨縮", "量化壓鎖"]),
        ("在進行邏輯合成之前，必須先確認所有跨時脈域的路徑都有", ["synchronizer", "sympathizer", "synthesizer", "synchronize", "synchronizers"]),
        ("這條語音輸入管線在講完停頓五百毫秒之後就會自動觸發", ["候選重排", "後選重排", "候選重牌", "厚選重排", "候選從排"]),
        ("昨天晚上跑完單元測試的時候，發現有兩個非同步任務出現", ["race condition", "raise condition", "rice condition", "rate condition", "race conditions"]),
        ("請幫忙把這份效能分析報告整理成清楚的表格，方便大家做", ["技術決策", "計數決策", "技術絕策", "寄宿決策", "技術決測"]),
        ("如果電子郵件軟體或網頁編輯器讀不到游標位置，輸入法就改用", ["浮動視窗", "扶動視窗", "浮動是窗", "福動視窗", "浮動試窗"]),
        ("在高速介面設計當中，差分訊號線的長度匹配會直接影響到", ["signal integrity", "single integrity", "signal entirety", "signal integration", "signal internal"]),
        ("這個開源專案在公開分支上面絕對不能包含任何私有的訓練與", ["模型權重", "模形權重", "模型全重", "魔型權重", "模型權種"]),
        ("剛才錄音的時候冷氣風聲有點大，還好前端的濾波器有把低頻", ["雜訊消除", "雜訊消徐", "雜事消除", "雜訊肖除", "雜訊消廚"]),
        ("當使用者按下右邊的位移鍵超過零點三秒，系統就會馬上進入", ["語音聆聽", "語音零聽", "語音靈聽", "雨音聆聽", "語音凌聽"]),
        ("這次版本更新主要是把原本複雜的設定頁面簡化成三個清楚的", ["切換開關", "切煥開關", "切歡開關", "竊換開關", "切換開官"]),
        ("我們希望系統在沒有把握的時候保持原樣，不要隨便把對的字", ["自動改錯", "自東改錯", "自動改措", "字動改錯", "自動蓋錯"]),
        ("分析完所有系統呼叫的耗時之後，發現主要瓶頸其實卡在重複的", ["前綴重算", "前綴從算", "前墜重算", "錢綴重算", "前綴重蒜"]),
        ("這份自動化腳本會先把虛擬環境隔離起來，確認相依套件沒有", ["版本衝突", "版本衝圖", "板本衝突", "版本重突", "版本充突"]),
        ("今天測試的新版聲學模型支援中文與英文交錯輸入，而且完全", ["支援串流", "之元串流", "支援穿流", "資源串流", "支援串留"]),
        ("只要把快取記憶的上限設定在三十二 megabytes，系統就不會無限", ["佔用記憶體", "占用意憶體", "佔用記憶題", "站用記憶體", "佔用紀憶體"]),
        ("提交變更以前請務必檢查訊息內容，確保裡面沒有任何多餘的", ["署名欄位", "屬名欄位", "署名藍位", "書名欄位", "署名難位"]),
        ("這套測試工具可以在釋出版本底下量測每一輪推論的真實延遲與", ["峰值記憶體", "風值記憶體", "峰值記憶題", "峰直記憶體", "峰值紀憶體"]),
        ("當使用者連續說出一長串句子時，畫面上的草稿應該要跟著聲音", ["即時更新", "及時更新", "即時根新", "集時更新", "即時更欣"]),
        ("這組模擬資料是透過正弦波產生的，目的是為了驗證載入流程與", ["記憶體預算", "記憶體預散", "記憶題預算", "記憶體羽算", "記憶体預算"]),
        ("如果在高負載情況下量測延遲會失真，所以必須等機器恢復到", ["低負載狀態", "地負載狀態", "低負在狀態", "低腹載狀態", "低負載狀太"]),
        ("等這階段的架構驗證順利通過之後，我們就可以放心進入下一階段的", ["語料評測", "語料平測", "雨料評測", "語料評側", "預料評測"]),
    ]

    var cases: [SyntheticDecisionCase] = []
    for (idx, spec) in freshSpecs.enumerated() {
        cases.append(SyntheticDecisionCase(id: "fresh-\(idx)", group: "fresh", context: spec.0, candidates: spec.1))
    }

    // 5 sliding-window dictation sessions x 10 consecutive pauses = 50 cases.
    let sessions: [([String], [[String]])] = [
        (
            [
                "我們今天先討論",
                "晶片設計的驗證流程，",
                "特別是前段模擬時常遇到",
                "非同步時脈域切換的問題，",
                "如果沒有加上適當的",
                "雙級同步器來保護訊號，",
                "在進行閘級模擬的時候",
                "就很容易出現難以追蹤的",
                "時序違規與亞穩態現象，",
                "所以明天要先跑完一次完整的",
            ],
            [
                ["設計規則", "設記規則", "設計歸則", "攝計規則", "設計規責"],
                ["必須檢查", "必續檢查", "必須簡查", "閉須檢查", "必須檢査"],
                ["clock domain", "clock remain", "clog domain", "clock domains", "block domain"],
                ["必須確認", "必續確認", "必須卻認", "必須確任", "閉須確認"],
                ["synchronizer", "sympathizer", "synthesizer", "synchronize", "synchronizers"],
                ["資料遺失", "資瞭遺失", "資料一失", "資料移失", "資料理失"],
                ["timing check", "timing chick", "timming check", "timing checks", "timing track"],
                ["setup violation", "setup vibration", "set up violation", "setup violations", "setup isolation"],
                ["因此我們", "因次我們", "因此我門", "音此我們", "因此喔們"],
                ["RTL simulation", "RTL stimulation", "ARL simulation", "RTL simulator", "RTL simulations"],
            ]
        ),
        (
            [
                "這個輸入法的核心架構",
                "希望能夠同時支援",
                "手打注音與即時語音輸入，",
                "而且在公司內部的",
                "高機密開發環境底下",
                "所有辨識與學習流程都必須",
                "百分之百維持在本機端執行，",
                "絕對不可以把任何文字或",
                "音訊碎片透過網路傳送到外部，",
                "同時還要控制整體常駐記憶體低於",
            ],
            [
                ["非常輕量", "非長輕量", "飛常輕量", "非常清量", "非常輕亮"],
                ["中英夾雜", "中音夾雜", "中英家雜", "中英夾雜著", "忠英夾雜"],
                ["完全離線", "完權離線", "完全理線", "完全離現", "玩全離線"],
                ["開發團隊", "開法團隊", "開發團對", "開發糰隊", "該發團隊"],
                ["資安規範", "資安歸範", "知安規範", "資安規范", "滋安規範"],
                ["安全隔離", "安全個離", "安權隔離", "安全格離", "暗全隔離"],
                ["不連雲端", "不連雲短", "步連雲端", "不聯雲端", "不連云端"],
                ["除錯紀錄", "除錯計錄", "出錯紀錄", "除錯紀路", "廚錯紀錄"],
                ["確保隱私", "卻保隱私", "確保引私", "確保隱思", "確寶隱私"],
                ["五百 megabytes", "五百 megabyte", "五白 megabytes", "五百 megabits", "誤百 megabytes"],
            ]
        ),
        (
            [
                "剛才測試這個模型推論",
                "如果每次都重新計算",
                "前面相同的系統提示詞與",
                "使用者已經打好的上下文，",
                "在長度越來越長的時候",
                "推論延遲就會線性上升，",
                "改成複用前綴快取之後",
                "每個候選只需要計算",
                "後面少數幾個新增的詞元，",
                "這樣應該可以顯著降低整體的",
            ],
            [
                ["速度太慢", "訴度太慢", "速度太曼", "速度泰慢", "數度太慢"],
                ["非常浪費", "非常浪廢", "飛常浪費", "非常朗費", "非常浪飛"],
                ["固定前綴", "固定前墜", "故定前綴", "固定錢綴", "顧定前綴"],
                ["歷史脈絡", "歷史脈落", "利史脈絡", "歷史麥絡", "歷史邁絡"],
                ["運算成本", "運蒜成本", "運算成奔", "運散成本", "雲算成本"],
                ["超過門檻", "超過門砍", "抄過門檻", "超過們檻", "超過門艦"],
                ["可以省下", "可以審下", "可以省夏", "可已省下", "可以生下"],
                ["候選詞彙", "後選詞彙", "候選詞匯", "候選辭彙", "厚選詞彙"],
                ["重複計算", "從複計算", "重複計蒜", "重覆計算", "重複寄算"],
                ["決策延遲", "絕策延遲", "決策顏遲", "決側延遲", "決策延池"],
            ]
        ),
        (
            [
                "這禮拜要把行動裝置版",
                "應用程式打包送去審查，",
                "但在編譯的過程中發現",
                "某幾個第三方相依套件",
                "沒有包含對應的模擬器架構，",
                "我們必須先檢查專案設定檔",
                "裡面的開發團隊識別碼與",
                "簽章憑證是不是都已經就緒，",
                "確認在模擬器上面可以正常啟動",
                "並且顯示鍵盤介面之後才能進行",
            ],
            [
                ["上架準備", "上價準備", "上架準被", "尚架準備", "上架准備"],
                ["進行測試", "近行測試", "進行測式", "盡行測試", "進行側試"],
                ["連結失敗", "連節失敗", "連結是敗", "廉潔失敗", "連結失拜"],
                ["需要升級", "需藥升級", "需要升極", "須要升級", "需要生級"],
                ["編譯失敗", "編易失敗", "邊譯失敗", "編譯是敗", "編譯失拜"],
                ["是否正確", "是佛正確", "是否政確", "試否正確", "是否正卻"],
                ["權限設定", "權現設定", "全限設定", "權限射定", "勸限設定"],
                ["才能打包", "才冷打包", "才能打胞", "才嫩打包", "財能打包"],
                ["鍵盤擴充", "見盤擴充", "鍵盤擴衝", "建盤擴充", "鍵盤擴充功能"],
                ["發布測試", "發佈測試", "發布測式", "法布測試", "發布側試"],
            ]
        ),
        (
            [
                "下午跑語音評測腳本時",
                "我們必須注意機器的",
                "系統負載平均值不能太高，",
                "因為背景如果有其他編譯",
                "正在搶佔處理器與繪圖核心，",
                "測出來的第五十與第九十五",
                "百分位延遲數字就會嚴重失真，",
                "所以每跑完一組實驗之前",
                "都要先記錄當下的系統資訊",
                "並確認這份數據完全可以",
            ],
            [
                ["千萬別忘", "千萬元忘", "千萬別望", "千晚別忘", "錢萬別忘"],
                ["處理器", "處裡器", "處理氣", "初理器", "處理器狀態"],
                ["影響結果", "影想結果", "影響結過", "應響結果", "影響節果"],
                ["工作任務", "工做任務", "工作任物", "工作人務", "公作任務"],
                ["記憶體頻寬", "記憶體頻寛", "記憶題頻寬", "記憶體平寬", "記憶体頻寬"],
                ["百分位數", "白分位數", "百分為數", "百分位數值", "百分位數目"],
                ["無法比較", "無發比較", "無法比教", "無琺比較", "無法比腳"],
                ["務必記錄", "物必記錄", "務必計錄", "務必紀路", "悟必記錄"],
                ["包含時間", "包涵時間", "包含時建", "包函時間", "包含實間"],
                ["重複驗證", "從複驗證", "重複驗正", "重覆驗證", "重複豔證"],
            ]
        ),
    ]

    for (sIdx, (chunks, candLists)) in sessions.enumerated() {
        var ctx = ""
        for tIdx in chunks.indices {
            ctx += chunks[tIdx]
            cases.append(SyntheticDecisionCase(
                id: "sliding-\(sIdx)-\(tIdx)",
                group: "sliding",
                context: ctx,
                candidates: candLists[tIdx]
            ))
        }
    }
    return cases
}

func parseArgs(_ args: ArraySlice<String>) -> [String: String] {
    var out: [String: String] = [:]
    var rest = args
    while let arg = rest.popFirst() {
        if arg == "--check-fidelity" || arg == "--standalone" {
            out[arg] = "true"
        } else if arg.hasPrefix("--"), let val = rest.popFirst() {
            out[arg] = val
        }
    }
    return out
}

if mode == "exp0-decision" {
    let flags = parseArgs(CommandLine.arguments.dropFirst(2))
    let cacheName = flags["--cache"] ?? "none"
    guard let cacheMode = ClefMini.PrefixCacheMode(rawValue: cacheName) else {
        fatalError("unknown --cache \(cacheName); expected none|perCall|persistent")
    }
    let kvStep = Int(flags["--kv-step"] ?? "64") ?? 64
    let workload = flags["--workload"] ?? "both"
    let checkFidelity = flags["--check-fidelity"] == "true"
    let holdSeconds = Int(flags["--hold-seconds"] ?? "0") ?? 0

    print("EXP0_DECISION cacheMode=\(cacheMode.rawValue) kvStep=\(kvStep) workload=\(workload) checkFidelity=\(checkFidelity)")
    printMemory("post-lexicon")

    let loadStart = now()
    let clef = try await ClefMini.load()
    print(String(format: "Clef-mini loaded in %.1f ms (mlxCacheLimit=%d bytes)", now() - loadStart, ClefMini.mlxCacheLimitBytes))
    printMemory("post-clef-load")

    let warmStart = now()
    _ = try await clef.languageScores(context: "暖機測試前綴", texts: ["這是一個測試", "這試一個測試"], cacheMode: cacheMode, kvStep: kvStep)
    print(String(format: "Warmup call in %.1f ms", now() - warmStart))
    printMemory("post-warmup")

    let corpusPath = flags["--corpus"] ?? "Tests/TaipoDecisionTests/Cases/eval-corpus.tsv"
    let rows = try String(contentsOfFile: corpusPath, encoding: .utf8)
        .split(separator: "\n")
        .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    let varyingCases = syntheticVaryingCases()

    if checkFidelity {
        struct DiffSample { let label: String; let candIdx: Int; let tokenCount: Int; let ref: Double; let got: Double; let diff: Double }
        await clef.resetPrefixCache()
        var corpusDiffs: [Double] = []
        var varyingDiffs: [Double] = []
        var samples: [DiffSample] = []
        var corpusTop1 = 0, corpusTotal = 0
        var varyingTop1 = 0, varyingTotal = 0
        for row in rows where row.count == 3 {
            let (keys, _, _) = (row[0], row[1], row[2])
            let candidates = Array(decoder.candidates(for: keys, previousLanguage: nil).prefix(DecisionPolicy.maxCandidates))
            guard DecisionPolicy.isAmbiguous(candidates) else { continue }
            let texts = candidates.map(\.text)
            let ref = try await clef.languageScores(context: "", texts: texts, cacheMode: .none, kvStep: kvStep)
            let got = try await clef.languageScores(context: "", texts: texts, cacheMode: cacheMode, kvStep: kvStep)
            for (ci, (r, g)) in zip(ref, got).enumerated() {
                let d = abs(r - g)
                corpusDiffs.append(d)
                samples.append(DiffSample(label: "corpus-\(corpusTotal)", candIdx: ci, tokenCount: texts[ci].count, ref: r, got: g, diff: d))
            }
            let refTop = ref.indices.max(by: { ref[$0] < ref[$1] })
            let gotTop = got.indices.max(by: { got[$0] < got[$1] })
            if refTop == gotTop { corpusTop1 += 1 }
            corpusTotal += 1
            if corpusTotal >= 100 { break }
        }
        await clef.resetPrefixCache()
        for item in varyingCases {
            let ref = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: .none, kvStep: kvStep)
            let got = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: cacheMode, kvStep: kvStep)
            for (ci, (r, g)) in zip(ref, got).enumerated() {
                let d = abs(r - g)
                varyingDiffs.append(d)
                samples.append(DiffSample(label: item.id, candIdx: ci, tokenCount: item.candidates[ci].count, ref: r, got: g, diff: d))
            }
            let refTop = ref.indices.max(by: { ref[$0] < ref[$1] })
            let gotTop = got.indices.max(by: { got[$0] < got[$1] })
            if refTop == gotTop { varyingTop1 += 1 }
            varyingTotal += 1
        }
        let allDiffs = corpusDiffs + varyingDiffs
        let maxDiff = allDiffs.max() ?? 0
        let meanDiff = allDiffs.isEmpty ? 0 : allDiffs.reduce(0, +) / Double(allDiffs.count)
        print(String(format: "FIDELITY[%@] total=%d/%d corpus=%d/%d (mean=%.6f max=%.6f) varying=%d/%d (mean=%.6f max=%.6f) overallMean=%.6f overallMax=%.6f",
                     cacheMode.rawValue,
                     corpusTop1 + varyingTop1, corpusTotal + varyingTotal,
                     corpusTop1, corpusTotal,
                     corpusDiffs.isEmpty ? 0 : corpusDiffs.reduce(0, +) / Double(corpusDiffs.count),
                     corpusDiffs.max() ?? 0,
                     varyingTop1, varyingTotal,
                     varyingDiffs.isEmpty ? 0 : varyingDiffs.reduce(0, +) / Double(varyingDiffs.count),
                     varyingDiffs.max() ?? 0,
                     meanDiff, maxDiff))
        for s in samples.sorted(by: { $0.diff > $1.diff }).prefix(10) {
            print(String(format: "  DIFF_TOP %@ cand=%d chars=%d ref=%.4f got=%.4f absDiff=%.4f",
                         s.label, s.candIdx, s.tokenCount, s.ref, s.got, s.diff))
        }
        fflush(stdout)
    }

    if workload == "corpus" || workload == "both" {
        await clef.resetPrefixCache()
        let lambdas = [0.25, 0.5, 1.0, 2.0, 4.0]
        struct Tally { var n = 0, engine = 0, ambiguous = 0, oracle = 0; var model: [Int] }
        var tallies: [String: Tally] = [:]
        var latencies: [Double] = []
        for row in rows where row.count == 3 {
            let (keys, label, cls) = (row[0], row[1], row[2])
            let candidates = Array(decoder.candidates(for: keys, previousLanguage: nil).prefix(DecisionPolicy.maxCandidates))
            var t = tallies[cls] ?? Tally(model: Array(repeating: 0, count: lambdas.count))
            t.n += 1
            let engineRight = candidates.first?.text == label
            if engineRight { t.engine += 1 }
            if candidates.contains(where: { $0.text == label }) { t.oracle += 1 }
            if DecisionPolicy.isAmbiguous(candidates) {
                t.ambiguous += 1
                let s = now()
                let lm = try await clef.languageScores(context: "", texts: candidates.map(\.text), cacheMode: cacheMode, kvStep: kvStep)
                latencies.append(now() - s)
                for (li, lambda) in lambdas.enumerated() {
                    let totals = zip(candidates, lm).map { c, score in
                        c.source == .literal ? -Double.infinity : -Decoder.penalty(c.edits) + lambda * score
                    }
                    let best = totals.indices.max { totals[$0] < totals[$1] || (totals[$0] == totals[$1] && $0 > $1) }!
                    if candidates[best].text == label { t.model[li] += 1 }
                }
            } else if engineRight {
                for li in lambdas.indices { t.model[li] += 1 }
            }
            tallies[cls] = t
        }
        print("class      n   engine  " + lambdas.map { String(format: "λ=%-5.2f", $0) }.joined(separator: " ") + "  ambiguous  in-top5")
        for (cls, t) in tallies.sorted(by: { $0.key < $1.key }) {
            let pct = { (x: Int) in String(format: "%5.1f%%", 100 * Double(x) / Double(t.n)) }
            print("\(cls.padding(toLength: 9, withPad: " ", startingAt: 0)) \(String(format: "%4d", t.n))  \(pct(t.engine))  " + t.model.map(pct).joined(separator: "  ") + "   \(String(format: "%4d", t.ambiguous))     \(pct(t.oracle))")
        }
        printLatencySummary("corpus-\(cacheMode.rawValue)", samples: latencies)
        printMemory("post-corpus")
    }

    if workload == "varying" || workload == "both" {
        await clef.resetPrefixCache()
        var freshLatencies: [Double] = []
        var slidingLatencies: [Double] = []
        for item in varyingCases {
            let s = now()
            _ = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: cacheMode, kvStep: kvStep)
            let ms = now() - s
            if item.group == "fresh" {
                freshLatencies.append(ms)
            } else {
                slidingLatencies.append(ms)
            }
        }
        printLatencySummary("varying-fresh-\(cacheMode.rawValue)", samples: freshLatencies)
        printLatencySummary("varying-sliding-\(cacheMode.rawValue)", samples: slidingLatencies)
        printLatencySummary("varying-all-\(cacheMode.rawValue)", samples: freshLatencies + slidingLatencies)
        printMemory("post-varying")
    }

    if holdSeconds > 0 {
        print("READY_FOR_FOOTPRINT pid=\(getpid())")
        fflush(stdout)
        try await Task.sleep(for: .seconds(holdSeconds))
        printMemory("post-hold")
        withExtendedLifetime(clef) {
            print("KEEPALIVE exp0-decision")
        }
    }
}

if mode == "exp0-coresident" {
    let flags = parseArgs(CommandLine.arguments.dropFirst(2))
    let whisperPath = flags["--whisper-model"] ?? VoiceSettings.modelURL.path
    let kvStep = Int(flags["--kv-step"] ?? "64") ?? 64
    let holdSeconds = Int(flags["--hold-seconds"] ?? "0") ?? 0
    let whisperURL = URL(fileURLWithPath: (whisperPath as NSString).expandingTildeInPath)

    print("EXP0_CORESIDENT whisperModel=\(whisperURL.lastPathComponent) kvStep=\(kvStep)")
    printMemory("post-lexicon")

    let clefStart = now()
    let clef = try await ClefMini.load()
    print(String(format: "Clef-mini loaded in %.1f ms", now() - clefStart))
    printMemory("post-clef-load")

    let cases = syntheticVaryingCases()
    for item in cases.prefix(5) {
        _ = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
    }
    var standaloneLatencies: [Double] = []
    for item in cases.dropFirst(5).prefix(20) {
        let s = now()
        _ = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
        standaloneLatencies.append(now() - s)
    }
    printLatencySummary("clef-standalone-persistent", samples: standaloneLatencies)
    printMemory("post-clef-only")

    let recognizer = WhisperRecognizer(modelURL: whisperURL)
    let whisperStart = now()
    try await recognizer.load()
    print(String(format: "Whisper loaded (%@) in %.1f ms", whisperURL.lastPathComponent, now() - whisperStart))
    printMemory("post-whisper-load")

    // 3.0 s synthetic 16 kHz mono 440 Hz sine wave (no user audio, never log any decoded text).
    let sampleCount = 48_000
    let sineSamples = (0..<sampleCount).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 0.05) }
    let txStart = now()
    _ = try await recognizer.transcribe(sineSamples)
    print(String(format: "Whisper synthetic-sine 3.0s transcribe in %.1f ms", now() - txStart))
    printMemory("post-whisper-transcribe")

    var coresidentLatencies: [Double] = []
    for item in cases.dropFirst(50).prefix(20) {
        let s = now()
        _ = try await clef.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
        coresidentLatencies.append(now() - s)
    }
    printLatencySummary("clef-coresident-persistent", samples: coresidentLatencies)
    printMemory("post-coresident-decisions")

    if holdSeconds > 0 {
        print("READY_FOR_FOOTPRINT pid=\(getpid())")
        fflush(stdout)
        try await Task.sleep(for: .seconds(holdSeconds))
        printMemory("post-hold")
        withExtendedLifetime((clef, recognizer)) {
            print("KEEPALIVE exp0-coresident")
        }
    }
}

if mode == "exp0-sherpa-abi" {
    print(SherpaOnlineRecognizer.abiReport())
}

func loadAudioSamples16kMono(wavPath: String?) throws -> [Float] {
    guard let wavPath else {
        // Fallback 5.0 s synthetic 440 Hz tone.
        return (0..<80_000).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 0.05) }
    }
    let url = URL(fileURLWithPath: (wavPath as NSString).expandingTildeInPath)
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard format.sampleRate == 16_000.0, format.channelCount == 1 else {
        throw NSError(domain: "taipo-bench", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "expected 16 kHz mono WAV, got \(format.sampleRate) Hz x \(format.channelCount) ch"
        ])
    }
    guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw NSError(domain: "taipo-bench", code: 2, userInfo: [NSLocalizedDescriptionKey: "cannot allocate audio buffer"])
    }
    try file.read(into: buf)
    guard let channel = buf.floatChannelData?[0] else {
        throw NSError(domain: "taipo-bench", code: 3, userInfo: [NSLocalizedDescriptionKey: "audio not float32"])
    }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buf.frameLength)))
}

final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

final class ReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        lock.lock()
        if ready {
            lock.unlock()
            return
        }
        ready = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if ready {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}

if mode == "exp0-coresident-sherpa" {
    let flags = parseArgs(CommandLine.arguments.dropFirst(2))
    let appSupport = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Taipo")
    let libPath = (flags["--sherpa-lib"] as NSString?)?.expandingTildeInPath
        ?? appSupport.appendingPathComponent("runtimes/sherpa-onnx-v2.0.3-osx-arm64/lib/libsherpa-onnx-c-api.dylib").path
    let modelDirPath = (flags["--sherpa-model-dir"] as NSString?)?.expandingTildeInPath
        ?? appSupport.appendingPathComponent("models/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20").path
    let modelDir = URL(fileURLWithPath: modelDirPath)
    let decoderFile = flags["--decoder-file"] ?? "decoder-epoch-99-avg-1.onnx"
    let threads = Int32(flags["--threads"] ?? "2") ?? 2
    let decoding = flags["--decoding"] ?? "greedy_search"
    let standalone = flags["--standalone"] == "true"
    let wavPath = flags["--wav"]
    let rounds = Int(flags["--rounds"] ?? "5") ?? 5
    let kvStep = Int(flags["--kv-step"] ?? "64") ?? 64
    let holdSeconds = Int(flags["--hold-seconds"] ?? "0") ?? 0

    let samples = try loadAudioSamples16kMono(wavPath: wavPath)
    let audioSeconds = Double(samples.count) / 16_000.0
    print(String(
        format: "EXP0_SHERPA standalone=%@ threads=%d decoding=%@ decoder=%@ audioSeconds=%.2f rounds=%d kvStep=%d",
        standalone ? "true" : "false", threads, decoding, decoderFile, audioSeconds, rounds, kvStep
    ))
    printMemory("post-lexicon")

    var clef: ClefMini? = nil
    let cases = syntheticVaryingCases()
    let warmupCases = Array(cases.prefix(5))
    let benchCases = Array(cases.dropFirst(50).prefix(20))
    if !standalone {
        let clefStart = now()
        let loaded = try await ClefMini.load()
        clef = loaded
        print(String(format: "Clef-mini loaded in %.1f ms", now() - clefStart))
        printMemory("post-clef-load")
        await loaded.resetPrefixCache()
        for item in warmupCases {
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
        }
        var standaloneLat: [Double] = []
        for item in benchCases {
            let s = now()
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
            standaloneLat.append(now() - s)
        }
        printLatencySummary("clef-standalone-persistent", samples: standaloneLat)
        printMemory("post-clef-only")
    }

    let sherpaStart = now()
    let sherpa = try SherpaOnlineRecognizer(
        libraryPath: libPath,
        encoderPath: modelDir.appendingPathComponent("encoder-epoch-99-avg-1.int8.onnx").path,
        decoderPath: modelDir.appendingPathComponent(decoderFile).path,
        joinerPath: modelDir.appendingPathComponent("joiner-epoch-99-avg-1.int8.onnx").path,
        tokensPath: modelDir.appendingPathComponent("tokens.txt").path,
        numThreads: threads,
        decodingMethod: decoding,
        maxActivePaths: 4,
        enableEndpoint: true,
        rule1MinTrailingSilence: 2.4,
        rule2MinTrailingSilence: 0.6,
        rule3MinUtteranceLength: 20.0
    )
    print(String(
        format: "Sherpa loaded in %.1f ms (sherpa=%@ onnxruntime=%@)",
        now() - sherpaStart, sherpa.libraryVersion, sherpa.onnxRuntimeVersion
    ))
    printMemory("post-sherpa-load")

    var allChunkMs: [Double] = []
    for round in 1...max(1, rounds) {
        let roundStart = now()
        let streamStats = sherpa.streamChunks(samples: samples, chunkSize: 1600, trailingSilenceSeconds: 0.8)
        let computeMs = now() - roundStart
        let rtf = computeMs / ((audioSeconds + 0.8) * 1000.0)
        allChunkMs.append(contentsOf: streamStats.chunkDecodeMs)
        print(String(
            format: "SHERPA_ROUND[%d] computeMs=%.1f ms rtf=%.4f chunks=%d endpoints=%d outputChars=%d outputTokens=%d",
            round, computeMs, rtf, streamStats.chunkDecodeMs.count, streamStats.endpointsTriggered, streamStats.totalChars, streamStats.totalTokens
        ))
        printMemory("post-sherpa-round-\(round)")
    }
    printLatencySummary("sherpa-chunk-100ms", samples: allChunkMs)

    if let loaded = clef {
        await loaded.resetPrefixCache()
        for item in warmupCases {
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
        }
        var coresidentLat: [Double] = []
        for item in benchCases {
            let s = now()
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
            coresidentLat.append(now() - s)
        }
        printLatencySummary("clef-coresident-sherpa", samples: coresidentLat)
        printMemory("post-coresident-decisions")

        // Concurrent test: reset to the exact same initial prefix cache and stream continuously until all 20 Clef decisions complete.
        await loaded.resetPrefixCache()
        for item in warmupCases {
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
        }
        let stopFlag = LockedBool(false)
        let readyGate = ReadyGate()
        let streamTask = Task.detached(priority: .userInitiated) {
            var chunks: [Double] = []
            var roundsRun = 0
            let streamStart = now()
            while !stopFlag.get() {
                let s = sherpa.streamChunks(
                    samples: samples,
                    chunkSize: 1600,
                    trailingSilenceSeconds: 0.8,
                    onChunk: { _ in readyGate.signal() },
                    shouldStop: { stopFlag.get() }
                )
                chunks.append(contentsOf: s.chunkDecodeMs)
                roundsRun += 1
            }
            let streamEnd = now()
            readyGate.signal()
            return (chunks: chunks, rounds: roundsRun, streamStart: streamStart, streamEnd: streamEnd)
        }
        await readyGate.wait()

        var concurrentClefLat: [Double] = []
        var clefSpans: [(start: Double, end: Double)] = []
        let clefStart = now()
        for item in benchCases {
            let s = now()
            _ = try await loaded.languageScores(context: item.context, texts: item.candidates, cacheMode: .persistent, kvStep: kvStep)
            let e = now()
            concurrentClefLat.append(e - s)
            clefSpans.append((s, e))
        }
        let clefEnd = now()
        stopFlag.set(true)
        let streamOutcome = await streamTask.value
        let overlapped = clefSpans.filter { $0.start >= streamOutcome.streamStart && $0.end <= streamOutcome.streamEnd }.count
        print(String(
            format: "CONCURRENT_OVERLAP clef=%d/%d sherpa_rounds=%d sherpa_chunks=%d stream_span_ms=%.1f clef_span_ms=%.1f",
            overlapped, clefSpans.count, streamOutcome.rounds, streamOutcome.chunks.count,
            streamOutcome.streamEnd - streamOutcome.streamStart, clefEnd - clefStart
        ))
        printLatencySummary("clef-concurrent-sherpa", samples: concurrentClefLat)
        printLatencySummary("sherpa-concurrent-chunk-100ms", samples: streamOutcome.chunks)
        printMemory("post-concurrent")
    }

    if holdSeconds > 0 {
        print("READY_FOR_FOOTPRINT pid=\(getpid())")
        fflush(stdout)
        try await Task.sleep(for: .seconds(holdSeconds))
        printMemory("post-hold")
        withExtendedLifetime((clef, sherpa)) {
            print("KEEPALIVE exp0-coresident-sherpa")
        }
    }
}

if mode == "decision-shared" {
    // Spec 034 Stage 4, QW36/QW37: one arm per process, the same candidates and rule (taipo-bench
    // `decision`: literal = −∞, λ = 2, empty context). TAIPO_DECISION_ARM=clef runs ClefMini in this
    // process; =shared runs SharedHelperDecider (the IME's path) on TAIPO_QWEN_HELPER, a
    // TaipoQwenHelper laid out as Contents/Helpers with its metallib in Contents/Resources.
    // TAIPO_ROWS_OUT gets one line per corpus row: line, class, ambiguous, correct, ms. Numbers only.
    // Spec 034 Stage 5: TAIPO_QWEN_MODEL = model directory (default: the IME's choice under
    // Application Support); TAIPO_SHARED_START=decision starts the helper through `loadForDecision`
    // (no audio encoder, plus the warm-up) instead of `load`; TAIPO_VOICE_WAV = a public 16 kHz WAV
    // transcribed once after the corpus (the first voice request), reported as numbers only;
    // TAIPO_DECISION_ROWS = only the first N corpus rows.
    let corpusPath = CommandLine.arguments.dropFirst(2).first ?? "Tests/TaipoDecisionTests/Cases/eval-corpus.tsv"
    let env = ProcessInfo.processInfo.environment
    let arm = env["TAIPO_DECISION_ARM"] ?? "shared"
    let rows = try String(contentsOfFile: corpusPath, encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    let lambda = DecisionPolicy.defaultLambda
    final class PidBox: @unchecked Sendable {
        let lock = NSLock()
        var pid: Int32?
    }
    let pidBox = PidBox()
    func helperUsage() -> (now: UInt64, peak: UInt64)? {
        guard let pid = pidBox.lock.withLock({ pidBox.pid }) else { return nil }
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint) : nil
    }
    func selfPeak() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? UInt64(max(0, info.ledger_phys_footprint_peak)) : 0
    }
    let selfBefore = taskMemoryStats().physFootprintBytes
    var score: ([Candidate]) async throws -> [Double]?
    var shared: Qwen3ASRRecognizer?
    let loadStart = now()
    if arm == "clef" {
        let clef = try await ClefMini.load()
        score = { try await clef.languageScores(context: "", texts: $0.map(\.text)) }
    } else {
        guard let helperPath = env["TAIPO_QWEN_HELPER"] else { fatalError("set TAIPO_QWEN_HELPER") }
        let decisionStart = env["TAIPO_SHARED_START"] == "decision"
        let qwen = Qwen3ASRRecognizer(
            modelDirectory: env["TAIPO_QWEN_MODEL"].map { URL(fileURLWithPath: $0) },
            helper: VoiceHelperConfiguration(executableURL: URL(fileURLWithPath: helperPath)),
            scheduleIdle: { _, _ in {} },
            onLog: { line in
                let fields = line.split(separator: " ")
                if fields.contains("event=helper_launch"),
                   let pid = fields.first(where: { $0.hasPrefix("pid=") }).flatMap({ Int32($0.dropFirst(4)) }) {
                    pidBox.lock.withLock { pidBox.pid = pid }
                }
            })
        if decisionStart { try await qwen.loadForDecision() } else { try await qwen.load() }
        shared = qwen
        let timeout = env["TAIPO_DECISION_TIMEOUT"].flatMap(Double.init) ?? SharedHelperDecider.requestTimeout
        let decider = SharedHelperDecider(recognizer: qwen, timeout: timeout)
        score = { candidates in
            do {
                return try await decider.decide(context: "", keys: "", candidates: candidates).scores
            } catch {
                // A failed decision keeps the engine order; relaunch so the run goes on (counted).
                print("decision_error \(error)")
                // A decision-only run stays decision-only: no relaunch through `load`.
                if !decisionStart { try? await qwen.load() }
                return nil
            }
        }
    }
    let loadedMs = now() - loadStart
    let selfLoaded = taskMemoryStats().physFootprintBytes
    let helperLoaded = helperUsage()
    var latencies: [Double] = []
    var lines: [String] = []
    var correct = 0, engineRight = 0, missing = 0, n = 0
    var helperMax: UInt64 = helperLoaded?.now ?? 0
    var firstMs: Double?
    let rowLimit = env["TAIPO_DECISION_ROWS"].flatMap(Int.init) ?? Int.max
    for (i, row) in rows.enumerated() where row.count == 3 && i < rowLimit {
        let (keys, label, cls) = (row[0], row[1], row[2])
        let candidates = Array(decoder.candidates(for: keys, previousLanguage: nil).prefix(DecisionPolicy.maxCandidates))
        n += 1
        let engineOK = candidates.first?.text == label
        if engineOK { engineRight += 1 }
        let asks = DecisionPolicy.isAmbiguous(candidates)
        var ok = engineOK
        var ms = 0.0
        if asks {
            let s = now()
            let lm = try await score(candidates)
            ms = now() - s
            if firstMs == nil { firstMs = ms } else { latencies.append(ms) }
            if ms > 1000 { print(String(format: "slow_decision row=%d ms=%.1f load1=%@", i + 1, ms, loadAverage1())) }
            if let lm {
                let totals = zip(candidates, lm).map { c, v in c.source == .literal ? -Double.infinity : -Decoder.penalty(c.edits) + lambda * v }
                let best = totals.indices.max { totals[$0] < totals[$1] || (totals[$0] == totals[$1] && $0 > $1) }!
                ok = candidates[best].text == label
            } else {
                missing += 1
            }
            if let u = helperUsage() { helperMax = max(helperMax, u.now) }
        }
        if ok { correct += 1 }
        lines.append("\(i + 1)\t\(cls)\t\(asks ? 1 : 0)\t\(ok ? 1 : 0)\t\(String(format: "%.3f", ms))")
    }
    if let out = env["TAIPO_ROWS_OUT"] { try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8) }
    latencies.sort()
    let mb = { (b: UInt64) in String(format: "%.1f", Double(b) / 1_000_000) }
    print("arm=\(arm) rows=\(n) accuracy=\(String(format: "%.2f", 100 * Double(correct) / Double(n)))% engine=\(String(format: "%.2f", 100 * Double(engineRight) / Double(n)))% ambiguous=\(latencies.count + (firstMs == nil ? 0 : 1)) no_scores=\(missing)")
    print(String(format: "load_ms=%.1f first_decision_ms=%.1f", loadedMs, firstMs ?? -1))
    if !latencies.isEmpty {
        print("latency_ms (excluding the first) p50=\(String(format: "%.1f", nearestRankPercentile(latencies, 50))) p95=\(String(format: "%.1f", nearestRankPercentile(latencies, 95))) max=\(String(format: "%.1f", latencies.last!)) n=\(latencies.count)")
    }
    print("self_footprint_MB before=\(mb(selfBefore)) loaded=\(mb(selfLoaded)) end=\(mb(taskMemoryStats().physFootprintBytes)) lifetime_peak=\(mb(selfPeak()))")
    if let helperLoaded {
        let end = helperUsage()
        print("helper_footprint_MB ready=\(mb(helperLoaded.now)) max_sampled=\(mb(helperMax)) end=\(mb(end?.now ?? 0)) lifetime_peak=\(mb(end?.peak ?? 0))")
    }
    if let shared, let wav = env["TAIPO_VOICE_WAV"] {
        // Stage 5 (QW43): the first voice request after the corpus; peaks before and after it.
        let samples = try loadAudioSamples16kMono(wavPath: wav)
        let before = helperUsage()
        let s = now()
        let text = try await shared.transcribe(samples)
        let ms = now() - s
        let after = helperUsage()
        print("first_voice ms=\(String(format: "%.1f", ms)) chars=\(text.count) audio_s=\(String(format: "%.2f", Double(samples.count) / 16_000)) load1=\(loadAverage1())")
        print("helper_peak_MB before_voice=\(mb(before?.peak ?? 0)) after_voice=\(mb(after?.peak ?? 0)) now_after_voice=\(mb(after?.now ?? 0))")
    }
    if let shared { await shared.unloadAndWait() }
}

if mode == "decision-compare" {
    // Spec 034 QW36: paired bootstrap (10,000 resamples, SplitMix64 seed 2026) of the per-row
    // correctness in two `decision-shared` row files: b − a.
    let args = Array(CommandLine.arguments.dropFirst(2))
    func load(_ path: String) throws -> [Int: (cls: String, ok: Int)] {
        var out: [Int: (cls: String, ok: Int)] = [:]
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            out[Int(f[0])!] = (f[1], Int(f[3])!)
        }
        return out
    }
    let a = try load(args[0]), b = try load(args[1])
    precondition(Set(a.keys) == Set(b.keys))
    var state: UInt64 = 2026
    func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    for subset in ["ALL", "zh-typo"] {
        let keys = a.keys.sorted().filter { subset == "ALL" || a[$0]!.cls == subset }
        let d = keys.map { Double(b[$0]!.ok - a[$0]!.ok) }
        let n = d.count
        let observed = d.reduce(0, +) / Double(n)
        var boots: [Double] = []
        for _ in 0 ..< 10_000 {
            var s = 0.0
            for _ in 0 ..< n { s += d[Int(next() % UInt64(n))] }
            boots.append(s / Double(n))
        }
        boots.sort()
        let onlyB = keys.filter { b[$0]!.ok == 1 && a[$0]!.ok == 0 }.count
        let onlyA = keys.filter { a[$0]!.ok == 1 && b[$0]!.ok == 0 }.count
        print(String(format: "%@ n=%d a=%.2f%% b=%.2f%% diff(b-a)=%+.2f pp CI95=[%+.2f, %+.2f] discordant b-only=%d a-only=%d",
                     subset, n, 100 * Double(keys.filter { a[$0]!.ok == 1 }.count) / Double(n),
                     100 * Double(keys.filter { b[$0]!.ok == 1 }.count) / Double(n),
                     100 * observed, 100 * boots[250], 100 * boots[9_749], onlyB, onlyA))
    }
}

func loadAverage1() -> String {
    var loads = [Double](repeating: 0, count: 3)
    return getloadavg(&loads, 3) == 3 ? String(format: "%.2f", loads[0]) : "?"
}
