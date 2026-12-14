%% Range+2D-SFT 灵活几何数据集启动脚本
% 在MATLAB编辑器中打开本文件，修改顶部参数区后直接点击“运行”。
% 支持自由组合H-L-H段长(512/768/1024)、帧间步长(128/64/32)与序列固定像素间距，
% 自动按几何隔离目录、启用几何级共享GT，并默认复用旧512统计与已锁定SFT参数。
clc;

script_directory = string(fileparts(mfilename('fullpath')));
addpath(script_directory);
cfg = range_2dsft_config();
directory_guard = setup_range_2dsft_paths(cfg); %#ok<NASGU>

%% ============================= 参数区 ==================================
% 执行模式：
%   "preflight"             仅校验几何、目录隔离、锁定参数与统计文件，不运行成像（默认安全项）
%   "compare"               运行7场景同中心轻量成像对比（验证分段PSNR/SSIM与截断率）
%   "generate"              直接生成所选倍率组的LQ与几何级共享GT
%   "evaluate"              对已生成数据集执行全量PSNR/SSIM评估与曲线绘制
%   "generate_and_evaluate" 顺序执行生成与全量评估（推荐正式生产模式）
%   "full_workflow"         在新几何隔离目录下从头执行search→confirm→stats→generate→evaluate
RUN_ACTION = "preflight";

% 序列几何（帧数由段长与步长自动推导，无需手填）：
%   SEGMENT_LENGTH: 512 / 768 / 1024，或三段向量[H_left, L_mid, H_right]
%   FRAME_STEP:     128 / 64 / 32（帧间固定像素步长）
%   STRIDE_COLUMNS: []表示默认512-FRAME_STEP；也可手填任意FRAME_STEP正整数倍（如384/512/768）
SEGMENT_LENGTH = 1024;
FRAME_STEP = 64;
STRIDE_COLUMNS = [];

% 采样模式与目标倍率组：
%   SAMPLING_MODE: "hlh"（H-L-H混合倍率）或 "fixed_q"（固定Q对照）
%   已有锁定参数的HL_PAIRS: [3,2]、[4,2]、[2.5,1.5]、[3.25,1.75]
%   已有锁定参数的FIXED_Q_VALUES: [2, 2.5, 3]
SAMPLING_MODE = "hlh";
HL_PAIRS = [3, 2];
FIXED_Q_VALUES = [2, 2.5, 3];

% 统计与性能优化开关：
%   REUSE_LEGACY_STATS: true复用旧512场景分位数(方案B)；false使用当前新几何统计目录
%   SHARED_GT:          []按默认(新几何自动启用几何级共享GT，旧512/128/384保持独立GT)
%   RANGE_FFT_CACHE:    []按默认(新几何自动启用跨序列重叠列距离FFT缓存)
REUSE_LEGACY_STATS = true;
SHARED_GT = [];
RANGE_FFT_CACHE = [];

% 基础路径（非默认几何会自动附加 _seg*_step*_stride* 后缀，与旧目录严格隔离）：
cfg.data_root = "G:\MATLAB-G\SAR Full PSF";
cfg.parameter_file_60 = fullfile(script_directory, "inputs", "parameters", "FS60_params.mat");
cfg.dataset_root = fullfile(script_directory, "dataset_range_2dsft");
cfg.results_root = fullfile(script_directory, "results_range_2dsft");
LEGACY_STATS_ROOT = fullfile(cfg.results_root, "normalization");

% 使用的场景；删除某一项即可跳过该场景。
cfg.dataset_names = [ ...
    "SAR_Dataset_Bangkok_1", "SAR_Dataset_city1_histeq", ...
    "SAR_Dataset_city2_histeq", "SAR_Dataset_SAR_figure", ...
    "SAR_Dataset_filed", "SAR_Dataset_port", "SAR_Dataset_suburb"];

