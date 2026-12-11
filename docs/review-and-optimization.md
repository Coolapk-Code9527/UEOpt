# UEOpt 审查优化方案（二次审查定稿）

审查对象：`main_1_4xcr.md`（UE / UE4SS Lua 性能预设）
被审查对象：`UEOpt________0_iq30.md`（另一 AI 给出的审查方案，下称“原审查”）
方法：不把原审查的结论当结论，每一条回源码核对，并用解析器按当前配置实算 headline 数字。
适用范围：本方案只写“改什么、按什么标准改、改完怎么验”，不直接改源脚本。源脚本在本地电脑，由执行方按本方案调整。

结论先说：原审查方向正确，结构梳理、核心缺陷判断大体成立，但 headline 数字有两处算错，P0 定级注水，P1 有四处事实或归因错误，另有多个真实缺陷原审查完全没提到。修正后，真 P0 只剩 3 个，另有 2 个新发现的缺陷严重性不低于 P0-2。先跑阶段 0 的两项实测，再按修正后的阶段 1 开工，不要按原审查的阶段 1 一次性修 6 个 P0。

当前配置（本方案的计算基准）：`LEVEL = 3`，`REMOVE = { gi = false, atmosphere = false, distortion = false }`，`READBACK = true`，`WATCHDOG = true`，`APPLY_STARTUP_CVARS = false`，`DRY_RUN = false`。

---

## 一、基线数字复核

| 原审查说法 | 实测结果 | 结论 |
|---|---|---|
| 1,958 行，11 组 | 1,958 行，11 组 | 对 |
| 112 个启用条目 + 56 个注释可选 | 活跃条目 108 个，注释条目 56 个 | 错，112 在源码里不存在 |
| 首轮约 100 条命令实际下发 | 恰好 100 条（108 − 6 个 REMOVE 未启用 − 2 个 startupOnly 跳过） | 对，“约”字可以去掉 |
| 24 条参与收尾补刷 | `followup = true` 的活跃条目 24 条 | 对 |
| 11 处标 `verify = true` | 活跃 `verify` 共 8 处，其中 1 处是 startupOnly，默认配置下不下发；实际下发的 verify 只有 7 处 | 错，多算的 3 处是注释掉的可选项 |
| 4 个无操作条目可删 | 逐条核对 desc 默认值与 L3 解析值，恰好就是那 4 个 | 对 |

8 个活跃 verify 是：`foliage.MinimumScreenSize`、`r.LandscapeLODDistributionScale`、`r.MinScreenRadiusForCSMDepth`、`FX.MaxNiagaraGPUParticlesSpawnPerFrame`、`r.TSR.Velocity.Extrapolation`、`r.Shadow.Virtual.Clipmap.FirstLevel`、`r.Shadow.Virtual.Clipmap.LastLevel`、`r.SkinCache.CompileShaders`（startupOnly，未下发）。

自相矛盾点（原审查没发现）：`r.TSR.Velocity.Extrapolation` 同时出现在“无操作条目”清单（level2 = 0 = 默认值 0）和“必须逐条核对的 verify”清单里。一个值等于默认值的条目，下发与否都没有可观测效果，它的 verify 标记本身就是无效的，应随条目一起删，而不是“核对取值范围”。

档位实算结果（按当前 REMOVE 全关、startupOnly 跳过）：

| 档位 | 实际下发条数 |
|---|---|
| LEVEL 1 | 22 条 |
| LEVEL 2 | 86 条 |
| LEVEL 3 | 100 条 |

LEVEL 3 的 100 条里，只有 57 条是真正的 level3 值，38 条回退到 level2，5 条回退到 level1。也就是说，LEVEL 3 有 43% 的条目用的是借来的值。只有 level2、没有 level3 的活跃条目共 38 个，不只限于 UE5 第 9 组，第 2 至 8 组里也有大批。原审查只点名了 Lumen 几个字段，低估了范围。LEVEL 1 更特殊：大部分条目连 level1 都没写，`resolveValue` 是向下回退（3→2→1），不是向上补，所以 LEVEL 1 不是“引擎 High”，而是“只关运动模糊加几个小开关”的最小预设。档位说明必须按这个实算结果重写，或给缺失档位的条目补值。

---

## 二、原审查 P0 逐条验证

### P0-1 `nearlyEqual` 对小数值失效：成立，且比原审查说的更严重

源码：

```lua
local function nearlyEqual(a, b)
    return math.abs(a - b) <= 1e-3 * math.max(1, math.abs(b))
end
```

目标 `b = 0.0002` 时容差恒为 0.001，0 到 0.0012 都会判“匹配”，原审查的算术是对的。

原审查没说到的一层：这个 bug 在 `readCVar` 里就已经污染了数据，而不只在 `verifyPlan` 里。`readCVar` 用 `nearlyEqual(intValue, target)` 决定“整型已命中，跳过浮点读取”。整型读到的 `0` 对目标 `0.0002` 会判命中，直接返回 `(0, nil)`，于是 `verifyPlan` 连浮点值都没机会看到。`foliage.MinimumScreenSize` 的 verify 是从源头就失真的。

原审查给的修复也有残缺：`1e-6 + 1e-3 * math.abs(b)` 对目标 1024 这类整数，容差仍有约 1.024，会把 1023 误判为 1024。正确修法是按类型分开比，见第四节。

### P0-2 单条回读失败杀死整轮校验与看门狗：成立，但触发概率要加限定

