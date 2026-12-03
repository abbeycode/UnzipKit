//
//  UZKArchive.m
//  UnzipKit
//
//

#import "UZKArchive.h"

#import "zip.h"

#import "UZKFileInfo_Private.h"
#import "UnzipKitMacros.h"


NSString *UZKErrorDomain = @"UZKErrorDomain";

#define FILE_IN_ZIP_MAX_NAME_LENGTH (512)


typedef NS_ENUM(NSUInteger, UZKFileMode) {
    UZKFileModeUnassigned = -1,
    UZKFileModeUnzip = 0,
    UZKFileModeCreate,
    UZKFileModeAppend
};

static NSBundle *resourcesBundle = nil;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundef"
#if UNIFIED_LOGGING_SUPPORTED
os_log_t unzipkit_log;
BOOL unzipkitIsAtLeast10_13SDK;
#endif
#pragma clang diagnostic pop


static NSString *volumeNameForURL(NSURL *url) {

    if (!url.isFileURL) {
        return nil;
    }

    NSError *error = nil;
    NSString *result = nil;

    [url getResourceValue:&result forKey:NSURLVolumeNameKey error:&error];

    if (!result && error) {
        UZKLogError("Error retrieving volume name of %{public}@: %{public}@", url.path, error);
    }

    return result;
}

@class UZKArchiveAccess;

@interface UZKArchive ()

- (instancetype)init NS_UNAVAILABLE;

- (instancetype)initWithFile:(NSURL *)fileURL password:(NSString*)password error:(NSError * __autoreleasing*)error
#if (TARGET_OS_IPHONE && __IPHONE_OS_VERSION_MIN_REQUIRED > __IPHONE_7_0) || MAC_OS_X_VERSION_MIN_REQUIRED > MAC_OS_X_VERSION_10_9
NS_DESIGNATED_INITIALIZER
#endif
;

@property (strong) NSData *fileBookmark;
@property (strong) NSURL *fallbackURL;

@property (assign) NSInteger openCount;

@property (assign) UZKFileMode mode;
@property (assign) zipFile zipFile;
@property (assign) unzFile unzFile;
@property (strong) NSDictionary *archiveContents;
// Read and written under accessCondition.
@property (nonatomic, weak) UZKArchiveAccess *currentAccess;

@end

// Only pending and active operations are registered. The path identifies an archive
// during creation or replacement, when its file identifier can change.
@interface UZKArchiveAccess : NSObject
@property (nonatomic, readonly) UZKArchive *archive;
@property (nonatomic, readonly) NSThread *thread;
@property (nonatomic, readonly) BOOL writing;
@property (nonatomic) BOOL active;
@property (nonatomic, readonly) NSString *path;
@property (nonatomic, readonly) NSURL *fileURL;
@property (nonatomic, readonly) id<NSObject> directoryIdentifier;
@property (nonatomic, strong) id<NSObject> fileIdentifier;
@property (nonatomic, copy) NSString *commentWhileWriting;
@property (nonatomic) BOOL commentEdited;
@end

static id<NSObject> fileIdentifierAtURL(NSURL *url) {
    // NSURL caches resource values. Query a fresh URL after a ZIP is replaced.
    NSString *path = url.path;
    NSURL *file = path ? [NSURL fileURLWithPath:path isDirectory:NO] : nil;
    id identifier = nil;
    [file getResourceValue:&identifier forKey:NSURLFileResourceIdentifierKey error:nil];
    return identifier;
}

@implementation UZKArchiveAccess

- (instancetype)initWithArchive:(UZKArchive *)archive writing:(BOOL)writing {
    if ((self = [super init])) {
        _archive = archive;
        _thread = NSThread.currentThread;
        _writing = writing;

        NSURL *archiveURL = archive.fileURL;
        NSURL *url = (archiveURL ? archiveURL : archive.fallbackURL).URLByResolvingSymlinksInPath;
        NSURL *directory = url.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath;
        NSString *name = url.lastPathComponent;
        _path = name ? [directory.path stringByAppendingPathComponent:name] : url.path;
        NSArray *keys = @[NSURLFileResourceIdentifierKey, NSURLVolumeSupportsCaseSensitiveNamesKey];
        NSDictionary<NSURLResourceKey, id<NSObject>> *values = [directory resourceValuesForKeys:keys error:nil];
        id<NSObject> identifier = values[NSURLFileResourceIdentifierKey];
        if (identifier != NSNull.null) _directoryIdentifier = identifier;
        if ([values[NSURLVolumeSupportsCaseSensitiveNamesKey] isEqual:@NO]) {
            _path = [_path stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:nil];
        }
        _fileURL = archiveURL ? url : nil;
    }
    return self;
}

- (BOOL)usesSameFileAs:(UZKArchiveAccess *)other {
    if (self.archive == other.archive || [self.path isEqualToString:other.path]) return YES;
    if (!self.fileIdentifier) return NO;
    // A hard link can see the new inode before its writer finishes bookmarking it.
    id<NSObject> identifier = other.fileIdentifier;
    if (!identifier) identifier = fileIdentifierAtURL(other.fileURL);
    return [self.fileIdentifier isEqual:identifier];
}

// Conflicting operations run in arrival order. A nested read already holds
// the file and must be able to finish ahead of a writer waiting for it.
- (BOOL)mustWaitIn:(NSArray<UZKArchiveAccess *> *)requests nestedRead:(BOOL)nestedRead {
    BOOL earlier = YES;
    for (UZKArchiveAccess *other in requests) {
        if (other == self) {
            earlier = NO;
            continue;
        }
        if (!other.active && (!earlier || nestedRead)) continue;
        // One instance shares a MiniZip cursor. Separate instances can read concurrently.
        if (other.archive == self.archive) return YES;
        if (self.writing || other.writing) {
            if ([self usesSameFileAs:other]) return YES;
            // Until the first file exists, let the filesystem decide which names alias.
            if (!self.fileIdentifier && !other.fileIdentifier &&
                [self.directoryIdentifier isEqual:other.directoryIdentifier]) return YES;
        }
    }
    return NO;
}

@end

static NSCondition *accessCondition;
static NSMutableArray<UZKArchiveAccess *> *accessRequests;

@implementation UZKArchive


#pragma mark - Initializers

+ (void)initialize {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        accessCondition = [[NSCondition alloc] init];
        accessRequests = [NSMutableArray array];
#ifdef SWIFTPM_MODULE_BUNDLE
        resourcesBundle = SWIFTPM_MODULE_BUNDLE;
#else
        NSBundle *frameworkBundle = [NSBundle bundleForClass:UZKArchive.class];
        NSURL *resourcesURL = [frameworkBundle URLForResource:@"UnzipKitResources" withExtension:@"bundle"];
        NSBundle *mainBundle = [NSBundle mainBundle];
        if (!resourcesURL) {
            resourcesURL = [mainBundle URLForResource:@"UnzipKitResources" withExtension:@"bundle"];
        }
        
        resourcesBundle = (resourcesURL
                      ? [NSBundle bundleWithURL:resourcesURL]
                      : mainBundle);
#endif
        
        UZKLogInit();
    });
}

- (instancetype)init {
    NSAssert(NO, @"Do not use -init. Use one of the -initWithPath or -initWithURL variants", nil);
    @throw nil;
}

- (instancetype)initWithPath:(NSString *)filePath error:(NSError * __autoreleasing*)error
{
    return [self initWithFile:[NSURL fileURLWithPath:filePath] error:error];
}

- (instancetype)initWithURL:(NSURL *)fileURL error:(NSError * __autoreleasing*)error
{
    return [self initWithFile:fileURL error:error];
}

- (instancetype)initWithPath:(NSString *)filePath password:(NSString *)password error:(NSError * __autoreleasing*)error
{
    return [self initWithFile:[NSURL fileURLWithPath:filePath]
                     password:password
                        error:error];
}

- (instancetype)initWithURL:(NSURL *)fileURL password:(NSString *)password error:(NSError * __autoreleasing*)error
{
    return [self initWithFile:fileURL password:password error:error];
}

- (instancetype)initWithFile:(NSURL *)fileURL error:(NSError * __autoreleasing*)error
{
    return [self initWithFile:fileURL password:nil error:error];
}

- (instancetype)initWithFile:(NSURL *)fileURL password:(NSString*)password error:(NSError * __autoreleasing*)error
{
    if ((self = [super init])) {
        UZKCreateActivity("Init Archive");
        
        if (!fileURL) {
            UZKLogError("Nil fileURL passed to UZKArchive initializer");
            return nil;
        }
        
        UZKLogInfo("Initializing archive with URL %{public}@, path %{public}@, password %{public}@", fileURL, fileURL.path, [password length] != 0 ? @"given" : @"not given");
        
        if ([fileURL checkResourceIsReachableAndReturnError:NULL]) {
            NSError *bookmarkError = nil;
            if (![self storeFileBookmark:fileURL error:&bookmarkError]) {
                UZKLogError("Error creating bookmark to ZIP archive: %{public}@", bookmarkError);
                
                if (error) {
                    *error = bookmarkError;
                }
                
                return nil;
            }
        } else {
            UZKLogInfo("URL %{public}@ doesn't yet exist", fileURL);
        }

        UZKLogDebug("Initializing private fields");

        _openCount = 0;
        _mode = UZKFileModeUnassigned;
        
        _fallbackURL = fileURL;
        _password = password;
    }
    
    return self;
}



#pragma mark - Properties


- (NSURL *)fileURL
{
    UZKCreateActivity("Read Archive URL");

    NSError *checkExistsError = nil;

    if (!self.fileBookmark
        || (self.fallbackURL && [self.fallbackURL checkResourceIsReachableAndReturnError:&checkExistsError]))
    {
		UZKLogDebug("checkResourceIsReachableAndReturnError returned false with error: %{public}@", checkExistsError);
        UZKLogInfo("Returning fallback URL for archive");
        return self.fallbackURL;
    }
    
    UZKLogInfo("Resolving archive bookmark (base64):\n%{public}@", [self.fileBookmark base64EncodedStringWithOptions:NSDataBase64Encoding64CharacterLineLength]);
    
    BOOL bookmarkIsStale = NO;
    NSError *error = nil;
    
    NSURL *result = [NSURL URLByResolvingBookmarkData:self.fileBookmark
                                              options:(NSURLBookmarkResolutionOptions)0
                                        relativeToURL:nil
                                  bookmarkDataIsStale:&bookmarkIsStale
                                                error:&error];
    
    
    if (!result) {
        UZKLogFault("Error resolving bookmark to ZIP archive: %{public}@", error);
        return nil;
    }
    
    UZKLogDebug("Resolved bookmark. URL: %{public}@, isStale: %{public}@", result, bookmarkIsStale ? @"YES" : @"NO");

    if (bookmarkIsStale) {
        UZKLogDebug("Refreshing stale bookmark");
        self.fallbackURL = result;
        
        if (![self storeFileBookmark:result
                               error:&error]) {
            UZKLogFault("Error creating fresh bookmark to ZIP archive: %{public}@", error);
        }
    }
    
    return result;
}

- (NSString *)filename
{
    UZKCreateActivity("Read Archive Filename");
    
    NSURL *url = self.fileURL;
    
    if (!url) {
        return nil;
    }
    
    return url.path;
}

- (NSString *)comment
{
    UZKCreateActivity("Read Archive Comment");
    UZKArchiveAccess *access = self.accessOnCurrentThread;
    if (access.writing) {
        return access.commentWhileWriting;
    }
    __block NSString *comment = nil;
    [self performFileAccessForWriting:NO error:nil action:^BOOL(NSError **error) {
        comment = [self readGlobalComment];
        return YES;
    }];
    return comment;
}

