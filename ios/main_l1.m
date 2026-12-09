#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "NCLRSidebar.h"
#import "NCLRAccountSheets.h"
#import "NCLRTouchpad.h"
#import "NCLRResourceDownloader.h"
#import "NCLRLocalization.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreImage/CoreImage.h>
#import <GameController/GameController.h>
#import <SceneKit/SceneKit.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <AuthenticationServices/AuthenticationServices.h>
#import <SafariServices/SafariServices.h>
#import <QuartzCore/QuartzCore.h>
#import <stdlib.h>
#import <os/lock.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <limits.h>
#include <execinfo.h>
#include <signal.h>
#include <pthread.h>
#include <sys/ucontext.h>
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <errno.h>
#include <dispatch/dispatch.h>

extern int horizon_ios_run(const char *resources, const char *game_dir);
extern void horizon_ios_add_motion(double dx, double dy);
extern void horizon_ios_set_hardware_input(int attached, int mouse);
extern int horizon_ios_pointer_hidden(void);
extern void horizon_ios_hardware_key(uint16_t usage, int pressed, int repeat, uint8_t modifiers);
extern void horizon_ios_hardware_mouse_motion(double dx, double dy, double x, double y);
extern void horizon_ios_hardware_mouse_button(int button, int pressed);
extern void horizon_ios_hardware_mouse_scroll(double dx, double dy);
extern void horizon_ios_gamepad_state(uint32_t buttons, float left_x, float left_y,
                                      float right_x, float right_y, float left_trigger,
                                      float right_trigger);
extern void horizon_ios_set_gamepad_attached(int attached);
extern void horizon_ios_text_commit(const char *text);
extern void horizon_ios_set_text_input_hooks(void (*begin)(void), void (*end)(void));
extern void horizon_ios_touch(uint64_t touch_id, int phase, double x, double y);

// One translation unit, and C requires a declaration before a call: the
// diagnostics below are used by the early engine-start path.
static void NCLRLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// Game liveness: the display link the launcher starts before the engine bumps
// this once per displayed frame from the main thread, and a timer on another
// queue notices when it stops.
static _Atomic uint64_t NCLREngineFrameTicks = 0;
static _Atomic int NCLREngineRunActive = 0;

static BOOL NCLRPointerLockWanted = NO;
static BOOL NCLRHardwareGameActive = NO;

// ---------------------------------------------------------------------------
// Hosts such as LiveContainer run this executable on a main thread whose stack
// is fixed at ~1 MB, so the linker's -stack_size setting (160 MB) is ignored.
// The engine needs far more than 1 MB of stack, so running it directly on such
// a thread overflows the stack (SIGSEGV, code 2) and the app vanishes. When the
// main thread's stack is too small we move the SP onto a freshly allocated
// 136 MB region for the duration of the run; thread identity stays "main",
// which is what UIKit requires.
// ---------------------------------------------------------------------------
// Minimum stack the engine needs on the thread that enters wasm: 128 MiB of
// guest stack plus headroom for the host frames that share it. Native builds
// get this from the linker (-stack_size 0xA000000); a host such as
// LiveContainer runs the guest on its own main thread, whose stack is far
// smaller, so we move the stack pointer onto a region of this size for the
// duration of the run. Thread identity is unchanged, which is what UIKit needs.
#define NCLR_ENGINE_STACK_BYTES (136ULL * 1024 * 1024)

static void *NCLRBigStackBase = NULL;
static size_t NCLRBigStackSize = 0;
// Original stack pointer saved before switching, so an abnormal exit (ObjC/C++
// exception) can restore it even when the frame's locals are unreachable.
static void *NCLRSavedStackPointer = NULL;

/// Reads 1 while the engine runs on the stack this shell installed.
///
/// `horizon-guest-stack` refuses to enter guest code unless the calling thread
/// reports 136 MiB of stack, and that answer comes from the thread's registered
/// stack size, which cannot change after the thread starts. A host such as
/// LiveContainer runs this app on a 1 MB main thread, so the engine would keep
/// refusing every wasm call even after the stack pointer was moved onto a big
/// enough region. The engine asks this while checking; the shell answers with
/// the state it actually installed.
int horizon_ios_guest_stack_installed(void) {
    return NCLRSavedStackPointer != NULL ? 1 : 0;
}

/// A frozen game still shows its last frame and nothing else reports it. While
/// the engine runs, a timer on its own queue compares the display link's frame
/// count: when the main thread stops servicing the run loop the count stops
/// moving, and the next lines of the startup log say so instead of the log
/// simply ending at the last stage line.
static void NCLRStartStallWatchdog(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    dispatch_queue_t queue = dispatch_queue_create("ktan.stall-watchdog", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5ull * NSEC_PER_SEC),
                              5ull * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        static uint64_t previous;
        static BOOL stalled;
        if (!NCLREngineRunActive) {
            stalled = NO;
            return;
        }
        uint64_t ticks = NCLREngineFrameTicks;
        if (ticks == previous) {
            if (!stalled) {
                stalled = YES;
                NCLRLog(@"engine stalled: no frame has been serviced for 5 s");
            }
        } else {
            if (stalled) {
                stalled = NO;
                NCLRLog(@"engine resumed: frames are being serviced again");
            }
            previous = ticks;
        }
    });
    dispatch_resume(timer);
}

typedef int (*NCLRLaunchFn)(const char *, const char *);

static int NCLRRunHorizonOnAdequateStack(const char *resources, const char *game) {
    NCLRSavedStackPointer = NULL;

    size_t mainStack = pthread_get_stacksize_np(pthread_self());

    // Only skip the switch when the current thread already has at least the
    // engine's requirement. A host that hands us an intermediate size (more
    // than a few MiB but less than 136 MiB) would otherwise overflow.
    if (mainStack >= NCLR_ENGINE_STACK_BYTES) {
        return horizon_ios_run(resources, game);
    }

    if (NCLRBigStackBase == NULL) {
        NCLRBigStackSize = NCLR_ENGINE_STACK_BYTES;
        NCLRBigStackBase = mmap(NULL, NCLRBigStackSize, PROT_READ | PROT_WRITE,
                               MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (NCLRBigStackBase == MAP_FAILED) {
            NCLRBigStackBase = NULL;
            fprintf(stderr, "NCLR: cannot allocate %zu MiB stack: %s\n",
                    NCLRBigStackSize / (1024 * 1024), strerror(errno));
            fflush(stderr);
            return horizon_ios_run(resources, game);
        }
        // Guard page at the low end of the downward-growing stack.
        if (mprotect(NCLRBigStackBase, 4096, PROT_NONE) != 0) {
            fprintf(stderr, "NCLR: cannot protect stack guard page: %s\n",
                    strerror(errno));
            fflush(stderr);
        }
        fprintf(stderr, "NCLR: main thread stack %zu KiB < %zu MiB; switching "
                        "to %zu MiB stack for engine run\n",
                mainStack / 1024, NCLRBigStackSize / (1024 * 1024),
                NCLRBigStackSize / (1024 * 1024));
        fflush(stderr);
    }

    void *stackTop = (char *)NCLRBigStackBase + NCLRBigStackSize;
    stackTop = (void *)((uintptr_t)stackTop & ~((uintptr_t)15));

    // Capture the original stack pointer into a global before switching, so an
    // abnormal exit (ObjC/C++ exception) can restore it even if the frame's
    // locals are not reachable. This runs on the original stack.
    void *originalSp = NULL;
    __asm__ volatile("mov %0, sp" : "=r"(originalSp));
    NCLRSavedStackPointer = originalSp;

    long result = 0;
    void *savedSp = NULL;
    NCLRLaunchFn fn = horizon_ios_run;

    // Caller-saved registers x0-x17 and lr are destroyed by the call; listing
    // them forces the compiler to spill anything live (notably savedSp) across
    // the asm instead of keeping it in a clobbered register. x18 is the
    // platform-reserved register on Darwin: it must not be named in a clobber
    // list (clang rejects it) and a callee must leave it alone anyway.
    @try {
        __asm__ volatile(
            "mov %[saved], sp\n"
            "mov sp, %[top]\n"
            "mov x0, %[res]\n"
            "mov x1, %[gm]\n"
            "blr %[fn]\n"
            "mov %[ret], x0\n"
            "mov sp, %[saved]\n"
            : [saved] "=&r"(savedSp), [ret] "=r"(result)
            : [top] "r"(stackTop), [res] "r"(resources), [gm] "r"(game),
              [fn] "r"(fn)
            : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9",
              "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17",
              "lr", "memory", "cc"
        );
    } @catch (NSException *exception) {
        // Restore the original stack pointer if it is still switched (harmless
        // if the unwinder already restored it).
        if (NCLRSavedStackPointer != NULL) {
            __asm__ volatile("mov sp, %0" :: "r"(NCLRSavedStackPointer) : "memory");
        }
        const char *excName = exception.name.UTF8String ?: "(nil)";
        const char *excReason = exception.reason.UTF8String ?: "(nil)";
        fprintf(stderr, "NCLR: engine threw %s: %s\n", excName, excReason);
        fflush(stderr);
        NCLRLog(@"engine exception: %@: %@", exception.name, exception.reason);
        NCLRSavedStackPointer = NULL;
        return -1;
    } @catch (...) {
        if (NCLRSavedStackPointer != NULL) {
            __asm__ volatile("mov sp, %0" :: "r"(NCLRSavedStackPointer) : "memory");
        }
        fprintf(stderr, "NCLR: engine threw a non-ObjC exception\n");
        fflush(stderr);
        NCLRSavedStackPointer = NULL;
        return -1;
    }

    NCLRSavedStackPointer = NULL;
    return (int)result;
}

@interface UIViewController (NCLRPointerLock)
@end
@implementation UIViewController (NCLRPointerLock)
- (BOOL)prefersPointerLocked {
    return NCLRPointerLockWanted;
}
@end

@class NCLRResourcePreparer;
static NSString *const NCLRPrepareProgressNotification = @"NCLRPrepareProgress";
static NSString *const NCLRPrepareFinishedNotification = @"NCLRPrepareFinished";
static NSString *const NCLRAvatarUpdatedNotification = @"NCLRAvatarUpdated";

static UIVisualEffectView *NCLRAddBlur(UIView *view, BOOL dark) {
    UIBlurEffectStyle style = dark ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                   : UIBlurEffectStyleSystemUltraThinMaterialLight;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.userInteractionEnabled = NO;
    [view insertSubview:blur atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [blur.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [blur.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [blur.topAnchor constraintEqualToAnchor:view.topAnchor],
        [blur.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
    ]];
    return blur;
}

@interface NCLRResourcePreparer : NSObject
+ (instancetype)shared;
- (void)prepareWithProgress:(void (^)(NSString *line))progress
                 completion:(void (^)(NSString *error))completion;
@property (nonatomic, copy) NSString *lastLine;
@property (nonatomic, assign) float progressValue;
@property (nonatomic, assign) BOOL preparing;
@property (atomic, assign) BOOL cancelRequested;
@property (nonatomic, assign) BOOL cancellable;
@property (atomic, strong) NCLRResourceDownloader *downloader;
- (void)cancel;
@end

/// Called from the Rust assembler once per generated table, so the launcher
/// shows real progress while the phone builds the resource tree.
void NCLRAssemblyProgress(int done, int total) {
    if (total <= 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRResourcePreparer *preparer = NCLRResourcePreparer.shared;
        NSString *line = [NSString stringWithFormat:NCLRL(@"生成资源表 %d/%d…"), done, total];
        preparer.lastLine = line;
        preparer.progressValue = 0.90f + 0.06f * ((float)done / (float)total);
        [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareProgressNotification
                                                            object:preparer
                                                          userInfo:@{@"line": line}];
    });
}
extern const char *horizon_ios_assemble_from_jar(const char *client_jar, const char *index,
                                                 const char *store, const char *out);


static NSString *const kNCLRService = @"dev.zrxmaxlnx.nclr.launcher";
static NSString *const kNCLRAccount = @"minecraft-access-token";
static NSString *const kNCLRClientKey = @"NCLRMicrosoftClientID";
static NSString *const kNCLRDefaultClientID = @"da723f82-1e03-48ef-b3ae-313b2e4c34ca";
static NSString *const kNCLRAccountNameKey = @"NCLRAccountName";
static NSString *const kNCLRAccountUUIDKey = @"NCLRAccountUUID";
static const NSInteger NCLRAccountPage = 7;

static BOOL NCLRIsValidPlayerName(NSString *name) {
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"] invertedSet];
    return name.length > 0 && name.length <= 16 && [name rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static NSString *NCLRString(id value);
static NSString *NCLRDocuments(void);

static BOOL NCLRRequiresMicrosoftAccount(void) {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"account-settings.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data && ![NSFileManager.defaultManager fileExistsAtPath:path]) {
        [@"{\n  \"必须使用正版账户\": true\n}\n" writeToFile:path atomically:YES
                                            encoding:NSUTF8StringEncoding error:nil];
        return YES;
    }
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    id value = [json isKindOfClass:NSDictionary.class] ? json[@"必须使用正版账户"] : nil;
    return value != (__bridge id)kCFBooleanFalse;
}

/// Offline accounts live beside the game as one JSON file each in Documents/account.
static NSString *NCLROfflineDirectory(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"account"];
}

static NSString *NCLROfflineUUID(NSString *name) {
    NSString *seed = [@"OfflinePlayer:" stringByAppendingString:name];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(seed.UTF8String, (CC_LONG)strlen(seed.UTF8String), digest);
    digest[6] = (unsigned char)((digest[6] & 0x0F) | 0x30);
    digest[8] = (unsigned char)((digest[8] & 0x3F) | 0x80);
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (int index = 0; index < CC_MD5_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

static NSString *NCLROfflineSkinPath(NSDictionary *profile) {
    NSString *skin = NCLRString(profile[@"skin"]);
    return skin.length ? skin : [NSBundle.mainBundle pathForResource:@"NCLRDefaultSteve" ofType:@"png"];
}

static NSString *NCLROfflinePath(NSString *directory, id value) {
    NSString *name = NCLRString(value);
    if (name.length == 0) return nil;
    BOOL absolute = [name hasPrefix:@"/"] || [name containsString:@":"];
    NSString *path = absolute ? name : [directory stringByAppendingPathComponent:name];
    return [NSFileManager.defaultManager fileExistsAtPath:path] ? path : nil;
}

static NSArray<NSDictionary *> *NCLROfflineProfiles(void) {
    NSString *directory = NCLROfflineDirectory();
    NSMutableArray<NSDictionary *> *profiles = [NSMutableArray array];
    NSCharacterSet *hexSet = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    for (NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil]
                                sortedArrayUsingSelector:@selector(compare:)]) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"json"]) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) continue;
        NSString *player = [NCLRString(json[@"name"])
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!NCLRIsValidPlayerName(player)) continue;
        NSString *uuid = [[NCLRString(json[@"uuid"]) stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
        if (uuid.length != 32 || [uuid rangeOfCharacterFromSet:hexSet].location != NSNotFound) {
            uuid = NCLROfflineUUID(player);
        }
        id active = json[@"active"];
        id slim = json[@"slim"];
        [profiles addObject:@{
            @"name": player,
            @"uuid": uuid,
            @"file": name,
            @"active": @([active respondsToSelector:@selector(boolValue)] && [active boolValue]),
            @"skin": NCLROfflinePath(directory, json[@"skin"]) ?: @"",
            @"cape": NCLROfflinePath(directory, json[@"cape"]) ?: @"",
            @"slim": @([slim respondsToSelector:@selector(boolValue)] && [slim boolValue]),
        }];
    }
    return profiles;
}

/// The profile marked `"active": true`, else the first file by name.
static NSDictionary *NCLRActiveOfflineProfile(void) {
    NSArray<NSDictionary *> *profiles = NCLROfflineProfiles();
    for (NSDictionary *profile in profiles) {
        if ([profile[@"active"] boolValue]) return profile;
    }
    return profiles.firstObject;
}

@class NCLRRootController;
typedef NS_ENUM(NSInteger, NCLRThemeMode) {
    NCLRThemeModeSystem = 0,
    NCLRThemeModeDark = 1,
    NCLRThemeModeLight = 2,
};

static BOOL NCLRDarkMode = YES;
static NCLRThemeMode NCLRThemeModeValue = NCLRThemeModeSystem;
static NSString *const kNCLRThemeKey = @"NCLRThemeDark";
static NSString *const kNCLRThemeModeKey = @"NCLRThemeMode";
static NSString *const kNCLRResourceMirrorKey = @"NCLRResourceUseBMCLAPI";
static NSString *const kNCLRResourceConcurrencyKey = @"NCLRResourceDownloadConcurrency";
static NSString *const kNCLRPageTransitionBlurKey = @"NCLRPageTransitionBlurEnabled";
static NSString *const NCLRPageTransitionBlurPreferenceChangedNotification =
    @"NCLRPageTransitionBlurPreferenceChanged";

static BOOL NCLRPageTransitionBlurEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *saved = [defaults objectForKey:kNCLRPageTransitionBlurKey];
    return saved == nil ? NO : saved.boolValue;
}

static NSInteger NCLRResourceDownloadConcurrency(void) {
    NSInteger value = [[NSUserDefaults standardUserDefaults] integerForKey:kNCLRResourceConcurrencyKey];
    return (value >= 1 && value <= 64) ? value : 64;
}

static void NCLRThemeResolveFromTraitCollection(UITraitCollection *traitCollection) {
    if (NCLRThemeModeValue == NCLRThemeModeDark) {
        NCLRDarkMode = YES;
    } else if (NCLRThemeModeValue == NCLRThemeModeLight) {
        NCLRDarkMode = NO;
    } else {
        UIUserInterfaceStyle style = traitCollection.userInterfaceStyle;
        if (style == UIUserInterfaceStyleUnspecified) {
            style = UITraitCollection.currentTraitCollection.userInterfaceStyle;
        }
        NCLRDarkMode = style != UIUserInterfaceStyleLight;
    }
}

static void NCLRThemeLoad(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *savedMode = [defaults objectForKey:kNCLRThemeModeKey];
    if ([savedMode isKindOfClass:NSNumber.class]) {
        NSInteger mode = MAX(NCLRThemeModeSystem, MIN(NCLRThemeModeLight, savedMode.integerValue));
        NCLRThemeModeValue = (NCLRThemeMode)mode;
    } else {
        NSNumber *legacyDark = [defaults objectForKey:kNCLRThemeKey];
        NCLRThemeModeValue = [legacyDark isKindOfClass:NSNumber.class]
            ? (legacyDark.boolValue ? NCLRThemeModeDark : NCLRThemeModeLight)
            : NCLRThemeModeSystem;
    }
    NCLRThemeResolveFromTraitCollection(UITraitCollection.currentTraitCollection);
}

static void NCLRThemeSet(NCLRThemeMode mode, UITraitCollection *traitCollection) {
    NCLRThemeModeValue = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kNCLRThemeModeKey];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kNCLRThemeKey];
    NCLRThemeResolveFromTraitCollection(traitCollection);
}

static UIUserInterfaceStyle NCLRThemeOverrideStyle(void) {
    if (NCLRThemeModeValue == NCLRThemeModeDark) return UIUserInterfaceStyleDark;
    if (NCLRThemeModeValue == NCLRThemeModeLight) return UIUserInterfaceStyleLight;
    return UIUserInterfaceStyleUnspecified;
}

/// The launcher palette is authored for the dark theme. Light mode inverts
/// near-neutral colours so backgrounds, cards, text and hairlines flip
/// together; saturated accents keep their hue.
static UIColor *NCLRColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    if (!NCLRDarkMode) {
        // The accent is the logo's sky blue. On white it has to deepen to stay
        // legible, so the bright gradient stop becomes the icon's deepest blue.
        if (b >= 0.62 && b - r >= 0.14 && b - g >= 0.06) {
            return [UIColor colorWithRed:0.06 green:0.36 blue:0.66 alpha:a];
        }
        CGFloat hi = MAX(r, MAX(g, b));
        CGFloat lo = MIN(r, MIN(g, b));
        if (hi - lo <= 0.10 || hi <= 0.12) {
            if (hi >= 0.86) {
                CGFloat ink = 0.08 + 0.18 * (1.0 - hi);
                r = ink; g = ink; b = ink;
            } else if (hi >= 0.30) {
                CGFloat ink = 0.26 + 0.55 * (1.0 - hi);
                r = ink; g = ink; b = ink;
            } else {
                r = 1.0 - r; g = 1.0 - g; b = 1.0 - b;
            }
        }
    }
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

// The launcher palette is modern and quiet: deep slate surfaces, hairline
// borders and one living green for the primary action. Cards are rounded and
// flat; hierarchy comes from spacing and one accent, not from thick borders or
// hard drop shadows.
static UIColor *NCLRSurface(void) {
    return NCLRDarkMode ? [UIColor colorWithRed:0.090 green:0.102 blue:0.122 alpha:1]
                        : [UIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:1];
}

static UIColor *NCLRCanvas(void) {
    return NCLRDarkMode ? [UIColor colorWithRed:0.055 green:0.063 blue:0.078 alpha:1]
                        : [UIColor colorWithRed:0.949 green:0.957 blue:0.969 alpha:1];
}

static UIColor *NCLRSunkenSurface(void) {
    return NCLRDarkMode ? [UIColor colorWithRed:0.043 green:0.051 blue:0.063 alpha:1]
                        : [UIColor colorWithRed:0.922 green:0.933 blue:0.949 alpha:1];
}

static UIColor *NCLRRaisedSurface(void) {
    return NCLRDarkMode ? [UIColor colorWithRed:0.129 green:0.149 blue:0.180 alpha:1]
                        : [UIColor colorWithRed:0.949 green:0.957 blue:0.976 alpha:1];
}

static UIColor *NCLRBorder(void) {
    return NCLRDarkMode ? [UIColor colorWithWhite:1.0 alpha:0.10]
                        : [UIColor colorWithWhite:0.0 alpha:0.09];
}

/// Grass green: the primary action carries the block the game is named after.
static UIColor *NCLRAccent(void) {
    return NCLRDarkMode ? [UIColor colorWithRed:0.353 green:0.784 blue:0.376 alpha:1]
                        : [UIColor colorWithRed:0.180 green:0.561 blue:0.235 alpha:1];
}

/// A dimmer accent for glows and outlines that must not shout.
static UIColor *NCLRAccentGlow(void) {
    return [NCLRAccent() colorWithAlphaComponent:NCLRDarkMode ? 0.22 : 0.14];
}

static UIColor *NCLRSidebarSelectionColor(void) {
    return NCLRDarkMode ? [NCLRAccent() colorWithAlphaComponent:0.16]
                        : [NCLRAccent() colorWithAlphaComponent:0.12];
}

static UIColor *NCLRSidebarSelectedForeground(void) {
    return NCLRDarkMode ? [UIColor colorWithWhite:0.94 alpha:1.0]
                        : [UIColor colorWithWhite:0.14 alpha:1.0];
}

static UIColor *NCLRSidebarUnselectedForeground(void) {
    return NCLRDarkMode ? [UIColor colorWithWhite:0.68 alpha:1.0]
                        : [UIColor colorWithWhite:0.46 alpha:1.0];
}

/// The launcher's type: the system face. It is the readable default on every
/// device and keeps long Turkish labels inside their buttons; no font file has
/// to ship with the IPA.
static UIFont *NCLRPixelFont(CGFloat size, UIFontWeight weight) {
    return [UIFont systemFontOfSize:size weight:weight];
}

/// The launcher background. It used to be a stone tile pattern; the modern
/// layout keeps it flat and lets the cards carry the depth.
static UIColor *NCLRBlockCanvasColor(void) {
    return NCLRCanvas();
}

static BOOL NCLRTokenExpired(NSString *token) {
    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3) return NO;
    NSString *payload = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                                      stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger padded = ((payload.length + 3) / 4) * 4;
    payload = [payload stringByPaddingToLength:padded withString:@"=" startingAtIndex:0];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:payload options:0];
    id claims = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    id expiry = [claims isKindOfClass:NSDictionary.class] ? claims[@"exp"] : nil;
    return [expiry isKindOfClass:NSNumber.class] &&
        [expiry doubleValue] <= NSDate.date.timeIntervalSince1970 + 60;
}

static NSString *NCLRString(id value) {
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSString *NCLRDocuments(void) {
    NSArray<NSString *> *paths =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.firstObject ?: NSTemporaryDirectory();
}

/// The prepared resource tree. `NCLRResourcePreparer` only ever prepares this
/// one game version, so launch, maintenance and the preparer all read it from
/// here: a scan aimed at `selectedVersion.gameVersion` would look at a folder
/// nothing writes.
static NSString *NCLRPreparedResourcesDirectory(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"horizon-client/26.3"];
}

/// A user-visible switch: dropping a file into Documents (Files app, no
/// rebuild) flips a diagnostic or compatibility behaviour on one device.
static BOOL NCLRFlagFile(NSString *name) {
    return [[NSFileManager defaultManager]
        fileExistsAtPath:[NCLRDocuments() stringByAppendingPathComponent:name]];
}

#pragma mark - Startup diagnostics

/// A plain-text breadcrumb trail in Documents (reachable through the Files app
/// because UIFileSharingEnabled is on). A device that crashes or shows a black
/// screen before a debugger can attach leaves its last stage and signal here,
/// which is what the iOS 17/18 reports need in order to be fixed by evidence.
static NSString *NCLRStartupLogPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"ktan-startup.log"];
}

static void NCLRLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"%.3f %@\n",
                      NSDate.date.timeIntervalSince1970, message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = NCLRStartupLogPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    } @finally {
        [handle closeFile];
    }
}

/// The game and whatever the system already plays — Apple Music, a
/// picture-in-picture video — share one output. A plain playback session
/// interrupts them as soon as the engine starts, and a picture-in-picture
/// player pauses with the interruption, so the session is activated mixable.
/// `NCLRGameAudioActive` lets interruption recovery re-arm that session only
/// while the game runs instead of waking a silent session up in the launcher.
static BOOL NCLRGameAudioActive = NO;

static void NCLRConfigureAudioSessionForMixing(void) {
    AVAudioSession *audio = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (![audio setCategory:AVAudioSessionCategoryPlayback
                withOptions:AVAudioSessionCategoryOptionMixWithOthers
                      error:&error]) {
        NCLRLog(@"audio: mixable playback refused: %@", error.localizedDescription);
        error = nil;
        [audio setCategory:AVAudioSessionCategoryPlayback error:&error];
        if (error) NCLRLog(@"audio: playback refused: %@", error.localizedDescription);
    }
    [audio setMode:AVAudioSessionModeDefault error:NULL];
    error = nil;
    if (![audio setActive:YES error:&error]) {
        NCLRLog(@"audio: activation refused: %@", error.localizedDescription);
    }
}

static char NCLRCrashLogPath[PATH_MAX];

/// The signal handler may only call the handful of libc functions POSIX marks
/// async-signal-safe. `backtrace()` is not one of them: it reads the dynamic
/// loader's state and can take a lock the faulting thread already holds. A
/// handler that blocks there never writes its line, iOS eventually kills the
/// app for not responding, and the crash leaves no trace at all. These three
/// helpers format without allocating so the handler stays safe.
static size_t NCLRAppendText(char *buffer, size_t at, size_t capacity, const char *text) {
    while (*text && at + 1 < capacity) {
        buffer[at++] = *text++;
    }
    return at;
}

static size_t NCLRAppendHex(char *buffer, size_t at, size_t capacity, uint64_t value) {
    static const char digits[] = "0123456789abcdef";
    char flipped[16];
    size_t count = 0;
    do {
        flipped[count++] = digits[value & 0xf];
        value >>= 4;
    } while (value && count < sizeof(flipped));
    at = NCLRAppendText(buffer, at, capacity, "0x");
    while (count > 0 && at + 1 < capacity) {
        buffer[at++] = flipped[--count];
    }
    return at;
}

static size_t NCLRAppendDecimal(char *buffer, size_t at, size_t capacity, long long value) {
    char flipped[24];
    size_t count = 0;
    uint64_t magnitude = value < 0 ? (uint64_t)(-value) : (uint64_t)value;
    do {
        flipped[count++] = (char)('0' + (int)(magnitude % 10));
        magnitude /= 10;
    } while (magnitude && count < sizeof(flipped));
    if (value < 0) at = NCLRAppendText(buffer, at, capacity, "-");
    while (count > 0 && at + 1 < capacity) {
        buffer[at++] = flipped[--count];
    }
    return at;
}

/// Last word before the process ends: the signal, the faulting address and the
/// program counter, written with open/write/close only.
static void NCLRSignalHandler(int signalNumber, siginfo_t *info, void *context) {
    int descriptor = open(NCLRCrashLogPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (descriptor >= 0) {
        char buffer[384];
        size_t at = 0;
        at = NCLRAppendText(buffer, at, sizeof(buffer), "\nFATAL signal ");
        at = NCLRAppendDecimal(buffer, at, sizeof(buffer), signalNumber);
        at = NCLRAppendText(buffer, at, sizeof(buffer), " code ");
        at = NCLRAppendDecimal(buffer, at, sizeof(buffer), info ? info->si_code : 0);
        at = NCLRAppendText(buffer, at, sizeof(buffer), " addr ");
        at = NCLRAppendHex(buffer, at, sizeof(buffer),
                           info ? (uint64_t)(uintptr_t)info->si_addr : 0);
#if defined(__arm64__)
        ucontext_t *state = (ucontext_t *)context;
        if (state) {
            at = NCLRAppendText(buffer, at, sizeof(buffer), "\npc ");
            at = NCLRAppendHex(buffer, at, sizeof(buffer), state->uc_mcontext->__ss.__pc);
            at = NCLRAppendText(buffer, at, sizeof(buffer), " lr ");
            at = NCLRAppendHex(buffer, at, sizeof(buffer), state->uc_mcontext->__ss.__lr);
            at = NCLRAppendText(buffer, at, sizeof(buffer), " sp ");
            at = NCLRAppendHex(buffer, at, sizeof(buffer), state->uc_mcontext->__ss.__sp);
            at = NCLRAppendText(buffer, at, sizeof(buffer), " fp ");
            at = NCLRAppendHex(buffer, at, sizeof(buffer), state->uc_mcontext->__ss.__fp);
        }
#endif
        at = NCLRAppendText(buffer, at, sizeof(buffer), "\n");
        ssize_t ignored = write(descriptor, buffer, at);
        (void)ignored;
        close(descriptor);
    }
    // `SA_RESETHAND` put the default action back on entry: raising now ends the
    // process with the original signal, so the system report keeps the reason.
    raise(signalNumber);
}

static void NCLRUncaughtException(NSException *exception) {
    NCLRLog(@"uncaught %@: %@\n%@", exception.name, exception.reason,
            [exception.callStackSymbols componentsJoinedByString:@"\n"]);
}

/// A stack that overflows faults on its own guard page, and a handler running on
/// that same exhausted stack faults again before it writes anything. The
/// handler therefore runs on this separate stack.
static uint8_t NCLRSignalStack[64 * 1024];

static void NCLRInstallCrashHandlers(void) {
    static BOOL installed;
    if (installed) return;
    installed = YES;
    NSString *path = NCLRStartupLogPath();
    strlcpy(NCLRCrashLogPath, path.fileSystemRepresentation, sizeof(NCLRCrashLogPath));
    NSSetUncaughtExceptionHandler(&NCLRUncaughtException);
    stack_t alternate = {0};
    alternate.ss_sp = NCLRSignalStack;
    alternate.ss_size = sizeof(NCLRSignalStack);
    alternate.ss_flags = 0;
    sigaltstack(&alternate, NULL);
    struct sigaction action = {0};
    action.sa_sigaction = NCLRSignalHandler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND | SA_NODEFER;
    sigemptyset(&action.sa_mask);
    const int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGSYS};
    for (size_t index = 0; index < sizeof(signals) / sizeof(signals[0]); index++) {
        sigaction(signals[index], &action, NULL);
    }
}

/// What a host can change about this app without rebuilding it. LiveContainer
/// and other loaders run a guest app inside their own process: the guest's
/// Info.plist and its linked main-thread stack size do not apply, and the
/// memory budget is the host's. Recording it tells a launcher-side failure from
/// an engine one.
static void NCLRLogEnvironment(void) {
    size_t stack = pthread_get_stacksize_np(pthread_self());
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
    NSString *expected = [NSBundle.mainBundle objectForInfoDictionaryKey:@"KtanExpectedBundleID"]
        ?: (NSString *)@"dev.ktanlabs.ktanlauncher";
    NCLRLog(@"env: bundle=%@ expected=%@ main_stack=%zu kB memory=%llu MB",
            bundle, expected, stack / 1024,
            NSProcessInfo.processInfo.physicalMemory / (1024ull * 1024ull));
    if (![bundle isEqualToString:expected]) {
        NCLRLog(@"env: hosted as a guest by %@; its Info.plist, main-thread stack "
                @"and memory budget are in effect, not this app's", bundle);
    }
    // The engine links a 136 MiB guest stack for the thread that enters wasm.
    // A host that calls the app's main() on its own main thread keeps that
    // thread's stack, so guest frames run out of it instead.
    if (stack < 136ull * 1024ull * 1024ull) {
        NCLRLog(@"env: main thread has %zu kB of stack, the engine needs 136 MB; "
                @"the shell moves the engine onto its own 136 MB stack", stack / 1024);
    }
}

/// Installs the diagnostics from wherever the host actually starts this app. A
/// loader that supplies its own `UIApplicationDelegate` (LiveContainer and
/// similar hosts do) never calls the delegate below, so keeping the handlers in
/// `application:didFinishLaunchingWithOptions:` leaves a signal crash with no
/// record at all. `main` and the scene connection always run.
static void NCLRInstallStartupDiagnostics(void) {
    static BOOL installed;
    if (installed) return;
    installed = YES;
    NCLRInstallCrashHandlers();
    // Build marker: proves which build is installed (the touch-bridge test
    // builds print this; older builds do not).
    NCLRLog(@"ktan build: launcher-v14 (downloaded queue, system status, control profiles, onboarding)");
    NCLRLog(@"launch iOS %@ model %@", UIDevice.currentDevice.systemVersion,
            UIDevice.currentDevice.model);
    NCLRLogEnvironment();
}

/// Whether this display really shows extended range. The engine asks Metal for an
/// HDR10 (PQ) swapchain, and some iPads answer yes even when the panel cannot show
/// it: the picture then comes out black while the music keeps playing. Gate HDR on
/// the screen's potential EDR headroom instead; an SDR screen gets SDR output.
static BOOL NCLRDisplayOffersHDR(void) {
    if (@available(iOS 16.0, *)) {
        return UIScreen.mainScreen.potentialEDRHeadroom > 1.01;
    }
    return NO;
}

static NSString *NCLRWasmRefusalText(void) {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"nclr-wasm-refusals.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static void NCLRCreateDirectory(NSString *path) {
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static NSString *NCLRReadAccountSecret(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kNCLRService,
        (__bridge id)kSecAttrAccount : account,
        (__bridge id)kSecReturnData : @YES,
        (__bridge id)kSecMatchLimit : (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess ||
        result == NULL) {
        return nil;
    }
    NSData *data = (__bridge_transfer NSData *)result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static BOOL NCLRWriteAccountSecret(NSString *account, NSString *value) {
    NSDictionary *query = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kNCLRService,
        (__bridge id)kSecAttrAccount : account,
    };
    if (value.length == 0) {
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
        return status == errSecSuccess || status == errSecItemNotFound;
    }
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *update = @{(__bridge id)kSecValueData : data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
                                    (__bridge CFDictionaryRef)update);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *add = [query mutableCopy];
        add[(__bridge id)kSecValueData] = data;
        add[(__bridge id)kSecAttrAccessible] =
            (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
        status = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
    return status == errSecSuccess;
}

#pragma mark - Models

@interface NCLRVersion : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *gameVersion;
@property (nonatomic, copy) NSString *loader;
@property (nonatomic, assign) BOOL installed;
- (NSDictionary *)dictionary;
+ (instancetype)fromDictionary:(NSDictionary *)dictionary;
@end

@implementation NCLRVersion
- (NSDictionary *)dictionary {
    return @{
        @"identifier" : self.identifier ?: @"",
        @"name" : self.name ?: @"",
        @"gameVersion" : self.gameVersion ?: @"",
        @"loader" : self.loader ?: @"Vanilla",
        @"installed" : @(self.installed),
    };
}
+ (instancetype)fromDictionary:(NSDictionary *)dictionary {
    NCLRVersion *version = [[NCLRVersion alloc] init];
    version.identifier = NCLRString(dictionary[@"identifier"]) ?: @"";
    version.name = NCLRString(dictionary[@"name"]) ?: version.identifier;
    version.gameVersion = NCLRString(dictionary[@"gameVersion"]) ?: version.identifier;
    version.loader = NCLRString(dictionary[@"loader"]) ?: @"Vanilla";
    version.installed = [dictionary[@"installed"] boolValue];
    return version;
}
@end


static NSString *NCLRModIdentifier(NSString *path) {
    // `.hmod` manifests are deflated; the launcher cannot inflate them without
    // linking zlib into the app target. Horizon's packer names every archive
    // `<id>.hmod`, so the file stem is the manifest id.
    (void)path;
    return nil;
}


@interface NCLRDisplayCadence : NSObject
- (void)displayTick:(CADisplayLink *)link;
@end

@implementation NCLRDisplayCadence
- (void)displayTick:(CADisplayLink *)link {
    // Keep the iOS display cadence request active. Metal presents via VSync.
    // This tick is also the main thread's liveness signal for the watchdog.
    NCLREngineFrameTicks++;
    (void)link;
}
@end

// Runs on a dedicated queue so the 120 FPS render loop cannot starve the
// samples. Device motion is fused and low-pass filtered, then integrated with
// hardware timestamps so frame drops do not change the turn. The manager can
// report unavailable for a moment right after launch, and iOS stops updates
// in the background, so this controller keeps retrying while a game is
// running instead of giving up for the whole session.
@interface NCLRGyro : NSObject
@property (nonatomic, strong) CMMotionManager *motion;
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSTimer *retry;
@property (nonatomic, weak) UIWindowScene *scene;
@property (nonatomic, assign) CGFloat sensitivity;
@property (nonatomic, assign) BOOL invertX;
@property (nonatomic, assign) BOOL invertY;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) double direction;
+ (instancetype)shared;
- (void)startWithScene:(UIWindowScene *)scene
           sensitivity:(CGFloat)sensitivity
               invertX:(BOOL)invertX
               invertY:(BOOL)invertY;
- (void)stop;
@end

@implementation NCLRGyro
+ (instancetype)shared {
    static NCLRGyro *gyro;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gyro = [[NCLRGyro alloc] init]; });
    return gyro;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        self.queue = [NSOperationQueue new];
        self.queue.maxConcurrentOperationCount = 1;
        self.queue.qualityOfService = NSQualityOfServiceUserInteractive;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(appBecameActive)
                       name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(appResignedActive)
                       name:UIApplicationWillResignActiveNotification object:nil];
        [center addObserver:self selector:@selector(orientationChanged)
                       name:UIDeviceOrientationDidChangeNotification object:nil];
    }
    return self;
}

- (void)startWithScene:(UIWindowScene *)scene
           sensitivity:(CGFloat)sensitivity
               invertX:(BOOL)invertX
               invertY:(BOOL)invertY {
    self.scene = scene;
    self.sensitivity = sensitivity;
    self.invertX = invertX;
    self.invertY = invertY;
    self.enabled = YES;
    [self readDirection];
    [self attach];
}

- (void)stop {
    self.enabled = NO;
    [self stopUpdates];
}

- (void)appBecameActive {
    if (self.enabled) {
        [self readDirection];
        [self attach];
    }
}

- (void)appResignedActive {
    [self stopUpdates];
}

- (void)orientationChanged {
    if (self.enabled) [self readDirection];
}

// Interface orientation must be read on the main queue. The app is locked to
// landscape, so this sign only flips when the device is rotated 180 degrees.
- (void)readDirection {
    UIInterfaceOrientation orientation = self.scene.interfaceOrientation;
    self.direction = orientation == UIInterfaceOrientationLandscapeLeft ? 1.0 : -1.0;
}

- (void)stopUpdates {
    [self.motion stopDeviceMotionUpdates];
    [self.retry invalidate];
    self.retry = nil;
}

- (void)scheduleRetry {
    if (self.retry || !self.enabled) return;
    __weak typeof(self) weakSelf = self;
    self.retry = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        NCLRGyro *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.retry = nil;
        [strongSelf attach];
    }];
}

- (void)attach {
    if (!self.enabled) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (!self.motion) {
        self.motion = [CMMotionManager new];
    }
    if (self.motion.deviceMotionActive) return;
    if (!self.motion.deviceMotionAvailable) {
        [self scheduleRetry];
        return;
    }
    self.motion.deviceMotionUpdateInterval = 1.0 / 120.0;
    __block NSTimeInterval previous = 0;
    __block double smoothYaw = 0.0;
    __block double smoothPitch = 0.0;
    __weak typeof(self) weakSelf = self;
    [self.motion startDeviceMotionUpdatesToQueue:self.queue
                                     withHandler:^(CMDeviceMotion *sample, NSError *error) {
        NCLRGyro *strongSelf = weakSelf;
        if (error || !sample || !strongSelf || !strongSelf.enabled) {
            previous = 0;
            smoothYaw = smoothPitch = 0.0;
            if (error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NCLRGyro.shared stopUpdates];
                    [NCLRGyro.shared scheduleRetry];
                });
            }
            return;
        }
        NSTimeInterval elapsed = previous > 0 ? sample.timestamp - previous : 0;
        if (elapsed <= 0 || elapsed > 0.1) {
            // The first sample only seeds the clock; a long gap resets the
            // filter. Keeping the timestamp here is what lets the next sample
            // produce motion: writing 0 back would make every frame look like
            // a first frame and discard the gyro forever.
            previous = sample.timestamp;
            smoothYaw = smoothPitch = 0.0;
            return;
        }
        previous = sample.timestamp;
        double direction = strongSelf.direction;
        double yawRate = sample.rotationRate.x;
        double pitchRate = sample.rotationRate.y;
        // Follow quick turns closely, while settling sensor noise when still.
        double speed = hypot(yawRate, pitchRate);
        double alpha = fmin(0.82, 0.18 + speed * 0.22);
        smoothYaw += alpha * (yawRate - smoothYaw);
        smoothPitch += alpha * (pitchRate - smoothPitch);
        const double deadzone = 0.006;
        double yaw = fabs(smoothYaw) < deadzone ? 0.0 : smoothYaw;
        double pitch = fabs(smoothPitch) < deadzone ? 0.0 : smoothPitch;
        const double radiansToMouseUnits = 180.0 / (M_PI * 0.15);
        if (yaw || pitch) {
            CGFloat sensitivity = strongSelf.sensitivity;
            double scale = direction * elapsed * sensitivity * radiansToMouseUnits;
            double dx = (strongSelf.invertX ? -yaw : yaw) * scale;
            double dy = (strongSelf.invertY ? -pitch : pitch) * scale;
            const double maxStep = 24.0;
            dx = fmax(-maxStep, fmin(maxStep, dx));
            dy = fmax(-maxStep, fmin(maxStep, dy));
            horizon_ios_add_motion(dx, dy);
        }
    }];
}
@end

static void NCLRRunOnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

// Raw reports can arrive at the mouse's polling rate (up to 1 kHz). They are
// merged here and sent to the engine once per displayed frame, so the main
// queue is not flooded and the view turns evenly.
static os_unfair_lock NCLRMotionLock = OS_UNFAIR_LOCK_INIT;
static float NCLRMotionDX = 0.0f;
static float NCLRMotionDY = 0.0f;
static bool NCLRMotionFlushScheduled = false;
// The motion path reads these mirrors of the launcher input preferences.
static BOOL NCLRMouseInvertX = NO;
static BOOL NCLRMouseInvertY = NO;
static BOOL NCLRMouseSwapAxes = NO;
static CGFloat NCLRMouseSensitivity = 1.5;

/// The transparent touch bridge window. It must never become the key window: a
/// key overlay would leave winit's own window resigned, which the engine reads
/// as "the game lost focus" and stops treating fingers as game input.
static __weak UIWindow *NCLRTouchOverlayWindow = nil;

static BOOL NCLRIMEActiveFlag = NO;
static BOOL NCLRIMEActive(void) { return NCLRIMEActiveFlag; }

/// A window that resigned key stops the engine's mouse-look events until it
/// becomes key again. iOS can leave the game window resigned with nothing
/// taking its place after system UI or returning from the background, so a
/// visible window is made key when no window holds the key.
static void NCLRRestoreVisibleKeyWindow(void) {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (NCLRIMEActive()) return; // never steal the key window from the IME text view
    UIWindow *candidate = nil;
    UIWindow *winitCandidate = nil;
    BOOL anyKey = NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.01 || !window.userInteractionEnabled) continue;
            if (window == NCLRTouchOverlayWindow) continue;
            if (window.isKeyWindow) anyKey = YES;
            if (!candidate) candidate = window;
            if (!winitCandidate &&
                [NSStringFromClass(window.class) containsString:@"Winit"]) {
                winitCandidate = window;
            }
        }
    }
    if (!anyKey && (winitCandidate ?: candidate)) {
        NCLRLog(@"touch bridge: restoring key window -> %@ (winit=%d)",
                NSStringFromClass((winitCandidate ?: candidate).class), winitCandidate != nil);
        [(winitCandidate ?: candidate) makeKeyWindow];
    }
}

// The system pointer's position in drawable pixels, or (-1, -1) before the
// first report. The game's menu cursor follows it so clicks land under the
// visible pointer instead of a virtual cursor drifting from it.
static CGPoint NCLRPointerPixel = {-1.0, -1.0};

// Hide the system pointer whenever a mouse is connected. A non-interactive
// window overlay supplies the menu pointer while the engine draws its crosshair.
static BOOL NCLRSystemPointerHidden = NO;

// The launcher draws its own small dot where the pointer is. Some players want
// the crosshair alone, so the dot can be switched off from the mouse settings.
static BOOL NCLRHidePointerDot = NO;

/// Whether the game may raise the keyboard by itself when a text field opens.
/// Off means the keyboard stays down until the player opens it explicitly.
static BOOL NCLRAutoKeyboardEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults objectForKey:@"nclr.autoKeyboard"] == nil) return YES;
    return [defaults boolForKey:@"nclr.autoKeyboard"];
}

static void NCLRNotePointerAtPixel(CGPoint pixel);

@interface NCLRHiddenPointerDelegate : NSObject <UIPointerInteractionDelegate>
@end

@implementation NCLRHiddenPointerDelegate
- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction
                        regionForRequest:(UIPointerRegionRequest *)request
                           defaultRegion:(UIPointerRegion *)defaultRegion {
    UIView *view = interaction.view;
    // Convert window hover coordinates to the engine drawable before scaling.
    UIView *surface = view.window.rootViewController.view ?: view;
    CGFloat scale = surface.contentScaleFactor > 0.0 ? surface.contentScaleFactor : 1.0;
    CGPoint point = [view convertPoint:request.location toView:surface];
    NCLRNotePointerAtPixel(CGPointMake(point.x * scale, point.y * scale));
    static BOOL logged;
    if (!logged) {
        logged = YES;
        NCLRLog(@"pointer: UIPointerInteraction reports positions");
    }
    return [UIPointerRegion regionWithRect:view.bounds identifier:nil];
}

- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction
                         styleForRegion:(UIPointerRegion *)region {
    (void)interaction;
    (void)region;
    if (!NCLRSystemPointerHidden) return nil;
    // Hide the system pointer itself. The launcher draws the visible dot, so a
    // stale system pointer cannot stay on screen beside it.
    if (@available(iOS 15.0, *)) {
        return [UIPointerStyle hiddenPointerStyle];
    }
    UIPointerShape *dot = [UIPointerShape shapeWithRoundedRect:CGRectMake(-3, -3, 6, 6)
                                                  cornerRadius:3];
    return [UIPointerStyle styleWithShape:dot constrainedAxes:UIAxisNeither];
}

/// `UIPointerInteraction` only asks for a region when UIKit needs one, so motion
/// inside a single region can go unreported and the menu cursor then sits still.
/// The hover recognizer reports every move; that is what the game's cursor follows
/// in menus.
- (void)hovered:(UIHoverGestureRecognizer *)recognizer {
    UIView *view = recognizer.view;
    if (!view) return;
    UIView *surface = view.window.rootViewController.view ?: view;
    CGPoint point = [recognizer locationInView:surface];
    CGFloat scale = surface.contentScaleFactor > 0.0 ? surface.contentScaleFactor : 1.0;
    NCLRNotePointerAtPixel(CGPointMake(point.x * scale, point.y * scale));
    static BOOL logged;
    if (!logged) {
        logged = YES;
        NCLRLog(@"pointer: UIHoverGestureRecognizer reports positions");
    }
}
@end

/// winit's view can render without ever receiving a touch on some iOS 17/18
/// devices (the surface is there, nothing responds). The window-level forwarder
/// is installed there by default; `disable-touch-bridge.txt` turns it off and
/// `force-touch-bridge.txt` turns it on for any version, without a rebuild.
static BOOL NCLRNeedsTouchBridge(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
        enabled = major >= 16;
        if (NCLRFlagFile(@"disable-touch-bridge.txt")) {
            enabled = NO;
        }
        if (NCLRFlagFile(@"force-touch-bridge.txt")) {
            enabled = YES;
        }
    });
    return enabled;
}

/// The overlay window that carries the touch layer. It must never become key:
/// the engine reads a resigned key window as "the game lost focus" and stops
/// treating fingers as input. The device log showed the overlay and the game
/// window trading key status roughly every second while every tap after the
/// first one vanished.
@interface NCLROverlayWindow : UIWindow
@end

@implementation NCLROverlayWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeFocused { return NO; }
@end

/// The touch layer: a transparent view in the overlay window that turns every
/// finger into a `horizon_ios_touch` event.
///
/// It takes touches with the plain responder methods instead of a
/// `UIGestureRecognizer`. On iOS 27 the recognizer entered `Ended` on the first
/// tap and then received nothing at all — the device log holds exactly one
/// `shouldReceive` for a whole session — while a view's `touchesBegan` keeps
/// arriving for every touch for as long as the view stays in the window.
@interface NCLRTouchForwarder : UIView
/// The view the engine draws into; coordinates are reported in it.
@property (nonatomic, weak) UIView *gameView;
/// The synthetic ids still down. UIKit can drop the end of a finger (a system
/// edge gesture, a call banner, the view being torn down); every one of them
/// must be cancelled or the engine keeps the touch contact's hold (mining a
/// block forever) after the finger has gone.
@property (nonatomic, strong) NSMutableSet<NSNumber *> *activeTouches;
- (void)forwardTouches:(NSSet<UITouch *> *)touches phase:(NSInteger)phase;
- (void)cancelActiveTouches;
@end

@implementation NCLRTouchForwarder
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.userInteractionEnabled = YES;
        self.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    return self;
}

/// Every point inside the overlay belongs to the game, including the corners a
/// clear root view would otherwise pass through.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point;
    (void)event;
    return YES;
}

- (NSMutableSet<NSNumber *> *)activeTouches {
    if (!_activeTouches) _activeTouches = [NSMutableSet set];
    return _activeTouches;
}

- (void)forwardTouches:(NSSet<UITouch *> *)touches phase:(NSInteger)phase {
    UIView *view = self.gameView;
    if (!view) return;
    UIScreen *screen = view.window.screen ?: UIScreen.mainScreen;
    CGFloat scale = screen.scale > 0.0 ? screen.scale : 1.0;
    for (UITouch *touch in touches) {
        // Only real fingers (and Pencil) belong to the game's touch layer. A
        // mouse or trackpad click arrives as an indirect-pointer touch;
        // forwarding it made the mouse fight the touch controls, so clicks
        // became taps and looking doubled.
        if (touch.type != UITouchTypeDirect && touch.type != UITouchTypePencil) continue;
        CGPoint point = [touch locationInView:view];
        // Winit's real touches use the UITouch pointer as their id. The high
        // bit keeps the synthetic ids apart from the cancellation events the
        // canceled view still sends for the same pointers.
        uint64_t touch_id = 0x8000000000000000ULL | (uint64_t)(uintptr_t)touch;
        NSNumber *key = @((uintptr_t)touch);
        if (phase == 0) {
            [self.activeTouches addObject:key];
        } else if (phase == 2 || phase == 3) {
            [self.activeTouches removeObject:key];
        }
        horizon_ios_touch(touch_id, phase, point.x * scale, point.y * scale);
        if (phase == 0) {
            static NSInteger forwarded;
            if (forwarded < 20) {
                forwarded++;
                NCLRLog(@"touch bridge: forwarded touch #%ld at %.0f,%.0f",
                        (long)forwarded, point.x * scale, point.y * scale);
            }
        }
    }
}

- (void)cancelActiveTouches {
    for (NSNumber *key in self.activeTouches) {
        uint64_t touch_id = 0x8000000000000000ULL | (uint64_t)key.unsignedLongLongValue;
        horizon_ios_touch(touch_id, 3, 0.0, 0.0);
    }
    [self.activeTouches removeAllObjects];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    static NSInteger began;
    if (began < 6) {
        began++;
        UITouch *first = touches.anyObject;
        NCLRLog(@"touch bridge: began view=%@ window=%@ key=%d",
                first ? NSStringFromClass(first.view.class) : @"none",
                first ? NSStringFromClass(first.window.class) : @"none",
                self.window.isKeyWindow);
    }
    [self forwardTouches:touches phase:0];
    // Restore the key window only after the press is delivered. Making a window
    // key in the middle of the press re-focuses the scene, and UIKit can cancel
    // the very touch that just started, so every tap arrived as start-then-end
    // and hit nothing.
    UIWindow *gameWindow = self.gameView.window;
    if (gameWindow && !gameWindow.isKeyWindow && !NCLRIMEActive()) {
        NCLRLog(@"touch bridge: touchesBegan makeKeyWindow on %@ (was not key)",
                NSStringFromClass(gameWindow.class));
        [gameWindow makeKeyWindow];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self forwardTouches:touches phase:1];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self forwardTouches:touches phase:2];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self forwardTouches:touches phase:3];
}

@end

@interface NCLRHardwareInput : NSObject
@property (nonatomic, strong) GCKeyboard *keyboard;
@property (nonatomic, strong) GCMouse *mouse;
@property (nonatomic, strong) GCController *gamepad;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *keysDown;
@property (nonatomic, assign) BOOL capsLock;
@property (nonatomic, assign) BOOL cursorReady;
@property (nonatomic, assign) BOOL pointerTracked;
@property (nonatomic, assign) CGPoint cursor;
@property (nonatomic, assign) CGSize cursorBounds;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) NSTimer *watchdog;
@property (nonatomic, assign) NSInteger keyboardMissTicks;
@property (nonatomic, assign) NSInteger mouseMissTicks;
@property (nonatomic, strong) UIView *pointerDot;
@property (nonatomic, strong) UIPointerInteraction *pointerHiding;
@property (nonatomic, weak) UIView *pointerHidingView;
@property (nonatomic, strong) UIHoverGestureRecognizer *pointerHover;
@property (nonatomic, assign) BOOL pointerHidden;
@property (nonatomic, assign) BOOL lockDesired;
@property (nonatomic, assign) BOOL lockHeld;
@property (nonatomic, assign) BOOL leftDown;
@property (nonatomic, assign) BOOL rightDown;
@property (nonatomic, assign) BOOL middleDown;
@property (nonatomic, assign) BOOL leftLockout;
@property (nonatomic, assign) BOOL rightLockout;
@property (nonatomic, assign) BOOL middleLockout;
@property (nonatomic, assign) CGPoint lastAbsolutePixel;
@property (nonatomic, assign) BOOL hasAbsolutePixel;
@property (nonatomic, assign) NSTimeInterval lastAbsoluteTime;
@property (nonatomic, assign) NSTimeInterval lastAbsoluteMoveTime;
@property (nonatomic, strong) NSTimer *buttonWatch;
/// The iOS 17/18 window-level touch bridge, when it is installed.
@property (nonatomic, strong) NCLRTouchForwarder *touchForwarder;
@property (nonatomic, weak) UIWindow *touchForwarderWindow;
@property (nonatomic, assign) BOOL touchBridgeLogged;
/// The transparent overlay window the bridge lives on, one level above the
/// game window: on iOS 17/18 even a window-level recognizer on the game window
/// itself receives no touches.
@property (nonatomic, strong) UIWindow *touchOverlayWindow;
/// Overlays replaced by a new scene. An invisible clear window above the game
/// still hit-tests, so they are detached instead of only being forgotten.
@property (nonatomic, strong) NSMutableArray<UIWindow *> *retiredOverlays;
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)applyMotionDX:(float)deltaX dy:(float)deltaY;
- (void)notePointerAtPixel:(CGPoint)pixel;
- (void)setButton:(int)button down:(BOOL)down;
- (void)reconcileButtons;
- (void)reconcileButton:(int)button pressed:(BOOL)pressed lockout:(BOOL *)lockout;
- (void)releaseAllButtons;
- (void)refreshPointerLock;
- (void)requestPointerLock;
- (void)updateLockState;
- (void)syncSystemPointerHidden;
- (void)ensureHoverForView:(UIView *)view;
- (void)sampleGamepad;
- (void)ensureTouchBridge;
- (void)ensureTouchBridgeOnWindow:(UIWindow *)window;
- (void)removeTouchBridge;
- (void)retireTouchOverlaysExcept:(UIWindow *)keep;
- (void)setTouchOverlayEnabled:(BOOL)enabled;
- (UIWindow *)keyWindowForPointer;
@end

@implementation NCLRHardwareInput
+ (instancetype)shared {
    static NCLRHardwareInput *input;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ input = [[NCLRHardwareInput alloc] init]; });
    return input;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _keysDown = [NSMutableSet set];
        _retiredOverlays = [NSMutableArray array];
        _lastAbsolutePixel = CGPointMake(-1.0, -1.0);
    }
    return self;
}

- (void)start {
    if (self.running) return;
    self.running = YES;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCKeyboardDidConnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCKeyboardDidDisconnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCMouseDidConnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCMouseDidDisconnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCControllerDidConnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCControllerDidDisconnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    // iPadOS grants and drops the pointer lock on its own (a system gesture, a
    // scene that stops qualifying, Escape): watch the real state instead of
    // assuming the lock follows our preference.
    [center addObserver:self selector:@selector(pointerLockStateChanged:)
                   name:UIPointerLockStateDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(windowBecameKey:)
                   name:UIWindowDidBecomeKeyNotification object:nil];
    // UIKit can drop a device's handlers while the app is in the background or
    // while the system keyboard takes over. A slow tick reinstalls them even
    // when no connect notification arrives.
    self.watchdog = [NSTimer timerWithTimeInterval:1.0
                                            target:self
                                          selector:@selector(watchdogTick:)
                                          userInfo:nil
                                           repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.watchdog forMode:NSRunLoopCommonModes];
    // A click can change the pointer path mid-press (granting or dropping the
    // lock), and the system swallows the release with it; GameController gives
    // us no second edge. Poll the buttons so a lost release cannot leave the
    // game attacking forever; real edges still arrive first and are deduped.
    // 0.2 s is fast enough to recover a lost release, and halves the timer work.
    self.buttonWatch = [NSTimer timerWithTimeInterval:0.2
                                               target:self
                                             selector:@selector(buttonWatchTick:)
                                             userInfo:nil
                                              repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.buttonWatch forMode:NSRunLoopCommonModes];
    [self refreshDevices];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    [self.watchdog invalidate];
    self.watchdog = nil;
    [self.buttonWatch invalidate];
    self.buttonWatch = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    NCLRSystemPointerHidden = NO;
    [self removeTouchBridge];
    [self retireTouchOverlaysExcept:nil];
    [self.pointerDot removeFromSuperview];
    self.pointerDot = nil;
    NCLRPointerLockWanted = NO;
    [self detachKeyboard:YES];
    [self detachMouse];
    self.gamepad.extendedGamepad.valueChangedHandler = nil;
    self.gamepad = nil;
    horizon_ios_set_gamepad_attached(0);
    horizon_ios_gamepad_state(0, 0, 0, 0, 0, 0, 0);
    if (self.pointerHiding) {
        [self.pointerHidingView removeInteraction:self.pointerHiding];
    }
    self.pointerHiding = nil;
    self.pointerHidingView = nil;
    if (self.pointerHover) {
        [self.pointerHover.view removeGestureRecognizer:self.pointerHover];
        self.pointerHover = nil;
    }
    horizon_ios_set_hardware_input(0, 0);
    self.cursorReady = NO;
}

- (void)devicesChanged:(NSNotification *)note {
    if ([note.name isEqualToString:UIApplicationWillResignActiveNotification] ||
        [note.name isEqualToString:UIApplicationDidEnterBackgroundNotification]) {
        // Leaving the app is another place a release never arrives; the game
        // must not keep mining behind the launcher.
        [self releaseAllButtons];
        for (NSNumber *code in self.keysDown) {
            if (NCLRHardwareGameActive) {
                horizon_ios_hardware_key(code.unsignedShortValue, 0, 0, 0);
            }
        }
        [self.keysDown removeAllObjects];
        horizon_ios_gamepad_state(0, 0, 0, 0, 0, 0, 0);
        // A finger down when the app loses the screen never lifts here.
        [self.touchForwarder cancelActiveTouches];
    } else if ([note.name isEqualToString:UIApplicationDidBecomeActiveNotification]) {
        // Whatever the app still believed was held after being away is stale.
        [self.touchForwarder cancelActiveTouches];
    }
    __weak typeof(self) weakSelf = self;
    NCLRRunOnMain(^{ [weakSelf refreshDevices]; });
}

- (void)watchdogTick:(NSTimer *)timer {
    (void)timer;
    [self refreshDevices];
}

- (void)refreshDevices {
    NCLRRestoreVisibleKeyWindow();
    [self ensureTouchBridge];
    GCKeyboard *keyboard = GCKeyboard.coalescedKeyboard;
    GCMouse *mouse = GCMouse.current;
    if (!mouse) {
        mouse = GCMouse.mice.firstObject;
    }
    self.keyboardMissTicks = keyboard ? 0 : self.keyboardMissTicks + 1;
    self.mouseMissTicks = mouse ? 0 : self.mouseMissTicks + 1;
    // A Bluetooth device can briefly drop off GameController while it rekeys.
    // Keep the last device and its handlers for a few watchdog ticks so a
    // transient miss does not flap the touch controls or the mouse capture.
    GCKeyboard *wantedKeyboard = keyboard ?: (self.keyboardMissTicks >= 3 ? nil : self.keyboard);
    GCMouse *wantedMouse = mouse ?: (self.mouseMissTicks >= 3 ? nil : self.mouse);
    if (wantedKeyboard != self.keyboard ||
        (wantedKeyboard && wantedKeyboard.keyboardInput.keyChangedHandler == nil)) {
        [self detachKeyboard:YES];
        self.keyboard = wantedKeyboard;
        [self attachKeyboard:wantedKeyboard];
    }
    if (wantedMouse != self.mouse ||
        (wantedMouse && wantedMouse.mouseInput.mouseMovedHandler == nil)) {
        [self detachMouse];
        self.mouse = wantedMouse;
        [self attachMouse:wantedMouse];
    }
    GCController *pad = GCController.current;
    if (!pad.extendedGamepad) {
        pad = nil;
        for (GCController *candidate in GCController.controllers) {
            if (candidate.extendedGamepad) { pad = candidate; break; }
        }
    }
    if (pad != self.gamepad) {
        self.gamepad.extendedGamepad.valueChangedHandler = nil;
        self.gamepad = pad;
        if (pad) {
            pad.handlerQueue = dispatch_get_main_queue();
            __weak typeof(self) weakSelf = self;
            pad.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *profile, GCControllerElement *element) {
                (void)profile; (void)element;
                [weakSelf sampleGamepad];
            };
        }
        [self sampleGamepad];
    }
    horizon_ios_set_gamepad_attached(self.gamepad != nil);
    BOOL hasKeyboard = self.keyboard != nil;
    BOOL hasMouse = self.mouse != nil;
    horizon_ios_set_hardware_input((hasKeyboard || hasMouse) ? 1 : 0, hasMouse ? 1 : 0);
    [self refreshPointerLock];
    [self syncSystemPointerHidden];
    [self reconcileButtons];
    [self sampleGamepad];
}

- (void)sampleGamepad {
    GCExtendedGamepad *pad = self.gamepad.extendedGamepad;
    if (!pad || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        horizon_ios_gamepad_state(0, 0, 0, 0, 0, 0, 0);
        return;
    }
    uint32_t buttons = 0;
#define NCLR_PAD_BIT(index, down) do { if (down) buttons |= (1u << (index)); } while (0)
    NCLR_PAD_BIT(0, pad.buttonA.isPressed);
    NCLR_PAD_BIT(1, pad.buttonB.isPressed);
    NCLR_PAD_BIT(2, pad.buttonX.isPressed);
    NCLR_PAD_BIT(3, pad.buttonY.isPressed);
    NCLR_PAD_BIT(4, pad.leftShoulder.isPressed);
    NCLR_PAD_BIT(5, pad.rightShoulder.isPressed);
    NCLR_PAD_BIT(8, pad.buttonOptions.isPressed);
    NCLR_PAD_BIT(9, pad.buttonMenu.isPressed);
    NCLR_PAD_BIT(10, pad.leftThumbstickButton.isPressed);
    NCLR_PAD_BIT(11, pad.rightThumbstickButton.isPressed);
    NCLR_PAD_BIT(12, pad.dpad.up.isPressed);
    NCLR_PAD_BIT(13, pad.dpad.down.isPressed);
    NCLR_PAD_BIT(14, pad.dpad.left.isPressed);
    NCLR_PAD_BIT(15, pad.dpad.right.isPressed);
#undef NCLR_PAD_BIT
    horizon_ios_gamepad_state(buttons,
        pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value,
        pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value,
        pad.leftTrigger.value, pad.rightTrigger.value);
}

- (UIWindow *)keyWindowForPointer {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.hidden || candidate.alpha < 0.01 || !candidate.userInteractionEnabled) continue;
            if (candidate.isKeyWindow) return candidate;
            if (!fallback) fallback = candidate;
        }
    }
    return fallback;
}

/// The view the game actually draws into: winit's view controller owns it, and
/// it can be inset or rotated inside the window. Attaching the pointer
/// interaction to the window instead put every reported location off by that
/// inset, which is the fixed gap between the system pointer and the game's own
/// cursor.
- (UIView *)pointerTargetView {
    UIWindow *window = [self keyWindowForPointer];
    UIView *view = window.rootViewController.view;
    return view ?: window;
}

/// Takes a replaced overlay out of the scene. A clear window that stays above
/// the game keeps receiving hit-tests even when nothing is drawn in it; with
/// its recognizer removed it silently eats every tap, which looks exactly like
/// "the game ignores touches". Scene churn (LiveContainer, host churn) used to
/// leave one of these behind on every rebuild.
- (void)retireTouchOverlaysExcept:(UIWindow *)keep {
    UIWindow *old = self.touchOverlayWindow;
    if (!old || old == keep) return;
    old.hidden = YES;
    old.userInteractionEnabled = NO;
    old.rootViewController = nil;
    if (@available(iOS 13.0, *)) {
        old.windowScene = nil;
    }
    if (!self.retiredOverlays) self.retiredOverlays = [NSMutableArray array];
    [self.retiredOverlays addObject:old];
    // Keep the retired windows alive (a detached window would deallocate) but
    // never let the bookkeeping grow without bound.
    while (self.retiredOverlays.count > 4) {
        [self.retiredOverlays removeObjectAtIndex:0];
    }
    self.touchOverlayWindow = keep;
    NCLRLog(@"touch bridge: retired the replaced overlay (retired=%lu)",
            (unsigned long)self.retiredOverlays.count);
}

- (void)removeTouchBridge {
    NCLRLog(@"touch bridge: removeTouchBridge called (forwarder=%@)", self.touchForwarder ? @"yes" : @"no");
    if (self.touchForwarder) {
        // A finger still down when the bridge goes away (Quit Game, the window
        // being replaced) would otherwise stay held in the engine: cancel it
        // first, then take the touch layer out of the hierarchy.
        [self.touchForwarder cancelActiveTouches];
        [self.touchForwarder removeFromSuperview];
        self.touchForwarder = nil;
    }
    self.touchForwarderWindow = nil;
    if (self.touchOverlayWindow) {
        self.touchOverlayWindow.hidden = YES;
    }
}

- (void)setTouchOverlayEnabled:(BOOL)enabled {
    if (self.touchOverlayWindow) {
        // Only visible while the bridge is actually installed; a bare overlay
        // would swallow every tap.
        self.touchOverlayWindow.hidden = !enabled || self.touchForwarder == nil;
    }
}

/// Installs the bridge on one window: both the key-window notification (with
/// the window UIKit just named) and the watchdog (whatever the scene list
/// reports) use it, so a window created a moment ago does not depend on the
/// scene list catching up.
- (void)ensureTouchBridgeOnWindow:(UIWindow *)window {
    if (!NCLRNeedsTouchBridge()) return;
    NCLRLog(@"touch bridge: ensureOnWindow entry window=%@ class=%@ hidden=%d alpha=%.2f key=%d root=%@",
            window, window ? NSStringFromClass(window.class) : @"nil", window.hidden, window.alpha,
            window.isKeyWindow, window.rootViewController ? NSStringFromClass(window.rootViewController.class) : @"nil");
    if (!window || window.hidden || window.alpha < 0.01) {
        static BOOL logged;
        if (!logged && self.running) {
            logged = YES;
            NCLRLog(@"touch bridge: no visible window yet");
        }
        return;
    }
    if ([window.rootViewController isKindOfClass:UIAlertController.class]) {
        NCLRLog(@"touch bridge: window root is UIAlertController, skipping");
        return;
    }
    // The launcher has its own UIWindow; only winit's game window
    // (WinitUIWindow) needs the bridge. Installing it on the launcher window
    // made "start game" and every toggle/button dead, because the recognizer
    // cancelled the launcher's taps.
    if (![NSStringFromClass(window.class) containsString:@"Winit"]) {
        NCLRLog(@"touch bridge: window class not Winit (%@), skipping", NSStringFromClass(window.class));
        return;
    }
    UIView *game = window.rootViewController.view;
    // The recognizer lives on a transparent overlay window the shell owns,
    // one level above the game window. On iOS 17/18 even a window-level
    // recognizer on the game window itself receives no touches (the dead
    // screen), while a plain UIKit window in the same scene does. Coordinates
    // still come from the game view when it can be found.
    UIWindow *overlay = self.touchOverlayWindow;
    if (!overlay || overlay.windowScene != window.windowScene) {
        NCLRLog(@"touch bridge: creating overlay window (existing=%@ sceneMatch=%d)",
                overlay ? @"yes" : @"nil", overlay && overlay.windowScene == window.windowScene);
        [self retireTouchOverlaysExcept:nil];
        // NCLROverlayWindow refuses key status: an overlay that can become key
        // stole focus from the game window whenever UIKit re-keyed the scene.
        overlay = [[NCLROverlayWindow alloc] initWithWindowScene:window.windowScene];
        overlay.windowLevel = UIWindowLevelNormal + 1;
        overlay.backgroundColor = UIColor.clearColor;
        UIViewController *root = [[UIViewController alloc] init];
        root.view.backgroundColor = UIColor.clearColor;
        overlay.rootViewController = root;
        overlay.hidden = NO;
        self.touchOverlayWindow = overlay;
        NCLRTouchOverlayWindow = overlay;
    }
    window.userInteractionEnabled = YES;
    if (game) {
        game.userInteractionEnabled = YES;
        game.multipleTouchEnabled = YES;
    }
    if (!window.isKeyWindow && !NCLRIMEActive()) {
        [window makeKeyWindow];
        NCLRLog(@"touch bridge: made the game window key");
    }
    UIView *overlayRoot = overlay.rootViewController.view;
    if (self.touchForwarder && self.touchForwarderWindow == window &&
        self.touchForwarder.superview == overlayRoot && self.touchForwarder.window == overlay) {
        NCLRLog(@"touch bridge: reusing existing bridge (no rebuild)");
        self.touchForwarder.gameView = game ?: overlay;
        self.touchForwarder.frame = overlayRoot.bounds;
        return;
    }
    NCLRLog(@"touch bridge: REBUILDING bridge (forwarder=%@ sameWindow=%d sameView=%d)",
            self.touchForwarder ? @"yes" : @"no",
            self.touchForwarderWindow == window,
            self.touchForwarder && self.touchForwarder.window == overlay);
    [self removeTouchBridge];
    self.touchOverlayWindow.hidden = NO;
    // The touch layer is a plain view: it keeps receiving `touchesBegan` for
    // every finger, where a gesture recognizer stopped after the first tap.
    NCLRTouchForwarder *forwarder =
        [[NCLRTouchForwarder alloc] initWithFrame:overlayRoot.bounds];
    forwarder.gameView = game ?: overlay;
    [overlayRoot addSubview:forwarder];
    self.touchForwarder = forwarder;
    self.touchForwarderWindow = window;
    if (!self.touchBridgeLogged) {
        self.touchBridgeLogged = YES;
        NCLRLog(@"touch bridge: iOS %ld target=%@(overlay) viewClass=%@ key=%d",
                (long)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                NSStringFromClass(overlay.class),
                game ? NSStringFromClass(game.class) : @"none",
                window.isKeyWindow);
    }
}

- (void)ensureTouchBridge {
    NCLRLog(@"touch bridge: ensureTouchBridge called; forwarder=%@ on=%@ overlay=%@",
            self.touchForwarder ? @"yes" : @"no",
            self.touchForwarderWindow ? NSStringFromClass(self.touchForwarderWindow.class) : @"nil",
            self.touchOverlayWindow ? NSStringFromClass(self.touchOverlayWindow.class) : @"nil");
    // LiveContainer and scene churn can make `keyWindowForPointer` report a
    // different window every watchdog tick. Tearing the bridge down and
    // rebuilding it cancels every in-flight finger and, worse, can leave it
    // installed on a window that never sees touches again. Prefer the window
    // the bridge already lives on as long as it is still a live Winit window;
    // only fall back to discovery when it has gone away.
    UIWindow *window = self.touchForwarderWindow;
    BOOL reusedExisting = (window != nil && !window.hidden && window.alpha >= 0.01 &&
        [NSStringFromClass(window.class) containsString:@"Winit"] &&
        window.windowScene &&
        [UIApplication.sharedApplication.connectedScenes containsObject:window.windowScene]);
    if (!reusedExisting) {
        if (window) {
            NCLRLog(@"touch bridge: existing window gone/unusable (hidden=%d alpha=%.2f class=%@ scene=%@)",
                    window.hidden, window.alpha, NSStringFromClass(window.class),
                    window.windowScene ? @"live" : @"nil");
        }
        window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate.hidden || candidate.alpha < 0.01 ||
                    !candidate.userInteractionEnabled) continue;
                if (![NSStringFromClass(candidate.class) containsString:@"Winit"]) continue;
                window = candidate;
                break;
            }
            if (window) break;
        }
    }
    if (reusedExisting) {
        NCLRLog(@"touch bridge: reusing installed Winit window %@", NSStringFromClass(window.class));
    } else if (window) {
        NCLRLog(@"touch bridge: discovered Winit window %@", NSStringFromClass(window.class));
    } else {
        NCLRLog(@"touch bridge: no Winit window in scene list; falling back to keyWindowForPointer");
        window = [self keyWindowForPointer];
        NCLRLog(@"touch bridge: fallback keyWindow = %@ (key=%d)",
                window ? NSStringFromClass(window.class) : @"nil", window.isKeyWindow);
    }
    [self ensureTouchBridgeOnWindow:window];
}

- (void)pointerLockStateChanged:(NSNotification *)note {
    (void)note;
    // The system drops the lock by itself (its own release gesture, a scene
    // that stops qualifying). Re-derive what we hide and heal any button the
    // path change swallowed; the next click asks for the lock again.
    [self updateLockState];
}

- (void)windowBecameKey:(NSNotification *)note {
    // UIKit names the window that just became key. Using it directly avoids
    // depending on the scene list already naming a window created a moment ago.
    UIWindow *window = [note.object isKindOfClass:UIWindow.class]
        ? (UIWindow *)note.object : nil;
    [self ensureTouchBridgeOnWindow:window ?: [self keyWindowForPointer]];
    if (self.lockDesired) {
        [self requestPointerLock];
    }
    // The window may have been missing when start() first attached the pointer
    // gesture; make sure it is on the view before the state is read.
    if (self.mouse && UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        [self ensureHoverForView:[self pointerTargetView]];
    }
    [self updateLockState];
}

- (void)buttonWatchTick:(NSTimer *)timer {
    (void)timer;
    [self refreshPointerLock];
    [self syncSystemPointerHidden];
    [self reconcileButtons];
}

- (void)updateLockState {
    BOOL locked = NO;
    if (@available(iOS 14.1, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (((UIWindowScene *)scene).pointerLockState.isLocked) {
                locked = YES;
                break;
            }
        }
    }
    if (locked == self.lockHeld) return;
    self.lockHeld = locked;
    [self syncSystemPointerHidden];
    // A lock transition is the one moment a button's release can go missing:
    // the press came down on one pointer path and the release leaves on the
    // other. Release everything so no mining/use latch can survive it.
    [self releaseAllButtons];
}

- (void)refreshPointerLock {
    BOOL desired = NCLRHardwareGameActive && self.mouse != nil &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        horizon_ios_pointer_hidden() != 0;
    NCLRPointerLockWanted = desired;
    if (desired != self.lockDesired) {
        self.lockDesired = desired;
        NCLRLog(@"pointer: lock desired=%d", desired);
        // A menu opens with the lock still held: hide state has to follow the
        // new intent before UIKit answers, or the arrow stays hidden.
        [self syncSystemPointerHidden];
        [self requestPointerLock];
    }
    [self updateLockState];
}

- (void)requestPointerLock {
    UIWindow *window = [self keyWindowForPointer];
    // Ask the window's own root controller, not a presented alert: the
    // preference that matters is the one the game's window reads.
    UIViewController *controller = window.rootViewController;
    if ([controller respondsToSelector:@selector(setNeedsUpdateOfPrefersPointerLocked)]) {
        [controller setNeedsUpdateOfPrefersPointerLocked];
    }
}

- (void)reconcileButtons {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    GCMouse *mouse = self.mouse;
    if (!mouse) {
        [self setButton:0 down:NO];
        [self setButton:1 down:NO];
        [self setButton:2 down:NO];
        self.leftLockout = NO;
        self.rightLockout = NO;
        self.middleLockout = NO;
        return;
    }
    [self reconcileButton:0 pressed:mouse.mouseInput.leftButton.isPressed
                  lockout:&_leftLockout];
    [self reconcileButton:1 pressed:mouse.mouseInput.rightButton.isPressed
                  lockout:&_rightLockout];
    [self reconcileButton:2 pressed:mouse.mouseInput.middleButton.isPressed
                  lockout:&_middleLockout];
}

/// One button's polled state. A lockout means the pointer path changed mid-press
/// (granting or dropping the lock): we already told the game it came up, so the
/// physical button stays out of the game until the finger/mouse really does
/// let go, instead of silently pressing it again and wedging a mining latch.
- (void)reconcileButton:(int)button pressed:(BOOL)pressed lockout:(BOOL *)lockout {
    if (*lockout) {
        if (pressed) return;
        *lockout = NO;
    }
    [self setButton:button down:pressed];
}

/// The pointer path is about to change: release every button now, and keep the
/// physically-held ones suppressed until they are released for real.
- (void)releaseAllButtons {
    GCMouse *mouse = self.mouse;
    if (mouse) {
        self.leftLockout = mouse.mouseInput.leftButton.isPressed;
        self.rightLockout = mouse.mouseInput.rightButton.isPressed;
        self.middleLockout = mouse.mouseInput.middleButton.isPressed;
    }
    [self setButton:0 down:NO];
    [self setButton:1 down:NO];
    [self setButton:2 down:NO];
}

- (void)setButton:(int)button down:(BOOL)down {
    if (down && UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    BOOL *slot = NULL;
    switch (button) {
        case 0: slot = &_leftDown; break;
        case 1: slot = &_rightDown; break;
        case 2: slot = &_middleDown; break;
        default: return;
    }
    if (*slot == down) return;
    *slot = down;
    if (NCLRHardwareGameActive) horizon_ios_hardware_mouse_button(button, down ? 1 : 0);
    if (!down && self.lockDesired && !self.lockHeld) {
        // A click is the user gesture iPadOS wants before it grants back a lock
        // it dropped, and the field rule is to ask on the release: asking on
        // the press flips the pointer path in the middle of the click and
        // strands its release on the other one.
        [self requestPointerLock];
    }
}

- (void)syncSystemPointerHidden {
    UIView *view = [self pointerTargetView];
    // Some devices deliver clicks before either absolute hover or relative
    // motion. Keep the system pointer until our own dot has a real position.
    // A connected mouse means the system pointer must go: the launcher's dot
    // is the only pointer, and it appears as soon as the first report lands.
    NCLRSystemPointerHidden = self.mouse != nil;
    // iPad has the pointer APIs by default. On iPhone they are off unless the
    // tester drops pointer-api-on-iphone.txt: enabling them feeds the engine's
    // own cursor dot with the mouse's absolute position (so the dot follows the
    // mouse and its clicks land on it) and lets the shell hide the system
    // pointer, which is the "dot replaces the system mouse" design.
    BOOL pointerAPI = UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad ||
        NCLRFlagFile(@"pointer-api-on-iphone.txt");
    if (!self.mouse || !pointerAPI) {
        if (!self.mouse) [self.pointerDot removeFromSuperview];
        if (self.pointerHover) {
            [self.pointerHover.view removeGestureRecognizer:self.pointerHover];
            self.pointerHover = nil;
        }
        if (self.pointerHiding) {
            [self.pointerHidingView removeInteraction:self.pointerHiding];
            self.pointerHiding = nil;
            self.pointerHidingView = nil;
        }
        if (!self.mouse) return;
    }
    if (pointerAPI) [self ensureHoverForView:view.window ?: view];
    if (!self.pointerDot) {
        self.pointerDot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 6, 6)];
        self.pointerDot.userInteractionEnabled = NO;
        self.pointerDot.backgroundColor = UIColor.whiteColor;
        self.pointerDot.layer.cornerRadius = 3;
        self.pointerDot.layer.borderWidth = 1;
        self.pointerDot.layer.borderColor = UIColor.blackColor.CGColor;
    }
    UIWindow *window = [self keyWindowForPointer];
    if (!window) {
        self.pointerDot.hidden = YES;
        return;
    }
    if (self.pointerDot.superview != window) {
        [self.pointerDot removeFromSuperview];
        [window addSubview:self.pointerDot];
        if (self.hasAbsolutePixel && view) {
            CGFloat scale = view.contentScaleFactor > 0 ? view.contentScaleFactor : 1;
            self.pointerDot.center = [view convertPoint:CGPointMake(self.lastAbsolutePixel.x / scale,
                                                                    self.lastAbsolutePixel.y / scale)
                                            toView:window];
        } else {
            self.pointerDot.center = CGPointMake(CGRectGetMidX(window.bounds), CGRectGetMidY(window.bounds));
        }
    }
    self.pointerDot.hidden = NCLRHidePointerDot || !NCLRSystemPointerHidden || self.lockDesired;
    [window bringSubviewToFront:self.pointerDot];
    if (!pointerAPI) return;
    if (self.pointerHiding && self.pointerHidingView == (view.window ?: view)) {
        if (NCLRSystemPointerHidden != self.pointerHidden) {
            self.pointerHidden = NCLRSystemPointerHidden;
            [self.pointerHiding invalidate];
        }
        return;
    }
    if (self.pointerHiding) {
        [self.pointerHidingView removeInteraction:self.pointerHiding];
        self.pointerHiding = nil;
        self.pointerHidingView = nil;
    }
    if (!view) return;
    static NCLRHiddenPointerDelegate *hiddenPointer;
    if (!hiddenPointer) hiddenPointer = [NCLRHiddenPointerDelegate new];
    self.pointerHiding = [[UIPointerInteraction alloc] initWithDelegate:hiddenPointer];
    self.pointerHidingView = view.window ?: view;
    self.pointerHidden = NCLRSystemPointerHidden;
    [self.pointerHidingView addInteraction:self.pointerHiding];
    // Ask for the new style now: a pointer already inside the window does not
    // move, so without this the system arrow can stay until the next hover.
    [self.pointerHiding invalidate];
}

/// The hover recognizer is attached once per view and survives the pointer
/// interaction being re-created for a lock change.
- (void)ensureHoverForView:(UIView *)view {
    if (!view) return;
    view = view.window ?: view;
    if (self.pointerHover && self.pointerHover.view == view) return;
    if (self.pointerHover) {
        [self.pointerHover.view removeGestureRecognizer:self.pointerHover];
        self.pointerHover = nil;
    }
    self.hasAbsolutePixel = NO;
    self.cursorReady = NO;
    static NCLRHiddenPointerDelegate *hoverTarget;
    if (!hoverTarget) hoverTarget = [NCLRHiddenPointerDelegate new];
    UIHoverGestureRecognizer *hover =
        [[UIHoverGestureRecognizer alloc] initWithTarget:hoverTarget action:@selector(hovered:)];
    hover.cancelsTouchesInView = NO;
    [view addGestureRecognizer:hover];
    self.pointerHover = hover;
}

- (uint8_t)modifiersForInput:(GCKeyboardInput *)input {
    GCControllerButtonInput *leftShift = [input buttonForKeyCode:GCKeyCodeLeftShift];
    GCControllerButtonInput *rightShift = [input buttonForKeyCode:GCKeyCodeRightShift];
    GCControllerButtonInput *leftControl = [input buttonForKeyCode:GCKeyCodeLeftControl];
    GCControllerButtonInput *rightControl = [input buttonForKeyCode:GCKeyCodeRightControl];
    GCControllerButtonInput *leftAlt = [input buttonForKeyCode:GCKeyCodeLeftAlt];
    GCControllerButtonInput *rightAlt = [input buttonForKeyCode:GCKeyCodeRightAlt];
    GCControllerButtonInput *leftCommand = [input buttonForKeyCode:GCKeyCodeLeftGUI];
    GCControllerButtonInput *rightCommand = [input buttonForKeyCode:GCKeyCodeRightGUI];
    BOOL shift = leftShift.isPressed || rightShift.isPressed;
    BOOL control = leftControl.isPressed || rightControl.isPressed;
    BOOL alternate = leftAlt.isPressed || rightAlt.isPressed;
    BOOL command = leftCommand.isPressed || rightCommand.isPressed;
    return (shift ? 1 : 0) | (control ? 2 : 0) | (alternate ? 4 : 0) |
           (command ? 8 : 0) | (self.capsLock ? 16 : 0);
}

- (void)attachKeyboard:(GCKeyboard *)keyboard {
    if (!keyboard) return;
    keyboard.handlerQueue = dispatch_get_main_queue();
    __weak typeof(self) weakSelf = self;
    keyboard.keyboardInput.keyChangedHandler =
        ^(GCKeyboardInput *input, GCControllerButtonInput *key, GCKeyCode keyCode, BOOL pressed) {
        (void)key;
        NCLRRunOnMain(^{
            NCLRHardwareInput *strongSelf = weakSelf;
            if (!strongSelf || !NCLRHardwareGameActive ||
                UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
            if (keyCode == GCKeyCodeCapsLock && pressed) {
                strongSelf.capsLock = !strongSelf.capsLock;
            }
            uint8_t modifiers = [strongSelf modifiersForInput:input];
            NSNumber *code = @(keyCode);
            BOOL repeat = pressed && [strongSelf.keysDown containsObject:code];
            if (pressed) {
                [strongSelf.keysDown addObject:code];
            } else {
                [strongSelf.keysDown removeObject:code];
            }
            horizon_ios_hardware_key((uint16_t)keyCode, pressed ? 1 : 0, repeat ? 1 : 0, modifiers);
        });
    };
}

- (void)detachKeyboard:(BOOL)releaseKeys {
    GCKeyboard *keyboard = self.keyboard;
    if (keyboard) {
        keyboard.keyboardInput.keyChangedHandler = nil;
    }
    self.keyboard = nil;
    if (releaseKeys) {
        for (NSNumber *code in self.keysDown) {
            horizon_ios_hardware_key((uint16_t)code.unsignedIntegerValue, 0, 0, 0);
        }
    }
    [self.keysDown removeAllObjects];
    self.capsLock = NO;
}

- (void)attachMouse:(GCMouse *)mouse {
    if (!mouse) return;
    mouse.handlerQueue = dispatch_get_main_queue();
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput *input, float deltaX, float deltaY) {
        (void)input;
        // GameController calls this on the main queue at the mouse's report
        // rate. Passing each report straight on lets the game's own accumulator
        // feed one turn per frame; batching here added a queue hop and made the
        // view move in steps.
        [NCLRHardwareInput.shared applyMotionDX:deltaX dy:deltaY];
    };
    mouse.mouseInput.leftButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{
            NCLRHardwareInput *input = NCLRHardwareInput.shared;
            [input reconcileButton:0 pressed:pressed lockout:&input->_leftLockout];
        });
    };
    mouse.mouseInput.rightButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{
            NCLRHardwareInput *input = NCLRHardwareInput.shared;
            [input reconcileButton:1 pressed:pressed lockout:&input->_rightLockout];
        });
    };
    mouse.mouseInput.middleButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{
            NCLRHardwareInput *input = NCLRHardwareInput.shared;
            [input reconcileButton:2 pressed:pressed lockout:&input->_middleLockout];
        });
    };
    // The scroll wheel arrives as raw axes: vertical motion rides the first
    // axis with the sign flipped, horizontal motion the second. The game reads
    // a positive delta as a scroll up, so negate the vertical axis here.
    mouse.mouseInput.scroll.valueChangedHandler =
        ^(GCControllerDirectionPad *pad, float xValue, float yValue) {
        (void)pad;
        float horizontal = yValue;
        float vertical = -xValue;
        if (horizontal == 0.0f && vertical == 0.0f) return;
        NCLRRunOnMain(^{
            if (NCLRHardwareGameActive) horizon_ios_hardware_mouse_scroll(horizontal, vertical);
        });
    };
    self.cursorReady = NO;
    self.pointerTracked = NO;
    self.hasAbsolutePixel = NO;
    self.lastAbsolutePixel = CGPointMake(-1.0, -1.0);
    [self reconcileButtons];
    [self applyMotionDX:0.0f dy:0.0f];
}

- (void)detachMouse {
    GCMouse *mouse = self.mouse;
    if (mouse) {
        mouse.mouseInput.mouseMovedHandler = nil;
        mouse.mouseInput.leftButton.pressedChangedHandler = nil;
        mouse.mouseInput.rightButton.pressedChangedHandler = nil;
        mouse.mouseInput.middleButton.pressedChangedHandler = nil;
        mouse.mouseInput.scroll.valueChangedHandler = nil;
    }
    os_unfair_lock_lock(&NCLRMotionLock);
    NCLRMotionDX = 0.0f;
    NCLRMotionDY = 0.0f;
    NCLRMotionFlushScheduled = false;
    os_unfair_lock_unlock(&NCLRMotionLock);
    self.mouse = nil;
    for (int button = 0; button < 3; button++) {
        [self setButton:button down:NO];
    }
    self.leftLockout = NO;
    self.rightLockout = NO;
    self.middleLockout = NO;
    self.cursorReady = NO;
    self.pointerTracked = NO;
    self.hasAbsolutePixel = NO;
    self.lastAbsolutePixel = CGPointMake(-1.0, -1.0);
}

- (void)applyMotionDX:(float)deltaX dy:(float)deltaY {
    // Hover reports can be missed when the view appeared after start(); attach
    // on the first mouse report as well.
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        [self ensureHoverForView:[self pointerTargetView]];
    }
    UIWindow *window = [self keyWindowForPointer];
    if (!NCLRHardwareGameActive ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (deltaX != 0.0f || deltaY != 0.0f) self.pointerTracked = YES;
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    CGSize size = window ? window.bounds.size : screen.bounds.size;
    if (size.width < 1.0 || size.height < 1.0) return;
    // The engine's hidden flag flips when a screen opens or a world starts.
    // Ask UIKit for the new lock the moment it changes; asking once per motion
    // sample made the lock re-evaluate at the mouse's report rate.
    if ((horizon_ios_pointer_hidden() != 0) != self.lockDesired) {
        [self refreshPointerLock];
    }
    UIView *surface = window.rootViewController.view;
    CGFloat scale = (surface && surface.contentScaleFactor > 0.0)
        ? surface.contentScaleFactor
        : (screen.scale > 0.0 ? screen.scale : 1.0);
    if (!self.cursorReady || !CGSizeEqualToSize(self.cursorBounds, size)) {
        self.cursor = CGPointMake(size.width * 0.5, size.height * 0.5);
        self.cursorBounds = size;
        self.cursorReady = YES;
    }
    CGFloat x = fmax(0.0, fmin(size.width - 1.0, self.cursor.x + deltaX));
    CGFloat y = fmax(0.0, fmin(size.height - 1.0, self.cursor.y - deltaY));
    self.cursor = CGPointMake(x, y);
    float dx = NCLRMouseSwapAxes ? deltaY : deltaX;
    float dy = NCLRMouseSwapAxes ? deltaX : deltaY;
    if (NCLRMouseInvertX) dx = -dx;
    if (NCLRMouseInvertY) dy = -dy;
    dx *= NCLRMouseSensitivity;
    dy *= NCLRMouseSensitivity;
    // In game only the delta matters; keep the last absolute position for the
    // clicks that land on a menu later, because GCMouse has no position of its
    // own and an unknown pointer must not pin the game cursor to (0, 0).
    if (self.lockDesired) {
        if (!self.lockHeld && UI_USER_INTERFACE_IDIOM() != UIUserInterfaceIdiomPhone) {
            // The system is not locked: UIKit reports the pointer absolutely
            // on iPad, and notePointerAtPixel turns that into look. iPhone
            // has no UIHoverGestureRecognizer reports, so its GCMouse deltas
            // must continue to drive the camera even without pointer lock.
            return;
        }
        CGPoint position = self.hasAbsolutePixel
            ? self.lastAbsolutePixel
            : CGPointMake(x * scale, y * scale);
        horizon_ios_hardware_mouse_motion(dx, -dy, position.x, position.y);
        return;
    }
    // Menus: follow the real system pointer while its reports are fresh; those
    // reports already carry the movement to the camera. Only when UIKit has
    // stopped reporting does GCMouse's own delta drive the cursor.
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    BOOL fresh = self.hasAbsolutePixel && now - self.lastAbsoluteMoveTime < 0.3;
    if (fresh) {
        return;
    }
    // winit cursor positions use a top-left origin, as UIKit does.
    CGPoint absolute = CGPointMake(x * scale, y * scale);
    self.pointerDot.center = [surface convertPoint:CGPointMake(x, y) toView:self.pointerDot.superview];
    horizon_ios_hardware_mouse_motion(dx, -dy, absolute.x, absolute.y);
}

- (void)notePointerAtPixel:(CGPoint)pixel {
    if (!self.mouse || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    CGPoint previous = self.lastAbsolutePixel;
    BOOL hadPrevious = self.hasAbsolutePixel;
    if (hadPrevious && CGPointEqualToPoint(previous, pixel)) return;
    self.lastAbsolutePixel = pixel;
    self.hasAbsolutePixel = YES;
    self.pointerTracked = YES;
    self.lastAbsoluteTime = CFAbsoluteTimeGetCurrent();
    self.lastAbsoluteMoveTime = self.lastAbsoluteTime;
    NCLRPointerPixel = pixel;
    UIView *surface = [self pointerTargetView];
    CGFloat scale = surface.contentScaleFactor > 0 ? surface.contentScaleFactor : 1;
    self.pointerDot.center = [surface convertPoint:CGPointMake(pixel.x / scale, pixel.y / scale)
                                            toView:self.pointerDot.superview];
    if (!NCLRHardwareGameActive) return;
    // Both UIKit and winit use top-left drawable coordinates. Only the
    // GameController relative Y axis needs inversion in applyMotionDX:dy:.
    self.cursor = CGPointMake(pixel.x / scale, pixel.y / scale);
    self.cursorBounds = surface.bounds.size;
    self.cursorReady = YES;
    if (self.lockHeld || !hadPrevious) {
        horizon_ios_hardware_mouse_motion(0.0, 0.0, pixel.x, pixel.y);
        return;
    }
    float dx = (pixel.x - previous.x) / scale;
    float dy = (pixel.y - previous.y) / scale;
    if (NCLRMouseSwapAxes) {
        float originalX = dx;
        dx = dy;
        dy = originalX;
    }
    if (NCLRMouseInvertX) dx = -dx;
    if (NCLRMouseInvertY) dy = -dy;
    horizon_ios_hardware_mouse_motion(dx * NCLRMouseSensitivity, dy * NCLRMouseSensitivity,
                                      pixel.x, pixel.y);
}
@end

static void NCLRNotePointerAtPixel(CGPoint pixel) {
    [NCLRHardwareInput.shared notePointerAtPixel:pixel];
}

static NSString *NCLRModSwitchesPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"horizon-mods.txt"];
}

#pragma mark - WASM memory

static NSString *const kNCLRWasmMemoryMibKey = @"NCLRWasmMemoryMib";
static NSInteger const kNCLRWasmMemoryDefaultMib = 1024;
static NSInteger const kNCLRWasmMemoryStepMib = 256;
static NSInteger const kNCLRWasmMemoryMinimumMib = 256;
static NSInteger const kNCLRWasmMemoryMaximumMib = 4096;

/// The wasm memory limit this device runs with, in MiB. The engine reserves a group's linear
/// memory up to this limit, so a lower value leaves the iOS process more address space.
static NSInteger NCLRWasmMemoryMib(void) {
    NSInteger value = [[NSUserDefaults standardUserDefaults] integerForKey:kNCLRWasmMemoryMibKey];
    if (value < kNCLRWasmMemoryMinimumMib || value > kNCLRWasmMemoryMaximumMib) {
        return kNCLRWasmMemoryDefaultMib;
    }
    return value / kNCLRWasmMemoryStepMib * kNCLRWasmMemoryStepMib;
}

/// Writes `wasm.memory_cap_mib` into horizon-mods.txt, the engine's own mod list. The line is
/// kept beside the mod switches and key bindings the launcher and the game store there.
static void NCLRWriteWasmMemoryCap(NSInteger mib) {
    NSString *path = NCLRModSwitchesPath();
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (line.length == 0 || [line hasPrefix:@"wasm.memory_cap_mib:"]) continue;
        [lines addObject:line];
    }
    [lines addObject:[NSString stringWithFormat:@"wasm.memory_cap_mib:%ld", (long)mib]];
    [[lines componentsJoinedByString:@"\n"] writeToFile:path atomically:YES
        encoding:NSUTF8StringEncoding error:nil];
}

static NSDictionary<NSString *, NSNumber *> *NCLRReadModSwitches(void) {
    NSString *text = [NSString stringWithContentsOfFile:NCLRModSwitchesPath()
                                               encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *switches = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (![line hasPrefix:@"mod."]) continue;
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [line substringWithRange:NSMakeRange(3, colon.location - 3)];
        NSString *value = [[line substringFromIndex:colon.location + 1]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        switches[key] = @([value isEqualToString:@"true"]);
    }
    return switches;
}

static void NCLRWriteModSwitch(NSString *identifier, BOOL enabled, BOOL remove) {
    if (identifier.length == 0) return;
    NSString *path = NCLRModSwitchesPath();
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *prefix = [NSString stringWithFormat:@"mod.%@:", identifier];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (line.length == 0 || [line hasPrefix:prefix]) continue;
        [lines addObject:line];
    }
    if (!remove) [lines addObject:[NSString stringWithFormat:@"mod.%@:%@", identifier, enabled ? @"true" : @"false"]];
    [[lines componentsJoinedByString:@"\n"] writeToFile:path atomically:YES
        encoding:NSUTF8StringEncoding error:nil];
}

@interface NCLRMod : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) unsigned long long size;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy) NSString *identifier;
@end

@implementation NCLRMod
@end

#pragma mark - Keymap

static NSString *const NCLRTouchControllerPreference = @"NCLRTouchController";
static NSString *const NCLRHardwareInputPreference = @"NCLRHardwareInputPreferences";

static NSString *NCLRKeypadPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"keymap.json"];
}

static NSDictionary *NCLRKeypadConfiguration(NSData *data) {
    if (data.length == 0) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *json = parsed;
    if (json[@"version"] && json[@"layouts"]) return nil;
    if (![json[@"layout"] isKindOfClass:NSDictionary.class] &&
        ![json[@"bindings"] isKindOfClass:NSDictionary.class] &&
        ![json[@"touchMode"] isKindOfClass:NSString.class] &&
        ![json[@"buttonSize"] isKindOfClass:NSNumber.class]) return nil;
    return json;
}

static NSDictionary *NCLRReadKeypadConfiguration(void) {
    return NCLRKeypadConfiguration([NSData dataWithContentsOfFile:NCLRKeypadPath()]);
}

static BOOL NCLRInputFlag(NSDictionary *json, NSString *key) {
    NSNumber *value = json[key];
    return [value isKindOfClass:NSNumber.class] && value.boolValue;
}

static CGFloat NCLRInputSensitivity(NSDictionary *json, NSString *key, CGFloat fallback,
                                    CGFloat minimum, CGFloat maximum) {
    NSNumber *value = json[key];
    if (![value isKindOfClass:NSNumber.class] || !isfinite(value.doubleValue)) return fallback;
    return MAX(minimum, MIN(maximum, value.doubleValue));
}

static NSString *NCLRTouchpadPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"touchpad.json"];
}

static NCLRTouchpadProfile *NCLRReadTouchpadProfile(void) {
    NCLRTouchpadProfile *profile = [[NCLRTouchpadProfile alloc] initWithDocumentsDirectory:NCLRDocuments()];
    if (![NSFileManager.defaultManager fileExistsAtPath:NCLRTouchpadPath()]) {
        NSDictionary *legacy = NCLRReadKeypadConfiguration();
        if (NCLRInputFlag(legacy, @"experimentalPixelTouch")) {
            profile.movement = [legacy[@"bedrockMovement"] isEqual:@"joystick"] ? @"joystick" : @"dpad";
            profile.interaction = [legacy[@"bedrockInteraction"] isEqual:@"crosshair"] ? @"crosshair" : @"touch";
        }
    }
    return profile;
}

static NSString *NCLRActiveTouchController(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *selected = [defaults stringForKey:NCLRTouchControllerPreference];
    if ([selected isEqualToString:@"touchpad"] || [selected isEqualToString:@"keypad"]) return selected;

    NSDictionary *legacy = NCLRReadKeypadConfiguration();
    BOOL experimental = NCLRInputFlag(legacy, @"experimentalPixelTouch");
    selected = legacy && !experimental ? @"keypad" : @"touchpad";
    if (experimental && ![NSFileManager.defaultManager fileExistsAtPath:NCLRTouchpadPath()]) {
        NSError *error = nil;
        NCLRTouchpadProfile *profile = NCLRReadTouchpadProfile();
        if (![profile saveWithError:&error]) {
            NSLog(@"Unable to migrate touch controls: %@", error);
            return selected;
        }
    }
    [defaults setObject:selected forKey:NCLRTouchControllerPreference];
    return selected;
}

@interface NCLRInputPreferences : NSObject
@property (nonatomic, assign) BOOL gyroEnabled;
@property (nonatomic, assign) CGFloat gyroSensitivity;
@property (nonatomic, assign) BOOL gyroInvertX;
@property (nonatomic, assign) BOOL gyroInvertY;
@property (nonatomic, assign) BOOL mouseInvertX;
@property (nonatomic, assign) BOOL mouseInvertY;
@property (nonatomic, assign) BOOL mouseSwapAxes;
@property (nonatomic, assign) CGFloat mouseSensitivity;
/// The launcher's own pointer dot; off leaves only the game's crosshair.
@property (nonatomic, assign) BOOL hidePointerDot;
+ (instancetype)shared;
- (void)save;
@end

@implementation NCLRInputPreferences
+ (instancetype)shared {
    static NCLRInputPreferences *preferences;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        preferences = [[NCLRInputPreferences alloc] init];
        NSDictionary *stored = [NSUserDefaults.standardUserDefaults dictionaryForKey:NCLRHardwareInputPreference];
        NSDictionary *json = stored ?: NCLRReadKeypadConfiguration();
        preferences.gyroEnabled = NCLRInputFlag(json, @"gyroEnabled");
        preferences.gyroInvertX = NCLRInputFlag(json, @"gyroInvertX");
        preferences.gyroInvertY = NCLRInputFlag(json, @"gyroInvertY");
        preferences.gyroSensitivity = NCLRInputSensitivity(json, @"gyroSensitivity", 1.0, 0.25, 2.5);
        preferences.mouseInvertX = NCLRInputFlag(json, @"mouseInvertX");
        preferences.mouseInvertY = NCLRInputFlag(json, @"mouseInvertY");
        preferences.mouseSwapAxes = NCLRInputFlag(json, @"mouseSwapAxes");
        preferences.mouseSensitivity = NCLRInputSensitivity(json, @"mouseSensitivity", 1.5, 0.5, 5.0);
        preferences.hidePointerDot = NCLRInputFlag(json, @"hidePointerDot");
        [preferences updateMouseMirrors];
        if (!stored) [preferences save];
    });
    return preferences;
}

- (void)updateMouseMirrors {
    NCLRMouseInvertX = self.mouseInvertX;
    NCLRMouseInvertY = self.mouseInvertY;
    NCLRMouseSwapAxes = self.mouseSwapAxes;
    NCLRMouseSensitivity = self.mouseSensitivity;
    NCLRHidePointerDot = self.hidePointerDot;
}

- (void)save {
    [self updateMouseMirrors];
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"gyroEnabled": @(self.gyroEnabled),
        @"gyroSensitivity": @(self.gyroSensitivity),
        @"gyroInvertX": @(self.gyroInvertX),
        @"gyroInvertY": @(self.gyroInvertY),
        @"mouseInvertX": @(self.mouseInvertX),
        @"mouseInvertY": @(self.mouseInvertY),
        @"mouseSwapAxes": @(self.mouseSwapAxes),
        @"mouseSensitivity": @(self.mouseSensitivity),
        @"hidePointerDot": @(self.hidePointerDot),
    } forKey:NCLRHardwareInputPreference];
}
@end

static NSString *const NCLRInventoryEscape = @"inventoryEscape";
static NSString *const NCLRPauseEscape = @"pauseEscape";
static NSString *const NCLRInventoryKeyboard = @"inventoryKeyboard";
static NSString *const NCLRPauseKeyboard = @"pauseKeyboard";
static NSString *const NCLRInventoryShift = @"menu.inventory.shift";

static BOOL NCLRIsMenuKey(NSString *key) {
    return [key isEqualToString:NCLRInventoryEscape] || [key isEqualToString:NCLRPauseEscape] ||
        [key isEqualToString:NCLRInventoryKeyboard] || [key isEqualToString:NCLRPauseKeyboard];
}

static CGFloat NCLRKeyWidthForPosition(NSDictionary *position, NSString *key) {
    CGFloat height = [position[@"size"] doubleValue];
    CGFloat width = [position[@"width"] doubleValue];
    if (!isfinite(width) || width <= 0.0) {
        width = NCLRIsMenuKey(key) ? height * 2.2 : height;
    }
    return MAX(0.045, MIN(1.0, width));
}

@interface NCLRKeymap : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *bindings;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *positions;
@property (nonatomic, strong) NSMutableSet<NSString *> *deletedKeys;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *triggerModes;
@property (nonatomic, strong) NSMutableSet<NSString *> *swipeThroughKeys;
@property (nonatomic, assign) CGFloat buttonSize;
@property (nonatomic, assign) CGFloat opacity;
@property (nonatomic, copy) NSString *touchMode;
@property (nonatomic, assign) BOOL splitControls;
@property (nonatomic, assign) BOOL dynamicJoystick;
@property (nonatomic, assign) NSInteger layoutVersion;
@property (nonatomic, assign) BOOL leftHanded;
@property (nonatomic, assign) BOOL joystickSprint;
@property (nonatomic, assign) CGFloat sensitivity;
@property (nonatomic, assign) CGFloat joystickDeadzone;
@property (nonatomic, assign) BOOL sprintButton;
@property (nonatomic, assign) NSInteger buttonStyle;
@property (nonatomic, assign) BOOL iconLabels;
@property (nonatomic, strong) NSMutableSet<NSString *> *hiddenKeys;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *menuKeys;
+ (instancetype)shared;
- (BOOL)isHidden:(NSString *)key;
- (void)setHidden:(BOOL)hidden forKey:(NSString *)key;
- (void)applyPreset:(NSString *)preset;
- (void)load;
- (void)save;
- (BOOL)saveWithError:(NSError **)error;
- (NSString *)path;
- (void)addKey:(NSString *)key label:(NSString *)label;
- (NSString *)addMenuKey:(NSString *)key label:(NSString *)label screen:(NSInteger)screen;
- (NSString *)labelForCanvasKey:(NSString *)key;
- (BOOL)isMenuCanvasKey:(NSString *)key;
- (void)resetLayout;
- (void)ensureInventoryKeys;
@end

@implementation NCLRKeymap
+ (instancetype)shared {
    static NCLRKeymap *keymap;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keymap = [[NCLRKeymap alloc] init];
        [keymap load];
    });
    return keymap;
}

- (NSString *)path {
    return NCLRKeypadPath();
}

- (void)load {
    self.buttonSize = 1.0;
    self.bindings = [@{
        @"forward" : @"W",
        @"back" : @"S",
        @"left" : @"A",
        @"right" : @"D",
        @"jump" : @"Space",
        @"sneak" : @"Shift",
        @"sprint" : @"Ctrl",
        @"attack" : @"MouseLeft",
        @"use" : @"MouseRight",
        @"inventory" : @"E",
        @"chat" : @"T",
        @"pause" : @"Esc",
        @"gameMenu" : @"Esc",
        @"settings" : @"F1",
        @"debug" : @"F3",
        @"perspective" : @"F5",
        @"offhand" : @"F",
        @"shield" : @"MouseRight",
        @"move" : @"移动",
        NCLRInventoryEscape : @"ESC",
        NCLRPauseEscape : @"ESC",
        NCLRInventoryKeyboard : @"键盘",
        NCLRPauseKeyboard : @"键盘",
    } mutableCopy];
    self.opacity = 0.55;
    self.layoutVersion = 2;
    self.deletedKeys = [NSMutableSet set];
    self.triggerModes = [NSMutableDictionary dictionary];
    self.swipeThroughKeys = [NSMutableSet set];
    self.menuKeys = [NSMutableArray array];
    self.leftHanded = NO;
    self.joystickSprint = NO;
    self.sensitivity = 1.0;
    self.joystickDeadzone = 0.16;
    self.sprintButton = YES;
    self.buttonStyle = 0;
    self.iconLabels = NO;
    self.hiddenKeys = [NSMutableSet setWithArray:@[@"settings", @"debug", @"perspective", @"offhand", @"shield"]];
    self.touchMode = @"crosshair";
    self.splitControls = NO;
    self.dynamicJoystick = NO;
    self.positions = [@{
        NCLRInventoryEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRPauseEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRInventoryKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        NCLRPauseKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        @"forward" : @{ @"x" : @0.10, @"y" : @0.80, @"size" : @0.10 },
        @"back" : @{ @"x" : @0.16, @"y" : @0.88, @"size" : @0.08 },
        @"left" : @{ @"x" : @0.07, @"y" : @0.88, @"size" : @0.08 },
        @"right" : @{ @"x" : @0.20, @"y" : @0.74, @"size" : @0.08 },
        @"jump" : @{ @"x" : @0.86, @"y" : @0.78, @"size" : @0.15 },
        @"sneak" : @{ @"x" : @0.72, @"y" : @0.88, @"size" : @0.09 },
        @"sprint" : @{ @"x" : @0.30, @"y" : @0.90, @"size" : @0.07 },
        @"attack" : @{ @"x" : @0.93, @"y" : @0.62, @"size" : @0.13 },
        @"use" : @{ @"x" : @0.78, @"y" : @0.64, @"size" : @0.12 },
        @"inventory" : @{ @"x" : @0.76, @"y" : @0.12, @"size" : @0.065 },
        @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
        @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
        @"gameMenu" : @{ @"x" : @0.92, @"y" : @0.20, @"size" : @0.065 },
        @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
        @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
        @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
        @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
        @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
        @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
        @"move" : @{ @"x" : @0.14, @"y" : @0.74, @"size" : @0.28 },
    } mutableCopy];
    NSDictionary *json = NCLRReadKeypadConfiguration();
    NSNumber *size = json[@"buttonSize"];
    if ([size isKindOfClass:[NSNumber class]]) {
        self.buttonSize = MAX(0.5, MIN(2.0, size.doubleValue));
    }
    NSNumber *opacity = json[@"opacity"];
    if ([opacity isKindOfClass:[NSNumber class]]) {
        self.opacity = MAX(0.15, MIN(1.0, opacity.doubleValue));
    }
    NSString *mode = NCLRString(json[@"touchMode"]);
    if (mode.length > 0) {
        self.touchMode = mode;
    }
    NSNumber *splitControls = json[@"splitControls"];
    if ([splitControls isKindOfClass:NSNumber.class]) self.splitControls = splitControls.boolValue;
    NSNumber *dynamic = json[@"dynamicJoystick"];
    if ([dynamic isKindOfClass:[NSNumber class]]) {
        self.dynamicJoystick = dynamic.boolValue;
    }
    NSNumber *left = json[@"leftHanded"];
    if ([left isKindOfClass:[NSNumber class]]) self.leftHanded = left.boolValue;
    NSNumber *joystickSprint = json[@"joystickSprint"];
    if ([joystickSprint isKindOfClass:[NSNumber class]]) self.joystickSprint = joystickSprint.boolValue;
    NSNumber *sensitivity = json[@"sensitivity"];
    if ([sensitivity isKindOfClass:[NSNumber class]]) {
        self.sensitivity = MAX(0.5, MIN(2.0, sensitivity.doubleValue));
    }
    if ([json[@"triggerModes"] isKindOfClass:NSDictionary.class]) {
        self.triggerModes = [json[@"triggerModes"] mutableCopy];
    }
    NSArray *swipeThrough = json[@"swipeThrough"];
    if ([swipeThrough isKindOfClass:NSArray.class]) {
        [self.swipeThroughKeys removeAllObjects];
        for (id key in swipeThrough) {
            if ([key isKindOfClass:NSString.class]) [self.swipeThroughKeys addObject:key];
        }
    }
    NSNumber *deadzone = json[@"joystickDeadzone"];
    if ([deadzone isKindOfClass:[NSNumber class]]) {
        self.joystickDeadzone = MAX(0.05, MIN(0.35, deadzone.doubleValue));
    }
    NSNumber *sprintButton = json[@"sprintButton"];
    if ([sprintButton isKindOfClass:[NSNumber class]]) {
        self.sprintButton = sprintButton.boolValue;
    }
    NSNumber *buttonStyle = json[@"buttonStyle"];
    if ([buttonStyle isKindOfClass:[NSNumber class]]) {
        self.buttonStyle = MAX(0, MIN(2, buttonStyle.integerValue));
    }
    NSNumber *iconLabels = json[@"iconLabels"];
    if ([iconLabels isKindOfClass:[NSNumber class]]) {
        self.iconLabels = iconLabels.boolValue;
    }
    NSDictionary *saved = json[@"bindings"];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in saved) {
            NSString *value = NCLRString(saved[key]);
            if (key.length > 0 && value.length > 0) {
                self.bindings[key] = value;
            }
        }
    }
    NSDictionary *layout = json[@"layout"];
    if ([layout isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in layout) {
            id value = layout[key];
            if (![value isKindOfClass:NSDictionary.class]) continue;
            NSNumber *x = value[@"x"], *y = value[@"y"], *size = value[@"size"], *width = value[@"width"];
            if (![x isKindOfClass:NSNumber.class] || ![y isKindOfClass:NSNumber.class] ||
                !isfinite(x.doubleValue) || !isfinite(y.doubleValue) ||
                x.doubleValue < 0 || x.doubleValue > 1 || y.doubleValue < 0 || y.doubleValue > 1) continue;
            if (![size isKindOfClass:NSNumber.class] || !isfinite(size.doubleValue)) {
                size = self.positions[key][@"size"] ?: @0.12;
            }
            CGFloat widthValue = [width isKindOfClass:NSNumber.class] && isfinite(width.doubleValue)
                ? width.doubleValue : (NCLRIsMenuKey(key) ? size.doubleValue * 2.2 : size.doubleValue);
            self.positions[key] = @{@"x": x, @"y": y,
                                    @"size": @(MAX(0.045, MIN(0.45, size.doubleValue))),
                                    @"width": @(MAX(0.045, MIN(1.0, widthValue)))};

        }
    }
    NSArray *menuKeys = json[@"menuKeys"];
    if ([menuKeys isKindOfClass:NSArray.class]) {
        [self.menuKeys removeAllObjects];
        for (id raw in menuKeys) {
            if (![raw isKindOfClass:NSDictionary.class]) continue;
            NSString *identifier = NCLRString(raw[@"id"]);
            NSString *screen = NCLRString(raw[@"screen"]);
            NSString *label = NCLRString(raw[@"label"]);
            BOOL validScreen = [screen isEqualToString:@"inventory"] || [screen isEqualToString:@"pause"];
            if (identifier.length == 0 || !validScreen ||
                ![label isKindOfClass:NSString.class] || label.length == 0) continue;
            [self.menuKeys addObject:[@{@"id": identifier, @"screen": screen, @"label": label} mutableCopy]];
            if (self.positions[identifier] == nil) {
                self.positions[identifier] = @{@"x": @0.5, @"y": @0.5,
                                               @"size": @0.12, @"width": @0.12};
            }
        }
    }
    NSArray *deleted = json[@"deletedKeys"];
    if ([deleted isKindOfClass:NSArray.class]) {
        for (id key in deleted) {
            if ([key isKindOfClass:NSString.class]) [self.deletedKeys addObject:key];
        }
    }
    NSArray *hidden = json[@"hidden"];
    if ([hidden isKindOfClass:[NSArray class]]) {
        [self.hiddenKeys removeAllObjects];
        for (NSString *key in hidden) {
            if ([key isKindOfClass:[NSString class]]) [self.hiddenKeys addObject:key];
        }
    }
    // The inventory lets the player search its items: keep the keyboard
    // button there, even for configs written by builds that removed it.
    [self ensureInventoryKeys];
    // The system-keyboard control is now a persistent, editable overlay.
    [self.hiddenKeys removeObject:@"keyboard"];
    [self.deletedKeys removeObject:@"keyboard"];
    if (self.bindings[@"keyboard"] == nil) {
        self.bindings[@"keyboard"] = @"键盘";
    }
    if (self.positions[@"keyboard"] == nil) {
        self.positions[@"keyboard"] = @{ @"x" : @0.66, @"y" : @0.12,
                                         @"size" : @0.075, @"width" : @0.075 };
    }
    if (self.bindings[@"move"] == nil) {
        self.bindings[@"move"] = @"移动";
    }
    if (self.positions[@"move"] == nil) {
        self.positions[@"move"] = @{ @"x" : @0.16, @"y" : @0.78, @"size" : @0.30 };
    }
    // The game's own pause and options screens are reached with Esc. A
    // separate button makes that reachable without the mod's settings screen.
    if (self.bindings[@"gameMenu"] == nil) {
        self.bindings[@"gameMenu"] = @"Esc";
    }
    if (self.positions[@"gameMenu"] == nil) {
        self.positions[@"gameMenu"] = @{ @"x" : @0.92, @"y" : @0.20,
                                          @"size" : @0.065 };
    }
    if ([self.deletedKeys containsObject:@"gameMenu"]) {
        [self.deletedKeys removeObject:@"gameMenu"];
    }
    // Write the migrations once so the engine sees the new keys.
    [self save];
}

- (void)addKey:(NSString *)key label:(NSString *)label {
    if (key.length == 0) {
        return;
    }
    if ([key isEqualToString:@"keyboard"]) {
        // The keyboard control ships hidden by default; adding it from the
        // picker means making that control visible and placing it.
        self.bindings[key] = label.length > 0 ? label : @"系统键盘";
        [self.deletedKeys removeObject:key];
        [self.hiddenKeys removeObject:key];
        if (self.positions[key] == nil) {
            self.positions[key] = @{ @"x" : @0.50, @"y" : @0.50,
                                      @"size" : @0.075, @"width" : @0.075 };
        }
        return;
    }
    if ([self.deletedKeys containsObject:key]) {
        [self.deletedKeys removeObject:key];
        return;
    }
    if (self.bindings[key] != nil) {
        return;
    }
    self.bindings[key] = label.length > 0 ? label : key;
    self.positions[key] = @{ @"x" : @0.50, @"y" : @0.50, @"size" : @0.12, @"width" : @0.12 };
}

- (NSString *)addMenuKey:(NSString *)key label:(NSString *)label screen:(NSInteger)screen {
    NSString *screenName = screen == 1 ? @"inventory" : @"pause";
    NSString *identifier = [NSString stringWithFormat:@"menu.%@.%@",
                            screenName, NSUUID.UUID.UUIDString.lowercaseString];
    NSDictionary *item = @{@"id": identifier, @"screen": screenName,
                           @"label": label.length > 0 ? label : key,
                           @"x": @0.50, @"y": @0.30,
                           @"size": @0.12, @"width": @0.12};
    [self.menuKeys addObject:[item mutableCopy]];
    self.positions[identifier] = @{@"x": @0.50, @"y": @0.30,
                                   @"size": @0.12, @"width": @0.12};
    return identifier;
}

- (BOOL)isMenuCanvasKey:(NSString *)key {
    for (NSDictionary *item in self.menuKeys) {
        if ([item[@"id"] isEqual:key]) return YES;
    }
    return NO;
}

- (NSString *)labelForCanvasKey:(NSString *)key {
    for (NSDictionary *item in self.menuKeys) {
        if ([item[@"id"] isEqual:key]) return item[@"label"];
    }
    return self.bindings[key] ?: key;
}

- (void)resetLayout {
    [self.deletedKeys removeAllObjects];
    [self.menuKeys removeAllObjects];
    self.positions = [@{
        NCLRInventoryEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRPauseEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRInventoryKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        NCLRPauseKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        @"forward" : @{ @"x" : @0.10, @"y" : @0.80, @"size" : @0.10 },
        @"back" : @{ @"x" : @0.16, @"y" : @0.88, @"size" : @0.08 },
        @"left" : @{ @"x" : @0.07, @"y" : @0.88, @"size" : @0.08 },
        @"right" : @{ @"x" : @0.20, @"y" : @0.74, @"size" : @0.08 },
        @"jump" : @{ @"x" : @0.86, @"y" : @0.78, @"size" : @0.15 },
        @"sneak" : @{ @"x" : @0.72, @"y" : @0.88, @"size" : @0.09 },
        @"sprint" : @{ @"x" : @0.30, @"y" : @0.90, @"size" : @0.07 },
        @"attack" : @{ @"x" : @0.93, @"y" : @0.62, @"size" : @0.13 },
        @"use" : @{ @"x" : @0.78, @"y" : @0.64, @"size" : @0.12 },
        @"inventory" : @{ @"x" : @0.76, @"y" : @0.12, @"size" : @0.065 },
        @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
        @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
        @"gameMenu" : @{ @"x" : @0.92, @"y" : @0.20, @"size" : @0.065 },
        @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
        @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
        @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
        @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
        @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
        @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
        @"move" : @{ @"x" : @0.14, @"y" : @0.74, @"size" : @0.28 },
    } mutableCopy];
    [self.hiddenKeys setSet:[NSSet setWithArray:@[@"settings", @"debug", @"perspective", @"offhand", @"shield"]]];
    [self.swipeThroughKeys removeAllObjects];
    [self ensureInventoryKeys];
}

/// The inventory always offers a keyboard to search items, and a Shift key
/// so a stack can be moved with a tap. Older layouts did not have either.
- (void)ensureInventoryKeys {
    if (self.bindings[NCLRInventoryKeyboard] == nil) {
        self.bindings[NCLRInventoryKeyboard] = @"键盘";
    }
    if (self.positions[NCLRInventoryKeyboard] == nil) {
        self.positions[NCLRInventoryKeyboard] = @{@"x": @0.18, @"y": @0.066,
                                                  @"size": @0.092};
    }
    [self.deletedKeys removeObject:NCLRInventoryKeyboard];
    BOOL hasShift = NO;
    for (NSDictionary *item in self.menuKeys) {
        if ([item[@"id"] isEqual:NCLRInventoryShift]) { hasShift = YES; break; }
    }
    if (!hasShift && ![self.deletedKeys containsObject:NCLRInventoryShift]) {
        [self.menuKeys addObject:[@{@"id": NCLRInventoryShift,
                                    @"screen": @"inventory",
                                    @"label": @"Shift"} mutableCopy]];
    }
    if (self.positions[NCLRInventoryShift] == nil) {
        self.positions[NCLRInventoryShift] = @{@"x": @0.30, @"y": @0.066,
                                               @"size": @0.092};
    }
}

- (BOOL)isHidden:(NSString *)key {
    return [self.hiddenKeys containsObject:key];
}

- (void)setHidden:(BOOL)hidden forKey:(NSString *)key {
    if (key.length == 0) return;
    if (hidden) {
        [self.hiddenKeys addObject:key];
    } else {
        [self.hiddenKeys removeObject:key];
    }
}

- (void)applyPreset:(NSString *)preset {
    NSDictionary *inventoryEscape = self.positions[NCLRInventoryEscape];
    NSDictionary *pauseEscape = self.positions[NCLRPauseEscape];
    NSDictionary *inventoryKeyboard = self.positions[NCLRInventoryKeyboard];
    NSDictionary *inventoryShift = self.positions[NCLRInventoryShift];
    NSDictionary *pauseKeyboard = self.positions[NCLRPauseKeyboard];
    NSDictionary *gameMenu = self.positions[@"gameMenu"];
    if ([preset isEqualToString:@"classic"]) {
        self.positions = [@{
            @"forward" : @{ @"x" : @0.13, @"y" : @0.76, @"size" : @0.16 },
            @"back" : @{ @"x" : @0.24, @"y" : @0.86, @"size" : @0.10 },
            @"left" : @{ @"x" : @0.08, @"y" : @0.86, @"size" : @0.10 },
            @"right" : @{ @"x" : @0.24, @"y" : @0.66, @"size" : @0.10 },
            @"jump" : @{ @"x" : @0.92, @"y" : @0.78, @"size" : @0.16 },
            @"sneak" : @{ @"x" : @0.81, @"y" : @0.88, @"size" : @0.10 },
            @"sprint" : @{ @"x" : @0.72, @"y" : @0.78, @"size" : @0.10 },
            @"attack" : @{ @"x" : @0.80, @"y" : @0.62, @"size" : @0.16 },
            @"use" : @{ @"x" : @0.92, @"y" : @0.48, @"size" : @0.16 },
            @"inventory" : @{ @"x" : @0.72, @"y" : @0.95, @"size" : @0.08 },
            @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
            @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
            @"gameMenu" : @{ @"x" : @0.92, @"y" : @0.20, @"size" : @0.065 },
            @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
            @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
            @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
            @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
            @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
            @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
            @"move" : @{ @"x" : @0.16, @"y" : @0.78, @"size" : @0.30 },
        } mutableCopy];
        [self.hiddenKeys removeAllObjects];
    } else {
        [self resetLayout];
        if ([preset isEqualToString:@"minimal"]) {
            [self.hiddenKeys addObjectsFromArray:@[@"chat", @"inventory"]];
        }
    }
    if (inventoryEscape) self.positions[NCLRInventoryEscape] = inventoryEscape;
    if (pauseEscape) self.positions[NCLRPauseEscape] = pauseEscape;
    if (inventoryKeyboard) self.positions[NCLRInventoryKeyboard] = inventoryKeyboard;
    if (inventoryShift) self.positions[NCLRInventoryShift] = inventoryShift;
    if (pauseKeyboard) self.positions[NCLRPauseKeyboard] = pauseKeyboard;
    if (gameMenu) self.positions[@"gameMenu"] = gameMenu;
    [self ensureInventoryKeys];
}

- (void)save {
    [self saveWithError:nil];
}

- (BOOL)saveWithError:(NSError **)error {
    NSDictionary *json = @{
        @"layoutVersion" : @(self.layoutVersion),
        @"buttonSize" : @(self.buttonSize),
        @"opacity" : @(self.opacity),
        @"touchMode" : self.touchMode ?: @"crosshair",
        @"splitControls" : @(self.splitControls),
        @"dynamicJoystick" : @(self.dynamicJoystick),
        @"leftHanded" : @(self.leftHanded),
        @"joystickSprint" : @(self.joystickSprint),
        @"sensitivity" : @(self.sensitivity),
        @"joystickDeadzone" : @(self.joystickDeadzone),
        @"sprintButton" : @(self.sprintButton),
        @"buttonStyle" : @(self.buttonStyle),
        @"iconLabels" : @(self.iconLabels),
        @"hidden" : self.hiddenKeys.allObjects ?: @[],
        @"deletedKeys" : self.deletedKeys.allObjects ?: @[],
        @"menuKeys" : self.menuKeys ?: @[],
        @"bindings" : self.bindings ?: @{},
        @"layout" : self.positions ?: @{},
        @"triggerModes" : self.triggerModes ?: @{},
        @"swipeThrough" : self.swipeThroughKeys.allObjects ?: @[],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:error];
    return data && [data writeToFile:self.path options:NSDataWritingAtomic error:error];
}
@end

#pragma mark - Store

@interface NCLRStore : NSObject
@property (nonatomic, strong) NSMutableArray<NCLRVersion *> *versions;
@property (nonatomic, strong) NSMutableArray<NCLRMod *> *mods;
@property (nonatomic, copy) NSString *selectedVersion;
@property (nonatomic, copy) NSString *clientId;
+ (instancetype)shared;
- (void)save;
- (NCLRVersion *)selected;
- (void)selectVersion:(NCLRVersion *)version;
- (NCLRVersion *)addVersionNamed:(NSString *)name game:(NSString *)game loader:(NSString *)loader;
- (void)deleteVersion:(NCLRVersion *)version;
- (void)reloadMods;
- (void)migrateLegacyMods;
- (BOOL)importModAtURL:(NSURL *)url error:(NSString **)error;
- (void)deleteMod:(NCLRMod *)mod;
- (void)setMod:(NCLRMod *)mod enabled:(BOOL)enabled;
- (NSString *)versionsDirectory;
- (NSString *)modsDirectory;
- (NSString *)configPath;
@end

@implementation NCLRStore
+ (instancetype)shared {
    static NCLRStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[NCLRStore alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _versions = [NSMutableArray array];
        _mods = [NSMutableArray array];
        [self load];
    }
    return self;
}

- (NSString *)versionsDirectory {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"versions"];
    NCLRCreateDirectory(path);
    return path;
}

- (NSString *)modsDirectory {
    // Horizon reads content mods from `horizon-mods`, not the old `mods`
    // folder. Keep the launcher's import destination in sync with the engine.
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"horizon-mods"];
    NCLRCreateDirectory(path);
    return path;
}

- (NSString *)configPath {
    return [NCLRDocuments() stringByAppendingPathComponent:@"nclr-launcher.json"];
}

- (void)load {
    NSString *savedClientId = [[NSUserDefaults standardUserDefaults] stringForKey:kNCLRClientKey];
    self.clientId = savedClientId.length > 0 ? savedClientId : kNCLRDefaultClientID;
    NSData *data = [NSData dataWithContentsOfFile:self.configPath];
    NSDictionary *json = nil;
    if (data.length > 0) {
        json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }
    if ([json isKindOfClass:[NSDictionary class]]) {
        for (NSDictionary *item in json[@"versions"] ?: @[]) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                [self.versions addObject:[NCLRVersion fromDictionary:item]];
            }
        }
        self.selectedVersion = NCLRString(json[@"selectedVersion"]) ?: @"";
    }
    if (self.versions.count == 0) {
        NCLRVersion *version = [[NCLRVersion alloc] init];
        version.identifier = @"26.3";
        version.name = @"Minecraft 26.3";
        version.gameVersion = @"26.3";
        version.loader = @"Vanilla";
        version.installed = NO;
        [self.versions addObject:version];
        self.selectedVersion = version.identifier;
        [self save];
    }
    if (self.selectedVersion.length == 0) {
        self.selectedVersion = self.versions.firstObject.identifier;
    }
    [self migrateLegacyMods];
    [self reloadMods];
}

- (void)save {
    NSMutableArray *items = [NSMutableArray array];
    for (NCLRVersion *version in self.versions) {
        [items addObject:[version dictionary]];
    }
    NSDictionary *json = @{
        @"versions" : items,
        @"selectedVersion" : self.selectedVersion ?: @"",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:self.configPath atomically:YES];
    [[NSUserDefaults standardUserDefaults] setObject:self.clientId ?: @"" forKey:kNCLRClientKey];
}

- (NCLRVersion *)selected {
    for (NCLRVersion *version in self.versions) {
        if ([version.identifier isEqualToString:self.selectedVersion]) {
            return version;
        }
    }
    return self.versions.firstObject;
}

- (void)selectVersion:(NCLRVersion *)version {
    self.selectedVersion = version.identifier;
    [self save];
}

- (NCLRVersion *)addVersionNamed:(NSString *)name game:(NSString *)game loader:(NSString *)loader {
    NSString *base = name.length > 0 ? name : game;
    NSString *identifier = [[base lowercaseString]
        stringByReplacingOccurrencesOfString:@" " withString:@"-"];
    identifier = [[identifier componentsSeparatedByCharactersInSet:
        [[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"-"];
    if (identifier.length == 0) {
        identifier = [NSString stringWithFormat:@"version-%lu", (unsigned long)self.versions.count + 1];
    }
    NCLRVersion *version = [[NCLRVersion alloc] init];
    version.identifier = identifier;
    version.name = name.length > 0 ? name : [NSString stringWithFormat:@"Minecraft %@", game];
    version.gameVersion = game.length > 0 ? game : @"26.3";
    version.loader = loader.length > 0 ? loader : @"Vanilla";
    version.installed = NO;
    [self.versions addObject:version];
    NCLRCreateDirectory([[self versionsDirectory] stringByAppendingPathComponent:identifier]);
    [self save];
    return version;
}

- (void)deleteVersion:(NCLRVersion *)version {
    [self.versions removeObject:version];
    if ([self.selectedVersion isEqualToString:version.identifier]) {
        self.selectedVersion = self.versions.firstObject.identifier ?: @"";
    }
    [self save];
}

- (void)migrateLegacyMods {
    NSString *legacy = [NCLRDocuments() stringByAppendingPathComponent:@"mods"];
    NSArray<NSString *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:legacy error:nil];
    for (NSString *file in files) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"hmod"]) {
            continue;
        }
        NSString *destination = [self.modsDirectory stringByAppendingPathComponent:file];
        if (![[NSFileManager defaultManager] fileExistsAtPath:destination]) {
            [[NSFileManager defaultManager] copyItemAtPath:[legacy stringByAppendingPathComponent:file]
                                                    toPath:destination error:nil];
        }
    }
}

- (void)reloadMods {
    [self.mods removeAllObjects];
    NSArray<NSString *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:self.modsDirectory error:nil];
    NSDictionary *enabled = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"NCLRModsEnabled"] ?: @{};
    NSDictionary *switches = NCLRReadModSwitches();
    for (NSString *file in files) {
        NSString *extension = file.pathExtension.lowercaseString;
        if (![extension isEqualToString:@"hmod"]) {
            continue;
        }
        NSString *path = [self.modsDirectory stringByAppendingPathComponent:file];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        NCLRMod *mod = [[NCLRMod alloc] init];
        mod.name = file;
        mod.path = path;
        mod.size = [attributes[NSFileSize] unsignedLongLongValue];
        mod.identifier = NCLRModIdentifier(path) ?: file.stringByDeletingPathExtension;
        NSNumber *gameSwitch = switches[mod.identifier];
        mod.enabled = gameSwitch != nil ? gameSwitch.boolValue : [enabled[file] boolValue];
        [self.mods addObject:mod];
    }
    [self.mods sortUsingComparator:^NSComparisonResult(NCLRMod *a, NCLRMod *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

- (BOOL)importModAtURL:(NSURL *)url error:(NSString **)error {
    if (![url.pathExtension.lowercaseString isEqualToString:@"hmod"]) {
        if (error) {
            *error = NCLRL(@"Horizon 只加载 .hmod 模组；Java .jar 需要先用 horizon-port-pack 移植。");
        }
        return NO;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *destination = [self.modsDirectory stringByAppendingPathComponent:url.lastPathComponent];
    [[NSFileManager defaultManager] removeItemAtPath:destination error:nil];
    NSError *copyError = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:destination]
                                                       error:&copyError];
    if (scoped) {
        [url stopAccessingSecurityScopedResource];
    }
    if (!ok && error) {
        *error = copyError.localizedDescription ?: NCLRL(@"无法导入模组");
    }
    if (ok) {
        [self reloadMods];
        for (NCLRMod *mod in self.mods) {
            if ([mod.name isEqualToString:url.lastPathComponent]) {
                [self setMod:mod enabled:YES];
                break;
            }
        }
    }
    return ok;
}

- (void)deleteMod:(NCLRMod *)mod {
    NCLRWriteModSwitch(mod.identifier, NO, YES);
    [[NSFileManager defaultManager] removeItemAtPath:mod.path error:nil];
    [self reloadMods];
}

- (void)setMod:(NCLRMod *)mod enabled:(BOOL)enabled {
    NSMutableDictionary *values = [[[NSUserDefaults standardUserDefaults]
        dictionaryForKey:@"NCLRModsEnabled"] mutableCopy] ?: [NSMutableDictionary dictionary];
    values[mod.name] = @(enabled);
    [[NSUserDefaults standardUserDefaults] setObject:values forKey:@"NCLRModsEnabled"];
    NCLRWriteModSwitch(mod.identifier, enabled, NO);
    mod.enabled = enabled;
}
@end

#pragma mark - Auth

static NSString *NCLRTextureCache(NSString *uuid, NSString *filename) {
    if (uuid.length != 32 ||
        [uuid rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
            @"0123456789abcdefABCDEF"] invertedSet]].location != NSNotFound) return nil;
    NSString *directory = NSTemporaryDirectory();
    return [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"nclr-%@-%@", uuid, filename]];
}

static NSDictionary *NCLRReadAppearance(NSString *uuid) {
    if (uuid.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:[NCLRDocuments() stringByAppendingPathComponent:@".nclr-appearance.json"]];
    id profile = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [profile isKindOfClass:NSDictionary.class] && [profile[@"id"] isEqualToString:uuid] ? profile : nil;
}

static void NCLRSaveAppearance(NSDictionary *profile) {
    NSDictionary *appearance = @{
        @"id": profile[@"id"], @"skins": profile[@"skins"] ?: @[], @"capes": profile[@"capes"] ?: @[]
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:appearance options:0 error:nil];
    [data writeToFile:[NCLRDocuments() stringByAppendingPathComponent:@".nclr-appearance.json"] atomically:YES];
}

static NSDictionary *NCLRActiveTexture(NSDictionary *profile, NSString *key) {
    id values = profile[key];
    if (![values isKindOfClass:NSArray.class]) return nil;
    for (id entry in values) {
        if ([entry isKindOfClass:NSDictionary.class] && [entry[@"state"] isEqual:@"ACTIVE"]) return entry;
    }
    return nil;
}

#pragma mark - Skin library

// Skins the player imported, beside the game in `Documents/skins`, with the
// chosen one in `index.json`. A premium account uploads the file to Microsoft
// when it is applied; an offline account only records it in its own JSON, so
// the engine reads it through HORIZON_OFFLINE_SKIN at launch.
static NSString *NCLRSkinsDirectory(void) {
    NSString *directory = [NCLRDocuments() stringByAppendingPathComponent:@"skins"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return directory;
}

static NSString *NCLRSkinIndexPath(void) {
    return [NCLRSkinsDirectory() stringByAppendingPathComponent:@"index.json"];
}

static NSMutableDictionary *NCLRSkinIndex(void) {
    NSData *data = [NSData dataWithContentsOfFile:NCLRSkinIndexPath()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([json isKindOfClass:NSDictionary.class] && [json[@"skins"] isKindOfClass:NSArray.class]) {
        return [NSMutableDictionary dictionaryWithDictionary:@{
            @"skins": [json[@"skins"] mutableCopy] ?: [NSMutableArray array],
            @"active": NCLRString(json[@"active"]) ?: @"",
        }];
    }
    return [NSMutableDictionary dictionaryWithDictionary:
        @{ @"skins": [NSMutableArray array], @"active": @"" }];
}

static void NCLRSaveSkinIndex(NSDictionary *index) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:index options:0 error:nil];
    [data writeToFile:NCLRSkinIndexPath() atomically:YES];
}

static NSArray<NSDictionary *> *NCLRSkins(void) {
    return NCLRSkinIndex()[@"skins"] ?: @[];
}

static NSDictionary *NCLRSkinWithId(NSString *identifier) {
    if (identifier.length == 0) return nil;
    for (NSDictionary *skin in NCLRSkins()) {
        if ([NCLRString(skin[@"id"]) isEqualToString:identifier]) return skin;
    }
    return nil;
}

static NSDictionary *NCLRActiveSkin(void) {
    NSDictionary *skin = NCLRSkinWithId(NCLRString(NCLRSkinIndex()[@"active"]) ?: @"");
    return skin ?: NCLRSkins().firstObject;
}

static NSString *NCLRSkinPath(NSDictionary *skin) {
    NSString *file = NCLRString(skin[@"file"]);
    if (file.length == 0) file = NCLRString(skin[@"id"]);
    if (file.length == 0) return nil;
    return [NCLRSkinsDirectory() stringByAppendingPathComponent:file];
}

static BOOL NCLRSkinIsSlim(NSDictionary *skin) {
    return [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
}

static BOOL NCLRSkinPngIsValid(NSData *data) {
    const unsigned char signature[] = {137, 80, 78, 71, 13, 10, 26, 10};
    if (data.length < sizeof(signature) || memcmp(data.bytes, signature, sizeof(signature)) != 0) return NO;
    UIImage *image = [UIImage imageWithData:data];
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    size_t width = CGImageGetWidth(cg);
    size_t height = CGImageGetHeight(cg);
    return width == 64 && (height == 64 || height == 32);
}

static NSDictionary *NCLRWriteImportedSkin(NSData *data, NSString *name, BOOL slim) {
    NSString *file = [NSString stringWithFormat:@"skin-%@.png", NSUUID.UUID.UUIDString.lowercaseString];
    NSDictionary *skin = @{@"id": file, @"file": file, @"name": name ?: @"皮肤",
                           @"variant": slim ? @"slim" : @"classic"};
    return [data writeToFile:NCLRSkinPath(skin) atomically:YES] ? skin : nil;
}

static void NCLRRegisterImportedSkin(NSDictionary *skin, BOOL selectInLibrary) {
    NSMutableDictionary *index = NCLRSkinIndex();
    [index[@"skins"] insertObject:skin atIndex:0];
    if (selectInLibrary) index[@"active"] = skin[@"id"];
    NCLRSaveSkinIndex(index);
}

static UIImage *NCLRSkinHeadImage(UIImage *skin) {
    CGImageRef atlas = skin.CGImage;
    if (!atlas) return nil;
    CGFloat unit = CGImageGetWidth(atlas) / 64.0;
    CGImageRef face = CGImageCreateWithImageInRect(atlas, CGRectMake(8 * unit, 8 * unit, 8 * unit, 8 * unit));
    if (!face) return nil;
    UIImage *base = [UIImage imageWithCGImage:face];
    CGImageRelease(face);
    CGImageRef overlay = CGImageCreateWithImageInRect(atlas, CGRectMake(40 * unit, 8 * unit, 8 * unit, 8 * unit));
    if (!overlay) return base;
    UIImage *hat = [UIImage imageWithCGImage:overlay];
    CGImageRelease(overlay);
    CGSize size = base.size;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextSetInterpolationQuality(context.CGContext, kCGInterpolationNone);
        [base drawAtPoint:CGPointZero];
        [hat drawAtPoint:CGPointZero];
    }];
}

static void NCLRSetActiveSkin(NSString *identifier) {
    NSMutableDictionary *index = NCLRSkinIndex();
    index[@"active"] = identifier ?: @"";
    NCLRSaveSkinIndex(index);
}

static BOOL NCLRUpdateSkinVariant(NSString *identifier, BOOL slim) {
    NSMutableDictionary *index = NCLRSkinIndex();
    NSMutableArray *skins = index[@"skins"];
    for (NSInteger position = 0; position < (NSInteger)skins.count; position++) {
        if (![NCLRString(skins[position][@"id"]) isEqualToString:identifier]) continue;
        NSMutableDictionary *skin = [skins[position] mutableCopy];
        skin[@"variant"] = slim ? @"slim" : @"classic";
        skins[position] = skin;
        index[@"skins"] = skins;
        NCLRSaveSkinIndex(index);
        return YES;
    }
    return NO;
}

static NSString *NCLRStoredOfflineTexturePath(NSString *path) {
    NSString *library = [[NCLRDocuments() stringByAppendingPathComponent:@"skins"] stringByAppendingString:@"/"];
    NSString *normalized = path.stringByStandardizingPath;
    return [normalized hasPrefix:library]
        ? [@"../skins/" stringByAppendingString:normalized.lastPathComponent] : path ?: @"";
}

static BOOL NCLRSaveOfflineProfile(NSDictionary *profile, NSString *skinPath, BOOL slim) {
    NSString *file = NCLRString(profile[@"file"]);
    if (file.length == 0) return NO;
    NSString *path = [NCLROfflineDirectory() stringByAppendingPathComponent:file];
    NSData *data = [NSData dataWithContentsOfFile:path];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSMutableDictionary *account = [json isKindOfClass:NSDictionary.class] ? [json mutableCopy]
        : [@{@"name": profile[@"name"], @"uuid": profile[@"uuid"]} mutableCopy];
    account[@"skin"] = NCLRStoredOfflineTexturePath(skinPath);
    if (profile[@"cape"]) account[@"cape"] = NCLRStoredOfflineTexturePath(NCLRString(profile[@"cape"]));
    account[@"slim"] = @(skinPath.length && slim);
    NSData *out = [NSJSONSerialization dataWithJSONObject:account options:NSJSONWritingPrettyPrinted error:nil];
    return out && [out writeToFile:path atomically:YES];
}

static void NCLRCacheSkinForPremium(NSString *uuid, NSDictionary *skin) {
    if (uuid.length != 32) return;
    NSString *source = NCLRSkinPath(skin);
    NSString *cache = NCLRTextureCache(uuid, @"skin.png");
    if (source.length && cache.length) {
        [[NSFileManager defaultManager] removeItemAtPath:cache error:nil];
        [[NSFileManager defaultManager] copyItemAtPath:source toPath:cache error:nil];
    }
    NSMutableDictionary *appearance = [NCLRReadAppearance(uuid) mutableCopy]
        ?: [NSMutableDictionary dictionaryWithDictionary:
            @{ @"id": uuid, @"skins": @[], @"capes": @[] }];
    appearance[@"skins"] = @[@{
        @"state": @"ACTIVE",
        @"variant": NCLRSkinIsSlim(skin) ? @"slim" : @"classic",
        @"url": @"",
    }];
    NCLRSaveAppearance(appearance);
}

static NSData *NCLRSkinMultipartBody(NSString *boundary, NSString *variant, NSData *png) {
    NSMutableData *body = [NSMutableData data];
    [body appendData:[[NSString stringWithFormat:
        @"--%@\r\nContent-Disposition: form-data; name=\"variant\"\r\n\r\n%@\r\n",
        boundary, variant] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:[[NSString stringWithFormat:
        @"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"skin.png\"\r\nContent-Type: image/png\r\n\r\n",
        boundary] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:png];
    [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary]
        dataUsingEncoding:NSUTF8StringEncoding]];
    return body;
}

static void NCLRFetchTexture(NSDictionary *entry, void (^completion)(UIImage *)) {
    NSString *source = NCLRString(entry[@"url"]);
    NSURLComponents *parts = source ? [NSURLComponents componentsWithString:source] : nil;
    if (![parts.host.lowercaseString isEqualToString:@"textures.minecraft.net"] ||
        ![parts.path hasPrefix:@"/texture/"] || parts.user || parts.password || parts.port) {
        completion(nil);
        return;
    }
    parts.scheme = @"https";
    NSURLRequest *request = [NSURLRequest requestWithURL:parts.URL
        cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:12];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *texture = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data.length < 1024 * 1024
            ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(texture); });
    }] resume];
}

static NSString *const NCLRSelectedAccountKey = @"NCLRSelectedAccount";
static NSString *const NCLRAccountsKey = @"NCLRSavedOnlineAccounts";
static NSString *NCLRMicrosoftRequiredMessage(void) {
    return NCLRL(@"请先登录拥有 Minecraft: Java Edition 的 Microsoft 账号。");
}

static NSString *NCLRAccountID(NSString *type, NSString *identifier) {
    return [NSString stringWithFormat:@"%@:%@", type, identifier];
}

static NSDictionary *NCLRSavedOnlineAccounts(void) {
    return [NSUserDefaults.standardUserDefaults dictionaryForKey:NCLRAccountsKey] ?: @{};
}

static void NCLRSetOnlineAccount(NSString *identifier, NSDictionary *profile) {
    NSMutableDictionary *accounts = [NCLRSavedOnlineAccounts() mutableCopy];
    accounts[identifier] = profile;
    [NSUserDefaults.standardUserDefaults setObject:accounts forKey:NCLRAccountsKey];
}

static NSString *NCLRCanonicalUUID(id value) {
    NSString *uuid = [[NCLRString(value) stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    return uuid.length == 32 && [uuid rangeOfCharacterFromSet:invalid].location == NSNotFound ? uuid : nil;
}

static NSDictionary *NCLRTypedOfflineAccount(NSDictionary *profile) {
    if (!profile) return nil;
    NSMutableDictionary *account = [profile mutableCopy];
    account[@"type"] = @"offline";
    account[@"key"] = NCLRAccountID(@"offline", profile[@"file"]);
    return account;
}

static void NCLRCommunityRequest(NSString *api, NSString *action, NSDictionary *body,
                                  void (^completion)(NSInteger, NSDictionary *));

typedef void (^NCLRAuthCompletion)(NSString *token, NSString *name, NSString *error);

@interface NCLRAuth : NSObject <ASWebAuthenticationPresentationContextProviding>
+ (instancetype)shared;
- (void)startWithBrowserClientId:(NSString *)clientId
                       presenter:(UIViewController *)presenter
                      completion:(NCLRAuthCompletion)completion;
- (void)startWithClientId:(NSString *)clientId
                presenter:(UIViewController *)presenter
               completion:(NCLRAuthCompletion)completion;
- (void)loadMicrosoftAccount:(NSDictionary *)account;
- (BOOL)removeAccount:(NSDictionary *)account;
- (NSArray<NSDictionary *> *)accounts;
- (NSDictionary *)selectedAccount;
- (BOOL)hasMicrosoftSession;
- (BOOL)canUseAlternativeAccounts;
- (void)selectAccount:(NSDictionary *)account;
- (void)fetchProfileWithToken:(NSString *)token completion:(NCLRAuthCompletion)completion;
- (void)refreshAppearance:(void (^)(NSDictionary *profile))completion;
- (void)uploadSkinData:(NSData *)png
               variant:(NSString *)variant
                 token:(NSString *)token
            completion:(void (^)(NSString *error))completion;
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) BOOL developerPremium;
@property (nonatomic, copy) NSString *uuid;
@property (nonatomic, strong) ASWebAuthenticationSession *session;
@property (nonatomic, weak) UIViewController *presenter;
@property (nonatomic, strong) SFSafariViewController *authSafari;
@property (nonatomic, copy) void (^progressHandler)(CGFloat fraction, NSString *status);
@end

@implementation NCLRAuth
+ (instancetype)shared {
    static NCLRAuth *auth;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ auth = [[NCLRAuth alloc] init]; });
    return auth;
}

- (void)reportProgress:(CGFloat)fraction status:(NSString *)status {
    void (^handler)(CGFloat, NSString *) = self.progressHandler;
    if (!handler) return;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(fraction, status); });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _token = NCLRReadAccountSecret(kNCLRAccount);
        _name = [NSUserDefaults.standardUserDefaults stringForKey:kNCLRAccountNameKey];
        _uuid = NCLRCanonicalUUID([NSUserDefaults.standardUserDefaults stringForKey:kNCLRAccountUUIDKey]);
        if (_token.length && _uuid && NCLRIsValidPlayerName(_name)) {
            NSString *key = NCLRAccountID(@"msa", _uuid);
            if (!NCLRReadAccountSecret(key)) NCLRWriteAccountSecret(key, _token);
            if (!NCLRSavedOnlineAccounts()[key]) {
                NCLRSetOnlineAccount(key, @{@"key": key, @"type": @"msa", @"uuid": _uuid, @"name": _name});
            }
        }
        [NSFileManager.defaultManager createDirectoryAtPath:NCLROfflineDirectory()
                                 withIntermediateDirectories:YES attributes:nil error:nil];
        (void)NCLRRequiresMicrosoftAccount();
        [NSFileManager.defaultManager removeItemAtPath:
            [NCLRDocuments() stringByAppendingPathComponent:@".nclr-session.json"] error:nil];
        _developerPremium = NO;
    }
    return self;
}

- (NSArray<NSDictionary *> *)accounts {
    NSArray *online = [NCLRSavedOnlineAccounts().allValues sortedArrayUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult kind = [a[@"type"] compare:b[@"type"]];
        return kind == NSOrderedSame ? [a[@"name"] localizedStandardCompare:b[@"name"]] : kind;
    }];
    NSMutableArray *accounts = [online mutableCopy];
    for (NSDictionary *profile in NCLROfflineProfiles()) {
        [accounts addObject:NCLRTypedOfflineAccount(profile)];
    }
    return accounts;
}

- (NSDictionary *)selectedAccount {
    NSString *selected = [NSUserDefaults.standardUserDefaults stringForKey:NCLRSelectedAccountKey];
    for (NSDictionary *profile in self.accounts) {
        if ([profile[@"key"] isEqual:selected]) return profile;
    }
    NSDictionary *microsoft = self.uuid ? NCLRSavedOnlineAccounts()[NCLRAccountID(@"msa", self.uuid)] : nil;
    return microsoft ?: NCLRTypedOfflineAccount(NCLRActiveOfflineProfile()) ?: self.accounts.firstObject;
}

- (BOOL)hasMicrosoftSession {
    for (NSDictionary *profile in NCLRSavedOnlineAccounts().allValues) {
        if (![profile[@"type"] isEqual:@"msa"]) continue;
        NSString *token = NCLRReadAccountSecret(profile[@"key"]);
        if (token.length && !NCLRTokenExpired(token)) return YES;
    }
    return NO;
}

- (BOOL)canUseAlternativeAccounts {
    return !NCLRRequiresMicrosoftAccount() || self.hasMicrosoftSession;
}

- (void)loadMicrosoftAccount:(NSDictionary *)account {
    self.token = account ? NCLRReadAccountSecret(account[@"key"]) : nil;
    self.uuid = account[@"uuid"];
    self.name = account[@"name"];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:self.uuid forKey:kNCLRAccountUUIDKey];
    [defaults setObject:self.name forKey:kNCLRAccountNameKey];
    NCLRWriteAccountSecret(kNCLRAccount, self.token);
}

- (void)selectAccount:(NSDictionary *)account {
    if ([account[@"type"] isEqual:@"msa"]) [self loadMicrosoftAccount:account];
    [NSUserDefaults.standardUserDefaults setObject:account[@"key"] forKey:NCLRSelectedAccountKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:self];
}

- (BOOL)removeAccount:(NSDictionary *)account {
    NSString *key = account[@"key"];
    if ([account[@"type"] isEqual:@"offline"]) {
        NSString *path = [NCLROfflineDirectory() stringByAppendingPathComponent:account[@"file"]];
        NSError *error = nil;
        if (![NSFileManager.defaultManager removeItemAtPath:path error:&error] &&
            !([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError)) return NO;
    } else {
        if (!NCLRWriteAccountSecret(key, nil)) return NO;
        NCLRSetOnlineAccount(key, nil);
        if ([account[@"type"] isEqual:@"msa"] && [self.uuid isEqual:account[@"uuid"]]) {
            [self loadMicrosoftAccount:nil];
        }
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([[defaults stringForKey:NCLRSelectedAccountKey] isEqual:key]) {
        [defaults removeObjectForKey:NCLRSelectedAccountKey];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:self];
    return YES;
}

- (void)fail:(NSString *)message presenter:(UIViewController *)presenter completion:(NCLRAuthCompletion)completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(nil, nil, message ?: NCLRL(@"登录失败"));
    });
    (void)presenter;
}

- (void)postForm:(NSString *)urlString
           body:(NSString *)body
     completion:(void (^)(NSDictionary *json, NSString *error))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                completion(nil, error.localizedDescription);
                return;
            }
            NSDictionary *json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:[NSDictionary class]]) {
                completion(nil, NCLRL(@"登录服务器返回了无法解析的响应"));
                return;
            }
            completion(json, nil);
        }] resume];
}

- (void)postJSON:(NSString *)urlString
            body:(NSDictionary *)body
         headers:(NSDictionary<NSString *, NSString *> *)headers
      completion:(void (^)(NSDictionary *json, NSInteger status, NSString *error))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    for (NSString *key in headers) {
        [request setValue:headers[key] forHTTPHeaderField:key];
    }
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                completion(nil, 0, error.localizedDescription);
                return;
            }
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            NSDictionary *json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:[NSDictionary class]]) {
                json = @{};
            }
            completion(json, status, nil);
        }] resume];
}

- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:
    (ASWebAuthenticationSession *)session {
    return self.presenter.view.window ?: UIWindow.new;
}

- (void)startWithBrowserClientId:(NSString *)clientId
                       presenter:(UIViewController *)presenter
                      completion:(NCLRAuthCompletion)completion {
    if (clientId.length == 0) {
        completion(nil, nil, NCLRL(@"未配置 Azure Client ID"));
        return;
    }
    self.presenter = presenter;
    [self reportProgress:0.08 status:NCLRL(@"正在打开 Microsoft 登录页…")];
    unsigned char random[48];
    arc4random_buf(random, sizeof(random));
    NSData *randomData = [NSData dataWithBytes:random length:sizeof(random)];
    NSString *verifier = [randomData base64EncodedStringWithOptions:0];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"=" withString:@""];

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(verifier.UTF8String, (CC_LONG)strlen(verifier.UTF8String), digest);
    NSData *digestData = [NSData dataWithBytes:digest length:sizeof(digest)];
    NSString *challenge = [digestData base64EncodedStringWithOptions:0];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"=" withString:@""];

    NSURLComponents *components = [NSURLComponents componentsWithString:
        @"https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize"];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"client_id" value:clientId],
        [NSURLQueryItem queryItemWithName:@"response_type" value:@"code"],
        [NSURLQueryItem queryItemWithName:@"redirect_uri" value:@"nclr://auth"],
        [NSURLQueryItem queryItemWithName:@"scope" value:@"offline_access XboxLive.signin"],
        [NSURLQueryItem queryItemWithName:@"code_challenge" value:challenge],
        [NSURLQueryItem queryItemWithName:@"code_challenge_method" value:@"S256"],
        [NSURLQueryItem queryItemWithName:@"prompt" value:@"select_account"],
    ];
    __weak typeof(self) weakSelf = self;
    ASWebAuthenticationSession *session = [[ASWebAuthenticationSession alloc]
        initWithURL:components.URL
        callbackURLScheme:@"nclr"
        completionHandler:^(NSURL *callbackURL, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ weakSelf.session = nil; });
            if (error != nil || callbackURL == nil) {
                BOOL cancelled = callbackURL == nil && (!error ||
                    ([error.domain isEqual:ASWebAuthenticationSessionErrorDomain] &&
                     error.code == ASWebAuthenticationSessionErrorCodeCanceledLogin));
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, nil, cancelled ? nil : error.localizedDescription);
                });
                return;
            }
            NSURLComponents *result = [NSURLComponents componentsWithURL:callbackURL
                                                 resolvingAgainstBaseURL:NO];
            NSMutableDictionary *query = [NSMutableDictionary dictionary];
            for (NSURLQueryItem *item in result.queryItems) {
                if (item.name.length > 0 && item.value.length > 0) query[item.name] = item.value;
            }
            NSString *code = query[@"code"];
            NSString *oauthError = query[@"error_description"] ?: query[@"error"];
            if (code.length == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, nil, oauthError ?: NCLRL(@"登录页没有返回授权码"));
                });
                return;
            }
            NSString *body = [NSString stringWithFormat:
                @"grant_type=authorization_code&client_id=%@&code=%@&redirect_uri=%@&code_verifier=%@&scope=%@",
                clientId, code, @"nclr%3A%2F%2Fauth", verifier,
                @"offline_access%20XboxLive.signin"];
            [weakSelf reportProgress:0.35 status:NCLRL(@"已获取授权，正在换取令牌…")];
            [weakSelf postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
                        body:body
                  completion:^(NSDictionary *json, NSString *tokenError) {
                NSString *access = NCLRString(json[@"access_token"]);
                if (tokenError || access.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(nil, nil, tokenError ?: NCLRString(json[@"error_description"]) ?: NCLRL(@"授权码换取令牌失败"));
                    });
                    return;
                }
                [weakSelf exchangeMicrosoftToken:access completion:completion];
            }];
        }];
    session.presentationContextProvider = self;
    session.prefersEphemeralWebBrowserSession = NO;
    self.session = session;
    if (![session start]) {
        completion(nil, nil, NCLRL(@"无法启动系统登录浏览器"));
    }
}

- (void)startWithClientId:(NSString *)clientId
                presenter:(UIViewController *)presenter
               completion:(NCLRAuthCompletion)completion {
    if (clientId.length == 0) {
        completion(nil, nil, NCLRL(@"请先配置 Azure Client ID"));
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSString *body = [NSString stringWithFormat:
        @"client_id=%@&scope=%@",
        clientId,
        @"offline_access%20XboxLive.signin"];
    [self postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode"
             body:body
       completion:^(NSDictionary *json, NSString *error) {
        if (error || json[@"error"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, error ?: NCLRString(json[@"error_description"]) ?: NCLRL(@"无法开始登录"));
            });
            return;
        }
        NSString *deviceCode = NCLRString(json[@"device_code"]);
        NSString *userCode = NCLRString(json[@"user_code"]);
        NSString *verification = NCLRString(json[@"verification_uri"]) ?:
            NCLRString(json[@"verification_url"]);
        NSInteger interval = [json[@"interval"] integerValue];
        if (deviceCode.length == 0 || userCode.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, NCLRL(@"设备码响应不完整"));
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:NCLRL(@"使用 Microsoft 登录")
                                 message:[NSString stringWithFormat:
                                    NCLRL(@"在浏览器打开登录页，输入代码：\n\n%@"), userCode]
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"复制代码") style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    UIPasteboard.generalPasteboard.string = userCode;
                }]];
            [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"打开系统登录页") style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    UIPasteboard.generalPasteboard.string = userCode;
                    NSURL *url = verification.length > 0 ? [NSURL URLWithString:verification] : nil;
                    [alert dismissViewControllerAnimated:YES completion:^{
                        if (url != nil) {
                            SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:url];
                            weakSelf.authSafari = safari;
                            [presenter presentViewController:safari animated:YES completion:nil];
                        }
                        [weakSelf pollWithClientId:clientId
                                        deviceCode:deviceCode
                                          interval:MAX(interval, 5)
                                         presenter:presenter
                                        completion:completion];
                    }];
                }]];
            [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
            [presenter presentViewController:alert animated:YES completion:nil];
        });
    }];
}

- (void)pollWithClientId:(NSString *)clientId
              deviceCode:(NSString *)deviceCode
                interval:(NSInteger)interval
               presenter:(UIViewController *)presenter
              completion:(NCLRAuthCompletion)completion {
    __weak typeof(self) weakSelf = self;
    NSString *body = [NSString stringWithFormat:
        @"grant_type=urn:ietf:params:oauth:grant-type:device_code&client_id=%@&device_code=%@",
        clientId, deviceCode];
    [self postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
             body:body
       completion:^(NSDictionary *json, NSString *error) {
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, error); });
            return;
        }
        NSString *accessToken = NCLRString(json[@"access_token"]);
        if (accessToken.length > 0) {
            [weakSelf exchangeMicrosoftToken:accessToken completion:completion];
            return;
        }
        NSString *code = NCLRString(json[@"error"]);
        if ([code isEqualToString:@"authorization_pending"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                [weakSelf pollWithClientId:clientId deviceCode:deviceCode
                                  interval:interval presenter:presenter completion:completion];
            });
            return;
        }
        if ([code isEqualToString:@"slow_down"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval + 5) * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                [weakSelf pollWithClientId:clientId deviceCode:deviceCode
                                  interval:interval + 5 presenter:presenter completion:completion];
            });
            return;
        }
        NSString *message = NCLRString(json[@"error_description"]) ?: code ?: NCLRL(@"登录未完成");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, message); });
    }];
}

- (void)exchangeMicrosoftToken:(NSString *)microsoftToken completion:(NCLRAuthCompletion)completion {
    NSDictionary *xblBody = @{
        @"Properties" : @{
            @"AuthMethod" : @"RPS",
            @"SiteName" : @"user.auth.xboxlive.com",
            @"RpsTicket" : [NSString stringWithFormat:@"d=%@", microsoftToken],
        },
        @"RelyingParty" : @"http://auth.xboxlive.com",
        @"TokenType" : @"JWT",
    };
    __weak typeof(self) weakSelf = self;
    [self reportProgress:0.55 status:NCLRL(@"正在验证 Xbox Live…")];
    [self postJSON:@"https://user.auth.xboxlive.com/user/authenticate"
              body:xblBody headers:@{} completion:^(NSDictionary *xbl, NSInteger status, NSString *error) {
        NSString *xblToken = NCLRString(xbl[@"Token"]);
        NSArray *xui = xbl[@"DisplayClaims"][@"xui"];
        NSString *uhs = xui.count > 0 ? NCLRString(xui.firstObject[@"uhs"]) : nil;
        if (error || xblToken.length == 0 || uhs.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, error ?: NCLRL(@"Xbox Live 认证失败"));
            });
            return;
        }
        NSDictionary *xstsBody = @{
            @"Properties" : @{@"SandboxId" : @"RETAIL", @"UserTokens" : @[xblToken]},
            @"RelyingParty" : @"rp://api.minecraftservices.com/",
            @"TokenType" : @"JWT",
        };
        [weakSelf reportProgress:0.7 status:NCLRL(@"正在验证 XSTS…")];
        [weakSelf postJSON:@"https://xsts.auth.xboxlive.com/xsts/authorize"
                      body:xstsBody headers:@{} completion:^(NSDictionary *xsts, NSInteger xstsStatus, NSString *xstsError) {
            NSString *xstsToken = NCLRString(xsts[@"Token"]);
            if (xstsError || xstsToken.length == 0) {
                NSString *message = xstsError ?: NCLRString(xsts[@"Message"]) ?:
                    NCLRL(@"XSTS 认证失败（账号可能没有 Minecraft: Java Edition）");
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, message); });
                return;
            }
            NSDictionary *mcBody = @{
                @"identityToken" : [NSString stringWithFormat:@"XBL3.0 x=%@;%@", uhs, xstsToken],
            };
            [weakSelf reportProgress:0.85 status:NCLRL(@"正在登录 Minecraft…")];
            [weakSelf postJSON:@"https://api.minecraftservices.com/authentication/login_with_xbox"
                          body:mcBody headers:@{} completion:^(NSDictionary *mc, NSInteger mcStatus, NSString *mcError) {
                NSString *mcToken = NCLRString(mc[@"access_token"]);
                if (mcError || mcToken.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(nil, nil, mcError ?: NCLRL(@"无法换取 Minecraft token"));
                    });
                    return;
                }
                [weakSelf fetchProfileWithToken:mcToken completion:completion];
            }];
        }];
    }];
}

- (void)refreshAppearance:(void (^)(NSDictionary *))completion {
    NSString *uuid = self.uuid;
    NSString *token = self.token;
    if (!uuid.length || !token.length || NCLRTokenExpired(token)) return;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile"]];
    request.timeoutInterval = 10.0;
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id profile = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.uuid isEqualToString:uuid] || ![self.token isEqualToString:token]) return;
            if (![profile isKindOfClass:NSDictionary.class] || ![profile[@"id"] isEqualToString:uuid]) return;
            NCLRSaveAppearance(profile);
            completion(profile);
        });
    }] resume];
}

- (void)uploadSkinData:(NSData *)png
               variant:(NSString *)variant
                 token:(NSString *)token
            completion:(void (^)(NSString *))completion {
    if (png.length == 0) {
        completion(NCLRL(@"皮肤文件为空"));
        return;
    }
    if (token.length == 0 || NCLRTokenExpired(token)) {
        completion(NCLRL(@"请先登录 Microsoft 正版账号"));
        return;
    }
    NSString *boundary = [NSString stringWithFormat:@"NCLR-%@", NSUUID.UUID.UUIDString];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile/skins"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 25.0;
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [request setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary]
   forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = NCLRSkinMultipartBody(boundary, variant ?: @"classic", png);
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSDictionary *json = data.length
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                completion(error.localizedDescription ?: NCLRL(@"无法连接 Minecraft 皮肤服务"));
                return;
            }
            if (status == 200 || status == 204) {
                completion(nil);
                return;
            }
            NSString *message = [json isKindOfClass:NSDictionary.class]
                ? (NCLRString(json[@"errorMessage"]) ?: NCLRString(json[@"path"])) : nil;
            completion(message.length ? message
                : [NSString stringWithFormat:NCLRL(@"同步失败（HTTP %ld）"), (long)status]);
        });
    }] resume];
}

- (void)fetchProfileWithToken:(NSString *)token completion:(NCLRAuthCompletion)completion {
    [self reportProgress:0.95 status:NCLRL(@"正在读取玩家档案…")];
    __weak typeof(self) weakSelf = self;
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile"]];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
   forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            id profile = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *name = [profile isKindOfClass:NSDictionary.class] ? NCLRString(profile[@"name"]) : nil;
            NSString *uuid = [profile isKindOfClass:NSDictionary.class] ? NCLRString(profile[@"id"]) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                NCLRAuth *auth = weakSelf;
                if (error || status != 200 || !NCLRIsValidPlayerName(name) || uuid.length != 32) {
                    [auth.authSafari dismissViewControllerAnimated:YES completion:nil];
                    auth.authSafari = nil;
                    completion(nil, nil, error.localizedDescription ?: NCLRL(@"无法读取 Minecraft 正版玩家资料"));
                    return;
                }
                NSString *canonicalUUID = NCLRCanonicalUUID(uuid);
                NSString *key = canonicalUUID ? NCLRAccountID(@"msa", canonicalUUID) : nil;
                if (!key || !NCLRWriteAccountSecret(key, token)) {
                    [auth.authSafari dismissViewControllerAnimated:YES completion:nil];
                    auth.authSafari = nil;
                    completion(nil, nil, NCLRL(@"无法保存 Microsoft 登录凭据。"));
                    return;
                }
                NSDictionary *account = @{@"key": key, @"type": @"msa", @"uuid": canonicalUUID, @"name": name};
                NCLRSaveAppearance(profile);
                NCLRSetOnlineAccount(key, account);
                [auth loadMicrosoftAccount:account];
                [weakSelf.authSafari dismissViewControllerAnimated:YES completion:nil];
                weakSelf.authSafari = nil;
                [auth reportProgress:1.0 status:NCLRL(@"登录完成")];
                completion(token, name, nil);
            });
        }] resume];
}
@end

#pragma mark - UI helpers

@interface NCLRPageController : UIViewController
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) NSLayoutConstraint *stackLeading;
@property (nonatomic, strong) NSLayoutConstraint *stackTrailing;
@property (nonatomic, copy) void (^onDataChanged)(void);
@property (nonatomic, copy) void (^onOpenAccount)(void);
- (void)setupPage;
- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color;
- (UIView *)card;
- (UIButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary;
- (UILabel *)eyebrow:(NSString *)text;
- (UIView *)headerWithTitle:(NSString *)title
                   subtitle:(NSString *)subtitle
                actionTitle:(NSString *)actionTitle
                     action:(SEL)action;
- (UIView *)rowWithTitle:(NSString *)title detail:(NSString *)detail;
@end

@implementation NCLRPageController
- (void)setupPage {
    self.view.backgroundColor = UIColor.clearColor;
    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = YES;
    self.scroll.showsVerticalScrollIndicator = YES;
    self.scroll.indicatorStyle = UIScrollViewIndicatorStyleDefault;
    // A finger should start scrolling at once and a flick should carry further:
    // fast deceleration and no content-touch delay are what make a list feel
    // light on a phone instead of sticky.
    // Let the scroll claim a drag before a row acts on it. This keeps a
    // finger that starts on a button and then scrolls from opening the row.
    self.scroll.delaysContentTouches = YES;
    self.scroll.canCancelContentTouches = YES;
    self.scroll.decelerationRate = UIScrollViewDecelerationRateFast;
    self.scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:self.scroll];
    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];
    self.stackLeading = [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.leadingAnchor constant:24.0];
    self.stackTrailing = [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.trailingAnchor constant:-24.0];
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        self.stackLeading,
        self.stackTrailing,
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:18.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    CGFloat pad = width < 560.0 ? 14.0 : (width < 760.0 ? 18.0 : 24.0);
    // A readable column instead of one paragraph stretched across an iPad:
    // below 780 points the pages keep their saved insets, above it the column
    // stays centred and stops growing.
    CGFloat column = MIN(MAX(width - pad * 2.0, 0.0), 1120.0);
    CGFloat side = MAX(pad, (width - column) / 2.0);
    self.stackLeading.constant = side;
    self.stackTrailing.constant = -side;
    UIEdgeInsets inset = self.scroll.contentInset;
    CGFloat originalBottomInset = MAX(16.0, self.view.safeAreaInsets.bottom + 12.0);
    inset.bottom = originalBottomInset / 3.0;
    self.scroll.contentInset = inset;
    self.scroll.verticalScrollIndicatorInsets = inset;
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.textColor = color;
    label.font = NCLRPixelFont(size, weight);
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (UILabel *)eyebrow:(NSString *)text {
    UILabel *label = [self label:text size:11.0 weight:UIFontWeightSemibold
                            color:NCLRColor(0.56, 0.60, 0.66, 1.0)];
    label.attributedText = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSKernAttributeName : @0.5
    }];
    return label;
}

- (UIView *)card {
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = NCLRSurface();
    // A modern panel: one rounded corner radius, a hairline border and a soft
    // shadow. No thick frame, no highlight strip.
    card.layer.cornerRadius = 16.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = NCLRBorder().CGColor;
    card.clipsToBounds = YES;
    return card;
}

- (UIButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = NCLRPixelFont(15.0, UIFontWeightSemibold);
    // Long Turkish labels wrap inside the button instead of running past its
    // edge: two lines, word wrapping and hard clipping at the rounded corner.
    button.titleLabel.numberOfLines = 2;
    button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.adjustsFontSizeToFitWidth = NO;
    button.layer.cornerRadius = 12.0;
    button.layer.cornerCurve = kCACornerCurveContinuous;
    button.layer.borderWidth = 1.0;
    button.clipsToBounds = YES;
    button.contentEdgeInsets = UIEdgeInsetsMake(6.0, 12.0, 6.0, 12.0);
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:46.0].active = YES;
    if (primary) {
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.backgroundColor = NCLRAccent();
        button.layer.borderColor = [NCLRAccent() colorWithAlphaComponent:0.9].CGColor;
        [button setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.55] forState:UIControlStateDisabled];
    } else {
        [button setTitleColor:NCLRColor(0.94, 0.94, 0.94, 1.0) forState:UIControlStateNormal];
        button.backgroundColor = NCLRRaisedSurface();
        button.layer.borderColor = NCLRBorder().CGColor;
    }
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIView *)headerWithTitle:(NSString *)title
                   subtitle:(NSString *)subtitle
                actionTitle:(NSString *)actionTitle
                     action:(SEL)action {
    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *titleLabel = [self label:title size:28.0 weight:UIFontWeightBold
                                color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    UILabel *subtitleLabel = [self label:subtitle size:11.0 weight:UIFontWeightRegular
                                   color:NCLRColor(0.62, 0.62, 0.62, 1.0)];
    [header addSubview:titleLabel];
    [header addSubview:subtitleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [titleLabel.topAnchor constraintEqualToAnchor:header.topAnchor],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:4.0],
        [subtitleLabel.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
    ]];
    if (actionTitle.length > 0) {
        UIButton *button = [self button:actionTitle action:action primary:NO];
        [header addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
            [button.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
            [button.widthAnchor constraintGreaterThanOrEqualToConstant:100.0],
        ]];
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:button.leadingAnchor constant:-12.0].active = YES;
    } else {
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:header.trailingAnchor].active = YES;
    }
    return header;
}

- (UIView *)rowWithTitle:(NSString *)title detail:(NSString *)detail {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *titleLabel = [self label:title size:14.0 weight:UIFontWeightSemibold
                                color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
    UILabel *detailLabel = [self label:detail size:11.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.62, 0.62, 0.62, 1.0)];
    [row addSubview:titleLabel];
    [row addSubview:detailLabel];
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:3.0],
        [detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [detailLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    return row;
}
@end

#pragma mark - Pages

// A small, unlit voxel scene. Each face samples the account's original texture.
@interface NCLRPlayerStage : SCNView
- (void)showSkin:(UIImage *)skin cape:(UIImage *)cape slim:(BOOL)slim;
@end

static NSArray<SCNMaterial *> *NCLRPlayerMaterials(UIImage *atlas, NSInteger u, NSInteger v,
                                                     NSInteger w, NSInteger h, NSInteger d,
                                                     CGFloat atlasHeight, UIColor *fallback) {
    CGRect faces[] = {
        CGRectMake(u + d, v + d, w, h), CGRectMake(u + d + w, v + d, d, h),
        CGRectMake(u + 2*d + w, v + d, w, h), CGRectMake(u, v + d, d, h),
        CGRectMake(u + d, v, w, d), CGRectMake(u + d + w, v, w, d),
    };
    NSMutableArray *materials = [NSMutableArray arrayWithCapacity:6];
    for (NSUInteger i = 0; i < 6; i++) {
        SCNMaterial *material = [SCNMaterial material];
        material.lightingModelName = SCNLightingModelConstant;
        material.diffuse.magnificationFilter = SCNFilterModeNearest;
        material.diffuse.minificationFilter = SCNFilterModeNearest;
        material.diffuse.mipFilter = SCNFilterModeNone;
        material.diffuse.contents = fallback;
        CGImageRef image = atlas.CGImage;
        if (image) {
            CGFloat sx = CGImageGetWidth(image) / 64.0;
            CGFloat sy = CGImageGetHeight(image) / atlasHeight;
            CGRect face = faces[i];
            CGRect pixels = CGRectMake(face.origin.x * sx, face.origin.y * sy, face.size.width * sx, face.size.height * sy);
            CGImageRef crop = CGImageCreateWithImageInRect(image, pixels);
            if (crop) {
                material.diffuse.contents = [UIImage imageWithCGImage:crop];
                CGImageRelease(crop);
            }
        }
        [materials addObject:material];
    }
    return materials;
}

@implementation NCLRPlayerStage {
    SCNNode *_model;
    CGFloat _yaw;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame options:nil];
    if (!self) return nil;
    self.scene = [SCNScene scene];
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.antialiasingMode = SCNAntialiasingModeNone;
    self.preferredFramesPerSecond = 30;
    self.accessibilityLabel = NCLRL(@"玩家模型，可拖动旋转");
    self.isAccessibilityElement = YES;
    SCNNode *camera = [SCNNode node];
    camera.camera = [SCNCamera camera];
    camera.camera.usesOrthographicProjection = YES;
    camera.camera.orthographicScale = 21;
    camera.position = SCNVector3Make(0, 6, 50);
    camera.eulerAngles = SCNVector3Make(-0.12, 0, 0);
    [self.scene.rootNode addChildNode:camera];
    self.pointOfView = camera;
    _yaw = -0.55;
    [self addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rotatePlayer:)]];
    [self showSkin:nil cape:nil slim:NO];
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    self.playing = self.window != nil && !UIAccessibilityIsReduceMotionEnabled();
}

- (void)rotatePlayer:(UIPanGestureRecognizer *)gesture {
    _yaw += [gesture translationInView:self].x * 0.018;
    _model.eulerAngles = SCNVector3Make(0, _yaw, 0);
    [gesture setTranslation:CGPointZero inView:self];
}

- (SCNNode *)boxWithAtlas:(UIImage *)atlas uv:(CGPoint)uv size:(SCNVector3)size
                 position:(SCNVector3)position atlasHeight:(CGFloat)atlasHeight color:(UIColor *)color {
    SCNBox *box = [SCNBox boxWithWidth:size.x height:size.y length:size.z chamferRadius:0];
    box.materials = NCLRPlayerMaterials(atlas, uv.x, uv.y, size.x, size.y, size.z, atlasHeight, color);
    SCNNode *part = [SCNNode nodeWithGeometry:box];
    part.position = position;
    [_model addChildNode:part];
    return part;
}

- (void)showSkin:(UIImage *)skin cape:(UIImage *)cape slim:(BOOL)slim {
    [_model removeFromParentNode];
    _model = [SCNNode node];
    [self.scene.rootNode addChildNode:_model];
    _model.eulerAngles = SCNVector3Make(0, _yaw, 0);
    BOOL legacy = skin && CGImageGetWidth(skin.CGImage) == 2 * CGImageGetHeight(skin.CGImage);
    CGFloat height = legacy ? 32 : 64;
    CGFloat arm = slim ? 3 : 4;
    UIColor *face = [UIColor colorWithRed:0.80 green:0.58 blue:0.44 alpha:1];
    UIColor *shirt = NCLRAccent();
    UIColor *trousers = [UIColor colorWithRed:0.19 green:0.28 blue:0.40 alpha:1];
    [self boxWithAtlas:skin uv:CGPointMake(0,0) size:SCNVector3Make(8,8,8)
              position:SCNVector3Make(0,12,0) atlasHeight:height color:face];
    [self boxWithAtlas:skin uv:CGPointMake(16,16) size:SCNVector3Make(8,12,4)
              position:SCNVector3Make(0,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:CGPointMake(40,16) size:SCNVector3Make(arm,12,4)
              position:SCNVector3Make(-4-arm/2,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:legacy ? CGPointMake(40,16) : CGPointMake(32,48) size:SCNVector3Make(arm,12,4)
              position:SCNVector3Make(4+arm/2,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:CGPointMake(0,16) size:SCNVector3Make(4,12,4)
              position:SCNVector3Make(-2,-10,0) atlasHeight:height color:trousers];
    [self boxWithAtlas:skin uv:legacy ? CGPointMake(0,16) : CGPointMake(16,48) size:SCNVector3Make(4,12,4)
              position:SCNVector3Make(2,-10,0) atlasHeight:height color:trousers];
    if (skin) {
        SCNNode *hat = [self boxWithAtlas:skin uv:CGPointMake(32,0) size:SCNVector3Make(8,8,8)
              position:SCNVector3Make(0,12,0) atlasHeight:height color:UIColor.clearColor];
        hat.scale = SCNVector3Make(1.10,1.10,1.10);
    }
    if (cape) {
        SCNNode *cloth = [self boxWithAtlas:cape uv:CGPointZero size:SCNVector3Make(10,16,1)
              position:SCNVector3Make(0,-0.4,-3.0) atlasHeight:32 color:NCLRAccent()];
        cloth.eulerAngles = SCNVector3Make(0.14,0,0);
    }
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        SCNAction *up = [SCNAction moveByX:0 y:0.45 z:0 duration:1.6];
        up.timingMode = SCNActionTimingModeEaseInEaseOut;
        [_model runAction:[SCNAction repeatActionForever:[SCNAction sequence:@[up, up.reversedAction]]]];
    }
}
@end

static char NCLRUpdateURLKey;

// Declared before the lobby: the home page opens these from its quick actions,
// and a class message needs the interface, not just a forward declaration.
@interface NCLRDownloadQueueController : NCLRPageController
@property (nonatomic, strong) UIStackView *rows;
- (void)reloadRows;
- (void)clearFinishedTapped;
- (void)closeTapped;
@end

@interface NCLRSystemMonitorController : NCLRPageController
- (void)refresh;
- (void)closeTapped;
@end

@interface NCLRControlProfilesController : NCLRPageController
@property (nonatomic, strong) UIStackView *rows;
- (void)reloadRows;
- (void)createTapped;
- (void)profileActionTapped:(UIButton *)sender;
- (void)closeTapped;
@end

@interface NCLRHomeController : NCLRPageController
@property (nonatomic, strong) UILabel *prepareStatusLabel;
@property (nonatomic, strong) UIButton *launchButton;
@property (nonatomic, strong) UIButton *cancelLaunchDownload;
@property (nonatomic, strong) UIProgressView *launchProgress;
@property (nonatomic) BOOL checkingAccount;
@property (nonatomic, copy) NSString *validatedCommunityToken;
@property (nonatomic, strong) NSDate *communityValidationTime;
@property (nonatomic, strong) UIView *updateBanner;
@property (nonatomic, strong) UILabel *updateLabel;
- (void)checkForUpdates;
- (BOOL)isNewerVersion:(NSString *)remote than:(NSString *)local;
- (void)openUpdateTapped;
- (void)repairFilesTapped;
- (NSString *)resourceTreePath;
- (void)scanResourcesDeep:(BOOL)deep;
- (void)confirmRebuildResources;
- (void)rebuildResourcesAtPath:(NSString *)root;
- (void)showMaintenanceReport:(NSString *)title message:(NSString *)message;
- (void)openDownloadQueue;
- (void)openSystemMonitor;
- (void)openControlProfiles;
@end

@implementation NCLRHomeController
- (void)loadStage:(NCLRPlayerStage *)stage appearance:(NSDictionary *)profile {
    NSDictionary *skin = NCLRActiveTexture(profile, @"skins");
    NSDictionary *cape = NCLRActiveTexture(profile, @"capes");
    BOOL slim = [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
    __block UIImage *skinImage = nil;
    __block UIImage *capeImage = nil;
    dispatch_group_t textures = dispatch_group_create();
    dispatch_group_enter(textures);
    NCLRFetchTexture(skin, ^(UIImage *image) { skinImage = image; dispatch_group_leave(textures); });
    dispatch_group_enter(textures);
    NCLRFetchTexture(cape, ^(UIImage *image) { capeImage = image; dispatch_group_leave(textures); });
    dispatch_group_notify(textures, dispatch_get_main_queue(), ^{
        if (![NCLRAuth.shared.uuid isEqualToString:profile[@"id"]]) return;
        NSString *uuid = profile[@"id"];
        NSString *skinPath = NCLRTextureCache(uuid, @"skin.png");
        NSString *capePath = NCLRTextureCache(uuid, @"cape.png");
        if (skinPath && skinImage) [UIImagePNGRepresentation(skinImage) writeToFile:skinPath atomically:YES];
        if (capePath && capeImage) [UIImagePNGRepresentation(capeImage) writeToFile:capePath atomically:YES];
        if (capePath && !cape) [NSFileManager.defaultManager removeItemAtPath:capePath error:nil];
        [stage showSkin:skinImage cape:capeImage slim:slim];
    });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];

    // Update banner (hidden until a newer GitHub release is found).
    UIView *banner = [self card];
    banner.hidden = YES;
    UILabel *ul = [self label:@"Update available" size:13 weight:UIFontWeightSemibold color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
    UILabel *ud = [self label:@"" size:11 weight:UIFontWeightRegular color:[UIColor colorWithWhite:0.75 alpha:1]];
    ud.numberOfLines = 0;
    UIButton *ub = [self button:@"Open release" action:@selector(openUpdateTapped) primary:YES];
    UIStackView *us = [[UIStackView alloc] initWithArrangedSubviews:@[ul, ud, ub]];
    us.axis = UILayoutConstraintAxisVertical;
    us.spacing = 6;
    us.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:us];
    [NSLayoutConstraint activateConstraints:@[
        [us.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16],
        [us.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-16],
        [us.topAnchor constraintEqualToAnchor:banner.topAnchor constant:12],
        [us.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-12],
    ]];
    self.updateBanner = banner;
    self.updateLabel = ud;
    [self.stack insertArrangedSubview:banner atIndex:0];
    [self checkForUpdates];

    NCLRStore *store = NCLRStore.shared;
    NCLRVersion *selected = store.selected;

    UIView *hero = [self card];
    hero.backgroundColor = NCLRSunkenSurface();
    UILabel *heroEyebrow = [self eyebrow:NCLRL(@"Ktan Launcher · 游戏大厅")];
    heroEyebrow.textColor = NCLRAccent();
    NSString *heroTitleText = selected.name ?: @"Minecraft 26.3";
    UILabel *heroTitle = [self label:heroTitleText
                                size:26.0 weight:UIFontWeightBold
                               color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    heroTitle.numberOfLines = 2;
    heroTitle.minimumScaleFactor = 0.8;
    heroTitle.adjustsFontSizeToFitWidth = YES;
    NSString *gameText = selected.gameVersion ?: @"26.3";
    NSString *loaderText = selected.loader ?: @"Vanilla";
    NSString *stateText = selected.installed ? NCLRL(@"已安装") : NCLRL(@"配置文件");
    UILabel *heroDetail = [self label:[NSString stringWithFormat:@"%@ · %@ · %@",
        gameText, loaderText, stateText]
                                  size:11.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.64, 0.64, 0.64, 1.0)];
    UIButton *launch = [self button:NCLRL(@"启动游戏") action:@selector(launchTapped) primary:YES];
    launch.titleLabel.font = NCLRPixelFont(17.0, UIFontWeightBold);
    [launch.heightAnchor constraintEqualToConstant:50.0].active = YES;
    self.launchButton = launch;
    self.launchProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.launchProgress.progressTintColor = NCLRAccent();
    self.launchProgress.trackTintColor = NCLRRaisedSurface();
    self.cancelLaunchDownload = [self button:NCLRL(@"取消下载") action:@selector(cancelLaunchPreparation) primary:NO];
    UILabel *hint = [self label:NCLRResourcePreparer.shared.lastLine ?: @""
                           size:12.0 weight:UIFontWeightMedium
                          color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
    hint.numberOfLines = 0;
    self.prepareStatusLabel = hint;
    hint.hidden = hint.text.length == 0;
    UIStackView *heroStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[heroEyebrow, heroTitle, heroDetail, launch, self.launchProgress, hint, self.cancelLaunchDownload]];
    heroStack.axis = UILayoutConstraintAxisVertical;
    heroStack.spacing = 10.0;
    heroStack.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *stagePanel = [UIView new];
    stagePanel.translatesAutoresizingMaskIntoConstraints = NO;
    stagePanel.backgroundColor = NCLRCanvas();
    stagePanel.layer.cornerRadius = 16;
    stagePanel.clipsToBounds = YES;
    UIImage *brandMark = [UIImage imageNamed:@"BrandIcon"];
    UIImageView *orbit = [[UIImageView alloc] initWithImage:brandMark];
    orbit.translatesAutoresizingMaskIntoConstraints = NO;
    orbit.contentMode = UIViewContentModeScaleAspectFit;
    // The uploaded mark sits behind the player like a watermark: the stage is
    // about the skin, the brand is only the glow around it.
    orbit.alpha = brandMark ? (NCLRDarkMode ? 0.22 : 0.14) : 1.0;
    if (brandMark == nil) {
        UIImageSymbolConfiguration *symbolStyle =
            [UIImageSymbolConfiguration configurationWithPointSize:108
                                                             weight:UIImageSymbolWeightUltraLight];
        orbit.image = [UIImage systemImageNamed:@"circle.dotted" withConfiguration:symbolStyle];
        orbit.tintColor = NCLRAccentGlow();
    }
    [stagePanel addSubview:orbit];
    NCLRPlayerStage *stage = [[NCLRPlayerStage alloc] initWithFrame:CGRectZero];
    stage.translatesAutoresizingMaskIntoConstraints = NO;
    [stagePanel addSubview:stage];
    NCLRAuth *auth = NCLRAuth.shared;
    NSDictionary *account = auth.selectedAccount;
    UILabel *player = [self label:account[@"name"] ?: NCLRL(@"访客") size:13 weight:UIFontWeightSemibold
                             color:NCLRColor(0.94,0.94,0.94,1)];
    player.textAlignment = NSTextAlignmentCenter;
    [stagePanel addSubview:player];
    [hero addSubview:stagePanel];
    [hero addSubview:heroStack];
    [NSLayoutConstraint activateConstraints:@[
        [heroStack.leadingAnchor constraintEqualToAnchor:hero.leadingAnchor constant:20],
        [heroStack.centerYAnchor constraintEqualToAnchor:hero.centerYAnchor],
        [heroStack.topAnchor constraintGreaterThanOrEqualToAnchor:hero.topAnchor constant:18],
        [heroStack.bottomAnchor constraintLessThanOrEqualToAnchor:hero.bottomAnchor constant:-18],
        [stagePanel.leadingAnchor constraintEqualToAnchor:heroStack.trailingAnchor constant:14],
        [stagePanel.trailingAnchor constraintEqualToAnchor:hero.trailingAnchor constant:-12],
        [stagePanel.topAnchor constraintEqualToAnchor:hero.topAnchor constant:12],
        [stagePanel.bottomAnchor constraintEqualToAnchor:hero.bottomAnchor constant:-12],
        [stagePanel.widthAnchor constraintEqualToAnchor:hero.widthAnchor multiplier:0.37],
        [stagePanel.widthAnchor constraintGreaterThanOrEqualToConstant:150],
        [stagePanel.heightAnchor constraintGreaterThanOrEqualToConstant:196],
        [orbit.centerXAnchor constraintEqualToAnchor:stagePanel.centerXAnchor],
        [orbit.centerYAnchor constraintEqualToAnchor:stagePanel.centerYAnchor constant:-6],
        [orbit.widthAnchor constraintEqualToAnchor:stagePanel.widthAnchor multiplier:0.76],
        [orbit.heightAnchor constraintEqualToAnchor:orbit.widthAnchor],
        [stage.leadingAnchor constraintEqualToAnchor:stagePanel.leadingAnchor],
        [stage.trailingAnchor constraintEqualToAnchor:stagePanel.trailingAnchor],
        [stage.topAnchor constraintEqualToAnchor:stagePanel.topAnchor],
        [stage.bottomAnchor constraintEqualToAnchor:player.topAnchor],
        [player.leadingAnchor constraintEqualToAnchor:stagePanel.leadingAnchor constant:8],
        [player.trailingAnchor constraintEqualToAnchor:stagePanel.trailingAnchor constant:-8],
        [player.bottomAnchor constraintEqualToAnchor:stagePanel.bottomAnchor constant:-10],
    ]];
    if ([account[@"type"] isEqual:@"msa"]) {
        NSDictionary *cached = NCLRReadAppearance(account[@"uuid"]);
        if (cached) [self loadStage:stage appearance:cached];
        __weak typeof(self) weakSelf = self;
        __weak NCLRPlayerStage *weakStage = stage;
        [auth refreshAppearance:^(NSDictionary *appearance) {
            if (![appearance isEqualToDictionary:cached] && weakStage) {
                [weakSelf loadStage:weakStage appearance:appearance];
            }
        }];
    } else if ([account[@"type"] isEqual:@"offline"]) {
        NSString *skinPath = NCLROfflineSkinPath(account);
        NSString *capePath = NCLRString(account[@"cape"]);
        UIImage *skin = skinPath.length ? [UIImage imageWithContentsOfFile:skinPath] : nil;
        UIImage *cape = capePath.length ? [UIImage imageWithContentsOfFile:capePath] : nil;
        BOOL slim = [NCLRString(account[@"skin"]) length] && [account[@"slim"] boolValue];
        [stage showSkin:skin cape:cape slim:slim];
    }
    [self.stack addArrangedSubview:hero];

    // The dashboard replaces a single maintenance button with the tools a
    // broken install actually needs, each one tap from the lobby.
    UIView *quickCard = [self card];
    UILabel *quickEyebrow = [self eyebrow:NCLRL(@"快捷操作")];
    UIStackView *quickRowOne = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self button:NCLRL(@"扫描与修复") action:@selector(repairFilesTapped) primary:NO],
        [self button:NCLRL(@"下载队列") action:@selector(openDownloadQueue) primary:NO],
    ]];
    quickRowOne.axis = UILayoutConstraintAxisHorizontal;
    quickRowOne.spacing = 10.0;
    quickRowOne.distribution = UIStackViewDistributionFillEqually;
    UIStackView *quickRowTwo = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self button:NCLRL(@"系统状态") action:@selector(openSystemMonitor) primary:NO],
        [self button:NCLRL(@"布局配置") action:@selector(openControlProfiles) primary:NO],
    ]];
    quickRowTwo.axis = UILayoutConstraintAxisHorizontal;
    quickRowTwo.spacing = 10.0;
    quickRowTwo.distribution = UIStackViewDistributionFillEqually;
    UIStackView *quickBody = [[UIStackView alloc] initWithArrangedSubviews:@[
        quickEyebrow, quickRowOne, quickRowTwo
    ]];
    quickBody.axis = UILayoutConstraintAxisVertical;
    quickBody.spacing = 10.0;
    quickBody.translatesAutoresizingMaskIntoConstraints = NO;
    [quickCard addSubview:quickBody];
    [NSLayoutConstraint activateConstraints:@[
        [quickBody.leadingAnchor constraintEqualToAnchor:quickCard.leadingAnchor constant:14.0],
        [quickBody.trailingAnchor constraintEqualToAnchor:quickCard.trailingAnchor constant:-14.0],
        [quickBody.topAnchor constraintEqualToAnchor:quickCard.topAnchor constant:12.0],
        [quickBody.bottomAnchor constraintEqualToAnchor:quickCard.bottomAnchor constant:-12.0],
    ]];
    [self.stack addArrangedSubview:quickCard];

    UIStackView *stats = [[UIStackView alloc] init];
    stats.axis = UILayoutConstraintAxisHorizontal;
    stats.spacing = 10.0;
    stats.distribution = UIStackViewDistributionFillEqually;
    NSArray *statTitles = @[NCLRL(@"版本"), NCLRL(@"模组"), NCLRL(@"账号")];
    NSString *accountText = NCLRAuth.shared.selectedAccount[@"name"] ?: NCLRL(@"未登录");
    NSArray *statValues = @[
        [NSString stringWithFormat:@"%lu", (unsigned long)store.versions.count],
        [NSString stringWithFormat:@"%lu", (unsigned long)store.mods.count],
        accountText,
    ];
    for (NSInteger i = 0; i < statTitles.count; i++) {
        UIView *card = [self card];
        UILabel *title = [self eyebrow:statTitles[i]];
        UILabel *value = [self label:statValues[i] size:20.0 weight:UIFontWeightBold
                               color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, value]];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 5.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
            [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
            [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
            [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
        ]];
        [stats addArrangedSubview:card];
    }
    [self.stack addArrangedSubview:stats];

    [self.stack addArrangedSubview:[self eyebrow:NCLRL(@"版本库")]];
    for (NCLRVersion *version in store.versions) {
        UIView *card = [self card];
        UIView *row = [self rowWithTitle:version.name
                                 detail:[NSString stringWithFormat:@"%@ · %@",
                                    version.gameVersion, version.loader]];
        NSString *badgeTitle = [version.identifier isEqualToString:store.selectedVersion]
            ? NCLRL(@"当前") : (version.installed ? NCLRL(@"已安装") : NCLRL(@"配置"));
        UIColor *badgeColor = [version.identifier isEqualToString:store.selectedVersion]
            ? NCLRColor(0.95, 0.95, 0.95, 1.0)
            : NCLRColor(0.58, 0.58, 0.58, 1.0);
        UILabel *badge = [self label:badgeTitle
                                size:10.0 weight:UIFontWeightSemibold
                               color:badgeColor];
        [card addSubview:row];
        [card addSubview:badge];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [row.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
            [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
            [row.trailingAnchor constraintLessThanOrEqualToAnchor:badge.leadingAnchor constant:-12.0],
            [badge.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [badge.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        ]];
        [self.stack addArrangedSubview:card];
    }

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(prepareProgress:) name:NCLRPrepareProgressNotification object:nil];
    [center addObserver:self selector:@selector(prepareFinished:) name:NCLRPrepareFinishedNotification object:nil];
    [self updateLaunchControlsAnimated:NO];

    // Brand row above everything: the mark, the product name and the build the
    // reports refer to, so a screenshot names the installed build.
    UIImage *brandImage = [UIImage imageNamed:@"BrandIcon"];
    UIImageView *brandIcon = [[UIImageView alloc] initWithImage:brandImage];
    brandIcon.contentMode = UIViewContentModeScaleAspectFit;
    [brandIcon.widthAnchor constraintEqualToConstant:34.0].active = YES;
    [brandIcon.heightAnchor constraintEqualToConstant:34.0].active = YES;
    brandIcon.isAccessibilityElement = NO;
    UILabel *brandName = [self label:@"Ktan Launcher" size:15.0 weight:UIFontWeightBold
                               color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
    NSString *buildVersion = [NSBundle.mainBundle.infoDictionary[@"NCLRVersionName"] description]
        ?: [NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] description] ?: @"1.9.0";
    UILabel *brandDetail = [self label:[NSString stringWithFormat:NCLRL(@"v%@ · Minecraft Java"), buildVersion]
                                  size:10.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UIStackView *brandLabels = [[UIStackView alloc] initWithArrangedSubviews:@[brandName, brandDetail]];
    brandLabels.axis = UILayoutConstraintAxisVertical;
    brandLabels.spacing = 1.0;
    UIStackView *brandRow = [[UIStackView alloc] initWithArrangedSubviews:@[brandIcon, brandLabels]];
    brandRow.axis = UILayoutConstraintAxisHorizontal;
    brandRow.spacing = 10.0;
    brandRow.alignment = UIStackViewAlignmentCenter;
    [self.stack insertArrangedSubview:brandRow atIndex:0];
}

- (void)openDownloadQueue {
    NCLRDownloadQueueController *queue = [NCLRDownloadQueueController new];
    queue.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:queue animated:YES completion:nil];
}

- (void)openSystemMonitor {
    NCLRSystemMonitorController *monitor = [NCLRSystemMonitorController new];
    monitor.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:monitor animated:YES completion:nil];
}

- (void)openControlProfiles {
    NCLRControlProfilesController *profiles = [NCLRControlProfilesController new];
    profiles.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:profiles animated:YES completion:nil];
}

- (void)updateLaunchControlsAnimated:(BOOL)animated {
    NCLRResourcePreparer *preparer = NCLRResourcePreparer.shared;
    BOOL preparing = preparer.preparing;
    NSString *title = self.checkingAccount ? NCLRL(@"正在验证账号…") : NCLRL(@"启动游戏");
    if (preparing) {
        title = preparer.cancelRequested ? NCLRL(@"正在取消…")
            : preparer.cancellable ? NCLRL(@"正在下载游戏资源…") : NCLRL(@"正在组装游戏资源…");
    }
    [self.launchButton setTitle:title forState:UIControlStateNormal];
    self.launchButton.enabled = !preparing && !self.checkingAccount;
    BOOL showProgress = preparing && !preparer.cancelRequested;
    BOOL showCancel = showProgress && preparer.cancellable;
    BOOL changed = (self.launchProgress.hidden == showProgress ||
                    self.cancelLaunchDownload.hidden == showCancel ||
                    self.prepareStatusLabel.hidden == (self.prepareStatusLabel.text.length > 0));
    void (^layout)(void) = ^{
        self.launchProgress.hidden = !showProgress;
        self.cancelLaunchDownload.hidden = !showCancel;
        self.prepareStatusLabel.hidden = self.prepareStatusLabel.text.length == 0;
        [self.view layoutIfNeeded];
    };
    if (changed && animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:layout completion:nil];
    } else if (changed) {
        layout();
    }
    [self.launchProgress setProgress:preparer.progressValue
                           animated:animated && !UIAccessibilityIsReduceMotionEnabled()];
}

- (void)cancelLaunchPreparation {
    [NCLRResourcePreparer.shared cancel];
    self.prepareStatusLabel.text = NCLRL(@"正在取消，已下载的资源会保留");
    [self updateLaunchControlsAnimated:YES];
}

- (void)showAccountRequired:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"检查账号") message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"前往账号") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) { if (self.onOpenAccount) self.onOpenAccount(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showLaunchError:(NSString *)message {
    self.prepareStatusLabel.text = message;
    [self updateLaunchControlsAnimated:YES];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"无法启动游戏") message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)writePerformanceOptions {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"options.txt"];
    NSMutableArray<NSString *> *lines = [[[NSString stringWithContentsOfFile:path
                                                                  encoding:NSUTF8StringEncoding
                                                                     error:nil]
        componentsSeparatedByString:@"\n"] mutableCopy] ?: [NSMutableArray array];
    NSDictionary<NSString *, NSString *> *wanted = @{
        @"maxFps" : @"120",
        @"batteryMode" : @"false",
        @"enableVsync" : @"true",
    };
    for (NSString *key in wanted) {
        NSString *prefix = [key stringByAppendingString:@":"];
        NSInteger found = -1;
        for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
            if ([lines[i] hasPrefix:prefix]) {
                found = i;
                break;
            }
        }
        NSString *line = [prefix stringByAppendingString:wanted[key]];
        if (found >= 0) {
            lines[found] = line;
        } else {
            [lines addObject:line];
        }
    }
    [[lines componentsJoinedByString:@"\n"] writeToFile:path atomically:YES
                                                encoding:NSUTF8StringEncoding error:nil];
}

- (void)launchTapped {
    if (NCLRResourcePreparer.shared.preparing || self.checkingAccount) return;
    NCLRAuth *auth = NCLRAuth.shared;
    NSDictionary *account = auth.selectedAccount;
    NSString *type = account[@"type"];
    BOOL microsoft = [type isEqual:@"msa"];
    if (!account) {
        [self showAccountRequired:NCLRL(@"请先添加并选择一个游戏账号。")];
        return;
    }
    if (!microsoft && !auth.canUseAlternativeAccounts) {
        [self showAccountRequired:NCLRMicrosoftRequiredMessage()];
        return;
    }
    NSDictionary *offlineProfile = [type isEqual:@"offline"] ? account : nil;
    NSString *token = offlineProfile ? nil : NCLRReadAccountSecret(account[@"key"]);
    if (!offlineProfile && (!token.length || NCLRTokenExpired(token))) {
        [self showAccountRequired:NCLRL(@"当前账号的登录已过期，请重新登录。")];
        return;
    }

    NSString *resources = NCLRPreparedResourcesDirectory();
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray<NSString *> *required = @[@"horizon-resources.json", @"assets/minecraft/sounds.json", @"assets/minecraft/sounds"];
    for (NSString *relative in required) {
        if (![files fileExistsAtPath:[resources stringByAppendingPathComponent:relative]]) {
            [self prepareResources];
            return;
        }
    }

    if ([type isEqual:@"yggdrasil"] &&
        (![self.validatedCommunityToken isEqual:token] || -self.communityValidationTime.timeIntervalSinceNow > 30)) {
        self.checkingAccount = YES;
        [self updateLaunchControlsAnimated:YES];
        NCLRCommunityRequest(account[@"api"], @"validate", @{@"accessToken": token},
            ^(NSInteger status, NSDictionary *response) {
            self.checkingAccount = NO;
            [self updateLaunchControlsAnimated:YES];
            if (!self.viewIfLoaded.window || ![auth.selectedAccount[@"key"] isEqual:account[@"key"]] ||
                ![NCLRReadAccountSecret(account[@"key"]) isEqual:token]) return;
            if (status == 401 || status == 403) {
                NCLRWriteAccountSecret(account[@"key"], nil);
                [self showAccountRequired:NCLRL(@"第三方登录已失效，请重新登录。")];
            } else if (status != 204) {
                [self showLaunchError:NCLRL(@"无法验证第三方会话，请检查网络或稍后重试。")];
            } else {
                self.validatedCommunityToken = token;
                self.communityValidationTime = NSDate.date;
                [self launchTapped];
            }
        });
        return;
    }

    NSString *touchController = NCLRActiveTouchController();
    NSError *touchError = nil;
    BOOL touchReady = YES;
    if ([touchController isEqualToString:@"touchpad"]) {
        touchReady = [NCLRReadTouchpadProfile() prepareForGameWithError:&touchError];
    } else {
        touchReady = [NCLRKeymap.shared saveWithError:&touchError];
    }
    if (!touchReady) {
        [self showLaunchError:touchError.localizedDescription ?: NCLRL(@"无法保存触控布局。")];
        return;
    }
    [self writePerformanceOptions];
    NSString *game = NCLRDocuments();
    NCLRCreateDirectory(game);
    // The engine reads the wasm memory limit from horizon-mods.txt when it loads mods.
    NCLRWriteWasmMemoryCap(NCLRWasmMemoryMib());
    NSString *sessionPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"nclr-session.json"];
    setenv("HORIZON_HOME", game.UTF8String, 1);
    setenv("HORIZON_IOS_TOUCH_CONTROLLER", touchController.UTF8String, 1);
    unsetenv("HORIZON_OFFLINE_SKIN");
    unsetenv("HORIZON_OFFLINE_CAPE");
    unsetenv("HORIZON_OFFLINE_SKIN_MODEL");
    if (offlineProfile) {
        // No Microsoft session: the engine runs the profile offline and the
        // skin and cape come straight from the account folder.
        unsetenv("HORIZON_SESSION_FILE");
        [files removeItemAtPath:sessionPath error:nil];
        setenv("HORIZON_PLAYER_NAME", [(NSString *)offlineProfile[@"name"] UTF8String], 1);
        NSString *skinPath = NCLROfflineSkinPath(offlineProfile);
        if (skinPath.length > 0 && [files fileExistsAtPath:skinPath]) {
            setenv("HORIZON_OFFLINE_SKIN", skinPath.UTF8String, 1);
            setenv("HORIZON_OFFLINE_SKIN_MODEL",
                   [NCLRString(offlineProfile[@"skin"]) length] && [offlineProfile[@"slim"] boolValue] ? "slim" : "classic", 1);
        }
        NSString *capePath = NCLRString(offlineProfile[@"cape"]);
        if (capePath.length > 0 && [files fileExistsAtPath:capePath]) {
            setenv("HORIZON_OFFLINE_CAPE", capePath.UTF8String, 1);
        }
    } else {
        NSMutableDictionary *session = [@{
            @"name": account[@"name"], @"uuid": account[@"uuid"], @"access_token": token, @"user_type": type
        } mutableCopy];
        if (!microsoft) session[@"yggdrasil_api"] = account[@"api"];
        NSData *sessionData = [NSJSONSerialization dataWithJSONObject:session options:0 error:nil];
        if (![sessionData writeToFile:sessionPath options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil] ||
            ![files setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:sessionPath error:nil]) {
            [files removeItemAtPath:sessionPath error:nil];
            [self showLaunchError:NCLRL(@"无法建立游戏会话，请检查设备可用空间。")];
            return;
        }
        setenv("HORIZON_SESSION_FILE", sessionPath.UTF8String, 1);
        unsetenv("HORIZON_PLAYER_NAME");
        NSDictionary *appearance = microsoft ? NCLRReadAppearance(account[@"uuid"]) : nil;
        NSString *skinPath = microsoft ? NCLRTextureCache(account[@"uuid"], @"skin.png") : nil;
        NSString *capePath = microsoft ? NCLRTextureCache(account[@"uuid"], @"cape.png") : nil;
        NSDictionary *skin = NCLRActiveTexture(appearance, @"skins");
        if (skin && skinPath && [files fileExistsAtPath:skinPath]) {
            setenv("HORIZON_OFFLINE_SKIN", skinPath.UTF8String, 1);
            BOOL slim = [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
            setenv("HORIZON_OFFLINE_SKIN_MODEL", slim ? "slim" : "classic", 1);
        }
        if (NCLRActiveTexture(appearance, @"capes") && capePath && [files fileExistsAtPath:capePath]) {
            setenv("HORIZON_OFFLINE_CAPE", capePath.UTF8String, 1);
        }
    }
    NSInteger screenLimit = self.view.window.screen.maximumFramesPerSecond;
    BOOL highRefresh = screenLimit >= 120 && !NSProcessInfo.processInfo.isLowPowerModeEnabled;
    setenv("HORIZON_IOS_FPS", highRefresh ? "120" : "60", 1);
    unsetenv("HORIZON_NO_AUDIO");
    NCLRGameAudioActive = YES;
    NCLRConfigureAudioSessionForMixing();
    setenv("HORIZON_NO_DISCORD", "1", 1);
    // This call starts winit only now. The patched winit attaches to the
    // already-running UIApplication and drives its loop without a second
    // UIApplicationMain.
    UIWindow *launcherWindow = self.view.window;
    launcherWindow.userInteractionEnabled = NO;
    [launcherWindow resignKeyWindow];
    launcherWindow.hidden = YES;
    NCLRLog(@"launch: engine start (resources %@, refresh %ld, hdr %d)",
            resources.lastPathComponent, (long)screenLimit, (int)NCLRDisplayOffersHDR());
    // The system kills a process for its resident footprint, and a host app such
    // as LiveContainer shares that budget. Hand back everything the launcher no
    // longer needs before the engine asks for its own.
    [[NSURLCache sharedURLCache] removeAllCachedResponses];
    malloc_zone_pressure_relief(NULL, 0);
    NCLRDisplayCadence *cadence = [NCLRDisplayCadence new];
    CADisplayLink *display = [CADisplayLink displayLinkWithTarget:cadence selector:@selector(displayTick:)];
    display.preferredFrameRateRange = highRefresh ? CAFrameRateRangeMake(80, 120, 120)
                                                 : CAFrameRateRangeMake(30, 60, 60);
    [display addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    NCLRInputPreferences *input = NCLRInputPreferences.shared;
    if (input.gyroEnabled) {
        [NCLRGyro.shared startWithScene:launcherWindow.windowScene
                            sensitivity:input.gyroSensitivity
                                invertX:input.gyroInvertX
                                invertY:input.gyroInvertY];
    }
    // The engine reports load failures on stderr; on a phone that goes to the
    // system log, which the person cannot read. Keep a copy beside the game
    // files so a failing world can be diagnosed from the device.
    NSString *engineLog = [NCLRDocuments() stringByAppendingPathComponent:@"engine.log"];
    int logHandle = open(engineLog.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (logHandle >= 0) {
        dup2(logHandle, STDOUT_FILENO);
        dup2(logHandle, STDERR_FILENO);
        close(logHandle);
        fprintf(stderr, "NCLR engine start %s\n", NSDate.date.description.UTF8String);
        fflush(stderr);
    }
    NCLRHardwareGameActive = YES;
    [[NCLRHardwareInput shared] start];
    // The engine picks HDR10 whenever the surface's colorspaces list it, and an
    // SDR panel can still list it; on those screens the HDR10 frame presented
    // black. "off" matches no HDR output name, so the renderer stays SDR.
    BOOL displayHDR = NCLRDisplayOffersHDR();
    if (displayHDR) {
        unsetenv("HORIZON_HDR_OUTPUT");
    } else {
        setenv("HORIZON_HDR_OUTPUT", "off", 1);
    }
    NCLRLog(@"engine start: resources=%@ display_hdr=%d refresh=%ld",
            resources.lastPathComponent, displayHDR, (long)screenLimit);
    NCLRLog(@"launch: calling horizon_ios_run on %@ thread",
            NSThread.isMainThread ? @"the main" : @"a background");
    NCLRStartStallWatchdog();
    NCLREngineRunActive = 1;
    int result = NCLRRunHorizonOnAdequateStack(resources.UTF8String, game.UTF8String);
    NCLREngineRunActive = 0;
    unsetenv("HORIZON_IOS_TOUCH_CONTROLLER");
    NCLRLog(@"engine returned %d", result);
    NCLRHardwareGameActive = NO;
    [[NCLRHardwareInput shared] refreshPointerLock];
    [NCLRGyro.shared stop];
    [display invalidate];
    unsetenv("HORIZON_SESSION_FILE");
    [files removeItemAtPath:sessionPath error:nil];
    NCLRGameAudioActive = NO;
    // Hand the output back so a player that was paused by the game (Apple
    // Music, a picture-in-picture video) can resume the moment it closes.
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
    launcherWindow.userInteractionEnabled = YES;
    [launcherWindow makeKeyAndVisible];
    if (result != 0) [self showLaunchError:NCLRL(@"引擎未接受启动请求，请重新登录或重新启动应用。")];
}

- (void)prepareProgress:(NSNotification *)note {
    self.prepareStatusLabel.text = note.userInfo[@"line"];
    [self updateLaunchControlsAnimated:YES];
}

- (void)prepareFinished:(NSNotification *)note {
    self.prepareStatusLabel.text = note.userInfo[@"status"];
    [self updateLaunchControlsAnimated:YES];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)prepareResources {
    if (NCLRResourcePreparer.shared.preparing) return;
    self.prepareStatusLabel.text = NCLRL(@"正在检查游戏资源…");
    [[NCLRResourcePreparer shared] prepareWithProgress:nil completion:^(NSString *error) {
        if (!self.viewIfLoaded.window || [error isEqualToString:NCLRL(@"下载已取消")]) return;
        if (error.length > 0) {
            UIAlertController *fail = [UIAlertController alertControllerWithTitle:NCLRL(@"资源准备失败")
                                                                           message:error
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [fail addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:fail animated:YES completion:nil];
        } else {
            [self launchTapped];
        }
    }];
    [self updateLaunchControlsAnimated:YES];
}

- (void)checkForUpdates {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/ktanlabs/KTAN-Launhcer/releases/latest"];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (!data) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) return;
        NSString *tag = json[@"tag_name"];
        NSString *htmlUrl = json[@"html_url"];
        if (tag.length == 0) return;
        NSString *current = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.7.0";
        // naive compare: strip non-digits
        if ([self isNewerVersion:tag than:current]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.updateLabel.text = [NSString stringWithFormat:@"Ktan Launcher %@ is available (you have %@).", tag, current];
                self.updateBanner.hidden = NO;
                objc_setAssociatedObject(self, &NCLRUpdateURLKey,
                                         htmlUrl ?: @"https://github.com/ktanlabs/KTAN-Launhcer/releases/latest",
                                         OBJC_ASSOCIATION_COPY_NONATOMIC);
            });
        }
    });
}

- (BOOL)isNewerVersion:(NSString *)remote than:(NSString *)local {
    // Strip a leading "v"/"V" and any pre-release suffix ("-rc1").
    NSString *rStr = [remote stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([rStr hasPrefix:@"v"] || [rStr hasPrefix:@"V"]) rStr = [rStr substringFromIndex:1];
    if ([rStr containsString:@"-"]) rStr = [[rStr componentsSeparatedByString:@"-"] firstObject];
    NSString *lStr = [local stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([lStr hasPrefix:@"v"] || [lStr hasPrefix:@"V"]) lStr = [lStr substringFromIndex:1];
    if ([lStr containsString:@"-"]) lStr = [[lStr componentsSeparatedByString:@"-"] firstObject];
    NSArray *r = [rStr componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]];
    NSArray *l = [lStr componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]];
    NSInteger n = MAX(r.count, l.count);
    for (NSInteger i = 0; i < n; i++) {
        NSInteger rv = (i < (NSInteger)r.count) ? [r[i] integerValue] : 0;
        NSInteger lv = (i < (NSInteger)l.count) ? [l[i] integerValue] : 0;
        if (rv > lv) return YES;
        if (rv < lv) return NO;
    }
    return NO;
}

- (void)openUpdateTapped {
    NSString *url = objc_getAssociatedObject(self, &NCLRUpdateURLKey);
    if (url.length == 0) url = @"https://github.com/ktanlabs/KTAN-Launhcer/releases/latest";
    NSURL *u = [NSURL URLWithString:url];
    if (u) [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
}


- (NSString *)resourceTreePath {
    return NCLRPreparedResourcesDirectory();
}

/// Maintenance is scan-first. Rebuilding moves the prepared tree aside as a
/// timestamped backup and only then re-runs resource preparation; worlds, mods,
/// shaders and resource packs live outside that tree and are never touched.
- (void)repairFilesTapped {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:NCLRL(@"Minecraft 文件维护")
                         message:NCLRL(@"检查已准备的资源。重建会先把当前资源移动到备份文件夹，世界、模组和资源包不受影响。")
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"快速扫描") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) { (void)action; [weakSelf scanResourcesDeep:NO]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"深度扫描") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) { (void)action; [weakSelf scanResourcesDeep:YES]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"重建资源（保留备份）") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { (void)action; [weakSelf confirmRebuildResources]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    // A popover presentation without an anchor throws on iPad.
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
        CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)scanResourcesDeep:(BOOL)deep {
    NSString *root = [self resourceTreePath];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *files = NSFileManager.defaultManager;
        BOOL directory = NO;
        BOOL exists = [files fileExistsAtPath:root isDirectory:&directory];
        NSUInteger count = 0, empty = 0, badJSON = 0;
        unsigned long long bytes = 0;
        if (exists && directory) {
            NSDirectoryEnumerator<NSString *> *walk = [files enumeratorAtPath:root];
            for (NSString *relative in walk) {
                NSString *path = [root stringByAppendingPathComponent:relative];
                BOOL isDirectory = NO;
                if (![files fileExistsAtPath:path isDirectory:&isDirectory] || isDirectory) continue;
                count++;
                NSDictionary *attributes = [files attributesOfItemAtPath:path error:nil];
                unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
                bytes += size;
                if (size == 0) empty++;
                // Deep scans validate the metadata the engine parses (resource
                // list, asset indexes, pack metadata). Bulk textures are only
                // size-checked: reading every byte of a full resource tree on
                // device would take minutes for no extra signal.
                BOOL metadata = [relative isEqualToString:@"horizon-resources.json"] ||
                    [relative containsString:@"assets/indexes"] ||
                    [relative.pathExtension.lowercaseString isEqualToString:@"mcmeta"];
                if (deep && metadata && size > 0 && size <= 64ULL * 1024ULL * 1024ULL) {
                    NSData *data = [NSData dataWithContentsOfFile:path];
                    if (data && ![NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) {
                        badJSON++;
                    }
                }
            }
        }
        BOOL ready = [files fileExistsAtPath:[root stringByAppendingPathComponent:@"horizon-resources.json"]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!exists || !directory) {
                [self showMaintenanceReport:NCLRL(@"未找到已准备的资源")
                    message:[NSString stringWithFormat:NCLRL(@"%@ 不存在。运行一次资源准备即可重建。"), root]];
                return;
            }
            NSMutableString *message = [NSMutableString stringWithFormat:
                NCLRL(@"资源目录：%@\n文件：%lu 个 · %.1f MB"), root, (unsigned long)count,
                (double)bytes / (1024.0 * 1024.0)];
            [message appendFormat:NCLRL(@"\n空文件：%lu 个"), (unsigned long)empty];
            if (deep) [message appendFormat:NCLRL(@"\n元数据损坏：%lu 个"), (unsigned long)badJSON];
            [message appendFormat:NCLRL(@"\n准备标记：%@"), ready ? NCLRL(@"存在") : NCLRL(@"缺失")];
            if (!ready || badJSON > 0) {
                [message appendFormat:@"\n\n%@", NCLRL(@"建议重建资源：重建会先备份当前目录。")];
            }
            [self showMaintenanceReport:deep ? NCLRL(@"深度扫描结果") : NCLRL(@"快速扫描结果")
                message:message];
        });
    });
}

- (void)confirmRebuildResources {
    NSString *root = [self resourceTreePath];
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:NCLRL(@"重建资源？")
                         message:[NSString stringWithFormat:
                             NCLRL(@"%@ 将被移动到带时间戳的备份文件夹，然后从已下载的文件重新准备。"), root]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"重建") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            (void)action;
            [weakSelf rebuildResourcesAtPath:root];
        }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)rebuildResourcesAtPath:(NSString *)root {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *backup = nil;
    if ([files fileExistsAtPath:root]) {
        NSDateFormatter *format = [[NSDateFormatter alloc] init];
        format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        format.dateFormat = @"yyyyMMdd-HHmmss";
        backup = [root stringByAppendingPathExtension:
            [NSString stringWithFormat:@"backup-%@", [format stringFromDate:NSDate.date]]];
        NSError *error = nil;
        if (![files moveItemAtPath:root toPath:backup error:&error]) {
            [self showMaintenanceReport:NCLRL(@"无法备份")
                message:error.localizedDescription ?: NCLRL(@"没有删除任何文件。")];
            return;
        }
    }
    NCLRLog(@"maintenance: resources moved to backup %@", backup ?: @"(none)");
    [self prepareResources];
    [self showMaintenanceReport:NCLRL(@"已开始重建")
        message:backup ? [NSString stringWithFormat:NCLRL(@"旧资源已备份到 %@。准备好之前请保持应用在前台。"), backup]
                       : NCLRL(@"没有旧资源需要备份；资源准备已开始。")];
}

- (void)showMaintenanceReport:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

@interface NCLRVersionsController : NCLRPageController
@property (nonatomic, strong) UIView *prepareCard;
@property (nonatomic, strong) UIProgressView *prepareBar;
@property (nonatomic, strong) UILabel *prepareLabel;
@property (nonatomic, strong) UIButton *cancelPrepare;
@end

@implementation NCLRVersionsController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:NCLRL(@"版本")
                                                subtitle:NCLRL(@"选择、创建和管理游戏配置")
                                             actionTitle:NCLRL(@"添加版本") action:@selector(addVersion)]];
    NCLRStore *store = NCLRStore.shared;
    for (NCLRVersion *version in store.versions) {
        UIView *card = [self card];
        UIView *row = [self rowWithTitle:version.name
                                 detail:[NSString stringWithFormat:@"%@ · %@ · %@",
                                    version.gameVersion, version.loader,
                                    version.installed ? NCLRL(@"已安装") : NCLRL(@"仅配置")]];
        NSString *selectTitle = [version.identifier isEqualToString:store.selectedVersion]
            ? NCLRL(@"当前") : NCLRL(@"选择");
        UIButton *select = [self button:selectTitle
                                     action:@selector(selectTapped:) primary:NO];
        select.tag = [store.versions indexOfObject:version];
        [card addSubview:row];
        [card addSubview:select];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [row.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
            [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
            [row.trailingAnchor constraintLessThanOrEqualToAnchor:select.leadingAnchor constant:-12.0],
            [select.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
            [select.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [select.widthAnchor constraintEqualToConstant:80.0],
        ]];
        [self.stack addArrangedSubview:card];
    }
    UIView *prepare = [self card];
    prepare.hidden = YES;
    UILabel *prepareLabel = [self label:NCLRL(@"准备游戏资源")
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.92, 0.92, 0.92, 1.0)];
    prepareLabel.numberOfLines = 0;
    UIButton *cancelPrepare = [self button:NCLRL(@"取消") action:@selector(cancelPrepareTapped) primary:NO];
    cancelPrepare.titleLabel.font = NCLRPixelFont(11.0, UIFontWeightSemibold);
    [prepare addSubview:cancelPrepare];
    UIProgressView *prepareBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    prepareBar.translatesAutoresizingMaskIntoConstraints = NO;
    prepareBar.progressTintColor = NCLRColor(0.25, 0.75, 0.48, 1.0);
    prepareBar.trackTintColor = NCLRColor(0.95, 0.95, 0.95, 0.17);
    [prepare addSubview:prepareLabel];
    [prepare addSubview:prepareBar];
    [NSLayoutConstraint activateConstraints:@[
        [prepareLabel.leadingAnchor constraintEqualToAnchor:prepare.leadingAnchor constant:16.0],
        [prepareLabel.trailingAnchor constraintEqualToAnchor:cancelPrepare.leadingAnchor constant:-8.0],
        [cancelPrepare.trailingAnchor constraintEqualToAnchor:prepare.trailingAnchor constant:-14.0],
        [cancelPrepare.centerYAnchor constraintEqualToAnchor:prepare.centerYAnchor],
        [cancelPrepare.widthAnchor constraintEqualToConstant:56.0],
        [cancelPrepare.heightAnchor constraintGreaterThanOrEqualToConstant:44.0],
        [prepare.heightAnchor constraintGreaterThanOrEqualToConstant:56.0],
        [prepareLabel.topAnchor constraintEqualToAnchor:prepare.topAnchor constant:13.0],
        [prepareBar.leadingAnchor constraintEqualToAnchor:prepare.leadingAnchor constant:16.0],
        [prepareBar.trailingAnchor constraintEqualToAnchor:cancelPrepare.leadingAnchor constant:-8.0],
        [prepareBar.topAnchor constraintEqualToAnchor:prepareLabel.bottomAnchor constant:9.0],
        [prepareBar.bottomAnchor constraintEqualToAnchor:prepare.bottomAnchor constant:-14.0],
    ]];
    self.prepareCard = prepare;
    self.prepareLabel = prepareLabel;
    self.cancelPrepare = cancelPrepare;
    self.prepareBar = prepareBar;
    [self.stack addArrangedSubview:prepare];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(prepareProgress:)
                                                 name:NCLRPrepareProgressNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(prepareFinished:)
                                                 name:NCLRPrepareFinishedNotification
                                               object:nil];
    if (NCLRResourcePreparer.shared.preparing) {
        prepare.hidden = NO;
        prepareLabel.text = NCLRResourcePreparer.shared.lastLine ?: NCLRL(@"准备游戏资源");
        prepareBar.progress = NCLRResourcePreparer.shared.progressValue;
        cancelPrepare.enabled = NCLRResourcePreparer.shared.cancellable && !NCLRResourcePreparer.shared.cancelRequested;
        prepare.hidden = NCLRResourcePreparer.shared.cancelRequested;
    }

    UILabel *note = [self label:NCLRL(@"版本配置会保存在本机。实际下载、校验和游戏启动由游戏端完成；启动器不绑定引擎生命周期。")
                            size:10.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
    [self.stack addArrangedSubview:note];
}

- (void)prepareProgress:(NSNotification *)note {
    self.prepareCard.hidden = NO;
    self.prepareLabel.text = note.userInfo[@"line"] ?: NCLRL(@"准备游戏资源");
    self.prepareBar.progress = NCLRResourcePreparer.shared.progressValue;
    self.cancelPrepare.enabled = NCLRResourcePreparer.shared.cancellable;
}

- (void)prepareFinished:(NSNotification *)note {
    self.prepareCard.hidden = YES;
    self.cancelPrepare.enabled = YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)cancelPrepareTapped {
    [[NCLRResourcePreparer shared] cancel];
    self.prepareCard.hidden = YES;
    self.cancelPrepare.enabled = NO;
}

- (void)addVersion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"添加版本")
                                                                   message:NCLRL(@"创建本地配置。真实文件安装会由游戏端完成。")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = NCLRL(@"名称，例如 Fabric 26.3");
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = NCLRL(@"游戏版本，例如 26.3");
        field.text = @"26.3";
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = NCLRL(@"加载器：Vanilla / Fabric / Forge / NeoForge");
        field.text = @"Vanilla";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"创建") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            NSString *name = alert.textFields[0].text;
            NSString *game = alert.textFields[1].text;
            NSString *loader = alert.textFields[2].text;
            [NCLRStore.shared addVersionNamed:name game:game loader:loader];
            if (self.onDataChanged) self.onDataChanged();
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)selectTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)NCLRStore.shared.versions.count) {
        return;
    }
    [NCLRStore.shared selectVersion:NCLRStore.shared.versions[sender.tag]];
    if (self.onDataChanged) self.onDataChanged();
}
@end

#pragma mark - Registry Browser

@interface NCLRRegistryEntry : NSObject
@property (nonatomic, copy) NSString *entryId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *sha256;
@property (nonatomic, assign) long long size;
@end

@implementation NCLRRegistryEntry
@end

@interface NCLRRegistryBrowserController : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, copy) NSArray<NSString *> *kindFilter;
@property (nonatomic, copy) NSString *targetDirectory;
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSArray<NCLRRegistryEntry *> *entries;
@property (nonatomic, strong) NSArray<NCLRRegistryEntry *> *filtered;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *downloading;
@end

static NSString *NCLRSHA256OfFile(NSString *path);

@implementation NCLRRegistryBrowserController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    self.downloading = [NSMutableDictionary dictionary];
    self.entries = @[];
    self.filtered = @[];

    UILabel *title = [[UILabel alloc] init];
    title.text = self.pageTitle ?: @"Registry";
    title.font = NCLRPixelFont(22, UIFontWeightBold);
    title.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = @"Search mods, shaders, packs...";
    self.searchBar.delegate = self;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    [self.view addSubview:self.searchBar];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"Loading registry...";
    self.statusLabel.font = NCLRPixelFont(12, UIFontWeightRegular);
    self.statusLabel.textColor = NCLRColor(0.7, 0.7, 0.7, 1.0);
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.statusLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 92;
    self.tableView.backgroundColor = UIColor.clearColor;
    [self.view addSubview:self.tableView];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = NCLRAccent();
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];
    [self.spinner startAnimating];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Close" forState:UIControlStateNormal];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:close.leadingAnchor constant:-8],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8],
        [self.searchBar.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.statusLabel.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor constant:4],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:6],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];

    [self fetchIndex];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)fetchIndex {
    NSURL *url = [NSURL URLWithString:@"https://dl.playhorizon.dev/mods/index.json"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.spinner stopAnimating];
            if (err || !data) {
                self.statusLabel.text = @"Failed to load registry.";
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:NSDictionary.class]) {
                self.statusLabel.text = @"Bad registry response.";
                return;
            }
            NSArray *mods = json[@"mods"];
            if (![mods isKindOfClass:NSArray.class]) {
                self.statusLabel.text = @"No mods in registry.";
                return;
            }
            NSMutableArray *out = [NSMutableArray array];
            for (NSDictionary *m in mods) {
                if (![m isKindOfClass:NSDictionary.class]) continue;
                NSString *kind = m[@"kind"] ?: @"";
                if (self.kindFilter.count > 0 && ![self.kindFilter containsObject:kind]) continue;
                NCLRRegistryEntry *e = [NCLRRegistryEntry new];
                e.entryId = m[@"id"];
                e.name = m[@"name"] ?: e.entryId;
                e.kind = kind;
                e.summary = m[@"summary"] ?: @"";
                NSArray *authors = m[@"authors"];
                e.author = [authors isKindOfClass:NSArray.class] ? [authors componentsJoinedByString:@", "] : @"";
                e.version = m[@"version"] ?: @"";
                e.fileName = m[@"file"];
                e.sha256 = m[@"sha256"];
                e.size = [m[@"size"] longLongValue];
                [out addObject:e];
            }
            self.entries = out;
            [self applyFilter];
            self.statusLabel.text = [NSString stringWithFormat:@"%lu entries", (unsigned long)self.filtered.count];
        });
    }];
    [task resume];
}

- (void)applyFilter {
    NSString *q = self.searchBar.text ?: @"";
    q = [q lowercaseString];
    if (q.length == 0) {
        self.filtered = self.entries;
    } else {
        NSMutableArray *out = [NSMutableArray array];
        for (NCLRRegistryEntry *e in self.entries) {
            NSString *hay = [[NSString stringWithFormat:@"%@ %@ %@ %@", e.name, e.summary, e.author, e.kind] lowercaseString];
            if ([hay containsString:q]) [out addObject:e];
        }
        self.filtered = out;
    }
    [self.tableView reloadData];
    self.statusLabel.text = [NSString stringWithFormat:@"%lu entries", (unsigned long)self.filtered.count];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applyFilter];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.filtered.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    NCLRRegistryEntry *e = self.filtered[indexPath.row];
    cell.textLabel.text = [NSString stringWithFormat:@"%@  v%@", e.name, e.version];
    cell.textLabel.font = NCLRPixelFont(14, UIFontWeightSemibold);
    cell.textLabel.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %lld KB\n%@",
        e.kind, e.author, e.size / 1024, e.summary];
    cell.detailTextLabel.numberOfLines = 3;
    cell.detailTextLabel.font = NCLRPixelFont(11, UIFontWeightRegular);
    cell.detailTextLabel.textColor = NCLRColor(0.7, 0.7, 0.7, 1.0);
    cell.backgroundColor = UIColor.clearColor;

    NSString *key = e.entryId ?: e.fileName;
    BOOL busy = self.downloading[key].boolValue;
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:busy ? @"..." : @"Download" forState:UIControlStateNormal];
    btn.titleLabel.font = NCLRPixelFont(12, UIFontWeightSemibold);
    btn.tag = indexPath.row;
    [btn addTarget:self action:@selector(downloadTapped:) forControlEvents:UIControlEventTouchUpInside];
    btn.frame = CGRectMake(0, 0, 88, 32);
    cell.accessoryView = btn;
    return cell;
}

- (void)downloadTapped:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)self.filtered.count) return;
    NCLRRegistryEntry *e = self.filtered[row];
    NSString *key = e.entryId ?: e.fileName;
    if (self.downloading[key].boolValue) return;
    if (e.fileName.length == 0) {
        [self showAlert:@"No file" message:@"This entry has no downloadable file."];
        return;
    }
    self.downloading[key] = @YES;
    [self.tableView reloadData];

    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:self.targetDirectory ?: @"horizon-mods"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dest = [dir stringByAppendingPathComponent:e.fileName];
    NSString *enc = [e.fileName stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]] ?: e.fileName;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://dl.playhorizon.dev/mods/files/%@", enc]];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDownloadTask *task = [[NSURLSession sharedSession] downloadTaskWithURL:url completionHandler:^(NSURL *location, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.downloading[key] = @NO;
            if (err || !location) {
                [weakSelf showAlert:@"Download failed" message:err.localizedDescription ?: @"Unknown error"];
                [weakSelf.tableView reloadData];
                return;
            }
            [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
            NSError *moveErr = nil;
            [[NSFileManager defaultManager] moveItemAtURL:location toURL:[NSURL fileURLWithPath:dest] error:&moveErr];
            if (moveErr) {
                [weakSelf showAlert:@"Save failed" message:moveErr.localizedDescription];
                [weakSelf.tableView reloadData];
                return;
            }
            if (e.sha256.length > 0) {
                NSString *actual = NCLRSHA256OfFile(dest);
                if (![actual isEqualToString:e.sha256]) {
                    [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
                    [weakSelf showAlert:@"Checksum mismatch" message:@"Downloaded file does not match the registry. Removed."];
                    [weakSelf.tableView reloadData];
                    return;
                }
            }
            [weakSelf showAlert:@"Downloaded" message:[NSString stringWithFormat:@"%@ saved to %@.", e.name, weakSelf.targetDirectory]];
            [weakSelf.tableView reloadData];
        });
    }];
    [task resume];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

static NSString *NCLRSHA256OfFile(NSString *path) {
    NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:path];
    [stream open];
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    NSInteger n;
    while ((n = [stream read:buf maxLength:sizeof(buf)]) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    }
    if (n < 0) { [stream close]; return nil; }
    [stream close];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *s = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH*2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", digest[i]];
    return s;
}

#pragma mark - Download queue

/// Transfers start in several places (the resource preparer, the Modrinth
/// browser, the registry browser) and none of them shares a screen. This queue
/// is the one list that remembers them: the last 40 entries, their state and
/// their progress within this run. It is a report, not a resumable transfer
/// list: an entry still running when the app went away is marked interrupted
/// on the next launch instead of pretending it is still moving.
typedef NS_ENUM(NSInteger, NCLRDownloadState) {
    NCLRDownloadStateQueued = 0,
    NCLRDownloadStateRunning = 1,
    NCLRDownloadStateFinished = 2,
    NCLRDownloadStateFailed = 3,
};

static NSString *const NCLRDownloadQueueChangedNotification = @"NCLRDownloadQueueChanged";
static NSUInteger const NCLRDownloadQueueLimit = 40;

@interface NCLRDownloadQueueItem : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) NCLRDownloadState state;
@property (nonatomic, strong) NSDate *updatedAt;
@end

@implementation NCLRDownloadQueueItem
@end

@interface NCLRDownloadQueue : NSObject
+ (instancetype)shared;
- (NSArray<NCLRDownloadQueueItem *> *)items;
- (NSString *)beginItemWithTitle:(NSString *)title detail:(NSString *)detail;
- (void)updateItem:(NSString *)identifier progress:(double)progress detail:(NSString *)detail;
- (void)finishItem:(NSString *)identifier error:(NSString *)failure;
- (void)clearFinished;
@end

@interface NCLRDownloadQueue ()
- (NSString *)storagePath;
- (void)load;
- (void)persist;
- (void)notify;
- (NCLRDownloadQueueItem *)itemWithIdentifier:(NSString *)identifier;
@end

@implementation NCLRDownloadQueue {
    NSMutableArray<NCLRDownloadQueueItem *> *_items;
}

+ (instancetype)shared {
    static NCLRDownloadQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [[NCLRDownloadQueue alloc] init]; });
    return queue;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _items = [NSMutableArray array];
    [self load];
    return self;
}

- (NSString *)storagePath {
    return [NCLRDocuments() stringByAppendingPathComponent:@"download-queue.json"];
}

- (void)load {
    NSData *data = [NSData dataWithContentsOfFile:[self storagePath]];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSArray.class]) return;
    for (id value in (NSArray *)json) {
        if (![value isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *record = value;
        NSString *identifier = NCLRString(record[@"id"]);
        if (identifier.length == 0) continue;
        NCLRDownloadQueueItem *item = [[NCLRDownloadQueueItem alloc] init];
        item.identifier = identifier;
        item.title = NCLRString(record[@"title"]) ?: NCLRL(@"下载");
        item.detail = NCLRString(record[@"detail"]) ?: @"";
        item.progress = [record[@"progress"] doubleValue];
        NSInteger state = [record[@"state"] integerValue];
        item.state = state >= NCLRDownloadStateQueued && state <= NCLRDownloadStateFailed
            ? (NCLRDownloadState)state : NCLRDownloadStateFinished;
        item.updatedAt = [NSDate dateWithTimeIntervalSince1970:[record[@"updated"] doubleValue]];
        if (item.state == NCLRDownloadStateRunning || item.state == NCLRDownloadStateQueued) {
            item.state = NCLRDownloadStateFailed;
            item.detail = NCLRL(@"应用已退出，下载中断");
        }
        [_items addObject:item];
    }
}

- (void)persist {
    NSMutableArray *records = [NSMutableArray array];
    @synchronized (self) {
        for (NCLRDownloadQueueItem *item in _items) {
            [records addObject:@{
                @"id": item.identifier ?: @"",
                @"title": item.title ?: @"",
                @"detail": item.detail ?: @"",
                @"progress": @(item.progress),
                @"state": @(item.state),
                @"updated": @(item.updatedAt ? item.updatedAt.timeIntervalSince1970 : 0.0),
            }];
        }
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:records options:0 error:nil];
    if (data) [data writeToFile:[self storagePath] atomically:YES];
}

- (void)notify {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:NCLRDownloadQueueChangedNotification
                                                          object:nil];
    });
}

- (NSArray<NCLRDownloadQueueItem *> *)items {
    @synchronized (self) {
        return [_items copy];
    }
}

- (NCLRDownloadQueueItem *)itemWithIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;
    @synchronized (self) {
        for (NCLRDownloadQueueItem *item in _items) {
            if ([item.identifier isEqualToString:identifier]) return item;
        }
    }
    return nil;
}

- (NSString *)beginItemWithTitle:(NSString *)title detail:(NSString *)detail {
    NCLRDownloadQueueItem *item = [[NCLRDownloadQueueItem alloc] init];
    item.identifier = NSUUID.UUID.UUIDString;
    item.title = title.length > 0 ? title : NCLRL(@"下载");
    item.detail = detail ?: @"";
    item.state = NCLRDownloadStateRunning;
    item.updatedAt = NSDate.date;
    @synchronized (self) {
        [_items insertObject:item atIndex:0];
        while (_items.count > NCLRDownloadQueueLimit) [_items removeLastObject];
    }
    [self persist];
    [self notify];
    return item.identifier;
}

- (void)updateItem:(NSString *)identifier progress:(double)progress detail:(NSString *)detail {
    NCLRDownloadQueueItem *item = [self itemWithIdentifier:identifier];
    if (!item) return;
    double clamped = MAX(0.0, MIN(1.0, progress));
    // A progress callback fires per network chunk; refreshing the panel only
    // when the number moved avoids rebuilding it dozens of times per second.
    BOOL changed = fabs(item.progress - clamped) >= 0.005;
    if (detail.length > 0 && ![item.detail isEqualToString:detail]) {
        item.detail = detail;
        changed = YES;
    }
    item.progress = clamped;
    item.updatedAt = NSDate.date;
    if (changed) [self notify];
}

- (void)finishItem:(NSString *)identifier error:(NSString *)failure {
    NCLRDownloadQueueItem *item = [self itemWithIdentifier:identifier];
    if (!item) return;
    if (failure.length > 0) {
        item.state = NCLRDownloadStateFailed;
        item.detail = failure;
    } else {
        item.state = NCLRDownloadStateFinished;
        item.progress = 1.0;
    }
    item.updatedAt = NSDate.date;
    [self persist];
    [self notify];
}

- (void)clearFinished {
    @synchronized (self) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NCLRDownloadQueueItem *item in _items) {
            if (item.state == NCLRDownloadStateRunning || item.state == NCLRDownloadStateQueued) {
                [kept addObject:item];
            }
        }
        [_items setArray:kept];
    }
    [self persist];
    [self notify];
}
@end

@interface NCLRDownloadQueueController ()
- (NSString *)stateTextForItem:(NCLRDownloadQueueItem *)item;
@end

@implementation NCLRDownloadQueueController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    UILabel *title = [self label:NCLRL(@"下载队列") size:28.0 weight:UIFontWeightBold
                           color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    [self.stack addArrangedSubview:title];
    [self.stack addArrangedSubview:[self label:
        NCLRL(@"资源准备、Modrinth 与仓库下载都会记录在这里。未完成的项目在应用退出后会标记为中断。")
                                            size:11.0 weight:UIFontWeightRegular
                                           color:NCLRColor(0.62, 0.62, 0.62, 1.0)]];

    UIButton *clear = [self button:NCLRL(@"清除已完成") action:@selector(clearFinishedTapped) primary:NO];
    UIButton *close = [self button:NCLRL(@"关闭") action:@selector(closeTapped) primary:NO];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[clear, close]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 10.0;
    actions.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:actions];

    self.rows = [[UIStackView alloc] init];
    self.rows.axis = UILayoutConstraintAxisVertical;
    self.rows.spacing = 10.0;
    [self.stack addArrangedSubview:self.rows];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadRows)
                                               name:NCLRDownloadQueueChangedNotification object:nil];
    [self reloadRows];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)clearFinishedTapped {
    [[NCLRDownloadQueue shared] clearFinished];
}

- (NSString *)stateTextForItem:(NCLRDownloadQueueItem *)item {
    switch (item.state) {
        case NCLRDownloadStateQueued: return NCLRL(@"排队中");
        case NCLRDownloadStateRunning:
            return [NSString stringWithFormat:NCLRL(@"下载中 %.0f%%"), item.progress * 100.0];
        case NCLRDownloadStateFinished: return NCLRL(@"已完成");
        case NCLRDownloadStateFailed: return NCLRL(@"失败");
    }
    return @"";
}

- (void)reloadRows {
    // Removing while enumerating skips rows; iterate over a snapshot.
    for (UIView *view in [self.rows.arrangedSubviews copy]) {
        [self.rows removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray<NCLRDownloadQueueItem *> *items = [NCLRDownloadQueue shared].items;
    if (items.count == 0) {
        [self.rows addArrangedSubview:[self label:
            NCLRL(@"还没有下载记录。运行一次资源准备或在 Modrinth 中安装内容后会出现在这里。")
                                                size:12.0 weight:UIFontWeightRegular
                                               color:NCLRColor(0.66, 0.66, 0.66, 1.0)]];
        return;
    }
    NSDateFormatter *format = [[NSDateFormatter alloc] init];
    format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    format.dateFormat = @"MM-dd HH:mm";
    for (NCLRDownloadQueueItem *item in items) {
        UIView *card = [self card];
        UIColor *stateColor = item.state == NCLRDownloadStateFailed
            ? NCLRColor(0.95, 0.45, 0.45, 1.0)
            : (item.state == NCLRDownloadStateRunning ? NCLRAccent()
                                                      : NCLRColor(0.66, 0.66, 0.66, 1.0));
        UILabel *itemTitle = [self label:item.title size:13.0 weight:UIFontWeightSemibold
                                   color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
        NSString *state = [self stateTextForItem:item];
        NSString *detailText = item.detail.length > 0
            ? [NSString stringWithFormat:@"%@ · %@", state, item.detail] : state;
        UILabel *detail = [self label:detailText size:11.0 weight:UIFontWeightRegular color:stateColor];
        UILabel *stamp = [self label:item.updatedAt ? [format stringFromDate:item.updatedAt] : @""
                                  size:10.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
        UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:@[itemTitle, detail, stamp]];
        body.axis = UILayoutConstraintAxisVertical;
        body.spacing = 4.0;
        if (item.state == NCLRDownloadStateRunning) {
            UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
            bar.progress = (float)item.progress;
            bar.progressTintColor = NCLRAccent();
            bar.trackTintColor = NCLRRaisedSurface();
            [body addArrangedSubview:bar];
            bar.accessibilityLabel = item.title;
            bar.accessibilityValue = [NSString stringWithFormat:@"%.0f%%", item.progress * 100.0];
        }
        body.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:body];
        [NSLayoutConstraint activateConstraints:@[
            [body.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
            [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
            [body.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
            [body.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
        ]];
        [self.rows addArrangedSubview:card];
    }
}
@end

#pragma mark - System monitor

/// A read-only snapshot of everything the launcher can see about the device
/// while the game runs. Nothing here is uploaded, changed or cleared: the panel
/// exists so a report can name real numbers instead of "it is slow".
@interface NCLRSystemMonitorController ()
@property (nonatomic, strong) UILabel *memoryValue;
@property (nonatomic, strong) UILabel *uptimeValue;
@property (nonatomic, strong) UILabel *storageValue;
@property (nonatomic, strong) UILabel *thermalValue;
@property (nonatomic, strong) UILabel *gameValue;
@property (nonatomic, strong) UILabel *logValue;
@property (nonatomic, strong) NSTimer *timer;
- (UIView *)metricCard:(NSString *)title value:(UILabel * __strong *)outValue;
- (void)refresh;
- (void)closeTapped;
@end

@implementation NCLRSystemMonitorController
- (UIView *)metricCard:(NSString *)title value:(UILabel * __strong *)outValue {
    UIView *card = [self card];
    UILabel *caption = [self eyebrow:title];
    UILabel *value = [self label:@"—" size:15.0 weight:UIFontWeightSemibold
                           color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
    UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:@[caption, value]];
    body.axis = UILayoutConstraintAxisVertical;
    body.spacing = 5.0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [body.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
        [body.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
    ]];
    if (outValue) *outValue = value;
    return card;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    UILabel *title = [self label:NCLRL(@"系统状态") size:28.0 weight:UIFontWeightBold
                           color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    [self.stack addArrangedSubview:title];
    [self.stack addArrangedSubview:[self label:
        NCLRL(@"只读快照，每秒刷新一次。用于把卡顿或闪退写成具体数字。")
                                            size:11.0 weight:UIFontWeightRegular
                                           color:NCLRColor(0.62, 0.62, 0.62, 1.0)]];

    UIStackView *metrics = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self metricCard:NCLRL(@"内存占用") value:&_memoryValue],
        [self metricCard:NCLRL(@"运行时间") value:&_uptimeValue],
        [self metricCard:NCLRL(@"可用存储") value:&_storageValue],
        [self metricCard:NCLRL(@"设备状态") value:&_thermalValue],
        [self metricCard:NCLRL(@"游戏与输入") value:&_gameValue],
        [self metricCard:NCLRL(@"启动日志") value:&_logValue],
    ]];
    metrics.axis = UILayoutConstraintAxisVertical;
    metrics.spacing = 10.0;
    [self.stack addArrangedSubview:metrics];

    UIButton *close = [self button:NCLRL(@"关闭") action:@selector(closeTapped) primary:NO];
    [self.stack addArrangedSubview:close];

    [self refresh];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                                                selector:@selector(refresh) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

- (void)dealloc {
    [self.timer invalidate];
}

- (void)closeTapped {
    [self.timer invalidate];
    self.timer = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)refresh {
    NSByteCountFormatter *sizes = [[NSByteCountFormatter alloc] init];
    sizes.countStyle = NSByteCountFormatterCountStyleMemory;

    task_basic_info_data_t info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&info, &count);
    if (result == KERN_SUCCESS) {
        self.memoryValue.text = [NSString stringWithFormat:NCLRL(@"%@（峰值 %@）"),
            [sizes stringFromByteCount:(long long)info.resident_size],
            [sizes stringFromByteCount:(long long)info.virtual_size]];
    } else {
        self.memoryValue.text = NCLRL(@"无法读取");
    }

    NSTimeInterval uptime = NSProcessInfo.processInfo.systemUptime;
    self.uptimeValue.text = [NSString stringWithFormat:NCLRL(@"%ld 小时 %ld 分钟"),
        (long)(uptime / 3600.0), (long)(((long)uptime % 3600) / 60)];

    NSDictionary *fileSystem = [[NSFileManager defaultManager]
        attributesOfFileSystemForPath:NCLRDocuments() error:nil];
    NSNumber *freeBytes = fileSystem[NSFileSystemFreeSize];
    NSNumber *totalBytes = fileSystem[NSFileSystemSize];
    self.storageValue.text = freeBytes && totalBytes
        ? [NSString stringWithFormat:NCLRL(@"%@ 可用，共 %@"),
           [sizes stringFromByteCount:freeBytes.longLongValue],
           [sizes stringFromByteCount:totalBytes.longLongValue]]
        : NCLRL(@"无法读取");

    NSString *thermal;
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: thermal = NCLRL(@"温度正常"); break;
        case NSProcessInfoThermalStateFair: thermal = NCLRL(@"偏热"); break;
        case NSProcessInfoThermalStateSerious: thermal = NCLRL(@"过热，性能受限"); break;
        case NSProcessInfoThermalStateCritical: thermal = NCLRL(@"临界，系统会降频"); break;
        default: thermal = NCLRL(@"未知"); break;
    }
    self.thermalValue.text = NSProcessInfo.processInfo.isLowPowerModeEnabled
        ? [NSString stringWithFormat:@"%@ · %@", thermal, NCLRL(@"低电量模式")] : thermal;

    NCLRVersion *selected = NCLRStore.shared.selected;
    NSString *controller = [NCLRActiveTouchController() isEqualToString:@"touchpad"]
        ? NCLRL(@"触控板") : @"keypad";
    BOOL prepared = [NSFileManager.defaultManager fileExistsAtPath:
        [NCLRPreparedResourcesDirectory() stringByAppendingPathComponent:@"horizon-resources.json"]];
    self.gameValue.text = [NSString stringWithFormat:@"%@ · %@ · %@",
        selected.name ?: @"26.3", controller,
        prepared ? NCLRL(@"资源已准备") : NCLRL(@"资源未准备")];

    NSDictionary *logAttributes = [[NSFileManager defaultManager]
        attributesOfItemAtPath:NCLRStartupLogPath() error:nil];
    unsigned long long logBytes = [logAttributes[NSFileSize] unsignedLongLongValue];
    self.logValue.text = logBytes > 0
        ? [NSString stringWithFormat:NCLRL(@"%@，崩溃分析可读取"),
           [sizes stringFromByteCount:(long long)logBytes]]
        : NCLRL(@"尚无启动日志");
}
@end

#pragma mark - Modrinth catalogue

// Resource packs and shaders come from Modrinth's documented JSON API
// (https://api.modrinth.com). Nothing here parses HTML: search, project
// versions and files are read from `/v2/search` and `/v2/project/{id}/version`,
// the required User-Agent is sent on every request, and a download is accepted
// only when its sha512 matches the hash the API reports for that file.

typedef void (^NCLRModrinthProgressBlock)(double fraction);
typedef void (^NCLRModrinthFinishBlock)(NSString *savedPath, NSError *error);

static NSString *const NCLRModrinthUserAgent = @"KtanLauncher/1.9 (ktanlabs)";
static NSCache<NSString *, UIImage *> *NCLRModrinthIconCache(void);

static NSError *NCLRModrinthError(NSString *message) {
    return [NSError errorWithDomain:@"NCLRModrinth" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Modrinth error"}];
}

static NSString *NCLRSHA512OfFile(NSString *path) {
    NSInputStream *stream = [NSInputStream inputStreamWithFileAtPath:path];
    if (!stream) return nil;
    [stream open];
    CC_SHA512_CTX ctx;
    CC_SHA512_Init(&ctx);
    uint8_t buffer[65536];
    NSInteger read;
    while ((read = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        CC_SHA512_Update(&ctx, buffer, (CC_LONG)read);
    }
    [stream close];
    if (read < 0) return nil;
    unsigned char digest[CC_SHA512_DIGEST_LENGTH];
    CC_SHA512_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA512_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA512_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *NCLRModrinthCount(long long value) {
    if (value >= 1000000) return [NSString stringWithFormat:@"%.1fM", (double)value / 1000000.0];
    if (value >= 1000) return [NSString stringWithFormat:@"%.1fk", (double)value / 1000.0];
    return [NSString stringWithFormat:@"%lld", value];
}

@interface NCLRModrinthEntry : NSObject
@property (nonatomic, copy) NSString *projectId;
@property (nonatomic, copy) NSString *slug;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *projectType;
@property (nonatomic, copy) NSArray<NSString *> *categories;
@property (nonatomic, assign) long long downloads;
@end

@implementation NCLRModrinthEntry
@end

/// One cancellable, verifying download at a time per file. Progress and the
/// result are delivered on the main queue; the file is assembled in the temp
/// directory and only moved into place after its hash matches.
@interface NCLRModrinthSession : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSMutableDictionary *> *jobs;
+ (instancetype)shared;
- (NSURLSessionDownloadTask *)downloadURL:(NSURL *)url
                                directory:(NSString *)directory
                                 fileName:(NSString *)fileName
                                   sha512:(NSString *)sha512
                                 progress:(NCLRModrinthProgressBlock)progress
                               completion:(NCLRModrinthFinishBlock)completion;
@end

@implementation NCLRModrinthSession
+ (instancetype)shared {
    static NCLRModrinthSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ session = [[NCLRModrinthSession alloc] init]; });
    return session;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _jobs = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 30.0;
    configuration.timeoutIntervalForResource = 900.0;
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:queue];
    return self;
}

- (NSURLSessionDownloadTask *)downloadURL:(NSURL *)url
                                directory:(NSString *)directory
                                 fileName:(NSString *)fileName
                                   sha512:(NSString *)sha512
                                 progress:(NCLRModrinthProgressBlock)progress
                               completion:(NCLRModrinthFinishBlock)completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:NCLRModrinthUserAgent forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithRequest:request];
    NSMutableDictionary *job = [NSMutableDictionary dictionary];
    job[@"directory"] = directory ?: @"";
    job[@"fileName"] = fileName ?: @"download.bin";
    job[@"sha512"] = sha512 ?: @"";
    job[@"temporary"] = @"";
    if (progress) job[@"progress"] = [progress copy];
    if (completion) job[@"completion"] = [completion copy];
    // The delegate queue and the caller race on this table, so every access is
    // serialised on the table itself.
    @synchronized (self.jobs) {
        self.jobs[@(task.taskIdentifier)] = job;
    }
    [task resume];
    return task;
}

- (void)URLSession:(NSURLSession *)session
              downloadTask:(NSURLSessionDownloadTask *)downloadTask
              didWriteData:(int64_t)bytesWritten
         totalBytesWritten:(int64_t)totalBytesWritten
 totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session; (void)bytesWritten;
    NSMutableDictionary *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(downloadTask.taskIdentifier)];
    }
    if (!job) return;
    double fraction = totalBytesExpectedToWrite > 0
        ? (double)totalBytesWritten / (double)totalBytesExpectedToWrite : 0.0;
    NCLRModrinthProgressBlock block = (NCLRModrinthProgressBlock)job[@"progress"];
    if (!block) return;
    dispatch_async(dispatch_get_main_queue(), ^{ block(fraction); });
}

- (void)URLSession:(NSURLSession *)session
              downloadTask:(NSURLSessionDownloadTask *)downloadTask
              didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    NSMutableDictionary *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(downloadTask.taskIdentifier)];
    }
    if (!job || !location) return;
    // `location` is deleted when this method returns, so claim it now.
    NSString *temporary = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"modrinth-%@.part", [[NSUUID UUID] UUIDString]]];
    NSError *error = nil;
    if ([[NSFileManager defaultManager] moveItemAtURL:location
                                               toURL:[NSURL fileURLWithPath:temporary]
                                               error:&error]) {
        job[@"temporary"] = temporary;
    } else {
        job[@"copyError"] = error ?: NCLRModrinthError(@"Could not stage the download.");
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    (void)session;
    NSMutableDictionary *job = nil;
    @synchronized (self.jobs) {
        job = self.jobs[@(task.taskIdentifier)];
        [self.jobs removeObjectForKey:@(task.taskIdentifier)];
    }
    if (!job) return;

    NSError *failure = error ?: job[@"copyError"];
    NSString *temporary = job[@"temporary"];
    NSString *savedPath = nil;
    if (!failure && temporary.length > 0) {
        NSString *expected = job[@"sha512"];
        if (expected.length > 0) {
            NSString *actual = NCLRSHA512OfFile(temporary);
            if (![actual isEqualToString:expected]) {
                failure = NCLRModrinthError(@"The downloaded file does not match the published sha512 hash.");
            }
        }
    }
    if (!failure && temporary.length > 0) {
        NSString *directory = job[@"directory"];
        NSFileManager *files = NSFileManager.defaultManager;
        [files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *destination = [directory stringByAppendingPathComponent:job[@"fileName"]];
        [files removeItemAtPath:destination error:nil];
        NSError *moveError = nil;
        if ([files moveItemAtPath:temporary toPath:destination error:&moveError]) {
            savedPath = destination;
        } else {
            failure = moveError;
        }
    }
    if (temporary.length > 0) [[NSFileManager defaultManager] removeItemAtPath:temporary error:nil];
    NCLRModrinthFinishBlock completion = (NCLRModrinthFinishBlock)job[@"completion"];
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(savedPath, failure); });
    }
}
@end

@interface NCLRModrinthBrowserController : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, copy) NSString *targetDirectory;
@property (nonatomic, copy) NSString *projectType;
@property (nonatomic, copy) NSString *gameVersion;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSArray<NCLRModrinthEntry *> *entries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *downloading;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *installed;
@property (nonatomic, strong) NSURLSessionDataTask *searchTask;
@end

@interface NCLRModrinthBrowserController ()
- (NSString *)directoryPath;
- (NSString *)manifestPath;
- (void)closeTapped;
- (NSString *)facetJSON;
- (void)fetchProjects:(NSString *)query;
- (void)runDebouncedSearch;
- (void)actionTapped:(UIButton *)sender;
- (void)installEntry:(NCLRModrinthEntry *)entry;
- (void)removeEntry:(NCLRModrinthEntry *)entry;
- (void)deleteEntry:(NCLRModrinthEntry *)entry;
- (void)saveManifest;
- (void)loadIcon:(NSString *)urlString;
- (void)presentError:(NSString *)title message:(NSString *)message;
@end

@implementation NCLRModrinthBrowserController

- (NSString *)directoryPath {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:self.targetDirectory ?: @"resourcepacks"];
    NCLRCreateDirectory(path);
    return path;
}

- (NSString *)manifestPath {
    NSString *name = [NSString stringWithFormat:@"%@.modrinth.json", self.targetDirectory ?: @"resourcepacks"];
    return [NCLRDocuments() stringByAppendingPathComponent:name];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    self.entries = @[];
    self.downloading = [NSMutableDictionary dictionary];
    self.installed = [NSMutableDictionary dictionary];
    NSData *saved = [NSData dataWithContentsOfFile:[self manifestPath]];
    if (saved) {
        id json = [NSJSONSerialization JSONObjectWithData:saved options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) self.installed = [json mutableCopy];
    }

    UILabel *title = [[UILabel alloc] init];
    title.text = self.pageTitle ?: @"Modrinth";
    title.font = NCLRPixelFont(22, UIFontWeightBold);
    title.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    title.adjustsFontForContentSizeCategory = YES;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:NCLRL(@"关闭") forState:UIControlStateNormal];
    close.accessibilityLabel = NCLRL(@"关闭 Modrinth 浏览器");
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = self.gameVersion.length > 0
        ? [NSString stringWithFormat:NCLRL(@"搜索 Modrinth（%@）"), self.gameVersion]
        : NCLRL(@"搜索 Modrinth");
    self.searchBar.delegate = self;
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.accessibilityLabel = NCLRL(@"搜索 Modrinth");
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.searchBar];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = NCLRL(@"正在加载 Modrinth…");
    self.statusLabel.font = NCLRPixelFont(12, UIFontWeightRegular);
    self.statusLabel.textColor = NCLRColor(0.7, 0.7, 0.7, 1.0);
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.statusLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 88.0;
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.tableView];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = NCLRAccent();
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];
    [self.spinner startAnimating];

    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8.0],
        [close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:close.leadingAnchor constant:-8.0],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8.0],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8.0],
        [self.searchBar.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8.0],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.statusLabel.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor constant:4.0],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:6.0],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];

    [self fetchProjects:@""];
}

- (void)closeTapped {
    [self.searchTask cancel];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSString *)facetJSON {
    NSMutableArray *facets = [NSMutableArray array];
    [facets addObject:@[[@"project_type:" stringByAppendingString:self.projectType ?: @"resourcepack"]]];
    if (self.gameVersion.length > 0) {
        [facets addObject:@[[@"versions:" stringByAppendingString:self.gameVersion]]];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:facets options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
}

- (void)fetchProjects:(NSString *)query {
    [self.searchTask cancel];
    NSURLComponents *parts = [NSURLComponents componentsWithString:@"https://api.modrinth.com/v2/search"];
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    [items addObject:[NSURLQueryItem queryItemWithName:@"limit" value:@"20"]];
    [items addObject:[NSURLQueryItem queryItemWithName:@"index" value:@"downloads"]];
    if (query.length > 0) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"query" value:query]];
    }
    [items addObject:[NSURLQueryItem queryItemWithName:@"facets" value:[self facetJSON]]];
    parts.queryItems = items;
    NSURL *url = parts.URL;
    if (!url) {
        [self.spinner stopAnimating];
        self.statusLabel.text = NCLRL(@"无法构建 Modrinth 请求。");
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:NCLRModrinthUserAgent forHTTPHeaderField:@"User-Agent"];
    [self.spinner startAnimating];
    self.statusLabel.text = NCLRL(@"正在加载 Modrinth…");

    __weak typeof(self) weakSelf = self;
    self.searchTask = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NCLRModrinthBrowserController *strong = weakSelf;
            if (!strong) return;
            [strong.spinner stopAnimating];
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            if (error || !data) {
                strong.statusLabel.text = error.localizedDescription ?: NCLRL(@"无法连接 Modrinth。");
                return;
            }
            if (status == 429) {
                strong.statusLabel.text = NCLRL(@"Modrinth 正在限流，请稍后再试。");
                return;
            }
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *hits = [json isKindOfClass:NSDictionary.class] ? json[@"hits"] : nil;
            if (![hits isKindOfClass:NSArray.class]) {
                strong.statusLabel.text = [NSString stringWithFormat:NCLRL(@"Modrinth 返回了无法识别的响应（HTTP %ld）。"), (long)status];
                return;
            }
            NSMutableArray<NCLRModrinthEntry *> *entries = [NSMutableArray array];
            for (id value in hits) {
                if (![value isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *hit = value;
                NCLRModrinthEntry *entry = [NCLRModrinthEntry new];
                entry.projectId = NCLRString(hit[@"project_id"]);
                entry.slug = NCLRString(hit[@"slug"]);
                entry.title = NCLRString(hit[@"title"]) ?: entry.slug;
                entry.summary = NCLRString(hit[@"description"]) ?: @"";
                entry.author = NCLRString(hit[@"author"]) ?: @"";
                entry.iconURL = NCLRString(hit[@"icon_url"]);
                entry.projectType = NCLRString(hit[@"project_type"]) ?: @"";
                if ([hit[@"categories"] isKindOfClass:NSArray.class]) {
                    // The response is remote data: keep only the strings that
                    // are joined into a cell label later.
                    NSMutableArray<NSString *> *categories = [NSMutableArray array];
                    for (id category in (NSArray *)hit[@"categories"]) {
                        NSString *name = NCLRString(category);
                        if (name.length > 0) [categories addObject:name];
                    }
                    entry.categories = categories;
                }
                entry.downloads = [hit[@"downloads"] longLongValue];
                if (entry.projectId.length == 0) continue;
                [entries addObject:entry];
            }
            strong.entries = entries;
            [strong.tableView reloadData];
            strong.statusLabel.text = entries.count > 0
                ? [NSString stringWithFormat:NCLRL(@"%lu 个结果 · 按下载量排序"), (unsigned long)entries.count]
                : NCLRL(@"没有匹配的项目。");
        });
    }];
    [self.searchTask resume];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    (void)searchBar;
    // Typing should not spend one request per keystroke: Modrinth rate-limits
    // per client and the search is server-side anyway.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(runDebouncedSearch) object:nil];
    [self performSelector:@selector(runDebouncedSearch) withObject:nil afterDelay:0.45];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(runDebouncedSearch) object:nil];
    [self runDebouncedSearch];
}

- (void)runDebouncedSearch {
    [self fetchProjects:[self.searchBar.text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @""];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return self.entries.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"modrinth"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"modrinth"];
    if (indexPath.row >= (NSInteger)self.entries.count) return cell;
    NCLRModrinthEntry *entry = self.entries[indexPath.row];
    BOOL installed = self.installed[entry.projectId].length > 0;
    BOOL busy = self.downloading[entry.projectId].boolValue;
    cell.textLabel.text = entry.title;
    cell.textLabel.font = NCLRPixelFont(14, UIFontWeightSemibold);
    cell.textLabel.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ %@\n%@",
        entry.author.length > 0 ? entry.author : @"—",
        NCLRModrinthCount(entry.downloads), NCLRL(@"次下载"),
        entry.categories.count > 0 ? [entry.categories componentsJoinedByString:@", "] : @"",
        entry.summary];
    cell.detailTextLabel.numberOfLines = 3;
    cell.detailTextLabel.font = NCLRPixelFont(11, UIFontWeightRegular);
    cell.detailTextLabel.textColor = NCLRColor(0.7, 0.7, 0.7, 1.0);
    cell.backgroundColor = UIColor.clearColor;
    cell.accessibilityLabel = [NSString stringWithFormat:@"%@, %@, %@", entry.title, entry.summary,
        installed ? NCLRL(@"已安装") : NCLRL(@"未安装")];

    NSString *icon = entry.iconURL;
    UIImage *cached = icon.length > 0 ? [NCLRModrinthIconCache() objectForKey:icon] : nil;
    cell.imageView.image = cached ?: [UIImage systemImageNamed:@"square.grid.2x2"];
    cell.imageView.tintColor = [UIColor colorWithWhite:0.6 alpha:1];
    if (icon.length > 0 && !cached) {
        [self loadIcon:icon];
    }

    UIButton *action = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *label = busy ? @"…" : (installed ? NCLRL(@"移除") : NCLRL(@"获取"));
    [action setTitle:label forState:UIControlStateNormal];
    action.titleLabel.font = NCLRPixelFont(12, UIFontWeightSemibold);
    action.tag = indexPath.row;
    action.accessibilityLabel = [NSString stringWithFormat:(installed ? NCLRL(@"移除 %@") : NCLRL(@"安装 %@")), entry.title];
    [action addTarget:self action:@selector(actionTapped:) forControlEvents:UIControlEventTouchUpInside];
    action.frame = CGRectMake(0, 0, 76, 32);
    cell.accessoryView = action;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.entries.count) return;
    NCLRModrinthEntry *entry = self.entries[indexPath.row];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:entry.title
        message:[NSString stringWithFormat:@"%@\n\n%@\n%@ %@", entry.summary, entry.author,
            NCLRModrinthCount(entry.downloads), NCLRL(@"次下载")]
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    if (self.installed[entry.projectId].length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"移除") style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *action) { (void)action; [weakSelf removeEntry:entry]; }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"安装到当前版本") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { (void)action; [weakSelf installEntry:entry]; }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
        CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)actionTapped:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)self.entries.count) return;
    NCLRModrinthEntry *entry = self.entries[row];
    if (self.downloading[entry.projectId].boolValue) return;
    if (self.installed[entry.projectId].length > 0) {
        [self removeEntry:entry];
    } else {
        [self installEntry:entry];
    }
}

- (void)installEntry:(NCLRModrinthEntry *)entry {
    NSString *projectId = entry.projectId;
    if (projectId.length == 0 || self.downloading[projectId].boolValue) return;
    self.downloading[projectId] = @YES;
    [self.tableView reloadData];
    self.statusLabel.text = [NSString stringWithFormat:NCLRL(@"正在查找 %@ 的兼容版本…"), entry.title];

    NSString *enc = [projectId stringByAddingPercentEncodingWithAllowedCharacters:
        [NSCharacterSet URLPathAllowedCharacterSet]] ?: projectId;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://api.modrinth.com/v2/project/%@/version", enc]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:NCLRModrinthUserAgent forHTTPHeaderField:@"User-Agent"];

    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            NCLRModrinthBrowserController *strong = weakSelf;
            if (!strong) return;
            (void)response;
            if (error || ![json isKindOfClass:NSArray.class] || [json count] == 0) {
                strong.downloading[projectId] = @NO;
                [strong.tableView reloadData];
                [strong presentError:NCLRL(@"没有可用的版本")
                             message:error.localizedDescription ?: NCLRL(@"Modrinth 没有返回此项目的文件。")];
                return;
            }
            // Never install a file built for another game version: a
            // resource pack with the wrong pack_format silently fails to load.
            NSDictionary *chosen = nil;
            NSArray *availableVersions = @[];
            for (id value in (NSArray *)json) {
                if (![value isKindOfClass:NSDictionary.class]) continue;
                NSArray *games = ((NSDictionary *)value)[@"game_versions"];
                if (![games isKindOfClass:NSArray.class]) {
                    if (!chosen) chosen = value;
                    continue;
                }
                if (availableVersions.count == 0) availableVersions = games;
                if (strong.gameVersion.length == 0 || [games containsObject:strong.gameVersion]) {
                    chosen = value;
                    break;
                }
            }
            if (!chosen) {
                strong.downloading[projectId] = @NO;
                [strong.tableView reloadData];
                [strong presentError:NCLRL(@"没有兼容版本")
                             message:[NSString stringWithFormat:
                                 NCLRL(@"此项目没有适用于 Minecraft %@ 的文件。项目提供的版本：%@"),
                                 strong.gameVersion,
                                 availableVersions.count > 0
                                     ? [availableVersions componentsJoinedByString:@", "]
                                     : NCLRL(@"未知")]];
                return;
            }
            NSArray *fileList = [chosen isKindOfClass:NSDictionary.class] ? chosen[@"files"] : nil;
            NSDictionary *file = nil;
            for (id value in ([fileList isKindOfClass:NSArray.class] ? fileList : @[])) {
                if (![value isKindOfClass:NSDictionary.class]) continue;
                if (!file || [((NSDictionary *)value)[@"primary"] boolValue]) file = value;
            }
            NSString *downloadURL = NCLRString(file[@"url"]);
            NSString *fileName = NCLRString(file[@"filename"]).lastPathComponent;
            NSDictionary *hashes = [file[@"hashes"] isKindOfClass:NSDictionary.class]
                ? file[@"hashes"] : nil;
            NSString *sha512 = NCLRString(hashes[@"sha512"]);
            if (downloadURL.length == 0 || fileName.length == 0) {
                strong.downloading[projectId] = @NO;
                [strong.tableView reloadData];
                [strong presentError:NCLRL(@"文件缺失") message:NCLRL(@"此版本没有可下载的文件。")];
                return;
            }
            NSURL *fileURL = [NSURL URLWithString:downloadURL];
            if (![fileURL.scheme.lowercaseString isEqualToString:@"https"]) {
                strong.downloading[projectId] = @NO;
                [strong.tableView reloadData];
                [strong presentError:NCLRL(@"拒绝下载") message:NCLRL(@"Modrinth 返回了非 HTTPS 下载地址。")];
                return;
            }
            strong.statusLabel.text = [NSString stringWithFormat:NCLRL(@"正在下载 %@…"), fileName];
            NSString *queueItem = [[NCLRDownloadQueue shared] beginItemWithTitle:entry.title
                                                                          detail:fileName];
            [[NCLRModrinthSession shared] downloadURL:fileURL
                directory:[strong directoryPath]
                 fileName:fileName
                   sha512:sha512
                 progress:^(double fraction) {
                     [[NCLRDownloadQueue shared] updateItem:queueItem progress:fraction detail:fileName];
                     strong.statusLabel.text = [NSString stringWithFormat:
                         NCLRL(@"正在下载 %@… %d%%"), fileName, (int)(fraction * 100.0)];
                 }
               completion:^(NSString *savedPath, NSError *failure) {
                     [[NCLRDownloadQueue shared] finishItem:queueItem
                                                      error:failure.localizedDescription];
                     NCLRModrinthBrowserController *finish = weakSelf;
                     if (!finish) return;
                     finish.downloading[projectId] = @NO;
                     if (failure || savedPath.length == 0) {
                         [finish.tableView reloadData];
                         [finish presentError:NCLRL(@"下载失败")
                                      message:failure.localizedDescription ?: NCLRL(@"文件未保存。")];
                         return;
                     }
                     finish.installed[projectId] = savedPath.lastPathComponent;
                     [finish saveManifest];
                     [finish.tableView reloadData];
                     finish.statusLabel.text = [NSString stringWithFormat:NCLRL(@"已安装 %@。"), savedPath.lastPathComponent];
               }];
        });
    }] resume];
}

- (void)removeEntry:(NCLRModrinthEntry *)entry {
    NSString *name = self.installed[entry.projectId];
    if (name.length == 0) return;
    // Deleting a file is never one tap away: the user confirms it first.
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:NCLRL(@"移除已安装的内容？")
                         message:[NSString stringWithFormat:
                             NCLRL(@"%@ 的文件将从本机删除。可以随时重新下载。"), name]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"移除") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { (void)action; [weakSelf deleteEntry:entry]; }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)deleteEntry:(NCLRModrinthEntry *)entry {
    NSString *name = self.installed[entry.projectId];
    if (name.length == 0) return;
    NSString *path = [[self directoryPath] stringByAppendingPathComponent:name.lastPathComponent];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:path error:&error] &&
        ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        error = nil; // Already gone: treat as removed.
    }
    if (error) {
        [self presentError:NCLRL(@"无法移除") message:error.localizedDescription];
        return;
    }
    [self.installed removeObjectForKey:entry.projectId];
    [self saveManifest];
    [self.tableView reloadData];
    self.statusLabel.text = [NSString stringWithFormat:NCLRL(@"已移除 %@。"), name];
}

- (void)saveManifest {
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.installed
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    if (data) [data writeToFile:[self manifestPath] atomically:YES];
}

- (void)loadIcon:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    static NSMutableSet<NSString *> *loading;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ loading = [NSMutableSet set]; });
    @synchronized (loading) {
        if ([loading containsObject:urlString]) return;
        [loading addObject:urlString];
    }
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)response; (void)error;
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (loading) { [loading removeObject:urlString]; }
            if (!image) return;
            [NCLRModrinthIconCache() setObject:image forKey:urlString];
            [weakSelf.tableView reloadData];
        });
    }] resume];
}

- (void)presentError:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

static NSCache<NSString *, UIImage *> *NCLRModrinthIconCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 96;
    });
    return cache;
}

@interface NCLRModsController : NCLRPageController <UIDocumentPickerDelegate>
@end

@implementation NCLRModsController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:NCLRL(@"模组")
                                                subtitle:NCLRL(@"导入、启用和删除本地模组")
                                             actionTitle:NCLRL(@"导入模组") action:@selector(importTapped)]];
    UIButton *browseMods = [self button:NCLRL(@"浏览模组仓库") action:@selector(browseModsTapped) primary:NO];
    [self.stack addArrangedSubview:browseMods];
    NSString *refusals = NCLRWasmRefusalText();
    if (refusals.length > 0) {
        UIView *warning = [self card];
        UILabel *title = [self label:NCLRL(@"WASM 行为未加载，相关模组内容已禁用")
                                  size:12.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.95, 0.42, 0.42, 1.0)];
        UILabel *body = [self label:refusals
                                size:10.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.78, 0.62, 0.62, 1.0)];
        body.numberOfLines = 0;
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, body]];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 5.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [warning addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:warning.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:warning.trailingAnchor constant:-16.0],
            [stack.topAnchor constraintEqualToAnchor:warning.topAnchor constant:14.0],
            [stack.bottomAnchor constraintEqualToAnchor:warning.bottomAnchor constant:-14.0],
        ]];
        [self.stack addArrangedSubview:warning];
    }

    NCLRStore *store = NCLRStore.shared;
    if (store.mods.count == 0) {
        UIView *card = [self card];
        UILabel *empty = [self label:NCLRL(@"还没有模组。点击右上角导入 .hmod 文件；Java .jar 不会被 Horizon 加载。")
                                size:13.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
        [card addSubview:empty];
        [NSLayoutConstraint activateConstraints:@[
            [empty.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [empty.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [empty.topAnchor constraintEqualToAnchor:card.topAnchor constant:18.0],
            [empty.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18.0],
        ]];
        [self.stack addArrangedSubview:card];
    }
    for (NCLRMod *mod in store.mods) {
        UIView *card = [self card];
        UILabel *name = [self label:mod.name size:14.0 weight:UIFontWeightSemibold
                              color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
        UILabel *detail = [self label:[NSString stringWithFormat:@"horizon-mods/%@ · %llu KB", mod.name, mod.size / 1024]
                                 size:10.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.62, 0.62, 0.62, 1.0)];
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.translatesAutoresizingMaskIntoConstraints = NO;
        toggle.on = mod.enabled;
        toggle.tag = [store.mods indexOfObject:mod];
        [toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
        [card addSubview:name];
        [card addSubview:detail];
        [card addSubview:toggle];
        [NSLayoutConstraint activateConstraints:@[
            [name.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [name.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
            [name.trailingAnchor constraintLessThanOrEqualToAnchor:toggle.leadingAnchor constant:-12.0],
            [detail.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
            [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:3.0],
            [detail.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
            [toggle.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [toggle.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        ]];
        [self.stack addArrangedSubview:card];
    }
    UILabel *note = [self label:NCLRL(@"导入目录：Documents/horizon-mods。列表显示已导入文件名；实际加载由游戏端完成。")
                            size:10.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
    [self.stack addArrangedSubview:note];
}

- (void)importTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *error = nil;
    if (![NCLRStore.shared importModAtURL:urls.firstObject error:&error]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"导入失败")
                                                                       message:error ?: NCLRL(@"无法导入")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (self.onDataChanged) self.onDataChanged();
}

- (void)toggleChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)NCLRStore.shared.mods.count) {
        return;
    }
    [NCLRStore.shared setMod:NCLRStore.shared.mods[sender.tag] enabled:sender.on];
}

- (void)browseModsTapped {
    NCLRRegistryBrowserController *vc = [NCLRRegistryBrowserController new];
    vc.pageTitle = @"Mod registry";
    vc.targetDirectory = @"horizon-mods";
    vc.kindFilter = @[@"mod", @"native-mod", @"datapack"];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}
@end

@interface NCLRPackController : NCLRPageController <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, copy) NSString *pageSubtitle;
@property (nonatomic, copy) NSString *directoryName;
@property (nonatomic, copy) NSString *emptyText;
@property (nonatomic, copy) NSString *noteText;
@property (nonatomic, copy) NSArray<NSString *> *extensions;
@end

@implementation NCLRPackController
- (NSString *)directoryPath {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:self.directoryName ?: @""];
    NCLRCreateDirectory(path);
    return path;
}

- (BOOL)acceptsURL:(NSURL *)url {
    NSNumber *isDirectory = nil;
    [url getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
    if (isDirectory.boolValue) {
        return YES;
    }
    NSString *ext = url.pathExtension.lowercaseString;
    return [self.extensions containsObject:ext];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:self.pageTitle ?: NCLRL(@"文件")
                                                subtitle:self.pageSubtitle ?: NCLRL(@"导入本地文件")
                                             actionTitle:NCLRL(@"导入") action:@selector(importTapped)]];
    UIButton *browsePacks = [self button:NCLRL(@"浏览仓库") action:@selector(browsePacksTapped) primary:NO];
    [self.stack addArrangedSubview:browsePacks];
    UIButton *browseModrinth = [self button:NCLRL(@"Modrinth 目录")
                                    action:@selector(browseModrinthTapped) primary:NO];
    browseModrinth.accessibilityHint = NCLRL(@"在 Modrinth 上搜索并安装兼容当前版本的内容");
    [self.stack addArrangedSubview:browseModrinth];
    NSArray<NSString *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:self.directoryPath error:nil];
    NSMutableArray<NSString *> *shown = [NSMutableArray array];
    for (NSString *file in files) {
        if ([file hasPrefix:@"."]) {
            continue;
        }
        NSString *path = [self.directoryPath stringByAppendingPathComponent:file];
        BOOL directory = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&directory];
        NSString *ext = file.pathExtension.lowercaseString;
        if (!directory && ![self.extensions containsObject:ext]) {
            continue;
        }
        [shown addObject:file];
    }
    [shown sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    if (shown.count == 0) {
        UIView *card = [self card];
        UILabel *empty = [self label:self.emptyText ?: NCLRL(@"还没有文件。点击右上角导入。")
                                size:13.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
        [card addSubview:empty];
        [NSLayoutConstraint activateConstraints:@[
            [empty.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [empty.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [empty.topAnchor constraintEqualToAnchor:card.topAnchor constant:18.0],
            [empty.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18.0],
        ]];
        [self.stack addArrangedSubview:card];
    }
    for (NSString *file in shown) {
        NSString *path = [self.directoryPath stringByAppendingPathComponent:file];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        BOOL directory = [attributes[NSFileType] isEqualToString:NSFileTypeDirectory];
        UIView *card = [self card];
        UILabel *name = [self label:file size:14.0 weight:UIFontWeightSemibold
                              color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
        NSString *detailText = directory
            ? [NSString stringWithFormat:NCLRL(@"%@/%@ · 文件夹"), self.directoryName, file]
            : [NSString stringWithFormat:@"%@/%@ · %llu KB", self.directoryName, file, size / 1024];
        UILabel *detail = [self label:detailText size:10.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.62, 0.62, 0.62, 1.0)];
        [card addSubview:name];
        [card addSubview:detail];
        [NSLayoutConstraint activateConstraints:@[
            [name.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [name.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-16.0],
            [name.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
            [detail.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
            [detail.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-16.0],
            [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:3.0],
            [detail.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
        ]];
        [self.stack addArrangedSubview:card];
    }
    UILabel *note = [self label:(self.noteText ?: [NSString stringWithFormat:NCLRL(@"目录：Documents/%@"), self.directoryName])
                            size:10.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
    [self.stack addArrangedSubview:note];
}

- (NSString *)selectedGameVersion {
    NCLRStore *store = NCLRStore.shared;
    for (NCLRVersion *version in store.versions) {
        if ([version.identifier isEqualToString:store.selectedVersion]) return version.gameVersion;
    }
    return store.versions.firstObject.gameVersion;
}

- (void)browseModrinthTapped {
    BOOL shaders = [self.directoryName isEqualToString:@"shaderpacks"];
    NCLRModrinthBrowserController *vc = [NCLRModrinthBrowserController new];
    vc.pageTitle = shaders ? @"Modrinth · Shaders" : @"Modrinth · Resource packs";
    vc.targetDirectory = self.directoryName ?: @"resourcepacks";
    vc.projectType = shaders ? @"shader" : @"resourcepack";
    vc.gameVersion = [self selectedGameVersion];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)browsePacksTapped {
    NCLRRegistryBrowserController *vc = [NCLRRegistryBrowserController new];
    vc.pageTitle = (self.directoryName && [self.directoryName isEqualToString:@"shaderpacks"]) ? @"Shader registry" : @"Pack registry";
    vc.targetDirectory = self.directoryName ?: @"resourcepacks";
    if (self.directoryName && [self.directoryName isEqualToString:@"shaderpacks"]) {
        vc.kindFilter = @[@"shader", @"shaderpack"];
    } else {
        vc.kindFilter = @[@"resourcepack"];
    }
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)importTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil || ![self acceptsURL:url]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"导入失败")
                                                                       message:[NSString stringWithFormat:NCLRL(@"只接受这些格式：%@"),
                                                                                 [self.extensions componentsJoinedByString:@", "]]
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *destination = [self.directoryPath stringByAppendingPathComponent:url.lastPathComponent];
    [[NSFileManager defaultManager] removeItemAtPath:destination error:nil];
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url
                                                     toURL:[NSURL fileURLWithPath:destination]
                                                     error:&error];
    if (scoped) {
        [url stopAccessingSecurityScopedResource];
    }
    if (!ok) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"导入失败")
                                                                       message:error.localizedDescription ?: NCLRL(@"无法复制文件")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (self.onDataChanged) self.onDataChanged();
}
@end

@interface NCLRCommunitySessionDelegate : NSObject <NSURLSessionTaskDelegate>
@end

@implementation NCLRCommunitySessionDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
              completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

static NSString *NCLRCommunityAPI(NSString *input) {
    NSURLComponents *parts = [NSURLComponents componentsWithString:
        [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
    if (![parts.scheme.lowercaseString isEqual:@"https"] || !parts.host.length ||
        parts.user || parts.password || parts.query || parts.fragment ||
        [parts.percentEncodedPath containsString:@"%5C"] || [parts.path containsString:@"\\"]) return nil;
    parts.scheme = @"https";
    parts.host = parts.host.lowercaseString;
    if ([parts.port isEqual:@443]) parts.port = nil;
    NSString *api = parts.URL.absoluteString;
    while ([api hasSuffix:@"/"]) api = [api substringToIndex:api.length - 1];
    return api;
}

static void NCLRCommunityRequest(NSString *api, NSString *action, NSDictionary *body,
                                  void (^completion)(NSInteger, NSDictionary *)) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/authserver/%@", api, action]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 20;
    config.timeoutIntervalForResource = 30;
    config.URLCredentialStorage = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config
        delegate:[[NCLRCommunitySessionDelegate alloc] init] delegateQueue:nil];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = error ? 0 : [(NSHTTPURLResponse *)response statusCode];
        id result = status == 200 && data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(status, [result isKindOfClass:NSDictionary.class] ? result : nil);
        });
    }] resume];
    [session finishTasksAndInvalidate];
}

static NSString *NCLRAccountKind(NSDictionary *account) {
    if ([account[@"type"] isEqual:@"msa"]) return NCLRL(@"Microsoft 正版");
    if ([account[@"type"] isEqual:@"offline"]) return NCLRL(@"离线 · 本机");
    NSString *host = [NSURL URLWithString:account[@"api"]].host;
    return host.length ? [NCLRL(@"第三方 · ") stringByAppendingString:host] : NCLRL(@"第三方");
}

static NSURL *NCLRPreviewTextureURL(id value, BOOL microsoft) {
    NSString *source = NCLRString(value);
    NSURLComponents *parts = source.length ? [NSURLComponents componentsWithString:source] : nil;
    if (!parts.host.length || parts.user || parts.password) return nil;
    if (microsoft) {
        if (![parts.host.lowercaseString isEqual:@"textures.minecraft.net"] ||
            ![parts.path hasPrefix:@"/texture/"] || parts.port) return nil;
        parts.scheme = @"https";
    }
    return [parts.scheme.lowercaseString isEqual:@"https"] ? parts.URL : nil;
}

static NSCache<NSString *, NSDictionary *> *NCLRAccountPreviewCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 24; });
    return cache;
}

typedef void (^NCLRAccountPreview)(UIImage *skin, UIImage *cape, BOOL slim);

static void NCLRDownloadPreviewPNG(NSURL *url, void (^completion)(UIImage *)) {
    if (!url) { completion(nil); return; }
    NSURLRequest *request = [NSURLRequest requestWithURL:url
        cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:10];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:
        ^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        UIImage *image = !error && status == 200 && data.length <= 2 * 1024 * 1024 &&
            [response.URL.scheme.lowercaseString isEqual:@"https"] ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
    }] resume];
}

static void NCLRLoadAccountPreview(NSDictionary *account, NCLRAccountPreview display) {
    if (!account) { display(nil, nil, NO); return; }
    UIImage *steve = [UIImage imageWithContentsOfFile:NCLROfflineSkinPath(nil) ?: @""];
    if ([account[@"type"] isEqual:@"offline"]) {
        NSString *path = NCLROfflineSkinPath(account);
        UIImage *skin = [UIImage imageWithContentsOfFile:path ?: @""];
        UIImage *cape = [UIImage imageWithContentsOfFile:NCLRString(account[@"cape"]) ?: @""];
        display(skin ?: steve, cape, [NCLRString(account[@"skin"]) length] && [account[@"slim"] boolValue]);
        return;
    }
    NSString *key = account[@"key"];
    BOOL microsoft = [account[@"type"] isEqual:@"msa"];
    NSString *uuid = account[@"uuid"];
    UIImage *local = microsoft ? [UIImage imageWithContentsOfFile:NCLRTextureCache(uuid, @"skin.png") ?: @""] : nil;
    UIImage *localCape = local ? [UIImage imageWithContentsOfFile:NCLRTextureCache(uuid, @"cape.png") ?: @""] : nil;
    NSDictionary *skinInfo = local ? NCLRActiveTexture(NCLRReadAppearance(uuid), @"skins") : nil;
    if (local && skinInfo) {
        display(local, localCape, [skinInfo[@"variant"] isEqual:@"slim"]);
        return;
    }
    NSDictionary *preview = [NCLRAccountPreviewCache() objectForKey:key];
    if (preview) {
        display(preview[@"skin"], preview[@"cape"], [preview[@"slim"] boolValue]);
        return;
    }
    display(local ?: steve, localCape, NO);
    NSString *base = microsoft ? @"https://sessionserver.mojang.com" : NCLRCommunityAPI(account[@"api"]);
    if (!base.length || !NCLRCanonicalUUID(uuid)) return;
    NSString *route = microsoft ? @"/session/minecraft/profile/" : @"/sessionserver/session/minecraft/profile/";
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@%@", base, route, uuid]];
    NSURLRequest *request = [NSURLRequest requestWithURL:url
        cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:10];

    // The sidebar and the wardrobe can request the same profile on the same run loop.
    static NSMutableDictionary<NSString *, NSMutableArray *> *inFlight;
    if (!inFlight) inFlight = [NSMutableDictionary new];
    if (inFlight[key]) { [inFlight[key] addObject:[display copy]]; return; }
    inFlight[key] = [NSMutableArray arrayWithObject:[display copy]];
    void (^finish)(UIImage *, UIImage *, BOOL) = ^(UIImage *skin, UIImage *cape, BOOL slim) {
        NSArray *listeners = [inFlight[key] copy];
        [inFlight removeObjectForKey:key];
        if (!skin) return;
        NSMutableDictionary *value = [@{@"skin": skin, @"slim": @(slim)} mutableCopy];
        value[@"cape"] = cape;
        [NCLRAccountPreviewCache() setObject:value forKey:key];
        for (NCLRAccountPreview listener in listeners) listener(skin, cape, slim);
    };
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:
        ^(NSData *data, NSURLResponse *response, NSError *error) {
        id profile = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data.length && data.length <= 256 * 1024
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id properties = [profile isKindOfClass:NSDictionary.class] ? profile[@"properties"] : nil;
        NSDictionary *textures = nil;
        if ([properties isKindOfClass:NSArray.class]) {
            for (id entry in properties) {
                if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"name"] isEqual:@"textures"]) continue;
                NSString *encoded = NCLRString(entry[@"value"]);
                NSData *decoded = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil;
                id payload = decoded ? [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil] : nil;
                id map = [payload isKindOfClass:NSDictionary.class] ? payload[@"textures"] : nil;
                if ([map isKindOfClass:NSDictionary.class]) textures = map;
                break;
            }
        }
        id skin = [textures[@"SKIN"] isKindOfClass:NSDictionary.class] ? textures[@"SKIN"] : nil;
        id cape = [textures[@"CAPE"] isKindOfClass:NSDictionary.class] ? textures[@"CAPE"] : nil;
        id metadata = [skin[@"metadata"] isKindOfClass:NSDictionary.class] ? skin[@"metadata"] : nil;
        BOOL slim = [metadata[@"model"] isEqual:@"slim"];
        NSURL *skinURL = NCLRPreviewTextureURL(skin[@"url"], microsoft);
        NSURL *capeURL = NCLRPreviewTextureURL(cape[@"url"], microsoft);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!skinURL) { finish(nil, nil, NO); return; }
            dispatch_group_t downloads = dispatch_group_create();
            __block UIImage *skinImage = nil, *capeImage = nil;
            dispatch_group_enter(downloads);
            NCLRDownloadPreviewPNG(skinURL, ^(UIImage *image) { skinImage = image; dispatch_group_leave(downloads); });
            dispatch_group_enter(downloads);
            NCLRDownloadPreviewPNG(capeURL, ^(UIImage *image) { capeImage = image; dispatch_group_leave(downloads); });
            dispatch_group_notify(downloads, dispatch_get_main_queue(), ^{ finish(skinImage, capeImage, slim); });
        });
    }] resume];
}

@interface NCLRAccountWardrobePreview : NCLRPlayerStage
@end

@implementation NCLRAccountWardrobePreview
- (void)didMoveToWindow {
    [super didMoveToWindow];
    self.playing = NO;
}
@end

static NCLRAccountPalette *NCLRLauncherAccountPalette(void) {
    return [[NCLRAccountPalette alloc] initWithCanvas:NCLRCanvas() surface:NCLRSurface()
        accent:NCLRAccent() foreground:NCLRSidebarSelectedForeground() secondary:NCLRSidebarUnselectedForeground()];
}

@interface NCLRAccountController : NCLRPageController <UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
@property (nonatomic, copy) NSDictionary *detailAccount;
@property (nonatomic, strong) NCLRAccountWardrobeController *wardrobe;
@property (nonatomic, copy) dispatch_block_t onReturnToLauncher;
@property (nonatomic, strong) NCLRAccountSheetController *nativeAccountSheet;
@property (nonatomic, copy) NSString *revealAccountKey;
@property (nonatomic, copy) void (^skinPicked)(NSData *, NSString *);
@property (nonatomic, copy) NSString *sheetPage;
@property (nonatomic, strong) NSData *draftSkin;
@property (nonatomic, strong) NSData *draftCape;
@property (nonatomic, copy) NSString *draftSkinName;
@property (nonatomic, copy) NSString *draftCapeName;
@property (nonatomic) BOOL draftSlim;
@property (nonatomic, copy) void (^premiumContinuation)(void);
@property (nonatomic, copy) NSArray<NSDictionary *> *availableRoles;
@property (nonatomic, copy) NSString *roleToken;
@property (nonatomic, copy) NSString *roleClientToken;
@property (nonatomic, copy) NSString *roleAPI;
- (void)loginMicrosoftThen:(void (^)(void))next;
- (void)showCommunityLogin:(NSString *)api;
- (void)createOfflineAccount;
- (void)showSettingsForAccount:(NSDictionary *)profile;
@end

@implementation NCLRAccountController
- (void)viewDidLoad {
    [super viewDidLoad];
    __weak typeof(self) weakSelf = self;
    self.wardrobe = [[NCLRAccountWardrobeController alloc] initWithPalette:NCLRLauncherAccountPalette()
        actionHandler:^(NSString *action, NSDictionary *values) {
        [weakSelf handleWardrobeAction:action values:values];
    }];
    [self addChildViewController:self.wardrobe];
    UIView *wardrobeView = self.wardrobe.view;
    wardrobeView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:wardrobeView];
    [NSLayoutConstraint activateConstraints:@[
        [wardrobeView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [wardrobeView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [wardrobeView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [wardrobeView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self.wardrobe didMoveToParentViewController:self];
    self.revealAccountKey = NCLRAuth.shared.selectedAccount[@"key"];
    [self renderAccounts];
}

- (void)handleWardrobeAction:(NSString *)action values:(NSDictionary *)values {
    if (self.nativeAccountSheet) return;
    __weak typeof(self) weakSelf = self;
    if ([action isEqual:@"returnToLauncher"]) {
        if (self.onReturnToLauncher) self.onReturnToLauncher();
    } else if ([action isEqual:@"microsoft"]) {
        [self showMicrosoftLogin];
    } else if ([action isEqual:@"community"]) {
        [self requireMicrosoftThen:^{ [weakSelf showCommunityLogin:nil]; }];
    } else if ([action isEqual:@"offline"]) {
        [self requireMicrosoftThen:^{ [weakSelf createOfflineAccount]; }];
    } else if ([action isEqual:@"settings"] || [action isEqual:@"use"]) {
        for (NSDictionary *profile in NCLRAuth.shared.accounts) {
            if (![profile[@"key"] isEqual:values[@"key"]]) continue;
            if ([action isEqual:@"settings"]) [self showSettingsForAccount:profile];
            else [self useAccount:profile];
            break;
        }
    }
}

- (void)renderAccounts {
    NCLRAuth *auth = NCLRAuth.shared;
    NSArray<NSDictionary *> *accounts = auth.accounts;
    NSDictionary *selected = auth.selectedAccount;
    BOOL alternatives = auth.canUseAlternativeAccounts;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithCapacity:accounts.count];
    for (NSDictionary *profile in accounts) {
        BOOL offline = [profile[@"type"] isEqual:@"offline"];
        BOOL microsoft = [profile[@"type"] isEqual:@"msa"];
        NSString *token = offline ? nil : NCLRReadAccountSecret(profile[@"key"]);
        BOOL active = [selected[@"key"] isEqual:profile[@"key"]];
        BOOL locked = !microsoft && !alternatives;
        BOOL expired = !offline && (!token.length || NCLRTokenExpired(token));
        NSString *status = locked ? NCLRL(@"需正版") : expired ? NCLRL(@"重新登录") : active ? NCLRL(@"使用中") : NCLRL(@"使用");
        NCLRAccountWardrobePreview *preview = [[NCLRAccountWardrobePreview alloc] initWithFrame:CGRectZero];
        preview.userInteractionEnabled = NO;
        preview.isAccessibilityElement = NO;
        [entries addObject:@{@"key": profile[@"key"], @"name": profile[@"name"], @"kind": NCLRAccountKind(profile),
            @"status": status, @"inUse": @(active && !locked && !expired), @"preview": preview}];
    }
    [self.wardrobe showAccounts:entries revealKey:self.revealAccountKey];
    self.revealAccountKey = nil;
    __weak NCLRAccountWardrobeController *wardrobe = self.wardrobe;
    [accounts enumerateObjectsUsingBlock:^(NSDictionary *profile, NSUInteger index, BOOL *stop) {
        NSString *key = profile[@"key"];
        __weak NCLRPlayerStage *preview = entries[index][@"preview"];
        NCLRLoadAccountPreview(profile, ^(UIImage *skin, UIImage *cape, BOOL slim) {
            NCLRPlayerStage *stage = preview;
            if (!stage) return;
            [stage showSkin:skin cape:cape slim:slim];
            UIImage *avatar = NCLRSkinHeadImage(skin);
            if (avatar) [wardrobe showAvatar:avatar forAccountKey:key preview:stage];
        });
    }];
}

- (void)clearPendingRoles {
    self.availableRoles = nil;
    self.roleToken = nil;
    self.roleClientToken = nil;
    self.roleAPI = nil;
}

- (void)clearAccountFlow {
    self.detailAccount = nil;
    self.skinPicked = nil;
    self.premiumContinuation = nil;
    self.sheetPage = nil;
    self.draftSkin = nil;
    self.draftCape = nil;
    self.draftSkinName = nil;
    self.draftCapeName = nil;
    self.draftSlim = NO;
    [self clearPendingRoles];
    self.nativeAccountSheet = nil;
}

- (void)closeAccountFlow {
    NCLRAccountSheetController *sheet = self.nativeAccountSheet;
    if (!sheet || sheet.isModalInPresentation || sheet.isBeingDismissed) return;
    [sheet.view endEditing:YES];
    __weak typeof(self) weakSelf = self;
    [sheet dismissViewControllerAnimated:YES completion:^{
        if (weakSelf.nativeAccountSheet == sheet) [weakSelf clearAccountFlow];
    }];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    if (presentationController.presentedViewController == self.nativeAccountSheet) [self clearAccountFlow];
}

- (void)showSheet:(NSString *)page values:(NSDictionary *)values {
    NCLRAccountSheetController *sheet = self.nativeAccountSheet;
    BOOL shouldPresent = sheet == nil;
    if (shouldPresent) {
        __weak typeof(self) weakSelf = self;
        sheet = [[NCLRAccountSheetController alloc] initWithPalette:NCLRLauncherAccountPalette()
            actionHandler:^(NSString *action, NSDictionary *payload) {
            [weakSelf handleSheetAction:action values:payload];
        }];
        sheet.modalPresentationStyle = UIModalPresentationPageSheet;
        sheet.presentationController.delegate = self;
        self.nativeAccountSheet = sheet;
    }
    if ([self.sheetPage isEqual:@"roles"] && ![page isEqual:@"roles"]) [self clearPendingRoles];
    self.sheetPage = page;
    [sheet showPage:page values:values];
    if (shouldPresent) [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showAccountMessage:(NSString *)message {
    [self.nativeAccountSheet showMessage:message error:YES];
}

- (void)requireMicrosoftThen:(void (^)(void))next {
    if (NCLRAuth.shared.canUseAlternativeAccounts) { next(); return; }
    self.premiumContinuation = next;
    [self showSheet:@"required" values:@{@"detail": NCLRMicrosoftRequiredMessage()}];
}

- (void)showMicrosoftLogin {
    [self showSheet:@"microsoft" values:@{}];
}

- (void)showCommunityLogin:(NSString *)api {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"NCLRLastCommunityAPI"];
    [self showSheet:@"community" values:@{@"api": api ?: saved ?: @""}];
}

- (void)createOfflineAccount {
    self.draftSkin = nil;
    self.draftCape = nil;
    self.draftSkinName = nil;
    self.draftCapeName = nil;
    self.draftSlim = NO;
    [self renderOfflineDraft];
}

- (void)renderOfflineDraft {
    UIImage *skin = self.draftSkin ? [UIImage imageWithData:self.draftSkin] : nil;
    [self showSheet:@"offline" values:@{
        @"skin": self.draftSkinName ?: NCLRL(@"史蒂夫"),
        @"cape": self.draftCapeName ?: NCLRL(@"无"), @"hasSkin": @(self.draftSkin != nil), @"hasCape": @(self.draftCape != nil),
        @"slim": @(self.draftSlim), @"canEditModel": @(self.draftSkin && CGImageGetHeight(skin.CGImage) == 64),
    }];
}

- (void)showSettingsForAccount:(NSDictionary *)profile {
    if (self.nativeAccountSheet) return;
    self.detailAccount = profile;
    [self renderSettings];
}

- (void)renderSettings {
    NSDictionary *profile = self.detailAccount;
    if (!profile) return;
    NSString *type = profile[@"type"];
    BOOL offline = [type isEqual:@"offline"];
    BOOL premium = [type isEqual:@"msa"];
    NSString *token = premium ? NCLRReadAccountSecret(profile[@"key"]) : nil;
    BOOL available = offline ? NCLRAuth.shared.canUseAlternativeAccounts : token.length && !NCLRTokenExpired(token);
    NSString *custom = NCLRString(profile[@"skin"]);
    NSDictionary *chosen = offline ? NCLRSkinWithId(custom.lastPathComponent) : NCLRActiveSkin();
    BOOL slim = offline ? custom.length && [profile[@"slim"] boolValue] : NCLRSkinIsSlim(chosen);
    NSString *skinName = offline && !custom.length ? NCLRL(@"史蒂夫")
        : NCLRL(NCLRString(chosen[@"name"]) ?: @"当前皮肤");
    NSString *cape = NCLRString(profile[@"cape"]);
    NSString *path = offline ? custom : NCLRSkinPath(chosen);
    UIImage *chosenTexture = path.length ? [UIImage imageWithContentsOfFile:path] : nil;
    BOOL modern = chosenTexture && CGImageGetHeight(chosenTexture.CGImage) == 64;
    [self showSheet:@"settings" values:@{
        @"title": profile[@"name"], @"detail": NCLRAccountKind(profile),
        @"skin": skinName, @"cape": cape.length ? NCLRL(@"已应用披风") : NCLRL(@"无"),
        @"editableSkin": @(offline || premium), @"canEdit": @(available), @"canEditModel": @(available && modern),
        @"offline": @(offline), @"hasSkin": @(custom.length > 0), @"hasCape": @(cape.length > 0),
        @"slim": @(slim),
    }];
}

- (void)handleSheetAction:(NSString *)action values:(NSDictionary *)values {
    __weak typeof(self) weakSelf = self;
    if (self.nativeAccountSheet.isModalInPresentation || self.nativeAccountSheet.isBeingDismissed) return;
    if ([action isEqual:@"close"]) [self closeAccountFlow];
    else if ([action isEqual:@"returned"]) {
        if ([self.sheetPage isEqual:@"roles"]) [self clearPendingRoles];
        self.premiumContinuation = nil;
        self.sheetPage = NCLRString(values[@"page"]);
        if ([self.sheetPage isEqual:@"settings"]) [self renderSettings];
    } else if ([action isEqual:@"microsoftStart"]) {
        [self loginMicrosoftThen:self.premiumContinuation];
    } else if ([action isEqual:@"create"]) {
        NSString *player = [NCLRString(values[@"player"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!NCLRIsValidPlayerName(player)) {
            [self showAccountMessage:NCLRL(@"玩家名可使用 1–16 个字母、数字或下划线。")];
            return;
        }
        [self requireMicrosoftThen:^{
            if ([weakSelf.sheetPage isEqual:@"required"]) [weakSelf renderOfflineDraft];
            [weakSelf createOfflinePlayer:player skinData:weakSelf.draftSkin filename:weakSelf.draftSkinName
                                      slim:weakSelf.draftSlim capeData:weakSelf.draftCape];
        }];
    } else if ([action isEqual:@"communityStart"]) {
        NSString *api = NCLRCommunityAPI(NCLRString(values[@"api"]));
        NSString *name = [NCLRString(values[@"user"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *password = NCLRString(values[@"password"]);
        if (!api) { [self showAccountMessage:NCLRL(@"请填写有效的 HTTPS 认证地址。")]; return; }
        if (!name.length || !password.length) { [self showAccountMessage:NCLRL(@"请填写该服务的账号和密码。")]; return; }
        [self requireMicrosoftThen:^{
            if ([weakSelf.sheetPage isEqual:@"required"]) [weakSelf showCommunityLogin:api];
            [weakSelf authenticateCommunity:api username:name password:password];
        }];
    } else if ([action isEqual:@"role"]) {
        NSUInteger index = [values[@"index"] unsignedIntegerValue];
        if (index < self.availableRoles.count) {
            [self bindCommunityPlayer:self.availableRoles[index] api:self.roleAPI
                                token:self.roleToken clientToken:self.roleClientToken];
        }
    } else if ([action isEqual:@"relogin"]) [self reloginDetail];
    else if ([action isEqual:@"removeConfirmed"]) {
        if ([NCLRAuth.shared removeAccount:self.detailAccount]) { [self closeAccountFlow]; [self renderAccounts]; }
        else [self showAccountMessage:NCLRL(@"无法移除此账号，请稍后重试。")];
    } else {
        [self editSheetTexture:action values:values];
    }
}

- (void)editSheetTexture:(NSString *)action values:(NSDictionary *)values {
    BOOL draft = [self.sheetPage isEqual:@"offline"];
    BOOL cape = [action isEqual:@"pickCape"] || [action isEqual:@"clearCape"];
    __weak typeof(self) weakSelf = self;
    if ([action isEqual:@"pickSkin"] || [action isEqual:@"pickCape"]) {
        [self pickAccountTexture:^(NSData *data, NSString *name) {
            BOOL valid = NCLRSkinPngIsValid(data);
            NSUInteger height = valid ? CGImageGetHeight([UIImage imageWithData:data].CGImage) : 0;
            if (!valid || (cape && height != 32)) {
                [weakSelf showAccountMessage:cape ? NCLRL(@"披风须为 64×32 的 PNG。") : NCLRL(@"皮肤须为 64×64 或 64×32 的 PNG。")];
                return;
            }
            [weakSelf.nativeAccountSheet showMessage:nil error:NO];
            if (!draft) {
                if (cape) [weakSelf saveDetailCape:data]; else [weakSelf saveDetailSkin:data name:name];
            } else {
                if (cape) {
                    weakSelf.draftCape = data;
                    weakSelf.draftCapeName = name;
                } else {
                    weakSelf.draftSkin = data;
                    weakSelf.draftSkinName = name;
                    if (height == 32) weakSelf.draftSlim = NO;
                }
                [weakSelf renderOfflineDraft];
            }
        }];
    } else if ([action isEqual:@"clearSkin"] || [action isEqual:@"clearCape"]) {
        if (!draft) {
            if (cape) [self saveDetailCape:nil]; else [self updateOfflineSkinPath:nil slim:NO];
        } else {
            if (cape) { self.draftCape = nil; self.draftCapeName = nil; }
            else { self.draftSkin = nil; self.draftSkinName = nil; self.draftSlim = NO; }
            [self renderOfflineDraft];
        }
    } else if ([action isEqual:@"model"]) {
        BOOL slim = [values[@"slim"] boolValue];
        if (draft) {
            self.draftSlim = slim;
            [self renderOfflineDraft];
        } else if ([self.detailAccount[@"type"] isEqual:@"offline"]) {
            [self updateOfflineSkinPath:self.detailAccount[@"skin"] slim:slim];
        } else {
            NSString *identifier = NCLRActiveSkin()[@"id"];
            if (identifier.length && NCLRUpdateSkinVariant(identifier, slim)) [self applyActiveSkin];
        }
    }
}

- (void)createOfflinePlayer:(NSString *)name skinData:(NSData *)data filename:(NSString *)filename
                        slim:(BOOL)slim capeData:(NSData *)capeData {
    NSDictionary *skin = data ? NCLRWriteImportedSkin(data, filename, slim) : nil;
    NSDictionary *cape = capeData ? NCLRWriteImportedSkin(capeData, @"披风", NO) : nil;
    if ((data && !skin) || (capeData && !cape) || ![self saveOfflineAccount:name skin:skin cape:NCLRSkinPath(cape)]) {
        if (skin) [NSFileManager.defaultManager removeItemAtPath:NCLRSkinPath(skin) error:nil];
        if (cape) [NSFileManager.defaultManager removeItemAtPath:NCLRSkinPath(cape) error:nil];
        [self showAccountMessage:NCLRL(@"无法保存离线账号或材质，请重试。")];
    }
}

- (BOOL)saveOfflineAccount:(NSString *)name skin:(NSDictionary *)skin cape:(NSString *)cape {
    NSMutableDictionary *profile = nil;
    for (NSDictionary *entry in NCLROfflineProfiles()) {
        if ([entry[@"name"] isEqual:name]) {
            profile = [entry mutableCopy];
            break;
        }
    }
    if (!profile) {
        profile = [@{@"name": name, @"uuid": NCLROfflineUUID(name),
                     @"file": [NSString stringWithFormat:@"nclr-%@.json", NSUUID.UUID.UUIDString.lowercaseString]} mutableCopy];
    }
    profile[@"cape"] = cape ?: @"";
    if (!NCLRSaveOfflineProfile(profile, NCLRSkinPath(skin), NCLRSkinIsSlim(skin))) return NO;
    if (skin) NCLRRegisterImportedSkin(skin, NO);
    [self activateAccount:NCLRTypedOfflineAccount(profile)];
    return YES;
}

- (void)activateAccount:(NSDictionary *)profile {
    [NCLRAuth.shared selectAccount:profile];
    self.revealAccountKey = profile[@"key"];
    [self renderAccounts];
    [self closeAccountFlow];
}

- (void)useAccount:(NSDictionary *)profile {
    if ([profile[@"type"] isEqual:@"msa"]) {
        NSString *token = NCLRReadAccountSecret(profile[@"key"]);
        if (!token.length || NCLRTokenExpired(token)) [self showMicrosoftLogin];
        else [self activateAccount:profile];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self requireMicrosoftThen:^{
        NSString *token = NCLRReadAccountSecret(profile[@"key"]);
        if ([profile[@"type"] isEqual:@"yggdrasil"] && (!token.length || NCLRTokenExpired(token))) {
            [weakSelf showCommunityLogin:profile[@"api"]];
        } else {
            [weakSelf activateAccount:profile];
        }
    }];
}

- (void)reloginDetail {
    if ([self.detailAccount[@"type"] isEqual:@"msa"]) {
        [self showMicrosoftLogin];
    } else {
        NSString *api = self.detailAccount[@"api"];
        __weak typeof(self) weakSelf = self;
        [self requireMicrosoftThen:^{ [weakSelf showCommunityLogin:api]; }];
    }
}

- (void)authenticateCommunity:(NSString *)api username:(NSString *)username password:(NSString *)password {
    [self showLoginProgress:NCLRL(@"正在登录第三方服务…")];
    NSString *clientToken = NSUUID.UUID.UUIDString.lowercaseString;
    NCLRCommunityRequest(api, @"authenticate", @{
        @"username": username, @"password": password, @"clientToken": clientToken,
        @"agent": @{@"name": @"Minecraft", @"version": @1},
    }, ^(NSInteger status, NSDictionary *result) {
        [self hideLoginProgress];
        NSString *token = NCLRString(result[@"accessToken"]);
        if (status != 200 || !token.length) {
            [self showAccountMessage:status == 401 || status == 403 ? NCLRL(@"第三方服务拒绝了登录，请检查账号和密码。")
                                                                      : NCLRL(@"第三方服务未能完成登录，请检查地址和网络。")];
            return;
        }
        NSDictionary *profile = [result[@"selectedProfile"] isKindOfClass:NSDictionary.class] ? result[@"selectedProfile"] : nil;
        if (profile) {
            [self saveCommunityAccount:api player:profile token:token];
            return;
        }
        NSArray *players = [result[@"availableProfiles"] isKindOfClass:NSArray.class] ? result[@"availableProfiles"] : @[];
        NSString *issuedClient = NCLRString(result[@"clientToken"]) ?: clientToken;
        NSMutableArray *roles = [NSMutableArray array];
        NSMutableArray *titles = [NSMutableArray array];
        for (id candidate in players) {
            if (![candidate isKindOfClass:NSDictionary.class]) continue;
            NSString *name = NCLRString(candidate[@"name"]);
            NSString *uuid = NCLRCanonicalUUID(candidate[@"id"]);
            if (!NCLRIsValidPlayerName(name) || !uuid) continue;
            [roles addObject:@{@"name": name, @"id": uuid}];
            [titles addObject:name];
        }
        if (!roles.count) {
            [self showAccountMessage:NCLRL(@"这个第三方账号还没有可用的 Minecraft 角色。")];
            return;
        }
        self.availableRoles = roles;
        self.roleAPI = api;
        self.roleToken = token;
        self.roleClientToken = issuedClient;
        [self showSheet:@"roles" values:@{@"roles": titles}];
    });
}

- (void)bindCommunityPlayer:(NSDictionary *)profile api:(NSString *)api token:(NSString *)token clientToken:(NSString *)clientToken {
    if (!NCLRAuth.shared.canUseAlternativeAccounts) {
        [self showCommunityLogin:api];
        return;
    }
    [self showLoginProgress:NCLRL(@"正在绑定游戏角色…")];
    NCLRCommunityRequest(api, @"refresh", @{@"accessToken": token, @"clientToken": clientToken,
        @"selectedProfile": profile}, ^(NSInteger status, NSDictionary *result) {
        [self hideLoginProgress];
        NSDictionary *selected = [result[@"selectedProfile"] isKindOfClass:NSDictionary.class] ? result[@"selectedProfile"] : nil;
        NSString *fresh = NCLRString(result[@"accessToken"]);
        if (status != 200 || !fresh.length || ![NCLRCanonicalUUID(selected[@"id"]) isEqual:profile[@"id"]]) {
            [self showAccountMessage:NCLRL(@"第三方服务无法绑定所选角色，请重新登录。")];
            return;
        }
        [self saveCommunityAccount:api player:selected token:fresh];
    });
}

- (void)saveCommunityAccount:(NSString *)api player:(NSDictionary *)player token:(NSString *)token {
    if (!NCLRAuth.shared.canUseAlternativeAccounts) {
        [self showCommunityLogin:api];
        return;
    }
    NSString *name = NCLRString(player[@"name"]);
    NSString *uuid = NCLRCanonicalUUID(player[@"id"]);
    if (!NCLRIsValidPlayerName(name) || !uuid) {
        [self showAccountMessage:NCLRL(@"第三方服务返回的角色资料无效。")];
        return;
    }
    NSString *key = NCLRAccountID(@"yggdrasil", [NSString stringWithFormat:@"%@|%@", api, uuid]);
    if (!NCLRWriteAccountSecret(key, token)) {
        [self showAccountMessage:NCLRL(@"无法保存第三方登录凭据。")];
        return;
    }
    NSDictionary *account = @{@"key": key, @"type": @"yggdrasil", @"name": name, @"uuid": uuid, @"api": api};
    NCLRSetOnlineAccount(key, account);
    [NSUserDefaults.standardUserDefaults setObject:api forKey:@"NCLRLastCommunityAPI"];
    [self activateAccount:account];
}

- (void)pickAccountTexture:(void (^)(NSData *, NSString *))completion {
    UIViewController *presenter = self.nativeAccountSheet;
    if (!presenter || presenter.presentedViewController) return;
    self.skinPicked = completion;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypePNG] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [presenter presentViewController:picker animated:YES completion:nil];
}

- (void)applyActiveSkin {
    NSDictionary *account = self.detailAccount;
    __weak NCLRAccountSheetController *settingsSheet = self.nativeAccountSheet;
    NSDictionary *skin = NCLRActiveSkin();
    NSString *path = NCLRSkinPath(skin);
    NSData *png = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (png.length == 0) {
        [self showSkinMessage:NCLRL(@"先导入一个皮肤再应用。")];
        return;
    }
    [NCLRAuth.shared uploadSkinData:png variant:(NCLRSkinIsSlim(skin) ? @"slim" : @"classic")
                            token:NCLRReadAccountSecret(account[@"key"]) completion:^(NSString *error) {
        BOOL showingSettings = settingsSheet && settingsSheet == self.nativeAccountSheet &&
            [self.sheetPage isEqual:@"settings"] && [self.detailAccount[@"key"] isEqual:account[@"key"]];
        if (error.length > 0) {
            if (showingSettings) [self showSkinMessage:error];
            return;
        }
        NCLRCacheSkinForPremium(account[@"uuid"], skin);
        [NCLRAccountPreviewCache() removeObjectForKey:account[@"key"]];
        [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:self];
        [self renderAccounts];
        if (showingSettings) {
            [self renderSettings];
            [settingsSheet showMessage:NCLRL(@"已同步到 Microsoft 账号。") error:NO];
        }
    }];
}

- (void)resetOfflineSkin {
    [self updateOfflineSkinPath:nil slim:NO];
}

- (BOOL)updateOfflineSkinPath:(NSString *)path slim:(BOOL)slim {
    if (!NCLRAuth.shared.canUseAlternativeAccounts) {
        [self showSkinMessage:NCLRMicrosoftRequiredMessage()];
        return NO;
    }
    if (!NCLRSaveOfflineProfile(self.detailAccount, path, slim)) {
        [self showSkinMessage:NCLRL(@"无法保存离线账号的皮肤。")];
        return NO;
    }
    NSMutableDictionary *updated = [self.detailAccount mutableCopy];
    updated[@"skin"] = path ?: @"";
    updated[@"slim"] = @(slim);
    self.detailAccount = updated;
    [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:self];
    [self renderAccounts];
    [self renderSettings];
    return YES;
}

- (void)saveDetailCape:(NSData *)data {
    if (data && (!NCLRSkinPngIsValid(data) || CGImageGetHeight([UIImage imageWithData:data].CGImage) != 32)) {
        [self showSkinMessage:NCLRL(@"披风须为 64×32 的 PNG。")];
        return;
    }
    if (!NCLRAuth.shared.canUseAlternativeAccounts) {
        [self showSkinMessage:NCLRMicrosoftRequiredMessage()];
        return;
    }
    NSDictionary *texture = data ? NCLRWriteImportedSkin(data, @"披风", NO) : nil;
    NSString *path = NCLRSkinPath(texture);
    NSMutableDictionary *profile = [self.detailAccount mutableCopy];
    profile[@"cape"] = path ?: @"";
    if ((data && !path) || !NCLRSaveOfflineProfile(profile, profile[@"skin"], [profile[@"slim"] boolValue])) {
        if (path) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        [self showSkinMessage:NCLRL(@"无法保存披风。")];
        return;
    }
    self.detailAccount = profile;
    [self renderAccounts];
    [self renderSettings];
}

- (void)showSkinMessage:(NSString *)message {
    [self showAccountMessage:message];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.skinPicked = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    void (^completion)(NSData *, NSString *) = self.skinPicked;
    self.skinPicked = nil;
    NSURL *url = urls.firstObject;
    if (!completion || !url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    completion(data, url.lastPathComponent.stringByDeletingPathExtension);
}

- (void)saveDetailSkin:(NSData *)data name:(NSString *)name {
    if (!NCLRSkinPngIsValid(data)) {
        [self showSkinMessage:NCLRL(@"皮肤须为 64×64 或 64×32 的 PNG。")];
        return;
    }
    BOOL offline = [self.detailAccount[@"type"] isEqual:@"offline"];
    BOOL previousSlim = offline ? [self.detailAccount[@"slim"] boolValue] : NCLRSkinIsSlim(NCLRActiveSkin());
    BOOL slim = previousSlim && CGImageGetHeight([UIImage imageWithData:data].CGImage) == 64;
    NSDictionary *skin = NCLRWriteImportedSkin(data, name, slim);
    if (!skin) {
        [self showSkinMessage:NCLRL(@"无法保存皮肤文件。")];
        return;
    }
    if (offline && ![self updateOfflineSkinPath:NCLRSkinPath(skin) slim:slim]) {
        [NSFileManager.defaultManager removeItemAtPath:NCLRSkinPath(skin) error:nil];
        return;
    }
    NCLRRegisterImportedSkin(skin, !offline);
    if (offline) [self renderSettings];
    else [self applyActiveSkin];
}

- (void)showLoginProgress:(NSString *)statusText {
    [self.nativeAccountSheet.view endEditing:YES];
    [self.nativeAccountSheet showMessage:nil error:NO];
    self.nativeAccountSheet.modalInPresentation = YES;
    [self.nativeAccountSheet showProgress:0.06 status:statusText];
}

- (void)updateLoginProgress:(CGFloat)fraction status:(NSString *)status {
    [self.nativeAccountSheet showProgress:MAX(0.02, MIN(1, fraction)) status:status];
}

- (void)hideLoginProgress {
    [self.nativeAccountSheet showProgress:0 status:nil];
    self.nativeAccountSheet.modalInPresentation = NO;
}

- (void)loginMicrosoftThen:(void (^)(void))next {
    NCLRAuth *auth = NCLRAuth.shared;
    NSDictionary *previous = auth.selectedAccount;
    if (NCLRStore.shared.clientId.length == 0) NCLRStore.shared.clientId = kNCLRDefaultClientID;
    __weak typeof(self) weakSelf = self;
    [self showLoginProgress:NCLRL(@"正在打开 Microsoft 登录页…")];
    auth.progressHandler = ^(CGFloat fraction, NSString *status) {
        [weakSelf updateLoginProgress:fraction status:status];
    };
    [auth startWithBrowserClientId:NCLRStore.shared.clientId presenter:self.nativeAccountSheet ?: self
        completion:^(NSString *token, NSString *name, NSString *error) {
        auth.progressHandler = nil;
        [weakSelf hideLoginProgress];
        if (error.length) {
            [weakSelf showAccountMessage:error];
            return;
        }
        if (!token.length) return;
        NSDictionary *account = auth.uuid ? NCLRSavedOnlineAccounts()[NCLRAccountID(@"msa", auth.uuid)] : nil;
        if (!account) return;
        if (next) {
            weakSelf.premiumContinuation = nil;
            if (previous) [auth selectAccount:previous];
            [weakSelf renderAccounts];
            next();
        } else {
            [weakSelf activateAccount:account];
        }
    }];
}
@end

@interface NCLRKeyPickerController : UIViewController
@property (nonatomic, copy) void (^onPick)(NSString *key);
+ (void)presentFrom:(UIViewController *)presenter
              title:(NSString *)title
             onPick:(void (^)(NSString *key))onPick;
@end

@implementation NCLRKeyPickerController

+ (void)presentFrom:(UIViewController *)presenter
              title:(NSString *)title
             onPick:(void (^)(NSString *key))onPick {
    NCLRKeyPickerController *picker = [[NCLRKeyPickerController alloc] init];
    picker.onPick = onPick;
    picker.title = title;
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:picker];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRColor(0.04, 0.04, 0.04, 1.0);
    self.navigationItem.title = self.title.length > 0 ? self.title : NCLRL(@"选择按键");
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:NCLRL(@"关闭")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(close)];
    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"Esc", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9"],
        @[@"Tab", @"Q", @"W", @"E", @"R", @"T", @"Y", @"U", @"I", @"O", @"P"],
        @[@"Shift", @"A", @"S", @"D", @"F", @"G", @"H", @"J", @"K", @"L"],
        @[@"Ctrl", @"Z", @"X", @"C", @"V", @"B", @"N", @"M"],
        @[@"键盘", @"Space", @"F1", @"F3", @"F5", @"F"],
        @[@"MouseLeft", @"MouseRight", @"MouseMiddle"],
    ];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 7.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    for (NSArray<NSString *> *row in rows) {
        UIStackView *line = [[UIStackView alloc] init];
        line.axis = UILayoutConstraintAxisHorizontal;
        line.spacing = 6.0;
        line.distribution = UIStackViewDistributionFillEqually;
        line.translatesAutoresizingMaskIntoConstraints = NO;
        for (NSString *name in row) {
            UIButton *key = [UIButton buttonWithType:UIButtonTypeSystem];
            [key setTitle:name forState:UIControlStateNormal];
            [key setTitleColor:NCLRColor(0.95, 0.95, 0.95, 1.0) forState:UIControlStateNormal];
            key.titleLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
            key.backgroundColor = NCLRRaisedSurface();
            key.layer.cornerRadius = 8.0;
            [key.heightAnchor constraintEqualToConstant:44.0].active = YES;
            [key addTarget:self action:@selector(pick:) forControlEvents:UIControlEventTouchUpInside];
            [line addArrangedSubview:key];
        }
        [stack addArrangedSubview:line];
    }
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12.0],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14.0],
    ]];
}

- (void)pick:(UIButton *)sender {
    NSString *key = [sender titleForState:UIControlStateNormal];
    if (self.onPick != nil) self.onPick(key);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface NCLRKeymapController : NCLRPageController <UIDocumentPickerDelegate>
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UILabel *sizeValue;
@property (nonatomic, strong) UIButton *menuToggle;
@property (nonatomic, strong) UIStackView *sizeRow;
@property (nonatomic, strong) UISegmentedControl *sizePresetControl;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UILabel *opacityValue;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UISwitch *dynamicSwitch;
@property (nonatomic, strong) UISegmentedControl *presetControl;
@property (nonatomic, strong) UISegmentedControl *styleControl;
@property (nonatomic, strong) UISwitch *leftHandedSwitch;
@property (nonatomic, strong) UISwitch *joystickSprintSwitch;
@property (nonatomic, strong) UISlider *sensitivitySlider;
@property (nonatomic, strong) UILabel *sensitivityValue;
@property (nonatomic, strong) UISlider *deadzoneSlider;
@property (nonatomic, strong) UILabel *deadzoneValue;
@property (nonatomic, strong) UISwitch *sprintButtonSwitch;
@property (nonatomic, strong) UISwitch *iconLabelsSwitch;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UISwitch *> *visibilitySwitches;
@property (nonatomic, strong) NSMutableArray<UIButton *> *keyButtons;
@property (nonatomic, strong) UIView *preview;
@property (nonatomic, strong) UIView *grid;
@property (nonatomic, strong) UIView *selection;
@property (nonatomic, strong) UIView *resizeHandle;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIButton *> *previewButtons;
@property (nonatomic, copy) NSString *selectedKey;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, strong) NSLayoutConstraint *previewHeight;
@property (nonatomic, strong) UIView *previewCard;
@property (nonatomic, strong) UIButton *canvasClose;
@property (nonatomic, strong) UIButton *undoTool;
@property (nonatomic, strong) UIButton *redoTool;
@property (nonatomic, strong) UIButton *gridTool;
@property (nonatomic, strong) UIView *touchSettings;
@property (nonatomic, strong) UIStackView *editorWorkspace;
@property (nonatomic, strong) UIView *editorInspector;
@property (nonatomic, strong) NSLayoutConstraint *inspectorWidth;
@property (nonatomic, strong) UILabel *canvasStatus;
@property (nonatomic, assign) BOOL canvasFullscreen;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *undoStack;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *redoStack;
@property (nonatomic, strong) NSDictionary *gestureStartPositions;
@property (nonatomic, strong) UILabel *keyEditTitle;
@property (nonatomic, strong) UISlider *keySizeSlider;
@property (nonatomic, strong) UISlider *keyWidthSlider;
@property (nonatomic, strong) UISegmentedControl *triggerControl;
@property (nonatomic, strong) UISwitch *swipeThroughSwitch;
@property (nonatomic, strong) UIButton *deleteKeyButton;
@property (nonatomic, strong) UISegmentedControl *layoutScreenControl;
@property (nonatomic, strong) UISlider *keyXSlider;
@property (nonatomic, strong) UISlider *keyYSlider;
@property (nonatomic, strong) UILabel *keyCoordinates;
@property (nonatomic, strong) UILabel *keySizeValue;
@property (nonatomic, strong) UILabel *keyWidthValue;
@property (nonatomic, strong) UISwitch *keyVisibleSwitch;
@end

#pragma mark - Crash analysis

/// The launcher's own handler records a signal number; a player cannot read
/// "signal 11", so it is spelled out here with the action that helps.
static NSString *NCLRSignalDescription(int number) {
    switch (number) {
        case SIGSEGV: return NCLRL(@"SIGSEGV · 非法内存访问");
        case SIGABRT: return NCLRL(@"SIGABRT · 断言失败或主动中止");
        case SIGBUS: return NCLRL(@"SIGBUS · 总线错误");
        case SIGILL: return NCLRL(@"SIGILL · 非法指令");
        case SIGFPE: return NCLRL(@"SIGFPE · 算术错误");
        case SIGSYS: return NCLRL(@"SIGSYS · 非法系统调用");
        default: return [NSString stringWithFormat:NCLRL(@"signal %d"), number];
    }
}

/// Reads what the last runs left in `Documents/ktan-startup.log` and explains
/// it. Local only: nothing is uploaded, and the log is never modified or
/// deleted from here.
@interface NCLRCrashAnalyzerController : UIViewController
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, copy) NSString *report;
@property (nonatomic, strong) UILabel *statusLabel;
- (void)reloadAnalysis;
- (void)copyReport;
- (void)closeTapped;
@end

@implementation NCLRCrashAnalyzerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    self.view.accessibilityIdentifier = @"ktan.crashAnalyzer";

    UILabel *title = [[UILabel alloc] init];
    title.text = NCLRL(@"崩溃分析");
    title.font = NCLRPixelFont(22, UIFontWeightBold);
    title.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:NCLRL(@"关闭") forState:UIControlStateNormal];
    close.accessibilityLabel = NCLRL(@"关闭崩溃分析");
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = NCLRPixelFont(11, UIFontWeightRegular);
    self.statusLabel.textColor = NCLRColor(0.62, 0.62, 0.62, 1.0);
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.scroll = [[UIScrollView alloc] init];
    self.scroll.alwaysBounceVertical = YES;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scroll];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 12.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];

    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8.0],
        [close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:18.0],
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:close.leadingAnchor constant:-8.0],
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10.0],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.leadingAnchor constant:18.0],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.trailingAnchor constant:-18.0],
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:8.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-28.0],
    ]];

    [self reloadAnalysis];
}

- (UILabel *)text:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = NCLRPixelFont(size, weight);
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadAnalysis {
    for (UIView *view in [self.stack.arrangedSubviews copy]) {
        [self.stack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    self.report = nil;
    self.statusLabel.text = nil;

    NSString *path = NCLRStartupLogPath();
    NSData *data = [NSData dataWithContentsOfFile:path];
    // The log is appended on every launch and never rotated, so a long-lived
    // install can hold megabytes. Analyse the tail only, starting on a line
    // boundary so the cut cannot split a UTF-8 character.
    BOOL truncated = NO;
    if (data.length > 512u * 1024u) {
        NSUInteger cut = data.length - 512u * 1024u;
        NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange found = [data rangeOfData:newline options:0
                                  range:NSMakeRange(cut, data.length - cut)];
        if (found.location != NSNotFound) {
            data = [data subdataWithRange:NSMakeRange(found.location + 1,
                                                      data.length - found.location - 1)];
            truncated = YES;
        }
    }
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (text.length == 0) {
        [self.stack addArrangedSubview:[self text:NCLRL(@"还没有启动日志：本机尚未记录到一次启动。请运行一次游戏，再回到这里查看。")
                                            size:13 weight:UIFontWeightRegular
                                           color:NCLRColor(0.72, 0.72, 0.72, 1.0)]];
        return;
    }

    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *findings = [NSMutableArray array];
    NSMutableArray<NSString *> *exceptions = [NSMutableArray array];
    NSString *build = nil;
    NSString *lastFatal = nil;
    NSInteger fatalCount = 0;
    BOOL guestHost = NO, smallStack = NO, overlayChurn = NO, resourcesMissing = NO;
    BOOL memoryPressure = NO, metalProblem = NO;
    for (NSString *line in lines) {
        if (line.length == 0) continue;
        if ([line containsString:@"ktan build:"]) {
            build = line;
        } else if ([line containsString:@"FATAL signal"]) {
            fatalCount++;
            lastFatal = line;
        } else if ([line containsString:@"uncaught "]) {
            if (exceptions.count < 3) [exceptions addObject:line];
        } else if ([line containsString:@"hosted as a guest by"]) {
            guestHost = YES;
        } else if ([line containsString:@"the engine needs 136 MB"]) {
            smallStack = YES;
        } else if ([line containsString:@"touch bridge: retired the replaced overlay"]) {
            overlayChurn = YES;
        } else if ([line containsString:@"horizon-resources.json is missing"] ||
                   [line containsString:@"was never prepared"]) {
            resourcesMissing = YES;
        } else if ([line containsString:@"Out of memory"] ||
                   [line.lowercaseString containsString:@"memorystatus"] ||
                   [line containsString:@"Cannot allocate memory"]) {
            memoryPressure = YES;
        } else if ([line containsString:@"MTLCommandBuffer"] ||
                   [line containsString:@"swapchain"] ||
                   [line containsString:@"drawable"]) {
            metalProblem = YES;
        }
    }

    NSMutableString *report = [NSMutableString string];
    if (build.length > 0) {
        [report appendFormat:@"%@\n", build];
        [findings addObject:[NSString stringWithFormat:NCLRL(@"安装的构建：%@"), build]];
    }
    [findings addObject:fatalCount > 0
        ? [NSString stringWithFormat:NCLRL(@"日志中记录到 %ld 次致命信号。"), (long)fatalCount]
        : NCLRL(@"日志中没有致命信号记录。")];

    if (lastFatal.length > 0) {
        // "1234.567 FATAL signal 11 code 0 addr 0x0" → the signal number.
        NSArray<NSString *> *parts = [lastFatal componentsSeparatedByString:@" "];
        NSInteger signalNumber = 0;
        for (NSUInteger index = 0; index + 1 < parts.count; index++) {
            if ([parts[index] isEqualToString:@"signal"]) {
                signalNumber = [parts[index + 1] integerValue];
                break;
            }
        }
        [findings addObject:[NSString stringWithFormat:NCLRL(@"最近一次信号：%@"),
            NCLRSignalDescription((int)signalNumber)]];
        NSTimeInterval stamp = [parts.firstObject doubleValue];
        if (stamp > 0) {
            NSDateFormatter *format = [[NSDateFormatter alloc] init];
            format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            format.dateFormat = @"yyyy-MM-dd HH:mm:ss";
            [findings addObject:[NSString stringWithFormat:NCLRL(@"记录时间：%@"),
                [format stringFromDate:[NSDate dateWithTimeIntervalSince1970:stamp]]]];
        }
        [report appendFormat:@"%@\n", lastFatal];
    }

    for (NSString *exception in exceptions) {
        [findings addObject:[NSString stringWithFormat:NCLRL(@"未捕获异常：%@"), exception]];
        [report appendFormat:@"%@\n", exception];
    }

    if (memoryPressure) {
        [findings addObject:NCLRL(@"可能原因：内存不足。在设置中降低 WASM 模组内存上限，或减少同时启用的模组，然后重新启动游戏。")];
    }
    if (resourcesMissing) {
        [findings addObject:NCLRL(@"可能原因：资源树未准备完整。回到主页运行一次扫描与修复，让资源重新准备。")];
    }
    if (metalProblem) {
        [findings addObject:NCLRL(@"可能原因：Metal 交换链或绘制失败。关闭录屏、画中画后重试；若仍出现，请附上本报告。")];
    }
    if (smallStack || guestHost) {
        [findings addObject:NCLRL(@"运行环境：应用由宿主（例如 LiveContainer）托管，主线程栈和内存预算来自宿主。如果只在宿主内崩溃，请直接从系统启动一次对照。")];
    }
    if (overlayChurn) {
        [findings addObject:NCLRL(@"触摸桥被重建过。1.8.0 起旧覆盖层会被回收；这份日志来自旧构建时，请先更新。")];
    }
    if (fatalCount == 0 && exceptions.count == 0) {
        [findings addObject:NCLRL(@"没有找到崩溃证据。如果游戏黑屏或没有响应，请在问题发生后立即回到这里刷新：日志只保留最后一次运行之前的记录。")];
    }

    [self.stack addArrangedSubview:[self text:NCLRL(@"结论")
                                        size:12 weight:UIFontWeightBold
                                       color:NCLRAccent()]];
    for (NSString *finding in findings) {
        [self.stack addArrangedSubview:[self text:finding size:13 weight:UIFontWeightRegular
                                            color:NCLRColor(0.86, 0.86, 0.86, 1.0)]];
        [report appendFormat:@"%@\n", finding];
    }

    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    [copy setTitle:NCLRL(@"复制报告") forState:UIControlStateNormal];
    copy.titleLabel.font = NCLRPixelFont(14, UIFontWeightSemibold);
    [copy setTitleColor:NCLRDarkMode ? UIColor.blackColor : UIColor.whiteColor forState:UIControlStateNormal];
    copy.backgroundColor = NCLRAccent();
    copy.layer.cornerRadius = 8.0;
    [copy.heightAnchor constraintGreaterThanOrEqualToConstant:42.0].active = YES;
    [copy addTarget:self action:@selector(copyReport) forControlEvents:UIControlEventTouchUpInside];

    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeSystem];
    [refresh setTitle:NCLRL(@"刷新") forState:UIControlStateNormal];
    refresh.titleLabel.font = NCLRPixelFont(14, UIFontWeightSemibold);
    refresh.backgroundColor = NCLRRaisedSurface();
    refresh.layer.cornerRadius = 8.0;
    [refresh.heightAnchor constraintGreaterThanOrEqualToConstant:42.0].active = YES;
    [refresh addTarget:self action:@selector(reloadAnalysis) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[copy, refresh]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 10.0;
    actions.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:actions];

    self.statusLabel.text = truncated
        ? [NSString stringWithFormat:NCLRL(@"读取 %lu 行（最近 512 KB）· %@"),
           (unsigned long)lines.count, path.lastPathComponent]
        : [NSString stringWithFormat:NCLRL(@"读取 %lu 行 · %@"),
           (unsigned long)lines.count, path.lastPathComponent];
    [self.stack addArrangedSubview:self.statusLabel];

    NSUInteger tailCount = MIN(lines.count, (NSUInteger)40);
    NSArray<NSString *> *tail = [lines subarrayWithRange:NSMakeRange(lines.count - tailCount, tailCount)];
    [self.stack addArrangedSubview:[self text:NCLRL(@"日志末尾")
                                        size:12 weight:UIFontWeightBold
                                       color:NCLRAccent()]];
    UILabel *log = [self text:[tail componentsJoinedByString:@"\n"] size:9 weight:UIFontWeightRegular
                        color:NCLRColor(0.66, 0.66, 0.66, 1.0)];
    log.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    [self.stack addArrangedSubview:log];
    [report appendFormat:@"\n%@\n", [tail componentsJoinedByString:@"\n"]];
    self.report = report;
}

- (void)copyReport {
    if (self.report.length == 0) return;
    UIPasteboard.generalPasteboard.string = self.report;
    self.statusLabel.text = NCLRL(@"报告已复制到剪贴板。");
}
@end

#pragma mark - Control layout profiles

/// Several saved touch layouts instead of one. The engine only reads
/// `Documents/touchpad.json`, so a profile is a snapshot of that file: switching
/// saves the current layout and copies the chosen one into place. Nothing here
/// touches the engine's file format, and a failed switch leaves the previous
/// layout untouched.
static NSString *const NCLRControlProfilesChangedNotification = @"NCLRControlProfilesChanged";
static NSString *const NCLROnboardingCompletedKey = @"NCLROnboardingCompleted";

static NSString *NCLRControlProfileDirectory(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"touchpad-profiles"];
}

static NSString *NCLRControlProfileIndexPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"touchpad-profiles.json"];
}

@interface NCLRControlProfileStore : NSObject
+ (instancetype)shared;
@property (nonatomic, copy, readonly) NSString *activeIdentifier;
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *profiles;
- (void)reload;
- (NSString *)activeName;
- (BOOL)createProfileNamed:(NSString *)name error:(NSError **)error;
- (BOOL)duplicateProfile:(NSString *)identifier error:(NSError **)error;
- (BOOL)renameProfile:(NSString *)identifier name:(NSString *)name error:(NSError **)error;
- (BOOL)activateProfile:(NSString *)identifier error:(NSError **)error;
- (BOOL)deleteProfile:(NSString *)identifier error:(NSError **)error;
@end

@interface NCLRControlProfileStore ()
- (NSString *)pathForIdentifier:(NSString *)identifier;
- (void)persist;
- (void)notify;
- (void)seedDefaultProfile;
- (BOOL)snapshotActiveLayout:(NSError **)error;
@end

@implementation NCLRControlProfileStore {
    NSMutableArray<NSDictionary *> *_entries;
    NSString *_activeIdentifier;
}

+ (instancetype)shared {
    static NCLRControlProfileStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[NCLRControlProfileStore alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _entries = [NSMutableArray array];
    [self reload];
    return self;
}

- (NSString *)activeIdentifier {
    return _activeIdentifier;
}

- (NSArray<NSDictionary *> *)profiles {
    return [_entries copy];
}

- (NSString *)activeName {
    for (NSDictionary *entry in _entries) {
        if ([entry[@"id"] isEqualToString:_activeIdentifier]) return entry[@"name"];
    }
    return _entries.firstObject[@"name"] ?: NCLRL(@"默认布局");
}

- (NSString *)pathForIdentifier:(NSString *)identifier {
    return [NCLRControlProfileDirectory() stringByAppendingPathComponent:
        [identifier stringByAppendingPathExtension:@"json"]];
}

- (void)persist {
    NSDictionary *json = @{
        @"active": _activeIdentifier ?: @"",
        @"profiles": _entries,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    if (data) [data writeToFile:NCLRControlProfileIndexPath() atomically:YES];
}

- (void)notify {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:NCLRControlProfilesChangedNotification
                                                          object:nil];
    });
}

- (void)reload {
    [_entries removeAllObjects];
    _activeIdentifier = nil;
    NSData *data = [NSData dataWithContentsOfFile:NCLRControlProfileIndexPath()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([json isKindOfClass:NSDictionary.class]) {
        id saved = ((NSDictionary *)json)[@"profiles"];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (id value in ([saved isKindOfClass:NSArray.class] ? saved : @[])) {
            if (![value isKindOfClass:NSDictionary.class]) continue;
            NSString *identifier = NCLRString(((NSDictionary *)value)[@"id"]);
            if (![[NSUUID alloc] initWithUUIDString:identifier ?: @""] || [seen containsObject:identifier]) continue;
            NSString *name = NCLRString(((NSDictionary *)value)[@"name"]);
            [seen addObject:identifier];
            [_entries addObject:@{
                @"id": identifier,
                @"name": name.length > 0 ? name : NCLRL(@"未命名布局"),
                @"created": @([((NSDictionary *)value)[@"created"] doubleValue]),
            }];
        }
        NSString *active = NCLRString(((NSDictionary *)json)[@"active"]);
        if ([seen containsObject:active ?: @""]) _activeIdentifier = active;
    }
    if (_entries.count == 0) {
        [self seedDefaultProfile];
    }
    if (_activeIdentifier.length == 0) {
        _activeIdentifier = _entries.firstObject[@"id"];
        [self persist];
    }
}

/// First run: the layout the user already had becomes the default profile.
- (void)seedDefaultProfile {
    NSString *identifier = NSUUID.UUID.UUIDString;
    NSFileManager *files = NSFileManager.defaultManager;
    [files createDirectoryAtPath:NCLRControlProfileDirectory() withIntermediateDirectories:YES
                      attributes:nil error:nil];
    NSData *current = [NSData dataWithContentsOfFile:NCLRTouchpadPath()];
    if (current) [current writeToFile:[self pathForIdentifier:identifier] atomically:YES];
    [_entries addObject:@{
        @"id": identifier,
        @"name": NCLRL(@"默认布局"),
        @"created": @(NSDate.date.timeIntervalSince1970),
    }];
    _activeIdentifier = identifier;
    [self persist];
}

/// Stores the layout the engine currently uses under the active profile, so an
/// edit made in the touch page is kept before another layout takes its place.
- (BOOL)snapshotActiveLayout:(NSError **)error {
    if (_activeIdentifier.length == 0) return YES;
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files createDirectoryAtPath:NCLRControlProfileDirectory() withIntermediateDirectories:YES
                           attributes:nil error:error]) return NO;
    NSData *current = [NSData dataWithContentsOfFile:NCLRTouchpadPath()];
    if (!current) {
        NCLRTouchpadProfile *profile = NCLRReadTouchpadProfile();
        return [profile saveWithError:error];
    }
    return [current writeToFile:[self pathForIdentifier:_activeIdentifier] atomically:YES];
}

- (BOOL)createProfileNamed:(NSString *)name error:(NSError **)error {
    if (![self snapshotActiveLayout:error]) return NO;
    NSString *identifier = NSUUID.UUID.UUIDString;
    NSData *current = [NSData dataWithContentsOfFile:NCLRTouchpadPath()];
    if (current) [current writeToFile:[self pathForIdentifier:identifier] atomically:YES];
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    [_entries addObject:@{
        @"id": identifier,
        @"name": trimmed.length > 0 ? trimmed : [NSString stringWithFormat:NCLRL(@"布局 %lu"),
            (unsigned long)(_entries.count + 1)],
        @"created": @(NSDate.date.timeIntervalSince1970),
    }];
    [self persist];
    [self notify];
    return YES;
}

- (BOOL)duplicateProfile:(NSString *)identifier error:(NSError **)error {
    NSDictionary *source = nil;
    for (NSDictionary *entry in _entries) {
        if ([entry[@"id"] isEqualToString:identifier]) source = entry;
    }
    NSData *layout = [NSData dataWithContentsOfFile:[self pathForIdentifier:identifier]];
    if (!source || !layout) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:1
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"找不到这个布局文件。")}];
        return NO;
    }
    NSString *copiedIdentifier = NSUUID.UUID.UUIDString;
    if (![layout writeToFile:[self pathForIdentifier:copiedIdentifier] atomically:YES]) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:2
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"无法写入新布局。")}];
        return NO;
    }
    [_entries addObject:@{
        @"id": copiedIdentifier,
        @"name": [NSString stringWithFormat:NCLRL(@"%@ 副本"), source[@"name"]],
        @"created": @(NSDate.date.timeIntervalSince1970),
    }];
    [self persist];
    [self notify];
    return YES;
}

- (BOOL)renameProfile:(NSString *)identifier name:(NSString *)name error:(NSError **)error {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:3
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"名称不能为空。")}];
        return NO;
    }
    for (NSUInteger index = 0; index < _entries.count; index++) {
        if (![_entries[index][@"id"] isEqualToString:identifier]) continue;
        _entries[index] = @{@"id": identifier, @"name": trimmed,
                            @"created": _entries[index][@"created"] ?: @0};
        [self persist];
        [self notify];
        return YES;
    }
    if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:4
        userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"找不到这个布局。")}];
    return NO;
}

- (BOOL)activateProfile:(NSString *)identifier error:(NSError **)error {
    if ([identifier isEqualToString:_activeIdentifier]) return YES;
    NSString *path = [self pathForIdentifier:identifier];
    NSData *layout = [NSData dataWithContentsOfFile:path];
    if (!layout) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:5
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"这个布局的文件已丢失。")}];
        return NO;
    }
    // Keep the layout in use before replacing it; a failure to save must not
    // silently discard the player's edits.
    if (![self snapshotActiveLayout:error]) return NO;
    if (![layout writeToFile:NCLRTouchpadPath() options:NSDataWritingAtomic error:error]) return NO;
    _activeIdentifier = identifier;
    [self persist];
    NCLRLog(@"control profiles: activated %@", identifier);
    [self notify];
    return YES;
}

- (BOOL)deleteProfile:(NSString *)identifier error:(NSError **)error {
    if ([identifier isEqualToString:_activeIdentifier]) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:6
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"正在使用的布局不能删除，请先启用其他布局。")}];
        return NO;
    }
    NSInteger index = NSNotFound;
    for (NSUInteger i = 0; i < _entries.count; i++) {
        if ([_entries[i][@"id"] isEqualToString:identifier]) index = (NSInteger)i;
    }
    if (index == NSNotFound) {
        if (error) *error = [NSError errorWithDomain:@"NCLRControlProfile" code:7
            userInfo:@{NSLocalizedDescriptionKey: NCLRL(@"找不到这个布局。")}];
        return NO;
    }
    [NSFileManager.defaultManager removeItemAtPath:[self pathForIdentifier:identifier] error:nil];
    [_entries removeObjectAtIndex:(NSUInteger)index];
    [self persist];
    [self notify];
    return YES;
}
@end

@interface NCLRControlProfilesController ()
- (void)showProfileError:(NSError *)error;
- (void)promptForName:(NSString *)title initial:(NSString *)initial
           completion:(void (^)(NSString *name))completion;
@end

@implementation NCLRControlProfilesController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    UILabel *title = [self label:NCLRL(@"布局配置") size:28.0 weight:UIFontWeightBold
                           color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    [self.stack addArrangedSubview:title];
    [self.stack addArrangedSubview:[self label:
        NCLRL(@"每个配置保存一份完整的触控布局。切换配置时会先保存当前布局，再载入选中的一份；加载失败时当前布局保持不变。")
                                            size:11.0 weight:UIFontWeightRegular
                                           color:NCLRColor(0.62, 0.62, 0.62, 1.0)]];

    UIButton *create = [self button:NCLRL(@"新建配置") action:@selector(createTapped) primary:YES];
    UIButton *close = [self button:NCLRL(@"关闭") action:@selector(closeTapped) primary:NO];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[create, close]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 10.0;
    actions.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:actions];

    self.rows = [[UIStackView alloc] init];
    self.rows.axis = UILayoutConstraintAxisVertical;
    self.rows.spacing = 10.0;
    [self.stack addArrangedSubview:self.rows];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadRows)
                                               name:NCLRControlProfilesChangedNotification object:nil];
    [self reloadRows];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showProfileError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"布局配置")
        message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptForName:(NSString *)title initial:(NSString *)initial completion:(void (^)(NSString *name))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = initial;
        field.placeholder = NCLRL(@"布局名称");
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"保存") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) { completion(alert.textFields.firstObject.text); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)createTapped {
    NCLRControlProfileStore *store = NCLRControlProfileStore.shared;
    [self promptForName:NCLRL(@"新建配置") initial:@"" completion:^(NSString *name) {
        NSError *error = nil;
        if (![store createProfileNamed:name error:&error]) [self showProfileError:error];
    }];
}

- (void)reloadRows {
    // Removing while enumerating skips rows; iterate over a snapshot.
    for (UIView *view in [self.rows.arrangedSubviews copy]) {
        [self.rows removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NCLRControlProfileStore *store = NCLRControlProfileStore.shared;
    NSArray<NSDictionary *> *profiles = store.profiles;
    NSDateFormatter *format = [[NSDateFormatter alloc] init];
    format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    format.dateFormat = @"yyyy-MM-dd";
    for (NSUInteger index = 0; index < profiles.count; index++) {
        NSDictionary *entry = profiles[index];
        BOOL active = [entry[@"id"] isEqualToString:store.activeIdentifier];
        UIView *card = [self card];
        UILabel *name = [self label:entry[@"name"] size:14.0 weight:UIFontWeightSemibold
                              color:NCLRColor(0.96, 0.96, 0.96, 1.0)];
        NSTimeInterval created = [entry[@"created"] doubleValue];
        NSString *detailText = active ? NCLRL(@"正在使用") : NCLRL(@"已保存");
        if (created > 0) {
            detailText = [NSString stringWithFormat:@"%@ · %@", detailText,
                [format stringFromDate:[NSDate dateWithTimeIntervalSince1970:created]]];
        }
        UILabel *detail = [self label:detailText size:11.0 weight:UIFontWeightRegular
                                color:active ? NCLRAccent() : NCLRColor(0.62, 0.62, 0.62, 1.0)];
        UIButton *manage = [self button:NCLRL(@"管理") action:@selector(profileActionTapped:) primary:NO];
        manage.tag = (NSInteger)index;
        manage.accessibilityLabel = [NSString stringWithFormat:NCLRL(@"管理 %@"), entry[@"name"]];
        UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[name, detail]];
        labels.axis = UILayoutConstraintAxisVertical;
        labels.spacing = 4.0;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[labels, manage]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 12.0;
        row.alignment = UIStackViewAlignmentCenter;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [manage.widthAnchor constraintGreaterThanOrEqualToConstant:84.0].active = YES;
        [card addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
            [row.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
            [row.topAnchor constraintEqualToAnchor:card.topAnchor constant:10.0],
            [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
        ]];
        [self.rows addArrangedSubview:card];
    }
}

- (void)profileActionTapped:(UIButton *)sender {
    NCLRControlProfileStore *store = NCLRControlProfileStore.shared;
    NSArray<NSDictionary *> *profiles = store.profiles;
    if (sender.tag < 0 || sender.tag >= (NSInteger)profiles.count) return;
    NSDictionary *entry = profiles[sender.tag];
    NSString *identifier = entry[@"id"];
    BOOL active = [identifier isEqualToString:store.activeIdentifier];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:entry[@"name"]
        message:active ? NCLRL(@"这个配置正在使用。") : nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    if (!active) {
        [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"启用") style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                NSError *error = nil;
                if (![store activateProfile:identifier error:&error]) [weakSelf showProfileError:error];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"重命名") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [weakSelf promptForName:NCLRL(@"重命名配置") initial:entry[@"name"] completion:^(NSString *name) {
                NSError *error = nil;
                if (![store renameProfile:identifier name:name error:&error]) [weakSelf showProfileError:error];
            }];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"复制") style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            NSError *error = nil;
            if (![store duplicateProfile:identifier error:&error]) [weakSelf showProfileError:error];
        }]];
    if (!active) {
        [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"删除") style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *action) {
                UIAlertController *confirm = [UIAlertController
                    alertControllerWithTitle:NCLRL(@"删除这个配置？")
                                     message:[NSString stringWithFormat:NCLRL(@"%@ 的布局文件将被删除，无法恢复。"), entry[@"name"]]
                              preferredStyle:UIAlertControllerStyleAlert];
                [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
                [confirm addAction:[UIAlertAction actionWithTitle:NCLRL(@"删除") style:UIAlertActionStyleDestructive
                    handler:^(UIAlertAction *confirmed) {
                        NSError *error = nil;
                        if (![store deleteProfile:identifier error:&error]) [weakSelf showProfileError:error];
                    }]];
                [weakSelf presentViewController:confirm animated:YES completion:nil];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
@end

#pragma mark - Onboarding

/// First launch only: three steps that end with a working setup instead of an
/// empty launcher. It writes only preferences the pages already own (the
/// controller choice and the prepared resources), so skipping it changes
/// nothing.
@interface NCLROnboardingController : UIViewController
@property (nonatomic, copy) void (^onFinish)(void);
@end

@interface NCLROnboardingController ()
- (void)renderStep;
- (void)primaryTapped;
- (void)backTapped;
- (void)prepareTapped;
- (void)controllerChanged:(UISegmentedControl *)sender;
- (void)finish;
@end

@implementation NCLROnboardingController {
    NSInteger _step;
    UIView *_content;
    UILabel *_stepLabel;
    UIButton *_primary;
    UIButton *_back;
    UIButton *_prepareButton;
    UISegmentedControl *_controllerControl;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    self.view.accessibilityIdentifier = @"ktan.onboarding";

    UIImage *mark = [UIImage imageNamed:@"BrandIcon"];
    UIImageView *icon = [[UIImageView alloc] initWithImage:mark];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:icon];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"Ktan Launcher";
    title.font = NCLRPixelFont(30, UIFontWeightBold);
    title.textColor = NCLRColor(1.0, 1.0, 1.0, 1.0);
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    _stepLabel = [[UILabel alloc] init];
    _stepLabel.font = NCLRPixelFont(11, UIFontWeightSemibold);
    _stepLabel.textColor = NCLRAccent();
    _stepLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_stepLabel];

    UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
    [skip setTitle:NCLRL(@"跳过") forState:UIControlStateNormal];
    skip.accessibilityLabel = NCLRL(@"跳过首次启动引导");
    skip.translatesAutoresizingMaskIntoConstraints = NO;
    [skip addTarget:self action:@selector(finish) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:skip];

    _content = [[UIView alloc] init];
    _content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_content];

    _back = [UIButton buttonWithType:UIButtonTypeSystem];
    [_back setTitle:NCLRL(@"上一步") forState:UIControlStateNormal];
    _back.translatesAutoresizingMaskIntoConstraints = NO;
    [_back addTarget:self action:@selector(backTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_back];

    _primary = [UIButton buttonWithType:UIButtonTypeSystem];
    [_primary setTitle:NCLRL(@"继续") forState:UIControlStateNormal];
    _primary.titleLabel.font = NCLRPixelFont(17, UIFontWeightSemibold);
    [_primary setTitleColor:NCLRDarkMode ? UIColor.blackColor : UIColor.whiteColor
                   forState:UIControlStateNormal];
    _primary.backgroundColor = NCLRAccent();
    _primary.layer.cornerRadius = 10.0;
    _primary.translatesAutoresizingMaskIntoConstraints = NO;
    [_primary addTarget:self action:@selector(primaryTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_primary];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28.0],
        [icon.topAnchor constraintEqualToAnchor:safe.topAnchor constant:28.0],
        [icon.widthAnchor constraintEqualToConstant:56.0],
        [icon.heightAnchor constraintEqualToConstant:56.0],
        [title.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:14.0],
        [title.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:skip.leadingAnchor constant:-12.0],
        [skip.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24.0],
        [skip.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
        [_stepLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28.0],
        [_stepLabel.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:18.0],
        [_content.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28.0],
        [_content.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28.0],
        [_content.topAnchor constraintEqualToAnchor:_stepLabel.bottomAnchor constant:12.0],
        [_content.bottomAnchor constraintEqualToAnchor:_primary.topAnchor constant:-18.0],
        [_back.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28.0],
        [_back.centerYAnchor constraintEqualToAnchor:_primary.centerYAnchor],
        [_back.widthAnchor constraintGreaterThanOrEqualToConstant:84.0],
        [_primary.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28.0],
        [_primary.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-24.0],
        [_primary.leadingAnchor constraintEqualToAnchor:_back.trailingAnchor constant:12.0],
        [_primary.heightAnchor constraintGreaterThanOrEqualToConstant:48.0],
    ]];

    [self renderStep];
}

- (UILabel *)text:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = NCLRPixelFont(size, weight);
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (void)renderStep {
    for (UIView *view in [_content.subviews copy]) [view removeFromSuperview];
    _prepareButton = nil;
    _stepLabel.text = [NSString stringWithFormat:NCLRL(@"第 %ld 步，共 3 步"), (long)(_step + 1)];
    _back.hidden = _step == 0;
    [_primary setTitle:_step < 2 ? NCLRL(@"继续") : NCLRL(@"开始使用") forState:UIControlStateNormal];
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    if (_step == 0) {
        [views addObject:[self text:NCLRL(@"欢迎") size:24 weight:UIFontWeightBold
                             color:NCLRColor(1.0, 1.0, 1.0, 1.0)]];
        [views addObject:[self text:
            NCLRL(@"Ktan Launcher 在 iOS 上运行 Minecraft Java 版。接下来两步会选定触控方式并检查游戏资源，之后随时可以在侧边栏修改。")
                                 size:14 weight:UIFontWeightRegular
                                color:NCLRColor(0.78, 0.78, 0.78, 1.0)]];
        [views addObject:[self text:
            NCLRL(@"· 账号、版本、模组和资源包都在侧边栏\n· 触控布局可以随时编辑，并保存为多个配置\n· 出问题时，下载队列、系统状态和崩溃分析都会给出具体信息")
                                 size:13 weight:UIFontWeightRegular
                                color:NCLRColor(0.66, 0.66, 0.66, 1.0)]];
    } else if (_step == 1) {
        [views addObject:[self text:NCLRL(@"选择触控方式") size:24 weight:UIFontWeightBold
                             color:NCLRColor(1.0, 1.0, 1.0, 1.0)]];
        [views addObject:[self text:
            NCLRL(@"触控板适合手机和大多数玩家：摇杆或十字键移动，拖动右侧转动视角。keypad 适合已经习惯固定按键布局的玩家。之后可以在「触控」页切换。")
                                 size:14 weight:UIFontWeightRegular
                                color:NCLRColor(0.78, 0.78, 0.78, 1.0)]];
        _controllerControl = [[UISegmentedControl alloc] initWithItems:@[NCLRL(@"触控板（推荐）"), @"keypad"]];
        _controllerControl.selectedSegmentIndex = [NCLRActiveTouchController() isEqualToString:@"touchpad"] ? 0 : 1;
        _controllerControl.accessibilityLabel = NCLRL(@"触控控制器");
        [_controllerControl addTarget:self action:@selector(controllerChanged:)
                     forControlEvents:UIControlEventValueChanged];
        [_controllerControl.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        [views addObject:_controllerControl];
    } else {
        [views addObject:[self text:NCLRL(@"准备开始") size:24 weight:UIFontWeightBold
                             color:NCLRColor(1.0, 1.0, 1.0, 1.0)]];
        NCLRVersion *selected = NCLRStore.shared.selected;
        [views addObject:[self text:[NSString stringWithFormat:NCLRL(@"版本：%@（%@）"),
            selected.name ?: @"Minecraft 26.3", selected.loader ?: @"Vanilla"]
                                 size:14 weight:UIFontWeightRegular
                                color:NCLRColor(0.78, 0.78, 0.78, 1.0)]];
        BOOL prepared = [NSFileManager.defaultManager fileExistsAtPath:
            [NCLRPreparedResourcesDirectory() stringByAppendingPathComponent:@"horizon-resources.json"]];
        [views addObject:[self text:prepared
            ? NCLRL(@"游戏资源已经准备好。")
            : NCLRL(@"游戏资源还没有准备。现在准备需要下载数百 MB，保持应用在前台；也可以稍后从主页启动时准备。")
                                 size:13 weight:UIFontWeightRegular
                                color:prepared ? NCLRColor(0.66, 0.85, 0.68, 1.0)
                                               : NCLRColor(0.85, 0.72, 0.45, 1.0)]];
        if (!prepared) {
            UIButton *prepare = [UIButton buttonWithType:UIButtonTypeSystem];
            [prepare setTitle:NCLRL(@"现在准备资源") forState:UIControlStateNormal];
            prepare.titleLabel.font = NCLRPixelFont(15, UIFontWeightSemibold);
            prepare.backgroundColor = NCLRRaisedSurface();
            prepare.layer.cornerRadius = 8.0;
            prepare.translatesAutoresizingMaskIntoConstraints = NO;
            [prepare.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
            [prepare addTarget:self action:@selector(prepareTapped) forControlEvents:UIControlEventTouchUpInside];
            _prepareButton = prepare;
            [views addObject:prepare];
        }
        [views addObject:[self text:
            NCLRL(@"还没有账号时，可以在侧边栏的账号页登录微软账号或创建离线账号。")
                                 size:12 weight:UIFontWeightRegular
                                color:NCLRColor(0.58, 0.58, 0.58, 1.0)]];
    }
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_content.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_content.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:_content.topAnchor],
    ]];
}

- (void)controllerChanged:(UISegmentedControl *)sender {
    NSString *choice = sender.selectedSegmentIndex == 0 ? @"touchpad" : @"keypad";
    [NSUserDefaults.standardUserDefaults setObject:choice forKey:NCLRTouchControllerPreference];
}

- (void)prepareTapped {
    if (NCLRResourcePreparer.shared.preparing) return;
    UIButton *button = _prepareButton;
    if (!button) return;
    button.enabled = NO;
    [button setTitle:NCLRL(@"正在准备…") forState:UIControlStateNormal];
    __weak UIButton *weakButton = button;
    [NCLRResourcePreparer.shared prepareWithProgress:^(NSString *line) {
        [weakButton setTitle:line forState:UIControlStateNormal];
    } completion:^(NSString *error) {
        [weakButton setTitle:error.length > 0 ? error : NCLRL(@"资源已准备好")
                    forState:UIControlStateNormal];
        weakButton.enabled = YES;
    }];
}

- (void)primaryTapped {
    if (_step < 2) {
        _step++;
        [self renderStep];
        return;
    }
    [self finish];
}

- (void)backTapped {
    if (_step == 0) return;
    _step--;
    [self renderStep];
}

- (void)finish {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:NCLROnboardingCompletedKey];
    void (^done)(void) = self.onFinish;
    [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:done];
}
@end

@interface NCLRSettingsController : NCLRPageController
@property (nonatomic, strong) UISlider *gyroSlider;
@property (nonatomic, strong) UISwitch *gyroInvertXSwitch;
@property (nonatomic, strong) UISwitch *gyroInvertYSwitch;
@property (nonatomic, strong) UISwitch *mouseInvertXSwitch;
@property (nonatomic, strong) UISwitch *mouseInvertYSwitch;
@property (nonatomic, strong) UISwitch *mouseSwapAxesSwitch;
@property (nonatomic, strong) UISwitch *hidePointerDotSwitch;
@property (nonatomic, strong) UISlider *mouseSensitivitySlider;
@property (nonatomic, strong) UILabel *mouseSensitivityValue;
@property (nonatomic, strong) UILabel *gyroValue;
@property (nonatomic, strong) UILabel *downloadConcurrencyValue;
@property (nonatomic, strong) UILabel *wasmMemoryValue;
- (void)openCrashAnalyzer;
- (void)openDownloadQueue;
- (void)openSystemMonitor;
- (void)replayOnboarding;
@end

@implementation NCLRSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:NCLRL(@"设置") subtitle:NCLRL(@"外观、输入、下载与内存")
                                             actionTitle:nil action:nil]];

    UIView *language = [self card];
    UILabel *languageTitle = [self eyebrow:NCLRL(@"语言")];
    UILabel *languageText = [self label:NCLRL(@"选择启动器的界面语言：跟随系统、中文、English 或 Türkçe。设置会保存。")
                                 size:12.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UISegmentedControl *languageControl = [[UISegmentedControl alloc]
        initWithItems:@[NCLRL(@"跟随系统"), @"中文", @"English", @"Türkçe"]];
    languageControl.selectedSegmentIndex = NCLRLanguageModeValue();
    languageControl.accessibilityLabel = NCLRL(@"界面语言");
    languageControl.accessibilityIdentifier = @"nclr.settings.language";
    [languageControl.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    [languageControl addTarget:self action:@selector(languageChanged:)
              forControlEvents:UIControlEventValueChanged];
    UIStackView *languageStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[languageTitle, languageText, languageControl]];
    languageStack.axis = UILayoutConstraintAxisVertical;
    languageStack.spacing = 8.0;
    languageStack.translatesAutoresizingMaskIntoConstraints = NO;
    [language addSubview:languageStack];
    [NSLayoutConstraint activateConstraints:@[
        [languageStack.leadingAnchor constraintEqualToAnchor:language.leadingAnchor constant:16.0],
        [languageStack.trailingAnchor constraintEqualToAnchor:language.trailingAnchor constant:-16.0],
        [languageStack.topAnchor constraintEqualToAnchor:language.topAnchor constant:14.0],
        [languageStack.bottomAnchor constraintEqualToAnchor:language.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:language];

    UIView *theme = [self card];
    UILabel *themeTitle = [self eyebrow:NCLRL(@"外观")];
    UILabel *themeText = [self label:NCLRL(@"选择启动器的跟随系统、深色或浅色配色，设置会保存。")
                                size:12.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UISegmentedControl *themeControl = [[UISegmentedControl alloc]
        initWithItems:@[NCLRL(@"跟随系统"), NCLRL(@"深色"), NCLRL(@"浅色")]];
    themeControl.selectedSegmentIndex = NCLRThemeModeValue;
    [themeControl addTarget:self action:@selector(themeChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *themeStack = [[UIStackView alloc] initWithArrangedSubviews:@[themeTitle, themeText, themeControl]];
    themeStack.axis = UILayoutConstraintAxisVertical;
    themeStack.spacing = 8.0;
    themeStack.translatesAutoresizingMaskIntoConstraints = NO;
    [theme addSubview:themeStack];
    [NSLayoutConstraint activateConstraints:@[
        [themeStack.leadingAnchor constraintEqualToAnchor:theme.leadingAnchor constant:16.0],
        [themeStack.trailingAnchor constraintEqualToAnchor:theme.trailingAnchor constant:-16.0],
        [themeStack.topAnchor constraintEqualToAnchor:theme.topAnchor constant:14.0],
        [themeStack.bottomAnchor constraintEqualToAnchor:theme.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:theme];

    UIView *downloads = [self card];
    UILabel *downloadsTitle = [self eyebrow:NCLRL(@"资源下载")];
    UISegmentedControl *downloadSource = [[UISegmentedControl alloc]
        initWithItems:@[NCLRL(@"官方源"), NCLRL(@"国内源")]];
    downloadSource.selectedSegmentIndex =
        [NSUserDefaults.standardUserDefaults boolForKey:kNCLRResourceMirrorKey] ? 1 : 0;
    downloadSource.accessibilityLabel = NCLRL(@"资源下载源");
    downloadSource.accessibilityIdentifier = @"nclr.settings.downloadSource";
    [downloadSource.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    [downloadSource addTarget:self action:@selector(downloadSourceChanged:)
              forControlEvents:UIControlEventValueChanged];
    UILabel *sourceHint = [self label:NCLRL(@"国内源由 BMCLAPI 提供，失败时自动使用 Mojang 官方源。下次下载生效。")
                                 size:12.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    sourceHint.numberOfLines = 0;
    NSInteger savedConcurrency = NCLRResourceDownloadConcurrency();
    UILabel *concurrencyValue = [self label:[NSString stringWithFormat:NCLRL(@"%ld 路"), (long)savedConcurrency]
                                       size:12.0 weight:UIFontWeightSemibold
                                      color:NCLRAccent()];
    self.downloadConcurrencyValue = concurrencyValue;
    concurrencyValue.textAlignment = NSTextAlignmentRight;
    UIStackView *concurrencyHeader = [[UIStackView alloc] initWithArrangedSubviews:@[[self eyebrow:NCLRL(@"下载并发")], concurrencyValue]];
    concurrencyHeader.axis = UILayoutConstraintAxisHorizontal;
    concurrencyHeader.alignment = UIStackViewAlignmentCenter;
    concurrencyHeader.translatesAutoresizingMaskIntoConstraints = NO;
    UISlider *concurrencySlider = [[UISlider alloc] init];
    concurrencySlider.minimumValue = 1.0;
    concurrencySlider.maximumValue = 64.0;
    concurrencySlider.value = (float)savedConcurrency;
    concurrencySlider.minimumTrackTintColor = NCLRAccent();
    concurrencySlider.translatesAutoresizingMaskIntoConstraints = NO;
    concurrencySlider.accessibilityLabel = NCLRL(@"资源下载并发数");
    concurrencySlider.accessibilityValue = [NSString stringWithFormat:@"%ld", (long)savedConcurrency];
    [concurrencySlider addTarget:self action:@selector(downloadConcurrencyChanged:)
                forControlEvents:UIControlEventValueChanged];
    UILabel *concurrencyHint = [self label:NCLRL(@"同时下载 1–64 个资源文件，默认 64 路。修改后于下一次资源下载生效。")
                                      size:11.0 weight:UIFontWeightRegular
                                     color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UIStackView *downloadsStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[downloadsTitle, downloadSource, sourceHint, concurrencyHeader, concurrencySlider, concurrencyHint]];
    downloadsStack.axis = UILayoutConstraintAxisVertical;
    downloadsStack.spacing = 7.0;
    downloadsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [downloads addSubview:downloadsStack];
    [NSLayoutConstraint activateConstraints:@[
        [downloadsStack.leadingAnchor constraintEqualToAnchor:downloads.leadingAnchor constant:16.0],
        [downloadsStack.trailingAnchor constraintEqualToAnchor:downloads.trailingAnchor constant:-16.0],
        [downloadsStack.topAnchor constraintEqualToAnchor:downloads.topAnchor constant:14.0],
        [downloadsStack.bottomAnchor constraintEqualToAnchor:downloads.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:downloads];

    UIView *wasmMemory = [self card];
    UILabel *wasmMemoryTitle = [self eyebrow:NCLRL(@"WASM 模组内存")];
    NSInteger savedWasmMib = NCLRWasmMemoryMib();
    UILabel *wasmMemoryValue = [self label:[NSString stringWithFormat:@"%ld MB", (long)savedWasmMib]
                                       size:12.0 weight:UIFontWeightSemibold
                                      color:NCLRAccent()];
    self.wasmMemoryValue = wasmMemoryValue;
    wasmMemoryValue.textAlignment = NSTextAlignmentRight;
    UIStackView *wasmMemoryHeader = [[UIStackView alloc] initWithArrangedSubviews:@[wasmMemoryTitle, wasmMemoryValue]];
    wasmMemoryHeader.axis = UILayoutConstraintAxisHorizontal;
    wasmMemoryHeader.alignment = UIStackViewAlignmentCenter;
    wasmMemoryHeader.translatesAutoresizingMaskIntoConstraints = NO;
    UISlider *wasmMemorySlider = [[UISlider alloc] init];
    wasmMemorySlider.minimumValue = (float)kNCLRWasmMemoryMinimumMib;
    wasmMemorySlider.maximumValue = (float)kNCLRWasmMemoryMaximumMib;
    wasmMemorySlider.value = (float)savedWasmMib;
    wasmMemorySlider.minimumTrackTintColor = NCLRAccent();
    wasmMemorySlider.translatesAutoresizingMaskIntoConstraints = NO;
    wasmMemorySlider.accessibilityLabel = NCLRL(@"WASM 模组内存上限");
    wasmMemorySlider.accessibilityValue = [NSString stringWithFormat:@"%ld MB", (long)savedWasmMib];
    [wasmMemorySlider addTarget:self action:@selector(wasmMemoryChanged:)
               forControlEvents:UIControlEventValueChanged];
    UILabel *wasmMemoryHint = [self label:NCLRL(@"wasm 模组共享的线性内存上限，默认 1024 MB，按 256 MB 调节。设备内存紧张或加载 wasm 模组闪退时调低；调高只放宽上限，不会预占内存。下次启动游戏生效。")
                                     size:11.0 weight:UIFontWeightRegular
                                    color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UIStackView *wasmMemoryStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[wasmMemoryHeader, wasmMemorySlider, wasmMemoryHint]];
    wasmMemoryStack.axis = UILayoutConstraintAxisVertical;
    wasmMemoryStack.spacing = 7.0;
    wasmMemoryStack.translatesAutoresizingMaskIntoConstraints = NO;
    [wasmMemory addSubview:wasmMemoryStack];
    [NSLayoutConstraint activateConstraints:@[
        [wasmMemoryStack.leadingAnchor constraintEqualToAnchor:wasmMemory.leadingAnchor constant:16.0],
        [wasmMemoryStack.trailingAnchor constraintEqualToAnchor:wasmMemory.trailingAnchor constant:-16.0],
        [wasmMemoryStack.topAnchor constraintEqualToAnchor:wasmMemory.topAnchor constant:14.0],
        [wasmMemoryStack.bottomAnchor constraintEqualToAnchor:wasmMemory.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:wasmMemory];

    UIView *motion = [self card];
    UILabel *motionTitle = [self eyebrow:NCLRL(@"界面动效")];
    UILabel *motionText = [self label:NCLRL(@"开启后，切换页面时使用动态高斯模糊过渡；关闭后保留轻量滑动动画，以降低图形渲染开销。")
                                 size:12.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UISwitch *motionSwitch = [[UISwitch alloc] init];
    motionSwitch.on = NCLRPageTransitionBlurEnabled();
    motionSwitch.onTintColor = NCLRAccent();
    motionSwitch.accessibilityLabel = NCLRL(@"页面切换模糊效果");
    [motionSwitch addTarget:self action:@selector(pageBlurChanged:)
            forControlEvents:UIControlEventValueChanged];
    UIStackView *motionRow = [[UIStackView alloc] initWithArrangedSubviews:@[motionTitle, motionText]];
    motionRow.axis = UILayoutConstraintAxisVertical;
    motionRow.spacing = 6.0;
    motionRow.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *motionContent = [[UIView alloc] init];
    motionContent.translatesAutoresizingMaskIntoConstraints = NO;
    [motionContent addSubview:motionRow];
    [motionContent addSubview:motionSwitch];
    motionSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [motionRow.leadingAnchor constraintEqualToAnchor:motionContent.leadingAnchor],
        [motionRow.trailingAnchor constraintEqualToAnchor:motionSwitch.leadingAnchor constant:-14.0],
        [motionRow.topAnchor constraintEqualToAnchor:motionContent.topAnchor],
        [motionRow.bottomAnchor constraintEqualToAnchor:motionContent.bottomAnchor],
        [motionSwitch.trailingAnchor constraintEqualToAnchor:motionContent.trailingAnchor],
        [motionSwitch.centerYAnchor constraintEqualToAnchor:motionContent.centerYAnchor],
    ]];
    UIStackView *motionStack = [[UIStackView alloc] initWithArrangedSubviews:@[motionContent]];
    motionStack.axis = UILayoutConstraintAxisVertical;
    motionStack.translatesAutoresizingMaskIntoConstraints = NO;
    [motion addSubview:motionStack];
    [NSLayoutConstraint activateConstraints:@[
        [motionStack.leadingAnchor constraintEqualToAnchor:motion.leadingAnchor constant:16.0],
        [motionStack.trailingAnchor constraintEqualToAnchor:motion.trailingAnchor constant:-16.0],
        [motionStack.topAnchor constraintEqualToAnchor:motion.topAnchor constant:14.0],
        [motionStack.bottomAnchor constraintEqualToAnchor:motion.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:motion];

    [self.stack addArrangedSubview:[self gyroCard]];
    [self.stack addArrangedSubview:[self mouseCard]];

    UIView *diagnostics = [self card];
    UILabel *diagnosticsTitle = [self eyebrow:NCLRL(@"诊断")];
    UILabel *diagnosticsText = [self label:NCLRL(@"读取 Documents/ktan-startup.log，汇总致命信号、未捕获异常和可能原因。报告只在本机生成，不会上传，也不会修改或删除日志。")
                                    size:12.0 weight:UIFontWeightRegular
                                   color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UIButton *analyze = [self button:NCLRL(@"崩溃分析") action:@selector(openCrashAnalyzer) primary:NO];
    analyze.accessibilityHint = NCLRL(@"查看最近一次运行的崩溃原因");
    UIButton *queueButton = [self button:NCLRL(@"下载队列")
                                   action:@selector(openDownloadQueue) primary:NO];
    UIButton *monitorButton = [self button:NCLRL(@"系统状态")
                                    action:@selector(openSystemMonitor) primary:NO];
    UIStackView *diagnosticsStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[diagnosticsTitle, diagnosticsText, analyze, queueButton, monitorButton]];
    diagnosticsStack.axis = UILayoutConstraintAxisVertical;
    diagnosticsStack.spacing = 8.0;
    diagnosticsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [diagnostics addSubview:diagnosticsStack];
    [NSLayoutConstraint activateConstraints:@[
        [diagnosticsStack.leadingAnchor constraintEqualToAnchor:diagnostics.leadingAnchor constant:16.0],
        [diagnosticsStack.trailingAnchor constraintEqualToAnchor:diagnostics.trailingAnchor constant:-16.0],
        [diagnosticsStack.topAnchor constraintEqualToAnchor:diagnostics.topAnchor constant:14.0],
        [diagnosticsStack.bottomAnchor constraintEqualToAnchor:diagnostics.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:diagnostics];

    UIButton *replay = [self button:NCLRL(@"重新显示首次启动引导")
                               action:@selector(replayOnboarding) primary:NO];
    [self.stack addArrangedSubview:replay];

    UIView *about = [self card];
    UILabel *aboutTitle = [self eyebrow:NCLRL(@"关于")];
    NSString *bundleVersion = [NSBundle mainBundle].infoDictionary[@"NCLRVersionName"] ?: @"V1.0.0";
    UILabel *aboutText = [self label:[NSString stringWithFormat:NCLRL(@"Ktan Launcher · %@\nKtan Labs 出品；基于 NCLR（作者 ZRXMAXLNX、可心）修改\nMinecraft 是 Mojang / Microsoft 的产品；本项目不是官方产品。"), bundleVersion]
                                  size:11.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
    UIStackView *aboutStack = [[UIStackView alloc] initWithArrangedSubviews:@[aboutTitle, aboutText]];
    aboutStack.axis = UILayoutConstraintAxisVertical;
    aboutStack.spacing = 6.0;
    aboutStack.translatesAutoresizingMaskIntoConstraints = NO;
    [about addSubview:aboutStack];
    [NSLayoutConstraint activateConstraints:@[
        [aboutStack.leadingAnchor constraintEqualToAnchor:about.leadingAnchor constant:16.0],
        [aboutStack.trailingAnchor constraintEqualToAnchor:about.trailingAnchor constant:-16.0],
        [aboutStack.topAnchor constraintEqualToAnchor:about.topAnchor constant:14.0],
        [aboutStack.bottomAnchor constraintEqualToAnchor:about.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:about];

    UIButton *clear = [self button:NCLRL(@"清除本地启动器数据") action:@selector(clearData) primary:NO];
    clear.backgroundColor = [UIColor colorWithRed:0.75 green:0.12 blue:0.12 alpha:0.10];
    [clear setTitleColor:[UIColor colorWithRed:0.75 green:0.12 blue:0.12 alpha:1.0]
                forState:UIControlStateNormal];
    [self.stack addArrangedSubview:clear];
}

- (void)openCrashAnalyzer {
    NCLRCrashAnalyzerController *analyzer = [NCLRCrashAnalyzerController new];
    analyzer.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:analyzer animated:YES completion:nil];
}

- (void)openDownloadQueue {
    NCLRDownloadQueueController *queue = [NCLRDownloadQueueController new];
    queue.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:queue animated:YES completion:nil];
}

- (void)openSystemMonitor {
    NCLRSystemMonitorController *monitor = [NCLRSystemMonitorController new];
    monitor.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:monitor animated:YES completion:nil];
}

- (void)replayOnboarding {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:NCLROnboardingCompletedKey];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NCLRL(@"首次启动引导")
                         message:NCLRL(@"下次启动应用时会重新显示三步引导。当前设置不会被修改。")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (UIView *)gyroCard {
    UIView *card = [self card];
    UILabel *title = [self label:NCLRL(@"陀螺仪视角") size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gyroscope"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    UISwitch *enabled = [[UISwitch alloc] init];
    enabled.onTintColor = NCLRAccent();
    enabled.on = NCLRInputPreferences.shared.gyroEnabled;
    enabled.accessibilityLabel = NCLRL(@"启用陀螺仪视角");
    [enabled addTarget:self action:@selector(gyroToggled:) forControlEvents:UIControlEventValueChanged];
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[icon, title, spacer, enabled]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    self.gyroSlider = [[UISlider alloc] init];
    self.gyroSlider.minimumValue = 0.25;
    self.gyroSlider.maximumValue = 2.5;
    self.gyroSlider.value = NCLRInputPreferences.shared.gyroSensitivity;
    self.gyroSlider.enabled = enabled.on;
    self.gyroSlider.minimumTrackTintColor = NCLRAccent();
    self.gyroSlider.accessibilityLabel = NCLRL(@"陀螺仪灵敏度");
    [self.gyroSlider addTarget:self action:@selector(gyroSensitivityChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *caption = [self label:NCLRL(@"灵敏度") size:12 weight:UIFontWeightMedium color:NCLRColor(0.76,0.76,0.76,1)];
    self.gyroValue = [self label:[NSString stringWithFormat:@"%.2f×", self.gyroSlider.value]
                           size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    self.gyroValue.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[caption, self.gyroSlider, self.gyroValue]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    self.gyroInvertXSwitch = [self gyroAxisSwitch:NCLRInputPreferences.shared.gyroInvertX
                                          label:NCLRL(@"反转 X 轴（左右）") enabled:enabled.on];
    self.gyroInvertYSwitch = [self gyroAxisSwitch:NCLRInputPreferences.shared.gyroInvertY
                                          label:NCLRL(@"反转 Y 轴（上下）") enabled:enabled.on];
    UIStackView *invertXRow = [self gyroAxisRow:self.gyroInvertXSwitch];
    UIStackView *invertYRow = [self gyroAxisRow:self.gyroInvertYSwitch];
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[header, row, invertXRow, invertYRow]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 5;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [self.gyroValue.widthAnchor constraintEqualToConstant:42],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    CMMotionManager *motion = [CMMotionManager new];
    if (!motion.gyroAvailable) {
        enabled.enabled = NO;
        self.gyroSlider.enabled = NO;
        self.gyroInvertXSwitch.enabled = NO;
        self.gyroInvertYSwitch.enabled = NO;
        title.text = NCLRL(@"此设备不支持陀螺仪");
    }
    return card;
}

- (UISwitch *)gyroAxisSwitch:(BOOL)on label:(NSString *)label enabled:(BOOL)enabled {
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = on;
    toggle.enabled = enabled;
    toggle.onTintColor = NCLRAccent();
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(gyroAxesChanged) forControlEvents:UIControlEventValueChanged];
    return toggle;
}

- (UIStackView *)gyroAxisRow:(UISwitch *)toggle {
    UILabel *label = [self label:toggle.accessibilityLabel size:12 weight:UIFontWeightMedium
                            color:NCLRColor(0.76, 0.76, 0.76, 1)];
    label.isAccessibilityElement = NO;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, [UIView new], toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return row;
}

- (void)gyroAxesChanged {
    NCLRInputPreferences *input = NCLRInputPreferences.shared;
    input.gyroInvertX = self.gyroInvertXSwitch.on;
    input.gyroInvertY = self.gyroInvertYSwitch.on;
    [input save];
}

- (UIView *)mouseCard {
    UIView *card = [self card];
    UILabel *title = [self label:NCLRL(@"外接鼠标") size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"computermouse"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[icon, title, spacer]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    UILabel *hint = [self label:NCLRL(@"键鼠接入时触控键自动隐藏。视角方向不合适时在这里校正，设置会保存。")
                            size:11 weight:UIFontWeightRegular
                           color:NCLRColor(0.66, 0.66, 0.66, 1)];
    hint.numberOfLines = 0;
    self.mouseSensitivitySlider = [[UISlider alloc] init];
    self.mouseSensitivitySlider.minimumValue = 0.5;
    self.mouseSensitivitySlider.maximumValue = 5.0;
    self.mouseSensitivitySlider.value = NCLRInputPreferences.shared.mouseSensitivity;
    self.mouseSensitivitySlider.minimumTrackTintColor = NCLRAccent();
    self.mouseSensitivitySlider.accessibilityLabel = NCLRL(@"鼠标灵敏度");
    [self.mouseSensitivitySlider addTarget:self
                                    action:@selector(mouseSensitivityChanged:)
                          forControlEvents:UIControlEventValueChanged];
    UILabel *sensCaption = [self label:NCLRL(@"灵敏度") size:12 weight:UIFontWeightMedium
                                color:NCLRColor(0.76, 0.76, 0.76, 1)];
    self.mouseSensitivityValue = [self label:[NSString stringWithFormat:@"%.2f×", self.mouseSensitivitySlider.value]
                                        size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    self.mouseSensitivityValue.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    UIStackView *sensRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sensCaption, self.mouseSensitivitySlider, self.mouseSensitivityValue]];
    sensRow.alignment = UIStackViewAlignmentCenter;
    sensRow.spacing = 10;
    self.mouseInvertXSwitch = [self mouseAxisSwitch:NCLRInputPreferences.shared.mouseInvertX
                                             label:NCLRL(@"反转 X 轴（左右）")];
    self.mouseInvertYSwitch = [self mouseAxisSwitch:NCLRInputPreferences.shared.mouseInvertY
                                             label:NCLRL(@"反转 Y 轴（上下）")];
    self.mouseSwapAxesSwitch = [self mouseAxisSwitch:NCLRInputPreferences.shared.mouseSwapAxes
                                              label:NCLRL(@"交换 X / Y 轴")];
    UISwitch *autoKeyboard = [[UISwitch alloc] init];
    autoKeyboard.on = NCLRAutoKeyboardEnabled();
    autoKeyboard.onTintColor = NCLRAccent();
    autoKeyboard.accessibilityLabel = NCLRL(@"自动弹出键盘");
    [autoKeyboard addTarget:self action:@selector(autoKeyboardChanged:)
           forControlEvents:UIControlEventValueChanged];
    UISwitch *pointerDot = [[UISwitch alloc] init];
    pointerDot.on = !NCLRInputPreferences.shared.hidePointerDot;
    pointerDot.onTintColor = NCLRAccent();
    pointerDot.accessibilityLabel = NCLRL(@"显示指针圆点");
    [pointerDot addTarget:self action:@selector(pointerDotChanged:)
         forControlEvents:UIControlEventValueChanged];
    self.hidePointerDotSwitch = pointerDot;
    UIStackView *pointerRow = [self mouseAxisRow:pointerDot];
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[
        header,
        hint,
        sensRow,
        [self mouseAxisRow:self.mouseInvertXSwitch],
        [self mouseAxisRow:self.mouseInvertYSwitch],
        [self mouseAxisRow:self.mouseSwapAxesSwitch],
        pointerRow,
        [self mouseAxisRow:autoKeyboard],
    ]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 5;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [self.mouseSensitivityValue.widthAnchor constraintEqualToConstant:46],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    return card;
}

- (UISwitch *)mouseAxisSwitch:(BOOL)on label:(NSString *)label {
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = on;
    toggle.onTintColor = NCLRAccent();
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(mouseAxesChanged) forControlEvents:UIControlEventValueChanged];
    return toggle;
}

- (UIStackView *)mouseAxisRow:(UISwitch *)toggle {
    UILabel *label = [self label:toggle.accessibilityLabel size:12 weight:UIFontWeightMedium
                            color:NCLRColor(0.76, 0.76, 0.76, 1)];
    label.isAccessibilityElement = NO;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, [UIView new], toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return row;
}

- (void)mouseAxesChanged {
    NCLRInputPreferences *input = NCLRInputPreferences.shared;
    input.mouseInvertX = self.mouseInvertXSwitch.on;
    input.mouseInvertY = self.mouseInvertYSwitch.on;
    input.mouseSwapAxes = self.mouseSwapAxesSwitch.on;
    [input save];
}

- (void)pointerDotChanged:(UISwitch *)sender {
    NCLRInputPreferences.shared.hidePointerDot = !sender.on;
    [NCLRInputPreferences.shared save];
}

- (void)autoKeyboardChanged:(UISwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.on forKey:@"nclr.autoKeyboard"];
}

- (void)mouseSensitivityChanged:(UISlider *)sender {
    self.mouseSensitivityValue.text = [NSString stringWithFormat:@"%.2f×", sender.value];
    NCLRInputPreferences.shared.mouseSensitivity = sender.value;
    [NCLRInputPreferences.shared save];
}

- (void)gyroToggled:(UISwitch *)sender {
    NCLRInputPreferences.shared.gyroEnabled = sender.on;
    self.gyroSlider.enabled = sender.on;
    self.gyroInvertXSwitch.enabled = sender.on;
    self.gyroInvertYSwitch.enabled = sender.on;
    [NCLRInputPreferences.shared save];
}

- (void)gyroSensitivityChanged:(UISlider *)sender {
    self.gyroValue.text = [NSString stringWithFormat:@"%.2f×", sender.value];
    NCLRInputPreferences.shared.gyroSensitivity = sender.value;
    [NCLRInputPreferences.shared save];
}

- (void)pageBlurChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn
                                               forKey:kNCLRPageTransitionBlurKey];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:NCLRPageTransitionBlurPreferenceChangedNotification
                      object:nil];
}

- (void)downloadSourceChanged:(UISegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.selectedSegmentIndex == 1
                                         forKey:kNCLRResourceMirrorKey];
}

- (void)downloadConcurrencyChanged:(UISlider *)sender {
    NSInteger value = (NSInteger)lroundf(sender.value);
    sender.value = (float)value;
    [[NSUserDefaults standardUserDefaults] setInteger:value forKey:kNCLRResourceConcurrencyKey];
    sender.accessibilityValue = [NSString stringWithFormat:@"%ld", (long)value];
    self.downloadConcurrencyValue.text = [NSString stringWithFormat:NCLRL(@"%ld 路"), (long)value];
}

- (void)wasmMemoryChanged:(UISlider *)sender {
    NSInteger value = (NSInteger)lroundf(sender.value / (float)kNCLRWasmMemoryStepMib) * kNCLRWasmMemoryStepMib;
    value = MAX(kNCLRWasmMemoryMinimumMib, MIN(kNCLRWasmMemoryMaximumMib, value));
    sender.value = (float)value;
    [[NSUserDefaults standardUserDefaults] setInteger:value forKey:kNCLRWasmMemoryMibKey];
    NCLRWriteWasmMemoryCap(value);
    sender.accessibilityValue = [NSString stringWithFormat:@"%ld MB", (long)value];
    self.wasmMemoryValue.text = [NSString stringWithFormat:@"%ld MB", (long)value];
}

- (void)themeChanged:(UISegmentedControl *)control {
    UIWindow *window = self.view.window;
    NCLRThemeSet((NCLRThemeMode)control.selectedSegmentIndex, window.traitCollection);
    window.overrideUserInterfaceStyle = NCLRThemeOverrideStyle();
    NCLRThemeResolveFromTraitCollection(window.traitCollection);
    Class rootClass = NSClassFromString(@"NCLRRootController");
    if (rootClass != Nil) {
        NSInteger page = [[window.rootViewController valueForKey:@"page"] integerValue];
        id root = [[rootClass alloc] init];
        [root setValue:@(page) forKey:@"initialPage"];
        window.rootViewController = root;
    }
}

- (void)languageChanged:(UISegmentedControl *)control {
    NCLRSetLanguageMode((NCLRLanguageMode)control.selectedSegmentIndex);
}

- (void)clearData {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"清除本地数据")
                                                                   message:NCLRL(@"会删除启动器配置、版本配置和模组文件，且不可恢复。")
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"清除") style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.configPath error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.modsDirectory error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.versionsDirectory error:nil];
            [NCLRStore.shared.versions removeAllObjects];
            [NCLRStore.shared.mods removeAllObjects];
            [NCLRStore.shared save];
            if (self.onDataChanged) self.onDataChanged();
        }]];
    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                 CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}
@end

@interface NCLRKeyCanvas : UIView
@property (nonatomic, copy) void (^layoutKeys)(void);
@end

@implementation NCLRKeyCanvas
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layoutKeys) self.layoutKeys();
}
@end

@interface NCLRGridOverlay : UIView
@end
@implementation NCLRGridOverlay
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetStrokeColorWithColor(ctx, [NCLRBorder() colorWithAlphaComponent:0.55].CGColor);
    CGContextSetLineWidth(ctx, 0.5);
    for (NSInteger i = 1; i < 10; i++) {
        CGFloat x = CGRectGetWidth(rect) * i / 10.0;
        CGFloat y = CGRectGetHeight(rect) * i / 10.0;
        CGContextMoveToPoint(ctx, x, 0); CGContextAddLineToPoint(ctx, x, CGRectGetHeight(rect));
        CGContextMoveToPoint(ctx, 0, y); CGContextAddLineToPoint(ctx, CGRectGetWidth(rect), y);
    }
    CGContextStrokePath(ctx);
    CGContextSetStrokeColorWithColor(ctx, NCLRBorder().CGColor);
    CGContextMoveToPoint(ctx, CGRectGetMidX(rect), 0);
    CGContextAddLineToPoint(ctx, CGRectGetMidX(rect), CGRectGetHeight(rect));
    CGContextMoveToPoint(ctx, 0, CGRectGetMidY(rect));
    CGContextAddLineToPoint(ctx, CGRectGetWidth(rect), CGRectGetMidY(rect));
    CGContextStrokePath(ctx);
}
@end

@implementation NCLRKeymapController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRColor(0.02, 0.02, 0.02, 1.0);
    self.scroll.delaysContentTouches = YES;
    self.scroll.canCancelContentTouches = YES;
    self.keyButtons = [NSMutableArray array];
    self.visibilitySwitches = [NSMutableDictionary dictionary];
    self.previewButtons = [NSMutableDictionary dictionary];
    self.undoStack = [NSMutableArray array];
    self.redoStack = [NSMutableArray array];
    [self setupPage];
    self.view.backgroundColor = NCLRCanvas();
    self.stack.spacing = 12;
    [self.stack addArrangedSubview:[self headerWithTitle:NCLRL(@"触控编辑")
                                                subtitle:NCLRL(@"拖动按键调整位置，接入键鼠时自动隐藏触控键")
                                             actionTitle:nil action:nil]];

    UIView *menu = [self card];
    self.menuToggle = [self button:NCLRL(@"触控设置  ▾") action:@selector(toggleMenu) primary:NO];
    self.menuToggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.menuToggle.titleLabel.font = NCLRPixelFont(14.0, UIFontWeightSemibold);
    self.sizePresetControl = [[UISegmentedControl alloc] initWithItems:@[NCLRL(@"小"), NCLRL(@"标准"), NCLRL(@"大")]];
    CGFloat currentSize = NCLRKeymap.shared.buttonSize;
    self.sizePresetControl.selectedSegmentIndex = currentSize <= 0.88 ? 0 : (currentSize >= 1.12 ? 2 : 1);
    [self.sizePresetControl addTarget:self action:@selector(sizePresetChanged:)
                     forControlEvents:UIControlEventValueChanged];

    UILabel *sizeLabel = [self label:NCLRL(@"按键大小") size:12.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sizeSlider = [[UISlider alloc] init];
    self.sizeSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.sizeSlider.minimumValue = 0.5f;
    self.sizeSlider.maximumValue = 2.5f;
    self.sizeSlider.value = NCLRKeymap.shared.buttonSize;
    self.sizeSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.sizeSlider addTarget:self action:@selector(sizeChanged:)
              forControlEvents:UIControlEventValueChanged];
    self.sizeValue = [self label:[NSString stringWithFormat:@"%.2fx", NCLRKeymap.shared.buttonSize]
                            size:11.0 weight:UIFontWeightSemibold
                           color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.sizeValue.textAlignment = NSTextAlignmentRight;
    self.sizeRow = [[UIStackView alloc] initWithArrangedSubviews:@[sizeLabel, self.sizeSlider, self.sizeValue]];
    self.sizeRow.axis = UILayoutConstraintAxisHorizontal;
    self.sizeRow.spacing = 10.0;
    self.sizeRow.alignment = UIStackViewAlignmentCenter;
    self.sizeRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sizeValue.widthAnchor constraintEqualToConstant:48.0].active = YES;

    UILabel *opacityLabel = [self label:NCLRL(@"按钮透明度") size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.opacitySlider = [[UISlider alloc] init];
    self.opacitySlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.opacitySlider.minimumValue = 0.15f;
    self.opacitySlider.maximumValue = 1.0f;
    self.opacitySlider.value = NCLRKeymap.shared.opacity;
    self.opacitySlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.opacitySlider addTarget:self action:@selector(opacityChanged:)
                 forControlEvents:UIControlEventValueChanged];
    self.opacityValue = [self label:[NSString stringWithFormat:@"%.0f%%", NCLRKeymap.shared.opacity * 100.0]
                                size:11.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.opacityValue.textAlignment = NSTextAlignmentRight;
    UIStackView *opacityRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[opacityLabel, self.opacitySlider, self.opacityValue]];
    opacityRow.axis = UILayoutConstraintAxisHorizontal;
    opacityRow.spacing = 10.0;
    opacityRow.alignment = UIStackViewAlignmentCenter;
    opacityRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.opacityValue.widthAnchor constraintEqualToConstant:48.0].active = YES;

    self.modeControl = [[UISegmentedControl alloc] initWithItems:
        @[NCLRL(@"摇杆·准心"), NCLRL(@"摇杆·触控"), NCLRL(@"十字键·触控"), NCLRL(@"十字键·准心")]];
    NSInteger modeIndex = [@[@"crosshair", @"tap", @"dpad"] indexOfObject:NCLRKeymap.shared.touchMode];
    if (modeIndex == 2 && NCLRKeymap.shared.splitControls) {
        modeIndex = 3;
    }
    self.modeControl.selectedSegmentIndex = modeIndex == NSNotFound ? 0 : modeIndex;
    [self.modeControl addTarget:self action:@selector(modeChanged:)
               forControlEvents:UIControlEventValueChanged];

    UILabel *dynamicLabel = [self label:NCLRL(@"动态摇杆") size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.dynamicSwitch = [[UISwitch alloc] init];
    self.dynamicSwitch.on = NCLRKeymap.shared.dynamicJoystick;
    [self.dynamicSwitch addTarget:self action:@selector(dynamicChanged:)
                 forControlEvents:UIControlEventValueChanged];
    UIView *dynamicSpacer = [[UIView alloc] init];
    UIStackView *dynamicRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[dynamicLabel, dynamicSpacer, self.dynamicSwitch]];
    dynamicRow.axis = UILayoutConstraintAxisHorizontal;
    dynamicRow.alignment = UIStackViewAlignmentCenter;
    UILabel *leftLabel = [self label:NCLRL(@"左手模式") size:12.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.leftHandedSwitch = [[UISwitch alloc] init];
    self.leftHandedSwitch.on = NCLRKeymap.shared.leftHanded;
    [self.leftHandedSwitch addTarget:self action:@selector(leftHandedChanged:)
                    forControlEvents:UIControlEventValueChanged];
    UIView *leftSpacer = [[UIView alloc] init];
    UIStackView *leftRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[leftLabel, leftSpacer, self.leftHandedSwitch]];
    leftRow.axis = UILayoutConstraintAxisHorizontal;
    leftRow.alignment = UIStackViewAlignmentCenter;

    UILabel *sprintLabel = [self label:NCLRL(@"摇杆冲刺") size:12.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.joystickSprintSwitch = [[UISwitch alloc] init];
    self.joystickSprintSwitch.on = NCLRKeymap.shared.joystickSprint;
    [self.joystickSprintSwitch addTarget:self action:@selector(joystickSprintChanged:)
                        forControlEvents:UIControlEventValueChanged];
    UIView *sprintSpacer = [[UIView alloc] init];
    UIStackView *sprintRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sprintLabel, sprintSpacer, self.joystickSprintSwitch]];
    sprintRow.axis = UILayoutConstraintAxisHorizontal;
    sprintRow.alignment = UIStackViewAlignmentCenter;

    UILabel *sensitivityLabel = [self label:NCLRL(@"视角灵敏度") size:12.0 weight:UIFontWeightSemibold
                                      color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sensitivitySlider = [[UISlider alloc] init];
    self.sensitivitySlider.minimumValue = 0.5f;
    self.sensitivitySlider.maximumValue = 2.0f;
    self.sensitivitySlider.value = NCLRKeymap.shared.sensitivity;
    self.sensitivitySlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.sensitivitySlider addTarget:self action:@selector(sensitivityChanged:)
                     forControlEvents:UIControlEventValueChanged];
    self.sensitivityValue = [self label:[NSString stringWithFormat:@"%.1fx", NCLRKeymap.shared.sensitivity]
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.sensitivityValue.textAlignment = NSTextAlignmentRight;
    UIStackView *sensitivityRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sensitivityLabel, self.sensitivitySlider, self.sensitivityValue]];
    sensitivityRow.axis = UILayoutConstraintAxisHorizontal;
    sensitivityRow.spacing = 10.0;
    sensitivityRow.alignment = UIStackViewAlignmentCenter;
    [self.sensitivityValue.widthAnchor constraintEqualToConstant:44.0].active = YES;
    UILabel *deadzoneLabel = [self label:NCLRL(@"摇杆死区") size:12.0 weight:UIFontWeightSemibold
                                    color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.deadzoneSlider = [[UISlider alloc] init];
    self.deadzoneSlider.minimumValue = 0.05f;
    self.deadzoneSlider.maximumValue = 0.35f;
    self.deadzoneSlider.value = NCLRKeymap.shared.joystickDeadzone;
    self.deadzoneSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.deadzoneSlider addTarget:self action:@selector(deadzoneChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.deadzoneValue = [self label:[NSString stringWithFormat:@"%.0f%%", NCLRKeymap.shared.joystickDeadzone * 100.0]
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.deadzoneValue.textAlignment = NSTextAlignmentRight;
    UIStackView *deadzoneRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[deadzoneLabel, self.deadzoneSlider, self.deadzoneValue]];
    deadzoneRow.axis = UILayoutConstraintAxisHorizontal;
    deadzoneRow.spacing = 10.0;
    deadzoneRow.alignment = UIStackViewAlignmentCenter;
    [self.deadzoneValue.widthAnchor constraintEqualToConstant:44.0].active = YES;

    UILabel *sprintButtonLabel = [self label:NCLRL(@"显示冲刺键") size:12.0 weight:UIFontWeightSemibold
                                        color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sprintButtonSwitch = [[UISwitch alloc] init];
    self.sprintButtonSwitch.on = NCLRKeymap.shared.sprintButton;
    [self.sprintButtonSwitch addTarget:self action:@selector(sprintButtonChanged:)
                      forControlEvents:UIControlEventValueChanged];
    UIView *sprintButtonSpacer = [[UIView alloc] init];
    UIStackView *sprintButtonRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sprintButtonLabel, sprintButtonSpacer, self.sprintButtonSwitch]];
    sprintButtonRow.axis = UILayoutConstraintAxisHorizontal;
    sprintButtonRow.alignment = UIStackViewAlignmentCenter;
    UILabel *iconLabelsLabel = [self label:NCLRL(@"图标标签") size:12.0 weight:UIFontWeightSemibold
                                     color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.iconLabelsSwitch = [[UISwitch alloc] init];
    self.iconLabelsSwitch.on = NCLRKeymap.shared.iconLabels;
    [self.iconLabelsSwitch addTarget:self action:@selector(iconLabelsChanged:)
                    forControlEvents:UIControlEventValueChanged];
    UIView *iconLabelsSpacer = [[UIView alloc] init];
    UIStackView *iconLabelsRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[iconLabelsLabel, iconLabelsSpacer, self.iconLabelsSwitch]];
    iconLabelsRow.axis = UILayoutConstraintAxisHorizontal;
    iconLabelsRow.alignment = UIStackViewAlignmentCenter;
    self.presetControl = [[UISegmentedControl alloc] initWithItems:@[@"FCL", NCLRL(@"经典"), NCLRL(@"极简")]];
    self.presetControl.selectedSegmentIndex = 0;
    [self.presetControl addTarget:self action:@selector(presetChanged:)
                 forControlEvents:UIControlEventValueChanged];
    self.styleControl = [[UISegmentedControl alloc] initWithItems:@[NCLRL(@"圆盘"), NCLRL(@"方框"), NCLRL(@"极简")]];
    self.styleControl.selectedSegmentIndex = NCLRKeymap.shared.buttonStyle;
    [self.styleControl addTarget:self action:@selector(styleChanged:)
                forControlEvents:UIControlEventValueChanged];
    UIStackView *settings = [[UIStackView alloc] initWithArrangedSubviews:
        @[self.styleControl, self.sizeRow, opacityRow,
          self.modeControl, dynamicRow, leftRow, sprintRow, sensitivityRow, deadzoneRow, sprintButtonRow, iconLabelsRow]];
    settings.axis = UILayoutConstraintAxisVertical;
    settings.spacing = 8.0;
    settings.hidden = YES;
    self.touchSettings = settings;
    UIStackView *menuStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.menuToggle, settings]];
    menuStack.axis = UILayoutConstraintAxisVertical;
    menuStack.spacing = 8.0;
    menuStack.translatesAutoresizingMaskIntoConstraints = NO;
    [menu addSubview:menuStack];
    [NSLayoutConstraint activateConstraints:@[
        [menuStack.leadingAnchor constraintEqualToAnchor:menu.leadingAnchor constant:12.0],
        [menuStack.trailingAnchor constraintEqualToAnchor:menu.trailingAnchor constant:-12.0],
        [menuStack.topAnchor constraintEqualToAnchor:menu.topAnchor constant:10.0],
        [menuStack.bottomAnchor constraintEqualToAnchor:menu.bottomAnchor constant:-10.0],
    ]];
    UIView *previewCard = [self card];
    self.canvasStatus = [self label:NCLRL(@"触控布局") size:15 weight:UIFontWeightSemibold
                              color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.canvasStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    self.undoTool = [self canvasTool:@"arrow.uturn.backward" label:NCLRL(@"撤销") action:@selector(undoTapped)];
    self.redoTool = [self canvasTool:@"arrow.uturn.forward" label:NCLRL(@"重做") action:@selector(redoTapped)];
    UIButton *keyboardTool = [self canvasTool:@"keyboard" label:NCLRL(@"编辑系统键盘按钮位置")
                                       action:@selector(editKeyboardOverlay)];
    self.gridTool = [self canvasTool:@"grid" label:NCLRL(@"显示或隐藏网格") action:@selector(toggleGrid)];
    self.canvasClose = [self canvasTool:@"arrow.up.left.and.arrow.down.right" label:NCLRL(@"全屏编辑") action:@selector(toggleCanvas)];
    UIButton *more = [self canvasTool:@"ellipsis" label:NCLRL(@"更多布局操作") action:NULL];
    __weak typeof(self) weakEditor = self;
    more.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:NCLRL(@"添加触控键") image:[UIImage systemImageNamed:@"plus"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor addKeyTapped]; }],
        [UIAction actionWithTitle:NCLRL(@"导入布局") image:[UIImage systemImageNamed:@"square.and.arrow.down"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor importKeymap]; }],
        [UIAction actionWithTitle:NCLRL(@"导出布局") image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor exportKeymap]; }],
        [UIAction actionWithTitle:NCLRL(@"重置布局") image:[UIImage systemImageNamed:@"arrow.counterclockwise"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor resetLayoutTapped]; }],
    ]];
    more.showsMenuAsPrimaryAction = YES;
    UIButton *addKeyTool = [self canvasTool:@"plus" label:NCLRL(@"添加触控键") action:@selector(addKeyTapped)];
    UIStackView *toolbar = [[UIStackView alloc] initWithArrangedSubviews:
        @[self.canvasStatus, self.undoTool, self.redoTool, addKeyTool, keyboardTool,
          self.gridTool, self.canvasClose, more]];
    toolbar.alignment = UIStackViewAlignmentCenter;
    toolbar.spacing = 2;
    toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.canvasStatus setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                       forAxis:UILayoutConstraintAxisHorizontal];
    [self updateCanvasTools];
    NCLRKeyCanvas *keyCanvas = [[NCLRKeyCanvas alloc] init];
    __weak typeof(self) weakLayout = self;
    keyCanvas.layoutKeys = ^{ [weakLayout layoutPreviewKeys]; };
    self.preview = keyCanvas;
    self.preview.translatesAutoresizingMaskIntoConstraints = NO;
    self.preview.backgroundColor = NCLRSunkenSurface();
    self.preview.layer.cornerRadius = 12.0;
    self.preview.clipsToBounds = YES;
    self.layoutScreenControl = [[UISegmentedControl alloc] initWithItems:@[NCLRL(@"游戏内"), NCLRL(@"背包"), NCLRL(@"暂停")]];
    self.layoutScreenControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.layoutScreenControl.selectedSegmentIndex = 0;
    self.layoutScreenControl.accessibilityLabel = NCLRL(@"选择触控布局界面");
    [self.layoutScreenControl addTarget:self action:@selector(layoutScreenChanged)
                       forControlEvents:UIControlEventValueChanged];
    [previewCard addSubview:toolbar];
    [previewCard addSubview:self.layoutScreenControl];
    [previewCard addSubview:self.preview];
    self.previewCard = previewCard;
    self.previewHeight = [self.preview.heightAnchor constraintEqualToConstant:200.0];
    [NSLayoutConstraint activateConstraints:@[
        [toolbar.leadingAnchor constraintEqualToAnchor:previewCard.leadingAnchor constant:12],
        [toolbar.trailingAnchor constraintEqualToAnchor:previewCard.trailingAnchor constant:-8],
        [toolbar.topAnchor constraintEqualToAnchor:previewCard.topAnchor constant:4],
        [self.preview.centerXAnchor constraintEqualToAnchor:previewCard.centerXAnchor],
        [self.layoutScreenControl.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor],
        [self.layoutScreenControl.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor],
        [self.layoutScreenControl.topAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:2],
        [self.preview.topAnchor constraintEqualToAnchor:self.layoutScreenControl.bottomAnchor constant:8],
        [self.preview.widthAnchor constraintLessThanOrEqualToAnchor:previewCard.widthAnchor constant:-24.0],
        [self.preview.bottomAnchor constraintEqualToAnchor:previewCard.bottomAnchor constant:-10.0],
        self.previewHeight,
    ]];
    NSLayoutConstraint *previewAspect = [self.preview.widthAnchor constraintEqualToAnchor:self.preview.heightAnchor multiplier:16.0 / 9.0];
    previewAspect.priority = 999.0;
    previewAspect.active = YES;
    self.grid = [[NCLRGridOverlay alloc] initWithFrame:self.preview.bounds];
    self.grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.grid.userInteractionEnabled = NO;
    self.grid.backgroundColor = UIColor.clearColor;
    [self.preview addSubview:self.grid];
    [self updateCanvasTools];

    self.selection = [[UIView alloc] initWithFrame:CGRectZero];
    self.selection.userInteractionEnabled = NO;
    self.selection.backgroundColor = [NCLRAccent() colorWithAlphaComponent:0.16];
    self.selection.layer.cornerRadius = 10.0;
    self.selection.hidden = YES;
    [self.preview addSubview:self.selection];

    self.resizeHandle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 24, 24)];
    self.resizeHandle.backgroundColor = NCLRAccent();
    self.resizeHandle.layer.cornerRadius = 12.0;
    self.resizeHandle.hidden = YES;
    self.resizeHandle.userInteractionEnabled = YES;
    [self.resizeHandle addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                                   action:@selector(resizeKey:)]];
    [self.preview addSubview:self.resizeHandle];

    [self refreshPreviewButtons];
    UIView *keyCard = [self card];
    self.keyEditTitle = [self label:NCLRL(@"选择画布上的按键")
                               size:13.0 weight:UIFontWeightSemibold
                              color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    UILabel *keySizeLabel = [self label:NCLRL(@"高度") size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    UILabel *keyWidthLabel = [self label:NCLRL(@"宽度") size:12.0 weight:UIFontWeightSemibold
                                   color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.keyWidthSlider = [[UISlider alloc] init];
    self.keyWidthSlider.minimumValue = 0.045f;
    self.keyWidthSlider.maximumValue = 1.0f;
    self.keyWidthSlider.value = 0.12f;
    [self.keyWidthSlider addTarget:self action:@selector(keySizeEditingStarted)
                  forControlEvents:UIControlEventTouchDown];
    [self.keyWidthSlider addTarget:self action:@selector(keySizeEditingFinished)
                  forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.keyWidthSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.keyWidthSlider addTarget:self action:@selector(keyWidthChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.keyWidthValue = [self label:@"0.12" size:11.0 weight:UIFontWeightSemibold
                             color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.keyWidthSlider.enabled = NO;
    self.keyWidthValue.textAlignment = NSTextAlignmentRight;
    [self.keyWidthValue.widthAnchor constraintEqualToConstant:48.0].active = YES;
    UIStackView *keyWidthRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keyWidthLabel, self.keyWidthSlider, self.keyWidthValue]];
    keyWidthRow.axis = UILayoutConstraintAxisHorizontal;
    keyWidthRow.spacing = 10.0;
    keyWidthRow.alignment = UIStackViewAlignmentCenter;
    self.keySizeSlider = [[UISlider alloc] init];
    self.keySizeSlider.minimumValue = 0.045f;
    self.keySizeSlider.maximumValue = 0.45f;
    self.keySizeSlider.value = 0.12f;
    [self.keySizeSlider addTarget:self action:@selector(keySizeEditingStarted)
                  forControlEvents:UIControlEventTouchDown];
    [self.keySizeSlider addTarget:self action:@selector(keySizeEditingFinished)
                  forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.keySizeSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.keySizeSlider addTarget:self action:@selector(keySizeChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.keySizeValue = [self label:@"0.12" size:11.0 weight:UIFontWeightSemibold
                             color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.keySizeSlider.enabled = NO;
    self.keySizeValue.textAlignment = NSTextAlignmentRight;
    [self.keySizeValue.widthAnchor constraintEqualToConstant:48.0].active = YES;
    UIStackView *keySizeRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keySizeLabel, self.keySizeSlider, self.keySizeValue]];
    keySizeRow.axis = UILayoutConstraintAxisHorizontal;
    keySizeRow.spacing = 10.0;
    keySizeRow.alignment = UIStackViewAlignmentCenter;
    UILabel *keyVisibleLabel = [self label:NCLRL(@"显示") size:12.0 weight:UIFontWeightSemibold
                                    color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.keyVisibleSwitch = [[UISwitch alloc] init];
    self.keyVisibleSwitch.enabled = NO;
    self.keyVisibleSwitch.accessibilityLabel = NCLRL(@"在游戏中显示此按键");
    [self.keyVisibleSwitch addTarget:self action:@selector(keyVisibleChanged:)
                     forControlEvents:UIControlEventValueChanged];
    UIStackView *keyVisibleRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keyVisibleLabel, self.keyVisibleSwitch]];
    keyVisibleRow.axis = UILayoutConstraintAxisHorizontal;
    keyVisibleRow.alignment = UIStackViewAlignmentCenter;
    keyVisibleRow.spacing = 6;
    self.triggerControl = [[UISegmentedControl alloc] initWithItems:@[NCLRL(@"点按"), NCLRL(@"切换")]];
    self.triggerControl.accessibilityLabel = NCLRL(@"按键触发方式");
    self.triggerControl.enabled = NO;
    self.triggerControl.selectedSegmentIndex = 0;
    [self.triggerControl addTarget:self action:@selector(triggerChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *swipeThroughLabel = [self label:NCLRL(@"穿透滑屏") size:12.0 weight:UIFontWeightSemibold
                                         color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.swipeThroughSwitch = [[UISwitch alloc] init];
    self.swipeThroughSwitch.enabled = NO;
    self.swipeThroughSwitch.onTintColor = NCLRAccent();
    self.swipeThroughSwitch.accessibilityLabel = NCLRL(@"允许拖动穿过此按键转动视角");
    [self.swipeThroughSwitch addTarget:self action:@selector(swipeThroughChanged:)
                      forControlEvents:UIControlEventValueChanged];
    UIStackView *swipeThroughRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[swipeThroughLabel, [UIView new], self.swipeThroughSwitch]];
    swipeThroughRow.axis = UILayoutConstraintAxisHorizontal;
    swipeThroughRow.alignment = UIStackViewAlignmentCenter;
    swipeThroughRow.spacing = 8;
    UILabel *inspectorTitle = [self eyebrow:NCLRL(@"选中按键")];
    inspectorTitle.textColor = NCLRAccent();
    self.keyEditTitle.numberOfLines = 1;
    [self.keyEditTitle setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                      forAxis:UILayoutConstraintAxisHorizontal];
    self.deleteKeyButton = [self button:NCLRL(@"删除按键") action:@selector(deleteSelectedKey) primary:NO];
    self.deleteKeyButton.enabled = NO;
    [self.deleteKeyButton setTitleColor:NCLRDarkMode ? [UIColor colorWithRed:1 green:0.57 blue:0.57 alpha:1]
                                                   : [UIColor colorWithRed:0.62 green:0.12 blue:0.17 alpha:1]
                               forState:UIControlStateNormal];
    self.keyCoordinates = [self label:@"X —   Y —" size:12 weight:UIFontWeightMedium color:NCLRAccent()];
    self.keyCoordinates.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    NSMutableArray<UIView *> *inspector = [@[inspectorTitle, self.keyEditTitle, self.keyCoordinates] mutableCopy];
    for (NSString *axis in @[@"X", @"Y"]) {
        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0.025;
        slider.maximumValue = 0.975;
        slider.enabled = NO;
        slider.accessibilityLabel = [axis stringByAppendingString:NCLRL(@" 坐标")];
        slider.minimumTrackTintColor = NCLRAccent();
        [slider addTarget:self action:@selector(keySizeEditingStarted) forControlEvents:UIControlEventTouchDown];
        [slider addTarget:self action:@selector(keySizeEditingFinished)
         forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [slider addTarget:self action:@selector(keyCoordinateChanged:) forControlEvents:UIControlEventValueChanged];
        if ([axis isEqualToString:@"X"]) self.keyXSlider = slider; else self.keyYSlider = slider;
        UILabel *axisLabel = [self label:axis size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[axisLabel, slider]];
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 10;
        [inspector addObject:row];
    }
    [inspector addObjectsFromArray:@[keyWidthRow, keySizeRow, keyVisibleRow,
                                      self.triggerControl, swipeThroughRow, self.deleteKeyButton]];
    UIStackView *keyStack = [[UIStackView alloc] initWithArrangedSubviews:inspector];
    keyStack.axis = UILayoutConstraintAxisVertical;
    keyStack.spacing = 9.0;
    keyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [keyCard addSubview:keyStack];
    [NSLayoutConstraint activateConstraints:@[
        [keyStack.leadingAnchor constraintEqualToAnchor:keyCard.leadingAnchor constant:16.0],
        [keyStack.trailingAnchor constraintEqualToAnchor:keyCard.trailingAnchor constant:-16.0],
        [keyStack.topAnchor constraintEqualToAnchor:keyCard.topAnchor constant:14.0],
        [keyStack.bottomAnchor constraintEqualToAnchor:keyCard.bottomAnchor constant:-14.0],
    ]];
    self.editorInspector = keyCard;
    self.inspectorWidth = [keyCard.widthAnchor constraintEqualToConstant:222];
    self.editorWorkspace = [[UIStackView alloc] initWithArrangedSubviews:@[previewCard, keyCard]];
    self.editorWorkspace.axis = UILayoutConstraintAxisVertical;
    self.editorWorkspace.spacing = 12;
    [self.stack addArrangedSubview:self.editorWorkspace];
    UIButton *keyboardLayout = [self button:NCLRL(@"编辑系统键盘按钮位置")
                                     action:@selector(editKeyboardOverlay) primary:NO];
    [self.stack addArrangedSubview:keyboardLayout];
    [self.stack addArrangedSubview:menu];

    UIButton *save = [self button:NCLRL(@"保存") action:@selector(saveKeymap) primary:YES];
    UIButton *exit = [self button:NCLRL(@"退出") action:@selector(exitKeymap) primary:NO];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[save, exit]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 10.0;
    actions.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:actions];
}

- (void)refreshPreviewButtons {
    NSMutableArray<NSString *> *canvasKeys = [NCLRKeymap.shared.bindings.allKeys mutableCopy];
    for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
        NSString *identifier = item[@"id"];
        if (identifier.length > 0) [canvasKeys addObject:identifier];
    }
    for (NSString *key in canvasKeys) {
        if (self.previewButtons[key] || [key isEqualToString:@"forward"] || [key isEqualToString:@"back"] ||
            [key isEqualToString:@"left"] || [key isEqualToString:@"right"]) {
            continue;
        }
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.accessibilityIdentifier = key;
        BOOL move = [key isEqualToString:@"move"];
        if (move) {
            [button setTitle:nil forState:UIControlStateNormal];
            button.backgroundColor = NCLRSurface();
            UIView *knob = [[UIView alloc] initWithFrame:CGRectZero];
            knob.tag = 991;
            knob.userInteractionEnabled = NO;
            knob.backgroundColor = NCLRAccent();
            knob.layer.cornerRadius = 8.0;
            [button addSubview:knob];
            UILabel *caption = [self label:NCLRL(@"移动") size:9.0 weight:UIFontWeightSemibold
                                         color:NCLRColor(0.92, 0.92, 0.92, 1.0)];
            caption.tag = 992;
            caption.textAlignment = NSTextAlignmentCenter;
            caption.userInteractionEnabled = NO;
            caption.translatesAutoresizingMaskIntoConstraints = YES;
            [button addSubview:caption];
        } else {
            NSString *binding = [NCLRKeymap.shared labelForCanvasKey:key];
            button.accessibilityLabel = binding;
            NSString *caption = [binding isEqualToString:@"MouseLeft"] ? NCLRL(@"左键")
                : [binding isEqualToString:@"MouseRight"] ? NCLRL(@"右键")
                : [binding isEqualToString:@"MouseMiddle"] ? NCLRL(@"中键")
                : [binding isEqualToString:@"Space"] ? NCLRL(@"空格") : NCLRL(binding);
            [button setTitle:caption forState:UIControlStateNormal];
            [button setTitleColor:NCLRColor(0.04, 0.04, 0.04, 1.0) forState:UIControlStateNormal];
            button.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold];
            button.backgroundColor = NCLRColor(0.95, 0.95, 0.95, 0.86);
            button.layer.cornerRadius = 8.0;
        }
        [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(dragKey:)]];
        [button addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(tapKey:)]];
        [self.preview addSubview:button];
        self.previewButtons[key] = button;
    }
    [self.preview bringSubviewToFront:self.selection];
    [self.preview bringSubviewToFront:self.resizeHandle];
    [self.preview setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    BOOL wide = !self.canvasFullscreen && CGRectGetWidth(self.view.bounds) >= 720;
    UILayoutConstraintAxis axis = wide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    if (self.editorWorkspace.axis != axis) {
        self.inspectorWidth.active = NO;
        self.editorWorkspace.axis = axis;
        self.inspectorWidth.active = wide;
    }
    // The preview follows the window instead of a fixed 200 points: on a short
    // landscape phone it shrinks so the toolbar and the inspector stay reachable
    // without scrolling, and on a tablet it grows a little.
    if (self.previewHeight) {
        CGFloat height = CGRectGetHeight(self.view.bounds);
        self.previewHeight.constant = MIN(240.0, MAX(132.0, height * 0.32));
    }
}

- (UIButton *)canvasTool:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tintColor = NCLRColor(0.94, 0.94, 0.94, 1.0);
    button.accessibilityLabel = label;
    [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:44],
        [button.heightAnchor constraintEqualToConstant:44],
    ]];
    if (action) [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)updateCanvasTools {
    self.undoTool.enabled = self.undoStack.count > 0;
    self.redoTool.enabled = self.redoStack.count > 0;
    self.gridTool.tintColor = self.grid.hidden ? NCLRColor(0.94, 0.94, 0.94, 1.0) : NCLRAccent();
    self.gridTool.accessibilityValue = self.grid.hidden ? NCLRL(@"已隐藏") : NCLRL(@"已显示");
}

- (void)toggleMenu {
    self.touchSettings.hidden = !self.touchSettings.hidden;
    [self.menuToggle setTitle:(self.touchSettings.hidden ? NCLRL(@"触控设置  ▾") : NCLRL(@"触控设置  ▴"))
                     forState:UIControlStateNormal];
}

- (void)sizePresetChanged:(UISegmentedControl *)control {
    CGFloat sizes[3] = {0.85, 1.0, 1.15};
    self.sizeSlider.value = sizes[control.selectedSegmentIndex];
    [self sizeChanged:self.sizeSlider];
}

- (void)sizeChanged:(UISlider *)slider {
    self.sizeValue.text = [NSString stringWithFormat:@"%.2fx", slider.value];
    NCLRKeymap.shared.buttonSize = slider.value;
    for (UIButton *button in self.keyButtons) {
        button.titleLabel.font = [UIFont monospacedSystemFontOfSize:14.0 * slider.value
                                                              weight:UIFontWeightSemibold];
    }
    [self.preview setNeedsLayout];
}

- (BOOL)showsKeyOnCanvas:(NSString *)key {
    NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
    if (screen == 1 || screen == 2) {
        NSString *screenName = screen == 1 ? @"inventory" : @"pause";
        for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
            if ([item[@"id"] isEqual:key] && [item[@"screen"] isEqual:screenName]) return YES;
        }
        if (screen == 1) {
            return [key isEqualToString:NCLRInventoryEscape] ||
                   [key isEqualToString:NCLRInventoryKeyboard];
        }
        return [key isEqualToString:NCLRPauseEscape] ||
               [key isEqualToString:NCLRPauseKeyboard];
    }
    return !NCLRIsMenuKey(key) && ![NCLRKeymap.shared isMenuCanvasKey:key];
}

- (void)layoutScreenChanged {
    NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
    NSString *key = screen == 1 ? NCLRInventoryEscape : screen == 2 ? NCLRPauseEscape : nil;
    [self selectKey:key];
}

- (void)updateCoordinateReadout {
    NSDictionary *position = self.selectedKey ? NCLRKeymap.shared.positions[self.selectedKey] : nil;
    self.keyXSlider.enabled = position != nil;
    self.keyYSlider.enabled = position != nil;
    if (!position) {
        self.keyCoordinates.text = @"X —   Y —";
        return;
    }
    self.keyXSlider.value = [position[@"x"] doubleValue];
    self.keyYSlider.value = [position[@"y"] doubleValue];
    self.keyCoordinates.text = [NSString stringWithFormat:@"X %.1f%%   Y %.1f%%",
        100 * [position[@"x"] doubleValue], 100 * [position[@"y"] doubleValue]];
}

- (void)keyCoordinateChanged:(UISlider *)sender {
    if (!self.selectedKey.length) return;
    NSMutableDictionary *position = [NCLRKeymap.shared.positions[self.selectedKey] mutableCopy];
    if (!position) return;
    NSDictionary *before = sender.isTracking ? nil : [self keyLayoutSnapshot];
    position[sender == self.keyXSlider ? @"x" : @"y"] = @(sender.value);
    NCLRKeymap.shared.positions[self.selectedKey] = position;
    if (before) {
        [self pushUndo:before];
        [NCLRKeymap.shared save];
    }
    [self updateCoordinateReadout];
    [self.preview setNeedsLayout];
}

- (void)layoutPreviewKeys {
    if (self.preview.bounds.size.width <= 0.0 || self.preview.bounds.size.height <= 0.0) {
        return;
    }
    self.grid.frame = self.preview.bounds;
    for (NSString *key in self.previewButtons) {
        UIButton *button = self.previewButtons[key];
        // A menu key added here lives in `menuKeys`, not `bindings`; requiring a
        // binding hid it from the editor while the game still drew it on the
        // pause/inventory screen.
        BOOL exists = NCLRKeymap.shared.bindings[key] != nil ||
            [NCLRKeymap.shared isMenuCanvasKey:key];
        button.hidden = ![self showsKeyOnCanvas:key] ||
            [NCLRKeymap.shared.deletedKeys containsObject:key] || !exists;
        if (button.hidden) continue;
        NSDictionary *position = key.length ? NCLRKeymap.shared.positions[key] : nil;
        if (position == nil) position = @{ @"x" : @0.5, @"y" : @0.5, @"size" : @0.08, @"width" : @0.08 };
        CGFloat x = [position[@"x"] doubleValue];
        CGFloat y = [position[@"y"] doubleValue];
        CGRect area = [self previewContentRect];
        BOOL menuKey = NCLRIsMenuKey(key);
        CGFloat scale = menuKey ? 1.0 : NCLRKeymap.shared.buttonSize;
        CGFloat size = [position[@"size"] doubleValue] * area.size.height * scale;
        CGFloat width = NCLRKeyWidthForPosition(position, key) * area.size.height * scale;
        size = MIN(area.size.height, MAX(menuKey ? 1.0 : 26.0, size));
        width = MIN(area.size.width, MAX(menuKey ? 1.0 : 26.0, width));
        CGFloat centerX = area.origin.x + x * area.size.width;
        CGFloat centerY = area.origin.y + y * area.size.height;
        centerX = MAX(CGRectGetMinX(area) + width / 2.0,
                      MIN(CGRectGetMaxX(area) - width / 2.0, centerX));
        centerY = MAX(CGRectGetMinY(area) + size / 2.0,
                      MIN(CGRectGetMaxY(area) - size / 2.0, centerY));
        button.frame = CGRectMake(centerX - width / 2.0, centerY - size / 2.0, width, size);
        button.titleLabel.font = [UIFont monospacedSystemFontOfSize:MAX(9.0, 11.0 * NCLRKeymap.shared.buttonSize)
                                                              weight:UIFontWeightBold];
        BOOL move = [key isEqualToString:@"move"];
        BOOL hidden = [NCLRKeymap.shared isHidden:key];
        BOOL selected = [key isEqualToString:self.selectedKey];
        button.alpha = 1.0;
        UIColor *keyInk = hidden || move ? NCLRColor(0.95, 0.95, 0.95, 1.0)
            : NCLRDarkMode ? UIColor.blackColor : UIColor.whiteColor;
        button.backgroundColor = hidden || move ? NCLRSurface() : NCLRAccent();
        [button setTitleColor:keyInk forState:UIControlStateNormal];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.65;
        button.accessibilityValue = hidden ? NCLRL(@"游戏中隐藏") : NCLRL(@"游戏中显示");
        button.layer.cornerRadius = move ? size / 2.0 : 8.0;
        UIView *knob = [button viewWithTag:991];
        UILabel *caption = (UILabel *)[button viewWithTag:992];
        if (move) {
            CGFloat knobSize = MAX(18.0, size * 0.42);
            knob.frame = CGRectMake((size - knobSize) / 2.0, (size - knobSize) / 2.0 - 4.0, knobSize, knobSize);
            knob.layer.cornerRadius = knobSize / 2.0;
            caption.frame = CGRectMake(0.0, size - 18.0, size, 14.0);
        }
    }
    [self updateSelection];
}

- (void)selectKey:(NSString *)key {
    BOOL menuCanvasKey = [NCLRKeymap.shared isMenuCanvasKey:key];
    if (key && ([NCLRKeymap.shared.deletedKeys containsObject:key] ||
                (!NCLRKeymap.shared.bindings[key] && !menuCanvasKey))) key = nil;
    self.selectedKey = key;
    self.deleteKeyButton.enabled = key.length > 0 && (!NCLRIsMenuKey(key));
    self.triggerControl.enabled = key.length > 0 && !NCLRIsMenuKey(key) && !menuCanvasKey && ![key isEqualToString:@"move"];
    self.triggerControl.selectedSegmentIndex = key.length > 0 &&
        [NCLRKeymap.shared.triggerModes[key] isEqualToString:@"toggle"] ? 1 : 0;
    self.swipeThroughSwitch.enabled = key.length > 0 && !NCLRIsMenuKey(key) &&
        !menuCanvasKey && ![key isEqualToString:@"move"] &&
        ![key isEqualToString:@"keyboard"];
    self.swipeThroughSwitch.on = key.length > 0 &&
        [NCLRKeymap.shared.swipeThroughKeys containsObject:key];
    self.keySizeSlider.enabled = key.length > 0;
    self.keyVisibleSwitch.enabled = key.length > 0 && !NCLRIsMenuKey(key) && !menuCanvasKey;
    NSDictionary *position = key.length ? NCLRKeymap.shared.positions[key] : nil;
    CGFloat size = [position[@"size"] doubleValue];
    if (size <= 0.0) size = 0.12;
    CGFloat width = position ? NCLRKeyWidthForPosition(position, key) : 0.12;
    self.keySizeSlider.value = size;
    self.keySizeValue.text = [NSString stringWithFormat:@"%.2f", size];
    self.keyWidthSlider.value = width;
    self.keyWidthValue.text = [NSString stringWithFormat:@"%.2f", width];
    self.keyWidthSlider.enabled = key.length > 0;
    self.keyVisibleSwitch.on = key.length > 0 && ![NCLRKeymap.shared isHidden:key];
    NSString *caption = key.length ? [self.previewButtons[key] titleForState:UIControlStateNormal] : nil;
    self.keyEditTitle.text = key.length > 0 ? (caption ?: NCLRL(@"移动摇杆")) : NCLRL(@"选择画布上的按键");
    self.canvasStatus.text = caption ?: NCLRL(@"触控布局");
    [self updateCoordinateReadout];
    [self updateCanvasTools];
    [self.preview setNeedsLayout];
}

- (NSDictionary *)keyLayoutSnapshot {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    return @{@"positions": [keymap.positions copy], @"hidden": [keymap.hiddenKeys copy],
             @"bindings": [keymap.bindings copy], @"deletedKeys": [keymap.deletedKeys copy],
             @"menuKeys": [keymap.menuKeys mutableCopy],
             @"triggerModes": [keymap.triggerModes copy] ?: @{},
             @"swipeThrough": [keymap.swipeThroughKeys copy] ?: [NSSet set]};
}

- (void)deleteSelectedKey {
    NSString *key = self.selectedKey;
    if (!key.length || NCLRIsMenuKey(key)) return;
    NSDictionary *before = [self keyLayoutSnapshot];
    if ([NCLRKeymap.shared isMenuCanvasKey:key]) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
            if (![item[@"id"] isEqual:key]) [kept addObject:item];
        }
        NCLRKeymap.shared.menuKeys = kept;
        [NCLRKeymap.shared.positions removeObjectForKey:key];
    } else {
        [NCLRKeymap.shared.deletedKeys addObject:key];
    }
    [NCLRKeymap.shared.swipeThroughKeys removeObject:key];
    [self pushUndo:before];
    [NCLRKeymap.shared save];
    [self selectKey:nil];
}

- (void)restoreKeyLayoutSnapshot:(NSDictionary *)snapshot {
    NCLRKeymap *keys = NCLRKeymap.shared;
    keys.positions = [snapshot[@"positions"] mutableCopy];
    keys.hiddenKeys = [snapshot[@"hidden"] mutableCopy];
    keys.bindings = [snapshot[@"bindings"] mutableCopy];
    keys.deletedKeys = [snapshot[@"deletedKeys"] mutableCopy];
    keys.menuKeys = [snapshot[@"menuKeys"] mutableCopy] ?: [NSMutableArray array];
    keys.triggerModes = [snapshot[@"triggerModes"] mutableCopy];
    keys.swipeThroughKeys = [snapshot[@"swipeThrough"] mutableCopy] ?: [NSMutableSet set];
    [keys save];
    [self refreshPreviewButtons];
    [self selectKey:self.selectedKey];
}

- (void)triggerChanged:(UISegmentedControl *)sender {
    if (!sender.enabled || self.selectedKey.length == 0) return;
    NCLRKeymap *keymap = NCLRKeymap.shared;
    NSDictionary *before = [self keyLayoutSnapshot];
    if (!keymap.triggerModes) keymap.triggerModes = [NSMutableDictionary dictionary];
    keymap.triggerModes[self.selectedKey] = sender.selectedSegmentIndex == 1 ? @"toggle" : @"tap";
    [self pushUndo:before];
    [keymap save];
}

- (void)swipeThroughChanged:(UISwitch *)sender {
    if (!sender.enabled || self.selectedKey.length == 0) return;
    NCLRKeymap *keymap = NCLRKeymap.shared;
    NSDictionary *before = [self keyLayoutSnapshot];
    if (!keymap.swipeThroughKeys) keymap.swipeThroughKeys = [NSMutableSet set];
    if (sender.on) [keymap.swipeThroughKeys addObject:self.selectedKey];
    else [keymap.swipeThroughKeys removeObject:self.selectedKey];
    [self pushUndo:before];
    [keymap save];
}

- (void)keySizeEditingStarted {
    self.gestureStartPositions = [self keyLayoutSnapshot];
}

- (void)keySizeEditingFinished {
    [self pushUndo:self.gestureStartPositions];
    self.gestureStartPositions = nil;
    [NCLRKeymap.shared save];
}

- (void)keySizeChanged:(UISlider *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : @(sender.value),
        @"width" : @(NCLRKeyWidthForPosition(old, self.selectedKey)),
    };
    self.keySizeValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    if (!sender.isTracking) [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)keyWidthChanged:(UISlider *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : old[@"size"] ?: @0.12,
        @"width" : @(sender.value),
    };
    self.keyWidthValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    if (!sender.isTracking) [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)keyVisibleChanged:(UISwitch *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *before = [self keyLayoutSnapshot];
    [NCLRKeymap.shared setHidden:!sender.on forKey:self.selectedKey];
    [self pushUndo:before];
    [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)updateSelection {
    if (self.selectedKey.length == 0) {
        self.selection.hidden = YES;
        self.resizeHandle.hidden = YES;
        return;
    }
    UIButton *button = self.previewButtons[self.selectedKey];
    if (button == nil) {
        self.selection.hidden = YES;
        self.resizeHandle.hidden = YES;
        return;
    }
    CGRect frame = CGRectInset(button.frame, -3.0, -3.0);
    self.selection.frame = frame;
    self.selection.hidden = NO;
    self.resizeHandle.center = CGPointMake(CGRectGetMaxX(frame), CGRectGetMaxY(frame));
    self.resizeHandle.hidden = NO;
}

- (void)tapKey:(UITapGestureRecognizer *)sender {
    UIButton *button = (UIButton *)sender.view;
    [self selectKey:button.accessibilityIdentifier];
}

- (void)dragKey:(UIPanGestureRecognizer *)sender {
    UIButton *button = (UIButton *)sender.view;
    NSString *key = button.accessibilityIdentifier;
    if (key.length == 0) {
        return;
    }
    CGRect area = [self previewContentRect];
    if (CGRectIsEmpty(area)) return;
    if (sender.state == UIGestureRecognizerStateBegan) {
        [self selectKey:key];
        NSDictionary *savedPosition = NCLRKeymap.shared.positions[key];
        CGFloat x = [savedPosition[@"x"] doubleValue];
        CGFloat y = [savedPosition[@"y"] doubleValue];
        self.dragStartCenter = savedPosition
            ? CGPointMake(area.origin.x + x * area.size.width, area.origin.y + y * area.size.height)
            : button.center;
        self.gestureStartPositions = [self keyLayoutSnapshot];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    }
    CGPoint translation = [sender translationInView:self.preview];
    CGFloat cx = self.dragStartCenter.x + translation.x;
    CGFloat cy = self.dragStartCenter.y + translation.y;
    CGFloat x = MAX(0.025, MIN(0.975, (cx - area.origin.x) / area.size.width));
    CGFloat y = MAX(0.025, MIN(0.975, (cy - area.origin.y) / area.size.height));
    // Light magnetic snapping: edges and the centres of other keys. It only
    // engages within 1.8% so free placement near a guide still works.
    if (x < 0.043) x = 0.025;
    if (x > 0.957) x = 0.975;
    if (y < 0.043) y = 0.025;
    if (y > 0.957) y = 0.975;
    for (NSString *other in NCLRKeymap.shared.positions) {
        if (![self showsKeyOnCanvas:other] || [other isEqualToString:key] || [NCLRKeymap.shared.deletedKeys containsObject:other]) continue;
        NSDictionary *p = NCLRKeymap.shared.positions[other];
        CGFloat ox = [p[@"x"] doubleValue], oy = [p[@"y"] doubleValue];
        if (fabs(x - ox) < 0.018) x = ox;
        if (fabs(y - oy) < 0.018) y = oy;
    }
    NSDictionary *old = NCLRKeymap.shared.positions[key];
    NCLRKeymap.shared.positions[key] = @{
        @"x" : @(x),
        @"y" : @(y),
        @"size" : old[@"size"] ?: @0.12,
        @"width" : @(NCLRKeyWidthForPosition(old, key)),
    };
    [self updateCoordinateReadout];
    [self.preview setNeedsLayout];
    [self.preview layoutIfNeeded];
    if (sender.state == UIGestureRecognizerStateEnded ||
        sender.state == UIGestureRecognizerStateCancelled) {
        [self pushUndo:self.gestureStartPositions];
        self.gestureStartPositions = nil;
        [NCLRKeymap.shared save];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        [self.preview setNeedsLayout];
    }
}

- (void)resizeKey:(UIPanGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan) {
        self.gestureStartPositions = [self keyLayoutSnapshot];
    }
    if (self.selectedKey.length == 0) {
        return;
    }
    UIButton *button = self.previewButtons[self.selectedKey];
    if (button == nil) {
        return;
    }
    CGPoint point = [sender locationInView:self.preview];
    CGFloat distance = NCLRIsMenuKey(self.selectedKey) ? fabs(point.y - button.center.y)
        : hypot(point.x - button.center.x, point.y - button.center.y);
    CGFloat size = MAX(NCLRIsMenuKey(self.selectedKey) ? 1.0 : 28.0, distance * 2.0);
    CGRect area = [self previewContentRect];
    CGFloat normalized = size / MAX(1.0, area.size.height * (NCLRIsMenuKey(self.selectedKey) ? 1.0 : NCLRKeymap.shared.buttonSize));
    normalized = MAX(0.045, MIN(0.45, normalized));
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    CGFloat oldWidth = NCLRKeyWidthForPosition(old, self.selectedKey);
    CGFloat oldSize = [old[@"size"] doubleValue];
    CGFloat width = normalized * (oldSize > 0.0 ? oldWidth / oldSize : 1.0);
    width = MAX(0.045, MIN(1.0, width));
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : @(normalized),
        @"width" : @(width),
    };
    if (sender.state == UIGestureRecognizerStateEnded ||
        sender.state == UIGestureRecognizerStateCancelled) {
        [self pushUndo:self.gestureStartPositions];
        self.gestureStartPositions = nil;
        [NCLRKeymap.shared save];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    }
    [self.preview setNeedsLayout];
}

- (void)pushUndo:(NSDictionary *)snapshot {
    if (snapshot == nil || [snapshot isEqualToDictionary:[self keyLayoutSnapshot]]) return;
    [self.undoStack addObject:snapshot];
    if (self.undoStack.count > 30) [self.undoStack removeObjectAtIndex:0];
    [self.redoStack removeAllObjects];
    [self updateCanvasTools];
}

- (void)undoTapped {
    if (self.undoStack.count == 0) return;
    NSDictionary *previous = self.undoStack.lastObject;
    [self.undoStack removeLastObject];
    [self.redoStack addObject:[self keyLayoutSnapshot]];
    [self restoreKeyLayoutSnapshot:previous];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)redoTapped {
    if (self.redoStack.count == 0) return;
    NSDictionary *next = self.redoStack.lastObject;
    [self.redoStack removeLastObject];
    [self.undoStack addObject:[self keyLayoutSnapshot]];
    [self restoreKeyLayoutSnapshot:next];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)toggleGrid {
    self.grid.hidden = !self.grid.hidden;
    [self updateCanvasTools];
}

- (void)resetLayoutTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"重置布局")
                                                                   message:NCLRL(@"当前预设的位置和显隐会被恢复为默认值。")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"重置") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSDictionary *before = [self keyLayoutSnapshot];
        [NCLRKeymap.shared resetLayout];
        [self pushUndo:before];
        [NCLRKeymap.shared save];
        [self selectKey:self.selectedKey];
        [self.preview setNeedsLayout];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSArray<NSString *> *)controlKeys {
    return @[@"move", @"jump", @"sneak", @"sprint", @"attack",
             @"use", @"inventory", @"chat", @"pause", @"gameMenu", @"settings",
             @"debug", @"perspective", @"offhand", @"shield", @"keyboard"];
}

- (void)deadzoneChanged:(UISlider *)slider {
    NCLRKeymap.shared.joystickDeadzone = slider.value;
    self.deadzoneValue.text = [NSString stringWithFormat:@"%.0f%%", slider.value * 100.0];
}

- (void)sprintButtonChanged:(UISwitch *)sender {
    NCLRKeymap.shared.sprintButton = sender.on;
}

- (void)leftHandedChanged:(UISwitch *)sender {
    NCLRKeymap.shared.leftHanded = sender.on;
}

- (void)joystickSprintChanged:(UISwitch *)sender {
    NCLRKeymap.shared.joystickSprint = sender.on;
}

- (void)sensitivityChanged:(UISlider *)slider {
    NCLRKeymap.shared.sensitivity = slider.value;
    self.sensitivityValue.text = [NSString stringWithFormat:@"%.1fx", slider.value];
}

- (void)iconLabelsChanged:(UISwitch *)sender {
    NCLRKeymap.shared.iconLabels = sender.on;
}

- (void)styleChanged:(UISegmentedControl *)control {
    NCLRKeymap.shared.buttonStyle = control.selectedSegmentIndex;
}

- (void)presetChanged:(UISegmentedControl *)control {
    NSArray<NSString *> *presets = @[@"fcl", @"classic", @"minimal"];
    NSInteger index = MAX(0, MIN((NSInteger)presets.count - 1, control.selectedSegmentIndex));
    [NCLRKeymap.shared applyPreset:presets[index]];
    [NCLRKeymap.shared save];
    for (NSString *key in self.visibilitySwitches) {
        self.visibilitySwitches[key].on = ![NCLRKeymap.shared isHidden:key];
    }
    [self.preview setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)visibilityChanged:(UISwitch *)sender {
    NSArray<NSString *> *keys = [self controlKeys];
    if (sender.tag < 0 || sender.tag >= (NSInteger)keys.count) return;
    NSString *key = keys[sender.tag];
    [NCLRKeymap.shared setHidden:!sender.on forKey:key];
    [NCLRKeymap.shared save];
    UIButton *preview = self.previewButtons[key];
    preview.alpha = sender.on ? 1.0 : 0.22;
}

- (void)exportKeymap {
    [NCLRKeymap.shared save];
    NSURL *url = [NSURL fileURLWithPath:NCLRKeymap.shared.path];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, 80.0, 1.0, 1.0);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)importKeymap {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    BOOL valid = NCLRKeypadConfiguration(data) != nil;
    BOOL ok = valid && [data writeToFile:NCLRKeymap.shared.path options:NSDataWritingAtomic error:&error];
    if (ok) {
        [NCLRKeymap.shared load];
    }
    NSString *message = ok ? NCLRL(@"已导入，退出触控编辑再进入即可看到新布局。")
                           : (error.localizedDescription ?: NCLRL(@"请选择 keypad 布局 JSON。"));
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:ok ? NCLRL(@"导入成功") : NCLRL(@"导入失败")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)opacityChanged:(UISlider *)slider {
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", slider.value * 100.0];
}

- (void)modeChanged:(UISegmentedControl *)control {
}

- (void)dynamicChanged:(UISwitch *)sender {
}

- (void)editKeyboardOverlay {
    NCLRKeymap *keys = NCLRKeymap.shared;
    [keys.hiddenKeys removeObject:@"keyboard"];
    [keys.deletedKeys removeObject:@"keyboard"];
    if (keys.bindings[@"keyboard"] == nil) keys.bindings[@"keyboard"] = @"键盘";
    if (keys.positions[@"keyboard"] == nil) {
        keys.positions[@"keyboard"] = @{ @"x" : @0.66, @"y" : @0.12,
                                          @"size" : @0.075, @"width" : @0.075 };
    }
    [keys save];
    [self refreshPreviewButtons];
    [self selectKey:@"keyboard"];
    [self.preview setNeedsLayout];
    [self.view layoutIfNeeded];
    UIButton *button = self.previewButtons[@"keyboard"];
    if (button) {
        CGRect target = [button convertRect:button.bounds toView:self.scroll];
        [self.scroll scrollRectToVisible:CGRectInset(target, -20.0, -20.0) animated:YES];
    }
}

- (void)addKeyTapped {
    [NCLRKeyPickerController presentFrom:self title:NCLRL(@"添加触控键") onPick:^(NSString *picked) {
        NSString *keyId = [picked isEqualToString:@"键盘"] ? @"keyboard" : picked;
        NSString *label = [keyId isEqualToString:@"keyboard"] ? @"系统键盘" : picked;
        NSDictionary *before = [self keyLayoutSnapshot];
        NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
        NSString *selected = keyId;
        if (screen == 1 || screen == 2) {
            selected = [NCLRKeymap.shared addMenuKey:keyId label:label screen:screen];
        } else {
            [NCLRKeymap.shared addKey:keyId label:label];
        }
        [self pushUndo:before];
        [NCLRKeymap.shared save];
        [self refreshPreviewButtons];
        [self selectKey:selected];
    }];
}
- (void)editKey:(UIButton *)sender {
    NSArray<NSString *> *keys = @[@"move", @"jump", @"sneak", @"sprint", @"attack",
                                  @"use", @"inventory", @"chat", @"pause", @"gameMenu", @"settings",
                                  @"debug", @"perspective", @"offhand", @"shield", @"keyboard"];
    NSArray<NSString *> *names = @[NCLRL(@"移动摇杆"), NCLRL(@"跳跃"), NCLRL(@"潜行"), NCLRL(@"冲刺"), NCLRL(@"攻击"),
                                   NCLRL(@"使用"), NCLRL(@"背包"), NCLRL(@"聊天"), NCLRL(@"暂停"), NCLRL(@"游戏菜单"), NCLRL(@"触控设置"),
                                   NCLRL(@"调试"), NCLRL(@"视角"), NCLRL(@"副手"), NCLRL(@"盾牌"), NCLRL(@"系统键盘")];
    if (sender.tag < 0 || sender.tag >= (NSInteger)keys.count) {
        return;
    }
    NSString *key = keys[sender.tag];
    __weak UIButton *weakSender = sender;
    [NCLRKeyPickerController presentFrom:self title:names[sender.tag] onPick:^(NSString *picked) {
        NCLRKeymap.shared.bindings[key] = picked;
        [weakSender setTitle:picked forState:UIControlStateNormal];
    }];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [UIView performWithoutAnimation:^{
        CGFloat height = self.view.bounds.size.height;
        self.previewHeight.constant = self.canvasFullscreen ? MAX(150.0, self.scroll.bounds.size.height - 110.0)
                                                            : MAX(170.0, MIN(410.0, height * 0.58));
        [self.view layoutIfNeeded];
    }];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

- (CGRect)previewContentRect {
    if (!self.canvasFullscreen) return self.preview.bounds;
    return UIEdgeInsetsInsetRect(self.preview.bounds, UIEdgeInsetsMake(10.0, 10.0, 10.0, 10.0));
}

- (void)toggleCanvas {
    self.canvasFullscreen = !self.canvasFullscreen;
    for (UIView *view in self.stack.arrangedSubviews) {
        view.hidden = self.canvasFullscreen && view != self.editorWorkspace;
    }
    self.editorInspector.hidden = self.canvasFullscreen;
    if (self.canvasFullscreen) {
        self.inspectorWidth.active = NO;
        self.editorWorkspace.axis = UILayoutConstraintAxisVertical;
    }
    NSString *symbol = self.canvasFullscreen ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right";
    [self.canvasClose setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    self.canvasClose.accessibilityLabel = self.canvasFullscreen ? NCLRL(@"退出全屏") : NCLRL(@"全屏编辑");
    [self.preview setNeedsLayout];
    self.scroll.scrollEnabled = !self.canvasFullscreen;
    if (self.canvasFullscreen) [self.scroll setContentOffset:CGPointZero animated:NO];
    if (self.canvasFullscreen) {
        self.previewCard.backgroundColor = NCLRSurface();
        self.previewCard.layer.cornerRadius = 0.0;
        self.preview.backgroundColor = NCLRSunkenSurface();
        self.preview.layer.cornerRadius = 0.0;
        self.stackLeading.constant = 0.0;
        self.stackTrailing.constant = 0.0;
        self.previewHeight.constant = MAX(150.0, self.scroll.bounds.size.height - 110.0);
    } else {
        self.previewCard.backgroundColor = NCLRSurface();
        self.previewCard.layer.cornerRadius = 16.0;
        self.preview.backgroundColor = NCLRSunkenSurface();
        self.preview.layer.cornerRadius = 12.0;
        self.stackLeading.constant = 24.0;
        self.stackTrailing.constant = -24.0;
        self.previewHeight.constant = MAX(170.0, MIN(410.0, self.view.bounds.size.height * 0.58));
    }
    [self.preview setNeedsLayout];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self.view layoutIfNeeded];
    } else {
        [UIView animateWithDuration:0.25 delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseInOut
                         animations:^{ [self.view layoutIfNeeded]; } completion:nil];
    }
}
- (void)saveKeymap {
    NCLRKeymap.shared.buttonSize = self.sizeSlider.value;
    NCLRKeymap.shared.opacity = self.opacitySlider.value;
    NSInteger mode = MAX(0, MIN(3, self.modeControl.selectedSegmentIndex));
    NCLRKeymap.shared.touchMode = @[@"crosshair", @"tap", @"dpad", @"dpad"][mode];
    NCLRKeymap.shared.splitControls = mode == 3;
    NCLRKeymap.shared.dynamicJoystick = self.dynamicSwitch.on;
    NCLRKeymap.shared.leftHanded = self.leftHandedSwitch.on;
    NCLRKeymap.shared.joystickSprint = self.joystickSprintSwitch.on;
    NCLRKeymap.shared.sensitivity = self.sensitivitySlider.value;
    NCLRKeymap.shared.joystickDeadzone = self.deadzoneSlider.value;
    NCLRKeymap.shared.sprintButton = self.sprintButtonSwitch.on;
    NCLRKeymap.shared.buttonStyle = self.styleControl.selectedSegmentIndex;
    NCLRKeymap.shared.iconLabels = self.iconLabelsSwitch.on;
    [NCLRKeymap.shared save];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"已保存")
                                                                   message:[NSString stringWithFormat:
                                                                    NCLRL(@"触控界面已写入：\n%@"), NCLRKeymap.shared.path]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)exitKeymap {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface NCLRKeypadPreview : UIView
@end

@implementation NCLRKeypadPreview
- (void)drawRect:(CGRect)rect {
    NCLRKeymap *layout = NCLRKeymap.shared;
    CGSize viewport = self.bounds.size;
    if (viewport.width <= 0 || viewport.height <= 0) return;
    BOOL dpad = [layout.touchMode isEqualToString:@"dpad"];
    BOOL crosshair = [layout.touchMode isEqualToString:@"crosshair"] || layout.splitControls;
    NSSet *movement = [NSSet setWithArray:@[@"forward", @"back", @"left", @"right"]];
    NSArray<NSString *> *keys = [layout.bindings.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *key in keys) {
        if ([movement containsObject:key] || NCLRIsMenuKey(key) ||
            [layout isHidden:key] || [layout.deletedKeys containsObject:key]) continue;
        if (!crosshair && ([key isEqualToString:@"attack"] || [key isEqualToString:@"use"])) continue;
        if ([key isEqualToString:@"sprint"] &&
            (dpad || !layout.sprintButton || layout.joystickSprint)) continue;

        NSDictionary *position = layout.positions[key];
        if (!position) continue;
        CGFloat unit = viewport.height * layout.buttonSize;
        CGFloat width = MIN(viewport.width, NCLRKeyWidthForPosition(position, key) * unit);
        CGFloat height = MIN(viewport.height, [position[@"size"] doubleValue] * unit);
        CGFloat x = [position[@"x"] doubleValue];
        if (layout.leftHanded) x = 1.0 - x;
        CGFloat left = MAX(0, MIN(viewport.width - width, x * viewport.width - width / 2));
        CGFloat top = MAX(0, MIN(viewport.height - height,
            [position[@"y"] doubleValue] * viewport.height - height / 2));
        CGRect button = CGRectMake(left, top, width, height);
        BOOL move = [key isEqualToString:@"move"];
        CGFloat radius = move && !dpad ? MIN(width, height) / 2 : MIN(6.0, height / 4);
        [[NCLRAccent() colorWithAlphaComponent:layout.opacity] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:button cornerRadius:radius] fill];
        if (move) {
            UIImage *icon = [UIImage systemImageNamed:dpad ? @"dpad" : @"circle.circle"];
            UIImage *symbol = [icon imageWithTintColor:UIColor.whiteColor
                                        renderingMode:UIImageRenderingModeAlwaysOriginal];
            CGFloat size = MIN(width, height) * 0.55;
            [symbol drawInRect:CGRectMake(CGRectGetMidX(button) - size / 2,
                CGRectGetMidY(button) - size / 2, size, size)];
        } else if (width >= 8 && height >= 8) {
            NSString *binding = layout.bindings[key];
            NSString *title = [@{@"MouseLeft": NCLRL(@"左键"), @"MouseRight": NCLRL(@"右键"),
                @"MouseMiddle": NCLRL(@"中键"), @"Space": NCLRL(@"空格")} objectForKey:binding] ?: binding;
            NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
            paragraph.alignment = NSTextAlignmentCenter;
            paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
            UIFont *font = NCLRPixelFont(MIN(12.0, height * 0.62), UIFontWeightSemibold);
            [title drawInRect:CGRectMake(left + 1, CGRectGetMidY(button) - font.lineHeight / 2,
                width - 2, font.lineHeight) withAttributes:@{
                    NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor,
                    NSParagraphStyleAttributeName: paragraph
                }];
        }
    }
}
@end

@interface NCLRTouchPageController : NCLRPageController
@property (nonatomic, copy) NSString *controllerName;
@property (nonatomic, strong) NCLRTouchpadProfile *touchpad;
@property (nonatomic, strong) UISegmentedControl *controllerControl;
@property (nonatomic, strong) UISegmentedControl *movementControl;
@property (nonatomic, strong) UISegmentedControl *interactionControl;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UISlider *> *touchpadOpacitySliders;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *touchpadOpacityValues;
@property (nonatomic, strong) UISlider *touchSensitivitySlider;
@property (nonatomic, strong) UILabel *touchSensitivityValue;
@property (nonatomic, assign) CGFloat savedTouchSensitivity;
@property (nonatomic, strong) UIStackView *sensitivityOptions;
/// The opacity each scene had when it was last shown, so a failed save rolls
/// that scene back without touching the others.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *savedSceneOpacities;
@property (nonatomic, strong) UIStackView *controllerOptions;
@property (nonatomic, strong) UIStackView *modeOptions;
@property (nonatomic, strong) UIStackView *touchWorkspace;
@property (nonatomic, strong) NSLayoutConstraint *controllerCardWidth;
@property (nonatomic, strong) UISegmentedControl *previewSceneControl;
@property (nonatomic, strong) UIView *previewSlot;
@property (nonatomic, strong) NSLayoutConstraint *previewHeightLimit;
@property (nonatomic, strong) UIView *layoutPreview;
@property (nonatomic, strong) UIStackView *touchpadOpacityOptions;
@property (nonatomic, strong) UILabel *profileNameLabel;
- (void)openControlProfiles;
- (void)controlProfilesChanged;
@end

@implementation NCLRTouchPageController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    UILabel *title = [self label:NCLRL(@"触控") size:28.0 weight:UIFontWeightBold
                           color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    [self.stack addArrangedSubview:title];

    UILabel *profileTitle = [self label:NCLRL(@"布局配置") size:15.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.profileNameLabel = [self label:[[NCLRControlProfileStore shared] activeName]
                                     size:12.0 weight:UIFontWeightRegular
                                    color:NCLRColor(0.64, 0.64, 0.64, 1.0)];
    UIButton *manageProfiles = [self button:NCLRL(@"管理布局配置")
                                    action:@selector(openControlProfiles) primary:NO];
    [self.stack addArrangedSubview:[self touchCardWithContents:@[
        profileTitle, self.profileNameLabel, manageProfiles
    ]]];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controlProfilesChanged)
                                               name:NCLRControlProfilesChangedNotification object:nil];

    self.controllerControl = [self selectorWithItems:@[NCLRL(@"touchpad（推荐）"), @"keypad"]
                                               label:NCLRL(@"触控控制器") action:@selector(controllerChanged:)];
    self.controllerControl.apportionsSegmentWidthsByContent = YES;
    self.movementControl = [self selectorWithItems:@[NCLRL(@"摇杆"), NCLRL(@"十字键")]
                                             label:NCLRL(@"移动方式") action:@selector(touchpadModeChanged:)];
    self.interactionControl = [self selectorWithItems:@[NCLRL(@"准心"), NCLRL(@"触摸")]
                                                label:NCLRL(@"交互方式") action:@selector(touchpadModeChanged:)];
    self.modeOptions = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self selectorGroup:self.movementControl], [self selectorGroup:self.interactionControl]
    ]];
    self.modeOptions.axis = UILayoutConstraintAxisHorizontal;
    self.modeOptions.spacing = 12;
    self.modeOptions.distribution = UIStackViewDistributionFillEqually;
    self.controllerOptions = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self selectorGroup:self.controllerControl]
    ]];
    self.controllerOptions.axis = UILayoutConstraintAxisVertical;
    self.controllerOptions.spacing = 10;
    UIView *controllerCard = [self touchCardWithContents:@[self.controllerOptions]];

    self.previewSlot = [[UIView alloc] init];
    self.previewSlot.translatesAutoresizingMaskIntoConstraints = NO;
    NSLayoutConstraint *aspect = [self.previewSlot.heightAnchor constraintEqualToAnchor:
        self.previewSlot.widthAnchor multiplier:9.0 / 16.0];
    aspect.priority = UILayoutPriorityDefaultHigh;
    self.previewHeightLimit = [self.previewSlot.heightAnchor constraintLessThanOrEqualToConstant:240.0];
    [NSLayoutConstraint activateConstraints:@[
        aspect,
        self.previewHeightLimit,
    ]];
    UILabel *previewTitle = [self label:NCLRL(@"当前布局") size:15.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    UIButton *edit = [self button:NCLRL(@"编辑布局") action:@selector(openLayoutEditor) primary:YES];
    [edit.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [edit.widthAnchor constraintGreaterThanOrEqualToConstant:108].active = YES;
    [edit setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *previewHeader = [[UIStackView alloc] initWithArrangedSubviews:@[previewTitle, edit]];
    previewHeader.alignment = UIStackViewAlignmentCenter;
    previewHeader.spacing = 12;
    // One slider per scene: changing the menus cannot silently retarget the
    // in-game value, and every scene stays visible and editable on its own.
    self.touchpadOpacitySliders = [NSMutableDictionary dictionary];
    self.touchpadOpacityValues = [NSMutableDictionary dictionary];
    NSMutableArray<UIView *> *opacityOptions = [NSMutableArray array];
    [opacityOptions addObject:[self label:NCLRL(@"场景不透明度") size:14.0 weight:UIFontWeightSemibold
                                   color:NCLRColor(0.94, 0.94, 0.94, 1.0)]];
    NSArray<NSString *> *sceneTitles = NCLRTouchpadSceneTitles();
    NSArray<NSString *> *sceneIdentifiers = NCLRTouchpadSceneIdentifiers();
    for (NSUInteger index = 0; index < sceneIdentifiers.count; index++) {
        NSString *scene = sceneIdentifiers[index];
        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0.15f;
        slider.maximumValue = 1.0f;
        slider.tag = (NSInteger)index;
        slider.accessibilityIdentifier = [NSString stringWithFormat:@"nclr.touchpad.opacity.%@", scene];
        slider.accessibilityLabel = [NSString stringWithFormat:NCLRL(@"%@触控不透明度"),
                                      index < sceneTitles.count ? sceneTitles[index] : scene];
        slider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
        [slider addTarget:self action:@selector(touchpadOpacityChanged:)
         forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self action:@selector(commitTouchpadOpacity:)
         forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
        [slider.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        UILabel *value = [self label:@"100%" size:11.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
        value.textAlignment = NSTextAlignmentRight;
        value.accessibilityLabel = [NSString stringWithFormat:NCLRL(@"%@不透明度百分比"),
                                     index < sceneTitles.count ? sceneTitles[index] : scene];
        [value.widthAnchor constraintEqualToConstant:48.0].active = YES;
        self.touchpadOpacitySliders[scene] = slider;
        self.touchpadOpacityValues[scene] = value;
        UILabel *title = [self label:index < sceneTitles.count ? sceneTitles[index] : scene
                                size:13.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.78, 0.78, 0.78, 1.0)];
        title.isAccessibilityElement = NO;
        UIStackView *sliderRow = [[UIStackView alloc] initWithArrangedSubviews:@[slider, value]];
        sliderRow.axis = UILayoutConstraintAxisHorizontal;
        sliderRow.spacing = 10.0;
        sliderRow.alignment = UIStackViewAlignmentCenter;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[title, sliderRow]];
        row.axis = UILayoutConstraintAxisVertical;
        row.spacing = 2;
        [opacityOptions addObject:row];
    }
    UIStackView *opacityGroup = [[UIStackView alloc] initWithArrangedSubviews:opacityOptions];
    opacityGroup.axis = UILayoutConstraintAxisVertical;
    opacityGroup.spacing = 6;
    self.touchpadOpacityOptions = opacityGroup;
    UILabel *sensitivityTitle = [self label:NCLRL(@"视角灵敏度") size:14.0 weight:UIFontWeightSemibold
                                      color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    sensitivityTitle.isAccessibilityElement = NO;
    self.touchSensitivitySlider = [[UISlider alloc] init];
    self.touchSensitivitySlider.minimumValue = 0.5f;
    self.touchSensitivitySlider.maximumValue = 2.0f;
    self.touchSensitivitySlider.accessibilityLabel = NCLRL(@"触控视角灵敏度");
    self.touchSensitivitySlider.accessibilityIdentifier = @"nclr.touch.sensitivity";
    self.touchSensitivitySlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.touchSensitivitySlider addTarget:self action:@selector(touchSensitivityChanged:)
                          forControlEvents:UIControlEventValueChanged];
    [self.touchSensitivitySlider addTarget:self action:@selector(commitTouchSensitivity:)
                          forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [self.touchSensitivitySlider.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    self.touchSensitivityValue = [self label:@"100%" size:11.0 weight:UIFontWeightSemibold
                                       color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.touchSensitivityValue.textAlignment = NSTextAlignmentRight;
    [self.touchSensitivityValue.widthAnchor constraintEqualToConstant:48.0].active = YES;
    UIStackView *sensitivityRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.touchSensitivitySlider, self.touchSensitivityValue
    ]];
    sensitivityRow.axis = UILayoutConstraintAxisHorizontal;
    sensitivityRow.spacing = 10.0;
    sensitivityRow.alignment = UIStackViewAlignmentCenter;
    UILabel *sensitivityHint = [self label:NCLRL(@"拖动场景时的视角转速，可调 50%～200%；100% 为默认，调低更便于精细瞄准。")
                                      size:11.0 weight:UIFontWeightRegular
                                     color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    sensitivityHint.numberOfLines = 0;
    UIStackView *sensitivityOptions = [[UIStackView alloc] initWithArrangedSubviews:@[
        sensitivityTitle, sensitivityRow, sensitivityHint
    ]];
    sensitivityOptions.axis = UILayoutConstraintAxisVertical;
    sensitivityOptions.spacing = 4;
    self.sensitivityOptions = sensitivityOptions;
    [self.controllerOptions addArrangedSubview:sensitivityOptions];
    self.previewSceneControl = [self selectorWithItems:NCLRTouchpadSceneTitles()
                                                 label:NCLRL(@"预览场景") action:@selector(previewSceneChanged)];
    self.previewSceneControl.selectedSegmentIndex = 0;
    UIView *previewCard = [self touchCardWithContents:@[
        previewHeader, self.previewSceneControl, self.previewSlot, self.touchpadOpacityOptions
    ]];
    self.touchWorkspace = [[UIStackView alloc] initWithArrangedSubviews:@[controllerCard, previewCard]];
    self.touchWorkspace.axis = UILayoutConstraintAxisVertical;
    self.touchWorkspace.spacing = 12;
    self.controllerCardWidth = [controllerCard.widthAnchor constraintEqualToConstant:228];
    [self.stack addArrangedSubview:self.touchWorkspace];

    [self loadController:NCLRActiveTouchController()];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.profileNameLabel.text = [[NCLRControlProfileStore shared] activeName];
    if (self.controllerName) [self updatePreview];
}

/// Another layout was activated while this page was covered. Reload the file
/// instead of saving, so the previous layout cannot overwrite the new one.
- (void)controlProfilesChanged {
    self.profileNameLabel.text = [[NCLRControlProfileStore shared] activeName];
    if (self.touchpad == nil) return;
    self.touchpad = NCLRReadTouchpadProfile();
    [self syncTouchpadOpacity];
    [self syncTouchSensitivity];
    [self updatePreview];
}

- (void)openControlProfiles {
    NCLRControlProfilesController *profiles = [NCLRControlProfilesController new];
    profiles.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:profiles animated:YES completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = CGRectGetWidth(self.view.bounds);
    CGFloat height = CGRectGetHeight(self.view.bounds);
    BOOL sideBySide = width >= 510 && height < 560;
    UILayoutConstraintAxis axis = sideBySide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    if (self.touchWorkspace.axis != axis) {
        self.controllerCardWidth.active = NO;
        self.touchWorkspace.axis = axis;
        self.touchWorkspace.alignment = sideBySide ? UIStackViewAlignmentTop : UIStackViewAlignmentFill;
        self.controllerCardWidth.active = sideBySide;
    }
    BOOL stackedOptions = sideBySide || width < 330;
    self.modeOptions.axis = stackedOptions ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    self.modeOptions.distribution = stackedOptions ? UIStackViewDistributionFill : UIStackViewDistributionFillEqually;
    self.previewHeightLimit.constant = MAX(120.0, MIN(240.0, height * 0.48));
}

- (UISegmentedControl *)selectorWithItems:(NSArray<NSString *> *)items label:(NSString *)label action:(SEL)action {
    UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:items];
    control.accessibilityLabel = label;
    [control addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [control.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return control;
}

- (UIStackView *)selectorGroup:(UISegmentedControl *)control {
    UILabel *caption = [self label:control.accessibilityLabel size:14.0 weight:UIFontWeightSemibold
                             color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    caption.isAccessibilityElement = NO;
    UIStackView *group = [[UIStackView alloc] initWithArrangedSubviews:@[caption, control]];
    group.axis = UILayoutConstraintAxisVertical;
    group.spacing = 5;
    return group;
}

- (UIView *)touchCardWithContents:(NSArray<UIView *> *)contents {
    UIView *card = [self card];
    UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:contents];
    body.axis = UILayoutConstraintAxisVertical;
    body.spacing = 10;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [body.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [body.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [body.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
    ]];
    return card;
}

- (void)loadController:(NSString *)name {
    if (self.touchpad && ![self saveTouchpadOpacity:NO]) return;
    if (![self saveTouchSensitivity:NO]) return;
    self.controllerName = name;
    BOOL isTouchpad = [name isEqualToString:@"touchpad"];
    if (isTouchpad) {
        self.touchpad = NCLRReadTouchpadProfile();
    } else {
        self.touchpad = nil;
        [NCLRKeymap.shared load];
    }
    self.controllerControl.selectedSegmentIndex = isTouchpad ? 0 : 1;
    if (isTouchpad && self.modeOptions.superview == nil) {
        // Keep the controller choices, movement options and sensitivity
        // together in the left card, above the slider.
        NSUInteger index = [self.controllerOptions.arrangedSubviews indexOfObject:self.sensitivityOptions];
        if (index == NSNotFound) index = self.controllerOptions.arrangedSubviews.count;
        [self.controllerOptions insertArrangedSubview:self.modeOptions atIndex:index];
    } else if (!isTouchpad) {
        [self.modeOptions removeFromSuperview];
    }
    [self syncTouchSensitivity];
    [self updatePreview];
}

- (void)syncTouchpadOpacity {
    if (!self.savedSceneOpacities) self.savedSceneOpacities = [NSMutableDictionary dictionary];
    for (NSString *scene in NCLRTouchpadSceneIdentifiers()) {
        CGFloat opacity = self.touchpad ? [self.touchpad opacityForScene:scene] : 1.0;
        self.savedSceneOpacities[scene] = @(opacity);
        UISlider *slider = self.touchpadOpacitySliders[scene];
        UILabel *value = self.touchpadOpacityValues[scene];
        if (!slider) continue;
        slider.value = opacity;
        NSString *text = [NSString stringWithFormat:@"%.0f%%", opacity * 100.0];
        slider.accessibilityValue = text;
        value.text = text;
    }
    self.touchpadOpacityOptions.hidden = self.touchpad == nil;
}

- (NSString *)opacitySceneForSlider:(UISlider *)slider {
    NSArray<NSString *> *scenes = NCLRTouchpadSceneIdentifiers();
    NSInteger index = slider.tag;
    return index >= 0 && index < (NSInteger)scenes.count ? scenes[index] : nil;
}

- (CGFloat)currentTouchSensitivity {
    if (self.touchpad) return self.touchpad.sensitivity;
    if ([self.controllerName isEqualToString:@"keypad"]) return NCLRKeymap.shared.sensitivity;
    return 1.0;
}

- (void)syncTouchSensitivity {
    CGFloat sensitivity = [self currentTouchSensitivity];
    self.savedTouchSensitivity = sensitivity;
    self.touchSensitivitySlider.value = sensitivity;
    self.touchSensitivitySlider.accessibilityValue = [NSString stringWithFormat:@"%.0f%%", sensitivity * 100.0];
    self.touchSensitivityValue.text = self.touchSensitivitySlider.accessibilityValue;
    self.sensitivityOptions.hidden = self.controllerName.length == 0;
}

- (void)touchSensitivityChanged:(UISlider *)sender {
    if (self.touchpad) {
        self.touchpad.sensitivity = sender.value;
    } else if ([self.controllerName isEqualToString:@"keypad"]) {
        NCLRKeymap.shared.sensitivity = sender.value;
    } else {
        return;
    }
    CGFloat sensitivity = [self currentTouchSensitivity];
    self.touchSensitivityValue.text = [NSString stringWithFormat:@"%.0f%%", sensitivity * 100.0];
    sender.accessibilityValue = self.touchSensitivityValue.text;
}

- (BOOL)saveTouchSensitivity:(BOOL)showError {
    if (self.controllerName.length == 0) return YES;
    if (fabs([self currentTouchSensitivity] - self.savedTouchSensitivity) < 0.0001) return YES;
    NSError *error = nil;
    BOOL saved;
    if (self.touchpad) {
        saved = [self.touchpad saveWithError:&error];
        if (!saved) self.touchpad.sensitivity = self.savedTouchSensitivity;
    } else {
        saved = [NCLRKeymap.shared saveWithError:&error];
        if (!saved) {
            NCLRKeymap.shared.sensitivity = self.savedTouchSensitivity;
            [NCLRKeymap.shared load];
        }
    }
    if (!saved) {
        [self syncTouchSensitivity];
        if (showError) [self showTouchError:error];
        return NO;
    }
    self.savedTouchSensitivity = [self currentTouchSensitivity];
    return YES;
}

- (void)commitTouchSensitivity:(UISlider *)sender {
    [self saveTouchSensitivity:YES];
}

- (void)touchpadOpacityChanged:(UISlider *)sender {
    if (!self.touchpad) return;
    NSString *scene = [self opacitySceneForSlider:sender];
    if (!scene) return;
    [self.touchpad setOpacity:sender.value forScene:scene];
    CGFloat opacity = [self.touchpad opacityForScene:scene];
    NSString *text = [NSString stringWithFormat:@"%.0f%%", opacity * 100.0];
    self.touchpadOpacityValues[scene].text = text;
    sender.accessibilityValue = text;
    // The canvas observes NCLRTouchpadChanged; redraw at once instead of
    // waiting for the view to be rebuilt.
    [self.layoutPreview setNeedsDisplay];
}

- (BOOL)saveTouchpadOpacity:(BOOL)showError {
    if (!self.touchpad) return YES;
    NSError *error = nil;
    BOOL changed = NO;
    for (NSString *scene in NCLRTouchpadSceneIdentifiers()) {
        NSNumber *saved = self.savedSceneOpacities[scene];
        if (saved && fabs([self.touchpad opacityForScene:scene] - saved.doubleValue) >= 0.0001) {
            changed = YES;
            break;
        }
    }
    if (!changed) return YES;
    if (![self.touchpad saveWithError:&error]) {
        for (NSString *scene in NCLRTouchpadSceneIdentifiers()) {
            NSNumber *saved = self.savedSceneOpacities[scene];
            if (saved) [self.touchpad setOpacity:saved.doubleValue forScene:scene];
        }
        [self syncTouchpadOpacity];
        [self.layoutPreview setNeedsDisplay];
        if (showError) [self showTouchError:error];
        return NO;
    }
    for (NSString *scene in NCLRTouchpadSceneIdentifiers()) {
        self.savedSceneOpacities[scene] = @([self.touchpad opacityForScene:scene]);
    }
    return YES;
}

- (void)commitTouchpadOpacity:(UISlider *)sender {
    [self saveTouchpadOpacity:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveTouchpadOpacity:NO];
    [self saveTouchSensitivity:NO];
}

- (void)previewSceneChanged {
    [self saveTouchpadOpacity:YES];
    [self updatePreview];
}

- (NSString *)currentPreviewScene {
    NSArray<NSString *> *scenes = NCLRTouchpadSceneIdentifiers();
    NSInteger index = self.previewSceneControl.selectedSegmentIndex;
    return index >= 0 && index < (NSInteger)scenes.count ? scenes[index] : scenes.firstObject;
}

- (void)updatePreview {
    self.previewSceneControl.hidden = self.touchpad == nil;
    [self.layoutPreview removeFromSuperview];
    UIView *preview;
    if (self.touchpad) {
        self.movementControl.selectedSegmentIndex = [self.touchpad.movement isEqualToString:@"joystick"] ? 0 : 1;
        self.interactionControl.selectedSegmentIndex = [self.touchpad.interaction isEqualToString:@"crosshair"] ? 0 : 1;
        [self syncTouchpadOpacity];
        preview = NCLRTouchpadPreview(self.touchpad, self.previewSceneControl.selectedSegmentIndex);
    } else {
        self.touchpadOpacityOptions.hidden = YES;
        preview = [[NCLRKeypadPreview alloc] init];
        preview.contentMode = UIViewContentModeRedraw;
        preview.backgroundColor = NCLRSunkenSurface();
        preview.isAccessibilityElement = YES;
        preview.accessibilityLabel = NCLRL(@"游戏内触控布局预览");
        preview.accessibilityTraits = UIAccessibilityTraitImage;
    }
    preview.userInteractionEnabled = NO;
    preview.backgroundColor = NCLRSunkenSurface();
    preview.layer.cornerRadius = 10;
    preview.clipsToBounds = YES;
    preview.translatesAutoresizingMaskIntoConstraints = NO;
    [self.previewSlot addSubview:preview];
    NSLayoutConstraint *width = [preview.widthAnchor constraintEqualToAnchor:preview.heightAnchor multiplier:16.0 / 9.0];
    width.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [preview.centerXAnchor constraintEqualToAnchor:self.previewSlot.centerXAnchor],
        [preview.widthAnchor constraintLessThanOrEqualToAnchor:self.previewSlot.widthAnchor],
        [preview.topAnchor constraintEqualToAnchor:self.previewSlot.topAnchor],
        [preview.bottomAnchor constraintEqualToAnchor:self.previewSlot.bottomAnchor],
        width,
    ]];
    self.layoutPreview = preview;
}

- (void)showTouchError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NCLRL(@"无法保存触控布局")
        message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NCLRL(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)controllerChanged:(UISegmentedControl *)sender {
    NSString *next = sender.selectedSegmentIndex == 0 ? @"touchpad" : @"keypad";
    if ([next isEqualToString:self.controllerName]) return;
    NSString *previous = self.controllerName;
    [self loadController:next];
    NSError *error = nil;
    BOOL saved = YES;
    if (self.touchpad && ![NSFileManager.defaultManager fileExistsAtPath:NCLRTouchpadPath()]) {
        saved = [self.touchpad saveWithError:&error];
    } else if (!self.touchpad && ![NSFileManager.defaultManager fileExistsAtPath:NCLRKeypadPath()]) {
        saved = [NCLRKeymap.shared saveWithError:&error];
    }
    if (!saved) {
        [self loadController:previous];
        [self showTouchError:error];
        return;
    }
    [NSUserDefaults.standardUserDefaults setObject:next forKey:NCLRTouchControllerPreference];
}

- (void)touchpadModeChanged:(UISegmentedControl *)sender {
    if (!self.touchpad) return;
    NSString *previousMovement = self.touchpad.movement;
    NSString *previousInteraction = self.touchpad.interaction;
    self.touchpad.movement = self.movementControl.selectedSegmentIndex == 0 ? @"joystick" : @"dpad";
    self.touchpad.interaction = self.interactionControl.selectedSegmentIndex == 0 ? @"crosshair" : @"touch";
    NSError *error = nil;
    if (![self.touchpad saveWithError:&error]) {
        self.touchpad.movement = previousMovement;
        self.touchpad.interaction = previousInteraction;
        [self updatePreview];
        [self showTouchError:error];
    }
}

- (void)openLayoutEditor {
    UIViewController *editor = self.touchpad
        ? [[NCLRTouchpadEditorController alloc] initWithProfile:self.touchpad]
        : [[NCLRKeymapController alloc] init];
    editor.view.tintColor = NCLRAccent();
    editor.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:editor animated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}
@end

#pragma mark - Root

typedef void (^NCLRResourceReport)(NSString *line, float progress);

static NSString *NCLRDownloadByteCount(unsigned long long bytes) {
    return bytes ? [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile] : @"0 B";
}

static BOOL NCLRValidResourceMetadata(id metadata) {
    if (![metadata isKindOfClass:NSDictionary.class]) return NO;
    NSString *address = NCLRString(metadata[@"url"]);
    NSURL *url = address.length ? [NSURL URLWithString:address] : nil;
    NSNumber *size = metadata[@"size"];
    return [url.scheme.lowercaseString isEqualToString:@"https"] && url.host.length &&
           NCLRIsResourceSHA1(NCLRString(metadata[@"sha1"])) &&
           [size isKindOfClass:NSNumber.class] && size.longLongValue > 0 &&
           size.unsignedLongLongValue <= UINT32_MAX;
}

static NSDictionary *NCLRParseResourceVersion(NSData *data) {
    id version = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![version isKindOfClass:NSDictionary.class] || ![NCLRString(version[@"id"]) isEqualToString:@"26.3"]) return nil;
    id downloads = version[@"downloads"];
    if (![downloads isKindOfClass:NSDictionary.class] || !NCLRValidResourceMetadata(downloads[@"client"]) ||
        !NCLRValidResourceMetadata(version[@"assetIndex"])) return nil;
    return version;
}

static NSString *NCLRResourceObjectPath(NSString *objects, NSString *hash) {
    return [[objects stringByAppendingPathComponent:[hash substringToIndex:2]] stringByAppendingPathComponent:hash];
}

/// First-run resource preparation: official jar and assets in, hzr-device out.
/// Runs on a background queue; progress strings go back to the main queue.
@implementation NCLRResourcePreparer {
    dispatch_queue_t _queue;
}
+ (instancetype)shared {
    static NCLRResourcePreparer *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[NCLRResourcePreparer alloc] init]; });
    return shared;
}
- (instancetype)init {
    self = [super init];
    if (self) _queue = dispatch_queue_create("dev.zrxmaxlnx.nclr.prepare", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)cancel {
    if (!self.preparing || !self.cancellable || self.cancelRequested) return;
    self.cancelRequested = YES;
    [self.downloader invalidate];
}

- (NSDictionary *)resourceVersionInCache:(NSString *)cache
                                  report:(NCLRResourceReport)report error:(NSString **)error {
    NSString *path = [cache stringByAppendingPathComponent:@"version-26.3.plist"];
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:path];
    NSData *bytes = [record[@"bytes"] isKindOfClass:NSData.class] ? record[@"bytes"] : nil;
    NSString *sha1 = NCLRString(record[@"sha1"]);
    NSDictionary *cached = NCLRIsResourceSHA1(sha1) && NCLRResourceDataMatches(bytes, sha1, nil)
        ? NCLRParseResourceVersion(bytes) : nil;
    NSDate *modified = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileModificationDate];
    NSTimeInterval age = -modified.timeIntervalSinceNow;
    if (cached && modified && age >= 0 && age < 6 * 60 * 60) return cached;

    report(NCLRL(@"读取 Mojang 版本清单…"), 0.01);
    NSURL *manifestURL = [NSURL URLWithString:@"https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"];
    NSError *problem = nil;
    NSData *manifestData = [self.downloader fetchResource:manifestURL toPath:nil sha1:nil size:nil
                                             preferMirror:NO usedMirror:NULL progress:nil error:&problem];
    id manifest = manifestData ? [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:nil] : nil;
    id versions = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"versions"] : nil;
    for (id entry in [versions isKindOfClass:NSArray.class] ? versions : @[]) {
        if (![entry isKindOfClass:NSDictionary.class] || ![NCLRString(entry[@"id"]) isEqualToString:@"26.3"]) continue;
        NSString *expected = NCLRString(entry[@"sha1"]);
        NSString *address = NCLRString(entry[@"url"]);
        if (!NCLRIsResourceSHA1(expected) || !address.length) break;
        report(NCLRL(@"读取 26.3 版本信息…"), 0.02);
        NSData *versionData = [self.downloader fetchResource:[NSURL URLWithString:address] toPath:nil
                        sha1:expected size:nil preferMirror:NO usedMirror:NULL progress:nil error:&problem];
        NSDictionary *version = NCLRParseResourceVersion(versionData);
        if (version) {
            [@{@"sha1": expected, @"bytes": versionData} writeToFile:path atomically:YES];
            return version;
        }
        break;
    }

    if (cached && !self.cancelRequested) {
        NCLRLog(@"resource metadata: reused validated 26.3 cache (%@)", problem.localizedDescription ?: @"invalid version data");
        report(NCLRL(@"暂时无法刷新版本信息，使用已校验的缓存…"), 0.02);
        return cached;
    }
    if (error) *error = problem.localizedDescription ?: NCLRL(@"Mojang 版本清单或 26.3 版本信息无效");
    return nil;
}

- (NSData *)prepareFile:(NSString *)path metadata:(NSDictionary *)metadata preferMirror:(BOOL)preferMirror
             startValue:(float)startValue endValue:(float)endValue
                 report:(NCLRResourceReport)report error:(NSString **)error {
    NSString *name = path.lastPathComponent;
    NSString *hash = metadata[@"sha1"];
    NSNumber *size = metadata[@"size"];
    report([NSString stringWithFormat:NCLRL(@"校验本地 %@…"), name], startValue);
    NSData *cached = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (NCLRResourceDataMatches(cached, hash, size)) return cached;

    __block NSTimeInterval lastReport = 0;
    __block NSTimeInterval lastChange = NSProcessInfo.processInfo.systemUptime;
    __block unsigned long long previousBytes = 0;
    __block NSString *previousHost = nil;
    BOOL usedMirror = NO;
    NSError *problem = nil;
    NSData *data = [self.downloader fetchResource:[NSURL URLWithString:metadata[@"url"]] toPath:path sha1:hash size:size
                                      preferMirror:preferMirror usedMirror:&usedMirror
                                          progress:^(unsigned long long bytes, NSString *host) {
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        BOOL sourceChanged = ![previousHost isEqualToString:host];
        if (bytes != previousBytes || sourceChanged) lastChange = now;
        previousBytes = bytes;
        previousHost = host;
        if (!sourceChanged && now - lastReport < 0.25) return;
        lastReport = now;
        NSString *source = [host isEqualToString:@"bmclapi2.bangbang93.com"] ? @"BMCLAPI" : NCLRL(@"官方");
        NSString *line;
        if (bytes == size.unsignedLongLongValue) {
            line = [NSString stringWithFormat:NCLRL(@"校验并保存 %@…"), name];
        } else if (now - lastChange >= 4.0) {
            line = [NSString stringWithFormat:NCLRL(@"等待 %@ 响应 · %@"), source, name];
        } else {
            line = [NSString stringWithFormat:NCLRL(@"下载 %@ · %@ / %@ · %@"), name, NCLRDownloadByteCount(bytes),
                    NCLRDownloadByteCount(size.unsignedLongLongValue), source];
        }
        double fraction = (double)bytes / size.unsignedLongLongValue;
        report(line, startValue + (endValue - startValue) * fraction);
    } error:&problem];
    if (data) NCLRLog(@"resource %@ downloaded from %@", name, usedMirror ? @"BMCLAPI" : @"Mojang");
    else if (error) *error = problem.localizedDescription;
    return data;
}

- (void)prepareWithProgress:(void (^)(NSString *))progress
                 completion:(void (^)(NSString *))completion {
    if (self.preparing) return;
    self.preparing = YES;
    // Generating the tables from the jar takes minutes on a phone; a locked
    // screen would suspend the app and stall it, so keep the display awake.
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    self.cancellable = YES;
    self.cancelRequested = NO;
    BOOL preferMirror = [NSUserDefaults.standardUserDefaults boolForKey:kNCLRResourceMirrorKey];
    NSInteger concurrency = NCLRResourceDownloadConcurrency();
    self.progressValue = 0;
    self.lastLine = NCLRL(@"准备游戏资源");
    self.downloader = [[NCLRResourceDownloader alloc] initWithConcurrency:concurrency];

    dispatch_async(_queue, ^{
        void (^finish)(NSString *) = ^(NSString *error) {
            [self.downloader invalidate];
            self.downloader = nil;
            if (error && !self.cancelRequested) NCLRLog(@"resource preparation failed: %@", error);
            dispatch_async(dispatch_get_main_queue(), ^{
                NSString *result = self.cancelRequested ? NCLRL(@"下载已取消") : error;
                UIApplication.sharedApplication.idleTimerDisabled = NO;
                self.cancellable = NO;
                self.preparing = NO;
                self.lastLine = result ?: NCLRL(@"资源准备完成");
                if (!result) self.progressValue = 1.0;
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareFinishedNotification
                                                                    object:self userInfo:@{@"status": self.lastLine}];
                if (completion) completion(result);
            });
        };
        void (^report)(NSString *, float) = ^(NSString *line, float value) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.cancelRequested) return;
                self.lastLine = line;
                self.progressValue = value;
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareProgressNotification
                                                                    object:self userInfo:@{@"line": line}];
                if (progress) progress(line);
            });
        };
        NSString *cache = [NCLRDocuments() stringByAppendingPathComponent:@".nclr-cache"];
        NSString *jarPath = [cache stringByAppendingPathComponent:@"client.jar"];
        NSString *indexPath = [cache stringByAppendingPathComponent:@"index.json"];
        NSString *objects = [cache stringByAppendingPathComponent:@"objects"];
        NSString *out = NCLRPreparedResourcesDirectory();
        NCLRCreateDirectory(cache);
        NCLRCreateDirectory(objects);
        NSString *error = nil;

        NSDictionary *version = [self resourceVersionInCache:cache report:report error:&error];
        if (!version) { finish(error); return; }

        NSDictionary *client = version[@"downloads"][@"client"];
        NSDictionary *assets = version[@"assetIndex"];
        if (![self prepareFile:jarPath metadata:client preferMirror:preferMirror
                       startValue:0.03 endValue:0.08 report:report error:&error]) {
            finish(error);
            return;
        }
        NSData *indexData = [self prepareFile:indexPath metadata:assets preferMirror:preferMirror
                                    startValue:0.08 endValue:0.09 report:report error:&error];
        if (!indexData) { finish(error); return; }
        id index = [NSJSONSerialization JSONObjectWithData:indexData options:0 error:nil];
        NSDictionary *objectsMap = [index isKindOfClass:NSDictionary.class] ? index[@"objects"] : nil;
        if (![objectsMap isKindOfClass:NSDictionary.class] || objectsMap.count == 0) {
            finish(NCLRL(@"资源索引缺少资源列表"));
            return;
        }
        NSArray<NSString *> *names = [objectsMap.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSMutableDictionary<NSString *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
        for (NSString *name in names) {
            id object = objectsMap[name];
            NSString *hash = [object isKindOfClass:NSDictionary.class] ? NCLRString(object[@"hash"]) : nil;
            NSNumber *size = hash ? object[@"size"] : nil;
            if (!NCLRIsResourceSHA1(hash) || ![size isKindOfClass:NSNumber.class] ||
                size.longLongValue < 0 || size.unsignedLongLongValue > UINT32_MAX ||
                (sizes[hash] && ![sizes[hash] isEqualToNumber:size])) {
                finish(NCLRL(@"资源索引中的校验值或文件大小无效"));
                return;
            }
            sizes[hash] = size;
        }

        NCLRLog(@"resource objects starting: source=%@, concurrency=%ld",
                preferMirror ? @"BMCLAPI" : @"Mojang", (long)concurrency);
        NSMutableArray<NSString *> *pending = [NSMutableArray array];
        unsigned long long totalBytes = 0;
        unsigned long long cachedBytes = 0;
        NSUInteger scanned = 0;
        NSTimeInterval lastScanReport = 0;
        for (NSString *hash in sizes) {
            @autoreleasepool {
                if (self.cancelRequested) { finish(NCLRL(@"下载已取消")); return; }
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - lastScanReport >= 0.25) {
                    report([NSString stringWithFormat:NCLRL(@"校验本地资源缓存 %lu/%lu…"),
                            (unsigned long)scanned, (unsigned long)sizes.count], 0.09);
                    lastScanReport = now;
                }
                scanned++;
                NSNumber *size = sizes[hash];
                totalBytes += size.unsignedLongLongValue;
                NSData *cached = [NSData dataWithContentsOfFile:NCLRResourceObjectPath(objects, hash)
                                                       options:NSDataReadingMappedIfSafe error:nil];
                if (NCLRResourceDataMatches(cached, hash, size)) cachedBytes += size.unsignedLongLongValue;
                else [pending addObject:hash];
            }
        }
        [pending sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [sizes[b] compare:sizes[a]];
        }];

        NSLock *state = [NSLock new];
        NSUInteger cachedCount = sizes.count - pending.count;
        __block NSUInteger done = cachedCount;
        __block NSUInteger mirrorCount = 0, officialCount = 0;
        __block unsigned long long transferred = 0;
        __block unsigned long long wireBytes = 0;
        NSMutableDictionary<NSString *, NSNumber *> *inFlight = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSError *> *failures = [NSMutableDictionary dictionary];
        __block NSUInteger consecutiveFailures = 0;
        __block BOOL halted = NO;
        __block NSError *lastFailure = nil;
        __block BOOL retrying = NO;
        NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
        __block NSTimeInterval lastByteAt = started, lastSampleAt = started, lastUpdate = 0;
        __block unsigned long long lastSampleBytes = 0;
        __block double speed = 0;
        unsigned long long expectedBytes = totalBytes;
        unsigned long long bytesOnDisk = cachedBytes;
        // Call while holding state, or between batches when no workers are active.
        void (^reportAssets)(NSTimeInterval) = ^(NSTimeInterval now) {
            if (now - lastSampleAt >= 0.8) {
                double instantaneous = (wireBytes - lastSampleBytes) / (now - lastSampleAt);
                speed = lastSampleBytes ? 0.55 * instantaneous + 0.45 * speed : instantaneous;
                lastSampleAt = now;
                lastSampleBytes = wireBytes;
            }
            float fraction = expectedBytes ? (double)(bytesOnDisk + transferred) / expectedBytes : (double)done / sizes.count;
            NSString *activity = now - lastByteAt >= 4.0 ? NCLRL(@"等待服务器数据") : NCLRL(@"连接服务器");
            if (now - lastByteAt < 4.0 && wireBytes > 0 && speed >= 1.0) {
                activity = [NSString stringWithFormat:@"%@/s", NCLRDownloadByteCount((unsigned long long)speed)];
            }
            NSString *line = [NSString stringWithFormat:@"%@ %lu/%lu · %@ · %.1f%%",
                    retrying ? NCLRL(@"补下载资源") : NCLRL(@"下载资源"), (unsigned long)done,
                    (unsigned long)sizes.count, activity, 100.0 * fraction];
            if (preferMirror) {
                line = [line stringByAppendingFormat:NCLRL(@"\nBMCLAPI %lu / 官方 %lu"),
                        (unsigned long)mirrorCount, (unsigned long)officialCount];
            }
            report(line, 0.09 + 0.81 * fraction);
        };
        void (^downloadBatch)(NSArray<NSString *> *, NSInteger) = ^(NSArray<NSString *> *batch, NSInteger limit) {
            NSOperationQueue *assetQueue = [NSOperationQueue new];
            assetQueue.maxConcurrentOperationCount = limit;
            for (NSString *hash in batch) {
                [assetQueue addOperationWithBlock:^{
                    @autoreleasepool {
                        [state lock];
                        BOOL stopped = halted || self.cancelRequested;
                        [state unlock];
                        if (stopped) return;
                        NSString *prefix = [hash substringToIndex:2];
                        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
                            @"https://resources.download.minecraft.net/%@/%@", prefix, hash]];
                        NSError *problem = nil;
                        BOOL usedMirror = NO;
                        NSData *data = [self.downloader fetchResource:url
                            toPath:NCLRResourceObjectPath(objects, hash) sha1:hash size:sizes[hash]
                            preferMirror:preferMirror usedMirror:&usedMirror
                            progress:^(unsigned long long bytes, NSString *host) {
                                [state lock];
                                unsigned long long previous = inFlight[hash].unsignedLongLongValue;
                                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                                if (bytes > previous) {
                                    wireBytes += bytes - previous;
                                    lastByteAt = now;
                                }
                                inFlight[hash] = @(bytes);
                                if (now - lastUpdate >= 0.25) {
                                    lastUpdate = now;
                                    reportAssets(now);
                                }
                                [state unlock];
                            } error:&problem];

                        [state lock];
                        [inFlight removeObjectForKey:hash];
                        if (data) {
                            [failures removeObjectForKey:hash];
                            consecutiveFailures = 0;
                            done++;
                            if (usedMirror) mirrorCount++;
                            else officialCount++;
                            transferred += data.length;
                            if (done == sizes.count) reportAssets(NSProcessInfo.processInfo.systemUptime);
                        } else if (!self.cancelRequested) {
                            failures[hash] = problem;
                            lastFailure = problem;
                            consecutiveFailures++;
                            halted = halted || [problem.domain isEqualToString:NCLRResourceStorageErrorDomain] ||
                                ([problem.domain isEqualToString:NSURLErrorDomain] &&
                                 problem.code == NSURLErrorNotConnectedToInternet) ||
                                consecutiveFailures >= 12;
                        }
                        [state unlock];
                    }
                }];
            }
            [assetQueue waitUntilAllOperationsAreFinished];
        };

        reportAssets(started);
        downloadBatch(pending, concurrency);
        if (failures.count && !halted && !self.cancelRequested) {
            retrying = YES;
            reportAssets(NSProcessInfo.processInfo.systemUptime);
            downloadBatch(failures.allKeys, MIN(4, concurrency));
        }
        if (self.cancelRequested) { finish(NCLRL(@"下载已取消")); return; }
        if (done != sizes.count) {
            NSString *reason = lastFailure.localizedDescription ?: NCLRL(@"有资源未完成下载");
            finish([NSString stringWithFormat:NCLRL(@"已保存 %lu/%lu 个资源。%@。再次启动可继续下载。"),
                    (unsigned long)done, (unsigned long)sizes.count, reason]);
            return;
        }
        NCLRLog(@"resource objects: BMCLAPI=%lu Mojang=%lu cache=%lu",
                (unsigned long)mirrorCount, (unsigned long)officialCount, (unsigned long)cachedCount);

        dispatch_sync(dispatch_get_main_queue(), ^{ self.cancellable = NO; });
        if (self.cancelRequested) { finish(NCLRL(@"下载已取消")); return; }

        // Every table is generated from the player's own client.jar, so the
        // app ships no Mojang-derived data.
        report(NCLRL(@"生成并组装游戏资源…"), 0.90);
        NSString *destination = out;
        out = [out stringByAppendingString:@".preparing"];
        NSFileManager *files = NSFileManager.defaultManager;
        NSError *cleanupError = nil;
        if ([files fileExistsAtPath:out] && ![files removeItemAtPath:out error:&cleanupError]) {
            finish(cleanupError.localizedDescription);
            return;
        }
        NCLRCreateDirectory([out stringByDeletingLastPathComponent]);
        const char *message = horizon_ios_assemble_from_jar(jarPath.UTF8String,
                                                           indexPath.UTF8String,
                                                           objects.UTF8String,
                                                           out.UTF8String);
        if (message != NULL) {
            finish([NSString stringWithUTF8String:message]);
            return;
        }
        // hzr-device assembles models/data but not the optional 360 MB sound
        // store; copy the official sounds into the finished tree as well.
        report(NCLRL(@"复制原版音效…"), 0.96);
        NSString *soundRoot = [out stringByAppendingPathComponent:@"assets/minecraft"];
        for (NSString *name in names) {
            NSString *dest = nil;
            if ([name isEqualToString:@"minecraft/sounds.json"]) {
                dest = [soundRoot stringByAppendingPathComponent:@"sounds.json"];
            } else if ([name hasPrefix:@"minecraft/sounds/"]) {
                dest = [soundRoot stringByAppendingPathComponent:
                        [name substringFromIndex:@"minecraft/".length]];
            } else {
                continue;
            }
            NCLRCreateDirectory([dest stringByDeletingLastPathComponent]);
            if ([[NSFileManager defaultManager] fileExistsAtPath:dest]) continue;
            NSString *hash = objectsMap[name][@"hash"];
            NSString *source = [[objects stringByAppendingPathComponent:[hash substringToIndex:2]]
                                stringByAppendingPathComponent:hash];
            NSError *copyError = nil;
            if (![[NSFileManager defaultManager] copyItemAtPath:source toPath:dest error:&copyError]) {
                finish(copyError.localizedDescription);
                return;
            }
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:
                [out stringByAppendingPathComponent:@"horizon-resources.json"]]) {
            finish(NCLRL(@"组装完成但资源清单不存在"));
            return;
        }
        if (![files fileExistsAtPath:[soundRoot stringByAppendingPathComponent:@"sounds.json"]] ||
            ![files fileExistsAtPath:[soundRoot stringByAppendingPathComponent:@"sounds"]]) {
            finish(NCLRL(@"原版音效资源缺失，无法完成安装"));
            return;
        }
        NSError *publishError = nil;
        if ([files fileExistsAtPath:destination] &&
            ![files removeItemAtPath:destination error:&publishError]) {
            finish(publishError.localizedDescription);
            return;
        }
        if (![files moveItemAtPath:out toPath:destination error:&publishError]) {
            finish(publishError.localizedDescription);
            return;
        }
        finish(nil);
    });
}

@end

static CGFloat NCLRSmoothstep(CGFloat x) {
    x = MAX(0.0, MIN(1.0, x));
    return x * x * (3.0 - 2.0 * x);
}

static CIContext *NCLRTransitionCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer : @NO,
        }];
    });
    return context;
}

@interface NCLRPageTransitionCoordinator : NSObject
@property (nonatomic, weak) UIView *containerView;
@property (nonatomic, strong) UIImageView *snapshotView;
@property (nonatomic, strong) UIImage *sourceImage;
@property (nonatomic, strong) CIImage *sourceCIImage;
@property (nonatomic, strong) CIContext *context;
@property (nonatomic, strong) CIFilter *clampFilter;
@property (nonatomic, strong) CIFilter *blurFilter;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) CFTimeInterval startedAt;
@property (nonatomic, assign) NSInteger direction;
@property (nonatomic, assign) BOOL active;
- (instancetype)initWithContainerView:(UIView *)containerView;
- (UIImage *)captureSnapshotFromView:(UIView *)rootView;
- (BOOL)installSnapshot:(UIImage *)image;
- (void)startBlur;
- (void)cancel;
- (void)updateSnapshotFrame;
@end

@implementation NCLRPageTransitionCoordinator

- (instancetype)initWithContainerView:(UIView *)containerView {
    self = [super init];
    if (self) {
        _containerView = containerView;
        _context = NCLRTransitionCIContext();
    }
    return self;
}

- (UIImage *)captureSnapshotFromView:(UIView *)rootView {
    UIView *container = self.containerView;
    if (rootView == nil || container == nil || container.bounds.size.width <= 0.0 ||
        container.bounds.size.height <= 0.0) {
        return nil;
    }
    [rootView layoutIfNeeded];
    CGRect rect = [container convertRect:container.bounds toView:rootView];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:container.bounds.size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
        CGContextRef context = rendererContext.CGContext;
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, -CGRectGetMinX(rect), -CGRectGetMinY(rect));
        [rootView drawViewHierarchyInRect:rootView.bounds afterScreenUpdates:NO];
        CGContextRestoreGState(context);
    }];
}

- (BOOL)installSnapshot:(UIImage *)image {
    UIView *container = self.containerView;
    if (container == nil || image.CGImage == nil || self.context == nil) {
        return NO;
    }
    CIFilter *clamp = [CIFilter filterWithName:@"CIAffineClamp"];
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    CIImage *source = [CIImage imageWithCGImage:image.CGImage];
    if (clamp == nil || blur == nil || source == nil) {
        return NO;
    }

    self.sourceImage = image;
    self.sourceCIImage = source;
    self.clampFilter = clamp;
    self.blurFilter = blur;
    self.snapshotView = [[UIImageView alloc] initWithImage:image];
    self.snapshotView.userInteractionEnabled = NO;
    self.snapshotView.contentMode = UIViewContentModeScaleToFill;
    self.snapshotView.clipsToBounds = YES;
    self.snapshotView.translatesAutoresizingMaskIntoConstraints = YES;
    self.snapshotView.frame = container.bounds;
    self.snapshotView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                          UIViewAutoresizingFlexibleHeight;
    [container addSubview:self.snapshotView];
    self.active = YES;
    return YES;
}

- (void)startBlur {
    if (!self.active || self.snapshotView == nil || self.sourceCIImage == nil) {
        return;
    }
    self.startedAt = CACurrentMediaTime();
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkTick:)];
    if (@available(iOS 10.0, *)) {
        self.displayLink.preferredFramesPerSecond = 60;
    }
    [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)displayLinkTick:(CADisplayLink *)displayLink {
    if (!self.active || self.snapshotView == nil || self.containerView == nil) {
        [self cancel];
        return;
    }
    CGFloat progress = (CGFloat)((CACurrentMediaTime() - self.startedAt) / 0.216);
    progress = MAX(0.0, MIN(1.0, progress));
    CGFloat radius = 0.0;
    if (progress <= 0.45) {
        radius = 16.0 * NCLRSmoothstep(progress / 0.45);
    } else {
        radius = 16.0 * (1.0 - NCLRSmoothstep((progress - 0.45) / 0.55));
    }
    CGFloat alpha = progress <= 0.28
        ? 1.0
        : 1.0 - NCLRSmoothstep((progress - 0.28) / 0.72);
    CGFloat drift = 22.0 * progress * (self.direction >= 0 ? -1.0 : 1.0);
    CGFloat height = MAX(CGRectGetHeight(self.containerView.bounds), 1.0);
    CGFloat verticalScale = 1.0 + (44.0 * progress / height);
    CGAffineTransform scale = CGAffineTransformMakeScale(1.0, verticalScale);
    self.snapshotView.transform = CGAffineTransformConcat(CGAffineTransformMakeTranslation(0.0, drift), scale);
    self.snapshotView.alpha = alpha;

    BOOL rendered = YES;
    if (radius < 0.05) {
        self.snapshotView.image = self.sourceImage;
        self.snapshotView.layer.contents = nil;
    } else {
        [self.clampFilter setValue:self.sourceCIImage forKey:kCIInputImageKey];
        [self.clampFilter setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity]
                            forKey:kCIInputTransformKey];
        CIImage *clamped = self.clampFilter.outputImage;
        [self.blurFilter setValue:clamped forKey:kCIInputImageKey];
        [self.blurFilter setValue:@(radius) forKey:kCIInputRadiusKey];
        CIImage *blurred = self.blurFilter.outputImage;
        CGImageRef renderedImage = blurred == nil
            ? NULL
            : [self.context createCGImage:blurred fromRect:self.sourceCIImage.extent];
        if (renderedImage == NULL) {
            rendered = NO;
        } else {
            self.snapshotView.image = nil;
            self.snapshotView.layer.contents = (__bridge id)renderedImage;
            CGImageRelease(renderedImage);
        }
    }
    if (!rendered || progress >= 1.0) {
        [self cancel];
    }
}

- (void)updateSnapshotFrame {
    if (self.snapshotView != nil && self.containerView != nil) {
        self.snapshotView.frame = self.containerView.bounds;
    }
}

- (void)cancel {
    [self.displayLink invalidate];
    self.displayLink = nil;
    self.active = NO;
    self.snapshotView.layer.contents = nil;
    [self.snapshotView removeFromSuperview];
    self.snapshotView = nil;
    self.sourceImage = nil;
    self.sourceCIImage = nil;
    self.clampFilter = nil;
    self.blurFilter = nil;
}

- (void)dealloc {
    [self.displayLink invalidate];
}
@end

/// The first frame after a cold start: the brand mark, a breathing glow of its
/// blue and a sweeping bar, held until the first page has been laid out. It
/// covers the empty layout and the first skin download instead of flashing a
/// bare canvas.
@interface NCLRBootSplashView : UIView
@property (nonatomic, strong) UIImageView *markView;
@property (nonatomic, strong) CAGradientLayer *glow;
@property (nonatomic, strong) UILabel *wordmark;
@property (nonatomic, strong) UILabel *tagline;
@property (nonatomic, strong) UIView *barTrack;
@property (nonatomic, strong) UIView *bar;
@property (nonatomic, assign) CFTimeInterval shownAt;
@property (nonatomic, assign) BOOL dismissed;
- (void)startAnimating;
- (void)dismissAnimated:(BOOL)animated;
@end

@implementation NCLRBootSplashView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = NCLRCanvas();
        self.shownAt = CACurrentMediaTime();

        self.glow = [CAGradientLayer layer];
        self.glow.type = kCAGradientLayerRadial;
        self.glow.colors = @[
            (__bridge id)[NCLRAccent() colorWithAlphaComponent:NCLRDarkMode ? 0.30 : 0.20].CGColor,
            (__bridge id)[NCLRAccent() colorWithAlphaComponent:0.0].CGColor,
        ];
        self.glow.locations = @[@0.0, @1.0];
        self.glow.startPoint = CGPointMake(0.5, 0.5);
        self.glow.endPoint = CGPointMake(1.0, 1.0);
        [self.layer addSublayer:self.glow];

        self.markView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"BrandIcon"]];
        self.markView.translatesAutoresizingMaskIntoConstraints = NO;
        self.markView.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:self.markView];

        self.wordmark = [[UILabel alloc] init];
        self.wordmark.translatesAutoresizingMaskIntoConstraints = NO;
        self.wordmark.text = @"Ktan";
        self.wordmark.font = NCLRPixelFont(30.0, UIFontWeightHeavy);
        self.wordmark.textColor = NCLRDarkMode ? [UIColor colorWithWhite:0.97 alpha:1.0]
                                               : [UIColor colorWithWhite:0.10 alpha:1.0];
        self.wordmark.textAlignment = NSTextAlignmentCenter;
        [self addSubview:self.wordmark];

        self.tagline = [[UILabel alloc] init];
        self.tagline.translatesAutoresizingMaskIntoConstraints = NO;
        self.tagline.attributedText = [[NSAttributedString alloc]
            initWithString:@"LAUNCHER · KTAN LABS"
                attributes:@{
                    NSKernAttributeName : @2.2,
                    NSFontAttributeName : NCLRPixelFont(9.0, UIFontWeightBold),
                    NSForegroundColorAttributeName : NCLRAccent(),
                }];
        self.tagline.textAlignment = NSTextAlignmentCenter;
        [self addSubview:self.tagline];

        self.barTrack = [[UIView alloc] init];
        self.barTrack.translatesAutoresizingMaskIntoConstraints = NO;
        self.barTrack.backgroundColor = [NCLRAccent() colorWithAlphaComponent:0.16];
        self.barTrack.layer.cornerRadius = 1.5;
        self.barTrack.clipsToBounds = YES;
        [self addSubview:self.barTrack];

        self.bar = [[UIView alloc] init];
        self.bar.backgroundColor = NCLRAccent();
        self.bar.layer.cornerRadius = 1.5;
        [self.barTrack addSubview:self.bar];

        [NSLayoutConstraint activateConstraints:@[
            [self.markView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [self.markView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-34.0],
            [self.markView.widthAnchor constraintEqualToConstant:116.0],
            [self.markView.heightAnchor constraintEqualToConstant:116.0],
            [self.wordmark.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [self.wordmark.topAnchor constraintEqualToAnchor:self.markView.bottomAnchor constant:14.0],
            [self.tagline.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [self.tagline.topAnchor constraintEqualToAnchor:self.wordmark.bottomAnchor constant:6.0],
            [self.barTrack.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [self.barTrack.topAnchor constraintEqualToAnchor:self.tagline.bottomAnchor constant:22.0],
            [self.barTrack.widthAnchor constraintEqualToConstant:132.0],
            [self.barTrack.heightAnchor constraintEqualToConstant:3.0],
        ]];
        // Core Animation drops animations added while the app is still inactive
        // (a cold start adds this view before the scene becomes active), and it
        // does not restore them when the app comes back. Re-arm on every
        // activation so the mark never sits frozen.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(applicationDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        // A tap skips the hold: the splash is a cover, never a screen the person
        // has to wait behind.
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(tapped)]];
    }
    return self;
}

- (void)tapped {
    [self dismissAnimated:!UIAccessibilityIsReduceMotionEnabled()];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window != nil) [self startAnimating];
}

- (void)applicationDidBecomeActive {
    [self installAnimations:YES];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.glow.frame = CGRectInset(self.markView.frame, -76.0, -76.0);
    [CATransaction commit];
    [self startAnimating];
}

- (void)startAnimating {
    if (self.dismissed || UIAccessibilityIsReduceMotionEnabled()) return;
    [self installAnimations:NO];
}

/// `restart` rebuilds the animations from the beginning: iOS strips them from a
/// backgrounded app and never puts them back, so re-adding only the missing ones
/// would leave the splash static after the app returns.
- (void)installAnimations:(BOOL)restart {
    if (self.dismissed || UIAccessibilityIsReduceMotionEnabled()) return;
    if (restart) {
        [self.glow removeAllAnimations];
        [self.markView.layer removeAllAnimations];
        [self.bar.layer removeAllAnimations];
    }
    if ([self.glow animationForKey:@"pulse"] == nil) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @0.45;
        pulse.toValue = @1.0;
        pulse.duration = 1.7;
        pulse.autoreverses = YES;
        pulse.repeatCount = 1.0e6;
        [self.glow addAnimation:pulse forKey:@"pulse"];
    }
    if ([self.markView.layer animationForKey:@"breathe"] == nil) {
        CABasicAnimation *breathe = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        breathe.fromValue = @0.975;
        breathe.toValue = @1.025;
        breathe.duration = 1.7;
        breathe.autoreverses = YES;
        breathe.repeatCount = 1.0e6;
        breathe.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.markView.layer addAnimation:breathe forKey:@"breathe"];
    }
    CGFloat track = CGRectGetWidth(self.barTrack.bounds);
    if (track <= 0.0) return;
    CGFloat width = MAX(30.0, track * 0.36);
    self.bar.frame = CGRectMake(0.0, 0.0, width, CGRectGetHeight(self.barTrack.bounds));
    if ([self.bar.layer animationForKey:@"sweep"] == nil) {
        CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"position.x"];
        sweep.fromValue = @(-width * 0.5);
        sweep.toValue = @(track + width * 0.5);
        sweep.duration = 1.25;
        sweep.repeatCount = 1.0e6;
        sweep.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.bar.layer addAnimation:sweep forKey:@"sweep"];
    }
}

- (void)dismissAnimated:(BOOL)animated {
    if (self.dismissed) return;
    self.dismissed = YES;
    [self.glow removeAllAnimations];
    [self.markView.layer removeAllAnimations];
    [self.bar.layer removeAllAnimations];
    if (!animated) {
        [self removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.42
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.alpha = 0.0;
        self.markView.transform = CGAffineTransformMakeScale(1.08, 1.08);
        self.wordmark.alpha = 0.0;
        self.tagline.alpha = 0.0;
        self.barTrack.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

@end

@interface NCLRRootController : UIViewController
@property (nonatomic, strong) UIView *sidebar;
@property (nonatomic, strong) NSLayoutConstraint *sidebarWidth;
@property (nonatomic, strong) NCLRSidebarController *sidebarController;
@property (nonatomic) NSUInteger accountAvatarRevision;
@property (nonatomic, strong) UIView *content;
@property (nonatomic, assign) NSInteger page;
@property (nonatomic, assign) NSInteger initialPage;
@property (nonatomic, strong) NCLRPageTransitionCoordinator *pageTransitionCoordinator;
@property (nonatomic, strong) CAGradientLayer *backdrop;
@property (nonatomic, strong) NCLRBootSplashView *bootSplash;
@property (nonatomic, strong) UIViewController *currentPageController;
@property (nonatomic, strong) UIViewController *outgoingPageController;
@property (nonatomic, assign) NSUInteger transitionGeneration;
@property (nonatomic, assign) BOOL hasDisplayedPage;
@property (nonatomic, assign) BOOL transitionInFlight;
@end

@implementation NCLRRootController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    // A soft vertical shade instead of a stone tile: the page sits under a
    // quiet gradient and the cards carry the structure.
    CAGradientLayer *backdrop = [CAGradientLayer layer];
    backdrop.colors = @[
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:NCLRDarkMode ? 0.035 : 0.60].CGColor,
        (__bridge id)[UIColor clearColor].CGColor,
        (__bridge id)[UIColor colorWithWhite:0.0 alpha:NCLRDarkMode ? 0.20 : 0.05].CGColor,
    ];
    backdrop.locations = @[@0.0, @0.55, @1.0];
    backdrop.startPoint = CGPointMake(0.5, 0.0);
    backdrop.endPoint = CGPointMake(0.5, 1.0);
    [self.view.layer insertSublayer:backdrop atIndex:0];
    self.backdrop = backdrop;

    self.sidebar = [[UIView alloc] init];
    self.sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    self.sidebar.backgroundColor = NCLRBlockCanvasColor();
    self.sidebar.clipsToBounds = YES;
    // The sidebar is a separate surface with a hairline seam.
    UIView *sidebarEdge = [[UIView alloc] init];
    sidebarEdge.translatesAutoresizingMaskIntoConstraints = NO;
    sidebarEdge.backgroundColor = NCLRBorder();
    sidebarEdge.userInteractionEnabled = NO;
    [self.view addSubview:self.sidebar];
    [self.view addSubview:sidebarEdge];
    [NSLayoutConstraint activateConstraints:@[
        [sidebarEdge.leadingAnchor constraintEqualToAnchor:self.sidebar.trailingAnchor],
        [sidebarEdge.topAnchor constraintEqualToAnchor:self.sidebar.topAnchor],
        [sidebarEdge.bottomAnchor constraintEqualToAnchor:self.sidebar.bottomAnchor],
        [sidebarEdge.widthAnchor constraintEqualToConstant:1.0],
    ]];

    self.content = [[UIView alloc] init];
    self.content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.content];
    self.sidebarWidth = [self.sidebar.widthAnchor constraintEqualToConstant:228.0];
    [NSLayoutConstraint activateConstraints:@[
        [self.sidebar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.sidebar.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.sidebar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        self.sidebarWidth,
        [self.content.leadingAnchor constraintEqualToAnchor:self.sidebar.trailingAnchor constant:1.0],
        [self.content.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.content.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.content.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    __weak typeof(self) weakSelf = self;
    self.sidebarController = [[NCLRSidebarController alloc]
        initWithCanvasColor:NCLRCanvas()
        selectionColor:NCLRSidebarSelectionColor()
        selectedForegroundColor:NCLRSidebarSelectedForeground()
        foregroundColor:NCLRSidebarUnselectedForeground()
        accentColor:NCLRAccent()
        selectionHandler:^(NSInteger page) {
            [weakSelf showPage:page];
        }];
    [self addChildViewController:self.sidebarController];
    UIView *sidebarView = self.sidebarController.view;
    sidebarView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sidebar addSubview:sidebarView];
    [NSLayoutConstraint activateConstraints:@[
        [sidebarView.leadingAnchor constraintEqualToAnchor:self.sidebar.leadingAnchor],
        [sidebarView.trailingAnchor constraintEqualToAnchor:self.sidebar.trailingAnchor],
        [sidebarView.topAnchor constraintEqualToAnchor:self.sidebar.topAnchor],
        [sidebarView.bottomAnchor constraintEqualToAnchor:self.sidebar.bottomAnchor],
    ]];
    [self.sidebarController didMoveToParentViewController:self];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshAccount)
                                                 name:NCLRAvatarUpdatedNotification
                                               object:nil];
    self.pageTransitionCoordinator = [[NCLRPageTransitionCoordinator alloc]
        initWithContainerView:self.content];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(cancelPageTransitionNotification:)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(cancelPageTransitionNotification:)
                                                 name:UIAccessibilityReduceMotionStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(pageBlurPreferenceChanged:)
                                                 name:NCLRPageTransitionBlurPreferenceChangedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languagePreferenceChanged:)
                                                 name:NCLRLanguageDidChangeNotification
                                               object:nil];
    [self showPage:self.initialPage];

    // Once per process: a theme or language switch rebuilds the root controller
    // and must not replay the cold-start animation.
    static BOOL showedBootSplash = NO;
    if (!showedBootSplash) {
        showedBootSplash = YES;
        NCLRBootSplashView *boot = [[NCLRBootSplashView alloc] initWithFrame:CGRectZero];
        boot.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:boot];
        [NSLayoutConstraint activateConstraints:@[
            [boot.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [boot.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [boot.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [boot.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        ]];
        self.bootSplash = boot;
        [boot startAnimating];
        // Dismissal cannot hang off the layout pass: a cold start lays this view
        // out before the hold is up, and when no later layout arrives the splash
        // stayed on screen for good. A deadline retires it; the second one fires
        // even if the first page is still busy, so a slow page cannot pin it.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf retireBootSplash:NO];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf retireBootSplash:YES];
        });
    }

    if (![NSUserDefaults.standardUserDefaults boolForKey:NCLROnboardingCompletedKey]) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NCLRRootController *root = weakSelf;
            if (!root || root.presentedViewController != nil || root.view.window == nil) return;
            NCLROnboardingController *onboarding = [NCLROnboardingController new];
            onboarding.modalPresentationStyle = UIModalPresentationFullScreen;
            [root presentViewController:onboarding animated:YES completion:nil];
        });
    }
}

/// `force` drops the splash even when the first page is still busy: it covers a
/// cold layout, it must not hold the launcher behind a slow page.
- (void)retireBootSplash:(BOOL)force {
    NCLRBootSplashView *boot = self.bootSplash;
    if (boot == nil || boot.dismissed) return;
    BOOL ready = self.hasDisplayedPage && !self.transitionInFlight &&
                 self.currentPageController.view.window != nil;
    if (!ready && !force) {
        // The page is still arriving: ask for the layout pass that checks again.
        [self.view setNeedsLayout];
        return;
    }
    [boot dismissAnimated:!UIAccessibilityIsReduceMotionEnabled()];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.pageTransitionCoordinator cancel];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    if (self.transitionInFlight) {
        [self cancelPageTransition];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.backdrop.frame = self.view.bounds;
    [self updateAccountSidebar];
    [self.pageTransitionCoordinator updateSnapshotFrame];
    if (self.bootSplash != nil && !self.bootSplash.dismissed &&
        CACurrentMediaTime() - self.bootSplash.shownAt > 0.8) {
        [self retireBootSplash:NO];
    }
}

/// The sidebar keeps its labels readable on a narrow phone by giving up width
/// before the content does; the account page drops it entirely.
- (void)updateAccountSidebar {
    CGRect bounds = self.view.bounds;
    BOOL compactAccount = self.page == NCLRAccountPage && CGRectGetWidth(bounds) < 480;
    self.sidebar.hidden = compactAccount;
    // The rail follows the screen instead of three fixed widths: 176 pt is the
    // smallest width where a label fits on one line, up to 260 pt on an iPad
    // Pro. The content column keeps the rest, so no page scrolls sideways.
    CGFloat width = MIN(248.0, MAX(164.0, CGRectGetWidth(bounds) * 0.235));
    if (compactAccount) width = 0.0;
    if (self.sidebarWidth.constant != width) self.sidebarWidth.constant = width;
    if ([self.currentPageController isKindOfClass:NCLRAccountController.class]) {
        NCLRAccountController *account = (NCLRAccountController *)self.currentPageController;
        [account.wardrobe setShowsReturnToLauncher:compactAccount];
    }
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return self.page == NCLRAccountPage ? UIInterfaceOrientationMaskAllButUpsideDown : UIInterfaceOrientationMaskLandscape;
}

- (void)updateOrientationsAfterLeavingAccount:(BOOL)leaving {
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        if (leaving) {
            UIWindowSceneGeometryPreferencesIOS *preferences = [[UIWindowSceneGeometryPreferencesIOS alloc]
                initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
            [self.view.window.windowScene requestGeometryUpdateWithPreferences:preferences errorHandler:nil];
        }
    } else {
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [self cancelPageTransition];
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
}

- (void)viewWillDisappear:(BOOL)animated {
    [self cancelPageTransition];
    [super viewWillDisappear:animated];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection != nil &&
        self.traitCollection.userInterfaceStyle != previousTraitCollection.userInterfaceStyle) {
        [self cancelPageTransition];
        if (NCLRThemeModeValue == NCLRThemeModeSystem && self.view.window.rootViewController == self) {
            NCLRThemeResolveFromTraitCollection(self.traitCollection);
            NSInteger page = self.page;
            NCLRRootController *root = [[NCLRRootController alloc] init];
            root.initialPage = page;
            self.view.window.rootViewController = root;
        }
    }
}

- (void)showPage:(NSInteger)page {
    if (self.hasDisplayedPage && page == self.page) {
        return;
    }
    [self transitionToPage:page forceReload:NO];
}

- (void)reloadCurrentPage {
    [self transitionToPage:self.page forceReload:YES];
}

- (void)updateNavigationSelectionForPage:(NSInteger)page animated:(BOOL)animated {
    [self.sidebarController setSelectedPage:page animated:animated];
}

- (void)detachController:(UIViewController *)controller {
    if (controller == nil || controller.parentViewController != self) {
        return;
    }
    [controller willMoveToParentViewController:nil];
    [controller.view removeFromSuperview];
    [controller removeFromParentViewController];
}

- (void)cancelPageTransition {
    self.transitionGeneration += 1;
    self.transitionInFlight = NO;
    [self.pageTransitionCoordinator cancel];
    [self.currentPageController.view.layer removeAllAnimations];
    self.currentPageController.view.alpha = 1.0;
    self.currentPageController.view.transform = CGAffineTransformIdentity;
    [self detachController:self.outgoingPageController];
    self.outgoingPageController = nil;
}

- (void)cancelPageTransitionNotification:(NSNotification *)notification {
    [self cancelPageTransition];
}

- (void)pageBlurPreferenceChanged:(NSNotification *)notification {
    if (self.transitionInFlight) {
        [self cancelPageTransition];
    }
}

- (void)languagePreferenceChanged:(NSNotification *)notification {
    if (self.view.window.rootViewController != self) {
        return;
    }
    NSInteger page = self.page;
    NCLRRootController *root = [[NCLRRootController alloc] init];
    root.initialPage = page;
    self.view.window.rootViewController = root;
}

- (UIViewController *)controllerForPage:(NSInteger)page {
    UIViewController *controller = nil;
    switch (page) {
        case 1: controller = [[NCLRVersionsController alloc] init]; break;
        case 2: controller = [[NCLRModsController alloc] init]; break;
        case 3: {
            NCLRPackController *c = [[NCLRPackController alloc] init];
            c.pageTitle = NCLRL(@"光影包");
            c.pageSubtitle = NCLRL(@"导入和管理本地光影包");
            c.directoryName = @"shaderpacks";
            c.emptyText = NCLRL(@"还没有光影包。点击右上角导入 .zip / .hshader，或直接放入 shaderpacks 文件夹。");
            c.extensions = @[@"zip", @"hshader"];
            c.noteText = NCLRL(@"目录：Documents/shaderpacks。经典 shaders/ 文件夹、.zip 或 .hshader 都可被 Horizon 读取。");
            controller = c;
            break;
        }
        case 4: {
            NCLRPackController *c = [[NCLRPackController alloc] init];
            c.pageTitle = NCLRL(@"资源包");
            c.pageSubtitle = NCLRL(@"导入和管理本地资源包");
            c.directoryName = @"resourcepacks";
            c.emptyText = NCLRL(@"还没有资源包。点击右上角导入 .zip，或直接放入 resourcepacks 文件夹。");
            c.extensions = @[@"zip"];
            c.noteText = NCLRL(@"目录：Documents/resourcepacks。导入后在游戏内资源包页面启用。");
            controller = c;
            break;
        }
        case 5: controller = [[NCLRTouchPageController alloc] init]; break;
        case 6: controller = [[NCLRSettingsController alloc] init]; break;
        case NCLRAccountPage: controller = [[NCLRAccountController alloc] init]; break;
        default: controller = [[NCLRHomeController alloc] init]; break;
    }
    return controller;
}

- (void)transitionToPage:(NSInteger)page forceReload:(BOOL)forceReload {
    NSInteger previousPage = self.page;
    BOOL firstPage = !self.hasDisplayedPage;
    BOOL reducedMotion = UIAccessibilityIsReduceMotionEnabled();
    BOOL animated = !firstPage && !forceReload;
    NSInteger direction = page >= previousPage ? 1 : -1;

    self.page = page;
    [self updateNavigationSelectionForPage:page animated:animated];
    [self cancelPageTransition];

    UIViewController *oldController = self.currentPageController;
    BOOL useBlur = animated && !reducedMotion && NCLRPageTransitionBlurEnabled();
    UIImage *snapshot = useBlur
        ? [self.pageTransitionCoordinator captureSnapshotFromView:self.view]
        : nil;
    if (snapshot == nil || ![self.pageTransitionCoordinator installSnapshot:snapshot]) {
        useBlur = NO;
        [self.pageTransitionCoordinator cancel];
    }

    if (oldController != nil && (firstPage || forceReload || useBlur)) {
        [self detachController:oldController];
    }

    UIViewController *controller = [self controllerForPage:page];
    if ([controller isKindOfClass:[NCLRPageController class]]) {
        __weak typeof(self) weakSelf = self;
        ((NCLRPageController *)controller).onDataChanged = ^{
            [weakSelf reloadCurrentPage];
        };
        ((NCLRPageController *)controller).onOpenAccount = ^{ [weakSelf showPage:NCLRAccountPage]; };
    }
    if (page == NCLRAccountPage) {
        NCLRAccountController *account = (NCLRAccountController *)controller;
        NSInteger returnPage = previousPage == NCLRAccountPage ? 0 : previousPage;
        __weak typeof(self) weakSelf = self;
        account.onReturnToLauncher = ^{ [weakSelf showPage:returnPage]; };
    }
    [self addChildViewController:controller];
    controller.view.translatesAutoresizingMaskIntoConstraints = NO;
    [self.content addSubview:controller.view];
    [NSLayoutConstraint activateConstraints:@[
        [controller.view.leadingAnchor constraintEqualToAnchor:self.content.leadingAnchor],
        [controller.view.trailingAnchor constraintEqualToAnchor:self.content.trailingAnchor],
        [controller.view.topAnchor constraintEqualToAnchor:self.content.topAnchor],
        [controller.view.bottomAnchor constraintEqualToAnchor:self.content.bottomAnchor],
    ]];
    [controller didMoveToParentViewController:self];

    self.outgoingPageController = oldController;
    self.currentPageController = controller;
    self.hasDisplayedPage = YES;
    [self updateAccountSidebar];
    if ((previousPage == NCLRAccountPage) != (page == NCLRAccountPage)) {
        [self updateOrientationsAfterLeavingAccount:page != NCLRAccountPage];
    }
    if (!animated) {
        controller.view.alpha = 1.0;
        controller.view.transform = CGAffineTransformIdentity;
        [self detachController:self.outgoingPageController];
        self.outgoingPageController = nil;
        [self refreshAccount];
        return;
    }

    CGFloat enterOffset = reducedMotion ? 12.0 : 46.0;
    CGFloat enterDuration = reducedMotion ? 0.192 : 0.336;
    controller.view.alpha = 0.0;
    // The page arrives slightly smaller and settles into place: the spring does
    // the depth, the scale keeps it from reading as a slide on a flat plane.
    CGAffineTransform enter = CGAffineTransformMakeTranslation(0.0, enterOffset * direction);
    if (!reducedMotion) {
        enter = CGAffineTransformConcat(enter, CGAffineTransformMakeScale(0.986, 0.986));
    }
    controller.view.transform = enter;

    NSUInteger generation = self.transitionGeneration;
    if (useBlur) {
        self.pageTransitionCoordinator.direction = direction;
        [self.pageTransitionCoordinator startBlur];
    } else if (oldController != nil) {
        CGFloat exitOffset = reducedMotion ? 8.0 : 16.0;
        oldController.view.alpha = 1.0;
        oldController.view.transform = CGAffineTransformIdentity;
        [UIView animateWithDuration:(reducedMotion ? 0.064 : 0.096)
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionCurveEaseIn
                         animations:^{
            oldController.view.alpha = 0.0;
            oldController.view.transform = CGAffineTransformMakeTranslation(0.0,
                                                                              -exitOffset * direction);
        } completion:^(BOOL finished) {
            if (self.transitionGeneration == generation &&
                self.outgoingPageController == oldController) {
                [self detachController:oldController];
                self.outgoingPageController = nil;
            }
        }];
    }

    self.transitionInFlight = YES;
    [UIView animateWithDuration:enterDuration
                          delay:useBlur || reducedMotion ? 0.0 : 0.072
         usingSpringWithDamping:reducedMotion ? 1.0 : 0.82
          initialSpringVelocity:reducedMotion ? 0.0 : 0.5
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionCurveEaseInOut
                    animations:^{
        controller.view.alpha = 1.0;
        controller.view.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        if (self.transitionGeneration == generation &&
            self.currentPageController == controller) {
            controller.view.alpha = 1.0;
            controller.view.transform = CGAffineTransformIdentity;
            self.transitionInFlight = NO;
            [self detachController:self.outgoingPageController];
            self.outgoingPageController = nil;
        }
    }];
}

- (void)refreshAccount {
    NSDictionary *account = NCLRAuth.shared.selectedAccount;
    NSString *name = account[@"name"] ?: NCLRL(@"未登录");
    NSString *detail = account ? NCLRAccountKind(account) : NCLRL(@"添加账号");
    NSUInteger revision = ++self.accountAvatarRevision;
    __weak typeof(self) weakSelf = self;
    NCLRLoadAccountPreview(account, ^(UIImage *skin, UIImage *cape, BOOL slim) {
        if (weakSelf.accountAvatarRevision != revision) return;
        [weakSelf.sidebarController updateAccountWithName:name detail:detail avatarImage:NCLRSkinHeadImage(skin)];
    });
}
@end

#pragma mark - App

// iOS shows its local-network prompt the first time an app touches the LAN.
// A short Bonjour browse at startup asks it once, before the player tries to
// join a LAN world (iOS has no cellular permission prompt; cellular data is
// used automatically when there is no Wi-Fi).
@interface NCLRLocalNetworkPermission : NSObject <NSNetServiceBrowserDelegate>
@property (nonatomic, strong) NSNetServiceBrowser *browser;
+ (instancetype)shared;
- (void)askOnFirstLaunch;
@end

@implementation NCLRLocalNetworkPermission
+ (instancetype)shared {
    static NCLRLocalNetworkPermission *permission;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ permission = [[NCLRLocalNetworkPermission alloc] init]; });
    return permission;
}

- (void)askOnFirstLaunch {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"NCLRLocalNetworkAsked"]) return;
    [defaults setBool:YES forKey:@"NCLRLocalNetworkAsked"];
    self.browser = [NSNetServiceBrowser new];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_minecraft._tcp" inDomain:@"local."];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf.browser stop];
        weakSelf.browser = nil;
    });
}
@end

@interface NCLRSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

// The first launch asks for local-network access with a Bonjour browse. A
// short request to the project host there also makes the app open a real
// network path immediately, so the wireless-data prompt lands on the launcher
// instead of in the middle of the first resource download.
static void NCLRWarmUpNetwork(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"NCLRNetworkWarmupDone"]) return;
    [defaults setBool:YES forKey:@"NCLRNetworkWarmupDone"];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 3.0;
    config.timeoutIntervalForResource = 3.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://nclauncher.top/"]
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:3.0];
    [[session dataTaskWithRequest:request
               completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)data; (void)response; (void)error;
        [session finishTasksAndInvalidate];
    }] resume];
}

@implementation NCLRSceneDelegate
- (UIInterfaceOrientationMask)supportedInterfaceOrientationsForWindowScene:(UIWindowScene *)windowScene API_AVAILABLE(ios(27.0)) {
    UIViewController *root = self.window.rootViewController;
    return [root isKindOfClass:NCLRRootController.class] ? root.supportedInterfaceOrientations : UIInterfaceOrientationMaskLandscape;
}

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) {
        return;
    }
    NCLRInstallStartupDiagnostics();
    NCLRLog(@"scene connected");
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    NCLRThemeLoad();
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.overrideUserInterfaceStyle = NCLRThemeOverrideStyle();
    NCLRThemeResolveFromTraitCollection(self.window.traitCollection);
    self.window.rootViewController = [[NCLRRootController alloc] init];
    self.window.windowLevel = UIWindowLevelNormal;
    [self.window makeKeyAndVisible];
    [[NCLRHardwareInput shared] start];
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRWarmUpNetwork();
        [[NCLRLocalNetworkPermission shared] askOnFirstLaunch];
    });
}

// Returning from the background leaves the session deactivated on some
// devices; the game's output is silent until it is activated again. Activating
// the mixable category here does not take the output from another player.
- (void)sceneDidBecomeActive:(UIScene *)scene {
    if (!NCLRGameAudioActive) return;
    NCLRConfigureAudioSessionForMixing();
}
@end

@interface NCLRAppDelegate : UIResponder <UIApplicationDelegate>
@end


static UIWindow *NCLRIMEKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.01 || !window.userInteractionEnabled) continue;
            if (window.isKeyWindow) return window;
            if (!fallback) fallback = window;
        }
    }
    return fallback;
}

// The shell owns the text-input responder while the game wants the keyboard.
// Winit's view only implements UIKeyInput, which cannot compose Chinese; a real
// UITextView can, and its committed text goes to the game as WindowEvent::Ime.
@interface NCLRTextInput : NSObject <UITextViewDelegate>
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *lastText;
+ (instancetype)shared;
- (void)begin;
- (void)end;
@end

@implementation NCLRTextInput
+ (instancetype)shared {
    static NCLRTextInput *input;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ input = [[NCLRTextInput alloc] init]; });
    return input;
}

- (void)begin {
    UIWindow *window = NCLRIMEKeyWindow();
    NCLRLog(@"IME: begin window=%@ class=%@ key=%d (textView=%@)",
            window, window ? NSStringFromClass(window.class) : @"nil", window.isKeyWindow,
            self.textView ? @"yes" : @"no");
    if (!window) {
        NCLRLog(@"IME: begin aborted, no key window");
        return;
    }
    if (!self.textView) {
        UITextView *view = [[UITextView alloc] initWithFrame:
            CGRectMake(0.0, window.bounds.size.height - 1.0, 1.0, 1.0)];
        view.backgroundColor = UIColor.clearColor;
        view.tintColor = UIColor.clearColor;
        view.alpha = 0.02;
        view.keyboardType = UIKeyboardTypeDefault;
        view.autocorrectionType = UITextAutocorrectionTypeNo;
        view.autocapitalizationType = UITextAutocapitalizationTypeNone;
        view.spellCheckingType = UITextSpellCheckingTypeNo;
        view.delegate = self;
        self.textView = view;
    }
    self.textView.text = @"";
    self.lastText = @"";
    [window addSubview:self.textView];
    NCLRIMEActiveFlag = YES;
    BOOL became = [self.textView becomeFirstResponder];
    if (!became) NCLRIMEActiveFlag = NO;
    NCLRLog(@"IME: begin becomeFirstResponder=%d keyWindowNow=%@",
            became, NCLRIMEKeyWindow() ? NSStringFromClass(NCLRIMEKeyWindow().class) : @"nil");
}

- (void)end {
    NCLRLog(@"IME: end called (textView=%@)", self.textView ? @"yes" : @"no");
    NCLRIMEActiveFlag = NO;
    [self.textView resignFirstResponder];
    [self.textView removeFromSuperview];
    self.textView.text = @"";
    self.lastText = @"";
}

- (void)textViewDidChange:(UITextView *)textView {
    // While a Chinese keyboard composes, the text view holds marked (pinyin)
    // text; only the committed string is text the game should receive.
    if (textView.markedTextRange != nil) return;
    [self flushText:textView.text ?: @""];
}

- (void)flushText:(NSString *)text {
    NSString *previous = self.lastText ?: @"";
    if ([text isEqualToString:previous]) return;
    self.lastText = text;
    if (text.length > previous.length && [text hasPrefix:previous]) {
        [self commit:[text substringFromIndex:previous.length]];
        return;
    }
    if (text.length < previous.length && [previous hasPrefix:text]) {
        for (NSUInteger index = 0; index < previous.length - text.length; index++) {
            [self backspace];
        }
        return;
    }
    NSUInteger prefix = 0;
    NSUInteger limit = MIN(text.length, previous.length);
    while (prefix < limit && [text characterAtIndex:prefix] == [previous characterAtIndex:prefix]) {
        prefix++;
    }
    NSString *tail = [text substringFromIndex:prefix];
    if (tail.length > 0) {
        [self commit:tail];
    } else {
        [self backspace];
    }
}

- (BOOL)textView:(UITextView *)textView
    shouldChangeTextInRange:(NSRange)range
            replacementText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) {
        horizon_ios_hardware_key(0x28, 1, 0, 0);
        horizon_ios_hardware_key(0x28, 0, 0, 0);
        return NO;
    }
    return YES;
}

- (void)commit:(NSString *)text {
    if (text.length == 0) return;
    horizon_ios_text_commit(text.UTF8String);
}

- (void)backspace {
    horizon_ios_hardware_key(0x2A, 1, 0, 0);
    horizon_ios_hardware_key(0x2A, 0, 0, 0);
}
@end

static void NCLRTextInputBeginHook(void) {
    NCLRLog(@"IME: begin hook invoked");
    if (!NCLRAutoKeyboardEnabled()) {
        NCLRLog(@"IME: begin skipped, automatic keyboard is off");
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRLog(@"IME: begin (async) calling NCLRTextInput begin");
        [[NCLRTextInput shared] begin];
        // The game keeps receiving touches while the keyboard is up: the text
        // view is a 1x1 responder and the touch bridge already skips it, so a
        // tap on the world or on the field still reaches the game. Dropping the
        // overlay here made every tap while typing disappear, so nothing could
        // take the focus away from the field and the keyboard could not close.
    });
}

static void NCLRTextInputEndHook(void) {
    NCLRLog(@"IME: end hook invoked");
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRLog(@"IME: end (async) calling NCLRTextInput end");
        [[NCLRTextInput shared] end];
    });
}

@implementation NCLRAppDelegate
- (UIInterfaceOrientationMask)application:(UIApplication *)application supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    UIViewController *root = window.rootViewController;
    return [root isKindOfClass:NCLRRootController.class] ? root.supportedInterfaceOrientations : UIInterfaceOrientationMaskLandscape;
}

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    NCLRInstallStartupDiagnostics();
    horizon_ios_set_text_input_hooks(NCLRTextInputBeginHook, NCLRTextInputEndHook);
    // Updating the IPA no longer re-runs resource preparation. The prepared
    // tree, the touch layouts and the input preferences are the player's; a
    // new build keeps them instead of deleting and rebuilding everything on
    // first launch. Only the build number is recorded, so a migration can tell
    // builds apart later.
    {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *current = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"";
        if (current.length > 0) {
            [defaults setObject:current forKey:@"NCLRLastBuildVersion"];
        }
    }
    // A call or Siri interrupts the mixable session; when the system says the
    // game may resume, re-arm the same category so the engine gets its output
    // back without taking Apple Music or a picture-in-picture player down.
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(audioSessionInterrupted:)
                                               name:AVAudioSessionInterruptionNotification
                                             object:nil];
    if ([NCLRActiveTouchController() isEqualToString:@"touchpad"] &&
        ![NSFileManager.defaultManager fileExistsAtPath:NCLRTouchpadPath()]) {
        NSError *error = nil;
        if (![NCLRReadTouchpadProfile() prepareForGameWithError:&error]) {
            NSLog(@"Unable to create the default touchpad layout: %@", error);
        }
    }
    (void)NCLRInputPreferences.shared;
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    [[NCLRTextInput shared] end];
}

- (void)audioSessionInterrupted:(NSNotification *)note {
    if (!NCLRGameAudioActive) return;
    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue != AVAudioSessionInterruptionTypeEnded) return;
    NSNumber *options = note.userInfo[AVAudioSessionInterruptionOptionKey];
    if (!(options.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume)) return;
    NCLRConfigureAudioSessionForMixing();
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // Before UIKit starts: a host that supplies its own app delegate never
        // calls ours, and this is the only place both paths are guaranteed to
        // reach. Without it a crash leaves nothing behind.
        NCLRInstallStartupDiagnostics();
        // The launcher owns UIApplicationMain. The engine is started later,
        // from launchTapped, through patched winit's late-start path.
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([NCLRAppDelegate class]));
    }
}