源码三处都对得上：`readCVar` 里任何一次 `pcall` 失败都把 `readbackSupported` 置 false；`verifyPlan` 里 `intValue == nil` 直接 `break`，整轮作废；`collectDrift` 里 `intValue == nil` 直接返回空表。

限定：UE 里对不存在的 CVar，`GetConsoleVariableIntValue` 更可能返回 0 而不是抛错。也就是说“某一个名字拼错就杀死全部校验”这个场景，取决于 UE4SS 的具体实现，不是一定会发生。代码层面的缺陷是真实的（“API 不存在”和“单条失败”确实被混为一谈），但把它写成必然触发的 P0，证据链缺了“UE4SS 对缺失 CVar 到底抛不抛错”这一环，阶段 0 必须先实测一次才能定级。

原审查还漏了同一缺陷的第四个落点：首轮下发前的快照循环。快照里 `intValue == nil` 就把 `before` 置 nil 并 `break`，整份快照直接丢弃。后果是全轮的目标 0 条目失去“下发前非 0 → 下发后 0”的证明，全部滑向 unverified，absent 与 overridden 的区分也随之失效。修 P0-2 时必须把快照循环一起改成“单条失败只丢该条”，否则只修 `verifyPlan` 和 `collectDrift` 是修不全的。

### P0-3 看门狗可能静默死亡：成立，另有一个更严重的同类问题原审查没抓到

原审查说对的部分：`driftCheck` 里的 `ExecuteInGameThread` 确实没有包 `pcall`，一旦它本身同步抛错（排队失败、游戏线程上下文问题），`driftCheckInFlight` 永远为 true，之后每次检查都走“上一检查仍在排队，跳过”分支，看门狗名义在跑、实际已死，且无日志。作者在 `runBatchOnce` 里对同一个调用是包了 `pcall` 并复位 `isBatchInFlight` 的，说明这是同一模式应用不一致，不是作者不知道要防护。

原审查没说准的部分：回调内部其实是受保护的。回调里 `collectDrift` 包在 `pcall` 里，`driftCheckInFlight = false` 写在 `pcall` 之后、无条件执行，所以回调内的 Lua 错误不会导致 stuck。原审查把内外两种失败混在一起说了。

更严重的是原审查只含糊提了一句的 `scheduleWatchdogTick` 断链：

```lua
ExecuteWithDelay(WATCHDOG_INTERVAL_MS, function()
    driftCheck("watchdog")
    scheduleWatchdogTick()
end)
```

如果 `driftCheck` 在这里抛错，第二行 `scheduleWatchdogTick()` 永远执行不到，整个看门狗递归链断掉，不再有下一轮 tick。这比“标志 stuck”更彻底：标志 stuck 至少还每 3 秒进一次检查函数，断链是连检查都不再发生。修复时两处要一起做：`driftCheck` 里的 `ExecuteInGameThread` 包 `pcall` 并失败复位；`scheduleWatchdogTick` 的回调包 `pcall`，并把“约下一轮 tick”放进无条件执行的位置。

### P0-4 sg 与 r.* 混用无防护：降级为 P1，当前风险为零

事实部分成立：自检只查重复与开关名，不查互斥；第 1 组 8 个 sg 条目确实都带 `followup = true`；sg 先重置整组、再由 followup 的 r.* 覆盖一部分的机制分析也是对的。

但定级错了：第 1 组 8 个 sg 条目全部是注释掉的，当前配置下互斥冲突不可能发生。这是一个“用户一取消注释就踩坑”的防护缺口，应该记为 P1（自检加互斥检查，原审查的三个修复选项里推荐第一个是对的），而不是和 P0-1 这种当前配置下就会误判的缺陷并列。

补充：`sg.*` 本来不是普通 CVar，用 `GetConsoleVariableIntValue` 去读它很可能恒读 0，会被误判成 absent。自检的互斥检查应同时覆盖回读语义，见第四节。

### P0-5 启动期 CVar 永远来不及生效：降级为文档级，不是代码缺陷

事实成立：`r.CreateShadersOnLoad` 与 `r.SkinCache.CompileShaders` 都标了 `startupOnly`，UE4SS Lua 在引擎初始化后才加载，运行时下发确实大概率错过了读取窗口。

但当前默认 `APPLY_STARTUP_CVARS = false`，这两个条目根本不下发，配置注释里也写明了“运行中设置无效”。也就是说现有行为已经是对的，错的是“把开关改成 true 就能生效”这个假期待。应降为文档级修复：把这两个条目从运行时计划移出（或在自检里明确提示需写 Engine.ini `[SystemSettings]` 并重启），并在注释里写清“脚本内下发无效”。“永远来不及”这个表述本身也过绝对：有些启动期值是在首次加载资源时才被懒读取的，时点取决于游戏，不能一概而论，正确说法是不可靠、不能作为机制依赖。

### P0-6 没有“恢复原值”路径：降级为 P1 功能需求，不是正确性缺陷

事实成立：首轮快照 `before` 只在 `verifyPlan` 内用完即弃，没有保存为原始值表，也没有还原入口。

但影响被夸大了：控制台下发的 CVar 默认不写入 ini，重启游戏即恢复，所谓“卸载后 100 条一直留在低画质值，直到重启”，重启就是恢复路径本身。真正缺的是“不重启、当会话内一键还原”的能力。应记为 P1 功能需求（保存首轮快照 + `UEOpt_Restore` 入口），而不是 P0。原审查在阶段 1 里把这个修复和 P0-1 到 P0-5 并列，会拉长“先修 P0 再上 LEVEL 3”的关键路径，建议移到阶段 3。还原实现还要注意：absent 的条目不要去还原，有些值重启才生效，还原命令不是万能的。

