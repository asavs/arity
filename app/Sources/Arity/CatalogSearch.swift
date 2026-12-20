import AppKit
import SwiftUI

struct CatalogSearch: NSViewRepresentable {
    @Binding var query: String
    @Binding var expanded: Bool

    static func startsSearch(_ characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.isDisjoint(with: [.command, .control, .function]),
              let characters else { return false }
        if characters.isEmpty { return modifiers.contains(.option) }
        return characters.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !(0xF700...0xF8FF).contains($0.value)
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "Find model"
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell = nil
        field.sendsSearchStringImmediately = true
        field.delegate = field
        field.onSearch = { query = $0 }
        field.onExpand = { expanded = true }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        if !expanded, field.currentEditor() != nil { field.abortEditing() }
        if field.currentEditor() == nil, field.stringValue != query { field.stringValue = query }
        field.isHidden = !expanded
        if expanded, !context.coordinator.wasExpanded, field.currentEditor() == nil {
            field.window?.makeFirstResponder(field)
        }
        context.coordinator.wasExpanded = expanded
    }

    final class Coordinator {
        var wasExpanded = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Field: NSSearchField, NSSearchFieldDelegate {
        var onSearch: ((String) -> Void)?
        var onExpand: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.isKeyWindow, window.attachedSheet == nil,
                      !(window.firstResponder is NSTextInputClient),
                      CatalogSearch.startsSearch(event.characters, modifiers: event.modifierFlags)
                else { return event }
                self.isHidden = false
                guard window.makeFirstResponder(self), let editor = self.currentEditor() else { return event }
                self.onExpand?()
                self.scrollToVisible(self.bounds)
                editor.keyDown(with: event)
                return nil
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            onSearch?(stringValue)
        }
    }
}
