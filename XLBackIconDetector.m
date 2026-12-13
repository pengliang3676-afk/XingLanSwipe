#import "XLBackIconDetector.h"
#import <dlfcn.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

typedef CFTypeRef (*XLCreateScreenImageFn)(void);

static NSString *const XLDetectorErrorDomain = @"com.jibeib.xinglanswipe.detector";
// Same normalized 42x53-pixel region used for the randomized tap on SE2.
static const double XLBackRegionMinimumX = 0.036;
static const double XLBackRegionMaximumX = 0.092;
static const double XLBackRegionMinimumY = 0.942;
static const double XLBackRegionMaximumY = 0.982;

// Wider bottom-bar strip used to verify whether Baidu Lite has returned to
// the main Video feed (solid bright "视频" tab on pure black bar) while also
// containing the exact bottom-left back-chevron region in one single capture.
static const double XLBottomBarMinimumX = 0.036;
static const double XLBottomBarMaximumX = 0.360;
static const double XLBottomBarMinimumY = 0.935;
static const double XLBottomBarMaximumY = 0.985;

static void XLSetDetectorError(NSError **error, NSInteger code, NSString *message) {
    if (!error) return;
    *error = [NSError errorWithDomain:XLDetectorErrorDomain
                                 code:code
                             userInfo:@{NSLocalizedDescriptionKey: message}];
}

static XLCreateScreenImageFn XLScreenCaptureFunction(void) {
    static XLCreateScreenImageFn function;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        function = (XLCreateScreenImageFn)dlsym(RTLD_DEFAULT, "_UICreateScreenUIImage");
        if (function) return;
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore",
            RTLD_LAZY | RTLD_LOCAL);
        if (handle) {
            function = (XLCreateScreenImageFn)dlsym(handle, "_UICreateScreenUIImage");
        }
    });
    return function;
}

static uint8_t *XLCreateGrayscalePixels(CGImageRef image, size_t width, size_t height) {
    if (!image || width == 0 || height == 0) return NULL;
    uint8_t *pixels = calloc(width * height, sizeof(uint8_t));
    if (!pixels) return NULL;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(
        pixels, width, height, 8, width, colorSpace, kCGImageAlphaNone);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
        free(pixels);
        return NULL;
    }
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    // CGBitmapContext row 0 is already the top row of the image when drawing a
    // CGImage directly; do not flip the CTM or the cropped pixels end up upside
    // down relative to normalized screen Y.
    CGContextDrawImage(context, CGRectMake(0.0, 0.0, width, height), image);
    CGContextRelease(context);
    return pixels;
}

static double XLGrayAt(const uint8_t *pixels, size_t width, size_t height,
                       NSInteger x, NSInteger y) {
    if (width == 0 || height == 0) return 0.0;
    if (x < 0) x = 0;
    else if ((size_t)x >= width) x = (NSInteger)width - 1;
    if (y < 0) y = 0;
    else if ((size_t)y >= height) y = (NSInteger)height - 1;
    return pixels[(size_t)y * width + (size_t)x];
}

static void XLSobelAt(const uint8_t *pixels, size_t width, size_t height,
                      NSInteger x, NSInteger y, double *gradientX,
                      double *gradientY, double *magnitude) {
    double topLeft = XLGrayAt(pixels, width, height, x - 1, y - 1);
    double top = XLGrayAt(pixels, width, height, x, y - 1);
    double topRight = XLGrayAt(pixels, width, height, x + 1, y - 1);
    double left = XLGrayAt(pixels, width, height, x - 1, y);
    double right = XLGrayAt(pixels, width, height, x + 1, y);
    double bottomLeft = XLGrayAt(pixels, width, height, x - 1, y + 1);
    double bottom = XLGrayAt(pixels, width, height, x, y + 1);
    double bottomRight = XLGrayAt(pixels, width, height, x + 1, y + 1);
    double gx = -topLeft - 2.0 * left - bottomLeft +
                topRight + 2.0 * right + bottomRight;
    double gy = -topLeft - 2.0 * top - topRight +
                bottomLeft + 2.0 * bottom + bottomRight;
    if (gradientX) *gradientX = gx;
    if (gradientY) *gradientY = gy;
    if (magnitude) *magnitude = sqrt(gx * gx + gy * gy);
}

