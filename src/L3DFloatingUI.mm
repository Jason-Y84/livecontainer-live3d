#import "L3DFloatingUI.h"
#import "L3DEngine.h"
#import "L3DCalibrationVC.h"
#import "L3DConnectSync.h"
#import "L3DPathAndHooks.h"

// ============================================================================
// MARK: - Pass-through Overlay Window (Non-blocking for Moonlight / App Touch)
// ============================================================================

@interface L3DOverlayRootVC : UIViewController
@property (nonatomic, weak) UIView *pillView;
@property (nonatomic, copy, nullable) void (^onLayoutUpdatedBlock)(void);
@property (nonatomic, strong) UILabel *eyeDistPill;
@property (nonatomic, strong) UILabel *eyeAlertBanner;
@end

@implementation L3DOverlayRootVC

// Tell third-party analytics swizzlers (e.g. com.zj.live3d SA_AutoTrackSwizzle) to ignore our overlay VC!
- (BOOL)sa_autoTrackPageIgnored {
    return YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    // Non-interactive top-right eye distance indicator (official k_show_eye_distance)
    self.eyeDistPill = [[UILabel alloc] init];
    self.eyeDistPill.userInteractionEnabled = NO;
    self.eyeDistPill.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.72];
    self.eyeDistPill.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.eyeDistPill.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    self.eyeDistPill.textAlignment = NSTextAlignmentCenter;
    self.eyeDistPill.layer.cornerRadius = 11;
    self.eyeDistPill.layer.borderWidth = 0.8;
    self.eyeDistPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.eyeDistPill.clipsToBounds = YES;
    self.eyeDistPill.hidden = YES;
    [self.view addSubview:self.eyeDistPill];

    // Non-interactive top-center close distance warning (<300mm, official k_warning_distance)
    self.eyeAlertBanner = [[UILabel alloc] init];
    self.eyeAlertBanner.userInteractionEnabled = NO;
    self.eyeAlertBanner.text = @"观看距离过近，请保持 300mm 以上";
    self.eyeAlertBanner.backgroundColor = [UIColor colorWithRed:0.78 green:0.18 blue:0.18 alpha:0.88];
    self.eyeAlertBanner.textColor = [UIColor whiteColor];
    self.eyeAlertBanner.font = [UIFont boldSystemFontOfSize:12];
    self.eyeAlertBanner.textAlignment = NSTextAlignmentCenter;
    self.eyeAlertBanner.layer.cornerRadius = 12;
    self.eyeAlertBanner.clipsToBounds = YES;
    self.eyeAlertBanner.hidden = YES;
    [self.view addSubview:self.eyeAlertBanner];
}

- (BOOL)prefersStatusBarHidden {
    return NO;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *cur = self.presentedViewController;
    while (cur.presentedViewController) {
        cur = cur.presentedViewController;
    }
    if (cur) {
        return [cur supportedInterfaceOrientations];
    }
    return UIInterfaceOrientationMaskAll;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak L3DOverlayRootVC *weakSelf = self;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        L3DRefreshCachedScreenOrientation();
        if (weakSelf.onLayoutUpdatedBlock) {
            weakSelf.onLayoutUpdatedBlock();
        }
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    L3DRefreshCachedScreenOrientation();
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;

    if (self.onLayoutUpdatedBlock) {
        self.onLayoutUpdatedBlock();
    }

    CGFloat topY = MAX(10.0, safe.top + 6.0);
    self.eyeDistPill.frame = CGRectMake(b.size.width - MAX(14.0, safe.right + 10.0) - 82.0, topY, 82.0, 22.0);
    self.eyeAlertBanner.frame = CGRectMake(round((b.size.width - 236.0) * 0.5), topY, 236.0, 26.0);
}

@end

@interface L3DOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *interactiveView;
@end

@implementation L3DOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    if (self.interactiveView && !self.interactiveView.hidden && self.interactiveView.alpha > 0.01) {
        CGPoint localPt = [self convertPoint:point toView:self.interactiveView];
        if ([self.interactiveView pointInside:localPt withEvent:event]) {
            UIView *hit = [self.interactiveView hitTest:localPt withEvent:event];
            return hit ?: self.interactiveView;
        }
    }
    return nil;
}

@end

// ============================================================================
// MARK: - Clean Official 3D Settings Drawer (Landscape Right-Drawer / Portrait Sheet)
// ============================================================================

@interface L3DControlSheetVC : UIViewController
@property (nonatomic, strong) UIView *backdropView;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *landscapeConstraints;
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *portraitConstraints;

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *orientationWarnLabel;
@property (nonatomic, strong) UISegmentedControl *displaySeg;
@property (nonatomic, strong) NSMutableArray<UIButton *> *sourceButtons;
@property (nonatomic, strong) UISegmentedControl *scaleSeg;
@property (nonatomic, strong) UISwitch *swapEyesSwitch;
@property (nonatomic, strong) UISwitch *autoStopSwitch;
@property (nonatomic, strong) UILabel *depthStrengthLabel;
@property (nonatomic, strong) UISlider *depthStrengthSlider;
@property (nonatomic, strong) UILabel *brightnessLabel;
@property (nonatomic, strong) UISlider *brightnessSlider;
@property (nonatomic, strong) UISwitch *screenBrightSwitch;
@property (nonatomic, strong) UILabel *screenBrightLabel;
@property (nonatomic, strong) UISlider *screenBrightSlider;
@property (nonatomic, strong) UISwitch *eyeTrackSwitch;
@property (nonatomic, strong) UISwitch *eyeDistSwitch;
@property (nonatomic, strong) UISwitch *eyeAlertSwitch;
@property (nonatomic, strong) UISwitch *plusSwitch;
@property (nonatomic, strong, nullable) NSTimer *statusTimer;
@property (nonatomic, assign) BOOL isLaunchingCalib;
@property (nonatomic, copy, nullable) void (^onHidePillBlock)(void);
@property (nonatomic, copy, nullable) void (^onDismissBlock)(void);
@end

@implementation L3DControlSheetVC

- (instancetype)init {
    self = [super init];
    if (self) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _sourceButtons = [NSMutableArray array];
    }
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }

