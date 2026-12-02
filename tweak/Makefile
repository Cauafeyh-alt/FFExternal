TARGET := iphone:clang:latest:15.0
ARCHS := arm64
INSTALL_TARGET_PROCESSES := FreeFire
include $(THEOS)/makefiles/common.mk

TWEAK_NAME := FFOverlay

# Localiza os fontes em tweak/ ou na raiz, o que existir primeiro.
FFOverlay_FILES := $(firstword $(wildcard Tweak.mm) tweak/Tweak.mm) \
                   $(firstword $(wildcard GameReader.cpp) tweak/GameReader.cpp)
FFOverlay_CFLAGS := -fobjc-arc -I. -I../
FFOverlay_FRAMEWORKS := Foundation UIKit QuartzCore
FFOverlay_LDFLAGS := -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk