# File: Makefile
TARGET = iphone:clang:latest:14.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = FFExternal

FFExternal_FILES = main.mm hack.cpp aimbot.cpp esp.cpp Memory.cpp probe.cpp
FFExternal_FRAMEWORKS = UIKit Foundation QuartzCore
FFExternal_PRIVATE_FRAMEWORKS =

FFExternal_CFLAGS     = -fno-common -O2 -fvisibility=hidden
FFExternal_CCFLAGS    = -std=c++17 -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFExternal_OBJCFLAGS  = -fobjc-arc -O2 -fvisibility=hidden
FFExternal_OBJCCFLAGS = -std=c++17 -fobjc-arc -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFExternal_LDFLAGS    = -Wl,-dead_strip

include $(THEOS_MAKE_PATH)/application.mk
