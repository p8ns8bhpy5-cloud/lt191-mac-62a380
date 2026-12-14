//
//  LockTimePrefsRootListController.m
//  设置面板：写入偏好 plist 后发 Darwin 通知，SpringBoard 端主线程实时生效
//  v78：时间2 已独立成插件，主插件仅时间1；日期位置 X 为右边缘（右对齐向左延伸）
//

#import "LockTimePrefsRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static NSString *const kFontsDir  = @"/var/mobile/LockTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.locktime.prefschanged";

// —— 双值编辑框分隔符保护（swizzle UITextField 编辑路径）——
// 位置/字号/颜色/字体等输入框中的 “,” 与 “/” 可以复制但不能删除，
// 防止改数值时误删分隔符；全选整体替换仍允许（用户主动重填）。
// 不用 delegate 拦截：PSEditTextCell 的 delegate 是自身（负责保存），替换会破坏保存，
// 且挂载时机不可靠；直接在 UITextField 的 deleteBackward / replaceRange:withText: /
// insertText: / cut: 上 swizzle，所有编辑路径硬拦截。

static BOOL LTIsSepChar(unichar c) {
    return c == ',' || c == '/' || c == 0xFF0C;   // 半角/全角逗号、斜杠
}

static BOOL LTRangeContainsSep(NSString *text, NSRange range) {
    NSUInteger loc = range.location;
    NSUInteger len = range.length;
    if (loc + len > text.length) return NO;
    for (NSUInteger i = loc; i < loc + len; i++) {
        if (LTIsSepChar([text characterAtIndex:i])) return YES;
    }
    return NO;
}

// 目标输入框：位于 PSEditTextCell 内（Preferences 编辑框），或文本含逗号/斜杠（兜底）
static BOOL LTIsGuardedField(UITextField *tf) {
    UIView *v = tf;
    while (v) {
        if ([NSStringFromClass([v class]) isEqualToString:@"PSEditTextCell"]) return YES;
        v = v.superview;
    }
    NSString *t = tf.text ?: @"";
    return t.length >= 2 && ([t containsString:@","] || [t containsString:@"/"]);
}

static void LTTSwizzle(Class cls, SEL orig, SEL repl) {
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod(cls, repl);
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

@interface UITextField (LockTimeSepGuard)
@end

@implementation UITextField (LockTimeSepGuard)

// 退格 / 选中删除
- (void)LTT_deleteBackward {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        NSString *text = self.text ?: @"";
        NSInteger pos = sel ? [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start] : 0;
        NSInteger len = sel ? [self offsetFromPosition:sel.start toPosition:sel.end] : 0;
        if (len > 0) {
            NSRange r = NSMakeRange(pos, len);
            // 全选删除放行；选中段含分隔符则拒绝
            if (!(pos == 0 && len == (NSInteger)text.length) && LTRangeContainsSep(text, r)) return;
        } else {
            // 退格：光标前一个字符是分隔符则拒绝
            if (pos > 0 && pos <= (NSInteger)text.length && LTIsSepChar([text characterAtIndex:pos - 1])) return;
        }
    }
    [self LTT_deleteBackward];
}

// 覆盖 / 粘贴 / 全选替换
- (void)LTT_replaceRange:(UITextRange *)range withText:(NSString *)text {
    if (LTIsGuardedField(self)) {
        NSString *full = self.text ?: @"";
        NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:range.start];
        NSInteger len = [self offsetFromPosition:range.start toPosition:range.end];
        NSRange r = NSMakeRange(loc, len);
        BOOL fullReplace = (loc == 0 && len == (NSInteger)full.length && text.length > 0);
        if (!fullReplace && LTRangeContainsSep(full, r)) return;
    }
    [self LTT_replaceRange:range withText:text];
}

// 打字（覆盖选中段时）
- (void)LTT_insertText:(NSString *)text {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        if (sel) {
            NSString *full = self.text ?: @"";
            NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start];
            NSInteger len = [self offsetFromPosition:sel.start toPosition:sel.end];
            if (len > 0) {
                NSRange r = NSMakeRange(loc, len);
                BOOL fullReplace = (loc == 0 && len == (NSInteger)full.length);
                if (!fullReplace && LTRangeContainsSep(full, r)) return;
            }
        }
    }
    [self LTT_insertText:text];
}

