//
// LockTimePB.m —— 漾时 LockTime v191 PosterBoard 原生编辑联动模块
// 仅注入 com.apple.PosterBoard（配套 LockTimePB.plist）。
// 纯 runtime 方法替换（method_setImplementation / class_addMethod），不链接 CydiaSubstrate / libellekit。
//
// 职责：
//  1) 原生“字体与颜色”面板：原位用玻璃强度滑杆替换底部原生颜色渐变滑杆（隐藏原色滑杆、不加高面板），
//     并在颜色圆点区插入彩虹渐变圆点（点击切换渐变预设，点普通原生色点恢复纯色）。
//  2) iOS 26 LockStretch26 同款弯钩玻璃把手：曲线/线宽/圆头帽/阴影 1:1，挂在时间区右下、随拉长下移；
//     不画任何独立外框；上下拖动改第 1 字体（自绘时间2）的 HGHT，PosterBoard 原生 reticle 框同步变高。
//  3) 通过共享 prefs + /var/mobile/Library/LockTime.editstate.plist（心跳/实时 hght/字体索引/stretchBottom）
//     + Darwin 通知与 SpringBoard 的 LockTime 同步；小组件拉长瞬移由 SpringBoard 按 stretchBottom 立即执行。
//  4) 字体卡：第 1 个字体 = 自绘时间2 + 把手；第 2+ 字体 = 原生选中的时间字体（隐藏自绘时间2 与把手）。
//     “完成”保留当前设置并持久；“取消”恢复快照。
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <math.h>

static NSString * const kPBPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static NSString * const kPBStatePath = @"/var/mobile/Library/LockTime.editstate.plist";
static NSString * const kPBLogPath   = @"/var/mobile/LockTime.log";
static CFStringRef const kPBPrefsDarwin = CFSTR("com.xiaoyu.locktime.prefschanged");
static CFStringRef const kPBStateDarwin = CFSTR("com.xiaoyu.locktime.pbstate");

static NSInteger const kPBHGHTMin = 100;
static NSInteger const kPBHGHTMax = 500;

// 关联对象 key（必须静态地址唯一）
static void *kPBLabelAssocKey = &kPBLabelAssocKey;
static void *kPBHandleAssocKey = &kPBHandleAssocKey;
static void *kPBGlassRowAssocKey = &kPBGlassRowAssocKey;
static void *kPBRainbowBtnKey = &kPBRainbowBtnKey;
static void *kPBWidthConstraintKey = &kPBWidthConstraintKey;
static void *kPBRetOrigFrameKey = &kPBRetOrigFrameKey;
static void *kPBNativeTimeOrigOpacityKey = &kPBNativeTimeOrigOpacityKey;
static void *kPBNativeSliderCacheKey = &kPBNativeSliderCacheKey;
static BOOL sInPBLayoutSync = NO;
static void *kPBRetOrigLayersKey = &kPBRetOrigLayersKey;
static void *kPBFontTapGRKey = &kPBFontTapGRKey;
static void *kPBEditorBtnBoundKey = &kPBEditorBtnBoundKey;

static __weak UIViewController *gPBRootVC = nil;
static __weak UIView *gPBLabelHost = nil;   // CSProminentDisplayView（编辑器预览内）
static __weak UIView *gPBHandleView = nil;  // PBHandleButton

static BOOL gPBSessionActive = NO;
static NSTimeInterval gPBSessionBeginAt = 0.0;
static NSTimeInterval gPBLastPingAt = 0.0;
static NSTimeInterval gPBLastPanelScanAt = 0.0;
static NSTimeInterval gPBLastCardScanAt = 0.0;
static NSTimeInterval gPBLastStateWriteAt = 0.0;
static NSTimeInterval gPBLastWeightWriteAt = 0.0;
static NSTimeInterval gPBLastColorWriteAt = 0.0;

static CGFloat gPBHght = 100.0;
static CGFloat gPBEntryHGHT = 100.0;
static CGFloat gPBWeight = 400.0;
static CGFloat gPBWidthAxis = 100.0;
static CGFloat gPBFontSize = 100.0;
static CGFloat gPBTopY = 118.0;
static CGFloat gPBCenterX = 0.5;
static UIColor *gPBColor = nil;
static NSInteger gPBGradientPreset = -1;
static NSInteger gPBSelectedFontIdx = 0;
static BOOL gPBWidgetsPushedBottom = NO;
static CGFloat gPBStretchPeak = 100.0;
static NSTimeInterval gPBLastTapAt = 0.0;
static NSTimeInterval gPBLastRainbowTapAt = 0.0;

static NSMutableDictionary *gPBSnapshot = nil;
static NSMutableArray<UIGestureRecognizer *> *gPBDisabledGestures = nil;

static CGFloat gPBDragStartHGHT = 100.0;
static CGFloat gPBDragStartY = 0.0;
static BOOL gPBDragging = NO;

static NSDictionary *gPBAxes = nil;
static NSURL *gPBFontURL = nil;
static NSArray<UIView *> *gPBLastFontRow = nil;

// 前置声明
static void PBSessionBeginOrTouch(UIViewController *vc, NSString *reason);
static void PBSessionEnd(NSString *reason, BOOL commit);
static void PBEditorFullSync(NSString *reason);
static void PBColorPickerLayout(UIViewController *vc);
static void PBScanFontCards(void);
static void PBScanAndAttachColorPickers(void);
static void PBApplyFontModeVisuals(void);
static void PBPositionHandleAndStretchReticle(void);
static void PBApplyPBTime2FontAndLayout(void);
static void PBWriteFontIdxPrefs(NSInteger idx, NSString *reason);
static NSArray<UIView *> *PBDetectFontCardRow(UIView *fcView);
static NSInteger PBMatchFontIndexFromConfig(id cfg, NSArray<UIView *> *row);

// ===================== 基础工具 =====================
static void PBLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [PB] %@\n", [NSDate date], msg ?: @""];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data.length) return;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kPBLogPath];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
        else {
            [data writeToFile:kPBLogPath atomically:YES];
            chmod(kPBLogPath.UTF8String, 0666);
        }
    } @catch (__unused NSException *e) {}
}

static inline BOOL PBClassNameHas(id obj, NSString *needle) {
    if (!obj) return NO;
    return [NSStringFromClass([obj class]) containsString:needle];
}

static id PBCallObject(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return nil;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return nil;
    while (*enc && (*enc == 'r' || *enc == 'n' || *enc == 'N' || *enc == 'o' || *enc == 'O' || *enc == 'V')) enc++;
    if (*enc != '@') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL PBCallCGFloatVal(id obj, SEL sel, CGFloat *outVal) {
    if (!obj || !sel || ![obj respondsToSelector:sel] || !outVal) return NO;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return NO;
    while (*enc && (*enc == 'r' || *enc == 'n' || *enc == 'N' || *enc == 'o' || *enc == 'O' || *enc == 'V')) enc++;
    if (*enc != 'd' && *enc != 'f') return NO;
    *outVal = ((CGFloat (*)(id, SEL))objc_msgSend)(obj, sel);
    return YES;
}

static BOOL PBCallBoolGetter(id obj, SEL sel, BOOL defVal) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return defVal;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id PBKVC(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    @try { return [obj valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}

static CGFloat PBNum(NSDictionary *d, NSString *k, CGFloat def) {
    id v = d[k];
    if (!v || v == [NSNull null]) return def;
    return [v doubleValue];
}

static UIColor *PBColorFromHex(NSString *raw, CGFloat alpha) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"FFFFFF";
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([raw hasPrefix:@"#"]) raw = [raw substringFromIndex:1];
    NSRange comma = [raw rangeOfString:@","];
    if (comma.location != NSNotFound) {
        NSString *ap = [raw substringFromIndex:comma.location + 1];
        alpha = MIN(100.0, MAX(0.0, [ap doubleValue])) / 100.0;
        raw = [raw substringToIndex:comma.location];
    }
    unsigned long long v = 0;
    if (![[NSScanner scannerWithString:raw] scanHexLongLong:&v]) return [UIColor whiteColor];
    CGFloat r = ((v >> 16) & 0xFF) / 255.0;
    CGFloat g = ((v >> 8) & 0xFF) / 255.0;
    CGFloat b = (v & 0xFF) / 255.0;
    return [UIColor colorWithRed:r green:g blue:b alpha:alpha];
}

static NSString *PBHexFromColor(UIColor *c) {
    if (!c) return nil;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([c getRed:&r green:&g blue:&b alpha:&a]) {
        return [NSString stringWithFormat:@"%02lX%02lX%02lX", (long)round(r * 255), (long)round(g * 255), (long)round(b * 255)];
    }
    return nil;
}

static UIColor *PBColorFromObjectDeep(id obj, NSInteger depth) {
    if (!obj || depth > 3 || ![obj isKindOfClass:[NSObject class]]) return nil;
    @try {
        if ([obj isKindOfClass:[UIColor class]]) return (UIColor *)obj;
        SEL sels[3] = { @selector(color), NSSelectorFromString(@"uiColor"), NSSelectorFromString(@"textColor") };
        for (int i = 0; i < 3; i++) {
            id sub = PBCallObject(obj, sels[i]);
            if (sub && sub != obj) {
                UIColor *c = PBColorFromObjectDeep(sub, depth + 1);
                if (c) return c;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static NSMutableDictionary *PBReadPrefs(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:kPBPrefsPath];
    return [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static NSMutableDictionary *PBReadState(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:kPBStatePath];
    return [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static void PBWritePlistWorld(NSDictionary *dict, NSString *path) {
    @try {
        [dict writeToFile:path atomically:YES];
        chmod(path.UTF8String, 0666);
    } @catch (__unused NSException *e) {}
}

static void PBPostDarwin(CFStringRef name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, NULL, NULL, YES);
}

static void PBMergePrefs(NSDictionary *patch, BOOL notify) {
    @try {
        NSMutableDictionary *cur = PBReadPrefs();
        if (patch.count) [cur addEntriesFromDictionary:patch];
        PBWritePlistWorld(cur, kPBPrefsPath);
        if (notify) PBPostDarwin(kPBPrefsDarwin);
    } @catch (__unused NSException *e) {}
}

static void PBUpdateState(NSDictionary *patch, BOOL notify) {
    @try {
        NSMutableDictionary *st = PBReadState();
        if (patch.count) [st addEntriesFromDictionary:patch];
        PBWritePlistWorld(st, kPBStatePath);
        if (notify) PBPostDarwin(kPBStateDarwin);
    } @catch (__unused NSException *e) {}
}

// 纯 runtime 安全 hook：只改本类直接实现；若未直接实现则 class_addMethod 覆盖（orig 用继承 IMP）
static void PBHook(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel || !newImp) return;
    unsigned int count = 0;
    Method *ms = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
    }
    if (found) {
        IMP cur = method_getImplementation(found);
        if (cur != newImp) {
            if (outOrig) *outOrig = cur;
            method_setImplementation(found, newImp);
        }
    } else {
        Method sup = class_getInstanceMethod(cls, sel);
        if (sup) {
            IMP origImp = method_getImplementation(sup);
            const char *types = method_getTypeEncoding(sup);
            if (class_addMethod(cls, sel, newImp, types)) {
                if (outOrig) *outOrig = origImp;
            }
        }
    }
    if (ms) free(ms);
}

// ===================== 内置 axs66 可变字体（与 LockTime BTMakeVariableFont 完全一致） =====================
static NSString *PBTagToString(uint32_t tag) {
    char c[5] = { (char)((tag >> 24) & 0xFF), (char)((tag >> 16) & 0xFF), (char)((tag >> 8) & 0xFF), (char)(tag & 0xFF), 0 };
    for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) return nil;
    return [NSString stringWithUTF8String:c];
}

static NSNumber *PBFindAxisId(NSString *tag) {
    for (NSNumber *ident in gPBAxes) {
        NSDictionary *rec = gPBAxes[ident];
        if ([rec[@"__tag"] isEqualToString:tag]) return ident;
    }
    return nil;
}

static CGFloat PBClampAxis(NSString *tag, CGFloat value, CGFloat fallbackMin, CGFloat fallbackMax) {
    NSNumber *ident = PBFindAxisId(tag);
    NSDictionary *rec = ident ? gPBAxes[ident] : nil;
    CGFloat mn = fallbackMin, mx = fallbackMax;
    if (rec) {
        NSNumber *a = rec[(__bridge NSString *)kCTFontVariationAxisMinimumValueKey];
        NSNumber *c = rec[(__bridge NSString *)kCTFontVariationAxisMaximumValueKey];
        if (a) mn = a.doubleValue;
        if (c) mx = c.doubleValue;
    }
    if (value < mn) value = mn;
    if (value > mx) value = mx;
    return value;
}

static BOOL PBRegisterBuiltinFont(void) {
    if (gPBFontURL && gPBAxes.count) return YES;
    NSArray *cands = @[
        @"/var/mobile/LockTime/Fonts/axs66.otf",
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries/axs66.otf",
        @"/var/jb/usr/lib/TweakInject/axs66.otf",
        @"/Library/MobileSubstrate/DynamicLibraries/axs66.otf"
    ];
    NSURL *url = nil;
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) { url = [NSURL fileURLWithPath:p]; break; }
    }
    if (!url) { PBLog(@"[BT-FONT] PB 未找到 axs66.otf"); return NO; }
    CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, NULL);

    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: url });
    if (!desc) return NO;
    CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
    if (ct) {
        CFArrayRef axes = CTFontCopyVariationAxes(ct);
        if (axes) {
            NSMutableDictionary *map = [NSMutableDictionary dictionary];
            CFIndex n = CFArrayGetCount(axes);
            for (CFIndex i = 0; i < n; i++) {
                CFDictionaryRef ax = (CFDictionaryRef)CFArrayGetValueAtIndex(axes, i);
                NSNumber *ident = (__bridge NSNumber *)CFDictionaryGetValue(ax, kCTFontVariationAxisIdentifierKey);
                uint64_t raw = ident.unsignedLongLongValue;
                uint32_t lo = (uint32_t)(raw & 0xFFFFFFFFULL);
                uint32_t hi = (uint32_t)((raw >> 32) & 0xFFFFFFFFULL);
                NSString *tagStr = PBTagToString(lo);
                if (!tagStr.length) tagStr = PBTagToString(hi);
                if (ident) map[ident] = @{ @"__tag": tagStr ?: @"" };
            }
            CFRelease(axes);
            gPBAxes = map;
            PBLog([NSString stringWithFormat:@"[BT-FONT] PB 字体轴就绪 count=%lu url=%@", (unsigned long)map.count, url.path]);
        }
        CFRelease(ct);
    }
    CFRelease(desc);
    gPBFontURL = url;
    return YES;
}

