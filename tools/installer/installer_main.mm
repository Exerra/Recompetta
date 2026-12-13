/* installer_main.mm - Native Apple Silicon macOS GUI installer for Recompetta.
 *
 * Contains ZERO copyrighted game code or assets. Takes the user's own Bayonetta
 * (Steam, App ID 460790) installation, runs the bundled clean recompiler +
 * shader/icon pipeline locally using Apple's Command Line Tools, links against
 * the bundled clean libbayo_runtime.a + libSDL3.0.dylib, and writes a complete,
 * self-contained Recompetta.app either straight into /Applications or into a
 * custom folder the user can drag into /Applications.
 */
#import <Cocoa/Cocoa.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static NSString *find_python3(void) {
    NSArray<NSString *> *cands = @[
        @"/usr/bin/python3",
        @"/opt/homebrew/bin/python3",
        @"/usr/local/bin/python3",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in cands) {
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return @"/usr/bin/python3";
}

static BOOL check_clt_installed(void) {
    /* Verify both clang and a valid macOS SDK are available (xcode-select -p
     * alone can exist while stub clang still prompts for installation). */
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
    t.arguments = @[@"-sdk", @"macosx", @"--show-sdk-path"];
    NSPipe *pipe = [NSPipe pipe];
    t.standardOutput = pipe;
    t.standardError = [NSPipe pipe];
    NSError *err = nil;
    if (![t launchAndReturnError:&err]) return NO;
    [t waitUntilExit];
    if (t.terminationStatus != 0) return NO;
    NSData *d = [[pipe fileHandleForReading] readDataToEndOfFile];
    NSString *sdk = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
                     stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (sdk.length == 0) return NO;
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:sdk isDirectory:&isDir] || !isDir) return NO;

    NSTask *tc = [[NSTask alloc] init];
    tc.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
    tc.arguments = @[@"-sdk", @"macosx", @"--find", @"clang"];
    tc.standardOutput = [NSPipe pipe];
    tc.standardError = [NSPipe pipe];
    if (![tc launchAndReturnError:&err]) return NO;
    [tc waitUntilExit];
    return tc.terminationStatus == 0;
}

static BOOL is_valid_game_dir(NSString *dir, NSString **outReason) {
    if (!dir || dir.length == 0) {
        if (outReason) *outReason = @"Select the folder containing Bayonetta.exe and data/.";
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *exe = [dir stringByAppendingPathComponent:@"Bayonetta.exe"];
    if (![fm isReadableFileAtPath:exe]) {
        if (outReason) *outReason = @"Bayonetta.exe not found in this folder.";
        return NO;
    }
    NSString *cpk = [[dir stringByAppendingPathComponent:@"data"] stringByAppendingPathComponent:@"data13.cpk"];
    if (![fm isReadableFileAtPath:cpk]) {
        if (outReason) *outReason = @"Found Bayonetta.exe, but data/data13.cpk is missing.";
        return NO;
    }
    if (outReason) *outReason = @"Valid Bayonetta game folder detected (Bayonetta.exe + data/).";
    return YES;
}

static NSString *autodetect_game_dir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    /* 1. Existing self-contained Recompetta.app installs (makes upgrading 1-click
     *    even if the user deleted their original GameFile download!) */
    [candidates addObject:@"/Applications/Recompetta.app/Contents/Resources/GameFile"];
    [candidates addObject:[home stringByAppendingPathComponent:@"Applications/Recompetta.app/Contents/Resources/GameFile"]];

    /* 2. Previously remembered game_dir.txt */
    NSString *cfg = [home stringByAppendingPathComponent:@"Library/Application Support/Bayonetta/game_dir.txt"];
    NSString *saved = [NSString stringWithContentsOfFile:cfg encoding:NSUTF8StringEncoding error:nil];
    if (saved) {
        saved = [saved stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (saved.length > 0) [candidates addObject:saved];
    }

    /* 3. Next to the Installer.app (e.g., GameFile beside it) */
    NSString *bundleParent = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    if (bundleParent) {
        [candidates addObject:[bundleParent stringByAppendingPathComponent:@"GameFile"]];
        [candidates addObject:[bundleParent stringByAppendingPathComponent:@"Bayonetta"]];
    }

    /* 4. Common user folders & Wine/CrossOver/Whisky/Steam paths */
    [candidates addObject:[home stringByAppendingPathComponent:@"Desktop/GameFile"]];
    [candidates addObject:[home stringByAppendingPathComponent:@"Downloads/GameFile"]];
    [candidates addObject:[home stringByAppendingPathComponent:@"Library/Application Support/Steam/steamapps/common/Bayonetta"]];

    /* Scan CrossOver & Whisky bottles */
    NSArray<NSString *> *bottleRoots = @[
        [home stringByAppendingPathComponent:@"Library/Application Support/CrossOver/Bottles"],
        [home stringByAppendingPathComponent:@"Library/Containers/com.isaacmarovitz.Whisky/Bottles"],
    ];
    for (NSString *root in bottleRoots) {
        NSArray<NSString *> *bottles = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *b in bottles) {
            NSString *p = [[root stringByAppendingPathComponent:b]
                           stringByAppendingPathComponent:@"drive_c/Program Files (x86)/Steam/steamapps/common/Bayonetta"];
            [candidates addObject:p];
        }
    }

    for (NSString *c in candidates) {
        if (is_valid_game_dir(c, nil)) return c;
    }
    return nil;
}

