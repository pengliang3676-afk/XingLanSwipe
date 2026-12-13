#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <notify.h>
#import <time.h>
#import "XLBackIconDetector.h"
#import "XLHIDSender.h"
#import "XLSettingsOverlayView.h"
#import "XingLanSwipeShared.h"

static const uint32_t XLConflictRetryDelay = 5;
static const uint32_t XLDownSwipeProbabilityPercent = 2;
static const CFTimeInterval XLGestureCooldown = 5.0;
static const double XLBackTapMinimumX = 0.036;
static const double XLBackTapMaximumX = 0.092;
static const double XLBackTapMinimumY = 0.942;
static const double XLBackTapMaximumY = 0.982;
static const double XLBackChevronThreshold = 0.62;
static const NSUInteger XLMaxBackLoopTaps = 20;
static const double XLBackStepMinimumDelay = 1.2;
static const double XLBackStepMaximumDelay = 2.0;
static const double XLPostBackSwipeMinimumDelay = 1.0;
static const double XLPostBackSwipeMaximumDelay = 3.0;

// Floating panel geometry, in points, tuned for the SE2 portrait screen. Four
// stacked rows: video, novel, settings, close.
static const CGFloat XLStatusButtonSize = 54.0;
static const CGFloat XLStatusButtonLeading = 5.0;
static const CGFloat XLStatusButtonCenterOffset = 68.5;
static const CGFloat XLPanelWidth = 108.0;
static const CGFloat XLPanelRowHeight = 44.0;
static const CGFloat XLPanelHeight = 176.0;
static const CGFloat XLPanelCornerRadius = 20.0;
static const CGFloat XLPanelOverlap = 27.0;
static const CGFloat XLPanelRowInset = 2.0;
static const CGFloat XLPanelTitleFontSize = 21.0;

typedef NS_ENUM(NSInteger, XLMode) {
    XLModeSwipe = XLModeSwipeValue,
    XLModePageTurn = XLModePageTurnValue
};

static dispatch_source_t xlTimer;
static dispatch_source_t xlBackTimer;
static dispatch_source_t xlPageTurnTimer;
static XLMode xlMode = XLModeSwipe;
static XLTimingConfig xlTimingConfig = {
    .swipeMin = XLDefaultSwipeMinDelay,
    .swipeMax = XLDefaultSwipeMaxDelay,
    .backMin = XLDefaultBackMinDelay,
    .backMax = XLDefaultBackMaxDelay,
    .novelMin = XLDefaultNovelMinDelay,
    .novelMax = XLDefaultNovelMaxDelay,
};
static XLBackIconDetector *xlBackIconDetector;
static dispatch_queue_t xlImageMatchQueue;
static XLHIDSender *xlSender;
static BOOL xlControlEnabled = NO;
static BOOL xlRunning = NO;
static BOOL xlUserPaused = NO;
static BOOL xlSettingsOpen = NO;
static BOOL xlActionBusy = NO;
static BOOL xlLastSwipeWasDown = NO;
static BOOL xlDeviceLocked = NO;
static int xlLockStateToken = 0;
static NSUInteger xlRunGeneration = 0;
static CFTimeInterval xlLastGestureEndTime = 0.0;
static CFTimeInterval xlNextBackCheckTime = 0.0;
static UIWindow *xlStatusWindow;
static UIView *xlOverlayRootView;
static XLSettingsOverlayView *xlSettingsOverlay;
static UIButton *xlHomeStatusButton;
static UIView *xlActionPanel;
static UIButton *xlModeSwipeButton;
static UIButton *xlModeNovelButton;
static NSLayoutConstraint *xlActionPanelWidthConstraint;
static BOOL xlActionMenuExpanded = NO;

static void XLSetRunning(BOOL running);
static void XLInstallStatusOverlay(BOOL allowScenelessFallback);
static void XLSetActionMenuExpanded(BOOL expanded, BOOL animated);
static void XLHandleStatusButtonTap(void);
static void XLHandleStatusButtonLongPress(UILongPressGestureRecognizer *gesture);
static void XLHandleSettingsButtonTap(void);
static void XLHandleCloseButtonTap(void);
static void XLHandleModeSwipeTap(void);
static void XLHandleModeNovelTap(void);
static void XLHideSettingsOverlay(void);

static BOOL XLShouldBeRunning(void) {
    return xlControlEnabled && !xlUserPaused && !xlDeviceLocked &&
           !xlSettingsOpen && !xlActionMenuExpanded;
}

static CFTimeInterval XLMonotonicNow(void) {
    return (CFTimeInterval)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000000.0;
}

@interface XLStatusOverlayWindow : UIWindow
@end

@implementation XLStatusOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self || hitView == self.rootViewController.view) return nil;
    return hitView;
}
@end

@interface XLStatusOverlayController : UIViewController
@end

@implementation XLStatusOverlayController
- (void)xlStatusTapped {
    XLHandleStatusButtonTap();
}

- (void)xlStatusLongPressed:(UILongPressGestureRecognizer *)gesture {
    XLHandleStatusButtonLongPress(gesture);
}

- (void)xlSettingsTapped {
    XLHandleSettingsButtonTap();
}

- (void)xlCloseTapped {
    XLHandleCloseButtonTap();
}

- (void)xlModeSwipeTapped {
    XLHandleModeSwipeTap();
}

- (void)xlModeNovelTapped {
    XLHandleModeNovelTap();
}
@end

