/* ==========================================================================
   Taipo Product Landing Page - Interactive Behavior & Bilingual Dictionary
   Zero external runtime dependencies.
   ========================================================================== */

(() => {
  "use strict";

  const I18N = {
    zh: {
      page_title: "Taipo | 全本機中英混打與雙語語音輸入法",
      skip: "跳至主要內容",
      nav_pillars: "核心設計",
      nav_metrics: "實測數據",
      nav_arch: "系統架構",
      nav_download: "下載",
      nav_install: "原始碼與常見問題",
      cta_header: "免費下載",
      cta_primary: "GitHub 原始碼",
      cta_download: "下載 macOS 版",
      cta_install_steps: "macOS 安裝說明",
      cta_appstore: "App Store 免費下載（iOS）",
      hero_beta_meta: "目前僅支援 M 系列晶片（不支援 Intel Mac）· macOS 14+ · Apple 公證簽章 · 打字永久免費",
      hero_ios_meta: "iPhone · iOS 17+ · App Store 上架 · 免開「允許完整取用」就能打字",

      dl_eyebrow: "macOS v0.1.3",
      dl_title_1: "macOS 版，",
      dl_title_2: "現在就能下載。",
      dl_lead: "一個 .dmg 裝好輸入法與設定 App。內建本地 AI 整句選字預設開啟，零上傳保護隱私。",
      dl_meta_chip: "目前僅支援 M 系列晶片（不支援 Intel Mac）",
      dl_meta_notarized: "Apple 公證簽章",
      cta_download_dmg: "下載 .dmg（68.3 MB）",
      dl_release_link: "GitHub Release 頁面與更新說明",
      dl_changelog_link: "更新紀錄（Changelog）",
      footer_changelog: "更新紀錄",
      footer_privacy: "隱私權政策",
      copy_sha: "複製",
      dl_verify_hint: "下載後可在終端機核對：",
      steps_title: "三步完成安裝",
      step1_head: "打開 .dmg，拖進「應用程式」",
      step1_desc: "下載並打開 Taipo-0.1.3-arm64.dmg，將 Taipo.app 拖進「應用程式」資料夾。",
      step2_head: "開啟 Taipo，點「安裝 Taipo 輸入法」",
      step2_desc: "設定 App 會把輸入法裝到你的使用者帳號下，不需要終端機或系統管理員密碼。",
      step3_head: "在「系統設定 → 鍵盤 → 輸入方式」加入 Taipo",
      step3_desc: "按「+」，選「繁體中文」→「Taipo」。內建本地 AI 整句選字預設開啟；若要使用右 Shift 離線語音，在設定 App 的語音區打開「按住右 Shift 說話」，再按「下載語音模型（約 1.2 GB）」即可。",
      bt1_title: "打字與語音，永久免費",
      bt1_desc: "注音英文直接連打、不打聲調、手滑自動救回、本地 AI 整句選字、選字記憶，加上右 Shift 離線語音，全部免費使用。",
      bt2_title: "已免費的功能，以後也免費",
      bt2_desc: "已開放的免費功能不會改成付費；日後若有另外推出的付費項目，會額外公開公告。",
      bt3_title: "零上傳保護隱私",
      bt3_desc: "按鍵與語音只在你的 Mac 上處理，錄音不存檔、不上傳。只有下載語音模型或檢查更新時才會連網，自動檢查更新可在設定中關閉。",
      ios_status: "iOS 1.0 已在 App Store 上架：26 MB 離線 AI 鍵盤，免開「允許完整取用」就能直接打字與手滑救字，打字永久免費。",
      ios_appstore_link: "前往 App Store",
      contact_label: "聯絡與社群：",

      hero_eyebrow: "Mac / iPhone 離線中文輸入法",
      hero_title_1: "中英一起打，",
      hero_title_2: "手滑不用改。",
      hero_subtext: "專為台灣打造的大千注音 × 英文免切換輸入法。不打聲調、手滑按偏隔壁鍵自動救回，輕量本機 AI 模型（iPhone 約 26 MB／Mac 約 41 MB）完全離線，資料永不離開你的裝置。",

      tab_typing: "中英混打與容錯",
      tab_voice: "右 Shift 本機語音",
      tab_privacy: "Secure Input 鎖定",

      typing_meta_label: "零切換大千注音 + 英文手殘容錯",
      replay: "重播輸入",
      raw_keys: "原始按鍵",
      typo_note: "未切換英數 / 鄰鍵容錯",
      cand_top: "首選",
      cand_hint: "點選任一候選詞即可即時切換送出結果。",
      cand_selected_prefix: "已選擇第 ",
      cand_selected_suffix: " 項候選，本機將靜默記住你的偏好。",

      voice_meta_label: "按住右 Shift 說話，全程留在本機記憶體",
      voice_btn: "按一下模擬右 Shift 語音",
      voice_btn_active: "本機辨識中...",
      voice_ready: "已就緒 · 靜音閘門與防回音啟用中",
      voice_listening: "僅存於記憶體 · 辨識完成即釋放音訊",
      voice_done: "完成辨識 · 0 bytes 上傳雲端",

      privacy_meta_label: "作業系統層級密碼欄保護與登入框防護",
      guard_locked: "學習已鎖定",
      secret_field_label: "模擬密碼欄或單詞登入框（可試打任意字元）",
      guard_rule_1: "短時工作記憶狀態",
      guard_val_1: "已即時歸零",
      guard_rule_2: "單一英數字串 Enter 送出",
      guard_val_2: "絕不寫入學習紀錄",
      guard_rule_3: "網路連線封包",

      pillars_title_1: "三種輸入體驗，",
      pillars_title_2: "收進同一套離線引擎。",
      pillars_lead: "捨棄傳統「詞圖加補丁規則」與雲端語音工具的兩難，讓本機 AI 整句打字、本機雙語語音與本機選字記憶在你的電腦上協作。",
      p1_title_1: "零切換中英混打，",
      p1_title_2: "手滑也能直接對",
      p1_desc: "不用反覆按中英切換鍵。輕量本機 AI 模型（Key2Text，iPhone 約 26 MB／Mac 約 41 MB）一次看完整串按鍵，直接判讀整句大千注音與英文技術名詞，容忍鄰鍵誤按、漏鍵與漏聲調，並提供多個候選。",
      p2_title: "純本機中英雙語語音",
      p2_desc: "按住右 Shift 即可口說輸入，由本機 MLX 量化模型（Qwen3-ASR 1.7B 4-bit）在記憶體內完成辨識，不落地存檔也不上傳音訊。內建靜音閘門與防回音保護，避免空白片段吐出幻覺文字。",
      p3_title_1: "隱私優先的本機選字記憶，",
      p3_title_2: "不改動底層權重",
      p3_desc: "你選過的字只記在自己的 Mac 上，不需要手動維護詞表。Taipo 不把私密詞彙微調進模型權重，可隨時在設定 App 關閉「自動記住常用選字」或一次清除全部紀錄。",
      r1_title: "作業系統層級密碼欄零記錄",
      r1_desc: "偵測到 Secure Input 或切換應用程式時，短時工作記憶立刻歸零。",
      r2_title: "防登入框誤學保護",
      r2_desc: "單獨一串 ASCII 英文直接按 Enter 送出時，系統強制略過自動學習。",
      r3_title: "完整使用者主權",
      r3_desc: "100% 離線不傳送按鍵或音訊，可隨時關閉學習開關或清除全部紀錄。",

      metrics_title_1: "實測工程數據，",
      metrics_title_2: "不靠行銷話術。",
      metrics_lead: "每項數字皆來自 Apple Silicon 本機自動化評測與記憶體閘門，公開可核對。",
      m1_label: "Key2Text 打字推論 p50",
      m1_note: "p95 延遲 88.5 ms，M 系列晶片 Mac 本機實測，採用 Mac 版約 41 MB 本機多候選整句模型。",
      m2_label: "Top-4 Oracle 整句命中率",
      m2_note: "實測 105/120 驗證集命中，獨立子程序記憶體占用 28-87 MB。",
      m3_label: "本機雙語語音 p50 延遲",
      m3_note: "macOS MLX Qwen3-ASR 1.7B 4-bit，峰值記憶體約 1.58 GB。",
      m4_label: "送往雲端的輸入與音訊",
      m4_note: "100% 離線推論，主輸入法程序零連結 MLX 與 CoreML 框架。",

      arch_eyebrow: "系統架構與隔離邊界",
      arch_title_1: "純 Swift 輸入法核心，",
      arch_title_2a: "將模型推論",
      arch_title_2b: "完全隔離在程序之外。",
      arch_lead: "macOS 輸入法掛載在系統層級，穩定性與記憶體上限絕不能與大型推論引擎綁死。Taipo 將 CoreML 與 MLX 推論全數移出主程序，透過清晰邊界控管故障與隱私。",

      svg_zone: "獨立程序隔離區 (OUT-OF-PROCESS HELPERS)",
      svg_app_1: "任意文字框、終端機、IDE",
      svg_app_2: "系統 Secure Input 密碼欄",
      svg_ime_1: "0 MLX / 0 CoreML 框架連結",
      svg_ime_2: "低記憶體常駐、按鍵事件派送",
      svg_ime_3: "候選窗呈現與降級容錯",
      svg_mem_title: "本機私有記憶 (Local Memory)",
      svg_mem_1: "OS Secure Input 零學習閘門",
      svg_mem_2: "單詞 ASCII Enter 登入防護",
      svg_h1_1: "輕量本機模型（iPhone 26 MB／Mac 41 MB）",
      svg_h1_2: "整句大千注音與英文混打、多候選",
      svg_h2_1: "Qwen3-ASR 1.7B 4-bit 本機雙語辨識",
      svg_h2_2: "純記憶體錄音、靜音閘門與防回音強化",

      an1_title: "主程序隔離 CoreML / MLX",
      an1_desc: "Taipo 輸入法主程序以純 Swift 建置，不連結 CoreML 或 MLX。即使模型子程序重啟或記憶體回收，使用者打字與切換焦點依然穩定不卡死。",
      an2_title: "客戶端開源，隱私可查證",
      an2_desc: "macOS 與 iOS 客戶端原始碼完整公開於 GitHub，macOS 安裝檔皆經 Apple 官方簽章與公證。密碼欄退讓、離線處理，以及只在下載語音模型或檢查更新時連網（自動檢查更新可在設定中關閉），任何人都能直接檢查程式碼確認。",
      an3_title: "跨平台務實路線",
      an3_desc: "macOS 端已開放 v0.1.3 下載，包含完整本機打字與雙語語音；iOS 1.0 已在 App Store 免費上架，是 26 MB 離線 AI 鍵盤，免開「允許完整取用」就能直接打字與手滑救字。",

      install_title_1: "想自己審計？",
      install_title_2: "從原始碼建置。",
      install_lead: "一般使用者請直接下載上方的公證版 .dmg。客戶端原始碼以 Apache-2.0 開源供隱私審計，也能自行建置；.dmg 內附的 Key2Text 模型權重為專有資產，不適用 Apache-2.0，自行建置版也不含這些權重。",
      req_hw_label: "硬體需求",
      req_hw_value: "目前僅支援 M 系列晶片的 Mac",
      req_os_label: "系統與工具",
      req_status_label: "平台進度",
      req_status_val: "macOS v0.1.3 開放下載 / iOS 1.0 App Store 上架",
      copy_btn: "複製指令",
      copy_done: "已複製",
      copy_fail: "請手動選取",

      faq_heading: "開源邊界與常見問題",
      q1: "為什麼客戶端開源，但訓練配方與模型權重維持私有？",
      a1: "輸入法會接觸密碼、私訊與機密程式碼。所以 Taipo 把客戶端 App、核心引擎與評測框架以 Apache-2.0 開源在 GitHub，任何人都能自己檢查它的網路行為與隱私保護邏輯；訓練好的 AI 模型權重與訓練配方則保留為專有資產。",
      q2: "Taipo 真的完全離線嗎？什麼時候會連網？",
      a2: "所有整句選字、語音辨識與個人化紀錄都在你的 Mac 上完成，按鍵與音訊傳送至雲端的位元組數為 0 bytes。只有下載語音模型（約 1.2 GB）或檢查更新時才會連網。設定 App 預設每天自動檢查一次更新，可關閉「自動檢查更新」，改成只在你按「檢查更新」時檢查。",
      q3: "個人化學習會記住密碼或帳號嗎？能刪除嗎？",
      a3: "不會。當作業系統啟用 Secure Input（密碼欄）時學習自動鎖定且短時記憶歸零；未標記密碼欄但直接以單一英數字串按 Enter 送出的登入框也會強制略過。在 Taipo App 可以隨時關閉學習或清除全部紀錄，也能對單一詞條按「忘記」或「不再學習」，並在「不再學習清單」管理。",
      q4: "支援 iPhone 或 Intel Mac 嗎？",
      a4: "支援 iPhone：iOS 1.0 已在 App Store 免費上架（iOS 17 以上），一般打字與本地 AI 整句選字不需開啟「允許完整取用」；離線語音輸入為選配，使用時才需開啟。macOS 版目前僅支援 M 系列晶片的 Mac（macOS 14 以上），不支援 Intel Mac。",

      footer_tagline: "Taipo · 專為台灣打造的純本機中英混打與語音輸入法"
    },

    en: {
      page_title: "Taipo | On-Device Bilingual Typing & Voice IME for macOS",
      skip: "Skip to main content",
      nav_pillars: "Design",
      nav_metrics: "Benchmarks",
      nav_arch: "Architecture",
      nav_download: "Download",
      nav_install: "Source & FAQ",
      cta_header: "Download",
      cta_primary: "Source on GitHub",
      cta_download: "Download for macOS",
      cta_install_steps: "Install on macOS",
      cta_appstore: "Download on the App Store (iOS)",
      hero_beta_meta: "Apple Silicon Macs only (M-series; Intel Macs not supported) · macOS 14+ · Notarized by Apple · Typing free forever",
      hero_ios_meta: "iPhone · iOS 17+ · On the App Store · Type without Allow Full Access",

      dl_eyebrow: "macOS v0.1.3",
      dl_title_1: "Taipo for macOS ",
      dl_title_2: "is ready to download.",
      dl_lead: "One .dmg installs the input method and its Settings app. On-device AI sentence conversion is on by default, and nothing is uploaded.",
      dl_meta_chip: "Apple Silicon Macs only (M-series; no Intel)",
      dl_meta_notarized: "Notarized by Apple",
      cta_download_dmg: "Download .dmg (68.3 MB)",
      dl_release_link: "GitHub Release page & notes",
      dl_changelog_link: "Changelog",
      footer_changelog: "Changelog",
      footer_privacy: "Privacy",
      copy_sha: "Copy",
      dl_verify_hint: "Verify after download in Terminal:",
      steps_title: "Install in three steps",
      step1_head: "Open the .dmg and drag Taipo to Applications",
      step1_desc: "Download and open Taipo-0.1.3-arm64.dmg, then drag Taipo.app into the Applications folder.",
      step2_head: "Open Taipo and click “Install Taipo Input Method”",
      step2_desc: "The Settings app installs the input method for your user account. No Terminal or admin password needed.",
      step3_head: "Add Taipo in System Settings → Keyboard → Input Sources",
      step3_desc: "Click “+”, choose Traditional Chinese → Taipo. On-device AI sentence conversion is on by default. For Right Shift offline voice, turn on “Hold Right Shift to talk” in the Settings app’s voice section, then click “Download voice model (~1.2 GB)”.",
      bt1_title: "Typing and voice, free forever",
      bt1_desc: "Mixed Zhuyin-English typing without tones, typo rescue, on-device AI sentence conversion, choice memory, and Right Shift offline voice. All free.",
      bt2_title: "Free features stay free",
      bt2_desc: "Features already available for free will never turn paid. Any separate paid offering in the future will be announced separately.",
      bt3_title: "Zero upload, privacy first",
      bt3_desc: "Keystrokes and audio are processed only on your Mac. Recordings are never saved or uploaded. Taipo goes online only to download the voice model or check for updates, and automatic update checks can be turned off in Settings.",
      ios_status: "Taipo for iOS 1.0 is on the App Store: a 26 MB offline AI keyboard that types and rescues adjacent-key slips without Allow Full Access. Typing is free forever.",
      ios_appstore_link: "View on the App Store",
      contact_label: "Contact & community:",

      hero_eyebrow: "Offline Zhuyin-English IME for Mac & iPhone",
      hero_title_1: "Type Chinese & English together, ",
      hero_title_2: "typos fixed on-device.",
      hero_subtext: "Built for Taiwan: Dachen Zhuyin and English with zero mode switching. Skip tones, type fast, and let a compact on-device AI model (~26 MB on iPhone / ~41 MB on Mac) rescue adjacent-key slips—100% offline.",

      tab_typing: "Mixed Typing & Typos",
      tab_voice: "Right Shift Voice",
      tab_privacy: "Secure Input Guard",

      typing_meta_label: "Zero-switch Dachen Zhuyin + English typo tolerance",
      replay: "Replay",
      raw_keys: "Raw keys",
      typo_note: "No mode switch / typo tolerant",
      cand_top: "Top 1",
      cand_hint: "Click any candidate to update the committed sentence.",
      cand_selected_prefix: "Selected candidate #",
      cand_selected_suffix: ". Preference is recorded locally with zero cloud calls.",

      voice_meta_label: "Hold Right Shift to dictate in RAM only",
      voice_btn: "Simulate Right Shift dictation",
      voice_btn_active: "Transcribing locally...",
      voice_ready: "Ready · Silence gate & echo-guard active",
      voice_listening: "In-memory audio only · Discarded after decode",
      voice_done: "Done · 0 bytes sent to cloud",

      privacy_meta_label: "OS Secure Input & bare ASCII login-field protection",
      guard_locked: "Learning locked",
      secret_field_label: "Simulated password or login field (type anything to test)",
      guard_rule_1: "Short-term working memory",
      guard_val_1: "Cleared immediately",
      guard_rule_2: "Single-token ASCII + Enter",
      guard_val_2: "Skipped by learning guard",
      guard_rule_3: "Outbound network traffic",

      pillars_title_1: "Three fragmented input workflows, ",
      pillars_title_2: "unified completely offline.",
      pillars_lead: "Built to replace brittle dictionary-plus-patch rules and cloud voice tools with on-device AI sentence typing, bilingual speech, and choice memory that stays on your Mac.",
      p1_title_1: "Zero-switch mixed typing ",
      p1_title_2: "with typo tolerance",
      p1_desc: "Stop toggling between Chinese and English modes. A compact on-device AI model (Key2Text, ~26 MB on iPhone / ~41 MB on Mac) reads the whole key sequence at once, handling mixed Dachen Zhuyin and English technical terms while tolerating adjacent-key slips, dropped keys, and missing tones, with multiple candidates.",
      p2_title: "Pure on-device bilingual voice dictation",
      p2_desc: "Hold Right Shift to speak naturally in Mandarin and English. Powered by local MLX Qwen3-ASR 1.7B 4-bit running entirely in RAM with silence gating and echo-guard hardening, writing zero audio to disk.",
      p3_title_1: "Privacy-first choice memory ",
      p3_title_2: "without mutating model weights",
      p3_desc: "Candidates you pick are remembered only on your own Mac, with no glossary to maintain. Taipo never fine-tunes private terms into model weights; turn off “Auto-remember preferred choices” or wipe all history anytime in the Settings app.",
      r1_title: "OS-level Secure Input zero-learning",
      r1_desc: "When macOS reports Secure Input or focus changes, short-term memory is zeroed immediately.",
      r2_title: "Bare ASCII login-field safeguard",
      r2_desc: "Submitting a single bare ASCII token with Enter is automatically excluded from learning.",
      r3_title: "Full local user sovereignty",
      r3_desc: "100% offline with 0 bytes sent to cloud. Disable learning or wipe all history anytime.",

      metrics_title_1: "Verified engineering numbers, ",
      metrics_title_2: "measured on Apple Silicon.",
      metrics_lead: "Every metric is tracked by repeatable on-device latency and memory gates in the repository.",
      m1_label: "Key2Text typing latency (p50)",
      m1_note: "88.5 ms p95 measured on an M-series Mac with the ~41 MB Mac on-device multi-candidate sentence model.",
      m2_label: "Top-4 Oracle sentence accuracy",
      m2_note: "105/120 on evaluation suite, running in a 28-87 MB isolated helper.",
      m3_label: "On-device bilingual voice (p50)",
      m3_note: "macOS MLX Qwen3-ASR 1.7B 4-bit, ~1.58 GB peak memory footprint.",
      m4_label: "Keystrokes & audio sent to cloud",
      m4_note: "100% offline execution with zero MLX or CoreML linked in the main IME.",

      arch_eyebrow: "System Architecture",
      arch_title_1: "Pure Swift IME host ",
      arch_title_2a: "with strict out-of-process ",
      arch_title_2b: "ML isolation.",
      arch_lead: "System input methods must never risk freezing user apps or bloating host memory. Taipo keeps CoreML and MLX inference out of the main IME process and isolates every inference worker across a clean boundary.",

      svg_zone: "OUT-OF-PROCESS ISOLATED HELPERS",
      svg_app_1: "Text fields, terminal, or IDE",
      svg_app_2: "OS Secure Input passwords",
      svg_ime_1: "0 MLX / 0 CoreML linked",
      svg_ime_2: "Low-memory keystroke host",
      svg_ime_3: "Candidate UI & graceful fallback",
      svg_mem_title: "Local Private Memory",
      svg_mem_1: "OS Secure Input zero-learning gate",
      svg_mem_2: "Bare ASCII Enter login safeguard",
      svg_h1_1: "On-device model: iPhone 26 MB / Mac 41 MB",
      svg_h1_2: "Mixed Zhuyin-English decoding, multi-candidate",
      svg_h2_1: "Qwen3-ASR 1.7B 4-bit bilingual ASR",
      svg_h2_2: "In-RAM audio, silence gate & echo-guard",

      an1_title: "CoreML & MLX isolated out of process",
      an1_desc: "The macOS IME process is pure Swift with zero CoreML or MLX linkage. Helper restarts or memory reclamation never freeze typing across your apps.",
      an2_title: "Open-source client, verifiable privacy",
      an2_desc: "The full macOS and iOS client source code is public on GitHub, and macOS builds are Apple-signed and notarized. Anyone can inspect the code to verify password-field bypass, offline processing, and that Taipo goes online only to download the voice model or check for updates (automatic update checks can be turned off in Settings).",
      an3_title: "Pragmatic cross-platform path",
      an3_desc: "macOS v0.1.3 ships full local typing and bilingual voice. Taipo for iOS 1.0 is free on the App Store: a 26 MB offline AI keyboard that types and rescues adjacent-key slips without Allow Full Access.",

      install_title_1: "Want to audit it? ",
      install_title_2: "Build from source.",
      install_lead: "Most people should download the notarized .dmg above. The client source code is open source under Apache-2.0 for privacy audits and can be built from source. The Key2Text model weights bundled in the .dmg are proprietary and not under Apache-2.0; source builds do not include them.",
      req_hw_label: "Hardware",
      req_hw_value: "Apple Silicon Macs only (M-series)",
      req_os_label: "OS & Toolchain",
      req_status_label: "Platform status",
      req_status_val: "macOS v0.1.3 available / iOS 1.0 on the App Store",
      copy_btn: "Copy",
      copy_done: "Copied",
      copy_fail: "Select manually",

      faq_heading: "Open / Private Boundary & FAQ",
      q1: "Why is the client open-source while training recipes and model weights stay private?",
      a1: "An input method sees passwords, private messages, and proprietary code. That is why Taipo open-sources the client app, the core engine, and the evaluation framework under Apache License 2.0 on GitHub, so anyone can audit its network behavior and privacy logic. The trained AI model weights and training recipes stay proprietary.",
      q2: "Is Taipo truly 100% offline? When does it use the network?",
      a2: "All typing inference, voice recognition, and local learning stay on your Mac with 0 bytes of keystrokes or audio sent to any server. Taipo goes online only to download the voice model (~1.2 GB) or check for updates. The Settings app checks for updates once a day by default; turn off automatic update checks in Settings to check only when you click “Check for updates”.",
      q3: "Can personalization accidentally learn passwords, and can I erase history?",
      a3: "No. OS-level Secure Input locks learning and clears short-term memory immediately, and single-token bare ASCII strings submitted with Enter are skipped to protect unmarked login fields. In Taipo App you can disable learning or clear all history anytime, and use “Forget” or “Never learn” on a single entry, managed in the “Never-learn list”.",
      q4: "Is iPhone or Intel Mac supported?",
      a4: "iPhone is supported: Taipo for iOS 1.0 is free on the App Store (iOS 17+). Everyday typing and on-device AI sentence conversion work without Allow Full Access; offline voice dictation is optional and needs it only when you use it. Taipo for macOS supports Apple Silicon Macs only (M-series, macOS 14+). Intel Macs are not supported.",

      footer_tagline: "Taipo · On-device bilingual typing & voice IME built for Taiwan"
    }
  };

  let currentLang = "zh";
  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");

  function applyLanguage(lang) {
    currentLang = lang === "en" ? "en" : "zh";
    const dict = I18N[currentLang];

    document.documentElement.lang = currentLang === "en" ? "en" : "zh-Hant-TW";
    document.documentElement.dataset.lang = currentLang;
    document.title = dict.page_title;

    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.getAttribute("data-i18n");
      if (dict[key] !== undefined) {
        el.textContent = dict[key];
      }
    });

    document.querySelectorAll("[data-svg-i18n]").forEach((el) => {
      const key = el.getAttribute("data-svg-i18n");
      if (dict[key] !== undefined) {
        el.textContent = dict[key];
      }
    });

    document.querySelectorAll("[data-set-lang]").forEach((btn) => {
      const active = btn.getAttribute("data-set-lang") === currentLang;
      btn.classList.toggle("is-active", active);
      btn.setAttribute("aria-pressed", String(active));
    });
  }

  applyLanguage(currentLang);

  /* Language Toggle */
  document.querySelectorAll("[data-set-lang]").forEach((btn) => {
    btn.addEventListener("click", () => {
      applyLanguage(btn.getAttribute("data-set-lang"));
    });
  });

  /* Theme Toggle (Defaults to crisp light paper palette per brief) */
  const themeToggle = document.getElementById("themeToggle");
  if (themeToggle) {
    themeToggle.addEventListener("click", () => {
      const current = document.documentElement.dataset.theme === "dark" ? "dark" : "light";
      const next = current === "dark" ? "light" : "dark";
      document.documentElement.dataset.theme = next;
    });
  }

  /* Interactive Showcase Tabs */
  const tabs = Array.from(document.querySelectorAll(".mac-tab"));
  const panels = {
    typing: document.getElementById("panel-typing"),
    voice: document.getElementById("panel-voice"),
    privacy: document.getElementById("panel-privacy")
  };

  function activateTab(name) {
    tabs.forEach((tab) => {
      const isTarget = tab.getAttribute("data-tab") === name;
      tab.classList.toggle("is-active", isTarget);
      tab.setAttribute("aria-selected", String(isTarget));
    });
    Object.entries(panels).forEach(([key, panel]) => {
      if (!panel) return;
      const show = key === name;
      panel.hidden = !show;
      panel.classList.toggle("is-active", show);
    });
  }

  tabs.forEach((tab) => {
    tab.addEventListener("click", () => {
      activateTab(tab.getAttribute("data-tab"));
    });
  });

  /* Tab 1: Typing Simulation & Clickable Top-4 Candidates */
  const typingCommitted = document.getElementById("typingCommitted");
  const typingRawKeys = document.getElementById("typingRawKeys");
  const candidateList = document.getElementById("candidateList");
  const candidateHint = document.getElementById("candidateHint");
  const replayTypingBtn = document.getElementById("replayTypingBtn");

  const typingSteps = [
    { raw: "5k4", text: "這" },
    { raw: "5k4ek4", text: "這個" },
    { raw: "5k4ek4 API", text: "這個 API" },
    { raw: "5k4ek4 API cl3vu;4", text: "這個 API 好像" },
    { raw: "5k4ek4 API cl3vu;4 u.32u03", text: "這個 API 好像有點" },
    { raw: "5k4ek4 API cl3vu;4 u.32u03 tricyk", text: "這個 API 好像有點 tricky" }
  ];

  let typingTimer = null;

  function selectCandidate(index) {
    if (!candidateList || !typingCommitted) return;
    const items = Array.from(candidateList.querySelectorAll(".candidate-item"));
    items.forEach((item, idx) => {
      const active = idx === index;
      item.classList.toggle("is-selected", active);
      item.setAttribute("aria-selected", String(active));
      if (active) {
        const textEl = item.querySelector(".cand-text");
        if (textEl) typingCommitted.textContent = textEl.textContent;
      }
    });
    if (candidateHint) {
      const d = I18N[currentLang];
      candidateHint.textContent = `${d.cand_selected_prefix}${index + 1}${d.cand_selected_suffix}`;
    }
  }

  if (candidateList) {
    candidateList.querySelectorAll(".candidate-item").forEach((item) => {
      item.addEventListener("click", () => {
        const idx = Number(item.getAttribute("data-cand-index") || "0");
        selectCandidate(idx);
      });
    });
  }

  function runTypingReplay() {
    if (!typingCommitted || !typingRawKeys) return;
    if (typingTimer) {
      clearTimeout(typingTimer);
      typingTimer = null;
    }

    if (reducedMotionQuery.matches) {
      const last = typingSteps[typingSteps.length - 1];
      typingRawKeys.textContent = last.raw;
      typingCommitted.textContent = last.text;
      selectCandidate(0);
      return;
    }

    let step = 0;
    function tick() {
      const current = typingSteps[step];
      typingRawKeys.textContent = current.raw;
      typingCommitted.textContent = current.text;
      step += 1;
      if (step < typingSteps.length) {
        typingTimer = setTimeout(tick, 220);
      } else {
        selectCandidate(0);
      }
    }
    tick();
  }

  if (replayTypingBtn) {
    replayTypingBtn.addEventListener("click", runTypingReplay);
  }

  /* Tab 2: Right Shift On-Device Bilingual Voice Simulation */
  const voiceSimBtn = document.getElementById("voiceSimBtn");
  const waveformBox = document.getElementById("waveformBox");
  const voiceStateText = document.getElementById("voiceStateText");
  const voiceOutput = document.getElementById("voiceOutput");

  const voicePhrases = [
    "幫我把這個 PR 的 benchmark 跑完再 merge，測試報告貼在 Slack 就好。",
    "這版 CoreML 模型的 p95 latency 已經壓在 88.5 ms 以內，可以直接進 review。"
  ];
  let voicePhraseIdx = 0;
  let voiceTimer = null;

  function triggerVoiceSim() {
    if (!voiceSimBtn || !waveformBox || !voiceStateText || !voiceOutput) return;
    if (voiceTimer) {
      clearTimeout(voiceTimer);
      voiceTimer = null;
    }

    const d = I18N[currentLang];
    voicePhraseIdx = (voicePhraseIdx + 1) % voicePhrases.length;
    const nextPhrase = voicePhrases[voicePhraseIdx];

    if (reducedMotionQuery.matches) {
      voiceOutput.textContent = nextPhrase;
      voiceStateText.textContent = d.voice_done;
      return;
    }

    voiceSimBtn.classList.add("is-recording");
    voiceSimBtn.setAttribute("aria-pressed", "true");
    waveformBox.classList.add("is-active");
    voiceStateText.textContent = d.voice_listening;
    voiceOutput.textContent = "...";

    voiceTimer = setTimeout(() => {
      voiceSimBtn.classList.remove("is-recording");
      voiceSimBtn.setAttribute("aria-pressed", "false");
      waveformBox.classList.remove("is-active");
      voiceOutput.textContent = nextPhrase;
      voiceStateText.textContent = I18N[currentLang].voice_done;
    }, 1150);
  }

  if (voiceSimBtn) {
    voiceSimBtn.addEventListener("click", triggerVoiceSim);
  }

  /* Copy buttons: each [data-copy-target] copies the text of the element with that id */
  document.querySelectorAll("[data-copy-target]").forEach((btn) => {
    const target = document.getElementById(btn.getAttribute("data-copy-target"));
    if (!target) return;
    const labelKey = btn.getAttribute("data-i18n");
    btn.addEventListener("click", async () => {
      const dict = I18N[currentLang];
      let ok = true;
      try {
        await navigator.clipboard.writeText((target.textContent || "").trim());
      } catch (_err) {
        ok = false;
      }
      btn.textContent = ok ? dict.copy_done : dict.copy_fail;
      setTimeout(() => {
        btn.textContent = I18N[currentLang][labelKey];
      }, 1600);
    });
  });

  /* Scroll Reveal via IntersectionObserver (No scroll event listeners) */
  const revealEls = Array.from(document.querySelectorAll(".reveal"));
  if ("IntersectionObserver" in window && !reducedMotionQuery.matches) {
    const observer = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add("is-visible");
            observer.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.14, rootMargin: "0px 0px -32px 0px" }
    );
    revealEls.forEach((el) => observer.observe(el));
  } else {
    revealEls.forEach((el) => el.classList.add("is-visible"));
  }
})();
