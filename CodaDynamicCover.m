#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <MediaPlayer/MediaPlayer.h>
#import <CommonCrypto/CommonCrypto.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <math.h>

#pragma mark - 全局状态与缓存

static const unsigned long long kMaxVideoCacheBytes = 200ULL * 1024ULL * 1024ULL;
static const unsigned long long kTargetVideoCacheBytes = 150ULL * 1024ULL * 1024ULL;

static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil;
static NSMutableSet<NSString *> *gInFlightSongs = nil;
static NSMutableSet<NSString *> *gNoOfficialVideoSongs = nil;
static NSString *gCapturedMusicU = nil;
static NSString *gLastObservedSongKey = nil;
static NSUInteger gPlaybackGeneration = 0;
static NSDictionary *gLastNowPlayingInfo = nil;
static dispatch_queue_t gWorkQueue = nil;
static NSObject *gStateLock = nil;
static NSTimeInterval gLastCacheCleanupTime = 0;
static BOOL gCacheCleanupRunning = NO;

static BOOL CDCIsEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:@"CDCEnabled"] == nil) return YES;
    return [defaults boolForKey:@"CDCEnabled"];
}

static void CDCSetEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:@"CDCEnabled"];
}

// 效果模式：NO=视频（官方优先/随机动效，默认），YES=3D（不用视频，静态封面生成景深动效）
static BOOL CDCIs3DMode(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"CDC3DMode"];
}
static void CDCSet3DMode(BOOL is3D) {
    [[NSUserDefaults standardUserDefaults] setBool:is3D forKey:@"CDC3DMode"];
}
// 内存缓存按模式隔离，避免切换后串用另一模式的 artwork
static NSString *CDCCacheSongKey(NSString *songKey) {
    return [songKey stringByAppendingString:CDCIs3DMode() ? @"|3d" : @"|video"];
}

#pragma mark - 日志与路径工具

static NSString *LogFilePath(void) {
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docDir = docs.firstObject ?: NSTemporaryDirectory();
    return [docDir stringByAppendingPathComponent:@"CodaCoverLog.txt"];
}

static void WriteLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WriteLog(NSString *format, ...) {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
    });

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @try {
            NSString *path = LogFilePath();
            NSFileManager *fm = [NSFileManager defaultManager];
            NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
            if (!lineData) return;

            if (![fm fileExistsAtPath:path]) {
                NSMutableData *buf = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
                [buf appendData:lineData];
                [buf writeToFile:path atomically:YES];
            } else {
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                if (size > 512 * 1024) {
                    NSMutableData *buf = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
                    [buf appendData:lineData];
                    [buf writeToFile:path atomically:YES];
                } else {
                    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                    if (fh) {
                        [fh seekToEndOfFile];
                        [fh writeData:lineData];
                        [fh closeFile];
                    }
                }
            }
        } @catch (__unused NSException *e) {}
    });
}

static NSString *CacheDirectoryPath(void) {
    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *base = caches.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"CodaDynamicCoverCache"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void TouchCacheFile(NSString *path) {
    if (path.length == 0) return;
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
}

static void CleanupVideoCacheIfNeeded(BOOL force) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    @synchronized(gStateLock) {
        if (gCacheCleanupRunning) return;
        if (!force && (now - gLastCacheCleanupTime) < 30.0) return;
        gCacheCleanupRunning = YES;
        gLastCacheCleanupTime = now;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @try {
            NSString *dir = CacheDirectoryPath();
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];

            NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
            unsigned long long totalBytes = 0;

            for (NSString *name in names) {
                if (![name hasSuffix:@".mp4"] || [name containsString:@".tmp."]) continue;
                NSString *fullPath = [dir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
                if (!attrs) continue;
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                NSDate *modDate = attrs[NSFileModificationDate] ?: [NSDate distantPast];
                totalBytes += size;
                [files addObject:@{
                    @"path": fullPath,
                    @"size": @(size),
                    @"date": modDate
                }];
            }

            if (totalBytes > kMaxVideoCacheBytes) {
                [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [(NSDate *)a[@"date"] compare:(NSDate *)b[@"date"]];
                }];

                NSUInteger removedCount = 0;
                unsigned long long freedBytes = 0;
                for (NSDictionary *entry in files) {
                    if (totalBytes <= kTargetVideoCacheBytes) break;
                    NSString *p = entry[@"path"];
                    unsigned long long sz = [entry[@"size"] unsignedLongLongValue];
                    if ([fm removeItemAtPath:p error:nil]) {
                        totalBytes -= sz;
                        freedBytes += sz;
                        removedCount++;
                    }
                }

                if (removedCount > 0) {
                    WriteLog(@"封面缓存清理完成: 删除 %lu 个旧文件, 释放 %.1f MB (当前剩余 %.1f MB)",
                             (unsigned long)removedCount,
                             (double)freedBytes / (1024.0 * 1024.0),
                             (double)totalBytes / (1024.0 * 1024.0));
                }
            }
        } @catch (__unused NSException *e) {}

        @synchronized(gStateLock) {
            gCacheCleanupRunning = NO;
        }
    });
}

static NSString *MD5Hex(NSString *input) {
    if (!input) return @"empty";
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

#pragma mark - MUSIC_U 捕获

static void TryExtractMusicUFromCookieString(NSString *cookieStr, NSString *source) {
    if (![cookieStr isKindOfClass:[NSString class]] || cookieStr.length == 0) return;
    NSRange r = [cookieStr rangeOfString:@"MUSIC_U="];
    if (r.location == NSNotFound) return;

    NSString *sub = [cookieStr substringFromIndex:r.location + r.length];
    NSRange semi = [sub rangeOfString:@";"];
    if (semi.location != NSNotFound) {
        sub = [sub substringToIndex:semi.location];
    }
    sub = [sub stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (sub.length < 10) return;

    BOOL changed = NO;
    @synchronized(gStateLock) {
        if (![gCapturedMusicU isEqualToString:sub]) {
            gCapturedMusicU = [sub copy];
            changed = YES;
            NSMutableArray *keysToRemove = [NSMutableArray array];
            for (NSString *k in gAnimatedArtworkCache) {
                if (gAnimatedArtworkCache[k] == [NSNull null]) {
                    [keysToRemove addObject:k];
                }
            }
            [gAnimatedArtworkCache removeObjectsForKeys:keysToRemove];
            [gNoOfficialVideoSongs removeAllObjects];
        }
    }
    if (changed) {
        WriteLog(@"成功获取 MUSIC_U (来源:%@, 长度:%lu)", source ?: @"unknown", (unsigned long)sub.length);
    }
}

static NSString *CurrentMusicU(void) {
    @synchronized(gStateLock) {
        if (gCapturedMusicU.length > 0) return gCapturedMusicU;
    }
    NSArray<NSHTTPCookie *> *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies];
    for (NSHTTPCookie *c in cookies) {
        if ([c.name isEqualToString:@"MUSIC_U"] && c.value.length > 10) {
            TryExtractMusicUFromCookieString([NSString stringWithFormat:@"MUSIC_U=%@", c.value], @"CookieStorage");
            return c.value;
        }
    }
    NSDictionary *defaults = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    for (id key in defaults) {
        id val = defaults[key];
        if ([val isKindOfClass:[NSString class]] && [val containsString:@"MUSIC_U="]) {
            TryExtractMusicUFromCookieString((NSString *)val, @"UserDefaults");
            @synchronized(gStateLock) {
                if (gCapturedMusicU.length > 0) return gCapturedMusicU;
            }
        }
    }
    return nil;
}

static IMP orig_setValueForHTTPHeaderField = NULL;
static void hooked_setValueForHTTPHeaderField(id self, SEL _cmd, NSString *value, NSString *field) {
    if ([field isKindOfClass:[NSString class]] && [field.lowercaseString isEqualToString:@"cookie"]) {
        TryExtractMusicUFromCookieString(value, @"MutableReqSetValue");
    }
    if (orig_setValueForHTTPHeaderField) {
        ((void (*)(id, SEL, NSString *, NSString *))orig_setValueForHTTPHeaderField)(self, _cmd, value, field);
    }
}

static IMP orig_setAllHTTPHeaderFields = NULL;
static void hooked_setAllHTTPHeaderFields(id self, SEL _cmd, NSDictionary<NSString *, NSString *> *fields) {
    if ([fields isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in fields) {
            if ([k.lowercaseString isEqualToString:@"cookie"]) {
                TryExtractMusicUFromCookieString(fields[k], @"MutableReqSetAll");
            }
        }
    }
    if (orig_setAllHTTPHeaderFields) {
        ((void (*)(id, SEL, NSDictionary *))orig_setAllHTTPHeaderFields)(self, _cmd, fields);
    }
}

#pragma mark - 同步网络辅助

@interface CodaRedirectGuardDelegate : NSObject <NSURLSessionTaskDelegate>
@end

@implementation CodaRedirectGuardDelegate
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSString *scheme = request.URL.scheme.lowercaseString ?: @"";
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
        WriteLog(@"[HTTP] 拦截非网页重定向: %@ (来源: %@)",
                 request.URL.absoluteString ?: @"nil",
                 task.originalRequest.URL.host ?: @"unknown");
        if (completionHandler) completionHandler(nil);
        return;
    }
    if (completionHandler) completionHandler(request);
}
@end

static NSURLSession *CodaCleanSession(void) {
    static NSURLSession *session = nil;
    static CodaRedirectGuardDelegate *delegate = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.protocolClasses = @[];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.URLCache = nil;
        delegate = [[CodaRedirectGuardDelegate alloc] init];
        session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
    });
    return session;
}

static NSData *SyncHTTPGetURL(NSURL *url, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout, NSInteger *outStatus, NSError **outError) {
    if (!url) {
        if (outError) *outError = [NSError errorWithDomain:@"CodaCover" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"nil NSURL"}];
        return nil;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    __block NSData *resData = nil;
    __block NSInteger status = 0;
    __block NSError *resErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[CodaCleanSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resData = data;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            status = ((NSHTTPURLResponse *)response).statusCode;
        }
        resErr = error;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC)));

    if (outStatus) *outStatus = status;
    if (outError) *outError = resErr;
    return resData;
}

static NSData *SyncHTTPGet(NSString *urlString, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout, NSInteger *outStatus, NSError **outError) {
    NSURL *url = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    if (!url) {
        if (outError) *outError = [NSError errorWithDomain:@"CodaCover" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"invalid URL string"}];
        return nil;
    }
    return SyncHTTPGetURL(url, headers, timeout, outStatus, outError);
}

static NSData *SyncHTTPPostForm(NSString *urlString, NSString *bodyString, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [bodyString dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    __block NSData *resData = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC)));
    return resData;
}

#pragma mark - 文本与 JSON 安全辅助