static void XLSetActionMenuExpanded(BOOL expanded, BOOL animated) {
    if (!xlActionPanel || !xlActionPanelWidthConstraint || !xlOverlayRootView) return;
    if (!xlControlEnabled) expanded = NO;

    xlActionMenuExpanded = expanded;
    if (expanded) {
        xlActionPanel.hidden = NO;
        xlActionPanel.userInteractionEnabled = YES;
    }

    xlActionPanelWidthConstraint.constant = expanded ? XLPanelWidth : XLPanelOverlap;
    void (^changes)(void) = ^{
        xlActionPanel.alpha = expanded ? 1.0 : 0.0;
        [xlOverlayRootView layoutIfNeeded];
    };
    void (^completion)(BOOL) = ^(BOOL finished) {
        (void)finished;
        if (!xlActionMenuExpanded) {
            xlActionPanel.hidden = YES;
            xlActionPanel.userInteractionEnabled = NO;
        }
    };

    if (animated) {
        [UIView animateWithDuration:0.18
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:changes
                         completion:completion];
    } else {
        changes();
        completion(YES);
    }
}

static void XLUpdateUI(void) {
    UIButton *status = xlHomeStatusButton;
    if (status) {
        if (!xlControlEnabled) {
            XLSetActionMenuExpanded(NO, NO);
            status.hidden = YES;
            return;
        }
        status.hidden = NO;
        BOOL displayRunning = xlRunning ||
            (xlControlEnabled && !xlUserPaused && !xlDeviceLocked &&
             (xlActionMenuExpanded || xlSettingsOpen));
        NSString *statusText = xlUserPaused ? @"停" : (displayRunning ? @"开" : @"关");
        [status setTitle:statusText forState:UIControlStateNormal];
        if (displayRunning) {
            status.backgroundColor =
                [UIColor colorWithRed:0.90 green:0.12 blue:0.16 alpha:0.90];
        } else if (xlUserPaused) {
            status.backgroundColor =
                [UIColor colorWithRed:0.20 green:0.84 blue:0.38 alpha:0.94];
        } else {
            status.backgroundColor = [UIColor colorWithWhite:0.35 alpha:0.82];
        }

        // Both modes always render in full white; only the highlight block
        // marks which one is active.
        UIColor *modeHighlight = [UIColor colorWithWhite:1.0 alpha:0.22];
        if (xlModeSwipeButton && xlModeNovelButton) {
            BOOL swipeActive = (xlMode == XLModeSwipe);
            [xlModeSwipeButton setTitleColor:UIColor.whiteColor
                                    forState:UIControlStateNormal];
            [xlModeNovelButton setTitleColor:UIColor.whiteColor
                                    forState:UIControlStateNormal];
            xlModeSwipeButton.backgroundColor =
                swipeActive ? modeHighlight : UIColor.clearColor;
            xlModeNovelButton.backgroundColor =
                swipeActive ? UIColor.clearColor : modeHighlight;
        }
    }
}

static void XLShowStatusText(NSString *text, NSTimeInterval duration) {
    UIButton *status = xlHomeStatusButton;
    if (!status || !xlRunning) return;

    status.hidden = NO;
    [status setTitle:text forState:UIControlStateNormal];
    NSUInteger generation = xlRunGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(duration * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (xlRunning && generation == xlRunGeneration) XLUpdateUI();
    });
}

static void XLCancelTimer(void) {
    if (xlTimer) {
        dispatch_source_cancel(xlTimer);
        xlTimer = nil;
    }
}

static void XLCancelBackTimer(void) {
    if (xlBackTimer) {
        dispatch_source_cancel(xlBackTimer);
        xlBackTimer = nil;
    }
    xlNextBackCheckTime = 0.0;
}

static void XLScheduleNext(void);
static void XLScheduleSwipeAfterDelay(uint32_t delay);
static void XLScheduleNextBackSwipe(void);
static void XLScheduleBackSwipeAfterDelay(uint32_t delay);
static void XLPerformBackSwipe(void);
static void XLCancelPageTurnTimer(void);
static void XLSchedulePageTurnAfterDelay(uint32_t delay);
static void XLScheduleNextPageTurn(void);
static void XLPerformPageTurnSwipe(void);

static BOOL XLGestureCooldownIsActive(void) {
    if (xlLastGestureEndTime <= 0.0) return NO;
    return XLMonotonicNow() - xlLastGestureEndTime < XLGestureCooldown;
}

static void XLPerformSwipe(void) {
    XLCancelTimer();
    if (!xlRunning) return;
    CFTimeInterval now = XLMonotonicNow();
    BOOL backCheckDueSoon = xlNextBackCheckTime > 0.0 &&
        xlNextBackCheckTime - now <= XLGestureCooldown;
    if (xlActionBusy || XLGestureCooldownIsActive() || backCheckDueSoon) {
        NSLog(@"[XingLanSwipe] local swipe deferred to avoid action conflict");
        XLScheduleSwipeAfterDelay(XLConflictRetryDelay);
        return;
    }
    xlActionBusy = YES;
    NSUInteger generation = xlRunGeneration;
    BOOL swipeUp = xlLastSwipeWasDown ||
        (arc4random_uniform(100) >= XLDownSwipeProbabilityPercent);
    xlLastSwipeWasDown = !swipeUp;
    if (!xlSender) xlSender = [XLHIDSender new];
    [xlSender performNaturalSwipeUp:swipeUp completion:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != xlRunGeneration) return;
            xlActionBusy = NO;
            xlLastGestureEndTime = XLMonotonicNow();
            NSLog(@"[XingLanSwipe] local %@ swipe %@",
                  swipeUp ? @"up" : @"down", success ? @"success" : @"failed");
            if (xlRunning) XLScheduleNext();
        });
    }];
}

static BOOL XLReadRunningPreference(void) {
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        CFSTR(XLRunningPreferenceKey), CFSTR(XLPreferenceDomain));
    BOOL running = value && CFEqual(value, kCFBooleanTrue);
    if (value) CFRelease(value);
    return running;
}

static void XLWriteRunningPreference(BOOL running) {
    CFPreferencesSetAppValue(CFSTR(XLRunningPreferenceKey),
        running ? kCFBooleanTrue : kCFBooleanFalse,
        CFSTR(XLPreferenceDomain));
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
}

