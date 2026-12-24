#import "IMServiceManager.h"
#import "RelayLogger.h"
#import "IMCoreRuntime.h"
#import "ChatDB.h"
#import <sys/stat.h>

@implementation IMServiceManager

+ (instancetype)sharedInstance {
    static IMServiceManager *s_instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_instance = [[IMServiceManager alloc] init];
    });
    return s_instance;
}

#pragma mark - Daemon Connection

- (nullable IMDaemonController *)daemonController {
    Class cls = IMClass(IMDaemonController);
    if ([cls respondsToSelector:@selector(sharedController)]) return [cls sharedController];
    if ([cls respondsToSelector:@selector(sharedInstance)]) return [cls sharedInstance];
    return nil;
}

- (BOOL)connectToDaemonWithListenerID:(NSString *)listenerID {
    IMDaemonController *dc = [self daemonController];
    if (!dc) {
        NSLog(@"[ERROR] IMDaemonController is unavailable on %@", RelayOSVersion());
        return NO;
    }
    
    unsigned int capabilities = IMRuntimeListenerCapabilities();
    if ([dc respondsToSelector:@selector(addListenerID:capabilities:)]) {
        [dc addListenerID:listenerID capabilities:capabilities];
    }
    
    if ([dc respondsToSelector:@selector(connectToDaemonWithLaunch:capabilities:blockUntilConnected:)]) {
        [dc connectToDaemonWithLaunch:YES capabilities:capabilities blockUntilConnected:YES];
    } else {
        if ([dc respondsToSelector:@selector(connectToDaemonWithLaunch:)]) {
            [dc connectToDaemonWithLaunch:YES];
        } else if ([dc respondsToSelector:@selector(connectToDaemon)]) {
            [dc connectToDaemon];
        } else {
            NSLog(@"[ERROR] IMDaemonController has no known connect method on %@", RelayOSVersion());
            return NO;
        }
        if ([dc respondsToSelector:@selector(blockUntilConnected)]) [dc blockUntilConnected];
    }
    
    // Initialize IMChatRegistry
    [IMClass(IMChatRegistry) sharedInstance];
    
    return [self isConnected];
}

- (BOOL)isConnected {
    IMDaemonController *dc = [self daemonController];
    return [dc respondsToSelector:@selector(isConnected)] && [dc isConnected];
}

- (NSString *)listenerID {
    IMDaemonController *dc = [self daemonController];
    return [dc respondsToSelector:@selector(_listenerID)] ? ([dc _listenerID] ?: @"") : @"";
}

#pragma mark - Account Management

- (NSArray<IMAccount *> *)activeAccounts {
    IMAccountController *ac = [IMClass(IMAccountController) sharedInstance];
    return [ac respondsToSelector:@selector(activeAccounts)] ? (ac.activeAccounts ?: @[]) : @[];
}

- (nullable IMAccount *)bestSendingAccount {
    IMAccountController *ac = [IMClass(IMAccountController) sharedInstance];
    
    for (IMAccount *acc in [self activeAccounts]) {
        if ([acc.serviceName isEqualToString:@"iMessage"] && acc.isConnected) {
            return acc;
        }
    }
    
    for (IMAccount *acc in [self activeAccounts]) {
        if ([acc.serviceName isEqualToString:@"iMessage"]) {
            return acc;
        }
    }
    
    if ([ac respondsToSelector:@selector(activeIMessageAccount)]) {
        IMAccount *imAccount = [ac activeIMessageAccount];
        if (imAccount) return imAccount;
    }
    
    Class serviceClass = IMClass(IMService);
    if ([serviceClass respondsToSelector:@selector(iMessageService)] &&
        [ac respondsToSelector:@selector(bestOperationalAccountForService:)]) {
        IMService *imService = [serviceClass iMessageService];
        IMAccount *operational = imService ? [ac bestOperationalAccountForService:imService] : nil;
        if (operational) return operational;
    }
    
    // No iMessage account: an SMS or RCS account can still send
    IMAccount *anyAccount = [self activeAccounts].firstObject;
    if (anyAccount) return anyAccount;
    
    return [ac respondsToSelector:@selector(activeSMSAccount)] ? [ac activeSMSAccount] : nil;
}

- (NSArray<NSDictionary *> *)accountsInfoList {
    NSMutableArray *accInfo = [NSMutableArray array];
    
    for (IMAccount *acc in [self activeAccounts]) {
        [accInfo addObject:@{
            @"login": acc.login ?: @"",
            @"service": acc.serviceName ?: @"",
            @"connected": @(acc.isConnected),
            @"uniqueID": acc.uniqueID ?: @""
        }];
    }
    return accInfo;
}

- (NSUInteger)activeAccountsCount {
    return [self activeAccounts].count;
}

