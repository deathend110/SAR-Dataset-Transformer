#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""批量打包 SAR 数据集根目录下的 LQ 数据集与独立 GT。

默认从 <repo_root>/dataset_range_2dsft 读取全部数据集目录，
并在同级目录 <dataset_root>_archives 下输出（默认即 dataset_range_2dsft_archives）：
  - <dataset_name>.tar.gz：包含 <dataset_name>/LQ/ 与 <dataset_name>/dataset_metadata.mat
  - GT.tar.gz：外部独立保留一份 GT/（兼容几何级共享 GT/ 与旧独立 GT/ 布局）
  - package_manifest.json：打包记录清单

特性：
  - 支持直接修改顶部默认配置常量后运行，也可通过命令行参数覆盖任意选项
  - 支持断点自动跳过（基于目标 .tar.gz 是否存在且有效，而非仅依赖清单文件）
  - 支持临时文件原子提交，避免中断留下损坏压缩包
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import time
from typing import Iterable, Optional


# ============================= 默认配置区 =============================
# 直接运行脚本且未传命令行参数时，使用下方默认配置。
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_DATASET_ROOT = REPO_ROOT / "dataset_range_2dsft"
DEFAULT_OUTPUT_DIR: Optional[Path] = None  # None 表示自动输出到 <dataset_root>_archives
DEFAULT_DATASETS: Optional[list[str]] = None  # None 表示打包 dataset-root 下全部数据集
DEFAULT_GT_SOURCE: Optional[str] = None  # None 表示优先共享 GT/，否则取排序后首个数据集
DEFAULT_COMPRESS_LEVEL = 1  # gzip 压缩等级 1..9，1 对已压缩 PNG 速度最快
DEFAULT_FORCE = False
DEFAULT_FORCE_GT = False
DEFAULT_SKIP_GT = False
DEFAULT_VERIFY = False
DEFAULT_DRY_RUN = False
# =====================================================================

GZIP_MAGIC = b"\x1f\x8b"
MANIFEST_FILENAME = "package_manifest.json"


def format_bytes(num_bytes: int) -> str:
    """将字节数格式化为易读单位。"""
    value = float(num_bytes)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1024.0 or unit == "TB":
            return f"{value:.2f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1024.0
    return f"{num_bytes} B"