- (BOOL)sa_autoTrackPageIgnored { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    // Dimmed tap-outside backdrop (keeps live video visible on the left!)
    self.backdropView = [[UIView alloc] init];
    self.backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
    self.backdropView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.backdropView];
    [NSLayoutConstraint activateConstraints:@[
        [self.backdropView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.backdropView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.backdropView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.backdropView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onClose)];
    [self.backdropView addGestureRecognizer:bgTap];

    // Drawer panel
    self.panelView = [[UIView alloc] init];
    self.panelView.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.10 alpha:0.96];
    self.panelView.layer.cornerRadius = 18;
    self.panelView.layer.borderWidth = 1.0;
    self.panelView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    self.panelView.clipsToBounds = YES;
    self.panelView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.panelView];

    self.landscapeConstraints = @[
        [self.panelView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.panelView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
        [self.panelView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-8],
        [self.panelView.widthAnchor constraintEqualToConstant:356],
    ];
    self.portraitConstraints = @[
        [self.panelView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:10],
        [self.panelView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10],
        [self.panelView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [self.panelView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor multiplier:0.78],
    ];

    // Header
    UIView *header = [[UIView alloc] init];
    header.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:header];

    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = @"Live3D 控制台";
    titleLbl.textColor = [UIColor whiteColor];
    titleLbl.font = [UIFont boldSystemFontOfSize:16];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:titleLbl];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeBtn setTitle:@"完成" forState:UIControlStateNormal];
    [closeBtn setTitleColor:[UIColor colorWithRed:0.25 green:0.85 blue:0.98 alpha:1.0] forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:closeBtn];

    // ScrollView
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.showsVerticalScrollIndicator = YES;
    self.scrollView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panelView addSubview:self.scrollView];

    self.contentStack = [[UIStackView alloc] init];
    self.contentStack.axis = UILayoutConstraintAxisVertical;
    self.contentStack.spacing = 12;
    self.contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.contentStack];

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.panelView.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:self.panelView.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:self.panelView.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:48],

        [titleLbl.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [titleLbl.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeBtn.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-14],
        [closeBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeBtn.heightAnchor constraintEqualToConstant:40],

        [self.scrollView.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.panelView.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.panelView.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.panelView.bottomAnchor],

        [self.contentStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:12],
        [self.contentStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20],
        [self.contentStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:14],
        [self.contentStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-14],
    ]];

    [self buildControls];
    [self syncFromEngine];
    [self updateOrientationLayout];
    [self refreshStatus];

    self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
                                                        target:self
                                                      selector:@selector(refreshStatus)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 面板是 Alert 级别的独立窗口，会整体盖住宿主窗口。被遮挡期间系统会降低合成优先级，
    // 我们的 CAMetalLayer 更难拿到 drawable，若仍按解码帧全速驱动就会不断空转+丢帧，
    // 表现就是“面板打开时后面的画面一卡一卡”。这里通知引擎把合成降到 ~15Hz。
    [L3DEngine shared].uiPanelVisible = YES;
    // 从校准等全屏页面返回时 viewWillDisappear 已停掉定时器，这里恢复，否则「校准」状态会一直停在旧值
    [self refreshStatus];
    if (!self.statusTimer) {
        self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
                                                            target:self
                                                          selector:@selector(refreshStatus)
                                                          userInfo:nil
                                                           repeats:YES];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [L3DEngine shared].uiPanelVisible = NO;
    [self.statusTimer invalidate];
    self.statusTimer = nil;
    if (self.isBeingDismissed && self.onDismissBlock) {
        self.onDismissBlock();
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateOrientationLayout];
}

- (void)updateOrientationLayout {
    BOOL isLandscape = (self.view.bounds.size.width > self.view.bounds.size.height);
    if (isLandscape) {
        [NSLayoutConstraint deactivateConstraints:self.portraitConstraints];
        [NSLayoutConstraint activateConstraints:self.landscapeConstraints];
    } else {
        [NSLayoutConstraint deactivateConstraints:self.landscapeConstraints];
        [NSLayoutConstraint activateConstraints:self.portraitConstraints];
    }
}

// MARK: - UI Builders

- (void)addSectionHeader:(NSString *)title {
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor colorWithRed:0.38 green:0.85 blue:0.98 alpha:1.0];
    l.font = [UIFont boldSystemFontOfSize:12];
    [self.contentStack addArrangedSubview:l];
}

- (UIView *)makeCardWithStack:(UIStackView **)outStack {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    card.layer.cornerRadius = 12;
    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];
    [self.contentStack addArrangedSubview:card];
    if (outStack) *outStack = st;
    return card;
}

- (UISegmentedControl *)addSegmentedTo:(UIStackView *)stack title:(NSString *)title items:(NSArray<NSString *> *)items action:(SEL)sel {
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentTintColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]} forState:UIControlStateSelected];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.80 alpha:1.0]} forState:UIControlStateNormal];
    [seg addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:l];
    [stack addArrangedSubview:seg];
    return seg;
}

- (UISwitch *)addSwitchTo:(UIStackView *)stack title:(NSString *)title subtitle:(nullable NSString *)sub action:(SEL)sel {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;

    UIStackView *labels = [[UIStackView alloc] init];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    UILabel *l = [[UILabel alloc] init];
    l.text = title;
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [labels addArrangedSubview:l];
    if (sub.length) {
        UILabel *sl = [[UILabel alloc] init];
        sl.text = sub;
        sl.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
        sl.font = [UIFont systemFontOfSize:11];
        sl.numberOfLines = 0;
        [labels addArrangedSubview:sl];
    }

    UISwitch *sw = [[UISwitch alloc] init];
    sw.onTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [sw addTarget:self action:sel forControlEvents:UIControlEventValueChanged];

    [row addArrangedSubview:labels];
    [row addArrangedSubview:sw];
    [stack addArrangedSubview:row];
    return sw;
}

- (UIButton *)makePillButton:(NSString *)title color:(UIColor *)color tag:(NSInteger)tag action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.backgroundColor = color;
    b.layer.cornerRadius = 8;
    b.tag = tag;
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    b.contentEdgeInsets = UIEdgeInsetsMake(8, 6, 8, 6);
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

// MARK: - Controls (Official User-Facing Controls + Left/Right Eye Swap)

