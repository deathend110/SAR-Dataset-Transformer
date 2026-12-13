function report = sarflow_compare_geometry(cfg, parameters, geometries, options)
%SARFLOW_COMPARE_GEOMETRY 同中心物理对齐对比不同H-L-H段长与步长的成像指标。
% 直接复用旧512统计(方案B)与已有锁定SFT参数，检查分段PSNR/SSIM、左右边界独立跳变及分位数截断率。
if nargin < 1 || isempty(cfg), cfg = range_2dsft_config(); end
directory_guard = setup_range_2dsft_paths(cfg); %#ok<NASGU>
if nargin < 3 || isempty(geometries)
    geometries = [ ...
        struct("segment_length", 512, "step", 128); ...
        struct("segment_length", 1024, "step", 128); ...
        struct("segment_length", 1024, "step", 64)];
end
if nargin < 4 || isempty(options), options = struct(); end
if ~isfield(options, 'per_scene'), options.per_scene = 2; end
if ~isfield(options, 'stats_root') || strlength(string(options.stats_root)) == 0
    base_cfg = cfg;
    base_cfg.sequence.segment_length = 512;
    base_cfg.sequence.step = 128;
    base_cfg.generate.stride_columns = 384;
    base_paths = sarflow_paths(base_cfg);
    options.stats_root = base_paths.stats;
end
if ~isfield(options, 'output_dir') || strlength(string(options.output_dir)) == 0
    options.output_dir = fullfile(cfg.results_root, "geometry_comparison");
end

fixed = sarflow_is_fixed(cfg);
param_list = normalize_parameter_list(parameters, fixed);
S60 = load(cfg.parameter_file_60);
[~, roi_columns] = sar_image_roi_indices(S60, cfg.sequence.roi_size);
patch_start = floor((numel(roi_columns) - cfg.sequence.patch_size) / 2) + 1;
patch_columns = roi_columns(patch_start + (0:cfg.sequence.patch_size - 1));

% 解析全部待测几何并计算最大块宽，确保所有几何可严格同中心对齐。
n_geom = numel(geometries);
geom_cfgs = cell(n_geom, 1);
geom_labels = strings(n_geom, 1);
max_block_width = 0;
for g = 1:n_geom
    gcfg = cfg;
    gcfg.sequence.segment_length = geometries(g).segment_length;
    gcfg.sequence.step = geometries(g).step;
    gcfg.generate.stride_columns = [];
    gcfg = sarflow_resolve_sequence(gcfg);
    geom_cfgs{g} = gcfg;
    geom_labels(g) = string(sprintf('seg%d_step%d_%df', ...
        gcfg.sequence.segment_length, gcfg.sequence.step, gcfg.sequence.n_frames));
    max_block_width = max(max_block_width, gcfg.sequence.block_width);
end

samples = pick_centered_samples(cfg, options.per_scene, max_block_width);
if ~isfolder(options.output_dir), mkdir(options.output_dir); end

