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

static NSString *default_steam_download_dir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Bayonetta/SteamDownload"];
}

static NSTextField *make_label_view(NSString *text, NSFont *font, NSColor *color, BOOL wrap) {
    NSTextField *lbl = [[NSTextField alloc] initWithFrame:NSZeroRect];
    lbl.stringValue = text ? text : @"";
    lbl.font = font;
    lbl.textColor = color;
    lbl.bezeled = NO;
    lbl.drawsBackground = NO;
    lbl.editable = NO;
    lbl.selectable = NO;
    if (wrap) {
        lbl.usesSingleLineMode = NO;
        lbl.lineBreakMode = NSLineBreakByWordWrapping;
        lbl.maximumNumberOfLines = 4;
    } else {
        lbl.usesSingleLineMode = YES;
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    return lbl;
}

static NSImage *make_qr_image_from_payload(NSString *payload) {
    if (!payload) return nil;
    NSRange colon = [payload rangeOfString:@":"];
    if (colon.location == NSNotFound) return nil;
    NSInteger n = [[payload substringToIndex:colon.location] integerValue];
    if (n < 15 || n > 200) return nil;
    NSArray<NSString *> *rows = [[payload substringFromIndex:colon.location + 1] componentsSeparatedByString:@"|"];
    if ((NSInteger)rows.count != n) return nil;

    const NSInteger scale = 8;
    const NSInteger side = n * scale;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:side
                      pixelsHigh:side
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:side * 4
                    bitsPerPixel:32];
    if (!rep) return nil;

    unsigned char *px = rep.bitmapData;
    memset(px, 255, (size_t)(side * side * 4));

    for (NSInteger y = 0; y < n; y++) {
        NSString *row = rows[y];
        if ((NSInteger)row.length < n) continue;
        for (NSInteger x = 0; x < n; x++) {
            if ([row characterAtIndex:x] == '1') {
                for (NSInteger dy = 0; dy < scale; dy++) {
                    unsigned char *dst = px + ((y * scale + dy) * side + x * scale) * 4;
                    for (NSInteger dx = 0; dx < scale; dx++) {
                        dst[0] = 0;
                        dst[1] = 0;
                        dst[2] = 0;
                        dst[3] = 255;
                        dst += 4;
                    }
                }
            }
        }
    }

    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(side, side)];
    [img addRepresentation:rep];
    return img;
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

    /* 3. Previously downloaded Steam cache from this installer */
    [candidates addObject:default_steam_download_dir()];

    /* 4. Next to the Installer.app (e.g., GameFile beside it) */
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

/* Nearest-neighbor image view so QR code modules stay crisp at Retina scale */
@interface QRImageView : NSImageView
@end

@implementation QRImageView
- (void)drawRect:(NSRect)dirtyRect {
    [NSGraphicsContext saveGraphicsState];
    [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationNone];
    [super drawRect:dirtyRect];
    [NSGraphicsContext restoreGraphicsState];
}
@end

/* Native sheet for signing into Steam via QR code or credentials and downloading Bayonetta */
@interface SteamDownloadSheetController : NSObject
@property (nonatomic, strong) NSWindow *sheetWindow;
@property (nonatomic, weak) NSWindow *parentWindow;
@property (nonatomic, copy) void (^onDownloadComplete)(NSString *downloadedDir, BOOL isDefaultCache);
@property (nonatomic, copy) void (^onLogLine)(NSString *line);

@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSSegmentedControl *modeSegment;

@property (nonatomic, strong) NSView *qrPane;
@property (nonatomic, strong) NSView *qrCard;
@property (nonatomic, strong) QRImageView *qrImageView;
@property (nonatomic, strong) NSTextField *qrPlaceholder;
@property (nonatomic, strong) NSProgressIndicator *qrSpinner;
@property (nonatomic, strong) NSTextField *qrCaption;

@property (nonatomic, strong) NSView *credPane;
@property (nonatomic, strong) NSTextField *userLabel;
@property (nonatomic, strong) NSTextField *userField;
@property (nonatomic, strong) NSTextField *passLabel;
@property (nonatomic, strong) NSSecureTextField *passField;
@property (nonatomic, strong) NSButton *noMobileCheck;
@property (nonatomic, strong) NSTextField *privacyHint;

@property (nonatomic, strong) NSTextField *destLabel;
@property (nonatomic, strong) NSTextField *destField;
@property (nonatomic, strong) NSButton *chooseDestBtn;
@property (nonatomic, strong) NSButton *resetDestBtn;

@property (nonatomic, strong) NSView *promptBox;
@property (nonatomic, strong) NSTextField *promptLabel;
@property (nonatomic, strong) NSProgressIndicator *promptSpinner;
@property (nonatomic, strong) NSTextField *guardCodeField;
@property (nonatomic, strong) NSButton *guardSubmitBtn;

@property (nonatomic, strong) NSBox *dividerBox;
@property (nonatomic, strong) NSProgressIndicator *progressBar;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *cancelBtn;
@property (nonatomic, strong) NSButton *actionBtn;

