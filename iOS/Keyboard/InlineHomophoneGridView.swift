import SwiftUI
import TaipoIME
import TaipoIOSShared

/// Spec 057 Behavior 8: the full, scrollable homophone grid for the selected grain (every
/// homophone, no 24-cell cap) and the bottom action bar (Spec 061 PK3). It fills the 230 pt key area under the
/// 40 pt top rail (182 pt grid + 48 pt bar), so nothing above it moves.
struct InlineHomophoneGridView: View {
    @ObservedObject var coordinator: InlineDraftCoordinator
    let colorScheme: ColorScheme

    static let cellHeight: CGFloat = 44
    static let barHeight: CGFloat = 48

    private var palette: DraftRailPalette { DraftRailPalette(colorScheme: colorScheme) }
    private var isEnglish: Bool { coordinator.selectedGrain?.isEnglish ?? false }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: isEnglish ? 3 : 7)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if coordinator.grid.isEmpty {
                    // Spec 061 PK4: no dead retype button; the way out is the host field.
                    Text(Self.emptyHint)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("gridEmpty")
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVGrid(columns: columns, spacing: 6) {
                            let epoch = coordinator.gridEpoch
                            ForEach(coordinator.grid, id: \.self) { candidate in
                                Button { coordinator.pick(candidate.text, epoch: epoch) } label: {
                                    Text(candidate.text)
                                        .font(.system(size: isEnglish ? 15 : 19, weight: .medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.6)
                                        .foregroundStyle(palette.text)
                                        .frame(maxWidth: .infinity, minHeight: Self.cellHeight, maxHeight: Self.cellHeight)
                                        .background(palette.cellBackground,
                                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(palette.border, lineWidth: 1))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(GridCellStyle(onPress: coordinator.cellPressChanged))
                                .accessibilityLabel(candidate.text)
                                .accessibilityIdentifier("gridCandidate-\(candidate.index)")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    }
                    .accessibilityIdentifier("homophoneGrid")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.gridBackground)

            iconBar
        }
        .frame(height: GboardKeyboardMetrics.keyAreaHeight)
    }

    static let emptyHint = "沒有其他同音字。先按「確認」上字，再滑空白鍵修正"

    /// Spec 061 PK3 (UI/UX 設計師's delete-and-undo specimen): the thumb zone in the middle of
    /// the bar stays empty. `chevron.down` (collapse, keep the edits) and a muted, borderless
    /// `delete.left` sit on the right, `delete.left` on the very edge, `deleteGap` apart.
    private var iconBar: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button { coordinator.collapse() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.iconForeground)
                    .frame(width: Self.collapseWidth, height: 36)
                    .background(palette.iconBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    .frame(height: Self.barHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(GridCellStyle())
            .accessibilityLabel("收合回鍵盤，保留已改的字")
            .accessibilityIdentifier("gridCollapse")
            Spacer().frame(width: Self.deleteGap)
            Button { coordinator.deleteSelected() } label: {
                Image(systemName: "delete.left")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(palette.mutedIcon)
                    .frame(width: Self.deleteWidth, height: Self.barHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(GridCellStyle())
            .accessibilityLabel("刪除這一格")
            .accessibilityIdentifier("gridDelete")
        }
        .padding(.trailing, 4)
        .frame(height: Self.barHeight)
        .background(palette.railBackground)
        .overlay(alignment: .top) { Rectangle().fill(palette.divider).frame(height: 1) }
    }

    /// Spec 061 PK3 hit areas (≥ 24 pt, WCAG 2.5.8; the target is the 44 pt guideline).
    static let collapseWidth: CGFloat = 56
    static let deleteWidth: CGFloat = 48
    static let deleteGap: CGFloat = 24
}

private struct GridCellStyle: ButtonStyle {
    var onPress: (Bool) -> Void = { _ in }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, isPressed in onPress(isPressed) }
    }
}
