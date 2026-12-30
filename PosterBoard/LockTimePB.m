//
// LockTimePB.m —— 漾时 LockTime v195 PosterBoard 原生编辑联动模块（原生字体拉长+原生色滑杆改玻璃强度，无自绘时钟）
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
#import "LTNativeStretch.h"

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

static CGFloat gPBGlassStrength = 65.0; // 0~100 玻璃强度百分比
static BOOL gPBGlassEnabled = YES;
static BOOL sPBSettingGlassSliderValue = NO;
static const void *kPBNativeGlassTagKey = &kPBNativeGlassTagKey;
static const void *kPBNativeGlassInitKey = &kPBNativeGlassInitKey;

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
static void PBSetNativeTimeSuppressed(UIView *host, BOOL suppress);
static UIView *PBFindEditorDisplayHost(void);
static UIView *PBFindProminentTimeViewInHost(UIView *host);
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
// ---- 恢复原版查找辅助函数 ----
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

// ===================== 192：原生 CSProminentTimeView 字体拉长（零自绘时钟 label、零压原生透明） =====================
static void PBApplyPBTime2FontAndLayout(void) {
    @try {
        UIView *host = gPBLabelHost;
        if (!host || !host.window) {
            host = PBFindEditorDisplayHost();
            if (host) gPBLabelHost = host;
        }
        UIView *tv = host ? PBFindProminentTimeViewInHost(host) : nil;
        if (!tv && gPBRootVC && gPBRootVC.isViewLoaded) {
            tv = PBFindProminentTimeViewInHost(gPBRootVC.view);
        }
        if (!tv) return;
        NSNumber *origOp = objc_getAssociatedObject(tv, kPBNativeTimeOrigOpacityKey);
        tv.layer.opacity = origOp ? (float)MAX(0.99, origOp.floatValue) : 1.0f;
        tv.clipsToBounds = NO;

        if (gPBSessionActive && gPBSelectedFontIdx == 0) {
            if (tv.hidden) tv.hidden = NO;
            if (tv.alpha < 0.99) tv.alpha = 1.0;
            if (tv.layer.opacity < 0.99) tv.layer.opacity = 1.0f;
            for (UIView *v = tv.superview; v && v != gPBRootVC.view; v = v.superview) {
                NSString *cn = NSStringFromClass([v class]) ?: @"";
                if ([cn containsString:@"Prominent"] || [cn containsString:@"Editor"] || [cn containsString:@"Poster"]) v.clipsToBounds = NO;
            }
            LTNApplyToTimeView(tv);
            LTNGlassSyncOnTimeView(tv);
        } else {
            LTNRestoreTimeView(tv);
        }
    } @catch (__unused NSException *e) {}
}

