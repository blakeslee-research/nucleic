#import "include/NucleicExceptionGuard.h"

NSException *NUCCatchException(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
    } @catch (NSException *exception) {
        return exception;
    }
    return nil;
}
