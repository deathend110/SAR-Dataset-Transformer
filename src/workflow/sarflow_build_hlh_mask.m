function mask = sarflow_build_hlh_mask(sequence)
%BUILD_HLH_MASK 按实际段长构造连续RC上的H-L-H空间选择掩膜。
% 有效逻辑区为H(seg1)-L(seg2)-H(seg3)，两端各扩展valid_margin列。
% true选择对齐后的RC_H，false选择RC_L；边界固定为两个。
if isfield(sequence, 'segment_length') && ~isempty(sequence.segment_length)
    raw_seg = double(sequence.segment_length(:).');
    if isscalar(raw_seg), segments = repmat(raw_seg, 1, 3); else, segments = raw_seg; end
elseif isfield(sequence, 'segment_lengths') && ~isempty(sequence.segment_lengths)
    segments = double(sequence.segment_lengths(:).');
else
    segments = repmat(double(sequence.logic_length) / 3, 1, 3);
end
if numel(segments) ~= 3 || any(segments < 1) || any(segments ~= round(segments)) || ...
        sum(segments) ~= sequence.logic_length
    error('scenePercentiles:HLHMaskSegments', ...
        'H-L-H段长必须为3个正整数且总和等于logic_length。');
end
logic_mask = false(1, sequence.logic_length);
logic_mask(1:segments(1)) = true;
logic_mask(segments(1) + segments(2) + 1:sequence.logic_length) = true;
full_mask = [ ...
    repmat(logic_mask(1), 1, sequence.valid_margin), ...
    logic_mask, ...
    repmat(logic_mask(end), 1, sequence.valid_margin)];
if numel(full_mask) ~= sequence.block_width
    error('scenePercentiles:HLHMaskLength', ...
        'H-L-H完整掩膜长度与连续回波块不一致。');
end
mask = struct("logic", logic_mask, "full", full_mask, ...
    "boundaries", find(diff(full_mask) ~= 0), "segment_lengths", segments);
end
