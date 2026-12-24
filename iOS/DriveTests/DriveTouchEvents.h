#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    CGPoint point;
    NSTimeInterval time;
} DriveTouchPoint;

// Each path starts with a press and ends with a lift. Intermediate points move that same finger.
void driveSendTouches(const DriveTouchPoint *first, NSUInteger firstCount,
                      const DriveTouchPoint * _Nullable second, NSUInteger secondCount,
                      void (^completion)(NSError * _Nullable));

// Each pair of points is the press and lift of one key.
void driveSendTapSequence(const DriveTouchPoint *points, NSUInteger count,
                          void (^completion)(NSError * _Nullable));

NS_ASSUME_NONNULL_END
