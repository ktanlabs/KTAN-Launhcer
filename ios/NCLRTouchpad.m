#import "NCLRTouchpad.h"
#import "NCLRLocalization.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <stdint.h>
#import <string.h>

typedef NSDictionary<NSString *, id> NCLRTouchpadRecord;
typedef NSDictionary<NSString *, NSArray<NCLRTouchpadRecord *> *> NCLRTouchpadLayouts;

static NSString *const NCLRTouchpadChanged = @"NCLRTouchpadChanged";
static NSString *const NCLRTouchpadWorld = @"world";
static NSString *const NCLRTouchpadChat = @"chat";
static NSString *const NCLRShowInKeyboardMouseMode = @"showInKeyboardMouseMode";
// Menu scenes use one stable Escape row. Its artwork is built in, so the row
// stays localisable and editable without copying a 15x15 official PNG.
static NSString *const NCLRDefaultMenuClose = @"escape";
static NSString *const NCLRLegacyMenuKeyboard = @"keyboard";
static NSString *const NCLRDefaultsVersionKey = @"defaultsVersion";
static const NSInteger NCLRMenuDefaultsVersion = 4;
static const NSUInteger NCLRTouchpadMaxPNGBytes = 20 * 1024 * 1024;
static const CGFloat NCLRTouchpadMinSize = 0.045;
static const CGFloat NCLRTouchpadMaxSize = 0.90;
static const CGFloat NCLRTouchpadMinimumOpacity = 0.15;
static const CGFloat NCLRTouchpadMinimumSensitivity = 0.5;
static const CGFloat NCLRTouchpadMaximumSensitivity = 2.0;

static NSArray<NSString *> *NCLRTouchpadScenes(void) {
    return @[NCLRTouchpadWorld, @"inventory", @"pause", NCLRTouchpadChat];
}

NSArray<NSString *> *NCLRTouchpadSceneTitles(void) {
    return @[NCLRL(@"游戏内"), NCLRL(@"背包"), NCLRL(@"暂停菜单"), NCLRL(@"聊天界面")];
}

NSArray<NSString *> *NCLRTouchpadSceneIdentifiers(void) {
    return NCLRTouchpadScenes();
}

static CGFloat NCLRTouchpadClamp(CGFloat value, CGFloat lower, CGFloat upper) {
    return MIN(MAX(value, lower), upper);
}

static NSString *NCLRTouchpadString(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static CGFloat NCLRTouchpadNumber(id value, CGFloat fallback) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return fallback;
    CGFloat number = [value doubleValue];
    return isfinite(number) ? number : fallback;
}

// A control without its own opacity keeps 100%; the touchpad-level value
// scales everything once on top of it. Zero stays visible enough to edit.
static CGFloat NCLRTouchpadOpacity(id value) {
    return NCLRTouchpadClamp(NCLRTouchpadNumber(value, 1.0),
                             NCLRTouchpadMinimumOpacity, 1.0);
}

static CGFloat NCLRTouchpadSensitivity(id value) {
    return NCLRTouchpadClamp(NCLRTouchpadNumber(value, 1.0),
                             NCLRTouchpadMinimumSensitivity,
                             NCLRTouchpadMaximumSensitivity);
}

static NSString *NCLRTouchpadBackgroundName(id value) {
    NSString *name = NCLRTouchpadString(value);
    if (name.length != 40 || ![name hasSuffix:@".png"]) return nil;
    NSString *stem = [name stringByDeletingPathExtension];
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:stem];
    return uuid && [uuid.UUIDString caseInsensitiveCompare:stem] == NSOrderedSame ? name : nil;
}

// Built-in artwork travels with the launcher and the renderer; only user
// imports live in Documents/touchpad-backgrounds.
static BOOL NCLRTouchpadBuiltinBackground(NSString *name) {
    return [name hasPrefix:@"native_so/"] || [name hasPrefix:@"starling_open_source/"] ||
        [name hasPrefix:@"01_button_background/"] || [name hasPrefix:@"02_action_glyphs/"] ||
        [name hasPrefix:@"03_joystick/"] || [name hasPrefix:@"04_dpad/"] ||
        [name hasPrefix:@"05_movement_extras/"] || [name hasPrefix:@"07_ui_misc/"];
}

typedef struct {
    __unsafe_unretained NSString *identifier;
    __unsafe_unretained NSString *label;
    __unsafe_unretained NSString *sprite;
    __unsafe_unretained NSString *symbol;
    CGFloat x, y, width, height;
} NCLRTouchpadControl;

static const NCLRTouchpadControl NCLRTouchpadWorldControls[] = {
    {@"move",        @"移动",     nil,                                      @"move.3d",       0.14, 0.74, 0.48, 0.48},
    {@"sprint",      @"疾跑",     @"02_action_glyphs/sprint",               @"figure.run",    0.30, 0.90, 0.16, 0.16},
    {@"jump",        @"跳跃",     @"02_action_glyphs/jump",                 @"arrow.up",      0.86, 0.78, 0.16, 0.16},
    {@"sneak",       @"潜行",     @"02_action_glyphs/sneak",                @"arrow.down",    0.72, 0.88, 0.09, 0.09},
    {@"attack",      @"攻击",     @"02_action_glyphs/attack",               @"scope",         0.86, 0.61, 0.16, 0.16},
    {@"use",         @"使用",     @"02_action_glyphs/interact",             @"hand.point.up", 0.86, 0.45, 0.16, 0.16},
    {@"pause",       @"暂停",     @"native_so/menu",                       @"pause.fill",    0.42, 0.05, 0.075, 0.075},
    {@"chat",        @"聊天",     @"native_so/chat",                       @"bubble.left",   0.46, 0.05, 0.075, 0.075},
    {@"settings",    @"隐藏界面", @"native_so/hide_ui",                    @"eye.slash",     0.50, 0.05, 0.075, 0.075},
    {@"debug",       @"调试信息", @"native_so/debug",                      @"info",          0.54, 0.05, 0.075, 0.075},
    {@"perspective", @"切换视角", @"native_so/perspective",                @"camera",        0.58, 0.05, 0.075, 0.075},
    {@"inventory",   @"背包",     @"07_ui_misc/more-dots",                 @"ellipsis",      0.73, 0.95, 0.075, 0.075},
    {@"offhand",     @"切换副手", @"starling_open_source/offhand",         @"arrow.left.arrow.right", 0.80, 0.96, 0.075, 0.075},
    {@"keyboard",    @"键盘",     @"native_so/keyboard",                  @"keyboard",      0.056, 0.056, 0.075, 0.075},
    {@"shield",      @"举盾",     @"starling_open_source/custom_shield",   @"shield",        0.92, 0.36, 0.12, 0.12},
};

static const NCLRTouchpadControl NCLRTouchpadMenuControls[] = {
    {@"escape", @"官方 Esc", @"native_so/esc", nil, 0.958573, 0.073784, 0.088119, 0.090996},
};

static const NCLRTouchpadControl *NCLRTouchpadControls(NSString *scene, NSUInteger *count) {
    if ([scene isEqualToString:NCLRTouchpadWorld]) {
        *count = sizeof(NCLRTouchpadWorldControls) / sizeof(NCLRTouchpadWorldControls[0]);
        return NCLRTouchpadWorldControls;
    }
    if ([scene isEqualToString:NCLRTouchpadChat]) {
        *count = 0;
        return NULL;
    }
    *count = sizeof(NCLRTouchpadMenuControls) / sizeof(NCLRTouchpadMenuControls[0]);
    return NCLRTouchpadMenuControls;
}

static const NCLRTouchpadControl *NCLRTouchpadFindControl(NSString *scene, NSString *identifier) {
    NSUInteger count;
    const NCLRTouchpadControl *controls = NCLRTouchpadControls(scene, &count);
    for (NSUInteger index = 0; index < count; index++) {
        if ([controls[index].identifier isEqualToString:identifier]) return &controls[index];
    }
    return NULL;
}

static NSString *NCLRTouchpadTrim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSError *NCLRTouchpadError(NSString *description) {
    return [NSError errorWithDomain:@"NCLRTouchpad" code:1
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSString *NCLRKeyAlias(NSString *value);
static NSArray<NCLRTouchpadRecord *> *NCLRTouchpadDefaultChatRecords(void) {
    return @[
        @{@"id": @"custom-8cc7cd22-311f-44ee-b66c-71114804e68a", @"key": @"keyboard",
          @"label": @"键盘", @"background": @"native_so/keyboard.png", @"trigger": @"tap",
          @"x": @0.74, @"y": @0.15, @"width": @0.075, @"height": @0.075, @"opacity": @1.0},
        @{@"id": @"custom-1fbba535-a2c2-4ce0-95af-544c58258541", @"key": @"Esc",
          @"label": @"退出聊天", @"background": @"native_so/esc.png", @"trigger": @"tap",
          @"x": @0.87, @"y": @0.15, @"width": @0.075, @"height": @0.075, @"opacity": @1.0},
    ];
}

static BOOL NCLRTouchpadMenuEscape(NSString *identifier);

static NSArray<NSString *> *NCLRTouchpadNormalizeKeys(id value) {
    if (![value isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)value) {
        NSString *key = NCLRTouchpadTrim(NCLRTouchpadString(item));
        if (!key.length) continue;
        NSString *alias = NCLRKeyAlias(key);
        if (![seen containsObject:alias]) {
            [seen addObject:alias];
            [keys addObject:key];
        }
    }
    return keys.count ? [keys copy] : nil;
}

static NCLRTouchpadRecord *NCLRTouchpadNormalizeRecord(NSString *scene, id value) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *input = value;
    NSString *identifier = NCLRTouchpadString(input[@"id"]);
    const NCLRTouchpadControl *factory = NCLRTouchpadFindControl(scene, identifier);
    NSString *key = nil;
    NSArray<NSString *> *keys = nil;
    if (!factory) {
        if (![identifier hasPrefix:@"custom-"] || identifier.length != 43 ||
            ![[NSUUID alloc] initWithUUIDString:[identifier substringFromIndex:7]]) return nil;
        keys = NCLRTouchpadNormalizeKeys(input[@"keys"]);
        key = keys.firstObject ?: NCLRTouchpadTrim(NCLRTouchpadString(input[@"key"]));
        if (key.length == 0) return nil;
    }

    NSString *rawBackground = key ? NCLRTouchpadString(input[@"background"]) : nil;
    NSString *background = NCLRTouchpadBackgroundName(rawBackground);
    BOOL builtin = rawBackground.length > 0 && NCLRTouchpadBuiltinBackground(rawBackground);
    CGFloat minimum = background ? 0.00001 : NCLRTouchpadMinSize;
    CGFloat width = NCLRTouchpadClamp(NCLRTouchpadNumber(input[@"width"], factory ? factory->width : 0.14),
                                    minimum, NCLRTouchpadMaxSize);
    CGFloat height = NCLRTouchpadClamp(NCLRTouchpadNumber(input[@"height"], factory ? factory->height : 0.14),
                                     minimum, NCLRTouchpadMaxSize);
    if ([identifier isEqualToString:@"move"]) height = width;
    NSMutableDictionary *record = [@{
        @"id": identifier,
        @"x": @(NCLRTouchpadClamp(NCLRTouchpadNumber(input[@"x"], factory ? factory->x : 0.5), 0, 1)),
        @"y": @(NCLRTouchpadClamp(NCLRTouchpadNumber(input[@"y"], factory ? factory->y : 0.5), 0, 1)),
        @"width": @(width), @"height": @(height), @"opacity": @(NCLRTouchpadOpacity(input[@"opacity"]))
    } mutableCopy];
    id hardwareVisibility = input[NCLRShowInKeyboardMouseMode];
    if (hardwareVisibility && CFGetTypeID((__bridge CFTypeRef)hardwareVisibility) == CFBooleanGetTypeID()) {
        record[NCLRShowInKeyboardMouseMode] = hardwareVisibility;
    }
    NSString *trigger = NCLRTouchpadString(input[@"trigger"]);
    if ([identifier isEqualToString:@"sprint"] && [@[@"hold", @"tap"] containsObject:trigger ?: @""]) {
        record[@"trigger"] = trigger;
    }
    if (key) {
        record[@"key"] = key;
        if (keys.count) record[@"keys"] = keys;
        NSString *label = NCLRTouchpadTrim(NCLRTouchpadString(input[@"label"]));
        if (label.length) record[@"label"] = label;
        if (background) record[@"background"] = background;
        else if (builtin) record[@"background"] = rawBackground;
        if ([@[@"tap", @"hold", @"repeat"] containsObject:trigger ?: @""]) record[@"trigger"] = trigger;
        if (input[@"swipe"] && CFGetTypeID((__bridge CFTypeRef)input[@"swipe"]) == CFBooleanGetTypeID()) {
            record[@"swipe"] = input[@"swipe"];
        }
    }
    return [record copy];
}

static NCLRTouchpadRecord *NCLRTouchpadDefaultMenuRecord(void) {
    return @{
        @"id": NCLRDefaultMenuClose,
        @"x": @0.958573, @"y": @0.073784, @"width": @0.088119, @"height": @0.090996,
    };
}

static BOOL NCLRTouchpadMenuEscape(NSString *identifier) {
    return [identifier isEqualToString:NCLRDefaultMenuClose];
}

static NCLRTouchpadRecord *NCLRTouchpadMenuEscapeRecord(NSArray<NCLRTouchpadRecord *> *records) {
    for (NCLRTouchpadRecord *record in records) {
        if (NCLRTouchpadMenuEscape(record[@"id"]) ||
            ([NCLRKeyAlias(record[@"key"]) isEqualToString:@"esc"] && [record[@"keys"] count] <= 1)) {
            return record;
        }
    }
    return nil;
}

static NSArray<NCLRTouchpadRecord *> *NCLRTouchpadMenuWithDefault(NSArray<NCLRTouchpadRecord *> *records) {
    NSMutableArray<NCLRTouchpadRecord *> *updated = [NSMutableArray array];
    NCLRTouchpadRecord *escape = NCLRTouchpadMenuEscapeRecord(records);
    for (NCLRTouchpadRecord *record in records) {
        // v4 migrates the editable X to the built-in Esc. Its position and
        // size remain the user's; another custom Esc is the same control.
        BOOL isEscape = NCLRTouchpadMenuEscape(record[@"id"]) ||
            ([NCLRKeyAlias(record[@"key"]) isEqualToString:@"esc"] && [record[@"keys"] count] <= 1);
        if (isEscape && escape == record) {
            NSMutableDictionary *official = [record mutableCopy];
            official[@"id"] = NCLRDefaultMenuClose;
            [official removeObjectForKey:@"key"];
            [official removeObjectForKey:@"keys"];
            [official removeObjectForKey:@"label"];
            [official removeObjectForKey:@"background"];
            escape = [official copy];
        } else if (!isEscape) {
            [updated addObject:record];
        }
    }
    return [@[escape ?: NCLRTouchpadDefaultMenuRecord()] arrayByAddingObjectsFromArray:updated];
}

static BOOL NCLRTouchpadLegacyMenuValue(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    NSString *identifier = NCLRTouchpadString(((NSDictionary *)value)[@"id"]);
    BOOL oldEscape = [identifier isEqualToString:@"escape"] && !((NSDictionary *)value)[@"key"];
    return oldEscape || [identifier isEqualToString:NCLRLegacyMenuKeyboard];
}

static NSSet<NSString *> *NCLRTouchpadBackgrounds(NCLRTouchpadLayouts *layouts) {
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (NSArray<NCLRTouchpadRecord *> *records in layouts.allValues) {
        for (NCLRTouchpadRecord *record in records) {
            NSString *name = NCLRTouchpadBackgroundName(record[@"background"]);
            if (name) [names addObject:name];
        }
    }
    return names;
}

static BOOL NCLRTouchpadCheckPath(NSString *path, NSFileAttributeType type, NSError **error) {
    NSError *readError = nil;
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:&readError];
    if ([attributes[NSFileType] isEqualToString:type]) return YES;
    if (error) *error = readError ?: NCLRTouchpadError(NCLRL(@"触控板文件路径无效。"));
    return NO;
}

