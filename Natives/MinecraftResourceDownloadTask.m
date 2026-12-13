#include <CommonCrypto/CommonDigest.h>

#import "authenticator/BaseAuthenticator.h"
#import "installer/modpack/ModpackAPI.h"
#import "installer/modpack/ModrinthAPI.h"
#import "AFNetworking.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "MinecraftResourceDownloadTask.h"
#import "MinecraftResourceUtils.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

#define kModpackMaxConcurrentDownloads 6
#define kModpackMaxRetryAttempts 3

@interface MinecraftResourceDownloadTask ()
@property AFURLSessionManager* manager;
@property NSMutableArray<NSMutableDictionary *> *modpackQueue;
@property NSMutableArray<NSString *> *modpackFailedFiles;
@property NSUInteger modpackActiveDownloads;
@property NSUInteger modpackQueueIndex;
@end

@implementation MinecraftResourceDownloadTask

- (instancetype)init {
    self = [super init];
    // TODO: implement background download
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
    configuration.timeoutIntervalForRequest = 60;
    configuration.timeoutIntervalForResource = 600;
    configuration.HTTPMaximumConnectionsPerHost = kModpackMaxConcurrentDownloads;
    //backgroundSessionConfigurationWithIdentifier:@"net.kdt.pojavlauncher.downloadtask"];
    self.manager = [[AFURLSessionManager alloc] initWithSessionConfiguration:configuration];
    self.fileList = [NSMutableArray new];
    self.progressList = [NSMutableArray new];
    self.modpackQueue = [NSMutableArray new];
    self.modpackFailedFiles = [NSMutableArray new];
    return self;
}

- (NSURL *)safeURLFromString:(NSString *)urlString {
    if (![urlString isKindOfClass:NSString.class] || urlString.length == 0) {
        return nil;
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        NSString *encoded = [urlString stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLFragmentAllowedCharacterSet]];
        url = [NSURL URLWithString:encoded];
    }
    return url;
}

- (BOOL)isExistingFileValidAtPath:(NSString *)path sha:(NSString *)sha size:(NSUInteger)size altName:(NSString *)altName {
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        return NO;
    }
    if ([sha isKindOfClass:NSString.class] && sha.length > 0) {
        if (getPrefBool(@"general.check_sha")) {
            return [self checkSHAIgnorePref:sha forFile:path altName:altName logSuccess:altName == nil];
        }
    }
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    unsigned long long fileSize = [attrs fileSize];
    if (size > 0) {
        return fileSize == size;
    }
    return fileSize > 0;
}

// Add file to the queue
- (NSURLSessionDownloadTask *)createDownloadTask:(NSString *)url size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path checkAccess:(BOOL)checkAccess success:(void (^)(void))success {
    if (![sha isKindOfClass:NSString.class]) {
        sha = nil;
    }
    if ([self isExistingFileValidAtPath:path sha:sha size:size altName:altName]) {
        if (success) success();
        return nil;
    } else if (checkAccess && ![self checkAccessWithDialog:YES]) {
        return nil;
    }

    NSURL *nsURL = [self safeURLFromString:url];
    NSString *name = altName ?: path.lastPathComponent;
    if (!nsURL) {
        [self finishDownloadWithErrorString:[NSString stringWithFormat:@"Invalid download URL for %@: %@", name, url]];
        return nil;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:nsURL];
    [request setValue:@"Amethyst/iOS" forHTTPHeaderField:@"User-Agent"];
    __block NSProgress *progress;
    __block NSURLSessionDownloadTask *task = [self.manager downloadTaskWithRequest:request progress:nil
    destination:^NSURL * _Nonnull(NSURL * _Nonnull targetPath, NSURLResponse * _Nonnull response) {
        NSLog(@"[MCDL] Downloading %@", name);
        progress = [self.manager downloadProgressForTask:task];
        if (!size && task) {
            @synchronized(self) {
                [self addDownloadTaskToProgress:task size:response.expectedContentLength];
                [self.fileList addObject:name];
            }
        }
        [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return [NSURL fileURLWithPath:path];
    } completionHandler:^(NSURLResponse * _Nonnull response, NSURL * _Nullable filePath, NSError * _Nullable error) {
        if (self.progress.cancelled) {
            // Ignore any further errors
            return;
        }
        NSInteger statusCode = 200;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        if (error != nil) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self finishDownloadWithError:error file:name];
        } else if (statusCode < 200 || statusCode >= 300) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to download %@: HTTP %ld", name, (long)statusCode]];
        } else if (![self checkSHA:sha forFile:path altName:altName]) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to verify file %@: SHA1 mismatch", path.lastPathComponent]];
        } else {
            progress.totalUnitCount = progress.completedUnitCount;
            if (success) success();
        }
    }];

    if (size && task) {
        @synchronized(self) {
            [self addDownloadTaskToProgress:task size:size];
            [self.fileList addObject:name];
        }
    }

    return task;
}