- (void)setComment:(NSString *)comment
{
    UZKCreateActivity("Write Archive Comment");

    UZKArchiveAccess *access = self.accessOnCurrentThread;
    if (access.writing && self.zipFile) {
        access.commentWhileWriting = comment;
        access.commentEdited = YES;
        return;
    }
    
    NSError *error = nil;
    BOOL success = [self performFileAccessForWriting:YES error:&error action:^BOOL(NSError **writeError) {
        return [self performActionWithArchiveOpen:nil inMode:UZKFileModeAppend
                                          comment:comment ? comment : @"" error:writeError];
    }];

    if (!success) {
        UZKLogError("Failed to write comment to archive: %{public}@", error);
    }
}



#pragma mark - Zip file detection


+ (BOOL)pathIsAZip:(NSString *)filePath
{
    UZKCreateActivity("Determining File Type (Path)");
    
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:filePath];
    
    if (!handle) {
        UZKLogError("No file handle returned for path: %{public}@", filePath);
        return NO;
    }
    
    @try {
        NSData *fileData = [handle readDataOfLength:4];
        
        if (fileData.length < 4) {
            UZKLogDebug("File is not a ZIP. Less than 4 bytes of data");
            return NO;
        }
        
        const unsigned char *dataBytes = (const unsigned char *)fileData.bytes;

        // First two bytes must equal 'PK'
        if (dataBytes[0] != 0x50 || dataBytes[1] != 0x4b) {
            UZKLogDebug("File is not a ZIP. First two bytes are not PK");
            return NO;
        }
        
        // Check for standard Zip
        if (dataBytes[2] == 0x03 &&
            dataBytes[3] == 0x04) {
            UZKLogDebug("File is a standard ZIP");
            return YES;
        }
        
        // Check for empty Zip
        if (dataBytes[2] == 0x05 &&
            dataBytes[3] == 0x06) {
            UZKLogDebug("File is an empty ZIP");
            return YES;
        }
        
        // Check for spanning Zip
        if (dataBytes[2] == 0x07 &&
            dataBytes[3] == 0x08) {
            UZKLogDebug("File is a spanning ZIP");
            return YES;
        }

        UZKLogDebug("File is not a ZIP. Unknown contents in 3rd and 4th bytes (%02X %02X)", dataBytes[2], dataBytes[3]);
    }
    @catch (NSException *e) {
        UZKLogError("Error checking if %{public}@ is a Zip archive: %{public}@", filePath, e);
    }
    @finally {
        [handle closeFile];
    }
    
    return NO;
}

+ (BOOL)urlIsAZip:(NSURL *)fileURL
{
    UZKCreateActivity("Determining File Type (URL)");
    
    if (!fileURL || !fileURL.path) {
        UZKLogDebug("File is not a ZIP: nil URL or path");
        return NO;
    }
    
    return [UZKArchive pathIsAZip:(NSString* _Nonnull)fileURL.path];
}



#pragma mark - Read Methods


- (NSArray<NSString*> *)listFilenames:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Listing Filenames");
    
    NSArray *zipInfos = [self listFileInfo:error];
    
    if (!zipInfos) {
        UZKLogDebug("No file info returned");
        return nil;
    }
    
    return (NSArray* _Nonnull)[zipInfos valueForKeyPath:@"filename"];
}

- (NSArray<UZKFileInfo*> *)listFileInfo:(NSError * __autoreleasing*)error
{
    __block NSArray<UZKFileInfo *> *files = nil;
    [self performFileAccessForWriting:NO error:error action:^BOOL(NSError **readError) {
        files = [self readFileInfo:readError];
        return files != nil;
    }];
    return files;
}

- (NSArray<UZKFileInfo *> *)readFileInfo:(NSError * __autoreleasing *)error
{
    UZKCreateActivity("Listing File Info");
    
    if (error) {
        *error = nil;
    }
    
    NSError *checkExistsError = nil;
    if (!self.unzFile && ![self.reservedFileURL checkResourceIsReachableAndReturnError:&checkExistsError]) {
        UZKLogError("File %{public}@ doesn't exist: %{public}@", self.reservedFileURL, checkExistsError);
        return @[];
    }
    
    NSError *unzipError;
    
    __weak UZKArchive *welf = self;
    NSMutableArray *zipInfos = [NSMutableArray array];
    
    BOOL success = [self performActionWithArchiveOpen:^(NSError * __autoreleasing*innerError) {
        UZKCreateActivity("Finding File Info Items");
        
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting listFileInfo:error: action");
            return;
        }

        UZKLogInfo("Getting global info...");
        unzGoToNextFile(sself.unzFile);
        
        unz_global_info gi;
        int err = unzGetGlobalInfo(sself.unzFile, &gi);
        if (err != UNZ_OK) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting global info (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                err];
            UZKLogError("UZKErrorCodeArchiveNotFound: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeArchiveNotFound
                        detail:detail];
            return;
        }
        
        NSUInteger fileCount = gi.number_entry;
        UZKLogDebug("fileCount: %lu", (unsigned long)fileCount);

        UZKLogInfo("Going to first file...");
        err = unzGoToFirstFile(sself.unzFile);
        
        if (err != UNZ_OK) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error going to first file in archive (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                err];
            UZKLogError("UZKErrorCodeFileNavigationError: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeFileNavigationError
                        detail:detail];
            return;
        }
        
        for (NSUInteger i = 0; i < fileCount; i++) {
            UZKLogDebug("Iterating through file info (iteration #%lu)", (unsigned long)i+1);
            UZKFileInfo *info = [sself currentFileInZipInfo:innerError];
            
            if (info) {
                UZKLogDebug("Info found: %{public}@", info.filename);
                [zipInfos addObject:info];
            } else {
                UZKLogDebug("Info not found");
                return;
            }
            
            UZKLogDebug("Going to next file...");
            err = unzGoToNextFile(sself.unzFile);
            if (err == UNZ_END_OF_LIST_OF_FILE) {
                UZKLogInfo("End of file found");
                return;
            }
            
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error navigating to next file (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    err];
                UZKLogError("UZKErrorCodeFileNavigationError: %{public}@", detail);
                [sself assignError:innerError code:UZKErrorCodeFileNavigationError
                            detail:detail];
                return;
            }
        }
    } inMode:UZKFileModeUnzip comment:nil error:&unzipError];
    
    if (!success) {
        if (error) {
            *error = unzipError;
        }
        
        return nil;
    }
    
    return [zipInfos copy];
}

- (BOOL)extractFilesTo:(NSString *)destinationDirectory
             overwrite:(BOOL)overwrite
                 error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Extracting Files to Directory");
    
    __weak UZKArchive *welf = self;
    NSError *extractError = nil;
    
    BOOL success = [self performReadAction:^(NSError * __autoreleasing*innerError) {
        UZKCreateActivity("Performing Extraction");
        
        NSError *strongError = nil;
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting extractFilesTo:overwrite:error: action");
            return;
        }

        NSArray *fileInfo = [sself readFileInfo:innerError];
        if (!fileInfo) return;

        NSFileManager *fm = [[NSFileManager alloc] init];

        NSNumber *totalSize = [fileInfo valueForKeyPath:@"@sum.uncompressedSize"];
        UZKLogDebug("totalSize: %lld", totalSize.longLongValue);
        __block long long bytesDecompressed = 0;

        NSProgress *progress = [self beginProgressOperation:totalSize.longLongValue];
        progress.kind = NSProgressKindFile;

        @try {
            for (UZKFileInfo *info in fileInfo) {
                UZKLogDebug("Extracting %{public}@ to disk", info.filename);

                NSURL *deflatedDirectoryURL = [NSURL fileURLWithPath:destinationDirectory];
                NSURL *deflatedFileURL = [deflatedDirectoryURL URLByAppendingPathComponent:info.filename];
                [progress setUserInfoObject:deflatedFileURL
                                     forKey:NSProgressFileURLKey];
                [progress setUserInfoObject:info
                                     forKey:UZKProgressInfoKeyFileInfoExtracting];

                if (progress.isCancelled) {
                    NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error locating file '%@' in archive", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                        info.filename];
                    UZKLogError("Halted file extraction due to user cancellation: %{public}@", detail);
                    [sself assignError:&strongError code:UZKErrorCodeUserCancelled
                                detail:detail];
                    return;
                }
                
                @autoreleasepool {
                    if (![self locateFileInZip:info.filenameInZip error:&strongError]) {
                        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error locating file '%@' in archive", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                            info.filename];
                        UZKLogError("UZKErrorCodeFileNotFoundInArchive: %{public}@", detail);
                        [sself assignError:&strongError code:UZKErrorCodeFileNotFoundInArchive
                                    detail:detail];
                        return;
                    }
                    
                    NSString *extractPath = [destinationDirectory stringByAppendingPathComponent:info.filename];
                    UZKLogDebug("Extracting to %{public}@", extractPath);
                    if ([fm fileExistsAtPath:extractPath] && !overwrite) {
                        UZKLogDebug("File exists and overwrite==NO. Skipping file");
                        return;
                    }
                    
                    NSString *extractDir = (info.isDirectory
                                            ? extractPath
                                            : extractPath.stringByDeletingLastPathComponent);
                    if (![fm fileExistsAtPath:extractDir]) {
                        UZKLogDebug("Creating directories for path %{public}@", extractDir);
                        NSError *createDirError = nil;
                        BOOL directoriesCreated = [fm createDirectoryAtPath:extractDir
                                                withIntermediateDirectories:YES
                                                                 attributes:nil
                                                                      error:&createDirError];
                        if (!directoriesCreated) {
                            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to create destination directory %@: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                                extractDir, createDirError.localizedDescription];
                            UZKLogError("UZKErrorCodeOutputError: %{public}@", detail);
                            [sself assignError:&strongError code:UZKErrorCodeOutputError
                                        detail:detail];
                            return;
                        }
                    }
                    
                    if (info.isDirectory) {
                        UZKLogDebug("Created empty directory");
                        continue;
                    }
                    
                    NSString *path = deflatedFileURL.path;
                    
                    UZKLogDebug("Creating empty file at path %{public}@", path);
                    BOOL createSuccess = [fm createFileAtPath:path
                                                     contents:nil
                                                   attributes:nil];

                    if (!createSuccess) {
                        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error creating current file (%@) '%@'", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                            strongError, info.filename];
                        UZKLogError("UZKErrorCodeOutputError: %{public}@", detail);
                        [sself assignError:&strongError code:UZKErrorCodeOutputError
                                    detail:detail];
                        return;
                    }
                                        
                    UZKLogDebug("Opening file handle for URL %{public}@", deflatedFileURL);
                    NSFileHandle *deflatedFileHandle = [NSFileHandle fileHandleForWritingToURL:deflatedFileURL
                                                                                         error:&strongError];

                    
                    if (!deflatedFileHandle) {
                        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error writing to file: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                            deflatedFileURL];
                        UZKLogError("UZKErrorCodeOutputError: %{public}@", detail);
                        [sself assignError:&strongError code:UZKErrorCodeOutputError
                                    detail:detail];
                        return;
                    }
                    
                    [progress becomeCurrentWithPendingUnitCount:info.uncompressedSize];
                    
                    UZKLogDebug("Extracting buffered data");
                    BOOL extractSuccess = [sself extractBufferedDataFromFile:info.filenameInZip
                                                                       error:&strongError
                                                                      action:
                                           ^(NSData *dataChunk, CGFloat percentDecompressed) {
                                               UZKLogDebug("Writing data chunk of size %lu (%lld total so far)", (unsigned long)dataChunk.length, bytesDecompressed);
                                               bytesDecompressed += dataChunk.length;
                                               [deflatedFileHandle writeData:dataChunk];
                                           }];
                    
                    [progress resignCurrent];

                    UZKLogDebug("Closing file handle");
                    [deflatedFileHandle closeFile];
                    
                    // Restore the timestamp and permission attributes of the file
                    NSDictionary* attribs = @{NSFileModificationDate: info.timestamp,
                                              NSFilePosixPermissions: @(info.posixPermissions)};
                    [[NSFileManager defaultManager] setAttributes:attribs ofItemAtPath:path error:nil];
                    
                    if (!extractSuccess) {
                        UZKLogError("Error extracting file (%ld): %{public}@", (long)strongError.code, strongError.localizedDescription);
                        
                        UZKLogInfo("Cleaning up target directory after failure: %{public}@", deflatedFileURL);
                        // Remove the directory we were going to unzip to if it fails.
                        [fm removeItemAtURL:deflatedDirectoryURL
                                      error:nil];
                        return;
                    }
                }
            }
        }
        @finally {
            if (strongError && innerError) {
                *innerError = strongError;
            }
        }
    } error:&extractError];
    
    if (error) {
        *error = extractError ? extractError : nil;
    }

    return success;
}

