import Foundation

/// Spec 043 Behavior 5: the model folder. Replacing its five files upgrades the model; the helper
/// reads them when it starts, so the new files take effect at the next helper start.
public enum Key2TextModelFiles {
    public static let folderName = "key2text-int4"
    public static let encoder = "KeyEncoder.mlmodelc"
    public static let decoder = "SharedDecoderStep.mlmodelc"
    /// Optional Spec 046 static batch=4 decoder; auto-detected when present, falling back to `decoder`.
    public static let decoderB4 = "SharedDecoderStepB4.mlmodelc"
    public static let config = "coreml_config.json"
    public static let keyTokenizer = "key_tokenizer.json"
    public static let outputTokenizer = "output_tokenizer.json"
    public static let all = [encoder, decoder, config, keyTokenizer, outputTokenizer]

    /// `~/Library/Application Support/Taipo/models/key2text-int4`.
    public static func defaultDirectory(home: URL? = nil) -> URL {
        let base: URL
        if let home {
            base = home
        } else {
            #if os(macOS)
            base = FileManager.default.homeDirectoryForCurrentUser
            #else
            base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            #endif
        }
        return base.appendingPathComponent("Library/Application Support/Taipo/models", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// The names of the files missing from `directory`, in `all` order.
    public static func missing(in directory: URL) -> [String] {
        all.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }
}
