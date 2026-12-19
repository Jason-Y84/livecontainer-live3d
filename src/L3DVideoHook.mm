#import "L3DVideoHook.h"
#import "L3DDepthEngine.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <atomic>
#include <cstdlib>
#import <cstring>
#import <objc/runtime.h>
#import <vector>

static const void *kL3DVideoOverlayKey = &kL3DVideoOverlayKey;
static const void *kL3DVideoOutputKey = &kL3DVideoOutputKey;
static const void *kL3DEAGLLayerKey = &kL3DEAGLLayerKey;
static const void *kL3DConvTextureKey = &kL3DConvTextureKey;
static const void *kL3DBusyFlagKey = &kL3DBusyFlagKey;
static const void *kL3DRendererOwnerLayerKey = &kL3DRendererOwnerLayerKey;
static const void *kL3DReadFBOKey = &kL3DReadFBOKey;
static const void *kL3DDownFBOKey = &kL3DDownFBOKey;
static const void *kL3DDownRBKey = &kL3DDownRBKey;
static const void *kL3DDownSizeKey = &kL3DDownSizeKey;
static const void *kL3DGLInteropRingKey = &kL3DGLInteropRingKey;
static const void *kL3DGeometryCacheKey = &kL3DGeometryCacheKey;
static const void *kL3DKeepAwakeTagKey = &kL3DKeepAwakeTagKey;
// 标记“我们自己创建”的 AVPlayerItemVideoOutput，避免 DirectPull 后端重复渲染同一帧
static const void *kL3DOwnOutputKey = &kL3DOwnOutputKey;

void L3DMarkOwnKeepAwakeLayer(id layerOrPlayer) {
    if (!layerOrPlayer) return;
    objc_setAssociatedObject(layerOrPlayer, kL3DKeepAwakeTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

BOOL L3DIsOwnKeepAwakeLayer(id layerOrPlayer) {
    if (!layerOrPlayer) return NO;
    return [objc_getAssociatedObject(layerOrPlayer, kL3DKeepAwakeTagKey) boolValue];
}

static std::atomic<bool> gGLInFlight{false};
static std::atomic<double> gGLInFlightStart{0.0};
static std::atomic<double> gLastGLCaptureTime{0.0};
static std::atomic<int> gGLBgRaSupport{0}; // 0=untested, 1=BGRA supported, -1=RGBA fallback

// Moonlight / AVSampleBufferDisplayLayer hardware VideoToolbox state
static std::atomic<bool> gVTRenderInFlight{false};
static std::atomic<double> gVTRenderStart{0.0};
static std::atomic<double> gLastVTRenderSubmitTime{0.0};
static std::atomic<bool> gRequestMoonlightIDR{false};
static std::atomic<double> gLastIDRRequestTime{0.0};

@interface L3DWeakBox : NSObject
@property (nonatomic, weak, nullable) id value;
+ (instancetype)boxWithValue:(nullable id)value;
@end

@implementation L3DWeakBox
+ (instancetype)boxWithValue:(nullable id)value {
    L3DWeakBox *b = [[L3DWeakBox alloc] init];
    b.value = value;
    return b;
}
@end

static BOOL L3DComputeLayerOnScreenInfo(CALayer *lay,
                                        CGRect * _Nullable outRectInWin,
                                        CGFloat * _Nullable outVisibleArea,
                                        CALayer * _Nullable * _Nullable outRootLayer) {
    if (!lay || lay.bounds.size.width < 80 || lay.bounds.size.height < 80) return NO;
    CALayer *cur = lay;
    UIWindow *win = nil;
    CALayer *winLayer = nil;
    CALayer *topLayer = nil;
    while (cur) {
        if (cur.hidden || cur.opacity <= 0.01f) return NO;
        // On iOS 16+/27, UIWindow.layer has a private superlayer (_UIContextLayer) whose delegate is nil!
        // Capture UIWindow during the walk instead of assuming the topmost CALayer is UIWindow.layer!
        if (!win && [cur.delegate isKindOfClass:[UIWindow class]]) {
            win = (UIWindow *)cur.delegate;
            winLayer = cur;
        }
        topLayer = cur;
        cur = cur.superlayer;
    }
    if (win) {
        if (win.hidden || win.alpha <= 0.01f) return NO;
    } else if (topLayer) {
        winLayer = topLayer;
    } else {
        return NO;
    }
    if (!winLayer || winLayer.bounds.size.width < 1.0 || winLayer.bounds.size.height < 1.0) return NO;

    CGRect rectInWin = [lay convertRect:lay.bounds toLayer:winLayer];
    CGRect visRect = CGRectIntersection(rectInWin, winLayer.bounds);
    if (CGRectIsNull(visRect) || CGRectIsEmpty(visRect)) return NO;

    CGFloat visArea = visRect.size.width * visRect.size.height;
    CGFloat fullArea = MAX(1.0, rectInWin.size.width * rectInWin.size.height);
    if (outRectInWin) *outRectInWin = rectInWin;
    if (outVisibleArea) *outVisibleArea = visArea;
    if (outRootLayer) *outRootLayer = winLayer;

    return (visRect.size.width >= 60.0 &&
            visRect.size.height >= 60.0 &&
            visArea >= 6400.0 &&
            (visArea / fullArea) >= 0.30);
}

@interface L3DVideoTexRing : NSObject
@property (nonatomic, strong) NSMutableArray<id<MTLTexture>> *textures;
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;
@property (nonatomic, assign) MTLPixelFormat pixelFormat;
@property (nonatomic, assign) NSUInteger nextIndex;
@end

@implementation L3DVideoTexRing
@end

// Zero-Copy OpenGL ES 3 <-> Metal IOSurface Interop Ring (3-slot triple buffer)
// Replaces synchronous glReadPixels + CPU Y-flip + CPU BGRA swap + CPU replaceRegion with
// a single <0.1ms GPU glBlitFramebuffer straight into a Metal-readable IOSurface!
@interface L3DGLInteropSlot : NSObject
@property (nonatomic, assign) CVPixelBufferRef pixelBuffer;
@property (nonatomic, assign) CVOpenGLESTextureRef glTexRef;
@property (nonatomic, assign) CVMetalTextureRef mtlTexRef;
@property (nonatomic, strong, nullable) id<MTLTexture> metalTexture;
@property (nonatomic, assign) GLuint fbo;
@property (nonatomic, assign) GLuint glTexName;
@end

@implementation L3DGLInteropSlot
- (void)dealloc {
    if (_mtlTexRef) { CFRelease(_mtlTexRef); _mtlTexRef = NULL; }
    if (_glTexRef) { CFRelease(_glTexRef); _glTexRef = NULL; }
    if (_pixelBuffer) { CVPixelBufferRelease(_pixelBuffer); _pixelBuffer = NULL; }
}
@end

@interface L3DGLInteropRing : NSObject
@property (nonatomic, assign) CVOpenGLESTextureCacheRef glCache;
@property (nonatomic, assign) CVMetalTextureCacheRef mtlCache;
@property (nonatomic, strong) NSMutableArray<L3DGLInteropSlot *> *slots;
@property (nonatomic, assign) GLint width;
@property (nonatomic, assign) GLint height;
@property (nonatomic, assign) NSUInteger nextIndex;
@property (nonatomic, assign) BOOL disabled;
@end

@implementation L3DGLInteropRing
- (void)deleteFBOsOnCurrentContext {
    for (L3DGLInteropSlot *s in self.slots) {
        if (s.fbo != 0) {
            GLuint f = s.fbo;
            glDeleteFramebuffers(1, &f);
            s.fbo = 0;
        }
    }
    [self.slots removeAllObjects];
    if (self.glCache) CVOpenGLESTextureCacheFlush(self.glCache, 0);
    if (self.mtlCache) CVMetalTextureCacheFlush(self.mtlCache, 0);
}
- (void)dealloc {
    if (_glCache) { CFRelease(_glCache); _glCache = NULL; }
    if (_mtlCache) { CFRelease(_mtlCache); _mtlCache = NULL; }
}
@end

@interface L3DOverlayGeometryCache : NSObject
@property (nonatomic, assign) CGRect ownerBounds;
@property (nonatomic, assign) CGRect rectInWindow;
@property (nonatomic, assign) CGRect rectPx;
@property (nonatomic, assign) CGRect viewRectPx;
@property (nonatomic, assign) CGSize targetDrawableSize;
@property (nonatomic, assign) CGFloat onScreenArea;
@property (nonatomic, assign) BOOL isLandscape;
@property (nonatomic, assign) BOOL isVisible;
@property (nonatomic, assign) BOOL isOnScreen;
@property (nonatomic, assign) CFTimeInterval lastSyncTime;
@property (nonatomic, assign) CFTimeInterval lastRenderedTime;
@property (nonatomic, assign) CFTimeInterval lastPresentTime;
@property (nonatomic, assign) NSUInteger lastInputWidth;
@property (nonatomic, assign) NSUInteger lastInputHeight;
@end

@implementation L3DOverlayGeometryCache
@end

@interface L3DVideoHookManager : NSObject
@property (nonatomic, strong) NSHashTable<AVPlayerLayer *> *playerLayers;
@property (nonatomic, strong) NSHashTable<CALayer *> *allOverlayOwners;
@property (nonatomic, strong) NSHashTable<CAEAGLLayer *> *trackedEAGLLayers;
@property (nonatomic, weak, nullable) CAEAGLLayer *primaryGLLayer;
@property (nonatomic, strong, nullable) NSTimer *overlayMaintenanceTimer;
@property (nonatomic, assign) CFTimeInterval lastMaintScanTime;
@property (nonatomic, strong) NSLock *layerTableLock;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@property (nonatomic, strong) dispatch_queue_t vtDecodeQueue;
@property (nonatomic, strong, nullable) CADisplayLink *displayLink;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> convQueue;
@property (nonatomic, strong, nullable) CIContext *ciContext;
@property (nonatomic, assign) CVMetalTextureCacheRef textureCache;
@property (nonatomic, assign) CGColorSpaceRef srgbSpace;
@property (nonatomic, assign) CGFloat cachedNativeScale;

// Hardware VideoToolbox session for compressed CMSampleBuffer streams (Moonlight H.264/HEVC/AV1!)
@property (nonatomic, assign) VTDecompressionSessionRef vtSession;
@property (nonatomic, assign) CMFormatDescriptionRef vtFormatDesc;
@property (nonatomic, assign) BOOL vtGotSyncFrame;
@property (nonatomic, assign) int vtDecodeErrors;
@property (nonatomic, weak, nullable) CALayer *activeCompressedOwnerLayer;

+ (instancetype)shared;
- (void)registerPlayerLayer:(AVPlayerLayer *)layer;
- (void)registerEAGLLayer:(CAEAGLLayer *)layer;
- (nullable CAEAGLLayer *)bestVisibleEAGLLayerMatchingWidth:(int)w height:(int)h preferred:(nullable CAEAGLLayer *)preferred;
- (AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player;
- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer createIfNeeded:(BOOL)create;
- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend;
- (void)renderPixelBufferOnRenderQueue:(CVPixelBufferRef)pixelBuffer
                               overlay:(CAMetalLayer *)overlay
                                rectPx:(CGRect)rectPx
                           isLandscape:(BOOL)isLandscape
                            ownerLayer:(CALayer *)ownerLayer
                               backend:(NSString *)backend;
- (void)enqueueCompressedSampleBuffer:(CMSampleBufferRef)sampleBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend;
- (void)submitGLTexture:(id<MTLTexture>)tex ontoOwnerLayer:(CALayer *)ownerLayer;
- (nullable id<MTLTexture>)reusableTextureForOwner:(CALayer *)owner width:(NSUInteger)w height:(NSUInteger)h format:(MTLPixelFormat)fmt;
- (void)scanAllWindowsForVideoLayers;
- (void)maintainActiveOverlays;
- (nullable CALayer *)bestVisibleMetalOwnerLayer;
- (void)installFlutterTextureHooksIfNeeded;
- (void)refreshActiveState;
@end

static BOOL L3DIsSyncSampleBuffer(CMSampleBufferRef sb) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!attachments || CFArrayGetCount(attachments) == 0) return YES;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (!dict) return YES;
    CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
    return (notSync == NULL || !CFBooleanGetValue(notSync));
}

static void L3DRequestOneShotIDRIfNeeded(void) {
    double now = CACurrentMediaTime();
    double prev = gLastIDRRequestTime.load(std::memory_order_relaxed);
    // 3.0s cooldown prevents repeated reinitializeDisplayLayer reset loops in Moonlight
    if ((now - prev) >= 3.0) {
        if (gLastIDRRequestTime.compare_exchange_strong(prev, now)) {
            gRequestMoonlightIDR.store(true, std::memory_order_release);
        }
    }
}

static void L3DVTDecompressionOutputCallback(void *decompressionOutputRefCon,
                                             void *sourceFrameRefCon,
                                             OSStatus status,
                                             VTDecodeInfoFlags infoFlags,
                                             CVImageBufferRef imageBuffer,
                                             CMTime presentationTimeStamp,
                                             CMTime presentationDuration) {
    L3DVideoHookManager *mgr = (__bridge L3DVideoHookManager *)decompressionOutputRefCon;
    if (!mgr || status != noErr || !imageBuffer || ![L3DEngine shared].isActive) {
        if (status != noErr && mgr) {
            mgr.vtDecodeErrors += 1;
            if (!mgr.vtGotSyncFrame || mgr.vtDecodeErrors >= 30) {
                mgr.vtDecodeErrors = 0;
                L3DRequestOneShotIDRIfNeeded();
            }
        }
        return;
    }

    mgr.vtGotSyncFrame = YES;
    mgr.vtDecodeErrors = 0;

    CALayer *ownerLayer = mgr.activeCompressedOwnerLayer;
    if (!ownerLayer) return;

    double nowT = CACurrentMediaTime();
    // Lock cleanly to 30 Hz in AI 2D->3D mode (1/33s avoids 60Hz VSync beat-skipping to 20fps!)
    if ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) {
        double prevSub = gLastVTRenderSubmitTime.load(std::memory_order_relaxed);
        if ((nowT - prevSub) < (1.0 / 33.0)) {
            return;
        }
    }

    // Never block vtDecodeQueue: drop ONLY the 3D render if previous frame is still rendering!
    if (gVTRenderInFlight.load(std::memory_order_acquire) &&
        (nowT - gVTRenderStart.load(std::memory_order_relaxed)) > 0.6) {
        gVTRenderInFlight.store(false, std::memory_order_release);
    }

    bool expected = false;
    if (!gVTRenderInFlight.compare_exchange_strong(expected, true)) {
        return;
    }
    gVTRenderStart.store(nowT, std::memory_order_relaxed);
    gLastVTRenderSubmitTime.store(nowT, std::memory_order_relaxed);

    CVPixelBufferRef pb = (CVPixelBufferRef)imageBuffer;
    CVPixelBufferRetain(pb);

    CAMetalLayer *overlay = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
    L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
    CFTimeInterval now = CACurrentMediaTime();

    if (!overlay || overlay.hidden || !cache || !cache.isVisible || !cache.isOnScreen || (now - cache.lastSyncTime) > 0.35) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [mgr syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
            CAMetalLayer *ov = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
            L3DOverlayGeometryCache *c = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
            if (!ov || !c || !c.isVisible || ![L3DEngine shared].isActive) {
                CVPixelBufferRelease(pb);
                gVTRenderInFlight.store(false);
                return;
            }
            CGRect rPx = c.rectPx;
            BOOL isLand = c.isLandscape;
            dispatch_async(mgr.renderQueue, ^{
                @autoreleasepool {
                    [mgr renderPixelBufferOnRenderQueue:pb overlay:ov rectPx:rPx isLandscape:isLand ownerLayer:ownerLayer backend:@"Moonlight-VT"];
                }
                CVPixelBufferRelease(pb);
                gVTRenderInFlight.store(false);
            });
        });
        return;
    }

    CGRect rPx = cache.rectPx;
    BOOL isLand = cache.isLandscape;
    dispatch_async(mgr.renderQueue, ^{
        @autoreleasepool {
            [mgr renderPixelBufferOnRenderQueue:pb overlay:overlay rectPx:rPx isLandscape:isLand ownerLayer:ownerLayer backend:@"Moonlight-VT"];
        }
        CVPixelBufferRelease(pb);
        gVTRenderInFlight.store(false);
    });
}

