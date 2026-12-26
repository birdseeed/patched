"""Checks for scripts/compare-release-app.py, with small made-up apps. Run: python3 -I Tests/CompareReleaseChecks.py"""
import json
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / 'scripts/compare-release-app.py'
TEAM = 'ABCDE12345'
PROGRAM = 'Contents/MacOS/Patched'


def signature(certificate, entitlements=b'<plist/>', flags=0x10000, leftover=b'\0' * 32):
    name = b'im.patched.app\0'
    directory = bytearray(96) + name
    struct.pack_into('>IIIIII', directory, 0, 0xFADE0C02, len(directory), 0x20500, flags, 0, 96)
    struct.pack_into('>QI', directory, 80, 1, 0x0D0000)
    parts = [(0, bytes(directory)), (2, struct.pack('>II', 0xFADE0C01, 8 + len(certificate)) + certificate),
             (5, struct.pack('>II', 0xFADE7171, 8 + len(entitlements)) + entitlements),
             (0x10000, struct.pack('>II', 0xFADE0B01, 8 + len(certificate)) + certificate)]
    offset, index, body = 12 + 8 * len(parts), b'', b''
    for slot, part in parts:
        index += struct.pack('>II', slot, offset + len(body))
        body += part
    blob = struct.pack('>III', 0xFADE0CC0, offset + len(body), len(parts)) + index + body
    return blob + leftover


def program(blob, code=b'code' * 64, memory=None):
    linkedit = 256 + len(code)
    size = 16 + len(blob)
    memory = (size + 0x3FFF) // 0x4000 * 0x4000 if memory is None else memory
    commands = struct.pack('<II16sQQQQIIII', 0x19, 72, b'__LINKEDIT', 0, memory, linkedit, size, 1, 1, 0, 0)
    commands += struct.pack('<IIII', 0x1D, 16, linkedit + 16, len(blob))
    header = struct.pack('<IIIIIIII', 0xFEEDFACF, 0x100000C, 0, 2, 2, len(commands), 0, 0)
    return (header + commands).ljust(256, b'\0') + code + b'symbols'.ljust(16, b'\0') + blob


def app(folder, build, team, blob, **options):
    values = {'VERSION': (ROOT / 'VERSION').read_text().strip(), 'BUILD_NUMBER': build, 'RELEASE_TEAM_ID': team}
    template = (ROOT / 'packaging/Info.plist.template').read_text(encoding='utf-8')
    files = {PROGRAM: program(blob, **options), 'Contents/Resources/AppIcon.icns': b'icon',
             'Contents/_CodeSignature/CodeResources': blob[-8:],
             'Contents/Info.plist': re.sub('@([A-Z_]+)@', lambda match: values[match[1]], template).encode()}
    for name, data in files.items():
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        (folder / name).write_bytes(data)
    (folder / PROGRAM).chmod(0o755)
    return folder


# Longer than the real signature, as the linker's is; codesign leaves its end behind.
LINKER_SIGNATURE = signature(b'linker' * 9000, leftover=b'')


def check(name, expected, change=lambda release: None, text='', signed=None, **options):
    with tempfile.TemporaryDirectory() as temporary:
        stage = Path(temporary).resolve()
        # The real certificate makes a longer signature, long enough here to need another page of memory.
        release = app(stage / 'release.app', '361', TEAM, signed or signature(b'certificate' * 2000), **options)
        (release / 'Contents/CodeResources').write_bytes(b'ticket')
        rebuilt = app(stage / 'rebuilt.app', '54', '', signature(b'', flags=0x10002))
        (stage / 'linked').mkdir()
        (stage / 'linked/PatchedApp').write_bytes(program(LINKER_SIGNATURE))
        change(release)
        result = subprocess.run([sys.executable, '-I', SCRIPT, '--source', ROOT, '--linked', stage / 'linked', '--team', TEAM, '--report',
                                 stage / 'report.json', release, rebuilt], capture_output=True, text=True)
        output = result.stdout + result.stderr
        assert result.returncode == expected, f'{name}: exit {result.returncode}\n{output}'
        assert text in output, f'{name}: missing "{text}"\n{output}'
        if expected < 2:
            assert json.loads((stage / 'report.json').read_text())['match'] is (expected == 0), name
    print(f'ok  {name}')


def edit(name, old, new):
    def change(release):
        data = (release / name).read_bytes()
        assert old in data
        (release / name).write_bytes(data.replace(old, new))
    return change


def add(name, data=b'x'):
    def change(release):
        (release / name).parent.mkdir(parents=True, exist_ok=True)
        (release / name).write_bytes(data)
    return change


real = b'certificate' * 2000
length = len(signature(real, leftover=b''))
check('the same app signed with another certificate matches', 0)
check('changed code', 1, code=b'c0de' * 64, text=f'{PROGRAM}: is different')
check('changed resource', 1, edit('Contents/Resources/AppIcon.icns', b'icon', b'ic0n'), 'AppIcon.icns: is different')
check('added file', 1, add('Contents/Resources/extra'), 'extra: only in the release')
check('added file beside the signature', 1, add('Contents/_CodeSignature/extra'), 'only in the release')
check('added folder', 1, lambda release: (release / 'Contents/PlugIns').mkdir(), 'folder is in only one')
check('missing file', 1, lambda release: (release / 'Contents/Resources/AppIcon.icns').unlink(), 'missing from the release')
check('link', 1, lambda release: (release / 'Contents/link').symlink_to('/etc'), 'link or special file')
check('not executable', 1, lambda release: (release / PROGRAM).chmod(0o644), 'only one of the two')
check('other entitlements', 1, signed=signature(real, entitlements=b'<other/>'), text='different permissions')
check('no hardened runtime', 1, signed=signature(real, flags=0), text='different permissions')
check('data hidden after the signature', 1, signed=signature(real, leftover=b'hidden'), text='data after its signature')
check('end of the linker signature left behind', 0, signed=signature(real, leftover=LINKER_SIGNATURE[length:] + b'\0' * 40))
check('changed end of the linker signature', 1, signed=signature(real, leftover=b'x' + LINKER_SIGNATURE[length + 1:]),
      text='data after its signature')
check('data after the program', 1, lambda release: add(PROGRAM, (release / PROGRAM).read_bytes() + b'x')(release), 'outside its signature')
check('odd memory size', 1, memory=0x100000, text='unexpected signature size')
check('another Team ID', 1, edit('Contents/Info.plist', TEAM.encode(), b'ZZZZZ99999'), 'Info.plist: is different')
check('extra Info.plist key', 1, edit('Contents/Info.plist', b'<key>LSUIElement', b'<key>Extra</key><true/><key>LSUIElement'), 'Info.plist: is different')
check('build number that is not a number', 1, edit('Contents/Info.plist', b'<string>361<', b'<string>3 6<'), 'no plain build number')
check('missing app', 2, lambda release: shutil.rmtree(release), 'Could not compare')
print('CompareReleaseChecks: all passed')
