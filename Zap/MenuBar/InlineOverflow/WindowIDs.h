#ifndef ZAP_INLINE_OVERFLOW_WINDOW_IDS_H
#define ZAP_INLINE_OVERFLOW_WINDOW_IDS_H
#include <CoreGraphics/CoreGraphics.h>

// The public C API returns unboxed window IDs, not an array of CF objects.
// Keep the untyped pointer handling on the C side of the Swift bridge.
static inline CFArrayRef _Nullable ZapCopyWindowIDs(void) CF_RETURNS_RETAINED {
    return CGWindowListCreate(kCGWindowListOptionAll, kCGNullWindowID);
}

static inline CFArrayRef _Nullable ZapCopyVisibleWindowIDs(void) CF_RETURNS_RETAINED {
    return CGWindowListCreate(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
}

static inline CGWindowID ZapWindowIDAtIndex(CFArrayRef _Nonnull ids, CFIndex index) {
    return (CGWindowID)(uintptr_t)CFArrayGetValueAtIndex(ids, index);
}
#endif
