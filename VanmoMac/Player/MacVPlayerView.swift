import AppKit
import SwiftUI
import VanmoCore
import VPlayer

struct MacVPlayerView: NSViewRepresentable {
    let player: VPlayer
    let scaleMode: VideoScaleMode
    let renderRevision: UInt64

    func makeNSView(context: Context) -> MacVPlayerSurfaceNSView {
        let view = MacVPlayerSurfaceNSView()
        view.attach(player: player, scaleMode: scaleMode, revision: renderRevision)
        return view
    }

    func updateNSView(_ nsView: MacVPlayerSurfaceNSView, context: Context) {
        nsView.attach(player: player, scaleMode: scaleMode, revision: renderRevision)
    }
}

final class MacVPlayerSurfaceNSView: NSView {
    private weak var attachedPlayer: VPlayer?
    private var attachedRevision: UInt64 = .max

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(player: VPlayer, scaleMode: VideoScaleMode, revision: UInt64) {
        if layer == nil {
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
        }
        if attachedPlayer !== player || attachedRevision != revision {
            attachedPlayer?.pictureInPictureLayer.removeFromSuperlayer()
            attachedPlayer?.videoLayer.removeFromSuperlayer()

            if let rootLayer = layer {
                rootLayer.addSublayer(player.pictureInPictureLayer)
                rootLayer.addSublayer(player.videoLayer)
            }
            attachedPlayer = player
            attachedRevision = revision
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
        guard let player = attachedPlayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let effectiveScale = scale > 0 ? scale : 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.pictureInPictureLayer.frame = bounds
        player.videoLayer.frame = bounds
        player.videoLayer.contentsScale = effectiveScale
        if bounds.width > 0, bounds.height > 0 {
            let pixelSize = CGSize(
                width: max(1, (bounds.width * effectiveScale).rounded()),
                height: max(1, (bounds.height * effectiveScale).rounded())
            )
            if player.videoLayer.drawableSize != pixelSize {
                player.videoLayer.drawableSize = pixelSize
            }
        }
        CATransaction.commit()
    }
}
