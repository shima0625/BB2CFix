// BB2C 1.3.33 用: 5ch.io / 2ch.sc の板一覧・閲覧・書き込みを通す
//
// アプリ内部では 5ch の板を従来どおり「*.2ch.net」、sc の板を「*.sc.2ch.net/<板>_sc」
// として扱わせる。2ch 判定・リンク処理・ブックマーク・dat 保存はそのまま動き、
// 5ch と sc の同名板も板名で衝突しない。実際の通信先へは NSURLConnection の直前で
// 書き換える（5ch は https://*.5ch.io、sc は http://*.2ch.sc）。
//
// HTTP プロキシ（TLS 中継の mitmproxy など）を使う端末では、iOS 6 が https の中でも
// Proxy-Connection を付け、sc の書き込みは「漏れ過ぎちゃって困ります。(keep-alive)」で
// 弾かれる。sc への書き込みの POST だけは、BFScDirectProtocol がプロキシを通さずに送る。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CFNetwork/CFNetwork.h>

static NSString *const kMenu5chURL = @"https://menu.5ch.io/bbsmenu.html";
static NSString *const kMenuScURL  = @"http://menu.2ch.sc/bbsmenu.html";
static NSString *const kScSuffix   = @"_sc";

#pragma mark - log (NSLog は読めない端末なのでファイルに残す)

static NSString *BFLogPath(void) {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) objectAtIndex:0];
    return [doc stringByAppendingPathComponent:@"bb2cfix.log"];
}

static void BFLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[[NSString alloc] initWithFormat:fmt arguments:ap] autorelease];
    va_end(ap);
    @synchronized ([NSFileManager class]) {
        NSString *path = BFLogPath();
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if ([attr fileSize] > 256 * 1024) [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        FILE *f = fopen([path fileSystemRepresentation], "a");
        if (f) {
            fprintf(f, "%s %s\n", [[[NSDate date] description] UTF8String], [s UTF8String]);
            fclose(f);
        }
    }
}

#pragma mark - regex helpers

static NSString *BFReplace(NSString *s, NSString *pattern, NSString *tmpl) {
    if (!s) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:NULL];
    return [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, [s length]) withTemplate:tmpl];
}

#pragma mark - 内部 URL → 実際の URL

// sc の板名から内部用の接尾辞を外す（パス要素・bbs= パラメータ）
static NSString *BFStripScSuffix(NSString *s) {
    // アプリは本文の "_" を "%5F" に符号化して送るので、どちらの形も外す
    s = BFReplace(s, @"/([A-Za-z0-9]+)(?:_|%5F)sc(?=/|$|\\?|#)", @"/$1");
    s = BFReplace(s, @"(^|[?&])(bbs|BBS)=([A-Za-z0-9]+)(?:_|%5F)sc(?=&|$)", @"$1$2=$3");
    return s;
}

// 戻り値 nil = 書き換え不要
static NSString *BFRealURLString(NSString *u) {
    if (![u length]) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^(https?)://([^/:?#]+)(:[0-9]+)?(.*)$"
                                                                        options:NSRegularExpressionCaseInsensitive error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:u options:0 range:NSMakeRange(0, [u length])];
    if (!m) return nil;
    NSString *scheme = [[u substringWithRange:[m rangeAtIndex:1]] lowercaseString];
    NSString *host = [[u substringWithRange:[m rangeAtIndex:2]] lowercaseString];
    NSString *rest = [m rangeAtIndex:4].location != NSNotFound ? [u substringWithRange:[m rangeAtIndex:4]] : @"";

    if ([host hasSuffix:@".sc.2ch.net"]) {
        NSString *sub = [host substringToIndex:[host length] - [@".sc.2ch.net" length]];
        return [NSString stringWithFormat:@"http://%@.2ch.sc%@", sub, BFStripScSuffix(rest)];
    }
    if ([host isEqualToString:@"2ch.net"] || [host hasSuffix:@".2ch.net"] ||
        [host isEqualToString:@"5ch.net"] || [host hasSuffix:@".5ch.net"]) {
        NSString *sub = [host substringToIndex:[host length] - [@"2ch.net" length]];
        return [NSString stringWithFormat:@"https://%@5ch.io%@", sub, rest];
    }
    if (([host isEqualToString:@"5ch.io"] || [host hasSuffix:@".5ch.io"] || [host hasSuffix:@".bbspink.com"])
        && [scheme isEqualToString:@"http"]) {
        return [@"https" stringByAppendingString:[u substringFromIndex:4]];
    }
    return nil;
}

