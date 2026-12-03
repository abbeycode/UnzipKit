#import "UnzipKit.h"

#define UZK_STRINGIFY_INNER(value) #value
#define UZK_STRINGIFY(value) UZK_STRINGIFY_INNER(value)

double UnzipKitVersionNumber = UZK_BUILD_NUMBER;
const unsigned char UnzipKitVersionString[] = UZK_STRINGIFY(UZK_RELEASE_VERSION);
