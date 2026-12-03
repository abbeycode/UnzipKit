"""Verify the XCFramework's advertised slices against the binaries and resources it ships."""

import argparse
import ctypes
import plistlib
import re
import subprocess
import sys
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("xcframework", type=Path)
parser.add_argument("release")
parser.add_argument("marketing")
parser.add_argument("build")
parser.add_argument("--macos-only", action="store_true")
args = parser.parse_args()
xcframework = args.xcframework
release, marketing, build = args.release, args.marketing, args.build
expected_version = {
    "AbbeyCodeReleaseVersion": release,
    "CFBundleShortVersionString": marketing,
    "CFBundleVersion": build,
}
info = plistlib.loads((xcframework / "Info.plist").read_bytes())
libraries = {
    (lib["SupportedPlatform"], lib.get("SupportedPlatformVariant", "")): lib
    for lib in info["AvailableLibraries"]
}
required = {
    ("macos", ""): ("MACOS", "12.0", ["arm64", "x86_64"]),
    ("ios", ""): ("IOS", "15.0", ["arm64"]),
    ("ios", "simulator"): ("IOSSIMULATOR", "15.0", ["arm64", "x86_64"]),
    ("xros", ""): ("VISIONOS", "1.0", ["arm64"]),
    ("xros", "simulator"): ("VISIONOSSIMULATOR", "1.0", ["arm64"]),
}
for platform, (macho_platform, minimum, architectures) in required.items():
    if args.macos_only and platform[0] != "macos":
        continue
    if platform not in libraries:
        sys.exit(f"{xcframework} is missing the {macho_platform} slice")
    library = libraries[platform]
    framework = xcframework / library["LibraryIdentifier"] / library["LibraryPath"]
    binary = framework / "UnzipKit"
    declared = sorted(library["SupportedArchitectures"])
    actual = sorted(subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split())
    if declared != actual or not set(architectures).issubset(actual):
        sys.exit(f"{binary}: requires {architectures}, found {actual} (Info.plist declares {declared})")

    headers = subprocess.check_output(["xcrun", "vtool", "-show-build", binary], text=True)
    versions = re.findall(r"^\s*platform\s+(\S+)\n\s*minos\s+(\S+)$", headers, re.MULTILINE)
    if versions != [(macho_platform, minimum)] * len(actual):
        sys.exit(f"{binary}: expected {macho_platform} {minimum} for each architecture, found {versions}")

    if platform[0] == "macos":
        native = ctypes.CDLL(str(binary.resolve()))
        number = ctypes.c_double.in_dll(native, "UnzipKitVersionNumber").value
        string = ctypes.c_char.in_dll(native, "UnzipKitVersionString")
        name = ctypes.string_at(ctypes.addressof(string)).decode()
        if (name, number) != (release, int(build)):
            sys.exit(f"{binary}: expected version symbols {release} ({build}), found {name} ({number:g})")

    resources = framework / "Resources" if platform[0] == "macos" else framework
    plistlib.loads((resources / "PrivacyInfo.xcprivacy").read_bytes())
    bundle = resources / "UnzipKitResources.bundle"
    bundle_info = bundle / "Contents/Info.plist" if platform[0] == "macos" else bundle / "Info.plist"
    for path in (resources / "Info.plist", bundle_info):
        plist = plistlib.loads(path.read_bytes())
        for key, expected in expected_version.items():
            if plist.get(key) != expected:
                sys.exit(f"{path}: expected {key}={expected!r}, found {plist.get(key)!r}")
    localized = bundle / "Contents/Resources" if platform[0] == "macos" else bundle
    if not (localized / "en.lproj/UnzipKit.strings").is_file():
        sys.exit(f"{bundle} is missing the localized strings")
    if platform[1] == "simulator":
        subprocess.run(["codesign", "--verify", "--strict", framework], check=True)
    print(f"{library['LibraryIdentifier']}: {macho_platform} {minimum}, {', '.join(actual)}")
print(f"Verified {release} (build {build}, marketing version {marketing}) in the framework and resource bundle")