static BOOL path_is_inside_app(NSString *child, NSString *appPath) {
    if (!child || !appPath || child.length == 0 || appPath.length == 0) return NO;
    NSString *c = [child stringByStandardizingPath];
    NSString *p = [appPath stringByStandardizingPath];
    if ([c isEqualToString:p]) return YES;
    NSString *prefix = [p hasSuffix:@"/"] ? p : [p stringByAppendingString:@"/"];
    return [c hasPrefix:prefix];
}

/* Custom drop-enabled content view so users can drag GameFile directly onto the window */
@interface DropContentView : NSView
@property (nonatomic, copy) void (^onDropPath)(NSString *path);
@end

@implementation DropContentView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard *pb = [sender draggingPasteboard];
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count > 0 && self.onDropPath) {
        self.onDropPath(urls.firstObject.path);
        return YES;
    }
    return NO;
}
@end

@interface InstallerAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;

@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;

@property (nonatomic, strong) NSView *cltBanner;
@property (nonatomic, strong) NSTextField *cltLabel;
@property (nonatomic, strong) NSButton *cltInstallBtn;

@property (nonatomic, strong) NSTextField *sec1Label;
@property (nonatomic, strong) NSTextField *gameDirField;
@property (nonatomic, strong) NSTextField *gameDirStatus;
@property (nonatomic, strong) NSButton *chooseGameBtn;

@property (nonatomic, strong) NSTextField *sec2Label;
@property (nonatomic, strong) NSButton *destAppsRadio;
@property (nonatomic, strong) NSButton *destCustomRadio;
@property (nonatomic, strong) NSTextField *destCustomField;
@property (nonatomic, strong) NSButton *chooseDestBtn;
@property (nonatomic, strong) NSButton *bundleGameCheck;
@property (nonatomic, strong) NSTextField *bundleGameHint;

@property (nonatomic, strong) NSBox *dividerBox;

@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSTextField *progressLabel;
@property (nonatomic, strong) NSButton *detailsToggleBtn;
@property (nonatomic, strong) NSScrollView *logScrollView;
@property (nonatomic, strong) NSTextView *logTextView;

@property (nonatomic, strong) NSButton *primaryBtn;
@property (nonatomic, strong) NSButton *revealBtn;
@property (nonatomic, strong) NSButton *launchBtn;

@property (nonatomic, copy) NSString *selectedGameDir;
@property (nonatomic, copy) NSString *customDestFolder;
@property (nonatomic, copy) NSString *builtAppPath;
@property (nonatomic, assign) BOOL cltReady;
@property (nonatomic, assign) BOOL isBuilding;
@property (nonatomic, assign) BOOL detailsVisible;
@property (nonatomic, strong) NSTask *buildTask;
@property (nonatomic, strong) NSTimer *cltPollTimer;
@end

@implementation InstallerAppDelegate