static uint32_t NCLRTouchpadPNGInteger(const uint8_t *bytes) {
    return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
           ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static UIImage *NCLRTouchpadPNGImage(NSData *data) {
    if (data.length < 45 || data.length > NCLRTouchpadMaxPNGBytes) return nil;
    const uint8_t *bytes = data.bytes;
    static const uint8_t signature[] = {137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82};
    if (memcmp(bytes, signature, sizeof(signature)) != 0) return nil;
    uint32_t width = NCLRTouchpadPNGInteger(bytes + 16), height = NCLRTouchpadPNGInteger(bytes + 20);
    if (!width || !height || width > 2048 || height > 2048 || width * height > 4 * 1024 * 1024) return nil;
    UIImage *image = [UIImage imageWithData:data scale:1];
    if (!image.CGImage || CGImageGetWidth(image.CGImage) != width ||
        CGImageGetHeight(image.CGImage) != height) return nil;
    return image;
}

static NSData *NCLRTouchpadReadImage(NSURL *url, NSError **error) {
    NSNumber *regular = nil;
    NSNumber *size = nil;
    if (![url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:error]) return nil;
    if (!regular.boolValue) {
        if (error) *error = NCLRTouchpadError(NCLRL(@"请选择图像文件。"));
        return nil;
    }
    if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:error]) return nil;
    if (size.unsignedLongLongValue > NCLRTouchpadMaxPNGBytes) {
        if (error) *error = NCLRTouchpadError(NCLRL(@"图像文件不能超过 20 MB。"));
        return nil;
    }
    return [NSData dataWithContentsOfURL:url options:0 error:error];
}

@interface NCLRTouchpadProfile ()
@property (nonatomic, copy) NSString *documentsDirectory;
@property (nonatomic, copy) NCLRTouchpadLayouts *layouts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *sceneOpacities;
@property (nonatomic, strong) NSError *loadError;
@property (nonatomic) BOOL needsSave;
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *backgroundCache;
- (UIImage *)backgroundImageNamed:(NSString *)name;
- (BOOL)saveLayouts:(NCLRTouchpadLayouts *)layouts
             images:(NSDictionary<NSString *, NSData *> *)images error:(NSError **)error;
@end

@implementation NCLRTouchpadProfile

@synthesize movement = _movement;
@synthesize interaction = _interaction;

- (instancetype)initWithDocumentsDirectory:(NSString *)documentsDirectory {
    self = [super init];
    if (!self) return nil;
    _documentsDirectory = [documentsDirectory copy];
    _movement = @"dpad";
    _interaction = @"touch";
    _sensitivity = 1.0;
    _sceneOpacities = [NSMutableDictionary dictionary];
    for (NSString *scene in NCLRTouchpadScenes()) _sceneOpacities[scene] = @1.0;
    NSArray *menu = @[NCLRTouchpadDefaultMenuRecord()];
    _layouts = @{NCLRTouchpadWorld: @[], @"inventory": menu, @"pause": menu,
                 NCLRTouchpadChat: NCLRTouchpadDefaultChatRecords()};
    _backgroundCache = [[NSCache alloc] init];
    _backgroundCache.totalCostLimit = 24 * 1024 * 1024;
    [self load];
    return self;
}

- (NSString *)profilePath {
    return [self.documentsDirectory stringByAppendingPathComponent:@"touchpad.json"];
}

- (NSString *)backgroundDirectory {
    return [self.documentsDirectory stringByAppendingPathComponent:@"touchpad-backgrounds"];
}

- (void)load {
    NSError *error = nil;
    if (!NCLRTouchpadCheckPath(self.profilePath, NSFileTypeRegular, &error)) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError);
        self.needsSave = missing;
        if (!missing) {
            self.loadError = error;
        }
        return;
    }
    NSData *data = [NSData dataWithContentsOfFile:self.profilePath options:0 error:&error];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
    if (![json isKindOfClass:NSDictionary.class] || NCLRTouchpadNumber(json[@"version"], 0) != 1) {
        self.loadError = error ?: NCLRTouchpadError(NCLRL(@"无法读取此版本的触控板配置。"));
        return;
    }
    _movement = [json[@"movement"] isEqual:@"joystick"] ? @"joystick" : @"dpad";
    _interaction = [json[@"interaction"] isEqual:@"crosshair"] ? @"crosshair" : @"touch";
    _sensitivity = NCLRTouchpadSensitivity(json[@"sensitivity"]);
    NSDictionary *savedOpacities = [json[@"opacities"] isKindOfClass:NSDictionary.class]
        ? json[@"opacities"] : nil;
    BOOL migrated = savedOpacities == nil;
    CGFloat legacyOpacity = NCLRTouchpadOpacity(json[@"opacity"]);
    for (NSString *scene in NCLRTouchpadScenes()) {
        id saved = savedOpacities[scene];
        CGFloat fallback = [scene isEqualToString:NCLRTouchpadChat] ? 1.0 : legacyOpacity;
        _sceneOpacities[scene] = @(saved ? NCLRTouchpadOpacity(saved) : fallback);
    }
    NSDictionary *rawLayouts = [json[@"layouts"] isKindOfClass:NSDictionary.class] ? json[@"layouts"] : @{};
    BOOL modern = NCLRTouchpadNumber(json[NCLRDefaultsVersionKey], 0) >= NCLRMenuDefaultsVersion;
    NSMutableDictionary *layouts = [NSMutableDictionary dictionary];
    for (NSString *scene in NCLRTouchpadScenes()) {
        BOOL saved = [rawLayouts[scene] isKindOfClass:NSArray.class];
        BOOL chat = [scene isEqualToString:NCLRTouchpadChat];
        if (chat && !saved) {
            layouts[scene] = NCLRTouchpadDefaultChatRecords();
            continue;
        }
        NSArray *rawRecords = saved ? rawLayouts[scene] : @[];
        NSMutableArray *records = [NSMutableArray array];
        NSMutableSet *identifiers = [NSMutableSet set];
        for (id value in rawRecords) {
            if (!chat && ![scene isEqualToString:NCLRTouchpadWorld] && !modern &&
                NCLRTouchpadLegacyMenuValue(value)) {
                migrated = YES;
                continue;
            }
            NCLRTouchpadRecord *record = NCLRTouchpadNormalizeRecord(scene, value);
            if (!record || [identifiers containsObject:record[@"id"]]) continue;
            [records addObject:record];
            [identifiers addObject:record[@"id"]];
        }
        BOOL menu = !chat && ![scene isEqualToString:NCLRTouchpadWorld];
        // v3/v4 converted menu rows to the built-in Esc. Explicit empty
        // layouts and custom rows written after that stay as they are.
        BOOL menuUpgrade = menu && (!saved || !modern) && records.count > 0;
        layouts[scene] = menuUpgrade
            ? NCLRTouchpadMenuWithDefault([records copy]) : [records copy];
        migrated |= menuUpgrade;
    }
    self.layouts = [layouts copy];
    self.needsSave = migrated;
}

- (void)setMovement:(NSString *)movement {
    NSString *value = [movement isEqualToString:@"joystick"] ? @"joystick" : @"dpad";
    if ([_movement isEqualToString:value]) return;
    _movement = value;
    [NSNotificationCenter.defaultCenter postNotificationName:NCLRTouchpadChanged object:self];
}

- (void)setInteraction:(NSString *)interaction {
    NSString *value = [interaction isEqualToString:@"crosshair"] ? @"crosshair" : @"touch";
    if ([_interaction isEqualToString:value]) return;
    _interaction = value;
    [NSNotificationCenter.defaultCenter postNotificationName:NCLRTouchpadChanged object:self];
}

- (void)setSensitivity:(CGFloat)sensitivity {
    CGFloat value = NCLRTouchpadClamp(sensitivity, NCLRTouchpadMinimumSensitivity,
                                      NCLRTouchpadMaximumSensitivity);
    if (fabs(_sensitivity - value) < 0.0001) return;
    _sensitivity = value;
    [NSNotificationCenter.defaultCenter postNotificationName:NCLRTouchpadChanged object:self];
}

- (CGFloat)opacityForScene:(NSString *)scene {
    NSNumber *value = [NCLRTouchpadScenes() containsObject:scene] ? self.sceneOpacities[scene] : nil;
    return value ? NCLRTouchpadOpacity(value) : 1.0;
}