// Matches only the two diagonal strokes of a left-facing chevron. Edge
// direction and magnitude are used, so neither icon nor background color is
// fixed. Requiring strong alignment with the diagonal normal rejects horizontal
// and vertical bar borders, and checking both arms separately rejects single
// diagonal lines.
static double XLChevronScoreAt(const uint8_t *pixels, size_t width, size_t height,
                               NSInteger vertexX, NSInteger centerY,
                               NSInteger armWidth, NSInteger armHeight) {
    double strengthSum = 0.0;
    NSUInteger upperCovered = 0, upperTotal = 0;
    NSUInteger lowerCovered = 0, lowerTotal = 0;
    NSInteger sampleStep = (armHeight >= 12) ? 2 : 1;
    for (NSInteger sign = -1; sign <= 1; sign += 2) {
        double normalX = -sign * (double)armHeight;
        double normalY = (double)armWidth;
        double normalLength = sqrt(normalX * normalX + normalY * normalY);
        for (NSInteger distance = 2; distance <= armHeight - 2; distance += sampleStep) {
            double progress = (double)distance / (double)armHeight;
            NSInteger expectedX = vertexX + (NSInteger)lround(armWidth * progress);
            NSInteger expectedY = centerY + sign * distance;
            double bestStrength = 0.0;
            for (NSInteger offsetY = -2; offsetY <= 2; offsetY++) {
                for (NSInteger offsetX = -2; offsetX <= 2; offsetX++) {
                    double gx = 0.0, gy = 0.0, magnitude = 0.0;
                    XLSobelAt(pixels, width, height,
                              expectedX + offsetX, expectedY + offsetY,
                              &gx, &gy, &magnitude);
                    if (magnitude < 1.0) continue;
                    double directionAgreement = fabs(
                        (gx * normalX + gy * normalY) /
                        (magnitude * normalLength));
                    if (directionAgreement < 0.84) continue;
                    double strength = magnitude * directionAgreement;
                    if (strength > bestStrength) bestStrength = strength;
                }
            }
            strengthSum += bestStrength;
            if (sign < 0) {
                if (bestStrength >= 125.0) upperCovered++;
                upperTotal++;
            } else {
                if (bestStrength >= 125.0) lowerCovered++;
                lowerTotal++;
            }
        }
    }
    NSUInteger totalSamples = upperTotal + lowerTotal;
    if (upperTotal == 0 || lowerTotal == 0 || totalSamples == 0) return 0.0;
    double upperCoverage = (double)upperCovered / (double)upperTotal;
    double lowerCoverage = (double)lowerCovered / (double)lowerTotal;
    double minArmCoverage = MIN(upperCoverage, lowerCoverage);
    if (minArmCoverage < 0.50) return 0.0;
    double averageStrength = strengthSum / (double)totalSamples;
    double strengthScore = MIN(1.0, averageStrength / 340.0);
    double coverageScore = 0.50 * (upperCoverage + lowerCoverage);
    return 0.55 * strengthScore + 0.45 * coverageScore;
}

