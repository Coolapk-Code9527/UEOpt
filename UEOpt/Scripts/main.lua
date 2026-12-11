-- UEOpt - UE / UE4SS 通用性能预设
-- UEOpt - Universal performance preset for UE / UE4SS
-- 结构：配置开关 → CVar 注册表 → 工具函数 → 命令构建与回读 → 批次执行 → 防抖调度 → 事件挂接 → 加载摘要
-- Layout: config -> CVar registry -> helpers -> build & readback -> batch execution -> scheduling -> hooks -> summary

-- ============================================================================
-- 一、配置开关 / Configuration
-- ============================================================================

-- 画质档位，只影响"数量"类条目。当前档无值的条目向下回退（3→2→1），1 档未覆盖的条目保持游戏原值。
-- Quality level for "quantity" entries. An entry without a value at the current level falls back 3->2->1;
-- entries without a level 1 value keep the game's own setting.
--   1 轻量：只含影响较小的条目       / 1 light: low-impact entries only
--   2 平衡：多数取引擎中档           / 2 balanced: mostly the engine's Medium values
--   3 激进：多数取引擎低档           / 3 aggressive: mostly the engine's Low values
local LEVEL = 3

-- 功能移除开关：整类关闭，画面风格会改变 / Feature removal: whole features off, changes the look
--   gi          Lumen / 光追 GI，画面变暗变扁平     / Lumen / RT GI, darker and flatter
--   atmosphere  全局雾、体积雾、体积云               / fog, volumetric fog, volumetric clouds
--   distortion  热雾、扭曲、折射遮罩                 / heat haze, distortion, refraction mask
local REMOVE = {
    gi         = false,
    atmosphere = false,
    distortion = false,
}
-- 启动期条目只在引擎初始化 / 资源加载时读取，脚本在加载后才下发，时点不可靠，默认不下发。
-- Startup-only CVars are read at engine init / asset load; this script dispatches afterwards, so the timing is unreliable and they are skipped by default.
local APPLY_STARTUP_CVARS = false

-- 调试日志，排查问题时开启 / Debug log, enable when diagnosing
local DEBUG_LOG = false

-- 预览模式：不下发命令，只在加载时打印完整清单 / Preview mode: print the full list at load, dispatch nothing
local DRY_RUN = false

-- 回读校验：下发前后读取 CVar 实际值，统计生效数并供看门狗发现漂移。
-- Readback: read CVar values around a dispatch to count what applied and to let the watchdog detect drift.
-- 开启后首轮只做漂移检查，不再整批重发；目标为 0 的条目无法区分"生效"与"不存在"，计入 unverified。
-- When on, later triggers only drift-check; target-0 entries cannot tell "applied" from "missing" (unverified).
local READBACK = true

-- 监听游戏内画质设置变更并立即补刷；C++ 直接改可伸缩性分组时捕获不到，由看门狗兜底。
-- Re-apply on in-game graphics changes; direct C++ scalability changes are missed, the watchdog covers those.
local HOOK_APPLY_SETTINGS = true

-- 关卡防抖等待（ms），连续创建 Level 时顺延 / Debounce for level loads (ms)
local LEVEL_SETTLE_DELAY_MS = 800

-- World Partition 流送网格防抖等待（ms），跑图时避免频繁重发 / Debounce for streaming cells (ms)
local STREAMING_SETTLE_DELAY_MS = 1800

-- 最长防抖等待（ms），事件不停时也强制执行 / Max debounce wait (ms)
local MAX_DEBOUNCE_WAIT_MS = 10000

-- 收尾补刷延迟（ms），只重放 followup 条目；部分游戏在 BeginPlay 后才应用画质设置。
-- Follow-up delays (ms), followup entries only; some games apply settings after BeginPlay.
local FOLLOWUP_DELAYS_MS = { 2500, 6000 }

-- 批次冲突重试：上一批仍在游戏线程时延后重试。加载界面可阻塞 7~10 秒。
-- Busy retry: wait while the previous batch runs on the game thread. Loading screens block 7-10 s.
local RETRY_DELAY_MS = 200
local MAX_RETRY = 50

-- 引擎对象未就绪时的重试上限，重型游戏启动后 3~6 秒才可用。
-- Retry cap while engine objects are missing; heavy games need 3-6 s after launch.
local MAX_NOT_READY_RETRY = 40

-- 漂移看门狗：定期回读已确认生效的条目，发现被游戏改写时只重放漂移条目；
-- Drift watchdog: re-read confirmed entries and replay only the drifted ones;
-- 窗口期内反复漂移则重试并计数，超过 MAX_DRIFT_REAPPLY 次单独放弃该条目，不做整批重发。
-- repeated drift within the window is retried and counted, the entry is dropped past MAX_DRIFT_REAPPLY.
local WATCHDOG = true
local WATCHDOG_INTERVAL_MS = 3000
local WATCHDOG_COOLDOWN_MS = 3000
local MAX_DRIFT_REAPPLY = 3
local DRIFT_WINDOW_MS = 15000

-- 流送网格调试日志限速（仅 DEBUG_LOG）/ Rate limit for streaming-cell debug logs
local STREAM_DBG_INTERVAL_MS = 1200
local STREAM_DBG_EVERY_N = 25

-- ============================================================================
-- 二、CVar 注册表 / CVar registry
--
-- 数量类条目，随 LEVEL 取值 / Quantity entries:
--   level1 / level2 / level3  各档取值，当前档无值时向下回退（3→2→1），仍无则不下发
--                             value per level, falling back 3->2->1, skipped if still nil
--   followup = true          参与收尾补刷，用于易被游戏重置的项 / replayed in follow-up passes
--   skipIfRemove = "xxx"     所属功能被移除时跳过 / skipped when that feature is removed
--   verify = true            取值范围待在游戏控制台确认 / range still to be confirmed in game
--   startupOnly = true       仅 APPLY_STARTUP_CVARS = true 时下发 / only when APPLY_STARTUP_CVARS is true
--
-- 功能移除类条目，随 REMOVE 开关 / Feature-removal entries:
--   value                    下发值 / value to dispatch
--   feature = "xxx"          所属开关，REMOVE[feature] 为 true 时下发 / dispatched when REMOVE[feature] is true
--
-- desc 为一句话说明：作用、引擎档位取值、本表取值、括号内为引擎默认值。
-- desc: purpose, engine tier values, this preset's values, engine default in parentheses.
-- 分档以引擎 BaseScalability.ini 的高 / 中 / 低三档为锚；引擎不分档的 CVar 按同等观感标准归类；
-- Tiers follow the engine's High / Medium / Low groups; untiered CVars use the same visual standard;
-- 同一功能的子参数同档或相邻档；整类功能关闭只放在档位 3 或 REMOVE 开关。
-- sub-parameters of one feature stay on the same or an adjacent level; whole features off only at level 3 or REMOVE.
-- 不支持某 CVar 的游戏上命令静默无效，无副作用。
-- Commands for CVars a game lacks are silently ignored.
-- ============================================================================

