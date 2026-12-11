-- UEOpt 本地 mock 测试台：用假 UE4SS 环境加载 main.lua，按虚拟时间驱动事件。
-- Local mock harness: loads main.lua against a fake UE4SS environment and drives events on a virtual clock.
local path = arg and arg[1] or "UEOpt/Scripts/main.lua"
local mode = (arg and arg[2]) or "readback"   -- readback | plain

local src = io.open(path, "rb"):read("a")
-- 两种模式都显式设定 READBACK，不依赖脚本当前值 / both modes set READBACK explicitly, independent of the script's current value
src = src:gsub("local READBACK = %w+", mode == "readback" and "local READBACK = true" or "local READBACK = false")
-- 测试台断言依赖调试日志行，显式开启，不依赖脚本当前值 / the harness asserts on debug log lines, so force DEBUG_LOG on
src = src:gsub("local DEBUG_LOG = %w+", "local DEBUG_LOG = true")
-- 虚拟时钟 / virtual clock
local vnow = 0
os.clock = function() return vnow / 1000 end

local queue, logs, cmds, state = {}, {}, {}, {}
local pendingGameThread = nil
local gameThreadQueued = 0     -- 进入游戏线程的回调次数（验证阻塞时不堆叠）/ game-thread callbacks queued (stacking check)
local blockGameThread = false
local gameOverride = {}          -- cvar -> value the game keeps forcing
local levelCb, hookCbs = nil, {}
local fired = {}

local function obj(name)
    return { IsValid = function() return true end, GetFullName = function() return name end }
end
local engine = obj("Engine")

