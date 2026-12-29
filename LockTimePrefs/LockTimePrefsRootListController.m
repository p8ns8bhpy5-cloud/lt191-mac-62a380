//
//  LockTimePrefsRootListController.m
//  设置面板：写入偏好 plist 后发 Darwin 通知，SpringBoard 端主线程实时生效
//  165：
//   - 时间1 时钟/分钟合并为一个“选择字体”，日期/星期合并为一个“选择字体”（均写双段相同值）
//   - 农历/自定义文本只保留“选择字体”，所有导入统一收归底部“字体库”组
//   - 字体改为“导入字体（文件 App）+ 选择字体（自动枚举 /var/mobile/LockTime/Fonts）”
//  173：
//   - 拆分时钟与分钟后，时钟/分钟字体重新独立：TimeFont 双段 segment0/1 分别选择；
//     “选择字体（分钟）”按钮带 showWhenKey=TimeSplit，仅拆分开启时出现（getter 条件过滤）。
//   - 字号/粗细/颜色仍时钟分钟共用；DateFont（日期/星期）保持双段相同。
//

#import "LockTimePrefsRootListController.h"
#import "LockTimeTheme.h"
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSListController.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static NSString *const kFontsDir  = @"/var/mobile/LockTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.locktime.prefschanged";

// —— 双值编辑框分隔符保护（swizzle UITextField 编辑路径）——
// 位置/字号/颜色等输入框中的 “,” 与 “/” 可以复制但不能删除，
// 防止改数值时误删分隔符；全选整体替换仍允许（用户主动重填）。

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

- (void)LTT_deleteBackward {
    if (LTIsGuardedField(self)) {
        UITextRange *sel = self.selectedTextRange;
        NSString *text = self.text ?: @"";
        NSInteger pos = sel ? [self offsetFromPosition:self.beginningOfDocument toPosition:sel.start] : 0;
        NSInteger len = sel ? [self offsetFromPosition:sel.start toPosition:sel.end] : 0;
        if (len > 0) {
            NSRange r = NSMakeRange(pos, len);
            if (!(pos == 0 && len == (NSInteger)text.length) && LTRangeContainsSep(text, r)) return;
        } else {
            if (pos > 0 && pos <= (NSInteger)text.length && LTIsSepChar([text characterAtIndex:pos - 1])) return;
        }
    }
    [self LTT_deleteBackward];
}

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

@interface LockTimePrefsRootListController () <UIDocumentPickerDelegate, UIColorPickerViewControllerDelegate>
@property (nonatomic, strong) UIColorPickerViewController *lt_colorPicker;
@property (nonatomic, copy) NSString *lt_colorKey;
@property (nonatomic, assign) NSInteger lt_colorSegment;
@end

// 178：颜色选择器工具——“RRGGBB,alpha(0-100)” ↔ UIColor；cell 左侧圆形色块。
static UIColor *LTColorFromSegmentString(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return [UIColor whiteColor];
    NSString *hex = s;
    CGFloat alphaPct = 100.0;
    NSRange comma = [s rangeOfString:@","];
    if (comma.location != NSNotFound) {
        hex = [s substringToIndex:comma.location];
        NSString *ap = [[s substringFromIndex:comma.location + 1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (ap.length) alphaPct = ap.doubleValue;
    }
    hex = [[hex stringByReplacingOccurrencesOfString:@"#" withString:@""]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].uppercaseString;
    unsigned int v = 0;
    if (hex.length == 6 && [[NSScanner scannerWithString:hex] scanHexInt:&v]) {
        CGFloat a = MAX(0.0, MIN(1.0, alphaPct / 100.0));
        return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                               green:((v >> 8) & 0xFF) / 255.0
                                blue:(v & 0xFF) / 255.0 alpha:a];
    }
    return [UIColor whiteColor];
}

static NSString *LTHexAlphaStringFromColor(UIColor *color) {
    if (!color) color = [UIColor whiteColor];
    CGFloat r = 0, g = 0, b = 0, a = 1;
    // 色轮返回的颜色为 RGB 兼容空间，getRed 直接可取；极少数灰度空间用 CGColor 组件兜底。
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGColorRef cg = color.CGColor;
        size_t n = CGColorGetNumberOfComponents(cg);
        const CGFloat *c = CGColorGetComponents(cg);
        if (n >= 4 && c) { r = c[0]; g = c[1]; b = c[2]; a = c[3]; }
        else if (n == 2 && c) { r = g = b = c[0]; a = c[1]; }
        else { r = g = b = 1.0; a = 1.0; }
    }
    int ri = (int)lround(MAX(0.0, MIN(1.0, r)) * 255.0);
    int gi = (int)lround(MAX(0.0, MIN(1.0, g)) * 255.0);
    int bi = (int)lround(MAX(0.0, MIN(1.0, b)) * 255.0);
    int ai = (int)lround(MAX(0.0, MIN(1.0, a)) * 100.0);
    return [NSString stringWithFormat:@"%02X%02X%02X,%d", ri, gi, bi, ai];
}