static NSURLRequest *BFRewriteRequest(NSURLRequest *req) {
    if (!req) return req;
    NSString *orig = [[req URL] absoluteString];
    NSString *real = BFRealURLString(orig);
    if (!real) return req;

    NSMutableURLRequest *r = [[req mutableCopy] autorelease];
    [r setURL:[NSURL URLWithString:real]];

    NSString *ref = [r valueForHTTPHeaderField:@"Referer"];
    NSString *realRef = BFRealURLString(ref);
    if (realRef) [r setValue:realRef forHTTPHeaderField:@"Referer"];

    // sc への POST は本文の bbs=<板>_sc も戻す。本文は URL エンコード済みの ASCII なので Latin-1 で往復して壊さない
    NSData *body = [r HTTPBody];
    if (body && [[[r URL] host] hasSuffix:@".2ch.sc"]) {
        NSString *b = [[[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding] autorelease];
        NSString *nb = BFStripScSuffix(b);
        if (nb && ![nb isEqualToString:b]) {
            NSData *nd = [nb dataUsingEncoding:NSISOLatin1StringEncoding];
            [r setHTTPBody:nd];
            [r setValue:[NSString stringWithFormat:@"%lu", (unsigned long)[nd length]] forHTTPHeaderField:@"Content-Length"];
        }
    }
    return r;
}

#pragma mark - 外部 URL（スレ内リンクなど）→ 内部 URL

static NSString *BFInternalURLString(NSString *u) {
    if (![u length]) return u;
    // 5ch で多い h を省いた ttp:// / ttps:// のリンクも拾う
    NSString *s = u;
    // 5ch.io / 5ch.net → *.2ch.net
    s = BFReplace(s, @"^(?:h?ttps?:)?(?://)?([a-z0-9-]+)\\.5ch\\.(?:io|net)(?=/|$)", @"http://$1.2ch.net");
    // sc のスレ・板 → *.sc.2ch.net/<板>_sc
    s = BFReplace(s, @"^(?:h?ttps?:)?(?://)?([a-z0-9-]+)\\.2ch\\.sc/test/read\\.cgi/([A-Za-z0-9]+)/",
                  @"http://$1.sc.2ch.net/test/read.cgi/$2_sc/");
    s = BFReplace(s, @"^(?:h?ttps?:)?(?://)?([a-z0-9-]+)\\.2ch\\.sc/([A-Za-z0-9]+)(?=/|$)",
                  @"http://$1.sc.2ch.net/$2_sc");
    // bbspink は http の内部表現に寄せる
    s = BFReplace(s, @"^h?ttps://([a-z0-9-]+)\\.bbspink\\.com(?=/|$)", @"http://$1.bbspink.com");
    if (![s isEqualToString:u]) BFLog(@"open %@ -> %@", u, s);
    return s;
}

static id BFInternalURLArg(id arg) {
    if ([arg isKindOfClass:[NSString class]]) return BFInternalURLString(arg);
    if ([arg isKindOfClass:[NSURL class]]) {
        NSString *a = [arg absoluteString];
        NSString *b = BFInternalURLString(a);
        if (b != a && ![b isEqualToString:a]) return [NSURL URLWithString:b] ?: arg;
    }
    return arg;
}

#pragma mark - 板一覧の変換

// sc のメニューから、sc の全板（1カテゴリ）とまちBBSの板を取り出す
static void BFAppendScAndMachi(NSMutableString *out, NSString *html) {
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"<A HREF=\"?([^ >\"]+)\"?[^>]*>([^<]*)</A>"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSRegularExpression *reSc = [NSRegularExpression
        regularExpressionWithPattern:@"^(?:https?:)?//([a-z0-9-]+)\\.2ch\\.sc/([A-Za-z0-9]+)/?$"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSRegularExpression *reMachi = [NSRegularExpression
        regularExpressionWithPattern:@"^(?:https?:)?//([a-z0-9-]+)\\.machi\\.to/([A-Za-z0-9]+)/?$"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSMutableString *sc = [NSMutableString string], *machi = [NSMutableString string];
    NSMutableSet *seen = [NSMutableSet set];
    NSArray *ms = [re matchesInString:html options:0 range:NSMakeRange(0, [html length])];
    NSUInteger nsc = 0, nmachi = 0;
    for (NSTextCheckingResult *m in ms) {
        NSString *href = [html substringWithRange:[m rangeAtIndex:1]];
        NSString *title = [html substringWithRange:[m rangeAtIndex:2]];
        if (![title length]) continue;
        NSRange all = NSMakeRange(0, [href length]);
        NSTextCheckingResult *b;
        if ((b = [reSc firstMatchInString:href options:0 range:all])) {
            NSString *host = [href substringWithRange:[b rangeAtIndex:1]], *bbs = [href substringWithRange:[b rangeAtIndex:2]];
            if ([seen containsObject:bbs]) continue;
            [seen addObject:bbs];
            [sc appendFormat:@"<A HREF=http://%@.sc.2ch.net/%@%@/>%@(sc)</A><br>\n", host, bbs, kScSuffix, title];
            nsc++;
        } else if ((b = [reMachi firstMatchInString:href options:0 range:all])) {
            NSString *host = [href substringWithRange:[b rangeAtIndex:1]], *bbs = [href substringWithRange:[b rangeAtIndex:2]];
            NSString *key = [@"machi/" stringByAppendingString:bbs];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [machi appendFormat:@"<A HREF=http://%@.machi.to/%@/>%@</A><br>\n", host, bbs, title];
            nmachi++;
        }
    }
    if ([machi length]) [out appendFormat:@"\n<BR><BR><B>まちＢＢＳ</B><BR>\n%@", machi];
    if ([sc length]) [out appendFormat:@"\n<BR><BR><B>2ch.sc</B><BR>\n%@", sc];
    BFLog(@"menu sc: %lu boards, machi: %lu boards", (unsigned long)nsc, (unsigned long)nmachi);
}

static void BFAppendMenu(NSMutableString *out, NSString *html, BOOL sc) {
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"<B>([^<]*)</B>|<A HREF=\"?([^ >\"]+)\"?[^>]*>([^<]*)</A>"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSRegularExpression *re5 = [NSRegularExpression
        regularExpressionWithPattern:@"^https?://([a-z0-9-]+)\\.5ch\\.(?:io|net)/([A-Za-z0-9_]+)/?$"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSRegularExpression *rePink = [NSRegularExpression
        regularExpressionWithPattern:@"^https?://([a-z0-9-]+)\\.bbspink\\.com/([A-Za-z0-9_]+)/?$"
                             options:NSRegularExpressionCaseInsensitive error:NULL];
    NSRegularExpression *reSc = [NSRegularExpression
        regularExpressionWithPattern:@"^(?:https?:)?//([a-z0-9-]+)\\.2ch\\.sc/([A-Za-z0-9]+)/?$"
                             options:NSRegularExpressionCaseInsensitive error:NULL];

    __block NSString *category = nil;
    __block NSMutableString *boards = [NSMutableString string];
    __block NSUInteger total = 0;
    void (^flush)(void) = ^{
        if (category && [boards length]) {
            [out appendFormat:@"\n<BR><BR><B>%@%@</B><BR>\n%@", sc ? @"[sc] " : @"", category, boards];
        }
        [boards setString:@""];
    };

    [re enumerateMatchesInString:html options:0 range:NSMakeRange(0, [html length])
                      usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags flags, BOOL *stop) {
        if ([m rangeAtIndex:1].location != NSNotFound) {
            flush();
            category = [html substringWithRange:[m rangeAtIndex:1]];
            return;
        }
        NSString *href = [html substringWithRange:[m rangeAtIndex:2]];
        NSString *title = [m rangeAtIndex:3].location != NSNotFound ? [html substringWithRange:[m rangeAtIndex:3]] : @"";
        NSRange all = NSMakeRange(0, [href length]);
        NSTextCheckingResult *b;
        NSString *internal = nil;
        if (!sc && (b = [re5 firstMatchInString:href options:0 range:all])) {
            internal = [NSString stringWithFormat:@"http://%@.2ch.net/%@/",
                        [href substringWithRange:[b rangeAtIndex:1]], [href substringWithRange:[b rangeAtIndex:2]]];
        } else if (!sc && (b = [rePink firstMatchInString:href options:0 range:all])) {
            internal = [NSString stringWithFormat:@"http://%@.bbspink.com/%@/",
                        [href substringWithRange:[b rangeAtIndex:1]], [href substringWithRange:[b rangeAtIndex:2]]];
        } else if (sc && (b = [reSc firstMatchInString:href options:0 range:all])) {
            internal = [NSString stringWithFormat:@"http://%@.sc.2ch.net/%@%@/",
                        [href substringWithRange:[b rangeAtIndex:1]], [href substringWithRange:[b rangeAtIndex:2]], kScSuffix];
            title = [title stringByAppendingString:@"(sc)"];
        }
        if (!internal || ![title length]) return;
        [boards appendFormat:@"<A HREF=%@>%@</A><br>\n", internal, title];
        total++;
    }];
    flush();
    BFLog(@"menu %@: %lu boards", sc ? @"sc" : @"5ch", (unsigned long)total);
}

static NSString *BFDecodeSJIS(NSData *d) {
    if (!d) return nil;
    NSStringEncoding cp932 = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingDOSJapanese);
    NSString *s = [[[NSString alloc] initWithData:d encoding:cp932] autorelease];
    if (!s) s = [[[NSString alloc] initWithData:d encoding:NSShiftJISStringEncoding] autorelease];
    if (!s) s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    return s;
}

static NSString *BFScCachePath(void) {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) objectAtIndex:0];
    return [doc stringByAppendingPathComponent:@"bb2cfix-scmenu.html"];
}

