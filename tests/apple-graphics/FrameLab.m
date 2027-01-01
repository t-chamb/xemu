// SPDX-License-Identifier: LGPL-2.1-or-later
// Run xemu's Apple frame and texture processors without a guest or desktop GL.
#import <MetalKit/MetalKit.h>
#import <UIKit/UIKit.h>
#import "frame-interp-macos.h"
#include "hw/xbox/nv2a/pgraph/swizzle.h"
#import "texrep-ane-macos.h"

static NSString *const textureEvent = @"TextureResult";

static void texture_result(NSString *message)
{
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSNotificationCenter.defaultCenter postNotificationName:textureEvent
                                                        object:message];
    });
}

void texrep_ane_mark_ready(uint64_t hash)
{
    texture_result(@"4× texture written");
}

void texrep_ane_mark_dropped(uint64_t hash)
{
    texture_result(@"Model or session unavailable · retry");
}

// A high-contrast target crosses a static grid at four pixels per input frame.
// Its center should move two pixels on each interpolated tick.
static int target_x(int index, int width)
{
    int span = width - width / 4;
    return width / 8 + abs((index * 4) % (2 * span) - span);
}

// A rectangular Xbox texture with distinct colors at every coordinate.
// The test fixture interleaves five pairs of bits, then the final X bit.
// Its linear reference is independent of the renderer's swizzle masks.
enum { TileWidth = 64, TileHeight = 32 };
static uint32_t tile_pixel(int x, int y)
{
    return 0xff00c080u | ((uint32_t)(64 + x * 3) << 16) | (uint32_t)y;
}

static const uint8_t *xbox_tile(void)
{
    static uint32_t tile[TileHeight * TileWidth];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      for (int y = 0; y < TileHeight; y++) {
          for (int x = 0; x < TileWidth; x++) {
              unsigned offset = (x & 32) << 5;
              for (int bit = 0; bit < 5; bit++) {
                  offset |= ((x >> bit) & 1) << (2 * bit);
                  offset |= ((y >> bit) & 1) << (2 * bit + 1);
              }
              tile[offset] = tile_pixel(x, y);
          }
      }
    });
    return (const uint8_t *)tile;
}

static void paint(CVPixelBufferRef buffer, int index)
{
    int width = (int)CVPixelBufferGetWidth(buffer);
    int height = (int)CVPixelBufferGetHeight(buffer);
    int center = target_x(index, width);
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (int y = 0; y < height; y++) {
        uint32_t *row = (uint32_t *)(base + y * stride);
        for (int x = 0; x < width; x++) {
            bool grid = x % (width / 16) == 0 || y % (width / 16) == 0;
            uint32_t color = grid ? 0xff243949 : 0xff0b1826;
            if (abs(x - center) < width / 16 &&
                abs(y - height / 2) < height / 4) {
                color = ((x - center + width + y) / 12 % 2) ? 0xff3ce8bf :
                                                              0xffabeed9;
            }
            if (abs(x - width / 2) < 2 && abs(y - height / 2) > height / 3) {
                color = 0xfffcac52;
            }
            row[x] = color;
        }
    }
    // Decode directly into the pitched IOSurface inside the moving stripe.
    uint8_t *dst = base + (height / 2 - TileHeight / 2) * stride +
                   (center - TileWidth / 2) * sizeof(uint32_t);
    unswizzle_rect(xbox_tile(), TileWidth, TileHeight, dst, (unsigned)stride,
                   4);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
}

@interface Lab : UIViewController <MTKViewDelegate>
@end

@implementation Lab {
    MTKView *_canvas;
    id<MTLCommandQueue> _queue;
    UILabel *_backend, *_stats;
    UIButton *_texture;
    UISegmentedControl *_mode, *_size;
    CVPixelBufferRef _input[2];
    int _width, _height, _index;
    bool _active, _second;
    int _real, _generated, _repeated;
    double _start;
#if TARGET_OS_SIMULATOR
    id<MTLBuffer> _readback;
    int _testCase;
#endif
}

