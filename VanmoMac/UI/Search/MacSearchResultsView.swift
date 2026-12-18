import SwiftUI
import SwiftData
import VanmoCore

struct MacSearchResultsView: View {
    @EnvironmentObject private var appState: MacAppState
    @EnvironmentObject private var searchViewModel: MacSearchViewModel
    @Environment(\.macTheme) private var theme

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MacCatAmbientHalo()
                .offset(x: -70, y: -30)

            Group {
                if searchViewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emptySearchState
                } else if searchViewModel.isSearching && searchViewModel.sections.isEmpty {
                    loadingState
                } else if searchViewModel.sections.isEmpty {
                    noResultsState
                } else {
                    resultsList
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.appBackground)
    }

    private var emptySearchState: some View {
        VStack(spacing: 14) {
            Image("MacSearchCat")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 48)
                .foregroundStyle(theme.accentAmber.opacity(0.75))
            Text(L10n.tr("搜索你的媒体库"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.primaryText)
            Text(L10n.tr("使用左侧搜索栏或按下 ⌘F 开始搜索本地与远程媒体"))
                .font(.system(size: 13))
                .foregroundStyle(theme.secondaryText)

            if !searchViewModel.recentSearches.isEmpty {
                recentSearchesBlock
                    .padding(.top, 10)
            }
        }
        .padding(.horizontal, MacDesignTokens.Layout.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recentSearchesBlock: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(L10n.tr("最近搜索"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.tertiaryText)

                Button {
                    searchViewModel.clearRecentSearches()
                } label: {
                    Text(L10n.tr("清除"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.accentAmber)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("清除"))
            }

            MacCenteredFlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(searchViewModel.recentSearches, id: \.self) { query in
                    MacRecentSearchPill(
                        query: query,
                        onSelect: {
                            searchViewModel.searchText = query
                            searchViewModel.recordRecentSearch(query)
                            searchViewModel.search()
                        },
                        onRemove: {
                            searchViewModel.removeRecentSearch(query)
                        }
                    )
                }
            }
            .frame(maxWidth: 520)
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(L10n.tr("搜索中..."))
                .font(.subheadline)
                .foregroundStyle(theme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noResultsState: some View {
        VStack(spacing: 12) {
            Image("MacCatFolderCurious")
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 56)
            Text(L10n.tr("未找到「%@」相关结果", searchViewModel.searchText))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.primaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 8) {
                    Text(L10n.tr("搜索结果"))
                        .font(MacDesignTokens.Typography.headerTitle)
                        .foregroundStyle(theme.primaryText)

                    Text(searchSummary)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(theme.surfacePill, in: Capsule())

                    if searchViewModel.isSearching {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(L10n.tr("搜索中..."))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.secondaryText)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(theme.surfacePill, in: Capsule())
                    }
                }

                ForEach(searchViewModel.sections) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        MacCatSectionHeaderRow(
                            title: section.title,
                            badgeText: section.subtitle.map { "\($0) · \(section.items.count)" } ?? "\(section.items.count)",
                            showsStretchingCat: false
                        )

                        ForEach(section.items) { result in
                            Button {
                                searchViewModel.recordRecentSearch(searchViewModel.searchText)
                                appState.openDetail(result.item)
                            } label: {
                                MacSearchResultRow(item: result.item, isRemoteResult: result.isRemoteResult)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, MacDesignTokens.Layout.contentPadding)
            .padding(.top, 22)
            .padding(.bottom, 32)
        }
    }

    private var searchSummary: String {
        let count = searchViewModel.results.count
        let sourceCount = searchViewModel.searchedSourceCount
        return L10n.tr("%d 个结果 · 覆盖 %d 个来源", count, sourceCount)
    }
}

private struct MacSearchResultRow: View {
    @Environment(\.macTheme) private var theme

    let item: MediaItem
    let isRemoteResult: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 14) {
            MacRemoteImage(url: item.posterURL)
                .frame(width: 52, height: 78)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.strokeGlass, lineWidth: 0.75)
                }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayTitle)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if let year = item.year {
                        Text(String(year))
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.secondaryText)
                    }
                    Text(item.mediaType.displayName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.accentAmber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(theme.amberTintFill, in: Capsule())
                }
            }

            Spacer(minLength: 0)

            if isRemoteResult {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.accentAmber)
                    .help(L10n.tr("远程实时结果"))
            }
        }
        .padding(12)
        .macCatGlassCard(theme: theme, cornerRadius: 14, isHighlighted: isHovered)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.15), value: isHovered)
    }
}

private struct MacRecentSearchPill: View {
    @Environment(\.macTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let query: String
    let onSelect: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(MacDesignTokens.glowAmber)
                        .frame(width: 4.5, height: 4.5)

                    Text(query)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isHovered ? theme.accentAmber : theme.primaryText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(query)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(theme.tertiaryText)
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(L10n.tr("移除")) \(query)")
            .help(L10n.tr("移除"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 30)
        .background(isHovered ? theme.amberTintFill : theme.surfaceGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(isHovered ? theme.strokeAmber : theme.strokeGlass, lineWidth: 0.85)
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isHovered)
    }
}

private struct MacCenteredFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 520
        let rows = arrangeRows(maxWidth: maxWidth, subviews: subviews)
        let totalHeight = rows.reduce(CGFloat(0)) { sum, row in
            sum + row.height
        } + CGFloat(max(rows.count - 1, 0)) * lineSpacing
        let maxRowWidth = rows.map(\.width).max() ?? 0
        return CGSize(width: min(maxWidth, maxRowWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrangeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            for entry in row.items {
                entry.subview.place(
                    at: CGPoint(x: x, y: y + (row.height - entry.size.height) / 2),
                    proposal: ProposedViewSize(entry.size)
                )
                x += entry.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var items: [(subview: LayoutSubview, size: CGSize)]
        var width: CGFloat
        var height: CGFloat
    }

    private func arrangeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var currentItems: [(subview: LayoutSubview, size: CGSize)] = []
        var currentWidth: CGFloat = 0
        var currentHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let neededWidth = currentItems.isEmpty ? size.width : currentWidth + spacing + size.width
            if !currentItems.isEmpty, neededWidth > maxWidth {
                rows.append(Row(items: currentItems, width: currentWidth, height: currentHeight))
                currentItems = [(subview, size)]
                currentWidth = size.width
                currentHeight = size.height
            } else {
                currentItems.append((subview, size))
                currentWidth = neededWidth
                currentHeight = max(currentHeight, size.height)
            }
        }
        if !currentItems.isEmpty {
            rows.append(Row(items: currentItems, width: currentWidth, height: currentHeight))
        }
        return rows
    }
}

#Preview {
    MacSearchResultsView()
        .environmentObject(MacAppState())
        .environmentObject(MacSearchViewModel())
        .macTheme(.dark)
        .frame(width: 900, height: 600)
}