details = table();
curve_records = struct([]);
for p_idx = 1:numel(param_list)
    params = param_list(p_idx);
    pair = make_range_sft_pair(params);
    scene_stats = load_scene_stats_map(options.stats_root, cfg.dataset_names, params, S60, fixed);
    param_key = scene_stats(1).ParameterKey;

    for g = 1:n_geom
        gcfg = geom_cfgs{g};
        s = gcfg.sequence;
        [grid_h, grid_l] = resolve_pair_grids(pair, s, S60, gcfg.nyquist_margin);
        [carrier_h, carrier_l] = sarflow_build_carriers(pair, grid_h, grid_l, S60);
        if ~fixed
            mask = sarflow_build_hlh_mask(s);
            frame_l_ratio = zeros(1, s.n_frames);
            for k = 1:s.n_frames
                cols = sarflow_frame_columns(s, k);
                frame_l_ratio(k) = mean(~mask.full(cols(patch_columns)));
            end
        else
            frame_l_ratio = nan(1, s.n_frames);
        end

        n_samples = height(samples);
        psnr_curves = nan(n_samples, s.n_frames);
        ssim_curves = nan(n_samples, s.n_frames);

        for j = 1:n_samples
            row = samples(j, :);
            st = scene_stats(row.SceneIdx);
            c_start = row.CenterCol - floor(s.block_width / 2);
            row.CStart = c_start;
            signal = sarflow_load_echo_block(row, S60, s.block_width, false);

            [RC_mix, mix_info] = sarflow_sequence_rc(signal, S60, pair, s, ...
                gcfg.energy_buffer, carrier_h, carrier_l);
            RC_gt = Range_Compress(signal, S60.fc, S60.tnrn, S60.gama, ...
                S60.R0, S60.C, S60.Fs, S60.Tp);

            lq_seq = zeros(s.patch_size, s.patch_size, s.n_frames, 'uint8');
            gt_seq = zeros(s.patch_size, s.patch_size, s.n_frames, 'uint8');
            lq_below = 0; lq_above = 0; gt_below = 0; gt_above = 0;
            total_roi_pixels = s.n_frames * s.roi_size ^ 2;
            frame_psnr = zeros(1, s.n_frames);
            frame_ssim = zeros(1, s.n_frames);

            for k = 1:s.n_frames
                cols = sarflow_frame_columns(s, k);
                lq_roi = focus_base_rc(RC_mix(:, cols), S60, s.roi_size);
                gt_roi = focus_base_rc(RC_gt(:, cols), S60, s.roi_size);
                lq_below = lq_below + sum(lq_roi(:) < st.Input.VMin);
                lq_above = lq_above + sum(lq_roi(:) > st.Input.VMax);
                gt_below = gt_below + sum(gt_roi(:) < st.GT.VMin);
                gt_above = gt_above + sum(gt_roi(:) > st.GT.VMax);
                lq_seq(:, :, k) = sarflow_normalize_frame(lq_roi, st.Input, s.patch_size);
                gt_seq(:, :, k) = sarflow_normalize_frame(gt_roi, st.GT, s.patch_size);
                frame_psnr(k) = double(psnr(lq_seq(:, :, k), gt_seq(:, :, k)));
                frame_ssim(k) = double(ssim(lq_seq(:, :, k), gt_seq(:, :, k)));
            end
            psnr_curves(j, :) = frame_psnr;
            ssim_curves(j, :) = frame_ssim;
            seq_m = sarflow_sequence_metrics(lq_seq, gt_seq, gcfg, S60);

            if ~fixed
                pure_h = frame_l_ratio <= 1e-3;
                pure_l = frame_l_ratio >= 0.99;
                trans = ~pure_h & ~pure_l;
                pure_h_psnr = mean(frame_psnr(pure_h), 'omitnan');
                pure_h_ssim = mean(frame_ssim(pure_h), 'omitnan');
                trans_psnr = mean(frame_psnr(trans), 'omitnan');
                trans_ssim = mean(frame_ssim(trans), 'omitnan');
                pure_l_psnr = mean(frame_psnr(pure_l), 'omitnan');
                pure_l_ssim = mean(frame_ssim(pure_l), 'omitnan');
                left_jump = mix_info.boundary_jump_db_each(1);
                right_jump = mix_info.boundary_jump_db_each(2);
                max_side_jump = max(abs(mix_info.boundary_jump_db_each));
            else
                pure_h_psnr = NaN; pure_h_ssim = NaN;
                trans_psnr = NaN; trans_ssim = NaN;
                pure_l_psnr = NaN; pure_l_ssim = NaN;
                left_jump = NaN; right_jump = NaN; max_side_jump = NaN;
            end

            one = table( ...
                param_key, geom_labels(g), s.segment_length, s.step, s.n_frames, ...
                row.Scene, row.File, c_start, ...
                seq_m.MeanPSNR, seq_m.MeanSSIM, seq_m.WorstSSIM, seq_m.LRegionSSIM, ...
                pure_h_psnr, pure_h_ssim, trans_psnr, trans_ssim, pure_l_psnr, pure_l_ssim, ...
                seq_m.BrightScattererError, seq_m.BoundaryGradientExcess, seq_m.OverlapExcessSSIMLoss, ...
                mix_info.scale_factor, left_jump, right_jump, max_side_jump, ...
                100 * lq_below / total_roi_pixels, 100 * lq_above / total_roi_pixels, ...
                100 * gt_below / total_roi_pixels, 100 * gt_above / total_roi_pixels, ...
                'VariableNames', [ ...
                "ParameterKey", "Geometry", "SegmentLength", "Step", "NFrames", ...
                "Scene", "File", "CStart", ...
                "MeanPSNR", "MeanSSIM", "WorstSSIM", "LRegionSSIM", ...
                "PureH_PSNR", "PureH_SSIM", "Trans_PSNR", "Trans_SSIM", "PureL_PSNR", "PureL_SSIM", ...
                "BrightScattererError", "BoundaryGradientExcess", "OverlapExcessSSIMLoss", ...
                "ScaleFactor", "LeftJumpDB", "RightJumpDB", "MaxAbsSideJumpDB", ...
                "LQ_BelowVMinPct", "LQ_AboveVMaxPct", "GT_BelowVMinPct", "GT_AboveVMaxPct"]);
            if isempty(details), details = one; else, details = [details; one]; end %#ok<AGROW>
            clear signal RC_mix RC_gt lq_seq gt_seq
        end

        rec = struct( ...
            "ParameterKey", param_key, ...
            "Geometry", geom_labels(g), ...
            "NFrames", s.n_frames, ...
            "AxisNorm", linspace(0, 1, s.n_frames), ...
            "PSNRMean", mean(psnr_curves, 1), ...
            "SSIMMean", mean(ssim_curves, 1));
        if isempty(curve_records), curve_records = rec; else, curve_records(end + 1) = rec; end %#ok<AGROW>
    end
    plot_normalized_curves(curve_records, param_key, options.output_dir);
