# NVK Wine bridge — window patch (DXVK 32-bit)

<p align="center">
  <img src="assets/icons/nvk-wine-bridge-icon-256.png" width="128" alt="NVK Wine bridge logo">
</p>

Patch for `libnvk_wine.dylib` (winebridge) so 32-bit D3D9 games rendered through
DXVK/NVK actually appear on screen.

## Tested device

| | |
|---|---|
| Laptop | MSI Katana 15 B13VFK (MS-1585) |
| CPU | Intel Core i7-13620H — 6 P-cores + 4 E-cores, 10 cores / 16 threads |
| Memory | 16 GB DDR5-5200 |
| GPU | NVIDIA GeForce RTX 4060 Laptop GPU, 8 GB (AD107) |
| Storage | 1 TB Samsung MZVL41T0HBLB NVMe SSD |
| Display | 1920 × 1080, 144 Hz |
| OS | macOS 26.7.3 (25G342), SMBIOS MacBookPro16,2 |
| Software | NVK driver 3.4 (patch validated on v3.0.5-nvk), DXVK 3.2 x86, Wine 11.0-1 |

## Problem

Wine creates a 1920x1080 HWND, DXVK creates a 1920x1080 swapchain on that window's
CAMetalLayer, but the window stays `SW_HIDE`: on the DXVK path nothing calls
`ShowWindow`, while wined3d does it itself (that is why `renderer=wined3d` always shows).

## Patch contents (`bridge-window.patch`)

- `bridge.mm` (`NVKBRIDGE_WINE`): after `vkCreateSwapchainKHR` succeeds, schedule a
  500 ms timer (max 30 s) on the main queue that calls `orderFrontRegardless` +
  `setLevel:` + `setCollectionBehavior:` on the NSWindow owning the layer, and logs
  layer/view/window geometry to stderr.
- Order-front **must not** happen inside `vkCreateSwapchainKHR` (Wine fails immediately:
  `Assertion failed: vkCreateSwapchainKHR`).

## Diagnostics in the log (`~/Library/Logs/NVK-Wine/*.log`)

- `NVK Layer: ... view_layer_is_ours=1 ...` — layer belongs to the view, 1920x1080, opacity 1.
- `NVK Frame: ... presented=<n> fps=<n>` — frames actually sent to the Metal drawable.
- `NVK Luma: mean=... of 255` — sample of the IOSurface contents (0 = black). Lock uses
  `kIOSurfaceLockAvoidSync`, so it can fail at high fps (it does not block presentation).

## Black screen investigation (3 Dec 2026)

- Window is visible: `CGWindowList` = `wine | 1920x1080 onscreen=true`.
- Frames are really presented: `NVK Frame: presented=<n> fps=135..150`.
- **But frame contents are fully black**: IOSurface dump (`NVK FrameDump ... mean=0.0 max=0`)
  is also 0 for the official D3D11 probe, not only NFSMW.
- The readback buffer is filled with 0x40 before copy, result still 0 → the GPU copy
  command really writes zeros, so the swapchain image itself is empty.
- All driver components are installed **identically to the nvk-3.0.5 package**
  (`libvulkan_nouveau.dylib` 3e9b18a0..., `NVMTLDriver` b146359b..., kext, provider).
  So the driver patch that once made this path work has no surviving copy.

### Switches

- `NVK_WINE_CPU_PRESENT=1` — force present via CPU readback (default off: this path makes
  `vkQueuePresentKHR` fail).
- `NVK_WINE_HOST_PRESENT=1` — force host-pointer import (default off: drawable stays black).
- `WINE_NVK_MAP_PLACED=1` — restore `VK_EXT_map_memory_placed` (see the fix below).

## Fix of 4 Dec 2026 — black screen resolved

Two causes, both fixed in `bridge-present-fix.patch` (applied after `bridge-window.patch`
by `build.sh`):

1. **`VK_EXT_map_memory_placed` leaks into 32-bit DXVK.** Wine 11 32-bit `win32u` maps
   placed memory itself and ignores the ICD pointer, while NVK advertises the extension
   without honoring `pPlacedAddress`. DXVK writes into a mapping that never reaches the
   swapchain allocation → zero IOSurface. `device_extensions()` now drops that extension for Wine.
