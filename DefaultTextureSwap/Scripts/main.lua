--[[
    DefaultTextureSwap by Cielesis
    swaps the sticker decal textures for a user provided png, and equips
    F1_S01 instead of F1_S11 when the save is fresh.
--]]

local ueHelpersOk, UEHelpers = pcall(require, "UEHelpers")
if not ueHelpersOk then UEHelpers = nil end

local Config = {
    PngPath = "./ue4ss/Mods/DefaultTextureSwap/custom.png",

    -- only swap when the game is about to draw one of these, otherwise
    -- every other sticker and the train previews get hit too.
    -- S11 stays out on purpose: it's the decal every train starts with, so
    -- painting over it would hit previews and every other train. fresh
    -- saves get moved off it by the decal swap below instead
    TargetTextures = {
        "Sticker_F1_S01",
    },
    TargetParameter = "Texture",

    -- prints every sticker texture going through SetTextureParameterValue
    -- with its parameter name, use it to find the ones that don't swap
    DebugTextures = false,

    -- prints every time the custom texture actually gets (re)imported from
    -- disk, with a running count, its object address, and time since the
    -- last import. used to check whether GetCustomTexture reimports more
    -- often than once per train swap, ie. whether old textures are piling
    -- up faster than the engine collects them
    DebugTextureCache = true,

    -- fresh save equips F1_S11 by default, we want F1_S01
    DecalToReplace   = "F1_S11",
    DecalReplacement = "F1_S01",
    ApplyDecalPath   = "/Game/Denshattack/Blueprints/Core/BP_TrainCharacter.BP_TrainCharacter_C:ApplyDecal",

    -- 2 levels or less in the save means the run just started
    SaveGameClass    = "Densha_SaveGame_C",
    LevelsProperty   = "Levels",
    NewSaveMaxLevels = 2,

    -- FindFirstOf hands back whichever save object is first in the object
    -- array, which is the previous one until the old save is collected.
    -- the game instance points at the current one, that's the truth
    GameInstanceClass  = "GameInstance_Denshattack_C",
    GameInstancePath   = "/Game/Blueprints/GameInstance_Denshattack.GameInstance_Denshattack_C",
    LocalSaveProperty  = "LocalSave",
    LocalSaveOffset    = 0x310,

    -- one single function handles both cases, the slash is really in the
    -- function name so this whole string has to be passed through as-is
    SaveFunctionPath = "/Game/Blueprints/GameInstance_Denshattack.GameInstance_Denshattack_C:Create/LoadSaveGame",

    -- the save function starts, then LocalSave is swapped some frames
    -- later. we wait for that swap before reading anything, then wait for
    -- the same level count a few times in a row
    PollInterval    = 100,
    PollStableReads = 3,
    PollMaxReads    = 100,

    -- anything waiting on the save state gives up after this and falls
    -- back to a plain read, so it has to outlast the poll window above
    ResolveTimeout = 12000,

    -- ImportFileAsTexture2D needs a player context, which doesn't exist
    -- for the first few seconds. how long we keep looking for one
    WarmUpInterval = 2000,
    WarmUpMaxTries = 30,
}

-- ============================================================
-- custom texture
-- ============================================================
local LoadedTexture = nil
local is_mod_disabled = false

-- diagnostics only, see Config.DebugTextureCache
local textureImportCount = 0
local lastImportClock    = nil

-- defined further down, it needs the save state (waiters, saveGen)
local DisableMod

local function GetCustomTexture()
    if (LoadedTexture and LoadedTexture:IsValid()) or is_mod_disabled then
        return LoadedTexture
    end

    local KRL = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    if not KRL or not KRL:IsValid() then return nil end

    local ctx = nil
    if UEHelpers then
        local ok, p = pcall(UEHelpers.GetPlayer)
        if ok then ctx = p end
    end
    if not ctx or not ctx:IsValid() then ctx = FindFirstOf("PlayerController") end
    if not ctx or not ctx:IsValid() then return nil end

    local ok, tex = pcall(function()
        return KRL:ImportFileAsTexture2D(ctx, Config.PngPath)
    end)
    if not ok or not tex or not tex:IsValid() then
        DisableMod("png missing or unreadable: " .. Config.PngPath)
        return nil
    end

    -- cached, otherwise we'd build a new transient texture on every call.
    -- it's transient so it dies with the level and gets rebuilt after
    LoadedTexture = tex
    print("[TextureSwap] png loaded\n")

    if Config.DebugTextureCache then
        textureImportCount = textureImportCount + 1

        local now = os.clock()
        local sinceLast = "n/a"
        if lastImportClock then
            sinceLast = string.format("%.1fs", now - lastImportClock)
        end
        lastImportClock = now

        local addr = nil
        pcall(function() addr = tex:GetAddress() end)

        print(string.format(
            "[TextureSwap][diag] reimport #%d addr=%s since_last=%s\n",
            textureImportCount, tostring(addr), sinceLast))
    end

    return LoadedTexture
