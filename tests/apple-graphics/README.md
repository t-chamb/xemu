# Frame Lab for iPhone and iPad

Frame Lab exercises xemu’s Apple graphics code with a moving striped target on a fixed grid. Each source frame passes a synthetic 64×32 texture through the actual NV2A unswizzle routine into a pitched IOSurface. The color at each coordinate is distinct. It runs without the Xbox CPU, a game image, or a BIOS. The iOS app uses MetalKit to display IOSurface-backed frames, avoiding the desktop OpenGL presentation code.

## Build

Use Xcode 26 or newer with the iOS SDK and XcodeGen. Run these commands in this directory.

```sh
./build.sh iphonesimulator
./build.sh iphoneos
```

The script generates FrameLab.xcodeproj and places unsigned ARM64 apps in build/Build/Products/Release-iphonesimulator and Release-iphoneos. To run on a physical phone, open the generated project in Xcode, select a signing team and a unique bundle identifier, and run the FrameLab scheme on the connected device. No JIT entitlement is used by this graphics test.

## Run

- A source frame is painted every other MetalKit tick with a requested display rate of 60 Hz. The target moves four pixels per source frame. The app counts only completed GPU copies. Repeated frames are excluded from the generated count. The counters do not measure physical scanout or guest speed.
- Select Off to check the control case. Choose MetalFX or VideoToolbox, then read the active processor above the image. MetalFX can fall back to VideoToolbox. Missing processors leave the source running with zero generated frames. Simulator SDKs without these processors exercise this last path.
- Test widths of 640, 1280, 1920 and 2560 pixels in turn. If the shared backend steps down from Ultra after 30 missed pairs, the diagnostic app also resizes its synthetic source and drawable to 1920×1440 for a one-to-one copy. This resize only affects Frame Lab.
- Tap **Test 4× texture upscale** on supported devices. This submits a 256×256 checkerboard through the same VideoToolbox and miniz path used for texture replacement. The system may need to download model assets. Successful output goes to FrameLab.png in the app’s temporary directory.
- On the Duo, repeat folded and unfolded. The target should retain a 4:3 stage through screen changes. Watch for black frames, stale motion, or increasing memory use when switching processors.

The source files keep their existing macOS names to preserve the desktop build. Xcode compiles the two renderer files with manual reference counting and the UIKit front end with ARC. The device build links MetalFX. The simulator excludes unsupported processors at compile time.

## Scope

An iOS build of the full emulator still needs the Xbox CPU execution path, integration with the full NV2A renderer, input, audio, storage and app lifecycle support. Simulator results cannot establish device frame generation performance.

## Automated simulator checks

Build with `./build.sh iphonesimulator`. Use `xcrun simctl list devices available` and run `python3 verify-simulator.py UDID` with a shutdown simulator. The runner boots it, installs a uniquely identified temporary copy, launches the app with `--verify-frames`, saves a log under build, removes the copy and shuts the simulator down.

The app cycles through Off, MetalFX and VideoToolbox at 640×480, 1280×960, 1920×1440 and 2560×1920. Each combination runs for 32 source frames and 32 repeats. On each draw the test reads back 32 rows from the Metal destination before presentation. It checks all 2,048 pixels in the texture against their expected linear coordinates and checks the rest of the center row for the correct stripe and grid. It also checks the aspect ratio, input size, and source and repeat counters. A stall or early exit fails the run. The simulator must report zero generated frames and an unavailable texture processor.

These checks cover source presentation and fallback behavior. They cannot verify all pixels, physical scanout, interpolated image quality or guest speed. The additional GPU readback affects timing. Use the ordinary launch for timing measurements.