static UIFont *PBMakeFont(CGFloat size, CGFloat hght, CGFloat wdth, CGFloat wght) {
    if (!gPBFontURL && !PBRegisterBuiltinFont()) return nil;
    if (size <= 0.0) size = 100.0;
    struct { NSString *tag; CGFloat val; CGFloat mn, mx; } reqs[3] = {
        { @"HGHT", hght, 100.0, 500.0 },
        { @"wdth", wdth, 60.0, 100.0 },
        { @"wght", wght, 1.0, 1000.0 }
    };
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: gPBFontURL });
    if (!desc) return nil;
    for (int i = 0; i < 3; i++) {
        NSNumber *axisId = PBFindAxisId(reqs[i].tag);
        if (!axisId) continue;
        CGFloat v = PBClampAxis(reqs[i].tag, reqs[i].val, reqs[i].mn, reqs[i].mx);
        CTFontDescriptorRef next = CTFontDescriptorCreateCopyWithVariation(desc, (__bridge CFNumberRef)axisId, v);
        CFRelease(desc);
        desc = next;
        if (!desc) break;
    }
    if (!desc) return nil;
    UIFont *font = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:size];
    CFRelease(desc);
    return font;
}

static CGFloat PBMeasureInk(UIFont *font, CGFloat *outMinY, CGFloat *outMaxY, NSString *sampleStr) {
    if (outMinY) *outMinY = 0;
    if (outMaxY) *outMaxY = 0;
    if (!font) return 0.0;
    NSString *sample = sampleStr.length ? sampleStr : @"10:88";
    CTFontRef ct = (__bridge CTFontRef)font;
    NSUInteger len = MIN((NSUInteger)16, sample.length);
    unichar chars[16];
    CGGlyph glyphs[16];
    [sample getCharacters:chars range:NSMakeRange(0, len)];
    if (!CTFontGetGlyphsForCharacters(ct, chars, glyphs, len)) return 0.0;
    CGRect rects[16];
    CTFontGetBoundingRectsForGlyphs(ct, kCTFontOrientationHorizontal, glyphs, rects, len);
    CGFloat minY = CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
    for (NSUInteger i = 0; i < len; i++) {
        if (rects[i].size.height <= 0) continue;
        minY = MIN(minY, CGRectGetMinY(rects[i]));
        maxY = MAX(maxY, CGRectGetMaxY(rects[i]));
    }
    if (minY == CGFLOAT_MAX) return 0.0;
    if (outMinY) *outMinY = minY;
    if (outMaxY) *outMaxY = maxY;
    return maxY - minY;
}

// ===================== 渐变配置 =====================
static NSArray<UIColor *> *PBGradientColors(NSInteger preset) {
    switch (preset) {
        case 0:
            return @[
                PBColorFromHex(@"FF375F", 1.0), PBColorFromHex(@"FF9F0A", 1.0),
                PBColorFromHex(@"FFD60A", 1.0), PBColorFromHex(@"32D74B", 1.0),
                PBColorFromHex(@"32ADE6", 1.0), PBColorFromHex(@"5E5CE6", 1.0),
                PBColorFromHex(@"BF5AF2", 1.0)
            ];
        case 1:
            return @[PBColorFromHex(@"FF9A9E", 1.0), PBColorFromHex(@"F6A6FF", 1.0), PBColorFromHex(@"B490CA", 1.0), PBColorFromHex(@"6A5AF9", 1.0)];
        case 2:
            return @[PBColorFromHex(@"43CEA2", 1.0), PBColorFromHex(@"4FACFE", 1.0), PBColorFromHex(@"2563EB", 1.0), PBColorFromHex(@"7C3AED", 1.0)];
        default:
            return @[PBColorFromHex(@"FFD200", 1.0), PBColorFromHex(@"F7971E", 1.0), PBColorFromHex(@"FF5858", 1.0), PBColorFromHex(@"D6336C", 1.0)];
    }
}

// ===================== PosterBoard 自绘时间2 Label =====================
@interface PBTime2Label : UILabel
@property (nonatomic, copy) NSString *btText;
@property (nonatomic, strong) UIFont *btFont;
@property (nonatomic, strong) UIColor *btColor;
@property (nonatomic, assign) CGFloat btTopInBounds;
@property (nonatomic, assign) CGFloat btTopRelBaseline;
@property (nonatomic, assign) CGFloat btMinYRelBaseline;
@property (nonatomic, assign) CGFloat btLineWidth;
@property (nonatomic, assign) NSInteger btGradientPreset;
- (CGRect)pbInkRectInWindow;
@end

@implementation PBTime2Label
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.clipsToBounds = NO;
        _btColor = UIColor.whiteColor;
        _btGradientPreset = -1;
    }
    return self;
}
- (void)setBtText:(NSString *)s { _btText = [s copy]; [self setNeedsDisplay]; }
- (void)setBtFont:(UIFont *)f { _btFont = f; [self setNeedsDisplay]; }
- (void)setBtColor:(UIColor *)c { _btColor = c; [self setNeedsDisplay]; }
- (void)setBtGradientPreset:(NSInteger)p { _btGradientPreset = p; [self setNeedsDisplay]; }

- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)n {
    (void)n;
    if (!self.btText.length || !self.btFont) return [super textRectForBounds:bounds limitedToNumberOfLines:n];
    return bounds;
}

- (CGRect)pbInkRectInWindow {
    if (!self.superview) return CGRectZero;
    CGFloat h = self.btTopRelBaseline - self.btMinYRelBaseline;
    if (h <= 0.0) h = self.btFont.lineHeight * 0.7;
    CGFloat w = self.btLineWidth > 0.0 ? self.btLineWidth : self.bounds.size.width * 0.8;
    CGRect local = CGRectMake((self.bounds.size.width - w) * 0.5, self.btTopInBounds, w, h);
    return [self convertRect:local toView:nil];
}

- (void)drawTextInRect:(CGRect)rect {
    if (!self.btText.length || !self.btFont) { [super drawTextInRect:rect]; return; }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGFloat topRel = self.btTopRelBaseline > 0.0 ? self.btTopRelBaseline : self.btFont.ascender;
    CGFloat baselineY = rect.size.height - self.btTopInBounds - topRel;

    if (self.btGradientPreset >= 0) {
        NSDictionary *attrs = @{ (id)kCTFontAttributeName: self.btFont };
        NSAttributedString *as = [[NSAttributedString alloc] initWithString:self.btText attributes:attrs];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
        if (!line) return;
        CGFloat lineW = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CGFloat originX = (rect.size.width - lineW) * 0.5;
        CGFloat baselineYView = self.btTopInBounds + topRel;
        CGMutablePathRef unionPath = CGPathCreateMutable();
        NSArray *runs = (__bridge_transfer NSArray *)CTLineGetGlyphRuns(line);
        for (id runObj in runs) {
            CTRunRef run = (__bridge CTRunRef)runObj;
            CFIndex cnt = CTRunGetGlyphCount(run);
            if (cnt <= 0) continue;
            CTRunStatus st = CTRunGetStatus(run);
            CGPoint *positions = (CGPoint *)calloc((size_t)cnt, sizeof(CGPoint));
            CGGlyph *glyphs = (CGGlyph *)calloc((size_t)cnt, sizeof(CGGlyph));
            CFRange range = CFRangeMake(0, cnt);
            if (!(st & kCTRunStatusRightToLeft)) CTRunGetPositions(run, range, positions);
            CTRunGetGlyphs(run, range, glyphs);
            CFDictionaryRef runAttrs = CTRunGetAttributes(run);
            CTFontRef runFont = (CTFontRef)CFDictionaryGetValue(runAttrs, kCTFontAttributeName);
            if (!runFont) runFont = (__bridge CTFontRef)self.btFont;
            for (CFIndex i = 0; i < cnt; i++) {
                CGPathRef gp = CTFontCreatePathForGlyph(runFont, glyphs[i], NULL);
                if (!gp) continue;
                CGPoint p = positions[i];
                CGAffineTransform tr = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, originX + (CGFloat)p.x, baselineYView - (CGFloat)p.y);
                CGPathAddPath(unionPath, &tr, gp);
                CGPathRelease(gp);
            }
            free(positions);
            free(glyphs);
        }
        CFRelease(line);
        if (!CGPathIsEmpty(unionPath)) {
            CGContextSaveGState(ctx);
            CGContextAddPath(ctx, unionPath);
            CGContextClip(ctx);
            NSArray<UIColor *> *cols = PBGradientColors(self.btGradientPreset);
            NSMutableArray *cgCols = [NSMutableArray array];
            for (UIColor *c in cols) [cgCols addObject:(id)c.CGColor];
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGGradientRef grad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cgCols, NULL);
            if (grad) {
                CGPoint sp, ep;
                if (self.btGradientPreset == 0) {
                    sp = CGPointMake(originX, self.btTopInBounds + (topRel - self.btMinYRelBaseline) * 0.5);
                    ep = CGPointMake(originX + lineW, sp.y);
                } else {
                    sp = CGPointMake(0.0, 0.0);
                    ep = CGPointMake(rect.size.width, rect.size.height);
                }
                CGContextDrawLinearGradient(ctx, grad, sp, ep, 0);
                CGGradientRelease(grad);
            }
            CGColorSpaceRelease(space);
            CGContextRestoreGState(ctx);
        }
        CGPathRelease(unionPath);
        return;
    }

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0.0, rect.size.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    NSDictionary *attrs = @{
        (id)kCTFontAttributeName: self.btFont,
        (id)kCTForegroundColorAttributeName: (__bridge id)(self.btColor ?: UIColor.whiteColor).CGColor
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:self.btText attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (line) {
        CGFloat lineW = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CGFloat x = (rect.size.width - lineW) * 0.5;
        CGContextSetTextPosition(ctx, x, baselineY);
        CTLineDraw(line, ctx);
        CFRelease(line);
    }
    CGContextRestoreGState(ctx);
}
@end

// ===================== 预览时间2 绘制与原生时间隐藏 =====================
static UIView *PBFindProminentTimeViewInHost(UIView *host) {
    if (!host) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:host];
    NSInteger budget = 0;
    while (stack.count && budget++ < 800) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (PBClassNameHas(v, @"ProminentTimeView")) return v;
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
}

static UIView *PBFindEditorDisplayHost(void) {
    if (!gPBRootVC || !gPBRootVC.isViewLoaded || !gPBRootVC.view) return nil;
    UIView *rootV = gPBRootVC.view;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:rootV];
    NSInteger budget = 0;
    while (stack.count && budget++ < 1200) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (PBClassNameHas(v, @"ProminentDisplayView")) return v;
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    // 退而求其次：rootVC.view 内找含 ProminentTimeView 的最小容器
    UIView *tv = PBFindProminentTimeViewInHost(rootV);
    return tv ? tv.superview : nil;
}

static NSString *PBCurrentTimeText(void) {
    @try {
        UIView *host = gPBLabelHost;
        if (host) {
            UIView *tv = PBFindProminentTimeViewInHost(host);
            id ts = PBCallObject(tv, NSSelectorFromString(@"timeString"));
            if ([ts isKindOfClass:[NSString class]] && ((NSString *)ts).length >= 3) return ts;
            id strObj = PBCallObject(tv, @selector(text));
            if ([strObj isKindOfClass:[NSString class]] && ((NSString *)strObj).length >= 3) return strObj;
        }
    } @catch (__unused NSException *e) {}
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm";
    return [fmt stringFromDate:[NSDate date]];
}

static UIFont *PBGetNativeTimeFont(UIView *tv) {
    if (!tv) return nil;
    SEL sels[4] = { NSSelectorFromString(@"primaryFont"), NSSelectorFromString(@"baseFont"), @selector(font), NSSelectorFromString(@"selectedFont") };
    for (int i = 0; i < 4; i++) {
        id f = PBCallObject(tv, sels[i]);
        if ([f isKindOfClass:[UIFont class]]) return f;
    }
    for (UIView *sub in tv.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            UIFont *f = [(UILabel *)sub font];
            if (f) return f;
        }
    }
    return nil;
}

