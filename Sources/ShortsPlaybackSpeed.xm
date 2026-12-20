#import "uYouPlus.h"
#import <YouTubeHeader/YTPlayerViewController.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

// Shorts playback speed control.
//
// YouTube Shorts has no speed picker. This adds a small pill to the Shorts page
// (below the top bar, leading side) that shows the current rate and opens a
// menu of 0.25x-2x. The chosen rate is stored and re-applied to every Short.
//
// Checked statically against the YouTube 21.20.4 and 21.49.5 arm64 executables
// (class metadata and call sites); the 21.20.4 build was used on a device:
//   YTReelWatchRootViewController -viewDidLoad / -viewDidLayoutSubviews / -viewDidAppear:
//   YTReelWatchRootViewController -player                                  @16@0:8 (plain ivar getter)
//   YTReelWatchRootViewController -activePlaybackSequenceItemController    @16@0:8
//   YTReelWatchRootViewController -playbackSequentialItemControllerStartedPlaying:          v24@0:8@16
//   YTReelWatchRootViewController -playbackSequentialItemControllerDidBeginInitialPlayback: v24@0:8@16
//   YTReelWatchRootView           -topBarView                              @16@0:8
//   YTPlayerViewController        -activeVideo / -activePlaybackRateModel  @16@0:8
//   YTPlayerViewController        -setPlaybackRateModel:                   v24@0:8@16
//   YTPlayerViewController        -setPlaybackRate:                        v20@0:8f16
//   YTActivePlaybackRateModel     -rateModel                               @16@0:8
//   YTPlaybackRateModel           -rate / -scalar                          f16@0:8
//   YTPlaybackRateModel           -initWithRate:scalar:                    @24@0:8f16f20
//   (video controllers)           -lifecycleState                          q16@0:8
//
// Both Shorts item controllers in that binary (YTReelPlayerViewController and
// YTReelContainerViewController) report to the root controller through the two
// playbackSequentialItemController callbacks hooked below, and
// YTAppReelWatchRootViewController's override of the second one calls super.
//
// YouTube's own Shorts speed code (YTReelSpeedmasterControllerImpl) reads
// player.activePlaybackRateModel.rateModel.rate and writes through
// -[YTPlayerViewController setPlaybackRate:] after checking activeVideo. That
// setter only wraps the rate in a YTPlaybackRateModel (keeping the current
// scalar, 1 when it is 0) and calls -setPlaybackRateModel:. The same model is
// built here and handed to -setPlaybackRateModel: directly, because bundled
// tweaks hook -setPlaybackRate: on every player and keep one process-wide
// "current speed" from it. Going one level lower keeps the Shorts rate from
// leaking into the main player's speed UI. Only the Shorts page's own player
// is ever touched.
//
// From 21.49.5 that setter first asks a server flag
// (checkLifecycleStateBeforeSettingPlaybackRate) and, when it is on, leaves the
// rate alone while activeVideo.lifecycleState is 3. The flag is not reachable
// from here, so the same lifecycle check is applied every time: a skipped write
// is retried by the next viewDidAppear: or playback callback.

@interface YTPlaybackRateModel : NSObject
- (instancetype)initWithRate:(float)rate scalar:(float)scalar;
- (float)rate;
- (float)scalar;
@end

@interface YTActivePlaybackRateModel : NSObject
- (YTPlaybackRateModel *)rateModel;
@end

@interface YTPlayerViewController (ShortsPlaybackSpeed)
- (YTActivePlaybackRateModel *)activePlaybackRateModel;
- (void)setPlaybackRateModel:(YTPlaybackRateModel *)model;
- (void)setPlaybackRate:(float)rate;
@end

@interface YTReelWatchRootViewController : UIViewController
@end

static const float kSSRates[] = {0.25f, 0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f};
static const NSUInteger kSSRateCount = sizeof(kSSRates) / sizeof(kSSRates[0]);
static const CGSize kSSButtonSize = {52.0, 30.0};
static const CGFloat kSSButtonMargin = 12.0;
static const CGFloat kSSButtonSpacing = 8.0;
static const CGFloat kSSFallbackTopBarHeight = 48.0;
static const void *kSSButtonKey = &kSSButtonKey;

#pragma mark - Guarded access

// `encoding` is the return type followed by every argument type, self and _cmd
// included: "f@:" or "v@:@". A float/double mismatch must never be called.
static BOOL SSMatches(NSMethodSignature *signature, const char *encoding) {
    if (!signature) return NO;
    NSUInteger argumentCount = strlen(encoding) - 1;
    if (signature.numberOfArguments != argumentCount) return NO;
    const char *returnType = signature.methodReturnType;
    if (returnType[0] != encoding[0] || returnType[1] != '\0') return NO;
    for (NSUInteger i = 0; i < argumentCount; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i];
        if (type[0] != encoding[i + 1] || type[1] != '\0') return NO;
    }
    return YES;
}

