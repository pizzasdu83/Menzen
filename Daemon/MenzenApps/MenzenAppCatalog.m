#import "MenzenAppCatalog.h"

static NSString *const MenzenCatalogURL = @"https://raw.githubusercontent.com/waruhachi/Menzen/";
static NSString *const MenzenCatalogBranch = @"catalog";
// GitHub's other way to the same files.
static NSString *const MenzenCatalogAPIURL = @"https://api.github.com/repos/waruhachi/Menzen/contents/";
static NSString *const MenzenRevisionURL = @"https://api.github.com/repos/waruhachi/Menzen/commits/catalog";
static NSUInteger const MenzenRevisionLength = 40;
static NSString *const MenzenGamesFile = @"games.json";
static NSTimeInterval const MenzenCheckInterval = 60 * 60;
static NSTimeInterval const MenzenRetryInterval = 30 * 60;
// After menzend starts: let the network come up first.
static NSTimeInterval const MenzenFirstCheckDelay = 20;
// GitHub caches the file for 5 minutes anyway.
static NSTimeInterval const MenzenStaleAge = 10 * 60;
static NSTimeInterval const MenzenFailedAge = 30;
static NSTimeInterval const MenzenUnlistedAge = 15 * 60;
// Longer than GitHub's cache: the branch's links may still answer with the
// list from before a revision, which would undo it.
static NSTimeInterval const MenzenRevisionAge = 10 * 60;
// GitHub allows 60 of these an hour for each IP address.
static NSTimeInterval const MenzenWatchInterval = 60;
static NSUInteger const MenzenWatchChecks = 15;
static NSInteger const MenzenTooManyRequests = 429;
static NSTimeInterval const MenzenRequestTimeout = 30;
static NSTimeInterval const MenzenDownloadTimeout = 5 * 60;

// Before the catalog had a file per kind of app.
static CFStringRef const MenzenOldETagKey = CFSTR("gameCatalogETag");

// Only links to Apple's artwork servers are sent to Discord, whatever the
// list says.
static BOOL MenzenIsIconURL(id value) {
	if (![value isKindOfClass:NSString.class]) return NO;

	NSURL *url = [NSURL URLWithString:value];
	NSString *host = url.host.lowercaseString;

	return [url.scheme isEqualToString:@"https"] && [host hasPrefix:@"is"] && [host hasSuffix:@"-ssl.mzstatic.com"] && [url.path hasPrefix:@"/image/thumb/"];
}

static NSArray<NSString *> *MenzenCatalogFiles(void) {
	return @[MenzenGamesFile, @"audio.json", @"video.json"];
}

static NSString *MenzenCachePath(NSString *file) {
	NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
	return [[caches stringByAppendingPathComponent:@"moe.waru.menzend"] stringByAppendingPathComponent:file];
}

static NSString *MenzenETagKey(NSString *file) {
	return [@"catalogETag." stringByAppendingString:file];
}

// A date in the future means the clock was set back.
static BOOL MenzenIsOlder(NSDate *date, NSTimeInterval age) {
	return !date || fabs(date.timeIntervalSinceNow) > age;
}

// Real time, unlike dispatch_time, which stops while the device sleeps.
static dispatch_time_t MenzenTimeAfter(NSTimeInterval delay) {
	return dispatch_walltime(NULL, (int64_t)(delay * NSEC_PER_SEC));
}

// What the API has as the file's ETag, whichever way the file was downloaded.
static NSString *MenzenBlobETag(NSString *path) {
	NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedAlways error:NULL];
	if (!data) return nil;

	NSString *header = [NSString stringWithFormat:@"blob %lu", (unsigned long)data.length];
	unsigned char digest[CC_SHA1_DIGEST_LENGTH];
	CC_SHA1_CTX context;
	CC_SHA1_Init(&context);
	CC_SHA1_Update(&context, header.UTF8String, (CC_LONG)strlen(header.UTF8String) + 1);
	CC_SHA1_Update(&context, data.bytes, (CC_LONG)data.length);
	CC_SHA1_Final(digest, &context);

	NSMutableString *etag = [NSMutableString stringWithString:@"\""];
	for (NSUInteger i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [etag appendFormat:@"%02x", digest[i]];
	[etag appendString:@"\""];

	return etag;
}

static NSString *MenzenRevision(NSData *data) {
	if (data.length != MenzenRevisionLength) return nil;

	NSString *revision = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
	NSCharacterSet *others = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;

	return revision && [revision rangeOfCharacterFromSet:others].location == NSNotFound ? revision : nil;
}

