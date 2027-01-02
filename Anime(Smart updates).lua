-- Anime Fighting Simulator hub (built against placeVersion 63, "Dimension 2")
-- Single script: put it in the AutoExec folder and it starts by itself on every join / rejoin / server reset,
-- with Auto Quest ON. It does nothing in other games.
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local Http = game:GetService("HttpService")
local UIS = game:GetService("UserInputService")

if not game:IsLoaded() then game.Loaded:Wait() end
local env = getgenv()
-- autoexec runs in every game, so make sure this is Anime Fighting Simulator first
if not RS:WaitForChild("RSPackage", 20) or not RS:WaitForChild("TrainingZones", 20) then return end
if env.AFSHub then env.AFSHub.stop() end

local lp = Players.LocalPlayer
local Package = RS:WaitForChild("RSPackage")
local Events = Package:WaitForChild("Events")
local StatFunction = Events:WaitForChild("StatFunction")
local GeneralEvent = Events:WaitForChild("GeneralEvent")
local GeneralFunction = Events:WaitForChild("GeneralFunction")
local Zones = RS:WaitForChild("TrainingZones")
local PlayerData = require(RS:WaitForChild("Client"):WaitForChild("Game"):WaitForChild("Interface"):WaitForChild("PlayerDataClient"))
local Quests = require(Package.Modules.QuestModule).Quests
local Champions = require(Package.Modules.ChampionsData).Items
local StatsData = require(Package.Modules.StatsData)
local ShortNumber = require(Package.Modules.ShortNumber)
local MultiplierCap = select(2, pcall(function() return require(RS.Configs.Calculations).MultiplierCap end))
if type(MultiplierCap) ~= "number" then MultiplierCap = math.huge end
-- the game's own hotbar logic: selecting a key here is the same as pressing 1/2/3/4 in game
local StatModule = require(RS.Client.Game.Interface.StatModuleClient)
local SettingsModule = require(RS.Client.Game.Interface.SettingsModule)
local Hotkeys = lp:WaitForChild("PlayerGui"):WaitForChild("Main"):WaitForChild("Hotkeys")
while not (PlayerData.Data and PlayerData.Data.Stats) do task.wait(0.5) end

local Config = {
    scriptFile = "AFS_Hub.luau", -- optional copy in the workspace folder, only used to re-run after a dimension travel
    settingsFile = "AFS_Hub.json",
    autoQuestOnStart = true, -- Auto Quest is switched ON every time the script starts
    superQuestOnStart = true, -- Super Fast Train in Auto Quest is switched ON every time the script starts
    superTrainOnStart = true, -- Super Fast Train (selected stat) is switched ON every time the script starts
    smartUpgradeOnStart = true, -- set to true to switch Smart Auto Upgrade ON every time the script starts
    questChain = { "Boom", "Hermit" },
    -- Hermit seen in Dimension 2; Boom = Dimension 1 is an assumption
    giverPortal = { Boom = "Dimension 1", Hermit = "Dimension 2" },
    interval = { Strength = 0.65, Durability = 0.65, Chakra = 1.1, Sword = 0.65, Agility = 1.65, Speed = 1.65 },
    spamPeriod = 0.05, -- Force Spam: seconds between training calls, ignores the tuned period
    upgradeStats = { "Strength", "Durability", "Chakra" }, -- upgrade cost = multiplier * 100 (game UI code)
    -- from StatModuleClient.StatKeys (placeVersion 63); Speed has no hotkey
    hotkey = { Strength = "1", Durability = "2", Chakra = "3", Sword = "4", Agility = "5" },
}