static UIImage *LTColorDotImage(UIColor *color) {
    CGFloat d = 22.0;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(d, d), NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect circle = CGRectMake(1.5, 1.5, d - 3.0, d - 3.0);
    CGContextSetFillColorWithColor(ctx, (color ?: [UIColor whiteColor]).CGColor);
    CGContextFillEllipseInRect(ctx, circle);
    CGContextSetStrokeColorWithColor(ctx, [[UIColor separatorColor] CGColor]);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokeEllipseInRect(ctx, circle);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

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

#pragma mark - 品牌头部与主题

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"漾 时";
    self.view.tintColor = LTThemeColor();
    self.table.tintColor = LTThemeColor();
    // 180：移除顶部品牌大卡片（图标 + 名称 + 说明），总开关组直接置顶；不挂 tableHeaderView。
    self.table.tableHeaderView = nil;
}

// 180：总开关行加高，给放大的开关 / 标题留足垂直空间；其余行沿用系统默认高度。
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *specifier = [self specifierAtIndexPath:indexPath];
    if ([[specifier propertyForKey:@"key"] isEqualToString:@"Enable"]) {
        return 66.0;
    }
    // 防御：PSListController 若未实现该 delegate 方法，直接向 super 发消息会 unrecognized selector 崩溃。
    if ([self.superclass instancesRespondToSelector:@selector(tableView:heightForRowAtIndexPath:)]) {
        return [super tableView:tableView heightForRowAtIndexPath:indexPath];
    }
    return 44.0;
}

// 每个 cell 即将显示时统一主题：开关着色 + 左侧 SF Symbol 图标。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    PSSpecifier *specifier = [self specifierAtIndexPath:indexPath];
    if (!specifier) return;
    [self lt_applyThemeToCell:cell specifier:specifier];
}

- (void)lt_applyThemeToCell:(UITableViewCell *)cell specifier:(PSSpecifier *)specifier {
    NSString *cellKey = [specifier propertyForKey:@"key"];
    BOOL isMasterSwitch = [cellKey isEqualToString:@"Enable"];

    // 开关统一为主题色（UISwitch 可能挂在 accessoryView 或 contentView）。
    for (UIView *sub in [self lt_allSubviewsOfView:cell]) {
        if ([sub isKindOfClass:[UISwitch class]]) {
            UISwitch *sw = (UISwitch *)sub;
            sw.onTintColor = LTThemeColor();
            // 180：总开关行放大开关；其余行恢复标准尺寸（cell 复用防残留）。
            sw.transform = isMasterSwitch
                ? CGAffineTransformMakeScale(1.30, 1.30)
                : CGAffineTransformIdentity;
        }
    }

    // 总开关标题放大加粗；其余行恢复系统标准字体（cell 复用防残留）。
    cell.textLabel.font = isMasterSwitch
        ? [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold]
        : [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];

    // 每次显示先恢复文本自适应默认，避免 cell 复用把颜色行的缩小设置带到其他行。
    cell.textLabel.adjustsFontSizeToFitWidth = NO;
    cell.textLabel.minimumScaleFactor = 1.0;

    // 178：颜色按钮行：左侧显示当前颜色圆点，不使用 SF Symbol 图标；标题追加当前色值，小屏自动缩小防截断。
    NSNumber *colorSegNum = [specifier propertyForKey:@"colorSegment"];
    if (colorSegNum != nil) {
        NSString *colorKey = [specifier propertyForKey:@"key"];
        NSString *raw = [self lt_colorSegmentRawForKey:colorKey segment:colorSegNum.integerValue];
        cell.imageView.image = LTColorDotImage(LTColorFromSegmentString(raw));
        cell.imageView.contentMode = UIViewContentModeCenter;
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.textLabel.minimumScaleFactor = 0.7;
        return;
    }

    // 仅开关行 / 按钮行加左侧图标；文本输入行（PSEditTextCell）布局特殊，保持系统原样避免错位。
    NSString *cellClass = NSStringFromClass([cell class]);
    BOOL iconable = [cellClass containsString:@"SwitchCell"] ||
                    [cellClass containsString:@"ButtonCell"];
    if (!iconable) {
        if (cell.imageView.image) cell.imageView.image = nil;
        return;
    }

    NSString *symbol = [self lt_symbolNameForSpecifier:specifier];
    if (symbol.length) {
        UIImage *image = LTSymbolImage(symbol, isMasterSwitch ? 24.0 : 18.0);
        if (image) {
            cell.imageView.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            cell.imageView.tintColor = LTThemeColor();
            cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
        }
    } else if (cell.imageView.image) {
        cell.imageView.image = nil;
    }
}

