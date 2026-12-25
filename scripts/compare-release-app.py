"""Compare a published Patched.app with one rebuilt from source. Used by check-release.sh.

Usage: python3 -I compare-release-app.py --source DIR --linked DIR --team TEAMID [--report FILE] RELEASE.app REBUILT.app

Every file must be byte-for-byte the same, apart from what only the developer's signing certificate and Apple's
notarisation can produce:
- In each program: the code signature itself, and the three size fields that say how long it is. What the signature
  says about the program (identifier, flags, hardened runtime, entitlements, launch constraints) must still match.
  codesign writes over the longer signature the linker made and can leave the end of it behind; that must be exactly
  what the linker wrote in the rebuilt program (--linked, the folder the source built into), or zeros.
- Contents/_CodeSignature/CodeResources (the signature's list of the files compared here) and Contents/CodeResources
  (the notarisation ticket).
- Info.plist, which must be exactly packaging/Info.plist.template filled in with the source's VERSION, the Team ID
  and a build number. The build number is the only value taken from the release itself.
Exit 0: match. Exit 1: they differ. Exit 2: could not compare. Reads only; needs no macOS tools.
"""
import argparse
import hashlib
import json
import plistlib
import re
import struct
import sys
from pathlib import Path

SIGNING_FILES = {'Contents/_CodeSignature/CodeResources', 'Contents/CodeResources'}
# Each program in the app, and the name the build gives it.
LINKED = {'Contents/MacOS/Patched': 'PatchedApp', 'Contents/MacOS/PatchedHelper': 'PatchedHelper',
          'Contents/Helpers/patched': 'patched'}
SIGNING_FOLDERS = {'Contents/_CodeSignature'}
INFO = 'Contents/Info.plist'
MACHO_64 = 0xFEEDFACF
FAT = (0xCAFEBABE, 0xCAFEBABF)
LC_SEGMENT_64, LC_CODE_SIGNATURE = 0x19, 0x1D
PAGE = 0x4000
ADHOC = 0x2
# Parts of a signature that differ with the certificate: code directories, requirements and the certificate chain.
CODE_DIRECTORIES = {0, *range(0x1000, 0x1005)}
CERTIFICATE_SLOTS = {2, 0x10000}


class Unreadable(Exception):
    pass


class Differs(Exception):
    pass


def is_program(data):
    return len(data) >= 4 and (struct.unpack('<I', data[:4])[0] == MACHO_64 or struct.unpack('>I', data[:4])[0] in FAT)


def split_program(data):
    """The program with its signature removed and the signature's sizes zeroed, and the signature."""
    if struct.unpack('<I', data[:4])[0] != MACHO_64:
        raise Unreadable('universal programs are not supported')
    count, commands_size = struct.unpack_from('<II', data, 16)
    offset, end = 32, 32 + commands_size
    signature = linkedit = None
    for _ in range(count):
        command, size = struct.unpack_from('<II', data, offset)
        if size < 8 or offset + size > end:
            raise Unreadable('damaged load commands')
        if command == LC_CODE_SIGNATURE:
            if signature:
                raise Differs('has two signatures')
            signature = (offset, *struct.unpack_from('<II', data, offset + 8))
        elif command == LC_SEGMENT_64 and data[offset + 8:offset + 24].rstrip(b'\0') == b'__LINKEDIT':
            linkedit = (offset, *struct.unpack_from('<QQQQ', data, offset + 24))
        offset += size
    if not signature or not linkedit:
        raise Differs('is not signed')
    signature_command, start, length = signature
    segment, _, memory_size, file_start, file_size = linkedit
    # Nothing may hide after the signature, or in the sizes that are set aside below.
    if start + length != len(data) or file_start + file_size != len(data) or start < file_start:
        raise Differs('has data outside its signature')
    if memory_size != (file_size + PAGE - 1) // PAGE * PAGE:
        raise Differs('has an unexpected signature size in memory')
    program = bytearray(data[:start])
    struct.pack_into('<I', program, signature_command + 12, 0)
    struct.pack_into('<Q', program, segment + 32, 0)
    struct.pack_into('<Q', program, segment + 48, 0)
    return bytes(program), data[start:]


