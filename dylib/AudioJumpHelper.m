//
//  AudioJumpHelper.m
//  Ultra-lightweight O(1) event-gated universal dylib for self-signed iOS audio apps.
//  Writes ONCE per playback session to App Group file (zero cfprefsd/securityd spam).
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static NSString *const kAJFileName = @"audiojump.json";
static NSString *const kAJKeychainService = @"com.blobswap.audiojump";
static NSString *const kAJKeychainAccount = @"state";
static const NSUInteger kAJMaxRecentCount = 8;

static NSURL *gSharedFileURL = nil;
static NSString *gKeychainGroup = nil;
static NSString *gCurrentScheme = nil;
static NSString *gCurrentAppName = nil;
static NSString *gCurrentBundleID = nil;
static dispatch_queue_t gReportQueue = nil;

// Lock-free hot-path gates: 0 allocations, 0 ObjC calls, 0 I/O during playback ticks
static atomic_int gNeedsReport = 1;
static atomic_int gLastPlaybackState = -1;
static BOOL gHooksInstalled = NO;

#pragma mark - Provisioning Profile Parsing

static NSDictionary *AJReadProvisioningEntitlements(void) {
    @try {
        NSString *profilePath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
        if (profilePath.length == 0) return nil;

        NSData *rawData = [NSData dataWithContentsOfFile:profilePath];
        if (rawData.length == 0) return nil;

        NSData *startTag = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
        NSData *endTag = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];

        NSRange startRange = [rawData rangeOfData:startTag options:0 range:NSMakeRange(0, rawData.length)];
        if (startRange.location == NSNotFound) return nil;

        NSRange searchEndRange = NSMakeRange(startRange.location, rawData.length - startRange.location);
        NSRange endRange = [rawData rangeOfData:endTag options:0 range:searchEndRange];
        if (endRange.location == NSNotFound) return nil;

        NSUInteger plistLength = (endRange.location + endRange.length) - startRange.location;
        NSData *plistData = [rawData subdataWithRange:NSMakeRange(startRange.location, plistLength)];

        id plist = [NSPropertyListSerialization propertyListWithData:plistData
                                                             options:NSPropertyListImmutable
                                                              format:NULL
                                                               error:nil];
        if (![plist isKindOfClass:[NSDictionary class]]) return nil;

        NSDictionary *entitlements = plist[@"Entitlements"];
        return [entitlements isKindOfClass:[NSDictionary class]] ? entitlements : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

static void AJInitSharedChannels(void) {
    NSDictionary *entitlements = AJReadProvisioningEntitlements();
    if (!entitlements) return;

    // 1. Verify actual accessible App Group container (avoids cfprefsd spam if entitlement is missing)
    id appGroups = entitlements[@"com.apple.security.application-groups"];
    if ([appGroups isKindOfClass:[NSArray class]]) {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (id item in (NSArray *)appGroups) {
            if ([item isKindOfClass:[NSString class]]) {
                NSString *group = (NSString *)item;
                if (group.length > 0 && [group rangeOfString:@"*"].location == NSNotFound) {
                    NSURL *container = [fm containerURLForSecurityApplicationGroupIdentifier:group];
                    if (container != nil) {
                        gSharedFileURL = [container URLByAppendingPathComponent:kAJFileName];
                        break;
                    }
                }
            }
        }
    }

    // 2. Keychain Access Group fallback (only used if no accessible App Group container)
    if (!gSharedFileURL) {
        id keychainGroups = entitlements[@"keychain-access-groups"];
        if ([keychainGroups isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)keychainGroups) {
                if ([item isKindOfClass:[NSString class]]) {
                    NSString *group = (NSString *)item;
                    if (group.length == 0) continue;
                    if ([group hasSuffix:@".*"]) {
                        NSString *prefix = [group substringToIndex:group.length - 1];
                        gKeychainGroup = [[prefix stringByAppendingString:@"audiojump.shared"] copy];
                    } else {
                        gKeychainGroup = [group copy];
                    }
                    break;
                }
            }
        }
    }
}

#pragma mark - App Metadata & URL Scheme Detection

