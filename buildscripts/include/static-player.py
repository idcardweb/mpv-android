#!/usr/bin/env python3
"""Link and verify the ARM JNI bundle; fail closed on external dependencies."""
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

SONAME = 'libfongmi_player.so'
JNI_PREFIX = 'Java_is_xyz_mpv_MPVLib_'
SYSTEM = frozenset('c m dl log android jnigraphics mediandk z EGL GLESv2 OpenSLES'.split())
FFMPEG = 'avdevice avfilter avformat avcodec swresample swscale avutil'.split()
JNI_SOURCES = 'main stream render request log jni_utils property event audio_pcm thumbnail'.split()
ABIS = (
    ('armv7l', 'armeabi-v7a', 'armv7a-linux-androideabi23', 'ELF32', 'ARM'),
    ('arm64', 'arm64-v8a', 'aarch64-linux-android23', 'ELF64', 'AArch64'),
)


def capture(args, env=None):
    return subprocess.check_output([str(arg) for arg in args], text=True, env=env)


def run(args):
    print(shlex.join(map(str, args)), flush=True)
    subprocess.run(args, check=True)


def expected_exports(kotlin):
    names = re.findall(r'^\s*external fun (\w+)\s*\(', kotlin, re.M)
    if len(names) != 28 or len(set(names)) != 28:
        raise ValueError('JNI declarations changed; review the FongMi JNI contract')
    if re.findall(r'System\.loadLibrary\(([^\r\n]+?)\)', kotlin) != ['"fongmi_player"']:
        raise ValueError('Static Kotlin bridge must load fongmi_player only')
    return {JNI_PREFIX + name for name in names}


def pkg_flags(prefix):
    # pkg-config has already expanded variables and recursively resolved Libs.private.
    env = os.environ.copy()
    env.pop('PKG_CONFIG_PATH', None)
    env['PKG_CONFIG_SYSROOT_DIR'] = str(prefix)
    env['PKG_CONFIG_LIBDIR'] = str(prefix / 'lib/pkgconfig')
    packages = ['mpv', 'iconv', *['lib' + lib for lib in FFMPEG]]
    for package in packages:
        pc = prefix / 'lib/pkgconfig' / (package + '.pc')
        if not pc.is_file():
            raise ValueError(f'Missing pkg-config file: {pc}')
    tokens = shlex.split(capture(['pkg-config', '--static', '--libs', *packages], env=env))
    # mpv.pc does not list the separately installed mpv-motion archive.
    tokens.append("-lmpv-motion")
    return tokens

def toolchain_resource_dirs(toolchain):
    toolchain = Path(toolchain).resolve()
    root = toolchain.parent / 'lib/clang'
    versions = sorted(root.iterdir()) if root.is_dir() else []
    return {(version / 'lib').resolve() for version in versions}