// 192 起原生时间永不隐藏；保留本函数仅为兼容旧调用点，任何调用都会确保原生透明度/可见性恢复
static void PBSetNativeTimeSuppressed(UIView *host, BOOL suppress) {
    (void)suppress;
    UIView *tv = host ? PBFindProminentTimeViewInHost(host) : nil;
    if (!tv) return;
    if (tv.hidden) tv.hidden = NO;
    if (tv.layer.opacity < 0.99) tv.layer.opacity = 1.0f;
    if (tv.alpha < 0.99) tv.alpha = 1.0;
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
            static NSTimeInterval sLastDragHghtPrefWrite = 0.0;
            if (pan.state == UIGestureRecognizerStateChanged && now - sLastDragHghtPrefWrite >= 0.25) {
                sLastDragHghtPrefWrite = now;
                PBMergePrefs(@{ @"BTHeight": @((NSInteger)lround(newH)) }, NO);
            }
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
                PBPositionHandleAndStretchReticle();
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
        UIView *tv = host ? PBFindProminentTimeViewInHost(host) : nil;
        if (!tv && vc.view) tv = PBFindProminentTimeViewInHost(vc.view);

        UIView *ret = PBFindTitleReticle(vc, host);
        if (ret) PBStoreReticleOriginal(ret);

        if (!font1 || !tv) {
            [gPBHandleCtrl hideHandle];
            PBApplyReticleStretch(0.0, NO);
            if (tv) LTNRestoreTimeView(tv);
            return;
        }

        // 原生时间视图已承载 axs66 拉长字形；原生 reticle 框底部贴合当前字形墨底 + 13pt 留白
        CGRect inkWin = LTNInkRectInWindowForTimeView(tv);
        if (CGRectIsEmpty(inkWin)) inkWin = [tv convertRect:tv.bounds toView:nil];
        CGFloat targetBoxBottomWin = CGRectGetMaxY(inkWin) + 13.0;
        PBApplyReticleStretch(targetBoxBottomWin, YES);

        [gPBHandleCtrl ensureHandleInRootView:vc.view];
        UIView *btn = gPBHandleView;
        if (!btn) return;
        btn.hidden = NO;

        // 把手弧线中心 (19.7,19.7) 精确压在原生框右下角顶点（与 SB 真机已验证公式一致）
        CGRect retWin = ret ? [ret convertRect:ret.bounds toView:nil] : CGRectZero;
        CGFloat boxRightWin = (retWin.size.width > 40.0) ? CGRectGetMaxX(retWin) : (CGRectGetMaxX(inkWin) + 22.0);
        CGFloat boxBotWin = (retWin.size.height > 10.0) ? CGRectGetMaxY(retWin) : targetBoxBottomWin;
        CGFloat ox = boxRightWin - 19.7;
        CGFloat oy = boxBotWin - 19.7;
        CGPoint localO = [vc.view convertPoint:CGPointMake(ox, oy) fromView:nil];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        btn.frame = CGRectMake(localO.x, localO.y, 32.0, 32.0);
        [CATransaction commit];
        [vc.view bringSubviewToFront:btn];

        static NSTimeInterval sLastPosLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastPosLog > 2.0) {
            sLastPosLog = now;
            PBLog([NSString stringWithFormat:@"[HANDLE] pos win=(%.1f,%.1f) inkBottom=%.1f retBottom=%.1f HGHT=%.0f",
                  ox, oy, CGRectGetMaxY(inkWin), boxBotWin, gPBHght]);
        }
    } @finally { sInPBLayoutSync = NO; }
}

