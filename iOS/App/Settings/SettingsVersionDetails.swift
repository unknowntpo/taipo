import Foundation

struct SettingsVersionDetails {
    let version: String
    let updateDate: String?
    let build: String?

    init(info: [String: Any]) {
        func value(_ key: String) -> String? {
            guard let text = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }

        let rawVersion = value("CFBundleShortVersionString") ?? "0"
        let parts = rawVersion.split(separator: ".", omittingEmptySubsequences: false)
        let hasTwoNumericParts = parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }
        version = hasTwoNumericParts ? rawVersion + ".0" : rawVersion
        updateDate = value("TaipoBuildDate").flatMap { $0.contains("$(") ? nil : $0 }
        build = value("CFBundleVersion")
    }

    func copyBuild(write: (String) -> Void) {
        if let build { write(build) }
    }
}