static BOOL SSResponds(id object, SEL selector, const char *encoding) {
    return object && [object respondsToSelector:selector] &&
        SSMatches([object methodSignatureForSelector:selector], encoding);
}

static id SSObject(id object, SEL selector) {
    if (!SSResponds(object, selector, "@@:")) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static float SSFloat(id object, SEL selector) {
    if (!SSResponds(object, selector, "f@:")) return NAN;
    return ((float (*)(id, SEL))objc_msgSend)(object, selector);
}

#pragma mark - Rate

static NSString *SSRateLabel(float rate) {
    return [NSString stringWithFormat:@"%gx", (double)rate];
}

// The rate the user picked for Shorts. 1x until a speed is chosen.
static float SSStoredRate(void) {
    float rate = [[NSUserDefaults standardUserDefaults] floatForKey:kShortsPlaybackRate];
    if (!isfinite(rate) || rate < kSSRates[0] || rate > kSSRates[kSSRateCount - 1]) return 1.0f;
    return rate;
}

// The player owned by this Shorts page; never a process-wide "last player".
static YTPlayerViewController *SSPlayer(UIViewController *root) {
    Class playerClass = NSClassFromString(@"YTPlayerViewController");
    if (!playerClass) return nil;
    id player = SSObject(root, @selector(player));
    if (![player isKindOfClass:playerClass]) {
        id item = SSObject(root, NSSelectorFromString(@"activePlaybackSequenceItemController"));
        player = SSObject(item, @selector(player));
    }
    return [player isKindOfClass:playerClass] ? player : nil;
}

static YTPlaybackRateModel *SSRateModel(YTPlayerViewController *player) {
    return SSObject(SSObject(player, @selector(activePlaybackRateModel)), @selector(rateModel));
}

// The rate the engine reports for the Short that is active now, or NAN.
static float SSReadRate(YTPlayerViewController *player) {
    if (!SSObject(player, @selector(activeVideo))) return NAN;
    float rate = SSFloat(SSRateModel(player), @selector(rate));
    return isfinite(rate) && rate > 0 ? rate : NAN;
}

static BOOL SSWriteRate(YTPlayerViewController *player, float rate) {
    // Same precondition as YouTube's Shorts speed controller.
    id video = SSObject(player, @selector(activeVideo));
    if (!video) return NO;
    // Same lifecycle check as -[YTPlayerViewController setPlaybackRate:] in 21.49.5.
    SEL lifecycle = NSSelectorFromString(@"lifecycleState");
    if (SSResponds(video, lifecycle, "q@:") &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(video, lifecycle) == 3) return NO;

    Class modelClass = NSClassFromString(@"YTPlaybackRateModel");
    SEL initializer = @selector(initWithRate:scalar:);
    if (modelClass && SSResponds(player, @selector(setPlaybackRateModel:), "v@:@") &&
        SSMatches([modelClass instanceMethodSignatureForSelector:initializer], "@@:ff")) {
        float scalar = SSFloat(SSRateModel(player), @selector(scalar));
        if (!isfinite(scalar) || scalar == 0) scalar = 1.0f;
        YTPlaybackRateModel *model = [(YTPlaybackRateModel *)[modelClass alloc] initWithRate:rate scalar:scalar];
        if (model) {
            [player setPlaybackRateModel:model];
            return YES;
        }
    }
    if (SSResponds(player, @selector(setPlaybackRate:), "v@:f")) {
        [player setPlaybackRate:rate];
        return YES;
    }
    return NO;
}

#pragma mark - Button

static UIButton *SSButton(UIViewController *root) {
    return objc_getAssociatedObject(root, kSSButtonKey);
}

// What the pill shows: the engine's rate when a Short is active, else the stored choice.
static float SSDisplayedRate(UIViewController *root) {
    float rate = SSReadRate(SSPlayer(root));
    return isfinite(rate) ? rate : SSStoredRate();
}

static void SSRefreshButton(UIViewController *root) {
    UIButton *button = SSButton(root);
    if (!button) return;
    NSString *label = SSRateLabel(SSDisplayedRate(root));
    if (![[button titleForState:UIControlStateNormal] isEqualToString:label]) {
        [button setTitle:label forState:UIControlStateNormal];
    }
    button.accessibilityValue = label;
}

// A stored 1x leaves YouTube's own behaviour alone.
static void SSApplyStoredRate(UIViewController *root) {
    float wanted = SSStoredRate();
    YTPlayerViewController *player = SSPlayer(root);
    if (player && wanted != 1.0f) {
        float current = SSReadRate(player);
        if (isfinite(current) && fabsf(current - wanted) > 0.001f) SSWriteRate(player, wanted);
    }
    SSRefreshButton(root);
}

static void SSSelectRate(UIViewController *root, float rate) {
    if (!root) return;
    [[NSUserDefaults standardUserDefaults] setFloat:rate forKey:kShortsPlaybackRate];
    SSWriteRate(SSPlayer(root), rate);
    SSRefreshButton(root);
}

static UIMenu *SSMenu(UIViewController *root) {
    __weak UIViewController *weakRoot = root;
    // Built each time the menu opens, so the checkmark follows the current rate.
    UIDeferredMenuElement *rates = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        float shown = weakRoot ? SSDisplayedRate(weakRoot) : SSStoredRate();
        NSMutableArray<UIMenuElement *> *actions = [NSMutableArray arrayWithCapacity:kSSRateCount];
        for (NSUInteger i = 0; i < kSSRateCount; i++) {
            float rate = kSSRates[i];
            UIAction *action = [UIAction actionWithTitle:SSRateLabel(rate) image:nil identifier:nil handler:^(__kindof UIAction *selected) {
                SSSelectRate(weakRoot, rate);
            }];
            action.state = fabsf(rate - shown) < 0.01f ? UIMenuElementStateOn : UIMenuElementStateOff;
            [actions addObject:action];
        }
        completion(actions);
    }];
    return [UIMenu menuWithTitle:LOC(@"SHORTS_SPEED_MENU_TITLE") children:@[rates]];
}