static double XLSearchChevronInGrayscale(const uint8_t *regionPixels,
                                         size_t regionWidth,
                                         size_t regionHeight,
                                         CGPoint *normalizedPoint) {
    double widthScale = (double)regionWidth / 42.0;
    double heightScale = (double)regionHeight / 53.0;
    double bestScore = 0.0;
    NSInteger bestX = 0, bestY = 0, bestWidth = 0, bestHeight = 0;
    NSInteger xStep = MAX(1, (NSInteger)lround(2.0 * widthScale));
    NSInteger yStep = MAX(1, (NSInteger)lround(2.0 * heightScale));
    NSInteger minVertexX = MAX(1, (NSInteger)lround(3.0 * widthScale));
    NSInteger maxVertexX = MIN((NSInteger)regionWidth - 2, (NSInteger)lround(24.0 * widthScale));
    NSInteger minCenterY = MAX(2, (NSInteger)lround(11.0 * heightScale));
    NSInteger maxCenterY = MIN((NSInteger)regionHeight - 3, (NSInteger)lround(42.0 * heightScale));
    NSInteger minArmWidth = MAX(6, (NSInteger)lround(9.0 * widthScale));
    NSInteger maxArmWidth = MIN((NSInteger)regionWidth - 3, (NSInteger)lround(24.0 * widthScale));
    NSInteger minArmHeight = MAX(6, (NSInteger)lround(9.0 * heightScale));
    NSInteger maxArmHeight = MIN((NSInteger)regionHeight / 2 - 1, (NSInteger)lround(24.0 * heightScale));

    for (NSInteger vertexX = minVertexX; vertexX <= maxVertexX; vertexX += xStep) {
        for (NSInteger armWidth = minArmWidth; armWidth <= maxArmWidth; armWidth += xStep) {
            if (vertexX + armWidth >= (NSInteger)regionWidth - 1) break;
            for (NSInteger armHeight = minArmHeight; armHeight <= maxArmHeight; armHeight += yStep) {
                if (armHeight * 10 < armWidth * 7 || armHeight * 10 > armWidth * 14) continue;
                NSInteger lowCenterY = MAX(minCenterY, armHeight + 1);
                NSInteger highCenterY = MIN(maxCenterY, (NSInteger)regionHeight - 2 - armHeight);
                for (NSInteger centerY = lowCenterY; centerY <= highCenterY; centerY += yStep) {
                    double score = XLChevronScoreAt(
                        regionPixels, regionWidth, regionHeight,
                        vertexX, centerY, armWidth, armHeight);
                    if (score > bestScore) {
                        bestScore = score;
                        bestX = vertexX;
                        bestY = centerY;
                        bestWidth = armWidth;
                        bestHeight = armHeight;
                    }
                }
            }
        }
    }

    if (normalizedPoint && bestWidth > 0 && bestHeight > 0) {
        double centerInRegionX = ((double)bestX + (double)bestWidth * 0.5) / (double)regionWidth;
        double centerInRegionY = (double)bestY / (double)regionHeight;
        normalizedPoint->x = XLBackRegionMinimumX +
            centerInRegionX * (XLBackRegionMaximumX - XLBackRegionMinimumX);
        normalizedPoint->y = XLBackRegionMinimumY +
            centerInRegionY * (XLBackRegionMaximumY - XLBackRegionMinimumY);
    }
    NSLog(@"[XingLanSwipe] cropped back-chevron score=%.4f vertex=%ldx%ld arms=%ldx%ld region=%zux%zu",
          bestScore, (long)bestX, (long)bestY, (long)bestWidth,
          (long)bestHeight, regionWidth, regionHeight);
    return bestScore;
}

static void XLRegionStats(const uint8_t *pixels, size_t barWidth, size_t barHeight,
                          double minX, double maxX, double minY, double maxY,
                          uint8_t brightThreshold,
                          double *brightRatioOut, double *avgLumOut) {
    double spanX = XLBottomBarMaximumX - XLBottomBarMinimumX;
    double spanY = XLBottomBarMaximumY - XLBottomBarMinimumY;
    NSInteger x0 = MAX(0, (NSInteger)floor(((minX - XLBottomBarMinimumX) / spanX) * (double)barWidth));
    NSInteger x1 = MIN((NSInteger)barWidth, (NSInteger)ceil(((maxX - XLBottomBarMinimumX) / spanX) * (double)barWidth));
    NSInteger y0 = MAX(0, (NSInteger)floor(((minY - XLBottomBarMinimumY) / spanY) * (double)barHeight));
    NSInteger y1 = MIN((NSInteger)barHeight, (NSInteger)ceil(((maxY - XLBottomBarMinimumY) / spanY) * (double)barHeight));
    if (x1 <= x0 || y1 <= y0) {
        if (brightRatioOut) *brightRatioOut = 0.0;
        if (avgLumOut) *avgLumOut = 0.0;
        return;
    }
    double sum = 0.0;
    NSUInteger bright = 0;
    NSUInteger total = 0;
    for (NSInteger y = y0; y < y1; y++) {
        const uint8_t *row = pixels + (size_t)y * barWidth;
        for (NSInteger x = x0; x < x1; x++) {
            uint8_t v = row[(size_t)x];
            sum += (double)v;
            if (v >= brightThreshold) bright++;
            total++;
        }
    }
    if (brightRatioOut) *brightRatioOut = total > 0 ? (double)bright / (double)total : 0.0;
    if (avgLumOut) *avgLumOut = total > 0 ? sum / (double)total : 0.0;
}

