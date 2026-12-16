//
//  LockTimeTheme.h
//  锁屏时间 设置面板主题：动态冰蓝强调色、淡色底、应用图标与 SF Symbol 工具
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板强调色（亮色冰蓝 / 深色提亮冰蓝，自动适配深浅色）
UIColor *LTThemeColor(void);

/// 强调色的淡背景（版本胶囊等）
UIColor *LTThemeTintBackground(void);

/// 面板头部 / 入口使用的应用图标（优先 @4x，回退 @3x/@2x）
UIImage *_Nullable LTAppIcon(void);

/// 指定字号的 SF Symbol 模板图（不存在时返回 nil，调用方判空）
UIImage *_Nullable LTSymbolImage(NSString *name, CGFloat pointSize);

NS_ASSUME_NONNULL_END
