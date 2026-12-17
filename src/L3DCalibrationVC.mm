#import "L3DCalibrationVC.h"
#import "L3DConnectSync.h"
#import "L3DEngine.h"
#import "L3DMetalHook.h"
#import "L3DPathAndHooks.h"
#import "S3DApiBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <exception>

// Helper: Request iOS 16+ LandscapeRight geometry update so calibration always matches official landscape lenticular layout
static void L3DRequestLandscapeGeometryForVC(UIViewController *vc) {
    if (!vc) return;
    if (@available(iOS 16.0, *)) {
        [vc setNeedsUpdateOfSupportedInterfaceOrientations];
        [vc.presentingViewController setNeedsUpdateOfSupportedInterfaceOrientations];
        UIWindowScene *ws = vc.view.window.windowScene;
        if (!ws) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]] &&
                    ((UIWindowScene *)s).activationState == UISceneActivationStateForegroundActive) {
                    ws = (UIWindowScene *)s;
                    break;
                }
            }
        }
        if (ws) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
            [ws requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {
                if (error) {
                    L3DDiagLog(@"Calibration landscape geometry request note: %@", error.localizedDescription);
                }
            }];
        }
    }
}

// ============================================================================
// MARK: - 1. 1:1 Official Auto Calibration (AJAtViewController, Isolated MS3DApi)
// ============================================================================

@interface L3DAutoCalibVC : UIViewController <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> calibApi;
@property (nonatomic, strong) NSLock *calibLock;
@property (nonatomic, strong) UIView *patternContainer;
@property (nonatomic, strong) UIView *guideOverlay;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong, nullable) AVCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t cameraQueue;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) BOOL isFinished;
@property (nonatomic, assign) BOOL didTeardown;
@property (nonatomic, assign) BOOL switchedToVGA;
@property (nonatomic, assign) BOOL switchingPreset;
@property (nonatomic, assign) NSInteger frameCounter;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, assign) int lastStatusLogged;
@property (nonatomic, strong) NSMutableString *calibLog;
@end

@implementation L3DAutoCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.calibLock = [[NSLock alloc] init];
    self.cameraQueue = dispatch_queue_create("com.live3d.autocalib.camera", DISPATCH_QUEUE_SERIAL);
    self.lastStatusLogged = -999;
    self.savedBrightness = [UIScreen mainScreen].brightness;

    // Fullscreen container where MS3DApi's AutoAdjustInit: attaches iOSMetalView
    self.patternContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.patternContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.patternContainer.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.patternContainer];

    // Official guide overlay (COMPLETELY hidden once calibration starts)
    self.guideOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    self.guideOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.guideOverlay.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.95];
    [self.view addSubview:self.guideOverlay];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.guideOverlay addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.guideOverlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.guideOverlay.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:480],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.guideOverlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
    ]];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"自动校准（镜子校准盒）";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:19];
    [stack addArrangedSubview:self.titleLabel];

    NSString *boxPath = L3DPathForResourceFile(@"autoadjust_box.png");
    if (boxPath) {
        UIImage *boxImg = [UIImage imageWithContentsOfFile:boxPath];
        if (boxImg) {
            UIImageView *iv = [[UIImageView alloc] initWithImage:boxImg];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iv.widthAnchor constraintEqualToConstant:220].active = YES;
            [iv.heightAnchor constraintEqualToConstant:110].active = YES;
            [stack addArrangedSubview:iv];
        }
    }

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"将手机横放于校准盒子镜子下方，屏幕亮度将自动调至最高。\n点击开始校准（三击屏幕可中途取消返回）";
    self.statusLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.statusLabel];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 14;

    self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.closeButton setTitle:@"返回" forState:UIControlStateNormal];
    [self.closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.closeButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    self.closeButton.layer.cornerRadius = 22;
    [self.closeButton.widthAnchor constraintEqualToConstant:116].active = YES;
    [self.closeButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.closeButton addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];

    self.startButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.startButton setTitle:@"开始校准" forState:UIControlStateNormal];
    [self.startButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.startButton.backgroundColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    self.startButton.layer.cornerRadius = 22;
    [self.startButton.widthAnchor constraintEqualToConstant:148].active = YES;
    [self.startButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.startButton addTarget:self action:@selector(onStartAutoCalib) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:self.closeButton];
    [btnRow addArrangedSubview:self.startButton];
    [stack addArrangedSubview:btnRow];

    UITapGestureRecognizer *abortTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onAbortTap)];
    abortTap.numberOfTapsRequired = 3;
    [self.view addGestureRecognizer:abortTap];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.didTeardown = NO;
    L3DEnsureAppDelegateWindowMethod();
    [L3DEngine shared].isCalibrating = YES;
    L3DSetForceLandscapeForCalibration(YES);
    L3DRequestLandscapeGeometryForVC(self);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    L3DRequestLandscapeGeometryForVC(self);
}

- (void)teardownIsolatedCalibApi {
    [self.calibLock lock];
    id<L3DMS3DApiProtocol> api = self.calibApi;
    self.calibApi = nil;
    if (api && [api respondsToSelector:@selector(shutDown)]) {
        [api shutDown];
    }
    [self.calibLock unlock];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.didTeardown) return;
    self.didTeardown = YES;

    [self stopCamera];
    [UIScreen mainScreen].brightness = self.savedBrightness;
    L3DSetCalibrationIdleTimerOverride(NO, NULL);
    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) {
            ((MTKView *)sub).paused = YES;
        }
        [sub removeFromSuperview];
    }
    [self teardownIsolatedCalibApi];

    L3DSetForceLandscapeForCalibration(NO);
    [L3DEngine shared].isCalibrating = NO;
    [[L3DEngine shared] reloadAfterCalibrationSync];
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscapeRight; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)flushCalibLog {
    if (!self.calibLog.length) return;
    NSString *p = [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_autocalib.log"];
    [self.calibLog writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)onStartAutoCalib {
    L3DEnsureAppDelegateWindowMethod();
    L3DRequestLandscapeGeometryForVC(self);

    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (auth == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self beginAutoCalibrationSession];
                else self.statusLabel.text = @"未授权摄像头权限，无法进行自动校准。";
            });
        }];
        return;
    }
    if (auth != AVAuthorizationStatusAuthorized) {
        self.statusLabel.text = @"未授权摄像头权限，请在系统设置中开启摄像头权限。";
        return;
    }
    [self beginAutoCalibrationSession];
}

- (void)beginAutoCalibrationSession {
    self.isFinished = NO;
    self.isRunning = YES;
    self.switchedToVGA = NO;
    self.switchingPreset = NO;
    self.frameCounter = 0;
    self.lastStatusLogged = -999;
    self.calibLog = [NSMutableString stringWithString:@"[Live3D AutoCalib] start\n"];

    self.savedBrightness = [UIScreen mainScreen].brightness;
    [UIScreen mainScreen].brightness = 1.0;
    L3DSetCalibrationIdleTimerOverride(YES, NULL);

    for (UIView *sub in self.patternContainer.subviews) {
        if ([sub isKindOfClass:[MTKView class]]) {
            ((MTKView *)sub).paused = YES;
        }
        [sub removeFromSuperview];
    }
    [self teardownIsolatedCalibApi];

    int initRet = -1;
    if (L3DLoadS3DApiAndInstallResourceHooks()) {
        Class apiCls = L3DGetMS3DApiClass();
        if (apiCls) {
            id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
            if (api && [api respondsToSelector:@selector(AutoAdjustInit:)]) {
                [self.calibLock lock];
                L3DSetSpoofBundleIDOnCurrentThread(YES);
                initRet = [api AutoAdjustInit:self.patternContainer];
                L3DSetSpoofBundleIDOnCurrentThread(NO);
                if (initRet >= 0 && [api respondsToSelector:@selector(SetTextureMixParam:texturewidth:textureHeight:outTextureType:displaywidth:displayHeight:outscaleType:orientation:)]) {
                    CGRect nb = [UIScreen mainScreen].nativeBounds;
                    int maxSide = (int)round(MAX(nb.size.width, nb.size.height));
                    int minSide = (int)round(MIN(nb.size.width, nb.size.height));
                    [api SetTextureMixParam:1
                               texturewidth:maxSide
                              textureHeight:minSide
                             outTextureType:0
                               displaywidth:maxSide
                              displayHeight:maxSide
                               outscaleType:1
                                orientation:0];
                }
                if (initRet >= 0) {
                    self.calibApi = api;
                }
                [self.calibLock unlock];
            }
        }
    }

    [self markAllMetalLayersUnder:self.patternContainer.layer];
    [self.calibLog appendFormat:@"Isolated AutoAdjustInit ret=%d container=%.0fx%.0f\n",
     initRet, self.patternContainer.bounds.size.width, self.patternContainer.bounds.size.height];
    L3DDiagLog(@"Isolated AutoAdjustInit returned %d (container=%.0fx%.0f)",
               initRet, self.patternContainer.bounds.size.width, self.patternContainer.bounds.size.height);

    if (initRet < 0) {
        self.statusLabel.text = [NSString stringWithFormat:@"自动校准初始化失败 (码 %d)，请确认资源完整或改用手动校准。", initRet];
        self.isRunning = NO;
        [self flushCalibLog];
        return;
    }

    self.guideOverlay.hidden = YES;
    [self startFrontCamera];
}

- (void)onAbortTap {
    if (self.isRunning && !self.isFinished) {
        [self stopCamera];
        [self flushCalibLog];
        self.guideOverlay.hidden = NO;
        self.statusLabel.text = @"已取消本次自动校准，可点击开始校准重试。";
    }
}

- (void)markAllMetalLayersUnder:(CALayer *)layer {
    if (!layer) return;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)layer);
    }
    for (CALayer *sub in layer.sublayers) {
        [self markAllMetalLayersUnder:sub];
    }
}

- (void)startFrontCamera {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        [session beginConfiguration];
        if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
            session.sessionPreset = AVCaptureSessionPreset1280x720;
        } else {
            session.sessionPreset = AVCaptureSessionPresetHigh;
        }
        AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                       mediaType:AVMediaTypeVideo
                                                                        position:AVCaptureDevicePositionFront];
        if (frontCam && [frontCam lockForConfiguration:nil]) {
            if ([frontCam isExposureModeSupported:AVCaptureExposureModeCustom]) {
                CMTime dur = CMTimeMake(30, 1000);
                CMTime minDur = frontCam.activeFormat.minExposureDuration;
                CMTime maxDur = frontCam.activeFormat.maxExposureDuration;
                if (CMTimeCompare(dur, minDur) < 0) dur = minDur;
                if (CMTimeCompare(dur, maxDur) > 0) dur = maxDur;
                [frontCam setExposureModeCustomWithDuration:dur
                                                        ISO:frontCam.activeFormat.minISO
                                          completionHandler:nil];
            }
            [frontCam unlockForConfiguration];
        }

        NSError *err = nil;
        AVCaptureDeviceInput *input = frontCam ? [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&err] : nil;
        if (!input || ![session canAddInput:input]) {
            [session commitConfiguration];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.guideOverlay.hidden = NO;
                self.statusLabel.text = @"前置摄像头启动失败，请重试或改用手动校准。";
                self.isRunning = NO;
            });
            return;
        }
        [session addInput:input];

        // 1:1 with official AJAtViewController: '420f' planar YCbCr + LandscapeLeft + Mirrored
        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) };
        output.alwaysDiscardsLateVideoFrames = YES;
        [output setSampleBufferDelegate:self queue:self.cameraQueue];
        if ([session canAddOutput:output]) [session addOutput:output];
        [session commitConfiguration];

        for (AVCaptureConnection *conn in output.connections) {
            if (conn.isVideoOrientationSupported) {
                conn.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
            }
            if (conn.isVideoMirroringSupported) {
                conn.videoMirrored = YES;
            }
        }

        self.captureSession = session;
        [session startRunning];
    });
}

- (void)startVgaAsync {
    AVCaptureSession *session = self.captureSession;
    if (!session) return;
    self.switchingPreset = YES;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        L3DDiagLog(@"AutoAdjust status=7 -> async switch camera preset to 640x480 (startVga)");
        if (session.isRunning) [session stopRunning];
        if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
            session.sessionPreset = AVCaptureSessionPreset640x480;
        }
        for (AVCaptureOutput *out in session.outputs) {
            for (AVCaptureConnection *conn in out.connections) {
                if (conn.isVideoOrientationSupported) conn.videoOrientation = AVCaptureVideoOrientationLandscapeLeft;
                if (conn.isVideoMirroringSupported) conn.videoMirrored = YES;
            }
        }
        [session startRunning];
        self.switchingPreset = NO;
    });
}

