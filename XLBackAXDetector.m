#import "XLBackAXDetector.h"
#import <dlfcn.h>

@protocol XLAXElementLike <NSObject>
@optional
+ (nullable id<XLAXElementLike>)elementAtCoordinate:(CGPoint)point
                                  withVisualPadding:(BOOL)padding;
- (nullable NSString *)label;
- (nullable NSString *)identifier;
- (CGRect)frame;
- (uint64_t)traits;
@end

static Class XLLoadAXElementClass(void) {
    static Class axClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime",
               RTLD_LAZY | RTLD_LOCAL);
        axClass = NSClassFromString(@"AXElement");
    });
    return axClass;
}

static BOOL XLStringContainsAny(NSString *text, NSArray<NSString *> *keywords) {
    if (text.length == 0) return NO;
    NSString *lower = text.lowercaseString;
    for (NSString *keyword in keywords) {
        if ([lower containsString:keyword]) return YES;
    }
    return NO;
}

static BOOL XLNormalizeAXFrame(CGRect rawFrame, CGSize screenSize,
                               CGFloat screenScale, CGRect *normalizedOut) {
    if (CGRectIsEmpty(rawFrame) || screenSize.width <= 0.0 || screenSize.height <= 0.0) {
        return NO;
    }
    CGFloat divisor = 1.0;
    if (screenScale > 1.0 &&
        (CGRectGetMaxX(rawFrame) > screenSize.width * 1.15 ||
         CGRectGetMaxY(rawFrame) > screenSize.height * 1.15)) {
        divisor = screenScale;
    }
    CGFloat x = (rawFrame.origin.x / divisor) / screenSize.width;
    CGFloat y = (rawFrame.origin.y / divisor) / screenSize.height;
    CGFloat w = (rawFrame.size.width / divisor) / screenSize.width;
    CGFloat h = (rawFrame.size.height / divisor) / screenSize.height;
    if (w <= 0.0 || h <= 0.0 || x < -0.05 || y < -0.05 || x >= 1.0 || y >= 1.0) {
        return NO;
    }
    if (normalizedOut) {
        *normalizedOut = CGRectMake(x, y, w, h);
    }
    return YES;
}

static id<XLAXElementLike> XLQueryElementAtNormalized(Class axClass,
                                                      double normX,
                                                      double normY,
                                                      CGSize screenSize,
                                                      CGFloat screenScale) {
    if (!axClass ||
        ![axClass respondsToSelector:@selector(elementAtCoordinate:withVisualPadding:)]) {
        return nil;
    }
    CGPoint pt = CGPointMake(normX * screenSize.width, normY * screenSize.height);
    id<XLAXElementLike> elem = nil;
    @try {
        elem = [(id)axClass elementAtCoordinate:pt withVisualPadding:NO];
        if (!elem && screenScale > 1.0) {
            CGPoint pxPt = CGPointMake(pt.x * screenScale, pt.y * screenScale);
            elem = [(id)axClass elementAtCoordinate:pxPt withVisualPadding:NO];
        }
    } @catch (NSException *exception) {
        NSLog(@"[XingLanSwipe] AX query exception: %@", exception.reason);
        return nil;
    }
    return elem;
}

static void XLExtractAXInfo(id<XLAXElementLike> elem, NSString **labelOut,
                            NSString **idOut, CGRect *frameOut, uint64_t *traitsOut) {
    NSString *label = nil;
    NSString *identifier = nil;
    CGRect frame = CGRectZero;
    uint64_t traits = 0;
    @try {
        if ([elem respondsToSelector:@selector(label)]) {
            id raw = [elem label];
            if ([raw isKindOfClass:NSString.class]) label = raw;
        }
        if ([elem respondsToSelector:@selector(identifier)]) {
            id raw = [elem identifier];
            if ([raw isKindOfClass:NSString.class]) identifier = raw;
        }
        if ([elem respondsToSelector:@selector(frame)]) {
            frame = [elem frame];
        }
        if ([elem respondsToSelector:@selector(traits)]) {
            traits = [elem traits];
        }
    } @catch (NSException *exception) {
        NSLog(@"[XingLanSwipe] AX property exception: %@", exception.reason);
    }
    if (labelOut) *labelOut = label;
    if (idOut) *idOut = identifier;
    if (frameOut) *frameOut = frame;
    if (traitsOut) *traitsOut = traits;
}

@implementation XLBackAXDetector

