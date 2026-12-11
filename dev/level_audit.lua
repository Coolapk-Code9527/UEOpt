-- 档位审计：用 main.lua 自己的 resolveEntry / buildPlan 实算各档下发条数
-- Level audit: dispatch counts per LEVEL / REMOVE, computed by main.lua's own buildPlan.
-- 用法 / Usage: lua dev\level_audit.lua [Scripts\main.lua]

local path = arg[1] or "Scripts/main.lua"
local file = assert(io.open(path, "rb"))
local source = file:read("a")
file:close()

local function run(level, remove)
    local text = source:gsub("\r\n", "\n")
    local n1
    text, n1 = text:gsub("\nlocal LEVEL = %d+", "\nlocal LEVEL = " .. level, 1)
    assert(n1 == 1, "LEVEL line not found")
    local block = remove
        and string.format("local REMOVE = {\n    gi         = %s,\n    atmosphere = %s,\n    distortion = %s,\n}",
            tostring(remove.gi), tostring(remove.atmosphere), tostring(remove.distortion))
    if block then
        local n2
        text, n2 = text:gsub("\nlocal REMOVE = %b{}\n", "\n" .. block .. "\n", 1)
        assert(n2 == 1, "REMOVE block not found")
    end
    local env = setmetatable({}, { __index = _G })
    env.print = function() end
    env.ExecuteWithDelay = function() end
    env.ExecuteInGameThread = function() end
    env.ExecuteInGameThreadWithDelay = nil
    env.NotifyOnNewObject = function() end
    env.RegisterHook = function() end
    env.FindFirstOf = function() return nil end
    env.FindAllOf = function() return {} end
    env.require = function(name)
        if name == "UEHelpers" then
            return { GetKismetSystemLibrary = function() return nil end }
        end
        return {}
    end
    local chunk = assert(load(text .. "\nreturn { buildPlan = buildPlan, eachCVar = eachCVar, SECTIONS = SECTIONS }", "=main.lua", "t", env))
    local api = chunk()
    local plan = api.buildPlan(false)
    local followup = api.buildPlan(true)
    local own, fb2, fb1 = 0, 0, 0
    for _, item in ipairs(plan) do
        if item.source == "L" .. level then own = own + 1
        elseif item.source == "L2" then fb2 = fb2 + 1
        elseif item.source == "L1" then fb1 = fb1 + 1 end
    end
    return #plan, own, fb2, fb1, #followup
end

local function removeText(remove)
    local parts = {}
    for key, value in pairs(remove) do
        table.insert(parts, key .. "=" .. tostring(value))
    end
    table.sort(parts)
    return table.concat(parts, ",")
end
local variants = {
    { { gi = false, atmosphere = false, distortion = false } },
    { { gi = true, atmosphere = false, distortion = false } },
    { { gi = false, atmosphere = true, distortion = false } },
    { { gi = false, atmosphere = false, distortion = true } },
    { { gi = true, atmosphere = true, distortion = true } },
}
for _, variant in ipairs(variants) do
    local remove = variant[1]
    for level = 1, 3 do
        local total, own, fb2, fb1, followup = run(level, remove)
        print(string.format("REMOVE{%s}  LEVEL %d: %3d commands | own L%d %3d, fallback L2 %2d, L1 %d | followup %2d | fallback share %d%%",
            removeText(remove), level, total, level, own, fb2, fb1, followup, math.floor((fb2 + fb1) * 100 / math.max(total, 1))))
    end
end