- (nullable UIImage *)imageFromPixelBuffer:(CVImageBufferRef)pixelBuffer {
    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    UIImage *image = nil;
    if (CVPixelBufferIsPlanar(pixelBuffer) && CVPixelBufferGetPlaneCount(pixelBuffer) > 0) {
        void *base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
        size_t width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0);
        size_t height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
        if (base && width >= 32 && height >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
            CGContextRef ctx = CGBitmapContextCreate(base, width, height, 8, bytesPerRow, cs, kCGImageAlphaNone);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                image = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    } else {
        void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
        size_t width = CVPixelBufferGetWidth(pixelBuffer);
        size_t height = CVPixelBufferGetHeight(pixelBuffer);
        if (base && width >= 32 && height >= 32) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(base, width, height, 8, bytesPerRow, cs,
                                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
            if (ctx) CGContextRelease(ctx);
            CGColorSpaceRelease(cs);
            if (cg) {
                image = [UIImage imageWithCGImage:cg];
                CGImageRelease(cg);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    return image;
}

- (void)stopCamera {
    self.isRunning = NO;
    AVCaptureSession *session = self.captureSession;
    self.captureSession = nil;
    if (session) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (session.isRunning) [session stopRunning];
        });
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.isRunning || self.isFinished || self.switchingPreset) return;

    self.frameCounter += 1;
    if (self.frameCounter < 5) return;
    self.frameCounter = 0;

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    UIImage *uiImg = [self imageFromPixelBuffer:pixelBuffer];
    if (!uiImg) return;

    int status = 0;
    [self.calibLock lock];
    id<L3DMS3DApiProtocol> api = self.calibApi;
    if (api && [api respondsToSelector:@selector(AutoAdjustProcess:)]) {
        try {
            status = [api AutoAdjustProcess:uiImg];
        } catch (const std::exception &ex) {
            L3DDiagLog(@"AutoAdjustProcess caught C++ exception: %s", ex.what());
            status = 0;
        } catch (...) {
            L3DDiagLog(@"AutoAdjustProcess caught unknown C++ exception");
            status = 0;
        }
    }
    [self.calibLock unlock];

    [self.calibLog appendFormat:@"frame(%dx%d) status=%d\n", (int)uiImg.size.width, (int)uiImg.size.height, status];
    if (status != self.lastStatusLogged) {
        self.lastStatusLogged = status;
        L3DDiagLog(@"AutoAdjustProcess status=%d (img=%.0fx%.0f)", status, uiImg.size.width, uiImg.size.height);
    }

    if (status == 7 && !self.switchedToVGA) {
        self.switchedToVGA = YES;
        [self.calibLog appendString:@"-> startVgaAsync\n"];
        [self flushCalibLog];
        [self startVgaAsync];
    } else if (status == 10) {
        self.isFinished = YES;
        [self stopCamera];
        [self.calibLock lock];
        if (self.calibApi && [self.calibApi respondsToSelector:@selector(setSave)]) {
            [self.calibApi setSave];
        }
        [self.calibLock unlock];
        [self.calibLog appendString:@"-> SUCCESS (status=10)\n"];
        [self flushCalibLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准成功";
            self.statusLabel.text = L3DIsRunningInLiveContainer()
                ? @"校准参数已写入 LiveContainer 全局共享配置，容器内所有应用通用。"
                : [NSString stringWithFormat:@"校准参数已保存到本应用配置目录：\n%@", L3DGetSharedConfigDir()];
            [self.startButton setTitle:@"重新校准" forState:UIControlStateNormal];
        });
        // 让新参数立即生效：先回灌成本地 showpara.json，再重建 MS3DApi
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[L3DEngine shared] persistCalibrationToLocalFiles];
        });
    } else if (status < 0) {
        self.isFinished = YES;
        [self stopCamera];
        [self.calibLog appendFormat:@"-> FAIL (status=%d)\n", status];
        [self flushCalibLog];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.guideOverlay.hidden = NO;
            self.titleLabel.text = @"自动校准失败";
            self.statusLabel.text = [NSString stringWithFormat:@"未清晰识别镜面图像 (码 %d)，请摆正校准盒镜子并保持光线充足后重试。", status];
            [self.startButton setTitle:@"重新校准" forState:UIControlStateNormal];
        });
    }
}

- (void)onClose {
    [self stopCamera];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ============================================================================
// MARK: - 2. 1:1 Official Manual Calibration V2 (TDHandAdjust2ViewV2 + V3DMTKView)
// ============================================================================

@interface L3DManualCalibVC : UIViewController <MTKViewDelegate>
@property (nonatomic, strong, nullable) id<L3DMS3DApiProtocol> calibApi;
@property (nonatomic, strong) NSLock *calibLock;
@property (nonatomic, strong) dispatch_queue_t eyeQueue;
@property (nonatomic, strong) MTKView *mtkView;
@property (nonatomic, strong, nullable) id<MTLTexture> currentTexture;
@property (nonatomic, strong, nullable) id<MTLTexture> giraffeTexture;
@property (nonatomic, assign) NSInteger step; // 1 = Rotate + H-Line, 2 = CotFix + V-Lines, 3 = Move + Giraffe

@property (nonatomic, assign) double initLcdRotate;
@property (nonatomic, assign) double userRotateStepVal;
@property (nonatomic, assign) double handADCotFixStepVal;
@property (nonatomic, assign) double initLcdMove;
@property (nonatomic, assign) int calibEyeStatus;
@property (nonatomic, assign) CGFloat savedBrightness;
@property (nonatomic, assign) BOOL didTeardown;
@property (nonatomic, assign) BOOL didAdjustCotFix;
@property (nonatomic, assign) BOOL isSaving;
@property (nonatomic, assign) BOOL isFoldingCotFix;

// Isolated SetTextureMixParam tracking (1:1 official V3DMTKView: outscaleType=0, orientation=0)
@property (nonatomic, assign) int lastDrawW;
@property (nonatomic, assign) int lastDrawH;
@property (nonatomic, assign) int lastOri;
@property (nonatomic, assign) BOOL mixParamsValid;

@property (nonatomic, strong) UIView *hudContainer;
@property (nonatomic, strong) UIView *noticeOverlay;
@property (nonatomic, strong) UIButton *backBtn;
@property (nonatomic, strong) UILabel *eyeDistLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UILabel *paramLabel;
@property (nonatomic, strong) UISlider *verticalSlider;
@property (nonatomic, strong) UIButton *minusBtn;
@property (nonatomic, strong) UIButton *plusBtn;
@property (nonatomic, strong) UIButton *resetStepBtn;
@property (nonatomic, strong) UIButton *prevBtn;
@property (nonatomic, strong) UIButton *nextBtn;
@property (nonatomic, strong) UIButton *saveBtn;
@property (nonatomic, strong) UIView *guideLineV1;
@property (nonatomic, strong) UIView *guideLineV2;
@property (nonatomic, strong) UIView *guideLineH;
@property (nonatomic, strong, nullable) NSTimer *eyeTimer;
@end

@implementation L3DManualCalibVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.calibLock = [[NSLock alloc] init];
    self.eyeQueue = dispatch_queue_create("com.live3d.manualcalib.eye", DISPATCH_QUEUE_SERIAL);
    self.savedBrightness = [UIScreen mainScreen].brightness;
    self.lastOri = -1;

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    self.mtkView = [[MTKView alloc] initWithFrame:self.view.bounds device:device];
    self.mtkView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.mtkView.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    self.mtkView.framebufferOnly = NO;
    self.mtkView.contentScaleFactor = [UIScreen mainScreen].nativeScale;
    self.mtkView.preferredFramesPerSecond = 30;
    self.mtkView.delegate = self;
    if ([self.mtkView.layer isKindOfClass:[CAMetalLayer class]]) {
        L3DMarkOwnMetalLayer((CAMetalLayer *)self.mtkView.layer);
    }
    [self.view addSubview:self.mtkView];

    [self initIsolatedCalibApiWithDevice:device];
    [self loadGiraffeTexture];
    [self buildOfficialV2HUD];
    [self buildNoticeOverlay];
    [self enterStep:1];

    self.eyeTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                     target:self
                                                   selector:@selector(refreshEyeDistance)
                                                   userInfo:nil
                                                    repeats:YES];
}

