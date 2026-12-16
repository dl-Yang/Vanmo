import Combine
import Foundation
import SwiftData
import SwiftUI
import UIKit
import VanmoCore

@MainActor
final class HomeInlinePreviewController: ObservableObject {
    @Published private(set) var activeItemID: UUID?
    @Published private(set) var activeViewModel: PlayerViewModel?
    @Published private(set) var playbackState: PlaybackState = .idle
    @Published private(set) var isMuted: Bool = true
    @Published private(set) var isVideoVisible: Bool = false
    @Published private(set) var hasPreparedPlayback: Bool = false

    private var dwellTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var activeLoadToken: UUID?
    private var pendingItemID: UUID?
    private var failedItemID: UUID?
    private var cancellables = Set<AnyCancellable>()
    private var lifecycleCancellables = Set<AnyCancellable>()

    init() {
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.stop(reason: "willResignActive", clearFailure: true)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.stop(reason: "willResignActive", clearFailure: true)
                    }
                }
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.stop(reason: "didEnterBackground", clearFailure: true)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.stop(reason: "didEnterBackground", clearFailure: true)
                    }
                }
            }
            .store(in: &lifecycleCancellables)
    }

    func updateEligibility(
        currentItem: MediaItem?,
        isEligible: Bool,
        modelContext: ModelContext
    ) {
        guard isEligible, let item = currentItem else {
            stop(reason: "ineligible", clearFailure: true)
            return
        }

        if activeItemID == item.id, activeViewModel != nil {
            return
        }

        if failedItemID == item.id {
            return
        }

        if pendingItemID == item.id, dwellTask != nil {
            return
        }

        stop(reason: "switchTarget", clearFailure: false)
        pendingItemID = item.id
        let targetID = item.id

        dwellTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            guard self.pendingItemID == targetID else { return }
            self.dwellTask = nil
            self.beginInlinePlayback(for: item, modelContext: modelContext)
        }
    }

    func handlePagerDragStarted() {
        handleUserScrollOrDragStarted(reason: "pagerDrag")
    }

    func handleUserScrollOrDragStarted(reason: String = "scrollGesture") {
        stop(reason: reason, clearFailure: true)
    }

    func clearFailureRecord() {
        failedItemID = nil
    }

    func toggleMute() {
        activeViewModel?.toggleMute()
    }

    /// 停止内联播放并释放引擎与预取会话。
    func stop(reason: String, clearFailure: Bool = true) {
        let hadActive = activeViewModel != nil || dwellTask != nil || loadTask != nil
        let isAlreadyReset = !hadActive
            && activeItemID == nil
            && playbackState == .idle
            && isMuted
            && !isVideoVisible
            && !hasPreparedPlayback
            && pendingItemID == nil

        if isAlreadyReset {
            if clearFailure {
                failedItemID = nil
            }
            return
        }

        dwellTask?.cancel()
        dwellTask = nil
        loadTask?.cancel()
        loadTask = nil
        activeLoadToken = nil
        pendingItemID = nil
        cancellables.removeAll()

        if let vm = activeViewModel {
            activeViewModel = nil
            vm.stopInlinePreview()
        }

        activeItemID = nil
        playbackState = .idle
        isMuted = true
        isVideoVisible = false
        hasPreparedPlayback = false

        if clearFailure {
            failedItemID = nil
        }

#if DEBUG
        if hadActive {
            VanmoLogger.player.info("[Debug][HomeInline] stop reason=\(reason, privacy: .public)")
        }
#endif
    }

    /// 将当前活跃的单引擎无感移交给全屏播放器，不释放引擎与预取代理（也不取消正在加载的任务）。
    func detachForFullScreenPromotion() -> PlayerViewModel? {
        dwellTask?.cancel()
        dwellTask = nil
        loadTask = nil
        activeLoadToken = nil
        pendingItemID = nil
        cancellables.removeAll()

        let vm = activeViewModel
        // 全屏接管恢复默认适应比例，不继承首页内联的填充比例。
        vm?.setScaleMode(.fit)
        activeViewModel = nil
        activeItemID = nil
        playbackState = .idle
        isMuted = true
        isVideoVisible = false
        hasPreparedPlayback = false
        failedItemID = nil

#if DEBUG
        if vm != nil {
            VanmoLogger.player.info("[Debug][HomeInline] detachForFullScreenPromotion=true")
        }
#endif
        return vm
    }

    private func beginInlinePlayback(for item: MediaItem, modelContext: ModelContext) {
        let targetID = item.id
        let vm = PlayerViewModel(item: item, mode: .inlinePreview)
        vm.setScaleMode(.fill)
        activeItemID = targetID
        activeViewModel = vm
        isMuted = vm.isMuted
        playbackState = .loading
        isVideoVisible = false
        hasPreparedPlayback = false

#if DEBUG
        VanmoLogger.player.info("[Debug][HomeInline] dwellStart item=\(targetID.uuidString, privacy: .public)")
#endif

        vm.$playbackState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.activeItemID == targetID, self.activeViewModel === vm else { return }
                self.handleStateChange(state, for: targetID)
            }
            .store(in: &cancellables)

        vm.$isMuted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] muted in
                guard let self, self.activeItemID == targetID, self.activeViewModel === vm else { return }
                self.isMuted = muted
            }
            .store(in: &cancellables)

        vm.$hasRenderedFrame
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rendered in
                guard let self, self.activeItemID == targetID, self.activeViewModel === vm else { return }
                if rendered {
                    self.isVideoVisible = true
                }
            }
            .store(in: &cancellables)

        let token = UUID()
        activeLoadToken = token
        loadTask = Task { [weak self] in
            await vm.startInlinePreview(modelContext: modelContext)
            guard let self, !Task.isCancelled, self.activeLoadToken == token else { return }
            self.loadTask = nil
            self.activeLoadToken = nil
        }
    }

    private func handleStateChange(_ state: PlaybackState, for itemID: UUID) {
        playbackState = state
        switch state {
        case .idle, .loading, .buffering:
            break
        case .playing, .paused:
            hasPreparedPlayback = true
            if activeViewModel?.hasRenderedFrame == true {
                isVideoVisible = true
            }
        case .ended:
            failedItemID = itemID
            stop(reason: "ended", clearFailure: false)
        case .error:
            // 加载失败时静默退回竖屏海报，直到再次滑回才重触发。
            failedItemID = itemID
            stop(reason: "errorSilent", clearFailure: false)
        }
    }
}
