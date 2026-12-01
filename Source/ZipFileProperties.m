#import "ZipFileProperties.h"

@implementation ZipFileProperties

- (instancetype)init:(NSString *)fullFilePath {
    self = [super init];
    if (self) {
        _fullFilePath = [fullFilePath copy];
        _compressionMethod = UZKCompressionMethodDefault;
        _overwriteIfInArchive = YES;
        _permissions = 0644;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:
            @"{ fullFilePath: %@, compressionMethod: %d, crc: %lX, overwriteIfInArchive: %@, "
             "password: %@, permissions: %@%o, timestamp: %@ }",
            self.fullFilePath, self.compressionMethod, (unsigned long)self.crc,
            self.overwriteIfInArchive ? @"true" : @"false",
            self.password ? @"<SPECIFIED>" : @"none",
            self.permissions < 0 ? @"-" : @"", (unsigned)abs(self.permissions),
            self.timestamp ? self.timestamp.description : @"none"];
}

@end
