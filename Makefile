# Makefile — build local do FFExternal + dylibs (clang, sem Theos)
SDK      := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC       := xcrun -sdk iphoneos clang
CXX      := xcrun -sdk iphoneos clang++
ARCH     := -arch arm64
MIN      := -miphoneos-version-min=15.0
CFLAGS   := $(ARCH) -isysroot $(SDK) $(MIN) -Werror=return-type -Wall -Wextra -Wno-unused-parameter
CXXFLAGS := $(CFLAGS) -std=c++17 -fobjc-arc -fmodules -O2 -I. -I./tweak
LDFLAGS  := -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics

APP_DIR  := build/FFExternal.app
APP_BIN  := $(APP_DIR)/FFExternal
DYLIB    := build/FFOverlay.dylib
PROBE    := build/FFOverlay_probe.dylib

# Fonte pode estar em tweak/ ou na raiz — localiza automaticamente.
TWEAK_SRC  := $(firstword $(wildcard tweak/Tweak.mm) Tweak.mm)
READER_SRC := $(firstword $(wildcard tweak/GameReader.cpp) GameReader.cpp)
HEADERS    := $(firstword $(wildcard tweak/GameReader.hpp) GameReader.hpp) \
              $(firstword $(wildcard tweak/offset.hpp) offset.hpp) \
              $(firstword $(wildcard tweak/mach_vm_shim.h) mach_vm_shim.h)

.PHONY: all clean app dylibs package verify

all: verify app dylibs package

verify:
	@if [ ! -f "$(TWEAK_SRC)" ]; then echo "ERRO: Tweak.mm não achado"; exit 1; fi
	@if [ ! -f "$(READER_SRC)" ]; then echo "ERRO: GameReader.cpp não achado"; exit 1; fi
	@command -v ldid >/dev/null || (echo "ERRO: ldid não no PATH (brew install ldid)"; exit 1)
	@echo "verify: fontes OK, ldid OK"

app: $(APP_BIN)

build/injector_stub.o: injector_stub.S
	@mkdir -p build
	$(CC) $(CFLAGS) -c $< -o $@

build/main.o: main.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -c $< -o $@

build/injector.o: injector.mm injector.hpp
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(APP_BIN): build/main.o build/injector.o build/injector_stub.o Info.plist Entitlements.plist
	@mkdir -p $(APP_DIR)
	$(CXX) $(CXXFLAGS) build/main.o build/injector.o build/injector_stub.o $(LDFLAGS) -o $(APP_BIN)
	cp Info.plist $(APP_DIR)/Info.plist
	cp Entitlements.plist $(APP_DIR)/Entitlements.plist
	ldid -SEntitlements.plist $(APP_BIN)
	@nm $(APP_BIN) > build/symbols_app.txt
	@grep -q "_oll_pthread_bootstrap" build/symbols_app.txt || (echo "ERRO: stub não linkou"; exit 1)
	@echo "OK: $(APP_BIN) linkado e assinado"

dylibs: $(DYLIB) $(PROBE)

$(DYLIB): $(TWEAK_SRC) $(READER_SRC) $(HEADERS)
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib -install_name @rpath/FFOverlay.dylib \
	  $(TWEAK_SRC) $(READER_SRC) $(LDFLAGS) -o $(DYLIB)
	ldid -SEntitlements.plist $(DYLIB)
	@echo "OK: $(DYLIB) built"

$(PROBE): tweak/FFProbe.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib -install_name @rpath/FFOverlay_probe.dylib \
	  tweak/FFProbe.mm -framework Foundation -o $(PROBE)
	ldid -SEntitlements.plist $(PROBE)
	@echo "OK: $(PROBE) built"

package: $(APP_BIN) $(DYLIB) $(PROBE)
	cp $(DYLIB) $(APP_DIR)/FFOverlay.dylib
	cp $(PROBE) $(APP_DIR)/FFOverlay_probe.dylib
	cd build && rm -rf Payload && mkdir -p Payload && \
	  cp -R FFExternal.app Payload/ && \
	  rm -f FFExternal.tipa && \
	  zip -r FFExternal.tipa Payload
	@shasum -a 256 build/FFExternal.tipa

clean:
	rm -rf build