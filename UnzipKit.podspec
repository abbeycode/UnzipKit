Pod::Spec.new do |s|
  s.name             = "UnzipKit"
  s.version          = "2.0.0-beta4"
  s.summary          = "An Objective-C zlib wrapper for compressing and decompressing Zip files"
  s.license          = "BSD"
  s.homepage         = "https://github.com/abbeycode/UnzipKit"
  s.author           = { "Dov Frankel" => "dov@abbey-code.com" }
  s.source           = { :git => "https://github.com/abbeycode/UnzipKit.git", :tag => "#{s.version}" }
  s.ios.deployment_target = "15.0"
  s.osx.deployment_target = "12.0"
  s.swift_version         = "5.0"
  s.library = "z"
  s.requires_arc = 'Source/**/*'
  s.public_header_files  = "Source/UnzipKit.h",
                           "Source/UZKArchive.h",
                           "Source/UZKFileInfo.h",
                           "Source/UnzipKit-Swift.h",
                           "Source/ZipFileProperties.h"
  s.private_header_files = "Source/UZKFileInfo_Private.h"
  s.source_files         = "Source/**/*.{h,m}"
  s.pod_target_xcconfig = { "DEFINES_MODULE" => "YES" }
  s.resource_bundles = {
      'UnzipKitResources' => ['Resources/**/*.strings']
  }
  s.test_spec 'Tests' do |test_spec|
    test_spec.requires_arc = true
    test_spec.source_files = 'Tests/*.{h,m,swift}'
    test_spec.exclude_files = 'Tests/ExtractFilesTests.m'
    test_spec.preserve_paths = 'Tests/UnzipKitTests-Bridging-Header.h'
    test_spec.resources = ['Tests/Test Data']
    test_spec.pod_target_xcconfig = {
        # CocoaPods sets the test target's deployment version directly in the project.
        # Compile and link only the XCTest bundle for the SDK's recommended test runtime.
        "LLVM_TARGET_TRIPLE_OS_VERSION" => "$(SWIFT_PLATFORM_TARGET_PREFIX)$(RECOMMENDED_$(DEPLOYMENT_TARGET_SETTING_NAME))",
        "LM_SKIP_METADATA_EXTRACTION" => "YES",
        # CocoaPods looks up the Swift runtime here. Xcode can select the optional Metal toolchain instead.
        "TOOLCHAIN_DIR" => "$(DEVELOPER_DIR)/Toolchains/XcodeDefault.xctoolchain",
        "SWIFT_OBJC_BRIDGING_HEADER" => "$(PODS_TARGET_SRCROOT)/Tests/UnzipKitTests-Bridging-Header.h"
    }
    test_spec.scheme = {
        # Disable logging. Comment this line if you need diagnostic info
        :environment_variables => { "OS_ACTIVITY_MODE" => "disable" }
    }
  end

  s.subspec "minizip-lib" do |ss|
    ss.private_header_files = "Lib/MiniZip/*.h"
    ss.source_files = "Lib/MiniZip/*.{h,c}"
    # Keep the upstream C code's diagnostics separate from UnzipKit's Objective-C sources.
    ss.pod_target_xcconfig = { "MINIZIP_WARNING_FLAGS" => "-Wno-comma -Wno-strict-prototypes" }
    ss.compiler_flags = "$(MINIZIP_WARNING_FLAGS) -Xanalyzer -analyzer-disable-all-checks"
  end
end
