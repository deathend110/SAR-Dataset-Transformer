#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""针对 script/package_range_2dsft_dataset.py 的合成数据集单元测试。"""

import json
import os
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_DIR = REPO_ROOT / "script"
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import package_range_2dsft_dataset as pkg  # noqa: E402


def _create_synthetic_dataset(
    root: Path, name: str, sequences: tuple[str, ...] = ("seq_001",)
) -> Path:
    """创建包含 LQ、GT 和 dataset_metadata.mat 的最小合成数据集。"""
    ds_dir = root / name
    for seq in sequences:
        lq_seq = ds_dir / "LQ" / seq
        gt_seq = ds_dir / "GT" / seq
        lq_seq.mkdir(parents=True, exist_ok=True)
        gt_seq.mkdir(parents=True, exist_ok=True)
        for frame in ("000.png", "001.png"):
            (lq_seq / frame).write_bytes(f"lq-{name}-{seq}-{frame}".encode("utf-8"))
            (gt_seq / frame).write_bytes(f"gt-{seq}-{frame}".encode("utf-8"))
    (ds_dir / "dataset_metadata.mat").write_bytes(b"MATLAB 5.0 synthetic metadata")
    return ds_dir


def _list_tar_members(archive_path: Path) -> list[str]:
    with tarfile.open(archive_path, "r:gz") as tf:
        return [m.name for m in tf.getmembers()]


