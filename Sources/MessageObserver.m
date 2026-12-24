#import "MessageObserver.h"
#import "IMServiceManager.h"
#import "IMCoreRuntime.h"
#import "ChatDB.h"
#import "RelayLogger.h"

@interface MessageObserver ()
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) int64_t lastDeliveredRowID;
@property (nonatomic, assign) BOOL isDelivering;
@property (nonatomic, assign) NSUInteger consecutiveFailures;
@property (nonatomic, strong, nullable) NSDate *nextRetryAllowedDate;
@property (nonatomic, strong) dispatch_source_t dbPollTimer;
@end

// Cursor value until chat.db has been read for the first time
static const int64_t kUnknownRowID = -1;

@implementation MessageObserver

+ (instancetype)sharedInstance {
    static MessageObserver *s_instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_instance = [[MessageObserver alloc] init];
    });
    return s_instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lastDeliveredRowID = 0;
        _isRunning = NO;
        _isDelivering = NO;
        _consecutiveFailures = 0;
        _nextRetryAllowedDate = nil;
    }
    return self;
}

- (int64_t)lastProcessedRowID {
    return self.lastDeliveredRowID;
}

#pragma mark - State Persistence

- (NSString *)stateFilePath {
    return [@"~/.crapple_relay_state.json" stringByExpandingTildeInPath];
}

/// Newest message ROWID, or kUnknownRowID if chat.db can't be read.
- (int64_t)fetchMaxRowIDFromDatabase {
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) return kUnknownRowID;
    
    int64_t maxRow = kUnknownRowID;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, "SELECT MAX(ROWID) FROM message", -1, &stmt, NULL) == SQLITE_OK &&
        sqlite3_step(stmt) == SQLITE_ROW) {
        maxRow = sqlite3_column_int64(stmt, 0);
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return maxRow;
}

- (void)loadState {
    NSString *statePath = [self stateFilePath];
    if ([[NSFileManager defaultManager] fileExistsAtPath:statePath]) {
        NSData *data = [NSData dataWithContentsOfFile:statePath];
        if (data) {
            NSError *err = nil;
            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if ([dict isKindOfClass:[NSDictionary class]] && dict[@"last_delivered_rowid"]) {
                self.lastDeliveredRowID = [dict[@"last_delivered_rowid"] longLongValue];
                NSLog(@"[+] [State] Loaded persistent last_delivered_rowid %lld from %@", self.lastDeliveredRowID, statePath);
                return;
            }
        }
    }
    
    // First run with state file: initialize to current MAX(ROWID) in chat.db
    int64_t maxRow = [self fetchMaxRowIDFromDatabase];
    self.lastDeliveredRowID = maxRow;
    if (maxRow == kUnknownRowID) {
        // Saving 0 here would replay the entire history once access is granted
        return;
    }
    NSLog(@"[+] [State] Initialized state to MAX(ROWID) = %lld (written to %@)", maxRow, statePath);
    [self saveState];
}

- (void)saveState {
    NSString *statePath = [self stateFilePath];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    NSString *isoDate = [formatter stringFromDate:[NSDate date]];
    
    NSDictionary *dict = @{
        @"last_delivered_rowid": @(self.lastDeliveredRowID),
        @"updated_at": isoDate
    };
    
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:&err];
    if (data) {
        [data writeToFile:statePath atomically:YES];
    } else {
        NSLog(@"[ERROR] Failed to save state to %@: %@", statePath, err);
    }
}

- (NSUInteger)pendingMessageCount {
    if (self.lastDeliveredRowID == kUnknownRowID) return 0;
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) return 0;
    
    NSUInteger count = 0;
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT COUNT(DISTINCT m.ROWID) FROM message m WHERE m.is_from_me = 0 AND m.ROWID > ?";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(stmt, 1, self.lastDeliveredRowID);
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            count = (NSUInteger)sqlite3_column_int64(stmt, 0);
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return count;
}

- (NSDictionary *)queueStatusInfo {
    NSTimeInterval retryIn = 0;
    if (self.nextRetryAllowedDate) {
        retryIn = [self.nextRetryAllowedDate timeIntervalSinceNow];
        if (retryIn < 0) retryIn = 0;
    }
    
    return @{
        @"last_delivered_rowid": @(self.lastDeliveredRowID),
        @"pending_count": @([self pendingMessageCount]),
        @"consecutive_failures": @(self.consecutiveFailures),
        @"in_flight": @(self.isDelivering),
        @"next_retry_in_seconds": @((NSInteger)ceil(retryIn)),
        @"state_file": [self stateFilePath]
    };
}

