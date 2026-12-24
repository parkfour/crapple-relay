#import "IMCoreRuntime.h"
#import "RelayLogger.h"
#import <dlfcn.h>

static NSDictionary<NSString *, NSString *> *s_loadStatus = nil;

static void LoadFrameworks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableDictionary *status = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"IMFoundation", @"IMSharedUtilities", @"IMCore"]) {
            // These live in the dyld shared cache: dlopen finds them although no file exists
            // on disk. RTLD_GLOBAL lets Symbol() find their exports through RTLD_DEFAULT.
            NSString *path = [NSString stringWithFormat:@"/System/Library/PrivateFrameworks/%@.framework/%@", name, name];
            if (dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL)) {
                status[name] = @"loaded";
            } else {
                const char *reason = dlerror();
                status[name] = reason ? @(reason) : @"unknown dlopen error";
                NSLog(@"[ERROR] Could not load %@: %@", name, status[name]);
            }
        }
        s_loadStatus = [status copy];
    });
}

static void *Symbol(const char *name) {
    LoadFrameworks();
    return dlsym(RTLD_DEFAULT, name);
}

Class IMRuntimeClass(NSString *name) {
    LoadFrameworks();
    return NSClassFromString(name);
}

NSString *IMRuntimeString(const char *symbol, NSString *fallback) {
    void **address = Symbol(symbol);
    return (address && *address) ? (__bridge NSString *)*address : fallback;
}

#pragma mark - Constants

typedef struct { const char *symbol; unsigned int fallback; } ListenerCapability;

// Fallback bits follow the long-standing FZListenerCapabilities layout. They
// only matter if Apple stops exporting the symbols; --probe reports when it does.
static const ListenerCapability kCapabilities[] = {
    { "kFZListenerCapManageStatus",  1u << 0 },
    { "kFZListenerCapChats",         1u << 2 },
    { "kFZListenerCapFileTransfers", 1u << 8 },
    { "kFZListenerCapAccounts",      1u << 9 },
    { "kFZListenerCapSendMessages",  1u << 12 },
};
static const size_t kCapabilityCount = sizeof(kCapabilities) / sizeof(kCapabilities[0]);

unsigned int IMRuntimeListenerCapabilities(void) {
    unsigned int capabilities = 0;
    for (size_t i = 0; i < kCapabilityCount; i++) {
        const unsigned int *value = Symbol(kCapabilities[i].symbol);
        capabilities |= value ? *value : kCapabilities[i].fallback;
    }
    return capabilities;
}

static const char * const kNotificationSymbols[] = {
    "IMChatMessageReceivedNotification",
    "IMChatRegistryMessageReceivedNotification",
};
static const size_t kNotificationCount = sizeof(kNotificationSymbols) / sizeof(kNotificationSymbols[0]);

NSSet<NSString *> *IMRuntimeMessageNotificationNames(void) {
    NSMutableSet *names = [NSMutableSet set];
    for (size_t i = 0; i < kNotificationCount; i++) {
        NSString *symbol = @(kNotificationSymbols[i]);
        [names addObject:symbol];
        [names addObject:[@"__k" stringByAppendingString:symbol]];
        [names addObject:IMRuntimeString(kNotificationSymbols[i], symbol)];
    }
    return names;
}

NSString *IMRuntimeFileTransferGUIDAttribute(void) {
    return IMRuntimeString("IMFileTransferGUIDAttributeName", @"__kIMFileTransferGUIDAttributeName");
}

NSString *IMRuntimeFilenameAttribute(void) {
    return IMRuntimeString("IMFilenameAttributeName", @"__kIMFilenameAttributeName");
}

NSString *RelayOSVersion(void) {
    NSString *version = [[NSProcessInfo processInfo] operatingSystemVersionString];
    return [@"macOS " stringByAppendingString:[version stringByReplacingOccurrencesOfString:@"Version " withString:@""]];
}

#pragma mark - Diagnostics

