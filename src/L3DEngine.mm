#import "L3DEngine.h"
#import "L3DOfficialParams.h"
#import "L3DDepthEngine.h"
#import "L3DFloatingUI.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import "L3DVideoHook.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <cstring>
#import <exception>
#import <objc/message.h>
#import <objc/runtime.h>
#import <unistd.h>

NSNotificationName const L3DEngineStateDidChangeNotification = @"L3DEngineStateDidChangeNotification";
NSNotificationName const L3DEngineEyeStatusDidChangeNotification = @"L3DEngineEyeStatusDidChangeNotification";

// Cached screen orientation updated on main thread so render threads NEVER touch UIKit!
// -1 = unknown, 0 = portrait, 1 = landscape
static std::atomic<int> gCachedIsLandscape{-1};

// Track host UI's idleTimerDisabled so disabling 3D / exiting calibration restores host rules,
// while active 3D synthesis ALWAYS keeps screen awake (常亮)!
static std::atomic<bool> gHostIdleTimerDisabled{false};
static std::atomic<bool> gCalibIdleOverride{false};
static std::atomic<bool> gAppInBackground{false};
static __thread BOOL tlsInLive3DIdleTimerChange = NO;
static IMP orig_setIdleTimerDisabled = NULL;
static int gLastLoggedIdleDesired = -1;

// Forward declaration for kernel-level video-only keep-awake player (works in LiveContainer even when front camera blocks Attention Awareness!)
static void L3DSyncKeepAwakeMediaAssertion(BOOL wantActive);

static BOOL L3DWantKeepScreenAwake(void) {
    return ([L3DEngine shared].isActive || gCalibIdleOverride.load(std::memory_order_acquire)) &&
           !gAppInBackground.load(std::memory_order_acquire);
}

static void L3DCallOrigSetIdleTimerDisabled(UIApplication *app, BOOL disabled) {
    if (!app) return;
    tlsInLive3DIdleTimerChange = YES;
    if (orig_setIdleTimerDisabled) {
        ((void (*)(id, SEL, BOOL))orig_setIdleTimerDisabled)(app, @selector(setIdleTimerDisabled:), disabled);
    } else {
        app.idleTimerDisabled = disabled;
    }
    // Also register a reason-based idle timer assertion on SpringBoard when available
    SEL reasonSel = NSSelectorFromString(@"_setIdleTimerDisabled:forReason:");
    if ([app respondsToSelector:reasonSel]) {
        ((void (*)(id, SEL, BOOL, NSString *))objc_msgSend)(app, reasonSel, disabled, @"Live3DKeepAwake");
    }
    tlsInLive3DIdleTimerChange = NO;
}

// ============================================================================
// Video-Only (Zero Audio Track!) 16x16 1fps Looping Keep-Awake Media Assertion
// Uses iOS AVPlayer.preventsDisplaySleepDuringVideoPlayback to hold a real
// mediaserverd PreventUserIdleDisplaySleep IOPMAssertion even inside
// LiveContainer and even when front camera disables Face ID Attention Awareness.
// ============================================================================
@interface L3DKeepAwakePlayer : NSObject
@property (nonatomic, strong, nullable) AVQueuePlayer *player;
@property (nonatomic, strong, nullable) AVPlayerLooper *looper;
@property (nonatomic, strong, nullable) AVPlayerLayer *playerLayer;
@property (nonatomic, assign) BOOL generatingFile;
@property (nonatomic, assign) BOOL wantPlaying;
@property (nonatomic, assign) int lastLoggedState;
+ (instancetype)shared;
- (void)setActive:(BOOL)active;
@end

@implementation L3DKeepAwakePlayer

+ (instancetype)shared {
    static L3DKeepAwakePlayer *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[L3DKeepAwakePlayer alloc] init];
        inst.lastLoggedState = -1;
    });
    return inst;
}

- (NSString *)videoFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"keepawake.mp4"];
}

- (BOOL)hasValidVideoFile {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:[self videoFilePath] error:nil];
    return ([attrs fileSize] > 512);
}

- (void)generateTinyVideoFileWithCompletion:(void (^)(BOOL ok))completion {
    if (self.generatingFile) return;
    self.generatingFile = YES;
    NSString *path = [self videoFilePath];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL ok = NO;
        @autoreleasepool {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            NSURL *url = [NSURL fileURLWithPath:path];
            NSError *err = nil;
            AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&err];
            if (writer && !err) {
                NSDictionary *videoSettings = @{
                    AVVideoCodecKey: AVVideoCodecTypeH264,
                    AVVideoWidthKey: @16,
                    AVVideoHeightKey: @16,
                };
                AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
                input.expectsMediaDataInRealTime = NO;
                NSDictionary *pbAttrs = @{
                    (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                    (id)kCVPixelBufferWidthKey: @16,
                    (id)kCVPixelBufferHeightKey: @16,
                };
                AVAssetWriterInputPixelBufferAdaptor *adaptor =
                    [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                                     sourcePixelBufferAttributes:pbAttrs];
                if ([writer canAddInput:input]) {
                    [writer addInput:input];
                    if ([writer startWriting]) {
                        [writer startSessionAtSourceTime:kCMTimeZero];
                        CVPixelBufferRef pb = NULL;
                        CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
                                                          (__bridge CFDictionaryRef)pbAttrs, &pb);
                        if (cr == kCVReturnSuccess && pb) {
                            CVPixelBufferLockBaseAddress(pb, 0);
                            void *base = CVPixelBufferGetBaseAddress(pb);
                            size_t bpr = CVPixelBufferGetBytesPerRow(pb);
                            if (base) memset(base, 0, bpr * 16);
                            CVPixelBufferUnlockBaseAddress(pb, 0);

                            for (int i = 0; i < 3; i++) {
                                while (!input.isReadyForMoreMediaData) {
                                    usleep(1000);
                                }
                                [adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMake(i, 1)];
                            }
                            CVPixelBufferRelease(pb);
                        }
                        [input markAsFinished];
                        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{
                            dispatch_semaphore_signal(sem);
                        }];
                        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
                        ok = (writer.status == AVAssetWriterStatusCompleted);
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.generatingFile = NO;
            if (completion) completion(ok);
        });
    });
}

- (void)ensurePlayerLayerMounted {
    if (!self.playerLayer) return;
    UIView *hostView = [[L3DFloatingUI shared] keepAwakeHostView];
    if (!hostView) {
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)s;
                    for (UIWindow *w in ws.windows) {
                        if (!w.hidden && w.rootViewController.view) {
                            hostView = w.rootViewController.view;
                            break;
                        }
                    }
                }
                if (hostView) break;
            }
        }
    }
    if (hostView && self.playerLayer.superlayer != hostView.layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.playerLayer.frame = CGRectMake(0, 0, 1, 1);
        self.playerLayer.opacity = 0.01f;
        [hostView.layer insertSublayer:self.playerLayer atIndex:0];
        [CATransaction commit];
    }
}

- (void)ensurePlayerCreatedAndSync {
    if (!self.wantPlaying) return;
    if (![self hasValidVideoFile]) {
        __weak L3DKeepAwakePlayer *weakSelf = self;
        [self generateTinyVideoFileWithCompletion:^(BOOL ok) {
            if (ok && weakSelf.wantPlaying) {
                [weakSelf ensurePlayerCreatedAndSync];
            }
        }];
        return;
    }

    if (!self.player) {
        NSURL *url = [NSURL fileURLWithPath:[self videoFilePath]];
        AVPlayerItem *tpl = [AVPlayerItem playerItemWithURL:url];
        AVQueuePlayer *qp = [AVQueuePlayer queuePlayerWithItems:@[]];
        qp.muted = YES;
        qp.volume = 0.0f;
        qp.allowsExternalPlayback = NO;
        qp.preventsDisplaySleepDuringVideoPlayback = YES;
        qp.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        L3DMarkOwnKeepAwakeLayer(qp);

        AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:qp templateItem:tpl];
        AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:qp];
        L3DMarkOwnKeepAwakeLayer(layer);
        layer.frame = CGRectMake(0, 0, 1, 1);
        layer.opacity = 0.01f;

        self.player = qp;
        self.looper = looper;
        self.playerLayer = layer;
    }

    [self ensurePlayerLayerMounted];
    self.player.muted = YES;
    self.player.preventsDisplaySleepDuringVideoPlayback = YES;
    if (self.player.rate < 0.5f) {
        [self.player play];
    }
    if (self.lastLoggedState != 1) {
        self.lastLoggedState = 1;
        L3DDiagLog(@"KeepAwake media assertion -> ACTIVE (preventsDisplaySleep=%d mounted=%d)",
                   (int)self.player.preventsDisplaySleepDuringVideoPlayback,
                   (int)(self.playerLayer.superlayer != nil));
    }
}

- (void)setActive:(BOOL)active {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setActive:active]; });
        return;
    }
    self.wantPlaying = active;
    if (active) {
        [self ensurePlayerCreatedAndSync];
    } else {
        if (self.player && self.player.rate > 0.0f) {
            [self.player pause];
        }
        if (self.lastLoggedState != 0) {
            self.lastLoggedState = 0;
            L3DDiagLog(@"KeepAwake media assertion -> PAUSED");
        }
    }
}

@end

static void L3DSyncKeepAwakeMediaAssertion(BOOL wantActive) {
    [[L3DKeepAwakePlayer shared] setActive:wantActive];
}

// ============================================================================
// 屏幕亮度补偿（不是像素补偿！）
// 实测结论：同一画面，把 iPhone 系统亮度拉到最大，颜色与亮度就恢复正常。
// 原因是光栅膜只点亮约 72% 的子像素（Plus 子像素交织更少），面板发光量偏低，
// 环境光在膜面上的反射占比升高 -> 画面发灰/偏色。这种问题只能靠“提高面板发光”
// 解决；在像素上乘增益只会把本来就亮的区域推爆（泛白）。
// ============================================================================
static std::atomic<bool> gScreenBrightnessOverridden{false};
static std::atomic<bool> gScreenBrightnessBoostOn{true};
static CGFloat gSavedScreenBrightness = -1.0;
static CGFloat gTargetScreenBrightness = 1.0;

