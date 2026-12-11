# UEOpt 交接说明与后续方向建议

> 面向接手者（人或 AI）。目标是让接手方在不重读全部聊天记录的情况下，理解这个脚本 "是什么、为什么这样设计、哪些路已经走过、接下来往哪走"。
> 日期：2026-11-29。对应文件：
> `Scripts/main.lua`
> （2193 行，单文件）。



***

## 1. 项目定位（一句话）

面向 UE4 / UE5 游戏的 **通用** 性能 CVar 预设：一个 UE4SS Lua 脚本，在关卡加载、流送网格、画质设置变更时，按档位把一批渲染 / 流送 CVar 下发到游戏，并在允许时回读校验、发现漂移后重放。

## 2. 不可动摇的设计决定（用户明确拍板，勿推翻）



| 决定               | 含义                                                                                            |
| ---------------- | --------------------------------------------------------------------------------------------- |
| 单文件              | 不拆 `preset.lua` / `engine.lua` / `main.lua`，不按游戏 Profile                                      |
| 通用               | 不做按游戏名的特判；同一份脚本跑所有 UE 游戏                                                                      |
| 不拆 "启动期 CVar" 清单 | 需要重启才生效的参数不单独成表，保留在主表里                                                                        |
| 分档两维             | `LEVEL` 1/2/3（锚定引擎 BaseScalability.ini 高 / 中 / 低）+ `REMOVE.{gi,atmosphere,distortion}` 整类功能开关 |
| 游戏硬覆盖不压制         | 游戏同步拒绝的 CVar 不持续对抗；看门狗连续 3 次被覆盖即自关                                                            |
| 注释中英双语           | 中文一行、英文一行；条目 "一字段一行"，可选条目以 `--` 注释形式放在各组末尾                                                    |
| 只发一个版本           | 默认 `LEVEL = 3`，N 网文案说明如何改档                                                                    |

外部审查报告（`UEOpt-审查报告.md`）里的 "拆文件"" 多预设 ""overridden 自动并入 followup" 等建议均已被评估为**不采纳**，原因见第 6 节。

## 3. 当前结构速览



```
一、配置开关        LEVEL / REMOVE / DEBUG_LOG / DRY_RUN / READBACK / HOOK_APPLY_SETTINGS / WATCHDOG / APPLY_STARTUP_CVARS + 各延时常量
二、CVar 注册表     SECTIONS = { {name, items} }  11 组（第 11 组为启动期，默认跳过）；默认 LEVEL 3 下发 100 条，其中 24 条 followup；数量类用 level1/2/3，开关类用 value+feature，startupOnly 条目受 APPLY_STARTUP_CVARS 控制
三、工具函数        nowMs / log / dbg / getKismet / getEngine（均带缓存）
三之二、注册表自检  字段名、档位值、开关名、重复条目、延迟常量、sg.* 提示；位于挂钩与看门狗注册之前
四、命令构建        resolveValue（向下回退 3→2→1）→ resolveEntry（feature / skipIfRemove）→ buildPlan
四之二、回读校验    readCVar（非零整数目标被整型读数命中才跳过浮点，其余以浮点读数为准）→ verifyPlan（整批前快照全部条目；applied / overridden / absent / unverified）
                    → confirmedApplied + watchedZero（看门狗监控集）→ collectDrift
五、批次执行        runBatchOnce（ExecuteInGameThread，回调体整体 pcall，结束无条件复位 isBatchInFlight；seq=nil 表示不参与世代作废）
                    → runWithRetry（busy 200ms×50 / notready 200ms×40）→ 批次结果 completed / stale / failed 回传异步线程
六、防抖调度        debounceSeq 世代号作废 + pendingSince 饥饿保护（10s 强制）+ 关卡排期不被流送网格拖后
                    首轮之后：关卡 / 流送触发 → driftCheck（只回读，有漂移才定向重放）；ApplySettings / 启动兜底 → 整批
七、事件挂接        NotifyOnNewObject(Level) / RegisterHook(ApplySettings, ApplyNonResolutionSettings) / 看门狗 3s（与触发共用 driftCheck，同一时刻只排一个检查）
八、加载摘要        注册表自检 → 汇总日志 → DRY_RUN 清单（含调度表）
```

关键时序：事件 → 防抖 800ms（关卡）/1800ms（流送网格）→ 首轮：`#init` 全量 100 → 整批在游戏线程实际完成后 +2500ms / +6000ms 两次 `#followup`（仅 `followup = true` 的 24 条）；

之后每次触发：游戏线程回读已确认条目 → 无漂移结束；有漂移 → `Drift#targeted` 只重放漂移条目 → 窗口期（15s）内再漂移继续定向重试并计数 → 超过 3 次单独放弃（无整批升级）。

`READBACK=false`（或看门狗关闭）时退回旧路径：每次触发都整批 `#init` + 两次 followup。

## 4. 已掌握的实测事实（四款游戏，均已实跑）



| 游戏      | 引擎     | 结果                                           |
| ------- | ------ | -------------------------------------------- |
| 明末：渊虚之羽 | UE 5.1 | 47/47 生效                                     |
| 黑神话：悟空  | UE 5.x | 46 生效、1 absent                               |
| 星刃      | UE4    | 32 生效、15 absent（全是 UE5 专属组：Lumen / Nanite 等） |
| 影之刃零    | UE 5.7 | 仅 12 条生效，其余被游戏同步拒绝 / 回滚，Lua 层绕不过             |

工程结论：



* `KismetSystemLibrary:ExecuteConsoleCommand(engine, cmd, nil)` 在以上四款游戏都可用，`SpecificPlayer = nil` 不是问题。

* **全量导出游戏 CVar 走不通**：`DumpCVars -csv`、`KismetSystemLibrary:ConsoleCommand("DumpCVars -showhelp")`、`DumpConsoleVariables` 三条路在 Shipping 构建里都没有输出 / 不生成文件。不要再在 "导出" 上花时间。

* UE4SS 的 Lua `print` 不自动补换行，日志里相邻输出会粘连；所有输出必须显式 `\n`。

* `__DIR__` 为空、`GetProjectLogDirectory` 无值；模组自身目录只能靠 `debug.getinfo(1,"S").source` 推。