- (NSURLSessionDownloadTask *)createDownloadTask:(NSString *)url size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path success:(void (^)(void))success {
    return [self createDownloadTask:url size:size sha:sha altName:altName toPath:path checkAccess:YES success:success];
}

- (NSURLSessionDownloadTask *)createDownloadTask:(NSString *)url size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path {
    return [self createDownloadTask:url size:size sha:sha altName:altName toPath:path checkAccess:YES success:nil];
}

- (void)addDownloadTaskToProgress:(NSURLSessionDownloadTask *)task size:(NSInteger)size {
    NSProgress *progress = [self.manager downloadProgressForTask:task];
    NSUInteger fileSize = size>0 ? size : 1;
    progress.kind = NSProgressKindFile;
    if (size > 0) {
        progress.totalUnitCount = fileSize;
    }
    [self.progressList addObject:progress];
    [self.progress addChild:progress withPendingUnitCount:fileSize];
    self.progress.totalUnitCount += fileSize;
    self.textProgress.totalUnitCount = self.progress.totalUnitCount;
}

- (void)downloadVersionMetadata:(NSDictionary *)version success:(void (^)(void))success {
    // Download base json
    NSString *versionStr = version[@"id"];
    if ([versionStr isEqualToString:@"latest-release"]) {
        versionStr = getPrefObject(@"internal.latest_version.release");
    } else if ([versionStr isEqualToString:@"latest-snapshot"]) {
        versionStr = getPrefObject(@"internal.latest_version.snapshot");
    }

    NSString *path = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), versionStr];
    // Find it again to resolve latest-*
    version = (id)[MinecraftResourceUtils findVersion:versionStr inList:remoteVersionList];

    void(^completionBlock)(void) = ^{
        self.metadata = parseJSONFromFile(path);
        if (self.metadata[@"NSErrorObject"]) {
            [self finishDownloadWithErrorString:[self.metadata[@"NSErrorObject"] localizedDescription]];
            return;
        }
        if (self.metadata[@"inheritsFrom"]) {
            NSMutableDictionary *inheritsFromDict = parseJSONFromFile([NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), self.metadata[@"inheritsFrom"]]);
            if (inheritsFromDict) {
                [MinecraftResourceUtils processVersion:self.metadata inheritsFrom:inheritsFromDict];
                self.metadata = inheritsFromDict;
            }
        }
        [MinecraftResourceUtils tweakVersionJson:self.metadata];
        success();
    };

    if (!version) {
        // This is likely local version, check if json exists and has inheritsFrom
        NSMutableDictionary *json = parseJSONFromFile(path);
        if (json[@"NSErrorObject"]) {
            [self finishDownloadWithErrorString:[json[@"NSErrorObject"] localizedDescription]];
            return;
        } else if (json[@"inheritsFrom"]) {
            version = (id)[MinecraftResourceUtils findVersion:json[@"inheritsFrom"] inList:remoteVersionList];
            path = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), json[@"inheritsFrom"]];
        } else {
            completionBlock();
            return;
        }
    }

    versionStr = version[@"id"];
    NSString *url = version[@"url"];
    NSString *sha = url.stringByDeletingLastPathComponent.lastPathComponent;
    NSUInteger size = [version[@"size"] unsignedLongLongValue];

    NSURLSessionDownloadTask *task = [self createDownloadTask:url size:size sha:sha altName:nil toPath:path success:completionBlock];
    [task resume];
}

#pragma mark - Minecraft installation