static PBTime2Label *PBGetTime2LabelOnHost(UIView *host) {
    if (!host) return nil;
    PBTime2Label *lbl = objc_getAssociatedObject(host, kPBLabelAssocKey);
    if (!lbl) {
        lbl = [[PBTime2Label alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(host, kPBLabelAssocKey, lbl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (lbl.superview != host) [host addSubview:lbl];
    return lbl;
}

static void PBApplyPBTime2FontAndLayout(void) {
    UIView *host = gPBLabelHost;
    if (!host || !host.window) return;
    PBTime2Label *lbl = PBGetTime2LabelOnHost(host);
    if (!lbl) return;

    NSString *timeText = PBCurrentTimeText();
    lbl.btText = timeText;
    UIFont *vf = PBMakeFont(gPBFontSize, gPBHght, gPBWidthAxis, gPBWeight);
    if (!vf) vf = [UIFont systemFontOfSize:gPBFontSize weight:UIFontWeightRegular];
    lbl.btFont = vf;
    lbl.btColor = gPBColor ?: UIColor.whiteColor;
    lbl.btGradientPreset = gPBGradientPreset;

    CGFloat mn = 0.0, mx = 0.0;
    PBMeasureInk(vf, &mn, &mx, timeText);
    if (mx <= 0.0) PBMeasureInk(vf, &mn, &mx, @"10:88");
    lbl.btTopRelBaseline = (mx > 0.0 ? mx : gPBFontSize * 0.72);
    lbl.btMinYRelBaseline = mn;

    NSDictionary *attrs = @{ (id)kCTFontAttributeName: vf };
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:timeText attributes:attrs]);
    CGFloat lineW = line ? (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL) : host.bounds.size.width * 0.7;
    if (line) CFRelease(line);
    lbl.btLineWidth = lineW;

    CGFloat labelH = ceil(gPBFontSize * 2.4);
    CGFloat labelW = MAX(host.bounds.size.width, lineW + 40.0);
    UIView *tv = PBFindProminentTimeViewInHost(host);
    CGFloat targetGlyphTopWin = -1.0;
    if (tv) {
        CGRect tvWin = [tv convertRect:tv.bounds toView:nil];
        UIFont *nf = PBGetNativeTimeFont(tv);
        if (nf && tvWin.size.height > 10.0) {
            CGFloat natMn = 0.0, natMx = 0.0;
            PBMeasureInk(nf, &natMn, &natMx, @"10:88");
            CGFloat natInkH = (natMx - natMn) > 10.0 ? (natMx - natMn) : nf.capHeight;
            CGFloat natAsc = nf.ascender, natDesc = -nf.descender;
            CGFloat natLineH = natAsc + natDesc;
            CGFloat topInsideLineBox = (tvWin.size.height - natLineH) * 0.5 + (natAsc - natInkH);
            if (topInsideLineBox >= -20.0 && topInsideLineBox < tvWin.size.height * 0.6) {
                targetGlyphTopWin = tvWin.origin.y + topInsideLineBox;
            }
        }
        if (targetGlyphTopWin < 0.0) targetGlyphTopWin = tvWin.origin.y + tvWin.size.height * 0.16;
        CGPoint hostOriginWin = [host convertPoint:CGPointZero toView:nil];
        CGFloat localCX = CGRectGetMidX(tvWin) - hostOriginWin.x;
        CGFloat labelX = localCX - labelW * 0.5;
        if (labelW <= host.bounds.size.width + 2.0) labelX = (host.bounds.size.width - labelW) * 0.5;
        CGFloat localTop = targetGlyphTopWin - hostOriginWin.y - (gPBFontSize * 0.04);
        lbl.frame = CGRectMake(labelX, localTop, labelW, labelH);
    } else {
        CGFloat labelX = host.bounds.size.width * gPBCenterX - labelW * 0.5;
        lbl.frame = CGRectMake(labelX, gPBTopY - (gPBFontSize * 0.04), labelW, labelH);
    }
    lbl.btTopInBounds = gPBFontSize * 0.04;
    [host bringSubviewToFront:lbl];
    [lbl setNeedsDisplay];
}

static void PBSetNativeTimeSuppressed(UIView *host, BOOL suppress) {
    if (!host) return;
    UIView *tv = PBFindProminentTimeViewInHost(host);
    if (!tv) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (suppress) {
        NSNumber *origOp = objc_getAssociatedObject(tv, kPBNativeTimeOrigOpacityKey);
        if (!origOp) {
            origOp = @((float)tv.layer.opacity);
            objc_setAssociatedObject(tv, kPBNativeTimeOrigOpacityKey, origOp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        tv.layer.opacity = 0.0f; // 只压 timeView 自身 layer（层叠透明自动遮住全部子视图），不动子层原 opacity
    } else {
        NSNumber *origOp = objc_getAssociatedObject(tv, kPBNativeTimeOrigOpacityKey);
        tv.layer.opacity = origOp ? (float)origOp.floatValue : 1.0f;
        objc_setAssociatedObject(tv, kPBNativeTimeOrigOpacityKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [CATransaction commit];
}

// ===================== 原生 reticle 时间框拉伸（只改原生框，不画外框） =====================
static UIView *PBFindTitleReticle(UIViewController *rootVC, UIView *host) {
    if (!rootVC || !rootVC.isViewLoaded || !rootVC.view) return nil;
    id kv = PBKVC(rootVC, @"titleReticleView");
    if ([kv isKindOfClass:[UIView class]]) return (UIView *)kv;
    CGRect refR = CGRectZero;
    if (host) {
        UIView *tv = PBFindProminentTimeViewInHost(host);
        if (tv) refR = [tv convertRect:tv.bounds toView:nil];
    }
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:rootVC.view];
    UIView *best = nil;
    CGFloat bestScore = 1e9;
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]);
        if ([cn containsString:@"Reticle"] && ![cn containsString:@"Complication"] && ![cn containsString:@"complication"]) {
            CGRect r = [v convertRect:v.bounds toView:nil];
            CGFloat score = refR.size.height > 0 ? fabs(CGRectGetMidY(r) - CGRectGetMidY(refR)) : r.origin.y;
            if (score < bestScore) { bestScore = score; best = v; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}

static void PBStoreReticleOriginal(UIView *ret) {
    if (!ret || objc_getAssociatedObject(ret, kPBRetOrigFrameKey)) return;
    objc_setAssociatedObject(ret, kPBRetOrigFrameKey, [NSValue valueWithCGRect:ret.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *layerMeta = [NSMutableArray array];
    for (CALayer *sub in ret.layer.sublayers) {
        if ([sub isKindOfClass:[CAShapeLayer class]]) {
            CAShapeLayer *sh = (CAShapeLayer *)sub;
            NSMutableDictionary *meta = [NSMutableDictionary dictionary];
            meta[@"frame"] = [NSValue valueWithCGRect:sh.frame];
            if (sh.path) meta[@"path"] = (__bridge id)sh.path;
            [layerMeta addObject:meta];
        } else {
            [layerMeta addObject:@{ @"frame": [NSValue valueWithCGRect:sub.frame] }];
        }
    }
    objc_setAssociatedObject(ret, kPBRetOrigLayersKey, layerMeta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    PBLog([NSString stringWithFormat:@"[RETICLE] 记录原生框 frame=%@ 子层数=%lu super=%@", NSStringFromCGRect(ret.frame), (unsigned long)ret.layer.sublayers.count, NSStringFromClass([ret.superview class])]);
}

static void PBRestoreReticle(UIView *ret) {
    if (!ret) return;
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    if (!origVal) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ret.frame = origVal.CGRectValue;
    NSArray *metas = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
    NSUInteger idx = 0;
    for (CALayer *sub in ret.layer.sublayers) {
        if (idx >= metas.count) break;
        NSDictionary *m = metas[idx++];
        NSValue *fv = m[@"frame"];
        if (fv) sub.frame = fv.CGRectValue;
        if ([sub isKindOfClass:[CAShapeLayer class]] && m[@"path"]) {
            ((CAShapeLayer *)sub).path = (__bridge CGPathRef)m[@"path"];
        }
    }
    [ret setNeedsLayout];
    [CATransaction commit];
}

static void PBApplyReticleStretch(CGFloat targetBottomWin, BOOL stretch) {
    UIView *ret = PBFindTitleReticle(gPBRootVC, gPBLabelHost);
    if (!ret || !ret.superview) {
        if (ret && !stretch) PBRestoreReticle(ret);
        return;
    }
    PBStoreReticleOriginal(ret);
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    CGRect origF = origVal ? origVal.CGRectValue : ret.frame;
    if (!stretch) { PBRestoreReticle(ret); return; }

    CGRect retWin = [ret convertRect:ret.bounds toView:nil];
    if (retWin.size.height < 10.0) return;
    CGPoint botLocal = [ret.superview convertPoint:CGPointMake(CGRectGetMidX(retWin), targetBottomWin) fromView:nil];
    CGFloat newH = botLocal.y - origF.origin.y;
    if (newH < origF.size.height) newH = origF.size.height;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ret.frame = CGRectMake(origF.origin.x, origF.origin.y, origF.size.width, newH);
    [ret setNeedsLayout];
    [ret layoutIfNeeded];

    NSArray *metas = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
    NSUInteger idx = 0;
    CGFloat origBoundsH = origF.size.height > 1.0 ? origF.size.height : ret.bounds.size.height;
    for (CALayer *sub in ret.layer.sublayers) {
        NSDictionary *m = idx < metas.count ? metas[idx] : nil;
        idx++;
        if (!m || ![sub isKindOfClass:[CAShapeLayer class]]) continue;
        NSValue *fv = m[@"frame"];
        if (!fv) continue;
        CGRect of = fv.CGRectValue;
        if (of.size.height < 4.0) continue;
        CAShapeLayer *sh = (CAShapeLayer *)sub;
        if (sh.path) {
            CGFloat insetX = MAX(0.0, of.origin.x);
            CGFloat insetY = MAX(0.0, MIN(16.0, fabs(of.origin.y - origF.origin.y) < 20.0 ? (of.origin.y - origF.origin.y) : of.origin.y));
            CGFloat nh = MAX(8.0, ret.bounds.size.height - 2.0 * insetY);
            CGFloat nw = MAX(10.0, ret.bounds.size.width - 2.0 * insetX);
            CGRect shb = CGRectMake(insetX, insetY, nw, nh);
            CGFloat rad = MIN(28.0, MIN(shb.size.width, shb.size.height) * 0.28);
            sh.frame = shb;
            sh.path = [UIBezierPath bezierPathWithRoundedRect:sh.bounds cornerRadius:rad].CGPath;
        } else {
            sh.frame = CGRectMake(of.origin.x, of.origin.y, of.size.width, MAX(8.0, ret.bounds.size.height - of.origin.y * 2.0));
        }
        (void)origBoundsH;
    }
    [CATransaction commit];
}

// ===================== iOS 26 弯钩玻璃把手（LockStretch26 精确参数） =====================
@interface PBHandleButton : UIButton
@end
@implementation PBHandleButton
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -7.0, -7.0), point); // 视觉 32x32，触控热区 46x46
}
@end

@interface PBHandleController : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)ensureHandleInRootView:(UIView *)rootView;
- (void)hideHandle;
- (void)restoreEditorGestures;
@end

static PBHandleController *gPBHandleCtrl = nil;

@implementation PBHandleController
+ (instancetype)shared {
    if (!gPBHandleCtrl) gPBHandleCtrl = [[PBHandleController alloc] init];
    return gPBHandleCtrl;
}

- (void)ensureHandleInRootView:(UIView *)rootView {
    if (!rootView) return;
    PBHandleButton *btn = objc_getAssociatedObject(rootView, kPBHandleAssocKey);
    if (!btn) {
        btn = [PBHandleButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, 0, 32.0, 32.0);
        btn.backgroundColor = UIColor.clearColor;
        btn.accessibilityLabel = @"LockTime 时间拉长把手";

        UIBezierPath *path = [UIBezierPath bezierPath];
        [path moveToPoint:CGPointMake(7.0, 25.0)];
        [path addCurveToPoint:CGPointMake(25.0, 7.0) controlPoint1:CGPointMake(19.0, 25.0) controlPoint2:CGPointMake(25.0, 19.0)];

        CAShapeLayer *shape = [CAShapeLayer layer];
        shape.frame = CGRectMake(0, 0, 32.0, 32.0);
        shape.path = path.CGPath;
        shape.fillColor = UIColor.clearColor.CGColor;
        shape.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
        shape.lineWidth = 9.0;
        shape.lineCap = kCALineCapRound;
        shape.shadowColor = UIColor.whiteColor.CGColor;
        shape.shadowOpacity = 0.35f;
        shape.shadowRadius = 1.0;
        [btn.layer addSublayer:shape];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.maximumNumberOfTouches = 1;
        pan.minimumNumberOfTouches = 1;
        pan.cancelsTouchesInView = YES;
        pan.delaysTouchesBegan = NO;
        pan.delaysTouchesEnded = NO;
        pan.delegate = self;
        [btn addGestureRecognizer:pan];

        objc_setAssociatedObject(rootView, kPBHandleAssocKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        PBLog(@"[HANDLE] PB 弯钩把手已创建（曲线(7,25)->(25,7) cp(19,25),(25,19) lw=9 圆头 白0.55 影0.35）");
    }
    if (btn.superview != rootView) [rootView addSubview:btn];
    [rootView bringSubviewToFront:btn];
    gPBHandleView = btn;
}

- (void)hideHandle {
    UIView *btn = gPBHandleView;
    if (!btn && gPBRootVC && gPBRootVC.view) btn = objc_getAssociatedObject(gPBRootVC.view, kPBHandleAssocKey);
    if (btn) {
        btn.hidden = YES;
        [self restoreEditorGestures];
    }
}

- (void)restoreEditorGestures {
    for (UIGestureRecognizer *gr in gPBDisabledGestures) {
        @try { gr.enabled = YES; } @catch (__unused NSException *e) {}
    }
    gPBDisabledGestures = nil;
}

- (void)suppressEditorGestures {
    if (gPBDisabledGestures.count) return;
    gPBDisabledGestures = [NSMutableArray array];
    @try {
        id editor = PBKVC(gPBRootVC, @"editor");
        id ges = PBKVC(editor, @"prioritizedGestures") ?: PBKVC(gPBRootVC, @"prioritizedGestures");
        if ([ges isKindOfClass:[NSArray class]]) {
            for (id item in ges) {
                UIGestureRecognizer *gr = nil;
                if ([item isKindOfClass:[UIGestureRecognizer class]]) gr = item;
                else gr = PBKVC(item, @"gestureRecognizer");
                if (gr && gr.isEnabled) {
                    BOOL isOurs = NO;
                    for (UIGestureRecognizer *ownGr in gPBHandleView.gestureRecognizers) if (ownGr == gr) isOurs = YES;
                    if (!isOurs) { gr.enabled = NO; [gPBDisabledGestures addObject:gr]; }
                }
            }
        }
        SEL disSel = NSSelectorFromString(@"disableSwitchingLooksForReason:");
        if (editor && [editor respondsToSelector:disSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(editor, disSel, @"timeResizing");
        }
        PBLog([NSString stringWithFormat:@"[HANDLE] Began 禁用编辑手势数=%lu", (unsigned long)gPBDisabledGestures.count]);
    } @catch (__unused NSException *e) {}
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    @try {
        if (!gPBSessionActive || gPBSelectedFontIdx > 0 || !gPBRootVC || !gPBRootVC.view) return;
        UIView *rootV = gPBRootVC.view;
        CGFloat y = [pan locationInView:rootV].y;
        if (pan.state == UIGestureRecognizerStateBegan) {
            gPBDragging = YES;
            gPBDragStartY = y;
            gPBDragStartHGHT = gPBHght;
            gPBStretchPeak = MAX(gPBStretchPeak, gPBHght);
            [self suppressEditorGestures];
            PBLog([NSString stringWithFormat:@"[HANDLE] Began startY=%.1f startHGHT=%.1f", y, gPBHght]);
        } else if (pan.state == UIGestureRecognizerStateChanged || pan.state == UIGestureRecognizerStateEnded ||
                   pan.state == UIGestureRecognizerStateCancelled || pan.state == UIGestureRecognizerStateFailed) {
            CGFloat dy = y - gPBDragStartY;
            UIFont *fA = PBMakeFont(gPBFontSize, 100.0, gPBWidthAxis, gPBWeight);
            UIFont *fB = PBMakeFont(gPBFontSize, 500.0, gPBWidthAxis, gPBWeight);
            CGFloat hA = PBMeasureInk(fA, NULL, NULL, @"10:88");
            CGFloat hB = PBMeasureInk(fB, NULL, NULL, @"10:88");
            CGFloat slope = (hB - hA) / 400.0;
            if (slope < 0.15) slope = 0.60;
            CGFloat newH = MAX((CGFloat)kPBHGHTMin, MIN((CGFloat)kPBHGHTMax, round(gPBDragStartHGHT + dy / slope)));
            gPBHght = newH;

            if (newH > gPBStretchPeak) gPBStretchPeak = newH;
            BOOL shouldPush = NO;
            if (newH <= 112.0 || newH < gPBStretchPeak - 1.5) shouldPush = NO;
            else if (newH > MAX(118.0, gPBEntryHGHT + 4.0)) shouldPush = YES;
            else shouldPush = gPBWidgetsPushedBottom;
            BOOL pushChanged = (shouldPush != gPBWidgetsPushedBottom);
            gPBWidgetsPushedBottom = shouldPush;

            PBApplyPBTime2FontAndLayout();
            PBPositionHandleAndStretchReticle();

            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            if (pushChanged || now - gPBLastStateWriteAt >= 0.032 || pan.state != UIGestureRecognizerStateChanged) {
                gPBLastStateWriteAt = now;
                PBUpdateState(@{
                    @"active": @YES, @"ping": @(now), @"hght": @(newH),
                    @"fontIdx": @(gPBSelectedFontIdx), @"stretchBottom": @(gPBWidgetsPushedBottom)
                }, YES);
            }
            if (pan.state != UIGestureRecognizerStateChanged) {
                PBMergePrefs(@{ @"BTHeight": @((NSInteger)lround(newH)) }, YES);
                PBLog([NSString stringWithFormat:@"[HANDLE] %@ HGHT=%.0f dy=%.1f slope=%.3f pushBottom=%d",
                       pan.state == UIGestureRecognizerStateEnded ? @"Ended" : @"Cancel", newH, dy, slope, gPBWidgetsPushedBottom]);
                gPBDragging = NO;
                [self restoreEditorGestures];
            }
        }
    } @catch (__unused NSException *e) {
        PBLog([NSString stringWithFormat:@"[HANDLE] pan 异常：%@", e]);
    }
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    (void)gr;
    return (gPBSessionActive && gPBSelectedFontIdx == 0);
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)gr; (void)other;
    return NO;
}
@end

static void PBPositionHandleAndStretchReticle(void) {
    if (sInPBLayoutSync) return;
    sInPBLayoutSync = YES;
    @try {
    UIViewController *vc = gPBRootVC;
    if (!vc || !vc.isViewLoaded || !vc.view || !vc.view.window || !gPBSessionActive) {
        [gPBHandleCtrl hideHandle];
        return;
    }
    PBApplyPBTime2FontAndLayout();
    BOOL font1 = (gPBSelectedFontIdx == 0);

    UIView *host = gPBLabelHost;
    PBTime2Label *lbl = host ? objc_getAssociatedObject(host, kPBLabelAssocKey) : nil;
    CGRect inkWin = lbl ? [lbl pbInkRectInWindow] : CGRectZero;
    UIView *ret = PBFindTitleReticle(vc, host);
    if (ret) PBStoreReticleOriginal(ret);
    NSValue *origRetVal = ret ? objc_getAssociatedObject(ret, kPBRetOrigFrameKey) : nil;

    if (!font1) {
        [gPBHandleCtrl hideHandle];
        PBApplyReticleStretch(0.0, NO);
        PBSetNativeTimeSuppressed(host, NO);
        if (lbl) lbl.hidden = YES;
        return;
    }

    PBSetNativeTimeSuppressed(host, YES);
    if (lbl) lbl.hidden = NO;

    CGFloat targetBoxBottomWin = CGRectGetMaxY(inkWin) + 13.0;
    PBApplyReticleStretch(targetBoxBottomWin, YES);

    [gPBHandleCtrl ensureHandleInRootView:vc.view];
    UIView *btn = gPBHandleView;
    if (!btn) return;
    btn.hidden = NO;

    CGFloat boxRightWin = CGRectGetMaxX(inkWin) + 22.0;
    if (ret && origRetVal) {
        CGRect origWin = [ret.superview convertRect:origRetVal.CGRectValue toView:nil];
        if (origWin.size.width > 40.0) boxRightWin = CGRectGetMaxX(origWin);
    }
    CGFloat ox = boxRightWin - 16.0;
    CGFloat oy = CGRectGetMaxY(inkWin) - 12.0;
    CGPoint localO = [vc.view convertPoint:CGPointMake(ox, oy) fromView:nil];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    btn.frame = CGRectMake(localO.x, localO.y, 32.0, 32.0);
    [CATransaction commit];
    [vc.view bringSubviewToFront:btn];

    static NSTimeInterval sLastPosLog = 0.0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - sLastPosLog > 1.5) {
        sLastPosLog = now;
        PBLog([NSString stringWithFormat:@"[HANDLE] pos win=(%.1f,%.1f) inkBottom=%.1f boxRight=%.1f HGHT=%.0f ret=%@",
              ox, oy, CGRectGetMaxY(inkWin), boxRightWin, gPBHght, ret ? NSStringFromCGRect(ret.frame) : @"nil"]);
    }
    } @finally { sInPBLayoutSync = NO; }
}

static void PBApplyFontModeVisuals(void) {
    UIView *host = gPBLabelHost;
    if (!host) return;
    if (gPBSelectedFontIdx > 0) {
        PBTime2Label *lbl = objc_getAssociatedObject(host, kPBLabelAssocKey);
        if (lbl) lbl.hidden = YES;
        PBSetNativeTimeSuppressed(host, NO);
        PBApplyReticleStretch(0.0, NO);
        [gPBHandleCtrl hideHandle];
    } else {
        PBPositionHandleAndStretchReticle();
    }
}

static void PBWriteFontIdxPrefs(NSInteger idx, NSString *reason) {
    idx = MAX(0, idx);
    BOOL changed = (idx != gPBSelectedFontIdx);
    gPBSelectedFontIdx = idx;
    PBMergePrefs(@{ @"NativeTimeFontIdx": @(idx) }, YES);
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    PBUpdateState(@{
        @"active": @YES, @"ping": @(now), @"fontIdx": @(idx), @"hght": @(gPBHght),
        @"stretchBottom": @((idx == 0) && gPBWidgetsPushedBottom)
    }, YES);
    PBApplyFontModeVisuals();
    if (changed) {
        PBLog([NSString stringWithFormat:@"[NATIVE-FONT] 字体索引切换 idx=%ld (%@) -> %@", (long)idx, reason ?: @"", idx == 0 ? @"时间2自绘+把手" : @"原生选中字体"]);
    }
}

// ===================== 字体缩略卡识别（不看蓝框：tap 真实索引 + cfg 字体匹配） =====================
static BOOL PBViewHasDigitLabel(UIView *v, UILabel **outLabel) {
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)v text];
        if (t.length >= 1 && t.length <= 4) {
            NSCharacterSet *nonDigit = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
            if ([t rangeOfCharacterFromSet:nonDigit].location == NSNotFound) {
                if (outLabel) *outLabel = (UILabel *)v;
                return YES;
            }
        }
    }
    for (UIView *sub in v.subviews) {
        UILabel *inner = nil;
        if (PBViewHasDigitLabel(sub, &inner)) { if (outLabel) *outLabel = inner; return YES; }
    }
    return NO;
}

static BOOL PBViewSelectedSignal(UIView *v) {
    @try {
        if (v.layer.borderWidth >= 0.8 && v.layer.borderColor) {
            CGFloat r = 0, g = 0, b = 0, a = 0;
            if ([[UIColor colorWithCGColor:v.layer.borderColor] getRed:&r green:&g blue:&b alpha:&a]) {
                if (b > 0.65 && b - r > 0.15) return YES;
            }
        }
        if (PBCallBoolGetter(v, @selector(isSelected), NO)) return YES;
    } @catch (__unused NSException *e) {}
    return NO;
}

static NSArray<UIView *> *PBDetectFontCardRow(UIView *fcView) {
    if (!fcView || !fcView.window) return nil;
    CGRect fcR = [fcView convertRect:fcView.bounds toView:nil];
    NSMutableArray<UIView *> *cands = [NSMutableArray array];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:fcView];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (v != fcView && (v.isHidden || v.alpha < 0.1)) continue;
        if ([v isKindOfClass:[UISlider class]] || [v isKindOfClass:[UISwitch class]] || [v isKindOfClass:[UILabel class]]) continue;
        if (v != fcView && v.superview) {
            CGRect r = [v convertRect:v.bounds toView:nil];
            CGFloat w = r.size.width, h = r.size.height;
            if (w >= 38.0 && w <= 100.0 && h >= 38.0 && h <= 112.0 && w / h > 0.55 && w / h < 1.9) {
                NSString *cn = NSStringFromClass([v class]);
                BOOL nameHit = ([cn containsString:@"Font"] || [cn containsString:@"Preview"] || [cn containsString:@"Card"] || [cn containsString:@"Cell"]);
                if (nameHit || PBViewHasDigitLabel(v, NULL) || [v isKindOfClass:[UIButton class]]) {
                    [cands addObject:v];
                }
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    if (cands.count < 2) return nil;

    [cands sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGRect ra = [a convertRect:a.bounds toView:nil], rb = [b convertRect:b.bounds toView:nil];
        if (fabs(ra.origin.y - rb.origin.y) > 1.0) return ra.origin.y < rb.origin.y ? NSOrderedAscending : NSOrderedDescending;
        return ra.origin.x < rb.origin.x ? NSOrderedAscending : (ra.origin.x > rb.origin.x ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableArray<NSMutableArray<UIView *> *> *rows = [NSMutableArray array];
    for (UIView *v in cands) {
        CGRect r = [v convertRect:v.bounds toView:nil];
        if (r.origin.y < fcR.origin.y + 20.0) continue;
        BOOL placed = NO;
        for (NSMutableArray<UIView *> *row in rows) {
            CGRect rr0 = [row.firstObject convertRect:row.firstObject.bounds toView:nil];
            if (fabs(r.origin.y - rr0.origin.y) < 12.0) { [row addObject:v]; placed = YES; break; }
        }
        if (!placed) [rows addObject:[NSMutableArray arrayWithObject:v]];
    }
    NSMutableArray<UIView *> *bestRow = nil;
    NSInteger bestScore = -1000;
    for (NSMutableArray<UIView *> *row in rows) {
        if (row.count < 2) continue;
        [row sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat xa = [a convertRect:a.bounds toView:nil].origin.x, xb = [b convertRect:b.bounds toView:nil].origin.x;
            return xa < xb ? NSOrderedAscending : (xa > xb ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<UIView *> *dedup = [NSMutableArray array];
        for (UIView *v in row) {
            CGFloat vx = [v convertRect:v.bounds toView:nil].origin.x;
            CGFloat lastX = dedup.count ? [dedup.lastObject convertRect:dedup.lastObject.bounds toView:nil].origin.x : -1000;
            if (vx - lastX > 12.0) [dedup addObject:v];
        }
        if (dedup.count < 2) continue;
        BOOL selFound = NO;
        for (UIView *v in dedup) if (PBViewSelectedSignal(v)) { selFound = YES; break; }
        NSInteger score = (NSInteger)dedup.count * 10 + (selFound ? 40 : 0);
        if (score > bestScore) { bestScore = score; bestRow = dedup; }
    }
    return bestRow;
}

@interface PBFontCardTapHandler : NSObject <UIGestureRecognizerDelegate>
- (void)onCardTap:(UITapGestureRecognizer *)gr;
@end
static PBFontCardTapHandler *gPBFontCardTapHandler = nil;

@implementation PBFontCardTapHandler
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    if (!gPBSessionActive) return NO;
    UIView *view = gr.view;
    if (!view) return NO;
    CGPoint pWin = [view convertPoint:[gr locationInView:view] toView:nil];
    NSArray<UIView *> *row = PBDetectFontCardRow(view);
    for (UIView *card in row) {
        CGRect r = [card convertRect:card.bounds toView:nil];
        if (CGRectContainsPoint(CGRectInset(r, -5.0, -5.0), pWin)) return YES;
    }
    return NO; // 点在色点/滑杆/空白区域绝不启动 tap，杜绝误切字体
}
- (void)onCardTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateEnded) return;
    @try {
        UIView *view = gr.view;
        CGPoint pScreen = [view convertPoint:[gr locationInView:view] toView:nil];
        UIView *hitView = [view hitTest:[view convertPoint:pScreen fromView:nil] withEvent:nil];
        NSArray<UIView *> *row = PBDetectFontCardRow(view);
        if (row.count < 2) return;
        NSInteger bestIdx = -1;
        for (NSInteger i = 0; i < (NSInteger)row.count; i++) {
            UIView *card = row[i];
            CGRect r = [card convertRect:card.bounds toView:nil];
            if (hitView && (hitView == card || [hitView isDescendantOfView:card])) { bestIdx = i; break; }
            if (CGRectContainsPoint(CGRectInset(r, -5.0, -5.0), pScreen)) { bestIdx = i; break; }
        }
        if (bestIdx >= 0) {
            gPBLastTapAt = [[NSDate date] timeIntervalSince1970];
            PBWriteFontIdxPrefs(bestIdx, @"tap-font-card");
        }
    } @catch (__unused NSException *e) {}
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)gr; (void)other; return YES;
}
@end

static NSInteger PBMatchFontIndexFromConfig(id cfg, NSArray<UIView *> *row) {
    if (!cfg || row.count < 2) return -1;
    @try {
        UIFont *nf = nil;
        id fObj = PBCallObject(cfg, @selector(font));
        if ([fObj isKindOfClass:[UIFont class]]) nf = fObj;
        id descObj = PBKVC(cfg, @"fontDescription");
        NSString *fontName = nf.fontName;
        if (!fontName.length && [descObj isKindOfClass:[NSString class]]) fontName = descObj;
        if (!fontName.length) return -1;
        for (NSInteger i = 0; i < (NSInteger)row.count; i++) {
            UILabel *lab = nil;
            if (PBViewHasDigitLabel(row[i], &lab) && lab.font) {
                NSString *cf = lab.font.fontName ?: @"";
                if (cf.length && [cf isEqualToString:fontName]) return i;
            }
        }
    } @catch (__unused NSException *e) {}
    return -1;
}

static void PBScanFontCards(void) {
    @try {
        if (!gPBSessionActive) return;
        UIViewController *targetVC = nil;
        NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
        for (UIWindowScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in sc.windows) if (w && !w.isHidden && w.alpha > 0.1) [wins addObject:w];
        }
        for (UIWindow *w in wins) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            while (stack.count && !targetVC) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                id resp = v.nextResponder;
                while (resp) {
                    if ([resp isKindOfClass:[UIViewController class]]) {
                        NSString *cn = NSStringFromClass([resp class]);
                        if (([cn containsString:@"FontAndColorPicker"] || [cn containsString:@"FontAndContentStylePicker"]) && ((UIViewController *)resp).view.window) {
                            targetVC = (UIViewController *)resp;
                        }
                        break;
                    }
                    resp = [resp nextResponder];
                }
                for (UIView *s in v.subviews) [stack addObject:s];
            }
            if (targetVC) break;
        }
        if (targetVC) {
            UIView *v = targetVC.view;
            if (!objc_getAssociatedObject(v, kPBFontTapGRKey)) {
                if (!gPBFontCardTapHandler) gPBFontCardTapHandler = [[PBFontCardTapHandler alloc] init];
                UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gPBFontCardTapHandler action:@selector(onCardTap:)];
                tap.cancelsTouchesInView = NO;
                tap.delaysTouchesBegan = NO;
                tap.delaysTouchesEnded = NO;
                tap.delegate = gPBFontCardTapHandler;
                [v addGestureRecognizer:tap];
                objc_setAssociatedObject(v, kPBFontTapGRKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                PBLog([NSString stringWithFormat:@"[NATIVE-FONT] 字体卡 tap 监听已挂载到 %@", NSStringFromClass([targetVC class])]);
            }
            NSArray<UIView *> *row = PBDetectFontCardRow(v);
            if (row.count >= 2) gPBLastFontRow = row;
        }
    } @catch (__unused NSException *e) {}
}

