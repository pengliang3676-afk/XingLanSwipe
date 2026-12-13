#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    BOOL isVideoHomePage;
    double chevronScore;
    CGPoint chevronPoint;
    double videoTabBrightRatio;
    double gapAverageLuminance;
    double chevronBrightRatio;
} XLBottomBarAnalysis;

@interface XLBackIconDetector : NSObject

- (nullable UIImage *)captureBackRegionWithError:(NSError **)error;
- (nullable UIImage *)captureBottomBarWithError:(NSError **)error;
- (double)matchScoreForBackRegion:(UIImage *)backRegion
                            error:(NSError **)error;
- (double)matchScoreForBackRegion:(UIImage *)backRegion
                  normalizedPoint:(nullable CGPoint *)normalizedPoint
                            error:(NSError **)error;
- (BOOL)analyzeBottomBar:(UIImage *)bottomBar
                  result:(XLBottomBarAnalysis *)result
                   error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