static NSData *BFFetchScMenu(void) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kMenuScURL]
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:15];
    NSHTTPURLResponse *resp = nil; NSError *err = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:r returningResponse:&resp error:&err];
    if (d && [resp statusCode] == 200 && [d length] > 1000) {
        [d writeToFile:BFScCachePath() atomically:YES];
        return d;
    }
    BFLog(@"sc menu fetch failed: %ld %@", (long)[resp statusCode], err);
    return [NSData dataWithContentsOfFile:BFScCachePath()];
}

static NSData *BFBuildMenu(NSData *menu5ch) {
    NSString *h5 = BFDecodeSJIS(menu5ch);
    NSString *hsc = BFDecodeSJIS(BFFetchScMenu());
    // 本体は「BBS MENU」と「www.2ch.net」を含むかで正しいメニューか判定している
    NSMutableString *out = [NSMutableString stringWithString:
        @"<HTML><HEAD><META http-equiv=\"Content-Type\" content=\"text/html; charset=Shift_JIS\">"
        @"<TITLE>BBS MENU for 2ch</TITLE></HEAD><BODY>\n<!-- www.2ch.net (5ch.io + 2ch.sc, bb2cfix) -->\n"];
    if (h5) BFAppendMenu(out, h5, NO);
    if (hsc) BFAppendScAndMachi(out, hsc);
    [out appendString:@"\n</BODY></HTML>\n"];
    return [out dataUsingEncoding:NSShiftJISStringEncoding allowLossyConversion:YES];
}