@implementation XLBackIconDetector

- (UIImage *)captureNormalizedMinX:(double)minX maxX:(double)maxX
                              minY:(double)minY maxY:(double)maxY
                             error:(NSError **)error {
    NSAssert(NSThread.isMainThread, @"capture must run on the main thread");
    XLCreateScreenImageFn function = XLScreenCaptureFunction();
    if (!function) {
        XLSetDetectorError(error, 1, @"screen capture function unavailable");
        return nil;
    }
    // _UICreateScreenUIImage follows the Create rule and returns a +1 retained
    // UIImage. Transfer ownership to ARC via CFBridgingRelease so the full
    // screen bitmap is released immediately after cropping.
    CFTypeRef rawScreenImage = function();
    UIImage *fullScreenImage = rawScreenImage ? CFBridgingRelease(rawScreenImage) : nil;
    if (![fullScreenImage isKindOfClass:UIImage.class] ||
        !fullScreenImage.CGImage || fullScreenImage.size.width <= 0.0 ||
        fullScreenImage.size.height <= 0.0) {
        fullScreenImage = nil;
        XLSetDetectorError(error, 2, @"screen capture returned no image");
        return nil;
    }

    CGSize fullSize = fullScreenImage.size;
    CGRect cropRect = CGRectMake(
        fullSize.width * minX,
        fullSize.height * minY,
        fullSize.width * (maxX - minX),
        fullSize.height * (maxY - minY));
    cropRect = CGRectIntersection((CGRect){CGPointZero, fullSize}, cropRect);
    if (CGRectIsEmpty(cropRect)) {
        fullScreenImage = nil;
        XLSetDetectorError(error, 3, @"capture region is outside screen bounds");
        return nil;
    }

    CGFloat sourceScale = fullScreenImage.scale > 0.0 ? fullScreenImage.scale : 1.0;
    UIGraphicsBeginImageContextWithOptions(cropRect.size, YES, sourceScale);
    [fullScreenImage drawAtPoint:CGPointMake(-cropRect.origin.x,
                                              -cropRect.origin.y)];
    UIImage *croppedImage = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    // The cropped context owns its small bitmap. Drop the full-screen object
    // before returning so it never crosses onto the matching queue.
    fullScreenImage = nil;
    if (!croppedImage.CGImage) {
        XLSetDetectorError(error, 4, @"could not crop capture region");
        return nil;
    }
    return croppedImage;
}

- (UIImage *)captureBackRegionWithError:(NSError **)error {
    return [self captureNormalizedMinX:XLBackRegionMinimumX
                                  maxX:XLBackRegionMaximumX
                                  minY:XLBackRegionMinimumY
                                  maxY:XLBackRegionMaximumY
                                 error:error];
}

- (UIImage *)captureBottomBarWithError:(NSError **)error {
    return [self captureNormalizedMinX:XLBottomBarMinimumX
                                  maxX:XLBottomBarMaximumX
                                  minY:XLBottomBarMinimumY
                                  maxY:XLBottomBarMaximumY
                                 error:error];
}

- (double)matchScoreForBackRegion:(UIImage *)backRegion
                            error:(NSError **)error {
    return [self matchScoreForBackRegion:backRegion normalizedPoint:NULL error:error];
}

- (double)matchScoreForBackRegion:(UIImage *)backRegion
                  normalizedPoint:(nullable CGPoint *)normalizedPoint
                            error:(NSError **)error {
    CGImageRef regionImage = backRegion.CGImage;
    if (!regionImage) {
        XLSetDetectorError(error, 5, @"back region image unavailable");
        return -1.0;
    }

    size_t regionWidth = CGImageGetWidth(regionImage);
    size_t regionHeight = CGImageGetHeight(regionImage);
    if (regionWidth < 24 || regionHeight < 32) {
        XLSetDetectorError(error, 6, @"back region is too small");
        return -1.0;
    }

    uint8_t *regionPixels = XLCreateGrayscalePixels(
        regionImage, regionWidth, regionHeight);
    if (!regionPixels) {
        XLSetDetectorError(error, 7, @"could not prepare grayscale region");
        return -1.0;
    }

    double bestScore = XLSearchChevronInGrayscale(
        regionPixels, regionWidth, regionHeight, normalizedPoint);
    free(regionPixels);
    return bestScore;
}

