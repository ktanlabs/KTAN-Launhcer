#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NCLRLanguageMode) {
    NCLRLanguageModeSystem = 0,
    NCLRLanguageModeChinese = 1,
    NCLRLanguageModeEnglish = 2,
    NCLRLanguageModeTurkish = 3,
};

extern NSString *const NCLRLanguageModeKey;
extern NSString *const NCLRLanguageDidChangeNotification;

/// Stored preference; NCLRLanguageModeSystem follows the device language.
NCLRLanguageMode NCLRLanguageModeValue(void);
void NCLRSetLanguageMode(NCLRLanguageMode mode);
/// Effective language code: "zh-Hans", "en" or "tr".
NSString *NCLRLanguageCode(void);
/// Translates a Chinese source string for the effective language. Unknown
/// strings, and the Chinese language itself, are returned unchanged.
NSString *NCLRL(NSString *source);

NS_ASSUME_NONNULL_END