@implementation L3DVideoHookManager

+ (instancetype)shared {
    static L3DVideoHookManager *mgr = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mgr = [[L3DVideoHookManager alloc] init];
    });
    return mgr;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _playerLayers = [NSHashTable weakObjectsHashTable];
        _allOverlayOwners = [NSHashTable weakObjectsHashTable];
        _trackedEAGLLayers = [NSHashTable weakObjectsHashTable];
        _layerTableLock = [[NSLock alloc] init];
        dispatch_queue_attr_t renderAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _renderQueue = dispatch_queue_create("com.live3d.metal.render", renderAttr);
        dispatch_queue_attr_t vtAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _vtDecodeQueue = dispatch_queue_create("com.live3d.vt.decode", vtAttr);
        _device = MTLCreateSystemDefaultDevice();
        _srgbSpace = CGColorSpaceCreateDeviceRGB();
        _cachedNativeScale = [UIScreen mainScreen].nativeScale;
        if (_cachedNativeScale < 1.0) _cachedNativeScale = 3.0;
        if (_device) {
            _convQueue = [_device newCommandQueue];
            _ciContext = [CIContext contextWithMTLDevice:_device options:@{
                kCIContextWorkingColorSpace: [NSNull null],
                kCIContextCacheIntermediates: @NO,
            }];
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_textureCache);
        }
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(refreshActiveState)
                                                     name:L3DEngineStateDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [self teardownVTSessionLocked];
    if (_textureCache) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
    if (_srgbSpace) {
        CGColorSpaceRelease(_srgbSpace);
        _srgbSpace = NULL;
    }
}

- (void)teardownVTSessionLocked {
    if (_vtSession) {
        VTDecompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (_vtFormatDesc) {
        CFRelease(_vtFormatDesc);
        _vtFormatDesc = NULL;
    }
    _vtGotSyncFrame = NO;
    _vtDecodeErrors = 0;
}

- (BOOL)ensureVTSessionForFormatLocked:(CMFormatDescriptionRef)fmtDesc {
    if (!fmtDesc) return NO;
    if (_vtSession && _vtFormatDesc && CMFormatDescriptionEqual(_vtFormatDesc, fmtDesc)) {
        return YES;
    }
    [self teardownVTSessionLocked];

    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = L3DVTDecompressionOutputCallback;
    cb.decompressionOutputRefCon = (__bridge void *)self;

    VTDecompressionSessionRef sess = NULL;
    OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                               fmtDesc,
                                               NULL,
                                               (__bridge CFDictionaryRef)destAttrs,
                                               &cb,
                                               &sess);
    if (st != noErr || !sess) {
        L3DDiagLog(@"VTDecompressionSessionCreate (BGRA) failed: %d, retrying with native pixel format", (int)st);
        st = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                          fmtDesc,
                                          NULL,
                                          NULL,
                                          &cb,
                                          &sess);
    }
    if (st != noErr || !sess) {
        L3DDiagLog(@"VTDecompressionSessionCreate failed: %d", (int)st);
        return NO;
    }
    VTSessionSetProperty(sess, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);

    _vtSession = sess;
    _vtFormatDesc = (CMFormatDescriptionRef)CFRetain(fmtDesc);
    _vtGotSyncFrame = NO;
    _vtDecodeErrors = 0;

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmtDesc);
    FourCharCode codec = CMFormatDescriptionGetMediaSubType(fmtDesc);
    L3DDiagLog(@"Created hardware VTDecompressionSession: %dx%d codec='%c%c%c%c'",
               dims.width, dims.height,
               (char)((codec >> 24) & 0xFF), (char)((codec >> 16) & 0xFF),
               (char)((codec >> 8) & 0xFF), (char)(codec & 0xFF));
    return YES;
}

- (void)enqueueCompressedSampleBuffer:(CMSampleBufferRef)sampleBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend {
    if (!sampleBuffer || !ownerLayer || ![L3DEngine shared].isActive) return;

    CMFormatDescriptionRef fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!fmtDesc || CMFormatDescriptionGetMediaType(fmtDesc) != kCMMediaType_Video) return;

    self.activeCompressedOwnerLayer = ownerLayer;
    BOOL isSync = L3DIsSyncSampleBuffer(sampleBuffer);

    CFRetain(sampleBuffer);
    dispatch_async(self.vtDecodeQueue, ^{
        @autoreleasepool {
            if (![L3DEngine shared].isActive) {
                CFRelease(sampleBuffer);
                return;
            }
            BOOL createdFresh = (self.vtSession == NULL);
            if (![self ensureVTSessionForFormatLocked:fmtDesc]) {
                CFRelease(sampleBuffer);
                return;
            }
            if (isSync) {
                self.vtGotSyncFrame = YES;
            } else if (createdFresh || !self.vtGotSyncFrame) {
                // Mid-stream 2D -> 3D switch in Moonlight (infinite GOP):
                // Request a one-shot IDR keyframe from Moonlight so decoding starts cleanly in ~15ms!
                L3DRequestOneShotIDRIfNeeded();
            }

            VTDecodeInfoFlags outFlags = 0;
            OSStatus st = VTDecompressionSessionDecodeFrame(self.vtSession,
                                                            sampleBuffer,
                                                            0, // synchronous on dedicated vtDecodeQueue (<1ms on A18)
                                                            NULL,
                                                            &outFlags);
            if (st != noErr) {
                self.vtDecodeErrors += 1;
                if (!self.vtGotSyncFrame || self.vtDecodeErrors >= 10) {
                    self.vtDecodeErrors = 0;
                    L3DRequestOneShotIDRIfNeeded();
                }
            }
            CFRelease(sampleBuffer);
        }
    });
}

- (void)registerPlayerLayer:(AVPlayerLayer *)layer {
    if (!layer || L3DIsOwnKeepAwakeLayer(layer) || L3DIsOwnKeepAwakeLayer(layer.player)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (L3DIsOwnKeepAwakeLayer(layer) || L3DIsOwnKeepAwakeLayer(layer.player)) return;
        [self.playerLayers addObject:layer];
        if (layer.player) {
            [self attachOutputIfNeededForPlayer:layer.player];
        }
        [self refreshActiveState];
    });
}

- (void)registerEAGLLayer:(CAEAGLLayer *)layer {
    if (!layer) return;
    [self.layerTableLock lock];
    [self.trackedEAGLLayers addObject:layer];
    [self.layerTableLock unlock];
}

- (nullable CAEAGLLayer *)bestVisibleEAGLLayerMatchingWidth:(int)w height:(int)h preferred:(nullable CAEAGLLayer *)preferred {
    CGFloat scale = self.cachedNativeScale;

    auto isLayerAttached = ^BOOL(CAEAGLLayer *lay) {
        if (!lay || lay.hidden || !lay.superlayer) return NO;
        CGRect b = lay.bounds;
        return (b.size.width >= 80 && b.size.height >= 80);
    };

    auto layerMatchesSize = ^BOOL(CAEAGLLayer *lay) {
        if (!isLayerAttached(lay)) return NO;
        CGRect b = lay.bounds;
        CGFloat lScale = lay.contentsScale > 0.5 ? lay.contentsScale : scale;
        int ew = (int)round(b.size.width * lScale);
        int eh = (int)round(b.size.height * lScale);
        return (abs(ew - w) <= 64 && abs(eh - h) <= 64);
    };

    CAEAGLLayer *primary = nil;
    NSArray<CAEAGLLayer *> *snapshot = nil;
    [self.layerTableLock lock];
    primary = self.primaryGLLayer;
    snapshot = self.trackedEAGLLayers.allObjects;
    [self.layerTableLock unlock];

    // CRITICAL ANTI-FREEZE RULE FOR SHORT-VIDEO FEEDS (e.g. lilite 刷视频模式 / orientation switch):
    // When multiple CAEAGLLayers exist simultaneously (current video + off-screen preloaded cell),
    // ONLY capture frames belonging to the single on-screen primaryGLLayer! Capturing secondary/off-screen
    // CAEAGLLayers causes SetTextureMixParam thrashing AND 1.0s CAMetalLayer.nextDrawable stalls!
    if (primary && isLayerAttached(primary)) {
        if (preferred != nil && preferred != primary) {
            return nil; // Ignore background/off-screen preloader EAGLContext completely!
        }
        if (preferred == primary || layerMatchesSize(primary) || snapshot.count <= 1) {
            return primary;
        }
        // Size mismatch on shared context without preferred binding -> ignore off-screen cell frame
        return nil;
    }

    // Primary not chosen yet: prefer an on-screen layer matching size, and schedule main-thread primary election
    dispatch_async(dispatch_get_main_queue(), ^{
        [self maintainActiveOverlays];
    });

    if (preferred && layerMatchesSize(preferred)) {
        L3DOverlayGeometryCache *pc = objc_getAssociatedObject(preferred, kL3DGeometryCacheKey);
        if (!pc || pc.isOnScreen || pc.lastSyncTime == 0.0) {
            return preferred;
        }
    }

    CAEAGLLayer *bestExact = nil;
    CGFloat bestExactArea = 0;
    CAEAGLLayer *bestFallback = nil;
    CGFloat bestFallbackArea = 0;
    for (CAEAGLLayer *lay in snapshot) {
        if (!isLayerAttached(lay)) continue;
        L3DOverlayGeometryCache *c = objc_getAssociatedObject(lay, kL3DGeometryCacheKey);
        if (c && c.lastSyncTime > 0.0 && !c.isOnScreen) continue;
        CGFloat area = (c && c.onScreenArea > 0.0) ? c.onScreenArea : (lay.bounds.size.width * lay.bounds.size.height);
        if (layerMatchesSize(lay)) {
            if (area > bestExactArea) {
                bestExactArea = area;
                bestExact = lay;
            }
        }
        if (area > bestFallbackArea) {
            bestFallbackArea = area;
            bestFallback = lay;
        }
    }
    if (bestExact) return bestExact;
    if (preferred && isLayerAttached(preferred)) {
        L3DOverlayGeometryCache *pc = objc_getAssociatedObject(preferred, kL3DGeometryCacheKey);
        if (!pc || pc.isOnScreen || pc.lastSyncTime == 0.0) {
            return preferred;
        }
    }
    return bestFallback;
}

