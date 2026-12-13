function [lq, gt, gt_cache] = sarflow_render_sequence(signal, S60, pair, cfg, input_stats, gt_stats, carriers, gt_cache)
%RENDER_SEQUENCE 搜索与确认使用正式成像流程；GT缓存只保留一条序列。
[RC_mix, ~] = sarflow_sequence_rc(signal, S60, pair, cfg.sequence, ...
    cfg.energy_buffer, carriers.H, carriers.L);
s = cfg.sequence;
lq = zeros(s.patch_size, s.patch_size, s.n_frames, 'uint8');
if isempty(gt_cache)
    gt_cache = zeros(size(lq), 'uint8'); build_gt = true;
    RC_gt = Range_Compress(signal, S60.fc, S60.tnrn, S60.gama, S60.R0, S60.C, S60.Fs, S60.Tp);
else
    build_gt = false;
end
for k = 1:s.n_frames
    columns = sarflow_frame_columns(s, k);
    roi = focus_base_rc(RC_mix(:, columns), S60, s.roi_size);
    lq(:,:,k) = sarflow_normalize_frame(roi, input_stats, s.patch_size);
    if build_gt
        roi = focus_base_rc(RC_gt(:, columns), S60, s.roi_size);
        gt_cache(:,:,k) = sarflow_normalize_frame(roi, gt_stats, s.patch_size);
    end
end
gt = gt_cache;
end
