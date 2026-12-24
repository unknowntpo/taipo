#import "DriveTouchEvents.h"
#import <UIKit/UIKit.h>

// The public coordinate API cannot reverse a drag without lifting. These are the XCTest
// runner's pointer records, used only by the simulator UI test bundle.
@interface NSObject (DriveTestTouch)
+ (id)sharedSession;
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(UIInterfaceOrientation)orientation;
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (void)addPointerEventPath:(id)path;
- (void)synthesizeEvent:(id)event completion:(void (^)(BOOL, NSError *))completion;
@end

static void addTouch(id record, Class pathClass, const DriveTouchPoint *points, NSUInteger count) {
    id path = [[pathClass alloc] initForTouchAtPoint:points[0].point offset:points[0].time];
    for (NSUInteger index = 1; index + 1 < count; index++) {
        [path moveToPoint:points[index].point atOffset:points[index].time];
    }
    [path liftUpAtOffset:points[count - 1].time];
    [record addPointerEventPath:path];
}

static void sendRecord(void (^paths)(id, Class), void (^completion)(NSError *)) {
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class sessionClass = NSClassFromString(@"XCTRunnerDaemonSession");
    id session = [sessionClass sharedSession];
    if (!recordClass || !pathClass || ![session respondsToSelector:@selector(synthesizeEvent:completion:)]) {
        completion([NSError errorWithDomain:@"TaipoDrive" code:1
                                  userInfo:@{NSLocalizedDescriptionKey: @"XCTest cannot synthesize this touch path"}]);
        return;
    }

    id record = [[recordClass alloc] initWithName:@"Taipo keyboard" interfaceOrientation:UIInterfaceOrientationPortrait];
    paths(record, pathClass);
    [session synthesizeEvent:record completion:^(BOOL succeeded, NSError *error) {
        if (!succeeded && !error) {
            error = [NSError errorWithDomain:@"TaipoDrive" code:2
                                    userInfo:@{NSLocalizedDescriptionKey: @"XCTest rejected this touch path"}];
        }
        completion(error);
    }];
}

void driveSendTouches(const DriveTouchPoint *first, NSUInteger firstCount,
                      const DriveTouchPoint *second, NSUInteger secondCount,
                      void (^completion)(NSError *)) {
    if (firstCount < 2 || (second && secondCount < 2)) {
        completion([NSError errorWithDomain:@"TaipoDrive" code:3
                                  userInfo:@{NSLocalizedDescriptionKey: @"A touch needs a press and a lift"}]);
        return;
    }
    sendRecord(^(id record, Class pathClass) {
        addTouch(record, pathClass, first, firstCount);
        if (second) { addTouch(record, pathClass, second, secondCount); }
    }, completion);
}

void driveSendTapSequence(const DriveTouchPoint *points, NSUInteger count, void (^completion)(NSError *)) {
    if (count < 2 || count % 2 != 0) {
        completion([NSError errorWithDomain:@"TaipoDrive" code:3
                                  userInfo:@{NSLocalizedDescriptionKey: @"Each tap needs a press and a lift"}]);
        return;
    }
    sendRecord(^(id record, Class pathClass) {
        for (NSUInteger index = 0; index < count; index += 2) {
            addTouch(record, pathClass, points + index, 2);
        }
    }, completion);
}