// ===================== 玻璃强度滑杆（原位替换原生色滑杆）+ 彩虹渐变圆点 =====================
@interface PBGlassSliderRow : UIView
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *tagLabel;
@property (nonatomic, strong) UILabel *valLabel;
@property (nonatomic, assign) CGFloat rowHeight;
@end

@implementation PBGlassSliderRow
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        _rowHeight = 40.0;
        _tagLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 0, 34, 40)];
        _tagLabel.text = @"玻璃";
        _tagLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
        _tagLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
        [self addSubview:_tagLabel];

        _valLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 36, 40)];
        _valLabel.textAlignment = NSTextAlignmentRight;
        _valLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightRegular];
        _valLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
        [self addSubview:_valLabel];

        _slider = [[UISlider alloc] initWithFrame:CGRectZero];
        _slider.minimumValue = 0.0f;
        _slider.maximumValue = 100.0f;
        _slider.continuous = YES;
        _slider.minimumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        _slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        [self addSubview:_slider];
    }
    return self;
}
- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, self.rowHeight > 0 ? self.rowHeight : 40.0);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.tagLabel.frame = CGRectMake(14.0, 0, 34.0, h);
    self.valLabel.frame = CGRectMake(w - 46.0, 0, 34.0, h);
    self.slider.frame = CGRectMake(50.0, 0, MAX(40.0, w - 102.0), h);
}
@end