- (NSArray<UIView *> *)lt_allSubviewsOfView:(UIView *)view {
    NSMutableArray<UIView *> *result = [NSMutableArray array];
    for (UIView *sub in view.subviews) {
        [result addObject:sub];
        [result addObjectsFromArray:[self lt_allSubviewsOfView:sub]];
    }
    return result;
}

- (NSString *)lt_symbolNameForSpecifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length) return [self lt_symbolNameForKey:key];

    // 字体按钮没有 key，按 action 区分。
    SEL actionSel = specifier->action;
    NSString *action = actionSel ? NSStringFromSelector(actionSel)
                                  : [specifier propertyForKey:@"action"];
    if ([action isKindOfClass:[NSString class]]) {
        if ([action isEqualToString:@"lt_pickFont:"]) return @"textformat";
        if ([action isEqualToString:@"lt_importFont:"]) return @"square.and.arrow.down.fill";
        if ([action isEqualToString:@"lt_refreshFonts:"]) return @"arrow.clockwise";
    }
    return nil;
}

- (NSString *)lt_symbolNameForKey:(NSString *)key {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = @{
            // 总开关 / 时间1
            @"GlassEnabled": @"drop.fill",
            @"GlassRefraction": @"arrow.up.left.and.down.right.magnifyingglass",
            @"GlassThickness": @"square.3.layers.3d.down.right",
            @"GlassBezel": @"circle.dashed.inset.filled",
            @"GlassDispersion": @"circle.hexagongrid.fill",
            @"GlassBlur": @"aqi.medium",
            @"GlassSpecular": @"sparkles",
            @"GlassTintAlpha": @"paintpalette.fill",
            @"Enable": @"power.circle.fill",
            @"Time1Enabled": @"clock.fill",
            @"TimeSplit": @"square.split.2x1.fill",
            @"TimeXY": @"arrow.up.left.and.arrow.down.right",
            @"TimeSizeWeight": @"textformat.size",
            @"TimeColorHex": @"paintpalette.fill",
            @"TimeFont": @"textformat",
            @"Time1Compact": @"rectangle.compress.vertical",
            // 时间2
            @"Time2Enabled": @"clock.badge.checkmark.fill",
            @"BTHeight": @"arrow.up.and.down",
            @"BTWidth": @"arrow.left.and.right",
            @"BTWeight": @"bold",
            @"BTFontSize": @"textformat.size",
            @"BTTopY": @"arrow.up.to.line",
            @"BTColorHex": @"paintpalette.fill",
            // 日期与星期
            @"DateWeekEnabled": @"calendar",
            @"DateWeekEnglish": @"globe",
            @"DateCompact": @"calendar.badge.clock",
            @"WeekPrefix": @"textformat",
            @"DateXY": @"arrow.up.left.and.arrow.down.right",
            @"DateSizeWeight": @"textformat.size",
            @"DateColorHex": @"paintpalette.fill",
            @"DateFont": @"textformat",
            // 农历
            @"LunarEnabled": @"moon.stars.fill",
            @"LunarXY": @"arrow.up.left.and.arrow.down.right",
            @"LunarSizeWeight": @"textformat.size",
            @"LunarColorHex": @"paintpalette.fill",
            @"LunarFont": @"textformat",
            // 自定义文本
            @"CustomText": @"text.bubble.fill",
            @"CustomXY": @"arrow.up.left.and.arrow.down.right",
            @"CustomSizeWeight": @"textformat.size",
            @"CustomColorHex": @"paintpalette.fill",
            @"CustomFont": @"textformat",
            // 功能设置
            @"WidgetOffset": @"arrow.up.and.down",
            @"LockXY": @"lock.fill",
            @"LockScale": @"lock.rotation",
        };
    });
    return map[key];
}

#pragma mark - 偏好读写

