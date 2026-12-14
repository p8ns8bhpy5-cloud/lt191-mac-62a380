include ../LockTime_Build.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = LockTimePrefs
LockTimePrefs_FILES = $(wildcard *.m)
LockTimePrefs_CFLAGS = -fobjc-arc -I.
LockTimePrefs_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
LockTimePrefs_PRIVATE_FRAMEWORKS = Preferences
LockTimePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