local cfg = {
    stat = "Strength", autoTrain = false, smartTrain = false, smartChampion = false,
    returnAfterDeath = true, autoQuest = false, smartUpgrade = false, dimensionTravel = true, lastTravel = 0,
    superTrain = false, superQuest = false, forceSpam = false,
    finished = {}, -- quest givers whose last quest was handed in; saved so a rejoin doesn't repeat them
}
pcall(function()
    if isfile(Config.settingsFile) then
        for k, v in Http:JSONDecode(readfile(Config.settingsFile)) do
            if type(cfg[k]) == type(v) then cfg[k] = v end
        end
    end
end)
if Config.autoQuestOnStart then cfg.autoQuest = true end
if Config.smartUpgradeOnStart then cfg.smartUpgrade = true end
if Config.superQuestOnStart then cfg.superQuest = true end
if Config.superTrainOnStart then cfg.superTrain = true end
local function save()
    pcall(writefile, Config.settingsFile, Http:JSONEncode(cfg))
end

local running, status = true, "idle"
local conns = {}
local zoneFails, lastTeleport, blockedZone = 0, 0, {}
local talkFails, blockedGiver, lastTalk = {}, {}, 0
local lastSummon, lastAliveCF, respawnedAt = 0, nil, 0
local queued, weSelected = false, false
local activeStat = "Strength" -- stat being trained right now (quest or selected)

-- Super fast training engine. Measured on placeVersion 63: the server accepts about one training call per
-- 0.55s for Strength / Durability and about one per 0.85s for Chakra, and extra calls are refused (they do
-- not add anything). So the fastest possible is one call per cooldown. The loop schedules calls start to
-- start and tunes its own period: a refused call slows it down, a streak of accepted calls speeds it up.
local fastStat, fastStamp, fastLog = nil, 0, {}
local tuning = {}
local function tuner(stat)
    local t = tuning[stat]
    if not t then
        local chakra = stat == "Chakra"
        t = { period = chakra and 0.95 or 0.62, floor = chakra and 0.8 or 0.52, ceil = chakra and 1.6 or 1.2, streak = 0 }
        -- Speed / Agility have a longer server cooldown (about 1.6 s measured on placeVersion 63)
        if stat == "Speed" or stat == "Agility" then
            t = { period = 1.7, floor = 1.6, ceil = 2.2, streak = 0 }
        end
        tuning[stat] = t
    end
    return t
end
local function fastRate() -- accepted training calls per second over the last 10 seconds
    local now = os.clock()
    while fastLog[1] and now - fastLog[1] > 10 do table.remove(fastLog, 1) end
    return #fastLog / 10
end
-- The game's own auto-train loop (started by selecting a hotbar key) sends training calls too and competes for
-- the same server cooldown, so the fast mode switches it off while it runs and gives the setting back after.
local autoTrainBackup
local function releaseAutoTrain()
    if autoTrainBackup ~= nil then
        SettingsModule.AutoTrain = autoTrainBackup
        autoTrainBackup = nil
    end
end

local function parts()
    local c = lp.Character
    local h = c and c:FindFirstChildOfClass("Humanoid")
    local r = c and c:FindFirstChild("HumanoidRootPart")
    if h and r and h.Health > 0 then return h, r end
    return nil
end

local function statValue(name)
    local s = PlayerData.Data.Stats[name]
    return s and tonumber(s[1]) or 0
end

local function bestZone(stat, from)
    local have, best, bestDist = statValue(stat), nil, math.huge
    for _, z in Zones:GetChildren() do
        local pos = z:GetAttribute("Position")
        if z:GetAttribute("Stat") == stat and typeof(pos) == "Vector3" and (blockedZone[z] or 0) < os.clock() then
            local req = z:GetAttribute("Requires") or 0
            local ok = if stat == "Durability" then have > req else have >= req
            if ok then
                local mult, dist = z:GetAttribute("Multiply") or 1, (pos - from).Magnitude
                local bm = best and (best:GetAttribute("Multiply") or 1) or -1
                if mult > bm or (mult == bm and dist < bestDist) then
                    best, bestDist = z, dist
                end
            end
        end
    end
    return best
end