- (NSTimeInterval)backoffDelayForFailures:(NSUInteger)failures {
    if (failures <= 1) return 3.0;
    if (failures == 2) return 5.0;
    if (failures == 3) return 10.0;
    if (failures == 4) return 20.0;
    return 30.0;
}

- (void)resetBackoffAndDrainQueue {
    self.consecutiveFailures = 0;
    self.nextRetryAllowedDate = nil;
    [self processPendingQueue];
}

- (void)setDeliveredRowID:(int64_t)rowID {
    self.lastDeliveredRowID = rowID;
    [self saveState];
    [self resetBackoffAndDrainQueue];
}

#pragma mark - Lifecycle

- (void)startWithWebhookURL:(NSString *)webhookURL
               webhookToken:(NSString *)webhookToken
               pollInterval:(NSTimeInterval)interval {
    if (self.isRunning) return;
    
    self.webhookURL = webhookURL;
    self.webhookToken = webhookToken;
    self.isRunning = YES;
    
    // Load state
    [self loadState];
    if (self.lastDeliveredRowID == kUnknownRowID) {
        NSLog(@"[ERROR] Cannot read %@. Grant Full Disk Access to this binary; retrying until then.", ChatDBPath());
    }
    
    // Register IMCore notification observers
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    for (NSString *name in IMRuntimeMessageNotificationNames()) {
        [nc addObserver:self selector:@selector(handleMessageNotification:) name:name object:nil];
    }
    
    NSLog(@"[+] Real-time incoming IMCore message observer registered.");
    
    // Initial queue check
    [self processPendingQueue];
    
    // Schedule periodic chat.db polling timer
    uint64_t intervalNs = (uint64_t)(interval * NSEC_PER_SEC);
    if (intervalNs == 0) intervalNs = 1000 * NSEC_PER_MSEC;
    
    self.dbPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(self.dbPollTimer, dispatch_time(DISPATCH_TIME_NOW, intervalNs), intervalNs, 100 * NSEC_PER_MSEC);
    
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(self.dbPollTimer, ^{
        [weakSelf processPendingQueue];
    });
    dispatch_resume(self.dbPollTimer);
    
    NSLog(@"[+] Real-time chat.db SQLite observer active (polling interval: %.1fs).", interval > 0 ? interval : 1.0);
    NSLog(@"[+] Outgoing webhook configured for %@ (last_delivered_rowid: %lld, pending: %lu).",
          self.webhookURL, self.lastDeliveredRowID, (unsigned long)[self pendingMessageCount]);
}

- (void)stop {
    if (!self.isRunning) return;
    
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (self.dbPollTimer) {
        dispatch_source_cancel(self.dbPollTimer);
        self.dbPollTimer = nil;
    }
    self.isRunning = NO;
    NSLog(@"[+] MessageObserver stopped.");
}

- (void)checkDatabaseForNewMessages {
    [self processPendingQueue];
}

- (void)handleMessageNotification:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSLog(@"[+] IMCore notification received (%@) - triggering queue processing.", note.name);
        [self processPendingQueue];
        
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf processPendingQueue];
        });
    });
}

#pragma mark - Payload Construction

// Result columns of messageQueryForDatabase:suffix:
enum {
    kColRowID, kColGUID, kColText, kColAttributedBody, kColHandle, kColIsFromMe,
    kColAttachmentPath, kColAttachmentMime, kColAttachmentName,
    kColChatIdentifier, kColChatGUID, kColChatStyle, kColDisplayName,
    kColAssociatedType, kColAssociatedGUID, kColDateEdited, kColDateRetracted
};