static NSString *NormalizeForMatch(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return @"";
    NSString *lower = s.lowercaseString;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([[NSCharacterSet alphanumericCharacterSet] characterIsMember:c] || (c >= 0x4E00 && c <= 0x9FFF)) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSString *CleanTitleForSearch(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSString *result = s;
    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:@"\\s*[\\(\\[（【][^\\)\\]）】]*[\\)\\]）】]" options:0 error:nil];
    if (rx) {
        result = [rx stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@""];
    }
    NSRegularExpression *rx2 = [NSRegularExpression regularExpressionWithPattern:@"\\s*-\\s*(Single|EP)\\s*$" options:NSRegularExpressionCaseInsensitive error:nil];
    if (rx2) {
        result = [rx2 stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@""];
    }
    result = [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return result.length > 0 ? result : s;
}

static NSString *PrimaryArtistName(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSString *result = s;
    NSArray<NSString *> *seps = @[@"/", @"、", @",", @" feat.", @" ft.", @" & "];
    for (NSString *sep in seps) {
        NSRange r = [result rangeOfString:sep options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound && r.location > 0) {
            result = [result substringToIndex:r.location];
        }
    }
    return [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *FindM3U8Recursively(id obj, BOOL preferTall) {
    if (!obj) return nil;
    if ([obj isKindOfClass:[NSString class]]) {
        NSString *str = (NSString *)obj;
        if ([str hasPrefix:@"http"] && [str containsString:@".m3u8"]) {
            return str;
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray<NSString *> *priorityKeys = preferTall
            ? @[@"tall", @"motionDetailTall", @"3x4", @"3:4", @"portrait", @"vertical", @"square", @"motionDetailSquare", @"1x1", @"url", @"video", @"hls"]
            : @[@"square", @"motionDetailSquare", @"1x1", @"tall", @"motionDetailTall", @"3x4", @"url", @"video", @"hls"];

        for (NSString *pk in priorityKeys) {
            for (id k in dict) {
                if ([k isKindOfClass:[NSString class]] && [((NSString *)k).lowercaseString containsString:pk.lowercaseString]) {
                    NSString *found = FindM3U8Recursively(dict[k], preferTall);
                    if (found) return found;
                }
            }
        }
        for (id k in dict) {
            NSString *found = FindM3U8Recursively(dict[k], preferTall);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            NSString *found = FindM3U8Recursively(item, preferTall);
            if (found) return found;
        }
    }
    return nil;
}

#pragma mark - Apple Music 动态封面解析

static NSString *CleanAppleAlbumURL(NSString *rawUrl) {
    if (![rawUrl isKindOfClass:[NSString class]] || rawUrl.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:rawUrl];
    if (!comp) return rawUrl;
    comp.query = nil;
    comp.fragment = nil;
    return comp.string ?: rawUrl;
}

static NSString *FetchM3U8ViaM8tecURL(NSString *cleanAlbumUrl) {
    if (cleanAlbumUrl.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://artwork.m8tec.top/api/v1/artwork/url"];
    comp.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:cleanAlbumUrl]];
    if (!comp.URL) return nil;

    NSInteger status = 0;
    NSData *data = SyncHTTPGetURL(comp.URL, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return nil;
        NSString *tall = FindM3U8Recursively(json, YES);
        if (tall.length > 0) return tall;
        return FindM3U8Recursively(json, NO);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *FetchM3U8ViaM8tecSearch(NSString *artist, NSString *album) {
    if (artist.length == 0 || album.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://artwork.m8tec.top/api/v1/artwork/search"];
    comp.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"artist" value:artist],
        [NSURLQueryItem queryItemWithName:@"album" value:album]
    ];
    if (!comp.URL) return nil;

    NSInteger status = 0;
    NSError *err = nil;
    NSData *data = SyncHTTPGetURL(comp.URL, nil, 8.0, &status, &err);
    if (status != 200 || data.length == 0) {
        WriteLog(@"[AMSearch] m8tec(%@ | %@) status=%ld err=%@",
                 artist, album, (long)status, err.localizedDescription ?: @"none");
        return nil;
    }

    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return nil;
        NSString *tall = FindM3U8Recursively(json, YES);
        if (tall.length > 0) return tall;
        return FindM3U8Recursively(json, NO);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *FetchM3U8FromAppleWebHTML(NSString *cleanAlbumUrl) {
    if (cleanAlbumUrl.length == 0) return nil;
    NSInteger status = 0;
    NSData *data = SyncHTTPGet(cleanAlbumUrl, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html.length == 0) return nil;

    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"https://mvod\\.itunes\\.apple\\.com/[^\"'\\\\\\s<>]+\\.m3u8" options:0 error:nil];
    NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:html options:0 range:NSMakeRange(0, html.length)];
    NSString *fallback = nil;
    for (NSTextCheckingResult *m in matches) {
        NSString *url = [html substringWithRange:m.range];
        if ([url containsString:@"Tall"] || [url containsString:@"3x4"] || [url containsString:@"Portrait"]) {
            return url;
        }
        if (!fallback) fallback = url;
    }
    return fallback;
}

static NSString *ResolveSingleMP4FromMasterM3U8(NSString *m3u8Url) {
    if (m3u8Url.length == 0) return nil;
    NSInteger status = 0;
    NSData *data = SyncHTTPGet(m3u8Url, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length == 0) return nil;

    NSURL *baseURL = [NSURL URLWithString:m3u8Url];
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];

    NSString *bestChildUrl = nil;
    NSInteger bestBandwidth = -1;
    NSInteger pendingBandwidth = 0;
    BOOL pendingPreferredCodec = NO;

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) continue;

        if ([line hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            pendingBandwidth = 0;
            pendingPreferredCodec = ([line containsString:@"avc1"] || [line containsString:@"hvc1"]);
            NSRegularExpression *bwRegex = [NSRegularExpression regularExpressionWithPattern:@"BANDWIDTH=(\\d+)" options:0 error:nil];
            NSTextCheckingResult *bwMatch = [bwRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
            if (bwMatch && bwMatch.numberOfRanges > 1) {
                pendingBandwidth = [[line substringWithRange:[bwMatch rangeAtIndex:1]] integerValue];
            }
        } else if (![line hasPrefix:@"#"]) {
            NSURL *resolved = [NSURL URLWithString:line relativeToURL:baseURL];
            NSString *abs = resolved.absoluteString;
            if ([abs containsString:@".m3u8"]) {
                NSInteger score = pendingBandwidth + (pendingPreferredCodec ? 100000000 : 0);
                if (score > bestBandwidth) {
                    bestBandwidth = score;
                    bestChildUrl = abs;
                }
            }
        }
    }

    if (bestChildUrl.length > 0 && ![bestChildUrl isEqualToString:m3u8Url]) {
        return ResolveSingleMP4FromMasterM3U8(bestChildUrl);
    }

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSRegularExpression *uriRegex = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]+)\"" options:0 error:nil];
            NSTextCheckingResult *m = [uriRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
            if (m && m.numberOfRanges > 1) {
                NSString *rel = [line substringWithRange:[m rangeAtIndex:1]];
                NSURL *resolved = [NSURL URLWithString:rel relativeToURL:baseURL];
                if (resolved.absoluteString.length > 0) return resolved.absoluteString;
            }
        } else if (![line hasPrefix:@"#"] && [line containsString:@".mp4"]) {
            NSURL *resolved = [NSURL URLWithString:line relativeToURL:baseURL];
            if (resolved.absoluteString.length > 0) return resolved.absoluteString;
        }
    }
    return nil;
}

static NSString *FetchAppleMusicMP4URL(NSString *songName, NSString *artistName, NSString *albumName) {
    NSString *cleanSong = CleanTitleForSearch(songName);
    NSString *mainArtist = PrimaryArtistName(artistName);
    NSString *cleanAlbum = CleanTitleForSearch(albumName);

    NSString *term = [NSString stringWithFormat:@"%@ %@", cleanSong ?: @"", mainArtist ?: @""];
    term = [term stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (term.length == 0) return nil;

    NSArray<NSString *> *countries = @[@"us", @"cn", @"hk"];
    NSMutableArray<NSString *> *candidateAlbums = [NSMutableArray array];
    NSMutableSet<NSString *> *seenAlbumIds = [NSMutableSet set];

    NSString *normSong = NormalizeForMatch(cleanSong);
    NSString *normArtist = NormalizeForMatch(mainArtist);
    NSString *normAlbum = NormalizeForMatch(cleanAlbum);
    NSInteger lastStatus = 0;
    NSError *lastErr = nil;
    NSString *lastUrl = @"";
    NSUInteger totalResults = 0;

    for (NSString *country in countries) {
        NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
        comp.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"term" value:term],
            [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
            [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
            [NSURLQueryItem queryItemWithName:@"country" value:country],
            [NSURLQueryItem queryItemWithName:@"limit" value:@"20"]
        ];
        NSURL *reqURL = comp.URL;
        lastUrl = reqURL.absoluteString ?: @"nil";
        if (!reqURL) continue;

        NSInteger status = 0;
        NSError *err = nil;
        NSData *data = SyncHTTPGetURL(reqURL, @{@"Accept": @"application/json"}, 8.0, &status, &err);
        lastStatus = status;
        if (err) lastErr = err;
        if (status != 200 || data.length == 0) continue;

        @try {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
            if (![results isKindOfClass:[NSArray class]]) continue;
            totalResults += results.count;

            for (NSDictionary *item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *trackName = [item[@"trackName"] isKindOfClass:[NSString class]] ? item[@"trackName"] : @"";
                NSString *artName = [item[@"artistName"] isKindOfClass:[NSString class]] ? item[@"artistName"] : @"";
                NSString *colName = [item[@"collectionName"] isKindOfClass:[NSString class]] ? item[@"collectionName"] : @"";
                NSString *colUrl = [item[@"collectionViewUrl"] isKindOfClass:[NSString class]] ? item[@"collectionViewUrl"] : nil;
                NSString *colId = item[@"collectionId"] ? [NSString stringWithFormat:@"%@", item[@"collectionId"]] : nil;
                if (!colUrl || !colId) continue;

                NSString *nTrack = NormalizeForMatch(trackName);
                NSString *nArt = NormalizeForMatch(artName);
                NSString *nCol = NormalizeForMatch(colName);

                BOOL trackMatch = (normSong.length > 0 && ([nTrack containsString:normSong] || [normSong containsString:nTrack]));
                BOOL artistMatch = (normArtist.length == 0 || [nArt containsString:normArtist] || [normArtist containsString:nArt]);
                BOOL albumMatch = (normAlbum.length > 0 && ([nCol containsString:normAlbum] || [normAlbum containsString:nCol]));

                if (!(trackMatch && artistMatch) && !(albumMatch && (trackMatch || artistMatch))) continue;

                if (![seenAlbumIds containsObject:colId]) {
                    [seenAlbumIds addObject:colId];
                    NSString *clean = CleanAppleAlbumURL(colUrl);
                    if (clean) [candidateAlbums addObject:clean];
                }
            }
        } @catch (__unused NSException *e) {}
    }

    if (candidateAlbums.count == 0) {
        WriteLog(@"[AMSearch] itunes status=%ld code=%ld err=%@ url=%@ results=%lu",
                 (long)lastStatus, (long)lastErr.code, lastErr.localizedDescription ?: @"none", lastUrl, (unsigned long)totalResults);
    }

    NSUInteger limit = MIN(candidateAlbums.count, (NSUInteger)6);
    for (NSUInteger i = 0; i < limit; i++) {
        NSString *albumUrl = candidateAlbums[i];
        NSString *m3u8 = FetchM3U8ViaM8tecURL(albumUrl);
        if (m3u8.length == 0) {
            m3u8 = FetchM3U8FromAppleWebHTML(albumUrl);
        }
        if (m3u8.length > 0) {
            WriteLog(@"找到 Apple Music 动态封面 (专辑 #%lu)", (unsigned long)(i + 1));
            NSString *mp4 = ResolveSingleMP4FromMasterM3U8(m3u8);
            if (mp4.length > 0) {
                WriteLog(@"解析到 Apple Music MP4 地址");
                return mp4;
            }
        }
    }

    NSString *searchM3u8 = nil;
    if (cleanAlbum.length > 0) {
        if (mainArtist.length > 0) {
            searchM3u8 = FetchM3U8ViaM8tecSearch(mainArtist, cleanAlbum);
        }
        if (searchM3u8.length == 0) {
            searchM3u8 = FetchM3U8ViaM8tecSearch(@"Various Artists", cleanAlbum);
        }
    }
    if (searchM3u8.length == 0 && mainArtist.length > 0 && cleanSong.length > 0) {
        searchM3u8 = FetchM3U8ViaM8tecSearch(mainArtist, cleanSong);
    }
    if (searchM3u8.length > 0) {
        WriteLog(@"找到 Apple Music 动态封面 (m8tec 搜索直 hit)");
        NSString *mp4 = ResolveSingleMP4FromMasterM3U8(searchM3u8);
        if (mp4.length > 0) {
            WriteLog(@"解析到 Apple Music MP4 地址");
            return mp4;
        }
    }

    WriteLog(@"Apple Music 已检查 %lu 张专辑，均无动态封面", (unsigned long)limit);
    return nil;
}

#pragma mark - 网易云 eapi 动态封面

static NSString *AES128ECBEncryptHex(NSString *plainText, NSString *keyStr) {
    NSData *plainData = [plainText dataUsingEncoding:NSUTF8StringEncoding];
    NSData *keyData = [keyStr dataUsingEncoding:NSUTF8StringEncoding];
    size_t outCapacity = plainData.length + kCCBlockSizeAES128;
    void *outBuf = malloc(outCapacity);
    if (!outBuf) return nil;

    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding | kCCOptionECBMode,
                                 keyData.bytes, kCCKeySizeAES128, NULL,
                                 plainData.bytes, plainData.length,
                                 outBuf, outCapacity, &outLen);
    if (st != kCCSuccess) {
        free(outBuf);
        return nil;
    }

    const unsigned char *bytes = (const unsigned char *)outBuf;
    NSMutableString *hex = [NSMutableString stringWithCapacity:outLen * 2];
    for (size_t i = 0; i < outLen; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
    }
    free(outBuf);
    return hex;
}

static NSString *NetEaseEAPIParams(NSString *apiPath, NSDictionary *payload) {
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:nil];
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"{}";
    NSString *signPlain = [NSString stringWithFormat:@"nobody%@use%@md5forencrypt", apiPath, jsonStr];
    NSString *sign = MD5Hex(signPlain);
    NSString *fullPlain = [NSString stringWithFormat:@"%@-36cd479b6b5-%@-36cd479b6b5-%@", apiPath, jsonStr, sign];
    return AES128ECBEncryptHex(fullPlain, @"e82ckenh8dichen8");
}

static NSString *FetchNetEaseDynamicCoverURL(NSString *songName, NSString *artistName) {
    NSString *musicU = CurrentMusicU();
    if (musicU.length == 0) {
        WriteLog(@"未找到 MUSIC_U，跳过网易云接口");
        return nil;
    }

    NSString *keyword = [NSString stringWithFormat:@"%@ %@", songName ?: @"", artistName ?: @""];
    keyword = [keyword stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (keyword.length == 0) return nil;

    NSString *cookieHeader = [NSString stringWithFormat:@"MUSIC_U=%@; os=iOS;", musicU];
    NSDictionary *headers = @{
        @"Cookie": cookieHeader,
        @"User-Agent": @"NeteaseMusic/9.0.0 (iPhone; iOS 18.0; Scale/3.00)"
    };

    NSString *searchParams = NetEaseEAPIParams(@"/api/cloudsearch/pc", @{
        @"s": keyword,
        @"type": @1,
        @"limit": @5,
        @"offset": @0
    });
    if (searchParams.length == 0) return nil;

    NSData *searchResp = SyncHTTPPostForm(@"https://interface.music.163.com/eapi/cloudsearch/pc",
                                          [NSString stringWithFormat:@"params=%@", searchParams],
                                          headers, 8.0);
    if (searchResp.length == 0) return nil;

    NSString *songID = nil;
    @try {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:searchResp options:0 error:nil];
        NSArray *songs = json[@"result"][@"songs"];
        if ([songs isKindOfClass:[NSArray class]] && songs.count > 0) {
            NSDictionary *first = songs.firstObject;
            if ([first isKindOfClass:[NSDictionary class]] && first[@"id"]) {
                songID = [NSString stringWithFormat:@"%@", first[@"id"]];
            }
        }
    } @catch (__unused NSException *e) {}

    if (songID.length == 0) {
        WriteLog(@"网易云未匹配到 songID");
        return nil;
    }
    WriteLog(@"网易云匹配到 songID: %@", songID);

    NSString *coverParams = NetEaseEAPIParams(@"/api/songplay/dynamic-cover", @{
        @"songId": songID
    });
    if (coverParams.length == 0) return nil;

    NSData *coverResp = SyncHTTPPostForm(@"https://interface.music.163.com/eapi/songplay/dynamic-cover",
                                         [NSString stringWithFormat:@"params=%@", coverParams],
                                         headers, 8.0);
    if (coverResp.length == 0) return nil;

    @try {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:coverResp options:0 error:nil];
        NSInteger code = [json[@"code"] integerValue];
        NSString *url = nil;
        id dataObj = json[@"data"];
        if ([dataObj isKindOfClass:[NSDictionary class]]) {
            if ([dataObj[@"videoPlayUrl"] isKindOfClass:[NSString class]]) {
                url = dataObj[@"videoPlayUrl"];
            } else if ([dataObj[@"coverUrl"] isKindOfClass:[NSString class]] && [dataObj[@"coverUrl"] containsString:@".mp4"]) {
                url = dataObj[@"coverUrl"];
            }
        }
        WriteLog(@"网易云接口返回 code=%ld, url=%@", (long)code, url.length > 0 ? url : @"空");
        return url.length > 0 ? url : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - 视频 3:4 适配、首帧提取与 7 种随机动效合成

static UIImage *Extract3x4PreviewImage(NSString *mp4Path) {
    if (mp4Path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:mp4Path]) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:mp4Path] options:nil];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        NSError *err = nil;
        CGImageRef cgImg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
        if (cgImg) {
            UIImage *img = [UIImage imageWithCGImage:cgImg];
            CGImageRelease(cgImg);
            if (img.size.width > 0 && img.size.height > 0) {
                WriteLog(@"从视频首帧提取预览图成功: %dx%d", (int)img.size.width, (int)img.size.height);
                return img;
            }
        }
    }
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(540, 720), YES, 1.0);
    [[UIColor blackColor] setFill];
    UIRectFill(CGRectMake(0, 0, 540, 720));
    UIImage *fallback = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return fallback;
}