@interface PBRainbowTarget : NSObject
+ (instancetype)shared;
- (void)glassChanged:(UISlider *)s;
- (void)glassTouchUp:(UISlider *)s;
- (void)rainbowTap:(UIButton *)btn;
@end
static PBRainbowTarget *gPBRainbowTarget = nil;
static NSTimeInterval gPBLastGlassPostAt = 0.0;

@implementation PBRainbowTarget
+ (instancetype)shared {
    if (!gPBRainbowTarget) gPBRainbowTarget = [[PBRainbowTarget alloc] init];
    return gPBRainbowTarget;
}
- (void)applyGlassPct:(CGFloat)pct touchUp:(BOOL)up sender:(UISlider *)s {
    pct = MAX(0.0, MIN(100.0, round(pct)));
    PBGlassSliderRow *row = (PBGlassSliderRow *)s.superview;
    if ([row isKindOfClass:[PBGlassSliderRow class]]) {
        row.valLabel.text = [NSString stringWithFormat:@"%.0f%%", pct];
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL shouldPost = up || (now - gPBLastGlassPostAt >= 0.12);
    if (shouldPost) gPBLastGlassPostAt = now;
    PBMergePrefs(@{
        @"GlassStrength": @((NSInteger)pct),
        @"GlassEnabled": @(pct > 0.5 ? 1 : 0)
    }, shouldPost);
    if (up) {
        PBLog([NSString stringWithFormat:@"[GLASS-SLIDER] PB 玻璃强度松手 pct=%.0f", pct]);
    }
}
- (void)glassChanged:(UISlider *)s { [self applyGlassPct:s.value touchUp:NO sender:s]; }
- (void)glassTouchUp:(UISlider *)s { [self applyGlassPct:s.value touchUp:YES sender:s]; }

- (void)rainbowTap:(UIButton *)btn {
    (void)btn;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    gPBLastRainbowTapAt = now;
    NSInteger next = (gPBGradientPreset + 1) % 4;
    gPBGradientPreset = next;
    PBMergePrefs(@{ @"GradientPreset": @(next) }, YES);
    PBApplyPBTime2FontAndLayout();
    [btn.superview setNeedsLayout];
    PBLog([NSString stringWithFormat:@"[GRADIENT] 彩虹圆点点击 -> preset=%ld", (long)next]);
}
@end

static UIButton *PBCreateRainbowDotButton(CGFloat size) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(0, 0, size, size);
    btn.layer.cornerRadius = size * 0.5;
    btn.layer.masksToBounds = NO;

    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = CGRectMake(0, 0, size, size);
    g.cornerRadius = size * 0.5;
    g.masksToBounds = YES;
    g.type = kCAGradientLayerConic;
    g.startPoint = CGPointMake(0.5, 0.5);
    g.endPoint = CGPointMake(1.0, 0.5);
    g.colors = @[
        (id)[UIColor colorWithRed:1.0 green:0.23 blue:0.19 alpha:1].CGColor,
        (id)[UIColor colorWithRed:1.0 green:0.62 blue:0.04 alpha:1].CGColor,
        (id)[UIColor colorWithRed:1.0 green:0.84 blue:0.04 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.19 green:0.69 blue:0.90 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.35 green:0.34 blue:0.84 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.69 green:0.32 blue:0.87 alpha:1].CGColor,
        (id)[UIColor colorWithRed:1.0 green:0.23 blue:0.19 alpha:1].CGColor
    ];
    [btn.layer insertSublayer:g atIndex:0];

    btn.layer.borderWidth = 1.2;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
    btn.layer.shadowColor = UIColor.blackColor.CGColor;
    btn.layer.shadowOpacity = 0.15;
    btn.layer.shadowRadius = 2.0;
    [btn addTarget:[PBRainbowTarget shared] action:@selector(rainbowTap:) forControlEvents:UIControlEventTouchUpInside];
    btn.accessibilityLabel = @"彩虹渐变";
    return btn;
}

static UIView *PBFindDotRowInside(UIView *root, NSInteger *outCount) {
    if (outCount) *outCount = 0;
    if (!root) return nil;
    // 优先返回 UIStackView 类型的圆点容器，兜底普通容器
    UIView *fallbackRow = nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:[UISlider class]] || [v isKindOfClass:[PBGlassSliderRow class]]) continue;
        BOOL hasSliderChild = NO;
        for (UIView *s in v.subviews) if ([s isKindOfClass:[UISlider class]]) hasSliderChild = YES;
        if (hasSliderChild) continue;
        NSArray<UIView *> *subs = v.subviews;
        NSInteger dotLike = 0;
        CGFloat sumH = 0.0, minY = CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
        for (UIView *s in subs) {
            if (s.isHidden || s.tag == 0x5241494E) continue; // tag 标记彩虹按钮
            CGRect b = s.bounds;
            if (b.size.width >= 18.0 && b.size.width <= 46.0 && b.size.height >= 18.0 && b.size.height <= 46.0 &&
                fabs(b.size.width - b.size.height) <= 6.0) {
                dotLike++; sumH += b.size.height;
                minY = MIN(minY, s.frame.origin.y);
                maxY = MAX(maxY, CGRectGetMaxY(s.frame));
            }
        }
        if (dotLike >= 3 && (maxY - minY) <= (sumH / dotLike) * 1.8) {
            if ([v isKindOfClass:[UIStackView class]]) {
                if (outCount) *outCount = dotLike;
                return v;
            }
            if (!fallbackRow) fallbackRow = v;
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    if (fallbackRow && outCount) *outCount = 3;
    return fallbackRow;
}

static BOOL PBViewContainsView(UIView *haystack, UIView *needle) {
    if (!haystack || !needle) return NO;
    if (haystack == needle) return YES;
    for (UIView *s in haystack.subviews) {
        if (PBViewContainsView(s, needle)) return YES;
    }
    return NO;
}