#pragma mark - sc への書き込みをプロキシを通さずに送る

static NSString *const kBFDirectKey = @"BFScDirect";

@interface BFScDirectProtocol : NSURLProtocol {
    NSThread *_clientThread;
    volatile BOOL _stopped;
}
@end

@implementation BFScDirectProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)r {
    return [[r HTTPMethod] isEqualToString:@"POST"]
        && [[[r URL] scheme] isEqualToString:@"http"]
        && [[[[r URL] host] lowercaseString] hasSuffix:@".2ch.sc"]
        && ![NSURLProtocol propertyForKey:kBFDirectKey inRequest:r];
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r {
    return r;
}

- (void)startLoading {
    _clientThread = [[NSThread currentThread] retain];
    [self performSelectorInBackground:@selector(bf_run) withObject:nil];
}

- (void)stopLoading {
    _stopped = YES;
}

- (void)dealloc {
    [_clientThread release];
    [super dealloc];
}

- (void)bf_deliver:(NSArray *)a {
    if (_stopped) return;
    id client = [self client];
    NSError *err = [a objectAtIndex:0] != [NSNull null] ? [a objectAtIndex:0] : nil;
    if (err) { [client URLProtocol:self didFailWithError:err]; return; }
    [client URLProtocol:self didReceiveResponse:[a objectAtIndex:1] cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self didLoadData:[a objectAtIndex:2]];
    [client URLProtocolDidFinishLoading:self];
}

- (void)bf_run {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSURLRequest *req = [self request];
    NSURL *url = [req URL];
    NSError *err = nil;
    NSHTTPURLResponse *resp = nil;
    NSMutableData *data = [NSMutableData data];

    CFHTTPMessageRef msg = CFHTTPMessageCreateRequest(NULL, CFSTR("POST"), (CFURLRef)url, kCFHTTPVersion1_1);
    NSDictionary *h = [req allHTTPHeaderFields];
    for (NSString *k in h) {
        NSString *lk = [k lowercaseString];
        if ([lk isEqualToString:@"connection"] || [lk isEqualToString:@"proxy-connection"] ||
            [lk isEqualToString:@"content-length"] || [lk isEqualToString:@"host"] ||
            [lk isEqualToString:@"accept-encoding"] || [lk isEqualToString:@"cookie"]) continue;
        CFHTTPMessageSetHeaderFieldValue(msg, (CFStringRef)k, (CFStringRef)[h objectForKey:k]);
    }
    CFHTTPMessageSetHeaderFieldValue(msg, CFSTR("Accept-Encoding"), CFSTR("identity"));
    NSDictionary *ck = [NSHTTPCookie requestHeaderFieldsWithCookies:
                        [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:url]];
    for (NSString *k in ck) CFHTTPMessageSetHeaderFieldValue(msg, (CFStringRef)k, (CFStringRef)[ck objectForKey:k]);
    NSData *body = [req HTTPBody] ?: [NSData data];
    CFHTTPMessageSetBody(msg, (CFDataRef)body);

    CFReadStreamRef rs = CFReadStreamCreateForHTTPRequest(NULL, msg);
    CFRelease(msg);
    // 空の辞書を渡すと、システムのプロキシ設定を使わずに直接つなぐ
    CFReadStreamSetProperty(rs, kCFStreamPropertyHTTPProxy, (CFDictionaryRef)[NSDictionary dictionary]);
    CFReadStreamSetProperty(rs, kCFStreamPropertyHTTPShouldAutoredirect, kCFBooleanFalse);

    if (!CFReadStreamOpen(rs)) {
        err = [(NSError *)CFReadStreamCopyError(rs) autorelease];
    } else {
        UInt8 buf[16384];
        for (;;) {
            if (_stopped) break;
            CFIndex n = CFReadStreamRead(rs, buf, sizeof(buf));
            if (n > 0) { [data appendBytes:buf length:n]; continue; }
            if (n < 0) err = [(NSError *)CFReadStreamCopyError(rs) autorelease];
            break;
        }
        if (!err) {
            CFHTTPMessageRef rm = (CFHTTPMessageRef)CFReadStreamCopyProperty(rs, kCFStreamPropertyHTTPResponseHeader);
            if (rm) {
                NSDictionary *rh = [(NSDictionary *)CFHTTPMessageCopyAllHeaderFields(rm) autorelease];
                NSInteger code = CFHTTPMessageGetResponseStatusCode(rm);
                CFRelease(rm);
                [[NSHTTPCookieStorage sharedHTTPCookieStorage]
                    setCookies:[NSHTTPCookie cookiesWithResponseHeaderFields:rh forURL:url] forURL:url mainDocumentURL:nil];
                resp = [[[NSHTTPURLResponse alloc] initWithURL:url statusCode:code HTTPVersion:@"HTTP/1.1" headerFields:rh] autorelease];
            } else {
                err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadServerResponse userInfo:nil];
            }
        }
    }
    CFReadStreamClose(rs);
    CFRelease(rs);
    if (err) BFLog(@"sc direct POST failed %@ : %@", url, err);

    NSArray *a = [NSArray arrayWithObjects:err ?: (id)[NSNull null], resp ?: (id)[NSNull null], data, nil];
    [self performSelector:@selector(bf_deliver:) onThread:_clientThread withObject:a waitUntilDone:NO];
    [pool release];
}

