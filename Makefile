DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

include LockTime_Build.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LockTime LockTimePB
LockTime_FILES = $(wildcard Hooks/*.xm Sources/*.m)
LockTime_CFLAGS = -fobjc-arc -I./Headers -I./Sources \
                  -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                  -Wno-unused-parameter -Wno-unused-value
LockTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore
# NathanLR + ElleKit 进程内只有 libellekit，没有独立 CydiaSubstrate.framework，
# 也不保证导出 MSHookMessageEx。改用 Logos internal generator：
#   - 50 个 %hook 全部由 Logos 生成的 register_hook() 走 method_setImplementation
#     纯 runtime 替换（沿继承链处理父类方法），不生成 MSHookMessageEx；
#   - 不注入 .linker_option "-framework","CydiaSubstrate"，不链接 substrate；
#   - -undefined dynamic_lookup 让其余未定义符号在运行时由注入环境解析。
LockTime_LOGOS_DEFAULT_GENERATOR = internal
LockTime_LDFLAGS = -undefined dynamic_lookup

# 191：PosterBoard 专用 dylib（原生锁屏编辑器与底部“字体与颜色”面板在 com.apple.PosterBoard 进程）。
# 源码单独放 PosterBoard/ 目录，绝不被 LockTime_FILES 的 wildcard 编进 SpringBoard dylib。
# 纯 Objective-C + class_addMethod / method_setImplementation，零 Substrate / libellekit 依赖。
LockTimePB_FILES = PosterBoard/LockTimePB.m Sources/LTNativeStretch.m
LockTimePB_CFLAGS = -fobjc-arc -I./Sources \
                    -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                    -Wno-unused-parameter -Wno-unused-value
LockTimePB_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore
LockTimePB_LOGOS_DEFAULT_GENERATOR = internal
LockTimePB_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LockTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