static NSDictionary *SelectorChecklist(void) {
    // "+" class method, "-" instance method. Alternatives are listed together:
    // a missing one matters only if all of its alternatives are missing too.
    return @{
        @"IMDaemonController": @[
            @"+sharedController", @"+sharedInstance", @"-isConnected", @"-_listenerID",
            @"-addListenerID:capabilities:",
            @"-connectToDaemonWithLaunch:capabilities:blockUntilConnected:",
            @"-connectToDaemonWithLaunch:", @"-connectToDaemon", @"-blockUntilConnected"],
        @"IMAccountController": @[
            @"+sharedInstance", @"-activeAccounts", @"-activeIMessageAccount", @"-activeSMSAccount",
            @"-bestOperationalAccountForService:"],
        @"IMAccount": @[@"-serviceName", @"-isConnected", @"-login", @"-uniqueID", @"-imHandleWithID:"],
        @"IMService": @[@"+iMessageService", @"+smsService"],
        @"IMHandle": @[@"-ID"],
        @"IMChatRegistry": @[
            @"+sharedInstance", @"-allExistingChats", @"-numberOfExistingChats", @"-existingChatWithGUID:",
            @"-existingChatWithChatIdentifier:", @"-chatForIMHandle:", @"-chatWithHandle:"],
        @"IMChat": @[
            @"-guid", @"-chatIdentifier", @"-participants", @"-participantHandleIDs", @"-isGroupChat",
            @"-chatItems", @"-sendMessage:",
            @"-sendMessageAcknowledgment:forChatItem:withMessageSummaryInfo:",
            @"-sendMessageAcknowledgment:forChatItem:withAssociatedMessageInfo:",
            @"-sendMessageAcknowledgment:forChatItem:"],
        @"IMMessage": @[
            @"+instantMessageWithText:messageSubject:fileTransferGUIDs:flags:threadIdentifier:",
            @"+instantMessageWithText:messageSubject:fileTransferGUIDs:flags:balloonBundleID:payloadData:expressiveSendStyleID:",
            @"+instantMessageWithText:messageSubject:flags:threadIdentifier:",
            @"+instantMessageWithText:messageSubject:flags:",
            @"+instantMessageWithText:flags:threadIdentifier:",
            @"+instantMessageWithText:flags:",
            @"+instantMessageWithAssociatedMessageContent:flags:associatedMessageGUID:associatedMessageType:associatedMessageRange:messageSummaryInfo:threadIdentifier:",
            @"+instantMessageWithAssociatedMessageContent:associatedMessageGUID:associatedMessageType:associatedMessageRange:associatedMessageEmoji:messageSummaryInfo:threadIdentifier:"],
        @"IMFileTransferCenter": @[
            @"+sharedInstance", @"-guidForNewOutgoingTransferWithLocalURL:",
            @"-guidForNewOutgoingTransferWithLocalURL:useLegacyGuid:", @"-transferForGUID:",
            @"-registerTransferWithDaemon:"],
        @"IMFileTransfer": @[@"-setFilename:", @"-setMimeType:"],
        @"IMMessageAcknowledgmentStringHelper": @[
            @"+generateBackwardCompatibilityStringForMessageAcknowledgmentType:messageSummaryInfo:"],
        @"IMTapbackSender": @[
            @"-initWithTapback:chat:messageGUID:messagePartRange:messageSummaryInfo:threadIdentifier:", @"-send"],
        @"IMClassicTapback": @[@"-initWithAssociatedMessageType:"],
    };
}

NSDictionary *IMRuntimeProbeReport(void) {
    LoadFrameworks();
    
    NSMutableDictionary *symbols = [NSMutableDictionary dictionary];
    for (size_t i = 0; i < kCapabilityCount; i++) {
        symbols[@(kCapabilities[i].symbol)] = @(Symbol(kCapabilities[i].symbol) != NULL);
    }
    for (size_t i = 0; i < kNotificationCount; i++) {
        symbols[@(kNotificationSymbols[i])] = @(Symbol(kNotificationSymbols[i]) != NULL);
    }
    for (NSString *name in @[@"IMFileTransferGUIDAttributeName", @"IMFilenameAttributeName"]) {
        symbols[name] = @(Symbol(name.UTF8String) != NULL);
    }
    
    NSMutableDictionary *classes = [NSMutableDictionary dictionary];
    [SelectorChecklist() enumerateKeysAndObjectsUsingBlock:^(NSString *className, NSArray *entries, BOOL *stop) {
        Class cls = NSClassFromString(className);
        NSMutableDictionary *selectors = [NSMutableDictionary dictionary];
        for (NSString *entry in entries) {
            SEL sel = NSSelectorFromString([entry substringFromIndex:1]);
            BOOL present = [entry hasPrefix:@"+"] ? [cls respondsToSelector:sel] : [cls instancesRespondToSelector:sel];
            selectors[entry] = @(present);
        }
        classes[className] = @{ @"present": @(cls != Nil), @"selectors": selectors };
    }];
    
    return @{
        @"frameworks": s_loadStatus,
        @"symbols": symbols,
        @"classes": classes,
        @"listener_capabilities": [NSString stringWithFormat:@"0x%x", IMRuntimeListenerCapabilities()]
    };
}