- (void)setOpacity:(CGFloat)opacity forScene:(NSString *)scene {
    if (![NCLRTouchpadScenes() containsObject:scene]) return;
    CGFloat value = NCLRTouchpadClamp(opacity, NCLRTouchpadMinimumOpacity, 1.0);
    if (fabs([self opacityForScene:scene] - value) < 0.0001) return;
    self.sceneOpacities[scene] = @(value);
    [NSNotificationCenter.defaultCenter postNotificationName:NCLRTouchpadChanged object:self];
}

- (UIImage *)backgroundImageNamed:(NSString *)name {
    NSString *filename = NCLRTouchpadBackgroundName(name);
    if (!filename) return nil;
    UIImage *cached = [self.backgroundCache objectForKey:filename];
    if (cached) return cached;
    NSString *directory = self.backgroundDirectory;
    NSString *path = [directory stringByAppendingPathComponent:filename];
    if (!NCLRTouchpadCheckPath(directory, NSFileTypeDirectory, NULL) ||
        !NCLRTouchpadCheckPath(path, NSFileTypeRegular, NULL)) return nil;
    NSData *data = NCLRTouchpadReadImage([NSURL fileURLWithPath:path], NULL);
    UIImage *image = NCLRTouchpadPNGImage(data);
    if (image) [self.backgroundCache setObject:image forKey:filename cost:(NSUInteger)(image.size.width * image.size.height * 4)];
    return image;
}

- (BOOL)prepareForGameWithError:(NSError **)error {
    if (self.loadError || self.needsSave) return [self saveWithError:error];
    return YES;
}

- (BOOL)saveWithError:(NSError **)error {
    return [self saveLayouts:self.layouts images:@{} error:error];
}

- (BOOL)saveLayouts:(NCLRTouchpadLayouts *)layouts
             images:(NSDictionary<NSString *, NSData *> *)images error:(NSError **)error {
    if (self.loadError) {
        if (error) *error = self.loadError;
        return NO;
    }
    NSDictionary *json = @{
        @"version": @1, @"movement": self.movement, @"interaction": self.interaction,
        @"sensitivity": @(self.sensitivity),
        @"opacities": [self.sceneOpacities copy], NCLRDefaultsVersionKey: @(NCLRMenuDefaultsVersion),
        @"layouts": layouts
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                     options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:error];
    if (!data) return NO;

    NSFileManager *files = NSFileManager.defaultManager;
    if (![files createDirectoryAtPath:self.documentsDirectory withIntermediateDirectories:YES
                           attributes:nil error:error]) return NO;
    NSString *assetDirectory = self.backgroundDirectory;
    NSSet<NSString *> *referenced = NCLRTouchpadBackgrounds(layouts);
    NSMutableArray<NSString *> *created = [NSMutableArray array];
    BOOL ready = YES;
    for (NSString *name in images) {
        if (![referenced containsObject:name]) continue;
        if (created.count == 0 && ![files fileExistsAtPath:assetDirectory] &&
            ![files createDirectoryAtPath:assetDirectory
                                    withIntermediateDirectories:NO attributes:nil error:error]) {
            ready = NO;
            break;
        }
        if (!NCLRTouchpadCheckPath(assetDirectory, NSFileTypeDirectory, error)) {
            ready = NO;
            break;
        }
        NSString *path = [assetDirectory stringByAppendingPathComponent:name];
        if (![images[name] writeToFile:path options:NSDataWritingWithoutOverwriting error:error]) {
            ready = NO;
            break;
        }
        [created addObject:path];
    }
    if (!ready || ![data writeToFile:self.profilePath options:NSDataWritingAtomic error:error]) {
        for (NSString *path in created) [files removeItemAtPath:path error:NULL];
        return NO;
    }

    self.layouts = [layouts copy];
    self.needsSave = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:NCLRTouchpadChanged object:self];
    return YES;
}

@end

static BOOL NCLRTouchpadControlVisible(NCLRTouchpadProfile *profile, NSString *identifier) {
    if ([identifier isEqualToString:@"sprint"] || [identifier isEqualToString:@"sneak"]) {
        return [profile.movement isEqualToString:@"joystick"];
    }
    if ([identifier isEqualToString:@"attack"] || [identifier isEqualToString:@"use"]) {
        return [profile.interaction isEqualToString:@"crosshair"];
    }
    return YES;
}

static NCLRTouchpadRecord *NCLRTouchpadRecordNamed(NSArray<NCLRTouchpadRecord *> *records, NSString *identifier) {
    for (NCLRTouchpadRecord *record in records) {
        if ([record[@"id"] isEqualToString:identifier]) return record;
    }
    return nil;
}

static NSArray<NCLRTouchpadRecord *> *NCLRTouchpadSceneRecords(NCLRTouchpadProfile *profile, NSString *scene,
                                                              NCLRTouchpadLayouts *layouts, CGSize viewport) {
    NSMutableArray<NCLRTouchpadRecord *> *result = [NSMutableArray array];
    NSArray<NCLRTouchpadRecord *> *records = layouts[scene];
    NSUInteger count;
    const NCLRTouchpadControl *controls = NCLRTouchpadControls(scene, &count);
    BOOL fixedBar = [scene isEqualToString:NCLRTouchpadWorld];
    CGFloat shorter = MIN(viewport.width, viewport.height);
    CGFloat horizontalScale = viewport.width > 0 ? shorter / viewport.width : 0.53;
    CGFloat verticalScale = viewport.height > 0 ? shorter / viewport.height : 1;
    for (NSUInteger index = 0; index < count; index++) {
        const NCLRTouchpadControl *control = &controls[index];
        NSString *identifier = control->identifier;
        if (!NCLRTouchpadControlVisible(profile, identifier)) continue;
        NCLRTouchpadRecord *override = NCLRTouchpadRecordNamed(records, identifier);
        if (!override && ([identifier isEqualToString:@"offhand"] || [identifier isEqualToString:@"shield"])) continue;
        if (override) {
            [result addObject:override];
            continue;
        }
        // The official menu Esc is only present when its saved row exists;
        // clearing a menu must not be visually undone by factory geometry.
        if (!fixedBar) continue;

        CGFloat x = control->x, y = control->y;
        if (fixedBar && index >= 6 && index <= 10) {
            // The five Bedrock HUD shortcuts form a centered strip in viewport units.
            x = 0.5 + ((CGFloat)index - 8) * control->width * 1.04 * horizontalScale;
            y = (0.012 + control->height / 2) * verticalScale;
        } else if ([identifier isEqualToString:@"keyboard"]) {
            x = (0.018 + control->width / 2) * horizontalScale;
            y = (0.018 + control->height / 2) * verticalScale;
        }
        [result addObject:@{@"id": identifier, @"x": @(x), @"y": @(y),
                            @"width": @(control->width), @"height": @(control->height)}];
    }
    // Factory rows are already above. Only custom keys carry a `key`; the
    // official menu Esc is the one factory row without an input binding.
    for (NCLRTouchpadRecord *record in records) {
        if (![result containsObject:record] &&
            (record[@"key"] || NCLRTouchpadMenuEscape(record[@"id"]))) {
            [result addObject:record];
        }
    }
    return result;
}

static CGRect NCLRTouchpadRect(NCLRTouchpadRecord *record, CGSize viewport) {
    CGFloat shorter = MIN(viewport.width, viewport.height);
    CGFloat width = [record[@"width"] doubleValue] * shorter;
    CGFloat height = [record[@"height"] doubleValue] * shorter;
    CGFloat x = [record[@"x"] doubleValue] * viewport.width - width / 2;
    CGFloat y = [record[@"y"] doubleValue] * viewport.height - height / 2;
    return CGRectMake(NCLRTouchpadClamp(x, 0, viewport.width - width),
                      NCLRTouchpadClamp(y, 0, viewport.height - height), width, height);
}

static UIImage *NCLRTouchpadSprite(NSString *name) {
    if (!name.length) return nil;
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [[NSCache alloc] init]; });
    UIImage *image = [cache objectForKey:name];
    if (image) return image;
    NSString *directory = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"touchpad-assets"];
    NSString *path = [directory stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"png"]];
    NSData *data = [NSData dataWithContentsOfFile:path];
    image = data ? [UIImage imageWithData:data scale:1] : nil;
    if (image) [cache setObject:image forKey:name];
    return image;
}

static UIImage *NCLRTouchpadRecordImage(NCLRTouchpadProfile *profile, NCLRTouchpadRecord *record,
                                        NSDictionary<NSString *, UIImage *> *drafts) {
    NSString *name = record[@"background"];
    if (!name.length) return nil;
    if (NCLRTouchpadBuiltinBackground(name)) return NCLRTouchpadSprite(name.stringByDeletingPathExtension);
    return drafts[name] ?: [profile backgroundImageNamed:name];
}

static void NCLRTouchpadDrawRecordImage(UIImage *image, CGRect rect, CGFloat alpha) {
    if (!image) return;
    CGFloat scale = MIN(rect.size.width / image.size.width, rect.size.height / image.size.height);
    CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
    [image drawInRect:CGRectMake(CGRectGetMidX(rect) - size.width / 2,
        CGRectGetMidY(rect) - size.height / 2, size.width, size.height)
             blendMode:kCGBlendModeNormal alpha:alpha];
}

static void NCLRTouchpadDrawPanel(CGRect rect, BOOL custom, CGFloat alpha) {
    static UIImage *customPanel;
    static UIImage *builtinPanel;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIEdgeInsets caps = UIEdgeInsetsMake(3, 3, 3, 3);
        customPanel = [NCLRTouchpadSprite(@"custom_button") resizableImageWithCapInsets:caps
                                                                        resizingMode:UIImageResizingModeStretch];
        builtinPanel = [NCLRTouchpadSprite(@"01_button_background/large_button") resizableImageWithCapInsets:caps
                                                                                            resizingMode:UIImageResizingModeStretch];
    });
    UIImage *panel = custom ? customPanel : builtinPanel;
    if (panel) {
        [panel drawInRect:rect blendMode:kCGBlendModeNormal alpha:alpha];
    } else {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, 0.5, 0.5) cornerRadius:3];
        [[UIColor.tertiarySystemFillColor colorWithAlphaComponent:alpha] setFill];
        [path fill];
        [[UIColor.separatorColor colorWithAlphaComponent:alpha] setStroke];
        [path stroke];
    }
}

static void NCLRTouchpadDrawArt(CGRect rect, NSString *spriteName, NSString *symbol, CGFloat alpha) {
    UIImage *image = NCLRTouchpadSprite(spriteName);
    if (image) {
        [image drawInRect:rect blendMode:kCGBlendModeNormal alpha:alpha];
        return;
    }
    image = [[UIImage systemImageNamed:symbol] imageWithTintColor:UIColor.labelColor
                                                    renderingMode:UIImageRenderingModeAlwaysOriginal];
    if (!image) return;
    CGFloat fit = MIN(CGRectGetWidth(rect) / image.size.width, CGRectGetHeight(rect) / image.size.height) * 0.65;
    CGSize size = CGSizeMake(image.size.width * fit, image.size.height * fit);
    [image drawInRect:CGRectMake(CGRectGetMidX(rect) - size.width / 2, CGRectGetMidY(rect) - size.height / 2,
                                  size.width, size.height)
             blendMode:kCGBlendModeNormal alpha:alpha];
}

static void NCLRTouchpadDrawMovement(CGRect rect, BOOL joystick, CGFloat alpha) {
    if (joystick) {
        UIImage *frame = NCLRTouchpadSprite(@"03_joystick/joystick_frame");
        UIImage *knob = NCLRTouchpadSprite(@"03_joystick/joystick_knob");
        CGRect knobRect = CGRectInset(rect, CGRectGetWidth(rect) / 4, CGRectGetHeight(rect) / 4);
        if (frame && knob) {
            [frame drawInRect:rect blendMode:kCGBlendModeNormal alpha:alpha];
            [knob drawInRect:knobRect blendMode:kCGBlendModeNormal alpha:alpha];
        } else {
            [[UIColor.secondaryLabelColor colorWithAlphaComponent:alpha] setStroke];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 0.5, 0.5)] stroke];
            [[UIColor.tertiaryLabelColor colorWithAlphaComponent:alpha] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:knobRect] fill];
        }
        return;
    }

    CGFloat cell = CGRectGetWidth(rect) / 3;
    NSArray *sprites = @[@"04_dpad/up", @"04_dpad/left", @"02_action_glyphs/sneak",
                         @"04_dpad/right", @"04_dpad/down"];
    NSArray *symbols = @[@"arrow.up", @"arrow.left", @"arrow.down.to.line", @"arrow.right", @"arrow.down"];
    CGPoint offsets[] = {{1, 0}, {0, 1}, {1, 1}, {2, 1}, {1, 2}};
    for (NSUInteger index = 0; index < sprites.count; index++) {
        CGRect button = CGRectMake(rect.origin.x + offsets[index].x * cell, rect.origin.y + offsets[index].y * cell,
                                   cell, cell);
        NCLRTouchpadDrawArt(button, sprites[index], symbols[index], alpha);
    }
}

