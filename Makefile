# Prince of Persia 2 port — build with `make` (macOS: Xcode CLT and SDL2 from Homebrew;
# Linux: a C compiler, SDL2 and zlib development files; see packaging/recalbox for Recalbox)
CC      ?= clang
CFLAGS  ?= -O2 -g
# UNIVERSAL=1 (macOS): one binary for Apple Silicon and Intel, built against the official
# universal SDL2.framework (fetched into build/deps by `make sdl2-framework`, checksum pinned)
ifeq ($(UNIVERSAL),1)
SDL2_VER := 2.32.10
SDL2_SHA := 4a7ac31640d70214e848f994be8a12849c0f97918a7e6c2e27a40036166d1a7f
SDL2_FW  := $(CURDIR)/build/deps/SDL2.framework
ARCH     := -arch arm64 -arch x86_64 -mmacosx-version-min=12.0
SDL_CF   := -F$(dir $(SDL2_FW)) -I$(SDL2_FW)/Headers
SDL_LD   := -F$(dir $(SDL2_FW)) -framework SDL2 -Wl,-rpath,@executable_path/../Frameworks
CFLAGS   += $(ARCH)
LDFLAGS  += $(ARCH)
SDL_DEP  := $(SDL2_FW)
else
SDL_CF  := $(shell sdl2-config --cflags)
SDL_LD  := $(shell sdl2-config --libs)
SDL_DEP :=
endif
CFLAGS  += -std=c11 -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare -Isrc -Ithird_party/musashi $(SDL_CF)
ifeq ($(shell uname -s),Darwin)
LDFLAGS += $(SDL_LD) -lz -framework CoreText -framework CoreGraphics -framework CoreFoundation -framework Cocoa
OBJC_SRC := $(wildcard src/platform/*.m)
else
# plain char is signed on macOS, where the port was verified: keep it so on ARM Linux
CFLAGS  += -D_DEFAULT_SOURCE -D_GNU_SOURCE -fsigned-char
LDFLAGS += $(SDL_LD) -lz -lm -lpthread
OBJC_SRC :=
endif
BUILD   := build

MUSASHI := third_party/musashi
MUSASHI_SRC := $(MUSASHI)/m68kcpu.c $(MUSASHI)/m68kdasm.c $(BUILD)/m68kops.c $(MUSASHI)/softfloat/softfloat.c
GAME_SRC := $(wildcard src/game/*.c src/game/*/*.c)
SRC := $(wildcard src/*.c src/mac/*.c src/cpu/*.c src/fs/*.c src/platform/*.c) $(filter-out src/game/gen/%,$(GAME_SRC)) src/game/gen/glue.c
TRAPS_JSON ?= $(CURDIR)/../work/traps.json
# CORE=mini: release build without the 68k emulator (src/cpu/minicore.c runs only the
# dispatch instructions left once every function is ported); default: the Musashi emulator.
ifeq ($(CORE),mini)
CFLAGS += -DPOP2_MINICORE -I$(MUSASHI)
# (src/cpu/minicore.c is part of src/cpu/*.c)
CORE_OBJ :=
CORE_DEP :=
else
SRC := $(filter-out src/cpu/minicore.c,$(SRC))
CORE_OBJ := $(BUILD)/m68kcpu.o $(BUILD)/m68kdasm.o $(BUILD)/m68kops.o $(BUILD)/softfloat.o
CORE_DEP := $(BUILD)/m68kops.c
endif
OBJ := $(patsubst %.c,$(BUILD)/%.o,$(SRC)) $(patsubst %.m,$(BUILD)/%.o,$(OBJC_SRC)) $(CORE_OBJ)

all: $(BUILD)/pop2

# Regenerate glue whenever ported sources or the function index change.
src/game/gen/glue.c src/game/gen/proto.h: tools/gen_port.py tools/fn_index.json $(wildcard tools/sig_overrides/*.json) $(wildcard tools/coderes/*.json) $(filter-out src/game/gen/%,$(GAME_SRC))
	python3 tools/gen_port.py $(TRAPS_JSON)

$(BUILD)/m68kmake: $(MUSASHI)/m68kmake.c
	@mkdir -p $(BUILD)
	$(CC) -O1 -w -o $@ $<

$(BUILD)/m68kops.c: $(BUILD)/m68kmake $(MUSASHI)/m68k_in.c
	cd $(BUILD) && ./m68kmake . $(CURDIR)/$(MUSASHI)/m68k_in.c

MCFLAGS := -O2 -g -w $(ARCH) -I$(MUSASHI) -I$(BUILD) -DM68K_EMULATE_PMMU=M68K_OPT_OFF
ifeq ($(HOOK),1)
MCFLAGS += -DM68K_INSTRUCTION_HOOK=M68K_OPT_SPECIFY_HANDLER "-DM68K_INSTRUCTION_CALLBACK(pc)=cpu_instr_hook(pc)"
CFLAGS += -DPOP2_PC_HISTORY=1
endif
$(BUILD)/m68kcpu.o: $(MUSASHI)/m68kcpu.c $(BUILD)/m68kops.c $(MUSASHI)/m68kcpu.h
	$(CC) $(MCFLAGS) -c $< -o $@
$(BUILD)/m68kdasm.o: $(MUSASHI)/m68kdasm.c
	$(CC) $(MCFLAGS) -c $< -o $@
$(BUILD)/m68kops.o: $(BUILD)/m68kops.c
	$(CC) $(MCFLAGS) -c $< -o $@
$(BUILD)/softfloat.o: $(MUSASHI)/softfloat/softfloat.c
	$(CC) $(MCFLAGS) -c $< -o $@

$(BUILD)/%.o: %.c $(wildcard src/*/*.h src/*.h) src/game/gen/proto.h | $(SDL_DEP)
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/%.o: %.m
	@mkdir -p $(dir $@)
	$(CC) -O2 -g $(ARCH) -fobjc-arc -Wall -Isrc -c $< -o $@

# The game sources are compiled from a rewritten copy (tools/mkcheck.py): every call to a
# ported function goes through its nat_ wrapper, which pushes the arguments on the emulated
# stack and enters the function through its glue, exactly as an original 68k caller would.
PORTED_SRC := $(filter-out src/game/gen/%,$(wildcard src/game/*.c))
NAT_GAME   := $(patsubst src/game/%.c,$(BUILD)/nat/%.o,$(PORTED_SRC))
NAT_OBJ    := $(filter-out $(patsubst %.c,$(BUILD)/%.o,$(PORTED_SRC)),$(OBJ)) $(NAT_GAME) $(BUILD)/src/game/gen/chk.o
$(BUILD)/nat/.stamp: tools/mkcheck.py $(PORTED_SRC) src/game/gen/glue.c
	@mkdir -p $(BUILD)/nat
	python3 tools/mkcheck.py $(BUILD)/nat nat_
	@touch $@
$(BUILD)/nat/%.c: $(BUILD)/nat/.stamp ;
$(BUILD)/nat/%.o: $(BUILD)/nat/%.c $(wildcard src/*/*.h src/*.h) src/game/gen/proto.h src/game/gen/proto_chk.h | $(SDL_DEP)
	$(CC) $(CFLAGS) -DPORT_CHECK_BUILD -Isrc/game -c $< -o $@

$(BUILD)/pop2: $(CORE_DEP) $(NAT_OBJ)
	$(CC) $(NAT_OBJ) $(LDFLAGS) -o $@

# ---- check build: calls between ported functions go through their 68k entry (see tools/mkcheck.py)
CHK_GAME   := $(patsubst src/game/%.c,$(BUILD)/chk/%.o,$(PORTED_SRC))
CHK_OBJ    := $(filter-out $(patsubst %.c,$(BUILD)/%.o,$(PORTED_SRC)),$(OBJ)) $(CHK_GAME) $(BUILD)/src/game/gen/chk.o
src/game/gen/chk.c src/game/gen/proto_chk.h: src/game/gen/glue.c
$(BUILD)/chk/.stamp: tools/mkcheck.py $(PORTED_SRC) src/game/gen/glue.c
	@mkdir -p $(BUILD)/chk
	python3 tools/mkcheck.py $(BUILD)/chk
	@touch $@
$(BUILD)/chk/%.c: $(BUILD)/chk/.stamp ;
$(BUILD)/chk/%.o: $(BUILD)/chk/%.c $(wildcard src/*/*.h src/*.h) src/game/gen/proto.h src/game/gen/proto_chk.h
	$(CC) $(CFLAGS) -DPORT_CHECK_BUILD -Isrc/game -c $< -o $@
$(BUILD)/pop2check: $(CORE_DEP) $(CHK_OBJ)
	$(CC) $(CHK_OBJ) $(LDFLAGS) -o $@
check: $(BUILD)/pop2check

# ---- macOS app bundle (no game data inside: it asks for the user's own disk image)
#   make app BUILD=build/release CORE=mini   (release build: no 68k emulator, no debug hook)
#   make app BUILD=build/universal CORE=mini UNIVERSAL=1   (Apple Silicon + Intel, macOS 12+)
#   make dist BUILD=build/release CORE=mini SIGN_ID="Developer ID Application: ..." NOTARY_PROFILE=notary
#     signs with the hardened runtime, notarizes (xcrun notarytool, credentials stored with
#     `xcrun notarytool store-credentials`), staples, and zips $(BUILD)/PoP2-Port-macOS.zip.
#     Without SIGN_ID the app is signed ad hoc and not notarized.
APP := $(BUILD)/PoP2 Port.app
SIGN_ID ?= -
NOTARY_PROFILE ?= notary
ZIP := $(BUILD)/PoP2-Port-macOS.zip
ifeq ($(SIGN_ID),-)
SIGN_FLAGS := --force -s -
else
SIGN_FLAGS := --force --options runtime --timestamp -s "$(SIGN_ID)"
endif
SDL3_LIBDIR ?= $(shell (command -v pkg-config >/dev/null && pkg-config --variable=libdir sdl3) 2>/dev/null || echo /opt/homebrew/opt/sdl3/lib)
app: $(BUILD)/pop2 packaging/Info.plist
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Frameworks" "$(APP)/Contents/Resources"
	cp $(BUILD)/pop2 "$(APP)/Contents/MacOS/pop2"
	strip -S "$(APP)/Contents/MacOS/pop2"   # debug map: object paths of the build machine
	cp packaging/Info.plist "$(APP)/Contents/Info.plist"
ifeq ($(UNIVERSAL),1)
	ditto "$(SDL2_FW)" "$(APP)/Contents/Frameworks/SDL2.framework"
	codesign $(SIGN_FLAGS) "$(APP)/Contents/Frameworks/SDL2.framework"
	lipo -archs "$(APP)/Contents/MacOS/pop2" | grep -q "x86_64 arm64"
else
	SDL2=$$(otool -L $(BUILD)/pop2 | awk '/libSDL2/{print $$1}'); \
	  cp "$$SDL2" "$(APP)/Contents/Frameworks/"; chmod u+w "$(APP)/Contents/Frameworks/"*; \
	  install_name_tool -change "$$SDL2" "@executable_path/../Frameworks/$$(basename $$SDL2)" "$(APP)/Contents/MacOS/pop2"; \
	  install_name_tool -id "@executable_path/../Frameworks/$$(basename $$SDL2)" "$(APP)/Contents/Frameworks/$$(basename $$SDL2)"; \
	  if strings "$$SDL2" | grep -q libSDL3; then \
	    SDL3="$(SDL3_LIBDIR)/libSDL3.dylib"; [ -f "$$SDL3" ] || { echo "sdl2-compat needs SDL3: $$SDL3 not found (set SDL3_LIBDIR)"; exit 1; }; \
	    cp -L "$$SDL3" "$(APP)/Contents/Frameworks/libSDL3.dylib"; chmod u+w "$(APP)/Contents/Frameworks/libSDL3.dylib"; \
	    install_name_tool -id "@loader_path/libSDL3.dylib" "$(APP)/Contents/Frameworks/libSDL3.dylib"; fi
	codesign $(SIGN_FLAGS) "$(APP)/Contents/Frameworks/"*.dylib
endif
	codesign $(SIGN_FLAGS) "$(APP)"
	codesign --verify --strict --deep "$(APP)"
	@echo "built $(APP)"

# official universal SDL2 framework (zlib licence), verified against the pinned SHA-256
sdl2-framework: $(SDL2_FW)
$(CURDIR)/build/deps/SDL2.framework:
	@[ -n "$(SDL2_VER)" ] || { echo "make sdl2-framework UNIVERSAL=1"; exit 1; }
	mkdir -p build/deps && cd build/deps && rm -rf SDL2.framework mnt && \
	  curl -fsSL -o SDL2.dmg https://github.com/libsdl-org/SDL/releases/download/release-$(SDL2_VER)/SDL2-$(SDL2_VER).dmg && \
	  echo "$(SDL2_SHA)  SDL2.dmg" | shasum -a 256 -c - && \
	  mkdir mnt && hdiutil attach -quiet -nobrowse -readonly -mountpoint mnt SDL2.dmg && \
	  ditto mnt/SDL2.framework SDL2.framework; hdiutil detach -quiet mnt; rm -rf mnt SDL2.dmg; \
	  [ -d SDL2.framework ]

dist: app
	rm -f "$(ZIP)"
	if [ "$(SIGN_ID)" != "-" ]; then \
	  ditto -c -k --keepParent "$(APP)" "$(ZIP)" && \
	  xcrun notarytool submit "$(ZIP)" --keychain-profile "$(NOTARY_PROFILE)" --wait && \
	  xcrun stapler staple "$(APP)" && rm -f "$(ZIP)" && \
	  spctl --assess --type execute --verbose "$(APP)"; fi
	ditto -c -k --keepParent "$(APP)" "$(ZIP)"
	@echo "built $(ZIP)"

# ---- Linux packages (binaries built in Docker on Debian 11: tools/build_linux.sh)
#   make recalbox     build/PoP2-Port-Recalbox-{arm64,x86_64}.zip   (unzip into /recalbox/share)
#   make linux        build/PoP2-Port-Linux-{arm64,x86_64}.tar.gz   (desktop Linux)
#   make portmaster   build/PoP2-Port-PortMaster.zip                (handhelds, aarch64 + x86_64)
#   make packages     all of them
LINUX_ARCHS := arm64 amd64
linux-bins:
	for a in $(LINUX_ARCHS); do tools/build_linux.sh $$a || exit 1; done

recalbox: linux-bins
	for a in $(LINUX_ARCHS); do \
	  n=$$( [ $$a = amd64 ] && echo x86_64 || echo $$a ); d=build/recalbox-$$n; g="$$d/roms/ports/Prince of Persia 2"; \
	  rm -rf $$d build/PoP2-Port-Recalbox-$$n.zip; mkdir -p "$$g/pop2" "$$d/system/.emulationstation"; \
	  cp build/linux-$$a/pop2.stripped "$$g/pop2/pop2"; cp packaging/recalbox/pop2.sh "$$g/pop2/"; \
	  cp LICENSE "$$g/pop2/LICENSE.txt"; cp third_party/spleen/LICENSE "$$g/pop2/LICENSE-spleen-font.txt"; \
	  cp packaging/recalbox/gamelist.xml packaging/recalbox/_readme.txt "$$g/"; \
	  cp packaging/recalbox/systemlist.xml "$$d/system/.emulationstation/"; \
	  (cd $$d && zip -qr ../PoP2-Port-Recalbox-$$n.zip roms system) || exit 1; \
	  echo "built build/PoP2-Port-Recalbox-$$n.zip"; done

linux: linux-bins
	for a in $(LINUX_ARCHS); do \
	  n=$$( [ $$a = amd64 ] && echo x86_64 || echo $$a ); d=build/linux-pkg-$$n/pop2-port; \
	  rm -rf build/linux-pkg-$$n; mkdir -p $$d; \
	  cp build/linux-$$a/pop2.stripped $$d/pop2; cp packaging/linux/README.txt $$d/; \
	  cp LICENSE $$d/LICENSE.txt; cp third_party/spleen/LICENSE $$d/LICENSE-spleen-font.txt; \
	  tar -czf build/PoP2-Port-Linux-$$n.tar.gz -C build/linux-pkg-$$n pop2-port || exit 1; \
	  echo "built build/PoP2-Port-Linux-$$n.tar.gz"; done

portmaster: linux-bins
	rm -rf build/portmaster build/PoP2-Port-PortMaster.zip
	mkdir -p build/portmaster/pop2
	cp build/linux-arm64/pop2.stripped build/portmaster/pop2/pop2.aarch64
	cp build/linux-amd64/pop2.stripped build/portmaster/pop2/pop2.x86_64
	cp "packaging/portmaster/Prince of Persia 2.sh" build/portmaster/
	chmod 755 "build/portmaster/Prince of Persia 2.sh" build/portmaster/pop2/pop2.*
	cp packaging/portmaster/port.json packaging/portmaster/gameinfo.xml packaging/portmaster/README.md build/portmaster/pop2/
	cp LICENSE build/portmaster/pop2/LICENSE.txt; cp third_party/spleen/LICENSE build/portmaster/pop2/LICENSE-spleen-font.txt
	cd build/portmaster && zip -qr ../PoP2-Port-PortMaster.zip "Prince of Persia 2.sh" pop2
	@echo "built build/PoP2-Port-PortMaster.zip"

packages: recalbox linux portmaster

clean:
	rm -rf $(BUILD)

.PHONY: all clean check app dist sdl2-framework recalbox linux portmaster packages linux-bins

# keep the rewritten sources (for reading compiler errors and debugging)
.SECONDARY: $(patsubst src/game/%.c,$(BUILD)/nat/%.c,$(PORTED_SRC)) $(patsubst src/game/%.c,$(BUILD)/chk/%.c,$(PORTED_SRC))