static BOOL EnsureVideo3x4Sync(NSString *rawPath, NSString *outPath) {
    if (![[NSFileManager defaultManager] fileExistsAtPath:rawPath]) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:rawPath] options:nil];
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *vTrack = videoTracks.firstObject;
    if (!vTrack) return NO;

    CGSize natSize = CGSizeApplyAffineTransform(vTrack.naturalSize, vTrack.preferredTransform);
    CGFloat srcW = fabs(natSize.width);
    CGFloat srcH = fabs(natSize.height);
    if (srcW < 10 || srcH < 10) return NO;

    CGFloat ratio = srcW / srcH;
    if (fabs(ratio - 0.75) < 0.02) {
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        BOOL copied = [[NSFileManager defaultManager] copyItemAtPath:rawPath toPath:outPath error:nil];
        if (copied) {
            WriteLog(@"视频已是 3:4 (%dx%d), 免裁切直接使用", (int)srcW, (int)srcH);
            return YES;
        }
    }

    WriteLog(@"原视频 %dx%d, 裁切至 3:4", (int)srcW, (int)srcH);
    CGFloat targetW = srcW;
    CGFloat targetH = srcH;
    if (ratio > 0.75) {
        targetW = floor(srcH * 0.75 / 2.0) * 2.0;
    } else {
        targetH = floor(srcW / 0.75 / 2.0) * 2.0;
    }

    AVMutableComposition *comp = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration) ofTrack:vTrack atTime:kCMTimeZero error:nil];

    AVMutableVideoComposition *videoComp = [AVMutableVideoComposition videoComposition];
    videoComp.renderSize = CGSizeMake(targetW, targetH);
    videoComp.frameDuration = CMTimeMake(1, 30);

    AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    inst.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);

    AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:compTrack];
    CGAffineTransform t = vTrack.preferredTransform;
    CGRect transformedRect = CGRectApplyAffineTransform(CGRectMake(0, 0, vTrack.naturalSize.width, vTrack.naturalSize.height), t);
    CGFloat offsetX = -transformedRect.origin.x - (srcW - targetW) * 0.5;
    CGFloat offsetY = -transformedRect.origin.y - (srcH - targetH) * 0.5;
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(offsetX, offsetY));
    [layerInst setTransform:t atTime:kCMTimeZero];

    inst.layerInstructions = @[layerInst];
    videoComp.instructions = @[inst];

    NSString *tmpOut = [outPath stringByAppendingString:@".tmp.mp4"];
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];

    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:comp presetName:AVAssetExportPresetHighestQuality];
    exporter.videoComposition = videoComp;
    exporter.outputURL = [NSURL fileURLWithPath:tmpOut];
    exporter.outputFileType = AVFileTypeMPEG4;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)));

    if (exporter.status == AVAssetExportSessionStatusCompleted && [[NSFileManager defaultManager] fileExistsAtPath:tmpOut]) {
        [[NSFileManager defaultManager] moveItemAtPath:tmpOut toPath:outPath error:nil];
        WriteLog(@"视频裁切导出成功");
        return YES;
    }
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    WriteLog(@"视频裁切导出失败 status=%ld", (long)exporter.status);
    return NO;
}

