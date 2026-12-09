# NVK Wine bridge — patch jendela (DXVK 32-bit)

Patch untuk `libnvk_wine.dylib` (winebridge) supaya game D3D9 32-bit yang
dirender lewat DXVK/NVK benar-benar muncul di layar.

## Masalah
Wine membuat HWND 1920×1080, DXVK membuat swapchain 1920×1080 di CAMetalLayer
milik jendela itu, tetapi jendela tetap `SW_HIDE`: pada jalur DXVK tidak ada
yang memanggil `ShowWindow`, sedangkan wined3d melakukannya sendiri (itu sebabnya
`renderer=wined3d` selalu tampil).

## Isi patch (`bridge-window.patch`)
- `bridge.mm` (`NVKBRIDGE_WINE`): setelah `vkCreateSwapchainKHR` berhasil,
  jadwalkan timer 500 ms (maks 30 dtk) di main queue yang memanggil
  `orderFrontRegardless` + `setLevel:` + `setCollectionBehavior:` pada NSWindow
  pemilik layer, dan log geometri layer/view/window ke stderr.
- Order-front **tidak boleh** dilakukan di dalam `vkCreateSwapchainKHR`
  (Wine langsung gagal: `Assertion failed: vkCreateSwapchainKHR`).

## Diagnostik di log (`~/Library/Logs/NVK-Wine/*.log`)
- `NVK Layer: … view_layer_is_ours=1 …` — layer milik view, 1920×1080, opacity 1.
- `NVK Frame: … presented=<n> fps=<n>` — frame yang benar-benar dikirim ke drawable Metal.
- `NVK Luma: mean=… of 255` — sampel isi IOSurface (0 = hitam). Lock memakai
  `kIOSurfaceLockAvoidSync`, jadi bisa gagal saat fps tinggi (tidak memblok presentasi).

## Hasil penyelidikan layar hitam (3 Des 2026)
- Jendela sudah tampil: `CGWindowList` = `wine | 1920x1080 onscreen=true`.
- Frame benar-benar dipresentasikan: `NVK Frame: presented=<n> fps=135..150`.
- **Namun isi frame hitam total**: dump IOSurface (`NVK FrameDump … mean=0.0 max=0`)
  juga 0 untuk probe D3D11 resmi, bukan hanya NFSMW.
- Buffer readback diisi 0x40 sebelum copy, hasilnya tetap 0 → perintah copy GPU
  benar-benar menulis nol, jadi citra swapchain-nya sendiri kosong.
- Semua komponen driver terpasang **identik dengan paket nvk-3.0.5**
  (`libvulkan_nouveau.dylib` 3e9b18a0…, `NVMTLDriver` b146359b…, kext, provider).
  Jadi patch driver yang dulu membuat jalur ini hidup tidak ada salinannya.

### Saklar
- `NVK_WINE_CPU_PRESENT=1` — paksa present lewat readback CPU (default mati: jalur ini membuat `vkQueuePresentKHR` gagal).
- `NVK_WINE_HOST_PRESENT=1` — paksa impor host-pointer (default mati: drawable tetap hitam).
- `WINE_NVK_MAP_PLACED=1` — kembalikan `VK_EXT_map_memory_placed` (lihat bagian perbaikan di bawah).

## Perbaikan 4 Des 2026 — layar hitam teratasi

Dua sebab, keduanya sudah diperbaiki di `bridge-present-fix.patch` (diterapkan
setelah `bridge-window.patch` oleh `build.sh`):

1. **`VK_EXT_map_memory_placed` bocor ke DXVK 32-bit.** `win32u` Wine 11 32-bit
   memetakan memori placed sendiri dan mengabaikan pointer ICD, sedangkan NVK
   mengiklankan ekstensi itu tanpa menghormati `pPlacedAddress`. DXVK menulis ke
   mapping yang tidak pernah sampai ke alokasi swapchain → IOSurface nol.
   `device_extensions()` sekarang membuang ekstensi itu untuk Wine.
2. **Jalur present percobaan aktif secara default.** Patch jendela lama membuat
   readback CPU dan host-pointer jadi default; jalur CPU menggagalkan
   `vkQueuePresentKHR` (`Assertion failed: !status && "vkQueuePresentKHR"`,
   `loader_thunks.c:6611`) dan host-pointer tetap hitam. Keduanya kini opt-in.

