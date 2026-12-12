import SwiftUI
import TaipoIME
import TaipoIOSShared
import UIKit

/// Spec 051 Behavior 6: the segment-tap correction panel. It replaces the whole keyboard at the
/// exact `GboardKeyboardMetrics.height` (270 pt), so the host app never moves (ΔY = 0).
/// 20 (cue) + 44 (segment strip) + 0.5 (divider) + replacements + 52 (action bar) = 270 pt.
struct SegmentEditPanel: View {
    @ObservedObject var model: KeyboardModel
    let palette: GboardPalette

    private static let cueHeight: CGFloat = 20
    private static let segmentStripHeight: CGFloat = 44
    private static let replacementRowHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            cue

            // Spec 051 Behavior 11: tap a segment, or drag across the strip to scrub through them.
            ReliableChipStrip(
                items: model.segmentChips.enumerated().map { index, text in
                    ChipItem(text: text, style: index == model.selectedSegmentIndex ? .accent : .normal,
                             accessibilityID: "segment-\(index)")
                },
                fontSize: 19,
                colors: palette.chipColors,
                onScrub: { index, text in model.scrubSegment(snapshotIndex: index, text: text) },
                revealIndex: model.selectedSegmentIndex,
                onTap: { index, text in model.selectSegment(snapshotIndex: index, text: text) }
            )
            .frame(height: Self.segmentStripHeight)
            .padding(.horizontal, 6)
            .accessibilityIdentifier("segmentStrip")

            Divider().opacity(0.5)

            Group {
                if model.replacementChips.isEmpty {
                    Text("沒有其他候選")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("segmentNoReplacements")
                } else {
                    ReliableChipStrip(
                        items: model.replacementChips.enumerated().map { index, text in
                            ChipItem(text: text, style: .normal, accessibilityID: "replacement-\(index)")
                        },
                        layout: .flow(rowHeight: Self.replacementRowHeight),
                        fontSize: 19,
                        colors: palette.chipColors,
                        onTap: { index, text in model.applySegmentReplacement(snapshotIndex: index, text: text) }
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            SegmentEditActionBar(
                colors: SegmentEditActionBar.Colors(
                    normalBackground: palette.functionalKey,
                    normalForeground: .primary,
                    prominentBackground: palette.returnKey,
                    prominentForeground: palette.returnKeyForeground
                ),
                canDelete: !model.segmentChips.isEmpty,
                onCancel: { model.cancelSegmentEdit() },
                onDelete: { model.deleteSelectedSegment() },
                onCommit: { model.commitSegmentEdit() }
            )
        }
        .frame(height: GboardKeyboardMetrics.height)
    }

    /// One compact line: how to pick a segment, then the live edited sentence (head-truncated so
    /// the end the user is fixing stays visible).
    private var cue: some View {
        HStack(spacing: 8) {
            Text("左右滑動或點選要改的詞")
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            Spacer(minLength: 4)
            Text(model.segmentEditText)
                .foregroundStyle(palette.accentForeground)
                .truncationMode(.head)
                .accessibilityIdentifier("segmentEditSentence")
        }
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: Self.cueHeight)
    }
}