#pragma mark - Chat Resolution

- (nullable IMChat *)existingChatForIdentifier:(NSString *)identifier {
    IMChatRegistry *registry = [IMClass(IMChatRegistry) sharedInstance];
    BOOL canUseGUID = [registry respondsToSelector:@selector(existingChatWithGUID:)];
    IMChat *chat = canUseGUID ? [registry existingChatWithGUID:identifier] : nil;
    if (!chat && [registry respondsToSelector:@selector(existingChatWithChatIdentifier:)]) {
        chat = [registry existingChatWithChatIdentifier:identifier];
    }
    if (chat || !canUseGUID) return chat;
    
    // chat.db knows the real GUID whatever service prefix this OS uses
    for (NSString *guid in [self chatGUIDsFromDatabaseForIdentifier:identifier]) {
        chat = [registry existingChatWithGUID:guid];
        if (chat) return chat;
    }
    
    for (NSString *guid in [IMServiceManager candidateChatGUIDsForIdentifier:identifier]) {
        chat = [registry existingChatWithGUID:guid];
        if (chat) return chat;
    }
    return nil;
}

/// "+1555" or "SMS;-;+1555" -> the same chat under every service prefix.
/// macOS 26 stores "any;-;..." where older releases name the service.
+ (NSArray<NSString *> *)candidateChatGUIDsForIdentifier:(NSString *)identifier {
    NSString *separator = [identifier hasPrefix:@"chat"] ? @";+;" : @";-;";
    NSString *address = identifier;
    for (NSString *candidate in @[@";-;", @";+;"]) {
        NSRange range = [identifier rangeOfString:candidate];
        if (range.location != NSNotFound) {
            separator = candidate;
            address = [identifier substringFromIndex:NSMaxRange(range)];
            break;
        }
    }
    
    NSMutableArray<NSString *> *guids = [NSMutableArray array];
    for (NSString *service in @[@"iMessage", @"SMS", @"RCS", @"any"]) {
        [guids addObject:[NSString stringWithFormat:@"%@%@%@", service, separator, address]];
    }
    return guids;
}

- (NSArray<NSString *> *)chatGUIDsFromDatabaseForIdentifier:(NSString *)identifier {
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) return @[];
    
    NSMutableArray<NSString *> *guids = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    const char *query = "SELECT guid FROM chat WHERE chat_identifier = ? ORDER BY ROWID DESC";
    if (sqlite3_prepare_v2(db, query, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, identifier.UTF8String, -1, SQLITE_TRANSIENT);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            NSString *guid = ChatDBString(stmt, 0);
            if (guid) [guids addObject:guid];
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return guids;
}

- (nullable IMChat *)resolveChatForRecipient:(nullable NSString *)recipient
                                    chatGUID:(nullable NSString *)chatGUID {
    IMChat *chat = chatGUID.length > 0 ? [self existingChatForIdentifier:chatGUID] : nil;
    if (chat || recipient.length == 0) return chat;
    
    chat = [self existingChatForIdentifier:recipient];
    if (chat) return chat;
    
    // No conversation yet: start one on the best available account
    IMAccount *account = [self bestSendingAccount];
    IMHandle *handle = [account respondsToSelector:@selector(imHandleWithID:)] ? [account imHandleWithID:recipient] : nil;
    if (!handle) return nil;
    
    IMChatRegistry *registry = [IMClass(IMChatRegistry) sharedInstance];
    if ([registry respondsToSelector:@selector(chatForIMHandle:)]) return [registry chatForIMHandle:handle];
    if ([registry respondsToSelector:@selector(chatWithHandle:)]) return [registry chatWithHandle:handle];
    NSLog(@"[ERROR] IMChatRegistry has no known method to create a chat on %@", RelayOSVersion());
    return nil;
}

