#ifndef POCKETHUD_OBJC_EXCEPTION_CATCHER_H
#define POCKETHUD_OBJC_EXCEPTION_CATCHER_H

#import <Foundation/Foundation.h>
#include "../../common/phud_rfb_ard.h"

NS_ASSUME_NONNULL_BEGIN

/// Lightweight Objective-C `@try/@catch` boundary for AVAudioEngine / AUHAL operations.
/// Catches Objective-C `NSException`s (such as transient hardware sample-rate / channel-count races
/// during Bluetooth HFP or USB-C AR glasses hot-plug) so Swift can discard the broken engine instance
/// and rebuild cleanly on `audioQueue` instead of aborting with `SIGABRT`.
@interface ObjCExceptionCatcher : NSObject

+ (nullable NSString *)catchException:(void (NS_NOESCAPE ^)(void))block;

@end

NS_ASSUME_NONNULL_END

#endif /* POCKETHUD_OBJC_EXCEPTION_CATCHER_H */