def detect_tar_backend() -> tuple[str, Optional[str]]:
    """探测系统可用的归档后端，优先使用外部 tar 以提升大目录打包速度。"""
    tar_exe = shutil.which("tar")
    if tar_exe:
        try:
            proc = subprocess.run(
                [tar_exe, "--version"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=10,
            )
            version_text = f"{proc.stdout}\n{proc.stderr}".lower()
            if proc.returncode == 0:
                if "bsdtar" in version_text or "libarchive" in version_text:
                    return ("bsdtar", tar_exe)
                if "gnu tar" in version_text:
                    return ("gnutar", tar_exe)
        except (OSError, subprocess.SubprocessError):
            pass
    return ("tarfile", None)


def is_valid_existing_archive(archive_path: Path) -> bool:
    """判断目标压缩包是否已存在且具备合法的 gzip 文件头。"""
    if not archive_path.is_file():
        return False
    try:
        if archive_path.stat().st_size <= 20:
            return False
        with archive_path.open("rb") as fh:
            return fh.read(2) == GZIP_MAGIC
    except OSError:
        return False


def discover_datasets(
    dataset_root: Path, requested: Optional[list[str]] = None
) -> list[Path]:
    """发现并排序待打包的数据集目录。"""
    if not dataset_root.is_dir():
        raise FileNotFoundError(f"找不到数据集根目录：{dataset_root}")

    if requested:
        dirs: list[Path] = []
        seen: set[str] = set()
        for name in requested:
            if name in seen:
                continue
            seen.add(name)
            candidate = dataset_root / name
            if not candidate.is_dir():
                raise FileNotFoundError(f"找不到指定的数据集目录：{candidate}")
            dirs.append(candidate)
        return sorted(dirs, key=lambda p: p.name)

    dirs = [
        Path(entry.path)
        for entry in os.scandir(dataset_root)
        if entry.is_dir() and not entry.name.startswith(".") and entry.name != "GT"
    ]
    dirs.sort(key=lambda p: p.name)
    if not dirs:
        raise FileNotFoundError(f"数据集根目录下没有可用数据集子目录：{dataset_root}")
    return dirs


def _dir_has_entries(dir_path: Path) -> bool:
    if not dir_path.is_dir():
        return False
    with os.scandir(dir_path) as it:
        return any(True for _ in it)


def validate_dataset_dir(dataset_dir: Path, require_gt: bool) -> None:
    """校验单个数据集目录是否包含必需的 LQ、metadata（以及可选 GT）。"""
    lq_dir = dataset_dir / "LQ"
    metadata_file = dataset_dir / "dataset_metadata.mat"
    if not _dir_has_entries(lq_dir):
        raise ValueError(f"数据集缺少非空 LQ 目录：{lq_dir}")
    if not metadata_file.is_file():
        raise ValueError(f"数据集缺少 metadata 文件：{metadata_file}")
    if require_gt:
        gt_dir = dataset_dir / "GT"
        if not _dir_has_entries(gt_dir):
            raise ValueError(f"数据集缺少非空 GT 目录：{gt_dir}")


def verify_gt_consistency(dataset_dirs: list[Path]) -> None:
    """快速比对各数据集 GT 一级序列目录集合是否一致，防止打包错配的 GT。"""
    if len(dataset_dirs) <= 1:
        return

    def list_gt_sequences(ds_dir: Path) -> set[str]:
        gt_dir = ds_dir / "GT"
        if not gt_dir.is_dir():
            raise ValueError(f"数据集缺少 GT 目录：{gt_dir}")
        with os.scandir(gt_dir) as it:
            return {entry.name for entry in it if entry.is_dir()}

    ref_dir = dataset_dirs[0]
    ref_seqs = list_gt_sequences(ref_dir)
    for cur_dir in dataset_dirs[1:]:
        cur_seqs = list_gt_sequences(cur_dir)
        if cur_seqs != ref_seqs:
            missing = sorted(ref_seqs - cur_seqs)[:5]
            extra = sorted(cur_seqs - ref_seqs)[:5]
            raise ValueError(
                f"GT 一致性校验失败：{cur_dir.name} 与 {ref_dir.name} 的 GT 序列目录不一致 "
                f"(缺少={missing}，多余={extra})。"
            )


def _remove_file_if_exists(path: Path) -> None:
    try:
        if path.exists():
            path.unlink()
    except OSError:
        pass


def _add_path_to_tarfile(
    tf: tarfile.TarFile, base_dir: Path, rel_posix: str
) -> None:
    """使用 Python 内置 tarfile 按排序顺序递归写入，统一 POSIX 路径。"""
    target = base_dir.joinpath(*rel_posix.split("/"))
    if target.is_file():
        tf.add(target, arcname=rel_posix, recursive=False)
        return
    if target.is_dir():
        tf.add(target, arcname=rel_posix, recursive=False)
        entries = sorted(os.scandir(target), key=lambda e: e.name)
        for entry in entries:
            child_rel = f"{rel_posix}/{entry.name}"
            if entry.is_dir(follow_symlinks=False):
                _add_path_to_tarfile(tf, base_dir, child_rel)
            else:
                tf.add(entry.path, arcname=child_rel, recursive=False)
        return
    raise FileNotFoundError(f"待打包路径不存在：{target}")


def _run_tar_subprocess(cmd: list[str], tmp_path: Path) -> None:
    """运行外部 tar 子进程并在中断或失败时清理临时文件。"""
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    try:
        stdout, stderr = proc.communicate()
    except BaseException:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        raise

    if proc.returncode != 0:
        detail = (stderr or stdout or "").strip()
        raise RuntimeError(
            f"tar 执行失败（退出码 {proc.returncode}）：{detail or '未知错误'}"
        )
    if not is_valid_existing_archive(tmp_path):
        raise RuntimeError(f"生成的临时压缩包无效或为空：{tmp_path}")


def create_archive_atomic(
    tmp_path: Path,
    final_path: Path,
    base_dir: Path,
    rel_items: list[str],
    backend: tuple[str, Optional[str]],
    compress_level: int,
    verify: bool,
    expected_prefixes: tuple[str, ...],
    forbidden_prefixes: tuple[str, ...],
    required_exact: tuple[str, ...],
) -> None:
    """将指定相对条目写入 .tmp 归档，校验通过后原子提交为最终 .tar.gz。"""
    if tmp_path.exists():
        print(f"  [CLEAN] 清理上次中断遗留的临时文件：{tmp_path.name}")
        _remove_file_if_exists(tmp_path)

    backend_kind, tar_exe = backend
    try:
        if backend_kind == "bsdtar" and tar_exe:
            cmd = [
                tar_exe,
                "-cz",
                "--options",
                f"gzip:compression-level={compress_level}",
                "-f",
                str(tmp_path),
                "-C",
                str(base_dir),
                *rel_items,
            ]
            _run_tar_subprocess(cmd, tmp_path)
        elif backend_kind == "gnutar" and tar_exe:
            cmd = [
                tar_exe,
                "-cf",
                str(tmp_path),
                "-I",
                f"gzip -{compress_level}",
                "-C",
                str(base_dir),
                *rel_items,
            ]
            _run_tar_subprocess(cmd, tmp_path)
        else:
            with tarfile.open(
                tmp_path, "w:gz", compresslevel=compress_level
            ) as tf:
                for rel in rel_items:
                    _add_path_to_tarfile(tf, base_dir, rel)
            if not is_valid_existing_archive(tmp_path):
                raise RuntimeError(f"生成的临时压缩包无效或为空：{tmp_path}")

        if verify:
            verify_archive_contents(
                tmp_path,
                backend=backend,
                expected_prefixes=expected_prefixes,
                forbidden_prefixes=forbidden_prefixes,
                required_exact=required_exact,
            )

        os.replace(tmp_path, final_path)
    except BaseException:
        _remove_file_if_exists(tmp_path)
        raise


def _iter_archive_members(
    archive_path: Path, backend: tuple[str, Optional[str]]
) -> Iterable[str]:
    """流式读取 .tar.gz 内成员路径并标准化为无前导 ./ 的 POSIX 路径。"""
    backend_kind, tar_exe = backend
    if backend_kind in ("bsdtar", "gnutar") and tar_exe:
        with subprocess.Popen(
            [tar_exe, "-tzf", str(archive_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        ) as proc:
            assert proc.stdout is not None
            try:
                for line in proc.stdout:
                    name = line.rstrip("\r\n").replace("\\", "/")
                    if name.startswith("./"):
                        name = name[2:]
                    if name:
                        yield name
            finally:
                proc.stdout.close()
                stderr = proc.stderr.read() if proc.stderr else ""
                if proc.stderr is not None:
                    proc.stderr.close()
                rc = proc.wait()
            if rc != 0:
                raise RuntimeError(
                    f"校验归档条目失败 {archive_path.name}（退出码 {rc}）：{stderr.strip()}"
                )
        return

    with tarfile.open(archive_path, "r:gz") as tf:
        for member in tf:
            name = member.name.replace("\\", "/")
            if name.startswith("./"):
                name = name[2:]
            if name:
                yield name


def verify_archive_contents(
    archive_path: Path,
    backend: tuple[str, Optional[str]],
    expected_prefixes: tuple[str, ...],
    forbidden_prefixes: tuple[str, ...],
    required_exact: tuple[str, ...],
) -> int:
    """校验归档内的目录结构和必需/禁止路径规则，返回成员数量。"""
    seen_prefixes = {p: False for p in expected_prefixes}
    seen_exact = {e: False for e in required_exact}
    count = 0

    for name in _iter_archive_members(archive_path, backend):
        count += 1
        normalized = name.rstrip("/")
        for forbidden in forbidden_prefixes:
            f_clean = forbidden.rstrip("/")
            if normalized == f_clean or normalized.startswith(f_clean + "/"):
                raise RuntimeError(
                    f"归档 {archive_path.name} 包含禁止路径：{name}"
                )
        for prefix in expected_prefixes:
            p_clean = prefix.rstrip("/")
            if normalized == p_clean or normalized.startswith(p_clean + "/"):
                seen_prefixes[prefix] = True
        if normalized in seen_exact:
            seen_exact[normalized] = True

    missing_prefixes = [p for p, ok in seen_prefixes.items() if not ok]
    missing_exact = [e for e, ok in seen_exact.items() if not ok]
    if missing_prefixes or missing_exact:
        raise RuntimeError(
            f"归档 {archive_path.name} 缺少必需条目："
            f"prefixes={missing_prefixes}, exact={missing_exact}"
        )
    return count


def load_manifest(manifest_path: Path) -> dict:
    """读取已有清单；若不存在或损坏则初始化新清单。"""
    if manifest_path.is_file():
        try:
            with manifest_path.open("r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict) and isinstance(data.get("archives"), dict):
                return data
        except (OSError, json.JSONDecodeError):
            pass
    return {"archives": {}}


def atomic_save_manifest(manifest_path: Path, data: dict) -> None:
    """使用同目录临时文件原子写入打包清单。"""
    tmp_manifest = manifest_path.with_name(f"{manifest_path.name}.tmp")
    with tmp_manifest.open("w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp_manifest, manifest_path)


def build_arg_parser(repo_root: Optional[Path] = None) -> argparse.ArgumentParser:
    default_dataset_root = (
        DEFAULT_DATASET_ROOT
        if repo_root is None
        else repo_root / "dataset_range_2dsft"
    )
    parser = argparse.ArgumentParser(
        description=(
            "逐个打包指定数据集目录下每个子集的 LQ 与 dataset_metadata.mat，"
            "并在外部独立打包保留一份 GT.tar.gz；自动跳过已打包归档。"
        )
    )
    parser.add_argument(
        "--dataset-root",
        type=Path,
        default=default_dataset_root,
        help=f"输入数据集根目录（默认：{default_dataset_root}）。",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=DEFAULT_OUTPUT_DIR,
        help="输出压缩包目录（默认：<dataset_root>_archives）。",
    )
    parser.add_argument(
        "--datasets",
        nargs="+",
        default=DEFAULT_DATASETS,
        help="可选，仅打包指定名称的数据集目录（默认打包 dataset-root 下全部数据集）。",
    )
    parser.add_argument(
        "--gt-source",
        type=str,
        default=DEFAULT_GT_SOURCE,
        help="可选，指定用于打包 GT.tar.gz 的源数据集目录名（默认优先共享 GT/ 或首个数据集）。",
    )
    parser.add_argument(
        "--compress-level",
        type=int,
        choices=range(1, 10),
        default=DEFAULT_COMPRESS_LEVEL,
        metavar="1..9",
        help=f"gzip 压缩等级 1..9（默认：{DEFAULT_COMPRESS_LEVEL}，对已压缩 PNG 速度最快）。",
    )
    parser.add_argument(
        "--force",
        action=argparse.BooleanOptionalAction,
        default=DEFAULT_FORCE,
        help="强制重新打包所有目标 LQ 压缩包和 GT.tar.gz。",
    )
    parser.add_argument(
        "--force-gt",
        action=argparse.BooleanOptionalAction,
        default=DEFAULT_FORCE_GT,
        help="仅强制重新打包 GT.tar.gz。",
    )
    parser.add_argument(
        "--skip-gt",
        action=argparse.BooleanOptionalAction,
        default=DEFAULT_SKIP_GT,
        help="跳过 GT.tar.gz 的检查与打包。",
    )
    parser.add_argument(
        "--verify",
        action=argparse.BooleanOptionalAction,
        default=DEFAULT_VERIFY,
        help="打包后（以及检查跳过项时）验证归档内成员路径是否符合协议。",
    )
    parser.add_argument(
        "--dry-run",
        action=argparse.BooleanOptionalAction,
        default=DEFAULT_DRY_RUN,
        help="仅检测已打包状态并打印执行计划，不创建目录或写入任何文件。",
    )
    return parser


def run_packaging(args: argparse.Namespace) -> int:
    dataset_root = args.dataset_root.resolve()
    if args.output_dir is None:
        output_dir = dataset_root.with_name(f"{dataset_root.name}_archives")
    else:
        output_dir = args.output_dir.resolve()
    backend = detect_tar_backend()

    dataset_dirs = discover_datasets(dataset_root, args.datasets)
    shared_gt_dir = dataset_root / "GT"
    use_shared_gt = (
        (not args.skip_gt)
        and (args.gt_source is None)
        and _dir_has_entries(shared_gt_dir)
    )
    gt_source_dir: Optional[Path] = None
    if not args.skip_gt:
        if args.gt_source:
            gt_source_dir = dataset_root / args.gt_source
            if not gt_source_dir.is_dir():
                raise FileNotFoundError(
                    f"找不到指定的 GT 源数据集目录：{gt_source_dir}"
                )
        elif use_shared_gt:
            gt_source_dir = dataset_root
        else:
            gt_source_dir = dataset_dirs[0]

    for ds_dir in dataset_dirs:
        need_gt = (
            (not args.skip_gt)
            and (not use_shared_gt)
            and (gt_source_dir is not None and ds_dir == gt_source_dir)
        )
        validate_dataset_dir(ds_dir, require_gt=need_gt)

    gt_archive_path = output_dir / "GT.tar.gz"
    gt_already_exists = is_valid_existing_archive(gt_archive_path)
    will_create_gt = (not args.skip_gt) and (
        args.force or args.force_gt or not gt_already_exists
    )

    # 仅在旧布局（各数据集各自包含GT）且需要新建GT.tar.gz时做跨数据集GT目录一致性预检。
    if will_create_gt and (not use_shared_gt) and len(dataset_dirs) > 1:
        for ds_dir in dataset_dirs:
            validate_dataset_dir(ds_dir, require_gt=True)
        verify_gt_consistency(dataset_dirs)

    print(f"输入数据集根目录：{dataset_root}")
    print(f"输出压缩包目录：{output_dir}")
    print(
        f"压缩后端：{backend[0]}"
        + (f" ({backend[1]})" if backend[1] else "")
        + f" | gzip level={args.compress_level}"
    )
    print(f"发现数据集：{len(dataset_dirs)} 个")

    if not args.dry_run:
        output_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = output_dir / MANIFEST_FILENAME
    manifest = load_manifest(manifest_path) if not args.dry_run else {"archives": {}}
    manifest["script"] = Path(__file__).name
    manifest["dataset_root"] = str(dataset_root)
    manifest["output_dir"] = str(output_dir)
    manifest["backend"] = backend[0]
    manifest["compress_level"] = args.compress_level

    skipped_count = 0
    packed_count = 0
    planned_count = 0
    total_start = time.perf_counter()

    # 1. 先处理外部独立 GT.tar.gz
    if args.skip_gt:
        print("[SKIP] GT.tar.gz：已按 --skip-gt 跳过。")
    else:
        assert gt_source_dir is not None
        gt_expected = ("GT/",)
        gt_forbidden = ("LQ/", "dataset_metadata.mat")
        if not will_create_gt:
            size_str = format_bytes(gt_archive_path.stat().st_size)
            print(f"[SKIP] GT.tar.gz 已存在且有效（{size_str}），跳过重复打包。")
            if args.verify and not args.dry_run:
                verify_archive_contents(
                    gt_archive_path,
                    backend=backend,
                    expected_prefixes=gt_expected,
                    forbidden_prefixes=gt_forbidden,
                    required_exact=(),
                )
            skipped_count += 1
        elif args.dry_run:
            source_label = "GT (shared)" if use_shared_gt else f"{gt_source_dir.name}/GT"
            print(f"[PLAN] 将打包 GT.tar.gz <- {source_label}")
            planned_count += 1
        else:
            source_label = "GT (shared)" if use_shared_gt else f"{gt_source_dir.name}/GT"
            print(f"[PACK] 正在打包 GT.tar.gz <- {source_label} ...")
            t0 = time.perf_counter()
            tmp_gt = output_dir / "GT.tar.gz.tmp"
            create_archive_atomic(
                tmp_path=tmp_gt,
                final_path=gt_archive_path,
                base_dir=gt_source_dir,
                rel_items=["GT"],
                backend=backend,
                compress_level=args.compress_level,
                verify=args.verify,
                expected_prefixes=gt_expected,
                forbidden_prefixes=gt_forbidden,
                required_exact=(),
            )
            elapsed = time.perf_counter() - t0
            size_bytes = gt_archive_path.stat().st_size
            print(
                f"[DONE] GT.tar.gz 完成（{format_bytes(size_bytes)}，耗时 {elapsed:.2f}s）。"
            )
            manifest["archives"]["GT.tar.gz"] = {
                "kind": "GT",
                "source_dataset": "SHARED_GT" if use_shared_gt else gt_source_dir.name,
                "items": ["GT"],
                "size_bytes": size_bytes,
                "elapsed_seconds": round(elapsed, 3),
                "completed_at": datetime.now(timezone.utc).isoformat(),
            }
            manifest["updated_at"] = datetime.now(timezone.utc).isoformat()
            atomic_save_manifest(manifest_path, manifest)
            packed_count += 1

    # 2. 逐个打包每个数据集的 LQ 与 dataset_metadata.mat
    for idx, ds_dir in enumerate(dataset_dirs, start=1):
        ds_name = ds_dir.name
        archive_name = f"{ds_name}.tar.gz"
        archive_path = output_dir / archive_name
        rel_items = [f"{ds_name}/LQ", f"{ds_name}/dataset_metadata.mat"]
        expected = (f"{ds_name}/LQ/",)
        forbidden = (f"{ds_name}/GT/", "GT/")
        required_exact = (f"{ds_name}/dataset_metadata.mat",)

        if not args.force and is_valid_existing_archive(archive_path):
            size_str = format_bytes(archive_path.stat().st_size)
            print(
                f"[{idx}/{len(dataset_dirs)}] [SKIP] {archive_name} 已存在且有效（{size_str}），跳过。"
            )
            if args.verify and not args.dry_run:
                verify_archive_contents(
                    archive_path,
                    backend=backend,
                    expected_prefixes=expected,
                    forbidden_prefixes=forbidden,
                    required_exact=required_exact,
                )
            skipped_count += 1
            continue

        if args.dry_run:
            print(
                f"[{idx}/{len(dataset_dirs)}] [PLAN] 将打包 {archive_name} <- {', '.join(rel_items)}"
            )
            planned_count += 1
            continue

        print(
            f"[{idx}/{len(dataset_dirs)}] [PACK] 正在打包 {archive_name} ..."
        )
        t0 = time.perf_counter()
        tmp_path = output_dir / f"{archive_name}.tmp"
        create_archive_atomic(
            tmp_path=tmp_path,
            final_path=archive_path,
            base_dir=dataset_root,
            rel_items=rel_items,
            backend=backend,
            compress_level=args.compress_level,
            verify=args.verify,
            expected_prefixes=expected,
            forbidden_prefixes=forbidden,
            required_exact=required_exact,
        )
        elapsed = time.perf_counter() - t0
        size_bytes = archive_path.stat().st_size
        print(
            f"[{idx}/{len(dataset_dirs)}] [DONE] {archive_name} 完成（{format_bytes(size_bytes)}，耗时 {elapsed:.2f}s）。"
        )
        manifest["archives"][archive_name] = {
            "kind": "LQ_METADATA",
            "source_dataset": ds_name,
            "items": rel_items,
            "size_bytes": size_bytes,
            "elapsed_seconds": round(elapsed, 3),
            "completed_at": datetime.now(timezone.utc).isoformat(),
        }
        manifest["updated_at"] = datetime.now(timezone.utc).isoformat()
        atomic_save_manifest(manifest_path, manifest)
        packed_count += 1

    total_elapsed = time.perf_counter() - total_start
    if args.dry_run:
        print(
            f"\n干跑完成：跳过 {skipped_count} 个已存在压缩包，待打包 {planned_count} 个压缩包。"
        )
    else:
        print(
            f"\n打包完成：新打包 {packed_count} 个，跳过 {skipped_count} 个已存在压缩包，"
            f"总耗时 {total_elapsed:.2f}s。"
        )
    return 0


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    try:
        return run_packaging(args)
    except KeyboardInterrupt:
        print("\n[ABORT] 用户中断，已自动清理未完成的临时压缩包。", file=sys.stderr)
        return 130
    except (ValueError, FileNotFoundError, RuntimeError, OSError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
