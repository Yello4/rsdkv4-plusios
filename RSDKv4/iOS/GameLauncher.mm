// RSDKv4+ iOS game library ("kinda like Steam, but not really").
//
// Shown before the engine boots. Each game lives in its own folder in the app's Documents folder (visible in the
// Files app as On My iPhone > RSDKv4+):
//
//   Documents/Games/<Game Name>/Data.rsdk     the game's data pack (or a loose Data/ folder)
//   Documents/Games/<Game Name>/mods/         that game's mods (+ modconfig.ini: on/off and load order)
//   Documents/Games/<Game Name>/Scripts/      text scripts, if the game uses them
//   Documents/Games/<Game Name>/saves/        that game's save files
//   Documents/Games/<Game Name>/settings.ini  that game's engine settings
//   Documents/Games/<Game Name>/icon.png, banner.png, logo.png, game.json   library art and name (made in the app)
//
// A Data.rsdk in the root of Documents (how older versions worked) shows up as its own entry and keeps using the root
// folder for saves, mods and settings.
//
// Picking a game sets the engine's game folder and returns; the engine then boots normally. The engine can't be shut
// down and booted again in the same process, so to switch games you close the app (app switcher) and open it again.
//
// Built with ARC (-fobjc-arc, see platforms/iOS.cmake). No game files or art are bundled; default art is drawn here.

#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <vorbis/vorbisfile.h>
#include <string.h>

// Engine-side helpers (RSDKv4/main.cpp). Declared here instead of including RetroEngine.hpp, which pulls in the whole
// engine and doesn't need to meet UIKit.
const char *getDocumentsPath();
void iOSLog(const char *msg, ...);
bool iOSRunGameLauncher(char *outFolder, size_t folderSize, char *outName, size_t nameSize);

// ------------------------------------------------------------------------------------------------------------------
// Model
// ------------------------------------------------------------------------------------------------------------------

typedef NS_ENUM(NSInteger, RLArtKind) { RLArtIcon = 0, RLArtBanner = 1, RLArtLogo = 2 };

static NSString *RLArtFileName(RLArtKind kind)
{
    switch (kind) {
        case RLArtIcon: return @"icon.png";
        case RLArtBanner: return @"banner.png";
        default: return @"logo.png";
    }
}

static NSString *RLArtTitle(RLArtKind kind)
{
    switch (kind) {
        case RLArtIcon: return @"Icon";
        case RLArtBanner: return @"Banner";
        default: return @"Logo";
    }
}

static NSString *RLDocumentsPath(void) { return [NSString stringWithUTF8String:getDocumentsPath()]; }
static NSString *RLGamesPath(void) { return [RLDocumentsPath() stringByAppendingPathComponent:@"Games"]; }

// Case-insensitive child lookup (the iPhone file system is case-sensitive, the Files app makes it easy to mix cases).
static NSString *RLFindChild(NSString *folder, NSString *name, BOOL wantDir)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *child in [fm contentsOfDirectoryAtPath:folder error:nil]) {
        if ([child caseInsensitiveCompare:name] != NSOrderedSame)
            continue;
        BOOL isDir = NO;
        NSString *full = [folder stringByAppendingPathComponent:child];
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir == wantDir)
            return full;
    }
    return nil;
}

@interface RLGame : NSObject
@property (nonatomic, copy) NSString *folder;
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, assign) BOOL isRoot;
@property (nonatomic, copy) NSString *dataDescription; // nil = no game data yet
@property (nonatomic, assign) double lastPlayed;
@property (nonatomic, assign) NSInteger modsTotal;
@property (nonatomic, assign) NSInteger modsOn;
@end

@implementation RLGame

- (NSString *)metaPath { return [self.folder stringByAppendingPathComponent:@"game.json"]; }

- (NSMutableDictionary *)readMeta
{
    NSData *data = [NSData dataWithContentsOfFile:[self metaPath]];
    NSMutableDictionary *meta = nil;
    if (data) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        if ([obj isKindOfClass:[NSDictionary class]])
            meta = [obj mutableCopy];
    }
    return meta ? meta : [NSMutableDictionary dictionary];
}

- (void)writeMeta:(NSDictionary *)meta
{
    NSData *data = [NSJSONSerialization dataWithJSONObject:meta options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:[self metaPath] atomically:YES];
}

- (void)setMetaValue:(id)value forKey:(NSString *)key
{
    NSMutableDictionary *meta = [self readMeta];
    if (value)
        meta[key] = value;
    else
        [meta removeObjectForKey:key];
    [self writeMeta:meta];
}

- (NSString *)artPath:(RLArtKind)kind { return [self.folder stringByAppendingPathComponent:RLArtFileName(kind)]; }