/// Columns this OS's chat.db lacks are selected as NULL, so one query fits every release.
- (NSString *)messageQueryForDatabase:(sqlite3 *)db suffix:(NSString *)suffix {
    return [NSString stringWithFormat:
            @"SELECT m.ROWID, m.guid, m.text, %@, h.id, m.is_from_me, "
             "       att.filename, att.mime_type, att.transfer_name, "
             "       c.chat_identifier, c.guid, c.style, c.display_name, "
             "       %@, %@, %@, %@ "
             "FROM message m "
             "LEFT JOIN handle h ON m.handle_id = h.ROWID "
             "LEFT JOIN chat_message_join cmj ON m.ROWID = cmj.message_id "
             "LEFT JOIN chat c ON cmj.chat_id = c.ROWID "
             "LEFT JOIN message_attachment_join maj ON m.ROWID = maj.message_id "
             "LEFT JOIN attachment att ON maj.attachment_id = att.ROWID "
             "%@",
            ChatDBMessageColumn(db, @"attributedBody"),
            ChatDBMessageColumn(db, @"associated_message_type"),
            ChatDBMessageColumn(db, @"associated_message_guid"),
            ChatDBMessageColumn(db, @"date_edited"),
            ChatDBMessageColumn(db, @"date_retracted"),
            suffix];
}

/// attachment_* fields for the current row; empty strings without an attachment.
- (NSDictionary *)attachmentFieldsFromStatement:(sqlite3_stmt *)stmt {
    NSString *base64 = @"", *mime = @"", *name = @"";
    NSString *rawPath = ChatDBString(stmt, kColAttachmentPath);
    if (rawPath) {
        NSString *filePath = [rawPath stringByExpandingTildeInPath];
        NSData *data = [NSData dataWithContentsOfFile:filePath];
        if (data) base64 = [data base64EncodedStringWithOptions:0];
        mime = ChatDBString(stmt, kColAttachmentMime) ?: @"";
        name = ChatDBString(stmt, kColAttachmentName) ?: ([filePath lastPathComponent] ?: @"");
    }
    return @{ @"attachment_base64": base64, @"attachment_mime": mime, @"attachment_name": name };
}

/// Fields added only when they apply, so ordinary messages keep the original schema.
- (NSDictionary *)optionalFieldsFromStatement:(sqlite3_stmt *)stmt {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    int64_t associatedType = sqlite3_column_int64(stmt, kColAssociatedType);
    NSString *associatedGUID = ChatDBString(stmt, kColAssociatedGUID);
    if (associatedType != 0) fields[@"associated_message_type"] = @(associatedType);
    if (associatedGUID.length > 0) fields[@"associated_message_guid"] = associatedGUID;
    if (sqlite3_column_int64(stmt, kColDateEdited) > 0) fields[@"is_edited"] = @YES;
    if (sqlite3_column_int64(stmt, kColDateRetracted) > 0) fields[@"is_retracted"] = @YES;
    return fields;
}

- (NSDictionary *)payloadFromStatement:(sqlite3_stmt *)stmt {
    NSString *fromHandle = ChatDBString(stmt, kColHandle) ?: @"";
    NSString *chatIdentifier = ChatDBString(stmt, kColChatIdentifier) ?: @"";
    NSString *chatGUID = ChatDBString(stmt, kColChatGUID) ?: @"";
    int chatStyle = sqlite3_column_int(stmt, kColChatStyle);
    
    BOOL isGroup = (chatStyle == 43) || [chatGUID containsString:@";+;"] || [chatIdentifier hasPrefix:@"chat"];
    BOOL routeToChat = chatIdentifier.length > 0 && (isGroup || fromHandle.length == 0);
    
    NSArray<NSString *> *participants = [[IMServiceManager sharedInstance] participantsForChat:nil chatIdentifier:chatIdentifier chatGUID:chatGUID];
    if (participants.count == 0 && fromHandle.length > 0) {
        participants = @[fromHandle];
    }
    
    NSMutableDictionary *payload = [@{
        @"sender": routeToChat ? chatIdentifier : fromHandle,
        @"group_chat_id": isGroup ? chatIdentifier : @"",
        @"correspondent": fromHandle,
        @"from": fromHandle,
        @"participant": fromHandle,
        @"participants": participants ?: @[],
        @"is_group": @(isGroup),
        @"chat_identifier": chatIdentifier,
        @"chat_guid": chatGUID,
        @"group_name": ChatDBString(stmt, kColDisplayName) ?: @"",
        @"message": ChatDBMessageText(stmt, kColText, kColAttributedBody)
    } mutableCopy];
    [payload addEntriesFromDictionary:[self attachmentFieldsFromStatement:stmt]];
    [payload addEntriesFromDictionary:[self optionalFieldsFromStatement:stmt]];
    return payload;
}