- (NSTextField *)makeLabel:(NSString *)text font:(NSFont *)font color:(NSColor *)color wrap:(BOOL)wrap {
    NSTextField *lbl = [[NSTextField alloc] initWithFrame:NSZeroRect];
    lbl.stringValue = text;
    lbl.font = font;
    lbl.textColor = color;
    lbl.bezeled = NO;
    lbl.drawsBackground = NO;
    lbl.editable = NO;
    lbl.selectable = NO;
    if (wrap) {
        lbl.usesSingleLineMode = NO;
        lbl.lineBreakMode = NSLineBreakByWordWrapping;
        lbl.maximumNumberOfLines = 3;
    } else {
        lbl.usesSingleLineMode = YES;
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    return lbl;
}

- (void)relayoutAnimated:(BOOL)animate {
    const CGFloat W = 580.0;
    const CGFloat pad = 24.0;
    const CGFloat innerW = W - pad * 2.0;

    /* Compute required content height top-to-bottom so nothing can EVER overlap. */
    CGFloat contentH = 0.0;
    contentH += 22.0; /* top margin */
    contentH += 56.0; /* header (icon + title + 2-line subtitle) */
    contentH += 18.0; /* gap after header */
    if (!self.cltReady) {
        contentH += 44.0 + 16.0; /* CLT warning banner + gap */
    }
    contentH += 18.0 + 6.0 + 26.0 + 5.0 + 16.0; /* Section 1: title, field/btn, status */
    contentH += 20.0; /* gap */
    contentH += 18.0 + 8.0 + 20.0 + 6.0 + 20.0 + 8.0 + 26.0; /* Section 2: title, 2 radios, custom path row */
    contentH += 14.0 + 20.0 + 4.0 + 16.0; /* self-contained checkbox + hint */
    contentH += 18.0; /* divider gap */
    contentH += 1.0 + 16.0; /* horizontal separator + gap */
    contentH += 16.0 + 8.0 + 18.0; /* Section 3: progress bar + status/log toggle row */
    if (self.detailsVisible) {
        contentH += 10.0 + 168.0; /* expanded log scroll view */
    }
    contentH += 18.0 + 32.0 + 20.0; /* gap + bottom action buttons + bottom margin */

    /* Resize window keeping its top edge anchored */
    NSRect winFrame = self.window.frame;
    NSRect targetContent = NSMakeRect(0, 0, W, contentH);
    NSRect targetWin = [self.window frameRectForContentRect:targetContent];
    if (winFrame.size.width > 0 && winFrame.size.height > 0) {
        targetWin.origin.x = winFrame.origin.x;
        targetWin.origin.y = NSMaxY(winFrame) - targetWin.size.height;
    }
    [self.window setFrame:targetWin display:YES animate:animate];

    /* Place every view strictly top-down (macOS y=0 is bottom) */
    CGFloat y = contentH;

    /* Header */
    y -= 22.0;
    self.iconView.frame = NSMakeRect(pad, y - 56.0, 56.0, 56.0);
    self.titleLabel.frame = NSMakeRect(pad + 70.0, y - 24.0, innerW - 70.0, 24.0);
    self.subtitleLabel.frame = NSMakeRect(pad + 70.0, y - 58.0, innerW - 70.0, 32.0);
    y -= 56.0 + 18.0;

    /* Optional CLT banner */
    self.cltBanner.hidden = self.cltReady;
    if (!self.cltReady) {
        self.cltBanner.frame = NSMakeRect(pad, y - 44.0, innerW, 44.0);
        self.cltLabel.frame = NSMakeRect(14.0, 12.0, innerW - 166.0, 20.0);
        self.cltInstallBtn.frame = NSMakeRect(innerW - 144.0, 8.0, 132.0, 28.0);
        y -= 44.0 + 16.0;
    }

    /* Section 1: Game Files */
    self.sec1Label.frame = NSMakeRect(pad, y - 18.0, innerW, 18.0);
    y -= 18.0 + 6.0;

    const CGFloat browseW = 132.0;
    self.gameDirField.frame = NSMakeRect(pad, y - 25.0, innerW - browseW - 10.0, 24.0);
    self.chooseGameBtn.frame = NSMakeRect(pad + innerW - browseW, y - 27.0, browseW, 28.0);
    y -= 26.0 + 5.0;

    self.gameDirStatus.frame = NSMakeRect(pad, y - 16.0, innerW, 16.0);
    y -= 16.0 + 20.0;

    /* Section 2: Install Destination */
    self.sec2Label.frame = NSMakeRect(pad, y - 18.0, innerW, 18.0);
    y -= 18.0 + 8.0;

    self.destAppsRadio.frame = NSMakeRect(pad + 2.0, y - 20.0, innerW - 2.0, 20.0);
    y -= 20.0 + 6.0;

    self.destCustomRadio.frame = NSMakeRect(pad + 2.0, y - 20.0, innerW - 2.0, 20.0);
    y -= 20.0 + 8.0;

    const CGFloat chooseW = 104.0;
    self.destCustomField.frame = NSMakeRect(pad + 22.0, y - 25.0, innerW - 22.0 - chooseW - 10.0, 24.0);
    self.chooseDestBtn.frame = NSMakeRect(pad + innerW - chooseW, y - 27.0, chooseW, 28.0);
    y -= 26.0 + 14.0;

    self.bundleGameCheck.frame = NSMakeRect(pad + 2.0, y - 20.0, innerW - 2.0, 20.0);
    y -= 20.0 + 4.0;

    self.bundleGameHint.frame = NSMakeRect(pad + 22.0, y - 16.0, innerW - 22.0, 16.0);
    y -= 16.0 + 18.0;

    /* Divider */
    self.dividerBox.frame = NSMakeRect(pad, y - 1.0, innerW, 1.0);
    y -= 1.0 + 16.0;

    /* Section 3: Progress */
    self.progressBar.frame = NSMakeRect(pad, y - 16.0, innerW, 16.0);
    y -= 16.0 + 8.0;

    const CGFloat logBtnW = 96.0;
    self.progressLabel.frame = NSMakeRect(pad, y - 18.0, innerW - logBtnW - 8.0, 18.0);
    self.detailsToggleBtn.frame = NSMakeRect(pad + innerW - logBtnW, y - 20.0, logBtnW, 22.0);
    y -= 18.0;

    /* Optional Log Drawer */
    self.logScrollView.hidden = !self.detailsVisible;
    if (self.detailsVisible) {
        y -= 10.0;
        self.logScrollView.frame = NSMakeRect(pad, y - 168.0, innerW, 168.0);
        y -= 168.0;
    }

    /* Bottom Action Bar */
    y -= 18.0;
    const CGFloat primaryW = 216.0;
    const CGFloat revealW = 142.0;
    self.primaryBtn.frame = NSMakeRect(pad + innerW - primaryW, y - 32.0, primaryW, 32.0);
    self.launchBtn.frame = NSMakeRect(pad + innerW - primaryW, y - 32.0, primaryW, 32.0);
    self.revealBtn.frame = NSMakeRect(pad + innerW - primaryW - revealW - 10.0, y - 32.0, revealW, 32.0);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.customDestFolder = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    self.cltReady = check_clt_installed();

    NSRect initRect = NSMakeRect(0, 0, 580.0, 420.0);
    self.window = [[NSWindow alloc] initWithContentRect:initRect
                                              styleMask:(NSWindowStyleMaskTitled |
                                                         NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"Recompetta Installer";
    self.window.delegate = self;

    DropContentView *root = [[DropContentView alloc] initWithFrame:initRect];
    __weak typeof(self) weakSelf = self;
    root.onDropPath = ^(NSString *path) {
        [weakSelf acceptGamePath:path];
    };
    self.window.contentView = root;

    /* ---- Header ---- */
    self.iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.iconView.image = [NSApp applicationIconImage];
    self.iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [root addSubview:self.iconView];

    self.titleLabel = [self makeLabel:@"Recompetta Installer"
                                 font:[NSFont systemFontOfSize:19 weight:NSFontWeightBold]
                                color:[NSColor labelColor]
                                 wrap:NO];
    [root addSubview:self.titleLabel];

    self.subtitleLabel = [self makeLabel:@"Builds a native Apple Silicon Recompetta.app locally from your own Bayonetta (Steam) files."
                                    font:[NSFont systemFontOfSize:12]
                                   color:[NSColor secondaryLabelColor]
                                    wrap:YES];
    [root addSubview:self.subtitleLabel];

    /* ---- CLT Warning Banner (hidden when Command Line Tools are installed) ---- */
    self.cltBanner = [[NSView alloc] initWithFrame:NSZeroRect];
    self.cltBanner.wantsLayer = YES;
    self.cltBanner.layer.cornerRadius = 8.0;
    self.cltBanner.layer.backgroundColor = [[NSColor systemOrangeColor] colorWithAlphaComponent:0.15].CGColor;
    self.cltBanner.layer.borderColor = [[NSColor systemOrangeColor] colorWithAlphaComponent:0.45].CGColor;
    self.cltBanner.layer.borderWidth = 1.0;

    self.cltLabel = [self makeLabel:@"Apple Command Line Tools are required to compile the game."
                               font:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]
                              color:[NSColor labelColor]
                               wrap:NO];
    [self.cltBanner addSubview:self.cltLabel];

    self.cltInstallBtn = [NSButton buttonWithTitle:@"Install Tools…" target:self action:@selector(onInstallCLT:)];
    self.cltInstallBtn.bezelStyle = NSBezelStyleRounded;
    [self.cltBanner addSubview:self.cltInstallBtn];
    [root addSubview:self.cltBanner];

    /* ---- Section 1: Bayonetta Game Files ---- */
    self.sec1Label = [self makeLabel:@"1. Bayonetta Game Files (drag folder here or browse)"
                                font:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]
                               color:[NSColor labelColor]
                                wrap:NO];
    [root addSubview:self.sec1Label];

    self.gameDirField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.gameDirField.editable = NO;
    self.gameDirField.selectable = YES;
    self.gameDirField.placeholderString = @"Select folder containing Bayonetta.exe and data/…";
    self.gameDirField.font = [NSFont systemFontOfSize:12];
    [root addSubview:self.gameDirField];

    self.chooseGameBtn = [NSButton buttonWithTitle:@"Choose Folder…" target:self action:@selector(onChooseGameDir:)];
    self.chooseGameBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.chooseGameBtn];

    self.gameDirStatus = [self makeLabel:@""
                                    font:[NSFont systemFontOfSize:11.5]
                                   color:[NSColor secondaryLabelColor]
                                    wrap:NO];
    [root addSubview:self.gameDirStatus];

    /* ---- Section 2: Install Location ---- */
    self.sec2Label = [self makeLabel:@"2. Where to Put Recompetta.app"
                                font:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]
                               color:[NSColor labelColor]
                                wrap:NO];
    [root addSubview:self.sec2Label];

    self.destAppsRadio = [NSButton radioButtonWithTitle:@"Install automatically in Applications (/Applications/Recompetta.app)"
                                                 target:self
                                                 action:@selector(onDestModeChanged:)];
    self.destAppsRadio.state = NSControlStateValueOn;
    [root addSubview:self.destAppsRadio];

    self.destCustomRadio = [NSButton radioButtonWithTitle:@"Save to a folder (drag into Applications yourself):"
                                                   target:self
                                                   action:@selector(onDestModeChanged:)];
    self.destCustomRadio.state = NSControlStateValueOff;
    [root addSubview:self.destCustomRadio];

    self.destCustomField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.destCustomField.editable = NO;
    self.destCustomField.selectable = YES;
    self.destCustomField.stringValue = [self.customDestFolder stringByAppendingPathComponent:@"Recompetta.app"];
    self.destCustomField.font = [NSFont systemFontOfSize:12];
    [root addSubview:self.destCustomField];

    self.chooseDestBtn = [NSButton buttonWithTitle:@"Choose…" target:self action:@selector(onChooseDestFolder:)];
    self.chooseDestBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.chooseDestBtn];

    self.bundleGameCheck = [NSButton checkboxWithTitle:@"Copy game files into Recompetta.app (self-contained, safe to delete original folder)"
                                                target:self
                                                action:@selector(onBundleCheckChanged:)];
    self.bundleGameCheck.state = NSControlStateValueOn;
    [root addSubview:self.bundleGameCheck];

    self.bundleGameHint = [self makeLabel:@""
                                     font:[NSFont systemFontOfSize:11]
                                    color:[NSColor secondaryLabelColor]
                                     wrap:NO];
    [root addSubview:self.bundleGameHint];

    /* ---- Divider ---- */
    self.dividerBox = [[NSBox alloc] initWithFrame:NSZeroRect];
    self.dividerBox.boxType = NSBoxSeparator;
    [root addSubview:self.dividerBox];

    /* ---- Section 3: Progress ---- */
    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0.0;
    self.progressBar.maxValue = 100.0;
    self.progressBar.doubleValue = 0.0;
    [root addSubview:self.progressBar];

    self.progressLabel = [self makeLabel:@"Ready to build (~1–2 minutes on Apple Silicon)."
                                    font:[NSFont systemFontOfSize:11.5]
                                   color:[NSColor secondaryLabelColor]
                                    wrap:NO];
    [root addSubview:self.progressLabel];

    self.detailsToggleBtn = [NSButton buttonWithTitle:@"Show Log ▸" target:self action:@selector(onToggleLog:)];
    self.detailsToggleBtn.bezelStyle = NSBezelStyleRecessed;
    self.detailsToggleBtn.bordered = NO;
    self.detailsToggleBtn.alignment = NSTextAlignmentRight;
    self.detailsToggleBtn.font = [NSFont systemFontOfSize:11.5];
    [root addSubview:self.detailsToggleBtn];

    /* ---- Expandable Log Drawer (initially hidden) ---- */
    self.logScrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.logScrollView.hasVerticalScroller = YES;
    self.logScrollView.borderType = NSBezelBorder;
    self.logScrollView.hidden = YES;

    self.logTextView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 520, 168)];
    self.logTextView.editable = NO;
    self.logTextView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.logTextView.autoresizingMask = NSViewWidthSizable;
    self.logScrollView.documentView = self.logTextView;
    [root addSubview:self.logScrollView];

    /* ---- Bottom Action Bar ---- */
    self.primaryBtn = [NSButton buttonWithTitle:@"Build & Install Recompetta" target:self action:@selector(onPrimaryAction:)];
    self.primaryBtn.bezelStyle = NSBezelStyleRounded;
    self.primaryBtn.keyEquivalent = @"\r";
    [root addSubview:self.primaryBtn];

    self.revealBtn = [NSButton buttonWithTitle:@"Reveal in Finder" target:self action:@selector(onRevealInFinder:)];
    self.revealBtn.bezelStyle = NSBezelStyleRounded;
    self.revealBtn.hidden = YES;
    [root addSubview:self.revealBtn];

    self.launchBtn = [NSButton buttonWithTitle:@"Launch Recompetta" target:self action:@selector(onLaunchApp:)];
    self.launchBtn.bezelStyle = NSBezelStyleRounded;
    self.launchBtn.keyEquivalent = @"\r";
    self.launchBtn.hidden = YES;
    [root addSubview:self.launchBtn];

    /* Autodetect game folder on launch */
    NSString *detected = autodetect_game_dir();
    if (detected) {
        [self acceptGamePath:detected];
    } else {
        [self updateUIState];
    }

    [self relayoutAnimated:NO];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)windowWillClose:(NSNotification *)notification {
    if (self.buildTask && self.buildTask.isRunning) {
        [self.buildTask terminate];
    }
    [self.cltPollTimer invalidate];
}