static void L3DApplyScreenBrightnessBoost(BOOL wantBoost) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            L3DApplyScreenBrightnessBoost(wantBoost);
        });
        return;
    }
    UIScreen *scr = [UIScreen mainScreen];
    if (!scr) return;

    BOOL active = wantBoost && !gAppInBackground.load(std::memory_order_acquire);
    if (active) {
        if (!gScreenBrightnessOverridden.load(std::memory_order_acquire)) {
            gSavedScreenBrightness = scr.brightness;
            gScreenBrightnessOverridden.store(true, std::memory_order_release);
            L3DDiagLog(@"ScreenBrightness override ON: saved=%.2f target=%.2f", gSavedScreenBrightness, gTargetScreenBrightness);
        }
        CGFloat target = MAX(0.0, MIN(1.0, gTargetScreenBrightness));
        if (fabs(scr.brightness - target) > 0.01) {
            scr.brightness = target;
            // 自检：读回实际值。若读回仍不等于 target，说明本环境下 UIScreen.brightness 被系统忽略/回弹，
            // 这时只能靠“像素增益”兜底（会被日志直接指出，不用再猜）。
            static CFTimeInterval lastLog = 0.0;
            CFTimeInterval now = CACurrentMediaTime();
            if (now - lastLog > 3.0) {
                lastLog = now;
                L3DDiagLog(@"ScreenBrightness apply target=%.2f actualReadBack=%.2f", target, scr.brightness);
            }
        }
    } else if (gScreenBrightnessOverridden.load(std::memory_order_acquire)) {
        gScreenBrightnessOverridden.store(false, std::memory_order_release);
        CGFloat restore = gSavedScreenBrightness;
        gSavedScreenBrightness = -1.0;
        if (restore >= 0.0 && fabs(scr.brightness - restore) > 0.01) {
            scr.brightness = restore;
            L3DDiagLog(@"ScreenBrightness override OFF: restored=%.2f", restore);
        }
    }
}

static void L3DApplyEffectiveIdleTimerDisabled(BOOL forceRefresh) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            L3DApplyEffectiveIdleTimerDisabled(forceRefresh);
        });
        return;
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    BOOL wantKeepAwake = L3DWantKeepScreenAwake();
    BOOL desired = wantKeepAwake ? YES : (gHostIdleTimerDisabled.load(std::memory_order_acquire) ? YES : NO);
    BOOL current = app.idleTimerDisabled;

    if (desired) {
        if (!current || forceRefresh) {
            L3DCallOrigSetIdleTimerDisabled(app, YES);
        }
    } else {
        if (current || forceRefresh) {
            L3DCallOrigSetIdleTimerDisabled(app, NO);
        }
    }

    // Kernel/mediaserverd video-only PreventUserIdleDisplaySleep assertion (works in LiveContainer + front camera!)
    L3DSyncKeepAwakeMediaAssertion(wantKeepAwake);

    // 面板亮度：光栅只点亮部分子像素，暗屏下环境反射会盖过画面，必须抬亮度
    L3DApplyScreenBrightnessBoost(wantKeepAwake && gScreenBrightnessBoostOn.load(std::memory_order_acquire));

    if (gLastLoggedIdleDesired != (int)desired) {
        gLastLoggedIdleDesired = (int)desired;
        L3DDiagLog(@"IdleTimer -> %d (isActive=%d calib=%d host=%d actual=%d)",
                   (int)desired, (int)[L3DEngine shared].isActive,
                   (int)gCalibIdleOverride.load(std::memory_order_acquire),
                   (int)gHostIdleTimerDisabled.load(std::memory_order_acquire),
                   (int)app.idleTimerDisabled);
    }
}

static void swizzled_setIdleTimerDisabled(UIApplication *self, SEL _cmd, BOOL disabled) {
    if (!tlsInLive3DIdleTimerChange) {
        gHostIdleTimerDisabled.store(disabled ? true : false, std::memory_order_release);
        // While 3D synthesis or Calibration is active, keep screen awake; once exited, host value takes over
        if (L3DWantKeepScreenAwake()) {
            disabled = YES;
        }
    }
    ((void (*)(id, SEL, BOOL))orig_setIdleTimerDisabled)(self, _cmd, disabled);
}

void L3DSetCalibrationIdleTimerOverride(BOOL active, BOOL *outSavedHostState) {
    if (![NSThread isMainThread]) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            L3DSetCalibrationIdleTimerOverride(active, outSavedHostState);
        });
        return;
    }
    if (active) {
        if (outSavedHostState) *outSavedHostState = gHostIdleTimerDisabled.load(std::memory_order_acquire) ? YES : NO;
        gCalibIdleOverride.store(true, std::memory_order_release);
    } else {
        gCalibIdleOverride.store(false, std::memory_order_release);
    }
    L3DApplyEffectiveIdleTimerDisabled(active);
}

void L3DRefreshCachedScreenOrientation(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            L3DRefreshCachedScreenOrientation();
        });
        return;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)s;
                if (ws.activationState == UISceneActivationStateForegroundActive ||
                    ws.activationState == UISceneActivationStateForegroundInactive) {
                    UIInterfaceOrientation ori = ws.interfaceOrientation;
                    if (ori != UIInterfaceOrientationUnknown) {
                        gCachedIsLandscape.store(UIInterfaceOrientationIsLandscape(ori) ? 1 : 0, std::memory_order_relaxed);
                        return;
                    }
                }
            }
        }
    }
    CGRect b = [UIScreen mainScreen].bounds;
    gCachedIsLandscape.store((b.size.width >= b.size.height) ? 1 : 0, std::memory_order_relaxed);
}

BOOL L3DCurrentScreenIsLandscape(CGFloat fallbackW, CGFloat fallbackH) {
    int cached = gCachedIsLandscape.load(std::memory_order_relaxed);
    if (cached == 0) return NO;
    if (cached == 1) return YES;
    return (fallbackW >= fallbackH);
}

// ============================================================================
// 亮度补偿着色器（伽马提亮，不是线性乘法！）
// 交织后每个子像素只承载一只眼的图像，被判黑的子像素(光栅黑矩阵)让整屏发光量偏低。
// 线性乘法 rgb*gain 会把高光推过 1.0 => 高光死白（泛白），这是错误做法。
// 改用 y = x^(1/g)：中间调抬起来，x=1 仍严格等于 1，白点不变 => 不会泛白。
// ============================================================================
static NSString *const kL3DBoostMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void l3d_boost(texture2d<half, access::sample> inTex [[texture(0)]],\n"
     "                      texture2d<half, access::write> outTex [[texture(1)]],\n"
     "                      constant float &gain [[buffer(0)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = outTex.get_width(), h = outTex.get_height();\n"
     "    if (gid.x >= w || gid.y >= h) return;\n"
     "    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
     "    float2 uv = (float2(gid) + 0.5f) / float2(w, h);\n"
     "    half4 c = inTex.sample(s, uv);\n"
     "    half3 lifted = powr(max(c.rgb, half3(0.0h)), half3(half(1.0f / gain)));\n"
     "    outTex.write(half4(clamp(lifted, 0.0h, 1.0h), 1.0h), gid);\n"
     "}\n";

@interface L3DEngine ()
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> api;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> swapBlitQueue;
@property (nonatomic, strong, nullable) id<MTLTexture> swapTexture;
@property (nonatomic, strong, nullable) id<MTLComputePipelineState> boostPSO;
@property (nonatomic, strong, nullable) NSMutableArray<id<MTLTexture>> *boostRing;
@property (nonatomic, assign) NSUInteger boostRingIndex;
@property (nonatomic, assign) NSUInteger boostRingW;
@property (nonatomic, assign) NSUInteger boostRingH;
@property (nonatomic, assign) MTLPixelFormat boostRingFmt;
@property (nonatomic, strong, nullable) id<MTLDevice> boostRingDevice;
@property (nonatomic, strong, nullable) id<MTLDevice> boostPSODevice;
// 中性亮度补偿：送入 S3dapi 前给 RGB 三通道乘同一倍率
- (nullable id<MTLTexture>)boostedTextureFor:(nullable id<MTLTexture>)src;
@property (nonatomic, strong) NSLock *renderLock;
@property (nonatomic, strong) dispatch_queue_t eyeTrackQueue;
@property (nonatomic, assign) BOOL isS3DReady;
@property (nonatomic, assign) int initReturnCode;
@property (nonatomic, assign) int eyeTrackStatus;
@property (nonatomic, assign) float renderFPS;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy) NSString *lastRenderBackend;
@property (nonatomic, assign) NSUInteger renderedFrameCount;
@property (nonatomic, assign) int lastInputWidth;
@property (nonatomic, assign) int lastInputHeight;

// Cached Depth32Float_Stencil8 attachment matching iOSMetalDraw::loadAssets (0x104 = 260)
@property (nonatomic, strong, nullable) id<MTLTexture> depthStencilTex;

@property (nonatomic, assign) int lastDrawW;
@property (nonatomic, assign) int lastDrawH;
@property (nonatomic, assign) int lastScaleType;
@property (nonatomic, assign) int lastOrientation;
@property (nonatomic, assign) int lastInType;
@property (nonatomic, assign) MTLPixelFormat lastPixelFormat;
@property (nonatomic, assign) BOOL mixParamsValid;
@property (nonatomic, assign) BOOL pendingOrientationCacheBust;
@property (nonatomic, assign) int cachedLongSide;
@property (nonatomic, assign) int cachedShortSide;

@property (nonatomic, assign) CFTimeInterval fpsLastTime;
@property (nonatomic, assign) NSUInteger fpsFrameCount;
@end

@implementation L3DEngine {
    std::atomic<bool> _atomicMixDirty;
    std::atomic<float> _atomicAiDepthStrength;
    std::atomic<float> _atomicBrightnessGain;
    // 切换 Plus / 亮度后连拍若干帧探针，便于一次会话内做 A/B 对比
    std::atomic<int> _probeBurst;
    std::atomic<double> _lastSurfaceActivityTime;
    std::atomic<double> _activeStartTime;
    NSTimer *_surfaceWatchTimer;
}

+ (instancetype)shared {
    static L3DEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[L3DEngine alloc] init];
    });
    return instance;
}