static NSString *NCLRTouchpadRecordLabel(NSString *scene, NCLRTouchpadRecord *record) {
    if (record[@"key"]) return NCLRL(record[@"label"] ?: [record[@"keys"] componentsJoinedByString:@" + "] ?: record[@"key"]);
    const NCLRTouchpadControl *control = NCLRTouchpadFindControl(scene, record[@"id"]);
    return control ? NCLRL(control->label) : nil;
}

static void NCLRTouchpadDrawLabel(NSString *label, CGRect bounds, BOOL overArt, CGFloat alpha) {
    if (label.length == 0 || bounds.size.width < 8 || bounds.size.height < 8) return;
    CGFloat size = MIN(MAX(bounds.size.height * 0.40, 9), 18);
    // The in-game touch labels use the same block type as the launcher.
    UIFont *font = [UIFont monospacedSystemFontOfSize:size weight:UIFontWeightBold];
    CGFloat available = bounds.size.width - 6;
    CGFloat measured = [label sizeWithAttributes:@{NSFontAttributeName: font}].width;
    if (measured > available) {
        font = [UIFont monospacedSystemFontOfSize:MAX(6, size * available / measured)
                                          weight:UIFontWeightBold];
    }
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableDictionary *attributes = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [(overArt ? UIColor.whiteColor : UIColor.labelColor)
            colorWithAlphaComponent:alpha],
        NSParagraphStyleAttributeName: paragraph
    } mutableCopy];
    if (overArt) {
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowBlurRadius = 2;
        shadow.shadowOffset = CGSizeMake(0, 1);
        shadow.shadowColor = [UIColor.blackColor colorWithAlphaComponent:alpha * 0.75];
        attributes[NSShadowAttributeName] = shadow;
    }
    CGFloat lineHeight = font.lineHeight;
    CGRect text = CGRectMake(bounds.origin.x + 3, CGRectGetMidY(bounds) - lineHeight / 2,
                             bounds.size.width - 6, lineHeight);
    [label drawWithRect:text options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
             attributes:attributes context:nil];
}

@interface NCLRTouchpadCanvas : UIView
@property (nonatomic, strong) NCLRTouchpadProfile *profile;
@property (nonatomic, copy) NSString *scene;
@property (nonatomic, copy) NCLRTouchpadLayouts *draftLayouts;
@property (nonatomic, copy) NSDictionary<NSString *, UIImage *> *draftImages;
@property (nonatomic, copy) NSString *selectedIdentifier;
/// The finger currently held on a custom control, for a real pressed preview.
@property (nonatomic, copy) NSString *pressedIdentifier;
- (instancetype)initWithProfile:(NCLRTouchpadProfile *)profile;
- (NSArray<NCLRTouchpadRecord *> *)records;
- (NCLRTouchpadRecord *)recordAtPoint:(CGPoint)point;
@end

@implementation NCLRTouchpadCanvas

- (instancetype)initWithProfile:(NCLRTouchpadProfile *)profile {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _profile = profile;
    _scene = NCLRTouchpadWorld;
    self.backgroundColor = UIColor.tertiarySystemFillColor;
    self.contentMode = UIViewContentModeRedraw;
    self.layer.cornerRadius = 8.0;
    self.clipsToBounds = YES;
    self.accessibilityElementsHidden = YES;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(profileChanged:)
                                                name:NCLRTouchpadChanged object:profile];
    return self;
}

- (void)profileChanged:(NSNotification *)notification {
    [self setNeedsDisplay];
}

- (void)setPressedIdentifier:(NSString *)pressedIdentifier {
    if ([_pressedIdentifier isEqualToString:pressedIdentifier]) return;
    _pressedIdentifier = [pressedIdentifier copy];
    [self setNeedsDisplay];
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, 192);
}

- (NSArray<NCLRTouchpadRecord *> *)records {
    return NCLRTouchpadSceneRecords(self.profile, self.scene, self.draftLayouts ?: self.profile.layouts,
                                    self.bounds.size);
}

- (NCLRTouchpadRecord *)recordAtPoint:(CGPoint)point {
    NCLRTouchpadRecord *nearest = nil;
    CGFloat bestDistance = INFINITY;
    for (NCLRTouchpadRecord *record in self.records.reverseObjectEnumerator) {
        CGRect visual = NCLRTouchpadRect(record, self.bounds.size);
        if (CGRectContainsPoint(visual, point)) return record;
        CGRect target = CGRectInset(visual, -MAX(44 - visual.size.width, 0) / 2,
                                            -MAX(44 - visual.size.height, 0) / 2);
        if (!CGRectContainsPoint(target, point)) continue;
        CGFloat distance = hypot(point.x - CGRectGetMidX(visual), point.y - CGRectGetMidY(visual));
        if (distance < bestDistance) {
            bestDistance = distance;
            nearest = record;
        }
    }
    return nearest;
}

- (void)drawRect:(CGRect)dirtyRect {
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
    CGRect selected = CGRectNull;
    NSArray<NCLRTouchpadRecord *> *records = self.records;
    for (NCLRTouchpadRecord *record in records) {
        NSString *identifier = record[@"id"];
        CGRect rect = NCLRTouchpadRect(record, self.bounds.size);
        if ([identifier isEqualToString:self.selectedIdentifier]) selected = rect;

        // The selected scene's opacity scales every control; the control's own
        // value is applied on top, so both layers stay independent.
        CGFloat alpha = [self.profile opacityForScene:self.scene] *
                        NCLRTouchpadOpacity(record[@"opacity"]);
        const NCLRTouchpadControl *control = NCLRTouchpadFindControl(self.scene, identifier);
        if ([identifier isEqualToString:@"move"]) {
            NCLRTouchpadDrawMovement(rect, [self.profile.movement isEqualToString:@"joystick"], alpha);
        } else if (control) {
            // The menu's Esc is built in: it always shows its own two-state
            // official artwork, while its saved record remains editable.
            if ([identifier isEqualToString:@"escape"]) {
                UIImage *esc = NCLRTouchpadSprite([identifier isEqualToString:self.pressedIdentifier]
                    ? @"native_so/esc_pressed" : @"native_so/esc");
                if (esc) NCLRTouchpadDrawRecordImage(esc, rect, alpha);
                else NCLRTouchpadDrawLabel(@"ESC", rect, NO, alpha);
                continue;
            }
            if ([identifier isEqualToString:@"inventory"]) {
                NCLRTouchpadDrawPanel(rect, NO, alpha);
                CGFloat height = rect.size.height * 0.15;
                CGRect dots = CGRectMake(rect.origin.x + rect.size.width * 0.2,
                    CGRectGetMidY(rect) - height / 2, rect.size.width * 0.6, height);
                NCLRTouchpadDrawArt(dots, control->sprite, control->symbol, alpha);
            } else if (control->sprite) {
                BOOL pressed = [identifier isEqualToString:self.pressedIdentifier];
                UIImage *pressedArt = pressed ? NCLRTouchpadSprite([control->sprite stringByAppendingString:@"_pressed"]) : nil;
                NCLRTouchpadDrawArt(rect, pressedArt ? [control->sprite stringByAppendingString:@"_pressed"] : control->sprite,
                                    control->symbol, alpha);
            } else {
                NCLRTouchpadDrawPanel(rect, NO, alpha);
                NCLRTouchpadDrawLabel(NCLRL(control->label), rect, YES, alpha);
            }
        } else {
            NSString *name = record[@"background"];
            UIImage *image = NCLRTouchpadRecordImage(self.profile, record, self.draftImages);
            BOOL pressed = [identifier isEqualToString:self.pressedIdentifier];
            BOOL escapeArt = [name isEqualToString:@"native_so/esc.png"];
            BOOL chatKeyboardArt = [self.scene isEqualToString:NCLRTouchpadChat] &&
                [name isEqualToString:@"native_so/keyboard.png"];
            if (pressed && (escapeArt || chatKeyboardArt)) {
                image = NCLRTouchpadSprite([name.stringByDeletingPathExtension stringByAppendingString:@"_pressed"]) ?: image;
            } else if (pressed) {
                alpha *= 0.83;
            }
            if (image) NCLRTouchpadDrawRecordImage(image, rect, alpha);
            else NCLRTouchpadDrawPanel(rect, YES, alpha);
            // The ESC artwork already carries its cross; other custom art keeps
            // its editable label on top.
            if (!escapeArt && !chatKeyboardArt) {
                NCLRTouchpadDrawLabel(NCLRTouchpadRecordLabel(self.scene, record), rect,
                                      image != nil || NCLRTouchpadSprite(@"custom_button") != nil, alpha);
            }
        }
    }
    if (!CGRectIsNull(selected)) {
        [self.tintColor setStroke];
        CGRect outline = CGRectIntersection(CGRectInset(selected, -2, -2), CGRectInset(self.bounds, 1, 1));
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:outline cornerRadius:3];
        path.lineWidth = 2;
        [path stroke];
    }
}

@end

UIView *NCLRTouchpadPreview(NCLRTouchpadProfile *profile, NSUInteger sceneIndex) {
    NCLRTouchpadCanvas *canvas = [[NCLRTouchpadCanvas alloc] initWithProfile:profile];
    canvas.scene = NCLRTouchpadScenes()[sceneIndex];
    canvas.userInteractionEnabled = NO;
    canvas.accessibilityElementsHidden = NO;
    canvas.isAccessibilityElement = YES;
    canvas.accessibilityLabel = [NCLRTouchpadSceneTitles()[sceneIndex] stringByAppendingString:NCLRL(@"触控布局预览")];
    canvas.accessibilityTraits = UIAccessibilityTraitImage;
    return canvas;
}

typedef struct {
    __unsafe_unretained NSString *title;
    __unsafe_unretained NSString *value;
    CGFloat column, row, width, height;
} NCLRKeycap;

// Units follow the physical ANSI rows; the two layouts share the typing block.
static const NCLRKeycap NCLRMainKeycaps[] = {
    {@"Esc", nil, 0, 0}, {@"F1", nil, 2, 0}, {@"F2", nil, 3, 0}, {@"F3", nil, 4, 0},
    {@"F4", nil, 5, 0}, {@"F5", nil, 6.5, 0}, {@"F6", nil, 7.5, 0}, {@"F7", nil, 8.5, 0},
    {@"F8", nil, 9.5, 0}, {@"F9", nil, 11, 0}, {@"F10", nil, 12, 0}, {@"F11", nil, 13, 0},
    {@"F12", nil, 14, 0},
    {@"`", @"grave.accent", 0, 1}, {@"1", nil, 1, 1}, {@"2", nil, 2, 1}, {@"3", nil, 3, 1},
    {@"4", nil, 4, 1}, {@"5", nil, 5, 1}, {@"6", nil, 6, 1}, {@"7", nil, 7, 1}, {@"8", nil, 8, 1},
    {@"9", nil, 9, 1}, {@"0", nil, 10, 1}, {@"-", @"minus", 11, 1}, {@"=", @"equal", 12, 1},
    {@"Backspace", nil, 13, 1, 2},
    {@"Tab", nil, 0, 2, 1.5}, {@"Q", nil, 1.5, 2}, {@"W", nil, 2.5, 2}, {@"E", nil, 3.5, 2},
    {@"R", nil, 4.5, 2}, {@"T", nil, 5.5, 2}, {@"Y", nil, 6.5, 2}, {@"U", nil, 7.5, 2},
    {@"I", nil, 8.5, 2}, {@"O", nil, 9.5, 2}, {@"P", nil, 10.5, 2},
    {@"[", @"left.bracket", 11.5, 2}, {@"]", @"right.bracket", 12.5, 2},
    {@"\\", @"backslash", 13.5, 2, 1.5},
    {@"Caps", @"caps.lock", 0, 3, 1.75}, {@"A", nil, 1.75, 3}, {@"S", nil, 2.75, 3},
    {@"D", nil, 3.75, 3}, {@"F", nil, 4.75, 3}, {@"G", nil, 5.75, 3}, {@"H", nil, 6.75, 3},
    {@"J", nil, 7.75, 3}, {@"K", nil, 8.75, 3}, {@"L", nil, 9.75, 3},
    {@";", @"semicolon", 10.75, 3}, {@"'", @"apostrophe", 11.75, 3}, {@"Enter", nil, 12.75, 3, 2.25},
    {@"Shift", nil, 0, 4, 2.25}, {@"Z", nil, 2.25, 4}, {@"X", nil, 3.25, 4}, {@"C", nil, 4.25, 4},
    {@"V", nil, 5.25, 4}, {@"B", nil, 6.25, 4}, {@"N", nil, 7.25, 4}, {@"M", nil, 8.25, 4},
    {@",", @"comma", 9.25, 4}, {@".", @"period", 10.25, 4}, {@"/", @"slash", 11.25, 4},
    {@"Ctrl", nil, 0, 5, 1.25}, {@"Win", @"left.win", 1.25, 5, 1.25},
    {@"Alt", nil, 2.5, 5, 1.25}, {@"Space", nil, 3.75, 5, 6.25},
};

