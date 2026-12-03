//
//  CommentsTests.m
//  UnzipKit
//
//  Created by Dov Frankel on 7/16/15.
//  Copyright (c) 2015 Abbey Code. All rights reserved.
//

#import "UZKArchiveTestCase.h"
#import "zip.h"
@import UnzipKit;

@interface CommentsTests : UZKArchiveTestCase
@end

@implementation CommentsTests


- (void)testGlobalComment_Read
{
    UZKArchive *commentArchive = [[UZKArchive alloc] initWithURL:self.testFileURLs[@"Comments Archive.zip"] error:nil];
    
    NSString *comment = commentArchive.comment;
    XCTAssertNotNil(comment, @"No comment returned from archive");
    XCTAssertGreaterThan(comment.length, (NSUInteger)0, @"Comment has no content");
}

- (void)testMetadataAfterRenameDuringEnumeration
{
    NSURL *original = self.testFileURLs[@"Comments Archive.zip"];
    NSURL *renamed = [self.tempDirectory URLByAppendingPathComponent:@"renamed.zip"];
    UZKArchive *archive = [[UZKArchive alloc] initWithURL:original error:nil];
    NSError *error = nil;
    NSArray *names = [archive listFilenames:&error];
    XCTAssertGreaterThan(names.count, 0U, @"%@", error);
    NSString *comment = archive.comment;
    XCTAssertNotNil(comment);

    NSMutableSet *visited = [NSMutableSet set];
    BOOL read = [archive performOnFilesInArchive:^(UZKFileInfo *info, BOOL *stop) {
        if (visited.count == 0) {
            NSError *nestedError = nil;
            XCTAssertTrue([NSFileManager.defaultManager moveItemAtURL:original toURL:renamed error:&nestedError], @"%@", nestedError);
            XCTAssertEqualObjects([archive listFilenames:&nestedError], names, @"%@", nestedError);
            XCTAssertEqualObjects(archive.comment, comment);
        }
        [visited addObject:info.filename];
    } error:&error];
    XCTAssertTrue(read, @"%@", error);
    XCTAssertEqualObjects(visited, [NSSet setWithArray:names]);
}

- (void)testGlobalComment_ReadWhenNonePresent
{
    UZKArchive *commentFreeArchive = [[UZKArchive alloc] initWithURL:self.testFileURLs[@"Test Archive.zip"] error:nil];
    
    NSString *comment = commentFreeArchive.comment;
    XCTAssertNil(comment, @"Comment returned from archive that should have none");
}

- (void)testGlobalComment_Write
{
    UZKArchive *commentArchive = [[UZKArchive alloc] initWithURL:self.testFileURLs[@"Test Archive.zip"] error:nil];
    
    NSString *originalComment = commentArchive.comment;
    XCTAssertNil(originalComment, @"Comment returned from archive that should have none");
    
    NSString *expectedComment = @"Fünky unicode stuff";
    commentArchive.comment = expectedComment;
    
    UZKArchive *newArchiveInstance = [[UZKArchive alloc] initWithURL:commentArchive.fileURL error:nil];

    NSString *updatedComment = newArchiveInstance.comment.decomposedStringWithCanonicalMapping;
    XCTAssertEqualObjects(updatedComment, expectedComment.decomposedStringWithCanonicalMapping,
                          @"Wrong comment read from archive");
}

- (void)testWritePreservesCommentChangedByAnotherInstance {
    NSURL *url = self.testFileURLs[@"Comments Archive.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:url error:nil];
    UZKArchive *editor = [[UZKArchive alloc] initWithURL:url error:nil];
    XCTAssertNotNil(writer.comment);

    editor.comment = @"updated";
    XCTAssertEqualObjects(writer.comment, @"updated");
    NSError *error = nil;
    BOOL written = [writer writeIntoBufferAtPath:@"empty.txt" error:&error block:
                    ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        XCTAssertEqualObjects(writer.comment, @"updated");
        return YES;
    }];
    XCTAssertTrue(written, @"%@", error);
    XCTAssertEqualObjects(editor.comment, @"updated");
}

- (void)testCommentSetBeforeFirstEntry {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"new.zip"];
    UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:nil];
    archive.comment = @"before the first entry";
    XCTAssertEqualObjects(archive.comment, @"before the first entry");

    UZKArchive *other = [[UZKArchive alloc] initWithURL:url error:nil];
    XCTAssertEqualObjects(other.comment, archive.comment);
    NSError *error = nil;
    XCTAssertTrue([other writeData:[NSData data] filePath:@"empty.txt" error:&error], @"%@", error);
    XCTAssertEqualObjects(other.comment, @"before the first entry");
}