- (NSArray<NSDictionary *> *)allChatsInfoList {
    IMChatRegistry *cr = [IMClass(IMChatRegistry) sharedInstance];
    NSArray<IMChat *> *allChats = [cr respondsToSelector:@selector(allExistingChats)] ? [cr allExistingChats] : @[];
    NSMutableArray *chatList = [NSMutableArray array];
    
    for (IMChat *chat in allChats) {
        NSString *guid = [chat respondsToSelector:@selector(guid)] ? (chat.guid ?: @"") : @"";
        NSString *ident = [chat respondsToSelector:@selector(chatIdentifier)] ? (chat.chatIdentifier ?: @"") : @"";
        NSString *dispName = [chat respondsToSelector:@selector(displayName)] ? (chat.displayName ?: @"") : @"";
        NSString *recip = ([chat respondsToSelector:@selector(recipient)] && chat.recipient) ? (chat.recipient.ID ?: @"") : @"";
        NSString *lastHandle = [chat respondsToSelector:@selector(lastAddressedHandleID)] ? ([chat lastAddressedHandleID] ?: @"") : @"";
        
        BOOL isGroup = NO;
        if ([chat respondsToSelector:@selector(isGroupChat)]) {
            isGroup = [chat isGroupChat];
        }
        if (!isGroup && ([guid containsString:@";+;"] || [ident hasPrefix:@"chat"])) {
            isGroup = YES;
        }
        
        NSArray<NSString *> *participants = [self participantsForChat:chat chatIdentifier:ident chatGUID:guid];
        if (participants.count == 0 && recip.length > 0) {
            participants = @[recip];
        }
        
        [chatList addObject:@{
            @"guid": guid,
            @"identifier": ident,
            @"is_group": @(isGroup),
            @"group_chat_id": isGroup ? ident : @"",
            @"displayName": dispName,
            @"group_name": dispName,
            @"recipient": recip,
            @"participants": participants ?: @[],
            @"last_addressed_handle": lastHandle
        }];
    }
    return chatList;
}

- (NSArray<NSString *> *)participantsForChat:(nullable IMChat *)chat
                              chatIdentifier:(nullable NSString *)chatIdent
                                    chatGUID:(nullable NSString *)chatGUID {
    NSMutableOrderedSet<NSString *> *set = [NSMutableOrderedSet orderedSet];
    
    // 1. Check IMChat participantHandleIDs
    if (chat && [chat respondsToSelector:@selector(participantHandleIDs)]) {
        id hIDs = [chat participantHandleIDs];
        if ([hIDs isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)hIDs) {
                if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
                    [set addObject:(NSString *)item];
                }
            }
        }
    }
    
    // 2. Check IMChat participants array of IMHandle
    if (chat && [chat respondsToSelector:@selector(participants)]) {
        id handles = [chat participants];
        if ([handles isKindOfClass:[NSArray class]]) {
            for (id h in (NSArray *)handles) {
                if ([h respondsToSelector:@selector(ID)]) {
                    NSString *hid = [h ID];
                    if (hid.length > 0) [set addObject:hid];
                }
            }
        }
    }
    
    // 3. Query SQLite chat.db for canonical participants (including inactive members)
    NSArray<NSString *> *dbParticipants = [self participantsFromDatabaseForChatIdentifier:chatIdent chatGUID:chatGUID];
    for (NSString *p in dbParticipants) {
        if (p.length > 0) {
            [set addObject:p];
        }
    }
    
    return [set array];
}

- (NSArray<NSString *> *)participantsFromDatabaseForChatIdentifier:(nullable NSString *)chatIdent
                                                          chatGUID:(nullable NSString *)chatGUID {
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) return @[];
    
    NSMutableArray *results = [NSMutableArray array];
    const char *query = "SELECT DISTINCT h.id FROM chat_handle_join chj "
                        "JOIN handle h ON chj.handle_id = h.ROWID "
                        "JOIN chat c ON chj.chat_id = c.ROWID "
                        "WHERE c.chat_identifier = ? OR c.guid = ? "
                        "ORDER BY h.ROWID ASC";
    
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, query, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_text(stmt, 1, chatIdent ? [chatIdent UTF8String] : "", -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(stmt, 2, chatGUID ? [chatGUID UTF8String] : "", -1, SQLITE_TRANSIENT);
        
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *handleIdC = (const char *)sqlite3_column_text(stmt, 0);
            if (handleIdC) {
                [results addObject:[NSString stringWithUTF8String:handleIdC]];
            }
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return results;
}

- (NSUInteger)totalChatsCount {
    IMChatRegistry *registry = [IMClass(IMChatRegistry) sharedInstance];
    return [registry respondsToSelector:@selector(numberOfExistingChats)] ? [registry numberOfExistingChats] : 0;
}

#pragma mark - Outbound Messaging

static const NSTimeInterval kStagedFileLifetime = 7 * 24 * 60 * 60;

/// Directory imagent's sandbox can read. NSTemporaryDirectory() is not one on
/// macOS 13+, so it is only the fallback when Messages' own folder is off limits.
- (NSString *)attachmentStagingDirectory {
    NSString *dir = [@"~/Library/Messages/Attachments/crapple-relay-staging" stringByExpandingTildeInPath];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error] ||
        ![[NSFileManager defaultManager] isWritableFileAtPath:dir]) {
        NSLog(@"[WARNING] Cannot stage attachments in %@ (%@); is Full Disk Access granted? Using the temporary directory, which imagent may not be able to read.",
              dir, error.localizedDescription ?: @"not writable");
        return NSTemporaryDirectory();
    }
    [self removeStaleStagedFilesInDirectory:dir];
    return dir;
}

