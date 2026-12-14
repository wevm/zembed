ZIG ?= zig
WASM_OPT ?= wasm-opt
out = zig-out

.PHONY: all controls build-copy build-zembed
all: controls build-zembed
controls: build-copy
build-copy: source = copy.zig
build-zembed: source = --dep kernel --dep utility_jobs --dep shell --dep python_vm -Mroot=../../src/recovery/bridge.zig \
  --dep files --dep kernel --dep utils -Mshell=../../src/shell/root.zig \
  -Mfiles=../../src/files/volume.zig -Mpython_vm=../../src/python/root.zig \
  -Mkernel=../../src/kernel/root.zig --dep kernel --dep utils -Mutility_jobs=../../src/utils/jobs.zig \
  -Mutils=../../src/utils/root.zig
build-copy build-zembed:
	mkdir -p $(out)
	$(ZIG) build-lib -dynamic -OReleaseSafe -fstrip $(source) -femit-bin=$(out)/$(@:build-%=%).so
	$(ZIG) build-exe -target wasm32-freestanding -OReleaseSmall -fstrip -fsingle-threaded \
	  --stack 131072 -fno-unwind-tables -fno-entry -rdynamic $(subst recovery/bridge.zig,recovery/base.zig,$(source)) \
	  -femit-bin=$(out)/$(@:build-%=%).raw.wasm
	$(WASM_OPT) -Oz --strip-debug --strip-producers --all-features \
	  $(out)/$(@:build-%=%).raw.wasm -o $(out)/$(@:build-%=%).wasm
