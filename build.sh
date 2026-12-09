#!/bin/bash
# Rebuild the Wine/NVK bridge dylib (winebridge -> native nvk -> GPU) with the
# local window-visibility patch and install it over the provider copy.
#
#   libnvk_wine.dylib  : provider entry, dlopened by winevulkan (DYLD_LIBRARY_PATH)
#   libnvk_renderer.dylib : presentation renderer, reused unchanged
#   built from        : nvk/native-macos/bridge.mm, -DNVKBRIDGE_WINE=1
#
# Usage: bash build.sh            (build only, output in ./build)
#        bash build.sh --install  (build + copy into the provider, needs root)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMMIT=503cbd248d710b62eb5a47dfec4d19cc078a6ef5
PROVIDER=/Library/GPUBundles/nvmtl/wine
SRC=${NVK_WINE_SRC:-/tmp/nvk-src}
HEADERS=${VULKAN_HEADERS:-/tmp/vkheaders/include}
OUT="$HERE/build/lib"

[ -f "$HEADERS/vulkan/vulkan.h" ] || {
	echo "Vulkan headers not found: git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers $VULKAN_HEADERS" >&2
	exit 1
}

if [ ! -f "$SRC/nvk/native-macos/bridge.mm" ]; then
	git init -q "$SRC"
	git -C "$SRC" remote add origin https://github.com/HighDelay/nvidia-macos-driver-nvk
	git -C "$SRC" fetch --depth 1 origin "$COMMIT"
	git -C "$SRC" checkout -q FETCH_HEAD
fi
git -C "$SRC" apply "$HERE/bridge-window.patch"
git -C "$SRC" apply "$HERE/bridge-present-fix.patch"
git -C "$SRC" diff --stat -- nvk/native-macos/bridge.mm

mkdir -p "$OUT"
cp "$PROVIDER/lib/libnvk_renderer.dylib" "$OUT/"
chmod 755 "$OUT/libnvk_renderer.dylib"
xcrun clang++ -arch x86_64 -mmacosx-version-min=15.0 -dynamiclib -std=c++17 -fobjc-arc -O2 \
	-Wall -Wextra -Wno-missing-field-initializers -Werror=unguarded-availability-new \
	-DNVKBRIDGE_WINE=1 -I"$HEADERS" "$SRC/nvk/native-macos/bridge.mm" \
	-framework Foundation -framework QuartzCore -framework Metal -framework IOSurface \
	-framework IOKit -framework AppKit \
	-Wl,-install_name,@loader_path/libnvk_wine.dylib -o "$OUT/libnvk_wine.dylib"
codesign --force --sign - --timestamp=none "$OUT/libnvk_wine.dylib"
codesign --verify --strict "$OUT/libnvk_wine.dylib"
echo "built: $OUT/libnvk_wine.dylib"

if [ "${1:-}" = "--install" ]; then
	cp "$OUT/libnvk_wine.dylib" "$PROVIDER/lib/libnvk_wine.dylib"
	chmod 755 "$PROVIDER/lib/libnvk_wine.dylib"
	/usr/bin/python3 "$HERE/update-provider-hashes.py"
fi