**P0 重定级后：真 P0 只剩 P0-1、P0-2、P0-3。P0-4、P0-5、P0-6 分别降为 P1、自检提示、P1 功能。**

---

## 三、原审查 P1 逐条验证

### P1-1 计时源 `os.clock()` 存疑：原审查的论证错了，结论要反过来

原审查说“标准 Lua 的 `os.clock()` 定义是 CPU 时间”，以此质疑脚本注释。这个说法在 POSIX 上成立，在 Windows 上不成立：MSVC 的 `clock()` 返回的是进程启动以来的墙钟时间，而 UE4SS 只跑在 Windows 上、其 Lua 也是 MSVC 构建，脚本注释“Windows 上 os.clock() 是进程启动以来的墙钟时间”与实现是一致的。原审查把跨平台的教科书定义直接套到 Windows 专属实现上，是论证错误。

正确处理：降为“验证项”而非缺陷。在游戏里打两条带 `nowMs()` 的日志，对照真实等待确认一次即可，大概率会确认脚本是对的。真正值得修的边角是 fallback：`os.clock` 与 `os.time` 都不可用时 `nowMs()` 返回 0，所有间隔比较都会失真，应至少记一条日志、而不是静默按 0 跑。`os.time` fallback 本身是秒级粒度，也会让 800ms 防抖失真，见第四节。

### P1-2 首轮回读 300–400 次调用会卡一帧：数量对，归因错

数量是对的：快照 100 条 × 2 次 = 200 次，下发后校验浮点条目 2 次、整型 1 次，合计约 300–400 次，且全部挤在一次 `ExecuteInGameThread` 回调里。

但“很容易成为一次可感知的卡顿”没有证据，且归因方向很可能反了：`GetConsoleVariable*` 是哈希表查找，单次调用通常是微秒级，400 次合计大概率不到 1ms；真正重的部分是同一回调里的 100 条 `ExecuteConsoleCommand`，其中不少 CVar 的设置会触发渲染状态重建、着色器与流送决策变化，那才是首轮卡顿的主要来源。优化方向原审查给对了一半（只快照必要条目、快照阶段也用“整型命中跳过浮点”），但如果只瘦身回读、不拆分下发本身，卡顿改善会非常有限。建议改成：回读瘦身 + 把下发拆到多帧（或至少把快照、校验移出下发回调），并先实测 `stat unit` 确认卡顿到底来自哪一段再动手。

### P1-3 补刷定时起点错了：方向对，关键事实说错了

原审查说补刷定时器在“计划下发”时创建、可能“抢在首轮之前执行”。后半句不成立：补刷的 `runBatchOnce` 会先查 `isBatchInFlight`，首轮回调没结束时返回 `"busy"`，`runWithRetry` 再以 200ms 间隔重试最多 50 次（10 秒预算），所以补刷不可能抢在首轮之前执行。

真实的问题在另一头：第一，补刷定时器在防抖回调里创建，而 `runWithRetry` 只是“排队”不是“完成”，+2.5s / +6s 是从排队时间算起，首轮若因加载阻塞被拖 10 秒，补刷会在重试预算里被反复推后，实际落点不可预测；第二，新的 Level / StreamCell 事件一到，`debounceSeq` 变化，之前排好的补刷会被静默取消（只有 `currentSeq == debounceSeq` 才执行），跑图频繁时 followup 可能长期跑不出来，而这一点在日志里没有任何提示。修复应改为“首轮游戏线程回调完成时再排补刷”，并对“补刷被新事件取消”记一条调试日志。

### P1-4 流送事件风暴堆积定时器：现象对，影响被夸大，降为 P2

机制是对的：每次 StreamCell 事件都 `debounceSeq + 1` 并新建一个 `ExecuteWithDelay` 定时器，旧定时器到期才发现 seq 已过期并返回。

但“定时器队列会被大量僵尸定时器占据”夸大了量级：流送每 1–2 秒一次，`MAX_DEBOUNCE_WAIT_MS = 10000` 会强制每 10 秒执行一次并重置链条，所以一个链条里最多也就 5–10 个待处理定时器，每个只是轻量回调，不是“大量堆积”。原审查建议的“单一待执行定时器”仍值得做，但优先级应从 P1 降为 P2（整洁性优化），不要和 P1-6、P1-7 抢同一批工期。

### P1-5 跨线程共享表无同步：成立，补一个具体落点

原审查的例子是对的：`driftGiveUp` 在异步线程（`handleDrift`）写、在游戏线程（`collectDrift`）读，确实存在“本应放弃的条目又被收集一次”这类时序毛刺。

补充：`confirmedApplied` / `watchedZero` 也是两边读写，而 `handleDrift` 的过期判断依赖 `lastApplyAt` 与 `collectedAt` 两个跨线程时间戳的比较，时钟源一旦有偏差，过期判断会跟着错。建议修法与原审查一致（写操作收敛到同一线程，游戏线程只读快照），但要注明：最坏后果目前看是“多一次重放 / 少一次放弃”，不是崩溃，定级 P1 是合适的。`isBatchInFlight` 与 `lastApplyAt` 也是跨线程读写，收敛时要一起处理。