已核实**不存在**于引擎的 CVar（曾误加，已删）：`r.LandscapeLODBias`、`r.MinScreenRadiusForLightShadows`、`r.Lumen.Scene.Radiosity`、`r.Lumen.TraceVoxels`、`r.UpsampleQuality`、`r.EarlyZPassMovable` 等。新增任何 CVar 前必须对照引擎源码或四款游戏回读结果确认存在。

## 5. 后续方向（按 "价值 / 成本" 排序）

### 方向 A —— 建立 "支持矩阵" 作为数据底座 —— **不采纳**（用户 2026-12-02 决定：设计是通用，不想变成只针对四款游戏的特调；以后有需要再考虑）

现在判断 "某条 CVar 在某游戏是否有效" 只靠日志里一行 `Readback`。建议：



1. 把四款游戏 `READBACK = true` 跑出的日志汇总成一张矩阵：行 = CVar，列 = 游戏，格 = 生效 /absent/overridden。

2. 用矩阵反过来筛注册表：长期 absent 的条目打 `ue5Only`/`ue4Only` 心里有数（**不**做引擎判断逻辑，只是知道），长期 overridden 且画面无变化的降级为注释可选条目。

3. 这张矩阵也是 N 网文案里 "为什么某些条目在某些游戏无效" 的依据。

### 方向 B —— 用 "写特征值→回读→还原" 做存在性探测 —— **不采纳**（用户 2026-12-02 决定：局限性大、增加脚本复杂性与维护成本；以后有需要再考虑）

既然导出走不通，探测是唯一剩下的 "验证游戏支持哪些 CVar" 的手段，但边界必须说清楚：



* 只能验证**注册表里已列出**的名字，发现不了游戏私有的新 CVar。

* 对有副作用的 CVar（流送池大小、池重置、`r.Streaming.*` 一类会触发重建的）必须排除，所以需要一个 `probe = false` 字段。

* 建议只在 `DEBUG_LOG = true` 时执行，输出一行 "本构建支持的条目 N / M"，不改变下发逻辑。

* 如果 UE4SS Lua API 有 `FindConsoleVariable` 之类的只读查询（需核实当前版本 API），优先用它，完全无副作用。

### 方向 C —— 可观测性补齐（中价值，低成本）



* 回读摘要**按分组统计** absent /overridden，让用户一眼看出 "是 UE5 组整体不适用" 还是 "单条写错"。

* 日志里列出 "当前档位不生效的条目"（只有 `level3` 的条目在 LEVEL 1/2 会静默缺席，用户容易误以为没生效）。

* `DRY_RUN` 时额外打印调度表：`init @800ms → followup1 @+2500ms → followup2 @+6000ms`，解释 "为什么画面 2 秒后才稳定"。

* 启动时打一行 UE4SS 能力探测（`GetConsoleVariable*` 是否可用、`ExecuteInGameThreadWithDelay` 是否存在），用于判定 3.x/ 4.x。

### 方向 D —— 漂移纠偏粒度（中价值，中成本；用户对 "硬覆盖不压制" 已满意，优先级可降）

当前看门狗发现 1 条漂移就整批重放，3 次后整体自关。更细的做法：先只重放漂移条目；仍漂移再整批；放弃名单按**条目**而不是整个看门狗。收益是 "`r.ViewDistanceScale` 被游戏锁死时，其他条目仍受保护 "。只在方向 A 的矩阵显示" 部分漂移 " 场景确实常见时再做。

### 方向 E —— 继续扩充 CVar 表（用户一直关注，但要克制）

原则：通用、无害、不反向优化。候选方向（**均需先核实存在性与取值**）：



* UE4 侧补充：`r.Streaming.PoolSize`（UE4 专用，取值依赖显存，建议放注释可选）、`r.Streaming.DropMips`、`r.Streaming.MipBias`、`r.SkinCache.*`、`r.Tonemapper.*`、`r.TAA.*` 系列。

* UE5 侧补充：`r.Lumen.*` 子项、`r.Nanite.*`、`r.VirtualTextures`、`r.Shadow.Virtual.*`、`r.Water.*`、`r.VolumetricCloud.*`。

* 每条新条目要在四款游戏回读一次，再决定放哪一档、是否 `followup`。

* 明确**不要加**：`t.MaxFPS` / `r.VSync`（改变用户意图，只留注释可选）；任何 "帧率提升但明显降质" 的参数只放 LEVEL 3。

### 方向 F —— 发布工程（低价值但必要）



* 版本号与变更日志（当前 v2.0 为拟定，用户已把变更日志从脚本头删掉，改放 N 网页面）。

* N 网文案需注明：`READBACK = false` 时**看门狗不会启动**；`DEBUG_LOG` 仅排查时打开。

* 需要重启才生效的 CVar（`r.CreateShadersOnLoad` 等）在文案里说明，而不是拆清单。

### 方向 G —— 本地测试能力（一次性投入，长期收益）

本机没有 Lua 解释器，每次只能靠结构平衡检查 + 进游戏验证。建议：



* `winget` 安装 Lua 5.4，交付前跑 `luac -p main.lua` 做语法校验。

* 写一个最小 mock（`print` / `ExecuteWithDelay` 同步执行 / `kismet` 假对象）在 PC 上跑 `DRY_RUN = true`，覆盖 `resolveEntry` 的 6 种分支与注册表自检。

## 6. 已知局限（刻意不改，接手者勿当 bug 修）



* **看门狗在非游戏线程读 CVar**：`countDrift` 跑在 `ExecuteWithDelay` 回调里。Shipping 构建 `check(IsInGameThread)` 被编译掉，实测安全；非 Shipping 构建理论上会触发断言。改成游戏线程读取会让 `ExecuteInGameThread` 出现嵌套，权衡后未改。

* `READBACK = false`**&#x20;时看门狗不启动**：看门狗依赖回读确认集，这是合理默认。

* **LEVEL 1/2 下 L3-only 条目不下发**：`resolveValue` 只向下回退，是有意设计。

* **启动期 CVar 效果有限**：脚本在关卡加载后才下发，对 "只在启动读取" 的参数只能影响后续加载的资源。

## 7. 接手者的操作提示



* 文件为 UTF-8（无 BOM）。用编辑工具改动含 ASCII 双引号的代码行时可能失败，稳妥做法是按行号拼接，拼接前校验锚点行，并在 系统临时目录 留 `main.lua.pre-*.bak`。

