#import "installer/FabricUtils.h"
#import "ModpackUtils.h"

@implementation ModpackUtils

+ (BOOL)isSafeRelativePath:(NSString *)relativePath {
    if (![relativePath isKindOfClass:NSString.class] || relativePath.length == 0) {
        return NO;
    }
    if ([relativePath hasPrefix:@"/"] || [relativePath hasPrefix:@"\\"]) {
        return NO;
    }
    NSString *normalized = [relativePath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    for (NSString *component in [normalized pathComponents]) {
        if ([component isEqualToString:@".."]) {
            return NO;
        }
    }
    return YES;
}

+ (NSString *)sanitizeDirectoryName:(NSString *)name {
    if (![name isKindOfClass:NSString.class]) {
        return @"mrpack";
    }
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSCharacterSet *invalidChars = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t"];
    NSArray *parts = [trimmed componentsSeparatedByCharactersInSet:invalidChars];
    NSString *cleaned = [[parts componentsJoinedByString:@"_"] stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    while ([cleaned hasPrefix:@"."]) {
        cleaned = [cleaned substringFromIndex:1];
    }
    return cleaned.length > 0 ? cleaned : @"mrpack";
}

+ (void)archive:(UZKArchive *)archive extractDirectory:(NSString *)dir toPath:(NSString *)path error:(NSError *__autoreleasing*)error {
    NSString *prefix = [dir hasSuffix:@"/"] ? dir : [dir stringByAppendingString:@"/"];
    __block NSError *extractError = nil;
    [archive performOnFilesInArchive:^(UZKFileInfo *fileInfo, BOOL *stop) {
        if (![fileInfo.filename hasPrefix:prefix] ||
            fileInfo.filename.length <= prefix.length) {
            return;
        }
        NSString *fileName = [fileInfo.filename substringFromIndex:prefix.length];
        if (![self isSafeRelativePath:fileName]) {
            NSLog(@"[ModpackDL] Skipping unsafe archive path: %@", fileInfo.filename);
            return;
        }
        NSString *destItemPath = [path stringByAppendingPathComponent:fileName];
        NSString *destDirPath = fileInfo.isDirectory ? destItemPath : destItemPath.stringByDeletingLastPathComponent;
        BOOL createdDir = [NSFileManager.defaultManager createDirectoryAtPath:destDirPath
            withIntermediateDirectories:YES
            attributes:nil error:&extractError];
        if (!createdDir) {
            *stop = YES;
            return;
        } else if (fileInfo.isDirectory) {
            return;
        }

        NSData *data = [archive extractData:fileInfo error:&extractError];
        if (!data) {
            *stop = YES;
            return;
        }
        BOOL written = [data writeToFile:destItemPath options:NSDataWritingAtomic error:&extractError];
        if (!written) {
            *stop = YES;
            return;
        }
        NSLog(@"[ModpackDL] Extracted %@", fileInfo.filename);
    } error:error];
    if (extractError && error && !*error) {
        *error = extractError;
    }
}

+ (NSDictionary *)infoForDependencies:(NSDictionary *)dependency {
    NSMutableDictionary *info = [NSMutableDictionary new];
    if (![dependency isKindOfClass:NSDictionary.class]) {
        return info;
    }
    NSString *minecraftVersion = dependency[@"minecraft"];
    if (dependency[@"forge"]) {
        info[@"id"] = [NSString stringWithFormat:@"%@-forge-%@", minecraftVersion, dependency[@"forge"]];
        info[@"loader"] = @"Forge";
        info[@"loaderVersion"] = [NSString stringWithFormat:@"%@-%@", minecraftVersion, dependency[@"forge"]];
    } else if (dependency[@"neoforge"]) {
        info[@"id"] = [NSString stringWithFormat:@"neoforge-%@", dependency[@"neoforge"]];
        info[@"loader"] = @"NeoForge";
        info[@"loaderVersion"] = dependency[@"neoforge"];
    } else if (dependency[@"fabric-loader"]) {
        info[@"id"] = [NSString stringWithFormat:@"fabric-loader-%@-%@", dependency[@"fabric-loader"], minecraftVersion];
        info[@"json"] = [NSString stringWithFormat:FabricUtils.endpoints[@"Fabric"][@"json"], minecraftVersion, dependency[@"fabric-loader"]];
        info[@"loader"] = @"Fabric";
        info[@"loaderVersion"] = dependency[@"fabric-loader"];
    } else if (dependency[@"quilt-loader"]) {
        info[@"id"] = [NSString stringWithFormat:@"quilt-loader-%@-%@", dependency[@"quilt-loader"], minecraftVersion];
        info[@"json"] = [NSString stringWithFormat:FabricUtils.endpoints[@"Quilt"][@"json"], minecraftVersion, dependency[@"quilt-loader"]];
        info[@"loader"] = @"Quilt";
        info[@"loaderVersion"] = dependency[@"quilt-loader"];
    } else if (minecraftVersion.length > 0) {
        info[@"id"] = minecraftVersion;
    }
    return info;
}

@end