#pragma mark - FIFO Queue Processing

- (void)processPendingQueue {
    if (!self.isRunning) return;
    if (self.isDelivering) return;
    if (self.nextRetryAllowedDate && [self.nextRetryAllowedDate timeIntervalSinceNow] > 0) {
        return;
    }
    
    if (self.lastDeliveredRowID == kUnknownRowID) {
        [self loadState]; // chat.db was unreadable at startup
        if (self.lastDeliveredRowID == kUnknownRowID) return;
    }
    
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) return;
    if (ChatDBMessageColumns(db).count == 0) {
        // Schema unreadable right now (locked?). Without it attributedBody would be
        // skipped and the message delivered empty, so wait for the next poll.
        sqlite3_close(db);
        return;
    }
    
    NSString *query = [self messageQueryForDatabase:db suffix:@"WHERE m.ROWID > ? ORDER BY m.ROWID ASC"];
    
    sqlite3_stmt *stmt = NULL;
    int64_t targetRowID = 0;
    NSString *targetGUID = @"";
    NSDictionary *targetPayload = nil;
    BOOL stateChanged = NO;
    
    if (sqlite3_prepare_v2(db, query.UTF8String, -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(stmt, 1, self.lastDeliveredRowID);
        
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            int64_t rowID = sqlite3_column_int64(stmt, kColRowID);
            
            if (sqlite3_column_int(stmt, kColIsFromMe) == 1) {
                // Already found the next incoming message to deliver; stop scanning
                if (targetRowID != 0) break;
                
                // Fast-forward cursor past user's own sent message
                if (rowID > self.lastDeliveredRowID) {
                    self.lastDeliveredRowID = rowID;
                    stateChanged = YES;
                }
                continue;
            }
            
            if (targetRowID == 0) {
                targetRowID = rowID;
                targetGUID = ChatDBString(stmt, kColGUID) ?: @"";
                targetPayload = [self payloadFromStatement:stmt];
            } else if (targetRowID == rowID) {
                // Secondary join row for the same incoming message (e.g. additional attachment)
                if ([targetPayload[@"attachment_base64"] length] == 0) {
                    NSDictionary *attachment = [self attachmentFieldsFromStatement:stmt];
                    if ([attachment[@"attachment_name"] length] > 0) {
                        NSMutableDictionary *merged = [targetPayload mutableCopy];
                        [merged addEntriesFromDictionary:attachment];
                        targetPayload = merged;
                    }
                }
            } else {
                // Reached next distinct message; stop scanning
                break;
            }
        }
    } else {
        NSLog(@"[ERROR] chat.db query failed: %s", sqlite3_errmsg(db));
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    
    if (stateChanged) {
        [self saveState];
    }
    
    if (targetRowID > 0 && targetPayload) {
        self.isDelivering = YES;
        NSLog(@"[+] [Queue] Attempting delivery of ROWID %lld (%@) from '%@'...",
              targetRowID, targetGUID, targetPayload[@"sender"]);
        
        __weak typeof(self) weakSelf = self;
        [self dispatchWebhookWithPayload:targetPayload
                                   rowID:targetRowID
                              completion:^(BOOL success, NSInteger statusCode, NSError * _Nullable error) {
            typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            
            if (success) {
                NSLog(@"[+] [Queue] Delivery succeeded for ROWID %lld (HTTP %ld). Advancing cursor.", targetRowID, (long)statusCode);
                strongSelf.lastDeliveredRowID = targetRowID;
                [strongSelf saveState];
                strongSelf.consecutiveFailures = 0;
                strongSelf.nextRetryAllowedDate = nil;
                strongSelf.isDelivering = NO;
                
                // Immediately deliver next queued message if any
                [strongSelf processPendingQueue];
            } else {
                strongSelf.consecutiveFailures++;
                strongSelf.isDelivering = NO;
                NSTimeInterval delay = [strongSelf backoffDelayForFailures:strongSelf.consecutiveFailures];
                strongSelf.nextRetryAllowedDate = [NSDate dateWithTimeIntervalSinceNow:delay];
                NSLog(@"[!] [Queue] Delivery failed for ROWID %lld (HTTP %ld, error: %@). Retrying in %.0fs (failure #%lu). Cursor held at %lld.",
                      targetRowID, (long)statusCode, error ? error.localizedDescription : @"Unknown error", delay, (unsigned long)strongSelf.consecutiveFailures, strongSelf.lastDeliveredRowID);
                
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [weakSelf processPendingQueue];
                });
            }
        }];
    }
}