def signature_claims(blob, linker_signature):
    """What a signature says about its program, leaving out what depends on the certificate."""
    magic, length, count = struct.unpack_from('>III', blob, 0)
    if magic != 0xFADE0CC0 or length > len(blob):
        raise Unreadable('damaged signature')
    leftover = blob[length:]
    if leftover.strip(b'\0') and leftover != linker_signature[length:len(blob)].ljust(len(leftover), b'\0'):
        raise Differs('has data after its signature')
    directories, others = set(), {}
    for index in range(count):
        slot, offset = struct.unpack_from('>II', blob, 12 + index * 8)
        part = blob[offset:offset + struct.unpack_from('>I', blob, offset + 4)[0]]
        if slot in CODE_DIRECTORIES:
            version, flags = struct.unpack_from('>II', part, 8)
            identifier_offset = struct.unpack_from('>I', part, 20)[0]
            identifier = part[identifier_offset:part.index(b'\0', identifier_offset)].decode()
            segment_flags = struct.unpack_from('>Q', part, 80)[0] if version >= 0x20400 else 0
            runtime = struct.unpack_from('>I', part, 88)[0] if version >= 0x20500 else 0
            directories.add((identifier, flags & ~ADHOC, segment_flags, runtime))
        elif slot not in CERTIFICATE_SLOTS:
            others[slot] = part
    return directories, others


def contents(app):
    if app.is_symlink() or not app.is_dir():
        raise Unreadable(f'{app} is not an app')
    files, folders = {}, set()
    for path in app.rglob('*'):
        name = path.relative_to(app).as_posix()
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            raise Differs(f'{name} is a link or special file')
        if path.is_dir():
            folders.add(name)
        else:
            files[name] = path
    return files, folders


def expected_info(source, team, release_info):
    build = plistlib.loads(release_info).get('CFBundleVersion')
    if not isinstance(build, str) or not re.fullmatch(r'[0-9]{1,9}', build):
        raise Differs('Info.plist has no plain build number')
    values = {'VERSION': (source / 'VERSION').read_text().strip(), 'BUILD_NUMBER': build, 'RELEASE_TEAM_ID': team}
    template = (source / 'packaging/Info.plist.template').read_text(encoding='utf-8')
    return re.sub('@([A-Z_]+)@', lambda match: values[match[1]], template).encode(), build


def compare(release, rebuilt, source, linked, team):
    problems, checked, build = [], [], None
    (release_files, release_folders), (rebuilt_files, rebuilt_folders) = contents(release), contents(rebuilt)
    for name in sorted((release_files.keys() - rebuilt_files.keys()) - SIGNING_FILES):
        problems.append(f'{name}: only in the release')
    for name in sorted((rebuilt_files.keys() - release_files.keys()) - SIGNING_FILES):
        problems.append(f'{name}: missing from the release')
    for name in sorted((release_folders ^ rebuilt_folders) - SIGNING_FOLDERS):
        problems.append(f'{name}: folder is in only one of the two')
    for name in sorted((release_files.keys() & rebuilt_files.keys()) - SIGNING_FILES):
        ours, theirs = release_files[name].read_bytes(), rebuilt_files[name].read_bytes()
        kind = 'identical'
        try:
            if (release_files[name].stat().st_mode & 0o111 != 0) != (rebuilt_files[name].stat().st_mode & 0o111 != 0):
                raise Differs('can be run as a program in only one of the two')
            if name == INFO:
                theirs, build = expected_info(source, team, ours)
                kind = 'filled in from the template'
            elif is_program(ours) and is_program(theirs):
                (ours, our_signature), (theirs, their_signature) = split_program(ours), split_program(theirs)
                if ours != theirs:
                    raise Differs('is different')
                if name not in LINKED:
                    raise Unreadable(f'{name} is a program this check does not know')
                linker_signature = split_program((linked / LINKED[name]).read_bytes())[1]
                if signature_claims(our_signature, linker_signature) != signature_claims(their_signature, linker_signature):
                    raise Differs('is signed with different permissions or options')
                kind = 'identical apart from the signature'
            if ours != theirs:
                raise Differs('is different')
        except Differs as problem:
            problems.append(f'{name}: {problem}')
            continue
        checked.append({'file': name, 'result': kind, 'sha256': hashlib.sha256(ours).hexdigest()})
    return problems, checked, build


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--linked', type=Path, required=True)
    parser.add_argument('--team', required=True)
    parser.add_argument('--report', type=Path)
    parser.add_argument('release', type=Path)
    parser.add_argument('rebuilt', type=Path)
    options = parser.parse_args()
    try:
        problems, checked, build = compare(options.release, options.rebuilt, options.source, options.linked,
                                           options.team)
    except Differs as problem:
        problems, checked, build = [str(problem)], [], None
    except (Unreadable, OSError, ValueError, KeyError, struct.error) as problem:
        print(f'Could not compare: {problem}', file=sys.stderr)
        return 2
    for entry in checked:
        print(f"  same       {entry['file']} ({entry['result']})")
    for problem in problems:
        print(f'  DIFFERENT  {problem}')
    if options.report:
        options.report.write_text(json.dumps({'match': not problems, 'buildNumber': build, 'files': checked,
                                              'differences': problems}, indent=2) + '\n')
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