### P1-6 看门狗与玩家手动设置打架：成立，补一个触发源

原审查的机制是对的：`HOOK_APPLY_SETTINGS` 监听到改画质后整批补刷，看门狗每 3 秒回读并定向重放，玩家在游戏内调高画质，3 秒后又被悄悄改回低，且除日志外无提示。

补充：`ApplySettings` 不只在玩家手动改设置时触发，游戏自身在加载设置、切换关卡时也会调用它，所以“和玩家打架”只是表象，更完整的说法是“和游戏自身的设置应用流程打架”。原审查建议的“`ApplySettings` 后暂停看门狗 30 秒”仍适用，但暂停条件应写成“`ApplySettings` 触发后暂停”，而不是只针对玩家手动操作。更根本的问题见第四节：钩子本身会立刻整批补刷，只暂停看门狗是不够的。

### P1-7 / P1-8 漂移放弃永不重置、absent / overridden 无重估机会：都成立，但两个修复要联动

事实都对得上：`driftGiveUp` 一旦置 true 终身有效，`confirmedApplied` / `watchedZero` 不随关卡切换失效；首轮后 Level / StreamCell 只做漂移检查，漂移检查只覆盖已确认条目，absent / overridden 条目换图后永无重估机会。

联动点：只做 P1-7 的修复（Level 触发时清空 `driftGiveUp`）是不够的，因为 Level 触发在首轮后走的是漂移检查路径，不是整批重发路径。清空了放弃标记，absent / overridden 条目依然不会被重新下发或重估。两个修复必须一起上：Level 触发时清空放弃状态，并对 absent / overridden 条目做一次轻量重估（只读不写，读到目标已存在再纳入监控），否则 P1-7 的修复是空转。

---

## 四、原审查完全没提到的缺陷（按严重性排序）

### N1 单条命令失败会永久锁死“只做漂移检查”模式：严重性约等于 P0-2

`firstPassDone` 只有在 `dispatched == #plan and not followupOnly` 时才置 true。`dispatched` 是 `ExecuteConsoleCommand` 的 `pcall` 成功计数，一条命令抛错就 `dispatched < #plan`，于是 `firstPassDone` 永远为 false。此后每次 Level / StreamCell 触发都走整批重发 + 全量回读，看门狗的 check-only 模式永远进不去，而 `Readback` 日志每次都照常打印，看起来一切正常。更糟的是同一条件还控制着“是否做回读”：只有 `dispatched == #plan` 才校验，一次命令失败就等于当轮完全没有校验。

修复：把 `firstPassDone` 的条件改为“整批已尝试且失败数可容忍”（例如失败不超过 2 条，或失败率小于 5%），并对失败的命令单独记日志、单独重试，而不是用一个全等条件卡住整个状态机。回归时要故意让一条命令失败，确认次轮仍进入 check-only 模式。

### N2 看门狗的实际检查间隔是约 6 秒，不是 3 秒；且 steady-state 开销被低估

`WATCHDOG_INTERVAL_MS = 3000`，`WATCHDOG_COOLDOWN_MS = 3000`，而 `driftCheck` 的入口条件是 `(t - lastApplyAt) < WATCHDOG_COOLDOWN_MS` 时跳过。每次检查或重放都会更新 `lastApplyAt`，所以一次检查之后，下一次 tick 恰好落在冷却期内被跳过，实际检查节奏是约 6 秒一次。这不是 bug，但原审查在“每 3 秒回读”这个前提上讨论 P1-6 的打架频率，频率算错了一倍。

同时，看门狗的 steady-state 开销原审查只算了首轮：每约 6 秒一次 `buildPlan`，再在游戏线程里 `collectDrift` 读所有已确认条目。LEVEL 3 下已确认的大概 70 至 80 条，每次就是 80 至 160 次 Kismet 调用，永远不停。这不是首轮卡一下，是周期性开销的来源。

修复：把冷却期改成“自上次检查完成起算”而不是“自上次下发起算”，或把 interval 与 cooldown 的关系写进注释；看门狗每 tick 只读整型、拆到多 tick，或把间隔拉到 5 至 10 秒，并实测确认。

### N3 LEVEL 档位失真：见第一节

LEVEL 1 只发 22 条，LEVEL 3 有 43% 的条目是回退值。修复二选一：给缺失档位的条目补真正的 level1 / level3 值，或在文档与加载摘要里写明实算数字（“LEVEL 1 仅 22 条；LEVEL 3 里 38 条等于 LEVEL 2、5 条等于 LEVEL 1”），不要让用户以为 LEVEL 1 等于引擎 High、LEVEL 3 处处更省。

### N4 功能关闭的子参数没有跳过

`REMOVE.gi = true` 时，`r.Lumen.Reflections.*`、`r.Lumen.ScreenProbeGather.*` 还在发，GI 都关了这些就是废命令；`r.SSR = 0` 的 LEVEL 3 下，`r.SSR.MaxRoughness` / `r.SSR.Temporal` / `r.SSR.HalfResSceneColor` 还在发；`r.VolumetricFog = 0` 时同理。只关顶层开关不够，要加 parent 依赖：给子参数加 `skipIfRemove` 或 `skipIfParentOff` 字段，例如 Lumen 子参数随 `gi` 跳过，SSR 子参数随 `r.SSR = 0` 跳过，体积雾子参数随雾关闭跳过。`r.SkyAtmosphere.*` 在 `REMOVE.atmosphere = true` 时也应跳过，目前没有这个字段。

