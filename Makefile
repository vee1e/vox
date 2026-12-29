APP       := $(HOME)/Applications/Vox.app
BIN       := $(APP)/Contents/MacOS/vox
CLI_LINK  := $(HOME)/.local/bin/vox
CPU_FLAGS ?= -mcpu=native

TRANSCRIBE_REPO   ?= https://github.com/vee1e/transcribe.cpp.git
TRANSCRIBE_BRANCH ?= vox-ane
TRANSCRIBE_DIR    := .deps/transcribe.cpp
TRANSCRIBE_BUILD  := $(TRANSCRIBE_DIR)/build-ane

MODELS_DIR := $(HOME)/.local/share/vox/models
GGUF_URL   := https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/parakeet-unified-en-0.6b-Q8_0.gguf
ANE_URL    := https://huggingface.co/veele/parakeet-unified-en-0.6b-ane/resolve/main/parakeet-unified-en-0.6b.ane.tar.gz

LIBS := \
	lib/libtranscribe.a \
	lib/libggml.a \
	lib/libggml-cpu.a \
	lib/libggml-base.a \
	lib/libggml-metal.a

FRAMEWORKS := \
	-framework Accelerate \
	-framework AppKit \
	-framework AudioToolbox \
	-framework AVFoundation \
	-framework CoreAudio \
	-framework CoreGraphics \
	-framework CoreML \
	-framework CoreText \
	-framework Foundation \
	-framework Metal \
	-framework QuartzCore

.PHONY: all icon deps models release clean

all: $(BIN)

icon: AppIcon.icns

deps:
	@mkdir -p .deps lib
	@if [ ! -d "$(TRANSCRIBE_DIR)/.git" ]; then \
		git clone --depth 1 --branch "$(TRANSCRIBE_BRANCH)" "$(TRANSCRIBE_REPO)" "$(TRANSCRIBE_DIR)"; \
	else \
		git -C "$(TRANSCRIBE_DIR)" fetch origin "$(TRANSCRIBE_BRANCH)" --depth 1 && \
		git -C "$(TRANSCRIBE_DIR)" checkout -B "$(TRANSCRIBE_BRANCH)" "origin/$(TRANSCRIBE_BRANCH)"; \
	fi
	cmake -S "$(TRANSCRIBE_DIR)" -B "$(TRANSCRIBE_BUILD)" \
		-DCMAKE_BUILD_TYPE=Release \
		-DBUILD_SHARED_LIBS=OFF \
		-DTRANSCRIBE_BUILD_CLI=OFF \
		-DTRANSCRIBE_BUILD_TESTS=OFF \
		-DTRANSCRIBE_BUILD_EXAMPLES=OFF \
		-DGGML_METAL=ON \
		-DCMAKE_CXX_FLAGS="-O3 $(CPU_FLAGS)" \
		-DCMAKE_C_FLAGS="-O3 $(CPU_FLAGS)"
	cmake --build "$(TRANSCRIBE_BUILD)" --target transcribe -j "$$(sysctl -n hw.ncpu)"
	cp "$(TRANSCRIBE_BUILD)/src/libtranscribe.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml-cpu.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/libggml-base.a" \
	   "$(TRANSCRIBE_BUILD)/ggml/src/ggml-metal/libggml-metal.a" \
	   lib/

models:
	@mkdir -p "$(MODELS_DIR)"
	@if [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf" ]; then \
		echo "Downloading parakeet-unified-en-0.6b-Q8_0.gguf (698 MB)..."; \
		curl -fL --progress-bar "$(GGUF_URL)" -o "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf.part"; \
		mv "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf.part" "$(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf"; \
	else \
		echo "GGUF already present: $(MODELS_DIR)/parakeet-unified-en-0.6b-Q8_0.gguf"; \
	fi
	@if [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b.ane/T60.mlmodelc/weights/weight.bin" ] || [ ! -f "$(MODELS_DIR)/parakeet-unified-en-0.6b.ane/T144.mlmodelc/weights/weight.bin" ]; then \
		echo "Downloading parakeet-unified-en-0.6b.ane.tar.gz (1.0 GB)..."; \
		curl -fL --progress-bar "$(ANE_URL)" | tar -xz -C "$(MODELS_DIR)"; \
	else \
		echo "ANE buckets already present: $(MODELS_DIR)/parakeet-unified-en-0.6b.ane"; \
	fi

AppIcon.icns: scripts/make_icon.swift
	swift scripts/make_icon.swift AppIcon.icns

$(BIN): vox.mm Info.plist AppIcon.icns $(LIBS)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(HOME)/.local/bin"
	clang++ -std=c++17 -O3 $(CPU_FLAGS) -DNDEBUG -fobjc-arc \
		-Iinclude vox.mm $(LIBS) $(FRAMEWORKS) -Wl,-ObjC \
		-o "$(BIN).tmp"
	mv "$(BIN).tmp" "$(BIN)"
	cp Info.plist "$(APP)/Contents/Info.plist"
	cp AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	@KC="$(HOME)/Library/Keychains/vox-codesign.keychain-db"; \
	if [ -f "$$KC" ]; then \
		security unlock-keychain -p "vox" "$$KC" 2>/dev/null || true; \
		HASH=$$(security find-identity -p codesigning "$$KC" 2>/dev/null | awk '/"Vox Local Signing"/{print $$2; exit}'); \
		if [ -n "$$HASH" ]; then \
			codesign --force --keychain "$$KC" --sign "$$HASH" --identifier com.local.vox "$(APP)"; \
		else \
			codesign --force --sign - --identifier com.local.vox "$(APP)"; \
		fi; \
	else \
		codesign --force --sign - --identifier com.local.vox "$(APP)"; \
	fi
	ln -sf "$(BIN)" "$(CLI_LINK)"

release: vox.mm Info.plist AppIcon.icns $(LIBS)
	@rm -rf dist && mkdir -p dist/Vox.app/Contents/MacOS dist/Vox.app/Contents/Resources
	clang++ -std=c++17 -O3 -mcpu=apple-m1 -DNDEBUG -fobjc-arc \
		-Iinclude vox.mm $(LIBS) $(FRAMEWORKS) -Wl,-ObjC \
		-o dist/Vox.app/Contents/MacOS/vox
	cp Info.plist dist/Vox.app/Contents/Info.plist
	cp AppIcon.icns dist/Vox.app/Contents/Resources/AppIcon.icns
	codesign --force --sign - --identifier com.local.vox dist/Vox.app
	ditto -c -k --sequesterRsrc --keepParent dist/Vox.app dist/Vox-macos-arm64.zip
	@ls -lh dist/Vox-macos-arm64.zip

clean:
	rm -rf "$(APP)" dist