// 1:1 with official V3DMTKView::initWithFrame:withIsManualCalibration:YES
// Uses an isolated MS3DApi initialized via InitMetalWithDebug:uuid: + live eye tracking ON!
- (void)initIsolatedCalibApiWithDevice:(id<MTLDevice>)device {
    if (!device || !L3DLoadS3DApiAndInstallResourceHooks()) return;
    Class apiCls = L3DGetMS3DApiClass();
    if (!apiCls) return;

    id<L3DMS3DApiProtocol> api = [[apiCls alloc] init];
    if (!api) return;

    NSString *savedUUID = [[L3DEngine shared] readUUIDFromLocalConfig];
    int ret = -1;
    L3DSetSpoofBundleIDOnCurrentThread(YES);
    if ([api respondsToSelector:@selector(InitMetalWithDebug:uuid:)]) {
        ret = [api InitMetalWithDebug:device uuid:(savedUUID ?: @"")];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetalWithDebug:)]) {
        ret = [api InitMetalWithDebug:device];
    }
    if (ret <= 0 && savedUUID.length && [api respondsToSelector:@selector(InitMetalWithUUID:uuid:)]) {
        ret = [api InitMetalWithUUID:device uuid:savedUUID];
    }
    if (ret <= 0 && [api respondsToSelector:@selector(InitMetal:)]) {
        ret = [api InitMetal:device];
    }
    L3DSetSpoofBundleIDOnCurrentThread(NO);

    L3DDiagLog(@"ManualCalib isolated InitMetalWithDebug ret=%d uuid=%@", ret, savedUUID ?: @"(none)");
    if (ret <= 0) return;

    [self.calibLock lock];
    self.calibApi = api;
    self.initLcdRotate = [api respondsToSelector:@selector(getUserRotate)] ? [api getUserRotate] : 0.0;
    double stepVal = [api respondsToSelector:@selector(getUserRotateStep)] ? [api getUserRotateStep] : 0.01;
    self.userRotateStepVal = (stepVal > 0.0) ? stepVal : 0.01;
    double cotStep = [api respondsToSelector:@selector(getHandADCotFix)] ? [api getHandADCotFix] : 0.0001;
    self.handADCotFixStepVal = (cotStep != 0.0) ? cotStep : 0.0001;
    self.initLcdMove = [api respondsToSelector:@selector(getUserMove)] ? [api getUserMove] : 0.0;
    self.mixParamsValid = NO;

    __weak L3DManualCalibVC *weakSelf = self;
    if ([api respondsToSelector:@selector(SetEyesStatusCallback:)]) {
        [api SetEyesStatusCallback:^(int status) {
            weakSelf.calibEyeStatus = status;
        }];
    }
    [self.calibLock unlock];

    // CRITICAL: Official TDHandAdjust2ViewV2 keeps live eye tracking ON during manual calibration!
    [self startCalibEyeTracking];
}

- (void)startCalibEyeTracking {
    dispatch_async(self.eyeQueue, ^{
        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        if (auth == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                if (granted) [self startCalibEyeTracking];
            }];
            return;
        }
        if (auth != AVAuthorizationStatusAuthorized) return;
        id<L3DMS3DApiProtocol> api = self.calibApi;
        if (api && [api respondsToSelector:@selector(openDetectEyes)]) {
            [api openDetectEyes];
            L3DDiagLog(@"ManualCalib live eye tracking started (openDetectEyes)");
        }
    });
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.didTeardown = NO;
    self.savedBrightness = [UIScreen mainScreen].brightness;
    [L3DEngine shared].isCalibrating = YES;
    L3DSetForceLandscapeForCalibration(YES);
    L3DRequestLandscapeGeometryForVC(self);
    [UIScreen mainScreen].brightness = 1.0;
    L3DSetCalibrationIdleTimerOverride(YES, NULL);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    L3DRequestLandscapeGeometryForVC(self);
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onCalibOrientationDidChange)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];
    [self.view setNeedsLayout];
}

