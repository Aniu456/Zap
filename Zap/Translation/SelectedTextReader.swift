import ApplicationServices
import Foundation

enum SelectedTextReader {
    static func selection(in pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let focused = attribute(kAXFocusedUIElementAttribute, of: app),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard attribute(kAXSubroleAttribute, of: element) as? String != kAXSecureTextFieldSubrole else { return nil }
        if let text = attribute(kAXSelectedTextAttribute, of: element) as? String,
           TranslationInput.hasContent(text) { return text }

        // Some web views expose their selection through text markers only.
        for (selection, string) in [("AXSelectedTextMarkerRange", "AXStringForTextMarkerRange"),
                                    (kAXSelectedTextRangeAttribute, kAXStringForRangeParameterizedAttribute)] {
            guard let range = attribute(selection, of: element) else { continue }
            var value: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, string as CFString, range, &value) == .success,
               let text = value as? String, TranslationInput.hasContent(text) { return text }
        }
        return nil
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
