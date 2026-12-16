//
//  LockTimeTheme.m
//

#import "LockTimeTheme.h"

// 仅用于定位面板 bundle 的空类（与 RootListController 同 bundle）。
@interface LockTimeTheme : NSObject
@end
@implementation LockTimeTheme
@end

UIColor *LTThemeColor(void) {
    static UIColor *color;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 亮色：清爽冰蓝 #169CE0；深色：提亮冰蓝 #5DB8F2
        UIColor *light = [UIColor colorWithRed:0.086 green:0.612 blue:0.878 alpha:1.0];
        UIColor *dark  = [UIColor colorWithRed:0.365 green:0.722 blue:0.949 alpha:1.0];
        color = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *trait) {
            return trait.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
        }];
    });
    return color;
}

UIColor *LTThemeTintBackground(void) {
    static UIColor *bg;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        bg = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *trait) {
            CGFloat alpha = trait.userInterfaceStyle == UIUserInterfaceStyleDark ? 0.22 : 0.12;
            return [LTThemeColor() colorWithAlphaComponent:alpha];
        }];
    });
    return bg;
}

UIImage *LTAppIcon(void) {
    static UIImage *icon;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *bundle = [NSBundle bundleForClass:[LockTimeTheme class]];
        NSString *path = [bundle pathForResource:@"icon@4x" ofType:@"png"];
        if (!path) path = [bundle pathForResource:@"icon@3x" ofType:@"png"];
        if (!path) path = [bundle pathForResource:@"icon@2x" ofType:@"png"];
        if (!path) path = [bundle pathForResource:@"icon" ofType:@"png"];
        icon = path ? [UIImage imageWithContentsOfFile:path] : nil;
    });
    return icon;
}

UIImage *LTSymbolImage(NSString *name, CGFloat pointSize) {
    if (name.length == 0) return nil;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:UIImageSymbolWeightMedium];
    return [UIImage systemImageNamed:name withConfiguration:cfg];
}
