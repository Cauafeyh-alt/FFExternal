# Makefile — FFExternal
# Sem sed, sem reescrita de fonte. Standalone, clang direto.

SDK      := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC       := xcrun -sdk iphoneos clang
CXX      := xcrun -sdk iphoneos clang++
LDID     := ldid

ARCH     := -arch arm64
MIN      := -miphoneos-version-min=15.0
COMMON   := $(ARCH) -isysroot $(SDK) $(MIN) -Wall -Wextra -Wno-unused-parameter
CFLAGS   := $(COMMON) -O2 -I. -I./tweak
CXXFLAGS := $(COMMON) -std=c++17 -fobjc-arc -fmodules -O2 -I. -I./tweak

APP_DIR   := build/FFExternal.app
APP_BIN   := $(APP_DIR)/FFExternal
DYLIB     := build/FFOverlay.dylib
PROBE     := build/FFOverlay_probe.dylib
TIPA      := build/FFExternal.tipa

APP_FRAMEWORKS  := -framework UIKit -framework Foundation
TWEAK_FRAMEWORKS:= -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics

.PHONY: all clean verify app dylibs package

all: verify app dylibs package

verify:
	@test -f main.mm                  || (echo "ERRO: main.mm ausente"; exit 1)
	@test -f injector.mm              || (echo "ERRO: injector.mm ausente"; exit 1)
	@test -f injector.hpp             || (echo "ERRO: injector.hpp ausente"; exit 1)
	@test -f injector_stub.S          || (echo "ERRO: injector_stub.S ausente"; exit 1)
	@test -f tweak/Tweak.mm           || (echo "ERRO: tweak/Tweak.mm ausente"; exit 1)
	@test -f tweak/GameReader.cpp     || (echo "ERRO: tweak/GameReader.cpp ausente"; exit 1)
	@test -f tweak/GameReader.hpp     || (echo "ERRO: tweak/GameReader.hpp ausente"; exit 1)
	@test -f tweak/offset.hpp         || (echo "ERRO: tweak/offset.hpp ausente"; exit 1)
	@test -f tweak/mach_vm_shim.h     || (echo "ERRO: tweak/mach_vm_shim.h ausente"; exit 1)
	@test -f tweak/FFProbe.mm         || (echo "ERRO: tweak/FFProbe.mm ausente"; exit 1)
	@test -f Info.plist               || (echo "ERRO: Info.plist ausente"; exit 1)
	@test -f Entitlements.plist       || (echo "ERRO: Entitlements.plist ausente"; exit 1)
	@command -v $(LDID) >/dev/null    || (echo "ERRO: ldid fora do PATH (brew install ldid)"; exit 1)
	@echo "verify: fontes OK, ldid OK"

# ---------- app ----------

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
	$(CXX) $(CXXFLAGS) build/main.o build/injector.o build/injector_stub.o \
	    $(ARCH) -isysroot $(SDK) $(MIN) $(APP_FRAMEWORKS) -o $(APP_BIN)
	cp Info.plist $(APP_DIR)/Info.plist
	cp Entitlements.plist $(APP_DIR)/Entitlements.plist
	$(LDID) -SEntitlements.plist $(APP_BIN)
	@nm $(APP_BIN) > build/symbols_app.txt
	@grep -q "_oll_pthread_bootstrap" build/symbols_app.txt || (echo "ERRO: stub não linkou"; exit 1)
	@grep -q "_oll_inject"            build/symbols_app.txt || (echo "ERRO: oll_inject não linkou"; exit 1)
	@echo "OK: $(APP_BIN)"

app: $(APP_BIN)

# ---------- dylibs ----------

$(DYLIB): tweak/Tweak.mm tweak/GameReader.cpp tweak/GameReader.hpp tweak/offset.hpp tweak/mach_vm_shim.h
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib \
	    -install_name @rpath/FFOverlay.dylib \
	    tweak/Tweak.mm tweak/GameReader.cpp \
	    $(ARCH) -isysroot $(SDK) $(MIN) \
	    $(TWEAK_FRAMEWORKS) -o $(DYLIB)
	$(LDID) -SEntitlements.plist $(DYLIB)
	@echo "OK: $(DYLIB)"

$(PROBE): tweak/FFProbe.mm
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -dynamiclib \
	    -install_name @rpath/FFOverlay_probe.dylib \
	    tweak/FFProbe.mm \
	    $(ARCH) -isysroot $(SDK) $(MIN) \
	    -framework Foundation -o $(PROBE)
	$(LDID) -SEntitlements.plist $(PROBE)
	@echo "OK: $(PROBE)"

dylibs: $(DYLIB) $(PROBE)

# ---------- package ----------

package: $(APP_BIN) $(DYLIB) $(PROBE)
	cp $(DYLIB) $(APP_DIR)/FFOverlay.dylib
	cp $(PROBE) $(APP_DIR)/FFOverlay_probe.dylib
	cd build && rm -rf Payload && mkdir -p Payload && \
	    cp -R FFExternal.app Payload/ && \
	    rm -f FFExternal.tipa && \
	    zip -qry FFExternal.tipa Payload
	@shasum -a 256 $(TIPA) | tee build/tipa.sha256
	@echo "pacote: $(TIPA)"

clean:
	rm -rf build