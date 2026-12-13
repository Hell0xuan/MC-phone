#import "MinecraftResourceDownloadTask.h"
#import "ModrinthAPI.h"
#import "PLProfiles.h"
#import "utils.h"

@implementation ModrinthAPI

- (instancetype)init {
    return [super initWithURL:@"https://api.modrinth.com/v2"];
}

- (NSMutableArray *)searchModWithFilters:(NSDictionary<NSString *, NSString *> *)searchFilters previousPageResult:(NSMutableArray *)modrinthSearchResult {
    int limit = 50;

    NSMutableString *facetString = [NSMutableString new];
    [facetString appendString:@"["];
    [facetString appendFormat:@"[\"project_type:%@\"]", searchFilters[@"isModpack"].boolValue ? @"modpack" : @"mod"];
    if (searchFilters[@"mcVersion"].length > 0) {
        [facetString appendFormat:@",[\"versions:%@\"]", searchFilters[@"mcVersion"]];
    }
    [facetString appendString:@"]"];

    NSDictionary *params = @{
        @"facets": facetString,
        @"query": [searchFilters[@"name"] stringByReplacingOccurrencesOfString:@" " withString:@"+"],
        @"limit": @(limit),
        @"index": @"relevance",
        @"offset": @(modrinthSearchResult.count)
    };
    NSDictionary *response = [self getEndpoint:@"search" params:params];
    if (!response) {
        return nil;
    }

    NSMutableArray *result = modrinthSearchResult ?: [NSMutableArray new];
    for (NSDictionary *hit in response[@"hits"]) {
        BOOL isModpack = [hit[@"project_type"] isEqualToString:@"modpack"];
        [result addObject:@{
            @"apiSource": @(1), // Constant MODRINTH
            @"isModpack": @(isModpack),
            @"id": hit[@"project_id"],
            @"title": hit[@"title"],
            @"description": hit[@"description"],
            @"imageUrl": hit[@"icon_url"] ?: @""
        }.mutableCopy];
    }
    self.reachedLastPage = result.count >= [response[@"total_hits"] unsignedLongValue];
    return result;
}

- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    NSArray *response = [self getEndpoint:[NSString stringWithFormat:@"project/%@/version", item[@"id"]] params:nil];
    if (!response) {
        return;
    }
    NSArray<NSString *> *names = [response valueForKey:@"name"];
    NSMutableArray<NSString *> *mcNames = [NSMutableArray new];
    NSMutableArray<NSString *> *urls = [NSMutableArray new];
    NSMutableArray<NSString *> *hashes = [NSMutableArray new];
    NSMutableArray<NSString *> *sizes = [NSMutableArray new];
    [response enumerateObjectsUsingBlock:
  ^(NSDictionary *version, NSUInteger i, BOOL *stop) {
        NSArray *files = version[@"files"];
        NSDictionary *file = [files firstObject];
        for (NSDictionary *candidate in files) {
            if ([candidate[@"primary"] boolValue]) {
                file = candidate;
                break;
            }
        }
        mcNames[i] = [version[@"game_versions"] firstObject] ?: @"";
        sizes[i] = file[@"size"] ?: @(0);
        urls[i] = file[@"url"] ?: @"";
        NSDictionary *hashesMap = file[@"hashes"];
        hashes[i] = hashesMap[@"sha1"] ?: [NSNull null];
    }];
    item[@"versionNames"] = names;
    item[@"mcVersionNames"] = mcNames;
    item[@"versionSizes"] = sizes;
    item[@"versionUrls"] = urls;
    item[@"versionHashes"] = hashes;
    item[@"versionDetailsLoaded"] = @(YES);
}

