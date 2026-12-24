import Foundation

public enum RustInputSettings {
    public static let spatialPipeline = "TaipoRustSpatialPipeline"
    public static let zhuyinLexicon = "TaipoRustZhuyinLexicon"

    public static func backend<Backend>(
        forKey key: String, in defaults: UserDefaults, developerMode: Bool, isSecureInput: Bool,
        make: () -> Backend?
    ) -> Backend? {
        guard developerMode, defaults.bool(forKey: key) else { return nil }
        return ordinaryInput(isSecureInput: isSecureInput, backend: make)
    }

    public static func ordinaryInput<Backend>(
        isSecureInput: Bool, backend: () -> Backend?
    ) -> Backend? {
        guard !isSecureInput else { return nil }
        return backend()
    }
}
