# wmtr macOS-side build.
#   make host     libwmtr_host.dylib (arm64): host executor + DXMT's winemetal_unix.c + airconv
#   make test     build and run tests/wmtr_loopback
# Linux (CC=gcc; x86-64 or AArch64):
#   make client-linux  winemetal.so: guest client unixlib (virtio-gpu transport)
#   make test-linux    build and run tests/wmtr_ntdll_test against it
# Inputs: DXMT source at the pinned revision (DXMT=), its native build dir with libairconv.a (DXMT_BUILD=),
# LLVM 15 static libs (LLVM=), static zstd (ZSTD_LIB=). Machine-specific values can go in local.mk (not tracked).
-include local.mk
DXMT ?= ../work/src/dxmt
DXMT_BUILD ?= $(DXMT)/build-native
LLVM ?= ../work/out/host/llvm15
ZSTD_LIB ?= $(shell pkg-config --variable=libdir libzstd 2>/dev/null)/libzstd.a
OUT ?= build
CC = clang

WINEMETAL = $(DXMT)/src/winemetal
INC = -Iinclude -Isrc -I../host/vrhost/include -I../guest/vr/include -I$(WINEMETAL) -I$(DXMT)/src/airconv
CFLAGS = -O2 -g -Wall -Wno-unused-function $(INC)
FRAMEWORKS = -framework Foundation -framework Metal -framework MetalFX -framework QuartzCore -framework Cocoa \
             -framework CoreGraphics -framework ColorSync -framework CoreFoundation -framework IOSurface
FRAMEGEN_FRAMEWORKS = -framework MetalFX -framework VideoToolbox -framework CoreMedia -framework CoreVideo
LLVM_LIBS = -L$(LLVM)/lib -lLLVMPasses -lLLVMTarget -lLLVMObjCARCOpts -lLLVMCoroutines -lLLVMipo \
  -lLLVMInstrumentation -lLLVMVectorize -lLLVMLinker -lLLVMIRReader -lLLVMAsmParser -lLLVMFrontendOpenMP \
  -lLLVMScalarOpts -lLLVMInstCombine -lLLVMAggressiveInstCombine -lLLVMTransformUtils -lLLVMBitWriter \
  -lLLVMAnalysis -lLLVMProfileData -lLLVMSymbolize -lLLVMDebugInfoPDB -lLLVMDebugInfoMSF -lLLVMDebugInfoDWARF \
  -lLLVMObject -lLLVMTextAPI -lLLVMMCParser -lLLVMMC -lLLVMDebugInfoCodeView -lLLVMBitReader -lLLVMCore \
  -lLLVMRemarks -lLLVMBitstreamReader -lLLVMBinaryFormat -lLLVMSupport -lLLVMDemangle \
  $(ZSTD_LIB) -lz -lcurses -lxml2 -lc++
AIRCONV = $(DXMT_BUILD)/src/airconv/darwin/libairconv.a $(DXMT_BUILD)/libs/DXBCParser/libDXBCParserNative.a