- (nullable NSData *)extractData:(UZKFileInfo *)fileInfo
                           error:(NSError * __autoreleasing*)error
{
    return [self extractDataFromFile:fileInfo.filenameInZip
                               error:error];
}

- (nullable NSData *)extractDataFromFile:(NSString *)filePath
                                   error:(NSError * __autoreleasing *)error
{
    UZKCreateActivity("Extracting Data from File");
    
    NSMutableData *result = [NSMutableData data];
    
    UZKLogInfo("Extracting buffered data from file %{public}@", filePath);
    
    NSError *extractError = nil;
    BOOL success = [self extractBufferedDataFromFile:filePath
                                               error:&extractError
                                              action:^(NSData *dataChunk, CGFloat percentDecompressed) {
                                                  UZKLogDebug("Appending data chunk of size %lu (%.3f%% complete)", (unsigned long)dataChunk.length, (double)percentDecompressed * 100);
                                                  [result appendData:dataChunk];
                                              }];
    
    if (success) {
        return [NSData dataWithData:result];
    }

    UZKLogError("Error extracting file (%ld): %{public}@", (long)extractError.code, extractError.localizedDescription);

    if (error) {
        *error = extractError;
    }
    
    return nil;
}

- (BOOL)performOnFilesInArchive:(void (^)(UZKFileInfo *, BOOL *))action
                          error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Performing Action on Each File");
    
    return [self performReadAction:^(NSError **innerError) {
        UZKCreateActivity("Iterating Each File Info");
        NSArray *fileInfo = [self readFileInfo:innerError];
        if (!fileInfo) return;

        NSProgress *progress = [self beginProgressOperation:fileInfo.count];
        NSArray *sortedFileInfo = [fileInfo sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"filename" ascending:YES]]];
        BOOL stop = NO;

        for (UZKFileInfo *info in sortedFileInfo) {
            if (progress.isCancelled) {
                UZKLogInfo("File info iteration was cancelled");
                break;
            }
            UZKLogDebug("Performing action on %{public}@", info.filename);
            action(info, &stop);
            progress.completedUnitCount += 1;

            if (stop) {
                UZKLogInfo("Action dictated an early stop");
                progress.completedUnitCount = progress.totalUnitCount;
                break;
            }
        }
        if (progress.isCancelled) {
            NSString *detail = NSLocalizedStringFromTableInBundle(@"User cancelled operation", @"UnzipKit", resourcesBundle, @"Detailed error string");
            [self assignError:innerError code:UZKErrorCodeUserCancelled detail:detail];
        }
    } error:error];
}

- (BOOL)performOnDataInArchive:(void (^)(UZKFileInfo *, NSData *, BOOL *))action
                         error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Performing Action on Each File's Data");
    
    __weak UZKArchive *welf = self;

    return [self performOnFilesInArchive:^(UZKFileInfo *fileInfo, BOOL *stop) {
        UZKLogInfo("Locating file %{public}@", fileInfo.filename);
        
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting performOnDataInArchive:error: action");
            return;
        }

        if (![sself locateFileInZip:fileInfo.filenameInZip error:error]) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to locate '%@' in archive during-perform on-data operation", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                fileInfo.filename];
            UZKLogError("UZKErrorCodeFileNotFoundInArchive: %{public}@", detail);
            [sself assignError:error code:UZKErrorCodeFileNotFoundInArchive
                        detail:detail];
            return;
        }
        
        UZKLogInfo("Reading file from archive");
        
        NSData *fileData = [sself readFile:fileInfo.filename
                                    length:fileInfo.uncompressedSize
                                     error:error];
        
        if (!fileData) {
            UZKLogError("Error reading file %{public}@ in archive", fileInfo.filename);
            return;
        }
        
        UZKLogInfo("Performing action on file data");
        action(fileInfo, fileData, stop);
    } error:error];
}

- (BOOL)extractBufferedDataFromFile:(NSString *)filePath
                              error:(NSError * __autoreleasing*)error
                             action:(void (^)(NSData *, CGFloat))action
{
    UZKCreateActivity("Extracting Data into Buffer");
    
    NSProgress *progress = [self beginProgressOperation:0];
    
    __weak UZKArchive *welf = self;
    NSUInteger bufferSize = 1024 * 256; // 256 kb, arbitrary
    
    BOOL success = [self performReadAction:^(NSError * __autoreleasing*innerError) {
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting extractBufferedDataFromFile:error:action: action");
            return;
        }

        if (![sself locateFileInZip:filePath error:innerError]) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to locate '%@' in archive during buffered read", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                filePath];
            UZKLogError("UZKErrorCodeFileNotFoundInArchive: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeFileNotFoundInArchive
                        detail:detail];
            return;
        }
        
        UZKLogInfo("Getting file info");
        UZKFileInfo *info = [sself currentFileInZipInfo:innerError];
        
        if (!info) {
            UZKLogError("Failed to get info of file %{public}@ in archive", filePath);
            return;
        }
        
        progress.totalUnitCount = info.uncompressedSize;

        UZKLogInfo("Opening file");
        if (![sself openFile:innerError]) {
            UZKLogError("Failed to open file %{public}@ in archive", filePath);
            return;
        }
        
        long long bytesDecompressed = 0;
        
        NSError *strongInnerError = nil;
        
        for (;;)
        {
            if (progress.isCancelled) {
                UZKLogInfo("Buffered data read cancelled");
                return;
            }
            
            @autoreleasepool {
                UZKLogDebug("Reading file data");
                NSMutableData *data = [NSMutableData dataWithLength:bufferSize];
                int bytesRead = unzReadCurrentFile(sself.unzFile, data.mutableBytes, (unsigned)bufferSize);
                
                if (bytesRead < 0) {
                    NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to read file %@ in zip", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                        info.filename];
                    UZKLogError("Error reading data (code %d): %{public}@", bytesRead, detail);
                    [sself assignError:&strongInnerError code:bytesRead
                                detail:detail];
                    break;
                }
                else if (bytesRead == 0) {
                    UZKLogDebug("Done reading file");
                    break;
                }
                
                UZKLogDebug("bytesRead: %{iec-bytes}d (%d bytes)", bytesRead, bytesRead);

                data.length = bytesRead;
                bytesDecompressed += bytesRead;
                
                if (action) {
                    UZKLogDebug("Performing action on chunk of data");
                    action([data copy], bytesDecompressed / (CGFloat)info.uncompressedSize);
                }
                
                progress.completedUnitCount = bytesDecompressed;
            }
        }
        
        if (innerError && strongInnerError) {
            *innerError = strongInnerError;
            return;
        }
        
        UZKLogInfo("Closing file...");
        int err = unzCloseCurrentFile(sself.unzFile);
        if (err != UNZ_OK) {
            if (err == UZKErrorCodeCRCError) {
                err = UZKErrorCodeInvalidPassword;
            }
            
            NSString *detail = NSLocalizedStringFromTableInBundle(@"Error closing current file during buffered read", @"UnzipKit", resourcesBundle, @"Detailed error string");
            UZKLogError("Error closing file (code %d): %{public}@", err, detail);
            [sself assignError:innerError code:err
                        detail:detail];
            return;
        }
        
    } error:error];
    
    if (progress.isCancelled) {
        UZKLogError("User cancelled data extraction");
        NSString *detail = NSLocalizedStringFromTableInBundle(@"User cancelled data read", @"UnzipKit", resourcesBundle, @"Detailed error string");
        [self assignError:error code:UZKErrorCodeUserCancelled
                   detail:detail];
        return NO;
    }
    
    return success;
}

- (BOOL)isPasswordProtected
{
    UZKCreateActivity("Checking Password Protection");
    
    NSError *error = nil;
    NSArray *fileInfos = [self listFileInfo:&error];
    
    if (error) {
        UZKLogError("Error checking whether file is password protected: %{public}@", error);
        return NO;
    }
    
    for (UZKFileInfo *fileInfo in fileInfos) {
        if (fileInfo.isEncryptedWithPassword) {
            UZKLogDebug("File %{public}@ is encrypted. Not checking any others", fileInfo.filename);
            return YES;
        }

        UZKLogDebug("File %{public}@ is NOT encrypted. Checking remaining files", fileInfo.filename);
    }
    
    return NO;
}

- (BOOL)validatePassword
{
    return [self performFileAccessForWriting:NO error:nil action:^BOOL(NSError **error) {
        return [self validatePasswordAgainstContents];
    }];
}

- (BOOL)validatePasswordAgainstContents
{
    UZKCreateActivity("Validating Password");
    
    if (!self.isPasswordProtected) {
        UZKLogInfo("Archive is not password protected. There is no password to validate");
        return YES;
    }
    
    NSError *error = nil;
    NSArray *fileInfos = [self listFileInfo:&error];
    
    if (error) {
        UZKLogError("Error checking whether file is password protected: %{public}@", error);
        return NO;
    }
    
    if (!fileInfos || fileInfos.count == 0) {
        UZKLogInfo("There are no files in the archive");
        return NO;
    }
    
    UZKFileInfo *smallest = nil;
    for (UZKFileInfo *info in fileInfos) {
        if (info.isEncryptedWithPassword && (!smallest || info.uncompressedSize < smallest.uncompressedSize)) {
            smallest = info;
        }
    }
    if (!smallest) {
        return NO;
    }

    UZKLogDebug("Validating password with encrypted entry: %{public}@", smallest.filename);
    
    NSData *smallestData = [self extractData:smallest error:&error];
    
    if (error || !smallestData || smallestData.length != smallest.uncompressedSize) {
        UZKLogInfo("Error while checking password: %{public}@", error);
        return NO;
    }
    
    return YES;
}

- (BOOL)checkDataIntegrity
{
    return [self checkDataIntegrityOfFile:(NSString * _Nonnull)nil];
}

- (BOOL)checkDataIntegrityOfFile:(NSString *)filePath
{
    UZKCreateActivity("Checking data integrity");
    
    UZKLogInfo("Checking integrity of %{public}@", filePath ? filePath : @"all files in archive");
    
    NSError *performOnDataError = nil;
    __block BOOL dataIsValid = NO;
    
    BOOL success = [self performOnDataInArchive:
     ^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
         // Only set this once we've reached this point, validating the archive's structures
         dataIsValid = YES;
         
         if (filePath && ![filePath isEqualToString:fileInfo.filename] && ![filePath isEqualToString:fileInfo.filenameInZip]) {
             UZKLogDebug("Skipping '%{public}@' != %{public}@", fileInfo.filename, filePath);
             return;
         }
         
         uLong extractedCRC = crc32(0, (const Bytef *)fileData.bytes, (uInt)fileData.length);

         if (extractedCRC != fileInfo.CRC) {
             UZKLogError("CRC mismatch in '%{public}@': expected %010lu, found %010lu",
                         fileInfo.filename, (uLong)fileInfo.CRC, extractedCRC);
             dataIsValid = NO;
         }
         
         if (!dataIsValid || filePath) {
             *stop = YES;
         }
    }
                           error:&performOnDataError];
    
    if (!success) {
        UZKLogError("Failed to iterate through data: %{public}@", performOnDataError);
    }
    
    return success && dataIsValid;
}


#pragma mark - Write Methods


- (BOOL)writeData:(NSData *)data
         filePath:(NSString *)filePath
            error:(NSError * __autoreleasing*)error
{
    return [self writeData:data
                      props:[[ZipFileProperties alloc] init:filePath]
                     error:error];
}