3. **Timer visibilitas berhenti di 30 detik.** Timer itu membatalkan dirinya setelah
   60 tick, sehingga log present berhenti dan tampak seperti game membeku. Sekarang
   timer hidup selama jendela ada (target dipegang secara *weak* supaya aman saat
   keluar) dan tetap `orderFrontRegardless` setelah alt-tab/mode change. Counter
   frame dicatat tiap 4 detik, plus satu dump IOSurface di frame 1200.

## Optimasi (4 Des 2026, terukur)

- **Present tidak bisa lebih “zero-copy” lagi.** Probe di bridge menunjukkan impor
  fd-token IOSurface berhasil (`r=0`, `align=0`, memory type device-local), jadi
  frame ditulis GPU langsung ke memori IOSurface dan `presentation=gpu-copy`
  dengan `game-frame CPU pixel traffic=0`. Sisa satu blit 8,3 MB/frame tidak
  bisa dihapus: target render NVK adalah image tiled, sedangkan IOSurface linear
  per baris. Jalur readback CPU/host-pointer tetap dimatikan.
- **Compiler thread 12 → 8** (`dxvk.numCompilerThreads = 8`). CPU-nya i7-13620H
  (6P+4E); DXVK mengonfirmasi “Using 8 compiler threads”. Fps menu per run:
  12 thread = 119/95/127, 8 thread = 139/110/118 (n=3, variasi besar).
- **`dxvk.maxFrameLatency = 1`** — efek paling konsisten: frame terkirim sampai
  detik ~32–36 naik dari ±2.100–2.200 menjadi 2.529–2.755 (+±20%, 3 run).
- **Descriptor buffer sengaja tetap mati.** NVK mengekspos
  `VK_EXT_descriptor_buffer`, tetapi launcher mencatat regresi teks karakter/HUD
  di NVK; permintaan `True` lewat `dxvk_config` juga kalah oleh base `False`.
- **Shader cache sudah bekerja**: DXVK memuat 96 shader (674 kB) dari prefix
  (`AppData\Local\dxvk`); berkas lama `dxvk-state/speed.dxvk-cache` (5,8 kB)
  tidak dipakai.

Konfigurasi akhir di `settings.conf`: `dxvk_config=dxvk.numCompilerThreads = 8;
 dxvk.enableGraphicsPipelineLibrary = True; dxvk.maxFrameLatency = 1`, dengan
`mailbox/reuse/async = 0`.

Bukti (RTX 4060 Laptop, macOS 26.7.3, driver `v3.0.5-nvk`, DXVK 3.2 x86):
jendela `1920x1080 onscreen=1`, present kontinu ±50–145 fps tanpa assertion, dan
dump IOSurface frame 1200/2000/2400 berisi gambar nyata (mean 66–91, max 255,
±70–79% piksel tidak hitam). Syarat lain tetap: `prefix=/Users/adjira/wine-test-nfs`,
`mailbox/reuse/async=0`, `WindowedMode = 4`, dan server Plak hidup
(`service_cmd` di `settings.conf`).

## Build & pasang
```bash
bash build.sh             # build ke ./build/lib
bash build.sh --install   # (root) salin ke provider + perbarui hash manifest
```
Sumber provider: `nvk/native-macos/bridge.mm` @ `503cbd2` (lihat
`/Library/GPUBundles/nvmtl/wine/FRONTEND-BUILD.json`).
Butuh Vulkan-Headers: `git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers /tmp/vkheaders`.

## Hash manifest
`nvk-runtime check` memverifikasi SHA-256 setiap file provider. Setelah mengganti
dylib, jalankan `update-provider-hashes.py` (memulihkan `FRONTEND-BUILD.json`
dari paket lalu memperbarui `nvk-wine-runtime.json` + `SHA256SUMS`).

## Rollback
```bash
cp /Library/GPUBundles/nvmtl/wine/lib/libnvk_wine.dylib.stock \
   /Library/GPUBundles/nvmtl/wine/lib/libnvk_wine.dylib
/usr/bin/python3 update-provider-hashes.py   # atau salin balik manifest dari paket nvk-3.0.5
```