@end

#pragma mark - hooks

%hook NSURLConnection
- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)start {
    return %orig(BFRewriteRequest(request), delegate, start);
}
- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    return %orig(BFRewriteRequest(request), delegate);
}
+ (NSData *)sendSynchronousRequest:(NSURLRequest *)request returningResponse:(NSURLResponse **)response error:(NSError **)error {
    return %orig(BFRewriteRequest(request), response, error);
}
%end

%hook BBSMenu
+ (NSURL *)defaultURL {
    return [NSURL URLWithString:kMenu5chURL];
}
- (BOOL)bbsloadDone:(NSData *)data bbsloader:(id)loader {
    NSData *src = data;
    if ([data length] && [data rangeOfData:[@"5ch.io" dataUsingEncoding:NSASCIIStringEncoding]
                                   options:0 range:NSMakeRange(0, [data length])].location != NSNotFound) {
        src = BFBuildMenu(data);
        BFLog(@"menu rebuilt: %lu -> %lu bytes", (unsigned long)[data length], (unsigned long)[src length]);
    } else {
        BFLog(@"menu load passthrough (%lu bytes)", (unsigned long)[data length]);
    }
    return %orig(src, loader);
}
%end

%hook BBSLoader
- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e {
    BFLog(@"loader fail %@ : %@", [self performSelector:@selector(urlString)], e);
    %orig;
}
%end