end

summary = summarize_comparison(details);
writetable(details, fullfile(options.output_dir, "geometry_comparison_details.csv"));
writetable(summary, fullfile(options.output_dir, "geometry_comparison_summary.csv"));
save(fullfile(options.output_dir, "geometry_comparison_report.mat"), ...
    'details', 'summary', 'curve_records', 'samples');
report = struct("details", details, "summary", summary, ...
    "curves", curve_records, "samples", samples, "output_dir", string(options.output_dir));
end

function list = normalize_parameter_list(parameters, fixed)
if istable(parameters)
    n = height(parameters);
    list = repmat(sarflow_statistics("parameter_struct", parameters(1, :)), n, 1);
    for k = 2:n
        list(k) = sarflow_statistics("parameter_struct", parameters(k, :));
    end
elseif isstruct(parameters)
    list = parameters(:);
    for k = 1:numel(list)
        if ~isfield(list(k), 'Method'), list(k).Method = "Range_2D_SFT"; end
        if fixed ~= isfield(list(k), 'Q')
            error('sarflow:CompareMode', '对比参数与当前sampling_mode不一致。');
        end
    end
else
    error('sarflow:CompareParams', 'parameters必须为table或struct数组。');
end
end

function samples = pick_centered_samples(cfg, per_scene, max_block_width)
%PICK_CENTERED_SAMPLES 每场景均匀抽取轨迹并选定所有待测几何共享的物理中心列。
inventory = sarflow_statistics("build_scene_manifest", cfg, 1);
samples = table();
for scene_idx = 1:numel(cfg.dataset_names)
    scene = cfg.dataset_names(scene_idx);
    rows = inventory(inventory.Scene == scene, :);
    if height(rows) < per_scene
        error('sarflow:CompareInsufficient', '场景%s轨迹数量不足%d条。', scene, per_scene);
    end
    pos = ceil(((1:per_scene) - 0.5) / per_scene * height(rows));
    chosen = rows(pos, :);
    centers = zeros(per_scene, 1);
    for j = 1:per_scene
        raw_w = chosen.RawWidth(j);
        min_center = floor(max_block_width / 2) + 1;
        max_center = raw_w - max_block_width + floor(max_block_width / 2) + 1;
        if max_center < min_center
            error('sarflow:CompareEchoTooShort', '轨迹%s宽度不足以覆盖最大块宽%d。', ...
                chosen.File(j), max_block_width);
        end
        centers(j) = round(min_center + (j - 0.5) / per_scene * (max_center - min_center));
    end
    chosen.CenterCol = centers;
    if isempty(samples), samples = chosen; else, samples = [samples; chosen]; end %#ok<AGROW>
end
end

function stats_list = load_scene_stats_map(stats_root, scenes, params, S60, fixed)
root = string(stats_root);
if fixed
    first_key = sarflow_statistics("make_scene_key", scenes(1));
    if ~isfile(fullfile(root, first_key + ".mat")) && isfolder(fullfile(root, "fixed_q"))
        root = fullfile(root, "fixed_q");
    end
