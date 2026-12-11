import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PastedPhoto: Identifiable {
    let id: UUID
    let url: URL
    let width: Int
    let height: Int

    static func clipboardImages(_ pasteboard: NSPasteboard) -> [Data] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [NSURL] ?? []
        let imageFiles: [Data] = urls.compactMap { value in
            let url = value as URL
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let format = UTType(filenameExtension: url.pathExtension), format.conforms(to: .image)
            else { return nil }
            return try? Data(contentsOf: url)
        }
        if !imageFiles.isEmpty { return imageFiles }
        return (pasteboard.pasteboardItems ?? []).compactMap { item in
            let preferred: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier)]
            let alternatives = item.types.filter { PastedPhoto.isImageType($0) && !preferred.contains($0) }
            return (preferred + alternatives).lazy.compactMap { rawType in item.data(forType: rawType) }.first
        }
    }

    static func isImageType(_ type: NSPasteboard.PasteboardType) -> Bool {
        UTType(type.rawValue)?.conforms(to: .image) == true
    }

    static func prepare(_ rawImages: [Data], into directory: URL) throws -> [PastedPhoto] {
        let sources = rawImages.compactMap { CGImageSourceCreateWithData($0 as CFData, nil) }
        guard !sources.isEmpty else { return [] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return sources.compactMap { source in
            let id = UUID()
            let url = directory.appending(path: "\(id.uuidString).jpg")
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560
            ] as CFDictionary) else { return nil }

            let width = image.width, height = image.height
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            canvas.fill(rect)
            canvas.draw(image, in: rect)
            guard let flattened = canvas.makeImage(),
                  let encoder = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(encoder, flattened, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
            guard CGImageDestinationFinalize(encoder) else { return nil }
            return PastedPhoto(id: id, url: url, width: width, height: height)
        }
    }
}

enum ComposerReturn: Equatable {
    case system, newline, send

    static func resolve(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, markedText: Bool) -> Self {
        guard keyCode == 36 || keyCode == 76, !markedText else { return .system }
        let keys = modifiers.intersection([.shift, .command, .control, .option])
        if keys == .shift { return .newline }
        if keys.isEmpty || keys == .command { return .send }
        return .system
    }
}

final class MessageTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onImagePaste: ((NSPasteboard) -> Bool)?
    var onSuggestionKey: ((UInt16) -> Bool)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if !hasMarkedText(), modifiers.isEmpty, onSuggestionKey?(event.keyCode) == true { return }
        switch ComposerReturn.resolve(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                      markedText: hasMarkedText()) {
        case .send: onSubmit?()
        case .newline: insertNewlineIgnoringFieldEditor(nil)
        case .system: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let keys = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if keys == .command && event.charactersIgnoringModifiers?.lowercased() == "v" {
            paste(nil)
            return true
        }
        if keys == .command &&
            ComposerReturn.resolve(keyCode: event.keyCode, modifiers: keys, markedText: hasMarkedText()) == .send {
            onSubmit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        if onImagePaste?(.general) != true { super.paste(sender) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable {
            let types = NSPasteboard.general.types ?? []
            if types.contains(where: { $0 == .fileURL || PastedPhoto.isImageType($0) }) {
                return true
            }
        }
        return super.validateUserInterfaceItem(item)
    }
}

struct ComposerCaret: Equatable {
    let id = UUID()
    let location: Int
}

struct ChatComposer: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    let onSubmit: () -> Void
    let onImagePaste: (NSPasteboard) -> Bool
    let caret: ComposerCaret?
    let onSelection: (NSRange?) -> Void
    let onSuggestionKey: (UInt16) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let textView = MessageTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.drawsBackground = false
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 5, height: 7)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("输入消息")
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let appearance: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
        if scroll.appearance?.name != appearance { scroll.appearance = NSAppearance(named: appearance) }
        guard let view = scroll.documentView as? MessageTextView else { return }
        view.onImagePaste = onImagePaste
        view.onSuggestionKey = onSuggestionKey
        view.onSubmit = { [weak view, weak coordinator = context.coordinator] in
            guard let view, let coordinator else { return }
            if coordinator.parent.text != view.string { coordinator.parent.text = view.string }
            coordinator.parent.onSubmit()
        }
        let movement = caret.flatMap { $0.id != context.coordinator.lastCaret ? $0 : nil }
        if let movement { context.coordinator.lastCaret = movement.id }
        if view.string != text && !view.hasMarkedText() {
            let selection = view.selectedRange()
            view.string = text
            let length = (text as NSString).length
            let location = min(selection.location, length)
            view.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
        if let movement, !view.hasMarkedText() {
            let location = min(movement.location, (view.string as NSString).length)
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
                let boundedLocation = min(location, (view.string as NSString).length)
                view.setSelectedRange(NSRange(location: boundedLocation, length: 0))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposer
        var lastCaret: UUID?

        init(parent: ChatComposer) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            if let textView = notification.object as? NSTextView, !textView.hasMarkedText() {
                parent.text = textView.string
                publishCaret(textView)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            if let textView = notification.object as? NSTextView { publishCaret(textView) }
        }

        func textDidBeginEditing(_ notification: Notification) {
            if let textView = notification.object as? NSTextView { publishCaret(textView) }
        }

        private func publishCaret(_ view: NSTextView) {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, view.window?.firstResponder === view, !view.hasMarkedText() else { return }
                self.parent.onSelection(view.selectedRange())
            }
        }
    }
}
