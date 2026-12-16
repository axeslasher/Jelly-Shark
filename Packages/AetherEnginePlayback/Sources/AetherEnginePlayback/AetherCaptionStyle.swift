#if os(tvOS)
    import AetherEngine
    import MediaAccessibility
    import UIKit

    /// The viewer's system caption style (Settings, Accessibility, Subtitles
    /// and Captioning), which is what AVKit draws its own subtitles in. The
    /// app's overlay reads the same values so a track it draws looks like
    /// one AVKit draws (#390).
    struct AetherCaptionStyle: Equatable {
        enum Edge: Equatable {
            case none, raised, depressed, uniform, dropShadow
        }

        var fontDescriptor: UIFontDescriptor

        /// The viewer's text size against the default, 1 when untouched.
        var relativeSize: CGFloat

        var textColor: UIColor

        /// The system setting "Video Override": a colour the file gives a
        /// line wins over the viewer's.
        var cueColorWins: Bool

        /// Behind each line. Nil when fully transparent.
        var lineBackground: UIColor?

        /// Behind the whole block. Nil when fully transparent, which is the
        /// system default.
        var window: UIColor?
        var windowCornerRadius: CGFloat

        var edge: Edge

        /// The style as the system reports it now.
        static func current() -> AetherCaptionStyle {
            let domain = MACaptionAppearanceDomain.user
            var colorBehavior = MACaptionAppearanceBehavior.useValue
            let text = MACaptionAppearanceCopyForegroundColor(domain, &colorBehavior).takeRetainedValue()
            let background = MACaptionAppearanceCopyBackgroundColor(domain, nil).takeRetainedValue()
            let window = MACaptionAppearanceCopyWindowColor(domain, nil).takeRetainedValue()
            let font = MACaptionAppearanceCopyFontDescriptorForStyle(domain, nil, .default).takeRetainedValue()
            return AetherCaptionStyle(
                fontDescriptor: font as UIFontDescriptor,
                relativeSize: MACaptionAppearanceGetRelativeCharacterSize(domain, nil),
                textColor: color(text, opacity: MACaptionAppearanceGetForegroundOpacity(domain, nil)) ?? .white,
                cueColorWins: colorBehavior == .useContentIfAvailable,
                lineBackground: color(background, opacity: MACaptionAppearanceGetBackgroundOpacity(domain, nil)),
                window: color(window, opacity: MACaptionAppearanceGetWindowOpacity(domain, nil)),
                windowCornerRadius: MACaptionAppearanceGetWindowRoundedCornerRadius(domain, nil),
                edge: edge(MACaptionAppearanceGetTextEdgeStyle(domain, nil)),
            )
        }

        /// Posted when the viewer changes any caption setting.
        static let didChangeNotification = Notification.Name(kMACaptionAppearanceSettingsChangedNotification as String)

        private static func color(_ color: CGColor, opacity: CGFloat) -> UIColor? {
            opacity > 0 ? UIColor(cgColor: color).withAlphaComponent(min(opacity, 1)) : nil
        }

        private static func edge(_ style: MACaptionAppearanceTextEdgeStyle) -> Edge {
            switch style {
            case .raised: .raised
            case .depressed: .depressed
            case .uniform: .uniform
            case .dropShadow: .dropShadow
            default: .none
            }
        }
    }

    /// Where app-drawn caption text sits and how large it is, from the
    /// picture it is drawn over. Proportions rather than points, so a 4:3
    /// title and a letterboxed one keep their lines inside the picture.
    struct AetherCaptionLayout: Equatable {
        let fontSize: CGFloat
        let maxWidth: CGFloat

        /// The bottom edge of the lowest line.
        let baseline: CGFloat
        let centerX: CGFloat

        /// Space between the text and the edge of its background.
        var padding: CGFloat {
            fontSize * 0.25
        }

        init(picture: CGRect, relativeSize: CGFloat) {
            // The engine's own figures for the text it composes, where it
            // has no AVKit to draw it: a line is a twentieth of the picture
            // high and sits six percent up from the bottom.
            fontSize = (picture.height * 0.05 * max(relativeSize, 0.1)).rounded()
            maxWidth = picture.width * 0.9
            baseline = picture.maxY - picture.height * 0.06
            centerX = picture.midX
        }
    }

    /// Turns a cue into the lines to draw, in the system caption style.
    enum AetherCaptionText {
        /// One attributed string per line of the cue. Bold, italic,
        /// underline and strikethrough survive, as they do in a rendition
        /// AVKit draws. A font or size the file asks for does not: the
        /// viewer's caption style owns those.
        static func lines(for body: SubtitleCue.Body, style: AetherCaptionStyle, fontSize: CGFloat) -> [NSAttributedString] {
            let runs: [SubtitleTextRun] = switch body {
            case let .text(text): [SubtitleTextRun(text: text, color: nil)]
            case let .richText(runs): runs
            case .image: []
            }
            var lines: [NSMutableAttributedString] = [NSMutableAttributedString()]
            for run in runs {
                for (index, part) in run.text.components(separatedBy: "\n").enumerated() {
                    if index > 0 {
                        lines.append(NSMutableAttributedString())
                    }
                    guard !part.isEmpty else { continue }
                    lines[lines.count - 1].append(NSAttributedString(
                        string: part,
                        attributes: attributes(for: run, style: style, fontSize: fontSize),
                    ))
                }
            }
            return lines.filter { !$0.string.trimmingCharacters(in: .whitespaces).isEmpty }
        }

        static func attributes(for run: SubtitleTextRun, style: AetherCaptionStyle, fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
            var color = style.textColor
            if style.cueColorWins, let cue = run.color {
                color = UIColor(
                    red: CGFloat(cue.r) / 255,
                    green: CGFloat(cue.g) / 255,
                    blue: CGFloat(cue.b) / 255,
                    alpha: style.textColor.cgColor.alpha,
                )
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(for: run, style: style, fontSize: fontSize),
                .foregroundColor: color,
            ]
            if run.isUnderlined {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if run.isStruckThrough {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            // A step that grows with the text, so the edge reads the same on
            // a small picture and a large one.
            let step = max(1, fontSize * 0.06)
            switch style.edge {
            case .none:
                break
            case .uniform:
                // Negative fills and outlines; the width is a percentage of
                // the font size.
                attributes[.strokeColor] = UIColor.black
                attributes[.strokeWidth] = -6
            case .dropShadow:
                attributes[.shadow] = shadow(offset: CGSize(width: step, height: step), blur: step * 1.5)
            case .raised:
                attributes[.shadow] = shadow(offset: CGSize(width: 0, height: step), blur: 0)
            case .depressed:
                attributes[.shadow] = shadow(offset: CGSize(width: 0, height: -step), blur: 0)
            }
            return attributes
        }

        private static func font(for run: SubtitleTextRun, style: AetherCaptionStyle, fontSize: CGFloat) -> UIFont {
            var traits = style.fontDescriptor.symbolicTraits
            if run.isBold {
                traits.insert(.traitBold)
            }
            if run.isItalic {
                traits.insert(.traitItalic)
            }
            let descriptor = style.fontDescriptor.withSymbolicTraits(traits) ?? style.fontDescriptor
            return UIFont(descriptor: descriptor, size: fontSize)
        }

        private static func shadow(offset: CGSize, blur: CGFloat) -> NSShadow {
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black
            shadow.shadowOffset = offset
            shadow.shadowBlurRadius = blur
            return shadow
        }
    }
#endif