- (void)buildControls {
    // 0. Live Status Card
    UIStackView *s0 = nil;
    [self makeCardWithStack:&s0];
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    self.statusLabel.numberOfLines = 0;
    [s0 addArrangedSubview:self.statusLabel];

    self.orientationWarnLabel = [[UILabel alloc] init];
    self.orientationWarnLabel.text = @"提示：当前横屏方向与光栅膜相反，请将手机旋转 180 度使前置镜头位于左侧。";
    self.orientationWarnLabel.font = [UIFont boldSystemFontOfSize:12];
    self.orientationWarnLabel.textColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
    self.orientationWarnLabel.numberOfLines = 0;
    self.orientationWarnLabel.hidden = YES;
    [s0 addArrangedSubview:self.orientationWarnLabel];

    // 1. Display, Source Formats, Scale Mode, Left/Right Eye Swap
    [self addSectionHeader:@"显示与片源格式"];
    UIStackView *s1 = nil;
    [self makeCardWithStack:&s1];

    self.displaySeg = [self addSegmentedTo:s1 title:@"显示模式" items:@[@"2D 原画", @"3D 合成"] action:@selector(onDisplayChanged:)];

    UILabel *srcLbl = [[UILabel alloc] init];
    srcLbl.text = @"片源格式";
    srcLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    srcLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [s1 addArrangedSubview:srcLbl];

    NSArray<NSArray<NSDictionary *> *> *rows = @[
        @[
            @{@"t": @"2D 转 3D", @"v": @(L3DSourceFormat2D)},
            @{@"t": @"3D 左右", @"v": @(L3DSourceFormatLR)},
            @{@"t": @"3D 上下", @"v": @(L3DSourceFormatTB)},
        ],
        @[
            @{@"t": @"VR 180 上下", @"v": @(L3DSourceFormatVR180TB)},
            @{@"t": @"VR 180 左右", @"v": @(L3DSourceFormatVR180LR)},
        ],
        @[
            @{@"t": @"VR 360 上下", @"v": @(L3DSourceFormatVR360TB)},
            @{@"t": @"VR 360 左右", @"v": @(L3DSourceFormatVR360LR)},
        ],
    ];
    for (NSArray<NSDictionary *> *r in rows) {
        UIStackView *h = [[UIStackView alloc] init];
        h.axis = UILayoutConstraintAxisHorizontal;
        h.spacing = 6;
        h.distribution = UIStackViewDistributionFillEqually;
        for (NSDictionary *item in r) {
            UIButton *b = [self makePillButton:item[@"t"]
                                         color:[UIColor colorWithWhite:1.0 alpha:0.12]
                                           tag:[item[@"v"] integerValue]
                                        action:@selector(onSourceBtnTap:)];
            [self.sourceButtons addObject:b];
            [h addArrangedSubview:b];
        }
        [s1 addArrangedSubview:h];
    }

    // Exact official order: 0=满屏, 1=标准, 2=3D全宽
    self.scaleSeg = [self addSegmentedTo:s1 title:@"画面比例" items:@[@"满屏", @"标准", @"3D 全宽"] action:@selector(onScaleChanged:)];
    self.swapEyesSwitch = [self addSwitchTo:s1 title:@"左右眼交换" subtitle:@"立体景深反转或交叉眼片源时开启" action:@selector(onSwapEyesChanged:)];
    self.autoStopSwitch = [self addSwitchTo:s1 title:@"无画面自动关闭 3D" subtitle:@"退出可合成画面后自动关闭合成（关闭则默认保持合成）" action:@selector(onAutoStopChanged:)];

    // AI 2D->3D Depth Strength slider (0.5 .. 5.0)
    UIStackView *dsHeader = [[UIStackView alloc] init];
    dsHeader.axis = UILayoutConstraintAxisHorizontal;
    dsHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *dsTitle = [[UILabel alloc] init];
    dsTitle.text = @"AI 深度强度";
    dsTitle.textColor = [UIColor whiteColor];
    dsTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.depthStrengthLabel = [[UILabel alloc] init];
    self.depthStrengthLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.depthStrengthLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.depthStrengthLabel.textAlignment = NSTextAlignmentRight;
    [dsHeader addArrangedSubview:dsTitle];
    [dsHeader addArrangedSubview:self.depthStrengthLabel];
    [s1 addArrangedSubview:dsHeader];

    self.depthStrengthSlider = [[UISlider alloc] init];
    self.depthStrengthSlider.minimumValue = 0.5f;
    self.depthStrengthSlider.maximumValue = 5.0f;
    self.depthStrengthSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.depthStrengthSlider addTarget:self action:@selector(onDepthStrengthChanged:) forControlEvents:UIControlEventValueChanged];
    [self.depthStrengthSlider addTarget:self action:@selector(onDepthStrengthCommit:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [s1 addArrangedSubview:self.depthStrengthSlider];

    // 输出亮度补偿：伽马提亮 (1.00 .. 2.00)，白点不变 => 不会泛白
    UIStackView *bgHeader = [[UIStackView alloc] init];
    bgHeader.axis = UILayoutConstraintAxisHorizontal;
    bgHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *bgTitle = [[UILabel alloc] init];
    bgTitle.text = @"亮度补偿（伽马提亮）";
    bgTitle.textColor = [UIColor whiteColor];
    bgTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.brightnessLabel = [[UILabel alloc] init];
    self.brightnessLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.brightnessLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.brightnessLabel.textAlignment = NSTextAlignmentRight;
    [bgHeader addArrangedSubview:bgTitle];
    [bgHeader addArrangedSubview:self.brightnessLabel];
    [s1 addArrangedSubview:bgHeader];

    self.brightnessSlider = [[UISlider alloc] init];
    self.brightnessSlider.minimumValue = 1.0f;
    self.brightnessSlider.maximumValue = 2.0f;
    self.brightnessSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.brightnessSlider addTarget:self action:@selector(onBrightnessChanged:) forControlEvents:UIControlEventValueChanged];
    [self.brightnessSlider addTarget:self action:@selector(onBrightnessCommit:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [s1 addArrangedSubview:self.brightnessSlider];

    // 屏幕亮度补偿（真正解决“暗”的手段）：3D 激活时把面板亮度抬到目标值，退出自动恢复
    self.screenBrightSwitch = [self addSwitchTo:s1
                                          title:@"3D 时提高屏幕亮度"
                                       subtitle:@"光栅只点亮部分子像素，暗屏下环境反射会盖过画面；抬面板亮度最有效且不泛白，退出 3D 自动恢复"
                                         action:@selector(onScreenBrightBoostChanged:)];

    UIStackView *sbHeader = [[UIStackView alloc] init];
    sbHeader.axis = UILayoutConstraintAxisHorizontal;
    sbHeader.alignment = UIStackViewAlignmentCenter;
    UILabel *sbTitle = [[UILabel alloc] init];
    sbTitle.text = @"目标屏幕亮度";
    sbTitle.textColor = [UIColor whiteColor];
    sbTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.screenBrightLabel = [[UILabel alloc] init];
    self.screenBrightLabel.textColor = [UIColor colorWithRed:0.35 green:0.88 blue:1.0 alpha:1.0];
    self.screenBrightLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    self.screenBrightLabel.textAlignment = NSTextAlignmentRight;
    [sbHeader addArrangedSubview:sbTitle];
    [sbHeader addArrangedSubview:self.screenBrightLabel];
    [s1 addArrangedSubview:sbHeader];

    self.screenBrightSlider = [[UISlider alloc] init];
    self.screenBrightSlider.minimumValue = 0.5f;
    self.screenBrightSlider.maximumValue = 1.0f;
    self.screenBrightSlider.minimumTrackTintColor = [UIColor colorWithRed:0.14 green:0.72 blue:0.86 alpha:1.0];
    [self.screenBrightSlider addTarget:self action:@selector(onScreenBrightTargetChanged:) forControlEvents:UIControlEventValueChanged];
    [s1 addArrangedSubview:self.screenBrightSlider];

    // 2. Eye Tracking Options
    [self addSectionHeader:@"人眼追踪"];
    UIStackView *s2 = nil;
    [self makeCardWithStack:&s2];
    self.eyeTrackSwitch = [self addSwitchTo:s2 title:@"人眼跟踪" subtitle:@"前置摄像头实时追踪双眼位置与距离" action:@selector(onEyeTrackChanged:)];
    self.eyeDistSwitch  = [self addSwitchTo:s2 title:@"显示人眼距离" subtitle:@"在屏幕右上角显示实时观看距离 (mm)" action:@selector(onEyeDistChanged:)];
    self.eyeAlertSwitch = [self addSwitchTo:s2 title:@"距离过近提醒" subtitle:@"观看距离小于 300mm 时显示提示条" action:@selector(onEyeAlertChanged:)];
    self.plusSwitch     = [self addSwitchTo:s2 title:@"Plus 子像素增强" subtitle:@"默认关闭：开启会整列关掉约 28% 的子像素，画面明显变暗（实测整屏亮度比 0.37→0.19）" action:@selector(onPlusChanged:)];

    // 3. Calibration & Parameter Sync
    [self addSectionHeader:@"光栅校准与全局参数"];
    UIStackView *s4 = nil;
    [self makeCardWithStack:&s4];

    UIStackView *calRow = [[UIStackView alloc] init];
    calRow.axis = UILayoutConstraintAxisHorizontal;
    calRow.spacing = 6;
    calRow.distribution = UIStackViewDistributionFillEqually;
    [calRow addArrangedSubview:[self makePillButton:@"自动校准" color:[UIColor systemIndigoColor] tag:0 action:@selector(onOpenAutoCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"手动校准" color:[UIColor systemBlueColor] tag:0 action:@selector(onOpenManualCalib)]];
    [calRow addArrangedSubview:[self makePillButton:@"3D饭同步" color:[UIColor systemTealColor] tag:0 action:@selector(onSync3DFan)]];
    [s4 addArrangedSubview:calRow];

    // 一键恢复包内自带的原厂校准（RoundW/BaseLcdCover/LcdCot 均为本机本膜实测值）。
    // 自动校准会把 showpara.json 覆盖成 SDK 内存里的参数，这条能随时切回来做 A/B。
    UIStackView *restoreRow = [[UIStackView alloc] init];
    restoreRow.axis = UILayoutConstraintAxisHorizontal;
    restoreRow.spacing = 6;
    restoreRow.distribution = UIStackViewDistributionFillEqually;
    [restoreRow addArrangedSubview:[self makePillButton:@"导入校准文件" color:[UIColor systemGreenColor] tag:0 action:@selector(onRestoreBundledCalib)]];
    [s4 addArrangedSubview:restoreRow];

    UIStackView *ioRow = [[UIStackView alloc] init];
    ioRow.axis = UILayoutConstraintAxisHorizontal;
    ioRow.spacing = 6;
    ioRow.distribution = UIStackViewDistributionFillEqually;
    [ioRow addArrangedSubview:[self makePillButton:@"复制参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onExportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"粘贴参数" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onImportParams)]];
    [ioRow addArrangedSubview:[self makePillButton:@"3D 截屏" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onScreenshot)]];
    [s4 addArrangedSubview:ioRow];

    UIStackView *labRow = [[UIStackView alloc] init];
    labRow.axis = UILayoutConstraintAxisHorizontal;
    labRow.spacing = 6;
    labRow.distribution = UIStackViewDistributionFillEqually;
    [labRow addArrangedSubview:[self makePillButton:@"光学参数报告" color:[UIColor colorWithWhite:1.0 alpha:0.14] tag:0 action:@selector(onShowOpticalReport)]];
    [labRow addArrangedSubview:[self makePillButton:@"重置校准" color:[UIColor colorWithRed:0.65 green:0.18 blue:0.20 alpha:0.9] tag:0 action:@selector(onResetCalib)]];
    [s4 addArrangedSubview:labRow];

    // 4. Floating Pill Visibility
    UIButton *hidePillBtn = [self makePillButton:@"隐藏悬浮球（三指双击呼出）"
                                           color:[UIColor colorWithWhite:1.0 alpha:0.10]
                                             tag:0
                                          action:@selector(onHidePill)];
    [self.contentStack addArrangedSubview:hidePillBtn];
}

- (void)syncFromEngine {
    L3DEngine *e = [L3DEngine shared];
    self.displaySeg.selectedSegmentIndex = (NSInteger)e.displayFormat;
    self.scaleSeg.selectedSegmentIndex = MAX(0, MIN(2, (NSInteger)e.scaleMode));
    self.swapEyesSwitch.on = e.swapEyes;
    self.autoStopSwitch.on = e.autoStopWhenNoSurface;
    self.depthStrengthSlider.value = MAX(0.5f, MIN(5.0f, e.aiDepthStrength));
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 5.0", self.depthStrengthSlider.value];
    self.brightnessSlider.value = MAX(1.0f, MIN(2.0f, e.brightnessGain));
    self.brightnessLabel.text = [NSString stringWithFormat:@"%.2fx", self.brightnessSlider.value];
    self.screenBrightSwitch.on = e.screenBrightnessBoost;
    self.screenBrightSlider.value = MAX(0.5f, MIN(1.0f, e.screenBrightnessTarget));
    self.screenBrightLabel.text = [NSString stringWithFormat:@"%.0f%%", self.screenBrightSlider.value * 100.0f];
    self.screenBrightSlider.enabled = e.screenBrightnessBoost;
    self.eyeTrackSwitch.on = e.eyeTrackingEnabled;
    self.eyeDistSwitch.on = e.showEyeDistance;
    self.eyeAlertSwitch.on = e.showEyeDistanceAlert;
    self.plusSwitch.on = e.plusModeEnabled;
    [self refreshSourceButtonHighlights];
}

- (void)refreshSourceButtonHighlights {
    NSInteger cur = (NSInteger)[L3DEngine shared].sourceFormat;
    UIColor *activeColor = [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:1.0];
    UIColor *idleColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    for (UIButton *b in self.sourceButtons) {
        BOOL sel = (b.tag == cur);
        b.backgroundColor = sel ? activeColor : idleColor;
        b.layer.borderWidth = sel ? 1.2 : 0.0;
        b.layer.borderColor = sel ? [UIColor whiteColor].CGColor : nil;
    }
}

- (void)refreshStatus {
    L3DEngine *e = [L3DEngine shared];
    if (self.displaySeg.selectedSegmentIndex != (NSInteger)e.displayFormat) {
        self.displaySeg.selectedSegmentIndex = (NSInteger)e.displayFormat;
    }
    NSString *calibStr = e.isCalibrated ? @"已校准" : @"未校准";
    NSString *eyeStr = !e.eyeTrackingEnabled ? @"关" : (e.eyeTrackStatus > 0 ? [NSString stringWithFormat:@"%dmm", e.eyeTrackStatus] : @"搜索中");
    NSString *resStr = (e.lastInputWidth > 0)
        ? [NSString stringWithFormat:@"%dx%d %.0ffps", e.lastInputWidth, e.lastInputHeight, e.renderFPS]
        : @"等待画面";
    NSString *aiSuffix = (e.sourceFormat == L3DSourceFormat2D)
        ? [NSString stringWithFormat:@"\n2D转3D引擎: %@", e.ai2D3DStatusString]
        : @"";
    self.statusLabel.text = [NSString stringWithFormat:@"画面源: %@ (%@)\n校准: %@  |  人眼: %@  |  已合成: %lu 帧%@",
                             e.lastRenderBackend, resStr, calibStr, eyeStr, (unsigned long)e.renderedFrameCount, aiSuffix];

    UIInterfaceOrientation ori = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) {
        ori = self.view.window.windowScene.interfaceOrientation;
    }
    self.orientationWarnLabel.hidden = (ori != UIInterfaceOrientationLandscapeLeft);
}

// MARK: - Actions

- (void)onDisplayChanged:(UISegmentedControl *)seg {
    L3DEngine *e = [L3DEngine shared];
    if (seg.selectedSegmentIndex == L3DDisplayFormat3D) {
        if (![e tryEnable3DSynthesis]) {
            seg.selectedSegmentIndex = L3DDisplayFormat2D;
            [self showAlert:@"未检测到可合成界面" message:@"请先进入视频播放、串流或 3D 渲染界面后再开启合成，以免退出后屏幕一直保持常亮。"];
            [self refreshStatus];
            return;
        }
    } else {
        e.displayFormat = L3DDisplayFormat2D;
    }
    [self refreshStatus];
}

- (void)onSourceBtnTap:(UIButton *)btn {
    L3DEngine *e = [L3DEngine shared];
    e.sourceFormat = (L3DSourceFormat)btn.tag;
    if (e.displayFormat == L3DDisplayFormat2D) {
        if ([e tryEnable3DSynthesis]) {
            self.displaySeg.selectedSegmentIndex = L3DDisplayFormat3D;
        } else {
            self.displaySeg.selectedSegmentIndex = L3DDisplayFormat2D;
            [self showAlert:@"未检测到可合成界面" message:@"已切换片源格式；请先进入视频或渲染画面后再开启 3D 合成。"];
        }
    }
    [self refreshSourceButtonHighlights];
    [self refreshStatus];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    [L3DEngine shared].scaleMode = (L3DScaleMode)seg.selectedSegmentIndex;
}

- (void)onSwapEyesChanged:(UISwitch *)sw {
    [L3DEngine shared].swapEyes = sw.on;
}

- (void)onAutoStopChanged:(UISwitch *)sw {
    [L3DEngine shared].autoStopWhenNoSurface = sw.on;
}

- (void)onDepthStrengthChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    [[L3DEngine shared] setAiDepthStrength:snapped persist:NO];
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 5.0", snapped];
}

- (void)onDepthStrengthCommit:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    [[L3DEngine shared] setAiDepthStrength:snapped persist:YES];
    self.depthStrengthLabel.text = [NSString stringWithFormat:@"%.1fx / 5.0", snapped];
}

- (void)onBrightnessChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 20.0f) / 20.0f;
    [[L3DEngine shared] setBrightnessGain:snapped persist:NO];
    self.brightnessLabel.text = [NSString stringWithFormat:@"%.2fx", snapped];
}