static BOOL AJIsLikelyOAuthOrSDKScheme(NSString *scheme) {
    NSString *lower = scheme.lowercaseString;
    NSArray<NSString *> *ignoredPrefixes = @[
        @"http", @"https", @"fb", @"wx", @"weixin", @"tencent", @"wb",
        @"sinaweibosso", @"alipay", @"alipays", @"com.googleusercontent",
        @"db-", @"pin", @"line3rdp", @"twitterkit", @"qq", @"mqq"
    ];
    for (NSString *prefix in ignoredPrefixes) {
        if ([lower hasPrefix:prefix]) return YES;
    }
    return NO;
}

static NSString *AJFormatSchemeURL(NSString *rawScheme) {
    if (rawScheme.length == 0) return nil;
    return [rawScheme containsString:@"://"] ? rawScheme : [rawScheme stringByAppendingString:@"://"];
}

static void AJInitAppMetadata(void) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    gCurrentBundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown.bundle";

    NSString *displayName = info[@"CFBundleDisplayName"];
    if (![displayName isKindOfClass:[NSString class]] || displayName.length == 0) {
        displayName = info[@"CFBundleName"];
    }
    gCurrentAppName = ([displayName isKindOfClass:[NSString class]] && displayName.length > 0)
        ? [displayName copy]
        : [gCurrentBundleID copy];

    NSMutableArray<NSString *> *allSchemes = [NSMutableArray array];
    id urlTypes = info[@"CFBundleURLTypes"];
    if ([urlTypes isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)urlTypes) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id schemes = entry[@"CFBundleURLSchemes"];
            if (![schemes isKindOfClass:[NSArray class]]) continue;
            for (id s in (NSArray *)schemes) {
                if ([s isKindOfClass:[NSString class]] && ((NSString *)s).length > 0) {
                    [allSchemes addObject:(NSString *)s];
                }
            }
        }
    }

    NSString *chosen = nil;
    for (NSString *s in allSchemes) {
        NSString *lower = s.lowercaseString;
        if ([lower hasPrefix:@"jump-"] || [lower hasPrefix:@"audiojump"]) {
            chosen = s;
            break;
        }
    }
    if (!chosen) {
        for (NSString *s in allSchemes) {
            if (!AJIsLikelyOAuthOrSDKScheme(s)) {
                chosen = s;
                break;
            }
        }
    }
    if (!chosen && allSchemes.count > 0) {
        chosen = allSchemes.firstObject;
    }

    gCurrentScheme = AJFormatSchemeURL(chosen);
}

#pragma mark - Storage (Direct File in App Group Container or Keychain Fallback)

static NSData *AJReadExistingData(void) {
    if (gSharedFileURL) {
        return [NSData dataWithContentsOfURL:gSharedFileURL];
    }
    if (gKeychainGroup.length > 0) {
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kAJKeychainService,
            (__bridge id)kSecAttrAccount: kAJKeychainAccount,
            (__bridge id)kSecAttrAccessGroup: gKeychainGroup,
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
        };
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (status == errSecSuccess && result != NULL) {
            return (__bridge_transfer NSData *)result;
        }
    }
    return nil;
}

static void AJWriteData(NSData *jsonData) {
    if (jsonData.length == 0) return;

    if (gSharedFileURL) {
        [jsonData writeToURL:gSharedFileURL atomically:YES];
        return;
    }

    if (gKeychainGroup.length > 0) {
        NSDictionary *baseQuery = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kAJKeychainService,
            (__bridge id)kSecAttrAccount: kAJKeychainAccount,
            (__bridge id)kSecAttrAccessGroup: gKeychainGroup
        };
        NSDictionary *updateAttrs = @{
            (__bridge id)kSecValueData: jsonData,
            (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlock
        };
        OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)baseQuery, (__bridge CFDictionaryRef)updateAttrs);
        if (status == errSecItemNotFound) {
            NSMutableDictionary *addQuery = [baseQuery mutableCopy];
            [addQuery addEntriesFromDictionary:updateAttrs];
            SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
        }
    }
}

