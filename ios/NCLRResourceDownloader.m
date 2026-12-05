#import "NCLRResourceDownloader.h"
#import "NCLRLocalization.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *const NCLRResourceHTTPErrorDomain = @"NCLRResourceHTTP";
static NSString *const NCLRResourceIntegrityErrorDomain = @"NCLRResourceIntegrity";
NSString *const NCLRResourceStorageErrorDomain = @"NCLRResourceStorage";
static NSString *const NCLRResourceMirrorHost = @"bmclapi2.bangbang93.com";
static const unsigned long long NCLRMetadataByteLimit = 4 * 1024 * 1024;

NSString *NCLRResourceSHA1(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

BOOL NCLRIsResourceSHA1(NSString *value) {
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    });
    return value.length == 40 && [value rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

BOOL NCLRResourceDataMatches(NSData *data, NSString *sha1, NSNumber *size) {
    return data && (!size || data.length == size.unsignedLongLongValue) &&
        (!sha1 || [NCLRResourceSHA1(data) isEqualToString:sha1]);
}

static NSURL *NCLRResourceMirrorURL(NSURL *officialURL) {
    NSURLComponents *parts = [NSURLComponents componentsWithURL:officialURL resolvingAgainstBaseURL:NO];
    if (![parts.scheme.lowercaseString isEqualToString:@"https"] ||
        parts.user || parts.password || parts.port || parts.query || parts.fragment) return nil;
    NSString *host = parts.host.lowercaseString;
    if ([host isEqualToString:@"resources.download.minecraft.net"]) {
        parts.path = [@"/assets" stringByAppendingString:parts.path];
    } else if (!([host isEqualToString:@"piston-data.mojang.com"] && [parts.path hasPrefix:@"/v1/objects/"]) &&
               !([host isEqualToString:@"piston-meta.mojang.com"] && [parts.path hasPrefix:@"/v1/packages/"])) {
        return nil;
    }
    parts.host = NCLRResourceMirrorHost;
    return parts.URL;
}

static NSError *NCLRDownloadError(NSString *domain, NSInteger code, NSString *message) {
    return [NSError errorWithDomain:domain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL NCLRRetryableDownloadError(NSError *error) {
    if ([error.domain isEqualToString:NCLRResourceHTTPErrorDomain]) {
        return error.code == 408 || error.code == 425 || error.code == 429 ||
            (error.code >= 500 && error.code <= 599);
    }
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut:
            case NSURLErrorNetworkConnectionLost:
            case NSURLErrorCannotConnectToHost:
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
                return YES;
        }
    }
    return [error.domain isEqualToString:NCLRResourceIntegrityErrorDomain];
}

static NSTimeInterval NCLRResourceRetryDelay(NSHTTPURLResponse *response) {
    if (response.statusCode != 429 && response.statusCode != 503) return 0;
    NSString *header = [response valueForHTTPHeaderField:@"Retry-After"];
    if (header.length) {
        NSScanner *scanner = [NSScanner scannerWithString:header];
        long long seconds = 0;
        if ([scanner scanLongLong:&seconds] && scanner.isAtEnd && seconds >= 0) return MAX(1, MIN(86400, seconds));
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
        NSDate *date = [formatter dateFromString:header];
        if (date) return MAX(1, MIN(86400, date.timeIntervalSinceNow));
    }
    return response.statusCode == 429 ? 10 : 4;
}

@interface NCLRResourceDownloader ()
@property (atomic, assign, getter=isCancelled) BOOL cancelled;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *retryUntil;
@end

@implementation NCLRResourceDownloader
- (instancetype)initWithConcurrency:(NSInteger)concurrency {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.URLCache = nil;
    config.waitsForConnectivity = NO;
    config.HTTPMaximumConnectionsPerHost = concurrency;
    config.timeoutIntervalForResource = 600.0;
    return [self initWithConfiguration:config];
}

- (instancetype)initWithConfiguration:(NSURLSessionConfiguration *)configuration {
    self = [super init];
    if (self) {
        _session = [NSURLSession sessionWithConfiguration:configuration];
        _retryUntil = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)invalidate {
    self.cancelled = YES;
    [self.session invalidateAndCancel];
}

- (NSTimeInterval)cooldownForHost:(NSString *)host {
    @synchronized (self.retryUntil) {
        return MAX(0, self.retryUntil[host].doubleValue - NSProcessInfo.processInfo.systemUptime);
    }
}

- (void)deferHost:(NSString *)host forSeconds:(NSTimeInterval)seconds {
    if (seconds <= 0) return;
    @synchronized (self.retryUntil) {
        NSTimeInterval until = NSProcessInfo.processInfo.systemUptime + seconds;
        self.retryUntil[host] = @(MAX(until, self.retryUntil[host].doubleValue));
    }
}

- (void)pauseFor:(NSTimeInterval)seconds progress:(NCLRDownloadProgress)progress host:(NSString *)host {
    NSTimeInterval until = NSProcessInfo.processInfo.systemUptime + seconds;
    while (!self.isCancelled && NSProcessInfo.processInfo.systemUptime < until) {
        if (progress) progress(0, host);
        [NSThread sleepForTimeInterval:MIN(0.2, MAX(0, until - NSProcessInfo.processInfo.systemUptime))];
    }
}

- (NSData *)download:(NSURL *)url sha1:(NSString *)sha1 size:(NSNumber *)size
              mirror:(BOOL)mirror progress:(NCLRDownloadProgress)progress error:(NSError **)error {
    NSString *host = url.host.lowercaseString;
    NSTimeInterval stallLimit = mirror ? 15.0 : 25.0;
    unsigned long long limit = size ? size.unsignedLongLongValue : NCLRMetadataByteLimit;
    NSError *problem = nil;
    NSData *resumeData = nil;
    NSUInteger maxAttempts = mirror ? 1 : (size && size.unsignedLongLongValue < 1024 * 1024 ? 2 : 3);
    for (NSUInteger attempt = 1; attempt <= maxAttempts && !self.isCancelled; attempt++) {
        NSTimeInterval cooldown = [self cooldownForHost:host];
        while (!self.isCancelled && cooldown > 0 && cooldown <= 30) {
            [self pauseFor:cooldown progress:progress host:host];
            cooldown = [self cooldownForHost:host];
        }
        if (cooldown > 30) {
            problem = NCLRDownloadError(NCLRResourceHTTPErrorDomain, 429,
                [NSString stringWithFormat:NCLRL(@"服务器要求约 %.0f 秒后重试"), ceil(cooldown)]);
            break;
        }
        if (self.isCancelled) break;

        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        __block NSData *body = nil;
        __block NSURLResponse *response = nil;
        __block NSError *networkError = nil;
        void (^complete)(NSURL *, NSURLResponse *, NSError *) =
            ^(NSURL *location, NSURLResponse *reply, NSError *failure) {
                response = reply;
                networkError = failure;
                NSInteger status = [reply isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)reply statusCode] : 0;
                if (location && !failure && (status == 200 || status == 206)) {
                    body = [NSData dataWithContentsOfURL:location options:NSDataReadingMappedIfSafe error:&networkError];
                }
                dispatch_semaphore_signal(finished);
            };
        NSURLRequest *request = [NSURLRequest requestWithURL:url
                                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                            timeoutInterval:stallLimit];
        BOOL resumed = resumeData.length > 0;
        NSURLSessionDownloadTask *task = resumed ?
            [self.session downloadTaskWithResumeData:resumeData completionHandler:complete] :
            [self.session downloadTaskWithRequest:request completionHandler:complete];
        resumeData = nil;
        if (progress) progress(0, host);
        [task resume];
        unsigned long long previous = 0;
        NSTimeInterval lastByteAt = NSProcessInfo.processInfo.systemUptime;
        NSError *guardError = nil;
        while (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC))) {
            if (self.isCancelled) break;
            unsigned long long bytes = (unsigned long long)MAX(0, task.countOfBytesReceived);
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (bytes > previous) lastByteAt = now;
            previous = bytes;
            if (progress) progress(MIN(bytes, limit), host);
            if (bytes > limit) {
                guardError = NCLRDownloadError(NCLRResourceIntegrityErrorDomain, 1, NCLRL(@"响应超出预期文件大小"));
            } else if (now - lastByteAt >= stallLimit) {
                guardError = NCLRDownloadError(NSURLErrorDomain, NSURLErrorTimedOut, NCLRL(@"长时间未收到下载数据"));
            }
            if (guardError) break;
        }

        if (self.isCancelled || guardError) {
            [task cancel];
            if (self.isCancelled) break;
            problem = guardError;
        } else if (networkError) {
            problem = networkError;
            // Reserve a fresh attempt in case Foundation rejects the resume data.
            if (!resumed && attempt + 1 < maxAttempts && size.unsignedLongLongValue >= 1024 * 1024 &&
                [problem.domain isEqualToString:NSURLErrorDomain] && NCLRRetryableDownloadError(problem)) {
                id candidate = problem.userInfo[NSURLSessionDownloadTaskResumeData];
                if ([candidate isKindOfClass:NSData.class]) resumeData = candidate;
            }
        } else {
            NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = http.statusCode;
            [self deferHost:host forSeconds:NCLRResourceRetryDelay(http)];
            if (status != 200 && !(status == 206 && resumed && sha1 && size)) {
                problem = NCLRDownloadError(NCLRResourceHTTPErrorDomain, status,
                                           [NSString stringWithFormat:@"HTTP %ld", (long)status]);
            } else if (body.length > limit || !NCLRResourceDataMatches(body, sha1, size)) {
                problem = NCLRDownloadError(NCLRResourceIntegrityErrorDomain, 2, NCLRL(@"文件大小或 SHA-1 校验失败"));
            } else {
                if (progress) progress(body.length, host);
                return body;
            }
        }
        if (self.isCancelled || (!resumed && !NCLRRetryableDownloadError(problem)) || attempt == maxAttempts) break;
        [self pauseFor:0.45 * attempt + arc4random_uniform(350) / 1000.0 progress:progress host:host];
    }

    if (self.isCancelled) {
        if (error) *error = NCLRDownloadError(NSURLErrorDomain, NSURLErrorCancelled, NCLRL(@"下载已取消"));
        return nil;
    }
    if (error) *error = NCLRDownloadError(problem.domain ?: NSURLErrorDomain, problem.code,
        [NSString stringWithFormat:@"%@ · %@（%@）", host, url.lastPathComponent,
                                   problem.localizedDescription ?: NCLRL(@"无响应")]);
    return nil;
}