- (void)onBrightnessCommit:(UISlider *)slider {
    float snapped = roundf(slider.value * 20.0f) / 20.0f;
    [[L3DEngine shared] setBrightnessGain:snapped persist:YES];
    self.brightnessLabel.text = [NSString stringWithFormat:@"%.2fx", snapped];
}

- (void)onScreenBrightBoostChanged:(UISwitch *)sw {
    [L3DEngine shared].screenBrightnessBoost = sw.on;
    self.screenBrightSlider.enabled = sw.on;
}

- (void)onScreenBrightTargetChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 20.0f) / 20.0f;
    [L3DEngine shared].screenBrightnessTarget = snapped;
    self.screenBrightLabel.text = [NSString stringWithFormat:@"%.0f%%", snapped * 100.0f];
}

- (void)onEyeTrackChanged:(UISwitch *)sw {
    [L3DEngine shared].eyeTrackingEnabled = sw.on;
    [self refreshStatus];
}

- (void)onEyeDistChanged:(UISwitch *)sw {
    [L3DEngine shared].showEyeDistance = sw.on;
}

- (void)onEyeAlertChanged:(UISwitch *)sw {
    [L3DEngine shared].showEyeDistanceAlert = sw.on;
}

- (void)onPlusChanged:(UISwitch *)sw {
    L3DEngine *e = [L3DEngine shared];
    e.plusModeEnabled = sw.on;
    [e applyPlusModeSetting];
}

