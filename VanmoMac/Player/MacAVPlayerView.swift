import AppKit
import AVFoundation
import AVKit
import Combine
import SwiftUI
import VanmoCore

@MainActor
final class MacAVPictureInPictureController: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    private var controller: AVPictureInPictureController?
    private weak var observedLayer: AVPlayerLayer?
    private var possibleCancellable: AnyCancellable?
    private var panelDarkTask: Task<Void, Never>?

    deinit {
        panelDarkTask?.cancel()
    }

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func configure(with playerLayer: AVPlayerLayer) {
        guard isSupported else { return }
        guard observedLayer !== playerLayer || controller == nil else {
            scheduleRefreshState()
            return
        }

        if let previous = controller {
            previous.delegate = nil
            if previous.isPictureInPictureActive {
                previous.stopPictureInPicture()
            }
        }
        possibleCancellable?.cancel()
        possibleCancellable = nil

        observedLayer = playerLayer
        let pip = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(playerLayer: playerLayer)
        )
        pip.delegate = self
        controller = pip
        possibleCancellable = pip
            .publisher(for: \.isPictureInPicturePossible, options: [.initial, .new])
            .receive(on: RunLoop.main)
            .sink { [weak self] possible in
                guard let self else { return }
                if self.isPossible != possible {
                    self.isPossible = possible
                }
            }
        scheduleRefreshState()
    }

    @discardableResult
    func toggle() -> Bool {
        guard let controller else { return false }
        if controller.isPictureInPictureActive {
#if DEBUG
            VanmoLogger.player.info("[Debug][PiP] platform=macos action=stop engine=av")
#endif
            controller.stopPictureInPicture()
            return true
        }
        guard controller.isPictureInPicturePossible else { return false }
#if DEBUG
        VanmoLogger.player.info("[Debug][PiP] platform=macos action=start engine=av")
#endif
        controller.startPictureInPicture()
        return true
    }

    func stop() {
        if let controller, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else if isActive {
            isActive = false
        }
    }

    func tearDown(ifObserving layer: AVPlayerLayer? = nil) {
        if let layer, observedLayer !== layer {
            return
        }
        if let controller, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        panelDarkTask?.cancel()
        panelDarkTask = nil
        possibleCancellable?.cancel()
        possibleCancellable = nil
        controller?.delegate = nil
        controller = nil
        observedLayer = nil
        if isActive {
            isActive = false
        }
        if isPossible {
            isPossible = false
        }
    }

    private func scheduleRefreshState() {
        Task { @MainActor [weak self] in
            self?.refreshState()
        }
    }

    private func refreshState() {
        let possible = controller?.isPictureInPicturePossible == true
        let active = controller?.isPictureInPictureActive == true
        if isPossible != possible {
            isPossible = possible
        }
        if isActive != active {
            isActive = active
        }
    }

    private func scheduleDarkBackgroundForPiPPanel() {
        panelDarkTask?.cancel()
        if applyDarkBackgroundToPiPPanelIfPresent() {
            panelDarkTask = nil
            return
        }
        panelDarkTask = Task { @MainActor [weak self] in
            for _ in 0..<10 {
                guard !Task.isCancelled, let self, self.isActive else { return }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, self.isActive else { return }
                if self.applyDarkBackgroundToPiPPanelIfPresent() {
                    self.panelDarkTask = nil
                    return
                }
            }
            self?.panelDarkTask = nil
        }
    }

    @discardableResult
    private func applyDarkBackgroundToPiPPanelIfPresent() -> Bool {
        let black = NSColor.black.cgColor
        var matchedVisible = false
        for window in NSApp.windows where NSStringFromClass(type(of: window)).contains("PIPPanel") {
            guard let contentView = window.contentView else { continue }
            if window.appearance?.name != .darkAqua {
                window.appearance = NSAppearance(named: .darkAqua)
            }
            if window.backgroundColor != .black {
                window.backgroundColor = .black
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let themeLayer = contentView.superview?.layer, themeLayer.backgroundColor != black {
                themeLayer.backgroundColor = black
            }
            contentView.wantsLayer = true
            if contentView.layer?.backgroundColor != black {
                contentView.layer?.backgroundColor = black
            }
            CATransaction.commit()
            if window.isVisible && window.alphaValue > 0 {
                matchedVisible = true
            }
        }
        return matchedVisible
    }
}