class TestPackageRange2dsftDataset(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp_dir.name)
        self.dataset_root = self.base / "dataset_range_2dsft"
        self.output_dir = self.base / "dataset_range_2dsft_archives"
        self.dataset_root.mkdir()
        _create_synthetic_dataset(self.dataset_root, "range_2d_sft_demo_a")
        _create_synthetic_dataset(self.dataset_root, "range_2d_sft_demo_b")

    def tearDown(self) -> None:
        self.tmp_dir.cleanup()

    def test_initial_packaging_structure(self) -> None:
        rc = pkg.main(
            [
                "--dataset-root",
                str(self.dataset_root),
                "--output-dir",
                str(self.output_dir),
                "--verify",
            ]
        )
        self.assertEqual(rc, 0)

        gt_tar = self.output_dir / "GT.tar.gz"
        a_tar = self.output_dir / "range_2d_sft_demo_a.tar.gz"
        b_tar = self.output_dir / "range_2d_sft_demo_b.tar.gz"
        manifest_file = self.output_dir / "package_manifest.json"
        for p in (gt_tar, a_tar, b_tar, manifest_file):
            self.assertTrue(p.is_file(), f"缺少输出文件：{p}")

        gt_members = _list_tar_members(gt_tar)
        for member in gt_members:
            self.assertNotIn("\\", member)
            self.assertFalse(member.startswith("./"))
            self.assertTrue(member == "GT" or member.startswith("GT/"))
            self.assertNotIn("LQ", member)
            self.assertNotIn("dataset_metadata.mat", member)
        self.assertIn("GT/seq_001/000.png", gt_members)

        for ds_name, tar_path in (
            ("range_2d_sft_demo_a", a_tar),
            ("range_2d_sft_demo_b", b_tar),
        ):
            members = _list_tar_members(tar_path)
            for member in members:
                self.assertNotIn("\\", member)
                self.assertFalse(member.startswith("./"))
                self.assertNotIn("/GT", member)
                self.assertFalse(member == "GT" or member.startswith("GT/"))
            self.assertIn(f"{ds_name}/LQ/seq_001/000.png", members)
            self.assertIn(f"{ds_name}/dataset_metadata.mat", members)

        manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
        self.assertIn("GT.tar.gz", manifest["archives"])
        self.assertIn("range_2d_sft_demo_a.tar.gz", manifest["archives"])
        self.assertIn("range_2d_sft_demo_b.tar.gz", manifest["archives"])

    def test_auto_skip_existing_archives_and_gt(self) -> None:
        args = [
            "--dataset-root",
            str(self.dataset_root),
            "--output-dir",
            str(self.output_dir),
        ]
        self.assertEqual(pkg.main(args), 0)

        targets = [
            self.output_dir / "GT.tar.gz",
            self.output_dir / "range_2d_sft_demo_a.tar.gz",
            self.output_dir / "range_2d_sft_demo_b.tar.gz",
        ]
        # 显式将 mtime 调回过去，避免高并发/粗粒度时间戳影响跳过判断。
        past_ns = 1_700_000_000_000_000_000
        for p in targets:
            os.utime(p, ns=(past_ns, past_ns))
        mtimes_before = {p.name: p.stat().st_mtime_ns for p in targets}

        # 即使删掉 manifest，脚本也应依据真实 .tar.gz 文件自动跳过。
        (self.output_dir / "package_manifest.json").unlink()
        self.assertEqual(pkg.main(args), 0)

        mtimes_after = {p.name: p.stat().st_mtime_ns for p in targets}
        self.assertEqual(mtimes_before, mtimes_after)

    def test_incremental_resume_and_stale_tmp_cleanup(self) -> None:
        args = [
            "--dataset-root",
            str(self.dataset_root),
            "--output-dir",
            str(self.output_dir),
        ]
        self.assertEqual(pkg.main(args), 0)

        gt_tar = self.output_dir / "GT.tar.gz"
        a_tar = self.output_dir / "range_2d_sft_demo_a.tar.gz"
        b_tar = self.output_dir / "range_2d_sft_demo_b.tar.gz"
        stale_tmp = self.output_dir / "range_2d_sft_demo_b.tar.gz.tmp"

        past_ns = 1_700_000_000_000_000_000
        os.utime(gt_tar, ns=(past_ns, past_ns))
        os.utime(a_tar, ns=(past_ns, past_ns))
        gt_mtime = gt_tar.stat().st_mtime_ns
        a_mtime = a_tar.stat().st_mtime_ns

        b_tar.unlink()
        stale_tmp.write_bytes(b"corrupted incomplete tmp")

        self.assertEqual(pkg.main(args), 0)
        self.assertEqual(gt_tar.stat().st_mtime_ns, gt_mtime)
        self.assertEqual(a_tar.stat().st_mtime_ns, a_mtime)
        self.assertFalse(stale_tmp.exists())
        self.assertTrue(pkg.is_valid_existing_archive(b_tar))

    def test_gt_mismatch_rejected(self) -> None:
        extra_seq = self.dataset_root / "range_2d_sft_demo_b" / "GT" / "seq_999"
        extra_seq.mkdir(parents=True)
        (extra_seq / "000.png").write_bytes(b"extra")

        rc = pkg.main(
            [
                "--dataset-root",
                str(self.dataset_root),
                "--output-dir",
                str(self.output_dir),
            ]
        )
        self.assertNotEqual(rc, 0)
        self.assertFalse((self.output_dir / "GT.tar.gz").exists())

    def test_dry_run_creates_nothing(self) -> None:
        missing_out = self.base / "nonexistent_archives"
        rc = pkg.main(
            [
                "--dataset-root",
                str(self.dataset_root),
                "--output-dir",
                str(missing_out),
                "--dry-run",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertFalse(missing_out.exists())

    def test_tarfile_fallback_backend(self) -> None:
        with mock.patch.object(
            pkg, "detect_tar_backend", return_value=("tarfile", None)
        ):
            rc = pkg.main(
                [
                    "--dataset-root",
                    str(self.dataset_root),
                    "--output-dir",
                    str(self.output_dir),
                    "--verify",
                ]
            )
        self.assertEqual(rc, 0)
        members = _list_tar_members(self.output_dir / "range_2d_sft_demo_a.tar.gz")
        self.assertIn("range_2d_sft_demo_a/LQ/seq_001/000.png", members)
        self.assertIn("range_2d_sft_demo_a/dataset_metadata.mat", members)
        self.assertFalse(any("GT" in m for m in members))

    def test_shared_gt_geometry_layout(self) -> None:
        shared_root = self.base / "dataset_range_2dsft_seg1024_step64_stride448"
        shared_out = self.base / "archives_shared"
        shared_gt = shared_root / "GT" / "seq_001"
        shared_gt.mkdir(parents=True)
        for frame in ("000.png", "001.png"):
            (shared_gt / frame).write_bytes(f"shared-gt-{frame}".encode("utf-8"))
        for ds_name in ("range_2d_sft_demo_a", "range_2d_sft_demo_b"):
            lq_seq = shared_root / ds_name / "LQ" / "seq_001"
            lq_seq.mkdir(parents=True)
            for frame in ("000.png", "001.png"):
                (lq_seq / frame).write_bytes(f"lq-{ds_name}-{frame}".encode("utf-8"))
            (shared_root / ds_name / "dataset_metadata.mat").write_bytes(b"meta")

        rc = pkg.main(
            [
                "--dataset-root",
                str(shared_root),
                "--output-dir",
                str(shared_out),
                "--verify",
            ]
        )
        self.assertEqual(rc, 0)
        gt_members = _list_tar_members(shared_out / "GT.tar.gz")
        self.assertIn("GT/seq_001/000.png", gt_members)
        a_members = _list_tar_members(shared_out / "range_2d_sft_demo_a.tar.gz")
        self.assertIn("range_2d_sft_demo_a/LQ/seq_001/000.png", a_members)
        self.assertIn("range_2d_sft_demo_a/dataset_metadata.mat", a_members)
        manifest = json.loads(
            (shared_out / "package_manifest.json").read_text(encoding="utf-8")
        )
        self.assertEqual(manifest["archives"]["GT.tar.gz"]["source_dataset"], "SHARED_GT")

    def test_top_level_defaults_and_cli_override(self) -> None:
        custom_root = self.base / "dataset_range_2dsft_custom"
        custom_root.mkdir()
        _create_synthetic_dataset(custom_root, "range_2d_sft_demo_a")
        expected_auto_out = self.base / "dataset_range_2dsft_custom_archives"

        # 验证不传命令行参数时直接生效顶层默认配置，且自动推导 <dataset_root>_archives。
        with (
            mock.patch.object(pkg, "DEFAULT_DATASET_ROOT", custom_root),
            mock.patch.object(pkg, "DEFAULT_OUTPUT_DIR", None),
            mock.patch.object(pkg, "DEFAULT_VERIFY", True),
            mock.patch.object(pkg, "DEFAULT_DRY_RUN", True),
        ):
            rc_dry = pkg.main([])
            self.assertEqual(rc_dry, 0)
            self.assertFalse(expected_auto_out.exists())

            # 命令行 --no-dry-run 应能覆盖顶层 DEFAULT_DRY_RUN=True
            rc_real = pkg.main(["--no-dry-run"])
            self.assertEqual(rc_real, 0)
            self.assertTrue((expected_auto_out / "GT.tar.gz").is_file())
            self.assertTrue((expected_auto_out / "range_2d_sft_demo_a.tar.gz").is_file())


if __name__ == "__main__":
    unittest.main()