* 改动前后用 "块平衡" 粗检：剥离字符串与注释后 `function + then(非 elseif) + do + repeat` 应等于 `end + until`，括号 / 花括号 / 方括号闭合。

* 用户的实测流程：把 项目目录 整个拷到各游戏 `ue4ss\Mods\UEOpt\`，启动游戏进图，退出后把各游戏的 `UE4SS.log` 放回项目目录。日志很大，先搜 `[UEOpt]`。

* 四款游戏的 UE4SS 目录为各自游戏安装目录下的 `ue4ss\`（具体路径因安装位置而异）。

* `CVAR_DUMP` 导出功能曾存在于某个版本，当前工作副本**不含**该功能（用户已回退），不要默认它还在。

## 8. 建议的下一步（如果只能做三件事）



1. **方向 C**：回读按分组统计 + 列出当前档位不生效条目，让 "有没有用" 一眼可判；DRY\_RUN 打印调度表。

2. **方向 E + 启动期分组**：新增 startupOnly 分组（默认跳过，`APPLY_STARTUP_CVARS = true` 开启），把 `r.CreateShadersOnLoad` 等移进去；再从经核实的候选里扩表。

3. **分档复核**：逐条对照 BaseScalability，重点审 `verify` 标记的 4 条取值。

## 9. 进展记录

**2026-12-02（P0 稳定性，已完成，本地测试台全部通过，待进游戏实跑）**



* 看门狗改为分级纠偏：回读移到游戏线程 → 只重放漂移条目（`Drift#targeted`）→ 仍漂移整批（`Drift#full`，**P3b 已移除**）→ 超过 `MAX_DRIFT_REAPPLY` 次的条目单独放弃，其余继续监控；不再整体关闭看门狗。新增 `WATCHDOG_COOLDOWN_MS = 3000`，任何批次执行后冷却期内不检查，消除与防抖批次的互相触发。

* `NotifyOnNewObject(Level)` 忽略 `TrashedPackage` 临时包里的 Level（GC 产物，影之刃零跑图时每秒多次重置防抖）。

* busy 重试预算 25 → 50 次（10 秒），覆盖加载界面阻塞 7\~10 秒的情况。

* `runBatchOnce / runWithRetry` 新增 `planOverride` 参数，供定向重放传入显式计划。

* 本机已装 Lua 5.4.6：交付前跑 `luac -p Scripts/main.lua`；`dev\mock_harness.lua` 用假 UE4SS 环境在虚拟时钟上驱动调度逻辑（`lua dev\mock_harness.lua Scripts\main.lua readback|plain`），覆盖自检、TrashedPackage 过滤、关卡 / 流送防抖、followup、定向重放、升级整批、按条目放弃、冷却、busy 重试。**打 N 网包时排除&#x20;**`dev\`**。**

* 四款游戏 2026-12-01 日志结论：零 Lua 报错、每批 80/80；启动期 `Give up … followup` 为游戏线程被加载阻塞所致（无害）；`Dispatched 0/80` 为世代号作废（正确）。

* 三份 N 网 Engine.ini 评估：684 条中约 40% 启动期专有、约 30% 疑似引擎不存在的安慰剂、约 15% 默认值复述、约 10% 观感偏好；可迁移到运行时脚本的候选只有 6\~10 条（`foliage.MaxOcclusionQueriesPerComponent`、`grass.MaxCreatePerFrame`、`fx.ScalabilityMaxUpdatesPerFrame`、`r.Streaming.MaxTempMemoryAllowed`、`wp.Runtime.MaxLoadingStreamingCells` 等），每条须先回读验证。

**2026-12-02（P1 可观测性 + P2 启动期分组，已完成，本地全部通过，待进游戏实跑）**



* 回读摘要新增按分组统计行（只列有 absent /overridden 的组），计划项带 `section` 字段；`DRY_RUN` 清单带分组标题并打印调度表（init / 流送延迟、最长等待、followup 时刻、看门狗开关）。

* 启动摘要：`READBACK=false` 时标注 `[watchdog off]`；`DEBUG_LOG` 下列出 "当前档位不生效条目""REMOVE 关闭跳过条目 ""启动期跳过条目" 与 UE4SS API 代际。

* 新增配置 `APPLY_STARTUP_CVARS = false` 与条目字段 `startupOnly`；新增第 11 组 "启动期与加载期"：`r.CreateShadersOnLoad`（startupOnly，默认不下发，默认命令数 80 → 79）、可选 `r.GTSyncType` / `r.GenerateMeshDistanceFields` / `r.SkinCache.CompileShaders`（后两条 `verify`）。

* 新增可选条目（均注释）：`r.SecondaryScreenPercentage.GameViewport`、`r.Bloom.ScreenPercentage`、`r.Streaming.MaxTempMemoryAllowed`、`grass.MaxCreatePerFrame` / `grass.MaxAsyncTasks`。

* 引擎源码核实（5.3）：`grass.MaxCreatePerFrame` 默认 1、`grass.MaxAsyncTasks` 默认 4、`r.Streaming.MaxTempMemoryAllowed` 默认 50——N 网 ini 里的 12/6/120 是**调高**（抗卡顿，每帧更重），不是降负载；`r.Streaming.DropMips` 存在（ECVF\_Cheat）但会增加流送工作，未加；`fx.ScalabilityMaxUpdatesPerFrame` 未在 NiagaraComponent.cpp 找到，未加。

* 测试台已更新：不再硬编码命令数，新增启动期跳过用例。

**2026-12-02（P2-3 分档复核，已完成，luac 通过 + 测试台两模式 ALL PASSED，待实跑）**



* 逐条对照 5.3 `BaseScalability.ini`（ShadowQuality / GlobalIlluminationQuality 各档）。绝大部分取值与引擎档位单调一致，无需改动。修正 4 处：


  * `r.Shadow.Virtual.ResolutionLodBiasDirectional`：L2 0.5 → **0**、L3 1 → **0.5**。引擎 中 / 低档 都是 0（史诗 -1.5、高 -0.5），原取值比引擎低档还低一级且注释写错。

  * `FX.MaxNiagaraGPUParticlesSpawnPerFrame`：L2 50000 → **200000**，新增 L3 **50000**（原值在 L2 偏激进，40 倍于默认，爆发特效有被削风险；保留 `verify`）。

  * `foliage.MinimumScreenSize`：L2 0.0005 → **0.0001**、L3 0.001 → **0.0005**（原 L2 已是默认 100 倍，灌木易成片消失；保留 `verify`）。

  * `foliage.MinLOD`：L3 2 → **1**（2 会让近处植被直接低模，像 bug）。

