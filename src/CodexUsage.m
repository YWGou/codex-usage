#import <Cocoa/Cocoa.h>

@interface UsageSnapshot : NSObject
@property double primaryRemaining;
@property double secondaryRemaining;
@property NSTimeInterval primaryReset;
@property NSTimeInterval secondaryReset;
@property double primaryWindowMinutes;
@property double secondaryWindowMinutes;
@property NSTimeInterval observedAt;
@property NSTimeInterval fileModifiedAt;
@property NSInteger rowIndex;
@property NSString *limitId;
@property BOOL hasPrimary;
@property BOOL hasSecondary;
@end
@implementation UsageSnapshot @end

@interface UsageReader : NSObject
@property UsageSnapshot *cachedServerSnapshot;
@property NSTimeInterval lastServerAttempt;
- (UsageSnapshot *)latest;
@end

@implementation UsageReader
- (UsageSnapshot *)latest {
    UsageSnapshot *headerSnapshot = [self latestFromCodexResponseHeaders];
    if (headerSnapshot) return headerSnapshot;

    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - self.lastServerAttempt > 30) {
        self.lastServerAttempt = now;
        UsageSnapshot *serverSnapshot = [self latestFromCodexAppServer];
        if (serverSnapshot) self.cachedServerSnapshot = serverSnapshot;
    }
    if (self.cachedServerSnapshot && now - self.cachedServerSnapshot.observedAt < 180) {
        return self.cachedServerSnapshot;
    }

    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *roots = @[
        [home stringByAppendingPathComponent:@".codex/sessions"],
        [home stringByAppendingPathComponent:@".codex/archived_sessions"]
    ];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *files = NSMutableArray.array;

    for (NSString *root in roots) {
        NSDirectoryEnumerator *items = [fm enumeratorAtURL:[NSURL fileURLWithPath:root]
                                includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                              errorHandler:nil];
        for (NSURL *url in items) {
            if (![url.pathExtension isEqualToString:@"jsonl"]) continue;
            NSDate *date = nil;
            [url getResourceValue:&date forKey:NSURLContentModificationDateKey error:nil];
            [files addObject:@{@"url": url, @"date": date ?: NSDate.distantPast}];
        }
    }

    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"date"] compare:a[@"date"]];
    }];

    NSMutableArray<UsageSnapshot *> *all = NSMutableArray.array;
    NSUInteger count = MIN((NSUInteger)80, files.count);
    for (NSUInteger i = 0; i < count; i++) {
        [all addObjectsFromArray:[self snapshotsFromURL:files[i][@"url"]]];
    }

    NSPredicate *codexPredicate = [NSPredicate predicateWithBlock:^BOOL(UsageSnapshot *snapshot, NSDictionary *bindings) {
        return [snapshot.limitId isEqualToString:@"codex"];
    }];
    NSArray<UsageSnapshot *> *official = [all filteredArrayUsingPredicate:codexPredicate];
    NSArray<UsageSnapshot *> *pool = official.count ? official : all;
    if (!pool.count) return nil;

    NSTimeInterval newestFile = [[pool valueForKeyPath:@"@max.fileModifiedAt"] doubleValue];
    NSPredicate *newestFilePredicate = [NSPredicate predicateWithBlock:^BOOL(UsageSnapshot *snapshot, NSDictionary *bindings) {
        return fabs(snapshot.fileModifiedAt - newestFile) < 0.001;
    }];
    NSArray<UsageSnapshot *> *sameFile = [pool filteredArrayUsingPredicate:newestFilePredicate];

    NSTimeInterval newestEvent = [[sameFile valueForKeyPath:@"@max.observedAt"] doubleValue];
    NSPredicate *newestEventPredicate = [NSPredicate predicateWithBlock:^BOOL(UsageSnapshot *snapshot, NSDictionary *bindings) {
        return fabs(snapshot.observedAt - newestEvent) < 0.001;
    }];
    NSArray<UsageSnapshot *> *sameEvent = [sameFile filteredArrayUsingPredicate:newestEventPredicate];

    UsageSnapshot *best = nil;
    for (UsageSnapshot *snapshot in sameEvent) {
        if (!best || snapshot.rowIndex < best.rowIndex) {
            best = snapshot;
        }
    }
    return best;
}