static double XLRandomCoordinate(double minimum, double maximum) {
    double unit = (double)arc4random_uniform(1000001) / 1000000.0;
    return minimum + (maximum - minimum) * unit;
}

static void XLFinishBackLoop(NSUInteger generation,
                             NSString *badgeText,
                             BOOL performedGesture,
                             BOOL rescheduleSwipe) {
    if (generation != xlRunGeneration) return;
    xlActionBusy = NO;
    if (performedGesture) {
        xlLastGestureEndTime = XLMonotonicNow();
    }
    XLShowStatusText(badgeText, 4.0);
    if (xlRunning) {
        if (rescheduleSwipe) XLScheduleNext();
        XLScheduleNextBackSwipe();
    }
}

static void XLRunBackLoopStep(NSUInteger generation, NSUInteger tapsDone) {
    if (!xlRunning || generation != xlRunGeneration) return;
    if (!xlBackIconDetector) xlBackIconDetector = [XLBackIconDetector new];

    __block UIImage *bottomBar = nil;
    __block NSError *captureError = nil;
    @autoreleasepool {
        bottomBar = [xlBackIconDetector captureBottomBarWithError:&captureError];
    }
    if (!bottomBar) {
        NSLog(@"[XingLanSwipe] bottom bar capture failed (step %lu): %@",
              (unsigned long)tapsDone,
              captureError.localizedDescription ?: @"unknown");
        captureError = nil;
        XLFinishBackLoop(generation, @"图×", tapsDone > 0, NO);
        return;
    }

    dispatch_async(xlImageMatchQueue, ^{
        @autoreleasepool {
            UIImage *imageForMatch = bottomBar;
            bottomBar = nil;
            NSError *matchError = nil;
            XLBottomBarAnalysis analysis;
            BOOL ok = [xlBackIconDetector analyzeBottomBar:imageForMatch
                                                    result:&analysis
                                                     error:&matchError];
            imageForMatch = nil;
            NSString *errorText = ok ? nil : (matchError.localizedDescription ?: @"unknown");
            matchError = nil;

            dispatch_async(dispatch_get_main_queue(), ^{
                if (!xlRunning || generation != xlRunGeneration) return;
                if (errorText.length > 0) {
                    NSLog(@"[XingLanSwipe] bottom bar analysis failed: %@", errorText);
                    XLFinishBackLoop(generation, @"图×", tapsDone > 0, NO);
                    return;
                }

                // 1. Target Video Home Page reached!
                if (analysis.isVideoHomePage) {
                    if (tapsDone == 0) {
                        NSLog(@"[XingLanSwipe] already on video home page; no back tap needed");
                        XLFinishBackLoop(generation, @"无", NO, NO);
                        return;
                    }
                    double swipeDelay = XLRandomCoordinate(
                        XLPostBackSwipeMinimumDelay, XLPostBackSwipeMaximumDelay);
                    NSLog(@"[XingLanSwipe] returned to video home after %lu tap(s); up-swiping in %.2fs",
                          (unsigned long)tapsDone, swipeDelay);
                    XLCancelTimer();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                 (int64_t)(swipeDelay * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        if (!xlRunning || generation != xlRunGeneration) return;
                        if (!xlSender) xlSender = [XLHIDSender new];
                        [xlSender performNaturalSwipeUp:YES completion:^(BOOL swipeOK) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (generation != xlRunGeneration) return;
                                xlLastSwipeWasDown = NO;
                                NSLog(@"[XingLanSwipe] post-return up swipe %@",
                                      swipeOK ? @"success" : @"failed");
                                XLFinishBackLoop(generation, @"返✓", YES, YES);
                            });
                        }];
                    });
                    return;
                }

                // 2. Not on Video Home yet: check whether '<' back button is present.
                BOOL foundChevron = analysis.chevronScore >= XLBackChevronThreshold;
                if (!foundChevron) {
                    NSLog(@"[XingLanSwipe] not on video home and no back chevron (taps=%lu score=%.4f)",
                          (unsigned long)tapsDone, analysis.chevronScore);
                    XLFinishBackLoop(generation, tapsDone > 0 ? @"识✓" : @"无",
                                     tapsDone > 0, NO);
                    return;
                }

                if (tapsDone >= XLMaxBackLoopTaps) {
                    NSLog(@"[XingLanSwipe] back loop hit safety limit (%lu taps)",
                          (unsigned long)XLMaxBackLoopTaps);
                    XLFinishBackLoop(generation, @"返×", YES, NO);
                    return;
                }

                double tapX = 0.0;
                double tapY = 0.0;
                if (analysis.chevronPoint.x > 0.0 && analysis.chevronPoint.y > 0.0) {
                    tapX = MIN(MAX(analysis.chevronPoint.x + XLRandomCoordinate(-0.006, 0.006),
                                   XLBackTapMinimumX), XLBackTapMaximumX);
                    tapY = MIN(MAX(analysis.chevronPoint.y + XLRandomCoordinate(-0.005, 0.005),
                                   XLBackTapMinimumY), XLBackTapMaximumY);
                } else {
                    tapX = XLRandomCoordinate(XLBackTapMinimumX, XLBackTapMaximumX);
                    tapY = XLRandomCoordinate(XLBackTapMinimumY, XLBackTapMaximumY);
                }
                if (!xlSender) xlSender = [XLHIDSender new];
                NSLog(@"[XingLanSwipe] back loop tap #%lu at %.4fx%.4f (detected %.4fx%.4f)",
                      (unsigned long)(tapsDone + 1), tapX, tapY,
                      (double)analysis.chevronPoint.x, (double)analysis.chevronPoint.y);

                [xlSender performTapAtNormalizedX:tapX y:tapY
                                       completion:^(BOOL success) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!xlRunning || generation != xlRunGeneration) return;
                        if (!success) {
                            NSLog(@"[XingLanSwipe] back loop tap #%lu failed",
                                  (unsigned long)(tapsDone + 1));
                            XLFinishBackLoop(generation, @"点×", tapsDone > 0, NO);
                            return;
                        }
                        double nextCheckDelay = XLRandomCoordinate(
                            XLBackStepMinimumDelay, XLBackStepMaximumDelay);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                     (int64_t)(nextCheckDelay * NSEC_PER_SEC)),
                                       dispatch_get_main_queue(), ^{
                            XLRunBackLoopStep(generation, tapsDone + 1);
                        });
                    });
                }];
            });
        }
    });
}