- (NSString *)modsFolderCreating:(BOOL)create
{
    NSString *found = RLFindChild(self.folder, @"mods", YES);
    if (!found && create) {
        found = [self.folder stringByAppendingPathComponent:@"mods"];
        [[NSFileManager defaultManager] createDirectoryAtPath:found withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return found;
}

// Looks for game data the same way the engine does: Data.rsdk (any case), any single .rsdk, or a Data/Game folder.
- (void)scanData
{
    NSFileManager *fm = [NSFileManager defaultManager];
    self.dataDescription = nil;
    NSString *rsdk = RLFindChild(self.folder, @"Data.rsdk", NO);
    if (rsdk) {
        self.dataDescription = @"Data.rsdk";
        return;
    }
    for (NSString *child in [fm contentsOfDirectoryAtPath:self.folder error:nil]) {
        if ([[child pathExtension] caseInsensitiveCompare:@"rsdk"] == NSOrderedSame) {
            self.dataDescription = child;
            return;
        }
    }
    NSString *dataDir = RLFindChild(self.folder, @"Data", YES);
    if (dataDir && RLFindChild(dataDir, @"Game", YES))
        self.dataDescription = @"Data folder";
}

- (void)scanMods
{
    self.modsTotal = 0;
    self.modsOn    = 0;
    NSString *mods = [self modsFolderCreating:NO];
    if (!mods)
        return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet *on  = [NSMutableSet set];
    NSString *cfg     = RLFindChild(mods, @"modconfig.ini", NO);
    NSString *text    = cfg ? [NSString stringWithContentsOfFile:cfg encoding:NSUTF8StringEncoding error:nil] : nil;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSRange eq = [raw rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;
        NSString *key = [[raw substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *val = [[raw substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([val caseInsensitiveCompare:@"true"] == NSOrderedSame || [val isEqualToString:@"1"])
            [on addObject:key];
    }
    for (NSString *child in [fm contentsOfDirectoryAtPath:mods error:nil]) {
        NSString *full = [mods stringByAppendingPathComponent:child];
        if (RLFindChild(full, @"mod.ini", NO)) {
            self.modsTotal++;
            if ([on containsObject:child])
                self.modsOn++;
        }
    }
}

- (void)reload
{
    NSDictionary *meta = [self readMeta];
    NSString *name     = [meta[@"name"] isKindOfClass:[NSString class]] ? meta[@"name"] : nil;
    if (!name.length)
        name = self.isRoot ? @"My Game" : self.folderName;
    self.displayName = name;
    self.lastPlayed  = [meta[@"lastPlayed"] respondsToSelector:@selector(doubleValue)] ? [meta[@"lastPlayed"] doubleValue] : 0;
    [self scanData];
    [self scanMods];
}

@end

static NSArray<RLGame *> *RLScanLibrary(void)
{
    NSFileManager *fm   = [NSFileManager defaultManager];
    NSString *gamesPath = RLGamesPath();
    [fm createDirectoryAtPath:gamesPath withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *readme = [gamesPath stringByAppendingPathComponent:@"How to add games.txt"];
    if (![fm fileExistsAtPath:readme]) {
        NSString *text = @"RSDKv4+ game library\n"
                          "====================\n\n"
                          "Make one folder here per game, named however you like, for example:\n\n"
                          "  Games/Sonic Forever/Data.rsdk\n"
                          "  Games/Sonic Forever/mods/        (that game's mods + modconfig.ini)\n"
                          "  Games/Sonic 2 Absolute/Data.rsdk\n"
                          "  Games/Sonic 2 Absolute/Scripts/  (if the game uses text scripts)\n\n"
                          "Use your own game files; none come with the app.\n"
                          "Each game keeps its own saves (saves/), settings.ini and mods.\n"
                          "Icon, banner, logo and name can be changed in the app (long-press a game or tap its ... button).\n"
                          "To switch games, close the app from the app switcher and open it again.\n";
        [text writeToFile:readme atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    [fm createDirectoryAtPath:[RLDocumentsPath() stringByAppendingPathComponent:@"Launcher"] withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *howTo = [RLDocumentsPath() stringByAppendingPathComponent:@"HOW TO USE.txt"];
    if (![fm fileExistsAtPath:howTo]) {
        NSString *text = @"RSDKv4+ - how to use\n"
                          "=====================\n\n"
                          "GAMES\n"
                          "Make one folder per game in Games/, each with that game's own Data.rsdk (or Data folder):\n"
                          "  Games/Sonic Forever/Data.rsdk\n"
                          "  Games/Sonic Forever/mods/       that game's mods (+ modconfig.ini)\n"
                          "  Games/Sonic 2 Absolute/Data.rsdk\n"
                          "Each game keeps its own saves/ and settings.ini. A Data.rsdk right here (next to this file) also works.\n"
                          "Use your own game files; none come with the app.\n\n"
                          "LIBRARY\n"
                          "Tap a game to play. Long-press it (or tap ...) to rename it, change its icon/banner/logo from Photos or\n"
                          "Files, manage its mods (on/off, order) or import its Data.rsdk.\n"
                          "To switch games, close the app from the app switcher and open it again.\n\n"
                          "LAUNCHER MUSIC\n"
                          "Put one audio file in the Launcher folder (music.ogg / music.mp3 / music.m4a, or any single\n"
                          ".ogg/.mp3/.m4a/.wav such as \"Main Menu.ogg\") and it loops while the library is open.\n"
                          "Or use Settings in the library: Choose Music, Music on/off, Volume, Remove Music.\n"
                          "The music stops before a game starts. No music comes with the app.\n\n"
                          "Problems? Send log.txt from this folder.\n";
        [text writeToFile:howTo atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    NSMutableArray<RLGame *> *games = [NSMutableArray array];

    // older installs: Data.rsdk (or a Data folder) right in Documents
    RLGame *root    = [RLGame new];
    root.folder     = RLDocumentsPath();
    root.folderName = @"RSDKv4+";
    root.isRoot     = YES;
    [root reload];
    if (root.dataDescription)
        [games addObject:root];

    NSArray *children = [[fm contentsOfDirectoryAtPath:gamesPath error:nil] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *child in children) {
        if ([child hasPrefix:@"."])
            continue;
        NSString *full = [gamesPath stringByAppendingPathComponent:child];
        BOOL isDir     = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || !isDir)
            continue;
        RLGame *g    = [RLGame new];
        g.folder     = full;
        g.folderName = child;
        [g reload];
        [games addObject:g];
    }

    [games sortUsingComparator:^NSComparisonResult(RLGame *a, RLGame *b) {
        if (a.lastPlayed != b.lastPlayed)
            return a.lastPlayed > b.lastPlayed ? NSOrderedAscending : NSOrderedDescending;
        return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
    }];
    return games;
}

static NSString *RLSanitizeFolderName(NSString *name)
{
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?*\"<>|"];
    NSString *clean     = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
    clean               = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([clean hasPrefix:@"."])
        clean = [clean substringFromIndex:1];
    return clean.length ? clean : @"New Game";
}

// ------------------------------------------------------------------------------------------------------------------
// Generated default art (nothing copyrighted: colours and the game's own name)
// ------------------------------------------------------------------------------------------------------------------

static UIColor *RLColorForName(NSString *name, CGFloat hueShift, CGFloat brightness)
{
    NSUInteger h = 5381;
    for (NSUInteger i = 0; i < name.length; ++i)
        h = ((h << 5) + h) + [name characterAtIndex:i];
    CGFloat hue = fmod((h % 360) / 360.0 + hueShift, 1.0);
    return [UIColor colorWithHue:hue saturation:0.72 brightness:brightness alpha:1.0];
}

static NSString *RLInitials(NSString *name)
{
    NSMutableString *out = [NSMutableString string];
    for (NSString *word in [name componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]) {
        if (!word.length)
            continue;
        [out appendString:[[word substringToIndex:1] uppercaseString]];
        if (out.length >= 2)
            break;
    }
    return out.length ? out : @"?";
}

static void RLDrawGradient(CGContextRef ctx, CGSize size, UIColor *a, UIColor *b)
{
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSArray *colors       = @[ (__bridge id)a.CGColor, (__bridge id)b.CGColor ];
    CGGradientRef grad    = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    CGContextDrawLinearGradient(ctx, grad, CGPointZero, CGPointMake(size.width, size.height), 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(space);
}

static UIImage *RLDefaultArt(RLArtKind kind, NSString *name)
{
    CGSize size = kind == RLArtIcon ? CGSizeMake(256, 256) : (kind == RLArtBanner ? CGSizeMake(640, 300) : CGSizeMake(640, 200));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale                          = 1;
    format.opaque                         = kind != RLArtLogo;
    UIGraphicsImageRenderer *renderer     = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIColor *c1 = RLColorForName(name, 0.0, 0.85);
    UIColor *c2 = RLColorForName(name, 0.12, 0.45);
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        if (kind == RLArtIcon) {
            RLDrawGradient(ctx, size, c1, c2);
            NSString *initials = RLInitials(name);
            NSDictionary *attr = @{
                NSFontAttributeName : [UIFont systemFontOfSize:112 weight:UIFontWeightHeavy],
                NSForegroundColorAttributeName : [UIColor whiteColor],
            };
            CGSize ts = [initials sizeWithAttributes:attr];
            [initials drawAtPoint:CGPointMake((size.width - ts.width) / 2, (size.height - ts.height) / 2) withAttributes:attr];
        }
        else if (kind == RLArtBanner) {
            RLDrawGradient(ctx, size, c2, c1);
            // speed stripes
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.10].CGColor);
            for (int i = -4; i < 12; ++i) {
                CGFloat x = i * 70;
                CGContextMoveToPoint(ctx, x, size.height);
                CGContextAddLineToPoint(ctx, x + 30, size.height);
                CGContextAddLineToPoint(ctx, x + 30 + size.height * 0.6, 0);
                CGContextAddLineToPoint(ctx, x + size.height * 0.6, 0);
                CGContextClosePath(ctx);
                CGContextFillPath(ctx);
            }
            CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.18].CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(size.width * 0.62, -size.height * 0.35, size.height * 1.3, size.height * 1.3));
        }
        else {
            NSString *title     = [name uppercaseString];
            CGFloat fontSize    = 96;
            NSDictionary *attr  = nil;
            CGSize ts           = CGSizeZero;
            for (; fontSize > 20; fontSize -= 4) {
                attr = @{
                    NSFontAttributeName : [UIFont systemFontOfSize:fontSize weight:UIFontWeightBlack],
                    NSForegroundColorAttributeName : [UIColor whiteColor],
                    NSStrokeColorAttributeName : [UIColor colorWithWhite:0 alpha:0.85],
                    NSStrokeWidthAttributeName : @(-4.0),
                };
                ts = [title sizeWithAttributes:attr];
                if (ts.width <= size.width - 40)
                    break;
            }
            [title drawAtPoint:CGPointMake((size.width - ts.width) / 2, (size.height - ts.height) / 2) withAttributes:attr];
        }
    }];
}

static UIImage *RLLoadArt(RLGame *game, RLArtKind kind, BOOL *isCustom)
{
    UIImage *img = [UIImage imageWithContentsOfFile:[game artPath:kind]];
    if (isCustom)
        *isCustom = img != nil;
    return img ? img : RLDefaultArt(kind, game.displayName);
}

static UIImage *RLScaledImage(UIImage *image, CGFloat maxSide)
{
    CGSize s     = image.size;
    CGFloat side = MAX(s.width, s.height);
    CGFloat k    = side > maxSide ? maxSide / side : 1.0;
    CGSize ns    = CGSizeMake(floor(s.width * k), floor(s.height * k));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale                          = 1;
    format.opaque                         = NO;
    UIGraphicsImageRenderer *renderer     = [[UIGraphicsImageRenderer alloc] initWithSize:ns format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) { [image drawInRect:CGRectMake(0, 0, ns.width, ns.height)]; }];
}

// ------------------------------------------------------------------------------------------------------------------
// Card cell
// ------------------------------------------------------------------------------------------------------------------

@interface RLGameCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *bannerView;
@property (nonatomic, strong) UIImageView *logoView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, copy) void (^onMore)(UIView *sender);
@end

@implementation RLGameCell

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.contentView.backgroundColor     = [UIColor colorWithRed:0.13 green:0.14 blue:0.17 alpha:1];
        self.contentView.layer.cornerRadius  = 14;
        self.contentView.layer.masksToBounds = YES;
        self.layer.shadowColor               = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity             = 0.45;
        self.layer.shadowRadius              = 8;
        self.layer.shadowOffset              = CGSizeMake(0, 4);

        _bannerView               = [UIImageView new];
        _bannerView.contentMode   = UIViewContentModeScaleAspectFill;
        _bannerView.clipsToBounds = YES;
        [self.contentView addSubview:_bannerView];

        _logoView             = [UIImageView new];
        _logoView.contentMode = UIViewContentModeScaleAspectFit;
        [self.contentView addSubview:_logoView];

        _iconView                    = [UIImageView new];
        _iconView.contentMode        = UIViewContentModeScaleAspectFill;
        _iconView.clipsToBounds      = YES;
        _iconView.layer.cornerRadius = 12;
        _iconView.layer.borderWidth  = 2;
        _iconView.layer.borderColor  = [UIColor colorWithRed:0.13 green:0.14 blue:0.17 alpha:1].CGColor;
        [self.contentView addSubview:_iconView];

        _nameLabel           = [UILabel new];
        _nameLabel.font      = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor whiteColor];
        [self.contentView addSubview:_nameLabel];

        _detailLabel           = [UILabel new];
        _detailLabel.font      = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _detailLabel.textColor = [UIColor colorWithWhite:1 alpha:0.6];
        [self.contentView addSubview:_detailLabel];

        _moreButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_moreButton setTitle:@"•••" forState:UIControlStateNormal];
        _moreButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
        _moreButton.tintColor       = [UIColor whiteColor];
        [_moreButton addTarget:self action:@selector(moreTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_moreButton];
    }
    return self;
}

