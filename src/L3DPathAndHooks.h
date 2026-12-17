#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Returns the directory containing Live3D.dylib (e.g. .../Documents/Tweaks/Live3D)
NSString *L3DGetTweakRootDir(void);

// Returns the directory containing Live3DResources (S3dapi.framework, v3dstar.metallib, models, adjust images)
NSString *L3DGetResourceDir(void);

// Returns the config directory (LiveContainer 全局共享 / 独立注入时为 App 沙盒 Documents/Live3DConfig)
NSString *L3DGetSharedConfigDir(void);

// YES 表示运行在 LiveContainer 容器内，NO 表示 dylib 被直接注入到宿主 App
BOOL L3DIsRunningInLiveContainer(void);

// Dynamically loads S3dapi.framework/S3dapi with RTLD_LAZY | RTLD_LOCAL and installs
// NSBundle + S3DUtil + BundleID spoof hooks. Returns YES if S3dapi is ready.
BOOL L3DLoadS3DApiAndInstallResourceHooks(void);

// Returns the runtime Class object for MS3DApi (or nil if not loaded)
Class _Nullable L3DGetMS3DApiClass(void);

// Returns the runtime Class object for S3DUtil (or nil if not loaded)
Class _Nullable L3DGetS3DUtilClass(void);

// Thread-local flag to spoof CFBundleIdentifier -> @"com.vstar3d.ddd" while S3dapi initializes
void L3DSetSpoofBundleIDOnCurrentThread(BOOL spoof);

// Helper to resolve a file inside Live3DResources (or TDBundle.bundle)
NSString * _Nullable L3DPathForResourceFile(NSString *filename);

// Appends a diagnostic log line to Live3DConfig/live3d_diag.log (readable over USB!)
void L3DDiagLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

NS_ASSUME_NONNULL_END