# The loopback and lifetime tests compile the implementation directly. Keep their inputs
# in sync with the host objects, including the protocol headers outside wmtr/.
WINEMETAL_HEADERS = $(WINEMETAL)/winemetal.h $(WINEMETAL)/winemetal_thunks.h
THUNK_HEADERS = $(WINEMETAL_HEADERS) $(WINEMETAL)/airconv_thunks.h $(DXMT)/src/airconv/airconv_public.h
HOST_INPUTS = src/wmtr_host.m include/*.h $(THUNK_HEADERS) src/wmtr_calls.inc src/wmtr_framegen.h \
  src/wmtr_objects.h src/wmtr_objects.inc src/wmtr_object_cmds.inc
VR_INPUTS = src/wmtr_vr.m include/wmtr_vr.h $(WINEMETAL_HEADERS) \
  ../host/vrhost/include/vrlink.h ../guest/vr/include/steamac_vr_guest.h
STORE_INPUTS = src/wmtr_store.m include/wmtr_store.h $(WINEMETAL_HEADERS)
CLIENT_INPUTS = src/wmtr_client.c include/*.h $(THUNK_HEADERS) src/wmtr_calls.inc src/wmtr_cmds.inc

all: host

$(OUT):
	mkdir -p $(OUT)

# DXMT's unix side, unchanged; its unix-call table becomes wmtr_impl_funcs
$(OUT)/winemetal_unix.o: $(WINEMETAL)/unix/winemetal_unix.c $(THUNK_HEADERS) | $(OUT)
	$(CC) $(CFLAGS) -ObjC -D__wine_unix_call_funcs=wmtr_impl_funcs -D__wine_unix_call_wow64_funcs=wmtr_impl_wow64_funcs \
	  -Wno-deprecated-declarations -c $< -o $@
$(OUT)/cache.o: $(WINEMETAL)/unix/cache.c $(WINEMETAL_HEADERS) | $(OUT)
	$(CC) $(CFLAGS) -ObjC -c $< -o $@
$(OUT)/wmtr_host.o: $(HOST_INPUTS) | $(OUT)
	$(CC) $(CFLAGS) -ObjC -c $< -o $@
$(OUT)/wmtr_framegen.o: src/wmtr_framegen.m src/wmtr_framegen.h | $(OUT)
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@
$(OUT)/wmtr_vr.o: $(VR_INPUTS) | $(OUT)
	$(CC) $(CFLAGS) -ObjC -c $< -o $@
$(OUT)/wmtr_store.o: $(STORE_INPUTS) | $(OUT)
	$(CC) $(CFLAGS) -ObjC -c $< -o $@

host: $(OUT)/libwmtr_host.dylib
$(OUT)/libwmtr_host.dylib: $(OUT)/wmtr_host.o $(OUT)/wmtr_framegen.o $(OUT)/wmtr_vr.o $(OUT)/wmtr_store.o $(OUT)/winemetal_unix.o $(OUT)/cache.o $(AIRCONV)
	$(CC) -dynamiclib -install_name @rpath/libwmtr_host.dylib -o $@ $^ $(LLVM_LIBS) $(FRAMEWORKS) $(FRAMEGEN_FRAMEWORKS) -lsqlite3
	codesign -s - -f $@

test: $(OUT)/wmtr_framegen_test $(OUT)/wmtr_loopback $(OUT)/wmtr_present_test $(OUT)/wmtr_spin_test $(OUT)/wmtr_lifetime_test $(OUT)/wmtr_dxmt_test $(OUT)/dxmt_test.metallib
	./$(OUT)/wmtr_loopback
	WMTR_TEST_TRIGGER=1 ./$(OUT)/wmtr_loopback
	WMTR_CLIENT_HANDLES=0 ./$(OUT)/wmtr_loopback
	./$(OUT)/wmtr_present_test
	./$(OUT)/wmtr_framegen_test
	./$(OUT)/wmtr_spin_test
	./$(OUT)/wmtr_lifetime_test
	./$(OUT)/wmtr_dxmt_test $(OUT)/dxmt_test.metallib
$(OUT)/wmtr_framegen_test: tests/wmtr_framegen_test.m $(OUT)/wmtr_framegen.o
	$(CC) $(CFLAGS) -fobjc-arc -o $@ $^ $(FRAMEWORKS) $(FRAMEGEN_FRAMEWORKS)
$(OUT)/wmtr_lifetime_test: tests/wmtr_lifetime_test.m $(HOST_INPUTS) $(VR_INPUTS) $(STORE_INPUTS) $(OUT)/wmtr_framegen.o | $(OUT)
	$(CC) $(CFLAGS) -o $@ tests/wmtr_lifetime_test.m src/wmtr_vr.m src/wmtr_store.m $(OUT)/wmtr_framegen.o -framework Foundation -framework Metal -framework Cocoa -framework QuartzCore -framework IOSurface $(FRAMEGEN_FRAMEWORKS)
$(OUT)/wmtr_spin_test: tests/wmtr_spin_test.c include/wmtr_spin.h | $(OUT)
	$(CC) -O2 -Wall $(INC) -o $@ tests/wmtr_spin_test.c -lpthread
$(OUT)/wmtr_present_test: tests/wmtr_present_test.m $(OUT)/libwmtr_host.dylib
	$(CC) $(CFLAGS) -o $@ tests/wmtr_present_test.m -L$(OUT) -lwmtr_host -Wl,-rpath,@executable_path -framework Cocoa -framework Metal -framework QuartzCore
# DXMT's own guest API (winemetal_thunks.c) over the wmtr client into the production libwmtr_host
$(OUT)/wmtr_dxmt_test: tests/wmtr_dxmt_test.m tests/dxmt-shim/wineunixlib.h $(CLIENT_INPUTS) $(WINEMETAL)/winemetal_thunks.c $(OUT)/libwmtr_host.dylib
	$(CC) -Itests/dxmt-shim $(CFLAGS) -DNDEBUG -o $@ tests/wmtr_dxmt_test.m src/wmtr_client.c $(WINEMETAL)/winemetal_thunks.c \
	  -L$(OUT) -lwmtr_host -Wl,-rpath,@executable_path -framework Foundation -framework Metal -framework QuartzCore
$(OUT)/dxmt_test.metallib: tests/dxmt_test.metal | $(OUT)
	xcrun -sdk macosx metal -o $@ $<
$(OUT)/wmtr_loopback: tests/wmtr_loopback.m $(HOST_INPUTS) $(VR_INPUTS) $(STORE_INPUTS) $(CLIENT_INPUTS) $(OUT)/wmtr_framegen.o | $(OUT)
	$(CC) $(CFLAGS) -DWMTR_TESTING -o $@ tests/wmtr_loopback.m src/wmtr_host.m src/wmtr_vr.m src/wmtr_store.m src/wmtr_client.c $(OUT)/wmtr_framegen.o -framework Foundation -framework Metal -framework Cocoa -framework QuartzCore -framework IOSurface $(FRAMEGEN_FRAMEWORKS)

# -mtls-dialect=gnu: newer GCC defaults to TLS descriptors, which need GLIBC_ABI_GNU2_TLS (absent in the
# Steam Runtime's and the FEX rootfs's glibc), so the unixlib would not load
LINUX_ARCH ?= $(firstword $(subst -, ,$(shell $(CC) -dumpmachine)))
LINUX_TLS = $(if $(filter aarch64,$(LINUX_ARCH)),trad,gnu)
LINUX_OUT = $(OUT)/$(LINUX_ARCH)-linux
LINUX_CFLAGS = -O2 -g -Wall -Wno-unused-function -mtls-dialect=$(LINUX_TLS) $(INC) -include include/wmtr_glibc_compat.h
client-linux: $(LINUX_OUT)/winemetal.so
$(LINUX_OUT)/winemetal.so: $(CLIENT_INPUTS) src/transport_virtgpu.c
	mkdir -p $(LINUX_OUT)
	$(CC) $(LINUX_CFLAGS) -shared -fPIC -o $@ src/wmtr_client.c src/transport_virtgpu.c -lpthread -ldl
test-linux: $(LINUX_OUT)/winemetal.so
	mkdir -p $(LINUX_OUT)/standin
	$(CC) -shared -fPIC -o $(LINUX_OUT)/standin/ntdll.so tests/ntdll_standin.c
	$(CC) -O2 -o $(LINUX_OUT)/wmtr_ntdll_test tests/wmtr_ntdll_test.c -ldl
	./$(LINUX_OUT)/wmtr_ntdll_test $(abspath $(LINUX_OUT))/standin/ntdll.so $(abspath $(LINUX_OUT))/winemetal.so
	@# loads in the Steam Runtime (sniper, glibc 2.31): no newer glibc version, no TLS-descriptor ABI requirement
	@if readelf -V $< | grep -E 'GLIBC_ABI_|GLIBC_2\.(3[2-9]|[4-9][0-9])'; then echo "FAIL: glibc requirement too new"; exit 1; fi
	@echo "glibc requirements: ok"

# guest payload for the steamac layer (scripts/steps/30-layer.sh): DXMT's PE dlls (DXMT_PE=, Wine builtins from
# DXMT's mingw build) and the Linux wmtr client (client-linux, built on an x86_64 Linux host)
DXMT_PE ?= ../work/out/dxmt-pe
PAYLOAD ?= ../work/out/dxmt
dxmt-payload:
	install -d $(PAYLOAD)/x86_64-windows $(PAYLOAD)/x86_64-unix
	for f in d3d11 dxgi d3d10core winemetal; do install -m 644 $(DXMT_PE)/$$f.dll $(PAYLOAD)/x86_64-windows/$$f.dll; done
	install -m 644 $(OUT)/x86_64-linux/winemetal.so $(PAYLOAD)/x86_64-unix/winemetal.so

DXMT_ARM64EC_PE ?= ../work/out/dxmt-arm64ec/aarch64-windows
dxmt-payload-arm64ec:
	install -d $(PAYLOAD)/aarch64-windows $(PAYLOAD)/aarch64-unix
	for f in d3d11 dxgi d3d10core winemetal; do install -m 644 $(DXMT_ARM64EC_PE)/$$f.dll $(PAYLOAD)/aarch64-windows/$$f.dll; done
	install -m 644 $(OUT)/aarch64-linux/winemetal.so $(PAYLOAD)/aarch64-unix/winemetal.so

# the launcher bundle picks the host library up from libkrun's prefix (host/launcher/bundle.sh)
PREFIX ?= ../work/out/host
install: $(OUT)/libwmtr_host.dylib
	install -d $(PREFIX)/lib
	@tmp=$$(mktemp "$(PREFIX)/lib/.libwmtr_host.XXXXXX"); \
	  install -m 755 $< "$$tmp" && mv -f "$$tmp" "$(PREFIX)/lib/libwmtr_host.dylib"

clean:
	rm -rf $(OUT)
.PHONY: all host client-linux test test-linux install dxmt-payload dxmt-payload-arm64ec clean