- (void)onCalibOrientationDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    });
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.view setNeedsLayout];
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak L3DManualCalibVC *weakSelf = self;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        [weakSelf.view setNeedsLayout];
        [weakSelf.view layoutIfNeeded];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        [weakSelf.view setNeedsLayout];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIDeviceOrientationDidChangeNotification object:nil];
    if (self.didTeardown) return;
    self.didTeardown = YES;

    [self.eyeTimer invalidate];
    self.eyeTimer = nil;
    self.mtkView.paused = YES;
    self.mtkView.delegate = nil;

    [UIScreen mainScreen].brightness = self.savedBrightness;
    L3DSetCalibrationIdleTimerOverride(NO, NULL);

    [self.calibLock lock];
    id<L3DMS3DApiProtocol> api = self.calibApi;
    self.calibApi = nil;
    [self.calibLock unlock];

    if (api) {
        dispatch_async(self.eyeQueue, ^{
            if ([api respondsToSelector:@selector(closeDetectEyes)]) {
                [api closeDetectEyes];
            }
            if ([api respondsToSelector:@selector(handAdjust:)]) {
                [api handAdjust:0];
            }
            if ([api respondsToSelector:@selector(shutDown)]) {
                [api shutDown];
            }
            L3DDiagLog(@"ManualCalib isolated MS3DApi shutDown complete");
        });
    }

    L3DSetForceLandscapeForCalibration(NO);
    [L3DEngine shared].isCalibrating = NO;
    [[L3DEngine shared] reloadAfterCalibrationSync];
}

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)loadGiraffeTexture {
    id<MTLDevice> dev = self.mtkView.device;
    if (!dev) return;

    for (NSString *fname in @[@"preview1.png", @"adjust03.jpg", @"adjust02.jpg"]) {
        NSString *path = L3DPathForResourceFile(fname);
        if (path) {
            MTKTextureLoader *loader = [[MTKTextureLoader alloc] initWithDevice:dev];
            NSDictionary *opts = @{
                MTKTextureLoaderOptionSRGB: @NO,
                MTKTextureLoaderOptionTextureUsage: @(MTLTextureUsageShaderRead),
            };
            id<MTLTexture> tex = [loader newTextureWithContentsOfURL:[NSURL fileURLWithPath:path] options:opts error:nil];
            if (tex) {
                self.giraffeTexture = tex;
                return;
            }
        }
    }
}

- (nullable id<MTLTexture>)loadOfficialHandAdjustTexture {
    NSString *path = L3DPathForResourceFile(@"adjust08.png");
    if (path && self.mtkView.device) {
        [self.calibLock lock];
        id<MTLTexture> tex = nil;
        if (self.calibApi && [self.calibApi respondsToSelector:@selector(setHandADImagePath:mtkDevice:)]) {
            tex = [self.calibApi setHandADImagePath:path mtkDevice:self.mtkView.device];
        }
        self.mixParamsValid = NO;
        [self.calibLock unlock];
        if (tex) return tex;
    }
    return self.giraffeTexture;
}

- (UIButton *)makeCircleBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    b.layer.cornerRadius = 22;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)makePillActionBtn:(NSString *)title action:(SEL)sel {
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:cyan forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    b.layer.cornerRadius = 8;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = cyan.CGColor;
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildOfficialV2HUD {
    self.hudContainer = [[UIView alloc] initWithFrame:self.view.bounds];
    self.hudContainer.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.hudContainer];

    UIColor *green = [UIColor colorWithRed:0.15 green:1.0 blue:0.25 alpha:0.9];
    UIColor *cyan = [UIColor colorWithRed:0.14 green:0.71 blue:0.84 alpha:1.0];

    self.guideLineV1 = [[UIView alloc] init];
    self.guideLineV1.backgroundColor = green;
    self.guideLineV1.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineV1];

    self.guideLineV2 = [[UIView alloc] init];
    self.guideLineV2.backgroundColor = green;
    self.guideLineV2.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineV2];

    self.guideLineH = [[UIView alloc] init];
    self.guideLineH.backgroundColor = green;
    self.guideLineH.userInteractionEnabled = NO;
    [self.hudContainer addSubview:self.guideLineH];

    self.backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backBtn setTitle:@"返回" forState:UIControlStateNormal];
    [self.backBtn setTitleColor:cyan forState:UIControlStateNormal];
    self.backBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.backBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.backBtn.layer.cornerRadius = 8;
    [self.backBtn addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    [self.hudContainer addSubview:self.backBtn];

    self.eyeDistLabel = [[UILabel alloc] init];
    self.eyeDistLabel.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    self.eyeDistLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    self.eyeDistLabel.textAlignment = NSTextAlignmentCenter;
    self.eyeDistLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.eyeDistLabel.layer.cornerRadius = 8;
    self.eyeDistLabel.clipsToBounds = YES;
    self.eyeDistLabel.text = @"请正视屏幕";
    [self.hudContainer addSubview:self.eyeDistLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor whiteColor];
    self.hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    self.hintLabel.layer.cornerRadius = 8;
    self.hintLabel.clipsToBounds = YES;
    [self.hudContainer addSubview:self.hintLabel];

    self.paramLabel = [[UILabel alloc] init];
    self.paramLabel.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    self.paramLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.paramLabel.textAlignment = NSTextAlignmentCenter;
    self.paramLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.paramLabel.layer.cornerRadius = 8;
    self.paramLabel.clipsToBounds = YES;
    [self.hudContainer addSubview:self.paramLabel];

    self.minusBtn = [self makeCircleBtn:@"-" action:@selector(onSliderDec)];
    self.plusBtn = [self makeCircleBtn:@"+" action:@selector(onSliderInc)];
    [self.hudContainer addSubview:self.minusBtn];
    [self.hudContainer addSubview:self.plusBtn];

    self.verticalSlider = [[UISlider alloc] init];
    self.verticalSlider.minimumValue = -150.0f;
    self.verticalSlider.maximumValue = 150.0f;
    self.verticalSlider.value = 0.0f;
    self.verticalSlider.continuous = YES;
    self.verticalSlider.minimumTrackTintColor = cyan;
    self.verticalSlider.maximumTrackTintColor = [UIColor whiteColor];
    self.verticalSlider.thumbTintColor = [UIColor whiteColor];
    self.verticalSlider.transform = CGAffineTransformMakeRotation(M_PI_2);
    [self.verticalSlider addTarget:self action:@selector(onSliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.hudContainer addSubview:self.verticalSlider];

    self.resetStepBtn = [self makePillActionBtn:@"归零" action:@selector(onResetStep)];
    self.prevBtn = [self makePillActionBtn:@"上一步" action:@selector(onPrev)];
    self.nextBtn = [self makePillActionBtn:@"下一步" action:@selector(onNext)];
    self.saveBtn = [self makePillActionBtn:@"保存" action:@selector(onSave)];
    [self.hudContainer addSubview:self.resetStepBtn];
    [self.hudContainer addSubview:self.prevBtn];
    [self.hudContainer addSubview:self.nextBtn];
    [self.hudContainer addSubview:self.saveBtn];
}

- (void)buildNoticeOverlay {
    self.noticeOverlay = [[UIView alloc] initWithFrame:self.hudContainer.bounds];
    self.noticeOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.noticeOverlay.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:0.95];
    [self.hudContainer addSubview:self.noticeOverlay];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.13 blue:0.17 alpha:1.0];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.noticeOverlay addSubview:card];

    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 12;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:st];

    UILabel *t = [[UILabel alloc] init];
    t.text = @"手动校准须知（官方 3 步流程）";
    t.textColor = [UIColor whiteColor];
    t.font = [UIFont boldSystemFontOfSize:17];
    t.textAlignment = NSTextAlignmentCenter;
    [st addArrangedSubview:t];

    UILabel *body = [[UILabel alloc] init];
    body.text =
        @"1. 横握手机（推荐前置镜头在左侧），双眼水平正视屏幕中央，观看距离约 350–450mm。\n"
        @"2. 调节条固定在远离前置摄像头的一侧（避免遮挡人眼追踪镜头），反向横屏时自动切到对侧。\n"
        @"3. 第 1 步（角度）：拖动滑杆，使红色水平线连续笔直并与绿线对齐。\n"
        @"4. 第 2 步（节距）：微调滑杆，使竖向明暗条纹与垂直绿线平行。\n"
        @"5. 第 3 步（相位）：微调 3D 长颈鹿至立体清晰、无重影后点击保存（加减按钮可做正负 1 步微调）。";
    body.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    body.font = [UIFont systemFontOfSize:13];
    body.numberOfLines = 0;
    [st addArrangedSubview:body];

    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 12;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *cancelB = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancelB setTitle:@"返回" forState:UIControlStateNormal];
    [cancelB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancelB.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    cancelB.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    cancelB.layer.cornerRadius = 10;
    [cancelB.heightAnchor constraintEqualToConstant:44].active = YES;
    [cancelB addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];

    UIButton *startB = [UIButton buttonWithType:UIButtonTypeSystem];
    [startB setTitle:@"开始手动校准" forState:UIControlStateNormal];
    [startB setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    startB.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    startB.backgroundColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    startB.layer.cornerRadius = 10;
    [startB.heightAnchor constraintEqualToConstant:44].active = YES;
    [startB addTarget:self action:@selector(onDismissNotice) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:cancelB];
    [btnRow addArrangedSubview:startB];
    [st addArrangedSubview:btnRow];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.noticeOverlay.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.noticeOverlay.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToConstant:520],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.noticeOverlay.leadingAnchor constant:28],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.noticeOverlay.trailingAnchor constant:-28],
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:18],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-18],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
    ]];
}

