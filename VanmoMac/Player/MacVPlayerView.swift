import AppKit
import SwiftUI
import VanmoCore
import VPlayer

struct MacVPlayerView: NSViewRepresentable {
    let player: VPlayer
    let scaleMode: VideoScaleMode
    let renderRevision: UInt64
    var surfaceSyncRevision: UInt64 = 0
    var isPictureInPictureActive: Bool = false

    func makeNSView(context: Context) -> MacVPlayerSurfaceNSView {
        let view = MacVPlayerSurfaceNSView()
        view.attach(
            player: player,
            scaleMode: scaleMode,
            revision: renderRevision,
            isPictureInPictureActive: isPictureInPictureActive
        )
        return view
    }

    func updateNSView(_ nsView: MacVPlayerSurfaceNSView, context: Context) {
        _ = surfaceSyncRevision
        nsView.attach(
            player: player,
            scaleMode: scaleMode,
            revision: renderRevision,
            isPictureInPictureActive: isPictureInPictureActive
        )
    }
}

final class MacVPlayerSurfaceNSView: NSView {
    private weak var attachedPlayer: VPlayer?
    private var attachedRevision: UInt64 = .max
    private var attachedScaleMode: VideoScaleMode = .fit
    private var isPictureInPictureActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(
        player: VPlayer,
        scaleMode: VideoScaleMode,
        revision: UInt64,
        isPictureInPictureActive: Bool
    ) {
        self.attachedScaleMode = scaleMode
        self.isPictureInPictureActive = isPictureInPictureActive
        if layer == nil {
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
        }
        if attachedPlayer !== player || attachedRevision != revision {
            if let rootLayer = layer {
                if let previous = attachedPlayer {
                    if previous.pictureInPictureLayer.superlayer === rootLayer {
                        previous.pictureInPictureLayer.removeFromSuperlayer()
                    }
                    if previous.videoLayer.superlayer === rootLayer {
                        previous.videoLayer.removeFromSuperlayer()
                    }
                }
                rootLayer.addSublayer(player.pictureInPictureLayer)
                rootLayer.addSublayer(player.videoLayer)
                attachedPlayer = player
                attachedRevision = revision
            }
        }
        updateLayerFrames()
    }

    override func layout() {
        super.layout()
        updateLayerFrames()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerFrames()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        guard let player = attachedPlayer, let rootLayer = layer else { return }
        let ownsPiPLayer = player.pictureInPictureLayer.superlayer === rootLayer
        let ownsVideoLayer = player.videoLayer.superlayer === rootLayer
        guard ownsPiPLayer || ownsVideoLayer else { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let effectiveScale = scale > 0 ? scale : 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ownsPiPLayer {
            player.pictureInPictureLayer.contentsScale = effectiveScale
            player.pictureInPictureLayer.isHidden = false
            // 画中画激活期间不要改写 pictureInPictureLayer.frame / videoGravity：
            // AVKit 监听 sampleBufferDisplayLayer.bounds 变化，改写 frame 会导致小窗被强行复位回默认尺寸。
            // 小窗缩放由 MacVPlayerEngine 直接对 CALayerHost 内的内容层施加 transform 完成。
            if !isPictureInPictureActive {
                if player.pictureInPictureLayer.frame != bounds {
                    player.pictureInPictureLayer.frame = bounds
                }
                let expectedGravity = attachedScaleMode.avPlayerViewVideoGravity
                if player.pictureInPictureLayer.videoGravity != expectedGravity {
                    player.pictureInPictureLayer.videoGravity = expectedGravity
                }
                for sublayer in player.pictureInPictureLayer.sublayers ?? []
                where NSStringFromClass(type(of: sublayer)).contains("AVSampleBufferDisplayLayerContentLayer") {
                    if !CATransform3DIsIdentity(sublayer.transform) {
                        sublayer.transform = CATransform3DIdentity
                    }
                    if sublayer.frame != player.pictureInPictureLayer.bounds {
                        sublayer.frame = player.pictureInPictureLayer.bounds
                    }
                }
            }
        }
        if ownsVideoLayer {
            player.videoLayer.frame = bounds
            player.videoLayer.contentsScale = effectiveScale
            // PiP 激活或系统杜比视界直通时隐藏内联 Metal 画面，避免遮挡或双渲染；
            // pictureInPictureLayer 保持挂载且可见，承载系统杜比视界直通与 PiP 会话。
            player.videoLayer.isHidden = isPictureInPictureActive || player.isSystemDolbyVisionActive
            if bounds.width > 0, bounds.height > 0 {
                let pixelSize = CGSize(
                    width: max(1, (bounds.width * effectiveScale).rounded()),
                    height: max(1, (bounds.height * effectiveScale).rounded())
                )
                if player.videoLayer.drawableSize != pixelSize {
                    player.videoLayer.drawableSize = pixelSize
                }
            }
        }
        CATransaction.commit()
    }
}