static void PBApplyFontModeVisuals(void) {
    if (!gPBSessionActive) return;
    UIView *host = gPBLabelHost;
    UIView *tv = host ? PBFindProminentTimeViewInHost(host) : nil;
    if (!tv && gPBRootVC && gPBRootVC.isViewLoaded) tv = PBFindProminentTimeViewInHost(gPBRootVC.view);
    if (gPBSelectedFontIdx > 0) {
        if (tv) LTNRestoreTimeView(tv);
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
    (void)s;
    pct = MAX(0.0, MIN(100.0, round(pct)));
    gPBGlassStrength = pct;
    gPBGlassEnabled = (pct > 0.5);
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL shouldPost = up || (now - gPBLastGlassPostAt >= 0.12);
    if (shouldPost) gPBLastGlassPostAt = now;
    PBMergePrefs(@{
        @"GlassStrength": @((NSInteger)pct),
        @"GlassEnabled": @(gPBGlassEnabled ? 1 : 0)
    }, shouldPost);
    // 立即刷新 PosterBoard 预览与锁屏原生时间玻璃强度
    UIView *tv = gPBLabelHost ? PBFindProminentTimeViewInHost(gPBLabelHost) : nil;
    if (!tv && gPBRootVC && gPBRootVC.isViewLoaded) tv = PBFindProminentTimeViewInHost(gPBRootVC.view);
    if (tv) LTNGlassSyncOnTimeView(tv);
    if (up) PBLog([NSString stringWithFormat:@"[GLASS-SLIDER] PB 原生色滑杆驱动玻璃强度 pct=%.0f", pct]);
}
- (void)glassChanged:(UISlider *)s { [self applyGlassPct:s.value touchUp:NO sender:s]; }
- (void)glassTouchUp:(UISlider *)s { [self applyGlassPct:s.value touchUp:YES sender:s]; }

- (void)rainbowTap:(UIButton *)btn {
    (void)btn;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    gPBLastRainbowTapAt = now;
    NSInteger next = (gPBGradientPreset + 1) % 4;
    gPBGradientPreset = next;
    // 192：彩虹圆点不再自绘渐变文字，改为映射预设代表纯色并写入原生文本颜色（原生 label 自行染色）
    static NSString *hexes[4] = { @"FF5E7E", @"D490CA", @"4FACFE", @"FFB53D" };
    NSString *hx = hexes[next % 4];
    UIColor *col = PBColorFromHex(hx, 1.0);
    PBMergePrefs(@{ @"GradientPreset": @(next), @"BTColorHex": hx }, YES);
    if (col) {
        UIView *host = gPBLabelHost;
        UIView *tv = host ? PBFindProminentTimeViewInHost(host) : nil;
        if (tv) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:tv];
            while (stack.count) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:[UILabel class]]) ((UILabel *)v).textColor = col;
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
            LTNGlassSyncOnTimeView(tv);
        }
    }
    [btn.superview setNeedsLayout];
    PBLog([NSString stringWithFormat:@"[GRADIENT] 彩虹圆点点击 -> preset=%ld 原生代表色 #%@", (long)next, hx]);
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
        if ([v isKindOfClass:[UISlider class]]) continue;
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
            if (arr.tag == 0x5241494E) continue;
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
    NSMutableArray<UIView *> *bfs = [NSMutableArray arrayWithObject:vcView];
    while (bfs.count) {
        UIView *v = bfs.lastObject; [bfs removeLastObject];
        
        if ([v isKindOfClass:[UISlider class]]) {
            UISlider *s = (UISlider *)v;
            if (s.isHidden || s.alpha < 0.1 || !s.window) continue;
            if (objc_getAssociatedObject(s, @"PBOwnGlassSlider")) continue;
            CGRect r = [s convertRect:s.bounds toView:nil];
            CGFloat cy = CGRectGetMidY(r);
            if (dotBottomWin > 0.0 && cy <= dotBottomWin + 2.0) continue;
            if (cy > bestY) { bestY = cy; best = s; }
        }
        for (UIView *sub in v.subviews) [bfs addObject:sub];
    }
    return best;
}

// ===================== 195：底部原生色滑杆 PREditingColorSlider 原位接管为“原生拉长短” =====================
// 原生事实（PosterKit 私有头实证）：
//   - PREditingColorPickerComponentViewController.sliderView 类型是 PREditingColorSlider（继承 UIControl，不是 UISlider！）
//   - value 是 double 0.0~1.0；thumbViewDidPan:/didTapTrackView:/_setSliderValue: 内部会改 currentColor 并发事件给 colorSliderDidUpdateColor:
//   - 原生粗细滑杆是 PREditingFontPickerComponentViewController.fontWeightSlider（PRFontWeightSlider，UISlider 子类）——完全不动它！
static const void *kPBStretchStartValKey = &kPBStretchStartValKey;
static const void *kPBStretchAnchorXKey = &kPBStretchAnchorXKey;

static IMP sPBOrigCSSetValue = NULL;
static IMP sPBOrigCSSetSliderValue = NULL;
static IMP sPBOrigCSUpdateColor = NULL;
static IMP sPBOrigCSPan = NULL;
static IMP sPBOrigCSTap = NULL;
static IMP sPBOrigCPColorSliderUpdate = NULL;
static IMP sPBOrigUISliderSetValue = NULL;
static IMP sPBOrigUISliderSetValueAnim = NULL;
static IMP sPBOrigControlSendActions = NULL;

