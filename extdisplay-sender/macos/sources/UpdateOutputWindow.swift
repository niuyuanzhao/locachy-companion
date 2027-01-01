// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

struct UpdateOutputText {
    struct Edit: Equatable {
        let removeTail: Int // UTF-16, like NSTextStorage's ranges.
        let append: String
    }

    private enum Escape { case none, introducer, intermediate, csi, osc, string, terminator }
    private var escape = Escape.none
    private var carriageReturn = false
    private var droppingLine = false
    private var lineLength = 0
    private var lineBytes = 0
    private var bytes = 0
    let limit: Int
    var needsTrim: Bool { bytes > limit }

    init(limit: Int = 1024 * 1024) { self.limit = limit }

    mutating func consume(_ chunk: String) -> Edit {
        var finished = "", line = ""
        var removed = 0
        for scalar in chunk.unicodeScalars {
            guard visible(scalar.value) else { continue }
            switch scalar {
            case "\r": carriageReturn = true
            case "\n":
                finished += line
                if !droppingLine { finished.append("\n") }
                line.removeAll(keepingCapacity: true)
                lineLength = 0
                lineBytes = 0
                carriageReturn = false
                droppingLine = false
            default:
                if carriageReturn {
                    removed += lineLength
                    bytes -= lineBytes
                    lineLength = 0
                    lineBytes = 0
                    line.removeAll(keepingCapacity: true)
                    carriageReturn = false
                    droppingLine = false
                }
                if !droppingLine { line.unicodeScalars.append(scalar) }
            }
        }
        lineLength += line.utf16.count
        let added = line.utf8.count
        lineBytes += added
        bytes += finished.utf8.count + added
        return Edit(removeTail: removed, append: finished + line)
    }

    // A quarter at once: each cut at the top lays the whole text out again.
    mutating func discardPrefix(in text: NSString) -> Int {
        var end = 0
        while bytes > limit - limit / 4 {
            let newline = text.range(of: "\n", options: .literal, range: NSRange(location: end, length: text.length - end))
            guard newline.location != NSNotFound else {
                // A single line can exceed the limit; do not show its remaining suffix.
                droppingLine = true
                lineLength = 0
                lineBytes = 0
                bytes = 0
                return text.length
            }
            let next = NSMaxRange(newline)
            bytes -= text.substring(with: NSRange(location: end, length: next - end)).utf8.count
            end = next
        }
        return end
    }

    private mutating func visible(_ code: UInt32) -> Bool {
        if escape != .none {
            switch (escape, code) {
            case (_, 0x18), (_, 0x1A), (_, 0x9C), (.osc, 0x07), (.terminator, 0x5C): escape = .none
            case (.osc, 0x1B), (.string, 0x1B): escape = .terminator
            case (_, 0x1B): escape = .introducer
            case (.introducer, 0x5B): escape = .csi
            case (.introducer, 0x5D): escape = .osc
            case (.introducer, 0x50), (.introducer, 0x58), (.introducer, 0x5E), (.introducer, 0x5F): escape = .string
            case (.introducer, 0x20...0x2F): escape = .intermediate
            case (.introducer, 0x30...0x7E), (.intermediate, 0x30...0x7E), (.csi, 0x40...0x7E): escape = .none
            case (.terminator, _): escape = .string
            default: break
            }
            return false
        }
        switch code {
        case 0x1B: escape = .introducer
        case 0x9B: escape = .csi
        case 0x9D: escape = .osc
        case 0x90, 0x98, 0x9E, 0x9F: escape = .string
        case 0x09, 0x0A, 0x0D: return true
        case 0...0x1F, 0x7F...0x9F: break
        default: return true
        }
        return false
    }
}

final class UpdateOutputWindow: NSWindow, NSWindowDelegate {
    var onClosed: (() -> Void)?
    private let scroll = NSTextView.scrollableTextView()
    private var textView: NSTextView { scroll.documentView as! NSTextView }
    private let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    private var output = UpdateOutputText()

    init(name: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 680, height: 410),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        title = "\(name) — Update Output"
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingIdentifier = "UpdateOutput"
        tabbingMode = .preferred
        delegate = self
        scroll.borderType = .bezelBorder
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = font
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.layoutManager?.allowsNonContiguousLayout = true
        contentView = scroll
        initialFirstResponder = textView
        center()
    }

    func append(start: Bool, text: String) {
        guard let storage = textView.textStorage else { return }
        let oldLength = storage.length
        let visible = scroll.documentVisibleRect
        let atEnd = visible.maxY >= textView.bounds.maxY - 4
        if start { output = UpdateOutputText() }
        let edit = output.consume(text)
        let remove = start ? oldLength : edit.removeTail
        guard remove != 0 || !edit.append.isEmpty else { return }

        // When trimming the top, keep the first visible row in place if it survives.
        let anchor = !atEnd && !start && output.needsTrim ? scrollAnchor(at: visible.origin) : nil
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: oldLength - remove, length: remove),
                                  with: NSAttributedString(string: edit.append, attributes: [.font: font, .foregroundColor: NSColor.textColor]))
        let dropped = output.needsTrim ? output.discardPrefix(in: storage.mutableString) : 0
        if dropped != 0 { storage.deleteCharacters(in: NSRange(location: 0, length: dropped)) }
        storage.endEditing()

        var point = visible.origin
        if atEnd {
            textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
            point.y = max(0, textView.bounds.maxY - visible.height)
        } else if dropped != 0 {
            point.y = 0
            if let (index, offset) = anchor, index >= dropped, index - dropped < storage.length,
               let layout = textView.layoutManager {
                let index = index - dropped
                layout.ensureLayout(forCharacterRange: NSRange(location: index, length: 1))
                let glyph = layout.glyphIndexForCharacter(at: index)
                point.y = textView.textContainerOrigin.y + layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + offset
            }
        } else {
            return
        }
        let clip = scroll.contentView
        let bounds = NSRect(origin: point, size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func scrollAnchor(at point: NSPoint) -> (Int, CGFloat)? {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
        let y = point.y - textView.textContainerOrigin.y
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
        guard glyph < layout.numberOfGlyphs else { return nil }
        let row = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (layout.characterIndexForGlyph(at: glyph), y - row.minY)
    }

    func windowWillClose(_ notification: Notification) { onClosed?() }
}