static NSSet<NSString *> *MenzenInstalledApps(void) {
	NSMutableSet *apps = [NSMutableSet set];

	@autoreleasepool {
		for (LSApplicationProxy *proxy in MenzenWorkspace().allInstalledApplications) {
			NSString *bundleIdentifier = proxy.bundleIdentifier;
			if ([proxy.applicationType isEqualToString:@"User"] && [bundleIdentifier isKindOfClass:NSString.class]) [apps addObject:bundleIdentifier];
		}
	}

	return apps;
}

// iOS 14 gives a daemon 6 MB, and the list parsed whole takes several times
// that, so the file is mapped rather than read, and only the lines of the apps
// asked about are parsed: the catalog writes one app per line
// (.github/scripts/catalog.py).
static NSDictionary<NSString *, NSDictionary *> *MenzenReadCatalog(NSString *path, NSSet<NSString *> *apps) {
	NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedAlways error:NULL];
	if (data.length < 2 || ((const char *)data.bytes)[0] != '{') return nil;

	NSMutableDictionary *entries = [NSMutableDictionary dictionary];
	const char *bytes = data.bytes;
	const char *end = bytes + data.length;

	for (const char *line = bytes; line < end;) {
		const char *lineEnd = memchr(line, '\n', end - line) ?: end;

		@autoreleasepool {
			const char *keyStart = memchr(line, '"', lineEnd - line);
			const char *keyEnd = keyStart ? memchr(keyStart + 1, '"', lineEnd - keyStart - 1) : NULL;
			const char *object = keyEnd ? memchr(keyEnd, '{', lineEnd - keyEnd) : NULL;
			const char *objectEnd = lineEnd;
			while (object && objectEnd > object && objectEnd[-1] != '}') objectEnd--;
			NSString *bundleIdentifier = keyEnd ? [[NSString alloc] initWithBytes:keyStart + 1 length:keyEnd - keyStart - 1 encoding:NSUTF8StringEncoding] : nil;

			if (bundleIdentifier && object && objectEnd > object && [apps containsObject:bundleIdentifier]) {
				NSDictionary *entry = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void *)object length:objectEnd - object freeWhenDone:NO] options:0 error:NULL];

				if ([entry isKindOfClass:NSDictionary.class] && MenzenIsIconURL(entry[@"icon"])) {
					id appStoreId = entry[@"appStoreId"];
					entries[bundleIdentifier] = [appStoreId isKindOfClass:NSNumber.class] ? @{@"icon": entry[@"icon"], @"appStoreId": appStoreId} : @{@"icon": entry[@"icon"]};
				}
			}
		}

		line = lineEnd + 1;
	}

	return entries;
}

@implementation MenzenAppCatalog {
	// Only the installed apps and the supported ones: the lists have
	// thousands.
	NSDictionary<NSString *, NSDictionary *> *_games;
	NSDictionary<NSString *, NSDictionary *> *_apps;
	NSSet<NSString *> *_installed;
	NSUInteger _checkGeneration;
	NSUInteger _readGeneration;
	NSDate *_lastCheck;
	BOOL _checking;
	BOOL _failed;
	// The branch's newest commit, while an app is watched for.
	NSString *_revision;
	NSDate *_revisionDate;
	NSString *_checkedRevision;
	// How many more checks each app gets.
	NSMutableDictionary<NSString *, NSNumber *> *_watched;
	BOOL _watching;
	NSURLSession *_session;
}

static void MenzenApplicationsChanged(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
	MenzenAppCatalog *catalog = (__bridge MenzenAppCatalog *)observer;
	dispatch_async(dispatch_get_main_queue(), ^{
		[catalog read];
	});
}

- (instancetype)init {
	if ((self = [super init])) {
		_games = @{};
		_apps = @{};
		_installed = [NSSet set];
		_watched = [NSMutableDictionary dictionary];

		NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
		// The ETag decides; a cached answer would hide a newer list.
		configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
		configuration.timeoutIntervalForRequest = MenzenRequestTimeout;
		configuration.timeoutIntervalForResource = MenzenDownloadTimeout;
		_session = [NSURLSession sessionWithConfiguration:configuration];
	}

	return self;
}

- (void)start {
	CFPreferencesSetAppValue(MenzenOldETagKey, NULL, MenzenDaemonDomain);
	CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge void *)self, MenzenApplicationsChanged, MenzenApplicationsChangedNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
	[self read];
	[self scheduleCheckAfter:MenzenFirstCheckDelay];
}