static CGFloat PBStretchSliderValueOf(UIView *s) {
    if (!s) return 0.0;
    id v = PBKVC(s, @"value");
    if (v && [v respondsToSelector:@selector(doubleValue)]) return [v doubleValue];
    return 0.0;
}

static void PBSetStretchSliderPos(UIView *s, CGFloat val01) {
    if (!s) return;
    val01 = MAX(0.0, MIN(1.0, val01));
    sPBSettingGlassSliderValue = YES;
    @try {
        if (sPBOrigCSSetValue && objc_getAssociatedObject(s, kPBNativeGlassTagKey)) {
            ((void (*)(id, SEL, double))sPBOrigCSSetValue)(s, @selector(setValue:), val01);
        } else {
            [s setValue:@(val01) forKey:@"value"];
        }
        if ([s respondsToSelector:NSSelectorFromString(@"layoutThumbView")]) {
            ((void (*)(id, SEL))objc_msgSend)(s, NSSelectorFromString(@"layoutThumbView"));
        }
    } @catch (__unused NSException *e) {}
    sPBSettingGlassSliderValue = NO;
}

static void PBStretchApplyHGHT(UIView *s, CGFloat hght, BOOL touchUp, NSString *why) {
    hght = MAX(100.0, MIN(500.0, round(hght)));
    gPBHght = hght;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL shouldPost = touchUp || (now - gPBLastGlassPostAt >= 0.15);
    if (shouldPost) gPBLastGlassPostAt = now;
    PBMergePrefs(@{ @"BTHeight": @((NSInteger)lround(hght)) }, shouldPost);
    if (gPBSessionActive && gPBSelectedFontIdx == 0) {
        PBApplyPBTime2FontAndLayout();
    }
    static NSTimeInterval sLastStretchLog = 0.0;
    if (touchUp || now - sLastStretchLog >= 0.5) {
        sLastStretchLog = now;
        PBLog([NSString stringWithFormat:@"[STRETCH-SLIDER] 拉长短应用 why=%@ pos=%.3f HGHT=%.0f touchUp=%d",
               why ?: @"", PBStretchSliderValueOf(s), gPBHght, touchUp]);
    }
}

static CGFloat PBStretchTrackWidth(UIView *s) {
    CGFloat w = 0.0;
    @try {
        id tl = PBKVC(s, @"trackLayer");
        if ([tl isKindOfClass:[CALayer class]]) w = [(CALayer *)tl bounds].size.width;
    } @catch (__unused NSException *e) {}
    if (w < 20.0 && s.superview) w = s.superview.bounds.size.width;
    if (w < 20.0) w = s.bounds.size.width;
    if (w < 20.0) w = 200.0;
    return w;
}