/// chat.db may keep pointing at a staged file after it is sent, so files stay
/// for a week: long past any upload retry, short enough not to pile up.
- (void)removeStaleStagedFilesInDirectory:(NSString *)dir {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDate *modified = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (modified && -modified.timeIntervalSinceNow > kStagedFileLifetime) {
            [fm removeItemAtPath:path error:nil];
        }
    }
}

- (nullable NSString *)outgoingTransferGUIDForURL:(NSURL *)fileURL center:(IMFileTransferCenter *)center {
    if ([center respondsToSelector:@selector(guidForNewOutgoingTransferWithLocalURL:)]) {
        return [center guidForNewOutgoingTransferWithLocalURL:fileURL];
    }
    if ([center respondsToSelector:@selector(guidForNewOutgoingTransferWithLocalURL:useLegacyGuid:)]) {
        return [center guidForNewOutgoingTransferWithLocalURL:fileURL useLegacyGuid:NO];
    }
    NSLog(@"[ERROR] IMFileTransferCenter has no known outgoing transfer method on %@", RelayOSVersion());
    return nil;
}

- (nullable NSString *)registerFileTransferWithData:(NSData *)data
                                           filename:(nullable NSString *)filename
                                           mimeType:(nullable NSString *)mimeType
                                      savedFilename:(NSString * _Nullable * _Nullable)outFilename
                                              error:(NSError **)error {
    NSString *cleanName = nil;
    if (filename && filename.length > 0) {
        cleanName = [filename lastPathComponent];
    }
    if (!cleanName || cleanName.length == 0) {
        NSString *ext = @"bin";
        if (mimeType) {
            if ([mimeType containsString:@"jpeg"] || [mimeType containsString:@"jpg"]) ext = @"jpg";
            else if ([mimeType containsString:@"png"]) ext = @"png";
            else if ([mimeType containsString:@"gif"]) ext = @"gif";
            else if ([mimeType containsString:@"pdf"]) ext = @"pdf";
            else if ([mimeType containsString:@"mp4"]) ext = @"mp4";
            else if ([mimeType containsString:@"quicktime"] || [mimeType containsString:@"mov"]) ext = @"mov";
            else if ([mimeType containsString:@"m4a"] || [mimeType containsString:@"aac"]) ext = @"m4a";
            else if ([mimeType containsString:@"mp3"]) ext = @"mp3";
        }
        cleanName = [NSString stringWithFormat:@"attachment.%@", ext];
    }
    
    if (outFilename) *outFilename = cleanName;
    
    NSString *uniqueName = [NSString stringWithFormat:@"%@_%@", [[NSUUID UUID] UUIDString], cleanName];
    NSString *stagedPath = [[self attachmentStagingDirectory] stringByAppendingPathComponent:uniqueName];
    
    if (![data writeToFile:stagedPath atomically:YES]) {
        if (error) {
            *error = [NSError errorWithDomain:@"IMServiceManager" code:101 userInfo:@{NSLocalizedDescriptionKey: @"Failed to write attachment to staging directory"}];
        }
        return nil;
    }
    
    chmod([stagedPath fileSystemRepresentation], 0644);
    
    NSURL *fileURL = [NSURL fileURLWithPath:stagedPath];
    IMFileTransferCenter *transferCenter = [IMClass(IMFileTransferCenter) sharedInstance];
    NSString *transferGUID = [self outgoingTransferGUIDForURL:fileURL center:transferCenter];
    if (!transferGUID || transferGUID.length == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:stagedPath error:nil];
        if (error) {
            *error = [NSError errorWithDomain:@"IMServiceManager" code:102 userInfo:@{NSLocalizedDescriptionKey: @"IMFileTransferCenter failed to generate transfer GUID"}];
        }
        return nil;
    }
    
    IMFileTransfer *transfer = [transferCenter respondsToSelector:@selector(transferForGUID:)] ? [transferCenter transferForGUID:transferGUID] : nil;
    if (cleanName && [transfer respondsToSelector:@selector(setFilename:)]) {
        [transfer setFilename:cleanName];
    }
    if (mimeType && [transfer respondsToSelector:@selector(setMimeType:)]) {
        [transfer setMimeType:mimeType];
    }
    
    if ([transferCenter respondsToSelector:@selector(registerTransferWithDaemon:)]) {
        [transferCenter registerTransferWithDaemon:transferGUID];
    } else {
        NSLog(@"[WARNING] registerTransferWithDaemon: is unavailable; the attachment may not upload");
    }
    return transferGUID;
}