- (void)scanSublayersRecursively:(CALayer *)layer depth:(int)depth summary:(NSMutableArray<NSString *> *)summary {
    if (!layer || depth > 25) return;
    NSString *clsName = NSStringFromClass(layer.class);
    BOOL interesting = ([layer isKindOfClass:[AVPlayerLayer class]] ||
                        [layer isKindOfClass:[AVSampleBufferDisplayLayer class]] ||
                        [layer isKindOfClass:[CAMetalLayer class]] ||
                        [layer isKindOfClass:[CAEAGLLayer class]] ||
                        [clsName containsString:@"Video"] ||
                        [clsName containsString:@"Player"] ||
                        [clsName containsString:@"MPV"] ||
                        [clsName containsString:@"Metal"] ||
                        [clsName containsString:@"GL"]);
    if (interesting && layer.bounds.size.width >= 50 && layer.bounds.size.height >= 50) {
        [summary addObject:[NSString stringWithFormat:@"%@(%.0fx%.0f,hidden=%d)",
                            clsName, layer.bounds.size.width, layer.bounds.size.height, (int)layer.hidden]];
    }
    if ([layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayerLayer *pl = (AVPlayerLayer *)layer;
        if (!L3DIsOwnKeepAwakeLayer(pl) && !L3DIsOwnKeepAwakeLayer(pl.player)) {
            [self.playerLayers addObject:pl];
            if (pl.player) {
                [self attachOutputIfNeededForPlayer:pl.player];
            }
        }
    } else if ([layer isKindOfClass:[CAEAGLLayer class]]) {
        if (layer.bounds.size.width >= 80 && layer.bounds.size.height >= 80) {
            [self registerEAGLLayer:(CAEAGLLayer *)layer];
        }
    } else if ([layer isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        if (@available(iOS 17.0, *)) {
            AVSampleBufferDisplayLayer *sbdl = (AVSampleBufferDisplayLayer *)layer;
            id renderer = sbdl.sampleBufferRenderer;
            if (renderer) {
                objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, [L3DWeakBox boxWithValue:sbdl], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    for (CALayer *sub in [layer.sublayers copy]) {
        [self scanSublayersRecursively:sub depth:depth + 1 summary:summary];
    }
}

- (void)scanAllWindowsForVideoLayers {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self scanAllWindowsForVideoLayers];
        });
        return;
    }
    NSMutableArray<NSString *> *summary = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [self scanSublayersRecursively:w.layer depth:0 summary:summary];
                }
            }
        }
    }
    NSString *joined = [summary componentsJoinedByString:@", "];
    static NSString *lastLoggedSummary = nil;
    if (![joined isEqualToString:lastLoggedSummary]) {
        lastLoggedSummary = [joined copy];
        L3DDiagLog(@"Window scan found render layers (%lu): %@",
                   (unsigned long)summary.count, joined);
    }
}

// 收集所有非我们自己的 CAMetalLayer（Flutter 的 FlutterMetalLayer、自绘 Metal 播放器都是这一类）
static void L3DCollectMetalLayers(CALayer *layer, int depth, NSMutableArray<CALayer *> *out) {
    if (!layer || depth > 24) return;
    if ([layer isKindOfClass:[CAMetalLayer class]] && !L3DIsOwnMetalLayer((CAMetalLayer *)layer)) {
        [out addObject:layer];
    }
    for (CALayer *sub in [layer.sublayers copy]) {
        L3DCollectMetalLayers(sub, depth + 1, out);
    }
}

// DirectPull 后端的叠加宿主：取屏幕上可见面积最大的 CAMetalLayer。
// Flutter / video_player 全程不创建 AVPlayerLayer，视频被合成进唯一的 FlutterMetalLayer，
// 所以只能把叠加层挂在它上面（此时它是整屏，几何与官方全屏画布一致）。
- (CALayer *)bestVisibleMetalOwnerLayer {
    if (![NSThread isMainThread]) return nil;
    NSMutableArray<CALayer *> *candidates = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden || w.alpha <= 0.01f) continue;
                L3DCollectMetalLayers(w.layer, 0, candidates);
            }
        }
    }
    CALayer *best = nil;
    CGFloat bestArea = 0.0;
    for (CALayer *lay in candidates) {
        CGFloat visArea = 0.0;
        if (!L3DComputeLayerOnScreenInfo(lay, NULL, &visArea, NULL)) continue;
        if (!best || visArea > bestArea) {
            best = lay;
            bestArea = visArea;
        }
    }
    return best;
}

// ============================================================================
// FlutterTexture 后端：Flutter 插件（video_player / media_kit / fvp 等）不创建
// AVPlayerLayer，而是把自己注册为 FlutterTexture，由引擎每帧调用
// -[<PluginTexture> copyPixelBuffer] 取画面，再合成进唯一的 FlutterMetalLayer。
// 因此对所有实现 FlutterTexture 协议的类动态打钩，即可拿到视频帧。
// ============================================================================
static std::atomic<double> gLastFlutterTexSubmit{0.0};
static std::atomic<int> gFlutterTexLogged{0};
static std::atomic<int> gFlutterTexScanCount{0};
static NSMutableDictionary<NSString *, NSValue *> *gFlutterTexOrigIMPs = nil;

static IMP L3DFlutterTexOrigIMP(Class cls) {
    if (!gFlutterTexOrigIMPs) return NULL;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        NSValue *v = gFlutterTexOrigIMPs[NSStringFromClass(c)];
        if (v) return (IMP)[v pointerValue];
    }
    return NULL;
}

static CVPixelBufferRef swizzled_flutterTextureCopyPixelBuffer(id self, SEL _cmd) {
    IMP orig = L3DFlutterTexOrigIMP(object_getClass(self));
    if (!orig) return NULL;
    CVPixelBufferRef pb = ((CVPixelBufferRef (*)(id, SEL))orig)(self, _cmd);
    if (!pb) return pb;
    if (![L3DEngine shared].isActive) return pb;

    // 只有 AI 2D→3D 模式才限 30Hz（与 Moonlight-VT 完全一致的策略）；
    // 左右/上下/VR180/VR360 等真 3D 格式必须全帧率输出，否则会被砍成 30fps。
    // 非 AI 模式仅用 3ms 门做同帧去重（不构成帧率上限，120Hz 也不受影响）。
    double now = CACurrentMediaTime();
    double minGap = ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) ? (1.0 / 33.0) : 0.003;
    double prev = gLastFlutterTexSubmit.load(std::memory_order_relaxed);
    if (now - prev < minGap) return pb;
    if (!gLastFlutterTexSubmit.compare_exchange_strong(prev, now, std::memory_order_relaxed)) return pb;

    CVPixelBufferRetain(pb);
    size_t pw = CVPixelBufferGetWidth(pb);
    size_t ph = CVPixelBufferGetHeight(pb);
    OSType pfmt = CVPixelBufferGetPixelFormatType(pb);
    dispatch_async(dispatch_get_main_queue(), ^{
        L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
        CALayer *owner = [mgr bestVisibleMetalOwnerLayer];
        if (!owner) {
            CVPixelBufferRelease(pb);
            return;
        }
        if (gFlutterTexLogged.exchange(1, std::memory_order_relaxed) == 0) {
            L3DDiagLog(@"FlutterTexture backend ACTIVE: %zux%zu fmt=%u owner=%s",
                       pw, ph, (unsigned)pfmt, class_getName([owner class]));
        }
        [mgr renderPixelBuffer:pb ontoOwnerLayer:owner backend:@"FlutterTex"];
        CVPixelBufferRelease(pb);
    });
    return pb;
}

- (void)installFlutterTextureHooksIfNeeded {
    // 插件类可能晚于 dylib 加载，所以允许在激活期间重扫若干次
    int scans = gFlutterTexScanCount.load(std::memory_order_relaxed);
    if (scans >= 20) return;
    gFlutterTexScanCount.store(scans + 1, std::memory_order_relaxed);

    Protocol *proto = NSProtocolFromString(@"FlutterTexture");
    if (!proto) {
        if (scans == 0) L3DDiagLog(@"FlutterTexture protocol not found");
        return;
    }
    if (!gFlutterTexOrigIMPs) gFlutterTexOrigIMPs = [NSMutableDictionary dictionary];

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return;
    count = objc_getClassList(classes, count);

    NSMutableArray<NSString *> *hooked = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        Class c = classes[i];
        if (!class_conformsToProtocol(c, proto)) continue;
        Method m = class_getInstanceMethod(c, @selector(copyPixelBuffer));
        if (!m) continue;
        IMP cur = method_getImplementation(m);
        if (cur == (IMP)swizzled_flutterTextureCopyPixelBuffer) continue;
        gFlutterTexOrigIMPs[NSStringFromClass(c)] = [NSValue valueWithPointer:(const void *)cur];
        method_setImplementation(m, (IMP)swizzled_flutterTextureCopyPixelBuffer);
        [hooked addObject:NSStringFromClass(c)];
    }
    free(classes);

    if (hooked.count > 0) {
        L3DDiagLog(@"FlutterTexture hooks installed (%lu): %@",
                   (unsigned long)hooked.count, [hooked componentsJoinedByString:@", "]);
    }
}

