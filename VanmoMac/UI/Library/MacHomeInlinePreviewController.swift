import AppKit
import Combine
import Foundation
import SwiftData
import SwiftUI
import VanmoCore

@MainActor
final class MacHomeInlinePreviewController: ObservableObject {
    @Published private(set) var activeItemID: UUID?
    @Published private(set) var activeViewModel: MacPlayerViewModel?
    @Published private(set) var playbackState: PlaybackState = .idle
    @Published private(set) var isMuted: Bool = true
    @Published private(set) var isVideoVisible: Bool = false
    @Published private(set) var hasPreparedPlayback: Bool = false
    @Published private(set) var isHostWindowKey: Bool = true
    @Published private(set) var isApplicationActive: Bool = true

    private var dwellTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var activeLoadToken: UUID?
    private var pendingItemID: UUID?
    private var failedItemID: UUID?
    private var cancellables = Set<AnyCancellable>()
    private var lifecycleCancellables = Set<AnyCancellable>()

    init() {
        isApplicationActive = NSApp.isActive
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isApplicationActive = true
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isApplicationActive = false
                self?.stop(reason: "willResignActive", clearFailure: true)
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isApplicationActive = false
                self?.stop(reason: "didResignActive", clearFailure: true)
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: NSApplication.didHideNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isApplicationActive = false
                self?.stop(reason: "didHide", clearFailure: true)
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let window = notification.object as? NSWindow,
                      Self.isMainAppWindow(window) else {
                    return
                }
                self?.isHostWindowKey = true
            }
            .store(in: &lifecycleCancellables)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let window = notification.object as? NSWindow,
                      Self.isMainAppWindow(window) else {
                    return
                }
                self?.isHostWindowKey = false
                self?.stop(reason: "windowResignKey", clearFailure: true)
            }
            .store(in: &lifecycleCancellables)
    }

    private static func isMainAppWindow(_ window: NSWindow) -> Bool {
        if window.identifier?.rawValue == "downloads" { return false }
        let className = NSStringFromClass(type(of: window))
        if className.contains("PIPPanel") { return false }
        return window === NSApp.mainWindow || !window.title.isEmpty
    }

    deinit {
        dwellTask?.cancel()
        loadTask?.cancel()
    }

    func updateEligibility(
        currentItem: MediaItem?,
        isEligible: Bool,
        modelContext: ModelContext,
        connectionsViewModel: MacConnectionsViewModel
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
            self.beginInlinePlayback(
                for: item,
                modelContext: modelContext,
                connectionsViewModel: connectionsViewModel
            )
        }
    }

    func handlePagerDragStarted() {
        handleUserScrollOrDragStarted(reason: "pagerDrag")
    }

    func handleUserScrollOrDragStarted(reason: String = "scrollGesture") {
        stop(reason: reason, clearFailure: true)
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
            VanmoLogger.player.info("[Debug][MacHomeInline] stop reason=\(reason, privacy: .public)")
        }
#endif
    }

    /// 将当前活跃的单引擎无感移交给独立播放窗口，不释放引擎与预取代理。
    func detachForFullScreenPromotion() -> MacPlayerViewModel? {
        dwellTask?.cancel()
        dwellTask = nil
        loadTask = nil
        activeLoadToken = nil
        pendingItemID = nil
        cancellables.removeAll()

        let vm = activeViewModel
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
            VanmoLogger.player.info("[Debug][MacHomeInline] detachForFullScreenPromotion=true")
        }
#endif
        return vm
    }

    private func beginInlinePlayback(
        for item: MediaItem,
        modelContext: ModelContext,
        connectionsViewModel: MacConnectionsViewModel
    ) {
        let targetID = item.id
        let startPosition = PlaybackPreferences.resumePlaybackEnabled ? item.lastPlaybackPosition : 0
        let vm = MacPlayerViewModel(item: item, startPosition: startPosition, mode: .inlinePreview)
        vm.setScaleMode(.fill)
        activeItemID = targetID
        activeViewModel = vm
        isMuted = vm.isMuted
        playbackState = .loading
        isVideoVisible = false
        hasPreparedPlayback = false

#if DEBUG
        VanmoLogger.player.info("[Debug][MacHomeInline] dwellStart item=\(targetID.uuidString, privacy: .public)")
#endif

        vm.$playbackState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self, self.activeItemID == targetID, self.activeViewModel === vm else { return }
                self.handleStateChange(state, for: targetID)
            }
            .store(in: &cancellables)

        vm.$isMuted
            .receive(on: RunLoop.main)
            .sink { [weak self] muted in
                guard let self, self.activeItemID == targetID, self.activeViewModel === vm else { return }
                self.isMuted = muted
            }
            .store(in: &cancellables)

        vm.$hasRenderedFrame
            .receive(on: RunLoop.main)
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
            await vm.startInlinePreview(
                modelContext: modelContext,
                connectionsViewModel: connectionsViewModel
            )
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
            failedItemID = itemID
            stop(reason: "errorSilent", clearFailure: false)
        }
    }
}