+ (NSString *)nameForSourceFormat:(L3DSourceFormat)fmt {
    switch (fmt) {
        case L3DSourceFormat2D:      return @"2D转3D";
        case L3DSourceFormatLR:      return @"3D左右";
        case L3DSourceFormatTB:      return @"3D上下";
        case L3DSourceFormatVR180TB: return @"180°上下";
        case L3DSourceFormatVR180LR: return @"180°左右";
        case L3DSourceFormatVR360TB: return @"360°上下";
        case L3DSourceFormatVR360LR: return @"360°左右";
        default: return @"未知";
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _renderLock = [[NSLock alloc] init];
        dispatch_queue_attr_t eyeAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _eyeTrackQueue = dispatch_queue_create("com.live3d.eyetrack", eyeAttr);
        _displayFormat = L3DDisplayFormat2D;
        _sourceFormat = L3DSourceFormatLR;    // 3D 左右 (SBS)
        _scaleMode = L3DScaleModeStandard;    // 官方默认: 1 = 标准
        _swapEyes = NO;
        _autoStopWhenNoSurface = NO;          // 默认保持合成，不自动关闭
        _eyeTrackingEnabled = YES;
        _showEyeDistance = YES;
        _showEyeDistanceAlert = YES;
        // Plus 子像素增强会整列关闭约 28% 的子像素（实测 black 22%->45.7%、亮度比 0.37->0.19），
        // 只会让画面更暗，默认关闭。
        _plusModeEnabled = NO;
        _aiDepthStrength = 2.0f;              // Depth Anything V2 立体深度强度 (0.5 ~ 5.0)
        _atomicAiDepthStrength.store(2.0f, std::memory_order_relaxed);
        _brightnessGain = 1.25f;              // 伽马提亮倍率（1.0=关闭）；白点保持不变，不会泛白
        _atomicBrightnessGain.store(1.25f, std::memory_order_relaxed);
        _screenBrightnessBoost = YES;         // 3D 合成时抬屏幕亮度（实测最有效、无色偏）
        _screenBrightnessTarget = 1.0f;
        gScreenBrightnessBoostOn.store(true, std::memory_order_release);
        gTargetScreenBrightness = 1.0;
        _isCalibrating = NO;
        _initReturnCode = -99;
        _lastRenderBackend = @"未检测到画面";
        _renderedFrameCount = 0;
        _lastOrientation = -1;
        _lastInType = -1;
        _atomicMixDirty.store(true);
        _lastSurfaceActivityTime.store(0.0);
        _activeStartTime.store(0.0);
        [self reloadSharedPreferences];

        static dispatch_once_t appHookOnce;
        dispatch_once(&appHookOnce, ^{
            Class appCls = [UIApplication class];
            Method mIdle = class_getInstanceMethod(appCls, @selector(setIdleTimerDisabled:));
            if (mIdle) {
                orig_setIdleTimerDisabled = method_setImplementation(mIdle, (IMP)swizzled_setIdleTimerDisabled);
            }
        });

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onDeviceOrientationOrAppActive)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidEnterBackground)
                                                     name:UIApplicationWillTerminateNotification
                                                   object:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication *app = [UIApplication sharedApplication];
            if (app && app.class != [UIApplication class]) {
                Method mSub = class_getInstanceMethod(app.class, @selector(setIdleTimerDisabled:));
                Method mBase = class_getInstanceMethod([UIApplication class], @selector(setIdleTimerDisabled:));
                if (mSub && mSub != mBase && method_getImplementation(mSub) != (IMP)swizzled_setIdleTimerDisabled) {
                    orig_setIdleTimerDisabled = method_setImplementation(mSub, (IMP)swizzled_setIdleTimerDisabled);
                }
            }
            gHostIdleTimerDisabled.store(app.idleTimerDisabled ? true : false, std::memory_order_release);
            L3DRefreshCachedScreenOrientation();
        });
    }
    return self;
}

- (void)noteSynthesizableSurfaceActivity {
    _lastSurfaceActivityTime.store(CACurrentMediaTime(), std::memory_order_relaxed);
}

- (BOOL)hasSynthesizableSurface {
    double now = CACurrentMediaTime();
    if ((now - _lastSurfaceActivityTime.load(std::memory_order_relaxed)) <= 2.5) {
        return YES;
    }
    if ([NSThread isMainThread]) {
        if (L3DHasVisibleVideoSurface() || L3DHasVisibleMetalSurface()) {
            return YES;
        }
    }
    return NO;
}

- (void)refreshSurfaceWatchTimer {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshSurfaceWatchTimer]; });
        return;
    }
    BOOL needWatch = (self.displayFormat == L3DDisplayFormat3D && !self.isCalibrating);
    if (!needWatch) {
        [_surfaceWatchTimer invalidate];
        _surfaceWatchTimer = nil;
        return;
    }
    if (!_surfaceWatchTimer) {
        _surfaceWatchTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                              target:self
                                                            selector:@selector(checkSurfaceStillActive)
                                                            userInfo:nil
                                                             repeats:YES];
    }
}

- (void)checkSurfaceStillActive {
    if (self.displayFormat != L3DDisplayFormat3D || self.isCalibrating) {
        [self refreshSurfaceWatchTimer];
        return;
    }
    double now = CACurrentMediaTime();
    BOOL hasSurf = [self hasSynthesizableSurface];
    // Keep both SpringBoard idle-timer & mediaserverd video assertion alive while 3D is active
    L3DApplyEffectiveIdleTimerDisabled(NO);
    if (!self.autoStopWhenNoSurface) {
        return; // Default: keep 3D synthesis enabled (保持合成)
    }
    // Grace period 2.5s after enabling 3D
    if ((now - _activeStartTime.load(std::memory_order_relaxed)) < 2.5) {
        return;
    }
    if (!hasSurf) {
        L3DDiagLog(@"Synthesizable interface exited (autoStopWhenNoSurface=YES) -> auto turning OFF 3D synthesis & keep-awake");
        self.displayFormat = L3DDisplayFormat2D;
    }
}

- (void)onDeviceOrientationOrAppActive {
    L3DRefreshCachedScreenOrientation();
}

- (void)onAppDidBecomeActive {
    gAppInBackground.store(false, std::memory_order_release);
    L3DRefreshCachedScreenOrientation();
    L3DApplyEffectiveIdleTimerDisabled(YES);
}

- (void)onAppDidEnterBackground {
    gAppInBackground.store(true, std::memory_order_release);
    L3DApplyEffectiveIdleTimerDisabled(YES);
}

- (BOOL)isActive {
    return (self.displayFormat == L3DDisplayFormat3D) && !self.isCalibrating;
}

- (NSString *)ai2D3DStatusString {
    return [L3DDepthEngine shared].engineStatusName;
}

- (void)stopSynthesisAndDrainWithCompletion:(void (^)(void))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopSynthesisAndDrainWithCompletion:completion];
        });
        return;
    }

    // 1. Turn OFF 3D synthesis and mark calibrating immediately so no new frames enter S3dapi
    if (self.displayFormat != L3DDisplayFormat2D) {
        self.displayFormat = L3DDisplayFormat2D;
    }
    self.isCalibrating = YES;
    L3DHideAllVideoOverlays();

    // 2. Drain all async render/decode/ANE/eye-tracking queues so S3dapi & front camera are 100% idle
    dispatch_group_t grp = dispatch_group_create();

    dispatch_group_enter(grp);
    L3DDrainVideoHookQueues(^{
        dispatch_group_leave(grp);
    });

    dispatch_group_enter(grp);
    L3DDrainMetalHookQueue(^{
        dispatch_group_leave(grp);
    });

    dispatch_group_enter(grp);
    [[L3DDepthEngine shared] drainAsyncWithCompletion:^{
        dispatch_group_leave(grp);
    }];

    dispatch_group_enter(grp);
    dispatch_async(self.eyeTrackQueue, ^{
        id<L3DMS3DApiProtocol> api = self.api;
        if (api && [api respondsToSelector:@selector(closeDetectEyes)]) {
            [api closeDetectEyes];
        }
        self.eyeTrackStatus = 0;
        // Also acquire & release renderLock to confirm no renderTexture: is mid-flight
        [self.renderLock lock];
        [self.renderLock unlock];
        dispatch_group_leave(grp);
    });

    dispatch_group_notify(grp, dispatch_get_main_queue(), ^{
        L3DDiagLog(@"stopSynthesisAndDrainWithCompletion finished cleanly");
        if (completion) completion();
    });
}

- (BOOL)isPanoramaFormat {
    return (_sourceFormat == L3DSourceFormatVR180TB || _sourceFormat == L3DSourceFormatVR180LR ||
            _sourceFormat == L3DSourceFormatVR360TB || _sourceFormat == L3DSourceFormatVR360LR);
}

- (BOOL)isCalibrated {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (L3DGetSharedConfigDir().length) [dirs addObject:L3DGetSharedConfigDir()];
    // 独立注入时配置可能落在沙盒 Documents/Live3DConfig，一并识别
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length) [dirs addObject:[docs stringByAppendingPathComponent:@"Live3DConfig"]];
    for (NSString *dir in dirs) {
        for (NSString *fn in @[@"showpara.json", @"para.json"]) {
            if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:fn]]) return YES;
        }
    }
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) {
        return [(id)apiCls checkADJustData];
    }
    return NO;
}


// 逐通道统计：均值、被点亮(>8)占比、纯黑占比。
// 交织输出天然“偏绿”（G 几乎每列都写、R/B 每 3 列写 1 列、另有约 28% 全黑列），
// 这组数据用来判断 SDK 到底是子像素交织还是整像素交织，以及是否发生了二次 gamma。
static void L3DProbeChannelStats(id<MTLTexture> tex, id<MTLDevice> dev, id<MTLCommandQueue> queue,
                                 double outMeanRGB[3], double outOnPctRGB[3], double *blackPctOut) {
    for (int i = 0; i < 3; i++) { outMeanRGB[i] = -1.0; outOnPctRGB[i] = -1.0; }
    if (blackPctOut) *blackPctOut = -1.0;
    if (!tex || !dev || !queue) return;
    NSUInteger w = tex.width, h = tex.height;
    if (w < 2 || h < 2) return;
    NSUInteger bpr = w * 4;
    id<MTLBuffer> buf = [dev newBufferWithLength:bpr * h options:MTLResourceStorageModeShared];
    if (!buf) return;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                 toBuffer:buf
        destinationOffset:0
   destinationBytesPerRow:bpr
 destinationBytesPerImage:bpr * h];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];

    const uint8_t *p = (const uint8_t *)buf.contents;
    double sum[3] = {0, 0, 0};
    double on[3] = {0, 0, 0};
    double black = 0;
    NSUInteger n = 0;
    for (NSUInteger y = 0; y < h; y += 4) {
        const uint8_t *row = p + y * bpr;
        for (NSUInteger x = 0; x < w; x += 4) {
            const uint8_t *px = row + x * 4;  // BGRA8 字节序：px[0]=B px[1]=G px[2]=R
            double ch[3] = {(double)px[2], (double)px[1], (double)px[0]};
            for (int c = 0; c < 3; c++) {
                sum[c] += ch[c];
                if (ch[c] > 8.0) on[c] += 1.0;
            }
            if (px[0] <= 8 && px[1] <= 8 && px[2] <= 8) black += 1.0;
            n++;
        }
    }
    if (n == 0) return;
    for (int c = 0; c < 3; c++) {
        outMeanRGB[c] = sum[c] / (double)n;
        outOnPctRGB[c] = 100.0 * on[c] / (double)n;
    }
    if (blackPctOut) *blackPctOut = 100.0 * black / (double)n;
}

static NSString *L3DFindUUIDInJSONObject(id obj) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSString *direct = ((NSDictionary *)obj)[@"UUID"];
        if ([direct isKindOfClass:[NSString class]] && direct.length > 6) return direct;
        for (id v in [(NSDictionary *)obj allValues]) {
            NSString *found = L3DFindUUIDInJSONObject(v);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) {
            NSString *found = L3DFindUUIDInJSONObject(v);
            if (found) return found;
        }
    }
    return nil;
}

