#!/usr/bin/env python3
"""Resolve catalog database blobs for the diff and gate audit checks.

Given exact head and target commit SHAs, write four read-only snapshots into
an output directory outside the repository:
  diff-base.db  merge-base(head, target) database blob
  head.db       head database blob
  gate-base.db  target database blob
  gate-merged.db merged-result database blob (git merge-tree --write-tree)

Exit non-zero on missing commits, merge conflicts or unsafe output paths.
"""

from __future__ import annotations

import argparse
import ctypes
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
from typing import List, Optional, Tuple

DEFAULT_DB_PATH = "SystemEQ for Mac/Resources/EQDatabase.db"
SHA_RE = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?\Z")


class GitAuditError(RuntimeError):
    pass


def _git(repo: Path, *args: str, text: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=text,
        check=False,
    )


def _require_sha(value: str, label: str) -> str:
    if not SHA_RE.fullmatch(value):
        raise GitAuditError(f"{label} must be a full lowercase commit SHA: {value!r}")
    return value


def _resolve_commit(repo: Path, sha: str, label: str) -> str:
    result = _git(repo, "rev-parse", "--verify", f"{sha}^{{commit}}")
    if result.returncode != 0:
        raise GitAuditError(f"{label} commit not found in repository: {sha}")
    resolved = result.stdout.strip()
    if resolved != sha:
        raise GitAuditError(f"{label} did not resolve to the requested SHA: {sha} -> {resolved}")
    return resolved


def _extract_blob(repo: Path, revision: str, db_path: str, label: str) -> bytes:
    result = _git(repo, "show", f"{revision}:{db_path}", text=False)
    if result.returncode != 0:
        stderr = result.stderr.decode("utf-8", "replace")
        raise GitAuditError(f"cannot read {label} database blob at {revision}: {stderr.strip()}")
    if not result.stdout:
        raise GitAuditError(f"{label} database blob is empty at {revision}")
    return result.stdout


def _parse_tree_listing(
    stdout: bytes, revision: str, label: str
) -> List[Tuple[bytes, bytes, bytes, str]]:
    if not stdout:
        raise GitAuditError(f"{label} tree listing is empty for {revision}")
    if not stdout.endswith(b"\x00"):
        raise GitAuditError(f"{label} tree listing is not NUL-terminated for {revision}")
    records = stdout[:-1].split(b"\x00")
    entries: List[Tuple[bytes, bytes, bytes, str]] = []
    for record in records:
        if not record:
            raise GitAuditError(f"{label} tree listing contains an empty record")
        metadata, separator, raw_path = record.partition(b"\t")
        if not separator or not raw_path:
            raise GitAuditError(f"{label} tree listing has a malformed entry")
        fields = metadata.split()
        if len(fields) != 3:
            raise GitAuditError(f"{label} tree listing has malformed metadata")
        mode, kind, object_sha = fields
        if kind not in (b"blob", b"tree", b"commit"):
            raise GitAuditError(f"{label} tree listing has unknown object type {kind!r}")
        try:
            sha_text = object_sha.decode("ascii")
        except UnicodeDecodeError:
            raise GitAuditError(f"{label} tree listing has non-ASCII object id")
        if not SHA_RE.fullmatch(sha_text):
            raise GitAuditError(f"{label} tree listing has invalid object id {sha_text!r}")
        entries.append((mode, kind, object_sha, os.fsdecode(raw_path)))
    return entries


def _blob_size(repo: Path, blob_sha: bytes, path: str, label: str) -> int:
    size_result = _git(repo, "cat-file", "-s", blob_sha.decode("ascii"), text=False)
    if size_result.returncode != 0:
        stderr = size_result.stderr.decode("utf-8", "replace").strip()
        raise GitAuditError(f"cannot size {path} in {label} tree: {stderr}")
    raw_size = size_result.stdout.strip()
    if not raw_size or not raw_size.isdigit():
        raise GitAuditError(f"invalid blob size for {path} in {label} tree")
    return int(raw_size)