### N5 `verifyPlan` 的 `isZero` 判断在浮点未读时恒为假：P0-1 的下游

`isZero = intValue == 0 and floatValue == 0`。当 `readCVar` 因整型命中跳过浮点读取而返回 `floatValue = nil` 时，`floatValue == 0` 为假，于是 `isZero` 为假。当前代码里这条路径大多被前面的 `matched` 分支截获，属于“碰巧成立”的隐式约定。修复时应与 P0-1 一起做：`local v = floatValue or intValue` 再比较，并给 `readCVar` 的返回值加显式约定注释。不要只修 `nearlyEqual`，不修这个耦合点。

### N6 自检跑晚了，且 verify 清单藏在 DEBUG 里

自检在文件最底部，钩子、看门狗、启动兜底都已经注册完了才报重复和开关名错误。`verify` 清单只在 `DEBUG_LOG = true` 时才打印，正常加载用户根本看不到要核对的那 7 条。

修复：自检移到副作用（`NotifyOnNewObject`、`RegisterHook`、看门狗 tick）之前；verify 清单在正常加载时也打印一行摘要；自检增加单调性检查（同条目 level1 / level2 / level3 的激进程度不应倒挂）与延迟常量检查（`WATCHDOG_INTERVAL_MS`、`MAX_RETRY` 等大于 0，`FOLLOWUP_DELAYS_MS` 已排序）。

### N7 原审查阶段 3 / 阶段 4 的两项建议本身不可直接落地

基准模式（`stat fps` / `stat unit` 前后各采 10 秒）：脚本用 `ExecuteConsoleCommand` 下发命令是拿不到回显的，`stat` 的输出不会回到 Lua 里，原审查没说数据从哪来。落地前要先定采集方式（例如外部帧时间工具、UE4SS 日志抓取、或读 `stat` 之外的可编程指标），否则阶段 4 的验收矩阵没有数据来源。

运行时命令（`UEOpt_SetLevel` / `UEOpt_ToggleWatchdog` / `UEOpt_Restore`）：脚本目前没有任何控制台命令注册机制，原审查没核对 UE4SS 是否暴露对应的注册接口。落地前要先确认接口存在，再谈命令名，否则这只是愿望清单。

### N8 第 10 组候选项的评估缺了关键前提

原审查建议逐项评估 `t.MaxFPS` / `r.SecondaryScreenPercentage.GameViewport` / `r.DynamicRes.OperationMode` / `r.OneFrameThreadLag`，但没说这些项的启用前提：`r.SecondaryScreenPercentage.GameViewport` 只有在游戏没有用 DLSS / FSR / TSR 接管分辨率时才生效，而脚本第 9 组里 TSR 相关条目是启用状态，两者可能互相覆盖；`r.DynamicRes.OperationMode = 1` 的含义是“按用户设置”，如果游戏本身没开启动态分辨率，设 1 等于没设；`t.MaxFPS` 与 `r.OneFrameThreadLag` 改的是手感与功耗，不是画质，验收标准不应只看帧率，还要看输入延迟与帧时间稳定性。这四项不能只按“逐项实测”推进，实测前要先确认游戏的抗锯齿、超分、动态分辨率现状。

### N9 待验证项，不要直接当缺陷写进代码

重载时钩子与定时器是否重复注册：UE4SS Lua 重载后，`NotifyOnNewObject` 与 `RegisterHook` 是否自动注销、旧的 `ExecuteWithDelay` 定时器是否还活着，本次审查没有实测证据。执行方在阶段 0 先测一次重载行为，再决定是否要加注销逻辑，不要凭推测改。

同类待验证项：部分 CVar 在 Shipping 包里是否因 cheat 标志被忽略。`Readback` 的 absent 与 overridden 区分已经能帮着判断，实测时以回读结果为准，不要先下结论。

---

## 五、画质取值核对

逐条核对 LEVEL 3 解析值与 desc 默认值，原审查第五节表格里的数值全部对得上源码：`r.ViewDistanceScale 0.40`、`foliage.DensityScale 0.25`、`grass.DensityScale 0.20`、`r.EmitterSpawnRateScale 0.25`、`FX.MaxNiagaraGPUParticlesSpawnPerFrame 50000`、`r.Shadow.Virtual.MaxPhysicalPages 1024`、`r.Shadow.Virtual.Clipmap.LastLevel 18`、`r.Nanite.MaxPixelsPerEdge 3`、`r.Streaming.MipBias 1.5`、`r.Tonemapper.Quality 0`、`r.MinScreenRadiusForLights 0.05` 均无误。

补充两点原审查没说的：

1. `foliage.MinimumScreenSize` 的 LEVEL 2 = 0.0001、LEVEL 3 = 0.0002，默认值 0.000005。LEVEL 3 是默认值的 40 倍没错，但 LEVEL 2 已经是 20 倍，档位 2 也已经很激进，原审查只警告了 LEVEL 3，LEVEL 2 的用户同样需要被提醒。
2. `r.Tonemapper.Quality 0` 的“先确认该游戏在 0 下色彩是否异常”是对的，但应补一句：这个值在不同 UE 版本里的合法范围不同，有的版本 0 是合法低档、有的版本 0 会走异常路径，核对时要先确认引擎版本，不能只看画面。

叠加效应（原审查只列了单项，没有算乘法）：

