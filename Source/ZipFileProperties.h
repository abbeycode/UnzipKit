#import <Foundation/Foundation.h>
#import <UnzipKit/UZKFileInfo.h>

NS_ASSUME_NONNULL_BEGIN

/// Options used when writing a file to an archive.
@interface ZipFileProperties : NSObject

/// The full path and filename of the archive entry.
@property (nonatomic, copy) NSString *fullFilePath;
/// Defaults to the library's default compression level.
@property (nonatomic) UZKCompressionMethod compressionMethod;
/// The CRC-32 checksum. Required for encrypted writes and calculated otherwise.
@property (nonatomic) NSUInteger crc;
/// Replaces an existing entry by default. Set to NO to append a duplicate.
@property (nonatomic) BOOL overwriteIfInArchive;
/// Overrides the archive password for this entry.
@property (nonatomic, copy, nullable) NSString *password;
/// POSIX permissions for the entry. Defaults to 0644.
@property (nonatomic) int16_t permissions;
/// The timestamp for the entry.
@property (nonatomic, copy, nullable) NSDate *timestamp;

- (instancetype)init:(NSString *)fullFilePath NS_SWIFT_NAME(init(_:)) NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
