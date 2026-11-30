#import <Foundation/Foundation.h>
#import <string.h>
#import "FindMyHelper.h"
#import "ServerConnection.h"

@interface ServerConnection (Fixture)
- (void)connectToURL:(NSURL *)url;
@end

@interface FixtureConnection : ServerConnection
@end

@implementation FixtureConnection
- (void)connect {
    // A reconnect in a test must never use the live Find My socket.
}
@end

static FixtureConnection *connection;
static NSUInteger refreshes = 0;

@implementation FindMyHelper

+ (instancetype)sharedInstance {
    return [self new];
}

- (void)handleServerAction:(NSString *)action transactionIdentifier:(NSString *)transactionIdentifier {
    refreshes += 1;
    if (![@"refresh-findmy-devices" isEqualToString:action]
        || ![@"synthetic-refresh" isEqualToString:transactionIdentifier]) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [connection sendMessage:@{
            @"transactionId": transactionIdentifier,
            @"data": @{@"devices": @[@{@"id": @"fixture-device"}], @"partial": @NO, @"skippedDevices": @0},
        }];
    });
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) {
            return 2;
        }
        BOOL isVerified = strcmp(argv[2], "verified-peer") == 0;
        connection = [FixtureConnection new];
        [connection connectToURL:[NSURL fileURLWithPath:@(argv[1])]];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:6];
        while ([deadline timeIntervalSinceNow] > 0 && [connection valueForKey:@"socket"] != nil) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
        }
        if ([connection valueForKey:@"socket"] != nil || refreshes != (isVerified ? 1 : 0)) {
            fprintf(stderr, "Unexpected refreshes with %s: %lu\n", argv[2], (unsigned long)refreshes);
            return 1;
        }
        printf("Verified Devices helper transport: %s\n", isVerified ? "refresh round trip and frame bound" : "rejected untrusted peer");
        return 0;
    }
}