end

-- ============================================================
-- fresh save state
-- ============================================================
local saveChecked = false
local saveIsFresh = false
local waiters     = {}

-- bumped every time the save function starts, so a poll left over from a
-- previous run can't come back and overwrite the current state
local saveGen = 0

-- shuts everything down: no texture swap, no decal swap, no polling.
-- callbacks already queued are released with fresh=false, otherwise the
-- swapPending flags set by ApplyDecal would stay stuck forever
DisableMod = function(reason)
    if is_mod_disabled then return end
    is_mod_disabled = true
    LoadedTexture   = nil

    -- frozen state: anything asking about the save gets "not fresh"
    saveChecked = true
    saveIsFresh = false
    saveGen     = saveGen + 1   -- invalidates any poll still in flight

    print("[TextureSwap] mod disabled: " .. tostring(reason) .. "\n")

    local queued = waiters
    waiters = {}
    for _, cb in ipairs(queued) do pcall(cb, false) end
end

-- LocalSave isn't always exposed by name depending on the build, so if
-- reading it fails we re-declare it from its offset and try again
local customPropDone = false

local function EnsureLocalSaveProperty()
    if customPropDone or is_mod_disabled then return end
    customPropDone = true

    local ok, err = pcall(function()
        RegisterCustomProperty({
            ["Name"]          = Config.LocalSaveProperty,
            ["Type"]          = PropertyTypes.ObjectProperty,
            ["BelongsToClass"] = Config.GameInstancePath,
            ["OffsetInternal"] = Config.LocalSaveOffset,
        })
    end)

    if ok then
        print("[TextureSwap] registered LocalSave from its offset\n")
    else
        print("[TextureSwap] couldn't register LocalSave: " .. tostring(err) .. "\n")
    end
end

local function ReadLocalSave()
    if is_mod_disabled then return end
    local gi = FindFirstOf(Config.GameInstanceClass)
    if not gi or not gi:IsValid() then return nil end

    local sg = nil
    pcall(function() sg = gi[Config.LocalSaveProperty] end)
    if sg and sg:IsValid() then return sg end

    EnsureLocalSaveProperty()
    pcall(function() sg = gi[Config.LocalSaveProperty] end)
    if sg and sg:IsValid() then return sg end

    return nil
end

-- the game instance points at the save currently in use. FindFirstOf is
-- only a fallback: it returns the previous save until that one is
-- collected, which put every check one load behind
local function GetSaveObject()
    if is_mod_disabled then return nil end

    local sg = ReadLocalSave()
    if sg then return sg end

    sg = FindFirstOf(Config.SaveGameClass)
    if not sg or not sg:IsValid() then return nil end
    return sg
end

-- the pointer is swapped a moment after the function starts, so the
-- address is what tells us the new save has landed
local function SaveAddress(sg)
    if not sg then return nil end
    local addr = nil
    pcall(function() addr = sg:GetAddress() end)
    return addr
end

