#import <Foundation/Foundation.h>
#import "Headers/IMCoreBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// Runtime access to Apple's private Messages frameworks. Nothing here is
/// linked at build time, so a missing class or symbol degrades to nil / a
/// fallback value instead of failing the build or crashing at launch.

/// Private class by name (loads the frameworks on first use), or Nil.
Class _Nullable IMRuntimeClass(NSString *name);

/// Usage: [IMClass(IMChatRegistry) sharedInstance]
#define IMClass(name) IMRuntimeClass(@#name)

/// Value of an exported `NSString * const`, or the fallback.
NSString *IMRuntimeString(const char *symbol, NSString *fallback);

/// Listener capabilities the relay needs, OR-ed together.
unsigned int IMRuntimeListenerCapabilities(void);

/// Every known name for the "message received" notifications on this OS.
NSSet<NSString *> *IMRuntimeMessageNotificationNames(void);

NSString *IMRuntimeFileTransferGUIDAttribute(void);
NSString *IMRuntimeFilenameAttribute(void);

/// e.g. "macOS 14.5 (Build 23F79)"
NSString *RelayOSVersion(void);

/// dlopen status plus a checklist of the classes, symbols and selectors used.
NSDictionary *IMRuntimeProbeReport(void);

NS_ASSUME_NONNULL_END