def _reject_git_sidecars(repo: Path, revision: str, db_path: str, label: str) -> None:
    result = _git(
        repo, "ls-tree", "--full-tree", "-z", "-r", "-t", revision, text=False
    )
    if result.returncode != 0:
        stderr = result.stderr.decode("utf-8", "replace").strip()
        raise GitAuditError(f"cannot inspect {label} tree {revision}: {stderr}")
    entries = _parse_tree_listing(result.stdout, revision, label)
    db_target = db_path.casefold()
    database_entries = [
        entry for entry in entries if entry[3].casefold() == db_target
    ]
    if not database_entries:
        raise GitAuditError(
            f"{label} tree listing is missing expected catalog database blob {db_path}"
        )
    exact_database_entries = [
        entry for entry in database_entries if entry[3] == db_path
    ]
    if len(exact_database_entries) != 1 or len(database_entries) != 1:
        raise GitAuditError(
            f"{label} tree listing has ambiguous catalog database entries for {db_path}"
        )
    db_mode, db_kind, _, _ = exact_database_entries[0]
    if db_kind != b"blob" or db_mode not in (b"100644", b"100755"):
        raise GitAuditError(
            f"{label} tree has non-regular catalog database entry at {db_path}"
        )
    for suffix in ("-wal", "-journal"):
        sidecar_path = db_path + suffix
        target = sidecar_path.casefold()
        for mode, kind, object_sha, actual_path in entries:
            if actual_path.casefold() != target:
                continue
            if kind != b"blob" or mode not in (b"100644", b"100755"):
                raise GitAuditError(
                    f"{label} tree contains non-regular SQLite {suffix} sidecar entry: "
                    f"{actual_path} (mode {mode.decode('ascii', 'replace')}, "
                    f"type {kind.decode('ascii', 'replace')})"
                )
            size = _blob_size(repo, object_sha, actual_path, label)
            if size > 0:
                raise GitAuditError(
                    f"{label} tree contains active SQLite {suffix} sidecar ({size} bytes): "
                    f"{actual_path}; checkpoint and remove the sidecar from history before auditing"
                )


def _merge_tree(repo: Path, target: str, head: str) -> str:
    result = _git(repo, "merge-tree", "--write-tree", "--name-only", target, head, text=False)
    stdout = result.stdout
    stderr = result.stderr
    if result.returncode != 0:
        detail = "\n".join(
            text.decode("utf-8", "replace").strip()
            for text in (stdout, stderr)
            if text.strip()
        )
        raise GitAuditError(f"merge conflict or merge-tree failure (status {result.returncode}): {detail}")
    first_line = stdout.splitlines()[0].decode("ascii", "replace").strip() if stdout else ""
    if not SHA_RE.fullmatch(first_line):
        raise GitAuditError(f"git merge-tree returned invalid tree SHA: {first_line!r}")
    check = _git(repo, "cat-file", "-e", f"{first_line}^{{tree}}")
    if check.returncode != 0:
        raise GitAuditError(f"merged tree object not found: {first_line}")
    return first_line


def _repo_top_level(repo: Path) -> Path:
    top = _git(repo, "rev-parse", "--show-toplevel", text=False)
    if top.returncode != 0:
        stderr = top.stderr.decode("utf-8", "replace").strip()
        raise GitAuditError(f"cannot determine repository top-level: {stderr}")
    top_bytes = top.stdout
    if not top_bytes.endswith(b"\n"):
        raise GitAuditError("git rev-parse --show-toplevel returned unexpected output")
    # Strip only Git's single terminating LF; preserve path whitespace (including CR/LF).
    top_path = os.fsdecode(top_bytes[:-1])
    if not top_path:
        raise GitAuditError("git rev-parse --show-toplevel returned an empty path")
    return Path(top_path).resolve()


def _directory_flags() -> int:
    return os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)


def _identity(info: os.stat_result) -> Tuple[int, int]:
    return (info.st_dev, info.st_ino)