- VSM：`SMRT.RayCount 4 × SamplesPerRay 2 = 8`，默认 `7 × 8 = 56`，合起来是约 7 倍削减，阴影噪点风险高于单项数字给人的印象。
- 粒子：`r.EmitterSpawnRateScale 0.25 + r.ParticleLODBias 2 + FX.MaxNiagaraGPUParticlesSpawnPerFrame 50000（默认 1/40）` 三重叠加，爆发类特效可能直接看不见，不只是“可读性下降”。建议 `FX.MaxNiagaraGPUParticlesSpawnPerFrame` 先从 200000 起步实测。
- Lumen：`DownsampleFactor 32 + ProbeResolution 16` 是 GI 分辨率约 4 倍削减。
- 贴图与视距：`r.Streaming.MipBias 1.5` 约等于贴图降 2.8 倍，再叠加 `r.ViewDistanceScale 0.40` 与 `r.MaxAnisotropy 2`，远景模糊是三项共同造成的。

无操作条目：原审查列的 4 条是对的（`r.SSS.HalfRes`、`r.SSR.HalfResSceneColor`、`r.TSR.Velocity.Extrapolation`、`r.Shadow.Virtual.ResolutionLodBiasDirectional`，值等于引擎默认值），但要加一句前提：那是相对引擎默认无操作，如果项目默认被改过，发这个值反而是改动。删之前先确认项目默认，删的同时把 `r.TSR.Velocity.Extrapolation` 的 verify 标记一起删。

没有分辨率杠杆：LEVEL 3 没有启用 `r.ScreenPercentage` 或 `r.SecondaryScreenPercentage.GameViewport`，在 GPU  bound 且分辨率主导的场景里，只靠质量项削减，帧率收益可能有限。先实测再决定是否把第 10 组的分辨率项放进哪一档，不要直接全开。

---

## 六、修复规范（给执行方，按函数与字段写）

执行方按锚点找位置，不要只按行号找，行号会随修改漂移。锚点是函数名与字段名。

### 6.1 `nearlyEqual` 与 `readCVar`：按类型分开比，断掉 nil 耦合

```lua
local function nearlyEqual(a, b)
    if a == nil or b == nil then return false end
    if a == b then return true end
    return math.abs(a - b) <= 1e-6 + 1e-4 * math.abs(b)
end
```

补充规则：目标是整数值时，要求整型读数精确相等；目标是浮点时用上式；目标小于 0.01 时，不要用整型读数去跳过浮点读取。`readCVar` 整型命中时不要返回 `float = nil`，返回整型本身当浮点占位，并在注释里写明这个约定。`verifyPlan` 与 `collectDrift` 里的 `isZero` 改成 `local v = floatValue or intValue` 再比较。

### 6.2 回读：区分“方法不存在”与“单条失败”

启动时探测一次：对一个已知 CVar（例如 `r.ViewDistanceScale`）试读一次，失败才把 `readbackSupported` 置 false。之后单条失败只记该条为 `unread` 并继续下一条，不要 `break`，不要返回空表。`verifyPlan`、`collectDrift`、首轮快照循环三处都要这样改，缺一处都不算修完。`readbackSupported` 是粘性标志，单条失败不得碰它；int 与 float 两个 API 要分开探测，int 可用、float 不可用时不要一起关掉。

### 6.3 `driftCheck` 与 `scheduleWatchdogTick`：两处都要包 pcall，下一轮 tick 无条件约起

`driftCheck` 里的 `ExecuteInGameThread` 包 `pcall`，失败时立即复位 `driftCheckInFlight` 并记日志。`scheduleWatchdogTick` 的回调包 `pcall`，并把“约下一轮 tick”放进无条件执行的位置，保证一次异常不断链。回调内部的 `collectDrift` 本来就有 `pcall`，不要重复包，重点是外层排队调用与递归链。

### 6.4 `firstPassDone`：去掉全等条件

改为“整批已尝试且失败数可容忍”（例如失败不超过 2 条，或失败率小于 5%）时仍置 true，失败的命令单独记日志、单独重试。不要用 `dispatched == #plan` 卡住整个状态机。

### 6.5 sg 互斥与启动期条目

自检里加互斥检查：任一 sg 启用时，若同组 r.* 也有启用条目，直接记一条错误并跳过整组 sg，或跳过冲突的 r.*，二选一并在日志里写明选了哪一种。sg 条目启用时，回读结果不要直接当成 absent，要单独标注。启动期两条（`r.CreateShadersOnLoad`、`r.SkinCache.CompileShaders`）从运行时计划里移出，改写进方案文档的 Engine.ini 段，注释写清“脚本内下发无效，需写 `[SystemSettings]` 并重启游戏”。

### 6.6 看门狗与玩家设置

`ApplySettings` 触发后暂停看门狗一段时间（例如 30 秒），暂停条件按“游戏自身也会调 `ApplySettings`”来写，不要只写玩家手动操作。更重要的是钩子本身：`HOOK_APPLY_SETTINGS` 触发的是整批补刷，只暂停看门狗不够，执行方要评估是否加一个“本次会话尊重玩家手动设置”的开关，并在日志里明确写出“已接管玩家设置”。没有这个开关之前，不要把“暂停 30 秒”当成已解决打架问题。

### 6.7 漂移状态与重估联动

