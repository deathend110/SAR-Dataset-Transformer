# SAR Dataset Transformer

将外部复数SAR回波转换为九帧H-L-H或固定Q配对数据集，支持参数筛选、独立确认、正式场景归一化统计、PNG生成及全量指标评价。

## 目录

- 根目录：配置和公共运行入口。
- `src/`：普通MATLAB函数目录；`tests/`：轻量测试；`docs/`：使用说明。
- `inputs/`：成像参数和参考参数设置。
- `dataset_range_2dsft/<完整参数键>/LQ、GT`：最终九帧序列及数据集metadata。
- `results_range_2dsft/`：报告、正式统计、断点、缓存及诊断图，按用途分目录。

## 开始使用

在MATLAB编辑器中打开 `start_range_2dsft.m`，修改顶部参数区，然后点击“运行”，无需命令行操作。脚本默认对 `QH=3、QL=2` 执行完整流程；只需预检时，将脚本中的 `cfg.stage` 改为 `"preflight"`。

固定Q对照只需在脚本顶部设置`cfg.sampling_mode="fixed_q"`，并设置`cfg.search.fixed_q_values=[2,2.5,3]`。每个Q会独立搜索跨场景共享参数，再自动衔接统计、生成和评估；九帧均使用同一个Q，不做H/L混合。

搜索和确认默认使用8GiB会话缓存，可在脚本中修改`cfg.search_runtime.cache_gb`；该值不限制MATLAB总内存。现有合法完整检查点继续复用，中断最多重算当前候选的当前场景；缓存容量变化不使进度失效。恢复只核对实际计算参数，不检查完整签名、版本、路径或时间戳；旧格式缺少指标版本标记不影响完整结果复用。

启动脚本调用统一工作流，不包含另一套处理逻辑。详细阶段用法与恢复说明见[工作流说明](docs/WORKFLOW_USAGE.md)。

## 灵活序列几何与共享 GT

- 在 MATLAB 编辑器中打开 `start_range_2dsft_flexible.m`，修改顶部段长、步长、倍率组与 `RUN_ACTION` 即可运行（默认 `preflight` 仅校验不成像，正式生产改为 `"generate_and_evaluate"`）。
- 在 `cfg.sequence` 中可自由组合 H-L-H 单段长度 `segment_length`（如 `512 / 768 / 1024`）与帧间步长 `step`（如 `128 / 64 / 32`），程序自动推导 `logic_length`、`block_width` 与 `n_frames`，消除固定九帧硬编码。
- 序列间固定像素步长 `cfg.generate.stride_columns` 默认按 `512 - step` 自动计算（可手动覆盖为任意 `step` 整数倍）。
- 默认旧协议（`512 / step=128 / stride=384`）保持原 `dataset_range_2dsft/` 与 `results_range_2dsft/` 路径完全不变；其余新几何自动隔离至 `dataset_range_2dsft_<geometry_key>/` 与 `results_range_2dsft_<geometry_key>/`，并默认启用几何级共享 `GT/` 目录（`<dataset_root>/GT/`），同时支持通过 `cfg.generate.reuse_stats_root` 跨几何复用旧 512 场景分位数。
- 轻量同中心几何对比入口：`run_range_2dsft_compare_geometry`。

## 数据集打包

在仓库根目录直接运行（或直接修改 `script/package_range_2dsft_dataset.py` 顶部默认配置后无参运行）：

```powershell
python script/package_range_2dsft_dataset.py
```

脚本默认读取 `dataset_range_2dsft/` 下的各个数据集，并在同级 `<dataset_root>_archives/`（默认 `dataset_range_2dsft_archives/`）中输出：

- `<dataset>.tar.gz`：逐个打包每个数据集的 `<dataset>/LQ/` 与 `<dataset>/dataset_metadata.mat`（不含 `GT/`）。
- `GT.tar.gz`：在外部单独保留一份共享的 `GT/` 压缩包（同时兼容几何级共享 `GT/` 与旧独立 `GT/` 布局）。
- 自动检测目标目录中已存在的有效 `.tar.gz` 文件（包含 `GT.tar.gz`）并跳过，支持断点续打与增量打包；常用选项包括 `--dataset-root`、`--output-dir`、`--dry-run`、`--verify`、`--force`、`--compress-level`（所有布尔选项均支持 `--no-*` 覆盖顶层默认值）。

## 数据集批量下采样

使用 `script/resize_dataset.py` 将指定数据集目录中的所有 PNG 帧批量重存为指定尺寸（如 `128×128`），保留原目录层级与 `.mat` 元数据，同时兼容几何级共享 `GT/` 与旧独立 `GT/` 布局：

```powershell
# 先执行干跑统计待处理序列与图片数（不写盘）
python script/resize_dataset.py --input-dir "G:\MATLAB-G\SAR Dataset Transformer\dataset_range_2dsft_seg512_step32_stride480" --size 128 --dry-run

# 正式运行（默认输出至同级 *_128x128 目录，支持断点续传与多进程并行）
python script/resize_dataset.py --input-dir "G:\MATLAB-G\SAR Dataset Transformer\dataset_range_2dsft_seg512_step32_stride480" --size 128 --method bicubic
```

- 常用选项：`--size`（如 `128` 或 `128x128`）、`--method`（`bicubic`/`box`/`bilinear`/`lanczos`/`nearest`）、`--output-dir`、`--datasets`、`--skip-gt`、`--workers`、`--verify-size`、`--force`、`--dry-run`。
- 也可直接修改脚本顶部默认配置常量后不带参数运行；输出目录可直接交给 `script/package_range_2dsft_dataset.py --dataset-root <output_dir>` 打包。
