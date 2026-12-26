#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Returns YES when the private CoreGraphics virtual-display classes exist on this macOS build.
FOUNDATION_EXPORT BOOL SSVirtualDisplayClassesAvailable(void);

/// Thin Objective-C owner around CGVirtualDisplay. The private classes live in
/// CoreGraphics.framework; keeping them behind this wrapper lets the Swift side stay clean.
@interface SSVirtualDisplay : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly, getter=isActive) BOOL active;
/// Called (on the main queue) if WindowServer tears the display down behind our back.
@property (nonatomic, copy, nullable) void (^onTermination)(void);

- (nullable instancetype)initWithName:(NSString *)name
                           pointWidth:(uint32_t)pointWidth
                          pointHeight:(uint32_t)pointHeight
                                 scale:(uint32_t)scale
                           refreshRate:(double)refreshRate;

/// Creates and connects the virtual screen. Returns NO if CoreGraphics rejects it.
- (BOOL)apply;

/// Re-applies the display settings with the same point size/scale and a new
/// refresh rate without recreating the display (its display ID stays the same).
/// Returns NO if the display is inactive or CoreGraphics rejects the update.
- (BOOL)updateRefreshRate:(double)refreshRate;

/// Disconnects the virtual screen and drops the private object.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