static UIImage *MakeAspectFillImage(UIImage *src, CGSize targetSize) {
    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    CGFloat imgW = MAX(src.size.width, 1.0);
    CGFloat imgH = MAX(src.size.height, 1.0);
    CGFloat scale = MAX(targetSize.width / imgW, targetSize.height / imgH);
    CGFloat drawW = imgW * scale;
    CGFloat drawH = imgH * scale;
    [src drawInRect:CGRectMake((targetSize.width - drawW) * 0.5, (targetSize.height - drawH) * 0.5, drawW, drawH)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

static UIImage *MakeBlurredBackdropImage(UIImage *src, CGSize targetSize) {
    CGFloat padW = targetSize.width * 1.25;
    CGFloat padH = targetSize.height * 1.25;
    UIImage *expanded = MakeAspectFillImage(src, CGSizeMake(padW, padH));

    UIImage *blurred = nil;
    static dispatch_once_t ciOnce;
    dispatch_once(&ciOnce, ^{
        dlopen("/System/Library/Frameworks/CoreImage.framework/CoreImage", RTLD_LAZY);
    });
    Class ciImageCls = NSClassFromString(@"CIImage");
    Class ciFilterCls = NSClassFromString(@"CIFilter");
    Class ciContextCls = NSClassFromString(@"CIContext");

    if (ciImageCls && ciFilterCls && ciContextCls && expanded.CGImage) {
        id ciInput = ((id (*)(id, SEL, CGImageRef))objc_msgSend)((id)ciImageCls, NSSelectorFromString(@"imageWithCGImage:"), expanded.CGImage);
        id filter = ((id (*)(id, SEL, NSString *))objc_msgSend)((id)ciFilterCls, NSSelectorFromString(@"filterWithName:"), @"CIGaussianBlur");
        if (ciInput && filter) {
            [filter setValue:ciInput forKey:@"inputImage"];
            [filter setValue:@(32.0) forKey:@"inputRadius"];
            id ciOutput = [filter valueForKey:@"outputImage"];
            id ctx = ((id (*)(id, SEL, id))objc_msgSend)((id)ciContextCls, NSSelectorFromString(@"contextWithOptions:"), nil);
            if (ciOutput && ctx) {
                CGRect cropRect = CGRectMake((padW - targetSize.width) * 0.5,
                                             (padH - targetSize.height) * 0.5,
                                             targetSize.width,
                                             targetSize.height);
                CGImageRef cgOut = ((CGImageRef (*)(id, SEL, id, CGRect))objc_msgSend)(ctx, NSSelectorFromString(@"createCGImage:fromRect:"), ciOutput, cropRect);
                if (cgOut) {
                    blurred = [UIImage imageWithCGImage:cgOut];
                    CGImageRelease(cgOut);
                }
            }
        }
    }

    if (!blurred) {
        blurred = MakeAspectFillImage(src, targetSize);
    }

    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    [blurred drawInRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
    [[UIColor colorWithWhite:0.0 alpha:0.28] setFill];
    UIRectFillUsingBlendMode(CGRectMake(0, 0, targetSize.width, targetSize.height), kCGBlendModeNormal);
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

static UIImage *MakeFloatingCardImage(UIImage *src, CGFloat cardSize, CGFloat canvasSize) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(canvasSize, canvasSize), NO, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();

    CGFloat origin = (canvasSize - cardSize) * 0.5;
    CGRect cardRect = CGRectMake(origin, origin, cardSize, cardSize);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:cardRect cornerRadius:26.0];

    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 14), 24.0, [UIColor colorWithWhite:0.0 alpha:0.55].CGColor);
    [[UIColor blackColor] setFill];
    [path fill];
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    [path addClip];
    CGFloat imgW = MAX(src.size.width, 1.0);
    CGFloat imgH = MAX(src.size.height, 1.0);
    CGFloat fillScale = MAX(cardSize / imgW, cardSize / imgH);
    CGFloat drawW = imgW * fillScale;
    CGFloat drawH = imgH * fillScale;
    [src drawInRect:CGRectMake(CGRectGetMidX(cardRect) - drawW * 0.5, CGRectGetMidY(cardRect) - drawH * 0.5, drawW, drawH)];
    CGContextRestoreGState(ctx);

    [[UIColor colorWithWhite:1.0 alpha:0.18] setStroke];
    path.lineWidth = 1.5;
    [path stroke];

    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

// 3D 前景层：全幅清晰封面 + 径向羽化（中心清晰、边缘透明），与模糊背景层合成模拟景深
// 注：无真抠图（未链接 Vision），是中心清晰区+边缘模糊区的模拟景深
static UIImage *MakeFeatheredForegroundImage(UIImage *src, CGSize targetSize) {
    UIImage *full = MakeAspectFillImage(src, targetSize);
    if (!full) return nil;
    UIGraphicsBeginImageContextWithOptions(targetSize, NO, 1.0);
    [full drawInRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    NSArray *colors = @[
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor
    ];
    CGFloat locs[] = {0.0, 0.55, 1.0};
    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, locs);
    if (grad) {
        CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
        CGPoint center = CGPointMake(targetSize.width * 0.5, targetSize.height * 0.46);
        CGFloat outerR = MAX(targetSize.width, targetSize.height) * 0.62;
        CGContextDrawRadialGradient(ctx, grad, center, 0.0, center, outerR,
                                    kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(grad);
    }
    CGColorSpaceRelease(cs);
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}


// 3D 主体分割：Vision 前景实例蒙版（动态加载，不链接 Vision 框架）
// 成功返回主体抠图前景层（透明底）；失败/无主体返回 nil，调用方回退中心景深
static UIImage *MakeSubjectForegroundImage(UIImage *src, CGSize targetSize) {
    UIImage *full = MakeAspectFillImage(src, targetSize);
    if (!full || !full.CGImage) return nil;
    @try {
        dlopen("/System/Library/Frameworks/Vision.framework/Vision", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/CoreImage.framework/CoreImage", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", RTLD_LAZY);
        Class reqCls = NSClassFromString(@"VNGenerateForegroundInstanceMaskRequest");
        Class handlerCls = NSClassFromString(@"VNImageRequestHandler");
        if (!reqCls || !handlerCls) {
            WriteLog(@"[3D] 回退中心景深: Vision 类不可用");
            return nil;
        }
        id request = [[reqCls alloc] init];
        id handler = ((id (*)(id, SEL, CGImageRef, NSDictionary *))objc_msgSend)(
            [handlerCls alloc], NSSelectorFromString(@"initWithCGImage:options:"), full.CGImage, @{});
        if (!request || !handler) {
            WriteLog(@"[3D] 回退中心景深: Vision 请求创建失败");
            return nil;
        }
        NSError *err = nil;
        BOOL ok = ((BOOL (*)(id, SEL, NSArray *, NSError **))objc_msgSend)(
            handler, NSSelectorFromString(@"performRequests:error:"), @[request], &err);
        NSArray *results = ok ? [request valueForKey:@"results"] : nil;
        id obs = results.firstObject;
        if (!ok || !obs) {
            WriteLog(@"[3D] 回退中心景深: Vision 分割无结果 err=%@", err.localizedDescription ?: @"none");
            return nil;
        }
        id instances = [obs valueForKey:@"allInstances"];
        if (!instances || [instances count] == 0) {
            WriteLog(@"[3D] 回退中心景深: 未检测到主体");
            return nil;
        }
        CVPixelBufferRef maskBuf = ((CVPixelBufferRef (*)(id, SEL, id, id, NSError **))objc_msgSend)(
            obs, NSSelectorFromString(@"generateScaledMaskForImageForInstances:fromRequestHandler:error:"),
            instances, handler, &err);
        if (!maskBuf) {
            WriteLog(@"[3D] 回退中心景深: 蒙版生成失败 err=%@", err.localizedDescription ?: @"none");
            return nil;
        }
        // 直接读蒙版像素手动合成，不经 CIImage 渲染：
        // 旧版把蒙版经 CIImage->CGImage 后用 destinationIn 合成，蒙版的
        // alpha/极性在 CI 渲染后不可靠，真机出现白剪影+黑背景（蒙版本身当前景）。
        // Vision 实例蒙版极性：255=前景主体，0=背景。
        size_t (*pW)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferGetWidth");
        size_t (*pH)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferGetHeight");
        size_t (*pBPR)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBytesPerRow");
        uint32_t (*pFmt)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferGetPixelFormatType");
        int32_t (*pLock)(CVPixelBufferRef, uint64_t) = dlsym(RTLD_DEFAULT, "CVPixelBufferLockBaseAddress");
        int32_t (*pUnlock)(CVPixelBufferRef, uint64_t) = dlsym(RTLD_DEFAULT, "CVPixelBufferUnlockBaseAddress");
        void *(*pBase)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBaseAddress");
        void (*pRel)(CVPixelBufferRef) = dlsym(RTLD_DEFAULT, "CVPixelBufferRelease");
        if (!pW || !pH || !pBPR || !pFmt || !pLock || !pUnlock || !pBase) {
            if (pRel) pRel(maskBuf);
            WriteLog(@"[3D] 回退中心景深: CoreVideo 符号不可用");
            return nil;
        }
        size_t mw = pW(maskBuf), mh = pH(maskBuf), mbpr = pBPR(maskBuf);
        uint32_t fmt = pFmt(maskBuf);
        // OneComponent8='L008'，OneComponent32Float='L00f'
        BOOL isFloat = (fmt == 0x4C303066);
        if (mw == 0 || mh == 0 || (fmt != 0x4C303038 && !isFloat)) {
            if (pRel) pRel(maskBuf);
            WriteLog(@"[3D] 回退中心景深: 蒙版格式不支持 fmt=0x%x %zux%zu", fmt, mw, mh);
            return nil;
        }
        NSInteger tw = (NSInteger)targetSize.width, th = (NSInteger)targetSize.height;
        uint8_t *alpha = calloc((size_t)(tw * th), 1);
        if (!alpha) { if (pRel) pRel(maskBuf); return nil; }
        pLock(maskBuf, 1 /* kCVPixelBufferLock_ReadOnly */);
        const uint8_t *mbase = (const uint8_t *)pBase(maskBuf);
        long long hit = 0;
        for (NSInteger y = 0; y < th; y++) {
            size_t sy = (size_t)((double)y * (double)mh / (double)th);
            if (sy >= mh) sy = mh - 1;
            for (NSInteger x = 0; x < tw; x++) {
                size_t sx = (size_t)((double)x * (double)mw / (double)tw);
                if (sx >= mw) sx = mw - 1;
                uint8_t v;
                if (isFloat) {
                    float fv = ((const float *)(mbase + sy * mbpr))[sx];
                    if (fv < 0) fv = 0; if (fv > 1) fv = 1;
                    v = (uint8_t)(fv * 255.0f);
                } else {
                    v = mbase[sy * mbpr + sx];
                }
                alpha[y * tw + x] = v;
                if (v > 128) hit++;
            }
        }
        pUnlock(maskBuf, 1);
        if (pRel) pRel(maskBuf);
        CGFloat coverage = (CGFloat)hit / (CGFloat)(tw * th);
        if (coverage < 0.03 || coverage > 0.85) {
            free(alpha);
            WriteLog(@"[3D] 回退中心景深: 主体覆盖率异常 %.2f", coverage);
            return nil;
        }
        // 羽化：alpha 两遍盒式模糊（半径 2），防抠图锯齿
        {
            uint8_t *tmp = calloc((size_t)(tw * th), 1);
            if (tmp) {
                for (NSInteger y = 0; y < th; y++) {
                    for (NSInteger x = 0; x < tw; x++) {
                        NSInteger sum = 0, cnt = 0;
                        for (NSInteger dx = -2; dx <= 2; dx++) {
                            NSInteger xx = x + dx;
                            if (xx < 0 || xx >= tw) continue;
                            sum += alpha[y * tw + xx]; cnt++;
                        }
                        tmp[y * tw + x] = (uint8_t)(sum / cnt);
                    }
                }
                for (NSInteger y = 0; y < th; y++) {
                    for (NSInteger x = 0; x < tw; x++) {
                        NSInteger sum = 0, cnt = 0;
                        for (NSInteger dy = -2; dy <= 2; dy++) {
                            NSInteger yy = y + dy;
                            if (yy < 0 || yy >= th) continue;
                            sum += tmp[yy * tw + x]; cnt++;
                        }
                        alpha[y * tw + x] = (uint8_t)(sum / cnt);
                    }
                }
                free(tmp);
            }
        }
        // 原图渲染到 RGBA，再逐像素合成：前景 RGB=原图色彩，alpha=蒙版（预乘）
        uint8_t *coverPx = calloc((size_t)(tw * th * 4), 1);
        uint8_t *fgPx = calloc((size_t)(tw * th * 4), 1);
        if (!coverPx || !fgPx) { free(alpha); free(coverPx); free(fgPx); return nil; }
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cctx = CGBitmapContextCreate(coverPx, tw, th, 8, tw * 4, rgb,
                                                  kCGImageAlphaPremultipliedLast);
        if (!cctx) {
            free(alpha); free(coverPx); free(fgPx); CGColorSpaceRelease(rgb);
            WriteLog(@"[3D] 回退中心景深: 封面像素渲染失败");
            return nil;
        }
        CGContextDrawImage(cctx, CGRectMake(0, 0, tw, th), full.CGImage);
        CGContextRelease(cctx);
        double coverSat = 0, fgSat = 0; long long satN = 0, fgN = 0;
        for (NSInteger i = 0; i < tw * th; i++) {
            uint8_t r = coverPx[i * 4], g = coverPx[i * 4 + 1], b = coverPx[i * 4 + 2];
            uint8_t a = alpha[i];
            fgPx[i * 4]     = (uint8_t)((r * a) / 255);
            fgPx[i * 4 + 1] = (uint8_t)((g * a) / 255);
            fgPx[i * 4 + 2] = (uint8_t)((b * a) / 255);
            fgPx[i * 4 + 3] = a;
            if ((i % 97) == 0) {
                int mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
                coverSat += (mx - mn); satN++;
                if (a > 200) { fgSat += (mx - mn); fgN++; }
            }
        }
        free(alpha); free(coverPx);
        // 自检：原图有色彩但前景主体近乎无彩（白/黑剪影）= 合成异常，回退
        double coverSatAvg = satN ? coverSat / satN : 0;
        double fgSatAvg = fgN ? fgSat / fgN : 0;
        if (fgN > 20 && coverSatAvg > 25 && fgSatAvg < 8) {
            free(fgPx); CGColorSpaceRelease(rgb);
            WriteLog(@"[3D] 回退中心景深: 前景色彩自检异常 coverSat=%.0f fgSat=%.0f", coverSatAvg, fgSatAvg);
            return nil;
        }
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, fgPx, (size_t)(tw * th * 4), NULL);
        CGImageRef fgCG = prov ? CGImageCreate(tw, th, 8, 32, tw * 4, rgb,
                                               kCGImageAlphaPremultipliedLast,
                                               prov, NULL, NO, kCGRenderingIntentDefault) : NULL;
        if (prov) CGDataProviderRelease(prov);
        CGColorSpaceRelease(rgb);
        if (!fgCG) {
            free(fgPx);
            WriteLog(@"[3D] 回退中心景深: 前景图创建失败");
            return nil;
        }
        UIImage *out = [UIImage imageWithCGImage:fgCG];
        CGImageRelease(fgCG);
        // fgPx 由 CGImage 数据提供者引用，进程内常驻小块内存不释放，避免悬空
        WriteLog(@"[3D] 主体分割成功 coverage=%.2f", coverage);
        return out;
    } @catch (NSException *e) {
        WriteLog(@"[3D] 回退中心景深: 异常 %@", e.reason ?: e.name);
        return nil;
    }
}

typedef NS_ENUM(NSInteger, CodaDynamicStyle) {
    CodaDynamicStyleBreathing = 0,
    CodaDynamicStylePendulumCard = 1,
    CodaDynamicStyleFloatingCard = 2,
    CodaDynamicStyleShimmerSweep = 3,
    CodaDynamicStyleHaloPulse = 4,
    CodaDynamicStylePanoramicPan = 5,
    CodaDynamicStyleCinemaVignette = 6,
    CodaDynamicStyleDepth3D = 7
};

static BOOL GenerateRandomDynamicVideoSync(UIImage *coverImage, NSString *outPath, BOOL force3D) {
    if (!coverImage || !coverImage.CGImage || outPath.length == 0) return NO;

    static void *cvHandle = NULL;
    static int32_t (*pPoolCreate)(CFAllocatorRef, CVPixelBufferPoolRef, CVPixelBufferRef *) = NULL;
    static int32_t (*pLock)(CVPixelBufferRef, uint64_t) = NULL;
    static int32_t (*pUnlock)(CVPixelBufferRef, uint64_t) = NULL;
    static void *(*pGetBase)(CVPixelBufferRef) = NULL;
    static size_t (*pGetBytesPerRow)(CVPixelBufferRef) = NULL;
    static void (*pRelease)(CVPixelBufferRef) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cvHandle = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", RTLD_LAZY);
        pPoolCreate = dlsym(RTLD_DEFAULT, "CVPixelBufferPoolCreatePixelBuffer");
        pLock = dlsym(RTLD_DEFAULT, "CVPixelBufferLockBaseAddress");
        pUnlock = dlsym(RTLD_DEFAULT, "CVPixelBufferUnlockBaseAddress");
        pGetBase = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBaseAddress");
        pGetBytesPerRow = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBytesPerRow");
        pRelease = dlsym(RTLD_DEFAULT, "CVPixelBufferRelease");
    });
    if (!pPoolCreate || !pLock || !pUnlock || !pGetBase || !pGetBytesPerRow || !pRelease) {
        WriteLog(@"CoreVideo 符号解析失败，跳过动态合成");
        return NO;
    }

    const NSInteger width = 540;
    const NSInteger height = 720;
    const NSInteger fps = 30;
    const NSInteger totalFrames = 180;

    CodaDynamicStyle style = force3D ? CodaDynamicStyleDepth3D
                                     : (CodaDynamicStyle)arc4random_uniform(7);
    NSArray<NSString *> *styleNames = @[
        @"呼吸缩放",
        @"微倾摇摆",
        @"悬浮卡片",
        @"极光流光",
        @"柔光光晕",
        @"全景平移",
        @"胶片暗角",
        @"3D景深"
    ];
    NSString *styleName = styleNames[(NSUInteger)style];

    NSString *tmpOut = [outPath stringByAppendingString:@".fx.tmp.mp4"];
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];

    NSError *writerErr = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:tmpOut] fileType:AVFileTypeMPEG4 error:&writerErr];
    if (!writer || writerErr) return NO;

    NSDictionary *videoSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(width),
        AVVideoHeightKey: @(height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(2400000),
            AVVideoMaxKeyFrameIntervalKey: @(30)
        }
    };
    AVAssetWriterInput *writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    writerInput.expectsMediaDataInRealTime = NO;

    NSDictionary *pbAttrs = @{
        @"PixelFormatType": @(kCVPixelFormatType_32BGRA),
        @"Width": @(width),
        @"Height": @(height),
        @"CGImageCompatibility": @YES,
        @"CGBitmapContextCompatibility": @YES
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:writerInput sourcePixelBufferAttributes:pbAttrs];

    if (![writer canAddInput:writerInput]) return NO;
    [writer addInput:writerInput];
    if (![writer startWriting]) return NO;
    [writer startSessionAtSourceTime:kCMTimeZero];

    UIImage *fullCoverImg = nil;
    UIImage *backdropImg = nil;
    UIImage *cardImg = nil;
    UIImage *foregroundImg = nil;

    if (style == CodaDynamicStyleBreathing ||
        style == CodaDynamicStyleShimmerSweep ||
        style == CodaDynamicStylePanoramicPan ||
        style == CodaDynamicStyleCinemaVignette) {
        fullCoverImg = MakeAspectFillImage(coverImage, CGSizeMake(width, height));
    } else if (style == CodaDynamicStyleDepth3D) {
        backdropImg = MakeBlurredBackdropImage(coverImage, CGSizeMake(width, height));
        foregroundImg = MakeSubjectForegroundImage(coverImage, CGSizeMake(width, height));
        if (!foregroundImg) foregroundImg = MakeFeatheredForegroundImage(coverImage, CGSizeMake(width, height));
    } else {
        backdropImg = MakeBlurredBackdropImage(coverImage, CGSizeMake(width, height));
        cardImg = MakeFloatingCardImage(coverImage, 400.0, 480.0);
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;

    CGGradientRef shimmerGradient = NULL;
    CGGradientRef haloGradient = NULL;
    CGGradientRef vignetteGradient = NULL;

    if (style == CodaDynamicStyleShimmerSweep) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.24].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        CGFloat locs[] = {0.0, 0.5, 1.0};
        shimmerGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    } else if (style == CodaDynamicStyleHaloPulse) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        CGFloat locs[] = {0.0, 0.55, 1.0};
        haloGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    } else if (style == CodaDynamicStyleDepth3D) {
        NSArray *vColors = @[
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.16].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.5].CGColor
        ];
        CGFloat vLocs[] = {0.0, 0.62, 1.0};
        vignetteGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)vColors, vLocs);
        NSArray *sColors = @[
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.16].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        CGFloat sLocs[] = {0.0, 0.5, 1.0};
        shimmerGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)sColors, sLocs);
    } else if (style == CodaDynamicStyleCinemaVignette) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.18].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.56].CGColor
        ];
        CGFloat locs[] = {0.0, 0.62, 1.0};
        vignetteGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    }

    BOOL failed = NO;
    for (NSInteger i = 0; i < totalFrames; i++) {
        @autoreleasepool {
            int waitCount = 0;
            while (!writerInput.readyForMoreMediaData && waitCount < 400) {
                [NSThread sleepForTimeInterval:0.005];
                waitCount++;
            }
            if (!writerInput.readyForMoreMediaData) {
                failed = YES;
                break;
            }

            CVPixelBufferRef pb = NULL;
            if (pPoolCreate(kCFAllocatorDefault, adaptor.pixelBufferPool, &pb) != 0 || !pb) {
                failed = YES;
                break;
            }

            pLock(pb, 0);
            void *baseAddress = pGetBase(pb);
            size_t bytesPerRow = pGetBytesPerRow(pb);
            CGContextRef ctx = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace, bitmapInfo);
            if (ctx) {
                double t = (double)i / (double)totalFrames;
                double wave = 0.5 - 0.5 * cos(2.0 * M_PI * t);
                CGPoint center = CGPointMake((CGFloat)width * 0.5, (CGFloat)height * 0.5);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);

                if (style == CodaDynamicStyleBreathing && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.07 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                } else if (style == CodaDynamicStylePendulumCard && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    CGFloat angle = (CGFloat)((2.5 * M_PI / 180.0) * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(6.0 * sin(4.0 * M_PI * t));
                    CGFloat cSize = 472.0;
                    CGContextSaveGState(ctx);
                    CGContextTranslateCTM(ctx, center.x, center.y + dy);
                    CGContextRotateCTM(ctx, angle);
                    CGContextDrawImage(ctx, CGRectMake(-cSize * 0.5, -cSize * 0.5, cSize, cSize), cardImg.CGImage);
                    CGContextRestoreGState(ctx);

                } else if (style == CodaDynamicStyleFloatingCard && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    CGFloat dx = (CGFloat)(8.0 * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(12.0 * cos(2.0 * M_PI * t));
                    CGFloat scale = 1.0 + 0.035 * (CGFloat)wave;
                    CGFloat cSize = 480.0 * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - cSize) * 0.5 + dx, ((CGFloat)height - cSize) * 0.5 + dy, cSize, cSize);
                    CGContextDrawImage(ctx, drawRect, cardImg.CGImage);

                } else if (style == CodaDynamicStyleShimmerSweep && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.04 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                    if (shimmerGradient && t < 0.75) {
                        double p = t / 0.75;
                        CGFloat offset = (CGFloat)(-450.0 + p * 1450.0);
                        CGPoint startPt = CGPointMake(offset - 160.0, offset - 220.0);
                        CGPoint endPt = CGPointMake(offset + 160.0, offset + 220.0);
                        CGContextDrawLinearGradient(ctx, shimmerGradient, startPt, endPt, 0);
                    }

                } else if (style == CodaDynamicStyleHaloPulse && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    if (haloGradient) {
                        CGFloat glowRadius = 215.0 + 95.0 * (CGFloat)wave;
                        CGContextDrawRadialGradient(ctx, haloGradient, center, 80.0, center, glowRadius, 0);
                    }
                    CGFloat scale = 1.0 + 0.03 * (CGFloat)wave;
                    CGFloat cSize = 468.0 * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - cSize) * 0.5, ((CGFloat)height - cSize) * 0.5, cSize, cSize);
                    CGContextDrawImage(ctx, drawRect, cardImg.CGImage);

                } else if (style == CodaDynamicStylePanoramicPan && fullCoverImg.CGImage) {
                    CGFloat scale = 1.14;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGFloat maxX = (drawW - (CGFloat)width) * 0.45;
                    CGFloat maxY = (drawH - (CGFloat)height) * 0.42;
                    CGFloat dx = (CGFloat)(maxX * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(maxY * sin(4.0 * M_PI * t) * 0.65);
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5 + dx, ((CGFloat)height - drawH) * 0.5 + dy, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                } else if (style == CodaDynamicStyleCinemaVignette && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.06 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);
                    if (vignetteGradient) {
                        CGFloat outerR = 440.0 + 55.0 * (CGFloat)(1.0 - wave);
                        CGContextDrawRadialGradient(ctx, vignetteGradient, center, 150.0, center, outerR, kCGGradientDrawsAfterEndLocation);
                    }
                } else if (style == CodaDynamicStyleDepth3D && backdropImg.CGImage && foregroundImg.CGImage) {
                    // 背景层：放大+模糊，缓慢反向平移
                    CGFloat bgScale = 1.24;
                    CGFloat bgW = (CGFloat)width * bgScale;
                    CGFloat bgH = (CGFloat)height * bgScale;
                    CGFloat bgDx = (CGFloat)(-15.0 * sin(2.0 * M_PI * t));
                    CGFloat bgDy = (CGFloat)(-11.0 * cos(2.0 * M_PI * t));
                    CGContextDrawImage(ctx, CGRectMake(((CGFloat)width - bgW) * 0.5 + bgDx,
                                                       ((CGFloat)height - bgH) * 0.5 + bgDy,
                                                       bgW, bgH), backdropImg.CGImage);
                    // 前景层：羽化清晰区，正向平移+轻微缩放，与背景形成视差（往返运动无缝循环）
                    CGFloat fgScale = 1.07 + 0.045 * (CGFloat)wave;
                    CGFloat fgW = (CGFloat)width * fgScale;
                    CGFloat fgH = (CGFloat)height * fgScale;
                    CGFloat fgDx = (CGFloat)(26.0 * sin(2.0 * M_PI * t));
                    CGFloat fgDy = (CGFloat)(17.0 * cos(2.0 * M_PI * t));
                    CGContextSaveGState(ctx);
                    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10), 22.0,
                                                [UIColor colorWithWhite:0.0 alpha:0.5].CGColor);
                    CGContextDrawImage(ctx, CGRectMake(((CGFloat)width - fgW) * 0.5 + fgDx,
                                                       ((CGFloat)height - fgH) * 0.5 + fgDy,
                                                       fgW, fgH), foregroundImg.CGImage);
                    CGContextRestoreGState(ctx);
                    // 光泽扫过 + 暗角，增强立体感
                    if (shimmerGradient && t < 0.75) {
                        double p = t / 0.75;
                        CGFloat offset = (CGFloat)(-450.0 + p * 1450.0);
                        CGContextDrawLinearGradient(ctx, shimmerGradient,
                            CGPointMake(offset - 160.0, offset - 220.0),
                            CGPointMake(offset + 160.0, offset + 220.0), 0);
                    }
                    if (vignetteGradient) {
                        CGContextDrawRadialGradient(ctx, vignetteGradient, center, 170.0, center, 470.0,
                                                    kCGGradientDrawsAfterEndLocation);
                    }
                }
                CGContextRelease(ctx);
            }
            pUnlock(pb, 0);

            CMTime pts = CMTimeMake(i, (int32_t)fps);
            BOOL appended = [adaptor appendPixelBuffer:pb withPresentationTime:pts];
            pRelease(pb);
            if (!appended) {
                failed = YES;
                break;
            }
        }
    }

    if (shimmerGradient) CGGradientRelease(shimmerGradient);
    if (haloGradient) CGGradientRelease(haloGradient);
    if (vignetteGradient) CGGradientRelease(vignetteGradient);
    CGColorSpaceRelease(colorSpace);

    if (failed) {
        [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
        return NO;
    }

    [writerInput markAsFinished];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)));

    if (writer.status == AVAssetWriterStatusCompleted && [[NSFileManager defaultManager] fileExistsAtPath:tmpOut]) {
        [[NSFileManager defaultManager] moveItemAtPath:tmpOut toPath:outPath error:nil];
        WriteLog(@"静态封面动效 [%@] 生成成功: 540x720 (6s)", styleName);
        return YES;
    }

    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    WriteLog(@"静态封面动效 [%@] 生成失败 status=%ld", styleName, (long)writer.status);
    return NO;
}