* 其余 `verify` 条目（`r.LandscapeLODDistributionScale` 0.85/0.7/0.5、`r.MinScreenRadiusForCSMDepth` 0.03、`ResolutionLodBiasLocal` 1/2）对照后取值合理，保留。

* 分档原则保持：L1 只降数量、L2 看得出、L3 关整类；例外为 L1 直接关闭的动态模糊 / 色差 / 镜头光晕（通用偏好，收益小但无观感争议）。

**2026-12-02（READBACK=true 首次四款实跑结论 → P3 触发收敛 + 看门狗修正，已完成，测试台两模式 ALL PASSED，待实跑）**

实跑事实（00:58\~01:20，四款均零 Lua 错误、自检通过、批次 79/79）：



* 回读在四款游戏的 UE4SS 构建上都可用（`KismetSystemLibrary:GetConsoleVariable*` 已暴露）。生效情况：Wukong 首轮 applied 68/79；明末 60/79；星刃 55/79（UE5 组 15 条 absent：该游戏未启用 Nanite/Lumen/VSM）；PBZ 仅 7/79，46 条被游戏硬覆盖（值回到 0.95/0.9/0.75 等游戏自有设定或默认值），属 "游戏硬覆盖、不持续压制" 的预期情形。

* 明末：首轮全部生效后～38 秒（进入主地图、游戏线程阻塞 10 秒致一次批次放弃）游戏重设了 28 条可伸缩性分组相关 CVar，看门狗定向重放 28/28 一次性修正 —— 分级纠偏路径真实走通。

* **触发频率问题**：Wukong 世界由几百个流送瓦片子关卡组成，4 分钟 177 次 `Level created` → 44 次整批重发（每次 79 写 + 79 读 + 2 次补刷），而看门狗全程零漂移；星刃 18 次（每次还打 15 行 absent）、明末 28 次、PBZ 22 次（其中 46 条每次重发后立即被游戏改回，等于在 "持续压制"）。单次开销很小（<1 ms，同值写入不触发引擎回调），但属纯浪费且刷日志。

* **真 bug（PBZ）**：游戏线程被加载阻塞 23 秒，看门狗定时器照常每 3 秒排一个回读，解阻塞后 8 个回读在同一毫秒连续执行 → 7 次 `handleDrift` → 每条目漂移计数瞬间 1→7 → 直接 giving up，而真正的定向重放因防抖世代号作废 `Dispatched 0/3` 根本没执行（三条被冤枉放弃）。

* 回读分类两处不准：`unverified(target 0)` 第二轮起虚高（首轮已确认的目标 0 条目，因 before 快照已是 0 被再次计入 unverified）；"absent" 把 "游戏改回 0"（如 `r.ParticleLODBias`、`r.MinScreenRadiusForLights` 默认值即 0）误判为 CVar 不存在。

修改（P3）：



1. **首轮后关卡 / 流送触发只做漂移检查**（条件：`firstPassDone` 且 `WATCHDOG and READBACK` 且回读可用）：不整批重发，只在游戏线程回读已确认条目，有漂移才定向重放；`ApplySettings` 与启动兜底仍整批下发；`READBACK=false` 行为不变（每次触发整批）。Wukong 场景 44 次整批 → 0 次写入。

2. **看门狗检查防堆叠**：`driftCheckInFlight` 保证同一时刻只排一个游戏线程检查；回调体 pcall，任何路径都复位标志。定时 tick 与触发共用 `driftCheck(cause)`。

3. **重放不再受防抖世代作废**：`Drift#targeted/full` 以 `seq=nil` 下发（晚于新批次执行只是再写一遍相同值，无害），避免 "计数加了、重放却被丢弃"。

4. **过时结果丢弃**：收集到处理之间若有新批次下发（`lastApplyAt > collectedAt`），丢弃本轮漂移结果。

5. **分类修正**：整批下发前快照全部条目（原只快照目标 0 的）；此前确认过的条目读到 0 判 `overridden`（明细附 before 值）而非 `absent`；首轮已确认的目标 0 条目后续计入 `applied`；目标 0 且前后都 0 的条目加入 `watchedZero` 由看门狗监控（不存在的 CVar 永远读 0 不会误报漂移）。

6. DRY\_RUN 调度表追加 `later triggers: drift check only | full re-dispatch`。

7. 测试台重写第 4\~9 节：两种模式显式设定 `READBACK`；新增 "首轮后关卡触发不重发、漂移被触发捕获"" 阻塞时只排一个检查 ""解阻塞后恢复"" 改回 0 判 overridden""unverified 不增长"" 干净状态无看门狗活动 "。

未改（有意）：`READBACK` 当前为 true（主人测试态）；发布默认值待定 —— 开启 `READBACK=true` 后触发路径更省且有看门狗，但依赖回读正确性；关闭则走 "每次触发整批重发" 的暴力路径。`MAX_RETRY=50`（10 秒）对 PBZ 启动 13\~15 秒阻塞仍会放弃一次 followup，无害。

**待做**：用本版本四款再实跑（READBACK=true），验证：Wukong / 星刃 / 明末不再出现 `Level#init` 整批重发；PBZ 看门狗不再同毫秒连发、giving up 只出现一次；`Readback` 的 absent/overridden 分类变化。

**2026-12-02（P3 实跑验证通过 → P3b 去掉整批升级，已完成，测试台两模式 ALL PASSED，待实跑）**



* 四款重跑（01:33\~01:50，零 Lua 错误）：整批重发 Wukong 44 → 1（仅启动）、明末 28 → 1、星刃 18 → 1、PBZ 22 → 1；Wukong 35 次 `Drift check (Level): none drifted`，全程无写入。明末看门狗仍一次修正 28 条 + 1 条。

* PBZ 看门狗时序恢复正常：定向 → 6 秒后再漂移 → … → `giving up` 仅一次；游戏线程阻塞 12 秒期间 5 个 tick 全部 `previous check still queued, skipping`，解阻塞后只有一次重放（P0 的同毫秒连发已消失）。

