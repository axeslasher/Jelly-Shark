#if os(tvOS)
    import AetherEngine
    @testable import AetherEnginePlayback
    import Testing
    import UIKit

    /// The text the app draws for a subtitle AVKit does not, in the viewer's
    /// system caption style. What it looks like on a television is a device
    /// check; what is built from a cue and a style is checked here.
    @MainActor
    @Suite("Aether captions")
    struct AetherCaptionTests {
        private func style(
            cueColorWins: Bool = false,
            edge: AetherCaptionStyle.Edge = .none,
        ) -> AetherCaptionStyle {
            AetherCaptionStyle(
                fontDescriptor: UIFont.systemFont(ofSize: 10).fontDescriptor,
                relativeSize: 1,
                textColor: .white,
                cueColorWins: cueColorWins,
                lineBackground: UIColor.black.withAlphaComponent(0.5),
                window: nil,
                windowCornerRadius: 0,
                edge: edge,
            )
        }

        private func font(of line: NSAttributedString, at index: Int = 0) -> UIFont? {
            line.attribute(.font, at: index, effectiveRange: nil) as? UIFont
        }

        // MARK: - Lines

        @Test("A cue's own line breaks are kept, one drawn line each")
        func keepsAuthoredLineBreaks() {
            let lines = AetherCaptionText.lines(for: .text("First line\nSecond line"), style: style(), fontSize: 40)

            #expect(lines.map(\.string) == ["First line", "Second line"])
        }

        @Test("Blank lines are dropped, so no empty box is drawn")
        func dropsBlankLines() {
            let lines = AetherCaptionText.lines(for: .text("One\n\n  \nTwo"), style: style(), fontSize: 40)

            #expect(lines.map(\.string) == ["One", "Two"])
        }

        @Test("A styled run that spans a line break styles both lines")
        func richTextSplitsAcrossLines() {
            let runs = [
                SubtitleTextRun(text: "plain ", color: nil),
                SubtitleTextRun(text: "italic\nstill italic", color: nil, isItalic: true),
            ]
            let lines = AetherCaptionText.lines(for: .richText(runs), style: style(), fontSize: 40)

            #expect(lines.map(\.string) == ["plain italic", "still italic"])
            #expect(font(of: lines[0])?.fontDescriptor.symbolicTraits.contains(.traitItalic) == false)
            #expect(font(of: lines[0], at: 6)?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
            #expect(font(of: lines[1])?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
        }

        @Test("An image cue has no text lines")
        func imageCueHasNoLines() throws {
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            ))
            let image = try #require(context.makeImage())
            let cue = SubtitleImage(cgImage: image, position: .zero, canvasSize: .zero)

            #expect(AetherCaptionText.lines(for: .image(cue), style: style(), fontSize: 40).isEmpty)
        }

        // MARK: - Style

        @Test("Text is drawn at the layout's size in the viewer's colour")
        func usesStyleFontAndColor() {
            let attributes = AetherCaptionText.attributes(
                for: SubtitleTextRun(text: "x", color: nil),
                style: style(),
                fontSize: 54,
            )

            #expect((attributes[.font] as? UIFont)?.pointSize == 54)
            #expect(attributes[.foregroundColor] as? UIColor == .white)
            #expect(attributes[.shadow] == nil)
            #expect(attributes[.strokeWidth] == nil)
        }

        @Test("The file's colour is used only when the viewer's style lets the video override it")
        func cueColorFollowsTheSystemSetting() {
            let run = SubtitleTextRun(text: "x", color: SubtitleColor(r: 255, g: 0, b: 0))
            let kept = AetherCaptionText.attributes(for: run, style: style(cueColorWins: false), fontSize: 40)
            let overridden = AetherCaptionText.attributes(for: run, style: style(cueColorWins: true), fontSize: 40)

            #expect(kept[.foregroundColor] as? UIColor == .white)
            #expect(overridden[.foregroundColor] as? UIColor == UIColor(red: 1, green: 0, blue: 0, alpha: 1))
        }

        @Test("Bold, underline and strikethrough survive from the file")
        func keepsEmphasis() {
            let run = SubtitleTextRun(text: "x", color: nil, isBold: true, isUnderlined: true, isStruckThrough: true)
            let attributes = AetherCaptionText.attributes(for: run, style: style(), fontSize: 40)

            #expect((attributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)
            #expect(attributes[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)
            #expect(attributes[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue)
        }

        @Test("A font or size the file asks for is ignored: the viewer's style owns them")
        func ignoresFileFontAndSize() {
            let run = SubtitleTextRun(text: "x", color: nil, fontName: "Courier", fontSize: 48)
            let attributes = AetherCaptionText.attributes(for: run, style: style(), fontSize: 40)
            let font = attributes[.font] as? UIFont

            #expect(font?.pointSize == 40)
            #expect(font?.familyName != "Courier")
        }

        @Test("Each edge style the system offers is drawn", arguments: [
            AetherCaptionStyle.Edge.dropShadow, .raised, .depressed,
        ])
        func shadowEdges(edge: AetherCaptionStyle.Edge) {
            let attributes = AetherCaptionText.attributes(
                for: SubtitleTextRun(text: "x", color: nil),
                style: style(edge: edge),
                fontSize: 50,
            )

            #expect(attributes[.shadow] is NSShadow)
            #expect(attributes[.strokeWidth] == nil)
        }

        @Test("The uniform edge is an outline, with the fill kept")
        func uniformEdgeIsAnOutline() {
            let attributes = AetherCaptionText.attributes(
                for: SubtitleTextRun(text: "x", color: nil),
                style: style(edge: .uniform),
                fontSize: 50,
            )

            // Negative fills and strokes; positive would hollow the text out
            #expect((attributes[.strokeWidth] as? Int ?? 0) < 0)
            #expect(attributes[.shadow] == nil)
        }

        // MARK: - Layout

        @Test("Text is sized and placed against the picture, not the screen")
        func layoutFollowsThePicture() {
            // A 4:3 title pillarboxed on a 1920x1080 screen
            let picture = CGRect(x: 240, y: 0, width: 1440, height: 1080)
            let layout = AetherCaptionLayout(picture: picture, relativeSize: 1)

            #expect(layout.fontSize == 54)
            #expect(layout.centerX == 960)
            #expect(layout.maxWidth == 1296)
            #expect(layout.baseline < picture.maxY)
            #expect(layout.baseline > picture.maxY - picture.height * 0.1)
        }

        @Test("The viewer's text size scales the font")
        func layoutScalesWithRelativeSize() {
            let picture = CGRect(x: 0, y: 0, width: 1920, height: 1080)

            #expect(AetherCaptionLayout(picture: picture, relativeSize: 2).fontSize == 108)
            #expect(AetherCaptionLayout(picture: picture, relativeSize: 0.5).fontSize == 27)
        }

        @Test("A letterboxed picture keeps its text inside the picture")
        func layoutStaysInsideLetterbox() {
            // 2.39:1 on a 16:9 screen: bars above and below
            let picture = CGRect(x: 0, y: 138, width: 1920, height: 804)
            let layout = AetherCaptionLayout(picture: picture, relativeSize: 1)

            #expect(layout.baseline < picture.maxY)
            #expect(layout.fontSize == 40)
        }

        // MARK: - Image placement

        @Test("An image cue lands where the disc put it on a full-frame picture")
        func imageFrameOnFullFramePicture() {
            let picture = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let frame = AetherSubtitleOverlayView.frame(
                position: CGRect(x: 0.25, y: 0.8, width: 0.5, height: 0.1),
                canvasSize: CGSize(width: 1920, height: 1080),
                in: picture,
            )

            #expect(frame == CGRect(x: 480, y: 864, width: 960, height: 108))
        }

        @Test("On a cropped picture the canvas stays width-aligned and centred, so cues keep their place")
        func imageFrameOnCroppedPicture() {
            // A 1920x800 crop of a disc whose subtitle canvas is 1920x1080
            let picture = CGRect(x: 0, y: 140, width: 1920, height: 800)
            let frame = AetherSubtitleOverlayView.frame(
                position: CGRect(x: 0, y: 0.5, width: 1, height: 0.1),
                canvasSize: CGSize(width: 1920, height: 1080),
                in: picture,
            )

            // The canvas is 1080 tall centred on the picture: it starts at 0
            #expect(frame == CGRect(x: 0, y: 540, width: 1920, height: 108))
        }

        @Test("With no canvas size the picture itself is the canvas")
        func imageFrameWithoutCanvas() {
            let picture = CGRect(x: 100, y: 50, width: 1000, height: 500)
            let frame = AetherSubtitleOverlayView.frame(
                position: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.5),
                canvasSize: .zero,
                in: picture,
            )

            #expect(frame == CGRect(x: 200, y: 150, width: 500, height: 250))
        }

        // MARK: - Overlay

        @Test("The overlay draws a text cue while it is on screen and clears it after")
        func overlayShowsAndClearsText() {
            let overlay = AetherSubtitleOverlayView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let cue = SubtitleCue(id: 1, startTime: 10, endTime: 12, body: .text("Hello\nthere"))

            overlay.show([cue], at: 11)
            #expect(drawnLines(in: overlay) == ["Hello", "there"])

            overlay.show([cue], at: 13)
            #expect(drawnLines(in: overlay).isEmpty)
        }

        @Test("While AVKit draws the track the overlay draws no text, so no line appears twice")
        func overlayLeavesTextToAVKit() {
            let overlay = AetherSubtitleOverlayView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let cue = SubtitleCue(id: 1, startTime: 10, endTime: 12, body: .text("Hello"))
            var avKitDraws = true
            overlay.drawsText = { !avKitDraws }

            overlay.show([cue], at: 11)
            #expect(drawnLines(in: overlay).isEmpty)

            // The same cue, still on screen, once the app takes the track over
            avKitDraws = false
            overlay.show([cue], at: 11.5)
            #expect(drawnLines(in: overlay) == ["Hello"])
        }

        @Test("A later cue stacks above an earlier one that is still on screen")
        func overlayStacksLaterCueAbove() {
            let overlay = AetherSubtitleOverlayView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let first = SubtitleCue(id: 1, startTime: 10, endTime: 14, body: .text("First"))
            let second = SubtitleCue(id: 2, startTime: 11, endTime: 14, body: .text("Second"))

            overlay.show([first, second], at: 12)

            #expect(drawnLines(in: overlay) == ["Second", "First"])
        }

        @Test("Text stays inside the picture the overlay is told about")
        func overlayKeepsTextInsidePicture() {
            let overlay = AetherSubtitleOverlayView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let picture = CGRect(x: 240, y: 0, width: 1440, height: 1080)
            overlay.videoRect = { picture }
            let long = String(repeating: "A long line of dialogue that has to wrap. ", count: 6)

            overlay.show([SubtitleCue(id: 1, startTime: 0, endTime: 5, body: .text(long))], at: 1)

            let labels = overlay.subviews.compactMap { $0 as? UILabel }
            #expect(!labels.isEmpty)
            for label in labels {
                #expect(picture.contains(label.frame))
            }
        }

        /// The text lines on screen, top to bottom.
        private func drawnLines(in overlay: AetherSubtitleOverlayView) -> [String] {
            overlay.subviews
                .compactMap { $0 as? UILabel }
                .sorted { $0.frame.minY < $1.frame.minY }
                .compactMap { $0.attributedText?.string }
        }
    }
#endif