- (AVPlayerItemVideoOutput *)attachOutputIfNeededForPlayer:(AVPlayer *)player {
    AVPlayerItem *item = player.currentItem;
    if (!item) return nil;

    AVPlayerItemVideoOutput *existing = objc_getAssociatedObject(item, kL3DVideoOutputKey);
    if (existing) return existing;

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    AVPlayerItemVideoOutput *output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
    output.suppressesPlayerRendering = NO;
    [item addOutput:output];
    objc_setAssociatedObject(item, kL3DVideoOutputKey, output, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 自己的 output 由 displayLink 轮询处理，DirectPull 钩子必须跳过它，否则同一帧会被渲染两次
    objc_setAssociatedObject(output, kL3DOwnOutputKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return output;
}

- (CAMetalLayer *)overlayLayerForOwner:(CALayer *)ownerLayer createIfNeeded:(BOOL)create {
    if (!ownerLayer) return nil;
    if ([ownerLayer isKindOfClass:[CAMetalLayer class]] && L3DIsOwnMetalLayer((CAMetalLayer *)ownerLayer)) {
        return nil;
    }
    CAMetalLayer *overlay = objc_getAssociatedObject(ownerLayer, kL3DVideoOverlayKey);
    if (!overlay && create && self.device) {
        if (![ownerLayer isKindOfClass:[AVPlayerLayer class]] &&
            ![ownerLayer isKindOfClass:[AVSampleBufferDisplayLayer class]] &&
            ![ownerLayer isKindOfClass:[CAEAGLLayer class]] &&
            ![ownerLayer isKindOfClass:[CAMetalLayer class]]) {
            return nil;
        }
        overlay = [CAMetalLayer layer];
        overlay.device = self.device;
        // 必须是普通 BGRA8Unorm（作者基线）：S3dapi 交织着色器写出的值已经是最终显示值，
        // 若用 _sRGB 目标，硬件会再做一次 linear->sRGB 编码。由于交织图案只点亮约 72% 的子像素
        // （G 几乎每列都写、R/B 每 3 列写 1 列、28% 的列整列全黑），被点亮的子像素被整体抬亮
        // 而全黑列抬不动(0 仍是 0) => 图案反差被放大，透过膜看就是“绿色纱”。亮度由
        // L3DEngine.brightnessGain 在我们自己的环节里用中性增益补，绝不改色彩空间。
        overlay.pixelFormat = MTLPixelFormatBGRA8Unorm;
        overlay.framebufferOnly = NO;
        overlay.opaque = YES;
        overlay.allowsNextDrawableTimeout = YES;
        overlay.contentsScale = self.cachedNativeScale;
        overlay.magnificationFilter = kCAFilterNearest;
        overlay.minificationFilter = kCAFilterNearest;
        overlay.zPosition = 999.0;
        L3DMarkOwnMetalLayer(overlay);
        [ownerLayer addSublayer:overlay];
        objc_setAssociatedObject(ownerLayer, kL3DVideoOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.layerTableLock lock];
        [self.allOverlayOwners addObject:ownerLayer];
        [self.layerTableLock unlock];
    }
    return overlay;
}

- (L3DOverlayGeometryCache *)geometryCacheForOwner:(CALayer *)ownerLayer {
    L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
    if (!cache) {
        cache = [[L3DOverlayGeometryCache alloc] init];
        objc_setAssociatedObject(ownerLayer, kL3DGeometryCacheKey, cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return cache;
}

- (void)syncOverlayFrameForLayer:(CALayer *)ownerLayer createIfNeeded:(BOOL)create {
    if (!ownerLayer) return;
    if ([ownerLayer isKindOfClass:[CAMetalLayer class]] && L3DIsOwnMetalLayer((CAMetalLayer *)ownerLayer)) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:create];
        });
        return;
    }

    L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:ownerLayer];
    CGRect newBounds = ownerLayer.bounds;
    CGRect rectInWin = CGRectZero;
    CGFloat visArea = 0.0;
    CALayer *rootLayer = nil;
    BOOL onScreen = L3DComputeLayerOnScreenInfo(ownerLayer, &rectInWin, &visArea, &rootLayer);

    // For OpenGL layers, enforce single active primaryGLLayer so off-screen/secondary feed cells NEVER show overlays
    BOOL allowedGL = YES;
    if ([ownerLayer isKindOfClass:[CAEAGLLayer class]]) {
        [self.layerTableLock lock];
        CAEAGLLayer *primary = self.primaryGLLayer;
        if (!primary && onScreen) {
            self.primaryGLLayer = (CAEAGLLayer *)ownerLayer;
            primary = (CAEAGLLayer *)ownerLayer;
        }
        allowedGL = (primary == ownerLayer);
        [self.layerTableLock unlock];
    }

    BOOL visible = (onScreen && allowedGL);
    cache.ownerBounds = newBounds;
    cache.rectInWindow = rectInWin;
    cache.onScreenArea = visArea;
    cache.isOnScreen = onScreen;
    cache.isVisible = visible;
    cache.lastSyncTime = CACurrentMediaTime();

    if (!visible) {
        CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
        if (ov && !ov.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            ov.hidden = YES;
            [CATransaction commit];
        }
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:create];
    if (!overlay) return;

    CGRect targetFrame = ownerLayer.bounds;
    if ([ownerLayer isKindOfClass:[AVPlayerLayer class]]) {
        CGRect vr = ((AVPlayerLayer *)ownerLayer).videoRect;
        if (!CGRectIsEmpty(vr) && vr.size.width >= 20 && vr.size.height >= 20) {
            targetFrame = vr;
        }
    }

    CGFloat scale = self.cachedNativeScale;
    if (!rootLayer) {
        rootLayer = ownerLayer;
        while (rootLayer.superlayer) rootLayer = rootLayer.superlayer;
    }

    // 与官方 V3DMTKView 完全一致：叠加层画布 = 整屏，视口矩形 = 整屏。
    // 原理：S3dapi 的光栅模板按物理屏宽(drawWidth=displaywidth)生成每个子像素的左右眼权重，
    // 并把模板 A<0.1 的子像素整列写成 0（物理黑矩阵）。只有画布与整屏同尺寸、同相位时，
    // 被判黑的列才恰好等于真实黑矩阵（官方实测 ~5.6%）。若画布缩到视频矩形(2096 宽)，
    // 图案被横向错相 2556/2096=1.22 倍，被判黑的列会涨到 ~28%，整屏凭空少掉 1/4 的光。
    // 内容自身的黑边交给 SDK 的 outscaleType(标准=保持纵横比) 去 letterbox。
    CGRect rootBounds = rootLayer.bounds;
    CGFloat pxX = 0.0;
    CGFloat pxY = 0.0;
    CGFloat pxW = MAX(2.0, round(rootBounds.size.width * scale));
    CGFloat pxH = MAX(2.0, round(rootBounds.size.height * scale));
    CGRect snappedRootRect = CGRectMake(0, 0, pxW / scale, pxH / scale);
    CGRect snappedOverlayFrame = [rootLayer convertRect:snappedRootRect toLayer:ownerLayer];
    if (CGRectIsNull(snappedOverlayFrame) || CGRectIsInfinite(snappedOverlayFrame) ||
        !isfinite(snappedOverlayFrame.origin.x) || !isfinite(snappedOverlayFrame.origin.y) ||
        !isfinite(snappedOverlayFrame.size.width) || !isfinite(snappedOverlayFrame.size.height) ||
        snappedOverlayFrame.size.width < 2.0 || snappedOverlayFrame.size.height < 2.0) {
        // 退化情形：回到视频层自身矩形（1:1 物理像素吸附）
        CGRect rawRectInRoot = [ownerLayer convertRect:targetFrame toLayer:rootLayer];
        pxX = round(rawRectInRoot.origin.x * scale);
        pxY = round(rawRectInRoot.origin.y * scale);
        pxW = MAX(2.0, round(rawRectInRoot.size.width * scale));
        pxH = MAX(2.0, round(rawRectInRoot.size.height * scale));
        snappedRootRect = CGRectMake(pxX / scale, pxY / scale, pxW / scale, pxH / scale);
        snappedOverlayFrame = [rootLayer convertRect:snappedRootRect toLayer:ownerLayer];
        if (CGRectIsNull(snappedOverlayFrame) || CGRectIsInfinite(snappedOverlayFrame) ||
            snappedOverlayFrame.size.width < 2.0 || snappedOverlayFrame.size.height < 2.0) {
            snappedOverlayFrame = targetFrame;
        }
    }

    CGSize targetDrawableSize = CGSizeMake(pxW, pxH);

    // Only update CoreAnimation frame/hidden on main thread; serialize drawableSize updates
    // on renderQueue right before nextDrawable so resize/rotation NEVER races with Metal!
    BOOL frameDiff = (fabs(overlay.frame.origin.x - snappedOverlayFrame.origin.x) > 0.05 ||
                      fabs(overlay.frame.origin.y - snappedOverlayFrame.origin.y) > 0.05 ||
                      fabs(overlay.frame.size.width - snappedOverlayFrame.size.width) > 0.05 ||
                      fabs(overlay.frame.size.height - snappedOverlayFrame.size.height) > 0.05);
    BOOL needsLayerUpdate = (overlay.hidden || frameDiff || overlay.contentsScale != scale);
    if (needsLayerUpdate) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.hidden = NO;
        overlay.frame = snappedOverlayFrame;
        overlay.contentsScale = scale;
        [CATransaction commit];
    }

    cache.ownerBounds = ownerLayer.bounds;
    cache.rectInWindow = rectInWin;
    cache.targetDrawableSize = targetDrawableSize;
    cache.rectPx = CGRectMake(pxX, pxY, pxW, pxH);
    // 视口矩形 = 整屏（与官方 V3DMTKView 传 self.bounds 一致）：内容黑边由 SDK 自己 letterbox，
    // 这样 drawWidth 与 displaywidth 相同，光栅模板的相位、周期与物理子像素严格 1:1。
    cache.viewRectPx = cache.rectPx;
    L3DRefreshCachedScreenOrientation();
    cache.isLandscape = L3DCurrentScreenIsLandscape(rootLayer.bounds.size.width, rootLayer.bounds.size.height);
}

- (nullable id<MTLTexture>)reusableTextureForOwner:(CALayer *)owner width:(NSUInteger)w height:(NSUInteger)h format:(MTLPixelFormat)fmt {
    if (!owner || !self.device) return nil;
    // 3-slot ring buffer prevents CPU replaceRegion: from racing with S3dapi's async GPU texture read!
    L3DVideoTexRing *ring = objc_getAssociatedObject(owner, kL3DConvTextureKey);
    if (![ring isKindOfClass:[L3DVideoTexRing class]] ||
        ring.width != w ||
        ring.height != h ||
        ring.pixelFormat != fmt ||
        ring.textures.count < 3) {
        ring = [[L3DVideoTexRing alloc] init];
        ring.textures = [NSMutableArray arrayWithCapacity:3];
        ring.width = w;
        ring.height = h;
        ring.pixelFormat = fmt;
        ring.nextIndex = 0;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                        width:w
                                                                                       height:h
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeShared;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = [self.device newTextureWithDescriptor:desc];
            if (t) [ring.textures addObject:t];
        }
        objc_setAssociatedObject(owner, kL3DConvTextureKey, ring, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (ring.textures.count == 0) return nil;
    id<MTLTexture> tex = ring.textures[ring.nextIndex % ring.textures.count];
    ring.nextIndex = (ring.nextIndex + 1) % ring.textures.count;
    return tex;
}

// Runs OFF main thread on self.renderQueue so AI 2D->3D & Metal never freeze UI!
- (void)renderInputTextureOnRenderQueue:(id<MTLTexture>)inputTex
                                overlay:(CAMetalLayer *)overlay
                                 rectPx:(CGRect)rectPx
                            isLandscape:(BOOL)isLandscape
                             ownerLayer:(nullable CALayer *)ownerLayer
                                backend:(NSString *)backend {
    if (!inputTex || !overlay || overlay.hidden || !overlay.superlayer || ![L3DEngine shared].isActive) return;

    @autoreleasepool {
        // Serialize drawableSize updates strictly on renderQueue right before nextDrawable!
        // Exact 0.5px tolerance ensures 1:1 physical pixel mapping (never stretches lenticular mask!)
        CGSize targetSz = CGSizeMake(MAX(2.0, round(rectPx.size.width)), MAX(2.0, round(rectPx.size.height)));
        if (targetSz.width >= 2.0 && targetSz.height >= 2.0 &&
            (fabs(overlay.drawableSize.width - targetSz.width) >= 0.5 ||
             fabs(overlay.drawableSize.height - targetSz.height) >= 0.5)) {
            overlay.drawableSize = targetSz;
        }

        id<CAMetalDrawable> drawable = [overlay nextDrawable];
        if (!drawable || !drawable.texture) return;

        // Drop stale-sized drawable mid-resize so CoreAnimation NEVER stretches lenticular pixels!
        if (fabs((double)drawable.texture.width - targetSz.width) >= 1.0 ||
            fabs((double)drawable.texture.height - targetSz.height) >= 1.0) {
            return;
        }

        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = drawable.texture;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        BOOL ok = [[L3DEngine shared] renderTexture:inputTex
                                         toDrawable:drawable
                               renderPassDescriptor:rpd
                                         viewRectPx:rectPx
                                        isLandscape:isLandscape
                                     overrideSource:[L3DEngine shared].sourceFormat
                                       forCalibMode:NO
                                            backend:backend];
        if (ok && ownerLayer) {
            L3DOverlayGeometryCache *cache = objc_getAssociatedObject(ownerLayer, kL3DGeometryCacheKey);
            if (cache) {
                cache.lastRenderedTime = CACurrentMediaTime();
            }
        }
    }
}

- (void)renderPixelBufferOnRenderQueue:(CVPixelBufferRef)pixelBuffer
                               overlay:(CAMetalLayer *)overlay
                                rectPx:(CGRect)rectPx
                           isLandscape:(BOOL)isLandscape
                            ownerLayer:(CALayer *)ownerLayer
                               backend:(NSString *)backend {
    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 16 || h < 16 || ![L3DEngine shared].isActive) return;

    OSType pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    id<MTLTexture> inputTex = nil;
    CVMetalTextureRef cvTex = NULL;

    // Zero-copy Metal texture directly from IOSurface-backed BGRA CVPixelBuffer!
    if (pixFmt == kCVPixelFormatType_32BGRA && self.textureCache) {
        CVReturn st = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                self.textureCache,
                                                                pixelBuffer,
                                                                NULL,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                w, h, 0,
                                                                &cvTex);
        if (st == kCVReturnSuccess && cvTex) {
            inputTex = CVMetalTextureGetTexture(cvTex);
        }
    }

    // Fallback for NV12 / P010 HDR / non-Metal-compatible buffers via CoreImage on GPU
    if (!inputTex && self.ciContext && self.convQueue) {
        id<MTLTexture> dstTex = [self reusableTextureForOwner:ownerLayer width:w height:h format:MTLPixelFormatBGRA8Unorm];
        if (dstTex) {
            CIImage *ci = [CIImage imageWithCVPixelBuffer:pixelBuffer];
            CGAffineTransform flip = CGAffineTransformMakeScale(1.0, -1.0);
            flip = CGAffineTransformTranslate(flip, 0.0, -(CGFloat)h);
            ci = [ci imageByApplyingTransform:flip];

            id<MTLCommandBuffer> cb = [self.convQueue commandBuffer];
            [self.ciContext render:ci
                      toMTLTexture:dstTex
                     commandBuffer:cb
                            bounds:CGRectMake(0, 0, (CGFloat)w, (CGFloat)h)
                        colorSpace:self.srgbSpace];
            [cb commit];
            [cb waitUntilCompleted];
            inputTex = dstTex;
        }
    }

    if (inputTex) {
        [self renderInputTextureOnRenderQueue:inputTex
                                      overlay:overlay
                                       rectPx:rectPx
                                  isLandscape:isLandscape
                                   ownerLayer:ownerLayer
                                      backend:backend];
    }

    if (cvTex) {
        CFRelease(cvTex);
        // Critical thermal/memory fix: flush CVMetalTextureCache every frame to release IOSurface refs
        if (self.textureCache) {
            CVMetalTextureCacheFlush(self.textureCache, 0);
        }
    }
}

