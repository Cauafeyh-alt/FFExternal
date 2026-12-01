# Makefile — build local do FFExternal + dylibs (clang, sem Theos)
SDK      := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC       := xcrun -sdk iphoneos clang
CXX      := xcrun -sdk iphoneos clang++
ARCH     := -arch arm64
MIN      := -miphoneos-version-min=15.0
CFLAGS   := $(ARCH) -isysroot $(SDK) $(MIN)
CXXFLAGS := $(CFLAGS) -std=c++17 -fobjc-arc -fmodules -O2 -I. -I./tweak
LDFLAGS  := -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics

APP_DIR  := build/FFExternal.app
APP_BIN  := $(APP_DIR)/FFExternal
DYLIB    := build/FFOverlay.dylib
PROBE    := build/FFOverlay_probe.dylib

.PHONY: all clean app dylibs package

all: app dylibs package

app: $(APP_BIN)

build/injector_stub.o: injector_stub.S
	@mkdir -p build
	$(CC) $(CFLAGS) -c $< -o $@

build/main.o: main.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -c $< -o $@

build/injector.o: injector.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(APP_BIN): build/main.o build/injector.o build/injector_stub.o Info.plist Entitlements.plist
	@mkdir -p $(APP_DIR)
	$(CXX) $(CXXFLAGS) build/main.o build/injector.o build/injector_stub.o $(LDFLAGS) -o $(APP_BIN)
	cp Info.plist $(APP_DIR)/Info.plist
	ldid -SEntitlements.plist $(APP_BIN)
	@nm $(APP_BIN) | grep -qi pthread_bootstrap || (echo "ERRO: stub não linkou"; exit 1)

dylibs: $(DYLIB) $(PROBE)

$(DYLIB): tweak/Tweak.mm tweak/GameReader.cpp
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib -install_name @executable_path/FFOverlay.dylib \
	  tweak/Tweak.mm tweak/GameReader.cpp $(LDFLAGS) -o $(DYLIB)
	ldid -SEntitlements.plist $(DYLIB)

$(PROBE): tweak/FFProbe.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib -install_name @executable_path/FFOverlay_probe.dylib \
	  tweak/FFProbe.mm -framework Foundation -o $(PROBE)
	ldid -SEntitlements.plist $(PROBE)

package: $(APP_BIN) $(DYLIB) $(PROBE)
	cp $(DYLIB) $(APP_DIR)/FFOverlay.dylib
	cp $(PROBE) $(APP_DIR)/FFOverlay_probe.dylib
	cd build && rm -rf Payload && mkdir -p Payload && \
	  cp -R FFExternal.app Payload/ && \
	  zip -r FFExternal.tipa Payload
	@shasum -a 256 build/FFExternal.tipa

clean:
	rm -rf build