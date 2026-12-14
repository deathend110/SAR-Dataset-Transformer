classdef TestSarFlexibleGeometry < matlab.unittest.TestCase
    % 灵活H-L-H段长、步长、路径隔离、内核优化等价性及几何级共享GT回归测试。
    methods (TestClassSetup)
        function addPaths(t)
            repo = string(fileparts(fileparts(mfilename('fullpath'))));
            t.applyFixture(matlab.unittest.fixtures.PathFixture(repo));
            for name = ["workflow", "sampling", "sft", "sarproc", "utils", "compat"]
                t.applyFixture(matlab.unittest.fixtures.PathFixture(fullfile(repo, "src", name)));
            end
        end
    end

    methods (Test)
        function geometryDerivationAndPathIsolation(t)
            % 覆盖3种段长x3种步长共9组组合，核对帧数、块宽、默认步进与目录隔离。
            base = range_2dsft_config();
            [base_r, base_info] = sarflow_resolve_sequence(base);
            t.verifyTrue(base_info.is_legacy);
            t.verifyEqual(base_info.geometry_key, "");
            t.verifyEqual(base_r.sequence.n_frames, 9);
            t.verifyEqual(base_r.generate.stride_columns, 384);
            t.verifyFalse(base_r.generate.shared_gt);
            bp = sarflow_paths(base_r);
            t.verifyEqual(bp.dataset, base.dataset_root);
            t.verifyEqual(bp.root, base.results_root);

            expected = [ ...
                512, 128, 1536, 2224,  9, 384; ...
                512,  64, 1536, 2224, 17, 448; ...
                512,  32, 1536, 2224, 33, 480; ...
                768, 128, 2304, 2992, 15, 384; ...
                768,  64, 2304, 2992, 29, 448; ...
                768,  32, 2304, 2992, 57, 480; ...
                1024, 128, 3072, 3760, 21, 384; ...
                1024,  64, 3072, 3760, 41, 448; ...
                1024,  32, 3072, 3760, 81, 480];
            for k = 1:size(expected, 1)
                cfg = range_2dsft_config();
                cfg.sequence.segment_length = expected(k, 1);
                cfg.sequence.step = expected(k, 2);
                [resolved, info] = sarflow_resolve_sequence(cfg);
                t.verifyEqual(resolved.sequence.logic_length, expected(k, 3));
                t.verifyEqual(resolved.sequence.block_width, expected(k, 4));
                t.verifyEqual(resolved.sequence.n_frames, expected(k, 5));
                t.verifyEqual(resolved.generate.stride_columns, expected(k, 6));
                t.verifyGreaterThanOrEqual(resolved.generate.gt_cache_frames, expected(k, 5));
                mask = sarflow_build_hlh_mask(resolved.sequence);
                t.verifyEqual(mask.boundaries, [344 + expected(k, 1), 344 + 2 * expected(k, 1)]);
                p = sarflow_paths(resolved);
                if k == 1
                    t.verifyTrue(info.is_legacy);
                    t.verifyEqual(p.dataset, cfg.dataset_root);
                else
                    t.verifyFalse(info.is_legacy);
                    t.verifyTrue(resolved.generate.shared_gt);
                    t.verifyTrue(endsWith(p.dataset, "_" + info.geometry_key));
                    t.verifyTrue(endsWith(p.root, "_" + info.geometry_key));
                    % 手动传入已含后缀的路径不应重复叠加后缀。
                    again = resolved;
                    again.dataset_root = p.dataset;
                    again.results_root = p.root;
                    p2 = sarflow_paths(again);
                    t.verifyEqual(p2.dataset, p.dataset);
                    t.verifyEqual(p2.root, p.root);
                end
            end

            % 手动覆盖stride_columns为step整数倍应通过；非整数倍与非法步长应报错。
            custom = range_2dsft_config();
            custom.sequence.segment_length = 1024;
            custom.sequence.step = 32;
            custom.generate.stride_columns = 512;
            [custom_r, custom_info] = sarflow_resolve_sequence(custom);
            t.verifyEqual(custom_r.generate.stride_columns, 512);
            t.verifyEqual(custom_info.geometry_key, "seg1024_step32_stride512");

            bad = custom; bad.generate.stride_columns = 500;
            t.verifyError(@() sarflow_resolve_sequence(bad), 'sarflow:StrideAlignment');

            bad_step = range_2dsft_config(); bad_step.sequence.step = 48;
            t.verifyError(@() sarflow_resolve_sequence(bad_step), 'sarflow:StepNotDivisible');

            bad_overlap = range_2dsft_config(); bad_overlap.sequence.step = 512;
            t.verifyError(@() sarflow_resolve_sequence(bad_overlap), 'sarflow:SequenceStep');
        end

        function kernelOptimizationsMatchReference(t)
            % 验证Range_Compress广播优化、RCMC/SAR_Imaging缓存与秩-1载波分块量化严格等价。
            rng(2026);
            S = load(range_2dsft_config().parameter_file_60);
            echo_small = randn(S.nrn, 32) + 1i * randn(S.nrn, 32);
            actual_rc = Range_Compress(echo_small, S.fc, S.tnrn, S.gama, S.R0, S.C, S.Fs, S.Tp);
            % 原始展开参考实现
            [nrn, nan_cols] = size(echo_small);
            Hr = zeros(nrn, nan_cols);
            idx = (-fix(S.Tp * S.Fs)/2 + nrn/2 + 1):(fix(S.Tp * S.Fs)/2 + nrn/2);
            Hr(idx, :) = exp(1i * pi * S.gama * (S.tnrn(idx) - 2 * S.R0 / S.C).^2) * ones(1, nan_cols);
            ref_rc = fftshift(ifft(fftshift( ...
                fftshift(fft(fftshift(echo_small, 1), [], 1), 1) .* ...
                conj(fftshift(fft(fftshift(Hr, 1), [], 1), 1)), 1), [], 1), 1);
            t.verifyLessThan(max(abs(actual_rc - ref_rc), [], 'all'), 1e-11);

            % 秩-1可分离载波与传统全矩阵载波对比
            pair = make_range_sft_pair(struct("Method", "Range_2D_SFT", ...
                "QHigh", 3, "QLow", 2, "STRdB", -1, "FrOverBr", 1.3, "FaOverBa", 0.2, "Phi0", 0));
            seq = struct("signal_height", S.nrn, "block_width", 32);
            [gh, ~] = resolve_pair_grids(pair, seq, S, 0.98);
            c_mat = build_2dsft_carrier(gh, pair.H.threshold, S, "matrix");
            c_sep = build_2dsft_carrier(gh, pair.H.threshold, S, "separable");
            t.verifyTrue(c_sep.separable);
            t.verifyLessThan(max(abs(c_mat - (c_sep.range .* c_sep.azimuth)), [], 'all'), 1e-12);
            rc_mat = generate_range_2dsft_rc(echo_small, S, pair.H, c_mat);
            rc_sep = generate_range_2dsft_rc(echo_small, S, pair.H, c_sep);
            t.verifyLessThan(max(abs(rc_mat - rc_sep), [], 'all'), 1e-11);

            % 左右边界独立跳变字段校验
            H = [2 * ones(8, 128), ones(8, 128), 4 * ones(8, 128)];
            L = ones(8, 384);
            mask = [true(1, 128), false(1, 128), true(1, 128)];
            info = estimate_rc_alignment(H, L, mask, 64);
            t.verifyEqual(numel(info.boundary_jump_db_each), 2);
            t.verifyLessThan(abs(info.boundary_jump_db), 1e-10);
            t.verifyGreaterThan(abs(info.boundary_jump_db_each(1) - info.boundary_jump_db_each(2)), 5);
        end

        function variableFrameSharedGTAndCrossGeometryReuse(t)
            % 真实回波端到端闭环：seg=1024, step=64 (41帧), 共享GT + 跨几何复用旧512统计。
            base_cfg = range_2dsft_config();
            scene = "SAR_Dataset_Bangkok_1";
            source_file = fullfile(base_cfg.data_root, scene, "rstart 301.mat");
            old_stats_file = fullfile(base_cfg.results_root, "normalization", "bangkok.mat");
            t.assumeTrue(isfile(source_file) && isfile(old_stats_file), ...
                "需要本地Bangkok真实回波及旧512场景统计文件。");

            folder = string(tempname); mkdir(folder);
            cleanup = onCleanup(@() TestSarWorkflow.removeFixture(folder));
            cfg = base_cfg;
            cfg.dataset_names = scene;
            cfg.data_root = fullfile(folder, "raw");
            cfg.dataset_root = fullfile(folder, "dataset");
            cfg.results_root = fullfile(folder, "results");
            cfg.sequence.segment_length = 1024;
            cfg.sequence.step = 64;
            cfg.generate.stride_columns = 448;
            cfg.generate.reuse_stats_root = fullfile(base_cfg.results_root, "normalization");
            [cfg, ginfo] = sarflow_resolve_sequence(cfg);
            t.verifyEqual(ginfo.n_frames, 41);
            t.verifyTrue(ginfo.shared_gt);

            % 截取恰好可生成2条41帧序列的真实回波(3760 + 448 = 4208列)。
            vars = whos('-file', source_file);
            loaded = load(source_file, vars(1).name);
            raw = loaded.(vars(1).name)(:, 1001:(1001 + ginfo.block_width + ginfo.stride_columns - 1));
            clear loaded
            mkdir(fullfile(cfg.data_root, scene));
            save(fullfile(cfg.data_root, scene, "rstart 301.mat"), 'raw', '-v7.3');
            clear raw

            p1 = struct("Method", "Range_2D_SFT", "QHigh", 3, "QLow", 2, ...
                "STRdB", -1, "FrOverBr", 1.3, "FaOverBa", 0.2, "Phi0", 0);
            p2 = struct("Method", "Range_2D_SFT", "QHigh", 4, "QLow", 2, ...
                "STRdB", -1, "FrOverBr", 1.3, "FaOverBa", 0.5, "Phi0", 0);

            out1 = run_range_2dsft_generate(cfg, p1);
            paths = sarflow_paths(cfg);
            t.verifyTrue(isfile(fullfile(paths.dataset, "gt_metadata.mat")));
            t.verifyFalse(isfolder(fullfile(out1, "GT")));
            gt_pngs_before = dir(fullfile(paths.dataset, "GT", "*", "*.png"));
            t.verifyEqual(numel(gt_pngs_before), 2 * 41);

            % 第二组参数应直接跳过共享GT写入，仅生成自己的LQ。
            out2 = run_range_2dsft_generate(cfg, p2);
            gt_pngs_after = dir(fullfile(paths.dataset, "GT", "*", "*.png"));
            t.verifyEqual([gt_pngs_after.datenum], [gt_pngs_before.datenum]);
            lq2_pngs = dir(fullfile(out2, "LQ", "*", "*.png"));
            t.verifyEqual(numel(lq2_pngs), 2 * 41);

            % 评估入口应自动回退读取几何级共享GT并完成41帧指标统计。
            [~, key1] = fileparts(out1);
            res1 = run_range_2dsft_evaluate(cfg, string(key1));
            t.verifyEqual(height(res1), 2);
            t.verifyTrue(ismember("PSNR_Frame040", string(res1.Properties.VariableNames)));
            t.verifyTrue(all(isfinite(res1.PSNR_Mean)) && all(isfinite(res1.SSIM_Mean)));

            % 长序列联系图应自动抽样9帧，不生成超宽图像。
            dummy = zeros(512, 512, 41, 'uint8');
            sarflow_write_contact(cfg, "confirm", "demo_long", scene, dummy, dummy);
            contact_img = imread(fullfile(paths.diagnostics, "confirm", "demo_long", scene + "_contact.png"));
            t.verifyEqual(size(contact_img), [1024, 512 * 9]);
        end

        function fixedQCrossGeometryReusesFixedSubdirWhenParentHasHLH(t)
            % 父统计目录同时含H-L-H与fixed_q子目录时，fixed_q模式必须优先切入fixed_q。
            base_cfg = range_2dsft_config();
            scene = "SAR_Dataset_Bangkok_1";
            source_file = fullfile(base_cfg.data_root, scene, "rstart 301.mat");
            parent_stats = fullfile(base_cfg.results_root, "normalization");
            t.assumeTrue(isfile(source_file) && isfile(fullfile(parent_stats, "bangkok.mat")) && ...
                isfile(fullfile(parent_stats, "fixed_q", "bangkok.mat")), ...
                "需要本地Bangkok回波及同时包含H-L-H和fixed_q的统计目录。");

            folder = string(tempname); mkdir(folder);
            cleanup = onCleanup(@() TestSarWorkflow.removeFixture(folder));
            cfg = base_cfg;
            cfg.sampling_mode = "fixed_q";
            cfg.dataset_names = scene;
            cfg.data_root = fullfile(folder, "raw");
            cfg.dataset_root = fullfile(folder, "dataset");
            cfg.results_root = fullfile(folder, "results");
            cfg.sequence.segment_length = 512;
            cfg.sequence.step = 32;
            cfg.generate.reuse_stats_root = parent_stats;
            [cfg, ginfo] = sarflow_resolve_sequence(cfg);
            t.verifyEqual(ginfo.n_frames, 33);

            vars = whos('-file', source_file);
            loaded = load(source_file, vars(1).name);
            raw = loaded.(vars(1).name)(:, 1001:(1001 + ginfo.block_width - 1));
            clear loaded
            mkdir(fullfile(cfg.data_root, scene));
            save(fullfile(cfg.data_root, scene, "rstart 301.mat"), 'raw', '-v7.3');
            clear raw

            pq = struct("Method", "Range_2D_SFT", "Q", 2, ...
                "STRdB", 0, "FrOverBr", 1.3, "FaOverBa", 0.4, "Phi0", 0);
            out_dir = run_range_2dsft_generate(cfg, pq);
            [~, key] = fileparts(out_dir);
            res = run_range_2dsft_evaluate(cfg, string(key));
            t.verifyEqual(height(res), 1);
            t.verifyTrue(ismember("PSNR_Frame032", string(res.Properties.VariableNames)));
            t.verifyTrue(isfinite(res.PSNR_Mean) && isfinite(res.SSIM_Mean));
        end
    end
end
