#if os(tvOS)
    import AetherEngine
    import Combine
    import UIKit

    /// Draws the experimental engine's subtitle cues over the video, for the
    /// tracks AVKit does not draw: image tracks, text where the engine
    /// serves no rendition, sidecar files, and a text track read from the
    /// server because the engine found no cues in the file.
    ///
    /// Image cues (PGS, VobSub) go where the disc authored them. Text cues
    /// are drawn in the viewer's system caption style at the bottom of the
    /// picture, which is where and how AVKit draws its own (#390).
    @MainActor
    final class AetherSubtitleOverlayView: UIView {
        /// Where the picture sits inside this view. Empty means "all of it".
        var videoRect: () -> CGRect = { .zero }

        /// False while AVKit draws the active track: the engine still
        /// publishes its cues then, and drawing them here would double them.
        var drawsText: () -> Bool = { true }

        /// The caption window: one rectangle behind every line, shown only
        /// when the viewer's style turns it on.
        private let captionWindow = UIView()
        private var lineLabels: [UILabel] = []
        private var imageViews: [UIImageView] = []

        private var cues: [SubtitleCue] = []
        private var lastTime: Double = 0
        private var shown: Shown?
        private var style = AetherCaptionStyle.current()
        private var subscriptions: Set<AnyCancellable> = []

        /// What is on screen, so a clock tick that changes none of it costs
        /// a comparison and nothing else.
        private struct Shown: Equatable {
            var cueIDs: [Int]
            var drawsText: Bool
            var size: CGSize
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            captionWindow.isHidden = true
            addSubview(captionWindow)
            NotificationCenter.default.publisher(for: AetherCaptionStyle.didChangeNotification)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.captionStyleChanged()
                }
                .store(in: &subscriptions)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        func bind(to engine: AetherEngine) {
            // `@Published` emits in willSet, so each sink uses the value it
            // is handed rather than reading the engine back.
            engine.$subtitleCues
                .sink { [weak self, weak engine] cues in
                    guard let self else { return }
                    // A new list can reuse the ids of the one it replaces.
                    shown = nil
                    show(cues, at: engine?.clock.sourceTime ?? 0)
                }
                .store(in: &subscriptions)
            // Cues are stamped in the file's own timestamps, which is what
            // `sourceTime` follows; the player's clock is shifted from it.
            engine.clock.$sourceTime
                .sink { [weak self] time in
                    guard let self else { return }
                    show(cues, at: time)
                }
                .store(in: &subscriptions)
        }

        /// Draw whichever of `cues` are on screen at `time`.
        func show(_ cues: [SubtitleCue], at time: Double) {
            self.cues = cues
            lastTime = time
            let active = cues.filter { $0.startTime <= time && time < $0.endTime }
            let state = Shown(cueIDs: active.map(\.id), drawsText: drawsText(), size: bounds.size)
            guard state != shown else { return }
            shown = state

            let picture = pictureRect
            imageViews.forEach { $0.removeFromSuperview() }
            imageViews = []
            var lines: [NSAttributedString] = []
            let layout = AetherCaptionLayout(picture: picture, relativeSize: style.relativeSize)
            // `lines` reads top to bottom. An earlier cue keeps the bottom
            // line and a later one stacks above it, as captions do, so the
            // cues go in latest first.
            for cue in active.reversed() {
                if case let .image(image) = cue.body {
                    let view = UIImageView(image: UIImage(cgImage: image.cgImage))
                    view.frame = Self.frame(for: image, in: picture)
                    insertSubview(view, belowSubview: captionWindow)
                    imageViews.append(view)
                } else if state.drawsText {
                    lines += AetherCaptionText.lines(for: cue.body, style: style, fontSize: layout.fontSize)
                }
            }
            layoutText(lines, layout: layout)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // The size is part of what is shown, so this redraws only when
            // the view has actually changed size.
            show(cues, at: lastTime)
        }

        private func captionStyleChanged() {
            let current = AetherCaptionStyle.current()
            guard current != style else { return }
            style = current
            shown = nil
            show(cues, at: lastTime)
        }

        private var pictureRect: CGRect {
            let rect = videoRect()
            return rect.isEmpty ? bounds : rect
        }

        /// The cue's rect is normalized against the subtitle canvas. The
        /// canvas maps onto the picture width-aligned and centre-anchored, as
        /// the engine's docs specify, so a cropped rip keeps cues where the
        /// disc put them.
        static func frame(for image: SubtitleImage, in picture: CGRect) -> CGRect {
            frame(position: image.position, canvasSize: image.canvasSize, in: picture)
        }

        static func frame(position: CGRect, canvasSize: CGSize, in picture: CGRect) -> CGRect {
            var canvas = picture
            if canvasSize.width > 0, canvasSize.height > 0 {
                let height = picture.width * canvasSize.height / canvasSize.width
                canvas = CGRect(x: picture.minX, y: picture.midY - height / 2, width: picture.width, height: height)
            }
            return CGRect(
                x: canvas.minX + position.minX * canvas.width,
                y: canvas.minY + position.minY * canvas.height,
                width: position.width * canvas.width,
                height: position.height * canvas.height,
            )
        }

        /// One label per line, each with its own background hugging the
        /// text, stacked upward from the layout's baseline.
        private func layoutText(_ lines: [NSAttributedString], layout: AetherCaptionLayout) {
            while lineLabels.count > lines.count {
                lineLabels.removeLast().removeFromSuperview()
            }
            while lineLabels.count < lines.count {
                let label = UILabel()
                label.numberOfLines = 0
                label.textAlignment = .center
                addSubview(label)
                lineLabels.append(label)
            }
            guard !lines.isEmpty else {
                captionWindow.isHidden = true
                return
            }

            let padding = layout.padding
            var bottom = layout.baseline
            var block = CGRect.null
            for (label, line) in zip(lineLabels, lines).reversed() {
                label.attributedText = line
                label.backgroundColor = style.lineBackground
                let text = label.sizeThatFits(CGSize(width: layout.maxWidth - padding * 2, height: .greatestFiniteMagnitude))
                let size = CGSize(width: ceil(text.width) + padding * 2, height: ceil(text.height) + padding)
                label.frame = CGRect(x: layout.centerX - size.width / 2, y: bottom - size.height, width: size.width, height: size.height)
                bottom = label.frame.minY
                block = block.union(label.frame)
            }

            captionWindow.isHidden = style.window == nil
            captionWindow.backgroundColor = style.window
            captionWindow.layer.cornerRadius = style.windowCornerRadius
            captionWindow.frame = block.insetBy(dx: -padding, dy: -padding)
        }
    }
#endif
