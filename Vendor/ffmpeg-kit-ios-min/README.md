# Minimal FFmpegKit iOS Build

This local pod replaces the default `ffmpeg-kit-ios` CocoaPod with a smaller FFmpegKit build for Tweet's local video conversion flow.

Build characteristics:

- iOS deployment target: 15.0
- Architectures: `ios-arm64`, `ios-arm64_x86_64-simulator`, `ios-arm64_x86_64-maccatalyst`
- Enabled platform libraries: zlib, AudioToolbox, VideoToolbox
- Excluded: GPL x264/x265 and the broader "full" FFmpegKit dependency set

The app commands use `h264_videotoolbox` instead of `libx264`, so this build does not include x264.

## Rebuilding the Mac Catalyst slice

The Catalyst frameworks were built with Xcode 27.2 from
[FFmpegKit commit 97760a31349439243487a99adbcde09e9dabe458](https://github.com/arthenica/ffmpeg-kit/tree/97760a31349439243487a99adbcde09e9dabe458),
which fetches Arthenica's FFmpeg `n6.0`. They target Mac Catalyst 15.0 and contain
both arm64 and x86_64. No GPL codecs or external codec libraries are enabled.
The LGPL license in this directory also applies to these slices.

Install the source-build tools (`autoconf`, `automake`, `libtool`, `pkg-config`),
check out the commit above, and run this in the FFmpegKit source directory:

```sh
./ios.sh --xcframework --no-bitcode \
  --target=15.0 --mac-catalyst-target=15.0 \
  --disable-armv7 --disable-armv7s --disable-arm64 --disable-arm64e \
  --disable-i386 --disable-x86-64 --disable-arm64-simulator \
  --enable-ios-videotoolbox --enable-ios-audiotoolbox --enable-ios-zlib
```

Then, from the Tweet-iOS repository:

```sh
python3 scripts/import_mac_ffmpeg.py /path/to/ffmpeg-kit/prebuilt/bundle-apple-xcframework-ios
pod install --no-repo-update
```

The import script preserves the iOS device and simulator slices. The Podfile selects
the Catalyst slice for Mac builds and still loads FFmpegKit on demand.