- (BOOL)writeData:(NSData *)data
         filePath:(NSString *)filePath
         fileDate:(NSDate *)fileDate
            error:(NSError * __autoreleasing*)error
{
    return [self writeData:data
                  filePath:filePath
                  fileDate:fileDate
         compressionMethod:UZKCompressionMethodDefault
                  password:nil
                 overwrite:YES
                     error:error];
}

- (BOOL)writeData:(NSData *)data
         filePath:(NSString *)filePath
         fileDate:(NSDate *)fileDate
compressionMethod:(UZKCompressionMethod)method
         password:(NSString *)password
            error:(NSError * __autoreleasing*)error
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;
    props.password = password;
    
    return [self writeData:data
                     props:props
                     error:error];
}

- (BOOL)writeData:(NSData *)data
         filePath:(NSString *)filePath
         fileDate:(NSDate *)fileDate
compressionMethod:(UZKCompressionMethod)method
         password:(NSString *)password
        overwrite:(BOOL)overwrite
            error:(NSError * __autoreleasing*)error
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;
    props.password = password;
    props.overwriteIfInArchive = overwrite;
    
    return [self writeData:data
                     props:props
                     error:error];
}

- (BOOL)writeData:(NSData *)data
         filePath:(NSString *)filePath
         fileDate:(NSDate *)fileDate
 posixPermissions:(short)permissions
compressionMethod:(UZKCompressionMethod)method
         password:(NSString *)password
        overwrite:(BOOL)overwrite
            error:(NSError * __autoreleasing*)error
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.permissions = permissions;
    props.compressionMethod = method;
    props.password = password;
    props.overwriteIfInArchive = overwrite;

    return [self writeData:data
                     props:props
                     error:error];
}

- (BOOL)writeData:(NSData *)data
            props:(ZipFileProperties *)props
            error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Writing Data");
    
    UZKLogInfo("Writing data to archive. Properties: %{public}@, error pointer specified: %{public}@",
               props, error ? @"YES" : @"NO");
    
    const NSUInteger bufferSize = 4096; //Arbitrary
    const void *bytes = data.bytes;
    
    NSProgress *progress = [self beginProgressOperation:data.length];
    progress.cancellable = NO;
    
    __weak UZKArchive *welf = self;
    uLong calculatedCRC = crc32(0, (const Bytef *)data.bytes, (uInt)data.length);
    props.crc = calculatedCRC;
    UZKLogDebug("Calculated CRC: %010lu", calculatedCRC);
    
    BOOL success = [self performWriteAction:^int(uLong *crc, NSError * __autoreleasing*innerError) {
        UZKCreateActivity("Performing File Write");
        
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting writeData:props:error: action");
            return ZIP_BADZIPFILE;
        }

        NSAssert(crc, @"No CRC reference passed", nil);
        *crc = calculatedCRC;
        
        UZKLogInfo("Iterating through all data, in %lu chunks", (unsigned long)bufferSize);
        
        for (NSUInteger i = 0; i <= data.length; i += bufferSize) {
            UZKLogDebug("Writing chunk starting at byte %lu", (unsigned long)i);
            
            unsigned int dataRemaining = (unsigned int)(data.length - i);
            unsigned int size = (unsigned int)(dataRemaining < bufferSize ? dataRemaining : bufferSize);
            int err = zipWriteInFileInZip(sself.zipFile, (const char *)bytes + i, size);
            
            if (err != ZIP_OK) {
                UZKLogError("Error writing data: %d", err);
                return err;
            }
            
            progress.completedUnitCount += size;
        }
        
        return ZIP_OK;
    }
                                      props:props
                                      error:error];
    
    return success;
}