static void AJScheduleWrite(void) {
    if (gCurrentScheme.length == 0 || !gReportQueue) return;

    dispatch_async(gReportQueue, ^{
        @try {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

            NSDictionary *existing = nil;
            NSData *raw = AJReadExistingData();
            if (raw.length > 0) {
                id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
                if ([obj isKindOfClass:[NSDictionary class]]) {
                    existing = (NSDictionary *)obj;
                }
            }

            NSDictionary *currentRecord = @{
                @"scheme": gCurrentScheme,
                @"bundleId": gCurrentBundleID ?: @"",
                @"name": gCurrentAppName ?: gCurrentScheme,
                @"ts": @(now)
            };

            NSMutableArray<NSDictionary *> *recent = [NSMutableArray array];
            [recent addObject:currentRecord];

            id oldRecent = existing[@"recent"];
            if ([oldRecent isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)oldRecent) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    NSString *scheme = item[@"scheme"];
                    if (![scheme isKindOfClass:[NSString class]] || scheme.length == 0) continue;
                    if ([scheme.lowercaseString isEqualToString:gCurrentScheme.lowercaseString]) continue;
                    [recent addObject:(NSDictionary *)item];
                    if (recent.count >= kAJMaxRecentCount) break;
                }
            }

            NSDictionary *payload = @{
                @"current": currentRecord,
                @"recent": recent
            };

            NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
            AJWriteData(jsonData);
        } @catch (NSException *e) {
            // Never crash host app
        }
    });
}

#pragma mark - Ultra-Low-Overhead Hooks

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *) = NULL;
static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (orig_setNowPlayingInfo) {
        orig_setNowPlayingInfo(self, _cmd, info);
    }
    // Fast path: single atomic load (~1ns). Ignores per-second timer & live-lyric updates!
    if (atomic_load_explicit(&gNeedsReport, memory_order_relaxed) == 0) {
        return;
    }
    if (info != nil && info.count > 0) {
        if (atomic_exchange(&gNeedsReport, 0) == 1) {
            AJScheduleWrite();
        }
    }
}

static void (*orig_setPlaybackState)(id, SEL, MPNowPlayingPlaybackState) = NULL;
static void hooked_setPlaybackState(id self, SEL _cmd, MPNowPlayingPlaybackState state) {
    if (orig_setPlaybackState) {
        orig_setPlaybackState(self, _cmd, state);
    }
    int newState = (int)state;
    int prevState = atomic_load_explicit(&gLastPlaybackState, memory_order_relaxed);
    if (newState == prevState) {
        return;
    }
    atomic_store_explicit(&gLastPlaybackState, newState, memory_order_relaxed);

    if (state == MPNowPlayingPlaybackStatePlaying) {
        atomic_store(&gNeedsReport, 0);
        AJScheduleWrite();
    } else if (state == MPNowPlayingPlaybackStatePaused || state == MPNowPlayingPlaybackStateStopped) {
        atomic_store(&gNeedsReport, 1);
    }
}

static void AJSwizzleSafely(Class cls, SEL sel, IMP replacement, IMP *originalOut) {
    if (!cls || !originalOut || *originalOut != NULL) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (!orig || orig == replacement) return;
    *originalOut = orig;
    method_setImplementation(m, replacement);
}

static void AJSetupAfterLaunch(void) {
    if (gHooksInstalled) return;
    gHooksInstalled = YES;

    @try {
        if (![[[NSBundle mainBundle] bundlePath] hasSuffix:@".app"]) {
            return;
        }

        gReportQueue = dispatch_queue_create("com.blobswap.audiojump.queue", DISPATCH_QUEUE_SERIAL);
        AJInitSharedChannels();
        AJInitAppMetadata();

        if (gCurrentScheme.length == 0 || (!gSharedFileURL && gKeychainGroup.length == 0)) {
            return;
        }

        Class mpClass = objc_getClass("MPNowPlayingInfoCenter");
        AJSwizzleSafely(mpClass, @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
        AJSwizzleSafely(mpClass, @selector(setPlaybackState:), (IMP)hooked_setPlaybackState, (IMP *)&orig_setPlaybackState);

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            atomic_store(&gNeedsReport, 1);
        }];

        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            atomic_store(&gNeedsReport, 1);
        }];
    } @catch (NSException *e) {
        // Never crash host app
    }
}

#pragma mark - Entry Point

__attribute__((constructor))
static void AJEntry(void) {
    @autoreleasepool {
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            AJSetupAfterLaunch();
        }];
    }
}
