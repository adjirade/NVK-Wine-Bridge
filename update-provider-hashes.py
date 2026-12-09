#!/usr/bin/env python3
"""Keep the provider manifest consistent after swapping libnvk_wine.dylib.

Only the runtime manifest is touched: FRONTEND-BUILD.json is restored from the
original package first so the rest of the hash tree stays valid.
"""
import hashlib
import json
import pathlib
import shutil
import subprocess

ROOT = pathlib.Path('/Library/GPUBundles/nvmtl/wine')
PKG = pathlib.Path.home() / 'Downloads/nvk-3.0.5/pkgroot/pkgroot/Library/GPUBundles/nvmtl/wine'
REL = 'lib/libnvk_wine.dylib'

shutil.copyfile(PKG / 'FRONTEND-BUILD.json', ROOT / 'FRONTEND-BUILD.json')
print('FRONTEND-BUILD.json restored from package')

new = hashlib.sha256((ROOT / REL).read_bytes()).hexdigest()
manifest = ROOT / 'nvk-wine-runtime.json'
data = json.loads(manifest.read_text())
data['entry']['sha256'] = new
data['files'][REL] = new
manifest.write_text(json.dumps(data, indent=2) + '\n')
print(f'nvk-wine-runtime.json: {new}')

sums = ROOT / 'SHA256SUMS'
lines = []
for line in sums.read_text().splitlines():
    digest, sep, path = line.partition('  ')
    if sep and path.strip() == './' + REL:
        line = f'{new}  ./{REL}'
    lines.append(line)
sums.write_text('\n'.join(lines) + '\n')
print('SHA256SUMS updated')

print(subprocess.run([str(ROOT / 'bin/nvk-runtime'), 'check', str(ROOT)],
                     capture_output=True, text=True).stdout)