- (void)moreTapped:(UIButton *)sender
{
    if (self.onMore)
        self.onMore(sender);
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGRect b             = self.contentView.bounds;
    CGFloat bannerH      = floor(b.size.height * 0.62);
    self.bannerView.frame = CGRectMake(0, 0, b.size.width, bannerH);
    self.logoView.frame   = CGRectMake(b.size.width * 0.12, bannerH * 0.12, b.size.width * 0.76, bannerH * 0.62);
    CGFloat icon         = 58;
    self.iconView.frame   = CGRectMake(12, bannerH - icon * 0.55, icon, icon);
    CGFloat textX        = 12 + icon + 10;
    self.nameLabel.frame   = CGRectMake(textX, bannerH + 6, b.size.width - textX - 44, 22);
    self.detailLabel.frame = CGRectMake(textX, bannerH + 28, b.size.width - textX - 44, 18);
    self.moreButton.frame  = CGRectMake(b.size.width - 44, bannerH + 4, 40, 40);
    self.layer.shadowPath  = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:14].CGPath;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.97, 0.97) : CGAffineTransformIdentity;
    }];
}

@end

// ------------------------------------------------------------------------------------------------------------------
// Mod manager
// ------------------------------------------------------------------------------------------------------------------

@interface RLMod : NSObject
@property (nonatomic, copy) NSString *folder;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, assign) BOOL active;
@end
@implementation RLMod
@end

@interface RLModsViewController : UITableViewController <UIDocumentPickerDelegate>
@property (nonatomic, strong) RLGame *game;
@property (nonatomic, strong) NSMutableArray<RLMod *> *mods;
@property (nonatomic, copy) NSString *modsPath;
@property (nonatomic, copy) void (^onClose)(void);
@end

@implementation RLModsViewController