static UISlider *PBFindBottomNativeColorSlider(UIView *vcView, UIView *dotRow, UIStackView *stack) {
    if (!vcView) return nil;
    CGFloat dotBottomWin = 0.0;
    if (dotRow && dotRow.window) dotBottomWin = CGRectGetMaxY([dotRow convertRect:dotRow.bounds toView:nil]);

    // 优先在原生 verticalStack 的 arrangedSubviews 里找 dotRow 下方的滑杆（避开 LG 自定义材质滑杆）
    if (stack) {
        UISlider *bestInStack = nil;
        CGFloat bestStackY = -1.0;
        for (UIView *arr in stack.arrangedSubviews) {
            if ([arr isKindOfClass:[PBGlassSliderRow class]]) continue;
            if (arr.tag == 0x5241494E) continue;
            // 若 arr 内嵌套的是 LG 的 LSMaterialControls 则跳过
            NSMutableArray<UIView *> *subStack = [NSMutableArray arrayWithObject:arr];
            while (subStack.count) {
                UIView *v = subStack.lastObject; [subStack removeLastObject];
                if (v != arr && [v isKindOfClass:[UIStackView class]] == NO && [NSStringFromClass([v class]) containsString:@"LSMaterial"]) { [subStack removeAllObjects]; break; }
                if ([v isKindOfClass:[UISlider class]]) {
                    UISlider *s = (UISlider *)v;
                    if (s.alpha < 0.05 || !s.window) continue;
                    if (objc_getAssociatedObject(s, @"PBOwnGlassSlider")) continue;
                    CGRect r = [s convertRect:s.bounds toView:nil];
                    CGFloat cy = CGRectGetMidY(r);
                    if (dotBottomWin > 0.0 && cy <= dotBottomWin + 2.0) continue;
                    if (cy > bestStackY) { bestStackY = cy; bestInStack = s; }
                }
                for (UIView *sub in v.subviews) {
                    if ([NSStringFromClass([sub class]) containsString:@"LSMaterial"]) continue;
                    [subStack addObject:sub];
                }
            }
        }
        if (bestInStack) return bestInStack;
    }

    UISlider *best = nil;
    CGFloat bestY = -1.0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:vcView];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:[PBGlassSliderRow class]]) continue;
        if ([v isKindOfClass:[UISlider class]]) {
            UISlider *s = (UISlider *)v;
            if (s.isHidden || s.alpha < 0.1 || !s.window) continue;
            if (objc_getAssociatedObject(s, @"PBOwnGlassSlider")) continue;
            CGRect r = [s convertRect:s.bounds toView:nil];
            CGFloat cy = CGRectGetMidY(r);
            if (dotBottomWin > 0.0 && cy <= dotBottomWin + 2.0) continue;
            if (cy > bestY) { bestY = cy; best = s; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}

static void PBColorPickerLayout(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view.window) return;
    // 明确是小组件颜色面板（forFontPicker == NO）时不挂载，避免污染其它组件面板
    id forFontCheck = PBKVC(vc, @"forFontPicker");
    if (forFontCheck && [forFontCheck respondsToSelector:@selector(boolValue)] && ![forFontCheck boolValue]) return;
    @try {
        UIStackView *stack = nil;
        id st = PBKVC(vc, @"verticalStack");
        if ([st isKindOfClass:[UIStackView class]]) stack = st;

        UIView *rootScan = stack ? (UIView *)stack : vc.view;
        UIView *dotRow = PBFindDotRowInside(rootScan, NULL);
        if (!dotRow) return;

        // 1) 彩虹渐变圆点
        UIButton *rainbowBtn = objc_getAssociatedObject(vc, kPBRainbowBtnKey);
        CGFloat swatchSize = 28.0;
        for (UIView *s in dotRow.subviews) {
            if (s.isHidden || [s isKindOfClass:[UIStackView class]] || s.tag == 0x5241494E) continue;
            if (s.frame.size.width >= 18.0 && s.frame.size.width <= 46.0) { swatchSize = s.frame.size.width; break; }
        }
        if (!rainbowBtn) {
            rainbowBtn = PBCreateRainbowDotButton(swatchSize);
            rainbowBtn.tag = 0x5241494E;
            for (CAGradientLayer *sub in rainbowBtn.layer.sublayers) {
                if ([sub isKindOfClass:[CAGradientLayer class]]) sub.frame = CGRectMake(0, 0, swatchSize, swatchSize);
            }
            objc_setAssociatedObject(vc, kPBRainbowBtnKey, rainbowBtn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        rainbowBtn.layer.cornerRadius = swatchSize * 0.5;
        for (CALayer *sub in rainbowBtn.layer.sublayers) {
            if ([sub isKindOfClass:[CAGradientLayer class]]) {
                sub.frame = CGRectMake(0, 0, swatchSize, swatchSize);
                sub.cornerRadius = swatchSize * 0.5;
            }
        }

        UIStackView *innerDotStack = nil;
        if ([dotRow isKindOfClass:[UIStackView class]]) innerDotStack = (UIStackView *)dotRow;
        else for (UIView *s in dotRow.subviews) if ([s isKindOfClass:[UIStackView class]]) { innerDotStack = (UIStackView *)s; break; }

        NSInteger dotArrIdx = NSNotFound;
        UIView *dotArrView = nil;
        if (stack) {
            NSArray<UIView *> *arr = stack.arrangedSubviews;
            for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
                if (PBViewContainsView(arr[i], dotRow)) { dotArrIdx = i; dotArrView = arr[i]; break; }
            }
        }

        if (innerDotStack) {
            if (rainbowBtn.superview != innerDotStack) {
                for (NSLayoutConstraint *c in [rainbowBtn.constraints copy]) {
                    if (c.firstAttribute == NSLayoutAttributeWidth || c.firstAttribute == NSLayoutAttributeHeight) [rainbowBtn removeConstraint:c];
                }
                [rainbowBtn.widthAnchor constraintEqualToConstant:swatchSize].active = YES;
                [rainbowBtn.heightAnchor constraintEqualToConstant:swatchSize].active = YES;
                NSInteger idx = MIN(2, (NSInteger)innerDotStack.arrangedSubviews.count);
                [innerDotStack insertArrangedSubview:rainbowBtn atIndex:idx];
                PBLog([NSString stringWithFormat:@"[GRADIENT] 彩虹圆点已插入色点 stack index=%ld swatch=%.1f", (long)idx, swatchSize]);
            }
        } else {
            if (rainbowBtn.superview != dotRow) [dotRow addSubview:rainbowBtn];
            rainbowBtn.frame = CGRectMake(swatchSize * 2 + 16.0, 0, swatchSize, swatchSize);
        }

        // 2) 原生底部颜色渐变滑杆 -> 原位玻璃强度滑杆（优先复用已缓存的原生滑杆引用，避免隐藏后二次查找串到别的滑杆）
        UISlider *nativeColorSlider = objc_getAssociatedObject(vc, kPBNativeSliderCacheKey);
        if (nativeColorSlider && !nativeColorSlider.window) nativeColorSlider = nil;
        if (!nativeColorSlider) {
            nativeColorSlider = PBFindBottomNativeColorSlider(vc.view, dotRow, stack);
            if (nativeColorSlider) objc_setAssociatedObject(vc, kPBNativeSliderCacheKey, nativeColorSlider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!nativeColorSlider) return;

        NSInteger natArrIdx = NSNotFound;
        UIView *natArrView = nil;
        if (stack) {
            NSArray<UIView *> *arr = stack.arrangedSubviews;
            for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
                if (arr[i] != dotArrView && PBViewContainsView(arr[i], nativeColorSlider)) { natArrIdx = i; natArrView = arr[i]; break; }
            }
        }

        PBGlassSliderRow *row = objc_getAssociatedObject(vc, kPBGlassRowAssocKey);
        if (!row) {
            row = [[PBGlassSliderRow alloc] initWithFrame:CGRectMake(0, 0, 300, 40)];
            objc_setAssociatedObject(row.slider, @"PBOwnGlassSlider", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            PBRainbowTarget *t = [PBRainbowTarget shared];
            [row.slider addTarget:t action:@selector(glassChanged:) forControlEvents:UIControlEventValueChanged];
            [row.slider addTarget:t action:@selector(glassTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
            objc_setAssociatedObject(vc, kPBGlassRowAssocKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        CGFloat origRowH = 40.0;
        if (natArrView && natArrView.bounds.size.height > 8.0) origRowH = MAX(30.0, MIN(60.0, natArrView.bounds.size.height));
        row.rowHeight = origRowH;
        [row invalidateIntrinsicContentSize];
        if (!row.slider.isTracking) {
            NSDictionary *prefs = PBReadPrefs();
            CGFloat gs = PBNum(prefs, @"GlassStrength", 65.0);
            row.slider.value = (float)gs;
            row.valLabel.text = [NSString stringWithFormat:@"%.0f%%", row.slider.value];
        }

        [UIView performWithoutAnimation:^{
            if (stack && natArrView && natArrIdx != NSNotFound) {
                natArrView.hidden = YES;          // UIStackView 折叠 hidden arrangedSubview，面板高度不变
                nativeColorSlider.hidden = YES;
                if (row.superview != stack) {
                    [stack insertArrangedSubview:row atIndex:natArrIdx];
                }
                row.hidden = NO;
                NSInteger rowIdx = [stack.arrangedSubviews indexOfObject:row];
                NSInteger curNatIdx = [stack.arrangedSubviews indexOfObject:natArrView];
                if (rowIdx != NSNotFound && curNatIdx != NSNotFound && rowIdx != curNatIdx && (rowIdx + 1) != curNatIdx) {
                    [stack removeArrangedSubview:row];
                    [stack insertArrangedSubview:row atIndex:curNatIdx];
                }
                NSLayoutConstraint *wc = objc_getAssociatedObject(row, kPBWidthConstraintKey);
                if (!wc) {
                    wc = [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor];
                    wc.active = YES;
                    objc_setAssociatedObject(row, kPBWidthConstraintKey, wc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            } else if (stack) {
                nativeColorSlider.hidden = YES;
                NSInteger insertAt = (dotArrIdx != NSNotFound) ? MIN((NSUInteger)(dotArrIdx + 1), stack.arrangedSubviews.count) : stack.arrangedSubviews.count;
                if (row.superview != stack) [stack insertArrangedSubview:row atIndex:insertAt];
                row.hidden = NO;
            } else {
                nativeColorSlider.hidden = YES;
                if (row.superview != vc.view) [vc.view addSubview:row];
                CGRect sr = [nativeColorSlider convertRect:nativeColorSlider.bounds toView:vc.view];
                row.frame = CGRectMake(sr.origin.x, sr.origin.y, sr.size.width, row.rowHeight);
                row.hidden = NO;
            }
            [stack setNeedsLayout];
            [stack layoutIfNeeded];
        }];

        static NSTimeInterval sLastPanelLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastPanelLog > 4.0) {
            sLastPanelLog = now;
            PBLog([NSString stringWithFormat:@"[GLASS-SLIDER] PB 原位替换完成 stack=%@ 隐藏行=%@ idx=%ld 行高=%.1f 彩虹点super=%@",
                  NSStringFromClass([stack class]), NSStringFromClass([natArrView class]), (long)natArrIdx, row.rowHeight, NSStringFromClass([rainbowBtn.superview class])]);
        }
    } @catch (__unused NSException *e) {
        PBLog([NSString stringWithFormat:@"[GLASS-SLIDER] PB 布局异常：%@", e]);
    }
}

static void PBScanAndAttachColorPickers(void) {
    if (!gPBSessionActive) return;
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    for (UIWindowScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) for (UIWindow *w in sc.windows) if (w && !w.isHidden) [wins addObject:w];
    }
    for (UIWindow *w in wins) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        NSInteger budget = 0;
        while (stack.count && budget++ < 2500) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            id resp = v.nextResponder;
            while (resp) {
                if ([resp isKindOfClass:[UIViewController class]]) {
                    UIViewController *vc = (UIViewController *)resp;
                    NSString *cn = NSStringFromClass([vc class]);
                    if ([cn containsString:@"PREditingColorPickerComponentViewController"] ||
                        ([cn containsString:@"ColorPickerComponent"] && ![cn containsString:@"Font"])) {
                        id forFont = PBKVC(vc, @"forFontPicker");
                        BOOL isFontPicker = (!forFont || [forFont respondsToSelector:@selector(boolValue)] == NO || [forFont boolValue]);
                        if (isFontPicker && vc.view.window && !vc.view.hidden) PBColorPickerLayout(vc);
                    }
                    break;
                }
                resp = [resp nextResponder];
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 会话生命周期（心跳 / 快照 / 完成 / 取消） =====================
static void PBWriteHeartbeat(BOOL force) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && now - gPBLastPingAt < 0.45) return;
    gPBLastPingAt = now;
    PBUpdateState(@{
        @"active": @YES, @"ping": @(now), @"hght": @(gPBHght),
        @"fontIdx": @(gPBSelectedFontIdx), @"stretchBottom": @((gPBSelectedFontIdx == 0) && gPBWidgetsPushedBottom)
    }, YES);
}

static void PBEditorBindButtons(UIViewController *vc);

static void PBSessionBeginOrTouch(UIViewController *vc, NSString *reason) {
    if (!vc || !PBClassNameHas(vc, @"PREditorRootViewController")) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PBSessionBeginOrTouch(vc, reason); });
        return;
    }
    gPBRootVC = vc;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!gPBSessionActive) {
        gPBSessionActive = YES;
        gPBSessionBeginAt = now;
        gPBLastPingAt = 0.0;
        gPBLastStateWriteAt = 0.0;
        gPBDragging = NO;

        NSDictionary *prefs = PBReadPrefs();
        gPBHght = MAX(100.0, MIN(500.0, PBNum(prefs, @"BTHeight", 450.0)));
        gPBEntryHGHT = gPBHght;
        gPBStretchPeak = gPBHght;
        gPBWidgetsPushedBottom = NO;
        gPBWeight = MAX(1.0, MIN(1000.0, PBNum(prefs, @"BTWeight", 400.0)));
        gPBWidthAxis = MAX(60.0, MIN(100.0, PBNum(prefs, @"BTWidth", 100.0)));
        gPBFontSize = MAX(20.0, MIN(200.0, PBNum(prefs, @"BTFontSize", 100.0)));
        gPBTopY = PBNum(prefs, @"BTTopY", 118.0);
        gPBCenterX = PBNum(prefs, @"BTCenterX", 0.5);
        gPBColor = PBColorFromHex(prefs[@"BTColorHex"] ?: @"FFFFFF", 1.0);
        gPBGradientPreset = (NSInteger)PBNum(prefs, @"GradientPreset", -1);
        gPBSelectedFontIdx = MAX(0, (NSInteger)PBNum(prefs, @"NativeTimeFontIdx", 0));

        // 快照：取消编辑时恢复
        NSArray *keys = @[ @"BTHeight", @"BTWeight", @"BTColorHex", @"GlassStrength", @"GlassEnabled", @"NativeTimeFontIdx", @"GradientPreset" ];
        NSMutableDictionary *snap = [NSMutableDictionary dictionary];
        for (NSString *k in keys) if (prefs[k]) snap[k] = prefs[k];
        if (!snap[@"BTHeight"]) snap[@"BTHeight"] = @((NSInteger)lround(gPBHght));
        if (!snap[@"BTWeight"]) snap[@"BTWeight"] = @((NSInteger)lround(gPBWeight));
        if (!snap[@"GlassStrength"]) snap[@"GlassStrength"] = @(65);
        if (!snap[@"GlassEnabled"]) snap[@"GlassEnabled"] = @(0);
        if (!snap[@"NativeTimeFontIdx"]) snap[@"NativeTimeFontIdx"] = @(gPBSelectedFontIdx);
        if (!snap[@"GradientPreset"]) snap[@"GradientPreset"] = @(gPBGradientPreset);
        gPBSnapshot = snap;

        gPBLabelHost = PBFindEditorDisplayHost();
        PBUpdateState(@{
            @"active": @YES, @"ping": @(now), @"hght": @(gPBHght), @"entryHGHT": @(gPBEntryHGHT),
            @"fontIdx": @(gPBSelectedFontIdx), @"stretchBottom": @NO, @"snapshot": snap
        }, YES);
        PBMergePrefs(@{ @"NativeTimeFontIdx": @(gPBSelectedFontIdx) }, YES);

        PBEditorBindButtons(vc);
        PBApplyPBTime2FontAndLayout();
        PBApplyFontModeVisuals();
        PBLog([NSString stringWithFormat:@"[SESSION] PB 原生编辑会话开始（%@）HGHT=%.0f entryHGHT=%.0f fontIdx=%ld labelHost=%@",
              reason ?: @"", gPBHght, gPBEntryHGHT, (long)gPBSelectedFontIdx, NSStringFromClass([gPBLabelHost class])]);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            PBScanFontCards();
            PBScanAndAttachColorPickers();
            PBEditorFullSync(@"after-begin-0.25s");
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gPBSessionActive) {
                PBScanFontCards();
                PBScanAndAttachColorPickers();
                PBEditorFullSync(@"after-begin-0.8s");
            }
        });
    } else {
        PBWriteHeartbeat(NO);
        if (!gPBLabelHost || !gPBLabelHost.window) gPBLabelHost = PBFindEditorDisplayHost();
    }
}

