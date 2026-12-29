#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>

#import "../../Shared/MenzenApps.h"
#import "../../Shared/MenzenProviders.h"
#import "../../Shared/MenzenService.h"
#import "MenzenAppInfo.h"

// Checked with their ETags, so most checks download nothing.
@interface MenzenAppCatalog : NSObject
@property (nonatomic, copy) void (^changedHandler)(void);
- (void)start;
// Checks now unless it checked in the last few minutes: the settings pane
// shows the games.
- (void)checkIfStale;
// The same for apps just opened or installed, when one that may be a game isn't
// in the list.
- (void)checkIfUnlisted:(NSArray<NSString *> *)bundleIdentifiers;
// Checks every minute for a while, until the app the user is requesting is in
// the list.
- (void)watchForApp:(NSString *)bundleIdentifier;
- (NSString *)iconURLForApp:(NSString *)bundleIdentifier;
- (NSString *)storeURLForApp:(NSString *)bundleIdentifier;
- (BOOL)isGame:(NSString *)bundleIdentifier;
- (NSArray<NSString *> *)installedGames;
- (NSDictionary<NSString *, NSString *> *)providerIcons;
@end