static NSString *RLIniValue(NSString *text, NSString *key)
{
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSRange eq = [raw rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;
        NSString *k = [[raw substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([k caseInsensitiveCompare:key] == NSOrderedSame) {
            NSString *v = [[raw substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (v.length >= 2 && [v hasPrefix:@"\""] && [v hasSuffix:@"\""])
                v = [v substringWithRange:NSMakeRange(1, v.length - 2)];
            return v;
        }
    }
    return nil;
}

- (void)loadMods
{
    self.modsPath     = [self.game modsFolderCreating:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<RLMod *> *list = [NSMutableArray array];
    NSMutableDictionary<NSString *, RLMod *> *byFolder = [NSMutableDictionary dictionary];

    NSArray *children = [[fm contentsOfDirectoryAtPath:self.modsPath error:nil] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *child in children) {
        NSString *full = [self.modsPath stringByAppendingPathComponent:child];
        NSString *ini  = RLFindChild(full, @"mod.ini", NO);
        if (!ini)
            continue; // the engine ignores folders without mod.ini
        NSString *text = [NSString stringWithContentsOfFile:ini encoding:NSUTF8StringEncoding error:nil];
        if (!text)
            text = [NSString stringWithContentsOfFile:ini encoding:NSISOLatin1StringEncoding error:nil];
        RLMod *m          = [RLMod new];
        m.folder          = child;
        NSString *name    = RLIniValue(text, @"Name");
        m.name            = name.length ? name : child;
        NSString *author  = RLIniValue(text, @"Author");
        NSString *version = RLIniValue(text, @"Version");
        NSMutableArray *bits = [NSMutableArray array];
        if (author.length)
            [bits addObject:[@"by " stringByAppendingString:author]];
        if (version.length)
            [bits addObject:[@"v" stringByAppendingString:version]];
        if (![m.name isEqualToString:child])
            [bits addObject:[NSString stringWithFormat:@"mods/%@", child]];
        m.detail          = [bits componentsJoinedByString:@" · "];
        byFolder[child]   = m;
    }

    // modconfig.ini lists mods in load order (first = wins when two mods replace the same file)
    NSString *cfg  = RLFindChild(self.modsPath, @"modconfig.ini", NO);
    NSString *text = cfg ? [NSString stringWithContentsOfFile:cfg encoding:NSUTF8StringEncoding error:nil] : nil;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSRange eq = [raw rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;
        NSString *key = [[raw substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *val = [[raw substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        RLMod *m      = byFolder[key];
        if (!m || [list containsObject:m])
            continue;
        m.active = [val caseInsensitiveCompare:@"true"] == NSOrderedSame || [val isEqualToString:@"1"];
        [list addObject:m];
    }
    for (NSString *child in children) {
        RLMod *m = byFolder[child];
        if (m && ![list containsObject:m])
            [list addObject:m];
    }
    self.mods = list;
}

- (void)saveMods
{
    NSMutableString *out = [NSMutableString stringWithString:@"[mods]\n"];
    for (RLMod *m in self.mods)
        [out appendFormat:@"%@=%@\n", m.folder, m.active ? @"true" : @"false"];
    NSString *cfg = RLFindChild(self.modsPath, @"modconfig.ini", NO);
    if (!cfg)
        cfg = [self.modsPath stringByAppendingPathComponent:@"modconfig.ini"];
    [out writeToFile:cfg atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = [NSString stringWithFormat:@"Mods: %@", self.game.displayName];
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)];
    UIBarButtonItem *reorder = [[UIBarButtonItem alloc] initWithTitle:@"Reorder" style:UIBarButtonItemStylePlain target:self action:@selector(toggleReorder)];
    UIBarButtonItem *add     = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addMod)];
    self.navigationItem.rightBarButtonItems = @[ add, reorder ];
    [self loadMods];
}

- (void)done
{
    [self saveMods];
    void (^close)(void) = self.onClose;
    [self dismissViewControllerAnimated:YES completion:^{
        if (close)
            close();
    }];
}

- (void)toggleReorder
{
    [self.tableView setEditing:!self.tableView.editing animated:YES];
    self.navigationItem.rightBarButtonItems[1].title = self.tableView.editing ? @"Done Reordering" : @"Reorder";
}

- (void)addMod
{
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[ @"public.folder" ]
                                                                                                    inMode:UIDocumentPickerModeOpen];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    NSURL *url = urls.firstObject;
    if (!url)
        return;
    BOOL scoped     = [url startAccessingSecurityScopedResource];
    NSString *dest  = [self.modsPath stringByAppendingPathComponent:url.lastPathComponent];
    NSError *error  = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL ok         = NO;
    if ([fm fileExistsAtPath:dest])
        error = [NSError errorWithDomain:@"RSDKv4" code:1 userInfo:@{ NSLocalizedDescriptionKey : @"A mod folder with that name is already here." }];
    else
        ok = [fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&error];
    if (scoped)
        [url stopAccessingSecurityScopedResource];

    if (ok && !RLFindChild(dest, @"mod.ini", NO)) {
        error = [NSError errorWithDomain:@"RSDKv4"
                                    code:2
                                userInfo:@{
                                    NSLocalizedDescriptionKey : @"The folder was copied, but it has no mod.ini, so the engine won't see it as a mod. "
                                                                @"Pick the mod's own folder (the one with mod.ini inside)."
                                }];
    }
    [self saveMods];
    [self loadMods];
    [self.tableView reloadData];
    if (error) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Add mod" message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.mods.count; }

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return [NSString stringWithFormat:@"Mods live in Files > On My iPhone > RSDKv4+ > %@. Mods higher in the list win when two "
                                      @"mods change the same file. Changes apply the next time this game starts.%@",
                                      self.game.isRoot ? @"mods" : [NSString stringWithFormat:@"Games > %@ > mods", self.game.folderName],
                                      self.mods.count ? @"" : @"\n\nNo mods yet: tap + to copy a mod folder (the one with mod.ini) in from Files."];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mod"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"mod"];
    RLMod *m                  = self.mods[indexPath.row];
    cell.textLabel.text       = m.name;
    cell.detailTextLabel.text = m.detail;
    cell.selectionStyle       = UITableViewCellSelectionStyleNone;
    UISwitch *sw              = [UISwitch new];
    sw.on                     = m.active;
    sw.tag                    = indexPath.row;
    [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView        = sw;
    cell.showsReorderControl  = YES;
    return cell;
}

- (void)switchChanged:(UISwitch *)sw
{
    if (sw.tag >= 0 && sw.tag < (NSInteger)self.mods.count)
        self.mods[sw.tag].active = sw.on;
    [self saveMods];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath { return NO; }

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath { return YES; }

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to
{
    RLMod *m = self.mods[from.row];
    [self.mods removeObjectAtIndex:from.row];
    [self.mods insertObject:m atIndex:to.row];
    [self saveMods];
    dispatch_async(dispatch_get_main_queue(), ^{ [self.tableView reloadData]; }); // refresh switch tags
}

@end

// ------------------------------------------------------------------------------------------------------------------
// Launcher background music (user-supplied; nothing is bundled)
//
// Plays whatever audio file is in Documents/Launcher/: music.ogg / music.mp3 / music.m4a first, otherwise any
// .ogg/.mp3/.m4a/.wav there (e.g. "Main Menu.ogg"). mp3/m4a/wav go through AVAudioPlayer. AVAudioPlayer can't read
// Ogg Vorbis, so .ogg is streamed with the engine's libvorbis into an AudioQueue (a few small buffers, never the
// whole file in memory) and loops by seeking back to sample 0, so the loop has no gap.
// Everything is stopped and released before the engine boots.
// ------------------------------------------------------------------------------------------------------------------

static NSString *const RLMusicOnKey     = @"RLLauncherMusicOn";
static NSString *const RLMusicVolumeKey = @"RLLauncherMusicVolume";

static NSString *RLLauncherPath(void) { return [RLDocumentsPath() stringByAppendingPathComponent:@"Launcher"]; }

static NSArray<NSString *> *RLMusicExtensions(void) { return @[ @"ogg", @"mp3", @"m4a", @"wav" ]; }

static NSString *RLFindMusicFile(void)
{
    NSString *dir = RLLauncherPath();
    for (NSString *name in @[ @"music.ogg", @"music.mp3", @"music.m4a" ]) {
        NSString *found = RLFindChild(dir, name, NO);
        if (found)
            return found;
    }
    NSArray *children = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]
        sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *child in children) {
        if ([child hasPrefix:@"."])
            continue;
        if ([RLMusicExtensions() containsObject:[[child pathExtension] lowercaseString]])
            return [dir stringByAppendingPathComponent:child];
    }
    return nil;
}

static BOOL RLMusicOn(void)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d objectForKey:RLMusicOnKey] ? [d boolForKey:RLMusicOnKey] : YES;
}

static float RLMusicVolume(void)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d objectForKey:RLMusicVolumeKey] ? [d floatForKey:RLMusicVolumeKey] : 0.6f;
}

#define RL_OGG_BUFFERS     3
#define RL_OGG_BUFFER_SIZE (64 * 1024)

@interface RLOggStreamer : NSObject {
  @public
    OggVorbis_File vf;
    BOOL vfOpen;
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[RL_OGG_BUFFERS];
    volatile BOOL stopping;
}
- (instancetype)initWithPath:(NSString *)path;
- (BOOL)play;
- (void)setVolume:(float)volume;
- (void)stop;
@end

static void RLOggFill(RLOggStreamer *s, AudioQueueRef q, AudioQueueBufferRef buf)
{
    if (s->stopping || !s->vfOpen)
        return;
    char *out       = (char *)buf->mAudioData;
    UInt32 capacity = buf->mAudioDataBytesCapacity;
    UInt32 filled   = 0;
    int failures    = 0; // damaged pages in a row
    int eofs        = 0; // ends of file in a row without any audio in between
    while (filled < capacity) {
        int section = 0;
        long got    = ov_read(&s->vf, out + filled, (int)(capacity - filled), 0 /* little endian */, 2, 1, &section);
        if (got > 0) {
            filled += (UInt32)got;
            failures = eofs = 0;
        }
        else if (got == 0) {
            // end of the file: jump back to the first sample for a gapless loop
            if (++eofs > 2 || ov_pcm_seek(&s->vf, 0) != 0)
                break;
        }
        else if (++failures > 8) { // a damaged page (OV_HOLE etc.): skip a few, then give up on this buffer
            break;
        }
    }
    if (!filled)
        return; // nothing decodable; let the queue run dry
    buf->mAudioDataByteSize = filled;
    AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

static void RLOggCallback(void *userData, AudioQueueRef q, AudioQueueBufferRef buf)
{
    RLOggFill((__bridge RLOggStreamer *)userData, q, buf);
}

@implementation RLOggStreamer

- (instancetype)initWithPath:(NSString *)path
{
    if ((self = [super init])) {
        if (ov_fopen(path.fileSystemRepresentation, &vf) != 0)
            return nil;
        vfOpen          = YES;
        vorbis_info *vi = ov_info(&vf, -1);
        if (!vi || vi->channels < 1) {
            ov_clear(&vf);
            vfOpen = NO;
            return nil;
        }
        AudioStreamBasicDescription fmt = { 0 };
        fmt.mSampleRate       = vi->rate;
        fmt.mFormatID         = kAudioFormatLinearPCM;
        fmt.mFormatFlags      = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mChannelsPerFrame = (UInt32)vi->channels;
        fmt.mBitsPerChannel   = 16;
        fmt.mBytesPerFrame    = 2 * (UInt32)vi->channels;
        fmt.mFramesPerPacket  = 1;
        fmt.mBytesPerPacket   = fmt.mBytesPerFrame;
        if (AudioQueueNewOutput(&fmt, RLOggCallback, (__bridge void *)self, NULL, NULL, 0, &queue) != noErr) {
            queue = NULL;
            ov_clear(&vf);
            vfOpen = NO;
            return nil;
        }
        for (int i = 0; i < RL_OGG_BUFFERS; ++i)
            AudioQueueAllocateBuffer(queue, RL_OGG_BUFFER_SIZE, &buffers[i]);
    }
    return self;
}

- (BOOL)play
{
    if (!queue)
        return NO;
    for (int i = 0; i < RL_OGG_BUFFERS; ++i)
        if (buffers[i])
            RLOggFill(self, queue, buffers[i]);
    return AudioQueueStart(queue, NULL) == noErr;
}

- (void)resume
{
    if (queue && !stopping)
        AudioQueueStart(queue, NULL);
}

- (void)setVolume:(float)volume
{
    if (queue)
        AudioQueueSetParameter(queue, kAudioQueueParam_Volume, volume);
}

- (void)stop
{
    stopping = YES;
    if (queue) {
        AudioQueueStop(queue, true); // synchronous: no callback runs after this
        AudioQueueDispose(queue, true); // frees the buffers too
        queue = NULL;
    }
    if (vfOpen) {
        ov_clear(&vf);
        vfOpen = NO;
    }
}

- (void)dealloc { [self stop]; }

@end

@interface RLMusic : NSObject
+ (void)start;
+ (void)stopAndRelease;
+ (void)resume;
+ (void)applyVolume;
+ (NSString *)currentFile;
@end

static AVAudioPlayer *gRLPlayer   = nil;
static RLOggStreamer *gRLOgg      = nil;
static NSString *gRLPlayingPath   = nil;

@implementation RLMusic

+ (NSString *)currentFile { return RLFindMusicFile(); }

+ (void)start
{
    [self stopAndRelease];
    if (!RLMusicOn())
        return;
    NSString *path = RLFindMusicFile();
    if (!path)
        return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryAmbient error:nil];
    [session setActive:YES error:nil];

    if ([[[path pathExtension] lowercaseString] isEqualToString:@"ogg"]) {
        gRLOgg = [[RLOggStreamer alloc] initWithPath:path];
        [gRLOgg setVolume:RLMusicVolume()];
        if (!gRLOgg || ![gRLOgg play]) {
            iOSLog("Launcher music: couldn't play '%s' (not Ogg Vorbis?)", path.fileSystemRepresentation);
            [gRLOgg stop];
            gRLOgg = nil;
            return;
        }
    }
    else {
        NSError *error = nil;
        gRLPlayer      = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:&error];
        if (!gRLPlayer) {
            iOSLog("Launcher music: couldn't play '%s': %s", path.fileSystemRepresentation, error.localizedDescription.UTF8String ?: "?");
            return;
        }
        gRLPlayer.numberOfLoops = -1;
        gRLPlayer.volume        = RLMusicVolume();
        [gRLPlayer prepareToPlay];
        [gRLPlayer play];
    }
    gRLPlayingPath = path;
    iOSLog("Launcher music: playing '%s'", path.lastPathComponent.UTF8String);
}

