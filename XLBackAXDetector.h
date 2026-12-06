#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, XLBackAXResult) {
    XLBackAXResultUnavailable = 0,
    XLBackAXResultFound = 1,
    XLBackAXResultExplicitlyAbsent = 2,
};

@interface XLBackAXDetector : NSObject

- (XLBackAXResult)detectBackButtonWithScreenSize:(CGSize)screenSize
                                     screenScale:(CGFloat)screenScale
                                 normalizedPoint:(nullable CGPoint *)normalizedPoint;

@end

NS_ASSUME_NONNULL_END
