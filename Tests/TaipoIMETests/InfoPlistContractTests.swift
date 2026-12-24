import CoreFoundation
import Foundation
import Testing

/// Contract checks for the macOS InputMethodKit / HIToolbox metadata in `Packaging/Info.plist`.
/// Guards against regressions in Caps Lock language switching, menu-bar icon rendering, and IMK wiring.
@Suite struct InfoPlistContractTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let modeID = "com.unknowntpo.inputmethod.Taipo.zhuyin"

    private func loadIMEInfoPlist() throws -> NSDictionary {
        let url = Self.repoRoot.appendingPathComponent("Packaging/Info.plist")
        let data = try Data(contentsOf: url)
        return try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary
        )
    }

    private func loadPrimaryInputMode(from plist: NSDictionary) throws -> NSDictionary {
        let component = try #require(plist["ComponentInputModeDict"] as? NSDictionary)
        let modes = try #require(component["tsInputModeListKey"] as? NSDictionary)
        return try #require(modes[Self.modeID] as? NSDictionary)
    }

    /// Requires an XML `<true/>` or `<false/>` (`CFBoolean`), rejecting numeric `<integer>` / `<real>`
    /// and `<string>` values that Foundation's `NSNumber` bridging would coerce via `as? Bool`.
    private func strictBool(_ key: String, in plist: NSDictionary) throws -> Bool {
        let raw: Any = try #require(plist[key], "Missing plist key: \(key)")
        let ref = raw as AnyObject
        try #require(
            CFGetTypeID(ref) == CFBooleanGetTypeID(),
            "Expected CFBoolean (<true/>/<false/>) for \(key), got CFTypeID \(CFGetTypeID(ref))"
        )
        return try #require(raw as? Bool)
    }

    @Test("IME character repertoire excludes Latn so HIToolbox treats the input method as non-ASCII for Caps Lock switching")
    func characterRepertoireExcludesLatn() throws {
        let plist = try loadIMEInfoPlist()
        let topRepertoire = try #require(plist["tsInputMethodCharacterRepertoireKey"] as? [String])
        #expect(topRepertoire == ["Hant"])
        #expect(!topRepertoire.contains("Latn"))

        let mode = try loadPrimaryInputMode(from: plist)
        let modeRepertoire = try #require(mode["tsInputModeCharacterRepertoireKey"] as? [String])
        #expect(modeRepertoire == ["Hant"])
        #expect(!modeRepertoire.contains("Latn"))
    }

    @Test("IME declares Caps Lock language switch capability, color icon template flag, menu label, and localized display name")
    func capsLockAndMenuBarMetadata() throws {
        let plist = try loadIMEInfoPlist()
        #expect(try strictBool("TICapsLockLanguageSwitchCapable", in: plist) == true)
        #expect(try strictBool("TISIconIsTemplate", in: plist) == false)
        #expect(try strictBool("LSHasLocalizedDisplayName", in: plist) == true)
        #expect(plist["TISIconLabels"] == nil)

        let mode = try loadPrimaryInputMode(from: plist)
        let labels = try #require(mode["TISIconLabels"] as? [String: String])
        #expect(labels == ["Primary": "注"])
    }

    @Test("IME preserves LSBackgroundOnly, IMKServer connection wiring, and menu icon asset keys")
    func imkWiringAndIconAssetsPreserved() throws {
        let plist = try loadIMEInfoPlist()
        #expect(try strictBool("LSBackgroundOnly", in: plist) == true)
        #expect(plist["CFBundleIdentifier"] as? String == "com.unknowntpo.inputmethod.Taipo")
        #expect(plist["InputMethodConnectionName"] as? String == "com.unknowntpo.inputmethod.Taipo_Connection")
        #expect(plist["InputMethodServerControllerClass"] as? String == "TaipoInputController")
        #expect(plist["tsInputMethodIconFileKey"] as? String == "taipo.tiff")

        let mode = try loadPrimaryInputMode(from: plist)
        #expect(mode["tsInputModeMenuIconFileKey"] as? String == "taipo.tiff")
        #expect(mode["tsInputModeAlternateMenuIconFileKey"] as? String == "taipo.tiff")
        #expect(mode["tsInputModePaletteIconFileKey"] as? String == "taipo.tiff")
    }
}