+ (void)resume
{
    if (gRLPlayer && !gRLPlayer.playing)
        [gRLPlayer play];
    if (gRLOgg)
        [gRLOgg resume];
}

+ (void)applyVolume
{
    gRLPlayer.volume = RLMusicVolume();
    [gRLOgg setVolume:RLMusicVolume()];
}

+ (void)stopAndRelease
{
    BOOL hadMusic = gRLPlayer || gRLOgg;
    [gRLPlayer stop];
    gRLPlayer = nil;
    [gRLOgg stop];
    gRLOgg         = nil;
    gRLPlayingPath = nil;
    if (hadMusic)
        [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

@end

// ------------------------------------------------------------------------------------------------------------------
// Launcher settings (music)
// ------------------------------------------------------------------------------------------------------------------

@interface RLSettingsViewController : UITableViewController <UIDocumentPickerDelegate>
@end

@implementation RLSettingsViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"Launcher Settings";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)];
}

- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return 5; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return @"Background music"; }

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return @"Plays in the library only and stops before a game starts. The file lives in Files > On My iPhone > RSDKv4+ > "
           @"Launcher (ogg, mp3, m4a or wav). No music comes with the app.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell     = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    NSString *file            = [RLMusic currentFile];
    cell.selectionStyle       = UITableViewCellSelectionStyleDefault;
    switch (indexPath.row) {
        case 0:
            cell.textLabel.text       = @"Current music";
            cell.detailTextLabel.text = file ? file.lastPathComponent : @"None";
            cell.selectionStyle       = UITableViewCellSelectionStyleNone;
            break;
        case 1:
            cell.textLabel.text      = @"Choose Music…";
            cell.textLabel.textColor = self.view.tintColor;
            break;
        case 2: {
            cell.textLabel.text = @"Music";
            UISwitch *sw        = [UISwitch new];
            sw.on               = RLMusicOn();
            [sw addTarget:self action:@selector(musicToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView  = sw;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
        }
        case 3: {
            cell.textLabel.text = @"Volume";
            UISlider *slider    = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 220, 30)];
            slider.minimumValue = 0;
            slider.maximumValue = 1;
            slider.value        = RLMusicVolume();
            [slider addTarget:self action:@selector(volumeChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView  = slider;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
        }
        default:
            cell.textLabel.text      = @"Remove Music";
            cell.textLabel.textColor = file ? [UIColor systemRedColor] : [UIColor grayColor];
            break;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row == 1) {
        // public.item so .ogg files (which iOS doesn't always tag as audio) can be picked too
        UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[ @"public.audio", @"public.item" ]
                                                                                                    inMode:UIDocumentPickerModeImport];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    }
    else if (indexPath.row == 4 && [RLMusic currentFile]) {
        [RLMusic stopAndRelease];
        [self removeAllMusic];
        [self.tableView reloadData];
    }
}