- (UsageSnapshot *)latestFromCodexResponseHeaders {
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *databases = @[
        [home stringByAppendingPathComponent:@".codex/logs_2.sqlite"],
        [home stringByAppendingPathComponent:@".codex/sqlite/logs_2.sqlite"]
    ];

    for (NSString *database in databases) {
        if (![NSFileManager.defaultManager fileExistsAtPath:database]) continue;
        NSString *query = @"select feedback_log_body from logs where feedback_log_body like '%x-codex-primary-used-percent%' order by id desc limit 1;";
        NSString *body = [self runExecutable:@"/usr/bin/sqlite3" arguments:@[@"-readonly", database, query] timeout:2.0];
        UsageSnapshot *snapshot = [self snapshotFromResponseHeaderText:body];
        if (snapshot) return snapshot;
    }
    return nil;
}

- (NSString *)runExecutable:(NSString *)path arguments:(NSArray<NSString *> *)arguments timeout:(NSTimeInterval)timeout {
    if (![NSFileManager.defaultManager isExecutableFileAtPath:path]) return nil;

    NSPipe *output = NSPipe.pipe;
    NSPipe *error = NSPipe.pipe;
    NSTask *task = NSTask.new;
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = arguments;
    task.standardOutput = output;
    task.standardError = error;

    @try {
        [task launch];
    } @catch (NSException *exception) {
        return nil;
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (task.isRunning && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    if (task.isRunning) {
        [task terminate];
        return nil;
    }
    if (task.terminationStatus != 0) return nil;

    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (UsageSnapshot *)snapshotFromResponseHeaderText:(NSString *)text {
    if (!text.length) return nil;

    NSNumber *primaryUsed = [self numberForHeader:@"x-codex-primary-used-percent" inText:text];
    NSNumber *secondaryUsed = [self numberForHeader:@"x-codex-secondary-used-percent" inText:text];
    if (!primaryUsed && !secondaryUsed) return nil;

    UsageSnapshot *snapshot = UsageSnapshot.new;
    snapshot.observedAt = NSDate.date.timeIntervalSince1970;
    snapshot.fileModifiedAt = snapshot.observedAt;
    snapshot.rowIndex = 0;
    snapshot.limitId = [self stringForHeader:@"x-codex-active-limit" inText:text];

    if (primaryUsed) {
        snapshot.hasPrimary = YES;
        snapshot.primaryRemaining = MAX(0, MIN(100, 100 - primaryUsed.doubleValue));
        snapshot.primaryReset = [self numberForHeader:@"x-codex-primary-reset-at" inText:text].doubleValue;
        snapshot.primaryWindowMinutes = [self numberForHeader:@"x-codex-primary-window-minutes" inText:text].doubleValue;
    }
    if (secondaryUsed) {
        snapshot.hasSecondary = YES;
        snapshot.secondaryRemaining = MAX(0, MIN(100, 100 - secondaryUsed.doubleValue));
        snapshot.secondaryReset = [self numberForHeader:@"x-codex-secondary-reset-at" inText:text].doubleValue;
        snapshot.secondaryWindowMinutes = [self numberForHeader:@"x-codex-secondary-window-minutes" inText:text].doubleValue;
        if (snapshot.secondaryWindowMinutes <= 0) snapshot.hasSecondary = NO;
    }
    return snapshot;
}

- (NSNumber *)numberForHeader:(NSString *)header inText:(NSString *)text {
    NSString *value = [self stringForHeader:header inText:text];
    return value.length ? @(value.doubleValue) : nil;
}

- (NSString *)stringForHeader:(NSString *)header inText:(NSString *)text {
    NSString *pattern = [NSString stringWithFormat:@"\"%@\"[[:space:]]*:[[:space:]]*\"([^\"]+)\"", [NSRegularExpression escapedPatternForString:header]];
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!match || match.numberOfRanges < 2) return nil;
    return [text substringWithRange:[match rangeAtIndex:1]];
}

- (UsageSnapshot *)latestFromCodexAppServer {
    NSArray<NSString *> *candidates = @[
        @"/Applications/Codex.app/Contents/Resources/codex",
        @"/opt/homebrew/bin/codex",
        @"/usr/local/bin/codex"
    ];

    NSString *codex = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) {
            codex = path;
            break;
        }
    }
    if (!codex) return nil;

    NSPipe *input = NSPipe.pipe;
    NSPipe *output = NSPipe.pipe;
    NSPipe *error = NSPipe.pipe;
    NSTask *task = NSTask.new;
    task.executableURL = [NSURL fileURLWithPath:codex];
    task.arguments = @[@"app-server", @"--stdio"];
    task.standardInput = input;
    task.standardOutput = output;
    task.standardError = error;

    @try {
        [task launch];
    } @catch (NSException *exception) {
        return nil;
    }

    NSString *request = @"{\"id\":1,\"method\":\"account/rateLimits/read\"}\n";
    NSData *requestData = [request dataUsingEncoding:NSUTF8StringEncoding];
    [input.fileHandleForWriting writeData:requestData];
    [input.fileHandleForWriting closeFile];

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4.0];
    while (task.isRunning && deadline.timeIntervalSinceNow > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    if (task.isRunning) {
        [task terminate];
        return nil;
    }
    if (task.terminationStatus != 0) return nil;

    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!lineData.length) continue;
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        NSDictionary *result = root[@"result"];
        if (![result isKindOfClass:NSDictionary.class]) continue;

        NSDictionary *limits = result[@"rateLimits"];
        if (![limits isKindOfClass:NSDictionary.class]) continue;
        UsageSnapshot *snapshot = [self snapshotFromAppServerRateLimits:limits];
        if (snapshot) return snapshot;
    }
    return nil;
}