#pragma mark - 锁屏动态封面注入

static id BuildAnimatedArtworkWithFile(NSString *mp4Path, UIImage *previewImage) {
    Class cls = NSClassFromString(@"MPMediaItemAnimatedArtwork");
    if (!cls || mp4Path.length == 0 || !previewImage) return nil;

    NSString *artworkID = [NSString stringWithFormat:@"coda_%@", MD5Hex(mp4Path)];
    NSURL *fileURL = [NSURL fileURLWithPath:mp4Path];

    id obj = [cls alloc];
    SEL initSel = NSSelectorFromString(@"initWithArtworkID:previewImageRequestHandler:videoAssetFileURLRequestHandler:");
    if (![obj respondsToSelector:initSel]) return nil;

    id (^previewHandler)(CGSize, void (^)(UIImage * _Nullable)) = ^id(CGSize requestedSize, void (^completion)(UIImage * _Nullable)) {
        WriteLog(@"系统请求预览图 size=%dx%d, 返回=%dx%d",
                 (int)requestedSize.width, (int)requestedSize.height,
                 (int)previewImage.size.width, (int)previewImage.size.height);
        if (completion) completion(previewImage);
        return nil;
    };

    id (^videoHandler)(CGSize, void (^)(NSURL * _Nullable)) = ^id(CGSize requestedSize, void (^completion)(NSURL * _Nullable)) {
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:mp4Path];
        WriteLog(@"系统请求视频文件 exists=%d, path=%@", exists ? 1 : 0, mp4Path.lastPathComponent);
        if (completion) completion(exists ? fileURL : nil);
        return nil;
    };

    return ((id (*)(id, SEL, NSString *, id, id))objc_msgSend)(obj, initSel, artworkID, previewHandler, videoHandler);
}

static void InjectAnimatedArtworkIntoCenter(id animatedArtwork, NSUInteger expectedGen) {
    if (!animatedArtwork) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized(gStateLock) {
            if (expectedGen != gPlaybackGeneration || !gLastNowPlayingInfo) return;
        }
        NSMutableDictionary *mutableInfo = [gLastNowPlayingInfo mutableCopy];
        mutableInfo[@"MPNowPlayingInfoProperty3x4AnimatedArtwork"] = animatedArtwork;
        MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
        center.nowPlayingInfo = mutableInfo;
        WriteLog(@"已注入锁屏动态封面 (isDefault=1): MPNowPlayingInfoProperty3x4AnimatedArtwork");
    });
}

static void ProcessCoverForSong(NSString *songName, NSString *artistName, NSString *albumName, NSString *songKey, UIImage *staticCover, NSUInteger gen, void (^completion)(BOOL success, NSString *reason));
static void CDCSetupCustomEntry(void);

#pragma mark - 主流程调度

static void ProcessCoverForSong(NSString *songName, NSString *artistName, NSString *albumName, NSString *songKey, UIImage *staticCover, NSUInteger gen, void (^completion)(BOOL success, NSString *reason)) {
    BOOL is3D = CDCIs3DMode();
    NSString *modeSongKey = CDCCacheSongKey(songKey);
    NSString *cacheKey = MD5Hex(songKey);
    NSString *officialMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", cacheKey]];
    // 3D 缓存与视频模式分开命名，避免串缓存
    NSString *fxMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:
        [NSString stringWithFormat:is3D ? @"%@_v3_3d_fx_3x4.mp4" : @"%@_v4_fx_3x4.mp4", cacheKey]];

    if (is3D) {
        // 3D 模式：不用视频，跳过官方视频查询/下载，静态封面直接生成景深动效
        if (!staticCover) {
            WriteLog(@"[3D] 无静态封面，无法生成 3D 效果: %@", songKey);
            @synchronized(gStateLock) { [gInFlightSongs removeObject:modeSongKey]; }
            if (completion) completion(NO, @"无静态封面，3D 效果无法生成");
            return;
        }
        BOOL hasFx = [[NSFileManager defaultManager] fileExistsAtPath:fxMp4Path];
        if (hasFx) {
            WriteLog(@"[3D] 命中本地 3D 动效缓存");
            TouchCacheFile(fxMp4Path);
        } else {
            hasFx = GenerateRandomDynamicVideoSync(staticCover, fxMp4Path, YES);
            if (hasFx) {
                TouchCacheFile(fxMp4Path);
                CleanupVideoCacheIfNeeded(NO);
            }
        }
        if (hasFx) {
            UIImage *preview = Extract3x4PreviewImage(fxMp4Path);
            id animated = BuildAnimatedArtworkWithFile(fxMp4Path, preview);
            if (animated) {
                @synchronized(gStateLock) {
                    gAnimatedArtworkCache[modeSongKey] = animated;
                    [gInFlightSongs removeObject:modeSongKey];
                }
                InjectAnimatedArtworkIntoCenter(animated, gen);
                if (completion) completion(YES, nil);
                return;
            }
        }
        @synchronized(gStateLock) { [gInFlightSongs removeObject:modeSongKey]; }
        if (completion) completion(NO, @"3D 动效生成失败");
        return;
    }

    if ([[NSFileManager defaultManager] fileExistsAtPath:officialMp4Path]) {
        WriteLog(@"命中本地视频缓存");
        TouchCacheFile(officialMp4Path);
        UIImage *preview = Extract3x4PreviewImage(officialMp4Path);
        id animated = BuildAnimatedArtworkWithFile(officialMp4Path, preview);
        if (animated) {
            @synchronized(gStateLock) {
                gAnimatedArtworkCache[modeSongKey] = animated;
                [gInFlightSongs removeObject:modeSongKey];
            }
            InjectAnimatedArtworkIntoCenter(animated, gen);
            if (completion) completion(YES, nil);
            return;
        }
    }

    BOOL alreadyCheckedNoOfficial = NO;
    @synchronized(gStateLock) {
        alreadyCheckedNoOfficial = [gNoOfficialVideoSongs containsObject:songKey];
    }

    if (!alreadyCheckedNoOfficial) {
        NSString *mp4Url = FetchAppleMusicMP4URL(songName, artistName, albumName);
        NSString *sourceName = @"Apple Music";

        if (mp4Url.length == 0) {
            mp4Url = FetchNetEaseDynamicCoverURL(songName, artistName);
            sourceName = @"网易云";
        }

        if (mp4Url.length > 0) {
            NSInteger status = 0;
            NSData *videoData = SyncHTTPGet(mp4Url, nil, 25.0, &status, nil);
            if (status == 200 && videoData.length > 1024) {
                WriteLog(@"%@ 视频下载成功", sourceName);
                NSString *rawPath = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", cacheKey]];
                [videoData writeToFile:rawPath atomically:YES];
                BOOL ok = EnsureVideo3x4Sync(rawPath, officialMp4Path);
                [[NSFileManager defaultManager] removeItemAtPath:rawPath error:nil];

                if (ok) {
                    TouchCacheFile(officialMp4Path);
                    CleanupVideoCacheIfNeeded(NO);
                    UIImage *preview = Extract3x4PreviewImage(officialMp4Path);
                    id animated = BuildAnimatedArtworkWithFile(officialMp4Path, preview);
                    if (animated) {
                        @synchronized(gStateLock) {
                            gAnimatedArtworkCache[modeSongKey] = animated;
                            [gInFlightSongs removeObject:modeSongKey];
                        }
                        InjectAnimatedArtworkIntoCenter(animated, gen);
                        if (completion) completion(YES, nil);
                        return;
                    }
                }
            } else {
                WriteLog(@"%@ 视频下载失败 status=%ld len=%lu", sourceName, (long)status, (unsigned long)videoData.length);
            }
        }

        @synchronized(gStateLock) {
            [gNoOfficialVideoSongs addObject:songKey];
        }
    }

    if (staticCover) {
        BOOL hasFx = [[NSFileManager defaultManager] fileExistsAtPath:fxMp4Path];
        if (hasFx) {
            WriteLog(@"命中本地随机动效缓存");
            TouchCacheFile(fxMp4Path);
        } else {
            hasFx = GenerateRandomDynamicVideoSync(staticCover, fxMp4Path, NO);
            if (hasFx) {
                TouchCacheFile(fxMp4Path);
                CleanupVideoCacheIfNeeded(NO);
            }
        }
        if (hasFx) {
            UIImage *preview = Extract3x4PreviewImage(fxMp4Path);
            id animated = BuildAnimatedArtworkWithFile(fxMp4Path, preview);
            if (animated) {
                @synchronized(gStateLock) {
                    gAnimatedArtworkCache[modeSongKey] = animated;
                    [gInFlightSongs removeObject:modeSongKey];
                }
                InjectAnimatedArtworkIntoCenter(animated, gen);
                if (completion) completion(YES, nil);
                return;
            }
        }
    }

    @synchronized(gStateLock) {
        if (staticCover) {
            gAnimatedArtworkCache[modeSongKey] = [NSNull null];
        }
        [gInFlightSongs removeObject:modeSongKey];
    }
    if (completion) completion(NO, staticCover ? @"动效生成失败" : @"无可用封面");
}