/// Builds a message with the best factory this OS offers. Never silently drops
/// an attachment: with transfer GUIDs only factories that carry them are used.
- (nullable IMMessage *)messageWithText:(NSAttributedString *)text
                                subject:(nullable NSAttributedString *)subject
                          transferGUIDs:(nullable NSArray<NSString *> *)transferGUIDs
                               threadID:(nullable NSString *)threadID {
    static const NSUInteger flags = 0x5;
    Class cls = IMClass(IMMessage);
    
    if (transferGUIDs.count > 0) {
        if ([cls respondsToSelector:@selector(instantMessageWithText:messageSubject:fileTransferGUIDs:flags:threadIdentifier:)]) {
            return [cls instantMessageWithText:text messageSubject:subject fileTransferGUIDs:transferGUIDs flags:flags threadIdentifier:threadID];
        }
        if ([cls respondsToSelector:@selector(instantMessageWithText:messageSubject:fileTransferGUIDs:flags:balloonBundleID:payloadData:expressiveSendStyleID:)]) {
            if (threadID) NSLog(@"[WARNING] This macOS cannot thread attachments; sending outside the thread");
            return [cls instantMessageWithText:text messageSubject:subject fileTransferGUIDs:transferGUIDs flags:flags balloonBundleID:nil payloadData:nil expressiveSendStyleID:nil];
        }
        NSLog(@"[ERROR] IMMessage has no known factory for attachments on %@", RelayOSVersion());
        return nil;
    }
    
    if ([cls respondsToSelector:@selector(instantMessageWithText:messageSubject:flags:threadIdentifier:)]) {
        return [cls instantMessageWithText:text messageSubject:subject flags:flags threadIdentifier:threadID];
    }
    if ([cls respondsToSelector:@selector(instantMessageWithText:messageSubject:fileTransferGUIDs:flags:threadIdentifier:)]) {
        return [cls instantMessageWithText:text messageSubject:subject fileTransferGUIDs:nil flags:flags threadIdentifier:threadID];
    }
    
    // The remaining factories each lose something, so keep whichever was asked for
    if (threadID && [cls respondsToSelector:@selector(instantMessageWithText:flags:threadIdentifier:)]) {
        if (subject) NSLog(@"[WARNING] This macOS cannot thread a message with a subject; sending without the subject");
        return [cls instantMessageWithText:text flags:flags threadIdentifier:threadID];
    }
    if (threadID) NSLog(@"[WARNING] This macOS cannot thread the message; sending outside the thread");
    if ([cls respondsToSelector:@selector(instantMessageWithText:messageSubject:flags:)]) {
        return [cls instantMessageWithText:text messageSubject:subject flags:flags];
    }
    if (subject) NSLog(@"[WARNING] This macOS cannot send a subject; sending without it");
    if ([cls respondsToSelector:@selector(instantMessageWithText:flags:)]) {
        return [cls instantMessageWithText:text flags:flags];
    }
    NSLog(@"[ERROR] IMMessage has no known factory on %@", RelayOSVersion());
    return nil;
}

- (nullable IMMessage *)sendMessageToChat:(IMChat *)chat
                                     text:(nullable NSString *)text
                                  subject:(nullable NSString *)subject
                             transferGUID:(nullable NSString *)transferGUID
                            cleanFilename:(nullable NSString *)cleanFilename
                                 threadID:(nullable NSString *)threadID
                                    error:(NSError **)error {
    NSMutableAttributedString *attrText = nil;
    NSArray<NSString *> *fileTransferGUIDs = nil;
    
    if (transferGUID) {
        unichar attachChar = 0xFFFC;
        NSString *attachStr = [NSString stringWithCharacters:&attachChar length:1];
        attrText = [[NSMutableAttributedString alloc] initWithString:attachStr];
        [attrText addAttribute:IMRuntimeFileTransferGUIDAttribute() value:transferGUID range:NSMakeRange(0, 1)];
        if (cleanFilename) {
            [attrText addAttribute:IMRuntimeFilenameAttribute() value:cleanFilename range:NSMakeRange(0, 1)];
        }
        
        if (text && text.length > 0) {
            NSAttributedString *textPart = [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"\n%@", text]];
            [attrText appendAttributedString:textPart];
        }
        fileTransferGUIDs = @[transferGUID];
    } else {
        attrText = [[NSMutableAttributedString alloc] initWithString:text ?: @""];
    }
    
    NSAttributedString *attrSubject = subject ? [[NSAttributedString alloc] initWithString:subject] : nil;
    IMMessage *message = [self messageWithText:attrText subject:attrSubject transferGUIDs:fileTransferGUIDs threadID:threadID];
    
    if (!message) {
        if (error) {
            *error = [NSError errorWithDomain:@"IMServiceManager" code:103 userInfo:@{NSLocalizedDescriptionKey: @"Failed to instantiate IMMessage"}];
        }
        return nil;
    }
    
    [chat sendMessage:message];
    return message;
}