@property (nonatomic, assign) BOOL usingDefaultCache;
@property (nonatomic, copy) NSString *customDownloadDir;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL cancelRequested;
@property (nonatomic, assign) BOOL hasError;
@property (nonatomic, assign) BOOL progressIndeterminate;
@property (nonatomic, assign) NSInteger promptMode; /* 0 = hidden, 1 = mobile approval, 2 = code input */
@property (nonatomic, strong) NSTask *downloadTask;
@property (nonatomic, strong) NSPipe *stdinPipe;
@end

@implementation SteamDownloadSheetController

- (instancetype)initWithParentWindow:(NSWindow *)parent {
    self = [super init];
    if (self) {
        _parentWindow = parent;
        _usingDefaultCache = YES;
        [self buildUI];
    }
    return self;
}

- (NSString *)effectiveDestDir {
    if (!self.usingDefaultCache && self.customDownloadDir.length > 0) {
        return self.customDownloadDir;
    }
    return default_steam_download_dir();
}

- (void)buildUI {
    NSRect initRect = NSMakeRect(0, 0, 480.0, 460.0);
    self.sheetWindow = [[NSWindow alloc] initWithContentRect:initRect
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    self.sheetWindow.title = @"Download Bayonetta from Steam";

    NSView *root = [[NSView alloc] initWithFrame:initRect];
    self.sheetWindow.contentView = root;

    self.titleLabel = make_label_view(@"Download Bayonetta from Steam",
                                      [NSFont systemFontOfSize:16 weight:NSFontWeightBold],
                                      [NSColor labelColor], NO);
    [root addSubview:self.titleLabel];

    self.subtitleLabel = make_label_view(
        @"Sign in with a Steam account that owns Bayonetta (App ID 460790). Uses official SteamRE DepotDownloader (~10.5 GB download).",
        [NSFont systemFontOfSize:11.5], [NSColor secondaryLabelColor], YES);
    [root addSubview:self.subtitleLabel];

    self.modeSegment = [NSSegmentedControl segmentedControlWithLabels:@[@"QR Code (Recommended)", @"Username & Password"]
                                                         trackingMode:NSSegmentSwitchTrackingSelectOne
                                                               target:self
                                                               action:@selector(onModeChanged:)];
    self.modeSegment.selectedSegment = 0;
    [root addSubview:self.modeSegment];

    /* ---- QR Pane ---- */
    self.qrPane = [[NSView alloc] initWithFrame:NSZeroRect];
    self.qrCard = [[NSView alloc] initWithFrame:NSZeroRect];
    self.qrCard.wantsLayer = YES;
    self.qrCard.layer.backgroundColor = [NSColor whiteColor].CGColor;
    self.qrCard.layer.cornerRadius = 10.0;
    self.qrCard.layer.borderWidth = 1.0;
    self.qrCard.layer.borderColor = [[NSColor separatorColor] colorWithAlphaComponent:0.6].CGColor;
    [self.qrPane addSubview:self.qrCard];

    self.qrImageView = [[QRImageView alloc] initWithFrame:NSZeroRect];
    self.qrImageView.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.qrImageView.hidden = YES;
    [self.qrCard addSubview:self.qrImageView];

    self.qrPlaceholder = make_label_view(
        @"Click \"Generate QR Code\" below to sign in with the Steam Mobile App.\n\nRecompetta never sees your Steam password.",
        [NSFont systemFontOfSize:11.5], [NSColor darkGrayColor], YES);
    self.qrPlaceholder.alignment = NSTextAlignmentCenter;
    [self.qrCard addSubview:self.qrPlaceholder];

    self.qrSpinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.qrSpinner.style = NSProgressIndicatorStyleSpinning;
    self.qrSpinner.controlSize = NSControlSizeRegular;
    self.qrSpinner.displayedWhenStopped = NO;
    [self.qrCard addSubview:self.qrSpinner];

    self.qrCaption = make_label_view(
        @"Open Steam Mobile App → Steam Guard → Scan QR Code",
        [NSFont systemFontOfSize:11.5], [NSColor secondaryLabelColor], NO);
    self.qrCaption.alignment = NSTextAlignmentCenter;
    [self.qrPane addSubview:self.qrCaption];
    [root addSubview:self.qrPane];

    /* ---- Credentials Pane ---- */
    self.credPane = [[NSView alloc] initWithFrame:NSZeroRect];
    self.userLabel = make_label_view(@"Steam Username",
                                     [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                                     [NSColor labelColor], NO);
    [self.credPane addSubview:self.userLabel];

    self.userField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.userField.placeholderString = @"Steam account login name (not display name)";
    self.userField.font = [NSFont systemFontOfSize:12.5];
    [self.credPane addSubview:self.userField];

    self.passLabel = make_label_view(@"Password",
                                     [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                                     [NSColor labelColor], NO);
    [self.credPane addSubview:self.passLabel];

    self.passField = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    self.passField.placeholderString = @"Steam password";
    self.passField.font = [NSFont systemFontOfSize:12.5];
    [self.credPane addSubview:self.passField];

    self.noMobileCheck = [NSButton checkboxWithTitle:@"Enter Steam Guard code manually (skip mobile app prompt)"
                                              target:nil
                                              action:nil];
    self.noMobileCheck.state = NSControlStateValueOff;
    self.noMobileCheck.font = [NSFont systemFontOfSize:11.5];
    [self.credPane addSubview:self.noMobileCheck];

    self.privacyHint = make_label_view(
        @"Credentials are passed directly to DepotDownloader over a private pipe and are never saved or logged.",
        [NSFont systemFontOfSize:11], [NSColor secondaryLabelColor], YES);
    [self.credPane addSubview:self.privacyHint];
    [root addSubview:self.credPane];

    /* ---- Save Destination Row ---- */
    self.destLabel = make_label_view(@"Download Folder",
                                     [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                                     [NSColor labelColor], NO);
    [root addSubview:self.destLabel];

    self.destField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.destField.editable = NO;
    self.destField.selectable = YES;
    self.destField.font = [NSFont systemFontOfSize:11.5];
    [root addSubview:self.destField];

    self.chooseDestBtn = [NSButton buttonWithTitle:@"Choose…" target:self action:@selector(onChooseDest:)];
    self.chooseDestBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.chooseDestBtn];

    self.resetDestBtn = [NSButton buttonWithTitle:@"Default" target:self action:@selector(onResetDest:)];
    self.resetDestBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.resetDestBtn];

    /* ---- Inline Steam Guard / Mobile Confirmation Banner ---- */
    self.promptBox = [[NSView alloc] initWithFrame:NSZeroRect];
    self.promptBox.wantsLayer = YES;
    self.promptBox.layer.cornerRadius = 8.0;
    self.promptBox.layer.backgroundColor = [[NSColor systemBlueColor] colorWithAlphaComponent:0.12].CGColor;
    self.promptBox.layer.borderColor = [[NSColor systemBlueColor] colorWithAlphaComponent:0.4].CGColor;
    self.promptBox.layer.borderWidth = 1.0;

    self.promptLabel = make_label_view(@"",
                                       [NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                                       [NSColor labelColor], YES);
    [self.promptBox addSubview:self.promptLabel];

    self.promptSpinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.promptSpinner.style = NSProgressIndicatorStyleSpinning;
    self.promptSpinner.controlSize = NSControlSizeSmall;
    self.promptSpinner.displayedWhenStopped = NO;
    [self.promptBox addSubview:self.promptSpinner];

    self.guardCodeField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.guardCodeField.placeholderString = @"Steam Guard code (e.g. X7K9P)";
    self.guardCodeField.font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightMedium];
    [self.promptBox addSubview:self.guardCodeField];

    self.guardSubmitBtn = [NSButton buttonWithTitle:@"Submit Code" target:self action:@selector(onSubmitGuardCode:)];
    self.guardSubmitBtn.bezelStyle = NSBezelStyleRounded;
    [self.promptBox addSubview:self.guardSubmitBtn];
    [root addSubview:self.promptBox];

    /* ---- Divider & Progress ---- */
    self.dividerBox = [[NSBox alloc] initWithFrame:NSZeroRect];
    self.dividerBox.boxType = NSBoxSeparator;
    [root addSubview:self.dividerBox];

    self.progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.progressBar.indeterminate = NO;
    self.progressBar.minValue = 0.0;
    self.progressBar.maxValue = 100.0;
    self.progressBar.doubleValue = 0.0;
    [root addSubview:self.progressBar];

    self.statusLabel = make_label_view(
        @"Ready. DepotDownloader (~31 MB) is downloaded once from GitHub and SHA-256 verified.",
        [NSFont systemFontOfSize:11.5], [NSColor secondaryLabelColor], YES);
    [root addSubview:self.statusLabel];

    /* ---- Bottom Action Bar ---- */
    self.cancelBtn = [NSButton buttonWithTitle:@"Close" target:self action:@selector(onCancelOrClose:)];
    self.cancelBtn.bezelStyle = NSBezelStyleRounded;
    self.cancelBtn.keyEquivalent = @"\033";
    [root addSubview:self.cancelBtn];

    self.actionBtn = [NSButton buttonWithTitle:@"Generate QR Code" target:self action:@selector(onStartDownload:)];
    self.actionBtn.bezelStyle = NSBezelStyleRounded;
    self.actionBtn.keyEquivalent = @"\r";
    [root addSubview:self.actionBtn];

    [self updateSheetUI];
    [self relayoutSheetAnimated:NO];
}

- (void)relayoutSheetAnimated:(BOOL)animate {
    const CGFloat W = 480.0;
    const CGFloat pad = 22.0;
    const CGFloat innerW = W - pad * 2.0;
    const BOOL isQR = (self.modeSegment.selectedSegment == 0);

    CGFloat contentH = 0.0;
    contentH += 20.0; /* top margin */
    contentH += 22.0 + 4.0 + 32.0; /* title + subtitle */
    contentH += 14.0 + 26.0 + 16.0; /* segmented control */
    if (isQR) {
        contentH += 204.0 + 8.0 + 16.0; /* QR card + caption */
    } else {
        contentH += 16.0 + 4.0 + 24.0 + 10.0 + 16.0 + 4.0 + 24.0 + 10.0 + 18.0 + 8.0 + 30.0; /* cred form */
    }
    contentH += 16.0 + 16.0 + 5.0 + 26.0; /* dest folder row */
    if (self.promptMode == 1) {
        contentH += 14.0 + 44.0; /* mobile approval banner */
    } else if (self.promptMode == 2) {
        contentH += 14.0 + 78.0; /* Steam Guard code entry box */
    }
    contentH += 14.0 + 1.0 + 14.0; /* divider */
    contentH += 16.0 + 8.0 + 32.0; /* progress + 2-line status */
    contentH += 14.0 + 30.0 + 18.0; /* bottom buttons + margin */

    NSRect cur = self.sheetWindow.frame;
    NSRect targetWin = [self.sheetWindow frameRectForContentRect:NSMakeRect(0, 0, W, contentH)];
    if (cur.size.width > 0 && cur.size.height > 0) {
        targetWin.origin.x = cur.origin.x;
        targetWin.origin.y = NSMaxY(cur) - targetWin.size.height;
    }
    [self.sheetWindow setFrame:targetWin display:YES animate:animate];

    CGFloat y = contentH;
    y -= 20.0;

    self.titleLabel.frame = NSMakeRect(pad, y - 22.0, innerW, 22.0);
    y -= 22.0 + 4.0;
    self.subtitleLabel.frame = NSMakeRect(pad, y - 32.0, innerW, 32.0);
    y -= 32.0 + 14.0;

    self.modeSegment.frame = NSMakeRect(pad, y - 26.0, innerW, 26.0);
    y -= 26.0 + 16.0;

    self.qrPane.hidden = !isQR;
    self.credPane.hidden = isQR;

    if (isQR) {
        CGFloat qrH = 204.0 + 8.0 + 16.0;
        self.qrPane.frame = NSMakeRect(pad, y - qrH, innerW, qrH);
        const CGFloat cardS = 204.0;
        self.qrCard.frame = NSMakeRect((innerW - cardS) * 0.5, 24.0, cardS, cardS);
        self.qrImageView.frame = NSMakeRect(8.0, 8.0, cardS - 16.0, cardS - 16.0);
        self.qrPlaceholder.frame = NSMakeRect(16.0, 52.0, cardS - 32.0, 100.0);
        self.qrSpinner.frame = NSMakeRect((cardS - 32.0) * 0.5, (cardS - 32.0) * 0.5, 32.0, 32.0);
        self.qrCaption.frame = NSMakeRect(0.0, 0.0, innerW, 16.0);
        y -= qrH;
    } else {
        CGFloat credH = 16.0 + 4.0 + 24.0 + 10.0 + 16.0 + 4.0 + 24.0 + 10.0 + 18.0 + 8.0 + 30.0;
        self.credPane.frame = NSMakeRect(pad, y - credH, innerW, credH);
        CGFloat cy = credH;
        self.userLabel.frame = NSMakeRect(0, cy - 16.0, innerW, 16.0);
        cy -= 16.0 + 4.0;
        self.userField.frame = NSMakeRect(0, cy - 24.0, innerW, 24.0);
        cy -= 24.0 + 10.0;
        self.passLabel.frame = NSMakeRect(0, cy - 16.0, innerW, 16.0);
        cy -= 16.0 + 4.0;
        self.passField.frame = NSMakeRect(0, cy - 24.0, innerW, 24.0);
        cy -= 24.0 + 10.0;
        self.noMobileCheck.frame = NSMakeRect(0, cy - 18.0, innerW, 18.0);
        cy -= 18.0 + 8.0;
        self.privacyHint.frame = NSMakeRect(0, cy - 30.0, innerW, 30.0);
        y -= credH;
    }

    y -= 16.0;
    self.destLabel.frame = NSMakeRect(pad, y - 16.0, innerW, 16.0);
    y -= 16.0 + 5.0;

    const CGFloat chooseW = 86.0;
    const CGFloat resetW = self.usingDefaultCache ? 0.0 : 72.0;
    const CGFloat resetGap = self.usingDefaultCache ? 0.0 : 6.0;
    self.resetDestBtn.hidden = self.usingDefaultCache;
    self.destField.frame = NSMakeRect(pad, y - 24.0, innerW - chooseW - resetW - resetGap - 8.0, 23.0);
    self.chooseDestBtn.frame = NSMakeRect(pad + innerW - chooseW - resetW - resetGap, y - 26.0, chooseW, 26.0);
    if (!self.usingDefaultCache) {
        self.resetDestBtn.frame = NSMakeRect(pad + innerW - resetW, y - 26.0, resetW, 26.0);
    }
    y -= 26.0;

    self.promptBox.hidden = (self.promptMode == 0);
    if (self.promptMode == 1) {
        y -= 14.0;
        self.promptBox.frame = NSMakeRect(pad, y - 44.0, innerW, 44.0);
        self.promptSpinner.hidden = NO;
        self.promptSpinner.frame = NSMakeRect(12.0, 14.0, 16.0, 16.0);
        self.promptLabel.frame = NSMakeRect(36.0, 10.0, innerW - 48.0, 24.0);
        self.guardCodeField.hidden = YES;
        self.guardSubmitBtn.hidden = YES;
        y -= 44.0;
    } else if (self.promptMode == 2) {
        y -= 14.0;
        self.promptBox.frame = NSMakeRect(pad, y - 78.0, innerW, 78.0);
        self.promptSpinner.hidden = YES;
        self.promptLabel.frame = NSMakeRect(12.0, 44.0, innerW - 24.0, 24.0);
        self.guardCodeField.hidden = NO;
        self.guardSubmitBtn.hidden = NO;
        const CGFloat subW = 110.0;
        self.guardCodeField.frame = NSMakeRect(12.0, 12.0, innerW - 24.0 - subW - 8.0, 24.0);
        self.guardSubmitBtn.frame = NSMakeRect(innerW - 12.0 - subW, 10.0, subW, 28.0);
        y -= 78.0;
    }

    y -= 14.0;
    self.dividerBox.frame = NSMakeRect(pad, y - 1.0, innerW, 1.0);
    y -= 1.0 + 14.0;

    self.progressBar.frame = NSMakeRect(pad, y - 16.0, innerW, 16.0);
    y -= 16.0 + 8.0;

    self.statusLabel.frame = NSMakeRect(pad, y - 32.0, innerW, 32.0);
    y -= 32.0 + 14.0;

    const CGFloat cancelW = self.isRunning ? 132.0 : 88.0;
    const CGFloat actionW = 166.0;
    self.cancelBtn.frame = NSMakeRect(pad, y - 30.0, cancelW, 30.0);
    self.actionBtn.frame = NSMakeRect(pad + innerW - actionW, y - 30.0, actionW, 30.0);
}

- (void)updateSheetUI {
    BOOL isQR = (self.modeSegment.selectedSegment == 0);
    self.modeSegment.enabled = !self.isRunning;
    self.userField.enabled = !self.isRunning;
    self.passField.enabled = !self.isRunning;
    self.noMobileCheck.enabled = !self.isRunning;
    self.chooseDestBtn.enabled = !self.isRunning;
    self.resetDestBtn.enabled = !self.isRunning;

    if (self.usingDefaultCache) {
        self.destField.stringValue = @"Temporary cache (auto-cleaned after bundling)";
        self.destField.toolTip = default_steam_download_dir();
    } else {
        self.destField.stringValue = self.customDownloadDir;
        self.destField.toolTip = self.customDownloadDir;
    }

    self.cancelBtn.title = self.isRunning ? @"Cancel Download" : @"Close";
    if (isQR) {
        self.actionBtn.title = self.hasError ? @"Retry QR Sign-In" : @"Generate QR Code";
    } else {
        self.actionBtn.title = self.hasError ? @"Retry Download" : @"Sign In & Download";
    }
    self.actionBtn.enabled = !self.isRunning;

    if (self.promptMode == 2) {
        self.guardSubmitBtn.keyEquivalent = @"\r";
        self.actionBtn.keyEquivalent = @"";
    } else {
        self.guardSubmitBtn.keyEquivalent = @"";
        self.actionBtn.keyEquivalent = self.isRunning ? @"" : @"\r";
    }

    self.statusLabel.textColor = self.hasError ? [NSColor systemRedColor] : [NSColor secondaryLabelColor];
}

- (void)setProgressPercent:(double)pct {
    if (pct < 0.0) {
        if (!self.progressIndeterminate) {
            self.progressIndeterminate = YES;
            self.progressBar.indeterminate = YES;
            [self.progressBar startAnimation:nil];
        }
    } else {
        if (self.progressIndeterminate) {
            [self.progressBar stopAnimation:nil];
            self.progressBar.indeterminate = NO;
            self.progressIndeterminate = NO;
        }
        self.progressBar.doubleValue = pct;
    }
}

- (void)presentSheet {
    [self updateSheetUI];
    [self relayoutSheetAnimated:NO];
    [self.parentWindow beginSheet:self.sheetWindow completionHandler:^(NSModalResponse returnCode) {
        (void)returnCode;
    }];
}

- (void)abortRunningTask {
    if (self.downloadTask && self.downloadTask.isRunning) {
        self.cancelRequested = YES;
        [self.downloadTask terminate];
    }
}

- (void)onModeChanged:(id)sender {
    (void)sender;
    self.hasError = NO;
    [self updateSheetUI];
    [self relayoutSheetAnimated:YES];
    if (self.modeSegment.selectedSegment == 1) {
        [self.sheetWindow makeFirstResponder:self.userField];
    }
}

- (void)onChooseDest:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose where to download Bayonetta (~13 GB needed)";
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        self.customDownloadDir = panel.URL.path;
        self.usingDefaultCache = NO;
        [self updateSheetUI];
        [self relayoutSheetAnimated:NO];
    }
}

