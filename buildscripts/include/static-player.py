#!/usr/bin/env python3
"""Link and verify the ARM JNI bundle; never consume an app-side shared library."""
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

SONAME = 'libfongmi_player.so'
JNI_PREFIX = 'Java_is_xyz_mpv_MPVLib_'
SYSTEM = frozenset('c m dl log android jnigraphics mediandk z EGL GLESv2 OpenSLES vulkan'.split())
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
    env = os.environ.copy()
    env.pop('PKG_CONFIG_PATH', None)
    env['PKG_CONFIG_SYSROOT_DIR'] = str(prefix)
    env['PKG_CONFIG_LIBDIR'] = str(prefix / 'lib/pkgconfig')
    packages = ['mpv', 'iconv', *['lib' + lib for lib in FFMPEG]]
    # Meson emits only the public link line for libmpv.a. Parse its complete
    # generated .pc metadata (including the fork's static dependencies) instead.
    tokens = shlex.split(capture(['pkg-config', '--static', '--libs-only-other', *packages], env=env))
    for package in packages:
        pc = prefix / 'lib/pkgconfig' / (package + '.pc')
        if not pc.is_file():
            raise ValueError(f'Missing pkg-config file: {pc}')
        for line in pc.read_text(encoding='utf-8').splitlines():
            if not line.startswith(('Libs:', 'Libs.private:')):
                continue
            for token in shlex.split(line.split(':', 1)[1]):
                if token not in tokens:
                    tokens.append(token)
    return tokens


def link_inputs(prefix, flags):
    """Convert every app -l flag to an explicit archive; reject unsafe fallbacks."""
    root = prefix.resolve(strict=True)
    libdir = root / 'lib'
    archives, system = [], set()

    def add_archive(path):
        archive = path.resolve(strict=True)
        if not archive.is_relative_to(libdir) or archive.suffix != '.a':
            raise ValueError(f'Not an Android prefix archive: {path}')
        with archive.open('rb') as stream:
            if stream.read(8) != b'!<arch>\n':
                raise ValueError(f'Not a normal static archive: {path}')
        if archive not in archives:
            archives.append(archive)

    for flag in flags:
        if flag.startswith('-L'):
            directory = flag[2:].replace('${prefix}', str(root)).replace('${libdir}', str(libdir))
            if Path(directory).resolve() != libdir:
                raise ValueError(f'Unexpected pkg-config search directory: {flag}')
        elif flag in ('-pthread', '-lpthread', '-lrt', '-lc++', '-lstdc++', '-lc++_static',
                      '-lc++_shared', '-lc++abi', '-lunwind'):
            # bionic supplies pthread/rt. The NDK driver supplies its static C++
            # runtime and unwinder. arcdav3a.pc explicitly carries -lc++_shared;
            # FFmpeg uses that for its configure probe, not the final link.
            continue
        elif flag == '-framework' or flag.startswith('-Wl,'):
            # Reject Apple frameworks and raw linker flags instead of accidentally
            # omitting a non-system dependency on Android.
            raise ValueError(f'Unsupported or unexpected linker flag: {flag}')
        elif flag.startswith('-l'):
            name = flag[2:]
            if name in SYSTEM or name == 'atomic':
                system.add(name)
            elif name.startswith(':') and name.endswith('.a'):
                add_archive(libdir / name[1:])
            elif re.fullmatch(r'[A-Za-z0-9_+.-]+', name):
                add_archive(libdir / ('lib' + name + '.a'))
            else:
                raise ValueError(f'Unexpected pkg-config library: {flag}')
        elif flag.startswith('/') and flag.endswith('.a'):
            add_archive(Path(flag))
        else:
            raise ValueError(f'Unsupported pkg-config linker flag: {flag}')
    required = {'libmpv.a', 'libmpv-motion.a', 'libplacebo.a', 'libshaderc.a', 'libass.a', 'liblua.a',
                'libiconv.a', 'libcharset.a', 'libarcdav3a.a', 'libear.a',
                'libbz2.a', 'liblzma.a', 'libzstd.a', 'libarchive.a',
                *['lib' + lib + '.a' for lib in FFMPEG]}
    missing = required - {p.name for p in archives}
    if missing:
        raise ValueError(f'Incomplete static dependency list: {sorted(missing)}')
    return archives, system