- (void)submitGLTexture:(id<MTLTexture>)tex ontoOwnerLayer:(CALayer *)ownerLayer {
    if (!tex || !ownerLayer || ![L3DEngine shared].isActive) {
        gGLInFlight.store(false);
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:ownerLayer];
    CFTimeInterval now = CACurrentMediaTime();
    BOOL dimChanged = (cache.lastInputWidth != tex.width || cache.lastInputHeight != tex.height);
    cache.lastInputWidth = tex.width;
    cache.lastInputHeight = tex.height;

    if (!overlay || overlay.hidden || !cache.isVisible || !cache.isOnScreen || dimChanged || (now - cache.lastSyncTime) > 0.50) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
            CAMetalLayer *ov = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
            L3DOverlayGeometryCache *c = [self geometryCacheForOwner:ownerLayer];
            if (!ov || ov.hidden || !c.isVisible || !c.isOnScreen || ![L3DEngine shared].isActive) {
                gGLInFlight.store(false);
                return;
            }
            CGRect rPx = c.rectPx;
            BOOL isLand = c.isLandscape;
            dispatch_async(self.renderQueue, ^{
                [self renderInputTextureOnRenderQueue:tex overlay:ov rectPx:rPx isLandscape:isLand ownerLayer:ownerLayer backend:@"OpenGL"];
                gGLInFlight.store(false);
            });
        });
        return;
    }

    CGRect rPx = cache.rectPx;
    BOOL isLand = cache.isLandscape;
    dispatch_async(self.renderQueue, ^{
        [self renderInputTextureOnRenderQueue:tex overlay:overlay rectPx:rPx isLandscape:isLand ownerLayer:ownerLayer backend:@"OpenGL"];
        gGLInFlight.store(false);
    });
}

- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer ontoOwnerLayer:(CALayer *)ownerLayer backend:(NSString *)backend {
    if (!pixelBuffer || !ownerLayer || !self.device || ![L3DEngine shared].isActive) return;

    if ([NSThread isMainThread]) {
        [self syncOverlayFrameForLayer:ownerLayer createIfNeeded:YES];
    } else {
        CVPixelBufferRetain(pixelBuffer);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self renderPixelBuffer:pixelBuffer ontoOwnerLayer:ownerLayer backend:backend];
            CVPixelBufferRelease(pixelBuffer);
        });
        return;
    }

    CAMetalLayer *overlay = [self overlayLayerForOwner:ownerLayer createIfNeeded:NO];
    L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:ownerLayer];
    if (!overlay || !cache.isVisible) return;

    CGRect rectPx = cache.rectPx;
    BOOL isLandscape = cache.isLandscape;

    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(self.renderQueue, ^{
        @autoreleasepool {
            [self renderPixelBufferOnRenderQueue:pixelBuffer
                                         overlay:overlay
                                          rectPx:rectPx
                                     isLandscape:isLandscape
                                      ownerLayer:ownerLayer
                                         backend:backend];
            CVPixelBufferRelease(pixelBuffer);
        }
    });
}

- (void)hideAllOverlaysNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideAllOverlaysNow];
        });
        return;
    }
    NSArray<CALayer *> *owners = nil;
    NSArray<CAEAGLLayer *> *glLayers = nil;
    [self.layerTableLock lock];
    owners = self.allOverlayOwners.allObjects;
    glLayers = self.trackedEAGLLayers.allObjects;
    [self.layerTableLock unlock];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *owner in owners) {
        CAMetalLayer *overlay = [self overlayLayerForOwner:owner createIfNeeded:NO];
        overlay.hidden = YES;
    }
    for (CAEAGLLayer *gl in glLayers) {
        CAMetalLayer *overlay = [self overlayLayerForOwner:gl createIfNeeded:NO];
        overlay.hidden = YES;
    }
    [CATransaction commit];
}

- (void)maintainActiveOverlays {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self maintainActiveOverlays];
        });
        return;
    }
    if (![L3DEngine shared].isActive) {
        [self.overlayMaintenanceTimer invalidate];
        self.overlayMaintenanceTimer = nil;
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    L3DRefreshCachedScreenOrientation();
    [self installFlutterTextureHooksIfNeeded];

    NSArray<CAEAGLLayer *> *glSnapshot = nil;
    NSArray<CALayer *> *ownersSnapshot = nil;
    [self.layerTableLock lock];
    glSnapshot = self.trackedEAGLLayers.allObjects;
    ownersSnapshot = self.allOverlayOwners.allObjects;
    [self.layerTableLock unlock];

    // 1. Elect the single largest actively-presenting on-screen CAEAGLLayer
    // (beats paused background players underneath modal fullscreen VCs AND ignores off-screen preloaded feed cells!)
    auto pickBestGL = ^CAEAGLLayer *(NSArray<CAEAGLLayer *> *layers, CGFloat *outArea) {
        CAEAGLLayer *best = nil;
        BOOL bestActive = NO;
        CGFloat bestA = 0.0;
        for (CAEAGLLayer *lay in layers) {
            CGFloat visArea = 0.0;
            if (!L3DComputeLayerOnScreenInfo(lay, NULL, &visArea, NULL)) continue;
            L3DOverlayGeometryCache *c = objc_getAssociatedObject(lay, kL3DGeometryCacheKey);
            BOOL recActive = (c && c.lastPresentTime > 0.0 && (now - c.lastPresentTime) <= 1.0);
            if (!best ||
                (recActive && !bestActive) ||
                (recActive == bestActive && visArea > bestA)) {
                best = lay;
                bestActive = recActive;
                bestA = visArea;
            }
        }
        if (outArea) *outArea = bestA;
        return best;
    };

    CGFloat bestArea = 0.0;
    CAEAGLLayer *bestGL = pickBestGL(glSnapshot, &bestArea);

    // If no on-screen CAEAGLLayer is tracked yet, periodically re-scan windows (catches new SwiftUI/feed cells!)
    if (!bestGL && (now - self.lastMaintScanTime) >= 1.2) {
        self.lastMaintScanTime = now;
        [self scanAllWindowsForVideoLayers];
        [self.layerTableLock lock];
        glSnapshot = self.trackedEAGLLayers.allObjects;
        ownersSnapshot = self.allOverlayOwners.allObjects;
        [self.layerTableLock unlock];
        bestGL = pickBestGL(glSnapshot, &bestArea);
    }

    [self.layerTableLock lock];
    CAEAGLLayer *prevPrimary = self.primaryGLLayer;
    self.primaryGLLayer = bestGL;
    [self.layerTableLock unlock];

    if (bestGL && bestGL != prevPrimary) {
        [[L3DDepthEngine shared] resetTemporalHistory];
        L3DDiagLog(@"Primary CAEAGLLayer switched -> %p (%.0fx%.0f, visArea=%.0f)",
                   bestGL, bestGL.bounds.size.width, bestGL.bounds.size.height, bestArea);
    }

    // 2. Hide all off-screen, non-primary, or stale overlays so a frozen Metal drawable can NEVER cover live video!
    for (CALayer *owner in ownersSnapshot) {
        CAMetalLayer *ov = [self overlayLayerForOwner:owner createIfNeeded:NO];
        if (!ov) continue;
        L3DOverlayGeometryCache *cache = [self geometryCacheForOwner:owner];
        CGRect rInWin = CGRectZero;
        CGFloat visArea = 0.0;
        CALayer *rootLay = nil;
        BOOL onScreen = L3DComputeLayerOnScreenInfo(owner, &rInWin, &visArea, &rootLay);
        cache.isOnScreen = onScreen;
        cache.onScreenArea = visArea;

        BOOL shouldHide = !onScreen;
        if (!shouldHide && [owner isKindOfClass:[CAEAGLLayer class]]) {
            if (owner != bestGL) {
                shouldHide = YES;
            } else if (!ov.hidden && cache.lastRenderedTime > 0.0 && (now - cache.lastRenderedTime) > 0.90) {
                // Stale-overlay watchdog: if this GL layer stopped presenting frames (cell recycled/paused/rotated),
                // hide the Metal overlay immediately so the screen NEVER freezes on an old 3D frame!
                shouldHide = YES;
            }
        } else if (!shouldHide && [owner isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
            if (!ov.hidden && cache.lastRenderedTime > 0.0 && (now - cache.lastRenderedTime) > 1.50) {
                shouldHide = YES;
            }
        } else if (!shouldHide && [owner isKindOfClass:[CAMetalLayer class]]) {
            // DirectPull（Flutter）宿主：一旦停止出帧（暂停/切页），必须立刻隐藏，
            // 否则这张整屏叠加层会把宿主 UI 冻在最后一帧 3D 画面上。
            if (!ov.hidden && cache.lastRenderedTime > 0.0 && (now - cache.lastRenderedTime) > 1.20) {
                shouldHide = YES;
            }
        }

        if (shouldHide) {
            cache.isVisible = NO;
            if (!ov.hidden) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                ov.hidden = YES;
                [CATransaction commit];
            }
            continue;
        }

        // 3. Re-sync geometry immediately if the active on-screen layer moved or resized by even 1 physical pixel!
        if (!ov.hidden && rootLay) {
            BOOL curLand = L3DCurrentScreenIsLandscape(rootLay.bounds.size.width, rootLay.bounds.size.height);
            BOOL geomChanged = (fabs(rInWin.origin.x - cache.rectInWindow.origin.x) > 0.10 ||
                                fabs(rInWin.origin.y - cache.rectInWindow.origin.y) > 0.10 ||
                                fabs(owner.bounds.size.width - cache.ownerBounds.size.width) > 0.10 ||
                                fabs(owner.bounds.size.height - cache.ownerBounds.size.height) > 0.10 ||
                                fabs(ov.bounds.size.width - owner.bounds.size.width) > 0.40 ||
                                fabs(ov.bounds.size.height - owner.bounds.size.height) > 0.40 ||
                                cache.isLandscape != curLand);
            if (geomChanged) {
                [self syncOverlayFrameForLayer:owner createIfNeeded:NO];
            }
        }
    }
}

- (void)refreshActiveState {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL active = [L3DEngine shared].isActive;
        if (active) {
            [self scanAllWindowsForVideoLayers];
            [self maintainActiveOverlays];
            if (!self.overlayMaintenanceTimer) {
                self.overlayMaintenanceTimer = [NSTimer timerWithTimeInterval:0.25
                                                                       target:self
                                                                     selector:@selector(maintainActiveOverlays)
                                                                     userInfo:nil
                                                                      repeats:YES];
                [[NSRunLoop mainRunLoop] addTimer:self.overlayMaintenanceTimer forMode:NSRunLoopCommonModes];
            }
            // Trigger one-shot IDR refresh if Moonlight is already streaming so 3D locks in ~15ms!
            L3DRequestOneShotIDRIfNeeded();
            // Thermal optimization: only run CADisplayLink when AVPlayerLayer(s) actually exist!
            if (self.playerLayers.count > 0) {
                if (!self.displayLink) {
                    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
                    if (@available(iOS 15.0, *)) {
                        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 60, 30);
                    }
                    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                }
                self.displayLink.paused = NO;
            } else {
                self.displayLink.paused = YES;
            }
        } else {
            [self.overlayMaintenanceTimer invalidate];
            self.overlayMaintenanceTimer = nil;
            [self.layerTableLock lock];
            self.primaryGLLayer = nil;
            [self.layerTableLock unlock];
            self.displayLink.paused = YES;
            dispatch_async(self.vtDecodeQueue, ^{
                [self teardownVTSessionLocked];
            });
            [self hideAllOverlaysNow];
        }
    });
}

