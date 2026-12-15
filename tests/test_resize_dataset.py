#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""针对 script/resize_dataset.py 的单元测试（含与打包脚本联调）。"""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

from PIL import Image

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_DIR = REPO_ROOT / "script"
for p in (str(REPO_ROOT), str(SCRIPT_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import package_range_2dsft_dataset as pkg  # noqa: E402
import resize_dataset as rsz  # noqa: E402


def _write_gray_png(path: Path, size: tuple[int, int], fill: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    img = Image.new("L", size, color=fill)
    img.save(path, format="PNG", compress_level=1)


def _create_shared_gt_tree(root: Path, src_size: tuple[int, int] = (512, 512)) -> None:
    """构造几何级共享 GT 布局测试树。"""
    for seq_idx, seq_name in enumerate(("bangkok_rstart_000001_cstart_000000001", "port_rstart_000002_cstart_000000481")):
        for f_idx in range(3):
            _write_gray_png(
                root / "GT" / seq_name / f"{f_idx:03d}.png",
                src_size,
                fill=(40 + seq_idx * 50 + f_idx * 10) % 256,
            )
    (root / "gt_metadata.mat").write_bytes(b"MATLAB 5.0 shared gt meta")

    for ds_idx, ds_name in enumerate(("range_2d_sft_demo_a", "range_2d_sft_demo_b")):
        for seq_idx, seq_name in enumerate(("bangkok_rstart_000001_cstart_000000001", "port_rstart_000002_cstart_000000481")):
            for f_idx in range(3):
                _write_gray_png(
                    root / ds_name / "LQ" / seq_name / f"{f_idx:03d}.png",
                    src_size,
                    fill=(80 + ds_idx * 30 + seq_idx * 20 + f_idx * 5) % 256,
                )
        (root / ds_name / "dataset_metadata.mat").write_bytes(
            f"MATLAB 5.0 meta {ds_name}".encode("utf-8")
        )


def _create_legacy_tree(root: Path, src_size: tuple[int, int] = (256, 256)) -> None:
    """构造旧独立 GT 布局测试树。"""
    for ds_name in ("range_2d_sft_legacy_a", "range_2d_sft_legacy_b"):
        for role in ("LQ", "GT"):
            for f_idx in range(2):
                _write_gray_png(
                    root / ds_name / role / "seq_001" / f"{f_idx:03d}.png",
                    src_size,
                    fill=120,
                )
        (root / ds_name / "dataset_metadata.mat").write_bytes(b"legacy meta")


class TestResizeDataset(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp_dir.name)

    def tearDown(self) -> None:
        self.tmp_dir.cleanup()

    def test_shared_gt_layout_and_packaging_interop(self) -> None:
        src = self.base / "dataset_range_2dsft_seg512_step32_stride480"
        _create_shared_gt_tree(src, src_size=(256, 256))

        # 不传 --output-dir 时默认输出至同级 <input_dir>_128x128
        rc = rsz.main(["--input-dir", str(src), "--size", "128", "--workers", "2"])
        self.assertEqual(rc, 0)

        dst = self.base / "dataset_range_2dsft_seg512_step32_stride480_128x128"
        self.assertTrue(dst.is_dir())
        self.assertEqual(
            (dst / "gt_metadata.mat").read_bytes(), (src / "gt_metadata.mat").read_bytes()
        )
        self.assertEqual(
            (dst / "range_2d_sft_demo_a" / "dataset_metadata.mat").read_bytes(),
            (src / "range_2d_sft_demo_a" / "dataset_metadata.mat").read_bytes(),
        )

        # 验证输出 PNG 尺寸与 8-bit 灰度 L 模式保持不变
        sample_gt = dst / "GT" / "bangkok_rstart_000001_cstart_000000001" / "000.png"
        sample_lq = (
            dst
            / "range_2d_sft_demo_b"
            / "LQ"
            / "port_rstart_000002_cstart_000000481"
            / "002.png"
        )
        for img_path in (sample_gt, sample_lq):
            with Image.open(img_path) as im:
                self.assertEqual(im.size, (128, 128))
                self.assertEqual(im.mode, "L")

        manifest = json.loads((dst / "resize_manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["layout"], "shared_gt")
        self.assertEqual(manifest["target_size"], [128, 128])
        self.assertEqual(manifest["processed_sequences"], 6)
        self.assertEqual(manifest["processed_images"], 18)

        # 验证缩放结果可直接由 script/package_range_2dsft_dataset.py 打包并通过校验
        archives_dir = self.base / "archives_128"
        pkg_rc = pkg.main(
            ["--dataset-root", str(dst), "--output-dir", str(archives_dir), "--verify"]
        )
        self.assertEqual(pkg_rc, 0)
        self.assertTrue((archives_dir / "GT.tar.gz").is_file())
        self.assertTrue((archives_dir / "range_2d_sft_demo_a.tar.gz").is_file())
        self.assertTrue((archives_dir / "range_2d_sft_demo_b.tar.gz").is_file())

    def test_legacy_and_single_dataset_layouts(self) -> None:
        legacy_src = self.base / "dataset_legacy"
        legacy_dst = self.base / "dataset_legacy_64x32"
        _create_legacy_tree(legacy_src)

        rc = rsz.main(
            [
                "--input-dir",
                str(legacy_src),
                "--output-dir",
                str(legacy_dst),
                "--size",
                "64x32",
                "--method",
                "box",
                "--workers",
                "1",
            ]
        )
        self.assertEqual(rc, 0)
        with Image.open(
            legacy_dst / "range_2d_sft_legacy_a" / "GT" / "seq_001" / "000.png"
        ) as im:
            self.assertEqual(im.size, (64, 32))
            self.assertEqual(im.mode, "L")

        # 单个数据集目录模式
        single_src = legacy_src / "range_2d_sft_legacy_a"
        single_dst = self.base / "single_out"
        rc2 = rsz.main(
            [
                "--input-dir",
                str(single_src),
                "--output-dir",
                str(single_dst),
                "--size",
                "96",
                "--workers",
                "1",
            ]
        )
        self.assertEqual(rc2, 0)
        with Image.open(single_dst / "LQ" / "seq_001" / "001.png") as im:
            self.assertEqual(im.size, (96, 96))

    def test_resume_skip_stale_tmp_verify_size_and_force(self) -> None:
        src = self.base / "src_shared"
        dst = self.base / "dst_shared"
        _create_shared_gt_tree(src, src_size=(128, 128))

        rc1 = rsz.main(
            [
                "--input-dir",
                str(src),
                "--output-dir",
                str(dst),
                "--size",
                "64",
                "--workers",
                "1",
            ]
        )
        self.assertEqual(rc1, 0)

        target_png = dst / "GT" / "bangkok_rstart_000001_cstart_000000001" / "000.png"
        past_ns = 1_700_000_000_000_000_000
        os.utime(target_png, ns=(past_ns, past_ns))

        # 制造一个模拟中断残留的 .__tmp__ 目录并删掉一个已完成序列测试续传
        stale_tmp = dst / "GT" / "port_rstart_000002_cstart_000000481.__tmp__"
        stale_tmp.mkdir(parents=True)
        (stale_tmp / "broken.png").write_bytes(b"broken")
        for f in (dst / "GT" / "port_rstart_000002_cstart_000000481").iterdir():
            f.unlink()
        (dst / "GT" / "port_rstart_000002_cstart_000000481").rmdir()

        rc2 = rsz.main(
            [
                "--input-dir",
                str(src),
                "--output-dir",
                str(dst),
                "--size",
                "64",
                "--workers",
                "1",
                "--verify-size",
            ]
        )
        self.assertEqual(rc2, 0)
        self.assertFalse(stale_tmp.exists())
        self.assertEqual(target_png.stat().st_mtime_ns, past_ns)

        # 篡改目标文件尺寸为 32x32 后，开启 --verify-size 应自动识别并重算回 64x64
        _write_gray_png(target_png, (32, 32), fill=10)
        rc3 = rsz.main(
            [
                "--input-dir",
                str(src),
                "--output-dir",
                str(dst),
                "--size",
                "64",
                "--workers",
                "1",
                "--verify-size",
            ]
        )
        self.assertEqual(rc3, 0)
        with Image.open(target_png) as im:
            self.assertEqual(im.size, (64, 64))

        # --force 应安全覆盖已存在的全部目录（验证 Windows 目录原子替换逻辑）
        os.utime(target_png, ns=(past_ns, past_ns))
        rc4 = rsz.main(
            [
                "--input-dir",
                str(src),
                "--output-dir",
                str(dst),
                "--size",
                "64",
                "--workers",
                "1",
                "--force",
            ]
        )
        self.assertEqual(rc4, 0)
        self.assertNotEqual(target_png.stat().st_mtime_ns, past_ns)

    def test_dry_run_subset_and_path_guards(self) -> None:
        src = self.base / "src_guard"
        _create_shared_gt_tree(src, src_size=(128, 128))
        missing_dst = self.base / "dry_dst"

        rc_dry = rsz.main(
            [
                "--input-dir",
                str(src),
                "--output-dir",
                str(missing_dst),
                "--size",
                "64",
                "--datasets",
                "range_2d_sft_demo_a",
                "--skip-gt",
                "--dry-run",
            ]
        )
        self.assertEqual(rc_dry, 0)
        self.assertFalse(missing_dst.exists())

        # 输出目录等于输入目录或嵌套在输入目录内必须报错拒绝
        self.assertNotEqual(
            rsz.main(["--input-dir", str(src), "--output-dir", str(src)]), 0
        )
        self.assertNotEqual(
            rsz.main(["--input-dir", str(src), "--output-dir", str(src / "sub_out")]),
            0,
        )


if __name__ == "__main__":
    unittest.main()