- (BOOL)writeIntoBufferAtPath:(NSString *)filePath
                        error:(NSError * __autoreleasing*)error
                        block:(BOOL(^)(BOOL(^writeData)(const void *bytes, unsigned int length), NSError * __autoreleasing*actionError))action
{
    return [self writeIntoBuffer:[[ZipFileProperties alloc] init:filePath]
                           error:error
                           block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
                  error:(NSError * __autoreleasing*)error
                  block:(BOOL(^)(BOOL(^writeData)(const void *bytes, unsigned int length), NSError * __autoreleasing*actionError))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
      compressionMethod:(UZKCompressionMethod)method
                  error:(NSError * __autoreleasing*)error
                  block:(BOOL(^)(BOOL(^writeData)(const void *bytes, unsigned int length), NSError * __autoreleasing*actionError))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
      compressionMethod:(UZKCompressionMethod)method
              overwrite:(BOOL)overwrite
                  error:(NSError * __autoreleasing*)error
                  block:(BOOL(^)(BOOL(^writeData)(const void *bytes, unsigned int length), NSError * __autoreleasing*actionError))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;
    props.overwriteIfInArchive = overwrite;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
      compressionMethod:(UZKCompressionMethod)method
              overwrite:(BOOL)overwrite
                    CRC:(uLong)preCRC
                  error:(NSError *__autoreleasing *)error
                  block:(BOOL (^)(BOOL (^)(const void *, unsigned int), NSError *__autoreleasing *))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;
    props.overwriteIfInArchive = overwrite;
    props.crc = preCRC;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
      compressionMethod:(UZKCompressionMethod)method
              overwrite:(BOOL)overwrite
                    CRC:(uLong)preCRC
               password:(NSString *)password
                  error:(NSError *__autoreleasing *)error
                  block:(BOOL (^)(BOOL (^)(const void *, unsigned int), NSError *__autoreleasing *))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.compressionMethod = method;
    props.overwriteIfInArchive = overwrite;
    props.crc = preCRC;
    props.password = password;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(NSString *)filePath
               fileDate:(NSDate *)fileDate
       posixPermissions:(short)permissions
      compressionMethod:(UZKCompressionMethod)method
              overwrite:(BOOL)overwrite
                    CRC:(uLong)preCRC
               password:(NSString *)password
                  error:(NSError *__autoreleasing *)error
                  block:(BOOL (^)(BOOL (^)(const void *, unsigned int), NSError *__autoreleasing *))action
{
    ZipFileProperties *props = [[ZipFileProperties alloc] init:filePath];
    props.timestamp = fileDate;
    props.permissions = permissions;
    props.compressionMethod = method;
    props.overwriteIfInArchive = overwrite;
    props.crc = preCRC;
    props.password = password;

    return [self writeIntoBuffer:props error:error block:action];
}

- (BOOL)writeIntoBuffer:(ZipFileProperties *)props
                  error:(NSError *__autoreleasing *)error
                  block:(BOOL (^)(BOOL (^)(const void *, unsigned int), NSError *__autoreleasing *))action
{
    UZKCreateActivity("Writing Into Buffer");
    
    UZKLogInfo("Writing data into buffer. Properties: %{public}@, error pointer specified: %{public}@",
               props, error ? @"YES" : @"NO");
    
    uLong preCRC = props.crc;
    
    NSAssert(preCRC != 0 || ([props.password length] == 0 && [self.password length] == 0),
             @"Cannot provide a password when writing into a buffer, "
             "unless a CRC is provided up front for inclusion in the header", nil);
    
    __weak UZKArchive *welf = self;

    BOOL success = [self performWriteAction:^int(uLong *crc, NSError * __autoreleasing*innerError) {
        UZKCreateActivity("Performing File Write");
        
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting writeIntoBuffer:error:block: action");
            return ZIP_BADZIPFILE;
        }

        NSAssert(crc, @"No CRC reference passed", nil);
        
        if (!action) {
            UZKLogInfo("No write action specified. This is unusual, but not fatal");
            return ZIP_OK;
        }
        
        BOOL result = action(^BOOL(const void *bytes, unsigned int length) {
            UZKLogInfo("Writing %{iec-bytes}u (%u bytes) into archive from buffer", length, length);
            int writeErr = zipWriteInFileInZip(self.zipFile, bytes, length);
            if (writeErr != ZIP_OK) {
                UZKLogError("Error writing data from buffer: %d", writeErr);
                return NO;
            }
            
            uLong oldCRC = *crc;
            *crc = crc32(oldCRC, (const Bytef *)bytes, (uInt)length);
            UZKLogDebug("Calculated new CRC: %010lu from old CRC: %010lu", *crc, oldCRC);
            
            return YES;
        }, innerError);
        
        if (preCRC != 0 && *crc != preCRC) {
            uLong calculatedCRC = *crc;
            NSString *preCRCStr = [NSString stringWithFormat:@"%010lu", preCRC];
            NSString *calculatedCRCStr = [NSString stringWithFormat:@"%010lu", calculatedCRC];
            NSString *detail = [NSString stringWithFormat:
                                NSLocalizedStringFromTableInBundle(@"Incorrect CRC provided\n%@ given\n%@ calculated", @"UnzipKit", resourcesBundle, @"CRC mismatch error detail"),
                                preCRCStr, calculatedCRCStr];
            UZKLogError("UZKErrorCodePreCRCMismatch: %{public}@", detail);
            return [sself assignError:innerError code:UZKErrorCodePreCRCMismatch
                               detail:detail];
        }
        
        return result;
    }
                                      props:props
                                      error:error];
    
    return success;
}

- (BOOL)deleteFile:(NSString *)filePath error:(NSError * __autoreleasing*)error
{
    return [self performFileAccessForWriting:YES error:error action:^BOOL(NSError **writeError) {
        __block NSString *entryName = filePath;
        NSString *archivePath = self.reservedFileURL.path;
        if (![filePath hasSuffix:@"/"] && archivePath && [[NSFileManager defaultManager] fileExistsAtPath:archivePath]) {
            // Resolve a listed directory name before rewriting the archive. If opening
            // it fails, use the original path so the delete operation reports its error.
            [self performActionWithArchiveOpen:^(NSError * __autoreleasing *innerError) {
                entryName = [self storedEntryNameForPath:filePath];
            } inMode:UZKFileModeUnzip comment:nil error:nil];
        }
        return [self deleteEntryNamed:entryName error:writeError];
    }];
}

- (BOOL)deleteEntryNamed:(NSString *)filePath error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Deleting File");
    
    // Thanks to Ivan A. Krestinin for much of the code below: http://www.winimage.com/zLibDll/del.cpp
    
    UZKLogInfo("Deleting file %{public}@ from archive", filePath);
    
    NSFileManager *fm = [NSFileManager defaultManager];
    
    NSURL *archiveURL = self.reservedFileURL;
    NSString *archivePath = archiveURL.path;
    if (!archivePath || ![fm fileExistsAtPath:archivePath]) {
        UZKLogError("No archive exists at path %{public}@, when trying to delete %{public}@", archivePath, filePath);
        return YES;
    }
    
    NSString *randomString = [NSString stringWithFormat:@"%@.zip", [[NSProcessInfo processInfo] globallyUniqueString]];
    NSURL *temporaryURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:randomString];
    
    UZKLogInfo("Writing new archive without deleted file to %{public}@", temporaryURL.path);
    
    const char *original_filename = archivePath.UTF8String;
    const char *del_file = filePath.UTF8String;
    const char *temp_filename = temporaryURL.path.UTF8String;
    
    // Open source and destination files
    
    UZKLogInfo("Opening original archive at %{public}s", original_filename);
    zipFile source_zip = unzOpen(original_filename);
    if (source_zip == NULL) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening the source file while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filePath];
        UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeDeleteFile
                          detail:detail];
    }
    
    UZKLogInfo("Opening temporary archive at %{public}s", temp_filename);
    zipFile dest_zip = zipOpen(temp_filename, APPEND_STATUS_CREATE);
    if (dest_zip == NULL) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening the destination file while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filePath];
        UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
        UZKLogDebug("Closing source_zip");
        unzClose(source_zip);
        return [self assignError:error code:UZKErrorCodeDeleteFile
                          detail:detail];
    }
    
    // Get global commentary
    
    UZKLogInfo("Getting global info from source zip");
    unz_global_info global_info;
    int err = unzGetGlobalInfo(source_zip, &global_info);
    if (err != UNZ_OK) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting the global info of the source file while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filePath, err];
        UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
        UZKLogDebug("Closing source_zip, dest_zip");
        zipClose(dest_zip, NULL);
        unzClose(source_zip);
        return [self assignError:error code:UZKErrorCodeDeleteFile
                          detail:detail];
    }
    
    char *global_comment = NULL;
    
    if (global_info.size_comment > 0)
    {
        UZKLogInfo("Getting global comment from source zip");
        global_comment = (char*)malloc(global_info.size_comment+1);
        if ((global_comment == NULL) && (global_info.size_comment != 0)) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error reading the global comment of the source file while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                filePath];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            UZKLogDebug("Closing source_zip, dest_zip");
            zipClose(dest_zip, NULL);
            unzClose(source_zip);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail];
        }
        
        if ((unsigned int)unzGetGlobalComment(source_zip, global_comment, global_info.size_comment + 1) != global_info.size_comment) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error reading the global comment of the source file while deleting %@ (wrong size)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                filePath];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment");
            zipClose(dest_zip, NULL);
            unzClose(source_zip);
            free(global_comment);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail];
        }
    }
    
    BOOL noFilesDeleted = YES;
    
    NSString *filenameToDelete = [UZKArchive figureOutCString:del_file];
    
    UZKLogInfo("Navigating to first file in source archive");
    int nextFileReturnValue = unzGoToFirstFile(source_zip);
    
    while (nextFileReturnValue == UNZ_OK)
    {
        // Get zipped file info
        char filename_inzip[FILE_IN_ZIP_MAX_NAME_LENGTH];
        unz_file_info64 unzipInfo;
        
        UZKLogDebug("Getting file info");
        err = unzGetCurrentFileInfo64(source_zip, &unzipInfo, filename_inzip, sizeof(filename_inzip), NULL, 0, NULL, 0);
        if (err != UNZ_OK) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting file info of file while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                filePath, err];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment");
            zipClose(dest_zip, NULL);
            unzClose(source_zip);
            free(global_comment);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail];
        }
        
        NSString *currentFileName = [UZKArchive figureOutCString:filename_inzip];
        UZKLogDebug("Current file is %{public}@", currentFileName);
        
        // If this is the file to delete
        if ([filenameToDelete isEqualToString:currentFileName.decomposedStringWithCanonicalMapping]) {
            UZKLogDebug("This file is the one we're deleting");
            noFilesDeleted = NO;
        } else {
            UZKLogDebug("Allocating extra field");
            char *extra_field = (char*)malloc(unzipInfo.size_file_extra);
            if ((extra_field == NULL) && (unzipInfo.size_file_extra != 0)) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error allocating extra_field info of %@ while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Allocating file comment buffer");
            char *fileCommentBuffer = unzipInfo.size_file_comment > 0 ? (char*)malloc(unzipInfo.size_file_comment) : NULL;
            if ((fileCommentBuffer == NULL) && (unzipInfo.size_file_comment != 0)) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error allocating commentary info of %@ while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Getting file info");
            err = unzGetCurrentFileInfo64(source_zip, &unzipInfo, filename_inzip, FILE_IN_ZIP_MAX_NAME_LENGTH, extra_field, unzipInfo.size_file_extra, fileCommentBuffer, unzipInfo.size_file_comment);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error reading extra_field and commentary info of %@ while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary");
                free(extra_field);
                free(fileCommentBuffer);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Open source archive for raw reading
            
            int method;
            int level;
            UZKLogDebug("Opening file in source archive");
            err = unzOpenCurrentFile2(source_zip, &method, &level, 1);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening %@ for raw reading while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Getting local extra field size");
            int size_local_extra = unzGetLocalExtrafield(source_zip, NULL, 0);
            if (size_local_extra < 0) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting size_local_extra for file while deleting %@ (current file %@)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Allocating local extra field");
            void *local_extra = malloc(size_local_extra);
            if ((local_extra == NULL) && (size_local_extra != 0)) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error allocating local_extra for file %@ while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Getting local extra field");
            if (unzGetLocalExtrafield(source_zip, local_extra, size_local_extra) < 0) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting local_extra for file %@ while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // This malloc may fail if the file is very large
            UZKLogDebug("Allocating data read buffer");
            void *buf = malloc((unsigned long)unzipInfo.compressed_size);
            if ((buf == NULL) && (unzipInfo.compressed_size != 0)) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error allocating buffer for file %@ while deleting %@. Is it too large?", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Read file
            UZKLogDebug("Reading data into buffer");
            int size = unzReadCurrentFile(source_zip, buf, (uInt)unzipInfo.compressed_size);
            if ((unsigned int)size != unzipInfo.compressed_size) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error reading %@ into buffer while deleting %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra, buf");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                free(buf);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Open destination archive
            
            UZKLogDebug("Filling zip_fileinfo struct");
            zip_fileinfo zipInfo;
            memcpy (&zipInfo.tmz_date, &unzipInfo.tmu_date, sizeof(tm_unz));
            zipInfo.dosDate = unzipInfo.dosDate;
            zipInfo.internal_fa = unzipInfo.internal_fa;
            zipInfo.external_fa = unzipInfo.external_fa;
            
            UZKLogDebug("Opening file in destination archive");
            err = zipOpenNewFileInZip2(dest_zip, filename_inzip, &zipInfo,
                                       local_extra, size_local_extra, extra_field, (uInt)unzipInfo.size_file_extra, fileCommentBuffer,
                                       method, level, 1);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening %@ in destination zip while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra, buf");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                free(buf);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Write file
            UZKLogDebug("Writing file in destination archive");
            err = zipWriteInFileInZip(dest_zip, buf, (uInt)unzipInfo.compressed_size);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error writing %@ to destination zip while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra, buf");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                free(buf);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Close destination archive
            UZKLogDebug("Closing file in destination archive");
            err = zipCloseFileInZipRaw64(dest_zip, unzipInfo.uncompressed_size, (uLong)unzipInfo.crc);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error closing %@ in destination zip while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra, buf");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                free(buf);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            // Close source archive
            UZKLogDebug("Closing source archive");
            err = unzCloseCurrentFile(source_zip);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error closing %@ in source zip while deleting %@ (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    currentFileName, filePath, err];
                UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
                UZKLogDebug("Closing source_zip, dest_zip, freeing global_comment, extra_field, commentary, local_extra, buf");
                zipClose(dest_zip, NULL);
                unzClose(source_zip);
                free(global_comment);
                free(extra_field);
                free(fileCommentBuffer);
                free(local_extra);
                free(buf);
                return [self assignError:error code:UZKErrorCodeDeleteFile
                                  detail:detail];
            }
            
            UZKLogDebug("Freeing extra_field, commentary, local_extra, buf");
            free(extra_field);
            free(fileCommentBuffer);
            free(local_extra);
            free(buf);
            
        }
        
        UZKLogDebug("Going to next file");
        nextFileReturnValue = unzGoToNextFile(source_zip);
    }
    
    UZKLogDebug("Closing source_zip, dest_zip (writing global comment)");
    zipClose(dest_zip, global_comment);
    unzClose(source_zip);
    
    UZKLogDebug("Freeing global_comment");
    free(global_comment);

    // Don't swap the files
    if (noFilesDeleted) {
        UZKLogInfo("No files deleted. Not replacing the original archive with the copy");
        return YES;
    }
    
    // Failure
    if (nextFileReturnValue != UNZ_END_OF_LIST_OF_FILE)
    {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to seek to the next file, while deleting %@ from the archive", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filenameToDelete];
        UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
        UZKLogDebug("Removing temp_filename");
        remove(temp_filename);
        return [self assignError:error code:UZKErrorCodeDeleteFile
                          detail:detail];
    }
    
    // Replace old file with the new (trimmed) one
    NSURL *newURL;
    
    NSString *temporaryVolume = volumeNameForURL(temporaryURL);
    NSString *destinationVolume = volumeNameForURL(archiveURL);

    // Admission through a hard link must consult the live path during replacement.
    [accessCondition lock];
    self.currentAccess.fileIdentifier = nil;
    [accessCondition unlock];
    
    if ([temporaryVolume isEqualToString:destinationVolume]) {
        UZKLogInfo("Temporary file URL and destination URL share a volume. Replacing one file with another");
        NSError *replaceError = nil;
        BOOL result = [fm replaceItemAtURL:archiveURL
                             withItemAtURL:temporaryURL
                            backupItemName:nil
                                   options:NSFileManagerItemReplacementWithoutDeletingBackupItem
                          resultingItemURL:&newURL
                                     error:&replaceError];
        
        if (!result) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to replace the old archive with the new one, after deleting '%@' from it (%@)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                filenameToDelete, replaceError.localizedDescription];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail
                           underlyer:replaceError];
        }
    } else {
        UZKLogInfo("Temporary file URL and destination URL reside on different volumes. Will remove original archive and copy over the replacement");
        newURL = archiveURL;
        
        UZKLogDebug("Removing original archive: %{public}@", newURL);
        NSError *deleteError = nil;
        if (![fm removeItemAtURL:(NSURL* _Nonnull)newURL
                           error:&deleteError]) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to remove original archive from external volume '%@', after deleting '%@' from a new version to replace it (%@)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                destinationVolume, filenameToDelete, deleteError.localizedDescription];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail
                           underlyer:deleteError];
        }
        
        UZKLogDebug("Copying temporary archive from %{public}@ to destination %{public}@", temporaryURL, newURL);
        NSError *copyError = nil;
        if (![fm copyItemAtURL:temporaryURL
                         toURL:(NSURL* _Nonnull)newURL
                         error:&copyError]) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to copy archive to external volume '%@', after deleting '%@' from it (%@)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                destinationVolume, filenameToDelete, copyError.localizedDescription];
            UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
            return [self assignError:error code:UZKErrorCodeDeleteFile
                              detail:detail
                           underlyer:copyError];
        }
    }
    
    UZKLogInfo("Updating archive bookmark");
    NSError *bookmarkError = nil;
    if (![self storeFileBookmark:newURL
                           error:&bookmarkError]) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to store the new file bookmark to the archive after deleting '%@' from it: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filenameToDelete, bookmarkError.localizedDescription];
        UZKLogError("UZKErrorCodeDeleteFile: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeDeleteFile
                          detail:detail
                       underlyer:bookmarkError];
    }
    
    return YES;
}



#pragma mark - Private Methods


- (BOOL)rejectAccessForWriting:(BOOL)writing whileWriting:(BOOL)alreadyWriting error:(NSError * __autoreleasing *)error
{
    if (writing && alreadyWriting) {
        NSString *detail = NSLocalizedStringFromTableInBundle(@"Attempted to write to the archive while another write operation is already in progress", @"UnzipKit", resourcesBundle, @"Detailed error string");
        return [self assignError:error code:UZKErrorCodeFileWrite detail:detail];
    }
    NSString *detail = alreadyWriting
        ? NSLocalizedStringFromTableInBundle(@"Unable to begin reading from the archive until all write operations have completed", @"UnzipKit", resourcesBundle, @"Detailed error string")
        : NSLocalizedStringFromTableInBundle(@"Unable to begin writing to the archive until all read operations have completed", @"UnzipKit", resourcesBundle, @"Detailed error string");
    return [self assignError:error code:UZKErrorCodeMixedModeAccess detail:detail];
}

- (UZKArchiveAccess *)accessOnCurrentThread
{
    [accessCondition lock];
    UZKArchiveAccess *access = self.currentAccess;
    if (access.thread != NSThread.currentThread) access = nil;
    [accessCondition unlock];
    return access;
}

// Archive I/O uses the same URL that passed admission through the registry.
- (NSURL *)reservedFileURL
{
    return self.accessOnCurrentThread.fileURL;
}

