#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Exact official 3DFan S3dapi inTextureType enum (verified from Runner + VRInput disassembly)
typedef NS_ENUM(NSInteger, L3DSourceFormat) {
    L3DSourceFormat2D       = 0, // 2D片源 (AI 2D->3D)
    L3DSourceFormatLR       = 1, // 3D 左右 (SBS)
    L3DSourceFormatTB       = 2, // 3D 上下 (TB)
    L3DSourceFormatVR180TB  = 4, // VR 180° 上下
    L3DSourceFormatVR180LR  = 5, // VR 180° 左右
    L3DSourceFormatVR360TB  = 6, // VR 360° 上下
    L3DSourceFormatVR360LR  = 7, // VR 360° 左右
};

// Matches official 3DFan display toggle (2D passthrough vs 3D interlace)
typedef NS_ENUM(NSInteger, L3DDisplayFormat) {
    L3DDisplayFormat2D = 0, // 2D 原画 (关闭3D叠加)
    L3DDisplayFormat3D = 1, // 3D 合成 (裸眼3D交织)
};

// Exact official 3DFan TDSettingView + MS3DApi outscaleType enum:
// 0 = 满屏 (k_full -> SetDisplayMode(0))
// 1 = 标准 (k_standard -> SetDisplayMode(2))
// 2 = 3D全宽 (k_full_width -> SetDisplayMode(3))
typedef NS_ENUM(NSInteger, L3DScaleMode) {
    L3DScaleModeFill      = 0, // 满屏
    L3DScaleModeStandard  = 1, // 标准 (默认，保持纵横比)
    L3DScaleModeFullWidth = 2, // 3D 全宽
};

extern NSNotificationName const L3DEngineStateDidChangeNotification;
extern NSNotificationName const L3DEngineEyeStatusDidChangeNotification;

// Thread-safe physical screen orientation query (uses UIWindowScene.interfaceOrientation cache)
BOOL L3DCurrentScreenIsLandscape(CGFloat fallbackW, CGFloat fallbackH);
void L3DRefreshCachedScreenOrientation(void);

@interface L3DEngine : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) L3DDisplayFormat displayFormat;
@property (nonatomic, assign) L3DSourceFormat sourceFormat;
@property (nonatomic, assign) L3DScaleMode scaleMode;
@property (nonatomic, assign) BOOL swapEyes;             // 左右眼交换 (GPU硬件Blit零延迟交换左右/上下半幅)
@property (nonatomic, assign) BOOL autoStopWhenNoSurface;// 无可合成画面时自动关闭3D合成（默认关闭=保持合成）
@property (nonatomic, assign) BOOL eyeTrackingEnabled;
@property (nonatomic, assign) BOOL showEyeDistance;
@property (nonatomic, assign) BOOL showEyeDistanceAlert;
@property (nonatomic, assign) BOOL plusModeEnabled;    // 官方3D效果增强（子像素交织）；参数缺失时会偏绿，可关闭
@property (nonatomic, assign) float aiDepthStrength;     // AI 2D->3D 深度强度调节 (0.5 ~ 5.0)
// 亮度补偿（伽马提亮，1.0 ~ 2.0，1.0 = 关闭，默认 1.25）：
// 交织后部分子像素被判黑，整屏发光量低于 2D。这里用 y = x^(1/gain) 抬中间调，
// 白点严格保持 1.0，所以不会像线性乘法那样把高光推爆（泛白）。
@property (nonatomic, assign) float brightnessGain;
// 3D 合成时把 iPhone 屏幕亮度抬到 screenBrightnessTarget（退出 3D / 退到后台自动恢复宿主亮度）。
// 这才是“暗”的正确补偿：光栅只点亮部分子像素，暗屏下环境反射盖过画面 -> 发灰偏色。
@property (nonatomic, assign) BOOL screenBrightnessBoost;      // 默认 YES
@property (nonatomic, assign) float screenBrightnessTarget;    // 0.5 ~ 1.0，默认 1.0
// 控制面板是否盖在上面（Alert 级独立窗口）。为 YES 时把合成帧率降到 ~15Hz：
// 面板遮挡会降低图层合成优先级，CAMetalLayer 拿不到 drawable 时空转会表现为画面卡顿。
@property (nonatomic, assign) BOOL uiPanelVisible;

// When YES, normal app video/game hooks pause S3dapi rendering so calibration has exclusive access
@property (nonatomic, assign) BOOL isCalibrating;

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL hasSynthesizableSurface;
@property (nonatomic, readonly) BOOL isS3DReady;
@property (nonatomic, readonly) BOOL isCalibrated;
@property (nonatomic, readonly) int initReturnCode;
@property (nonatomic, readonly) int eyeTrackStatus; // <=0 not locked, >0 distance in mm
@property (nonatomic, readonly) float renderFPS;
@property (nonatomic, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, readonly, copy) NSString *lastRenderBackend;
@property (nonatomic, readonly, copy) NSString *ai2D3DStatusString;
@property (nonatomic, readonly) NSUInteger renderedFrameCount;
@property (nonatomic, readonly) int lastInputWidth;
@property (nonatomic, readonly) int lastInputHeight;