local SECTIONS = {
    ---------------------------------------------------------------- [1. 可伸缩性档位 / Scalability groups]
    -- sg.* 为引擎可伸缩性组开关（0 低 1 中 2 高 3 史诗），一次重置整组 CVar；启用时本组必须在最前。与本表 r.* 条目互斥，二选一 / Mutually exclusive with the r.* entries: pick one.
    -- sg.* are engine group switches (0 low 1 medium 2 high 3 epic); if enabled, keep this group first.
    {
        name = "可伸缩性档位 / Scalability groups",
        items = {
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "sg.ViewDistanceQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "视距档位",
            -- },
            -- {
            --     cvar     = "sg.ShadowQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "阴影档位",
            -- },
            -- {
            --     cvar     = "sg.PostProcessQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "后处理档位",
            -- },
            -- {
            --     cvar     = "sg.EffectsQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "特效档位",
            -- },
            -- {
            --     cvar     = "sg.FoliageQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "植被档位",
            -- },
            -- {
            --     cvar     = "sg.ShadingQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "着色档位",
            -- },
            -- {
            --     cvar     = "sg.TextureQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "纹理档位",
            -- },
            -- {
            --     cvar     = "sg.AntiAliasingQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "抗锯齿档位",
            -- },
        },
    },

    ---------------------------------------------------------------- [2. 视距、LOD 与植被 / View distance, LOD & foliage]
    {
        name = "视距、LOD 与植被 / View distance, LOD & foliage",
        items = {
            {
                cvar     = "r.ViewDistanceScale",
                level1   = 0.80,
                level2   = 0.60,
                level3   = 0.40,
                followup = true,
                desc     = "远景绘制距离倍率，取引擎高 / 中 / 低档（默认 1）；多人游戏中视距影响公平性",
            },
            {
                cvar     = "r.StaticMeshLODDistanceScale",
                level1   = 1.2,
                level2   = 1.35,
                level3   = 1.5,
                desc     = "静态网格 LOD 切换距离倍率，越大越早切低模；引擎不分档（默认 1）",
            },
            {
                cvar     = "r.SkeletalMeshLODBias",
                level2   = 1,
                level3   = 2,
                followup = true,
                desc     = "骨骼网格 LOD 偏置，取引擎中 / 低档（默认 0）",
            },
            {
                cvar     = "foliage.LODDistanceScale",
                level1   = 0.8,
                level2   = 0.65,
                level3   = 0.5,
                followup = true,
                desc     = "植被 LOD 距离倍率；引擎不分档（默认 1）",
            },
            {
                cvar     = "foliage.DensityScale",
                level1   = 0.80,
                level2   = 0.40,
                level3   = 0.25,
                followup = true,
                desc     = "植被密度倍率，取引擎高 / 中档，低档再放宽（默认 1）；PvP 中植被是掩体",
            },
            {
                cvar     = "foliage.MinimumScreenSize",
                level2   = 0.0001,
                level3   = 0.0002,
                followup = true,
                verify   = true,
                desc     = "植被最小屏幕尺寸，低于即整体剔除；引擎不分档（默认 0.000005）",
            },
            {
                cvar     = "grass.DensityScale",
                level1   = 0.80,
                level2   = 0.40,
                level3   = 0.20,
                desc     = "地表草密度倍率，取引擎高 / 中档，低档再放宽（默认 1）；仅 Landscape Grass 有效",
            },
            {
                cvar     = "grass.CullDistanceScale",
                level1   = 0.9,
                level2   = 0.8,
                level3   = 0.65,
                desc     = "地表草剔除距离倍率；引擎不分档（默认 1）",
            },
            {
                cvar     = "r.LandscapeLODDistributionScale",
                level1   = 0.9,
                level2   = 0.8,
                level3   = 0.7,
                verify   = true,
                desc     = "地形 LOD 分布倍率，越小越早切低模；引擎不分档（默认 1）",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.ScreenPercentage",
            --     level2   = 60,
            --     followup = true,
            --     desc     = "内部渲染比例，可能被 DLSS / FSR / TSR 覆盖",
            -- },
            -- {
            --     cvar     = "foliage.MinLOD",
            --     level3   = 1,
            --     desc     = "丢弃第 0 级植被 LOD，近处植被也是低模（默认 -1）",
            -- },
            -- {
            --     cvar     = "grass.MaxCreatePerFrame",
            --     level1   = 2,
            --     verify   = true,
            --     desc     = "每帧最多创建的草组件数，调高草出现更快，每帧开销增加（默认 1）",
            -- },
            -- {
            --     cvar     = "grass.MaxAsyncTasks",
            --     level1   = 8,
            --     verify   = true,
            --     desc     = "草组件并行构建任务数，调高草出现更快，CPU 占用增加（默认 4）",
            -- },
        },
    },

    ---------------------------------------------------------------- [3. 阴影与环境光遮蔽 / Shadows & ambient occlusion]
    {
        name = "阴影与环境光遮蔽 / Shadows & ambient occlusion",
        items = {
            -- {
            --    cvar     = "r.AmbientOcclusionLevels",
            --    level3   = 0,
            --    followup = true,
            --    desc     = "SSAO 级别，0 为关闭；引擎仅低档关闭（默认 1）",
            -- },
            {
                cvar     = "r.AmbientOcclusionMaxQuality",
                level2   = 60,
                level3   = 40,
                desc     = "SSAO 最大质量 0..100，（默认 100）",
            },
            {
                cvar     = "r.AmbientOcclusionMipLevelFactor",
                level2   = 0.6,
                level3   = 1.0,
                desc     = "SSAO 降采样系数，越大分辨率越低，取引擎高 / 低档（默认 0.4）",
            },
            {
                cvar     = "r.DistanceFieldAO",
                level3   = 0,
                desc     = "距离场 AO，取引擎低档；仅 DFAO 项目有效（默认 1）",
            },
            {
                cvar     = "r.AmbientOcclusionStaticFraction",
                level2   = 0,
                desc     = "AO 不作用于静态光照，省一个渲染通道（默认 -1，跟随项目）",
            },
            {
                cvar     = "r.Shadow.MaxResolution",
                level2   = 1024,
                level3   = 512,
                followup = true,
                desc     = "局部光源阴影贴图最大分辨率，取引擎中 / 低档（默认 2048）",
            },
            {
                cvar     = "r.Shadow.MaxCSMResolution",
                level2   = 1024,
                followup = true,
                desc     = "CSM 阴影贴图最大分辨率，取引擎中档（默认 2048）",
            },
            -- {
            --    cvar     = "r.Shadow.PreShadowResolutionFactor",
            --    level2   = 0.5,
            --    desc     = "预阴影（静态物投到动态物）分辨率系数，引擎史诗外均为 0.5（默认 1）",
            -- },
            {
                cvar     = "r.Shadow.CSM.TransitionScale",
                level3   = 0.5,
                desc     = "CSM 级联过渡区比例，取引擎中档，过渡更硬（默认 1）",
            },
            {
                cvar     = "r.Shadow.RadiusThreshold",
                level1   = 0.04,
                level2   = 0.05,
                level3   = 0.06,
                followup = true,
                desc     = "阴影剔除半径阈值，取引擎高 / 中 / 低档（默认 0.01）",
            },
            {
                cvar     = "r.Shadow.DistanceScale",
                level1   = 0.85,
                level2   = 0.70,
                level3   = 0.60,
                followup = true,
                desc     = "阴影距离倍率，取引擎高 / 中 / 低档（默认 1）",
            },
            -- {
            --    cvar     = "r.Shadow.CSM.MaxCascades",
            --    level3   = 1,
            --    desc     = "CSM 级联数，取引擎中 / 低档；UE4 与非 VSM 项目有效（默认 3）",
            -- },
            {
                cvar     = "r.LightMaxDrawDistanceScale",
                level1   = 0.80,
                level2   = 0.65,
                level3   = 0.5,
                followup = true,
                desc     = "局部光源绘制距离倍率，档位 3 取引擎中档（默认 1）",
            },
            {
                cvar     = "r.MinScreenRadiusForLights",
                level2   = 0.04,
                level3   = 0.05,
                desc     = "光源屏幕半径剔除阈值，过大远处灯光会突灭；引擎不分档（默认 0.03）",
            },
            {
                cvar     = "r.MinScreenRadiusForCSMDepth",
                level3   = 0.03,
                verify   = true,
                desc     = "CSM 深度通道网格剔除阈值，远处小物体不再投影；引擎不分档（默认 0.01）",
            },
            -- {
            --    cvar     = "r.CapsuleShadows",
            --    level3   = 0,
            --    desc     = "关闭角色胶囊体阴影，部分项目角色会失去脚下阴影（默认 1）",
            -- },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.DistanceFieldShadowing",
            --     level3   = 0,
            --     desc     = "关闭方向光距离场阴影，CSM 范围外无阴影（默认 1）",
            -- },
            -- {
            --     cvar     = "r.ShadowQuality",
            --     level2   = 0,
            --     followup = true,
            --     desc     = "整体阴影质量归零，画质代价大",
            -- },
            -- {
            --     cvar     = "r.ContactShadows",
            --     level2   = 0,
            --     desc     = "关闭接触阴影（默认 1）",
            -- },
            -- {
            --     cvar     = "r.Shadow.TexelsPerPixel",
            --     level2   = 0.5,
            --     desc     = "逐物体阴影每像素纹素数，越低越省（默认 1.27）",
            -- },
        },
    },

    ---------------------------------------------------------------- [4. 光照、材质与反射 / Lighting, materials & reflections]
    {
        name = "光照、材质与反射 / Lighting, materials & reflections",
        items = {
            -- {
            --    cvar     = "r.MaterialQualityLevel",
            --    level2   = 2,
            --    level3   = 1,
            --    followup = true,
            --    desc     = "材质质量 0 低 1 高 2 中 3 史诗；运行时修改会触发着色器编译卡顿（默认由项目决定）",
            -- },
            {
                cvar     = "r.SSS.HalfRes",
                level1   = 1,
                desc     = "次表面散射半分辨率，与引擎默认相同，仅作保险（默认 1）",
            },
            -- {
            --    cvar     = "r.SSS.Burley.Quality",
            --    level2   = 0,
            --    desc     = "Burley 次表面散射质量，取引擎中档（默认 1）",
            -- },
            -- {
            --    cvar     = "r.SSS.Quality",
            --    level2   = 0,
            --    desc     = "次表面散射质量 -1 项目默认 / 0 低 / 1 高，取引擎中档；非 Burley 路径生效（默认 -1）",
            -- },
            {
                cvar     = "r.SSS.SampleSet",
                level2   = 0,
                desc     = "次表面散射采样集 0 低 / 1 中 / 2 高，取引擎中档（默认 2）",
            },
            {
                cvar     = "r.SSS.Scale",
                level2   = 0.75,
                desc     = "次表面散射半径缩放，取引擎中档（默认 1）",
            },
            {
                cvar     = "r.DetailMode",
                level2   = 1,
                level3   = 0,
                desc     = "细节网格档位 0 低 / 1 高 / 2 史诗，取引擎中 / 低档（默认 2）",
            },
            -- {
            --     cvar     = "r.SubsurfaceScattering",
            --     level3   = 0,
            --     desc     = "关闭次表面散射，皮肤 / 蜡质材质变扁平（默认 1）",
            -- },
            {
                cvar     = "r.SkyLight.RealTimeReflectionCapture",
                level2   = 0,
                desc     = "关闭天光实时反射捕获，省一次立方体贴图渲染；可能需重载关卡生效（默认 1）",
            },
            {
                cvar     = "r.SSR",
                level3   = 0,
                followup = true,
                desc     = "屏幕空间反射总开关，仅档位 3 关闭（默认 1）",
            },
            -- {
            --    cvar     = "r.SSR.Quality",
            --    level1   = 2,
            --    level3   = 0,
            --    followup = true,
            --    desc     = "SSR 质量等级 0..3，取引擎高 / 低档（默认 3）",
            -- },
            {
                cvar     = "r.SSR.MaxRoughness",
                level1   = 0.7,
                level2   = 0.5,
                level3   = 0.3,
                followup = true,
                desc     = "SSR 最大粗糙度，越小只在越光滑表面追踪；引擎不分档（默认 -1）",
            },
            {
                cvar     = "r.SSR.Temporal",
                level3   = 0,
                desc     = "关闭 SSR 时间滤波，略有噪点（默认 1）",
            },
            {
                cvar     = "r.SSR.HalfResSceneColor",
                level2   = 1,
                desc     = "SSR 使用半分辨率场景颜色，引擎史诗外均为 1（默认 1）",
            },
            {
                cvar     = "r.MaxAnisotropy",
                level1   = 4,
                level2   = 2,
                level3   = 2,
                followup = true,
                desc     = "各向异性过滤上限，取引擎高 / 中档；不跟低档降到 0，AF 开销小但斜视模糊明显（默认 4）",
            },
            {
                cvar     = "r.RayTracing.Shadows",
                level3   = 0,
                desc     = "关闭光追阴影，仅 RT 项目有效",
            },
            {
                cvar     = "r.RayTracing.Reflections",
                level3   = 0,
                desc     = "关闭光追反射，仅 RT 项目有效",
            },
            {
                cvar     = "r.RayTracing.AmbientOcclusion",
                level2   = 0,
                desc     = "关闭光追 AO，仅 RT 项目有效",
            },
            {
                cvar     = "r.RayTracing.GlobalIllumination",
                value    = 0,
                feature  = "gi",
                desc     = "关闭光追全局光照，仅 RT 项目有效",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.ReflectionEnvironment",
            --     level3   = 0,
            --     desc     = "关闭反射捕获，金属 / 光滑表面变暗，收益大（默认 1）",
            -- },
            -- {
            --     cvar     = "r.DBuffer",
            --     level3   = 0,
            --     desc     = "关闭贴花 DBuffer，省去深度预通道，贴花消失（默认 1）",
            -- },
            -- r.RayTracing 本身只读，运行时只能通过以上子开关关闭。
            -- r.RayTracing itself is read-only; the sub-switches above are the runtime entry points.
        },
    },

    ---------------------------------------------------------------- [5. 半透明、贴花与后处理 / Translucency, decals & post-processing]
    {
        name = "半透明、贴花与后处理 / Translucency, decals & post-processing",
        items = {
            {
                cvar     = "r.TranslucencyLightingVolumeDim",
                level1   = 48,
                level2   = 32,
                level3   = 24,
                followup = true,
                desc     = "半透明光照体积维度，取引擎高 / 中 / 低档（默认 64）",
            },
            {
                cvar     = "r.TranslucencyVolumeBlur",
                level2   = 0,
                followup = true,
                desc     = "关闭半透明体积模糊，取引擎中 / 低档（默认 1）",
            },
            {
                cvar     = "r.SeparateTranslucency",
                level3   = 0,
                followup = true,
                desc     = "关闭独立半透明通道，省一份渲染目标；与景深关闭同档，避免半透明被景深模糊（默认 1）",
            },
            {
                cvar     = "r.RefractionQuality",
                level3   = 0,
                followup = true,
                desc     = "关闭折射，取引擎低档（默认 1）",
            },
            {
                cvar     = "r.Decal.FadeScreenSizeMult",
                level2   = 2,
                desc     = "贴花淡出屏幕尺寸倍率，越大越早淡出；引擎不分档（默认 1）",
            },
            {
                cvar     = "r.MotionBlurQuality",
                level1   = 0,
                followup = true,
                desc     = "关闭运动模糊（默认 1）",
            },
            {
                cvar     = "r.SceneColorFringeQuality",
                level2   = 0,
                followup = true,
                desc     = "关闭色差（默认 1）",
            },
            {
                cvar     = "r.LensFlareQuality",
                level2   = 0,
                followup = true,
                desc     = "关闭镜头光晕（默认 1）",
            },
            -- {
            --    cvar     = "r.BloomQuality",
            --    level3   = 4,
            --    followup = true,
            --    desc     = "泛光质量 0..5，取引擎低档，不整体关闭（默认 1）",
            -- },
            {
                cvar     = "r.DepthOfFieldQuality",
                level1   = 2,
                level2   = 1,
                level3   = 0,
                followup = true,
                desc     = "景深质量，取引擎高 / 中 / 低档（默认 3）",
            },
            {
                cvar     = "r.FilmGrain",
                level2   = 0,
                desc     = "关闭胶片颗粒（默认 1）",
            },
            {
                cvar     = "r.Tonemapper.Quality",
                level2   = 2,
                level3   = 0,
                desc     = "色调映射质量 0..5，取引擎中 / 低档（默认 5）",
            },
            {
                cvar     = "r.Upscale.Quality",
                level2   = 2,
                level3   = 1,
                desc     = "分辨率缩放的最终上采样质量 0..3，取引擎中 / 低档；无上采样时无效",
            },
            {
                cvar     = "r.TemporalAA.Quality",
                level2   = 1,
                desc     = "TAA 质量等级 0..2，取引擎中 / 高档（默认 2）",
            },
            {
                cvar     = "r.LightShaftQuality",
                level3   = 0,
                desc     = "关闭光束，取引擎低档（默认 1）",
            },
            {
                cvar     = "r.LightShaftDownsampleFactor",
                level2   = 4,
                desc     = "光束降采样倍率 1..8，越大越省；引擎不分档（默认 2）",
            },
            {
                cvar     = "r.DisableDistortion",
                value    = 1,
                feature  = "distortion",
                desc     = "禁用热雾 / 扭曲，省一份全屏缓冲（默认 0）",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.TranslucentLightingVolume",
            --     level3   = 0,
            --     desc     = "停止更新半透明光照体积，玻璃 / 水体受光会出错（默认 1）",
            -- },
            -- {
            --     cvar     = "r.SeparateTranslucencyScreenPercentage",
            --     level3   = 100,
            --     desc     = "独立半透明通道渲染比例，视项目版本支持",
            -- },
            -- {
            --     cvar     = "r.EyeAdaptationQuality",
            --     level2   = 1,
            --     desc     = "自动曝光质量 0..2，0 为关闭自动曝光（默认 2）",
            -- },
            -- {
            --     cvar     = "r.PostProcessAAQuality",
            --     level2   = 1,
            --     followup = true,
            --     desc     = "抗锯齿质量 0..6，低档改用 FXAA / 低采样 TAA",
            -- },
            -- {
            --     cvar     = "r.TemporalAASamples",
            --     level2   = 4,
            --     desc     = "TAA 采样数，可选 4 / 8 / 16 / 32 / 64（默认 8）",
            -- },
            -- {
            --     cvar     = "r.AntiAliasingMethod",
            --     level2   = 2,
            --     desc     = "抗锯齿方式 0 无 1 FXAA 2 TAA 3 MSAA 4 TSR",
            -- },
            -- {
            --     cvar     = "r.Bloom.ScreenPercentage",
            --     level3   = 0.5,
            --     desc     = "泛光计算的屏幕比例，降低可省后处理开销，光晕略粗（默认 1.0）",
            -- },
        },
    },

    ---------------------------------------------------------------- [6. 雾、大气与体积效果 / Fog, atmosphere & volumes]
    -- 雾 / 体积雾 / 体积云归 atmosphere 开关，其子参数在开关关闭时自动跳过。
    -- Fog / volumetric fog / clouds follow the atmosphere switch; their sub-parameters are skipped when it is off.
    {
        name = "雾、大气与体积效果 / Fog, atmosphere & volumes",
        items = {
            {
                cvar     = "r.Fog",
                value    = 0,
                feature  = "atmosphere",
                desc     = "关闭全局雾（默认 1）",
            },
            {
                cvar     = "r.VolumetricFog",
                value    = 0,
                feature  = "atmosphere",
                desc     = "关闭体积雾（默认 1）",
            },
            {
                cvar           = "r.VolumetricFog.GridSizeZ",
                level1         = 48,
                level2         = 32,
                level3         = 24,
                skipIfRemove   = "atmosphere",
                desc           = "体积雾深度网格数（默认 64）",
            },
            {
                cvar           = "r.VolumetricFog.GridPixelSize",
                level2         = 24,
                level3         = 32,
                skipIfRemove   = "atmosphere",
                desc           = "体积雾屏幕网格像素，越大越省（默认 16）",
            },
            {
                cvar           = "r.VolumetricFog.Jitter",
                level3         = 0,
                skipIfRemove   = "atmosphere",
                desc           = "关闭体积雾抖动超采样，噪点增多；引擎不分档（默认 1）",
            },
            {
                cvar     = "r.VolumetricCloud",
                value    = 0,
                feature  = "atmosphere",
                desc     = "关闭体积云，天空可能显得空旷（默认 1）",
            },
            -- 天空大气：仅 SkyAtmosphere 项目有效，取引擎特效档位 / Sky atmosphere: SkyAtmosphere projects only
            {
                cvar     = "r.SkyAtmosphere.FastSkyLUT",
                level2   = 1,
                desc     = "天空 LUT 使用快速模式，引擎除影视外均为 1（默认 0）",
            },
            {
                cvar     = "r.SkyAtmosphere.SampleCountMax",
                level2   = 32,
                level3   = 16,
                desc     = "天空大气每像素最大采样数，取引擎中 / 低档（默认 64）",
            },
            {
                cvar     = "r.SkyAtmosphere.FastSkyLUT.SampleCountMax",
                level2   = 32,
                level3   = 16,
                desc     = "快速天空 LUT 每切片最大采样数，取引擎中 / 低档（默认 64）",
            },
            {
                cvar     = "r.SkyAtmosphere.AerialPerspectiveLUT.SampleCountMaxPerSlice",
                level2   = 1,
                desc     = "空中透视 LUT 每切片最大采样数，取引擎中 / 低档（默认 4）",
            },
            {
                cvar     = "r.SkyAtmosphere.AerialPerspectiveLUT.DepthResolution",
                level3   = 8,
                desc     = "空中透视 LUT 深度分辨率，取引擎低档（默认 16）",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.SkyAtmosphere",
            --     level3   = 0,
            --     desc     = "关闭大气散射天空，天空变纯色（默认 1）",
            -- },
            -- {
            --     cvar     = "r.HeterogeneousVolumes",
            --     level3   = 0,
            --     desc     = "关闭异构体积，仅少数项目使用（默认 1）",
            -- },
        },
    },

    ---------------------------------------------------------------- [7. 粒子与特效 / Particles & effects]
    {
        name = "粒子与特效 / Particles & effects",
        items = {
            {
                cvar     = "r.EmitterSpawnRateScale",
                level1   = 0.75,
                level2   = 0.50,
                level3   = 0.25,
                followup = true,
                desc     = "粒子发射倍率，档位 2 / 3 取引擎高 / 中档（默认 1）；过低会削弱技能特效可读性",
            },
            {
                cvar     = "r.ParticleLODBias",
                level2   = 1,
                level3   = 2,
                followup = true,
                desc     = "粒子 LOD 偏置，更快降级或剔除；引擎不分档（默认 0）",
            },
            -- {
            --    cvar     = "r.ParticleLightQuality",
            --    level2   = 1,
            --    level3   = 0,
            --    desc     = "粒子光源质量 0 无 / 1 简单光 / 2 简单 + 高质量，取引擎中 / 低档（默认 2）",
            -- },
            {
                cvar     = "FX.MaxNiagaraGPUParticlesSpawnPerFrame",
                level2   = 100000,
                level3   = 50000,
                verify   = true,
                desc     = "单帧 GPU Niagara 粒子生成上限，过低会削爆发类特效（默认 2000000）",
            },
            -- {
            --    cvar     = "fx.Niagara.QualityLevel",
            --    level2   = 1,
            --    level3   = 0,
            --    followup = true,
            --    desc     = "Niagara 整体质量等级 0..4，取引擎中 / 低档（默认由项目决定）",
            -- },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
        },
    },

    ---------------------------------------------------------------- [8. 流送、纹理与内存 / Streaming, textures & memory]
    {
        name = "流送、纹理与内存 / Streaming, textures & memory",
        items = {
            {
                cvar     = "r.Streaming.LimitPoolSizeToVRAM",
                level1   = 1,
                desc     = "纹理池遵循显存预算，降低切图超限风险；引擎各档均为 1（默认 0）",
            },
            {
                cvar     = "r.Streaming.DefragDynamicBounds",
                level1   = 1,
                desc     = "动态包围盒变化时整理流送碎片，减少切图卡顿（默认 0）",
            },
            {
                cvar     = "r.Streaming.MipBias",
                level2   = 1,
                level3   = 1.5,
                desc     = "纹理 Mip 偏置，越大越省显存、越糊；档位 2 取引擎中档（默认 0）",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.Streaming.PoolSize",
            --     level2   = 1024,
            --     desc     = "纹理流送池上限 MB，小显存可避免爆显存（默认 -1，自动）",
            -- },
            -- {
            --     cvar     = "gc.TimeBetweenPurgingPendingKillObjects",
            --     level1   = 120,
            --     desc     = "GC 间隔（秒），拉长可减少清理卡顿，内存略增（默认 60）",
            -- },
            -- {
            --     cvar     = "r.Streaming.MaxTempMemoryAllowed",
            --     level1   = 100,
            --     desc     = "流送临时内存上限 MB，调高贴图加载更快，代价是内存（默认 50）",
            -- },
        },
    },

    ---------------------------------------------------------------- [9. UE5 专属 / UE5 only]
    -- UE4 项目上静默无效 / Silently ignored on UE4 titles
    {
        name = "UE5 专属 / UE5 only",
        items = {
            -- Nanite
            {
                cvar     = "r.Nanite.MaxPixelsPerEdge",
                level1   = 1.5,
                level2   = 2,
                level3   = 3,
                desc     = "Nanite 三角形边长像素阈值，越大几何越少；引擎不分档，超过 3 轮廓锯齿明显（默认 1）",
            },
            {
                cvar     = "r.Nanite.ViewMeshLODBias.Offset",
                level2   = 1,
                desc     = "TSR 下 Nanite 网格 LOD 偏移，越大越省；引擎不分档（默认 0）",
            },
            -- TSR 时间超分辨率，仅在 TSR 且渲染比例低于 100 时有效 / TSR, only when upscaling from below 100%
            {
                cvar     = "r.TSR.History.UpdateQuality",
                level2   = 2,
                level3   = 1,
                desc     = "TSR 历史更新质量 0..3，取引擎高 / 中档",
            },
            {
                cvar     = "r.TSR.ShadingRejection.Flickering",
                level2   = 1,
                level3   = 0,
                desc     = "TSR 闪烁抑制，取引擎高 / 低档，低档远处植被可能轻微闪烁（默认 1）",
            },
            {
                cvar     = "r.TSR.ShadingRejection.TileOverscan",
                level3   = 2,
                desc     = "TSR 瓦片过扫描像素，取引擎低 / 中档（默认 3）",
            },
            {
                cvar     = "r.TSR.RejectionAntiAliasingQuality",
                level2   = 1,
                level3   = 0,
                desc     = "TSR 拒绝抗锯齿质量 0..2，取引擎中 / 低档（默认 2）",
            },
            {
                cvar     = "r.TSR.Velocity.Extrapolation",
                level2   = 0,
                verify   = true,
                desc     = "TSR 速度外推，引擎仅史诗档开启（默认 0）",
            },
            -- 虚拟阴影贴图 VSM / Virtual shadow maps
            {
                cvar     = "r.Shadow.Virtual.Clipmap.FirstLevel",
                level2   = 7,
                level3   = 8,
                verify   = true,
                desc     = "VSM 首级裁剪级联，越大近处阴影越粗、页数越少；引擎不分档（默认 6）",
            },
            {
                cvar     = "r.Shadow.Virtual.Clipmap.LastLevel",
                level2   = 20,
                level3   = 18,
                verify   = true,
                desc     = "VSM 末级裁剪级联，越小阴影范围越近；引擎不分档，低于 18 远处阴影明显消失（默认 22）",
            },
            {
                cvar     = "r.Shadow.Virtual.SMRT.RayCountLocal",
                level2   = 4,
                level3   = 4,
                desc     = "VSM 局部光源 SMRT 光线数，取引擎中 / 低档（默认 7）",
            },
            {
                cvar     = "r.Shadow.Virtual.SMRT.RayCountDirectional",
                level2   = 4,
                level3   = 4,
                desc     = "VSM 方向光 SMRT 光线数，取引擎中 / 低档（默认 7）",
            },
            {
                cvar     = "r.Shadow.Virtual.SMRT.SamplesPerRayLocal",
                level2   = 2,
                level3   = 2,
                desc     = "VSM 局部光源每条光线采样数，取引擎中 / 低档（默认 8）",
            },
            {
                cvar     = "r.Shadow.Virtual.SMRT.SamplesPerRayDirectional",
                level2   = 2,
                level3   = 2,
                desc     = "VSM 方向光每条光线采样数，取引擎中 / 低档（默认 8）",
            },
            {
                cvar     = "r.Shadow.Virtual.ResolutionLodBiasLocal",
                level2   = 1,
                level3   = 1,
                desc     = "VSM 局部光源页分辨率偏置，取引擎中 / 低档，正值降半分辨率（默认 0）",
            },
            {
                cvar     = "r.Shadow.Virtual.ResolutionLodBiasDirectional",
                level2   = 0,
                desc     = "VSM 方向光页分辨率偏置，取引擎中 / 低档，不降清晰度（默认 0）",
            },
            {
                cvar     = "r.Shadow.Virtual.ResolutionLodBiasDirectionalMoving",
                level2   = 0,
                desc     = "VSM 移动物体方向光页分辨率偏置，取引擎中 / 低档（默认 -0.5）",
            },
            {
                cvar     = "r.Shadow.Virtual.ResolutionLodBiasLocalMoving",
                level2   = 2,
                desc     = "VSM 移动物体局部光页分辨率偏置，取引擎中 / 低档（默认 1）",
            },
            {
                cvar     = "r.Shadow.Virtual.MaxPhysicalPages",
                level2   = 2048,
                level3   = 1024,
                desc     = "VSM 物理页上限，档位 3 取引擎低档，省显存但阴影分辨率下降（默认 4096）",
            },
            {
                cvar     = "r.Shadow.Virtual.NonNanite.IncludeInCoarsePages",
                level2   = 0,
                desc     = "非 Nanite 网格不进粗页，官方说明可提升性能（默认 1）",
            },
            -- Lumen
            {
                cvar     = "r.Lumen.ScreenProbeGather.StochasticInterpolation",
                level1   = 1,
                desc     = "Lumen 屏幕探针随机插值，1 为低开销模式（默认 0）",
            },
            {
                cvar     = "r.Lumen.ScreenProbeGather.DownsampleFactor",
                level2   = 32,
                desc     = "Lumen GI 降采样因子，越大越省，取引擎高档（默认 16）",
            },
            {
                cvar     = "r.Lumen.ScreenProbeGather.RadianceCache.ProbeResolution",
                level2   = 16,
                desc     = "Lumen 辐射缓存探针分辨率，取引擎高档（默认 32）",
            },
            -- {
            --    cvar     = "r.Lumen.ScreenProbeGather.IrradianceFormat",
            --    skipIfRemove = "gi",
            --    level3   = 1,
            --    desc     = "Lumen 辐照度使用压缩格式，取引擎高档（默认 0）",
            -- },
            {
                cvar     = "r.Lumen.ScreenProbeGather.TwoSidedFoliageBackfaceDiffuse",
                skipIfRemove = "gi",
                level2   = 0,
                desc     = "Lumen 双面植被背面漫反射，取引擎高档（默认 1）",
            },
            {
                cvar     = "r.Lumen.ScreenProbeGather.ScreenTraces.HZBTraversal.FullResDepth",
                level2   = 0,
                desc     = "Lumen 屏幕追踪使用全分辨率深度，取引擎高档（默认 1）",
            },
            {
                cvar     = "r.LumenScene.Radiosity.ProbeSpacing",
                skipIfRemove = "gi",
                level2   = 8,
                desc     = "Lumen 辐射度探针间距，取引擎高档；仅启用 Radiosity 时有效（默认 4）",
            },
            {
                cvar     = "r.LumenScene.Radiosity.HemisphereProbeResolution",
                skipIfRemove = "gi",
                level2   = 3,
                desc     = "Lumen 辐射度半球探针分辨率，取引擎高档；仅启用 Radiosity 时有效（默认 4）",
            },
            {
                cvar     = "r.Lumen.TranslucencyVolume.GridPixelSize",
                level2   = 64,
                desc     = "Lumen 半透明体积网格像素，取引擎高档（默认 32）",
            },
            {
                cvar     = "r.Lumen.TranslucencyVolume.TraceFromVolume",
                level2   = 0,
                desc     = "Lumen 半透明体积从体积内追踪，取引擎高档（默认 1）",
            },
            {
                cvar     = "r.Lumen.Reflections.DownsampleFactor",
                level2   = 2,
                desc     = "Lumen 反射降采样因子，取引擎高档（默认 1）",
            },
            {
                cvar     = "r.Lumen.Reflections.RadianceCache",
                level2   = 1,
                followup = true,
                desc     = "Lumen 反射复用 GI 辐射缓存，缩短粗糙表面追踪；官方 Lyra 中 / 高档开启（默认 0）",
            },
            {
                cvar     = "r.Lumen.Reflections.MaxRoughnessToTraceForFoliage",
                level2   = 0.2,
                desc     = "Lumen 植被反射追踪最大粗糙度，取引擎高档（默认 0.4）",
            },
            {
                cvar     = "r.Lumen.Reflections.ScreenSpaceReconstruction.TonemapStrength",
                level2   = 1,
                desc     = "Lumen 反射屏幕空间重建的色调映射强度，取引擎高档（默认 0）",
            },
            {
                cvar     = "r.Lumen.TranslucencyReflections.FrontLayer.Allow",
                level2   = 0,
                desc     = "Lumen 半透明前层反射，取引擎高档（默认 1）",
            },
            {
                cvar     = "r.Lumen.TraceMeshSDFs.Allow",
                level2   = 0,
                desc     = "关闭网格 SDF 追踪，改用全局 SDF，取引擎高档；密集场景收益大（默认 1）",
            },
            {
                cvar     = "r.Lumen.DiffuseIndirect.Allow",
                value    = 0,
                feature  = "gi",
                desc     = "关闭 Lumen 全局光照，画面变暗变扁平（默认 1）",
            },
            {
                cvar     = "r.Lumen.Reflections.Allow",
                level3   = 0,
                desc     = "关闭 Lumen 反射，粗糙表面退回反射捕获（默认 1）",
            },
            -- 毛发 / Hair strands
            {
                cvar     = "r.HairStrands.Visibility.MSAA.SamplePerPixel",
                level2   = 1,
                desc     = "毛发可见性 MSAA 每像素采样，取引擎中 / 低档（默认 4）",
            },
            {
                cvar     = "r.AnisotropicMaterials",
                level2   = 0,
                desc     = "各向异性材质响应（毛发 / 织物高光），取引擎中 / 低档（默认 1）",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "r.Nanite.MinPixelsPerEdgeHW",
            --     level2   = 32,
            --     desc     = "Nanite 硬件光栅化最小像素阈值；哪个方向更快取决于 GPU，需实测（默认 32）",
            -- },
            -- {
            --     cvar     = "r.Shadow.Virtual.Enable",
            --     level3   = 0,
            --     desc     = "关闭 VSM 回退 CSM，视项目可能更慢，仅测试用",
            -- },
            -- {
            --     cvar     = "r.Lumen.HardwareRayTracing",
            --     level3   = 0,
            --     desc     = "关闭 Lumen 硬件光追（默认 0）",
            -- },
            -- {
            --     cvar     = "r.Lumen.ScreenProbeGather.ScreenTraces",
            --     level3   = 0,
            --     desc     = "关闭 Lumen 屏幕空间追踪，室内可能漏光（默认 1）",
            -- },
            -- {
            --     cvar     = "r.Lumen.ScreenProbeGather.TemporalFilterProbes",
            --     level3   = 0,
            --     desc     = "关闭 Lumen 探针时间滤波，GI 噪点明显增多（默认 1）",
            -- },
            -- {
            --     cvar     = "r.Lumen.ScreenProbeGather.RadianceCache",
            --     level3   = 0,
            --     desc     = "关闭 Lumen 辐射缓存，官方说明反而有助于性能，需实测（默认 1）",
            -- },
        },
    },

    ---------------------------------------------------------------- [10. 帧率、卡顿与显示 / Frame rate, hitches & display]
    -- 全部可选：涉及输入手感、撕裂、限帧、渲染分辨率 / All optional: input feel, tearing, FPS cap, resolution
    {
        name = "帧率、卡顿与显示 / Frame rate, hitches & display",
        items = {
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar     = "t.MaxFPS",
            --     level1   = 120,
            --     desc     = "帧率上限，降低 GPU 负载与功耗",
            -- },
            -- {
            --     cvar     = "r.VSync",
            --     level1   = 0,
            --     desc     = "关闭垂直同步，可能画面撕裂",
            -- },
            -- {
            --     cvar     = "r.DynamicRes.OperationMode",
            --     level2   = 1,
            --     desc     = "动态分辨率 0 关 / 1 按用户设置 / 2 强制开启（默认 0）",
            -- },
            -- {
            --     cvar     = "r.SecondaryScreenPercentage.GameViewport",
            --     level3   = 85,
            --     desc     = "游戏视口渲染分辨率百分比，UI 不受影响（默认 100）",
            -- },
            -- {
            --     cvar     = "r.OneFrameThreadLag",
            --     level1   = 0,
            --     desc     = "关闭渲染线程落后一帧，降低输入延迟，可能略降帧率（默认 1）",
            -- },
        },
    },
    ---------------------------------------------------------------- [11. 启动期与加载期 / Startup & load-time]
    -- 条目带 startupOnly，运行中下发时点不可靠，需要时写进 Engine.ini 的 [SystemSettings]。
    -- startupOnly entries cannot be relied on when dispatched at runtime; use Engine.ini [SystemSettings] for them.
    {
        name = "启动期与加载期 / Startup & load-time",
        items = {
            {
                cvar        = "r.CreateShadersOnLoad",
                level1      = 1,
                startupOnly = true,
                desc        = "加载时创建着色器而非首次使用时，减少运行中编译卡顿，加载稍长、内存略增（默认 0）",
            },
            {
                 cvar        = "r.SkinCache.CompileShaders",
                 level1      = 1,
                 startupOnly = true,
                 verify      = true,
                 desc        = "预编译 GPU 蒙皮缓存着色器，减少首次出现角色时的编译卡顿",
            },
            -- 可选，去掉 "--" 启用 / Optional: uncomment to enable
            -- {
            --     cvar        = "r.GTSyncType",
            --     level1      = 2,
            --     startupOnly = true,
            --     desc        = "游戏线程与 GPU 交换链同步，降低延迟；视平台支持，可能略降帧率（默认 0）",
            -- },
            -- {
            --     cvar        = "r.GenerateMeshDistanceFields",
            --     level1      = 0,
            --     startupOnly = true,
            --     verify      = true,
            --     desc        = "关闭网格距离场生成，省内存与加载时间，同时失去 DFAO 与距离场阴影（默认 1）",
            -- },
        },
    },
}

-- ============================================================================
-- 三、工具函数 / Helpers
-- ============================================================================

local UEHelpers = require("UEHelpers")
local GetKismetSystemLibrary = UEHelpers.GetKismetSystemLibrary

local ksl = nil
local isBatchInFlight = false
local debounceSeq = 0
local passCounter = 0
local pendingSince = nil          -- 当前防抖链首个事件的时间 / first event time of the pending debounce chain
local streamBurstCount = 0
local lastStreamDbgAt = nil
local pendingReason = nil       -- 等待中批次的触发源 / trigger source of the pending batch
local lastApplyAt = nil         -- 最近一次实际下发的时间 / time of the last real dispatch

-- Windows 上 os.clock() 是进程启动以来的墙钟时间，只用于相对间隔；不可用时退回 os.time()。
-- On Windows os.clock() is wall-clock time since process start; used for relative intervals only, os.time() fallback.
local function nowMs()
    if type(os) == "table" and type(os.clock) == "function" then
        return math.floor(os.clock() * 1000)
    end
    if type(os) == "table" and type(os.time) == "function" then
        return os.time() * 1000
    end
    return 0
end

-- UE4SS 3.0.1 / 4.0.0 的 Lua print 不补换行，显式追加 "\n"。
-- Lua print adds no newline on UE4SS 3.0.1 / 4.0.0, so "\n" is appended explicitly.
local function log(msg)
    print("[UEOpt] " .. tostring(msg) .. "\n")