static void PBEditorFullSync(NSString *reason) {
    if (!gPBSessionActive || !gPBRootVC) return;
    PBApplyFontModeVisuals();
    PBWriteHeartbeat(NO);
    PBEditorBindButtons(gPBRootVC);
}

static void PBSessionEnd(NSString *reason, BOOL commit) {
    if (!gPBSessionActive) return;
    gPBSessionActive = NO;
    gPBDragging = NO;
    [[PBHandleController shared] restoreEditorGestures];
    [gPBHandleCtrl hideHandle];

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (commit) {
        NSMutableDictionary *patch = [NSMutableDictionary dictionary];
        patch[@"NativeTimeFontIdx"] = @(gPBSelectedFontIdx);
        if (gPBSelectedFontIdx == 0) {
            patch[@"BTHeight"] = @((NSInteger)lround(MAX(100.0, MIN(500.0, gPBHght))));
            patch[@"BTWeight"] = @((NSInteger)lround(gPBWeight));
        }
        PBMergePrefs(patch, NO);
    }

    // 清理 PosterBoard 内我们的预览/原生框改动（native reticle 恢复原 frame/path）
    PBSetNativeTimeSuppressed(gPBLabelHost, NO);
    PBApplyReticleStretch(0.0, NO);
    if (gPBLabelHost) {
        PBTime2Label *lbl = objc_getAssociatedObject(gPBLabelHost, kPBLabelAssocKey);
        if (lbl) lbl.hidden = YES;
    }

    PBUpdateState(@{
        @"active": @NO, @"ping": @(now), @"stretchBottom": @NO,
        @"fontIdx": @(gPBSelectedFontIdx)
    }, YES);
    PBPostDarwin(kPBPrefsDarwin);
    PBLog([NSString stringWithFormat:@"[SESSION] PB 原生编辑会话结束（%@ commit=%d fontIdx=%ld HGHT=%.0f）",
          reason ?: @"", commit, (long)gPBSelectedFontIdx, gPBHght]);
    gPBSnapshot = nil;
}

@interface PBEditorButtonTarget : NSObject
+ (instancetype)shared;
- (void)doneTapped:(id)sender;
- (void)cancelTapped:(id)sender;
@end
static PBEditorButtonTarget *gPBEditorBtnTarget = nil;

@implementation PBEditorButtonTarget
+ (instancetype)shared {
    if (!gPBEditorBtnTarget) gPBEditorBtnTarget = [[PBEditorButtonTarget alloc] init];
    return gPBEditorBtnTarget;
}
- (void)doneTapped:(id)sender {
    (void)sender;
    dispatch_async(dispatch_get_main_queue(), ^{
        PBLog(@"[SESSION] 点击原生“完成”按钮（延后一拍提交，让原生 accept 先执行）");
        PBSessionEnd(@"acceptButton", YES);
    });
}
- (void)cancelTapped:(id)sender {
    (void)sender;
    dispatch_async(dispatch_get_main_queue(), ^{
        PBLog(@"[SESSION] 点击原生“取消”按钮 -> 恢复快照");
        if (gPBSnapshot) {
            PBMergePrefs(gPBSnapshot, NO);
            gPBHght = PBNum(gPBSnapshot, @"BTHeight", gPBEntryHGHT);
            gPBSelectedFontIdx = (NSInteger)PBNum(gPBSnapshot, @"NativeTimeFontIdx", 0);
        }
        PBSessionEnd(@"cancelButton-reverted", NO);
    });
}
@end

static void PBEditorBindButtons(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view) return;
    UIView *acceptBtn = PBKVC(vc, @"acceptButton");
    UIView *cancelBtn = PBKVC(vc, @"cancelButton");
    if (!acceptBtn || !cancelBtn) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:vc.view];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UIButton class]]) {
                NSString *t = [(UIButton *)v currentTitle] ?: [(UILabel *)v.titleLabel text] ?: @"";
                if (!acceptBtn && ([t isEqualToString:@"完成"] || [t isEqualToString:@"Done"] || [t isEqualToString:@"OK"])) acceptBtn = v;
                if (!cancelBtn && ([t isEqualToString:@"取消"] || [t isEqualToString:@"Cancel"])) cancelBtn = v;
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
    for (UIView *b in @[acceptBtn ?: [NSNull null], cancelBtn ?: [NSNull null]]) {
        if (![b isKindOfClass:[UIControl class]]) continue;
        if (objc_getAssociatedObject(b, kPBEditorBtnBoundKey)) continue;
        objc_setAssociatedObject(b, kPBEditorBtnBoundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BOOL isAccept = (b == acceptBtn);
        [(UIControl *)b addTarget:[PBEditorButtonTarget shared]
                          action:isAccept ? @selector(doneTapped:) : @selector(cancelTapped:)
                forControlEvents:UIControlEventTouchUpInside];
        PBLog([NSString stringWithFormat:@"[SESSION] 已绑定原生按钮 %@ class=%@", isAccept ? @"完成" : @"取消", NSStringFromClass([b class])]);
    }
}

// ===================== Hook IMP =====================
static IMP sPBRootViewDidLoad = NULL;
static IMP sPBRootViewWillAppear = NULL;
static IMP sPBRootViewDidAppear = NULL;
static IMP sPBRootViewDidLayout = NULL;
static IMP sPBRootViewDidDisappear = NULL;
static IMP sPBRootUpdateReticle = NULL;

static void PBH_RootViewDidLoad(id self, SEL _cmd) {
    if (sPBRootViewDidLoad) ((void (*)(id, SEL))sPBRootViewDidLoad)(self, _cmd);
    PBSessionBeginOrTouch(self, @"root-viewDidLoad");
}
static void PBH_RootViewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootViewWillAppear) ((void (*)(id, SEL, BOOL))sPBRootViewWillAppear)(self, _cmd, animated);
    PBSessionBeginOrTouch(self, @"root-viewWillAppear");
}
static void PBH_RootViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootViewDidAppear) ((void (*)(id, SEL, BOOL))sPBRootViewDidAppear)(self, _cmd, animated);
    PBSessionBeginOrTouch(self, @"root-viewDidAppear");
    PBEditorFullSync(@"root-didappear");
}
static void PBH_RootViewDidLayout(id self, SEL _cmd) {
    if (sPBRootViewDidLayout) ((void (*)(id, SEL))sPBRootViewDidLayout)(self, _cmd);
    if (!PBClassNameHas(self, @"PREditorRootViewController")) return;
    if (!gPBSessionActive) { PBSessionBeginOrTouch(self, @"root-vdls"); return; }
    if (self == gPBRootVC) {
        static NSTimeInterval sLastVdlsSync = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastVdlsSync >= 0.12) {
            sLastVdlsSync = now;
            PBEditorFullSync(@"root-vdls");
        }
    }
}
static void PBH_RootViewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootViewDidDisappear) ((void (*)(id, SEL, BOOL))sPBRootViewDidDisappear)(self, _cmd, animated);
    if (self == gPBRootVC && gPBSessionActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gPBSessionActive && (!gPBRootVC || !gPBRootVC.view.window)) PBSessionEnd(@"root-viewDidDisappear", YES);
        });
    }
}
static void PBH_RootUpdateReticle(id self, SEL _cmd) {
    if (sPBRootUpdateReticle) ((void (*)(id, SEL))sPBRootUpdateReticle)(self, _cmd);
    if (gPBSessionActive && self == gPBRootVC) {
        // 系统更新 reticle frame 后重新贴合拉长高度（lg 同函数）
        PBPositionHandleAndStretchReticle();
    }
}

static IMP sPBDisplayLayout = NULL;
static void PBH_DisplayLayoutSubviews(id self, SEL _cmd) {
    if (sPBDisplayLayout) ((void (*)(id, SEL))sPBDisplayLayout)(self, _cmd);
    if (!gPBSessionActive || !gPBRootVC) return;
    @try {
        if ([self isDescendantOfView:gPBRootVC.view]) {
            gPBLabelHost = (UIView *)self;
            static NSTimeInterval sLastDispSync = 0.0;
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            if (now - sLastDispSync >= 0.10) {
                sLastDispSync = now;
                PBApplyFontModeVisuals();
            } else if (gPBSelectedFontIdx == 0) {
                // 原生 layoutSubviews 可能重置 native time opacity，立即压制
                PBSetNativeTimeSuppressed((UIView *)self, YES);
            }
        }
    } @catch (__unused NSException *e) {}
}

static IMP sPBTimeUpdateStr = NULL;
static IMP sPBTimeSetAlpha = NULL;
static void PBH_TimeUpdateString(id self, SEL _cmd) {
    if (sPBTimeUpdateStr) ((void (*)(id, SEL))sPBTimeUpdateStr)(self, _cmd);
    if (gPBSessionActive && gPBSelectedFontIdx == 0 && gPBLabelHost && [self isDescendantOfView:gPBLabelHost]) {
        [(UIView *)self layer].opacity = 0.0f;
    }
}
static void PBH_TimeSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    if (sPBTimeSetAlpha) ((void (*)(id, SEL, CGFloat))sPBTimeSetAlpha)(self, _cmd, alpha);
    if (gPBSessionActive && gPBSelectedFontIdx == 0 && gPBLabelHost && [self isDescendantOfView:gPBLabelHost]) {
        [(UIView *)self layer].opacity = 0.0f;
    }
}

static IMP sPBStylingFromCfg = NULL;
static IMP sPBSetTextColor = NULL;

