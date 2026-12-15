//
//  AudioJumpHelper.m
//  Universal dylib for self-signed iOS audio apps to report active playback
//  to blobswap (hotd0g) via shared App Group + Keychain Sharing.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>

static NSString *const kAJStorageKey = @"com.blobswap.audiojump.state";
static NSString *const kAJKeychainService = @"com.blobswap.audiojump";
static NSString *const kAJKeychainAccount = @"state";
static const NSUInteger kAJMaxRecentCount = 8;

static NSString *gAppGroupID = nil;
static NSString *gKeychainGroup = nil;
static NSString *gCurrentScheme = nil;
static NSString *gCurrentAppName = nil;
static NSString *gCurrentBundleID = nil;
static NSTimeInterval gLastReportTimestamp = 0;
static dispatch_queue_t gReportQueue = nil;

#pragma mark - Provisioning Profile Parsing

static NSDictionary *AJReadProvisioningEntitlements(void) {
    NSString *profilePath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (profilePath.length == 0) {
        return nil;
    }

    NSData *rawData = [NSData dataWithContentsOfFile:profilePath];
    if (rawData.length == 0) {
        return nil;
    }

    NSData *startTag = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
    NSData *endTag = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];

    NSRange startRange = [rawData rangeOfData:startTag options:0 range:NSMakeRange(0, rawData.length)];
    if (startRange.location == NSNotFound) {
        return nil;
    }

    NSRange searchEndRange = NSMakeRange(startRange.location, rawData.length - startRange.location);
    NSRange endRange = [rawData rangeOfData:endTag options:0 range:searchEndRange];
    if (endRange.location == NSNotFound) {
        return nil;
    }

    NSUInteger plistLength = (endRange.location + endRange.length) - startRange.location;
    NSData *plistData = [rawData subdataWithRange:NSMakeRange(startRange.location, plistLength)];

    NSError *error = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:plistData
                                                         options:NSPropertyListImmutable
                                                          format:NULL
                                                           error:&error];
    if (![plist isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    NSDictionary *entitlements = plist[@"Entitlements"];
    return [entitlements isKindOfClass:[NSDictionary class]] ? entitlements : nil;
}

static void AJInitSharedChannels(void) {
    NSDictionary *entitlements = AJReadProvisioningEntitlements();
    if (!entitlements) {
        return;
    }

    // 1. Detect concrete App Group (ignore wildcard entries containing '*')
    id appGroups = entitlements[@"com.apple.security.application-groups"];
    if ([appGroups isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)appGroups) {
            if ([item isKindOfClass:[NSString class]]) {
                NSString *group = (NSString *)item;
                if (group.length > 0 && [group rangeOfString:@"*"].location == NSNotFound) {
                    gAppGroupID = [group copy];
                    break;
                }
            }
        }
    }

    // 2. Detect Keychain Access Group (supports both explicit and wildcard TEAMID.*)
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

#pragma mark - App Metadata & URL Scheme Detection

static BOOL AJIsLikelyOAuthOrSDKScheme(NSString *scheme) {
    NSString *lower = scheme.lowercaseString;
    NSArray<NSString *> *ignoredPrefixes = @[
        @"http", @"https", @"fb", @"wx", @"weixin", @"tencent", @"wb",
        @"sinaweibosso", @"alipay", @"alipays", @"com.googleusercontent",
        @"db-", @"pin", @"line3rdp", @"twitterkit", @"qq", @"mqq"
    ];
    for (NSString *prefix in ignoredPrefixes) {
        if ([lower hasPrefix:prefix]) {
            return YES;
        }
    }
    return NO;
}

static NSString *AJFormatSchemeURL(NSString *rawScheme) {
    if (rawScheme.length == 0) return nil;
    if ([rawScheme containsString:@"://"]) {
        return rawScheme;
    }
    return [rawScheme stringByAppendingString:@"://"];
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

    // Priority 1: Explicit custom scheme starting with "jump-" or "audiojump"
    for (NSString *s in allSchemes) {
        NSString *lower = s.lowercaseString;
        if ([lower hasPrefix:@"jump-"] || [lower hasPrefix:@"audiojump"]) {
            chosen = s;
            break;
        }
    }

    // Priority 2: First non-SDK / non-OAuth scheme
    if (!chosen) {
        for (NSString *s in allSchemes) {
            if (!AJIsLikelyOAuthOrSDKScheme(s)) {
                chosen = s;
                break;
            }
        }
    }

    // Priority 3: First available scheme
    if (!chosen && allSchemes.count > 0) {
        chosen = allSchemes.firstObject;
    }

    gCurrentScheme = AJFormatSchemeURL(chosen);
}

#pragma mark - Shared Storage Read / Write

static NSData *AJReadFromAppGroup(void) {
    if (gAppGroupID.length == 0) return nil;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:gAppGroupID];
    id value = [defaults objectForKey:kAJStorageKey];
    if ([value isKindOfClass:[NSData class]]) {
        return (NSData *)value;
    }
    if ([value isKindOfClass:[NSString class]]) {
        return [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
    }
    return nil;
}

static void AJWriteToAppGroup(NSData *jsonData) {
    if (gAppGroupID.length == 0 || jsonData.length == 0) return;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:gAppGroupID];
    [defaults setObject:jsonData forKey:kAJStorageKey];
    [defaults synchronize];
}

