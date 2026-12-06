#import <UIKit/UIKit.h>
#import <ControlCenterUIKit/CCUIToggleModule.h>
#import "../XingLanSwipeShared.h"

static BOOL XLReadRunningState(void) {
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        CFSTR(XLRunningPreferenceKey), CFSTR(XLPreferenceDomain));
    BOOL running = (value && CFEqual(value, kCFBooleanTrue));
    if (value) CFRelease(value);
    return running;
}

static void XLWriteRunningState(BOOL running) {
    CFPreferencesSetAppValue(CFSTR(XLRunningPreferenceKey),
        running ? kCFBooleanTrue : kCFBooleanFalse,
        CFSTR(XLPreferenceDomain));
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR(XLControlCenterStateNotification),
        NULL, NULL, YES);
}

@interface CCUIToggleModule (XLRefreshState)
- (void)refreshState;
@end

@interface XingLanSwipeModule : CCUIToggleModule
@end

static void XLModuleStateChangedCallback(CFNotificationCenterRef center,
                                         void *observer,
                                         CFStringRef name,
                                         const void *object,
                                         CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    XingLanSwipeModule *module = (__bridge XingLanSwipeModule *)observer;
    if (!module) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([module respondsToSelector:@selector(refreshState)]) {
            [module refreshState];
        }
    });
}

@implementation XingLanSwipeModule

- (instancetype)init {
    self = [super init];
    if (self) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self,
            XLModuleStateChangedCallback,
            CFSTR(XLControlCenterStateNotification),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self,
        CFSTR(XLControlCenterStateNotification),
        NULL);
}

- (UIImage *)iconGlyph {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:25.0 weight:UIImageSymbolWeightBold];
    return [UIImage systemImageNamed:@"hand.point.up.left.fill"
                    withConfiguration:configuration];
}

- (BOOL)isSelected {
    return XLReadRunningState();
}

- (void)setSelected:(BOOL)selected {
    XLWriteRunningState(selected);
}

@end
