#import "Provider.h"
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

@protocol FSWireProxy
- (void)acquireWithId:(id)identifier request:(id)request reply:(void (^)(id, NSError *))reply;
- (void)updateWithId:(id)identifier request:(id)request reply:(void (^)(NSError *))reply;
- (void)snapshotWithId:(id)identifier reply:(void (^)(id, NSError *))reply;
- (void)provideSettingsViewModelsWithContentTypes:(id)types reply:(void (^)(id, NSError *))reply;
- (void)invalidateWithId:(id)identifier reply:(void (^)(NSError *))reply;
- (void)isChoiceDownloadedWith:(id)choice reply:(void (^)(NSNumber *, NSError *))reply;
@end

@interface WireCoder : NSCoder
@property NSDictionary *objects;
@end
@implementation WireCoder
- (BOOL)allowsKeyedCoding {
    return YES;
}
- (BOOL)requiresSecureCoding {
    return YES;
}
- (id)decodeObjectOfClass:(Class)cls forKey:(NSString *)key {
    id object = self.objects[key];
    return [object isKindOfClass:cls] ? object : nil;
}
- (NSArray *)decodeArrayOfObjectsOfClasses:(NSSet *)classes forKey:(NSString *)key {
    return @[];
}
@end

static id Box(NSString *name, NSString *key, id value) {
    WireCoder *coder = WireCoder.new;
    coder.objects =
        @{key : [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil]};
    return [[NSClassFromString(name) alloc] initWithCoder:coder];
}

static BOOL WriteCatalog(NSURL *url, NSString *title, BOOL atomically) {
    NSDictionary *catalog = @{@"version":@1, @"items":@[@{@"id":@"clip", @"title":title, @"kind":@"video", @"file":@"Media/clip.mov"}]};
    return [[NSJSONSerialization dataWithJSONObject:catalog options:0 error:nil] writeToURL:url atomically:atomically];
}

@interface FSCatalogHost : NSObject
@property BOOL expecting;
@property BOOL allowCatalogCreation;
@property NSUInteger accessRequests;
@property NSUInteger publications;
@property NSUInteger fallbackPublications;
@property NSURL *catalogURL;
@property BOOL refreshed;
@property NSString *expectedTitle;
@property NSString *failure;
@property dispatch_semaphore_t pending;
@property dispatch_semaphore_t missing;
@end
@implementation FSCatalogHost
- (void)requestReadOnlyAccessTo:(NSURL *)url reply:(void (^)(id, NSError *))reply {
    if (!self.expecting || ![url.path isEqualToString:self.catalogURL.path]) {
        reply(nil, [NSError errorWithDomain:@"org.flua.WallpaperPrototype" code:2 userInfo:@{NSLocalizedDescriptionKey : @"Unexpected catalog access"}]);
        return;
    }
    self.accessRequests++;
    if (self.accessRequests == 1) {
        reply(self.catalogURL, nil);
        return;
    }
    if (self.accessRequests == 2 || !self.allowCatalogCreation) {
        reply(nil, [NSError errorWithDomain:@"org.flua.WallpaperPrototype" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Temporary catalog access failure"}]);
        return;
    }
    NSURL *media = [self.catalogURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Media" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:media withIntermediateDirectories:YES attributes:nil error:nil];
    WriteCatalog(self.catalogURL, self.expectedTitle ?: @"Clip", YES);
    id wrapper = ((id (*)(id, SEL, id, BOOL))objc_msgSend)([NSClassFromString(@"NSSecurityScopedURLWrapper") alloc], NSSelectorFromString(@"initWithURL:readonly:"), self.catalogURL, YES);
    reply(wrapper ?: self.catalogURL, nil);
}
- (void)updateSettingsViewModels:(id)models reply:(void (^)(NSError *))reply {
    // Serialize notifications with the main-thread expectation changes.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *items = FSInspectSettings(models)[@"screenSaver"][@"groups"][0][@"items"];
        NSDictionary *clip = items.count >= 4 ? items[3] : nil;
        if (!clip && self.expecting) {
            self.fallbackPublications++;
            if (self.missing) dispatch_semaphore_signal(self.missing);
        }
        if ([clip[@"localizedName"] isEqual:self.expectedTitle ?: @"Clip"]) {
            self.publications++;
            self.refreshed = [clip[@"contentBadge"][@"video"] isKindOfClass:NSDictionary.class] &&
                             [clip[@"choice"][@"id"][@"descriptor"][@"files"] count] == 1;
            if (!self.refreshed)
                self.failure = @"Catalog refresh omitted the library video";
            if (self.pending)
                dispatch_semaphore_signal(self.pending);
        }
        reply(nil);
    });
}
@end
@interface Listener : NSObject <NSXPCListenerDelegate>
@end
@implementation Listener
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    return FSConfigureConnection(connection);
}
@end