- (void)acceptGamePath:(NSString *)path {
    if (!path || path.length == 0) return;
    /* Allow dropping or selecting an existing self-contained Recompetta.app to upgrade it */
    NSString *bundledInside = [path stringByAppendingPathComponent:@"Contents/Resources/GameFile"];
    if (is_valid_game_dir(bundledInside, nil)) {
        path = bundledInside;
    } else {
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && !isDir) {
            path = [path stringByDeletingLastPathComponent];
        }
    }
    self.selectedGameDir = path;
    self.gameDirField.stringValue = path;
    [self updateUIState];
}

- (NSString *)currentDestAppPath {
    if (self.destAppsRadio.state == NSControlStateValueOn) {
        return @"/Applications/Recompetta.app";
    }
    return [self.customDestFolder stringByAppendingPathComponent:@"Recompetta.app"];
}

- (void)updateUIState {
    self.cltBanner.hidden = self.cltReady;

    NSString *reason = nil;
    BOOL gameOK = is_valid_game_dir(self.selectedGameDir, &reason);
    NSString *destApp = [self currentDestAppPath];
    BOOL upgradingInPlace = gameOK && path_is_inside_app(self.selectedGameDir, destApp);
    BOOL destExists = [[NSFileManager defaultManager] fileExistsAtPath:destApp];

    if (upgradingInPlace) {
        self.gameDirStatus.stringValue = @"Using game files inside existing Recompetta.app (ready to upgrade).";
        self.gameDirStatus.textColor = [NSColor systemGreenColor];
    } else {
        self.gameDirStatus.stringValue = reason ? reason : @"";
        if (gameOK) {
            self.gameDirStatus.textColor = [NSColor systemGreenColor];
        } else if (self.selectedGameDir.length > 0) {
            self.gameDirStatus.textColor = [NSColor systemRedColor];
        } else {
            self.gameDirStatus.textColor = [NSColor secondaryLabelColor];
        }
    }

    BOOL customMode = (self.destCustomRadio.state == NSControlStateValueOn);
    self.destCustomField.enabled = customMode && !self.isBuilding;
    self.chooseDestBtn.enabled = customMode && !self.isBuilding;
    self.destAppsRadio.enabled = !self.isBuilding;
    self.destCustomRadio.enabled = !self.isBuilding;
    self.chooseGameBtn.enabled = !self.isBuilding;
    self.destCustomField.stringValue = [self.customDestFolder stringByAppendingPathComponent:@"Recompetta.app"];

    if (upgradingInPlace) {
        self.bundleGameCheck.state = NSControlStateValueOn;
        self.bundleGameCheck.enabled = NO;
        self.bundleGameHint.stringValue = @"Upgrading existing Recompetta.app — bundled game files will be preserved.";
    } else {
        self.bundleGameCheck.enabled = !self.isBuilding;
        if (self.bundleGameCheck.state == NSControlStateValueOn) {
            self.bundleGameHint.stringValue = @"Uses instant APFS cloning on the same drive (~0 extra disk space).";
        } else {
            self.bundleGameHint.stringValue = @"Recompetta.app will reference your folder externally (keep that folder in place).";
        }
    }

    if (self.isBuilding) {
        self.primaryBtn.title = @"Cancel";
        self.primaryBtn.enabled = YES;
        self.primaryBtn.hidden = NO;
        self.launchBtn.hidden = YES;
        self.revealBtn.hidden = YES;
    } else if (self.builtAppPath != nil) {
        self.primaryBtn.hidden = YES;
        self.launchBtn.hidden = NO;
        self.revealBtn.hidden = NO;
    } else {
        if (destExists) {
            self.primaryBtn.title = @"Update Recompetta";
        } else {
            self.primaryBtn.title = customMode ? @"Build Recompetta.app" : @"Build & Install Recompetta";
        }
        self.primaryBtn.enabled = (self.cltReady && gameOK);
        self.primaryBtn.hidden = NO;
        self.launchBtn.hidden = YES;
        self.revealBtn.hidden = YES;
    }
}