// Keeps the pill above the pager and overlays. Called when the page appears and
// when a Short starts, never from the layout pass: reordering subviews there
// could keep re-entering layout if YouTube reorders its own views as well.
static void SSRaiseButton(UIViewController *root) {
    UIButton *button = SSButton(root);
    if (!button || !root.isViewLoaded) return;
    UIView *view = root.view;
    if (button.superview != view) {
        [view addSubview:button];
    } else if (view.subviews.lastObject != button) {
        [view bringSubviewToFront:button];
    }
}

static void SSLayoutButton(UIViewController *root) {
    UIButton *button = SSButton(root);
    if (!button || !root.isViewLoaded) return;
    UIView *view = root.view;

    UIEdgeInsets safeArea = view.safeAreaInsets;
    CGFloat top = safeArea.top + kSSFallbackTopBarHeight;
    UIView *topBar = SSObject(view, NSSelectorFromString(@"topBarView"));
    if ([topBar isKindOfClass:[UIView class]] && topBar.window && !topBar.hidden) {
        CGFloat bottom = CGRectGetMaxY([view convertRect:topBar.bounds fromView:topBar]);
        // Trust the top bar only when it looks like a bar, not a full-height overlay.
        if (bottom >= safeArea.top + 32.0 && bottom <= safeArea.top + 120.0) top = bottom;
    }
    CGRect frame = CGRectMake(safeArea.left + kSSButtonMargin, top + kSSButtonSpacing, kSSButtonSize.width, kSSButtonSize.height);
    if (!CGRectEqualToRect(button.frame, frame)) button.frame = frame;
}

static void SSInstallButton(UIViewController *root) {
    if (SSButton(root) || !root.isViewLoaded) return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    button.layer.cornerRadius = kSSButtonSize.height / 2.0;
    button.layer.masksToBounds = YES;
    button.accessibilityLabel = LOC(@"SHORTS_SPEED_MENU_TITLE");
    button.accessibilityIdentifier = @"uyou.shorts.playback_speed";
    button.menu = SSMenu(root);
    button.showsMenuAsPrimaryAction = YES;
    objc_setAssociatedObject(root, kSSButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SSRaiseButton(root);
    SSLayoutButton(root);
    SSRefreshButton(root);
}

// The page appeared or a Short started.
static void SSShortBecameActive(UIViewController *root) {
    SSRaiseButton(root);
    SSApplyStoredRate(root);
}

#pragma mark - Hooks

%group gShortsSpeedControl

%hook YTReelWatchRootViewController

- (void)viewDidLoad {
    %orig;
    SSInstallButton(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    SSLayoutButton(self);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    SSShortBecameActive(self);
}

// The new Short's playback data has loaded.
- (void)playbackSequentialItemControllerStartedPlaying:(id)controller {
    %orig;
    SSShortBecameActive(self);
}

// The new Short has reached its first playing state, so it is the active video.
- (void)playbackSequentialItemControllerDidBeginInitialPlayback:(id)controller {
    %orig;
    SSShortBecameActive(self);
}

%end

%end

%ctor {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:kShortsSpeedControl]) {
        [defaults setBool:YES forKey:kShortsSpeedControl];
    }
    if (IS_ENABLED(kShortsSpeedControl)) {
        %init(gShortsSpeedControl);
    }
}