static void PBHandleStyleConfig(id vc, id cfg, NSString *tag) {
    if (!gPBSessionActive) return;
    @try {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        // 1) 字重
        CGFloat w = -1.0;
        if (!PBCallCGFloatVal(cfg, NSSelectorFromString(@"fontWeight"), &w) || w < 1.0) {
            id fObj = PBCallObject(cfg, @selector(font));
            if ([fObj isKindOfClass:[UIFont class]]) {
                CFNumberRef wNum = CTFontCopyAttribute((__bridge CTFontRef)fObj, kCTFontWeightTrait);
                if (wNum) {
                    // wght trait 是 0~1 附近归一值时不直接当轴，优先 fontWeight
                    CFRelease(wNum);
                }
            }
        }
        if (w >= 1.0 && w <= 1000.0 && fabs(w - gPBWeight) >= 0.5) {
            gPBWeight = w;
            if (now - gPBLastWeightWriteAt >= 0.12) {
                gPBLastWeightWriteAt = now;
                PBMergePrefs(@{ @"BTWeight": @((NSInteger)lround(w)) }, YES);
            }
        }
        // 2) 颜色（原生色点行点击 / 色板）
        UIColor *col = PBColorFromObjectDeep(PBCallObject(cfg, @selector(color)), 0);
        if (!col) col = PBColorFromObjectDeep(PBCallObject(cfg, NSSelectorFromString(@"textColor")), 0);
        if (!col) col = PBColorFromObjectDeep(PBCallObject(cfg, NSSelectorFromString(@"titleColor")), 0);
        BOOL colorChanged = (col && gPBColor && !CGColorEqualToColor(col.CGColor, gPBColor.CGColor)) || (col && !gPBColor);
        if (col) {
            gPBColor = col;
            if (colorChanged && now - gPBLastRainbowTapAt > 0.5) {
                // 原生色点改色 -> 关闭渐变
                gPBGradientPreset = -1;
            }
            if (now - gPBLastColorWriteAt >= 0.12) {
                gPBLastColorWriteAt = now;
                NSMutableDictionary *p = [NSMutableDictionary dictionary];
                NSString *hex = PBHexFromColor(col);
                if (hex) p[@"BTColorHex"] = hex;
                if (colorChanged && now - gPBLastRainbowTapAt > 0.5) p[@"GradientPreset"] = @(-1);
                PBMergePrefs(p, YES);
            }
        }
        // 3) 字体索引匹配（严格兜底：仅在非 tap、非会话初始 1.2s 内、连续 2 次一致精确命中时才纠正）
        if (now - gPBLastTapAt > 0.6 && now - gPBSessionBeginAt > 1.2 && gPBLastFontRow.count >= 2) {
            NSInteger mIdx = PBMatchFontIndexFromConfig(cfg, gPBLastFontRow);
            static NSInteger sPendingFontIdx = -1;
            static NSTimeInterval sPendingFontFirstAt = 0.0;
            if (mIdx >= 0 && mIdx != gPBSelectedFontIdx) {
                if (sPendingFontIdx == mIdx && now - sPendingFontFirstAt >= 0.28) {
                    PBWriteFontIdxPrefs(mIdx, @"cfg-font-match-confirmed");
                    sPendingFontIdx = -1;
                } else if (sPendingFontIdx != mIdx) {
                    sPendingFontIdx = mIdx;
                    sPendingFontFirstAt = now;
                }
            } else {
                sPendingFontIdx = -1;
            }
        }
        PBApplyPBTime2FontAndLayout();
        PBPositionHandleAndStretchReticle();
        static NSTimeInterval sLastCfgLog = 0.0;
        if (now - sLastCfgLog > 1.5) {
            sLastCfgLog = now;
            PBLog([NSString stringWithFormat:@"[STYLE-CFG] %@ 同步 wght=%.1f color=%@ fontIdx=%ld grad=%ld", tag, gPBWeight, PBHexFromColor(gPBColor) ?: @"", (long)gPBSelectedFontIdx, (long)gPBGradientPreset]);
        }
    } @catch (__unused NSException *e) {}
}

static void PBH_StylingFromCfg(id self, SEL _cmd, id cfg, id bundleURL, id role) {
    if (sPBStylingFromCfg) ((void (*)(id, SEL, id, id, id))sPBStylingFromCfg)(self, _cmd, cfg, bundleURL, role);
    if (gPBSessionActive) PBHandleStyleConfig(self, cfg, @"pr_setStyling");
}

static void PBH_SetTextColor(id self, SEL _cmd, UIColor *color) {
    if (sPBSetTextColor) ((void (*)(id, SEL, UIColor *))sPBSetTextColor)(self, _cmd, color);
    if (!gPBSessionActive || !color) return;
    @try {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL changed = !gPBColor || !CGColorEqualToColor(color.CGColor, gPBColor.CGColor);
        gPBColor = color;
        if (changed && now - gPBLastRainbowTapAt > 0.5) {
            gPBGradientPreset = -1;
            PBMergePrefs(@{ @"BTColorHex": PBHexFromColor(color) ?: @"FFFFFF", @"GradientPreset": @(-1) }, YES);
        } else if (now - gPBLastColorWriteAt > 0.12) {
            PBMergePrefs(@{ @"BTColorHex": PBHexFromColor(color) ?: @"FFFFFF" }, YES);
        }
        gPBLastColorWriteAt = now;
        PBApplyPBTime2FontAndLayout();
    } @catch (__unused NSException *e) {}
}

static IMP sPBColorPickerWillAppear = NULL;
static IMP sPBColorPickerDidLayout = NULL;
static void PBH_ColorPickerWillAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBColorPickerWillAppear) ((void (*)(id, SEL, BOOL))sPBColorPickerWillAppear)(self, _cmd, animated);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gPBSessionActive) PBColorPickerLayout(self);
    });
}
static void PBH_ColorPickerDidLayout(id self, SEL _cmd) {
    if (sPBColorPickerDidLayout) ((void (*)(id, SEL))sPBColorPickerDidLayout)(self, _cmd);
    if (!gPBSessionActive) return;
    static NSTimeInterval sLastCPL = 0.0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - sLastCPL < 0.2) return;
    sLastCPL = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gPBSessionActive) PBColorPickerLayout(self);
    });
}

// ===================== 外部 prefs 变更（SpringBoard 或外部写入后同步 PB 预览） =====================
static void PBOnExternalPrefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *info, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)info; (void)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPBSessionActive) return;
        NSDictionary *prefs = PBReadPrefs();
        if (!gPBDragging) {
            CGFloat newH = MAX(100.0, MIN(500.0, PBNum(prefs, @"BTHeight", gPBHght)));
            if (fabs(newH - gPBHght) > 0.5) { gPBHght = newH; }
        }
        NSInteger gi = (NSInteger)PBNum(prefs, @"GradientPreset", gPBGradientPreset);
        if (gi != gPBGradientPreset) gPBGradientPreset = gi;
        NSInteger fi = (NSInteger)PBNum(prefs, @"NativeTimeFontIdx", gPBSelectedFontIdx);
        if (fi != gPBSelectedFontIdx) { gPBSelectedFontIdx = fi; PBApplyFontModeVisuals(); }
        gPBColor = PBColorFromHex(prefs[@"BTColorHex"] ?: @"FFFFFF", 1.0);
        PBApplyPBTime2FontAndLayout();
        PBPositionHandleAndStretchReticle();
        PBScanAndAttachColorPickers();
    });
}

// ===================== 0.25s 主线程巡检（会话保活/心跳/面板挂载/超时清理） =====================
static void PBPollTick(void) {
    if (!gPBSessionActive) return;
    @try {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!gPBRootVC || !gPBRootVC.isViewLoaded || !gPBRootVC.view.window) {
            // 宽限 0.5s 以防 push 切换 tab 瞬间 window 短暂为 nil
            if (now - gPBSessionBeginAt > 0.6 || now - gPBLastPingAt > 1.5) {
                PBSessionEnd(@"poll-root-window-gone", YES);
            }
            return;
        }
        PBWriteHeartbeat(NO);
        if (now - gPBLastPanelScanAt >= 0.45) {
            gPBLastPanelScanAt = now;
            PBScanAndAttachColorPickers();
        }
        if (now - gPBLastCardScanAt >= 0.55) {
            gPBLastCardScanAt = now;
            PBScanFontCards();
        }
        if (!gPBDragging) {
            PBApplyFontModeVisuals();
            // 第 2+ 字体模式下保持原生时间框与原生时间不被之前拉伸残留
        }
    } @catch (__unused NSException *e) {}
}

// ===================== 安装 Hook & 入口 =====================
static void PBInstallHooks(void) {
    Class rootCls = NSClassFromString(@"PREditorRootViewController");
    if (rootCls) {
        PBHook(rootCls, @selector(viewDidLoad), (IMP)PBH_RootViewDidLoad, &sPBRootViewDidLoad);
        PBHook(rootCls, @selector(viewWillAppear:), (IMP)PBH_RootViewWillAppear, &sPBRootViewWillAppear);
        PBHook(rootCls, @selector(viewDidAppear:), (IMP)PBH_RootViewDidAppear, &sPBRootViewDidAppear);
        PBHook(rootCls, @selector(viewDidLayoutSubviews), (IMP)PBH_RootViewDidLayout, &sPBRootViewDidLayout);
        PBHook(rootCls, @selector(viewDidDisappear:), (IMP)PBH_RootViewDidDisappear, &sPBRootViewDidDisappear);
        PBHook(rootCls, NSSelectorFromString(@"updateReticleViewFrames"), (IMP)PBH_RootUpdateReticle, &sPBRootUpdateReticle);
    }

    Class dispCls = NSClassFromString(@"CSProminentDisplayView");
    if (dispCls) PBHook(dispCls, @selector(layoutSubviews), (IMP)PBH_DisplayLayoutSubviews, &sPBDisplayLayout);

    Class tvCls = NSClassFromString(@"CSProminentTimeView");
    if (tvCls) {
        PBHook(tvCls, NSSelectorFromString(@"_updateTimeString"), (IMP)PBH_TimeUpdateString, &sPBTimeUpdateStr);
        PBHook(tvCls, @selector(setAlpha:), (IMP)PBH_TimeSetAlpha, &sPBTimeSetAlpha);
    }

    Class pdcCls = NSClassFromString(@"CSProminentDisplayViewController");
    if (pdcCls) {
        PBHook(pdcCls, NSSelectorFromString(@"pr_setStylingFromTitleStyleConfiguration:withExtensionBundleURL:forRole:"), (IMP)PBH_StylingFromCfg, &sPBStylingFromCfg);
        PBHook(pdcCls, @selector(setTextColor:), (IMP)PBH_SetTextColor, &sPBSetTextColor);
    }

    Class cpCls = NSClassFromString(@"PREditingColorPickerComponentViewController");
    if (cpCls) {
        PBHook(cpCls, @selector(viewWillAppear:), (IMP)PBH_ColorPickerWillAppear, &sPBColorPickerWillAppear);
        PBHook(cpCls, @selector(viewDidLayoutSubviews), (IMP)PBH_ColorPickerDidLayout, &sPBColorPickerDidLayout);
    }

    PBLog([NSString stringWithFormat:@"[INIT] PosterBoard hook 安装完成 rootCls=%d dispCls=%d tvCls=%d pdcCls=%d cpCls=%d",
          rootCls != nil, dispCls != nil, tvCls != nil, pdcCls != nil, cpCls != nil]);
}

__attribute__((constructor))
static void LockTimePBConstructor(void) {
    @autoreleasepool {
        // 双保险：仅 PosterBoard 进程
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *pn = [[NSProcessInfo processInfo] processName] ?: @"";
        if (![bid isEqualToString:@"com.apple.PosterBoard"] && ![pn isEqualToString:@"PosterBoard"]) return;

        int fd = open("/var/mobile/Library/LockTimePB.singleton.lock", O_CREAT | O_RDWR, 0644);
        if (fd >= 0) {
            if (flock(fd, LOCK_EX | LOCK_NB) != 0) { close(fd); return; }
            // 故意不 close：fd 生命周期随进程，保持 flock 占用防止双目录重复注入
        }

        @try {
            Dl_info info;
            NSString *selfPath = @"(unknown)";
            if (dladdr((void *)&LockTimePBConstructor, &info) && info.dli_fname) selfPath = [NSString stringWithUTF8String:info.dli_fname];
            NSString *mark = [NSString stringWithFormat:@"time=%@\nproc=%@\npid=%d\nselfPath=%@\n",
                              [NSDate date], [[NSProcessInfo processInfo] processName], getpid(), selfPath];
            [mark writeToFile:@"/var/mobile/LockTimePB.ctor" atomically:YES encoding:NSUTF8StringEncoding error:nil];
            chmod("/var/mobile/LockTimePB.ctor", 0666);
        } @catch (__unused NSException *e) {}

        dispatch_async(dispatch_get_main_queue(), ^{
            PBRegisterBuiltinFont();
            PBInstallHooks();
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, &PBOnExternalPrefsChanged,
                                            kPBPrefsDarwin, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), (uint64_t)(0.25 * NSEC_PER_SEC), (uint64_t)(0.05 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(timer, ^{ PBPollTick(); });
            dispatch_resume(timer);
            PBLog(@"LockTimePB 已加载并启动定时巡检（v191 PosterBoard 原生编辑联动）");
        });
    }
}