- (void)onBundleCheckChanged:(id)sender {
    self.builtAppPath = nil;
    [self updateUIState];
}

- (void)onDestModeChanged:(id)sender {
    if (sender == self.destAppsRadio) {
        self.destAppsRadio.state = NSControlStateValueOn;
        self.destCustomRadio.state = NSControlStateValueOff;
    } else {
        self.destAppsRadio.state = NSControlStateValueOff;
        self.destCustomRadio.state = NSControlStateValueOn;
    }
    self.builtAppPath = nil;
    [self updateUIState];
}

- (void)onChooseGameDir:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Select your Bayonetta folder (containing Bayonetta.exe and data/)";
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        self.builtAppPath = nil;
        [self acceptGamePath:panel.URL.path];
    }
}

- (void)onChooseDestFolder:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose where to save Recompetta.app";
    if (self.customDestFolder) {
        panel.directoryURL = [NSURL fileURLWithPath:self.customDestFolder];
    }
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        self.customDestFolder = panel.URL.path;
        self.builtAppPath = nil;
        [self updateUIState];
    }
}

- (void)onInstallCLT:(id)sender {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcode-select"];
    t.arguments = @[@"--install"];
    [t launchAndReturnError:nil];
    self.cltLabel.stringValue = @"Follow macOS's prompt to install Command Line Tools…";
    self.cltInstallBtn.enabled = NO;

    [self.cltPollTimer invalidate];
    self.cltPollTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                        repeats:YES
                                                          block:^(NSTimer *timer) {
        if (check_clt_installed()) {
            [timer invalidate];
            self.cltPollTimer = nil;
            self.cltReady = YES;
            [self updateUIState];
            [self relayoutAnimated:YES];
        }
    }];
}