- (void)downloadAssetMetadataWithSuccess:(void (^)(void))success {
    NSDictionary *assetIndex = self.metadata[@"assetIndex"];
    if (!assetIndex) {
        success();
        return;
    }
    NSString *name = [NSString stringWithFormat:@"assets/indexes/%@.json", assetIndex[@"id"]];
    NSString *path = [@(getenv("GAME_DIR")) stringByAppendingPathComponent:name];
    NSString *url = assetIndex[@"url"];
    NSString *sha = url.stringByDeletingLastPathComponent.lastPathComponent;
    NSUInteger size = [assetIndex[@"size"] unsignedLongLongValue];
    NSURLSessionDownloadTask *task = [self createDownloadTask:url size:size sha:sha altName:name toPath:path success:^{
        self.metadata[@"assetIndexObj"] = parseJSONFromFile(path);
        success();
    }];
    [task resume];
}

- (NSArray *)downloadClientLibraries {
    NSMutableArray *tasks = [NSMutableArray new];
    for (NSDictionary *library in self.metadata[@"libraries"]) {
        NSString *name = library[@"name"];

        NSMutableDictionary *artifact = library[@"downloads"][@"artifact"];
        if (artifact == nil && [name containsString:@":"]) {
            NSLog(@"[MCDL] Unknown artifact object for %@, attempting to generate one", name);
            artifact = [[NSMutableDictionary alloc] init];
            NSString *prefix = library[@"url"] == nil ? @"https://libraries.minecraft.net/" : [library[@"url"] stringByReplacingOccurrencesOfString:@"http://" withString:@"https://"];
            NSArray *libParts = [name componentsSeparatedByString:@":"];
            artifact[@"path"] = [NSString stringWithFormat:@"%1$@/%2$@/%3$@/%2$@-%3$@.jar", [libParts[0] stringByReplacingOccurrencesOfString:@"." withString:@"/"], libParts[1], libParts[2]];
            artifact[@"url"] = [NSString stringWithFormat:@"%@%@", prefix, artifact[@"path"]];
            artifact[@"sha1"] = library[@"checksums"][0];
        }

        NSString *path = [NSString stringWithFormat:@"%s/libraries/%@", getenv("GAME_DIR"), artifact[@"path"]];
        NSString *sha = artifact[@"sha1"];
        NSUInteger size = [artifact[@"size"] unsignedLongLongValue];
        NSString *url = artifact[@"url"];
        if ([library[@"skip"] boolValue]) {
            NSLog(@"[MDCL] Skipped library %@", name);
            continue;
        }

        NSURLSessionDownloadTask *task = [self createDownloadTask:url size:size sha:sha altName:name toPath:path success:nil];
        if (task) {
            [tasks addObject:task];
        } else if (self.progress.cancelled) {
            return nil;
        }
    }
    return tasks;
}

- (NSArray *)downloadClientAssets {
    NSMutableArray *tasks = [NSMutableArray new];
    NSDictionary *assets = self.metadata[@"assetIndexObj"];
    if (!assets) {
        return @[];
    }
    for (NSString *name in assets[@"objects"]) {
        NSDictionary *object = assets[@"objects"][name];
        NSString *hash = object[@"hash"];
        NSString *pathname = [NSString stringWithFormat:@"%@/%@", [hash substringToIndex:2], hash];
        NSUInteger size = [object[@"size"] unsignedLongLongValue];

        NSString *path;
        if ([assets[@"map_to_resources"] boolValue]) {
            path = [NSString stringWithFormat:@"%s/resources/%@", getenv("GAME_DIR"), name];
        } else {
            path = [NSString stringWithFormat:@"%s/assets/objects/%@", getenv("GAME_DIR"), pathname];
        }

        /* Special case for 1.19+
         * Since 1.19-pre1, setting the window icon on macOS invokes ObjC.
         * However, if an IOException occurs, it won't try to set.
         * We skip downloading the icon file to workaround this. */
        if ([name hasSuffix:@"/minecraft.icns"]) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            continue;
        }

        NSString *url = [NSString stringWithFormat:@"https://resources.download.minecraft.net/%@", pathname];
        NSURLSessionDownloadTask *task = [self createDownloadTask:url size:size sha:hash altName:name toPath:path success:nil];
        if (task) {
            [tasks addObject:task];
        } else if (self.progress.cancelled) {
            return nil;
        }
    }
    return tasks;
}