- (void)removeAllMusic
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir     = RLLauncherPath();
    for (NSString *child in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if ([RLMusicExtensions() containsObject:[[child pathExtension] lowercaseString]])
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:child] error:nil];
    }
}

- (void)musicToggled:(UISwitch *)sw
{
    [[NSUserDefaults standardUserDefaults] setBool:sw.on forKey:RLMusicOnKey];
    if (sw.on)
        [RLMusic start];
    else
        [RLMusic stopAndRelease];
}

- (void)volumeChanged:(UISlider *)slider
{
    [[NSUserDefaults standardUserDefaults] setFloat:slider.value forKey:RLMusicVolumeKey];
    [RLMusic applyVolume];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    NSURL *url = urls.firstObject;
    if (!url)
        return;
    NSString *ext = [[url pathExtension] lowercaseString];
    if (![RLMusicExtensions() containsObject:ext]) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Unsupported file"
                                                                   message:@"Pick an .ogg, .mp3, .m4a or .wav file."
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    [RLMusic stopAndRelease];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:RLLauncherPath() withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tmp  = [RLLauncherPath() stringByAppendingPathComponent:@".incoming"];
    [fm removeItemAtPath:tmp error:nil];
    NSError *error = nil;
    if ([fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:tmp] error:&error]) {
        [self removeAllMusic]; // only one track in the folder, so it is the one that plays
        [fm moveItemAtPath:tmp toPath:[RLLauncherPath() stringByAppendingPathComponent:url.lastPathComponent] error:&error];
    }
    if (scoped)
        [url stopAccessingSecurityScopedResource];
    if (error) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Couldn't copy the music" message:error.localizedDescription
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
    if (!RLMusicOn())
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:RLMusicOnKey];
    [RLMusic start];
    [self.tableView reloadData];
}

@end

// ------------------------------------------------------------------------------------------------------------------
// Library screen
// ------------------------------------------------------------------------------------------------------------------

typedef NS_ENUM(NSInteger, RLPickPurpose) { RLPickArt = 0, RLPickDataPack = 1 };

static BOOL gRLDone            = NO;
static NSString *gRLPickedPath = nil;
static NSString *gRLPickedName = nil;

@interface RLLibraryViewController
    : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIImagePickerControllerDelegate,
                        UINavigationControllerDelegate, UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property (nonatomic, strong) UICollectionView *collection;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSArray<RLGame *> *games;
@property (nonatomic, strong) NSCache *artCache;
@property (nonatomic, strong) RLGame *pendingGame;
@property (nonatomic, assign) RLArtKind pendingArt;
@property (nonatomic, assign) RLPickPurpose pendingPurpose;
@property (nonatomic, assign) CGFloat lastLayoutWidth;
@end

@implementation RLLibraryViewController

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)shouldAutorotate { return YES; }

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.artCache             = [NSCache new];
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:1];
    if (@available(iOS 13.0, *))
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.minimumInteritemSpacing     = 18;
    layout.minimumLineSpacing          = 22;
    layout.headerReferenceSize         = CGSizeMake(10, 78);
    layout.footerReferenceSize         = CGSizeMake(10, 54);
    self.collection = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:layout];
    self.collection.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.collection.backgroundColor  = [UIColor clearColor];
    self.collection.dataSource       = self;
    self.collection.delegate         = self;
    self.collection.alwaysBounceVertical = YES;
    [self.collection registerClass:[RLGameCell class] forCellWithReuseIdentifier:@"game"];
    [self.collection registerClass:[UICollectionReusableView class] forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"header"];
    [self.collection registerClass:[UICollectionReusableView class] forSupplementaryViewOfKind:UICollectionElementKindSectionFooter withReuseIdentifier:@"footer"];
    [self.view addSubview:self.collection];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPress:)];
    [self.collection addGestureRecognizer:lp];

    self.emptyLabel               = [UILabel new];
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.textColor     = [UIColor colorWithWhite:1 alpha:0.7];
    self.emptyLabel.font          = [UIFont systemFontOfSize:15];
    self.emptyLabel.text = @"No games yet.\n\nTap \"+ Add Game\" to make a game and import its Data.rsdk, or in the Files app go to\n"
                           @"On My iPhone > RSDKv4+ > Games, make a folder per game (e.g. \"Sonic Forever\") and put that game's own "
                           @"Data.rsdk inside.\nThen come back here.";
    [self.view addSubview:self.emptyLabel];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reload)
                                                 name:UIApplicationWillEnterForegroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [self reload];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    UIEdgeInsets safe = self.view.safeAreaInsets;
    self.collection.contentInset =
        UIEdgeInsetsMake(0, MAX(safe.left, 20), safe.bottom, MAX(safe.right, 20));
    CGRect b             = self.view.bounds;
    self.emptyLabel.frame = CGRectMake(b.size.width * 0.15, b.size.height * 0.35, b.size.width * 0.7, b.size.height * 0.5);
    if (b.size.width != self.lastLayoutWidth) {
        self.lastLayoutWidth = b.size.width;
        [self.collection.collectionViewLayout invalidateLayout];
    }
}

- (void)reload
{
    self.games = RLScanLibrary();
    [self.artCache removeAllObjects];
    self.emptyLabel.hidden = self.games.count > 0;
    [self.collection reloadData];
}

- (UIImage *)art:(RLArtKind)kind forGame:(RLGame *)g
{
    NSString *key = [NSString stringWithFormat:@"%ld|%@|%@", (long)kind, g.folder, g.displayName];
    UIImage *img  = [self.artCache objectForKey:key];
    if (!img) {
        img = RLLoadArt(g, kind, NULL);
        [self.artCache setObject:img forKey:key];
    }
    return img;
}

// --- collection view ---

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return self.games.count; }

