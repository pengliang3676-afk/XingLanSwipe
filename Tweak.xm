#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <notify.h>
#import <time.h>
#import "XLBackAXDetector.h"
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

// Floating panel geometry, in points, tuned for the SE2 portrait screen. Five
// stacked rows: video, novel, pause, settings, close.
static const CGFloat XLStatusButtonSize = 54.0;
static const CGFloat XLStatusButtonLeading = 5.0;
static const CGFloat XLStatusButtonCenterOffset = 54.0;
static const CGFloat XLPanelWidth = 92.0;
static const CGFloat XLPanelRowHeight = 38.0;
static const CGFloat XLPanelHeight = 190.0;
static const CGFloat XLPanelCornerRadius = 20.0;
static const CGFloat XLPanelOverlap = 27.0;
static const CGFloat XLPanelRowInset = 3.0;
static const CGFloat XLPanelTitleFontSize = 16.0;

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
static XLBackAXDetector *xlBackAXDetector;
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
static UIButton *xlPauseButton;
static UIButton *xlModeSwipeButton;
static UIButton *xlModeNovelButton;
static NSLayoutConstraint *xlActionPanelWidthConstraint;
static BOOL xlActionMenuExpanded = NO;

static void XLSetRunning(BOOL running);
static void XLInstallStatusOverlay(BOOL allowScenelessFallback);
static void XLSetActionMenuExpanded(BOOL expanded, BOOL animated);
static void XLHandleStatusButtonTap(void);
static void XLHandleSettingsButtonTap(void);
static void XLHandlePauseButtonTap(void);
static void XLHandleCloseButtonTap(void);
static void XLHandleModeSwipeTap(void);
static void XLHandleModeNovelTap(void);
static void XLHideSettingsOverlay(void);