// 通过 SDK 自带的 KeyChainTool 把激活 UUID 写入 Keychain（checkADJustData 依赖它）
// 运行时枚举方法，仅在名字同时包含 set 与 uuid 且入参为对象时调用，避免误调其他 setter
static void L3DPersistKeychainUUID(NSString *uuid) {
    if (!uuid.length) return;
    Class kc = NSClassFromString(@"KeyChainTool");
    if (!kc) {
        L3DDiagLog(@"KeyChainTool not found");
        return;
    }
    NSMutableArray<NSString *> *classSels = [NSMutableArray array];
    NSMutableArray<NSString *> *instSels = [NSMutableArray array];
    BOOL wrote = NO;
    for (int pass = 0; pass < 2; pass++) {
        Class target = (pass == 0) ? object_getClass(kc) : kc;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(target, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *selName = NSStringFromSelector(method_getName(methods[i]));
            NSMutableArray *bucket = (pass == 0) ? classSels : instSels;
            [bucket addObject:selName];
            if (wrote) continue;
            NSString *lower = selName.lowercaseString;
            if (![lower containsString:@"set"] || ![lower containsString:@"uuid"]) continue;
            if (method_getNumberOfArguments(methods[i]) != 3) continue;
            char *argType = method_copyArgumentType(methods[i], 2);
            BOOL isObject = (argType && argType[0] == '@');
            if (argType) free(argType);
            if (!isObject) continue;
            IMP imp = method_getImplementation(methods[i]);
            if (pass == 0) {
                ((void (*)(id, SEL, id))imp)((id)kc, method_getName(methods[i]), uuid);
            } else {
                id inst = [[kc alloc] init];
                if (inst) ((void (*)(id, SEL, id))imp)(inst, method_getName(methods[i]), uuid);
            }
            wrote = YES;
            L3DDiagLog(@"KeychainUUID write via %@[KeyChainTool %@]", (pass == 0) ? @"+" : @"-", selName);
        }
        free(methods);
    }
    L3DDiagLog(@"KeyChainTool methods +[%@] -[%@]",
               [classSels componentsJoinedByString:@","],
               [instSels componentsJoinedByString:@","]);
    if (!wrote) L3DDiagLog(@"KeychainUUID write: no matching setter");
}

- (nullable NSString *)readUUIDFromLocalConfig {
    for (NSString *fn in @[@"words.json", @"showpara.json", @"para.json"]) {
        NSString *p = [L3DGetSharedConfigDir() stringByAppendingPathComponent:fn];
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (!d) continue;
        id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        NSString *uuid = L3DFindUUIDInJSONObject(json);
        if (uuid.length) return uuid;
    }
    return nil;
}

- (NSString *)prefsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_prefs.plist"];
}

- (void)reloadSharedPreferences {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self prefsFilePath]];
    if (!dict) return;
    if (dict[@"sourceFormat"]) _sourceFormat = (L3DSourceFormat)[dict[@"sourceFormat"] integerValue];
    if (dict[@"scaleMode"]) _scaleMode = (L3DScaleMode)[dict[@"scaleMode"] integerValue];
    if (dict[@"swapEyes"]) _swapEyes = [dict[@"swapEyes"] boolValue];
    if (dict[@"autoStopWhenNoSurface"]) _autoStopWhenNoSurface = [dict[@"autoStopWhenNoSurface"] boolValue];
    if (dict[@"eyeTrackingEnabled"]) _eyeTrackingEnabled = [dict[@"eyeTrackingEnabled"] boolValue];
    if (dict[@"showEyeDistance"]) _showEyeDistance = [dict[@"showEyeDistance"] boolValue];
    if (dict[@"showEyeDistanceAlert"]) _showEyeDistanceAlert = [dict[@"showEyeDistanceAlert"] boolValue];
    if (dict[@"aiDepthStrength"]) {
        float s = MAX(0.5f, MIN(5.0f, [dict[@"aiDepthStrength"] floatValue]));
        _aiDepthStrength = s;
        _atomicAiDepthStrength.store(s, std::memory_order_relaxed);
    }
    if (dict[@"brightnessGain"]) {
        float g = MAX(1.0f, MIN(2.0f, [dict[@"brightnessGain"] floatValue]));
        _brightnessGain = g;
        _atomicBrightnessGain.store(g, std::memory_order_relaxed);
    }
    if (dict[@"screenBrightnessBoost"]) {
        _screenBrightnessBoost = [dict[@"screenBrightnessBoost"] boolValue];
        gScreenBrightnessBoostOn.store(_screenBrightnessBoost, std::memory_order_release);
    }
    if (dict[@"screenBrightnessTarget"]) {
        float t = MAX(0.5f, MIN(1.0f, [dict[@"screenBrightnessTarget"] floatValue]));
        _screenBrightnessTarget = t;
        gTargetScreenBrightness = t;
    }
}

- (void)saveSharedPreferences {
    NSDictionary *dict = @{
        @"sourceFormat": @(self.sourceFormat),
        @"scaleMode": @(self.scaleMode),
        @"swapEyes": @(self.swapEyes),
        @"autoStopWhenNoSurface": @(self.autoStopWhenNoSurface),
        @"eyeTrackingEnabled": @(self.eyeTrackingEnabled),
        @"showEyeDistance": @(self.showEyeDistance),
        @"showEyeDistanceAlert": @(self.showEyeDistanceAlert),
        @"aiDepthStrength": @(self.aiDepthStrength),
        @"brightnessGain": @(self.brightnessGain),
        @"screenBrightnessBoost": @(self.screenBrightnessBoost),
        @"screenBrightnessTarget": @(self.screenBrightnessTarget),
    };
    [dict writeToFile:[self prefsFilePath] atomically:YES];
}

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device {
    if (!device) {
        device = MTLCreateSystemDefaultDevice();
    }
    if (!device) {
        self.lastErrorMessage = @"无法创建 Metal 设备";
        return NO;
    }

    if (self.isS3DReady && self.api) {
        return YES;
    }

    [self.renderLock lock];
    if (self.isS3DReady && self.api) {
        [self.renderLock unlock];
        return YES;
    }

    if (!L3DLoadS3DApiAndInstallResourceHooks()) {
        self.lastErrorMessage = @"未加载 S3dapi.framework，请检查 Tweaks/Live3D 目录并签名";
        [self.renderLock unlock];
        return NO;
    }

    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls) {
        self.lastErrorMessage = @"MS3DApi 类不可用";
        [self.renderLock unlock];
        return NO;
    }

    id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
    if (!api) {
        self.lastErrorMessage = @"MS3DApi 实例化失败";
        [self.renderLock unlock];
        return NO;
    }

    NSString *savedUUID = [self readUUIDFromLocalConfig];
    // 重签安装会重建 App 容器，配置目录被清空；这里从包内资源回填校准参数，避免每次重装都丢参数
    {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cfgDir = L3DGetSharedConfigDir();
        NSString *resDir = L3DGetResourceDir();
        for (NSString *fn in @[@"showpara.json", @"para.json"]) {
            NSString *dst = [cfgDir stringByAppendingPathComponent:fn];
            if ([fm fileExistsAtPath:dst]) continue;
            NSString *src = [resDir stringByAppendingPathComponent:fn];
            if (![fm fileExistsAtPath:src]) {
                // 这一行以前是静默跳过，导致“包内有原厂校准但没生效”完全看不出来
                L3DDiagLog(@"SeedConfig %@ SKIP srcMissing resDir=%@", fn, resDir);
                continue;
            }
            BOOL ok = [fm copyItemAtPath:src toPath:dst error:nil];
            L3DDiagLog(@"SeedConfig %@ ok=%d -> %@", fn, (int)ok, dst);
        }
        if (!savedUUID.length) savedUUID = [self readUUIDFromLocalConfig];
    }
    L3DPersistKeychainUUID(savedUUID);
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int ret = -1;
    if (savedUUID.length && [api respondsToSelector:@selector(InitMetalWithUUID:uuid:)]) {
        ret = [api InitMetalWithUUID:device uuid:savedUUID];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
        ret = [api InitMetalWithDebug:device uuid:savedUUID ?: @""];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    self.initReturnCode = ret;
    double loadedMove = [api respondsToSelector:@selector(getUserMove)] ? [api getUserMove] : 0.0;
    double loadedCot  = [api respondsToSelector:@selector(getLcdCotB)] ? [api getLcdCotB] : 0.0;
    L3DDiagLog(@"MS3DApi init ret=%d device=%@ uuid=%@ calibrated=%d move=%.6f cot=%.6f",
               ret, device.name, savedUUID ?: @"(none)", (int)self.isCalibrated, loadedMove, loadedCot);
    // 注意：不要在这里调用 getLcdCotA/getLcdWp/getLcdD——InitMetal 返回 1 时内部 S3DParam
    // 仍可能未构造，直接解引用会 SIGSEGV（S3DParam::GetLcdWp, far=0xa8）。

    // ADJust（光学屏/贴膜参数）是否可用，决定 S3dapi 走校准还是未校准分支
    if (apiCls) {
        BOOL hasADJust = [apiCls respondsToSelector:@selector(checkADJustData)] ? [(id)apiCls checkADJustData] : NO;
        NSString *adParams = [apiCls respondsToSelector:@selector(getParams)] ? [(id)apiCls getParams] : nil;
        NSString *kcUUID = [apiCls respondsToSelector:@selector(getKeyChainUUID)] ? [(id)apiCls getKeyChainUUID] : nil;
        L3DDiagLog(@"ADJust check=%d paramsLen=%lu keychainUUID=%@ paramsHead=%@",
                   (int)hasADJust,
                   (unsigned long)adParams.length,
                   kcUUID.length ? kcUUID : @"(none)",
                   adParams.length > 120 ? [adParams substringToIndex:120] : (adParams ?: @"(none)"));

        NSString *docsRoot = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSFileManager *listFm = [NSFileManager defaultManager];
        L3DDiagLog(@"ConfigDir(%@) = %@", L3DGetSharedConfigDir(),
                   [listFm contentsOfDirectoryAtPath:L3DGetSharedConfigDir() error:nil]);
        L3DDiagLog(@"Documents root = %@", [listFm contentsOfDirectoryAtPath:docsRoot error:nil]);
        L3DDiagLog(@"Documents root showpara=%d para=%d words=%d",
                   (int)[listFm fileExistsAtPath:[docsRoot stringByAppendingPathComponent:@"showpara.json"]],
                   (int)[listFm fileExistsAtPath:[docsRoot stringByAppendingPathComponent:@"para.json"]],
                   (int)[listFm fileExistsAtPath:[docsRoot stringByAppendingPathComponent:@"words.json"]]);
    }

    if (ret <= 0) {
        self.lastErrorMessage = [NSString stringWithFormat:@"MS3DApi 初始化失败 (码 %d)", ret];
        [self.renderLock unlock];
        return NO;
    }

    self.api = api;
    self.device = device;
    self.swapBlitQueue = [device newCommandQueue];
    self.isS3DReady = YES;
    self.mixParamsValid = NO;
    self.lastOrientation = -1;
    self.lastInType = -1;
    self.lastErrorMessage = nil;
    _atomicMixDirty.store(true);

    // Official 3D Plus Mode: 由开关控制，参数缺失时子像素交织会整体偏绿
    if ([api respondsToSelector:@selector(setPlusMode:)]) {
        [api setPlusMode:self.plusModeEnabled];
    }
    if ([api respondsToSelector:@selector(handAdjust:)]) {
        [api handAdjust:0];
    }

    __weak L3DEngine *weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            int prev = weakSelf.eyeTrackStatus;
            weakSelf.eyeTrackStatus = status;
            if ((prev <= 0) != (status <= 0) || abs(prev - status) >= 5) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:weakSelf];
                });
            }
        }];
    }

    [self.renderLock unlock];
    [self updateEyeTrackingState];
    return YES;
}

