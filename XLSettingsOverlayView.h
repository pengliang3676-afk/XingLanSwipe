#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    uint32_t swipeMin;
    uint32_t swipeMax;
    uint32_t backMin;
    uint32_t backMax;
    uint32_t novelMin;
    uint32_t novelMax;
} XLTimingConfig;

typedef void (^XLSettingsSaveBlock)(XLTimingConfig config);
typedef void (^XLSettingsCancelBlock)(void);

@interface XLSettingsOverlayView : UIView

- (instancetype)initWithConfig:(XLTimingConfig)config
                        onSave:(XLSettingsSaveBlock)onSave
                      onCancel:(XLSettingsCancelBlock)onCancel;

- (void)loadConfig:(XLTimingConfig)config;

@end

NS_ASSUME_NONNULL_END
