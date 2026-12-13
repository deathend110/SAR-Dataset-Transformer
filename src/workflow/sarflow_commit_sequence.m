function sarflow_commit_sequence(paths, key, name, lq, gt, metadata, shared_gt)
%SARFLOW_COMMIT_SEQUENCE 临时图像仅写cache，保存提交断点后再移动到最终目录。
% 支持按实际帧数写出，并在shared_gt=true时将GT原子提交到几何级共享目录。
if nargin < 7 || isempty(shared_gt)
    shared_gt = isfield(paths, 'shared_gt') && logical(paths.shared_gt);
end
n_frames = size(lq, 3);
if n_frames < 1 || ~isa(lq, 'uint8')
    error('sarflow:SequenceType', 'LQ必须是非空uint8序列。');
end
if ~shared_gt || ~isempty(gt)
    if ~isequal(size(lq), size(gt)) || ~isa(gt, 'uint8')
        error('sarflow:SequenceType', 'LQ/GT必须是同尺寸uint8序列。');
    end
end
[status, gt_done] = sarflow_sequence_output(paths, key, name, n_frames, shared_gt);
if status == "complete", return; end

context = fullfile(paths.checkpoints, "generation", key, "metadata.mat");
check_or_save_context(context, sarflow_parameters(metadata), "生成参数");

if shared_gt
    lq_parent = fullfile(paths.dataset, key, "LQ");
    if ~isfolder(lq_parent), mkdir(lq_parent); end
    gt_parent = fullfile(paths.dataset, "GT");
    if ~isfolder(gt_parent), mkdir(gt_parent); end

    if ~gt_done
        if isempty(gt)
            error('sarflow:SharedGTMissing', '共享GT尚未落盘，提交时必须提供GT帧：%s', name);
        end
        gt_context = fullfile(paths.checkpoints, "generation", "_shared_gt", "metadata.mat");
        check_or_save_context(gt_context, extract_shared_gt_parameters(metadata), "共享GT参数");
        gt_stage = fullfile(paths.cache, "generation", "_shared_gt", name);
        write_frames(gt_stage, gt, n_frames);
        gt_state = struct("parameter_key", "_shared_gt", "sequence_name", string(name), ...
            "n_frames", n_frames, "phase", "staged");
        sarflow_atomic_save(fullfile(paths.checkpoints, "generation", "_shared_gt", name + ".mat"), ...
            struct("state", gt_state));
    end

    lq_stage = fullfile(paths.cache, "generation", key, name);
    write_frames(lq_stage, lq, n_frames);
    lq_state = struct("parameter_key", string(key), "sequence_name", string(name), ...
        "n_frames", n_frames, "phase", "staged");
    sarflow_atomic_save(fullfile(paths.checkpoints, "generation", key, name + ".mat"), ...
        struct("state", lq_state));
    sarflow_sequence_output(paths, key, name, n_frames, true);
    return;
end

for role = ["LQ", "GT"]
    folder = fullfile(paths.dataset, key, role);
    if ~isfolder(folder), mkdir(folder); end
end
stage = fullfile(paths.cache, "generation", key, name);
for role = ["LQ", "GT"]
    folder = fullfile(stage, role);
    images = lq; if role == "GT", images = gt; end
    write_frames(folder, images, n_frames);
end
state = struct("parameter_key", string(key), "sequence_name", string(name), ...
    "n_frames", n_frames, "phase", "staged");
sarflow_atomic_save(fullfile(paths.checkpoints, "generation", key, name + ".mat"), struct("state", state));
sarflow_sequence_output(paths, key, name, n_frames, false);
end

function write_frames(folder, images, n_frames)
if ~isfolder(folder), mkdir(folder); end
for k = 1:n_frames
    imwrite(images(:, :, k), fullfile(folder, sprintf('%03d.png', k - 1)));
end
end

function check_or_save_context(context_path, current_params, label)
if isfile(context_path)
    old = load(context_path);
    if isfield(old, 'parameters')
        previous = old.parameters;
    elseif isfield(old, 'signature')
        previous = old.signature;
    else
        previous = struct();
    end
    sarflow_check_parameters(previous, current_params, label);
else
    sarflow_atomic_save(context_path, struct("parameters", current_params));
end
end

function params = extract_shared_gt_parameters(metadata)
%EXTRACT_SHARED_GT_PARAMETERS 共享GT仅依赖序列几何与成像/GT归一化参数，与SFT无关。
params = struct();
for name = ["scene_names", "sequence", "sequence_stride_columns", "sequence_stride_frames", "geometry_key"]
    if isfield(metadata, name)
        params.(name) = metadata.(name);
    end
end
if isfield(metadata, 'normalization_protocol')
    np = metadata.normalization_protocol;
    gt_proto = struct();
    for name = ["low_percentile", "high_percentile", "roi_size", "imaging"]
        if isfield(np, name), gt_proto.(name) = np.(name); end
    end
    params.normalization_protocol = gt_proto;
end
params = sarflow_parameters(params);
end