- (void)reloadSpecifiers {
    _specifiers = nil;
    [super reloadSpecifiers];
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"LockTimeRoot" target:self];
        [self lt_applyConditionalSpecifiers];
    }
    // 确保自定义字体目录存在，用户可直接用 Filza 放入 ttf/otf/ttc
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    // 173：条件显示项已在初次加载（或 reloadSpecifiers 清空缓存）时过滤
    // 合并字体（日期/星期）旧配置一次性归一化为双段相同值
    [self lt_normalizeMergedFonts];
    // 显式绑定按钮 target/action（兜底：不依赖 plist 解析差异，保证“选择/导入/刷新”可点）
    [self lt_bindFontActions];
    // 给“选择字体”按钮动态追加当前已选字体名
    [self lt_refreshFontButtonTitles];
    // 178：给颜色按钮动态追加当前 #RRGGBB · 透明度
    [self lt_refreshColorButtonTitles];
    return _specifiers;
}

// 173：支持 plist 自定义属性 showWhenKey/showWhenValue：仅当某开关当前值等于 showWhenValue
// （缺省 showWhenValue=1，即开关打开）时保留该 specifier，否则从列表移除。
// 每次 reloadSpecifiers 都会重跑 specifiers getter，故开关切换后分钟字体按钮即时出现/消失。
- (void)lt_applyConditionalSpecifiers {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    NSMutableArray<PSSpecifier *> *kept = [NSMutableArray arrayWithCapacity:_specifiers.count];
    for (PSSpecifier *spec in _specifiers) {
        NSString *showKey = [spec propertyForKey:@"showWhenKey"];
        if ([showKey isKindOfClass:[NSString class]] && showKey.length) {
            id raw = prefs[showKey];
            BOOL on = [raw respondsToSelector:@selector(boolValue)] ? [raw boolValue] : NO;
            id wantRaw = [spec propertyForKey:@"showWhenValue"];
            BOOL wantOn = wantRaw ? [wantRaw boolValue] : YES;
            if (on != wantOn) continue;
        }
        [kept addObject:spec];
    }
    _specifiers = kept;
}

// 遍历所有带 action 的按钮 specifier，确保 target=self 且 action 已正确绑定
- (void)lt_bindFontActions {
    for (PSSpecifier *spec in _specifiers) {
        SEL sel = spec->action;
        if (!sel) {
            NSString *name = [spec propertyForKey:@"action"];
            if ([name isKindOfClass:[NSString class]] && name.length)
                sel = NSSelectorFromString(name);
        }
        if (sel && [self respondsToSelector:sel]) {
            spec.target = self;
            spec->action = sel;
        }
    }
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    id v = prefs[key];
    if (v == nil) v = [specifier propertyForKey:@"default"];
    // 174：双段输入框（字号/粗细、颜色）按 pairSegment 返回对应段；
    // 缺段（旧单段配置/未拆分）回退第一段（时钟），保证分钟框在首次拆分前也有合理显示。
    id segProp = [specifier propertyForKey:@"pairSegment"];
    if (segProp && [v isKindOfClass:[NSString class]]) {
        NSInteger seg = [segProp integerValue];
        NSArray<NSString *> *parts = [(NSString *)v componentsSeparatedByString:@"/"];
        if (seg >= 0 && seg < (NSInteger)parts.count) return [self lt_trim:parts[seg]];
        if (parts.count) return [self lt_trim:parts.firstObject];
        return @"";
    }
    // 178：TimeXY 是“时钟/分钟”单框整串编辑。拆分关闭时框内只显示时钟段（底层仍保留分钟段，
    // 再次打开拆分时分钟位置不丢失）；拆分开启时显示完整 时钟/分钟 双段。
    if ([key isEqualToString:@"TimeXY"] && [v isKindOfClass:[NSString class]]) {
        BOOL splitOn = NO;
        id ts = prefs[@"TimeSplit"];
        if ([ts respondsToSelector:@selector(boolValue)]) splitOn = [ts boolValue];
        if (!splitOn) {
            NSArray<NSString *> *parts = [(NSString *)v componentsSeparatedByString:@"/"];
            if (parts.count) return [self lt_trim:parts.firstObject];
        }
    }
    return v;
}

