// Spec 050 Behavior 7: release smoke test. Starts the given TaipoKey2TextHelper on the given model
// folder through the IME's own client and converts one known sentence.
// usage: taipo-key2text-smoke <TaipoKey2TextHelper> <model dir>
import Foundation
import TaipoIME

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: taipo-key2text-smoke <helper> <model dir>\n".utf8))
    exit(2)
}
let keys = "u b06d83y94"
let expected = "依然卡在"
let client = Key2TextHelperClient(configuration: .init(executableURL: URL(fileURLWithPath: args[1]),
                                                       modelDirectory: URL(fileURLWithPath: args[2], isDirectory: true)))
defer { client.shutdown() }
// The first request includes the model load (Configuration.firstTimeout = 15 s).
switch client.convertSync(keys, maxCandidates: 1, timeout: 20) {
case let .success(result):
    print("key2text smoke: \(keys) -> \(result.text) (\(String(format: "%.1f", result.helperMs)) ms)")
    exit(result.text == expected ? 0 : 1)
case let .failure(error):
    print("key2text smoke: failed \(error)")
    exit(1)
}