static void XLPerformBackSwipe(void) {
    XLCancelBackTimer();
    if (!xlRunning) return;
    if (xlActionBusy || XLGestureCooldownIsActive()) {
        NSLog(@"[XingLanSwipe] back check deferred to avoid action conflict");
        XLScheduleBackSwipeAfterDelay(XLConflictRetryDelay);
        return;
    }
    xlActionBusy = YES;
    NSUInteger generation = xlRunGeneration;
    XLRunBackLoopStep(generation, 0);
}

static void XLScheduleSwipeAfterDelay(uint32_t delay) {
    XLCancelTimer();
    if (!xlRunning) return;
    NSLog(@"[XingLanSwipe] next local swipe in %u seconds", delay);
    xlTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_main_queue());
    dispatch_source_set_timer(xlTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(xlTimer, ^{ XLPerformSwipe(); });
    dispatch_resume(xlTimer);
}

static void XLScheduleNext(void) {
    uint32_t minDelay = xlTimingConfig.swipeMin;
    uint32_t maxDelay = xlTimingConfig.swipeMax;
    if (minDelay > maxDelay) {
        uint32_t tmp = minDelay;
        minDelay = maxDelay;
        maxDelay = tmp;
    }
    uint32_t delay = minDelay + arc4random_uniform(maxDelay - minDelay + 1);
    XLScheduleSwipeAfterDelay(delay);
}

static void XLScheduleBackSwipeAfterDelay(uint32_t delay) {
    XLCancelBackTimer();
    if (!xlRunning) return;
    xlNextBackCheckTime = XLMonotonicNow() + delay;
    NSLog(@"[XingLanSwipe] next system back check in %u seconds", delay);
    xlBackTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_main_queue());
    dispatch_source_set_timer(xlBackTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(xlBackTimer, ^{ XLPerformBackSwipe(); });
    dispatch_resume(xlBackTimer);
}

static void XLScheduleNextBackSwipe(void) {
    uint32_t minDelay = xlTimingConfig.backMin;
    uint32_t maxDelay = xlTimingConfig.backMax;
    if (minDelay > maxDelay) {
        uint32_t tmp = minDelay;
        minDelay = maxDelay;
        maxDelay = tmp;
    }
    uint32_t delay = minDelay + arc4random_uniform(maxDelay - minDelay + 1);
    XLScheduleBackSwipeAfterDelay(delay);
}

static void XLCancelPageTurnTimer(void) {
    if (xlPageTurnTimer) {
        dispatch_source_cancel(xlPageTurnTimer);
        xlPageTurnTimer = nil;
    }
}

static void XLSchedulePageTurnAfterDelay(uint32_t delay) {
    XLCancelPageTurnTimer();
    if (!xlRunning || xlMode != XLModePageTurn) return;
    NSLog(@"[XingLanSwipe] next page turn in %u seconds", delay);
    xlPageTurnTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_main_queue());
    dispatch_source_set_timer(xlPageTurnTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_SEC),
        DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(xlPageTurnTimer, ^{ XLPerformPageTurnSwipe(); });
    dispatch_resume(xlPageTurnTimer);
}

static void XLScheduleNextPageTurn(void) {
    uint32_t minDelay = xlTimingConfig.novelMin;
    uint32_t maxDelay = xlTimingConfig.novelMax;
    if (minDelay > maxDelay) {
        uint32_t tmp = minDelay;
        minDelay = maxDelay;
        maxDelay = tmp;
    }
    uint32_t delay = minDelay + arc4random_uniform(maxDelay - minDelay + 1);
    XLSchedulePageTurnAfterDelay(delay);
}

static void XLPerformPageTurnSwipe(void) {
    XLCancelPageTurnTimer();
    if (!xlRunning || xlMode != XLModePageTurn) return;
    if (xlActionBusy || XLGestureCooldownIsActive()) {
        NSLog(@"[XingLanSwipe] page turn deferred to avoid action conflict");
        XLSchedulePageTurnAfterDelay(XLConflictRetryDelay);
        return;
    }
    xlActionBusy = YES;
    NSUInteger generation = xlRunGeneration;

    if (!xlSender) xlSender = [XLHIDSender new];
    NSLog(@"[XingLanSwipe] page turn swipe");
    [xlSender performNaturalBackwardSwipeWithCompletion:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != xlRunGeneration) return;
            xlActionBusy = NO;
            if (success) {
                xlLastGestureEndTime = XLMonotonicNow();
            } else {
                // Keep the status fixed on "开" for successful swipes; only a
                // failure is surfaced so a broken HID path stays visible.
                XLShowStatusText(@"滑×", 2.0);
            }
            NSLog(@"[XingLanSwipe] page turn %@", success ? @"success" : @"failed");
            if (xlRunning) XLScheduleNextPageTurn();
        });
    }];
}

static XLMode XLReadModePreference(void) {
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        CFSTR(XLModePreferenceKey), CFSTR(XLPreferenceDomain));
    XLMode mode = XLModeSwipe;
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            CFIndex number = 0;
            if (CFNumberGetValue((CFNumberRef)value, kCFNumberCFIndexType, &number) &&
                number == XLModePageTurn) {
                mode = XLModePageTurn;
            }
        }
        CFRelease(value);
    }
    return mode;
}