#pragma mark - Hook MPNowPlayingInfoCenter

static IMP orig_setNowPlayingInfo = NULL;
static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) {
        if (orig_setNowPlayingInfo) {
            ((void (*)(id, SEL, NSDictionary *))orig_setNowPlayingInfo)(self, _cmd, info);
        }
        return;
    }

    NSString *title = [info[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyTitle] : @"";
    NSString *artist = [info[MPMediaItemPropertyArtist] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyArtist] : @"";
    NSString *album = [info[MPMediaItemPropertyAlbumTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyAlbumTitle] : @"";

    NSString *songName = title;
    NSString *artistName = artist;
    NSRange dotRange = [artist rangeOfString:@" · "];
    if (dotRange.location != NSNotFound) {
        songName = [[artist substringToIndex:dotRange.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        artistName = [[artist substringFromIndex:dotRange.location + dotRange.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }

    NSString *songKey = [NSString stringWithFormat:@"%@|%@", songName ?: @"", artistName ?: @""];
    NSMutableDictionary *modifiedInfo = [info mutableCopy];
    if (!CDCIsEnabled()) {
        [modifiedInfo removeObjectForKey:@"MPNowPlayingInfoProperty3x4AnimatedArtwork"];
        @synchronized(gStateLock) {
            gLastNowPlayingInfo = [info copy];
            if (![gLastObservedSongKey isEqualToString:songKey] && songName.length > 0) {
                gLastObservedSongKey = [songKey copy];
                gPlaybackGeneration++;
            }
        }
        if (orig_setNowPlayingInfo) {
            ((void (*)(id, SEL, NSDictionary *))orig_setNowPlayingInfo)(self, _cmd, modifiedInfo);
        }
        return;
    }
    BOOL shouldTriggerAsync = NO;
    NSUInteger activeGen = 0;

    @synchronized(gStateLock) {
        gLastNowPlayingInfo = [info copy];
        if (![gLastObservedSongKey isEqualToString:songKey] && songName.length > 0) {
            gLastObservedSongKey = [songKey copy];
            gPlaybackGeneration++;
            WriteLog(@"检测到切歌: %@", songKey);
        }
        activeGen = gPlaybackGeneration;

        NSString *modeSongKey = CDCCacheSongKey(songKey);
        id cached = gAnimatedArtworkCache[modeSongKey];
        if (cached && cached != [NSNull null]) {
            modifiedInfo[@"MPNowPlayingInfoProperty3x4AnimatedArtwork"] = cached;
        } else if (cached == nil && songName.length > 0 && ![gInFlightSongs containsObject:modeSongKey]) {
            [gInFlightSongs addObject:modeSongKey];
            shouldTriggerAsync = YES;
        }
    }

    if (orig_setNowPlayingInfo) {
        ((void (*)(id, SEL, NSDictionary *))orig_setNowPlayingInfo)(self, _cmd, modifiedInfo);
    }

    if (shouldTriggerAsync) {
        UIImage *staticCover = nil;
        @try {
            MPMediaItemArtwork *artwork = info[MPMediaItemPropertyArtwork];
            if ([artwork respondsToSelector:@selector(imageWithSize:)]) {
                staticCover = [artwork imageWithSize:CGSizeMake(720, 720)];
            }
        } @catch (__unused NSException *e) {}

        dispatch_async(gWorkQueue, ^{
            ProcessCoverForSong(songName, artistName, album, songKey, staticCover, activeGen, nil);
        });
    }
}

#pragma mark - 插件入口

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    gAnimatedArtworkCache = [NSMutableDictionary dictionary];
    gInFlightSongs = [NSMutableSet set];
    gNoOfficialVideoSongs = [NSMutableSet set];
    gStateLock = [[NSObject alloc] init];
    gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.work", DISPATCH_QUEUE_SERIAL);

    Method m1 = class_getInstanceMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:));
    if (m1) {
        orig_setNowPlayingInfo = method_setImplementation(m1, (IMP)hooked_setNowPlayingInfo);
    }

    Method m2 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:));
    if (m2) {
        orig_setValueForHTTPHeaderField = method_setImplementation(m2, (IMP)hooked_setValueForHTTPHeaderField);
    }

    Method m3 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:));
    if (m3) {
        orig_setAllHTTPHeaderFields = method_setImplementation(m3, (IMP)hooked_setAllHTTPHeaderFields);
    }

    WriteLog(@"=== 插件初始化成功 (Apple Music 独立防跳转会话 + 网易云 + 7种随机动效 + 200MB自动清理) ===");
    CleanupVideoCacheIfNeeded(YES);
    CDCSetupCustomEntry();
}

@interface CDCGestureHelper : NSObject
@property (nonatomic, copy) void (^onTriggered)(void);
- (void)cdc_handleLongPress:(UILongPressGestureRecognizer *)gesture;
@end

@implementation CDCGestureHelper
- (void)cdc_handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (gesture.numberOfTouches > 1) return;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    if (self.onTriggered) {
        self.onTriggered();
    }
}
@end

static CDCGestureHelper *CDCSharedGestureHelper(void) {
    static CDCGestureHelper *helper = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        helper = [[CDCGestureHelper alloc] init];
    });
    return helper;
}

static void CDCAttachLongPressToView(UIView *targetView, void (^onTriggered)(void)) {
    if (!targetView) return;
    CDCGestureHelper *helper = CDCSharedGestureHelper();
    helper.onTriggered = onTriggered;

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:helper action:@selector(cdc_handleLongPress:)];
    lp.minimumPressDuration = 3.0;
    lp.allowableMovement = 9.0;
    lp.numberOfTouchesRequired = 1;
    lp.cancelsTouchesInView = NO;
    [targetView addGestureRecognizer:lp];
}

static UIView *CDCKeyWindowRootView(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            if (window.isKeyWindow && window.rootViewController.view) {
                return window.rootViewController.view;
            }
        }
    }
    return nil;
}

static void CDCAttachLongPressToCurrentPage(void (^onTriggered)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *rootView = CDCKeyWindowRootView();
        if (!rootView) return;
        static const void *kCDCAttachedKey = &kCDCAttachedKey;
        if (objc_getAssociatedObject(rootView, kCDCAttachedKey)) return;
        objc_setAssociatedObject(rootView, kCDCAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CDCAttachLongPressToView(rootView, onTriggered);
    });
}

@interface CDCFloatingBadgeHelper : NSObject
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) NSTimer *hideTimer;
@property (nonatomic, copy) void (^onTap)(void);
- (void)cdc_showInView:(UIView *)parentView;
- (void)cdc_scheduleAutoHide;
- (void)cdc_buttonTapped;
@end

@implementation CDCFloatingBadgeHelper
- (void)cdc_showInView:(UIView *)parentView {
    if (!parentView) return;
    if (!self.button) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [btn setTitle:@"动态" forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        btn.backgroundColor = [UIColor colorWithRed:0.88 green:0.18 blue:0.20 alpha:0.95];
        btn.layer.cornerRadius = 14;
        btn.alpha = 0.0;
        [btn addTarget:self action:@selector(cdc_buttonTapped) forControlEvents:UIControlEventTouchUpInside];
        self.button = btn;
    }
    if (self.button.superview != parentView) {
        [self.button removeFromSuperview];
        [parentView addSubview:self.button];
        [NSLayoutConstraint activateConstraints:@[
            [self.button.topAnchor constraintEqualToAnchor:parentView.safeAreaLayoutGuide.topAnchor constant:12],
            [self.button.trailingAnchor constraintEqualToAnchor:parentView.safeAreaLayoutGuide.trailingAnchor constant:-16],
            [self.button.heightAnchor constraintEqualToConstant:28],
            [self.button.widthAnchor constraintGreaterThanOrEqualToConstant:54]
        ]];
    }
    [parentView bringSubviewToFront:self.button];
    [UIView animateWithDuration:0.2 animations:^{
        self.button.alpha = 1.0;
    }];
    [self cdc_scheduleAutoHide];
}

- (void)cdc_scheduleAutoHide {
    [self.hideTimer invalidate];
    self.hideTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                   target:self
                                                 selector:@selector(cdc_hideAnimated)
                                                 userInfo:nil
                                                  repeats:NO];
}

- (void)cdc_hideAnimated {
    [UIView animateWithDuration:0.25 animations:^{
        self.button.alpha = 0.0;
    }];
}

- (void)cdc_buttonTapped {
    [self.hideTimer invalidate];
    [self cdc_hideAnimated];
    if (self.onTap) {
        self.onTap();
    }
}
@end

static CDCFloatingBadgeHelper *CDCSharedFloatingBadge(void) {
    static CDCFloatingBadgeHelper *badge = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        badge = [[CDCFloatingBadgeHelper alloc] init];
    });
    return badge;
}

static void CDCShowAutoHideFloatingBadge(void (^onTap)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *rootView = CDCKeyWindowRootView();
        if (!rootView) return;
        CDCFloatingBadgeHelper *badge = CDCSharedFloatingBadge();
        badge.onTap = onTap;
        [badge cdc_showInView:rootView];
    });
}

#pragma mark - 自定义入口（长按 -> 徽章 -> 菜单）


#pragma mark - 操作结果提示（toast）
// 自绘小圆角卡片：顶部居中、图标+文案、约1.8s自动消失、不挡触摸；新提示替换旧提示。
static UIView *gToastView = nil;
static NSUInteger gToastGeneration = 0;
// kind: 0=成功(checkmark) 1=失败(xmark) 2=进行中(arrow.triangle.2.circlepath)
static void CDCShowToast(NSString *message, NSInteger kind) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden || w.alpha <= 0.01 || !w.rootViewController) continue;
                if (w.windowLevel != UIWindowLevelNormal) continue;
                if (!window || w.isKeyWindow) window = w;
            }
        }
        if (!window) return;
        [gToastView removeFromSuperview];
        NSUInteger gen = ++gToastGeneration;

        UILabel *label = [[UILabel alloc] init];
        label.text = message;
        label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        label.textColor = [UIColor whiteColor];
        label.numberOfLines = 2;
        CGFloat maxTextW = window.bounds.size.width - 120.0;
        CGSize textSize = [label sizeThatFits:CGSizeMake(maxTextW, 60.0)];

        CGFloat iconSize = 20.0, padX = 16.0, gap = 8.0;
        CGFloat toastW = padX * 2 + iconSize + gap + textSize.width;
        CGFloat toastH = MAX(44.0, textSize.height + 20.0);
        CGFloat toastX = (window.bounds.size.width - toastW) / 2.0;
        CGFloat toastY = window.safeAreaInsets.top + 12.0;

        UIView *toast = [[UIView alloc] initWithFrame:CGRectMake(toastX, toastY, toastW, toastH)];
        toast.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
        toast.layer.cornerRadius = toastH / 2.0;
        toast.layer.shadowColor = [UIColor blackColor].CGColor;
        toast.layer.shadowOpacity = 0.25;
        toast.layer.shadowRadius = 12.0;
        toast.layer.shadowOffset = CGSizeMake(0, 4);
        toast.userInteractionEnabled = NO;
        toast.layer.zPosition = 10000.0;  // 高于星芒 9999 / 菜单 9998

        NSString *symbol = kind == 0 ? @"checkmark.circle.fill"
                         : kind == 1 ? @"xmark.circle.fill"
                                     : @"arrow.triangle.2.circlepath";
        UIImage *icon = [UIImage systemImageNamed:symbol];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:
            [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        iconView.tintColor = kind == 0 ? [UIColor systemGreenColor]
                           : kind == 1 ? [UIColor systemRedColor]
                                       : [UIColor whiteColor];
        iconView.frame = CGRectMake(padX, (toastH - iconSize) / 2.0, iconSize, iconSize);
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        [toast addSubview:iconView];

        label.frame = CGRectMake(padX + iconSize + gap, (toastH - textSize.height) / 2.0,
                                 textSize.width, textSize.height);
        [toast addSubview:label];

        gToastView = toast;
        toast.alpha = 0.0;
        toast.transform = CGAffineTransformMakeTranslation(0, -8.0);
        [window addSubview:toast];
        [UIView animateWithDuration:0.22 animations:^{
            toast.alpha = 1.0;
            toast.transform = CGAffineTransformIdentity;
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gen != gToastGeneration) return;  // 已被新提示替换
            [UIView animateWithDuration:0.25 animations:^{
                toast.alpha = 0.0;
            } completion:^(__unused BOOL finished) {
                [toast removeFromSuperview];
                if (gToastView == toast) gToastView = nil;
            }];
        });
        WriteLog(@"[入口] toast: %@", message);
    });
}

