function sarflow_write_contact(cfg,role,key,scene,lq,gt)
%SARFLOW_WRITE_CONTACT 只由锁定候选和确认阶段输出代表图。
% 帧数不超过12时保持全帧单行输出；长序列均匀抽样9帧(含首尾和中点)防止图像过宽。
p=sarflow_paths(cfg);directory=fullfile(p.diagnostics,role,key);
if ~isfolder(directory),mkdir(directory);end
n = size(lq, 3);
if n > 12
    idx = unique(round(linspace(1, n, 9)), 'stable');
    lq = lq(:, :, idx);
    gt = gt(:, :, idx);
end
imwrite([reshape(lq,cfg.sequence.patch_size,[]);reshape(gt,cfg.sequence.patch_size,[])], ...
    fullfile(directory,scene+"_contact.png"));
end