- (void)reloadAfterCalibrationSync {
    dispatch_async(self.eyeTrackQueue, ^{
        [self.renderLock lock];
        id<L3DMS3DApiProtocol> oldApi = self.api;
        self.api = nil;
        self.isS3DReady = NO;
        self.mixParamsValid = NO;
        self.lastOrientation = -1;
        self.lastInType = -1;
        self.eyeTrackStatus = 0;
        self->_atomicMixDirty.store(true);
        if (oldApi) {
            if ([oldApi respondsToSelector:@selector(closeDetectEyes)]) {
                [oldApi closeDetectEyes];
            }
            if ([oldApi respondsToSelector:@selector(shutDown)]) {
                [oldApi shutDown];
            }
        }
        id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
        [self.renderLock unlock];

        // Rebuild a fresh MS3DApi so ShowPhone::getPara() pulls the updated showpara.json
        // and iOSMetal3D / iOSMetalDraw / VIDetectEyes bind to the NEW S3DParam* (initS3DParam: alone does NOT update iOSMetalDraw!).
        if (dev) {
            BOOL ok = [self ensureInitializedWithDevice:dev];
            L3DDiagLog(@"reloadAfterCalibrationSync rebuilt MS3DApi ok=%d", (int)ok);
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
        });
    });
}

- (nullable id<MTLTexture>)depthStencilTextureForDevice:(id<MTLDevice>)device width:(NSUInteger)w height:(NSUInteger)h {
    if (self.depthStencilTex && self.depthStencilTex.width == w && self.depthStencilTex.height == h && self.depthStencilTex.device == device) {
        return self.depthStencilTex;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    self.depthStencilTex = [device newTextureWithDescriptor:desc];
    return self.depthStencilTex;
}

// Pure hardware GPU blit swapping left<->right (SBS/VR-LR) or top<->bottom (TB/VR-TB) halves (~0.05ms on A18)
- (id<MTLTexture>)swapEyesTextureIfNeeded:(id<MTLTexture>)srcTex
                                   device:(id<MTLDevice>)device
                               sourceFmt:(L3DSourceFormat)sourceFmt {
    if (!self.swapEyes || !srcTex || !device) return srcTex;

    BOOL isLR = (sourceFmt == L3DSourceFormatLR || sourceFmt == L3DSourceFormatVR180LR || sourceFmt == L3DSourceFormatVR360LR);
    BOOL isTB = (sourceFmt == L3DSourceFormatTB || sourceFmt == L3DSourceFormatVR180TB || sourceFmt == L3DSourceFormatVR360TB);
    if (!isLR && !isTB) return srcTex;

    NSUInteger w = srcTex.width;
    NSUInteger h = srcTex.height;
    if (w < 4 || h < 4) return srcTex;

    if (!self.swapBlitQueue || self.swapBlitQueue.device != device) {
        self.swapBlitQueue = [device newCommandQueue];
    }
    if (!self.swapBlitQueue) return srcTex;

    if (!self.swapTexture ||
        self.swapTexture.width != w ||
        self.swapTexture.height != h ||
        self.swapTexture.pixelFormat != srcTex.pixelFormat ||
        self.swapTexture.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:srcTex.pixelFormat
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        self.swapTexture = [device newTextureWithDescriptor:desc];
    }
    if (!self.swapTexture) return srcTex;

    id<MTLCommandBuffer> cb = [self.swapBlitQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (isLR) {
        NSUInteger halfW = w / 2;
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(halfW, 0, 0) sourceSize:MTLSizeMake(halfW, h, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(halfW, h, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(halfW, 0, 0)];
    } else {
        NSUInteger halfH = h / 2;
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, halfH, 0) sourceSize:MTLSizeMake(w, halfH, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, halfH, 1)
                    toTexture:self.swapTexture destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, halfH, 0)];
    }
    [blit endEncoding];
    [cb commit];
    // Blit takes <0.1ms and ensures cross-queue visibility before S3dapi's own MTLCommandQueue reads swapTexture
    [cb waitUntilCompleted];
    return self.swapTexture;
}

- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName {
    if (!inputTexture || !drawable || !renderPassDescriptor) return NO;
    if (!forCalibMode && !self.isActive) return NO;

    id<MTLDevice> dev = drawable.texture.device ?: inputTexture.device;
    if (![self ensureInitializedWithDevice:dev]) {
        return NO;
    }

    int inW = (int)inputTexture.width;
    int inH = (int)inputTexture.height;
    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (inW < 2 || inH < 2 || drawW < 2 || drawH < 2) return NO;

    self.lastInputWidth = inW;
    self.lastInputHeight = inH;

    // CRITICAL VERIFIED OFFICIAL REQUIREMENT (from V3DMTKView::createMTKView @ 0x100040dec):
    // displaywidth  = ALWAYS MAX(nativeBounds.w, nativeBounds.h) (long side, e.g. 2532)
    // displayHeight = ALWAYS MIN(nativeBounds.w, nativeBounds.h) (short side, e.g. 1170)
    // NEVER swap them in portrait — orientation=1 handles portrait lenticular rotation!
    if (self.cachedLongSide < 2 || self.cachedShortSide < 2) {
        CGRect nb = [UIScreen mainScreen].nativeBounds;
        self.cachedLongSide  = (int)round(MAX(nb.size.width, nb.size.height));
        self.cachedShortSide = (int)round(MIN(nb.size.width, nb.size.height));
    }
    int screenW = self.cachedLongSide;
    int screenH = self.cachedShortSide;

    // Authoritative screen orientation: 0 = Landscape, 1 = Portrait
    int orientation = isLandscape ? 0 : 1;

    int viewX = (int)floor(viewRectPx.origin.x + 0.5);
    int viewY = (int)floor(viewRectPx.origin.y + 0.5);
    // 视口尺寸如实取自视频矩形：drawable 可能已扩展到整屏（官方几何），
    // 此时若仍用 drawW/drawH 会把视频拉伸到全屏，并让光栅图案相位错位。
    int viewW = (int)floor(viewRectPx.size.width + 0.5);
    int viewH = (int)floor(viewRectPx.size.height + 0.5);
    if (viewW <= 0 || viewW > drawW) viewW = drawW;
    if (viewH <= 0 || viewH > drawH) viewH = drawH;
    if (viewX < 0) viewX = 0;
    if (viewY < 0) viewY = 0;

    int scaleType = (int)self.scaleMode;
    MTLPixelFormat fmt = drawable.texture.pixelFormat;
    int inType = (int)sourceFmt;

    // 2D -> 3D Upgrade: Use CoreML Depth Anything V2-Small on ANE (518x294 + temporal smoothing + GPU DIBR)
    // Generates an SBS stereo texture and feeds S3dapi with inType=1, bypassing S3dapi's heavy 66MB TFLite!
    id<MTLTexture> depthSBSTex = nil;
    if (!forCalibMode && sourceFmt == L3DSourceFormat2D) {
        L3DDepthEngine *depthEngine = [L3DDepthEngine shared];
        [depthEngine prepareWithDevice:dev];
        depthSBSTex = [depthEngine synthesizeSBSTextureFromInput:inputTexture
                                                        device:dev
                                                      swapEyes:self.swapEyes
                                                      plusMode:YES
                                                 depthStrength:_atomicAiDepthStrength.load(std::memory_order_relaxed)];
        if (depthSBSTex) {
            inType = (int)L3DSourceFormatLR; // Feed pre-warped Full-SBS directly to S3dapi lenticular weaver!
        }
    }

    // CRITICAL ASPECT RATIO FIX (verified from S3dapi iOSMetalDraw::draw @ 0xcaa80..0xcab70):
    // For inType=1 (LR), DisplayMode=2 (outscaleType=1, 标准) treats texture as Half-SBS (texW/texH),
    // whereas DisplayMode=3 (outscaleType=2, 3D全宽) applies (texW/texH)*0.5 for Full-SBS (2*eyeW x eyeH)!
    // So when feeding our Full-SBS depthSBSTex, map 标准(1)->2 so original aspect is preserved 1:1 without 2x stretch!
    int mixScaleType = scaleType;
    if (depthSBSTex && scaleType != L3DScaleModeFill) {
        mixScaleType = L3DScaleModeFullWidth;
    }

    // Non-blocking tryLock on normal playback prevents frame pile-up / UI freeze under heavy AI load
    if (forCalibMode) {
        [self.renderLock lock];
    } else if (![self.renderLock tryLock]) {
        return NO;
    }

    if (!self.api || (!forCalibMode && !self.isActive)) {
        [self.renderLock unlock];
        return NO;
    }

    // Ensure Depth32Float_Stencil8 (0x104) is attached for S3dapi's render pipeline
    if (renderPassDescriptor.depthAttachment.texture == nil) {
        id<MTLTexture> dsTex = [self depthStencilTextureForDevice:dev width:(NSUInteger)drawW height:(NSUInteger)drawH];
        if (dsTex) {
            renderPassDescriptor.depthAttachment.texture = dsTex;
            renderPassDescriptor.depthAttachment.loadAction = MTLLoadActionClear;
            renderPassDescriptor.depthAttachment.storeAction = MTLStoreActionDontCare;
            renderPassDescriptor.depthAttachment.clearDepth = 1.0;
            renderPassDescriptor.stencilAttachment.texture = dsTex;
            renderPassDescriptor.stencilAttachment.loadAction = MTLLoadActionClear;
            renderPassDescriptor.stencilAttachment.storeAction = MTLStoreActionDontCare;
        }
    }

    BOOL mixDirty = _atomicMixDirty.exchange(false, std::memory_order_acq_rel);
    BOOL orientationChanged = (self.lastOrientation >= 0 && orientation != self.lastOrientation);
    BOOL needsReconfig = (mixDirty ||
                          !self.mixParamsValid ||
                          drawW != self.lastDrawW ||
                          drawH != self.lastDrawH ||
                          mixScaleType != self.lastScaleType ||
                          orientation != self.lastOrientation ||
                          inType != self.lastInType ||
                          fmt != self.lastPixelFormat);

    if (needsReconfig) {
        [self.api setDrawable:nil renderPassDescriptor:nil];

        int mixRet = [self.api SetTextureMixParam:1
                                     texturewidth:drawW
                                    textureHeight:drawH
                                   outTextureType:0
                                      displaywidth:screenW
                                     displayHeight:screenH
                                     outscaleType:mixScaleType
                                      orientation:orientation
                                 colorPixelFormat:fmt];
        L3DDiagLog(@"SetTextureMixParam ret=%d backend=%@ in=%dx%d drw=%dx%d scr=%dx%d view=(%d,%d,%dx%d) fmt=%lu ori=%d sc=%d inType=%d swap=%d",
                   mixRet, backendName, inW, inH, drawW, drawH, screenW, screenH,
                   viewX, viewY, viewW, viewH, (unsigned long)fmt, orientation, mixScaleType, inType, (int)self.swapEyes);

        // SetTextureMixParam 可能重置内部增强状态，这里按开关重新设置并回读
        if ([self.api respondsToSelector:@selector(setPlusMode:)]) {
            [self.api setPlusMode:self.plusModeEnabled];
        }
        BOOL plusNow = [self.api respondsToSelector:@selector(getPlusMode)] ? [self.api getPlusMode] : NO;
        L3DDiagLog(@"PlusMode get=%d", (int)plusNow);
        self.lastDrawW = drawW;
        self.lastDrawH = drawH;
        self.lastScaleType = mixScaleType;
        self.lastOrientation = orientation;
        self.lastInType = inType;
        self.lastPixelFormat = fmt;
        self.mixParamsValid = YES;

        // CRITICAL PORTRAIT/LANDSCAPE FIX (verified from S3dapi iOSMetalDraw::draw @ 0xcafbc..0xcaff8):
        // iOSMetalDraw caches (0, 0, 2532, 1170) in Landscape, and on Portrait compares
        // (viewY, viewX, subH, subW) == (0, 0, 2532, 1170) which FALSELY MATCHES and skips
        // rebuilding the vertex buffer, leaving lenticular UVs rotated 90 degrees!
        // Bust the cache on the single transition frame by perturbing viewW by 2px so the vertex
        // buffer is guaranteed to rebuild for the new orientation, then restores exact viewW next frame.
        if (orientationChanged) {
            self.pendingOrientationCacheBust = YES;
        }
    }

    int renderViewW = viewW;
    if (self.pendingOrientationCacheBust) {
        self.pendingOrientationCacheBust = NO;
        renderViewW = MAX(2, viewW - 2);
    }

    id<MTLTexture> texToRender = inputTexture;
    if (depthSBSTex) {
        // Depth Anything V2 DIBR shader already applied swapEyes with zero extra blit cost
        texToRender = depthSBSTex;
    } else if (!forCalibMode) {
        texToRender = [self swapEyesTextureIfNeeded:inputTexture device:dev sourceFmt:sourceFmt];
    }
    // 亮度补偿（中性增益，三通道同倍率）。校准不要，避免错觉影响手调判断。
    if (!forCalibMode) {
        texToRender = [self boostedTextureFor:texToRender];
    }

    [self.api setDrawable:drawable renderPassDescriptor:renderPassDescriptor];
    int res = [self.api RenderByTextureId:texToRender
                            inTextureType:inType
                                    viewX:viewX
                                    viewY:viewY
                                    viewW:renderViewW
                                    viewH:viewH];
    [self.api setDrawable:nil renderPassDescriptor:nil];

    // 量化探针：输入帧 vs 交织输出（含黑列）。文件名带 plus 状态，
    // 一次会话里开关 Plus 各采一次即可把“Plus 是否改变交织密度”彻底问死。
    NSUInteger probeAt = self.renderedFrameCount + 1;
    BOOL probeDue = (probeAt == 30 || probeAt == 60 || probeAt == 120);
    if (!forCalibMode && !probeDue && _probeBurst.load(std::memory_order_acquire) > 0) {
        _probeBurst.fetch_sub(1, std::memory_order_acq_rel);
        probeDue = YES;
    }
    if (!forCalibMode && probeDue) {
        double inRGB[3], inOn[3], outRGB[3], outOn[3], blackIn = -1.0, blackOut = -1.0;
        L3DProbeChannelStats(texToRender, dev, self.swapBlitQueue, inRGB, inOn, &blackIn);
        L3DProbeChannelStats(drawable.texture, dev, self.swapBlitQueue, outRGB, outOn, &blackOut);
        double lumIn = 0.2126 * inRGB[0] + 0.7152 * inRGB[1] + 0.0722 * inRGB[2];
        double lumOut = 0.2126 * outRGB[0] + 0.7152 * outRGB[1] + 0.0722 * outRGB[2];
        L3DDiagLog(@"Probe frame=%lu plus=%d gain=%.2f fmt=%lu->%lu | in R/G/B %.1f/%.1f/%.1f (on %.0f/%.0f/%.0f%%)"
                   " | out R/G/B %.1f/%.1f/%.1f (on %.0f/%.0f/%.0f%%) black=%.1f%% | lumaRatio=%.3f",
                   (unsigned long)probeAt, (int)self.plusModeEnabled,
                   _atomicBrightnessGain.load(std::memory_order_relaxed),
                   (unsigned long)texToRender.pixelFormat, (unsigned long)drawable.texture.pixelFormat,
                   inRGB[0], inRGB[1], inRGB[2], inOn[0], inOn[1], inOn[2],
                   outRGB[0], outRGB[1], outRGB[2], outOn[0], outOn[1], outOn[2],
                   blackOut, (lumIn > 0.5) ? (lumOut / lumIn) : -1.0);
    }

    if (res >= 0) {
        if (!forCalibMode) {
            [self noteSynthesizableSurfaceActivity];
        }
        self.renderedFrameCount += 1;
        self.fpsFrameCount += 1;
        CFTimeInterval now = CACurrentMediaTime();
        if (self.fpsLastTime == 0.0) {
            self.fpsLastTime = now;
        } else if (now - self.fpsLastTime >= 0.5) {
            self.renderFPS = (float)(self.fpsFrameCount / (now - self.fpsLastTime));
            self.fpsFrameCount = 0;
            self.fpsLastTime = now;
        }
        if (self.renderedFrameCount == 1 || self.renderedFrameCount == 60) {
            L3DDiagLog(@"RenderByTextureId OK count=%lu backend=%@ in=%dx%d ori=%d inType=%d swap=%d res=%d",
                       (unsigned long)self.renderedFrameCount, backendName, inW, inH, orientation, inType, (int)self.swapEyes, res);
        }
        if (backendName.length && !forCalibMode) {
            self.lastRenderBackend = backendName;
        }
    }
    [self.renderLock unlock];
    return (res >= 0);
}

// MARK: - Lock-Free Property Setters (NEVER block main thread!)

- (BOOL)tryEnable3DSynthesis {
    if (self.displayFormat == L3DDisplayFormat3D) return YES;
    if (self.autoStopWhenNoSurface && !self.hasSynthesizableSurface) {
        L3DDiagLog(@"Blocked enabling 3D synthesis (autoStopWhenNoSurface=YES): no synthesizable surface detected");
        return NO;
    }
    self.displayFormat = L3DDisplayFormat3D;
    return (self.displayFormat == L3DDisplayFormat3D);
}

- (void)setDisplayFormat:(L3DDisplayFormat)displayFormat {
    if (displayFormat == L3DDisplayFormat3D && self.autoStopWhenNoSurface && !self.hasSynthesizableSurface) {
        L3DDiagLog(@"Refused setDisplayFormat:3D because autoStopWhenNoSurface=YES and no surface active");
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
        });
        return;
    }
    if (_displayFormat == displayFormat) return;
    _displayFormat = displayFormat;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (displayFormat == L3DDisplayFormat3D) {
        _activeStartTime.store(CACurrentMediaTime(), std::memory_order_release);
        [[L3DDepthEngine shared] resetTemporalHistory];
        dispatch_async(self.eyeTrackQueue, ^{
            id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
            [self ensureInitializedWithDevice:dev];
            if (self.sourceFormat == L3DSourceFormat2D && dev) {
                [[L3DDepthEngine shared] prepareWithDevice:dev];
            }
            [self updateEyeTrackingState];
        });
    } else {
        [self updateEyeTrackingState];
    }
    [self refreshSurfaceWatchTimer];
    L3DApplyEffectiveIdleTimerDisabled(displayFormat == L3DDisplayFormat3D);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setSourceFormat:(L3DSourceFormat)sourceFormat {
    _sourceFormat = sourceFormat;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (sourceFormat == L3DSourceFormat2D) {
        [[L3DDepthEngine shared] resetTemporalHistory];
        id<MTLDevice> dev = self.device ?: MTLCreateSystemDefaultDevice();
        if (dev) {
            [[L3DDepthEngine shared] prepareWithDevice:dev];
        }
    }
    if ([self isPanoramaFormat]) {
        [self operatePanoramaRatioX:0.0f ratioY:0.0f fov:80.0f];
    }
    [self saveSharedPreferences];
    L3DDiagLog(@"SourceFormat switched -> %ld (%@)", (long)sourceFormat, [L3DEngine nameForSourceFormat:sourceFormat]);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)setScaleMode:(L3DScaleMode)scaleMode {
    _scaleMode = scaleMode;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self saveSharedPreferences];
    L3DDiagLog(@"ScaleMode -> %ld", (long)scaleMode);
}

- (void)setSwapEyes:(BOOL)swapEyes {
    _swapEyes = swapEyes;
    [self saveSharedPreferences];
    L3DDiagLog(@"SwapEyes -> %d", (int)swapEyes);
}

- (void)setAutoStopWhenNoSurface:(BOOL)autoStopWhenNoSurface {
    _autoStopWhenNoSurface = autoStopWhenNoSurface;
    [self saveSharedPreferences];
}

- (void)applyPlusModeSetting {
    if ([self.api respondsToSelector:@selector(setPlusMode:)]) {
        [self.api setPlusMode:self.plusModeEnabled];
    }
    BOOL plusNow = [self.api respondsToSelector:@selector(getPlusMode)] ? [self.api getPlusMode] : NO;
    L3DDiagLog(@"PlusMode apply=%d get=%d", (int)self.plusModeEnabled, (int)plusNow);
    _atomicMixDirty.store(true, std::memory_order_release);
    // 切换后连拍 6 帧探针，用于同一会话内对比交织密度/黑列比例
    _probeBurst.store(6, std::memory_order_release);
}

- (void)setAiDepthStrength:(float)aiDepthStrength {
    [self setAiDepthStrength:aiDepthStrength persist:YES];
}

- (void)setAiDepthStrength:(float)aiDepthStrength persist:(BOOL)persist {
    float clamped = MAX(0.5f, MIN(5.0f, aiDepthStrength));
    _aiDepthStrength = clamped;
    _atomicAiDepthStrength.store(clamped, std::memory_order_relaxed);
    if (persist) {
        [self saveSharedPreferences];
        L3DDiagLog(@"AiDepthStrength -> %.1f", clamped);
    }
}

- (void)setBrightnessGain:(float)brightnessGain {
    [self setBrightnessGain:brightnessGain persist:YES];
}

- (void)setBrightnessGain:(float)brightnessGain persist:(BOOL)persist {
    float clamped = MAX(1.0f, MIN(2.0f, brightnessGain));
    _brightnessGain = clamped;
    _atomicBrightnessGain.store(clamped, std::memory_order_relaxed);
    if (persist) {
        [self saveSharedPreferences];
        L3DDiagLog(@"BrightnessGain -> %.2f", clamped);
    }
}