static BOOL Wait(dispatch_semaphore_t semaphore) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:12];
    while (dispatch_semaphore_wait(semaphore, DISPATCH_TIME_NOW) != 0) {
        if (deadline.timeIntervalSinceNow <= 0)
            return NO;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return YES;
}

static void DrainCatalogUpdates(void) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
}

static BOOL WaitForOnePublication(FSCatalogHost *host) {
    BOOL published = Wait(host.pending) && host.refreshed;
    if (published) DrainCatalogUpdates();
    return published && host.publications == 1;
}

int main(void) {
    @autoreleasepool {
        if (!dlopen("/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework/WallpaperExtensionKit",
                    RTLD_LAZY))
            return 1;
        Listener *delegate = Listener.new;
        NSXPCListener *listener = NSXPCListener.anonymousListener;
        listener.delegate = delegate;
        [listener resume];
        NSXPCConnection *client = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
        Protocol *protocol = objc_getProtocol("WallpaperExtensionKit.WallpaperExtensionXPCProtocol");
        client.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:protocol];
        FSConfigureInterface(client.remoteObjectInterface);
        FSCatalogHost *catalogHost = FSCatalogHost.new;
        Protocol *proxyProtocol = objc_getProtocol("WallpaperExtensionKit.WallpaperExtensionProxyXPCProtocol");
        client.exportedInterface = [NSXPCInterface interfaceWithProtocol:proxyProtocol];
        FSConfigureHostInterface(client.exportedInterface);
        client.exportedObject = catalogHost;
        [client resume];

        CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        id propertyList = CFBridgingRelease(CGColorSpaceCopyPropertyList(colorSpace));
        CFRelease(colorSpace);
        NSData *colorData = [NSPropertyListSerialization dataWithPropertyList:propertyList
                                                                       format:NSPropertyListBinaryFormat_v1_0
                                                                      options:0
                                                                        error:nil];
        NSDictionary *destination = @{
            @"size" : @[ @32, @32 ],
            @"scaleFactor" : @1,
            @"colorSpace" : [colorData base64EncodedStringWithOptions:0]
        };
        NSDictionary *creation = @{
            @"configuration" : @"",
            @"destination" : destination,
            @"isPreview" : @YES,
            @"presentationMode" : @{@"default" : @{}},
            @"activityState" : @{@"active" : @{}},
            @"systemAppearance" : @{@"light" : @{}},
            @"debugBackgrounds" : @NO
        };
        id identifier = Box(@"WallpaperIDXPC", @"WallpaperID", @{@"id" : @"12345678-1234-1234-1234-123456789ABC"});
        id request = Box(@"WallpaperCreationRequestXPC", @"codable", creation);
        __block dispatch_semaphore_t pending = dispatch_semaphore_create(0);
        __block NSString *failure = @"";
        __block BOOL acquired = NO, updated = NO, snapshotted = NO, catalog = NO, invalidated = NO;
        __block BOOL downloaded = NO;
        id<FSWireProxy> proxy = [client remoteObjectProxyWithErrorHandler:^(NSError *error) {
            failure = error.description;
            dispatch_semaphore_signal(pending);
        }];

        [proxy acquireWithId:identifier
                     request:request
                       reply:^(id remote, NSError *error) {
                           acquired = remote != nil && error == nil;
                           if (!acquired)
                               failure = error.description ?: @"No remote context";
                           dispatch_semaphore_signal(pending);
                       }];
        BOOL complete = Wait(pending);

        if (complete && acquired) {
            pending = dispatch_semaphore_create(0);
            NSMutableDictionary *update = [creation mutableCopy];
            [update removeObjectForKey:@"configuration"];
            [update removeObjectForKey:@"isPreview"];
            update[@"presentationMode"] = @{@"locked" : @{}};
            update[@"activityState"] = @{@"suspended" : @{}};
            [proxy updateWithId:identifier
                        request:Box(@"WallpaperUpdateRequestXPC", @"WallpaperUpdateRequest", update)
                          reply:^(NSError *error) {
                              updated = error == nil;
                              if (!updated)
                                  failure = error.description;
                              dispatch_semaphore_signal(pending);
                          }];
            complete = Wait(pending);
        }
        if (complete && updated) {
            pending = dispatch_semaphore_create(0);
            [proxy snapshotWithId:identifier
                            reply:^(id snapshot, NSError *error) {
                                NSDictionary *info = FSInspectSnapshot(snapshot);
                                snapshotted =
                                    error == nil && [info[@"width"] intValue] == 32 && [info[@"height"] intValue] == 32;
                                if (!snapshotted)
                                    failure = error.description ?: @"Invalid snapshot dimensions";
                                dispatch_semaphore_signal(pending);
                            }];
            complete = Wait(pending);
        }
        if (complete && snapshotted) {
            pending = dispatch_semaphore_create(0);
            [proxy provideSettingsViewModelsWithContentTypes:nil
                                                       reply:^(id settings, NSError *error) {
                                                           NSDictionary *model = FSInspectSettings(settings);
                                                           catalog = error == nil &&
                                                                     [model[@"desktop"][@"groups"] count] == 1 &&
                                                                     [model[@"screenSaver"][@"groups"] count] == 1;
                                                           if (!catalog)
                                                               failure =
                                                                   error.description ?: @"Invalid settings catalog";
                                                           dispatch_semaphore_signal(pending);
                                                       }];
            complete = Wait(pending);
        }
        if (complete && catalog) {
            pending = dispatch_semaphore_create(0);
            [proxy invalidateWithId:identifier
                              reply:^(NSError *error) {
                                  invalidated = error == nil;
                                  if (!invalidated)
                                      failure = error.description;
                                  dispatch_semaphore_signal(pending);
                              }];
            complete = Wait(pending);
        }
        if (complete && catalog) {
            pending = dispatch_semaphore_create(0);
            NSDictionary *choice = FSSettingsModel()[@"desktop"][@"groups"][0][@"items"][0][@"choice"][@"id"];
            [proxy isChoiceDownloadedWith:Box(@"WallpaperChoiceIDXPC", @"WallpaperChoiceID", choice)
                                    reply:^(NSNumber *value, NSError *error) {
                                        downloaded = error == nil && [value isKindOfClass:NSNumber.class] && value.boolValue;
                                        if (!downloaded)
                                            failure = error.description ?: @"Invalid download status";
                                        dispatch_semaphore_signal(pending);
                                    }];
            complete = Wait(pending);
        }
        BOOL catalogRefresh = NO, inPlaceRefresh = NO, atomicRefresh = YES, missingCatalogRecovery = NO, staleRefreshIgnored = YES;
        if (complete && downloaded) {
            NSURL *root = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]] isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:root withIntermediateDirectories:YES attributes:nil error:nil];
            catalogHost.catalogURL = [root URLByAppendingPathComponent:@"catalog.json"];
            catalogHost.expecting = YES;
            catalogHost.allowCatalogCreation = YES;
            catalogHost.pending = dispatch_semaphore_create(0);
            setenv("FLUA_CATALOG", catalogHost.catalogURL.path.UTF8String, 1);
            [proxy provideSettingsViewModelsWithContentTypes:nil reply:^(id settings, NSError *error) {}];
            catalogRefresh = WaitForOnePublication(catalogHost) && catalogHost.accessRequests >= 3;
            if (!catalogRefresh && failure.length == 0)
                failure = catalogHost.failure ?: [NSString stringWithFormat:@"Expected one initial publication, got %lu",
                    (unsigned long)catalogHost.publications];
            for (NSString *title in @[@"In-place edit", @"Updated clip", @"Updated again"]) {
                catalogHost.expectedTitle = title;
                catalogHost.refreshed = NO;
                catalogHost.publications = 0;
                catalogHost.pending = dispatch_semaphore_create(0);
                // A previous catalog push can arrive after the next expectation is armed.
                dispatch_semaphore_t staleReply = dispatch_semaphore_create(0);
                [catalogHost updateSettingsViewModels:Box(@"WallpaperSettingsViewModelsXPC", @"WallpaperSettingsViewModels", FSSettingsModel())
                                               reply:^(NSError *error) { dispatch_semaphore_signal(staleReply); }];
                staleRefreshIgnored = Wait(staleReply) && !catalogHost.refreshed &&
                    dispatch_semaphore_wait(catalogHost.pending, DISPATCH_TIME_NOW) != 0 && staleRefreshIgnored;
                NSNumber *before = [NSFileManager.defaultManager attributesOfItemAtPath:catalogHost.catalogURL.path
                    error:nil][NSFileSystemFileNumber];
                BOOL atomic = ![title isEqual:@"In-place edit"];
                BOOL wrote = WriteCatalog(catalogHost.catalogURL, title, atomic);
                NSNumber *after = [NSFileManager.defaultManager attributesOfItemAtPath:catalogHost.catalogURL.path
                    error:nil][NSFileSystemFileNumber];
                BOOL sameInode = [before isEqual:after];
                BOOL refreshed = wrote && before && after && (atomic ? !sameInode : sameInode) && WaitForOnePublication(catalogHost);
                if (atomic) atomicRefresh = refreshed && atomicRefresh;
                else inPlaceRefresh = refreshed;
            }
            if (!staleRefreshIgnored && failure.length == 0) failure = @"Stale catalog update satisfied a newer expectation";
            if (!inPlaceRefresh && failure.length == 0) failure = @"In-place catalog edit did not publish once";
            if (!atomicRefresh && failure.length == 0) failure = @"Atomic catalog replacement did not publish once";
            catalogHost.allowCatalogCreation = NO;
            catalogHost.expectedTitle = @"Recovered clip";
            catalogHost.refreshed = NO;
            catalogHost.publications = 0;
            catalogHost.fallbackPublications = 0;
            catalogHost.pending = dispatch_semaphore_create(0);
            catalogHost.missing = dispatch_semaphore_create(0);
            BOOL deleted = [NSFileManager.defaultManager removeItemAtURL:catalogHost.catalogURL error:nil];
            BOOL fallback = deleted && Wait(catalogHost.missing);
            if (fallback) DrainCatalogUpdates();
            fallback = fallback && catalogHost.fallbackPublications == 1 &&
                ![NSFileManager.defaultManager fileExistsAtPath:catalogHost.catalogURL.path];
            catalogHost.allowCatalogCreation = YES;
            missingCatalogRecovery = WaitForOnePublication(catalogHost) && fallback;
            if (!missingCatalogRecovery && failure.length == 0) failure = @"Missing catalog did not publish once before and after recovery";
            unsetenv("FLUA_CATALOG");
            [[NSFileManager defaultManager] removeItemAtURL:root error:nil];
        }
        [client invalidate];
        [listener invalidate];
        BOOL ok = complete && acquired && updated && snapshotted && catalog && invalidated && downloaded && catalogRefresh && inPlaceRefresh && atomicRefresh && missingCatalogRecovery && staleRefreshIgnored;
        if (!complete && failure.length == 0)
            failure = @"Timed out";
        NSDictionary *result = @{
            @"anonymousXPCPrivatePayloadRoundtrip" : @(ok),
            @"acquireContextRoundtrip" : @(acquired),
            @"updateLockedSuspendedRoundtrip" : @(updated),
            @"snapshotSurfaceRoundtrip" : @(snapshotted),
            @"settingsCatalogRoundtrip" : @(catalog),
            @"downloadStatusRoundtrip" : @(downloaded),
            @"catalogRefresh" : @(catalogRefresh),
            @"inPlaceCatalogRefresh" : @(inPlaceRefresh),
            @"atomicCatalogRefresh" : @(atomicRefresh),
            @"staleCatalogRefreshIgnored" : @(staleRefreshIgnored),
            @"missingCatalogRecovery" : @(missingCatalogRecovery),
            @"invalidateRoundtrip" : @(invalidated),
            @"failure" : failure,
            @"systemActivationPerformed" : @NO
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:nil];
        fwrite(json.bytes, 1, json.length, stdout);
        puts("");
        return ok ? 0 : 1;
    }
}