- (void)onResetDest:(id)sender {
    (void)sender;
    self.customDownloadDir = nil;
    self.usingDefaultCache = YES;
    [self updateSheetUI];
    [self relayoutSheetAnimated:NO];
}

- (void)onCancelOrClose:(id)sender {
    (void)sender;
    if (self.isRunning) {
        [self abortRunningTask];
        self.statusLabel.stringValue = @"Cancelling download…";
        return;
    }
    [self.parentWindow endSheet:self.sheetWindow returnCode:NSModalResponseCancel];
}

- (void)onSubmitGuardCode:(id)sender {
    (void)sender;
    NSString *code = [self.guardCodeField.stringValue
                      stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (code.length == 0 || !self.stdinPipe) return;
    NSData *d = [[NSString stringWithFormat:@"GUARD:%@\n", code] dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [self.stdinPipe.fileHandleForWriting writeData:d];
    } @catch (NSException *ex) {
        (void)ex;
    }
    self.guardCodeField.stringValue = @"";
    self.promptMode = 0;
    [self.promptSpinner stopAnimation:nil];
    self.statusLabel.stringValue = @"Verifying Steam Guard code…";
    [self setProgressPercent:-1.0];
    [self updateSheetUI];
    [self relayoutSheetAnimated:YES];
}

- (void)onStartDownload:(id)sender {
    (void)sender;
    if (self.isRunning) return;

    BOOL isQR = (self.modeSegment.selectedSegment == 0);
    NSString *username = [self.userField.stringValue
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *password = self.passField.stringValue;

    if (!isQR) {
        if (username.length == 0 || password.length == 0) {
            self.hasError = YES;
            self.statusLabel.stringValue = @"Please enter both your Steam username and password.";
            [self updateSheetUI];
            return;
        }
    }

    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    NSString *script = [resDir stringByAppendingPathComponent:@"pipeline/steam_download.py"];
    if (![[NSFileManager defaultManager] isReadableFileAtPath:script]) {
        self.hasError = YES;
        self.statusLabel.stringValue = @"Installer bundle is missing pipeline/steam_download.py.";
        [self updateSheetUI];
        return;
    }

    NSString *destDir = [self effectiveDestDir];
    self.isRunning = YES;
    self.cancelRequested = NO;
    self.hasError = NO;
    self.promptMode = 0;
    [self.promptSpinner stopAnimation:nil];

    if (isQR) {
        self.qrImageView.image = nil;
        self.qrImageView.hidden = YES;
        self.qrPlaceholder.hidden = YES;
        [self.qrSpinner startAnimation:nil];
    }

    self.statusLabel.stringValue = @"Starting Steam downloader…";
    [self setProgressPercent:-1.0];
    [self updateSheetUI];
    [self relayoutSheetAnimated:YES];

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
        script,
        @"--mode", isQR ? @"qr" : @"credentials",
        @"--dest-dir", destDir,
        nil];
    if (!isQR) {
        [args addObject:@"--username"];
        [args addObject:username];
        if (self.noMobileCheck.state == NSControlStateValueOn) {
            [args addObject:@"--no-mobile"];
        }
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:find_python3()];
    task.arguments = args;

    NSPipe *inPipe = [NSPipe pipe];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardInput = inPipe;
    task.standardOutput = outPipe;
    task.standardError = outPipe;
    self.downloadTask = task;
    self.stdinPipe = inPipe;

    NSMutableString *lineBuf = [NSMutableString string];
    __block NSString *donePath = nil;
    __block NSString *lastError = nil;
    __weak typeof(self) weakSelf = self;

    void (^processChunkOnMain)(NSString *, BOOL) = ^(NSString *chunk, BOOL flushPartial) {
        if (chunk.length > 0) {
            [lineBuf appendString:chunk];
        }
        NSRange nl;
        while ((nl = [lineBuf rangeOfString:@"\n"]).location != NSNotFound) {
            NSString *line = [lineBuf substringToIndex:nl.location];
            [lineBuf deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
            if ([line hasPrefix:@"STATUS:"]) {
                NSString *st = [line substringFromIndex:7];
                weakSelf.hasError = NO;
                weakSelf.statusLabel.stringValue = st;
                weakSelf.statusLabel.textColor = [NSColor secondaryLabelColor];
                if ([st hasPrefix:@"Signed in!"] && weakSelf.modeSegment.selectedSegment == 0) {
                    weakSelf.qrImageView.hidden = YES;
                    weakSelf.qrPlaceholder.stringValue = @"Signed in to Steam!\n\nDownloading Bayonetta…";
                    weakSelf.qrPlaceholder.hidden = NO;
                    [weakSelf.qrSpinner stopAnimation:nil];
                }
            } else if ([line hasPrefix:@"PROGRESS:"]) {
                NSString *rest = [line substringFromIndex:9];
                NSRange colon = [rest rangeOfString:@":"];
                if (colon.location != NSNotFound) {
                    double pct = [[rest substringToIndex:colon.location] doubleValue];
                    NSString *msg = [rest substringFromIndex:colon.location + 1];
                    [weakSelf setProgressPercent:pct];
                    if (msg.length > 0) {
                        weakSelf.hasError = NO;
                        weakSelf.statusLabel.stringValue = msg;
                        weakSelf.statusLabel.textColor = [NSColor secondaryLabelColor];
                    }
                    if (pct >= 0.0 && weakSelf.promptMode != 0) {
                        weakSelf.promptMode = 0;
                        [weakSelf.promptSpinner stopAnimation:nil];
                        [weakSelf updateSheetUI];
                        [weakSelf relayoutSheetAnimated:YES];
                    }
                }
            } else if ([line hasPrefix:@"QR:"]) {
                NSImage *qrImg = make_qr_image_from_payload([line substringFromIndex:3]);
                if (qrImg) {
                    [weakSelf.qrSpinner stopAnimation:nil];
                    weakSelf.qrPlaceholder.hidden = YES;
                    weakSelf.qrImageView.image = qrImg;
                    weakSelf.qrImageView.hidden = NO;
                }
            } else if ([line hasPrefix:@"PROMPT:MOBILE_CONFIRM:"]) {
                weakSelf.promptMode = 1;
                weakSelf.promptLabel.stringValue = [line substringFromIndex:22];
                [weakSelf.promptSpinner startAnimation:nil];
                [weakSelf updateSheetUI];
                [weakSelf relayoutSheetAnimated:YES];
            } else if ([line hasPrefix:@"PROMPT:GUARD_DEVICE:"] || [line hasPrefix:@"PROMPT:GUARD_EMAIL:"]) {
                NSRange r = [line rangeOfString:@":" options:0 range:NSMakeRange(7, line.length - 7)];
                NSString *msg = (r.location != NSNotFound) ? [line substringFromIndex:r.location + 1] : @"Enter your Steam Guard code:";
                weakSelf.promptMode = 2;
                weakSelf.promptLabel.stringValue = msg;
                weakSelf.guardCodeField.stringValue = @"";
                [weakSelf.promptSpinner stopAnimation:nil];
                [weakSelf updateSheetUI];
                [weakSelf relayoutSheetAnimated:YES];
                [weakSelf.sheetWindow makeFirstResponder:weakSelf.guardCodeField];
            } else if ([line hasPrefix:@"LOG:"]) {
                if (weakSelf.onLogLine) {
                    weakSelf.onLogLine([NSString stringWithFormat:@"[Steam] %@\n", [line substringFromIndex:4]]);
                }
            } else if ([line hasPrefix:@"DONE:"]) {
                donePath = [line substringFromIndex:5];
            } else if ([line hasPrefix:@"ERROR:"]) {
                lastError = [line substringFromIndex:6];
            } else if (line.length > 0 && weakSelf.onLogLine) {
                weakSelf.onLogLine([NSString stringWithFormat:@"[Steam] %@\n", line]);
            }
        }
        if (flushPartial && lineBuf.length > 0) {
            NSString *rem = [lineBuf copy];
            [lineBuf setString:@""];
            if ([rem hasPrefix:@"DONE:"]) {
                donePath = [rem substringFromIndex:5];
            } else if ([rem hasPrefix:@"ERROR:"]) {
                lastError = [rem substringFromIndex:6];
            }
        }
    };

    outPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *data = [fh availableData];
        if (data.length == 0) return;
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!chunk) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            processChunkOnMain(chunk, NO);
        });
    };

    task.terminationHandler = ^(NSTask *finished) {
        outPipe.fileHandleForReading.readabilityHandler = nil;
        NSData *tailData = [outPipe.fileHandleForReading readDataToEndOfFile];
        NSString *tailStr = (tailData.length > 0)
            ? [[NSString alloc] initWithData:tailData encoding:NSUTF8StringEncoding]
            : nil;
        int rc = finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            processChunkOnMain(tailStr, YES);
            weakSelf.isRunning = NO;
            weakSelf.downloadTask = nil;
            weakSelf.stdinPipe = nil;
            [weakSelf.qrSpinner stopAnimation:nil];
            [weakSelf.promptSpinner stopAnimation:nil];
            weakSelf.promptMode = 0;

            if (rc == 0 && donePath.length > 0) {
                [weakSelf setProgressPercent:100.0];
                weakSelf.hasError = NO;
                weakSelf.statusLabel.stringValue = @"Download complete!";
                NSString *finalDir = donePath;
                BOOL isCache = weakSelf.usingDefaultCache;
                void (^cb)(NSString *, BOOL) = weakSelf.onDownloadComplete;
                [weakSelf.parentWindow endSheet:weakSelf.sheetWindow returnCode:NSModalResponseOK];
                if (cb) cb(finalDir, isCache);
            } else if (weakSelf.cancelRequested) {
                [weakSelf setProgressPercent:0.0];
                weakSelf.hasError = NO;
                weakSelf.qrImageView.hidden = YES;
                weakSelf.qrPlaceholder.stringValue = @"Click \"Generate QR Code\" below to sign in with the Steam Mobile App.\n\nRecompetta never sees your Steam password.";
                weakSelf.qrPlaceholder.hidden = NO;
                weakSelf.statusLabel.stringValue = @"Download cancelled. Partial files were kept so you can resume anytime.";
                [weakSelf updateSheetUI];
                [weakSelf relayoutSheetAnimated:YES];
            } else {
                [weakSelf setProgressPercent:0.0];
                weakSelf.hasError = YES;
                weakSelf.qrImageView.hidden = YES;
                weakSelf.qrPlaceholder.stringValue = @"Click \"Retry QR Sign-In\" below to generate a new QR code.\n\nRecompetta never sees your Steam password.";
                weakSelf.qrPlaceholder.hidden = NO;
                weakSelf.statusLabel.stringValue = lastError.length > 0 ? lastError : @"Steam download failed. Open Show Log in the main window for details.";
                [weakSelf updateSheetUI];
                [weakSelf relayoutSheetAnimated:YES];
            }
        });
    };

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        self.isRunning = NO;
        self.downloadTask = nil;
        self.stdinPipe = nil;
        [self.qrSpinner stopAnimation:nil];
        [self setProgressPercent:0.0];
        self.hasError = YES;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Failed to launch Steam downloader: %@", err.localizedDescription];
        [self updateSheetUI];
        [self relayoutSheetAnimated:YES];
        return;
    }

    if (!isQR) {
        NSData *pwData = [[NSString stringWithFormat:@"PASSWORD:%@\n", password] dataUsingEncoding:NSUTF8StringEncoding];
        @try {
            [inPipe.fileHandleForWriting writeData:pwData];
        } @catch (NSException *ex) {
            (void)ex;
        }
        /* Clear password field from memory/UI once sent to helper */
        self.passField.stringValue = @"";
    }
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
@property (nonatomic, strong) NSButton *downloadSteamBtn;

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
@property (nonatomic, strong) SteamDownloadSheetController *steamSheet;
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
    const CGFloat W = 620.0;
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

    const CGFloat steamW = 160.0;
    const CGFloat browseW = 118.0;
    const CGFloat btnGap = 8.0;
    self.gameDirField.frame = NSMakeRect(pad, y - 25.0, innerW - browseW - steamW - btnGap * 2.0, 24.0);
    self.chooseGameBtn.frame = NSMakeRect(pad + innerW - steamW - btnGap - browseW, y - 27.0, browseW, 28.0);
    self.downloadSteamBtn.frame = NSMakeRect(pad + innerW - steamW, y - 27.0, steamW, 28.0);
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

    NSRect initRect = NSMakeRect(0, 0, 620.0, 420.0);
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
    self.sec1Label = [self makeLabel:@"1. Bayonetta Game Files (drag folder, browse, or download from Steam)"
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

    self.downloadSteamBtn = [NSButton buttonWithTitle:@"Download from Steam…" target:self action:@selector(onDownloadFromSteam:)];
    self.downloadSteamBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.downloadSteamBtn];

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
    if (self.steamSheet) {
        [self.steamSheet abortRunningTask];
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
    self.gameDirField.toolTip = path;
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
    self.downloadSteamBtn.enabled = !self.isBuilding;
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

- (void)onDownloadFromSteam:(id)sender {
    (void)sender;
    if (self.isBuilding) return;
    if (!self.steamSheet) {
        self.steamSheet = [[SteamDownloadSheetController alloc] initWithParentWindow:self.window];
        __weak typeof(self) weakSelf = self;
        self.steamSheet.onLogLine = ^(NSString *line) {
            [weakSelf appendLog:line];
        };
        self.steamSheet.onDownloadComplete = ^(NSString *downloadedDir, BOOL isDefaultCache) {
            (void)isDefaultCache;
            weakSelf.builtAppPath = nil;
            [weakSelf acceptGamePath:downloadedDir];
            weakSelf.progressLabel.stringValue = @"Bayonetta downloaded from Steam — ready to build!";
            [weakSelf.window makeKeyAndOrderFront:nil];
        };
    }
    [self.steamSheet presentSheet];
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
    NSString *sourceGameDir = [self.selectedGameDir copy];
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

                /* Clean up the installer's temporary SteamDownload cache once bundled into Recompetta.app */
                NSString *cacheDir = [default_steam_download_dir() stringByStandardizingPath];
                NSString *srcStd = [sourceGameDir stringByStandardizingPath];
                NSString *bundledExe = [destApp stringByAppendingPathComponent:@"Contents/Resources/GameFile/Bayonetta.exe"];
                if (bundleGame && [srcStd isEqualToString:cacheDir] &&
                    [[NSFileManager defaultManager] isReadableFileAtPath:bundledExe]) {
                    NSError *rmErr = nil;
                    if ([[NSFileManager defaultManager] removeItemAtPath:cacheDir error:&rmErr]) {
                        [weakSelf appendLog:@"Cleaned up temporary Steam download cache (game files are bundled inside Recompetta.app).\n"];
                        [weakSelf acceptGamePath:[destApp stringByAppendingPathComponent:@"Contents/Resources/GameFile"]];
                    }
                }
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
