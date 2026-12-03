#!/usr/bin/env python3
"""Add built Mac Catalyst slices to the vendored XCFrameworks, preserving iOS."""

import argparse
from pathlib import Path
import plistlib
import shutil


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="FFmpegKit bundle-apple-xcframework-ios directory")
    args = parser.parse_args()
    vendor = Path(__file__).resolve().parents[1] / "Vendor/ffmpeg-kit-ios-min/Frameworks"
    names = ("ffmpegkit", "libavcodec", "libavdevice", "libavfilter", "libavformat",
             "libavutil", "libswresample", "libswscale")
    imports = []

    # Check all eight inputs before changing any of the existing bundles.
    for name in names:
        source = args.source / f"{name}.xcframework"
        with (source / "Info.plist").open("rb") as file:
            info = plistlib.load(file)
        library, = [entry for entry in info["AvailableLibraries"]
                    if entry.get("SupportedPlatform") == "ios"
                    and entry.get("SupportedPlatformVariant") == "maccatalyst"]
        if set(library["SupportedArchitectures"]) != {"arm64", "x86_64"}:
            raise ValueError(f"{name} must support both Apple silicon and Intel Macs")
        identifier = library["LibraryIdentifier"]
        if identifier != "ios-arm64_x86_64-maccatalyst":
            raise ValueError(f"Unexpected slice identifier: {identifier}")
        if not (source / identifier / library["LibraryPath"] / name).is_file():
            raise ValueError(f"Missing {name} framework binary")
        destination = vendor / f"{name}.xcframework"
        with (destination / "Info.plist").open("rb") as file:
            destination_info = plistlib.load(file)
        imports.append((source, destination, identifier, library, destination_info))

    for source, destination, identifier, library, info in imports:
        target = destination / identifier
        if target.exists():
            shutil.rmtree(target)
        shutil.copytree(source / identifier, target, symlinks=True)
        info["AvailableLibraries"] = [entry for entry in info["AvailableLibraries"]
                                      if entry.get("SupportedPlatformVariant") != "maccatalyst"]
        info["AvailableLibraries"].append(library)
        with (destination / "Info.plist").open("wb") as file:
            plistlib.dump(info, file, sort_keys=False)
        print(f"Added {destination.name}/{identifier}")


if __name__ == "__main__":
    main()