def link_inputs(prefix, flags, toolchain, arch):
    root = prefix.resolve(strict=True)
    libdir = (root / 'lib').resolve()
    resource_dirs = toolchain_resource_dirs(toolchain)
    archives, system = [], set()

    def add_ndk_runtime(name):
        matches = sorted(p.resolve() for d in resource_dirs for p in d.rglob(name) if p.is_file())
        if not matches:
            raise ValueError(f'Missing NDK compiler runtime archive: {name}')
        archive = matches[0]
        with archive.open('rb') as stream:
            if stream.read(8) != b'!<arch>\n':
                raise ValueError(f'Invalid NDK runtime archive: {archive}')
        if archive not in archives:
            archives.append(archive)

    def map_runner(path):
        text = str(path)
        marker = '/buildscripts/prefix/'
        if marker not in text:
            return Path(path).resolve()
        suffix = text.split(marker, 1)[1]
        return (Path.cwd() / 'buildscripts/prefix' / suffix).resolve()

    def add_prefix_archive(path):
        archive = Path(path).resolve(strict=True)
        if not archive.is_relative_to(libdir) or archive.suffix != '.a':
            raise ValueError(f'Archive outside Android prefix: {path}')
        with archive.open('rb') as stream:
            if stream.read(8) != b'!<arch>\n':
                raise ValueError(f'Not a normal static archive: {path}')
        if archive not in archives:
            archives.append(archive)

    system_paths = {'android','jnigraphics','mediandk','EGL','GLESv2','OpenSLES','log','c','m','dl','z'}
    for flag in flags:
        if flag.startswith('-L'):
            raw = flag[2:]
            candidate = map_runner(raw) if '/buildscripts/prefix/' in raw else Path(raw).resolve()
            if not candidate.is_relative_to(libdir):
                raise ValueError(f'Unexpected pkg-config search directory outside prefix: {flag}')
        elif flag in ('-pthread','-lpthread','-lrt','-lc++','-lc++_shared','-lc++_static','-lc++abi','-lstdc++'):
            continue
        elif flag == '-framework' or flag.startswith('-Wl,'):
            raise ValueError(f'Unsupported pkg-config linker flag: {flag}')
        elif flag.startswith('-l:'):
            name = flag[3:]
            if name in ('libatomic.a','libunwind.a'):
                add_ndk_runtime(name)
            else:
                add_prefix_archive(libdir / name)
        elif flag.startswith('-l'):
            name = flag[2:]
            if name in ('atomic','unwind'):
                add_ndk_runtime('lib' + name + '.a')
            elif name == 'vulkan':
                continue
            elif name in system_paths or name in SYSTEM:
                system.add(name)
            elif re.fullmatch(r'[A-Za-z0-9_+.-]+', name):
                add_prefix_archive(libdir / ('lib' + name + '.a'))
            else:
                raise ValueError(f'Unexpected pkg-config library: {flag}')
        elif flag.startswith('/') and flag.endswith(('.a','.so')):
            candidate = map_runner(flag) if '/buildscripts/prefix/' in flag else Path(flag).resolve()
            if candidate.is_relative_to(libdir):
                add_prefix_archive(candidate)
            elif candidate.name in ('libatomic.a','libunwind.a') and any(candidate.is_relative_to(d) for d in resource_dirs):
                add_ndk_runtime(candidate.name)
            else:
                ndk_bin = Path(toolchain).resolve()
                sysroot = (ndk_bin.parent / 'sysroot/usr/lib' / ('arm-linux-androideabi' if arch == 'armv7l' else 'aarch64-linux-android') / '23').resolve()
                # If sysroot absolute path has been prefixed by the repository root by pkgconf, peel only that exact prefix.
                text = str(flag)
                marker = '/buildscripts/prefix/'
                fixed = None
                if marker in text:
                    tail = text.split(marker,1)[1]
                    parts = tail.split('/')
                    if len(parts) >= 2 and parts[0] in ('armv7l','arm64'):
                        suffix = '/' + '/'.join(parts[1:])
                        if '/sysroot/usr/lib/' in suffix:
                            fixed = Path(ndk_bin.parent / suffix.lstrip('/')).resolve()
                probe = fixed or candidate
                if not probe.is_relative_to(sysroot):
                    raise ValueError(f'Absolute library is outside selected Android API 23 sysroot: {flag}')
                base = probe.name
                if not base.startswith('lib') or not base.endswith(('.so','.a')):
                    raise ValueError(f'Unexpected absolute system library: {flag}')
                name = base[3:].rsplit('.',1)[0]
                if name not in SYSTEM:
                    raise ValueError(f'Unexpected absolute system library: {flag}')
                system.add(name)
        else:
            raise ValueError(f'Unsupported pkg-config linker flag: {flag}')

    for name in ('mpv','mpv-motion','placebo','shaderc','ass','lua','iconv','charset','arcdav3a','ear','bz2','lzma','zstd','archive', *FFMPEG):
        candidate = libdir / ('lib' + name + '.a')
        if candidate.is_file():
            add_prefix_archive(candidate)
    required = {'libmpv.a','libmpv-motion.a','libplacebo.a','libshaderc.a','libass.a','liblua.a',
                'libiconv.a','libcharset.a','libarcdav3a.a','libear.a','libbz2.a','liblzma.a','libzstd.a','libarchive.a',
                *['lib' + lib + '.a' for lib in FFMPEG]}
    missing = required - {p.name for p in archives}
    if missing:
        raise ValueError(f'Incomplete static dependency list: {sorted(missing)}')
    return archives, system