- (void)onDismissNotice {
    self.noticeOverlay.hidden = YES;
    L3DRequestLandscapeGeometryForVC(self);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect vb = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    BOOL isNativeLandscape = (vb.size.width > vb.size.height);
    CGFloat W, H;
    CGFloat hudSafeLeft, hudSafeRight, hudSafeTop, hudSafeBottom;
    if (isNativeLandscape) {
        self.hudContainer.transform = CGAffineTransformIdentity;
        self.hudContainer.frame = vb;
        W = vb.size.width;
        H = vb.size.height;
        hudSafeLeft   = MAX(24.0, safe.left + 10.0);
        hudSafeRight  = MAX(24.0, safe.right + 10.0);
        hudSafeTop    = MAX(12.0, safe.top + 8.0);
        hudSafeBottom = MAX(14.0, safe.bottom + 8.0);
    } else {
        // Host locked portrait -> rotate HUD +90 deg CW:
        // physical top (front camera) -> HUD LEFT, physical bottom -> HUD RIGHT
        W = vb.size.height;
        H = vb.size.width;
        self.hudContainer.transform = CGAffineTransformIdentity;
        self.hudContainer.bounds = CGRectMake(0, 0, W, H);
        self.hudContainer.center = CGPointMake(CGRectGetMidX(vb), CGRectGetMidY(vb));
        self.hudContainer.transform = CGAffineTransformMakeRotation(M_PI_2);
        hudSafeLeft   = MAX(24.0, safe.top + 10.0);
        hudSafeRight  = MAX(24.0, safe.bottom + 10.0);
        hudSafeTop    = MAX(12.0, safe.right + 8.0);
        hudSafeBottom = MAX(14.0, safe.left + 8.0);
    }

    UIInterfaceOrientation sceneOri = UIInterfaceOrientationLandscapeRight;
    if (@available(iOS 13.0, *)) {
        UIInterfaceOrientation cur = self.view.window.windowScene.interfaceOrientation;
        if (cur != UIInterfaceOrientationUnknown) {
            sceneOri = cur;
        }
    }
    // Always place the vertical adjustment slider AWAY from the front camera:
    // - Normal landscape (LandscapeRight, camera on LEFT) & portrait-rotated fallback -> slider on RIGHT
    // - Reverse landscape (LandscapeLeft, camera on RIGHT) -> slider on LEFT
    BOOL cameraOnRight = (isNativeLandscape && sceneOri == UIInterfaceOrientationLandscapeLeft);
    BOOL sliderOnRight = !cameraOnRight;

    self.guideLineV1.frame = CGRectMake(round(W * 0.32), 0, 1.5, H);
    self.guideLineV2.frame = CGRectMake(round(W * 0.68), 0, 1.5, H);
    self.guideLineH.frame  = CGRectMake(0, round(H * 0.50), W, 1.5);

    CGFloat topY = hudSafeTop;
    CGFloat topH = 36.0;
    CGFloat backW = 68.0, eyeW = 112.0, paramW = 158.0;
    self.backBtn.frame = CGRectMake(hudSafeLeft, topY, backW, topH);
    self.eyeDistLabel.frame = CGRectMake(hudSafeLeft + backW + 8.0, topY, eyeW, topH);
    self.paramLabel.frame = CGRectMake(W - hudSafeRight - paramW, topY, paramW, topH);
    CGFloat hintX = hudSafeLeft + backW + eyeW + 16.0;
    CGFloat hintMaxW = (W - hudSafeRight - paramW - 8.0) - hintX;
    self.hintLabel.frame = CGRectMake(hintX, topY, MAX(140.0, hintMaxW), topH);

    CGFloat ctrlSize = 44.0;
    CGFloat sliderX = sliderOnRight
        ? (W - MAX(44.0, hudSafeRight + ctrlSize * 0.5))
        : MAX(44.0, hudSafeLeft + ctrlSize * 0.5);
    CGFloat minusY = topY + topH + 12.0;
    CGFloat plusY = H - hudSafeBottom - ctrlSize;
    self.minusBtn.frame = CGRectMake(round(sliderX - ctrlSize * 0.5), minusY, ctrlSize, ctrlSize);
    self.plusBtn.frame  = CGRectMake(round(sliderX - ctrlSize * 0.5), plusY, ctrlSize, ctrlSize);

    CGFloat sliderGap = 10.0;
    CGFloat sliderTop = minusY + ctrlSize + sliderGap;
    CGFloat sliderBottom = plusY - sliderGap;
    CGFloat sliderLen = MAX(100.0, sliderBottom - sliderTop);
    self.verticalSlider.bounds = CGRectMake(0, 0, sliderLen, 36.0);
    self.verticalSlider.center = CGPointMake(sliderX, (sliderTop + sliderBottom) * 0.5);

    // Place bottom action buttons on the side opposite the slider so they never collide with +/- buttons
    CGFloat btnW = 78.0, resetW = 68.0, btnH = 44.0, gap = 10.0;
    CGFloat btnY = H - hudSafeBottom - btnH;
    if (sliderOnRight) {
        CGFloat x0 = hudSafeLeft;
        self.resetStepBtn.frame = CGRectMake(x0, btnY, resetW, btnH);
        self.prevBtn.frame      = CGRectMake(x0 + resetW + gap, btnY, btnW, btnH);
        self.nextBtn.frame      = CGRectMake(x0 + resetW + gap + btnW + gap, btnY, btnW, btnH);
        self.saveBtn.frame      = self.nextBtn.frame;
    } else {
        CGFloat rightEdge = W - hudSafeRight;
        self.nextBtn.frame      = CGRectMake(rightEdge - btnW, btnY, btnW, btnH);
        self.saveBtn.frame      = self.nextBtn.frame;
        self.prevBtn.frame      = CGRectMake(rightEdge - btnW * 2 - gap, btnY, btnW, btnH);
        self.resetStepBtn.frame = CGRectMake(rightEdge - btnW * 2 - resetW - gap * 2, btnY, resetW, btnH);
    }
}