- (void)downloadVersion:(NSDictionary *)version {
    [self prepareForDownload];
    [self downloadVersionMetadata:version success:^{
        [self downloadAssetMetadataWithSuccess:^{
            NSArray *libTasks = [self downloadClientLibraries];
            NSArray *assetTasks = [self downloadClientAssets];
            // Drop the 1 byte we set initially
            self.progress.totalUnitCount--;
            self.textProgress.totalUnitCount--;
            if (self.progress.totalUnitCount == 0) {
                // We have nothing to download, invoke completion observer
                self.progress.totalUnitCount = 1;
                self.progress.completedUnitCount = 1;
                self.textProgress.totalUnitCount = 1;
                self.textProgress.completedUnitCount = 1;
                return;
            }
            [libTasks makeObjectsPerformSelector:@selector(resume)];
            [assetTasks makeObjectsPerformSelector:@selector(resume)];
            [self.metadata removeObjectForKey:@"assetIndexObj"];
        }];
    }];
}

#pragma mark - Modpack installation

- (void)downloadModpackFromAPI:(ModpackAPI *)api detail:(NSDictionary *)modDetail atIndex:(NSUInteger)selectedVersion {
    [self prepareForDownload];

    NSString *url = modDetail[@"versionUrls"][selectedVersion];
    NSUInteger size = [modDetail[@"versionSizes"][selectedVersion] unsignedLongLongValue];
    NSString *sha = modDetail[@"versionHashes"][selectedVersion];
    if (![sha isKindOfClass:NSString.class]) {
        sha = nil;
    }
    NSString *name = [ModpackUtils sanitizeDirectoryName:modDetail[@"title"]];
    NSString *packagePath = [NSTemporaryDirectory() stringByAppendingFormat:@"%@.mrpack", name];

    NSURLSessionDownloadTask *task = [self createDownloadTask:url size:size sha:sha altName:[name stringByAppendingString:@".mrpack"] toPath:packagePath checkAccess:NO success:^{
        NSString *path = [NSString stringWithFormat:@"%s/custom_gamedir/%@", getenv("GAME_DIR"), name];
        [api downloader:self submitDownloadTasksFromPackage:packagePath toPath:path];
    }];
    [task resume];
}

- (void)installModpackFromLocalFile:(NSString *)filePath {
    [self prepareForDownload];
    if (filePath.length == 0 || ![NSFileManager.defaultManager fileExistsAtPath:filePath]) {
        [self finishDownloadWithErrorString:@"Selected .mrpack file could not be found."];
        return;
    }
    ModrinthAPI *api = [ModrinthAPI new];
    [api downloader:self submitDownloadTasksFromPackage:filePath toPath:nil];
}

- (void)enqueueModpackDownloadWithURLs:(NSArray<NSString *> *)urls size:(NSUInteger)size sha:(NSString *)sha altName:(NSString *)altName toPath:(NSString *)path {
    NSString *displayName = altName ?: path.lastPathComponent;
    if (![sha isKindOfClass:NSString.class]) {
        sha = nil;
    }

    // Check if file already exists and is verified (always check SHA1 if provided)
    if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
        BOOL valid = NO;
        if (sha.length > 0) {
            valid = [self checkSHAIgnorePref:sha forFile:path altName:displayName logSuccess:NO];
        } else if (size > 0) {
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
            valid = ([attrs fileSize] == size);
        } else {
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
            valid = ([attrs fileSize] > 0);
        }
        if (valid) {
            return;
        }
    }

    NSMutableArray<NSString *> *validURLs = [NSMutableArray new];
    for (id u in urls) {
        if ([u isKindOfClass:NSString.class] && [(NSString *)u length] > 0) {
            [validURLs addObject:u];
        }
    }
    if (validURLs.count == 0) {
        @synchronized(self) {
            [self.modpackFailedFiles addObject:[NSString stringWithFormat:@"%@ (No download URL)", displayName]];
        }
        return;
    }

    NSUInteger unitSize = size > 0 ? size : 1024;
    NSProgress *itemProgress = [NSProgress progressWithTotalUnitCount:unitSize];
    itemProgress.kind = NSProgressKindFile;

    NSMutableDictionary *item = @{
        @"urls": validURLs,
        @"urlIndex": @(0),
        @"attempt": @(0),
        @"size": @(size),
        @"sha": sha ?: @"",
        @"altName": displayName,
        @"path": path,
        @"progress": itemProgress
    }.mutableCopy;

    @synchronized(self) {
        [self.progressList addObject:itemProgress];
        [self.fileList addObject:displayName];
        [self.progress addChild:itemProgress withPendingUnitCount:unitSize];
        self.progress.totalUnitCount += unitSize;
        self.textProgress.totalUnitCount = self.progress.totalUnitCount;
        [self.modpackQueue addObject:item];
    }
}