def verify(readelf, path, elfclass, machine, exports):
    header = capture([readelf, '-hW', path])
    if not all(re.search(p, header, re.M) for p in (
        rf'^\s*Class:\s+{elfclass}\s*$', rf'^\s*Machine:\s+{machine}\s*$',
        r'^\s*Type:\s+DYN\b', r'^\s*Data:.*little endian')):
        raise ValueError(f'Wrong ELF type/ABI: {path}')
    dynamic = capture([readelf, '-dW', path])
    soname = re.findall(r'\(SONAME\).*\[([^]]+)\]', dynamic)
    needed = set(re.findall(r'\(NEEDED\).*\[([^]]+)\]', dynamic))
    if soname != [SONAME] or needed - {f'lib{name}.so' for name in SYSTEM} or not needed:
        raise ValueError(f'Unexpected SONAME/DT_NEEDED: {soname}, {sorted(needed)}')
    if re.search(r'TEXTREL|\((?:RPATH|RUNPATH)\)', dynamic):
        raise ValueError(f'Text relocation or runtime search path in {path}')
    programs = capture([readelf, '-lW', path])
    loads = [line.split() for line in programs.splitlines() if line.lstrip().startswith('LOAD ')]
    if not loads or any(int(f[-1], 16) < 16384 or (int(f[1], 16) - int(f[2], 16)) % 16384 for f in loads):
        raise ValueError(f'Invalid 16 KiB PT_LOAD alignment: {path}')
    symbols = capture([readelf, '--dyn-syms', '-W', path])
    defined, imported = set(), set()
    for line in symbols.splitlines():
        fields = line.split()
        if len(fields) < 8 or not re.fullmatch(r'\d+:', fields[0]):
            continue
        name = fields[7].split('@', 1)[0]
        if fields[6] == 'UND':
            imported.add(name)
        elif fields[4] in ('GLOBAL', 'WEAK', 'UNIQUE') and fields[5] in ('DEFAULT', 'PROTECTED'):
            defined.add(name)
    if defined != exports:
        raise ValueError(f'JNI exports mismatch: missing={sorted(exports-defined)}, extra={sorted(defined-exports)}')
    private = {n for n in imported if re.match(r'^(mpv_|av_|avcodec_|avformat_|avutil_|avfilter_|avio_|sws_|swr_|pl_|ass_|lua_|_Z|__cxa_throw)', n)}
    if private:
        raise ValueError(f'Unresolved application-side symbols: {sorted(private)}')
    return header + dynamic + programs + symbols


def main(toolchain, out):
    kotlin_path = Path('app/src/main/java/is/xyz/mpv/MPVLib.kt')
    template = Path('buildscripts/static-player/MPVLib.kt')
    old = kotlin_path.read_text(encoding='utf-8')
    start, end = old.index('    init {'), old.index('    interface Stream', old.index('    init {'))
    static_kotlin = old[:start] + '    init {\n        System.loadLibrary("fongmi_player")\n    }\n' + old[end:]
    if template.read_text(encoding='utf-8') != static_kotlin:
        raise ValueError('Static Kotlin bridge is out of sync with the fork')
    exports = expected_exports(static_kotlin)
    version_map = out / 'jni-exports.map'
    version_map.write_text('{\n global:\n' + ''.join(f'  {s};\n' for s in sorted(exports)) + ' local: *;\n};\n')
    source_dir = Path('app/src/main/jni')
    reports = out / 'reports'
    reports.mkdir()
    for arch, abi, triple, elfclass, machine in ABIS:
        prefix = Path('buildscripts/prefix', arch).resolve(strict=True)
        flags = pkg_flags(prefix)
        archives, system = link_inputs(prefix, flags, toolchain, arch)
        build = Path('buildscripts/deps/mpv', '_build_' + arch)
        config = (build / 'config.h').read_text()
        for feature in ('VULKAN', 'DOVI_METADATA_P81', 'LIBASS', 'LIBPLACEBO', 'LUA', 'LIBBLURAY'):
            if not re.search(rf'^#define HAVE_{feature}\s+1\s*$', config, re.M):
                raise ValueError(f'{arch}: missing mpv feature {feature}')
        abi_out = out / 'jniLibs' / abi
        abi_out.mkdir(parents=True)
        output = abi_out / SONAME
        command = [Path(toolchain) / (triple + '-clang++'), '-shared', '-fPIC', '-O2', '-Werror',
                   '-std=c++20', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections',
                   '-DFONGMI_STATIC_PLAYER=1', '-static-libstdc++', '-I' + str(prefix / 'include'),
                   '-Wl,-soname,' + SONAME, '-Wl,--version-script,' + str(version_map),
                   '-Wl,--no-undefined,--no-undefined-version,--gc-sections,--as-needed',
                   '-Wl,-Bsymbolic,-z,text,-z,max-page-size=16384', '-o', output,
                   *[source_dir / (name + '.cpp') for name in JNI_SOURCES],
                   '-Wl,--start-group', *archives, '-Wl,--end-group',
                   *['-l' + name for name in sorted(system | {'log', 'dl', 'jnigraphics'})]]
        (reports / (abi + '-link.txt')).write_text(shlex.join(map(str, command)) + '\n')
        run(command)
        run([Path(toolchain) / 'llvm-strip', '--strip-unneeded', output])
        (reports / (abi + '-elf.txt')).write_text(verify(Path(toolchain) / 'llvm-readelf', output, elfclass, machine, exports))
    target = out / kotlin_path
    target.parent.mkdir(parents=True)
    target.write_text(static_kotlin, encoding='utf-8')


if __name__ == '__main__':
    try:
        main(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f'Static player build failed: {exc}')