static void PBStretchFromPan(UIView *self, UIPanGestureRecognizer *pan, BOOL isEnded) {
    CGFloat startV = 0.0, anchorX = 0.0;
    if (!isEnded) {
        NSNumber *sv = objc_getAssociatedObject(self, kPBStretchStartValKey);
        NSNumber *ax = objc_getAssociatedObject(self, kPBStretchAnchorXKey);
        if (!sv || !ax) {
            startV = PBStretchSliderValueOf(self);
            CGPoint loc = pan ? [pan locationInView:self.superview] : CGPointMake(startV * PBStretchTrackWidth(self), 0);
            anchorX = loc.x;
            objc_setAssociatedObject(self, kPBStretchStartValKey, @(startV), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(self, kPBStretchAnchorXKey, @(anchorX), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            startV = sv.doubleValue;
            anchorX = ax.doubleValue;
        }
        CGPoint loc2 = pan ? [pan locationInView:self.superview] : CGPointMake(anchorX, 0);
        CGFloat dx = loc2.x - anchorX;
        CGFloat v = MAX(0.0, MIN(1.0, startV + dx / PBStretchTrackWidth(self)));
        PBSetStretchSliderPos(self, v);
        PBStretchApplyHGHT(self, 100.0 + v * 400.0, NO, @"pan");
    } else {
        CGFloat v = PBStretchSliderValueOf(self);
        PBStretchApplyHGHT(self, 100.0 + v * 400.0, YES, @"touchUp");
        objc_setAssociatedObject(self, kPBStretchStartValKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, kPBStretchAnchorXKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void PBH_CSliderSetValue(id self, SEL _cmd, double value) {
    if (objc_getAssociatedObject(self, kPBNativeGlassTagKey) && !sPBSettingGlassSliderValue) {
        return; // 拦截颜色 alpha 写回，保持拉长短位置
    }
    if (sPBOrigCSSetValue) ((void (*)(id, SEL, double))sPBOrigCSSetValue)(self, _cmd, value);
}
static void PBH_CSliderSetSliderValue(id self, SEL _cmd, double value) {
    if (objc_getAssociatedObject(self, kPBNativeGlassTagKey) && !sPBSettingGlassSliderValue) {
        return;
    }
    if (sPBOrigCSSetSliderValue) ((void (*)(id, SEL, double))sPBOrigCSSetSliderValue)(self, _cmd, value);
}
static void PBH_CSliderUpdateColor(id self, SEL _cmd) {
    if (objc_getAssociatedObject(self, kPBNativeGlassTagKey)) return; // 不随拉长短位置改颜色
    if (sPBOrigCSUpdateColor) ((void (*)(id, SEL))sPBOrigCSUpdateColor)(self, _cmd);
}
static void PBH_CSliderPan(id self, SEL _cmd, UIPanGestureRecognizer *pan) {
    if (!objc_getAssociatedObject(self, kPBNativeGlassTagKey)) {
        if (sPBOrigCSPan) ((void (*)(id, SEL, id))sPBOrigCSPan)(self, _cmd, pan);
        return;
    }
    UIPanGestureRecognizer *p = pan;
    if (!p) { id pv = PBKVC(self, @"panGesture"); if ([pv isKindOfClass:[UIPanGestureRecognizer class]]) p = (UIPanGestureRecognizer *)pv; }
    if (!p) return;
    UIGestureRecognizerState st = p.state;
    if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        PBStretchFromPan((UIView *)self, p, YES);
    } else if (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged) {
        PBStretchFromPan((UIView *)self, p, NO);
    }
}
static void PBH_CSliderTap(id self, SEL _cmd, UITapGestureRecognizer *tg) {
    if (!objc_getAssociatedObject(self, kPBNativeGlassTagKey)) {
        if (sPBOrigCSTap) ((void (*)(id, SEL, id))sPBOrigCSTap)(self, _cmd, tg);
        return;
    }
    UITapGestureRecognizer *t = tg;
    if (!t) { id tv = PBKVC(self, @"tapGesture"); if ([tv isKindOfClass:[UITapGestureRecognizer class]]) t = (UITapGestureRecognizer *)tv; }
    if (!t) return;
    CGPoint loc = [t locationInView:(UIView *)self];
    CGFloat w = PBStretchTrackWidth((UIView *)self);
    CGFloat v = MAX(0.0, MIN(1.0, loc.x / w));
    PBSetStretchSliderPos((UIView *)self, v);
    PBStretchApplyHGHT((UIView *)self, 100.0 + v * 400.0, YES, @"tap");
}
static void PBH_CPColorSliderDidUpdateColor(id self, SEL _cmd, id slider) {
    if ([slider isKindOfClass:[NSObject class]] && objc_getAssociatedObject(slider, kPBNativeGlassTagKey)) {
        static NSTimeInterval sLastBlockColorLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastBlockColorLog > 1.0) {
            sLastBlockColorLog = now;
            PBLog(@"[STRETCH-SLIDER] 已拦截底部拉长短滑杆的原生改色回调（原生颜色不受影响）");
        }
        return;
    }
    if (sPBOrigCPColorSliderUpdate) ((void (*)(id, SEL, id))sPBOrigCPColorSliderUpdate)(self, _cmd, slider);
}

// UISlider 全局 hook 仅保留兜底：不标记任何 UISlider（粗细滑杆 PRFontWeightSlider 完全原生）
static void PBH_UISliderSetValue(id self, SEL _cmd, float value) {
    if (sPBOrigUISliderSetValue) ((void (*)(id, SEL, float))sPBOrigUISliderSetValue)(self, _cmd, value);
}
static void PBH_UISliderSetValueAnimated(id self, SEL _cmd, float value, BOOL animated) {
    if (sPBOrigUISliderSetValueAnim) ((void (*)(id, SEL, float, BOOL))sPBOrigUISliderSetValueAnim)(self, _cmd, value, animated);
}
static void PBH_UIControlSendActions(id self, SEL _cmd, UIControlEvents controlEvents) {
    // 若拉长短滑杆内部发出改色事件，剥掉 ValueChanged/TouchUp 阻断原生改色 target
    if (objc_getAssociatedObject(self, kPBNativeGlassTagKey)) {
        UIControlEvents pass = controlEvents & ~(UIControlEventValueChanged | UIControlEventTouchUpInside | UIControlEventTouchUpOutside);
        if (pass != 0 && sPBOrigControlSendActions) ((void (*)(id, SEL, UIControlEvents))sPBOrigControlSendActions)(self, _cmd, pass);
        return;
    }
    if (sPBOrigControlSendActions) ((void (*)(id, SEL, UIControlEvents))sPBOrigControlSendActions)(self, _cmd, controlEvents);
}

static UIView *PBFindColorSliderInView(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([NSStringFromClass([v class]) isEqualToString:@"PREditingColorSlider"]) return v;
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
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

        // 1) 用原生颜色修改：移除我们自插的彩虹圆点，不往原生色点行插任何按钮；原生色点行与原生彩虹色盘 100% 原生工作
        UIButton *rainbowBtn = objc_getAssociatedObject(vc, kPBRainbowBtnKey);
        if (rainbowBtn && rainbowBtn.superview) [rainbowBtn removeFromSuperview];
        objc_setAssociatedObject(vc, kPBRainbowBtnKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSMutableArray<UIView *> *dotScan = [NSMutableArray arrayWithObject:vc.view];
        while (dotScan.count) {
            UIView *v = dotScan.lastObject; [dotScan removeLastObject];
            if (v.tag == 0x5241494E && v != dotRow) { [v removeFromSuperview]; continue; }
            for (UIView *sub in v.subviews) [dotScan addObject:sub];
        }

        // 2) 底部原生色滑杆（PREditingColorSlider）原位接管为“原生拉长短”
        UIView *cs = nil;
        id slObj = PBKVC(vc, @"sliderView");
        if ([slObj isKindOfClass:[UIView class]] && [NSStringFromClass([slObj class]) isEqualToString:@"PREditingColorSlider"]) {
            cs = (UIView *)slObj;
        } else {
            cs = PBFindColorSliderInView(vc.view);
        }
        if (!cs || ![cs isDescendantOfView:vc.view]) return;

        UIView *oldRow = objc_getAssociatedObject(vc, kPBGlassRowAssocKey);
        if (oldRow && oldRow.superview) {
            if (stack && [stack.arrangedSubviews containsObject:oldRow]) [stack removeArrangedSubview:oldRow];
            [oldRow removeFromSuperview];
        }

        [UIView performWithoutAnimation:^{
            cs.hidden = NO;
            cs.alpha = 1.0;
            cs.userInteractionEnabled = YES;
            if (stack) {
                for (UIView *arr in stack.arrangedSubviews) {
                    if (PBViewContainsView(arr, cs)) { if (arr.hidden) arr.hidden = NO; break; }
                }
            }
            objc_setAssociatedObject(cs, kPBNativeGlassTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            BOOL inited = [objc_getAssociatedObject(cs, kPBNativeGlassInitKey) boolValue];
            CGFloat curPct = PBStretchSliderValueOf(cs);
            CGFloat wantPct = MAX(0.0, MIN(1.0, (gPBHght - 100.0) / 400.0));
            if (!inited) {
                PBSetStretchSliderPos(cs, wantPct);
                objc_setAssociatedObject(cs, kPBNativeGlassInitKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            } else if (!cs.isTracking && !sPBSettingGlassSliderValue) {
                if (fabs(curPct - wantPct) > 0.01) PBSetStretchSliderPos(cs, wantPct);
            }
        }];
        if (gPBSelectedFontIdx == 0) {
            UIView *tv = gPBLabelHost ? PBFindProminentTimeViewInHost(gPBLabelHost) : nil;
            if (!tv && gPBRootVC) tv = PBFindProminentTimeViewInHost(gPBRootVC.view);
            if (tv) LTNGlassSyncOnTimeView(tv);
        }

        static NSTimeInterval sLastPanelLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastPanelLog > 4.0) {
            sLastPanelLog = now;
            PBLog([NSString stringWithFormat:@"[STRETCH-SLIDER] PB 底部原生色滑杆原位接管为拉长短(原生颜色/粗细走原生) class=%@ value=%.3f HGHT=%.0f dotRow=%d",
                  NSStringFromClass([cs class]), PBStretchSliderValueOf(cs), gPBHght, dotRow != nil]);
        }
    } @catch (__unused NSException *e) {
        PBLog([NSString stringWithFormat:@"[STRETCH-SLIDER] PB 布局异常：%@", e]);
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
        gPBGlassStrength = MAX(0.0, MIN(100.0, PBNum(prefs, @"GlassStrength", 65.0)));
        gPBGlassEnabled = (PBNum(prefs, @"GlassEnabled", 0.0) > 0.5);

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

    // 清理 PosterBoard 内我们的预览改动：恢复原字体与 frame、移除玻璃层（原生 reticle 恢复原 frame/path）
    PBApplyReticleStretch(0.0, NO);
    if (gPBLabelHost) {
        UIView *tv = PBFindProminentTimeViewInHost(gPBLabelHost);
        if (tv) LTNRestoreTimeView(tv);
    }
    if (gPBRootVC && gPBRootVC.isViewLoaded) {
        LTNRestoreTimeViewsInView(gPBRootVC.view);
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
                NSString *t = [(UIButton *)v currentTitle] ?: [((UIButton *)v).titleLabel text] ?: @"";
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
            }
        }
    } @catch (__unused NSException *e) {}
}

static IMP sPBTimeUpdateStr = NULL;
static IMP sPBTimeSetAlpha = NULL;
static void PBH_TimeUpdateString(id self, SEL _cmd) {
    if (sPBTimeUpdateStr) ((void (*)(id, SEL))sPBTimeUpdateStr)(self, _cmd);
    if (gPBSessionActive && gPBSelectedFontIdx == 0) {
        LTNApplyToTimeView((UIView *)self);
        LTNGlassSyncOnTimeView((UIView *)self);
    }
}
static void PBH_TimeSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    if (sPBTimeSetAlpha) ((void (*)(id, SEL, CGFloat))sPBTimeSetAlpha)(self, _cmd, alpha);
    // 不再压制原生时间透明度：原生 label 自身绘制 axs66 拉长字
    if (gPBSessionActive && gPBSelectedFontIdx == 0) {
        UIView *tv = (UIView *)self;
        if (tv.layer.opacity < 0.99) tv.layer.opacity = 1.0f;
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
        static BOOL sPBGlassDragInProgress = NO; (void)sPBGlassDragInProgress;
        CGFloat pgs = MAX(0.0, MIN(100.0, PBNum(prefs, @"GlassStrength", gPBGlassStrength)));
        if (fabs(pgs - gPBGlassStrength) > 0.5) gPBGlassStrength = pgs;
        gPBGlassEnabled = (PBNum(prefs, @"GlassEnabled", gPBGlassEnabled ? 1.0 : 0.0) > 0.5);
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
            PBApplyPBTime2FontAndLayout();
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

    // 195：底部原生色滑杆 PREditingColorSlider 原位接管为“拉长短”，原生粗细滑杆完全不动
    PBHook([UISlider class], @selector(setValue:), (IMP)PBH_UISliderSetValue, &sPBOrigUISliderSetValue);
    PBHook([UISlider class], NSSelectorFromString(@"setValue:animated:"), (IMP)PBH_UISliderSetValueAnimated, &sPBOrigUISliderSetValueAnim);
    PBHook([UIControl class], @selector(sendActionsForControlEvents:), (IMP)PBH_UIControlSendActions, &sPBOrigControlSendActions);
    Class csCls = NSClassFromString(@"PREditingColorSlider");
    if (csCls) {
        PBHook(csCls, @selector(setValue:), (IMP)PBH_CSliderSetValue, &sPBOrigCSSetValue);
        PBHook(csCls, NSSelectorFromString(@"_setSliderValue:"), (IMP)PBH_CSliderSetSliderValue, &sPBOrigCSSetSliderValue);
        PBHook(csCls, NSSelectorFromString(@"updateCurrentColorForCurrentValue"), (IMP)PBH_CSliderUpdateColor, &sPBOrigCSUpdateColor);
        PBHook(csCls, NSSelectorFromString(@"thumbViewDidPan:"), (IMP)PBH_CSliderPan, &sPBOrigCSPan);
        PBHook(csCls, NSSelectorFromString(@"didTapTrackView:"), (IMP)PBH_CSliderTap, &sPBOrigCSTap);
    }
    if (cpCls) {
        PBHook(cpCls, NSSelectorFromString(@"colorSliderDidUpdateColor:"), (IMP)PBH_CPColorSliderDidUpdateColor, &sPBOrigCPColorSliderUpdate);
    }

    // 共享原生字体源头映射模块（195：原生字号 + 原生 wght 权重映射 + HGHT 拉长；原生颜色直通）
    LTNSetProviders((LTNProviderBlocks){
        .enabled = ^BOOL(void) { return gPBSessionActive && gPBSelectedFontIdx == 0; },
        .hght = ^CGFloat(void) { return gPBHght; },
        .wdth = ^CGFloat(void) { return gPBWidthAxis > 0 ? gPBWidthAxis : 100.0; },
        .pointSize = ^CGFloat(void) { return 0.0; },
        .wght = ^CGFloat(void) { return gPBWeight > 0 ? gPBWeight : 400.0; },
        .glassEnabled = ^BOOL(void) { return NO; },
        .glassStrength = ^CGFloat(void) { return 0.0; },
        .onNativeWeight = ^(CGFloat w) {
            if (w >= 1.0 && w <= 1000.0 && fabs(w - gPBWeight) >= 1.0) {
                gPBWeight = w;
            }
        }
    }, ^(NSString *msg) { PBLog(msg); });
    LTNInstallHooks();

    PBLog([NSString stringWithFormat:@"[INIT] PosterBoard v195 hook 安装完成 rootCls=%d dispCls=%d tvCls=%d pdcCls=%d cpCls=%d sliderSetV=%d sliderAnimV=%d ctrlSend=%d",
          rootCls != nil, dispCls != nil, tvCls != nil, pdcCls != nil, cpCls != nil,
          sPBOrigUISliderSetValue != NULL, sPBOrigUISliderSetValueAnim != NULL, sPBOrigControlSendActions != NULL]);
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
            NSString *mark = [NSString stringWithFormat:@"version=v195\ntime=%@\nproc=%@\npid=%d\nselfPath=%@\n",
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
            PBLog(@"LockTimePB 已加载并启动定时巡检（v195 原生字体拉长+原生字体映射+原生颜色/粗细/拉长短）");
        });
    }
}