def _is_within_directory(directory_fd: int, ancestor_identity: Tuple[int, int]) -> bool:
    current_fd = os.dup(directory_fd)
    try:
        while True:
            current_stat = os.fstat(current_fd)
            if _identity(current_stat) == ancestor_identity:
                return True
            parent_fd = os.open("..", os.O_RDONLY | getattr(os, "O_DIRECTORY", 0), dir_fd=current_fd)
            parent_stat = os.fstat(parent_fd)
            if _identity(parent_stat) == _identity(current_stat):
                os.close(parent_fd)
                return False
            os.close(current_fd)
            current_fd = parent_fd
    finally:
        os.close(current_fd)


def _assert_output_binding(
    output_dir: Path, directory_fd: int, repo_identity: Tuple[int, int]
) -> None:
    if _is_within_directory(directory_fd, repo_identity):
        raise GitAuditError("--output-dir moved inside the repository working tree during verification")
    try:
        path_stat = os.lstat(str(output_dir))
    except OSError as exc:
        raise GitAuditError(f"--output-dir path binding changed: {exc}")
    if stat.S_ISLNK(path_stat.st_mode):
        raise GitAuditError("--output-dir changed into a symlink during verification")
    if not stat.S_ISDIR(path_stat.st_mode):
        raise GitAuditError("--output-dir is no longer a directory")
    if _identity(path_stat) != _identity(os.fstat(directory_fd)):
        raise GitAuditError("--output-dir changed during verification")


def _open_output_directory(
    repo: Path, output_dir: Path
) -> Tuple[int, Tuple[int, int]]:
    repo_resolved = _repo_top_level(repo)
    try:
        repo_fd = os.open(str(repo_resolved), _directory_flags())
    except OSError as exc:
        raise GitAuditError(f"cannot open repository working tree safely: {exc}")
    try:
        repo_identity = _identity(os.fstat(repo_fd))
    finally:
        os.close(repo_fd)
    if output_dir.is_symlink():
        raise GitAuditError(f"output path must not be a symlink: {output_dir}")
    try:
        resolved = output_dir.resolve(strict=False)
    except (OSError, RuntimeError) as exc:
        raise GitAuditError(f"cannot resolve output directory {output_dir}: {exc}")
    missing: List[str] = []
    existing = resolved
    while True:
        try:
            exists = existing.exists()
        except OSError as exc:
            raise GitAuditError(f"cannot inspect output directory ancestor {existing}: {exc}")
        if exists:
            break
        if existing.is_symlink():
            raise GitAuditError(f"output path contains an unresolved symlink: {existing}")
        parent = existing.parent
        if parent == existing:
            raise GitAuditError(f"cannot find an existing ancestor for output directory: {output_dir}")
        missing.append(existing.name)
        existing = parent
    if existing.is_symlink() or not existing.is_dir():
        raise GitAuditError(f"output path ancestor is not a real directory: {existing}")
    try:
        directory_fd = os.open(str(existing), _directory_flags())
    except OSError as exc:
        raise GitAuditError(f"cannot open output directory ancestor safely: {exc}")
    try:
        if _is_within_directory(directory_fd, repo_identity):
            raise GitAuditError("--output-dir must be outside the repository working tree")
        for component in reversed(missing):
            if not component or component in (".", "..") or "/" in component:
                raise GitAuditError(f"invalid output directory component: {component!r}")
            try:
                os.mkdir(component, 0o755, dir_fd=directory_fd)
            except FileExistsError:
                pass
            except OSError as exc:
                raise GitAuditError(f"cannot create output directory component {component}: {exc}")
            try:
                next_fd = os.open(component, _directory_flags(), dir_fd=directory_fd)
            except OSError as exc:
                raise GitAuditError(f"cannot open created output directory component {component}: {exc}")
            os.close(directory_fd)
            directory_fd = next_fd
            if _is_within_directory(directory_fd, repo_identity):
                raise GitAuditError("--output-dir must be outside the repository working tree")
        _assert_output_binding(output_dir, directory_fd, repo_identity)
        for name in ("diff-base.db", "head.db", "gate-base.db", "gate-merged.db"):
            try:
                os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            raise GitAuditError(f"output file already exists (refusing to overwrite): {output_dir / name}")
        return directory_fd, repo_identity
    except BaseException:
        os.close(directory_fd)
        raise