static void XLWriteModePreference(XLMode mode) {
    CFIndex number = (CFIndex)mode;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault,
                                       kCFNumberCFIndexType, &number);
    CFPreferencesSetAppValue(CFSTR(XLModePreferenceKey), value,
                             CFSTR(XLPreferenceDomain));
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    if (value) CFRelease(value);
}

static uint32_t XLReadUInt32Preference(CFStringRef key, uint32_t defaultValue) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, CFSTR(XLPreferenceDomain));
    uint32_t result = defaultValue;
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            CFIndex number = 0;
            if (CFNumberGetValue((CFNumberRef)value, kCFNumberCFIndexType, &number) &&
                number >= (CFIndex)XLMinAllowedDelay &&
                number <= (CFIndex)XLMaxAllowedDelay) {
                result = (uint32_t)number;
            }
        }
        CFRelease(value);
    }
    return result;
}

static void XLWriteUInt32Preference(CFStringRef key, uint32_t numberValue) {
    CFIndex number = (CFIndex)numberValue;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault,
                                       kCFNumberCFIndexType, &number);
    CFPreferencesSetAppValue(key, value, CFSTR(XLPreferenceDomain));
    if (value) CFRelease(value);
}

static void XLNormalizeTimingPair(uint32_t *minDelay, uint32_t *maxDelay) {
    if (*minDelay < XLMinAllowedDelay) *minDelay = XLMinAllowedDelay;
    if (*maxDelay < XLMinAllowedDelay) *maxDelay = XLMinAllowedDelay;
    if (*minDelay > XLMaxAllowedDelay) *minDelay = XLMaxAllowedDelay;
    if (*maxDelay > XLMaxAllowedDelay) *maxDelay = XLMaxAllowedDelay;
    if (*minDelay > *maxDelay) {
        uint32_t tmp = *minDelay;
        *minDelay = *maxDelay;
        *maxDelay = tmp;
    }
}

static XLTimingConfig XLReadTimingPreferences(void) {
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
    XLTimingConfig config = {
        .swipeMin = XLReadUInt32Preference(CFSTR(XLSwipeMinDelayPreferenceKey), XLDefaultSwipeMinDelay),
        .swipeMax = XLReadUInt32Preference(CFSTR(XLSwipeMaxDelayPreferenceKey), XLDefaultSwipeMaxDelay),
        .backMin = XLReadUInt32Preference(CFSTR(XLBackMinDelayPreferenceKey), XLDefaultBackMinDelay),
        .backMax = XLReadUInt32Preference(CFSTR(XLBackMaxDelayPreferenceKey), XLDefaultBackMaxDelay),
        .novelMin = XLReadUInt32Preference(CFSTR(XLNovelMinDelayPreferenceKey), XLDefaultNovelMinDelay),
        .novelMax = XLReadUInt32Preference(CFSTR(XLNovelMaxDelayPreferenceKey), XLDefaultNovelMaxDelay),
    };
    XLNormalizeTimingPair(&config.swipeMin, &config.swipeMax);
    XLNormalizeTimingPair(&config.backMin, &config.backMax);
    XLNormalizeTimingPair(&config.novelMin, &config.novelMax);
    return config;
}

static void XLWriteTimingPreferences(XLTimingConfig config) {
    XLNormalizeTimingPair(&config.swipeMin, &config.swipeMax);
    XLNormalizeTimingPair(&config.backMin, &config.backMax);
    XLNormalizeTimingPair(&config.novelMin, &config.novelMax);
    XLWriteUInt32Preference(CFSTR(XLSwipeMinDelayPreferenceKey), config.swipeMin);
    XLWriteUInt32Preference(CFSTR(XLSwipeMaxDelayPreferenceKey), config.swipeMax);
    XLWriteUInt32Preference(CFSTR(XLBackMinDelayPreferenceKey), config.backMin);
    XLWriteUInt32Preference(CFSTR(XLBackMaxDelayPreferenceKey), config.backMax);
    XLWriteUInt32Preference(CFSTR(XLNovelMinDelayPreferenceKey), config.novelMin);
    XLWriteUInt32Preference(CFSTR(XLNovelMaxDelayPreferenceKey), config.novelMax);
    CFPreferencesAppSynchronize(CFSTR(XLPreferenceDomain));
}

static void XLSetMode(XLMode mode) {
    if (!xlControlEnabled) return;
    if (xlMode == mode) {
        XLUpdateUI();
        return;
    }
    xlMode = mode;
    XLWriteModePreference(mode);
    NSLog(@"[XingLanSwipe] mode set to %@",
          mode == XLModePageTurn ? @"page-turn" : @"swipe");
    // Up-swipe and page turn never run together: drop the old mode's timers and
    // reschedule from scratch for the new one.
    if (xlRunning) {
        XLSetRunning(NO);
        XLSetRunning(YES);
    }
    XLUpdateUI();
}

static void XLSetRunning(BOOL running) {
    if (xlRunning == running) {
        XLUpdateUI();
        return;
    }

    xlRunning = running;
    xlRunGeneration++;
    if (xlRunning) {
        if (xlMode == XLModePageTurn) {
            XLScheduleNextPageTurn();
        } else {
            XLScheduleNext();
            XLScheduleNextBackSwipe();
        }
        NSLog(@"[XingLanSwipe] started in %@ mode",
              xlMode == XLModePageTurn ? @"page-turn" : @"swipe");
    } else {
        XLCancelTimer();
        XLCancelBackTimer();
        XLCancelPageTurnTimer();
        xlActionBusy = NO;
        xlLastSwipeWasDown = NO;
        xlLastGestureEndTime = 0.0;
        NSLog(@"[XingLanSwipe] stopped");
    }
    XLUpdateUI();
}

