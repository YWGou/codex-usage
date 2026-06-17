#import <Cocoa/Cocoa.h>

@interface UsageSnapshot : NSObject
@property double primaryRemaining;
@property double secondaryRemaining;
@property NSTimeInterval primaryReset;
@property NSTimeInterval secondaryReset;
@property NSTimeInterval observedAt;
@property BOOL hasPrimary;
@property BOOL hasSecondary;
@end
@implementation UsageSnapshot @end

@interface UsageReader : NSObject
- (UsageSnapshot *)latest;
@end

@implementation UsageReader
- (UsageSnapshot *)latest {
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

    UsageSnapshot *best = nil;
    NSUInteger count = MIN((NSUInteger)80, files.count);
    for (NSUInteger i = 0; i < count; i++) {
        UsageSnapshot *snapshot = [self snapshotFromURL:files[i][@"url"]];
        if (!snapshot) continue;
        if (!best || snapshot.observedAt > best.observedAt) {
            best = snapshot;
        }
    }
    return best;
}

- (UsageSnapshot *)snapshotFromURL:(NSURL *)url {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (!handle) return nil;

    unsigned long long size = [handle seekToEndOfFile];
    unsigned long long readSize = MIN(size, 512ULL * 1024ULL);
    [handle seekToFileOffset:size - readSize];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    for (NSString *line in lines.reverseObjectEnumerator) {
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
        }
        if ([secondary isKindOfClass:NSDictionary.class]) {
            snapshot.hasSecondary = YES;
            snapshot.secondaryRemaining = MAX(0, MIN(100, 100 - [secondary[@"used_percent"] doubleValue]));
            snapshot.secondaryReset = [secondary[@"resets_at"] doubleValue];
        }

        NSISO8601DateFormatter *formatter = NSISO8601DateFormatter.new;
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        snapshot.observedAt = [[formatter dateFromString:root[@"timestamp"]] timeIntervalSince1970];
        return snapshot;
    }
    return nil;
}
@end

@interface UsageView : NSView
@property UsageReader *reader;
@property UsageSnapshot *snapshot;
@property NSTimer *timer;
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
    self.snapshot = [self.reader latest];
    [self setNeedsDisplay:YES];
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

- (void)drawLabel:(NSString *)text at:(NSPoint)point font:(NSFont *)font color:(NSColor *)color {
    [text drawAtPoint:point withAttributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color}];
}

- (void)drawMeterAtY:(CGFloat)y title:(NSString *)title remaining:(double)remaining reset:(NSTimeInterval)reset available:(BOOL)available {
    [self drawLabel:title at:NSMakePoint(12, y) font:[NSFont systemFontOfSize:11 weight:NSFontWeightSemibold] color:[NSColor.blackColor colorWithAlphaComponent:.68]];
    NSString *value = available ? [NSString stringWithFormat:@"%.0f%%", remaining] : @"--";
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightBold],
        NSForegroundColorAttributeName: NSColor.blackColor
    };
    NSSize valueSize = [value sizeWithAttributes:attrs];
    [value drawAtPoint:NSMakePoint(self.bounds.size.width - 12 - valueSize.width, y - 4) withAttributes:attrs];

    CGFloat barY = y + 27;
    CGFloat width = self.bounds.size.width - 24;
    [[NSColor.separatorColor colorWithAlphaComponent:.42] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, barY, width, 5) xRadius:2.5 yRadius:2.5] fill];
    if (available) {
        [[self colorForRemaining:remaining] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, barY, width * remaining / 100.0, 5) xRadius:2.5 yRadius:2.5] fill];
    }

    NSString *resetText = available ? [self countdown:reset] : @"Waiting for Codex data";
    [self drawLabel:resetText at:NSMakePoint(12, barY + 10) font:[NSFont systemFontOfSize:10 weight:NSFontWeightMedium] color:[NSColor.blackColor colorWithAlphaComponent:.50]];
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    BOOL fresh = self.snapshot && (NSDate.date.timeIntervalSince1970 - self.snapshot.observedAt < 120);
    NSColor *pulse = fresh ? NSColor.systemGreenColor : NSColor.systemOrangeColor;
    [pulse setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(12, 11, 6, 6)] fill];
    NSString *status = fresh ? @"CODEX ENERGY · LIVE" : @"CODEX ENERGY · RECENT";
    [self drawLabel:status at:NSMakePoint(25, 8) font:[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightBold] color:[NSColor.blackColor colorWithAlphaComponent:.62]];
    [self drawMeterAtY:34 title:@"5-hour limit" remaining:self.snapshot.primaryRemaining reset:self.snapshot.primaryReset available:self.snapshot.hasPrimary];
    [self drawMeterAtY:94 title:@"Weekly limit" remaining:self.snapshot.secondaryRemaining reset:self.snapshot.secondaryReset available:self.snapshot.hasSecondary];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property NSPanel *panel;
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

    NSSize size = NSMakeSize(190, 160);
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