- (void)read {
	NSUInteger generation = ++_readGeneration;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSSet *installed = MenzenInstalledApps();
		// The supported apps too, for the pane's list of the ones that
		// aren't installed.
		NSMutableSet *wanted = [installed mutableCopy];
		for (NSDictionary *provider in MenzenProviders()) [wanted addObject:provider[MenzenProviderBundleIdentifierKey]];

		NSDictionary *games = @{};
		NSMutableDictionary *apps = [NSMutableDictionary dictionary];

		for (NSString *file in MenzenCatalogFiles()) {
			NSDictionary *entries = MenzenReadCatalog(MenzenCachePath(file), wanted) ?: @{};
			if ([file isEqualToString:MenzenGamesFile]) games = entries;
			[apps addEntriesFromDictionary:entries];
		}

		dispatch_async(dispatch_get_main_queue(), ^{
			if (generation != self->_readGeneration) return;

			NSMutableSet *added = [installed mutableCopy];
			[added minusSet:self->_installed];

			self->_installed = installed;
			self->_games = games;
			self->_apps = apps;
			[self->_watched removeObjectsForKeys:apps.allKeys];

			if (self.changedHandler) self.changedHandler();
			[self checkIfUnlisted:added.allObjects];
		});
	});
}

- (void)scheduleCheckAfter:(NSTimeInterval)delay {
	NSUInteger generation = ++_checkGeneration;
	dispatch_after(MenzenTimeAfter(delay), dispatch_get_main_queue(), ^{
		if (generation == self->_checkGeneration) [self check];
	});
}

- (void)checkIfStale {
	if (MenzenIsOlder(_lastCheck, _failed ? MenzenFailedAge : MenzenStaleAge)) [self check];
}

- (void)checkIfUnlisted:(NSArray<NSString *> *)bundleIdentifiers {
	// Without a last check, the first one is about to run.
	if (!_lastCheck || !MenzenIsOlder(_lastCheck, MenzenUnlistedAge)) return;

	for (NSString *bundleIdentifier in bundleIdentifiers) {
		if (![_installed containsObject:bundleIdentifier] || _apps[bundleIdentifier] || !MenzenMayBeGameApp(bundleIdentifier)) continue;

		[self check];
		return;
	}
}

- (void)watchForApp:(NSString *)bundleIdentifier {
	if (![_installed containsObject:bundleIdentifier] || _apps[bundleIdentifier]) return;

	_watched[bundleIdentifier] = @(MenzenWatchChecks);
	if (_watching) return;

	_watching = YES;
	[self scheduleWatch];
}

- (void)scheduleWatch {
	dispatch_after(MenzenTimeAfter(MenzenWatchInterval), dispatch_get_main_queue(), ^{
		[self checkWatched];
	});
}

- (void)checkWatched {
	if (!_watched.count) {
		_watching = NO;
		return;
	}

	for (NSString *bundleIdentifier in _watched.allKeys) {
		NSUInteger left = _watched[bundleIdentifier].unsignedIntegerValue - 1;
		_watched[bundleIdentifier] = left ? @(left) : nil;
	}

	// Only the games can be requested from Settings, and the other lists would
	// hold them up.
	[self checkRevisionOf:@[MenzenGamesFile] completion:^{
		[self scheduleWatch];
	}];
}

- (void)checkRevisionOf:(NSArray<NSString *> *)files completion:(dispatch_block_t)completion {
	[self fetchRevision:^(NSString *revision) {
		if (revision) {
			self->_revision = revision;
			self->_revisionDate = NSDate.date;
		}

		if (revision && [revision isEqualToString:self->_checkedRevision]) {
			self->_lastCheck = NSDate.date;
			[self scheduleCheckAfter:MenzenCheckInterval];
		} else {
			[self checkFiles:files];
		}

		if (completion) completion();
	}];
}

- (void)fetchRevision:(void (^)(NSString *revision))completion {
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:MenzenRevisionURL]];
	[request setValue:@"application/vnd.github.sha" forHTTPHeaderField:@"Accept"];

	[[_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
		NSString *revision = http.statusCode == 200 ? MenzenRevision(data) : nil;

		dispatch_async(dispatch_get_main_queue(), ^{
			completion(revision);
		});
	}] resume];
}

- (void)check {
	if (MenzenIsOlder(_revisionDate, MenzenRevisionAge)) [self checkFiles:MenzenCatalogFiles()];
	else [self checkRevisionOf:MenzenCatalogFiles() completion:nil];
}

- (void)checkFiles:(NSArray<NSString *> *)files {
	if (_checking) return;

	_checking = YES;
	_checkGeneration++;
	_lastCheck = NSDate.date;
	NSString *revision = MenzenIsOlder(_revisionDate, MenzenRevisionAge) ? nil : _revision;
	dispatch_group_t group = dispatch_group_create();
	__block BOOL changed = NO;
	__block BOOL failed = NO;

	for (NSString *file in files) {
		dispatch_group_enter(group);
		[self download:file from:revision ?: MenzenCatalogBranch completion:^(BOOL saved, BOOL current) {
			changed |= saved;
			failed |= !current;
			dispatch_group_leave(group);
		}];
	}

	dispatch_group_notify(group, dispatch_get_main_queue(), ^{
		self->_checking = NO;
		self->_failed = failed;
		if (revision && !failed) self->_checkedRevision = revision;

		if (changed) [self read];
		[self scheduleCheckAfter:failed ? MenzenRetryInterval : MenzenCheckInterval];
	});
}

