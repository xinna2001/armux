#import "ObjCExceptionCatcher.h"

@implementation ObjCExceptionCatcher

+ (nullable NSString *)catchException:(void (NS_NOESCAPE ^)(void))block {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        NSString *name = exception.name ?: @"NSException";
        NSString *reason = exception.reason ?: @"unknown reason";
        return [NSString stringWithFormat:@"%@: %@", name, reason];
    } @catch (id unknownException) {
        return [NSString stringWithFormat:@"ObjectiveCException: %@", unknownException];
    }
}

@end
