# File: tweak/Makefile
TARGET = iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FFOverlay
FFOverlay_FILES = Tweak.xm GameReader.cpp
FFOverlay_FRAMEWORKS = UIKit Foundation QuartzCore
FFOverlay_CFLAGS     = -fno-common -O2 -fvisibility=hidden
FFOverlay_CCFLAGS    = -std=c++17 -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFOverlay_OBJCFLAGS  = -fobjc-arc -O2 -fvisibility=hidden
FFOverlay_OBJCCFLAGS = -std=c++17 -fobjc-arc -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFOverlay_LDFLAGS    = -Wl,-dead_strip
FFOverlay_ENTITLEMENTS = Entitlements.plist

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"