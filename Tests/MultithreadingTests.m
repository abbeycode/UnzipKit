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

- (void)testHardLinkToNewArchiveHonorsActiveWrite {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"new.zip"];
    NSURL *link = [self.tempDirectory URLByAppendingPathComponent:@"alias.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:url error:nil];
    UZKArchive *reader = [[UZKArchive alloc] initWithURL:link error:nil];
    NSError *error = nil;
    BOOL written = [writer writeIntoBufferAtPath:@"new.txt" error:&error block:
                    ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        if (![[NSFileManager defaultManager] linkItemAtURL:url toURL:link error:actionError]) return NO;
        NSError *readError = nil;
        XCTAssertNil([reader listFilenames:&readError]);
        XCTAssertEqual(readError.code, UZKErrorCodeMixedModeAccess);
        return YES;
    }];
    XCTAssertTrue(written, @"%@", error);
    XCTAssertEqualObjects([reader listFilenames:&error], (@[@"new.txt"]), @"%@", error);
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