Level（非 StreamCell）触发时，清空 `driftGiveUp` 与本轮的漂移计数，并对 absent / overridden 条目做一次轻量重估（只读不写，读到目标已存在再纳入监控）。只清空不重估是空转，只重估不清空会被放弃标记挡住，两者必须一起上。`driftCount` 的窗口语义要写清：当前实现是“连续漂移链”，不是“15 秒内超过 3 次”，文档不要写成后者。

### 6.8 防抖、补刷与计划缓存

补刷改为“首轮游戏线程回调完成时再排期”，按“完成时间 + 延迟”排期，并对“补刷被新事件取消”记一条调试日志。防抖改为单一待执行定时器，新事件只更新 seq 与目标时间，不重复创建（P2，可与阶段 2 合并也可后移）。`buildPlan` 在配置不变时缓存一份 plan，只有 `LEVEL` / `REMOVE` 变化时才重建。共享表的写操作收敛到同一线程，游戏线程只读一份快照；`isBatchInFlight`、`lastApplyAt`、`driftGiveUp`、`confirmedApplied`、`watchedZero` 都要按这个原则处理。

### 6.9 首轮回读瘦身与下发拆分

快照阶段也用“整型命中跳过浮点”，快照只读整型、不读浮点（absent 与 overridden 的区分只靠整型就够了）。下发前只快照“需要快照的条目”，不要全量快照。先实测 `stat unit` 确认卡顿来源：如果是 `ExecuteConsoleCommand` 触发的状态重建占大头，只瘦身回读是不够的，要把下发拆到多帧。

### 6.10 还原入口与自检前移

首轮快照另存一份 `originalValues[cvar] = { int, float }`（只存首轮前的值），加一个可手动触发的还原入口（落地前先确认 UE4SS 的控制台命令注册接口是否存在，再定命令名，不要先写 `UEOpt_Restore` 当成已实现）。加载摘要里打印“已保存 N 条原始值”。自检移到所有副作用之前，verify 清单在正常加载时也打印一行摘要。

---

## 七、修正后的分阶段实施方案

### 阶段 0：基线与备份（0.5 天，不改代码）

- 备份 `GameUserSettings.ini`、`Engine.ini`、存档。
- 固定测试场景：同一张图、同一视角、同一画质预设，跑 60 秒，记录帧率与帧时间（先定采集方式，见 N7，不要直接写“采 `stat fps` 10 秒”）。
- `DRY_RUN = true`、`DEBUG_LOG = true` 跑一次，保存完整命令清单，确认清单是 100 条。
- `LEVEL = 2` 跑一次，记录首轮 Readback：applied / overridden / absent / unverified。
- 增加实测一：UE4SS 对缺失 CVar 名是抛错还是返回 0（决定 P0-2 的定级与回归方法）。
- 增加实测二：`os.clock()` 两次调用的差值与真实等待是否一致（大概率确认脚本注释是对的，P1-1 就此关闭）。
- 增加确认：游戏的抗锯齿、超分、动态分辨率现状，再决定第 10 组四项的评估顺序。
- 增加实测三：重载一次脚本，确认钩子与定时器是否重复注册（N9）。

### 阶段 1：真 P0 修复（1–2 天）

- 修 `nearlyEqual`：按整数、浮点分开比，`nil` 显式 false；同步修 `readCVar` 的跳过逻辑与 `isZero` 的隐式约定（P0-1 + N5）。
- 回读单条失败继续、API 不存在才全局关闭；快照循环同步改成单条失败只丢该条（P0-2）。
- `driftCheck` 的 `ExecuteInGameThread` 包 `pcall`、失败必复位标志；`scheduleWatchdogTick` 回调包 `pcall`、下一轮 tick 无条件约起（P0-3）。
- 修 `firstPassDone` 的全等条件：失败可容忍时仍置 true，失败命令单独记日志（N1）。
- 回归：DRY-RUN 清单条数不变（100 条）；LEVEL 2 首轮 Readback 四态计数与修前可解释地一致；用阶段 0 实测出的方法让一个 CVar 读失败，确认其余条目仍能校验、看门狗不死。

### 阶段 2：健壮性与性能（2–3 天）

- P1-1 关闭（阶段 0 已验证）；只修 `nowMs()` 的全 fallback 返回 0 的边角（记日志）。
- 首轮回读瘦身（6.9），但先实测确认卡顿来源再决定是否拆分下发，不要只拆回读。
- 补刷改为“首轮完成时再排期”，并对“补刷被新事件取消”记调试日志（修正后的 P1-3）。
- 防抖改为单一待执行定时器（原 P1-4，降为 P2，可与阶段 2 合并也可后移）。
- 共享表写操作收敛到同一线程（P1-5）。
- `ApplySettings` 后暂停看门狗 30 秒（P1-6，暂停条件按“游戏自身也会调 ApplySettings”来写）；同时评估钩子本身的“尊重玩家设置”开关。
- Level 触发时清空 `driftGiveUp` 并对 absent / overridden 条目做轻量重估，两者联动（P1-7 + P1-8）。
- 自检加 sg 与 r.* 互斥检查（原 P0-4，降级后移到本阶段）；自检前移，verify 清单正常加载也打印。
- `buildPlan` 缓存，配置不变不重建。
- 看门狗间隔与冷却的关系写清，实际间隔按约 6 秒评估；每 tick 只读整型或拆到多 tick。
- 回归：跑图 10 分钟，流送触发每 1–2 秒一次，确认无定时器堆积、无重复整批；加载界面阻塞后不出现连续多次漂移重放；手动改画质后 30 秒内不被看门狗抢回；故意让一条命令失败，确认次轮仍进入 check-only 模式。