- (NSString *)lt_trim:(NSString *)s {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];

    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];

    // 174：双段输入框（字号/粗细、颜色）按 pairSegment 只写对应段，保留另一段；
    // 若当前仍是单段（从未拆分），编辑时钟段直接整键覆盖为单段，避免产生空尾斜杠。
    id segProp = [specifier propertyForKey:@"pairSegment"];
    NSInteger pairSeg = segProp ? [segProp integerValue] : -1;
    if (pairSeg >= 0) {
        NSString *raw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
        BOOL hasPair = ([raw componentsSeparatedByString:@"/"].count >= 2);
        if (pairSeg == 0 && !hasPair) {
            [prefs setObject:value ?: @"" forKey:key];
        } else {
            [self lt_writePairValue:value forKey:key segment:pairSeg prefs:prefs];
        }
    } else if ([key isEqualToString:@"TimeXY"]) {
        // 178：拆分关闭时框内只有时钟段，写入时保留已存储的分钟段；拆分开启时整串覆盖。
        BOOL splitOn = NO;
        id ts = prefs[@"TimeSplit"];
        if ([ts respondsToSelector:@selector(boolValue)]) splitOn = [ts boolValue];
        NSString *newClock = [value isKindOfClass:[NSString class]] ? value : @"";
        if (splitOn) {
            [prefs setObject:newClock forKey:key];
        } else {
            NSString *oldRaw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
            NSArray<NSString *> *oldParts = [oldRaw componentsSeparatedByString:@"/"];
            if (oldParts.count >= 2) {
                NSString *minute = [self lt_trim:oldParts[1]];
                [prefs setObject:[NSString stringWithFormat:@"%@/%@", newClock, minute] forKey:key];
            } else {
                [prefs setObject:newClock forKey:key];
            }
        }
    } else {
        [prefs setObject:value forKey:key];
    }

    // 时间1 拆分联动：打开开关 → 位置/字号/颜色/字体自动补双值（仅当仍是单段时）。
    // 178：关闭拆分时所有双段值（含 TimeXY 分钟位置）一律保留，仅隐藏分钟编辑项；
    // 再次打开时用户之前为分钟设置的位置/字号/颜色/字体原样恢复，不再被重置为默认。
    if ([key isEqualToString:@"TimeSplit"]) {
        if ([value boolValue]) {
            [self linkSplitPairXY:prefs];
            [self linkSplitPairSame:prefs key:@"TimeSizeWeight"];
            [self linkSplitPairSame:prefs key:@"TimeColorHex"];
            [self linkSplitFont:prefs];
        }
    }

    // 时间1 / 时间2 互锁：打开其中一个开关，自动关闭另一个（SpringBoard 端 resolveTimeMode 再兜底归一化）。
    // 仅在“打开”时联动；关闭一个不强制打开另一个（允许两者都关，此时恢复系统原生时间）。
    if ([key isEqualToString:@"Time1Enabled"] && [value boolValue]) {
        [prefs setObject:@NO forKey:@"Time2Enabled"];
    } else if ([key isEqualToString:@"Time2Enabled"] && [value boolValue]) {
        [prefs setObject:@NO forKey:@"Time1Enabled"];
    }

    [prefs writeToFile:kPrefsPath atomically:YES];
    [self lt_postChanged];
    // 滑杆/颜色/文本等普通写入绝不能 reloadSpecifiers（重建 cell 会打断手指跟踪导致滑不动）。
    // 仅在条件显隐（TimeSplit 等）或互锁开关（Time1Enabled/Time2Enabled）变化时才刷新列表。
    NSString *showKeyProp = [specifier propertyForKey:@"showWhenKey"];
    BOOL needReload = [key isEqualToString:@"TimeSplit"] ||
                      [key isEqualToString:@"Time1Enabled"] ||
                      [key isEqualToString:@"Time2Enabled"] ||
                      (showKeyProp && [showKeyProp length] > 0);
    if (needReload) [self reloadSpecifiers];
}

- (void)linkSplitPairXY:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeXY"];
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"100,60";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *clock = [parts.firstObject stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *xy = [clock componentsSeparatedByString:@","];
    CGFloat x = 100, y = 60;
    if (xy.count >= 1) x = [xy[0] doubleValue];
    if (xy.count >= 2) y = [xy[1] doubleValue];
    NSString *min = [NSString stringWithFormat:@"%.0f,%.0f", x + 25, y];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", clock, min] forKey:@"TimeXY"];
}

- (void)linkSplitPairSame:(NSMutableDictionary *)prefs key:(NSString *)key {
    NSString *raw = [prefs objectForKey:key];
    if (![raw isKindOfClass:[NSString class]] || !raw.length)
        raw = ([key isEqualToString:@"TimeSizeWeight"]) ? @"18,4" : @"FFFFFF,100";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:key];
}

// 174：双段输入框（TimeSizeWeight / TimeColorHex）只写指定段，保留另一段；缺段补空。
- (void)lt_writePairValue:(id)value forKey:(NSString *)key segment:(NSInteger)segment
                     prefs:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
    NSMutableArray<NSString *> *parts =
        [[raw componentsSeparatedByString:@"/"] mutableCopy] ?: [NSMutableArray array];
    while ((NSInteger)parts.count <= segment) [parts addObject:@""];
    parts[segment] = [value isKindOfClass:[NSString class]] ? value : @"";
    [prefs setObject:[parts componentsJoinedByString:@"/"] forKey:key];
}