extension MacAVPictureInPictureController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isActive = true
            self?.scheduleDarkBackgroundForPiPPanel()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.panelDarkTask?.cancel()
            self?.panelDarkTask = nil
            self?.refreshState()
            _ = self?.applyDarkBackgroundToPiPPanelIfPresent()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.panelDarkTask?.cancel()
            self?.panelDarkTask = nil
            VanmoLogger.player.error("[MacAVPiP] Failed to start: \(message, privacy: .public)")
            self?.refreshState()
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        // 等待 didStop 统一收口 isActive，但提前兜底深色背景避免返回放大动画闪白。
        Task { @MainActor [weak self] in
            self?.panelDarkTask?.cancel()
            self?.panelDarkTask = nil
            _ = self?.applyDarkBackgroundToPiPPanelIfPresent()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.panelDarkTask?.cancel()
            self?.panelDarkTask = nil
            self?.isActive = false
            self?.refreshState()
        }
    }
}

struct MacAVPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity
    let configureRevision: UInt64
    let pictureInPicture: MacAVPictureInPictureController?
    var allowsPictureInPicture: Bool = true

    func makeNSView(context: Context) -> MacAVPlayerLayerNSView {
        let view = MacAVPlayerLayerNSView()
        view.attach(
            player: player,
            videoGravity: videoGravity,
            pictureInPicture: allowsPictureInPicture ? pictureInPicture : nil
        )
        return view
    }

    func updateNSView(_ nsView: MacAVPlayerLayerNSView, context: Context) {
        _ = configureRevision
        nsView.attach(
            player: player,
            videoGravity: videoGravity,
            pictureInPicture: allowsPictureInPicture ? pictureInPicture : nil
        )
    }

    static func dismantleNSView(_ nsView: MacAVPlayerLayerNSView, coordinator: ()) {
        nsView.detach()
    }
}

final class MacAVPlayerLayerNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private weak var boundPictureInPicture: MacAVPictureInPictureController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let hostLayer = CALayer()
        hostLayer.backgroundColor = NSColor.black.cgColor
        hostLayer.masksToBounds = true
        layer = hostLayer
        wantsLayer = true
        hostLayer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(
        player: AVPlayer,
        videoGravity: AVLayerVideoGravity,
        pictureInPicture: MacAVPictureInPictureController?
    ) {
        ensurePlayerLayerMounted()
        if playerLayer.player !== player {
            playerLayer.player = player
        }
        if playerLayer.videoGravity != videoGravity {
            playerLayer.videoGravity = videoGravity
        }
        if pictureInPicture == nil, let previousPiP = boundPictureInPicture {
            previousPiP.tearDown(ifObserving: playerLayer)
        }
        boundPictureInPicture = pictureInPicture
        updateLayerFrame()
        pictureInPicture?.configure(with: playerLayer)
    }

    func detach() {
        boundPictureInPicture?.tearDown(ifObserving: playerLayer)
        boundPictureInPicture = nil
        playerLayer.player = nil
    }

    override func layout() {
        super.layout()
        updateLayerFrame()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensurePlayerLayerMounted()
        updateLayerFrame()
    }

    private func ensurePlayerLayerMounted() {
        if layer == nil {
            let hostLayer = CALayer()
            hostLayer.backgroundColor = NSColor.black.cgColor
            hostLayer.masksToBounds = true
            layer = hostLayer
            wantsLayer = true
        }
        if playerLayer.superlayer !== layer {
            layer?.addSublayer(playerLayer)
        }
    }

    private func updateLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
