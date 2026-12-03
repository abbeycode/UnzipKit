[![CircleCI](https://circleci.com/gh/abbeycode/UnzipKit/tree/v2.0.svg?style=svg)](https://app.circleci.com/pipelines/github/abbeycode/UnzipKit?branch=v2.0)

# About

UnzipKit is an Objective-C `zlib` wrapper for compressing and decompressing Zip files on macOS, iOS, and visionOS. It's based on the [AgileBits fork](https://github.com/AgileBits/objective-zip) of [Objective-Zip](http://code.google.com/p/objective-zip/), developed by [Flying Dolphin Studio](http://www.flyingdolphinstudio.com).

It provides the following over Objective-Zip:

* A simpler API, with only a handful of methods, and no incantations to remember
* The ability to delete files in an archive, including overwriting an existing file
* Pervasive use of blocks, making iteration simple
* Full documentation for all methods
* Pervasive use of `NSError`, instead of throwing exceptions

# Installation

UnzipKit 2.0 supports macOS 12+, iOS 15+, and visionOS 1.0+.

CocoaPods is no longer available for UnzipKit 2.0. If your app uses the UnzipKit pod, remove its entry from your Podfile and run `pod install` to unlink it. Then add UnzipKit using [Swift Package Manager](#swift-package-manager) or [Carthage](#carthage).

## Swift Package Manager

Use Swift tools 6.2 or later.

In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/abbeycode/UnzipKit.git`, select the `v2.0` branch, and add the **UnzipKit** product to your target. In a package manifest, use the same branch until a release tag includes the package.

```swift
// Package dependencies
.package(url: "https://github.com/abbeycode/UnzipKit.git", branch: "v2.0")

// Target dependencies
.product(name: "UnzipKit", package: "UnzipKit")
```

## Carthage

Add the `v2.0` branch to your Cartfile and build with `--use-xcframeworks`.

    github "abbeycode/UnzipKit" "v2.0"

When you pin a release in your Cartfile, `carthage bootstrap --use-xcframeworks --no-use-binaries` builds the framework with the same version and build number as the published XCFramework. If Carthage’s cached tag is missing, run `carthage checkout` from your app and rebuild.

For a native visionOS app, run `carthage update UnzipKit --use-xcframeworks --platform visionOS` and add `Carthage/Build/UnzipKit.xcframework` to your target. The release asset, `UnzipKit.xcframework.zip`, includes separate slices for Apple Vision Pro and the visionOS Simulator.

## Privacy manifest

Swift Package Manager and Carthage both include `PrivacyInfo.xcprivacy`. UnzipKit collects no data and does no tracking. During extraction, it restores each file’s modification date from the ZIP entry. The manifest declares this use for files in app containers (`C617.1`) and in locations the user grants access to (`3B52.1`).

## Demo

To run the iOS demo, open [UnzipKitDemo.xcodeproj](UnzipKitDemo/UnzipKitDemo.xcodeproj) and run the `UnzipKitDemo` scheme. It uses the Swift package from the same checkout.

# Deleting files

Using the method `-deleteFile:error:` currently creates a new copy of the archive in a temporary location, without the deleted file, then replaces the original archive. By default, all methods to write data perform a delete on the file name they write before archiving the new data. You can turn this off by calling the overload with an `overwrite` argument, setting it to `NO`. This will not remove the original copy of that file, though, causing the archive to grow with each write of the same file name.

If that's not a concern, such as when creating a new archive from scratch, it would improve performance, particularly for archives with a large number of files.

```Objective-C
NSError *archiveError = nil;
UZKArchive *archive = [UZKArchive zipArchiveAtPath:@"An Archive.zip" error:&archiveError];
BOOL deleteSuccessful = [archive deleteFile:@"dir/anotherFilename.jpg"
                                      error:&error];
```

# Detecting Zip files

You can quickly and efficiently check whether a file at a given path or URL is a Zip archive:

```Objective-C
BOOL fileAtPathIsArchive = [UZKArchive pathIsAZip:@"some/file.zip"];

NSURL *url = [NSURL fileURLWithPath:@"some/file.zip"];
BOOL fileAtURLIsArchive = [UZKArchive urlIsAZip:url];
```

# Reading Zip contents

```Objective-C
NSError *archiveError = nil;
UZKArchive *archive = [UZKArchive zipArchiveAtPath:@"An Archive.zip" error:&archiveError];
NSError *error = nil;
```

You can use UnzipKit to perform these read-only operations:

* List the contents of the archive
    ```Objective-C
    NSArray<NSString*> *filesInArchive = [archive listFilenames:&error];
    ```
    
* Extract all files to disk

    ```Objective-C
    BOOL extractFilesSuccessful = [archive extractFilesTo:@"some/directory"
                                                overWrite:NO
                                                    error:&error];
    ```

* Extract each archived file into memory

    ```Objective-C
    NSData *extractedData = [archive extractDataFromFile:@"a file in the archive.jpg"
                                                   error:&error];
    ```

# Modifying archives

```Objective-C
NSError *archiveError = nil;
UZKArchive *archive = [UZKArchive zipArchiveAtPath:@"An Archive.zip" error:&archiveError];
NSError *error = nil;
NSData *someFile = // Some data to write
```

You can also modify Zip archives:

* Write an in-memory `NSData` into the archive

    ```Objective-C
    BOOL success = [archive writeData:someFile
                             filePath:@"dir/filename.jpg"
                                error:&error];
    ```
* Write an in-memory `NSData` into the archive with custom properties

    **Objective-C**

    ```Objective-C
    ZipFileProperties *props = [[ZipFileProperties alloc] init:someFile];
    props.password = @"secret";
        
    BOOL success = [archive writeData:someFile
                             filePath:@"dir/filename.jpg"
                                error:&error];
    ```

    **Swift**

    ```Swift
    do {
        let props = ZipFileProperties(filePath)
        props.password = "secret"
        try archive.write(someFile, props: props)
    } catch let error as NSError {
        NSLog("Error writing to file \(filePath): \(error)")
    }
    ```
* Write data as a stream to the archive (from disk or over the network), using a block:

    ```Objective-C
    BOOL success = [archive writeIntoBufferAtPath:@"dir/filename.png"
                                            error:&error
                                            block:
        ^BOOL(BOOL(^writeData)(const void *bytes, unsigned int length), NSError**(actionError)) {
            for (NSUInteger i = 0; i <= someFile.length; i += bufferSize) {
                const void *bytes = // some data
                unsigned int length = // length of data

                if (/* Some error occurred reading the data */) {
                    *actionError = // Any error that was produced, or make your own
                    return NO;
                }

                if (!writeData(&bytes, length)) {
                    return NO;
                }
            }

            return YES;
        }];
    ```
* Delete files from the archive

    ```Objective-C
    BOOL success = [archive deleteFile:@"No-good-file.txt" error:&error];
    ```


# Progress Reporting

The following methods support `NSProgress` and `NSProgressReporting`:

* `extractFilesTo:overwrite:error:`
* `extractData:error:`
* `extractDataFromFile:error:`
* `performOnFilesInArchive:error:`
* `performOnDataInArchive:error:`
* `extractBufferedDataFromFile:error:action:`
* `writeData:filePath:error:`*
* `writeData:props:error:`*

_* the `writeData...` methods don't support cancellation like the read-only methods do

## Using implicit `NSProgress` hierarchy

You can create your own instance of `NSProgress` and observe its `fractionCompleted` property with KVO to monitor progress like so:

```Objective-C
    static void *ExtractDataContext = &ExtractDataContext;

    UZKArchive *archive = [[UZKArchive alloc] initWithURL:aFileURL error:nil];

    NSProgress *extractDataProgress = [NSProgress progressWithTotalUnitCount:1];
    [extractDataProgress becomeCurrentWithPendingUnitCount:1];
    
    NSString *observedSelector = NSStringFromSelector(@selector(fractionCompleted));
    
    [extractDataProgress addObserver:self
                          forKeyPath:observedSelector
                             options:NSKeyValueObservingOptionInitial
                             context:ExtractDataContext];
    
    NSError *extractError = nil;
    NSData *data = [archive extractDataFromFile:firstFile error:&extractError];

    [extractDataProgress resignCurrent];
    [extractDataProgress removeObserver:self forKeyPath:observedSelector];
```

## Using your own explicit `NSProgress` instance

If you don't have a hierarchy of `NSProgress` instances, or if you want to observe more details during progress updates in `extractFilesTo:overwrite:error:`, you can create your own instance of `NSProgress` and set the `UZKArchive` instance's `progress` property, like so:

```Objective-C
    static void *ExtractFilesContext = &ExtractFilesContext;

    UZKArchive *archive = [[UZKArchive alloc] initWithURL:aFileURL error:nil];
    
    NSProgress *extractFilesProgress = [NSProgress progressWithTotalUnitCount:1];
    archive.progress = extractFilesProgress;
    
    NSString *observedSelector = NSStringFromSelector(@selector(localizedDescription));
    
    [self.descriptionsReported removeAllObjects];
    [extractFilesProgress addObserver:self
                           forKeyPath:observedSelector
                              options:NSKeyValueObservingOptionInitial
                              context:ExtractFilesContext];
    
    NSError *extractError = nil;
    BOOL success = [archive extractFilesTo:extractURL.path
                                 overwrite:NO
                                     error:&extractError];
    
    [extractFilesProgress removeObserver:self forKeyPath:observedSelector];
```

## Cancellation with `NSProgress`

Using either method above, you can call `[progress cancel]` to stop the operation in progress. It will cause the operation to fail, returning `nil` or `NO` (depending on the return type, and give an error with error code `UZKErrorCodeUserCancelled`.

_Note: Cancellation is only supported on extraction methods, not write methods.__


# Documentation

The public headers document [archive operations](Source/UZKArchive.h), [file metadata](Source/UZKFileInfo.h), and [write options](Source/ZipFileProperties.h).

# Logging

For all OS versions from 2016 onward (macOS 10.12, iOS 10, tvOS 10, watchOS 3), UnzipKit uses the new [Unified Logging framework](https://developer.apple.com/documentation/os/logging) for logging and Activity Tracing. You can view messages at the Info or Debug level to view more details of how UnzipKit is working, and use Activity Tracing to help pinpoint the code path that's causing a particular error.

As a fallback, regular `NSLog` is used on older OSes, with all messages logged at the same level.

When debugging your own code, if you'd like to decrease the verbosity of the UnzipKit framework, you can run the following command:

    sudo log config --mode "level:default" --subsystem com.abbey-code.UnzipKit

The available levels, in order of increasing verbosity, are `default`, `info`, `debug`, with `debug` being the default.

## Logging guidelines

These are the general rules governing the particulars of how activities and log messages are classified and written. They were written after the initial round of log messages were, so there may be some inconsistencies (such as an incorrect log level). If you think you spot one, open an issue or a pull request!

### Logging

Log messages should follow these conventions.

1. Log messages don't have final punctuation (like these list items)
1. Messages that note a C function is about to be called, rather than a higher level UnzipKit or Cocoa method, end with "...", since it's not expected for them to log any details of their own

#### Default log level

There should be no messages at this level, so that it's possible for a consumer of the API to turn off _all_ diagnostic logging from it, as detailed above. It's only possible to `log config --mode "level:off"` for a process, not a subsystem.

#### Info log level

Info level log statements serve the following specific purposes.

1. Major action is taken, such as initializing an archive object, or deleting a file from an archive
1. Noting each public method has been called, and the arguments with which it was called
1. Signposting the major actions a public method takes
1. Notifying that an atypical condition has occurred (such as an action causing an early stop in a block or a NO return value)
1. Noting that a loop is about to occur, which will contain debug-level messages for each iteration

#### Debug log level

Most messages fall into this category, making it extremely verbose. All non-error messages that don't fall into either of the other two categories should be debug-level, with some examples of specific cases below.

1. Any log message in a private method
1. Noting variable and argument values in a method
1. Indicating that everything is working as expected
1. Indicating what happens during each iteration of a loop (or documenting that an iteration has happened at all)

#### Error log level

1. Every `NSError` generated should get logged with the same detail message as the `NSError` object itself
1. `NSError` log messages should contain the string of the error code's enumeration value (e.g. `"UZKErrorCodeArchiveNotFound"`) when it is known at design time
1. Errors should reported everywhere they're encountered, making it easier to trace their flows through the call stack
1. Early exits that result in desired work not being performed

#### Fault log level

So far, there is only one case that gets logged at Fault-level: when a Cocoa framework methods that come back with an error

### Activities
1. Public methods have English activity names with spaces, and are title-case
1. Private methods each have an activity with the method's name
1. Sub-activities are created for significant scope changes, such as when inside an action block, but not if no significant work is done before entering that action
1. Top-level activities within a method have variables named `activity`, with more specific labels given to sub-activities
1. If a method is strictly an overload that calls out to another overload without doing anything else, it should not define its own activity

# Validation and releases

CircleCI analyzes the framework and runs the Complete test plan on macOS, an iOS simulator, and an Apple Vision Pro simulator. It also builds and tests the iOS demo. Every branch and release build checks the Carthage XCFramework slices and links a SwiftPM consumer targeting macOS 12, iOS 15, and visionOS 1.0. A separate SwiftPM test package pinned to the same commit creates, reopens, and extracts ZIP archives on all three platforms.

Run the same package checks locally with `Scripts/carthage-validate.sh` and `Scripts/spm-validate.sh`. Both validate the committed revision. Use `IOS_TEST_DESTINATION` or `VISIONOS_TEST_DESTINATION` to select a simulator, for example `VISIONOS_TEST_DESTINATION='platform=visionOS Simulator,id=<UDID>'`.

## Tagging a release

Once CircleCI passes on the version branch, tag that exact commit. Choose a commit with no existing tag. SwiftPM can report either tag when two versions point to the same commit, even for a dependency pinned to an exact version.

Write the GitHub release notes as Markdown in a file outside the checkout. Use a clean clone with the complete release tag set, and create releases one at a time. In this example, the notes are in `/tmp/unzipkit-notes.md` and `$green_commit` holds the SHA that passed CI.

```sh
tag=2.0.0-beta6
git fetch origin --tags &&
    git switch --detach "${green_commit:?Set green_commit to the SHA that passed CI}" &&
    git merge-base --is-ancestor HEAD origin/v2.0 &&
    Scripts/release-version.py create "$tag" /tmp/unzipkit-notes.md
```

Inspect the computed versions and notes, then push the single tag.

```sh
Scripts/release-version.py settings "$tag"
Scripts/release-version.py notes "$tag"
git push --no-follow-tags origin "refs/tags/$tag"
```

The helper counts existing releases with the same numeric marketing version and adds one. For example, `2.0-beta`, `2.0-beta2`, `2.0-beta3`, `2.0.0-beta4` and `2.0.0-beta5` give the next `2.0.0` release build **6**. An `UnzipKit-Build` trailer in the annotation records that number permanently. A shallow checkout only needs the annotated tag object to rebuild it. Historical releases retain the versions embedded in their tagged source.

Xcode builds read the release annotation from a tagged checkout. Carthage normally exports source without a `.git` directory, so the build uses the consumer’s `Cartfile.resolved` and Carthage’s local Git cache to read the annotation. Run `Scripts/release-version.py source-settings` from the dependency checkout to inspect the selected values. Both paths put the release version in the framework and resource bundle plists and export the same release string and build number. Development builds use `dev`, marketing version `0.0.0`, and build `0`.

SwiftPM uses local Git metadata and the Python 3 supplied with Xcode to read the annotation when compiling a tagged dependency. Untagged checkouts, modified working copies, and vendored SwiftPM source snapshots report `dev` and build `0`. A recognized release tag with missing or malformed build metadata fails validation.

If a SwiftPM client built a commit before it was tagged, switching from that revision to an exact version on the same SHA can reuse the cached development metadata. Run `swift package reset` in the consuming package and build again to pick up the tag.

Tag CI runs the tests and package checks again, then publishes the validated `UnzipKit.xcframework.zip` using the annotation as release notes. The build-number trailer stays out of the release notes. If the asset already exists, publishing checks its SHA-256 against the archive from that workflow and stops if the digests differ.

The GitHub publishing job uses `GH_TOKEN` from the `unzipkit-release` CircleCI context. Restrict that context to this project and release tags.

# License

* UnzipKit: [See LICENSE (BSD)](LICENSE)
* MiniZip: [See MiniZip website](http://www.winimage.com/zLibDll/minizip.html)
