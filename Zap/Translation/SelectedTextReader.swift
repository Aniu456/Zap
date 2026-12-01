import ApplicationServices
import Foundation

enum SelectedTextReader {
    struct Snapshot: Sendable {
        var text: String
        /// Accessibility bounds: top-left origin on the main display, y downward.
        /// Nil when the focused element will not report a rectangle.
        var axBounds: CGRect?
    }

    static func selection(in pid: pid_t) -> Snapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let focused = attribute(kAXFocusedUIElementAttribute, of: app),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard attribute(kAXSubroleAttribute, of: element) as? String != kAXSecureTextFieldSubrole else { return nil }

        let direct = attribute(kAXSelectedTextAttribute, of: element) as? String
        let range = attribute(kAXSelectedTextRangeAttribute, of: element)
        if let direct, TranslationInput.hasContent(direct) {
            if let range, let rect = rect(kAXBoundsForRangeParameterizedAttribute as CFString, range: range, of: element) {
                return Snapshot(text: direct, axBounds: rect)
            }
            // Web views often expose a rectangle only for a text-marker range.
            if let marker = attribute("AXSelectedTextMarkerRange", of: element),
               let rect = rect("AXBoundsForTextMarkerRange" as CFString, range: marker, of: element) {
                return Snapshot(text: direct, axBounds: rect)
            }
            return Snapshot(text: direct, axBounds: nil)
        }

        if let marker = attribute("AXSelectedTextMarkerRange", of: element),
           let text = string("AXStringForTextMarkerRange" as CFString, range: marker, of: element) {
            return Snapshot(text: text, axBounds: rect("AXBoundsForTextMarkerRange" as CFString, range: marker, of: element))
        }
        if let range, let text = string(kAXStringForRangeParameterizedAttribute as CFString, range: range, of: element) {
            return Snapshot(text: text, axBounds: rect(kAXBoundsForRangeParameterizedAttribute as CFString, range: range, of: element))
        }
        return nil
    }

    private static func string(_ name: CFString, range: CFTypeRef, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name, range, &value) == .success,
              let text = value as? String, TranslationInput.hasContent(text) else { return nil }
        return text
    }

    private static func rect(_ name: CFString, range: CFTypeRef, of element: AXUIElement) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name, range, &value) == .success,
              let value else { return nil }
        return rect(from: value)
    }

    private static func rect(from value: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else { return nil }
        guard rect.width > 0, rect.height > 0, rect.origin.x.isFinite, rect.origin.y.isFinite else { return nil }
        return rect
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
