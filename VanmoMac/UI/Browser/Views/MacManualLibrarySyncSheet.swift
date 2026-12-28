import SwiftUI
import SwiftData
import VanmoCore

struct MacManualLibrarySyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.macTheme) private var theme
    @EnvironmentObject private var connectionsViewModel: MacConnectionsViewModel

    let request: MacManualSyncSessionRequest

    private enum Step {
        case selectContent
        case chooseMode
        case mergeTVShow
    }

    @State private var step: Step = .selectContent
    @State private var service: RemoteFileService?
    @State private var currentPath: String = "/"
    @State private var pathStack: [(path: String, title: String)] = []
    @State private var entries: [RemoteFile] = []
    @State private var isLoadingDirectory = true
    @State private var loadError: String?

    @State private var selectionsByPath: [String: ManualSyncSelectionItem] = [:]
    @State private var selectionOrder: [String] = []
    @State private var existingMetadataPaths: Set<String> = []
    @State private var cachedRecordKeys: Set<String> = []

    @State private var isExpanding = false
    @State private var expandingHint = ""
    @State private var expandedVideos: [ManualSyncVideoEntry] = []
    @State private var isMerging = true
    @State private var showTitleInput = ""
    @State private var isSaving = false
    @State private var actionError: String?

    @State private var positionInputs: [String: String] = [:]
    @State private var cachedDiffSummary: ManualSyncDiffSummary?
    @State private var activeTask: Task<Void, Never>?

    private var connection: SavedConnection { request.connection }

    private var orderedSelections: [ManualSyncSelectionItem] {
        selectionOrder.compactMap { selectionsByPath[$0] }
    }

    private var selectedFolderCount: Int {
        orderedSelections.filter { $0.file.isDirectory }.count
    }

    private var selectedVideoCount: Int {
        orderedSelections.filter { !$0.file.isDirectory }.count
    }

    private var defaultShowTitle: String {
        ManualLibrarySyncService.defaultMergedShowTitle(from: orderedSelections)
    }

    private var selectableFiles: [RemoteFile] {
        entries.filter { $0.isDirectory || $0.isVideo }
    }

    private var allCurrentSelected: Bool {
        let items = selectableFiles
        guard !items.isEmpty else { return false }
        return items.allSatisfy { selectionsByPath[ScanItemPathKey.normalize($0.path)] != nil }
    }

    private var crossFolderCount: Int {
        Set(orderedSelections.map { ScanItemPathKey.normalize($0.parentDirectory) }).count
    }

    private var canAdvanceFromSelection: Bool {
        !orderedSelections.isEmpty && !isExpanding
    }

    private var canCommitMerge: Bool {
        !showTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    private var diffSummary: ManualSyncDiffSummary? {
        cachedDiffSummary
    }

    private func refreshDiffSummary() {
        let trimmed = ManualTVShowKey.normalizedTitle(showTitleInput)
        guard !trimmed.isEmpty else {
            cachedDiffSummary = nil
            return
        }
        cachedDiffSummary = ManualLibrarySyncService.diffSummaryIfExisting(
            connectionId: connection.id,
            showTitle: trimmed,
            orderedVideos: expandedVideos,
            cachedRecordKeys: cachedRecordKeys,
            in: modelContext
        )
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                modalHeader
                Divider().overlay(theme.strokeGlass)

                switch step {
                case .selectContent:
                    selectContentBody
                case .chooseMode:
                    chooseModeBody
                case .mergeTVShow:
                    mergeTVShowBody
                }
            }
            .frame(
                width: step == .chooseMode ? 660 : 900,
                height: step == .chooseMode ? 440 : 650
            )
            .background(theme.surfacePanel)

            if isExpanding || isSaving {
                busyOverlay
            }
        }
        .task {
            currentPath = request.initialPath
            await prepareContextAndLoad()
        }
        .onChange(of: showTitleInput) { _, _ in
            if step == .mergeTVShow {
                refreshDiffSummary()
            }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
            if connection.type != .localFolder, let service {
                Task { await service.disconnect() }
            }
        }
        .alert(L10n.tr("错误"), isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button(L10n.tr("确定"), role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: - Header

    private var modalHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headerStepBadge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.accentAmber)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 2)
                    .background(theme.amberTintFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.strokeAmber, lineWidth: 0.8))

                Text(headerTitle)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(theme.primaryText)

                Text(headerSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
            }

            Spacer()

            if step == .selectContent && request.isFirstSync {
                Button {
                    dismiss()
                } label: {
                    Text(L10n.tr("跳过"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(theme.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(theme.surfacePill, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 18)
    }

    private var headerStepBadge: String {
        switch step {
        case .selectContent:
            return request.isFirstSync ? L10n.tr("步骤 2 / 2 · 首次同步入库") : L10n.tr("同步到媒体库")
        case .chooseMode:
            return L10n.tr("同步到媒体库")
        case .mergeTVShow:
            return L10n.tr("合并为电视剧")
        }
    }

    private var headerTitle: String {
        switch step {
        case .selectContent: return L10n.tr("选择要同步到媒体库的内容")
        case .chooseMode: return L10n.tr("是否合并为电视剧？")
        case .mergeTVShow: return L10n.tr("合并为电视剧")
        }
    }

    private var headerSubtitle: String {
        switch step {
        case .selectContent: return "\(connection.name) · \(L10n.tr("支持跨文件夹多选"))"
        case .chooseMode: return "\(L10n.tr("已选 %d 项", expandedVideos.count)) · \(L10n.tr("%d 文件夹 · %d 影片", selectedFolderCount, selectedVideoCount))"
        case .mergeTVShow: return L10n.tr("共 %d 集 · 仅合并为第 1 季", expandedVideos.count)
        }
    }

    // MARK: - Step 1: Dual-Pane Selector

    private var selectContentBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        if !pathStack.isEmpty {
                            Button {
                                goUpDirectory()
                            } label: {
                                Label(L10n.tr("返回上级"), systemImage: "chevron.left")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(theme.primaryText)
                            }
                            .buttonStyle(.plain)
                        }

                        Text(pathStack.last?.title ?? (currentPath == "/" ? "/" : (currentPath as NSString).lastPathComponent))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)

                        Spacer()

                        if !selectableFiles.isEmpty {
                            Button {
                                toggleSelectAllInCurrentDirectory()
                            } label: {
                                Text(allCurrentSelected ? L10n.tr("取消全选") : L10n.tr("全选当前目录"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(theme.accentAmber)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(theme.amberTintFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    browserList
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider().overlay(theme.strokeGlass)

                selectedCartPane
                    .frame(width: 300)
            }

            Divider().overlay(theme.strokeGlass)

            HStack {
                Text(
                    crossFolderCount >= 2
                        ? "\(L10n.tr("%d 文件夹 · %d 影片", selectedFolderCount, selectedVideoCount)) · \(L10n.tr("支持跨文件夹多选"))"
                        : L10n.tr("支持跨文件夹多选")
                )
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)

                Spacer()

                Button(L10n.tr("取消")) {
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(theme.surfacePill, in: Capsule())

                Button {
                    activeTask?.cancel()
                    activeTask = Task { await expandAndProceedToChoice() }
                } label: {
                    Text(L10n.tr("下一步 · 同步入库"))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(
                            canAdvanceFromSelection
                                ? (theme.isDark ? MacDesignTokens.catSilhouette : Color.white)
                                : theme.secondaryText
                        )
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(
                            canAdvanceFromSelection ? theme.accentAmber : theme.surfaceRowSubtle,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(canAdvanceFromSelection ? Color.clear : theme.strokeGlass, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canAdvanceFromSelection)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
    }

    @ViewBuilder
    private var browserList: some View {
        if isLoadingDirectory {
            VStack(spacing: 10) {
                ProgressView()
                Text(L10n.tr("正在加载目录…"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
                    .foregroundStyle(theme.accentAmber)
                Text(loadError)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                Button(L10n.tr("重试")) {
                    Task { await loadDirectory(path: currentPath) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(theme.isDark ? MacDesignTokens.catSilhouette : Color.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(theme.accentAmber, in: Capsule())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selectableFiles.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 30))
                    .foregroundStyle(theme.tertiaryText)
                Text(L10n.tr("此文件夹暂无可选视频"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                Text(L10n.tr("请返回上级目录选择其他文件夹，或先跳过首次同步入库。"))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(selectableFiles) { file in
                        macSelectableRow(file: file)
                    }
                }
            }
        }
    }

    private func macSelectableRow(file: RemoteFile) -> some View {
        let key = ScanItemPathKey.normalize(file.path)
        let isSelected = selectionsByPath[key] != nil
        let hasMeta = !file.isDirectory && existingMetadataPaths.contains(key)

        return HStack(spacing: 10) {
            Button {
                toggleSelection(for: file)
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? theme.accentAmber : theme.surfacePill)
                        .frame(width: 18, height: 18)
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(isSelected ? theme.accentAmber : theme.strokeGlass, lineWidth: 1)
                        .frame(width: 18, height: 18)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.isDark ? MacDesignTokens.catSilhouette : Color.white)
                    }
                }
            }
            .buttonStyle(.plain)

            Image(systemName: file.isDirectory ? "folder.fill" : "film")
                .font(.system(size: 15))
                .foregroundStyle(file.isDirectory ? theme.accentAmber : theme.secondaryText)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                Text(file.isDirectory ? L10n.tr("点击进入") : ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.secondaryText)
            }

            Spacer(minLength: 4)

            if hasMeta {
                Text(L10n.tr("已有元数据"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.successGreen)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.successGreen.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if file.isDirectory {
                Button {
                    enterDirectory(file)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 26, height: 26)
                        .background(theme.surfacePill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isSelected ? theme.amberTintFill : theme.surfaceGlass,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected ? theme.strokeAmber : theme.strokeGlass, lineWidth: 0.85)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            toggleSelection(for: file)
        }
    }

    private var selectedCartPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("已选清单（%d）", orderedSelections.count))
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                Spacer()
                if !orderedSelections.isEmpty {
                    Button(L10n.tr("清空")) {
                        selectionsByPath.removeAll()
                        selectionOrder.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                }
            }

            if orderedSelections.isEmpty {
                Spacer()
                Text(L10n.tr("选择要同步的内容"))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.tertiaryText)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(orderedSelections) { item in
                            HStack(spacing: 8) {
                                Image(systemName: item.file.isDirectory ? "folder.fill" : "film")
                                    .font(.system(size: 12))
                                    .foregroundStyle(item.file.isDirectory ? theme.accentAmber : theme.secondaryText)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.file.name)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(theme.primaryText)
                                        .lineLimit(1)
                                    Text(item.parentDirectory)
                                        .font(.system(size: 10))
                                        .foregroundStyle(theme.tertiaryText)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    let key = item.id
                                    selectionsByPath.removeValue(forKey: key)
                                    selectionOrder.removeAll { $0 == key }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(theme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(theme.surfaceGlass, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(theme.strokeGlass, lineWidth: 0.75)
                            )
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(theme.sidebarBackground.opacity(0.6))
    }

    // MARK: - Step 2: Choice

    private var chooseModeBody: some View {
        VStack(spacing: 14) {
            VStack(spacing: 14) {
                macChoiceCard(
                    title: L10n.tr("合并为电视剧"),
                    subtitle: L10n.tr("所有选中视频将合并为同一部剧的第 1 季（不支持多季）。下一步可确认剧名并调整剧集顺序。"),
                    icon: "tv",
                    tag: L10n.tr("仅第 1 季"),
                    selected: isMerging
                ) { isMerging = true }

                macChoiceCard(
                    title: L10n.tr("不合并，按目录结构入库"),
                    subtitle: L10n.tr("按目录结构自动识别「剧名/季目录/视频」电视剧，其余视频作为电影入库。已有元数据的同路径影片不重复拉取。"),
                    icon: "film",
                    tag: nil,
                    selected: !isMerging
                ) { isMerging = false }
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)

            Spacer()

            Divider().overlay(theme.strokeGlass)

            HStack {
                if !defaultShowTitle.isEmpty {
                    Text(L10n.tr("默认剧名：%@（下一步可修改）", defaultShowTitle))
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer()
                Button(L10n.tr("返回修改")) {
                    step = .selectContent
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(theme.surfacePill, in: Capsule())

                Button {
                    if isMerging {
                        if showTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            showTitleInput = defaultShowTitle
                        }
                        syncPositionInputs()
                        refreshDiffSummary()
                        step = .mergeTVShow
                    } else {
                        Task { await commitAsMovies() }
                    }
                } label: {
                    Text(isMerging ? L10n.tr("继续配置剧集") : L10n.tr("下一步 · 同步入库"))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(theme.isDark ? MacDesignTokens.catSilhouette : Color.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(theme.accentAmber, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
        }
    }

    private func macChoiceCard(
        title: String,
        subtitle: String,
        icon: String,
        tag: String?,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selected ? theme.amberTintStrong : theme.surfacePill)
                        .frame(width: 42, height: 42)
                    Image(systemName: icon)
                        .font(.system(size: 18))
                        .foregroundStyle(selected ? theme.accentAmber : theme.secondaryText)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundStyle(theme.primaryText)
                        if let tag {
                            Text(tag)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(theme.accentAmber)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(theme.amberTintStrong, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 0)
            }
            .padding(18)
            .background(
                selected ? theme.amberTintFill : theme.surfaceGlass,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected ? theme.strokeAmber : theme.strokeGlass, lineWidth: selected ? 1.4 : 0.9)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 3: Merge & Reorder

    private var mergeTVShowBody: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("电视剧名称"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    TextField(L10n.tr("请输入电视剧名称"), text: $showTitleInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 12)
                        .frame(width: 360, height: 38)
                        .background(theme.appBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(theme.strokeAmber, lineWidth: 1.1)
                        )
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.accentAmber)
                    Text("\(L10n.tr("名称将影响海报、Logo 与背景图等元数据的获取，请仔细核对。"))\n\(L10n.tr("单集不单独查 Wikidata/Fanart，直接使用文件名与视频封面（百度网盘使用缩略图）入库。"))")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.accentAmber)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.amberTintFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(14)
            .background(theme.surfaceGlass, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
            )
            .padding(.horizontal, 26)
            .padding(.top, 16)

            if let diff = diffSummary {
                HStack(spacing: 14) {
                    Text(L10n.tr("二次同步差异摘要"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.primaryText)
                    Text(L10n.tr("+%d 新增", diff.addedCount))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.successGreen)
                    Text(L10n.tr("−%d 移除", diff.removedCount))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.dangerRed)
                    Text(L10n.tr("%d 保留元数据", diff.retainedMetadataCount))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.secondaryText)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.surfacePill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 26)
            }

            List {
                ForEach(Array(expandedVideos.enumerated()), id: \.element.id) { index, entry in
                    HStack(spacing: 12) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.tertiaryText)

                        Text(LocalizedFormat.episodeLabel(index + 1))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(theme.accentAmber)
                            .frame(width: 58, height: 26)
                            .background(theme.amberTintFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(theme.surfacePill)
                                .frame(width: 32, height: 32)
                            Image(systemName: "play.rectangle")
                                .font(.system(size: 14))
                                .foregroundStyle(theme.secondaryText)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.primaryText)
                                .lineLimit(1)
                            Text("\(entry.parentDirectory) · \(ByteCountFormatter.string(fromByteCount: entry.file.size, countStyle: .file))")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 6) {
                            Text(L10n.tr("移至第"))
                                .font(.system(size: 11))
                                .foregroundStyle(theme.secondaryText)
                            TextField(
                                "\(index + 1)",
                                text: Binding(
                                    get: { positionInputs[entry.id] ?? String(index + 1) },
                                    set: { positionInputs[entry.id] = $0 }
                                )
                            )
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                            .frame(width: 42, height: 26)
                            .background(theme.appBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
                            )
                            .onSubmit {
                                applyInlineMove(from: index, entryID: entry.id)
                            }
                            if !L10n.tr("位").isEmpty {
                                Text(L10n.tr("位"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.secondaryText)
                            }
                            Button(L10n.tr("应用")) {
                                applyInlineMove(from: index, entryID: entry.id)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(theme.accentAmber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(theme.amberTintFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(theme.surfaceGlass)
                }
                .onMove { source, destination in
                    expandedVideos.move(fromOffsets: source, toOffset: destination)
                    syncPositionInputs()
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 16)

            Divider().overlay(theme.strokeGlass)

            HStack {
                Text(L10n.tr("共 %d 集 · 仅合并为第 1 季", expandedVideos.count))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                Spacer()
                Button(L10n.tr("上一步")) {
                    step = .chooseMode
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(theme.surfacePill, in: Capsule())

                Button {
                    Task { await commitMergedShow() }
                } label: {
                    Text(L10n.tr("确认合并并入库（第 1 季）"))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(
                            canCommitMerge
                                ? (theme.isDark ? MacDesignTokens.catSilhouette : Color.white)
                                : theme.secondaryText
                        )
                        .padding(.horizontal, 24)
                        .padding(.vertical, 9)
                        .background(
                            canCommitMerge ? theme.accentAmber : theme.surfaceRowSubtle,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(canCommitMerge ? Color.clear : theme.strokeGlass, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canCommitMerge)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
        }
    }

    private var busyOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
            VStack(spacing: 12) {
                ProgressView()
                Text(isSaving ? L10n.tr("正在写入媒体库…") : L10n.tr("正在展开所选文件夹…"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                if !expandingHint.isEmpty && isExpanding {
                    Text((expandingHint as NSString).lastPathComponent)
                        .font(.system(size: 11))
                        .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(MacDesignTokens.Cinema.panelGlass, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    // MARK: - Actions

    private func prepareContextAndLoad() async {
        cachedRecordKeys = await MetadataCache.shared.existingRecordKeys()
        let connectionId = connection.id
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> {
                $0.sourceConnectionId == connectionId && $0.serverId != nil
            }
        )
        let existing = (try? modelContext.fetch(descriptor)) ?? []
        existingMetadataPaths = Set(existing.compactMap { item in
            guard !item.isDeleted,
                  item.isInLibrary,
                  let serverId = item.serverId,
                  LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: cachedRecordKeys) else {
                return nil
            }
            return ScanItemPathKey.normalize(serverId)
        })
        await loadDirectory(path: currentPath)
    }

    private func ensureService() async throws -> RemoteFileService {
        if let service { return service }
        let opened = try await connectionsViewModel.openManualSyncService(for: connection)
        service = opened
        return opened
    }

    private func loadDirectory(path: String) async {
        isLoadingDirectory = true
        loadError = nil
        do {
            let activeService = try await ensureService()
            let files = try await activeService.listDirectory(path: path)
            entries = files.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            currentPath = path
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
        }
        isLoadingDirectory = false
    }

    private func enterDirectory(_ folder: RemoteFile) {
        pathStack.append((path: currentPath, title: folder.name))
        activeTask?.cancel()
        activeTask = Task { await loadDirectory(path: folder.path) }
    }

    private func goUpDirectory() {
        guard let previous = pathStack.popLast() else { return }
        activeTask?.cancel()
        activeTask = Task { await loadDirectory(path: previous.path) }
    }

    private func toggleSelection(for file: RemoteFile) {
        let key = ScanItemPathKey.normalize(file.path)
        if selectionsByPath[key] != nil {
            selectionsByPath.removeValue(forKey: key)
            selectionOrder.removeAll { $0 == key }
        } else {
            selectionsByPath[key] = ManualSyncSelectionItem(file: file, parentDirectory: currentPath)
            selectionOrder.append(key)
        }
    }

    private func toggleSelectAllInCurrentDirectory() {
        let items = selectableFiles
        if allCurrentSelected {
            for item in items {
                let key = ScanItemPathKey.normalize(item.path)
                selectionsByPath.removeValue(forKey: key)
                selectionOrder.removeAll { $0 == key }
            }
        } else {
            for item in items {
                let key = ScanItemPathKey.normalize(item.path)
                if selectionsByPath[key] == nil {
                    selectionsByPath[key] = ManualSyncSelectionItem(file: item, parentDirectory: currentPath)
                    selectionOrder.append(key)
                }
            }
        }
    }

    private func expandAndProceedToChoice() async {
        guard !orderedSelections.isEmpty else { return }
        isExpanding = true
        expandingHint = ""
        defer { isExpanding = false }
        do {
            let activeService = try await ensureService()
            let expanded = try await ManualLibrarySyncService.expandSelections(
                orderedSelections,
                service: activeService
            ) { dir in
                Task { @MainActor in
                    expandingHint = dir
                }
            }
            guard !expanded.isEmpty else {
                actionError = L10n.tr("未找到任何可同步的视频文件")
                return
            }
            expandedVideos = expanded
            showTitleInput = defaultShowTitle
            isMerging = true
            syncPositionInputs()
            step = .chooseMode
        } catch is CancellationError {
            return
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func syncPositionInputs() {
        var map: [String: String] = [:]
        for (idx, entry) in expandedVideos.enumerated() {
            map[entry.id] = String(idx + 1)
        }
        positionInputs = map
    }

    private func applyInlineMove(from index: Int, entryID: String) {
        let raw = (positionInputs[entryID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pos = Int(raw) else {
            syncPositionInputs()
            return
        }
        ManualLibrarySyncService.moveVideo(in: &expandedVideos, from: index, toHumanPosition: pos)
        syncPositionInputs()
    }

    private func commitAsMovies() async {
        isSaving = true
        defer { isSaving = false }
        do {
            let activeService = try await ensureService()
            let freshKeys = await MetadataCache.shared.existingRecordKeys()
            cachedRecordKeys = freshKeys
            let result = try ManualLibrarySyncService.syncAsMovies(
                connection: connection,
                service: activeService,
                videos: expandedVideos,
                cachedRecordKeys: freshKeys,
                in: modelContext
            )
            let container = modelContext.container
            let message = L10n.tr(
                "同步完成：新增 %d，更新 %d，跳过重复元数据 %d",
                result.insertedCount,
                result.updatedCount,
                result.skippedMetadataCount
            )
            connectionsViewModel.completeManualSync(connection: connection, message: message)
            Task { @MainActor in
                await ManualLibrarySyncService.runPostSyncTasks(
                    result: result,
                    modelContainer: container
                )
            }
            dismiss()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func commitMergedShow() async {
        let trimmed = ManualTVShowKey.normalizedTitle(showTitleInput)
        guard !trimmed.isEmpty else {
            actionError = L10n.tr("请输入有效的剧集名称")
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            let activeService = try await ensureService()
            let freshKeys = await MetadataCache.shared.existingRecordKeys()
            cachedRecordKeys = freshKeys
            let showCacheKey = ManualTVShowKey.metadataCacheKey(
                connectionId: connection.id,
                showTitle: trimmed
            )
            let hasCachedShow = freshKeys.contains(showCacheKey.cacheKey)
            let result = try ManualLibrarySyncService.syncMergedTVShow(
                connection: connection,
                service: activeService,
                showTitle: trimmed,
                orderedVideos: expandedVideos,
                hasCachedShowMetadata: hasCachedShow,
                in: modelContext
            )
            let container = modelContext.container
            let message = L10n.tr(
                "合并完成：「%@」共 %d 集（新增 %d，移除 %d）",
                trimmed,
                expandedVideos.count,
                result.insertedCount,
                result.removedCount
            )
            connectionsViewModel.completeManualSync(connection: connection, message: message)
            Task { @MainActor in
                await ManualLibrarySyncService.runPostSyncTasks(
                    result: result,
                    modelContainer: container
                )
            }
            dismiss()
        } catch {
            actionError = error.localizedDescription
        }
    }
}