- (UsageSnapshot *)snapshotFromAppServerRateLimits:(NSDictionary *)limits {
    NSDictionary *primary = limits[@"primary"];
    NSDictionary *secondary = limits[@"secondary"];
    if (![primary isKindOfClass:NSDictionary.class] && ![secondary isKindOfClass:NSDictionary.class]) return nil;

    UsageSnapshot *snapshot = UsageSnapshot.new;
    snapshot.observedAt = NSDate.date.timeIntervalSince1970;
    snapshot.fileModifiedAt = snapshot.observedAt;
    snapshot.rowIndex = 0;
    snapshot.limitId = limits[@"limitId"];

    if ([primary isKindOfClass:NSDictionary.class]) {
        snapshot.hasPrimary = YES;
        snapshot.primaryRemaining = MAX(0, MIN(100, 100 - [primary[@"usedPercent"] doubleValue]));
        snapshot.primaryReset = [primary[@"resetsAt"] doubleValue];
        snapshot.primaryWindowMinutes = [primary[@"windowMinutes"] doubleValue];
    }
    if ([secondary isKindOfClass:NSDictionary.class]) {
        snapshot.hasSecondary = YES;
        snapshot.secondaryRemaining = MAX(0, MIN(100, 100 - [secondary[@"usedPercent"] doubleValue]));
        snapshot.secondaryReset = [secondary[@"resetsAt"] doubleValue];
        snapshot.secondaryWindowMinutes = [secondary[@"windowMinutes"] doubleValue];
        if (snapshot.secondaryWindowMinutes <= 0) snapshot.hasSecondary = NO;
    }
    return snapshot;
}

- (NSArray<UsageSnapshot *> *)snapshotsFromURL:(NSURL *)url {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (!handle) return @[];

    unsigned long long size = [handle seekToEndOfFile];
    unsigned long long readSize = MIN(size, 512ULL * 1024ULL);
    [handle seekToFileOffset:size - readSize];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSDate *modified = nil;
    [url getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
    NSMutableArray<UsageSnapshot *> *snapshots = NSMutableArray.array;
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSInteger row = 0;
    for (NSString *line in lines) {
        row++;
        if ([line rangeOfString:@"\"type\":\"token_count\""].location == NSNotFound) continue;
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        NSDictionary *limits = root[@"payload"][@"rate_limits"];
        if (![limits isKindOfClass:NSDictionary.class]) continue;

        NSDictionary *primary = limits[@"primary"];
        NSDictionary *secondary = limits[@"secondary"];
        if (![primary isKindOfClass:NSDictionary.class] && ![secondary isKindOfClass:NSDictionary.class]) continue;

        UsageSnapshot *snapshot = UsageSnapshot.new;
        if ([primary isKindOfClass:NSDictionary.class]) {
            snapshot.hasPrimary = YES;
            snapshot.primaryRemaining = MAX(0, MIN(100, 100 - [primary[@"used_percent"] doubleValue]));
            snapshot.primaryReset = [primary[@"resets_at"] doubleValue];
            snapshot.primaryWindowMinutes = [primary[@"window_minutes"] doubleValue];
        }
        if ([secondary isKindOfClass:NSDictionary.class]) {
            snapshot.hasSecondary = YES;
            snapshot.secondaryRemaining = MAX(0, MIN(100, 100 - [secondary[@"used_percent"] doubleValue]));
            snapshot.secondaryReset = [secondary[@"resets_at"] doubleValue];
            snapshot.secondaryWindowMinutes = [secondary[@"window_minutes"] doubleValue];
            if (snapshot.secondaryWindowMinutes <= 0) snapshot.hasSecondary = NO;
        }

        NSISO8601DateFormatter *formatter = NSISO8601DateFormatter.new;
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        snapshot.observedAt = [[formatter dateFromString:root[@"timestamp"]] timeIntervalSince1970];
        snapshot.fileModifiedAt = (modified ?: NSDate.distantPast).timeIntervalSince1970;
        snapshot.rowIndex = row;
        snapshot.limitId = limits[@"limit_id"];
        [snapshots addObject:snapshot];
    }
    return snapshots;
}
@end

@interface UsageView : NSView
@property UsageReader *reader;
@property UsageSnapshot *snapshot;
@property NSTimer *timer;
@property BOOL refreshInFlight;
@end

@implementation UsageView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _reader = UsageReader.new;
        self.wantsLayer = YES;
        [self refresh];
        _timer = [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    }
    return self;
}