- (void)refreshEyeDistance {
    int st = self.calibEyeStatus;
    if (st > 0) {
        self.eyeDistLabel.text = [NSString stringWithFormat:@"人眼 %dmm", st];
    } else {
        self.eyeDistLabel.text = @"请正视屏幕";
    }
}

- (void)updateParamLabel {
    double v = self.verticalSlider.value;
    double rot = 0.0, mov = 0.0;
    [self.calibLock lock];
    if (self.calibApi) {
        if ([self.calibApi respondsToSelector:@selector(getUserRotate)]) rot = [self.calibApi getUserRotate];
        if ([self.calibApi respondsToSelector:@selector(getUserMove)]) mov = [self.calibApi getUserMove];
    }
    [self.calibLock unlock];

    if (self.step == 1) {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Rot:%.4f", v, rot];
    } else if (self.step == 2) {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f CotFix", v];
    } else {
        self.paramLabel.text = [NSString stringWithFormat:@"滑:%+.0f Mov:%.3f", v, mov];
    }
}

- (void)enterStep:(NSInteger)step {
    self.step = step;
    self.verticalSlider.value = 0.0f;

    [self.calibLock lock];
    if (self.calibApi && [self.calibApi respondsToSelector:@selector(handAdjust:)]) {
        int mode = (step == 1) ? 1 : ((step == 2) ? 2 : 0);
        [self.calibApi handAdjust:mode];
    }
    // Sync slider zero-baseline AFTER handAdjust: (handAdjust:1 resets rotate/move/wpFix/dFix to 0!)
    if (self.calibApi) {
        if (step == 1) {
            self.didAdjustCotFix = NO;
            self.initLcdRotate = [self.calibApi respondsToSelector:@selector(getUserRotate)] ? [self.calibApi getUserRotate] : 0.0;
            double stepVal = [self.calibApi respondsToSelector:@selector(getUserRotateStep)] ? [self.calibApi getUserRotateStep] : 0.01;
            self.userRotateStepVal = (stepVal > 0.0) ? stepVal : 0.01;
        } else if (step == 2) {
            self.didAdjustCotFix = NO;
            double cotStep = [self.calibApi respondsToSelector:@selector(getHandADCotFix)] ? [self.calibApi getHandADCotFix] : 0.0001;
            self.handADCotFixStepVal = (cotStep != 0.0) ? cotStep : 0.0001;
        } else {
            self.initLcdMove = [self.calibApi respondsToSelector:@selector(getUserMove)] ? [self.calibApi getUserMove] : 0.0;
        }
    }
    self.mixParamsValid = NO;
    [self.calibLock unlock];

    if (step == 1) {
        self.currentTexture = [self loadOfficialHandAdjustTexture];
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = NO;
        self.prevBtn.hidden = YES;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 1/3 步：拖动滑杆，使红色水平线连续对齐并与绿线平行";
    } else if (step == 2) {
        self.currentTexture = [self loadOfficialHandAdjustTexture];
        self.guideLineV1.hidden = NO;
        self.guideLineV2.hidden = NO;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = NO;
        self.saveBtn.hidden = YES;
        self.hintLabel.text = @"第 2/3 步：微调滑杆，使竖向明暗条纹与垂直绿线平行";
    } else {
        self.currentTexture = self.giraffeTexture;
        self.guideLineV1.hidden = YES;
        self.guideLineV2.hidden = YES;
        self.guideLineH.hidden = YES;
        self.prevBtn.hidden = NO;
        self.nextBtn.hidden = YES;
        self.saveBtn.hidden = NO;
        self.hintLabel.text = @"第 3/3 步：微调滑杆至 3D 长颈鹿清晰无重影，点击保存";
    }
    [self updateParamLabel];
}

- (void)applySliderValue {
    double rate = (double)self.verticalSlider.value;
    [self.calibLock lock];
    if (self.calibApi) {
        if (self.step == 1) {
            if ([self.calibApi respondsToSelector:@selector(setUserRotate:)]) {
                [self.calibApi setUserRotate:(self.initLcdRotate + rate * self.userRotateStepVal * 3.0)];
            }
        } else if (self.step == 2) {
            if ([self.calibApi respondsToSelector:@selector(setHandADCotFix:)]) {
                [self.calibApi setHandADCotFix:(rate * self.handADCotFixStepVal)];
                self.didAdjustCotFix = (fabs(rate) > 0.001);
            }
        } else {
            if ([self.calibApi respondsToSelector:@selector(setUserMove:)]) {
                [self.calibApi setUserMove:(self.initLcdMove + rate * 0.03)];
            }
        }
    }
    [self.calibLock unlock];
    [self updateParamLabel];
}