- (BOOL)performFileAccessForWriting:(BOOL)writing error:(NSError * __autoreleasing *)error
                             action:(BOOL (NS_NOESCAPE ^)(NSError **))action
{
    UZKArchiveAccess *current = self.accessOnCurrentThread;
    if (current) {
        // Reuse the enclosing read, including during extraction of each entry.
        if (writing || current.writing) {
            return [self rejectAccessForWriting:writing whileWriting:current.writing error:error];
        }
        return action(error);
    }

    UZKArchiveAccess *access = [[UZKArchiveAccess alloc] initWithArchive:self writing:writing];
    [accessCondition lock];
    // Sample and register under the same lock used to publish a created or replaced file.
    access.fileIdentifier = fileIdentifierAtURL(access.fileURL);
    BOOL holdsArchive = NO;
    BOOL nestedRead = NO;
    for (UZKArchiveAccess *other in accessRequests) {
        if (!other.active || other.thread != access.thread) continue;
        holdsArchive = YES;
        if (![access usesSameFileAs:other]) continue;
        if (writing || other.writing) {
            [accessCondition unlock];
            return [self rejectAccessForWriting:writing whileWriting:other.writing error:error];
        }
        nestedRead = YES;
    }
    [accessRequests addObject:access];
    while ([access mustWaitIn:accessRequests nestedRead:nestedRead]) {
        if (holdsArchive) {
            // Waiting here could prevent another callback from releasing the ZIP we need.
            [accessRequests removeObjectIdenticalTo:access];
            [accessCondition unlock];
            NSString *detail = NSLocalizedStringFromTableInBundle(@"Retry after the enclosing archive operation finishes", @"UnzipKit", resourcesBundle, @"Recovery suggestion for nested access");
            return [self assignError:error code:UZKErrorCodeArchiveBusy detail:detail];
        }
        [accessCondition wait];
        // The bookmark may now resolve to a different path. Resolving it can
        // refresh the bookmark and reenter the registry, so release the lock first.
        [accessCondition unlock];
        UZKArchiveAccess *refreshed = [[UZKArchiveAccess alloc] initWithArchive:self writing:writing];
        [accessCondition lock];
        refreshed.fileIdentifier = fileIdentifierAtURL(refreshed.fileURL);
        NSUInteger index = [accessRequests indexOfObjectIdenticalTo:access];
        accessRequests[index] = refreshed;
        if ((access.path && ![access.path isEqualToString:refreshed.path]) ||
            (access.fileIdentifier && ![access.fileIdentifier isEqual:refreshed.fileIdentifier])) {
            // Later requests for the old path or inode can now proceed.
            [accessCondition broadcast];
        }
        access = refreshed;
    }
    access.active = YES;
    self.currentAccess = access;
    [accessCondition unlock];

    @try {
        return action(error);
    } @finally {
        [accessCondition lock];
        self.currentAccess = nil;
        [accessRequests removeObjectIdenticalTo:access];
        [accessCondition broadcast];
        [accessCondition unlock];
    }
}

- (BOOL)performReadAction:(void (^)(NSError **))action error:(NSError * __autoreleasing *)error
{
    return [self performFileAccessForWriting:NO error:error action:^BOOL(NSError **readError) {
        return [self performActionWithArchiveOpen:action inMode:UZKFileModeUnzip comment:nil error:readError];
    }];
}

// The caller holds file access through both opening and closing the MiniZip handle.
- (BOOL)performActionWithArchiveOpen:(void(^)(NSError * __autoreleasing*innerError))action
                              inMode:(UZKFileMode)mode
                             comment:(NSString *)comment
                               error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Performing Action With Archive Open");

    if (error) {
        *error = nil;
    }

    NSError *openError = nil;
    NSError *actionError = nil;

    BOOL shouldCloseFile = YES;

    @try {
        if (![self openFile:self.reservedFileURL.path
                     inMode:mode
               withPassword:self.password
                      error:&openError])
        {
            UZKLogDebug("Archive failed to open. Reporting error");

            if (error) {
                *error = openError;
            }

            shouldCloseFile = openError.code != UZKErrorCodeFileWrite;
            return NO;
        }

        if (action) {
            UZKLogDebug("Performing action");
            action(&actionError);
        }
    }
    @finally {
        if (shouldCloseFile) {
            NSError *closeError = nil;
            if (![self closeFile:&closeError inMode:mode comment:comment]) {
                UZKLogDebug("Archive failed to close");

                if (error && !actionError && !openError) {
                    *error = closeError;
                }

                return NO;
            }
        }
    }

    if (error && actionError && !openError) {
        *error = actionError;
    }

    return !actionError;
}

- (BOOL)performWriteAction:(int(^)(uLong *crc, NSError * __autoreleasing*innerError))write
                     props:(ZipFileProperties *)props
                     error:(NSError * __autoreleasing*)error
{
    return [self performFileAccessForWriting:YES error:error action:^BOOL(NSError **writeError) {
        return [self writeEntryWithAction:write props:props error:writeError];
    }];
}

- (BOOL)writeEntryWithAction:(int(^)(uLong *crc, NSError * __autoreleasing*innerError))write
                       props:(ZipFileProperties *)props
                       error:(NSError * __autoreleasing *)error
{
    UZKCreateActivity("Performing Write");
    
    NSString *password = props.password;
    
    if (props.overwriteIfInArchive) {
        UZKLogInfo("Overwriting %{public}@ if it already exists. Will look for existing file to delete", props.fullFilePath);
        
        NSError *listFilesError = nil;
        NSArray *existingFiles;
        
        @autoreleasepool {
            UZKLogDebug("Listing file info");
            existingFiles = [self readFileInfo:&listFilesError];
        }
        
        if ([existingFiles count]) {
            UZKLogDebug("Existing files found. Looking for matches to filePath %{public}@", props.fullFilePath);
            NSIndexSet *matchingFiles = [existingFiles indexesOfObjectsPassingTest:
                                         ^BOOL(UZKFileInfo *info, NSUInteger idx, BOOL *stop) {
                                             if ([info.filenameInZip isEqualToString:props.fullFilePath]) {
                                                 *stop = YES;
                                                 return YES;
                                             }
                                             
                                             return NO;
                                         }];
            
            if (matchingFiles.count > 0 && ![self deleteEntryNamed:props.fullFilePath error:error]) {
                UZKLogError("Failed to delete %{public}@ before writing new data for it", props.fullFilePath);
                return NO;
            }
        }
    }
    
    if (!password) {
        password = self.password;
        UZKLogDebug("No password specified for file. Using archive's password: %{public}@", password != nil ? @"<hidden>" : @"(null)");
    }
    
    __weak UZKArchive *welf = self;

    BOOL success = [self performActionWithArchiveOpen:^(NSError * __autoreleasing*innerError) {
        UZKCreateActivity("Performing Write Action");
        
        __strong UZKArchive *sself = welf;
        if (!sself) {
            UZKLogInfo("UZKArchive instance has been deallocated. Exiting performWriteAction:props:error: action");
            return;
        }
        
        UZKLogDebug("Making zip_fileinfo struct for date %{time_t}ld", lrint(props.timestamp.timeIntervalSince1970));
        zip_fileinfo zi = [UZKArchive zipFileInfoForDate:props.timestamp
                                        posixPermissions:props.permissions];
        if ([props.fullFilePath hasSuffix:@"/"]) {
            // Directory attributes for DOS and Unix readers, respectively.
            zi.external_fa |= 0x10 | ((uLong)S_IFDIR << 16);
        }
        
        const char *passwordStr = NULL;
        
        if (password) {
            UZKLogDebug("Converting password to NSISOLatin1StringEncoding");
            passwordStr = [password cStringUsingEncoding:NSISOLatin1StringEncoding];
        }
        
        UZKLogDebug("Opening new file...");
        int err = zipOpenNewFileInZip3(sself.zipFile,
                                       props.fullFilePath.UTF8String,
                                       &zi,
                                       NULL, 0, NULL, 0, NULL,
                                       (props.compressionMethod != UZKCompressionMethodNone) ? Z_DEFLATED : 0,
                                       props.compressionMethod,
                                       0,
                                       -MAX_WBITS, DEF_MEM_LEVEL, Z_DEFAULT_STRATEGY,
                                       passwordStr,
                                       props.crc);
        
        if (err != ZIP_OK) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening file '%@' for write (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                props.fullFilePath, err];
            UZKLogError("UZKErrorCodeFileOpenForWrite: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeFileOpenForWrite
                        detail:detail];
            return;
        }
        
        UZKLogDebug("Writing file");
        uLong outCRC = 0;
        err = write(&outCRC, innerError);
        if (err < 0) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error writing to file  '%@' (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                props.fullFilePath, err];
            UZKLogError("UZKErrorCodeFileOpenForWrite: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeFileWrite
                        detail:detail];
            return;
        }
        
        UZKLogDebug("Closing file...");
        err = zipCloseFileInZipRaw(self.zipFile, 0, outCRC);
        if (err != ZIP_OK) {
            NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error closing file '%@' for write (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                props.fullFilePath, err];
            UZKLogError("UZKErrorCodeFileOpenForWrite: %{public}@", detail);
            [sself assignError:innerError code:UZKErrorCodeFileWrite
                        detail:detail];
            return;
        }
        
    } inMode:UZKFileModeAppend comment:nil error:error];
    
    return success;
}

- (BOOL)openFile:(NSString *)zipFile
          inMode:(UZKFileMode)mode
    withPassword:(NSString *)aPassword
           error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("Opening File");
    UZKLogDebug("Opening file in mode %lu", (unsigned long)mode);
    
    if (error) {
        *error = nil;
    }
    
    if (self.mode != UZKFileModeUnassigned && self.mode != mode) {
        return [self rejectAccessForWriting:mode != UZKFileModeUnzip
                               whileWriting:self.mode != UZKFileModeUnzip error:error];
    }

    if (mode != UZKFileModeUnzip && self.openCount > 0) {
        return [self rejectAccessForWriting:YES whileWriting:YES error:error];
    }

    if (self.openCount++ > 0) {
        UZKLogDebug("File is already open. Not going any further");
        return YES;
    }
    
    self.mode = mode;
    
    NSFileManager *fm = [NSFileManager defaultManager];
    
    switch (mode) {
        case UZKFileModeUnzip: {
            if (![fm fileExistsAtPath:zipFile]) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"No file found at path %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    zipFile];
                UZKLogError("UZKErrorCodeArchiveNotFound: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeArchiveNotFound
                           detail:detail];
                return NO;
            }
            
            UZKLogDebug("Opening file for read...");
            self.unzFile = unzOpen64(zipFile.UTF8String);
            if (self.unzFile == NULL) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening zip file %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    zipFile];
                UZKLogError("UZKErrorCodeBadZipFile: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeBadZipFile
                           detail:detail];
                return NO;
            }
            
            UZKLogDebug("Seeking to first file...");
            int err = unzGoToFirstFile(self.unzFile);
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error going to first file in archive (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    err];
                UZKLogError("UZKErrorCodeFileNavigationError: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeFileNavigationError
                           detail:detail];
                return NO;
            }
            
            NSMutableDictionary *dic = [NSMutableDictionary dictionary];
            
            UZKLogInfo("Reading file info to cache file positions");

            NSError *infoError = nil;
            BOOL infoRetrieveFailed = NO;

            do {
                @autoreleasepool {
                    UZKLogDebug("Reading file info for current file in zip");
                    UZKFileInfo *info = [self currentFileInZipInfo:&infoError];
                    
                    if (!info) {
                        UZKLogDebug("No info returned. Exiting loop");
                        infoRetrieveFailed = YES;
                        break; // while loop
                    }

                    UZKLogDebug("Got info for %{public}@", info.filename);

                    unz_file_pos pos;
                    int err = unzGetFilePos(self.unzFile, &pos);
                    if (err == UNZ_OK && info.filenameInZip) {
                        NSValue *dictValue = [NSValue valueWithBytes:&pos
                                                            objCType:@encode(unz_file_pos)];
                        dic[info.filenameInZip] = dictValue;
                    }
                }
            } while (unzGoToNextFile (self.unzFile) != UNZ_END_OF_LIST_OF_FILE);
            
            if (infoRetrieveFailed) {
                if (error) *error = infoError;
                return NO;
            }

            self.archiveContents = [dic copy];
            break;
        }
        case UZKFileModeCreate:
        case UZKFileModeAppend: {
            if (![fm fileExistsAtPath:zipFile]) {
                NSError *createFileError = nil;
                
                UZKLogDebug("Creating empty file, since it doesn't exist yet");
                if (![[NSData data] writeToFile:zipFile options:NSDataWritingAtomic error:&createFileError]) {
                    NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Failed to create new file for archive: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                        createFileError.localizedDescription];
                    UZKLogError("UZKErrorCodeFileOpenForWrite: %{public}@", detail);
                    return [self assignError:error code:UZKErrorCodeFileOpenForWrite
                                      detail:detail
                                   underlyer:createFileError];
                }
                
                UZKLogDebug("Storing bookmark for newly created file");
                NSError *bookmarkError = nil;
                if (![self storeFileBookmark:[NSURL fileURLWithPath:zipFile]
                                       error:&bookmarkError])
                {
                    NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error creating bookmark to new archive file: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                        bookmarkError.localizedDescription];
                    UZKLogError("UZKErrorCodeFileOpenForWrite: %{public}@", detail);
                    return [self assignError:error code:UZKErrorCodeFileOpenForWrite
                                      detail:detail
                                   underlyer:bookmarkError];
                }
            }
            
            int appendStatus = mode == UZKFileModeCreate ? APPEND_STATUS_CREATE : APPEND_STATUS_ADDINZIP;
            
            UZKLogDebug("Opening archive for write");
            const char *globalComment = NULL;
            self.zipFile = zipOpen2(zipFile.UTF8String, appendStatus, &globalComment, NULL);
            if (self.zipFile == NULL) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening zip file for write: %@", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    zipFile];
                UZKLogError("UZKErrorCodeArchiveNotFound: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeArchiveNotFound
                           detail:detail];
                return NO;
            }
            if (globalComment && *globalComment) {
                self.accessOnCurrentThread.commentWhileWriting = [UZKArchive figureOutCString:globalComment];
            }
            break;
        }

        case UZKFileModeUnassigned:
            NSAssert(NO, @"Cannot call -openFile:inMode:withPassword:error: with a mode of UZKFileModeUnassigned (%lu)", (unsigned long)mode);
            break;
    }
    
    return YES;
}

