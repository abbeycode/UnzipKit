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