local function CountLevels(sg)
    if not sg or not sg:IsValid() then return nil end

    local levels = nil
    pcall(function() levels = sg[Config.LevelsProperty] end)
    if levels == nil then return nil end

    local n = nil
    pcall(function() n = levels:GetArrayNum() end)
    if type(n) ~= "number" then pcall(function() n = #levels end) end
    if type(n) ~= "number" then return nil end

    return n
end

-- everything queued up while the save was still resolving runs here
local function SetSaveState(fresh, why)
    saveIsFresh = fresh
    saveChecked = true
    print(string.format("[TextureSwap] fresh save=%s (%s)\n", tostring(fresh), why))

    local queued = waiters
    waiters = {}
    for _, cb in ipairs(queued) do pcall(cb, saveIsFresh) end
end

-- fallback for when the mod gets (re)loaded after the save was already
-- resolved, so the hook below never fired for this session
local function ResolveFromWorld()
    local n = CountLevels(GetSaveObject())
    if n == nil then return false end

    SetSaveState(n <= Config.NewSaveMaxLevels, string.format("scan, levels=%d", n))
    return true
end

-- callbacks run either immediately or once the save state is resolved.
-- they can also fire from inside a hook, so anything calling back into
-- the game has to get itself off the hook stack first.
local timeoutGen = -1

local function WhenSaveResolved(cb)
    -- mod is off: answer right away instead of queueing waiters nothing
    -- would ever come along to drain
    if is_mod_disabled then
        cb(false)
        return
    end

    if saveChecked then
        cb(saveIsFresh)
        return
    end

    waiters[#waiters + 1] = cb

    -- the game re-applies the default decal a lot, and every one of those
    -- lands here. one fallback timer per save transition is enough
    if timeoutGen == saveGen then return end
    timeoutGen = saveGen

    local gen = saveGen
    ExecuteWithDelay(Config.ResolveTimeout, function()
        ExecuteInGameThread(function()
            if is_mod_disabled then return end
            if saveChecked or gen ~= saveGen then return end
            if not ResolveFromWorld() then
                SetSaveState(false, "timed out, leaving the default decal")
            end
        end)
    end)
end

-- ============================================================
-- texture swap
--
-- this hook fires for every material in the game, so it runs on a hot
-- path. three things matter here: bail on the parameter name before
-- touching the texture, never build a closure per call (pcall takes the
-- function and its args directly), and compare short names instead of
-- full object paths, which are built by string concatenation every time
-- ============================================================

-- exact short names, so matching is a table lookup instead of a substring
-- scan over a list. if two different assets ever share one of these names
-- this is where it'd bite, turn DebugTextures on to see the full paths
local TargetSet = {}
for _, name in ipairs(Config.TargetTextures) do
    TargetSet[name] = true
end

-- defined once and reused, so the hook allocates nothing per call
local function ReadParamRaw(p)
    return p:get()
end

local function ReadParamName(p)
    local fn = p:get()
    return fn and fn:ToString() or nil
end

local function ReadTextureName(v)
    local t = v:get()
    if not t or not t:IsValid() then return nil end
    return t:GetFName():ToString()
end

local function ReadTexturePath(v)
    local t = v:get()
    if not t or not t:IsValid() then return nil end
    return t:GetFullName()
end

local function SetTexture(v, tex)
    v:set(tex)
end

-- FName comparison indices are integers, so if the build exposes them we
-- skip building a Lua string for the parameter name on every single call
local paramIndex  = nil
local probedIndex = false

local function ParameterMatches(ParameterName)
    if not probedIndex then
        probedIndex = true
        local ok, idx = pcall(function()
            return FName(Config.TargetParameter):GetComparisonIndex()
        end)
        if ok and type(idx) == "number" then paramIndex = idx end
    end

    if paramIndex then
        local ok, fn = pcall(ReadParamRaw, ParameterName)
        if ok and fn then
            local ok2, idx = pcall(fn.GetComparisonIndex, fn)
            if ok2 and type(idx) == "number" then return idx == paramIndex end
        end
    end

    local ok, pname = pcall(ReadParamName, ParameterName)
    return ok and pname == Config.TargetParameter
end

RegisterHook("/Script/Engine.MaterialInstanceDynamic:SetTextureParameterValue",
function(Context, ParameterName, Value)
    -- a registered hook can't be removed from Lua, so the shutdown is a
    -- boolean test right here. it short circuits everything below
    if is_mod_disabled then return end

    if Config.DebugTextures then
        local okd, path = pcall(ReadTexturePath, Value)
        if okd and path and string.find(path, "Sticker", 1, true) then
            local _, pname = pcall(ReadParamName, ParameterName)
            print(string.format("[TextureSwap] param=%s texture=%s\n",
                tostring(pname), path))
        end
    end

    -- cheapest test first, this rejects almost every call
    if not ParameterMatches(ParameterName) then return end

    local ok, tname = pcall(ReadTextureName, Value)
    if not ok or not tname or not TargetSet[tname] then return end

    local tex = GetCustomTexture()
    if tex then pcall(SetTexture, Value, tex) end
end)

-- ============================================================
-- save game hook
-- ============================================================
local pollLast     = nil
local pollStable   = 0
local beforeAddr   = nil
local beforeLevels = nil
local beforeFresh  = false
local beforeKnown  = false

-- two phases, and the first one is the whole point: LocalSave still points
-- at the previous save for a moment after the function starts. reading it
-- during that window is what put every check one load behind, so nothing
-- is read until the save we had before is gone.
-- then Levels itself needs a moment, hence the stability count: a load
-- goes nil -> nil -> 96, and "not there yet" looks just like "empty".
local function PollSave(gen, attempt)
    if is_mod_disabled then return end
    if gen ~= saveGen or saveChecked then return end

    local sg   = GetSaveObject()
    local addr = SaveAddress(sg)
    local n    = CountLevels(sg)

    local changed = (addr ~= nil)
        and ((addr ~= beforeAddr) or (n ~= nil and n ~= beforeLevels))

    if not changed then
        -- still the old save, or nothing at all yet
        if attempt >= Config.PollMaxReads then
            if beforeKnown then
                -- the call didn't touch the save, so the state we already
                -- had is still the right one
                SetSaveState(beforeFresh, "save never changed, keeping previous state")
            elseif n ~= nil then
                SetSaveState(n <= Config.NewSaveMaxLevels,
                    string.format("poll gave up, levels=%d", n))
            else
                SetSaveState(true, "poll found no save object")
            end
            return
        end

        ExecuteWithDelay(Config.PollInterval, function()
            ExecuteInGameThread(function() PollSave(gen, attempt + 1) end)
        end)
        return
    end

    -- new save in place, now wait for its contents to settle
    if n ~= nil and n == pollLast then
        pollStable = pollStable + 1
    else
        pollStable = (n ~= nil) and 1 or 0
    end
    pollLast = n

    if n ~= nil and pollStable >= Config.PollStableReads then
        SetSaveState(n <= Config.NewSaveMaxLevels,
            string.format("polled, levels=%d", n))
        return
    end

    if attempt >= Config.PollMaxReads then
        if n ~= nil then
            SetSaveState(n <= Config.NewSaveMaxLevels,
                string.format("poll gave up, levels=%d", n))
        else
            SetSaveState(true, "new save has no readable levels")
        end
        return
    end

    ExecuteWithDelay(Config.PollInterval, function()
        ExecuteInGameThread(function() PollSave(gen, attempt + 1) end)
    end)
end

local function StartPoll()
    if is_mod_disabled then return end

    saveGen    = saveGen + 1
    pollLast   = nil
    pollStable = 0

    -- snapshot of the save that was live before this call, so we can tell
    -- when the game has actually moved off it
    local sg     = GetSaveObject()
    beforeAddr   = SaveAddress(sg)
    beforeLevels = CountLevels(sg)
    beforeFresh  = saveIsFresh
    beforeKnown  = saveChecked

    local gen = saveGen
    ExecuteWithDelay(Config.PollInterval, function()
        ExecuteInGameThread(function() PollSave(gen, 1) end)
    end)
end

local saveHookDone = false

local function RegisterSaveHook()
    if saveHookDone then return true end

    -- RegisterHook resolves the string the same way, so this tells us
    -- whether the path is wrong or the class just isn't loaded yet
    local fn = StaticFindObject(Config.SaveFunctionPath)
    if not fn or not fn:IsValid() then return false end

    local ok, err = pcall(function()
        RegisterHook(Config.SaveFunctionPath,
            function()
                -- without this guard a load would clear saveChecked and
                -- kick the whole save machinery back into motion
                if is_mod_disabled then return end

                -- whatever we knew is stale, hold anyone asking and start
                -- watching for the new save data
                saveChecked = false
                print("[TextureSwap] Create/LoadSaveGame started\n")
                StartPoll()
            end,
            function()
                -- script hooks don't always call this one, it's just a
                -- shortcut when it does fire
                if is_mod_disabled then return end
                if saveChecked then return end
                local n = CountLevels(GetSaveObject())
                if n ~= nil then
                    SetSaveState(n <= Config.NewSaveMaxLevels,
                        string.format("Create/LoadSaveGame done, levels=%d", n))
                end
            end)
    end)

    if ok then
        saveHookDone = true
        print("[TextureSwap] hooked Create/LoadSaveGame\n")
    else
        print("[TextureSwap] hook failed: " .. tostring(err) .. "\n")
    end
    return ok
end

-- ============================================================
-- default decal swap
-- ============================================================
local hookDone = false

-- one pending flag per train instead of a global one: the game applies the
-- default decal on every reload, and two trains shouldn't block each other
local swapPending = {}

local function RegisterApplyDecalHook()
    if hookDone then return true end

    local ok, err = pcall(function()
        RegisterHook(Config.ApplyDecalPath, function(Context, Decal)
            -- with no png there's nothing to draw on S01, so the default
            -- decal stays where it is
            if is_mod_disabled then return end

            local name = nil
            pcall(function()
                local raw = Decal:get()
                name = raw and raw:ToString() or nil
            end)
            if name ~= Config.DecalToReplace then return end

            local obj = nil
            pcall(function() obj = Context:get() end)
            if not obj or not obj:IsValid() then return end

            local key = nil
            pcall(function() key = obj:GetAddress() end)
            if not key then return end

            -- only skips the spam inside the delay window below, the swap
            -- itself runs again on every reload as long as we're fresh
            if swapPending[key] then return end
            swapPending[key] = true

            WhenSaveResolved(function(fresh)
                if not fresh or is_mod_disabled then
                    swapPending[key] = nil
                    return
                end

                -- calling ApplyDecal straight from a hook re-enters
                -- ProcessEvent while it's still running and hard freezes
                -- the game, so it goes out of the hook stack
                ExecuteWithDelay(50, function()
                    ExecuteInGameThread(function()
                        -- the png can fail during these 50ms, checked again
                        if not is_mod_disabled and obj and obj:IsValid() then
                            pcall(function()
                                obj:ApplyDecal(FName(Config.DecalReplacement))
                            end)
                            print("[TextureSwap] swapped default decal\n")
                        end
                        swapPending[key] = nil
                    end)
                end)
            end)
        end)
    end)

    if ok then hookDone = true end
    return ok, err
end

-- neither blueprint class is loaded yet when the mod starts
local function TryHook(attempt)
    if is_mod_disabled then return end
    attempt = attempt or 1

    local saveOk  = RegisterSaveHook()
    local decalOk = RegisterApplyDecalHook()
    if saveOk and decalOk then return end

    if attempt >= 20 then
        if not saveOk then
            print("[TextureSwap] couldn't hook Create/LoadSaveGame, falling back to a scan\n")
        end
        if not decalOk then
            print("[TextureSwap] couldn't hook ApplyDecal\n")
        end
        return
    end

    ExecuteWithDelay(2000, function()
        ExecuteInGameThread(function() TryHook(attempt + 1) end)
    end)
end

-- ============================================================
-- warm up
--
-- the png used to be loaded on the first sticker that matched, so a bad
-- path only surfaced long after the decal swap had run. loading it as
-- soon as a PlayerController exists means either it works, or DisableMod
-- fires before ApplyDecal ever gets going
-- ============================================================
local function WarmUpTexture(attempt)
    if is_mod_disabled or (LoadedTexture and LoadedTexture:IsValid()) then return end
    attempt = attempt or 1

    GetCustomTexture()
    if is_mod_disabled or LoadedTexture then return end

    -- still no player context, the texture hook will retry on its own
    -- once a sticker comes through
    if attempt >= Config.WarmUpMaxTries then return end

    ExecuteWithDelay(Config.WarmUpInterval, function()
        ExecuteInGameThread(function() WarmUpTexture(attempt + 1) end)
    end)
end

ExecuteWithDelay(Config.WarmUpInterval, function()
    ExecuteInGameThread(function() WarmUpTexture(1) end)
end)

TryHook(1)

-- ============================================================
-- console
-- ============================================================

-- forces the save check to run again, for when you load another save
-- without restarting the game
RegisterConsoleCommandHandler("resetsave", function()
    if is_mod_disabled then
        print("[TextureSwap] mod is disabled, reset ignored (see reloadpng)\n")
        return true
    end

    saveChecked = false
    saveIsFresh = false
    waiters     = {}
    saveGen     = saveGen + 1
    print("[TextureSwap] save check reset\n")
    return true
end)

-- brings the mod back after fixing the path or dropping the png in
RegisterConsoleCommandHandler("reloadpng", function()
    is_mod_disabled = false
    LoadedTexture   = nil
    saveChecked     = false
    saveIsFresh     = false
    waiters         = {}
    swapPending     = {}
    saveGen         = saveGen + 1
    print("[TextureSwap] reloading png\n")

    ExecuteInGameThread(function()
        WarmUpTexture(1)
        TryHook(1)
    end)
    return true
end)