#pragma mark - Webhook Dispatch

- (void)dispatchWebhookWithPayload:(NSDictionary *)payload
                             rowID:(int64_t)rowID
                        completion:(void (^ _Nullable)(BOOL success, NSInteger statusCode, NSError * _Nullable error))completion {
    NSURL *url = [NSURL URLWithString:self.webhookURL];
    if (!url) {
        NSLog(@"[ERROR] Invalid webhook URL: %@", self.webhookURL);
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, 0, [NSError errorWithDomain:@"MessageObserver" code:400 userInfo:@{NSLocalizedDescriptionKey: @"Invalid webhook URL"}]);
            });
        }
        return;
    }
    
    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonError];
    if (jsonError || !bodyData) {
        NSLog(@"[ERROR] Failed to serialize webhook payload: %@", jsonError);
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, 0, jsonError);
            });
        }
        return;
    }
    
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (self.webhookToken && self.webhookToken.length > 0) {
        [req setValue:[NSString stringWithFormat:@"Bearer %@", self.webhookToken] forHTTPHeaderField:@"Authorization"];
    }
    [req setValue:[NSString stringWithFormat:@"%lu", (unsigned long)bodyData.length] forHTTPHeaderField:@"Content-Length"];
    [req setHTTPBody:bodyData];
    [req setTimeoutInterval:10.0];
    
    if (rowID > 0) {
        NSLog(@"[+] Dispatching webhook POST to %@ for ROWID %lld, sender '%@' (is_group: %d, from: '%@')...",
              self.webhookURL, rowID, payload[@"sender"], [payload[@"is_group"] boolValue], payload[@"from"] ?: @"");
    } else {
        NSLog(@"[+] Dispatching synthetic webhook POST to %@ for sender '%@'...",
              self.webhookURL, payload[@"sender"]);
    }
    
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        NSInteger statusCode = 0;
        BOOL success = NO;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = [(NSHTTPURLResponse *)response statusCode];
            if (statusCode >= 200 && statusCode < 300) {
                success = YES;
            }
        }
        
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(success, statusCode, error);
            });
        }
    }];
    [task resume];
}

- (void)dispatchWebhookWithPayload:(NSDictionary *)payload {
    [self dispatchWebhookWithPayload:payload rowID:0 completion:nil];
}

- (nullable NSDictionary *)retryLastIncomingMessageWithError:(NSError **)error {
    sqlite3 *db = ChatDBOpen(NULL);
    if (!db) {
        if (error) {
            *error = [NSError errorWithDomain:@"MessageObserver" code:201 userInfo:@{NSLocalizedDescriptionKey: @"Unable to open chat.db"}];
        }
        return nil;
    }
    
    NSString *query = [self messageQueryForDatabase:db suffix:@"WHERE m.is_from_me = 0 ORDER BY m.ROWID DESC LIMIT 1"];
    sqlite3_stmt *stmt = NULL;
    NSDictionary *payload = nil;
    NSString *guid = @"";
    int64_t rowID = 0;
    
    if (sqlite3_prepare_v2(db, query.UTF8String, -1, &stmt, NULL) == SQLITE_OK) {
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            rowID = sqlite3_column_int64(stmt, kColRowID);
            guid = ChatDBString(stmt, kColGUID) ?: @"";
            payload = [self payloadFromStatement:stmt];
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    
    if (payload) {
        NSLog(@"[+] [Retry Webhook] Re-dispatching message (ROWID %lld, GUID %@) from '%@'...", rowID, guid, payload[@"sender"]);
        [self dispatchWebhookWithPayload:payload rowID:rowID completion:nil];
        return @{
            @"status": @"retrying",
            @"rowid": @(rowID),
            @"guid": guid,
            @"payload": payload,
            @"webhook_url": self.webhookURL
        };
    }
    
    if (error) {
        *error = [NSError errorWithDomain:@"MessageObserver" code:202 userInfo:@{NSLocalizedDescriptionKey: @"No incoming messages found to retry"}];
    }
    return nil;
}

@end