- (void)onDisplayLink:(CADisplayLink *)link {
    if (![L3DEngine shared].isActive) return;

    CFTimeInterval nextVSync = link.timestamp + link.duration;
    for (AVPlayerLayer *pl in self.playerLayers.allObjects) {
        if (!L3DComputeLayerOnScreenInfo(pl, NULL, NULL, NULL)) {
            CAMetalLayer *ov = [self overlayLayerForOwner:pl createIfNeeded:NO];
            if (ov && !ov.hidden) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                ov.hidden = YES;
                [CATransaction commit];
            }
            continue;
        }
        AVPlayer *player = pl.player;
        if (!player || !player.currentItem) continue;
        [[L3DEngine shared] noteSynthesizableSurfaceActivity];

        AVPlayerItemVideoOutput *output = [self attachOutputIfNeededForPlayer:player];
        if (!output) continue;

        CMTime itemTime = [output itemTimeForHostTime:nextVSync];
        if (![output hasNewPixelBufferForItemTime:itemTime]) continue;

        if ([objc_getAssociatedObject(pl, kL3DBusyFlagKey) boolValue]) continue;
        objc_setAssociatedObject(pl, kL3DBusyFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CVPixelBufferRef pixelBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (!pixelBuffer) {
            objc_setAssociatedObject(pl, kL3DBusyFlagKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            continue;
        }
        [self renderPixelBuffer:pixelBuffer ontoOwnerLayer:pl backend:@"AVPlayer"];
        CVPixelBufferRelease(pixelBuffer);
        dispatch_async(self.renderQueue, ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                objc_setAssociatedObject(pl, kL3DBusyFlagKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            });
        });
    }
}

@end

// MARK: - Unified CALayer layoutSublayers Hook (SAFE: never double-swizzles CALayer!)

static IMP orig_caLayerLayoutSublayers = NULL;
static void swizzled_caLayerLayoutSublayers(CALayer *self, SEL _cmd) {
    ((void (*)(id, SEL))orig_caLayerLayoutSublayers)(self, _cmd);
    if ([self isKindOfClass:[CAEAGLLayer class]]) {
        if (self.bounds.size.width >= 80 && self.bounds.size.height >= 80) {
            [[L3DVideoHookManager shared] registerEAGLLayer:(CAEAGLLayer *)self];
        }
        if ([L3DEngine shared].isActive) {
            [[L3DVideoHookManager shared] maintainActiveOverlays];
            [[L3DVideoHookManager shared] syncOverlayFrameForLayer:self createIfNeeded:NO];
        }
    } else if ([self isKindOfClass:[AVPlayerLayer class]] ||
               [self isKindOfClass:[AVSampleBufferDisplayLayer class]]) {
        if (!L3DIsOwnKeepAwakeLayer(self) && [L3DEngine shared].isActive) {
            [[L3DVideoHookManager shared] maintainActiveOverlays];
            [[L3DVideoHookManager shared] syncOverlayFrameForLayer:self createIfNeeded:NO];
        }
    }
}

// MARK: - 1. AVPlayerLayer & AVPlayer Hooks

static IMP orig_setPlayer = NULL;
static void swizzled_setPlayer(AVPlayerLayer *self, SEL _cmd, AVPlayer *player) {
    ((void (*)(id, SEL, AVPlayer *))orig_setPlayer)(self, _cmd, player);
    if (player && !L3DIsOwnKeepAwakeLayer(self) && !L3DIsOwnKeepAwakeLayer(player)) {
        [[L3DVideoHookManager shared] registerPlayerLayer:self];
    }
}

static IMP orig_replaceCurrentItem = NULL;
static void swizzled_replaceCurrentItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    ((void (*)(id, SEL, AVPlayerItem *))orig_replaceCurrentItem)(self, _cmd, item);
    if (item && !L3DIsOwnKeepAwakeLayer(self) && [L3DEngine shared].isActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[L3DVideoHookManager shared] attachOutputIfNeededForPlayer:self];
        });
    }
}

// MARK: - 2. DirectPull Hook: AVPlayerItemVideoOutput（Flutter video_player / 自绘播放器）
// 这类播放器全程不创建 AVPlayerLayer，而是每帧调用 copyPixelBufferForItemTime: 取画面，
// 再由 FlutterTexture 合成进唯一的 CAMetalLayer（日志里就是 FlutterMetalLayer）。
// 截住这一次取帧，即可拿到与显示同步的画面，并把叠加层挂到那个 Metal 层上。
static IMP orig_videoOutputCopyPixelBuffer = NULL;
static std::atomic<double> gLastDirectPullSubmit{0.0};
static std::atomic<int> gDirectPullLogged{0};

static CVPixelBufferRef swizzled_copyPixelBuffer(AVPlayerItemVideoOutput *self, SEL _cmd,
                                                 CMTime itemTime, CMTime *outItemTimeForDisplay) {
    CVPixelBufferRef pb =
        ((CVPixelBufferRef (*)(id, SEL, CMTime, CMTime *))orig_videoOutputCopyPixelBuffer)
            (self, _cmd, itemTime, outItemTimeForDisplay);
    if (!pb) return pb;
    if (![L3DEngine shared].isActive) return pb;
    // 我们自己创建的 output 由 displayLink 轮询处理，避免同一帧被渲染两次
    if ([objc_getAssociatedObject(self, kL3DOwnOutputKey) boolValue]) return pb;

    // 同 FlutterTexture：只有 AI 模式限 30Hz，其余真 3D 格式仅 3ms 同帧去重
    double now = CACurrentMediaTime();
    double minGap = ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) ? (1.0 / 33.0) : 0.003;
    double prev = gLastDirectPullSubmit.load(std::memory_order_relaxed);
    if (now - prev < minGap) return pb;
    if (!gLastDirectPullSubmit.compare_exchange_strong(prev, now, std::memory_order_relaxed)) return pb;

    CVPixelBufferRetain(pb);
    size_t pw = CVPixelBufferGetWidth(pb);
    size_t ph = CVPixelBufferGetHeight(pb);
    dispatch_async(dispatch_get_main_queue(), ^{
        L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
        CALayer *owner = [mgr bestVisibleMetalOwnerLayer];
        if (!owner) {
            CVPixelBufferRelease(pb);
            return;
        }
        if (gDirectPullLogged.exchange(1, std::memory_order_relaxed) == 0) {
            L3DDiagLog(@"DirectPull backend ACTIVE: %zux%zu owner=%s", pw, ph, class_getName([owner class]));
        }
        [mgr renderPixelBuffer:pb ontoOwnerLayer:owner backend:@"DirectPull"];
        CVPixelBufferRelease(pb);
    });
    return pb;
}

// MARK: - 3. AVSampleBufferDisplayLayer Hook (Moonlight H.264/HEVC/AV1 + KSPlayer + VideoToolbox!)

static IMP orig_sbdlStatus = NULL;
static AVQueuedSampleBufferRenderingStatus swizzled_sbdlStatus(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    if ([L3DEngine shared].isActive && gRequestMoonlightIDR.exchange(false, std::memory_order_acq_rel)) {
        L3DDiagLog(@"One-shot Moonlight IDR request triggered via AVSampleBufferDisplayLayer.status");
        return AVQueuedSampleBufferRenderingStatusFailed;
    }
    return ((AVQueuedSampleBufferRenderingStatus (*)(id, SEL))orig_sbdlStatus)(self, _cmd);
}

static void L3DHandleSampleBufferForLayer(CMSampleBufferRef sampleBuffer, AVSampleBufferDisplayLayer *ownerLayer, NSString *backend) {
    if (!sampleBuffer || !ownerLayer || ![L3DEngine shared].isActive) return;

    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (imgBuf && CFGetTypeID(imgBuf) == CVPixelBufferGetTypeID()) {
        // Path A: Already-decoded CVPixelBuffer (KSPlayer / local VideoToolbox)
        if ([objc_getAssociatedObject(ownerLayer, kL3DBusyFlagKey) boolValue]) return;
        objc_setAssociatedObject(ownerLayer, kL3DBusyFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CVPixelBufferRef pb = (CVPixelBufferRef)imgBuf;
        CVPixelBufferRetain(pb);
        dispatch_async(dispatch_get_main_queue(), ^{
            [[L3DVideoHookManager shared] renderPixelBuffer:pb ontoOwnerLayer:ownerLayer backend:backend];
            CVPixelBufferRelease(pb);
            dispatch_async([L3DVideoHookManager shared].renderQueue, ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    objc_setAssociatedObject(ownerLayer, kL3DBusyFlagKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                });
            });
        });
    } else {
        // Path B: Compressed H.264 / HEVC / AV1 CMSampleBufferRef (Moonlight!)
        [[L3DVideoHookManager shared] enqueueCompressedSampleBuffer:sampleBuffer
                                                     ontoOwnerLayer:ownerLayer
                                                            backend:backend];
    }
}

static __thread BOOL tlsInSBDLEnqueue = NO;

static IMP orig_enqueueSampleBuffer = NULL;
static void swizzled_enqueueSampleBuffer(AVSampleBufferDisplayLayer *self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    tlsInSBDLEnqueue = YES;
    ((void (*)(id, SEL, CMSampleBufferRef))orig_enqueueSampleBuffer)(self, _cmd, sampleBuffer);
    tlsInSBDLEnqueue = NO;
    [[L3DEngine shared] noteSynthesizableSurfaceActivity];
    L3DHandleSampleBufferForLayer(sampleBuffer, self, @"SampleBuffer");
}

// MARK: - 2b. AVSampleBufferVideoRenderer Hook (iOS 17+ VideoToolbox)