static const NCLRKeycap NCLRCompactKeycaps[] = {
    {@"Del", @"delete", 15, 0}, {@"Home", nil, 15, 1},
    {@"PgUp", @"page.up", 15, 2}, {@"PgDn", @"page.down", 15, 3}, {@"End", nil, 15, 4},
    {@"Shift", @"right.shift", 12.25, 4, 1.75}, {@"↑", @"ArrowUp", 14, 4},
    {@"Alt", @"right.alt", 10, 5}, {@"Menu", nil, 11, 5}, {@"Ctrl", @"right.control", 12, 5},
    {@"←", @"ArrowLeft", 13, 5}, {@"↓", @"ArrowDown", 14, 5}, {@"→", @"ArrowRight", 15, 5},
};

static const NCLRKeycap NCLRFullKeycaps[] = {
    {@"Shift", @"right.shift", 12.25, 4, 2.75},
    {@"Alt", @"right.alt", 10, 5, 1.25}, {@"Win", @"right.win", 11.25, 5, 1.25},
    {@"Menu", nil, 12.5, 5, 1.25}, {@"Ctrl", @"right.control", 13.75, 5, 1.25},
    {@"PrtSc", @"print.screen", 15.5, 0}, {@"ScrLk", @"scroll.lock", 16.5, 0}, {@"Pause", nil, 17.5, 0},
    {@"Ins", @"insert", 15.5, 1}, {@"Home", nil, 16.5, 1}, {@"PgUp", @"page.up", 17.5, 1},
    {@"Del", @"delete", 15.5, 2}, {@"End", nil, 16.5, 2}, {@"PgDn", @"page.down", 17.5, 2},
    {@"↑", @"ArrowUp", 16.5, 4},
    {@"←", @"ArrowLeft", 15.5, 5}, {@"↓", @"ArrowDown", 16.5, 5}, {@"→", @"ArrowRight", 17.5, 5},
    {@"Num", @"num.lock", 19, 1}, {@"/", @"keypad.divide", 20, 1},
    {@"*", @"keypad.multiply", 21, 1}, {@"-", @"keypad.subtract", 22, 1},
    {@"7", @"keypad.7", 19, 2}, {@"8", @"keypad.8", 20, 2}, {@"9", @"keypad.9", 21, 2},
    {@"+", @"keypad.add", 22, 2, 1, 2},
    {@"4", @"keypad.4", 19, 3}, {@"5", @"keypad.5", 20, 3}, {@"6", @"keypad.6", 21, 3},
    {@"1", @"keypad.1", 19, 4}, {@"2", @"keypad.2", 20, 4}, {@"3", @"keypad.3", 21, 4},
    {@"Enter", @"keypad.enter", 22, 4, 1, 2},
    {@"0", @"keypad.0", 19, 5, 2}, {@".", @"keypad.period", 21, 5},
};

static NSString *NCLRKeycapValue(NCLRKeycap cap) {
    return cap.value ?: cap.title;
}

static NSString *NCLRKeyAlias(NSString *value) {
    NSString *key = value.lowercaseString;
    if (!key) return nil;
    return @{
        @"escape": @"esc", @"return": @"enter", @"control": @"ctrl",
        @"left.control": @"ctrl", @"left.shift": @"shift", @"left.alt": @"alt", @"option": @"alt",
        @"up": @"arrowup", @"down": @"arrowdown", @"left": @"arrowleft", @"right": @"arrowright",
        @"cmd": @"left.win", @"command": @"left.win", @"super": @"left.win",
        @"backtab": @"tab", @"键盘": @"keyboard",
    }[key] ?: key;
}

static NSString *NCLRTouchpadKeyTitle(NSString *value) {
    NSString *key = value.lowercaseString;
    NSDictionary<NSString *, NSString *> *names = @{
        @"mouseleft": NCLRL(@"鼠标左键"), @"mousemiddle": NCLRL(@"鼠标中键"), @"mouseright": NCLRL(@"鼠标右键"), @"keyboard": NCLRL(@"系统键盘"),
        @"ctrl": NCLRL(@"左 Ctrl"), @"left.control": NCLRL(@"左 Ctrl"), @"right.control": NCLRL(@"右 Ctrl"),
        @"shift": NCLRL(@"左 Shift"), @"left.shift": NCLRL(@"左 Shift"), @"right.shift": NCLRL(@"右 Shift"),
        @"alt": NCLRL(@"左 Alt"), @"left.alt": NCLRL(@"左 Alt"), @"right.alt": NCLRL(@"右 Alt"),
        @"left.win": NCLRL(@"左 Win"), @"right.win": NCLRL(@"右 Win"),
        @"arrowup": NCLRL(@"上方向键"), @"arrowdown": NCLRL(@"下方向键"), @"arrowleft": NCLRL(@"左方向键"), @"arrowright": NCLRL(@"右方向键"),
    };
    if (names[key]) return names[key];
    const NCLRKeycap *groups[] = {NCLRMainKeycaps, NCLRFullKeycaps};
    const NSUInteger counts[] = {sizeof NCLRMainKeycaps / sizeof *NCLRMainKeycaps,
                                 sizeof NCLRFullKeycaps / sizeof *NCLRFullKeycaps};
    for (NSUInteger group = 0; group < 2; group++) {
        for (NSUInteger index = 0; index < counts[group]; index++) {
            NCLRKeycap cap = groups[group][index];
            if (![NCLRKeycapValue(cap).lowercaseString isEqualToString:key]) continue;
            return [key hasPrefix:@"keypad."] ? [NCLRL(@"小键盘 ") stringByAppendingString:cap.title] : cap.title;
        }
    }
    return value;
}

static NSString *NCLRTouchpadKeysTitle(NSArray<NSString *> *keys) {
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithCapacity:keys.count];
    for (NSString *key in keys) [titles addObject:NCLRTouchpadKeyTitle(key)];
    return [titles componentsJoinedByString:@" + "];
}

@interface NCLRTouchpadKeyGrid : UIView
@property (nonatomic, copy) NSArray<NSValue *> *keycapFrames;
@property (nonatomic, assign) CGFloat columns;
@end

@implementation NCLRTouchpadKeyGrid
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.columns == 0) return;
    CGSize size = self.bounds.size;
    CGFloat unit = MAX(0, MIN(55, (size.width - 16) / self.columns));
    CGFloat rowHeight = MAX(0, (size.height - 16) / 6.25);
    CGFloat left = (size.width - unit * self.columns) / 2;
    NSArray<UIView *> *keys = self.subviews;
    for (NSUInteger index = 0; index < self.keycapFrames.count; index++) {
        CGRect cap = self.keycapFrames[index].CGRectValue;
        keys[index].frame = CGRectMake(left + cap.origin.x * unit + 1.5,
            8 + cap.origin.y * rowHeight + 1.5, MAX(0, cap.size.width * unit - 3),
            MAX(0, cap.size.height * rowHeight - 3));
    }
}
@end

@interface NCLRTouchpadKeyPickerController : UIViewController
@property (nonatomic, copy) NSString *currentKey;
@property (nonatomic, copy) NSArray<NSString *> *currentCombination;
@property (nonatomic, copy) void (^onPick)(NSArray<NSString *> *, BOOL);
@property (nonatomic, strong) NSMutableArray<NSString *> *selectedKeys;
@property (nonatomic, assign) BOOL combinationEnabled;
@property (nonatomic, strong) UIButton *done;
@property (nonatomic, strong) UILabel *selectedKeysLabel;
@property (nonatomic, copy) NSArray<UIButton *> *otherKeys;
@property (nonatomic, strong) UIColor *accentColor;
@property (nonatomic, strong) NCLRTouchpadKeyGrid *keyboard;
@property (nonatomic, strong) NSLayoutConstraint *keyboardHeight;
@property (nonatomic, strong) NSMutableArray<UIButton *> *keycaps;
@property (nonatomic, strong) NSMutableArray<NSValue *> *keycapFrames;
@property (nonatomic, assign) BOOL fullSize;
@end

@implementation NCLRTouchpadKeyPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.tintColor = self.accentColor;
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.combinationEnabled = self.currentCombination.count != 0;
    NSArray<NSString *> *initialKeys = self.combinationEnabled ? self.currentCombination : @[self.currentKey];
    self.selectedKeys = [initialKeys mutableCopy];

    UILabel *title = [[UILabel alloc] init];
    title.text = NCLRL(@"选择键值");
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.accessibilityTraits |= UIAccessibilityTraitHeader;

    UISegmentedControl *layout = [[UISegmentedControl alloc] initWithItems:@[@"75%", NCLRL(@"全尺寸")]];
    layout.selectedSegmentIndex = 0;
    layout.accessibilityLabel = NCLRL(@"键盘配列");
    layout.accessibilityIdentifier = @"nclr.touchpad.key-layout";
    [layout addTarget:self action:@selector(layoutChanged:) forControlEvents:UIControlEventValueChanged];
    [layout.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [layout.widthAnchor constraintGreaterThanOrEqualToConstant:160].active = YES;

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.configuration = [UIButtonConfiguration tintedButtonConfiguration];
    [cancel setTitle:NCLRL(@"取消") forState:UIControlStateNormal];
    [cancel.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [cancel addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];

    UILabel *combinationTitle = [[UILabel alloc] init];
    combinationTitle.text = NCLRL(@"组合键");
    combinationTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    combinationTitle.adjustsFontForContentSizeCategory = YES;
    combinationTitle.isAccessibilityElement = NO;
    UISwitch *combination = [[UISwitch alloc] init];
    combination.on = self.combinationEnabled;
    combination.onTintColor = self.accentColor;
    combination.accessibilityLabel = NCLRL(@"组合键");
    combination.accessibilityIdentifier = @"nclr.touchpad.key-combination";
    [combination addTarget:self action:@selector(combinationChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *combinationRow = [[UIStackView alloc] initWithArrangedSubviews:@[combinationTitle, combination]];
    combinationRow.alignment = UIStackViewAlignmentCenter;
    combinationRow.spacing = 8;
    [combinationRow.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;

    self.done = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *doneStyle = [UIButtonConfiguration filledButtonConfiguration];
    doneStyle.title = NCLRL(@"完成");
    self.done.configuration = doneStyle;
    self.done.accessibilityIdentifier = @"nclr.touchpad.key-done";
    [self.done.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [self.done addTarget:self action:@selector(applySelection) forControlEvents:UIControlEventTouchUpInside];

    UIView *leftSpacer = [[UIView alloc] init];
    UIView *rightSpacer = [[UIView alloc] init];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:
        @[title, leftSpacer, layout, rightSpacer, combinationRow, cancel, self.done]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    [leftSpacer.widthAnchor constraintEqualToAnchor:rightSpacer.widthAnchor].active = YES;

    self.keyboard = [[NCLRTouchpadKeyGrid alloc] init];
    self.keyboard.backgroundColor = UIColor.tertiarySystemFillColor;
    self.keyboard.layer.cornerRadius = 12;
    self.keyboardHeight = [self.keyboard.heightAnchor constraintEqualToConstant:246];
    self.keyboardHeight.active = YES;

    NSMutableArray<UIButton *> *otherKeys = [NSMutableArray array];
    for (NSString *key in @[@"MouseLeft", @"MouseMiddle", @"MouseRight", @"Keyboard"]) {
        UIButton *button = [self buttonForKey:key title:NCLRTouchpadKeyTitle(key)];
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [otherKeys addObject:button];
    }
    self.otherKeys = otherKeys;
    UIStackView *footer = [[UIStackView alloc] initWithArrangedSubviews:otherKeys];
    footer.spacing = 8;
    footer.distribution = UIStackViewDistributionFillEqually;

    self.selectedKeysLabel = [[UILabel alloc] init];
    self.selectedKeysLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.selectedKeysLabel.adjustsFontForContentSizeCategory = YES;
    self.selectedKeysLabel.textColor = UIColor.secondaryLabelColor;
    self.selectedKeysLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.selectedKeysLabel.accessibilityLabel = NCLRL(@"已选按键");
    UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:
        @[header, self.selectedKeysLabel, self.keyboard, footer]];
    body.axis = UILayoutConstraintAxisVertical;
    body.spacing = 8;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:body];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [body.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:12],
        [body.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-12],
        [body.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-24],
        [body.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:8],
        [body.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-8],
    ]];
    [self rebuildKeycaps];
    [self refreshSelection];
}

- (NSUInteger)selectionIndexForKey:(NSString *)value {
    NSString *alias = NCLRKeyAlias(value);
    return [self.selectedKeys indexOfObjectPassingTest:^BOOL(NSString *key, NSUInteger index, BOOL *stop) {
        return [NCLRKeyAlias(key) isEqualToString:alias];
    }];
}

- (NSString *)keyForButton:(UIButton *)button {
    return [button.accessibilityIdentifier substringFromIndex:@"nclr.touchpad.key.".length];
}

- (void)styleSelectionForButton:(UIButton *)button {
    BOOL selected = [self selectionIndexForKey:[self keyForButton:button]] != NSNotFound;
    UIColor *selectedInk = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark ? UIColor.blackColor : UIColor.whiteColor;
    }];
    [button setTitleColor:selected ? selectedInk : UIColor.labelColor forState:UIControlStateNormal];
    button.backgroundColor = selected ? self.view.tintColor : UIColor.secondarySystemGroupedBackgroundColor;
    if (selected) button.accessibilityTraits |= UIAccessibilityTraitSelected;
    else button.accessibilityTraits &= ~UIAccessibilityTraitSelected;
}