* 首轮分类：PBZ 仍 applied 7 /overridden 54 /absent 10（46 条为游戏硬覆盖，首轮 before 快照为 0 的条目与 "改回 0" 无法区分，保持 absent 标签）；其余三款与上轮一致。

* **去掉升级整批（**`Drift#full`**）**：实跑显示每次整批 79 条里 46 条立即被游戏改回，等于 "持续压制"，而漂移收集已覆盖全部已确认条目、整批对纠偏无贡献。现在：定向重放 → 窗口期内再漂移则继续定向重试并标注 `; retry name(n/3)` → 超过 `MAX_DRIFT_REAPPLY` 单独放弃。注：`DRIFT_WINDOW_MS=15s`，若游戏每 >15 秒才重置一次某条目（PBZ 的 `r.Shadow.Virtual.ResolutionLodBiasLocal` 约每 24 秒），计数会归零、永不放弃，每次只重放 1 条 —— 这是期望行为（低成本维持目标值）。

* 测试台同步：用例 6 改为断言 " 无 `Drift#full`、出现 `retry ...(2/3)`、giving up 一次 "，并在用例前让漂移窗口过期。

**待做**：四款再实跑一轮确认无 `Drift#full`、重试标注正确；决定发布默认 `READBACK`。

**已否决**：方向 A 支持矩阵、方向 B 特征值探测（理由见第 5 节）。
**2026-12-02（P4 CVar 扩充 + 发布态，已完成：luac 通过、测试台两模式 ALL PASSED、DRY_RUN 冒烟正常，待四款实跑）**

* 用户拍板：READBACK 默认 true（已是）；`DEBUG_LOG` 恢复 false（发布态）；扩充原则 "通用、无害、不反向优化"，**只收录引擎 BaseScalability.ini 中有明确档位先例的条目**（来源：5.3 `Engine/Config/BaseScalability.ini`）。默认 LEVEL 3 下发 79 → 119 条（followup 25 → 28）。
* 新增 / 转正条目（档位值 = 引擎 中 / 低档）：
  * 阴影组：`r.AmbientOcclusionLevels`（转正 L3 0）、`r.AmbientOcclusionMaxQuality`（L2 60 / L3 0）、`r.AmbientOcclusionMipLevelFactor`（L2 .6 / L3 1.0）、`r.Shadow.MaxResolution`（转正 L2 1024 / L3 512）、`r.Shadow.MaxCSMResolution`（L2 1024）、`r.Shadow.PreShadowResolutionFactor`（L2 .5）、`r.Shadow.CSM.TransitionScale`（L3 .25）。
  * 光照组：`r.SSS.Quality` / `r.SSS.SampleSet`（L2 0）、`r.SSS.Scale`（L2 .75）、`r.DetailMode`（L2 1 / L3 0）、`r.SSR.HalfResSceneColor`（L2 1）。
  * 后处理组：`r.Tonemapper.Quality` 加 L3 0、`r.Upscale.Quality`（L2 2 / L3 1；真名，`r.UpsampleQuality` 不存在）、`r.TemporalAA.Quality`（L2 1）。
  * 雾 / 天空组：`r.SkyAtmosphere.FastSkyLUT`（L2 1）、`r.SkyAtmosphere.SampleCountMax`（L2 32 / L3 16）、`r.SkyAtmosphere.FastSkyLUT.SampleCountMax`（L2 32 / L3 16）、`r.SkyAtmosphere.AerialPerspectiveLUT.SampleCountMaxPerSlice`（L2 1）、`r.SkyAtmosphere.AerialPerspectiveLUT.DepthResolution`（L3 8）。
  * UE5 组：新增 TSR 小节（`r.TSR.History.ScreenPercentage` L2 100、`r.TSR.History.UpdateQuality` L2 2 / L3 1、`r.TSR.ShadingRejection.Flickering` L2 1 / L3 0、`r.TSR.ShadingRejection.TileOverscan` L3 2、`r.TSR.RejectionAntiAliasingQuality` L2 1 / L3 0、`r.TSR.Velocity.Extrapolation` L2 0 带 verify）；VSM 新增 `ResolutionLodBiasDirectionalMoving`（L2 0）/ `ResolutionLodBiasLocalMoving`（L2 2）、`MaxPhysicalPages`（转正 L2 1024 / L3 512）；Lumen GI 子项 7 条（IrradianceFormat / TwoSidedFoliageBackfaceDiffuse / ScreenTraces.HZBTraversal.FullResDepth / Radiosity.ProbeSpacing / Radiosity.HemisphereProbeResolution / TranslucencyVolume.GridPixelSize / TranslucencyVolume.TraceFromVolume，均 L2 取引擎高档）；Lumen 反射子项 3 条（MaxRoughnessToTraceForFoliage .2 / ScreenSpaceReconstruction.TonemapStrength 1 / TranslucencyReflections.FrontLayer.Allow 0，均 L2）；毛发 `r.HairStrands.Visibility.MSAA.SamplePerPixel`（L2 1）、`r.AnisotropicMaterials`（L2 0）。
* 刻意未收录（理由）：`r.Streaming.PoolSize`（显存相关，保留可选注释）、`r.Streaming.DropMips` / `Boost` / `AmortizeCPUToGPUCopy` / `MaxNumTexturesToStreamPerFrame`（低档取值是画质 / 卡顿权衡而非纯收益）、`r.RenderTargetPoolMin` / `r.SceneColorFormat`（引擎低档反而改格式）、`r.MaterialQualityLevel`（运行时改会重编译着色器卡顿）、`r.VirtualTextures`（需重启）、`r.SkinCache.*` / `r.Tonemapper.*`（除 Quality）/ `r.TAA.*`（观感向或需重载）、`r.Water.*`（用途窄）、`r.FastBlurThreshold` / `r.Filter.SizeScale` / `r.AmbientOcclusionRadiusScale`（纯观感）、`r.MotionBlur.HalfResGather`（本表已关动态模糊）；`r.OIT.SortedPixels`、`r.VolumetricCloud.*` **存在性未核实**（源码链接失败），按 "不核实不加" 跳过。
* 测试台同步：显式 gsub `DEBUG_LOG = true`（断言依赖调试日志行，不再受发布态影响）；期望条数改为从启动摘要动态解析（`TOTAL` / `FU`），以后扩充无需改测试台。注意 PowerShell 中逗号优先级高于 `+`，拼接替换串要加括号或用 List.InsertRange。
* **待实跑关注点**：① 新条目的 applied / absent / overridden 分布（尤其 TSR、SkyAtmosphere、HairStrands 在 UE4 游戏应为 absent）；② `r.DetailMode`、`r.Shadow.MaxResolution` 512 是否有明显观感回退；③ 条数增加后首轮批次耗时与 followup 表现；④ P3b 的 `retry ...(n/3)` 标注与无 `Drift#full`。