def _create_private_temp_directory(
    output_fd: int, repo_identity: Tuple[int, int], prefix: str
) -> Tuple[int, str, int]:
    directory_flags = (
        os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    )
    candidates: List[str] = []
    for raw in (tempfile.gettempdir(), "/tmp", "/private/tmp"):
        if not raw:
            continue
        candidate = os.path.realpath(raw)
        if candidate not in candidates:
            candidates.append(candidate)
    errors: List[str] = []
    for base in candidates:
        try:
            base_fd = os.open(base, directory_flags)
        except OSError as exc:
            errors.append(f"{base}: {exc}")
            continue
        try:
            if _is_within_directory(base_fd, repo_identity):
                errors.append(f"{base}: inside repository working tree")
                os.close(base_fd)
                continue
            if os.fstat(base_fd).st_dev != os.fstat(output_fd).st_dev:
                errors.append(f"{base}: different filesystem from output directory")
                os.close(base_fd)
                continue
            for _ in range(100):
                name = f"{prefix}{os.getpid()}-{os.urandom(8).hex()}"
                try:
                    os.mkdir(name, 0o700, dir_fd=base_fd)
                except FileExistsError:
                    continue
                except OSError as exc:
                    errors.append(f"{base}: {exc}")
                    os.close(base_fd)
                    base_fd = -1
                    break
                try:
                    staging_fd = os.open(name, directory_flags, dir_fd=base_fd)
                except OSError as exc:
                    errors.append(f"{base}: {exc}")
                    try:
                        os.rmdir(name, dir_fd=base_fd)
                    except OSError:
                        pass
                    os.close(base_fd)
                    base_fd = -1
                    break
                if _is_within_directory(staging_fd, repo_identity):
                    os.close(staging_fd)
                    try:
                        os.rmdir(name, dir_fd=base_fd)
                    except OSError:
                        pass
                    errors.append(f"{base}: temporary directory resolved inside repository")
                    os.close(base_fd)
                    base_fd = -1
                    break
                return base_fd, name, staging_fd
            if base_fd != -1:
                os.close(base_fd)
        except BaseException:
            if base_fd != -1:
                try:
                    os.close(base_fd)
                except OSError:
                    pass
            raise
    detail = "; ".join(errors) if errors else "no usable temporary filesystem"
    raise GitAuditError(
        f"cannot create private directory outside the repository: {detail}"
    )


def _open_snapshot_staging_directory(
    output_fd: int, repo_identity: Tuple[int, int]
) -> Tuple[int, str, int]:
    return _create_private_temp_directory(
        output_fd, repo_identity, "catalog-audit-snapshots-"
    )


def _assert_staging_binding(
    staging_base_fd: int,
    staging_name: str,
    staging_fd: int,
    repo_identity: Tuple[int, int],
) -> None:
    try:
        fd_info = os.fstat(staging_fd)
        path_info = os.stat(
            staging_name, dir_fd=staging_base_fd, follow_symlinks=False
        )
    except OSError as exc:
        raise GitAuditError(f"snapshot staging binding changed: {exc}")
    if (
        not stat.S_ISDIR(fd_info.st_mode)
        or not stat.S_ISDIR(path_info.st_mode)
        or stat.S_ISLNK(path_info.st_mode)
        or _identity(path_info) != _identity(fd_info)
    ):
        raise GitAuditError("snapshot staging directory path binding changed")
    if _is_within_directory(staging_fd, repo_identity):
        raise GitAuditError(
            "snapshot staging directory moved inside the repository working tree"
        )


