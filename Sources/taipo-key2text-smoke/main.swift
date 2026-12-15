// Spec 050 Behavior 7: release smoke test. Starts the given TaipoKey2TextHelper on the given model
// folder through the IME's own client, with the IME's default `--domain mac` (Key2Text v4.2), and
// converts known inputs. Fails when the model has no `mac` token (an older model than v4.2) or when
// any conversion differs.
// usage: taipo-key2text-smoke <TaipoKey2TextHelper> <model dir>
import Foundation
import TaipoIME
import TaipoKey2Text

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: taipo-key2text-smoke <helper> <model dir>\n".utf8))
    exit(2)
}
let modelDir = URL(fileURLWithPath: args[2], isDirectory: true)
let configuration = Key2TextHelperClient.Configuration(executableURL: URL(fileURLWithPath: args[1]),
                                                       modelDirectory: modelDir)
guard configuration.domainPrefix == .mac else {
    print("key2text smoke: the IME default domain is \(configuration.domainPrefix.rawValue), expected mac")
    exit(1)
}
guard let tokenizer = try? KeyTokenizer.load(modelDir.appendingPathComponent("key_tokenizer.json")),
      tokenizer.domainID(for: .mac) != nil else {
    print("key2text smoke: key_tokenizer.json has no mac id (not a Key2Text v4.2 model)")
    exit(1)
}
print("key2text smoke: helper args \(configuration.helperArguments.dropFirst().joined(separator: " "))")

// v4.0 turned the first into 依然卡在 too, but the English and number cases only pass on v4.2
// (v4.0: youtube -> y outube, 6.3 -> 走, npm -> 身宇).
let cases: [(keys: String, expected: String)] = [
    ("u b06d83y94", "依然卡在"),
    ("youtube", "youtube"),
    ("6.3", "6.3"),
    ("npm", "npm"),
]
let client = Key2TextHelperClient(configuration: configuration)
defer { client.shutdown() }
var failed = false
for (index, item) in cases.enumerated() {
    // The first request includes the model load (Configuration.firstTimeout = 15 s).
    switch client.convertSync(item.keys, maxCandidates: 1, timeout: index == 0 ? 20 : 5) {
    case let .success(result):
        let ok = result.text == item.expected
        if !ok { failed = true }
        print("key2text smoke: \(item.keys) -> \(result.text) (\(String(format: "%.1f", result.helperMs)) ms)\(ok ? "" : " expected \(item.expected)")")
    case let .failure(error):
        print("key2text smoke: \(item.keys) failed \(error)")
        failed = true
    }
}
exit(failed ? 1 : 0)