- (CGSize)collectionView:(UICollectionView *)cv layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath
{
    CGFloat avail = cv.bounds.size.width - cv.contentInset.left - cv.contentInset.right;
    NSInteger cols = MAX(1, (NSInteger)floor((avail + 18) / (280 + 18)));
    CGFloat w      = floor((avail - 18 * (cols - 1)) / cols);
    return CGSizeMake(w, floor(w / 1.9 / 0.62)); // the banner (top 62% of the card) comes out about 1.9:1
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath
{
    RLGameCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"game" forIndexPath:indexPath];
    RLGame *g        = self.games[indexPath.item];
    cell.bannerView.image = [self art:RLArtBanner forGame:g];
    cell.logoView.image   = [self art:RLArtLogo forGame:g];
    cell.iconView.image   = [self art:RLArtIcon forGame:g];
    cell.nameLabel.text   = g.displayName;
    NSString *detail      = nil;
    if (!g.dataDescription)
        detail = @"Needs Data.rsdk";
    else if (g.modsTotal)
        detail = [NSString stringWithFormat:@"Ready · %ld of %ld mods on", (long)g.modsOn, (long)g.modsTotal];
    else
        detail = [NSString stringWithFormat:@"Ready · %@", g.dataDescription];
    if (g.isRoot)
        detail = [detail stringByAppendingString:@" · app folder"];
    cell.detailLabel.text      = detail;
    cell.detailLabel.textColor = g.dataDescription ? [UIColor colorWithWhite:1 alpha:0.6] : [UIColor colorWithRed:1 green:0.6 blue:0.4 alpha:1];
    __weak __typeof__(self) weakSelf = self;
    cell.onMore = ^(UIView *sender) { [weakSelf showMenuForGame:g from:sender]; };
    return cell;
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)indexPath
{
    BOOL header = [kind isEqualToString:UICollectionElementKindSectionHeader];
    UICollectionReusableView *v = [cv dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:header ? @"header" : @"footer" forIndexPath:indexPath];
    for (UIView *sub in [v.subviews copy])
        [sub removeFromSuperview];
    CGRect b = v.bounds;
    if (header) {
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 22, b.size.width * 0.5, 40)];
        title.text      = @"Library";
        title.font      = [UIFont systemFontOfSize:32 weight:UIFontWeightHeavy];
        title.textColor = [UIColor whiteColor];
        [v addSubview:title];

        UIButton *help = [UIButton buttonWithType:UIButtonTypeSystem];
        [help setTitle:@"Help" forState:UIControlStateNormal];
        help.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        help.frame           = CGRectMake(b.size.width - 220, 26, 70, 36);

        UIButton *settings = [UIButton buttonWithType:UIButtonTypeSystem];
        [settings setTitle:@"Settings" forState:UIControlStateNormal];
        settings.titleLabel.font  = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        settings.frame            = CGRectMake(b.size.width - 310, 26, 90, 36);
        settings.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [settings addTarget:self action:@selector(showSettings) forControlEvents:UIControlEventTouchUpInside];
        [v addSubview:settings];
        help.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [help addTarget:self action:@selector(showHelp) forControlEvents:UIControlEventTouchUpInside];
        [v addSubview:help];

        UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
        [add setTitle:@"+ Add Game" forState:UIControlStateNormal];
        add.titleLabel.font     = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        add.backgroundColor     = [UIColor colorWithRed:0.20 green:0.45 blue:0.95 alpha:1];
        add.tintColor           = [UIColor whiteColor];
        add.layer.cornerRadius  = 10;
        add.frame               = CGRectMake(b.size.width - 140, 26, 140, 36);
        add.autoresizingMask    = UIViewAutoresizingFlexibleLeftMargin;
        [add addTarget:self action:@selector(addGame) forControlEvents:UIControlEventTouchUpInside];
        [v addSubview:add];
    }
    else {
        UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(0, 8, b.size.width, 40)];
        note.numberOfLines = 2;
        note.font          = [UIFont systemFontOfSize:12];
        note.textColor     = [UIColor colorWithWhite:1 alpha:0.45];
        note.text = @"Tap a game to play. Long-press or tap ••• to rename it, change its art, manage its mods or import its data.\n"
                    @"To switch games later, close RSDKv4+ from the app switcher and open it again.";
        [v addSubview:note];
    }
    return v;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath
{
    [self playGame:self.games[indexPath.item]];
}

- (void)longPress:(UILongPressGestureRecognizer *)gr
{
    if (gr.state != UIGestureRecognizerStateBegan)
        return;
    NSIndexPath *ip = [self.collection indexPathForItemAtPoint:[gr locationInView:self.collection]];
    if (!ip)
        return;
    UICollectionViewCell *cell = [self.collection cellForItemAtIndexPath:ip];
    [self showMenuForGame:self.games[ip.item] from:cell ? cell : self.collection];
}

// --- actions ---

- (void)alert:(NSString *)title message:(NSString *)message
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)playGame:(RLGame *)g
{
    if (!g.dataDescription) {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:@"No game data yet"
                             message:[NSString stringWithFormat:@"Put this game's own Data.rsdk (or its Data folder) in Files > On My iPhone > "
                                                                @"RSDKv4+ > Games > %@, or import it now.",
                                                                g.folderName]
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Import Data.rsdk…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) { [self importDataForGame:g]; }]];
        [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    [g setMetaValue:@([[NSDate date] timeIntervalSince1970]) forKey:@"lastPlayed"];
    gRLPickedPath = g.folder;
    gRLPickedName = g.displayName;
    gRLDone       = YES;
}

- (void)showMenuForGame:(RLGame *)g from:(UIView *)sender
{
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:g.displayName
                                                                   message:g.isRoot ? @"Files > On My iPhone > RSDKv4+"
                                                                                    : [NSString stringWithFormat:@"Files > On My iPhone > RSDKv4+ > Games > %@", g.folderName]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    if (g.dataDescription)
        [sheet addAction:[UIAlertAction actionWithTitle:@"Play" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self playGame:g]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Rename…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self renameGame:g]; }]];
    for (NSInteger k = RLArtIcon; k <= RLArtLogo; ++k) {
        RLArtKind kind = (RLArtKind)k;
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Change %@…", RLArtTitle(kind)]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) { [self chooseArt:kind forGame:g from:sender]; }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Mods (%ld)…", (long)g.modsTotal]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self showModsForGame:g]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:g.dataDescription ? @"Replace Data.rsdk…" : @"Import Data.rsdk…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self importDataForGame:g]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)renameGame:(RLGame *)g
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Rename"
                                                               message:@"The name shown in the library. The folder in Files keeps its name."
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text                   = g.displayName;
        tf.clearButtonMode        = UITextFieldViewModeWhileEditing;
        tf.autocapitalizationType = UITextAutocapitalizationTypeWords;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakA = a;
    [a addAction:[UIAlertAction actionWithTitle:@"Save"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
                                            NSString *name = [weakA.textFields.firstObject.text
                                                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                            [g setMetaValue:name.length ? name : nil forKey:@"name"];
                                            [self reload];
                                        }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)chooseArt:(RLArtKind)kind forGame:(RLGame *)g from:(UIView *)sender
{
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"%@ for %@", RLArtTitle(kind), g.displayName]
                                                                   message:kind == RLArtBanner ? @"Wide pictures work best (about 2:1)."
                                                                          : kind == RLArtIcon ? @"Square pictures work best."
                                                                                              : @"A PNG with a transparent background works best."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"From Photos"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self pickPhotoForArt:kind game:g from:sender]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"From Files"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                self.pendingGame    = g;
                                                self.pendingArt     = kind;
                                                self.pendingPurpose = RLPickArt;
                                                UIDocumentPickerViewController *p =
                                                    [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[ @"public.image" ]
                                                                                                           inMode:UIDocumentPickerModeImport];
                                                p.delegate = self;
                                                [self presentViewController:p animated:YES completion:nil];
                                            }]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:[g artPath:kind]]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Use Generated Art"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) {
                                                    [[NSFileManager defaultManager] removeItemAtPath:[g artPath:kind] error:nil];
                                                    [self reload];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)pickPhotoForArt:(RLArtKind)kind game:(RLGame *)g from:(UIView *)sender
{
    self.pendingGame    = g;
    self.pendingArt     = kind;
    self.pendingPurpose = RLPickArt;
    if (@available(iOS 14.0, *)) {
        PHPickerConfiguration *config = [PHPickerConfiguration new];
        config.filter                 = [PHPickerFilter imagesFilter];
        config.selectionLimit         = 1;
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
        picker.delegate                = self;
        [self presentViewController:picker animated:YES completion:nil];
    }
    else {
        UIImagePickerController *picker = [UIImagePickerController new];
        picker.sourceType               = UIImagePickerControllerSourceTypePhotoLibrary;
        picker.delegate                 = self;
        picker.modalPresentationStyle   = UIModalPresentationPopover;
        picker.popoverPresentationController.sourceView = sender;
        picker.popoverPresentationController.sourceRect = sender.bounds;
        [self presentViewController:picker animated:YES completion:nil];
    }
}

- (void)saveArt:(UIImage *)image
{
    RLGame *g = self.pendingGame;
    if (!g || !image)
        return;
    CGFloat maxSide = self.pendingArt == RLArtIcon ? 512 : 1280;
    NSData *png     = UIImagePNGRepresentation(RLScaledImage(image, maxSide));
    if (![png writeToFile:[g artPath:self.pendingArt] atomically:YES])
        [self alert:@"Couldn't save the picture" message:@"The game's folder couldn't be written to."];
    // make sure game.json exists so the folder is recognisably a library entry
    if (![[NSFileManager defaultManager] fileExistsAtPath:[g metaPath]])
        [g setMetaValue:g.displayName forKey:@"name"];
    [self reload];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results API_AVAILABLE(ios(14))
{
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider || ![provider canLoadObjectOfClass:[UIImage class]])
        return;
    [provider loadObjectOfClass:[UIImage class]
              completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
                  dispatch_async(dispatch_get_main_queue(), ^{
                      if ([(NSObject *)object isKindOfClass:[UIImage class]])
                          [self saveArt:(UIImage *)object];
                      else
                          [self alert:@"Couldn't load the picture" message:error.localizedDescription ?: @"Unknown error."];
                  });
              }];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info
{
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{ [self saveArt:image]; }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker { [picker dismissViewControllerAnimated:YES completion:nil]; }

- (void)importDataForGame:(RLGame *)g
{
    self.pendingGame    = g;
    self.pendingPurpose = RLPickDataPack;
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[ @"public.item", @"public.data" ]
                                                                                                inMode:UIDocumentPickerModeImport];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    NSURL *url = urls.firstObject;
    RLGame *g  = self.pendingGame;
    if (!url || !g)
        return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    if (self.pendingPurpose == RLPickArt) {
        UIImage *image = [UIImage imageWithData:[NSData dataWithContentsOfURL:url]];
        if (image)
            [self saveArt:image];
        else
            [self alert:@"Not a picture" message:@"That file couldn't be opened as an image."];
    }
    else {
        // quick sanity check: RSDKv4 packs start with "RSDKvB"
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
        NSData *head     = [fh readDataOfLength:6];
        [fh closeFile];
        NSString *sig = head ? [[NSString alloc] initWithData:head encoding:NSASCIIStringEncoding] : nil;
        if (![sig isEqualToString:@"RSDKvB"]) {
            [self alert:@"That isn't an RSDKv4 Data.rsdk"
                message:[sig hasPrefix:@"RSDKv"] ? @"It looks like an RSDKv5 pack (Sonic Origins / Mania), which this engine can't read."
                                                 : @"Pick the game's Data.rsdk file (unzip it first if it's in a .zip)."];
        }
        else {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *existing = RLFindChild(g.folder, @"Data.rsdk", NO);
            NSString *dest     = [g.folder stringByAppendingPathComponent:@"Data.rsdk"];
            NSString *tmp      = [g.folder stringByAppendingPathComponent:@".Data.rsdk.importing"];
            [fm removeItemAtPath:tmp error:nil];
            NSError *error = nil;
            if ([fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:tmp] error:&error]) {
                if (existing)
                    [fm removeItemAtPath:existing error:nil];
                [fm moveItemAtPath:tmp toPath:dest error:&error];
            }
            if (error)
                [self alert:@"Import failed" message:error.localizedDescription];
            [self reload];
        }
    }
    if (scoped)
        [url stopAccessingSecurityScopedResource];
}

- (void)showModsForGame:(RLGame *)g
{
    RLModsViewController *mods = [[RLModsViewController alloc] initWithStyle:UITableViewStyleGrouped];
    mods.game                  = g;
    __weak __typeof__(self) weakSelf = self;
    mods.onClose = ^{ [weakSelf reload]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:mods];
    nav.modalPresentationStyle  = UIModalPresentationFormSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)addGame
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Add a game"
                                                               message:@"Makes a folder in Files > On My iPhone > RSDKv4+ > Games for this game's "
                                                                       @"Data.rsdk, mods and saves."
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder            = @"Game name, e.g. Sonic Forever";
        tf.autocapitalizationType = UITextAutocapitalizationTypeWords;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakA = a;
    [a addAction:[UIAlertAction actionWithTitle:@"Create"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
                                            NSString *typed = weakA.textFields.firstObject.text ?: @"";
                                            NSString *base  = RLSanitizeFolderName(typed);
                                            NSString *folder = [RLGamesPath() stringByAppendingPathComponent:base];
                                            NSFileManager *fm = [NSFileManager defaultManager];
                                            for (int n = 2; [fm fileExistsAtPath:folder]; ++n)
                                                folder = [RLGamesPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d", base, n]];
                                            [fm createDirectoryAtPath:[folder stringByAppendingPathComponent:@"mods"] withIntermediateDirectories:YES attributes:nil error:nil];
                                            [fm createDirectoryAtPath:[folder stringByAppendingPathComponent:@"saves"] withIntermediateDirectories:YES attributes:nil error:nil];
                                            RLGame *g    = [RLGame new];
                                            g.folder     = folder;
                                            g.folderName = folder.lastPathComponent;
                                            [g setMetaValue:typed.length ? typed : g.folderName forKey:@"name"];
                                            [g reload];
                                            [self reload];
                                            [self importDataForGame:g];
                                        }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)showSettings
{
    RLSettingsViewController *settings = [[RLSettingsViewController alloc] initWithStyle:UITableViewStyleGrouped];
    UINavigationController *nav        = [[UINavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle         = UIModalPresentationFormSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)appDidBecomeActive { [RLMusic resume]; }

- (void)showHelp
{
    [self alert:@"Game library"
        message:@"Each game has its own folder in Files > On My iPhone > RSDKv4+ > Games:\n\n"
                @"Games/<Name>/Data.rsdk (or a Data folder)\n"
                @"Games/<Name>/mods (+ modconfig.ini)\n"
                @"Games/<Name>/Scripts (if the game uses them)\n"
                @"Games/<Name>/saves and settings.ini\n"
                @"Games/<Name>/icon.png, banner.png, logo.png, game.json\n\n"
                @"A Data.rsdk in the RSDKv4+ folder itself still works and shows as its own entry.\n\n"
                @"Use your own game files; none come with the app.\n\n"
                @"Launcher music: Settings > Choose Music, or put one .ogg/.mp3/.m4a/.wav in On My iPhone > RSDKv4+ > Launcher.\n\n"
                @"The engine can only boot one game per launch: to switch, close RSDKv4+ from the app switcher and open it again.\n\n"
                @"Problems? log.txt is in On My iPhone > RSDKv4+."];
}

@end

// ------------------------------------------------------------------------------------------------------------------
// Entry point, called from main() before Engine.Init()
// ------------------------------------------------------------------------------------------------------------------

bool iOSRunGameLauncher(char *outFolder, size_t folderSize, char *outName, size_t nameSize)
{
    @autoreleasepool {
        gRLDone       = NO;
        gRLPickedPath = nil;
        gRLPickedName = nil;

        UIWindow *window          = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        window.windowLevel        = UIWindowLevelNormal + 1; // above SDL's launch screen window while it fades out
        window.backgroundColor    = [UIColor blackColor];
        RLLibraryViewController *vc = [RLLibraryViewController new];
        window.rootViewController = vc;
        [window makeKeyAndVisible];
        iOSLog("Game library shown");
        [RLMusic start];

        // SDL calls main() from inside the app's run loop, so run it here until a game is picked.
        while (!gRLDone) {
            @autoreleasepool {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
            }
        }

        // the engine gets the audio hardware to itself
        [RLMusic stopAndRelease];
        [[NSNotificationCenter defaultCenter] removeObserver:vc];

        if (vc.presentedViewController)
            [vc dismissViewControllerAnimated:NO completion:nil];
        window.hidden             = YES;
        window.rootViewController = nil;
        window                    = nil;
        // let UIKit tear the window down before SDL makes its own
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);

        if (!gRLPickedPath.length)
            return false;
        snprintf(outFolder, folderSize, "%s", gRLPickedPath.fileSystemRepresentation);
        snprintf(outName, nameSize, "%s", gRLPickedName.length ? gRLPickedName.UTF8String : "Game");
        return true;
    }
}