static NSData *AJReadFromKeychain(void) {
    if (gKeychainGroup.length == 0) return nil;

    NSMutableDictionary *query = [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kAJKeychainService,
        (__bridge id)kSecAttrAccount: kAJKeychainAccount,
        (__bridge id)kSecAttrAccessGroup: gKeychainGroup,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    } mutableCopy];

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result != NULL) {
        return (__bridge_transfer NSData *)result;
    }
    return nil;
}

static void AJWriteToKeychain(NSData *jsonData) {
    if (gKeychainGroup.length == 0 || jsonData.length == 0) return;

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

static NSDictionary *AJLoadExistingState(void) {
    NSData *data = AJReadFromAppGroup();
    if (!data) {
        data = AJReadFromKeychain();
    }
    if (!data) return nil;

    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static void AJReportPlaybackNow(void) {
    if (gCurrentScheme.length == 0) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gLastReportTimestamp < 1.5) {
        return;
    }
    gLastReportTimestamp = now;

    dispatch_async(gReportQueue, ^{
        NSDictionary *currentRecord = @{
            @"scheme": gCurrentScheme,
            @"bundleId": gCurrentBundleID ?: @"",
            @"name": gCurrentAppName ?: gCurrentScheme,
            @"ts": @(now)
        };

        NSMutableArray<NSDictionary *> *recent = [NSMutableArray array];
        [recent addObject:currentRecord];

        NSDictionary *existing = AJLoadExistingState();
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
        if (jsonData.length > 0) {
            AJWriteToAppGroup(jsonData);
            AJWriteToKeychain(jsonData);
        }
    });
}

#pragma mark - Method Swizzling Hooks

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *);
static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    orig_setNowPlayingInfo(self, _cmd, info);
    if (info != nil && info.count > 0) {
        AJReportPlaybackNow();
    }
}

static void (*orig_setPlaybackState)(id, SEL, MPNowPlayingPlaybackState);
static void hooked_setPlaybackState(id self, SEL _cmd, MPNowPlayingPlaybackState state) {
    orig_setPlaybackState(self, _cmd, state);
    if (state == MPNowPlayingPlaybackStatePlaying) {
        AJReportPlaybackNow();
    }
}

static BOOL (*orig_setActiveWithOptions)(id, SEL, BOOL, AVAudioSessionSetActiveOptions, NSError **);
static BOOL hooked_setActiveWithOptions(id self, SEL _cmd, BOOL active, AVAudioSessionSetActiveOptions options, NSError **outError) {
    BOOL result = orig_setActiveWithOptions(self, _cmd, active, options, outError);
    if (result && active) {
        AVAudioSessionCategory category = [(AVAudioSession *)self category];
        if ([category isEqualToString:AVAudioSessionCategoryPlayback] ||
            [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
            AJReportPlaybackNow();
        }
    }
    return result;
}

static BOOL (*orig_setActive)(id, SEL, BOOL, NSError **);
static BOOL hooked_setActive(id self, SEL _cmd, BOOL active, NSError **outError) {
    BOOL result = orig_setActive(self, _cmd, active, outError);
    if (result && active) {
        AVAudioSessionCategory category = [(AVAudioSession *)self category];
        if ([category isEqualToString:AVAudioSessionCategoryPlayback] ||
            [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
            AJReportPlaybackNow();
        }
    }
    return result;
}

static void AJSwizzleMethod(Class cls, SEL sel, IMP replacement, IMP *originalOut) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *originalOut = method_setImplementation(m, replacement);
}

#pragma mark - Entry Point

__attribute__((constructor))
static void AJEntry(void) {
    @autoreleasepool {
        gReportQueue = dispatch_queue_create("com.blobswap.audiojump.queue", DISPATCH_QUEUE_SERIAL);
        AJInitSharedChannels();
        AJInitAppMetadata();

        if (gCurrentScheme.length == 0 || (gAppGroupID.length == 0 && gKeychainGroup.length == 0)) {
            return;
        }

        Class mpClass = objc_getClass("MPNowPlayingInfoCenter");
        AJSwizzleMethod(mpClass, @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
        AJSwizzleMethod(mpClass, @selector(setPlaybackState:), (IMP)hooked_setPlaybackState, (IMP *)&orig_setPlaybackState);

        Class avClass = objc_getClass("AVAudioSession");
        AJSwizzleMethod(avClass, @selector(setActive:withOptions:error:), (IMP)hooked_setActiveWithOptions, (IMP *)&orig_setActiveWithOptions);
        AJSwizzleMethod(avClass, @selector(setActive:error:), (IMP)hooked_setActive, (IMP *)&orig_setActive);
    }
}