- (void)onScreenshot {
    UIImage *img = [[L3DEngine shared] capture3DScreenshot];
    if (img) {
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil);
        [self showAlert:@"截屏已保存" message:[NSString stringWithFormat:@"已保存 3D 截图 (%dx%d) 到系统相册。", (int)img.size.width, (int)img.size.height]];
    } else {
        [self showAlert:@"截屏失败" message:@"请先开启 3D 合成并等待视频画面渲染后再试。"];
    }
}

- (void)onSync3DFan {
    L3DRequest3DFanSync(self);
}

- (void)onRestoreBundledCalib {
    BOOL ok = [[L3DEngine shared] restoreBundledCalibration];
    if (ok) {
        [self showAlert:@"已导入校准参数"
                message:@"已用你提供的 showpara.json 覆盖当前参数（原文件备份为 showpara.prev.json），并重建了 3D 引擎。请重新开关一次 3D 后对比效果。"];
    } else {
        [self showAlert:@"未找到校准文件"
                message:@"校准参数与机型、贴膜一一对应，所以不内置任何默认值。请把你自己设备的 showpara.json 命名为 showpara.import.json 放进 Documents/Live3DConfig/，或直接用「粘贴参数」。"];
    }
}

- (void)onExportParams {
    NSString *p = [[L3DEngine shared] exportCurrentParamsString];
    if (p.length) {
        [UIPasteboard generalPasteboard].string = p;
        [self showAlert:@"已复制校准参数" message:[NSString stringWithFormat:@"已将官方校准参数 (%lu 字符) 复制到剪贴板。", (unsigned long)p.length]];
    } else {
        [self showAlert:@"导出失败" message:@"当前未读取到有效校准参数。"];
    }
}