static BOOL XLShouldBeRunning(void) {
    return xlControlEnabled && !xlUserPaused && !xlDeviceLocked && !xlSettingsOpen;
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

- (void)xlSettingsTapped {
    XLHandleSettingsButtonTap();
}

- (void)xlPauseTapped {
    XLHandlePauseButtonTap();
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
        NSString *statusText = xlUserPaused ? @"停" : (xlRunning ? @"开" : @"关");
        [status setTitle:statusText forState:UIControlStateNormal];
        if (xlRunning) {
            status.backgroundColor =
                [UIColor colorWithRed:0.90 green:0.12 blue:0.16 alpha:0.90];
        } else if (xlUserPaused) {
            status.backgroundColor =
                [UIColor colorWithRed:0.20 green:0.84 blue:0.38 alpha:0.94];
        } else {
            status.backgroundColor = [UIColor colorWithWhite:0.35 alpha:0.82];
        }
        [xlPauseButton setTitle:(xlUserPaused ? @"继续" : @"暂停")
                       forState:UIControlStateNormal];
        [xlPauseButton setTitleColor:(xlUserPaused
            ? [UIColor colorWithRed:0.20 green:0.84 blue:0.38 alpha:1.0]
            : [UIColor colorWithRed:1.0 green:0.70 blue:0.72 alpha:1.0])
                       forState:UIControlStateNormal];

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

typedef NS_ENUM(NSInteger, XLBackDetectSource) {
    XLBackDetectSourceNone = 0,
    XLBackDetectSourceAX = 1,
    XLBackDetectSourceImage = 2,
    XLBackDetectSourceError = 3,
};

typedef void (^XLBackDetectCompletion)(XLBackDetectSource source,
                                       CGPoint detectedPoint,
                                       NSString *errorText);

static CGPoint XLComputeBackTapPoint(CGPoint detectedPoint, BOOL tightenToCenter) {
    double jitterX = tightenToCenter ? 0.002 : 0.005;
    double jitterY = tightenToCenter ? 0.002 : 0.004;
    if (detectedPoint.x > 0.0 && detectedPoint.y > 0.0) {
        double x = MIN(MAX(detectedPoint.x + XLRandomCoordinate(-jitterX, jitterX),
                           0.020), 0.140);
        double y = MIN(MAX(detectedPoint.y + XLRandomCoordinate(-jitterY, jitterY),
                           0.920), 0.990);
        return CGPointMake(x, y);
    }
    return CGPointMake(XLRandomCoordinate(XLBackTapMinimumX, XLBackTapMaximumX),
                       XLRandomCoordinate(XLBackTapMinimumY, XLBackTapMaximumY));
}

static void XLFinishBackAction(NSUInteger generation,
                               NSString *badgeText,
                               BOOL tappedSuccessfully) {
    if (generation != xlRunGeneration) return;
    xlActionBusy = NO;
    if (tappedSuccessfully) {
        xlLastGestureEndTime = XLMonotonicNow();
    }
    XLShowStatusText(badgeText, 4.0);
    if (xlRunning) XLScheduleNextBackSwipe();
}

static void XLDetectBackByImage(NSUInteger generation,
                                XLBackDetectCompletion completion) {
    if (!xlBackIconDetector) xlBackIconDetector = [XLBackIconDetector new];
    __block UIImage *backRegion = nil;
    __block NSError *captureError = nil;
    @autoreleasepool {
        backRegion = [xlBackIconDetector captureBackRegionWithError:&captureError];
    }
    if (!backRegion) {
        NSString *err = captureError.localizedDescription ?: @"unknown";
        captureError = nil;
        NSLog(@"[XingLanSwipe] cropped back capture failed: %@", err);
        if (completion) completion(XLBackDetectSourceError, CGPointZero, err);
        return;
    }

    dispatch_async(xlImageMatchQueue, ^{
        @autoreleasepool {
            UIImage *imageForMatch = backRegion;
            backRegion = nil;
            NSError *matchError = nil;
            CGPoint detectedPoint = CGPointZero;
            double score = [xlBackIconDetector matchScoreForBackRegion:imageForMatch
                                                       normalizedPoint:&detectedPoint
                                                                 error:&matchError];
            imageForMatch = nil;
            BOOL found = !matchError && score >= XLBackChevronThreshold;
            NSString *errorText = matchError.localizedDescription;
            matchError = nil;

            dispatch_async(dispatch_get_main_queue(), ^{
                if (!xlRunning || generation != xlRunGeneration) return;
                if (errorText.length > 0) {
                    NSLog(@"[XingLanSwipe] cropped back match failed: %@", errorText);
                    if (completion) completion(XLBackDetectSourceError, CGPointZero, errorText);
                    return;
                }
                NSLog(@"[XingLanSwipe] cropped back detection %@ score=%.4f",
                      found ? @"present" : @"absent", score);
                if (found) {
                    if (completion) completion(XLBackDetectSourceImage, detectedPoint, nil);
                } else {
                    if (completion) completion(XLBackDetectSourceNone, CGPointZero, nil);
                }
            });
        }
    });
}

static void XLDetectBackButton(NSUInteger generation,
                               XLBackDetectCompletion completion) {
    if (!xlBackAXDetector) xlBackAXDetector = [XLBackAXDetector new];
    CGSize screenSize = UIScreen.mainScreen.bounds.size;
    CGFloat screenScale = UIScreen.mainScreen.scale;

    dispatch_async(xlImageMatchQueue, ^{
        @autoreleasepool {
            CGPoint axPoint = CGPointZero;
            XLBackAXResult axResult = [xlBackAXDetector
                detectBackButtonWithScreenSize:screenSize
                                   screenScale:screenScale
                               normalizedPoint:&axPoint];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!xlRunning || generation != xlRunGeneration) return;
                if (axResult == XLBackAXResultFound) {
                    NSLog(@"[XingLanSwipe] AX back button found at %.4fx%.4f",
                          (double)axPoint.x, (double)axPoint.y);
                    if (completion) completion(XLBackDetectSourceAX, axPoint, nil);
                    return;
                }
                if (axResult == XLBackAXResultExplicitlyAbsent) {
                    NSLog(@"[XingLanSwipe] AX confirmed main tab (no back button)");
                    if (completion) completion(XLBackDetectSourceNone, CGPointZero, nil);
                    return;
                }
                XLDetectBackByImage(generation, completion);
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

    XLDetectBackButton(generation, ^(XLBackDetectSource source,
                                     CGPoint detectedPoint,
                                     NSString *errorText) {
        (void)errorText;
        if (!xlRunning || generation != xlRunGeneration) return;
        if (source == XLBackDetectSourceError) {
            XLFinishBackAction(generation, @"图×", NO);
            return;
        }
        if (source == XLBackDetectSourceNone) {
            XLFinishBackAction(generation, @"无", NO);
            return;
        }

        CGPoint tapPoint = XLComputeBackTapPoint(detectedPoint, NO);
        if (!xlSender) xlSender = [XLHIDSender new];
        NSLog(@"[XingLanSwipe] back confirmed (%@); HID tap at %.4fx%.4f (detected %.4fx%.4f)",
              source == XLBackDetectSourceAX ? @"AX" : @"image",
              (double)tapPoint.x, (double)tapPoint.y,
              (double)detectedPoint.x, (double)detectedPoint.y);

        [xlSender performTapAtNormalizedX:tapPoint.x y:tapPoint.y
                               completion:^(BOOL success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!xlRunning || generation != xlRunGeneration) return;
                if (!success) {
                    NSLog(@"[XingLanSwipe] back tap failed");
                    XLFinishBackAction(generation, @"点×", NO);
                    return;
                }

                // Wait briefly then verify whether the back button actually
                // dismissed; if still present, send one centered retry tap.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(2.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (!xlRunning || generation != xlRunGeneration) return;
                    XLDetectBackButton(generation, ^(XLBackDetectSource verifySource,
                                                     CGPoint verifyPoint,
                                                     NSString *verifyError) {
                        (void)verifyError;
                        if (!xlRunning || generation != xlRunGeneration) return;
                        if (verifySource == XLBackDetectSourceAX ||
                            verifySource == XLBackDetectSourceImage) {
                            CGPoint retryPoint = XLComputeBackTapPoint(verifyPoint, YES);
                            NSLog(@"[XingLanSwipe] back still visible; retrying HID tap at %.4fx%.4f",
                                  (double)retryPoint.x, (double)retryPoint.y);
                            [xlSender performTapAtNormalizedX:retryPoint.x y:retryPoint.y
                                                   completion:^(BOOL retrySuccess) {
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    NSLog(@"[XingLanSwipe] back retry tap %@",
                                          retrySuccess ? @"success" : @"failed");
                                    XLFinishBackAction(generation,
                                                       retrySuccess ? @"补✓" : @"点×",
                                                       YES);
                                });
                            }];
                            return;
                        }
                        NSString *badge = (source == XLBackDetectSourceAX) ? @"AX✓" : @"识✓";
                        NSLog(@"[XingLanSwipe] back verified gone (%@)", badge);
                        XLFinishBackAction(generation, badge, YES);
                    });
                });
            });
        }];
    });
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
    XLSetActionMenuExpanded(!xlActionMenuExpanded, YES);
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