#pragma mark - Tapbacks / Reactions

+ (int64_t)parseTapbackType:(id)tapbackVal isRemoval:(BOOL *)isRemovalOut {
    if (isRemovalOut) *isRemovalOut = NO;
    if (!tapbackVal) return 0;
    
    if ([tapbackVal isKindOfClass:[NSNumber class]]) {
        long long val = [tapbackVal longLongValue];
        if (val >= 2000 && val <= 2005) {
            return val;
        }
        if (val >= 3000 && val <= 3005) {
            if (isRemovalOut) *isRemovalOut = YES;
            return val;
        }
        if (val >= 0 && val <= 5) {
            return 2000 + val;
        }
        return 0;
    }
    
    if (![tapbackVal isKindOfClass:[NSString class]]) return 0;
    
    NSString *clean = [[(NSString *)tapbackVal stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    
    NSScanner *scanner = [NSScanner scannerWithString:clean];
    long long intVal = 0;
    if ([scanner scanLongLong:&intVal] && [scanner isAtEnd]) {
        if (intVal >= 2000 && intVal <= 2005) {
            return intVal;
        }
        if (intVal >= 3000 && intVal <= 3005) {
            if (isRemovalOut) *isRemovalOut = YES;
            return intVal;
        }
        if (intVal >= 0 && intVal <= 5) {
            return 2000 + intVal;
        }
    }
    
    BOOL isRemoval = NO;
    if ([clean hasPrefix:@"remove "] || [clean hasPrefix:@"remove_"] || [clean hasPrefix:@"remove-"]) {
        isRemoval = YES;
        clean = [clean substringFromIndex:7];
    } else if ([clean hasPrefix:@"un"] && clean.length > 2) {
        isRemoval = YES;
        clean = [clean substringFromIndex:2];
    } else if ([clean hasPrefix:@"-"]) {
        isRemoval = YES;
        clean = [clean substringFromIndex:1];
    }
    if (isRemovalOut && isRemoval) *isRemovalOut = YES;
    
    int64_t base = 0;
    if ([clean isEqualToString:@"love"] || [clean isEqualToString:@"heart"] || [clean isEqualToString:@"loved"]) {
        base = 2000;
    } else if ([clean isEqualToString:@"like"] || [clean isEqualToString:@"thumbsup"] || [clean isEqualToString:@"thumbs_up"] || [clean isEqualToString:@"thumbs-up"] || [clean isEqualToString:@"thumbup"] || [clean isEqualToString:@"liked"]) {
        base = 2001;
    } else if ([clean isEqualToString:@"dislike"] || [clean isEqualToString:@"thumbsdown"] || [clean isEqualToString:@"thumbs_down"] || [clean isEqualToString:@"thumbs-down"] || [clean isEqualToString:@"thumbdown"] || [clean isEqualToString:@"disliked"]) {
        base = 2002;
    } else if ([clean isEqualToString:@"laugh"] || [clean isEqualToString:@"haha"] || [clean isEqualToString:@"ha"] || [clean isEqualToString:@"laughed"]) {
        base = 2003;
    } else if ([clean isEqualToString:@"emphasize"] || [clean isEqualToString:@"exclamation"] || [clean isEqualToString:@"exclaim"] || [clean isEqualToString:@"!"] || [clean isEqualToString:@"!!"] || [clean isEqualToString:@"emphasized"]) {
        base = 2004;
    } else if ([clean isEqualToString:@"question"] || [clean isEqualToString:@"questionmark"] || [clean isEqualToString:@"question_mark"] || [clean isEqualToString:@"?"] || [clean isEqualToString:@"questioned"]) {
        base = 2005;
    }
    
    if (base == 0) return 0;
    return isRemoval ? (base + 1000) : base;
}

+ (NSString *)nameForTapbackType:(int64_t)type {
    switch (type) {
        case 2000: return @"Love";
        case 2001: return @"Like";
        case 2002: return @"Dislike";
        case 2003: return @"Laugh";
        case 2004: return @"Emphasize";
        case 2005: return @"Question";
        case 3000: return @"Remove Love";
        case 3001: return @"Remove Like";
        case 3002: return @"Remove Dislike";
        case 3003: return @"Remove Laugh";
        case 3004: return @"Remove Emphasize";
        case 3005: return @"Remove Question";
        default: return [NSString stringWithFormat:@"Unknown (%lld)", (long long)type];
    }
}

+ (NSString *)backwardCompatibilityStringForType:(int64_t)type originalText:(nullable NSString *)originalText {
    if (originalText && originalText.length > 0) {
        NSString *quoteText = (originalText.length > 30) ? [NSString stringWithFormat:@"%@…", [originalText substringToIndex:30]] : originalText;
        switch (type) {
            case 2000: return [NSString stringWithFormat:@"Loved “%@”", quoteText];
            case 2001: return [NSString stringWithFormat:@"Liked “%@”", quoteText];
            case 2002: return [NSString stringWithFormat:@"Disliked “%@”", quoteText];
            case 2003: return [NSString stringWithFormat:@"Laughed at “%@”", quoteText];
            case 2004: return [NSString stringWithFormat:@"Emphasized “%@”", quoteText];
            case 2005: return [NSString stringWithFormat:@"Questioned “%@”", quoteText];
            case 3000: return [NSString stringWithFormat:@"Removed a heart from “%@”", quoteText];
            case 3001: return [NSString stringWithFormat:@"Removed a like from “%@”", quoteText];
            case 3002: return [NSString stringWithFormat:@"Removed a dislike from “%@”", quoteText];
            case 3003: return [NSString stringWithFormat:@"Removed a laugh from “%@”", quoteText];
            case 3004: return [NSString stringWithFormat:@"Removed an exclamation from “%@”", quoteText];
            case 3005: return [NSString stringWithFormat:@"Removed a question mark from “%@”", quoteText];
        }
    }
    
    // Fallback to IMMessageAcknowledgmentStringHelper
    Class helperCls = IMClass(IMMessageAcknowledgmentStringHelper);
    SEL sel = NSSelectorFromString(@"generateBackwardCompatibilityStringForMessageAcknowledgmentType:messageSummaryInfo:");
    if (helperCls && [helperCls respondsToSelector:sel]) {
        NSMethodSignature *sig = [helperCls methodSignatureForSelector:sel];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:helperCls];
            [inv setSelector:sel];
            [inv setArgument:&type atIndex:2];
            NSDictionary *emptyInfo = @{};
            [inv setArgument:&emptyInfo atIndex:3];
            [inv invoke];
            void *retVal = NULL;
            [inv getReturnValue:&retVal];
            if (retVal) {
                return (__bridge NSString *)retVal;
            }
        }
    }
    
    return [self nameForTapbackType:type];
}