def _assert_staged_snapshot(
    staging_fd: int, name: str, identity: Tuple[int, int]
) -> None:
    try:
        info = os.stat(name, dir_fd=staging_fd, follow_symlinks=False)
    except OSError as exc:
        raise GitAuditError(f"cannot verify staged snapshot {name}: {exc}")
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or _identity(info) != identity
    ):
        raise GitAuditError(f"staged snapshot changed before publication: {name}")


def _assert_snapshot_file_binding(
    output_dir: Path,
    output_fd: int,
    repo_identity: Tuple[int, int],
    name: str,
    identity: Tuple[int, int],
) -> None:
    _assert_output_binding(output_dir, output_fd, repo_identity)
    try:
        dir_stat = os.stat(name, dir_fd=output_fd, follow_symlinks=False)
        path_stat = os.lstat(str(output_dir / name))
    except OSError as exc:
        raise GitAuditError(f"snapshot path binding changed: {exc}")
    if (
        not stat.S_ISREG(dir_stat.st_mode)
        or dir_stat.st_nlink != 1
        or not stat.S_ISREG(path_stat.st_mode)
        or path_stat.st_nlink != 1
    ):
        raise GitAuditError(f"snapshot is not a single-link regular file: {output_dir / name}")
    if _identity(dir_stat) != identity or _identity(path_stat) != identity:
        raise GitAuditError(f"snapshot path binding changed: {output_dir / name}")


def _verify_snapshot_paths(
    output_dir: Path,
    output_fd: int,
    repo_identity: Tuple[int, int],
    filenames: dict,
    created: List[Tuple[str, Tuple[int, int]]],
) -> None:
    for name, identity in created:
        _assert_snapshot_file_binding(
            output_dir, output_fd, repo_identity, name, identity
        )
    if {name for name, _ in created} != set(filenames.values()):
        raise GitAuditError("snapshot creation did not produce the expected files")


def _validate_db_path(db_path: str) -> str:
    if not db_path or "\x00" in db_path:
        raise GitAuditError("--db-path must be a non-empty repository-relative path")
    if db_path.startswith("/"):
        raise GitAuditError("--db-path must be relative to the repository root")
    parts = db_path.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise GitAuditError(
            f"--db-path must be a canonical repository-relative path without '.', '..', or empty segments: {db_path!r}"
        )
    return db_path


def _rename_no_replace(src_fd: int, src_name: str, dst_fd: int, dst_name: str) -> None:
    libc = ctypes.CDLL(None, use_errno=True)
    src_bytes = os.fsencode(src_name)
    dst_bytes = os.fsencode(dst_name)
    if sys.platform == "darwin":
        function = getattr(libc, "renameatx_np", None)
        if function is None:
            raise OSError("no-replace rename is unavailable on this system")
        function.argtypes = [
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_uint,
        ]
        function.restype = ctypes.c_int
        ctypes.set_errno(0)
        result = function(src_fd, src_bytes, dst_fd, dst_bytes, 0x00000004)
    elif sys.platform.startswith("linux"):
        function = getattr(libc, "renameat2", None)
        if function is None:
            raise OSError("no-replace rename is unavailable on this system")
        function.argtypes = [
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_uint,
        ]
        function.restype = ctypes.c_int
        ctypes.set_errno(0)
        result = function(src_fd, src_bytes, dst_fd, dst_bytes, 0x00000001)
    else:
        raise OSError("no-replace rename is not supported on this platform")
    if result != 0:
        error_number = ctypes.get_errno() or 1
        raise OSError(error_number, os.strerror(error_number))


