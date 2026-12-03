import Foundation
import TaipoIME

// Spec 044 Behavior 8, 9: reads the typing traces under Application Support.
//   taipo-trace summary [--dir <path>]   numbers only
//   taipo-trace flagged [--dir <path>]   the sentences the user marked, with their content
//   taipo-trace path

let parsed: TypingTraceCLIArgs
switch TypingTraceCLIArgs.parse(Array(CommandLine.arguments.dropFirst())) {
case let .success(value):
    parsed = value
case let .failure(error):
    FileHandle.standardError.write(Data((error.message + "\n").utf8))
    exit(2)
}
let directory = parsed.directory

switch parsed.command {
case .summary:
    print("files \(TypingTraceReader.files(in: directory).count)")
    for line in TypingTraceSummary(TypingTraceReader.records(in: directory)).lines { print(line) }
case .flagged:
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func show(_ label: String, _ record: TypingTraceRecord?) {
        guard let record, let data = try? encoder.encode(record) else { return print("\(label) -") }
        print("\(label) \(String(decoding: data, as: UTF8.self))")
    }
    let flagged = TypingTraceReader.flagged(TypingTraceReader.records(in: directory))
    print("flags \(flagged.count)")
    for (index, item) in flagged.enumerated() {
        print("--- flag \(index + 1)")
        show("last_commit", item.commit)
        show("at_flag", item.flag)
    }
case .path:
    print(directory.path)
}
