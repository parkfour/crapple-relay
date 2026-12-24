#import "ChatDB.h"
#import "TypedStream.h"

static const int kBusyTimeoutMs = 2000;
static const int kProbeSampleRows = 100;

NSString *ChatDBPath(void) {
    return [@"~/Library/Messages/chat.db" stringByExpandingTildeInPath];
}

sqlite3 *ChatDBOpen(NSString **outError) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2([ChatDBPath() fileSystemRepresentation], &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (outError) *outError = db ? @(sqlite3_errmsg(db)) : @"out of memory";
        sqlite3_close(db);
        return NULL;
    }
    sqlite3_busy_timeout(db, kBusyTimeoutMs); // imagent holds WAL locks briefly
    return db;
}

NSSet<NSString *> *ChatDBMessageColumns(sqlite3 *db) {
    static NSSet<NSString *> *s_columns = nil; // main queue only, like every caller
    if (s_columns) return s_columns;
    
    NSMutableSet<NSString *> *columns = [NSMutableSet set];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, "PRAGMA table_info(message)", -1, &stmt, NULL) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            NSString *name = ChatDBString(stmt, 1);
            if (name) [columns addObject:name];
        }
    }
    sqlite3_finalize(stmt);
    // Cache only a real answer: Full Disk Access may be granted later.
    if (columns.count > 0) s_columns = [columns copy];
    return columns;
}

NSString *ChatDBMessageColumn(sqlite3 *db, NSString *name) {
    return [ChatDBMessageColumns(db) containsObject:name] ? [@"m." stringByAppendingString:name] : @"NULL";
}

NSString *ChatDBString(sqlite3_stmt *stmt, int column) {
    const char *value = (const char *)sqlite3_column_text(stmt, column);
    return value ? [NSString stringWithUTF8String:value] : nil;
}

#pragma mark - Message text

static NSData *ChatDBBlob(sqlite3_stmt *stmt, int column) {
    const void *bytes = sqlite3_column_blob(stmt, column);
    int length = sqlite3_column_bytes(stmt, column);
    return (bytes && length > 0) ? [NSData dataWithBytes:bytes length:(NSUInteger)length] : nil;
}

NSString *AttributedBodyTextFromUnarchiver(NSData *blob) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // attributedBody is an NSArchiver typedstream; NSKeyedUnarchiver can't read it.
    @try {
        id obj = [NSUnarchiver unarchiveObjectWithData:blob];
        if ([obj isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)obj string];
    } @catch (NSException *e) {
        // Fall through: the caller uses the byte scan instead.
    }
#pragma clang diagnostic pop
    return nil;
}

NSString *AttributedBodyTextFromScan(NSData *blob) {
    const uint8_t *text = NULL;
    size_t length = 0;
    if (!TypedStreamFindText(blob.bytes, blob.length, &text, &length)) return nil;
    return [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
}

NSString *ChatDBMessageText(sqlite3_stmt *stmt, int textColumn, int attributedBodyColumn) {
    NSString *text = ChatDBString(stmt, textColumn);
    if (text.length == 0) {
        NSData *blob = ChatDBBlob(stmt, attributedBodyColumn);
        if (blob) text = AttributedBodyTextFromUnarchiver(blob) ?: AttributedBodyTextFromScan(blob);
    }
    text = [text ?: @"" stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - Diagnostics

NSDictionary *ChatDBProbeReport(void) {
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"readable"] = @NO;
    
    NSString *error = nil;
    sqlite3 *db = ChatDBOpen(&error);
    if (!db) {
        report[@"error"] = error ?: @"unknown";
        report[@"hint"] = @"Grant Full Disk Access to this binary or the terminal running it";
        return report;
    }
    
    // sqlite3_open_v2 is lazy, so only a successful read proves access.
    NSSet<NSString *> *columns = ChatDBMessageColumns(db);
    if (columns.count == 0) {
        report[@"error"] = @(sqlite3_errmsg(db));
        report[@"hint"] = @"Grant Full Disk Access to this binary or the terminal running it";
        sqlite3_close(db);
        return report;
    }
    report[@"readable"] = @YES;
    report[@"message_columns"] = [columns.allObjects sortedArrayUsingSelector:@selector(compare:)];
    
    NSString *sql = [NSString stringWithFormat:@"SELECT m.text, %@ FROM message m ORDER BY m.ROWID DESC LIMIT %d",
                     ChatDBMessageColumn(db, @"attributedBody"), kProbeSampleRows];
    NSUInteger rows = 0, withText = 0, withBody = 0, bodyOnly = 0, unarchived = 0, scanned = 0;
    NSUInteger bothFailed = 0, disagree = 0, minLength = NSUIntegerMax, maxLength = 0;
    
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL);
    while (rc == SQLITE_OK || rc == SQLITE_ROW) {
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_ROW) break;
        @autoreleasepool {
            rows++;
            NSString *text = ChatDBString(stmt, 0);
            NSData *blob = ChatDBBlob(stmt, 1);
            if (text.length > 0) withText++;
            if (!blob) continue;
            
            withBody++;
            if (text.length == 0) bodyOnly++;
            NSString *viaUnarchiver = AttributedBodyTextFromUnarchiver(blob);
            NSString *viaScan = AttributedBodyTextFromScan(blob);
            if (viaUnarchiver) unarchived++;
            if (viaScan) scanned++;
            NSString *decoded = viaUnarchiver ?: viaScan;
            if (!decoded) { bothFailed++; continue; }
            if (viaUnarchiver && viaScan && ![viaUnarchiver isEqualToString:viaScan]) disagree++;
            minLength = MIN(minLength, decoded.length);
            maxLength = MAX(maxLength, decoded.length);
        }
    }
    if (rc != SQLITE_DONE) report[@"error"] = @(sqlite3_errmsg(db));
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    
    report[@"attributed_body"] = @{
        @"status": withBody == 0 ? @"no_samples" : (bothFailed == 0 ? @"ok" : @"failures"),
        @"rows_sampled": @(rows),
        @"rows_with_text": @(withText),
        @"rows_with_attributed_body": @(withBody),
        @"rows_with_only_attributed_body": @(bodyOnly),
        @"decoded_by_nsunarchiver": @(unarchived),
        @"decoded_by_byte_scan": @(scanned),
        @"decoders_disagree": @(disagree),
        @"undecodable": @(bothFailed),
        @"decoded_length_min": @(maxLength == 0 && minLength == NSUIntegerMax ? 0 : minLength),
        @"decoded_length_max": @(maxLength)
    };
    return report;
}
