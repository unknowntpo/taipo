// Spec 062: the Swift side of the Rust core. The generated UniFFI bindings live in
// Generated/taipo_core_ffi.swift (scripts/build-taipo-core-xcframework.sh, gitignored).
//
// The iOS CI overlay (scripts/ci-ios-sim/project.yml) builds this folder without the bindings and without the
// xcframework. Then `canImport(taipo_core_ffiFFI)` is false, `isLinked` is false, and everything here falls back
// to Swift, so a job without Rust still builds the keyboard and the app.
import Foundation
import TaipoCore

public enum TaipoRustCoreInfo {
    /// The Rust static library is linked into this build.
    public static var isLinked: Bool {
        #if canImport(taipo_core_ffiFFI)
        return true
        #else
        return false
        #endif
    }

    /// Version of the Rust crate the bindings were generated from; `nil` when it is not linked.
    public static var rustVersion: String? {
        #if canImport(taipo_core_ffiFFI)
        return taipoCoreFfiVersion()
        #else
        return nil
        #endif
    }
}

extension PersonalMemoryProvider {
    /// `TaipoUserDict` while `isEnabled` returns true, `UserDictionary` otherwise. Without the Rust library it is
    /// always `UserDictionary`.
    public static func rust(isEnabled: @escaping () -> Bool, isSecureInput: @escaping () -> Bool) -> PersonalMemoryProvider {
        #if canImport(taipo_core_ffiFFI)
        return PersonalMemoryProvider(isRustEnabled: isEnabled, isSecureInput: isSecureInput) { url, now in
            try RustPersonalMemoryStore(url: url, now: now)
        }
        #else
        return .swift
        #endif
    }
}