static UILabel *label(CGFloat size, UIFontWeight weight)
{
    UILabel *view = [UILabel new];
    view.font = [UIFont monospacedSystemFontOfSize:size weight:weight];
    view.textAlignment = NSTextAlignmentCenter;
    view.adjustsFontSizeToFitWidth = YES;
    view.minimumScaleFactor = 0.65;
    return view;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:0.035
                                                green:0.062
                                                 blue:0.097
                                                alpha:1];
    self.view.tintColor = UIColor.systemMintColor;
    UILabel *title = label(22, UIFontWeightBold);
    title.text = @"xemu  /  Frame Lab";
    _backend = label(14, UIFontWeightMedium);
    _backend.textColor = UIColor.systemMintColor;
    _stats = label(14, UIFontWeightRegular);
    _stats.text = @"Measuring frame cadence…";
    _mode = [[UISegmentedControl alloc]
        initWithItems:@[ @"Off", @"MetalFX", @"VideoToolbox" ]];
    _size = [[UISegmentedControl alloc]
        initWithItems:@[ @"640", @"1280", @"1920", @"2560" ]];
    _mode.selectedSegmentIndex = 1;
    _size.selectedSegmentIndex = 0;
    for (UISegmentedControl *control in @[ _mode, _size ]) {
        [control addTarget:self
                      action:@selector(reset)
            forControlEvents:UIControlEventValueChanged];
    }
    _texture = [UIButton buttonWithType:UIButtonTypeSystem];
    [_texture addTarget:self
                  action:@selector(testTexture)
        forControlEvents:UIControlEventTouchUpInside];
    _texture.enabled = texrep_ane_available();
    [_texture setTitle:_texture.enabled ? @"Test 4× texture upscale" :
                                          @"Texture scaling unavailable"
              forState:UIControlStateNormal];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(textureDone:)
                                               name:textureEvent
                                             object:nil];

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    _queue = [device newCommandQueue];
    _canvas = [[MTKView alloc] initWithFrame:CGRectZero device:device];
    _canvas.paused = YES;
    _canvas.autoResizeDrawable = NO;
    _canvas.framebufferOnly = NO;
    _canvas.preferredFramesPerSecond = 60;
    _canvas.delegate = self;
    _canvas.layer.cornerRadius = 12;
    _canvas.clipsToBounds = YES;
    UIView *stage = [UIView new];
    [stage addSubview:_canvas];
    _canvas.translatesAutoresizingMaskIntoConstraints = NO;
    NSLayoutConstraint *fill =
        [_canvas.widthAnchor constraintEqualToAnchor:stage.widthAnchor];
    fill.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_canvas.centerXAnchor constraintEqualToAnchor:stage.centerXAnchor],
        [_canvas.centerYAnchor constraintEqualToAnchor:stage.centerYAnchor],
        [_canvas.widthAnchor
            constraintLessThanOrEqualToAnchor:stage.widthAnchor],
        [_canvas.heightAnchor
            constraintLessThanOrEqualToAnchor:stage.heightAnchor],
        [_canvas.widthAnchor constraintEqualToAnchor:_canvas.heightAnchor
                                          multiplier:4.0 / 3],
        fill
    ]];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        title, _backend, stage, _stats, _mode, _size, _texture
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *wide =
        [stack.widthAnchor constraintEqualToAnchor:safe.widthAnchor
                                          constant:-32];
    wide.priority = 999;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:740],
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor
                                           constant:-10],
        wide
    ]];
#if TARGET_OS_SIMULATOR
    if ([NSProcessInfo.processInfo.arguments
            containsObject:@"--verify-frames"]) {
        _readback =
            [device newBufferWithLength:2560 * TileHeight * sizeof(uint32_t)
                                options:MTLResourceStorageModeShared];
        if (!_readback) {
            fprintf(stderr, "VERIFY FAIL readback buffer\n");
            return;
        }
        [self selectTestCase];
        return;
    }
#endif
    [self reset];
}

#if TARGET_OS_SIMULATOR
// Cross each resolution with each mode. Trigger the same events as the UI.
- (void)selectTestCase
{
    _mode.selectedSegmentIndex = _testCase % 3;
    _size.selectedSegmentIndex = _testCase / 3;
    UISegmentedControl *control = _testCase % 3 ? _mode : _size;
    [control sendActionsForControlEvents:UIControlEventValueChanged];
}

- (void)verifyDraw
{
    // Validate the GPU destination, including repeats, before submitting
    // another frame. The bright stripe moves four pixels per source pair.
    int ticks = _real + _repeated + _generated;
    int center = target_x((ticks - 1) / 2, _width);
    const uint32_t *pixels = _readback.contents;
    int left = center - TileWidth / 2;
    for (int y = 0; y < TileHeight; y++) {
        for (int x = 0; x < TileWidth; x++) {
            if (pixels[y * _width + left + x] != tile_pixel(x, y)) {
                fprintf(stderr,
                        "VERIFY FAIL texture case=%d tick=%d x=%d y=%d\n",
                        _testCase, ticks, x, y);
                _canvas.paused = YES;
                return;
            }
        }
    }
    const uint32_t *row = pixels + _width * (TileHeight / 2);
    int badX = -1;
    for (int x = 0; x < _width; x++) {
        if (x >= left && x < left + TileWidth) {
            continue;
        }
        bool stripe = row[x] == 0xff3ce8bf || row[x] == 0xffabeed9;
        bool grid = row[x] == 0xff243949;
        if (abs(x - center) < _width / 16 ? !stripe : !grid) {
            badX = x;
            break;
        }
    }
    CGSize stage = _canvas.bounds.size;
    if (badX >= 0 || _active || _generated || _texture.enabled ||
        _real != (ticks + 1) / 2 || _repeated != ticks / 2 ||
        _width != 640 * (_testCase / 3 + 1) || _height * 4 != _width * 3 ||
        _mode.selectedSegmentIndex != _testCase % 3 || stage.width <= 0 ||
        fabs(stage.width - stage.height * 4 / 3) > 1) {
        fprintf(stderr, "VERIFY FAIL case=%d tick=%d x=%d stage=%.1fx%.1f\n",
                _testCase, ticks, badX, stage.width, stage.height);
        _canvas.paused = YES;
        return;
    }
    if (ticks != 64) {
        return;
    }
    double elapsed = CACurrentMediaTime() - _start;
    fprintf(
        stderr,
        "VERIFY PASS case=%d mode=%s width=%d height=%d source=%d "
        "repeats=%d generated=%d seconds=%.4f stage=%.1fx%.1f texture=64x32\n",
        _testCase,
        [_mode titleForSegmentAtIndex:_mode.selectedSegmentIndex].UTF8String,
        _width, _height, _real, _repeated, _generated, elapsed, stage.width,
        stage.height);
    _stats.text =
        [NSString stringWithFormat:@"%d / 12 checks passed", ++_testCase];
    _canvas.paused = YES;
    if (_testCase == 12) {
        fprintf(stderr, "VERIFY DONE\n");
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
          [self selectTestCase];
        });
    }
}
#endif

- (void)stop
{
    _canvas.paused = YES;
    frame_interp_finalize();
    _active = false;
    for (int i = 0; i < 2; i++) {
        if (_input[i]) {
            CVPixelBufferRelease(_input[i]);
            _input[i] = NULL;
        }
    }
}

- (void)reset
{
    [self stop];
    _width = 640 * ((int)_size.selectedSegmentIndex + 1);
    _height = _width * 3 / 4;
    _canvas.drawableSize = CGSizeMake(_width, _height);
    NSDictionary *opts = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferMetalCompatibilityKey : @YES
    };
    for (int i = 0; i < 2; i++) {
        if (!_queue || CVPixelBufferCreate(NULL, _width, _height,
                                           kCVPixelFormatType_32BGRA,
                                           (__bridge CFDictionaryRef)opts,
                                           &_input[i]) != kCVReturnSuccess) {
            _backend.text = @"Metal or frame allocation unavailable";
            [self stop];
            return;
        }
    }
    _real = _generated = _repeated = _index = 0;
    _second = false;
    // A manual selection retries the requested quality after a backoff.
    frame_interp_set_quality_cap(0);
    frame_interp_set_quality_cap(_width);
    frame_interp_set_display_size(_width, _height);
    bool prefer = _mode.selectedSegmentIndex == 1;
    _active = _mode.selectedSegmentIndex && frame_interp_is_available(prefer) &&
              frame_interp_init(_width, _height, prefer);
    _start = CACurrentMediaTime();
    [self updateBackend];
    _canvas.paused = NO;
}

- (void)updateBackend
{
    NSString *mode =
        _active ? (frame_interp_uses_metalfx() ? @"MetalFX" : @"VideoToolbox") :
                  (_mode.selectedSegmentIndex ? @"Unsupported · source only" :
                                                @"Source only");
    _backend.text =
        [NSString stringWithFormat:@"%@  ·  %d × %d", mode, _width, _height];
}

