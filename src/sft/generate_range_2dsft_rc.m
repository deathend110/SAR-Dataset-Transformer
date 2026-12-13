function RC_base = generate_range_2dsft_rc( ...
        signal, S60, acquisition, carrier, precomputed_signal_up)
%GENERATE_RANGE_2DSFT_RC 生成一条采集分支的60MHz基网格距离压缩结果。
% 流程：距离FFT上采样→二维SFT阈值→复1-bit量化→距离压缩→频谱回投影。
if nargin < 4
    carrier = [];
end
if nargin < 5
    precomputed_signal_up = [];
end
grid = resolve_range_grid(acquisition.q_total, size(signal), S60);
if isempty(precomputed_signal_up)
    signal_up = upsample_range_fft(signal, grid.upsampled_size(1));
else
    expected_size = [grid.upsampled_size(1), size(signal, 2)];
    if ~isnumeric(precomputed_signal_up) || ...
        ~ismatrix(precomputed_signal_up) || ...
            ~isequal(size(precomputed_signal_up), expected_size)
        error('rangeSFT:PrecomputedSignalUpSize', ...
            '预计算signal_up尺寸必须为[%d %d]。', ...
            expected_size(1), expected_size(2));
    end
    signal_up = precomputed_signal_up;
end
signal_up_size = size(signal_up);
if isempty(carrier)
    carrier = build_2dsft_carrier(grid, acquisition.threshold, S60, "separable");
end
if isstruct(carrier) && isfield(carrier, 'separable') && carrier.separable
    if ~isequal(carrier.size, signal_up_size)
        error('rangeSFT:CarrierSize', ...
            '预计算可分离SFT载波尺寸必须与上采样回波一致。');
    end
    % 分块叠加秩-1载波并直接1-bit量化，避免额外常驻整幅threshold矩阵。
    sigma_hat = sqrt(2 / pi) * mean(abs(signal_up(:)));
    amplitude = sigma_hat / (10 ^ (acquisition.threshold.STR_dB / 20));
    range_vec = amplitude * carrier.range;
    channel_1bit = complex(zeros(signal_up_size, 'like', real(signal_up)));
    chunk_cols = 256;
    for col_start = 1:chunk_cols:signal_up_size(2)
        col_end = min(col_start + chunk_cols - 1, signal_up_size(2));
        block_th = range_vec .* carrier.azimuth(col_start:col_end);
        channel_1bit(:, col_start:col_end) = quantize_1bit( ...
            signal_up(:, col_start:col_end) + block_th);
    end
    clear signal_up block_th range_vec
else
    threshold = build_2dsft_threshold( ...
        signal_up, grid, acquisition.threshold, S60, carrier);
    if ~isequal(size(signal_up), size(threshold))
        error('rangeSFT:ThresholdSize', ...
            '回波与二维SFT阈值尺寸不一致。');
    end
    channel_1bit = quantize_1bit(signal_up + threshold);
    clear signal_up threshold
end
tnrn_up = 2 * S60.R0 / S60.C + ...
    ((0:signal_up_size(1)-1).' - floor(signal_up_size(1) / 2)) ...
    / grid.Fs_up;
RC_up = Range_Compress(channel_1bit, S60.fc, tnrn_up, S60.gama, ...
    S60.R0, S60.C, grid.Fs_up, S60.Tp);
clear channel_1bit tnrn_up
RC_base = crop_range_spectrum(RC_up, size(signal, 1));
if ~isequal(size(RC_base), size(signal))
    error('rangeSFT:BaseRCSize', ...
        '距离压缩结果无法投影回60MHz基网格。');
end
end