/// The loaded transcript item a tapback targets, matched by "p:0/GUID" or raw GUID.
- (nullable id)chatItemInChat:(IMChat *)chat matchingGUID:(NSString *)associatedGUID {
    if (![chat respondsToSelector:@selector(chatItems)]) return nil;
    NSString *rawGUID = [associatedGUID componentsSeparatedByString:@"/"].lastObject;
    id rawMatch = nil;
    for (id item in [chat chatItems]) {
        NSString *guid = [item respondsToSelector:@selector(guid)] ? [item guid] : nil;
        if ([guid isEqualToString:associatedGUID]) return item;
        if (!rawMatch && [guid isEqualToString:rawGUID]) rawMatch = item;
    }
    return rawMatch;
}

/// Sends through IMChat's own acknowledgment method. Returns NO if it is
/// unsupported, raised, or reported no result; the caller then sends an IMMessage.
/// (If an empty result ever hid a real send, repeating a tapback is harmless.)
- (BOOL)sendAcknowledgment:(int64_t)type
                    toChat:(IMChat *)chat
            associatedGUID:(NSString *)associatedGUID
               summaryInfo:(NSDictionary *)summaryInfo
               messageGUID:(NSString * _Nullable * _Nonnull)outMessageGUID {
    // macOS 12 keeps the proven IMMessage path, whose response carries message_guid.
    NSOperatingSystemVersion ventura = {13, 0, 0};
    if (![[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:ventura]) return NO;
    
    for (NSString *name in @[@"sendMessageAcknowledgment:forChatItem:withMessageSummaryInfo:",
                             @"sendMessageAcknowledgment:forChatItem:withAssociatedMessageInfo:"]) {
        SEL selector = NSSelectorFromString(name);
        if (![chat respondsToSelector:selector]) continue;
        
        id chatItem = [self chatItemInChat:chat matchingGUID:associatedGUID];
        if (!chatItem) {
            NSLog(@"[+] [React] %@ is available but the target message is not loaded", name);
            return NO;
        }
        @try {
            NSMethodSignature *signature = [chat methodSignatureForSelector:selector];
            NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
            long long acknowledgment = type;
            invocation.target = chat;
            invocation.selector = selector;
            [invocation setArgument:&acknowledgment atIndex:2];
            [invocation setArgument:&chatItem atIndex:3];
            [invocation setArgument:&summaryInfo atIndex:4];
            [invocation invoke];
            
            // Returns void on some releases, and the new message's GUID on others
            if (signature.methodReturnType[0] == '@') {
                __unsafe_unretained id result = nil;
                [invocation getReturnValue:&result];
                if (!result) {
                    NSLog(@"[WARNING] [React] %@ returned nothing", name);
                    return NO;
                }
                if ([result isKindOfClass:[NSString class]]) *outMessageGUID = result;
            }
            NSLog(@"[+] [React] Sent via -[IMChat %@]", name);
            return YES;
        } @catch (NSException *e) {
            NSLog(@"[WARNING] [React] %@ raised %@: %@", name, e.name, e.reason);
        }
    }
    return NO;
}

- (nullable IMMessage *)tapbackMessageWithContent:(NSAttributedString *)content
                                   associatedGUID:(NSString *)associatedGUID
                                             type:(int64_t)type
                                      summaryInfo:(NSDictionary *)summaryInfo {
    Class cls = IMClass(IMMessage);
    NSRange range = NSMakeRange(0, 0);
    if ([cls respondsToSelector:@selector(instantMessageWithAssociatedMessageContent:flags:associatedMessageGUID:associatedMessageType:associatedMessageRange:messageSummaryInfo:threadIdentifier:)]) {
        NSLog(@"[+] [React] Using the IMMessage associated-message factory (with flags)");
        return [cls instantMessageWithAssociatedMessageContent:content
                                                         flags:0x5
                                         associatedMessageGUID:associatedGUID
                                         associatedMessageType:type
                                        associatedMessageRange:range
                                            messageSummaryInfo:summaryInfo
                                              threadIdentifier:nil];
    }
    if ([cls respondsToSelector:@selector(instantMessageWithAssociatedMessageContent:associatedMessageGUID:associatedMessageType:associatedMessageRange:associatedMessageEmoji:messageSummaryInfo:threadIdentifier:)]) {
        NSLog(@"[+] [React] Using the IMMessage associated-message factory (with emoji)");
        return [cls instantMessageWithAssociatedMessageContent:content
                                         associatedMessageGUID:associatedGUID
                                         associatedMessageType:type
                                        associatedMessageRange:range
                                        associatedMessageEmoji:nil
                                            messageSummaryInfo:summaryInfo
                                              threadIdentifier:nil];
    }
    NSLog(@"[ERROR] IMMessage has no known tapback factory on %@", RelayOSVersion());
    return nil;
}

- (BOOL)sendTapbackToChat:(IMChat *)chat
           associatedGUID:(NSString *)associatedGUID
              tapbackType:(int64_t)tapbackType
             compatString:(NSString *)compatString
             originalText:(nullable NSString *)originalText
              messageGUID:(NSString * _Nullable * _Nonnull)outMessageGUID
                    error:(NSError **)error {
    *outMessageGUID = nil;
    // amc: number of messages summarized; ams: the text quoted in the recipient's notification
    NSDictionary *summaryInfo = originalText.length > 0 ? @{ @"amc": @1, @"ams": originalText } : @{};
    
    if ([self sendAcknowledgment:tapbackType toChat:chat associatedGUID:associatedGUID summaryInfo:summaryInfo messageGUID:outMessageGUID]) {
        return YES;
    }
    
    IMMessage *message = [self tapbackMessageWithContent:[[NSAttributedString alloc] initWithString:compatString ?: @""]
                                          associatedGUID:associatedGUID
                                                    type:tapbackType
                                             summaryInfo:summaryInfo];
    if (!message) {
        if (error) {
            *error = [NSError errorWithDomain:@"IMServiceManager" code:104 userInfo:@{NSLocalizedDescriptionKey: @"Failed to instantiate associated IMMessage"}];
        }
        return NO;
    }
    
    [chat sendMessage:message];
    *outMessageGUID = message.guid;
    return YES;
}

#pragma mark - Diagnostics

- (NSDictionary *)probeReport {
    BOOL connected = NO;
    NSString *error = nil;
    NSMutableArray *accounts = [NSMutableArray array];
    @try {
        connected = [self connectToDaemonWithListenerID:@"crapple-relay-probe"];
        
        // Accounts arrive asynchronously after the connection is up
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (connected && [self activeAccountsCount] == 0 && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        // Service and state only. Never add login, uniqueID or handles here.
        for (IMAccount *acc in [self activeAccounts]) {
            [accounts addObject:@{ @"service": acc.serviceName ?: @"", @"connected": @(acc.isConnected) }];
        }
    } @catch (NSException *e) {
        error = e.name; // the reason could quote an account or handle
    }
    
    NSMutableDictionary *report = [@{
        @"status": connected ? @"connected" : @"not_connected",
        @"accounts": accounts,
        @"account_identifiers": @"redacted"
    } mutableCopy];
    if (error) report[@"exception"] = error;
    return report;
}

@end
