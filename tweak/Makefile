# Makefile
ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FFOverlay
FFOverlay_FILES = Tweak.mm GameReader.cpp
FFOverlay_CFLAGS = -fobjc-arc -std=c++17
FFOverlay_CCFLAGS = -std=c++17
FFOverlay_LDFLAGS = -lc++

include $(THEOS_MAKE_PATH)/tweak.mk