% 评估与对比选项：
cfg.evaluate.workers = 0;       % 0为串行；正整数为评估并行worker数
cfg.evaluate.chunk_size = 256;
COMPARE_PER_SCENE = 2;
COMPARE_GEOMETRIES = [ ...
    struct("segment_length", 512, "step", 128); ...
    struct("segment_length", SEGMENT_LENGTH, "step", 128); ...
    struct("segment_length", SEGMENT_LENGTH, "step", FRAME_STEP)];

%% ============================ 组装与执行 ================================
cfg.sampling_mode = SAMPLING_MODE;
cfg.search.hl_pairs = HL_PAIRS;
cfg.search.fixed_q_values = FIXED_Q_VALUES;
cfg.sequence.segment_length = SEGMENT_LENGTH;
cfg.sequence.step = FRAME_STEP;
cfg.generate.stride_columns = STRIDE_COLUMNS;
cfg.generate.shared_gt = SHARED_GT;
cfg.generate.range_fft_cache = RANGE_FFT_CACHE;

run_opts = struct( ...
    "action", string(RUN_ACTION), ...
    "reuse_legacy_stats", logical(REUSE_LEGACY_STATS), ...
    "legacy_stats_root", LEGACY_STATS_ROOT, ...
    "compare_per_scene", COMPARE_PER_SCENE, ...
    "compare_geometries", COMPARE_GEOMETRIES);

run_timer = tic;
[cfg, workflow_result] = dispatch_flexible_run(cfg, script_directory, run_opts);
clear directory_guard
fprintf('任务 %s 执行完成，用时 %.1f 分钟。\n', run_opts.action, toc(run_timer) / 60);

%% ============================== 本地函数 =================================
function [cfg, workflow_result] = dispatch_flexible_run(cfg, script_directory, run_opts)
if run_opts.reuse_legacy_stats
    reuse_root = string(run_opts.legacy_stats_root);
    if sarflow_is_fixed(cfg)
        first_key = sarflow_statistics("make_scene_key", cfg.dataset_names(1));
        fixed_sub = fullfile(reuse_root, "fixed_q");
        if isfile(fullfile(fixed_sub, first_key + ".mat"))
            reuse_root = fixed_sub;
        end
    end
    cfg.generate.reuse_stats_root = reuse_root;
else
    cfg.generate.reuse_stats_root = "";
end

[cfg, geom_info] = sarflow_resolve_sequence(cfg);
paths = sarflow_paths(cfg);

fprintf('================ Range+2D-SFT 灵活几何配置 ================\n');
fprintf('执行模式：%s | 采样模式：%s\n', run_opts.action, cfg.sampling_mode);
fprintf('几何标识：%s（旧默认协议=%d）\n', ...
    nonempty_label(geom_info.geometry_key, "legacy_512_step128_stride384"), geom_info.is_legacy);
fprintf('H-L-H段长：%s | logic_length=%d | block_width=%d\n', ...
    mat2str(geom_info.segment_lengths), geom_info.logic_length, geom_info.block_width);
fprintf('帧间步长：%d | 自动推导帧数：%d 帧 | 序列间步长：%d 列（%d 帧）\n', ...
    geom_info.step, geom_info.n_frames, geom_info.stride_columns, geom_info.stride_frames);
fprintf('共享GT：%d | 距离FFT缓存：%d | GT帧缓存容量：%d\n', ...
    cfg.generate.shared_gt, cfg.generate.range_fft_cache, cfg.generate.gt_cache_frames);
fprintf('数据集目录：%s\n', paths.dataset);
if cfg.generate.shared_gt
    fprintf('共享GT目录：%s\n', paths.shared_gt_root);
end
fprintf('结果目录：%s\n', paths.root);
if strlength(cfg.generate.reuse_stats_root) > 0
    fprintf('复用旧统计目录：%s\n', cfg.generate.reuse_stats_root);
else
    fprintf('统计目录：%s\n', paths.stats);
end

action = run_opts.action;
switch action
    case "full_workflow"
        if run_opts.reuse_legacy_stats
            error('sarflow:FullWorkflowStats', ...
                'full_workflow模式将从头执行搜索与统计，请将REUSE_LEGACY_STATS设为false。');
        end
        cfg.stage = "all";
        workflow_result = run_range_2dsft_workflow(cfg);
    case "preflight"
        sarflow_validate_roots(cfg);
        param_table = resolve_locked_parameters_for_run(cfg, script_directory);
        disp(param_table);
        verify_stats_availability(cfg, paths, param_table);
        fprintf('预检通过：几何、目录隔离、锁定参数及场景统计全部就绪。未运行成像。\n');
        workflow_result = struct("cfg", cfg, "geometry", geom_info, ...
            "paths", paths, "parameters", param_table);
    case "compare"
        param_table = resolve_locked_parameters_for_run(cfg, script_directory);
        disp(param_table);
        opts = struct("per_scene", run_opts.compare_per_scene, ...
            "stats_root", run_opts.legacy_stats_root);
        workflow_result = run_range_2dsft_compare_geometry( ...
            cfg, param_table, unique_geometries(run_opts.compare_geometries), opts);
        disp(workflow_result.summary);
    case {"generate", "evaluate", "generate_and_evaluate"}
        param_table = resolve_locked_parameters_for_run(cfg, script_directory);
        disp(param_table);
        if ~run_opts.reuse_legacy_stats && any(action == ["generate", "generate_and_evaluate"])
            run_range_2dsft_stats(cfg, param_table(:, sarflow_parameter_columns(sarflow_is_fixed(cfg))));
        end
        S60 = load(cfg.parameter_file_60);
        protocol = sarflow_statistics("build_protocol", cfg, S60, cfg.stats.blocks_per_file, ...
            cfg.low_percentile, cfg.high_percentile, cfg.sequence.roi_size, cfg.energy_buffer);
        output_roots = strings(height(param_table), 1);
        eval_results = cell(height(param_table), 1);
        for k = 1:height(param_table)
            p_struct = sarflow_statistics("parameter_struct", param_table(k, :));
            key = sarflow_statistics("make_parameter_key", p_struct, protocol);
            if any(action == ["generate", "generate_and_evaluate"])
                output_roots(k) = run_range_2dsft_generate(cfg, p_struct);
            else
                output_roots(k) = fullfile(paths.dataset, key);
            end
            if any(action == ["evaluate", "generate_and_evaluate"])
                eval_results{k} = run_range_2dsft_evaluate(cfg, key);
            end
        end
        workflow_result = struct("cfg", cfg, "geometry", geom_info, ...
            "paths", paths, "parameters", param_table, ...
            "output_roots", output_roots, "evaluation", {eval_results});
    otherwise
        error('sarflow:UnknownAction', '未知RUN_ACTION：%s', action);
end
end
function text = nonempty_label(value, fallback)
if strlength(string(value)) > 0, text = string(value); else, text = string(fallback); end
end

function list = unique_geometries(geoms)
keys = strings(numel(geoms), 1);
for k = 1:numel(geoms)
    keys(k) = string(sprintf('%s_%d', mat2str(geoms(k).segment_length), geoms(k).step));
end
[~, idx] = unique(keys, 'stable');
list = geoms(idx);
end

function selected = resolve_locked_parameters_for_run(cfg, repo_root)
%RESOLVE_LOCKED_PARAMETERS_FOR_RUN 从已有锁定记录与历史参考表中匹配当前倍率参数。
fixed = sarflow_is_fixed(cfg);
cols = sarflow_parameter_columns(fixed);
pool = collect_known_locked_parameters(cfg, repo_root, fixed, cols);
if fixed
    targets = cfg.search.fixed_q_values(:);
    selected = table();
    for k = 1:numel(targets)
        hit = find(abs(pool.Q - targets(k)) < 1e-12, 1);
        if isempty(hit)
            error('sarflow:MissingLockedParam', ...
                '未找到固定Q=%g的已有锁定参数，请先使用full_workflow执行搜索。', targets(k));
        end
        row = pool(hit, cols);
        if isempty(selected), selected = row; else, selected = [selected; row]; end %#ok<AGROW>
    end