- (BOOL)closeFile:(NSError * __autoreleasing*)error
           inMode:(UZKFileMode)mode
          comment:(NSString *)comment
{
    UZKCreateActivity("Closing File");
    
    if (mode != self.mode) {
        UZKLogInfo("Closing archive for mode %lu, but archive is currently in mode %lu", (unsigned long)mode, (unsigned long)self.mode);
        return NO;
    }
    
    if (--self.openCount > 0) {
        UZKLogDebug("Not closing file, as there have been more calls to open it than to close it");
        return YES;
    }
    
    int err;
    const char *cmt;
    const char *logverb;

    BOOL closeSucceeded = YES;
    
    switch (self.mode) {
        case UZKFileModeUnzip:
            if (!self.unzFile) {
                UZKLogDebug("self.unzFile is nil. File already closed?");
                break;
            }
            UZKLogDebug("Closing file in read mode...");
            err = unzClose(self.unzFile);
            self.unzFile = NULL;
            if (err != UNZ_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error closing file in archive after read (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    err];
                UZKLogError("UZKErrorCodeZLibError: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeZLibError
                           detail:detail];
                closeSucceeded = NO;
            }
            break;

        case UZKFileModeCreate:
        case UZKFileModeAppend: {
            logverb = self.mode == UZKFileModeCreate ? "create" : "append";
            
            if (!self.zipFile) {
                UZKLogDebug("self.zipFile is nil. File already closed?");
                break;
            }
            // MiniZip preserves the previous comment for NULL. An empty string clears it.
            UZKArchiveAccess *access = self.accessOnCurrentThread;
            if (access.commentEdited) {
                comment = access.commentWhileWriting;
                if (!comment) comment = @"";
            }
            cmt = comment.UTF8String;
            UZKLogDebug("Closing file in %{public}s mode with comment %{public}s...", logverb, cmt);
            err = zipClose(self.zipFile, cmt);
            self.zipFile = NULL;
            if (err != ZIP_OK) {
                NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error closing file in archive in write mode %lu (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                                    (unsigned long)self.mode, err];
                UZKLogError("UZKErrorCodeZLibError: %{public}@", detail);
                [self assignError:error code:UZKErrorCodeZLibError
                           detail:detail];
                closeSucceeded = NO;
            }
            break;
        }

        case UZKFileModeUnassigned:
            NSAssert(NO, @"Unbalanced call to -closeFile:, openCount == %ld", (long)self.openCount);
            break;
    }
    
    if (self.openCount == 0) {
        self.mode = UZKFileModeUnassigned;
    }
    
    return closeSucceeded;
}



#pragma mark - Zip File Navigation


- (UZKFileInfo *)currentFileInZipInfo:(NSError * __autoreleasing*)error {
    UZKCreateActivity("currentFileInZipInfo");
    
    char filename_inzip[FILE_IN_ZIP_MAX_NAME_LENGTH];
    unz_file_info64 file_info;
    
    UZKLogDebug("Getting file info...");
    int err = unzGetCurrentFileInfo64(self.unzFile, &file_info, filename_inzip, sizeof(filename_inzip), NULL, 0, NULL, 0);
    if (err != UNZ_OK) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting current file info (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            err];
        UZKLogError("UZKErrorCodeArchiveNotFound: %{public}@", detail);
        [self assignError:error code:UZKErrorCodeArchiveNotFound
                   detail:detail];
        return nil;
    }
    
    NSString *filename = [UZKArchive figureOutCString:filename_inzip];
    return [UZKFileInfo fileInfo:&file_info filename:filename];
}

- (NSString *)storedEntryNameForPath:(NSString *)filePath {
    NSString *key = filePath.decomposedStringWithCanonicalMapping;
    if (key.length && !self.archiveContents[key] && ![key hasSuffix:@"/"]) {
        NSString *directoryName = [key stringByAppendingString:@"/"];
        if (self.archiveContents[directoryName]) {
            return directoryName;
        }
    }
    return key;
}

- (BOOL)locateFileInZip:(NSString *)fileNameInZip error:(NSError * __autoreleasing*)error {
    UZKCreateActivity("locateFileInZip");

    UZKLogDebug("Looking up file position");
    NSValue *filePosValue = self.archiveContents[[self storedEntryNameForPath:fileNameInZip]];
    
    if (!filePosValue) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"No file position found for '%@'", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            fileNameInZip];
        UZKLogError("UZKErrorCodeFileNotFoundInArchive: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeFileNotFoundInArchive
                          detail:detail];
    }
    
    unz_file_pos pos;
    [filePosValue getValue:&pos];
    
    UZKLogDebug("Going to file position");
    int err = unzGoToFilePos(self.unzFile, &pos);
    
    if (err == UNZ_END_OF_LIST_OF_FILE) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"File '%@' not found in archive", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            fileNameInZip];
        UZKLogError("UZKErrorCodeFileNotFoundInArchive: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeFileNotFoundInArchive
                          detail:detail];
    }

    if (err != UNZ_OK) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error seeking to file position (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            err];
        UZKLogError("%{public}@", detail);
        return [self assignError:error code:err
                          detail:detail];
    }
    
    return YES;
}



#pragma mark - Zip File Operations


- (BOOL)openFile:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("openFile");
    
    char filename_inzip[FILE_IN_ZIP_MAX_NAME_LENGTH];
    unz_file_info64 file_info;
    
    UZKLogDebug("Getting file info");
    int err = unzGetCurrentFileInfo64(self.unzFile, &file_info, filename_inzip, sizeof(filename_inzip), NULL, 0, NULL, 0);
    if (err != UNZ_OK) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error getting current file info for archive (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            err];
        UZKLogError("UZKErrorCodeInternalError: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeInternalError
                          detail:detail];
    }
    
    const char *passwordStr = NULL;
    
    if (self.password) {
        UZKLogDebug("Encoding password in NSISOLatin1StringEncoding");
        passwordStr = [self.password cStringUsingEncoding:NSISOLatin1StringEncoding];
    }
    
    if ([self isDeflate64:file_info]) {
        NSString *detail = NSLocalizedStringFromTableInBundle(@"Cannot open archive, since it was compressed using the Deflate64 algorithm (method ID 9)", @"UnzipKit", resourcesBundle, @"Error message");
        UZKLogError("UZKErrorCodeDeflate64: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeDeflate64
                          detail:detail];
    }
    
    if ([self isAES:file_info]) {
        NSString *detail = NSLocalizedStringFromTableInBundle(@"Cannot open archive, since it was compressed using the AES algorithm (method ID 99)", @"UnzipKit", resourcesBundle, @"Error message");
        UZKLogError("UZKErrorCodeAES: %{public}@", detail);
        return [self assignError:error code:UZKErrorCodeAES
                          detail:detail];
    }
    
    if ((file_info.flag & 1) && !passwordStr) {
        NSString *detail = NSLocalizedStringFromTableInBundle(@"Supply the password for this encrypted entry", @"UnzipKit", resourcesBundle, @"Recovery suggestion for an encrypted ZIP entry");
        return [self assignError:error code:UZKErrorCodeInvalidPassword detail:detail];
    }

    UZKLogDebug("Opening file...");
    err = unzOpenCurrentFilePassword(self.unzFile, passwordStr);
    if (err != UNZ_OK) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error opening archive (%d)", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            err];
        UZKLogError("%{public}@", detail);
        return [self assignError:error code:err
                          detail:detail];
    }
    
    return YES;
}


- (NSData *)readFile:(NSString *)filePath length:(unsigned long long int)length error:(NSError * __autoreleasing*)error {
    UZKCreateActivity("readFile");
    
    UZKLogDebug("Opening file");
    if (![self openFile:error]) {
        return nil;
    }
    
    UZKLogDebug("Reading data...");
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)length];
    int bytes = unzReadCurrentFile(self.unzFile, data.mutableBytes, (unsigned)length);
    
    if (bytes < 0) {
        NSString *detail = [NSString localizedStringWithFormat:NSLocalizedStringFromTableInBundle(@"Error reading data from '%@' in archive", @"UnzipKit", resourcesBundle, @"Detailed error string"),
                            filePath];
        UZKLogError("Error code %d: %{public}@", bytes, detail);
        [self assignError:error code:bytes
                   detail:detail];
        return nil;
    }
    
    UZKLogDebug("%{iec-bytes}d (%d bytes) read", bytes, bytes);
    data.length = bytes;
    return data;
}

- (NSString *)readGlobalComment {
    if (self.unzFile) return [self globalCommentFromReader:self.unzFile];

    NSString *path = self.reservedFileURL.path;
    if (!path) return nil;

    // A standalone comment lookup needs no entry index.
    unzFile archive = unzOpen64(path.UTF8String);
    if (!archive) return [self commentInEmptyArchiveAtPath:path];

    @try {
        return [self globalCommentFromReader:archive];
    } @finally {
        unzClose(archive);
    }
}

- (NSString *)globalCommentFromReader:(unzFile)archive {
    unz_global_info info;
    if (unzGetGlobalInfo(archive, &info) != UNZ_OK || info.size_comment == 0) return nil;
    NSMutableData *buffer = [NSMutableData dataWithLength:info.size_comment + 1];
    if (unzGetGlobalComment(archive, (char *)buffer.mutableBytes, info.size_comment + 1) != (int)info.size_comment) {
        UZKLogError("Failed to read the global archive comment");
        return nil;
    }
    return [UZKArchive figureOutCString:(const char *)buffer.bytes];
}

