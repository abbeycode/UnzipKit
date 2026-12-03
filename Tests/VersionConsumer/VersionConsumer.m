#import "VersionConsumer.h"
#import <UnzipKit/UnzipKit.h>

// Swift cannot import the unsized C array declared in UnzipKit's public header.
const char *linkedVersionString(void) {
    return (const char *)UnzipKitVersionString;
}

double linkedVersionNumber(void) {
    return UnzipKitVersionNumber;
}