static void XLHandleStatusButtonTap(void) {
    if (!xlControlEnabled) return;
    if (xlActionMenuExpanded) {
        XLSetActionMenuExpanded(NO, YES);
        XLSetRunning(XLShouldBeRunning());
        return;
    }
    xlUserPaused = !xlUserPaused;
    XLSetRunning(XLShouldBeRunning());
}

static void XLHandleStatusButtonLongPress(UILongPressGestureRecognizer *gesture) {
    if (!xlControlEnabled || gesture.state != UIGestureRecognizerStateBegan) return;
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    XLSetActionMenuExpanded(!xlActionMenuExpanded, YES);
    XLSetRunning(XLShouldBeRunning());
}

static void XLHideSettingsOverlay(void) {
    if (xlSettingsOverlay) {
        xlSettingsOverlay.hidden = YES;
        xlSettingsOverlay.userInteractionEnabled = NO;
    }
    if (xlSettingsOpen) {
        xlSettingsOpen = NO;
        XLSetRunning(XLShouldBeRunning());
    }
}

static void XLHandleSettingsButtonTap(void) {
    if (!xlControlEnabled || !xlOverlayRootView) return;
    XLSetActionMenuExpanded(NO, YES);
    xlSettingsOpen = YES;
    XLSetRunning(NO);

    if (!xlSettingsOverlay) {
        xlSettingsOverlay = [[XLSettingsOverlayView alloc]
            initWithConfig:xlTimingConfig
                    onSave:^(XLTimingConfig config) {
                        xlTimingConfig = config;
                        XLWriteTimingPreferences(config);
                        NSLog(@"[XingLanSwipe] timing updated swipe=%u-%u back=%u-%u novel=%u-%u",
                              config.swipeMin, config.swipeMax,
                              config.backMin, config.backMax,
                              config.novelMin, config.novelMax);
                        XLHideSettingsOverlay();
                    }
                  onCancel:^{
                      XLHideSettingsOverlay();
                  }];
        [xlOverlayRootView addSubview:xlSettingsOverlay];
        [NSLayoutConstraint activateConstraints:@[
            [xlSettingsOverlay.leadingAnchor constraintEqualToAnchor:xlOverlayRootView.leadingAnchor],
            [xlSettingsOverlay.trailingAnchor constraintEqualToAnchor:xlOverlayRootView.trailingAnchor],
            [xlSettingsOverlay.topAnchor constraintEqualToAnchor:xlOverlayRootView.topAnchor],
            [xlSettingsOverlay.bottomAnchor constraintEqualToAnchor:xlOverlayRootView.bottomAnchor],
        ]];
    } else {
        [xlSettingsOverlay loadConfig:xlTimingConfig];
    }

    [xlOverlayRootView bringSubviewToFront:xlSettingsOverlay];
    xlSettingsOverlay.hidden = NO;
    xlSettingsOverlay.userInteractionEnabled = YES;
}

static void XLHandleCloseButtonTap(void) {
    if (!xlControlEnabled) return;
    xlUserPaused = NO;
    xlControlEnabled = NO;
    XLHideSettingsOverlay();
    XLWriteRunningPreference(NO);
    XLSetRunning(NO);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR(XLControlCenterStateNotification),
        NULL, NULL, YES);
}

static void XLHandleModeSwipeTap(void) {
    XLSetMode(XLModeSwipe);
    XLSetActionMenuExpanded(NO, YES);
    XLSetRunning(XLShouldBeRunning());
}

static void XLHandleModeNovelTap(void) {
    XLSetMode(XLModePageTurn);
    XLSetActionMenuExpanded(NO, YES);
    XLSetRunning(XLShouldBeRunning());
}

static UIWindowScene *XLFindActiveWindowScene(void) {
    if (@available(iOS 13.0, *)) {
        UIApplication *application = UIApplication.sharedApplication;
        if (!application) return nil;
        UIWindowScene *fallbackScene = nil;
        for (UIScene *scene in application.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState == UISceneActivationStateForegroundActive) {
                return windowScene;
            }
            if (!fallbackScene &&
                windowScene.activationState != UISceneActivationStateUnattached) {
                fallbackScene = windowScene;
            }
        }
        return fallbackScene;
    }
    return nil;
}

