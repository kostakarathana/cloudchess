#!/usr/bin/env python3
"""Export named screenshots, screen recordings and failure snapshots from UI-test results.
Usage: python3 scripts/export_test_media.py <out-dir> <xcresult> [<xcresult> ...]
Writes <out-dir>/<test>/<name>.<ext> and <out-dir>/index.json."""
import json, re, shutil, subprocess, sys, pathlib, tempfile

out = pathlib.Path(sys.argv[1]).resolve(); out.mkdir(parents=True, exist_ok=True)
index = []
for result in sys.argv[2:]:
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        subprocess.run(['xcrun', 'xcresulttool', 'export', 'attachments', '--path', str(pathlib.Path(result).resolve()), '--output-path', tmp], check=True, capture_output=True)
        manifest = json.loads((pathlib.Path(tmp) / 'manifest.json').read_text())
        for test in manifest:
            name = re.sub(r'[^A-Za-z0-9]+', '', test.get('testIdentifier', 'test').split('/')[-1].replace('()', ''))
            folder = out / name; folder.mkdir(exist_ok=True)
            for a in test.get('attachments', []):
                src = pathlib.Path(tmp) / a['exportedFileName']
                human = a.get('suggestedHumanReadableName', a['exportedFileName'])
                stem = re.sub(r'_\d+_[0-9A-F-]{36}', '', pathlib.Path(human).stem)
                stem = re.sub(r'[^A-Za-z0-9.-]+', '-', stem).strip('-')
                dest = folder / (stem + src.suffix.lower())
                n = 2
                while dest.exists():
                    dest = folder / f'{stem}-{n}{src.suffix.lower()}'; n += 1
                shutil.copy2(src, dest)
                index.append({'test': name, 'file': str(dest.relative_to(out)), 'bytes': dest.stat().st_size})
(out / 'index.json').write_text(json.dumps(index, indent=1))
for item in index: print(item['file'], item['bytes'])