- (void)linkSplitFont:(NSMutableDictionary *)prefs {
    NSString *raw = [prefs objectForKey:@"TimeFont"];
    if (![raw isKindOfClass:[NSString class]]) raw = @"";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (parts.count >= 2) return;
    NSString *v = [parts.firstObject stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [prefs setObject:[NSString stringWithFormat:@"%@/%@", v, v] forKey:@"TimeFont"];
}

#pragma mark - 字体库枚举 / 导入 / 选择

// 枚举字体目录下全部 ttf/otf/ttc（按文件名排序）
- (NSArray<NSString *> *)lt_listFontFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kFontsDir error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in files) {
        NSString *lower = name.lowercaseString;
        if ([lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"]) {
            [out addObject:name];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

// 读取某字体 key 某一段当前值。
// segment：-1=单段整键（农历/自定义）；-2=合并双段（时钟/分钟、日期/星期共用，显示第一段）；>=0=双段中的指定段
- (NSString *)lt_fontValueForKey:(NSString *)key segment:(NSInteger)segment {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    NSString *raw = prefs[key];
    if (![raw isKindOfClass:[NSString class]]) raw = @"";
    if (segment == -1) return raw;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    if (segment == -2) {
        // 合并选择器只展示主段（时钟/日期）；双段值由 lt_writeSegmentValue 保证相同
        return parts.count ? [parts[0] stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    }
    if (segment < (NSInteger)parts.count) {
        return [parts[segment] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return @"";
}

// 通用双段字符串写回（字体 / 颜色共用）。
// segment：-1=整键覆盖；-2=合并双段，两段写相同值；>=0=只改指定段、保留其它段
- (void)lt_writeSegmentValue:(NSString *)value forKey:(NSString *)key segment:(NSInteger)segment {
    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    if (segment == -1) {
        prefs[key] = value ?: @"";
    } else if (segment == -2) {
        NSString *v = value ?: @"";
        prefs[key] = [NSString stringWithFormat:@"%@/%@", v, v];
    } else {
        NSString *raw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
        NSMutableArray<NSString *> *parts =
            [[raw componentsSeparatedByString:@"/"] mutableCopy] ?: [NSMutableArray array];
        while ((NSInteger)parts.count <= segment) [parts addObject:@""];
        parts[segment] = value ?: @"";
        prefs[key] = [parts componentsJoinedByString:@"/"];
    }
    [prefs writeToFile:kPrefsPath atomically:YES];
}

// 合并字体迁移：DateFont（日期/星期）旧配置若两段不同，以第一段（日期）为准归一化为双段相同值；
// 已是相同值或缺失则不动（幂等）。
// 173：TimeFont（时钟/分钟）已改为可独立选择，不再做“两段强制相同”归一化，保留用户各自的字体。
- (void)lt_normalizeMergedFonts {
    NSMutableDictionary *prefs =
        [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
    BOOL changed = NO;
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *key in @[@"DateFont"]) {
        NSString *raw = prefs[key];
        if (![raw isKindOfClass:[NSString class]]) continue;
        NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
        NSString *first = parts.count ? [parts[0] stringByTrimmingCharactersInSet:ws] : @"";
        NSString *second = parts.count >= 2 ? [parts[1] stringByTrimmingCharactersInSet:ws] : @"";
        if (![first isEqualToString:second]) {
            prefs[key] = [NSString stringWithFormat:@"%@/%@", first, first];
            changed = YES;
        }
    }
    if (changed) [prefs writeToFile:kPrefsPath atomically:YES];
}

- (void)lt_postChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, NULL, YES);
}

// 给所有“选择字体”按钮的标题追加当前值，便于一眼看到生效字体
- (void)lt_refreshFontButtonTitles {
    for (PSSpecifier *spec in _specifiers) {
        NSString *key = [spec propertyForKey:@"fontKey"];
        if (!key.length) continue;
        NSInteger seg = [[spec propertyForKey:@"fontSegment"] integerValue];
        NSString *cur = [self lt_fontValueForKey:key segment:seg];
        NSString *base = [spec propertyForKey:@"label"] ?: @"选择字体";
        NSRange r = [base rangeOfString:@"（当前："];
        if (r.location != NSNotFound) base = [base substringToIndex:r.location];
        NSString *shown = cur.length ? cur : @"系统默认";
        [spec setProperty:[NSString stringWithFormat:@"%@（当前：%@）", base, shown]
                   forKey:@"label"];
    }
}

#pragma mark - 颜色选择器（系统 UIColorPickerViewController，支持透明度）

// 读取某颜色 key 某一段的原始字符串（“RRGGBB,alpha”）。
// segment：-1=整键；-2=合并双段取第一段（日期/星期共用）；>=0=指定段，缺段回退第一段。
- (NSString *)lt_colorSegmentRawForKey:(NSString *)key segment:(NSInteger)segment {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    NSString *raw = [prefs[key] isKindOfClass:[NSString class]] ? prefs[key] : @"";
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"/"];
    NSString *first = parts.count ? [parts[0] stringByTrimmingCharactersInSet:
                                    [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (segment == -1) return raw;
    if (segment == -2) return first;
    if (segment < (NSInteger)parts.count)
        return [parts[segment] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return first;
}

// 给颜色按钮标题追加当前 “#RRGGBB · 透明度%”（每次 reload 从 plist 原始 label 重建，不重复追加）。
- (void)lt_refreshColorButtonTitles {
    for (PSSpecifier *spec in _specifiers) {
        NSNumber *segNum = [spec propertyForKey:@"colorSegment"];
        if (!segNum) continue;
        NSString *key = [spec propertyForKey:@"key"];
        if (!key.length) continue;
        NSString *raw = [self lt_colorSegmentRawForKey:key segment:segNum.integerValue];
        UIColor *c = LTColorFromSegmentString(raw);
        CGFloat r = 0, g = 0, b = 0, a = 1;
        [c getRed:&r green:&g blue:&b alpha:&a];
        int ri = (int)lround(MAX(0.0, MIN(1.0, r)) * 255.0);
        int gi = (int)lround(MAX(0.0, MIN(1.0, g)) * 255.0);
        int bi = (int)lround(MAX(0.0, MIN(1.0, b)) * 255.0);
        int ai = (int)lround(MAX(0.0, MIN(1.0, a)) * 100.0);
        NSString *suffix = [NSString stringWithFormat:@"（#%02X%02X%02X · %d%%）", ri, gi, bi, ai];
        NSString *base = [spec propertyForKey:@"label"] ?: @"颜色";
        NSRange old = [base rangeOfString:@"（#"];
        if (old.location != NSNotFound) base = [base substringToIndex:old.location];
        [spec setProperty:[base stringByAppendingString:suffix] forKey:@"label"];
    }
}

// 点击颜色行：弹出系统颜色选择器（色轮 / RGB / 吸管 / 透明度），点完成后写回对应段。
- (void)lt_pickColor:(id)sender {
    PSSpecifier *spec = [self lt_specifierFromSender:sender];
    NSString *key = [spec propertyForKey:@"key"];
    if (!key.length) return;
    NSInteger segment = [[spec propertyForKey:@"colorSegment"] integerValue];
    NSString *raw = [self lt_colorSegmentRawForKey:key segment:segment];

    UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
    picker.delegate = self;
    picker.supportsAlpha = YES;
    picker.selectedColor = LTColorFromSegmentString(raw);
    picker.modalPresentationStyle = UIModalPresentationPageSheet;
    self.lt_colorPicker = picker;
    self.lt_colorKey = key;
    self.lt_colorSegment = segment;

    UIPopoverPresentationController *pop = picker.popoverPresentationController;
    if (pop) {
        UIView *anchor = nil;
        if ([sender isKindOfClass:[UIView class]]) anchor = (UIView *)sender;
        if (!anchor) {
            NSIndexPath *ip = [self indexPathForSpecifier:spec];
            if (ip) anchor = [self.table cellForRowAtIndexPath:ip];
        }
        pop.sourceView = anchor ?: self.view;
        pop.sourceRect = anchor ? anchor.bounds : CGRectMake(0, 0, 1, 1);
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController {
    NSString *hexAlpha = LTHexAlphaStringFromColor(viewController.selectedColor);
    NSString *key = self.lt_colorKey;
    NSInteger segment = self.lt_colorSegment;
    if (key.length) {
        [self lt_writeSegmentValue:hexAlpha forKey:key segment:segment];
        [self lt_postChanged];
        [self reloadSpecifiers];
    }
    self.lt_colorPicker = nil;
    self.lt_colorKey = nil;
}

// 从 action sender（PSSpecifier 或 PSButtonCell）解析出 specifier
- (PSSpecifier *)lt_specifierFromSender:(id)sender {
    if ([sender isKindOfClass:[PSSpecifier class]]) return sender;
    if ([sender isKindOfClass:[UIView class]]) {
        UIView *cell = (UIView *)sender;
        while (cell && ![cell isKindOfClass:[UITableViewCell class]]) cell = cell.superview;
        if (cell) {
            NSIndexPath *ip = [self.table indexPathForCell:(UITableViewCell *)cell];
            if (ip) return [self specifierAtIndexPath:ip];
        }
    }
    return nil;
}

#pragma mark - 选择字体（actionSheet 枚举字体目录）

- (void)lt_pickFont:(id)sender {
    PSSpecifier *spec = [self lt_specifierFromSender:sender];
    NSString *key = [spec propertyForKey:@"fontKey"];
    if (!key.length) return;
    NSInteger seg = [[spec propertyForKey:@"fontSegment"] integerValue];

    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    UIAlertController *ac =
        [UIAlertController alertControllerWithTitle:@"选择字体"
                                            message:[NSString stringWithFormat:@"字体库共 %lu 个字体",
                                                     (unsigned long)fonts.count]
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    [ac addAction:[UIAlertAction actionWithTitle:@"系统默认字体"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        [self lt_writeSegmentValue:@"" forKey:key segment:seg];
        [self lt_postChanged];
        [self reloadSpecifiers];
    }]];

    for (NSString *name in fonts) {
        NSString *title = [name stringByDeletingPathExtension];
        [ac addAction:[UIAlertAction actionWithTitle:title
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
            [self lt_writeSegmentValue:name forKey:key segment:seg];
            [self lt_postChanged];
            [self reloadSpecifiers];
        }]];
    }

    if (fonts.count == 0) {
        [ac addAction:[UIAlertAction actionWithTitle:@"（字体库为空，请先导入）"
                                              style:UIAlertActionStyleDestructive
                                            handler:nil]];
    }

    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];

    UIPopoverPresentationController *pop = ac.popoverPresentationController;
    if (pop) {
        UIView *anchor = nil;
        if ([sender isKindOfClass:[UIView class]]) anchor = (UIView *)sender;
        if (!anchor && spec) {
            NSIndexPath *ip = [self indexPathForSpecifier:spec];
            if (ip) anchor = [self.table cellForRowAtIndexPath:ip];
        }
        pop.sourceView = anchor ?: self.view;
        pop.sourceRect = anchor ? anchor.bounds : CGRectMake(0, 0, 1, 1);
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 导入字体（文件 App）

- (void)lt_importFont:(id)sender {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFontsDir]) {
        [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
    }

    // public.font 覆盖 ttf/otf/ttc；同时允许 public.item 兜底（部分文件 App 对字体标注为通用项），
    // 拷贝时再按扩展名严格校验。
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *fontType = [UTType typeWithIdentifier:@"public.font"];
    if (fontType) [types addObject:fontType];
    UTType *itemType = [UTType typeWithIdentifier:@"public.item"];
    if (itemType) [types addObject:itemType];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject;
    if (!src) return;

    [src startAccessingSecurityScopedResource];
    NSString *name = src.lastPathComponent ?: @"";
    NSString *lower = name.lowercaseString;
    BOOL isFont = [lower hasSuffix:@".ttf"] || [lower hasSuffix:@".otf"] || [lower hasSuffix:@".ttc"];

    if (!isFont) {
        [src stopAccessingSecurityScopedResource];
        [self lt_showAlertWithTitle:@"不是字体文件"
                            message:@"请选择 .ttf / .otf / .ttc 字体文件。"];
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = [kFontsDir stringByAppendingPathComponent:name];
    NSError *err = nil;
    if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
    [fm copyItemAtURL:src toURL:[NSURL fileURLWithPath:dst] error:&err];
    [src stopAccessingSecurityScopedResource];

    if (err) {
        [self lt_showAlertWithTitle:@"导入失败" message:err.localizedDescription ?: @"未知错误"];
        return;
    }
    chmod(dst.fileSystemRepresentation, 0666);

    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    [self reloadSpecifiers];
    [self lt_showAlertWithTitle:@"导入成功"
                        message:[NSString stringWithFormat:@"已导入 %@\n字体库现有 %lu 个字体，可点“选择字体”生效。",
                                 name, (unsigned long)fonts.count]];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    // 用户取消，无需处理
}

- (void)lt_refreshFonts:(id)sender {
    NSArray<NSString *> *fonts = [self lt_listFontFiles];
    [self reloadSpecifiers];
    [self lt_showAlertWithTitle:@"字体列表已刷新"
                        message:[NSString stringWithFormat:@"字体库共 %lu 个字体。", (unsigned long)fonts.count]];
}

- (void)lt_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    });
}

@end
