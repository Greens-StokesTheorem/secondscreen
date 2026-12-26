#import "SSVirtualDisplay.h"
#import <math.h>

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

// Private CoreGraphics classes. These are the same declarations used by DeskPad,
// BetterDisplay and Chromium's virtual-display test support. Undocumented and
// technically subject to change, so we still verify at runtime before use.
@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic, nullable) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay * _Nullable);
@end

@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
@property (readonly, nonatomic) unsigned int hiDPI;
@property (readonly, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

NS_ASSUME_NONNULL_END

BOOL SSVirtualDisplayClassesAvailable(void) {
    static const char *names[] = {
        "CGVirtualDisplay", "CGVirtualDisplayDescriptor",
        "CGVirtualDisplaySettings", "CGVirtualDisplayMode"
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        if (NSClassFromString([NSString stringWithUTF8String:names[i]]) == nil) return NO;
    }
    return YES;
}

@implementation SSVirtualDisplay {
    CGVirtualDisplay *_display;
    uint32_t _pointWidth;
    uint32_t _pointHeight;
    uint32_t _scale;
    double _refreshRate;
}

- (nullable instancetype)initWithName:(NSString *)name
                           pointWidth:(uint32_t)pointWidth
                          pointHeight:(uint32_t)pointHeight
                                 scale:(uint32_t)scale
                           refreshRate:(double)refreshRate {
    if (!SSVirtualDisplayClassesAvailable()) return nil;
    self = [super init];
    if (!self) return nil;

    _pointWidth = pointWidth;
    _pointHeight = pointHeight;
    _scale = scale >= 2 ? 2 : 1;
    _refreshRate = refreshRate;

    CGVirtualDisplayDescriptor *descriptor = [CGVirtualDisplayDescriptor new];
    descriptor.queue = dispatch_queue_create("com.autumn.secondscreen.virtualdisplay", DISPATCH_QUEUE_SERIAL);
    descriptor.name = name;
    // maxPixels is the backing store in physical pixels. The mode declared in points
    // gets multiplied by hiDPI (2x) to reach that backing store.
    descriptor.maxPixelsWide = pointWidth * _scale;
    descriptor.maxPixelsHigh = pointHeight * _scale;
    double pixelWidth = (double)pointWidth * _scale;
    double pixelHeight = (double)pointHeight * _scale;
    // Roughly 264 ppi, matching the iPad panel this is sized for. Physical size only
    // influences the list of scaled modes macOS offers.
    descriptor.sizeInMillimeters = CGSizeMake(pixelWidth / 264.0 * 25.4, pixelHeight / 264.0 * 25.4);
    descriptor.vendorID = 0x5353;   // "SS"
    descriptor.productID = 0x5343;  // "SC"
    // Give every geometry a distinct display identity (serial + product) so macOS
    // never applies a remembered mode from a previous orientation/size to a new
    // geometry. The optional env base keeps instances distinguishable in tests.
    unsigned int baseSerial = 1;
    const char *serialEnv = getenv("SECONDSCREEN_VIRTUAL_SERIAL");
    if (serialEnv) {
        unsigned long value = strtoul(serialEnv, NULL, 10);
        if (value > 0 && value <= 0xFFFF) baseSerial = (unsigned int)value;
    }
    unsigned int geometryMix = (pointWidth * 73856093u) ^ (pointHeight * 19349663u) ^ (_scale * 83492791u);
    unsigned int mixed = ((baseSerial * 2654435761u) ^ geometryMix) & 0xFFFFu;
    if (mixed == 0) mixed = 1;
    descriptor.serialNum = mixed;
    descriptor.productID = 0x5300u + (mixed & 0xFFu);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    descriptor.redPrimary = CGPointMake(0.680, 0.320);
    descriptor.greenPrimary = CGPointMake(0.265, 0.690);
    descriptor.bluePrimary = CGPointMake(0.150, 0.060);

    __weak typeof(self) weakSelf = self;
    descriptor.terminationHandler = ^(id _Nullable _1, id _Nullable _2) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SSVirtualDisplay *strong = weakSelf;
            if (!strong) return;
            strong->_display = nil;
            if (strong.onTermination) strong.onTermination();
        });
    };

    _display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
    if (!_display) return nil;
    return self;
}

- (BOOL)applySettingsWithRefreshRate:(double)refreshRate {
    if (!_display) return NO;
    CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
    settings.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:_pointWidth
                                                            height:_pointHeight
                                                       refreshRate:refreshRate]];
    settings.hiDPI = (_scale == 2) ? 1 : 0;
    return [_display applySettings:settings];
}

- (BOOL)apply {
    return [self applySettingsWithRefreshRate:_refreshRate];
}

- (BOOL)updateRefreshRate:(double)refreshRate {
    if (!_display) return NO;
    if (!isfinite(refreshRate) || refreshRate <= 0.0) return NO;
    // Re-apply the same point size/scale and HiDPI backing with the new refresh
    // rate. CGVirtualDisplay keeps the same display object/identity, so macOS
    // retains the display ID, arrangement and mirroring.
    if (![self applySettingsWithRefreshRate:refreshRate]) return NO;
    _refreshRate = refreshRate;
    return YES;
}

- (CGDirectDisplayID)displayID {
    return _display ? _display.displayID : kCGNullDirectDisplay;
}

- (BOOL)isActive {
    if (!_display) return NO;
    CGDirectDisplayID d = _display.displayID;
    return d != kCGNullDirectDisplay && CGDisplayIsOnline(d);
}

- (void)invalidate {
    _display = nil;
}

- (void)dealloc {
    _display = nil;
}

@end