- (void)testBufferedWriterCanSetAndClearItsComment {
    NSURL *url = self.testFileURLs[@"Test Archive.zip"];
    UZKArchive *writer = [[UZKArchive alloc] initWithURL:url error:nil];
    writer.comment = @"original";
    NSError *error = nil;
    XCTAssertTrue([writer writeIntoBufferAtPath:@"first" error:&error block:
                   ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        writer.comment = @"edited in callback";
        XCTAssertEqualObjects(writer.comment, @"edited in callback");
        return YES;
    }], @"%@", error);
    UZKArchive *reader = [[UZKArchive alloc] initWithURL:url error:nil];
    XCTAssertEqualObjects(reader.comment, @"edited in callback");

    XCTAssertTrue([writer writeIntoBufferAtPath:@"second" error:&error block:
                   ^BOOL(BOOL (^writeData)(const void *, unsigned int), NSError **actionError) {
        writer.comment = nil;
        XCTAssertNil(writer.comment);
        return YES;
    }], @"%@", error);
    XCTAssertNil(reader.comment);
}

#if !TARGET_OS_IPHONE
- (BOOL)runPython:(NSString *)script archiveURL:(NSURL *)url {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
    task.arguments = @[@"-c", script, url.path];
    NSError *error = nil;
    BOOL launched = [task launchAndReturnError:&error];
    XCTAssertTrue(launched, @"%@", error);
    if (!launched) return NO;
    [task waitUntilExit];
    XCTAssertEqual(task.terminationStatus, 0);
    return task.terminationStatus == 0;
}

- (void)testEditCommentOnZIP64ArchiveWith65536Entries {
    NSURL *url = [self.tempDirectory URLByAppendingPathComponent:@"many-entries.zip"];
    NSString *create = @"import sys, zipfile\n"
                        "with zipfile.ZipFile(sys.argv[1], 'w') as archive:\n"
                        "    for i in range(65536):\n"
                        "        archive.writestr(str(i), b'')\n"
                        "    archive.comment = b'original comment'\n";
    if (![self runPython:create archiveURL:url]) return;

    NSError *error = nil;
    UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:&error];
    XCTAssertEqualObjects(archive.comment, @"original comment", @"%@", error);
    archive.comment = @"edited comment";
    XCTAssertEqualObjects(archive.comment, @"edited comment");

    NSString *verify = @"import sys, zipfile\n"
                        "with zipfile.ZipFile(sys.argv[1]) as archive:\n"
                        "    assert archive.comment == b'edited comment', archive.comment\n"
                        "    assert len(archive.infolist()) == 65536\n"
                        "    assert archive.read('65535') == b''\n";
    [self runPython:verify archiveURL:url];
}

- (void)testZIP64CommentSurvivesAppend {
    // Use a sparse prefix to put the central directory past the 32-bit offset limit.
    NSURL *url = [self emptyTextFileOfLength:UINT32_MAX];
    zipFile seed = zipOpen64(url.fileSystemRepresentation, APPEND_STATUS_CREATEAFTER);
    XCTAssertNotEqual(seed, NULL);
    if (!seed) return;
    XCTAssertEqual(zipClose(seed, "original comment"), ZIP_OK);

    NSError *error = nil;
    UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:&error];
    XCTAssertEqualObjects(archive.comment, @"original comment");
    NSString *edited = [@"edited ZIP64 comment" stringByPaddingToLength:UINT16_MAX withString:@"." startingAtIndex:0];
    archive.comment = edited;
    XCTAssertEqualObjects(archive.comment, edited);
    XCTAssertTrue([archive writeData:[NSData data] filePath:@"entry" error:&error], @"%@", error);

    NSPipe *output = [NSPipe pipe];
    NSTask *unzip = [[NSTask alloc] init];
    unzip.executableURL = [NSURL fileURLWithPath:@"/usr/bin/unzip"];
    unzip.arguments = @[@"-z", url.path];
    unzip.standardOutput = output;
    BOOL launched = [unzip launchAndReturnError:&error];
    XCTAssertTrue(launched, @"%@", error);
    if (!launched) return;
    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    [unzip waitUntilExit];
    XCTAssertEqual(unzip.terminationStatus, 0);
    NSString *listing = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    XCTAssertTrue([listing containsString:edited]);
}
#endif


@end
