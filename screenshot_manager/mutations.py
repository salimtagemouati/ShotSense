"""Descriptor-relative filesystem operations for the organizer's mutation journal."""
import contextlib
import ctypes
import errno
import hashlib
import os
import plistlib
import stat
import struct
from pathlib import Path

_LIB = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
_OPEN_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_TAGS = b'com.apple.metadata:_kMDItemUserTags'
_MAX_TAG_BYTES = 64 * 1024
MAX_DEPTH = 4

_LIB.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                             ctypes.c_char_p, ctypes.c_uint]
_LIB.fgetattrlist.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
                              ctypes.c_size_t, ctypes.c_ulong]
_LIB.fgetxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                          ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
_LIB.fgetxattr.restype = ctypes.c_ssize_t
_LIB.fsetxattr.argtypes = _LIB.fgetxattr.argtypes


class MutationConflict(ValueError):
    """A mutation cannot be proved safe."""


class RootOffline(MutationConflict):
    """The configured folder may become available again."""


def identity(info):
    return f'{info.st_dev}:{info.st_ino}:{round(info.st_birthtime * 1_000_000_000)}'


def revision(info):
    return str(info.st_ctime_ns)


def unchanged(before, after):
    return (identity(before), before.st_size, before.st_mtime_ns, before.st_ctime_ns) == (
        identity(after), after.st_size, after.st_mtime_ns, after.st_ctime_ns)


def digest_fd(fd):
    digest = hashlib.sha256()
    offset = 0
    while chunk := os.pread(fd, 1024 * 1024, offset):
        digest.update(chunk)
        offset += len(chunk)
    return digest.hexdigest()


def root_key(fd):
    # ATTR_VOL_INFO | ATTR_VOL_UUID allows APFS device numbers to change after reboot.
    attrs = struct.pack('=HHIIIII', 5, 0, 0, 0x80040000, 0, 0, 0)
    value = ctypes.create_string_buffer(20)
    device, inode, birth = identity(os.fstat(fd)).split(':')
    if (_LIB.fgetattrlist(fd, attrs, value, len(value), 0) == 0
            and struct.unpack_from('=I', value.raw)[0] == len(value)
            and any(value.raw[4:])):
        return f'uuid:{value.raw[4:].hex()}:{inode}:{birth}'
    return f'device:{device}:{inode}:{birth}'


