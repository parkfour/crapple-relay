#import <Foundation/Foundation.h>
#import <signal.h>
#import <sys/utsname.h>
#import <unistd.h>

#import "Sources/RelayLogger.h"
#import "Sources/IMServiceManager.h"
#import "Sources/MessageObserver.h"
#import "Sources/HTTPServer.h"
#import "Sources/IMCoreRuntime.h"
#import "Sources/ChatDB.h"

// Default Configuration Constants
static const int kDefaultPort = 5569;
static NSString * const kDefaultWebhookURL = @"http://127.0.0.1:5569/receive-imessage";
static const int64_t kProbeTimeoutSeconds = 20;

static HTTPServer *g_server = nil;

void sigHandler(int sig) {
    NSLog(@"[+] Caught signal %d, shutting down cleanly...", sig);
    if (g_server) {
        [g_server stop];
    }
    [[MessageObserver sharedInstance] stop];
    RelayLogClose();
    exit(0);
}

static void PrintProbeReport(NSDictionary *report) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

/// --probe: prints a shareable JSON report. Starts no server or observer and
/// writes no state. Contains no message text, logins, handles or account IDs.
static int RunProbe(void) {
    struct utsname machine;
    NSString *arch = uname(&machine) == 0 ? @(machine.machine) : @"unknown";
    
    NSMutableDictionary *report = [@{
        @"relay_version": [HTTPServer formattedRelayVersion],
        @"os_version": RelayOSVersion(),
        @"arch": arch,
        @"imcore": IMRuntimeProbeReport(),
        @"chat_db": ChatDBProbeReport()
    } mutableCopy];
    
    // Connecting can block forever if imagent refuses us, and must run on this
    // thread. Everything gathered so far is still worth printing.
    NSMutableDictionary *timedOut = [report mutableCopy];
    timedOut[@"daemon"] = @{ @"status": @"timed_out", @"seconds": @(kProbeTimeoutSeconds) };
    dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, kProbeTimeoutSeconds * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(watchdog, ^{
        PrintProbeReport(timedOut);
        _exit(0);
    });
    dispatch_resume(watchdog);
    
    report[@"daemon"] = [[IMServiceManager sharedInstance] probeReport];
    dispatch_source_cancel(watchdog);
    PrintProbeReport(report);
    return 0;
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        RelayLogInit("imessage-relay");
        
        signal(SIGINT, sigHandler);
        signal(SIGTERM, sigHandler);
        signal(SIGPIPE, SIG_IGN);
        
        int port = kDefaultPort;
        NSString *token = nil;
        NSString *webhookURL = kDefaultWebhookURL;
        NSString *webhookToken = nil;
        NSString *host = nil;
        
        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg isEqualToString:@"--probe"] || [arg isEqualToString:@"--diagnose"]) {
                return RunProbe();
            } else if (([arg isEqualToString:@"-p"] || [arg isEqualToString:@"--port"]) && i + 1 < argc) {
                port = atoi(argv[++i]);
            } else if (([arg isEqualToString:@"-h"] || [arg isEqualToString:@"--host"]) && i + 1 < argc) {
                host = [NSString stringWithUTF8String:argv[++i]];
            } else if (([arg isEqualToString:@"-t"] || [arg isEqualToString:@"--token"]) && i + 1 < argc) {
                token = [NSString stringWithUTF8String:argv[++i]];
            } else if (([arg isEqualToString:@"-w"] || [arg isEqualToString:@"--webhook"]) && i + 1 < argc) {
                webhookURL = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--webhook-token"] && i + 1 < argc) {
                webhookToken = [NSString stringWithUTF8String:argv[++i]];
            }
        }
        
        char *envHost = getenv("RELAY_HOST");
        if (envHost && (!host || host.length == 0)) host = [NSString stringWithUTF8String:envHost];
        if (!host || host.length == 0) host = [HTTPServer resolveDefaultIP];
        
        char *envPort = getenv("RELAY_PORT");
        if (envPort) port = atoi(envPort);
        char *envToken = getenv("RELAY_AUTH_TOKEN");
        if (envToken) token = [NSString stringWithUTF8String:envToken];
        char *envWebhook = getenv("WEBHOOK_URL");
        if (envWebhook) webhookURL = [NSString stringWithUTF8String:envWebhook];
        char *envWebhookToken = getenv("WEBHOOK_AUTH_TOKEN");
        if (envWebhookToken) webhookToken = [NSString stringWithUTF8String:envWebhookToken];
        
        if (token.length == 0) {
            NSLog(@"[FATAL] No Bearer token configured. Set RELAY_AUTH_TOKEN or pass --token <TOKEN>.");
            return 1;
        }
        if (webhookToken.length == 0) {
            NSLog(@"[WARNING] No WEBHOOK_AUTH_TOKEN or --webhook-token configured. Webhooks will be sent without an Authorization header.");
        }
        
        NSURL *webhook = [NSURL URLWithString:webhookURL];
        if ([webhook.host isEqualToString:host] && webhook.port.intValue == port) {
            NSLog(@"[WARNING] The webhook URL %@ is this relay's own address. Set WEBHOOK_URL to your gateway.", webhookURL);
        }
        
        NSLog(@"==================================================");
        NSLog(@" Native iMessage Relay Daemon on %@", RelayOSVersion());
        NSLog(@" Relay Version: %@", [HTTPServer formattedRelayVersion]);
        NSLog(@" Default Ports: Incoming %d, Outgoing Webhook 5569", port);
        NSLog(@" Network Bind: %@ | Bearer Auth: Active", host);
        NSLog(@"==================================================");
        
        // 1. Connect to IMDaemonController via IMServiceManager
        NSLog(@"[+] Step 1: Connecting to IMDaemonController...");
        IMServiceManager *imManager = [IMServiceManager sharedInstance];
        NSString *listenerID = @"crapple-relay-listener";
        if (![imManager connectToDaemonWithListenerID:listenerID]) {
            NSLog(@"[WARNING] Failed to synchronously connect to imagent. Continuing...");
        }
        NSLog(@"[+] IMDaemonController isConnected: %d (active accounts: %lu, chats: %lu)",
              [imManager isConnected], (unsigned long)[imManager activeAccountsCount], (unsigned long)[imManager totalChatsCount]);
        
        // 2. Start MessageObserver (SQLite chat.db watcher + IMCore notifications)
        NSLog(@"[+] Step 2: Starting MessageObserver...");
        MessageObserver *observer = [MessageObserver sharedInstance];
        [observer startWithWebhookURL:webhookURL webhookToken:webhookToken pollInterval:1.0];
        
        // 3. Start HTTPServer
        NSLog(@"[+] Step 3: Starting HTTP listener on %@:%d...", host, port);
        g_server = [[HTTPServer alloc] initWithHost:host port:port bearerToken:token];
        if (![g_server start]) {
            NSLog(@"[FATAL] Could not start HTTP listener on %@:%d", host, port);
            return 1;
        }
        
        NSLog(@"[+] Daemon initialized successfully. Entering main run loop.");
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
