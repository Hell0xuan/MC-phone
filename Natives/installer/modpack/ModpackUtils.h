#import <Foundation/Foundation.h>
#import "UnzipKit.h"

@interface ModpackUtils : NSObject

+ (void)archive:(UZKArchive *)archive extractDirectory:(NSString *)dir toPath:(NSString *)path error:(NSError **)error;
+ (NSDictionary *)infoForDependencies:(NSDictionary *)dependency;
+ (NSString *)sanitizeDirectoryName:(NSString *)name;
+ (BOOL)isSafeRelativePath:(NSString *)relativePath;

@end