- (void)appendModpackFailureSummaryIfNeeded {
    if (self.modpackFailedFiles.count == 0) {
        return;
    }
    NSUInteger maxList = MIN(self.modpackFailedFiles.count, (NSUInteger)10);
    NSArray *preview = [self.modpackFailedFiles subarrayWithRange:NSMakeRange(0, maxList)];
    NSMutableString *listStr = [[preview componentsJoinedByString:@"\n• "] mutableCopy];
    if (self.modpackFailedFiles.count > maxList) {
        [listStr appendFormat:@"\n... (+%lu)", (unsigned long)(self.modpackFailedFiles.count - maxList)];
    }
    NSString *failNotice = [NSString stringWithFormat:localize(@"modpack.import.partial_fail", nil),
                            (unsigned long)self.modpackFailedFiles.count, listStr];
    if (self.completionMessage.length > 0) {
        self.completionMessage = [NSString stringWithFormat:@"%@\n\n%@", self.completionMessage, failNotice];
    } else {
        self.completionMessage = failNotice;
    }
}

- (void)startModpackDownloadQueue {
    BOOL emptyQueue = NO;
    @synchronized(self) {
        if (self.progress.totalUnitCount > 0) {
            self.progress.totalUnitCount--;
        }
        self.textProgress.totalUnitCount = self.progress.totalUnitCount;
        emptyQueue = (self.modpackQueue.count == 0);
        if (emptyQueue) {
            [self appendModpackFailureSummaryIfNeeded];
        }
    }

    if (emptyQueue) {
        self.progress.totalUnitCount = 1;
        self.progress.completedUnitCount = 1;
        self.textProgress.totalUnitCount = 1;
        self.textProgress.completedUnitCount = 1;
        return;
    }

    [self pumpModpackDownloadQueue];
}

- (void)pumpModpackDownloadQueue {
    NSMutableArray<NSMutableDictionary *> *toStart = [NSMutableArray new];
    @synchronized(self) {
        if (self.progress.cancelled) {
            return;
        }
        while (self.modpackActiveDownloads < kModpackMaxConcurrentDownloads &&
               self.modpackQueueIndex < self.modpackQueue.count) {
            NSMutableDictionary *item = self.modpackQueue[self.modpackQueueIndex++];
            self.modpackActiveDownloads++;
            [toStart addObject:item];
        }
    }

    for (NSMutableDictionary *item in toStart) {
        [self startDownloadForModpackItem:item];
    }
}

- (void)completeModpackItem:(NSMutableDictionary *)item failureReason:(NSString *)failureReason {
    NSProgress *itemProgress = item[@"progress"];
    BOOL isLastItem = NO;
    @synchronized(self) {
        if (failureReason.length > 0) {
            [self.modpackFailedFiles addObject:[NSString stringWithFormat:@"%@ (%@)", item[@"altName"], failureReason]];
        }
        if (self.modpackActiveDownloads > 0) {
            self.modpackActiveDownloads--;
        }
        isLastItem = (self.modpackActiveDownloads == 0 && self.modpackQueueIndex >= self.modpackQueue.count);
        if (isLastItem) {
            [self appendModpackFailureSummaryIfNeeded];
        }
    }

    // Mark progress complete AFTER completionMessage is finalized
    itemProgress.completedUnitCount = itemProgress.totalUnitCount;

    if (!isLastItem) {
        [self pumpModpackDownloadQueue];
    }
}