- (void)onImportParams {
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (!clip.length) {
        [self showAlert:@"剪贴板为空" message:@"请先复制官方校准参数字符串后再试。"];
        return;
    }
    BOOL ok = [[L3DEngine shared] apply3DFanParamsString:clip];
    [self showAlert:(ok ? @"导入成功" : @"导入失败")
            message:(ok ? @"已全局保存并重载校准参数。" : @"剪贴板中未找到有效的 3D饭 参数数据。")];
    [self refreshStatus];
}

- (void)onShowOpticalReport {
    NSString *report = [[L3DEngine shared] opticalParamsReport];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"底层光栅光学参数"
                                                                message:report
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"复制报告" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = report;
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onResetCalib {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重置校准参数？"
                                                                message:@"将恢复默认微调偏置并全局保存。"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[L3DEngine shared] resetCalibration];
        [self showAlert:@"已重置" message:@"用户校准偏置已恢复默认值。"];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)launchCalibrationSafelyWithBuilder:(UIViewController *(^)(void))builder {
    if (self.isLaunchingCalib || !builder) return;
    self.isLaunchingCalib = YES;
    self.displaySeg.selectedSegmentIndex = L3DDisplayFormat2D;

    // Safely turn OFF 3D synthesis and drain all render/decode/ANE/camera queues BEFORE opening calibration!
    __weak L3DControlSheetVC *weakSelf = self;
    [[L3DEngine shared] stopSynthesisAndDrainWithCompletion:^{
        L3DControlSheetVC *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.isLaunchingCalib = NO;
        [strongSelf.view.window makeKeyAndVisible];
        UIViewController *vc = builder();
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        [strongSelf presentViewController:vc animated:YES completion:nil];
    }];
}

- (void)onOpenAutoCalib {
    [self launchCalibrationSafelyWithBuilder:^UIViewController *{
        return L3DCreateAutoCalibrationVC();
    }];
}

- (void)onOpenManualCalib {
    [self launchCalibrationSafelyWithBuilder:^UIViewController *{
        return L3DCreateManualCalibrationVC();
    }];
}

- (void)onHidePill {
    if (self.onHidePillBlock) self.onHidePillBlock();
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

// ============================================================================
// MARK: - L3DFloatingUI (Edge-Docked Auto-Hide White Bar + Swipe Reveal)
// ============================================================================

@interface L3DFloatingUI ()
@property (nonatomic, strong, nullable) L3DOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) L3DOverlayRootVC *overlayRootVC;
@property (nonatomic, strong, nullable) UIView *handleContainer;
@property (nonatomic, strong, nullable) UIButton *pillButton;
@property (nonatomic, strong, nullable) UIView *edgeBarView;
@property (nonatomic, strong, nullable) NSTimer *retryTimer;
@property (nonatomic, strong, nullable) NSTimer *autoHideTimer;
@property (nonatomic, assign) BOOL pillHiddenByUser;
@property (nonatomic, assign) BOOL deferredInstallScheduled;
@property (nonatomic, assign) BOOL isDockedToEdge;
@property (nonatomic, assign) BOOL dockedRight;
@property (nonatomic, assign) CGFloat handleCenterY;
@property (nonatomic, assign) CGFloat savedCenterYRatio;
@property (nonatomic, assign) CGFloat lastLayoutHeight;
@end

@implementation L3DFloatingUI

+ (instancetype)shared {
    static L3DFloatingUI *ui = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ui = [[L3DFloatingUI alloc] init];
        ui.dockedRight = YES;
        ui.isDockedToEdge = NO;
        ui.savedCenterYRatio = 0.35;
        ui.handleCenterY = 160.0;
        ui.lastLayoutHeight = 0.0;
        [ui loadSavedHandlePosition];
    });
    return ui;
}

- (NSString *)uiPrefsFilePath {
    return [L3DGetSharedConfigDir() stringByAppendingPathComponent:@"live3d_ui_prefs.plist"];
}

- (void)loadSavedHandlePosition {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self uiPrefsFilePath]];
    if (![dict isKindOfClass:[NSDictionary class]]) return;
    if (dict[@"dockedRight"] != nil) {
        self.dockedRight = [dict[@"dockedRight"] boolValue];
    }
    if (dict[@"centerYRatio"] != nil) {
        CGFloat ratio = (CGFloat)[dict[@"centerYRatio"] doubleValue];
        if (ratio >= 0.02 && ratio <= 0.98) {
            self.savedCenterYRatio = ratio;
        }
    }
}

- (void)saveHandlePosition {
    NSDictionary *dict = @{
        @"dockedRight": @(self.dockedRight),
        @"centerYRatio": @(self.savedCenterYRatio),
    };
    [dict writeToFile:[self uiPrefsFilePath] atomically:YES];
}

- (UIWindowScene *)activeWindowScene {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *fallback = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                if (ws.activationState == UISceneActivationStateForegroundActive) {
                    return ws;
                }
                if (!fallback) fallback = ws;
            }
        }
        return fallback;
    }
    return nil;
}

- (void)install {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UIWindowDidBecomeKeyNotification object:nil];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(scheduleEnsureOverlayWindow) name:UISceneDidActivateNotification object:nil];
    }
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updatePillAndEyeHUD) name:L3DEngineEyeStatusDidChangeNotification object:nil];

    // Delay initial overlay creation so host apps (e.g. com.zj.live3d SA_AutoTrackSwizzle)
    // finish AppDelegate/SceneDelegate initialization before our UIWindow triggers viewWillAppear:!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureOverlayWindow];
        if (!self.retryTimer) {
            self.retryTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                               target:self
                                                             selector:@selector(ensureOverlayWindow)
                                                             userInfo:nil
                                                              repeats:YES];
        }
    });
}

- (void)scheduleEnsureOverlayWindow {
    if (self.overlayWindow) {
        [self ensureOverlayWindow];
        return;
    }
    if (self.deferredInstallScheduled) return;
    self.deferredInstallScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.deferredInstallScheduled = NO;
        [self ensureOverlayWindow];
    });
}