- (void)onSliderChanged { [self applySliderValue]; }
- (void)onResetStep {
    if (self.isSaving || self.isFoldingCotFix) return;
    self.verticalSlider.value = 0.0f;
    [self applySliderValue];
}
- (void)onSliderDec {
    if (self.isSaving || self.isFoldingCotFix) return;
    self.verticalSlider.value = MAX(self.verticalSlider.minimumValue, self.verticalSlider.value - 1.0f);
    [self applySliderValue];
}
- (void)onSliderInc {
    if (self.isSaving || self.isFoldingCotFix) return;
    self.verticalSlider.value = MIN(self.verticalSlider.maximumValue, self.verticalSlider.value + 1.0f);
    [self applySliderValue];
}
- (void)onPrev {
    if (self.isSaving || self.isFoldingCotFix) return;
    if (self.step > 1) [self enterStep:self.step - 1];
}
- (void)onNext {
    if (self.isSaving || self.isFoldingCotFix) return;
    if (self.step == 2 && self.didAdjustCotFix) {
        // Fold Step 2 cotFix into wpFix & rotate BEFORE Step 3 so Step 3 giraffe shows the exact final pitch/angle
        // and final setSave() does NOT apply handADSave's +AtAdjustMvNew (+0.10) phase shift!
        self.isFoldingCotFix = YES;
        self.nextBtn.enabled = NO;
        self.prevBtn.enabled = NO;
        self.hintLabel.text = @"正在应用节距微调...";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self.calibLock lock];
            if (self.calibApi && [self.calibApi respondsToSelector:@selector(handADSave)]) {
                [self.calibApi handADSave];
            }
            [self.calibLock unlock];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.didAdjustCotFix = NO;
                self.isFoldingCotFix = NO;
                self.nextBtn.enabled = YES;
                self.prevBtn.enabled = YES;
                [self enterStep:3];
            });
        });
        return;
    }
    if (self.step < 3) [self enterStep:self.step + 1];
}
- (void)onSave {
    if (self.isSaving || self.isFoldingCotFix) return;
    self.isSaving = YES;
    self.saveBtn.enabled = NO;
    self.prevBtn.enabled = NO;
    self.resetStepBtn.enabled = NO;
    self.backBtn.enabled = NO;
    self.verticalSlider.enabled = NO;
    self.hintLabel.text = @"正在保存并同步校准参数...";

    double savedRot = 0.0, savedMov = 0.0;
    [self.calibLock lock];
    if (self.calibApi) {
        if ([self.calibApi respondsToSelector:@selector(getUserRotate)]) savedRot = [self.calibApi getUserRotate];
        if ([self.calibApi respondsToSelector:@selector(getUserMove)]) savedMov = [self.calibApi getUserMove];
        if ([self.calibApi respondsToSelector:@selector(handAdjust:)]) [self.calibApi handAdjust:0];
        // Match official TDHandAdjustVCV2.didSaveAction: call ONLY setSave (never handADSave after Step 3,
        // because handADSave adds AtAdjustMvNew=+0.10 which shifts phase by 36 degrees!).
        // Keep calibApi alive while setSave's internal dispatch_async SaveUserPara HTTP call finishes!
        if ([self.calibApi respondsToSelector:@selector(setSave)]) [self.calibApi setSave];
    }
    [self.calibLock unlock];
    L3DDiagLog(@"ManualCalib onSave triggered setSave (rot=%.6f mov=%.6f eye=%dmm)",
               savedRot, savedMov, self.calibEyeStatus);
    [[L3DEngine shared] saveSharedPreferences];
    // 保存后把 SDK 参数回灌成本地 showpara.json，再重建实例（独立注入与 LiveContainer 均适用）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[L3DEngine shared] persistCalibrationToLocalFiles];
    });

    __weak L3DManualCalibVC *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        L3DManualCalibVC *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf dismissViewControllerAnimated:YES completion:nil];
    });
}
- (void)onCancel {
    if (self.isSaving) return;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    [self.calibLock lock];
    self.mixParamsValid = NO;
    [self.calibLock unlock];
}

// 1:1 Official V3DMTKView(isManualCalibration:YES) Metal Draw Path:
// - Uses isolated self.calibApi (InitMetalWithDebug:uuid:)
// - ALWAYS outscaleType = 0 (满屏) so Step 1 red calibration line aligns 1:1 with lenticular pitch!
// - displaywidth = MAX(nativeBounds), displayHeight = MIN(nativeBounds), inTextureType = 1 (3D LR)
- (void)drawInMTKView:(MTKView *)view {
    id<MTLTexture> tex = self.currentTexture;
    if (!tex) return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd || !drawable.texture) return;

    int drawW = (int)drawable.texture.width;
    int drawH = (int)drawable.texture.height;
    if (drawW < 2 || drawH < 2) return;

    CGRect nb = [UIScreen mainScreen].nativeBounds;
    int maxSide = (int)round(MAX(nb.size.width, nb.size.height));
    int minSide = (int)round(MIN(nb.size.width, nb.size.height));
    int ori = (drawW >= drawH) ? 0 : 1; // Normal forced landscape => 0

    [self.calibLock lock];
    id<L3DMS3DApiProtocol> api = self.calibApi;
    if (!api) {
        [self.calibLock unlock];
        return;
    }

    if (!self.mixParamsValid || drawW != self.lastDrawW || drawH != self.lastDrawH || ori != self.lastOri) {
        [api setDrawable:nil renderPassDescriptor:nil];
        int mixRet = [api SetTextureMixParam:1
                                texturewidth:drawW
                               textureHeight:drawH
                              outTextureType:0
                                displaywidth:maxSide
                               displayHeight:minSide
                                outscaleType:0 // CRITICAL: official manual calibration ALWAYS uses 0 (满屏)!
                                 orientation:ori
                            colorPixelFormat:drawable.texture.pixelFormat];
        L3DDiagLog(@"ManualCalib SetTextureMixParam ret=%d step=%ld drw=%dx%d scr=%dx%d ori=%d outscale=0",
                   mixRet, (long)self.step, drawW, drawH, maxSide, minSide, ori);
        self.lastDrawW = drawW;
        self.lastDrawH = drawH;
        self.lastOri = ori;
        self.mixParamsValid = YES;
    }

    [api setDrawable:drawable renderPassDescriptor:rpd];
    [api RenderByTextureId:tex
             inTextureType:1
                     viewX:0
                     viewY:0
                     viewW:drawW
                     viewH:drawH];
    [api setDrawable:nil renderPassDescriptor:nil];
    [self.calibLock unlock];
}

@end

// ============================================================================
// MARK: - Factory Functions
// ============================================================================

UIViewController *L3DCreateAutoCalibrationVC(void) {
    return [[L3DAutoCalibVC alloc] init];
}

UIViewController *L3DCreateManualCalibrationVC(void) {
    return [[L3DManualCalibVC alloc] init];
}

@implementation L3DCalibrationVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
}
@end
