#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""批量缩放 SAR 序列数据集 PNG 图像（如 512x512 -> 128x128）。

支持三种常见目录布局，原样保留目录层级与 .mat 元数据文件，不修改源数据集：
  1. 几何级共享 GT 布局：<root>/GT/<seq>/*.png + <root>/<dataset>/LQ/<seq>/*.png
  2. 旧独立 GT 布局：    <root>/<dataset>/{LQ,GT}/<seq>/*.png
  3. 单个数据集目录：    <dataset>/LQ/<seq>/*.png（及可选 GT/<seq>/*.png）

特性：
  - 按序列目录粒度多进程并行（ProcessPoolExecutor）与原子提交（.__tmp__ -> 正式目录）
  - 自动跳过已完成完整序列，支持中断续传与残留临时目录清理
  - 保留原始图像通道模式（8-bit 灰度 L 仍保存为 L），默认双三次抗混叠插值（bicubic）
  - 可直接修改顶部默认常量后运行，也可通过命令行参数覆盖
"""

from __future__ import annotations

import argparse
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import sys
import time
from typing import Optional

from PIL import Image


# ============================= 默认配置区 =============================
# 直接运行脚本且未传命令行参数时，使用下方默认配置。
REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_INPUT_DIR = REPO_ROOT / "dataset_range_2dsft_seg512_step32_stride480"
DEFAULT_OUTPUT_DIR: Optional[Path] = None  # None 表示自动输出到 <input_dir>_<W>x<H>
DEFAULT_SIZE = "128"  # 支持 "128"（128x128）或 "128x64"（宽x高）
DEFAULT_METHOD = "bicubic"  # 可选：bicubic / box / bilinear / lanczos / nearest
DEFAULT_COMPRESS_LEVEL = 1  # 无损 PNG 压缩等级 0..9，1 兼顾体积与写入速度
DEFAULT_WORKERS: Optional[int] = None  # None 表示自动按 CPU 核心数选择
# =====================================================================

MANIFEST_FILENAME = "resize_manifest.json"
TMP_SUFFIX = ".__tmp__"
OLD_SUFFIX = ".__old__"

RESAMPLE_METHODS: dict[str, Image.Resampling] = {
    "nearest": Image.Resampling.NEAREST,
    "box": Image.Resampling.BOX,
    "bilinear": Image.Resampling.BILINEAR,
    "bicubic": Image.Resampling.BICUBIC,
    "lanczos": Image.Resampling.LANCZOS,
}


def parse_size(size_text: str) -> tuple[int, int]:
    """解析尺寸参数，支持 '128'、'128x128'、'128X64'、'128,64'。"""
    cleaned = size_text.strip().lower().replace(",", "x").replace("*", "x")
    if "x" in cleaned:
        parts = [p.strip() for p in cleaned.split("x")]
        if len(parts) != 2 or not all(p.isdigit() for p in parts):
            raise ValueError(f"无效的目标尺寸格式：{size_text}（示例：128 或 128x128）")
        width, height = int(parts[0]), int(parts[1])
    else:
        if not cleaned.isdigit():
            raise ValueError(f"无效的目标尺寸格式：{size_text}（示例：128 或 128x128）")
        width = height = int(cleaned)
    if width < 1 or height < 1:
        raise ValueError(f"目标尺寸必须为正整数：{width}x{height}")
    return width, height


def resolve_default_workers(requested: Optional[int]) -> int:
    """计算合理的多进程 worker 数量；避免过多进程引发磁盘随机写抖动。"""
    if requested is not None:
        if requested < 1:
            raise ValueError(f"workers 必须是正整数：{requested}")
        return requested
    cpu = os.cpu_count() or 4
    return min(16, max(1, cpu // 2))


def validate_io_paths(input_dir: Path, output_dir: Path) -> None:
    """校验输入输出目录互不相同且不互相嵌套，防止覆盖源数据集。"""
    if not input_dir.is_dir():
        raise FileNotFoundError(f"输入数据集目录不存在：{input_dir}")
    in_resolved = input_dir.resolve()
    out_resolved = output_dir.resolve()
    if in_resolved == out_resolved:
        raise ValueError(f"输出目录不能与输入目录相同：{in_resolved}")
    if out_resolved.is_relative_to(in_resolved) or in_resolved.is_relative_to(
        out_resolved
    ):
        raise ValueError(
            f"输入目录与输出目录不能互相嵌套：input={in_resolved}, output={out_resolved}"
        )


def _dir_has_subdirs(path: Path) -> bool:
    if not path.is_dir():
        return False
    with os.scandir(path) as it:
        return any(
            e.is_dir(follow_symlinks=False) and not e.name.startswith(".") for e in it
        )


def _list_sequence_dirs(role_dir: Path) -> list[Path]:
    """列出 LQ/ 或 GT/ 下的全部合法序列子目录（跳过临时与隐藏目录）。"""
    if not role_dir.is_dir():
        return []
    dirs = [
        Path(entry.path)
        for entry in os.scandir(role_dir)
        if entry.is_dir(follow_symlinks=False)
        and not entry.name.startswith(".")
        and not entry.name.endswith((TMP_SUFFIX, OLD_SUFFIX))
    ]
    dirs.sort(key=lambda p: p.name)
    return dirs


def _list_png_names(seq_dir: Path) -> list[str]:
    names = [
        entry.name
        for entry in os.scandir(seq_dir)
        if entry.is_file(follow_symlinks=False) and entry.name.lower().endswith(".png")
    ]
    names.sort()
    return names


def discover_work_plan(
    input_dir: Path,
    output_dir: Path,
    requested_datasets: Optional[list[str]],
    skip_gt: bool,
) -> tuple[str, list[tuple[Path, Path]], list[tuple[Path, Path]], dict[str, int]]:
    """自动识别数据集布局，返回 (布局名, 序列目录对列表, 元数据文件对列表, 统计摘要)。"""
    seq_pairs: list[tuple[Path, Path]] = []
    meta_pairs: list[tuple[Path, Path]] = []
    summary = {"gt_sequences": 0, "lq_sequences": 0, "datasets": 0}

    # 布局 3：直接传入单个具体数据集目录（根目录直接含 LQ/）
    if (input_dir / "LQ").is_dir():
        if requested_datasets:
            raise ValueError("输入目录本身已是单个数据集目录，不能再指定 --datasets。")
        layout = "single_dataset"
        summary["datasets"] = 1
        lq_seqs = _list_sequence_dirs(input_dir / "LQ")
        for seq in lq_seqs:
            seq_pairs.append((seq, output_dir / "LQ" / seq.name))
        summary["lq_sequences"] = len(lq_seqs)
        if (not skip_gt) and (input_dir / "GT").is_dir():
            gt_seqs = _list_sequence_dirs(input_dir / "GT")
            for seq in gt_seqs:
                seq_pairs.append((seq, output_dir / "GT" / seq.name))
            summary["gt_sequences"] = len(gt_seqs)
        meta_file = input_dir / "dataset_metadata.mat"
        if meta_file.is_file():
            meta_pairs.append((meta_file, output_dir / "dataset_metadata.mat"))
        return layout, seq_pairs, meta_pairs, summary

    # 布局 1 & 2：父目录包含多个 <parameter_key> 子目录（可选同级共享 GT/）
    has_shared_gt = _dir_has_subdirs(input_dir / "GT")
    layout = "shared_gt" if has_shared_gt else "per_dataset_gt"

    if has_shared_gt and not skip_gt:
        gt_seqs = _list_sequence_dirs(input_dir / "GT")
        for seq in gt_seqs:
            seq_pairs.append((seq, output_dir / "GT" / seq.name))
        summary["gt_sequences"] += len(gt_seqs)
        gt_meta = input_dir / "gt_metadata.mat"
        if gt_meta.is_file():
            meta_pairs.append((gt_meta, output_dir / "gt_metadata.mat"))

    if requested_datasets:
        ds_dirs: list[Path] = []
        seen: set[str] = set()
        for name in requested_datasets:
            if name in seen:
                continue
            seen.add(name)
            candidate = input_dir / name
            if not candidate.is_dir():
                raise FileNotFoundError(f"找不到指定的数据集子目录：{candidate}")
            ds_dirs.append(candidate)
        ds_dirs.sort(key=lambda p: p.name)
    else:
        ds_dirs = [
            Path(entry.path)
            for entry in os.scandir(input_dir)
            if entry.is_dir(follow_symlinks=False)
            and not entry.name.startswith(".")
            and entry.name != "GT"
            and (Path(entry.path) / "LQ").is_dir()
        ]
        ds_dirs.sort(key=lambda p: p.name)

    if not ds_dirs and not seq_pairs:
        raise ValueError(f"在目录中未发现任何可用的 LQ/GT 数据集结构：{input_dir}")

    summary["datasets"] = len(ds_dirs)
    for ds_dir in ds_dirs:
        ds_name = ds_dir.name
        lq_seqs = _list_sequence_dirs(ds_dir / "LQ")
        for seq in lq_seqs:
            seq_pairs.append((seq, output_dir / ds_name / "LQ" / seq.name))
        summary["lq_sequences"] += len(lq_seqs)

        local_gt = ds_dir / "GT"
        if (not skip_gt) and local_gt.is_dir():
            gt_seqs = _list_sequence_dirs(local_gt)
            for seq in gt_seqs:
                seq_pairs.append((seq, output_dir / ds_name / "GT" / seq.name))
            summary["gt_sequences"] += len(gt_seqs)

        ds_meta = ds_dir / "dataset_metadata.mat"
        if ds_meta.is_file():
            meta_pairs.append((ds_meta, output_dir / ds_name / "dataset_metadata.mat"))

    return layout, seq_pairs, meta_pairs, summary


def is_sequence_complete(
    src_seq: Path,
    dst_seq: Path,
    target_size: tuple[int, int],
    verify_size: bool,
) -> tuple[bool, int]:
    """检查目标序列目录是否已完整存在，返回 (是否完整, 源序列 PNG 数量)。"""
    src_pngs = _list_png_names(src_seq)
    if not src_pngs:
        return True, 0
    if not dst_seq.is_dir():
        return False, len(src_pngs)
    dst_pngs = _list_png_names(dst_seq)
    if dst_pngs != src_pngs:
        return False, len(src_pngs)
    # 快速核验首尾文件非空；开启 verify_size 时进一步核验图像像素尺寸。
    check_indices = [0] if len(dst_pngs) == 1 else [0, len(dst_pngs) - 1]
    for idx in check_indices:
        dst_file = dst_seq / dst_pngs[idx]
        try:
            if dst_file.stat().st_size <= 0:
                return False, len(src_pngs)
            if verify_size:
                with Image.open(dst_file) as im:
                    if im.size != target_size:
                        return False, len(src_pngs)
        except OSError:
            return False, len(src_pngs)
    return True, len(src_pngs)


def _swap_directory_atomic(tmp_dir: Path, final_dir: Path) -> None:
    """在 Windows/POSIX 上安全将临时序列目录切换为正式目录。"""
    if not final_dir.exists():
        os.replace(tmp_dir, final_dir)
        return

    # Windows 下 os.replace 无法直接覆盖已存在的非空目录，需经备份目录安全切换。
    backup_dir = final_dir.with_name(f"{final_dir.name}{OLD_SUFFIX}")
    if backup_dir.exists():
        shutil.rmtree(backup_dir)
    os.replace(final_dir, backup_dir)
    try:
        os.replace(tmp_dir, final_dir)
    except BaseException:
        if not final_dir.exists() and backup_dir.exists():
            os.replace(backup_dir, final_dir)
        raise
    shutil.rmtree(backup_dir, ignore_errors=True)


def _process_sequence_task(
    task: tuple[str, str, int, int, str, int, bool, bool],
) -> tuple[str, int]:
    """多进程 worker：处理单条序列目录下的全部 PNG 并原子提交。"""
    (
        src_str,
        dst_str,
        width,
        height,
        method_name,
        compress_level,
        force,
        verify_size,
    ) = task
    src_seq = Path(src_str)
    dst_seq = Path(dst_str)
    target_size = (width, height)

    if not force:
        complete, count = is_sequence_complete(src_seq, dst_seq, target_size, verify_size)
        if complete:
            return ("skipped", count)

    src_pngs = _list_png_names(src_seq)
    if not src_pngs:
        return ("skipped", 0)

    resample = RESAMPLE_METHODS[method_name]
    dst_seq.parent.mkdir(parents=True, exist_ok=True)
    tmp_seq = dst_seq.with_name(f"{dst_seq.name}{TMP_SUFFIX}")
    if tmp_seq.exists():
        shutil.rmtree(tmp_seq)
    tmp_seq.mkdir(parents=True, exist_ok=True)

    try:
        for png_name in src_pngs:
            src_file = src_seq / png_name
            tmp_file = tmp_seq / png_name
            with Image.open(src_file) as img:
                if img.size == target_size:
                    out_img = img.copy()
                else:
                    out_img = img.resize(target_size, resample=resample)
                out_img.save(tmp_file, format="PNG", compress_level=compress_level)
        _swap_directory_atomic(tmp_seq, dst_seq)
    except BaseException:
        shutil.rmtree(tmp_seq, ignore_errors=True)
        raise

    return ("processed", len(src_pngs))


def copy_metadata_files(
    meta_pairs: list[tuple[Path, Path]], force: bool
) -> tuple[int, int]:
    """原子复制 .mat 元数据文件，返回 (新复制数, 跳过数)。"""
    copied = 0
    skipped = 0
    for src_file, dst_file in meta_pairs:
        if (not force) and dst_file.is_file():
            if dst_file.stat().st_size == src_file.stat().st_size:
                skipped += 1
                continue
        dst_file.parent.mkdir(parents=True, exist_ok=True)
        tmp_file = dst_file.with_name(f"{dst_file.name}.tmp")
        try:
            shutil.copy2(src_file, tmp_file)
            os.replace(tmp_file, dst_file)
        except BaseException:
            if tmp_file.exists():
                tmp_file.unlink(missing_ok=True)
            raise
        copied += 1
    return copied, skipped


def atomic_save_json(path: Path, payload: dict) -> None:
    """原子写入 JSON 清单文件。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f"{path.name}.tmp")
    with tmp_path.open("w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp_path, path)


def format_duration(seconds: float) -> str:
    """将秒数格式化为易读时长。"""
    if seconds < 60:
        return f"{seconds:.1f}s"
    minutes, sec = divmod(int(round(seconds)), 60)
    hours, minutes = divmod(minutes, 60)
    if hours > 0:
        return f"{hours}h{minutes:02d}m{sec:02d}s"
    return f"{minutes}m{sec:02d}s"


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "将指定 SAR 序列数据集（支持几何级共享 GT 与旧独立 GT 布局）"
            "批量下采样重存为指定尺寸的 PNG 图像。"
        )
    )
    parser.add_argument(
        "--input-dir",
        type=Path,
        default=DEFAULT_INPUT_DIR,
        help=f"源数据集目录（默认：{DEFAULT_INPUT_DIR}）。",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=DEFAULT_OUTPUT_DIR,
        help="输出目录（默认：<input_dir>_<W>x<H>，避免覆盖源数据集）。",
    )
    parser.add_argument(
        "--size",
        type=str,
        default=DEFAULT_SIZE,
        help=f"目标尺寸，例如 128 或 128x128（默认：{DEFAULT_SIZE}）。",
    )
    parser.add_argument(
        "--method",
        type=str,
        choices=tuple(RESAMPLE_METHODS.keys()),
        default=DEFAULT_METHOD,
        help=(
            f"下采样插值方法（默认：{DEFAULT_METHOD}；"
            "SAR 若需严格无亮散射点振铃可选 box）。"
        ),
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=DEFAULT_WORKERS,
        help="多进程 worker 数量（默认自动取 CPU 核心数的一半，上限 16；设为 1 串行）。",
    )
    parser.add_argument(
        "--compress-level",
        type=int,
        choices=range(0, 10),
        default=DEFAULT_COMPRESS_LEVEL,
        metavar="0..9",
        help=f"无损 PNG 压缩等级 0..9（默认：{DEFAULT_COMPRESS_LEVEL}）。",
    )
    parser.add_argument(
        "--datasets",
        nargs="+",
        default=None,
        help="可选，仅处理指定的一个或多个参数组子目录名（默认处理全部）。",
    )
    parser.add_argument(
        "--skip-gt",
        action="store_true",
        help="跳过 GT/ 目录缩放，仅处理 LQ/。",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="强制重算并覆盖目标目录中已完成的序列。",
    )
    parser.add_argument(
        "--verify-size",
        action="store_true",
        help="断点跳过时额外核验目标序列首尾 PNG 是否匹配目标尺寸。",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="仅扫描统计待处理与可跳过的序列及图像数量，不创建目录或写入任何文件。",
    )
    return parser


def run_resize(args: argparse.Namespace) -> int:
    width, height = parse_size(args.size)
    input_dir = args.input_dir.resolve()
    if args.output_dir is None:
        output_dir = input_dir.with_name(f"{input_dir.name}_{width}x{height}")
    else:
        output_dir = args.output_dir.resolve()

    validate_io_paths(input_dir, output_dir)
    workers = resolve_default_workers(args.workers)

    layout, seq_pairs, meta_pairs, summary = discover_work_plan(
        input_dir=input_dir,
        output_dir=output_dir,
        requested_datasets=args.datasets,
        skip_gt=args.skip_gt,
    )

    print(f"输入目录：{input_dir}")
    print(f"输出目录：{output_dir}")
    print(
        f"目录布局：{layout} | 目标尺寸：{width}x{height} | 插值：{args.method} | "
        f"PNG压缩：{args.compress_level} | 进程数：{workers}"
    )
    print(
        f"发现任务：参数组={summary['datasets']}，GT序列={summary['gt_sequences']}，"
        f"LQ序列={summary['lq_sequences']}，合计序列={len(seq_pairs)}，元数据文件={len(meta_pairs)}",
        flush=True,
    )

    if args.dry_run:
        def _inspect_one(pair: tuple[Path, Path]) -> tuple[bool, int]:
            src_seq, dst_seq = pair
            if not args.force:
                return is_sequence_complete(
                    src_seq, dst_seq, (width, height), args.verify_size
                )
            return False, len(_list_png_names(src_seq))

        to_process_seqs = 0
        to_skip_seqs = 0
        to_process_imgs = 0
        to_skip_imgs = 0
        scan_workers = min(16, max(1, workers))
        if scan_workers == 1 or len(seq_pairs) <= 32:
            results = map(_inspect_one, seq_pairs)
            for complete, count in results:
                if complete:
                    to_skip_seqs += 1
                    to_skip_imgs += count
                else:
                    to_process_seqs += 1
                    to_process_imgs += count
        else:
            with ThreadPoolExecutor(max_workers=scan_workers) as pool:
                for complete, count in pool.map(_inspect_one, seq_pairs, chunksize=64):
                    if complete:
                        to_skip_seqs += 1
                        to_skip_imgs += count
                    else:
                        to_process_seqs += 1
                        to_process_imgs += count
        print(
            f"[DRY-RUN] 待处理：{to_process_seqs} 条序列（{to_process_imgs:,} 张 PNG），"
            f"已完整跳过：{to_skip_seqs} 条序列（{to_skip_imgs:,} 张 PNG）。未写入任何文件。",
            flush=True,
        )
        return 0

    output_dir.mkdir(parents=True, exist_ok=True)
    t_start = time.perf_counter()

    # 预先创建各角色父目录，避免多进程首次并发 mkdir 竞争。
    parent_dirs = {dst_seq.parent for _, dst_seq in seq_pairs}
    for parent in sorted(parent_dirs):
        parent.mkdir(parents=True, exist_ok=True)

    tasks = [
        (
            str(src_seq),
            str(dst_seq),
            width,
            height,
            args.method,
            args.compress_level,
            args.force,
            args.verify_size,
        )
        for src_seq, dst_seq in seq_pairs
    ]

    total_seqs = len(tasks)
    done_seqs = 0
    processed_seqs = 0
    skipped_seqs = 0
    processed_imgs = 0
    skipped_imgs = 0
    last_report = t_start

    def report_progress(force_print: bool = False) -> None:
        nonlocal last_report
        now = time.perf_counter()
        if (not force_print) and (now - last_report < 5.0):
            return
        last_report = now
        elapsed = max(now - t_start, 1e-6)
        rate = processed_imgs / elapsed
        remaining_seqs = total_seqs - done_seqs
        if done_seqs > 0 and remaining_seqs > 0:
            eta_str = format_duration(elapsed * remaining_seqs / done_seqs)
        else:
            eta_str = "0.0s"
        pct = 100.0 * done_seqs / total_seqs if total_seqs else 100.0
        print(
            f"  [进度] {done_seqs}/{total_seqs} 序列 ({pct:.1f}%) | "
            f"新处理={processed_seqs} ({processed_imgs:,} 图, {rate:,.0f} img/s) | "
            f"跳过={skipped_seqs} ({skipped_imgs:,} 图) | 预计剩余={eta_str}",
            flush=True,
        )

    if workers == 1 or total_seqs <= 1:
        for task in tasks:
            status, img_count = _process_sequence_task(task)
            done_seqs += 1
            if status == "processed":
                processed_seqs += 1
                processed_imgs += img_count
            else:
                skipped_seqs += 1
                skipped_imgs += img_count
            report_progress()
    else:
        # 分批提交避免一次性在主进程堆积上万 Future，同时保证中断能迅速收尾。
        batch_size = max(64, workers * 16)
        with ProcessPoolExecutor(max_workers=workers) as executor:
            for start_idx in range(0, total_seqs, batch_size):
                batch = tasks[start_idx : start_idx + batch_size]
                futures = [executor.submit(_process_sequence_task, t) for t in batch]
                for fut in as_completed(futures):
                    status, img_count = fut.result()
                    done_seqs += 1
                    if status == "processed":
                        processed_seqs += 1
                        processed_imgs += img_count
                    else:
                        skipped_seqs += 1
                        skipped_imgs += img_count
                    report_progress()

    report_progress(force_print=True)
    meta_copied, meta_skipped = copy_metadata_files(meta_pairs, force=args.force)
    total_elapsed = time.perf_counter() - t_start

    manifest = {
        "script": Path(__file__).name,
        "input_dir": str(input_dir),
        "output_dir": str(output_dir),
        "layout": layout,
        "target_size": [width, height],
        "method": args.method,
        "compress_level": args.compress_level,
        "workers": workers,
        "datasets_count": summary["datasets"],
        "gt_sequences": summary["gt_sequences"],
        "lq_sequences": summary["lq_sequences"],
        "processed_sequences": processed_seqs,
        "skipped_sequences": skipped_seqs,
        "processed_images": processed_imgs,
        "skipped_images": skipped_imgs,
        "metadata_copied": meta_copied,
        "metadata_skipped": meta_skipped,
        "elapsed_seconds": round(total_elapsed, 3),
        "completed_at": datetime.now(timezone.utc).isoformat(),
    }
    atomic_save_json(output_dir / MANIFEST_FILENAME, manifest)

    print(
        f"\n全部完成：新处理 {processed_seqs} 条序列（{processed_imgs:,} 张 PNG），"
        f"跳过 {skipped_seqs} 条序列（{skipped_imgs:,} 张 PNG），"
        f"元数据复制 {meta_copied} / 跳过 {meta_skipped}，总耗时 {format_duration(total_elapsed)}。"
    )
    print(f"输出目录：{output_dir}")
    return 0


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    try:
        return run_resize(args)
    except KeyboardInterrupt:
        print("\n[ABORT] 用户中断；已完成序列已安全保留，再次运行将自动续传。", file=sys.stderr)
        return 130
    except (ValueError, FileNotFoundError, RuntimeError, OSError) as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