- (UIButton *)buttonForKey:(NSString *)value title:(NSString *)title {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.secondaryLabelColor forState:UIControlStateHighlighted];
    button.layer.cornerRadius = 5;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.68;
    button.titleLabel.lineBreakMode = NSLineBreakByClipping;
    button.accessibilityIdentifier = [@"nclr.touchpad.key." stringByAppendingString:value];
    button.accessibilityLabel = NCLRTouchpadKeyTitle(value);
    [self styleSelectionForButton:button];
    [button addTarget:self action:@selector(pick:) forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)appendKeycaps:(const NCLRKeycap *)caps count:(NSUInteger)count {
    for (NSUInteger index = 0; index < count; index++) {
        NCLRKeycap keycap = caps[index];
        UIButton *button = [self buttonForKey:NCLRKeycapValue(keycap) title:keycap.title];
        [self.keyboard addSubview:button];
        [self.keycaps addObject:button];
        CGRect frame = CGRectMake(keycap.column, keycap.row > 0 ? keycap.row + 0.25 : 0,
                                  keycap.width ?: 1, keycap.height ?: 1);
        [self.keycapFrames addObject:[NSValue valueWithCGRect:frame]];
    }
}

- (void)rebuildKeycaps {
    for (UIButton *keycap in self.keycaps) [keycap removeFromSuperview];
    self.keycaps = [NSMutableArray array];
    self.keycapFrames = [NSMutableArray array];
    [self appendKeycaps:NCLRMainKeycaps count:sizeof NCLRMainKeycaps / sizeof *NCLRMainKeycaps];
    if (self.fullSize) {
        [self appendKeycaps:NCLRFullKeycaps count:sizeof NCLRFullKeycaps / sizeof *NCLRFullKeycaps];
    } else {
        [self appendKeycaps:NCLRCompactKeycaps count:sizeof NCLRCompactKeycaps / sizeof *NCLRCompactKeycaps];
    }
    self.keyboard.columns = self.fullSize ? 23 : 16;
    self.keyboard.keycapFrames = self.keycapFrames;
    [self.keyboard setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat safeHeight = CGRectGetHeight(self.view.safeAreaLayoutGuide.layoutFrame);
    self.keyboardHeight.constant = MAX(172, MIN(300, safeHeight - (self.combinationEnabled ? 148 : 120)));
}

- (void)layoutChanged:(UISegmentedControl *)sender {
    self.fullSize = sender.selectedSegmentIndex == 1;
    [self rebuildKeycaps];
}

- (void)pick:(UIButton *)sender {
    NSString *value = [self keyForButton:sender];
    if (self.combinationEnabled) {
        NSUInteger index = [self selectionIndexForKey:value];
        if (index == NSNotFound) [self.selectedKeys addObject:value];
        else [self.selectedKeys removeObjectAtIndex:index];
        [self refreshSelection];
        return;
    }
    self.selectedKeys = [NSMutableArray arrayWithObject:value];
    [self applySelection];
}

- (void)combinationChanged:(UISwitch *)sender {
    self.combinationEnabled = sender.on;
    if (!sender.on) {
        NSString *key = self.selectedKeys.firstObject ?: self.currentKey;
        self.selectedKeys = [NSMutableArray arrayWithObject:key];
    }
    [self refreshSelection];
    [self.view setNeedsLayout];
}

- (void)refreshSelection {
    self.done.hidden = !self.combinationEnabled && self.currentCombination.count == 0;
    self.done.enabled = self.selectedKeys.count != 0;
    self.selectedKeysLabel.hidden = !self.combinationEnabled;
    self.selectedKeysLabel.text = self.selectedKeys.count ? NCLRTouchpadKeysTitle(self.selectedKeys)
                                                          : NCLRL(@"点选要一起触发的按键");
    self.selectedKeysLabel.accessibilityValue = self.selectedKeysLabel.text;
    for (UIButton *button in self.keycaps) [self styleSelectionForButton:button];
    for (UIButton *button in self.otherKeys) [self styleSelectionForButton:button];
}

- (void)applySelection {
    if (self.selectedKeys.count == 0) return;
    if (self.onPick) self.onPick([self.selectedKeys copy], self.combinationEnabled);
    [self close];
}

- (void)close {
    [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

@end

@interface NCLRTouchpadEditorController () <UIDocumentPickerDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) NCLRTouchpadProfile *profile;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NCLRTouchpadRecord *> *> *layouts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSData *> *importedImages;
@property (nonatomic, strong) NCLRTouchpadCanvas *canvas;
@property (nonatomic, strong) UIStackView *workspace;
@property (nonatomic, strong) UIStackView *inspector;
@property (nonatomic, strong) NSLayoutConstraint *inspectorWidth;
@property (nonatomic, strong) NSLayoutConstraint *canvasHeightLimit;
@property (nonatomic, copy) NSString *scene;
@property (nonatomic, copy) NSString *selectedIdentifier;
@property (nonatomic, copy) NSString *importScene;
@property (nonatomic, copy) NSString *importIdentifier;
@property (nonatomic, copy) NSArray<NCLRTouchpadRecord *> *recordsBeforeDrag;
@property (nonatomic, assign) CGPoint dragOrigin;
@property (nonatomic, strong) UISlider *xSlider;
@property (nonatomic, strong) UISlider *ySlider;
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UISlider *widthSlider;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UILabel *opacityValue;
@end

@implementation NCLRTouchpadEditorController

- (instancetype)initWithProfile:(NCLRTouchpadProfile *)profile {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _profile = profile;
    _layouts = [profile.layouts mutableCopy];
    _importedImages = [NSMutableDictionary dictionary];
    _scene = NCLRTouchpadWorld;
    _selectedIdentifier = @"move";
    return self;
}

- (UIStackView *)column:(NSArray<UIView *> *)views spacing:(CGFloat)spacing {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = spacing;
    return stack;
}

- (UILabel *)label:(NSString *)title style:(UIFontTextStyle)style {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = UIColor.labelColor;
    label.numberOfLines = 0;
    return label;
}

- (UIButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary {
    UIButtonConfiguration *configuration = primary ? UIButtonConfiguration.filledButtonConfiguration
                                                   : UIButtonConfiguration.tintedButtonConfiguration;
    configuration.title = title;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.configuration = configuration;
    if (action) [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return button;
}

- (UISegmentedControl *)segments:(NSArray<NSString *> *)items label:(NSString *)label action:(SEL)action {
    UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:items];
    control.accessibilityLabel = label;
    [control addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [control.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return control;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    UILabel *title = [self label:NCLRL(@"编辑布局") style:UIFontTextStyleTitle2];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    UIButton *cancel = [self button:NCLRL(@"取消") action:@selector(cancel) primary:NO];
    UIButton *save = [self button:NCLRL(@"保存") action:@selector(save) primary:YES];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, cancel, save]];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8;
    [title setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [cancel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [save setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [cancel.widthAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;
    [save.widthAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;

    UISegmentedControl *scenes = [self segments:NCLRTouchpadSceneTitles() label:NCLRL(@"所在场景")
                                          action:@selector(sceneChanged:)];
    scenes.selectedSegmentIndex = 0;
    self.canvas = [[NCLRTouchpadCanvas alloc] initWithProfile:self.profile];
    self.canvas.draftLayouts = self.layouts;
    NSLayoutConstraint *canvasAspect = [self.canvas.heightAnchor constraintEqualToAnchor:self.canvas.widthAnchor
                                                                            multiplier:9.0 / 16.0];
    canvasAspect.priority = UILayoutPriorityDefaultHigh;
    self.canvasHeightLimit = [self.canvas.heightAnchor constraintLessThanOrEqualToConstant:520];
    [NSLayoutConstraint activateConstraints:@[
        canvasAspect,
        [self.canvas.heightAnchor constraintGreaterThanOrEqualToConstant:150],
        self.canvasHeightLimit,
    ]];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;
    [self.canvas addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tap:)];
    [tap requireGestureRecognizerToFail:pan];
    [self.canvas addGestureRecognizer:tap];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(previewPress:)];
    press.minimumPressDuration = 0.05;
    press.cancelsTouchesInView = NO;
    [tap requireGestureRecognizerToFail:press];
    [self.canvas addGestureRecognizer:press];

    UIButton *add = [self button:NCLRL(@"添加按键") action:@selector(addButton) primary:NO];
    UIButton *reset = [self button:NCLRL(@"恢复默认") action:@selector(confirmReset) primary:NO];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[add, reset]];
    actions.spacing = 8;
    actions.distribution = UIStackViewDistributionFillEqually;

    self.inspector = [self column:@[] spacing:8];
    self.inspector.layoutMarginsRelativeArrangement = YES;
    self.inspector.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(12, 14, 12, 14);
    self.inspector.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.inspector.layer.cornerRadius = 12;
    self.inspectorWidth = [self.inspector.widthAnchor constraintEqualToConstant:290];
    self.workspace = [self column:@[[self column:@[scenes, self.canvas, actions] spacing:10], self.inspector]
                            spacing:14];
    self.workspace.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [scroll.panGestureRecognizer requireGestureRecognizerToFail:pan];
    [scroll addSubview:self.workspace];
    [self.view addSubview:header];
    [self.view addSubview:scroll];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:8],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
        [self.workspace.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16],
        [self.workspace.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16],
        [self.workspace.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [self.workspace.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
    ]];
    [self refreshCanvas];
    [self rebuildInspector];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    BOOL wide = CGRectGetWidth(safe) >= 700;
    UILayoutConstraintAxis axis = wide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    if (self.workspace.axis != axis) {
        self.inspectorWidth.active = NO;
        self.workspace.axis = axis;
        self.workspace.alignment = wide ? UIStackViewAlignmentTop : UIStackViewAlignmentFill;
        self.inspectorWidth.active = wide;
    }
    self.canvasHeightLimit.constant = MAX(150, MIN(520, CGRectGetHeight(safe) - 184));
}

- (NCLRTouchpadRecord *)selectedRecord {
    return NCLRTouchpadRecordNamed(self.canvas.records, self.selectedIdentifier);
}

- (NSString *)setupIdentifier {
    if ([self.scene isEqualToString:NCLRTouchpadWorld]) return @"move";
    NSArray *records = self.layouts[self.scene];
    for (NCLRTouchpadRecord *record in records) {
        if (NCLRTouchpadMenuEscape(record[@"id"])) return record[@"id"];
    }
    return records.count ? records.firstObject[@"id"] : nil;
}

- (void)showDeletedSetup {
    NSUInteger scene = [NCLRTouchpadScenes() indexOfObject:self.scene];
    NSString *title = NCLRTouchpadSceneTitles()[scene];
    UIView *empty = [self column:@[
        [self label:NCLRL(@"这个菜单没有可显示的按键") style:UIFontTextStyleHeadline],
        [self label:[NSString stringWithFormat:NCLRL(@"%@布局已清除。之后再进入此菜单不会自动补回按键。"), title]
             style:UIFontTextStyleFootnote],
    ] spacing:4];
    empty.isAccessibilityElement = YES;
    empty.accessibilityLabel = [NSString stringWithFormat:NCLRL(@"%@没有按键"), title];
    [self.inspector addArrangedSubview:empty];
}

- (UILabel *)menuDescription {
    UILabel *label = [self label:
        NCLRL(@"官方 Esc：启动器与游戏共用同一套 15×15 普通/按下图。可拖动、缩放和调透明度；删除后此菜单保持没有触控 Esc。")
        style:UIFontTextStyleCaption1];
    label.textColor = UIColor.secondaryLabelColor;
    label.accessibilityLabel = NCLRL(@"官方 Esc 说明");
    return label;
}

- (void)refreshCanvas {
    self.canvas.scene = self.scene;
    self.canvas.draftLayouts = self.layouts;
    self.canvas.selectedIdentifier = self.selectedIdentifier;
    [self.canvas setNeedsDisplay];
}

- (void)selectIdentifier:(NSString *)identifier {
    if ([self.selectedIdentifier isEqualToString:identifier]) return;
    [self.view endEditing:YES];
    self.selectedIdentifier = identifier;
    [self refreshCanvas];
    [self rebuildInspector];
}

- (void)sceneChanged:(UISegmentedControl *)sender {
    [self.view endEditing:YES];
    self.scene = NCLRTouchpadScenes()[sender.selectedSegmentIndex];
    self.selectedIdentifier = [self setupIdentifier];
    [self refreshCanvas];
    [self rebuildInspector];
}

- (void)updateRecord:(NCLRTouchpadRecord *)record {
    NCLRTouchpadRecord *normalized = NCLRTouchpadNormalizeRecord(self.scene, record);
    if (!normalized) return;
    NSMutableArray *records = [self.layouts[self.scene] mutableCopy];
    NSUInteger index = [records indexOfObjectPassingTest:^BOOL(NCLRTouchpadRecord *item, NSUInteger index, BOOL *stop) {
        return [item[@"id"] isEqual:normalized[@"id"]];
    }];
    if (index == NSNotFound) [records addObject:normalized];
    else records[index] = normalized;
    self.layouts[self.scene] = [records copy];
    [self refreshCanvas];
}

- (void)tap:(UITapGestureRecognizer *)recognizer {
    NCLRTouchpadRecord *record = [self.canvas recordAtPoint:[recognizer locationInView:self.canvas]];
    if (record) [self selectIdentifier:record[@"id"]];
}

- (void)previewPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        CGPoint point = [recognizer locationInView:self.canvas];
        NCLRTouchpadRecord *record = [self.canvas recordAtPoint:point];
        self.canvas.pressedIdentifier = record ? record[@"id"] : nil;
        // A press selects too, matching the game's finger target.
        if (record) [self selectIdentifier:record[@"id"]];
    } else if (recognizer.state == UIGestureRecognizerStateEnded ||
               recognizer.state == UIGestureRecognizerStateCancelled ||
               recognizer.state == UIGestureRecognizerStateFailed) {
        self.canvas.pressedIdentifier = nil;
    }
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)recognizer;
    CGPoint point = [pan locationInView:self.canvas];
    CGPoint delta = [pan translationInView:self.canvas];
    return [self.canvas recordAtPoint:CGPointMake(point.x - delta.x, point.y - delta.y)] != nil;
}

- (void)drag:(UIPanGestureRecognizer *)recognizer {
    CGSize viewport = self.canvas.bounds.size;
    if (viewport.width <= 0 || viewport.height <= 0) return;
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        CGPoint point = [recognizer locationInView:self.canvas];
        CGPoint delta = [recognizer translationInView:self.canvas];
        NCLRTouchpadRecord *record = [self.canvas recordAtPoint:CGPointMake(point.x - delta.x, point.y - delta.y)];
        if (!record) record = [self.canvas recordAtPoint:point];
        if (!record) return;
        [self selectIdentifier:record[@"id"]];
        self.recordsBeforeDrag = self.layouts[self.scene];
        CGRect rect = NCLRTouchpadRect(record, viewport);
        self.dragOrigin = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    }
    if (!self.recordsBeforeDrag) return;
    if (recognizer.state == UIGestureRecognizerStateCancelled || recognizer.state == UIGestureRecognizerStateFailed) {
        self.layouts[self.scene] = self.recordsBeforeDrag;
        self.recordsBeforeDrag = nil;
        [self refreshCanvas];
    } else if (recognizer.state == UIGestureRecognizerStateChanged || recognizer.state == UIGestureRecognizerStateEnded) {
        CGPoint delta = [recognizer translationInView:self.canvas];
        NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
        if (record) {
            record[@"x"] = @((self.dragOrigin.x + delta.x) / viewport.width);
            record[@"y"] = @((self.dragOrigin.y + delta.y) / viewport.height);
            CGRect clamped = NCLRTouchpadRect(record, viewport);
            record[@"x"] = @(CGRectGetMidX(clamped) / viewport.width);
            record[@"y"] = @(CGRectGetMidY(clamped) / viewport.height);
            [self updateRecord:record];
        }
        if (recognizer.state == UIGestureRecognizerStateEnded) self.recordsBeforeDrag = nil;
    }
    [self syncGeometryControls];
}