- (void)retryOrFailModpackItem:(NSMutableDictionary *)item reason:(NSString *)reason {
    if (self.progress.cancelled) {
        return;
    }
    NSArray<NSString *> *urls = item[@"urls"];
    NSUInteger urlIndex = [item[@"urlIndex"] unsignedIntegerValue];
    NSUInteger attempt = [item[@"attempt"] unsignedIntegerValue];
    NSProgress *itemProgress = item[@"progress"];
    itemProgress.completedUnitCount = 0;

    if (urlIndex + 1 < urls.count) {
        item[@"urlIndex"] = @(urlIndex + 1);
        NSLog(@"[ModpackDL] Trying fallback URL (%lu/%lu) for %@: %@", (unsigned long)(urlIndex + 2), (unsigned long)urls.count, item[@"altName"], reason);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self startDownloadForModpackItem:item];
        });
    } else if (attempt + 1 < kModpackMaxRetryAttempts) {
        item[@"urlIndex"] = @(0);
        item[@"attempt"] = @(attempt + 1);
        double delay = (attempt + 1) * 1.5;
        NSLog(@"[ModpackDL] Retrying (%lu/%d) %@ in %.1fs: %@", (unsigned long)(attempt + 2), kModpackMaxRetryAttempts, item[@"altName"], delay, reason);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self startDownloadForModpackItem:item];
        });
    } else {
        NSLog(@"[ModpackDL] Failed to download %@ after retries: %@", item[@"altName"], reason);
        [self completeModpackItem:item failureReason:reason];
    }
}

- (void)startDownloadForModpackItem:(NSMutableDictionary *)item {
    if (self.progress.cancelled) {
        return;
    }

    NSArray<NSString *> *urls = item[@"urls"];
    NSUInteger urlIndex = [item[@"urlIndex"] unsignedIntegerValue];
    NSString *urlString = urls[urlIndex];
    NSString *path = item[@"path"];
    NSString *name = item[@"altName"];
    NSString *sha = item[@"sha"];
    NSUInteger expectedSize = [item[@"size"] unsignedLongLongValue];
    NSProgress *itemProgress = item[@"progress"];

    NSURL *nsURL = [self safeURLFromString:urlString];
    if (!nsURL) {
        [self retryOrFailModpackItem:item reason:@"Invalid URL"];
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:nsURL];
    [request setValue:@"Amethyst/iOS" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDownloadTask *task = [self.manager downloadTaskWithRequest:request
    progress:^(NSProgress * _Nonnull downloadProgress) {
        if (downloadProgress.totalUnitCount > 0 && itemProgress.totalUnitCount > 1) {
            int64_t scaled = (int64_t)((double)downloadProgress.completedUnitCount / (double)downloadProgress.totalUnitCount * (double)(itemProgress.totalUnitCount - 1));
            if (scaled >= 0 && scaled < itemProgress.totalUnitCount) {
                itemProgress.completedUnitCount = scaled;
            }
        }
    }
    destination:^NSURL * _Nonnull(NSURL * _Nonnull targetPath, NSURLResponse * _Nonnull response) {
        NSLog(@"[ModpackDL] Downloading %@", name);
        [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return [NSURL fileURLWithPath:path];
    }
    completionHandler:^(NSURLResponse * _Nonnull response, NSURL * _Nullable filePath, NSError * _Nullable error) {
        if (self.progress.cancelled) {
            return;
        }
        NSInteger statusCode = 200;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        if (error != nil) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self retryOrFailModpackItem:item reason:error.localizedDescription];
            return;
        }
        if (statusCode < 200 || statusCode >= 300) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self retryOrFailModpackItem:item reason:[NSString stringWithFormat:@"HTTP %ld", (long)statusCode]];
            return;
        }
        if (sha.length > 0 && ![self checkSHAIgnorePref:sha forFile:path altName:name logSuccess:NO]) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self retryOrFailModpackItem:item reason:@"SHA1 mismatch"];
            return;
        }
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        unsigned long long actualSize = [attrs fileSize];
        if (actualSize == 0 || (sha.length == 0 && expectedSize > 0 && actualSize != expectedSize)) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            [self retryOrFailModpackItem:item reason:@"File size mismatch"];
            return;
        }

        [self completeModpackItem:item failureReason:nil];
    }];

    [task resume];
}