- (XLBackAXResult)detectBackButtonWithScreenSize:(CGSize)screenSize
                                     screenScale:(CGFloat)screenScale
                                 normalizedPoint:(nullable CGPoint *)normalizedPoint {
    Class axClass = XLLoadAXElementClass();
    if (!axClass || screenSize.width <= 0.0 || screenSize.height <= 0.0) {
        return XLBackAXResultUnavailable;
    }

    NSArray<NSString *> *backKeywords = @[
        @"返回", @"后退", @"上一页", @"退出", @"back", @"goback",
        @"go_back", @"arrow_left", @"chevron", @"nav_back"
    ];
    NSArray<NSString *> *mainTabKeywords = @[
        @"百度", @"首页", @"视频", @"任务", @"游戏", @"我的"
    ];
    NSArray<NSString *> *episodeBarKeywords = @[
        @"选集", @"播下一集", @"下一集", @"合集"
    ];

    static const double probeXs[] = { 0.0686, 0.0550, 0.0820 };
    static const double probeY = 0.9641;

    BOOL sawMainTab = NO;
    BOOL sawUnlabeledBottomLeftButton = NO;
    CGPoint unlabeledButtonCenter = CGPointZero;

    for (size_t i = 0; i < sizeof(probeXs) / sizeof(probeXs[0]); i++) {
        id<XLAXElementLike> elem = XLQueryElementAtNormalized(
            axClass, probeXs[i], probeY, screenSize, screenScale);
        if (!elem) continue;

        NSString *label = nil;
        NSString *identifier = nil;
        CGRect rawFrame = CGRectZero;
        uint64_t traits = 0;
        XLExtractAXInfo(elem, &label, &identifier, &rawFrame, &traits);

        CGRect normFrame = CGRectZero;
        BOOL hasFrame = XLNormalizeAXFrame(rawFrame, screenSize, screenScale, &normFrame);
        NSLog(@"[XingLanSwipe] AX probe %.3fx%.3f label=%@ id=%@ norm=(%.3f,%.3f,%.3f,%.3f) traits=0x%llx",
              probeXs[i], probeY, label ?: @"", identifier ?: @"",
              normFrame.origin.x, normFrame.origin.y,
              normFrame.size.width, normFrame.size.height,
              (unsigned long long)traits);

        if (XLStringContainsAny(label, mainTabKeywords)) {
            sawMainTab = YES;
            continue;
        }

        BOOL disabled = (traits & UIAccessibilityTraitNotEnabled) != 0;
        if (disabled) continue;

        BOOL inBottomLeftZone = hasFrame &&
            CGRectGetMinY(normFrame) >= 0.88 &&
            CGRectGetMaxX(normFrame) <= 0.30 &&
            normFrame.size.width >= 0.02 && normFrame.size.width <= 0.28 &&
            normFrame.size.height >= 0.02 && normFrame.size.height <= 0.14;

        if ((XLStringContainsAny(label, backKeywords) ||
             XLStringContainsAny(identifier, backKeywords)) &&
            inBottomLeftZone) {
            if (normalizedPoint) {
                normalizedPoint->x = CGRectGetMidX(normFrame);
                normalizedPoint->y = CGRectGetMidY(normFrame);
            }
            return XLBackAXResultFound;
        }

        BOOL isButton = (traits & UIAccessibilityTraitButton) != 0;
        if (isButton && inBottomLeftZone && label.length == 0) {
            sawUnlabeledBottomLeftButton = YES;
            unlabeledButtonCenter = CGPointMake(
                CGRectGetMidX(normFrame), CGRectGetMidY(normFrame));
        }
    }

    // Baidu Lite episode bar often has an unlabeled '<' button next to '选集'
    // / '5秒后播下一集'. Confirm via the adjacent bar element before clicking.
    if (sawUnlabeledBottomLeftButton && !sawMainTab) {
        static const double barXs[] = { 0.33, 0.70 };
        for (size_t i = 0; i < sizeof(barXs) / sizeof(barXs[0]); i++) {
            id<XLAXElementLike> barElem = XLQueryElementAtNormalized(
                axClass, barXs[i], probeY, screenSize, screenScale);
            if (!barElem) continue;
            NSString *barLabel = nil;
            XLExtractAXInfo(barElem, &barLabel, NULL, NULL, NULL);
            if (XLStringContainsAny(barLabel, episodeBarKeywords)) {
                NSLog(@"[XingLanSwipe] AX confirmed episode bar via '%@'; unlabeled back at %.4fx%.4f",
                      barLabel, unlabeledButtonCenter.x, unlabeledButtonCenter.y);
                if (normalizedPoint) {
                    *normalizedPoint = unlabeledButtonCenter;
                }
                return XLBackAXResultFound;
            }
        }
    }

    if (sawMainTab) {
        return XLBackAXResultExplicitlyAbsent;
    }
    return XLBackAXResultUnavailable;
}

@end