class Directory:
    def __init__(self, path):
        self.path = path
        self.fd = None

    def __enter__(self):
        try:
            self.fd = os.open(self.path, _OPEN_DIRECTORY)
        except OSError as exc:
            if exc.errno in (errno.ENOENT, errno.ENXIO, errno.ESTALE, errno.ENODEV):
                raise RootOffline('Authorized screenshot folder is offline') from exc
            raise MutationConflict('Cannot verify the authorized screenshot folder') from exc
        try:
            self.canonical = self.path.resolve(strict=True)
            self.key = root_key(self.fd)
            self.info = os.fstat(self.fd)
            self.check_binding()
        except BaseException:
            os.close(self.fd)
            raise
        return self

    def __exit__(self, *args):
        os.close(self.fd)

    def check_binding(self):
        try:
            current = os.stat(self.path, follow_symlinks=False)
            canonical = self.path.resolve(strict=True)
        except OSError as exc:
            raise RootOffline('Authorized screenshot folder is offline') from exc
        if (not stat.S_ISDIR(current.st_mode) or identity(current) != identity(self.info)
                or canonical != self.canonical):
            raise MutationConflict('Authorized screenshot folder was replaced or moved')

    def name(self, path):
        """Return the path relative to the root. Rule-made subfolders are allowed up to MAX_DEPTH levels;
        every parent must be a real directory on the root's volume, never a symbolic link."""
        path = Path(path)
        try:
            parts = path.relative_to(self.path).parts
        except ValueError:
            parts = ()
        if (not parts or len(parts) > MAX_DEPTH + 1 or any(part in ('', '.', '..') for part in parts)
                or any(part.startswith('.') or '\0' in part for part in parts[:-1])):
            raise MutationConflict('Journal path is outside the authorized screenshot folder')
        if len(parts) > 1:
            self.parents('/'.join(parts[:-1]))
        return '/'.join(parts)

    def parents(self, relative, create=False):
        """Verify (and optionally create) each folder of a relative path below the root without following
        symbolic links. Returns the folders this call created, outermost first."""
        created = []
        current = self.fd
        try:
            for depth, part in enumerate(relative.split('/'), 1):
                if create:
                    try:
                        os.mkdir(part, 0o755, dir_fd=current)
                        created.append('/'.join(relative.split('/')[:depth]))
                    except FileExistsError:
                        pass
                try:
                    opened = os.open(part, _OPEN_DIRECTORY, dir_fd=current)
                except OSError as exc:
                    if exc.errno == errno.ENOENT and not create:
                        return created
                    raise MutationConflict('A rule folder is a symbolic link or not a folder') from exc
                if current != self.fd:
                    os.close(current)
                current = opened
                if os.fstat(current).st_dev != self.info.st_dev:
                    raise MutationConflict('A rule folder is on another volume')
        finally:
            if current != self.fd:
                os.close(current)
        return created

    def sync(self, name):
        """Flush the folder that holds name (the root itself for top-level files)."""
        folder = name.rpartition('/')[0]
        if not folder:
            os.fsync(self.fd)
            return
        fd = os.open(folder, _OPEN_DIRECTORY, dir_fd=self.fd)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    def prune(self, folders):
        """Remove rule-created folders that are empty again, innermost first. Never removes files."""
        for folder in reversed(list(folders)):
            try:
                self.name(self.path / folder / 'x')
                os.rmdir(folder, dir_fd=self.fd)
            except (OSError, MutationConflict):
                break

    def member(self, name):
        try:
            return os.stat(name, dir_fd=self.fd, follow_symlinks=False)
        except FileNotFoundError:
            return None

    @contextlib.contextmanager
    def verified_file(self, name, expected_identity, digest, expected_signature=None,
                      allow_device_change=False):
        info = self.member(name)
        if info is None or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise MutationConflict('Screenshot is missing, is not a regular file, or has a hard link')
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self.fd)
        try:
            opened = os.fstat(fd)
            actual_identity = identity(opened)
            matching_device_change = (allow_device_change and self.key.startswith('uuid:')
                                      and actual_identity.split(':', 1)[1] == expected_identity.split(':', 1)[1])
            if (not unchanged(info, opened) or opened.st_dev != self.info.st_dev
                    or (actual_identity != expected_identity and not matching_device_change)
                    or (expected_signature is not None
                        and (opened.st_size, opened.st_mtime_ns) != tuple(expected_signature))
                    or not digest or digest_fd(fd) != digest):
                raise MutationConflict('Screenshot identity or content changed')
            if not unchanged(opened, os.fstat(fd)):
                raise MutationConflict('Screenshot changed while being verified')
            self.check_file(name, fd, opened)
            yield fd, opened
        finally:
            os.close(fd)

    def check_file(self, name, fd, verified):
        self.check_binding()
        current = self.member(name)
        if (current is None or not stat.S_ISREG(current.st_mode) or current.st_nlink != 1
                or not unchanged(verified, current) or not unchanged(verified, os.fstat(fd))):
            raise MutationConflict('Verified screenshot changed or moved')


def rename_exclusive(directory, source, target):
    # RENAME_EXCL preserves the existing destination even if it appears after validation.
    # Darwin has no rename operation conditional on the source inode.
    if _LIB.renameatx_np(directory.fd, os.fsencode(source), directory.fd, os.fsencode(target), 0x04):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def read_finder_tags(fd):
    buffer = ctypes.create_string_buffer(_MAX_TAG_BYTES)
    count = _LIB.fgetxattr(fd, _TAGS, buffer, len(buffer), 0, 0)
    if count < 0:
        code = ctypes.get_errno()
        if code == errno.ENOATTR:
            return []
        raise OSError(code, os.strerror(code))
    try:
        tags = plistlib.loads(buffer.raw[:count])
        if isinstance(tags, list) and all(isinstance(tag, str) for tag in tags):
            return tags
    except (ValueError, plistlib.InvalidFileException, OverflowError):
        pass
    raise MutationConflict('Cannot interpret existing Finder tags')


def write_finder_tags(fd, before, after):
    # Preserve the raw strings (including Finder color suffixes) for unrelated tags.
    if before == after:
        return
    if read_finder_tags(fd) != before:
        raise MutationConflict('Finder tags changed while preparing the update')
    value = plistlib.dumps(after, fmt=plistlib.FMT_BINARY)
    if _LIB.fsetxattr(fd, _TAGS, value, len(value), 0, 0):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def tag_name(value):
    name, separator, color = value.rpartition('\n')
    return name if separator and color in '01234567' and len(color) == 1 else value
