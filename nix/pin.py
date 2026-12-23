#!/usr/bin/env python3
"""Rewrites pins.json, which the flake reads. It needs no Nix.

Usage: pin.py packages
       pin.py zig [<version>]

packages  hashes the Zig packages in zig-pkg/ that build.zig.zon reaches, as
          Nix hashes what `zig build --fetch` puts there. Zig fetches those
          that are missing. Run it after a change to a dependency. It fails
          when the pinned Zig is older than build.zig.zon allows.
zig       pins the newest build of Zig master on ziglang.org, or the one with
          <version>, such as 0.18.0-dev.1936+475c4cee8. It downloads the build.
"""
import base64
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

NIX = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(NIX)
PINS = os.path.join(NIX, 'pins.json')

# A line of `zig build --print-tree`: a name, the hash its manifest pins, and
# the hash of a newer version when the tree holds one, which Zig takes instead.
PACKAGE = re.compile(r'^[|+\- ]*\S+ (\S+)(?: \(selected: (\S+)\))?$', re.M)


def package_hashes():
    """Returns the hashes of the packages in zig-pkg/ that Zig takes, the lazy
    ones included, after it fetched those that were missing."""
    for option in ('--fetch', '--print-tree'):
        result = subprocess.run(['zig', 'build', option], cwd=ROOT, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, encoding='utf-8')
        if result.returncode != 0:
            sys.exit(f'pin.py: zig build {option} failed:\n{result.stdout}')
    hashes = {selected or pinned for pinned, selected in PACKAGE.findall(result.stdout)}
    # A package that lies in a folder of another has no hash of its own.
    return {h for h in hashes if not h.startswith('P-P-')}


def order(version):
    """Returns a key that sorts Zig versions, a release after its dev builds."""
    release, _, build = version.partition('+')[0].partition('-dev.')
    return [int(n) for n in release.split('.')], int(build) if build else float('inf')


def minimum_zig():
    with open(os.path.join(ROOT, 'build.zig.zon'), encoding='utf-8') as f:
        return re.search(r'^ *\.minimum_zig_version = "([^"]+)"', f.read(), re.M)[1]


def write_string(archive, data):
    archive.update(len(data).to_bytes(8, 'little') + data + bytes(-len(data) % 8))


def holds_file(directory):
    with os.scandir(directory) as entries:
        return any(not e.is_dir(follow_symlinks=False) or holds_file(e.path) for e in entries)


def write_node(archive, path, names=None):
    """Writes the file at `path` as the Nix Archive format does.

    It leaves out empty directories and which files are executable, as
    package.nix does. Zig's hash of a package covers neither, and a package
    that Zig takes from its cache has lost both. `names` limits the entries of
    a directory.
    """
    def token(*strings):
        for s in strings:
            write_string(archive, s.encode())

    mode = os.lstat(path).st_mode
    token('(', 'type')
    if stat.S_ISLNK(mode):
        token('symlink', 'target')
        write_string(archive, os.fsencode(os.readlink(path)))
    elif stat.S_ISDIR(mode):
        token('directory')
        for name in sorted(os.listdir(path) if names is None else names, key=os.fsencode):
            child = os.path.join(path, name)
            if stat.S_ISDIR(os.lstat(child).st_mode) and not holds_file(child):
                continue
            token('entry', '(', 'name')
            write_string(archive, os.fsencode(name))
            token('node')
            write_node(archive, child)
            token(')')
    else:
        token('regular', 'contents')
        with open(path, 'rb') as f:
            write_string(archive, f.read())
    token(')')


def sri(digest):
    return 'sha256-' + base64.b64encode(digest.digest()).decode()


def pin_packages():
    with open(PINS, encoding='utf-8') as f:
        pinned = json.load(f)['zig']['version']
    if order(pinned) < order(minimum_zig()):
        sys.exit(f'pin.py: build.zig.zon needs Zig {minimum_zig()} or newer, and pins.json has {pinned}.\n'
                 'Run `pin.py zig` to pin the newest build of Zig master.')
    packages = os.path.join(ROOT, 'zig-pkg')
    hashes = package_hashes()
    if not hashes:
        sys.exit('pin.py: build.zig.zon pins no package')
    archive = hashlib.sha256()
    write_string(archive, b'nix-archive-1')
    write_node(archive, packages, hashes)
    write_pin('packages', sri(archive))
    print(f'pin.py: {len(hashes)} packages, {sri(archive)}')


def newest_zig():
    with urllib.request.urlopen('https://ziglang.org/download/index.json') as response:
        return json.load(response)['master']['version']


def pin_zig(version):
    if order(version) < order(minimum_zig()):
        sys.exit(f'pin.py: build.zig.zon needs Zig {minimum_zig()} or newer, and this is {version}.\n'
                 'ziglang.org may not have a build that new yet.')
    url = 'https://ziglang.org/builds/zig-x86_64-linux-' + urllib.parse.quote(version) + '.tar.xz'
    digest = hashlib.sha256()
    try:
        with urllib.request.urlopen(url) as response:
            while chunk := response.read(1 << 20):
                digest.update(chunk)
    except urllib.error.URLError as err:
        sys.exit(f'pin.py: {url}: {err}')
    write_pin('zig', {'hash': sri(digest), 'version': version})
    print(f'pin.py: Zig {version}, {sri(digest)}')


def write_pin(key, value):
    with open(PINS, encoding='utf-8') as f:
        pins = json.load(f)
    pins[key] = value
    with open(PINS, 'w', encoding='utf-8') as f:
        json.dump(pins, f, indent=2, sort_keys=True)
        f.write('\n')


def main():
    match sys.argv[1:]:
        case ['packages']:
            pin_packages()
        case ['zig']:
            pin_zig(newest_zig())
        case ['zig', version]:
            pin_zig(version)
        case _:
            sys.exit(__doc__)


main()
