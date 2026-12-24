#import <Foundation/Foundation.h>
#import <sqlite3.h>

NS_ASSUME_NONNULL_BEGIN

/// Shared read-only access to ~/Library/Messages/chat.db.

NSString *ChatDBPath(void);

/// Opens chat.db read-only with a busy timeout. Returns NULL on failure and,
/// if requested, SQLite's reason. The caller closes the handle.
sqlite3 * _Nullable ChatDBOpen(NSString * _Nullable * _Nullable outError);

/// Column names of the `message` table on this OS (read once, then cached).
NSSet<NSString *> *ChatDBMessageColumns(sqlite3 *db);

/// "m.<name>" if this OS's message table has the column, otherwise "NULL".
NSString *ChatDBMessageColumn(sqlite3 *db, NSString *name);

/// UTF-8 column value, or nil for NULL / invalid text.
NSString * _Nullable ChatDBString(sqlite3_stmt *stmt, int column);

/// Message text from m.text or, when that is empty (macOS 13+), from the
/// attributedBody blob. U+FFFC is stripped and whitespace trimmed.
NSString *ChatDBMessageText(sqlite3_stmt *stmt, int textColumn, int attributedBodyColumn);

/// The two attributedBody decoders, exposed separately for --probe.
NSString * _Nullable AttributedBodyTextFromUnarchiver(NSData *blob);
NSString * _Nullable AttributedBodyTextFromScan(NSData *blob);

/// Counts and lengths describing how well recent rows decode. No content.
NSDictionary *ChatDBProbeReport(void);

NS_ASSUME_NONNULL_END