2. **Trial present paths on by default.** The old window patch made CPU readback and
   host-pointer the default; the CPU path breaks `vkQueuePresentKHR`
   (`Assertion failed: !status && "vkQueuePresentKHR"`, `loader_thunks.c:6611`) and host-pointer
   stays black. Both are now opt-in.

3. **Visibility timer stopped at 30 seconds.** The timer cancelled itself after 60 ticks, so
   present logging stopped and looked like the game froze. The timer now lives as long as the
   window (target held *weak* for safe exit) and keeps `orderFrontRegardless` after alt-tab/mode
   change. Frame counter is logged every 4 seconds, plus one IOSurface dump at frame 1200.

## Optimizations (4 Dec 2026, measured)

- **Present cannot be more "zero-copy".** The bridge probe shows IOSurface fd-token import
  succeeds (`r=0`, `align=0`, memory type device-local), so frames are written by the GPU
  directly into IOSurface memory and `presentation=gpu-copy` with `game-frame CPU pixel traffic=0`.
  The remaining single 8.3 MB/frame blit cannot be removed: the NVK render target is a tiled
  image, while IOSurface is linear per row. CPU readback/host-pointer paths stay disabled.
- **Compiler threads 12 → 8** (`dxvk.numCompilerThreads = 8`). CPU is i7-13620H (6P+4E);
  DXVK confirms "Using 8 compiler threads". Menu fps per run: 12 threads = 119/95/127,
  8 threads = 139/110/118 (n=3, high variance).
- **`dxvk.maxFrameLatency = 1`** — most consistent effect: frames delivered up to ~32–36 s rose
  from ~2.100–2.200 to 2.529–2.755 (+~20%, 3 runs).
- **Descriptor buffer deliberately left off.** NVK exposes `VK_EXT_descriptor_buffer`, but the
  launcher records a character/HUD text regression on NVK; a `True` request through `dxvk_config`
  is also overridden by the base `False`.
- **Shader cache works**: DXVK loads 96 shaders (674 kB) from the prefix
  (`AppData\Local\dxvk`); the old `dxvk-state/speed.dxvk-cache` (5.8 kB) is not used.

Final config in `settings.conf`: `dxvk_config=dxvk.numCompilerThreads = 8;
 dxvk.enableGraphicsPipelineLibrary = True; dxvk.maxFrameLatency = 1`, with
`mailbox/reuse/async = 0`.

Evidence (RTX 4060 Laptop, macOS 26.7.3, driver `v3.0.5-nvk`, DXVK 3.2 x86):
window `1920x1080 onscreen=1`, continuous present at ~50–145 fps without assertion, and IOSurface
dumps at frames 1200/2000/2400 contain real images (mean 66–91, max 255, ~70–79% non-black pixels).
Other requirements remain: `prefix=/Users/adjira/wine-test-nfs`, `mailbox/reuse/async=0`,
`WindowedMode = 4`, and the Plak server running (`service_cmd` in `settings.conf`).

## Build & install

```bash
bash build.sh             # build to ./build/lib
bash build.sh --install   # (root) copy to provider + update hash manifest
```

Provider source: `nvk/native-macos/bridge.mm` @ `503cbd2` (see
`/Library/GPUBundles/nvmtl/wine/FRONTEND-BUILD.json`). Needs Vulkan-Headers:
`git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers /tmp/vkheaders`.

## Hash manifest

`nvk-runtime check` verifies the SHA-256 of every provider file. After replacing the dylib,
run `update-provider-hashes.py` (restores `FRONTEND-BUILD.json` from the package, then updates
`nvk-wine-runtime.json` + `SHA256SUMS`).

## Rollback

```bash
cp /Library/GPUBundles/nvmtl/wine/lib/libnvk_wine.dylib.stock \
   /Library/GPUBundles/nvmtl/wine/lib/libnvk_wine.dylib
/usr/bin/python3 update-provider-hashes.py   # or copy the manifest back from the nvk-3.0.5 package
```
