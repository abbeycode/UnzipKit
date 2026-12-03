//
//  MultithreadingTests.m
//  UnzipKit
//
//  Created by Dov Frankel on 7/16/15.
//  Copyright (c) 2015 Abbey Code. All rights reserved.
//

#import "UZKArchiveTestCase.h"
@import UnzipKit;
#import "UnzipKitMacros.h"

@interface UZKArchive (FileAccessTesting)
- (NSURL *)reservedFileURL;
- (BOOL)storeFileBookmark:(NSURL *)url error:(NSError **)error;
@end

// Pause a first write after admission, or after the file appears but before bookmarking it.
@interface FirstWriteArchive : UZKArchive
@property (nonatomic, copy) dispatch_block_t beforeOpeningFile;
@property (nonatomic, copy) dispatch_block_t beforeStoringBookmark;
@end

@implementation FirstWriteArchive
- (NSURL *)reservedFileURL {
    dispatch_block_t beforeOpen = self.beforeOpeningFile;
    self.beforeOpeningFile = nil;
    if (beforeOpen) beforeOpen();
    return super.reservedFileURL;
}

- (BOOL)storeFileBookmark:(NSURL *)url error:(NSError **)error {
    dispatch_block_t beforeBookmark = self.beforeStoringBookmark;
    self.beforeStoringBookmark = nil;
    if (beforeBookmark) beforeBookmark();
    return [super storeFileBookmark:url error:error];
}
@end

@interface QueuedReaderArchive : UZKArchive
@property (nonatomic, strong) dispatch_semaphore_t resolvedURL;
@end

@implementation QueuedReaderArchive
- (NSURL *)fileURL {
    NSURL *url = super.fileURL;
    if (self.resolvedURL) dispatch_semaphore_signal(self.resolvedURL);
    return url;
}
@end

@interface MultithreadingTests : UZKArchiveTestCase
@end

@implementation MultithreadingTests

- (void)testReadFromAnotherInstanceDuringBufferedWrite {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"shared.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:url error:nil];
    UZKArchive *reader = [[UZKArchive alloc] initWithURL:url error:nil];
    NSData *payload = [@"written in the callback" dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_semaphore_t readerStarted = dispatch_semaphore_create(0);
    dispatch_group_t read = dispatch_group_create();

    NSError *writeError = nil;
    BOOL written = [writer writeIntoBufferAtPath:@"entry.txt" error:&writeError block:
                    ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        if (!writeData(payload.bytes, (unsigned int)payload.length)) return NO;

        dispatch_group_async(read, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            dispatch_semaphore_signal(readerStarted);
            NSError *readError = nil;
            NSData *data = [reader extractDataFromFile:@"entry.txt" error:&readError];
            XCTAssertNil(readError);
            XCTAssertEqualObjects(data, payload);
        });
        XCTAssertEqual(dispatch_semaphore_wait(readerStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
        // The central directory is written only after this callback returns.
        XCTAssertNotEqual(dispatch_group_wait(read, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)), 0L);
        return YES;
    }];

    XCTAssertTrue(written);
    XCTAssertNil(writeError);
    XCTAssertEqual(dispatch_group_wait(read, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
}

- (void)testQueuedReaderReservesRenamedArchive {
    NSURL *original = self.testFileURLs[@"Test Archive.zip"];
    NSURL *renamed = [self.tempDirectory URLByAppendingPathComponent:@"renamed.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:original error:nil];
    QueuedReaderArchive *reader = [[QueuedReaderArchive alloc] initWithURL:original error:nil];
    reader.resolvedURL = dispatch_semaphore_create(0);
    dispatch_group_t reading = dispatch_group_create();

    NSError *error = nil;
    BOOL written = [writer writeIntoBufferAtPath:@"first" error:&error block:
                    ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **writeError) {
        dispatch_group_async(reading, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSError *readError = nil;
            __block BOOL enumerated = NO;
            BOOL read = [reader performOnFilesInArchive:^(UZKFileInfo *info, BOOL *stop) {
                *stop = YES;
                enumerated = YES;
                UZKArchive *other = [[UZKArchive alloc] initWithURL:renamed error:nil];
                NSError *nestedError = nil;
                XCTAssertFalse([other writeData:NSData.data filePath:@"nested" error:&nestedError]);
                XCTAssertEqualObjects(nestedError.domain, UZKErrorDomain);
                XCTAssertEqual(nestedError.code, UZKErrorCodeMixedModeAccess);
            } error:&readError];
            XCTAssertTrue(read, @"%@", readError);
            XCTAssertTrue(enumerated);
        });

        XCTAssertEqual(dispatch_semaphore_wait(reader.resolvedURL, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
        XCTAssertNotEqual(dispatch_group_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)), 0L);
        BOOL moved = [NSFileManager.defaultManager moveItemAtURL:original toURL:renamed error:writeError];
        XCTAssertTrue(moved, @"%@", *writeError);
        return moved;
    }];
    XCTAssertTrue(written, @"%@", error);
    XCTAssertEqual(dispatch_group_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
}

- (void)testOverwritesFromDifferentInstancesKeepOneEntry {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"overwrites.zip"];
    dispatch_group_t writes = dispatch_group_create();
    for (NSUInteger index = 0; index < 8; index++) {
        dispatch_group_async(writes, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:nil];
            NSString *name = [NSString stringWithFormat:@"writer-%lu", (unsigned long)index];
            NSData *data = [name dataUsingEncoding:NSUTF8StringEncoding];
            NSError *error = nil;
            XCTAssertTrue([archive writeData:data filePath:name error:&error], @"%@", error);
            XCTAssertTrue([archive writeData:data filePath:@"latest" error:&error], @"%@", error);
        });
    }
    XCTAssertEqual(dispatch_group_wait(writes, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0L);

    UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:nil];
    NSError *error = nil;
    NSArray *names = [archive listFilenames:&error];
    XCTAssertNil(error);
    XCTAssertEqual(names.count, 9U);
    NSMutableArray<NSData *> *payloads = [NSMutableArray array];
    for (NSUInteger index = 0; index < 8; index++) {
        NSString *name = [NSString stringWithFormat:@"writer-%lu", (unsigned long)index];
        NSData *expected = [name dataUsingEncoding:NSUTF8StringEncoding];
        [payloads addObject:expected];
        XCTAssertEqualObjects([archive extractDataFromFile:name error:&error], expected, @"%@", error);
    }
    NSData *latest = [archive extractDataFromFile:@"latest" error:&error];
    XCTAssertTrue(latest && [payloads containsObject:latest], @"%@", error);
}

