# FFExternal — Theos Makefile (V15.3.3)
# Target: iPhone 7 Plus / iOS 15.8.7, arm64

TARGET = iphone:clang:latest:15.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = FFExternal

FFExternal_FILES = main.mm hack.cpp aimbot.cpp esp.cpp Memory.cpp probe.cpp
FFExternal_FRAMEWORKS = UIKit Foundation
FFExternal_PRIVATE_FRAMEWORKS =

# per-language flags — cada slot no seu lugar (Theos separa C/C++/ObjC/ObjC++)
FFExternal_CFLAGS     = -fno-common -O2 -fvisibility=hidden
FFExternal_CCFLAGS    = -std=c++17 -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFExternal_OBJCFLAGS  = -fobjc-arc -O2 -fvisibility=hidden
FFExternal_OBJCCFLAGS = -std=c++17 -fobjc-arc -fno-exceptions -fno-rtti -O2 -fvisibility=hidden
FFExternal_LDFLAGS    = -Wl,-dead_strip

# gera .tipa (sem isso, make package sai .deb e o find *.tipa do CI acha zero)
PACKAGE_FORMAT = ipa

include $(THEOS_MAKE_PATH)/application.mk