- (NSString *)titleForRecord:(NCLRTouchpadRecord *)record {
    if ([record[@"id"] isEqualToString:@"move"]) {
        return [self.profile.movement isEqualToString:@"joystick"] ? NCLRL(@"摇杆") : NCLRL(@"十字键");
    }
    return NCLRTouchpadRecordLabel(self.scene, record);
}

- (UIMenu *)recordMenu {
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NCLRTouchpadRecord *record in self.canvas.records) {
        NSString *identifier = record[@"id"];
        UIAction *action = [UIAction actionWithTitle:[self titleForRecord:record] image:nil identifier:nil
            handler:^(UIAction *choice) { [weakSelf selectIdentifier:identifier]; }];
        action.state = [identifier isEqualToString:self.selectedIdentifier] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }
    return [UIMenu menuWithTitle:NCLRL(@"选择按键") children:actions];
}

- (UISlider *)geometrySlider:(NSString *)title min:(CGFloat)minimum max:(CGFloat)maximum {
    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = minimum;
    slider.maximumValue = maximum;
    slider.accessibilityLabel = title;
    [slider.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [slider addTarget:self action:@selector(geometryChanged:) forControlEvents:UIControlEventValueChanged];
    return slider;
}

- (UIStackView *)geometryRow:(UISlider *)slider {
    UILabel *label = [self label:slider.accessibilityLabel style:UIFontTextStyleFootnote];
    label.isAccessibilityElement = NO;
    [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, slider]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return row;
}

- (UIStackView *)opacityRow {
    UISlider *slider = [self geometrySlider:NCLRL(@"不透明度") min:NCLRTouchpadMinimumOpacity max:1.0];
    slider.accessibilityIdentifier = @"nclr.touchpad.control-opacity";
    slider.accessibilityValue = @"100%";
    [slider removeTarget:self action:@selector(geometryChanged:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *value = [self label:@"100%" style:UIFontTextStyleFootnote];
    value.textAlignment = NSTextAlignmentRight;
    value.accessibilityLabel = NCLRL(@"不透明度百分比");
    [value.widthAnchor constraintGreaterThanOrEqualToConstant:42].active = YES;
    UILabel *title = [self label:NCLRL(@"不透明度") style:UIFontTextStyleFootnote];
    title.isAccessibilityElement = NO;
    UIStackView *sliderRow = [[UIStackView alloc] initWithArrangedSubviews:@[slider, value]];
    sliderRow.alignment = UIStackViewAlignmentCenter;
    sliderRow.spacing = 8;
    UIStackView *row = [self column:@[title, sliderRow] spacing:2];
    self.opacitySlider = slider;
    self.opacityValue = value;
    return row;
}

- (void)addSwitch:(NSString *)title on:(BOOL)on action:(SEL)action {
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = on;
    toggle.accessibilityLabel = title;
    [toggle addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    UILabel *label = [self label:title style:UIFontTextStyleFootnote];
    label.isAccessibilityElement = NO;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [self.inspector addArrangedSubview:row];
}

- (void)rebuildInspector {
    for (UIView *view in self.inspector.arrangedSubviews) [view removeFromSuperview];
    NCLRTouchpadRecord *record = [self selectedRecord];
    if (!record) {
        if (![self.scene isEqualToString:NCLRTouchpadWorld] && self.layouts[self.scene].count == 0) {
            [self showDeletedSetup];
        }
        return;
    }
    UIButton *selection = [self button:[self titleForRecord:record] action:nil primary:NO];
    selection.menu = [self recordMenu];
    selection.showsMenuAsPrimaryAction = YES;
    selection.accessibilityLabel = NCLRL(@"选择按键");
    selection.accessibilityValue = [self titleForRecord:record];
    [self.inspector addArrangedSubview:selection];
    if (NCLRTouchpadMenuEscape(record[@"id"])) {
        [self.inspector addArrangedSubview:[self menuDescription]];
    }
    [self addSwitch:NCLRL(@"在键鼠模式下仍然显示") on:[record[NCLRShowInKeyboardMouseMode] boolValue]
             action:@selector(keyboardMouseVisibilityChanged:)];
    if ([record[@"id"] isEqualToString:@"sprint"]) {
        UISegmentedControl *trigger = [self segments:@[NCLRL(@"按住"), NCLRL(@"点按")] label:NCLRL(@"疾跑触发模式")
                                              action:@selector(sprintTriggerChanged:)];
        trigger.selectedSegmentIndex = [record[@"trigger"] isEqualToString:@"hold"] ? 0 : 1;
        [self.inspector addArrangedSubview:[self column:@[
            [self label:NCLRL(@"触发模式") style:UIFontTextStyleFootnote], trigger
        ] spacing:3]];
    }
    if (record[@"key"]) {
        NSString *keyTitle = NCLRTouchpadKeysTitle(record[@"keys"] ?: @[record[@"key"]]);
        UIButton *key = [self button:keyTitle action:@selector(chooseKeyValue) primary:NO];
        key.accessibilityLabel = NCLRL(@"对应键值");
        key.accessibilityValue = keyTitle;
        [self.inspector addArrangedSubview:[self column:@[[self label:NCLRL(@"对应键值") style:UIFontTextStyleFootnote], key] spacing:3]];
    }

    self.xSlider = [self geometrySlider:NCLRL(@"水平位置") min:0 max:1];
    self.ySlider = [self geometrySlider:NCLRL(@"垂直位置") min:0 max:1];
    BOOL freeAspect = record[@"key"] && !record[@"background"];
    self.sizeSlider = [self geometrySlider:freeAspect ? NCLRL(@"高度") : NCLRL(@"大小")
                                       min:NCLRTouchpadMinSize max:NCLRTouchpadMaxSize];
    self.widthSlider = nil;
    [self.inspector addArrangedSubview:[self geometryRow:self.xSlider]];
    [self.inspector addArrangedSubview:[self geometryRow:self.ySlider]];
    [self.inspector addArrangedSubview:[self geometryRow:self.sizeSlider]];
    if (freeAspect) {
        self.widthSlider = [self geometrySlider:NCLRL(@"宽度") min:NCLRTouchpadMinSize max:NCLRTouchpadMaxSize];
        [self.inspector addArrangedSubview:[self geometryRow:self.widthSlider]];
    }
    [self syncGeometryControls];
    [self.inspector addArrangedSubview:[self opacityRow]];
    [self syncOpacityControls];
    if (record[@"key"]) [self addButtonProperties:record];
}

- (void)syncGeometryControls {
    NCLRTouchpadRecord *record = [self selectedRecord];
    self.xSlider.value = [record[@"x"] doubleValue];
    self.ySlider.value = [record[@"y"] doubleValue];
    CGFloat width = [record[@"width"] doubleValue];
    CGFloat height = [record[@"height"] doubleValue];
    self.sizeSlider.value = self.widthSlider ? height : MAX(width, height);
    self.widthSlider.value = width;
}

- (void)geometryChanged:(UISlider *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record) return;
    if (sender == self.xSlider) record[@"x"] = @(sender.value);
    else if (sender == self.ySlider) record[@"y"] = @(sender.value);
    else if (self.widthSlider) {
        record[@"height"] = @(self.sizeSlider.value);
        record[@"width"] = @(self.widthSlider.value);
    } else {
        CGFloat width = [record[@"width"] doubleValue];
        CGFloat height = [record[@"height"] doubleValue];
        CGFloat scale = sender.value / MAX(width, height);
        record[@"width"] = @(width * scale);
        record[@"height"] = @(height * scale);
    }
    [self updateRecord:record];
}

- (void)syncOpacityControls {
    NCLRTouchpadRecord *record = [self selectedRecord];
    CGFloat opacity = NCLRTouchpadOpacity(record[@"opacity"]);
    self.opacitySlider.value = opacity;
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", opacity * 100.0];
    self.opacitySlider.accessibilityValue = self.opacityValue.text;
}

- (void)opacityChanged:(UISlider *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record) return;
    record[@"opacity"] = @(NCLRTouchpadOpacity(@(sender.value)));
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", sender.value * 100.0];
    sender.accessibilityValue = self.opacityValue.text;
    [self updateRecord:record];
}

- (void)keyboardMouseVisibilityChanged:(UISwitch *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record) return;
    record[NCLRShowInKeyboardMouseMode] = @(sender.on);
    [self updateRecord:record];
}

- (void)chooseKeyValue {
    NCLRTouchpadRecord *record = [self selectedRecord];
    if (!record[@"key"]) return;
    NSString *identifier = record[@"id"];
    NSString *scene = self.scene;
    NCLRTouchpadKeyPickerController *picker = [[NCLRTouchpadKeyPickerController alloc] init];
    picker.currentKey = record[@"key"];
    picker.currentCombination = record[@"keys"];
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    picker.accentColor = self.view.tintColor;
    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(NSArray<NSString *> *keys, BOOL combination) {
        NCLRTouchpadEditorController *editor = weakSelf;
        NSMutableDictionary *selected = [[editor selectedRecord] mutableCopy];
        if (![editor.scene isEqualToString:scene] || ![selected[@"id"] isEqual:identifier]) return;
        selected[@"key"] = keys.firstObject;
        if (combination) selected[@"keys"] = keys;
        else [selected removeObjectForKey:@"keys"];
        [editor updateRecord:selected];
        [editor rebuildInspector];
    };
    [self.view endEditing:YES];
    [self presentViewController:picker animated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

- (void)addButtonProperties:(NCLRTouchpadRecord *)record {
    UILabel *nameTitle = [self label:NCLRL(@"显示名称") style:UIFontTextStyleFootnote];
    nameTitle.isAccessibilityElement = NO;
    UITextField *name = [[UITextField alloc] init];
    name.borderStyle = UITextBorderStyleRoundedRect;
    name.text = record[@"label"];
    name.placeholder = NCLRTouchpadKeysTitle(record[@"keys"] ?: @[record[@"key"]]);
    name.accessibilityLabel = NCLRL(@"显示名称");
    name.returnKeyType = UIReturnKeyDone;
    name.delegate = self;
    [name.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [name addTarget:self action:@selector(labelChanged:) forControlEvents:UIControlEventEditingChanged];
    [self.inspector addArrangedSubview:[self column:@[nameTitle, name] spacing:3]];

    UIButton *background = [self button:record[@"background"] ? NCLRL(@"更换图片") : NCLRL(@"上传图片")
                                  action:@selector(chooseImage) primary:NO];
    NSMutableArray *backgroundOptions = [NSMutableArray arrayWithObject:background];
    if (record[@"background"]) {
        [backgroundOptions addObject:[self button:NCLRL(@"用默认背景") action:@selector(useDefaultBackground) primary:NO]];
    }
    UIStackView *backgroundActions = [[UIStackView alloc] initWithArrangedSubviews:backgroundOptions];
    backgroundActions.distribution = UIStackViewDistributionFillEqually;
    backgroundActions.spacing = 8;
    [self.inspector addArrangedSubview:[self column:@[[self label:NCLRL(@"按键背景") style:UIFontTextStyleFootnote], backgroundActions] spacing:3]];

    UISegmentedControl *trigger = [self segments:@[NCLRL(@"单击"), NCLRL(@"按住"), NCLRL(@"连点")] label:NCLRL(@"触发模式")
                                            action:@selector(triggerChanged:)];
    NSInteger index = [@[@"tap", @"hold", @"repeat"] indexOfObject:record[@"trigger"] ?: @"hold"];
    trigger.selectedSegmentIndex = index == NSNotFound ? 1 : index;
    [self.inspector addArrangedSubview:[self column:@[[self label:NCLRL(@"触发模式") style:UIFontTextStyleFootnote], trigger] spacing:3]];

    if ([self.scene isEqualToString:NCLRTouchpadWorld]) {
        [self addSwitch:NCLRL(@"按住时可滑动视角") on:[record[@"swipe"] boolValue] action:@selector(swipeChanged:)];
    }
    UIButton *remove = [self button:NCLRL(@"删除按键") action:@selector(removeButton) primary:NO];
    UIButtonConfiguration *configuration = remove.configuration;
    configuration.baseForegroundColor = UIColor.systemRedColor;
    remove.configuration = configuration;
    [self.inspector addArrangedSubview:remove];
}

- (void)addButton {
    NSString *identifier = [@"custom-" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    [self updateRecord:@{@"id": identifier, @"x": @0.5, @"y": @0.5, @"width": @0.16,
                         @"height": @0.12, @"key": @"Space", @"trigger": @"hold", @"swipe": @NO,
                         @"opacity": @1.0}];
    [self selectIdentifier:identifier];
}

- (void)removeButton {
    NSString *identifier = self.selectedIdentifier;
    if (!identifier.length) return;
    NCLRTouchpadRecord *record = [self selectedRecord];
    if (!record) return;
    // Decorative built-ins such as Move stay part of the scene. The menu Esc
    // is a layout row without a key and may be deleted; world controls keep
    // their fixed role.
    if (!record[@"key"] && [self.scene isEqualToString:NCLRTouchpadWorld]) return;
    BOOL removingLastMenuKey = ![self.scene isEqualToString:NCLRTouchpadWorld] &&
        self.layouts[self.scene].count == 1;
    BOOL removingEscape = NCLRTouchpadMenuEscape(identifier);
    NSArray *records = [self.layouts[self.scene] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:
        ^BOOL(NCLRTouchpadRecord *record, NSDictionary *bindings) { return ![record[@"id"] isEqual:identifier]; }]];
    self.layouts[self.scene] = records;
    if (removingLastMenuKey) {
        NSUInteger sceneIndex = [NCLRTouchpadScenes() indexOfObject:self.scene];
        NSString *name = NCLRTouchpadSceneTitles()[sceneIndex];
        UIAlertController *notice = [UIAlertController alertControllerWithTitle:
            [NSString stringWithFormat:NCLRL(@"已清除%@按键"), name]
            message:NCLRL(@"这个菜单会保留系统自带的关闭入口；触控 ESC 不再绘制，也不会再出现透明的点击区域。")
            preferredStyle:UIAlertControllerStyleAlert];
        [notice addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:notice animated:YES completion:nil];
    }
    // An explicit empty array must stay empty: saved menu defaults are only
    // added for a missing layout, not for a deliberately cleared one.
    NSString *next = [self.scene isEqualToString:NCLRTouchpadWorld] ? @"move"
        : removingEscape ? records.firstObject[@"id"] : identifier;
    [self selectIdentifier:next ?: @""];
    [self refreshCanvas];
}

- (void)labelChanged:(UITextField *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record[@"key"]) return;
    record[@"label"] = sender.text ?: @"";
    [self updateRecord:record];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)triggerChanged:(UISegmentedControl *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record[@"key"]) return;
    record[@"trigger"] = @[@"tap", @"hold", @"repeat"][sender.selectedSegmentIndex];
    [self updateRecord:record];
}

- (void)sprintTriggerChanged:(UISegmentedControl *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (![record[@"id"] isEqualToString:@"sprint"]) return;
    record[@"trigger"] = sender.selectedSegmentIndex == 0 ? @"hold" : @"tap";
    [self updateRecord:record];
}

- (void)swipeChanged:(UISwitch *)sender {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record[@"key"]) return;
    record[@"swipe"] = @(sender.on);
    [self updateRecord:record];
}

- (void)chooseImage {
    if (![self selectedRecord][@"key"]) return;
    self.importScene = self.scene;
    self.importIdentifier = self.selectedIdentifier;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url || ![self.scene isEqualToString:self.importScene] ||
        ![self.selectedIdentifier isEqualToString:self.importIdentifier]) return;
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record[@"key"]) return;

    NSError *error = nil;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = NCLRTouchpadReadImage(url, &error);
    if (scoped) [url stopAccessingSecurityScopedResource];
    CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @512,
    };
    CGImageRef thumbnail = source ? CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options) : NULL;
    if (source) CFRelease(source);
    UIImage *image = thumbnail ? [UIImage imageWithCGImage:thumbnail] : nil;
    if (thumbnail) CGImageRelease(thumbnail);
    NSData *png = image ? UIImagePNGRepresentation(image) : nil;
    if (!png) {
        [self showError:error ?: NCLRTouchpadError(NCLRL(@"无法读取这张图片。"))];
        return;
    }

    NSString *filename = [NSUUID.UUID.UUIDString.lowercaseString stringByAppendingPathExtension:@"png"];
    self.importedImages[filename] = png;
    NSMutableDictionary *previews = [self.canvas.draftImages mutableCopy] ?: [NSMutableDictionary dictionary];
    previews[filename] = image;
    self.canvas.draftImages = previews;
    CGFloat extent = MAX([record[@"width"] doubleValue], [record[@"height"] doubleValue]);
    CGFloat scale = extent / MAX(image.size.width, image.size.height);
    record[@"width"] = @(image.size.width * scale);
    record[@"height"] = @(image.size.height * scale);
    record[@"background"] = filename;
    [self updateRecord:record];
    [self rebuildInspector];
}

- (void)useDefaultBackground {
    NSMutableDictionary *record = [[self selectedRecord] mutableCopy];
    if (!record[@"background"]) return;
    [record removeObjectForKey:@"background"];
    [self updateRecord:record];
    [self rebuildInspector];
}

- (void)resetCurrentScene {
    if ([self.scene isEqualToString:NCLRTouchpadWorld]) {
        self.layouts[self.scene] = @[];
    } else if ([self.scene isEqualToString:NCLRTouchpadChat]) {
        self.layouts[self.scene] = NCLRTouchpadDefaultChatRecords();
    } else {
        self.layouts[self.scene] = @[NCLRTouchpadDefaultMenuRecord()];
    }
    self.selectedIdentifier = [self setupIdentifier];
    [self refreshCanvas];
    [self rebuildInspector];
}

- (void)confirmReset {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"恢复当前场景的默认布局？")
        message:NCLRL(@"此场景的自定义按键和位置将被重置。") preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"恢复默认") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [weakSelf resetCurrentScene];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"触控布局")
        message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)save {
    [self.view endEditing:YES];
    NSError *error = nil;
    if (![self.profile saveLayouts:self.layouts images:self.importedImages error:&error]) {
        [self showError:error];
        return;
    }
    [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

- (void)cancel {
    if ([self.layouts isEqual:self.profile.layouts]) {
        [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"放弃布局更改？")
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"继续编辑") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"放弃更改") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [weakSelf dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