end

local function dbg(msg)
    if DEBUG_LOG then
        print("[UEOpt][DBG] " .. tostring(msg) .. "\n")
    end
end

-- 流送网格调试日志限速：按时间间隔或累计次数输出 / Rate-limited streaming-cell debug output
local function dbgStreamCell(objName, seq)
    if not DEBUG_LOG then
        return
    end
    streamBurstCount = streamBurstCount + 1
    local t = nowMs()
    local elapsed = (lastStreamDbgAt == nil) and math.huge or (t - lastStreamDbgAt)
    local hitCountStep = (STREAM_DBG_EVERY_N > 0) and (streamBurstCount % STREAM_DBG_EVERY_N == 0)

    if elapsed >= STREAM_DBG_INTERVAL_MS or hitCountStep then
        local count = streamBurstCount
        streamBurstCount = 0
        lastStreamDbgAt = t
        print(string.format(
            "[UEOpt][DBG] StreamCell burst +%d (seq=%d, delay=%dms): %s\n",
            count, seq, STREAMING_SETTLE_DELAY_MS, tostring(objName)
        ))
    end
end

-- 流送防抖到期执行前，把未输出的累计网格数输出一次 / Flush the pending cell count before the batch runs
local function flushStreamBurstSummary()
    if DEBUG_LOG and streamBurstCount > 0 then
        local count = streamBurstCount
        streamBurstCount = 0
        print(string.format("[UEOpt][DBG] StreamCell burst settled (+%d cells before apply).\n", count))
    end
