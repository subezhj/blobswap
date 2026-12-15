//
//  AudioJumpHelper.m
//  Lightweight, zero-heating, crash-safe universal dylib for self-signed iOS audio apps.
//  Reports active audio app to blobswap (hotd0g) via App Group (preferred) or Keychain Sharing.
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
static dispatch_queue_t gReportQueue = nil;

// Deduplication state (accessed only on gReportQueue)
static NSString *gLastTrackSignature = nil;
static NSTimeInterval gLastWriteTime = 0;
static BOOL gNeedsReassertOnNextPlayback = YES;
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

    // 1. Concrete App Group (preferred: lightweight, zero securityd overhead)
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

    // 2. Keychain Access Group (fallback only if no concrete App Group)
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

#pragma mark - Shared Storage (Low-Power: App Group preferred, Keychain fallback)

static NSData *AJReadFromAppGroup(void) {
    if (gAppGroupID.length == 0) return nil;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:gAppGroupID];
    id value = [defaults objectForKey:kAJStorageKey];
    if ([value isKindOfClass:[NSData class]]) return (NSData *)value;
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
    return nil;
}

static BOOL AJWriteToAppGroup(NSData *jsonData) {
    if (gAppGroupID.length == 0 || jsonData.length == 0) return NO;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:gAppGroupID];
    if (!defaults) return NO;
    [defaults setObject:jsonData forKey:kAJStorageKey];
    // Note: Do NOT call [defaults synchronize] - avoids forced disk flush / heating
    return YES;
}

static NSData *AJReadFromKeychain(void) {
    if (gKeychainGroup.length == 0) return nil;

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

/// Event-driven write: avoids repeated writes during per-second playback timer ticks.
static void AJReportPlaybackIfNeeded(NSString *trackSignature, BOOL forceReassert) {
    if (gCurrentScheme.length == 0 || !gReportQueue) return;

    NSString *sigCopy = [trackSignature copy];
    dispatch_async(gReportQueue, ^{
        @try {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            BOOL trackChanged = (sigCopy.length > 0 && ![sigCopy isEqualToString:gLastTrackSignature]);

            // Only write when:
            // 1. First playback or after foreground/interruption (gNeedsReassertOnNextPlayback)
            // 2. Explicit playback state transition to Playing (forceReassert)
            // 3. Track title actually changed (trackChanged)
            // Otherwise, completely skip I/O so playback timer ticks cost ~0% CPU!
            if (!gNeedsReassertOnNextPlayback && !forceReassert && !trackChanged) {
                return;
            }

            // Still guard against rapid burst calls within 1.5s unless track changed
            if (!trackChanged && (now - gLastWriteTime < 1.5)) {
                return;
            }

            if (sigCopy.length > 0) {
                gLastTrackSignature = sigCopy;
            }
            gNeedsReassertOnNextPlayback = NO;
            gLastWriteTime = now;

            NSDictionary *existing = AJLoadExistingState();

            // If we're already the recorded current app and last write was recent (< 120s), skip writing
            NSDictionary *existingCurrent = existing[@"current"];
            if ([existingCurrent isKindOfClass:[NSDictionary class]]) {
                NSString *existingScheme = existingCurrent[@"scheme"];
                NSNumber *existingTs = existingCurrent[@"ts"];
                if ([existingScheme isKindOfClass:[NSString class]] &&
                    [existingScheme.lowercaseString isEqualToString:gCurrentScheme.lowercaseString] &&
                    [existingTs isKindOfClass:[NSNumber class]] &&
                    (now - existingTs.doubleValue < 120.0) &&
                    !forceReassert) {
                    return;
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
            if (jsonData.length == 0) return;

            // Prefer App Group only to avoid waking securityd; fallback to Keychain if no App Group
            BOOL wroteAppGroup = AJWriteToAppGroup(jsonData);
            if (!wroteAppGroup) {
                AJWriteToKeychain(jsonData);
            }
        } @catch (NSException *e) {
            // Never crash host app
        }
    });
}

#pragma mark - Safe Method Swizzling (Only MPNowPlayingInfoCenter void methods)

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *) = NULL;
static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (orig_setNowPlayingInfo) {
        orig_setNowPlayingInfo(self, _cmd, info);
    }
    if (info != nil && info.count > 0) {
        NSString *title = nil;
        id rawTitle = info[MPMediaItemPropertyTitle];
        if ([rawTitle isKindOfClass:[NSString class]]) {
            title = (NSString *)rawTitle;
        }
        AJReportPlaybackIfNeeded(title, NO);
    }
}

static void (*orig_setPlaybackState)(id, SEL, MPNowPlayingPlaybackState) = NULL;
static void hooked_setPlaybackState(id self, SEL _cmd, MPNowPlayingPlaybackState state) {
    if (orig_setPlaybackState) {
        orig_setPlaybackState(self, _cmd, state);
    }
    if (state == MPNowPlayingPlaybackStatePlaying) {
        AJReportPlaybackIfNeeded(nil, YES);
    } else if (state == MPNowPlayingPlaybackStatePaused || state == MPNowPlayingPlaybackStateStopped) {
        if (gReportQueue) {
            dispatch_async(gReportQueue, ^{
                gNeedsReassertOnNextPlayback = YES;
            });
        }
    }
}

static void AJSwizzleSafely(Class cls, SEL sel, IMP replacement, IMP *originalOut) {
    if (!cls || !originalOut || *originalOut != NULL) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    // Store original IMP BEFORE replacing to prevent race-condition NULL deref
    IMP orig = method_getImplementation(m);
    if (!orig || orig == replacement) return;
    *originalOut = orig;
    method_setImplementation(m, replacement);
}

static void AJSetupAfterLaunch(void) {
    if (gHooksInstalled) return;
    gHooksInstalled = YES;

    @try {
        // Never run inside app extensions (.appex)
        if (![[[NSBundle mainBundle] bundlePath] hasSuffix:@".app"]) {
            return;
        }

        gReportQueue = dispatch_queue_create("com.blobswap.audiojump.queue", DISPATCH_QUEUE_SERIAL);
        AJInitSharedChannels();
        AJInitAppMetadata();

        if (gCurrentScheme.length == 0 || (gAppGroupID.length == 0 && gKeychainGroup.length == 0)) {
            return;
        }

        Class mpClass = objc_getClass("MPNowPlayingInfoCenter");
        AJSwizzleSafely(mpClass, @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
        AJSwizzleSafely(mpClass, @selector(setPlaybackState:), (IMP)hooked_setPlaybackState, (IMP *)&orig_setPlaybackState);

        // Mark re-assert on foreground or audio interruption end (zero swizzling, pure notifications)
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            if (gReportQueue) {
                dispatch_async(gReportQueue, ^{
                    gNeedsReassertOnNextPlayback = YES;
                });
            }
        }];

        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            if (gReportQueue) {
                dispatch_async(gReportQueue, ^{
                    gNeedsReassertOnNextPlayback = YES;
                });
            }
        }];
    } @catch (NSException *e) {
        // Never crash host app
    }
}

#pragma mark - Entry Point (Deferred until DidFinishLaunching to prevent startup crashes)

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