- (BOOL)mouseDownCanMoveWindow { return YES; }
- (BOOL)isFlipped { return YES; }

- (void)rightMouseDown:(NSEvent *)event {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Codex Usage"];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit Codex Usage" action:@selector(terminate:) keyEquivalent:@""];
    quit.target = NSApp;
    [menu addItem:quit];
    [NSMenu popUpContextMenu:menu withEvent:event forView:self];
}

- (void)refresh {
    if (self.refreshInFlight) return;
    self.refreshInFlight = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        UsageSnapshot *snapshot = [self.reader latest];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.snapshot = snapshot;
            self.refreshInFlight = NO;
            [self setNeedsDisplay:YES];
        });
    });
}

- (NSColor *)colorForRemaining:(double)value {
    if (value > 50) return [NSColor colorWithCalibratedRed:.36 green:.94 blue:.69 alpha:1];
    if (value > 20) return [NSColor colorWithCalibratedRed:1 green:.72 blue:.30 alpha:1];
    return [NSColor colorWithCalibratedRed:1 green:.39 blue:.39 alpha:1];
}

- (NSString *)countdown:(NSTimeInterval)reset {
    NSInteger seconds = MAX(0, (NSInteger)(reset - NSDate.date.timeIntervalSince1970));
    NSInteger days = seconds / 86400;
    NSInteger hours = (seconds % 86400) / 3600;
    NSInteger minutes = (seconds % 3600) / 60;
    if (days > 0) return [NSString stringWithFormat:@"%ldd %ldh until reset", days, hours];
    if (hours > 0) return [NSString stringWithFormat:@"%ldh %ldm until reset", hours, minutes];
    return [NSString stringWithFormat:@"%ldm until reset", MAX(1, minutes)];
}

- (NSString *)compactCountdown:(NSTimeInterval)reset {
    NSInteger seconds = MAX(0, (NSInteger)(reset - NSDate.date.timeIntervalSince1970));
    NSInteger days = seconds / 86400;
    NSInteger hours = (seconds % 86400) / 3600;
    NSInteger minutes = (seconds % 3600) / 60;
    if (days > 0) return [NSString stringWithFormat:@"%ldd %ldh left", days, hours];
    if (hours > 0) return [NSString stringWithFormat:@"%ldh %ldm left", hours, minutes];
    return [NSString stringWithFormat:@"%ldm left", MAX(1, minutes)];
}

- (double)resetRemainingPercent:(NSTimeInterval)reset window:(NSTimeInterval)window {
    if (reset <= 0 || window <= 0) return -1;
    NSTimeInterval remaining = reset - NSDate.date.timeIntervalSince1970;
    return MAX(0, MIN(100, remaining / window * 100.0));
}

- (NSString *)titleForWindowMinutes:(double)minutes fallback:(NSString *)fallback {
    if (minutes == 300) return @"5-hour limit";
    if (minutes == 10080) return @"Weekly limit";
    return fallback;
}

- (void)drawLabel:(NSString *)text at:(NSPoint)point font:(NSFont *)font color:(NSColor *)color {
    [text drawAtPoint:point withAttributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color}];
}