static void XLHandlePauseButtonTap(void) {
    if (!xlControlEnabled) return;
    xlUserPaused = !xlUserPaused;
    XLSetRunning(XLShouldBeRunning());
    XLSetActionMenuExpanded(NO, YES);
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
}

static void XLHandleModeNovelTap(void) {
    XLSetMode(XLModePageTurn);
    XLSetActionMenuExpanded(NO, YES);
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

    UIColor *actionColor =
        [UIColor colorWithRed:1.0 green:0.70 blue:0.72 alpha:1.0];
    UIColor *dividerColor = [UIColor colorWithWhite:1.0 alpha:0.22];

    // Five stacked rows, top to bottom: video, novel, pause, settings, close.
    // The two mode rows share one highlight block so the active mode stands
    // out, while the three action rows carry no highlight at all.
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
    [settingsButton setTitleColor:[UIColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0]
                         forState:UIControlStateNormal];
    settingsButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [settingsButton addTarget:controller
                       action:@selector(xlSettingsTapped)
             forControlEvents:UIControlEventTouchUpInside];

    UIButton *pauseButton = [UIButton buttonWithType:UIButtonTypeCustom];
    pauseButton.translatesAutoresizingMaskIntoConstraints = NO;
    [pauseButton setTitle:@"暂停" forState:UIControlStateNormal];
    [pauseButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    pauseButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [pauseButton addTarget:controller
                    action:@selector(xlPauseTapped)
          forControlEvents:UIControlEventTouchUpInside];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton setTitle:@"关闭" forState:UIControlStateNormal];
    [closeButton setTitleColor:actionColor forState:UIControlStateNormal];
    closeButton.titleLabel.font =
        [UIFont boldSystemFontOfSize:XLPanelTitleFontSize];
    [closeButton addTarget:controller
                    action:@selector(xlCloseTapped)
          forControlEvents:UIControlEventTouchUpInside];

    // Thin separators between rows. The one between the mode rows and the
    // action rows is heavier so the two groups read as different kinds of
    // control. All four straddle a row boundary rather than consuming space.
    UIView *dividerModeNovel = [UIView new];
    dividerModeNovel.translatesAutoresizingMaskIntoConstraints = NO;
    dividerModeNovel.backgroundColor = dividerColor;
    UIView *dividerGroup = [UIView new];
    dividerGroup.translatesAutoresizingMaskIntoConstraints = NO;
    dividerGroup.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
    UIView *dividerSettingsPause = [UIView new];
    dividerSettingsPause.translatesAutoresizingMaskIntoConstraints = NO;
    dividerSettingsPause.backgroundColor = dividerColor;
    UIView *dividerPauseClose = [UIView new];
    dividerPauseClose.translatesAutoresizingMaskIntoConstraints = NO;
    dividerPauseClose.backgroundColor = dividerColor;

    [actionPanel addSubview:modeSwipeButton];
    [actionPanel addSubview:modeNovelButton];
    [actionPanel addSubview:settingsButton];
    [actionPanel addSubview:pauseButton];
    [actionPanel addSubview:closeButton];
    [actionPanel addSubview:dividerModeNovel];
    [actionPanel addSubview:dividerGroup];
    [actionPanel addSubview:dividerSettingsPause];
    [actionPanel addSubview:dividerPauseClose];
    [controller.view addSubview:actionPanel];

    UIButton *status = [UIButton buttonWithType:UIButtonTypeCustom];
    status.translatesAutoresizingMaskIntoConstraints = NO;
    status.userInteractionEnabled = YES;
    status.titleLabel.font = [UIFont boldSystemFontOfSize:20.0];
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

        // Rows sit at fixed offsets so the five rows plus the separators, which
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

        [pauseButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                  constant:cellLeading],
        [pauseButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                              constant:2.0 * XLPanelRowHeight],
        [pauseButton.widthAnchor constraintEqualToConstant:cellWidth],
        [pauseButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [settingsButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                     constant:cellLeading],
        [settingsButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                 constant:3.0 * XLPanelRowHeight],
        [settingsButton.widthAnchor constraintEqualToConstant:cellWidth],
        [settingsButton.heightAnchor constraintEqualToConstant:XLPanelRowHeight],

        [closeButton.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                  constant:cellLeading],
        [closeButton.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                              constant:4.0 * XLPanelRowHeight],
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

        [dividerSettingsPause.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                           constant:XLPanelOverlap],
        [dividerSettingsPause.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                       constant:3.0 * XLPanelRowHeight - 0.5],
        [dividerSettingsPause.widthAnchor constraintEqualToConstant:rowWidth],
        [dividerSettingsPause.heightAnchor constraintEqualToConstant:1.0],

        [dividerPauseClose.leadingAnchor constraintEqualToAnchor:actionPanel.leadingAnchor
                                                        constant:XLPanelOverlap],
        [dividerPauseClose.topAnchor constraintEqualToAnchor:actionPanel.topAnchor
                                                    constant:4.0 * XLPanelRowHeight - 0.5],
        [dividerPauseClose.widthAnchor constraintEqualToConstant:rowWidth],
        [dividerPauseClose.heightAnchor constraintEqualToConstant:1.0],
    ]];
    xlStatusWindow = window;
    xlOverlayRootView = controller.view;
    xlHomeStatusButton = status;
    xlActionPanel = actionPanel;
    xlPauseButton = pauseButton;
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
                xlBackAXDetector = [XLBackAXDetector new];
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
