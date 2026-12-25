import SwiftUI
import UIKit

struct SettingsVersionRow: View {
    let details: SettingsVersionDetails
    @State private var showsBuild = false
    @ScaledMetric(relativeTo: .body) private var iconWidth = 28
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let build = details.build {
            Button {
                showsBuild = true
            } label: {
                label
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("settings.version.show-build"))
            .alert("settings.version.build", isPresented: $showsBuild) {
                Button("settings.version.copy-build") { details.copyBuild { UIPasteboard.general.string = $0 } }
                Button("settings.version.close", role: .cancel) {}
            } message: {
                Text(build)
            }
        } else {
            label
        }
    }

    private var label: some View {
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        let layout = isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        return HStack(spacing: 12) {
            Image(systemName: "info.circle")
                .foregroundStyle(.settingsAccent)
                .frame(width: iconWidth)
                .accessibilityHidden(true)
            layout {
                Text("settings.version.title")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(Color.primary)
                VStack(alignment: isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    Text(details.version)
                        .foregroundStyle(Color.primary)
                    if let date = details.updateDate {
                        Text("settings.version.updated \(date)")
                            .font(.caption)
                            .foregroundStyle(.settingsSecondaryText)
                    }
                }
                .multilineTextAlignment(isAccessibilitySize ? .leading : .trailing)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