-- returns true when it is fine to train now
local function keepInZone(stat, root)
    local z = bestZone(stat, root.Position)
    if not z then return true, "no zone here" end
    local pos, reach = z:GetAttribute("Position"), z:GetAttribute("Reach") or 20
    local name = z:GetAttribute("AreaName") or z.Name
    if (root.Position - pos).Magnitude <= reach * 0.9 then
        zoneFails = 0
        return true, name
    end
    if os.clock() - lastTeleport < 4 then return false, "checking " .. name end
    if zoneFails >= 3 then
        blockedZone[z] = os.clock() + 120
        zoneFails = 0
        return false, "cannot stay in " .. name .. ", skipping it for 2 min"
    end
    zoneFails += 1
    lastTeleport = os.clock()
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = CFrame.new(pos + Vector3.new(0, 4, 0))
    return false, "teleported to " .. name
end

local function smartChampion(stat)
    if os.clock() - lastSummon < 8 then return end
    local data = PlayerData.Data
    local current = type(data.EquippedChampion) == "table" and tonumber(data.EquippedChampion[2]) or nil
    local function score(entry)
        local def = entry and (Champions[entry[1]] or Champions[tostring(entry[1])])
        local at = def and def.Abilities and def.Abilities.AutoTrainer
        return at and at[stat] or 0
    end
    local bestIndex, bestScore = current, current and score(data.Champions[current]) or 0
    for i, entry in data.Champions do
        if score(entry) > bestScore then bestIndex, bestScore = i, score(entry) end
    end
    -- SummonChamp toggles, so never call it for the champion already out
    if bestIndex and bestIndex ~= current then
        lastSummon = os.clock()
        GeneralFunction:InvokeServer("SummonChamp", tonumber(bestIndex))
    end
end

local function lastQuestId(giver)
    local last = 0
    for k in Quests[giver] or {} do last = math.max(last, tonumber(k) or 0) end
    return last
end

