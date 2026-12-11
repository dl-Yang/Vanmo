import AVKit
import SwiftUI

struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AirPlayRouteContainerView {
        AirPlayRouteContainerView()
    }

    func updateUIView(_ uiView: AirPlayRouteContainerView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AirPlayRouteContainerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 40, height: proposal.height ?? 40)
    }
}

final class AirPlayRouteContainerView: UIView {
    private let picker = AVRoutePickerView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        picker.tintColor = UIColor(red: 0xF4 / 255, green: 0xEF / 255, blue: 0xE6 / 255, alpha: 1)
        picker.activeTintColor = UIColor(red: 0xFF / 255, green: 0xB5 / 255, blue: 0x47 / 255, alpha: 1)
        picker.prioritizesVideoDevices = true
        addSubview(picker)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
        if let button = embeddedButton(in: picker) {
            button.frame = picker.bounds
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, alpha > 0.01,
              self.point(inside: point, with: event) else {
            return nil
        }
        if let button = embeddedButton(in: picker),
           !button.isHidden,
           button.isUserInteractionEnabled,
           button.alpha > 0.01 {
            return button
        }
        return super.hitTest(point, with: event)
    }

    private func embeddedButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton {
                return button
            }
            if let nested = embeddedButton(in: subview) {
                return nested
            }
        }
        return nil
    }
}

#Preview {
    AirPlayRouteButton()
        .frame(width: 40, height: 40)
        .background(.black)
}