- (void)drawMeterAtY:(CGFloat)y title:(NSString *)title remaining:(double)remaining reset:(NSTimeInterval)reset available:(BOOL)available windowMinutes:(double)windowMinutes {
    [self drawLabel:title at:NSMakePoint(12, y) font:[NSFont systemFontOfSize:11 weight:NSFontWeightSemibold] color:[NSColor.blackColor colorWithAlphaComponent:.68]];
    NSString *value = available ? [NSString stringWithFormat:@"%.0f%%", remaining] : @"--";
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightBold],
        NSForegroundColorAttributeName: NSColor.blackColor
    };
    NSSize valueSize = [value sizeWithAttributes:attrs];
    [value drawAtPoint:NSMakePoint(self.bounds.size.width - 12 - valueSize.width, y - 4) withAttributes:attrs];

    CGFloat barY = y + 26;
    CGFloat width = self.bounds.size.width - 24;
    [[NSColor.separatorColor colorWithAlphaComponent:.42] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, barY, width, 5) xRadius:2.5 yRadius:2.5] fill];
    if (available) {
        [[self colorForRemaining:remaining] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, barY, width * remaining / 100.0, 5) xRadius:2.5 yRadius:2.5] fill];
    }

    NSFont *resetFont = [NSFont systemFontOfSize:10 weight:NSFontWeightMedium];
    NSColor *resetColor = [NSColor.blackColor colorWithAlphaComponent:.50];
    NSTimeInterval resetWindow = windowMinutes * 60;
    NSString *resetText = available ? (resetWindow > 0 ? [self compactCountdown:reset] : [self countdown:reset]) : @"Waiting for Codex data";
    [self drawLabel:resetText at:NSMakePoint(12, barY + 10) font:resetFont color:resetColor];

    double resetPercent = available ? [self resetRemainingPercent:reset window:resetWindow] : -1;
    if (resetPercent >= 0 && windowMinutes == 10080) {
        NSString *resetPercentText = [NSString stringWithFormat:@"%.0f%%/7d", resetPercent];
        NSDictionary *resetPercentAttrs = @{
            NSFontAttributeName: resetFont,
            NSForegroundColorAttributeName: resetColor
        };
        NSSize resetPercentSize = [resetPercentText sizeWithAttributes:resetPercentAttrs];
        [resetPercentText drawAtPoint:NSMakePoint(self.bounds.size.width - 12 - resetPercentSize.width, barY + 10) withAttributes:resetPercentAttrs];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    BOOL fresh = self.snapshot && (NSDate.date.timeIntervalSince1970 - self.snapshot.observedAt < 120);
    NSColor *pulse = fresh ? NSColor.systemGreenColor : NSColor.systemOrangeColor;
    [pulse setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(12, 11, 6, 6)] fill];
    NSString *status = fresh ? @"CODEX ENERGY · LIVE" : @"CODEX ENERGY · RECENT";
    [self drawLabel:status at:NSMakePoint(25, 8) font:[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightBold] color:[NSColor.blackColor colorWithAlphaComponent:.62]];
    CGFloat y = 33;
    if (self.snapshot.hasPrimary) {
        [self drawMeterAtY:y title:[self titleForWindowMinutes:self.snapshot.primaryWindowMinutes fallback:@"Primary limit"] remaining:self.snapshot.primaryRemaining reset:self.snapshot.primaryReset available:YES windowMinutes:self.snapshot.primaryWindowMinutes];
        y += 60;
    }
    if (self.snapshot.hasSecondary) {
        [self drawMeterAtY:y title:[self titleForWindowMinutes:self.snapshot.secondaryWindowMinutes fallback:@"Secondary limit"] remaining:self.snapshot.secondaryRemaining reset:self.snapshot.secondaryReset available:YES windowMinutes:self.snapshot.secondaryWindowMinutes];
    }
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property NSPanel *panel;
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

    NSSize size = NSMakeSize(178, 92);
    self.panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered
                                                defer:NO];

    NSVisualEffectView *materialView = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    materialView.material = NSVisualEffectMaterialPopover;
    materialView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    materialView.state = NSVisualEffectStateActive;
    materialView.wantsLayer = YES;
    materialView.layer.cornerRadius = 16;
    materialView.layer.masksToBounds = YES;

    UsageView *usageView = [[UsageView alloc] initWithFrame:materialView.bounds];
    usageView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [materialView addSubview:usageView];

    self.panel.contentView = materialView;
    self.panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.level = NSFloatingWindowLevel;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    self.panel.movableByWindowBackground = YES;
    self.panel.hasShadow = NO;

    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"panelFrame"];
    if (saved.length) {
        NSPoint origin = NSRectFromString(saved).origin;
        [self.panel setFrame:NSMakeRect(origin.x, origin.y, size.width, size.height) display:YES];
    } else if (NSScreen.mainScreen) {
        NSRect visible = NSScreen.mainScreen.visibleFrame;
        [self.panel setFrameOrigin:NSMakePoint(NSMaxX(visible) - size.width - 24, NSMinY(visible) + 110)];
    }

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(windowMoved:) name:NSWindowDidMoveNotification object:self.panel];
    [self.panel orderFrontRegardless];
}

- (void)windowMoved:(NSNotification *)notification {
    [NSUserDefaults.standardUserDefaults setObject:NSStringFromRect(self.panel.frame) forKey:@"panelFrame"];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        AppDelegate *delegate = AppDelegate.new;
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
