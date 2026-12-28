import SwiftUI
import SwiftData
import VanmoCore

struct ManualLibrarySyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var viewModel: ConnectionsViewModel

    let request: ManualSyncSessionRequest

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

    @State private var editingOrderIndex: Int?
    @State private var targetPositionText = ""
    @State private var editMode: EditMode = .active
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

    private var selectableFilesInCurrentDir: [RemoteFile] {
        entries.filter { $0.isDirectory || $0.isVideo }
    }

    private var allCurrentSelected: Bool {
        let items = selectableFilesInCurrentDir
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
        ZStack(alignment: .top) {
            CatDesign.bgObsidian.ignoresSafeArea()

            CatAmberHalo(width: 240, height: 110, opacity: 0.18)
                .padding(.top, -10)
                .ignoresSafeArea()

            Group {
                switch step {
                case .selectContent:
                    selectContentView
                case .chooseMode:
                    chooseModeView
                case .mergeTVShow:
                    mergeTVShowView
                }
            }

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
        .alert(L10n.tr("调整剧集顺序"), isPresented: Binding(
            get: { editingOrderIndex != nil },
            set: { if !$0 { editingOrderIndex = nil } }
        )) {
            TextField("1 - \(max(expandedVideos.count, 1))", text: $targetPositionText)
                .keyboardType(.numberPad)
            Button(L10n.tr("取消"), role: .cancel) {
                editingOrderIndex = nil
            }
            Button(L10n.tr("确认移动并刷新")) {
                applyDirectPositionMove()
            }
        } message: {
            if let idx = editingOrderIndex, idx >= 0, idx < expandedVideos.count {
                Text("#\(idx + 1) · \(expandedVideos[idx].displayName)")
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

    // MARK: - Step 1: Select Content

    private var selectContentView: some View {
        VStack(spacing: 0) {
            selectHeader
            breadcrumbRow

            if crossFolderCount >= 2 && !orderedSelections.isEmpty {
                crossFolderBanner
            }

            directoryContent
            selectBottomBar
        }
    }

    private var selectHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(request.isFirstSync ? L10n.tr("步骤 2 / 2 · 首次同步入库") : L10n.tr("同步到媒体库"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(CatDesign.accentAmber)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(CatDesign.amberTintFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(CatDesign.strokeAmber, lineWidth: 0.8))

                Text(L10n.tr("选择要同步的内容"))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)

                Text("\(connection.name) · \(L10n.tr("支持跨文件夹多选"))")
                    .font(.system(size: 12))
                    .foregroundStyle(CatDesign.textMuted)
            }

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Text(request.isFirstSync ? L10n.tr("跳过") : L10n.tr("取消"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CatDesign.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(CatDesign.surfacePill, in: Capsule())
                    .overlay(Capsule().strokeBorder(CatDesign.strokeGlass, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private var breadcrumbRow: some View {
        HStack(spacing: 8) {
            if !pathStack.isEmpty {
                Button {
                    goUpDirectory()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(L10n.tr("返回上级"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(CatDesign.textIvory)
                }
                .buttonStyle(.plain)
            }

            Text(pathStack.last?.title ?? (currentPath == "/" ? "/" : (currentPath as NSString).lastPathComponent))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CatDesign.textMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            if !selectableFilesInCurrentDir.isEmpty {
                Button {
                    toggleSelectAllInCurrentDirectory()
                } label: {
                    Text(allCurrentSelected ? L10n.tr("取消全选") : L10n.tr("全选当前目录"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(CatDesign.accentAmber)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var crossFolderBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(CatDesign.accentAmber)
            Text(L10n.tr("%d 文件夹 · %d 影片", selectedFolderCount, selectedVideoCount))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(CatDesign.textIvory)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(CatDesign.amberTintFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(CatDesign.strokeAmber.opacity(0.6), lineWidth: 0.8)
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var directoryContent: some View {
        if isLoadingDirectory {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(CatDesign.accentAmber)
                Text(L10n.tr("正在加载目录…"))
                    .font(.system(size: 13))
                    .foregroundStyle(CatDesign.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(CatDesign.accentAmber)
                Text(loadError)
                    .font(.system(size: 13))
                    .foregroundStyle(CatDesign.textMuted)
                    .multilineTextAlignment(.center)
                Button(L10n.tr("重试")) {
                    Task { await loadDirectory(path: currentPath) }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(CatDesign.catSilhouette)
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
                .background(CatDesign.accentAmber, in: Capsule())
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if selectableFilesInCurrentDir.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 32))
                    .foregroundStyle(CatDesign.textMuted)
                Text(L10n.tr("此文件夹暂无可选视频"))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                Text(L10n.tr("请返回上级目录选择其他文件夹，或先跳过首次同步入库。"))
                    .font(.system(size: 12))
                    .foregroundStyle(CatDesign.textMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let folders = selectableFilesInCurrentDir.filter(\.isDirectory)
            let videos = selectableFilesInCurrentDir.filter { !$0.isDirectory }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if !folders.isEmpty {
                        Text(L10n.tr("文件夹"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(CatDesign.textDim)
                            .padding(.top, 4)
                        ForEach(folders) { folder in
                            selectableRow(file: folder)
                        }
                    }

                    if !videos.isEmpty {
                        Text(L10n.tr("影片"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(CatDesign.textDim)
                            .padding(.top, folders.isEmpty ? 4 : 10)
                        ForEach(videos) { video in
                            selectableRow(file: video)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
    }

    private func selectableRow(file: RemoteFile) -> some View {
        let key = ScanItemPathKey.normalize(file.path)
        let isSelected = selectionsByPath[key] != nil
        let hasMeta = !file.isDirectory && existingMetadataPaths.contains(key)

        return HStack(spacing: 11) {
            Button {
                toggleSelection(for: file)
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? CatDesign.accentAmber : CatDesign.surfacePill)
                        .frame(width: 22, height: 22)
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isSelected ? CatDesign.accentAmber : CatDesign.strokeGlass, lineWidth: 1.2)
                        .frame(width: 22, height: 22)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(CatDesign.catSilhouette)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(file.name)
            .accessibilityValue(isSelected ? L10n.tr("已选中") : L10n.tr("未选中"))

            Button {
                if file.isDirectory {
                    enterDirectory(file)
                } else {
                    toggleSelection(for: file)
                }
            } label: {
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(file.isDirectory ? CatDesign.amberTintFill : CatDesign.surfacePill)
                            .frame(width: 36, height: 36)
                        Image(systemName: file.isDirectory ? "folder.fill" : "film")
                            .font(.system(size: 15))
                            .foregroundStyle(file.isDirectory ? CatDesign.accentAmber : CatDesign.textMuted)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(CatDesign.textIvory)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            Text(file.isDirectory ? L10n.tr("点击进入") : formatFileSize(file.size))
                                .font(.system(size: 10.5))
                                .foregroundStyle(CatDesign.textMuted)

                            if hasMeta {
                                Text(L10n.tr("已有元数据"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(Color.green)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if file.isDirectory {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(CatDesign.textMuted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isSelected ? CatDesign.amberTintFill : CatDesign.surfaceGlass,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? CatDesign.strokeAmber : CatDesign.strokeGlass, lineWidth: 0.9)
        )
    }

    private var selectBottomBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("已选 %d 项", orderedSelections.count))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                Text(L10n.tr("%d 文件夹 · %d 影片", selectedFolderCount, selectedVideoCount))
                    .font(.system(size: 11))
                    .foregroundStyle(CatDesign.textMuted)
            }

            Spacer()

            Button {
                activeTask?.cancel()
                activeTask = Task { await expandAndProceedToChoice() }
            } label: {
                Text(L10n.tr("下一步 · 同步入库"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(canAdvanceFromSelection ? CatDesign.catSilhouette : CatDesign.textMuted)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(
                        canAdvanceFromSelection ? CatDesign.accentAmber : CatDesign.surfaceRowSubtle,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(canAdvanceFromSelection ? Color.clear : CatDesign.strokeGlass, lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canAdvanceFromSelection)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(CatDesign.surfaceGlassElevated, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(CatDesign.strokeGlass, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .padding(.top, 8)
    }

    // MARK: - Step 2: Choice

    private var chooseModeView: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("是否合并为电视剧？"))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                Text("\(L10n.tr("已选 %d 项", expandedVideos.count)) · \(L10n.tr("%d 文件夹 · %d 影片", selectedFolderCount, selectedVideoCount))")
                    .font(.system(size: 12.5))
                    .foregroundStyle(CatDesign.textMuted)
            }
            .padding(.top, 24)

            choiceCard(
                title: L10n.tr("合并为电视剧"),
                subtitle: L10n.tr("所有选中视频将合并为同一部剧的第 1 季（不支持多季）。下一步可确认剧名并调整剧集顺序。"),
                icon: "tv",
                tag: L10n.tr("仅第 1 季"),
                isSelected: isMerging
            ) {
                isMerging = true
            }

            choiceCard(
                title: L10n.tr("不合并，按目录结构入库"),
                subtitle: L10n.tr("按目录结构自动识别「剧名/季目录/视频」电视剧，其余视频作为电影入库。已有元数据的同路径影片不重复拉取。"),
                icon: "film",
                tag: nil,
                isSelected: !isMerging
            ) {
                isMerging = false
            }

            if !defaultShowTitle.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(CatDesign.accentAmber)
                    Text(L10n.tr("默认剧名：%@（下一步可修改）", defaultShowTitle))
                        .font(.system(size: 11.5))
                        .foregroundStyle(CatDesign.textMuted)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CatDesign.surfacePill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Spacer()

            HStack(spacing: 10) {
                Button {
                    step = .selectContent
                } label: {
                    Text(L10n.tr("返回修改"))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(CatDesign.textIvory)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(CatDesign.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    if isMerging {
                        if showTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            showTitleInput = defaultShowTitle
                        }
                        refreshDiffSummary()
                        step = .mergeTVShow
                    } else {
                        Task { await commitAsMovies() }
                    }
                } label: {
                    Text(isMerging ? L10n.tr("继续配置剧集") : L10n.tr("下一步 · 同步入库"))
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(CatDesign.catSilhouette)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(CatDesign.accentAmber, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 22)
    }

    private func choiceCard(
        title: String,
        subtitle: String,
        icon: String,
        tag: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isSelected ? CatDesign.amberTintStrong : CatDesign.surfacePill)
                        .frame(width: 38, height: 38)
                    Image(systemName: icon)
                        .font(.system(size: 17))
                        .foregroundStyle(isSelected ? CatDesign.accentAmber : CatDesign.textMuted)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(CatDesign.textIvory)
                        if let tag {
                            Text(tag)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(CatDesign.accentAmber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(CatDesign.amberTintStrong, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(CatDesign.textMuted)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 0)
            }
            .padding(15)
            .background(
                isSelected ? CatDesign.amberTintFill : CatDesign.surfaceGlassElevated,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isSelected ? CatDesign.strokeAmber : CatDesign.strokeGlass, lineWidth: isSelected ? 1.4 : 0.9)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 3: Merge into TV Show

    private var mergeTVShowView: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                CatBackButton { step = .chooseMode }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("合并为电视剧"))
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(CatDesign.textIvory)
                    Text(L10n.tr("共 %d 集 · 仅合并为第 1 季", expandedVideos.count))
                        .font(.system(size: 11.5))
                        .foregroundStyle(CatDesign.textMuted)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(L10n.tr("电视剧名称"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(CatDesign.textIvory)
                    Spacer()
                    Text(L10n.tr("仅第 1 季"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(CatDesign.accentAmber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(CatDesign.amberTintFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                HStack {
                    TextField(L10n.tr("请输入电视剧名称"), text: $showTitleInput)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(CatDesign.textIvory)
                    if !showTitleInput.isEmpty {
                        Button {
                            showTitleInput = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(CatDesign.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(CatDesign.surfaceGlassElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(CatDesign.strokeAmber, lineWidth: 1.1)
                )

                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(CatDesign.accentAmber)
                    Text(L10n.tr("名称将影响海报、Logo 与背景图等元数据的获取，请仔细核对。"))
                        .font(.system(size: 11))
                        .foregroundStyle(CatDesign.accentAmber)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CatDesign.amberTintFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(14)
            .background(CatDesign.surfaceGlass, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(CatDesign.strokeGlass, lineWidth: 0.9)
            )
            .padding(.horizontal, 20)

            if let diff = diffSummary {
                HStack(spacing: 10) {
                    Text(L10n.tr("二次同步差异摘要"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(CatDesign.textIvory)
                    Spacer()
                    Text(L10n.tr("+%d 新增", diff.addedCount))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color.green)
                    Text(L10n.tr("−%d 移除", diff.removedCount))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CatDesign.dangerRed)
                    Text(L10n.tr("%d 保留元数据", diff.retainedMetadataCount))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(CatDesign.surfacePill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
            }

            HStack {
                Text(L10n.tr("剧集排序（拖动或点序号改位）"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CatDesign.textMuted)
                Spacer()
            }
            .padding(.horizontal, 20)

            List {
                ForEach(Array(expandedVideos.enumerated()), id: \.element.id) { index, entry in
                    HStack(spacing: 10) {
                        Button {
                            editingOrderIndex = index
                            targetPositionText = String(index + 1)
                        } label: {
                            Text(String(format: "%02d", index + 1))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(CatDesign.accentAmber)
                                .frame(width: 32, height: 28)
                                .background(CatDesign.amberTintFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(CatDesign.surfacePill)
                                .frame(width: 34, height: 34)
                            Image(systemName: "play.rectangle")
                                .font(.system(size: 14))
                                .foregroundStyle(CatDesign.textMuted)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(CatDesign.textIvory)
                                .lineLimit(1)
                            Text("\(LocalizedFormat.episodeLabel(index + 1)) · \(formatFileSize(entry.file.size))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(CatDesign.textMuted)
                        }

                        Spacer(minLength: 4)

                        Button {
                            editingOrderIndex = index
                            targetPositionText = String(index + 1)
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(CatDesign.textMuted)
                                .frame(width: 28, height: 28)
                                .background(CatDesign.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(CatDesign.surfaceGlass)
                    .listRowSeparatorTint(CatDesign.hairSeparator)
                }
                .onMove { source, destination in
                    expandedVideos.move(fromOffsets: source, toOffset: destination)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, $editMode)

            Text(L10n.tr("单集不单独查 Wikidata/Fanart，直接使用文件名与视频封面（百度网盘使用缩略图）入库。"))
                .font(.system(size: 10.5))
                .foregroundStyle(CatDesign.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(CatDesign.surfacePill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)

            HStack(spacing: 10) {
                Button {
                    step = .chooseMode
                } label: {
                    Text(L10n.tr("上一步"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(CatDesign.textIvory)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(CatDesign.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Task { await commitMergedShow() }
                } label: {
                    Text(L10n.tr("确认合并并入库（%d 集）", expandedVideos.count))
                        .font(.system(size: 13.5, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(canCommitMerge ? CatDesign.catSilhouette : CatDesign.textMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 12)
                        .background(
                            canCommitMerge ? CatDesign.accentAmber : CatDesign.surfaceRowSubtle,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(canCommitMerge ? Color.clear : CatDesign.strokeGlass, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canCommitMerge)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(CatDesign.surfaceGlassElevated, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(CatDesign.strokeGlass, lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var busyOverlay: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .tint(CatDesign.accentAmber)
                Text(isSaving ? L10n.tr("正在写入媒体库…") : L10n.tr("正在展开所选文件夹…"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(CatDesign.Cinema.textIvory)
                if !expandingHint.isEmpty && isExpanding {
                    Text((expandingHint as NSString).lastPathComponent)
                        .font(.system(size: 11))
                        .foregroundStyle(CatDesign.Cinema.textMuted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(CatDesign.Cinema.surfaceGlassElevated, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(CatDesign.Cinema.strokeGlass, lineWidth: 0.8)
            )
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
        let opened = try await viewModel.openManualSyncService(for: connection)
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
        let items = selectableFilesInCurrentDir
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
            step = .chooseMode
        } catch is CancellationError {
            return
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyDirectPositionMove() {
        guard let sourceIndex = editingOrderIndex else { return }
        defer { editingOrderIndex = nil }
        guard let pos = Int(targetPositionText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return
        }
        ManualLibrarySyncService.moveVideo(in: &expandedVideos, from: sourceIndex, toHumanPosition: pos)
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
            viewModel.completeManualSync(connection: connection, message: message)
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
            viewModel.completeManualSync(connection: connection, message: message)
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

    private func formatFileSize(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}