- (void)download:(NSString *)file from:(NSString *)revision completion:(void (^)(BOOL saved, BOOL current))completion {
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@%@/%@", MenzenCatalogURL, revision, file]]];
	NSString *etag = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)MenzenETagKey(file), MenzenDaemonDomain));
	// Without a copy on disk, a 304 would leave nothing to read.
	if ([etag isKindOfClass:NSString.class] && [NSFileManager.defaultManager fileExistsAtPath:MenzenCachePath(file)]) [request setValue:etag forHTTPHeaderField:@"If-None-Match"];

	[self download:file with:request completion:^(NSInteger status, BOOL saved, NSString *newETag) {
		// GitHub can answer this whenever the file isn't in its cache, which a
		// new list never is.
		if (status == MenzenTooManyRequests) {
			[self downloadFromAPI:file from:revision completion:completion];
			return;
		}

		if (saved) [self setETag:newETag forFile:file];
		completion(saved, saved || status == 304);
	}];
}

- (void)downloadFromAPI:(NSString *)file from:(NSString *)revision completion:(void (^)(BOOL saved, BOOL current))completion {
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@%@?ref=%@", MenzenCatalogAPIURL, file, revision]]];
	[request setValue:@"application/vnd.github.raw+json" forHTTPHeaderField:@"Accept"];
	[request setValue:MenzenBlobETag(MenzenCachePath(file)) forHTTPHeaderField:@"If-None-Match"];

	[self download:file with:request completion:^(NSInteger status, BOOL saved, NSString *newETag) {
		// The other server has its own.
		if (saved) [self setETag:nil forFile:file];
		completion(saved, saved || status == 304);
	}];
}

// Downloaded to a file, which is all MenzenReadCatalog needs, rather than into
// memory.
- (void)download:(NSString *)file with:(NSURLRequest *)request completion:(void (^)(NSInteger status, BOOL saved, NSString *newETag))completion {
	NSString *path = MenzenCachePath(file);

	[[_session downloadTaskWithRequest:request completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
		NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
		BOOL saved = NO;

		if (http.statusCode == 200 && location && MenzenReadCatalog(location.path, [NSSet set])) {
			[NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
			[NSFileManager.defaultManager removeItemAtPath:path error:nil];
			saved = [NSFileManager.defaultManager moveItemAtPath:location.path toPath:path error:nil];
		}

		dispatch_async(dispatch_get_main_queue(), ^{
			completion(http.statusCode, saved, http.allHeaderFields[@"ETag"]);
		});
	}] resume];
}

- (void)setETag:(NSString *)etag forFile:(NSString *)file {
	CFPreferencesSetAppValue((__bridge CFStringRef)MenzenETagKey(file), (__bridge CFStringRef)etag, MenzenDaemonDomain);
	CFPreferencesAppSynchronize(MenzenDaemonDomain);
}

- (NSString *)iconURLForApp:(NSString *)bundleIdentifier {
	return _apps[bundleIdentifier][@"icon"];
}

- (NSString *)storeURLForApp:(NSString *)bundleIdentifier {
	NSNumber *appStoreId = _apps[bundleIdentifier][@"appStoreId"];
	return appStoreId ? [NSString stringWithFormat:@"https://apps.apple.com/app/id%@", appStoreId] : nil;
}

- (BOOL)isGame:(NSString *)bundleIdentifier {
	return _games[bundleIdentifier] != nil || MenzenIsGameApp(bundleIdentifier);
}

- (NSArray<NSString *> *)installedGames {
	NSMutableArray *games = [NSMutableArray array];

	@autoreleasepool {
		for (NSString *bundleIdentifier in _installed) {
			if ([self isGame:bundleIdentifier]) [games addObject:bundleIdentifier];
		}
	}

	return games;
}

- (NSDictionary<NSString *, NSString *> *)providerIcons {
	NSMutableDictionary *icons = [NSMutableDictionary dictionary];

	for (NSDictionary *provider in MenzenProviders()) {
		NSString *bundleIdentifier = provider[MenzenProviderBundleIdentifierKey];
		icons[bundleIdentifier] = _apps[bundleIdentifier][@"icon"];
	}

	return icons;
}

@end
