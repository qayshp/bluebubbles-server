#import "ServerConnection.h"
#import "FindMyHelper.h"
#import "SwiftServerIdentity.h"

#import <Security/Security.h>
#import <arpa/inet.h>
#import <mach/message.h>
#import <os/log.h>
#import <pwd.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>

static const NSUInteger BBMaximumFrameBytes = 4 * 1024 * 1024;
static const NSUInteger BBMaximumPendingRequests = 32;
static const NSTimeInterval BBReconnectSeconds = 5.0;
static const NSTimeInterval BBIOTimeoutSeconds = 10.0;
static const long BBHeaderTag = 1;
static const long BBBodyTag = 2;
static NSString * const BBFindMyBundleIdentifier = @"com.apple.findmy";
static NSString * const BBRefreshDevicesAction = @"refresh-findmy-devices";

static os_log_t BBConnectionLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("BlueBubblesFindMyHelper", "swift-server-connection");
    });
    return log;
}

static NSURL *BBFindMySocketURL(void) {
    struct passwd entry;
    struct passwd *result = NULL;
    char buffer[16384];
    if (getpwuid_r(getuid(), &entry, buffer, sizeof(buffer), &result) != 0 || result == NULL) {
        return nil;
    }
    NSString *home = [NSString stringWithUTF8String:entry.pw_dir];
    NSString *path = [home stringByAppendingPathComponent:
        @"Library/Containers/com.apple.findmy/Data/bb-devices.sock"];
    const char *bytes = path.fileSystemRepresentation;
    if (bytes == NULL || strlen(bytes) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return nil;
    }
    return [NSURL fileURLWithPath:path];
}

static BOOL BBReadPeerToken(int descriptor, audit_token_t *token) {
    socklen_t length = sizeof(*token);
    return descriptor >= 0
        && getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, token, &length) == 0
        && length == sizeof(*token);
}

static BOOL BBServerMatches(audit_token_t token) {
    SecRequirementRef requirement = NULL;
    if (SecRequirementCreateWithString(CFSTR("cdhash H\"" BB_SWIFT_SERVER_CDHASH "\""),
            kSecCSDefaultFlags, &requirement) != errSecSuccess || requirement == NULL) {
        return NO;
    }
    NSData *auditToken = [NSData dataWithBytes:&token length:sizeof(token)];
    NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributeAudit: auditToken};
    SecCodeRef peer = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes,
        kSecCSDefaultFlags, &peer);
    BOOL matches = status == errSecSuccess && peer != NULL
        && SecCodeCheckValidity(peer, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (peer != NULL) {
        CFRelease(peer);
    }
    CFRelease(requirement);
    return matches;
}

@interface ServerConnection ()
@property(nonatomic, strong, nullable) GCDAsyncSocket *socket;
@property(nonatomic, strong) NSMutableSet<NSString *> *pendingRequests;
@property(nonatomic) BOOL verified;
@property(nonatomic) BOOL reconnectScheduled;
- (void)connectToURL:(NSURL *)url;
- (void)readHeader;
- (void)writeMessage:(NSDictionary *)message;
- (void)scheduleReconnect;
@end

@implementation ServerConnection

+ (instancetype)sharedInstance {
    static ServerConnection *connection;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        connection = [[self alloc] init];
    });
    return connection;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _pendingRequests = [[NSMutableSet alloc] init];
    }
    return self;
}

- (void)connect {
    NSURL *url = BBFindMySocketURL();
    if (url == nil) {
        os_log_error(BBConnectionLog(), "The Find My Devices socket path is unavailable");
        return;
    }
    [self connectToURL:url];
}

- (void)connectToURL:(NSURL *)url {
    if (self.socket != nil) {
        return;
    }
    self.socket = [[GCDAsyncSocket alloc] initWithDelegate:self delegateQueue:dispatch_get_main_queue()];
    NSError *error = nil;
    if (![self.socket connectToUrl:url withTimeout:BBIOTimeoutSeconds error:&error]) {
        self.socket = nil;
        os_log_error(BBConnectionLog(), "Could not connect to the Swift server socket: %{public}@", error);
        [self scheduleReconnect];
    }
}