#pragma mark - Utilities

- (void)prepareForDownload {
    // Create a fake progress which is used to update completedUnitCount properly
    // (completedUnitCount does not update unless subprogress completes)
    self.textProgress = [NSProgress new];
    self.textProgress.kind = NSProgressKindFile;
    self.textProgress.fileOperationKind = NSProgressFileOperationKindDownloading;
    self.textProgress.totalUnitCount = -1;

    self.progress = [NSProgress new];
    // Push 1 byte so it won't accidentally finish after downloading assets index
    self.progress.totalUnitCount = 1;
    self.completionTitle = nil;
    self.completionMessage = nil;
    @synchronized(self) {
        [self.fileList removeAllObjects];
        [self.progressList removeAllObjects];
        [self.modpackQueue removeAllObjects];
        [self.modpackFailedFiles removeAllObjects];
        self.modpackActiveDownloads = 0;
        self.modpackQueueIndex = 0;
    }
}

- (void)finishDownloadWithErrorString:(NSString *)error {
    [self.progress cancel];
    [self.manager invalidateSessionCancelingTasks:YES resetSession:YES];
    showDialog(localize(@"Error", nil), error);
    if (self.handleError) {
        self.handleError();
    }
}

- (void)finishDownloadWithError:(NSError *)error file:(NSString *)file {
    NSString *errorStr = [NSString stringWithFormat:localize(@"launcher.mcl.error_download", NULL), file, error.localizedDescription];
    NSLog(@"[MCDL] Error: %@ %@", errorStr, NSThread.callStackSymbols);
    [self finishDownloadWithErrorString:errorStr];
}

// Check if the account has permission to download
- (BOOL)checkAccessWithDialog:(BOOL)show {
    // for now
    BOOL accessible = [BaseAuthenticator.current.authData[@"username"] hasPrefix:@"Demo."] || BaseAuthenticator.current.authData[@"xboxGamertag"] != nil;
    if (!accessible) {
        [self.progress cancel];
        if (show) {
            [self finishDownloadWithErrorString:@"Minecraft can't be legally installed when logged in with a local account. Please switch to an online account to continue."];
        }
    }
    return accessible;
}

// Check SHA of the file
- (BOOL)checkSHAIgnorePref:(NSString *)sha forFile:(NSString *)path altName:(NSString *)altName logSuccess:(BOOL)logSuccess {
    if (![sha isKindOfClass:NSString.class] || sha.length == 0) {
        // When sha = skip, only check for file existence
        BOOL existence = [NSFileManager.defaultManager fileExistsAtPath:path];
        if (existence) {
            NSLog(@"[MCDL] Warning: couldn't find SHA for %@, have to assume it's good.", path);
        }
        return existence;
    }

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data == nil) {
        NSLog(@"[MCDL] SHA1 checker: file doesn't exist: %@", altName ? altName : path.lastPathComponent);
        return NO;
    }

    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *localSHA = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for(int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        [localSHA appendFormat:@"%02x", digest[i]];
    }

    BOOL check = [sha caseInsensitiveCompare:localSHA] == NSOrderedSame;
    if (!check || (getPrefBool(@"general.debug_logging") && logSuccess)) {
        NSLog(@"[MCDL] SHA1 %@ for %@%@",
          (check ? @"passed" : @"failed"), 
          (altName ? altName : path.lastPathComponent),
          (check ? @"" : [NSString stringWithFormat:@" (expected: %@, got: %@)", sha, localSHA]));
    }
    return check;
}

- (BOOL)checkSHA:(NSString *)sha forFile:(NSString *)path altName:(NSString *)altName logSuccess:(BOOL)logSuccess {
    if (getPrefBool(@"general.check_sha")) {
        return [self checkSHAIgnorePref:sha forFile:path altName:altName logSuccess:logSuccess];
    } else {
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            return NO;
        }
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        return [attrs fileSize] > 0;
    }
}

- (BOOL)checkSHA:(NSString *)sha forFile:(NSString *)path altName:(NSString *)altName {
    return [self checkSHA:sha forFile:path altName:altName logSuccess:altName==nil];
}

@end
