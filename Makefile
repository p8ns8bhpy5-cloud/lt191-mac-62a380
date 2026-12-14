DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

include LockTime_Build.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LockTime
LockTime_FILES = $(wildcard Hooks/*.xm Sources/*.m)
LockTime_CFLAGS = -fobjc-arc -I./Headers -I./Sources
LockTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore
LockTime_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LockTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