- (NSString *)commentInEmptyArchiveAtPath:(NSString *)path {
    // MiniZip treats an end-of-central-directory record at offset zero as
    // missing. An empty ZIP consists of just that record and its comment.
    static const uint8_t emptyDirectory[20] = { 'P', 'K', 5, 6 };
    const NSUInteger headerSize = sizeof(emptyDirectory) + sizeof(uint16_t);
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *record = [file readDataUpToLength:headerSize + UINT16_MAX error:nil];
    [file closeAndReturnError:nil];
    if (record.length < headerSize || memcmp(record.bytes, emptyDirectory, sizeof(emptyDirectory)) != 0) return nil;

    const uint8_t *bytes = (const uint8_t *)record.bytes;
    NSUInteger length = (NSUInteger)bytes[20] | ((NSUInteger)bytes[21] << 8);
    if (length == 0 || record.length < headerSize + length) return nil;
    NSMutableData *comment = [NSMutableData dataWithBytes:bytes + headerSize length:length];
    [comment increaseLengthBy:1]; // NUL terminator for the encoding fallback.
    return [UZKArchive figureOutCString:(const char *)comment.bytes];
}



#pragma mark - Misc. Private Methods


- (BOOL)storeFileBookmark:(NSURL *)fileURL error:(NSError * __autoreleasing*)error
{
    UZKCreateActivity("storeFileBookmark");

    // Keep waiters for this path in arrival order. Other aliases resample on wake.
    UZKArchiveAccess *access = self.accessOnCurrentThread;
    if (access.writing) {
        [accessCondition lock];
        id<NSObject> identifier = fileIdentifierAtURL(fileURL);
        for (UZKArchiveAccess *request in accessRequests) {
            if ([access.path isEqualToString:request.path]) request.fileIdentifier = identifier;
        }
        [accessCondition broadcast];
        [accessCondition unlock];
    }

    UZKLogDebug("Creating bookmark");
    NSError *bookmarkError = nil;
    self.fileBookmark = [fileURL bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)0
                          includingResourceValuesForKeys:@[]
                                           relativeToURL:nil
                                                   error:&bookmarkError];

    if (!self.fileBookmark) {
        UZKLogFault("Error creating bookmark for URL %{public}@: %{public}@", fileURL, bookmarkError);
    }

    if (error) {
        *error = bookmarkError;
    }
    
    return self.fileBookmark != nil;
}

+ (NSString *)figureOutCString:(const char *)filenameBytes
{
    UZKCreateActivity("figureOutCString");
    
    UZKLogDebug("Trying out UTF-8");
    NSString *stringValue = [NSString stringWithUTF8String:filenameBytes];
    
    if (!stringValue) {
        UZKLogDebug("Trying out NSWindowsCP1252StringEncoding");
        stringValue = [NSString stringWithCString:filenameBytes
                                         encoding:NSWindowsCP1252StringEncoding];
    }
    
    if (!stringValue) {
        UZKLogDebug("Trying out defaultCStringEncoding");
        stringValue = [NSString stringWithCString:filenameBytes
                                         encoding:[NSString defaultCStringEncoding]];
    }
    
    UZKLogDebug("Returning decomposedStringWithCanonicalMapping");
    return [stringValue decomposedStringWithCanonicalMapping];
}

+ (NSString *)errorNameForErrorCode:(NSInteger)errorCode
{
    NSString *errorName;
    
    switch (errorCode) {
        case UZKErrorCodeZLibError:
            errorName = NSLocalizedStringFromTableInBundle(@"Error reading/writing file", @"UnzipKit", resourcesBundle, @"UZKErrorCodeZLibError");
            break;
            
        case UZKErrorCodeParameterError:
            errorName = NSLocalizedStringFromTableInBundle(@"Parameter error", @"UnzipKit", resourcesBundle, @"UZKErrorCodeParameterError");
            break;
            
        case UZKErrorCodeBadZipFile:
            errorName = NSLocalizedStringFromTableInBundle(@"Bad zip file", @"UnzipKit", resourcesBundle, @"UZKErrorCodeBadZipFile");
            break;
            
        case UZKErrorCodeInternalError:
            errorName = NSLocalizedStringFromTableInBundle(@"Internal error", @"UnzipKit", resourcesBundle, @"UZKErrorCodeInternalError");
            break;
            
        case UZKErrorCodeCRCError:
            errorName = NSLocalizedStringFromTableInBundle(@"The data got corrupted during decompression", @"UnzipKit", resourcesBundle, @"UZKErrorCodeCRCError");
            break;
            
        case UZKErrorCodeArchiveNotFound:
            errorName = NSLocalizedStringFromTableInBundle(@"Can't open archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeArchiveNotFound");
            break;
            
        case UZKErrorCodeFileNavigationError:
            errorName = NSLocalizedStringFromTableInBundle(@"Error navigating through the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileNavigationError");
            break;
            
        case UZKErrorCodeFileNotFoundInArchive:
            errorName = NSLocalizedStringFromTableInBundle(@"Can't find a file in the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileNotFoundInArchive");
            break;
            
        case UZKErrorCodeOutputError:
            errorName = NSLocalizedStringFromTableInBundle(@"Error extracting files from the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeOutputError");
            break;
            
        case UZKErrorCodeOutputErrorPathIsAFile:
            errorName = NSLocalizedStringFromTableInBundle(@"Attempted to extract the archive to a path that is a file, not a directory", @"UnzipKit", resourcesBundle, @"UZKErrorCodeOutputErrorPathIsAFile");
            break;
            
        case UZKErrorCodeInvalidPassword:
            errorName = NSLocalizedStringFromTableInBundle(@"Incorrect password provided", @"UnzipKit", resourcesBundle, @"UZKErrorCodeInvalidPassword");
            break;
            
        case UZKErrorCodeFileRead:
            errorName = NSLocalizedStringFromTableInBundle(@"Error reading a file in the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileRead");
            break;
            
        case UZKErrorCodeFileOpenForWrite:
            errorName = NSLocalizedStringFromTableInBundle(@"Error opening a file in the archive to write it", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileOpenForWrite");
            break;
            
        case UZKErrorCodeFileWrite:
            errorName = NSLocalizedStringFromTableInBundle(@"Error writing a file in the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileWrite");
            break;
            
        case UZKErrorCodeFileCloseWriting:
            errorName = NSLocalizedStringFromTableInBundle(@"Error clonsing a file in the archive after writing it", @"UnzipKit", resourcesBundle, @"UZKErrorCodeFileCloseWriting");
            break;
            
        case UZKErrorCodeDeleteFile:
            errorName = NSLocalizedStringFromTableInBundle(@"Error deleting a file in the archive", @"UnzipKit", resourcesBundle, @"UZKErrorCodeDeleteFile");
            break;
            
        case UZKErrorCodeMixedModeAccess:
            errorName = NSLocalizedStringFromTableInBundle(@"Attempted to read before all writes have completed, or vise-versa", @"UnzipKit", resourcesBundle, @"UZKErrorCodeMixedModeAccess");
            break;
            
        case UZKErrorCodeArchiveBusy:
            errorName = NSLocalizedStringFromTableInBundle(@"Nested archive access would block", @"UnzipKit", resourcesBundle, @"UZKErrorCodeArchiveBusy");
            break;

        case UZKErrorCodePreCRCMismatch:
            errorName = NSLocalizedStringFromTableInBundle(@"The CRC given up front doesn't match the calculated CRC", @"UnzipKit", resourcesBundle, @"UZKErrorCodePreCRCMismatch");
            break;
            
        case UZKErrorCodeDeflate64:
            errorName = NSLocalizedStringFromTableInBundle(@"The archive was compressed with the Deflate64 method, which isn't supported", @"UnzipKit", resourcesBundle, @"UZKErrorCodeDeflate64");
            break;
            
        case UZKErrorCodeAES:
            errorName = NSLocalizedStringFromTableInBundle(@"The archive was compressed with the AES method, which isn't supported", @"UnzipKit", resourcesBundle, @"UZKErrorCodeAES");
            break;
            
        default:
            errorName = [NSString localizedStringWithFormat:
                         NSLocalizedStringFromTableInBundle(@"Unknown error code: %ld", @"UnzipKit", resourcesBundle, @"UnknownErrorCode"), (long)errorCode];
            break;
    }
    
    return errorName;
}

+ (zip_fileinfo)zipFileInfoForDate:(NSDate *)fileDate
                  posixPermissions:(short)permissions
{
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    
    // Use "now" if no date given
    if (!fileDate) {
        fileDate = [NSDate date];
    }
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wassign-enum"

    NSDateComponents *date = [calendar components:(NSCalendarUnit)(NSCalendarUnitSecond |
                                                   NSCalendarUnitMinute |
                                                   NSCalendarUnitHour |
                                                   NSCalendarUnitDay |
                                                   NSCalendarUnitMonth |
                                                   NSCalendarUnitYear)
                                         fromDate:fileDate];

#pragma clang diagnostic pop

    zip_fileinfo zi;
    zi.tmz_date.tm_sec = (uInt)date.second;
    zi.tmz_date.tm_min = (uInt)date.minute;
    zi.tmz_date.tm_hour = (uInt)date.hour;
    zi.tmz_date.tm_mday = (uInt)date.day;
    zi.tmz_date.tm_mon = (uInt)date.month - 1; // 0-indexed
    zi.tmz_date.tm_year = (uInt)date.year;
    zi.internal_fa = 0;
    zi.external_fa = 0;
    zi.dosDate = 0;
    
    if (permissions > 0) {
        unsigned long permissionsMask = (permissions & 0777) << 16;
        zi.external_fa |= permissionsMask;
    }

    return zi;
}

/**
 *  @return Always returns NO
 */
- (BOOL)assignError:(NSError * __autoreleasing*)error
               code:(NSInteger)errorCode
             detail:(NSString *)errorDetail
{
    return [self assignError:error
                        code:errorCode
                      detail:errorDetail
                   underlyer:nil];
}

/**
 *  @return Always returns NO
 */
- (BOOL)assignError:(NSError * __autoreleasing*)error
               code:(NSInteger)errorCode
             detail:(NSString *)errorDetail
          underlyer:(NSError *)underlyingError
{
    if (error) {
        NSString *errorName = [UZKArchive errorNameForErrorCode:errorCode];
        
        // If this error is being re-wrapped, include the original error
        if (!underlyingError && *error && [*error isKindOfClass:[NSError class]]) {
            underlyingError = *error;
        }
        
        NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithDictionary:
                                         @{NSLocalizedFailureReasonErrorKey: errorName,
                                           NSLocalizedDescriptionKey: errorName,
                                           NSLocalizedRecoverySuggestionErrorKey: errorDetail}];
        
        if (self.fileURL) {
            userInfo[NSURLErrorKey] = self.fileURL;
        }
        
        if (underlyingError) {
            userInfo[NSUnderlyingErrorKey] = underlyingError;
        }
        
        *error = [NSError errorWithDomain:UZKErrorDomain
                                     code:errorCode
                                 userInfo:[NSDictionary dictionaryWithDictionary:userInfo]];
    }
    
    return NO;
}

- (BOOL)isDeflate64:(unz_file_info64)file_info
{
    UZKCreateActivity("isDeflate64");
    
    UZKLogDebug("Compression method: %lu", file_info.compression_method);
    return file_info.compression_method == 9;
}

- (BOOL)isAES:(unz_file_info64)file_info
{
    UZKCreateActivity("isAES");
    
    UZKLogDebug("Compression method: %lu", file_info.compression_method);
    return file_info.compression_method == 99;
}

- (NSProgress *)beginProgressOperation:(unsigned long long)totalUnitCount
{
    UZKCreateActivity("-beginProgressOperation:");
    
    NSProgress *progress;
    progress = self.progress;
    self.progress = nil;
    
    if (!progress) {
        progress = [[NSProgress alloc] initWithParent:[NSProgress currentProgress]
                                             userInfo:nil];
    }
    
    if (totalUnitCount > 0) {
        progress.totalUnitCount = totalUnitCount;
    }
    
    progress.cancellable = YES;
    progress.pausable = NO;
    
    return progress;
}


@end