else
    targets = cfg.search.hl_pairs;
    selected = table();
    for k = 1:size(targets, 1)
        hit = find(abs(pool.QHigh - targets(k, 1)) < 1e-12 & ...
            abs(pool.QLow - targets(k, 2)) < 1e-12, 1);
        if isempty(hit)
            error('sarflow:MissingLockedParam', ...
                '未找到QH=%g、QL=%g的已有锁定参数，请先使用full_workflow执行搜索。', ...
                targets(k, 1), targets(k, 2));
        end
        row = pool(hit, cols);
        if isempty(selected), selected = row; else, selected = [selected; row]; end %#ok<AGROW>
    end
end
end

function pool = collect_known_locked_parameters(cfg, repo_root, fixed, cols)
pool = table();
if fixed
    lock_candidates = [ ...
        fullfile(cfg.results_root, "search", "fixed_q", "locked_parameters.mat"); ...
        fullfile(sarflow_paths(cfg).search, "locked_parameters.mat")];
else
    lock_candidates = [ ...
        fullfile(cfg.results_root, "search", "locked_parameters.mat"); ...
        fullfile(sarflow_paths(cfg).search, "locked_parameters.mat")];
end
for p = unique(lock_candidates, 'stable').'
    if isfile(p)
        x = load(p, 'locked');
        if isfield(x, 'locked') && istable(x.locked) && all(ismember(cols, string(x.locked.Properties.VariableNames)))
            rows = x.locked(:, cols);
            if isempty(pool), pool = rows; else, pool = [pool; rows]; end %#ok<AGROW>
        end
    end
end
% 补充历史参考表中的H-L-H已锁定参数([4,2]、[2.5,1.5]、[3.25,1.75])。
if ~fixed
    hist_csv = fullfile(repo_root, "inputs", "reference", "locked_parameters_historical.csv");
    if isfile(hist_csv)
        hist_tbl = readtable(hist_csv);
        if ~ismember("Phi0", string(hist_tbl.Properties.VariableNames))
            hist_tbl.Phi0 = zeros(height(hist_tbl), 1);
        end
        if all(ismember(cols, string(hist_tbl.Properties.VariableNames)))
            rows = hist_tbl(:, cols);
            if isempty(pool), pool = rows; else, pool = [pool; rows]; end
        end
    end
end
if isempty(pool)
    error('sarflow:NoLockedPool', '找不到任何已有锁定参数文件。');
end
pool = unique(pool, 'rows', 'stable');
end

function verify_stats_availability(cfg, paths, param_table)
%VERIFY_STATS_AVAILABILITY 预检目标统计目录是否齐全并包含所选参数键。
stats_root = string(cfg.generate.reuse_stats_root);
if strlength(stats_root) == 0
    stats_root = paths.stats;
elseif sarflow_is_fixed(cfg)
    first_key = sarflow_statistics("make_scene_key", cfg.dataset_names(1));
    fixed_sub = fullfile(stats_root, "fixed_q");
    if isfile(fullfile(fixed_sub, first_key + ".mat"))
        stats_root = fixed_sub;
    end
end
if ~isfolder(stats_root)
    error('sarflow:StatsMissing', '找不到统计目录：%s', stats_root);
end
S60 = load(cfg.parameter_file_60);
protocol = sarflow_statistics("build_protocol", cfg, S60, cfg.stats.blocks_per_file, ...
    cfg.low_percentile, cfg.high_percentile, cfg.sequence.roi_size, cfg.energy_buffer);
expected_keys = sarflow_statistics("build_parameter_keys", param_table, protocol);
for scene = cfg.dataset_names
    scene_key = sarflow_statistics("make_scene_key", scene);
    mat_path = fullfile(stats_root, scene_key + ".mat");
    if ~isfile(mat_path)
        error('sarflow:SceneStatsMissing', '缺少场景统计文件：%s', mat_path);
    end
    loaded = load(mat_path, 'scene_stats');
    entry_keys = string({loaded.scene_stats.entries.parameter_key});
    missing = expected_keys(~ismember(expected_keys, entry_keys));
    if ~isempty(missing)
        error('sarflow:StatsKeyMissing', '场景%s统计缺少参数键：%s', scene, join(missing, ", "));
    end
end
end