static IMP orig_sampleBufferRenderer = NULL;
static id swizzled_sampleBufferRenderer(AVSampleBufferDisplayLayer *self, SEL _cmd) {
    id renderer = ((id (*)(id, SEL))orig_sampleBufferRenderer)(self, _cmd);
    if (renderer) {
        objc_setAssociatedObject(renderer, kL3DRendererOwnerLayerKey, [L3DWeakBox boxWithValue:self], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return renderer;
}

static IMP orig_rendererEnqueueSampleBuffer = NULL;
static void swizzled_rendererEnqueueSampleBuffer(id self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    ((void (*)(id, SEL, CMSampleBufferRef))orig_rendererEnqueueSampleBuffer)(self, _cmd, sampleBuffer);
    if (tlsInSBDLEnqueue) return; // Prevent double-decoding when AVSampleBufferDisplayLayer forwards to renderer!
    if (!sampleBuffer) return;
    [[L3DEngine shared] noteSynthesizableSurfaceActivity];
    if (![L3DEngine shared].isActive) return;

    L3DWeakBox *box = objc_getAssociatedObject(self, kL3DRendererOwnerLayerKey);
    AVSampleBufferDisplayLayer *ownerLayer = [box isKindOfClass:[L3DWeakBox class]] ? (AVSampleBufferDisplayLayer *)box.value : nil;
    if (!ownerLayer) {
        [[L3DVideoHookManager shared] scanAllWindowsForVideoLayers];
        return;
    }
    L3DHandleSampleBufferForLayer(sampleBuffer, ownerLayer, @"SampleBufferRenderer");
}

// MARK: - 3. OpenGL ES (CAEAGLLayer / EAGLContext) Hook

static IMP orig_renderbufferStorage = NULL;
static BOOL swizzled_renderbufferStorage(EAGLContext *self, SEL _cmd, NSUInteger target, id<EAGLDrawable> drawable) {
    BOOL ok = ((BOOL (*)(id, SEL, NSUInteger, id<EAGLDrawable>))orig_renderbufferStorage)(self, _cmd, target, drawable);
    if (ok && [(id)drawable isKindOfClass:[CAEAGLLayer class]]) {
        CAEAGLLayer *glLayer = (CAEAGLLayer *)drawable;
        objc_setAssociatedObject(self, kL3DEAGLLayerKey, [L3DWeakBox boxWithValue:glLayer], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[L3DVideoHookManager shared] registerEAGLLayer:glLayer];
    }
    return ok;
}

static void L3DCaptureCurrentRenderbuffer(EAGLContext *ctx) {
    if (![L3DEngine shared].isActive) return;

    double now = CACurrentMediaTime();
    double prev = gLastGLCaptureTime.load(std::memory_order_relaxed);
    // 只有 AI 2D→3D 需要锁 30Hz（1/33s 避免 60Hz VSync 拍频掉到 20fps）；
    // 左右/上下/VR180/VR360 等真 3D 格式必须全帧率输出，不能限流。
    if ([L3DEngine shared].sourceFormat == L3DSourceFormat2D && (now - prev) < (1.0 / 33.0)) return;

    if (gGLInFlight.load(std::memory_order_acquire) &&
        (now - gGLInFlightStart.load(std::memory_order_relaxed)) > 0.5) {
        gGLInFlight.store(false, std::memory_order_release);
    }

    bool expected = false;
    if (!gGLInFlight.compare_exchange_strong(expected, true)) return;
    gGLInFlightStart.store(now, std::memory_order_relaxed);

    GLint w = 0, h = 0, rbId = 0;
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &rbId);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);

    if (rbId == 0 || w < 120 || h < 120 || w > 4096 || h > 4096) {
        gGLInFlight.store(false);
        return;
    }

    [[L3DEngine shared] noteSynthesizableSurfaceActivity];

    L3DWeakBox *prefBox = objc_getAssociatedObject(ctx, kL3DEAGLLayerKey);
    CAEAGLLayer *preferred = [prefBox isKindOfClass:[L3DWeakBox class]] ? (CAEAGLLayer *)prefBox.value : nil;
    CAEAGLLayer *glLayer = [[L3DVideoHookManager shared] bestVisibleEAGLLayerMatchingWidth:w height:h preferred:preferred];
    if (!glLayer) {
        gGLInFlight.store(false);
        return;
    }

    gLastGLCaptureTime.store(now, std::memory_order_relaxed);

    BOOL isES3 = (ctx.API >= kEAGLRenderingAPIOpenGLES3);
    GLint prevDrawFBO = 0, prevReadFBO = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevDrawFBO);
    if (isES3) {
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prevReadFBO);
    } else {
        prevReadFBO = prevDrawFBO;
    }
    GLboolean prevScissor = glIsEnabled(GL_SCISSOR_TEST);
    GLboolean prevColorMask[4] = {GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE};
    glGetBooleanv(GL_COLOR_WRITEMASK, prevColorMask);
    GLint prevPackAlign = 4;
    glGetIntegerv(GL_PACK_ALIGNMENT, &prevPackAlign);
    GLint prevPackRowLen = 0, prevPackSkipPixels = 0, prevPackSkipRows = 0, prevPackBuf = 0, prevReadBuf = GL_COLOR_ATTACHMENT0;
    if (isES3) {
        glGetIntegerv(GL_PACK_ROW_LENGTH, &prevPackRowLen);
        glGetIntegerv(GL_PACK_SKIP_PIXELS, &prevPackSkipPixels);
        glGetIntegerv(GL_PACK_SKIP_ROWS, &prevPackSkipRows);
        glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &prevPackBuf);
        glGetIntegerv(GL_READ_BUFFER, &prevReadBuf);
    }

    // CRITICAL iOS EAGL ANTI-FREEZE FIX (e.g. lilite vertical short-video feed):
    // Leaving a CAEAGLLayer-backed renderbuffer attached to a secondary FBO pins its CoreAnimation
    // drawable storage and permanently freezes the host player on Video #1 even after 3D is turned OFF!
    // 1) Prefer reading directly from prevDrawFBO if rbId is ALREADY its GL_COLOR_ATTACHMENT0.
    // 2) Otherwise temporarily attach rbId to readFBO and ALWAYS detach (0) before restoring state!
    GLuint srcReadFBO = 0;
    GLuint tempReadFBO = 0;
    BOOL attachedToTempReadFBO = NO;

    if (prevDrawFBO != 0) {
        GLint attType = GL_NONE, attName = 0;
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attType);
        if (attType == GL_RENDERBUFFER) {
            glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                                  GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &attName);
            if (attName == rbId) {
                srcReadFBO = (GLuint)prevDrawFBO;
            }
        }
    }

    if (srcReadFBO == 0) {
        NSNumber *fboNum = objc_getAssociatedObject(ctx, kL3DReadFBOKey);
        tempReadFBO = fboNum ? (GLuint)fboNum.unsignedIntValue : 0;
        if (tempReadFBO == 0) {
            glGenFramebuffers(1, &tempReadFBO);
            objc_setAssociatedObject(ctx, kL3DReadFBOKey, @(tempReadFBO), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        glBindFramebuffer(GL_FRAMEBUFFER, tempReadFBO);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, (GLuint)rbId);
        attachedToTempReadFBO = YES;
        srcReadFBO = tempReadFBO;
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER, srcReadFBO);
    }

    id<MTLTexture> uploadTex = nil;
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        GLint maxCapDim = ([L3DEngine shared].sourceFormat == L3DSourceFormat2D) ? 960 : 1280;
        GLint capW = w;
        GLint capH = h;
        if (w > maxCapDim || h > maxCapDim) {
            double sc = (double)maxCapDim / (double)MAX(w, h);
            capW = MAX(64, ((GLint)round(w * sc)) & ~1);
            capH = MAX(64, ((GLint)round(h * sc)) & ~1);
        }

        // FAST PATH (ES3): Zero-Copy GPU glBlitFramebuffer -> IOSurface CVPixelBuffer -> Metal MTLTexture!
        // Eliminates synchronous glReadPixels GPU flush + 3x CPU buffer copies + CPU Y-flip/RGBA->BGRA loop!
        if (isES3) {
            id<MTLDevice> mtlDev = [L3DVideoHookManager shared].device;
            L3DGLInteropRing *ring = objc_getAssociatedObject(ctx, kL3DGLInteropRingKey);
            if (!ring && mtlDev) {
                ring = [[L3DGLInteropRing alloc] init];
                ring.slots = [NSMutableArray arrayWithCapacity:3];
                CVOpenGLESTextureCacheRef gCache = NULL;
                CVMetalTextureCacheRef mCache = NULL;
                CVReturn gr = CVOpenGLESTextureCacheCreate(kCFAllocatorDefault, NULL, ctx, NULL, &gCache);
                CVReturn mr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, mtlDev, NULL, &mCache);
                if (gr == kCVReturnSuccess && mr == kCVReturnSuccess && gCache && mCache) {
                    ring.glCache = gCache;
                    ring.mtlCache = mCache;
                } else {
                    if (gCache) CFRelease(gCache);
                    if (mCache) CFRelease(mCache);
                    ring.disabled = YES;
                }
                objc_setAssociatedObject(ctx, kL3DGLInteropRingKey, ring, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }

            if (ring && !ring.disabled && ring.glCache && ring.mtlCache) {
                if (ring.width != capW || ring.height != capH || ring.slots.count < 3) {
                    [ring deleteFBOsOnCurrentContext];
                    ring.width = capW;
                    ring.height = capH;
                    ring.nextIndex = 0;

                    GLint prevTex2D = 0;
                    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex2D);
                    NSDictionary *pbAttrs = @{
                        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
                        (id)kCVPixelBufferOpenGLESCompatibilityKey: @YES,
                        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                    };
                    BOOL allOK = YES;
                    for (int i = 0; i < 3; i++) {
                        CVPixelBufferRef pb = NULL;
                        CVOpenGLESTextureRef gTex = NULL;
                        CVMetalTextureRef mTex = NULL;
                        if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)capW, (size_t)capH,
                                                kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)pbAttrs, &pb) != kCVReturnSuccess || !pb) {
                            allOK = NO; break;
                        }
                        if (CVOpenGLESTextureCacheCreateTextureFromImage(kCFAllocatorDefault, ring.glCache, pb, NULL,
                                                                         GL_TEXTURE_2D, GL_RGBA, capW, capH,
                                                                         GL_BGRA_EXT, GL_UNSIGNED_BYTE, 0, &gTex) != kCVReturnSuccess || !gTex) {
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        if (CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, ring.mtlCache, pb, NULL,
                                                                      MTLPixelFormatBGRA8Unorm, (size_t)capW, (size_t)capH, 0, &mTex) != kCVReturnSuccess || !mTex) {
                            CFRelease(gTex);
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        GLuint texName = CVOpenGLESTextureGetName(gTex);
                        glBindTexture(GL_TEXTURE_2D, texName);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

                        GLuint fbo = 0;
                        glGenFramebuffers(1, &fbo);
                        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
                        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texName, 0);
                        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
                            glDeleteFramebuffers(1, &fbo);
                            CFRelease(mTex);
                            CFRelease(gTex);
                            CVPixelBufferRelease(pb);
                            allOK = NO; break;
                        }
                        L3DGLInteropSlot *slot = [[L3DGLInteropSlot alloc] init];
                        slot.pixelBuffer = pb;
                        slot.glTexRef = gTex;
                        slot.mtlTexRef = mTex;
                        slot.metalTexture = CVMetalTextureGetTexture(mTex);
                        slot.fbo = fbo;
                        slot.glTexName = texName;
                        [ring.slots addObject:slot];
                    }
                    glBindTexture(GL_TEXTURE_2D, (GLuint)prevTex2D);
                    if (!allOK) {
                        [ring deleteFBOsOnCurrentContext];
                        ring.disabled = YES;
                        L3DDiagLog(@"GL->Metal zero-copy interop unavailable for %dx%d -> fallback to glReadPixels", capW, capH);
                    }
                }

                if (!ring.disabled && ring.slots.count > 0) {
                    L3DGLInteropSlot *slot = ring.slots[ring.nextIndex % ring.slots.count];
                    ring.nextIndex = (ring.nextIndex + 1) % ring.slots.count;
                    if (prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, srcReadFBO);
                    glReadBuffer(GL_COLOR_ATTACHMENT0);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, slot.fbo);

                    static BOOL verifiedZeroCopy = NO;
                    if (!verifiedZeroCopy) {
                        while (glGetError() != GL_NO_ERROR) {}
                    }
                    // Hardware Y-flip + downscale + RGBA->BGRA directly into Metal-shared IOSurface (<0.2ms!)
                    glBlitFramebuffer(0, h, w, 0, 0, 0, capW, capH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
                    GLenum blitErr = verifiedZeroCopy ? GL_NO_ERROR : glGetError();
                    if (blitErr == GL_NO_ERROR) {
                        // Fence wait guarantees IOSurface writes are coherent before Metal reads on its queue
                        GLsync sync = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
                        if (sync) {
                            glClientWaitSync(sync, GL_SYNC_FLUSH_COMMANDS_BIT, 50000000ULL);
                            glDeleteSync(sync);
                        } else {
                            glFinish();
                        }
                        uploadTex = slot.metalTexture;
                        if (!verifiedZeroCopy) {
                            verifiedZeroCopy = YES;
                            L3DDiagLog(@"GL->Metal zero-copy interop ACTIVE: %dx%d -> %dx%d", w, h, capW, capH);
                        }
                    } else {
                        [ring deleteFBOsOnCurrentContext];
                        ring.disabled = YES;
                        L3DDiagLog(@"GL->Metal zero-copy blit failed (err=0x%x) -> fallback to glReadPixels", (unsigned)blitErr);
                    }
                }
            }
        }

        // FALLBACK PATH (ES2 or if interop unavailable): downscale + glReadPixels
        if (!uploadTex) {
            GLint fbCapW = w;
            GLint fbCapH = h;
            BOOL readingFromDownFBO = NO;
            if (isES3 && (w > maxCapDim || h > maxCapDim)) {
                GLint targetW = capW;
                GLint targetH = capH;

                GLuint downFBO = (GLuint)[objc_getAssociatedObject(ctx, kL3DDownFBOKey) unsignedIntValue];
                GLuint downRB = (GLuint)[objc_getAssociatedObject(ctx, kL3DDownRBKey) unsignedIntValue];
                NSValue *prevSzVal = objc_getAssociatedObject(ctx, kL3DDownSizeKey);
                CGSize prevSz = prevSzVal ? prevSzVal.CGSizeValue : CGSizeZero;

                if (downFBO == 0) {
                    glGenFramebuffers(1, &downFBO);
                    objc_setAssociatedObject(ctx, kL3DDownFBOKey, @(downFBO), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                if (downRB == 0) {
                    glGenRenderbuffers(1, &downRB);
                    objc_setAssociatedObject(ctx, kL3DDownRBKey, @(downRB), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                if ((GLint)prevSz.width != targetW || (GLint)prevSz.height != targetH) {
                    glBindRenderbuffer(GL_RENDERBUFFER, downRB);
                    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, targetW, targetH);
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, downRB);
                    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)rbId);
                    objc_setAssociatedObject(ctx, kL3DDownSizeKey, [NSValue valueWithCGSize:CGSizeMake(targetW, targetH)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                }

                if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
                    if (prevScissor) glDisable(GL_SCISSOR_TEST);
                    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, srcReadFBO);
                    glReadBuffer(GL_COLOR_ATTACHMENT0);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, downFBO);
                    glBlitFramebuffer(0, 0, w, h, 0, 0, targetW, targetH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
                    glBindFramebuffer(GL_FRAMEBUFFER, downFBO);
                    fbCapW = targetW;
                    fbCapH = targetH;
                    readingFromDownFBO = YES;
                } else {
                    glBindFramebuffer(GL_FRAMEBUFFER, srcReadFBO);
                }
            }

            size_t rowBytes = (size_t)fbCapW * 4;
            size_t totalBytes = rowBytes * (size_t)fbCapH;
            static std::vector<uint8_t> rawBuf;
            static std::vector<uint8_t> flipBuf;
            if (rawBuf.size() < totalBytes) rawBuf.resize(totalBytes);
            if (flipBuf.size() < totalBytes) flipBuf.resize(totalBytes);

            glPixelStorei(GL_PACK_ALIGNMENT, 1);
            if (isES3) {
                if (prevPackRowLen != 0) glPixelStorei(GL_PACK_ROW_LENGTH, 0);
                if (prevPackSkipPixels != 0) glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
                if (prevPackSkipRows != 0) glPixelStorei(GL_PACK_SKIP_ROWS, 0);
                if (prevPackBuf != 0) glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
                glReadBuffer(GL_COLOR_ATTACHMENT0);
            }

            BOOL readAsBGRA = NO;
            if (!readingFromDownFBO) {
                int bgraMode = gGLBgRaSupport.load(std::memory_order_relaxed);
                if (bgraMode >= 0) {
                    while (glGetError() != GL_NO_ERROR) {}
                    glReadPixels(0, 0, fbCapW, fbCapH, GL_BGRA_EXT, GL_UNSIGNED_BYTE, rawBuf.data());
                    if (glGetError() == GL_NO_ERROR) {
                        if (bgraMode == 0) gGLBgRaSupport.store(1, std::memory_order_relaxed);
                        readAsBGRA = YES;
                    } else {
                        gGLBgRaSupport.store(-1, std::memory_order_relaxed);
                    }
                }
            }
            if (!readAsBGRA) {
                glReadPixels(0, 0, fbCapW, fbCapH, GL_RGBA, GL_UNSIGNED_BYTE, rawBuf.data());
            }

            for (GLint y = 0; y < fbCapH; y++) {
                const uint8_t *srcRow = rawBuf.data() + (size_t)(fbCapH - 1 - y) * rowBytes;
                uint8_t *dstRow = flipBuf.data() + (size_t)y * rowBytes;
                if (readAsBGRA) {
                    memcpy(dstRow, srcRow, rowBytes);
                } else {
                    const uint32_t *s32 = (const uint32_t *)srcRow;
                    uint32_t *d32 = (uint32_t *)dstRow;
                    for (GLint x = 0; x < fbCapW; x++) {
                        uint32_t px = s32[x];
                        d32[x] = (px & 0xFF00FF00u) | ((px & 0x00FF0000u) >> 16) | ((px & 0x000000FFu) << 16);
                    }
                }
            }

            uploadTex = [[L3DVideoHookManager shared] reusableTextureForOwner:glLayer
                                                                        width:(NSUInteger)fbCapW
                                                                       height:(NSUInteger)fbCapH
                                                                       format:MTLPixelFormatBGRA8Unorm];
            if (uploadTex) {
                [uploadTex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)fbCapW, (NSUInteger)fbCapH)
                             mipmapLevel:0
                               withBytes:flipBuf.data()
                             bytesPerRow:rowBytes];
            }
        }
    }

    // ALWAYS detach CAEAGLLayer's renderbuffer from our temp FBO so EAGL can freely recycle drawables!
    if (attachedToTempReadFBO && tempReadFBO != 0) {
        glBindFramebuffer(GL_FRAMEBUFFER, tempReadFBO);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, 0);
    }

    // Restore EVERY OpenGL ES 2/3 state bit we touched!
    glPixelStorei(GL_PACK_ALIGNMENT, prevPackAlign);
    glColorMask(prevColorMask[0], prevColorMask[1], prevColorMask[2], prevColorMask[3]);
    if (isES3) {
        if (prevPackRowLen != 0) glPixelStorei(GL_PACK_ROW_LENGTH, prevPackRowLen);
        if (prevPackSkipPixels != 0) glPixelStorei(GL_PACK_SKIP_PIXELS, prevPackSkipPixels);
        if (prevPackSkipRows != 0) glPixelStorei(GL_PACK_SKIP_ROWS, prevPackSkipRows);
        if (prevPackBuf != 0) glBindBuffer(GL_PIXEL_PACK_BUFFER, (GLuint)prevPackBuf);
    }
    if (prevScissor) {
        glEnable(GL_SCISSOR_TEST);
    } else {
        glDisable(GL_SCISSOR_TEST);
    }
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)rbId);
    if (isES3) {
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)prevDrawFBO);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)prevReadFBO);
        if (prevReadFBO != 0 && prevReadBuf != 0) {
            glReadBuffer((GLenum)prevReadBuf);
        }
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevDrawFBO);
    }
    while (glGetError() != GL_NO_ERROR) {}

    if (uploadTex) {
        [[L3DVideoHookManager shared] submitGLTexture:uploadTex ontoOwnerLayer:glLayer];
    } else {
        gGLInFlight.store(false);
    }
}