// 屏幕亮度补偿开关 / 目标亮度：改完立刻生效（3D 中）或立刻恢复（非 3D）
- (void)setScreenBrightnessBoost:(BOOL)screenBrightnessBoost {
    _screenBrightnessBoost = screenBrightnessBoost;
    gScreenBrightnessBoostOn.store(screenBrightnessBoost, std::memory_order_release);
    [self saveSharedPreferences];
    L3DDiagLog(@"ScreenBrightnessBoost -> %d", (int)screenBrightnessBoost);
    L3DApplyEffectiveIdleTimerDisabled(YES);
}

- (void)setScreenBrightnessTarget:(float)screenBrightnessTarget {
    float t = MAX(0.5f, MIN(1.0f, screenBrightnessTarget));
    _screenBrightnessTarget = t;
    gTargetScreenBrightness = t;
    [self saveSharedPreferences];
    L3DApplyEffectiveIdleTimerDisabled(YES);
}

// 送入 S3dapi 之前的中性亮度补偿（三通道同倍率，不可能产生色偏）
- (nullable id<MTLTexture>)boostedTextureFor:(id<MTLTexture>)src {
    if (!src) return src;
    float gain = _atomicBrightnessGain.load(std::memory_order_relaxed);
    if (gain <= 1.001f) return src;

    // 只处理 8bit 非 sRGB 格式：sRGB 目标会在写入时再做一次 linear->sRGB 编码，
    // 正是“绿纱”的成因，这里坚决不碰。
    MTLPixelFormat f = src.pixelFormat;
    if (f != MTLPixelFormatBGRA8Unorm && f != MTLPixelFormatRGBA8Unorm) return src;

    id<MTLDevice> dev = src.device;
    NSUInteger w = src.width, h = src.height;
    if (!dev || w < 4 || h < 4 || !self.swapBlitQueue) return src;

    if (!self.boostPSO || self.boostPSODevice != dev) {
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kL3DBoostMSL options:nil error:&err];
        if (!lib) {
            L3DDiagLog(@"boost shader compile failed: %@", err.localizedDescription);
            return src;
        }
        id<MTLFunction> fn = [lib newFunctionWithName:@"l3d_boost"];
        if (!fn) return src;
        self.boostPSO = [dev newComputePipelineStateWithFunction:fn error:&err];
        if (!self.boostPSO) {
            L3DDiagLog(@"boost PSO failed: %@", err.localizedDescription);
            return src;
        }
        self.boostPSODevice = dev;
    }

    if (!self.boostRing || self.boostRing.count < 3 ||
        self.boostRingW != w || self.boostRingH != h ||
        self.boostRingFmt != f || self.boostRingDevice != dev) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = MTLStorageModePrivate;
        NSMutableArray<id<MTLTexture>> *ring = [NSMutableArray arrayWithCapacity:3];
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [dev newTextureWithDescriptor:d];
            if (t) [ring addObject:t];
        }
        if (ring.count == 0) return src;
        self.boostRing = ring;
        self.boostRingW = w;
        self.boostRingH = h;
        self.boostRingFmt = f;
        self.boostRingDevice = dev;
        self.boostRingIndex = 0;
    }

    id<MTLTexture> dst = self.boostRing[self.boostRingIndex % self.boostRing.count];
    self.boostRingIndex = (self.boostRingIndex + 1) % self.boostRing.count;
    if (!dst) return src;

    id<MTLCommandBuffer> cb = [self.swapBlitQueue commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:self.boostPSO];
    [enc setTexture:src atIndex:0];
    [enc setTexture:dst atIndex:1];
    [enc setBytes:&gain length:sizeof(float) atIndex:0];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    [enc endEncoding];
    [cb commit];
    // 单帧 0.1ms 级；完成后 S3dapi 才能安全读到，跨队列可见性也由此保证
    [cb waitUntilCompleted];
    return dst;
}

- (void)setEyeTrackingEnabled:(BOOL)eyeTrackingEnabled {
    _eyeTrackingEnabled = eyeTrackingEnabled;
    [self updateEyeTrackingState];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistance:(BOOL)showEyeDistance {
    _showEyeDistance = showEyeDistance;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setShowEyeDistanceAlert:(BOOL)showEyeDistanceAlert {
    _showEyeDistanceAlert = showEyeDistanceAlert;
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineEyeStatusDidChangeNotification object:self];
    });
}

- (void)setIsCalibrating:(BOOL)isCalibrating {
    if (_isCalibrating == isCalibrating) return;
    _isCalibrating = isCalibrating;
    _atomicMixDirty.store(true, std::memory_order_release);
    if (!isCalibrating) {
        [self beginManualAdjustStep:0];
    }
    [self updateEyeTrackingState];
    [self refreshSurfaceWatchTimer];
    L3DApplyEffectiveIdleTimerDisabled(self.isActive);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)updateEyeTrackingState {
    BOOL shouldRun = (self.eyeTrackingEnabled &&
                      self.displayFormat == L3DDisplayFormat3D &&
                      !self.isCalibrating);
    dispatch_async(self.eyeTrackQueue, ^{
        if (shouldRun) {
            AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (auth == AVAuthorizationStatusNotDetermined) {
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                    if (granted) [self updateEyeTrackingState];
                }];
                return;
            }
            if (auth != AVAuthorizationStatusAuthorized) return;
        }

        // Run AVCaptureSession start/stop OFF main thread and without holding renderLock during camera startup!
        id<L3DMS3DApiProtocol> api = self.api;
        if (!api) return;
        if (shouldRun) {
            if ([api respondsToSelector:@selector(openDetectEyes)]) [api openDetectEyes];
        } else {
            if ([api respondsToSelector:@selector(closeDetectEyes)]) [api closeDetectEyes];
            self.eyeTrackStatus = 0;
        }
    });
}

// MARK: - VR Panorama, Screenshot, Optical Report

- (void)operatePanoramaRatioX:(float)rx ratioY:(float)ry fov:(float)fov {
    dispatch_async(self.eyeTrackQueue, ^{
        id<L3DMS3DApiProtocol> api = self.api;
        if (api && [api respondsToSelector:@selector(swipeGesture:ratioY:fov:)]) {
            [api swipeGesture:rx ratioY:ry fov:fov];
        }
    });
}

- (nullable UIImage *)capture3DScreenshot {
    UIImage *shot = nil;
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(getVideoShotImage)]) {
        shot = [self.api getVideoShotImage];
    }
    [self.renderLock unlock];
    return shot;
}

- (NSString *)opticalParamsReport {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    NSMutableString *s = [NSMutableString string];
    Class apiCls = L3DGetMS3DApiClass();
    Class utilCls = L3DGetS3DUtilClass();
    NSString *ver = (apiCls && [apiCls respondsToSelector:@selector(getVer)]) ? [(id)apiCls getVer] : @"?";
    NSString *dev = (utilCls && [utilCls respondsToSelector:@selector(getDeviceName)]) ? [(id)utilCls getDeviceName] : @"?";
    BOOL sup = (utilCls && [utilCls respondsToSelector:@selector(isSupportDevice)]) ? [(id)utilCls isSupportDevice] : NO;
    [s appendFormat:@"宿主App: %@\n", [NSBundle mainBundle].bundleIdentifier ?: @"?"];
    [s appendFormat:@"SDK版本: %@ | 机型: %@ (支持=%@)\n", ver ?: @"?", dev ?: @"?", sup ? @"YES" : @"NO"];
    [s appendFormat:@"校准: %@ | InitRet=%d | 画面源=%@ (%dx%d %.0ffps)\n",
     self.isCalibrated ? @"已校准" : @"未校准", self.initReturnCode,
     self.lastRenderBackend, self.lastInputWidth, self.lastInputHeight, self.renderFPS];
    [s appendFormat:@"UUID: %@\n", [self readUUIDFromLocalConfig] ?: @"(未绑定)"];

    [self.renderLock lock];
    id<L3DMS3DApiProtocol> api = self.api;
    // 这些 getter 直接解引用内部 S3DParam。InitMetal 返回 1 时 S3DParam 也可能还没构造，
    // 一旦在“从未真实渲染过一帧”的状态下调用就会 SIGSEGV（S3DParam::GetLcdWp, far=0xa8），
    // 这是崩溃而非 ObjC 异常，@try 接不住，只能靠“已渲染过帧”作为前置条件守住。
    BOOL parametricReady = (api != nil && self.isS3DReady && self.initReturnCode > 0 &&
                            self.isCalibrated && self.renderedFrameCount > 0);
    if (api && self.isS3DReady && self.initReturnCode > 0 && self.isCalibrated) {
        if (!parametricReady) {
            [s appendString:@"\n（请先开启一次 3D 并播放至少一帧，才能读取底层 S3DParam 光学参数）\n"];
        } else {
            [s appendString:@"\n--- 光栅光学参数 ---\n"];
            if ([api respondsToSelector:@selector(getLcdCurrL)])     [s appendFormat:@"CurrL: %.2f mm\n", [api getLcdCurrL]];
            if ([api respondsToSelector:@selector(getLcdBestL)])     [s appendFormat:@"BestL: %.2f mm\n", [api getLcdBestL]];
            if ([api respondsToSelector:@selector(getLcdCotA)])      [s appendFormat:@"CotA: %.6f\n", [api getLcdCotA]];
            if ([api respondsToSelector:@selector(getLcdCotB)])      [s appendFormat:@"CotB: %.6f\n", [api getLcdCotB]];
            if ([api respondsToSelector:@selector(getLcdD)])         [s appendFormat:@"LcdD: %.6f\n", [api getLcdD]];
            if ([api respondsToSelector:@selector(getLcdWp)])        [s appendFormat:@"LcdWp: %.6f\n", [api getLcdWp]];
            if ([api respondsToSelector:@selector(getLcdLineWidth)]) [s appendFormat:@"LineWidth: %.6f\n", [api getLcdLineWidth]];
            if ([api respondsToSelector:@selector(getLcdCover)])     [s appendFormat:@"LcdCover: %.6f\n", [api getLcdCover]];
            if ([api respondsToSelector:@selector(getUserRotate)])   [s appendFormat:@"UserRotate: %.6f\n", [api getUserRotate]];
            if ([api respondsToSelector:@selector(getUserMove)])     [s appendFormat:@"UserMove: %.6f\n", [api getUserMove]];
        }
    }
    [self.renderLock unlock];
    return s;
}

// MARK: - Official Manual & Auto Calibration Proxies

- (void)beginManualAdjustStep:(int)step {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(handAdjust:)]) {
        [self.api handAdjust:step];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
}

- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device {
    if (!imagePath.length) return nil;
    if (!device) device = MTLCreateSystemDefaultDevice();
    [self ensureInitializedWithDevice:device];
    [self.renderLock lock];
    id<MTLTexture> tex = nil;
    if (self.api && [self.api respondsToSelector:@selector(setHandADImagePath:mtkDevice:)]) {
        tex = [self.api setHandADImagePath:imagePath mtkDevice:device];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
    return tex;
}

- (double)userRotate {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotate)]) ? [self.api getUserRotate] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (double)userRotateStep {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserRotateStep)]) ? [self.api getUserRotateStep] : 0.01;
    [self.renderLock unlock];
    return (v > 0.0) ? v : 0.01;
}