- (void)drawInMTKView:(MTKView *)view
{
    // The shared backend can step Ultra down to High. This test blits at
    // 1:1, so resize its synthetic input and drawable to match that choice.
    int width, height;
    if (_active && _width == 2560 && frame_interp_get_size(&width, &height) &&
        width == 1920 && height == 1440) {
        _size.selectedSegmentIndex = 2;
        [self reset];
        return;
    }
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable || !_input[0] || drawable.texture.width != _width ||
        drawable.texture.height != _height) {
        return;
    }
    int current = _index & 1;
    if (!_second) {
        paint(_input[current], _index);
        if (_active) {
            frame_interp_push_frame(CVPixelBufferGetIOSurface(_input[current]));
        }
    }
    int previous = _index > 0 && _active ? current ^ 1 : current;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(_input[previous]);
    if (_second && _active) {
        IOSurfaceRef midpoint = frame_interp_get_interpolated(NULL);
        if (midpoint && IOSurfaceGetWidth(midpoint) == _width &&
            IOSurfaceGetHeight(midpoint) == _height) {
            surface = midpoint;
        }
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                     width:_width
                                    height:_height
                                 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> src = [view.device newTextureWithDescriptor:desc
                                                     iosurface:surface
                                                         plane:0];
    id<MTLCommandBuffer> cmd = [_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    if (!src || !blit) {
        _backend.text = @"Metal surface import failed";
        [self stop];
        return;
    }
    [blit copyFromTexture:src toTexture:drawable.texture];
#if TARGET_OS_SIMULATOR
    if (_readback) {
        [blit copyFromTexture:drawable.texture
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(
                                         0, _height / 2 - TileHeight / 2, 0)
                          sourceSize:MTLSizeMake(_width, TileHeight, 1)
                            toBuffer:_readback
                   destinationOffset:0
              destinationBytesPerRow:_width * sizeof(uint32_t)
            destinationBytesPerImage:0];
    }
#endif
    [blit endEncoding];
    [cmd presentDrawable:drawable];
    [cmd commit];
    // The interpolator owns this surface. Finish the read before recycling it.
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) {
        _backend.text = @"Metal presentation failed";
        NSLog(@"FrameLab: %@", cmd.error);
        [self stop];
        return;
    }
    if (!_second) {
        _real++;
    } else {
        if (surface == CVPixelBufferGetIOSurface(_input[previous])) {
            _repeated++;
        } else {
            _generated++;
        }
        _index++;
    }
    _second = !_second;
#if TARGET_OS_SIMULATOR
    if (_readback) {
        [self verifyDraw];
        return;
    }
#endif
    double now = CACurrentMediaTime(), period = now - _start;
    if (period >= 1.0) {
        [self updateBackend];
        _stats.text =
            [NSString stringWithFormat:@"%.1f source + %.1f generated FPS",
                                       _real / period, _generated / period];
        fprintf(stderr, "FrameLab %s | %s | repeats=%d\n",
                _backend.text.UTF8String, _stats.text.UTF8String, _repeated);
        _real = _generated = _repeated = 0;
        _start = now;
    }
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size
{
}

- (void)testTexture
{
    int size = 256;
    uint32_t *pixels = malloc(size * size * sizeof(*pixels));
    if (!pixels) {
        return;
    }
    for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
            pixels[y * size + x] =
                ((x / 24 ^ y / 24) & 1) ? 0xffdcb472 : 0xff582d17;
        }
    }
    NSString *path =
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"FrameLab.png"];
    if (texrep_ane_submit(1, (uint8_t *)pixels, size, size,
                          path.fileSystemRepresentation)) {
        [_texture setTitle:@"Processing texture…"
                  forState:UIControlStateNormal];
        _texture.enabled = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
                         if (!self->_texture.enabled) {
                             texture_result(@"No verified output yet · retry");
                         }
                       });
    }
}

- (void)textureDone:(NSNotification *)event
{
    [_texture setTitle:event.object forState:UIControlStateNormal];
    _texture.enabled = YES;
}

- (void)dealloc
{
    [self stop];
    texrep_ane_finalize();
}
@end

@interface Scene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation Scene
- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions
{
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [Lab new];
    [self.window makeKeyAndVisible];
}
@end

@interface App : UIResponder <UIApplicationDelegate>
@end
@implementation App
- (UISceneConfiguration *)application:(UIApplication *)app
    configurationForConnectingSceneSession:(UISceneSession *)session
                                   options:(UISceneConnectionOptions *)options
{
    UISceneConfiguration *config =
        [[UISceneConfiguration alloc] initWithName:nil
                                       sessionRole:session.role];
    config.delegateClass = Scene.class;
    return config;
}
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(App.class));
    }
}