static void L3DNoteGLContextPresented(EAGLContext *ctx) {
    L3DWeakBox *box = objc_getAssociatedObject(ctx, kL3DEAGLLayerKey);
    CAEAGLLayer *glLayer = [box isKindOfClass:[L3DWeakBox class]] ? (CAEAGLLayer *)box.value : nil;
    if (glLayer) {
        [[L3DEngine shared] noteSynthesizableSurfaceActivity];
        L3DOverlayGeometryCache *cache = [[L3DVideoHookManager shared] geometryCacheForOwner:glLayer];
        cache.lastPresentTime = CACurrentMediaTime();
    }
}

static IMP orig_presentRenderbuffer = NULL;
static BOOL swizzled_presentRenderbuffer(EAGLContext *self, SEL _cmd, NSUInteger target) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self);
    }
    return ((BOOL (*)(id, SEL, NSUInteger))orig_presentRenderbuffer)(self, _cmd, target);
}

static IMP orig_presentRenderbufferAtTime = NULL;
static BOOL swizzled_presentRenderbufferAtTime(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval time) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self);
    }
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAtTime)(self, _cmd, target, time);
}

static IMP orig_presentRenderbufferAfterMin = NULL;
static BOOL swizzled_presentRenderbufferAfterMin(EAGLContext *self, SEL _cmd, NSUInteger target, CFTimeInterval dur) {
    L3DNoteGLContextPresented(self);
    if ([L3DEngine shared].isActive) {
        L3DCaptureCurrentRenderbuffer(self);
    }
    return ((BOOL (*)(id, SEL, NSUInteger, CFTimeInterval))orig_presentRenderbufferAfterMin)(self, _cmd, target, dur);
}

void L3DHideAllVideoOverlays(void) {
    [[L3DVideoHookManager shared] hideAllOverlaysNow];
}

void L3DDrainVideoHookQueues(void (^completion)(void)) {
    L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
    dispatch_async(mgr.vtDecodeQueue, ^{
        [mgr teardownVTSessionLocked];
        dispatch_async(mgr.renderQueue, ^{
            if (completion) completion();
        });
    });
}

static BOOL L3DIsCALayerVisibleOnScreen(CALayer *lay) {
    return L3DComputeLayerOnScreenInfo(lay, NULL, NULL, NULL);
}

BOOL L3DHasVisibleVideoSurface(void) {
    if (![NSThread isMainThread]) return NO;
    L3DVideoHookManager *mgr = [L3DVideoHookManager shared];
    for (AVPlayerLayer *pl in mgr.playerLayers.allObjects) {
        if (L3DIsOwnKeepAwakeLayer(pl)) continue;
        if (L3DIsCALayerVisibleOnScreen(pl) && pl.player && pl.player.currentItem) {
            return YES;
        }
    }
    [mgr.layerTableLock lock];
    NSArray<CAEAGLLayer *> *glLayers = mgr.trackedEAGLLayers.allObjects;
    NSArray<CALayer *> *owners = mgr.allOverlayOwners.allObjects;
    [mgr.layerTableLock unlock];
    for (CAEAGLLayer *gl in glLayers) {
        if (L3DIsCALayerVisibleOnScreen(gl)) return YES;
    }
    for (CALayer *own in owners) {
        if (L3DIsCALayerVisibleOnScreen(own)) return YES;
    }
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) {
                if (w.hidden) continue;
                NSMutableArray<CALayer *> *stack = [NSMutableArray arrayWithObject:w.layer];
                while (stack.count > 0) {
                    CALayer *cur = stack.lastObject;
                    [stack removeLastObject];
                    if (cur.hidden || cur.opacity <= 0.01f) continue;
                    if (([cur isKindOfClass:[AVPlayerLayer class]] ||
                         [cur isKindOfClass:[AVSampleBufferDisplayLayer class]] ||
                         [cur isKindOfClass:[CAEAGLLayer class]]) &&
                        !L3DIsOwnKeepAwakeLayer(cur) &&
                        cur.bounds.size.width >= 80 && cur.bounds.size.height >= 80) {
                        return YES;
                    }
                    if (cur.sublayers.count > 0) {
                        [stack addObjectsFromArray:cur.sublayers];
                    }
                }
            }
        }
    }
    return NO;
}

BOOL L3DHasActivePlayingAVPlayer(void) {
    if (![NSThread isMainThread]) return NO;
    for (AVPlayerLayer *pl in [L3DVideoHookManager shared].playerLayers.allObjects) {
        if (L3DIsOwnKeepAwakeLayer(pl)) continue;
        AVPlayer *p = pl.player;
        if (p && !L3DIsOwnKeepAwakeLayer(p) && p.rate > 0.01f && p.preventsDisplaySleepDuringVideoPlayback) {
            return YES;
        }
    }
    return NO;
}

// MARK: - Install All Video & GL Hooks

void L3DInstallVideoHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [L3DVideoHookManager shared];

        Method mCALayout = class_getInstanceMethod([CALayer class], @selector(layoutSublayers));
        if (mCALayout) {
            orig_caLayerLayoutSublayers = method_setImplementation(mCALayout, (IMP)swizzled_caLayerLayoutSublayers);
        }

        Class plCls = [AVPlayerLayer class];
        Method m1 = class_getInstanceMethod(plCls, @selector(setPlayer:));
        if (m1) orig_setPlayer = method_setImplementation(m1, (IMP)swizzled_setPlayer);

        Class pCls = [AVPlayer class];
        Method m3 = class_getInstanceMethod(pCls, @selector(replaceCurrentItemWithPlayerItem:));
        if (m3) orig_replaceCurrentItem = method_setImplementation(m3, (IMP)swizzled_replaceCurrentItem);

        // DirectPull: Flutter video_player / 自绘播放器（不创建 AVPlayerLayer，只拉 CVPixelBuffer）
        Class voCls = [AVPlayerItemVideoOutput class];
        Method mCopy = class_getInstanceMethod(voCls, @selector(copyPixelBufferForItemTime:itemTimeForDisplay:));
        if (mCopy) orig_videoOutputCopyPixelBuffer = method_setImplementation(mCopy, (IMP)swizzled_copyPixelBuffer);

        // AVSampleBufferDisplayLayer (Moonlight H.264/HEVC/AV1 + KSPlayer!)
        Class sbCls = [AVSampleBufferDisplayLayer class];
        Method m4 = class_getInstanceMethod(sbCls, @selector(enqueueSampleBuffer:));
        if (m4) orig_enqueueSampleBuffer = method_setImplementation(m4, (IMP)swizzled_enqueueSampleBuffer);

        Method mStatus = class_getInstanceMethod(sbCls, @selector(status));
        if (mStatus) orig_sbdlStatus = method_setImplementation(mStatus, (IMP)swizzled_sbdlStatus);

        if (@available(iOS 17.0, *)) {
            Method mRend = class_getInstanceMethod(sbCls, @selector(sampleBufferRenderer));
            if (mRend) orig_sampleBufferRenderer = method_setImplementation(mRend, (IMP)swizzled_sampleBufferRenderer);

            Class rCls = NSClassFromString(@"AVSampleBufferVideoRenderer");
            if (rCls) {
                Method mREnq = class_getInstanceMethod(rCls, @selector(enqueueSampleBuffer:));
                if (mREnq) orig_rendererEnqueueSampleBuffer = method_setImplementation(mREnq, (IMP)swizzled_rendererEnqueueSampleBuffer);
            }
        }

        // OpenGL ES
        Class eaglCls = [EAGLContext class];
        if (eaglCls) {
            Method mStor = class_getInstanceMethod(eaglCls, @selector(renderbufferStorage:fromDrawable:));
            if (mStor) orig_renderbufferStorage = method_setImplementation(mStor, (IMP)swizzled_renderbufferStorage);
            Method mPres1 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:));
            if (mPres1) orig_presentRenderbuffer = method_setImplementation(mPres1, (IMP)swizzled_presentRenderbuffer);
            Method mPres2 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:atTime:));
            if (mPres2) orig_presentRenderbufferAtTime = method_setImplementation(mPres2, (IMP)swizzled_presentRenderbufferAtTime);
            Method mPres3 = class_getInstanceMethod(eaglCls, @selector(presentRenderbuffer:afterMinimumDuration:));
            if (mPres3) orig_presentRenderbufferAfterMin = method_setImplementation(mPres3, (IMP)swizzled_presentRenderbufferAfterMin);
        }

        L3DDiagLog(@"Installed video hooks: AVPlayer + AVSampleBufferDisplayLayer(VT hardware) + OpenGL ES + DirectPull");
    });
}