- (void)socket:(GCDAsyncSocket *)socket didConnectToUrl:(NSURL *)url {
    (void)url;
    if (socket != self.socket) {
        return;
    }
    __block audit_token_t token = {0};
    __block BOOL hasPeer = NO;
    [socket performBlock:^{
        hasPeer = BBReadPeerToken(socket.socketFD, &token);
    }];

    // Signature verification may involve disk I/O. The host's main queue must stay responsive.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL verified = hasPeer && BBServerMatches(token);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (socket != self.socket) {
                return;
            }
            if (!verified) {
                os_log_error(BBConnectionLog(), "Refusing a Swift server peer that failed verification");
                [socket disconnect];
                return;
            }
            self.verified = YES;
            [self writeMessage:@{
                @"event": @"ping",
                @"process": BBFindMyBundleIdentifier,
                @"protocolVersion": @2,
                @"events": @"none",
            }];
            [self readHeader];
        });
    });
}

- (void)readHeader {
    [self.socket readDataToLength:sizeof(uint32_t) withTimeout:-1 tag:BBHeaderTag];
}

- (void)socket:(GCDAsyncSocket *)socket didReadData:(NSData *)frame withTag:(long)tag {
    if (socket != self.socket || !self.verified) {
        return;
    }
    if (tag == BBHeaderTag) {
        uint32_t header = 0;
        [frame getBytes:&header length:sizeof(header)];
        uint32_t length = ntohl(header);
        if (length == 0 || length > BBMaximumFrameBytes) {
            [socket disconnect];
            return;
        }
        [socket readDataToLength:length withTimeout:BBIOTimeoutSeconds tag:BBBodyTag];
        return;
    }

    NSError *error = nil;
    id decoded = [NSJSONSerialization JSONObjectWithData:frame options:0 error:&error];
    if (![decoded isKindOfClass:[NSDictionary class]]) {
        [socket disconnect];
        return;
    }
    [self readHeader];
    NSDictionary *message = decoded;
    NSString *transaction = [message[@"transactionId"] isKindOfClass:[NSString class]]
        ? message[@"transactionId"] : nil;
    if (transaction.length == 0 || [self.pendingRequests containsObject:transaction]) {
        return;
    }
    if (![BBRefreshDevicesAction isEqual:message[@"action"]]) {
        [self writeMessage:@{@"transactionId": transaction, @"error": @"Unsupported Devices helper action"}];
        return;
    }
    if (self.pendingRequests.count >= BBMaximumPendingRequests) {
        [self writeMessage:@{@"transactionId": transaction, @"error": @"Devices helper is busy"}];
        return;
    }
    [self.pendingRequests addObject:transaction];
    [[FindMyHelper sharedInstance] handleServerAction:BBRefreshDevicesAction transactionIdentifier:transaction];
}

- (void)sendMessage:(NSDictionary *)message {
    // The collector's response callback is delivered on the host main queue. Re-enter that
    // queue if another caller invokes this delegate outside the existing callback path.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendMessage:message]; });
        return;
    }
    NSString *transaction = message[@"transactionId"];
    if (!self.verified || ![transaction isKindOfClass:[NSString class]]
        || ![self.pendingRequests containsObject:transaction]) {
        return;
    }
    [self.pendingRequests removeObject:transaction];
    [self writeMessage:message];
}

- (void)writeMessage:(NSDictionary *)message {
    if (!self.verified) {
        return;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    if (json.length == 0 || json.length > BBMaximumFrameBytes) {
        // A verified peer waiting for a reply should observe a disconnect instead of timing out.
        [self.socket disconnect];
        return;
    }
    uint32_t networkLength = htonl((uint32_t)json.length);
    NSMutableData *frame = [NSMutableData dataWithBytes:&networkLength length:sizeof(networkLength)];
    [frame appendData:json];
    [self.socket writeData:frame withTimeout:BBIOTimeoutSeconds tag:0];
}

- (void)socketDidDisconnect:(GCDAsyncSocket *)socket withError:(NSError *)error {
    if (socket != self.socket) {
        return;
    }
    self.socket = nil;
    self.verified = NO;
    [self.pendingRequests removeAllObjects];
    if (error != nil) {
        os_log_error(BBConnectionLog(), "Disconnected from the Swift server: %{public}@", error);
    }
    [self scheduleReconnect];
}

- (void)scheduleReconnect {
    if (self.reconnectScheduled) {
        return;
    }
    self.reconnectScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(BBReconnectSeconds * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            self.reconnectScheduled = NO;
            [self connect];
        });
}

@end
