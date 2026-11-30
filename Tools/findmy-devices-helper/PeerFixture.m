#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <errno.h>
#import <signal.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>

static BOOL BBTransfer(int descriptor, void *buffer, size_t length, BOOL sending) {
    uint8_t *bytes = buffer;
    while (length > 0) {
        ssize_t count = sending ? write(descriptor, bytes, length) : read(descriptor, bytes, length);
        if (count <= 0) {
            return NO;
        }
        bytes += count;
        length -= (size_t)count;
    }
    return YES;
}

static NSDictionary *BBReadFrame(int descriptor) {
    uint32_t header = 0;
    if (!BBTransfer(descriptor, &header, sizeof(header), NO)) {
        return nil;
    }
    uint32_t length = ntohl(header);
    if (length == 0 || length > 4096) {
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:length];
    if (!BBTransfer(descriptor, data.mutableBytes, length, NO)) {
        return nil;
    }
    id frame = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [frame isKindOfClass:[NSDictionary class]] ? frame : nil;
}

static BOOL BBWriteRequest(int descriptor, char *request) {
    size_t requestLength = strlen(request);
    uint32_t length = htonl((uint32_t)requestLength);
    // Split the frame header and body into independently written chunks.
    return BBTransfer(descriptor, &length, 2, YES)
        && BBTransfer(descriptor, (uint8_t *)&length + 2, 2, YES)
        && BBTransfer(descriptor, request, requestLength, YES);
}

static BOOL BBVerifiedRoundTrip(int descriptor) {
    char unsupported[] = "{\"action\":\"refresh-findmy-friends\",\"transactionId\":\"unsupported\"}";
    char refresh[] = "{\"action\":\"refresh-findmy-devices\",\"transactionId\":\"synthetic-refresh\"}";
    NSDictionary *registration = BBReadFrame(descriptor);
    if (![@"ping" isEqual:registration[@"event"]]
        || ![@"com.apple.findmy" isEqual:registration[@"process"]]
        || ![@2 isEqual:registration[@"protocolVersion"]]
        || !BBWriteRequest(descriptor, unsupported)) {
        return NO;
    }
    NSDictionary *rejection = BBReadFrame(descriptor);
    if (![@"unsupported" isEqual:rejection[@"transactionId"]]
        || ![rejection[@"error"] isKindOfClass:[NSString class]]
        || !BBWriteRequest(descriptor, refresh)) {
        return NO;
    }
    NSDictionary *reply = BBReadFrame(descriptor);
    if (![@"synthetic-refresh" isEqual:reply[@"transactionId"]]
        || ![@{@"devices": @[@{@"id": @"fixture-device"}], @"partial": @NO, @"skippedDevices": @0}
            isEqual:reply[@"data"]]) {
        return NO;
    }
    uint32_t oversized = htonl(4 * 1024 * 1024 + 1);
    uint8_t unexpected = 0;
    return BBTransfer(descriptor, &oversized, sizeof(oversized), YES)
        && read(descriptor, &unexpected, sizeof(unexpected)) == 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) {
            return 2;
        }
        alarm(12);
        signal(SIGPIPE, SIG_IGN);
        int listener = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un address = {.sun_len = sizeof(address), .sun_family = AF_UNIX};
        if (listener < 0 || strlcpy(address.sun_path, argv[1], sizeof(address.sun_path)) >= sizeof(address.sun_path)
            || bind(listener, (const struct sockaddr *)&address, sizeof(address)) != 0
            || listen(listener, 1) != 0) {
            perror("fixture listen");
            return 2;
        }
        int peer = accept(listener, NULL, NULL);
        close(listener);
        if (peer < 0) {
            perror("fixture accept");
            return 2;
        }
        BOOL passed = NO;
        if (strcmp(argv[2], "verified-peer") == 0) {
            passed = BBVerifiedRoundTrip(peer);
        } else {
            // A peer with a different code hash must see nothing, even if it sends a
            // well-formed request before the helper completes signature verification.
            char request[] = "{\"action\":\"refresh-findmy-devices\",\"transactionId\":\"synthetic-refresh\"}";
            (void)BBWriteRequest(peer, request);
            uint8_t unexpected = 0;
            ssize_t count = read(peer, &unexpected, sizeof(unexpected));
            passed = count == 0 || (count == -1 && errno == ECONNRESET);
        }
        close(peer);
        if (!passed) {
            fprintf(stderr, "Unexpected traffic with %s\n", argv[2]);
        }
        return passed ? 0 : 1;
    }
}