static void XLInstallStatusOverlay(BOOL allowScenelessFallback) {
    UIWindowScene *activeScene = XLFindActiveWindowScene();
    if (xlStatusWindow) {
        if (@available(iOS 13.0, *)) {
            if (!xlStatusWindow.windowScene && activeScene) {
                xlStatusWindow.windowScene = activeScene;
                xlStatusWindow.frame = activeScene.coordinateSpace.bounds;
                xlStatusWindow.hidden = NO;
            }
        }
        XLUpdateUI();
        return;
    }

    if (!activeScene && !allowScenelessFallback) {
        return;
    }

    CGRect bounds = activeScene ? activeScene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    XLStatusOverlayWindow *window;
    if (@available(iOS 13.0, *)) {
        if (activeScene) {
            window = [[XLStatusOverlayWindow alloc] initWithWindowScene:activeScene];
            window.frame = bounds;
        } else {
            window = [[XLStatusOverlayWindow alloc] initWithFrame:bounds];
        }
    } else {
        window = [[XLStatusOverlayWindow alloc] initWithFrame:bounds];
    }
    window.windowLevel = UIWindowLevelAlert + 1000.0;
    window.backgroundColor = UIColor.clearColor;
    window.userInteractionEnabled = YES;

    XLStatusOverlayController *controller = [XLStatusOverlayController new];
    controller.view.backgroundColor = UIColor.clearColor;
    controller.view.userInteractionEnabled = YES;
    window.rootViewController = controller;

    UIView *actionPanel = [UIView new];
    actionPanel.translatesAutoresizingMaskIntoConstraints = NO;
    actionPanel.backgroundColor = [UIColor colorWithWhite:0.24 alpha:0.91];
    actionPanel.layer.cornerRadius = XLPanelCornerRadius;
    actionPanel.layer.shadowColor = UIColor.blackColor.CGColor;
    actionPanel.layer.shadowOpacity = 0.28;
    actionPanel.layer.shadowRadius = 4.0;
    actionPanel.layer.shadowOffset = CGSizeZero;
    actionPanel.clipsToBounds = YES;
    actionPanel.hidden = YES;
    actionPanel.alpha = 0.0;
    actionPanel.userInteractionEnabled = NO;

    UIColor *dividerColor = [UIColor colorWithWhite:1.0 alpha:0.22];

    // Four stacked rows, top to bottom: video, novel, settings, close.
    // The two mode rows share one highlight block so the active mode stands
    // out, while the two action rows carry no highlight at all.
    UIButton *modeSwipeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    modeSwipeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [modeSwipeButton setTitle:@"视频" forState:UIControlStateNormal];
    [modeSwipeButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    modeSwipeButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [modeSwipeButton addTarget:controller
                        action:@selector(xlModeSwipeTapped)
              forControlEvents:UIControlEventTouchUpInside];
    modeSwipeButton.layer.cornerRadius = 10.0;
    modeSwipeButton.clipsToBounds = YES;

    UIButton *modeNovelButton = [UIButton buttonWithType:UIButtonTypeCustom];
    modeNovelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [modeNovelButton setTitle:@"小说" forState:UIControlStateNormal];
    [modeNovelButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    modeNovelButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [modeNovelButton addTarget:controller
                        action:@selector(xlModeNovelTapped)
              forControlEvents:UIControlEventTouchUpInside];
    modeNovelButton.layer.cornerRadius = 10.0;
    modeNovelButton.clipsToBounds = YES;

    UIButton *settingsButton = [UIButton buttonWithType:UIButtonTypeCustom];
    settingsButton.translatesAutoresizingMaskIntoConstraints = NO;
    [settingsButton setTitle:@"设置" forState:UIControlStateNormal];
    [settingsButton setTitleColor:UIColor.whiteColor
                         forState:UIControlStateNormal];
    settingsButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [settingsButton addTarget:controller
                       action:@selector(xlSettingsTapped)
             forControlEvents:UIControlEventTouchUpInside];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton setTitle:@"关闭" forState:UIControlStateNormal];
    [closeButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [closeButton addTarget:controller
                    action:@selector(xlCloseTapped)
          forControlEvents:UIControlEventTouchUpInside];

    // Thin separators between rows. The one between the mode rows and the
    // action rows is heavier so the two groups read as different kinds of
    // control. All three straddle a row boundary rather than consuming space.
    UIView *dividerModeNovel = [UIView new];
    dividerModeNovel.translatesAutoresizingMaskIntoConstraints = NO;
    dividerModeNovel.backgroundColor = dividerColor;
    UIView *dividerGroup = [UIView new];
    dividerGroup.translatesAutoresizingMaskIntoConstraints = NO;
    dividerGroup.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
    UIView *dividerSettingsClose = [UIView new];
    dividerSettingsClose.translatesAutoresizingMaskIntoConstraints = NO;
    dividerSettingsClose.backgroundColor = dividerColor;

    [actionPanel addSubview:modeSwipeButton];
    [actionPanel addSubview:modeNovelButton];
    [actionPanel addSubview:settingsButton];
    [actionPanel addSubview:closeButton];
    [actionPanel addSubview:dividerModeNovel];
    [actionPanel addSubview:dividerGroup];
    [actionPanel addSubview:dividerSettingsClose];
    [controller.view addSubview:actionPanel];

    UIButton *status = [UIButton buttonWithType:UIButtonTypeCustom];
    status.translatesAutoresizingMaskIntoConstraints = NO;
    status.userInteractionEnabled = YES;
    status.titleLabel.font = [UIFont boldSystemFontOfSize:22.0];
    status.titleLabel.adjustsFontSizeToFitWidth = YES;
    status.titleLabel.minimumScaleFactor = 0.72;
    [status setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    status.backgroundColor = [UIColor colorWithWhite:0.35 alpha:0.82];
    status.layer.cornerRadius = XLStatusButtonSize / 2.0;
    status.layer.borderWidth = 1.5;
    status.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.80].CGColor;
    status.layer.shadowColor = UIColor.blackColor.CGColor;
    status.layer.shadowOpacity = 0.35;
    status.layer.shadowRadius = 4.0;
    status.layer.shadowOffset = CGSizeZero;
    status.clipsToBounds = YES;
    [status addTarget:controller
               action:@selector(xlStatusTapped)
     forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:controller
                                                      action:@selector(xlStatusLongPressed:)];
    longPress.minimumPressDuration = 0.35;
    longPress.cancelsTouchesInView = YES;
    [status addGestureRecognizer:longPress];
    [controller.view addSubview:status];

    UILayoutGuide *safeArea = controller.view.safeAreaLayoutGuide;
    NSLayoutConstraint *panelWidth =
        [actionPanel.widthAnchor constraintEqualToConstant:XLPanelOverlap];
    CGFloat rowWidth = XLPanelWidth - XLPanelOverlap;
    CGFloat cellWidth = rowWidth - 2.0 * XLPanelRowInset;
    CGFloat cellLeading = XLPanelOverlap + XLPanelRowInset;
    [NSLayoutConstraint activateConstraints:@[
        [status.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor
                                             constant:XLStatusButtonLeading],
        [status.centerYAnchor constraintEqualToAnchor:safeArea.centerYAnchor
                                             constant:XLStatusButtonCenterOffset],
        [status.widthAnchor constraintEqualToConstant:XLStatusButtonSize],
        [status.heightAnchor constraintEqualToConstant:XLStatusButtonSize],
        [actionPanel.leadingAnchor constraintEqualToAnchor:status.centerXAnchor],
        [actionPanel.centerYAnchor constraintEqualToAnchor:status.centerYAnchor],
        panelWidth,
        [actionPanel.heightAnchor constraintEqualToConstant:XLPanelHeight],

        // Rows sit at fixed offsets so the four rows plus the separators, which
        // straddle the boundaries, total exactly XLPanelHeight.
        [modeSwipeButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                      constant:cellLeading],
        [modeSwipeButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor],
        [modeSwipeButton.widthAnchor constraintEqualToConstant:cellWidth],
        [modeSwipeButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [modeNovelButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                      constant:cellLeading],
        [modeNovelButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                  constant:XLPanelRowHeight],
        [modeNovelButton.widthAnchor constraintEqualToConstant:cellWidth],
        [modeNovelButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [settingsButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                     constant:cellLeading],
        [settingsButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                 constant:2.0 * XLPanelRowHeight],
        [settingsButton.widthAnchor constraintEqualToConstant:cellWidth],
        [settingsButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [closeButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                  constant:cellLeading],
        [closeButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                              constant:3.0 * XLPanelRowHeight],
        [closeButton.widthAnchor constraintEqualToConstant:cellWidth],
        [closeButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [dividerModeNovel.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                       constant:XLPanelOverlap],
        [dividerModeNovel.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                   constant:XLPanelRowHeight - 0.5],
        [dividerModeNovel.widthAnchor constraintEqualToConstant:rowWidth],
        [dividerModeNovel.heightAnchor constraintEqualToConstant:1.0],

        [dividerGroup.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                   constant:XLPanelOverlap],
        [dividerGroup.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                               constant:2.0 * XLPanelRowHeight - 0.5],
        [dividerGroup.widthAnchor constraintEqualToConstant:rowWidth],
        [dividerGroup.heightAnchor constraintEqualToConstant:1.0],

        [dividerSettingsClose.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                            constant:XLPanelOverlap],
        [dividerSettingsClose.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                        constant:3.0 * XLPanelRowHeight - 0.5],
        [dividerSettingsClose.widthAnchor constraintEqualToConstant:rowWidth],
        [dividerSettingsClose.heightAnchor constraintEqualToConstant:1.0],
    ]];
    xlStatusWindow = window;
    xlOverlayRootView = controller.view;
    xlHomeStatusButton = status;
    xlActionPanel = actionPanel;
    xlModeSwipeButton = modeSwipeButton;
    xlModeNovelButton = modeNovelButton;
    xlActionPanelWidthConstraint = panelWidth;
    window.hidden = NO;
    XLUpdateUI();
}

static void XLRegisterLockStateObserver(void) {
    int status = notify_register_dispatch(
        "com.apple.springboard.lockstate",
        &xlLockStateToken,
        dispatch_get_main_queue(),
        ^(int token) {
            uint64_t state = 0;
            if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
            xlDeviceLocked = state != 0;
            XLSetRunning(XLShouldBeRunning());
        });
    if (status != NOTIFY_STATUS_OK) {
        xlLockStateToken = 0;
        xlDeviceLocked = NO;
        NSLog(@"[XingLanSwipe] lock-state observer unavailable: %d", status);
        return;
    }

    uint64_t initialState = 0;
    if (notify_get_state(xlLockStateToken, &initialState) == NOTIFY_STATUS_OK) {
        xlDeviceLocked = initialState != 0;
    }
}

static void XLControlCenterStateCallback(CFNotificationCenterRef center, void *observer,
                                         CFStringRef name, const void *object,
                                         CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    BOOL requestedRunning = XLReadRunningPreference();
    dispatch_async(dispatch_get_main_queue(), ^{
        xlUserPaused = NO;
        xlControlEnabled = requestedRunning;
        if (!requestedRunning) XLHideSettingsOverlay();
        XLInstallStatusOverlay(YES);
        XLSetRunning(XLShouldBeRunning());
    });
}

__attribute__((constructor))
static void XingLanSwipeInit(void) {
    @autoreleasepool {
        NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier;
        if ([bundleIdentifier isEqualToString:@"com.apple.springboard"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                xlSender = [XLHIDSender new];
                xlBackIconDetector = [XLBackIconDetector new];
                xlImageMatchQueue = dispatch_queue_create(
                    "com.jibeib.xinglanswipe.cropped-image-match",
                    DISPATCH_QUEUE_SERIAL);
                xlControlEnabled = XLReadRunningPreference();
                xlMode = XLReadModePreference();
                xlTimingConfig = XLReadTimingPreferences();
                XLRegisterLockStateObserver();
                XLInstallStatusOverlay(NO);
                NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
                [center addObserverForName:UIApplicationDidFinishLaunchingNotification
                                    object:nil
                                     queue:NSOperationQueue.mainQueue
                                usingBlock:^(__unused NSNotification *note) {
                    XLInstallStatusOverlay(YES);
                }];
                if (@available(iOS 13.0, *)) {
                    [center addObserverForName:UISceneDidActivateNotification
                                        object:nil
                                         queue:NSOperationQueue.mainQueue
                                    usingBlock:^(__unused NSNotification *note) {
                        XLInstallStatusOverlay(NO);
                    }];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(2.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    XLInstallStatusOverlay(YES);
                });
                XLSetRunning(XLShouldBeRunning());
                CFNotificationCenterAddObserver(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    NULL, XLControlCenterStateCallback,
                    CFSTR(XLControlCenterStateNotification),
                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
                NSLog(@"[XingLanSwipe] loaded; add the module in Control Center settings");
            });
        }
    }
}