- (BOOL)analyzeBottomBar:(UIImage *)bottomBar
                  result:(XLBottomBarAnalysis *)result
                   error:(NSError **)error {
    if (!result) {
        XLSetDetectorError(error, 8, @"analysis output unavailable");
        return NO;
    }
    memset(result, 0, sizeof(*result));

    CGImageRef barImage = bottomBar.CGImage;
    if (!barImage) {
        XLSetDetectorError(error, 5, @"bottom bar image unavailable");
        return NO;
    }

    size_t barWidth = CGImageGetWidth(barImage);
    size_t barHeight = CGImageGetHeight(barImage);
    if (barWidth < 120 || barHeight < 32) {
        XLSetDetectorError(error, 6, @"bottom bar region is too small");
        return NO;
    }

    uint8_t *barPixels = XLCreateGrayscalePixels(barImage, barWidth, barHeight);
    if (!barPixels) {
        XLSetDetectorError(error, 7, @"could not prepare grayscale bottom bar");
        return NO;
    }

    // 1. Check whether the bottom bar matches Baidu Lite's target Video Home
    //    tab: solid bright white "视频" tab icon + pure black tab-bar gap +
    //    no bright chevron at bottom-left.
    double videoTabBright = 0.0;
    double gapAvgLum = 0.0;
    double leftChevBright = 0.0;
    XLRegionStats(barPixels, barWidth, barHeight,
                  0.260, 0.340, 0.935, 0.975, 180, &videoTabBright, NULL);
    XLRegionStats(barPixels, barWidth, barHeight,
                  0.190, 0.250, 0.945, 0.980, 180, NULL, &gapAvgLum);
    XLRegionStats(barPixels, barWidth, barHeight,
                  0.045, 0.088, 0.945, 0.982, 150, &leftChevBright, NULL);

    result->videoTabBrightRatio = videoTabBright;
    result->gapAverageLuminance = gapAvgLum;
    result->chevronBrightRatio = leftChevBright;
    result->isVideoHomePage =
        (videoTabBright >= 0.16 && gapAvgLum <= 18.0 && leftChevBright <= 0.03);

    // 2. Only run Sobel chevron detection when NOT already on Video Home.
    if (!result->isVideoHomePage) {
        double spanX = XLBottomBarMaximumX - XLBottomBarMinimumX;
        double spanY = XLBottomBarMaximumY - XLBottomBarMinimumY;
        size_t subX0 = (size_t)MAX(0, (NSInteger)lround(((XLBackRegionMinimumX - XLBottomBarMinimumX) / spanX) * (double)barWidth));
        size_t subX1 = (size_t)MIN((NSInteger)barWidth, (NSInteger)lround(((XLBackRegionMaximumX - XLBottomBarMinimumX) / spanX) * (double)barWidth));
        size_t subY0 = (size_t)MAX(0, (NSInteger)lround(((XLBackRegionMinimumY - XLBottomBarMinimumY) / spanY) * (double)barHeight));
        size_t subY1 = (size_t)MIN((NSInteger)barHeight, (NSInteger)lround(((XLBackRegionMaximumY - XLBottomBarMinimumY) / spanY) * (double)barHeight));
        if (subX1 > subX0 && subY1 > subY0) {
            size_t subW = subX1 - subX0;
            size_t subH = subY1 - subY0;
            if (subW >= 24 && subH >= 32) {
                uint8_t *subPixels = malloc(subW * subH);
                if (subPixels) {
                    for (size_t row = 0; row < subH; row++) {
                        memcpy(subPixels + row * subW,
                               barPixels + (subY0 + row) * barWidth + subX0,
                               subW);
                    }
                    CGPoint pt = CGPointZero;
                    result->chevronScore = XLSearchChevronInGrayscale(
                        subPixels, subW, subH, &pt);
                    result->chevronPoint = pt;
                    free(subPixels);
                }
            }
        }
    }

    free(barPixels);
    NSLog(@"[XingLanSwipe] bottom-bar home=%d videoBright=%.3f gapLum=%.1f chevBright=%.3f chevScore=%.4f",
          result->isVideoHomePage, videoTabBright, gapAvgLum, leftChevBright,
          result->chevronScore);
    return YES;
}

@end
