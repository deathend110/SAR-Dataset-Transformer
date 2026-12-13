function [cfg, info] = sarflow_resolve_sequence(cfg)
%SARFLOW_RESOLVE_SEQUENCE 由段长、帧间步长和序列间距统一推导合法序列几何。
% 消除9帧/128步长/2224宽度硬编码；默认旧协议(512/128/384)保持原路径兼容。
if ~isfield(cfg, 'sequence') || ~isstruct(cfg.sequence)
    error('sarflow:SequenceConfig', '配置缺少sequence结构体。');
end
s = cfg.sequence;
defaults = struct("signal_height", 1200, "signal_width", 1200, ...
    "patch_size", 512, "roi_size", 600);
for name = ["signal_height", "signal_width", "patch_size", "roi_size"]
    if ~isfield(s, name), s.(name) = defaults.(name); end
end
if ~isequal([s.signal_height, s.signal_width, s.patch_size, s.roi_size], [1200, 1200, 512, 600])
    error('sarflow:BaseImagingGeometry', ...
        '单帧成像窗口与ROI/Patch必须保持1200x1200、600与512。');
end
valid_margin = (s.signal_width - s.patch_size) / 2;
if valid_margin ~= round(valid_margin) || valid_margin < 0
    error('sarflow:ValidMargin', '无效的单帧成像边距。');
end

% 段长支持标量(如512/768/1024)或三段向量[H_left, L_mid, H_right]。
% 优先读取segment_length作为单一配置入口，避免重复修改派生字段。
if isfield(s, 'segment_length') && ~isempty(s.segment_length)
    raw_seg = double(s.segment_length(:).');
    if isscalar(raw_seg)
        segments = repmat(raw_seg, 1, 3);
    else
        segments = raw_seg;
    end
elseif isfield(s, 'segment_lengths') && ~isempty(s.segment_lengths)
    segments = double(s.segment_lengths(:).');
elseif isfield(s, 'logic_length') && ~isempty(s.logic_length)
    segments = repmat(double(s.logic_length) / 3, 1, 3);
else
    segments = [512, 512, 512];
end
if numel(segments) ~= 3 || any(~isfinite(segments)) || ...
        any(segments ~= round(segments)) || any(segments < 128)
    error('sarflow:SegmentLengths', ...
        'H-L-H三段长度必须为不小于128的正整数。');
end
if ~isfield(s, 'step') || ~isscalar(s.step) || ~isfinite(s.step) || ...
        s.step ~= round(s.step) || s.step < 1 || s.step >= s.patch_size
    error('sarflow:SequenceStep', '帧间步长step必须是小于patch_size的正整数。');
end
step = double(s.step);
if s.patch_size - step < 11
    error('sarflow:OverlapTooSmall', ...
        '相邻帧重叠宽度(patch_size - step=%d)不足11像素，无法计算SSIM。', ...
        s.patch_size - step);
end

logic_length = sum(segments);
if logic_length < s.patch_size
    error('sarflow:LogicLengthTooShort', '逻辑区总长不能小于patch_size。');
end
span = logic_length - s.patch_size;
if mod(span, step) ~= 0
    error('sarflow:StepNotDivisible', ...
        'logic_length - patch_size (%d)必须能被步长step (%d)整除。', span, step);
end
block_width = logic_length + 2 * valid_margin;
n_frames = span / step + 1;

s.segment_lengths = segments;
if all(segments == segments(1))
    s.segment_length = segments(1);
else
    s.segment_length = segments;
end
s.valid_margin = valid_margin;
s.logic_length = logic_length;
s.block_width = block_width;
s.n_frames = n_frames;
s.step = step;
cfg.sequence = s;

% 序列间固定像素步长：默认按512-step计算，允许显式覆盖为任意step整数倍。
if ~isfield(cfg, 'generate') || ~isstruct(cfg.generate)
    cfg.generate = struct();
end
g = cfg.generate;
if ~isfield(g, 'stride_columns') || isempty(g.stride_columns)
    stride_columns = 512 - step;
else
    stride_columns = double(g.stride_columns);
end
if ~isscalar(stride_columns) || ~isfinite(stride_columns) || ...
        stride_columns ~= round(stride_columns) || stride_columns < 1
    error('sarflow:StrideColumns', '序列间步长stride_columns必须为正整数。');
end
if mod(stride_columns, step) ~= 0
    error('sarflow:StrideAlignment', ...
        '序列间步长stride_columns (%d)必须为帧间步长step (%d)的整数倍，以保证帧网格与GT缓存对齐。', ...
        stride_columns, step);
end
stride_frames = stride_columns / step;

is_legacy = isequal(segments, [512, 512, 512]) && step == 128 && stride_columns == 384;
if is_legacy
    geometry_key = "";
else
    if all(segments == segments(1))
        seg_tag = sprintf('seg%d', segments(1));
    else
        seg_tag = sprintf('h%d_l%d_h%d', segments(1), segments(2), segments(3));
    end
    geometry_key = string(sprintf('%s_step%d_stride%d', seg_tag, step, stride_columns));
end

if ~isfield(g, 'gt_cache_frames') || isempty(g.gt_cache_frames) || g.gt_cache_frames <= 0
    % 容量覆盖一整条序列及相邻序列偏移，保证重叠GT帧在环形缓存内不被提前挤出。
    gt_cache_frames = max(32, n_frames + stride_frames);
else
    gt_cache_frames = double(g.gt_cache_frames);
    if ~isscalar(gt_cache_frames) || ~isfinite(gt_cache_frames) || ...
            gt_cache_frames ~= round(gt_cache_frames) || gt_cache_frames < 1
        error('sarflow:GTCacheSize', 'GT缓存容量必须为正整数。');
    end
end

if ~isfield(g, 'shared_gt') || isempty(g.shared_gt)
    % 旧协议保留每数据集独立GT兼容已有产物；新几何默认采用几何级共享GT。
    shared_gt = ~is_legacy;
else
    if ~isscalar(g.shared_gt) || ~islogical(g.shared_gt)
        error('sarflow:SharedGTFlag', 'generate.shared_gt必须为逻辑标量。');
    end
    shared_gt = g.shared_gt;
end

if ~isfield(g, 'range_fft_cache') || isempty(g.range_fft_cache)
    range_fft_cache = ~is_legacy;
else
    if ~isscalar(g.range_fft_cache) || ~islogical(g.range_fft_cache)
        error('sarflow:RangeFFTCacheFlag', 'generate.range_fft_cache必须为逻辑标量。');
    end
    range_fft_cache = g.range_fft_cache;
end

if ~isfield(g, 'reuse_stats_root') || isempty(g.reuse_stats_root)
    reuse_stats_root = "";
else
    reuse_stats_root = string(g.reuse_stats_root);
end

g.stride_columns = stride_columns;
g.stride_frames = stride_frames;
g.gt_cache_frames = gt_cache_frames;
g.shared_gt = shared_gt;
g.range_fft_cache = range_fft_cache;
g.reuse_stats_root = reuse_stats_root;
cfg.generate = g;
cfg.geometry_key = geometry_key;

info = struct( ...
    "is_legacy", is_legacy, ...
    "geometry_key", geometry_key, ...
    "segment_lengths", segments, ...
    "logic_length", logic_length, ...
    "block_width", block_width, ...
    "n_frames", n_frames, ...
    "step", step, ...
    "stride_columns", stride_columns, ...
    "stride_frames", stride_frames, ...
    "shared_gt", shared_gt);
end