// 剪切（删除选中段）
- (void)LTT_cut:(id)sender {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        if (sel) {
            NSString *full = self.text ?: @"";
            NSInteger loc = [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start];
            NSInteger len = [self offsetFromPosition:sel.start toPosition:sel.end];
            if (len > 0) {
                NSRange r = NSMakeRange(loc, len);
                if (!(loc == 0 && len == (NSInteger)full.length) && LTRangeContainsSep(full, r)) return;
            }
        }
    }
    [self LTT_cut:sender];
}

@end

@implementation LockTimePrefsRootListController

+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [UITextField class];
        LTTSwizzle(cls, @selector(deleteBackward), @selector(LTT_deleteBackward));
        LTTSwizzle(cls, @selector(replaceRange:withText:), @selector(LTT_replaceRange:withText:));
        LTTSwizzle(cls, @selector(insertText:), @selector(LTT_insertText:));
        LTTSwizzle(cls, @selector(cut:), @selector(LTT_cut:));
    });
}

- (NSMutableArray *)specifiers {
    _specifiers = [self loadSpecifiersFromPlistName:@"LockTimeRoot" target:self];
    // 确保自定义字体目录存在，用户可直接用 Filza 放入 ttf/otf
    [[NSFileManager defaultManager] createDirectoryAtPath:kFontsDir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    id v = prefs[key];
    if (v == nil) v = [specifier propertyForKey:@"default"];
    return v;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];

    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    [prefs setObject:value forKey:key];

    // 时间1 拆分联动：打开开关 → 位置/字号/颜色/字体自动补双值（位置分钟段=时钟X+25,时钟Y；字号/颜色=时钟值；
    // 字体=时钟字体/分钟字体，留空则显示 “/”）；关闭开关 → 去掉 / 后面的分钟段
    if ([key isEqualToString:@"TimeSplit"]) {
        if ([value boolValue]) {
            [self linkSplitPairXY:prefs];
            [self linkSplitPairSame:prefs key:@"TimeSizeWeight"];
            [self linkSplitPairSame:prefs key:@"TimeColorHex"];
            [self linkSplitFont:prefs];
        } else {
            [self unlinkSplitPair:prefs key:@"TimeXY"];
            [self unlinkSplitPair:prefs key:@"TimeSizeWeight"];
            [self unlinkSplitPair:prefs key:@"TimeColorHex"];
            [self unlinkSplitPair:prefs key:@"TimeFont"];
        }
    }

    [prefs writeToFile:kPrefsPath atomically:YES];

    // 通知 SpringBoard 端主线程刷新，无需注销
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, NULL, YES);
    [self reloadSpecifiers];
}

// —— 时间1 拆分联动 ——
// 打开拆分：位置补 “时钟X,时钟Y/时钟X+25,时钟Y”（分钟段留空/无 / 时自动补；已有 / 分钟段则保留用户手动值）
- (void)linkSplitPairXY:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeXY"];
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"100,60";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;   // 已有分钟段，保留
    NSString *clock = [parts.firstObject stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *xy = [clock componentsSeparatedByString:@","];
    CGFloat x = 100, y = 60;
    if (xy.count >= 1) x = [xy[0] doubleValue];
    if (xy.count >= 2) y = [xy[1] doubleValue];
    NSString *min = [NSString stringWithFormat:@"%.0f,%.0f", x + 25, y];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", clock, min] forKey:@"TimeXY"];
}

// 打开拆分：字号/颜色补 “值/值”（分钟与时钟一致）
- (void)linkSplitPairSame:(NSMutableDictionary *)prefs key:(NSString *)key {
    NSString *raw = [prefs objectForKey:key];
    if (![raw isKindOfClass:[NSString class]] || !raw.length)
        raw = ([key isEqualToString:@"TimeSizeWeight"]) ? @"18,4" : @"FFFFFF,100";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;   // 已有分钟段，保留
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:key];
}

// 打开拆分：字体补 “时钟字体/分钟字体”（留空显示 “/”，用户分别填写前后）
- (void)linkSplitFont:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeFont"];
    if (![raw isKindOfClass:[NSString class]]) raw = @"";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;   // 已有分钟段，保留
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:@"TimeFont"];
}

// 关闭拆分：去掉 / 后面的分钟段（只留前面的时钟/主值）
- (void)unlinkSplitPair:(NSMutableDictionary *)prefs key:(NSString *)key {
    NSString *raw = [prefs objectForKey:key];
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count < 2) return;
    [prefs setObject:parts.firstObject forKey:key];
}

@end
