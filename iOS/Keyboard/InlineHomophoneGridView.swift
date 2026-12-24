import SwiftUI
import TaipoIME
import TaipoIOSShared

/// Spec 057 Behavior 8: the full, scrollable homophone grid for the selected grain (every
/// homophone, no 24-cell cap) and the bottom action bar (Spec 061 PK3). It fills the 230 pt key area under the
/// 40 pt top rail (182 pt grid + 48 pt bar), so nothing above it moves.
/// Spec 068: with near readings a 56 pt column of them stands on the left over the full height. This view only lays
/// out what `InlineDraftCoordinator` publishes (`readings`, `selectedReadingKeys`, `grid`) and reports taps and presses.
/// Spec 069, with 「分段上字」 on: pages of phrases and characters instead of the scrolling grid, and a 48 pt column of
/// tools on the right instead of the bottom bar.
struct InlineHomophoneGridView: View {
    @ObservedObject var coordinator: InlineDraftCoordinator
    let colorScheme: ColorScheme

    static let cellHeight: CGFloat = 44
    static let barHeight: CGFloat = 48
    static let cellSpacing: CGFloat = 6
    /// Left and right of the cells, each.
    static let gridPadding: CGFloat = 10

    private var palette: DraftRailPalette { DraftRailPalette(colorScheme: colorScheme) }
    private var isEnglish: Bool { coordinator.selectedGrain?.isEnglish ?? false }
    private var hasReadings: Bool { !coordinator.readings.isEmpty }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: Self.cellSpacing), count: Self.columnCount(isEnglish: isEnglish, hasReadings: hasReadings))
    }

    /// With near readings an English or number grain offers mostly single characters too.
    static func columnCount(isEnglish: Bool, hasReadings: Bool) -> Int {
        hasReadings ? (isEnglish ? 5 : 6) : (isEnglish ? 3 : 7)
    }

    var body: some View {
        HStack(spacing: 0) {
            if hasReadings { readingColumn }
            if coordinator.picker.target != nil {
                pickPage
                toolColumn
            } else {
                gridAndBar
            }
        }
        .frame(height: GboardKeyboardMetrics.keyAreaHeight)
    }

    /// Spec 068 NR13: five rows fill the height; a sixth scrolls. The highlighted one has a bar, a tint and a heavier
    /// weight, so it does not depend on the color alone.
    private var readingColumn: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                let epoch = coordinator.gridEpoch
                ForEach(Array(coordinator.readings.enumerated()), id: \.element.keys) { index, reading in
                    let isSelected = reading.keys == coordinator.selectedReadingKeys
                    Button { coordinator.pickReading(reading, epoch: epoch) } label: {
                        Text(reading.zhuyin)
                            .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 5)
                            .frame(width: Self.readingSize.width, height: Self.readingSize.height)
                            .background(isSelected ? palette.slotBackground : .clear)
                            .overlay(alignment: .leading) {
                                if isSelected { Rectangle().fill(palette.slotBorder).frame(width: 4) }
                            }
                            .overlay(alignment: .bottom) { Rectangle().fill(palette.panelDivider).frame(height: 1) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(GridCellStyle { coordinator.cellPressChanged($0, on: .reading(keys: reading.keys), epoch: epoch) })
                    .accessibilityLabel(Self.readingLabel(reading.zhuyin))
                    .accessibilityHint(isSelected ? "" : Self.readingHint)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("nearReading-\(index)")
                }
            }
        }
        .frame(width: Self.readingSize.width)
        .background(Color.clear)
        .overlay(alignment: .trailing) { Rectangle().fill(palette.panelDivider).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("相近讀音")
        .accessibilityIdentifier("nearReadings")
    }

    static let readingSize = CGSize(width: 56, height: GboardKeyboardMetrics.keyAreaHeight / 5)
    static func readingLabel(_ zhuyin: String) -> String { "讀音 \(zhuyin)" }
    static let readingHint = "換成這個讀音的字"

    // MARK: Spec 069

    static let toolSize = CGSize(width: 48, height: GboardKeyboardMetrics.keyAreaHeight / CGFloat(Tool.allCases.count))
    /// SH4: four rows and the gaps around them fill the key area.
    static let pickRowHeight: CGFloat = 50

    /// The width of a cell of `columns` columns when the page is `room` wide.
    static func pickCellWidth(columns: Int, in room: CGFloat) -> CGFloat {
        let all = CGFloat(SegmentPickGrid().columns)
        let one = (room - 2 * cellSpacing - (all - 1) * cellSpacing) / all
        return max(0, CGFloat(columns) * one + CGFloat(columns - 1) * cellSpacing)
    }

    private var pickPage: some View {
        GeometryReader { geometry in
            let epoch = coordinator.gridEpoch
            VStack(alignment: .leading, spacing: Self.cellSpacing) {
                ForEach(coordinator.rows, id: \.first) { row in
                    HStack(spacing: Self.cellSpacing) {
                        ForEach(row, id: \.self) { candidate in
                            pickCell(candidate, epoch: epoch)
                                .frame(width: Self.pickCellWidth(columns: coordinator.picker.grid.width(of: candidate.text), in: geometry.size.width))
                        }
                    }
                }
            }
            .padding(Self.cellSpacing)
        }
        .background(Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pickPage")
    }

    private func pickCell(_ candidate: InlineDraftCoordinator.GridCandidate, epoch: Int) -> some View {
        Button { coordinator.pick(candidate.text, on: .cell(candidate.index), epoch: epoch) } label: {
            Text(candidate.text)
                .font(.system(size: candidate.text.allSatisfy(\.isASCII) ? 15 : 18, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(palette.text)
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, minHeight: Self.pickRowHeight, maxHeight: Self.pickRowHeight)
                .background(palette.cellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(GridCellStyle { coordinator.cellPressChanged($0, on: .cell(candidate.index), epoch: epoch) })
        .accessibilityLabel(candidate.text)
        .accessibilityIdentifier("gridCandidate-\(candidate.index)")
    }

    /// The tools on the right, from the top.
    enum Tool: CaseIterable {
        case collapse, previousPage, nextPage, stepBack, onlyCharacters

        var label: String {
            switch self {
            case .collapse: "收合選字，保留已改的字"
            case .previousPage: "上一頁"
            case .nextPage: "下一頁"
            case .stepBack: "刪除，退回上一步"
            case .onlyCharacters: "只看單字"
            }
        }

        var id: String {
            switch self {
            case .collapse: "gridCollapse"
            case .previousPage: "gridPreviousPage"
            case .nextPage: "gridNextPage"
            case .stepBack: "gridDelete"
            case .onlyCharacters: "gridOnlyCharacters"
            }
        }

        /// Nil: the text 「單字」.
        var symbol: String? {
            switch self {
            case .collapse: "keyboard.chevron.compact.down"
            case .previousPage: "chevron.up"
            case .nextPage: "chevron.down"
            case .stepBack: "delete.left"
            case .onlyCharacters: nil
            }
        }
    }

    private var toolColumn: some View {
        VStack(spacing: 0) {
            ForEach(Tool.allCases, id: \.self) { tool in
                let isOn = tool == .onlyCharacters && coordinator.picker.showsOnlyCharacters
                Button { use(tool) } label: {
                    Group {
                        if let symbol = tool.symbol {
                            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                        } else {
                            Text("單字").font(.system(size: 14, weight: isOn ? .bold : .medium))
                        }
                    }
                    .foregroundStyle(palette.iconForeground)
                    .opacity(canUse(tool) ? 1 : 0.35)
                    .frame(width: Self.toolSize.width, height: Self.toolSize.height)
                    .background(isOn ? palette.slotBackground : .clear)
                    .overlay(alignment: .trailing) {
                        if isOn { Rectangle().fill(palette.slotBorder).frame(width: 4) }
                    }
                    .overlay(alignment: .bottom) { Rectangle().fill(palette.panelDivider).frame(height: 1) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(GridCellStyle())
                .disabled(!canUse(tool))
                .accessibilityLabel(tool.label)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier(tool.id)
            }
        }
        .frame(width: Self.toolSize.width)
        .background(Color.clear)
        .overlay(alignment: .leading) { Rectangle().fill(palette.panelDivider).frame(width: 1) }
    }

    private func canUse(_ tool: Tool) -> Bool {
        switch tool {
        case .previousPage: coordinator.picker.pageIndex > 0
        case .nextPage: coordinator.picker.pageIndex + 1 < coordinator.picker.pageCount
        case .collapse, .stepBack, .onlyCharacters: true
        }
    }

    private func use(_ tool: Tool) {
        switch tool {
        case .collapse: coordinator.showSentenceCandidates()
        case .previousPage: coordinator.turnPage(by: -1)
        case .nextPage: coordinator.turnPage(by: 1)
        case .stepBack: coordinator.deleteSelected()
        case .onlyCharacters: coordinator.showOnlyCharacters(!coordinator.picker.showsOnlyCharacters)
        }
    }

    // MARK: The grid with the trial off

    private var gridAndBar: some View {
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
                        LazyVGrid(columns: columns, spacing: Self.cellSpacing) {
                            let epoch = coordinator.gridEpoch
                            ForEach(coordinator.grid, id: \.self) { candidate in
                                Button { coordinator.pick(candidate.text, on: .cell(candidate.index), epoch: epoch) } label: {
                                    Text(candidate.text)
                                        .font(.system(size: candidate.text.allSatisfy(\.isASCII) ? 15 : 19, weight: .medium))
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
                                .buttonStyle(GridCellStyle { coordinator.cellPressChanged($0, on: .cell(candidate.index), epoch: epoch) })
                                .accessibilityLabel(candidate.text)
                                .accessibilityIdentifier("gridCandidate-\(candidate.index)")
                            }
                        }
                        .padding(.horizontal, Self.gridPadding)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    }
                    .accessibilityIdentifier("homophoneGrid")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.clear)

            iconBar
        }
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
        .background(Color.clear)
        .overlay(alignment: .top) { Rectangle().fill(palette.panelDivider).frame(height: 1) }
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
            // A cell that goes away under the finger reports no release.
            .onDisappear { if configuration.isPressed { onPress(false) } }
    }
}