**2026-12-02（P5 数值合理性复核：去"低档以下"、去功能叠加，已完成：luac 通过、测试台两模式 ALL PASSED，待实跑）**

* 主人反馈"CVar 数值可能有点激进和不合理"。全表复核后确认根因有三：① 头注释把档位 3 定义为"引擎低档**及以下**"，给所有超调值提供了授权；② 同一功能叠加多项削减（植被 4 项、阴影 6 项、VSM 6 项）；③ 个别条目运行时会产生"像 bug"的画面。调整原则：**档位 3 = 引擎低档取值，不再"及以下"**；同一功能不叠加超出引擎低档的削减；"像 bug"的降为可选项；收益接近零但观感代价大的回收。
* 拉回到引擎低档（原值 → 新值）：`r.Shadow.DistanceScale` L3 .5→.6；VSM `SMRT.RayCountLocal/Directional` L3 2→4；`ResolutionLodBiasLocal` L3 2→1；`ResolutionLodBiasDirectional` 去掉 L3 .5（角色 / 太阳阴影清晰度不动）；`Lumen.ScreenProbeGather.DownsampleFactor` 去掉 L3 64（原比引擎高档还低 2 倍）；`r.SSR.Quality` L2 1→2（引擎中档即 2）。
* 引擎不分档条目收敛（原 → 新）：`r.StaticMeshLODDistanceScale` 1.25/1.5/2 → 1.2/1.35/1.5；`foliage.LODDistanceScale` .75/.5/.35 → .8/.65/.5；`foliage.MinimumScreenSize` L3 .0005→.0002；`grass.CullDistanceScale` .85/.7/.5 → .9/.8/.65；`r.LandscapeLODDistributionScale` .85/.7/.5 → .9/.8/.7；`r.MinScreenRadiusForLights` .05/.08 → .04/.05；VSM `Clipmap.FirstLevel` 7/9 → 7/8、`LastLevel` 18/16 → 20/18（均加 verify）；Nanite `MaxPixelsPerEdge` 1.5/2/4 → 1.5/2/3、`ViewMeshLODBias.Offset` 各档统一 1（不再与前者叠加）；`r.Streaming.MipBias` L3 2→1.5（浮点合法，纹理模糊是最显眼的"低画质"信号）。
* 档位归位：`r.SeparateTranslucency` L2→L3（原在 L2 关闭独立半透明但景深仍开，半透明会被景深错误模糊；L3 景深已关）；`r.RefractionQuality` L2→L3（引擎低档才为 0）；`r.SceneColorFringeQuality` / `r.LensFlareQuality` L1→L2（档位 1 承诺"只降数量不关功能"，运动模糊关闭保留为唯一例外）。
* 转为可选项：`r.Fog`（关闭收益极小，且与视距 0.4 叠加会暴露流送弹出；**REMOVE.atmosphere 现仅管体积雾 / 体积云**，头注释与组注释已同步）；`r.TranslucentLightingVolume`（玻璃 / 水体受光出错）；`r.Lumen.ScreenProbeGather.ScreenTraces`（室内漏光）；`foliage.MinLOD`（近处植被直接低模）。删除冗余：`r.TSR.History.ScreenPercentage`（非史诗档为空操作）、`r.Lumen.Reflections.MaxRoughnessToTrace`（L3 已关 Allow）。
* 泛光：`r.BloomQuality` L3 0→4（引擎各档不低于 4，整体关闭违反"功能移除需单独开关"原则；想关泛光用可选 `r.Bloom.ScreenPercentage`）。
* 刻意偏离引擎低档一处：`r.MaxAnisotropy` L3 0→2（引擎低档为 0，但各向异性过滤在现代 GPU 上开销极小、降到 0 地面斜视模糊极明显，属于负优化，故不跟引擎低档）。
* 测试台：用例"定向重放后值被恢复"的期望值同步 0.5→0.6。默认 LEVEL 3 下发 119 → 114 条。
* **待实跑关注点**：① `r.Streaming.MipBias 1.5` 浮点是否被各游戏接受（回读 applied 应为 1.5）；② VSM Clipmap 20/18 远处阴影是否出现明显消失（verify 项）；③ 整体观感对比 P4：植被、草、阴影距离应明显更自然。

**2026-12-02（P5c 修正 P5 遗漏 + P5 四款实跑分析，已完成）**

* **P5 遗漏**：`r.Lumen.ScreenProbeGather.ScreenTraces` 只在组末加了可选注释，正式条目（原 1108-1112 行）未删，P5 实跑时仍在下发 0。已删除正式条目，默认 LEVEL 3 下发 114 → 113 条（luac 通过、测试台两模式 ALL PASSED）。
* **P5 实跑（13:43~14:07，四款零 Lua 错误、自检通过、均加载 114 条版）**：
  * 黑神话（会话仅约 50 秒，日志 13:42:54~13:43:47）：首轮 applied 92 / absent 3 / unverified 19，**零漂移**，看门狗未触发。absent：`VSM.ResolutionLodBiasLocalMoving`、`Lumen.Reflections.MaxRoughnessToTraceForFoliage`、`...ScreenSpaceReconstruction.TonemapStrength`（该构建未注册）。`r.Streaming.MipBias 1.5` 浮点被接受。
  * 明末（1 分 40 秒）：applied 82 / absent 3；看门狗两次定向重放：首轮后游戏重设 37 条可伸缩性 CVar → 定向重放 37 条全部 applied；之后 `VSM.Clipmap.LastLevel` 再漂移 1 次 → 重放 1 条。无整批重发。
  * 星刃（UE4，4 分 20 秒）：applied 72 / absent 25（UE5 组全部 absent，符合预期；另 `r.TemporalAA.Quality` 该 UE4 构建无此 CVar）；看门狗定向重放 1 条（`r.DetailMode`）后稳定。
  * 影之刃零（4 分 37 秒）：游戏硬覆盖模式不变——首轮 applied 17 / overridden 73；看门狗对 9 条已确认条目（VSM SMRT / ResolutionLodBias 系列）定向重放 6 次均被改回 → 按设计放弃这 9 条，其余不再动作。与 P3 实跑结论一致，无刷屏。