def _quarantine_created_snapshots(
    output_fd: int,
    created: List[Tuple[str, Tuple[int, int]]],
    repo_identity: Tuple[int, int],
) -> None:
    if not created:
        return
    try:
        base_fd, quarantine_name, quarantine_fd = _create_private_temp_directory(
            output_fd, repo_identity, "catalog-audit-quarantine-"
        )
    except GitAuditError:
        return
    try:
        for index, (filename, identity) in enumerate(created):
            try:
                current = os.stat(filename, dir_fd=output_fd, follow_symlinks=False)
            except OSError:
                continue
            if (
                not stat.S_ISREG(current.st_mode)
                or _identity(current) != identity
            ):
                continue
            quarantine_file = f"snapshot-{index}-{os.urandom(8).hex()}.db"
            try:
                _rename_no_replace(
                    output_fd, filename, quarantine_fd, quarantine_file
                )
            except OSError:
                continue
            try:
                moved = os.stat(
                    quarantine_file,
                    dir_fd=quarantine_fd,
                    follow_symlinks=False,
                )
            except OSError:
                continue
            if (
                not stat.S_ISREG(moved.st_mode)
                or _identity(moved) != identity
            ):
                try:
                    os.stat(filename, dir_fd=output_fd, follow_symlinks=False)
                except FileNotFoundError:
                    try:
                        _rename_no_replace(
                            quarantine_fd,
                            quarantine_file,
                            output_fd,
                            filename,
                        )
                    except OSError:
                        pass
                except OSError:
                    pass
    finally:
        os.close(quarantine_fd)
        try:
            os.rmdir(quarantine_name, dir_fd=base_fd)
        except OSError:
            pass
        os.close(base_fd)