- (NSData *)fetchResource:(NSURL *)officialURL
                   toPath:(NSString *)destination
                     sha1:(NSString *)sha1
                     size:(NSNumber *)size
             preferMirror:(BOOL)preferMirror
               usedMirror:(BOOL *)usedMirror
                 progress:(NCLRDownloadProgress)progress
                    error:(NSError **)error {
    if (usedMirror) *usedMirror = NO;
    if (![officialURL.scheme.lowercaseString isEqualToString:@"https"] ||
        !officialURL.host.length || officialURL.user || officialURL.password ||
        (destination && (!NCLRIsResourceSHA1(sha1) || !size || size.longLongValue < 0))) {
        if (error) *error = NCLRDownloadError(NSURLErrorDomain, NSURLErrorBadURL, NCLRL(@"下载地址或文件校验信息无效"));
        return nil;
    }

    NSData *data = nil;
    NSURL *mirror = preferMirror && [self cooldownForHost:NCLRResourceMirrorHost] <= 0
        ? NCLRResourceMirrorURL(officialURL) : nil;
    if (mirror) {
        NSError *mirrorError = nil;
        data = [self download:mirror sha1:sha1 size:size mirror:YES progress:progress error:&mirrorError];
        if (data && usedMirror) *usedMirror = YES;
        if (!data && (NCLRRetryableDownloadError(mirrorError) ||
                      [mirrorError.domain isEqualToString:NSURLErrorDomain])) {
            [self deferHost:NCLRResourceMirrorHost forSeconds:20];
        }
    }
    if (!data) data = [self download:officialURL sha1:sha1 size:size mirror:NO progress:progress error:error];
    if (!data || !destination) return data;

    NSError *storageError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:destination.stringByDeletingLastPathComponent
                                    withIntermediateDirectories:YES attributes:nil error:&storageError] ||
        ![data writeToFile:destination options:NSDataWritingAtomic error:&storageError]) {
        if (error) *error = NCLRDownloadError(NCLRResourceStorageErrorDomain, storageError.code,
            [NSString stringWithFormat:NCLRL(@"无法保存 %@（%@）"), destination.lastPathComponent,
                                       storageError.localizedDescription ?: NCLRL(@"写入失败")]);
        return nil;
    }
    return data;
}
@end