- (void)setUserRotate:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserRotate:)]) [self.api setUserRotate:val];
    [self.renderLock unlock];
}

- (double)handADCotFix {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getHandADCotFix)]) ? [self.api getHandADCotFix] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setHandADCotFix:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setHandADCotFix:)]) [self.api setHandADCotFix:val];
    [self.renderLock unlock];
}

- (double)userMove {
    [self.renderLock lock];
    double v = (self.api && [self.api respondsToSelector:@selector(getUserMove)]) ? [self.api getUserMove] : 0.0;
    [self.renderLock unlock];
    return v;
}

- (void)setUserMove:(double)val {
    [self.renderLock lock];
    if (self.api && [self.api respondsToSelector:@selector(setUserMove:)]) [self.api setUserMove:val];
    [self.renderLock unlock];
}

- (void)saveCalibration {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(handADSave)]) [self.api handADSave];
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
        if ([self.api respondsToSelector:@selector(handAdjust:)]) [self.api handAdjust:0];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
    [self saveSharedPreferences];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:L3DEngineStateDidChangeNotification object:self];
    });
}

- (void)resetCalibration {
    [self.renderLock lock];
    if (self.api) {
        if ([self.api respondsToSelector:@selector(setReset)]) [self.api setReset];
        if ([self.api respondsToSelector:@selector(setSave)]) [self.api setSave];
    }
    self.mixParamsValid = NO;
    _atomicMixDirty.store(true, std::memory_order_release);
    [self.renderLock unlock];
}

- (int)autoAdjustInitWithView:(UIView *)containerView {
    [self ensureInitializedWithDevice:MTLCreateSystemDefaultDevice()];
    [self.renderLock lock];
    int ret = -1;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustInit:)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        ret = [self.api AutoAdjustInit:containerView];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
        if (ret >= 0 && [self.api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:)]) {
            CGRect nb = [UIScreen mainScreen].nativeBounds;
            int maxSide = (int)round(MAX(nb.size.width, nb.size.height));
            int minSide = (int)round(MIN(nb.size.width, nb.size.height));
            [self.api SetTextureMixParam:1
                            texturewidth:maxSide
                           textureHeight:minSide
                          outTextureType:0
                            displaywidth:maxSide
                           displayHeight:maxSide
                            outscaleType:1
                             orientation:0];
        }
    }
    [self.renderLock unlock];
    return ret;
}

- (int)autoAdjustProcessImage:(UIImage *)cameraImage {
    if (!cameraImage) return 0;
    [self.renderLock lock];
    int ret = 0;
    if (self.api && [self.api respondsToSelector:@selector(AutoAdjustProcess:)]) {
        try {
            ret = [self.api AutoAdjustProcess:cameraImage];
        } catch (const std::exception &ex) {
            L3DDiagLog(@"AutoAdjustProcess caught C++ exception: %s", ex.what());
            ret = 0;
        } catch (...) {
            L3DDiagLog(@"AutoAdjustProcess caught unknown C++ exception");
            ret = 0;
        }
    }
    [self.renderLock unlock];
    return ret;
}

// MARK: - 3DFan Parameter Sync

- (BOOL)apply3DFanParamsString:(NSString *)paramsStr {
    if (!paramsStr.length) return NO;
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return NO;
    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls || ![apiCls respondsToSelector:@selector(flushParams:)]) return NO;

    L3DSetSpoofBundleIDOnCurrentThread(YES);
    int r = [(id)apiCls flushParams:paramsStr];
    L3DSetSpoofBundleIDOnCurrentThread(NO);
    L3DDiagLog(@"flushParams returned %d", r);
    if (r > 0) {
        [self reloadAfterCalibrationSync];
        return YES;
    }
    return NO;
}

- (nullable NSString *)exportCurrentParamsString {
    if (!L3DLoadS3DApiAndInstallResourceHooks()) return nil;
    Class apiCls = L3DGetMS3DApiClass();
    if (apiCls && [apiCls respondsToSelector:@selector(getParams)]) {
        L3DSetSpoofBundleIDOnCurrentThread(YES);
        NSString *p = [(id)apiCls getParams];
        L3DSetSpoofBundleIDOnCurrentThread(NO);
        if (p.length) return p;
    }
    return nil;
}

- (BOOL)trySyncFromCloudOrLocal {
    NSString *p = [self exportCurrentParamsString];
    if (p.length > 8) {
        return [self apply3DFanParamsString:p];
    }
    return self.isCalibrated;
}

- (BOOL)restoreBundledCalibration {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *resDir = L3DGetResourceDir();
    NSString *rootDir = L3DGetTweakRootDir();
    // 注入方式不同，dylib 落点和资源目录差别很大，这里把所有可能位置都找一遍
    NSArray<NSString *> *candidates = @[
        [resDir stringByAppendingPathComponent:@"showpara.json"],
        [rootDir stringByAppendingPathComponent:@"showpara.json"],
        [[rootDir stringByAppendingPathComponent:@"Live3DResources"] stringByAppendingPathComponent:@"showpara.json"],
        [[rootDir stringByAppendingPathComponent:@"Frameworks/Live3DResources"] stringByAppendingPathComponent:@"showpara.json"],
        [[rootDir stringByAppendingPathComponent:@".."] stringByAppendingPathComponent:@"showpara.json"],
        [[resDir stringByAppendingPathComponent:@"TDBundle.bundle"] stringByAppendingPathComponent:@"showpara.json"],
        [[resDir stringByAppendingPathComponent:@"S3dapi.framework"] stringByAppendingPathComponent:@"showpara.json"],
        [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"showpara.json.bundled"],
    ];
    NSData *data = nil;
    for (NSString *p in candidates) {
        BOOL exists = [fm fileExistsAtPath:p];
        L3DDiagLog(@"restoreBundledCalibration probe %@ exists=%d", p, (int)exists);
        if (exists) {
            data = [NSData dataWithContentsOfFile:p];
            if (data.length >= 32) {
                L3DDiagLog(@"restoreBundledCalibration 使用文件 %@ (%lu bytes)", p, (unsigned long)data.length);
                break;
            }
            data = nil;
        }
    }
    if (!data) {
        // 兜底：官方参数直接内嵌在 dylib 里，不依赖任何外部文件
        data = [kL3DOfficialShowparaJSON dataUsingEncoding:NSUTF8StringEncoding];
        L3DDiagLog(@"restoreBundledCalibration 未找到外部文件，改用内嵌官方参数 (%lu bytes)", (unsigned long)data.length);
    }
    if (data.length < 32) {
        L3DDiagLog(@"restoreBundledCalibration: 参数数据无效");
        return NO;
    }

    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    if (L3DGetSharedConfigDir().length) [targets addObject:L3DGetSharedConfigDir()];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length) [targets addObject:docs];

    BOOL any = NO;
    for (NSString *dir in targets) {
        NSString *dst = [dir stringByAppendingPathComponent:@"showpara.json"];
        // 覆盖前备份，避免原厂参数被校准流程永久冲掉
        if ([fm fileExistsAtPath:dst]) {
            NSString *bak = [dir stringByAppendingPathComponent:@"showpara.prev.json"];
            [fm removeItemAtPath:bak error:nil];
            [fm copyItemAtPath:dst toPath:bak error:nil];
        }
        BOOL ok = [data writeToFile:dst atomically:YES];
        L3DDiagLog(@"restoreBundledCalibration -> %@ ok=%d bytes=%lu", dst, (int)ok, (unsigned long)data.length);
        if (ok) any = YES;
    }
    if (!any) return NO;

    // 包内参数里带着 UUID，重建时会被 readUUIDFromLocalConfig 读出来并写入 Keychain
    [self reloadAfterCalibrationSync];
    Class apiCls = L3DGetMS3DApiClass();
    BOOL check = (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) ? [(id)apiCls checkADJustData] : NO;
    L3DDiagLog(@"restoreBundledCalibration done checkADJustData=%d", (int)check);
    return YES;
}

// 校准完成后把 SDK 内部参数导出再导回，让 SDK 自己写出 showpara.json + Keychain UUID
- (void)persistCalibrationToLocalFiles {
    NSString *p = [self exportCurrentParamsString];
    L3DDiagLog(@"persistCalibration getParams len=%lu head=%@",
               (unsigned long)p.length,
               p.length > 80 ? [p substringToIndex:80] : (p ?: @"(none)"));
    if (p.length > 8) {
        BOOL ok = [self apply3DFanParamsString:p];
        L3DDiagLog(@"persistCalibration flushParams ok=%d", (int)ok);
    }
    // flushParams 在重签注入环境里会返回成功但磁盘无文件，这里按官方文件结构自行落盘
    BOOL wrote = [self writeCalibrationFileFromParamsString:p];
    L3DDiagLog(@"persistCalibration writeShowpara=%d", (int)wrote);
    [self reloadAfterCalibrationSync];
    Class apiCls = L3DGetMS3DApiClass();
    BOOL check = (apiCls && [apiCls respondsToSelector:@selector(checkADJustData)]) ? [(id)apiCls checkADJustData] : NO;
    L3DDiagLog(@"persistCalibration afterReload checkADJustData=%d", (int)check);
}

// 把 getParams 导出的参数字典写成官方 showpara.json 结构（State/Describe/Data/KeyId）
- (BOOL)writeCalibrationFileFromParamsString:(NSString *)params {
    if (params.length < 9) return NO;
    NSData *raw = [params dataUsingEncoding:NSUTF8StringEncoding];
    id obj = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    if (![obj isKindOfClass:[NSDictionary class]]) {
        L3DDiagLog(@"writeShowpara: params is not JSON");
        return NO;
    }
    NSDictionary *src = (NSDictionary *)obj;
    id data = [src[@"Data"] isKindOfClass:[NSDictionary class]] ? src[@"Data"] : src;
    if (![data isKindOfClass:[NSDictionary class]]) return NO;

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"State"] = @"true";
    out[@"Describe"] = @"ok!";
    out[@"Data"] = data;
    out[@"KeyId"] = src[@"KeyId"] ?: @(0);
    NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    if (!json) return NO;

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    BOOL any = NO;
    for (NSString *dir in @[L3DGetSharedConfigDir() ?: @"", docs ?: @""]) {
        if (!dir.length) continue;
        NSString *path = [dir stringByAppendingPathComponent:@"showpara.json"];
        // 覆盖前备份：自动校准会把 SDK 内存参数写回，容易把包内原厂校准冲掉
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:path]) {
            NSString *bak = [dir stringByAppendingPathComponent:@"showpara.prev.json"];
            [fm removeItemAtPath:bak error:nil];
            [fm copyItemAtPath:path toPath:bak error:nil];
        }
        BOOL ok = [json writeToFile:path atomically:YES];
        L3DDiagLog(@"writeShowpara -> %@ ok=%d bytes=%lu", path, (int)ok, (unsigned long)json.length);
        if (ok) any = YES;
    }
    return any;
}

@end