- (void)setLogVisible:(BOOL)visible {
    if (self.detailsVisible == visible) return;
    self.detailsVisible = visible;
    self.detailsToggleBtn.title = visible ? @"Hide Log ▾" : @"Show Log ▸";
    [self relayoutAnimated:YES];
}

- (void)onToggleLog:(id)sender {
    [self setLogVisible:!self.detailsVisible];
}

- (void)appendLog:(NSString *)text {
    if (!text || text.length == 0) return;
    NSAttributedString *attr = [[NSAttributedString alloc]
        initWithString:text
            attributes:@{
                NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],
                NSForegroundColorAttributeName: [NSColor labelColor],
            }];
    [[self.logTextView textStorage] appendAttributedString:attr];
    [self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.string.length, 0)];
}

- (void)onPrimaryAction:(id)sender {
    if (self.isBuilding) {
        if (self.buildTask && self.buildTask.isRunning) {
            [self.buildTask terminate];
        }
        return;
    }

    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    NSString *script = [resDir stringByAppendingPathComponent:@"pipeline/build_recompetta.py"];
    NSString *destApp = [self currentDestAppPath];

    self.isBuilding = YES;
    self.builtAppPath = nil;
    self.progressBar.doubleValue = 1.0;
    self.progressLabel.stringValue = @"Starting build…";
    self.logTextView.string = @"";
    [self updateUIState];

    BOOL bundleGame = (self.bundleGameCheck.state == NSControlStateValueOn);
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:find_python3()];
    task.arguments = @[
        script,
        @"--game-dir", self.selectedGameDir,
        @"--dest-app", destApp,
        @"--resources-dir", resDir,
        bundleGame ? @"--bundle-game-files" : @"--no-bundle-game-files",
    ];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    self.buildTask = task;

    NSMutableString *lineBuf = [NSMutableString string];
    __weak typeof(self) weakSelf = self;

    pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *data = [fh availableData];
        if (data.length == 0) return;
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!chunk) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [lineBuf appendString:chunk];
            NSRange nl;
            while ((nl = [lineBuf rangeOfString:@"\n"]).location != NSNotFound) {
                NSString *line = [lineBuf substringToIndex:nl.location];
                [lineBuf deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
                if ([line hasPrefix:@"PROGRESS:"]) {
                    NSString *rest = [line substringFromIndex:9];
                    NSRange colon = [rest rangeOfString:@":"];
                    if (colon.location != NSNotFound) {
                        double pct = [[rest substringToIndex:colon.location] doubleValue];
                        NSString *msg = [rest substringFromIndex:colon.location + 1];
                        weakSelf.progressBar.doubleValue = pct;
                        weakSelf.progressLabel.stringValue = msg;
                    }
                } else {
                    [weakSelf appendLog:[line stringByAppendingString:@"\n"]];
                }
            }
        });
    };

    task.terminationHandler = ^(NSTask *finished) {
        pipe.fileHandleForReading.readabilityHandler = nil;
        int rc = finished.terminationStatus;
        NSTaskTerminationReason reason = finished.terminationReason;
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.isBuilding = NO;
            weakSelf.buildTask = nil;
            if (rc == 0 && reason == NSTaskTerminationReasonExit) {
                weakSelf.progressBar.doubleValue = 100.0;
                weakSelf.builtAppPath = destApp;
                weakSelf.progressLabel.stringValue = [NSString stringWithFormat:@"Ready! Saved to %@", destApp];
            } else if (reason == NSTaskTerminationReasonUncaughtSignal) {
                weakSelf.progressLabel.stringValue = @"Build cancelled.";
                weakSelf.progressBar.doubleValue = 0.0;
            } else {
                weakSelf.progressLabel.stringValue = @"Build failed — see details below.";
                [weakSelf setLogVisible:YES];
            }
            [weakSelf updateUIState];
        });
    };

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        self.isBuilding = NO;
        self.buildTask = nil;
        self.progressLabel.stringValue = [NSString stringWithFormat:@"Failed to start builder: %@", err.localizedDescription];
        [self updateUIState];
    }
}