* **结论**：① 四款零错误、无整批重发、看门狗触发次数 Wukong 0 / 明末 2 / 星刃 1 / PBZ 6（PBZ 为放弃前的有限重试）；② 新条目分布符合引擎版本预期（UE5 组在 UE4 游戏全部 absent，属正常）；③ `MipBias 1.5`、`Clipmap 20/18` 在支持的构建上均 applied；④ 批次耗时在 DEBUG_LOG=false 下无数据，若需测量临时开 DEBUG_LOG 看 `Dispatched` 行时间戳。
* **观感回退项待主人主观确认**：`r.DetailMode=0`（小装饰物消失）、`r.Shadow.MaxResolution=512`、`r.Streaming.MipBias=1.5`（纹理略糊）、`r.ViewDistanceScale=0.4`（远景裁切）。前两项若觉得明显，删掉对应 level3 行即可。

**2026-12-02（P6 r.Fog 回归 atmosphere + 全文注释精简，已完成）**

* 主人决定 `r.Fog` 回到 `REMOVE.atmosphere`（发布文案已向用户说明"设为 false 可关闭雾"）。默认 LEVEL 3 下发 113 → 114 条。注意：P5 把它改为可选的理由（与视距 0.4 叠加会暴露流送弹出）仍然成立，这是主人的产品取舍，接手者勿再改回。
* 全文注释精简：去掉实跑轶事、"官方说明 / 刻意 / 负优化"之类的解释性长句；结构注释一律一行中文 + 一行英文（用 " / " 分隔）；条目 desc 统一为"作用；引擎档位取值；本表取值（默认值）"。代码零改动（剥离注释与 desc 后与 P5c 逐行对比，仅差 r.Fog 新增与 ScreenTraces 删除）。
* 顺手修正：`buildPlan` 上方重复的注释块合并；看门狗头注释中残留的"整批重放"描述已与 P3b 行为一致。
* 写文件时的注意：Write 工具输出 LF，写完需统一转 CRLF（本轮已做）。

**2026-12-02（P7 主开关类条目规则，已完成）**

* 现象与结论：主人实测"走一段路卡一下"，排除看门狗重放（四份日志重放均为个位数次）与视距 / 阴影 / 流送条目（仍开启、无卡顿）。元凶是**按物体生效的 Quality 主开关**（`r.SSS.Quality`、`r.SSR.Quality`、`r.BloomQuality`、`r.ParticleLightQuality`、`fx.Niagara.QualityLevel`、`r.SSS.Burley.Quality`）：运行中修改后每种新出现的材质 / 粒子系统都要创建新的着色器或管线，表现为周期性卡顿；且 0 = 整体关闭，细化条目随之失效（悟空雪痕消失即此类）。以上 6 条已由主人注释为可选。
* `sg.*` 组命令会整组重置 CVar、触发全局可伸缩性变更广播并覆盖本表细调值，主人实测 `sg.ViewDistanceQuality` 也会卡顿；组注释已标注与本表互斥。
* 新规则（接手者遵守）：① 名字以 Quality 结尾或按物体换着色器变体的开关，不在运行中修改，关闭整类功能只走 REMOVE；② 优先使用分辨率 / 采样数 / 数量类子参数；③ 全屏后处理类 Quality（Tonemapper / Upscale / TAA / DoF / MotionBlur 等）只影响单帧，可保留。
* 本轮数值：`r.AmbientOcclusionMaxQuality` L3 0→60（主人保留 AO，0 等于整体关闭，与注释掉 `r.AmbientOcclusionLevels` 的意图矛盾）；`r.DetailMode` L3 0→1（0 会整组剔除中 / 高细节组件）；`r.SubsurfaceScattering` 转可选（与 `r.SSS.Quality` 同类）。默认 LEVEL 3 下发 106 条。
* 测试台：用例"启动期条目被跳过并列入清单"依赖 `APPLY_STARTUP_CVARS=false`，若改为 true 该用例会失败（启动期条目运行中下发无效，不建议开启）。

**2026-12-10（P8 外部审查方案评估 + 4 处修复，已完成：luac 通过、测试台两模式 ALL PASSED）**

