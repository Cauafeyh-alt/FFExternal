TARGET := iphone:clang:latest:15.0
ARCHS := arm64
INSTALL_TARGET_PROCESSES := FreeFire
include $(THEOS)/makefiles/common.mk

TWEAK_NAME := FFOverlay

FFOverlay_FILES := Tweak.mm GameReader.cpp
FFOverlay_CFLAGS := -fobjc-arc -I. -I../
FFOverlay_FRAMEWORKS := Foundation UIKit QuartzCore
FFOverlay_LDFLAGS := -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk