function [status, gt_complete] = sarflow_sequence_output(paths, key, name, n_frames, shared_gt)
%SARFLOW_SEQUENCE_OUTPUT 完整序列复用；支持变长帧与几何级共享GT的断点提交。
if nargin < 4 || isempty(n_frames), n_frames = 9; end
if nargin < 5 || isempty(shared_gt)
    shared_gt = isfield(paths, 'shared_gt') && logical(paths.shared_gt);
end
final_lq = fullfile(paths.dataset, key, "LQ", name);
if shared_gt
    final_gt = fullfile(paths.dataset, "GT", name);
    gt_complete = commit_role_if_staged( ...
        final_gt, ...
        fullfile(paths.checkpoints, "generation", "_shared_gt", name + ".mat"), ...
        fullfile(paths.cache, "generation", "_shared_gt", name), ...
        "_shared_gt", name, n_frames, "GT");
    lq_complete = commit_role_if_staged( ...
        final_lq, ...
        fullfile(paths.checkpoints, "generation", key, name + ".mat"), ...
        fullfile(paths.cache, "generation", key, name), ...
        key, name, n_frames, "LQ");
    if gt_complete && lq_complete
        status = "complete";
    else
        status = "missing";
    end
    return;
end

final_gt = fullfile(paths.dataset, key, "GT", name);
gt_complete = complete(final_gt, n_frames);
if complete(final_lq, n_frames) && gt_complete
    status = "complete";
    return;
end
checkpoint = fullfile(paths.checkpoints, "generation", key, name + ".mat");
if isfile(checkpoint)
    x = load(checkpoint, 'state'); state = x.state;
    if ~isequaln(state.sequence_name, string(name)) || ~isequaln(state.parameter_key, string(key))
        error('sarflow:SequenceCheckpoint', '序列提交断点不匹配。');
    end
    stage = fullfile(paths.cache, "generation", key, name);
    if ~gt_complete
        if isfolder(final_gt) || ~complete(fullfile(stage, "GT"), n_frames)
            error('sarflow:SequenceIncomplete', 'GT提交状态不完整。');
        end
        movefile(fullfile(stage, "GT"), final_gt);
        gt_complete = true;
    end
    if ~complete(final_lq, n_frames)
        if isfolder(final_lq) || ~complete(fullfile(stage, "LQ"), n_frames)
            error('sarflow:SequenceIncomplete', 'LQ提交状态不完整。');
        end
        movefile(fullfile(stage, "LQ"), final_lq);
    end
    state.phase = "complete";
    sarflow_atomic_save(checkpoint, struct("state", state));
    if isfolder(stage), rmdir(stage); end % 只移除提交后的空缓存目录。
    status = "complete";
elseif isfolder(final_lq) || isfolder(final_gt)
    error('sarflow:SequenceIncomplete', '存在无提交断点的残缺序列：%s', name);
else
    status = "missing";
end
end

function done = commit_role_if_staged(final_dir, checkpoint, stage_dir, expected_key, name, n_frames, role)
%COMMIT_ROLE_IF_STAGED 对共享GT或独立LQ执行单角色断点核验与原子目录提交。
if complete(final_dir, n_frames)
    done = true;
    return;
end
if isfile(checkpoint)
    x = load(checkpoint, 'state'); state = x.state;
    if ~isequaln(state.sequence_name, string(name)) || ~isequaln(state.parameter_key, string(expected_key))
        error('sarflow:SequenceCheckpoint', '%s提交断点不匹配。', role);
    end
    if isfolder(final_dir) || ~complete(stage_dir, n_frames)
        error('sarflow:SequenceIncomplete', '%s提交状态不完整：%s', role, name);
    end
    parent_dir = fileparts(final_dir);
    if ~isfolder(parent_dir), mkdir(parent_dir); end
    movefile(stage_dir, final_dir);
    state.phase = "complete";
    sarflow_atomic_save(checkpoint, struct("state", state));
    done = true;
elseif isfolder(final_dir)
    error('sarflow:SequenceIncomplete', '存在无提交断点的残缺%s序列：%s', role, name);
else
    done = false;
end
end

function yes = complete(folder, n_frames)
yes = false;
if ~isfolder(folder), return; end
files = dir(fullfile(folder, "*.png"));
yes = isequal(sort(string({files.name})), compose('%03d.png', 0:n_frames - 1));
end