+ (NSString *)nameForSourceFormat:(L3DSourceFormat)fmt;
- (BOOL)isPanoramaFormat;

- (BOOL)ensureInitializedWithDevice:(id<MTLDevice>)device;
- (void)reloadAfterCalibrationSync;
- (void)applyPlusModeSetting;
// 校准完成后导出 SDK 参数并回灌，让 SDK 自己写出本地 showpara.json + Keychain UUID
- (void)persistCalibrationToLocalFiles;
// 把参数字符串按官方结构写成 showpara.json（SDK 自身写盘失效时的兜底）
- (BOOL)writeCalibrationFileFromParamsString:(NSString *)params;
- (nullable NSString *)readUUIDFromLocalConfig;
// 从「使用者自己放置」的文件导入校准参数（showpara.json / showpara.import.json），
// 覆盖当前配置目录里的参数，原文件备份为 showpara.prev.json，然后重建引擎。
// 注意：校准值与“机型 + 贴膜”一一对应，因此这里绝不内置任何默认数值，
// 否则会把他人的校准当成通用默认值发出去。
- (BOOL)restoreBundledCalibration;

// Called by Video/Metal/PtCore hooks whenever a synthesizable video or 3D surface is active
- (void)noteSynthesizableSurfaceActivity;

// Attempts to enable 3D synthesis; returns NO if no synthesizable UI surface is currently detected
- (BOOL)tryEnable3DSynthesis;

// Safely turns OFF 3D synthesis, stops eye tracking, hides overlays, and drains all render/decode queues
// before launching Auto/Manual calibration (prevents crashes when opening calibration while 3D is active).
- (void)stopSynthesisAndDrainWithCompletion:(void (^)(void))completion;

// Updates AI depth strength without writing disk on every drag tick (call saveSharedPreferences on touch up)
- (void)setAiDepthStrength:(float)aiDepthStrength persist:(BOOL)persist;
// Updates output brightness gain without writing disk on every drag tick
- (void)setBrightnessGain:(float)brightnessGain persist:(BOOL)persist;
- (void)updateEyeTrackingState;
void L3DSetCalibrationIdleTimerOverride(BOOL active, BOOL * _Nullable outSavedHostState);

// Render an input BGRA8Unorm MTLTexture into a CAMetalDrawable using verified 1:1 V3DMTKView params:
// - displaywidth/displayHeight = ALWAYS MAX/MIN of nativeBounds (NEVER swapped in portrait!)
// - texturewidth/textureHeight = drawable.texture.width/height
// - Automatically busts S3dapi's portrait/landscape vertex-buffer cache bug on orientation change
// - Automatically attaches Depth32Float_Stencil8 if missing on renderPassDescriptor
// - Automatically performs GPU hardware left/right (or top/bottom) eye swap when swapEyes == YES
- (BOOL)renderTexture:(id<MTLTexture>)inputTexture
           toDrawable:(id<CAMetalDrawable>)drawable
 renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
           viewRectPx:(CGRect)viewRectPx
          isLandscape:(BOOL)isLandscape
       overrideSource:(L3DSourceFormat)sourceFmt
         forCalibMode:(BOOL)forCalibMode
              backend:(NSString *)backendName;

// VR Panorama & Screenshot & Optical Report
- (void)operatePanoramaRatioX:(float)rx ratioY:(float)ry fov:(float)fov;
- (nullable UIImage *)capture3DScreenshot;
- (NSString *)opticalParamsReport;

// Official Manual Calibration V2 (matching TDHandAdjustVCV2)
- (void)beginManualAdjustStep:(int)step; // 1=step1 stripes, 2=step2 fine stripes, 0=step3/normal
- (nullable id<MTLTexture>)createHandAdjustTextureWithPath:(NSString *)imagePath device:(id<MTLDevice>)device;
- (double)userRotate;
- (double)userRotateStep;
- (void)setUserRotate:(double)val;
- (double)handADCotFix;
- (void)setHandADCotFix:(double)val;
- (double)userMove;
- (void)setUserMove:(double)val;
- (void)saveCalibration;
- (void)resetCalibration;

// Official Auto Calibration (AJAtViewController 1:1)
- (int)autoAdjustInitWithView:(UIView *)containerView;
- (int)autoAdjustProcessImage:(UIImage *)cameraImage;

// 3DFan parameter sync
- (BOOL)apply3DFanParamsString:(NSString *)paramsStr;
- (nullable NSString *)exportCurrentParamsString;
- (BOOL)trySyncFromCloudOrLocal;

- (void)saveSharedPreferences;
- (void)reloadSharedPreferences;

@end

NS_ASSUME_NONNULL_END