- (void)testIndependentOperationsCanFinishDuringRead {
    NSURL *url = self.testFileURLs[@"Test Archive.zip"];
    UZKArchive *firstReader = [[UZKArchive alloc] initWithURL:url error:nil];
    UZKArchive *secondReader = [[UZKArchive alloc] initWithURL:url error:nil];
    NSURL *otherURL = [self.tempDirectory URLByAppendingPathComponent:@"another.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:otherURL error:nil];

    dispatch_group_t independent = dispatch_group_create();
    NSError *error = nil;
    BOOL read = [firstReader performOnDataInArchive:^(UZKFileInfo *info, NSData *data, BOOL *stop) {
        *stop = YES;
        dispatch_group_async(independent, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSError *innerError = nil;
            XCTAssertEqualObjects([secondReader extractData:info error:&innerError], data, @"%@", innerError);
            XCTAssertTrue([writer writeData:data filePath:info.filename error:&innerError], @"%@", innerError);
        });
        XCTAssertEqual(dispatch_group_wait(independent, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
    } error:&error];
    XCTAssertTrue(read, @"%@", error);
    XCTAssertEqual(dispatch_group_wait(independent, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
}

- (void)testOppositeDirectionCopiesReturnBusyInsideReadCallbacks {
    NSArray<NSURL *> *urls = @[self.testFileURLs[@"Test Archive.zip"], self.testFileURLs[@"Comments Archive.zip"]];
    dispatch_group_t reading = dispatch_group_create();
    dispatch_group_t attemptedWrites = dispatch_group_create();
    dispatch_group_t copies = dispatch_group_create();
    for (NSUInteger i = 0; i < urls.count; i++) {
        dispatch_group_enter(reading);
        dispatch_group_enter(attemptedWrites);
    }
    for (NSUInteger i = 0; i < urls.count; i++) {
        dispatch_group_async(copies, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            UZKArchive *source = [[UZKArchive alloc] initWithURL:urls[i] error:nil];
            UZKArchive *destination = [[UZKArchive alloc] initWithURL:urls[1 - i] error:nil];
            NSError *readError = nil;
            BOOL read = [source performOnDataInArchive:^(UZKFileInfo *info, NSData *data, BOOL *stop) {
                *stop = YES;
                dispatch_group_leave(reading);
                XCTAssertEqual(dispatch_group_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
                NSError *writeError = nil;
                XCTAssertFalse([destination writeData:data filePath:@"copy" error:&writeError]);
                XCTAssertEqualObjects(writeError.domain, UZKErrorDomain);
                XCTAssertEqual(writeError.code, UZKErrorCodeArchiveBusy);
                // Keep both source reads open until both nested writes have returned.
                dispatch_group_leave(attemptedWrites);
                XCTAssertEqual(dispatch_group_wait(attemptedWrites, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
            } error:&readError];
            XCTAssertTrue(read, @"%@", readError);
        });
    }
    XCTAssertEqual(dispatch_group_wait(copies, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)), 0L);
    XCTAssertEqual(dispatch_group_wait(attemptedWrites, DISPATCH_TIME_NOW), 0L);
}

- (void)testConcurrentFirstWritesWithEquivalentFilenames {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    NSURL *url = nil;
    NSURL *alias = nil;
    BOOL equivalent = NO;
    // Prefer the reported sigma spellings. Case-sensitive APFS still recognizes canonical equivalents.
    for (NSArray<NSString *> *names in @[@[@"sigma-ς.zip", @"sigma-σ.zip"], @[@"caf\u00e9.zip", @"cafe\u0301.zip"]]) {
        url = [self.tempDirectory URLByAppendingPathComponent:names[0]];
        alias = [self.tempDirectory URLByAppendingPathComponent:names[1]];
        XCTAssertTrue([[NSData data] writeToURL:url options:0 error:&error], @"%@", error);
        equivalent = [fm fileExistsAtPath:alias.path];
        XCTAssertTrue([fm removeItemAtURL:url error:&error], @"%@", error);
        if (equivalent) break;
    }
    XCTSkipUnless(equivalent, @"This volume treats both pairs of filenames as distinct");

    FirstWriteArchive *first = [[FirstWriteArchive alloc] initWithURL:url error:nil];
    UZKArchive *second = [[UZKArchive alloc] initWithURL:alias error:nil];
    dispatch_group_t otherWrite = dispatch_group_create();
    dispatch_semaphore_t attempting = dispatch_semaphore_create(0);
    first.beforeOpeningFile = ^{
        dispatch_group_async(otherWrite, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSError *writeError = nil;
            dispatch_semaphore_signal(attempting);
            XCTAssertTrue([second writeData:[NSData data] filePath:@"second" error:&writeError], @"%@", writeError);
        });
        XCTAssertEqual(dispatch_semaphore_wait(attempting, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
        XCTAssertNotEqual(dispatch_group_wait(otherWrite, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)), 0L);
    };
    XCTAssertTrue([first writeData:[NSData data] filePath:@"first" error:&error], @"%@", error);
    XCTAssertEqual(dispatch_group_wait(otherWrite, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
    XCTAssertEqualObjects([second listFilenames:&error], (@[@"first", @"second"]), @"%@", error);
}

- (void)testHardLinkToNewArchiveHonorsWriteBeforeBookmark {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"new.zip"];
    NSURL *link = [self.tempDirectory URLByAppendingPathComponent:@"alias.zip"];
    FirstWriteArchive *writer = [[FirstWriteArchive alloc] initWithURL:url error:nil];
    UZKArchive *reader = [[UZKArchive alloc] initWithURL:link error:nil];
    dispatch_group_t read = dispatch_group_create();
    dispatch_semaphore_t attempting = dispatch_semaphore_create(0);
    writer.beforeStoringBookmark = ^{
        NSError *linkError = nil;
        XCTAssertTrue([NSFileManager.defaultManager linkItemAtURL:url toURL:link error:&linkError], @"%@", linkError);
        NSError *readError = nil;
        XCTAssertNil([reader listFilenames:&readError]);
        XCTAssertEqual(readError.code, UZKErrorCodeMixedModeAccess);
        dispatch_group_async(read, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSError *otherError = nil;
            dispatch_semaphore_signal(attempting);
            XCTAssertEqualObjects([reader listFilenames:&otherError], (@[@"new.txt"]), @"%@", otherError);
        });
        XCTAssertEqual(dispatch_semaphore_wait(attempting, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
        XCTAssertNotEqual(dispatch_group_wait(read, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)), 0L);
    };
    NSError *error = nil;
    XCTAssertTrue([writer writeData:[NSData data] filePath:@"new.txt" error:&error], @"%@", error);
    XCTAssertEqual(dispatch_group_wait(read, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
}

- (void)testFirstWritesToDifferentFilesCanOverlap {
    FirstWriteArchive *first = [[FirstWriteArchive alloc] initWithURL:[self.tempDirectory URLByAppendingPathComponent:@"first.zip"] error:nil];
    UZKArchive *second = [[UZKArchive alloc] initWithURL:[self.tempDirectory URLByAppendingPathComponent:@"second.zip"] error:nil];
    dispatch_group_t otherWrite = dispatch_group_create();
    dispatch_semaphore_t attempting = dispatch_semaphore_create(0);
    first.beforeOpeningFile = ^{
        dispatch_group_async(otherWrite, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSError *writeError = nil;
            dispatch_semaphore_signal(attempting);
            XCTAssertTrue([second writeData:[NSData data] filePath:@"second" error:&writeError], @"%@", writeError);
        });
        XCTAssertEqual(dispatch_semaphore_wait(attempting, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
    };
    NSError *error = nil;
    XCTAssertTrue([first writeIntoBufferAtPath:@"first" error:&error block:
                   ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        XCTAssertEqual(dispatch_group_wait(otherWrite, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L,
                       @"The second write must finish while the first archive is still open");
        return YES;
    }], @"%@", error);
    XCTAssertEqual(dispatch_group_wait(otherWrite, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
    XCTAssertEqualObjects([second listFilenames:&error], (@[@"second"]), @"%@", error);
}

- (void)testNestedAccessThroughHardLinkHonorsWriteMode {
    NSURL *url = self.testFileURLs[@"Test Archive.zip"];
    NSURL *link = [self.tempDirectory URLByAppendingPathComponent:@"linked.zip"];
    NSError *error = nil;
    XCTAssertTrue([[NSFileManager defaultManager] linkItemAtURL:url toURL:link error:&error], @"%@", error);
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:url error:nil];
    UZKArchive *other = [[UZKArchive alloc] initWithURL:link error:nil];

    BOOL written = [writer writeIntoBufferAtPath:@"new.txt" error:&error block:
                    ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        NSError *readError = nil;
        XCTAssertNil([other listFilenames:&readError]);
        XCTAssertEqual(readError.code, UZKErrorCodeMixedModeAccess);

        NSError *deleteError = nil;
        XCTAssertFalse([other deleteFile:@"Test File A.txt" error:&deleteError]);
        XCTAssertEqual(deleteError.code, UZKErrorCodeFileWrite);
        return YES;
    }];
    XCTAssertTrue(written, @"%@", error);
    XCTAssertTrue([[other listFilenames:&error] containsObject:@"Test File A.txt"], @"%@", error);
}


#if !TARGET_OS_IPHONE
- (void)testMultithreading {
    UZKArchive *largeArchiveA = [[UZKArchive alloc] initWithURL:[self largeArchive] error:nil];
    UZKArchive *largeArchiveB = [[UZKArchive alloc] initWithURL:[self largeArchive] error:nil];
    UZKArchive *largeArchiveC = [[UZKArchive alloc] initWithURL:[self largeArchive] error:nil];
    
    XCTestExpectation *expectationA = [self expectationWithDescription:@"A finished"];
    XCTestExpectation *expectationB = [self expectationWithDescription:@"B finished"];
    XCTestExpectation *expectationC = [self expectationWithDescription:@"C finished"];
    
    NSBlockOperation *enumerateA = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveA performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration A");
        [expectationA fulfill];
    }];
    
    NSBlockOperation *enumerateB = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveB performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration B");
        [expectationB fulfill];
    }];
    
    NSBlockOperation *enumerateC = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveC performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration C");
        [expectationC fulfill];
    }];
    
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 3;
    queue.suspended = YES;
    
    [queue addOperation:enumerateA];
    [queue addOperation:enumerateB];
    [queue addOperation:enumerateC];
    
    queue.suspended = NO;
    
    [self waitForExpectationsWithTimeout:30 handler:^(NSError *error) {
        if (error) {
            UZKLogError("Error while waiting for expectations: %@", error);
        }
    }];
}

- (void)testMultithreading_SingleFile {
    NSURL *largeArchiveURL = [self largeArchive];
    
    UZKArchive *largeArchiveA = [[UZKArchive alloc] initWithURL:largeArchiveURL error:nil];
    UZKArchive *largeArchiveB = [[UZKArchive alloc] initWithURL:largeArchiveURL error:nil];
    UZKArchive *largeArchiveC = [[UZKArchive alloc] initWithURL:largeArchiveURL error:nil];
    
    XCTestExpectation *expectationA = [self expectationWithDescription:@"A finished"];
    XCTestExpectation *expectationB = [self expectationWithDescription:@"B finished"];
    XCTestExpectation *expectationC = [self expectationWithDescription:@"C finished"];
    
    NSBlockOperation *enumerateA = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveA performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration A");
        [expectationA fulfill];
    }];
    
    NSBlockOperation *enumerateB = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveB performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration B");
        [expectationB fulfill];
    }];
    
    NSBlockOperation *enumerateC = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchiveC performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration C");
        [expectationC fulfill];
    }];
    
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 3;
    queue.suspended = YES;
    
    [queue addOperation:enumerateA];
    [queue addOperation:enumerateB];
    [queue addOperation:enumerateC];
    
    queue.suspended = NO;
    
    [self waitForExpectationsWithTimeout:30 handler:^(NSError *error) {
        if (error) {
            UZKLogError("Error while waiting for expectations: %@", error);
        }
    }];
}