end

local function isValidObject(obj)
    if obj == nil then
        return false
    end
    local ok, valid = pcall(function()
        return obj:IsValid()
    end)
    return ok and valid == true
end

local function getKismet()
    if not isValidObject(ksl) then
        local ok, lib = pcall(GetKismetSystemLibrary)
        if ok then
            ksl = lib
        end
    end
    return isValidObject(ksl) and ksl or nil
end

-- 引擎对象缓存，失效时才重新查找 / Cached engine object, looked up again only when invalid
local engineObj = nil
local function getEngine()
    if not isValidObject(engineObj) then
        local ok, eng = pcall(function()
            return FindFirstOf("Engine")
        end)
        engineObj = (ok and isValidObject(eng)) and eng or nil
    end
    return engineObj
end

-- ============================================================================
-- 三之二、注册表自检 / Registry self-check
-- ============================================================================
-- 档位值、开关名、字段名、重复条目与延迟常量在这里报出，先于事件挂钩和看门狗注册，而不是静默失效。
-- Level values, switch names, field names, duplicates and delay constants are reported here,
-- before any hook or the watchdog is registered.
do
    local issues, seen, sgEnabled = {}, {}, {}
    local knownFields = {
        cvar = true, level1 = true, level2 = true, level3 = true, followup = true,
        skipIfRemove = true, verify = true, startupOnly = true, value = true, feature = true, desc = true,
    }
    if LEVEL ~= 1 and LEVEL ~= 2 and LEVEL ~= 3 then
        table.insert(issues, "LEVEL must be 1, 2 or 3 (got " .. tostring(LEVEL) .. ")")
    end
    for _, section in ipairs(SECTIONS) do
        for _, entry in ipairs(section.items) do
            local label = tostring(entry.cvar or "(unnamed)")
            for field in pairs(entry) do
                if not knownFields[field] then
                    table.insert(issues, label .. ": unknown field '" .. tostring(field) .. "'")
                end
            end
            if type(entry.cvar) ~= "string" or entry.cvar == "" then
                table.insert(issues, "entry without cvar in [" .. section.name .. "]")
            elseif seen[entry.cvar] then
                table.insert(issues, "duplicate cvar " .. entry.cvar)
            end
            if type(entry.cvar) == "string" then
                seen[entry.cvar] = true
                if string.sub(entry.cvar, 1, 3) == "sg." then
                    table.insert(sgEnabled, entry.cvar)
                end
            end
            if entry.feature ~= nil and REMOVE[entry.feature] == nil then
                table.insert(issues, label .. ": feature '" .. tostring(entry.feature) .. "' is not a key of REMOVE")
            end
            if entry.skipIfRemove ~= nil and REMOVE[entry.skipIfRemove] == nil then
                table.insert(issues, label .. ": skipIfRemove '" .. tostring(entry.skipIfRemove) .. "' is not a key of REMOVE")
            end
            if entry.feature ~= nil then
                if type(entry.value) ~= "number" then
                    table.insert(issues, label .. ": value must be a number")
                end
            else
                local hasLevel = false
                for lvl = 1, 3 do
                    local value = entry["level" .. lvl]
                    if value ~= nil then
                        hasLevel = true
                        if type(value) ~= "number" then
                            table.insert(issues, label .. ": level" .. lvl .. " must be a number (got " .. type(value) .. ")")
                        end
                    end
                end
                if not hasLevel then
                    table.insert(issues, label .. ": no level1 / level2 / level3 value")
                end
            end
        end
    end
    local delays = {
        { "LEVEL_SETTLE_DELAY_MS", LEVEL_SETTLE_DELAY_MS },
        { "STREAMING_SETTLE_DELAY_MS", STREAMING_SETTLE_DELAY_MS },
        { "MAX_DEBOUNCE_WAIT_MS", MAX_DEBOUNCE_WAIT_MS },
        { "RETRY_DELAY_MS", RETRY_DELAY_MS },
        { "WATCHDOG_INTERVAL_MS", WATCHDOG_INTERVAL_MS },
        { "WATCHDOG_COOLDOWN_MS", WATCHDOG_COOLDOWN_MS },
        { "DRIFT_WINDOW_MS", DRIFT_WINDOW_MS },
    }
    for _, item in ipairs(delays) do
        if type(item[2]) ~= "number" or item[2] <= 0 then
            table.insert(issues, item[1] .. " must be a positive number (got " .. tostring(item[2]) .. ")")
        end
    end
    local counts = {
        { "MAX_RETRY", MAX_RETRY },
        { "MAX_NOT_READY_RETRY", MAX_NOT_READY_RETRY },
        { "MAX_DRIFT_REAPPLY", MAX_DRIFT_REAPPLY },
    }
    for _, item in ipairs(counts) do
        if type(item[2]) ~= "number" or item[2] < 1 then
            table.insert(issues, item[1] .. " must be at least 1 (got " .. tostring(item[2]) .. ")")
        end
    end
    if type(FOLLOWUP_DELAYS_MS) ~= "table" or #FOLLOWUP_DELAYS_MS == 0 then
        table.insert(issues, "FOLLOWUP_DELAYS_MS must be a non-empty list of delays")
    else
        local previous = 0
        for index, delay in ipairs(FOLLOWUP_DELAYS_MS) do
            if type(delay) ~= "number" or delay <= 0 then
                table.insert(issues, "FOLLOWUP_DELAYS_MS[" .. index .. "] must be a positive number (got " .. tostring(delay) .. ")")
            elseif delay <= previous then
                table.insert(issues, "FOLLOWUP_DELAYS_MS must be strictly ascending (index " .. index .. ")")
            end
            previous = delay
        end
    end
    if #issues > 0 then
        log("Registry self-check found " .. #issues .. " issue(s):")
        for _, issue in ipairs(issues) do
            log("  - " .. issue)
        end
    else
        dbg("Registry self-check passed.")
    end
    if #sgEnabled > 0 then
        log("Note: sg.* group switches enabled (" .. table.concat(sgEnabled, ", ")
            .. "); they reset whole groups and override the r.* entries.")
    end
end

-- ============================================================================
-- 四、命令构建 / Command build
-- ============================================================================

-- 日志用的分组短名，取分组名 "/" 之后的英文 / Short group name for logs (English part after "/")
local function shortSectionName(name)
    return string.match(name or "", "/%s*(.+)$") or name or "?"
end

-- 按注册表顺序遍历全部条目 / Iterate every entry in registry order
local function eachCVar(fn)
    for _, section in ipairs(SECTIONS) do
        for _, entry in ipairs(section.items) do
            fn(entry, section.name)
        end
    end
end

-- 数量类条目：取当前档位的值，无值时向下回退（3 → 2 → 1）；返回 值, 来源标签（如 "L2"）。
-- Quantity entry: value at the current level, falling back 3 -> 2 -> 1; returns value, source label (e.g. "L2").
local function resolveValue(entry)
    for lvl = LEVEL, 1, -1 do
        local value = entry["level" .. lvl]
        if value ~= nil then
            return value, "L" .. lvl
        end
    end
    return nil, nil
end

-- 按当前配置解析条目应下发的值与来源，nil 表示不下发 / Resolve value and source under the current config; nil = skip
local function resolveEntry(entry)
    if entry.startupOnly and not APPLY_STARTUP_CVARS then
        return nil, nil
    end
    if entry.feature ~= nil then
        if REMOVE[entry.feature] then
            return entry.value, entry.feature
        end
        return nil, nil
    end
    if entry.skipIfRemove ~= nil and REMOVE[entry.skipIfRemove] then
        return nil, nil
    end
    return resolveValue(entry)
end

-- 生成下发计划，每项 { entry, value, source, command, section }；followupOnly 时只含 followup 条目。
-- Build the plan, items { entry, value, source, command, section }; followup entries only when followupOnly.
local function buildPlan(followupOnly)
    local plan = {}
    eachCVar(function(entry, sectionName)
        if followupOnly and not entry.followup then
            return
        end
        local value, source = resolveEntry(entry)
        if value ~= nil then
            table.insert(plan, {
                entry   = entry,
                value   = value,
                source  = source,
                command = entry.cvar .. " " .. tostring(value),
                section = sectionName,
            })
        end
    end)
    return plan
end

-- 预览模式打印计划，按分组输出标题 / Print the plan in preview mode with a header per group
local function printPlan(plan)
    local lastSection = nil
    for _, item in ipairs(plan) do
        if item.section ~= lastSection then
            lastSection = item.section
            log("-- " .. tostring(item.section))
        end
        log(string.format("[DRY] %-4s %-60s -- %s", item.source, item.command, item.entry.desc or ""))
    end
end

-- ============================================================================
-- 四之二、回读校验 / Readback
-- ============================================================================

local readbackSupported = true   -- UE4SS 未暴露 GetConsoleVariable* 时置 false / false when the UE4SS build lacks them

-- 整数目标要求精确相等，其余用相对容差；nil 表示未读到，不参与比较。
-- Integer targets must match exactly, others use a relative tolerance; nil means "not read" and never matches.
local function nearlyEqual(a, b)
    if a == nil or b == nil then
        return false
    end
    if a == b then
        return true
    end
    if b == math.floor(b) then
        return false
    end
    -- 小数值目标（如 0.0002）不再被整型 0 误判命中 / relative tolerance so a tiny target is not matched by an int 0
    return math.abs(a - b) <= 1e-6 + 1e-4 * math.abs(b)
end

-- 有浮点读数时以浮点为准（整型读数是取整结果），否则用整型。
-- Prefer the float reading when present (the int reading is rounded), otherwise the int one.
local function valueMatches(intValue, floatValue, target)
    if floatValue ~= nil then
        return nearlyEqual(floatValue, target)
    end
    return nearlyEqual(intValue, target)
end

-- 读取 CVar 当前值，返回 整型, 浮点。单条失败返回 nil, nil。
-- Read a CVar, returns int, float. nil, nil on failure.
-- 只有 GetConsoleVariable* 接口不存在才关闭回读，单条读取失败只影响该条。
-- Readback is disabled only when the GetConsoleVariable* API is missing; a single failed read affects that entry only.
local function readCVar(kismet, name, target)
    if type(kismet.GetConsoleVariableIntValue) ~= "function" then
        readbackSupported = false
        return nil, nil
    end
    local okInt, intValue = pcall(function()
        return kismet:GetConsoleVariableIntValue(name)
    end)
    if not okInt then
        return nil, nil
    end
    local hasFloat = type(kismet.GetConsoleVariableFloatValue) == "function"
    -- 非零整数目标被整型读数命中时省去浮点读取；目标为 0 或小数时必须读浮点，整型 0 可能只是取整结果。
    -- A non-zero integer target matched by the int reading skips the float read; a zero or fractional target
    -- must read the float, since int 0 may just be a rounded value.
    if target ~= nil and target ~= 0 and target == math.floor(target) and intValue == target then
        return intValue, nil
    end
    if not hasFloat then
        return nil, nil
    end
    local okFloat, floatValue = pcall(function()
        return kismet:GetConsoleVariableFloatValue(name)
    end)
    if not okFloat then
        return nil, nil
    end
    return intValue, floatValue
end

-- 至少一次回读到目标值的条目，看门狗只监控这些 / Entries that matched their target at least once; watchdog scope
local confirmedApplied = {}
-- 目标为 0 且下发前后都读到 0 的条目：可能本就为 0，也可能不存在；纳入监控无害，且能捕获之后被改成非 0。
-- Target-0 entries reading 0 before and after: already 0 or missing; harmless to monitor, catches later non-zero values.
local watchedZero = {}
-- 首轮整批是否已完整下发 / Whether the first full pass has completed
local firstPassDone = false

-- 对计划逐条回读，返回 applied / overridden / absent / unverified 计数、明细与分组统计。
-- Read back every planned item; returns the four counts, mismatch details and per-group tallies.
--   applied     读到目标值（目标 0 需下发前非 0 或此前确认过）/ target read back (target 0 needs a non-zero "before")
--   overridden  读到非目标值，游戏改写了它 / non-target value, rewritten by the game
--   absent      目标非 0、读到 0、下发前为 0 且未确认过：该构建没有此 CVar / missing in this build
--   unverified  目标 0、前后都是 0 且未确认过 / target 0, 0 before and after, never confirmed
local function verifyPlan(kismet, plan, before)
    local applied, overridden, absent, unverified = 0, 0, 0, 0
    local unread = 0
    local details = {}
    local bySection, sectionIndex = {}, {}
    for _, item in ipairs(plan) do
        local intValue, floatValue = readCVar(kismet, item.entry.cvar, item.value)
        if intValue == nil then
            -- 单条读失败只跳过该条，不中断整轮校验 / a failed read skips only this entry
            unread = unread + 1
            goto continue
        end
        local cvar = item.entry.cvar
        local pre = before and before[cvar]
                    local preNonZero = pre ~= nil and (pre[1] ~= 0 or (pre[2] ~= nil and pre[2] ~= 0))
        local isZero = intValue == 0 and (floatValue or intValue) == 0
        local sectionName = shortSectionName(item.section)
        local tally = bySection[sectionIndex[sectionName]]
        if tally == nil then
            tally = { name = sectionName, applied = 0, overridden = 0, absent = 0, unverified = 0 }
            sectionIndex[sectionName] = #bySection + 1
            table.insert(bySection, tally)
        end
        -- 浮点读数优先；目标为 0 时整型 0 不算生效 / float reading wins, an int 0 does not prove a zero target
        local matched = valueMatches(intValue, floatValue, item.value)
        if matched and (item.value ~= 0 or preNonZero or confirmedApplied[cvar]) then
            applied = applied + 1
            tally.applied = tally.applied + 1
            confirmedApplied[cvar] = true
        elseif matched then
            unverified = unverified + 1
            tally.unverified = tally.unverified + 1
            watchedZero[cvar] = true
        elseif isZero and not preNonZero and not confirmedApplied[cvar] then
            absent = absent + 1
            tally.absent = tally.absent + 1
            table.insert(details, "[absent] " .. cvar .. " expected " .. tostring(item.value))
        elseif isZero then
            -- 下发前非 0、下发后为 0：CVar 存在，是游戏改回了 0 / non-zero before, 0 after: exists, reset by the game
            overridden = overridden + 1
            tally.overridden = tally.overridden + 1
            table.insert(details, string.format(
                "[overridden] %s expected %s, got int=0 float=0 (was %s before dispatch)",
                cvar, tostring(item.value), pre and tostring(pre[2]) or "n/a"
            ))
        else
            overridden = overridden + 1
            tally.overridden = tally.overridden + 1
            table.insert(details, string.format(
                "[overridden] %s expected %s, got int=%s float=%s",
                cvar, tostring(item.value), tostring(intValue), tostring(floatValue)
            ))
        end
        ::continue::
    end
    if #plan > 0 and unread == #plan then
        -- 全部读取失败：按接口不可用处理 / every read failed: treat the API as unavailable
        readbackSupported = false
    end
    return applied, overridden, absent, unverified, details, bySection, unread
end

-- 游戏持续改写、看门狗已放弃的条目 / Entries given up by the watchdog
local driftGiveUp = {}

-- 收集已确认条目中当前值偏离目标的项目，返回计划项与名称列表 / Collect drifted confirmed entries (items, names)
local function collectDrift(kismet, plan)
    local items, names, watched = {}, {}, 0
    for _, item in ipairs(plan) do
        local cvar = item.entry.cvar
        if (confirmedApplied[cvar] or watchedZero[cvar]) and not driftGiveUp[cvar] then
            local intValue, floatValue = readCVar(kismet, cvar, item.value)
            watched = watched + 1
            -- 单条读失败只跳过该条，不中断整轮 / a failed read skips only this entry
            if intValue ~= nil and not valueMatches(intValue, floatValue, item.value) then
                table.insert(items, item)
                table.insert(names, string.format("%s=%s", cvar, tostring(floatValue or intValue)))
            end
        end
    end
    return items, names, watched
end

-- ============================================================================
-- 五、批次执行 / Batch execution
-- 返回 "ok" | "busy" | "notready" | "stale" | "failed"
-- ============================================================================

local runWithRetry  -- 前置声明 / forward declaration

-- planOverride：显式计划（看门狗定向重放用），为空时按 followupOnly 构建。
-- planOverride: explicit plan for targeted watchdog replays; built from followupOnly when nil.
-- onDone(result)：批次在游戏线程跑完后回到异步线程通知一次。
--   completed  全部命令已尝试 / every command was attempted
--   stale      执行时已被更新的事件取代 / superseded by a newer event before it ran
--   failed     引擎对象在执行时失效且重试用尽，或回调出错 / engine objects lost at run time with retries exhausted, or a Lua error
-- onDone(result): called once on the async thread after the batch ran on the game thread.
local applyEpoch = 0    -- 批次开始下发时加一，用来丢弃过时的漂移结果 / bumped when a batch starts dispatching; drops stale drift results

-- 把批次结果交回异步线程 / Hand the batch result back to the async thread
local function reportDone(onDone, result)
    if onDone == nil then
        return
    end
    local ok, err = pcall(ExecuteWithDelay, 0, function()
        local called, callErr = pcall(onDone, result)
        if not called then
            log("Batch result handler failed: " .. tostring(callErr))
        end
    end)
    if not ok then
        log("Failed to report batch result: " .. tostring(err))
    end
end

local function runBatchOnce(seq, tag, followupOnly, planOverride, onDone)
    -- seq 为 nil 表示不参与世代作废：看门狗重放即使晚于新批次，也只是再写一遍相同目标值；
    -- 若按世代丢弃，漂移计数已加过，该条目会被冤枉放弃。
    -- A nil seq opts out of generation invalidation: a late watchdog replay only rewrites the same target values,
    -- while dropping it as stale would give up on an entry whose drift count was already bumped.
    if seq ~= nil and seq ~= debounceSeq then
        return "stale"
    end
    if isBatchInFlight then
        return "busy"
    end

    -- 预览模式不进入游戏线程，也不依赖 kismet / engine / Preview mode never touches the game thread
    if DRY_RUN then
        local plan = planOverride or buildPlan(followupOnly)
        pendingSince = nil
        pendingReason = nil
        log(string.format("DRY-RUN %s: would dispatch %d commands (list printed at load).", tag, #plan))
        if onDone then
            onDone("completed")
        end
        return "ok"
    end

    local kismet = getKismet()
    local engine = getEngine()
    if kismet == nil or engine == nil then
        dbg("Skip " .. tag .. ": kismet/engine not ready")
        return "notready"
    end

    isBatchInFlight = true
    passCounter = passCounter + 1
    local passId = passCounter
    local plan = planOverride or buildPlan(followupOnly)
    local queuedAt = nowMs()

    local ok, err = pcall(function()
        ExecuteInGameThread(function()
            -- 回调体包在 pcall 中并无条件复位 isBatchInFlight，任何 Lua 错误都不会让后续批次永远 busy。
            -- Body runs in pcall and resets isBatchInFlight unconditionally, so no Lua error leaves later batches "busy".
            local result = "error"
            local bodyOK, bodyErr = pcall(function()
                local activeKismet = getKismet()
                local activeEngine = getEngine()
                local dispatched = 0
                local failed = 0
                if activeKismet ~= nil and activeEngine ~= nil then
                    result = "stale"
                    local t0 = nowMs()
                    -- 整批且回读可用时，下发前快照全部条目：目标 0 靠"前非 0 → 后 0"证明生效，
                    -- Snapshot before a full pass: target-0 entries prove they applied via "non-zero -> 0",
                    -- 目标非 0 靠同一快照区分"被改回 0"与"不存在"。
                    -- non-zero targets use it to tell "reset to 0" from "missing".
                    local before, reads = nil, 0
                    if READBACK and readbackSupported and not followupOnly then
                        before = {}
                        for _, item in ipairs(plan) do
                            local intValue, floatValue = readCVar(activeKismet, item.entry.cvar)
                            reads = reads + 1
                            -- 单条读失败只丢该条的快照 / a failed read drops only this entry's snapshot
                            if intValue ~= nil then
                                before[item.entry.cvar] = { intValue, floatValue }
                            end
                        end
                    end
                    local t1 = nowMs()
                    applyEpoch = applyEpoch + 1
                    for _, item in ipairs(plan) do
                        if seq ~= nil and seq ~= debounceSeq then
                            break
                        end
                        local commandOK = pcall(function()
                            activeKismet:ExecuteConsoleCommand(activeEngine, item.command, nil)
                        end)
                        if commandOK then
                            dispatched = dispatched + 1
                        else
                            log("Command failed: " .. item.command)
                            failed = failed + 1
                        end
                    end
                    local t2 = nowMs()
                    -- 回读只在整批时做，补刷是整批的子集 / Readback on full passes only; follow-ups are a subset
                    if READBACK and readbackSupported and not followupOnly and (dispatched + failed) == #plan then
                        local applied, overridden, absent, unverified, details, bySection, unread = verifyPlan(activeKismet, plan, before)
                        if readbackSupported then
                            log(string.format(
                                "Readback #%d: applied %d, overridden %d, absent %d, unverified(target 0) %d, total %d.",
                                passId, applied, overridden, absent, unverified, #plan
                            ))
                            if unread > 0 then
                                log(string.format("  %d entries could not be read back.", unread))
                            end
                            -- 明细只完整打印首轮，其余轮次仅 DEBUG_LOG 下输出 / Full details on pass 1 only, then DEBUG_LOG
                            if DEBUG_LOG or passId == 1 then
                                -- 分组汇总只列有 absent / overridden 的组 / List only groups with absent / overridden entries
                                for _, tally in ipairs(bySection) do
                                    if tally.absent > 0 or tally.overridden > 0 then
                                        log(string.format("  [%s] applied %d, overridden %d, absent %d, unverified %d",
                                            tally.name, tally.applied, tally.overridden, tally.absent, tally.unverified))
                                    end
                                end
                                for _, detail in ipairs(details) do
                                    if passId == 1 then log("  " .. detail) else dbg(detail) end
                                end
                            end
                        else
                            log("Readback unavailable: KismetSystemLibrary:GetConsoleVariable* not exposed by this UE4SS build.")
                        end
                    end
                    local t3 = nowMs()
                    if (dispatched + failed) == #plan then
                        result = "completed"
                    end
                    if DEBUG_LOG then
                        dbg(string.format("Timing #%d (%s): snapshot %dms / %d reads, dispatch %dms / %d commands, readback %dms.",
                            passId, tag, t1 - t0, reads, t2 - t1, dispatched + failed, t3 - t2))
                    end
                else
                    -- 排队时对象有效、执行时已失效，交给重试 / objects were valid when queued but are gone at run time
                    result = "notready"
                    dbg(tag .. ": kismet/engine lost before the batch could run on the game thread")
                end
                if dispatched > 0 then
                    lastApplyAt = nowMs()
                end
                -- 整批全部尝试过即视为首轮完成：个别命令失败不再让后续触发退回整批重发 / First pass counts as done once every command was attempted
                if (dispatched + failed) == #plan and not followupOnly then
                    firstPassDone = true
                end
                dbg(string.format("Dispatched %d/%d commands (%s #%d), %d failed. Queued %dms ago.",
                    dispatched, #plan, tag, passId, failed, nowMs() - queuedAt))
            end)
            isBatchInFlight = false
            -- 只有属于当前世代的整批才清除防抖状态；补刷与定向重放（seq 为 nil）不碰新事件的等待计时。
            -- Only a full pass of the current generation clears the debounce state; follow-ups and
            -- targeted replays (seq = nil) leave the pending event's timing alone.
            if seq ~= nil and seq == debounceSeq then
                pendingSince = nil
                pendingReason = nil
            end
            if not bodyOK then
                log("Batch " .. tostring(tag) .. " aborted by a Lua error: " .. tostring(bodyErr))
            end
            reportDone(onDone, result)
        end)
    end)

    if not ok then
        isBatchInFlight = false
        log("Failed to queue command batch: " .. tostring(err))
        return "failed"
    end
    return "ok"
end

-- 批次冲突或引擎未就绪时延后重试，而不是丢弃本轮；未就绪允许更长的等待。
-- Retry on busy / not-ready instead of dropping the pass; not-ready gets a longer budget.
-- 排队后才在游戏线程发现引擎对象失效的批次同样重试，重试用尽时向 onDone 报 failed。
-- A batch that only loses the engine objects once it runs is retried the same way; onDone gets "failed" when retries run out.
runWithRetry = function(seq, tag, followupOnly, attempt, planOverride, onDone)
    local stillCurrent = seq == nil or seq == debounceSeq
    local status = runBatchOnce(seq, tag, followupOnly, planOverride, function(result)
        if result ~= "notready" then
            if onDone then
                onDone(result)
            end
            return
        end
        -- 执行时引擎对象失效：按未就绪重试 / engine objects missing at run time: retry as not-ready
        if stillCurrent and attempt < MAX_NOT_READY_RETRY then
            ExecuteWithDelay(RETRY_DELAY_MS, function()
                runWithRetry(seq, tag, followupOnly, attempt + 1, planOverride, onDone)
            end)
        else
            dbg("Give up " .. tag .. ": engine not ready after " .. tostring(MAX_NOT_READY_RETRY) .. " retries")
            if onDone then
                onDone("failed")
            end
        end
    end)
    local maxRetry = (status == "notready") and MAX_NOT_READY_RETRY or MAX_RETRY
    if (status == "busy" or status == "notready") and stillCurrent and attempt < maxRetry then
        ExecuteWithDelay(RETRY_DELAY_MS, function()
            runWithRetry(seq, tag, followupOnly, attempt + 1, planOverride, onDone)
        end)
    elseif (status == "busy" or status == "notready") and stillCurrent then
        dbg("Give up " .. tag .. ": " .. (status == "busy" and "batch still in flight" or "engine not ready")
            .. " after " .. tostring(maxRetry) .. " retries")
        if onDone then
            onDone("failed")
        end
    end
end

-- ============================================================================
-- 六、防抖调度 / Debounced scheduling
-- ============================================================================

-- 前置声明：漂移检查定义在"看门狗"一节 / Forward declaration: driftCheck is defined in the watchdog section
local driftCheck

-- 整批的补刷从整批在游戏线程实际完成后起算；整批被加载阻塞或重试时，补刷跟着顺延。
-- Follow-ups of a full pass are timed from when the pass actually completed on the game thread;
-- they wait while the pass is blocked or retried by a loading screen.
local function scheduleFollowups(reason)
    for index, delay in ipairs(FOLLOWUP_DELAYS_MS) do
        ExecuteWithDelay(delay, function()
            runWithRetry(nil, reason .. "#followup" .. index, true, 1)
        end)
    end
end

-- 重置防抖序号，安排 #init 与多次延迟 #followup / Reset the debounce sequence and schedule #init + #followup passes
local function scheduleDebouncedApply(reason, delayMs, streamObjName)
    local t = nowMs()
    if pendingSince == nil then
        pendingSince = t
    end
    local waitMs = delayMs or LEVEL_SETTLE_DELAY_MS
    -- 关卡排期不被紧随其后的流送网格拖后，两者都等待时取较短延迟 / A pending level apply is not delayed by stream cells
    if pendingSince ~= nil and pendingReason ~= nil and pendingReason ~= "StreamCell" and reason == "StreamCell" then
        waitMs = math.min(waitMs, LEVEL_SETTLE_DELAY_MS)
    end
    pendingReason = reason

    -- 事件不停时至少每隔 MAX_DEBOUNCE_WAIT_MS 执行一次 / Force an apply at least every MAX_DEBOUNCE_WAIT_MS
    if t - pendingSince >= MAX_DEBOUNCE_WAIT_MS then
        dbg(string.format("Max wait reached (%dms), applying immediately.", t - pendingSince))
        waitMs = 0
        pendingSince = t
    end

    debounceSeq = debounceSeq + 1
    local currentSeq = debounceSeq

    if reason == "StreamCell" then
        dbgStreamCell(streamObjName, currentSeq)
    else
        dbg("Debounce reset by " .. tostring(reason) .. " (delay=" .. tostring(waitMs) .. "ms) -> seq=" .. tostring(currentSeq))
    end

    ExecuteWithDelay(waitMs, function()
        if currentSeq ~= debounceSeq then
            return
        end
        flushStreamBurstSummary()
        -- 首轮之后、回读与看门狗可用时，关卡 / 流送触发只做漂移检查；跑图时这类触发每 1~2 秒一次，整批重发是纯开销。
        -- After the first pass, level / streaming triggers only drift-check: open worlds fire them every 1-2 s.
        -- ApplySettings 与启动兜底仍整批下发 / ApplySettings and the startup fallback still dispatch fully.
        local checkOnly = reason ~= "ApplySettings" and reason ~= "StartupFallback" and firstPassDone
            and WATCHDOG and READBACK and readbackSupported
        if checkOnly then
            pendingSince = nil
            pendingReason = nil
            if not driftCheck(reason) then
                dbg("Drift check (" .. reason .. ") skipped: cooldown or batch in flight.")
            end
            return
        end
        -- 只有真正跑完的整批才补刷；被新事件取代的整批由新事件自己的补刷负责
        -- Only a pass that actually ran gets follow-ups; a superseded pass leaves them to the newer event.
        runWithRetry(currentSeq, reason .. "#init", false, 1, nil, function(result)
            if result == "completed" then
                scheduleFollowups(reason)
            end
        end)
    end)
end

-- ============================================================================
-- 七、事件挂接 / Hooks
-- ============================================================================

-- 监听新 Level：/_Generated_/ 为 World Partition 流送网格，其余为常规关卡；
-- Watch new Levels: /_Generated_/ marks World Partition cells, anything else is a normal level;
-- TrashedPackage 里的 Level 不是真实加载，忽略 / Levels in TrashedPackage are GC artifacts and are ignored.
NotifyOnNewObject("/Script/Engine.Level", function(createdObj)
    local objName = ""
    local isGeneratedCell = false
    pcall(function()
        if createdObj ~= nil and createdObj:IsValid() then
            objName = createdObj:GetFullName()
            if string.find(objName, "TrashedPackage", 1, true) then
                return
            end
            if string.find(objName, "/_Generated_/", 1, true) then
                isGeneratedCell = true
            end
        end
    end)
    if string.find(objName, "TrashedPackage", 1, true) then
        dbg("Ignored trash-package level: " .. objName)
        return
    end
    if isGeneratedCell then
        scheduleDebouncedApply("StreamCell", STREAMING_SETTLE_DELAY_MS, objName)
    else
        dbg("Level created: " .. objName)
        scheduleDebouncedApply("Level", LEVEL_SETTLE_DELAY_MS)
    end
end)

-- 启动兜底：1500ms 内没有任何事件排期时主动调度一次首轮 / Startup fallback when no event arrived within 1500 ms
ExecuteWithDelay(1500, function()
    if debounceSeq == 0 then
        scheduleDebouncedApply("StartupFallback", LEVEL_SETTLE_DELAY_MS)
    end
end)

-- 监听游戏内画质变更，玩家改设置后立即补刷；部分游戏只调用 ApplyNonResolutionSettings，两个都挂。
-- Re-apply after in-game graphics changes; both ApplySettings and ApplyNonResolutionSettings are hooked.
if HOOK_APPLY_SETTINGS then
    for _, functionName in ipairs({
        "/Script/Engine.GameUserSettings:ApplySettings",
        "/Script/Engine.GameUserSettings:ApplyNonResolutionSettings",
    }) do
        local ok, err = pcall(RegisterHook, functionName, function()
            dbg("GameUserSettings changed -> reschedule")
            scheduleDebouncedApply("ApplySettings", LEVEL_SETTLE_DELAY_MS)
        end)
        if not ok then
            log("Hook failed: " .. functionName .. " (" .. tostring(err) .. ")")
        end
    end
end

-- 看门狗：钩子捕获不到 C++ 直接改可伸缩性分组的情况，因此定期回读已确认条目；
-- Watchdog: C++ scalability changes bypass the hook, so confirmed entries are re-read periodically.
-- 回读在游戏线程执行，结果交回异步线程做定向重放；不升级为整批重发，整批只会把游戏硬覆盖的条目再写一遍。
-- Reads run on the game thread and drift is replayed on the async thread; no escalation to a full re-apply.
local driftCount = {}       -- 条目在窗口期内的漂移次数与最近时间 / per-entry drift count and last time in the window

local function handleDrift(items, names, collectedAt, collectedEpoch)
    -- 收集之后若有批次开始下发，结果已过时，丢弃 / Drop if any batch started dispatching since collection
    if (collectedEpoch ~= nil and collectedEpoch ~= applyEpoch)
       or (collectedAt ~= nil and lastApplyAt ~= nil and lastApplyAt > collectedAt) then
        dbg("Watchdog: drift result discarded (a newer batch was applied).")
        return
    end
    local t = nowMs()
    local targeted, givenUp, retries, bumped = {}, {}, {}, {}
    for index, item in ipairs(items) do
        local cvar = item.entry.cvar
        local record = driftCount[cvar]
        if record == nil or (t - record.at) >= DRIFT_WINDOW_MS then
            record = { n = 0, at = t }
            driftCount[cvar] = record
        end
        record.n = record.n + 1
        record.at = t
        if record.n > MAX_DRIFT_REAPPLY then
            driftGiveUp[cvar] = true
            table.insert(givenUp, names[index])
        else
            table.insert(targeted, item)
            table.insert(bumped, record)
            if record.n > 1 then
                table.insert(retries, string.format("%s(%d/%d)", cvar, record.n, MAX_DRIFT_REAPPLY))
            end
        end
    end
    if #givenUp > 0 then
        log("Watchdog: giving up on " .. #givenUp .. " CVar(s) the game keeps overriding: " .. table.concat(givenUp, ", "))
    end
    if #targeted > 0 then
        local targetedNames = {}
        for _, item in ipairs(targeted) do
            table.insert(targetedNames, item.entry.cvar)
        end
        log(string.format("Watchdog: %d confirmed CVar(s) overridden -> targeted replay: %s%s",
            #targeted, table.concat(targetedNames, ", "),
            #retries > 0 and ("; retry " .. table.concat(retries, ", ")) or ""))
        -- 漂移次数先计入以便标注；重放没有真正下发时退回，条目不会因未执行的重放被放弃。
        -- The count is bumped up front for the log line and rolled back when the replay never dispatched,
        -- so an entry is not given up on because of a replay that never ran.
        runWithRetry(nil, "Drift#targeted", false, 1, targeted, function(result)
            if result ~= "completed" then
                for _, record in ipairs(bumped) do
                    record.n = math.max(0, record.n - 1)
                end
                dbg("Drift replay did not dispatch (" .. tostring(result) .. "), drift count rolled back for " .. #bumped .. " CVar(s).")
            end
        end)
    end
end

-- 漂移检查：在游戏线程回读已确认条目，发现漂移再交回异步线程处理；返回是否已排期。
-- Drift check: re-read confirmed entries on the game thread, hand drift back for handling; returns whether scheduled.
-- 同一时刻只允许一个检查排队：游戏线程被加载阻塞时定时器仍在触发，否则解阻塞后排队检查会连跑多次，
-- Only one check may be queued: while loading blocks the game thread the timer keeps firing, and queued checks
-- 瞬间耗尽每条目的漂移预算（实测 23 秒阻塞累积 8 次）。
-- would run back-to-back afterwards and burn every entry's drift budget (8 piled up over a 23 s stall).
local driftCheckInFlight = false
driftCheck = function(cause)
    local kismet = getKismet()
    local t = nowMs()
    -- 冷却期内、批次执行中、首轮未完成或已有检查排队时不检查 / Skip during cooldown, in-flight batch, before first pass, or when queued
    if kismet == nil or not readbackSupported or isBatchInFlight or not firstPassDone
       or (lastApplyAt == nil or (t - lastApplyAt) < WATCHDOG_COOLDOWN_MS) then
        return false
    end
    if driftCheckInFlight then
        dbg("Drift check (" .. cause .. "): previous check still queued on the game thread, skipping.")
        return true
    end
    driftCheckInFlight = true
    local plan = buildPlan(false)
    -- 记下收集前的批次编号：收集后若又有批次开始下发，结果按过时丢弃
    -- Epoch before collection: a batch starting afterwards makes the result stale
    local checkEpoch = applyEpoch
    local queued, queueErr = pcall(ExecuteInGameThread, function()
        local items, names, watched = {}, {}, 0
        local startedAt = nowMs()
        local ok, err = pcall(function()
            local activeKismet = getKismet()
            if activeKismet ~= nil then
                items, names, watched = collectDrift(activeKismet, plan)
            end
        end)
        driftCheckInFlight = false
        if not ok then
            log("Drift check failed: " .. tostring(err))
            return
        end
        if DEBUG_LOG and (#items > 0 or cause ~= "watchdog") then
            dbg(string.format("Timing drift check (%s): %d watched entries read in %dms.", cause, watched, nowMs() - startedAt))
        end
        if #items > 0 then
            local collectedAt = nowMs()
            -- 回到异步线程再排期，不在游戏线程回调里嵌套下发 / Hand back to the async thread before scheduling
            local handed, handErr = pcall(ExecuteWithDelay, 0, function()
                handleDrift(items, names, collectedAt, checkEpoch)
            end)
            if not handed then
                log("Drift check could not hand its result back: " .. tostring(handErr))
            end
        elseif cause ~= "watchdog" then
            dbg("Drift check (" .. cause .. "): none drifted.")
        end
    end)
    -- 排队失败时复位标志，否则之后的检查全部被跳过 / Reset the flag so later checks are not skipped forever
    if not queued then
        driftCheckInFlight = false
        log("Drift check could not be queued on the game thread: " .. tostring(queueErr))
        return false
    end
    return true
end
local function scheduleWatchdogTick()
    ExecuteWithDelay(WATCHDOG_INTERVAL_MS, function()
        -- 先约下一轮再检查：检查出错也不断掉递归链 / Schedule the next tick first so an error cannot break the chain
        scheduleWatchdogTick()
        local ok, err = pcall(driftCheck, "watchdog")
        if not ok then
            log("Watchdog tick failed: " .. tostring(err))
        end
    end)
end
if WATCHDOG and READBACK then
    scheduleWatchdogTick()
end

-- ============================================================================
-- 八、加载摘要 / Startup summary
-- ============================================================================
-- 启动摘要：下发条数与调度参数 / Startup summary: command counts and schedule
do
    local plan = buildPlan(false)
    local followupCount = #buildPlan(true)
    local removed = {}
    for feature, enabled in pairs(REMOVE) do
        if enabled then
            table.insert(removed, feature)
        end
    end
    table.sort(removed)
    local suffix = (#removed > 0) and (" +removed:" .. table.concat(removed, ",")) or ""
    if WATCHDOG and not READBACK then
        suffix = suffix .. " [watchdog off: READBACK=false]"
    end
    log(string.format(
        "Loaded level %d preset%s%s: %d commands in %d sections (%d followup).",
        LEVEL, suffix, DRY_RUN and " [DRY-RUN]" or "", #plan, #SECTIONS, followupCount
    ))
    -- 预览模式输出完整清单与调度表；来源列 L1/L2/L3 为档位，其余为开关名。
    -- Preview mode prints the full list and schedule; the source column is L1/L2/L3 or a switch name.
    if DRY_RUN then
        printPlan(plan)
        local followupText = {}
        for index, delay in ipairs(FOLLOWUP_DELAYS_MS) do
            table.insert(followupText, string.format("followup%d @+%dms", index, delay))
        end
        log(string.format(
            "Schedule: init @%dms (level) / @%dms (stream cell), max wait %dms; %s after the pass completes; watchdog every %dms (%s); later triggers: %s.",
            LEVEL_SETTLE_DELAY_MS, STREAMING_SETTLE_DELAY_MS, MAX_DEBOUNCE_WAIT_MS,
            table.concat(followupText, ", "), WATCHDOG_INTERVAL_MS,
            (WATCHDOG and READBACK) and "on" or "off",
            (WATCHDOG and READBACK) and "drift check only (ApplySettings still re-dispatches)" or "full re-dispatch"
        ))
    end
    if DEBUG_LOG then
        -- 当前配置下不下发的条目 / Entries not dispatched under the current config
        local levelInactive, featureOff, startupSkipped = {}, {}, {}
        eachCVar(function(entry)
            if entry.startupOnly and not APPLY_STARTUP_CVARS then
                table.insert(startupSkipped, entry.cvar)
            elseif entry.feature ~= nil then
                if not REMOVE[entry.feature] then
                    table.insert(featureOff, entry.cvar)
                end
            elseif entry.skipIfRemove == nil or not REMOVE[entry.skipIfRemove] then
                if resolveValue(entry) == nil then
                    table.insert(levelInactive, entry.cvar)
                end
            end
        end)
        if #levelInactive > 0 then
            log("Not active at LEVEL " .. LEVEL .. " (no value at this level or below): " .. table.concat(levelInactive, ", "))
        end
        if #featureOff > 0 then
            log("Skipped (REMOVE switch off): " .. table.concat(featureOff, ", "))
        end
        if #startupSkipped > 0 then
            log("Skipped (startup-only, APPLY_STARTUP_CVARS=false): " .. table.concat(startupSkipped, ", "))
        end
        dbg("UE4SS API: " .. ((type(ExecuteInGameThreadWithDelay) == "function") and "delayed-action system (4.x)" or "legacy (3.x)"))
        local pending = {}
        eachCVar(function(entry)
            if entry.verify then
                table.insert(pending, entry.cvar)
            end
        end)
        if #pending > 0 then
            log("Verify in game console (value range unconfirmed): " .. table.concat(pending, ", "))
        end
    end
end