- (void)onRevealInFinder:(id)sender {
    if (!self.builtAppPath) return;
    [[NSWorkspace sharedWorkspace] selectFile:self.builtAppPath inFileViewerRootedAtPath:@""];
}

- (void)onLaunchApp:(id)sender {
    if (!self.builtAppPath) return;
    NSURL *url = [NSURL fileURLWithPath:self.builtAppPath];
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                          configuration:cfg
                                      completionHandler:^(NSRunningApplication *app, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                NSAlert *a = [[NSAlert alloc] init];
                a.messageText = @"Could not launch Recompetta";
                a.informativeText = error.localizedDescription;
                [a runModal];
            } else {
                [NSApp terminate:nil];
            }
        });
    }];
}

@end

static int run_cli_mode(int argc, char **argv) {
    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    NSString *script = [resDir stringByAppendingPathComponent:@"pipeline/build_recompetta.py"];
    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
        script,
        @"--resources-dir", resDir,
        nil];
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--cli") == 0) continue;
        [args addObject:[NSString stringWithUTF8String:argv[i]]];
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:find_python3()];
    task.arguments = args;
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        fprintf(stderr, "Failed to launch builder: %s\n", err.localizedDescription.UTF8String);
        return 1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--cli") == 0) {
                return run_cli_mode(argc, argv);
            }
        }
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        InstallerAppDelegate *delegate = [[InstallerAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
        return 0;
    }
}
