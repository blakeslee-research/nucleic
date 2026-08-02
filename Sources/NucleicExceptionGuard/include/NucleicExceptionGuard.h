#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`, catching any Objective-C exception it raises. Returns the caught
/// exception, or nil if the block completed normally.
///
/// Swift cannot catch NSException at all, and an exception that unwinds through AppKit's
/// layout machinery is unconditionally fatal (`+[NSApplication _crashOnException:]`) — so
/// the only way to survive a throwing AppKit call is to make that call from Swift through
/// this shim, outside any layout pass. Exists for `GuardedPopover`, which uses it to keep
/// a macOS 27 beta ViewBridge assertion (a stale autofill NSRemoteView observing every
/// window-order notification) from taking the app down when a popover opens.
NSException *_Nullable NUCCatchException(void (NS_NOESCAPE ^block)(void));

NS_ASSUME_NONNULL_END
