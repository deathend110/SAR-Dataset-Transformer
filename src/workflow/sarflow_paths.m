function p = sarflow_paths(cfg)
%SARFLOW_PATHS 最终数据、正式报告、断点与可再生缓存分别管理。
% 非默认序列几何自动隔离到独立兄弟目录，不覆盖既有512/128/384产物。
[~, info] = sarflow_resolve_sequence(cfg);
results_root = string(cfg.results_root);
dataset_root = string(cfg.dataset_root);
if strlength(info.geometry_key) > 0
    suffix = "_" + info.geometry_key;
    if ~endsWith(results_root, suffix)
        results_root = results_root + suffix;
    end
    if ~endsWith(dataset_root, suffix)
        dataset_root = dataset_root + suffix;
    end
end
p.geometry_key = info.geometry_key;
p.shared_gt = info.shared_gt;
p.root = results_root;
p.dataset = dataset_root;
p.shared_gt_root = fullfile(p.dataset, "GT");
p.protocol = fullfile(p.root, "protocol");
p.search = fullfile(p.root, "search");
p.confirmation = fullfile(p.root, "confirmation");
p.stats = fullfile(p.root, "normalization");
p.evaluation = fullfile(p.root, "evaluation");
p.diagnostics = fullfile(p.root, "diagnostics");
p.checkpoints = fullfile(p.root, "checkpoints");
p.cache = fullfile(p.root, "cache");
if sarflow_is_fixed(cfg)
    for name = ["protocol", "search", "confirmation", "stats", "diagnostics", "checkpoints", "cache"]
        p.(name) = fullfile(p.(name), "fixed_q");
    end
end
p.lock = fullfile(p.search, "locked_parameters.mat");
end