### 阶段 3：画质分层、按游戏配置与还原能力（2–4 天）

- 删掉 4 个无操作条目；`r.TSR.Velocity.Extrapolation` 的 verify 标记随条目一起删。
- 给 38 个只有 level2 的条目补真正的 level3，或在文档写明“L3 在 38 个条目上等于 L2”，不要只写 UE5 部分，要写全量数字。
- 逐条核对实际下发的 7 个 verify 条目（不是原审查说的 11 个），确认取值范围后去掉标记；`r.SkinCache.CompileShaders` 按 P0-5 的处理移出运行时计划，不在核对清单里占位。
- 启动期条目移出运行时计划，改写 Engine.ini 说明（原 P0-5，文档级）。
- 保存首轮原始值快照，加还原入口（原 P0-6，功能级；落地前先确认 UE4SS 的控制台命令注册接口）。
- 按游戏拆分配置表，首轮 absent 自动生成“不支持清单”并持久化跳过。
- 评估第 10 组 4 个候选项（先确认超分、动态分辨率现状，见 N8），逐项实测后决定进哪一档；`t.MaxFPS` 与 `r.OneFrameThreadLag` 的验收要看输入延迟与帧时间稳定性，不只看帧率。
- 功能关闭的子参数按 N4 加跳过字段。

### 阶段 4：度量与验收（1 天）

- 先定基准数据的采集方式（外部帧时间工具、日志抓取、可编程指标三选一），再加基准模式；不要直接写“采 `stat fps` 10 秒”，那是拿不到回显的。
- 验收矩阵：UE4 / UE5 各至少一个游戏；LEVEL 1 / 2 / 3 各跑一次，记录帧率、显存、画面主观评分；换图、改画质、跑图 10 分钟、加载界面、切后台再回来，各做一次；全程无 Lua 报错、无看门狗静默失效、无玩家设置被无提示抢回。
- 验收通过后再把默认 `LEVEL` 从 3 改回 2，作为对外分发的默认档；LEVEL 3 只作为“低配机器可选档”保留。

---

## 八、立即可以做的三件事（不用等重构）

1. 把 `LEVEL` 从 3 改成 2，先跑通、再谈激进。LEVEL 2 的 `foliage.MinimumScreenSize` 已经是默认值的 20 倍，同样要留意远处植被成片消失。
2. `DRY_RUN = true` 跑一次，对照第五节的表格，把不能接受的画质代价先注释掉。DRY-RUN 测不到回读，不要把它当成 P0 已验证。
3. 在游戏控制台逐条核对实际下发的 7 个 `verify = true` 条目，尤其是 `foliage.MinimumScreenSize` 与 `FX.MaxNiagaraGPUParticlesSpawnPerFrame` 这两个最激进的；`FX.MaxNiagaraGPUParticlesSpawnPerFrame` 建议先从 200000 起步实测，不要直接用 50000。

---

## 九、风险提示（使用前必读）

- 只建议单机、离线环境使用。UE4SS 注入与控制台改 CVar 在带反作弊（EAC / BattlEye 等）的多人游戏里可能被判定为违规，视距、植被、粒子这类影响公平性的改动风险更高。上线前先查该游戏的规则与反作弊策略，不要直接带进排位或多人对局。
- 先备份，再改画质。备份 `GameUserSettings.ini`、`Engine.ini` 与存档，先跑 `DRY_RUN = true` 看完整清单，确认没有误伤关键画质项再真正下发。
- LEVEL 3 是最激进档。首次实测建议从 LEVEL 2 开始，确认帧率收益与画面接受度后再试 LEVEL 3。
- 不要在加载界面中途重载脚本。加载阻塞期间批次重试与看门狗 tick 会堆积，等解阻塞后可能连跑多次，P0-3 修好之前尤其要注意。

---

## 十、给执行方（另一 AI）的执行指令

1. 只按本方案改，不要把原审查的结论直接当结论。原审查里已明确降级或证伪的项（P0-4、P0-5、P0-6、P1-1、P1-2 的归因、P1-3 的“抢在首轮之前”、P1-4 的量级），按本方案的修正版执行。
2. 数字以第一节为准：1958 行、108 个活跃条目、100 条实发、24 条 followup、7 个实际下发的 verify、LEVEL 1 发 22 条、LEVEL 3 里 38 条等于 LEVEL 2。不要沿用原审查的 112 条与 11 个 verify。
3. 行号会漂移，按函数名、字段名、CVar 名找位置，不要只按行号改。
4. 每改一处，在旁边保留一行注释写明改的原因与对应的编号（例如 `P0-1`、`N1`），不要静默改。
5. 不要改档位默认值，不要把默认 `LEVEL` 从 3 改成 2 提前写进脚本，默认档的切换等阶段 4 验收通过后再做。
6. 不要删 bilingual 注释，不要把中文说明改成只有英文。
7. 改完后按第七节的回归清单逐项跑一遍，回归结果写进改动说明里，不要只写“已修复”。

---

*审查依据：仅针对本次提供的文件内容，未在真实游戏内运行验证；帧率收益、具体 CVar 在某游戏上的实际效果与反作弊风险，需按第七节的验收矩阵实测后才能定论。原审查中所有“引擎默认值”均取自 `main_1_4xcr.md` 各条目 desc 里的标注，未另行查引擎文档。*
