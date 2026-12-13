#import "SceneDelegate.h"
#import "installer/modpack/ModpackAPI.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

extern UIWindow *mainWindow;

@interface SceneDelegate ()

@end

@implementation SceneDelegate

- (void)handleIncomingURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts delay:(NSTimeInterval)delay {
    for (UIOpenURLContext *context in URLContexts) {
        NSURL *url = context.URL;
        if (!url.isFileURL) {
            continue;
        }
        NSString *ext = url.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"mrpack"]) {
            continue;
        }
        BOOL accessed = [url startAccessingSecurityScopedResource];
        NSString *tempFilename = [NSString stringWithFormat:@"%@_%@", NSUUID.UUID.UUIDString, url.lastPathComponent ?: @"import.mrpack"];
        NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:tempFilename];
        NSError *error = nil;
        [NSFileManager.defaultManager removeItemAtPath:tempPath error:nil];
        BOOL copied = [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:tempPath] error:&error];
        if (accessed) {
            [url stopAccessingSecurityScopedResource];
        }
        if (!copied) {
            showDialog(localize(@"Error", nil), error.localizedDescription ?: @"Failed to read .mrpack file.");
            return;
        }
        if (delay > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [ModpackAPI installModpackFromLocalFile:tempPath];
            });
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [ModpackAPI installModpackFromLocalFile:tempPath];
            });
        }
        break;
    }
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.frame = windowScene.coordinateSpace.bounds;
    mainWindow = self.window;
    launchInitialViewController(self.window);
    [self.window makeKeyAndVisible];

    if (connectionOptions.URLContexts.count > 0) {
        [self handleIncomingURLContexts:connectionOptions.URLContexts delay:0.8];
    }
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    [self handleIncomingURLContexts:URLContexts delay:0];
}


- (void)sceneDidDisconnect:(UIScene *)scene {
    // Called as the scene is being released by the system.
    // This occurs shortly after the scene enters the background, or when its session is discarded.
    // Release any resources associated with this scene that can be re-created the next time the scene connects.
    // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
}


- (void)sceneDidBecomeActive:(UIScene *)scene {
    // Called when the scene has moved from an inactive state to an active state.
    // Use this method to restart any tasks that were paused (or not yet started) when the scene was inactive.
}


- (void)sceneWillResignActive:(UIScene *)scene {
    // Called when the scene will move from an inactive state to an active state.
    // This may occur due to temporary interruptions (ex. an incoming phone call).
}


- (void)sceneWillEnterForeground:(UIScene *)scene {
    // Called as the scene transitions from the background to the foreground.
    // Use this method to undo the changes made in the background.
}


- (void)sceneDidEnterBackground:(UIScene *)scene {
    // Called as the scene transitions from the foreground to the background.
    // Use this method to save data, release shared resources, and store enough scene-specific state information
    // to restore the scene back to its current state.
    CallbackBridge_pauseGameIfNeed();
}

@end