static void CDCRegenerateCurrentCoverToast(BOOL showToast, NSString *initialToast) {
    NSDictionary *info = nil;
    @synchronized(gStateLock) {
        info = [gLastNowPlayingInfo copy];
    }
    if (!info) {
        WriteLog(@"[入口] 重新生成失败: 还没有播放信息");
        if (showToast) CDCShowToast(@"重新生成失败：还没有播放信息", 1);
        return;
    }
    NSString *title = [info[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyTitle] : @"";
    NSString *artist = [info[MPMediaItemPropertyArtist] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyArtist] : @"";
    NSString *album = [info[MPMediaItemPropertyAlbumTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyAlbumTitle] : @"";
    NSString *songName = title;
    NSString *artistName = artist;
    NSRange dotRange = [artist rangeOfString:@" · "];
    if (dotRange.location != NSNotFound) {
        songName = [[artist substringToIndex:dotRange.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        artistName = [[artist substringFromIndex:dotRange.location + dotRange.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (songName.length == 0) {
        WriteLog(@"[入口] 重新生成失败: 当前歌曲信息为空");
        if (showToast) CDCShowToast(@"重新生成失败：当前歌曲信息为空", 1);
        return;
    }
    NSString *songKey = [NSString stringWithFormat:@"%@|%@", songName, artistName ?: @""];
    NSString *cacheKey = MD5Hex(songKey);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = CDCIs3DMode()
        ? @[@"_v3_3d_fx_3x4.mp4", @"_v2_3d_fx_3x4.mp4", @"_v1_3d_fx_3x4.mp4"]
        : @[@"_3x4.mp4", @"_v4_fx_3x4.mp4", @"_raw.mp4"];
    for (NSString *suffix in suffixes) {
        NSString *path = [CacheDirectoryPath() stringByAppendingPathComponent:[cacheKey stringByAppendingString:suffix]];
        [fm removeItemAtPath:path error:nil];
    }
    NSUInteger gen = 0;
    @synchronized(gStateLock) {
        [gAnimatedArtworkCache removeObjectForKey:CDCCacheSongKey(songKey)];
        [gNoOfficialVideoSongs removeObject:songKey];
        [gInFlightSongs addObject:CDCCacheSongKey(songKey)];
        gPlaybackGeneration++;
        gen = gPlaybackGeneration;
    }
    UIImage *staticCover = nil;
    @try {
        MPMediaItemArtwork *artwork = info[MPMediaItemPropertyArtwork];
        if ([artwork respondsToSelector:@selector(imageWithSize:)]) {
            staticCover = [artwork imageWithSize:CGSizeMake(720, 720)];
        }
    } @catch (__unused NSException *e) {}
    WriteLog(@"[入口] 重新生成当前封面: %@（模式=%@）", songKey, CDCIs3DMode() ? @"3D" : @"视频");
    if (initialToast.length) CDCShowToast(initialToast, 0);
    else if (showToast) CDCShowToast(@"正在重新生成封面…", 2);
    void (^done)(BOOL, NSString *) = nil;
    if (showToast || initialToast.length) {
        done = ^(BOOL success, NSString *reason) {
            if (success) {
                if (!initialToast.length) CDCShowToast(@"封面已重新生成", 0);
            } else {
                CDCShowToast([NSString stringWithFormat:@"重新生成失败：%@",
                              reason.length ? reason : @"未知原因"], 1);
            }
        };
    }
    dispatch_async(gWorkQueue, ^{
        ProcessCoverForSong(songName, artistName, album, songKey, staticCover, gen, done);
    });
}

static void CDCRegenerateCurrentCover(BOOL showToast) {
    CDCRegenerateCurrentCoverToast(showToast, nil);
}

static void CDCClearVideoCache(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = CacheDirectoryPath();
        NSUInteger removed = 0, failed = 0;
        unsigned long long freedBytes = 0;
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasSuffix:@".mp4"]) continue;
            NSString *path = [dir stringByAppendingPathComponent:name];
            unsigned long long size = [[fm attributesOfItemAtPath:path error:nil] fileSize];
            if ([fm removeItemAtPath:path error:nil]) {
                removed++;
                freedBytes += size;
            } else {
                failed++;
            }
        }
        @synchronized(gStateLock) {
            [gAnimatedArtworkCache removeAllObjects];
            [gNoOfficialVideoSongs removeAllObjects];
        }
        WriteLog(@"[入口] 已清理封面缓存: %lu 个文件, 释放 %.1f MB, 失败 %lu",
                 (unsigned long)removed, freedBytes / 1048576.0, (unsigned long)failed);
        if (failed > 0) {
            CDCShowToast([NSString stringWithFormat:@"封面缓存清理失败：%lu 个文件删不掉",
                          (unsigned long)failed], 1);
        } else if (removed == 0) {
            CDCShowToast(@"封面缓存已清理（本来就没有缓存）", 0);
        } else {
            CDCShowToast([NSString stringWithFormat:@"封面缓存已清理，释放 %.1f MB",
                          freedBytes / 1048576.0], 0);
        }
    });
}

static BOOL CDCLabelOnExplorePage(UILabel *label, UIWindow *window);
static BOOL CDCScanExploreSignals(UIView *view, UIWindow *window, CGFloat *titleWidth,
                                  UILabel **outLabel, int depth);

#pragma mark - 入口菜单（锚定星芒下方卡片，非 modal，星芒保留）

static UIView *gEntryMenuOverlay = nil;
static BOOL gEntryMenuOpenedOnExplore = NO;

static void CDCCloseEntryMenu(BOOL animated) {
    UIView *overlay = gEntryMenuOverlay;
    if (!overlay) return;
    gEntryMenuOverlay = nil;
    if (animated) {
        [UIView animateWithDuration:0.18 animations:^{
            overlay.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [overlay removeFromSuperview];
        }];
    } else {
        [overlay removeFromSuperview];
    }
}

// 透明全屏层：点卡片外关闭；星芒区域穿透，让星芒可点（再点关闭菜单）
@interface CDCEntryMenuOverlay : UIView
@property (nonatomic, strong) UIView *card;
@property (nonatomic, assign) CGRect sparkleRect;
@end
@implementation CDCEntryMenuOverlay
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (CGRectContainsPoint(self.sparkleRect, point)) return nil;
    return [super hitTest:point withEvent:event];
}
@end


#pragma mark - 日志查看器（自绘卡片 + UITextView，替代 UIAlertController 长文本）
// 旧版把 6000 字塞进 UIAlertController message，iOS 26 玻璃渲染下滚动重排卡顿/重影；
// 且每次全文件读入（日志上限 512KB）再截尾。新版只读文件尾部 32KB、最近 300 行，
// UITextView 原生滚动 + 非连续布局，打开自动滚到底。
static UIView *gLogOverlay = nil;
static BOOL gLogOverlayOpen = NO;  // tick 据此暂停扫描并隐藏星芒，关闭后恢复

static NSString *CDCReadLogTail(void) {
    NSString *path = LogFilePath();
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return @"暂无日志";
    unsigned long long size = [fh seekToEndOfFile];
    const unsigned long long kTailBytes = 32 * 1024;
    unsigned long long start = size > kTailBytes ? size - kTailBytes : 0;
    [fh seekToFileOffset:start];
    NSData *data = [fh readDataToEndOfFile];
    [fh closeFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) {  // 尾部截断可能切坏多字节字符，丢首行重试
        NSUInteger nl = [data rangeOfData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]
                                  options:0 range:NSMakeRange(0, data.length)].location;
        if (nl != NSNotFound && nl + 1 < data.length) {
            text = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(nl + 1, data.length - nl - 1)]
                                         encoding:NSUTF8StringEncoding];
        }
    }
    if (text.length == 0) return @"暂无日志";
    if (start > 0) {  // 丢弃可能被截断的首行
        NSRange nl = [text rangeOfString:@"\n"];
        if (nl.location != NSNotFound) text = [text substringFromIndex:nl.location + 1];
    }
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    if (lines.count > 300) {
        lines = [lines subarrayWithRange:NSMakeRange(lines.count - 300, 300)];
        text = [lines componentsJoinedByString:@"\n"];
    }
    return text;
}

static void CDCCloseLogOverlay(void) {
    UIView *overlay = gLogOverlay;
    gLogOverlay = nil;
    gLogOverlayOpen = NO;  // 先清标志，tick 下一帧恢复星芒显隐
    if (!overlay) return;
    [UIView animateWithDuration:0.18 animations:^{
        overlay.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        [overlay removeFromSuperview];
    }];
}

@interface CDCLogOverlayTarget : NSObject
@property (nonatomic, strong) UIView *card;
@end
@implementation CDCLogOverlayTarget
- (void)cdc_closeLog { CDCCloseLogOverlay(); }
- (void)cdc_logOverlayTapped:(UITapGestureRecognizer *)gr {
    CGPoint pt = [gr locationInView:gr.view];
    if (!CGRectContainsPoint(self.card.frame, pt)) CDCCloseLogOverlay();
}
@end

static void CDCShowLogOverlay(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gLogOverlay) return;
        UIWindow *window = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden || w.alpha <= 0.01 || !w.rootViewController) continue;
                if (w.windowLevel != UIWindowLevelNormal) continue;
                if (!window || w.isKeyWindow) window = w;
            }
        }
        if (!window) return;
        NSString *logText = CDCReadLogTail();

        UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
        overlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
        overlay.layer.zPosition = 9997.0;  // 星芒 9999 / 菜单 9998 之下，打开期间星芒由 tick 隐藏
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        CGFloat W = window.bounds.size.width, H = window.bounds.size.height;
        CGFloat cardX = 16.0, cardW = W - 32.0;
        CGFloat cardY = window.safeAreaInsets.top + 24.0;
        CGFloat cardH = H - cardY - window.safeAreaInsets.bottom - 32.0;
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(cardX, cardY, cardW, cardH)];
        card.backgroundColor = [UIColor systemBackgroundColor];
        card.layer.cornerRadius = 20.0;
        card.layer.shadowColor = [UIColor blackColor].CGColor;
        card.layer.shadowOpacity = 0.2;
        card.layer.shadowRadius = 18.0;
        card.layer.shadowOffset = CGSizeMake(0, 6);
        [overlay addSubview:card];

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, cardW - 100, 24)];
        title.text = @"日志（最近 300 行）";
        title.font = [UIFont boldSystemFontOfSize:16];
        title.textColor = [UIColor labelColor];
        [card addSubview:title];

        static CDCLogOverlayTarget *target = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ target = [[CDCLogOverlayTarget alloc] init]; });
        target.card = card;

        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        closeBtn.frame = CGRectMake(cardW - 76, 8, 64, 32);
        closeBtn.backgroundColor = [UIColor secondarySystemFillColor];
        closeBtn.layer.cornerRadius = 16.0;
        [closeBtn setTitle:@"关闭" forState:UIControlStateNormal];
        [closeBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        closeBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        [closeBtn addTarget:target action:@selector(cdc_closeLog)
           forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:closeBtn];

        UITextView *textView = [[UITextView alloc] initWithFrame:
            CGRectMake(12, 48, cardW - 24, cardH - 60)];
        textView.editable = NO;
        textView.selectable = YES;
        textView.dataDetectorTypes = UIDataDetectorTypeNone;
        textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        textView.textColor = [UIColor labelColor];
        textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        textView.layer.cornerRadius = 12.0;
        textView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
        textView.layoutManager.allowsNonContiguousLayout = YES;  // 长文本滚动不全量排版
        textView.alwaysBounceVertical = YES;
        textView.text = logText;
        [card addSubview:textView];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:target action:@selector(cdc_logOverlayTapped:)];
        tap.cancelsTouchesInView = NO;
        [overlay addGestureRecognizer:tap];

        gLogOverlay = overlay;
        gLogOverlayOpen = YES;
        [window addSubview:overlay];
        overlay.alpha = 0.0;
        [UIView animateWithDuration:0.2 animations:^{ overlay.alpha = 1.0; }];
        // 布局完成后滚到底（最新日志在底部）
        dispatch_async(dispatch_get_main_queue(), ^{
            [textView layoutIfNeeded];
            CGFloat maxOffset = textView.contentSize.height - textView.bounds.size.height
                                + textView.contentInset.bottom;
            if (maxOffset > 0) {
                [textView setContentOffset:CGPointMake(0, maxOffset) animated:NO];
            }
        });
        WriteLog(@"[入口] 日志已打开（UITextView，最近300行）");
    });
}

@interface CDCEntryMenuTarget : NSObject
@end
@implementation CDCEntryMenuTarget
- (void)cdc_menuAction:(UIButton *)sender {
    BOOL enabled = CDCIsEnabled();
    CDCCloseEntryMenu(YES);
    switch (sender.tag) {
        case 1:
            CDCSetEnabled(!enabled);
            WriteLog(@"[入口] 动态封面已%@", enabled ? @"关闭" : @"开启");
            CDCShowToast(enabled ? @"动态封面已关闭" : @"动态封面已开启", 0);
            if (!enabled) CDCRegenerateCurrentCover(NO);
            break;
        case 2: {
            BOOL to3D = !CDCIs3DMode();
            CDCSet3DMode(to3D);
            WriteLog(@"[入口] 效果模式已切换: %@", to3D ? @"3D" : @"视频");
            // 立即对当前歌曲按新模式重新生成；切换提示作 initialToast，失败再弹原因
            CDCRegenerateCurrentCoverToast(NO, to3D ? @"已切换到 3D 效果" : @"已切换到视频效果");
            break;
        }
        case 3:
            CDCRegenerateCurrentCover(YES);
            break;
        case 4:
            CDCClearVideoCache();
            break;
        case 5:
            CDCShowLogOverlay();
            break;
    }
}
- (void)cdc_overlayTapped:(UITapGestureRecognizer *)gr {
    CDCEntryMenuOverlay *overlay = (CDCEntryMenuOverlay *)gr.view;
    CGPoint pt = [gr locationInView:overlay];
    if (!CGRectContainsPoint(overlay.card.frame, pt)) {
        CDCCloseEntryMenu(YES);
    }
}
@end