- (void)downloader:(MinecraftResourceDownloadTask *)downloader submitDownloadTasksFromPackage:(NSString *)packagePath toPath:(NSString *)destPath {
    NSError *error = nil;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:packagePath error:&error];
    if (!archive || error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to open modpack package: %@", error.localizedDescription ?: @"Invalid archive"]];
        return;
    }

    error = nil;
    NSData *indexData = [archive extractDataFromFile:@"modrinth.index.json" error:&error];
    if (!indexData || error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to read modrinth.index.json: %@", error.localizedDescription ?: @"File not found in .mrpack"]];
        return;
    }

    error = nil;
    NSDictionary *indexDict = [NSJSONSerialization JSONObjectWithData:indexData options:kNilOptions error:&error];
    if (![indexDict isKindOfClass:NSDictionary.class] || error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to parse modrinth.index.json: %@", error.localizedDescription ?: @"Invalid JSON"]];
        return;
    }

    NSString *packName = [indexDict[@"name"] isKindOfClass:NSString.class]
        ? [indexDict[@"name"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        : nil;
    if (packName.length == 0) {
        packName = packagePath.lastPathComponent.stringByDeletingPathExtension;
    }
    if (packName.length == 0) {
        packName = @"Imported Modpack";
    }

    if (destPath.length == 0) {
        NSString *dirName = [ModpackUtils sanitizeDirectoryName:packName];
        destPath = [NSString stringWithFormat:@"%s/custom_gamedir/%@", getenv("GAME_DIR"), dirName];
    }

    error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:destPath withIntermediateDirectories:YES attributes:nil error:&error]) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to create modpack directory: %@", error.localizedDescription]];
        return;
    }

    // Extract overrides and client-overrides first
    error = nil;
    [ModpackUtils archive:archive extractDirectory:@"overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to extract overrides from modpack package: %@", error.localizedDescription]];
        return;
    }

    error = nil;
    [ModpackUtils archive:archive extractDirectory:@"client-overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Failed to extract client-overrides from modpack package: %@", error.localizedDescription]];
        return;
    }

    // Extract icon if bundled in archive, otherwise fallback to temporary icon from online search
    NSData *iconData = [archive extractDataFromFile:@"icon.png" error:nil];
    NSString *tmpIconPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
    if (!iconData && [NSFileManager.defaultManager fileExistsAtPath:tmpIconPath]) {
        iconData = [NSData dataWithContentsOfFile:tmpIconPath];
    }
    [NSFileManager.defaultManager removeItemAtPath:tmpIconPath error:nil];

    // Queue all client-compatible files from modrinth.index.json
    NSArray *files = [indexDict[@"files"] isKindOfClass:NSArray.class] ? indexDict[@"files"] : @[];
    for (NSDictionary *indexFile in files) {
        if (![indexFile isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSDictionary *env = indexFile[@"env"];
        if ([env isKindOfClass:NSDictionary.class] && [env[@"client"] isEqualToString:@"unsupported"]) {
            NSLog(@"[ModpackDL] Skipping server-only file: %@", indexFile[@"path"]);
            continue;
        }

        NSString *relPath = indexFile[@"path"];
        if (![ModpackUtils isSafeRelativePath:relPath]) {
            NSLog(@"[ModpackDL] Skipping unsafe path in modrinth.index.json: %@", relPath);
            continue;
        }

        NSArray<NSString *> *downloads = [indexFile[@"downloads"] isKindOfClass:NSArray.class] ? indexFile[@"downloads"] : @[];
        NSDictionary *hashes = [indexFile[@"hashes"] isKindOfClass:NSDictionary.class] ? indexFile[@"hashes"] : nil;
        NSString *sha = [hashes[@"sha1"] isKindOfClass:NSString.class] ? hashes[@"sha1"] : nil;
        NSString *path = [destPath stringByAppendingPathComponent:relPath];
        NSUInteger size = [indexFile[@"fileSize"] unsignedLongLongValue];

        [downloader enqueueModpackDownloadWithURLs:downloads size:size sha:sha altName:relPath toPath:path];
    }

    // Delete temporary package cache only if it resides in NSTemporaryDirectory
    NSString *tmpDir = [NSTemporaryDirectory() stringByStandardizingPath];
    NSString *stdPkgPath = [packagePath stringByStandardizingPath];
    if ([stdPkgPath hasPrefix:tmpDir]) {
        [NSFileManager.defaultManager removeItemAtPath:packagePath error:nil];
    }

    // Download dependency client json (Fabric/Quilt) or prepare loader notice (Forge/NeoForge)
    NSDictionary<NSString *, NSString *> *depInfo = [ModpackUtils infoForDependencies:indexDict[@"dependencies"]];
    NSString *versionId = depInfo[@"id"] ?: @"latest-release";
    if (depInfo[@"json"]) {
        NSString *jsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), versionId];
        [downloader enqueueModpackDownloadWithURLs:@[depInfo[@"json"]]
                                              size:0
                                               sha:nil
                                           altName:[versionId stringByAppendingString:@".json"]
                                            toPath:jsonPath];
    }

    downloader.completionTitle = localize(@"modpack.import.success.title", nil);
    NSString *loaderName = depInfo[@"loader"];
    if ([loaderName isEqualToString:@"Forge"] || [loaderName isEqualToString:@"NeoForge"]) {
        NSString *loaderJsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), versionId];
        if (![NSFileManager.defaultManager fileExistsAtPath:loaderJsonPath]) {
            downloader.completionMessage = [NSString stringWithFormat:localize(@"modpack.import.loader_notice", nil),
                                            packName, loaderName, depInfo[@"loaderVersion"] ?: versionId];
        } else {
            downloader.completionMessage = [NSString stringWithFormat:localize(@"modpack.import.success.message", nil), packName];
        }
    } else {
        downloader.completionMessage = [NSString stringWithFormat:localize(@"modpack.import.success.message", nil), packName];
    }

    // Create or update profile
    NSMutableDictionary *profile = @{
        @"gameDir": [NSString stringWithFormat:@"./custom_gamedir/%@", destPath.lastPathComponent],
        @"name": packName,
        @"lastVersionId": versionId
    }.mutableCopy;
    if (iconData.length > 0) {
        profile[@"icon"] = [NSString stringWithFormat:@"data:image/png;base64,%@",
                            [iconData base64EncodedStringWithOptions:0]];
    }
    PLProfiles.current.profiles[packName] = profile;
    PLProfiles.current.selectedProfileName = packName;

    // Start bounded concurrent download queue
    [downloader startModpackDownloadQueue];
}

@end