- (void)testMultithreading_SingleArchiveObject {
    
    UZKArchive *largeArchive = [[UZKArchive alloc] initWithURL:[self largeArchive] error:nil];
    
    XCTestExpectation *expectationA = [self expectationWithDescription:@"A finished"];
    XCTestExpectation *expectationB = [self expectationWithDescription:@"B finished"];
    XCTestExpectation *expectationC = [self expectationWithDescription:@"C finished"];
    
    NSBlockOperation *enumerateA = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchive performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration A");
        [expectationA fulfill];
    }];
    
    NSBlockOperation *enumerateB = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchive performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration B");
        [expectationB fulfill];
    }];
    
    NSBlockOperation *enumerateC = [NSBlockOperation blockOperationWithBlock:^{
        NSError *error = nil;
        [largeArchive performOnDataInArchive:^(UZKFileInfo *fileInfo, NSData *fileData, BOOL *stop) {
            UZKLogInfo("File name: %@", fileInfo.filename);
        } error:&error];
        
        XCTAssertNil(error, @"Failed enumeration C");
        [expectationC fulfill];
    }];
    
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 3;
    queue.suspended = YES;
    
    [queue addOperation:enumerateA];
    [queue addOperation:enumerateB];
    [queue addOperation:enumerateC];
    
    queue.suspended = NO;
    
    [self waitForExpectationsWithTimeout:30 handler:^(NSError *error) {
        if (error) {
            UZKLogError("Error while waiting for expectations: %@", error);
        }
    }];
}
#endif


@end