end
empty = struct("Scene", "", "ParameterKey", "", "Input", struct(), "GT", struct());
stats_list = repmat(empty, numel(scenes), 1);
for k = 1:numel(scenes)
    scene_key = sarflow_statistics("make_scene_key", scenes(k));
    file_path = fullfile(root, scene_key + ".mat");
    loaded = load(file_path, 'scene_stats');
    st = loaded.scene_stats;
    sarflow_check_parameters(st.protocol.imaging, S60, "对比统计成像参数");
    pkey = sarflow_statistics("make_parameter_key", params, st.protocol);
    keys = string({st.entries.parameter_key});
    match = find(keys == pkey);
    if numel(match) ~= 1
        error('sarflow:CompareStatsMissing', '场景%s缺少参数键%s的已有统计。', scenes(k), pkey);
    end
    stats_list(k) = struct("Scene", string(scenes(k)), "ParameterKey", pkey, ...
        "Input", st.entries(match).input_stats, "GT", st.gt);
end
end

function summary = summarize_comparison(details)
summary = table();
pairs = unique(details(:, ["ParameterKey", "Geometry"]), 'rows', 'stable');
metric_cols = ["MeanPSNR", "MeanSSIM", "WorstSSIM", "LRegionSSIM", ...
    "PureH_PSNR", "PureH_SSIM", "Trans_PSNR", "Trans_SSIM", "PureL_PSNR", "PureL_SSIM", ...
    "BrightScattererError", "BoundaryGradientExcess", "OverlapExcessSSIMLoss", ...
    "ScaleFactor", "LeftJumpDB", "RightJumpDB", "MaxAbsSideJumpDB", ...
    "LQ_BelowVMinPct", "LQ_AboveVMaxPct", "GT_BelowVMinPct", "GT_AboveVMaxPct"];
for k = 1:height(pairs)
    mask = details.ParameterKey == pairs.ParameterKey(k) & details.Geometry == pairs.Geometry(k);
    sub = details(mask, :);
    row = table(sub.ParameterKey(1), sub.Geometry(1), sub.SegmentLength(1), ...
        sub.Step(1), sub.NFrames(1), height(sub), ...
        'VariableNames', ["ParameterKey", "Geometry", "SegmentLength", "Step", "NFrames", "Samples"]);
    for col = metric_cols
        row.(col) = mean(sub.(col), 'omitnan');
    end
    row.MaxSideJumpDB_Worst = max(sub.MaxAbsSideJumpDB, [], 'omitnan');
    if isempty(summary), summary = row; else, summary = [summary; row]; end %#ok<AGROW>
end
end

function plot_normalized_curves(records, param_key, output_dir)
sub = records(string({records.ParameterKey}) == param_key);
if isempty(sub), return; end
fig = figure('Color', 'w', 'Position', [100 100 1000 420], 'Visible', 'off');
cleanup = onCleanup(@() close(fig));
tiledlayout(1, 2, 'Padding', 'compact', 'TileSpacing', 'compact');

nexttile; hold on; grid on; box on;
labels = strings(1, numel(sub));
for k = 1:numel(sub)
    plot(sub(k).AxisNorm, sub(k).PSNRMean, 'o-', 'LineWidth', 1.6, 'MarkerSize', 4);
    labels(k) = sub(k).Geometry;
end
xlabel('归一化序列位置 [0, 1]'); ylabel('PSNR (dB)');
title('PSNR 曲线对比', 'Interpreter', 'none');
legend(labels, 'Interpreter', 'none', 'Location', 'best');

nexttile; hold on; grid on; box on;
for k = 1:numel(sub)
    plot(sub(k).AxisNorm, sub(k).SSIMMean, 'o-', 'LineWidth', 1.6, 'MarkerSize', 4);
end
xlabel('归一化序列位置 [0, 1]'); ylabel('SSIM');
title('SSIM 曲线对比', 'Interpreter', 'none');
legend(labels, 'Interpreter', 'none', 'Location', 'best');

print(fig, char(fullfile(output_dir, "curve_compare_" + param_key + ".png")), '-dpng', '-r220');
end