local kismet = { IsValid = function() return true end }
function kismet:GetConsoleVariableIntValue(n) return math.floor((state[n] or 0) + 0.5) end
function kismet:GetConsoleVariableFloatValue(n) return state[n] or 0 end
function kismet:ExecuteConsoleCommand(_, cmd)
    local name, value = cmd:match("^(%S+)%s+(%S+)$")
    cmds[#cmds + 1] = cmd
    state[name] = gameOverride[name] or tonumber(value)
end

G = nil
require = function() return { GetKismetSystemLibrary = function() return kismet end } end
print = function(s) logs[#logs + 1] = s end
ExecuteWithDelay = function(ms, fn) queue[#queue + 1] = { at = vnow + ms, fn = fn } end
ExecuteInGameThread = function(fn)
    gameThreadQueued = gameThreadQueued + 1
    if blockGameThread then pendingGameThread = fn else fn() end
end
NotifyOnNewObject = function(_, fn) levelCb = fn end
RegisterHook = function(name, fn) hookCbs[name] = fn; return true end
FindFirstOf = function() return engine end

local chunk = assert(load(src, "=main.lua"))
chunk()

local function advance(ms)
    local target = vnow + ms
    while true do
        local best, idx = nil, nil
        for i, e in ipairs(queue) do
            if e.at <= target and (best == nil or e.at < best.at) then best, idx = e, i end
        end
        if not best then break end
        table.remove(queue, idx)
        vnow = best.at
        for k, v in pairs(gameOverride) do state[k] = v end   -- 游戏逐帧强制覆盖 / game forces values every frame
        best.fn()
    end
    vnow = target
end

local function count(pattern, from)
    local n = 0
    for i = (from or 1) + 1, #logs do if logs[i]:find(pattern, 1, true) then n = n + 1 end end
    return n
end
local function last(pattern)
    for i = #logs, 1, -1 do if logs[i]:find(pattern, 1, true) then return logs[i] end end
end
local function out(s) io.write(s, "\n") end
local function check(cond, msg) if cond then out("PASS  " .. msg) else out("FAIL  " .. msg); failed = true; out("      last log: " .. tostring(logs[#logs])) end end
local function readbackNumbers(line)
    return line:match("applied (%d+), overridden (%d+), absent (%d+), unverified%(target 0%) (%d+)")
end

-- 1. 加载
check(last("Registry self-check passed") ~= nil, "registry self-check passed")
check(last("Loaded level 3 preset") ~= nil, "startup summary printed")
-- 期望条数从启动摘要动态解析，扩充注册表后无需改测试台 / expected counts are parsed from the startup summary
local loaded = last("commands in") or ""
TOTAL = tonumber(loaded:match(": (%d+) commands")) or 0
FU = tonumber(loaded:match("(%d+) followup")) or 0
check(TOTAL > 0 and FU > 0, "parsed TOTAL=" .. TOTAL .. " FU=" .. FU)
if mode == "readback" then
    check(last("Skipped (startup-only, APPLY_STARTUP_CVARS=false): r.CreateShadersOnLoad") ~= nil, "startup-only entry skipped and listed")
    check(state["r.CreateShadersOnLoad"] == nil, "r.CreateShadersOnLoad not dispatched by default")
end
check(#queue > 0, "startup fallback scheduled")

-- 2. TrashedPackage 事件应被忽略
levelCb(obj("Level TrashedPackage_12.SomeMap:PersistentLevel"))
check(last("Ignored trash-package level") ~= nil, "TrashedPackage level ignored")

-- 3. 普通关卡事件（首轮）：800ms 后 init，之后两次 followup
local mark = #logs
levelCb(obj("Level /Game/Maps/Lobby.Lobby:PersistentLevel"))
advance(800)
check(logs[#logs - 0] ~= nil and last("commands (Level#init") ~= nil, "Level#init dispatched after 800ms: " .. tostring(last("commands (Level#init") or ""))
check(math.abs(state["r.ViewDistanceScale"] - 0.4) < 1e-6, "r.ViewDistanceScale = 0.4 at LEVEL 3")
advance(2500)
check(last("Dispatched " .. FU .. "/" .. FU .. " commands (Level#followup1") ~= nil, "followup1 dispatched " .. FU .. "/" .. FU)
advance(3500)
check(last("Dispatched " .. FU .. "/" .. FU .. " commands (Level#followup2") ~= nil, "followup2 dispatched " .. FU .. "/" .. FU)
local firstUnverified
if mode == "readback" then
    local rb = last("Readback #")
    check(rb ~= nil, "readback line present: " .. tostring(rb))
    local ap, ov, ab, un = readbackNumbers(rb)
    firstUnverified = tonumber(un)
    check(tonumber(ab) == 0, "mock knows every CVar: absent = 0 on first pass (got " .. tostring(ab) .. ")")
end
advance(3100)   -- 过冷却期，让后续触发不被冷却跳过 / leave the cooldown so later triggers are not skipped

-- 4. 流送网格：1800ms 防抖
mark = #logs
levelCb(obj("Level /Game/Maps/X_WP/_Generated_/ABC.Cell:PersistentLevel"))
advance(1700)
check(count("Dispatched", mark) == 0, "StreamCell: nothing dispatched before 1800ms")
advance(150)
if mode == "readback" then
    check(count("Dispatched", mark) == 0, "StreamCell after first pass (readback): no full re-dispatch")
    check(last("Drift check (StreamCell): none drifted.") ~= nil, "StreamCell after first pass (readback): drift check ran, nothing drifted")
else
    check(count("Dispatched", mark) == 1, "StreamCell: init dispatched at 1800ms")
end

if mode == "readback" then
    -- 4b. 首轮后的关卡触发：不整批重发；游戏改写一条时由该触发的漂移检查捕获并定向重放
    mark = #logs
    levelCb(obj("Level /Game/Maps/Another.Another:PersistentLevel"))
    advance(790)
    state["r.Shadow.DistanceScale"] = 1.0
    advance(10)
    check(count("Dispatched " .. TOTAL .. "/" .. TOTAL, mark) == 0, "Level trigger after first pass (readback): no full re-dispatch")
    check(last("Dispatched 1/1 commands (Drift#targeted") ~= nil, "Level trigger after first pass (readback): drift caught -> targeted replay of 1")
    check(math.abs(state["r.Shadow.DistanceScale"] - 0.6) < 1e-6, "value restored by targeted replay")

    -- 5. 看门狗定向重放：游戏改写一条
    advance(6500)  -- 过冷却期 + 两个周期
    mark = #logs
    state["r.ViewDistanceScale"] = 1.0
    advance(3100)
    check(last("Watchdog: 1 confirmed CVar(s) overridden -> targeted replay: r.ViewDistanceScale") ~= nil, "watchdog targeted replay on single drift")
    check(math.abs(state["r.ViewDistanceScale"] - 0.4) < 1e-6, "targeted replay restored value")
    check(last("Dispatched 1/1 commands (Drift#targeted") ~= nil, "targeted batch dispatched exactly 1 command")
    -- 冷却期内不再触发
    state["r.ViewDistanceScale"] = 1.0
    local c = count("Watchdog:", mark)
    advance(3100)
    -- 冷却 3s + 周期 3s：3100 后刚好可能检查一次，这里只验证不会刷屏
    check(count("Watchdog:", mark) - c <= 1, "no watchdog spam within one tick")
    -- 让漂移计数窗口（15s）过期、值回到目标，下面的用例从 n=1 开始
    -- Let the drift window (15 s) expire with the value back at target so the next case starts at n=1
    state["r.ViewDistanceScale"] = 0.4
    advance(15500)

    -- 6. 持续覆盖：定向 → 定向重试（计数）→ 放弃；不再升级为整批重发
    gameOverride["r.ViewDistanceScale"] = 1.0
    mark = #logs
    for i = 1, 6 do advance(3100) end
    local all = table.concat(logs, "\n", mark + 1)
    check(all:find("Drift#full", 1, true) == nil, "no escalation to full re-apply")
    check(all:find("retry r.ViewDistanceScale(2/3)", 1, true) ~= nil, "repeated drift retried with a count annotation")
    check(all:find("giving up on 1 CVar(s)", 1, true) ~= nil, "entry given up after MAX_DRIFT_REAPPLY")
    check(count("giving up on 1 CVar(s)", mark) == 1, "give-up logged exactly once")
    mark = #logs
    for i = 1, 4 do advance(3100) end
    check(count("Watchdog:", mark) == 0, "no further watchdog activity after give-up")
    -- 其他已确认条目仍受保护
    gameOverride["r.ViewDistanceScale"] = nil
    state["r.ViewDistanceScale"] = 0.4
    gameOverride["r.Shadow.DistanceScale"] = 1.0
    advance(3100)
    gameOverride["r.Shadow.DistanceScale"] = nil
    check(last("targeted replay: r.Shadow.DistanceScale") ~= nil, "other entries still monitored after give-up")
    -- 收尾：恢复值（mock 在重放时会再次套用 gameOverride），让后续用例从干净状态开始
    -- Cleanup: restore values (the mock re-applies gameOverride during the replay) so later cases start clean
    gameOverride["r.Shadow.DistanceScale"] = nil
    state["r.Shadow.DistanceScale"] = 0.5
    state["r.ViewDistanceScale"] = 0.4
    advance(3100)
    mark = #logs
    advance(3100)
    check(count("Watchdog:", mark) == 0, "clean state: no watchdog activity while values sit at target")

    -- 7. 游戏线程阻塞时：漂移检查不堆叠（同一时刻只排一个），解阻塞后恢复
    blockGameThread = true
    mark = #logs
    local queuedBefore = gameThreadQueued
    for i = 1, 3 do
        levelCb(obj("Level /Game/Maps/Blocked" .. i .. ".Blocked" .. i .. ":PersistentLevel"))
        advance(800)
    end
    advance(3100)   -- 让一个看门狗 tick 也落进阻塞窗口 / let a watchdog tick fall inside the blocked window
    check(gameThreadQueued - queuedBefore == 1, "blocked game thread: exactly one check queued, none stacked (got " .. tostring(gameThreadQueued - queuedBefore) .. ")")
    check(count("previous check still queued", mark) >= 1, "blocked game thread: later triggers skip while a check is queued")
    check(count("Dispatched", mark) == 0, "blocked game thread: nothing dispatched from triggers")
    blockGameThread = false
    check(pendingGameThread ~= nil, "unblocked: one queued check pending")
    if pendingGameThread then local f = pendingGameThread; pendingGameThread = nil; f() end
    mark = #logs
    levelCb(obj("Level /Game/Maps/AfterBlock.AfterBlock:PersistentLevel"))
    advance(800)
    check(last("Drift check (Level): none drifted.") ~= nil, "unblocked: a later trigger runs a check again")

    -- 8. 首轮整批排队未执行：不排补刷，也没有补刷放弃；期间的新整批因批次占用重试，10 秒后放弃
    -- 8. While the first pass sits queued: no follow-up starts or gives up; a newer full pass retries on busy for 10 s, then gives up
    blockGameThread = true
    mark = #logs
    local queuedBefore8 = gameThreadQueued
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(800)   -- 首个整批已排队，游戏线程阻塞 / the first pass is queued, game thread blocked
    check(gameThreadQueued - queuedBefore8 == 1, "queued first pass: exactly one batch handed to the game thread")
    advance(3300)
    check(count("Dispatched", mark) == 0 and count("Give up", mark) == 0, "queued first pass: no follow-up starts or gives up before the pass runs")
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()   -- 第二个整批：批次占用 / a second full pass finds the batch busy
    advance(800)
    advance(9600)
    check(count("Give up", mark) == 0, "busy: still retrying at 9.9s after the second pass was due")
    advance(1000)
    check(last("Give up ApplySettings#init: batch still in flight after 50 retries") ~= nil, "busy: second pass gives up after 50 retries (10s)")
    check(count("Give up ApplySettings#init", mark) == 1, "busy: exactly one give-up line for the second pass")
    blockGameThread = false
    if pendingGameThread then local f = pendingGameThread; pendingGameThread = nil; f() end
    check(count("Drift#targeted", mark) == 0, "superseded first pass runs but dispatches nothing")
    -- 9. 回读分类：游戏把已确认条目改回 0 应判为 overridden 而非 absent；unverified 不随整批升高
    mark = #logs
    gameOverride["r.ParticleLODBias"] = 0
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(800)
    check(last("[overridden] r.ParticleLODBias expected 2") ~= nil, "reset-to-0 on a confirmed entry is reported as overridden")
    local rb2 = last("Readback #")
    local ap2, ov2, ab2, un2 = readbackNumbers(rb2)
    check(tonumber(ab2) == 0, "reset-to-0 does not count as absent (got " .. tostring(ab2) .. ")")
    check(tonumber(un2) <= firstUnverified, "unverified does not grow on later full passes (" .. tostring(un2) .. " <= " .. tostring(firstUnverified) .. ")")
    gameOverride["r.ParticleLODBias"] = nil

    -- 10. 补刷不被新事件作废：整批排期后来一个流送网格，补刷仍执行
    -- 10. Follow-ups survive a newer event: a stream cell arriving after a full pass does not cancel them
    advance(7000)   -- 先让上一用例遗留的补刷执行完 / let the previous case's follow-ups finish first
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(900)    -- 整批已下发 / the full pass has been dispatched
    levelCb(obj("Level /Game/Maps/X_WP/_Generated_/Late.Cell:PersistentLevel"))
    advance(6300)   -- 补刷从整批下发时刻起算（+800ms 防抖）/ follow-ups are timed from the dispatch (+800 ms debounce)
    check(count("Dispatched " .. FU .. "/" .. FU .. " commands (ApplySettings#followup1", mark) == 1, "followup1 still runs after a newer stream cell event")
    check(count("Dispatched " .. FU .. "/" .. FU .. " commands (ApplySettings#followup2", mark) == 1, "followup2 still runs after a newer stream cell event")

    -- 11. 单条回读失败只跳过该条：回读不关闭、整轮不中断、看门狗照常工作
    -- 11. A single failed read skips only that entry: readback stays on, the pass completes, the watchdog keeps working
    local rawInt = kismet.GetConsoleVariableIntValue
    kismet.GetConsoleVariableIntValue = function(self, name)
        if name == "r.ViewDistanceScale" then error("mock read failure") end
        return rawInt(self, name)
    end
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(900)
    check(last("could not be read back") ~= nil, "a failed read is reported and the pass continues")
    local rb3 = last("Readback #")
    local ap3, ov3, ab3, un3 = readbackNumbers(rb3)
    check(ap3 + ov3 + ab3 + un3 == TOTAL - 1, "only the unread entry is left out of the classification (" .. tostring(ap3 + ov3 + ab3 + un3) .. ")")
    check(count("Readback unavailable", mark) == 0, "a single failed read does not disable readback")
    kismet.GetConsoleVariableIntValue = rawInt
    advance(7000)   -- 过冷却与补刷 / past the cooldown and the follow-ups
    state["r.Shadow.DistanceScale"] = 1.0
    advance(4000)
    check(last("targeted replay: r.Shadow.DistanceScale") ~= nil, "watchdog still catches drift after a failed read")

    -- 12. 单条命令失败：首轮仍算完成，后续触发仍只做漂移检查
    -- 12. One failed command: the first pass still counts as done and later triggers stay on drift checks
    local rawExec = kismet.ExecuteConsoleCommand
    kismet.ExecuteConsoleCommand = function(self, eng, cmd)
        if cmd:find("r.MaxAnisotropy ", 1, true) then error("mock command failure") end
        return rawExec(self, eng, cmd)
    end
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(900)
    check(last("Dispatched " .. (TOTAL - 1) .. "/" .. TOTAL .. " commands (ApplySettings#init #") ~= nil, "a failed command is reported and the pass completes")
    kismet.ExecuteConsoleCommand = rawExec
    advance(7000)
    mark = #logs
    levelCb(obj("Level /Game/Maps/AfterFailure.AfterFailure:PersistentLevel"))
    advance(900)
    check(count("Dispatched", mark) == 0, "after a failed command: a later level trigger only drift-checks")

    -- 13. 小数值目标：0.001 不应被当作目标 0.0002 已生效 / a tiny target is not matched by a nearby value
    advance(7000)   -- 过冷却与补刷 / past the cooldown and the follow-ups
    state["foliage.MinimumScreenSize"] = 0.001
    mark = #logs
    advance(4000)
    check(last("targeted replay: foliage.MinimumScreenSize") ~= nil, "small-value target: drift is detected (relative tolerance)")
    -- 14. 漂移结果过时即丢弃：收集之后、处理之前有新批次开始下发，不再定向重放
    -- 14. A stale drift result is dropped: no targeted replay when a batch started dispatching after the collection
    advance(16000)   -- 过冷却与漂移窗口 / past the cooldown and the drift window
    advance((2200 - vnow % 3000) % 3000)   -- 对齐到下一个看门狗 tick 前 800ms / 800 ms before the next watchdog tick
    state["r.SkeletalMeshLODBias"] = 1
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(800)   -- 同一毫秒：看门狗先收集到漂移，整批随后开始下发 / same ms: the watchdog collects drift, then a full pass starts
    check(last("drift result discarded") ~= nil, "stale drift result is discarded")
    check(count("Drift#targeted", mark) == 0, "no targeted replay for a stale drift result")

    -- 15. 定向重放没有真正下发（重试用尽）时，退回预先计入的漂移次数
    -- 15. Drift counts bumped for a replay are rolled back when the replay never dispatched
    advance(9000)   -- 等补刷执行完、过冷却 / let the follow-ups finish and leave the cooldown
    advance((3000 - vnow % 3000) % 3000)   -- 停在刚触发过看门狗 tick 的时刻 / stop right after a watchdog tick
    state["r.StaticMeshLODDistanceScale"] = 1
    mark = #logs
    -- 同一毫秒内：看门狗收集到漂移 → 游戏线程转为阻塞 → 定向重放只能排队
    -- Within one ms: the watchdog collects drift, the game thread starts blocking, the replay can only queue
    ExecuteWithDelay(3000, function() blockGameThread = true end)
    advance(3000)
    check(last("targeted replay: r.StaticMeshLODDistanceScale") ~= nil, "watchdog finds the drift and schedules a targeted replay")
    check(pendingGameThread ~= nil, "targeted replay stays queued while the game thread is blocked")
    kismet.IsValid = function() return false end
    blockGameThread = false
    if pendingGameThread then local f = pendingGameThread; pendingGameThread = nil; f() end
    mark = #logs
    advance(8000)
    check(last("Give up Drift#targeted: engine not ready after 40 retries") ~= nil, "replay that lost the engine objects retries, then gives up")
    check(last("drift count rolled back") ~= nil, "replay that never dispatched rolls its drift count back")
    -- 退回后再漂移仍按第 1 次计 / a later drift still counts as the first one
    kismet.IsValid = function() return true end
    state["r.StaticMeshLODDistanceScale"] = 1
    advance(3100)
    local replayLine = last("targeted replay: r.StaticMeshLODDistanceScale")
    check(replayLine ~= nil and replayLine:find("(2/3)", 1, true) == nil, "after the rollback the next drift is the first one: " .. tostring(replayLine))
    check(math.abs(state["r.StaticMeshLODDistanceScale"] - 1.5) < 1e-6, "that replay restores the value")
    state["r.StaticMeshLODDistanceScale"] = 1.5

    -- 16. 目标为 0 的条目以浮点读数为准：整型 0、浮点 0.3 不算生效
    -- 16. A zero target is judged by the float reading: int 0 with float 0.3 is not applied
    advance(7000)   -- 过冷却与补刷 / past the cooldown and the follow-ups
    gameOverride["r.MotionBlurQuality"] = 0.3
    mark = #logs
    hookCbs["/Script/Engine.GameUserSettings:ApplySettings"]()
    advance(900)
    check(last("[overridden] r.MotionBlurQuality expected 0, got int=0 float=0.3") ~= nil, "int 0 / float 0.3 on a zero target is reported as overridden")
    gameOverride["r.MotionBlurQuality"] = nil
    state["r.MotionBlurQuality"] = 0
    advance(7000)

    -- 17. REMOVE.gi 打开时只服务于 GI 的子参数不再下发；未知字段由自检报出
    -- 17. REMOVE.gi = true skips GI-only sub-parameters; the self-check reports an unknown entry field
    local function loadVariant(source, name)
        local lines = {}
        local savedPrint, savedNotify = print, NotifyOnNewObject
        print = function(s) lines[#lines + 1] = s end
        NotifyOnNewObject = function() end
        local ok, err = pcall(function() assert(load(source, name))() end)
        print, NotifyOnNewObject = savedPrint, savedNotify
        return ok and lines or nil, err
    end
    do
        local source = src:gsub("gi%s*=%s*false", "gi = true", 1)
        source = source:gsub("local DRY_RUN = %w+", "local DRY_RUN = true")
        local lines, err = loadVariant(source, "=main_gi.lua")
        check(lines ~= nil, "REMOVE.gi = true variant loads: " .. tostring(err))
        if lines then
            local total, giOnly = 0, 0
            for _, l in ipairs(lines) do
                if l:find("[DRY] ", 1, true) then
                    total = total + 1
                    if l:find("r.LumenScene.Radiosity.", 1, true) or l:find("TwoSidedFoliageBackfaceDiffuse", 1, true) then
                        giOnly = giOnly + 1
                    end
                end
            end
            check(total == TOTAL - 1, "REMOVE.gi = true: two GI switches added, three GI-only sub-parameters skipped (" .. total .. " commands)")
            check(giOnly == 0, "REMOVE.gi = true: no GI-only sub-parameters dispatched")
        end
    end
    do
        local source = src:gsub('cvar     = "r%.MaxAnisotropy",', 'cvar     = "r.MaxAnisotropy", followUp = true,', 1)
        local lines, err = loadVariant(source, "=main_field.lua")
        check(lines ~= nil and table.concat(lines, "\n", 1, #lines):find("unknown field 'followUp'", 1, true) ~= nil, "self-check reports an unknown entry field")
    end
else
    -- 7. 首轮整批排队未执行时不排补刷；补刷从整批执行完成的时刻起算
    -- 7. No follow-up while the first pass sits queued; follow-ups are timed from when the pass completed
    advance(7000)   -- 先让上一用例遗留的补刷执行完 / let the previous case's follow-ups finish first
    blockGameThread = true
    mark = #logs
    levelCb(obj("Level /Game/Maps/Next.Next:PersistentLevel"))
    advance(12900)
    check(count("Dispatched", mark) == 0 and count("Give up", mark) == 0, "queued first pass: no follow-up starts or gives up before the pass runs")
    blockGameThread = false
    if pendingGameThread then local f = pendingGameThread; pendingGameThread = nil; f() end
    mark = #logs
    advance(2499)
    check(count("Dispatched", mark) == 0, "follow-up waits for the first pass to finish (nothing before +2.5 s)")
    advance(1)
    check(last("Dispatched " .. FU .. "/" .. FU .. " commands (Level#followup1") ~= nil, "followup1 runs 2.5 s after the first pass completed")
    advance(3500)
    check(last("Dispatched " .. FU .. "/" .. FU .. " commands (Level#followup2") ~= nil, "followup2 runs 6 s after the first pass completed")
end

for i, l in ipairs(logs) do if l:find("Watchdog", 1, true) then out("  WD> " .. l) end end
out(("logs=%d cmds=%d %s"):format(#logs, #cmds, failed and "RESULT: FAILED" or "RESULT: ALL PASSED"))
