//
//  UZKFileInfo.m
//  UnzipKit
//
//

#import "UZKFileInfo_Private.h"

/**
 *  Define the file storage system in zip according to "version made by"
 *  These values are taken from the PKWARE zip zpec, section 4.4.2.1
 *
 *  https://www.pkware.com/documents/casestudies/APPNOTE.TXT)
 */
typedef NS_ENUM(NSUInteger, UZKZipOS) {
    UZKZipOSMSDOS = 0,
    UZKZipOSAmiga = 1,
    UZKZipOSOpenVMS = 2,
    UZKZipOSUnix = 3,
    UZKZipOSVMCMS = 4,
    UZKZipOSAtariST = 5,
    UZKZipOSOS2 = 6,
    UZKZipOSClassicMac = 7,
    UZKZipOSZSystem = 8,
    UZKZipOSCPM = 9,
    UZKZipOSWindowsNT = 10,
    UZKZipOSMVS = 11,
    UZKZipOSVSE = 12,
    UZKZipOSAcorn = 13,
    UZKZipOSVFAT = 14,
    UZKZipOSAlternateMVS = 15,
    UZKZipOSBeOS = 16,
    UZKZipOSTandem = 17,
    UZKZipOSOS400 = 18,
    UZKZipOSDarwinOSX = 19
};

/**
 * These are the UNIX file types, as defined in system headers. These values are reused by the ZIP
 * format's external file attributes (see especially Directory, Regular, SymLink)
 */
typedef NS_ENUM(ushort, UZKFileType) {
    UZKFileTypeNamedPipe = S_IFIFO,
    UZKFileTypeCharacterSpecial = S_IFCHR,
    UZKFileTypeDirectory = S_IFDIR,
    UZKFileTypeBlockSpecial = S_IFBLK,
    UZKFileTypeRegular = S_IFREG,
    UZKFileTypeSymLink = S_IFLNK,
    UZKFileTypeSocket = S_IFSOCK
};


@interface UZKFileInfo ()

@property (readwrite) tm_unz zipTMUDate;

@end


@implementation UZKFileInfo

@synthesize timestamp = _timestamp;



#pragma mark - Initialization


+ (instancetype) fileInfo:(unz_file_info64 *)fileInfo filename:(NSString *)filename {
    return [[UZKFileInfo alloc] initWithFileInfo:fileInfo filename:filename];
}

- (instancetype)initWithFileInfo:(unz_file_info64 *)fileInfo filename:(NSString *)filename
{
    if ((self = [super init])) {
        _filenameInZip = filename;
        BOOL hasDirectorySuffix = [filename hasSuffix:@"/"];
        _filename = hasDirectorySuffix ? [filename substringToIndex:filename.length - 1] : filename;
        _uncompressedSize = fileInfo->uncompressed_size;
        _compressedSize = fileInfo->compressed_size;
        _zipTMUDate = fileInfo->tmu_date;
        _CRC = fileInfo->crc;
        _isEncryptedWithPassword = (fileInfo->flag & 1) != 0;
        _isDirectory = hasDirectorySuffix || [UZKFileInfo itemIsDirectory:fileInfo];
        _isSymbolicLink = [UZKFileInfo itemIsSymbolicLink:fileInfo];
        
        _compressionMethod = [self readCompressionMethod:fileInfo->compression_method
                                                    flag:fileInfo->flag];
        
        uLong permissions = [UZKFileInfo itemPermissions:fileInfo];
        _posixPermissions = permissions ? permissions : 0644U;
    }
    return self;
}



#pragma mark - Properties


- (NSDate *)timestamp {
    if (!_timestamp) {
        _timestamp = [self readDate:self.zipTMUDate];
    }
    
    return _timestamp;
}



#pragma mark - Private Class Methods


+ (UZKZipOS)itemOS:(unz_file_info64 *)fileInfo {
    return (UZKZipOS)(fileInfo->version >> 8);
}

+ (UZKFileType)itemFileType:(unz_file_info64 *)fileInfo {
    return (UZKFileType)(S_IFMT & (fileInfo->external_fa >> 16));
}

+ (uLong)itemPermissions:(unz_file_info64 *)fileInfo {
    uLong permissionsMask = S_IRWXU | S_IRWXG | S_IRWXO;
    return permissionsMask & (fileInfo->external_fa >> 16);
}

+ (BOOL)itemIsDOSDirectory:(unz_file_info64 *)fileInfo {
    return 0x01 & (fileInfo->external_fa >> 4);
}

+ (BOOL)itemIsDirectory:(unz_file_info64 *)fileInfo {
    UZKZipOS itemOS = [UZKFileInfo itemOS:fileInfo];
    if (itemOS == UZKZipOSMSDOS || itemOS == UZKZipOSWindowsNT) {
        return [UZKFileInfo itemIsDOSDirectory:fileInfo];
    }
    
    return [UZKFileInfo itemFileType:fileInfo] == UZKFileTypeDirectory;
}

+ (BOOL)itemIsSymbolicLink:(unz_file_info64 *)fileInfo {
    return [UZKFileInfo itemFileType:fileInfo] == UZKFileTypeSymLink;
}



#pragma mark - Private Methods


- (UZKCompressionMethod)readCompressionMethod:(uLong)compressionMethod
                                         flag:(uLong)flag
{
    UZKCompressionMethod level = UZKCompressionMethodNone;
    if (compressionMethod != 0) {
        switch ((flag & 0x6) / 2) {
            case 0:
                level = UZKCompressionMethodDefault;
                break;
                
            case 1:
                level = UZKCompressionMethodBest;
                break;
                
            default:
                level = UZKCompressionMethodFastest;
                break;
        }
    }
    
    return level;
}

- (NSDate *)readDate:(tm_unz)date
{
    NSDateComponents *components = [[NSDateComponents alloc] init];
    components.day    = date.tm_mday;
    components.month  = date.tm_mon + 1;
    components.year   = date.tm_year;
    components.hour   = date.tm_hour;
    components.minute = date.tm_min;
    components.second = date.tm_sec;
    NSCalendar *calendar = [NSCalendar currentCalendar];
    
    return [calendar dateFromComponents:components];
}

@end