def verify(readelf, path, elfclass, machine, exports):
    header = capture([readelf, '-hW', path])
    if not all(re.search(pattern, header, re.M) for pattern in (
        rf'^\s*Class:\s+{elfclass}\s*$', rf'^\s*Machine:\s+{machine}\s*$',
        r'^\s*Type:\s+DYN\b', r'^\s*Data:.*little endian',
    )):
        raise ValueError(f'Wrong ELF type or ABI: {path}')
    dynamic = capture([readelf, '-dW', path])
    soname = re.findall(r'\(SONAME\).*\[([^]]+)\]', dynamic)
    needed = set(re.findall(r'\(NEEDED\).*\[([^]]+)\]', dynamic))
    unexpected = needed - {f'lib{name}.so' for name in SYSTEM}
    if soname != [SONAME] or unexpected or not needed:
        raise ValueError(f'Unexpected SONAME/DT_NEEDED: {soname}, {sorted(needed)}')
    if re.search(r'TEXTREL|\((?:RPATH|RUNPATH)\)', dynamic):
        raise ValueError(f'Text relocation or runtime search path in {path}')
    programs = capture([readelf, '-lW', path])
    loads = [line.split() for line in programs.splitlines() if line.lstrip().startswith('LOAD ')]
    if not loads or any(int(p[-1], 16) < 16384 or
                        (int(p[1], 16) - int(p[2], 16)) % 16384 for p in loads):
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
        raise ValueError(f'JNI exports mismatch: missing={sorted(exports - defined)}, extra={sorted(defined - exports)}')
    private_imports = {name for name in imported
                       if re.match(r'^(mpv_|av_|avcodec_|avformat_|avutil_|avfilter_|avio_|sws_|swr_|'
                                   r'pl_|ass_|lua_|_Z|__cxa_throw)', name)}
    if private_imports:
        raise ValueError(f'Still importing application-side symbols: {sorted(private_imports)}')
    return header + dynamic + programs + symbols


def main(toolchain, out):
    kotlin_path = Path('app/src/main/java/is/xyz/mpv/MPVLib.kt')
    template = Path('buildscripts/static-player/MPVLib.kt')
    old = kotlin_path.read_text(encoding='utf-8')
    start = old.index('    init {')
    boundary = old.index('    interface Stream', start)
    static_kotlin = old[:start] + '    init {\n        System.loadLibrary("fongmi_player")\n    }\n' + old[boundary:]
    if template.read_text(encoding='utf-8') != static_kotlin:
        raise ValueError('Static Kotlin bridge is out of sync with the fork; review the JNI contract')
    exports = expected_exports(static_kotlin)
    version_map = out / 'jni-exports.map'
    version_map.write_text('{\n  global:\n' + ''.join(f'    {s};\n' for s in sorted(exports)) + '  local: *;\n};\n')
    source_dir = Path('app/src/main/jni')
    reports = out / 'reports'
    reports.mkdir()
    for arch, abi, triple, elfclass, machine in ABIS:
        prefix = Path('buildscripts/prefix', arch).resolve(strict=True)
        flags = pkg_flags(prefix)
        archives, system = link_inputs(prefix, flags)
        build = Path('buildscripts/deps/mpv', '_build_' + arch)
        config = (build / 'config.h').read_text()
        for feature in ('VULKAN', 'DOVI_METADATA_P81', 'LIBASS', 'LIBPLACEBO', 'LUA', 'LIBBLURAY'):
            if not re.search(rf'^#define HAVE_{feature}\s+1\s*$', config, re.M):
                raise ValueError(f'{arch}: expected mpv feature is missing: {feature}')
        abi_out = out / 'jniLibs' / abi
        abi_out.mkdir(parents=True)
        output = abi_out / SONAME
        command = [toolchain / (triple + '-clang++'), '-shared', '-fPIC', '-O2', '-Werror',
                   '-std=c++20', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections',
                   '-DFONGMI_STATIC_PLAYER=1', '-static-libstdc++', '-I' + str(prefix / 'include'),
                   '-Wl,-soname,' + SONAME, '-Wl,--version-script,' + str(version_map),
                   '-Wl,--no-undefined,--no-undefined-version,--gc-sections,--as-needed',
                   '-Wl,-Bsymbolic,-z,text,-z,max-page-size=16384', '-o', output,
                   *[source_dir / (name + '.cpp') for name in JNI_SOURCES],
                   '-Wl,--start-group', *archives, '-Wl,--whole-archive', str(prefix / 'lib/libmpv-motion.a'), '-Wl,--no-whole-archive', '-Wl,--end-group',
                   *['-l' + name for name in sorted(system | {'log', 'dl', 'jnigraphics'})]]
        (reports / (abi + '-link.txt')).write_text(shlex.join(map(str, command)) + '\n')
        run(command)
        run([toolchain / 'llvm-strip', '--strip-unneeded', output])
        report = verify(toolchain / 'llvm-readelf', output, elfclass, machine, exports)
        (reports / (abi + '-elf.txt')).write_text(report)
    target = out / kotlin_path
    target.parent.mkdir(parents=True)
    target.write_text(static_kotlin, encoding='utf-8')


if __name__ == '__main__':
    try:
        main(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f'Static player build failed: {exc}')