* 外部审查方案（`UEOpt 审查优化方案.md`）逐条回源码核实：基线数字（L1 22 条 / L2 86 条 / L3 100 条、L3 中 38 条回退 L2、5 条回退 L1、24 条补刷、实际下发 7 处 verify）与脚本自己的 `buildPlan` 实算一致（新增 `dev\level_audit.lua` 可随时复算）。定级普遍偏高，采纳 4 处，其余不采纳（理由见下）。
* 修复 1 `nearlyEqual`：原容差 `1e-3 × max(1, |目标|)` 在目标 0.0001 / 0.0002 时恒为 0.001，整型读到 0 即被判"已生效"，受影响的活跃条目为 `foliage.MinimumScreenSize`（回读恒显示生效，被改回也发现不了）。改为 `1e-6 + 1e-4 × |目标|`，nil 显式返回 false；`isZero` 改为 `floatValue or intValue`。
* 修复 2 回读单条失败：`readCVar` 仅在 `GetConsoleVariable*` 接口不存在时置 `readbackSupported = false`，单条 pcall 失败只返回 nil；`verifyPlan`、`collectDrift`、首轮快照循环三处均改为单条失败只跳过该条。`verifyPlan` 新返回 `unread`，日志追加 `N entries could not be read back.`；全部条目读取失败时才按接口不可用处理。
* 修复 3 看门狗加固：`driftCheck` 的 `ExecuteInGameThread` 排队包 pcall，失败复位 `driftCheckInFlight`；`scheduleWatchdogTick` 先约下一轮再检查，检查抛错记日志且不断链。
* 修复 4 补刷不再被新事件作废：补刷改用 `seq = nil` 下发（与看门狗重放同一处理）。此前跑图时新关卡事件每 1~2 秒一次，`debounceSeq` 变化会让已排期的补刷静默取消（影之刃零日志可见首轮后直接是看门狗回读编号）。副作用是被新事件取代的旧补刷仍会执行，即多写一遍同值，无害。
* 修复 5（顺带，N1）`firstPassDone` 与回读条件由 `dispatched == #plan` 改为 `(dispatched + failed) == #plan`：个别命令失败不再让后续触发退回"每个流送网格整批重发"，也不再让整轮回读被跳过。调试日志 `Dispatched` 行末尾追加 `, N failed.`。
* 测试台新增用例 10~13（补刷不被新事件作废、单条回读失败只跳过该条且看门狗仍工作、单条命令失败后仍只做漂移检查、小数值目标的漂移可被发现），并已在修改前备份上反向验证（新用例对旧代码失败）。`plain` 模式的 busy 用例开头增加 `advance(7000)`，让上一用例遗留的补刷先执行完。
* 不采纳项与原因：① "看门狗实际间隔约 6 秒"不成立，`lastApplyAt` 只在实际下发时更新，只读的漂移检查不更新，稳定状态下就是每 3 秒一次；② 换图时清空放弃名单并重估、暂停看门狗 30 秒，与"游戏硬覆盖不持续压制"的既定决定相反；③ 默认档改回 2、按游戏拆分配置表并持久化不支持清单、还原入口、启动期条目移出运行时计划，均与已拍板的设计冲突；④ 给 38 条补 L3 / 76 条补 L1 不做，这些是"引擎不分档"的单一取值条目，向下回退是注释写明的设计；⑤ 跨线程共享表加锁不做，UE4SS 下没有可观测后果。
* 备份改放 `dev\backup\`（`main.lua.pre-p8.bak`、`mock_harness.lua.pre-p8.bak`），系统临时目录会被清理，不再使用。
* 档位说明待修正（文档级）：头注释写"1 对齐引擎高档"，实际 LEVEL 1 只下发 22 条，未覆盖的条目保持游戏原值。

**2026-12-10（P9 两份优化建议交叉评估后的落地项，已完成：luac 通过、测试台两模式 ALL PASSED，未进游戏实跑）**

* 背景：把外部 AI 的《UEOpt 审查优化方案.md》与另一轮建议逐条对照，合并出 8 项代码修改；画质删减项主人决定维持现状，只统一 `r.DetailMode`。默认 LEVEL 3 仍下发 100 条、24 条补刷，档位审计数字不变。
* 批次完成结果：批次在游戏线程跑完后，经 `reportDone` 回到异步线程通知一次 `completed / stale / failed`。排队时引擎对象有效、执行时已失效的批次按未就绪重试（200ms×40），不再留下 `Dispatched 0/N` 就结束。
* 补刷从完成时刻起算：`scheduleFollowups` 只在整批 `completed` 后调用，首轮被加载阻塞或重试时补刷顺延；被新事件取代的整批不排补刷，由新事件负责。调试日志 `Dispatched` 行末尾追加 `Queued Nms ago.`。
* 漂移结果作废：新增 `applyEpoch`（批次开始下发时加一），漂移检查在排队前记下编号，处理时编号已变则丢弃；原先只比较 `lastApplyAt`，同一毫秒内的批次挡不住。
* 重放未下发不消耗预算：`handleDrift` 先计入漂移次数以便标注，定向重放结果不是 `completed` 时把次数退回（日志 `drift count rolled back`）。
* 防抖状态：只有属于当前世代的整批才清除 `pendingSince / pendingReason`；补刷与定向重放（`seq = nil`）不再清掉新事件的等待计时。
* 回读数值：目标为 0 或小数时必须读浮点，整型 0 不再当作生效；有浮点读数时以浮点为准（`valueMatches`）；整数目标要求精确相等，小数目标用相对容差 `1e-6 + 1e-4×|目标|`；只有整型接口时回读按不可用处理。日志含义随之更准确：目标 0 且实际值为 0.3 这类情况现在报 `overridden`。
* `REMOVE.gi = true` 时跳过只服务于 GI 的 3 条子参数：`r.Lumen.ScreenProbeGather.TwoSidedFoliageBackfaceDiffuse`、`r.LumenScene.Radiosity.ProbeSpacing`、`r.LumenScene.Radiosity.HemisphereProbeResolution`（注释可选的 `IrradianceFormat` 同样标注）。其余 Lumen 子参数同时影响反射，保持下发。gi 打开时 LEVEL 3 为 99 条。
* 自检移到"三之二"（工具函数之后、命令构建之前，早于挂钩与看门狗注册），新增检查：未知字段名、没有任何档位值的条目、延迟常量为正数、重试上限不小于 1、补刷延迟严格递增、启用 `sg.*` 时给出提示。自检只报告不中止加载。
* 耗时日志（仅 `DEBUG_LOG = true`）：每批一行 `Timing #N (标签): snapshot Xms / N reads, dispatch Xms / N commands, readback Xms.`；漂移检查在有漂移或非看门狗触发时输出 `Timing drift check (...)`。
* 注释：头注释档位说明改为"1 轻量 / 2 平衡 / 3 激进"，并写明向下回退与 1 档未覆盖条目保持游戏原值；删除"不出 bug"的说法；启动期条目与第 11 组注释改为"运行中下发时点不可靠"。
* `r.DetailMode`：四款游戏里实跑的均为 3 档取 `0`，以此为准，源码取值未改，只修正了 desc 标点。
* 订正旧记录：P7 记录的"`r.DetailMode` L3 0→1"与"`r.AmbientOcclusionMaxQuality` L3 0→60"均未落在源码上，源码一直是 `0` 与 `40`（影之刃零日志 `expected 40` 可印证）。后续以源码和 `dev\level_audit.lua` 实算为准。
* 测试台：重写两条 busy 用例（首轮排队未执行时不排补刷；第二个整批 busy 重试 10 秒后放弃），新增用例 14~17（过时漂移结果被丢弃、重放未下发时退回漂移次数、目标 0 以浮点读数判定、`gi = true` 时跳过 GI 专用子参数与未知字段自检）。新用例已在 `dev\backup\main.lua.pre-p9.bak` 上反向验证。
* 待实测关注点：① `Timing` 行的三段耗时是否都在 1ms 量级；② 日志里是否出现 `Queued` 延迟很大的补刷或 `drift result discarded`；③ 目标为 0 的条目首轮分类是否出现新的 `overridden`。
* 备份：`dev\backup\main.lua.pre-p9.bak`、`mock_harness.lua.pre-p9.bak`、`UEOpt-交接说明.md.pre-p9.bak`。
