THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:13.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FaceUnlock
FaceUnlock_FILES = Tweak.x
FaceUnlock_FRAMEWORKS = UIKit AVFoundation Vision CoreImage Security
FaceUnlock_CFLAGS = -fobjc-arc
FaceUnlock_CODESIGN_FLAGS = -Sentitlements.plist

SUBPROJECTS += faceunlockprefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
