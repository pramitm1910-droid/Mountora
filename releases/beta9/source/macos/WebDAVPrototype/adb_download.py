"""Explicit USB-only download into a private, verified Mac staging file."""
import errno
import hashlib
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory


class DeviceError(ValueError):
    def __init__(self, result):
        super().__init__("USB ADB transport unavailable")
        self.result = result


def usb_device(adb, timeout=3):
    try:
        inventory = subprocess.check_output([adb, 'devices', '-l'], timeout=timeout,
                                            stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise DeviceError(14) from error
    usb = [line.split() for line in inventory.splitlines() if ' usb:' in line]
    if not usb:
        raise DeviceError(12)
    if len(usb) != 1:
        raise DeviceError(13)
    row = usb[0]
    state = row[1] if len(row) >= 3 else ''
    if state != 'device':
        raise DeviceError({'unauthorized': 10, 'offline': 11}.get(state, 14))
    return row


def usb_binding(adb, *, composite=None):
    row = usb_device(adb, 2 if composite else 3)
    locations = [item.removeprefix('usb:').removesuffix('X') for item in row
                 if item.startswith('usb:')]
    if len(locations) != 1 or not locations[0]:
        raise ValueError('Missing USB location')
    identity = hashlib.sha256(f'{locations[0]}:{row[0]}'.encode()).hexdigest()
    if composite is not None and (not re.fullmatch(r'[1-9][0-9]*', locations[0]) or identity != composite):
        raise ValueError('ADB does not match the mounted USB device')
    identifiers = [item[13:] for item in row if re.fullmatch(r'transport_id:[0-9]+', item)]
    if len(identifiers) != 1:
        raise ValueError('Missing USB transport identity')
    return [adb, '-t', identifiers[0], 'shell', '-T', '-e', 'none'], identity


def mount_key(shell, identity):
    # ADB may reuse a transport number after a server restart. Bind the
    # launcher observation to the serial and USB location from the same row.
    return hashlib.sha256(f'mount-v2:{identity}:{shell[2]}'.encode('ascii')).hexdigest()


def transport(adb, *, composite=None):
    return usb_binding(adb, composite=composite)[0]


class SourceError(ValueError):
    pass


class IntegrityError(OSError):
    pass


def download(adb, remote, folder, *, progress=None):
    if (not remote.startswith('/storage/emulated/0/') or not remote.isprintable()
            or any(part in ('', '.', '..') for part in remote.split('/')[1:])):
        raise SourceError('Choose a file in shared storage')
    target = folder / Path(remote).name
    # Avoid hashing and fetching a large file for an occupied name. The
    # exclusive link below remains authoritative if another writer arrives.
    if os.path.lexists(target):
        raise FileExistsError(target)
    shell = transport(adb)
    source = shlex.quote(remote)
    command = f'test -f {source} && stat -c %s {source} && sha256sum < {source}'
    try:
        metadata = subprocess.check_output([*shell, command]).split()
    except subprocess.CalledProcessError as error:
        raise SourceError('Check file access and USB connection') from error
    if (len(metadata) != 3 or not metadata[0].isdigit()
            or not re.fullmatch(rb'[a-f0-9]{64}', metadata[1]) or metadata[2] != b'-'):
        raise SourceError('Unable to verify Android file')
    remaining = total = int(metadata[0])
    last = -1
    digest = hashlib.sha256()
    with TemporaryDirectory(dir=folder, prefix='.mountora-') as private:
        stage = Path(private) / 'download'
        with stage.open('xb') as output, subprocess.Popen(
                [*shell, f'cat < {source}'], stdout=subprocess.PIPE) as reader:
            try:
                buffer = memoryview(bytearray(min(remaining, 256 * 1024)))
                while remaining:
                    # Only a changed whole percentage. 100 is reserved for
                    # local finalization, never a successful publication.
                    if progress is not None:
                        percent = (total - remaining) * 100 // total
                        if percent != last:
                            progress(percent)
                            last = percent
                    count = reader.stdout.readinto(buffer[:remaining])
                    if not count:
                        raise IntegrityError('Incomplete Android download')
                    data = buffer[:count]
                    digest.update(data)
                    output.write(data)
                    remaining -= count
                if progress is not None:
                    progress(100)
                if reader.stdout.read(1) or reader.wait() or digest.hexdigest().encode() != metadata[1]:
                    raise IntegrityError('Android download verification failed')
                output.flush()
                os.fsync(output.fileno())
            finally:
                if reader.poll() is None:
                    reader.terminate()
        # Same-volume hard-link publication refuses existing destinations atomically.
        os.link(stage, target, follow_symlinks=False)


def cancel(signum, frame):
    raise InterruptedError('Cancelled')


def run(adb, remote, folder, progress=None):
    try:
        download(adb, remote, folder, progress=progress)
    except FileExistsError:
        return 3
    except InterruptedError:
        return 4
    except DeviceError as error:
        return error.result
    except SourceError:
        return 5
    except IntegrityError:
        return 6
    except OSError as error:
        if error.errno in (errno.ENOSPC, errno.EDQUOT):
            return 7
        if error.errno in (errno.EROFS, errno.EACCES, errno.EPERM, errno.ENOTSUP):
            return 8
        return 1
    except (ValueError, subprocess.SubprocessError):
        return 1
    return 0


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[2] in ('--device-state', '--mount-state'):
        try:
            shell, identity = usb_binding(sys.argv[1])
            if sys.argv[2] == '--mount-state':
                print(mount_key(shell, identity))
        except DeviceError as error:
            sys.exit(error.result)
        except ValueError:
            sys.exit(14)
        sys.exit(0)
    signal.signal(signal.SIGTERM, cancel)
    emit = (lambda value: os.write(1, bytes([value]))) if sys.argv[3:] == ['--progress'] else None
    try:
        code = run(sys.argv[1], sys.stdin.readline().rstrip('\n'), Path(sys.argv[2]), emit)
        # Preserve the existing command-line result for legacy callers.
        sys.exit(1 if emit is None and code >= 5 else code)
    except InterruptedError:
        sys.exit(4)
