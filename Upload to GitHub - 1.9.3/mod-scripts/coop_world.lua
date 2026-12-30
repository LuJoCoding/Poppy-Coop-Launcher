--[[
  PoppyCoop world sync (v0.4)
  ---------------------------
  1. Activations: the quest system drives doors/puzzles/streaming through a shared set of
     interface functions (DoorOpen, ElectricalInterface, GrabButton, ...). We hook those on every
     class that has them; when one fires locally we broadcast it WITH ITS ARGUMENTS, and peers
     call the same function on the same level-placed actor.
  2. Pickups: "On Interact" on a level actor that then disappears = picked up -> removed for everyone.
  3. Inventory: the player's inventory functions (add/remove item) are replicated with their
     arguments, so everyone shares one team inventory.
  4. Hands: gaining a GrabPack hand gives it to everyone.
  5. Levels: streaming slots are kept in sync (union of what every player's game wants).
  6. Ledger: applied events are remembered; re-applied when a level reloads; sent to late joiners.

  IMPORTANT (UE4SS 3.0.1): every error raised from UE4SS's C++ side leaks Lua C-stack, even inside
  pcall, and after a few hundred the mod dies with "C stack overflow". So this file checks validity
  and argument counts BEFORE calling into the engine instead of relying on pcall.
]]
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
local Coop, Net, Game, Config, log, valid, try = P.Coop, P.Net, P.Game, P.Config, P.log, P.valid, P.try
-- 1.8.8: every member name built at run time (event / function names from the network, names read from the engine)
-- goes through nm() before it is used on an engine object: UE4SS keeps a pointer into the Lua string in its name
-- cache, a freed name crashed the game later (CH2 UE4SS+0x44c12b, see main.lua SafeUE.nm). (no new local here:
-- a field of P, coop_world.lua is at Lua's 200-locals limit)
P.nm = P.nm or function(s) return s end

local SYNC_ACT = Config.sync_activations ~= false
-- Chapter 1 roll-up doors (EventRaiseLowerDoors_C: behind hand scanners, two-hand pads, power room). They are
-- opened by many different pads/levers whose own "force" functions don't move the door in the other games,
-- so the door's own DoorOpen is shared as "Force Door Open" (REMAP) and applied with a guard (apply)
P.RaiseDoor = { state = {}, remote = {}, at = 0, CLASS = "EventRaiseLowerDoors_C", FN = "Force Door Open" }
-- Chapter 1 hand scanners (LeftHandAccessPad_C): putting the hand on / taking it off is shared live, so the
-- other games run the same scan (charge bar, sound) and open the same doors. What a replayed scan does
-- afterwards (Activate Blueprints, the doors' DoorOpen) is not sent back for ECHO s.
P.Pad = { CLASS = "LeftHandAccessPad_C", LIVE = { ["Activate With Hand"] = true, ["Deactivate With Hand"] = true },
    remote_at = -100, ECHO = 8, done = {} }     -- done: path -> completed (the game repeats Activate Blueprints every second)
-- "New Game" pressed in the main menu: for FRESH_SECS this game starts from the beginning, even if a friend
-- is further. The friend's catch-up batch on joining (their open doors, hands, items: "lbeg" .. "lend") and
-- their checkpoint are dropped then; what they do live from now on still comes through.
P.Fresh = { untilT = -1, SECS = 120, batch = {}, hooked = false,
    FN = ":BndEvt__UI_MainMenu_NewGameButton_K2Node_ComponentBoundEvent_1_OnPressed__DelegateSignature",
    -- Load Game: the player asked to continue -> after the load they are brought to a friend who is further
    -- (main.lua; only on this button - nothing automatic, speedrun rules)
    FN_LOAD = ":BndEvt__UI_MainMenu_LoadGameButton_K2Node_ComponentBoundEvent_0_OnPressed__DelegateSignature" }
P.fresh = function() return os.clock() < P.Fresh.untilT end
P.old_progress = function(from) return P.Fresh.batch[from] and P.fresh() end   -- drop this catch-up event?
P.NewGameReset = {}      -- functions run on New Game (other modules forget what they remembered)
P.LevelsChanged = {}     -- functions run when a streamed area loaded / unloaded (other modules drop cached parts)
-- Quiet time: while the game tears levels down (dying -> reload, teleport, a streamed area being unloaded)
-- the hooked Blueprint functions still fire on half-destroyed actors. Reading their params / calling functions
-- on them from the hook (GetParentActor...) crashed the game inside UE4SS (crash reports 1.6.3: CH2 after a
-- death, a teleport, a level release). Then the hooks do nothing and friends' events wait (Pending).
P.Quiet = { untilT = -1, load = false, MAX_DEATH = 60, AFTER_LOAD = 3, RELEASE = 4 }
P.hush = function(secs) P.Quiet.untilT = math.max(P.Quiet.untilT, os.clock() + secs) end
P.quiet = function() return P.Quiet.load or os.clock() < P.Quiet.untilT end
-- level lists of every streaming volume, by address, read while nothing is loading (see "Load Levels" hook)
P.VolLists = {}
P.VolNeedScan = true
-- a level slot's object, looked up fresh by its path (never a kept object: see scan_slots)
P.sobj = function(sl)
    if not sl or not sl.path then return nil end
    local o = P.find_path(sl.path)              -- (core 12-18: misses remembered, see P.find_path)
    if o and P.valid(o) then return o end
    return nil
end
P.TeamHands = {}          -- L / R = true: someone in the team has that GrabPack hand (see check_hands)
P.PickCheck = {}          -- level object path -> time: picked up, check then whether it is gone (on_local_call)
P.InvEcho = {}            -- item name -> time a friend's "Add Stored Item" was applied here (see apply "pfn")
-- Chapter 1: never shared (P.no_share):
--  * a door CLOSING: the game shuts doors behind the player who went through (Huggy chase, Make-A-Friend);
--    sent to the others it shut the door in front of whoever was still on the other side
--  * the level streaming triggers: each game streams for its own player; a friend's "unload this area" took
--    the floor away under the player still in it (falling through, invisible walls, out of bounds)
--  * Make-A-Friend part tracks: started by each game's own toy tube (the tube's "Open Container Door" is sent)
P.CLOSE_FNS = { DoorClose = true, ["Close Door"] = true, Closeandlockbothslidingdoors = true, ["Close Left Door"] = true,
    ["Close Right Door"] = true, ["Close Left Sliding Door"] = true, ["Close Right Sliding Door"] = true }
-- (StreamInLevel only LOADS - a friend's must reach us: the next area appears only through it, e.g. the vents after
-- Make-A-Friend; LevelVisibilityAdjuster shows or hides: applied here only when it shows, see receive)
P.NO_SHARE_PATHS = { "UnloadEntrance", "LevelStreamingVolume", "ToyPartsSpline", "DollPartsTrack", "RandomBoxes" }
-- the Huggy chase start (Huggy himself, his vent lights, the walls that close the way back): each game starts it
-- when its own player gets there - a friend's start put Huggy and an invisible wall in front of the other player
P.HUGGY_PATHS = { "HuggyCharacter", "HuggyVent", "HuggyTrigger", "Hug_Reveal", "TubeCollision", "fence_stair_block",
    "CloseDoorVentDoor" }
-- 1.7.7: Chapter 2 lamps follow the level events that switch them in each game. Sharing their own calls
-- (Deactivate / ElectricalInterface) switched lamps OFF in the friend's game: dark rooms where only the
-- player's own light showed anything - "grey / black and white around us" (report 2026-11-27)
-- 1.9.6: Chapter 2's two games run against the own player, in every game by themselves (coop_extra P.WW / P.PJ keep
-- them in step). Their start / Mommy / TV events were sent like a switch AND applied again after every load: PJ's game
-- started again far behind the player (killed at checkpoint 24 again and again, even after a game restart), and the
-- entrance door fell shut in front of friends who were still outside.
P.OWN_GAME = { ".Whack-A-Mole_Controller", ".WAM_HuggySpawnPoint", "Wack-A-Huggy:PersistentLevel.MoveObjectsOnActivation_CloseDoor",
    "Wack-A-Huggy:PersistentLevel.TV_LoreBP", ".ToggleGameController", ".StatuesCaterpillar", ".BP_MommyStatuesIntro",
    "StatuesRoom:PersistentLevel.TV_LoreBP", "StatuesRoom:PersistentLevel.ActivateOnOverlap" }
P.no_share = function(path, fn)
    if fn == "RunAll" and path and path:find(P.Lift.LV, 1, true) then return true end      -- (games 12-20, bug 14: see P.Lift)
    if P.CHAPTER == 2 and path then
        if P.Fin then                                       -- shared as a value (P.Fin): its presses must not be replayed on top
            local lvl, own = path:match("([^.:]+):PersistentLevel%.([^.]+)")
            local id = (lvl or "") .. ":" .. (own or path)
            for w in pairs(P.Fin.BLOCK) do if id:sub(1, #w) == w or id:find(":" .. w, 1, true) then return true end end
        end
        -- the actor's own name (HangingLight_C_3, BP_FancyLight_C_1, PoppyNightLight, vent_light_red_BP...), but
        -- not light LEVERS / switches / pads - those are what players use
        -- 1.9.6: nor ActivateLight (Molding Room: the lever's switch actor that turns the room's lamps on - blocked
        -- by the lamp rule, the friend's room stayed dark, beta 2026-12-16)
        local short = (path:match("([^.:]+)$") or path):lower()
        if (short:find("light", 1, true) or short:find("lamp", 1, true)) and not (short:find("lever", 1, true)
            or short:find("switch", 1, true) or short:find("pad", 1, true) or short:find("button", 1, true)
            or short:find("activatelight", 1, true)
            or short:find("indicatorlight", 1, true)) then       -- 1.9.7: the red/green signal of a puzzle is no lamp
            return true
        end
        for _, w in ipairs(P.OWN_GAME) do if path:find(w, 1, true) then return true end end
    end
    if P.CHAPTER == 2 and path and path:find("EventRaiseLowerDoors", 1, true) then return true end   -- (by state: P.Mech)
    -- (second 12-23) the chase door (DoorBP_5) shuts and locks behind whoever runs through TriggerBox2: that was sent and kept for every later load
    -- (seen in the ledger), so it could shut in front of a friend 2 s behind, Mommy at his back. A door the game shuts is each game's own, as in Chapter 1
    if P.CHAPTER == 2 and path and (fn == "LockDoor" or fn == "DoorClose") and path:find("DoorBP", 1, true) then return true end
    if P.CHAPTER == 2 and path and path:find("Mommy_Chase_Redone:PersistentLevel.PlaySoundOnActivation", 1, true) then return true end   -- (second 12-23: see P.Tense)
    if P.CHAPTER ~= 1 or not path then return false end
    -- the machines count the parts of the three tubes (== 3) and every game's own tubes feed them: with a friend's count on top the toy came after two
    if fn:find("^ToyMachine") and path:find("%.[Tt]oy_?[Mm]achine") then return true end
    if P.CLOSE_FNS[fn] and (path:find("Door", 1, true) or path:find("Gate", 1, true)) then return true end
    for _, w in ipairs(P.NO_SHARE_PATHS) do if path:find(w, 1, true) then return true end end
    if not (Config.sync_huggy == true or Config.sync_huggy == "true") then
        for _, w in ipairs(P.HUGGY_PATHS) do if path:find(w, 1, true) then return true end end
    end
    return false
end
P.LATE_CLASSES = { BP_ToyTube_C = true, OpenVentDoor_C = true, LeftHandAccessPad_C = true, SecurityPadInteractionBP_C = true, PowerConnector_Master_C = true, EventRaiseLowerDoors_C = true, ExtendoTwoHandActivation_C = true }
local SYNC_DESTROY = Config.sync_destroy ~= false
local SYNC_LEVELS = Config.sync_levels ~= false
local SYNC_HANDS = Config.sync_hands ~= false
local SYNC_INV = Config.sync_inventory ~= false
local SHARE_CP1 = Config.share_checkpoints ~= false   -- Chapter 1: friends' checkpoints are saved here too
local TRACE = Config.trace == true or Config.trace == "true"     -- debug log of every hooked call (slow): off by default
do  -- or switched on by a file (the launcher rewrites config.txt on every start)
    local f = io.open(P.MOD_DIR .. "\\trace_on.txt", "r")
    if f then f:close(); TRACE = true end
end

------------------------------------------------------------------ tracing
local trace_f
local trace_count = {}
local function trace(fmt, ...)
    if not TRACE then return end
    -- rate limit per message shape so a chatty function can't flood the file
    if fmt:find("^CALL") then
        local k = tostring((...))
        local c = (trace_count[k] or 0) + 1
        trace_count[k] = c
        if c > 200 then return end
        if c == 200 then fmt = fmt .. "  [further calls of this function not traced]" end
    end
    if not trace_f then
        local tag = (os.getenv and os.getenv("POPPYCOOP_NAME")) and ("_" .. tostring(Config.name):gsub("[^%w_%-]", "_")) or ""
        trace_f = io.open(P.MOD_DIR .. "\\trace_" .. tostring(Config.mode) .. tag .. ".log", "a")
        if not trace_f then TRACE = false; return end
        trace_f:write(("\n==== session %s ====\n"):format(os.date("%Y-%m-%d %H:%M:%S")))
    end
    local ok, s = pcall(string.format, fmt, ...)
    trace_f:write(("[%8.2f] %s\n"):format(P.game_time(), ok and s or tostring(fmt)))
    trace_f:flush()
end

local function fullpath(obj)
    if not valid(obj) then return nil end
    local s = try(function() return obj:GetFullName() end)
    if not s then return nil end
    return s:match("^%S+ (.+)$") or s
end

-- Child actors (e.g. Chapter 2's "ChildActor_GEN_VARIABLE_DoorChildBP_C_CAT_7972") get a random number
-- that differs between games. Name them through their parent instead: "<parent path>#<component name>".
local function actor_path(obj)
    local p = fullpath(obj)
    if p and p:find("ChildActor_GEN_VARIABLE_", 1, true) then
        -- Not from inside a hooked game call: calling GetParentActor there (on a door leaf of an area being
        -- changed) crashed the game itself (CH2 crash reports 1.6.3-1.6.8). Child actors seen in a hook keep
        -- their plain name - Chapter 2 doors are synced by their pose, not by these events.
        if (P.InHook or 0) > 0 then return p end
        local ok, cp = pcall(function()
            if P.quiet() or not obj:IsValid() then return nil end
            -- the ParentComponent property, not GetParentActor()/GetParentComponent(): calling those raised
            -- "member function but the UObject instance is nullptr" engine errors (each one leaks memory)
            local comp = obj.ParentComponent
            if not (comp and comp:IsValid()) then return nil end
            local parent = comp:GetOwner()
            if parent and parent:IsValid() then
                local pp, cn = fullpath(parent), comp:GetFName():ToString()
                if pp and cn and not cn:find("%s") then return pp .. "#" .. cn end
            end
        end)
        if ok and cp then return cp end
    end
    return p
end
local find_actor   -- defined in the ledger section; used by resolve_object for child-actor paths
local function is_level_placed(path)
    -- runtime-spawned actors get large numeric suffixes (e.g. _2147482403)
    -- (core 12-18: the counter runs DOWN from 2147483647 with every object the game makes - after ~1.5 h of the 12-18 session
    -- it was at _2147346652, and the old test "_21474ddddd" took every spawned actor for a placed one: shared, looked up and
    -- kept pending by everybody (12-15 ms per failed lookup = the long-session stutters). Any 10-digit _2xxxxxxxxx is spawned.)
    local base = path and (path:match("^([^#]+)#") or path)
    return base and base:find(":PersistentLevel.", 1, true) and not P.spawned_name(base)
end
-- (UE5 world-partition actors are named ..._UAID_<hex>_<10 digits>: placed, not spawned)
function P.spawned_name(s) return s:match("_2%d%d%d%d%d%d%d%d%d$") ~= nil and not s:find("UAID_", 1, true) end

local function pawn()
    local p = Game.pawn
    if valid(p) then return p end
    return nil
end

local watch_actor, level_count, protect_levels   -- forward declarations
local claim_levels   -- forward declaration (levels section): claim_levels({names}, wanted)

-- read a TArray<FName/FString> property as a list of strings (anything else is ignored)
local function name_array(obj, prop)
    local out = {}
    local arr = try(function() return obj[P.nm(prop)] end)
    if not arr then return out end
    local okt, t = pcall(function() return arr:type() end)
    if not okt or t ~= "TArray" then return out end
    local okn, num = pcall(function() return arr:GetArrayNum() end)
    if not okn or type(num) ~= "number" or num <= 0 then return out end
    pcall(function()
        arr:ForEach(function(_, elem)
            local v = elem:get()
            if type(v) == "string" then out[#out + 1] = v
            elseif type(v) == "userdata" or (type(v) == "table" and type(v.type) == "function") then
                local okt, t = pcall(function() return v:type() end)
                if okt and (t == "FName" or t == "FString") then out[#out + 1] = v:ToString() end
            end
        end)
    end)
    return out
end

------------------------------------------------------- argument codec
--[[ Arguments travel as space-separated tokens "<tag>:<value>", value percent-encoded.
     tags: b bool, n number, s string, N name, T text, o object path, p "the acting player's pawn",
     0 null object. Anything else (structs, arrays...) makes the call un-replicable. ]]
local NUMERIC = { IntProperty = 1, Int64Property = 1, Int8Property = 1, Int16Property = 1, UInt16Property = 1,
    UInt32Property = 1, UInt64Property = 1, FloatProperty = 1, DoubleProperty = 1, ByteProperty = 1, EnumProperty = 1 }
local OBJECTY = { ObjectProperty = 1, ClassProperty = 1, WeakObjectProperty = 1, InterfaceProperty = 1 }

local function esc(s) return (tostring(s):gsub("[%%%s|]", function(c) return ("%%%02X"):format(c:byte()) end)) end
local function unesc(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end

local OBJECT_TYPES = { UObject = 1, AActor = 1, UClass = 1, UStruct = 1, UFunction = 1, UWorld = 1, UEnum = 1,
    UActorComponent = 1, USceneComponent = 1 }

-- escape everything except [A-Za-z0-9_] (used for struct fields so ',' '=' ':' stay unambiguous)
local function esc_all(s) return (tostring(s):gsub("[^%w_]", function(c) return ("%%%02X"):format(c:byte()) end)) end

local NUMERIC_T = { IntProperty = 1, Int64Property = 1, Int8Property = 1, Int16Property = 1, UInt16Property = 1,
    UInt32Property = 1, UInt64Property = 1, FloatProperty = 1, DoubleProperty = 1, ByteProperty = 1, EnumProperty = 1 }

-- Encode one value (a param's get() result, or a struct field) as "<tag>:<value>". Returns token or nil, why.
local encode_value
local function encode_struct(v)
    -- read the struct's field list from its definition, then each simple field by name
    local fields = {}
    local ok = pcall(function()
        v:GetProperty():GetStruct():ForEachProperty(function(p)
            fields[#fields + 1] = { p:GetFName():ToString(), p:GetClass():GetFName():ToString() }
        end)
    end)
    if not ok or #fields == 0 then return nil, "struct fields unreadable" end
    local parts = {}
    for _, f in ipairs(fields) do
        local name, t = f[1], f[2]
        if t == "BoolProperty" or NUMERIC_T[t] or t == "StrProperty" or t == "NameProperty" or t == "TextProperty"
            or t == "ObjectProperty" or t == "ClassProperty" then
            local okv, fv = pcall(function() return v[P.nm(name)] end)
            if okv then
                local tok = encode_value(fv, true)
                if tok then parts[#parts + 1] = esc_all(name) .. "=" .. esc_all(tok) end
            end
        end   -- arrays / nested structs / maps: left at their defaults on the other side
    end
    return "t:" .. table.concat(parts, ",")
end

encode_value = function(v, in_struct)
    local my = pawn()
    local tv = type(v)
    if tv == "boolean" then return "b:" .. (v and "1" or "0")
    elseif tv == "number" then return "n:" .. tostring(v)
    elseif tv == "string" then return "s:" .. esc(v)
    elseif tv == "nil" then return "0:"
    elseif tv == "userdata" or (tv == "table" and type(v.type) == "function") then
        local okt, ut = pcall(function() return v:type() end)
        if not okt or type(ut) ~= "string" then return nil, "no type" end
        if ut == "FString" or ut == "FName" or ut == "FText" then
            local oks, str = pcall(function() return v:ToString() end)
            if not oks then return nil, ut .. " read" end
            return (ut == "FString" and "s:" or ut == "FName" and "N:" or "T:") .. esc(str)
        elseif ut == "TArray" then
            -- lists can't be sent; replay with an empty list (UE4SS leaves the param empty, no error).
            -- Used for Chapter 2's door "On Interact(<list>)".
            if P.CHAPTER ~= 2 then return nil, "unsupported param type TArray" end
            return "a:"
        elseif ut == "UScriptStruct" then
            if in_struct then return nil, "nested struct" end
            return encode_struct(v)
        elseif OBJECT_TYPES[ut] or ut:match("^U%u") or ut:match("^A%u") then
            if not valid(v) then return "0:" end
            local path = actor_path(v)
            if not path then return nil, "object path" end
            if my and path == fullpath(my) then return "p:" end
            return "o:" .. esc(path)
        end
        return nil, "unsupported param type " .. tostring(ut)
    end
    return nil, "unsupported lua type " .. tv
end

local function encode_args(params, nparams)
    if nparams == 0 then return "" end
    local out = {}
    for i = 1, nparams do
        local prm = params[i]
        local ok, v = pcall(function() return prm:get() end)
        if not ok then return nil, "param " .. i .. " unreadable" end
        local tok, why = encode_value(v)
        if not tok then return nil, why end
        out[#out + 1] = tok
    end
    return table.concat(out, " ")
end

-- find an object by path; assets (not level actors) are loaded if needed
local function resolve_object(path)
    if path:find("#", 1, true) then return find_actor(path) end
    if path:sub(1, 1) ~= "/" then return nil end         -- not a long path: StaticFindObject would raise an engine error
    local o = try(StaticFindObject, path)
    if valid(o) then return o end
    -- not loaded: ask the game thread to load it (never call LoadAsset from a hook - engine error)
    if not path:find(":PersistentLevel", 1, true) and P.load_async then P.load_async((path:match("^(.-):") or path)) end
    return nil
end

-- decode one "<tag>:<value>" token (value already unescaped)
local decode_value
decode_value = function(tag, val)
    if tag == "b" then return true, (val == "1")
    elseif tag == "n" then return true, tonumber(val)
    elseif tag == "s" then return true, val
    elseif tag == "N" then if not FName then return false, "no FName" end return true, FName(val)
    elseif tag == "T" then if not FText then return false, "no FText" end return true, FText(val)
    elseif tag == "p" then local p = pawn(); if not p then return false, "no local pawn" end return true, p
    elseif tag == "0" then return true, nil
    elseif tag == "a" then return true, { __array = true }
    elseif tag == "o" then
        if val:sub(1, 1) ~= "/" and not val:find("#", 1, true) then return false, "unusable object name " .. val end
        local o = resolve_object(val)
        if not o then return false, "object not loaded: " .. val end
        return true, o
    elseif tag == "t" then
        local t = {}
        for pair in val:gmatch("[^,]+") do
            local k, tok = pair:match("^([^=]+)=(.*)$")
            if k then
                local ftag, fval = unesc(tok):match("^(.):(.*)$")
                if ftag then
                    local ok, fv = decode_value(ftag, unesc(fval))
                    if ok and fv ~= nil then t[unesc(k)] = fv end   -- unresolvable fields keep defaults
                end
            end
        end
        return true, t
    end
    return false, "unknown tag " .. tag
end

-- decode into a Lua arg list; returns args, n  or nil (+reason)
local function decode_args(s)
    local args, n = {}, 0
    for tok in (s or ""):gmatch("%S+") do
        local tag, val = tok:match("^(.):(.*)$")
        if not tag then return nil, "bad token " .. tok end
        n = n + 1
        local ok, v = decode_value(tag, tag == "t" and val or unesc(val))
        if not ok then return nil, v end
        args[n] = v
    end
    return args, n
end

------------------------------------------------------- echo suppression
local replaying = 0          -- >0 while we apply a remote event
P.replaying = function() return replaying > 0 end       -- (coop_timer: a friend's action, not ours)
-- 1.7.7: dedupe windows were 8 s (1.2 s for presses) in ONE table for both directions: a lever pulled again
-- within 8 s (by us, or after the friend pulled it) was never sent, and fast presses on counter buttons (train
-- code) got lost. Now short windows; received keys are per sender; a received key still blocks sending the
-- same thing back for the window (the game repeating a replayed call a frame later is not a new action).
local recent = {}            -- key -> game_time (received: "from|key"; sent: key)
local DEDUPE = P.CHAPTER == 1 and 8.0 or 2.0      -- (CH1 blueprints re-fire calls 2-3 s after a replay)
-- Interactions (doors etc.) fire several times while the button is held; one press = one event.
-- A deliberate second press a moment later (close the door again) must still go through.
local DEDUPE_INTERACT = P.CHAPTER == 1 and 1.2 or 0.4
P.DEDUPE_ECHO = P.CHAPTER == 1 and 8.0 or 4.0  -- our own event coming back from a friend's game
local function seen_recently(key)
    local t = recent[key]
    local window = key:find("|On Interact|", 1, true) and DEDUPE_INTERACT
        or (key:sub(1, 4) == "out|" and P.DEDUPE_ECHO) or DEDUPE
    return t and P.game_time() - t < window
end
-- 1.8.6: on/off pairs of the live power events - marking one forgets its opposite, so on -> off -> on within the
-- dedupe window still sends (and applies) the second "on" (a cable flickering over a pole)
P.PAIR = { ["Activate Conduit FX"] = "Deactivate Conduit FX", ["Deactivate Conduit FX"] = "Activate Conduit FX",
    ActivateElectricSphere = "DeactivateElectricSphere", DeactivateElectricSphere = "ActivateElectricSphere",
    ["Activate Power Gate"] = "Deactivate Power Gate", ["Deactivate Power Gate"] = "Activate Power Gate" }
do
    local B0 = "BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_0_OnPowerChange__DelegateSignature"
    local B2 = "BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_2_OnPowerChange__DelegateSignature"
    local R0 = "BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_0_OnActivate__DelegateSignature"
    local R1 = "BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_1_OnDeactivate__DelegateSignature"
    P.PAIR[B0], P.PAIR[B2], P.PAIR[R0], P.PAIR[R1] = B2, B0, R1, R0
end
P.forget_pair = function(key)
    local path, fn, args = key:match("act|([^|]*)|([^|]*)|([^|]*)$")
    local other = fn and P.PAIR[fn]
    if not other then return end
    local suf = "act|" .. path .. "|" .. other .. "|" .. args
    for k in pairs(recent) do
        if k ~= "__swept" and k:sub(-#suf) == suf then recent[k] = nil end
    end
end
local function mark(key)
    local t = P.game_time()
    recent[key] = t
    if key:find("ctivate", 1, true) or key:find("BndEvt", 1, true) then P.forget_pair(key) end
    if t - (recent.__swept or 0) > 10 then          -- bounded: drop entries older than 10 s
        recent.__swept = t
        for k, v in pairs(recent) do if k ~= "__swept" and t - v > 10 then recent[k] = nil end end
    end
end

------------------------------------------------------------------ ledger
local Ledger = {}            -- ordered list of { kind, path, fn, args, remote }
-- Chapter 1's power puzzles (after the red hand / breakers, PowerConnector_Master "On Powered_Event"): solving one
-- runs the game's sequence that puts the player at a fixed spot of the puzzle and starts the ride on. Re-applied
-- whenever the area loaded again in a friend's game (or while it was away: pending), it pulled that friend back
-- there from wherever they were - twice in a row for Noah (1.7.2, "teleported back after the chase"). So these are
-- applied only live, while the puzzle is loaded at the friend's; never remembered or re-applied later.
P.LIVE_ONLY_FNS = { ["On Powered_Event"] = true,
    ["BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_0_OnPowerChange__DelegateSignature"] = true, ["BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_2_OnPowerChange__DelegateSignature"] = true,
    ActivateElectricSphere = true, DeactivateElectricSphere = true, ["Activate Conduit FX"] = true, ["Deactivate Conduit FX"] = true, ["Activate Power Gate"] = true, ["Deactivate Power Gate"] = true,
    ["BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_0_OnActivate__DelegateSignature"] = true, ["BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_1_OnDeactivate__DelegateSignature"] = true }
P.CODE_HAND_FNS = { CodeHasBeenPickedUp = true, ["Picked It Up"] = true }
P.CodeHandDone = {}          -- path -> address of the copy the friend's pickup already ran on
local LedgerKeys = {}
local Pending = {}           -- key -> event whose actor isn't loaded locally yet

local function ekey(kind, path, fn, args) return kind .. "|" .. path .. "|" .. (fn or "") .. "|" .. (args or "") end

local function ledger_add(kind, path, fn, args, remote, allow_dupes)
    if path and path:find("VHSPlayerBP", 1, true) then return end    -- a played tape is a moment, not a state
    -- furnace doors close again by themselves (Mommy chase): opening them again after a reload / death let
    -- Mommy run through, so a friend's furnace door is only shared live, never re-applied
    if path and path:find("FurnaceDoor", 1, true) then return end
    if P.LIVE_ONLY_FNS[fn or ""] then return end
    if P.CHAPTER == 2 and path and path:find("SoundOnActivation", 1, true) then return end   -- (second 12-23: a sound is a moment, see P.Tense)
    -- 1.9.7: Chapter 2 levers are remembered as state (P.Mech): the ledger ran the whole chain again after every death
    if P.Mech and P.Mech.on() and (fn == P.Lever.FN or (fn == "ForcePullDown" and path:find("GarageLever", 1, true))) then return end
    local key = ekey(kind, path, fn, args)
    if LedgerKeys[key] and not allow_dupes then return end
    Ledger[#Ledger + 1] = { kind = kind, path = path, fn = fn, args = args, remote = remote, at = P.game_time() }
    LedgerKeys[key] = Ledger[#Ledger]
end

-- (core 12-22, C3) is an item class (short name, e.g. DocumentTransfer_Inventory_3DItem_C) in the Chapter 2 inventory component's
-- 3DInventoryItems (an array of classes, LIVE 12-22)? Only valid entries are read; unreadable = not there
P.inv_has = function(comp, name)
    if not name or not valid(comp) then return false end
    local arr = try(function() return comp["3DInventoryItems"] end)
    local n = arr and tonumber(try(function() return arr:GetArrayNum() end)) or 0
    for i = 1, math.min(n, 200) do
        local o = try(function() return arr[i] end)
        if valid(o) and try(function() return o:GetFName():ToString() end) == name then return true end
    end
    return false
end
local ChildCache = {}
-- (core 12-18, measured live in CH2: a StaticFindObject that finds NOTHING costs 12-15 ms - UE4SS walks the whole object
-- list. A friend's picked-up toy box (BP_Generic3DItemPickup_C_2147346652: a spawned actor, its name differs in every game)
-- stayed Pending and was looked up every 5 s for 10 minutes: the "stutters" of 16:31-16:41 and 16:51-17:01. A miss is
-- remembered until the next area change (P.LevelGen) or 15 s.)
P.FindMiss = {}
-- (12-20 evening, live: when the game clears an area away, its objects are still found by their path for some seconds while the engine
-- destroys them bit by bit - the blueprint class often goes first. Reading any property then = "FFieldClassVariant does not represent a
-- FFieldClass" (each one leaks UE4SS stack: mod dead after ~40) or a crash. Such an object (or its class) is marked unreachable / being destroyed)
P.Dying = { n = 0, INT = 0x10000000 | 0x20000000, OBJ = 0x8000 | 0x10000 }     -- Unreachable | PendingKill, RF_BeginDestroyed | RF_FinishDestroyed
function P.dying(o)
    local D = P.Dying
    local ok, d = pcall(function()
        if o:HasAnyInternalFlags(D.INT) or o:HasAnyFlags(D.OBJ) then return true end
        local c = o:GetClass()
        return not c:IsValid() or c:HasAnyInternalFlags(D.INT) or c:HasAnyFlags(D.OBJ)
    end)
    if not ok then
        if not D.err then D.err = true; log("object check not available: %s", tostring(d):sub(1, 120)) end
        return false
    end
    if d then
        D.n = D.n + 1
        if D.n == 1 or D.n % 500 == 0 then log("object on its way out left alone (%d so far)", D.n) end
    end
    return d
end
-- (12-20 evening, live) the flags above never matched; after deaths at checkpoint 35 Mommy's objects were sometimes unreadable for a whole load,
-- and pcall does not catch that error (the frame ends there, see main.lua's module loop). So
-- 1. find_path only hands out objects of an area that is loaded right now (P.pkg_ready, below at the level slots), and
-- 2. when a module did not come back, the object it looked up last is left alone for 30 s, 90 s ... until the next load; a module that had
--    not looked anything up pauses itself.
P.BadObj, P.Paused = {}, {}
function PoppyPaused(i, now)
    P.LastFound = nil
    local p = P.Paused[i]
    return p ~= nil and now < p.till
end
function PoppyAborted(i, now)
    local l = P.LastFound
    P.LastFound = nil
    if P.CHAPTER ~= 2 then return end
    local key = l and l.path or i
    local t = l and P.BadObj or P.Paused
    local b = t[key] or { n = 0 }
    b.n = b.n + 1
    b.till = now + math.min(600, (l and 30 or 5) * 3 ^ (b.n - 1))
    t[key] = b
    log("module %d broke off (%d. time): %s left alone for %.0f s, %.1f s after the spawn, area %s", i, b.n, l and l.path or "module", b.till - now,
        now - (P.SpawnAt or 0), l and P.pkg_state and P.pkg_state(l.path) or "-")
end
table.insert(P.Handlers.unload, function() P.BadObj, P.Paused, P.LastFound = {}, {}, nil end)
function P.find_path(path)
    local bad = P.BadObj[path]
    if bad and P.game_time() < bad.till then return nil end
    if P.CHAPTER == 2 and P.pkg_ready and P.pkg_ready(path) == false then return nil end
    local m, gen = P.FindMiss[path], P.LevelGen or 0
    if m and m.gen == gen and P.game_time() - m.t < 15 then return nil end
    local o = try(StaticFindObject, path)
    if valid(o) then
        if P.CHAPTER == 2 and P.dying(o) then return nil end
        P.FindMiss[path] = nil
        P.LastFound = { path = path }
        return o
    end
    P.FindMiss[path] = { gen = gen, t = P.game_time() }
    return nil
end
table.insert(P.Handlers.unload, function() P.FindMiss = {} end)
find_actor = function(path)
    local parent_path, comp_name = path:match("^([^#]+)#(.+)$")
    if not parent_path then return P.find_path(path) end
    -- the parent is looked up fresh every time; a cached child is only used while it belongs to the
    -- very same parent object (levels stream out and back in: a stale child must never be touched)
    local parent = P.find_path(parent_path)
    if not valid(parent) then return nil end
    local paddr = try(function() return parent:GetAddress() end)
    local c = ChildCache[path]
    -- (an area reload can put the new parent at the old address: the cached child is only trusted within the
    -- same level generation, see P.LevelsChanged)
    if c and c.paddr == paddr and c.lgen == (P.LevelGen or 0) then
        -- 1.7.7: looked up again by path + address (a kept child could be freed by a streaming change)
        local o = c.path and try(StaticFindObject, c.path)
        if o and valid(o) and not (P.CHAPTER == 2 and P.dying(o)) and try(function() return o:GetAddress() end) == c.addr then return o end
    end
    local found
    pcall(function()
        local cls = StaticFindObject("/Script/Engine.ChildActorComponent")
        local comps = parent:K2_GetComponentsByClass(cls)
        for i = 1, #comps do
            local comp = comps[i]:get()
            if comp:IsValid() and comp:GetFName():ToString() == comp_name then
                local a = comp.ChildActor
                if a and a:IsValid() then found = a end
                break
            end
        end
    end)
    ChildCache[path] = found and { paddr = paddr, lgen = P.LevelGen or 0, addr = try(function() return found:GetAddress() end),
        path = try(function() return found:GetFullName():match("^%S+ (.+)$") end) } or nil
    return found
end

-- UE4SS 3.0.1 cannot pass a struct with string/object fields as a parameter (its table->struct code
-- reads the wrong stack slot), and its BP hooks run AFTER the function body, so the params can't be
-- fixed up in a hook either. Instead: call with an empty struct, then find where the object stored it
-- (an array property whose element struct has exactly these fields) and fill the blank entry in place -
-- writing single fields of a live struct works fine.
local StructArrays = {}      -- class full name -> { array property names }
local function struct_arrays(obj, keys)
    local cls = obj:GetClass()
    local ck = fullpath(cls) or "?"
    local cache = StructArrays[ck]
    if not cache then
        cache = {}
        local guard = 0
        while cls and valid(cls) and guard < 4 do
            guard = guard + 1
            pcall(function()
                cls:ForEachProperty(function(p)
                    local okc, cn = pcall(function() return p:GetClass():GetFName():ToString() end)
                    if okc and cn == "ArrayProperty" then
                        local okn, names = pcall(function()
                            local inner = p:GetInner()
                            if inner:GetClass():GetFName():ToString() ~= "StructProperty" then return nil end
                            local n = {}
                            inner:GetStruct():ForEachProperty(function(f) n[f:GetFName():ToString()] = true end)
                            return n
                        end)
                        if okn and names then
                            cache[#cache + 1] = { name = p:GetFName():ToString(), fields = names }
                        end
                    end
                end)
            end)
            local oks, sup = pcall(function() return cls:GetSuperStruct() end)
            cls = oks and sup or nil
        end
        StructArrays[ck] = cache
        local list = {}
        for _, c in ipairs(cache) do list[#list + 1] = c.name end
        trace("struct arrays on %s: %s", ck, table.concat(list, ", "))
    end
    local out = {}
    for _, c in ipairs(cache) do
        local all = true
        for k in pairs(keys) do if not c.fields[k] then all = false break end end
        if all then out[#out + 1] = c.name end
    end
    return out
end

local function is_blank(sv, keys)
    for k, want in pairs(keys) do
        local ok, cur = pcall(function() return sv[P.nm(k)] end)
        if not ok then return false end
        if type(want) == "string" then
            local s = cur
            if type(cur) ~= "string" then
                local okt, str = pcall(function() return cur:ToString() end)
                s = okt and str or nil
            end
            if s ~= nil and s ~= "" then return false end
        end
    end
    return true
end

local function patch_struct_entry(obj, fields)
    local names = struct_arrays(obj, fields)
    local patched = 0
    for _, an in ipairs(names) do
        pcall(function()
            local arr = obj[P.nm(an)]
            local num = arr:GetArrayNum()
            for i = num, 1, -1 do            -- newest entries are at the end
                local sv = arr[i]
                if sv and is_blank(sv, fields) then
                    for k, v in pairs(fields) do
                        local okf, e = pcall(function() sv[P.nm(k)] = v end)
                        if not okf then trace("  fill %s[%d].%s failed: %s", an, i, tostring(k), tostring(e)) end
                    end
                    patched = patched + 1
                    break
                end
            end
        end)
    end
    trace("  filled %d stored entr%s (%s)", patched, patched == 1 and "y" or "ies", table.concat(names, ","))
    return patched
end

-- how many parameters (without the return value) a UFunction really takes; nil = unknown. Cached per
-- class + function. A call with the wrong count is an engine error, and every engine error leaks memory in
-- UE4SS 3.0.1 (seen: "UFunction expected 1 parameters, received 0" when a checkpoint was replayed).
local call_with   -- (defined in this block: coop_world.lua is at Lua's 200-locals limit, block locals don't count after it)
do
local ParamCount = {}
local CPF_PARM, CPF_RETURN = 0x80, 0x400
local function param_count(obj, fnname)
    local cls = try(function() return obj:GetClass():GetFName():ToString() end) or "?"
    local key = cls .. ":" .. fnname
    local c = ParamCount[key]
    if c ~= nil then return c or nil end
    local n
    local ok = pcall(function()
        local f = obj[P.nm(fnname)]
        local k = 0
        f:ForEachProperty(function(prop)
            local flags = prop:GetPropertyFlags()
            if (flags & CPF_PARM) ~= 0 and (flags & CPF_RETURN) == 0 then k = k + 1 end
        end)
        n = k
    end)
    ParamCount[key] = ok and n or false
    return ok and n or nil
end

-- call a UFunction by name on obj with encoded args. Returns "ok", "later" (target not loaded) or "skip".
BadCall = BadCall or {}          -- (global: "<fn>/<n>" calls that aborted; pending = the one running now)
call_with = function(obj, fnname, argstr)
    local args, n = decode_args(argstr)
    if not args then
        trace("  cannot decode args (%s)", tostring(n))
        return tostring(n):find("not loaded", 1, true) and "later" or "skip"
    end
    -- (1.7.5: off. UE4SS 3.0.1 - Chapters 1-4 - can't list a UFunction's parameters: ForEachProperty raises
    -- "UObject instance is nullptr", which aborts the whole replay even inside pcall - nothing got applied.
    -- Chapter 5 has its own sync, coop_ch5.lua, so this check never had a chapter where it works.)
    local want = P.PARAM_CHECK and param_count(obj, fnname)
    if want and want ~= n then
        trace("  skip %s: it takes %d parameter(s), the event has %d", fnname, want, n)
        return "skip"
    end
    -- the count always matches: hooks receive NumParms minus the return value, which is exactly what
    -- UE4SS expects when calling (UFunction __call), so we replay with the captured count.
    -- struct args go in empty; patch_struct_entry fills the stored copy afterwards (see above)
    local fill = nil
    for i = 1, n do
        local a = args[i]
        if type(a) == "table" and not a.__array and not (getmetatable(a) and type(a.type) == "function") then
            fill = fill or { fn = fnname }
            fill[i] = a
            args[i] = {}
        end
    end
    -- 1.8.5: a wrong parameter count is a UE4SS error that escapes pcall and aborts the whole callback (seen in a
    -- player log: "expected 3 parameters, received 2" in replay_level) - every such error also leaks the C stack.
    -- The call is marked before it runs; if it never comes back, the next call_with blacklists it for good.
    local ckey = fnname .. "/" .. n
    if BadCall.pending then
        BadCall[BadCall.pending] = true
        trace("  %s aborted the last time - never called again", BadCall.pending)
        BadCall.pending = nil
    end
    if BadCall[ckey] then return "skip" end
    BadCall.pending = ckey
    replaying = replaying + 1
    P.nm(fnname)
    local ok, err = pcall(function() obj[fnname](obj, table.unpack(args, 1, n)) end)
    replaying = replaying - 1
    BadCall.pending = nil
    if P.Area then P.Area.look("a friend's " .. fnname) end
    if ok and fill then
        for i = 1, n do if fill[i] then pcall(patch_struct_entry, obj, fill[i]) end end
    end
    if not ok then trace("  call %s failed: %s", fnname, tostring(err)) end
    return "ok"
end
end   -- do (call_with)

-- Chapter 2 doors (DoorBP + its DoorChildBP leaves): another player opened it -> swing it open here.
-- "Force Door Open" on every leaf is idempotent (also fine on an already open door / after a reload),
-- and it opens key-locked doors without using up this player's own key.
local function call_any(obj, fn)
    P.nm(fn)
    replaying = replaying + 1
    local ok = pcall(function() obj[fn](obj) end)
    if not ok then ok = pcall(function() obj[fn](obj, true) end) end
    replaying = replaying - 1
    return ok
end
local function door_leaves(door)
    local out = {}
    pcall(function()
        local comps = door:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ChildActorComponent"))
        for i = 1, #comps do
            local c = comps[i]:get()
            local a = c:IsValid() and c.ChildActor
            if a and a:IsValid() then out[#out + 1] = a end
        end
    end)
    return out
end
local function open_door(a)
    local cname = fullpath(try(function() return a:GetClass() end)) or ""
    local n = 0
    if cname:find("/DoubleDoors%.") then return call_any(a, "Force Open Door") and 1 or 0 end    -- Chapter 1
    if cname:find("/SingleDoors_BP%.") then return call_any(a, "Force Door Open") and 1 or 0 end
    if cname:find("DoorChildBP", 1, true) then
        if call_any(a, "Force Door Open") then n = n + 1 end
        local parent = try(function() return a:GetParentActor() end)
        if valid(parent) then a = parent end
    end
    for _, leaf in ipairs(door_leaves(a)) do
        if call_any(leaf, "Force Door Open") then n = n + 1 end
    end
    if n == 0 and call_any(a, "DoorOpen") then n = 1 end
    return n
end

-- returns true if done (applied or permanently skipped), false if the target isn't available yet
-- Rooms are public: a remote event may only call the functions this mod itself sends (filled in below,
-- once the function sets exist). Anything else from the network is dropped.
local remote_allowed
local CP_FNS_ALL = { ["Trigger Checkpoint"] = true, ["Save New Checkpoint"] = true, ["Load Checkpoint"] = true }
local lsa_fn          -- level-script events that are shared (defined with the hooks)
-- Checkpoints with 3+ players: only ever move forward. A remote "Save New Checkpoint" behind the
-- furthest one this game has seen (its own or anyone's) is ignored, so a player who is behind can't
-- reset everyone else's "Load Game" position.
local CP_MAX = -1
-- the furthest checkpoint THIS game's world has really been through (reached by our own player, or
-- spawned at after a load). Other players' checkpoints are saved here too (CP_MAX), but the world (chases,
-- minigames, scripted sequences) is only "there" once this game itself got that far. Sent in the state line
-- (C=n) so a teleport (F6) to a player who is further can respawn at their checkpoint first.
local LOCAL_CP = -1
local RemoteCPUntil = -1    -- a remote checkpoint trigger was replayed: saves until then are not our own
local LOCAL_CP_SEEN = false  -- the first save after starting is the load itself: no split popup
local CP_FIX = nil       -- set when a replayed trigger saved an older checkpoint: re-save the furthest
local function cp_fix_tick()
    if not CP_FIX then return end
    local n = CP_FIX
    CP_FIX = nil
    local gm = try(FindFirstOf, P.CHAPTER == 1 and "Chapter1_Gamemode_C" or "Chapter2_Gamemode_C")
    if not valid(gm) then return end
    replaying = replaying + 1
    local ok = pcall(function() gm["Save New Checkpoint"](gm, n) end)
    replaying = replaying - 1
    trace("checkpoint restored to %d (%s)", n, tostring(ok))
end
local function cp_number(args) return tonumber(tostring(args or ""):match("^n:(%-?%d+)")) end
-- Chapter 1 (worked like this in 1.1): the furthest checkpoint anyone reached is saved in every game, so
-- "Load Game" (and a respawn) puts everyone there. Saving a checkpoint in Chapter 1 only writes the save
-- slot (no level streaming), so it is safe to do while the player is somewhere else. Forward only.
local CP1_PENDING = nil
local function cp1_apply(n, from)
    if P.CHAPTER ~= 1 or not SHARE_CP1 or not n then return end
    if n > 10 then return end                            -- (v1.3 has 0..10: "Load Game" with a higher number never leaves the loading screen)
    if P.fresh() then return end                         -- just pressed New Game: start from the beginning
    if n < CP_MAX and from and Coop.active() then
        Coop.send_to(from, "cp1", tostring(CP_MAX))      -- they are behind: tell them ours right away
        return
    end
    if n <= CP_MAX then return end
    CP_MAX = n
    CP1_PENDING = n
end
local CP1 = { RESEND = 5, sent_at = -100, was_active = false, reads = 0 }   -- (this file is at Lua's 200-locals limit: use tables)
function CP1.own(gm)
    local n = valid(gm) and tonumber(try(function() return gm.Checkpoint end)) or -1
    if n > CP_MAX then CP_MAX = n; log("our game is at checkpoint %d", n) end
    return n
end
local function cp1_tick()
    -- a new checkpoint is sent the moment it is saved; on top of that our furthest one goes out right when the
    -- connection comes up (a save made while loading, before it was up, was lost) and again every 5 s
    local active = Coop.active()
    if active and not CP1.was_active then CP1.sent_at = -100 end
    CP1.was_active = active
    -- (ch1 12-24, REAL 3 windows: Load Game at checkpoint 5, a friend starts at 0: his 0 was saved over it, the next death = back to the start. Our
    -- first spawn comes before its hook, so we did not know our own checkpoint: read from the game in the first seconds)
    if P.CHAPTER == 1 and SHARE_CP1 and CP1.reads < 8 and not P.fresh() and P.game_time() - (CP1.read_at or -10) > 1 then
        CP1.reads, CP1.read_at = CP1.reads + 1, P.game_time()
        local was = CP_MAX
        local n = CP1.own(try(FindFirstOf, "Chapter1_Gamemode_C"))
        -- (n == was: the friend's number came before our first look - same checkpoint, but it was loaded a second time)
        if n >= 0 and (n > was or n == was and not CP1.saved) and LOCAL_CP < 0 then LOCAL_CP, P.LocalCpAt, LOCAL_CP_SEEN = n, P.game_time(), true end   -- (we stand there: else it is loaded a 2nd time)
    end
    if P.CHAPTER == 1 and SHARE_CP1 and CP_MAX >= 0 and active and P.game_time() - CP1.sent_at > CP1.RESEND then
        CP1.sent_at = P.game_time()
        Coop.send_event("cp1", tostring(CP_MAX))
    end
    if not CP1_PENDING then return end
    local gm = try(FindFirstOf, "Chapter1_Gamemode_C")
    if not valid(gm) then return end                 -- loading: try again next tick
    local n = CP1_PENDING
    CP1_PENDING = nil
    if CP1.own(gm) >= n then return end
    CP1.saved = true                                 -- (from now on the game mode holds a friend's number)
    replaying = replaying + 1
    local ok = pcall(function() gm["Save New Checkpoint"](gm, n) end)
    replaying = replaying - 1
    log("friend's checkpoint %d saved here (Load Game starts there) %s", n, ok and "" or "FAILED")
end
Coop.on("cp1", function(from, rest) cp1_apply(tonumber(rest), from) end)
table.insert(P.Handlers.join, function(id)
    if P.CHAPTER == 1 and SHARE_CP1 and CP_MAX >= 0 then Coop.send_to(id, "cp1", tostring(CP_MAX)) end
end)
-- Game controllers of deadly minigames/chases: replaying their start (ElectricalInterface) in a game whose
-- player is elsewhere ran the game against THAT player - e.g. a friend started Statues and the PJ game killed a
-- player in the hub. Such events wait (pending) until our player is near the controller.
local GATED = { "ToggleGameController", "Whack-A-Mole_Controller", "GameshowController", "Mommy_Chase", "StatuesCaterpillar" }
local GATE_DIST = 4000   -- cm
local function near_enough(path, a)
    local name = path:match("PersistentLevel%.(.+)$") or ""
    local gated = false
    for _, g in ipairs(GATED) do if name:find(g, 1, true) then gated = true; break end end
    if not gated then return true end
    local p = pawn()
    local me = p and try(function() return p:K2_GetActorLocation() end)
    local at = try(function() return a:K2_GetActorLocation() end)
    if not (me and at) then return false end
    local dx, dy, dz = me.X - at.X, me.Y - at.Y, me.Z - at.Z
    return dx * dx + dy * dy + dz * dz < GATE_DIST * GATE_DIST
end

-- VHS tapes: a friend put a tape in a recorder -> the same recorder plays it here too: the tape slides in (the
-- recorder's InsertTape timeline) and when it is in, the recorder starts its TV's film by itself. (Chapter 1's
-- recorder "On Interact" can't be replayed: its list parameter makes the call fail.) The tape leaves the team
-- inventory through the friend's own "Remove Stored Item".
local VHS_DIST = 1500     -- Chapter 2: a friend's tape only plays for you when you stand at the recorder too
P.VhsDone = {}            -- recorder path -> true once a friend's tape went in here
P.ScanDone = {}           -- Make-A-Friend toy scanner path -> true once a friend's scan ran here (see apply)
P.SCAN_PARTS = { "StaticMesh_Catbee", "Plane_ToyScanner" }   -- the toy + scan light shown while a friend's scan runs
-- 1.9.6: Chapter 2 pull levers, see "RunAll" in on_local_call
P.Lift = { LV = "water_treatment_conveyor_puzzle:PersistentLevel.BP_PullLever" }
P.Lever = { FN = "CoopLeverPull", HOOK = "/Game/ActivationHandler.ActivationHandler_C:RunAll" }
-- (second 12-23, REAL 3 windows, blueprint: a real pull runs PrereqHandler.RunAllPrereqs and then the ActivationHandler) only the second was
-- run for the friends: what the lever makes ready stayed dead for them - the last lever of the chase (GarageLever6_2) could only be pulled by
-- whoever had pulled the first one (GarageLever5_2)
function P.Lever.prereqs(a) pcall(function() local h = a.PrereqHandler; if h:IsValid() then h:RunAllPrereqs() end end) end
function P.Lever.apply(path)
    if path:find(P.Lift.LV, 1, true) then return true end      -- (games 12-20, bug 14: hold levers, see P.Lift)
    local a = find_actor(path)
    if not a and P.FinMech and path == P.FinMech.GRIND then return true end      -- (second 12-23: not kept for later, "gpadq" asks on arrival)
    if not a then return false end
    -- pulled here already (both pulled theirs, or a reload re-applies it): nothing runs twice
    if try(function() return a.HasBeenUsed and not (P.CHAPTER == 2 and a.AutoReset == true) end) == true or try(function() return a.PulledState end) == true
        or try(function() return a.ForcePulledDown end) == true then return true end
    P.late(function()
        local a2 = find_actor(path)
        if not a2 or try(function() return a2.ForcePulledDown end) == true then return end
        if not (P.CHAPTER == 2 and try(function() return a2.AutoReset end) == true) then   -- (finale 12-20: an AutoReset lever forced down stays down and is dead for this player)
            call_with(a2, "ForcePullDown", "")             -- (only swings it down: OnActivation does not fire)
        end
        P.Lever.prereqs(a2)
        local h = try(function() local x = a2.ActivationHandler_OnPull; return x:IsValid() and x or nil end)
        local r = h and call_with(h, "RunAll", "")
        log("friend pulled lever %s: pulled here too (%s)", path:match("([^.]+)$") or path, tostring(r))
        if P.GPad and path == P.FinMech.GRIND then P.GPad.grinder() end
    end, "lever")
    return true
end
-- 1.9.6 (Chapter 1 freeze, ~1 in 12 checkpoint loads): a friend's event replayed from the player tick (network
-- poll, Pending retry, level replay) called a Blueprint that starts an animation on a skeletal mesh
-- (SkeletalMeshComponent.Play - winedbg + the game's native table). Inside an actor tick that waits for the
-- frame's parallel animation tasks, which wait for UE4SS's lock held by this very call -> the game hangs for good.
-- Chapter 1 now runs EVERY replayed game call (act / cfn / pfn / destroy / door) at the late point (crosshair
-- widget tick, after the world tick - see main.lua "LATE QUEUE"). Own FIFO (no 64-job cap: a level replay can be
-- longer), run first in the late pass (the same order as before), at most 24 per frame; paths are looked up again
-- there. Arguments that need an asset that isn't loaded yet keep the event pending, as before.
P.ApplyQ = {}
function P.late_apply(e, run)
    if e.kind ~= "destroy" then
        local args, why = decode_args(e.args)
        if not args and tostring(why):find("not loaded", 1, true) then return false end
    end
    P.ApplyQ[#P.ApplyQ + 1] = run
    return true
end
function P.apply_drain()
    local q = P.ApplyQ
    if #q == 0 then return end
    P.ApplyQ = {}
    for i, run in ipairs(q) do
        if i > 24 then P.ApplyQ[#P.ApplyQ + 1] = run
        else
            local ok, err = pcall(run)
            if not ok then trace("late apply failed: %s", tostring(err)) end
        end
    end
end
table.insert(P.Handlers.unload, function() P.ApplyQ = {} end)     -- (the new world replays its levels itself)
if P.Late then P.Late.first = P.apply_drain end
local function apply(e)
    if e.kind == "act" and P.Mech and P.Mech.hub_over and P.Mech.hub_over(e.fn) then return true end   -- (games 12-22, G3: see P.Mech.hub_over)
    if e.kind == "act" and (e.fn == "Trigger Checkpoint" or e.fn == "Save New Checkpoint") then RemoteCPUntil = P.game_time() + 3 end
    if e.kind == "act" and e.fn == "On Interact" and e.path and e.path:find("VHSPlayerBP", 1, true) and P.CHAPTER == 1 then
        local a = find_actor(e.path)
        if not a then return false end
        if P.VhsDone[e.path] then return true end
        P.VhsDone[e.path] = true
        local path = e.path
        P.late(function()
            local a2 = find_actor(path)
            if not a2 then return end
            local tl = try(function() return a2.InsertTape end)
            local mesh = try(function() return a2.StaticMesh_VHS end)
            if not (valid(tl) and valid(mesh)) then log("friend's tape: recorder parts missing (%s)", path); return end
            if try(function() return tl:IsPlaying() end) == true then return end
            pcall(function() mesh:SetVisibility(true, false) end)
            pcall(function() tl:PlayFromStart() end)
            log("friend's tape put in %s: playing it here too", path:match("([^.]+)$") or path)
        end, "vhs")
        return true
    end
    if e.kind == "act" and e.fn == "ForceScan" and e.path and e.path:find("ToyScanner", 1, true) and P.CHAPTER == 1 then
        -- a friend put the Make-A-Friend toy on the scanner: the same scan here (toy on the scanner, scan
        -- animation, door). ForceScan is what the game itself runs when a checkpoint after the scan loads.
        local a = find_actor(e.path)
        if not a then return false end
        if P.ScanDone[e.path] then return true end
        P.ScanDone[e.path] = true
        local path = e.path
        P.late(function()
            local a2 = find_actor(path)
            if not a2 then P.ScanDone[path] = nil; return end
            -- ForceScan alone only sets the end state (green tick, door): the toy is shown on the scanner first,
            -- like the real scan does for ~3 s (tested: StaticMesh_Catbee is the toy, Plane_ToyScanner the scan
            -- light), then ForceScan + the toy hidden again (the tick handler below)
            P.ScanEcho = P.game_time()
            for _, n in ipairs(P.SCAN_PARTS) do
                local c = try(function() return a2[n] end)
                if valid(c) then pcall(function() c:SetHiddenInGame(false, false); c:SetVisibility(true, false) end) end
            end
            P.ScanShow = { path = path, at = P.game_time() + 3 }
            log("friend's toy put on %s: shown here, scanning", path:match("([^.]+)$") or path)
        end, "toy scan")
        return true
    end
    if e.kind == "act" and e.fn == "On Interact" and e.path and e.path:find("VHSPlayerBP", 1, true) then
        local a = find_actor(e.path)
        local p = pawn()
        local me = p and try(function() return p:K2_GetActorLocation() end)
        local at = a and try(function() return a:K2_GetActorLocation() end)
        if not (me and at) or (me.X - at.X) ^ 2 + (me.Y - at.Y) ^ 2 + (me.Z - at.Z) ^ 2 > VHS_DIST * VHS_DIST then
            trace("VHS tape not played here (too far)")
            return true
        end
    end
    if e.kind == "act" and e.fn == "Save New Checkpoint" then
        local n = cp_number(e.args)
        if n and n < CP_MAX then trace("checkpoint %d ignored (furthest is %d)", n, CP_MAX); return true end
        if n then CP_MAX = n end
    end
    if remote_allowed and e.remote_check and not remote_allowed(e) then
        trace("DROP not allowed: %s %s %s", tostring(e.kind), tostring(e.path), tostring(e.fn))
        return true
    end
    if e.kind == "act" and e.fn == P.Lever.FN then return P.Lever.apply(e.path) end
    if e.kind == "act" and e.fn == "ForcePlaceItem" and P.CHAPTER == 2 and P.ToyGear then return P.ToyGear.apply(e) end   -- (finale 12-22)
    if e.kind == "act" and e.fn == "ForcePlace" and P.CHAPTER == 2 and P.Sock then return P.Sock.apply(e) end             -- (second 12-23)
    -- (fix 12-18: the code taken from Mommy's hand: once per loaded copy (a reload replays it from the ledger - not twice into the
    -- same Mommy), run at the late point (it starts her animation / dialogue))
    if e.kind == "act" and P.CODE_HAND_FNS[e.fn or ""] and P.CHAPTER == 2 then
        local a = find_actor(e.path)
        if not a then return false end
        local ad = try(function() return a:GetAddress() end)
        if ad and P.CodeHandDone[e.path] == ad then return true end
        -- (live 12-18: after a reload further on (cp23) the ledger ran it again on the fresh copy: not once we are past that room)
        local _, lc = P.cp_info()
        if lc > (e.fn == "Picked It Up" and 18 or 12) then return true end
        P.CodeHandDone[e.path] = ad
        local path, fn = e.path, e.fn
        P.late(function()
            local a2 = find_actor(path)
            if a2 then log("friend took the code from Mommy's hand: %s here too (%s)", fn, tostring(call_with(a2, fn, ""))) end
        end, "code hand")
        return true
    end
    if e.kind == "act" and P.PullW and P.PullW.FORCE[e.fn] then return P.PullW.apply(e) end
    if e.kind == "act" and e.fn == "CoopOpenDoor" then
        local a = find_actor(e.path)
        if not a then return false end
        -- (the door jumping open here is not ours to stream back - see P.pose_hold in coop_extra)
        if P.pose_hold then P.pose_hold(e.path, 3) end
        if P.CHAPTER == 1 and P.Late then
            local path = e.path
            return P.late_apply(e, function()
                local a2 = find_actor(path)
                if a2 then trace("APPLY door %s -> %d leaves opened", path, open_door(a2)) end
            end)
        end
        trace("APPLY door %s -> %d leaves opened", e.path, open_door(a))
        return true
    elseif e.kind == "act" and e.fn == P.RaiseDoor.FN and e.path and e.path:find((P.RaiseDoor.CLASS:gsub("_C$", "")), 1, true) then
        local a = find_actor(e.path)
        if not a then return false end
        if try(function() return a["IsClosed"] end) == false then return true end   -- open here already
        P.RaiseDoor.remote[e.path] = true                       -- (its own DoorOpen must not be sent back)
        local path = e.path
        local function open_it()
            local a2 = find_actor(path)
            if not a2 or try(function() return a2["IsClosed"] end) == false then return end
            local r = call_with(a2, P.RaiseDoor.FN, "")
            log("roll-up door opened by a friend: %s (%s)", path:match("([^.]+)$") or path, tostring(r))
        end
        if P.late then P.late(open_it, "roll-up door") else open_it() end   -- timeline start: not inside a tick
        return true
    elseif e.kind == "act" then
        local a = find_actor(e.path)
        if not a then return false end
        if not near_enough(e.path, a) then return false end   -- stays pending until we come close
        local acls = P.CHAPTER == 1 and tostring(try(function() return a:GetClass():GetFullName() end) or ""):match("([^%.]+)$")
        if acls and P.LATE_CLASSES[acls] and P.late then
            -- Chapter 1 scanners / doors start timelines and sounds: run them at the late point (not inside an
            -- actor tick, where that crashed / deadlocked the game)
            -- only a friend's scan counts for the echo time (not their power / door events on the scanner)
            if acls == P.Pad.CLASS and (e.fn == "Activate With Hand" or e.fn == "Force Complete") then
                P.Pad.remote_at = P.game_time()
                P.Pad.done[e.path] = true          -- its completion here is the friend's: not sent back
            end
            if acls == P.Pad.CLASS and e.fn == "Deactivate With Hand" then P.Pad.done[e.path] = nil end   -- (scan broken off)
            local path, fn, args = e.path, e.fn, e.args
            P.late(function()
                local a2 = find_actor(path)
                if a2 and acls == "PowerConnector_Master_C" and try(function() return a2["Is Puzzle Complete?"] end) == true then
                    return                                   -- powered here already: don't run the chain twice
                end
                if a2 and fn == "Short Circuit Event" then
                    -- a short only before the power puzzle is solved here (never knock out restored power)
                    local m = try(FindFirstOf, "PowerConnector_Master_C")
                    if (m and try(function() return m["Is Puzzle Complete?"] end) == true)
                        or try(function() return a2["canShortOut?"] end) == false then return end
                end
                if a2 then
                    if acls == P.Pad.CLASS and (fn == "Activate With Hand" or fn == "Force Complete") then
                        P.Pad.remote_at = P.game_time()
                        -- the friend's scanner had power (their cable / breaker): ours may not yet - a scan or
                        -- Force Complete on an unpowered scanner does nothing, so switch it on first
                        if (fn == "Activate With Hand" or fn == "Force Complete") and try(function() return a2["IsPowered?"] end) == false then
                            call_with(a2, "PowerUp", "")
                            log("friend's hand scanner had power: powered %s here", path:match("([^.]+)$") or path)
                        end
                    end
                    -- Make-A-Friend toy tube: the friend pulled its lever. "Open Container Door" only lets the parts out;
                    -- the lever and the door flap stayed up here ("levers not synced"). Force Open pulls the lever
                    -- down and swings the flap open, as the game does after a real pull.
                    if acls == "BP_ToyTube_C" and fn == "Open Container Door" and try(function() return a2["isPulled?"] end) ~= true then
                        call_with(a2, "Force Open", "")
                    end
                    local r = call_with(a2, fn, args)
                    log("friend's %s: %s on %s (%s)", acls == P.Pad.CLASS and "hand scanner" or "door", fn, path:match("([^.]+)$") or path, r)
                end
            end, "scanner/door")
            return true
        end
        if P.CHAPTER == 1 and lsa_fn(e.fn) and P.late then
            -- Chapter 1: a level-script event can start animations/sequences; animation calls from inside an
            -- actor tick deadlock the game there (see ARCHITECTURE "Late queue") -> run it at the late point
            local path, fn, args = e.path, e.fn, e.args
            P.late(function()
                local a2 = find_actor(path)
                if a2 then call_with(a2, fn, args) end
            end, "level event")
            return true
        end
        if P.CHAPTER == 1 and P.Late then
            local path, fn, args = e.path, e.fn, e.args
            return P.late_apply(e, function()
                local a2 = find_actor(path)
                if a2 then trace("APPLY act %s %s(%s) -> %s (late)", path, fn, args or "", call_with(a2, fn, args)) end
            end)
        end
        local r = call_with(a, e.fn, e.args)
        trace("APPLY act %s %s(%s) -> %s", e.path, e.fn, e.args or "", r)
        return r ~= "later"
    elseif e.kind == "destroy" then
        local a = find_actor(e.path)
        if not a then return false end
        if P.CHAPTER == 1 and P.Late then
            local path = e.path
            return P.late_apply(e, function()
                local a2 = find_actor(path)
                if not a2 then return end
                replaying = replaying + 1
                pcall(function() a2:K2_DestroyActor() end)
                replaying = replaying - 1
                trace("APPLY destroy %s (late)", path)
            end)
        end
        replaying = replaying + 1
        pcall(function() a:K2_DestroyActor() end)
        replaying = replaying - 1
        trace("APPLY destroy %s", e.path)
        return true
    elseif e.kind == "cfn" then
        local p = pawn()
        if not p then return false end
        local c = try(StaticFindObject, fullpath(p) .. "." .. e.path)
        if not valid(c) then return false end
        -- (core 12-22, C3, LIVE: Collect3DInventoryItem of an item already held adds a 2nd copy - "lore pages 4 times". 3DInventoryItems
        -- holds the item classes: an item that is there already is not added again, from a friend, a 2nd friend or a catch-up)
        if P.CHAPTER == 2 and e.fn == "Collect3DInventoryItem" and P.inv_has(c, (e.args or ""):match("([%w_]+)$")) then
            log("inventory: %s is here already - not added twice", (e.args or ""):match("([%w_]+)$")); return true
        end
        if P.CHAPTER == 1 and P.Late then
            local sub, fn, args = e.path, e.fn, e.args
            return P.late_apply(e, function()
                local p2 = pawn()
                local c2 = p2 and try(StaticFindObject, fullpath(p2) .. "." .. sub)
                if not valid(c2) then return end
                local r = call_with(c2, fn, args)
                trace("APPLY component %s %s(%s) -> %s (late)", sub, fn, args or "", r)
                if r == "ok" then log("inventory: %s %s", fn, (args or ""):match("([%w_]+)$") or "") end
            end)
        end
        local r = call_with(c, e.fn, e.args)
        trace("APPLY component %s %s(%s) -> %s", e.path, e.fn, e.args or "", r)
        if r == "ok" then log("inventory: %s %s", e.fn, (e.args or ""):match("([%w_]+)$") or "") end
        return r ~= "later"
    elseif e.kind == "pfn" then
        local p = pawn()
        if not p then return false end
        -- the game moves a picked-up item right away (stored -> key list) by its own "Remove Stored Item": for an
        -- item a friend gave us that must not go back to them (it took the item from them again - breakers
        -- only half arrived), see the INV_SET hook
        local nm = e.fn == "Add Stored Item In Inventory" and tostring(e.args or ""):match("DisplayName[^=]*=s%%3A([%w_]+)")
        if nm then P.InvEcho[nm] = P.game_time() end
        if P.CHAPTER == 1 and P.Late then
            local fn, args = e.fn, e.args
            return P.late_apply(e, function()
                local p2 = pawn()
                if not p2 then return end
                if nm then P.InvEcho[nm] = P.game_time() end
                local r = call_with(p2, fn, args)
                trace("APPLY player %s(%s) -> %s (late)", fn, args or "", r)
                if r == "ok" then log("inventory: %s %s", fn, (args or ""):gsub("%%20", " ")) end
            end)
        end
        local r = call_with(p, e.fn, e.args)
        trace("APPLY player %s(%s) -> %s", e.fn, e.args or "", r)
        if r == "ok" then log("inventory: %s %s", e.fn, (e.args or ""):gsub("%%20", " ")) end
        return r ~= "later"
    end
    return true
end

-- A friend reached a new checkpoint while we are still inside a chase / escape (Statues, Mommy's chase):
-- the chase would go on here and catch us even after teleporting to them. Bring us to their checkpoint
-- (respawn there + teleport, like F6) after a short notice.
local AutoFollow = nil      -- { id, at }
local AUTO_FOLLOW_DELAY = 3
local AUTO_FOLLOW_DIST = 2000   -- cm: only when we are not next to them anyway
-- The checkpoints a chase starts from: if our own world is at one of them, we are (still) in that chase.
-- (Whether a chase level is loaded says nothing: level sync also loads a friend's chase level here.)
-- 23 = Statues (PJ Pug-a-Pillar); 31-33 = Mommy's chase (level Mommy_Chase_Redone, its chain splines lie
-- between checkpoints 31 and 33). config.txt chase_cps=23,31,32,33 overrides.
-- (core 12-22: + 34 - Mommy's runs 4-6 and her peeks start at 34 too (sleep 17:48:21-17:48:52), and the roll-up door shuts behind the
-- first one into the grinder part: the two at 34 had to find out by themselves that F6 brings them to noku at 35, 17:45-17:48)
local CHASE_CPS = { [23] = "Statues", [31] = "Mommy chase", [32] = "Mommy chase", [33] = "Mommy chase", [34] = "Mommy chase" }
if Config.chase_cps then
    CHASE_CPS = {}
    for n in tostring(Config.chase_cps):gmatch("%d+") do CHASE_CPS[tonumber(n)] = "chase" end
end
local function chase_loaded() return CHASE_CPS[LOCAL_CP] or false end
-- driven by the checkpoint every player sends in its state line (C=n): it went up while we are behind,
-- inside a loaded chase and far from them
local FollowSeen = {}       -- player id -> last checkpoint seen in their state
local function check_auto_follow()
    if P.CHAPTER ~= 2 or Config.auto_follow == false or Config.auto_follow == "false" or AutoFollow then return end
    for id, pl in pairs(Net.players) do
        local st = tostring(pl.state or "")
        local c = tonumber(st:match(" C=(%-?%d+)"))
        local seen = FollowSeen[id]
        FollowSeen[id] = c or seen
        if c and seen and c > seen and c > LOCAL_CP then
            -- (checkpoint events are not shared any more - the state line tells us)
            if P.popup and not chase_loaded() and (P.Config.activity_popups == true or P.Config.activity_popups == "true") then pcall(P.popup, ("reached checkpoint %d"):format(c), "cp", pl.name or "A player") end
            local chase = chase_loaded()
            local p = pawn()
            local me = p and try(function() return p:K2_GetActorLocation() end)
            local x, y, z = st:match("^(%S+) (%S+) (%S+)")
            local far = true
            if me and x then
                local dx, dy, dz = me.X - tonumber(x), me.Y - tonumber(y), me.Z - tonumber(z)
                far = dx * dx + dy * dy + dz * dz > AUTO_FOLLOW_DIST * AUTO_FOLLOW_DIST
            end
            if chase and far then
                AutoFollow = { id = id, at = P.game_time() + AUTO_FOLLOW_DELAY, cp = c }
                log("follow: %s reached checkpoint %d while we are in %s (ours %d)", pl.name or tostring(id), c, chase, LOCAL_CP)
                local busy = P.FollowBusy()
                if P.popup then pcall(P.popup, busy and ("%s made it! Finish %s - if you die you go to them"):format(pl.name or "Your friend", busy)
                    or ("%s made it! Bringing you there..."):format(pl.name or "Your friend")) end
                return
            end
        end
    end
end
-- (games 12-18, bug 22: noku was pulled out of the running PJ game mid-game, long black load, while he could still win it.)
-- Our player is inside a game / chase that runs here right now: no pull. He plays on; when he makes it himself the follow is
-- dropped, when he dies he loads the friend's checkpoint straight from the death screen (one load instead of the death reload
-- back into the chase + a follow load after it), when the game stops here otherwise the follow goes on as before.
P.FollowBusy = function()
    if Game.dead then return nil end
    if P.PJ and P.PJ.run then return "PJ's game" end
    if P.WW and (P.WW.ph == 1 or P.WW.ph == 2) then return "Wack-A-Wuggy" end
    for k in pairs(P.Ride and P.Ride.d or {}) do if k:find("Mommy", 1, true) then return "the chase" end end
    return nil
end
local function auto_follow_tick()
    if not AutoFollow or P.game_time() < AutoFollow.at then return end
    local F = AutoFollow
    if F.cp and LOCAL_CP >= F.cp then AutoFollow = nil; log("follow: made it ourselves (checkpoint %d) - no follow", LOCAL_CP); return end
    if Game.dead and F.cp then
        AutoFollow = nil
        log("follow: died while %s was further - loading their checkpoint %d from the death screen", tostring(F.id), F.cp)
        -- (games2 12-22, LIVE: a RestartLevel while the death screen ran gave a 2nd death screen 0.9 s after the spawn and a 2nd load 20 s
        -- later. Only the save, as F6 while dead (Game.dead_follow): the game's own death reload starts there - one load.)
        pcall(P.respawn_at_cp, F.cp, true)
        return
    end
    local busy = P.FollowBusy()
    if busy then
        if not F.waits then F.waits = true; log("follow: we are still in %s here - no pull, waiting", busy) end
        F.at = P.game_time() + 0.5
        return
    end
    AutoFollow = nil
    if _G.PoppyCoop_follow then _G.PoppyCoop_follow(F.id) end
end

-- (modreview 12-23) after a broken connection everybody sends his whole ledger again (to the one who is back, and he to all: he counts as host until the
-- others' first state). All of it ran a second time: cranes turned, Chapter 1 items came twice. In such a batch (lbeg..lend) an event our world
-- already has is skipped: heard from a friend (a reload re-applies it), or done here since the last load. Items: the n-th copy only if we have fewer.
function P.known(e, from, key)
    local B, has = P.Fresh.batch[from], LedgerKeys[key]
    if not B or not has or P.game_time() - B.t > 20 then return false end
    local since = P.CHAPTER == 1 and -1 or P.UnloadAt or -1
    if e.kind ~= "pfn" and e.kind ~= "cfn" then return has.remote == true or has.at >= (P.UnloadAt or -1) end
    B[key] = (B[key] or 0) + 1
    local n = 0
    for _, o in ipairs(Ledger) do if o.kind == e.kind and o.fn == e.fn and o.args == e.args and o.path == e.path and o.at >= since then n = n + 1 end end
    return n >= B[key]
end
-- (12-30, REAL 1.0 + 1.1 in one room) Chapter 2's two versions number the actors of four level scripts differently (all other names are the
-- same, compared at 18 checkpoints): the hub's light lever and the levers of the three game doors never reached a friend with the other version
P.SCRIPT_NO = { HUB = { 13, 0 }, Intro_Area_CH2 = { 0, 6 }, RevokedToys_CHP2 = { 1, 3 }, StatuesRoom = { 1, 0 } }      -- { v1.0, v1.1 }
function P.own_script(path)                      -- the same level script by the name it has in this game
    if P.CHAPTER ~= 2 or not path then return path end
    local head, lv = path:match("^(.+:PersistentLevel%.)([%w_]+)_C_%d+$")
    local no = lv and P.SCRIPT_NO[lv]
    if no and not P.game_ver and P.VerCheck then P.VerCheck.game() end      -- (alone in the game nobody has asked for it yet)
    return no and P.game_ver and ("%s%s_C_%d"):format(head, lv, no[P.game_ver == "1.1" and 2 or 1]) or path
end
local function receive(e, from)
    e.path = P.own_script(e.path)
    -- Chapter 1's GrabPack box (GrabPackDoor): never synced. Leaving a game for the main menu fires "open" on it
    -- while the level is torn down, and that reached a friend who had just started a New Game (the box stood
    -- open). It isn't needed either: the blue hand itself is given to every player.
    if e.path and e.path:find("GrabPackDoor", 1, true) then return end
    if e.kind == "act" and P.no_share(e.path, e.fn) then return end      -- (older versions still send these)
    if e.kind == "act" and P.CHAPTER == 1 and e.path and e.path:find("LevelVisibilityAdjuster", 1, true) then
        local a = find_actor(e.path)
        if a and try(function() return a["Should Make Visible"] end) ~= true then
            trace("DROP hiding areas from a friend: %s", e.path); return
        end
    end
    trace("RECV from %s: %s %s %s", tostring(from), tostring(e.kind), tostring(e.path), tostring(e.fn))
    if P.Fresh.batch[from] and P.fresh() then
        trace("DROP old progress from %s (new game): %s %s %s", tostring(from), tostring(e.kind), tostring(e.path), tostring(e.fn))
        return
    end
    e.remote_check = true
    if remote_allowed and not remote_allowed(e) then
        trace("DROP from %s (not allowed): %s %s %s", tostring(from), tostring(e.kind), tostring(e.path), tostring(e.fn))
        return
    end
    local key = ekey(e.kind, e.path, e.fn, e.args)
    if P.known(e, from, key) then trace("SKIP known %s from %s", key, tostring(from)); return end
    ledger_add(e.kind, e.path, e.fn, e.args, true, e.kind == "pfn" or e.kind == "cfn")
    if e.kind ~= "pfn" and e.kind ~= "cfn" then
        local rk = tostring(from) .. "|" .. key
        if seen_recently(rk) or seen_recently("out|" .. key) then trace("skip duplicate %s from %d", key, from); return end
        mark(rk)
        mark(key)                                   -- don't echo it back right away
    end
    if e.kind == "act" then
        if lsa_fn(e.fn) then log("level event %s from player %s", tostring(e.fn):sub(1, 60), tostring(from)) end
    end
    if (P.LIVE_ONLY_FNS[e.fn or ""] or (P.CHAPTER == 2 and e.path:find("SoundOnActivation", 1, true))) and (P.quiet() or not find_actor(e.path)) then
        trace("DROP live-only %s: not loaded here right now", key); return
    end
    e.at = P.game_time()
    if e.kind == "cfn" and P.CHAPTER == 2 and P.GearGone and P.GearGone.got then P.GearGone.got(e.args) end   -- (finale 12-20)
    if P.quiet() or not apply(e) then
        P.PendSeq = (P.PendSeq or 0) + 1; e.seq = P.PendSeq
        Pending[key .. ((e.kind == "pfn" or e.kind == "cfn") and ("#" .. #Ledger) or "")] = e
        trace("PENDING %s (target not loaded)", key)
    end
end

-- Chapter 2 (2026-12-17): what friends did in an area was re-applied in ONE frame when the area loaded: 0.1 - 1.3 s
-- freezes after every teleport / respawn / area change (all "slow: level sync" > 100 ms in the 12-17 logs). Now a
-- queue, in the same order, at most Spread.BUDGET s per frame (at least one entry).
P.Spread = { q = {}, at = 1, BUDGET = 0.004 }
function P.Spread.add(e, pkg, pend) P.Spread.q[#P.Spread.q + 1] = { e = e, pkg = pkg, pend = pend } end
function P.Spread.drop(pkg)                    -- (the area loaded again: its old entries are out of date)
    for k = P.Spread.at, #P.Spread.q do if P.Spread.q[k].pkg == pkg then P.Spread.q[k].e = nil end end
end
function P.Spread.clear() P.Spread.q, P.Spread.at, P.Spread.n = {}, 1, nil end
table.insert(P.Handlers.unload, function()     -- (retries still waiting in the queue stay pending)
    for k = P.Spread.at, #P.Spread.q do local j = P.Spread.q[k]; if j.pend and j.e and not Pending[j.pend] then Pending[j.pend] = j.e end end
    P.Spread.clear()
end)
function P.Spread.tick()
    local S = P.Spread
    if S.at > #S.q or P.quiet() then return end
    local c0 = os.clock()
    repeat
        local j = S.q[S.at]
        S.at = S.at + 1                        -- (first: an engine error in apply ends this whole callback)
        local e = j.e
        if e and not (j.pend and Pending[j.pend] ~= nil) then
            local c1 = os.clock()
            if j.pend then
                if not apply(e) then Pending[j.pend] = e end
            elseif apply(e) then S.n = (S.n or 0) + 1 end
            local ms = (os.clock() - c1) * 1000
            if ms > 15 then log("slow: re-apply %s %s %.0f ms", tostring(e.path):match("([^%.]+)$") or "?", tostring(e.fn or e.kind), ms) end
        end
    until S.at > #S.q or os.clock() - c0 > S.BUDGET
    if S.at > #S.q then
        if S.n then log("areas loaded: re-applied %d remote events", S.n) end
        S.clear()
    end
end

local function retry_pending()
    if P.ReplayHold and P.game_time() < P.ReplayHold then return end
    if P.quiet() then return end
    -- 1.7.7: an entry is taken out BEFORE it is applied - an engine error inside one aborted the whole chunk
    -- every 5 s at the same entry, so everything after it was never applied; and entries expire (~10 min)
    local keys = {}
    for k in pairs(Pending) do keys[#keys + 1] = k end
    -- (in the order they came. "Remove" went before "Add" - a late joiner kept a tape the team had long put in)
    table.sort(keys, function(a, b) return (Pending[a].seq or 0) < (Pending[b].seq or 0) end)
    for _, k in ipairs(keys) do
        local e = Pending[k]
        Pending[k] = nil
        if e then
            e.tries = (e.tries or 0) + 1
            -- inventory events (pfn/cfn) never expire: they are not re-applied when a level loads
            local keep = e.kind == "pfn" or e.kind == "cfn" or e.tries <= 120
            if keep and P.CHAPTER == 2 then P.Spread.add(e, nil, k)
            elseif keep and not apply(e) then Pending[k] = e
            elseif not keep then trace("PENDING expired %s", k) end
        end
    end
end

-- A streamed level just (re)loaded: its actors are back in their initial state, so re-apply what
-- other players already did there (opened doors, picked-up items...).
local function replay_level(pkg)
    if not pkg then return end
    if P.ReplayHold and P.game_time() < P.ReplayHold then P.HeldReplays[pkg] = true; return end   -- see new_game_check
    local needle = "." .. pkg .. ":PersistentLevel."
    local n = 0
    if P.CHAPTER == 2 then P.Spread.drop(pkg) end
    for _, e in ipairs(Ledger) do
        -- (lever events bound in a level script are not re-run on reload: they start sequences)
        if e.remote and e.kind ~= "pfn" and e.kind ~= "cfn" and e.path:find(needle, 1, true)
            and not (e.fn and e.fn:find("^BndEvt__")) then
            if P.CHAPTER == 2 then P.Spread.add(e, pkg)
            elseif apply(e) then n = n + 1 end
        end
    end
    if n > 0 then log("level %s loaded: re-applied %d remote events", pkg, n) end
    retry_pending()
end

-- wire format:  act <path> <fn>|<args>     destroy <path>     pfn <fn>|<args>
Coop.on("act", function(from, rest)
    local path, fnargs = rest:match("^(%S+) (.+)$")
    if not path then return end
    local fn, args = fnargs:match("^([^|]+)|?(.*)$")
    receive({ kind = "act", path = path, fn = fn, args = args }, from)
end)
Coop.on("destroy", function(from, path) receive({ kind = "destroy", path = path }, from) end)
Coop.on("died", function(from, how)
    local pl = Net.players[from]
    log("%s died (%s)", pl and pl.name or ("player " .. from), tostring(how))
end)
Coop.on("cfn", function(from, rest)
    local sub, fn, args = rest:match("^(%S+) ([^|]+)|?(.*)$")
    if sub then receive({ kind = "cfn", path = sub, fn = fn, args = args }, from) end
end)
Coop.on("pfn", function(from, rest)
    local fn, args = rest:match("^([^|]+)|?(.*)$")
    if fn then receive({ kind = "pfn", path = "pawn", fn = fn, args = args }, from) end
end)

local function send(e)
    if e.kind == "act" then Coop.send_event("act", e.path .. " " .. e.fn .. "|" .. (e.args or ""))
    elseif e.kind == "destroy" then Coop.send_event("destroy", e.path)
    elseif e.kind == "pfn" then Coop.send_event("pfn", e.fn .. "|" .. (e.args or ""))
    elseif e.kind == "cfn" then Coop.send_event("cfn", e.path .. " " .. e.fn .. "|" .. (e.args or "")) end
end

-- host sends everything that already happened to a late joiner
table.insert(P.Handlers.join, function(id, name)
    Coop.send_to(id, "lbeg", "1")    -- catch-up batch starts (ends with "lend" at the end of this file; see P.Fresh)
    local ret = Coop.returned and Coop.returned()                      -- (net 12-23: WE are back after a break: only what we did meanwhile, host or not)
    if not (Coop.is_host() or P.Resync or ret) or #Ledger == 0 then return end
    log("sending %s%d ledger events to %s", ret and "what is new of " or "", #Ledger, name)
    local sent_inv = {}     -- (core 12-22, C3: each item once - 3 players picking up the same item / rejoins kept every copy)
    for _, e in ipairs(Ledger) do
        local ik = e.kind == "cfn" and P.CHAPTER == 2 and e.fn .. "|" .. (e.args or "")
        if ret and (e.remote or not Coop.news(e.at)) then
        elseif ik and sent_inv[ik] then
        elseif e.kind == "act" then Coop.send_to(id, "act", e.path .. " " .. e.fn .. "|" .. (e.args or ""))
        elseif e.kind == "destroy" then Coop.send_to(id, "destroy", e.path)
        elseif e.kind == "pfn" then Coop.send_to(id, "pfn", e.fn .. "|" .. (e.args or ""))
        elseif e.kind == "cfn" then if ik then sent_inv[ik] = true end; Coop.send_to(id, "cfn", e.path .. " " .. e.fn .. "|" .. (e.args or "")) end
    end
    local p = pawn()
    if p then
        if try(function() return p["hasRightHand?"] end) then Coop.send_to(id, "hand", "R") end
        if try(function() return p["hasLeftHand?"] end) then Coop.send_to(id, "hand", "L") end
    end
end)

----------------------------------------------------------- local hooks
local ACT_FNS = { "DoorOpen", "DoorClose", "UpdateLightPads", "UpdateVolume", "DestroyDoor", "Left", "Right", "Stop",
    "Deactivate", "LockDoor", "ButtonUp", "ButtonDown", "ButtonLeft", "ButtonRight", "GrabButton",
    "ToyMachineOne", "ToyMachineTwo", "ToyMachineThree", "ElectricalInterface",
    "Trigger Checkpoint", "Save New Checkpoint",     -- hooked to know our own checkpoint (LOCAL_CP); never shared
    "Remove3DItemFromPlayerInventory" }              -- Chapter 2: a door/slot used up an inventory item
local ACT_SET = {}
for _, f in ipairs(ACT_FNS) do ACT_SET[f] = true end
-- 1.7.7: Chapter 2 puts the whole activation interface on ~50 generic classes (particles, screens, pipes...).
-- Hooking all 19 functions on each cost ~900 RegisterHook calls (1.5-6 ms each) = the 2-3 s freezes. A trace of
-- real CH2 play used only these four everywhere; the rest is hooked only on classes whose name fits them.
local HQ = { reg = {}, defer = false }   -- 1.7.7 hook helpers (one local: this chunk is at the 200-locals limit)
HQ.ALWAYS = { DoorOpen = true, DoorClose = true, Deactivate = true, ElectricalInterface = true,
    ["Trigger Checkpoint"] = true, ["Save New Checkpoint"] = true, Remove3DItemFromPlayerInventory = true }
HQ.WORDS = { "Rising", "Crane", "Machine", "Claw", "Platform", "Door", "Gate", "Light", "Volume",
    "Conveyor", "Elevator", "Lift", "Train", "Button", "Lever", "Switch", "Pad" }
function HQ.wanted(cname, fname)
    if HQ.ALWAYS[fname] then return true end
    if P.CHAPTER == 1 and not (Config.ch1_act_filter == true or Config.ch1_act_filter == "true") then return true end   -- CH1: all (traces cover only parts)
    -- Chapter 1 traces also used LockDoor and ToyMachineOne (Make-A-Friend) - kept everywhere there
    if P.CHAPTER == 1 and (fname == "LockDoor" or fname:find("^ToyMachine")) then return true end
    if P.CHAPTER ~= 1 and P.CHAPTER ~= 2 then return true end
    if Config.all_act_fns == true or Config.all_act_fns == "true" or Config.ch2_all_act_fns == true
        or Config.ch2_all_act_fns == "true" then return true end
    local short = cname:match("[%.:]([^%.:]+)$") or cname
    for _, w in ipairs(HQ.WORDS) do if short:find(w, 1, true) then return true end end
    return false
end
-- Chapter 2 doors: any of these on a DoorBP/DoorChildBP means "this door is being opened". Shared as a
-- single CoopOpenDoor event (replaying DoorOpen/Remove3DItem alone does not swing the door, and replaying
-- Remove3DItem took the other player's key away).
local DOOR_FNS = { "DoorInteraction", "DoorOpen", "Force Door Open", "Force Interact", "Force ParentInteraction",
    "On Door Interact Door", "On Door Interact Left", "Remove3DItemFromPlayerInventory", "On Interact",
    -- Chapter 1 doors
    "Event Open Door", "UnlockAndOpenDoor", "Force Open Door", "Open Left Door Event", "Open Right Door Event" }
local CH1_DOOR_OPEN = { ["Event Open Door"] = true, UnlockAndOpenDoor = true, ["Open Left Door Event"] = true,
    ["Open Right Door Event"] = true, ["Force Open Door"] = true, ["Force Door Open"] = true }
local DOOR_SET = {}
for _, f in ipairs(DOOR_FNS) do DOOR_SET[f] = true end
local function is_door_class(cname)
    return cname:find("/DoorBP%.") or cname:find("/DoorChildBP%.")                     -- Chapter 2
        or cname:find("/DoubleDoors%.") or cname:find("/SingleDoors_BP%.")             -- Chapter 1
end
-- Chapter 2 puzzle pieces: when a player does this locally, the other games run the object's own
-- "force" function (the puzzle step completes there without needing the item/hands).
local REMAP = {
    BP_FurnaceDoor_C = { ["On Interact"] = "ForceOpen" },
    BP_FurnaceDoor_Left_C = { ["On Interact"] = "ForceOpen" },
    BP_GearMachineControlledDoor_C = { ["On Interact"] = "ForcePlace" },
    BP_MoldInsertSlot_C = { ["On Interact"] = "ForcePlace" },
    BP_ToyMachineGear_C = { ["On Interact"] = "ForcePlaceItem" },
    -- (Paint_CartridgeSlot_C: by state, see P.Mold)
    -- 1.9.7: the code taken out of Mommy's hand (after Musical Memory / Wack-A-Wuggy): only the item was shared, so the friends'
    -- Mommy kept her empty hand there and the way on stayed shut (this event also unlocks the vent - verified live 2026-12-17, no params)
    BP_Mommy_SimonInstructions_C = { CodeHasBeenPickedUp = "CodeHasBeenPickedUp" },
    BP_Mommy_WhackAHuggyDialogue_C = { ["Picked It Up"] = "Picked It Up" },
    GarageLever_C = { ["Pull Down"] = "ForcePullDown" },
    BP_MoveableCart_C = { SmashBoards = "SmashBoards", SnapToPlace = "SnapToPlace" },
    TrainGoLever_C = { Activated = "Activated" },                 -- Game Station train levers (1.4.8)
    -- Chapter 1
    SecurityPadInteractionBP_C = { OpenDoors = { "Force Correct Code", "b:1" } },   -- (takes one bool: true opens)
    LeftHandAccessPad_C = { ["Activate Blueprints"] = "Force Complete",
        ["Activate With Hand"] = "Activate With Hand", ["Deactivate With Hand"] = "Deactivate With Hand",
        -- power room scanner: the hand on it shorts the power out (then the power puzzle) - same short for everyone
        ["Short Circuit Event"] = "Short Circuit Event" },
    EventRaiseLowerDoors_C = { DoorOpen = "Force Door Open" },     -- roll-up doors (see P.RaiseDoor)
    -- power room: the solved power puzzle runs its whole chain (scanner power, lights, Huggy, doors, streaming)
    -- from this one event; sending its nested calls one by one didn't power anything for the others
    PowerConnector_Master_C = { ["On Powered_Event"] = "On Powered_Event" },
    -- 1.8.6: the glow of the power poles the cable runs past / of the breaker coils (CH1 + CH2 PowerConduit): the
    -- friends see the poles light up and go out with the player's cable (live only, see LIVE_ONLY_FNS)
    -- (its receiver's OnBeginPower / OnEndPower handlers, no params: _0 lights the sphere + light (10000), _2 puts
    -- them out - both verified live in CH1 2026-12-03; "Conduit Charge" alone changed nothing visible)
    PowerConduit_C = { ["BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_0_OnPowerChange__DelegateSignature"] = "BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_0_OnPowerChange__DelegateSignature",
        ["BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_2_OnPowerChange__DelegateSignature"] = "BndEvt__PowerConduit_PowerReceiver_K2Node_ComponentBoundEvent_2_OnPowerChange__DelegateSignature",
        -- Chapter 2's PowerConduit (no receiver component): blue glow + light 10000 on / off, verified live 2026-12-03
        ["Activate Conduit FX"] = "Activate Conduit FX", ["Deactivate Conduit FX"] = "Deactivate Conduit FX" },
    PowerBreakers_BP_C = { ActivateElectricSphere = "ActivateElectricSphere", DeactivateElectricSphere = "DeactivateElectricSphere" },
    -- Chapter 2 rising platforms driven by a pole (UsePowerConduit): the cable through the pole lifts them, out of
    -- it they sink again - both handlers (no params) verified live 2026-12-03 (Powered, rises 0 -> 161 / back to 0)
    -- Chapter 2 power gates a pole raises when the cable runs through it (they cut a cable left in them): verified
    -- live 2026-12-03 ("Activate Power Gate" -> gate mesh Z -180 -> 0)
    PowerGate_Cancellator_BP_C = { ["Activate Power Gate"] = "Activate Power Gate", ["Deactivate Power Gate"] = "Deactivate Power Gate" },
    ElectricalRisingPlatform_C = { ["BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_0_OnActivate__DelegateSignature"] = "BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_0_OnActivate__DelegateSignature", ["BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_1_OnDeactivate__DelegateSignature"] = "BndEvt__ElectricalRisingPlatform_PowerConduit_K2Node_ComponentBoundEvent_1_OnDeactivate__DelegateSignature" },
    -- Make-A-Friend / vent puzzle: the vent doors the Huggy chase and the vent puzzle open
    OpenVentDoor_C = { ["Open Door"] = "Open Door" },
    -- Make-A-Friend: a lever opens its toy tube, which then sends the parts down the track
    BP_ToyTube_C = { ["Open Container Door"] = "Open Container Door" },
    -- 1.8.8 (sync census): power room - the cover in front of the breakers a player tears off with the hand falls
    -- off for the friends too (ActivateDoorPhysics, no params: the cover drops to the floor, verified live 2026-12-03)
    BreakerDoor_BP_C = { ActivateDoorPhysics = "ActivateDoorPhysics" },
}
local function short_class(cname) return cname and cname:match("([^%.]+)$") end
local REMAP_TARGETS = {}
-- a target is a function name, or { name, encoded args } when the force function takes parameters
for _, m in pairs(REMAP) do for _, fn in pairs(m) do REMAP_TARGETS[type(fn) == "table" and fn[1] or fn] = true end end
-- (finale 12-22, F1 "32 -> 34, no checkpoint 33", LIVE): checkpoint 33 is saved ONLY by the toy machine's insert handler
-- (BP_ToyMachineGear.OnItemInsert_ActivationHandler -> SaveCheckpointOnInteract6_11 + EventRaiseLowerDoors2_2). Its "On Interact" went
-- out as ForcePlaceItem on every E, also with no gear in hand (LIVE: the friend's machine showed a gear nobody had put in - his own
-- insert was impossible after that), and ForcePlaceItem runs no handler (LIVE: no checkpoint 33 there). Now only the real insert (its
-- handler ran) is sent; a friend at that machine (40 m, before checkpoint 33) runs the insert too: gear, doors, checkpoint 33 like the
-- one who put it in. Farther away: the gear only (the checkpoint follow brings them to 33).
P.ToyGear = { CLS = "BP_ToyMachineGear_C", NEAR = 4000 }
function P.ToyGear.apply(e)
    local a = find_actor(e.path)
    if not a then return false end
    if try(function() return a.Placed:IsVisible() end) == true then return true end   -- (placed here already)
    local p = pawn()
    local me, at = p and try(function() return p:K2_GetActorLocation() end), try(function() return a:K2_GetActorLocation() end)
    local near = me and at and not Game.dead and LOCAL_CP < 33 and (me.X - at.X) ^ 2 + (me.Y - at.Y) ^ 2 + (me.Z - at.Z) ^ 2 < P.ToyGear.NEAR ^ 2
    local path = e.path
    P.late(function()
        local a2 = find_actor(path)
        if not a2 or try(function() return a2.Placed:IsVisible() end) == true then return end
        local was = CP_MAX
        replaying = replaying + 1
        local ok, err = pcall(function() a2:ForcePlaceItem(); if near then a2.OnItemInsert_ActivationHandler:RunAll() end end)
        replaying = replaying - 1
        if near and CP_MAX > was and CP_MAX > LOCAL_CP then LOCAL_CP, P.LocalCpAt = CP_MAX, P.game_time(); log("checkpoint %d reached (the friend's gear insert ran here)", LOCAL_CP) end   -- (saved inside the replay: ours)
        log("finale: friend put the gear into %s: placed here too%s (%s)", path:match("([^.]+)$") or path, near and ", its insert run (checkpoint 33)" or "", ok and "ok" or tostring(err))
    end, "toy gear")
    return true
end
-- (second 12-23, REAL 3 windows) the furnace's mold slot and the gear doors: every E was sent as ForcePlace, also without the mold / gear in the
-- bag (the friends saw one in the slot, a gear door even opened), and ForcePlace only SHOWS the mold: what the real insert also does - tell the
-- furnace (PrereqHandler) - was missing, so only the inserter's furnace cast the gear. Sent now when it is really in; the friends' slot gets all of it
P.Sock = { CLS = {
    BP_MoldInsertSlot_C = { full = function(a) return a.Placed.bHiddenInGame == false end, prereqs = true },
    BP_GearMachineControlledDoor_C = { full = function(a) return a.HasGear == true end } } }
function P.Sock.spec(a) return P.Sock.CLS[try(function() return a:GetClass():GetFName():ToString() end) or ""] end
function P.Sock.apply(e)
    local a = find_actor(e.path)
    local sp = a and P.Sock.spec(a)
    if not sp then return a ~= nil end                       -- (not loaded: later)
    if try(sp.full, a) == true then return true end
    local path = e.path
    P.late(function()
        local a2 = find_actor(path)
        if not a2 or try(sp.full, a2) == true then return end
        replaying = replaying + 1
        local ok, err = pcall(function()
            if sp.prereqs then a2.PrereqHandler:RunAllPrereqs() end
            a2:ForcePlace()
            local it, p = a2.Correct3DInventoryItem, pawn()
            if p and it:IsValid() then P.Scan2.take(p, it:GetFName():ToString()) end
        end)
        replaying = replaying - 1
        log("finale: friend put it into %s: in here too (%s)", path:match("([^.]+)$") or path, ok and "ok" or tostring(err))
    end, "socket")
    return true
end
local DESTROY_OK = { "pickup", "3ditem", "item", "collect", "vhs", "key", "tape", "trophy", "battery", "hand", "web", "vent", "breaker" }
-- player inventory mutators: replicated to every other player's own pawn
local INV_FNS = { "Add Stored Item In Inventory", "Remove Item From Inventory", "Remove Stored Item From Inventory" }
local DEATH_SET = { DeathCam = 1, DeathScreenUI = 1, DeathCamVents = 1, Limondeath = 1, DeathLimon = 1 }
local INV_SET = {}
for _, f in ipairs(INV_FNS) do INV_SET[f] = true end
-- Chapter 2 inventory: the player's PlayerInventoryComponent collects 3D items (replicated as "cfn")
local COMP_INV_SET = { Collect3DInventoryItem = true }
-- Chapter 2 pickups: the item in the world is collected -> remove it for everyone
local PICKUP_SET = { Collect3DItem = true, ForceCollect3DItem = true }
local TRACE_FNS = { "Load Levels", "Trigger Checkpoint", "Save New Checkpoint", "On Interact", "Load Checkpoint",
    "Pick Up Object", "Activate Right Hand", "Activate Left Hand", "DeathCam", "DeathScreenUI", "DeathCamVents",
    "Limondeath", "GrabPackInteraction", "DoorInteraction", "On Checkpoint Loaded", "Update Level" }
-- anything with these words in its name is traced too (to discover inventory/hotbar plumbing)
local TRACE_WORDS = { "inventory", "hotbar", "item", "pickup", "pick up", "store", "equip" }
local SKIP_FN = { ExecuteUbergraph = 1, UserConstructionScript = 1, ReceiveTick = 1, ReceiveBeginPlay = 1,
    ["Pick Up Update"] = 1, ["Store Standing On Objs"] = 1 }      -- per-frame in Chapter 2: not worth hooking

-- Which "On Interact" calls are world mechanisms (replayed on peers) vs personal pickups (not replayed;
-- their disappearance is synced instead). Matched against the actor's name. Overridable in config.txt.
local REPLAY_PATTERNS = {}
for p in tostring(Config.interact_replay or "Door,Grate,Vent,Lever,Button,Switch,Breaker,Claw,Machine,Gate,Elevator,Lift,Power,Fuse,Handle"):gmatch("[^,%s]+") do
    REPLAY_PATTERNS[#REPLAY_PATTERNS + 1] = p:lower()
end
local NO_REPLAY = { "tape", "vhs", "storage", "pickup", "battery", "hand", "item", "collect" }
local function replay_interact(path)
    local name = (path:match("%.([^.]+)$") or path):lower()
    -- the VHS recorder: a friend playing a tape plays it for you too - only when you are next to it (see apply)
    if name:find("vhsplayer", 1, true) then return true end
    if P.CHAPTER == 2 and name:find("cutout", 1, true) then return false end   -- 1.9.7: talking cut-outs: P.CutBtn (same line)
    -- 1.7.7: "hand" also matched crane/swing HANDLES - those are switches, not hand pickups
    local nh = name:gsub("handle", "")
    for _, p in ipairs(NO_REPLAY) do if nh:find(p, 1, true) then return false end end
    for _, p in ipairs(REPLAY_PATTERNS) do if name:find(p, 1, true) then return true end end
    return false
end

-- Level scripts (level blueprints like HUB_C) react to levers and switches: the Game Station lights are
-- HUB_C:OnLightLeverPulled, the game doors BndEvt__HUB_BP_PullLever_*_OnActivation. Those events are shared
-- like any activation. Not shared: overlap triggers (each player walks through their own), load/restore
-- events (each game restores its own state), animation callbacks (they follow from a shared event).
local LSA_SKIP = { "^load", "begin", "finish", "fade", "update", "overlap", "checkpoint", "close", "construction",
    "tick", "^receive", "^generic", "player", "level", "sequence", "^set ", "%?" }
local LSA_WANT = { "lever", "pulled", "switch", "button", "power", "light", "activat", "turnon", "turn on", "breaker", "fuse", "unlock", "rubble" }
lsa_fn = function(fname)
    local l = tostring(fname or ""):lower()
    if l:find("^bndevt__") then
        return (l:find("onactivation", 1, true) or l:find("on activat", 1, true) or l:find("onpull", 1, true)) ~= nil
            and not l:find("overlap", 1, true)
    end
    if l:find("__", 1, true) then return false end
    for _, w in ipairs(LSA_SKIP) do if l:find(w) then return false end end
    for _, w in ipairs(LSA_WANT) do if l:find(w, 1, true) then return true end end
    return false
end
local LsaClass = {}          -- class full name -> true for level script classes
local function is_level_script(cls, cname)
    if LsaClass[cname] ~= nil then return LsaClass[cname] end
    local r, sc = false, cls
    for _ = 1, 6 do
        sc = try(function() return sc:GetSuperStruct() end)
        if not valid(sc) then break end
        local n = try(function() return sc:GetFName():ToString() end)
        if n == "LevelScriptActor" then r = true; break end
        if n == "Actor" then break end
    end
    LsaClass[cname] = r
    return r
end

-- Saving a checkpoint makes the game stream that checkpoint's level set (Gamemode "Save New Checkpoint" ->
-- "Load Levels"/"Update Level"): replayed in a game whose player is somewhere else it unloaded the floor under
-- them and they fell to their death (seen: a friend's Whack-a-Wuggy checkpoint killed a player in Musical
-- Memory). Checkpoint saves/triggers are therefore never shared; following a friend goes through F6/C=n.
local function is_checkpoint_event(path, fn)
    return CP_FNS_ALL[fn] or (path and (path:find("Checkpoint", 1, true) ~= nil)) or false
end

remote_allowed = function(e)
    local base = e.path and (e.path:match("^([^#]+)#") or e.path)
    if e.kind == "act" then
        if not is_level_placed(e.path) then return false end
        if is_checkpoint_event(e.path, e.fn) then return false end
        if ACT_SET[e.fn] or REMAP_TARGETS[e.fn] then return true end
        if e.fn == "CoopOpenDoor" then
            local a = find_actor(e.path)
            return a == nil or is_door_class(fullpath(try(function() return a:GetClass() end)) or "") ~= nil
        end
        if e.fn == "On Interact" then return replay_interact(e.path) end
        if e.fn == "ForceScan" then return e.path:find("ToyScanner", 1, true) ~= nil end    -- (see apply)
        if e.fn == P.Lever.FN then return P.CHAPTER == 2 and e.path:find("PullLever", 1, true) ~= nil end
        if P.PullW and P.PullW.FORCE[e.fn] then return P.CHAPTER == 2 and P.PullW.allowed(e.path) end
        if lsa_fn(e.fn) then
            local a = find_actor(e.path)
            -- (12-30, REAL: the hall is not loaded for a friend who is still in Poppy's room - the light lever was thrown away there and the
            -- hall stayed dark for him. It waits for the area like a door does; not the bound events, they start scenes)
            if not a and P.CHAPTER == 2 and not e.fn:find("^BndEvt__") then
                local lv, s = e.path:match("%.([^.:]+):PersistentLevel%.(.+)_C_%d+$")
                return lv ~= nil and lv == s
            end
            local cls = a and try(function() return a:GetClass() end)
            return valid(cls) and is_level_script(cls, fullpath(cls) or "") or false
        end
        return false
    elseif e.kind == "cfn" then
        return COMP_INV_SET[e.fn] == true and e.path == "PlayerInventoryComponent"
    elseif e.kind == "pfn" then
        return INV_SET[e.fn] == true
    elseif e.kind == "destroy" then
        if not is_level_placed(e.path) or base:find("PlayerBP", 1, true) then return false end
        local name = (base:match("%.([^.]+)$") or ""):lower()
        local a = find_actor(e.path)
        local cls = a and (fullpath(try(function() return a:GetClass() end)) or "") or ""
        local l = (name .. " " .. cls):lower()
        for _, w in ipairs(DESTROY_OK) do if l:find(w, 1, true) then return true end end
        return false
    end
    return false
end

local hooked_classes = {}
local HookedFns = {}   -- "class:fn" for inventory/pickup-ish names (diagnostics)
local hook_count, hook_fail = 0, 0
local ctx_ok, ctx_fail = 0, 0

local function share_now(e)
    local key = ekey(e.kind, e.path, e.fn, e.args)
    ledger_add(e.kind, e.path, e.fn, e.args, false, e.kind == "pfn" or e.kind == "cfn")
    if e.kind ~= "pfn" and e.kind ~= "cfn" then
        if seen_recently(key) then
            if key:find("|On Interact|", 1, true) then mark(key) end   -- still the same held press
            trace("SEND skipped (sent recently): %s", key)
            return
        end
        mark(key)
        mark("out|" .. key)                         -- (its echo from the friend's game is dropped, see receive)
    end
    trace("SEND %s", key)
    send(e)
end

-- A hooked Blueprint function that fires many times a second (per-frame logic) is never one we need to
-- share, and running Lua for it every frame costs FPS. Count calls; past 25 a second it is ignored.
-- UE4SS runs Blueprint hooks AFTER the function body, so the calls a lever event makes (lights'
-- ElectricalInterface, door functions...) are seen BEFORE the event itself. Activations are therefore
-- collected for one frame: if a level-script event is among them, only that event is sent (the other games
-- run it and get the same chain), otherwise all of them.
local FrameQ = {}
local CP_FNS = { ["Trigger Checkpoint"] = true, ["Save New Checkpoint"] = true }
local function share(e)
    if e.kind == "act" and not CP_FNS[e.fn] then FrameQ[#FrameQ + 1] = e; return end
    share_now(e)
end
P.dev_share = share      -- (dev exec tests: send an event as if it happened here)
local function flush_shares()
    if #FrameQ == 0 then return end
    local q = FrameQ
    FrameQ = {}
    local lsa
    for _, e in ipairs(q) do if e.lsa then lsa = e end end      -- the last one seen is the outermost
    -- (ch1 12-24, REAL cable: the game runs "On Powered_Event" inside its own script, no hook sees it. Sent call by call the friends' puzzle stayed
    -- unsolved and the power room's door locked) everything on a puzzle's own switch-off list was switched off = that event alone, see REMAP
    if not lsa and P.CHAPTER == 1 and not (P.SpawnAt and P.game_time() - P.SpawnAt < 10) then
        local off
        for _, e in ipairs(q) do if e.fn == "Deactivate" then off = off or {}; off[e.path] = true end end
        for _, m in ipairs(off and try(FindAllOf, "PowerConnector_Master_C") or {}) do
            local n, miss = 0, false
            pcall(function() m["ActorsToDeactivate"]:ForEach(function(_, el)
                n = n + 1
                if not off[fullpath(el:get()) or ""] then miss = true end
            end) end)
            if n > 0 and not miss then lsa = { kind = "act", path = fullpath(m), fn = "On Powered_Event", args = "", lsa = true } end
        end
    end
    -- 1.7.7: a pressed button (On Interact) is the root of the calls it made: the friend's replay of the press
    -- runs them again, so sending them too applied every switch twice (toggles cancelled out)
    if not lsa then for _, e in ipairs(q) do if e.root then lsa = e end end end
    -- (the level script can run inside the checkpoint load, before its hook: checked again here)
    if lsa and lsa.fn:find("^ExecuteUbergraph") and P.SpawnAt and P.game_time() - P.SpawnAt < 10 then
        trace("level event %s during our checkpoint load: not shared", lsa.fn)
        return
    end
    -- a lever pull whose RunAll fired a BP_LevelEventTrigger (Molding Room): the friend's RunAll (P.Lever.apply)
    -- fires the same trigger and its level event - sending that level event too ran it twice there. Only the
    -- lever is sent then. (Without a trigger in the frame, e.g. HUB OnLightLeverPulled, both stay sent.)
    do
        local lev, trig = {}, false
        for _, e in ipairs(q) do
            if e.lever then lev[#lev + 1] = e end
            if e.path and e.path:find("LevelEventTrigger", 1, true) then trig = true end
        end
        if #lev > 0 and trig then
            for _, e in ipairs(lev) do share_now(e) end
            log("shared lever pull %s (%d nested calls incl. a level event trigger not sent)", lev[1].path:match("([^.]+)$") or "", #q - #lev)
            return
        end
    end
    if lsa then
        share_now(lsa)
        for _, e in ipairs(q) do if e.lever and e ~= lsa then share_now(e) end end   -- (1.9.6: see P.Lever)
        if #q > 1 then log("shared %s %s (%d nested calls not sent)", lsa.root and "press" or "level event", lsa.fn:sub(1, 60), #q - 1) end
    else
        for _, e in ipairs(q) do share_now(e) end
    end
end

local Hot, HotCount, HotSec = {}, {}, -1
local DISCOVER = Config.discover == true or Config.discover == "true"
-- recording a puzzle (config discover_classes=Name1,Name2 + trace_on.txt): every function of the classes whose
-- name contains one of these is hooked and traced, to see what the game really calls (not shared by this)
P.DiscoverCls = {}
do
    local list = tostring(Config.discover_classes or "")
    local f = io.open(P.MOD_DIR .. "\\discover.txt", "r")      -- (the launcher rewrites config.txt: a file of its own)
    if f then list = list .. "," .. (f:read("*a") or ""); f:close() end
    for w in list:gmatch("[^,%s]+") do P.DiscoverCls[#P.DiscoverCls + 1] = w:lower() end
end
local function on_local_call(cname, fnname, ctx, ...)
    local hk = cname .. ":" .. fnname
    if P.crumb then P.crumb("hook " .. hk:match("([^/]+)$")) end
    local pf = P.Perf
    if pf then pf.hooks = pf.hooks + 1; pf.by[hk] = (pf.by[hk] or 0) + 1 end
    if P.EndCut and P.EndCut.FN[fnname] and short_class(cname) == P.EndCut.CLASS then P.EndCut.fired(fnname); return end
    if P.FinCall and P.FinCall[fnname] and short_class(cname) == P.FinCall[fnname].cls then pcall(P.FinCall[fnname].fired, ctx, ...); return end   -- (finale 12-18)
    if Hot[hk] and os.clock() < Hot[hk] then return end   -- 1.7.7: for 60 s, not forever
    -- 1.9.6 (Chapter 1 crash at death / respawn: UE4SS+0x67881f, IsValid on a freed object, inside a Blueprint
    -- call during the reload): a hook can fire in the NEW world before the player tick or ClientRestart noticed it
    -- (e.g. "Load Checkpoint" -> replays -> pawn() on the old, freed player). The world is checked first here, the
    -- same check the tick makes - a change clears every cached object before anything below touches one.
    if P.CHAPTER == 1 and Game.world_check then pcall(Game.world_check) end
    -- Chapter 1 / 2 streaming volume (walking through it loads the next area): the volume may sit in an area
    -- that this very call unloads - reading it afterwards (its name, its level lists) read freed memory and
    -- crashed UE4SS for both players at the same spot. Its lists are read beforehand (P.cache_volumes); here
    -- only its address is compared (no engine read).
    if fnname == "Load Levels" and cname:find("LevelStreamingVolume", 1, true) then
        local okg, o = pcall(function() return ctx:get() end)
        local ad = okg and o and try(function() return tostring(o:GetAddress()) end)
        local v = ad and P.VolLists[ad]
        if v then pcall(claim_levels, v.load, true); pcall(claim_levels, v.unload, false) end
        P.hush(1.5)                         -- areas are changing now (see P.Quiet)
        if P.assets_changed then pcall(P.assets_changed) end   -- (main.lua: cached assets may be freed now)
        P.VolNeedScan = true
        return
    end
    if P.quiet() and not CP_FNS_ALL[fnname] and not DEATH_SET[fnname] then
        P.QuietDrops = (P.QuietDrops or 0) + 1      -- 1.7.7: counted (F11 / log) - these used to vanish silently
        trace("QUIET drop %s:%s", cname, fnname)
        return
    end
    local sec = math.floor(os.clock())
    if sec ~= HotSec then HotSec = sec; HotCount = {} end
    local c = (HotCount[hk] or 0) + 1
    HotCount[hk] = c
    if c > 25 and not DEATH_SET[fnname] and replaying == 0 then
        Hot[hk] = os.clock() + 60
        log("ignoring %s (called every frame)", hk)
        return
    end
    local obj
    local ok = pcall(function() obj = ctx:get() end)
    if not ok or not valid(obj) then ctx_fail = ctx_fail + 1; return end
    ctx_ok = ctx_ok + 1
    local path = actor_path(obj)
    local nparams = select("#", ...)
    local args, why = encode_args({ ... }, nparams)
    trace("CALL %s(%s) on %s%s", fnname, args or ("?" .. tostring(why)), tostring(path), replaying > 0 and " (replay)" or "")
    -- The local game is deciding what to stream: read exactly which maps from the caller's own lists,
    -- so maps we only hold for the other player are claimed as ours only when the game really asks.
    if path then
        if fnname == "Load Levels" and path:find("LevelStreamingVolume", 1, true) then
            claim_levels(name_array(obj, "LevelsToLoad"), true)
            claim_levels(name_array(obj, "LevelsToUnload"), false)
        elseif fnname == "Load Checkpoint" and path:find("PlayerCheckpoint", 1, true) then
            claim_levels(name_array(obj, "Levels"), true)
            -- we (re)spawn here: our world is at this checkpoint. Names: PlayerCheckpoint4, PlayerCheckpoint8-12
            -- (one spawn point for 8..12), PlayerCheckpoint26_11 (26)
            if replaying == 0 then
                local a, b = path:match("PlayerCheckpoint(%d+)%-(%d+)$")
                a = tonumber(a or path:match("PlayerCheckpoint(%d+)"))
                b = tonumber(b) or a
                if P.CHAPTER == 1 then      -- (ch1 12-24: its names are other numbers - 7 = checkpoint 6, 9 = 7, 10 = 8, 11 = 9: a friend's Load Game skipped Storage)
                    local gm = try(FindFirstOf, "Chapter1_Gamemode_C")
                    a = valid(gm) and tonumber(try(function() return gm.Checkpoint end)) or a
                    b = a
                end
                P.SpawnAt = P.game_time()       -- (level-script events of our own load are not shared: see LsaClass)
                if a then
                    local n2, was = (CP_MAX >= a and CP_MAX <= b) and CP_MAX or a, LOCAL_CP
                    if n2 ~= LOCAL_CP then P.LocalCpAt = P.game_time() end     -- (core 12-22: see P.replayed_behind)
                    LOCAL_CP = n2
                    log("spawned at checkpoint %d", LOCAL_CP)
                    if P.WW and P.WW.spawned then pcall(P.WW.spawned, LOCAL_CP) end
                    P.new_game_check(LOCAL_CP, was)
                    P.UnloadsSince = 0
                end
            end
        elseif ACT_SET[fnname] and path:find("StreamInLevel", 1, true) then
            claim_levels(name_array(obj, "Levels To Stream In"), true)
        end
    end
    if fnname == "Save New Checkpoint" and args then
        local n = cp_number(args)
        -- (a replayed checkpoint trigger saves a frame or two later, outside the replay: not ours)
        if n and replaying == 0 and n > LOCAL_CP and P.game_time() > RemoteCPUntil then
            LOCAL_CP, P.LocalCpAt = n, P.game_time()
            local t = math.floor(P.game_time())
            log("checkpoint %d reached at %d:%02d:%02d", n, t // 3600, t // 60 % 60, t % 60)
            -- split time (speedrun feel): session time when the checkpoint is reached
            if P.Stats and LOCAL_CP_SEEN then table.insert(P.Stats.splits, { n = n, t = t }) end
            if P.popup and LOCAL_CP_SEEN then pcall(P.popup, ("Checkpoint %d - %d:%02d:%02d"):format(n, t // 3600, t // 60 % 60, t % 60), "cp") end
            LOCAL_CP_SEEN = true
        end
        if n and n > CP_MAX then
            CP_MAX = n
            if P.CHAPTER == 1 and SHARE_CP1 and replaying == 0 and Coop.active() then Coop.send_event("cp1", tostring(n)) end
        elseif n and n < CP_MAX and (replaying > 0 or (P.CHAPTER == 1 and SHARE_CP1)) then
            CP_FIX = CP_MAX     -- an older trigger was replayed here / Chapter 1: keep the furthest saved
        end
    end
    if fnname == "RunAll" and P.Area and path then P.Area.look(path:match("([^:/.]+:PersistentLevel%.[^.]+)") or "RunAll") end      -- (world 12-23: boxes, minigame starts: same frame)
    if P.Scene and P.Scene.FN[fnname] and path then P.Scene.fired(path, fnname, args); return end
    if replaying > 0 or not (Coop.active() or Coop.away()) or not path then return end      -- (modreview 12-23: away = into the ledger, see Coop.away)
    if is_checkpoint_event(path, fnname) then return end      -- see is_checkpoint_event
    if P.no_share(path, fnname) then return end              -- see P.no_share
    if fnname == "RunAll" then
        -- 1.9.6: Chapter 2 pull levers (BP_PullLever_C): their pull runs ActivationHandler_OnPull:RunAll, which switches
        -- every target on (Molding Room: lamps, the green power sender, the first machine button). Only some of those
        -- calls were shareable (the lamps' own calls never are, see P.no_share) and the lever itself never moved for
        -- the friends ("lever pulls not shared", "lights not on for the friend", beta 2026-12-16). The pull is sent
        -- as one event; the friends pull their lever down and run the same RunAll (P.Lever.apply)
        local lp, comp = path:match("^(.+PersistentLevel%.[^.]*PullLever[^.]*)%.([%w_]+)$")
        if lp and comp == "ActivationHandler_OnPull" and SYNC_ACT and is_level_placed(lp) then
            share({ kind = "act", path = lp, fn = P.Lever.FN, args = "", root = true, lever = true })
        end
        local tg = P.CHAPTER == 2 and path:match("^(.+PersistentLevel%.BP_ToyMachineGear[^.]*)%.OnItemInsert_ActivationHandler$")   -- (see P.ToyGear)
        if tg and SYNC_ACT and is_level_placed(tg) then share({ kind = "act", path = tg, fn = "ForcePlaceItem", args = "" }); log("finale: gear put into %s here: shared", tg:match("([^.]+)$")) end
        return
    end
    if fnname == "Pick Up Object" and cname:find("/Breakers%.") and P.Brk then     -- Storage breakers (see P.Brk)
        pcall(P.Brk.picked, obj)
        return
    end
    -- Chapter 1: the player picked something up (Huggy's key, a tape, the Make-A-Friend toy...): the player's
    -- "Pick Up Object" names the object's pickup component -> that object disappears for everyone (the item
    -- itself reaches the others through the inventory / key sync)
    if P.CHAPTER == 1 and fnname == "Pick Up Object" and cname:find("PlayerBP", 1, true) and args then
        local apath = args:match("^o:(.+)%.[%w_]+$")
        if apath and is_level_placed(apath) and SYNC_DESTROY then
            -- only when it really went away (the game also "picks up" things it keeps: the code pad was removed
            -- for everyone in 1.7.0) - checked a moment later in P.PickCheck
            P.PickCheck[apath] = P.game_time() + 1.0
        elseif apath and SYNC_DESTROY then
            -- spawned by the game (breakers, the Make-A-Friend doll...): names differ in every game -> the others
            -- remove the nearest one of the same class around where we are
            local o = try(StaticFindObject, apath)
            local cls = o and try(function() return o:GetClass():GetFName():ToString() end)
            if cls and cls:find("^Breakers") and P.Brk then pcall(P.Brk.picked, o); return end   -- (P.Brk: by spawn point)
            local me = try(function() return obj:K2_GetActorLocation() end)
            if cls and me and cls:match("^[%w_]+$") then
                Coop.send_event("pickcls", ("%s %d %d %d"):format(cls, math.floor(me.X), math.floor(me.Y), math.floor(me.Z)))
                log("picked up a spawned %s: removed for everyone", cls)
            end
        end
        return
    end

    if DEATH_SET[fnname] and cname:find("PlayerBP", 1, true) then
        if not Game.dead then
            Game.dead = true
            P.hush(P.Quiet.MAX_DEATH)                -- the level reloads soon (until then: quiet, see P.Quiet)
            Coop.send_event("died", fnname)
            log("you died (%s) - your friends see you fall", fnname)
        end
        return
    end
    if INV_SET[fnname] and cname:find("PlayerBP", 1, true) then
        if fnname == "Add Stored Item In Inventory" then P.LastAddAt = P.game_time() end   -- (a real pickup: P.PickCheck)
        -- 1.9.6: hooks run AFTER the function body, so the tape a recorder takes is removed (this hook) BEFORE
        -- the recorder's own "On Interact" hook runs: remembered here, used there (see "On Interact")
        if fnname == "Remove Stored Item From Inventory" then
            P.LastRemove = { name = tostring(args or ""):match("^s:([%w_]+)$"), t = P.game_time() }
        end
        -- Chapter 1 Make-A-Friend toy scanner: the doll left the inventory = it was put on the scanner here ->
        -- the friends' scanners scan it too (ForceScan: the toy shows up on the scanner, the scan runs, the door
        -- opens - see apply). Before 1.9.6 only the door was synced: the other player saw an empty scanner.
        if fnname == "Remove Stored Item From Inventory" and P.CHAPTER == 1 and SYNC_ACT
            and tostring(args or "") == "s:ScannerDoll" then
            local sc = try(FindFirstOf, "ToyScanner_C")
            local sp = valid(sc) and fullpath(sc)
            if sp and is_level_placed(sp) then
                share({ kind = "act", path = sp, fn = "ForceScan", args = "" })
                log("toy put on %s: shared", sp:match("([^.]+)$") or sp)
            end
        end
        -- (the game puts the doll back after a scan: not sent when the scan was a friend's, see apply ForceScan)
        if fnname == "Add Stored Item In Inventory" and P.ScanEcho and P.game_time() - P.ScanEcho < 12
            and tostring(args or ""):find("ScannerDoll", 1, true) then
            trace("inventory: doll back after a friend's scan - not sent")
            return
        end
        local vt = fnname == "Remove Stored Item From Inventory" and tostring(args or ""):match("^s:(VHS[%w_]*)$")
        if vt and P.VhsPress and P.game_time() - P.VhsPress.t < 2 and SYNC_ACT then
            share({ kind = "act", path = P.VhsPress.path, fn = "On Interact", args = "a:" })
            log("tape %s put in %s: shared", vt, P.VhsPress.path:match("([^.]+)$") or "")
            P.VhsPress = nil
        end
        if not SYNC_INV then return end
        local rn = fnname == "Remove Stored Item From Inventory" and tostring(args or ""):match("^s:([%w_]+)$")
        if rn and P.InvEcho[rn] and P.game_time() - P.InvEcho[rn] < 3 then
            trace("inventory: %s moved after a friend's add - not sent back", rn)
            return
        end
        if not args then log("inventory %s not shareable: %s", fnname, tostring(why)); return end
        share({ kind = "pfn", path = "pawn", fn = fnname, args = args })
        log("shared inventory change: %s", fnname)
        return
    end
    if COMP_INV_SET[fnname] then
        -- runs on a component of OUR player: "...PlayerBP_C_2147482413.PlayerInventoryComponent"
        -- the component's owner, looked up fresh: this can fire while a level loads (inventory restored
        -- from the save), when the cached pawn may already be freed
        local pp = fullpath(try(function() return obj:GetOwner() end))
        local sub = pp and path:sub(1, #pp + 1) == pp .. "." and path:sub(#pp + 2) or path:match("PlayerBP[%w_]*%.(.+)$")
        if not SYNC_INV or not sub then return end
        if not args then log("inventory %s not shareable: %s", fnname, tostring(why)); return end
        share({ kind = "cfn", path = sub, fn = fnname, args = args })
        log("shared inventory change: %s", fnname)
        if P.CHAPTER == 2 and P.Web and args:find("TrainCodePart3", 1, true) then pcall(P.Web.mine) end   -- (finale 12-22, F3)
        return
    end
    if LsaClass[cname] and lsa_fn(fnname) then
        -- what a level script runs while OUR game loads a checkpoint (respawn, Load Game) puts the player at that
        -- checkpoint: sent to a friend it moved them there from wherever they were (Noah was put back to the
        -- power room whenever the other player respawned). The game loads the checkpoint before the world change
        -- is noticed (P.Quiet starts too late), so: nothing for 10 s after our own spawn.
        if P.SpawnAt and P.game_time() - P.SpawnAt < 10 then
            trace("level event %s during our checkpoint load: not shared", fnname)
            return
        end
        if SYNC_ACT and args and is_level_placed(path) then
            share({ kind = "act", path = path, fn = fnname, args = args, lsa = true })
        end
        return
    end
    local rm = REMAP[short_class(cname)]
    if rm and rm[fnname] then
        -- (a scan / door a friend started here finishes by itself: don't send its RESULTS back - the scan
        -- itself, hand on / off, is always sent: a friend's power event must never block our own scan)
        local sc = short_class(cname)
        if P.CHAPTER == 2 and sc == P.ToyGear.CLS then return end   -- (finale 12-22: sent by its insert handler, see P.ToyGear)
        if P.CHAPTER == 2 and P.Sock.CLS[sc] and try(P.Sock.CLS[sc].full, obj) ~= true then return end      -- (second 12-23: pressed without the item)
        if P.CHAPTER == 1 and sc == P.RaiseDoor.CLASS
            and (P.game_time() - P.Pad.remote_at < P.Pad.ECHO or P.RaiseDoor.remote[path]) then return end
        if sc == P.Pad.CLASS and fnname == "Activate Blueprints" then
            if P.Pad.done[path] then return end
            P.Pad.done[path] = true
        end
        if SYNC_ACT and is_level_placed(path) then
            local tgt = rm[fnname]
            -- (the power event is sent alone: what it triggered this frame runs from it in the other games)
            share({ kind = "act", path = path, fn = type(tgt) == "table" and tgt[1] or tgt, args = type(tgt) == "table" and tgt[2] or "",
                lsa = (sc == "PowerConnector_Master_C" or fnname == "Short Circuit Event") or nil })
        end
        return
    end
    -- Chapter 2 doors are synced by the leaves' real rotation (pose sync in coop_extra); replaying
    -- their functions would snap them open the wrong way and would use up the other player's key.
    if DOOR_SET[fnname] and is_door_class(cname) then
        -- Chapter 1 doors: a player opened it (by hand, with a key, a code...) -> the other games run the
        -- door's own "force open" (opens a locked door without needing the key there)
        -- 1.9.6: a single door that stands open closes again with E through the same "Event Open Door" (seen live:
        -- close sound, then AllowOpenDoor) - that is no opening: the friends' copy follows the closing leaf through
        -- pose sync (coop_extra), a "force open" there would only fling it open again. canLeftDoorReverse? is true
        -- while the door stands open; the game flips it only when the swing ends (AllowOpenDoor/AllowCloseDoor ~1 s
        -- later), so here it still tells what the door was before this press
        if P.CHAPTER == 1 and fnname == "Event Open Door" and cname:find("/SingleDoors_BP%.")
            and try(function() return obj["canLeftDoorReverse?"] end) == true then
            trace("door %s closed by the player: not sent as an opening", path)
            return
        end
        if P.CHAPTER == 1 and SYNC_ACT and CH1_DOOR_OPEN[fnname] and is_level_placed(path) then
            share({ kind = "act", path = path, fn = "CoopOpenDoor", args = "" })
        end
        return
    end
    if PICKUP_SET[fnname] and is_level_placed(path) then
        watch_actor(path)
        if SYNC_DESTROY then share({ kind = "destroy", path = path }) end
        return
    end
    if fnname == "On Interact" and is_level_placed(path) then
        watch_actor(path)
        -- the VHS recorder's On Interact has a list parameter (Chapter 1 can't send lists): it is never read
        -- by the recorder, so it is sent empty - then a friend's tape plays in everyone's game
        if P.CHAPTER == 1 and path:find("VHSPlayerBP", 1, true) then
            -- Chapter 1 recorder: pressing it without the right tape does nothing - sent only when it really
            -- took a tape from the inventory right then. 1.9.6: that "Remove Stored Item" hook runs BEFORE this
            -- one (hooks run after the body) - before, the tape was never shared (P.VhsPress came too late)
            local lr = P.LastRemove
            if lr and lr.name and lr.name:find("^VHS") and P.game_time() - lr.t < 1.0 then
                P.LastRemove = nil
                if SYNC_ACT then
                    share({ kind = "act", path = path, fn = "On Interact", args = "a:" })
                    log("tape %s put in %s: shared", lr.name, path:match("([^.]+)$") or "")
                end
                return
            end
            P.VhsPress = { path = path, t = P.game_time() }
            return
        end
        -- Chapter 1 tapes (VHS_BP*): the tape often stays in the world (hidden) for longer than the watch
        -- above -> it never got removed for the friend. Picked up = it went into the inventory right then
        -- (checked a moment later in P.PickCheck, like "Pick Up Object")
        if P.CHAPTER == 1 and SYNC_DESTROY and path:find("VHS", 1, true) then
            P.PickCheck[path] = P.game_time() + 1.0
            return
        end
        if P.VhsIn and P.CHAPTER == 2 and path:find("VHSPlayerBP", 1, true) then P.VhsIn.look = { path = path, t = P.game_time() } end
        if SYNC_ACT and replay_interact(path) and args then
            share({ kind = "act", path = path, fn = fnname, args = args, root = true })
        end
        return
    end
    -- Chapter 2 streams areas in/out with ToggleStreamingLevelVisibility triggers. Each game must run its
    -- own (replaying a "hide" could empty the area the other player is standing in); the level sync
    -- module keeps whatever any player needs loaded.
    if path:find("ToggleStreamingLevelVisibility", 1, true) then
        if protect_levels then pcall(protect_levels, path) end
        if P.CHAPTER == 2 and P.Ahead then P.Ahead.at = -1 end   -- (finale 12-20: look at once, see P.Ahead)
        return
    end
    if SYNC_ACT and ACT_SET[fnname] and is_level_placed(path) then
        if path:find("GrabPackDoor", 1, true) then return end      -- (the GrabPack box: see receive)
        if not args then trace("  not replicable: %s", tostring(why)); return end
        share({ kind = "act", path = path, fn = fnname, args = args })
    end
end

local seen_class_addr = {}
-- 1.7.7: class addresses are reused after a level unloads: a class of a new area at an old address was never
-- hooked. (HookedPath still keeps every function from being registered twice.)
local HookedPath = {}        -- "class path:function" -> registered once for the whole session
function HQ.forget(names)
    if not next(names) then return end
    local lever = names[P.Lever.HOOK:match("^(.+):")]      -- (modreview 12-23: this hook is queued by the lever classes, see hook_class)
    for k in pairs(hooked_classes) do if names[k:match("^(.*)@") or k] or (lever and k:find("PullLever", 1, true)) then hooked_classes[k] = nil end end
    for ad, n in pairs(seen_class_addr) do if names[n] or (lever and n:find("PullLever", 1, true)) then seen_class_addr[ad] = nil end end
end
table.insert(P.Handlers.unload, function()
    seen_class_addr = {}
    -- queued registrations belong to the old levels: drop them (they can be queued again later)
    -- (first 12-23, LIVE 3 windows) ... but hook_class skips a class it has seen before (hooked_classes, name + address), and a reloaded class often gets
    -- the same address: what was dropped here was never hooked again in this session - nothing of it was sent to the friends any more, other
    -- functions in every game (Mommy's code after Musical Memory: the two friends stayed locked in the arena). Forgotten there too now
    local gone = {}
    for _, r in ipairs(HQ.reg) do HookedPath[r[1] .. ":" .. r[2]] = nil; gone[r[1]] = true end
    for _, r in ipairs(HQ.retry or {}) do gone[r[1]] = true end        -- (modreview 12-23: these too, else the class is skipped at the same address)
    HQ.forget(gone)
    HQ.reg, HQ.npri = {}, 0
    HQ.retry = nil       -- (the next census queues them again; HQ.niltried makes that the last try)
end)
-- 1.7.7: RegisterHook calls waiting to be made, a few per frame (each costs 1.5-6 ms - a whole class at once was
-- 30-110 ms, a burst of classes whole seconds)
-- every failed RegisterHook leaks a little C stack inside UE4SS 3.0.1 (enough of them: "C stack overflow" and
-- the mod stops): a function that failed is never tried again, and after 20 failures in a session no new hooks
HQ.nfail, HQ.stop = 0, false
-- 1.9.6: the queue is in two parts - first everything that is not one of the generic activation-interface functions
-- (checkpoints, doors, inventory, pickups, level scripts, ElectricalInterface/Deactivate/DoorOpen/DoorClose...),
-- then the rest of the interface (Left, Right, ButtonUp, ToyMachineOne... on ~30 classes each, ~450 hooks).
-- Nothing is left out; the hooks sync uses most come first (they waited behind the interface ones before).
HQ.npri = 0
function HQ.queue(c, f)
    if ACT_SET[f] and not HQ.ALWAYS[f] then HQ.reg[#HQ.reg + 1] = { c, f }
    else HQ.npri = HQ.npri + 1; table.insert(HQ.reg, HQ.npri, { c, f }) end
end
function HQ.register(cname, fname)
    local hp = cname .. ":" .. fname
    if HQ.stop then return end
    if HQ.hold and os.clock() < HQ.hold then HQ.queue(cname, fname); return end      -- (12-20: see below, waits in the queue)
    -- the class may have streamed out since it was queued: a failed RegisterHook inside UE4SS leaks C stack
    -- (after ~40 of them: "C stack overflow" and the mod stops working) - only register a live function
    local fo = try(StaticFindObject, hp)
    local flags = valid(fo) and try(function() return fo:GetFunctionFlags() end)
    if not flags or flags == 0 then HookedPath[hp] = nil; HQ.forget({ [cname] = true }); return end      -- (its class comes again: hooked then)
    local ok, err = pcall(RegisterHook, hp, function(ctx, ...)
        -- inside a game call: actor_path must not call engine functions (see actor_path)
        P.InHook = (P.InHook or 0) + 1
        local ok2, err2 = pcall(on_local_call, cname, fname, ctx, ...)
        P.InHook = P.InHook - 1
        -- 1.8.5: never re-raise inside a game call - it becomes a C++ exception through ProcessEvent (crash)
        if not ok2 then
            HQ.errs = (HQ.errs or 0) + 1
            if HQ.errs <= 20 then log("hook error %s:%s: %s", tostring(cname), tostring(fname), tostring(err2)) end
        end
    end)
    -- (CH2 12-17: a blueprint function of a class still being streamed in has no code yet (UFunction::Func 0x0); UE4SS then
    -- only logs "unable to register a hook" and returns nothing - no Lua error, so this was counted as hooked while each
    -- one leaked C stack: 37 of them right after a load -> "C stack overflow", mod dead. Now it counts as a failure.)
    if ok and P.CHAPTER == 2 and err == nil then ok = false end
    -- (fix 12-18: "returned nothing" = class not linked yet: own counter, not the session stop of real errors;
    -- the function is tried once more ~5 s later, a 2nd such failure keeps it unhooked)
    if not ok and P.CHAPTER == 2 and err == nil then
        -- (12-20, live: 36 such failures within one second on a busy PC = "C stack overflow", mod dead: after one the whole queue waits)
        HQ.hold = os.clock() + 3
        HQ.nnil = (HQ.nnil or 0) + 1; hook_fail = hook_fail + 1
        HQ.niltried = HQ.niltried or {}
        if HQ.niltried[hp] then HookedPath[hp] = true; log("hook not linked again (not retried): %s", hp:match("([^/]+)$") or hp)
        else
            HQ.niltried[hp] = true; HookedPath[hp] = nil
            HQ.retry = HQ.retry or {}; HQ.retry[#HQ.retry + 1] = { cname, fname, os.clock() + 5 }
        end
        if HQ.nnil >= 25 and not HQ.stop then
            HQ.stop = true
            log("hook registration stopped for this session after %d unlinked functions (UE4SS stack protection)", HQ.nnil)
        end
        return
    end
    if ok then
        hook_count = hook_count + 1
        local l = fname:lower()
        for _, w in ipairs(TRACE_WORDS) do if l:find(w, 1, true) then HookedFns[hp] = true end end
    else
        HookedPath[hp] = true; hook_fail = hook_fail + 1; log("hook failed (not retried): %s", hp:match("([^/]+)$") or hp)
        HQ.nfail = HQ.nfail + 1
        if HQ.nfail >= 20 and not HQ.stop then
            HQ.stop = true
            log("hook registration stopped for this session after %d failures (UE4SS stack protection)", HQ.nfail)
        end
    end
end
-- (core 12-22, C0) the spawn / checkpoint hooks at once: queued with the census classes they came 29 s after a join while friends
-- played (user 17:39:33 -> 17:40:02, the queue starts over at every level change): the spawn of the first loads was never seen ->
-- LOCAL_CP unknown, friends could not target him (512), the F6 follow restart counted as "stuck" and loaded the level a 2nd time
-- (LIVE 12-22: a death 16 s after the first spawn of a session was not seen - DeathScreenUI was hooked by the census 5 s later: no
-- "died", no lying body for the friends. The player's death functions are hooked at once too.)
HQ.CORE = { "/Game/Assets/SaveGame/PlayerCheckpoint0.PlayerCheckpoint0_C:Load Checkpoint",
    "/Game/Assets/Gamemodes/Chapter2_Gamemode.Chapter2_Gamemode_C:Save New Checkpoint",
    "/Game/Player/PlayerBP.PlayerBP_C:DeathScreenUI", "/Game/Player/PlayerBP.PlayerBP_C:DeathCam", "/Game/Player/PlayerBP.PlayerBP_C:DeathCamVents" }
function HQ.core_hooks()
    if HQ.stop or P.Quiet.load or (HQ.hold and os.clock() < HQ.hold) or os.clock() - (HQ.core_at or -10) < 2 then return end
    HQ.core_at = os.clock()                  -- (a StaticFindObject that finds nothing costs ~12 ms: every 2 s at most)
    local left = 0
    for _, hp in ipairs(HQ.CORE) do
        if not HookedPath[hp] then
            local fo = try(StaticFindObject, hp)
            local flags = valid(fo) and try(function() return fo:GetFunctionFlags() end)
            if flags and flags ~= 0 then
                HookedPath[hp] = true
                local before = hook_count
                HQ.register(hp:match("^(.+):(.+)$"))
                log("early hook %s: %s", hp:match(":(.+)$"), hook_count > before and "set at once" or "not linked yet")
            end
            if not HookedPath[hp] or not (flags and flags ~= 0) then left = left + 1 end
        end
    end
    HQ.core_done = left == 0
end
local function hook_class(cls, trace_everything)
    local addr = try(function() return cls:GetAddress() end)
    local cname = fullpath(cls)
    if not cname then return end
    if addr and seen_class_addr[addr] == cname then return end     -- (modreview 12-23: with the name: area streaming puts another class at an old address)
    if addr then seen_class_addr[addr] = cname end
    local key = cname .. "@" .. tostring(addr or "")
    if hooked_classes[key] then return end
    hooked_classes[key] = true
    if not cname:find("^/Game/") then return end           -- only blueprint classes
    local fns = {}
    pcall(function() cls:ForEachFunction(function(fn) fns[fn:GetFName():ToString()] = fn end) end)
    local done = {}
    local function try_hook(fname)
        if not fns[fname] or done[fname] then return end
        done[fname] = true
        -- UE4SS keeps a hook per function PATH and it survives the class being reloaded (every death / checkpoint
        -- load gives the level's classes new addresses). Registering again added another callback each time:
        -- after 7 respawns every hooked call ran 7 times, and each respawn re-registered thousands (~3 ms each).
        local hp = cname .. ":" .. fname
        if HookedPath[hp] then return end
        HookedPath[hp] = true
        local flags = try(function() return fns[fname]:GetFunctionFlags() end)
        if not flags or flags == 0 then HookedPath[hp] = nil; HQ.forget({ [cname] = true }); return end          -- class going away: try again later
        if (flags & 0x00100000) ~= 0 or (flags & 0x00000400) ~= 0 then return end   -- delegate / native: not hookable safely
        if HQ.defer then HQ.queue(cname, fname) else HQ.register(cname, fname) end
    end
    for _, f in ipairs(ACT_FNS) do if HQ.wanted(cname, f) then try_hook(f) end end
    if P.CHAPTER == 2 and cname:find("PullLever", 1, true) and not HookedPath[P.Lever.HOOK] then   -- (see P.Lever)
        HookedPath[P.Lever.HOOK] = true
        local c, f = P.Lever.HOOK:match("^(.+):(.+)$")
        if HQ.defer then HQ.queue(c, f) else HQ.register(c, f) end
    end
    if is_door_class(cname) then for _, f in ipairs(DOOR_FNS) do try_hook(f) end end
    local rm = REMAP[short_class(cname)]
    if rm then for f in pairs(rm) do try_hook(f) end end
    if P.CHAPTER == 2 and short_class(cname) == P.EndCut.CLASS then for f in pairs(P.EndCut.FN) do try_hook(f) end end
    if P.CHAPTER == 2 and P.FinCall then for f, sp in pairs(P.FinCall) do if short_class(cname) == sp.cls then try_hook(f) end end end
    for _, f in ipairs(INV_FNS) do try_hook(f) end
    for f in pairs(COMP_INV_SET) do try_hook(f) end
    for f in pairs(PICKUP_SET) do try_hook(f) end
    for _, f in ipairs(TRACE_FNS) do try_hook(f) end
    if is_level_script(cls, cname) then
        for fname in pairs(fns) do if lsa_fn(fname) then try_hook(fname) end end
        if P.CHAPTER == 2 then for fname in pairs(P.Scene.FN) do try_hook(fname) end end   -- (see P.Scene)
    end
    for fname in pairs(fns) do
        local query = fname:find("^Get") or fname:find("^Is") or fname:find("^Can") or fname:find("Has ", 1, true) or fname:find("%?$")
        if not query and not SKIP_FN[fname] and not fname:find("__", 1, true) and not fname:find("^ExecuteUbergraph") and not fname:find("^InpActEvt") then
            local l = fname:lower()
            local hit = DISCOVER and trace_everything
            if not hit and #P.DiscoverCls > 0 then
                local lc = cname:lower()
                for _, w in ipairs(P.DiscoverCls) do if lc:find(w, 1, true) then hit = true; break end end
            end
            if DISCOVER then for _, w in ipairs(TRACE_WORDS) do if l:find(w, 1, true) then hit = true end end end
            if hit then try_hook(fname) end
        end
    end
end

-- component classes that look like pickup/inventory plumbing (e.g. HotbarPickupComponent)
local comp_props_checked = {}
local function hook_pickup_components(actor, cls, cname)
    if comp_props_checked[cname] then return end
    comp_props_checked[cname] = true
    local props = {}
    pcall(function() cls:ForEachProperty(function(p)
        local n = p:GetFName():ToString()
        local t = p:GetClass():GetFName():ToString()
        local l = n:lower()
        if t == "ObjectProperty" and (l:find("pickup", 1, true) or l:find("hotbar", 1, true) or l:find("inventory", 1, true)) then
            props[#props + 1] = n
        end
    end) end)
    for _, n in ipairs(props) do
        local comp = try(function() return actor[P.nm(n)] end)
        if valid(comp) then
            local ccls = try(function() return comp:GetClass() end)
            if valid(ccls) then hook_class(ccls, true) end
        end
    end
end

-- the player's own components (inventory might live in one)
local function scan_pawn_classes()
    local p = pawn()
    if not p then return end
    pcall(function()
        local comps = p:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent"))
        for i = 1, #comps do
            local c = comps[i]:get()
            if valid(c) then hook_class(c:GetClass(), false) end
        end
    end)
end
-- every class seen by coop_extra's actor census (one shared pass over all actors, run when levels change)
local CensusCname = {}   -- class address -> full name ("" = not a blueprint class)
-- e.a (an actor) may only be touched in the census frame: queued entries keep only the class (classes live
-- as long as their level; the queue is dropped when levels change)
local function hook_census_class(e)
    if e.path then e = { cls = try(StaticFindObject, e.path) } end      -- queued: looked up fresh (see HookQ)
    local cls, a = e.cls, e.a
    if not valid(cls) then return end
    hook_class(cls)
    if not a then return end
    local ad = try(function() return cls:GetAddress() end)
    local cname = ad and CensusCname[ad]
    if not cname then cname = fullpath(cls) or ""; if ad then CensusCname[ad] = cname end end
    if cname:find("^/Game/") and valid(a) then hook_pickup_components(a, cls, cname) end
end
-- RegisterHook costs ~3 ms per function. A whole map load (hundreds of classes) is hooked at once (the
-- loading screen hides it); the few new classes of an area streamed in while playing are hooked a few per
-- frame (HOOK_BUDGET) so walking into a new area doesn't stutter. The queue is dropped when levels change
-- (a class of a level that streamed out may be freed) - the census after that change queues them again.
local HookQ = {}
local HOOK_BUDGET = 0.004
HQ.ALL_AT_ONCE = 60
local function hook_log(before)
    if hook_count ~= before then
        local n = 0 for _ in pairs(hooked_classes) do n = n + 1 end
        log("hooked %d functions (%d failed) across %d classes", hook_count, hook_fail, n)
    end
end
-- 1.9.6: one RegisterHook costs ~3 ms here (so the 4 ms budget meant one a frame: 3-3.6 ms per frame for ~13 s
-- after each load, e.g. right inside the Huggy vent chase). While a friend's figure is in our map the queue only
-- uses about every second frame (HQ.DUTY) and a smaller budget: the same hooks, all of them (the ones sync needs
-- most first, see HQ.queue), at most ~2x slower; alone: as before.
HQ.DUTY = 2
local function hook_queue_tick()
    if HQ.retry and #HQ.retry > 0 and not P.quiet() and os.clock() >= HQ.retry[1][3] then
        local r = table.remove(HQ.retry, 1)
        local hp = r[1] .. ":" .. r[2]
        if not HookedPath[hp] then HookedPath[hp] = true; HQ.queue(r[1], r[2]) end
    end
    if #HookQ == 0 and #HQ.reg == 0 then return end
    if HQ.hold and os.clock() < HQ.hold then return end
    if P.CHAPTER == 2 and P.quiet() then return end   -- (CH2 12-17: not while an area load settles: see HQ.register)
    -- (fix 12-18: classes of a fresh census wait 2 s, so their blueprint functions are linked)
    if P.CHAPTER == 2 and #HQ.reg == 0 and HookQ[#HookQ] and HookQ[#HookQ].t and os.clock() - HookQ[#HookQ].t < 2 then return end
    local before, c0 = hook_count, os.clock()
    local friend = next(P.Puppets or {}) ~= nil and Coop.active()
    -- (every DUTY-th frame - counted in frames: os.clock's 1 ms steps made a time-based pause too short)
    HQ.frame = (HQ.frame or 0) + 1
    if friend and HQ.frame % HQ.DUTY ~= 0 then return end
    local budget = friend and 0.0015 or HOOK_BUDGET
    HQ.defer = true
    while #HookQ > 0 and #HQ.reg < 40 and os.clock() - c0 < budget do
        pcall(hook_census_class, table.remove(HookQ))
    end
    HQ.defer = false
    repeat                                   -- ~HOOK_BUDGET of RegisterHook per frame, at least one
        local r = table.remove(HQ.reg, 1)
        if HQ.npri > 0 then HQ.npri = HQ.npri - 1 end
        if r then HQ.register(r[1], r[2]) end
    until #HQ.reg == 0 or os.clock() - c0 >= budget or (HQ.hold and os.clock() < HQ.hold)
    HQ.log_from = HQ.log_from or before
    if #HookQ == 0 and #HQ.reg == 0 then hook_log(HQ.log_from); HQ.log_from = nil; retry_pending() end
end
P.CensusDone = P.CensusDone or {}
table.insert(P.CensusDone, function(classes)
    local c0 = os.clock()
    local new = {}
    for cn, e in pairs(classes) do
        local ad = try(function() return e.cls:GetAddress() end)
        local was = ad and seen_class_addr[ad]
        if ad and (not was or was:match("([^.]+)$") ~= cn) then new[#new + 1] = e end      -- (cn: the class' short name; see hook_class)
    end
    if #new > HQ.ALL_AT_ONCE and not Coop.active() then   -- 1.7.7: never all at once while playing together
        local before = hook_count
        for _, e in ipairs(new) do pcall(hook_census_class, e) end
        hook_log(before)
        retry_pending()
    else
        HookQ = {}
        for _, e in ipairs(new) do
            -- pickup components need the actor: now; the class hooks (the slow part) a few per frame
            local cname = fullpath(e.cls) or ""
            if cname:find("^/Game/") and valid(e.a) then pcall(hook_pickup_components, e.a, e.cls, cname) end
            -- only the path is kept: the class of an area that streams out in the meantime is freed, and
            -- touching it a frame later (even IsValid) crashed UE4SS (crash reports 1.6.3/1.6.4, Chapter 1)
            if cname ~= "" then HookQ[#HookQ + 1] = { path = cname, t = os.clock() } end
        end
    end
    if os.clock() - c0 > 0.005 then log("slow: class hooks %.1f ms (%d new classes)", (os.clock() - c0) * 1000, #new) end
end)

local function scan_classes()
    local actors = FindAllOf("Actor") or {}
    local before = hook_count
    for _, a in ipairs(actors) do
        if valid(a) then
            local cls = try(function() return a:GetClass() end)
            if valid(cls) then
                hook_class(cls)
                local cname = fullpath(cls)
                if cname and cname:find("^/Game/") then hook_pickup_components(a, cls, cname) end
            end
        end
    end
    -- the player's own components (inventory might live in one)
    local p = pawn()
    if p then
        pcall(function()
            local comps = p:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent"))
            for i = 1, #comps do
                local c = comps[i]:get()
                if valid(c) then hook_class(c:GetClass(), false) end
            end
        end)
    end
    if hook_count ~= before then
        local n = 0 for _ in pairs(hooked_classes) do n = n + 1 end
        log("hooked %d functions (%d failed) across %d classes", hook_count, hook_fail, n)
    end
end

-- Pickup detection WITHOUT native hooks (a native hook on Actor:K2_DestroyActor crashes UE4SS 3.0.1).
-- When "On Interact" fires on a level-placed actor we watch it; if it disappears while its level is
-- still loaded it was picked up.
local Watch = {}   -- path -> expiry time
local function level_of(path) return path:match("^([^:]+):PersistentLevel") end
watch_actor = function(path) Watch[path] = P.game_time() + 8 end
local function check_watch()
    local now = P.game_time()
    for path, expiry in pairs(Watch) do
        if not find_actor(path) then
            Watch[path] = nil
            local lvl = level_of(path)
            local lvl_loaded = lvl and valid(try(StaticFindObject, lvl .. ":PersistentLevel"))
            trace("GONE %s (level loaded=%s)", path, tostring(lvl_loaded))
            if lvl_loaded and SYNC_DESTROY and (Coop.active() or Coop.away()) then share({ kind = "destroy", path = path }) end
            if P.CHAPTER == 2 and path:find("Trophy_Collectable", 1, true) then P.TCode.chk = math.min(P.TCode.chk, P.game_time() + 1) end
        elseif now > expiry then
            Watch[path] = nil
        end
    end
end

--------------------------------------------------------------- hands
local hands_last = { R = nil, L = nil }
Coop.on("hand", function(from, which)
    if P.Fresh.batch[from] and P.fresh() then return end      -- (old progress after New Game, see P.Fresh)
    if which == "L" or which == "R" then P.TeamHands[which] = true end
    local p = pawn()
    if not SYNC_HANDS or not p then return end
    local prop = which == "R" and "hasRightHand?" or "hasLeftHand?"
    if try(function() return p[prop] end) then return end
    local fn = which == "R" and "Activate Right Hand" or "Activate Left Hand"
    replaying = replaying + 1
    local ok, err = pcall(function() p[fn](p) end)
    replaying = replaying - 1
    log("got %s hand from player %d (%s)", which, from, ok and "ok" or tostring(err))
end)
local function check_hands()
    local p = pawn()
    if not p then return end
    for _, w in ipairs({ "R", "L" }) do
        local has = try(function() return p[w == "R" and "hasRightHand?" or "hasLeftHand?"] end) and true or false
        if hands_last[w] == false and has and Coop.active() then Coop.send_event("hand", w); log("we got %s hand, sharing", w) end
        hands_last[w] = has
        if has then P.TeamHands[w] = true
        elseif P.CHAPTER == 1 and SYNC_HANDS and P.TeamHands[w] and not P.quiet() and P.game_time() > (P.TeamHands.next or 0) then
            -- the team has this hand but we don't (joined later, Load Game into a friend's checkpoint, a reload):
            -- give it back (before, only the join message gave it, and only once)
            P.TeamHands.next = P.game_time() + 10
            local fn = w == "R" and "Activate Right Hand" or "Activate Left Hand"
            replaying = replaying + 1
            local ok = pcall(function() p[fn](p) end)
            replaying = replaying - 1
            log("the team has the %s hand: given to us (%s)", w, ok and "ok" or "failed")
        end
    end
end

--------------------------------------------------------------- Chapter 2: paint slot of the green hand machine (1.9.7)
-- The colour never reached the friends ("wenn einer einsetzt passiert beim anderen nix", grey hands): "Force Insert Cartridge" was
-- replayed without its parameter (Lua error 12-17 17:04:20). It takes the cartridge's MESH part ("Cylinder"), and only a cartridge
-- lying in the slot's direction goes in (verified live 2026-12-17). Cartridges are spawned, their names differ in every game: the
-- slot's progress is shared instead (2 = one colour sent, +1 = a colour lies in the slot). Whoever is behind puts a cartridge of the
-- own game in (spawns one if there is none); the machine's button then sends it. Forward only: two at once / late joiners / reloads
-- end the same.
P.Mold = { team = 0, at = 0, busy = -100, spawn = -100, EVERY = 0.4 }
function P.Mold.slot()
    local M = P.Mold
    if not M.path then
        if M.gen == (P.LevelGen or 0) then return nil end          -- (one search per area change, not every tick)
        M.gen = P.LevelGen or 0
        local a = try(FindFirstOf, "Paint_CartridgeSlot_C")
        local pth = valid(a) and actor_path(a)
        if not (pth and is_level_placed(pth)) then return nil end
        M.path = pth
    end
    if P.find_cached then return P.find_cached(M.path) end   -- (a miss costs ~4 ms while the room is not loaded: remembered)
    return find_actor(M.path)
end
function P.Mold.read(a)
    local n = tonumber(try(function() return a["Amount Of Cartridges Sent"] end))
    if not n then return nil end
    local full = try(function() return a["Slot is Full"] end) == true
    -- (rest 12-18, live: "Send Cartridge" does NOT raise "Amount Of Cartridges Sent" - it stays 0; what changes is "Can Send Catridge"
    -- -> false and the paint spout's Prereq -> true. Counted as sent (2) now, else a friend's slot never sent and his button 8 stayed locked.
    -- 3 = the spout painted the hands here (its OnSuccess sets button 8's and the green hand pickups' Prereq).)
    -- (molding 12-18: button 8 unlocked or pressed = painted (3), whatever the slot shows - also when it was unlocked by P.Mold.unlock)
    local b8 = P.Mold.part(a, "InteractableButton8")
    if b8 and (try(function() return b8.Prereq end) == true or try(function() return b8.HasBeenUsed end) == true) then return 3 end
    if full and try(function() return a["Can Send Catridge"] end) == false then return 2 end
    return math.min(math.floor(n) * 2 + (full and 1 or 0), 2)
end
function P.Mold.part(a, name)                    -- another actor of the slot's level (Molding-Room), by name
    local pre = (actor_path(a) or ""):match("^(.*PersistentLevel%.)")
    local o = pre and try(StaticFindObject, pre .. name)
    return valid(o) and o or nil
end
function P.Mold.insert()
    local M = P.Mold
    local a = M.slot()
    if not a or (M.read(a) or 99) >= M.team then return end
    local c = nil
    local held = nil
    for _, x in ipairs(try(FindAllOf, "PaintCartridge_C") or {}) do
        if valid(x) and (actor_path(x) or ""):find(":PersistentLevel.", 1, true) then
            -- (fix 12-18: not the one in our player's hand / already in a slot, if there is another)
            local cy = try(function() return x.Cylinder end)
            if valid(cy) and valid(try(function() return cy.AttachParent end)) then held = x else c = x end
        end
    end
    c = c or held
    if not c then                                                   -- none here: the machine drops one (~6 s)
        if P.game_time() - M.spawn < 10 then return end
        M.spawn = P.game_time()
        local sp = try(FindFirstOf, "PaintCartridgeSpawner_C")
        if valid(sp) then call_with(sp, "ElectricalInterface", "b:1") end
        return
    end
    local m, at = c.Cylinder, a["Capsule Inserted Point"]
    if not (valid(m) and valid(at)) then return end
    local l = at:K2_GetComponentLocation()
    m:SetSimulatePhysics(false)
    m:K2_SetWorldLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z }, ROT(0, 0, 90), false, POUT(), true)
    if (M.read(a) or 99) % 2 == 0 then a["Force Insert Cartridge"](a, m) end
    log("a friend put the colour in: put in here too (slot full: %s)", tostring(try(function() return a["Slot is Full"] end)))
end
Coop.on("mold", function(from, rest)
    local n = tonumber(rest)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not n or n < 1 or n > 20 or (P.Fresh.batch[from] and P.fresh()) then return end
    P.Mold.team = math.max(P.Mold.team, math.floor(n))
end)
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 2 and P.Mold.team > 0 then Coop.send_to(id, "mold", tostring(P.Mold.team)) end end)
table.insert(P.Handlers.tick, function(dt, have)
    local M = P.Mold
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() then return end
    local t = P.game_time()
    if t - M.at < M.EVERY then return end
    M.at = t
    local a = M.slot()
    local n = a and M.read(a)
    if not n or (P.SpawnAt and t - P.SpawnAt < 3) then return end
    if not pcall(M.extras, a, n) then M.lamps_err = true end
    if n > M.team then
        M.team = n
        if Coop.active() then Coop.send_event("mold", tostring(n)); log("paint slot: step %d done here, shared", n) end
    elseif n < M.team then
      M.behind = M.behind or t
      -- (molding 12-18: the team's hands are painted and ours still are not after 25 s (no cartridge here, slot stuck...): unlock directly)
      if M.team >= 3 and t - M.behind > 25 and t - M.busy > 2 then
        M.busy = t + 14
        P.late(function() local a2 = M.slot(); if a2 and (M.read(a2) or 0) < 3 then M.unlock(a2, "colour steps did not get there") end end, "paint unlock")
      elseif t - M.busy > 2 then
        M.busy = t
        if n == 2 and M.team >= 3 then
            -- (rest 12-18: our colour is sent, the friend's spout already painted: run our spout again - its OnSuccess unlocks button 8
            -- and the green hand pickups here. A friend's button 7 can reach us before our slot sent, then our spout failed.)
            -- (molding 12-18, 4 players: the user's button 8 stayed locked for 4 min ("the last 2 buttons did nothing", hands stayed in the
            -- glass): this ran only with the spout's Prereq set. Now: Prereq set if needed, and a 2nd try unlocks button 8 + hands directly.)
            M.odd = nil
            M.tries = (M.tries or 0) + 1
            local force = M.tries > 1
            P.late(function()
                local a2 = M.slot()
                local sp = a2 and M.part(a2, "PaintSpout_2")
                if not (sp and (M.read(a2) or 0) == 2) then return end
                if force then M.unlock(a2, "spout did not unlock it"); return end
                if try(function() return sp.Prereq end) ~= true then pcall(function() sp.Prereq = true end) end
                log("paint slot: the team's hands are painted - spout run here too (%s)", tostring(call_with(sp, "ElectricalInterface", "b:1")))
            end, "paint spout")
            M.busy = t + 14                                         -- (the spout pours for some seconds: not again at once)
        elseif n % 2 == 0 then P.late(M.insert, "paint slot"); M.odd = nil
        else
            -- (fix 12-18: our colour lies in the slot but the team already sent it: send it here too, as the machine's button does.
            -- "Send Cartridge" takes no parameter: its hook got none on 12-17)
            M.odd = M.odd or t
            if t - M.odd > 3 then
                M.odd = nil
                P.late(function()
                    local a2 = M.slot()
                    if a2 and (M.read(a2) or 0) % 2 == 1 then log("paint slot: team sent the colour - sent here too (%s)", tostring(call_with(a2, "Send Cartridge", ""))) end
                end, "paint slot send")
            end
        end
      end
    else M.odd, M.tries, M.behind = nil, nil, nil
    end
end)
-- button 8 + the green hands usable here. What the spout's OnSuccess does (hook trace 12-18, live): every 2 s one GreenHandPickUp
-- SetPrereq() + the hand carrier's Increment() (= the hands move forward one step each), 4 times, then button 8 SetPrereq(). Without the
-- Increments the hands stay far back in the machine (the user's game 12-18) and button 8 only moves them to the end of a short way.
P.Mold.UNLOCK = { "GreenHandPickUp3", "GreenHandPickUp2", "GreenHandPickUp4", "GreenHandPickUp5", "GreenHandPickUp6" }
function P.Mold.unlock(a, why)
    log("paint slot: the team's hands are painted - running the machine's success steps here (%s)", why)
    local M = P.Mold
    M.unlock_run = (M.unlock_run or 0) + 1
    local run = M.unlock_run
    local function step(k)
        local a2 = M.slot()
        if not a2 or run ~= M.unlock_run then return end
        local nm = M.UNLOCK[k]
        if nm then
            local g = M.part(a2, nm)
            if g then pcall(function() g:SetPrereq() end) end
            if k < #M.UNLOCK then
                local sp = M.part(a2, "ActorGoAlongSplineWithPausePoint_2")
                if sp then pcall(function() sp:Increment() end) end
            end
            local t0 = P.game_time()
            table.insert(M.wait, { at = t0 + 2, fn = function() step(k + 1) end })
        else
            local b8 = M.part(a2, "InteractableButton8")
            if b8 then pcall(function() b8:SetPrereq() end); if try(function() return b8.Prereq end) ~= true then pcall(function() b8.Prereq = true end) end end
            log("paint slot: button 8 unlocked here (button 8 Prereq %s)", tostring(b8 and try(function() return b8.Prereq end)))
        end
    end
    step(1)
end
-- molding 12-20 (bugs 6 + 7), LIVE 2 windows with real hand / E presses:
--  * a real press runs the button's ActivationHandler directly (no "On Interact" call): the friends got what the button switches, but
--    their button light stayed red and blinking ("as if nobody had pressed it"); button 7 pressed too early stayed red for good when a
--    friend's second press then worked. The light is team state now (bits: button 5, 6, 7, 8 done), forward only, set with SwitchToGreen.
--    6 counts only with the pipe in place, 7 only when the hands are painted: both turn green for 2 s and red again when they fail.
--  * the green hands came out (a friend's button 8) while "ReadyToUse" was false (our own spout never ran): E reached the hand and did
--    nothing. Whoever sees the hands while the team has them painted / taken gets them ready at once (SetPrereq, what the spout does).
P.Mold.LAMPS = { { 1, "RedGreen_IndicatorLight6" }, { 2, "RedGreen_IndicatorLight7" }, { 4, "RedGreen_IndicatorLight8" }, { 8, "RedGreen_IndicatorLight9" } }
P.Mold.lamps, P.Mold.lamp_at = 0, {}
function P.Mold.extras(a, n)
    local M = P.Mold
    if P.rhand_room and P.rhand_room() > 0 and M.team < 3 then M.team = 3 end      -- (somebody has the hand: it was painted)
    local mask, t = M.lamps, P.game_time()
    for _, L in ipairs(M.LAMPS) do
        local l = M.part(a, L[2])
        local st = l and try(function() local x = l.CurrentLightState; return x:IsValid() and x:GetFName():ToString() or nil end)   -- (not set yet after a reload: GetFName on it crashes the game)
        if st then
            local green = st:find("Green", 1, true) ~= nil
            if green and mask & L[1] == 0 then
                local ok = true
                if L[1] == 2 then local bp = M.part(a, "BendPipe_2"); ok = bp ~= nil and try(function() return bp.HasPipe end) == true
                elseif L[1] == 4 then ok = n >= 3 end
                if ok then mask = mask | L[1] end
            elseif not green and L[1] > 1 and M.lamps & (L[1] >> 1) ~= 0 and try(function() return l["Activated Once"] end) == false
                and t - (M.lamp_at[-L[1]] or -100) > 30 then           -- (first 12-23, 3 windows: only who pressed the button before saw the NEXT one blink)
                M.lamp_at[-L[1]] = t
                local nm = L[2]
                P.late(function()
                    local a2 = M.slot()
                    local l2 = a2 and M.part(a2, nm)
                    if l2 then l2:ElectricalInterface(true); log("molding button light %s: next step of the team, blinks here too", nm) end
                end, "button light")
            elseif not green and (M.lamps & L[1] ~= 0 or (L[1] == 4 and n >= 3)) and t - (M.lamp_at[L[1]] or -100) > 3 then
                M.lamp_at[L[1]] = t
                local nm = L[2]
                P.late(function()
                    local a2 = M.slot()
                    local l2 = a2 and M.part(a2, nm)
                    if l2 then l2:SwitchToGreen(); log("molding button light %s: done by the team, green here too", nm) end
                end, "button light")
            end
        end
    end
    for bit, nm in pairs({ [1] = "InteractableButton5", [8] = "InteractableButton8" }) do      -- (first 12-23: the two one-time buttons: a friend could press them again)
        local b = M.lamps & bit ~= 0 and M.part(a, nm)
        if b and try(function() return b.HasBeenUsed end) == false then pcall(function() b.HasBeenUsed = true end) end
    end
    if mask ~= M.lamps then
        M.lamps = mask
        if Coop.active() then Coop.send_event("moldb", tostring(mask)) end
    end
    if M.team >= 3 and t - (M.ready_at or -100) > 2 then
        local todo = false
        for _, nm in ipairs(M.UNLOCK) do
            local g = M.part(a, nm)
            if g and try(function() return g.bHidden end) == false and try(function() return g.ReadyToUse end) == false then todo = true; break end
        end
        if todo then
            M.ready_at = t
            P.late(function()
                local a2, k = M.slot(), 0
                for _, nm in ipairs(M.UNLOCK) do
                    local g = a2 and M.part(a2, nm)
                    if g and try(function() return g.ReadyToUse end) == false then g:SetPrereq(); k = k + 1 end
                end
                log("green hands: %d not ready here although the team has them - ready now", k)
            end, "green hands")
        end
    end
end
Coop.on("moldb", function(from, rest)
    local m = tonumber(rest)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not m or m < 1 or m > 15 or m % 1 ~= 0 or (P.Fresh.batch[from] and P.fresh()) then return end
    P.Mold.lamps = P.Mold.lamps | math.floor(m)
end)
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 2 and P.Mold.lamps > 0 then Coop.send_to(id, "moldb", tostring(P.Mold.lamps)) end end)
P.Mold.wait = {}
table.insert(P.Handlers.tick, function()               -- (the 2 s steps above, each run in the late queue)
    local W = P.Mold.wait
    if #W == 0 then return end
    local t = P.game_time()
    for i = #W, 1, -1 do if t >= W[i].at then local f = W[i].fn; table.remove(W, i); P.late(f, "paint steps") end end
end)
-- molding 12-18 (bug "taking the colour is not visible for the others"): the paint cartridge is spawned in every game (names differ,
-- so the physics prop sync leaves it out). While our player carries one, its pose goes out ~10 x a second ("moldc"); a friend's game
-- moves ITS nearest free cartridge along (physics off) and lets it fall where ours was let go ("moldc e ..."). Putting it in the slot
-- is P.Mold's step (its insert takes that same free cartridge).
-- (review 12-19: one ghost per sender, two friends can carry at once; dropped after 1.5 s without a message - carrier died / left / walked off)
P.Mold.carry = { list = {}, list_at = -100, at = 0, sent = nil, held = false, ghosts = {} }
function P.Mold.is_ghost(path, but)
    for id, g in pairs(P.Mold.carry.ghosts) do if g.path == path and id ~= but then return true end end
    return false
end
function P.Mold.drop_ghost(id)
    local g = P.Mold.carry.ghosts[id]
    P.Mold.carry.ghosts[id] = nil
    if not g then return end
    P.late(function()
        local x = P.find_path(g.path)
        local cy = valid(x) and try(function() return x.Cylinder end)
        if valid(cy) and not valid(try(function() return cy.AttachParent end)) then cy:SetSimulatePhysics(true) end
    end, "paint cartridge")
end
table.insert(P.Handlers.leave, function(id) P.Mold.drop_ghost(id) end)
function P.Mold.carts()
    local C, t = P.Mold.carry, P.game_time()
    if t - C.list_at > 5 then                            -- (FindAllOf walks all objects: not more often)
        C.list_at, C.list = t, {}
        for _, x in ipairs(try(FindAllOf, "PaintCartridge_C") or {}) do
            local pth = valid(x) and actor_path(x)
            if pth and pth:find(":PersistentLevel.", 1, true) then C.list[#C.list + 1] = pth end
        end
    end
    local r = {}
    for _, pth in ipairs(C.list) do
        local x = P.find_path(pth)                        -- (a used-up cartridge: its miss is remembered)
        local cy = valid(x) and try(function() return x.Cylinder end)
        if valid(cy) then
            local par = try(function() return cy.AttachParent end)
            local own = valid(par) and try(function() return par:GetOwner() end)
            local slot = valid(own) and (actor_path(own) or ""):find("ridgeSlot", 1, true) ~= nil
            r[#r + 1] = { path = pth, cy = cy, held = valid(par), slot = slot }
        end
    end
    return r
end
function P.Mold.pose(cy)
    local l, r = cy:K2_GetComponentLocation(), ROTIN(cy:K2_GetComponentRotation())
    return ("%.0f %.0f %.0f %.1f %.1f %.1f"):format(l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
end
table.insert(P.Handlers.tick, function(dt, have)
    local M, C = P.Mold, P.Mold.carry
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or not Coop.active() then return end
    local t = P.game_time()
    if t - C.at < 0.1 then return end
    C.at = t
    for id, g in pairs(C.ghosts) do if t - g.t > 1.5 then M.drop_ghost(id); break end end
    local a = M.path and M.slot()                        -- (only while the molding room is loaded and our player is near it)
    local p = a and pawn()
    local me = p and try(function() return p:K2_GetActorLocation() end)
    local at = me and try(function() return a:K2_GetActorLocation() end)
    if not at or (me.X - at.X) ^ 2 + (me.Y - at.Y) ^ 2 > 3000 * 3000 then C.held = false; return end
    local mine
    for _, c in ipairs(M.carts()) do
        if c.held and not c.slot and not M.is_ghost(c.path) then
            local l = try(function() return c.cy:K2_GetComponentLocation() end)
            -- held near our player (not in the slot: that is P.Mold's step)
            if l and (l.X - me.X) ^ 2 + (l.Y - me.Y) ^ 2 < 400 * 400 then mine = c end
        end
    end
    if mine then
        local ps = try(P.Mold.pose, mine.cy)
        if ps and (ps ~= C.sent or t - (C.sent_at or -100) > 0.5) then C.sent, C.sent_at = ps, t; Coop.send_event("moldc", ps) end
        C.held, C.last = true, mine.path
    elseif C.held then
        C.held = false
        local x = C.last and try(StaticFindObject, C.last)
        local cy = valid(x) and try(function() return x.Cylinder end)
        local ps = valid(cy) and try(P.Mold.pose, cy)
        if ps then Coop.send_event("moldc", "e " .. ps) end
        C.sent = nil
    end
end)
Coop.on("moldc", function(from, rest)
    if P.CHAPTER ~= 2 or not SYNC_ACT or P.quiet() then return end
    local e, xs = rest:match("^(e?) ?(.*)$")
    local v = {}
    for n in xs:gmatch("%-?[%d%.]+") do v[#v + 1] = tonumber(n) end
    if #v ~= 6 then return end
    P.late(function()
        local C = P.Mold.carry
        local cy
        local G = C.ghosts[from]
        local g = G and P.find_path(G.path)
        cy = valid(g) and try(function() return g.Cylinder end)
        if not valid(cy) or valid(try(function() return cy.AttachParent end)) then
            cy, C.ghosts[from], G = nil, nil, nil
            local best, bp
            for _, c in ipairs(P.Mold.carts()) do                 -- our nearest free cartridge
                if not c.held and not P.Mold.is_ghost(c.path) then
                    local l = try(function() return c.cy:K2_GetComponentLocation() end)
                    local d = l and (l.X - v[1]) ^ 2 + (l.Y - v[2]) ^ 2 + (l.Z - v[3]) ^ 2
                    if d and (not best or d < best) then best, cy, bp = d, c.cy, c.path end
                end
            end
            if not cy then return end
            G = { path = bp }
            C.ghosts[from] = G
            log("paint cartridge: %s carries one - moving ours along", Net.players[from] and Net.players[from].name or ("player " .. from))
        end
        G.t = P.game_time()
        pcall(function() cy:SetSimulatePhysics(false) end)
        pcall(function() cy:K2_SetWorldLocationAndRotation({ X = v[1], Y = v[2], Z = v[3] }, ROT(v[4], v[5], v[6]), false, POUT(), true) end)
        if e == "e" then pcall(function() cy:SetSimulatePhysics(true) end); C.ghosts[from] = nil end
    end, "paint cartridge")
end)
table.insert(P.Handlers.unload, function() P.Mold.path, P.Mold.gen = nil, nil; P.Mold.carry.list, P.Mold.carry.ghosts = {}, {}; P.Mold.wait = {} end)
table.insert(P.Handlers.restart, function() P.Mold.path, P.Mold.gen = nil, nil end)
table.insert(P.NewGameReset, function() P.Mold.team, P.Mold.lamps = 0, 0 end)

--------------------------------------------------------------- Chapter 2: right-hand types (green hand ...)
-- Chapter 2 keeps the right hand in "CurrentRight Extendo Hand" (0 = red, 1 = green). Nothing about it is
-- saved: on every (re)load the value starts at 1 and the game fixes it ~2 s later with "Set RightHand" for
-- checkpoints before the green hand. So the value is only trusted once the load has SETTLED.
-- Room rule: once anyone has the green hand, everyone gets it (also after their own reloads, once per load).
local RH_PROP = "CurrentRight Extendo Hand"
local RH_SETTLE = 6.0                 -- seconds after a load before the value counts
local RH = { room = 0, load_at = -100, game_set = false, applied = false, last_share = -100 }
P.rhand_room = function() return RH.room end
local function rh_now() return P.game_time and P.game_time() or os.clock() end
local function rh_settled()
    local dt = rh_now() - RH.load_at
    return (RH.game_set and dt > 1.0) or dt > RH_SETTLE
end
local function rh_cur()
    local p = pawn()
    local v = p and try(function() return p[RH_PROP] end)
    return type(v) == "number" and v or nil
end
function RH.broke() local p = pawn(); return p and try(function() return p["Broke Right Hand?"] end) == true or false end
local function rhand_apply(n)
    local p = pawn()
    if not p then return false end
    replaying = replaying + 1
    local ok1 = pcall(function() p[RH_PROP] = n end)
    local ok2, err = pcall(function() p["Set RightHand"](p, n, true) end)
    if rh_cur() ~= n then pcall(function() p[RH_PROP] = n end) end
    -- 1.9.6: Mommy's theft leaves "Broke Right Hand?" set: the friends got type 1 but no hand (17:04-17:06, only F6
    -- helped). The game's pickup clears it itself ("Fix Broken Hand?"); Break Hand(false) / Set RightHand(n, false) do
    -- not - verified live 2026-12-17 (flag off = green hand there and usable)
    if n > 0 and RH.broke() then pcall(function() p["Broke Right Hand?"] = false end) end
    -- (molding 12-20, LIVE: Mommy's "Break Hand" also hides the hand's mesh "RHand Rig"; type + flag alone gave a hand nobody saw until
    -- the first right-hand shot showed it again)
    if n > 0 then pcall(function() p["RHand Rig"]:SetVisibility(true, false) end) end
    replaying = replaying - 1
    log("right hand -> %d (prop %s, Set RightHand %s) now %s", n, tostring(ok1), ok2 and "ok" or tostring(err), tostring(rh_cur()))
    return rh_cur() == n
end
local function rh_new_load() RH.load_at, RH.game_set, RH.applied, RH.check_at, RH.again, RH.wasb, RH.fixed = rh_now(), false, false, nil, nil, nil, nil end
table.insert(P.Handlers.unload, rh_new_load)
table.insert(P.Handlers.restart, rh_new_load)
-- the game's own Set RightHand after a load = value is final (simple params only: safe to hook)
local rh_hooked = false
table.insert(P.Handlers.restart, function()
    if rh_hooked or P.CHAPTER ~= 2 then return end
    rh_hooked = true
    pcall(RegisterHook, "/Game/Player/PlayerBP.PlayerBP_C:Set RightHand", function()
        if replaying == 0 then RH.game_set = true end
    end)
end)
Coop.on("rhand", function(from, rest)
    local n = tonumber(rest)
    if not SYNC_HANDS or P.CHAPTER ~= 2 or not n or n <= RH.room then return end
    if P.Fresh.batch[from] and P.fresh() then return end      -- (old progress after New Game, see P.Fresh)
    RH.room, RH.applied, RH.room_at = n, false, P.game_time()
    log("player %d has right hand type %d", from, n)
end)
function RH.old_run()                 -- nobody in the room is at checkpoint 5 or later (= has a green hand of his own), for 10 s
    local any = false
    for id, pl in pairs(Net.players) do
        if id < 900 and (tonumber(tostring(pl.state or ""):match(" C=(%-?%d+)")) or 99) >= 5 then any = true end
    end
    if any then RH.old_at = nil; return false end
    RH.old_at = RH.old_at or rh_now()
    return rh_now() - RH.old_at > 10
end
local function check_rhand()
    if P.CHAPTER ~= 2 or not SYNC_HANDS or not rh_settled() then return end
    -- (molding 12-18, seen by intro: a window in the main menu reads type 1 (the value starts at 1 on every load) and gave everybody
    -- the green hand early. Only in the level, and only shared from checkpoint 6 on (the green hand is taken at cp6))
    if Game.map ~= "FinalMainEnvironment" or P.quiet() then return end
    local cur = rh_cur()
    if not cur then return end
    local broke = RH.broke()          -- (type 1 with a broken hand = no hand: the value alone starts at 1 on every load)
    if RH.wasb and not broke then RH.fixed = true end; RH.wasb = broke   -- (games2 12-22: broken -> whole in this load = a real pickup, see below)
    if RH.check_at and rh_now() > RH.check_at then       -- (molding 12-20: hand still missing after the apply: again, at most 3 times a load)
        RH.check_at = nil
        if RH.room > 0 and (broke or cur < RH.room) and (RH.again or 0) < 3 then RH.again, RH.applied = (RH.again or 0) + 1, false end
    end
    if cur > RH.room and not broke and not (LOCAL_CP < 5 and RH.old_run()) then      -- (REAL: else taken and forgotten twice a second, in both windows)
        -- (games2 12-22, LIVE 3 windows: cp6 is saved by button 8 for its presser only (a friend's replayed save is not ours), so a
        -- friend who took a hand stayed at checkpoint 5 and never shared it: "one usually doesn't get the hand" (sleep 16:45).
        -- Our own broken hand (Mommy's theft, still set at a cp5 load) made whole in this load = the pickup itself: shared at cp5 too.)
        if LOCAL_CP < 6 and not RH.fixed then return end
        RH.room = cur
        if Coop.active() then Coop.send_event("rhand", tostring(cur)); log("we have right hand type %d, sharing", cur) end
    elseif RH.room > 0 and LOCAL_CP < 5 and RH.old_run() then        -- (first 12-23, bug 20: the hand of a run nobody here is in any more)
        RH.room, RH.applied = 0, true
        log("the green hand is from an old game: forgotten (New Game)")
    elseif RH.room > 0 and LOCAL_CP < 5 and not broke then
        -- (first 12-23, bug 20, LIVE: a freshly started game got the friends' green hand in Poppy's room. Before Mommy took the red hand
        -- (checkpoint 3-4) the red one stays; the friends' hand comes once it is gone / from checkpoint 5 on)
    elseif RH.room > 0 and (RH.room > cur or broke) and not RH.applied then
        RH.applied = true                       -- once per load: switching back by hand stays possible
        RH.check_at = rh_now() + 2              -- (molding 12-20: did it work? see below)
        -- (swapping the hand starts animations: not from inside the actor tick, see "Late queue")
        local n = RH.room
        if P.late then P.late(function() if pawn() then rhand_apply(n) end end, "right hand") else rhand_apply(n) end
    end
end
table.insert(P.Handlers.join, function(id)
    if P.CHAPTER == 2 and RH.room > 0 then Coop.send_to(id, "rhand", tostring(RH.room)) end
end)

--------------------------------------------------------------- levels
--[[ The game streams areas through native LevelStreamDirector, which pre-creates a fixed set of
     LevelStreamingDynamic_N slots. A slot only reveals which map it holds once loaded, but slot paths
     are identical on every machine, so they are the shared identity (keyed by outer+name: two
     different slots can both be called LevelStreamingDynamic_1).

     Each side reports the slots ITS OWN GAME wants loaded (changes we didn't make), and everyone keeps
     the union loaded. Slots loaded only for someone else are released once nobody needs them, except
     the map the local player is standing on. ]]
local Slots = {}          -- slot id -> { obj, pkg, last_load, want, vis, was_loaded }
local Ours = {}
local remote_levels = {}  -- [player id] = { [slot] = pkg }
local my_levels_str = nil
local LevelReplayAt = {}

claim_levels = function(names, wanted)
    for _, nm in ipairs(names) do
        local short = nm:match("([%w_%-]+)$")
        for n, s in pairs(Slots) do
            if short and s.pkg == short and s.want ~= wanted then
                s.want = wanted
                if wanted then Ours[n] = nil end
                trace("CLAIM %s (%s) wanted=%s by local game", n, short, tostring(wanted))
            end
        end
    end
end

local function slot_id(ls)
    local outer, name = (fullpath(ls) or ""):match("([%w_%-]+):([%w_]+)$")
    if outer then return outer .. ":" .. name end
end
local function slot_pkg(ls)
    local l = try(function() return ls:GetLoadedLevel() end)
    if valid(l) then return (fullpath(l) or ""):match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel") end
end

-- Is the area of this object loaded right now? true / false, nil = not known (persistent map, area never seen loaded). StaticFindObject also
-- finds what is left of an area that was cleared away.
P.PkgOk = {}
function P.pkg_ready(path)
    if path:find("LevelStreaming", 1, true) then return nil end
    local pkg = path:match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel")
    if not pkg or pkg == Game.map then return nil end
    local c, now = P.PkgOk[pkg], P.game_time()
    if c and now - c.t < 0.25 then return c.v end
    local v
    for _, s in pairs(Slots) do
        if s.pkg == pkg and s.path then
            local ls = try(StaticFindObject, s.path)
            if valid(ls) and try(function() return ls:IsLevelLoaded() end) == true then v = true; break end
            v = false
        end
    end
    if v == false and not (c and c.v == false) and try(StaticFindObject, path) and valid(try(StaticFindObject, path)) then
        log("area %s is not loaded, but %s can still be found: left alone", pkg, path:match("([^.]+)$") or path)
    end
    P.PkgOk[pkg] = { t = now, v = v }
    return v
end
function P.pkg_state(path)
    local pkg = path:match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel") or "?"
    local t = {}
    for n, s in pairs(Slots) do if s.pkg == pkg then t[#t + 1] = ("%s loaded=%s visible=%s wanted=%s"):format(n, tostring(s.was_loaded), tostring(s.vis), tostring(s.want)) end end
    return pkg .. " [" .. table.concat(t, "; ") .. "]"
end
table.insert(P.Handlers.unload, function() P.PkgOk = {} end)

local function floor_pkg()
    local p = pawn()
    if not p then return nil end
    -- read the BasedMovement struct property (calling GetMovementBase() raised engine errors)
    local bm = try(function() return p.BasedMovement end)
    local base = bm and try(function() return bm.MovementBase end)
    if not valid(base) then return nil end
    local owner = try(function() return base:GetOwner() end)
    local path = fullpath(valid(owner) and owner or base) or ""
    local pkg = path:match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel")
    -- 1.7.7: a base in the persistent level (friend's figure blocks, carts, cranes...) says nothing about the room
    -- we are in - it made the room look "unused" and it was unloaded under us
    if pkg == Game.map then return nil end
    if pkg then P.RecentFloor = P.RecentFloor or {}; P.RecentFloor[pkg] = P.game_time() end
    return pkg
end
-- 1.7.7: stood in this level during the last minute (then never unload it)
P.stood_recently = function(pkg)
    local t = pkg and P.RecentFloor and P.RecentFloor[pkg]
    return t ~= nil and P.game_time() - t < 60
end

-- the streaming slots live as long as the map: look them up again only when the set of loaded levels
-- changed or every 20 s (FindAllOf walks every engine object, ~10 ms - it used to run every second)
local SlotList, SlotListAt, SlotIds, SlotListStale = nil, -100, {}, false
local SlotListFullAt = -100
local function scan_slots()
    local seen = {}
    local now = P.game_time()
    -- (SlotList is dropped the moment the number of loaded levels changes, see the driver: a slot inside a
    -- level that streamed out must never be touched again)
    -- After a level change only the world's own list is read (World.StreamingLevels, a property read; it lacks
    -- slots nested inside streamed levels, e.g. AfterSlide:LevelStreamingDynamic_0). The full FindAllOf
    -- (~12 ms) runs every 30 s; only a full list may drop slots we no longer see.
    local full = false
    if not SlotList or now - SlotListFullAt > 90 then          -- 1.7.7: 30 -> 90 s (each rebuild 8-70 ms)
        local quick = SlotList == nil and now - SlotListFullAt <= 90
        local list
        if quick then
            list = {}
            local p = pawn()
            pcall(function() p:GetWorld().StreamingLevels:ForEach(function(_, e) list[#list + 1] = e:get() end) end)
            if #list == 0 then quick = false end
        end
        if not quick then list = FindAllOf("LevelStreaming") or {}; SlotListFullAt = now; full = true end
        -- only PATHS are kept: a slot object inside an area that unloads is freed, and the kept object crashed
        -- UE4SS a moment later (CH1 power room unloading at the Steam Hallway, 1.6.x) - looked up fresh below
        local paths = {}
        for _, o in ipairs(list) do local pth = valid(o) and fullpath(o); if pth then paths[#paths + 1] = pth end end
        SlotList, SlotListAt, SlotIds, SlotListStale = paths, now, {}, false
    end
    for i, pth in ipairs(SlotList) do
        -- (core 12-18: a slot of an area that is gone was looked up every 2 s - a failed lookup costs 5-15 ms: the "level sync
        -- 8 ms" every few seconds of 16:51-17:01 in the user's log. Misses are remembered, see P.find_path.)
        local ls = P.find_path(pth)
        if not valid(ls) then ls = nil end
        local n = SlotIds[i]
        if n == nil then                       -- 1.7.7: from the known path (slot_id did GetFullName again)
            local outer, nm = pth:match("([%w_%-]+):([%w_]+)$")
            n = (ls and outer) and (outer .. ":" .. nm) or (ls and slot_id(ls)) or false; SlotIds[i] = n
        end   -- name looked up once per list
        if ls and n and not seen[n] then
            seen[n] = true
            local load = try(function() return ls:ShouldBeLoaded() end) and true or false
            local loaded = try(function() return ls:IsLevelLoaded() end) and true or false
            local s = Slots[n]
            if not s then
                s = { want = load }
                Slots[n] = s
            elseif load ~= s.last_load then
                s.want = load                -- changed, and not by us: the game decided
                if not load then Ours[n] = nil end
                trace("SLOT %s (%s) game set load=%s", n, tostring(s.pkg), tostring(load))
            end
            s.obj, s.path, s.last_load = ls, pth, load
            -- every engine call costs ~0.1 ms and Chapter 2 has ~30 slots: visibility only matters for slots that
            -- are (being) loaded, most are idle
            if load or loaded then
                s.vis = try(function() return ls:IsLevelVisible() end) and true or false
                s.vis_want = try(function() return ls.bShouldBeVisible end) ~= false   -- the game may hide a loaded area
            else
                s.vis, s.vis_want = false, false
            end
            -- which map a slot holds only changes when it (re)loads: asking costs a full object name each time
            if loaded and (not s.pkg or not s.was_loaded) then
                local pkg = slot_pkg(ls)
                if pkg then s.pkg = pkg end
            end
            if loaded and not s.was_loaded and s.pkg then LevelReplayAt[s.pkg] = now + 1.0 end
            -- an area came or went: a reloaded actor often gets the SAME address as before, so cached parts of
            -- it (door leaves, bridge meshes...) looked alive but were freed -> UE4SS crash (1.6.3-1.6.5 reports,
            -- 30-60 s after the mod reloaded an area for the other player). Other modules drop their caches.
            if s.was_loaded ~= nil and loaded ~= s.was_loaded then
                P.LevelsChangedAt = P.game_time()
                for _, f in ipairs(P.LevelsChanged) do pcall(f) end
            end
            s.was_loaded = loaded
        end
    end
    for n, sl in pairs(Slots) do
        if not seen[n] then
            if full then Slots[n] = nil; Ours[n] = nil
            else sl.obj = nil end           -- not in the quick list (nested slot): its level may be gone - never touch it
        end
    end
    for pkg, at in pairs(LevelReplayAt) do
        if now >= at then LevelReplayAt[pkg] = nil; replay_level(pkg) end
    end
end

local function report_levels(force)
    local mine = {}
    -- only areas our game wants SHOWN (a loaded-but-hidden area isn't needed; one we only show for a
    -- friend must not be reported back, or both games would keep it forever)
    for n, s in pairs(Slots) do
        if (s.want or s.held and Ours[n]) and s.vis_want and not s.vis_forced then mine[#mine + 1] = n .. "=" .. (s.pkg or "?") end
    end
    table.sort(mine)
    local str = #mine > 0 and table.concat(mine, ",") or "-"
    if (force or str ~= my_levels_str) and Coop.active() then
        my_levels_str = str
        Coop.send_event("lv", str)
        trace("LEVELS mine: %s", str)
    end
end

Coop.on("lv", function(from, list)
    local set = {}
    for slot, pkg in list:gmatch("([%w_%-]+:[%w_]+)=([%w_%-%?]+)") do set[slot] = pkg end
    remote_levels[from] = set
    trace("LEVELS from %d: %s", from, list)
end)
table.insert(P.Handlers.leave, function(id) remote_levels[id] = nil end)
table.insert(P.Handlers.join, function() my_levels_str = nil end)

local function resolve_slot(slot, pkg)
    local s = Slots[slot]
    if s and (pkg == "?" or not s.pkg or s.pkg == pkg) then return slot end
    for n, t in pairs(Slots) do if t.pkg == pkg then return n end end
    if s then trace("slot %s holds %s here but %s remotely; skipping", slot, tostring(s.pkg), pkg) end
    return nil
end

-- A level we keep loaded only for a friend runs its own scripts here too: e.g. Whack-a-Wuggy's
-- ToggleStreamingLevelVisibility triggers unloaded the Hub/Hallway/Musical Memory under a player standing there
-- (the WAW level assumes the player just walked in) -> fell to their death. A toggle from such a friend-only
-- level must not touch our own areas: whatever it switched off is switched on again in the same frame
-- (the hook runs right after the toggle, before streaming acts on it).
protect_levels = function(path)
    if not SYNC_LEVELS then return end
    local pkg = path:match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel")
    if not pkg then return end
    local friend_only = false
    for n, s in pairs(Slots) do if s.pkg == pkg and Ours[n] then friend_only = true; break end end
    if not friend_only then return end
    local restored = {}
    for n, s in pairs(Slots) do
        if s.want and not Ours[n] and P.sobj(s) then           -- one of our own areas
            local load = try(function() return P.sobj(s):ShouldBeLoaded() end)
            local vis = try(function() return P.sobj(s).bShouldBeVisible end)
            if load == false or (s.vis_want and vis == false) then
                pcall(function() P.sobj(s):SetShouldBeLoaded(true) end)
                if s.vis_want then pcall(function() P.sobj(s):SetShouldBeVisible(true) end) end
                restored[#restored + 1] = tostring(s.pkg or n)
            end
        end
    end
    if #restored > 0 then log("kept %s loaded: %s (a friend's level) tried to unload it", table.concat(restored, ", "), pkg) end
end

local function set_slot(n, on)
    local s = Slots[n]
    if not P.sobj(s) then return end
    if P.assets_changed then pcall(P.assets_changed) end      -- an area loads / unloads (see main.lua)
    pcall(function() P.sobj(s):SetShouldBeLoaded(on) end)
    pcall(function() P.sobj(s):SetShouldBeVisible(on) end)
    s.last_load = on
    -- we unload a level ourselves: queued class hooks / the level list may hold its objects - drop them now,
    -- not only when the next level count (1 s later) notices
    if not on then HookQ = {}; SlotList = nil; s.held = nil end
end

local SyncProf = {}
-- Keeping a friend's areas loaded all the time (old default) let those levels run their own scripts and enemies
-- against OUR player: Whack-a-Wuggy unloaded our floor, Statues' PJ and Mommy's levels killed players in the hub
-- every ~30 s. Now off by default (config bg_levels=true / launcher "Keep friends' areas loaded"): F6 loads the
-- friend's area on demand (level_prep) and waits for the floor.
local BG_LEVELS = Config.bg_levels == true or Config.bg_levels == "true"
local NO_BACKGROUND = { StatuesRoom = true, Mommy_Chase_Redone = true }
-- Chapter 1: the Steam Hallway (and the Storage behind it) is loaded by the power room's own script when the power
-- comes on - in the game of whoever did it. The other player's game only got the power events replayed, so the
-- hallway never loaded there: a black corridor behind the door. These quiet areas (no enemies) are kept loaded
-- whenever a friend has them; walking in makes them ours (see "keeping ... you're standing in it").
P.BG_ALWAYS = { [1] = { ["04_SteamHallway"] = true, ["05_Storage"] = true }, any = {} }
for pk in tostring(Config.bg_always_levels or ""):gmatch("[%w_%-]+") do P.BG_ALWAYS.any[pk] = true end
for pk in tostring(Config.no_background_levels or ""):gmatch("[%w_%-]+") do NO_BACKGROUND[pk] = true end
-- 1.7.7: friends' areas are loaded one at a time (every 2 s) and not in the first 8 s after a join or a level
-- change: 7 areas in one frame right at the start made a big streaming + GC burst (crash reports)
P.LoadPace = P.LoadPace or { next_at = 0, quiet_until = 0 }
table.insert(P.Handlers.join, function() P.LoadPace.quiet_until = P.game_time() + 8 end)
table.insert(P.Handlers.unload, function() P.LoadPace.quiet_until = P.game_time() + 8 end)
local function sync_levels()
    local c0 = os.clock()
    scan_slots()
    SyncProf.scan = os.clock() - c0
    report_levels(false)
    if not SYNC_LEVELS then return end
    local need = {}
    for _, set in pairs(remote_levels) do
        for slot, pkg in pairs(set) do
            local n = resolve_slot(slot, pkg)
            -- deadly chase levels run their game against OUR player when loaded here (Statues' PJ killed a
            -- player in the hub): not kept loaded in the background; F6 (level_prep) still loads them
            local always = (P.BG_ALWAYS[P.CHAPTER or 0] or {})[pkg] or P.BG_ALWAYS.any[pkg]
            -- Chapter 1: "keep friends' areas loaded" (bg_levels) is ignored. A friend's Vent Chase loaded in the
            -- background ran its script against OUR player: the whole level restarted at checkpoint 11, twice, for
            -- a player who wasn't even in the chase ("teleported back", 1.7.2). Only the quiet areas above.
            local bg = BG_LEVELS and P.CHAPTER ~= 1 and not NO_BACKGROUND[pkg]
            if n and (bg or always) then need[n] = pkg end
        end
    end
    local standing = nil
    for n, s in pairs(Slots) do
        if need[n] and not s.last_load then
            local now = P.game_time()
            if now >= P.LoadPace.next_at and now >= P.LoadPace.quiet_until then
                P.LoadPace.next_at = now + 2
                set_slot(n, true); Ours[n] = true
                log("loading %s (%s) for the other player", n, need[n])
            end
        elseif need[n] and Ours[n] and s.last_load and not s.vis and P.sobj(s) then
            pcall(function() P.sobj(s):SetShouldBeVisible(true) end)
        elseif need[n] and not Ours[n] and s.last_load and not s.vis_want and P.sobj(s) then
            -- our game hid this area (walked past a visibility trigger) but a friend is in it: an
            -- invisible area has no floor, so teleporting there (F6) dropped players out of the map
            pcall(function() P.sobj(s):SetShouldBeVisible(true) end)
            s.vis_forced = true
            log("showing %s (%s) again for the other player", n, need[n])
        elseif not need[n] and not Ours[n] and s.vis_forced and s.last_load and P.sobj(s) then
            local now = P.game_time()
            s.unshown_since = s.unshown_since or now
            if now - s.unshown_since >= 10 and P.tp_keep_ok(n, s) then s.unshown_since = now end
            if now - s.unshown_since >= 10 then
                if standing == nil then standing = floor_pkg() or false end
                if standing ~= false and (s.pkg == standing or P.stood_recently(s.pkg)) then
                    s.vis_forced, s.unshown_since = nil, nil          -- we walked in: it's ours now
                elseif standing ~= false then
                    pcall(function() P.sobj(s):SetShouldBeVisible(false) end)
                    s.vis_forced, s.unshown_since = nil, nil
                    log("hiding %s (%s) again: nobody needs it", n, tostring(s.pkg))
                end
            end
        elseif not need[n] and Ours[n] and not s.want and s.last_load then
            local now = P.game_time()
            s.unneeded_since = s.unneeded_since or now
            if now - s.unneeded_since >= 10 and P.tp_keep_ok and P.tp_keep_ok(n, s) then s.unneeded_since = now end   -- (finale 12-18)
            if now - s.unneeded_since >= 10 then
                if standing == nil then standing = floor_pkg() or false end
                if standing == false then
                    -- can't tell where we're standing: never unload (that dropped maps under players)
                elseif s.pkg and (s.pkg == standing or P.stood_recently(s.pkg)) then
                    s.want = true; Ours[n] = nil
                    log("keeping %s (%s): you're standing in it", n, s.pkg)
                else
                    P.hush(P.Quiet.RELEASE)
                    set_slot(n, false); Ours[n] = nil
                    log("releasing %s (%s): nobody needs it", n, tostring(s.pkg))
                end
            end
        end
        if need[n] or not Ours[n] then s.unneeded_since = nil end
        if need[n] then s.unshown_since = nil end
    end
end

-- Teleport (F6) preparation: load and show every area the friend's game has shown, so the teleport
-- lands on a floor. Returns ready, number of areas still loading. Called each tick until ready.
P.level_prep = function(id)
    scan_slots()
    local set = remote_levels[id]
    if not set then return true, 0 end
    local pending, waiting = 0, {}
    for slot, pkg in pairs(set) do
        local n = resolve_slot(slot, pkg)
        local s = n and Slots[n]
        if s then s.tp_at = P.game_time() end                    -- (finale 12-18: see P.tp_keep_ok)
        if s and P.sobj(s) then
            if not s.last_load then
                set_slot(n, true); Ours[n] = true
                log("loading %s (%s) for the teleport", n, pkg)
            elseif not s.vis_want and not Ours[n] then
                pcall(function() P.sobj(s):SetShouldBeVisible(true) end)
                s.vis_forced = true
            end
            -- only wait for the main areas: sub-areas inside a streamed area (RevokedToys_CHP2:LevelStreaming...)
            -- may never appear here (parent not shown, or the other game's copy differs)
            local top = n:match("^([%w_%-]+):") == Game.map
            if not s.vis and top then pending = pending + 1; waiting[#waiting + 1] = n .. "(" .. tostring(s.pkg or pkg) .. ")" end
        end
    end
    return pending == 0, pending, table.concat(waiting, " ")
end
-- (finale 12-18, LIVE: 4-player test 16:46-16:48 + two windows) Chapter 2: the areas loaded for a teleport were released 10 s later
-- ("nobody needs it") unless we stood on them: after F6 to a friend in the grinding room the stairs behind Mommy's door went away
-- (walked on, fell out of the map, "area unload"); after F6 to a friend at the station the train area and the station went away
-- (train missing until the friend started it, friend floating). Such an area stays while a friend near us (80 m) still shows it.
P.tp_keep_ok = function(n, s)
    if P.CHAPTER ~= 2 or not s then return false end
    local m, nm = P.Area.me(), P.Area.of(n)                     -- (world 12-23: next to us)
    if not m or nm and P.Area.d(nm, m) < P.Area.FREE then return true end
    if s.tp_at and P.game_time() - s.tp_at < 5 then return true end   -- (the teleport still waits for it: slow loads took 12 s live)
    if NO_BACKGROUND[s.pkg or ""] then return false end
    local p = pawn()
    local me = p and try(function() return p:K2_GetActorLocation() end)
    if not me then return true end                               -- (where we are is unknown: never drop the floor)
    for id, set in pairs(remote_levels) do
        local pl = Net.players[id]
        local x, y, z = tostring(pl and pl.state or ""):match("^(%-?[%d.]+) (%-?[%d.]+) (%-?[%d.]+)")
        x, y, z = tonumber(x), tonumber(y), tonumber(z)
        if x and y and z and (x - me.X) ^ 2 + (y - me.Y) ^ 2 + (z - me.Z) ^ 2 < 8000 * 8000 then
            for slot, pkg in pairs(set) do
                if resolve_slot(slot, pkg) == n then
                    if not s.tp_kept then s.tp_kept = true; log("keeping %s (%s): %s is near and in it", n, tostring(s.pkg), tostring(pl.name)) end
                    return true
                end
            end
        end
    end
    s.tp_kept = nil
    return false
end

-- (world 12-23, bugs 1 + 26 "area unload ... always when an area doesn't load any more because of some ingame event") The game shows and hides its
-- areas by events: boxes, the start of the minigames, checkpoint loads. In co-op they run in another order, in a friend's place, or never
-- (F6). ONE rule now, whoever or whatever asked: an area within HOLD of our player is never hidden, one within NEAR of him (or of where he
-- will be in 3 s) is loaded, once the team is far enough in the story (FROM). Farther than FREE and not wanted by the game: released as before
-- (sync_levels, 10 s). Where an area is: G, its solid parts on a 10 m grid (measured in the game, work_world/tools/geo.sh).
P.Area = { NEAR = 1500, HOLD = 2500, FREE = 4000, EVERY = 0.4, at = 0, name = {}, cols = {}, said = {}, hot = {}, n = 0,
    -- lowest checkpoint an area belongs to: not loaded ahead of the story (its door is shut, its scripts would start)
    FROM = { AfterSlide = 1, HUB = 1, TrainBlueprints = 1, PoppysRoom = 1, Hallway1 = 3, MemoryRoom = 3, ["Molding-Room"] = 4, vents_memory_to_revoketoy_CHP2 = 11,
        RevokedToys_CHP2 = 11, Hallway_Revoke = 12, Hallway_WhackHuggy = 14, ["Wack-A-Huggy"] = 14, SpiralStaircase = 16, Hallway_Statues = 20, StatuesRoom = 21,
        Hallway_WindowEscape = 21, Hallway_WT = 23, ["Water-Treatment"] = 24, water_treatment_conveyor_puzzle = 24, AfterWaterPuzzle = 25, Mommy_EndingBeginning = 27,
        MEB_ExtendedRevealArea = 28, Mommy_Chase_Redone = 29, GrindingRoom = 33, IndustrialStairs = 34 },
    -- highest checkpoint of OURS it is still loaded ahead at (no way back later; several of these lie wall to wall with rooms of the finale)
    TO = { Intro_Area_CH2 = 4, Poppy_Room_CHP2 = 4, AfterSlide = 8, Hallway1 = 22, MemoryRoom = 15, ["Molding-Room"] = 8, vents_memory_to_revoketoy_CHP2 = 14,
        RevokedToys_CHP2 = 15, Hallway_Revoke = 16, Hallway_WhackHuggy = 22, ["Wack-A-Huggy"] = 22, SpiralStaircase = 22, Hallway_Statues = 25, StatuesRoom = 25,
        Hallway_WindowEscape = 26, Hallway_WT = 28, ["Water-Treatment"] = 30, water_treatment_conveyor_puzzle = 30, AfterWaterPuzzle = 30, Mommy_EndingBeginning = 32,
        MEB_ExtendedRevealArea = 32, Mommy_Chase_Redone = 35 },
    G = {
        ["AfterSlide"] = "-4,-10,0,1 -3,-12,-1,3 -3,-11,-1,3 -3,-10,-1,8 -3,-9,-1,3 -3,-8,-10,19 -2,-23,45,75 -2,-22,45,75 -2,-21,45,75 -2,-20,45,75 -2,-19,45,75 -2,-18,45,75 -2,-12,-1,3 -2,-11,-1,8 -2,-10,-1,8 -2,-9,-1,9 -2,-8,-10,19 -1,-26,112,125 -1,-25,112,125 -1,-24,112,125 -1,-23,45,75 -1,-22,45,75 -1,-21,45,75 -1,-20,45,75 -1,-19,45,75 -1,-18,45,75 -1,-12,-1,3 -1,-11,-5,9 -1,-10,-5,13 -1,-10,19,21 -1,-10,24,25 -1,-9,-2,53 -1,-8,-10,49 -1,-7,-1,53 -1,-6,-1,52 -1,-5,3,27 -1,-5,33,35 -1,-4,3,27 0,-26,112,125 0,-25,112,125 0,-24,112,125 0,-23,45,75 0,-22,45,75 0,-21,45,75 0,-20,45,75 0,-19,45,75 0,-18,45,75 0,-12,-1,3 0,-11,-5,9 0,-10,-20,-13 0,-10,-5,9 0,-9,-1,53 0,-8,-10,49 0,-7,-2,53 0,-6,-2,52 1,-23,45,75 1,-22,45,75 1,-21,45,75 1,-20,45,75 1,-19,45,75 1,-18,45,75 1,-11,-41,9 1,-10,-41,9 1,-9,-27,-23 1,-9,-4,9 2,-11,-41,9 2,-10,-41,9 2,-9,-4,3",
        ["AfterWaterPuzzle"] = "-12,12,32,34 -12,13,31,38 -11,10,23,39 -11,11,23,39 -11,12,20,25 -11,12,31,41 -11,13,20,25 -11,13,31,40 -10,10,23,39 -10,11,16,41 -10,12,16,41 -10,13,20,25 -10,13,29,44 -10,14,29,42 -9,10,23,39 -9,11,16,39 -9,12,16,41 -9,13,31,33 -9,14,31,42",
        ["GrindingRoom"] = "-8,4,-5,-4 -7,4,-5,-4 -7,7,-5,8 -6,2,-5,0 -6,3,-12,3 -6,4,-9,6 -6,5,-9,4 -6,7,-5,8 -6,10,-5,0 -6,11,-5,0 -5,2,-5,0 -5,3,-12,6 -5,4,-17,6 -5,5,-9,6 -5,6,-7,6 -5,7,-7,8 -5,8,-7,6 -5,9,-7,6 -5,10,-7,8 -5,11,-5,0 -4,3,-12,3 -4,4,-7,6 -4,5,-9,2 -4,7,-5,8 -3,4,-6,-4 -3,5,-1,1 -3,7,-5,8",
        ["HUB"] = "-24,-4,4,6 -5,-6,4,37 -5,-5,-2,0 -5,-5,4,37 -5,-4,-2,0 -5,-4,4,37 -5,-3,-2,0 -5,-3,4,37 -5,-2,4,37 -5,-1,4,37 -5,0,4,37 -5,1,4,37 -5,2,4,37 -5,3,4,37 -5,4,4,37 -4,-6,-2,37 -4,-5,-2,0 -4,-5,4,37 -4,-4,-2,37 -4,-3,-2,37 -4,-2,2,37 -4,-1,2,37 -4,0,2,37 -4,1,2,37 -4,2,2,37 -4,3,3,37 -4,4,3,37 -3,-6,-2,37 -3,-5,-2,37 -3,-4,-2,37 -3,-3,-2,37 -3,-2,-2,37 -3,-1,-2,37 -3,0,-9,37 -3,1,0,37 -3,2,2,37 -3,3,3,37 -3,4,3,37 -2,-7,14,17 -2,-6,-2,37 -2,-5,-2,37 -2,-4,-2,37 -2,-3,-2,37 -2,-2,-2,37 -2,-1,-9,37 -2,0,-9,39 -2,1,-7,37 -2,2,-1,37 -2,3,3,37 -2,4,3,37 -1,-6,-2,37 -1,-5,-2,37 -1,-4,-2,37 -1,-3,-2,37 -1,-2,-2,37 -1,-1,-7,40 -1,-1,48,55 -1,0,-9,40 -1,0,48,55 -1,1,-9,37 -1,2,-1,37 -1,3,3,37 -1,4,4,37 0,-6,-2,37 0,-5,-2,37 0,-4,-2,37 0,-3,-2,37 0,-2,-2,37 0,-1,-7,37 0,-1,48,55 0,0,-9,37 0,0,48,55 0,1,-9,37 0,2,-1,37 0,3,3,37 0,4,4,37 1,-6,-2,37 1,-5,-2,37 1,-4,-2,37 1,-3,-2,37 1,-2,-2,37 1,-1,-9,37 1,0,-9,37 1,1,-7,37 1,2,-1,37 1,3,3,37 1,4,3,37 2,-6,-2,37 2,-5,-2,37 2,-4,-2,37 2,-3,-2,37 2,-2,-2,37 2,-1,-8,37 2,0,-8,37 2,1,0,37 2,2,2,37 2,3,3,37 2,4,3,37 3,-6,-2,37 3,-5,-2,0 3,-5,4,37 3,-4,-2,37 3,-3,-2,37 3,-2,2,37 3,-1,2,37 3,0,2,37 3,1,2,37 3,2,2,37 3,3,3,37 3,4,3,37 4,-6,4,37 4,-5,-2,0 4,-5,4,37 4,-4,-2,0 4,-4,4,37 4,-3,-2,0 4,-3,4,37 4,-2,4,37 4,-1,4,37 4,0,4,37 4,1,4,37 4,2,4,37 4,3,3,37 4,4,4,37",
        ["Hallway1"] = "-4,-5,-7,-4 -4,-4,-13,-1 -4,-3,-13,-1 -4,-2,-9,-1 -4,-1,-9,1 -4,0,-7,1 -4,1,-14,-8 -3,-5,-7,-4 -3,-4,-13,-1 -3,-3,-13,0 -3,-2,-11,1 -3,-1,-11,1 -3,0,-11,1 -2,-5,-7,-4 -2,-4,-13,-1 -2,-3,-13,0 -2,-2,-11,0 -2,-1,-9,0 -2,0,-8,0",
        ["Hallway_Revoke"] = "-7,-2,9,11 -6,-2,9,11 -3,-2,-9,-8 -3,-1,-14,-7 -3,0,-14,0 -3,1,-14,0 -2,-2,-14,-13 -2,-1,-15,-5 -2,0,-16,0 -2,1,-14,-8 -2,1,-2,-1 -1,-2,-14,-13 -1,-1,-15,-5 -1,0,-16,-5 -1,1,-14,-11 0,-1,-14,-11 0,0,-18,-4 0,1,-14,-8 0,2,-14,-12 1,0,-16,-8 1,1,-14,-8 1,2,-14,-8 2,0,-16,-8 2,1,-18,6 2,2,-18,6 3,1,-17,7 3,2,-17,7 4,1,-8,12 4,2,-8,12",
        ["Hallway_Statues"] = "-5,1,-7,-3 -5,2,-7,-3 -5,3,-7,-3 -4,1,-7,-3 -4,2,-8,4 -4,3,-8,4 -4,4,-7,-1 -3,1,-7,-3 -3,2,-8,5 -3,3,-7,5 -2,1,-7,-3 -2,2,-7,5 -2,3,-7,5 -2,18,-15,10 -2,19,-15,10 -2,20,-15,10 -1,1,-7,0 -1,2,-8,0 -1,3,-8,0 -1,18,-15,10 -1,19,-15,10 -1,20,-15,10 0,1,-7,0 0,2,-7,0 0,3,-7,0 6,0,-8,-7",
        ["Hallway_WT"] = "-14,16,34,45 -14,17,34,43 -13,16,29,45 -13,17,30,45 -13,18,29,33 -13,19,29,34 -12,14,15,17 -12,15,15,37 -12,16,14,43 -12,17,30,43 -11,14,4,28 -11,15,4,37 -11,16,13,39 -11,17,27,39 -10,14,1,28 -10,15,1,30 -9,14,1,28 -9,15,1,30 -8,14,0,28 -8,15,-15,30 -8,16,-15,6 -8,17,-15,2 -7,14,-51,-5 -7,14,0,25 -7,15,-51,25 -7,16,-51,6 -7,17,-15,3 -6,14,-51,-5 -6,15,-51,-1 -6,16,-51,6 -6,17,-36,5 -6,18,-36,1 -5,14,-51,7 -5,15,-86,7 -5,16,-86,21 -5,17,-86,21 -5,18,-82,-54 -5,18,-36,21 -4,14,-51,7 -4,15,-86,7 -4,16,-86,21 -4,17,-86,21 -4,18,-82,-54 -4,18,-46,21 -3,14,-51,7 -3,15,-86,7 -3,16,-86,21 -3,17,-86,21 -3,18,-82,-54 -3,18,-46,21 -2,14,-51,7 -2,15,-86,7 -2,16,-86,21 -2,17,-86,21 -2,18,-82,-54 -2,18,-46,21 -1,14,-51,-5 -1,15,-51,-5 -1,16,-51,-5",
        ["Hallway_WhackHuggy"] = "1,-1,-7,0 1,0,-7,0 2,-2,-7,-3 2,-1,-7,0 2,0,-8,0 3,-2,-8,-4 3,-1,-8,0 3,0,-8,0 3,1,-8,-4 4,-2,-8,-4 4,-1,-8,1 4,0,-8,1 4,0,5,9 4,1,-8,-4 5,-2,-8,-4 5,-1,-8,-4 5,0,-8,-4 5,1,-8,-4 6,-2,-8,-4 6,-1,-8,-4 6,0,-8,-4 6,1,-8,-4",
        ["Hallway_WindowEscape"] = "-3,16,-2,-1 -3,16,3,4 -3,17,-2,-1 -3,17,3,4 -2,4,-2,4 -2,5,-2,4 -2,6,-2,4 -2,7,-2,4 -2,8,-2,4 -2,9,-2,4 -2,10,-2,4 -2,11,-2,4 -2,12,-2,4 -2,13,-2,4 -2,14,-2,4 -2,15,-5,5 -2,16,-3,5 -2,17,-5,5 -2,18,-5,4 0,11,-5,-3 0,12,-5,-3",
        ["IndustrialStairs"] = "-5,5,-6,20 -5,6,-13,20 -4,4,1,17 -4,5,-6,36 -4,6,-14,36 -4,7,-2,17 -3,4,-4,22 -3,5,-6,24 -3,6,-13,36 -2,5,-1,24",
        ["Intro_Area_CH2"] = "-15,-54,-5267,-5265 -15,-53,-5267,-5265 -14,-54,-5267,-5265 -14,-53,-5267,-5265 -13,-3,-5267,-5264 -13,-2,-5267,-5264 -11,14,-5183,-5177 -10,14,-5183,-5177 -4,-56,-5267,-5265 -4,-29,74,144 -4,-28,74,144 -4,-27,74,144 -4,-26,74,144 -4,-25,74,144 -4,-24,74,144 -4,-23,74,144 -4,-22,74,144 -4,-21,74,144 -3,-56,-5264,-5263 -3,-33,143,151 -3,-32,143,151 -3,-31,143,151 -3,-30,143,151 -3,-29,74,151 -3,-29,173,174 -3,-28,74,151 -3,-28,173,174 -3,-27,74,151 -3,-27,173,174 -3,-26,74,151 -3,-26,173,174 -3,-25,74,144 -3,-25,173,174 -3,-24,74,144 -3,-24,173,174 -3,-23,74,144 -3,-22,74,144 -3,-21,74,144 -2,-33,143,151 -2,-32,143,151 -2,-32,169,174 -2,-31,143,151 -2,-31,167,174 -2,-30,143,151 -2,-30,165,175 -2,-29,74,151 -2,-29,165,175 -2,-28,74,151 -2,-28,169,175 -2,-27,74,151 -2,-27,169,174 -2,-26,74,151 -2,-26,164,179 -2,-25,74,144 -2,-25,164,179 -2,-24,74,144 -2,-24,164,179 -2,-23,74,144 -2,-22,74,144 -2,-21,74,144 -1,-36,169,179 -1,-35,169,178 -1,-34,169,180 -1,-33,143,151 -1,-33,169,178 -1,-32,143,151 -1,-32,169,181 -1,-31,143,151 -1,-31,155,175 -1,-30,143,151 -1,-30,155,175 -1,-29,74,151 -1,-29,155,175 -1,-28,74,151 -1,-28,155,175 -1,-27,74,151 -1,-27,164,179 -1,-26,74,151 -1,-26,164,179 -1,-25,74,179 -1,-24,74,179 -1,-23,74,144 -1,-23,164,179 -1,-22,74,144 -1,-21,74,144 0,-57,156,166 0,-56,156,166 0,-55,156,166 0,-33,143,151 0,-32,143,151 0,-32,169,174 0,-31,143,151 0,-31,155,174 0,-30,143,151 0,-30,155,175 0,-29,74,175 0,-28,74,151 0,-28,155,175 0,-27,74,151 0,-27,169,174 0,-27,183,185 0,-26,74,151 0,-26,164,179 0,-25,74,179 0,-24,74,179 0,-23,74,144 0,-23,164,179 0,-22,74,144 0,-21,74,144 1,-57,156,166 1,-56,156,166 1,-55,156,166 1,-33,143,151 1,-32,143,151 1,-31,143,151 1,-31,156,167 1,-30,143,151 1,-30,156,174 1,-29,74,174 1,-28,74,151 1,-28,173,174 1,-27,74,151 1,-27,173,174 1,-26,74,151 1,-26,164,179 1,-25,74,144 1,-25,164,179 1,-24,74,144 1,-24,164,179 1,-23,74,144 1,-22,74,144 1,-21,74,144 2,-33,143,151 2,-32,143,151 2,-31,143,151 2,-30,143,151 2,-30,156,166 2,-29,74,151 2,-29,156,158 2,-29,164,166 2,-28,74,151 2,-27,74,151 2,-26,74,151 2,-26,164,179 2,-25,74,144 2,-25,164,179 2,-24,74,144 2,-24,164,179 2,-23,74,144 2,-22,74,144 2,-21,74,144",
        ["MEB_ExtendedRevealArea"] = "-11,11,31,36 -11,12,30,36 -10,11,31,36 -10,12,30,36",
        ["MemoryRoom"] = "-7,0,4,6 -7,1,4,6 -7,2,4,6 -6,-8,-2,1 -6,-2,-19,14 -6,-1,-19,14 -6,0,-15,14 -6,1,-13,14 -6,2,-1,6 -5,-2,-19,14 -5,-1,-19,15 -5,0,-28,-22 -5,0,-15,15 -5,1,-13,14 -5,2,-1,6 -4,-2,-13,14 -4,-1,-20,15 -4,0,-20,15 -4,1,-13,14 21,-31,-170,-161 21,-30,-170,-161 22,-31,-170,-161 22,-30,-170,-161",
        ["Molding-Room"] = "-7,-6,-15,2 -7,-5,-15,2 -7,-4,-13,0 -7,-3,-13,5 -7,-2,-13,5 -6,-5,-13,0 -6,-4,-13,2 -6,-3,-13,6 -6,-2,-13,6 -5,-5,-13,0 -5,-4,-15,0 -5,-3,-15,6 -5,-2,-13,6 -4,-5,-13,-1 -4,-4,-13,-1 -4,-3,-13,-1 -4,-2,-13,-1",
        ["Mommy_Chase_Redone"] = "-17,6,-27,-24 -17,9,-5,1 -17,10,-15,1 -17,11,-5,1 -16,9,-19,5 -16,10,-19,5 -16,11,-5,1 -15,8,-9,1 -15,9,-30,5 -15,10,-30,5 -15,11,-6,2 -15,12,-6,0 -14,8,-9,1 -14,9,-30,3 -14,10,-30,5 -14,11,-16,5 -14,12,-6,0 -13,9,-30,3 -13,10,-30,5 -13,11,-16,5 -13,12,-6,0 -12,8,-9,4 -12,9,-11,12 -12,10,-18,12 -12,11,-23,7 -12,12,-6,6 -12,13,3,6 -11,8,-10,5 -11,9,-14,12 -11,10,-18,7 -11,11,-18,7 -11,12,-6,7 -11,13,1,7 -10,8,2,4 -10,9,-14,8 -10,10,-18,4 -10,11,-18,8 -10,12,-11,8 -10,13,3,6 -9,9,-14,7 -9,10,-16,10 -9,11,-13,10 -9,12,-11,8 -9,13,1,7 -9,16,-5,-2 -8,9,-14,1 -8,10,-16,10 -8,11,-14,10 -8,12,-11,8 -8,13,3,6 -8,31,-5485,-5483 -7,9,-8,1 -7,10,-15,11 -7,11,-14,7 -7,12,-5,6 -7,13,3,6 -6,9,-8,1 -6,10,-8,6 -6,11,-5,7 -6,11,10,17 -6,12,-5955,-5953 -6,12,-5,3 -6,12,10,17 -5,10,-5,6 -5,11,-6,8 -5,12,-5,3 -5,12,10,13 -4,10,-5,4 -4,11,-5,4 -4,12,-5,3 -1,18,34,35",
        ["Mommy_EndingBeginning"] = "-45,-26,10,14 -12,11,19,21 -12,12,19,21 -11,11,17,34 -11,12,17,32 -11,13,10,26 -11,14,10,23 -10,11,17,34 -10,12,10,32 -10,13,10,26 -10,14,10,26 -9,12,9,18 -9,13,9,18 -9,14,10,18 -8,11,5,8 -8,12,9,17 -8,13,10,17 -7,8,5,12 -7,9,5,14 -7,10,4,14 -7,11,4,17 -7,12,10,17 -7,13,10,18 -6,8,4,12 -6,9,4,14 -6,10,5,14 -6,11,5,31 -6,12,6,31 -6,13,10,17 -5,8,4,11 -5,9,4,12 -5,10,5,11 -5,11,5,31 -5,12,6,31 -4,8,4,12 -4,9,4,18 -4,10,12,26 -4,11,9,26 -4,12,9,22 -3,8,5,6 -3,9,5,6 -3,10,12,27 -3,11,12,27 -3,12,13,15 -2,10,12,19 -2,11,12,20 -2,12,13,15",
        ["Poppy_Room_CHP2"] = "-4,-37,169,175 -4,-36,169,175 -3,-37,169,175 -3,-36,169,175 -2,-37,169,175 -2,-36,169,175 -1,-37,164,175 -1,-36,164,175 0,-37,169,175 0,-36,169,175 1,-37,169,175 1,-36,169,175 2,-37,169,180 2,-36,169,180 3,-37,169,185 3,-36,169,185 4,-37,174,185 4,-36,174,185 5,-37,179,185 5,-36,179,185",
        ["RevokedToys_CHP2"] = "-3,-3,-5118,-5112 -3,-2,-5118,-5112 -3,0,-5089,-5086 -2,1,-23,-7 -2,2,-23,-7 -2,3,-23,-10 -1,1,-24,-10 -1,2,-25,-9 -1,3,-21,-9 0,1,-24,-10 0,2,-25,-6 0,3,-24,-10 1,0,-5128,-5122 1,1,-5128,-5122 1,1,-24,-8 1,2,-24,-8 1,3,-21,-10 2,1,-14,-13 2,2,-16,-9 2,3,-15,-9",
        ["SpiralStaircase"] = "3,-1,-1,16 3,0,-1,16 3,1,-3,16 4,-1,-1,16 4,0,-1,16 4,1,-4,16 4,2,9,12 5,-1,4,16 5,0,4,16 5,1,2,19 5,2,9,12 6,-1,-12,0 6,-1,4,16 6,0,-12,0 6,0,4,16 6,1,-8,-7 6,1,4,20 7,-1,-11,18 7,0,-11,22 7,1,-8,-7 7,1,8,22 7,2,6,22 7,3,6,22 7,4,12,22 7,5,17,22 7,6,17,18 8,-1,-8,-7 8,0,-8,-7 8,0,8,21 8,1,7,22 8,2,13,22 8,3,13,22 8,4,11,22 8,5,13,22 8,6,13,19 9,0,8,21 9,1,9,26 9,2,9,22 9,3,9,22 9,4,9,22 9,5,9,33 9,6,12,34 9,7,21,28 10,0,13,18 10,1,13,19 10,2,12,24 10,3,13,22 10,4,13,22 11,0,13,16 11,1,13,16 11,2,13,16 11,3,13,22 11,4,13,22",
        ["StatuesRoom"] = "-5,2,-8,0 -5,3,-8,1 -4,2,-8,0 -4,3,-8,1 -3,16,-9,-2 -3,17,-9,-2 -2,3,-14,8 -2,4,-14,9 -2,5,-14,10 -2,6,-14,10 -2,7,-14,10 -2,8,-14,9 -2,9,-14,8 -2,10,-14,8 -2,11,-14,8 -2,12,-14,8 -2,13,-16,9 -2,14,-14,8 -2,15,-14,8 -2,16,-16,8 -2,17,-15,9 -2,18,-15,9 -2,19,-22,9 -2,20,-22,9 -2,21,-22,9 -2,22,-15,9 -2,23,-15,9 -2,24,-15,9 -2,25,-15,9 -2,26,-15,9 -2,27,-15,9 -2,28,-15,9 -2,29,-15,9 -2,30,-15,9 -2,31,-15,9 -2,32,-15,9 -2,33,-15,9 -2,34,-15,9 -2,35,-15,9 -2,36,-15,9 -2,37,-15,9 -1,3,-14,8 -1,4,-14,9 -1,5,-14,10 -1,6,-14,9 -1,7,-14,10 -1,8,-14,10 -1,9,-14,8 -1,10,-14,8 -1,11,-14,8 -1,12,-14,8 -1,13,-14,8 -1,14,-14,8 -1,15,-14,8 -1,16,-14,8 -1,17,-15,9 -1,18,-15,10 -1,19,-22,10 -1,20,-22,10 -1,21,-22,9 -1,22,-22,9 -1,23,-15,-13 -1,23,7,9 -1,24,-15,-13 -1,24,7,9 -1,25,-15,-13 -1,25,7,9 -1,26,-15,-13 -1,26,7,9 -1,27,-15,-13 -1,27,7,9 -1,28,-15,-13 -1,28,7,9 -1,29,-15,-13 -1,29,7,9 -1,30,-15,-13 -1,30,7,9 -1,31,-15,-13 -1,31,7,9 -1,32,-15,-13 -1,32,7,9 -1,33,-15,-13 -1,33,7,9 -1,34,-15,-13 -1,34,7,9 -1,35,-15,-13 -1,35,7,9 -1,36,-15,-13 -1,36,7,9 -1,37,-15,-13 -1,37,7,9 0,3,-14,8 0,4,-14,10 0,5,-14,12 0,6,-14,9 0,7,-14,10 0,8,-14,9 0,9,-14,8 0,10,-14,9 0,11,-14,9 0,12,-14,8 0,13,-14,9 0,14,-19,8 0,15,-14,8 0,16,-14,8 0,17,-15,10 0,18,-15,10 0,19,-22,10 0,20,-22,10 0,21,-22,9 0,22,-22,9 0,23,-15,-13 0,23,7,9 0,24,-15,-13 0,24,7,9 0,25,-15,-13 0,25,7,9 0,26,-15,-13 0,26,7,9 0,27,-15,-13 0,27,7,9 0,28,-15,-13 0,28,7,9 0,29,-15,-13 0,29,7,9 0,30,-15,-13 0,30,7,9 0,31,-15,-13 0,31,7,9 0,32,-15,-13 0,32,7,9 0,33,-15,-13 0,33,7,9 0,34,-15,-13 0,34,7,9 0,35,-15,-13 0,35,7,9 0,36,-15,-13 0,36,7,9 0,37,-15,-13 0,37,7,9 1,3,-14,8 1,4,-14,8 1,5,-14,10 1,6,-14,10 1,7,-14,9 1,8,-14,9 1,9,-17,8 1,10,-19,9 1,11,-14,9 1,12,-14,8 1,13,-14,9 1,14,-17,8 1,15,-14,8 1,16,-14,8 1,17,-15,10 1,18,-15,10 1,19,-22,10 1,20,-22,10 1,21,-22,9 1,22,-22,9 1,23,-15,9 1,24,-15,9 1,25,-15,9 1,26,-15,9 1,27,-15,9 1,28,-15,9 1,29,-15,9 1,30,-15,9 1,31,-15,9 1,32,-15,9 1,33,-15,9 1,34,-15,9 1,35,-15,9 1,36,-15,9 1,37,-15,9 2,11,-12,-10 2,14,-12,-10",
        ["TrainBlueprints"] = "-2,2,2,11 -2,3,2,11 -1,2,2,11 -1,3,2,11 0,2,2,11 0,3,2,11 1,2,2,11 1,3,2,11 2,2,2,11 2,3,2,11 22,-5,-1,17 22,-4,-1,17 22,-3,-1,17 23,-5,-1,17 23,-4,-1,17 23,-3,-1,17 24,-5,-1,17 24,-4,-1,17 24,-3,-1,17 25,-5,-1,17 25,-4,-1,17 25,-3,-1,17 26,-7,-24,62 26,-6,-24,62 26,-5,-24,62 26,-4,-24,62 26,-3,-24,62 26,-2,-24,62 26,-1,-24,62 27,-7,-24,62 27,-6,-24,62 27,-5,-24,62 27,-4,-24,62 27,-3,-24,62 27,-2,-24,62 27,-1,-24,62 28,-7,-24,62 28,-6,-24,62 28,-5,-24,62 28,-4,-24,62 28,-3,-24,62 28,-2,-24,62 28,-1,-24,62 29,-7,-24,62 29,-6,-24,62 29,-5,-24,62 29,-4,-24,62 29,-3,-24,62 29,-2,-24,62 29,-1,-24,62 30,-7,-24,62 30,-6,-24,62 30,-5,-24,62 30,-4,-24,62 30,-3,-24,62 30,-2,-24,62 30,-1,-24,62 31,-7,-24,62 31,-6,-24,62 31,-5,-24,62 31,-4,-24,62 31,-3,-24,62 31,-2,-24,62 31,-1,-24,62 32,-7,-24,62 32,-6,-24,62 32,-5,-24,62 32,-4,-24,62 32,-3,-24,62 32,-2,-24,62 32,-1,-24,62 33,-7,-24,62 33,-6,-24,62 33,-5,-24,62 33,-4,-24,62 33,-3,-24,62 33,-2,-24,62 33,-1,-24,62 34,-7,-24,62 34,-6,-24,62 34,-5,-24,62 34,-4,-24,62 34,-3,-24,62 34,-2,-24,62 34,-1,-24,62 35,-7,-24,62 35,-6,-24,62 35,-5,-24,62 35,-4,-24,62 35,-3,-24,62 35,-2,-24,62 35,-1,-24,62 36,-7,-24,62 36,-6,-24,62 36,-5,-24,62 36,-4,-24,62 36,-3,-24,62 36,-2,-24,62 36,-1,-24,62 39,-5,-1,17 39,-4,-1,17 39,-3,-1,17 40,-5,-1,17 40,-4,-1,17 40,-3,-1,17 41,-5,-1,17 41,-4,-1,17 41,-3,-1,17 42,-5,-1,17 42,-4,-1,17 42,-3,-1,17 43,-5,-1,17 43,-4,-1,17 43,-3,-1,17 44,-5,-1,17 44,-4,-1,17 44,-3,-1,17 45,-5,-1,17 45,-4,-1,17 45,-3,-1,17 46,-5,-1,17 46,-4,-1,17 46,-3,-1,17 47,-5,-1,17 47,-4,-1,17 47,-3,-1,17 48,-5,-1,17 48,-4,-1,17 48,-3,-1,17 49,-5,-1,17 49,-4,-1,17 49,-3,-1,17",
        ["Wack-A-Huggy"] = "1,0,-6,-3 2,0,-6,-3 3,-2,-8,1 3,-1,-8,1 3,-1,4,6 3,0,-8,1 3,0,4,6 3,1,-8,1 4,-2,-8,1 4,-1,-8,6 4,0,-8,6 4,1,-8,1 5,-2,-8,1 5,-1,-8,6 5,0,-8,6 5,1,-8,6 6,-2,-8,1 6,-1,-8,6 6,0,-8,6 6,1,-8,6 7,-1,-6,0 7,0,-5,0 8,-1,-5,0 8,0,-5,0",
        ["vents_memory_to_revoketoy_CHP2"] = "-5,0,-13,-11 -5,1,-13,-11 -4,0,-14,-11 -4,1,-15,-6 -4,2,-15,-6 -3,1,-15,-6 -3,2,-15,-6 -2,1,-13,-11 -2,2,-13,-9 -1,1,-13,-11 -1,2,-13,-11",
    } }
function P.Area.of(n)                                    -- slot -> area name (also of an area that is not loaded)
    local A = P.Area
    if A.name[n] == nil then
        local o = Slots[n] and P.sobj(Slots[n])
        local f = o and try(function() return o:GetWorldAssetPackageFName():ToString() end)
        if not f then return nil end
        A.name[n] = f:match("([^/]+)$") or false
    end
    return A.name[n] or nil
end
function P.Area.dist(name, x, y, z)                       -- cm to the nearest solid part of that area (1e9 = not known)
    local A = P.Area
    local c = A.cols[name]
    if c == nil then
        c = false
        if A.G[name] then
            c = {}
            for cx, cy, a, b in A.G[name]:gmatch("(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)") do c[#c + 1] = { cx * 1000, cy * 1000, a * 100, b * 100 } end
        end
        A.cols[name] = c
    end
    if not c then return 1e9 end
    local best = 1e18
    for i = 1, #c do
        local q = c[i]
        local dx = x < q[1] and q[1] - x or x > q[1] + 1000 and x - q[1] - 1000 or 0
        local dy = y < q[2] and q[2] - y or y > q[2] + 1000 and y - q[2] - 1000 or 0
        local dz = z < q[3] and q[3] - z or z > q[4] and z - q[4] or 0
        local d = dx * dx + dy * dy + dz * dz
        if d < best then best = d end
    end
    return math.sqrt(best)
end
function P.Area.me()                                      -- our place and where we will be in 3 s; nil while the game (re)places us
    local p = pawn()
    if not p or Game.loading or Game.dead or P.TrainGo.last == true or (Game.unplaced and Game.unplaced()) or not P.SpawnAt and LOCAL_CP < 0
        or (P.SpawnAt and P.game_time() - P.SpawnAt < 2) then return nil end
    local l, v = p:K2_GetActorLocation(), p:GetVelocity()
    return { l.X, l.Y, l.Z, l.X + v.X * 3, l.Y + v.Y * 3, l.Z + math.max(-6000, v.Z * 3) }
end
function P.Area.d(name, m)
    if not P.Area.G[name] then return P.stood_recently(name) and 0 or 1e9 end      -- (not measured: at least the floor of the last minute)
    return math.min(P.Area.dist(name, m[1], m[2], m[3]), P.Area.dist(name, m[4], m[5], m[6]))
end
function P.Area.team_cp(m)                                -- our checkpoint, or that of a friend within 80 m (he opened the way)
    local c = LOCAL_CP
    for id, pl in pairs(Net.players) do
        local q = id < 900 and pl.ps
        if q and q.map == Game.map and (q.cp or -1) > c and (q.x - m[1]) ^ 2 + (q.y - m[2]) ^ 2 + (q.z - m[3]) ^ 2 < 8000 * 8000 then c = q.cp end
    end
    return c
end
-- somebody (our game's own event, a friend's event run here, the mod) just changed an area: is one gone that our player needs?
function P.Area.look(why)
    local A = P.Area
    if A.busy or P.CHAPTER ~= 2 or not SYNC_LEVELS then return end
    local m
    for n, s in pairs(Slots) do
        if s.last_load and (s.vis_want or s.held) then
            local o = P.sobj(s)
            if o and (o:ShouldBeLoaded() == false or o.bShouldBeVisible == false) then
                m = m or A.me()
                if not m then return end
                local name = A.of(n) or "?"
                local d = A.d(name, m)
                if d < A.HOLD then
                    A.busy = true
                    pcall(function() o:SetShouldBeLoaded(true); o:SetShouldBeVisible(true) end)
                    A.busy = nil
                    -- (the game does not want it any more: from now on we hold it, released when it is far away)
                    s.last_load, s.want, s.vis_want, s.held, Ours[n] = true, false, true, true, true
                    A.n = A.n + 1
                    if A.dist(name, m[1], m[2], m[3]) < 300 then P.Void.watch = { pkg = name, t = P.game_time() } end   -- (maybe the floor we stand on, see P.Void)
                    local k = name .. "|" .. why
                    if P.game_time() - (A.said[k] or -100) > 20 then
                        A.said[k] = P.game_time()
                        log("area %s stays: %s wanted to hide it, %.0f m from us (checkpoint %d, at %.0f %.0f %.0f)", name, why, d / 100, LOCAL_CP, m[1], m[2], m[3])
                    end
                else
                    A.last = ("%s hidden by %s, %.0f m from us, checkpoint %d"):format(name, why, math.min(d / 100, 9999), LOCAL_CP)
                    if P.game_time() - (A.said[name] or -100) > 20 then A.said[name] = P.game_time(); log("area %s", A.last) end
                end
            end
        end
    end
end
table.insert(P.Handlers.tick, function(dt, have)
    local A = P.Area
    if P.CHAPTER ~= 2 or not SYNC_LEVELS or not have then return end
    local now = P.game_time()
    -- (every frame, the areas round us only: an engine event hid one just now. NOT by hooks on the engine's SetShouldBeVisible / SetShouldBeLoaded:
    -- LIVE, all three windows froze for good in the next level load)
    for i = 1, #A.hot do if A.hot[i].bShouldBeVisible == false then A.hot = {}; A.look("the game"); break end end
    if now - A.at < A.EVERY then return end
    A.at = now
    A.hot = {}
    local m = A.me()
    if not m then return end
    A.look("the game (slow)")
    for n, s in pairs(Slots) do
        local name = s.last_load and s.vis_want and n:find("^FinalMain") and A.of(n)      -- (only slots of the main map: they live as long as the world)
        local o = name and A.d(name, m) < A.HOLD and P.sobj(s)
        if o then
            A.hot[#A.hot + 1] = o
        end
    end
    local cp, best, bn = A.team_cp(m), 1e18, nil
    for n, s in pairs(Slots) do
        local name = A.of(n)
        if name and A.G[name] and not (s.last_load and s.vis_want) and cp >= (A.FROM[name] or 0) and LOCAL_CP <= (A.TO[name] or 99) then
            local d = A.d(name, m)
            if d < A.NEAR and d < best then best, bn = d, n end
        end
    end
    if bn then                                             -- (one per look, the nearest first)
        local s = Slots[bn]
        A.busy = true
        set_slot(bn, true)
        A.busy = nil
        s.vis_want, s.held, Ours[bn] = true, true, not s.want or nil
        log("area %s loaded: %.0f m from us and nobody had asked for it (checkpoint %d, at %.0f %.0f %.0f)", tostring(A.of(bn)), best / 100, LOCAL_CP, m[1], m[2], m[3])
    end
end)
table.insert(P.Handlers.unload, function() P.Area.name, P.Area.said, P.Area.hot = {}, {}, {} end)
-- (world 12-23, bugs 1-3: out of the map, whatever took the floor away) Where we last stood is remembered; falling with nothing at all
-- underneath (300 m, also what only players bump into), and the area we stood on gone or 30 m deep already = back there. Slides, swings,
-- jumps and the game's own death pits are not touched (something is below, or less than 30 m with the area still there): its area is loaded again, no gravity until its floor is there. No floor for 15 s: to the friend / the checkpoint.
P.Void = { at = 0, EVERY = 0.1, DEEP = 3000, safe = nil, R = nil, n = 0 }
function P.Void.free(p, h) pcall(function() p.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 }; if h.g then p.CharacterMovement.GravityScale = h.g end end) end
function P.Void.gone(pkg)                             -- is the area we stood on not shown any more?
    for _, s in pairs(Slots) do
        local o = pkg and s.pkg == pkg and P.sobj(s)
        if o then return o:IsLevelVisible() ~= true end
    end
    return false
end
function P.Void.floor(p, l, down)                        -- anything below us?
    down = down or 30000
    if Game.mv.floor_z(l.X, l.Y, l.Z, down) then return true end
    local X = Game.tpx
    if not (X and X.sweep) then return false end
    local S = { ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"), pawn = p, prof = FName("Pawn"), r = 30, h = 60, skip = { p } }
    local ok, d = pcall(X.sweep, S, l.X, l.Y, l.Z, l.X, l.Y, l.Z - down)
    return not ok or d ~= nil
end
-- (12-24, LIVE: the ride down the first slide has nothing below it for our traces, everybody was thrown back to the hole for ever)
-- "ride": the game's slide (FallIntoSlide_BP) has us; "near": we fall towards its entrance below. Not out of the map.
function P.Void.slide(l)
    local near
    for _, a in ipairs(FindAllOf("FallIntoSlide_BP_C") or {}) do
        if valid(a) then
            if a.HasRetractedHands == true and (tonumber(a.DistanceLeft) or 0) > 0 then return "ride" end
            local q = a:K2_GetActorLocation()
            local d = l.Z - q.Z
            if d > -200 and d < 6000 and math.abs(l.X - q.X) < 1200 and math.abs(l.Y - q.Y) < 1200 then near = "near" end
        end
    end
    return near
end
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.Void
    if P.CHAPTER ~= 2 or not have or Game.loading or Config.void_guard == false or Config.void_guard == "false" then return end
    local now = P.game_time()
    if V.watch and now - V.watch.t > 3 then V.watch = nil end
    if now - V.at < V.EVERY and not V.watch then return end
    V.at = now
    local p = pawn()
    if not p or Game.dead or (Game.unplaced and Game.unplaced()) or (P.SpawnAt and now - P.SpawnAt < 4) or not Game.mv or not Game.mv.floor_z then V.safe, V.R = nil, nil; return end
    local cm, l = p.CharacterMovement, p:K2_GetActorLocation()
    local R = V.R
    if R then
        cm.Velocity, cm.GravityScale = { X = 0, Y = 0, Z = 0 }, 0
        if l.Z < R.z - 50 then p:K2_SetActorLocation({ X = R.x, Y = R.y, Z = R.z + 5 }, false, POUT(), true) end
        R.k = not V.gone(R.pkg) and V.floor(p, { X = R.x, Y = R.y, Z = R.z + 20 }, 400) and R.k + 1 or 0
        if R.k >= 4 then V.free(p, R); V.R = nil; log("out of the map: floor is back after %.1f s, let go", now - R.t)
        elseif now - R.t > 15 then
            V.free(p, R); V.R, V.safe = nil, nil
            log("out of the map: no floor at our last place - to a friend / our checkpoint")
            local to
            for id, pl in pairs(Net.players) do if id < 900 and pl.ps and pl.ps.map == Game.map and (pl.ps.flags & (16 | 512 | 8)) == 0 and (pl.ps.cp or -1) >= LOCAL_CP then to = id end end
            if to and _G.PoppyCoop_follow then _G.PoppyCoop_follow(to) elseif LOCAL_CP >= 0 then P.respawn_at_cp(LOCAL_CP) end
        end
        return
    end
    if Game.tp_busy and Game.tp_busy() or P.Board or P.TrainGo.last == true or valid(try(function() return p:GetAttachParentActor() end)) then V.safe = nil; return end
    local mode = tonumber(cm.MovementMode)
    -- (LIVE: an area hidden behind our back is shown again in the next frame, but the engine first finishes taking it away: 1-2 s without a floor, dead
    -- in a pit 3 m below. So the player is held in place at once, until the floor is back)
    local ride = V.watch and V.safe and V.slide(l)       -- (on the slide the movement mode is not always "falling")
    if ride == "ride" then V.watch, V.safe = nil, nil; return elseif ride and mode == 3 then V.watch = nil end
    if V.watch and V.safe and not V.floor(p, l, 250) then            -- (IsLevelVisible still says true then, LIVE)
        local w = V.watch.pkg
        V.watch = nil
        V.R = { x = l.X, y = l.Y, z = math.max(l.Z, V.safe.z), pkg = w, t = now, k = 0, g = (tonumber(cm.GravityScale) or 0) > 0 and cm.GravityScale or 1 }
        cm.Velocity, cm.GravityScale = { X = 0, Y = 0, Z = 0 }, 0
        log("the floor of %s goes away for a moment: held at %.0f %.0f %.0f", tostring(w), l.X, l.Y, l.Z)
        return
    end
    if mode == 1 then
        if not V.safe or now - V.safe.t > 0.3 and (not V.safe.sure and now - V.safe.t > 2 or math.abs(l.X - V.safe.x) + math.abs(l.Y - V.safe.y) + math.abs(l.Z - V.safe.z) > 50) then
            -- (whose floor it is: not read while areas come and go, see the floor tick - then the last known one)
            local calm = now - (P.LevelsChangedAt or -100) > 5 and not P.quiet()
            if valid(try(function() return p.BasedMovement.MovementBase end)) then V.safe = { x = l.X, y = l.Y, z = l.Z, t = now, sure = calm, pkg = calm and floor_pkg() or V.safe and V.safe.pkg } end
        end
        return
    end
    local S = V.safe
    if mode ~= 3 or not S or l.Z > S.z - 40 then return end
    if not V.gone(S.pkg) and l.Z > S.z - V.DEEP or V.floor(p, l) then return end
    ride = V.slide(l)
    if ride then if ride == "ride" then V.safe = nil end return end      -- (ride: until we stand again)
    V.n = V.n + 1
    local names = {}
    for n, s in pairs(Slots) do
        if s.pkg == S.pkg and P.sobj(s) then set_slot(n, true); s.want, s.vis_want, s.vis_forced, Ours[n] = true, true, nil, nil; names[#names + 1] = n end
    end
    V.R = { x = S.x, y = S.y, z = S.z, pkg = S.pkg, t = now, k = 0, g = (tonumber(cm.GravityScale) or 0) > 0 and cm.GravityScale or 1 }
    cm.Velocity = { X = 0, Y = 0, Z = 0 }
    cm.GravityScale = 0
    p:K2_SetActorLocation({ X = S.x, Y = S.y, Z = S.z + 5 }, false, POUT(), true)
    log("OUT OF THE MAP at %.0f %.0f %.0f: back to %.0f %.0f %.0f (last area event: %s; %s, %s)", l.X, l.Y, l.Z, S.x, S.y, S.z, tostring(P.Area.last), tostring(S.pkg), P.pkg_state("/" .. tostring(S.pkg) .. "." .. tostring(S.pkg) .. ":PersistentLevel"))
    if P.popup then pcall(P.popup, "You fell out of the map - back to where you stood", "warn") end
end)
table.insert(P.Handlers.unload, function() P.Void.safe, P.Void.R, P.Void.watch = nil, nil, nil end)

-- (finale 12-20, bug 23 "the long corridor with the blue hand scanner was loaded for nobody") The grinding room is shown only by one box the
-- player walks through (Mommy_Chase_Redone:ToggleStreamingLevelVisibility6_5), the stairs / station by boxes behind it. Who came by F6 /
-- checkpoint follow had the area "for the teleport" (Ours): walking through the box then changed nothing (it was shown already), and it was
-- released 10 s later when the friend died or was > 80 m away - his own game never asked for it again, and nobody else got it from him.
-- Now in Chapter 2's finale the next area(s) ahead of the room our player stands in are loaded here and belong to our own game.
P.Ahead = { at = 0, EVERY = 0.5, NEXT = { Mommy_Chase_Redone = { "GrindingRoom" }, GrindingRoom = { "IndustrialStairs" },
    IndustrialStairs = { "HUB", "TrainBlueprints" } }, name = {}, last = nil, last_at = -100 }
function P.Ahead.due(fl)                              -- (the chase room itself: only past its box / checkpoint 34, or a friend is there already)
    if fl ~= "Mommy_Chase_Redone" then return true end
    if LOCAL_CP >= 34 then return true end
    local p = pawn()
    local l = p and try(function() return p:K2_GetActorLocation() end)
    if l and l.X < -13950 then return true end
    for _, set in pairs(remote_levels) do for _, pkg in pairs(set) do if pkg == "GrindingRoom" then return LOCAL_CP >= 33 end end end
    return false
end
table.insert(P.Handlers.tick, function(dt, have)
    local A = P.Ahead
    if P.CHAPTER ~= 2 or not SYNC_LEVELS or not have or Game.dead or P.quiet() then return end
    local now = P.game_time()
    if now - A.at < A.EVERY or (P.SpawnAt and now - P.SpawnAt < 4) then return end   -- (nothing is read right after a load: crash 14:29 in a test window)
    A.at = now
    if LOCAL_CP >= 0 and LOCAL_CP < 30 then return end
    local fl = floor_pkg()
    if fl then A.last, A.last_at = fl, now elseif now - A.last_at < 4 then fl = A.last end    -- (jumping / falling: the room we were in)
    local nxt = fl and A.NEXT[fl]
    if not nxt or not A.due(fl) then return end
    for n, s in pairs(Slots) do
        if A.name[n] == nil then
            local o = P.sobj(s)
            local full = o and try(function() return o:GetWorldAssetPackageFName():ToString() end)
            if full then A.name[n] = full:match("([^/]+)$") or false end
        end
        for _, pkg in ipairs({ fl, table.unpack(nxt) }) do
            if A.name[n] == pkg and P.sobj(s) then
                if not s.last_load or not s.vis_want then
                    set_slot(n, true); s.want, s.vis_want, s.vis_forced, Ours[n] = true, true, nil, nil
                    log("finale: loading %s (%s): next area from %s", n, pkg, fl)
                elseif Ours[n] or s.vis_forced or not s.want then
                    s.want, s.vis_forced, Ours[n] = true, nil, nil
                    log("finale: %s (%s) is ours now (next area from %s)", n, pkg, fl)
                end
            end
        end
    end
end)
table.insert(P.Handlers.unload, function() P.Ahead.name, P.Ahead.last, P.Ahead.at = {}, nil, 0 end)

------------------------------------------------------------ diagnostics
local function diagnostics(full)
    local f = io.open(P.MOD_DIR .. "\\diag_" .. tostring(Config.mode) .. ".txt", "w")
    if not f then return end
    local function w(s) f:write(s, "\n") end
    w("PoppyCoop diagnostics " .. os.date())
    w("map=" .. tostring(Game.map) .. "  floor=" .. tostring(floor_pkg()))
    w("== slots ==")
    local ids = {}
    for n in pairs(Slots) do ids[#ids + 1] = n end
    table.sort(ids)
    for _, n in ipairs(ids) do
        local sl = Slots[n]
        w(("  %-40s pkg=%-16s want=%-5s load=%-5s vis=%-5s ours=%s"):format(n, tostring(sl.pkg), tostring(sl.want), tostring(sl.last_load), tostring(sl.vis), tostring(Ours[n])))
    end
    w("== hooks ==")
    w(("hooked=%d failed=%d ctx_ok=%d ctx_fail=%d ledger=%d"):format(hook_count, hook_fail, ctx_ok, ctx_fail, #Ledger))
    w("== hooked inventory / pickup functions ==")
    local names = {}
    for k in pairs(HookedFns) do names[#names + 1] = k end
    table.sort(names)
    for _, k in ipairs(names) do w("  " .. k) end
    if full then
        w("== player inventory arrays ==")
        local p = pawn()
        for _, prop in ipairs({ "Inventory Items", "Stored Inventory" }) do
            local items = {}
            if p then
                pcall(function()
                    p[prop]:ForEach(function(i, elem)
                        local v = elem:get()
                        local s = tostring(v)
                        if type(v) == "userdata" then
                            s = try(function() return fullpath(v) end) or s
                        end
                        items[#items + 1] = s
                    end)
                end)
            end
            w("  " .. prop .. " = [" .. table.concat(items, ", ") .. "]")
        end
        w("== ledger ==")
        for i, e in ipairs(Ledger) do
            w(("  %3d %s %s %s(%s)%s"):format(i, e.kind, e.path, e.fn or "", e.args or "", e.remote and " [remote]" or ""))
        end
    end
    f:close()
    log("wrote diagnostics")
end

------------------------------------------------------------------ checkpoints (follow)
P.cp_info = function() return CP_MAX, LOCAL_CP end
P.cp_set_local = function(n) LOCAL_CP = n end      -- dev tests
-- after a load the game spawns at its saved checkpoint, which is the furthest anyone reached (CP_MAX)
table.insert(P.Handlers.unload, function() if CP_MAX > LOCAL_CP then LOCAL_CP, P.LocalCpAt = CP_MAX, P.game_time() end end)
-- (core 12-22, C0 "progress bug", 17:43-17:44: noku died in the furnace part, LuJo + sleep went on to checkpoint 34. noku's game came
-- back at 33 and ran that part again: his Mommy runs were started in the games of the two who had passed it (momgo, 1 checkpoint
-- apart = allowed) - both died. A friend whose game came back from a death / reload AFTER we reached our checkpoint, and who is behind
-- it, replays a part we are through: his section starts (Mommy, chase, scene) must not start ours. Running together without a death
-- (one checkpoint apart, nobody reloaded) is not affected. pl.respawn_t = when his dead / unplaced flags went off (state, 16 | 512)
-- (core 12-22, C0) the first load of a session spawns ~1 s after the map is there, before any hook can be set: no "spawned at", LOCAL_CP
-- stayed unknown (no C= for the friends) until the next checkpoint. The game mode holds the loaded checkpoint (LIVE: Checkpoint=31,
-- GameHasLoaded=true) - read once it has loaded, and taken only while we stand at that checkpoint's spawn point (within 15 m), so a
-- value the game has not set yet is never sent as ours. Only in the first 90 s after a world change.
P.cp_from_game = function()
    if os.clock() - (P.CpGameAt or -10) < 1 or (P.UnloadAt and P.game_time() - P.UnloadAt > 90) then return end
    P.CpGameAt = os.clock()
    local gm = try(FindFirstOf, "Chapter2_Gamemode_C")
    if not valid(gm) or try(function() return gm.GameHasLoaded end) ~= true then return end
    local n = tonumber(try(function() return gm.Checkpoint end))
    if not n or n < 0 or n ~= math.floor(n) or LOCAL_CP >= 0 then return end
    local p = pawn()
    local me = p and try(function() return p:K2_GetActorLocation() end)
    if not me then return end
    local at = false
    for _, a in ipairs(try(FindAllOf, "PlayerCheckpoint0_C") or {}) do
        local nm = valid(a) and try(function() return a:GetFName():ToString() end) or ""
        local lo, hi = nm:match("^PlayerCheckpoint(%d+)%-(%d+)$")
        lo = tonumber(lo or nm:match("^PlayerCheckpoint(%d+)"))
        if lo and n >= lo and n <= (tonumber(hi) or lo) then
            local l = try(function() return a:K2_GetActorLocation() end)
            if l and (l.X - me.X) ^ 2 + (l.Y - me.Y) ^ 2 + (l.Z - me.Z) ^ 2 < 1500 * 1500 then at = true; break end
        end
    end
    if not at then return end
    LOCAL_CP, P.LocalCpAt, P.UnloadsSince = n, P.game_time(), 0
    if n > CP_MAX then CP_MAX = n end
    log("checkpoint %d read from the game (its spawn came before the hook)", n)
end
P.replayed_behind = function(from, cp)
    local pl = P.CHAPTER == 2 and Net.players[from]
    if not pl then return false end
    cp = tonumber(cp) or (pl.ps and pl.ps.cp)
    return cp ~= nil and cp >= 0 and LOCAL_CP >= 0 and cp < LOCAL_CP and (pl.respawn_t or -1) > (P.LocalCpAt or P.SpawnAt or math.huge)
end
table.insert(P.Handlers.tick, function()
    if P.CHAPTER ~= 2 then return end
    for _, pl in pairs(Net.players) do
        local fl = pl.ps and pl.ps.flags
        if fl then
            local down = (fl & (16 | 512)) ~= 0
            if pl.prog_down and not down then pl.respawn_t = P.game_time() end
            pl.prog_down = down
        end
    end
end)
table.insert(P.Handlers.state, function() return LOCAL_CP >= 0 and (" C=%d"):format(LOCAL_CP) or "" end)
-- save checkpoint n (the furthest) and restart the level: the game respawns there with that part of the
-- world in its proper state (chase over, doors open...). Chapter 2 only.
-- (core 12-18: save_only = F6 while dead - only the save, the game's own death reload then starts there: one load instead of
-- the death reload + a second full restart, "20 s+ in the loading screen")
P.respawn_at_cp = function(n, save_only)
    local gm = try(FindFirstOf, "Chapter2_Gamemode_C")
    local p = pawn()
    -- (fix 12-18: no pawn on a stuck reload: the player controller is the world context)
    local pc0 = not p and try(FindFirstOf, "PlayerController")
    if not valid(gm) or not (p or valid(pc0)) then return false end
    n = math.max(n or -1, CP_MAX)
    replaying = replaying + 1
    local ok = pcall(function() gm["Save New Checkpoint"](gm, n) end)
    replaying = replaying - 1
    if not ok then return false end
    if n > CP_MAX then CP_MAX = n end
    if save_only then log("follow: checkpoint %d saved - the respawn starts there", n); return true end
    local ks = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local pc = p and try(function() return p:GetController() end) or pc0
    p = p or pc0
    log("follow: respawning at checkpoint %d", n)
    P.Run.follow(n)
    if Game.late_load then        -- (1.9.6: never a level load from inside a tick - see main.lua Game.late_load)
        return Game.late_load(function() ks:ExecuteConsoleCommand(p:GetWorld(), "RestartLevel", pc) end, "follow restart")
    end
    return pcall(function() ks:ExecuteConsoleCommand(p:GetWorld(), "RestartLevel", pc) end)
end

------------------------------------------------------------------ driver
level_count = function()
    local p = pawn()
    local n = p and try(function() return #p:GetWorld().Levels end)
    return n or -1
end
P.level_count = level_count
local t_levels, t_scan, t_hands, t_follow, t_pending = 0, 0, 0, 0, 0
local last_level_objs = -1

-- level about to reload: drop every cached engine object (slot objects); paths/ledger are kept
table.insert(P.Handlers.unload, function()
    for k in pairs(Slots) do Slots[k] = nil end
    for k in pairs(Ours) do Ours[k] = nil end
    HookQ = {}
    SlotList = nil
    for k in pairs(Watch) do Watch[k] = nil end
    for k in pairs(ChildCache) do ChildCache[k] = nil end   -- crash fix: CH2 door child actors die with the level
    last_level_objs = -1
    my_levels_str = nil
end)
local diag_done = false

-- 1.7.7: after a restart the classes come through the census (queued hooks), not one synchronous scan of every
-- actor + all their hooks in one frame (114 ms seen in a 1.6.9 log)
table.insert(P.Handlers.restart, function()
    if P.census_step then pcall(scan_pawn_classes); if P.Census then P.Census.want = true end
    else scan_classes() end
end)

------------------------------------------------------------------ Chapter 1 keys (team inventory)
-- Keys (GiftshopKey, SimonRoomKey, Security...) go into the player's "Inventory Items" string array straight
-- from the pickup blueprint, without a function the hooks could see. So the array is watched: a key that
-- shows up here is given to everyone, a key used up here is taken from everyone. After a load / respawn the
-- game restores the array from its save - that is never treated as a change; missing team keys are put back.
local Inv1 = { last = nil, team = {}, t = 0, addr = nil }
local function inv1_set(list) local t = {} for _, v in ipairs(list) do t[v] = true end return t end
local function inv1_has(p, name)
    for _, v in ipairs(name_array(p, "Inventory Items")) do if v == name then return true end end
    return false
end
local function inv1_add(p, name)
    if inv1_has(p, name) then return true end
    local arr = try(function() return p["Inventory Items"] end)
    local n = arr and try(function() return arr:GetArrayNum() end)
    if type(n) ~= "number" then return false end
    return pcall(function() arr[n + 1] = name end)
end
local function inv1_remove(p, name)
    if not inv1_has(p, name) then return end
    -- (1.9.6: a PlayerBP call - at the late point, never inside the tick; see P.late_apply)
    P.late(function()
        local p2 = pawn()
        if not (p2 and inv1_has(p2, name)) then return end
        replaying = replaying + 1
        pcall(function() p2["Remove Item From Inventory"](p2, name) end)
        replaying = replaying - 1
    end, "key used up")
end
local function inv1_valid_name(s) return type(s) == "string" and #s > 0 and #s <= 64 and s:match("^[%w_ %-]+$") ~= nil end
Coop.on("inv1", function(from, rest)
    if P.CHAPTER ~= 1 or not SYNC_INV then return end
    if P.Fresh.batch[from] and P.fresh() then return end    -- a friend's old keys after New Game (see P.Fresh)
    local op, name = tostring(rest or ""):match("^([%+%-])(.+)$")
    if not op or not inv1_valid_name(name) then return end
    Inv1.team[name] = op == "+" or nil
    local p = pawn()
    if not valid(p) then return end
    if op == "+" then
        if inv1_add(p, name) then log("key from %s: %s", tostring(from), name) end
    else
        inv1_remove(p, name)
    end
    if Inv1.last then Inv1.last[name] = op == "+" or nil end
end)
table.insert(P.Handlers.join, function(id)
    if P.CHAPTER ~= 1 or not SYNC_INV then return end
    for name, t in pairs(Inv1.team) do if Coop.news(tonumber(t)) then Coop.send_to(id, "inv1", "+" .. name) end end      -- (modreview 12-23: back after a break = our old keys may be used up by now)
end)
local function inv1_reset() Inv1.last, Inv1.addr = nil, nil end
table.insert(P.Handlers.unload, inv1_reset)
table.insert(P.Handlers.restart, inv1_reset)
local function inv1_tick()
    if P.CHAPTER ~= 1 or not SYNC_INV then return end
    local p = pawn()
    if not valid(p) then return end
    local a = try(function() return p:GetAddress() end)
    local cur = inv1_set(name_array(p, "Inventory Items"))
    if not Inv1.last or Inv1.addr ~= a then
        -- fresh load / new pawn: this is the saved state, not a change. Give back what the team holds.
        Inv1.addr = a
        for name in pairs(Inv1.team) do if not cur[name] and inv1_add(p, name) then cur[name] = true end end
        Inv1.last = cur
        return
    end
    if not (Coop.active() or Coop.away()) then Inv1.last = cur; return end
    for name in pairs(cur) do
        if not Inv1.last[name] and inv1_valid_name(name) then
            Inv1.team[name] = P.game_time()
            Coop.send_event("inv1", "+" .. name)
            log("shared key: %s", name)
        end
    end
    for name in pairs(Inv1.last) do
        if not cur[name] and inv1_valid_name(name) then
            Inv1.team[name] = nil
            Coop.send_event("inv1", "-" .. name)
            log("key used up: %s", name)
        end
    end
    Inv1.last = cur
end
P.Inv1 = Inv1     -- diagnostics

table.insert(P.Handlers.tick, function(dt, have)
    local crumb = P.crumb or function() end
    -- the frame tick never runs inside a friend's replayed event: a counter left above 0 here made this game
    -- treat everything its own player did as a replay and share nothing any more (doors, code pad...)
    if replaying ~= 0 then
        -- (names the replayed call that aborted, each time: the one-time line of 12-17 17:04 did not say which it was)
        P.ReplayStuck = (P.ReplayStuck or 0) + 1
        if P.ReplayStuck <= 20 then log("replay counter was stuck at %d - reset (sharing works again), aborted call: %s", replaying, tostring(BadCall.pending)) end
        replaying = 0
    end
    if #FrameQ > 0 then crumb("world: flush"); pcall(flush_shares) end
    if P.CHAPTER == 2 and have and not HQ.core_done then crumb("world: checkpoint hooks"); pcall(HQ.core_hooks) end
    if P.CHAPTER == 2 and have and LOCAL_CP < 0 then pcall(P.cp_from_game) end
    if (#HookQ > 0 or #HQ.reg > 0 or (HQ.retry and #HQ.retry > 0)) and have then crumb("world: hooks"); pcall(hook_queue_tick) end
    if AutoFollow and (have or Game.dead) then pcall(auto_follow_tick) end
    if not have or not pawn() then return end
    if P.CHAPTER == 2 then crumb("world: spread"); pcall(P.Spread.tick) end
    local now = P.game_time()
    pcall(cp1_tick)          -- every frame: a friend's checkpoint is saved here at once (only flag checks otherwise)
    if now - Inv1.t > 0.5 then Inv1.t = now; pcall(inv1_tick) end
    if now - t_follow > 1 then t_follow = now; pcall(check_auto_follow) end
    if now - t_pending > 5 and next(Pending) then t_pending = now; pcall(retry_pending) end   -- e.g. gated controllers once we are near
    if now - t_scan > 1 then
        t_scan = now
        crumb("world: count levels")
        -- the world's own level list (a property read, ~0 ms; FindAllOf("Level") cost 12 ms every time)
        local lv = level_count()
        local ch1 = P.CHAPTER == 1
        -- (ch1 12-24: this threw away what the census had queued a second before - it came again after 60 s: nothing of the first minute was shared.
        -- The queue holds paths only, looked up fresh: Chapter 1 keeps it)
        if lv ~= last_level_objs then if not ch1 then HookQ = {} end; SlotList = nil end   -- (queued classes may be freed now)
        if lv ~= last_level_objs and not P.quiet() then      -- (the rescan after the quiet time: see P.Quiet)
            SlotList = nil
            if not ch1 then HookQ = {} end
            local c0 = os.clock()
            last_level_objs = lv
            -- new classes are hooked when coop_extra's census of the new level set is done (CensusDone)
            if P.census_step then scan_pawn_classes() else crumb("world: scan_classes"); scan_classes() end
            crumb("world: retry_pending"); retry_pending()
            crumb("world: report_levels"); report_levels(true)
            if os.clock() - c0 > 0.005 then log("slow: class scan %.1f ms", (os.clock() - c0) * 1000) end
        end
    end
    if now - t_levels > 2 then
        t_levels = now
        local c0 = os.clock()
        crumb("world: sync_levels"); sync_levels(); crumb("world: cp_fix"); pcall(cp_fix_tick)
        local S = P.Perf and P.Perf.sec
        if S then S.w_levels = (S.w_levels or 0) + os.clock() - c0 end
        if os.clock() - c0 > 0.005 then log("slow: level sync %.1f ms (slots %.1f ms, list age %.0f s)", (os.clock() - c0) * 1000, (SyncProf.scan or 0) * 1000, now - SlotListAt) end
    end
    if now - t_hands > 0.5 then t_hands = now; crumb("world: check_hands"); check_hands(); crumb("world: check_rhand"); pcall(check_rhand); crumb("world: check_watch"); check_watch() end
    if not diag_done and now > 20 then diag_done = true; crumb("world: diagnostics"); diagnostics(false) end
    crumb("world: done")
end)

RegisterConsoleCommandHandler("coop_diag", function(_, _, out)
    diagnostics(true)
    pcall(function() out:Log("diagnostics written") end)
    return true
end)
RegisterConsoleCommandHandler("coop_ledger", function(_, _, out)
    local n = 0 for _ in pairs(Pending) do n = n + 1 end
    local s = ("ledger=%d pending=%d hooks=%d ctx_ok=%d ctx_fail=%d"):format(#Ledger, n, hook_count, ctx_ok, ctx_fail)
    log("%s", s); pcall(function() out:Log(s) end)
    return true
end)

if valid(FindFirstOf("PlayerBP_C")) then pcall(scan_classes) end
log("world sync v0.4 loaded (activations=%s pickups=%s inventory=%s levels=%s hands=%s)",
    tostring(SYNC_ACT), tostring(SYNC_DESTROY), tostring(SYNC_INV), tostring(SYNC_LEVELS), tostring(SYNC_HANDS))

table.insert(P.Handlers.unload, function() P.RaiseDoor.remote = {}; P.Pad.done = {} end)

-- "New Game" from the main menu: the world starts over at checkpoint 0, but the ledger still remembered every
-- door / scanner / item from before and re-applied it when the levels loaded (doors stood open in the new game).
-- After a world change, re-applying is held until the spawn checkpoint is known (Load Checkpoint, a few
-- seconds): checkpoint 0 = a new game -> everything remembered is dropped; any other = Load Game / respawn ->
-- the held levels are re-applied as before. No spawn seen within REPLAY_HOLD s: re-applied anyway.
P.REPLAY_HOLD = 10
P.HeldReplays = {}
P.release_replays = function()
    P.ReplayHold = nil
    local held = P.HeldReplays
    P.HeldReplays = {}
    for pkg in pairs(held) do replay_level(pkg) end
    retry_pending()
end
-- (first 12-23, bug 6 + 12, LIVE with 3 windows) "New Game" of the whole team: the spawn at checkpoint 0 clears every module's memory - also
-- of what the friends did in the NEW game while this player was still in the menu, in the intro video or in the old game (the others opened
-- the red door: shut for the last one, for good - nobody sends it again without a join). Every New Game has a run id now. Who presses New
-- Game while a friend already plays another, newer run, joins that run: that friend sends his whole state again, as to a late joiner.
-- F6 to a friend of another run does the same. wire: "ngrun <id>" (which run I play), "ngwant 1" (send me your state).
P.Run = { id = nil, peers = {}, ask = {} }
function P.Run.on() return P.CHAPTER == 2 end
function P.Run.tell(id) if P.Run.id and P.Run.on() then if id then Coop.send_to(id, "ngrun", P.Run.id) else Coop.send_event("ngrun", P.Run.id) end end end
function P.Run.num(r) return tonumber(tostring(r or ""):match("^(%d+)%-")) or 0 end          -- (the higher number is the later game)
function P.Run.newest()                          -- the latest run a friend here plays
    local best
    for id, r in pairs(P.Run.peers) do if Net.players[id] and (not best or P.Run.num(r) > P.Run.num(best) or (P.Run.num(r) == P.Run.num(best) and r < best)) then best = r end end
    return best
end
function P.Run.make()
    local R = P.Run
    R.id = ("%d-%s-%d"):format(math.max(R.num(R.id), R.num(R.newest())) + 1, tostring(P.Config.name):gsub("[^%w]", ""):sub(1, 12), os.time() % 1000000)
    R.made = P.game_time()
    log("new run %s", R.id)
    R.tell()
end
function P.Run.join(run, why)
    local R, k = P.Run, 0
    R.id = run
    local ids = {}
    for id, r in pairs(R.peers) do if r == run and Net.players[id] then ids[#ids + 1] = id end end
    table.sort(ids)
    for _, id in ipairs(ids) do R.ask[id] = P.game_time() + 1 + 3 * k; k = k + 1 end      -- (one after the other: each sends everything)
    log("%s: we play the run %s of %d friend(s) now - asking for what they did", why, run, k)
    R.tell()
end
function P.Run.new_game()
    local R = P.Run
    if not R.on() then return end
    local best = R.newest()
    if best and R.num(best) > R.num(R.id) then R.join(best, "new game") else R.make() end
end
function P.Run.fresh(cp)                         -- first spawn of this session: the friends' run (their state came with the join), else one of our own
    local R = P.Run
    if R.id or not R.on() then return end
    local r = R.newest()
    if r then R.id = r; R.tell() else R.fresh_at = P.game_time() end
end
function P.Run.follow(cp)                        -- F6 / follow to a friend further on who plays another run: his state is ours from now on
    local R, other = P.Run, nil
    if not R.on() then return end
    -- (LIVE 12-24: beside window 1 but in the run of window 3, who sat in the main menu) the run of the friend F6 goes to; else only of friends who answer
    local now = P.game_time()
    local r1 = Game.tp_pick and now - (Game.tp_last_at or -100) < 2 and R.peers[Game.tp_pick]
    if r1 then if r1 ~= R.id then R.join(r1, "follow") end return end
    for id, r in pairs(R.peers) do
        local pl = Net.players[id]
        if pl and now - (pl.state_time or -100) < 20 and (tonumber(tostring(pl.state or ""):match(" C=(%-?%d+)")) or -1) >= cp then
            if r == R.id then return end
            other = other or r
        end
    end
    if other then R.join(other, "follow") end
end
Coop.on("ngrun", function(from, r)
    r = tostring(r or ""):match("^[%w%-]+$")
    if not r or #r > 40 or not P.Run.on() then return end
    P.Run.peers[from] = r
    if not P.Run.id and P.Run.fresh_at then P.Run.fresh_at = nil; P.Run.id = r; P.Run.tell()
    elseif P.Run.id and r < P.Run.id and P.Run.num(r) == P.Run.num(P.Run.id) and P.Run.made and P.game_time() - P.Run.made < 60 then
        P.Run.join(r, "started at the same time")     -- (both pressed New Game at once: one of the two runs)
    end
end)
Coop.on("ngwant", function(from)
    if not P.Run.on() or not Net.players[from] then return end
    log("%s plays our game from the beginning now: sending him everything", tostring(Net.players[from].name))
    P.Resync = true                              -- (ledger also when we are not the host; no "joined" message)
    for _, h in ipairs(P.Handlers.join) do pcall(h, from, Net.players[from].name) end
    P.Resync = nil
end)
table.insert(P.Handlers.join, function(id) if not P.Resync then P.Run.tell(id) end end)
table.insert(P.Handlers.leave, function(id) P.Run.peers[id], P.Run.ask[id] = nil, nil end)
table.insert(P.Handlers.tick, function(dt, have)
    local R = P.Run
    if not have or not R.on() then return end
    local t = P.game_time()
    if R.fresh_at and t - R.fresh_at > 6 then    -- (nobody told a run: ours is a new one)
        R.fresh_at = nil
        if not R.id then R.make() end
    end
    for id, at in pairs(R.ask) do
        if t >= at and not P.quiet() then R.ask[id] = nil; Coop.send_to(id, "ngwant", "1") end
    end
end)
P.new_game_check = function(cp, was)
    -- (core 12-22, C0) Chapter 2: a New Game goes through the main menu = 2 world changes since the last spawn (12-17 16:34/16:35,
    -- 12-21 16:53/16:54). sleep 17:48:53 died at checkpoint 34, his game's ONE reload spawned at 0: taken for a New Game, it forgot all
    -- 123 remembered events + every module's team state. Not any more; the game is sent back to where it was (P.Back0, tick below).
    -- (the first spawn of a session = one world change too: nothing of an older world to forget - the friends' catch-up stays)
    if cp == 0 and was and P.CHAPTER == 2 and (P.UnloadsSince or 0) < 2 then
        if was >= 2 and P.game_time() - (P.Back0Done or -1000) > 90 then P.Back0 = { cp = was, t = P.game_time() } end
        log("spawned at checkpoint 0 after a reload of the level (ours was %d): no New Game, nothing forgotten", was)
        if P.ReplayHold then P.release_replays() end
        P.Run.fresh(cp)
        return
    end
    P.Run.fresh(cp)
    if cp == 0 then
        -- 1.7.7: what arrived after the world change is THIS session's catch-up from the friends (it comes in
        -- before the spawn at checkpoint 0): keep it. Wiping it lost the friend's doors, items and green hand
        -- for the whole session (CH2 has no hooked New Game button, so every start at 0 came here).
        local cut = P.UnloadAt or -1
        local keep, n = {}, 0
        for _, e in ipairs(Ledger) do if (e.at or -1) >= cut then keep[#keep + 1] = e else n = n + 1 end end
        for i = #Ledger, 1, -1 do Ledger[i] = nil end
        for k in pairs(LedgerKeys) do LedgerKeys[k] = nil end
        for _, e in ipairs(keep) do Ledger[#Ledger + 1] = e; LedgerKeys[ekey(e.kind, e.path, e.fn, e.args)] = e end
        for k, e in pairs(Pending) do if (e.at or -1) < cut then Pending[k] = nil end end
        CP_MAX, CP_FIX, LOCAL_CP_SEEN = 0, nil, false
        P.RaiseDoor.state, P.RaiseDoor.remote = {}, {}
        Inv1.team, Inv1.last, Inv1.addr = {}, nil, nil       -- (the code door's "Security" key came back)
        if (RH.room_at or -1) < cut then RH.room, RH.applied = 0, true end   -- (and Chapter 2's right hand type)
        P.ReplayHold, P.HeldReplays = nil, {}
        P.Pad.done = {}
        for _, f in ipairs(P.NewGameReset) do pcall(f) end    -- other modules' remembered state (coop_extra)
        P.NewGameAt = P.game_time()
        log("new game: forgot %d remembered world events (doors, items...)", n)
        P.Run.new_game()
        return
    end
    if P.ReplayHold then P.release_replays() end
end
-- (2.0, coop_bridge: another room without a restart) what we remember is the old room's / our own world: not for the new room's players
P.RoomReset = P.RoomReset or {}
table.insert(P.RoomReset, function()
    for i = #Ledger, 1, -1 do Ledger[i] = nil end
    for k in pairs(LedgerKeys) do LedgerKeys[k] = nil end
    for k in pairs(Pending) do Pending[k] = nil end
    CP_MAX, CP_FIX = LOCAL_CP, nil
    P.RaiseDoor.state, P.RaiseDoor.remote = {}, {}
    Inv1.team = {}
    RH.room, RH.applied = 0, true
    P.ReplayHold, P.HeldReplays = nil, {}
end)
-- (the spawn at checkpoint 0 can come BEFORE this world change: then there is nothing left to hold)
table.insert(P.Handlers.unload, function()
    P.UnloadAt = P.game_time()                                -- 1.7.7: see new_game_check
    P.UnloadsSince = (P.UnloadsSince or 0) + 1                -- (core 12-22: see new_game_check)
    if P.NewGameAt and P.game_time() - P.NewGameAt < 20 then return end
    P.ReplayHold = P.game_time() + P.REPLAY_HOLD; P.HeldReplays = {}
end)
table.insert(P.Handlers.tick, function(dt, have)
    if P.ReplayHold and P.game_time() >= P.ReplayHold then P.release_replays() end
    -- (core 12-22) the death reload put us back to checkpoint 0: 6 s later, still there and no other load since (respawn_at_friend /
    -- F6 may take us to a friend first), our own checkpoint is loaded again - once; at 0 again after that = told, left alone
    local B = P.Back0
    if B and have and not P.quiet() and not Game.dead and P.game_time() - B.t > 6 then
        P.Back0 = nil
        if LOCAL_CP == 0 and (P.UnloadsSince or 0) == 0 and P.respawn_at_cp then
            log("checkpoint 0 after a reload at %d: loading checkpoint %d again", B.cp, B.cp)
            if P.popup then pcall(P.popup, ("Your game went back to the start - loading checkpoint %d again"):format(B.cp), "warn") end
            if pcall(P.respawn_at_cp, B.cp) then P.Back0Done = P.game_time() end
        end
    end
    -- 1.7.7: remember where we stand (once a second) - levels stood in during the last minute are never released
    local gt = P.game_time()
    -- (never around a level change: the floor we stand on may be in a level being unloaded - reading it then
    -- touched freed memory)
    if P.CHAPTER == 2 and gt - (P.FloorAt or -10) >= 2 and not P.quiet() and not Game.loading and not Game.dead
        and gt - (P.UnloadAt or -100) > 5 and gt - (P.LevelsChangedAt or -100) > 5 and not P.VolNeedScan
        and gt - (P.SpawnAt or -100) > 5 and Game.pawn ~= nil then P.FloorAt = P.game_time(); if P.crumb then P.crumb("floor tick") end; pcall(floor_pkg) end
end)

-- the friend's catch-up batch (see P.Fresh)
Coop.on("lbeg", function(from) P.Fresh.batch[from] = { t = P.game_time() } end)
Coop.on("lend", function(from) P.Fresh.batch[from] = nil end)
P.start_new_game = function()
    P.Fresh.untilT = os.clock() + P.Fresh.SECS
    P.UnloadAt = math.huge                      -- 1.7.7: New Game pressed: forget everything (see new_game_check)
    P.new_game_check(0)
    P.UnloadAt = P.game_time()
    log("New Game pressed: starting from the beginning (friends' old progress ignored for %d s)", P.Fresh.SECS)
end
-- Chapter 1 main menu: hook its New Game button. The menu widget only exists in the menu, so look for it once
-- a second there (on the game thread; nothing cached is touched) until the hook is in. The hook stays for the
-- whole session (UE4SS keeps it by function path). It takes no parameters, so registering it from here is fine.
if P.CHAPTER == 1 and LoopAsync and ExecuteInGameThread then
    LoopAsync(1000, function()
        if P.Fresh.hooked then return true end
        if Game.pawn ~= nil or Game.loading then return false end
        ExecuteInGameThread(function()
            if P.Fresh.hooked then return end
            local u = try(FindFirstOf, "UI_MainMenu2_C")
            if not u or not try(function() return u:IsValid() end) then return end
            local cls = fullpath(try(function() return u:GetClass() end))
            if not cls then return end
            P.Fresh.hooked = true
            local ok, err = pcall(RegisterHook, cls .. P.Fresh.FN, function() pcall(P.start_new_game) end)
            log("New Game button %s", ok and "hooked" or ("not hooked: " .. tostring(err)))
            pcall(RegisterHook, cls .. P.Fresh.FN_LOAD, function() P.LoadPressedAt = os.clock() end)
        end)
        return false
    end)
end
-- quiet while a level loads (see P.Quiet): from the world change until a moment after the player is back
table.insert(P.Handlers.unload, function() P.Quiet.load = true end)
table.insert(P.Handlers.restart, function()
    P.Quiet.load = false
    P.Quiet.untilT = os.clock() + P.Quiet.AFTER_LOAD     -- (also ends a death's quiet time)
end)

-- streaming volumes' level lists (read here, outside their "Load Levels" call: see on_local_call)
P.cache_volumes = function()
    P.VolNeedScan = false
    local t = {}
    for _, a in ipairs(try(FindAllOf, "BP_LevelStreamingVolume_C") or {}) do
        pcall(function()
            if a:IsValid() then
                t[tostring(a:GetAddress())] = { load = name_array(a, "LevelsToLoad"), unload = name_array(a, "LevelsToUnload") }
            end
        end)
    end
    P.VolLists = t
end
table.insert(P.Handlers.restart, function() P.VolNeedScan = true end)
table.insert(P.Handlers.tick, function(dt, have)
    if have and P.VolNeedScan and not P.quiet() then pcall(P.cache_volumes) end
end)
table.insert(P.LevelsChanged, function() P.VolNeedScan = true end)
table.insert(P.LevelsChanged, function() if P.assets_changed then pcall(P.assets_changed) end end)

------------------------------------------------------------------ Chapter 1 Storage breakers
-- The red hand room (05_Storage): a RandomSpawner puts 3 breakers ("batteries") on 3 of 16 spawn points - a
-- different 3 in every game, and the spawned actors have different names everywhere. Synced by the spawn
-- points (level-placed, same names in every game): the first layout anyone reports is the team's (lower
-- player id wins a tie), every game moves its breakers onto those points, and a breaker picked up anywhere
-- disappears at that point for everyone (also later, after a reload: "taken").
P.Brk = { lay = nil, lay_from = nil, taken = {}, at = -100, pts = nil, pts_gen = -1, EVERY = 1.5, NEAR = 120, where = {} }
P.Brk.brk_points = function()
    if P.Brk.pts and P.Brk.pts_gen == (P.LevelGen or 0) then return P.Brk.pts end
    local pts = {}
    for _, a in ipairs(try(FindAllOf, "R_SpawnPoints_C") or {}) do
        pcall(function()
            if a:IsValid() then
                local l = a:K2_GetActorLocation()
                pts[#pts + 1] = { name = a:GetFName():ToString(), x = l.X, y = l.Y, z = l.Z }
            end
        end)
    end
    P.Brk.pts, P.Brk.pts_gen = pts, P.LevelGen or 0
    return pts
end
P.Brk.brk_nearest = function(l)
    local best, bd
    for _, p in ipairs(P.Brk.brk_points()) do
        local d = (p.x - l.X) ^ 2 + (p.y - l.Y) ^ 2 + (p.z - l.Z) ^ 2
        if not bd or d < bd then best, bd = p, d end
    end
    return best, bd and math.sqrt(bd)
end
-- our breakers this frame: { { a = actor, pt = spawn point or nil } } (looked up fresh, never kept)
P.Brk.brk_mine = function()
    local out = {}
    for _, a in ipairs(try(FindAllOf, "Breakers_C") or {}) do
        pcall(function()
            -- (spawned breakers live in the persistent level; the fixed ones elsewhere in Storage are never
            -- near a spawn point, so only breakers ON a spawn point count)
            if a:IsValid() then
                local l = a:K2_GetActorLocation()
                local pt, d = P.Brk.brk_nearest(l)
                if pt and d and d < P.Brk.NEAR then
                    -- its colour (Yellow / Green / Red): the spawner also picks which colour lies where
                    local col = "?"
                    pcall(function() col = a["PickedupItem"]:ToString() end)
                    out[#out + 1] = { a = a, pt = pt, col = col }
                    P.Brk.where[tostring(a:GetAddress())] = pt.name    -- (picked up: it's in the hand then, see picked)
                end
            end
        end)
    end
    return out
end
P.Brk.storage_loaded = function()
    for _, sl in pairs(Slots) do if sl.pkg == "05_Storage" and sl.was_loaded then return true end end
    return false
end
P.Brk.brk_send_layout = function(to)
    if not P.Brk.lay then return end
    local list = table.concat(P.Brk.lay, ",")
    if to then Coop.send_to(to, "brklay", list) else Coop.send_event("brklay", list) end
    for n in pairs(P.Brk.taken) do if to then Coop.send_to(to, "brktake", n) else Coop.send_event("brktake", n) end end
end
P.Brk.brk_apply = function()
    local mine = P.Brk.brk_mine()
    if #mine == 0 then return end
    if not P.Brk.lay then
        -- we are the first: our spawner's choice is the team's
        local lay = {}
        for _, b in ipairs(mine) do if b.pt then lay[#lay + 1] = b.pt.name .. "=" .. b.col end end
        if #lay == 0 then return end
        table.sort(lay)
        P.Brk.lay, P.Brk.lay_from = lay, Net.myid
        log("storage breakers: our layout is the team's (%s)", table.concat(lay, ","))
        if Coop.active() then P.Brk.brk_send_layout() end
        return
    end
    local pts = {}
    for _, p in ipairs(P.Brk.brk_points()) do pts[p.name] = p end
    -- every team spot gets our breaker of the same colour
    local done = {}
    for _, e in ipairs(P.Brk.lay) do
        local n, col = e:match("^([%w_]+)=([%w_%?]+)$")
        local p = n and pts[n]
        if p then
            local pick
            for _, b in ipairs(mine) do
                if not done[b] and b.col == col then
                    if b.pt and b.pt.name == n then pick = b; break end      -- already there
                    pick = pick or b
                end
            end
            if pick then
                done[pick] = true
                if not (pick.pt and pick.pt.name == n) then
                    pcall(function() pick.a:K2_SetActorLocation({ X = p.x, Y = p.y, Z = p.z }, false, POUT(), true) end)
                    pick.pt = p
                    P.Brk.where[tostring(try(function() return pick.a:GetAddress() end))] = n
                    log("storage breaker (%s) moved to the team's spot %s", col, n)
                end
            end
        end
    end
    for _, b in ipairs(mine) do
        if b.pt and P.Brk.taken[b.pt.name] then
            local a = b.a
            replaying = replaying + 1
            pcall(function() a:K2_DestroyActor() end)
            replaying = replaying - 1
            log("storage breaker at %s was picked up by a friend: removed", b.pt.name)
        end
    end
end
P.Brk.picked = function(obj)
    -- (the hook runs after the pickup: the breaker already hangs in the hand - use where it lay)
    local name = P.Brk.where[tostring(try(function() return obj:GetAddress() end))]
    if not name then
        local l = try(function() return obj:K2_GetActorLocation() end)
        local pt, d = l and P.Brk.brk_nearest(l)
        if pt and d and d <= P.Brk.NEAR then name = pt.name end
    end
    if not name then return end
    P.Brk.taken[name] = true
    P.Brk.own[name] = true
    Coop.send_event("brktake", name)
    log("storage breaker picked up at %s: removed for everyone", name)
end
P.Brk.brk_name_ok = function(n) return type(n) == "string" and n:match("^[%w_]+$") ~= nil and #n <= 64 end
Coop.on("brklay", function(from, rest)
    if P.CHAPTER ~= 1 or P.old_progress(from) then return end
    local lay = {}
    for n in tostring(rest or ""):gmatch("[^,]+") do if n:match("^[%w_]+=[%w_%?]+$") and #n <= 80 then lay[#lay + 1] = n end end
    if #lay == 0 or #lay > 16 then return end
    if P.Brk.lay and P.Brk.lay_from and P.Brk.lay_from >= 0 and P.Brk.lay_from <= from then return end   -- ours / an earlier one wins
    table.sort(lay)
    P.Brk.lay, P.Brk.lay_from, P.Brk.at = lay, from, -100
    log("storage breakers: using player %d's layout (%s)", from, table.concat(lay, ","))
end)
Coop.on("brktake", function(from, n)
    if P.CHAPTER ~= 1 or P.old_progress(from) or not P.Brk.brk_name_ok(n) then return end
    P.Brk.taken[n] = true
    P.Brk.at = -100                        -- apply at the next tick
end)
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 1 then P.Brk.brk_send_layout(id) end end)
table.insert(P.NewGameReset, function() P.Brk.lay, P.Brk.lay_from, P.Brk.taken, P.Brk.where, P.Brk.own = nil, nil, {}, {}, {} end)
P.Brk.own = {}
-- 2.0: after a death / Load Game the game takes the batteries out of our bag again. Alone in the room nobody else has them: they
-- must lie at their spots again (before, they stayed "taken" and Storage couldn't be finished any more). A friend keeps his.
table.insert(P.Handlers.unload, function()
    P.Brk.where = {}
    for id in pairs(P.Net.players) do if id < 900 then return end end
    for n in pairs(P.Brk.own) do P.Brk.taken[n] = nil end
    P.Brk.own = {}
end)
table.insert(P.Handlers.tick, function(dt, have)
    if P.CHAPTER ~= 1 or not have or P.quiet() then return end
    local now = P.game_time()
    if now - P.Brk.at < P.Brk.EVERY then return end
    P.Brk.at = now
    if not P.Brk.storage_loaded() then return end
    -- (moving / removing actors: from the late queue, outside the actor tick)
    if P.late then P.late(function() pcall(P.Brk.brk_apply) end, "storage breakers") else pcall(P.Brk.brk_apply) end
end)

-- (ch1 12-24, REAL 3 windows) the stand in Storage where the four batteries go in: never shared before, only the bag was. Two players placing
-- some each = 2 / 1 / 0 in the three stands, the batteries gone from every bag: nobody could finish Storage any more. Now the team's colours are
-- in everybody's stand (read off the stand, so a reload / late join gets them too); the 4th from a friend runs the stand's own Force Completion.
P.Claw = { team = {}, at = -100, COL = { "Blue", "Yellow", "Green", "Red" }, DROP = { X = 0, Y = -2.9, Z = -7.4 } }
P.Claw.is_in = function(st, col) return try(function() return st[col .. "Breaker"].bHiddenInGame end) == false end
P.Claw.tick = function()
    local C, st = P.Claw, nil
    for _, a in ipairs(try(FindAllOf, "ClawStand_C") or {}) do if valid(a) and is_level_placed(fullpath(a) or "") then st = a end end
    if not st then return end
    local n, new = 0, 0
    for _, col in ipairs(C.COL) do
        if C.is_in(st, col) then
            n = n + 1
            if not C.team[col] then C.team[col] = true; Coop.send_event("claw", col); log("battery stand: %s put in, shared", col) end
        elseif C.team[col] then
            local c = st[col .. "Breaker"]
            c:SetHiddenInGame(false, true)
            c:K2_AddWorldOffset(C.DROP, false, {}, true)
            n, new = n + 1, new + 1
            log("battery stand: the team's %s battery is in here too", col)
        end
    end
    if new > 0 then
        local got = (tonumber(st.NumInserted) or 0) + new        -- (our own one may still be on its way in: the game counts that itself)
        if got >= 4 then
            st["Force Completion"](st)
            local s, p = st.LS_Claw, pawn()                      -- (it leaves out the claw that brings the box with the red hand down)
            if valid(s) and valid(s.SequencePlayer) and p and p["hasRightHand?"] == false then s.SequencePlayer:Play() end
        else st.NumInserted = got end
    end
    -- the bag after our own death / Load Game: the game empties it, the friends keep theirs. What the team has taken and not placed comes back
    if C.refill and next(P.Net.players) then
        C.refill = nil
        local have, is, p = {}, {}, pawn()
        for _, c in ipairs(C.COL) do is[c] = true end            -- (only these four: a tape already played must not come back)
        pcall(function() p["Stored Inventory"]:ForEach(function(_, el)
            have[el:get()["DisplayName_4_F6EF4D5D4A3C201013C804AEDF8A44D3"]:ToString()] = true
        end) end)
        for _, e in ipairs(Ledger) do
            local col = e.kind == "pfn" and e.fn == "Add Stored Item In Inventory" and tostring(e.args or ""):match("DisplayName[^=]*=s%%3A(%a+)")
            if col and is[col] and not C.team[col] and not have[col] then
                have[col] = true
                apply({ kind = "pfn", path = "pawn", fn = e.fn, args = e.args })
                log("battery %s: back in our bag, the team has it", col)
            elseif e.kind == "destroy" and not e.remote and e.path:find("05_Storage:PersistentLevel.Breakers_C_", 1, true) then
                apply({ kind = "destroy", path = e.path })
            end
        end
    end
end
Coop.on("claw", function(from, col)
    if P.CHAPTER ~= 1 or P.old_progress(from) then return end
    for _, c in ipairs(P.Claw.COL) do if c == col then P.Claw.team[c] = true; P.Claw.at = -100 end end
end)
table.insert(P.Handlers.join, function(id) for c in pairs(P.Claw.team) do Coop.send_to(id, "claw", c) end end)
table.insert(P.NewGameReset, function() P.Claw.team, P.Claw.refill = {}, nil end)
table.insert(P.Handlers.unload, function()
    for id in pairs(P.Net.players) do if id < 900 then P.Claw.refill = true; return end end
    P.Claw.team, P.Claw.refill = {}, nil          -- (alone: the game's own rule, see P.Brk.own)
end)
table.insert(P.Handlers.tick, function(dt, have)
    if P.CHAPTER ~= 1 or not have or P.quiet() or P.game_time() - P.Claw.at < 0.7 then return end
    P.Claw.at = P.game_time()
    if P.Brk.storage_loaded() and P.late then P.late(function() pcall(P.Claw.tick) end, "battery stand") end
end)

-- a friend picked up a spawned object (see on_local_call "Pick Up Object"): remove our nearest one of that class
P.PICK_RADIUS = 700
Coop.on("pickcls", function(from, rest)
    if P.CHAPTER ~= 1 or not SYNC_DESTROY or P.old_progress(from) then return end
    local cls, x, y, z = tostring(rest or ""):match("^([%w_]+) (%-?%d+) (%-?%d+) (%-?%d+)$")
    if not cls then return end
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    local function go()
        local best, bd
        for _, a in ipairs(try(FindAllOf, cls) or {}) do
            pcall(function()
                if a:IsValid() and not is_level_placed(fullpath(a) or "") then
                    local l = a:K2_GetActorLocation()
                    local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
                    if d < P.PICK_RADIUS ^ 2 and (not bd or d < bd) then best, bd = a, d end
                end
            end)
        end
        if best then
            replaying = replaying + 1
            pcall(function() best:K2_DestroyActor() end)
            replaying = replaying - 1
            log("a friend picked up a %s: removed here", cls)
        end
    end
    if P.late then P.late(go, "picked up (spawned)") else pcall(go) end
end)
table.insert(P.NewGameReset, function() P.TeamHands = {} end)
table.insert(P.NewGameReset, function() P.VhsDone = {}; P.ScanDone = {} end)

-- a friend's toy scan (see apply ForceScan): after ~3 s of the toy on the scanner, the scan's end state (ForceScan:
-- green tick, door, checkpoint) and the toy goes away again, as in the real scan (the game puts it back in the inventory)
table.insert(P.Handlers.tick, function()
    local s = P.ScanShow
    if not s or P.game_time() < s.at then return end
    P.ScanShow = nil
    P.late(function()
        local a2 = find_actor(s.path)
        if not a2 then return end
        P.ScanEcho = P.game_time()
        replaying = replaying + 1
        local ok = pcall(function() a2:ForceScan() end)
        replaying = replaying - 1
        for _, n in ipairs(P.SCAN_PARTS) do
            local c = try(function() return a2[n] end)
            if valid(c) then pcall(function() c:SetVisibility(false, false) end) end
        end
        log("friend's toy scan on %s done here (%s)", s.path:match("([^.]+)$") or s.path, tostring(ok))
    end, "toy scan end")
end)
table.insert(P.Handlers.unload, function() P.ScanShow = nil end)

-- picked up level objects: shared once they are really gone / hidden (see on_local_call "Pick Up Object")
table.insert(P.Handlers.tick, function(dt, have)
    if not next(P.PickCheck) or not have then return end
    local now = P.game_time()
    for path, at in pairs(P.PickCheck) do
        if now >= at then
            P.PickCheck[path] = nil
            local a = try(StaticFindObject, path)
            -- a real pickup: the object went away, or the game put an item into the inventory right then
            -- (the code pad is "picked up" too, but nothing goes into the inventory and it stays)
            local added = P.LastAddAt and P.LastAddAt >= at - 1.2 and P.LastAddAt <= at
            local gone = added or not a or not try(function() return a:IsValid() end)
                or try(function() return a.bHidden end) == true
                or try(function() return a:GetActorEnableCollision() end) == false
            if gone and (Coop.active() or Coop.away()) then
                share({ kind = "destroy", path = path })
                log("picked up %s: removed for everyone", path:match("([^.]+)$") or path)
            else
                trace("picked up %s but it is still there: not shared", path)
            end
        end
    end
end)
table.insert(P.Handlers.unload, function() P.PickCheck = {} end)

------------------------------------------------------------------ Chapter 1 two-hand scanners
-- The red + blue scanner pair (ExtendoTwoHandActivation_C: Storage where the red hand is, the Hub) completes when
-- both hands charge it. Nothing of that goes through a hookable function, so its "HandpadCompleted?" is watched:
-- done here -> the other games complete the same pad (both hands primed, charge full, the pad's own charge
-- event: it opens what it opens). Kept as team state: a pad loaded later (area streamed in, respawn, a late
-- joiner) is completed when it shows up.
P.TwoHand = { CLASS = "ExtendoTwoHandActivation_C", team = {}, seen = {}, remote = {}, at = 0, EVERY = 0.5 }
-- 1.9.6: Chapter 2 has the same pads (Intro: the red + blue hand-print door before the Game Station; beta 12-16: only
-- the player who put the hands on got the door open, the friend was stuck) - shared there too
function P.TwoHand.ON() return P.CHAPTER == 1 or P.CHAPTER == 2 end
P.TwoHand.fns = {}
function P.TwoHand.has_fn(a, fn)                    -- (looked up once per class: class path + ":" + function name)
    local cp = tostring(try(function() return a:GetClass():GetFullName() end) or ""):match("^%S+ (.+)$")
    if not cp then return false end
    local k = cp .. ":" .. fn
    if P.TwoHand.fns[k] == nil then P.TwoHand.fns[k] = valid(try(StaticFindObject, k)) == true end
    return P.TwoHand.fns[k]
end
function P.TwoHand.complete(a, path)
    P.TwoHand.remote[path] = true
    P.late(function()
        local a2 = find_actor(path)
        if not a2 or try(function() return a2["HandpadCompleted?"] end) == true then return end
        -- an unpowered pad never completes from the values below (live 12-17: Chapter 2 Intro pad, friend's power
        -- puzzle not solved yet - charge full, door shut). Chapter 2's pad has "Power Up!" too (live 12-17); called
        -- only when the class really has it (a missing function is a UE4SS error pcall misses)
        if try(function() return a2["isPowered?"] end) == false and P.TwoHand.has_fn(a2, "Power Up!") then
            pcall(function() a2["Power Up!"](a2) end)
        end
        local ok = pcall(function()
            a2["RightHandPadPrimed?"] = true
            a2["LeftHandPadPrimed?"] = true
            a2["ChargeCurrent"] = a2["ChargeMax"]
            -- 1.9.6: Chapter 2's pad has no "Calculate Charge Event" (calling a missing function is a UE4SS error that
            -- pcall does not catch); its own tick runs "Calculate Charge", which completes it from the values above
            -- (seen live: Intro pad -> its door rises)
            if P.CHAPTER == 1 then a2["Calculate Charge Event"](a2) end
        end)
        log("friend's two-hand scanner: completed %s here (%s)", path:match("([^.]+)$") or path, tostring(ok))
    end, "two-hand scanner")
end
Coop.on("hand2", function(from, path)
    if not P.TwoHand.ON() or not SYNC_ACT then return end
    path = tostring(path or "")
    if not path:find(P.TwoHand.CLASS:gsub("_C$", ""), 1, true) or #path > 300 then return end
    if P.old_progress(from) then return end
    P.TwoHand.team[path] = true
    P.TwoHand.at = 0                                   -- look right away
end)
table.insert(P.Handlers.join, function(id)
    if not P.TwoHand.ON() or not SYNC_ACT then return end
    for path in pairs(P.TwoHand.team) do Coop.send_to(id, "hand2", path) end
end)
table.insert(P.Handlers.tick, function(dt, have)
    if not P.TwoHand.ON() or not SYNC_ACT or not have or P.quiet() then return end
    local T = P.TwoHand
    local now = P.game_time()
    if now - T.at < T.EVERY then return end
    T.at = now
    -- 1.7.7: the pads are found by one FindAllOf every 30 s / level change (it was every 0.5 s: 4-5 ms each);
    -- in between they are looked up by path
    if not T.paths or T.paths_gen ~= (P.LevelGen or 0) or now - (T.paths_at or -100) > 30 then
        T.paths, T.paths_gen, T.paths_at = {}, P.LevelGen or 0, now
        for _, a in ipairs(try(FindAllOf, T.CLASS) or {}) do
            local pth = valid(a) and actor_path(a); if pth then T.paths[#T.paths + 1] = pth end
        end
    end
    for _, path in ipairs(T.paths) do
        local a = find_actor(path)
        if a then
            local done = try(function() return a["HandpadCompleted?"] end) == true
            if done and not T.seen[path] and not T.remote[path] and not T.team[path] and (Coop.active() or Coop.away()) then
                T.team[path] = true
                Coop.send_event("hand2", path)
                log("two-hand scanner %s completed: shared", path:match("([^.]+)$") or path)
            elseif not done and T.team[path] and not T.remote[path] then
                T.complete(a, path)
            end
            T.seen[path] = done or nil
        end
    end
end)
-- a reloaded pad starts open again: its new copy may need completing again (remote cleared), its state re-read
function P.TwoHand.reset() P.TwoHand.seen, P.TwoHand.remote, P.TwoHand.paths = {}, {}, nil end
table.insert(P.Handlers.unload, P.TwoHand.reset)
table.insert(P.Handlers.restart, P.TwoHand.reset)
table.insert(P.NewGameReset, function() P.TwoHand.team = {}; P.TwoHand.reset() end)

------------------------------------------------------------------ Chapter 2 story (1.9.6)
-- Beta 12-16: the story moments of Chapter 2's start happened only in the game of the player who did them.
--  * Poppy's power puzzle (Intro, PowerConnector_Master_C): Chapter 2's connector has no hookable "On Powered_Event"
--    (Chapter 1's) - nothing was sent. Solved here = its PuzzleComplete turns true -> the friends run ForceComplete:
--    their puzzle is solved too and Poppy leaves through the vents there as well (PoppyFollowThroughVentsSequence).
--  * Mommy takes the red hand (AfterSlide): the right hand shot into the red-hand sign (Extendo_HandStopper_C) plays
--    Mommy_LongLegs_Introduction_2; after it the stopper activates HideExtendoHandOnActivation_C (hand gone, "Broke Right
--    Hand?"), the sequence's end opens the hallway gate (EventRaiseLowerDoors9). A friend kept the red hand and the
--    closed gate. Now: hand taken here -> the friends lose theirs (PlayerBP "Break Hand", as the game does when it
--    loads a later checkpoint) and the same sequence plays in their game (Mommy, her lines, the gate opening at its
--    end) once that area is loaded there.
--    Checkpoints after it already restore the missing hand by themselves (the game's Set RightHand).
-- Both are team state (late joiners, a friend arriving later, a reload before it); New Game forgets them.
P.Story = { team = {}, at = 0, EVERY = 0.5, pcm = {}, pcm_remote = {}, mommy_local = false, mommy_done_gen = -1,
    prev_broke = nil, MOMMY_SEQ = "Mommy_LongLegs_Introduction", SETTLE = 6, PCM_CP = 2, PCM_CP_INTRO = 0, heard = {}, LIVE = 15 }
function P.Story.on() return P.CHAPTER == 2 and SYNC_ACT end
-- our own load is done: spawned after the last world change, and the game had SETTLE s to set its own state
-- 1.9.7 (beta 12-18: Mommy's theft was not shared at all, noku kept the red hand, sleep had no Mommy): a NEW GAME never runs
-- "Load Checkpoint" - the user's log has no "spawned at" line from 15:35 to 15:59 - so P.SpawnAt stayed nil and this was never
-- true for players who play straight through from Poppy's room. Without a spawn after the last map load, the load itself counts
-- (20 s: a checkpoint load always spawns within a few seconds of it).
function P.Story.settled(now)
    if P.SpawnAt and P.SpawnAt >= RH.load_at then return now - P.SpawnAt > P.Story.SETTLE end
    return RH.load_at > -100 and now - RH.load_at > 20
end
-- is our own right hand still the red one we start with (not stolen yet, nobody in the team has the green one yet:
-- after that the theft is long past - a red hand then must never be taken)?
function P.Story.red_hand(p)
    return RH.room == 0 and try(function() return p["Broke Right Hand?"] end) == false
        and try(function() return p["CurrentRight Extendo Hand"] end) == 0
end
-- (our own theft is seen in the tick: "Broke Right Hand?" turns true while our load has settled - a hook on
-- HideExtendoHandOnActivation_C could not be registered at the start: its class loads only with Mommy's area)
-- a friend's theft, applied here: hand gone + Mommy's sequence (it opens the gate when it ends)
function P.Story.apply_mommy()
    local p = pawn()
    if not p or not P.Story.red_hand(p) then return end
    local hh = try(FindFirstOf, "HideExtendoHandOnActivation_C")
    if not valid(hh) then return end
    P.Story.mommy_done_gen = P.LevelGen or 0
    P.Story.prev_broke = true                     -- (the hand going now is the friend's theft: not sent back)
    P.late(function()
        local p2 = pawn()
        if not p2 then return end
        -- the game's own way (what loading a checkpoint after the theft runs: Set RightHand -> Break Hand(true));
        -- HideExtendoHandOnActivation_C's ElectricalInterface does nothing without the stopper's frozen hand
        replaying = replaying + 1
        local ok = pcall(function() p2["Break Hand"](p2, true) end)
        replaying = replaying - 1
        local played = "no"
        for _, a in ipairs(try(FindAllOf, "LevelSequenceActor") or {}) do
            if valid(a) and tostring(try(function() return a:GetFName():ToString() end) or ""):find(P.Story.MOMMY_SEQ, 1, true) then
                local sp = try(function() return a.SequencePlayer end)
                local t = sp and try(function() return sp:GetCurrentTime().Time.FrameNumber.Value end)
                if sp and try(function() return sp:IsPlaying() end) == false and (t or 0) <= 0 then   -- (-1 = never played)
                    played = tostring(pcall(function() sp:Play() end))
                end
            end
        end
        log("friend's Mommy took the red hand: hand removed here (%s), her sequence %s", tostring(ok), played)
    end, "mommy hand")
end
-- (intro 12-22, I5 "why did I hear the electro sound" - noku 16:56, ~45 s after his death: a reload re-applies the team's solved puzzle,
-- and 1.9.10 played the completion sound with it) live = the friend's solve was heard just now (P.Story.LIVE s): only then a sound
function P.Story.apply_pcm(path, live)
    P.Story.pcm_remote[path] = true
    P.late(function()
        local a = find_actor(path)
        if not a or try(function() return a.PuzzleComplete end) == true then return end
        replaying = replaying + 1
        local ok = pcall(function() a:ForceComplete() end)
        replaying = replaying - 1
        log("friend solved the power puzzle: completed %s here (%s)%s", path:match("([^.]+)$") or path, tostring(ok), live and "" or " - not live: no sound")
        if live then P.Story.pcm_sound(a, path) end
    end, "power puzzle")
end
-- (core 12-20, "no sound for friends when the first power puzzle is done", LIVE: ForceComplete makes no sound. What is heard at the solver's
-- comes from the parts his cable touches: the poles' charge and the last breaker's current - a loop, so it is faded out again here)
P.Story.SND = 2.5
function P.Story.pcm_sound(a, path)
    if P.CHAPTER ~= 2 then return end     -- (grab 12-21: every Chapter 2 power puzzle, was the Intro one only - sleep 21:49 "no completion sound" at Master8)
    local me, l = pawn(), try(function() return a:K2_GetActorLocation() end)
    local m = me and try(function() return me:K2_GetActorLocation() end)
    if not (m and l) or (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2 + (m.Z - l.Z) ^ 2 > 4000 * 4000 then return end       -- (the current is heard everywhere: only near it)
    replaying = replaying + 1
    for _, k in ipairs({ "PowerConduitOne", "PowerConduitTwo" }) do
        local c = try(function() return a[k] end)
        if valid(c) then pcall(function() c["Conduit Charge"](c) end) end
    end
    for _, k in ipairs({ "BreakerOne", "BreakerTwo" }) do
        local b = try(function() return a[k] end)
        if valid(b) and try(function() return b["EndingBreakerNode?"] end) == true and not valid(try(function() return b.ChargedSound end)) then
            pcall(function() b["Play Electric Charge Sound"](b) end)
            P.Story.snd = { at = P.game_time() + P.Story.SND, path = actor_path(b) }
        end
    end
    replaying = replaying - 1
end
table.insert(P.Handlers.tick, function(dt, have)
    local S = P.Story.snd
    if not S or not have or P.game_time() < S.at then return end
    P.Story.snd = nil
    P.late(function()
        local b = S.path and find_actor(S.path)
        local s = b and try(function() return b.ChargedSound end)
        if valid(s) then pcall(function() s:FadeOut(0.6, 0.0, 0) end) end
    end, "puzzle sound")
end)
table.insert(P.Handlers.unload, function() P.Story.snd = nil end)
-- (intro 12-22, I1 "no completion sound for the friends" at Poppy's and the AfterSlide power puzzle: the solver's game plays it in the
-- puzzle's own completion, a GameplayStatics.PlaySoundAtLocation right before its ActorsToActivate (LIVE, real hands, call count + order);
-- ForceComplete skips it, a friend past checkpoint 2 gets no ForceComplete at all. The cue: the only "complete" one loaded, in ConduitSFX)
P.Story.DONE_CUE = "/Game/Assets/SFX/Environment/ConduitSFX/puzzle_complete_sfx_Cue.puzzle_complete_sfx_Cue"
function P.Story.live(t) return t ~= nil and P.game_time() - t < P.Story.LIVE and t - (P.Story.join_at or -1e9) > 5 end
function P.Story.done_sound(path)
    P.late(function()
        local a, me = find_actor(path), pawn()
        local l, m = a and try(function() return a:K2_GetActorLocation() end), me and try(function() return me:K2_GetActorLocation() end)
        local d = l and m and math.sqrt((m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2 + (m.Z - l.Z) ^ 2)
        if not d or d > 4000 then return end
        local cue, gs = try(StaticFindObject, P.Story.DONE_CUE), P.SafeUE.gameplay_statics()
        if not (valid(cue) and gs) then return end
        -- (first 12-23, read from the blueprint: this IS the cue the solver hears - PlaySoundAtLocation at the puzzle, volume 1.5, no falloff of its own)
        local vol = 1.5 * (1 - math.max(0, d - 1000) / 3000)      -- (full up to 10 m, then down to 40 m)
        local ok = pcall(function() gs:PlaySoundAtLocation(me, cue, { X = l.X, Y = l.Y, Z = l.Z }, ROT(0, 0, 0), vol, 1.0, 0.0, nil, nil, nil) end)
        log("friend solved the power puzzle %s: its completion sound played here (%s)", path:match("([^.]+)$") or path, tostring(ok))
    end, "puzzle done sound")
end
table.insert(P.Handlers.join, function() P.Story.join_at = P.game_time() end)     -- (what comes right after a join is old state, not live)
Coop.on("story", function(from, rest)
    if not P.Story.on() then return end
    local what, path = tostring(rest or ""):match("^(%S+)%s*(.*)$")
    if not what or #rest > 300 or P.old_progress(from) then return end
    if what == "pcm" and path:find("PowerConnector_Master", 1, true) then
        if not P.Story.team["pcm " .. path] then
            P.Story.heard["pcm " .. path] = P.game_time()
            if P.Story.live(P.game_time()) then P.Story.done_sound(path) end
        end
        P.Story.team["pcm " .. path] = true
    elseif what == "mommyseq" then                       -- (I4, see P.Story.MSEQ: not team state, only live)
        P.Story.MSEQ.want, P.Story.MSEQ.sent = P.game_time(), true
    elseif what == "mommy" then
        if not P.Story.team.mommy then log("player %s: Mommy took their red hand", tostring(from)) end
        P.Story.team.mommy = true
    end
    P.Story.at = 0
end)
table.insert(P.Handlers.join, function(id)
    if not P.Story.on() then return end
    for k in pairs(P.Story.team) do Coop.send_to(id, "story", k) end
end)
table.insert(P.Handlers.tick, function(dt, have)
    local S = P.Story
    if not S.on() or not have or P.quiet() then return end
    local now = P.game_time()
    -- 1.9.7: a New Game never spawns through "Load Checkpoint" (see P.Story.settled): once the map load is 20 s old without a
    -- spawn, it counts as our spawn - for everything that waits for P.SpawnAt (also Kissy Missy's / PJ's catch-up in coop_extra)
    -- (review 12-19: not while main.lua waits for the spawn of a death / F6 reload: that would cancel its restart of a stuck loading screen)
    if not (P.SpawnAt and P.SpawnAt >= RH.load_at) and RH.load_at > -100 and now - RH.load_at > 20 and not (Game.mv and Game.mv.wait) then
        P.SpawnAt = RH.load_at
        log("no checkpoint spawn since the map load (New Game): the load counts as our spawn")
    end
    -- our own theft: the red hand went while we play (not in a load: the game restores a later checkpoint's
    -- missing hand ~2 s after loading it; not after the green hand: RH.room)
    local p = pawn()
    local broke = p and try(function() return p["Broke Right Hand?"] end)
    if type(broke) == "boolean" then
        if broke and S.prev_broke == false and S.settled(now) and RH.room == 0 then S.mommy_local = true end
        S.prev_broke = broke
    end
    if S.mommy_local then
        S.mommy_local = false
        if not S.team.mommy and Coop.active() then Coop.send_event("story", "mommy"); log("Mommy took our red hand: shared") end
        S.team.mommy = true
    end
    if now - S.at < S.EVERY then return end
    S.at = now
    -- power puzzle(s): looked up by class every 30 s / level change, by path in between (like the two-hand pads);
    -- only around the Intro (a FindAllOf costs a few ms - not for the rest of the chapter)
    if LOCAL_CP > S.PCM_CP + 1 then S.pcm_paths = nil
    elseif not S.pcm_paths or S.pcm_gen ~= (P.LevelGen or 0) or now - (S.pcm_paths_at or -100) > 30 then
        S.pcm_paths, S.pcm_gen, S.pcm_paths_at = {}, P.LevelGen or 0, now
        for _, a in ipairs(try(FindAllOf, "PowerConnector_Master_C") or {}) do
            local pth = valid(a) and actor_path(a); if pth then S.pcm_paths[#S.pcm_paths + 1] = pth end
        end
    end
    for _, path in ipairs(S.pcm_paths or {}) do
        local a = find_actor(path)
        if a then
            local done = try(function() return a.PuzzleComplete end) == true
            local key = "pcm " .. path
            if done and not S.pcm[path] and not S.pcm_remote[path] and not S.team[key] and (Coop.active() or Coop.away())
                and not (P.SpawnAt and now - P.SpawnAt < 10) then
                S.team[key] = true
                Coop.send_event("story", key)
                log("power puzzle %s solved here: shared", path:match("([^.]+)$") or path)
            elseif not done and S.team[key] and not S.pcm_remote[path] and S.settled(now)
                and LOCAL_CP <= (path:find("Intro_Area", 1, true) and S.PCM_CP_INTRO or S.PCM_CP) then
                -- (only while we are still before / at the puzzle: a later checkpoint has it behind it anyway -
                -- solving it again there only replayed Poppy's vent sequence somewhere far away)
                -- (intro 12-22, I5: checkpoint 1 is already PAST Poppy's puzzle, and its load leaves the puzzle unsolved - noku died 16:56:08,
                -- respawned at the team's checkpoint 1 and got her vent cutscene + the 1.9.10 electro sound again. AfterSlide's puzzle saves
                -- checkpoint 3 itself, players at 1-2 can still stand at it)
                S.apply_pcm(path, S.live(S.heard[key]))
            end
            S.pcm[path] = done or nil
        end
    end
    -- Mommy's theft: once per loaded copy of her area, after our own load settled (the game sets the hand ~2 s
    -- after a load), only while we still have the red hand
    if S.team.mommy and S.mommy_done_gen ~= (P.LevelGen or 0) and S.settled(now) and now - (S.mm_at or -100) > 2 then
        S.mm_at = now                                        -- (her area may not be loaded here yet: look every 2 s)
        if p and S.red_hand(p) and valid(try(FindFirstOf, "HideExtendoHandOnActivation_C")) then S.apply_mommy() end
    end
end)
function P.Story.reset() P.Story.pcm, P.Story.pcm_remote, P.Story.pcm_paths, P.Story.mommy_done_gen, P.Story.prev_broke = {}, {}, nil, -1, nil end
table.insert(P.Handlers.unload, P.Story.reset)
table.insert(P.Handlers.restart, P.Story.reset)
table.insert(P.NewGameReset, function() P.Story.team, P.Story.heard = {}, {}; P.Story.reset() end)
-- (intro 12-22, I4 "the Mommy encounter is delayed when someone else hits the scanner": the theft above is seen when "Broke Right Hand?"
-- turns true, seconds INTO the shooter's sequence - the friends' sequence started only then, 3.5 s+ behind; run 1 noku 16:39:07 / sleep
-- 16:39:10.8). Now the START of the shooter's Mommy_LongLegs_Introduction sequence goes out at once ("story mommyseq", live only, not team
-- state: a late joiner / reload still gets the whole scene through "mommy"). A friend who still has the red hand and has her area loaded
-- starts his copy right away; the hand still goes with "mommy" (apply_mommy finds the sequence running and leaves it).
P.Story.MSEQ = { at = 0, EVERY = 0.15, gen = -1, path = nil, was = false, WANT = 8 }
function P.Story.MSEQ.actor()
    local M = P.Story.MSEQ
    if M.path == nil or M.gen ~= (P.LevelGen or 0) then
        M.gen, M.path = P.LevelGen or 0, false
        for _, a in ipairs(try(FindAllOf, "LevelSequenceActor") or {}) do
            local pth = valid(a) and fullpath(a)
            if pth and (pth:match("%.([^.]+)$") or ""):find(P.Story.MOMMY_SEQ, 1, true) and is_level_placed(pth) then M.path = pth; break end
        end
    end
    return M.path and find_actor(M.path)
end
table.insert(P.Handlers.tick, function(dt, have)
    local S, M = P.Story, P.Story.MSEQ
    if not S.on() or not have or P.quiet() or LOCAL_CP > 4 then return end
    local now = P.game_time()
    if now - M.at < M.EVERY then return end
    M.at = now
    if M.want and now - M.want > M.WANT then M.want = nil end
    if not M.want and S.team.mommy then return end                           -- (after the theft: nothing to watch)
    local a = M.actor()
    local sp = a and try(function() return a.SequencePlayer end)
    if not valid(sp) then M.was = false; return end
    local playing = try(function() return sp:IsPlaying() end) == true
    if playing and not M.was and not M.mine and not M.sent and Coop.active() and not (P.SpawnAt and now - P.SpawnAt < 10) then
        M.sent = true
        Coop.send_event("story", "mommyseq")
        log("Mommy's red-hand sequence started here: shared")
    end
    M.was = playing
    local p = M.want and not playing and (try(function() return sp:GetCurrentTime().Time.FrameNumber.Value end) or 0) <= 0 and pawn()
    if p and S.red_hand(p) and S.settled(now) then
        M.want, M.mine = nil, true
        replaying = replaying + 1
        local ok = pcall(function() sp:Play() end)
        replaying = replaying - 1
        log("friend's Mommy red-hand sequence: started here too (%s)", tostring(ok))
    end
end)
table.insert(P.Handlers.unload, function() P.Story.MSEQ.path = nil end)
table.insert(P.NewGameReset, function() P.Story.MSEQ.mine, P.Story.MSEQ.sent, P.Story.MSEQ.want = nil, nil, nil end)
------------------------------------------------------------------ Chapter 2 finale: shared values (cp24-36)
-- For things that are not simply "done" (that is P.Mech, coop_world "mechanisms") but have a VALUE that changes back
-- and forth: the rotation step of a conveyor platform, a switch, a code. Replaying presses drifts apart (a press
-- missed while loading, two players pressing at once), so the resulting value itself is shared.
--  P.Fin.CLS[class] = { read = function(a) -> string or nil (nil = moving / unknown: wait), apply = function(a, v, path) }
--  P.Fin.BLOCK[start of "Actor" or of "Level:Actor"] = true: single calls on these objects are neither sent nor replayed (P.no_share).
--  Needed for every object with a CLS entry AND the buttons that drive it: a press replayed after a load would look like
--  a change made here and go out as the team's newest value
-- Every value has a version; higher version wins, same version: lower player id. So all games end at one value, in
-- whatever order the messages arrive. First value seen on a freshly loaded copy is its start value, never "a change".
P.Fin = { CLS = {}, BLOCK = {}, team = {}, seen = {}, want = {}, n = {}, paths = {}, at = 0, EVERY = 0.2, RETRY = 1.5, gen = -1, find_at = -100, qk = {} }
function P.Fin.on() return P.CHAPTER == 2 and SYNC_ACT end
function P.Fin.me() return tonumber(Net.myid) or 0 end
-- is (ver, id) newer than what we know for this object?
function P.Fin.newer(t, ver, id) return not t or ver > t.ver or (ver == t.ver and id < t.id) end
function P.Fin.msg(path, t) return ("%d %d %s %s"):format(t.ver, t.id, path, t.v) end
function P.Fin.allowed(path)
    if #path > 300 or not is_level_placed(path) then return false end
    for c in pairs(P.Fin.CLS) do if path:find((c:gsub("_C$", "")), 1, true) then return true end end
    return false
end
Coop.on("fin", function(from, rest)
    if not P.Fin.on() or P.old_progress(from) then return end
    local ver, id, path, v = tostring(rest or ""):match("^(%d+) (%d+) (%S+) ([%w_%-%.,:]+)$")
    ver, id = tonumber(ver), tonumber(id)
    if not ver or ver > 1000000 or #v > 120 or not P.Fin.allowed(path) then log("finale: refused %s", tostring(rest):sub(1, 160)); return end
    if not P.Fin.newer(P.Fin.team[path], ver, id) then log("finale: older value for %s ignored (v%d)", path:match("([^.]+)$") or path, ver); return end
    if path:find("BP_TrainCode", 1, true) and P.Fin.team[path] and P.Fin.solved(P.Fin.team[path].v) and not P.Fin.solved(v) then return end
    P.Fin.team[path] = { ver = ver, id = id, v = v }
    P.Fin.want[path], P.Fin.n[path] = 0, nil                -- apply at the next look (never from the net message)
end)
table.insert(P.Handlers.join, function(id)
    if not P.Fin.on() then return end
    for path, t in pairs(P.Fin.team) do Coop.send_to(id, "fin", P.Fin.msg(path, t)) end
end)
-- (12-20 evening, live in the merged build: after a checkpoint jump levers of an area on its way out could still be found but not read:
-- "FFieldClassVariant does not represent a FFieldClass" 5x a second. Every such error leaks stack inside UE4SS until the whole mod is
-- dead. So a class whose read failed is left alone for a while, longer each time; a read that works clears it)
P.ReadGuard = { bad = {} }
function P.ReadGuard.read(spec, a, now)
    local G = P.ReadGuard
    local b = G.bad[spec]
    if b and now < b.till then return nil, true end
    local ok, v = pcall(spec.read, a)
    if ok then if b then G.bad[spec] = nil end; return v end
    b = b or { n = 0 }
    b.n = b.n + 1
    b.till = now + math.min(300, 5 * 3 ^ (b.n - 1))
    G.bad[spec] = b
    log("state read failed (%d. time, pause %.0f s): %s", b.n, b.till - now, tostring(v):match("^[^\n]*"):sub(1, 120))
    return nil, true
end
function P.Fin.look(path, spec, now)
    local F = P.Fin
    local a = find_actor(path)
    if not a then F.seen[path] = nil; return end
    local v = P.ReadGuard.read(spec, a, now)
    if v == nil then return end
    local t, was = F.team[path], F.seen[path]
    F.seen[path] = v
    if P.Drag and P.Drag.rem[path] and now - P.Drag.rem[path].t < 1.5 then return end   -- (finale 12-20: a friend's hand moves it right now)
    if t and v == t.v then F.want[path], F.n[path] = nil, nil; return end
    -- (finale 12-20, LIVE: the panel sets itself back right after its area loads, after we had solved it: taken again, never sent as ours)
    if t and spec.sync and (P.Fin.solved(t.v) or (#v < #t.v and now - (F.ap or -9) < 4)) then F.want[path] = F.want[path] or now end
    -- (final 12-18: per class - a friend's switch must not swallow / revert our own platform press for 6 s)
    -- (games 12-22, G4: not for a class whose apply moves only that one object (solo): a conveyor switch pressed here within 6 s of any
    -- friend's switch was taken for our own apply - turned back or never sent, "the colour buttons are not synced")
    if was ~= nil and was ~= v and not spec.sync and not spec.solo and now < (F.qk[spec] or 0) then  -- (moved by our own apply, e.g. platform 4 also turns 3: not a press)
        if t then F.want[path] = F.want[path] or now end
        return
    end
    if was == nil and t and not F.want[path] and spec.fresh_skip and spec.fresh_skip(t.v) then return end   -- (finale 12-18: a fresh copy never opens a furnace door)
    if F.want[path] or (was == nil and t) then              -- the team's value is newer than ours: take it over
        if now < (F.want[path] or 0) then return end
        if spec.hold and t and (tonumber(t.v) or 0) > (tonumber(v) or 0) and spec.hold(t.id) then F.want[path] = now + 0.5; return end   -- (finale 12-22, see P.Fin.FURNACE; second 12-23: kept until her run is over, it was dropped = our door stayed shut for good)
        F.want[path] = now + F.RETRY
        F.qk[spec] = now + 6
        F.n[path] = (F.n[path] or 0) + 1
        if F.n[path] > 12 then return end                    -- (does not take it: no endless switching)
        local val = t.v
        P.late(function()
            local a2 = find_actor(path)
            if not a2 then return end
            replaying = replaying + 1
            local ok, err = pcall(spec.apply, a2, val, path)
            replaying = replaying - 1
            if spec.sync then F.ap = P.game_time(); F.seen[path] = try(spec.read, a2) end   -- (finale 12-20: it changed at once: the next change is a press)
            log("finale: %s set to %s like the team's (%s)", path:match("([^.]+)$") or path, val, ok and "ok" or tostring(err))
        end, "finale value")
        return
    end
    if was ~= nil and was ~= v then                         -- changed by this game: the new team value
        if spec.own and not spec.own() then return end      -- (story 12-22: see P.Fin.FURNACE.own)
        t = { ver = (t and t.ver or 0) + 1, id = F.me(), v = v }
        F.team[path] = t
        if Coop.active() then Coop.send_event("fin", F.msg(path, t)) end
        log("finale: %s changed here to %s: sent (v%d)", path:match("([^.]+)$") or path, v, t.ver)
    end
end
table.insert(P.Handlers.tick, function(dt, have)
    local F = P.Fin
    if not F.on() or not have or P.quiet() or next(F.CLS) == nil then return end
    local now = P.game_time()
    if now - F.at < F.EVERY then return end
    F.at = now
    if Game.dead or (P.SpawnAt and now - P.SpawnAt < 4) then return end   -- (final 12-18: no reads on a world being swapped, see P.Swing)
    if F.gen ~= (P.LevelGen or 0) or now - F.find_at > 60 then
        if F.gen ~= (P.LevelGen or 0) then F.seen = {} end
        F.gen, F.find_at, F.paths = P.LevelGen or 0, now, {}
        do                                                  -- (not tied to our checkpoint number: after a checkpoint jump it lagged, live 2026-12-18)
            for c, spec in pairs(F.CLS) do
                for _, a in ipairs(try(FindAllOf, c) or {}) do
                    local pth = valid(a) and actor_path(a)
                    if pth and is_level_placed(pth) then F.paths[pth] = spec end
                end
            end
        end
    end
    for path, spec in pairs(F.paths) do F.look(path, spec, now) end
end)
function P.Fin.reset() P.Fin.seen, P.Fin.want, P.Fin.n, P.Fin.paths, P.Fin.gen = {}, {}, {}, {}, -1 end
-- the two bridge platforms of the water room: button 12 turns platform 4 by 90 and platform 3 by 45 degrees, button 11 turns
-- platform 3 by 90 (seen live 2026-12-17). A friend's game gets the same signal, one step per try, until it matches; the game
-- turns the platform and switches its invisible walls itself. (Writing the angle froze a platform that had not moved yet.)
-- A rest of 45 degrees on platform 3 comes from platform 4's steps: it waits for those.
-- (finale 12-18, bug 24 "bridges synced but very delayed"): the value is the TARGET angle, read at once - it used to wait until the
-- platform had stopped turning here (3 s per 90 degrees at MoveSpeed 30) before it was sent, then the friend's turned another 3 s
P.Fin.CLS.RotatingPlatform_C = { read = function(a)
        return ("%.0f"):format(math.floor(a.TargetRotation + 0.5) % 360)
    end, apply = function(a, v)
        local to = tonumber(v)
        if not to or a["Moving?"] then return end
        local d = (to - math.floor(a.TargetRotation + 0.5)) % 360
        if d > 0 and d % 90 == 0 then a:ElectricalInterface(true) end
    end }
-- conveyor switches: a signal flips them, and they switch their belt pushers
P.Fin.CLS.StateFlipper_C = { solo = true, read = function(a) return a.CurrentlyOn and "1" or "0" end,
    apply = function(a, v) if (a.CurrentlyOn and "1" or "0") ~= v then a:ElectricalInterface(true) end end }
P.Fin.BLOCK = { RotatingPlatform = true, StateFlipper = true, ["Water-Treatment:InteractableButton"] = true,
    ["water_treatment_conveyor_puzzle:InteractableButton"] = true, ["water_treatment_conveyor_puzzle:conveyorbelt_pusher"] = true }
-- (finale 12-18, bugs 28/29) furnace doors (Mommy chase): a friend's door press was replayed as ForceOpen - LIVE that leaves the
-- door at 25-32 degrees for good, so in the friends' games the furnace stood open and Mommy got through ("why did she go through
-- the fire door"), and closing was never shared. Now open / closed is one team value: whoever opens or closes his door, the
-- friends' doors follow: the door's angle (5-degree steps) is the value. Read only while nobody pulls it and it stands still; a
-- freshly loaded door (death / reload) never opens from the team value, it only closes.
P.Fin.FURNACE = { read = function(a)
        if a.Pulling == true then P.Fin.FURNACE.pull_at = P.game_time() end   -- (story 12-22: see own)
        if a.Pulling == true or math.abs(a.CurrentSpeed or 0) > 1.5 then return nil end   -- (second 12-23: was 0.01 = the final value 4-7 s late)
        return ("%d"):format(math.floor((a.CurrentAngle or 0) / 5 + 0.5) * 5)
    end, apply = function(a, v)                               -- (LIVE: the door mesh follows CurrentAngle; ForceOpen only pushes 5-25 degrees)
        a.CurrentSpeed = 0; a.CurrentAngle = tonumber(v) or 0
    end, fresh_skip = function(v) return (tonumber(v) or 0) > 10 end }
P.Fin.CLS.BP_FurnaceDoor_C, P.Fin.CLS.BP_FurnaceDoor_Left_C = P.Fin.FURNACE, P.Fin.FURNACE
-- (story 12-22, LIVE) only a door moved while OUR hand pulled it (in the last 8 s) is a team change: a checkpoint-34 respawn moved both doors
-- by the game's own load (nobody near them), they were sent, and the friend still before the furnace got his doors opened ("set to 25 like
-- the team's") = Mommy gets in. The 12-21 logs show it after noku's respawn (17:42:06 "Left set to 80 / right 60"), then "doors stopped syncing"
function P.Fin.FURNACE.own() return P.game_time() - (P.Fin.FURNACE.pull_at or -100) < 8 end
-- (finale 12-22, F1 "mommy came through the door"): every game has its own Mommy, the doors were the team's: LuJo pulled the right door to
-- 60 / 50 (17:40:36 / :51), noku's Mommy started 17:40:48 and killed him 17:41:12 through the open door (MommyKillZone: "Either Furnace
-- Doors Are Open"). While OUR furnace Mommy runs, a friend's door only CLOSES ours (never opens it) and his pull is not streamed in
P.Fin.MOMMY3 = "/Game/Levels/Chapter2/Mommy_Chase_Redone.Mommy_Chase_Redone:PersistentLevel.MommyGoAlongSpline3_2"
-- (second 12-23, REAL 3 windows: that kept every pull of a friend away from us for the whole run - he shut the doors, we saw them open 5-7 s
-- longer, just while she came. A friend whose Mommy runs too is in the same furnace: his doors are ours, both ways. Only for others (he
-- is somewhere else in the chase) the rule above stays)
function P.Fin.FURNACE.hold(id)
    local pl = id and Net.players[id]
    if pl and pl.state and pl.state:find(" Y=MommyGoAlongSpline3_2:", 1, true) then return false end
    local m = find_actor(P.Fin.MOMMY3)
    return m ~= nil and try(function() return m.Move == true and m["Killed Player"] ~= true end) == true
end
P.Fin.BLOCK.BP_FurnaceDoor = true                            -- (no ForceOpen replay on top of the value)
-- (finale 12-20, bug 26, LIVE) the code panel in the train: its presses were replayed one by one, so whoever had the train not loaded, was
-- dead or boarded later kept an unsolved panel. Now the panel itself is one value "shape+colour of the 4 buttons : buttons pressed so far"
-- (e.g. 00211032:21). A friend's panel gets there through the panel's own functions (LIVE: ShiftHorizontal(-1) = arrow left,
-- ShiftColor(button, -1) = arrow down, MainButtonPress(button, 0-3) + button Disable() = press): the 4th press solves it there too, the start
-- lever is free and nothing can be entered any more.
P.Fin.CODE_BTN = { "MainOne", "MainTwo", "MainThree", "MainFour" }
P.Fin.CODE_F = {}                                          -- (struct field names: Shape_.. / Color_.., read once)
function P.Fin.code_state(c)
    local s, n = {}, P.Fin.CODE_F
    for i, k in ipairs(P.Fin.CODE_BTN) do
        local bt = c[k]
        if not valid(bt) then return nil end                 -- (half loaded panel: reading on is an engine error that leaks stack)
        local st = bt.ButtonState
        if not n.Shape then
            st:GetProperty():GetStruct():ForEachProperty(function(p) local f = p:GetFName():ToString(); n[f:match("^[^_]+")] = f end)
        end
        s[i] = { tonumber(st[n.Shape]), tonumber(st[n.Color]) }
        if not (s[i][1] and s[i][2]) then return nil end
    end
    local pr = {}
    c.InputProgress:ForEach(function(_, e) pr[#pr + 1] = tostring(math.floor(e:get())) end)
    return s, table.concat(pr)
end
function P.Fin.solved(v) return tostring(v):sub(-1) == "X" end   -- (the start lever is free: never goes back)
P.Fin.CLS.BP_TrainCode_C = { sync = true, read = function(c)
        local s, pr = P.Fin.code_state(c)
        if not s then return nil end
        local t = {}
        for i = 1, 4 do t[i] = ("%d%d"):format(s[i][1], s[i][2]) end
        return table.concat(t) .. ":" .. pr .. (try(function() return c.TrainGoLever:IsValid() and c.TrainGoLever.HasBeenActivated end) == true and "X" or "")
    end, apply = function(c, v)
        local want, wp = tostring(v):match("^(%d%d%d%d%d%d%d%d):(%d*)X?$")
        local s, pr = P.Fin.code_state(c)
        if not want or not s or #wp > 4 or #pr >= 4 then return end
        if #pr == 0 then                                   -- (nothing pressed yet: turn the buttons first)
            local n = 0
            while n < 4 and s[1][1] ~= tonumber(want:sub(1, 1)) do c:ShiftHorizontal(-1); n = n + 1; s = P.Fin.code_state(c) end
            for i, k in ipairs(P.Fin.CODE_BTN) do
                for _ = 1, (s[i][2] - tonumber(want:sub(2 * i, 2 * i))) % 3 do c:ShiftColor(c[k], -1) end
            end
        end
        if wp:sub(1, #pr) ~= pr then return end              -- (other buttons pressed here: the panel clears itself after the 4th)
        for i = #pr + 1, #wp do
            local b = tonumber(wp:sub(i, i))
            local k = P.Fin.CODE_BTN[b + 1]
            if k then c[k]:Disable(); c:MainButtonPress(c[k], b) end
        end
    end }
P.Fin.BLOCK["TrainBlueprints:BP_TrainCode"] = true          -- (panel + its buttons: no press replays on top)
-- (finale 12-22, F5 "we all had different train codes", cause LIVE): New Game rolls a code variation 0-9 into each player's own save
-- (Chap2Checkpoint TrainCodeVariationInUse). The 3rd code part (the ORDER of the 4 buttons) and the panel's CorrectInput come from it,
-- parts 1 + 2 are the same for all: every game wanted another order and the shared panel above solved only one of them. Now the team
-- plays the variation of the lowest player id: the others write it into their save (LIVE: panel + paper take it from there when they
-- load) and into a panel that is loaded already (LIVE: CorrectInput element by element). New Game: agreed again.
-- (first 12-23, bug 11, LIVE) the golden statues (Trophy_Collectable_BP_C): a friend's find only removed the statue here - this player could never
-- get it. They live in the save only (Chap2Checkpoint TrophyDataWrapper: class + Collected, a New Game clears them). What is found while we
-- play together is written into every player's save; the save is read for the train code every 30 s anyway, right after a find at once.
-- (statues found before we played together stay each player's own: the first read of a game only sets the start)
P.Troph = { team = {}, C = "TrophyClass_14_AE7F299B46103BBB4F635684F0EFFCF0", F = "Collected_17_531EBC9943642622D65F1BB1ECB9B21E" }
function P.Troph.sync(sv)                                  -- true = sv was changed and has to be saved
    local T, w, changed = P.Troph, sv.TrophyDataWrapper, false
    local first = T.mine == nil
    T.mine = T.mine or {}
    for i = 1, w:GetArrayNum() do
        local e = w[i]
        local c = e[T.C]
        local n = valid(c) and c:GetFName():ToString() or nil
        if n then
            if e[T.F] == true then
                if not first and not T.mine[n] and not T.team[n] then
                    T.team[n] = true
                    Coop.send_event("troph", n); log("golden statue %s found: shared", n)
                end
                T.mine[n] = true
            elseif T.team[n] then e[T.F] = true; T.mine[n] = true; changed = true end
        end
    end
    return changed
end
Coop.on("troph", function(from, rest)
    local n = tostring(rest or ""):match("^[%w_]+$")
    if P.CHAPTER ~= 2 or not SYNC_ACT or not n or #n > 60 or P.Troph.team[n] then return end
    P.Troph.team[n] = true
    P.TCode.chk = math.min(P.TCode.chk, P.game_time() + 0.5)
    P.late(function() P.Troph.remove(n) end, "golden statue")
end)
-- (LIVE with 3 windows: taken with E the friends' statue went away ("destroy"), taken with the grab hand it stayed there: nothing reports that
-- way.) The friends' statue of that kind goes with the find; ours: a statue that is gone while its area is still there = found, looked at once a second
function P.Troph.remove(n)
    for _, a in ipairs(try(FindAllOf, "Trophy_Collectable_BP_C") or {}) do
        if valid(a) and is_level_placed(fullpath(a) or "") then
            local c = try(function() return a["Trophy Class"] end)
            if valid(c) and c:GetFName():ToString() == n then
                replaying = replaying + 1
                pcall(function() a:K2_DestroyActor() end)
                replaying = replaying - 1
            end
        end
    end
end
table.insert(P.Handlers.tick, function(dt, have)
    local T, now = P.Troph, P.game_time()
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead or now - (T.at or -10) < 1 then return end
    T.at = now
    if T.gen ~= (P.LevelGen or 0) then
        if T.gen_seen ~= (P.LevelGen or 0) then T.gen_seen, T.gen_at = P.LevelGen or 0, now end
        if now - T.gen_at < 3 then T.paths = nil; return end
        T.gen, T.paths = P.LevelGen or 0, {}
        for _, a in ipairs(try(FindAllOf, "Trophy_Collectable_BP_C") or {}) do
            local pth = valid(a) and fullpath(a)
            if pth and is_level_placed(pth) then T.paths[pth] = true end
        end
        return
    end
    for pth in pairs(T.paths or {}) do
        local a = find_actor(pth)
        if not a or try(function() return a:IsActorBeingDestroyed() end) == true then T.paths[pth] = nil; P.TCode.chk = math.min(P.TCode.chk, now + 1) end
    end
end)
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 2 then for n in pairs(P.Troph.team) do Coop.send_to(id, "troph", n) end end end)
table.insert(P.NewGameReset, function() P.Troph.team, P.Troph.mine = {}, nil end)
P.TCode = { ORDER = { "0312", "1320", "0213", "3201", "2130", "3102", "2013", "1203", "3120", "0132" }, chk = 0, cp = -1 }   -- (read live from TrainCodeVariations_C)
function P.TCode.save(v)                                   -- our save's variation, v: written first if it differs (nil = no save)
    local gm, gs = try(FindFirstOf, "Chapter2_Gamemode_C"), StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not valid(gm) or not valid(gs) then return nil end
    local cs = gm.Chap2Checkpoint          -- (main 12-22: smoke test - read as a number once, 3 s after a friend's death; then no save)
    if type(cs) ~= "userdata" then return nil end
    local slot, idx = cs:ToString(), gm["Save Slot"]
    local sv = gs:LoadGameFromSlot(slot, idx)
    if not valid(sv) then return nil end
    if P.Troph.sync(sv) then log("golden statues: friends' finds written into our save (%s)", tostring(gs:SaveGameToSlot(sv, slot, idx))) end
    if v and sv.TrainCodeVariationInUse ~= v then
        local was = sv.TrainCodeVariationInUse
        sv.TrainCodeVariationInUse = v
        log("train code: save had variation %s, the team plays %d - written (%s)", tostring(was), v, tostring(gs:SaveGameToSlot(sv, slot, idx)))
        sv = gs:LoadGameFromSlot(slot, idx)
    end
    return valid(sv) and tonumber(sv.TrainCodeVariationInUse) or nil
end
function P.TCode.panel(v)                                  -- a loaded train panel checks the team's order
    local o = P.TCode.ORDER[v + 1]
    for _, c in ipairs(try(FindAllOf, "BP_TrainCode_C") or {}) do
        if valid(c) and is_level_placed(actor_path(c) or "") then
            local cur = {}
            c.CorrectInput:ForEach(function(_, e) cur[#cur + 1] = tostring(math.floor(e:get())) end)
            if #cur == 4 and table.concat(cur) ~= o then
                c.CorrectInput:ForEach(function(i, e) e:set(tonumber(o:sub(i, i))) end)
                log("train code: panel order %s -> the team's %s", table.concat(cur), o)
            end
        end
    end
end
function P.TCode.take(id, v)                               -- (id, v) heard or ours: the lowest id wins, its own newer value too
    local T = P.TCode
    if T.team and id > T.team.id then return false end
    if T.team and T.team.id == id and T.team.v == v then return false end
    T.team, T.chk = { id = id, v = v }, 0
    return true
end
Coop.on("tcode", function(from, rest)
    local id, v = tostring(rest or ""):match("^(%d+) (%d)$")
    id, v = tonumber(id), tonumber(v)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not id then return end
    if P.TCode.take(id, v) then log("train code: the team plays variation %d (player %d)", v, id)
    elseif P.TCode.team.id < id then Coop.send_to(from, "tcode", ("%d %d"):format(P.TCode.team.id, P.TCode.team.v)) end   -- (he has not heard the lower one)
end)
table.insert(P.Handlers.join, function(id) local t = P.TCode.team; if P.CHAPTER == 2 and t then Coop.send_to(id, "tcode", ("%d %d"):format(t.id, t.v)) end end)
table.insert(P.Handlers.tick, function(dt, have)
    local T = P.TCode
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or not Coop.active() or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if LOCAL_CP ~= T.cp then T.cp, T.chk = LOCAL_CP, math.max(T.chk, now + 4) end   -- (a checkpoint save may be on its way: not at the same time)
    if now < T.chk or (P.SpawnAt and now - P.SpawnAt < 6) then return end
    T.chk = now + 30
    local me = tonumber(Net.myid) or 0
    local mine = P.TCode.save(T.team and T.team.v or nil)
    if not mine then T.chk = now + 5; return end
    if (not T.team or me <= T.team.id) and T.take(me, mine) then
        T.chk = now + 30
        Coop.send_event("tcode", ("%d %d"):format(me, mine)); log("train code: our variation %d sent", mine)
    end
    if T.team and T.team.v == mine then pcall(T.panel, mine) end
end)
table.insert(P.NewGameReset, function() P.TCode.team, P.TCode.chk = nil, 0 end)
-- (second 12-23, bug 31, REAL keys) the developers' keys are taken out of the game: PlayerBP's class holds a list "key -> function"
-- (InputKeyDelegateBinding), read whenever a player spawns. Our entries get the function None: nothing happens on them any more. The class is
-- loaded in the main menu already and stays over level restarts. Done from main.lua's ClientRestart (menu + just before a player gets his
-- keys = also the first one), looked at again every 3 s in case it is reloaded.
-- Chapter 2: P = restart the level, M = delete the saves (O = pause menu stays). Chapters 3 - 5 have no such keys (object dumps)
P.DevKeys = { at = -100, CH = { [2] = { obj = "/Game/Player/PlayerBP.PlayerBP_C:InputKeyDelegateBinding_0", fn = { "^InpActEvt_P_K2Node_InputKey", "^InpActEvt_M_K2Node_InputKey" } } } }
function P.DevKeys.off()
    local D, t = P.DevKeys, os.clock()
    local c = D.CH[P.CHAPTER or 0]
    if not c then return end
    D.at = t
    if not valid(D.b) then D.b = try(StaticFindObject, c.obj); if not valid(D.b) then D.b = nil; return end end
    local n = 0
    local ok, err = pcall(function()
        local arr = D.b.InputKeyDelegateBindings
        for i = 1, arr:GetArrayNum() do
            local s = arr[i]
            local f = s.FunctionNameToBind:ToString()
            for _, m in ipairs(c.fn) do if f:find(m) then s.FunctionNameToBind = FName("None"); n = n + 1 end end
        end
    end)
    if n > 0 then log("developer keys of the game switched off: %d (%s)", n, valid(Game.pawn) and "from the next spawn on" or "before the first spawn")
    elseif not ok then D.at = t + 60; log("developer keys: %s", tostring(err)) end
end
table.insert(P.Handlers.tick, function() if os.clock() - P.DevKeys.at >= 3 and not P.Quiet.load then P.DevKeys.off() end end)
-- (second 12-23, bug 31 "respawned at checkpoint 0", REAL key press + real save file) the game still has its developers' keys: M deletes the
-- saves of Chapter 1 + 2 (PlayerBP InpActEvt_M, "Cleared Chapter Data") - and M is our big map. Whoever died before the next checkpoint
-- started at 0 with a new train code. The files are kept in memory; one that disappears while the level runs is written back at once
-- (files only: also while dead and in the quiet seconds after a respawn, M was pressed right then. Not in the menu / while loading: a New
-- Game deletes the save there on purpose - only after this level's own spawn, G.old = the last level's)
P.SaveGuard = { at = 0, read_at = 0, copy = {}, NAMES = { "Chap2Checkpoint", "Chap1Checkpoint" } }
table.insert(P.Handlers.tick, function()
    local G, now = P.SaveGuard, P.game_time()
    if P.CHAPTER ~= 2 or now - G.at < 0.3 or P.Quiet.load or not P.SpawnAt or P.SpawnAt == G.old then return end
    G.at = now
    G.dir = G.dir or ((os.getenv("LOCALAPPDATA") or "") .. "\\Playtime_Prototype4\\Saved\\SaveGames\\")
    local read = now - G.read_at > 2
    if read then G.read_at = now end
    for _, n in ipairs(G.NAMES) do
        local f = io.open(G.dir .. n .. ".sav", "rb")
        if f then
            if read or not G.copy[n] then local d = f:read("a"); if d and #d > 100 then G.copy[n] = d end end
            f:close()
        elseif G.copy[n] then
            local w = io.open(G.dir .. n .. ".sav", "wb")
            if w then w:write(G.copy[n]); w:close(); log("save: %s was deleted while playing (the game's own key M) - written back", n) end
        end
    end
end)
table.insert(P.Handlers.unload, function() P.SaveGuard.old = P.SpawnAt end)
-- (finale 12-20, bugs 19/27, LIVE with real pulls) things a hand moves by a number in their blueprint: the friends saw the furnace door jump
-- open 4-6 s later and the train's brake lever not at all. While it moves here (our hand pulls it / it swings on) the number is sent
-- ~10x a second; the friends' copy glides to it. One driver: whoever pulls here himself does not take a friend's values. The end state of the
-- doors stays the team value above; the brake itself is "trstop" (P.TrainGo).
P.Drag = { at = 0, EVERY = 0.1, rem = {}, act = {}, sent = {}, THINGS = {
    ["/Game/Levels/Chapter2/Mommy_Chase_Redone.Mommy_Chase_Redone:PersistentLevel.BP_FurnaceDoor"] = { key = "CurrentAngle", pull = "Pulling", max = 61, speed = true },
    ["/Game/Levels/Chapter2/Mommy_Chase_Redone.Mommy_Chase_Redone:PersistentLevel.BP_FurnaceDoor_Left"] = { key = "CurrentAngle", pull = "Pulling", max = 78, speed = true },   -- (finale 12-22, LIVE: its MaxAngle is 77.55, the right one 61.24)
    ["/Game/Levels/Chapter2/Main_Level_Streaming/TrainBlueprints.TrainBlueprints:PersistentLevel.TrainStopLever2"] = { key = "PullAmount", pull = "IsPulling", max = 0.98, brake = true, write = "Wobble" },
    -- (second 12-23, bug 36, seen on the handle itself) both train levers: as soon as they can be pulled their own tick runs a timeline backwards that
    -- sets PullAmount to 0 every frame - the friends' handle never moved, only the number. The handle is PullAmount + Wobble + Overshoot, and
    -- Wobble is left alone there: written instead. The start lever goes along now too (Wobble does not start the train)
    ["/Game/Levels/Chapter2/Main_Level_Streaming/TrainBlueprints.TrainBlueprints:PersistentLevel.TrainGoLever2"] = { key = "PullAmount", pull = "IsPulling", max = 1, write = "Wobble", go = true } } }
function P.Drag.on() return P.CHAPTER == 2 and SYNC_ACT and Coop.active() end
Coop.on("drag", function(from, rest)
    local D = P.Drag
    local v, e, path = tostring(rest or ""):match("^(%-?[%d.]+) ([01]) (%S+)$")
    local th = path and D.THINGS[path]
    v = tonumber(v)
    if not v or not th or not D.on() or P.old_progress(from) then return end
    if th.speed and P.Fin.FURNACE.hold(from) then                 -- (finale 12-22: see P.Fin.FURNACE.hold; second 12-23: closing is streamed in)
        local a = find_actor(path)
        if not a or v > (try(function() return a[th.key] end) or 0) + 0.5 then return end
    end
    local r = D.rem[path]
    if r and r.id ~= from and P.game_time() - r.t < 0.6 then return end      -- (the first hand drives)
    r = r and r.cur and r or {}
    r.id, r.v, r.t, r.fin = from, math.max(-5, math.min(th.max, v)), P.game_time(), e == "1"
    D.rem[path] = r
end)
table.insert(P.Handlers.tick, function(dt, have)
    local D = P.Drag
    if not D.on() or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if P.TrainGo.stop_sent and P.TrainGo.last == true then      -- (second 12-23: the brake stays down for the friends too, it sprang back up)
        local b = find_actor((P.TrainGo.PATH:gsub("[^.]+$", "TrainStopLever2")))
        if b and b.FullyPulled ~= true and b.IsPulling ~= true then b.Wobble = 0.98 end
    end
    for path, r in pairs(D.rem) do                           -- friend's side: every frame while it moves
        local th = D.THINGS[path]
        if not r.stop then
            local a = find_actor(path)
            if not a or now - r.t > 1.2 then r.stop = true; if a and th.write and not r.fin then a[th.write] = 0 end
            elseif try(function() return a[th.pull] end) == true then r.stop = true; if th.write then a[th.write] = 0 end      -- (our own hand has it now)
            else
                r.cur = r.cur or try(function() return a[th.write or th.key] end) or r.v
                r.cur = r.cur + (r.v - r.cur) * math.min(1, (dt or 0.016) * 12)
                if r.fin and math.abs(r.v - r.cur) < th.max / 100 then r.cur, r.stop = r.v, true end
                if th.speed then a.CurrentSpeed = 0 end
                a[th.write or th.key] = r.cur
            end
        elseif now - r.t > 5 then D.rem[path] = nil end
    end
    if now - D.at < D.EVERY or (P.SpawnAt and now - P.SpawnAt < 4) or (LOCAL_CP >= 0 and LOCAL_CP < 30) then return end
    D.at = now
    local p = pawn()
    local hand = p and (valid(try(function() return p["Extendo Hand L"] end)) or valid(try(function() return p["Extendo Hand R"] end)))
    if not hand and not next(D.act) then return end
    for path, th in pairs(D.THINGS) do
        local r = D.rem[path]
        local a = (hand or D.act[path]) and not (r and not r.stop) and find_actor(path)
        if a then
            local v = try(function() return a[th.key] end)
            local pull = try(function() return a[th.pull] end) == true
            if type(v) == "number" then
                local last = D.sent[path]
                if pull then D.act[path] = now end
                -- (moving on without the hand: the door swings out, a lever let go springs back)
                if D.act[path] and last and math.abs(v - last) > th.max / 200 then D.act[path] = now end
                if D.act[path] then
                    local done = now - D.act[path] > 0.35
                    if done or not last or math.abs(v - last) > th.max / 200 then
                        D.sent[path] = v
                        Coop.send_event("drag", ("%.2f %d %s"):format(v, done and 1 or 0, path))
                    end
                    if done then D.act[path], D.sent[path] = nil, nil end
                end
                if th.brake and try(function() return a.FullyPulled end) == true and P.EndCut.fired then P.EndCut.fired("TrainStopSequence") end
            end
        elseif not hand then D.act[path], D.sent[path] = nil, nil end
    end
end)
function P.Drag.reset() P.Drag.rem, P.Drag.act, P.Drag.sent = {}, {}, {} end
table.insert(P.Handlers.unload, P.Drag.reset)
-- (finale 12-20, bug 24, LIVE with a real pull) Poppy at the end (HUB booth, above): pulling off her spider web runs the web's
-- ActivationHandler = the third train code goes into the bag + RescuePoppySequence. Only the item was shared: the friends' web and code stayed
-- and Poppy never moved. Pulled off here -> every game with the web still there runs the same (its own code item is taken away first: the
-- team's has arrived already).
P.Web = { PATH = "/Game/Levels/Chapter2/Main_Level_Streaming/HUB.HUB:PersistentLevel.BP_PullOffSpiderWeb_2",
    ITEM = "/Game/Levels/Chapter2/Main_Level_Streaming/HUB.HUB:PersistentLevel.BP_Generic3DItemPickup4_2", at = 0, team = false, item = false, seen = false }
Coop.on("web", function(from) if P.CHAPTER == 2 and SYNC_ACT and not P.old_progress(from) then P.Web.team = true end end)
-- (finale 12-22, F3: in the 12-21 game no pull was seen in any log - the web was gone between two looks below - and all three pulled their
-- own web: "poppy at the end isn't synced", the code part 3 times in every bag. The code going into OUR bag is the sure sign: only the
-- web's own handler gives it, when it is pulled off here)
function P.Web.mine()
    local W = P.Web
    if W.team or not SYNC_ACT or LOCAL_CP < 33 or (P.SpawnAt and P.game_time() - P.SpawnAt < 10) then return end
    W.team, W.own = true, true                               -- (own: our web ran its handler already, never again below)
    if Coop.active() then Coop.send_event("web", "1"); log("finale: Poppy freed here (code part 3 into our bag): shared") end
end
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 2 and P.Web.team then Coop.send_to(id, "web", "1") end end)
table.insert(P.Handlers.tick, function(dt, have)
    local W = P.Web
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - W.at < 0.25 then return end
    W.at = now
    if (P.SpawnAt and now - P.SpawnAt < 4) or (LOCAL_CP >= 0 and LOCAL_CP < 33) then return end
    local a = find_actor(W.PATH)
    if not a then W.seen = false; return end
    if try(function() return a.bActorIsBeingDestroyed end) == true then
        if W.seen and not W.team then
            W.team = true
            if Coop.active() then Coop.send_event("web", "1"); log("finale: Poppy's web pulled off here: shared") end
        end
        W.seen = false
        return
    end
    if W.seen and W.team and not W.busy and not W.own then
        W.busy = true
        P.late(function()
            W.busy, W.seen = false, false
            local w, it = find_actor(W.PATH), P.Parts.has(3) and find_actor(W.ITEM) or nil
            if not w or try(function() return w.bActorIsBeingDestroyed end) == true then return end
            -- (second 12-23, bug 37: the web's own part only goes if one really is in our bag - else its handler gives it to us now)
            if it and try(function() return it.bActorIsBeingDestroyed end) == false then it:K2_DestroyActor() end
            local h = try(function() local x = w.ActivationHandler; return x:IsValid() and x or nil end)
            local r = h and call_with(h, "RunAll", "")
            w:K2_DestroyActor()
            log("finale: friend freed Poppy: web gone here too (%s)", tostring(r))
        end, "poppy web")
    end
    W.seen = true
end)
table.insert(P.Handlers.unload, function() P.Web.seen, P.Web.busy, P.Web.own = false, false, false end)      -- (own: a loaded web is a new one)
-- (second 12-23, bug 37 "we collect the 3rd part of the code and in the end nobody has it", REAL 3 windows) after a death / load the game fills the
-- bag by the checkpoint: part 1 from 13 on, part 2 from 19 on, part 3 never before the train (checkpoint 36), and nothing is saved after Poppy's web.
-- The web was gone by then: nobody could get part 3 back. The team remembers the parts it has ("parts"); whoever lacks one gets it again
P.Parts = { at = 0, team = {}, miss = {}, FROM = { 12, 18, 33 } }
function P.Parts.comp() local p = pawn(); return p and try(function() local c = p.PlayerInventoryComponent; return c:IsValid() and c or nil end) end
function P.Parts.has(i, c)
    c = c or P.Parts.comp()
    return c ~= nil and P.inv_has(c, "TrainCodePart" .. i .. "_Inventory_3DItem_C") == true
end
function P.Parts.list() local t = {}; for i = 1, 3 do if P.Parts.team[i] then t[#t + 1] = i end end; return table.concat(t, " ") end
function P.Parts.give(i)
    P.late(function()
        local c = P.Parts.comp()
        if not c or Game.dead or P.Parts.has(i, c) then return end
        local n = "TrainCodePart" .. i .. "_Inventory_3DItem"
        local cls = try(StaticFindObject, "/Game/Assets/Blueprints/3DItems/Inventory/InventoryDefinitions/" .. n .. "." .. n .. "_C")
        if not valid(cls) then log("train code: part %d is missing here, its class is not loaded", i); return end
        replaying = replaying + 1
        local ok, err = pcall(function() c:Collect3DInventoryItem(cls) end)
        replaying = replaying - 1
        log("train code: part %d was missing in our bag: back in (%s)", i, ok and tostring(P.Parts.has(i)) or tostring(err))
    end, "train code part")
end
Coop.on("parts", function(from, rest)
    if P.CHAPTER ~= 2 or not SYNC_ACT or P.old_progress(from) then return end
    for i in tostring(rest):gmatch("[123]") do P.Parts.team[tonumber(i)] = true end
end)
table.insert(P.Handlers.join, function(id) if P.CHAPTER == 2 and next(P.Parts.team) then Coop.send_to(id, "parts", P.Parts.list()) end end)
table.insert(P.Handlers.tick, function(dt, have)
    local T, now = P.Parts, P.game_time()
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead or now - T.at < 1 then return end
    T.at = now
    if not P.SpawnAt or now - P.SpawnAt < 5 or LOCAL_CP < 0 then T.miss = {}; return end
    local c, new = T.comp(), false
    if not c then return end
    for i = 1, 3 do
        if T.has(i, c) then
            T.miss[i] = nil
            if not T.team[i] then T.team[i] = true; new = true end
        elseif T.team[i] and LOCAL_CP >= T.FROM[i] then       -- (the friend's pickup itself is on its way: 3 s)
            T.miss[i] = T.miss[i] or now
            if now - T.miss[i] > 3 then T.miss[i] = now + 5; T.give(i) end
        end
    end
    if new and Coop.active() then Coop.send_event("parts", T.list()) end
end)
table.insert(P.Handlers.unload, function() P.Parts.miss = {} end)
table.insert(P.NewGameReset, function() P.Parts.team, P.Parts.miss = {}, {} end)
table.insert(P.NewGameReset, function() P.Web.team, P.Web.item, P.Web.own = false, false, false end)
-- (finale 12-20, bug 20, LIVE) the gear that comes out of the furnace is made by each game itself (BP_MissingGear_3DItemPickup_C_21474...):
-- its name differs, "picked up" could not be shared by path. The item arrives in every bag (cfn): then our own copy of it goes away too,
-- also one our furnace makes in the next 45 s.
P.GearGone = { till = -1, at = 0, CLS = { MissingGear_Inventory_3DItem_C = "BP_MissingGear_3DItemPickup_C" } }
function P.GearGone.got(args)
    local it = tostring(args or ""):match("([%w_]+)$")
    if it == "TrainCodePart3_Inventory_3DItem_C" then P.Web.item = true end
    if P.GearGone.CLS[it] then P.GearGone.cls, P.GearGone.till, P.GearGone.at = P.GearGone.CLS[it], P.game_time() + 45, 0 end
end
table.insert(P.Handlers.tick, function(dt, have)
    local G = P.GearGone
    local now = P.game_time()
    if now > G.till or now - G.at < 1.5 or not have or P.quiet() or Game.dead then return end
    G.at = now
    P.late(function()
        for _, a in ipairs(try(FindAllOf, G.cls) or {}) do
            if valid(a) and try(function() return a.bActorIsBeingDestroyed end) == false and not tostring(fullpath(a)):find("Default__", 1, true) then
                a:K2_DestroyActor(); log("finale: friend took the gear: ours is gone too")
            end
        end
    end, "gear")
end)
table.insert(P.Handlers.unload, function() P.GearGone.till = -1 end)
table.insert(P.Handlers.unload, P.Fin.reset)
table.insert(P.Handlers.restart, P.Fin.reset)
table.insert(P.NewGameReset, function() P.Fin.team = {}; P.Fin.reset() end)
------------------------------------------------------------------ Chapter 2 finale: shared scene starts (cp24-36)
-- Mommy's appearances and the chase start in trigger boxes of the level scripts; every game only saw its own player
-- walk in. Now the first player's trigger runs the same level event for every friend who is in that section too.
--  P.Scene.FN[level event] = { lo, hi }: checkpoints in which a friend takes part. Triggers that KILL are never listed.
-- Once per life: a friend who has run it already, is dead, loading or past that section is left alone; after a
-- respawn the own trigger box works as always. No ledger: a scene is a moment, it is never replayed into a later load.
P.Scene = { FN = {}, ran = {}, sent = {} }
function P.Scene.on() return P.CHAPTER == 2 and SYNC_ACT end
-- our own trigger fired (from the hook; args = "o:<box> p:" - only when it was really our player who walked in)
function P.Scene.fired(path, fn, args)
    local S = P.Scene
    if not S.on() or not args or args:sub(-2) ~= "p:" then return end
    local key = path .. "|" .. fn
    local first = not S.ran[key]
    S.ran[key] = true
    if replaying > 0 or not first or not Coop.active() or not is_level_placed(path) then return end
    Coop.send_event("scene", path .. " " .. fn .. "|" .. args)
    log("scene %s started here: shared", fn:match("__(.-)_K2Node") or fn)
end
Coop.on("scene", function(from, rest)
    local S = P.Scene
    local path, fn, args = tostring(rest or ""):match("^(%S+) ([^|]+)|(.*)$")
    local sec = fn and S.FN[fn]
    if not sec or not S.on() or #rest > 600 or not is_level_placed(path) or P.old_progress(from) then return end
    if not args:match("^o:%S+ p:$") then return end
    local key = path .. "|" .. fn
    if S.ran[key] or Game.dead or P.quiet() or LOCAL_CP < sec[1] or LOCAL_CP > sec[2] then return end
    if P.replayed_behind and P.replayed_behind(from) then return end   -- (finale 12-22: core B3)
    if not find_actor(path) then return end
    S.ran[key] = true
    P.late(function()
        local a = find_actor(path)
        local r = a and call_with(a, fn, args)
        log("friend started scene %s: started here too (%s)", fn:match("__(.-)_K2Node") or fn, tostring(r))
    end, "scene")
end)
function P.Scene.reset() P.Scene.ran = {} end
table.insert(P.Handlers.unload, P.Scene.reset)
table.insert(P.Handlers.restart, P.Scene.reset)
------------------------------------------------------------------ Chapter 2 finale: end cutscene without friends (cp36)
-- The train's last camera ride: friends' figures stood around in it ("noku was just standing when the train crashed").
-- BP_Train_C blends to the cutscene camera with these functions; while they run, the figures are hidden on this PC
-- (main.lua hide_figures: ends by itself, no engine call, so it is safe from a hook).
P.EndCut = { CLASS = "BP_Train_C", FN = { ["Update Blending To Cutscene Camera"] = 60, ["Final Camera Shake"] = 60 } }
function P.EndCut.fired(fn)
    if not P.hide_figures then return end
    P.hide_figures(P.EndCut.FN[fn])
    if not P.EndCut.said then P.EndCut.said = true; log("end cutscene (%s): friends' figures hidden", fn) end
end
table.insert(P.Handlers.unload, function() P.EndCut.said = nil end)
------------------------------------------------------------------ Chapter 2 finale: shared motion along a path (cp24-36)
-- Mommy on her spline and the train run on a path in every game by themselves: started together they still drift apart.
-- The position on the path goes out with the normal state line (" Y=<object>:<distance>"). The player with the lowest id
-- whose copy is moving leads, the others are eased to that position (big gaps: set at once). Leader dead / gone / not
-- moving = no token = the next one leads. Only copies that are moving here are touched: nothing is started by this.
--  P.Ride.CLS[class] = { read = f(a) -> distance in cm, nil = not moving, write = f(a, distance) }
P.Ride = { CLS = {}, paths = {}, d = {}, lead = {}, gen = -1, find_at = -100, at = 0, EVERY = 0.05, TOL = 25, JUMP = 600, FRESH = 1.0 }
function P.Ride.on() return P.CHAPTER == 2 and SYNC_ACT end
table.insert(P.Handlers.state, function()
    if not P.Ride.on() or Game.dead then return "" end
    local o = ""
    for k, d in pairs(P.Ride.d) do if not (P.TrainGo.ghost and k:find("BP_Train", 1, true)) then o = o .. (" Y=%s:%.0f"):format(k, d) end end
    return o
end)
-- where the leader's copy of k is now (its last two reports give the speed), nil = we lead / nobody else moves it
-- spec.ahead (the train): the copy furthest along leads, whoever it is (a player who boards late starts at 0 and must not pull
-- the others back - LIVE 2026-12-18: the lowest id boarded after a death and dragged the friend's train from 35680 back to 600)
function P.Ride.target(k, now, ahead, back)
    local R, best, bd = P.Ride, nil, nil
    local me = tonumber(Net.myid) or 0
    for id, pl in pairs(Net.players) do
        if id < 900 and (ahead or back or id < me) and pl.state and pl.state_time and now - pl.state_time < R.FRESH
            and pl.state:find(" Y=" .. k .. ":", 1, true) then
            if ahead then
                local _, e = pl.state:find(" Y=" .. k .. ":", 1, true)
                local d = tonumber(pl.state:match("^%-?%d+", e + 1))
                if d and (not bd or d > bd) then best, bd = id, d end
            elseif back then                                  -- (second 12-23: see MommyGoAlongSpline_C)
                local _, e = pl.state:find(" Y=" .. k .. ":", 1, true)
                local d = tonumber(pl.state:match("^%-?%d+", e + 1))
                R.st = R.st or {}                              -- (a copy that stands still for 2 s - his game paused, stuck - holds nobody back)
                local w = R.st[id .. k]
                if d and (not w or math.abs(w.d - d) > 5) then w = { d = d, t = now }; R.st[id .. k] = w end
                if d and now - w.t < 2 and (not bd or d < bd) then best, bd = id, d end
            elseif not best or id < best then best = id end
        end
    end
    if not best then R.lead[k] = nil; return nil end
    local pl = Net.players[best]
    local _, e = pl.state:find(" Y=" .. k .. ":", 1, true)
    local d = tonumber(pl.state:match("^%-?%d+", e + 1))
    if not d or math.abs(d) > 10000000 then return nil end
    local l = R.lead[k]
    if not l or l.id ~= best then l = { id = best, d = d, t = pl.state_time, v = 0 }; R.lead[k] = l
    elseif pl.state_time > l.t then
        local v = (d - l.d) / (pl.state_time - l.t)
        l.v = math.abs(v) < 5000 and l.v + (v - l.v) * 0.4 or 0
        l.d, l.t = d, pl.state_time
    end
    return l.d + l.v * math.min(0.3, now - l.t)
end
table.insert(P.Handlers.tick, function(dt, have)
    local R = P.Ride
    if not R.on() or not have or P.quiet() or next(R.CLS) == nil then if next(R.d) then R.d = {} end; return end
    local now = P.game_time()
    if now - R.at < R.EVERY then return end
    R.at = now
    if Game.dead or (P.SpawnAt and now - P.SpawnAt < 4) then R.d = {}; return end   -- (final 12-18: see P.Swing)
    if R.gen ~= (P.LevelGen or 0) or now - R.find_at > 60 then
        R.gen, R.find_at, R.paths = P.LevelGen or 0, now, {}
        for c, spec in pairs(R.CLS) do
            for _, a in ipairs(try(FindAllOf, c) or {}) do
                local pth = valid(a) and actor_path(a)
                local k = pth and is_level_placed(pth) and pth:match("([%w_%-]+)$")
                if k then R.paths[k] = { pth, spec } end
            end
        end
    end
    R.d = {}
    for k, ps in pairs(R.paths) do
        local a = find_actor(ps[1])
        local d = a and P.ReadGuard.read(ps[2], a, now)
        if type(d) == "number" and d == d then
            R.d[k] = d
            local t = Coop.active() and R.target(k, now, ps[2].ahead, ps[2].back)
            local gap = t and t - d or 0
            if ps[2].ahead and gap < 0 then gap = 0 end          -- (never backwards)
            if ps[2].back and gap > 0 then gap = 0 end           -- (never forward: over somebody who runs further back)
            if math.abs(gap) > R.TOL then
                local nd = math.abs(gap) > R.JUMP and t or d + gap * 0.2
                if pcall(ps[2].write, a, nd) then R.d[k] = nd end
            end
        end
    end
end)
-- the train: Progress = cm along the track while its start sequence runs
P.Ride.CLS.BP_Train_C = { read = function(a) return a.StartSequence == true and a.Progress or nil end,
    write = function(a, d) a.Progress = d end, ahead = true }
function P.Ride.reset() P.Ride.paths, P.Ride.d, P.Ride.lead, P.Ride.gen = {}, {}, {}, -1 end
table.insert(P.Handlers.unload, P.Ride.reset)
table.insert(P.Handlers.restart, P.Ride.reset)
------------------------------------------------------------------ Chapter 2 finale: Mommy for the whole section (finale2)
-- Each of Mommy's runs in the chase (MommyGoAlongSpline_C) starts when the game sets Move = true: by a level trigger box, by
-- her own checks, by a lever. Every game only saw its own player, so every player had to start her himself (bug 15). Now the
-- start is watched as state: Move false -> true here = "momgo <checkpoint> <path>"; a friend in the SAME checkpoint section,
-- alive, near that Mommy, whose copy has not run yet, sets Move = true too (LIVE 2026-12-18: writing Move starts her run with
-- the intro animation). Mommy's peeks (BP_Mommy_Surprise_C, "Activated?") the same way through her trigger box call
-- (LIVE: the call with the friend's own pawn plays the peek). Her kill box and the kill triggers are never shared (LIVE: the
-- kill box call with our pawn killed at once). Once per life; a scene is a moment, nothing is replayed into a later load.
P.MomGo = { CLS = { MommyGoAlongSpline_C = "Move", BP_Mommy_Surprise_C = "Activated?" }, last = {}, ran = {}, paths = nil, gen = -1,
    at = 0, EVERY = 0.2, NEAR = 6000, SURPRISE_FN = "BndEvt__BP_Mommy_Surprise_Box_K2Node_ComponentBoundEvent_1_ComponentBeginOverlapSignature__DelegateSignature" }
function P.MomGo.on() return P.CHAPTER == 2 and SYNC_ACT end
function P.MomGo.near(a)
    local p = pawn()
    local l1 = p and try(function() return p:K2_GetActorLocation() end)
    local l2 = try(function() return a:K2_GetActorLocation() end)
    if not l1 or not l2 then return false end
    local dx, dy, dz = l1.X - l2.X, l1.Y - l2.Y, l1.Z - l2.Z
    return dx * dx + dy * dy + dz * dz < P.MomGo.NEAR * P.MomGo.NEAR
end
table.insert(P.Handlers.tick, function(dt, have)
    local M = P.MomGo
    if not M.on() or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - M.at < M.EVERY then return end
    M.at = now
    if P.SpawnAt and now - P.SpawnAt < 3 then return end      -- (final 12-18: see P.Swing; a start this early was never shared anyway)
    if not M.paths or M.gen ~= (P.LevelGen or 0) then
        M.paths, M.gen = {}, P.LevelGen or 0
        for c, f in pairs(M.CLS) do
            for _, a in ipairs(try(FindAllOf, c) or {}) do
                local pth = valid(a) and actor_path(a)
                if pth and is_level_placed(pth) and not M.paths[pth] then M.paths[pth] = f end
            end
        end
    end
    local settled = not P.SpawnAt or now - P.SpawnAt > 3          -- (a checkpoint load sets its own Mommies)
    for pth, f in pairs(M.paths) do
        local a = find_actor(pth)
        M.rg = M.rg or {}; M.rg[f] = M.rg[f] or { read = function(x) return x[f] end }
        local v = a and P.ReadGuard.read(M.rg[f], a, now)
        if type(v) == "boolean" then
            if v and M.last[pth] == false and settled and not M.ran[pth] then
                M.ran[pth] = true
                if Coop.active() then
                    Coop.send_event("momgo", ("%d %s"):format(LOCAL_CP, pth))
                    log("finale: %s started here: shared", pth:match("([^.]+)$") or pth)
                end
            end
            M.last[pth] = v
        end
    end
end)
Coop.on("momgo", function(from, rest)
    local M = P.MomGo
    local cp, pth = tostring(rest or ""):match("^(%-?%d+) (%S+)$")
    cp = tonumber(cp)
    if not cp or not M.on() or #pth > 300 or not is_level_placed(pth) or P.old_progress(from) then return end
    -- (final 12-18, live: players running together are often one checkpoint apart - W2 39 m from Mommy at cp31, the starter at cp30, got
    -- nothing. One checkpoint apart is enough now; the distance check below still limits it to friends near her)
    if M.ran[pth] or Game.dead or P.quiet() or (cp >= 0 and LOCAL_CP >= 0 and math.abs(cp - LOCAL_CP) > 1) then return end   -- (-1 = not known: distance only)
    if P.replayed_behind and P.replayed_behind(from, cp) then log("finale: %s from a friend replaying a part we are through: not here", pth:match("([^.]+)$") or pth); return end   -- (finale 12-22, F1 / core B3)
    local a = find_actor(pth)
    local f = a and M.paths and M.paths[pth]
    if not f or not M.near(a) then return end
    if f == "Move" and not M.front(a) then M.wait[pth] = P.game_time(); return end
    M.start(pth, f)
end)
-- (second 12-23, REAL 3 windows: the friend in front ran into her box, she started here too - in front of the player who was still on his way to it, and
-- caught him) are we in front of her start, on her path? Not yet: she starts as soon as we are (or when we run into the box ourselves)
-- Only her two runs through the pipes (5, 6: she starts right at the box): the others start far off and come for whoever hides ahead
-- (and her last run, to the grinder: _2 starts at the far end of the corridor when somebody puts his hand on the pad - whoever still stood there
-- was dead 2 s later, REAL)
P.MomGo.wait, P.MomGo.PIPES = {}, { MommyGoAlongSpline5 = 250, MommyGoAlongSpline6 = 250, MommyGoAlongSpline_2 = 2500 }
function P.MomGo.front(a)
    local min = P.MomGo.PIPES[try(function() return a:GetFName():ToString() end) or ""]
    if not min then return true end
    local p = pawn()
    local ok, d, off = pcall(function()
        local sp = a.Spline
        local l = p:K2_GetActorLocation()
        local at = { X = l.X, Y = l.Y, Z = l.Z }
        local k = sp:FindInputKeyClosestToWorldLocation(at)
        local i = math.floor(k)
        local d0, d1 = sp:GetDistanceAlongSplineAtSplinePoint(i), sp:GetDistanceAlongSplineAtSplinePoint(i + 1)
        local q = sp:FindLocationClosestToWorldLocation(at, 1)
        return d0 + math.max(0, d1 - d0) * (k - i), math.sqrt((q.X - l.X) ^ 2 + (q.Y - l.Y) ^ 2 + (q.Z - l.Z) ^ 2)
    end)
    return not ok or (type(d) == "number" and d > min and (off or 0) < 500)      -- (off: still up in the corridor, the pipes run 8 m below)
end
table.insert(P.Handlers.tick, function(dt, have)
    local M, now = P.MomGo, P.game_time()
    if next(M.wait) == nil or not have or P.quiet() or now - (M.wait_at or 0) < 0.2 then return end
    M.wait_at = now
    if Game.dead then M.wait = {}; return end
    for pth, t in pairs(M.wait) do
        local a = find_actor(pth)
        if not a or now - t > 20 or M.ran[pth] then M.wait[pth] = nil
        elseif M.front(a) then M.wait[pth] = nil; M.start(pth, "Move") end
    end
end)
function P.MomGo.start(pth, f)
    local M = P.MomGo
    M.ran[pth] = true
    P.late(function()
        local a2 = find_actor(pth)
        if not a2 or Game.dead then return end
        local r = "already running"
        if f == "Move" then
            if a2.Move ~= true and (try(function() return a2.Progress end) or 0) < 1 and a2["Killed Player"] ~= true then
                r = call_with(a2, "ElectricalInterface", "b:1")          -- (second 12-23: her own start: Move, visible, catch check; only Move was written)
                if a2.Move ~= true then a2.Move = true end
            end
        elseif a2["Activated?"] ~= true then
            local p = pawn()
            local cap = p and try(function() return p.CapsuleComponent end)
            if p and cap then a2[M.SURPRISE_FN](a2, a2.Box, p, cap, 0, false, {}); r = "ok" end
        end
        log("finale: friend started %s: started here too (%s)", pth:match("([^.]+)$") or pth, r)
    end, "mommy")
end
function P.MomGo.reset() P.MomGo.last, P.MomGo.ran, P.MomGo.paths, P.MomGo.wait = {}, {}, nil, {} end
table.insert(P.Handlers.unload, P.MomGo.reset)
table.insert(P.Handlers.restart, P.MomGo.reset)
-- (finale 12-18) bug 25: the lift at the toy (Bunzo box) puzzle. A box that reaches ConveyorPuzzleSuccessDetector "Go To Level" N
-- calls BP_ConveyorControlLift:OnSuccess(N) (1 param, seen in a hook LIVE) - only in the game where the box arrived (the boxes are
-- spawned and pushed in every game by itself), so a friend's lift never got the level ("elevator broken i cant go up"). Now that
-- call goes out ("liftok <path> <N>") and friends run OnSuccess(N) on their lift; the highest level is kept and run again on a
-- freshly loaded lift (death / reload / joined later).
P.FinCall = P.FinCall or {}
P.LiftOk = { team = {}, done = {}, gen = -1 }
P.FinCall.OnSuccess = { cls = "BP_ConveyorControlLift_C", fired = function(ctx, lv)
    if P.CHAPTER ~= 2 or not SYNC_ACT or replaying > 0 then return end
    local a = ctx and try(function() return ctx:get() end)
    local n = lv and tonumber(try(function() return lv:get() end))
    local pth = a and valid(a) and actor_path(a)
    if not (pth and n and n >= 1 and n <= 9 and is_level_placed(pth)) then return end
    local L = P.LiftOk
    if (L.team[pth] or 0) < n then L.team[pth] = n end
    L.done[pth .. "|" .. n] = try(function() return a:GetAddress() end)
    if Coop.active() then Coop.send_event("liftok", ("%s %d"):format(pth, n)); log("finale: lift %s reached level %d here: shared", pth:match("([^.]+)$") or pth, n) end
end }
function P.LiftOk.apply(pth, n)
    local L = P.LiftOk
    local a = find_actor(pth)
    local ad = a and try(function() return a:GetAddress() end)
    if not ad or L.done[pth .. "|" .. n] == ad then return end      -- (review 12-19: per loaded copy - the area can be streamed out and in again)
    L.done[pth .. "|" .. n] = ad
    P.late(function()
        local a2 = find_actor(pth)
        if not a2 then return end
        replaying = replaying + 1
        local ok = pcall(function() a2:OnSuccess(n) end)
        replaying = replaying - 1
        log("finale: friend's lift level %d: unlocked here too (%s)", n, ok and "ok" or "FAILED")
    end, "lift")
end
Coop.on("liftok", function(from, rest)
    local pth, n = tostring(rest or ""):match("^(%S+) (%d)$")
    n = tonumber(n)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not n or #pth > 300 or not is_level_placed(pth) or not pth:find("BP_ConveyorControlLift", 1, true) then return end
    local L = P.LiftOk
    if (L.team[pth] or 0) < n then L.team[pth] = n end
    for k = 1, n do P.LiftOk.apply(pth, k) end
end)
table.insert(P.Handlers.join, function(id)
    if P.CHAPTER ~= 2 or not SYNC_ACT then return end
    for pth, n in pairs(P.LiftOk.team) do Coop.send_to(id, "liftok", ("%s %d"):format(pth, n)) end
end)
table.insert(P.Handlers.tick, function(dt, have)
    local L = P.LiftOk
    if P.CHAPTER ~= 2 or not have or next(L.team) == nil or L.gen == (P.LevelGen or 0) or P.quiet() then return end
    if P.SpawnAt and P.game_time() - P.SpawnAt < 4 then return end
    L.gen = P.LevelGen or 0
    for pth, n in pairs(L.team) do for k = 1, n do P.LiftOk.apply(pth, k) end end
end)
table.insert(P.Handlers.unload, function() P.LiftOk.done, P.LiftOk.gen = {}, -1 end)
table.insert(P.NewGameReset, function() P.LiftOk.team = {} end)
-- (finale 12-18) bug 27: Mommy's first hide-and-seek encounter (cp29-30) is started by trigger boxes of the level
-- (ActivateOnOverlap_C, e.g. ActivateOnOverlap_WhenPlayerLooksAtArrow_2) - only for the player who walked in; every player had
-- to trigger it himself. Watched as state: HasBeenUsed false -> true here = "aoo <cp> <path>"; a friend in the same section,
-- alive and within 40 m of that box, whose box was not used yet: HasBeenUsed + the box's ActivationHandler RunAll (LIVE: the
-- arrow box run this way plays Mommy's reveal in the window at the end of the corridor). Once per life, nothing replayed later.
P.Aoo = { LV = { Mommy_EndingBeginning = true, MEB_ExtendedRevealArea = true }, last = {}, got = {}, paths = nil, gen = -1, at = 0, NEAR = 4000 }
function P.Aoo.at_box(a)
    local p = pawn()
    local l1 = p and try(function() return p:K2_GetActorLocation() end)
    local l2 = try(function() return a:K2_GetActorLocation() end)
    return l1 and l2 and (l1.X - l2.X) ^ 2 + (l1.Y - l2.Y) ^ 2 + (l1.Z - l2.Z) ^ 2 < 1500 * 1500 or false
end
function P.Aoo.lv(pth) local l = tostring(pth):match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel%.") return l and P.Aoo.LV[l] end
table.insert(P.Handlers.tick, function(dt, have)
    local A = P.Aoo
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - A.at < 0.25 or (P.SpawnAt and now - P.SpawnAt < 3) then return end
    A.at = now
    if LOCAL_CP >= 0 and (LOCAL_CP < 27 or LOCAL_CP > 31) then return end
    if not A.paths or A.gen ~= (P.LevelGen or 0) then
        A.paths, A.gen = {}, P.LevelGen or 0
        for _, a in ipairs(try(FindAllOf, "ActivateOnOverlap_C") or {}) do
            local pth = valid(a) and actor_path(a)
            if pth and is_level_placed(pth) and A.lv(pth) then A.paths[#A.paths + 1] = pth end
        end
    end
    for _, pth in ipairs(A.paths) do
        local a = find_actor(pth)
        local v = a and try(function() return a.HasBeenUsed end)
        if type(v) == "boolean" then
            -- (only when our player stands at that box: a checkpoint load sets some of them used a few seconds after the spawn, LIVE)
            if v and A.last[pth] == false and not A.got[pth] and Coop.active() and not (P.SpawnAt and now - P.SpawnAt < 10) and A.at_box(a) then
                A.got[pth] = true
                Coop.send_event("aoo", ("%d %s"):format(LOCAL_CP, pth))
                log("finale: trigger %s used here: shared", pth:match("([^.]+)$") or pth)
            end
            A.last[pth] = v
        end
    end
end)
Coop.on("aoo", function(from, rest)
    local A = P.Aoo
    local cp, pth = tostring(rest or ""):match("^(%-?%d+) (%S+)$")
    cp = tonumber(cp)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not cp or #pth > 300 or not is_level_placed(pth) or not A.lv(pth) or P.old_progress(from) then return end
    if A.got[pth] or Game.dead or P.quiet() or (cp >= 0 and LOCAL_CP >= 0 and math.abs(cp - LOCAL_CP) > 1) then return end
    if P.replayed_behind and P.replayed_behind(from, cp) then return end   -- (finale 12-22: core B3)
    local a = find_actor(pth)
    if not a or try(function() return a.HasBeenUsed end) ~= false then return end
    local p = pawn()
    local l1 = p and try(function() return p:K2_GetActorLocation() end)
    local l2 = try(function() return a:K2_GetActorLocation() end)
    if not l1 or not l2 or (l1.X - l2.X) ^ 2 + (l1.Y - l2.Y) ^ 2 + (l1.Z - l2.Z) ^ 2 > A.NEAR * A.NEAR then return end
    A.got[pth] = true
    P.late(function()
        local a2 = find_actor(pth)
        if not a2 or Game.dead or a2.HasBeenUsed == true then return end
        a2.HasBeenUsed = true
        local h = try(function() local x = a2.ActivationHandler; return x:IsValid() and x or nil end)
        local r = h and call_with(h, "RunAll", "")
        log("finale: friend used trigger %s: run here too (%s)", pth:match("([^.]+)$") or pth, tostring(r))
    end, "trigger")
end)
table.insert(P.Handlers.unload, function() P.Aoo.last, P.Aoo.got, P.Aoo.paths = {}, {}, nil end)
table.insert(P.Handlers.restart, function() P.Aoo.last, P.Aoo.got, P.Aoo.paths = {}, {}, nil end)
-- (finale 12-18) Mommy's boss music: GrindingRoom:BP_MommyDeathSequence_4.FinalBossAudio (Mommy_Boss_Theme) starts with the
-- checkpoint 34/35 loads and only HER death sequence ends it - in the game of the player who killed her. A friend who died / was
-- teleported there kept it to the end of the chapter (bug 31; LIVE: still playing in the train cab of a window that came by F6).
-- It is stopped here when our player stands past the grinding room (stairs / station / train), or in the grinding room once a
-- friend's grinder ran (her death there). Stop() with 0 params (LIVE ok). Looked up by path every 1 s, nothing kept.
P.MomEnd = { PATH = "/Game/Levels/Chapter2/Main_Level_Streaming/GrindingRoom.GrindingRoom:PersistentLevel.BP_MommyDeathSequence_4",
    PAST = { IndustrialStairs = true, HUB = true, TrainBlueprints = true }, at = 0, dead = false, sent = false, last = nil }
table.insert(P.Handlers.tick, function(dt, have)
    local E = P.MomEnd
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - E.at < 1 or (P.SpawnAt and now - P.SpawnAt < 4) then return end
    E.at = now
    if LOCAL_CP >= 0 and LOCAL_CP < 33 then return end
    -- (finale 12-20, bug 22, LIVE) the same theme has a 2nd player: Mommy on her path (MommyGoAlongSpline, PlayMusic) starts Mommy_Boss_Theme on a
    -- sound of the world itself; only her own end / the box before the last door stops it. Past that door (F6, follow, her run cut off) it
    -- went on to the end of the game: stopped here when our room changes to one behind the chase, looked up again every 10 s there.
    local fl0 = floor_pkg()
    if fl0 and (E.PAST[fl0] or fl0 == "GrindingRoom") and (E.fl ~= fl0 or now - (E.th_at or -100) > 10) then
        E.th_at = now
        P.late(function()
            for _, x in ipairs(try(FindAllOf, "AudioComponent") or {}) do
                if valid(x) and P.Tense.NAMES[try(function() local so = x.Sound; return so:IsValid() and so:GetFName():ToString() or "" end) or ""]   -- (no sound set: GetFName on it crashes the game, LIVE)
                    and tostring(fullpath(x)):find("WorldSettings", 1, true) and try(function() return x:IsPlaying() end) == true then
                    x:Stop(); log("finale: Mommy's chase music stopped here (%s)", fl0)
                end
            end
        end, "chase music")
    end
    E.fl = fl0 or E.fl
    if E.miss_gen == (P.LevelGen or 0) and now - (E.miss_at or -100) < 10 then return end   -- (a missing path costs ~4 ms, see P.train_actor)
    local m = find_actor(E.PATH)
    if not m then E.last, E.miss_gen, E.miss_at = nil, P.LevelGen or 0, now; return end
    local g = try(function() return m.AnimBP.ShouldGetCrushed end)       -- (second 12-23: her death; GrinderIsOn is only the pulled lever)
    if g == true and E.last == false and not E.sent and Coop.active() then
        E.sent, E.dead_own = true, true; if not E.dead then Coop.send_event("momdead", "1") end; log("finale: Mommy's grinder ran here: shared")
    end
    E.last = g
    local au = try(function() local a = m.FinalBossAudio; return a:IsValid() and a or nil end)
    if not au or try(function() return au:IsPlaying() end) ~= true then return end
    local fl = floor_pkg()
    if E.dead and not (fl and E.PAST[fl]) then E.dead_at = E.dead_at or now; if now - E.dead_at < 12 then return end end      -- (it fades out with the end that runs here)
    if not (fl and E.PAST[fl]) and not E.dead then return end
    P.late(function()
        local m2 = find_actor(E.PATH)
        local a2 = m2 and try(function() local a = m2.FinalBossAudio; return a:IsValid() and a or nil end)
        if a2 then a2:Stop(); log("finale: Mommy's boss music stopped here (%s)", tostring(fl)) end
    end, "boss music")
end)
Coop.on("momdead", function(from)
    if P.CHAPTER ~= 2 or P.old_progress(from) then return end
    if not P.MomEnd.dead then P.MomEnd.dead = true; log("finale: friend's grinder ran (Mommy's death)") end
    if P.GPad and not P.quiet() then P.GPad.finish(true) end
end)
table.insert(P.Handlers.unload, function() P.MomEnd.last, P.MomEnd.sent, P.MomEnd.dead, P.MomEnd.dead_own, P.MomEnd.dead_at = nil, false, false, nil, nil end)   -- (dead: a reload brings her back, with her music)
table.insert(P.NewGameReset, function() P.MomEnd.dead = false end)
-- (second 12-23, bug 9 + a death loop, REAL 3 windows) Mommy's end, blueprints: the hand pad (LeftHandAccessPad_2) counts 9 s; at 2 s it starts
-- MommyGoAlongSpline_2 far behind us and signals the death sequence (1st signal: boss music), at 9 s it opens the gate and shuts the door
-- behind. The lever is the death sequence's 2nd signal: grinder on. Those signals were shared one by one and run again after every load: at
-- checkpoint 35 Mommy started behind everybody who had just respawned, again and again; the pad itself showed the friends nothing.
-- Now none of them is sent (P.Fin.BLOCK). The pad's count is ("gpad <s>", -1 = let go): a friend in front of Mommy's start lets his own pad
-- count along - everything else follows there by itself. Whoever is behind, dead or comes later gets the finished pad + open gate without
-- Mommy ("gpadq" asks who is through; nobody = the scene starts from the beginning, for all).
P.GPad = { G = "/Game/Levels/Chapter2/Main_Level_Streaming/GrindingRoom.GrindingRoom:PersistentLevel.", at = 0, time = 0, DONE = 9 }
P.Fin.BLOCK["GrindingRoom:MommyGoAlongSpline"], P.Fin.BLOCK["GrindingRoom:BP_MommyDeathSequence"] = true, true
P.Fin.BLOCK["GrindingRoom:BP_WonkyGateThatMakesYouPanic_2"], P.Fin.BLOCK["Mommy_Chase_Redone:MommyGoAlongSpline"] = true, true
function P.GPad.grinder()                                 -- the lever is down here: grinder on, also if the pad's signal never came
    local m = find_actor(P.GPad.G .. "BP_MommyDeathSequence_4")
    for _ = 1, 2 do if m and m.GrinderIsOn ~= true then call_with(m, "ElectricalInterface", "b:1") end end
end
function P.GPad.count(n)                                  -- a friend's hand is on it for n s
    P.late(function()
        local V = P.GPad
        local a, mo = find_actor(V.G .. "LeftHandAccessPad_2"), find_actor(V.G .. "MommyGoAlongSpline_2")
        if not a or Game.dead or a.DoorIsOpen == true or V.own then return end
        replaying = replaying + 1
        pcall(function()
            if n < 0 then if V.time > 0 then a["Power Down"](a); a.Time = 0; V.time = 0 end
            elseif V.time > 0 or (mo and P.MomGo.front(mo)) then      -- (behind her start: only the end of it, see late)
                if V.time == 0 then a:PowerUp(); log("finale: friend's hand is on the pad: ours counts along") end
                if mo and n >= 2 then P.MomGo.ran[V.G .. "MommyGoAlongSpline_2"] = true end      -- (started by our own pad now)
                while a.Time < math.min(n, V.DONE) do a["Track Time"](a) end
                V.time = a.Time
            end
        end)
        replaying = replaying - 1
    end, "hand pad")
end
-- her end is one for the team: whoever reaches the spot starts it ("mombeg": friends in the room too), and once she is crushed ("momdead")
-- nobody is caught by his own copy any more: his plays the same end (music fades, way out opens by the game's own chain)
function P.GPad.finish(crushed)
    P.late(function()
        local V = P.GPad
        local m, mo = find_actor(V.G .. "BP_MommyDeathSequence_4"), find_actor(V.G .. "MommyGoAlongSpline_2")
        if not m or Game.dead or V.beg or m.AnimBP.ShouldGetStuck == true then return end      -- (beg: runs here already, two friends tell us)
        V.beg = true                                       -- (not our own start: not sent)
        if crushed then V.grinder() end
        replaying = replaying + 1
        local ok, e = pcall(function() if mo then mo:K2_DestroyActor() end; m:BeginSequence() end)
        replaying = replaying - 1
        V.wall = P.game_time() + 0.7                       -- (the game walls its player in on the spot, 0.5 s later: in front of us it kept our hand off the lever, REAL)
        log("finale: Mommy's end runs here too (%s, %s)", crushed and "crushed at a friend's" or "a friend is on the spot", ok and "ok" or tostring(e))
    end, "mommy's end")
end
Coop.on("mombeg", function(from)
    if P.CHAPTER ~= 2 or not SYNC_ACT or P.old_progress(from) or P.quiet() or Game.dead then return end
    local p = pawn()
    local l = p and try(function() return p:K2_GetActorLocation() end)
    if l and (l.X + 4312) ^ 2 + (l.Y - 4694) ^ 2 < 1000 * 1000 and l.Y < 5150 and math.abs(l.Z + 400) < 400 then P.GPad.finish(false) end
end)
function P.GPad.open(lever)                               -- the friends are through: pad done, gate open, no Mommy
    P.late(function()
        local V = P.GPad
        local a, g, l = find_actor(V.G .. "LeftHandAccessPad_2"), find_actor(V.G .. "BP_WonkyGateThatMakesYouPanic_2"), find_actor(P.FinMech.GRIND)
        if not a or Game.dead then return end
        if a.DoorIsOpen ~= true and V.time == 0 and not V.own then
            replaying = replaying + 1
            pcall(function() a["Force Complete"](a); if g then g:ElectricalInterface(true) end end)
            replaying = replaying - 1
            log("finale: the friends are through the hand pad: open here too")
        end
        if lever and l and l.PulledState ~= true and l.HasBeenUsed ~= true then P.Lever.apply(P.FinMech.GRIND) end
        if lever == "2" then V.finish(true) end
    end, "hand pad")
end
Coop.on("gpad", function(from, rest)
    local n = tonumber(tostring(rest):match("^%-?%d+$"))
    if P.CHAPTER ~= 2 or not SYNC_ACT or not n or n > 1000 or P.old_progress(from) or P.quiet() or Game.dead then return end
    if n >= P.GPad.DONE then P.GPad.late = P.game_time() + 3 end
    P.GPad.count(n)
end)
Coop.on("gpadq", function(from)
    local a = P.CHAPTER == 2 and SYNC_ACT and not P.quiet() and not Game.dead and LOCAL_CP >= 34 and find_actor(P.GPad.G .. "LeftHandAccessPad_2")
    local l = a and find_actor(P.FinMech.GRIND)
    if a and a.DoorIsOpen == true then Coop.send_to(from, "gpado", P.MomEnd.dead_own and "2" or (l and l.HasBeenUsed == true) and "1" or "0")
    elseif not a and P.MomEnd.dead_own then Coop.send_to(from, "gpado", "2") end          -- (we are past it, the room is unloaded)
end)
Coop.on("gpado", function(from, rest)
    if P.CHAPTER == 2 and SYNC_ACT and not P.old_progress(from) and not P.quiet() then rest = tostring(rest); P.GPad.open((rest == "1" or rest == "2") and rest or false) end
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V, now = P.GPad, P.game_time()
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead or now - V.at < 0.15 or (LOCAL_CP >= 0 and LOCAL_CP < 34) then return end
    V.at = now
    if P.SpawnAt and now - P.SpawnAt < 4 then return end
    local a = find_actor(V.G .. "LeftHandAccessPad_2")
    if not a then V.asked = nil; return end
    if not V.asked then V.asked = true; if Coop.active() then Coop.send_event("gpadq", "1") end end
    local t = tonumber(try(function() return a.Time end)) or 0
    if t ~= V.time then                                    -- (our own hand: its timer counts on, or it was let go)
        V.own = t > 0
        V.time = t
        if Coop.active() and t <= V.DONE then
            Coop.send_event("gpad", tostring(t > 0 and t or -1))
            if t == 1 or t == V.DONE then log("finale: our hand is on the pad (%d s): shared", t) end
        end
    end
    if V.late and now > V.late then
        if now < V.late + 10 then P.GPad.open(false) end        -- (older: we were elsewhere, "gpadq" asked on arrival)
        V.late = nil
    end
    if V.wall and now > V.wall then
        V.wall = now < V.wall + 2 and V.wall or nil         -- (for 2 s: the game's delay counts from its own clock)
        P.late(function() local m = find_actor(V.G .. "BP_MommyDeathSequence_4"); if m then m.KeepPlayerFromMovingBackCollision:SetCollisionEnabled(0) end end, "mommy's end")
    end
    if not V.beg then
        local m = find_actor(V.G .. "BP_MommyDeathSequence_4")
        if m and try(function() return m.AnimBP.ShouldGetStuck end) == true then
            V.beg = true
            if Coop.active() then Coop.send_event("mombeg", "1"); log("finale: Mommy's end started here: shared") end
        end
    end
end)
table.insert(P.Handlers.unload, function() local V = P.GPad; V.time, V.own, V.asked, V.late, V.beg, V.wall = 0, nil, nil, nil, nil, nil end)
-- (second 12-23, "the tense music keeps playing", reported 4 times) every source, read from the blueprints: 1. Mommy_Boss_Theme, started by
-- MommyGoAlongSpline2 / 3_2, faded by themselves at the end of their run; 2. Mommy_Chase_Extended, started by PlaySoundOnActivation_2 when
-- MommyGoAlongSpline4 starts, ended ONLY by our own player walking through TriggerBox3_3 at the end of the chase; 3. FinalBossAudio (above);
-- 4. And_Heart_Breaks_01 (PJ). REAL cause (3 windows): the start of 2 was sent like a switch and run again after EVERY load of the chase
-- level - after a death, at checkpoint 35, for a late joiner - with no Mommy and no way to end it. It is not shared any more (each game's
-- own Mommy starts it, see P.no_share / ledger_add). And whatever the way out (died, F6, followed, never was in it): each music may only
-- play while its own encounter runs here, else it fades out.
P.Tense = { at = 0, L = "/Game/Levels/Chapter2/Mommy_Chase_Redone.Mommy_Chase_Redone:PersistentLevel.PlaySoundOnActivation_2", IDLE = 150,
    NAMES = { Mommy_Boss_Theme = true, Mommy_Chase_Extended = true } }
function P.Tense.sweep(names, why)                       -- (one look at all sounds, ~5 ms: only when one of ours was left behind)
    P.late(function()
        for _, x in ipairs(try(FindAllOf, "AudioComponent") or {}) do
            local n = valid(x) and try(function() local so = x.Sound; return so:IsValid() and so:GetFName():ToString() or "" end)
            if n and names[n] and tostring(fullpath(x)):find("WorldSettings", 1, true) and try(function() return x:IsPlaying() end) == true then
                x:Stop(); log("music: %s stopped (%s)", n, why)
            end
        end
    end, "tense music")
end
table.insert(P.Handlers.tick, function(dt, have)
    local T = P.Tense
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - T.at < 1 or (P.SpawnAt and now - P.SpawnAt < 5) then return end
    T.at = now
    -- 4. PJ's music without his game (locked by us, never faded)
    if P.PJ and P.PJ.obj and LOCAL_CP >= 22 and LOCAL_CP <= 25 then
        local g = P.PJ.obj("ToggleGameController_3")
        local a = g and try(function() local x = g.And_Heart_Breaks_01; return x:IsValid() and x or nil end)
        if a and not P.PJ.run and try(function() return a:IsPlaying() end) == true then
            T.pj = T.pj or now
            if now - T.pj > 10 then T.pj = nil; P.late(function() local g2 = P.PJ.obj("ToggleGameController_3"); if g2 and not P.PJ.run then g2.And_Heart_Breaks_01:Stop(); log("music: PJ's music stopped (his game is over here)") end end, "pj music") end
        else T.pj = nil end
    end
    if LOCAL_CP >= 0 and LOCAL_CP < 29 and not T.boss and not T.chase then return end
    local moving = P.Ride.d or {}
    if moving.MommyGoAlongSpline2 or moving.MommyGoAlongSpline3_2 then T.boss = now end
    for k in pairs(moving) do if k:find("Mommy", 1, true) then T.run_at = now; if k == "MommyGoAlongSpline4" then T.run4 = true end end end
    -- 1. her run is over for 20 s (her own fade takes 15): nothing of it may be left
    if T.boss and now - T.boss > 20 then T.boss = nil; T.sweep({ Mommy_Boss_Theme = true }, "her run is over") end
    -- 2. the chase music
    local a = find_actor(T.L)
    local snd = a and try(function() local x = a["Created Sound"]; return x:IsValid() and x or nil end)
    local on = snd and try(function() return snd:IsPlaying() end) == true
    if not a and T.chase then T.chase = nil; T.sweep(T.NAMES, "the chase is unloaded"); return end   -- (the sound outlives its level)
    if not on then T.chase, T.bad = nil, nil; return end
    T.chase = T.chase or now
    local fl = floor_pkg()
    -- (the game itself lets it play until the last lever of the chase, GarageLever6_2, is pulled - if we had run through TriggerBox3_3)
    local g6 = LOCAL_CP >= 35 and find_actor((T.L:gsub("[^.]+$", "GarageLever6_2")))
    if g6 and try(function() return g6.HasRunAll end) == true then T.g6 = T.g6 or now else T.g6 = nil end
    local why = not T.run4 and "no chase runs here" or T.g6 and now - T.g6 > 7 and "the chase is over" or fl and (P.MomEnd.PAST[fl] or fl == "GrindingRoom") and "we are past the chase"
        or now - (T.run_at or T.chase) > T.IDLE and "Mommy is gone"
    if not why or now - T.chase < 4 then T.bad = nil; return end
    if not T.bad then
        T.bad = now
        P.late(function() local a2 = find_actor(T.L); if a2 then a2:FadeOut(); log("music: chase music fades out (%s)", why) end end, "chase music")
    elseif now - T.bad > 8 then T.bad = nil; T.sweep({ Mommy_Chase_Extended = true }, why) end
end)
table.insert(P.Handlers.unload, function() local T = P.Tense; T.run4, T.run_at, T.boss, T.chase, T.bad, T.pj, T.g6 = nil, nil, nil, nil, nil, nil, nil end)
-- Mommy on her path: moving copies are kept in step through P.Ride (Progress = cm along the spline)
P.Ride.CLS.MommyGoAlongSpline_C = { read = function(a) return a.Move == true and a["Killed Player"] ~= true and a.Progress or nil end,
    -- (second 12-23, REAL 3 windows: her place came from the lowest id, forward too - she was set onto the player who ran last. Now
    -- everybody has the Mommy of the last runner, like PJ: ours only ever goes back)
    write = function(a, d) a.Progress = d end, back = true }
------------------------------------------------------------------ Chapter 2 finale: chase levers / gates / train as state (finale2)
-- Registered in intro's P.Mech once it exists (the table may come later in the file). Review #4 / LIVE 2026-12-18:
--  * GarageLever ForcePullDown only swings the lever (PulledState true, HasRunAll stays false, its targets do not run): the lever's
--    own ActivationHandler is run once after it, when the game did not run it (HasRunAll false).
--  * the four colour-code levers of LeverCodeElectricalGate_2 are NOT a team state (their order is the code; a wrong order puts
--    them back up). The gate's own solved flag (HasRun) is shared instead: friend = HasRun + the gate's ActivationHandler + its
--    levers down. GarageLeverElectricalGate (three colour bits in the hub) the same.
P.FinMech = { CODE = { ["Mommy_Chase_Redone:GarageLever_2"] = true, ["Mommy_Chase_Redone:GarageLever2"] = true,
    ["Mommy_Chase_Redone:GarageLever3"] = true, ["Mommy_Chase_Redone:GarageLever4"] = true } }
function P.FinMech.short(path) local l, o = tostring(path):match("([^.:/]+):PersistentLevel%.([^.]+)$"); return (l or "") .. ":" .. (o or "") end
function P.FinMech.gate_apply(a, path)
    P.late(function()
        local g = find_actor(path)
        if not g or g.HasRun == true then return end
        g.HasRun = true
        local h = try(function() local x = g.ActivationHandler; return x:IsValid() and x or nil end)
        local r = h and call_with(h, "RunAll", "")
        local n = 0
        for k in pairs(path:find("LeverCodeElectricalGate", 1, true) and P.FinMech.CODE or {}) do
            local lv = find_actor((path:gsub("[^.]+$", (k:match(":(.+)$")))))
            if lv and lv.PulledState ~= true and lv.ForcePulledDown ~= true then call_with(lv, "ForcePullDown", ""); n = n + 1 end
        end
        log("finale: friend solved %s: solved here too (%s, %d levers down)", path:match("([^.]+)$") or path, tostring(r), n)
    end, "colour gate")
end
function P.FinMech.add()
    local M = P.Mech
    if P.FinMech.added or not M or type(M.CLS) ~= "table" then return end
    P.FinMech.added = true
    for k in pairs(P.FinMech.CODE) do P.Fin.BLOCK[k] = true end     -- (no old-style ForcePullDown for them: it blocks the lever for good)
    M.CLS.LeverCodeElectricalGate_C = { read = function(a) return a.HasRun == true end, apply = P.FinMech.gate_apply, grace = 2 }
    M.CLS.GarageLeverElectricalGate_C = { read = function(a) return a.HasRun == true end, apply = P.FinMech.gate_apply, grace = 2 }
    M.CLS.BP_ToyScanner_C = { read = function(a) return a.HasToy == true end, apply = P.Scan2.apply }
    -- (second 12-23, REAL 3 windows) the lever that starts the big chase is a moment, no state: after everybody had died it came down by
    -- itself (no Mommy, nobody could start the chase again), and for a friend still far behind it started her + her music. Pulled live only
    local w0 = M.want
    M.want = function(path)
        if not P.FinMech.LIVE[path] then return w0(path) end
        return w0(path) and P.game_time() - (M.heard[path] or -100) < 15 and LOCAL_CP >= 33 and not Game.dead
    end
    local gl = M.CLS.GarageLever_C
    if gl then
        local read0, apply0 = gl.read, gl.apply
        gl.read = function(a)
            if P.FinMech.CODE[P.FinMech.short(actor_path(a) or "")] then return false end
            return read0(a)
        end
        gl.apply = function(a, path)
            apply0(a, path)
            P.late(function()
                local a2 = find_actor(path)
                if not a2 or a2.HasRunAll == true then return end
                local h = try(function() local x = a2.ActivationHandler; return x:IsValid() and x or nil end)
                P.Lever.prereqs(a2)
                if h then a2.HasRunAll = true; call_with(h, "RunAll", "") end
            end, "garage lever effect")
        end
    end
end
-- (second 12-23, bug 7, REAL 3 windows) the Bunzo toy scanner: E with the toy in the bag sets HasToy, takes the toy out of that bag, runs the
-- scan and then its handler unlocks the door beside it (DoorBP3) - only in that player's game; the others had to scan theirs too and stood
-- in front of a locked door. State HasToy: the friends' scanner shows the toy, scans and unlocks its door the same way (its own timeline)
P.Scan2 = { ITEM = "BunzoToyBox_Inventory_3DItem_C" }
function P.Scan2.take(p, item)                                   -- the toy goes out of our bag too (it lies in the scanner)
    local arr = p.PlayerInventoryComponent["3DInventoryItems"]
    local keep, n = {}, tonumber(arr:GetArrayNum()) or 0
    for i = 1, n do local o = arr[i]; if valid(o) and o:GetFName():ToString() ~= (item or P.Scan2.ITEM) then keep[#keep + 1] = o end end
    if #keep == n then return false end
    arr:Empty()
    for i, o in ipairs(keep) do arr[i] = o end
    return true
end
function P.Scan2.apply(a, path)
    P.late(function()
        local a2, p = find_actor(path), pawn()
        if not a2 or not p or a2.HasToy == true then return end
        a2.HasToy = true
        a2.InsertedToy:SetHiddenInGame(false, false)
        a2.ScanTimeline:PlayFromStart()
        local gs, cue, att = StaticFindObject("/Script/Engine.Default__GameplayStatics"), try(StaticFindObject, "/Game/Assets/SFX/Characters/Player/GrabPack/scanner_01.scanner_01"),
            try(StaticFindObject, "/Game/Assets/BlinkBeepAlarmAttenuationLouder.BlinkBeepAlarmAttenuationLouder")
        if valid(cue) and valid(att) then                  -- (like the game's own scan; without its falloff rather silent)
            local l = a2:K2_GetActorLocation()
            pcall(function() gs:PlaySoundAtLocation(p, cue, { X = l.X, Y = l.Y, Z = l.Z }, ROT(0, 0, 0), 1.2, 1.0, 0.8, att, nil, nil) end)
        end
        local ok, r = pcall(P.Scan2.take, p)
        log("finale: friend put the toy into %s: scanned here too (toy out of our bag: %s)", path:match("([^.]+)$") or path, tostring(ok and r))
    end, "toy scanner")
end
P.FinMech.START = "/Game/Levels/Chapter2/Mommy_Chase_Redone.Mommy_Chase_Redone:PersistentLevel.GarageLever5_2"
P.FinMech.GRIND = "/Game/Levels/Chapter2/Main_Level_Streaming/GrindingRoom.GrindingRoom:PersistentLevel.BP_PullLever_2"      -- (see P.GPad)
P.FinMech.LIVE = { [P.FinMech.START] = true, [P.FinMech.GRIND] = true }
table.insert(P.Handlers.unload, function() local M = P.Mech; for k in pairs(P.FinMech.LIVE) do if M and M.team then M.team[k], M.heard[k], M.cp[k] = nil, nil, nil end end end)
table.insert(P.Handlers.tick, function() if not P.FinMech.added and P.CHAPTER == 2 then P.FinMech.add() end end)
-- (finale 12-20, bug 18, LIVE with real hands) the four colour levers: a pull was shared by nobody (no team state, see above, and the call
-- "Pull Down" does not run in a real pull). The real pull: one click on a held lever -> PulledState true, it swings down in 0.8 s and gives
-- the gate its colour; 5 s after the last colour the gate resets all four. Each pull is now sent the moment it starts and the friends' lever
-- runs the game's own "Pull Down" (0 params, LIVE: swing + colour + timer exactly like a hand) - so their gate counts along, resets and opens
-- by itself, also when several players pull the four levers together. A lever that is down already is left alone.
P.CodePull = { at = 0, EVERY = 0.1, last = {}, rem = {} }
Coop.on("gpull", function(from, path)
    path = tostring(path or "")
    if P.CHAPTER ~= 2 or not SYNC_ACT or #path > 300 or not is_level_placed(path) or not P.FinMech.CODE[P.FinMech.short(path)] or P.old_progress(from) then return end
    P.CodePull.rem[path] = P.game_time()
    P.late(function()
        local a = find_actor(path)
        if not a or a.PulledState == true then return end
        call_with(a, "Pull Down", "")                          -- (counts as replayed: its hook must not send a ForcePullDown back)
        log("finale: friend pulled %s: pulled here too", path:match("([^.]+)$") or path)
    end, "colour lever")
end)
table.insert(P.Handlers.tick, function(dt, have)
    local C = P.CodePull
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - C.at < C.EVERY then return end
    C.at = now
    if P.SpawnAt and now - P.SpawnAt < 4 then return end
    for _, ps in ipairs(P.Mech and P.Mech.paths or {}) do
        local path = ps[1]
        if ps[2] == P.Mech.CLS.GarageLever_C and P.FinMech.CODE[P.FinMech.short(path)] then
            local a = find_actor(path)
            local v = a and try(function() return a.PulledState end)
            -- (ForcePulledDown = put down by a checkpoint load / the solved gate, no pull)
            if v == true and C.last[path] == false and now - (C.rem[path] or -100) > 2 and try(function() return a.ForcePulledDown end) ~= true and Coop.active() then
                Coop.send_event("gpull", path); log("finale: %s pulled here: sent", path:match("([^.]+)$") or path)
            end
            C.last[path] = v
        end
    end
end)
table.insert(P.Handlers.unload, function() P.CodePull.last, P.CodePull.rem = {}, {} end)
-- the end train (TrainBlueprints:BP_Train2), chain SEEN LIVE 2026-12-18 (trace hooks, real code + real pulls):
--   code correct -> BP_TrainCode calls TrainGoLever:Activated (0 params: the lever only becomes pullable)
--   lever pulled by the hand (FullyPulled) -> BP_Train:StartTrainSequence (0 params) -> inside it SetBaseMovement + "Attach
--   Player to Train" (0 params: attaches OUR pawn to BP_Train2.Scene where it stands now) -> StartSequence true, Progress
--   runs 0 -> ~35680 cm (~16 s) and stays there while the tunnel (SplineMovesAlongItself) loops; 145 s after the start
--   (game timer) TrainStopLever:SetPrereq -> brake pulled -> BP_Train:TrainStopSequence (0 params; inside it the tunnel
--   slows down / stops) -> ~8 s later "Update Blending To Cutscene Camera" + PlayerCameraAnimation -> "Final Camera Shake"
--   -> ~10 s later the main menu (chapter end).
-- A direct Lua call of StartTrainSequence() (0 args) starts the train AND attaches the local player (LIVE); writing Progress
-- moves the train with the attached player (LIVE).
-- Bug 16: every game ran its own train (the lever's Activated replayed into later loads = old starts, friends floated in
-- front of the train, F6 to a rider found no floor). Now: StartSequence false -> true here = "trgo <path> <x y z>" (our
-- place in the cab, relative to the train); Progress is kept in step by P.Ride. Who comes along: see P.TrainGo.watch. The brake:
-- TrainStopSequence here = "trstop" -> friends on the train run TrainStopSequence too (one ending for all). F6 to a rider = boarding.
P.Fin.BLOCK["TrainBlueprints:TrainGoLever"] = true
-- REL = a place in the cab relative to the train's Scene component (only valid while the train runs: at rest the Scene sits
-- at the world origin, LIVE); REST = a place in the cab in world space while the train stands at the station (the level
-- puts it at the same spot in every game: actor 823 2795 219, cab floor ~552). The 2nd / 3rd player stand 55 cm aside.
P.TrainGo = { last = nil, ran = false, at = 0, REL = { 41.9, 232.5, 428.5 }, REST = { 1040, 2700, 640 }, SPREAD = { [0] = 0, 55, -55 },
    stop_sent = false, PATH = "/Game/Levels/Chapter2/Main_Level_Streaming/TrainBlueprints.TrainBlueprints:PersistentLevel.BP_Train2" }
-- (looked up by path every time, never kept: FindFirstOf while the area streamed out crashed a test window twice)
-- (final 12-18, measured live: while its area is not loaded, StaticFindObject of this path costs ~4 ms - 4 times a second that was
-- 0.3-0.45 ms/frame at checkpoints 26-33 and a hitch every 0.25 s. Not found: looked up again only after an area change or 10 s)
function P.train_actor()
    local T = P.TrainGo
    local now = P.game_time()
    if T.miss_gen == (P.LevelGen or 0) and now - (T.miss_at or -100) < 10 then return nil end
    local tr = find_actor(T.PATH)
    if tr then T.miss_gen = nil; return tr, T.PATH end
    T.miss_gen, T.miss_at = P.LevelGen or 0, now
end
-- are we riding (our pawn hangs on our train)?
function P.TrainGo.aboard(tr)
    local p = pawn()
    local par = p and try(function() return p:GetAttachParentActor() end)
    return valid(par) and valid(tr) and par:GetAddress() == tr:GetAddress()
end
-- (ch2 12-23, wanted by the user: nobody is teleported into the train any more) A friend's train runs = his state line has " Y=BP_Train".
-- Standing in our cab: our own start, attached where we stand. Anywhere else: our train leaves empty ("ghost": only its own tick runs,
-- StartTrainSequence would attach our pawn and its once-only steps are still needed), a popup says F6. Nobody rides any more (menu, left):
-- the train is put back to the station, code and lever as they were, so he can start it for his own ending.
P.TrainGo.CAB = { 880, 1420, 2560, 2900, 622, 780 }            -- (inside of the cab while it stands at the station, LIVE; not the step in front of its door)
function P.TrainGo.rider(now)
    for id, pl in pairs(Net.players) do
        if id < 900 and pl.state and pl.state_time and now - pl.state_time < 5 and pl.state:find(" Y=BP_Train", 1, true) and not P.old_progress(id) then return id end
    end
end
function P.TrainGo.near(b, m)
    local p = pawn()
    local l = p and try(function() return p:K2_GetActorLocation() end)
    return l and l.X > b[1] - m and l.X < b[2] + m and l.Y > b[3] - m and l.Y < b[4] + m and l.Z > b[5] - m and l.Z < b[6] + m
end
function P.TrainGo.leave(tr)                                   -- away without us
    local T, m = P.TrainGo, tr.SplineMovesAlongItself
    local l, r = m:K2_GetActorLocation(), ROTIN(m:K2_GetActorRotation())
    T.home = { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, tonumber(m.Progress) or 0, tonumber(tr.LookAheadMod) or 0, door = {} }
    for _, n in ipairs({ "LeftDoorPivot", "RightDoorPivot" }) do local q = tr[n].RelativeRotation; T.home.door[n] = ROT(q.Pitch, q.Yaw, q.Roll) end      -- (the ride shuts them, the pads open them once)
    for _, n in ipairs({ "ExtendoTwoHandActivation2", "ExtendoTwoHandActivation_2" }) do      -- (parts the game hangs on the train at the start)
        local a = find_actor((T.PATH:gsub("[^.]+$", n)))
        if a then a:K2_AttachToComponent(tr["Main Train"], FName("None"), 1, 1, 1, true) end
    end
    tr.CanWormhole = false                                     -- (its jump works once: kept for a real ride; the place comes from the friend)
    T.ghost = true
    tr.StartSequence = true
    log("finale: a friend's train runs: ours left without us")
end
function P.TrainGo.back(tr)                                    -- at the station again
    local T, m, h = P.TrainGo, tr.SplineMovesAlongItself, P.TrainGo.home
    tr.StartSequence = false
    tr.Progress, tr["Full Speed Alpha"], tr.TransitionToMovingSplineAlpha, tr.CanWormhole = 0, 0, 0, true
    if h then
        m.Progress, tr.LookAheadMod = h[7], h[8]
        m:K2_SetActorLocationAndRotation({ X = h[1], Y = h[2], Z = h[3] }, ROT(h[4], h[5], h[6]), false, POUT(), true)
        for n, q in pairs(h.door) do tr[n]:K2_SetRelativeRotation(q, false, POUT(), true) end
    end
    tr:SetLocation(tr["Original Position Offset"], true)
    for _, n in ipairs({ "TrainGoLever2", "TrainStopLever2" }) do
        local g = find_actor((T.PATH:gsub("[^.]+$", n)))
        if g then g.Wobble = 0 end
    end
    for k in pairs(P.Ride.d) do if k:find("BP_Train", 1, true) then P.Ride.d[k] = nil end end      -- (else our next state line says we ride)
    T.ghost, T.home = nil, nil
    log("finale: nobody rides any more: our train stands at the station again")
end
function P.TrainGo.watch(now, tr)
    local T = P.TrainGo
    local id = T.rider(now)
    if tr and T.ghost and tr.StartSequence ~= true then T.ghost, T.home = nil, nil end      -- (its area was loaded again)
    if id then
        T.rid, T.gone = id, nil
        if P.Board or (tr and (T.aboard(tr) or (tr.StartSequence == true and not T.ghost))) then return end
        if tr and not T.ghost and not T.busy then
            T.busy = true
            P.late(function()
                T.busy = nil
                local t2 = P.train_actor()
                if not t2 or Game.dead or P.Board or t2.StartSequence == true then return end
                if T.near(T.CAB, 0) then
                    T.ran = true                               -- (not a new start to share)
                    t2:StartTrainSequence()
                    log("finale: friend started the train, we stand in the cab: riding along (%s)", T.aboard(t2) and "attached" or "NOT attached")
                else T.leave(t2) end
            end, "train")
            return
        end
        local what = T.stop_due and "stop" or "go"
        if T.told ~= what and T.told ~= "stop" then
            T.told = what
            local name = Net.players[id].name or "Your friend"
            if P.popup then pcall(P.popup, what == "go" and "Your friend started the train - press F6 to get on"
                or "Your friend pulled the brake - press F6 now to see the ending together") end
            log("finale: %s rides, we do not (%s): told about F6", name, what)
        end
    elseif T.rid then
        T.gone = T.gone or now
        if now - T.gone < 4 or P.Board then return end
        if T.ghost and tr then
            if T.busy or T.near({ 650, 1500, 2480, 2980, 300, 900 }, 0) then return end      -- (not onto our head)
            T.busy = true
            P.late(function() T.busy = nil; local t2 = P.train_actor(); if t2 and T.ghost and not Game.dead then T.back(t2) end end, "train")
            return
        end
        if T.told and not (tr and (T.aboard(tr) or tr.StartSequence == true)) and (tr or LOCAL_CP >= 33) and P.popup then
            pcall(P.popup, "Your friends are gone - the train is back at the station, start it for your own ending")
        end
        T.rid, T.gone, T.told, T.stop_due = nil, nil, nil, nil
    end
end
table.insert(P.Handlers.tick, function(dt, have)
    local T = P.TrainGo
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    if now - T.at < 0.25 then return end
    T.at = now
    if P.SpawnAt and now - P.SpawnAt < 3 then return end      -- (final 12-18: see P.Swing; the start check waits 3 s anyway)
    local tr, pth = P.train_actor()
    T.watch(now, tr)
    local v = tr and try(function() return tr.StartSequence end)
    if v == true and T.ghost then v = false end
    if type(v) ~= "boolean" then T.last = nil; return end
    local due = T.stop_due
    if due and now - due.t > 90 then T.stop_due = nil
    elseif due and v and not T.stop_sent and not P.Board and T.aboard(tr) then
        due.at = due.at or now
        if now - due.at > 2 then
            T.stop_due, T.stop_sent = nil, true
            P.late(function() local t2 = P.train_actor(); if t2 and t2.StartSequence == true then t2:TrainStopSequence(); log("finale: friend pulled the brake: ending here too (after boarding)") end end, "train")
        end
    end
    if v and T.last == false and not T.ran and (not P.SpawnAt or now - P.SpawnAt > 3) then
        T.ran = true
        local p = pawn()
        local r = T.aboard(tr) and try(function() return p.RootComponent.RelativeLocation end)
        local w = r and try(function() return p:K2_GetActorLocation() end)
        local rel = (r and w) and ("%.0f %.0f %.0f %.0f %.0f %.0f"):format(r.X, r.Y, r.Z, w.X, w.Y, w.Z) or ""
        if Coop.active() then Coop.send_event("trgo", pth .. " " .. rel); log("finale: train started here: shared (%s)", rel) end
    end
    T.last = v
end)
-- (core 12-20, "walk animation in the train": the friends worked out our speed from our place in the world = the train's speed. On the
-- train " W=<cm/s>" = how fast we walk inside the cab)
table.insert(P.Handlers.state, function()
    local T, L = P.TrainGo, nil
    if P.CHAPTER ~= 2 or T.last ~= true or Game.dead then return "" end
    if T.wk and P.game_time() - T.wk.t < 0.15 then return (" W=%.0f"):format(T.wk.v) end
    local tr = P.train_actor()
    if not (tr and T.aboard(tr)) then T.wk = nil; return "" end
    local r, now = try(function() local q = pawn().RootComponent.RelativeLocation; return { q.X, q.Y } end), P.game_time()
    L = T.wk
    if not r then return " W=0" end
    if not L then T.wk = { x = r[1], y = r[2], t = now, v = 0 }; return " W=0" end
    local v = math.sqrt((r[1] - L.x) ^ 2 + (r[2] - L.y) ^ 2) / math.max(0.05, now - L.t)
    L.x, L.y, L.t, L.v = r[1], r[2], now, v > 25 and v < 900 and v or 0
    return (" W=%.0f"):format(L.v)
end)
-- boarding: load the train area if needed (same loader as F6), put the pawn into the cab of our train, start/attach it
P.Board = nil
function P.board_start(id, rel, why)
    if P.CHAPTER ~= 2 or Game.dead or P.Board then return false end
    P.Board = { id = id, rel = rel, t0 = P.game_time(), why = why or "", rest = P.TrainGo.rest_from }
    log("finale: boarding the train (%s)", P.Board.why)
    return true
end
-- the areas level_prep loaded for boarding are "for a friend" and were released 10 s later ("nobody needs it", LIVE): the train's
-- own area becomes ours (like walking in), the others (hub, stairs) may go
function P.TrainGo.keep_area()
    for n, s in pairs(Slots) do
        local ls = Ours[n] and P.sobj(s)
        local pkg = ls and try(function() return ls:GetWorldAssetPackageFName():ToString() end) or ""
        if pkg:find("TrainBlueprints", 1, true) then s.want = true; Ours[n] = nil; log("finale: keeping %s (train) loaded", n) end
    end
end
-- (world 12-23, bug 4 "spawned in the wall in the train, could not move at all") The 2nd / 3rd boarder was put 55 cm left / right of the
-- starter's spot, looked at by nobody: with the starter next to a wall that is inside the wall. Now beside him where our body really
-- fits (the same search as F6, Game.tpx), every boarder looking in another direction first. false = search not possible
function P.TrainGo.beside(p, x, y, z, k)
    local X = Game.tpx
    if not (X and X.find and X.go) then return false end
    local st = { x = x, y = y, z = z, yaw = k * 120, flags = 0 }
    local ok, sp = pcall(X.find, st)
    if not (ok and sp and sp.fits) then log("train: no free spot found beside %.0f %.0f %.0f (%s)", x, y, z, ok and "no room" or tostring(sp)); return false end
    local ok2, e = pcall(X.go, p, sp, st)
    if not ok2 then log("train: %s", tostring(e)); return false end
    X.own_at = P.game_time()                                    -- (friends' solid bodies let us out, see Cab.solid)
    return true
end
function P.TrainGo.place(tr, rel, rest)
    -- slot of this player in the cab: the starter's spot, the others 55 cm to either side (Scene-local Y)
    local me = tonumber(Net.myid) or 0
    local k = 0
    for id in pairs(Net.players) do if id < 900 and id < me then k = k + 1 end end
    local side = P.TrainGo.SPREAD[k % 3] or 0
    local rx, ry, rz = rel[1], rel[2] + side, rel[3]
    local p = pawn()
    if not p then return "no pawn" end
    if Game.mv and Game.mv.free then pcall(Game.mv.free, p) end
    if tr.StartSequence ~= true then
        -- standing at the station: the starter's spot (or the known cab spot), then the game's own start = attached here
        local r0 = rest or P.TrainGo.REST
        local w = { X = r0[1], Y = r0[2] + side, Z = r0[3] }
        if Game.mv and Game.mv.floor_z and not Game.mv.floor_z(w.X, w.Y, w.Z + 50, 400) then return "no cab floor at " .. ("%.0f %.0f %.0f"):format(w.X, w.Y, w.Z) end
        if not P.TrainGo.beside(p, r0[1], r0[2], r0[3], k) then p:K2_SetActorLocation(w, false, POUT(), true) end
        pcall(function() p.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
        P.TrainGo.ran = true                                   -- (our own start below is not a new start to share)
        tr:StartTrainSequence()
        return P.TrainGo.aboard(tr) and "started here, attached" or "started here, NOT attached"
    end
    -- already running here: attach and put us into the cab. Left without us (ghost): the game's own start now, from where the train is
    if P.TrainGo.ghost then
        P.TrainGo.ghost, P.TrainGo.home, P.TrainGo.ran = nil, nil, true
        if tr.Progress < tr.WormholeEntrancePoint - tr["Original Position Offset"] then tr.CanWormhole = true end
        tr.StartSequence = false
        tr:StartTrainSequence()
    else tr["Attach Player to Train"](tr) end
    if not P.TrainGo.aboard(tr) then p:K2_AttachToComponent(tr.Scene, FName("None"), 1, 1, 1, false) end      -- (the game's own attaches only once)
    p.RootComponent:K2_SetRelativeLocation({ X = rx, Y = rel[2], Z = rz }, false, POUT(), true)
    local w = p:K2_GetActorLocation()
    if not P.TrainGo.beside(p, w.X, w.Y, w.Z, k) then p.RootComponent:K2_SetRelativeLocation({ X = rx, Y = ry, Z = rz }, false, POUT(), true) end
    pcall(function() p.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
    return "attached"
end
table.insert(P.Handlers.tick, function(dt, have)
    local B = P.Board
    if not B then return end
    local now = P.game_time()
    if P.CHAPTER ~= 2 or Game.dead or now - B.t0 > 25 then
        if not Game.dead and P.CHAPTER == 2 then log("finale: boarding gave up (train area not ready)") end
        P.Board = nil; return
    end
    if not have or B.busy then return end
    local tr = P.train_actor()
    if not tr then
        if P.level_prep and Net.players[B.id] and now - (B.prep_at or -9) > 0.5 then B.prep_at = now; pcall(P.level_prep, B.id); P.TrainGo.keep_area() end
        return
    end
    if P.TrainGo.aboard(tr) then log("finale: boarding: already on the train"); P.Board = nil; return end
    -- a train area that has just loaded: give it 2 s (its parts are placed by its own tick)
    B.ready_at = B.ready_at or now
    if not B.kept then B.kept = true; P.TrainGo.keep_area() end
    if (P.quiet() and now - B.ready_at < 6) or now - B.ready_at < 2 then return end
    B.busy = true
    P.late(function()
        local t2 = P.train_actor()
        if not t2 or Game.dead then P.Board = nil; return end
        local ok, r = pcall(P.TrainGo.place, t2, B.rel or P.TrainGo.REL, B.rest)
        log("finale: boarding: %s", ok and tostring(r) or ("failed " .. tostring(r)))
        P.Board = nil
    end, "train")
end)
Coop.on("trgo", function(from, rest)
    local T = P.TrainGo
    local pth, nums = tostring(rest or ""):match("^(%S+)%s*(.*)$")
    if P.CHAPTER ~= 2 or not SYNC_ACT or not pth or #pth > 300 or not is_level_placed(pth) or P.old_progress(from) then return end
    local v = {}
    for n in tostring(nums):gmatch("%-?[%d.]+") do v[#v + 1] = tonumber(n) end
    T.rel_from = #v >= 3 and { v[1], v[2], v[3] } or nil
    -- (the starter's world spot is used only when it is really in the cab: near the known spot)
    T.rest_from = (#v >= 6 and math.abs(v[4] - T.REST[1]) + math.abs(v[5] - T.REST[2]) < 400) and { v[4], v[5], v[6] + 10 } or nil
    T.at = 0                                                   -- (T.watch looks at once: riding along / leaving empty / popup)
end)
-- the brake: one pull ends the ride for everybody (hooked through P.EndCut, see on_local_call)
P.EndCut.FN.TrainStopSequence = 0
P.TrainGo.endcut_prev = P.EndCut.fired
function P.EndCut.fired(fn)
    if fn ~= "TrainStopSequence" then return P.TrainGo.endcut_prev(fn) end
    if P.TrainGo.stop_sent or not Coop.active() then return end
    P.TrainGo.stop_sent = true
    local _, pth = P.train_actor()
    if pth then Coop.send_event("trstop", pth); log("finale: brake pulled here: shared") end
end
Coop.on("trstop", function(from, pth)
    pth = tostring(pth or "")
    if P.CHAPTER ~= 2 or not SYNC_ACT or P.TrainGo.stop_sent or #pth > 300 or not is_level_placed(pth) then return end
    local tr = P.train_actor()
    if not tr or tr.StartSequence ~= true or Game.dead or not P.TrainGo.aboard(tr) then
        -- (second 12-23, bug 10: whoever was not riding at that moment - boarding, fallen off, put beside the train - never got the ending)
        P.TrainGo.stop_due = { t = P.game_time(), pth = pth, from = from }
        log("finale: friend pulled the brake, we are not riding: F6 gets on, then it ends here too")
        return
    end
    P.TrainGo.stop_sent = true
    P.late(function()
        local t2 = P.train_actor()
        if not t2 or t2.StartSequence ~= true then return end
        t2:TrainStopSequence()
        log("finale: friend pulled the brake: ending here too")
    end, "train")
end)
function P.TrainGo.reset()
    local T = P.TrainGo
    T.last, T.ran, T.stop_sent, P.Board = nil, false, false, nil
    T.ghost, T.home, T.busy, T.rid, T.gone, T.told = nil, nil, nil, nil, nil, nil
end      -- (not stop_due: he may be dead right then)
table.insert(P.Handlers.unload, P.TrainGo.reset)
-- (second 12-23, bug 36 "there is another thing to pull up there") the blue handle at the cab's ceiling (ChooChooTrainPull_2) is the train's
-- whistle: each frame of a pull runs "On Pulling" (the first one plays the whistle), letting go "On Detached" (springs back). Nothing of it was
-- shared but the handle's place, and that only until the friend had pulled it himself. Now "choo 1" while a hand pulls, "choo 0" when it lets
-- go: the friends' handle runs the game's own two functions = whistle + handle. Several hands: down as long as one of them pulls
P.Choo = { rem = {}, heard = {}, n = 0, own_t = -100, own = false, sent_at = -100, PATH = P.TrainGo.PATH:gsub("[^.]+$", "ChooChooTrainPull_2"),
    CL = "/Game/Assets/Blueprints/CH2_TrainSequence/ChooChooTrainPull.ChooChooTrainPull_C:",
    PULL = "BndEvt__ChooChooTrainPull_ExtendoGrab_Component_K2Node_ComponentBoundEvent_0_On Pulling__DelegateSignature",
    OFF = "BndEvt__ChooChooTrainPull_ExtendoGrab_Component_K2Node_ComponentBoundEvent_1_On Detached__DelegateSignature" }
function P.Choo.run(fn, fn2)                               -- its own functions, not ours to send
    P.late(function()
        local a = find_actor(P.Choo.PATH)
        if not a then return end
        replaying = replaying + 1
        local ok, err = pcall(function() a[P.Choo[fn]](a); if fn2 then a[P.Choo[fn2]](a) end end)
        replaying = replaying - 1
        if not ok then log("whistle: %s", tostring(err)) end
    end, "whistle")
end
table.insert(P.Handlers.unload, function() P.Choo.since = nil end)
Coop.on("choo", function(from, rest)
    if P.CHAPTER ~= 2 or not SYNC_ACT then return end
    local n = tostring(rest):match("^1 (%d+)$")
    if n and P.Choo.heard[from] ~= n then                    -- (a new pull: heard for 0.2 s at least - a short one is over in the same packet)
        P.Choo.heard[from], P.Choo.hold = n, P.game_time() + 0.2
        if P.Choo.on then P.Choo.again = true end
    end
    P.Choo.rem[from] = n and P.game_time() or nil
end)
table.insert(P.Handlers.tick, function(dt, have)
    local C, now = P.Choo, P.game_time()
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or not Coop.active() then return end
    if not C.hooked then
        if now - (C.look or -100) < 2 then return end
        C.look = now
        if not P.train_actor() or not find_actor(C.PATH) then C.since = nil; return end
        -- (12-30, REAL: tried right after a load the function has no code yet, the error even skips pcall - and it was never tried again: that
        -- player's whistle stayed silent for the others. Now the train has to be there for 10 s, three tries, counted before the call)
        C.since = C.since or now
        if now - C.since < 10 then return end
        C.since, C.tries = now, (C.tries or 0) + 1
        C.hooked = C.tries > 3
        if C.hooked then log("train whistle: FAILED"); return end
        local ok, id = pcall(function()
            return RegisterHook(C.CL .. C.PULL, function() if replaying == 0 then P.Choo.own_t = P.game_time() end end)
                and RegisterHook(C.CL .. C.OFF, function() if replaying == 0 then P.Choo.own_t = -100 end end)
        end)
        if ok and id then C.hooked = true; log("train whistle: hooked") end
        return
    end
    local own = now - C.own_t < 0.25 and not Game.dead
    if own ~= C.own or (own and now - C.sent_at > 0.5) then
        if own and not C.own then C.n = C.n + 1; log("train whistle: pulled here: shared") end
        C.own, C.sent_at = own, now
        Coop.send_event("choo", own and ("1 " .. C.n) or "0")
    end
    local on = now < (C.hold or -100)
    for id, t in pairs(C.rem) do if Net.players[id] and now - t < 1.5 then on = true else C.rem[id] = nil end end
    if not on and not C.on then return end
    local a = find_actor(C.PATH)
    if not a then C.on = false; return end
    if on and not C.on then C.on = true; if not own then C.run("PULL"); log("train whistle: a friend pulls it") end
    elseif not on then C.on = false; if not own then C.run("OFF") end; return end
    if C.again then C.again = nil; if not own then C.run("OFF", "PULL") end end
    if not own then
        if a.Pulling ~= true and now - (C.up_at or -100) > 0.3 then C.up_at = now; if C.was_own then a.Pulling = true end end      -- (we let go, he still pulls)
        local al = tonumber(a["Pulling Alpha"]) or 0
        a["Pulling Alpha"] = al + (1 - al) * math.min(1, (dt or 0.016) * 3)      -- (the game's own speed)
    end
    C.was_own = own
end)
table.insert(P.Handlers.unload, function() local C = P.Choo; C.rem, C.own_t, C.own, C.on, C.was_own, C.hold, C.again = {}, -100, false, false, false, nil, nil end)
-- (second 12-23, bug 36) the ride's own clock: lights, shaking, the sign and the free brake come at fixed times after the start (AccelerationTimeline;
-- brake 145 s), and every game counted from its OWN start: whoever boarded later had all of it later, his brake stayed locked. Whoever has just
-- started asks ("trq"), the riders answer with their time + brake ("trt"); the first free brake frees everybody's. Only ever forward.
-- The start lever stands down in a train that runs (the friends' own one was never pulled)
P.TrainT = { at = 0 }
function P.TrainT.say(to)
    local tr = P.train_actor()
    if not tr or tr.StartSequence ~= true or not P.TrainGo.aboard(tr) then return end
    local b = find_actor((P.TrainGo.PATH:gsub("[^.]+$", "TrainStopLever2")))
    local m = ("%.2f %d"):format(tonumber(try(function() return tr.AccelerationTimeline:GetPlaybackPosition() end)) or 0, b and b.Prereq == true and 1 or 0)
    if to then Coop.send_to(to, "trt", m) else Coop.send_event("trt", m) end
end
Coop.on("trq", function(from) if P.CHAPTER == 2 and SYNC_ACT and not P.quiet() and not Game.dead then P.TrainT.say(from) end end)
Coop.on("trt", function(from, rest)
    local t, f = tostring(rest or ""):match("^([%d.]+) ([01])$")
    t = tonumber(t)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not t or t > 400 or P.quiet() or Game.dead or P.old_progress(from) then return end
    P.late(function()
        local tr = P.train_actor()
        if not tr or tr.StartSequence ~= true or P.TrainGo.stop_sent or P.TrainGo.ghost then return end
        local me = tonumber(tr.AccelerationTimeline:GetPlaybackPosition()) or 0
        if t > me + 0.4 then tr.AccelerationTimeline:SetPlaybackPosition(t, false, false); log("train: ride time %.1f s -> %.1f s like the friends'", me, t) end
        local b = f == "1" and find_actor((P.TrainGo.PATH:gsub("[^.]+$", "TrainStopLever2")))
        if b and b.Prereq ~= true then b:SetPrereq(); log("train: a friend's brake is free: ours too") end
    end, "train time")
end)
table.insert(P.Handlers.tick, function(dt, have)
    local T, now = P.TrainT, P.game_time()
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or Game.dead or now - T.at < 0.5 then return end
    T.at = now
    if P.TrainGo.last ~= true or not Coop.active() then T.asked, T.free = nil, nil; return end
    if not T.asked then T.asked = now; Coop.send_event("trq", "1") end
    local b = find_actor((P.TrainGo.PATH:gsub("[^.]+$", "TrainStopLever2")))
    if b and b.Prereq == true and not T.free then T.free = true; T.say() end
    local gp = P.TrainGo.PATH:gsub("[^.]+$", "TrainGoLever2")
    local g, r = find_actor(gp), P.Drag.rem[gp]
    if g and g.FullyPulled ~= true and g.IsPulling ~= true and not (r and not r.stop) and (tonumber(g.Wobble) or 0) < 0.9 then g.Wobble = 1 end
end)
table.insert(P.Handlers.unload, function() P.TrainT.asked, P.TrainT.free = nil, nil end)
table.insert(P.Handlers.restart, P.TrainGo.reset)
-- F6 / follow (main.lua teleport_to_friend asks here): never into a chase section we have passed already (it loads that section
-- fresh, with its Mommy: 18:20:27 -> dead 18:20:38); a friend on the moving train = board our own train next to them
P.CHASE_CPS = { 29, 35 }
P.tp_refuse = function(id, fcp)
    if P.CHAPTER ~= 2 then return nil end
    local pl = Net.players[id]
    local name = pl and pl.name or ("player " .. tostring(id))
    local st = pl and pl.state or ""
    local k = st:match(" Y=(BP_Train[%w_]*):")
    if k then
        -- (LIVE 12-24) his last word was "on the train", but he is in the main menu / gone (same 5 s as TrainGo.rider)
        if P.game_time() - (pl.state_time or -100) >= 5 then return ("%s does not answer (main menu?) - press F6 again"):format(name) end
        local tr = P.train_actor()
        if tr and P.TrainGo.aboard(tr) then return ("You are on the train with %s already"):format(name) end
        if P.board_start(id, P.TrainGo.rel_from, "F6 to " .. name) then return ("Getting on the train with %s..."):format(name) end
        return ("%s is on the train - boarding..."):format(name)
    end
    if fcp and fcp < LOCAL_CP and fcp >= P.CHASE_CPS[1] and fcp <= P.CHASE_CPS[2] then
        -- (core 12-22, C4: noku 17:45 "teleport refused" x2, nobody knew what to do - the friend behind is told to come here)
        if pl and Coop.active() and P.game_time() - (pl.refuse_said or -100) > 10 then
            pl.refuse_said = P.game_time()
            Coop.send_to(id, "ping_popup", ("is further (checkpoint %d) and cannot go back into the chase - press F6 to come along"):format(LOCAL_CP))
        end
        return ("%s is still in the Mommy chase you already passed - teleport refused. %s was asked to press F6 to come to you"):format(name, name)
    end
    return nil
end
------------------------------------------------------------------ Chapter 2 pulled machine parts (1.9.6)
-- Molding Room: the plastic pipe (BendPipe_C) is bent into place with the GrabPack; the machine button then pours
-- the plastic. Only the button was shared: in the friend's game the pipe still hung loose, the same button press
-- failed there (OnFailure) while it worked for the player who pulled it - the friend's machine never got the
-- plastic ("the whole Molding Room machine not synced", beta 2026-12-16). Watched by state (the pull has no
-- hookable end event): pulled here -> the friends run the part's own force function ("Force Already Pulled",
-- verified live 2026-12-17: HasPipe true, the next button press succeeds there).
P.PullW = { CLS = { BendPipe_C = { flag = "HasPipe", force = "Force Already Pulled" } }, FORCE = { ["Force Already Pulled"] = true },
    state = {}, remote = {}, at = 0, EVERY = 0.5 }
function P.PullW.allowed(path)
    for c in pairs(P.PullW.CLS) do if path:find(c:gsub("_C$", ""), 1, true) then return true end end
    return false
end
function P.PullW.apply(e)
    local a = find_actor(e.path)
    if not a then return false end
    P.PullW.remote[e.path] = true                        -- (our watcher must not send it back)
    local path, fn = e.path, e.fn
    P.late(function()
        local a2 = find_actor(path)
        if not a2 then return end
        for _, spec in pairs(P.PullW.CLS) do
            if spec.force == fn and try(function() return a2[spec.flag] end) == true then return end   -- done here already
        end
        call_with(a2, fn, "")
        log("friend pulled %s into place: done here too", path:match("([^.]+)$") or path)
    end, "pulled part")
    return true
end
table.insert(P.Handlers.tick, function(dt, have)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() then return end
    local W = P.PullW
    local now = P.game_time()
    if now - W.at < W.EVERY then return end
    W.at = now
    if not W.paths or W.paths_gen ~= (P.LevelGen or 0) or now - (W.paths_at or -100) > 30 then
        W.paths, W.paths_gen, W.paths_at = {}, P.LevelGen or 0, now
        for c, spec in pairs(W.CLS) do
            for _, a in ipairs(try(FindAllOf, c) or {}) do
                local pth = valid(a) and actor_path(a)
                if pth and is_level_placed(pth) then W.paths[#W.paths + 1] = { pth, spec } end
            end
        end
    end
    for _, ps in ipairs(W.paths) do
        local path, spec = ps[1], ps[2]
        local a = find_actor(path)
        if a then
            local v = try(function() return a[spec.flag] end) == true
            if v and W.state[path] == false and not W.remote[path] and Coop.active() then
                share_now({ kind = "act", path = path, fn = spec.force, args = "" })   -- (no hook context: never folded into a frame's root)
                log("%s pulled into place: shared", path:match("([^.]+)$") or path)
            end
            W.state[path] = v
        end
    end
end)
-- molding 12-20 (bug 5): the pull itself. The pipe is turned from PullAmount (0..1) every frame, also when nobody pulls (LIVE). Whoever
-- pulls it sends the value ~12 x a second ("pullm"); the friends' pipe follows it smoothly. Never up to 1 (that is the state above).
P.PullW.mv = { at = 0, src = {}, dst = {} }
table.insert(P.Handlers.tick, function(dt, have)
    local W, V = P.PullW, P.PullW.mv
    if P.CHAPTER ~= 2 or not SYNC_ACT or not have or P.quiet() or not W.paths then return end
    local t = P.game_time()
    for path, d in pairs(V.dst) do
        local a = P.find_path(path)
        if not a or t - d.t > 1 or a.HasPipe == true or a.IsPulling == true then V.dst[path] = nil
        else
            d.cur = (d.cur or a.PullAmount or 0)
            d.cur = d.cur + (d.v - d.cur) * math.min(1, (dt or 0.016) * 12)
            a.PullAmount = d.cur
        end
    end
    if t - V.at < 0.08 or not Coop.active() then return end
    V.at = t
    for _, ps in ipairs(W.paths) do
        local path = ps[1]
        local a = not V.dst[path] and P.find_path(path)
        local v = a and try(function() return a.PullAmount end)
        if type(v) == "number" then
            local s = V.src[path]
            if a.HasPipe ~= true and s and math.abs(v - s) > 0.002 and (a.IsPulling == true or (V.own or {})[path]) then
                V.own = V.own or {}; V.own[path] = v > 0.005 or nil          -- (let go too early: it swings back, sent as well)
                Coop.send_event("pullm", ("%s %.3f"):format(path, v))
            end
            V.src[path] = v
        end
    end
end)
Coop.on("pullm", function(from, rest)
    local path, v = tostring(rest or ""):match("^(%S+) (%-?[%d.]+)$")
    v = tonumber(v)
    if P.CHAPTER ~= 2 or not SYNC_ACT or not v or #path > 300 or not is_level_placed(path) or not P.PullW.allowed(path) or P.old_progress(from) then return end
    local D = P.PullW.mv.dst
    local d = D[path] or {}
    if d.from and d.from ~= from and P.game_time() - d.t < 0.5 then return end      -- (one puller at a time)
    d.v, d.t, d.from = math.max(0, math.min(0.97, v)), P.game_time(), from
    D[path] = d
end)
function P.PullW.reset() P.PullW.state, P.PullW.remote, P.PullW.paths, P.PullW.mv.src, P.PullW.mv.dst, P.PullW.mv.own = {}, {}, nil, {}, {}, nil end
table.insert(P.Handlers.unload, P.PullW.reset)
table.insert(P.Handlers.restart, P.PullW.reset)

------------------------------------------------------------------ Chapter 2 mechanisms: one shared "done" state (1.9.7)
-- Levers, roll-up doors, vent covers... were shared as replayed calls: after every load of an area the calls ran again,
-- a friend who died / came later / pressed F6 got them in another order. Here every object has one team state: done here
-- (seen by reading it, however it was done) -> "mech <path>" once -> every game whose own copy is not done applies it, once
-- per loaded copy and after its own checkpoint load has settled. Forward only, nothing goes back, two players doing the same
-- at once are both simply done. Another module adds a class with P.Mech.CLS[class] = { read = f(a), apply = f(a, path) }.
-- grace = s: this game's own chain may still do it by itself (a solved puzzle opens its door ~9 s later): applied only when
-- the object is still not done that long after we heard of it - applying at once opened such a door twice.
P.Mech = { CLS = {}, team = {}, heard = {}, cp = {}, copy = {}, paths = nil, at = 0, EVERY = 0.2, SETTLE = 3, TRIES = 2 }
function P.Mech.on() return P.CHAPTER == 2 and SYNC_ACT end
-- roll-up doors: their replayed ElectricalInterface opened them a second time (the friend's own solved puzzle / hand pad / Mommy
-- sequence opens them too, up to ~9 s later) and its "false" shut them in front of whoever was still behind. Now only "open" is
-- shared, as state; where such a chain runs in every game the door gets time to open by itself first
P.Mech.CLS.EventRaiseLowerDoors_C = { read = function(a) return a["IsClosed"] == false end,
    apply = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if a2 and try(function() return a2["IsClosed"] end) == true then call_with(a2, P.RaiseDoor.FN, "") end
    end, "roll-up door") end,
    -- (core 12-20, "the door into the long Mommy corridor only shuts for whoever triggered her": see P.Mech.side)
    shut = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if a2 and try(function() return a2["IsClosed"] end) == false then call_with(a2, "Door Close Regular", "") end
    end, "roll-up door") end,
    -- (intro 12-22, I3 "the Game Station door vanished for a moment while opening": the friend's game runs a shared lever's chain at the GRAB
    -- (P.Lever via P.Mech), the puller's own only at the end of the swing, 1.4 s later - the friend's "door open" arrived first and opened the
    -- puller's door, then his own lever opened it again (logs 16:40:24 / 16:58:39-41). Every roll-up door now waits a few seconds for its own chain)
    grace = function(path) return (path:find("AfterSlide", 1, true) or path:find("Intro_Area", 1, true)) and 12 or 4 end, reshut = true }
-- pull levers: the pull itself still goes out at once (CoopLeverPull); this only brings a lever back down that the game did
-- not restore itself (reload, late joiner, area loaded later)
-- (first 12-23, bug 27 "pulled too early: green light at the friend, not for the puller", read from the blueprint: PulledState goes true at every
-- grab; at the end of the swing a lever without its Prereq lets go again and nothing runs. The friends got it as pulled: ForcePullDown + RunAll =
-- light, doors - and their own lever was used up. Held counts only on a lever that is ready (Prereq))
P.Mech.CLS.BP_PullLever_C = { read = function(a) return a.AutoReset ~= true and (a.HasBeenUsed == true or (a.PulledState == true and a.Prereq == true) or a.ForcePulledDown == true) end,
    apply = function(a, path) P.Lever.apply(path); P.late(function() P.Mech.hub_event(path) end, "hub door") end, grace = 0 }
-- (games 12-18, bug 16, LIVE: a lever's PulledState goes true the moment the hand grabs it, its RunAll (= CoopLeverPull) only at the END
-- of its ~0.8 s swing - the friend's lever started to swing when ours had finished, ~0.9 s behind (+1 s grace when that message was late).
-- Writing TargetRotation alone does not move a lever nobody holds (LIVE). So the state ("mech", sent at the grab) pulls it at once:
-- measured 12-19: the friend's lever is down 0.35 s after ours (was 0.9), garage lever ~0.2 s. A lever with AutoReset (hold levers of
-- the conveyor lift, chase) is no state. P.Lever.apply is idempotent, the later CoopLeverPull finds it pulled)
-- (games 12-18, bug 17, LIVE: the HUB floor doors (Statues / WAW / Musical Memory) are driven by their blueprint from CurrentPosition
-- every tick; the friends only got the leaf's pose, which their own blueprint put back at once: "the door moves but the handle does
-- not, it closes again, open/close/open". Writing CurrentPosition = OpenPosition opens it the game's own way (green light, door slides,
-- LIVE in window A). Open = shared state; the game shutting it behind the player (back in the HUB) is the team's last value)
P.Mech.CLS.BP_FloorDoor_C = { read = function(a) return (a.CurrentPosition or 0) >= (a.OpenPosition or 1e9) - 5 end,
    apply = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if a2 and P.FDoor.rem[path] then P.FDoor.rem[path].open = true; return end      -- (games 12-20, bug 12: glides to the end)
        if a2 and (a2.CurrentPosition or 0) < (a2.OpenPosition or 0) - 5 then a2.CurrentPosition = a2.OpenPosition end
    end, "floor door") end, reshut = true }
-- garage levers (HUB, toy room, water, chase): the same; levers that go back up by themselves are no state
P.Mech.CLS.GarageLever_C = { read = function(a) return a.AutoResets ~= true and ((a.PulledState == true and a.Prereq == true) or a.HasRunAll == true or a.ForcePulledDown == true) end,   -- (Prereq: see above)
    apply = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if a2 and a2.AutoResets ~= true and a2.PulledState ~= true and a2.ForcePulledDown ~= true then call_with(a2, "ForcePullDown", "") end
    end, "garage lever") end, grace = 0 }      -- (games 12-18, bug 16: see BP_PullLever_C)
-- the HUB's game levers open their floor door through the HUB's own level event (BndEvt__HUB_<lever>_K2Node...). Those are
-- never re-run after a load (replay_level), so whoever died / loaded later had the lever down and the door shut. Only here:
-- the lever was still up on this fresh copy = the checkpoint did not restore it, so its door was not opened either
-- (games 12-22, G3 "after Mommy died I heard the Statues introduction with Stella's voice": the HUB's lever event plays
-- PlaySoundAtLocation(stella_announcement_03) - read from the disassembled HUB_C:BndEvt__HUB_BP_PullLever_Statues. Running it again for a
-- player who is past that game (HUB loaded again at checkpoint 35, a late retry) played the announcement again. The floor door
-- it opens is no use to him either. MM rooms cp7-12, Whack-a-Wuggy cp15-18, Statues cp21-24 (atlas): only from the section after it.
-- LOCAL_CP = our own world's checkpoint (checkpoints are not shared), so a player still before the game always gets the event)
P.Mech.HUB_OVER = { MusicalMemory = 13, WAW = 19, Statues = 25 }
function P.Mech.hub_over(s)
    if P.CHAPTER ~= 2 then return false end
    s = tostring(s or "")
    local g = s:match("^BndEvt__HUB_BP_PullLever_(%a+)_") or s:match("^BP_PullLever_(%a+)$")
    local over = g and P.Mech.HUB_OVER[g]
    if not over then return false end
    local _, cp = P.cp_info()
    return cp >= over
end
function P.Mech.hub_event(path)
    local lever = path:match("%.HUB:PersistentLevel%.([%w_]+)$")
    if not lever or P.Mech.hub_over(lever) then return end
    for _, e in ipairs(Ledger) do
        if e.kind == "act" and e.fn and e.fn:find("^BndEvt__HUB_" .. lever .. "_K2Node") then
            log("HUB event of %s run again here (%s)", lever, tostring(apply(e)))
            return
        end
    end
end
-- power puzzles after the slide area (corridors to Musical Memory and the Statues, after the water, chase): P.Story only
-- watches the first ones (Intro_Area / AfterSlide, up to checkpoint 3), the others stayed unsolved for the friend
P.Mech.CLS.PowerConnector_Master_C = { read = function(a)
        local path = actor_path(a) or ""
        if path:find("Intro_Area", 1, true) or path:find("AfterSlide", 1, true) then return false end
        return a["PuzzleComplete"] == true
    end, apply = function(a, path) P.Story.apply_pcm(path, P.Story.live(P.Mech.heard[path])) end, grace = 3 }
-- pulled-off vent covers (Intro office, after Musical Memory): off = the cover part hangs on nothing any more. The friends'
-- game drops its own cover the way the game does (ForceDrop); the class without it lets the part go to physics
function P.Mech.cover_read(a)
    local c = try(function() return a.Cube end)
    return valid(c) and not valid(try(function() return c.AttachParent end))
end
P.Mech.CLS.PullOffVent_Office_C = { read = P.Mech.cover_read, apply = function(a, path) P.late(function()
    local a2 = find_actor(path)
    if a2 and not P.Mech.cover_read(a2) then a2:ForceDrop() end
end, "vent cover") end }
-- molding 12-20 (bug 10): the friends' cover was only let go to physics: it fell inside its own frame, jammed and shook there and blocked
-- the vent. Now whoever moves it sends its world pose ~12 x a second ("ventp <path> <off> x y z p y r") until it lies still; the friends'
-- cover follows without physics and without collision. Reload / late: the last pose heard; none heard: physics, but players pass it.
P.VentC = { at = 0, src = {}, dst = {}, last = {} }
function P.VentC.free(c)                               -- (simulating once takes it off its frame)
    if valid(try(function() return c.AttachParent end)) then c:SetSimulatePhysics(true) end
    c:SetSimulatePhysics(false); c:SetCollisionEnabled(0)
end
function P.VentC.put(c, q) c:K2_SetWorldLocationAndRotation({ X = q[1], Y = q[2], Z = q[3] }, ROT(q[4], q[5], q[6]), false, POUT(), true) end
-- (first 12-23, bug 25, LIVE by walking: after the won game the bridge tips over under whoever walks back over it (MemoryRoom level script ->
-- Entrance2.BreakCustomEventThing: DoRotate, 49 degrees down into the pit = the way on; who stands on it slides, in every game by itself))
P.Mech.CLS.SimonWalkway_C = { read = function(a) return a.DoRotate == true end, apply = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if not a2 or a2.DoRotate == true then return end
        log("friend: the Musical Memory bridge fell - falls here too (%s)", tostring(pcall(function() a2["BreakCustomEventThing"](a2) end)))
    end, "bridge") end, grace = 0 }
-- (first 12-23, bug 5 "the door with the chair in front of it", read from the blueprint: the chair hangs on the door LEAF (attached at
-- BeginPlay). 1 s of pulling ends its Timeline_0: physics on = it falls off, and its ActivationHandler runs = the door is free.) Only the
-- puller's game did that; the friends' chair stayed on their leaf and their door stayed blocked. Off = its body simulates; the friends run
-- the same end of the timeline (its own DoOnce guards a 2nd run)
P.Mech.CLS.BP_folded_folding_chair_C = { read = function(a)
        local c = a.StaticMeshComponent
        return valid(c) and c:IsSimulatingPhysics(FName("None")) == true
    end, apply = function(a, path) P.late(function()
        local a2 = find_actor(path)
        if not a2 then return end
        replaying = replaying + 1
        local ok, err = pcall(function() a2["Timeline_0__FinishedFunc"](a2) end)
        replaying = replaying - 1
        log("friend pulled the chair off the door: off here too (%s)", ok and "ok" or tostring(err))
    end, "chair") end, grace = 0 }      -- (33: it cannot come off by itself here; 1 s late = the friends saw their door open with the chair still on it)
-- (first 12-23, 33, LIVE after every level load: the remembered open leaf was turned with the chair still on it, the chair fell off 26 s later
-- = "tped into place after door was fully opened".) A leaf that is to open here lets go of its chair first. true = not yet, hold the leaf
P.Chair = { path = "/Game/Levels/Chapter2/Main_Level_Streaming/Hallways/Hallway1.Hallway1:PersistentLevel.BP_folded_folding_chair_4", leaf = "Hallway1:PersistentLevel.DoorBP9_2|", at = -10 }
function P.Chair.first(e, v)
    local C = P.Chair
    if P.CHAPTER ~= 2 or not e.key:find(C.leaf, 1, true) or math.abs(((v[2] + 180) % 360) - 180) < 3 then return false end
    local a = find_actor(C.path)                    -- (not find_cached: right after a load it still remembers "not there")
    local c = a and a.StaticMeshComponent
    if not (valid(c) and valid(c.AttachParent)) or c:IsSimulatingPhysics(FName("None")) then return false end
    local t = P.game_time()
    if t - C.at > 1 and P.Mech.shown(C.path) then C.at = t; P.Mech.CLS.BP_folded_folding_chair_C.apply(a, C.path) end
    return true
end
P.Mech.CLS.PullOffVent_C = { read = P.Mech.cover_read, grace = 1, apply = function(a, path) P.late(function()
    local a2 = find_actor(path)
    if not a2 or P.Mech.cover_read(a2) then return end
    local q = P.VentC.last[path]
    if q then P.VentC.free(a2.Cube); P.VentC.put(a2.Cube, q)
    else a2.Cube:SetCollisionResponseToChannel(2, 0); a2.Cube:SetSimulatePhysics(true) end
end, "vent cover") end }
table.insert(P.Handlers.tick, function(dt, have)
    local V, M = P.VentC, P.Mech
    if not M.on() or not have or P.quiet() then return end
    local t = P.game_time()
    for path, d in pairs(V.dst) do
        if t - d.t > 1.5 then V.dst[path] = nil
        elseif not d.busy then
            d.busy = true
            P.late(function()
                d.busy = nil
                local a = V.dst[path] == d and find_actor(path)
                local c = a and a.Cube
                if not valid(c) then return end
                if d.off and not d.freed then V.free(c); d.freed = true end
                local l, r = c:K2_GetComponentLocation(), ROTIN(c:K2_GetComponentRotation())
                local k, q = math.min(1, (dt or 0.016) * 12), d.q
                local function ang(x, y) return x + ((y - x + 180) % 360 - 180) * k end
                V.put(c, { l.X + (q[1] - l.X) * k, l.Y + (q[2] - l.Y) * k, l.Z + (q[3] - l.Z) * k, ang(r.Pitch, q[4]), ang(r.Yaw, q[5]), ang(r.Roll, q[6]) })
            end, "vent pose")
        end
    end
    if t - V.at < 0.08 or not Coop.active() then return end
    V.at = t
    for _, ps in ipairs(M.paths or {}) do
        local path = ps[1]
        local a = ps[2] == M.CLS.PullOffVent_C and not V.dst[path] and find_actor(path)
        local c = a and a.Cube
        if valid(c) then
            local l, r, s = c:K2_GetComponentLocation(), ROTIN(c:K2_GetComponentRotation()), V.src[path]
            local q = { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll }
            local moved = false
            for i = 1, 6 do if s and math.abs(q[i] - s[i]) > 0.3 then moved = true end end
            if moved and not V.follow[path] then
                local off = M.cover_read(a)
                if off then V.last[path] = q end
                Coop.send_event("ventp", ("%s %d %.1f %.1f %.1f %.1f %.1f %.1f"):format(path, off and 1 or 0, q[1], q[2], q[3], q[4], q[5], q[6]))
            end
            if moved or not s then V.src[path] = q end
        end
    end
end)
Coop.on("ventp", function(from, rest)
    local V, w = P.VentC, {}
    for x in tostring(rest or ""):gmatch("%S+") do w[#w + 1] = x end
    local path, q = w[1] or "", {}
    for i = 3, 8 do q[#q + 1] = tonumber(w[i]) end
    if not P.Mech.on() or #w ~= 8 or #q ~= 6 or #path > 300 or not path:find("PullOffVent", 1, true) or not is_level_placed(path) or P.old_progress(from) then return end
    local a = find_actor(path)
    local d = V.dst[path]
    if d and d.from ~= from then return end                                  -- (one puller at a time)
    if w[2] == "1" then V.last[path] = q end
    if not a or (P.Mech.cover_read(a) and not V.follow[path]) then return end   -- (pulled off here by our own player: ours stays)
    d = d or { from = from }
    d.q, d.t, d.off = q, P.game_time(), w[2] == "1"
    V.dst[path], V.follow[path] = d, d.off or nil
end)
function P.VentC.reset() P.VentC.src, P.VentC.dst, P.VentC.follow = {}, {}, {} end
P.VentC.reset()
table.insert(P.Handlers.unload, P.VentC.reset)
table.insert(P.Handlers.restart, P.VentC.reset)
table.insert(P.Handlers.join, function(id)
    for path, q in pairs(P.VentC.last) do Coop.send_to(id, "ventp", ("%s 1 %.1f %.1f %.1f %.1f %.1f %.1f"):format(path, q[1], q[2], q[3], q[4], q[5], q[6])) end
end)
table.insert(P.NewGameReset, function() P.VentC.last = {}; P.VentC.reset() end)
function P.Mech.spec(path)                          -- (only objects of a known class are taken from the network)
    local a = find_actor(path)
    local c = a and try(function() return a:GetClass():GetFName():ToString() end)
    return c and P.Mech.CLS[c], a
end
-- (fix 12-18: one class per tick instead of 6 FindAllOf in one frame on every area stream; the old list is used meanwhile)
function P.Mech.scan(now)
    local M = P.Mech
    if not M.pend then
        M.pend, M.newp, M.gen, M.scan_at = {}, {}, P.LevelGen or 0, now
        for c, spec in pairs(M.CLS) do M.pend[#M.pend + 1] = { c, spec } end
        return
    end
    local cs = table.remove(M.pend)
    if cs then
        for _, a in ipairs(try(FindAllOf, cs[1]) or {}) do
            local pth = valid(a) and actor_path(a)
            if pth and is_level_placed(pth) then M.newp[#M.newp + 1] = { pth, cs[2] } end
        end
    end
    if #M.pend == 0 then M.paths, M.pend, M.newp = M.newp, nil, nil end
end
-- (fix 12-18, REVIEW 2: team state = LAST known value, ordered by checkpoint progress. "mech <path>" / "mech <path> 1 <cp>" = done,
-- "mech <path> 0 <cp>" = the game shut it again (story / chase) at checkpoint <cp>. A shut object is opened again only for a player
-- still BEHIND that checkpoint (dead / late, he must still pass); whoever is at or past it keeps the game's shut door, also after reloads.
-- A newer "done" (from a player at or past the shut checkpoint) wins again. M.team[path] = true | false, M.cp[path] = cp of that value)
function P.Mech.want(path)
    local t = P.Mech.team[path]
    if t == true then return true end
    if t == false then local _, lc = P.cp_info(); return lc >= 0 and lc < (P.Mech.cp[path] or -1) end
    return false
end
function P.Mech.set(path, v, cp)
    local M = P.Mech
    local cur = M.team[path]
    if cur ~= nil and cp < (M.cp[path] or -1) then return false end           -- older progress: ignored
    if cur == v then if cp > (M.cp[path] or -1) then M.cp[path] = cp end; return false end
    M.team[path], M.cp[path] = v, cp
    M.when = M.when or {}; M.when[path] = P.game_time()
    return true
end
function P.Mech.msg(path)
    local s = P.Mech.team[path] == false and P.Mech.side[path]
    return ("%s %d %d"):format(path, P.Mech.team[path] and 1 or 0, P.Mech.cp[path] or -1) .. (s and (" %.0f %.0f"):format(s[1], s[2]) or "")
end
-- side[path] = on which side of the door the player stood when his game shut it (x, y from the door, sent with "0"). A friend's door shuts
-- too once he is on that side as well, at least 1.5 m past it - never in front of somebody who is still on the way
P.Mech.side = {}
function P.Mech.past(a, path)
    local s, p = P.Mech.side[path], pawn()
    local l, m = s and try(function() return a:K2_GetActorLocation() end), p and try(function() return p:K2_GetActorLocation() end)
    local n = s and math.sqrt(s[1] ^ 2 + s[2] ^ 2) or 0
    if not (l and m) or n < 100 then return false end
    local dx, dy = m.X - l.X, m.Y - l.Y
    -- (finale 12-22, F2 "the door in the chase closes and locks the others out": the grinder door's far side holds the whole chase corridor
    -- up to 80 m away - the friends' door shut while they still ran to it. Whoever is behind that checkpoint must be right through it)
    local _, lc = P.cp_info()
    local d = math.sqrt(dx * dx + dy * dy)
    return (dx * s[1] + dy * s[2]) / n > 150 and math.abs(m.Z - l.Z) < 1500 and (d < 1200 or (d < 8000 and lc >= (P.Mech.cp[path] or 0)))
end
Coop.on("mech", function(from, rest)
    local path, v, cp, sx, sy = tostring(rest or ""):match("^(%S+)%s*(%d?)%s*(%-?%d*)%s*(%-?%d*)%s*(%-?%d*)")
    path = path or ""
    if not P.Mech.on() or #path > 300 or not is_level_placed(path) or P.old_progress(from) then return end
    local was = P.Mech.team[path]
    if P.Mech.set(path, v ~= "0", tonumber(cp) or -1) then
        if v ~= "0" and not was then
            P.Mech.heard[path] = P.game_time()
            -- (first 12-23, bug 15 "no completion sound at the puzzle before Statues": done_sound was only called for the two puzzles P.Story
            -- shares, every later one - Statues corridor, after the water, chase - comes this way and only got the poles' charge)
            if path:find("PowerConnector_Master", 1, true) and P.Story.live(P.game_time()) then P.Story.done_sound(path) end
        end
        if v == "0" then P.Mech.side[path] = tonumber(sx) and tonumber(sy) and { tonumber(sx), tonumber(sy) } or nil end
        if v == "0" then log("friend: %s shut again by the game at checkpoint %s", path:match("([^.]+)$") or path, tostring(cp)) end
    end
    P.Mech.at = 0
end)
table.insert(P.Handlers.join, function(id)
    if not P.Mech.on() then return end
    for path in pairs(P.Mech.team) do if Coop.news(P.Mech.when and P.Mech.when[path]) then Coop.send_to(id, "mech", P.Mech.msg(path)) end end      -- (modreview 12-23)
end)
table.insert(P.Handlers.tick, function(dt, have)
    local M = P.Mech
    if not M.on() or not have or P.quiet() then return end
    local now = P.game_time()
    if now - M.at < M.EVERY then return end
    M.at = now
    if M.pend or M.gen ~= (P.LevelGen or 0) or now - (M.scan_at or -100) > 120 then M.scan(now) end
    -- (fix 12-18, live: between a reload and the game's spawn event P.SpawnAt is still the OLD spawn: the checkpoint load shutting
    -- a door there was taken for the story shutting it. Settled = spawned AFTER the last unload, and SETTLE s ago)
    local settled = (not P.SpawnAt and not M.unload_t) or (P.SpawnAt and P.SpawnAt > (M.unload_t or -1) and now - P.SpawnAt > M.SETTLE)
        or (M.unload_t and now - M.unload_t > 20)                -- (a load without a spawn event: settled anyway)
    if P.CHAPTER == 2 and (Game.dead or not settled) then return end   -- (finale 12-20, LIVE: levers read while the world is swapped = "Property type 'None'", each one leaks C stack until the whole mod is dead: "C stack overflow")
    local _, lcp = P.cp_info()
    for _, ps in ipairs(M.paths or {}) do
        local path, spec = ps[1], ps[2]
        local a = find_actor(path)
        if a then
            local ad = try(function() return a:GetAddress() end)
            local c = M.copy[path]
            if not c or c.ad ~= ad then c = { ad = ad, t = now, n = 0, next = now + 1 }; M.copy[path] = c end
            local rv, rbad = P.ReadGuard.read(spec, a, now)
            local done = rv == true
            if rbad then goto next_one end
            if done then c.had = true end           -- (undone again by this game itself, e.g. a door shut behind us: left alone)
            local grace = type(spec.grace) == "function" and spec.grace(path) or spec.grace or 0
            if done and c.was == false and settled and M.team[path] ~= true and P.Mech.set(path, true, lcp) then
                if Coop.active() then Coop.send_event("mech", P.Mech.msg(path)); log("%s done here: shared", path:match("([^.]+)$") or path) end
            elseif spec.reshut and not done and c.was == true and c.had and settled
                and (M.team[path] == true or (spec.shut and M.team[path] == nil)) and P.Mech.set(path, false, lcp) then   -- (nil: the checkpoint load had it open, LIVE cp3)
                -- shut again by this game itself (story / chase) while our player is here: the team's last value
                local l, p = try(function() return a:K2_GetActorLocation() end), pawn()
                local m = l and p and try(function() return p:K2_GetActorLocation() end)
                M.side[path] = m and { m.X - l.X, m.Y - l.Y } or nil
                if Coop.active() then Coop.send_event("mech", P.Mech.msg(path)); log("%s shut again here (checkpoint %d): shared", path:match("([^.]+)$") or path, lcp) end
            elseif not done and not c.had and P.Mech.want(path) and settled and c.n < M.TRIES and now >= c.next
                and now - (M.heard[path] or -1000) >= grace and M.shown(path) then
                c.n, c.next = c.n + 1, now + 4
                replaying = replaying + 1
                local ok, err = pcall(spec.apply, a, path)
                replaying = replaying - 1
                log("friend did %s: done here too (%s)", path:match("([^.]+)$") or path, ok and "ok" or tostring(err))
            end
            -- a friend's game shut it behind him: here too, once we are through
            if spec.shut and done and settled and M.team[path] == false and not c.shut and M.past(a, path) then
                c.shut, c.had = true, true
                pcall(spec.shut, a, path)
                log("friend's game shut %s: shut here too", path:match("([^.]+)$") or path)
            end
            c.was = done
            ::next_one::
        end
    end
end)
-- (first 12-23, bug 5, LIVE with 3 windows: the third player's game had the hall loaded but HIDDEN. Nothing ticks and no physics start in a hidden
-- area: the chair was "pulled off" there twice, both tries used up, and it hung on the door for good when he came.) A friend's deed is only done
-- here once its area is shown. Areas that are no streaming slot (the main map) count as shown.
function P.Mech.shown(path)
    local pkg, found = path:match("^([^.]+)%."), false
    for _, sl in pairs(Slots) do
        if sl.pkg and (sl.pkg == pkg or pkg:sub(-#sl.pkg - 1) == "/" .. sl.pkg) then
            if sl.vis then return true end
            found = true
        end
    end
    return not found
end
function P.Mech.reset() P.Mech.copy, P.Mech.paths, P.Mech.pend, P.Mech.unload_t = {}, nil, nil, P.game_time() end
table.insert(P.Handlers.unload, P.Mech.reset)
table.insert(P.Handlers.restart, P.Mech.reset)
table.insert(P.NewGameReset, function() P.Mech.team, P.Mech.heard, P.Mech.cp, P.Mech.side = {}, {}, {}, {}; P.Mech.reset() end)

------------------------------------------------------------------ two-hand scanner: the friend's hands on it (1.9.7)
-- Only the finished scanner was shared (P.TwoHand); the friends saw nothing until the door opened. Now each hand that
-- goes on / off a pad here is sent at once ("pad <R><L> <path>"); the friends' pad gets the same primed flags and charges by
-- itself. Own and friends' hands are kept apart: a friend letting go never takes our own hand off the pad.
P.PadHands = { own = {}, last = {}, rem = {}, at = 0, EVERY = 0.15, EXPIRE = 15, F = { "RightHandPadPrimed?", "LeftHandPadPrimed?" } }
function P.PadHands.on() return P.CHAPTER == 2 and SYNC_ACT and Coop.active() end
-- (fix 12-18, REVIEW 8: one state PER FRIEND (rem[path][id] = { r, l, t }); a hand is on when any friend's is; own state is resent
-- every 3 s while a hand is on, so EXPIRE only drops friends who left / died)
function P.PadHands.any(path, i)
    local now = P.game_time()
    for _, q in pairs(P.PadHands.rem[path] or {}) do if q[i] and now - q.t <= P.PadHands.EXPIRE then return true end end
    return false
end
function P.PadHands.put(path, a, i, v)                -- a friend's hand i is on (true) / off the pad here
    local H = P.PadHands
    H.own[path], H.last[path] = H.own[path] or {}, H.last[path] or {}
    local want = v or H.own[path][i] == true
    pcall(function() a[H.F[i]] = want end)
    H.last[path][i] = want
end
Coop.on("pad", function(from, rest)
    local H = P.PadHands
    if not H.on() or #tostring(rest) > 310 or P.old_progress(from) then return end
    local r, l, path = tostring(rest):match("^([01])([01]) (%S+)$")
    if not path or not path:find("ExtendoTwoHandActivation", 1, true) or not is_level_placed(path) then return end
    H.rem[path] = H.rem[path] or {}
    H.rem[path][from] = { r == "1", l == "1", t = P.game_time() }
    local a = find_actor(path)
    if not a or try(function() return a["HandpadCompleted?"] end) ~= false then return end
    for i = 1, 2 do H.put(path, a, i, H.any(path, i)) end
end)
table.insert(P.Handlers.tick, function(dt, have)
    local H = P.PadHands
    if not H.on() or not have or P.quiet() then return end
    local now = P.game_time()
    if now - H.at < H.EVERY then return end
    H.at = now
    for _, path in ipairs(P.TwoHand.paths or {}) do
        local a = find_actor(path)
        if a and try(function() return a["HandpadCompleted?"] end) == false then
            local last, own, rem, changed = H.last[path] or {}, H.own[path] or {}, H.rem[path], false
            H.last[path], H.own[path] = last, own
            for i = 1, 2 do
                local cur = try(function() return a[H.F[i]] end) == true
                if last[i] == nil then last[i] = cur      -- (first look at this copy: its state, not a hand moving)
                elseif cur ~= last[i] then              -- (changed by our own hand: a friend's is written to last too)
                    last[i], own[i], changed = cur, cur, true
                    if not cur and H.any(path, i) then H.put(path, a, i, true) end
                end
            end
            H.sent = H.sent or {}
            if changed or ((own[1] or own[2]) and now - (H.sent[path] or -100) > 3) then
                H.sent[path] = now
                Coop.send_event("pad", (own[1] and "1" or "0") .. (own[2] and "1" or "0") .. " " .. path)
            end
            for id, q in pairs(rem or {}) do
                if now - q.t > H.EXPIRE then             -- (the friend left / died with the hand on it)
                    rem[id] = nil
                    for i = 1, 2 do if q[i] and not H.any(path, i) then H.put(path, a, i, false) end end
                end
            end
        end
    end
end)
function P.PadHands.reset() P.PadHands.own, P.PadHands.last, P.PadHands.rem, P.PadHands.sent = {}, {}, {}, {} end
table.insert(P.Handlers.unload, P.PadHands.reset)
table.insert(P.Handlers.restart, P.PadHands.reset)

------------------------------------------------------------------ Chapter 2 tapes (1.9.7)
-- A friend's press on the recorder was replayed ("On Interact"), but their recorder takes the tape out of their own bag - and
-- the team inventory had already removed it there: nothing played. Now the player whose recorder really takes a tape in (its
-- InsertTape timeline runs) says so ("vhsin <recorder>"), and a friend's recorder that did not start by itself plays it too.
P.VhsIn = { look = nil, todo = {}, WAIT = 0.6 }
function P.VhsIn.playing(a) return try(function() return a.InsertTape:IsPlaying() end) == true end
Coop.on("vhsin", function(from, path)
    path = tostring(path or "")
    if P.CHAPTER ~= 2 or not SYNC_ACT or #path > 300 or not path:find("VHSPlayerBP", 1, true) or not is_level_placed(path)
        or P.old_progress(from) then return end
    P.VhsIn.todo[path] = P.game_time() + P.VhsIn.WAIT
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.VhsIn
    if P.CHAPTER ~= 2 or not have or P.quiet() or not (V.look or next(V.todo) or next(V.tv or {})) then return end
    local now = P.game_time()
    if V.look then
        local a = find_actor(V.look.path)
        if a and V.playing(a) then
            if SYNC_ACT and Coop.active() then Coop.send_event("vhsin", V.look.path); log("tape put in: shared") end
            V.look = nil
        elseif now - V.look.t > 1.5 then V.look = nil end           -- (pressed without a tape)
    end
    for path, at in pairs(V.todo) do
        local a = find_actor(path)
        if not a or V.playing(a) then V.todo[path] = nil             -- (not loaded here / its own replayed press worked)
        elseif now >= at then
            V.todo[path] = nil
            P.late(function()
                local a2 = find_actor(path)
                local tl, mesh = a2 and try(function() return a2.InsertTape end), a2 and try(function() return a2.StaticMesh_VHS end)
                if not valid(tl) or V.playing(a2) then return end
                if valid(mesh) then pcall(function() mesh:SetVisibility(true, false) end) end
                local ok = pcall(function() tl:PlayFromStart() end)
                log("friend's tape: playing it here too (%s)", tostring(ok))
                V.tv = V.tv or {}
                V.tv[path] = P.game_time() + 2.5
            end, "vhs")
        end
    end
    -- (finale 12-18, bug 26, LIVE: the tape slid in but the TV stayed dark - MediaPlayer not playing. The recorder's TV
    -- (ActivateTV, TV_LoreBP) starts its film with ElectricalInterface(true): LIVE playing=true after that call)
    for path, at in pairs(V.tv or {}) do
        if now >= at then
            V.tv[path] = nil
            P.late(function()
                local a2 = find_actor(path)
                local tv = a2 and try(function() local t = a2.ActivateTV; return t:IsValid() and t or nil end)
                if not tv or try(function() return tv.MediaPlayer:IsPlaying() end) == true then return end
                local ok = pcall(function() tv:ElectricalInterface(true) end)
                log("friend's tape: TV started here (%s)", tostring(ok))
            end, "vhs tv")
        end
    end
end)
table.insert(P.Handlers.unload, function() P.VhsIn.look, P.VhsIn.todo = nil, {} end)

------------------------------------------------------------------ Chapter 2 levers: the swing while a friend pulls (1.9.7)
-- A lever was only shared when it was all the way down, so the friends saw it fall seconds later ("delayed"). Its blueprint
-- turns it towards "TargetRotation" every tick: that one number is sent while it moves here. Never the last 2 degrees:
-- the pull itself stays one event (CoopLeverPull / ForcePullDown), the swing alone must not set anything off.
P.Swing = { CLASSES = { BP_PullLever_C = true, GarageLever_C = true }, last = {}, rem = {}, at = 0, EVERY = 0.1, STEP = 3, GAP = 2 }
function P.Swing.on() return P.CHAPTER == 2 and SYNC_ACT and Coop.active() end
function P.Swing.free(a)                               -- (still up and not set off here)
    return a.PulledState ~= true and a.ForcePulledDown ~= true and a.HasBeenUsed ~= true and a.HasRunAll ~= true
end
Coop.on("swing", function(from, rest)
    local V = P.Swing
    if not V.on() or #tostring(rest) > 320 or P.old_progress(from) or P.quiet() then return end
    local r, path = tostring(rest):match("^(%-?%d+) (%S+)$")
    if not path or not is_level_placed(path) then return end
    local a = find_actor(path)
    local c = a and try(function() return a:GetClass():GetFName():ToString() end)
    if not (c and V.CLASSES[c]) or try(V.free, a) ~= true then return end
    local idle, down = try(function() return a.IdleRotation end), try(function() return a.PulledRotation end)
    if type(idle) ~= "number" or type(down) ~= "number" or idle == down then return end
    local stop = down > idle and down - V.GAP or down + V.GAP
    r = math.max(math.min(idle, stop), math.min(math.max(idle, stop), tonumber(r)))
    V.rem[path] = P.game_time()
    pcall(function() a.TargetRotation = r end)
    V.last[path] = r
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.Swing
    if not V.on() or not have or P.quiet() then return end
    local now = P.game_time()
    if now - V.at < V.EVERY then return end
    V.at = now
    -- (final 12-18, live: right after a checkpoint load this 10 Hz read of every lever hit a half-destroyed copy, "FFieldClassVariant does
    -- not represent a FFieldClass" x10 - errors that leak UE4SS stack. Now nothing is read while dead / just spawned, and the levers only
    -- while our own hand holds something: the hand check comes first)
    if Game.dead or (P.SpawnAt and now - P.SpawnAt < 4) then return end
    local p = pawn()
    -- (finale 12-20, LIVE with real pulls: the "Hand Grabbed" flags stay false on garage levers = this never sent anything there; a hand that is out counts)
    local held = p and (try(function() return p["Hand Grabbed Obj L?"] end) == true or try(function() return p["Hand Grabbed Obj R?"] end) == true
        or valid(try(function() return p["Extendo Hand L"] end)) or valid(try(function() return p["Extendo Hand R"] end)))
    if not held then if next(V.last) then V.last = {} end; return end
    for _, ps in ipairs(P.Mech.paths or {}) do
        if ps[2] == P.Mech.CLS.BP_PullLever_C or ps[2] == P.Mech.CLS.GarageLever_C then
            local path = ps[1]
            local a = find_actor(path)
            local r = a and try(function() return a.TargetRotation end)
            if type(r) == "number" then
                local l = V.last[path]
                if l == nil or now - (V.rem[path] or -100) < 0.5 then V.last[path] = r          -- (first look / a friend moves it)
                elseif math.abs(r - l) >= V.STEP then
                    V.last[path] = r
                    -- (fix 12-18: only while our own hand holds something - never the BP's spring-back, which ping-ponged; checked above)
                    if try(V.free, a) then Coop.send_event("swing", ("%d %s"):format(math.floor(r + 0.5), path)) end
                end
            end
        end
    end
end)
function P.Swing.reset() P.Swing.last, P.Swing.rem = {}, {} end
table.insert(P.Handlers.unload, P.Swing.reset)
table.insert(P.Handlers.restart, P.Swing.reset)

------------------------------------------------------------------ Chapter 2: HUB floor doors while a friend pulls them (games 12-20, bug 12)
-- Only "open" was shared (P.Mech): friends saw the door jump open at the end. Now the puller sends position + both handle angles
-- ~12 times a second until the door stands still ("fdoor <pos> <h1> <h2> <path>"); friends glide after it. One driver: whoever holds a
-- handle here ignores the others. Only property writes, the door's blueprint draws itself from them.
P.FDoor = { rem = {}, mine = {}, at = 0, EVERY = 0.05, F = { "CurrentPosition", "CurrentFirstHandleRotation", "CurrentSecondHandleRotation" } }
function P.FDoor.held(a) return a.FirstHandleBeingPulled == true or a.SecondHandleBeingPulled == true end
Coop.on("fdoor", function(from, rest)
    local V = P.FDoor
    if not P.Swing.on() or #tostring(rest) > 340 or P.old_progress(from) or P.quiet() then return end
    local p, h1, h2, path = tostring(rest):match("^(%-?[%d.]+) (%-?[%d.]+) (%-?[%d.]+) (%S+)$")
    p, h1, h2 = tonumber(p), tonumber(h1), tonumber(h2)
    if not (p and h1 and h2) or not path:find("BP_FloorDoor", 1, true) or not is_level_placed(path) then return end
    local q, now = V.rem[path], P.game_time()
    if q and q.from < from and now - q.t < 0.5 then return end                 -- (two pullers: the lower id leads)
    V.rem[path] = { from = from, t = now, p, h1, h2, v = q and math.max(-500, math.min(500, (p - q[1]) / math.max(0.04, now - q.t))) or 0, open = q and q.open }
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.FDoor
    if not P.Swing.on() or not have or P.quiet() or Game.dead then return end
    local now = P.game_time()
    for path, q in pairs(V.rem) do
        local a = find_actor(path)
        local stale = now - q.t > 0.4
        if not a or V.mine[path] or now - q.t > 5 or P.FDoor.held(a) then V.rem[path] = nil
        else
            local k = 1 - math.exp(-20 * math.min(dt or 0.016, 0.1))     -- (world 12-21, beta "a little delayed": 12 -> 20, sent every 0.05 s)
            local top = a.OpenPosition or 0
            local goal = { q.open and top or math.max(0, math.min(top, q[1] + q.v * math.min(now - q.t, 0.2))), q[2], q[3] }
            local left = 0
            for i, f in ipairs(V.F) do
                local c = a[f] or 0
                if i == 1 then left = math.abs(goal[1] - c) end
                a[f] = math.abs(goal[i] - c) < 0.5 and goal[i] or c + (goal[i] - c) * k
            end
            if stale and left < 1 then V.rem[path] = nil end
        end
    end
    if now - V.at < V.EVERY then return end
    V.at = now
    if P.SpawnAt and now - P.SpawnAt < 4 then return end
    local p = pawn()
    -- (LIVE 12-20: "Hand Grabbed Obj L?" stays false with both hands on this handle; a hand that is out = its actor exists)
    local hand = p and (valid(try(function() return p["Extendo Hand L"] end)) or valid(try(function() return p["Extendo Hand R"] end)))
    if not hand and not next(V.mine) then return end
    for _, ps in ipairs(P.Mech.paths or {}) do
        local path, m = ps[1], V.mine[ps[1]]
        if ps[2] == P.Mech.CLS.BP_FloorDoor_C and (hand or m) then
            local a = find_actor(path)
            local pos = a and a.CurrentPosition
            if not pos then V.mine[path] = nil
            else
                local held = V.held(a)
                if held and not m then m = { t = now }; V.mine[path] = m end
                if m then
                    if held or pos ~= m.pos then m.t = now end
                    m.pos = pos
                    Coop.send_event("fdoor", ("%.1f %.1f %.1f %s"):format(pos, a.CurrentFirstHandleRotation or 0, a.CurrentSecondHandleRotation or 0, path))
                    if now - m.t > 0.3 then V.mine[path] = nil end              -- (stands still: the last message was its place)
                end
            end
        end
    end
end)
table.insert(P.Handlers.unload, function() P.FDoor.rem, P.FDoor.mine = {}, {} end)

------------------------------------------------------------------ Chapter 2: the lift at the toy puzzle (games 12-20, bug 14)
-- LIVE 12-20 with real hand pulls: its two levers are HOLD levers (AutoReset): held = the lift moves, let go = it stops. The general lever
-- path pulled the friend's lever down for good (ForcePulledDown) and used up its activation: the friend's lift never moved and his own
-- pulls did nothing any more. Now those levers are no events (P.no_share / P.Lever.apply); the holder sends "lift <dir> <height>" ~10 x a
-- second, friends write CurrentHeight (the blueprint moves the platform from it, with or without a player on it). The friend's lever is
-- only turned (CurrentRotation), never set pulled: nothing is used up. Lowest id leads when two pull.
-- Nobody could call the one shared lift back down (its levers ride on it): a player waiting at the bottom for 4 s while nobody is on the
-- lift gets it down.
P.Lift.BASE = "/Game/Levels/Chapter2/Main_Level_Streaming/water_treatment_conveyor_puzzle.water_treatment_conveyor_puzzle:PersistentLevel."
P.Lift.Z, P.Lift.TOP, P.Lift.at, P.Lift.was = 3240, 1100, 0, 0
function P.Lift.here()                                 -- (its area loaded? from the lever list, no lookups elsewhere)
    local V = P.Lift
    if V.src ~= P.Mech.paths then
        V.src, V.has = P.Mech.paths, false
        for _, ps in ipairs(V.src or {}) do if ps[1]:find(V.LV, 1, true) then V.has = true; break end end
    end
    return V.has
end
function P.Lift.on_it(x, y, z, h) return x > -15625 and x < -15185 and y > 13330 and y < 13775 and z - P.Lift.Z > h - 60 and z - P.Lift.Z < h + 260 end
function P.Lift.waiting(h)                             -- (we stand at the bottom beside the shaft, the lift is up and empty)
    local p = pawn()
    local l = p and try(function() return p:K2_GetActorLocation() end)
    if h < 250 or not l or math.abs(l.X + 15400) > 900 or math.abs(l.Y - 13552) > 900 or math.abs(l.Z - P.Lift.Z - 90) > 150 then return false end
    if l.X > -15645 and l.X < -15165 and l.Y > 13310 and l.Y < 13795 then return false end      -- (under it)
    for _, pl in pairs(Net.players) do
        local x, y, z = tostring(pl.state or ""):match("^(%S+) (%S+) (%S+)")
        x, y, z = tonumber(x), tonumber(y), tonumber(z)
        if x and y and z and (P.Lift.on_it(x, y, z, h) or P.Lift.on_it(x, y, z, 0)) then return false end
    end
    return true
end
Coop.on("lift", function(from, rest)
    local V = P.Lift
    local d, h = tostring(rest):match("^(%-?[01]) (%-?[%d.]+)$")
    d, h = tonumber(d), tonumber(h)
    if not P.Swing.on() or not d or not h or P.old_progress(from) or P.quiet() then return end
    local q, now = V.rem, P.game_time()
    if q and q.from ~= from and q.from < from and now - q.t < 0.5 then return end
    if V.fin and now - V.fin < 1.5 and Net.myid and Net.myid < from and d == 0 then return end    -- (both let go: the lower id's height stays)
    h = math.max(0, math.min(V.TOP, h))
    V.rem = { from = from, t = now, d = d, h = h, v = d ~= 0 and q and q.from == from and math.max(-250, math.min(250, (h - q.h) / math.max(0.07, now - q.t))) or 0 }
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.Lift
    if not P.Swing.on() or not have or P.quiet() or Game.dead or not V.here() then V.rem, V.auto, V.was = nil, nil, 0; return end
    local now = P.game_time()
    if not V.rem and not V.auto and now - V.at < V.EVERY then return end
    if P.SpawnAt and now - P.SpawnAt < 4 then return end
    local L, U, D = find_actor(V.BASE .. "BP_ConveyorControlLift"), find_actor(V.BASE .. "BP_PullLever_2"), find_actor(V.BASE .. "BP_PullLever2")
    if not (L and U and D) then V.rem, V.auto = nil, nil; return end
    dt = math.min(dt or 0.016, 0.1)
    local h = L.CurrentHeight or 0
    local own = U.PulledState == true and U.ForcePulledDown ~= true and 1 or D.PulledState == true and D.ForcePulledDown ~= true and -1 or 0
    local q = V.rem
    if own ~= 0 then V.rem, V.auto, V.low = nil, nil, nil
    elseif q then
        V.auto, V.low = nil, nil
        local goal = math.max(0, math.min(V.TOP, q.h + (now - q.t < 0.3 and q.v * (now - q.t) or 0)))
        local step = (goal - h) * (1 - math.exp(-10 * dt))
        L.CurrentHeight = math.abs(goal - h) < 0.5 and goal or h + math.max(-600 * dt, math.min(600 * dt, step))
        L.PowerUp, L.PowerDown = q.d == 1, q.d == -1                            -- (its sound / gate; moves by itself only with our player on it)
        if q.d ~= 0 then
            local a, o = q.d == 1 and U or D, V.rot
            V.rot = math.min(36, (o and o.d == q.d and o.r or -40) + 200 * dt)
            V.rot = { d = q.d, r = V.rot }
            a.CurrentRotation = math.min(39, V.rot.r + 200 * dt)                 -- (the blueprint turns it back by 200 * dt right after)
        else V.rot = nil end
        if now - q.t > 1.5 or (q.d == 0 and now - q.t > 0.4 and math.abs(q.h - h) < 1) then
            L.PowerUp, L.PowerDown, V.rem, V.rot = false, false, nil, nil
        end
    end
    if V.auto then h = math.max(0, h - 200 * dt); L.CurrentHeight = h end
    if now - V.at < V.EVERY then return end
    V.at = now
    if own ~= 0 then Coop.send_event("lift", ("%d %.1f"):format(own, h))
    elseif V.was ~= 0 then
        V.fin = now
        Coop.send_event("lift", ("0 %.1f"):format(h))
        log("lift: let go at height %.0f: shared", h)
    elseif V.auto then
        Coop.send_event("lift", ("0 %.1f"):format(h))
        if h <= 0 or not V.waiting(math.max(h, 250)) then V.auto = nil end
    elseif not V.rem then
        if not V.waiting(h) then V.low = nil
        elseif not V.low then V.low = now
        elseif now - V.low > 4 then V.auto, V.low = true, nil; log("lift: up and empty, we wait below: coming down") end
    end
    V.was = own
end)
P.Lift.EVERY = 0.1
-- (second 12-23, bug 28 "show him the elevator - not synced", REAL 3 windows): the height was only sent while the lift moved: whoever came
-- later, had died or loaded again had his lift at the bottom while the friends stood on theirs above. Now a freshly loaded lift asks
-- ("liftq") and is put to the friends' height at once ("liftst"); whoever rides sends it every 3 s, a difference is evened out.
Coop.on("liftq", function(from)
    local V = P.Lift
    if not P.Swing.on() or not V.here() or not V.known or P.quiet() or Game.dead then return end
    local L = find_actor(V.BASE .. "BP_ConveyorControlLift")
    if L then Coop.send_to(from, "liftst", ("%.1f 1"):format(L.CurrentHeight or 0)) end
end)
Coop.on("liftst", function(from, rest)
    local V = P.Lift
    local h, f = tostring(rest):match("^([%d.]+) ([01])$")
    h = tonumber(h)
    if not P.Swing.on() or not h or not V.here() or P.old_progress(from) or P.quiet() or V.was ~= 0 or V.rem or V.auto then return end
    h = math.max(0, math.min(V.TOP, h))
    local L = find_actor(V.BASE .. "BP_ConveyorControlLift")
    if not L or math.abs((L.CurrentHeight or 0) - h) < 5 or (f == "0" and L.PlayerInBoundsBox == true and Net.myid and Net.myid < from) then return end
    if L.PlayerInBoundsBox == true then V.rem = { from = from, t = P.game_time(), d = 0, h = h, v = 0 }; return end      -- (we stand on ours: it moves there)
    L.CurrentHeight = h
    log("lift: at height %.0f like %s's", h, Net.players[from] and Net.players[from].name or tostring(from))
end)
table.insert(P.Handlers.tick, function(dt, have)
    local V, now = P.Lift, P.game_time()
    if not P.Swing.on() or not have or P.quiet() or Game.dead or now - (V.st_at or 0) < 1 or (P.SpawnAt and now - P.SpawnAt < 5) then return end
    V.st_at = now
    if not V.here() then V.known, V.asked = nil, nil; return end
    if not V.asked then V.asked = now; Coop.send_event("liftq", "1"); return end
    if not V.known then if now - V.asked > 1.5 then V.known = true end; return end        -- (our own height counts from now on)
    if now - (V.ride_at or 0) < 3 or V.was ~= 0 or V.rem then return end
    V.ride_at = now
    local L = find_actor(V.BASE .. "BP_ConveyorControlLift")
    if L and L.PlayerInBoundsBox == true then Coop.send_event("liftst", ("%.1f 0"):format(L.CurrentHeight)) end
end)
table.insert(P.Handlers.unload, function() local V = P.Lift; V.rem, V.auto, V.low, V.rot, V.was, V.src, V.has, V.known, V.asked = nil, nil, nil, nil, 0, nil, false, nil, nil end)

------------------------------------------------------------------ Chapter 2: the slide under the hole (1.9.7)
-- LIVE 2026-12-17: the slide area (AfterSlide) is loaded by the Intro's TriggerBox_I4 in front of the hole, in each player's own
-- game. A player who reached the hole without crossing it there (after a respawn / F6 / in a crowd) jumped into nothing and fell out
-- of the map. Now: our player is in the office part around the hole (the box of I4 + I5, a little wider) -> the slide area is loaded
-- and shown here too. Only loads, never unloads: the game's own triggers at the bottom of the slide do that.
P.Slide = { at = 0, EVERY = 0.25, X = { -700, 1200 }, Y = { -25900, -24250 }, Z = { 15800, 17600 }, done_gen = -1 }
table.insert(P.Handlers.tick, function(dt, have)
    local V = P.Slide
    if P.CHAPTER ~= 2 or not have or not SYNC_LEVELS or P.quiet() then return end
    local now = P.game_time()
    if now - V.at < V.EVERY then return end
    V.at = now
    if V.done_gen == (P.LevelGen or 0) then return end
    local p = pawn()
    local l = p and try(function() return p:K2_GetActorLocation() end)
    if not l or l.X < V.X[1] or l.X > V.X[2] or l.Y < V.Y[1] or l.Y > V.Y[2] or l.Z < V.Z[1] or l.Z > V.Z[2] then return end
    -- (the slide's level slot is made by that trigger's own event, so before it there is no slot to switch on: run the event for our player)
    V.done_gen = P.LevelGen or 0
    -- (fix 12-18: the slot's map read the way scan_slots does (loaded level's path), not GetWorldAssetPackageFName)
    for _, sl in ipairs(FindAllOf("LevelStreamingDynamic") or {}) do
        if valid(sl) and slot_pkg(sl) == "AfterSlide" and try(function() return sl:IsLevelVisible() end) == true then return end
    end
    P.late(function()                       -- (fix 12-18: level script event = streaming + BP: at the late point)
        local base = "/Game/Levels/Chapter2/Intro_Area_CH2.Intro_Area_CH2:PersistentLevel."
        local lsa, tb, p2 = P.try(StaticFindObject, P.own_script(base .. "Intro_Area_CH2_C_0")), P.try(StaticFindObject, base .. "TriggerBox_I4"), pawn()
        if not (lsa and P.valid(lsa) and tb and P.valid(tb) and p2) then return end
        local ok = pcall(function() lsa["BndEvt__Intro_Area_CH2_TriggerBox_I4_K2Node_ActorBoundEvent_5_ActorBeginOverlapSignature__DelegateSignature"](lsa, tb, p2) end)
        log("at the hole: slide area loaded here (the trigger in front of it was missed) " .. tostring(ok))
    end, "slide area")
end)
------------------------------------------------------------------ Chapter 2: Poppy's scenes for everyone (1.9.7)
-- Beta 12-18 (bug 2/3): Poppy's small scenes (Intro: PoppyIntroCH2New_3 at the power room, PoppyVentHeyThisWayWhatever in the
-- little vent behind the office cover, PoppyLikesTheFancyDoor, PoppyKidnapped) are level sequences started by each player's
-- OWN trigger box (level-script overlaps stay local on purpose): a friend standing next to the one who walked in saw nothing.
-- Now: a Poppy* sequence that starts playing here is sent; a friend whose copy has not played yet and who is within RANGE of
-- it plays it too (the same sequence = Poppy, her voice, her moves). Farther away nothing happens - they meet her themselves
-- when they walk in. Not PoppyFollowThroughVentsSequence: it follows the shared power puzzle (P.Story) by itself.
P.PoppySeq = { at = 0, EVERY = 0.25, paths = nil, gen = -1, list_at = -100, was = {}, sent = {}, mine = {}, want = {},
    RANGE = 3500, KEEP = 30, SKIP = { PoppyFollowThroughVentsSequence = true } }
function P.PoppySeq.on() return P.CHAPTER == 2 and SYNC_ACT end
function P.PoppySeq.name(path) return tostring(path):match("%.([^.]+)$") or "" end
function P.PoppySeq.time(sp) return try(function() return sp:GetCurrentTime().Time.FrameNumber.Value end) end
Coop.on("poppyseq", function(from, rest)
    local S = P.PoppySeq
    if not S.on() or P.old_progress(from) then return end
    local path = tostring(rest or "")
    if #path > 300 or not path:find(":PersistentLevel.", 1, true) or P.PoppySeq.name(path):sub(1, 5) ~= "Poppy" or S.SKIP[P.PoppySeq.name(path)] then return end
    S.want[path] = P.game_time()
    S.sent[path] = true                          -- (the team has seen it: ours is not sent again)
    log("%s started Poppy's scene %s", tostring(from), P.PoppySeq.name(path))
end)
table.insert(P.Handlers.tick, function(dt, have)
    local S = P.PoppySeq
    if not S.on() or not have or P.quiet() then return end
    local now = P.game_time()
    if now - S.at < S.EVERY then return end
    S.at = now
    if not S.paths or S.gen ~= (P.LevelGen or 0) or now - S.list_at > 60 then
        S.paths, S.gen, S.list_at = {}, P.LevelGen or 0, now
        for _, a in ipairs(try(FindAllOf, "LevelSequenceActor") or {}) do
            local pth = valid(a) and fullpath(a)
            local n = pth and P.PoppySeq.name(pth) or ""
            if n:sub(1, 5) == "Poppy" and not S.SKIP[n] and is_level_placed(pth) then S.paths[#S.paths + 1] = pth end
        end
    end
    local spawning = P.SpawnAt and now - P.SpawnAt < 10
    for _, path in ipairs(S.paths) do
        local a = find_actor(path)
        local sp = a and try(function() return a.SequencePlayer end)
        if sp then
            local playing = try(function() return sp:IsPlaying() end) == true
            if playing and not S.was[path] and not S.mine[path] and not S.sent[path] and not spawning and Coop.active() then
                S.sent[path] = true
                Coop.send_event("poppyseq", path)
                log("Poppy's scene %s started here: shared", P.PoppySeq.name(path))
            end
            S.was[path] = playing
        end
    end
    local me
    for path, t0 in pairs(S.want) do
        if now - t0 > S.KEEP then S.want[path] = nil
        else
            local a = find_actor(path)
            local sp = a and try(function() return a.SequencePlayer end)
            if sp then
                local played = try(function() return sp:IsPlaying() end) == true or (P.PoppySeq.time(sp) or 0) > 0
                if played then S.want[path] = nil
                else
                    me = me or (pawn() and try(function() return pawn():K2_GetActorLocation() end))
                    local l = try(function() return a:K2_GetActorLocation() end)
                    if me and l and (me.X - l.X) ^ 2 + (me.Y - l.Y) ^ 2 + (me.Z - l.Z) ^ 2 < S.RANGE ^ 2 then
                        S.want[path], S.mine[path] = nil, true
                        P.late(function()
                            local a2 = find_actor(path)
                            local sp2 = a2 and try(function() return a2.SequencePlayer end)
                            if not sp2 then return end
                            replaying = replaying + 1
                            local ok = pcall(function() sp2:Play() end)
                            replaying = replaying - 1
                            log("friend's Poppy scene %s: played here too (%s)", P.PoppySeq.name(path), tostring(ok))
                        end, "poppy scene")
                    end
                end
            end
        end
    end
end)
table.insert(P.Handlers.unload, function() P.PoppySeq.paths, P.PoppySeq.was, P.PoppySeq.mine = nil, {}, {} end)
table.insert(P.NewGameReset, function() P.PoppySeq.sent, P.PoppySeq.want = {}, {} end)
------------------------------------------------------------------ Chapter 2: the talking cardboard cut-outs (1.9.7)
-- Beta 12-18 (bug 5): the cut-outs with a button (Huggy, Bunzo, Dino, Kissy, Mommy train, sunflower, Candy Cat, PJ, Boogie Bot,
-- Cat Bee: all children of Huggy_Grabpack_cutout_BP_C) say another line on every press ("Current Line" of "Audio Lines", one
-- further after each line). Only the presser heard it. Now a line that starts here (E or grab hand: "Playing Sound" goes on) is
-- sent with its number; a friend within RANGE of the cut-out gets the same number set and the cut-out's own button pressed
-- ("Try Press Button": button moves, voice from the cut-out, the game counts on by itself). Farther away only the number
-- follows, so the next press continues the same row for everyone.
P.CutBtn = { at = 0, EVERY = 0.15, paths = nil, gen = -1, list_at = -100, was = {}, mine = {}, want = {}, RANGE = 4000, KEEP = 2,
    CLASS = "Huggy_Grabpack_cutout_BP_C" }
-- (first 12-23, bug 16 "audible from any distance": the game's own falloff of these voices is 4 m full + 36 m down, i.e. the whole Game Station.
-- A friend's press is only played here within HEAR; beyond that only the line number follows)
P.CutBtn.HEAR = 1500
function P.CutBtn.on() return P.CHAPTER == 2 and SYNC_ACT end
Coop.on("cutbtn", function(from, rest)
    local S = P.CutBtn
    if not S.on() then return end
    local line, path = tostring(rest or ""):match("^(%d+)|(.+)$")
    line = tonumber(line)
    if not line or line > 50 or #path > 300 or not is_level_placed(path) or not path:lower():find("cutout", 1, true) then return end
    S.want[path] = { line = line, t = P.game_time(), from = tostring(from) }
end)
function P.CutBtn.play(path, w)                   -- (late point only)
    local S = P.CutBtn
    local a = find_actor(path)
    local n = a and try(function() return #a["Audio Lines"] end) or 0
    if w.line >= n then return end
    local me = pawn() and try(function() return pawn():K2_GetActorLocation() end)
    local l = try(function() return a:K2_GetActorLocation() end)
    if not me or not l then return end
    if (me.X - l.X) ^ 2 + (me.Y - l.Y) ^ 2 + (me.Z - l.Z) ^ 2 > S.HEAR ^ 2 then
        pcall(function() a["Current Line"] = (w.line + 1) % n end)
        return
    end
    S.mine[path] = P.game_time()                  -- (our copy starts talking because of the friend: not sent back)
    replaying = replaying + 1
    local ok = pcall(function() a["Current Line"] = w.line; a["Try Press Button"](a) end)
    replaying = replaying - 1
    log("friend %s pressed the cut-out %s: line %d played here too (%s)", w.from, path:match("([^.]+)$") or "", w.line, tostring(ok))
end
table.insert(P.Handlers.tick, function(dt, have)
    local S = P.CutBtn
    if not S.on() or not have or P.quiet() then return end
    local now = P.game_time()
    if now - S.at < S.EVERY then return end
    S.at = now
    if not S.paths or S.gen ~= (P.LevelGen or 0) or now - S.list_at > 60 then
        S.paths, S.gen, S.list_at = {}, P.LevelGen or 0, now
        for _, a in ipairs(try(FindAllOf, S.CLASS) or {}) do
            local pth = valid(a) and fullpath(a)
            if pth and is_level_placed(pth) then S.paths[#S.paths + 1] = pth end
        end
    end
    for _, path in ipairs(S.paths) do
        local a = find_actor(path)
        local playing = a and try(function() return a["Playing Sound"] end) == true
        if playing and not S.was[path] and Coop.active() and not (S.mine[path] and now - S.mine[path] < 1.5) then
            local line = try(function() return a["Current Line"] end)
            if type(line) == "number" then
                Coop.send_event("cutbtn", ("%d|%s"):format(line, path))
                log("cut-out %s says line %d: shared", path:match("([^.]+)$") or "", line)
                if S.want[path] and S.want[path].line == line then S.want[path] = nil end   -- (both pressed at once)
            end
        end
        S.was[path] = playing
        if not playing and S.mine[path] and now - S.mine[path] >= 1.5 then S.mine[path] = nil end
    end
    for path, w in pairs(S.want) do
        local a = find_actor(path)
        if not a or now - w.t > S.KEEP then S.want[path] = nil
        elseif try(function() return a["Playing Sound"] end) ~= true then      -- (still talking here: right after it)
            S.want[path] = nil
            P.late(function() P.CutBtn.play(path, w) end, "cut-out line")
        end
    end
end)
table.insert(P.Handlers.unload, function() P.CutBtn.paths, P.CutBtn.was, P.CutBtn.mine, P.CutBtn.want = nil, {}, {}, {} end)
------------------------------------------------------------------ Chapter 2: starts that arrive in a quiet moment (world 12-23)
-- "scene", "momgo", "aoo" (a friend's scene / Mommy / trigger box started) are sent once. A game that was quiet just then - an area loading or
-- being released, 1.5-4 s, with three players far more often than with two - dropped them for good. They wait now until it is over, 8 s at most.
P.Wait1 = { q = {} }
function P.Wait1.wrap(k)
    local h = P.Handlers.event[k]
    if not h then return end
    P.Handlers.event[k] = function(from, rest)
        if P.CHAPTER == 2 and P.quiet() and not Game.dead and not Game.loading then
            local q = P.Wait1.q
            if #q < 40 then q[#q + 1] = { h = h, from = from, rest = rest, k = k, t = P.game_time() } end
            return
        end
        return h(from, rest)
    end
end
P.Wait1.wrap("scene"); P.Wait1.wrap("momgo"); P.Wait1.wrap("aoo")
table.insert(P.Handlers.tick, function(dt, have)
    local q = P.Wait1.q
    if #q == 0 or not have or P.quiet() then return end
    P.Wait1.q = {}
    for _, e in ipairs(q) do
        if P.game_time() - e.t < 8 and Net.players[e.from] and not Game.dead then
            log("%s from player %s waited %.1f s for a quiet moment to end", e.k, tostring(e.from), P.game_time() - e.t)
            pcall(e.h, e.from, e.rest)
        end
    end
end)
table.insert(P.Handlers.unload, function() P.Wait1.q = {} end)
