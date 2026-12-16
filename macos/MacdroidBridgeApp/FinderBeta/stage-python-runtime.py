"""Stage a small arm64 CPython runtime from a verified PSF framework."""
import argparse
from pathlib import Path
import shutil
import subprocess
from zipfile import ZipFile, ZipInfo

ARCH = 'arm64'
SYSTEM = ('/usr/lib/', '/System/Library/')
# These C modules cover the bundled WebDAV service and its standard library.
# SSL, Tk, site-packages, pip, and framework-bundled third-party dylibs stay out.
EXTENSIONS = (
    '_bisect', '_blake2', '_contextvars', '_datetime', '_heapq', '_json',
    '_md5', '_opcode', '_posixsubprocess', '_queue', '_random', '_sha1', '_sha2', '_sha3',
    '_socket', '_sqlite3', '_struct', '_uuid', 'array', 'binascii', 'math', 'select', 'unicodedata', 'zlib',
)
OMIT_TOP = {'config-3.13-darwin','ensurepip','idlelib','lib-dynload','site-packages',
            'test','tkinter','turtledemo','venv'}

def tool(name, *args, output=False):
    command = ['/usr/bin/'+name,*(str(arg) for arg in args)]
    result = subprocess.run(command,check=True,text=True,capture_output=output)
    return result.stdout if output else None

def dependencies(binary):
    lines = tool('otool','-arch',ARCH,'-L',binary,output=True).splitlines()[1:]
    return [line.split()[0] for line in lines if line.strip()]

def thin(src,dst):
    tool('lipo','-thin',ARCH,src,'-output',dst)
    tool('strip', '-S', dst)
    dst.chmod(0o700)

def seal(binary):
    tool('codesign','--force','--sign','-','--timestamp=none',binary)
    tool('codesign','--verify','--strict',binary)

def stage(framework, output, *, upload_trial=False):
    version = framework.name
    if version not in ('3.13', '3.14'):
        raise ValueError('Expected a supported CPython framework')
    abi = version.replace('.','')
    python = framework/'bin'/f'python{version}'
    original_library=framework/'Python'
    for executable in (python,original_library):
        tool('codesign','--verify','--strict','--ignore-resources',executable)
    signature=subprocess.check_output(['/usr/bin/codesign','-dv','--verbose=2',str(python)],
                                      stderr=subprocess.STDOUT,text=True)
    if 'TeamIdentifier=BMM5U3QVKW' not in signature.splitlines():
        raise ValueError('Expected Python Software Foundation-signed input')

    version_header = (framework/'Headers'/'patchlevel.h').read_text()
    runtime_version = '3.14.11'
    if version != '3.14' or not any(line.split() == ['#define', 'PY_VERSION', f'"{runtime_version}"']
                                    for line in version_header.splitlines()):
        raise ValueError('Expected CPython 3.14.11 with the reviewed attribution')
    output.mkdir(mode=0o700)
    bin_dir=output/'bin'
    lib=output/'lib'
    source=framework/'lib'/f'python{version}'
    extensions=lib/f'python{version}'/'lib-dynload'
    bin_dir.mkdir()
    extensions.mkdir(parents=True)
    archive=lib/f'python{abi}.zip'
    with ZipFile(archive,'x') as selected:
        for item in sorted(source.rglob('*.py')):
            relative=item.relative_to(source)
            if (relative.parts[0] in OMIT_TOP or relative.parts[0].startswith('config-') or '__pycache__' in relative.parts
                    or relative.name.startswith('_sysconfigdata_')
                    or 'tests' in relative.parts or item.is_symlink()):
                continue
            selected.writestr(ZipInfo(relative.as_posix()), item.read_bytes())
    shutil.copyfile(source/'LICENSE.txt',output/'LICENSE.txt')
    notices = Path(__file__).resolve().with_name('python-notices') / runtime_version
    for original, staged in (
        ('CPython-License-Notices.rst', 'INCORPORATED-SOFTWARE.rst'),
        ('HACL-MIT.txt', 'HACL-LICENSE.txt'),
        ('Runtime-Changes.txt', 'Runtime-Changes.txt'),
    ):
        shutil.copyfile(notices / original, output / staged)

    executable=bin_dir/'python3'
    library=lib/f'libpython{version}.dylib'
    thin(original_library, library)
    if any(not path.startswith(SYSTEM) for path in dependencies(library)[1:]):
        raise ValueError('Unexpected Python library dependencies')
    tool('install_name_tool', '-id', f'@rpath/{library.name}', library)
    # The framework's CLI spawns a second process in Python.app. Use CPython's
    # documented main entry point directly so the runtime is self-contained.
    subprocess.run(
        ['/usr/bin/clang', '-arch', ARCH, '-mmacosx-version-min=26.0',
         '-O2', '-I', str(framework/'Headers'), '-x', 'c', '-', '-x', 'none',
         str(library), '-Wl,-rpath,@executable_path/../lib', '-o', str(executable)],
        input='#include <Python.h>\nint main(int argc, char **argv) { return Py_BytesMain(argc, argv); }\n',
        text=True, check=True,
    )
    executable.chmod(0o700)
    if [path for path in dependencies(executable) if not path.startswith(SYSTEM)] != [f'@rpath/{library.name}']:
        raise ValueError('Unexpected Python executable dependencies')
    modules = EXTENSIONS + (('fcntl',) if upload_trial else ())
    for name in modules:
        if version == '3.14' and name in ('_contextvars', '_datetime', '_opcode'):
            continue  # Built into the verified 3.14 interpreter.
        item=source/'lib-dynload'/f'{name}.cpython-{abi}-darwin.so'
        if any(not path.startswith(SYSTEM) for path in dependencies(item)):
            raise ValueError(f'Non-system dependency in {name}')
        target=extensions/item.name
        thin(item,target)
        seal(target)
    seal(library)
    seal(executable)

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('framework',type=Path)
    parser.add_argument('output',type=Path)
    parser.add_argument('--upload-trial', action='store_true')
    args=parser.parse_args()
    stage(args.framework.resolve(strict=True), args.output, upload_trial=args.upload_trial)