- (void)attachShortcutToAppWindows:(UIWindowScene *)scene {
    if (!scene) return;
    for (UIWindow *w in scene.windows) {
        if (w == self.overlayWindow) continue;
        BOOL hasGesture = NO;
        for (UIGestureRecognizer *gr in w.gestureRecognizers) {
            if ([gr.name isEqualToString:@"Live3DShortcut"]) {
                hasGesture = YES;
                break;
            }
        }
        if (!hasGesture) {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onThreeFingerDoubleTap)];
            tap.numberOfTouchesRequired = 3;
            tap.numberOfTapsRequired = 2;
            tap.cancelsTouchesInView = NO;
            tap.name = @"Live3DShortcut";
            [w addGestureRecognizer:tap];
        }
    }
}

- (void)ensureOverlayWindow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ensureOverlayWindow];
        });
        return;
    }

    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) return;

    // Wait until the host app has at least one visible window with a rootViewController!
    // Creating our overlay window earlier crashes host apps whose UIViewController swizzles
    // assume AppDelegate/rootWindow is already alive (e.g. com.zj.live3d SA_AutoTrackSwizzle).
    BOOL hostWindowReady = NO;
    for (UIWindow *w in scene.windows) {
        if (w != self.overlayWindow && !w.hidden && w.rootViewController != nil) {
            hostWindowReady = YES;
            break;
        }
    }
    if (!self.overlayWindow && !hostWindowReady) {
        return;
    }

    [self attachShortcutToAppWindows:scene];

    if (!self.overlayWindow) {
        L3DOverlayWindow *win = [[L3DOverlayWindow alloc] initWithWindowScene:scene];
        win.frame = scene.coordinateSpace.bounds;
        win.windowLevel = UIWindowLevelAlert + 100.0;
        win.backgroundColor = [UIColor clearColor];
        win.opaque = NO;

        L3DOverlayRootVC *rootVC = [[L3DOverlayRootVC alloc] init];
        __weak L3DFloatingUI *weakSelf = self;
        rootVC.onLayoutUpdatedBlock = ^{
            [weakSelf relayoutFloatingHandleAnimated:NO];
        };
        win.rootViewController = rootVC;

        // Floating container hosting both expanded 3D pill and docked semi-transparent white edge bar
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(MAX(16, win.bounds.size.width - 58), 140, 46, 46)];
        container.backgroundColor = [UIColor clearColor];

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = container.bounds;
        btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        btn.layer.cornerRadius = 23;
        btn.layer.borderWidth = 1.6;
        btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.78].CGColor;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.45;
        btn.layer.shadowRadius = 4;
        btn.layer.shadowOffset = CGSizeMake(0, 2);
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        [btn setTitle:@"3D" forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(onPillTap) forControlEvents:UIControlEventTouchUpInside];
        [container addSubview:btn];

        // Semi-transparent white edge bar (半透明小白条) shown when auto-hidden on left/right edge
        UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(25, 10, 5, 48)];
        bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.62];
        bar.layer.cornerRadius = 2.5;
        bar.layer.borderWidth = 0.5;
        bar.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.25].CGColor;
        bar.layer.shadowColor = [UIColor blackColor].CGColor;
        bar.layer.shadowOpacity = 0.35;
        bar.layer.shadowRadius = 2.5;
        bar.layer.shadowOffset = CGSizeMake(0, 1);
        bar.userInteractionEnabled = NO;
        bar.alpha = 0.0;
        [container addSubview:bar];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHandlePan:)];
        [container addGestureRecognizer:pan];

        UITapGestureRecognizer *dockTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onDockedBarTap)];
        [container addGestureRecognizer:dockTap];

        [rootVC.view addSubview:container];
        rootVC.pillView = container;
        win.interactiveView = container;
        win.hidden = NO;

        self.overlayRootVC = rootVC;
        self.handleContainer = container;
        self.pillButton = btn;
        self.edgeBarView = bar;
        self.overlayWindow = win;
        [self loadSavedHandlePosition];
        self.lastLayoutHeight = win.bounds.size.height;
        self.handleCenterY = win.bounds.size.height * self.savedCenterYRatio;

        // Thermal optimization: stop polling retryTimer once overlayWindow is successfully installed!
        [self.retryTimer invalidate];
        self.retryTimer = nil;

        [self updatePillAndEyeHUD];
        [self relayoutFloatingHandleAnimated:NO];
        [self scheduleAutoHideTimer];
    } else if (self.overlayWindow.windowScene != scene) {
        self.overlayWindow.windowScene = scene;
        self.overlayWindow.hidden = NO;
    }

    self.handleContainer.hidden = self.pillHiddenByUser;
}

- (void)cancelAutoHideTimer {
    [self.autoHideTimer invalidate];
    self.autoHideTimer = nil;
}

- (void)scheduleAutoHideTimer {
    [self cancelAutoHideTimer];
    if (self.pillHiddenByUser || self.isDockedToEdge) return;
    if (self.overlayWindow.rootViewController.presentedViewController != nil) return;
    self.autoHideTimer = [NSTimer scheduledTimerWithTimeInterval:2.5
                                                          target:self
                                                        selector:@selector(dockToNearestEdgeAnimated)
                                                        userInfo:nil
                                                         repeats:NO];
}

- (CGFloat)clampedHandleCenterYInBounds:(CGRect)b {
    UIEdgeInsets safe = self.overlayRootVC.view.safeAreaInsets;
    CGFloat minY = MAX(52.0, safe.top + 36.0);
    CGFloat maxY = MAX(minY, b.size.height - MAX(52.0, safe.bottom + 36.0));
    return MAX(minY, MIN(maxY, self.handleCenterY));
}

- (void)relayoutFloatingHandleAnimated:(BOOL)animated {
    UIView *parent = self.overlayRootVC.view;
    if (!parent || !self.handleContainer) return;
    CGRect b = parent.bounds;
    if (b.size.width < 60 || b.size.height < 60) return;

    if (self.lastLayoutHeight > 1.0 && fabs(b.size.height - self.lastLayoutHeight) > 1.0) {
        self.handleCenterY = b.size.height * self.savedCenterYRatio;
    }
    self.lastLayoutHeight = b.size.height;

    CGFloat cy = [self clampedHandleCenterYInBounds:b];
    self.handleCenterY = cy;

    CGRect targetFrame;
    CGRect barFrame;
    if (self.isDockedToEdge) {
        CGFloat touchW = 34.0;
        CGFloat touchH = 68.0;
        CGFloat x = self.dockedRight ? (b.size.width - touchW) : 0.0;
        targetFrame = CGRectMake(x, round(cy - touchH * 0.5), touchW, touchH);
        CGFloat barX = self.dockedRight ? (touchW - 5.0 - 4.0) : 4.0;
        barFrame = CGRectMake(barX, round((touchH - 48.0) * 0.5), 5.0, 48.0);
    } else {
        CGFloat pillSz = 46.0;
        CGFloat margin = 12.0;
        CGFloat x = self.dockedRight ? (b.size.width - pillSz - margin) : margin;
        targetFrame = CGRectMake(x, round(cy - pillSz * 0.5), pillSz, pillSz);
        barFrame = CGRectMake(self.dockedRight ? (pillSz - 6.0) : 1.0, 0.0, 5.0, pillSz);
    }

    void (^apply)(void) = ^{
        self.handleContainer.frame = targetFrame;
        self.pillButton.frame = self.handleContainer.bounds;
        self.edgeBarView.frame = barFrame;
        self.pillButton.alpha = self.isDockedToEdge ? 0.0 : 1.0;
        self.pillButton.userInteractionEnabled = !self.isDockedToEdge;
        self.edgeBarView.alpha = self.isDockedToEdge ? 1.0 : 0.0;
    };

    if (animated) {
        [UIView animateWithDuration:0.26
                              delay:0.0
             usingSpringWithDamping:0.86
              initialSpringVelocity:0.3
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:apply
                         completion:nil];
    } else {
        apply();
    }
}