local function questState(giver)
    local list = Quests[giver]
    local entry = PlayerData.Data.Quests[giver]
    if not list then return "done" end
    if not entry then return "none" end
    local id = tonumber(entry[1]) or 1
    local def = list[tostring(id)]
    if not def then return "done" end
    if entry[3] == true then return "ready", nil, id end
    -- objectives strictly in the order the quest lists them
    local stats = def.Details.Stats
    -- Speed and Agility train alongside the others; the rest go one by one in the order the quest lists them
    local main, extra, sides = nil, nil, {}
    for k = 1, #stats do
        local stat = stats[k]
        -- use the game's own quest counter for every quest type (Stat quests count the gain since the quest
        -- started, Increment quests count training clicks); the raw stat value is NOT the quest progress
        local have = type(entry[2]) == "table" and tonumber(entry[2][k]) or 0
        local goal = def.Details.Goal[k]
        if have < goal then
            local text = string.format("step %d/%d %.3g/%.3g", k, #stats, have, goal)
            if stat == "Speed" or stat == "Agility" then
                table.insert(sides, { stat = stat, text = string.format("%s %.3g/%.3g", stat, have, goal) })
                extra = extra or { stat, text }
            elseif not main then
                main = { stat, text }
            end
        end
    end
    local pick = main or extra -- only Speed / Agility left: one of them is the main one
    if pick then return "train", pick[1], id, pick[2], sides end
    return "ready", nil, id
end

local function currentQuest()
    for i, giver in Config.questChain do
        local passed = false
        for j = i + 1, #Config.questChain do
            if PlayerData.Data.Quests[Config.questChain[j]] then passed = true end
        end
        if not passed and not cfg.finished[giver] and (blockedGiver[giver] or 0) < os.clock() then
            local state, stat, id, progress, sides = questState(giver)
            if state ~= "done" then return giver, state, stat, id, progress, sides end
        end
    end
    return nil
end

local function clickNear(box, root)
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = box.CFrame * CFrame.new(0, 2, -6)
    task.wait(1)
    local detector = box:FindFirstChildOfClass("ClickDetector")
    if detector and running then fireclickdetector(detector) return true end
    return false
end

local function travel(giver, root)
    local portalName = Config.giverPortal[giver]
    local folder = workspace:FindFirstChild("DimensionPortal")
    local portal = portalName and folder and folder:FindFirstChild(portalName)
    if not portal then
        blockedGiver[giver] = os.clock() + 300
        return giver .. " not found here and no portal to it"
    end
    if not cfg.dimensionTravel then return "go to " .. portalName .. " for " .. giver end
    if os.time() - cfg.lastTravel < 180 then return "waiting before travelling again" end
    cfg.lastTravel = os.time()
    save()
    -- autoexec normally starts the script again in the new server; this is only a backup when a workspace copy exists
    if not queued and queue_on_teleport and isfile(Config.scriptFile) then
        queued = true
        queue_on_teleport(string.format("loadstring(readfile(%q))()", Config.scriptFile))
    end
    clickNear(portal.ClickBox, root)
    return "travelling to " .. portalName
end

local function talk(giver, root)
    if os.clock() - lastTalk < 5 then return "waiting to talk to " .. giver end
    local npcs = workspace:FindFirstChild("NPCs")
    local npc = npcs and npcs:FindFirstChild(giver)
    local box = npc and npc:FindFirstChild("ClickBox")
    if not box then return travel(giver, root) end
    local function snapshot()
        local e = PlayerData.Data.Quests[giver]
        return e and (tostring(e[1]) .. tostring(e[3])) or "none"
    end
    local before = snapshot()
    local e0 = PlayerData.Data.Quests[giver]
    local wasFinal = e0 ~= nil and e0[3] == true and tonumber(e0[1]) == lastQuestId(giver)
    lastTalk = os.clock()
    if not clickNear(box, root) then return "no click detector on " .. giver end
    task.wait(2.5)
    lastTeleport, zoneFails = 0, 0
    if snapshot() ~= before then
        if wasFinal then
            cfg.finished[giver] = true -- last quest of this giver handed in, move on to the next giver
            save()
        end
        talkFails[giver] = 0
        return giver .. " quest updated"
    end
    talkFails[giver] = (talkFails[giver] or 0) + 1
    if talkFails[giver] >= 3 then
        talkFails[giver] = 0
        blockedGiver[giver] = os.clock() + 300
        return giver .. " gave no change 3 times, skipping 5 min"
    end
    return "talked to " .. giver .. ", no change yet"
end

-- Selects the stat's hotbar key (1 Strength, 2 Durability, 3 Chakra, 4 Sword) through the game's own
-- StatModuleClient, exactly like pressing the key. SelectKey TOGGLES, so it is only called when the
-- wanted key is not already selected. Key 4 also sends the sword-out event by itself.
local function ensureKey(stat)
    if not StatModule.Loaded then return false end
    local current = StatModule.SelectedKey
    local name = Config.hotkey[stat]
    local button = name and Hotkeys:FindFirstChild(name)
    if not button then
        -- stat without a hotkey (Speed): make sure no key is holding the character still
        if current then
            StatModule.SelectKey(current)
            task.wait(0.3)
        end
        return true
    end
    if current == button then return true end
    StatModule.SelectKey(button)
    weSelected = true
    task.wait(0.3) -- SelectKey ignores calls for 0.2s after a call
    return StatModule.SelectedKey == button
end

local sideStats, sideStamp = {}, 0 -- quest stats trained in parallel with the main one

local function step()
    sideStats = {}
    local _, root = parts()
    if not root then status = "dead, waiting for respawn" return 1 end
    if os.clock() - respawnedAt < 2 then return 0.5 end

    local quest = cfg.autoQuest
    local train = cfg.autoTrain or cfg.smartTrain or cfg.superTrain or quest
    local questTraining = false
    local stat, prefix = cfg.stat, ""
    if quest then
        local giver, state, need, id, progress, sides = currentQuest()
        if giver and state == "train" then
            stat, prefix = need, giver .. " #" .. id .. " " .. progress .. " | "
            questTraining = true
            for _, side in sides do
                if side.stat ~= need then
                    table.insert(sideStats, side.stat)
                    prefix ..= "+ " .. side.text .. " | "
                end
            end
            sideStamp = os.clock()
        elseif giver then
            status = talk(giver, root)
            if not status:find("^waiting") and not status:find("^go to") then return 0.5 end
            prefix = status .. " | "
        else
            prefix = "no main quest available | "
        end
    end

    local fastMode = cfg.superTrain or (questTraining and cfg.superQuest)
    activeStat = stat
    if cfg.smartChampion or quest or fastMode then smartChampion(stat) end

    local place = ""
    if cfg.smartTrain or quest or fastMode then
        local ready, name = keepInZone(stat, root)
        place = " @ " .. name
        if not ready then status = prefix .. name return 0.5 end
    end

    if not train then status = prefix .. "idle" .. place return 0.5 end
    if not ensureKey(stat) then status = prefix .. "selecting " .. stat .. " key" return 0.5 end
    if fastMode then
        if autoTrainBackup == nil and SettingsModule.AutoTrain ~= false then
            autoTrainBackup = SettingsModule.AutoTrain
            SettingsModule.AutoTrain = false
        end
        -- the fast loop below does the training calls, this pass only keeps zone, key and target in place
        fastStat, fastStamp = stat, os.clock()
        status = string.format("%sSUPER %s%s (%.3g) %.2f/s", prefix, stat, place, statValue(stat), fastRate())
        return 0.4
    end
    fastStat = nil
    releaseAutoTrain()
    local before = statValue(stat)
    StatFunction:InvokeServer("Stat", stat)
    status = string.format("%strain %s%s (%.3g)", prefix, stat, place, math.max(before, statValue(stat)))
    return Config.interval[stat]
end

local function abr(n)
    local ok, s = pcall(ShortNumber.abr, n)
    return ok and tostring(s) or string.format("%.3g", n)
end

local function refreshStatUI(stat, currency)
    -- the game's own upgrade button updates these labels; mirror that so the menu shows the new values
    pcall(function()
        local frames = lp.PlayerGui.Main.Category.Frames
        local row = frames.Stats.Container.Stats[stat]
        local mult = PlayerData.Data.Stats[stat][2]
        row.Current.Multiplier.Text = "x" .. abr(mult)
        row.Upgrade.Text = "Upgrade [" .. abr(mult * 100) .. " " .. currency .. "]"
        frames.Stats.Container.PlayerDetails[currency].TextLabel.Text = abr(PlayerData.Data[currency])
    end)
end

-- Smart upgrade: Strength, Durability and Chakra always keep the same multiplier. The stat with the LOWEST
-- multiplier is upgraded next, so none gets a second upgrade until all three reached the same multiplier.
-- When all three are equal, the stat being trained right now goes first, then Strength, Durability, Chakra.
-- Returns status text and seconds to wait.
local function upgradeOnce()
    local data = PlayerData.Data
    local lowest = math.huge
    for _, s in Config.upgradeStats do
        local m = data.Stats[s] and tonumber(data.Stats[s][2])
        if not m then return "waiting for " .. s .. " data", 2 end
        lowest = math.min(lowest, m)
    end
    local order = {}
    if table.find(Config.upgradeStats, activeStat) then table.insert(order, activeStat) end
    for _, s in Config.upgradeStats do
        if s ~= activeStat then table.insert(order, s) end
    end
    local pick
    for _, s in order do
        if tonumber(data.Stats[s][2]) <= lowest then pick = s break end
    end
    local mult = tonumber(data.Stats[pick][2])
    if mult >= MultiplierCap then return "max multiplier reached", 10 end
    local currency = StatsData[