static void CDCShowEntryMenu(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gEntryMenuOverlay) {  // 再点星芒/徽章 = 关闭
            CDCCloseEntryMenu(YES);
            return;
        }
        UIWindow *window = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden || w.alpha <= 0.01 || !w.rootViewController) continue;
                if (w.windowLevel != UIWindowLevelNormal) continue;
                if (!window || w.isKeyWindow) window = w;
            }
        }
        if (!window) return;
        BOOL enabled = CDCIsEnabled();
        // 记录打开时所在页，切页时 tick 自动关闭（防悬空）
        // 以搜索框 label 是否在屏内粗判，与 tick 判定同信号
        {
            UILabel *found = nil; CGFloat tw = 0;
            CDCScanExploreSignals(window, window, &tw, &found, 0);
            gEntryMenuOpenedOnExplore = CDCLabelOnExplorePage(found, window);
        }

        CGFloat W = window.bounds.size.width;
        CGFloat safeTop = window.safeAreaInsets.top;
        CGRect sparkleRect = CGRectMake(W - 68.0, safeTop + 4.0, 52.0, 52.0);

        CDCEntryMenuOverlay *overlay = [[CDCEntryMenuOverlay alloc] initWithFrame:window.bounds];
        overlay.backgroundColor = [UIColor clearColor];
        overlay.sparkleRect = sparkleRect;
        overlay.layer.zPosition = 9998.0;  // 星芒 9999，菜单在其下层但视觉在星芒下方
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        CGFloat cardW = MIN(280.0, W - 32.0);
        CGFloat cardX = W - 16.0 - cardW;
        CGFloat cardY = CGRectGetMaxY(sparkleRect) + 6.0;
        CGFloat pad = 16.0, btnH = 50.0, gap = 10.0;
        CGFloat cardH = pad + 26.0 + 4.0 + 20.0 + 14.0 + btnH * 5 + gap * 4 + pad;
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(cardX, cardY, cardW, cardH)];
        card.backgroundColor = [[UIColor systemBackgroundColor] colorWithAlphaComponent:0.96];
        card.layer.cornerRadius = 24.0;
        card.layer.shadowColor = [UIColor blackColor].CGColor;
        card.layer.shadowOpacity = 0.18;
        card.layer.shadowRadius = 18.0;
        card.layer.shadowOffset = CGSizeMake(0, 6);
        overlay.card = card;
        [overlay addSubview:card];

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(pad + 4, pad, cardW - pad * 2 - 8, 26)];
        title.text = @"动态封面";
        title.font = [UIFont boldSystemFontOfSize:20];
        title.textColor = [UIColor labelColor];
        [card addSubview:title];

        UILabel *status = [[UILabel alloc] initWithFrame:CGRectMake(pad + 4, pad + 30, cardW - pad * 2 - 8, 20)];
        status.text = [NSString stringWithFormat:@"当前状态: %@ · %@效果",
                       enabled ? @"已开启" : @"已关闭", CDCIs3DMode() ? @"3D" : @"视频"];
        status.font = [UIFont systemFontOfSize:14];
        status.textColor = [UIColor secondaryLabelColor];
        [card addSubview:status];

        static CDCEntryMenuTarget *target = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ target = [[CDCEntryMenuTarget alloc] init]; });

        NSArray<NSString *> *titles = @[
            enabled ? @"关闭动态封面" : @"开启动态封面",
            CDCIs3DMode() ? @"效果：3D" : @"效果：视频",
            @"重新生成当前歌曲封面",
            @"清理封面缓存",
            @"查看日志"
        ];
        CGFloat y = pad + 64.0;
        for (NSInteger i = 0; i < 5; i++) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(pad, y, cardW - pad * 2, btnH);
            btn.backgroundColor = [UIColor secondarySystemFillColor];
            btn.layer.cornerRadius = btnH / 2.0;
            btn.tag = i + 1;
            [btn setTitle:titles[i] forState:UIControlStateNormal];
            [btn setTitleColor:(i == 3 ? [UIColor systemRedColor] : [UIColor labelColor])
                      forState:UIControlStateNormal];
            btn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
            [btn addTarget:target action:@selector(cdc_menuAction:)
          forControlEvents:UIControlEventTouchUpInside];
            [card addSubview:btn];
            y += btnH + gap;
        }

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:target action:@selector(cdc_overlayTapped:)];
        tap.cancelsTouchesInView = NO;
        [overlay addGestureRecognizer:tap];

        gEntryMenuOverlay = overlay;
        [window addSubview:overlay];
        // 从星芒方向展开
        overlay.alpha = 0.0;
        card.transform = CGAffineTransformMakeScale(0.92, 0.92);
        [UIView animateWithDuration:0.22 delay:0
             usingSpringWithDamping:0.85 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            overlay.alpha = 1.0;
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
        WriteLog(@"[入口] 菜单已打开（锚定星芒下方，星芒保留）");
    });
}

@interface CDCFixedEntryHelper : NSObject
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) id displayLink;  // CADisplayLink, 动态查找避免链接 QuartzCore
@property (nonatomic, weak) UILabel *searchLabel;   // 缓存的探索页搜索框占位 label
@property (nonatomic, assign) BOOL lastOnExplore;
@property (nonatomic, assign) BOOL firstTick;
@property (nonatomic, assign) NSInteger frameCount;
@property (nonatomic, assign) NSInteger lastFullScanFrame;
- (void)cdc_tick;
- (void)cdc_tapped;
@end

// 探索页判定（2026-12-27 诊断日志实证）：
// 探索页独有搜索框占位文本「搜索歌曲、歌手、专辑、歌单」(UITextFieldLabel, y≈146)；
// 推荐/音乐库均无。SwiftUI 标题与无障碍树无信号（page=(nil) ax=(none)），不再使用。
// 标题控件宽度仅作辅助日志：探索/推荐=34(2字)，音乐库=50.66(3字)。
static BOOL CDCLabelOnExplorePage(UILabel *label, UIWindow *window) {
    if (!label || label.window != window) return NO;
    // 祖先链任一 hidden / alpha≈0 都算不在当前页（切页淡出时即时生效）
    CGFloat effAlpha = 1.0;
    for (UIView *v = label; v; v = v.superview) {
        if (v.hidden) return NO;
        effAlpha *= v.alpha;
        if (v == window) break;
    }
    if (effAlpha <= 0.5) return NO;  // 淡入淡出在中点切换，两向同步
    CGRect f = [label convertRect:label.bounds toView:window];
    CGFloat cx = CGRectGetMidX(f);
    // 中心点进屏才算在探索页：滑入/滑出都在动画中点切换，与页面同步；
    // 离屏缓存页的 label 中心在屏外，不误判。
    return cx > 0 && cx < window.bounds.size.width &&
           f.origin.y > 80 && f.origin.y < 320;
}

static BOOL CDCScanExploreSignals(UIView *view, UIWindow *window, CGFloat *titleWidth,
                                  UILabel **outLabel, int depth) {
    if (!view || depth > 30) return NO;
    if (*outLabel && CDCLabelOnExplorePage(*outLabel, window) &&
        titleWidth && *titleWidth > 0) return YES;  // 已齐，早退
    if (view.hidden || view.alpha <= 0.05) return NO;            // 隐藏子树不找
    static Class titleClass = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ titleClass = NSClassFromString(@"_UINavigationBarTitleControl"); });
    if (titleClass && [view isKindOfClass:titleClass] && titleWidth && *titleWidth == 0) {
        CGRect f = [view convertRect:view.bounds toView:window];
        if (f.origin.y < 140) *titleWidth = f.size.width;
    }
    if (!*outLabel && [view isKindOfClass:[UILabel class]]) {
        NSString *text = ((UILabel *)view).text;
        if ([text containsString:@"搜索歌曲"] && [text containsString:@"歌手"]) {
            if (!*outLabel || (!CDCLabelOnExplorePage(*outLabel, window) &&
                               CDCLabelOnExplorePage((UILabel *)view, window))) {
                *outLabel = (UILabel *)view;
            }
        }
    }
    BOOL found = (*outLabel != nil);
    for (UIView *sub in view.subviews) {
        if (CDCScanExploreSignals(sub, window, titleWidth, outLabel, depth + 1)) found = YES;
        if (*outLabel && CDCLabelOnExplorePage(*outLabel, window) &&
            titleWidth && *titleWidth > 0) break;
    }
    return found;
}

@implementation CDCFixedEntryHelper
- (void)cdc_tapped {
    CDCShowEntryMenu();
}

- (void)cdc_tick {
    if (gLogOverlayOpen) {  // 日志打开：暂停扫描防滚动卡顿，星芒隐藏，关后下一帧恢复
        self.button.hidden = YES;
        return;
    }
    UIWindow *window = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.hidden || w.alpha <= 0.01 || !w.rootViewController) continue;
            if (w.windowLevel != UIWindowLevelNormal) continue;
            if (!window || w.isKeyWindow) window = w;
        }
    }
    if (!window) return;
    if (window.rootViewController.presentedViewController) {
        // 真 modal 打开：暂停页面扫描（原版仍每帧快查/0.1s 全树扫，加重 modal 滚动负担），
        // 星芒隐藏、菜单关闭；modal 关闭后下一帧自动恢复判定与显隐
        if (gEntryMenuOverlay) CDCCloseEntryMenu(NO);
        self.button.hidden = YES;
        return;
    }

    self.frameCount++;
    CGFloat titleWidth = 0;
    BOOL onExplorePage = NO;
    UILabel *cached = self.searchLabel;
    if (cached && cached.window == window &&
        [cached.text containsString:@"搜索歌曲"] &&
        (CDCLabelOnExplorePage(cached, window) ||
         self.frameCount - self.lastFullScanFrame < 120)) {
        // 快路径：只查缓存 label 的位置/可见性，每帧执行，零全树扫描；
        // 判为非探索页时每 2s 全树复核一次，防缓存 label 失效/重复实例
        onExplorePage = CDCLabelOnExplorePage(cached, window);
    } else if (self.frameCount - self.lastFullScanFrame >= 6) {
        // 慢路径：label 失效/被销毁时才全树重扫，限频约 0.1s 一次
        self.lastFullScanFrame = self.frameCount;
        UILabel *foundLabel = nil;
        CDCScanExploreSignals(window, window, &titleWidth, &foundLabel, 0);
        self.searchLabel = foundLabel;
        onExplorePage = CDCLabelOnExplorePage(foundLabel, window);
    } else {
        onExplorePage = self.lastOnExplore;
    }
    BOOL hasModal = window.rootViewController.presentedViewController != nil;
    if (gEntryMenuOverlay && (hasModal || onExplorePage != gEntryMenuOpenedOnExplore)) {
        CDCCloseEntryMenu(NO);  // 切页/真 modal 时自动关菜单，防悬空
    }
    if (self.firstTick || onExplorePage != self.lastOnExplore) {
        self.firstTick = NO;
        WriteLog(@"[入口] page=%@ searchField=%d titleWidth=%.1f hasModal=%d sync=displaylink",
                 onExplorePage ? @"explore" : @"other",
                 onExplorePage ? 1 : 0, titleWidth, hasModal ? 1 : 0);
    }
    self.lastOnExplore = onExplorePage;

    if (hasModal || !onExplorePage) {
        self.button.hidden = YES;
        return;
    }

    if (!self.button) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        // 定案样式（2026-12-27 用户确认）：无玻璃圆底，只留红色星芒；
        // 按钮本身透明，52x52 热区不变，图标 26pt 居中。
        btn.backgroundColor = [UIColor clearColor];
        btn.clipsToBounds = NO;
        btn.accessibilityLabel = @"动态封面入口";
        [btn addTarget:self action:@selector(cdc_tapped) forControlEvents:UIControlEventTouchUpInside];

        UIImage *sparkle = [UIImage systemImageNamed:@"sparkles"
                                   withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold]];
        WriteLog(@"[入口] sparkles icon=%@", sparkle ? @"ok" : @"nil");
        if (sparkle) {
            UIImageView *iconView = [[UIImageView alloc] initWithImage:
                [sparkle imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
            iconView.tag = 1001;
            iconView.tintColor = [UIColor colorWithRed:0.91 green:0.23 blue:0.23 alpha:1.0];
            iconView.contentMode = UIViewContentModeScaleAspectFit;
            iconView.userInteractionEnabled = NO;
            iconView.translatesAutoresizingMaskIntoConstraints = NO;
            [btn addSubview:iconView];
            [NSLayoutConstraint activateConstraints:@[
                [iconView.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
                [iconView.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
                [iconView.widthAnchor constraintEqualToConstant:26],
                [iconView.heightAnchor constraintEqualToConstant:26]
            ]];
            [btn bringSubviewToFront:iconView];
        } else {
            UILabel *fallback = [[UILabel alloc] init];
            fallback.tag = 1001;
            fallback.text = @"动态";
            fallback.textColor = [UIColor colorWithRed:0.91 green:0.23 blue:0.23 alpha:1.0];
            fallback.font = [UIFont boldSystemFontOfSize:15];
            fallback.textAlignment = NSTextAlignmentCenter;
            fallback.userInteractionEnabled = NO;
            fallback.translatesAutoresizingMaskIntoConstraints = NO;
            [btn addSubview:fallback];
            [NSLayoutConstraint activateConstraints:@[
                [fallback.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
                [fallback.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor]
            ]];
            [btn bringSubviewToFront:fallback];
        }
        self.button = btn;
    }
    if (self.button.superview != window) {
        [self.button removeFromSuperview];
        [window addSubview:self.button];
    }
    CGRect wantFrame = CGRectMake(window.bounds.size.width - 68.0,
                                  window.safeAreaInsets.top + 4.0,
                                  52.0, 52.0);
    BOOL wasHidden = self.button.hidden;
    if (!CGRectEqualToRect(self.button.frame, wantFrame)) {
        self.button.translatesAutoresizingMaskIntoConstraints = YES;
        self.button.frame = wantFrame;
    }
    self.button.layer.zPosition = 9999.0;
    self.button.alpha = 1.0;
    self.button.hidden = NO;
    if (wasHidden || self.frameCount % 60 == 0) {
        UIView *iconView = [self.button viewWithTag:1001];
        if (iconView) {
            [self.button bringSubviewToFront:iconView];
        }
        [window bringSubviewToFront:self.button];
    }
}
@end

static void CDCSetupCustomEntry(void) {
    static CDCFixedEntryHelper *fixedEntry = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fixedEntry = [[CDCFixedEntryHelper alloc] init];
        fixedEntry.firstTick = YES;
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!fixedEntry.displayLink) {
            Class dlClass = NSClassFromString(@"CADisplayLink");
            fixedEntry.displayLink =
                ((id (*)(id, SEL, id, SEL))objc_msgSend)(dlClass,
                    @selector(displayLinkWithTarget:selector:), fixedEntry, @selector(cdc_tick));
            // common modes: 切页动画/滚动期间也每帧回调，显隐与页面同步
            ((void (*)(id, SEL, id, id))objc_msgSend)(fixedEntry.displayLink,
                @selector(addToRunLoop:forMode:), [NSRunLoop mainRunLoop], NSRunLoopCommonModes);
        }
        [fixedEntry cdc_tick];
    });
    void (^attach)(void) = ^{
        CDCAttachLongPressToCurrentPage(^{
            CDCShowAutoHideFloatingBadge(^{
                CDCShowEntryMenu();
            });
        });
    };
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        attach();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), attach);
    WriteLog(@"[入口] 自定义入口已就绪: 探索页右上角红色星芒按钮 + 长按 3 秒备用");
}

// rebuild trigger 2026-12-25

// rebuild trigger 2026-12-25 #52 runner failure

// rebuild trigger 2026-12-25 #55 runner failure