- (void)dockToNearestEdgeAnimated {
    [self cancelAutoHideTimer];
    if (self.pillHiddenByUser || self.overlayWindow.rootViewController.presentedViewController != nil) return;
    self.isDockedToEdge = YES;
    [self relayoutFloatingHandleAnimated:YES];
}

- (void)expandFromEdgeAnimated:(BOOL)animated {
    self.isDockedToEdge = NO;
    [self relayoutFloatingHandleAnimated:animated];
    [self scheduleAutoHideTimer];
}

- (void)onDockedBarTap {
    if (self.isDockedToEdge) {
        [self expandFromEdgeAnimated:YES];
    }
}

- (void)onPillTap {
    if (self.isDockedToEdge) {
        [self expandFromEdgeAnimated:YES];
        return;
    }
    [self cancelAutoHideTimer];
    [self showControlPanel];
}

- (void)updatePillAndEyeHUD {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updatePillAndEyeHUD]; });
        return;
    }
    L3DEngine *e = [L3DEngine shared];
    BOOL active = e.isActive;
    if (self.pillButton) {
        self.pillButton.backgroundColor = active
            ? [UIColor colorWithRed:0.14 green:0.65 blue:0.82 alpha:0.92]
            : [UIColor colorWithWhite:0.08 alpha:0.68];
    }
    if (self.edgeBarView) {
        // Subtle cyan tint on the white edge bar when 3D synthesis is active
        self.edgeBarView.backgroundColor = active
            ? [UIColor colorWithRed:0.55 green:0.90 blue:1.0 alpha:0.68]
            : [UIColor colorWithWhite:1.0 alpha:0.58];
    }
    if (self.overlayRootVC) {
        int dist = e.eyeTrackStatus;
        BOOL showDist = active && e.eyeTrackingEnabled && e.showEyeDistance;
        self.overlayRootVC.eyeDistPill.hidden = !showDist;
        if (showDist) {
            self.overlayRootVC.eyeDistPill.text = (dist > 0) ? [NSString stringWithFormat:@"%d mm", dist] : @"搜索人眼";
        }
        BOOL showAlert = active && e.eyeTrackingEnabled && e.showEyeDistanceAlert && (dist > 0 && dist < 300);
        self.overlayRootVC.eyeAlertBanner.hidden = !showAlert;
    }
}

- (void)onHandlePan:(UIPanGestureRecognizer *)pan {
    UIView *v = self.handleContainer;
    UIView *parent = v.superview;
    if (!v || !parent) return;

    CGPoint t = [pan translationInView:parent];

    if (self.isDockedToEdge) {
        // Inward horizontal swipe from edge white bar reveals the 3D floating button
        BOOL inwardSwipe = (self.dockedRight && t.x <= -10.0) || (!self.dockedRight && t.x >= 10.0);
        if (inwardSwipe) {
            [self expandFromEdgeAnimated:YES];
            [pan setTranslation:CGPointZero inView:parent];
        } else if (fabs(t.y) >= 4.0) {
            // Allow vertical sliding of the edge white bar along the screen edge
            self.handleCenterY += t.y;
            [self relayoutFloatingHandleAnimated:NO];
            [pan setTranslation:CGPointZero inView:parent];
        }
        if (pan.state == UIGestureRecognizerStateEnded ||
            pan.state == UIGestureRecognizerStateCancelled ||
            pan.state == UIGestureRecognizerStateFailed) {
            self.savedCenterYRatio = MAX(0.05, MIN(0.95, self.handleCenterY / MAX(1.0, parent.bounds.size.height)));
            [self saveHandlePosition];
        }
        return;
    }

    if (pan.state == UIGestureRecognizerStateBegan) {
        [self cancelAutoHideTimer];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
        c.x = MAX(26, MIN(parent.bounds.size.width - 26, c.x));
        c.y = MAX(52, MIN(parent.bounds.size.height - 52, c.y));
        v.center = c;
        self.handleCenterY = c.y;
        [pan setTranslation:CGPointZero inView:parent];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        self.dockedRight = (v.center.x >= parent.bounds.size.width * 0.5);
        self.handleCenterY = v.center.y;
        self.savedCenterYRatio = MAX(0.05, MIN(0.95, self.handleCenterY / MAX(1.0, parent.bounds.size.height)));
        [self saveHandlePosition];
        [self relayoutFloatingHandleAnimated:YES];
        [self scheduleAutoHideTimer];
    }
}

- (void)onThreeFingerDoubleTap {
    self.pillHiddenByUser = NO;
    [self ensureOverlayWindow];
    if (self.handleContainer) {
        self.handleContainer.hidden = NO;
        [self expandFromEdgeAnimated:YES];
    }
    [self showControlPanel];
}

- (nullable UIView *)keepAwakeHostView {
    if (![NSThread isMainThread]) return nil;
    return self.overlayRootVC.view;
}

- (void)showControlPanel {
    [self ensureOverlayWindow];
    UIViewController *root = self.overlayWindow.rootViewController;
    if (!root || root.presentedViewController != nil) return;

    [self cancelAutoHideTimer];
    L3DControlSheetVC *sheet = [[L3DControlSheetVC alloc] init];
    __weak L3DFloatingUI *weakSelf = self;
    sheet.onHidePillBlock = ^{
        weakSelf.pillHiddenByUser = YES;
        weakSelf.handleContainer.hidden = YES;
        [weakSelf cancelAutoHideTimer];
    };
    sheet.onDismissBlock = ^{
        [weakSelf scheduleAutoHideTimer];
    };
    [root presentViewController:sheet animated:YES completion:nil];
}

@end