def prepare_snapshots(repo: Path, head_sha: str, target_sha: str, output_dir: Path, db_path: str) -> dict:
    db_path = _validate_db_path(db_path)
    if not repo.is_dir():
        raise GitAuditError(f"repository directory not found: {repo}")
    check = _git(repo, "rev-parse", "--git-dir")
    if check.returncode != 0:
        raise GitAuditError(f"not a git repository: {repo}")
    head = _resolve_commit(repo, _require_sha(head_sha, "head SHA"), "head")
    target = _resolve_commit(repo, _require_sha(target_sha, "target SHA"), "target")
    output_fd, repo_identity = _open_output_directory(repo, output_dir)
    try:
        merge_base = _git(repo, "merge-base", target, head)
        if merge_base.returncode != 0:
            raise GitAuditError(
                f"cannot compute merge-base({target}, {head}): {merge_base.stderr.strip()}"
            )
        merge_base_sha = merge_base.stdout.strip()
        if not SHA_RE.fullmatch(merge_base_sha):
            raise GitAuditError(f"git merge-base returned invalid SHA: {merge_base_sha!r}")
        tree = _merge_tree(repo, target, head)
        for label, revision in (
            ("merge-base", merge_base_sha),
            ("head", head),
            ("target", target),
            ("merged", tree),
        ):
            _reject_git_sidecars(repo, revision, db_path, label)
        blobs = {
            "diff_base": _extract_blob(repo, merge_base_sha, db_path, "merge-base"),
            "head": _extract_blob(repo, head, db_path, "head"),
            "gate_base": _extract_blob(repo, target, db_path, "target"),
            "gate_merged": _extract_blob(repo, tree, db_path, "merged"),
        }
        filenames = {
            "diff_base": "diff-base.db",
            "head": "head.db",
            "gate_base": "gate-base.db",
            "gate_merged": "gate-merged.db",
        }
        created: List[Tuple[str, Tuple[int, int]]] = []
        staging_base_fd: Optional[int] = None
        staging_name: Optional[str] = None
        staging_fd: Optional[int] = None
        descriptor: Optional[int] = None
        try:
            staging_base_fd, staging_name, staging_fd = _open_snapshot_staging_directory(
                output_fd, repo_identity
            )
            _assert_staging_binding(
                staging_base_fd, staging_name, staging_fd, repo_identity
            )
            staged: List[Tuple[str, str, Tuple[int, int]]] = []
            for index, (key, _) in enumerate(filenames.items()):
                _assert_output_binding(output_dir, output_fd, repo_identity)
                _assert_staging_binding(
                    staging_base_fd, staging_name, staging_fd, repo_identity
                )
                staged_name = f"snapshot-{index}-{os.urandom(4).hex()}.db"
                flags = (
                    os.O_WRONLY
                    | os.O_CREAT
                    | os.O_EXCL
                    | getattr(os, "O_NOFOLLOW", 0)
                )
                descriptor = os.open(staged_name, flags, 0o600, dir_fd=staging_fd)
                _assert_staging_binding(
                    staging_base_fd, staging_name, staging_fd, repo_identity
                )
                info = os.fstat(descriptor)
                identity = _identity(info)
                if info.st_nlink != 1:
                    raise GitAuditError(
                        f"staged snapshot is hard-linked before writing: {staged_name}"
                    )
                _assert_staged_snapshot(staging_fd, staged_name, identity)
                view = memoryview(blobs[key])
                while view:
                    _assert_staging_binding(
                        staging_base_fd, staging_name, staging_fd, repo_identity
                    )
                    written = os.write(descriptor, view)
                    if written <= 0:
                        raise GitAuditError("short write while staging snapshot")
                    _assert_staging_binding(
                        staging_base_fd, staging_name, staging_fd, repo_identity
                    )
                    view = view[written:]
                os.close(descriptor)
                descriptor = None
                _assert_staging_binding(
                    staging_base_fd, staging_name, staging_fd, repo_identity
                )
                _assert_staged_snapshot(staging_fd, staged_name, identity)
                staged.append((staged_name, filenames[key], identity))
            for staged_name, filename, identity in staged:
                _assert_output_binding(output_dir, output_fd, repo_identity)
                _assert_staging_binding(
                    staging_base_fd, staging_name, staging_fd, repo_identity
                )
                _assert_staged_snapshot(staging_fd, staged_name, identity)
                _rename_no_replace(staging_fd, staged_name, output_fd, filename)
                created.append((filename, identity))
                _assert_snapshot_file_binding(
                    output_dir, output_fd, repo_identity, filename, identity
                )
                _assert_staging_binding(
                    staging_base_fd, staging_name, staging_fd, repo_identity
                )
            _verify_snapshot_paths(
                output_dir, output_fd, repo_identity, filenames, created
            )
            os.close(staging_fd)
            staging_fd = None
            try:
                os.rmdir(staging_name, dir_fd=staging_base_fd)
            except OSError as exc:
                raise GitAuditError(
                    f"cannot remove snapshot staging directory on success: {exc}"
                )
            staging_name = None
            os.close(staging_base_fd)
            staging_base_fd = None
        except Exception:
            _quarantine_created_snapshots(output_fd, created, repo_identity)
            raise
        finally:
            if descriptor is not None:
                try:
                    os.close(descriptor)
                except OSError:
                    pass
            if staging_fd is not None:
                try:
                    os.close(staging_fd)
                except OSError:
                    pass
            if staging_base_fd is not None:
                if staging_name is not None:
                    try:
                        os.rmdir(staging_name, dir_fd=staging_base_fd)
                    except OSError:
                        pass
                try:
                    os.close(staging_base_fd)
                except OSError:
                    pass
        return {
            "head_sha": head,
            "target_sha": target,
            "merge_base_sha": merge_base_sha,
            "merge_tree": tree,
            "paths": {
                key: str(output_dir / filename) for key, filename in filenames.items()
            },
        }
    finally:
        os.close(output_fd)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=".", help="Git repository path")
    parser.add_argument("--head", required=True, help="Exact head/PR commit SHA")
    parser.add_argument("--target", required=True, help="Exact target branch commit SHA")
    parser.add_argument("--output-dir", required=True, help="Directory outside the repository for snapshots")
    parser.add_argument("--db-path", default=DEFAULT_DB_PATH, help="Repository-relative database path")
    args = parser.parse_args(argv)
    try:
        summary = prepare_snapshots(
            Path(args.repo),
            args.head,
            args.target,
            Path(args.output_dir),
            args.db_path,
        )
    except (GitAuditError, OSError) as exc:
        print(f"catalog-audit-git: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