%hook UIBLRootViewController
- (void)bbsloadError:(id)loader {
    BFLog(@"menu bbsloadError url=%@ err=%@ msg=%@", [loader performSelector:@selector(urlString)],
          [loader performSelector:@selector(error)], [loader performSelector:@selector(errorMessage)]);
    %orig;
}
%end

%hook BBSBrd
+ (id)convertURLToOpenTheadOrBoard:(id)url {
    return %orig(BFInternalURLArg(url));
}
%end

%hook BB2CAppDelegate
- (BOOL)openURL:(id)url delegate:(id)d forceReloadAll:(BOOL)f titleHint:(id)t showProgress:(BOOL)p {
    return %orig(BFInternalURLArg(url), d, f, t, p);
}
- (BOOL)openURL:(id)url delegate:(id)d forceReloadAll:(BOOL)f titleHint:(id)t {
    return %orig(BFInternalURLArg(url), d, f, t);
}
%end

%hook UIBLRootViewController
- (BOOL)openURL:(id)url titleHint:(id)t delegate:(id)d {
    return %orig(BFInternalURLArg(url), t, d);
}
- (BOOL)openURL:(id)url delegate:(id)d {
    return %orig(BFInternalURLArg(url), d);
}
%end

%hook UIBLResViewController
- (BOOL)openURL:(id)url delegate:(id)d forceReloadAll:(BOOL)f titleHint:(id)t {
    return %orig(BFInternalURLArg(url), d, f, t);
}
%end

%ctor {
    @autoreleasepool {
        BFLog(@"loaded into %@", [[NSBundle mainBundle] bundleIdentifier]);
        [NSURLProtocol registerClass:[BFScDirectProtocol class]];
        %init;
    }
}
