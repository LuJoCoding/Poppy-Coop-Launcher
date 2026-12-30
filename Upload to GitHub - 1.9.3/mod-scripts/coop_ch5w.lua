-- PoppyCoop - Chapter 5 world sync core (1.9.5): doors, power, levers, puzzle parts, carried things, enemies
--
-- How to add a class: one line in CLASSES below (see the comment there and bugreports/ch5_2026-12-14/reports/CORE.md).
--
-- * Every placed object has the key "<sub-level>:<actor>", e.g. "09-4_Dollhouse_Garage:BP_ReceiverBase_C_6".
-- * Ledger: sub-level -> "<actor>,<field>" -> { v = value, s = sequence number, p = player }. The higher sequence number
--   wins, with the same one the lower player id: every game ends up with the same world, in whatever order the
--   messages came. First sight of an object (area streamed in, reload) = the ledger goes onto it, nothing is sent.
-- * Engine objects are never kept: every access finds the object again by its path and compares the address (even
--   IsValid() on a freed object can crash UE4SS, and pcall doesn't catch that).
-- * Everything runs in slices with a time budget; the object list is only looked up again when the loaded areas change.
--
-- Messages (reliable):
--   w5  "[!]1 <sub-level>;<actor>,<field>,<value>,<seq>,<player>;..."   changes ("!" = catch-up: no popups)
--   w5h "1 <entries> <hash>"   "I have the new world sync, this is what I know" (on join and every 30 s)
--   w5q ""                     "send me yours"     w5e "<entries>"   "that was all"
-- State line token (20 a second, only while something moves):
--   " W5=<sub-level>:<actor>,<distance>,<mine 0|1>,<n1>,<n2>...|<next object>..."
-- Players with an older version (no w5h): get and send "+L <actor> <tag>" in "c5", as before.
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
if not P or P.CHAPTER ~= 5 then return end
-- 12-18 (core): spawned-at-run-time actor names end in a 10-digit number that counts DOWN from 2147483647 - after ~1.5 h
-- it no longer starts with 21474. Same rule as P.spawned_name (coop_world): any _2xxxxxxxxx ending, UAID names excluded.
local function c5_spawned(s) return s:match("_2%d%d%d%d%d%d%d%d%d$") ~= nil and not s:find("UAID_", 1, true) end
local Coop, log, valid, try, Cfg = P.Coop, P.log, P.valid, P.try, P.Config
local nm = P.nm or tostring            -- (keeps names built at run time alive for UE4SS)
local function on(v, def) if v == nil then return def end return v == true or v == "true" end
if not on(Cfg.sync_activations, true) then log("ch5w: world sync is off (sync_activations=false)"); return end

-------------------------------------------------------------------------------------------------- class table
-- CLASSES["<class>"] = {
--   tags  = true,                     -- share the gameplay tags on its NotifyReceiverComponent (field "t.<tag>", 1 / 0)
--   read  = function(a, o) return { open = a.bIsOpen == true and "1" or "0" } end,     -- own fields -> short strings
--   check = { open = "^[01]$" },      -- REQUIRED for every field of read (+ "pose"): pattern a received value must match
--   apply = function(a, field, value, o, quiet) return true end,    -- true = done, false = try again in a second
--   once  = { open = true },          -- field never goes back from "1"
--   kind  = "event" (default) | "continuous" | "live",
--   pose  = function(a, o) return { n1, n2 } end,       -- continuous / live: numbers while it moves
--   put   = function(a, nums, o, dt) end,               -- ...and back (called every frame while a friend moves it)
--   lim   = { { min, max }, { min, max } }, eps = 0.5,  -- limits of these numbers / smallest change that counts
--   find  = true,                     -- it has no NotifyReceiverComponent: look it up by class name
-- }
-- or  = false  (stays local on purpose)      or  = "TODO: what is missing"   (known, not shared yet; logged once)
-- A class not listed takes the line of its nearest parent class (BP_InteractableDoor_BoilerDoor_C -> BP_InteractableDoor_C).
-- "event": the value is sent when it changed. "continuous": as a token while it moves, the end position as field
-- "pose" into the ledger; whoever moves it owns it. "live": tokens only, the nearest player owns it (enemies).
-- UE4SS: a wrong call is NOT caught by pcall and crashes later. Only calls checked in the running game belong here.
-- (review #2, playtest: open_only for every tag line too. A tag a friend's game takes OFF a lever, scanner, valve,
-- tank or receiver must not be taken off here: NotifyTagsEvents then run their deactivation (CloseDoor,
-- DisableHandle) in our game and lock a player who is behind out. The cause replay makes the object really change.)
local TAGS = { tags = true, open_only = true }
-- Doors: only OPENING / UNLOCKING is shared (tags added). A door that closes or locks at a friend's (his game closed
-- it behind him, a chase trigger slammed it: 07 #52730, 10 #27444/#33266, 11 keypad rooms, 12 battery room) stays as
-- it is here: we may still be on the other side, and a shared close/lock would lock us out for good (LEVELS_B 5.3).
-- The safe choice over "share it when we are on the same side": which side of a door a player is on can't be
-- read reliably (sub-level, sequences that teleport), and a door left open costs nothing.
local DOOR = { tags = true, open_only = true, fast = true }
-- InteractableDoor: LEVELS_A found that NO tag is ever set when it opens, and tags do nothing on it (01 door 3816).
-- Its state is bIsOpen; the verified calls are Notify_UnlockDoor / Notify_OpenDoorForward. Closing is never shared.
local IDOOR = { open_only = true, fast = true, check = { open = "^[01]$" },   -- (fast: 12-18 #42, see door_tick)
    read = function(a) return { open = a.bIsOpen == true and "1" or "0" } end,
    apply = function(a, field, v)
        if field ~= "open" or v ~= "1" or a.bIsOpen == true or a.IsPermanentlyLocked == true then return true end
        if a["Is Locked"] == true then a:Notify_UnlockDoor() end
        a:Notify_OpenDoorForward()
        return true
    end }
local CLASSES = {
    -- Shared through their tags. CHECKED in the game: adding the tag opens the door there (1.7.5 test, one door).
    -- The others were shared the same way since 1.7.5 (name filter); their effect is not checked one by one.
    BP_InteractableDoor_C = IDOOR, BP_InteractableDoor_MusicRoomSecret2_Blueprint_C = IDOOR,
    BaseDoor = DOOR, BP_LabDoorTest_C = DOOR,
    -- airlocks, elevators, chase doors: opened and closed by the player's own triggers (LEVELS_A: keep local)
    BP_SlidingDoor_C = false, BP_Pressure_ElevatorDoors_C = false,
    -- (playtest 2: the 04 elevator shaft's pressure buttons are child actors of those local elevator doors, nothing is
    -- wired to them, and their native class is Actor: reading them built a map of all ~3500 actors = an 8 ms hitch
    -- every 5 s in 04)
    BP_PressureButton_C = false,
    HandScannerBase = TAGS, ButtonBase = TAGS, PivotLockedMoveableBase = TAGS, ReceiverBase = TAGS,
    BP_BiggBatteryReceiver_C = TAGS, BP_ValveWheel_C = TAGS, BP_LabratoryValveWheel_C = TAGS,
    BP_ConductiveActor_C = TAGS, BP_ConductivePanel_C = TAGS, BP_PSIShatter_Panel_C = TAGS, BP_BreakableVent_C = TAGS,
    BP_PowerCable_C = TAGS, BP_Blockout_StatusLight_C = TAGS, BP_Breakable_TreeNode_C = TAGS, BP_Keypad_GameplayLocker_C = TAGS, VHSPlayerBase = TAGS,
    BasicPowerPoleBase = TAGS, BasicPowerReceiverBase = TAGS, BasicPowerSourceBase = TAGS,
    -- (12-18 #41: the 05-14 elevator (BP_ElevatorKit_4x4M_C, the only ElevatorBase in CH5) shared its tags: the friend's
    -- ride put his tags on ours while we were still outside - in the beta our door then stayed open and the elevator never
    -- left ("my door isnt closing ... there is a barrier"). LEVELS_A: keep local - each player's own lights/trigger run it.)
    ElevatorBase = false,
    PPKeycardReaderBase = TAGS, PPConveyorBeltBase = TAGS, JumpPad = TAGS,
    -- (playtest 2: 04 PlatformCrane 8511 - nothing is wired to it, its tags are look only, and its native class is Actor:
    -- every read built a map of ~3500 actors = 9-10 ms. Its real state is a spline position, like the crane hook)
    BP_Pressure_SlidingPlatform_C = "TODO: spline position (tags alone do nothing)",
    BP_Carriable_Limon_C = TAGS, BP_Carriable_Coin_C = TAGS, BP_Carriable_Teapot_C = TAGS,
    -- (playtest 2: the magnetic surfaces are NOT shared any more. No NotifyTagsEvent in 05-12 reads their tags (static
    -- graph_05/06 + wiring_07..12), so their tags were look only - and their native class is StaticMeshActor: in 05
    -- (19 of them) every read built a map of ~12800 actors, part of a 35-38 ms hitch)
    BP_MagneticSurface_HexG_C = false, BP_MagneticSurface_HexH_C = false, BP_MagneticSurface_HexI_C = false,
    BP_MagneticSurface_TapeA_C = false, BP_MagneticSurface_TapeB_C = false, BP_MagneticSurface_TapeG_C = false,
    BP_MagneticSurface_Tape_CloudSupport_C = false, BP_MagneticSurface_Tape_CloudCatwalk_C = false,

    -- Known, not shared yet: no checked call for them (LEVELS_A.md / LEVELS_B.md fill this in).
    CarriableBase = "TODO: carried object: position / seated (CarriableState, bIsBeingCarried), not its tags alone",
    BP_Moveable_C = "TODO: crates: position while pulled, end position",
    RemoveableObjectBase = "TODO: pulled off / removed",
    SequentialPuzzleManager = "TODO: puzzle progress (1.9.3: half a puzzle in the friend's game made it unfinishable)",
    BP_LightStation_C = "TODO: LightOn", BP_HidingOutimal_C = "TODO: scampered away (opens doors in level 03)",
    BP_BurnableRope_C = "TODO: burnt (the 09 Dolly rope is replayed by a RULE below)",
    BP_PianoKeySingle_C = "TODO", BP_DollhousePivotWall_C = "TODO: angle", BP_RotateWall_Garage_C = "TODO: angle",
    BP_ClamshellBed_C = "TODO", BP_JeweleryCase_C = "TODO", BP_Gramaphone_C = "TODO", BP_RotatableCloud_C = "TODO: angle",
    BP_PressurizedCloud_C = "TODO", BP_BunsenBurner_C = "TODO", BP_PullableArchives_C = "TODO: spline position",
    -- replayed by the RULES below (cause, not state): 10 LynchPin, 11 beaker, 08 truck
    BP_LynchPin_C = false, BP_ExplodingBeaker_C = false, BP_IceCreamTruck_C = false,
    BP_PullableCraneHook_C = "TODO: spline position", BP_ToySeatManager_C = "TODO: seated toys",
    BP_GenericLocomotion_C = "TODO: enemy / character: owner = nearest player (kind live)",

    -- Local on purpose: they start cutscenes, sounds, teleports, deaths around the player who walks in, or are looks.
    NotifyTrigger = false, NotifyInteractable = false, LevelSequenceTrigger = false, VolumeBase = false, GlowbyActor = false,
    BP_LevelSequence_PuzzleEventTimer_C = false, BP_TrainCarRedGas_PuzzleEventTimer_C = false, BP_PuzzleEventTimer_C = false,
    BP_LightMain_C = false, BP_CutOut_C = false, PatrolObject = false, BP_StaticBreakables_Basic_C = false,
    BP_DarknessVolumes_C = false, BP_Glowby_Blacklight_Decal_C = false, BP_MusicHorn_C = false, ItemBase = false,
    PoppyCharacter = false,
    -- BANNED from sharing: per player. A friend's countdown, blackout round, strike or warning must never start
    -- or kill anything here (LEVELS_B 5.4); keypad codes are random per game (LabCodeManager): never shared.
    BP_LilyCountdownKill_C = false, BP_LilyBlackoutManager_C = false, BP_Lv9_RestrictedActions_Manager_C = false,
    BP_MainHallMonitor_C = false, BP_LilySilentKill_C = false, BP_LilyJumpscare_Trigger_C = false,
    BP_LabCodeManager_C = false,
}

-- gameplay tags that may be shared (short names on the wire). Other tags of the two families are taken too, at most
-- EXTRA_TAGS different ones per session: every new name stays in the engine's name table for ever.
-- (Door.Close / Door.Lock are NOT in it and never shared: see DOOR above. Codes L and C stay unused.)
local TAG_CODE = { A = "WorldAssets.GameplayEvent.Activated", P = "WorldAssets.GameplayEvent.Powered",
    U = "WorldAssets.GameplayEvent.Door.Unlock", O = "WorldAssets.GameplayEvent.Door.Open",
    S = "Interaction.State.Shattered", H = "Interaction.State.Heated", D = "Interaction.State.Damaged",
    B = "Interaction.State.BurnComplete" }
local CODE_OF = {}
for k, v in pairs(TAG_CODE) do CODE_OF[v] = k end
local EXTRA_TAGS, extra_n, Extra = 40, 0, {}
-- closing / locking tags: never shared, whatever the object (a friend behind us would be locked out)
local function closing(tag) return tag:find("Door%.Close") or tag:find("Door%.Lock") or tag:find("PermaLock") or tag:find("ForceClose") end
local function family(tag)
    if closing(tag) then return false end
    return #tag <= 80 and (tag:match("^WorldAssets%.GameplayEvent%.[%a][%w_%.]*$") or tag:match("^Interaction%.State%.[%a][%w_%.]*$")) ~= nil
end
-- tag -> field name ("t.A" / "t.<whole tag>") or nil = not shared
local function tag_field(tag)
    if CODE_OF[tag] then return "t." .. CODE_OF[tag] end
    return family(tag) and "t." .. tag or nil
end
-- field -> tag; nil = not allowed (remote = it came from the network: counts against EXTRA_TAGS)
local function field_tag(field, remote)
    local t = field:match("^t%.(.+)$")
    if not t then return nil end
    if TAG_CODE[t] then return TAG_CODE[t] end
    if not family(t) then return nil end
    if remote and not Extra[t] then
        if extra_n >= EXTRA_TAGS then return nil end
        extra_n = extra_n + 1
        Extra[t] = true
    end
    return t
end

------------------------------------------------------------------------------------------------------ settings
local READ_MS, APPLY_MS, INBOX_MS, NAME_MS = 1.0, 1.5, 1.5, 25   -- time budget per frame of each part
-- (NAME_MS: playtest - the whole FindAllOf list is named in the frame it was fetched. Before, 2.5 ms per frame meant
-- a new FindAllOf (7-13 ms) for every few objects: level 09 scanned for over a minute with 16-19 ms spikes)
local SLOW_MS = 4                    -- one part longer than this in one frame: a log line (at most every 10 s)
local ROUND = 1.0                    -- s: every object is read about this often (playtest: 0.5 -> 1.0, perf)
local SETTLE = 2.0                   -- s after a level load before the first look (the game restores its save first)
local SCAN_GAP = 0.3                 -- s between two lookups (one FindAllOf each, several ms)
local SCAN_SAFETY, SCAN_BLIND = 120, 10  -- s: look again anyway / when the loaded areas can't be read
                                         -- (playtest 2: 30 -> 120: each safety pass is one FindAllOf = 8-21 ms hitch in 04
                                         -- with all areas; area changes start a scan by themselves)
local INBOX_MAX = 4000
local LEDGER_MAX = 20000             -- entries in all (review #17: 4000 could fill up in a long run - 12 levels with
                                     -- 200-400 each - and then the late levels stopped syncing; ~2 MB of Lua tables)
local SEND_PER_TICK = 80
local FIGHT_N, FIGHT_S, BLOCK_S = 3, 60, 120
local TOKEN_BYTES = 300              -- our share of the state line
local NEAR_MOVE = 2500               -- units: continuous things closer than this are watched 10 times a second
local HYST = 300                     -- units another player must be nearer to take an enemy over
local STALE = 2.5                    -- s: a friend's token older than this doesn't count (an unchanged line comes once a second)
local LET_GO = 1.5                   -- s after a friend let go of a thing: it still settles here, that isn't us

local W = { gen = 0, classes = CLASSES, objs = {}, stats = { sent = 0, recv = 0, applied = 0, rejected = 0, slow = 0 } }
P.W5 = W
local stats = W.stats
local function clock() return os.clock() end
local function gtime() return P.game_time and P.game_time() or os.clock() end
local Logged = {}
local function log1(key, fmt, ...) if not Logged[key] then Logged[key] = true; log("ch5w: " .. fmt, ...) end end
local slow_at = -100
local TKEY = setmetatable({}, { __index = function(t, k) local v = "w5_" .. k; t[k] = v; return v end })   -- (review #18)
local function timed(what, f, ...)
    local c0 = clock()
    local ok, err = pcall(f, ...)
    if not ok then log1("err " .. what .. tostring(err), "%s: %s", what, tostring(err)) end
    local ms = (clock() - c0) * 1000
    local S = P.Perf and P.Perf.sec
    if S then local k = TKEY[what]; S[k] = (S[k] or 0) + ms / 1000 end
    if ms > SLOW_MS then
        stats.slow = stats.slow + 1
        if clock() - slow_at > 10 then slow_at = clock(); log("slow: ch5w %s %.1f ms", what, ms) end
    end
end
local function my_map() return P.Game and P.Game.map or "?" end
local function friends_here() for id in pairs(P.Net.players or {}) do if id < 900 then return true end end return false end
-- nobody here for 5 minutes (not just a dropped connection): our own world is the truth, see read_one
local friend_at = -1000
local function alone() if friends_here() then friend_at = gtime() end return gtime() - friend_at > 300 end

------------------------------------------------------------------------------------------------------- objects
local Objs = W.objs        -- key -> { key, sub, name, cls, def, path, addr, cpath, caddr, seen, born }
local Ring, RingAt = {}, 1 -- keys, read round robin
local Known = {}           -- address of a component / actor -> key, or false = not ours (cleared when areas change)
local ByName = {}          -- actor name -> key (for old-version messages)

local function again(path, addr)
    if not path then return nil end
    local o = try(StaticFindObject, path)
    if not valid(o) or try(function() return o:GetAddress() end) ~= addr then return nil end
    return o
end
-- Playtest perf fix: StaticFindObject (again) costs ~2.8 ms per call in this UE 5.6 build, and it ran twice per
-- object read: 20 ms of every frame in level 09. The actor now comes from coop_ch5's per-frame map of live actors of
-- its NATIVE class (GetAllActorsOfClass, cheap; o.ncls), its receiver component from the actor. again() stays only
-- as the fallback (no native class known) and for rare one-off lookups.
local F = P.C5F
local NRC = "/Script/NotifySystem.NotifyReceiverComponent"
-- (playtest 2: a native class with > 2500 live actors (05: Actor ~15000 = a 35 ms map, StaticMeshActor ~12800):
-- the two path lookups (StaticFindObject, ~2.8 ms each) are cheaper than its map - in reads AND applies)
local function slow(o) return (F.size[o.ncls] or 0) > 2500 end
-- the actor of an object, found again (nil = gone)
function W.fresh(o)
    if o.ncls and F and not slow(o) then local a = F.actor(o.ncls, o.addr); if a ~= nil then return a or nil end end
    return again(o.path, o.addr)
end
function W.find(key) return Objs[key] end
local function comp_of(o)
    if o.ncls and F and o.caddr and not slow(o) then
        local a = F.actor(o.ncls, o.addr)
        if a == false then return nil end                -- (the actor is gone)
        local cc = a and F.class(NRC)
        local c = cc and try(function() return a:GetComponentByClass(cc) end)
        if valid(c) and try(function() return c:GetAddress() end) == o.caddr then return c end
    end
    return again(o.cpath, o.caddr)
end

local function forget(o)
    Objs[o.key] = nil
    if ByName[o.name] == o.key then ByName[o.name] = nil end
    if o.addr and Known[o.addr] == o.key then Known[o.addr] = nil end
    if o.caddr and Known[o.caddr] == o.key then Known[o.caddr] = nil end
end
W.forget = forget

-- "<class> /Game/.../09-4_X.09-4_X:PersistentLevel.Name" -> sub-level, name, path
local function parse_actor(path)
    local sub, name = path:match("([%w_%-]+)%.[%w_%-]+:PersistentLevel%.([%w_%-]+)$")
    if not sub or #sub > 60 or #name > 120 or not sub:match("^%d%d") then return nil end
    if c5_spawned(name) then return nil end              -- spawned at run time: differs per game
    return sub, name
end
local DefOf = {}           -- class name -> { def, name of the line }  (false = not shared)
local function def_of(a)
    local c = try(function() return a:GetClass() end)
    if not valid(c) then return nil end
    local first = try(function() return c:GetFName():ToString() end)
    if not first then return nil end
    if DefOf[first] ~= nil then return DefOf[first], first end
    local res, n = false, first
    for _ = 1, 12 do
        local d = CLASSES[n]
        if d ~= nil then
            if type(d) == "table" then res = d
            elseif type(d) == "string" then log1("todo " .. first, "%s is not shared yet (%s)", first, d) end
            break
        end
        c = try(function() return c:GetSuperStruct() end)
        if not valid(c) then break end
        n = try(function() return c:GetFName():ToString() end) or "?"
        if n == "Actor" or n == "?" then log1("unlisted " .. first, "class %s is not in the class table (stays local)", first); break end
    end
    DefOf[first] = res
    return res, first
end
local function add_object(path, addr, def, cls, cpath, caddr, ncls)
    local sub, name = parse_actor(path)
    if not sub then return false end
    local key = sub .. ":" .. name
    local old = Objs[key]
    if old then forget(old) end
    Objs[key] = { key = key, sub = sub, name = name, cls = cls, def = def, path = path, addr = addr, cpath = cpath, caddr = caddr, ncls = ncls }
    if not (old and old.inring) then Ring[#Ring + 1] = key end
    Objs[key].inring = true
    ByName[name] = key
    Known[addr] = key
    if caddr then Known[caddr] = key end
    return key
end

-- which areas are loaded ----------------------------------------------------------------------------------
-- (checked live: MobLevelStreamingSubsystem.CurrentSectionTag, LevelStreaming:IsLevelVisible())
local Sec = { at = -100, sys = nil, lv = nil, i = 0, vis = {}, sig = nil, ok = false }
local Scan = { want = nil, todo = nil, at = -100, full = -100 }
local function rescan(delay, why)
    local t = gtime() + delay
    if not Scan.want or t > Scan.want then Scan.want = t end
    Scan.why = why
end
W.rescan = rescan
-- Playtest perf fix: the LevelStreaming objects are read through the world of our pawn (fresh every frame) and the
-- section from the MobLevelStreamingSubsystem of the GameInstance (lives as long as the game, like main.lua's cached
-- GameInstance). Before, 3-4 StaticFindObject every 0.1 s = 12 ms each time (w5_areas 3.4-5 ms of every frame).
local function section_tick()
    local t = gtime()
    if t - Sec.at < 0.1 then return end
    Sec.at = t
    local pw = P.Game and P.Game.pawn
    local w = valid(pw) and try(function() return pw:GetWorld() end)
    local sl = w and try(function() return w.StreamingLevels end)
    local n = sl and try(function() return #sl end) or 0
    local vis = {}
    for i = 1, math.min(n, 200) do
        vis[i] = try(function() return sl[i]:IsLevelVisible() end) == true and "1" or "0"
    end
    local sig = n .. ":" .. table.concat(vis)
    if Sec.sig ~= sig then Sec.sig = sig; Sec.changed = true end
    if not Sec.sys and t - (Sec.sys_at or -100) > 10 then
        Sec.sys_at = t
        local x = try(function() return FindFirstOf("MobLevelStreamingSubsystem") end)
        if valid(x) and (try(function() return x:GetFullName() end) or ""):find("GameInstance", 1, true) then Sec.sys = x end
    end
    local s = Sec.sys
    local tag = s and try(function() return s.CurrentSectionTag.TagName:ToString() end) or nil
    if tag and tag ~= W.section then W.section = tag; Sec.changed = true end
    Sec.ok = tag ~= nil or n > 0
    if Sec.changed then
        Sec.changed = false
        W.gen = W.gen + 1
        for a, k in pairs(Known) do if k == false then Known[a] = nil end end   -- (a freed address can be another object now)
        rescan(0.5, "areas changed")
    end
end
-- one lookup per call. Receivers first (covers every class with tags), then the classes with find = true
local function scan_tick()
    local t = gtime()
    if not Scan.todo then
        if not Scan.want and t - Scan.full > (Sec.ok and SCAN_SAFETY or SCAN_BLIND) then
            for a, k in pairs(Known) do if k == false then Known[a] = nil end end
            rescan(0, "safety")
        end
        if not Scan.want or t < Scan.want then return end
        Scan.want, Scan.full = nil, t
        Scan.todo = { "NotifyReceiverComponent" }
        for c, d in pairs(CLASSES) do if type(d) == "table" and d.find then Scan.todo[#Scan.todo + 1] = c end end
    end
    if t - Scan.at < SCAN_GAP then return end
    Scan.at = t
    local what = Scan.todo[1]
    if not what then Scan.todo = nil; return end
    local list = try(function() return FindAllOf(what) end) or {}
    local c0, more, isc = clock(), false, what == "NotifyReceiverComponent"
    for _, x in ipairs(list) do
        local addr = try(function() return x:GetAddress() end)
        if addr and Known[addr] == nil then
            if (clock() - c0) * 1000 > NAME_MS then more = true; break end
            Known[addr] = false
            local path = valid(x) and (try(function() return x:GetFullName() end) or ""):match("^%S+ (.+)$")
            local apath = path and (isc and path:match("^(.+:PersistentLevel%.[^%.]+)%.[^%.]+$") or not isc and path) or nil
            local sub, name = nil, nil
            if apath then sub, name = parse_actor(apath) end
            if sub then
                -- (playtest: the owner of the component found just now, not StaticFindObject = 2.8 ms each)
                local a = isc and try(function() return x:GetOwner() end) or x
                if isc and valid(a) and try(function() return a:GetFName():ToString() end) ~= name then a = try(StaticFindObject, apath) end
                -- (the cause replay below looks for its objects here: true = it handles this one, no tag sharing)
                local mine = valid(a) and W.on_actor and W.on_actor(sub, name, apath, a, isc and path or nil, isc and addr or nil)
                if valid(a) and not mine then
                    local def, cls = def_of(a)
                    if def then
                        local aaddr = try(function() return a:GetAddress() end)
                        local have = Known[aaddr]
                        if isc or not have then add_object(apath, aaddr, def, cls, isc and path or nil, isc and addr or nil, F and F.native_of(a)) end
                    end
                end
            end
        end
    end
    if not more then
        table.remove(Scan.todo, 1)
        if #Scan.todo == 0 then
            Scan.todo = nil
            local n = 0
            for _ in pairs(Objs) do n = n + 1 end
            if n ~= W.count then W.count = n; log("ch5w: %d shared objects here (%s, section %s)", n, tostring(Scan.why), tostring(W.section)) end
            -- (playtest perf: objects of one native class are read one after the other, so its per-frame actor map
            -- is made once per round: StaticMeshActor = 1600 actors in 09, 3 ms)
            table.sort(Ring, function(x, y)
                local a, b = Objs[x], Objs[y]
                local ca, cb = a and a.ncls or "", b and b.ncls or ""
                if ca ~= cb then return ca < cb end
                return x < y
            end)
            RingAt = 1
        end
    end
end

-------------------------------------------------------------------------------------------------------- ledger
local Ledger = {}          -- sub-level -> { "<actor>,<field>" -> { v, s, p } }
W.ledger = Ledger
local LedgerN, Hash, Seq = 0, 0, 0
local function hash_of(sub, k, e)
    local h = 5381
    local s = sub .. k .. "=" .. e.v .. "," .. e.s .. "," .. e.p
    for i = 1, #s do h = (h * 33 + s:byte(i)) & 0xffffffff end
    return h
end
local function put(sub, k, v, s, p)
    local L = Ledger[sub]
    if not L then L = {}; Ledger[sub] = L end
    local e = L[k]
    if e then Hash = (Hash - hash_of(sub, k, e)) & 0xffffffff
    else
        if LedgerN >= LEDGER_MAX then log1("full", "ledger full (%d entries) - new objects are not shared any more", LEDGER_MAX); return nil end
        LedgerN = LedgerN + 1
    end
    e = { v = v, s = s, p = p }
    L[k] = e
    Hash = (Hash + hash_of(sub, k, e)) & 0xffffffff
    if s > Seq then Seq = s end
    return e
end
local function drop(sub, k)
    local L = Ledger[sub]
    local e = L and L[k]
    if e then Hash = (Hash - hash_of(sub, k, e)) & 0xffffffff; LedgerN = LedgerN - 1; L[k] = nil end
end
function W.get(key, field)
    local sub, name = key:match("^([^:]+):(.+)$")
    local e = sub and Ledger[sub] and Ledger[sub][name .. "," .. field]
    return e and e.v
end
function W.entry(key, field)
    local sub, name = key:match("^([^:]+):(.+)$")
    return sub and Ledger[sub] and Ledger[sub][name .. "," .. field] or nil
end
-- true = it is news
local function merge(sub, name, field, v, s, p, def)
    local k = name .. "," .. field
    local e = Ledger[sub] and Ledger[sub][k]
    if e then
        if s < e.s or (s == e.s and (p > e.p or p == e.p and v <= e.v)) then return false end
        if def and def.once and def.once[field] and e.v == "1" and v ~= "1" then return false end
    end
    return put(sub, k, v, s, p) ~= nil
end
-- is this value allowed for this class? (def nil = object not loaded here: general form only)
-- fields of the cause replay (not states of the object): "w.<delegate>" = how often it fired, "code" = keypad code
-- (sent after a success only), "bat" = which battery sits in a battery receiver. Never put onto the object.
local AUX = { code = "^%d%d?%d?%d?%d?%d?%d?%d?%d?%d?%d?%d?$", bat = "^%d+$" }
local function aux_field(field) return field:sub(1, 2) == "w." or AUX[field] ~= nil end
W.aux_field = aux_field
local function value_ok(def, field, v, remote)
    if #field > 90 or #v > 60 or not v:match("^[%w_%.%-]+$") then return false end
    if field:sub(1, 2) == "w." then return #field <= 64 and field:match("^w%.[%w_%.]+$") ~= nil and v:match("^%d%d?%d?%d?$") ~= nil end
    if AUX[field] then return #v <= 12 and v:match(AUX[field]) ~= nil end
    if field:sub(1, 2) == "t." then
        return (v == "1" or v == "0") and (not def or def.tags == true) and field_tag(field, remote) ~= nil
    end
    if not field:match("^%a[%w_]*$") or #field > 16 then return false end
    if not def then return true end
    local c = def.check and def.check[field]
    if type(c) == "function" then return c(v) == true end
    return type(c) == "string" and v:match(c) ~= nil
end

------------------------------------------------------------------------------------------------------- sending
local Outbox = {}          -- { sub, text }
local Old = {}             -- player id -> { at, new = true/false, n, h, last }   (what we know about the others' version)
local function to_old(name, field, v)
    local tag = field_tag(field)
    if not tag then return end
    if v ~= "1" then return end                          -- (review #20: a removal closed doors / undid power at 1.9.1 / 1.9.4)
    for id, o in pairs(Old) do
        if o.new == false then Coop.send_to(id, "c5", "+L " .. name .. " " .. tag) end
    end
end
local function entry_text(name_field, e) return ("%s,%s,%d,%d"):format(name_field, e.v, e.s, e.p) end
local function flush()
    if #Outbox == 0 then return end
    if not Coop.active() or not friends_here() then Outbox = {}; return end
    local n = math.min(#Outbox, SEND_PER_TICK)
    local i = 1
    while i <= n do
        local sub, list = Outbox[i][1], {}
        while i <= n and Outbox[i][1] == sub do list[#list + 1] = Outbox[i][2]; i = i + 1 end
        Coop.send_list(nil, "w5", "1 " .. sub .. ";", list)
    end
    stats.sent = stats.sent + n
    local rest = {}
    for k = n + 1, #Outbox do rest[#rest + 1] = Outbox[k] end
    Outbox = rest
end
-- (12-30: while the line is down our id is -1, and "-1" is no valid entry for the others: what we did meanwhile never reached them)
function W.me() return math.max(P.Net.myid or 0, 0) end
-- our own change of an object: into the ledger and to everyone
function W.put(key, field, v)
    local sub, name = key:match("^([^:]+):(.+)$")
    local o = Objs[key]
    v = tostring(v)
    if not sub or not value_ok(o and o.def, field, v) then log1("own " .. field, "value %s of %s is not allowed by its class line", v, field); return false end
    local e = put(sub, name .. "," .. field, v, Seq + 1, W.me())
    if not e then log1("full", "ledger full (%d entries)", LEDGER_MAX); return false end
    e.mine = true                                          -- (modreview2 12-23: ours, whatever id we have later; not sent)
    if o and o.seen then o.seen[field] = v end
    Outbox[#Outbox + 1] = { sub, entry_text(name .. "," .. field, e) }
    to_old(name, field, v)
    return true
end

------------------------------------------------------------------------------------------------------ applying
local Apply, AHead, ATail = {}, 1, 0     -- queue Apply[AHead..ATail] of { key, field, quiet, n = tries }
local Queued = {}              -- "key field" -> true
local Later = {}               -- tries again: { at, entry }
local Remote = {}              -- "key field" -> clock of the last friend's change applied here
local Fight, Blocked = {}, {}
local function queue(key, field, quiet, n)
    local q = key .. " " .. field
    if Queued[q] then return end
    Queued[q] = true
    ATail = ATail + 1
    Apply[ATail] = { key, field, quiet, n = n or 0 }
end
local function has_tag(c, tag)
    local r = false
    pcall(function() c.LocalTags.GameplayTags:ForEach(function(_, e) if e:get().TagName:ToString() == tag then r = true end end) end)
    return r
end
-- puts the ledger's value onto the object. true = done (or nothing to do), false = try again
local function apply_one(o, field, quiet)
    local v = W.get(o.key, field)
    if v == nil then return true end
    if not value_ok(o.def, field, v, false) then
        stats.rejected = stats.rejected + 1
        drop(o.sub, o.name .. "," .. field)
        return true
    end
    -- (review #17: a tag name over the EXTRA_TAGS limit stays in the ledger - both ledgers stay equal, no endless
    -- repair - it is only not put onto the object here: every new FName stays in the engine for ever)
    if field:sub(1, 2) == "t." and not field_tag(field, true) then log1("extra " .. field, "tag %s not applied (more than %d extra tag names)", field, EXTRA_TAGS); return true end
    local tag = field_tag(field)
    if v ~= "1" and o.def.open_only then return true end           -- a door is never closed by a friend (DOOR)
    if tag then
        local c = comp_of(o)
        if not c then return false end
        if v == "1" and W.tag_cause then W.tag_cause(o, tag) end   -- (playtest 2: vents / tree nodes without a wire)
        if has_tag(c, tag) ~= (v == "1") then
            local arg = { TagName = FName(nm(tag)) }
            if v == "1" then c:AddLocalTag(arg) else c:RemoveLocalTag(arg) end
            stats.applied = stats.applied + 1
        end
    else
        local a = W.fresh(o)
        if not a then return false end
        if o.seen and o.seen[field] == v then return true end
        if field == "pose" and o.def.put then
            local nums = {}
            for n in v:gmatch("[^_]+") do nums[#nums + 1] = tonumber(n) end
            for i, l in ipairs(o.def.lim or {}) do
                if #nums ~= #o.def.lim or nums[i] < l[1] or nums[i] > l[2] then
                    stats.rejected = stats.rejected + 1
                    drop(o.sub, o.name .. ",pose")
                    return true
                end
            end
            o.def.put(a, nums, o, nil)
            o.last = nums
        elseif not o.def.apply or o.def.apply(a, field, v, o, quiet) == false then return false end
        stats.applied = stats.applied + 1
    end
    if o.seen then o.seen[field] = v end                  -- so the next read doesn't send it back
    Remote[o.key .. " " .. field] = clock()
    return true
end
local function apply_tick()
    local t = gtime()
    for i = #Later, 1, -1 do
        local l = Later[i]
        if t >= l[1] then
            table.remove(Later, i)
            queue(l[2][1], l[2][2], l[2][3], l[2].n)
        end
    end
    local c0 = clock()
    while AHead <= ATail do
        local e = Apply[AHead]
        Apply[AHead] = nil
        AHead = AHead + 1
        Queued[e[1] .. " " .. e[2]] = nil
        local o = Objs[e[1]]
        if o and o.seen then                             -- (not loaded / not read yet: done at first sight)
            local ok, r = pcall(apply_one, o, e[2], e[3])
            if not ok then log1("apply " .. o.cls .. e[2], "%s %s: %s", o.cls, e[2], tostring(r))
            elseif r == false then
                e.n = e.n + 1
                if e.n < 10 then Later[#Later + 1] = { t + 1, e }
                else log1("gave up " .. e[1] .. e[2], "%s %s could not be set here", e[1], e[2]) end
            end
        end
        if (clock() - c0) * 1000 > APPLY_MS then break end
    end
    if AHead > ATail then Apply, AHead, ATail = {}, 1, 0 end
end

------------------------------------------------------------------------------------------------------- reading
local function read_state(o, a)
    local cur = {}
    if o.def.tags and o.cpath then
        local c = comp_of(o)
        if not c then return nil end
        local ok = pcall(function()
            c.LocalTags.GameplayTags:ForEach(function(_, e)
                local f = tag_field(e:get().TagName:ToString())
                if f then cur[f] = "1" end
            end)
        end)
        if not ok then return nil end
    end
    if o.def.read then
        local ok, r = pcall(o.def.read, a, o)
        if not ok or type(r) ~= "table" then log1("read " .. o.cls, "%s: %s", o.cls, tostring(r)); return nil end
        for f, v in pairs(r) do cur[f] = tostring(v) end
    end
    return cur
end
local function local_change(o, field, v)
    local q = o.key .. " " .. field
    local t = clock()
    if Blocked[q] then return end                          -- (looked at again when the block ends)
    if Remote[q] and t - Remote[q] < 5 and W.get(o.key, field) ~= v then
        -- the two games undo each other (a friend's change applied here, our game takes it back at once)
        local f = Fight[q]
        if not f or t - f.t0 > FIGHT_S then f = { n = 0, t0 = t }; Fight[q] = f end
        f.n = f.n + 1
        if f.n >= FIGHT_N then
            Blocked[q], Fight[q] = t + BLOCK_S, nil
            log("ch5w: %s - the games keep undoing each other: kept local for 2 minutes", q)
            return
        end
    end
    if W.get(o.key, field) == v then return end
    -- (review #13: an open-only "0" is never sent: the ledger keeps the "1", so a friend whose area streams in later
    -- still gets the door open / the tag added, even when ours closed again by itself)
    if o.def.open_only and v ~= "1" and field ~= "pose" then return end
    if o.def.once and o.def.once[field] and v ~= "1" and W.get(o.key, field) == "1" then queue(o.key, field, true); return end
    W.put(o.key, field, v)
end
local function read_one(o)
    local a = W.fresh(o)
    if not a then forget(o); W.rescan(0.5, "objects gone"); return end
    local cur = read_state(o, a)
    if not cur then
        if o.cpath and not comp_of(o) then forget(o); W.rescan(0.5, "objects gone") end
        return
    end
    if not o.seen then
        -- first sight (streamed in, reloaded): the team's state goes onto it; nothing is sent
        o.seen, o.born = cur, gtime()
        local L, list = Ledger[o.sub], {}
        if L then
            for _, f in ipairs(W.fields(o, L)) do if not aux_field(f[1]) then list[#list + 1] = f end end
        end
        if alone() then
            for _, f in ipairs(list) do
                local now = cur[f[1]] or (f[1]:sub(1, 2) == "t." and "0") or nil
                if f[1] == "pose" then drop(o.sub, o.name .. ",pose")
                elseif now and now ~= f[2].v and not (o.def.open_only and now ~= "1") then   -- (review #13: open-only keeps its "1")
                    put(o.sub, o.name .. "," .. f[1], now, Seq + 1, W.me()) end
            end
        else
            for _, f in ipairs(list) do queue(o.key, f[1], true) end
        end
        return
    end
    local fresh_obj = gtime() - o.born < 2
    for f, v in pairs(cur) do
        if o.seen[f] ~= v then o.seen[f] = v; local_change(o, f, v) end
    end
    for f, v in pairs(o.seen) do
        if cur[f] == nil and v ~= "0" and f:sub(1, 2) == "t." then
            o.seen[f] = "0"
            -- right after it loaded: the game restoring its own save, nobody switched it off
            if fresh_obj then queue(o.key, f, true) else local_change(o, f, "0") end
        end
    end
end
-- the ledger's fields of one object, oldest change first. (index per sub-level, built when it changes)
local Index = {}           -- sub-level -> { n = number of entries when built, by = name -> { field, entry } list }
function W.fields(o, L)
    local ix = Index[o.sub]
    if not ix or ix.n ~= LedgerN or ix.seq ~= Seq then
        ix = { n = LedgerN, seq = Seq, by = {} }
        for k, e in pairs(L) do
            local name, field = k:match("^([^,]+),(.+)$")
            local b = ix.by[name]
            if not b then b = {}; ix.by[name] = b end
            b[#b + 1] = { field, e }
        end
        for _, b in pairs(ix.by) do table.sort(b, function(x, y) return x[2].s < y[2].s end) end
        Index[o.sub] = ix
    end
    return ix.by[o.name] or {}
end
local round_at, round_left, round_no = -100, 0, 0
local function read_tick()
    local t = gtime()
    if round_left <= 0 then
        if t - round_at < ROUND then return end
        round_at, round_left = t, #Ring
        round_no = round_no + 1
        local tc = clock()
        for q, b in pairs(Blocked) do                      -- a fight is over: the team's value once more
            if tc > b then Blocked[q], Remote[q] = nil, nil; local k, f = q:match("^(%S+) (.+)$"); queue(k, f, true) end
        end
    end
    local c0 = clock()
    while round_left > 0 and #Ring > 0 do
        if RingAt > #Ring then RingAt = 1 end
        local key = Ring[RingAt]
        local o = Objs[key]
        -- (playtest perf: an object whose native class is broad - StaticMeshActor for the magnetic surfaces, about
        -- 1600-4000 actors in 09 = 3-8 ms for its actor map - is read every 15th round only)
        local size = o and o.ncls and F and (F.size[o.ncls] or 0) or 0
        local broad = size > 800
        -- (playtest 2: 05 with its areas loaded: 3 lab valves of native class Actor = a map of ~15000 actors = 35-38 ms
        -- every round they were read. Above 2500 actors W.fresh / comp_of use the path lookups instead (slow());
        -- the time budget below ends the frame after one of them)
        if o and not (broad and round_no % 15 ~= 0) then   -- (playtest 2: 5 -> 15, a hitch each)
            read_one(o)
        end
        if not Objs[key] then
            Ring[RingAt] = Ring[#Ring]                     -- gone: the last one takes its place
            Ring[#Ring] = nil
        else RingAt = RingAt + 1 end
        round_left = round_left - 1
        local ms = (clock() - c0) * 1000
        -- (the next one of the same native class costs little: its actor map is made already this frame)
        local nx = Objs[Ring[RingAt] or ""]
        if ms > READ_MS and not (ms < 5 and o and nx and nx.ncls and nx.ncls == o.ncls) then return end
    end
    if #Ring == 0 then round_left = 0 end
end
-- 12-18 (#42, beta: "doors opening are delayed", "a lot of stuff is delayed"): a door was read once per ROUND (1 s, plus
-- the frames the round takes), so a friend saw it open 1-2 s late. Doors (class line fast = true) within DOOR_NEAR of us
-- are read 5 times a second too - their place is read once (doors don't move), at most DOOR_N per pass.
local DOOR_NEAR, DOOR_N, door_at = 2500, 8, -100
local function door_tick()
    local t = gtime()
    if t - door_at < 0.2 then return end
    door_at = t
    local pw = P.Game and P.Game.pawn
    local me = valid(pw) and try(function() return pw:K2_GetActorLocation() end)
    if not me then return end
    local n, c0 = 0, clock()
    for _, o in pairs(Objs) do
        if o.def.fast and o.seen then
            if not o.pos then
                local a = W.fresh(o)
                local l = a and try(function() return a:K2_GetActorLocation() end)
                o.pos = l and { l.X, l.Y, l.Z } or false
            end
            local q = o.pos
            if q and (q[1] - me.X) ^ 2 + (q[2] - me.Y) ^ 2 + (q[3] - me.Z) ^ 2 < DOOR_NEAR ^ 2 then
                read_one(o)
                n = n + 1
                if n >= DOOR_N or (clock() - c0) * 1000 > READ_MS then return end
            end
        end
    end
end

---------------------------------------------------------------------------------- things that move (state line)
-- friends in our level: { id, x, y, z, s = state line }
function W.friends()
    local out, t = {}, gtime()
    for id, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        if id < 900 and type(s) == "string" and (not pl.state_time or t - pl.state_time < 3) then
            local x, y, z, map = s:match("^(%S+) (%S+) (%S+) %S+ %S+ %d+ (%S+)")
            if map == my_map() and tonumber(x) and tonumber(y) and tonumber(z) then
                out[#out + 1] = { id = id, x = tonumber(x), y = tonumber(y), z = tonumber(z), s = s, st = pl.state_time }
            end
        end
    end
    return out
end
-- who owns an enemy: the nearest player; the one who has it keeps it until another is HYST nearer (as coop_boss3).
-- cands = { { id = "me" | player id, d = distance, claim = bool } }; returns "me" / a player id / nil
function W.pick(o, cands, hyst)
    local best, holder
    local function rank(id) return id == "me" and (P.Net.myid or 0) or id end
    local function nearer(a, b) return not b or a.d < b.d or (a.d == b.d and rank(a.id) < rank(b.id)) end
    for _, c in ipairs(cands) do
        if c.id == "me" then c.claim = o.owner == "me" end
        if nearer(c, best) then best = c end
        if c.claim and nearer(c, holder) then holder = c end
    end
    o.owner = best and ((holder and holder.d <= best.d + (hyst or HYST)) and holder.id or best.id) or nil
    return o.owner
end
local Their = {}           -- key -> { [player id] = { t, d, claim, nums } }
local TokSrc = {}          -- player id -> { last state line read, its time }
local function parse_tokens()
    local t = gtime()
    for _, f in ipairs(W.friends()) do
        local src = TokSrc[f.id]
        if not src or src[1] ~= f.s or src[2] ~= f.st then
            TokSrc[f.id] = { f.s, f.st }
            for _, x in pairs(Their) do x[f.id] = nil end   -- (not in his newest line = he let go)
            local body = f.s:match(" W5=(%S+)")
            local n = 0
            for item in (body or ""):gmatch("[^|]+") do
                n = n + 1
                if n > 12 then break end
                local key, d, claim, rest = item:match("^([%w_%-]+:[%w_%-]+),(%d+),([01]),([%d%.,%-]+)$")
                local o = key and Objs[key]
                if o and o.def.put and o.def.lim then
                    local nums, good = {}, true
                    for v in rest:gmatch("[^,]+") do nums[#nums + 1] = tonumber(v) end
                    if #nums ~= #o.def.lim then good = false end
                    for i, l in ipairs(o.def.lim) do
                        local v = nums[i]
                        if not v or v ~= v or v < l[1] or v > l[2] then good = false end
                    end
                    if good then
                        Their[key] = Their[key] or {}
                        Their[key][f.id] = { t = t, d = tonumber(d), claim = claim == "1", nums = nums }
                    else stats.rejected = stats.rejected + 1 end
                end
            end
        end
    end
end
local function my_dist(o, a)
    local pw = P.Game and P.Game.pawn
    local d
    pcall(function()
        local l, m = a:K2_GetActorLocation(), pw:K2_GetActorLocation()
        d = math.sqrt((l.X - m.X) ^ 2 + (l.Y - m.Y) ^ 2 + (l.Z - m.Z) ^ 2)
    end)
    return d
end
local Moving, move_at, MovTok = {}, -100, ""
local function moved(a, b, eps)
    if not a or not b then return true end
    for i = 1, math.max(#a, #b) do if math.abs((a[i] or 0) - (b[i] or 0)) > eps then return true end end
    return false
end
local function nums_text(n, sep)
    local s = {}
    for i, v in ipairs(n) do s[i] = (("%.1f"):format(v):gsub("%.0$", "")) end
    return table.concat(s, sep)
end
local function pose_of(o, a)
    local ok, n = pcall(o.def.pose, a, o)
    if not ok or type(n) ~= "table" then log1("pose " .. o.cls, "%s: %s", o.cls, tostring(n)); return nil end
    for i, l in ipairs(o.def.lim) do
        if type(n[i]) ~= "number" or n[i] ~= n[i] then return nil end
        n[i] = math.max(l[1], math.min(l[2], n[i]))
    end
    return n
end
local function move_list()
    local out = {}
    for _, o in pairs(Objs) do if o.def.pose and o.def.put and o.def.lim and o.seen then out[#out + 1] = o end end
    table.sort(out, function(a, b) return a.key < b.key end)
    return out
end
local movers, movers_at = {}, -100
local function move_tick(dt)
    local t = gtime()
    if t - movers_at > 1 then movers_at, movers = t, move_list() end
    if #movers == 0 then MovTok = ""; return end
    parse_tokens()
    local watch = t - move_at >= 0.1
    if watch then move_at = t end
    local toks, size = {}, 0
    for _, o in ipairs(movers) do
        local their = Their[o.key]
        if their then for id, x in pairs(their) do if t - x.t > STALE then their[id] = nil end end end
        local live = o.def.kind == "live"
        local from = nil
        if Objs[o.key] == o and (watch or o.mine or (their and next(their))) then
            local a = W.fresh(o)
            if a then
                if live then
                    local d = (watch or not o.d) and my_dist(o, a) or o.d
                    o.d = d
                    if d then
                        local c = { { id = "me", d = d } }
                        for id, x in pairs(their or {}) do c[#c + 1] = { id = id, d = x.d, claim = x.claim } end
                        W.pick(o, c)
                        o.mine = o.owner == "me"
                        if not o.mine then from = o.owner end
                    end
                else
                    -- whoever moves it owns it; two at once: the lower player id
                    for id in pairs(their or {}) do if not from or id < from then from = id end end
                    if from and o.mine and from < (P.Net.myid or 0) then o.mine = false end
                    if o.mine then from = nil end
                end
                if from and their and their[from] then
                    local ok, err = pcall(o.def.put, a, their[from].nums, o, dt)
                    if not ok then log1("put " .. o.cls, "%s: %s", o.cls, tostring(err)) end
                    o.last, o.by = their[from].nums, t
                elseif watch or o.mine then
                    local n = pose_of(o, a)
                    if n and live then o.last = n
                    elseif n then
                        if o.last == nil then o.last = n end
                        if moved(n, o.last, o.def.eps or 0.5) then
                            -- (just after a friend let go it still settles here: that isn't us)
                            if t - (o.by or -100) > LET_GO then
                                local d = my_dist(o, a)
                                if o.mine or (d and d < NEAR_MOVE) then o.mine, o.moved = true, t end
                            end
                            o.last = n
                        elseif o.mine and t - (o.moved or 0) > 0.5 then
                            o.mine = false                  -- stands still: the end position into the ledger
                            W.put(o.key, "pose", nums_text(n, "_"))
                        end
                    end
                end
                if o.last and (o.mine or (live and o.d)) then
                    local s = ("%s,%d,%d,%s"):format(o.key, math.floor(math.min(o.d or 0, 999999)), o.mine and 1 or 0, nums_text(o.last, ","))
                    if size + #s + 1 <= TOKEN_BYTES then toks[#toks + 1] = s; size = size + #s + 1
                    else log1("tokens", "more things move at once than fit into the state line") end
                end
            end
        end
    end
    MovTok = #toks > 0 and " W5=" .. table.concat(toks, "|") or ""
end
table.insert(P.Handlers.state, function() return MovTok end)

------------------------------------------------------------------------------------------------------ receiving
local Inbox, IHead, ITail = {}, 1, 0     -- queue Inbox[IHead..ITail] of { from, sub, text, quiet }
local Bad = {}                 -- player id -> number of rejected entries (too many: not listened to for a minute)
local function reject(from)
    stats.rejected = stats.rejected + 1
    local b = Bad[from] or { n = 0 }
    Bad[from] = b
    b.n = b.n + 1
    if b.n == 200 then b.till = gtime() + 60; b.n = 0; log("ch5w: too many invalid entries from player %d - ignored for a minute", from) end
end
local function receive(r)
    local name, field, v, s, p = r.text:match("^([%w_%-]+),([%w_%.]+),([%w_%.%-]+),(%d+),(%d+)$")
    s, p = tonumber(s), tonumber(p)
    if not name or #name > 120 or c5_spawned(name) or s < 1 or s > Seq + 100000 or p > 100000 then return reject(r.from) end
    local key = r.sub .. ":" .. name
    local o = Objs[key]
    -- (review #17: the EXTRA_TAGS limit is not checked here: a refused name made the ledgers differ for good - a
    -- repair resend of the whole ledger every minute - and 200 refusals muted the sender. apply_one checks it.)
    if not value_ok(o and o.def, field, v, false) then return reject(r.from) end
    stats.recv = stats.recv + 1
    if not merge(r.sub, name, field, v, s, p, o and o.def) then return end
    W.news = (W.news or 0) + 1
    if aux_field(field) then if W.on_wire then W.on_wire(r.sub, name, field) end; return end
    if o then queue(key, field, r.quiet) end
    if not r.quiet and field == "t.A" and v == "1" and P.C5 and P.C5.popup_used then P.C5.popup_used(r.from, name) end
end
Coop.on("w5", function(from, payload)
    if P.C5R and not P.C5R.same(from) then return end
    local b = Bad[from]
    if b and b.till then if gtime() < b.till then return end; b.till = nil end
    local quiet, sub, body = tostring(payload or ""):match("^(!?)1 ([%w_%-]+);(.+)$")
    if not sub or #sub > 60 or not sub:match("^%d%d") then return end
    for e in body:gmatch("[^;]+") do
        if ITail - IHead + 1 >= INBOX_MAX then log1("inbox", "too many entries waiting - some were dropped (asked for again later)"); return end
        ITail = ITail + 1
        Inbox[ITail] = { from = from, sub = sub, text = e, quiet = quiet == "!" }
    end
end)
local function inbox_tick()
    local c0 = clock()
    while IHead <= ITail do
        local r = Inbox[IHead]
        Inbox[IHead] = nil
        IHead = IHead + 1
        receive(r)
        if (clock() - c0) * 1000 > INBOX_MS then break end
    end
    if IHead > ITail then Inbox, IHead, ITail = {}, 1, 0 end
end

-- older versions: "+L <actor> <tag>" without sub-level and number. Taken over as a change made by that player; only
-- for objects that are loaded here. Many "off" at once = an area that streamed out and in at the old player's
-- (his version then switches everything there off for everybody): ignored.
function W.old_entries(from, list, live)
    local off = 0
    for _, e in ipairs(list) do if e:sub(1, 1) == "-" then off = off + 1 end end
    if Old[from] and Old[from].new then return end
    for i, e in ipairs(list) do
        if i > 60 then break end
        local sign, name, tag = e:match("^([%+%-])L ([%w_%-]+) ([%w_%.]+)$")
        local key = name and ByName[name]
        local o = key and Objs[key]
        local field = o and o.def.tags and tag_field(tag)
        if field and field_tag(field, true) and (sign == "+" or (live and off < 3)) then
            local v = sign == "+" and "1" or "0"
            if W.get(key, field) ~= v then
                put(o.sub, o.name .. "," .. field, v, Seq + 1, from)
                queue(key, field, not live)
                if live and field == "t.A" and v == "1" and P.C5 and P.C5.popup_used then P.C5.popup_used(from, name) end
            end
        end
    end
end

------------------------------------------------------------------------------------------- catch-up and repair
-- The joiner asks ONE player (the one who knows most, then the lowest id). Every 30 s everyone says what he has
-- (number + checksum): whoever sees a difference twice in a row asks - that also repairs lost messages.
local Ask = { at = nil, who = nil, t = 0 }
local hello_at = 0
local function hello(to)
    local s = ("1 %d %d"):format(LedgerN, Hash)
    if to then Coop.send_to(to, "w5h", s) else Coop.send_event("w5h", s) end
end
table.insert(P.Handlers.join, function(id)
    if id >= 900 then return end
    Old[id] = { at = gtime() }
    hello(id)
end)
-- (2.0, coop_bridge: another room without a restart: our solo progress is not for the new room's players)
P.RoomReset = P.RoomReset or {}
table.insert(P.RoomReset, function()
    for k in pairs(Ledger) do Ledger[k] = nil end
    LedgerN, Hash, Outbox = 0, 0, {}
    Inbox, IHead, ITail = {}, 1, 0
end)
function W.meet_again(id)                                    -- (12-23, run ids: compared as if we had just met)
    Old[id] = { at = gtime(), new = Old[id] and Old[id].new }
    hello(id)
end
local function same_run(from) return not P.C5R or P.C5R.same(from) end
table.insert(P.Handlers.leave, function(id)
    Old[id], TokSrc[id], Bad[id] = nil, nil, nil
    for _, t in pairs(Their) do t[id] = nil end
    if Ask.who == id then Ask.who, Ask.at = nil, gtime() + 1 end
end)
Coop.on("w5h", function(from, s)
    local n, h = tostring(s or ""):match("^1 (%d+) (%d+)$")
    if not n then return end
    local o = Old[from] or { at = gtime() }
    Old[from] = o
    local first = o.n == nil
    o.new = true
    if not same_run(from) then return end
    o.n, o.h = tonumber(n), tonumber(h)
    if o.n == 0 or o.h == Hash then o.diff = nil; return end
    -- just met / nothing known here = ask at once; otherwise only if it was different the last time too, and not for the same pair twice
    if LedgerN == 0 or first or (o.diff and o.asked ~= o.h .. "/" .. Hash) then Ask.at = Ask.at or gtime() + 1.5 end
    o.diff = true
end)
Coop.on("w5q", function(from)
    if not same_run(from) then return end
    local o = Old[from] or { at = gtime(), new = true }
    Old[from] = o
    if o.sent_at and gtime() - o.sent_at < 5 then return end
    o.sent_at = gtime()
    local map = nil
    for _, f in ipairs(W.friends()) do if f.id == from then map = my_map() end end
    local subs, n = {}, 0
    for sub in pairs(Ledger) do subs[#subs + 1] = sub end
    table.sort(subs, function(a, b)                       -- the level he is in first
        local x, y = map and a:sub(1, 2) == map:sub(1, 2), map and b:sub(1, 2) == map:sub(1, 2)
        if x ~= y then return x end
        return a < b
    end)
    for _, sub in ipairs(subs) do
        local list = {}
        for k, e in pairs(Ledger[sub]) do list[#list + 1] = { e.s, entry_text(k, e) } end
        table.sort(list, function(a, b) return a[1] < b[1] end)
        for i, x in ipairs(list) do list[i] = x[2] end
        n = n + #list
        Coop.send_list(from, "w5", "!1 " .. sub .. ";", list)
    end
    Coop.send_to(from, "w5e", tostring(n))
    log("ch5w: sent the world (%d entries) to player %d", n, from)
end)
Coop.on("w5e", function(from)
    if Ask.who ~= from then return end
    Ask.who = nil
    Ask.check = { from = from }                            -- (its entries may still wait in the inbox)
end)
local function net_tick()
    local t = gtime()
    alone()                                                -- (keeps the time a friend was last here)
    if Ask.check and IHead > ITail then
        local o = Old[Ask.check.from]
        if o then o.asked, o.diff = tostring(o.h) .. "/" .. Hash, nil end
        log("ch5w: got the world from player %d (%d entries here)", Ask.check.from, LedgerN)
        Ask.check = nil
    end
    if Ask.who and t - Ask.t > 10 then                     -- no answer: the next one
        if Old[Ask.who] then Old[Ask.who].deaf = t end
        Ask.who, Ask.at = nil, t
    end
    if Ask.at and t >= Ask.at and not Ask.who then
        Ask.at = nil
        local best
        for id, o in pairs(Old) do
            if o.new and o.h ~= Hash and (o.n or 0) > 0 and not (o.deaf and t - o.deaf < 60)
               and (not best or o.n > Old[best].n or (o.n == Old[best].n and id < best)) then best = id end
        end
        if best then Ask.who, Ask.t = best, t; Coop.send_to(best, "w5q", "") end
    end
    if t - hello_at > 30 then
        hello_at = t
        if friends_here() then hello() end
    end
    for id, o in pairs(Old) do
        local pl = P.Net.players[id]
        -- an older version says nothing: known once his game is really running for 8 s
        if o.new == nil and pl and pl.state_time and pl.state_time > o.at then
            o.live = o.live or t
            if t - o.live > 8 then
                o.new = false
                log("ch5w: player %d has an older version - doors and puzzles are shared the old way with him", id)
                if P.answers and P.answers(id) then
                    local list = {}
                    for _, L in pairs(Ledger) do for k, e in pairs(L) do
                        local name, field = k:match("^([^,]+),(.+)$")
                        local tag = field_tag(field)
                        if tag and e.v == "1" then list[#list + 1] = "+L " .. name .. " " .. tag end
                    end end
                    Coop.send_list(id, "c5", "!", list, 1, #list, 12)
                end
            end
        end
    end
end

---------------------------------------------------------------------------------------------------------- tick
local start_at = nil
table.insert(P.Handlers.tick, function(dt, have)
    if not have then return end
    local t = gtime()
    if not start_at then start_at = t + SETTLE; rescan(SETTLE, "level start") end
    if P.crumb then P.crumb("ch5w") end
    timed("inbox", inbox_tick)
    timed("net", net_tick)
    if t < start_at then return end
    timed("areas", section_tick)
    timed("scan", scan_tick)
    timed("read", read_tick)
    timed("door", door_tick)
    timed("apply", apply_tick)
    timed("move", move_tick, dt)
    timed("send", flush)
end)
-- a level goes away / was loaded: nothing of it may be touched any more. The ledger stays.
local function reset_world()
    for k in pairs(Objs) do Objs[k] = nil end
    Ring, RingAt, Known, ByName, DefOf = {}, 1, {}, {}, {}
    Sec = { at = -100, sys = Sec.sys, ok = false }        -- (the subsystem belongs to the GameInstance: kept)
    Scan = { want = nil, todo = nil, at = -100, full = gtime() }
    Apply, AHead, ATail, Queued, Later, Remote, Fight, Blocked = {}, 1, 0, {}, {}, {}, {}, {}
    Their, TokSrc, movers, MovTok = {}, {}, {}, ""
    round_left, start_at, W.count = 0, nil, nil
    W.gen = W.gen + 1
end
W.reset_world = reset_world
table.insert(P.Handlers.restart, reset_world)
table.insert(P.Handlers.unload, reset_world)

---------------------------------------------------------------------------- cause replay (levels 01-12, Phase 2b)
-- Why (LEVELS_A.md + LEVELS_B.md, both verified live): almost all CH5 wiring is NotifyDelegateEvent - "when actor X
-- fires delegate D, call function F on me". A gameplay tag only matters where a NotifyTagsEvent reads it, and the
-- story GameTags are DoOnce guards: copying them BLOCKS the friend's own event (Mushy's softlock). So the friend's game
-- must replay the CAUSE - the player's root action - and then runs its own chain, timers and sequences.
--
-- Two parts:
-- 1. WIRES (the backbone, every level): a hook on NotifyEvent:TryActivate sees every wire that runs. Only ROOT events
--    count: the source actor is a player-action class (ROOT below: levers, buttons, scanners, valves, receivers,
--    keypads, ropes, vents, tanks, electrified, ...). Triggers, sequences, timers, airlocks, elevators, countdowns,
--    Huggy movers, managers are no roots, so the downstream chain is never sent (the friend's game runs its own).
--    The hook only queues (class check + one name); the tick turns it into the ledger field
--    "<sub-level>:<actor>" / "w.<delegate>" = how often it fired (so catch-up, checksum and late joiners carry it).
--    The friend replays it with the class's root call (StartPivoting, SetHandScannerState, StartDestruction, ...: the
--    object really changes and fires its delegates itself - also the ones level scripts bind directly), or, where there
--    is no safe root call, with TryActivate on every NotifyDelegateEvent(Actor == X, DelegateName == D) (= LB.fire).
--    Echo guard: our own TryActivate calls run with Busy set (the hook ignores them), and the delegates a root call
--    makes the game fire later are EXPECTED (counted once, not sent back).
-- 2. RULES (special cases, hand written): level-script events and story sequences that no root wire covers
--    (09 tea party, 08 truck, 09 cell door / lights out, 10 Lily death, 12 reunion), plus the death-fall guard.
--    (12-23, user: nobody is taken along into the next map any more: who is behind presses F6, see "F6 into another level".) A rule reads a fact in the game (a GameTag appears, a trigger's bPlayed, a
--    property), writes "<level map>:RULE" / "<id>" = highest value seen, and the others apply the exact call.
--
-- Guards everywhere: my level only; nothing if it is already so here (done checks); one call at a time with a gap; a
-- "once" class at most once per actor and session; a sequence only if its ActivationTags are there and no BlockingTag.
--
-- BANS (never, in any part):
--  * ReceiverBase:SetPowered / OnReceiverChanged - hang or crash the game (LEVELS_B 0.7, LEVELS_A 05: crash dump).
--    A receiver's effects are replayed with its OnPowered wires instead.
--  * SequencePlayer:GoToEndAndStop - skips the director events, the next step never starts (10 stalled).
--  * SimulatedTransform:MoveSilently on a valve - at 1.0 the valve never completes and is stuck for good (05 8116).
--  * copying DoOnce story GameTags (Sequence.LevelNN.*) - the friend's own event never runs then (09 toys, 12 reunion).
--    Only the CONDITION tags in COND may be granted, and only as a late fallback.
--  * starting countdown kills, the blackout manager, RestrictedActions / MainHallMonitor strikes, silent kills or
--    jumpscares remotely: they are per player (a friend's strike must not kill me). Their classes are no roots, and a
--    replayed wire whose receiver is one of BAN_OWNER or whose function looks like a kill/strike is skipped.
--  * keypad codes differ per game: a code is only sent AFTER a success, and the friend uses it only if his keypad
--    has no code of its own (06 exit before the memories); otherwise his own code is typed.
local function replay_layer()
local REPLAY = on(Cfg.ch5_replay, true)              -- wires + rules
local R = { level = nil, list = {}, busy = 0, stats = { wires = 0, replayed = 0, waits = 0, skipped = 0, rules = 0 } }
W.R = R
local WIRE_MS, RULE_MS, DETECT_MS = 30, 1.0, 1.0       -- (WIRE_MS: one FindAllOf walked whole, see wire_ready)
local GAP = 0.3                                      -- s between two replays
local MAX_TRIES, MAX_SESSION = 3, 4

local function level_no(map) return tonumber(tostring(map or ""):match("^(%d+)")) end
-- 02 has no map of its own: its sub-levels live in 01's world
local function sub_level(sub) local n = level_no(sub); if n == 2 then return 1 end; return n end
local function my_level() return level_no(my_map()) end

local BAN_CALL = { SetPowered = "hangs the game (LEVELS_B 0.7)", OnReceiverChanged = "crashes the game (LEVELS_A 05)",
    GoToEndAndStop = "skips the director events (LEVELS_B 0.4)", MoveSilently = "can leave a valve stuck for good (LEVELS_A 05)" }
local BAN_OWNER = { BP_LilyCountdownKill_C = true, BP_LilyBlackoutManager_C = true, BP_MainHallMonitor_C = true,
    BP_LilySilentKill_C = true, BP_LabCodeManager_C = true, BP_LilyJumpscare_Trigger_C = true }
-- (playtest: BP_Lv9_RestrictedActions_Manager_C stays OFF this list, although review #3 proposed it. Its wires from
-- roots are IncrementNumberObjectivesComplete (the 3 chairs, a keypad's OnCodeSuccess): with it banned, the friend's
-- manager counted 0 seated toys (seen live: "1 per-player wire(s) not fired" per chair) and the gramophone's
-- MusicEnded -> CheckNumberOfCompletedObjectives would punish him. Its strikes come from his own actions, not wires;
-- BAN_FN still stops anything named Kill / Strike / Warning / Jumpscare / Countdown.)
local BAN_FN = { "Kill", "Strike", "Warning", "Jumpscare", "Countdown" }
-- (playtest 2: 11 life support OnLostPowered -> BP_StucheryArm_C.KillArm1..5 kills an ENEMY arm, world state; banned
-- by "Kill" the friend's arm stayed alive - seen live. These names are allowed.)
local BAN_FN_OK = { "KillArm" }
local function banned_fn(fn)
    for _, p in ipairs(BAN_FN_OK) do if fn:find(p, 1, true) == 1 then return false end end
    for _, p in ipairs(BAN_FN) do if fn:find(p, 1, true) then return true end end return false end
-- condition tags (no DoOnce guards, LEVELS_B 0.5): may be granted when a replayed sequence waits for them too long
local COND = { ["Sequence.Level09.EngageDarkness"] = true, ["Sequence.Level09.LilyPerchedInKitchen"] = true }

local Busy = false                                   -- our own calls run: the wire hook ignores what they cause
local function call(a, fn, ...)
    if BAN_CALL[fn] then log1("ban " .. fn, "refused %s: %s", fn, BAN_CALL[fn]); return false end
    local args = table.pack(...)
    local was = Busy
    Busy = true
    local ok, err = pcall(function() a[fn](a, table.unpack(args, 1, args.n)) end)
    Busy = was
    if not ok then log1("call " .. fn .. tostring(err), "%s failed: %s", fn, tostring(err)) end
    return ok
end
R.call = call
local function prop(a, n) return try(function() return a[n] end) end
local function pawn() local p = P.Game and P.Game.pawn; if valid(p) then return p end end
-- (review #15: only on a valid object - a missing property gives an invalid one, and an engine error on it leaks)
local function loc(x) if not valid(x) then return nil end
    local l = try(function() return x:K2_GetActorLocation() end) or try(function() return x:K2_GetComponentLocation() end)
    if l then return { X = l.X, Y = l.Y, Z = l.Z } end end
local function tag_list(container)
    local t = {}
    pcall(function() container.GameplayTags:ForEach(function(_, e) t[#t + 1] = e:get().TagName:ToString() end) end)
    return t
end

-- where the actors of a sub-level live ("<package>:PersistentLevel."), learned from the scan; actors found fresh
local Prefix = {}
-- (playtest perf: actors the scan saw are found again through coop_ch5's per-frame native-class map; StaticFindObject
-- = 2.8 ms only for an actor without a receiver component)
local Names = {}                                     -- "<sub>:<name>" -> { addr, ncls }
local function actor_at(sub, name)
    local pre = Prefix[sub]
    if not pre then return nil end
    local nx = Names[sub .. ":" .. name]
    if nx and F and (F.size[nx[2] or ""] or 0) <= 2500 then   -- (playtest 2: no 35 ms map of a broad class)
        local a = F.actor(nx[2], nx[1])
        if a then return a end
        if a == false then return nil end
    end
    local a = try(StaticFindObject, pre .. name)
    if valid(a) then return a end
end
R.actor_at = actor_at

-- game tags (read at most once a second) -----------------------------------------------------------------------
local GTs = { at = -100 }
local function gt_sub()
    if GTs.keep then return GTs.keep end              -- (playtest perf: a GameInstance subsystem, lives as long as the game)
    local g = GTs.path and again(GTs.path, GTs.addr)
    if g then return g end
    if gtime() - (GTs.look or -100) < 10 then return nil end
    GTs.look = gtime()
    for _, x in ipairs(try(function() return FindAllOf("GameTagsSubsystem") end) or {}) do
        local p = valid(x) and (try(function() return x:GetFullName() end) or ""):match("^%S+ (.+)$")
        if p and not p:find("Default__", 1, true) then
            GTs.path, GTs.addr = p, try(function() return x:GetAddress() end)
            if p:find("GameInstance", 1, true) then GTs.keep = x end
            return x
        end
    end
end
local function gt_set()
    if gtime() - GTs.at < 1 then return GTs.set end
    GTs.at = gtime()
    local g = gt_sub()
    GTs.set = nil
    if g then
        local s = {}
        if pcall(function() g.GameTags.GameplayTags:ForEach(function(_, e) s[e:get().TagName:ToString()] = true end) end) then GTs.set = s end
    end
    return GTs.set
end
-- a CONDITION tag only (COND). GrantGameTag(controller, tag, true) as tools/lb/grant.sh (verified in 09)
local function grant(tag)
    if not COND[tag] then log1("nogrant " .. tag, "refused to grant %s (not a condition tag)", tag); return false end
    local g, pc = gt_sub(), P.Game and P.Game.pc
    if not (g and valid(pc)) then return false end
    local ok = call(g, "GrantGameTag", pc, { TagName = FName(nm(tag)) }, true)
    if ok then GTs.at = -100; log("ch5w: granted the condition %s (the friend's sequence waited for it too long)", tag) end
    return ok
end

-- the wiring of the loaded world: "<actor name>|<delegate>" -> receivers (path, address, owner class) ----------------
-- Built in slices (FindAllOf once per slice), only when a replay needs it, again when areas stream in or out.
local Wire = { gen = -1 }
local NDE = {}                                       -- class address -> is NotifyDelegateEvent
local function is_nde(o)
    local c = try(function() return o:GetClass() end)
    local ca = c and try(function() return c:GetAddress() end)
    if not ca then return false end
    if NDE[ca] == nil then NDE[ca] = try(function() return c:GetFName():ToString() end) == "NotifyDelegateEvent" end
    return NDE[ca]
end
-- (playtest perf: built from ONE FindAllOf in one frame; before, every 2 ms slice made a new FindAllOf = 7-13 ms)
local function wire_ready()
    if Wire.gen ~= W.gen or Wire.level ~= R.level then Wire = { gen = W.gen, level = R.level, done = {}, hits = {}, at = -100 } end
    if Wire.complete then return true end
    local t = gtime()
    if t - Wire.at < SCAN_GAP then return false end
    Wire.at = t
    local list = try(function() return FindAllOf("NotifyReceiverComponent") end) or {}
    local c0, more = clock(), false
    for _, c in ipairs(list) do
        local addr = try(function() return c:GetAddress() end)
        if addr and not Wire.done[addr] then
            if (clock() - c0) * 1000 > WIRE_MS then more = true; break end
            Wire.done[addr] = true
            local found
            pcall(function() c.NotifyEvents:ForEach(function(_, e)
                local o = e:get()
                if valid(o) and is_nde(o) then
                    local x = o.Actor
                    local an = valid(x) and try(function() return x:GetFName():ToString() end)
                    local d = an and try(function() return o.DelegateName:ToString() end)
                    if d then found = found or {}; found[an .. "|" .. d] = true end
                end
            end) end)
            if found then
                local p = (try(function() return c:GetFullName() end) or ""):match("^%S+ (.+)$")
                local own = try(function() return c:GetOwner() end)
                local ow = valid(own) and try(function() return own:GetClass():GetFName():ToString() end) or "?"
                local oa = valid(own) and try(function() return own:GetAddress() end)
                local on = valid(own) and F and F.native_of(own)
                if p then for k in pairs(found) do
                    local l = Wire.hits[k] or {}
                    Wire.hits[k] = l
                    l[#l + 1] = { p, addr, ow, oa, on }
                end end
            end
        end
    end
    if not more then Wire.complete = true end
    return Wire.complete
end
-- the receiver component of a wire hit, live now (through its owner's native class map; else StaticFindObject)
local function hit_comp(h)
    if h[5] and F then
        local own = F.actor(h[5], h[4])
        if own == false then return nil end
        local cc = own and F.class(NRC)
        local c = cc and try(function() return own:GetComponentByClass(cc) end)
        if valid(c) and try(function() return c:GetAddress() end) == h[2] then return c end
    end
    return again(h[1], h[2])
end
-- does a per-player listener (BAN_OWNER) hang on any delegate of this actor? nil = wiring not known yet
local function has_banned_listener(an)
    if not wire_ready() then return nil end
    local pre = an .. "|"
    for k, hs in pairs(Wire.hits) do
        if k:sub(1, #pre) == pre then for _, h in ipairs(hs) do if BAN_OWNER[h[3]] then return true end end end
    end
    return false
end
-- replay "a fired D": TryActivate on every NotifyDelegateEvent(Actor == a, DelegateName == D) = LB.fire / L.fire.
-- -> number fired, or nil while the wiring is still being looked up.
-- (review #16: the events are collected first and activated after the ForEach: the activated function may change
-- the array being walked)
local function fire(a, D)
    if not wire_ready() then return nil end
    local an = try(function() return a:GetFName():ToString() end)
    local aaddr = try(function() return a:GetAddress() end)
    local hs = an and Wire.hits[an .. "|" .. D]
    if not hs or not aaddr then return 0 end
    local todo, skipped = {}, 0
    for _, h in ipairs(hs) do
        local c = hit_comp(h)
        if c then pcall(function() c.NotifyEvents:ForEach(function(_, e)
            local o = e:get()
            if valid(o) and is_nde(o) and try(function() return o.DelegateName:ToString() end) == D
               and try(function() return o.Actor:GetAddress() end) == aaddr then
                local fn = try(function() return o.ActivationFunctionName:ToString() end) or ""
                if BAN_OWNER[h[3]] or banned_fn(fn) then skipped = skipped + 1
                else todo[#todo + 1] = o end
            end
        end) end) end
    end
    local was = Busy
    Busy = true
    for _, o in ipairs(todo) do pcall(function() o:TryActivate() end) end
    Busy = was
    if skipped > 0 then log1("banfire " .. an .. D, "replay %s.%s: %d per-player wire(s) not fired (bans)", an, D, skipped) end
    return #todo
end
R.fire = fire

-- what a friend's root action becomes here, per class (the nearest parent class line counts) ------------------------
-- apply(a, D, p) -> "ok" (root call made: the game fires its delegates itself), "fire" (replay the wire instead),
-- "wait" / "skip" / "fail", why.   done(a) = it is already so here.   once = at most once per actor and session.
local function ok_if(b, why) if b then return "ok", why end return "fail", why end
local function has_local_tag(a, tag)                 -- on the actor's own receiver component
    for _, n in ipairs({ "NotifyReceiver", "NotifyReceiverComponent", "NotifyComponent" }) do
        local c = prop(a, n)
        if valid(c) then
            for _, t in ipairs(tag_list(c.LocalTags)) do if t == tag then return true end end
            return false
        end
    end
    return false
end
local function hand_e(a, field)                      -- the player's E on it without moving the pawn (LEVELS_A, verified)
    local hm, p = prop(a, field or "HandMagnet"), pawn()
    if not (valid(hm) and p) then return "fire", "no hand magnet" end
    return ok_if(call(hm, "OnInteract", p, hm, {}), "E (HandMagnet:OnInteract)")
end
local function own_code(a)
    local code, tag
    pcall(function() a.KeypadCodes:ForEach(function(k, v)
        if not code then
            local c = v:get():ToString()
            if c:match("^%d+$") then code = c; tag = k:get().TagName:ToString() end
        end
    end) end)
    return code, tag
end
local VALVE = { done = function(a) return prop(a, "SaveMovementCompleted") == true end,
    apply = function(a)
        local po = prop(a, "PuzzleObject")             -- a SequentialPuzzle valve only counts with this (06 4731)
        if valid(po) then call(po, "PuzzleInteraction") end
        local st = prop(a, "SimulatedTransform")
        if not valid(st) then return "fire", "no SimulatedTransform" end
        return ok_if(call(st, "StartMovement", 0, true), "StartMovement(0, true)")
    end }
local ROOT = {
    PivotLockedMoveableBase = { once = true, status = "verified (03, 06, 09, 11)",          -- levers, breakers, bars (bar = guess)
        done = function(a) local v = try(function() return a:GetPivotPercent() end); return type(v) == "number" and v >= 0.99 end,
        apply = function(a) return ok_if(call(a, "StartPivoting", 1), "StartPivoting(1)") end },
    -- (playtest 2, 03: the chain levers 3441/1443/7444/0446/9448 turn their station on through LeverRef - no wire
    -- hangs on the LEVER, so its pull was never seen; only the tag went over = look only. The station's OnLightToggled
    -- is wired (next station's power, ScamperAway -> door unlock, next EnableHandle): the station is the root, and the
    -- friend pulls its LeverRef. LightStation: 0 = on, 1 = off, 2 = no power yet (seen live). Off->on only.)
    BP_LightStation_C = { once = true, status = "verified (03 chain, playtest 2)",
        done = function(a) return prop(a, "LightStation") == 0 end,
        apply = function(a)
            local lv = prop(a, "LeverRef")
            if not valid(lv) then return "fire", "no LeverRef" end
            if prop(a, "LightStation") == 2 then return "wait", "the station has no power here yet" end
            return ok_if(call(lv, "StartPivoting", 1), "its lever: StartPivoting(1)")
        end },
    HandScannerBase = { once = true, status = "verified (01, 05, 06)",
        done = function(a) return prop(a, "HandScannerState") == 2 end,
        apply = function(a, D)
            if D:find("ScanStart", 1, true) then return "fire" end   -- malfunction scanner 05 1630: its wire is the effect
            if prop(a, "bIsPowered") ~= true then call(a, "Notify_OnPowerOn") end
            return ok_if(call(a, "SetHandScannerState", 2), "SetHandScannerState(2)")
        end },
    BP_ValveWheel_C = VALVE, BP_LabratoryValveWheel_C = VALVE, BP_Pull_BatteryWell_C = VALVE,
    -- (playtest 2, 05: a root fires OnSetBreakable when enough of ITS nodes are shattered - the friend's root was
    -- BROKEN by that already (bIsRootBroken, plant manager Action Count +1), and his real break later would have
    -- counted it twice. Only OnRootBroken breaks it here; OnSetBreakable replays its wires (the reveal sequence).)
    BP_Breakable_DeadRoot_C = { once = true, status = "verified (05)",
        done = function(a, D) return D == "OnRootBroken" and prop(a, "bIsRootBroken") == true end,
        apply = function(a, D)
        if D ~= "OnRootBroken" then return "fire" end
        local st = prop(a, "SimulatedTransform")
        if valid(st) then call(st, "StartMovement", 0, true) end
        return ok_if(call(a, "On Root Broken"), "StartMovement + On Root Broken") end },
    -- (playtest 2: nodes are wired to nothing - they count up their root through a reference - so they come over by
    -- their Shattered tag (W.tag_cause); done = the tag is on it here already)
    BP_Breakable_TreeNode_C = { once = true, status = "verified (05)", apply = function(a) return ok_if(call(a, "DoShatter"), "DoShatter") end,
        done = function(a) return has_local_tag(a, "Interaction.State.Shattered") end },
    -- (playtest 2: done = its collision is off. A vent nothing is wired to (04 5908) is broken here from the friend's
    -- Shattered tag, see W.tag_cause)
    BP_BreakableVent_C = { once = true, status = "verified (04)", apply = function(a) return ok_if(call(a, "StartDestruction"), "StartDestruction") end,
        done = function(a) return try(function() return a:GetActorEnableCollision() end) == false end },
    BP_BurnableRope_C = { once = true, status = "verified (06, 09)", done = function(a) return prop(a, "isBurned") == true end,
        apply = function(a) return ok_if(call(a, "Notify_ForceIgnite"), "Notify_ForceIgnite") end },
    -- (12-18 #44, beta 01:03 "this wont break": panel 6296 only becomes breakable when ITS beaker explodes here
    -- (ExplodingBeaker OnExplosion -> SetBreakableTrue + SetIndicatorOn = the red lamp). The friend's shatter came first and
    -- was forced onto a panel that was not breakable yet - guess: it counted as shattered without breaking, so the real
    -- hit later did nothing. Now it waits (60 s at most) until the panel is breakable here. The flag name is not read
    -- live yet: the first boolean of these names counts; none of them = as before.)
    BP_PSIShatter_Panel_C = { once = true, status = "verified (06); breakable wait = not live-checked", done = function(a) return prop(a, "isShattered") == true end,
        apply = function(a, D, p)
            for _, n in ipairs({ "isBreakable", "bIsBreakable", "IsBreakable", "bBreakable", "Breakable" }) do
                local v = prop(a, n)
                if type(v) == "boolean" then
                    if v == false then
                        p.psi_wait = p.psi_wait or gtime()
                        if gtime() - p.psi_wait < 60 then return "wait", "the panel is not breakable here yet (its beaker)" end
                    end
                    break
                end
            end
            return ok_if(call(a, "Notify_ForceShatter"), "Notify_ForceShatter") end },
    BP_Projector_C = { status = "verified (06, 07)", done = function(a) return prop(a, "bIsOn") == true end,
        apply = function(a) return ok_if(call(a, "Notify_ProjectorPowered"), "Notify_ProjectorPowered") end },
    -- (playtest 2, 05 tank 3621: PressureIsLocked is already TRUE at the level start (PressureTankLockCounter 1,
    -- CurrentPressure 0.48 < TargetPressureValue 0.55) while its door 4762 is shut - done() said "so here already" and
    -- the friend's lock was never replayed. Locked = locked AT its target pressure.)
    BP_PressureTank_C = { status = "verified (05)", done = function(a)
            local cp, tp = prop(a, "CurrentPressure"), prop(a, "TargetPressureValue")
            return prop(a, "PressureIsLocked") == true and type(cp) == "number" and type(tp) == "number" and cp >= tp - 0.005
        end,
        apply = function(a)                            -- locks like the hand does; its own timer releases it again
            pcall(function() a.CurrentPressure = a.TargetPressureValue end)
            return ok_if(call(a, "TryLockPressure", {}), "TryLockPressure")
        end },
    ButtonBase = { status = "verified (03, 06)", apply = function(a)
        if prop(a, "bIsCovered") == true then return "wait", "the button is still covered here" end
        return hand_e(a) end },
    -- (review #9, playtest: an item we have already - coop_ch5 picked up its pickup, or added it - is not picked up a
    -- second time; done = in our inventory)
    ItemBase = { once = true, status = "verified (03 flashlight, 04, 06)", apply = function(a) return hand_e(a) end,
        done = function(a)
            local d, p = prop(a, "ItemDefinition"), pawn()
            local m = p and prop(p, "PoppyInventoryManagerComponent")
            return valid(d) and valid(m) and try(function() return m:ContainsItemDefinition(d) end) == true
        end },
    -- (playtest 2, 03: the Temp_Flashlight pickup 6411 is BP_Pickup_Flashlight_C < Actor, NOT an ItemBase: coop_ch5
    -- found no pickup of it and only added ID_Glowby_C, so the friend's OnPickedUp wires never ran - exits 9803/4804
    -- stayed locked at his place while he had the flashlight. Its OnPickedUp is the root now: his own pickup is
    -- picked up with E (verified live: doors unlock, sequence 5881 + quest run). Not while its pickup is still
    -- blocked here (GlowbyFall sequence not played yet). No done(): the inventory already has it from coop_ch5.)
    BP_Pickup_Flashlight_C = { once = true, status = "verified (03 flashlight, playtest 2)", apply = function(a)
        if prop(a, "PickupBlocked") == true then return "wait", "its pickup is still blocked here" end
        return hand_e(a) end },
    BP_MusicHorn_C = { once = true, status = "verified (09)", done = function(a) return prop(a, "Triggered") == true end,
        apply = function(a) return ok_if(call(a, "Notify_TriggerHorn"), "Notify_TriggerHorn") end },
    BP_ExplodingBeaker_C = { once = true, status = "verified (11)", done = function(a) return prop(a, "isExploded") == true end,
        apply = function(a) return ok_if(call(a, "Notify_LightFuse"), "Notify_LightFuse") end },
    BP_ClamshellBed_C = { once = true, status = "verified (09)", apply = function(a)
        call(a, "Notify_Unlock"); return ok_if(call(a, "Notify_OpenLid"), "Notify_Unlock + Notify_OpenLid") end },
    BP_JeweleryCase_C = { once = true, status = "verified (09)", apply = function(a)
        call(a, "Notify_Enable"); return ok_if(call(a, "doShatter"), "Notify_Enable + doShatter") end },
    Keypad = { once = true, status = "typing verified (04, 06); fire verified (11)",           -- (all keypads: AKeypad)
        done = function(a) return prop(a, "bHasBeenActivated") == true end,
        apply = function(a, D, p)
            if not D:find("Success", 1, true) then return "fire" end
            local code, tag = own_code(a)
            local sent = W.get(p.key, "code")
            if not code and sent then                -- no code of its own here (06 exit before the memories)
                if call(a, "SetUnlockCode", { TagName = FName(nm(tag or "None")) }, sent) then code = sent end
            end
            if not code then return "fire" end
            local l = loc(a) or { X = 0, Y = 0, Z = 0 }
            for ch in code:gmatch("%d") do call(a, "OnButtonPressed", ch, l) end   -- typed like the player: the real success
            return "ok", "typed its code"
        end,
        -- (sender side, after a success: the code goes along for a friend whose keypad has none)
        aux = function(a, key, D) if D:find("Success", 1, true) then local c = own_code(a); if c then W.put(key, "code", c) end end end },
    BP_BiggBatteryReceiver_C = { once = true, status = "battery look verified (07); 06 6248 = guess",
        done = function(a) return prop(a, "hasBattery") == true end,
        apply = function(a, D, p)
            local want = W.get(p.key, "bat")
            local b
            if want then
                for _, x in ipairs(try(function() return FindAllOf("BP_BiggBatteryV2_C") end) or {}) do
                    if valid(x) and (try(function() return x:GetFName():ToString() end) or ""):sub(-#want - 1) == "_" .. want then b = x; break end
                end
            end
            if not b then return "fire", "battery not found here" end
            local me, bl = pawn() and loc(pawn()), loc(b)
            if me and bl and (me.X - bl.X) ^ 2 + (me.Y - bl.Y) ^ 2 + (me.Z - bl.Z) ^ 2 < 400 ^ 2 then return "fire", "the battery is next to me (carried?)" end
            local sl = prop(a, "RecievedItemLocation")               -- (review #15: only on a valid component)
            local slot = valid(sl) and try(function() return sl:K2_GetComponentLocation() end)
            local mesh = prop(b, "Mesh")
            if not (slot and valid(mesh)) then return "fire", "no slot / mesh" end
            call(mesh, "K2_SetWorldLocation", { X = slot.X, Y = slot.Y, Z = slot.Z }, false, _G.POUT(), true)
            pcall(function() a["As BP Bigg Battery V2"] = b end)
            return ok_if(call(a, "ReceiveBigBattery"), "battery put in + ReceiveBigBattery")
        end,
        aux = function(a, key)
            local b = prop(a, "As BP Bigg Battery V2")
            local d = valid(b) and (try(function() return b:GetFName():ToString() end) or ""):match("_(%d+)$")
            if d then W.put(key, "bat", d) end
        end },
    -- no safe root call: the wires are replayed (never SetPowered)
    -- (review #8 + #7: OnPowered / OnLostPowered are a PAIR: only the newer of the two (ledger sequence) is replayed,
    -- once, and only when this receiver is not in that state here already - "here" = what our own game or our last
    -- replay made it (RState), else its bIsPowered. Counting them replayed on,on for on/off/on - double "on" wires -
    -- and bIsPowered alone is wrong after a replay: fire() runs the wires but does not power our receiver.)
    ReceiverBase = { status = "fire verified (09, 11); 05 battery receivers = guess",
        pair = { OnPowered = { "OnLostPowered", true }, OnLostPowered = { "OnPowered", false } } },
    -- (review #12: done = its puzzle is complete here already, e.g. by our own poles: not fired a second time)
    BasicPowerReceiverBase = { status = "fire = guess (11 power poles)",
        done = function(a, D) return D:find("Complete", 1, true) ~= nil and prop(a, "bPuzzleCompleted") == true end },
    BP_ConductiveActor_C = { once = true, status = "fire verified (06 EnergyRecieved)" },
    BP_LynchPin_C = { once = true, status = "fire verified (10)" },
    SequentialPuzzleManager = { once = true, status = "fire OnComplete verified (09 piano)" },
    BP_ChumCranePuzzle_C = { once = true, status = "verified (05)", apply = function(a, D)
        if not D:find("Complete", 1, true) then return "skip", "progress stays local" end
        return ok_if(call(a, "Notify_Force Puzzle Complete"), "Notify_Force Puzzle Complete") end },
}
R.ROOT = ROOT
-- local on purpose although their class is a root (LEVELS_A / LEVELS_B): random order per game, single-player
-- memories, a valve that starts a cutscene for whoever turns it, objects a RULE handles itself.
local LOCAL_SUB = { ["05-13_LabsRAD_CentrifugeTunnel"] = "random order per game", ["06-4_Conditioning_Memory1"] = "memory",
    ["06-5_Conditioning_Memory2"] = "memory", ["06-6_Conditioning_Memory3"] = "memory" }
local LOCAL_CLASS = { "BP_MemoryMachine", "BP_CentrifugePuzzle", "BP_Lever_STC", "BP_BreakableVent_HuggyInteractable" }
local LOCAL_ACTOR = { ["02-1_HuggyChaseEnd_PipeRoom"] = { "1090117726" },                 -- explosion valve: cutscene
    ["08_SweetStreet_Blockout"] = { "BP_ConductiveActor_Electrified_C_0", "BP_ButtonBase_C_0", "BP_ButtonBase_C_1" },  -- truck RULE
    ["10_DollhouseEscape_Main"] = { "1638745242" },                                        -- LynchPin: RULE (after the sequence)
    -- (review #4: the 09 chairs and Lily's receiver are fired by the tea-party RULES, in their order; the wire
    -- backbone fired them at once, before EnterMain had played here)
    ["09_Dollhouse_Main"] = { "BP_ReceiverBase_C_5", "BP_ReceiverBase_C_6", "BP_ReceiverBase_C_7", "2069338335" } }
local function local_only(sub, name, cls)
    if LOCAL_SUB[sub] then return true end
    for _, p in ipairs(LOCAL_CLASS) do if cls:sub(1, #p) == p then return true end end
    for _, n in ipairs(LOCAL_ACTOR[sub] or {}) do if name == n or name:sub(-#n - 1) == "_" .. n then return true end end
    return false
end
local RootOf = {}                                    -- class name -> line or false
local function root_of(c)
    local first = try(function() return c:GetFName():ToString() end)
    if not first then return nil end
    local r = RootOf[first]
    if r ~= nil then return r, first end
    r = false
    local n = first
    for _ = 1, 12 do
        if ROOT[n] then r = ROOT[n]; break end
        c = try(function() return c:GetSuperStruct() end)
        if not valid(c) then break end
        n = try(function() return c:GetFName():ToString() end) or "Actor"
        if n == "Actor" or n == "Object" then break end
    end
    RootOf[first] = r
    return r, first
end

-- detecting (hook: queue only) ------------------------------------------------------------------------------------
local function wfield(D) return "w." .. D:gsub(" ", ".") end
local function wdel(field) return (field:sub(3):gsub("%.", " ")) end
local HookQ, HookN = {}, 0
local Local, Expect = {}, {}                         -- "<key>|<field>" -> times it fired here this session / replays to come
local LocalDone = {}                                 -- keys of Local of "once" classes whose done() reads their real state
-- (review #1 / #12: how often WE did it ourselves. After a reload Local starts again from this: the friend's actions
-- are replayed again into the fresh world, our own are not - the save has them, or we redo them ourselves)
local Own = {}
local RState = {}                                    -- receiver key -> true / false: on or off here (pair, review #8)
local EXPECT_S = 15                                  -- s an expected (asynchronous) delegate of our own replay may take
local SETTLE_OK = 3                                  -- s after a root call before the next replay (review #7: its own chain
                                                     -- powers receivers etc. here first - then done() skips them)
R.Local, R.Expect = Local, Expect
local BusyHits = nil                                 -- "<actor path>|<delegate>" our own root call fired at once (review #10)
local function on_wire_hook(ctx)
    if not REPLAY or #HookQ >= 200 then return end
    local e = ctx:get()
    if not valid(e) or not is_nde(e) then return end
    local x = e.Actor
    if not valid(x) then return end
    local line, cname = root_of(x:GetClass())
    if not line then return end
    -- (review #11: only root events count against the cap - 64 trigger / sequence wires in one frame dropped a lever)
    if HookN >= 64 then return end
    HookN = HookN + 1
    local d = e.DelegateName:ToString()
    local path = (x:GetFullName() or ""):match("^%S+ (.+)$")
    if Busy then if BusyHits and path then BusyHits[path .. "|" .. d] = true end; return end
    if path then HookQ[#HookQ + 1] = { path, d, cname } end
end
R.hook = on_wire_hook
local hooked = false
local function hook_once()
    if hooked then return end
    hooked = true
    local h = _G.PoppyCoopW5Hook
    if h then h.f = on_wire_hook; return end          -- (hot reload: the hook stays, it calls the new function)
    h = { f = on_wire_hook }
    local ok, err = pcall(RegisterHook, "/Script/NotifySystem.NotifyEvent:TryActivate",
        function(ctx) local f = h.f; if f then pcall(f, ctx) end end)
    if ok then _G.PoppyCoopW5Hook = h; log("ch5w: wire hook on (cause replay)")
    else log("ch5w: wire hook could not be set (%s) - only the RULES replay runs", tostring(err)) end
end
local function detect_tick()
    HookN = 0
    if #HookQ == 0 then return end
    local q = HookQ
    HookQ = {}
    if not start_at or gtime() < start_at then return end   -- (level start: receivers that power on by themselves)
    local seen = {}
    local c0 = clock()
    for i, h in ipairs(q) do
        if (clock() - c0) * 1000 > DETECT_MS then           -- (the rest next frame: it was lost before)
            for j = i, #q do if #HookQ < 400 then HookQ[#HookQ + 1] = q[j] end end
            break
        end
        local sub, name = parse_actor(h[1])
        if sub and not local_only(sub, name, h[3]) then
            local key = sub .. ":" .. name
            local field = wfield(h[2])
            local k = key .. "|" .. field
            if not seen[k] and #field <= 64 then         -- (one broadcast reaches many receivers: counted once)
                seen[k] = true
                local ex = Expect[k]
                if ex and ex.n > 0 and gtime() - ex.t < EXPECT_S then
                    ex.n = ex.n - 1                         -- what our own replay made the game do: not news
                else
                    local line = RootOf[h[3]]
                    local n = (Local[k] or 0) + 1
                    if line and line.once and n > 1 then n = 1 end
                    Local[k] = n
                    Own[k] = line and line.once and 1 or (Own[k] or 0) + 1
                    local pr = line and line.pair and line.pair[h[2]]
                    if pr then RState[key] = pr[2] end
                    if line and line.done and line.once then LocalDone[k] = true end
                    if n > (tonumber(W.get(key, field)) or 0) then
                        if line and line.aux then local a = actor_at(sub, name); if a then pcall(line.aux, a, key, h[2]) end end
                        W.put(key, field, n)
                        R.stats.wires = R.stats.wires + 1
                    end
                end
            end
        end
    end
end

-- replaying ----------------------------------------------------------------------------------------------------
local Pend = {}                                      -- "<key>|<field>" -> { key, sub, name, field, k }
local function pend(sub, name, field)
    if field:sub(1, 2) ~= "w." then return end
    local key = sub .. ":" .. name
    local k = key .. "|" .. field
    if not Pend[k] then Pend[k] = { key = key, sub = sub, name = name, field = field, k = k, lvl = sub_level(sub) } end
end
W.on_wire = function(sub, name, field) pend(sub, name, field) end
local function pend_level()                          -- entering a level: what the team did here before
    for sub, L in pairs(W.ledger) do
        if sub_level(sub) == R.level then
            for nf in pairs(L) do
                local name, field = nf:match("^([^,]+),(w%..+)$")
                if name then pend(sub, name, field) end
            end
        end
    end
end
local function wire_attempt(p, want)
    local t = gtime()
    p.next = t + 1
    local a = actor_at(p.sub, p.name)
    if not a then                                                 -- not loaded here (yet), or gone (picked up)
        -- (review #18: it was a StaticFindObject (2.8 ms) every 3 s for ever. Now: its sub-level not scanned yet = 3 s
        -- (no lookup is made then); else when the areas change, or after 3, 6, 12, 24, 30, 30... s)
        if not Prefix[p.sub] then p.next = t + 3; return end
        p.miss = (p.miss or 0) + 1
        p.gen, p.wake = W.gen, t + math.min(3 * 2 ^ (p.miss - 1), 30)
        return
    end
    local line, cname = root_of(a:GetClass())
    local D = wdel(p.field)
    local function took(n) Local[p.k] = n; if line.done and line.once then LocalDone[p.k] = true end; R.busy = t + GAP; R.stats.replayed = R.stats.replayed + 1 end
    if not line or local_only(p.sub, p.name, cname or "") then Pend[p.k] = nil; return end
    if line.done and line.done(a, D) then Local[p.k] = want; if line.once then LocalDone[p.k] = true end; Pend[p.k] = nil; return end   -- already so here
    local pr = line.pair and line.pair[D]
    if pr then                                                    -- (review #8: on/off pair, see ReceiverBase)
        local e, e2 = W.entry(p.key, p.field), W.entry(p.key, wfield(pr[1]))
        local st = RState[p.key]
        if st == nil then st = prop(a, "bIsPowered") end
        if (e and e2 and e2.s > e.s) or st == pr[2] then Local[p.k] = want; Pend[p.k] = nil; return end
        local n = fire(a, D)
        if n == nil then p.next = t + SCAN_GAP; return end
        if n == 0 then p.gen, p.wake = W.gen, t + 15; log1("nowire " .. p.k, "replay %s %s: nothing wired to it is loaded here yet", p.key, D); return end
        RState[p.key] = pr[2]
        took(want)
        log("ch5w: replayed %s %s: %d wire(s) (%s)", p.key, D, n, line.status or "")
        return
    end
    local res, why = "fire", nil
    if line.apply then
        -- (review #3: a root call makes the game fire ALL delegates of the actor, also to per-player listeners such as
        -- 09's RestrictedActions manager / hall monitor: with such a listener only the wires are replayed, which skip them)
        local bl = has_banned_listener(p.name)
        if bl == nil then p.next = t + SCAN_GAP; return end
        if bl then why = "a per-player listener hangs on it: wires only"
        else
            BusyHits = {}
            local ok, r1, r2 = pcall(line.apply, a, D, p)
            if ok then res, why = r1, r2 else res, why = "fail", tostring(r1) end
        end
    end
    local hits = BusyHits
    BusyHits = nil
    if res == "ok" then
        -- the root call makes the game fire its delegates itself: every pending wire of this actor is covered by it.
        -- (review #10: the ones it fired at once are counted now; only the others are expected, for EXPECT_S)
        local ap = Prefix[p.sub] and Prefix[p.sub] .. p.name
        for k, q in pairs(Pend) do
            if q.key == p.key then
                local n = (Local[k] or 0) + 1
                if line.once then n = 1 end
                Local[k] = n
                if line.done and line.once then LocalDone[k] = true end
                if not (hits and ap and hits[ap .. "|" .. wdel(q.field)]) then
                    local ex = Expect[k] or { n = 0 }
                    ex.n, ex.t = ex.n + 1, t
                    Expect[k] = ex
                end
            end
        end
        took(Local[p.k])
        R.busy = t + SETTLE_OK
        log("ch5w: replayed %s %s: %s (%s)", p.key, D, tostring(why), line.status or "")
    elseif res == "fire" then
        local n = fire(a, D)
        if n == nil then p.next = t + SCAN_GAP; return end        -- (wiring still being looked up)
        if n == 0 then
            p.gen, p.wake = W.gen, t + 15                           -- nothing wired to it is loaded: when areas change
            log1("nowire " .. p.k, "replay %s %s: nothing wired to it is loaded here yet", p.key, D)
            return
        end
        took(line.once and 1 or (Local[p.k] or 0) + 1)
        log("ch5w: replayed %s %s: %d wire(s)%s (%s)", p.key, D, n, why and (" - " .. why) or "", line.status or "")
    elseif res == "wait" then
        R.stats.waits = R.stats.waits + 1
        p.next = t + 2
        log1("wwait " .. p.k .. tostring(why), "replay %s %s waits: %s", p.key, D, tostring(why))
    elseif res == "skip" then
        Local[p.k] = want; Pend[p.k] = nil; R.stats.skipped = R.stats.skipped + 1
        log("ch5w: replay %s %s skipped: %s", p.key, D, tostring(why))
    else
        p.tries = (p.tries or 0) + 1
        if p.tries >= MAX_TRIES then Pend[p.k] = nil; log("ch5w: replay %s %s given up: %s", p.key, D, tostring(why)) end
    end
end
local function wire_tick()
    if not REPLAY then return end
    local t = gtime()
    if t < R.busy then return end
    local best, bs, bw
    -- (review #18: entries that wait - not loaded, nothing wired - cost no ledger lookup; they are dropped once ready)
    for k, p in pairs(Pend) do
        if p.lvl ~= R.level then Pend[k] = nil
        elseif t >= (p.next or 0) and (not p.gen or p.gen ~= W.gen or t >= (p.wake or 0)) then
            local e = W.entry(p.key, p.field)
            local want = e and tonumber(e.v) or 0
            if want <= (Local[k] or 0) or (e.mine and not friends_here()) then Pend[k] = nil   -- (modreview2: alone, our own is our game's business)
            elseif not best or e.s < bs then best, bs, bw = p, e.s, want end
        end
    end
    if best then best.gen, best.wake = nil, nil; wire_attempt(best, bw) end    -- the oldest first: the friend's order
end

-- RULES ---------------------------------------------------------------------------------------------------------
-- Targets: an actor by its exact name, or by the 10 digits at the end of a UAID name (the UAID itself differs
-- between builds); found by the scan (W.on_actor) or, without a receiver, by one FindAllOf of its class.
local Targets, Want = {}, {}
local function T(lvl, sub, cls, n)
    local t = { lvl = lvl, sub = sub, cls = cls }
    if n:match("^%d+$") then t.num = n else t.name = n end
    Targets[#Targets + 1] = t
    return t
end
local function matches(t, name)
    if t.name then return name == t.name end
    return #name > #t.num and name:sub(-#t.num - 1) == "_" .. t.num and name:sub(1, #t.cls) == t.cls
end
local function get(t, wide)
    if t.path then
        local a
        if t.ncls and F and not slow(t) then a = F.actor(t.ncls, t.addr) end   -- (playtest perf: no StaticFindObject per rule read)
        if a == nil then a = again(t.path, t.addr) end
        if a then return a end
        t.path, t.addr = nil, nil
    end
    if t.lvl ~= R.level then return nil end
    if t.name then local a = actor_at(t.sub, t.name); if a then return a end end
    if not wide then return nil end
    -- (only when it is to be replayed: no receiver component, so the scan never names it: one FindAllOf of its class, at most every 10 s)
    if gtime() - (t.look or -100) < 10 then return nil end
    t.look = gtime()
    for _, x in ipairs(try(function() return FindAllOf(t.cls) end) or {}) do
        local p = valid(x) and (try(function() return x:GetFullName() end) or ""):match("^%S+ (.+)$")
        local sub, name = nil, nil
        if p then sub, name = parse_actor(p) end
        if sub == t.sub and matches(t, name) then t.path, t.addr, t.ncls = p, try(function() return x:GetAddress() end), F and F.native_of(x); return x end
    end
end
-- (playtest 2, 04: vent 5908 has no wire at all, so its break never reached the wire hook; only its Shattered tag went
-- over - and the tag alone leaves the vent solid (LEVELS_A): the friend was walled in. A friend's "broken" tag on a
-- root object now runs that class's root call here, if its done() says it is not so here yet. Only these two tags
-- and only classes with a done(): a lever's Activated tag is NOT used - a lever pulled before its station has power
-- here stays useless (03 chain), its station's wire replay waits for the power instead.)
local TAG_CAUSE = { ["Interaction.State.Shattered"] = true, ["Interaction.State.BurnComplete"] = true }
function W.tag_cause(o, tag)
    if not REPLAY or not TAG_CAUSE[tag] then return end
    if R.level ~= my_level() or local_only(o.sub, o.name, o.cls or "") then return end
    local a = W.fresh(o)
    if not a then return end
    local line = root_of(a:GetClass())
    if not (line and line.done and line.apply) or line.done(a, "tag") then return end
    local ok, r1, r2 = pcall(line.apply, a, "tag", { key = o.key })
    if ok and r1 == "ok" then
        Local[o.key .. "|tag"] = 1
        log("ch5w: replayed %s from the friend's tag %s: %s (%s)", o.key, tag, tostring(r2), line.status or "")
    else log1("tagc " .. o.key, "replay %s from tag %s: %s %s", o.key, tag, tostring(r1), tostring(r2)) end
end
local set_level
local Session = {}
function W.on_actor(sub, name, path, a)
    if not Prefix[sub] then Prefix[sub] = path:sub(1, #path - #name) end
    if F then Names[sub .. ":" .. name] = { try(function() return a:GetAddress() end), F.native_of(a) } end
    if R.level ~= my_level() then set_level() end
    for _, t in ipairs(Want[sub] or {}) do
        if matches(t, name) then t.path, t.addr, t.ncls = path, try(function() return a:GetAddress() end), F and F.native_of(a) end
    end
    return false
end
local function played(a) return prop(a, "bPlayed") == true and 1 or (a and 0 or nil) end
local function gt_has(tag) local s = gt_set(); if not s then return nil end; return s[tag] and 1 or 0 end
-- PlaySequence only when its ActivationTags are there and no BlockingTag (it would do nothing anyway, LEVELS_B 0.4)
local function play(a, r, grant_after)
    local set = gt_set()
    if not set then return "wait", "game tags not readable yet" end
    local c = prop(a, "NotifyComponent")
    local need, block = {}, {}
    if valid(c) then need = tag_list(c.ActivationTags.GameTags); block = tag_list(c.BlockingTags.GameTags) end
    for _, t in ipairs(block) do if set[t] then return "skip", "blocked by " .. t end end
    for _, t in ipairs(need) do
        if not set[t] then
            if grant_after and COND[t] and r and gtime() - (r.wait_since or gtime()) >= grant_after and grant(t) then return "wait", "granted " .. t end
            return "wait", "waits for " .. t
        end
    end
    return ok_if(call(a, "PlaySequence"), "PlaySequence")
end
local function activate(a)
    local set = gt_set()
    local c = prop(a, "NotifyComponent")
    if set and valid(c) then for _, t in ipairs(tag_list(c.BlockingTags.GameTags)) do if set[t] then return "skip", "blocked by " .. t end end end
    return ok_if(call(a, "Activate"), "Activate")
end
local function ls_call(fn)                           -- a custom event of the level script (LEVELS_B 0.3, verified in 09)
    local a = R.lsa and again(R.lsa.path, R.lsa.addr)
    if not a then
        local want = my_map() .. "_C"
        for _, x in ipairs(try(function() return FindAllOf("LevelScriptActor") end) or {}) do
            if valid(x) and try(function() return x:GetClass():GetFName():ToString() end) == want then
                R.lsa = { path = (try(function() return x:GetFullName() end) or ""):match("^%S+ (.+)$"), addr = try(function() return x:GetAddress() end) }
                a = x
                break
            end
        end
    end
    return a ~= nil and call(a, fn)
end
-- fire a target's wire unless the wire replay did it already (both count in Local)
local function fire_once(t, D)
    local a = get(t, true)
    if not a then return nil end
    local k = t.sub .. ":" .. (try(function() return a:GetFName():ToString() end) or "?") .. "|" .. wfield(D)
    if (Local[k] or 0) >= 1 then return 0 end
    local n = fire(a, D)
    if n and n > 0 then Local[k] = 1 end
    return n
end

local RULES = {}
local function rule(lvl, r) RULES[lvl] = RULES[lvl] or {}; table.insert(RULES[lvl], r); r.lvl = lvl; return r end
local MAIN = { [1] = "01_LabsChase_Main", [3] = "03_ToyMorgue_Main", [4] = "04_CharnelPit_Main", [5] = "05_LabsRAD_Main",
    [6] = "06_Conditioning_Main", [7] = "07_HuggyChase_Main", [8] = "08_SweetStreet_Main", [9] = "09_Dollhouse_Main",
    [10] = "10_DollhouseEscape_Main", [11] = "11_Reanimation_Main", [12] = "12_Train_Main" }
local function play_rule(lvl, id, t, status, extra)
    local r = { id = id, t = t, status = status, read = function(a) return played(a) end,
        apply = function(a, _, _, r) return play(a, r, r.grant_after) end }
    for k, v in pairs(extra or {}) do r[k] = v end
    return rule(lvl, r)
end

-- 08: the truck. A friend's drive happens here only with us on it (else the gates close behind it and we are
-- left behind: LEVELS_B 5.2). Not on it: we are put onto it first.
local L8 = "08_SweetStreet_Blockout"
local TRUCK, COIL8 = T(8, L8, "BP_IceCreamTruck_C", "BP_IceCreamTruck_C_1"), T(8, L8, "BP_ConductiveActor_Electrified_C", "BP_ConductiveActor_Electrified_C_0")
rule(8, { id = "truck", t = TRUCK, count = true, chain = "truck", status = "drive verified; put onto it = guess",
    read = function(a) local n = prop(a, "GateNumber"); return type(n) == "number" and n or nil end,
    apply = function(a, _, _, r)
        local sim = prop(a, "SimulatedTransform")
        if valid(sim) and try(function() return sim:IsMoving() end) == true then return "wait", "the truck is moving" end
        if prop(a, "bPlayerOnTruck") ~= true then
            if r.tp_at and gtime() - r.tp_at < 5 then return "wait", "waiting to stand on the truck" end
            local spot = loc(prop(a, "TeleportLocation")) or loc(prop(a, "StartTruckTrigger"))
            local p = pawn()
            if not (spot and p) then return "fail", "no place on the truck" end
            r.tp_at = gtime()
            pcall(function() p:K2_SetActorLocation({ X = spot.X, Y = spot.Y, Z = spot.Z + 60 }, false, _G.POUT(), true) end)
            pcall(function() p.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
            log("ch5w: the truck drives on at a friend's - put onto it first")
            return "wait", "put onto the truck"
        end
        if r.phase ~= "on" or gtime() - r.phase_at > 8 then
            local coil, p = get(COIL8), pawn()
            if not (coil and p and call(coil, "OnEnergyReceived", p)) then pcall(function() a.bTruckCanMove = true end) end
            r.phase, r.phase_at = "on", gtime()
            return "wait", "truck electrified"
        end
        r.phase = nil
        return ok_if(call(a, "Notify_MovetoNextStop"), "Notify_MovetoNextStop")
    end })
play_rule(8, "gatecrash", T(8, L8, "LevelSequenceTrigger", "LevelSequenceTrigger_1"), "verified", { chain = "truck" })

-- 09: the tea party (LEVELS_B section 3) - a chain of DoOnce gates; each game runs its own, it only gets the causes
local L9 = "09_Dollhouse_Main"
local LILY, T3 = T(9, L9, "BP_ReceiverBase_Lily_C", "2069338335"), T(9, L9, "LevelSequenceTrigger", "LevelSequenceTrigger_3")
local function entermain_over()
    local a = get(T3)
    if not a then return false, "EnterMain trigger not loaded" end
    if prop(a, "bSequenceFinished") == true then return true end
    if prop(a, "bPlayed") ~= true then return false, "Lily has not entered the main hall here yet" end
    R.t3 = R.t3 or gtime()
    if gtime() - R.t3 > 40 then return true end
    return false, "EnterMain still playing"
end
rule(9, { id = "crumpet", t = LILY, chain = "tea", wait = 20, status = "verified",
    read = function() return gt_has("Sequence.Level09.CrumpetsDelivered") end,
    apply = function()
        if not ls_call("ReceiverBase_Crumpet") then return "wait", "level script not found" end
        fire_once(LILY, "OnPowered")
        return "ok", "ReceiverBase_Crumpet + Lily receiver OnPowered"
    end })
play_rule(9, "crumpetseq", T(9, L9, "LevelSequenceTrigger", "2015535116"), "verified", { chain = "tea", wait = 5 })
play_rule(9, "entermain", T3, "verified", { chain = "tea", wait = 25 })
for _, x in ipairs({ { "A", "7" }, { "B", "6" }, { "C", "5" } }) do
    local chair = T(9, L9, "BP_ReceiverBase_C", "BP_ReceiverBase_C_" .. x[2])
    rule(9, { id = "toy" .. x[1], t = chair, chain = "tea", wait = 8, status = "verified", need = entermain_over,
        read = function() return gt_has("Sequence.Level09.ReceiverBase" .. x[1] .. "_Powered") end,
        apply = function()
            fire_once(chair, "OnPowered")              -- (never SetPowered, never the tag)
            if not ls_call("ReceiverBase_" .. x[1] .. "_OnPowered") then return "wait", "level script not found" end
            return "ok", "chair OnPowered + ReceiverBase_" .. x[1] .. "_OnPowered"
        end })
end
play_rule(9, "prep", T(9, L9, "LevelSequenceTrigger", "2131490224"), "verified (condition grant after 90 s = guess)", { chain = "tea", wait = 12, grant_after = 90 })
rule(9, { id = "cell", t = T(9, L9, "BP_InteractableDoor_Restricted_C", "1957120557"), chain = "tea", wait = 5, status = "verified",
    read = function() return gt_has("Sequence.Level09.CellDoorOpened") end,
    apply = function(a) return ok_if(call(a, "Notify_ForceUnlockAndOpenForward"), "Notify_ForceUnlockAndOpenForward") end })
play_rule(9, "lightsout", T(9, L9, "LevelSequenceTrigger", "1641960311"), "verified (condition grant after 30 s = guess)", { chain = "tea", wait = 35, grant_after = 30 })

-- 10: Lily's death on the roof, then the pin (its PressureMax wire stops this sequence: it must have started here)
local L10 = "10_DollhouseEscape_Main"
local DEATH = T(10, L10, "LevelSequenceTrigger", "1338576803")
play_rule(10, "lilydeath", DEATH, "verified", { chain = "roof", wait = 18 })
rule(10, { id = "pin", t = T(10, L10, "BP_LynchPin_C", "1638745242"), chain = "roof", status = "verified",
    read = function() local s = R.succ and get(R.succ); return s and played(s) or nil end,
    apply = function(a)
        local n = fire(a, "PressureMax")
        if n == nil then return "wait", "looking up the wiring" end
        if n == 0 then return "wait", "nothing wired to the pin is loaded" end
        return "ok", n .. " PressureMax wire(s)"
    end })
R.succ = T(10, L10, "LevelSequenceTrigger", "1847076591")
-- 12: the reunion (blocked once its own tag is there: then it is a skip, never forced)
play_rule(12, "kissy", T(12, "12_Train_Main", "LevelSequenceTrigger", "1962184716"), "verified")
R.RULES = RULES

-- (modreview2 12-23) nobody else here and our game went back to an earlier level (New Game / an older save): what is remembered of
-- that level and the later ones is of the old run
local function forget_from(lvl)
    for sub, L in pairs(W.ledger) do
        if (sub_level(sub) or 0) >= lvl then
            for k in pairs(L) do drop(sub, k) end
            for _, t in ipairs({ Local, Own, LocalDone, Expect }) do for k in pairs(t) do if k:sub(1, #sub + 1) == sub .. ":" then t[k] = nil end end end
        end
    end
    if P.C5 and P.C5.forget_from then P.C5.forget_from(lvl) end
    log("ch5w: back in level %d without friends: what was done from here on is forgotten", lvl)
end
-- (12-23, run ids: New Game, or F6 to a friend of another run) all of it; done = also what was done in our own world (it is a new one)
function W.forget_run(why, done)
    for sub, L in pairs(W.ledger) do for k in pairs(L) do drop(sub, k) end end
    Outbox, Inbox, IHead, ITail = {}, {}, 1, 0
    for k in pairs(Pend) do Pend[k] = nil end
    if done then for _, t in ipairs({ Local, Own, LocalDone, Expect, RState, Session }) do for k in pairs(t) do t[k] = nil end end end
    if P.C5 and P.C5.forget_from then P.C5.forget_from(0) end
    log("ch5w: everything the team did is forgotten (%s)", why)
end
-- (another room without a restart: once the world is loaded anew, what we did in the old room's game does not count any more)
table.insert(P.RoomReset, function() for _, t in ipairs({ Own, Session }) do for k in pairs(t) do t[k] = nil end end end)
set_level = function()
    R.level = my_level()
    if R.level then
        local C = P.C5R
        if C and C.pressed and R.level == 1 then W.forget_run("New Game", true); C.new_game()
        elseif R.was_level and R.level < R.was_level and not friends_here() and not (W.T5 and W.T5.run) then forget_from(R.level) end
        if C then C.pressed = nil end
        R.was_level = R.level
    end
    R.list = RULES[R.level] or {}
    Want = {}
    for _, t in ipairs(Targets) do
        if t.lvl == R.level then Want[t.sub] = Want[t.sub] or {}; table.insert(Want[t.sub], t) end
    end
    R.level_at, R.read_at, R.read_i, R.t3, R.lsa = gtime(), -100, 0, nil, nil
    pend_level()
end
local function rule_map(r) return MAIN[r.lvl] or "?" end
local function want_of(r) return tonumber(W.get(rule_map(r) .. ":RULE", r.id)) end
-- (review #12: a rejoin gives a new id, our old entries are not a friend's. modreview2 12-23: by the entry, not by "ids we once had":
-- a friend can have such an id now - alone in our own room we were 0, in the friend's room he is 0 - and all his story steps were ignored)
local function from_friend(r) local e = W.entry(rule_map(r) .. ":RULE", r.id); return e and not e.mine end
-- (12-23: nobody follows into the next map any more, so players who are behind are normal now.) The story steps move the player (08
-- truck, 09 lights out, 10 Lily's death on the roof ...): from a friend who is not in this level any more they would run the whole
-- level by itself for us - we do them ourselves then. As soon as he is back here, or another friend here did it too, they come again.
local function author_here(r)
    local e = W.entry(rule_map(r) .. ":RULE", r.id)
    if not e or e.mine then return false end
    if gtime() - (R.here_at or -100) > 0.5 then
        R.here, R.here_at = {}, gtime()
        for _, f in ipairs(W.friends()) do R.here[f.id] = true end
    end
    return R.here[e.p] == true
end
local function pending(r)
    local w = want_of(r)
    if not w or w <= 0 or r.done or r.dead or r.have == nil or r.have >= w then return false end
    if r.count and r.step and r.have <= r.step and gtime() - r.step_at < 40 then return false end
    return true
end
local function chain_wait(r)
    if not r.chain then return false end
    for _, q in ipairs(R.list) do
        if q == r then return false end
        if q.chain == r.chain then
            local w = want_of(q)
            if w and w > 0 and not q.done and not q.dead and not (q.have and q.have >= w) and author_here(q) then return true end
        end
    end
    return false
end
local function waited(r, why)
    r.wait_since = r.wait_since or gtime()
    R.stats.waits = R.stats.waits + 1
    log1("rwait " .. r.id .. tostring(why), "replay %s waits: %s", r.id, tostring(why))
    if gtime() - r.wait_since > (r.max_wait or 900) then r.dead = true; log("ch5w: replay %s given up after waiting (%s)", r.id, tostring(why)) end
end
local function rule_attempt(r)
    local t = gtime()
    r.next_at = t + 1
    local sk = rule_map(r) .. r.id
    if (Session[sk] or 0) >= (r.count and 5 * MAX_SESSION or MAX_SESSION) then   -- (modreview2: the truck's 3 stops count one by one)
        r.dead = true; log("ch5w: replay %s ran %d times this session - not again", r.id, MAX_SESSION); return end
    if r.need then local ok, why = r.need(r); if not ok then return waited(r, why) end end
    local a = r.t and get(r.t, true)
    if r.t and not a then return waited(r, "not loaded here") end
    local ok, res, why = pcall(r.apply, a, want_of(r), r.have, r)
    if not ok then res, why = "fail", tostring(res) end
    if res == "ok" then
        Session[sk] = (Session[sk] or 0) + 1
        r.wait_since = nil
        if r.count then r.step, r.step_at = r.have, t else r.done = true end
        R.busy = t + (r.wait or 3)
        R.stats.rules = R.stats.rules + 1
        log("ch5w: replayed rule %s: %s (%s)", r.id, tostring(why), r.status)
    elseif res == "wait" then waited(r, why)
    elseif res == "skip" then r.dead = true; R.stats.skipped = R.stats.skipped + 1; log("ch5w: replay %s skipped: %s", r.id, tostring(why))
    else
        r.tries = (r.tries or 0) + 1
        log1("rfail " .. r.id .. tostring(why), "replay %s failed: %s", r.id, tostring(why))
        if r.tries >= MAX_TRIES then r.dead = true; log("ch5w: replay %s given up", r.id) end
    end
end
local function rules_tick()
    local list = R.list
    if #list == 0 then return end
    local t = gtime()
    if t - R.read_at >= 0.5 and R.read_i >= #list then R.read_at, R.read_i = t, 0 end
    local c0 = clock()
    while R.read_i < #list do
        R.read_i = R.read_i + 1
        local r = list[R.read_i]
        -- (review #19: a target the scan never names (no receiver component) is looked up by its class while a
        -- friend's entry waits for it; else its rule never ran and blocked its whole chain)
        local a = r.t and get(r.t, r.have == nil and (want_of(r) or 0) > 0)
        local ok, v = pcall(r.read, a, r)
        if ok then
            r.have = v
            -- (review #19: never readable here while a friend's entry waits: given up after max_wait, so the rest of
            -- its chain goes on)
            if v == nil and not r.dead and (want_of(r) or 0) > 0 then
                r.miss_since = r.miss_since or t
                if t - r.miss_since > (r.max_wait or 900) then r.dead = true; log("ch5w: replay %s given up: its target is never found here", r.id) end
            else r.miss_since = nil end
            local w = want_of(r)
            local e = v and v > 0 and v == w and W.entry(rule_map(r) .. ":RULE", r.id)    -- (done here too: ours, if who did it first is gone / we have another id now)
            if v and v > 0 and (w == nil or v > w or (e and (e.mine and e.p ~= W.me() or not e.mine and friends_here() and not author_here(r)))) then W.put(rule_map(r) .. ":RULE", r.id, tostring(math.floor(v))) end
        end
        if (clock() - c0) * 1000 > RULE_MS then break end
    end
    if not REPLAY or t < R.busy then return end
    for _, r in ipairs(list) do
        -- (only what a friend did: our own world going back after a reload is our game's business)
        if t >= (r.next_at or 0) and pending(r) and from_friend(r) and author_here(r) and not chain_wait(r) then rule_attempt(r); return end
    end
end

-- death fall guard: after a respawn the pawn can come back without collision and fall for ever (LEVELS_B 0.7; seen in
-- the test install, guess for a normal one). Only in the 15 s after a respawn, only while falling.
local Fall = nil
local function fall_tick()
    if not Fall then return end
    local t = gtime()
    if t > Fall.at + 15 then Fall = nil; return end
    if t < Fall.next then return end
    Fall.next = t + 0.5
    local p = pawn()
    if not p or try(function() return p:GetActorEnableCollision() end) ~= false then return end
    local vz = try(function() return p.CharacterMovement.Velocity.Z end)
    if not vz or vz > -200 then return end
    pcall(function() p:SetActorEnableCollision(true) end)
    log("ch5w: fall guard - no collision after the respawn while falling (%.0f): collision switched on", vz)
    Fall = nil
end

table.insert(P.Handlers.tick, function(dt, have)
    if not have then return end
    hook_once()
    timed("fall", fall_tick)
    if R.level ~= my_level() then set_level() end
    timed("detect", detect_tick)
    if not start_at or gtime() < start_at then return end
    timed("wires", wire_tick)
    timed("rules", rules_tick)
end)
table.insert(P.Handlers.restart, function()
    Fall = { at = gtime(), next = gtime() + 0.5 }
    HookQ = {}
    -- (review #1: after a respawn the world may be back at the save: entries of classes that can tell "already so
    -- here" (done) are checked again; the others keep their count - a button or wire is never run twice)
    for k in pairs(LocalDone) do Local[k] = nil; Expect[k] = nil end
    LocalDone = {}
    if R.level then pend_level() end
end)
table.insert(P.Handlers.unload, function()           -- a new world: nothing of the old one may be touched
    for _, t in ipairs(Targets) do t.path, t.addr = nil, nil end
    for _, rs in pairs(RULES) do for _, r in ipairs(rs) do
        r.done, r.dead, r.tries, r.wait_since, r.next_at, r.have, r.step, r.step_at, r.phase, r.tp_at = nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
        r.miss_since = nil
    end end
    Prefix, Pend, HookQ, GTs, Wire, Names = {}, {}, {}, { at = -100, keep = GTs.keep }, { gen = -1 }, {}
    W.on_wire = function(sub, name, field) pend(sub, name, field) end
    R.level, R.list, R.busy, R.lsa = nil, {}, 0, nil
    -- (review #1: a new world (level loaded again, from the menu or a save) has none of the friend's replays: the
    -- counts start again; done() checks keep what the save already has from doing it twice)
    -- (review #12: ...but what we did ourselves stays counted: the save has it, or we redo it ourselves. A friend's
    -- action is replayed again; a fire-only button of ours is never pressed twice by the replay)
    for k in pairs(Local) do Local[k] = (not LocalDone[k]) and Own[k] or nil end
    for k in pairs(Expect) do Expect[k] = nil end
    LocalDone = {}
    for k in pairs(RState) do RState[k] = nil end
end)
end
replay_layer()

-- teleport help (12-18 #41) ------------------------------------------------------------------------------------------
-- Beta 12-18: F6 to a friend during his Chum ride (05 LS_05_Chumride) put the player into an empty grey world with only
-- Chum and Giblet - the ride's areas were never streamed in here, and F6 checked only "is there floor". And F6 into a
-- running cutscene: the scene played only for the friend (00:16 "teleporting during cutscene is broken").
-- * Everyone sends "w5s <section> <in a cutscene 0|1>" when it changes (and every 10 s): the MobLevelStreamingSubsystem
--   section (LevelStreaming.05_LabsRAD.12) and the game ignoring his move input (= a cutscene / scripted scene).
-- * P.tp_refuse (main.lua asks it before a teleport): no teleport INTO a friend's cutscene (90 s at most).
-- * P.level_prep (main.lua waits for it, then for floor): the friend's section is streamed in here first with the
--   game's own LoadLevelSection(tag, false, false, None) (the call la_load.sh used in the playtests), then main.lua
--   checks the floor as before.
do
local TPH = { at = -100, sent = nil, sent_at = -100, friends = {}, load = nil, load_at = -100 }
W.TPH = TPH
local function cine_now()
    local G = P.Game
    local pc = G and G.pc
    -- (live 12-18: move input is also ignored in a window started with "open <map>", and the Play hook of coop_extra
    -- does not fire for CH5 sequence triggers - so: input ignored AND the camera is not on our own pawn (the
    -- Chumride sequence: view target CameraActor_...))
    if not valid(pc) or try(function() return pc:IsMoveInputIgnored() end) ~= true then return false end
    local vt, pawn = try(function() return pc:GetViewTarget() end), try(function() return pc.Pawn end)
    return valid(vt) and valid(pawn) and vt:GetAddress() ~= pawn:GetAddress()
end
table.insert(P.Handlers.tick, function(dt, have)
    if not have then return end
    local t = gtime()
    if t - TPH.at < 0.5 then return end
    TPH.at = t
    if not Coop.active() or not friends_here() then return end
    local msg = tostring(W.section or "-"):gsub("[^%w_%.%-]", "") .. " " .. (cine_now() and "1" or "0")
    if msg ~= TPH.sent or t - TPH.sent_at > 10 then
        TPH.sent, TPH.sent_at = msg, t
        Coop.send_event("w5s", msg)
    end
end)
Coop.on("w5s", function(from, payload)
    local sec, c = tostring(payload or ""):match("^([%w_%.%-]+) ([01])$")
    if not sec or #sec > 80 then return end
    local f = TPH.friends[from] or {}
    TPH.friends[from] = f
    f.sec, f.t = (sec ~= "-" and sec:match("^LevelStreaming%.")) and sec or nil, gtime()
    if c == "1" then f.cine = f.cine or gtime() else f.cine = nil end
end)
table.insert(P.Handlers.leave, function(id) TPH.friends[id] = nil end)
function P.tp_refuse(id)
    local f = TPH.friends[id]
    local t = gtime()
    if cine_now() then return "You are in a cutscene - F6 again when it is over" end
    local p0 = P.Net.players[id]
    if p0 and p0.state_time and t - p0.state_time > 4 then return ("%s is dead or loading - F6 again in a moment"):format(p0.name or "Your friend") end
    if f and f.cine and t - f.t < 15 and t - f.cine < 90 then
        local pl = P.Net.players[id]
        return ("%s is in a cutscene - F6 again when it is over"):format(pl and pl.name or "Your friend")
    end
end
-- ready (true = teleport now), areas still loading, what we wait for
function P.level_prep(id)
    local f = TPH.friends[id]
    local want, have = f and f.sec, W.section
    if not want or not have or want == have or not valid(Sec.sys) then return true, 0, "" end
    -- (only inside the same level: another level is a map change, not a section)
    if want:match("^LevelStreaming%.(.+)%.%d+$") ~= have:match("^LevelStreaming%.(.+)%.%d+$") then return true, 0, "" end
    local t = gtime()
    if TPH.load ~= want or t - TPH.load_at > 20 then
        TPH.load, TPH.load_at = want, t
        local s = Sec.sys
        local ok = pcall(function() s:LoadLevelSection({ TagName = FName(nm(want)) }, false, false, { TagName = FName("None") }) end)
        log("ch5w: teleport - loading the friend's area %s first (here: %s): %s", want, tostring(have), ok and "ok" or "failed")
        if not ok then return true, 0, "" end
    end
    return false, 1, want
end

-- F6 into another level (12-23, decision of the user: nobody is taken along into the next level, who is behind presses F6) ------------
-- Every way from one level to the next is LoadLevelSection("LevelStreaming.<level>.0", with loading screen, no teleport, None) of the
-- MobLevelStreamingSubsystem: all LevelStreamingTriggers at the ends of the levels carry exactly these values. So it is called directly:
-- any level, no exit has to be loaded, nothing is played or marked as done in the level we leave, nobody else is touched.
-- There: our own opening scene plays to its end, then the normal teleport to him.
local T = {}
W.T5 = T
local function say(s) log("ch5w: %s", s); if P.popup then pcall(P.popup, s) end end
local function who(id)                                      -- level, map, name, why he can't be reached now
    local pl = P.Net.players[id]
    local s = pl and pl.state
    if id >= 900 or type(s) ~= "string" then return nil end
    local fl, map = s:match("^%S+ %S+ %S+ %S+ %S+ (%d+) (%S+)")
    local lv = map and tonumber(map:match("^(%d%d)_%w+_Main$"))
    if not lv then return nil end
    local f, why, name = TPH.friends[id], nil, pl.name or ("player " .. id)
    if (tonumber(fl) or 0) & 16 ~= 0 or gtime() - (pl.state_time or 0) > 4 then why = name .. " is dead or loading - F6 again in a moment"
    elseif f and f.cine and gtime() - f.t < 15 and gtime() - f.cine < 240 then why = name .. " is in a cutscene - F6 again when it is over" end
    return lv, map, name, why
end
local function go(id, hops)
    local lv, map, name, why = who(id)
    local G = P.Game
    if not lv then return end
    if why then return say(why) end
    if not G or G.dead or G.loading or not valid(G.pawn) then return end
    if cine_now() then return say("You are in a cutscene - F6 again when it is over") end
    if not valid(Sec.sys) then return say("Can't load " .. name .. "'s level right now - F6 again in a moment") end
    if P.crumb then P.crumb("ch5w: F6 to level " .. lv) end
    say(("Loading level %d to get to %s..."):format(lv, name))
    T.run, T.conf, T.round = { id = id, name = name, map = map, lvl = lv, from = my_map(), t = gtime(), hops = hops or 0 }, nil, nil
    local s, tag = Sec.sys, "LevelStreaming." .. map:gsub("_Main$", "") .. ".0"
    local ok, r = pcall(function() return s:LoadLevelSection({ TagName = FName(nm(tag)) }, true, false, { TagName = FName("None") }) end)
    log("ch5w: F6 from %s to %s: %s %s", my_map(), tag, tostring(ok), tostring(r))
    if not ok or r == false then T.run = nil; say("Can't load " .. name .. "'s level right now - F6 again in a moment") end
end
-- main.lua, before it picks someone: here = the friends in our level. true = done here
function T.press(want, here)
    if T.run then say("On the way to " .. T.run.name .. "..."); return true end
    local mine, t, best = tonumber(tostring(my_map()):match("^(%d+)")), gtime(), nil
    if not mine then return false end
    for id, pl in pairs(P.Net.players or {}) do
        local lv, _, name, why = who(id)
        if lv and lv ~= mine and (type(want) ~= "string" or name:lower() == want:lower()) then
            local sc = lv * 10 + (why and 0 or 1)                -- the one who is furthest
            if not best or sc > best.sc or (sc == best.sc and id < best.id) then best = { id = id, lv = lv, name = name, sc = sc } end
        end
    end
    if not best then return false end
    if #here > 0 then                                            -- the friends in our level first; pressed again: on to him
        if type(want) == "string" then return false end
        local r = T.round
        if not r or t - r.t > 30 then r = { n = 0 }; T.round = r end
        r.n, r.t = r.n + 1, t
        if r.n <= #here then
            if r.n == #here and best.lv > mine and P.popup then pcall(P.popup, ("F6 again: to %s in level %d"):format(best.name, best.lv), "info") end
            return false
        end
        if best.lv < mine then T.round = nil; return false end
    elseif best.lv < mine and not (T.conf and T.conf.id == best.id and t - T.conf.t < 15) then
        T.conf = { id = best.id, t = t }
        say(("%s is back in level %d - F6 again: you go back there too"):format(best.name, best.lv))
        return true
    end
    go(best.id)
    return true
end
table.insert(P.Handlers.unload, function()
    local r = T.run
    if not r then return end
    if r.left then r.arr = nil; return end
    r.left = gtime()
    if P.C5R then P.C5R.follow(r.id) end
end)
table.insert(P.Handlers.leave, function(id) if T.run and T.run.id == id then T.run.gone = true end end)
table.insert(P.Handlers.tick, function(dt, have)
    local r, t = T.run, gtime()
    if not r or not have or t - (r.at or 0) < 0.5 then return end
    r.at = t
    if not r.left then
        if t - r.t > 30 then T.run = nil; say("Level " .. r.lvl .. " did not load - F6 again") end
        return
    end
    r.arr = r.arr or t
    if t - r.arr < 4 then return end
    local lv, map, _, why = who(r.id)
    if my_map() ~= r.map then T.run = nil; log("ch5w: F6: in %s, not in %s - stopped", my_map(), r.map); return end
    if r.gone or t - r.arr > 300 then T.run = nil; return end
    if cine_now() or t - (r.scene or -10) < 1.5 then
        if cine_now() then r.scene = t end
        if not r.told then r.told = true; say(("You get to %s after this scene"):format(r.name)) end
        return
    end
    if not lv or why then return end                              -- (he is dead / loading / in a scene: we wait here)
    if map == r.map then T.run = nil; if P.tp_request then P.tp_request(r.name, true) end; return end
    T.run = nil
    if lv > r.lvl and r.hops < 3 then go(r.id, r.hops + 1) else say(("%s is in level %d now - F6 again"):format(r.name, lv)) end
end)
end

-- 05 workshop code (12-18 #43) ---------------------------------------------------------------------------------------
-- The workshop puzzle (05-10) is random per game: which of the 4 shelves is the solution shelf, shelf numbers, letters,
-- the item and the code ("24-SP" on the whiteboard -> item 4 of shelf 2 with letters SP -> code on it). Beta: "its 24-bz
-- smth" / "its 67 sp for me". Now everyone takes the puzzle of the player with the LOWEST id: he sends "w5k <state>"
-- (every 10 s while in level 5 with friends there), the others write it into their manager + shelves and call the BP's
-- own setters with those values (no Generate Code = no new random): Set Shelf ID(letter, number), Set Item Codes(code,
-- number, letter), Set Keypad Code(code), Update Whiteboard Hint(number, item, letter - 4). Arguments seen live with hooks
-- on the game's own ReceiveBeginPlay (12-18). Not after the keypad was used here.
do
local WK = { at = -100, applied = nil }
W.WK = WK
local function wcall(a, fn, ...)
    local args = table.pack(...)
    local ok, err = pcall(function() a[fn](a, table.unpack(args, 1, args.n)) end)
    if not ok then log1("wk " .. fn, "workshop %s: %s", fn, tostring(err)) end
    return ok
end
local function wk_mgr()
    if tonumber(tostring(my_map()):match("^(%d+)")) ~= 5 then return nil end
    local m = try(function() return FindFirstOf("BP_WorkshopPuzzleManager_C") end)
    if valid(m) then return m end
end
local function shelf_id(s) return (try(function() return s:GetFName():ToString() end) or ""):match("(%d%d%d%d%d%d%d%d%d%d)$") end
local function wk_used(m)
    local k = try(function() return m["Solution Keypad"] end)
    return valid(k) and try(function() return k.bHasBeenActivated end) == true
end
-- "<code> <solution shelf>:<item index> <shelf>:<number>:<letter>,..."
local function wk_read(m)
    local code = try(function() return m["Solution Code"]:ToString() end)
    if not code or not code:match("^%d+$") then return nil end
    local sol, parts = nil, {}
    pcall(function() m.Shelves:ForEach(function(_, e)
        local s = e:get()
        local id = shelf_id(s)
        if id then
            parts[#parts + 1] = ("%s:%d:%d"):format(id, s["Shelf Number"], s["Letter Index"])
            if s["Is Solution Shelf"] == true then
                local d = {}
                pcall(function() s["Solution Code"]:ForEach(function(_, x) d[#d + 1] = tostring(x:get()) end) end)
                if table.concat(d) == code then sol = id .. ":" .. tostring(s["Solution Item Index"]) end
            end
        end
    end) end)
    if not sol or #parts ~= 4 then return nil end
    table.sort(parts)   -- (live 12-19: the Shelves order differs per game: unsorted, the same puzzle was written in every 10 s)
    return code .. " " .. sol .. " " .. table.concat(parts, ",")
end
local function wk_apply(m, st)
    local code, sol, sidx, list = st:match("^(%d+) (%d+):(%d+) ([%d:,]+)$")
    if not code then return false end
    sidx = tonumber(sidx)
    local SH = {}
    for id, n, l in list:gmatch("(%d+):(%d+):(%d+)") do SH[id] = { tonumber(n), tonumber(l) } end
    local shelves = {}
    pcall(function() m.Shelves:ForEach(function(_, e) shelves[#shelves + 1] = e:get() end) end)
    if #shelves ~= 4 or not SH[sol] then return false end
    for _, s in ipairs(shelves) do if not SH[shelf_id(s) or ""] then return false end end
    local dg = {}
    for c in code:gmatch("%d") do dg[#dg + 1] = tonumber(c) end
    local solshelf
    for i, s in ipairs(shelves) do
        local id = shelf_id(s)
        local d = SH[id]
        pcall(function()
            s["Shelf Number"] = d[1]; s["Letter Index"] = d[2]
            s["Is Solution Shelf"] = id == sol; s["Solution Item Index"] = id == sol and sidx or 0
            m["Shelf Number IDs"][i] = d[1]; m["Letter Indexes"][i] = d[2]
        end)
        if id == sol then
            solshelf = s
            pcall(function() for j, x in ipairs(dg) do s["Solution Code"][j] = x end end)
            pcall(function() m["Solution Shelf"] = i - 1; m["Last Shelf"] = s end)
        end
        wcall(s, "Set Shelf ID", d[2], d[1])
    end
    pcall(function() for j, x in ipairs(dg) do m["Solution Code Int"][j] = x end; m["Solution Code"] = code end)
    for _, s in ipairs(shelves) do local d = SH[shelf_id(s)]; wcall(s, "Set Item Codes", code, d[1], d[2]) end
    wcall(m, "Set Keypad Code", code)
    local item = try(function() return solshelf["Item Numbers"][sidx + 1] end)
    if type(item) == "number" then wcall(m, "Update Whiteboard Hint", SH[sol][1], item, SH[sol][2] - 4) end
    return true
end
table.insert(P.Handlers.tick, function(dt, have)
    if not have then return end
    local t = gtime()
    if t - WK.at < 10 then return end
    WK.at = t
    if not Coop.active() or not friends_here() then return end
    local me = P.Net.myid or 0
    -- (only the lowest id sends; live 12-18: a ghost entry of an old connection - no states - does not count)
    for id, pl in pairs(P.Net.players or {}) do
        -- (review 12-19: only a lower id in OUR level counts - in another one he has no puzzle to send)
        local map = type(pl.state) == "string" and pl.state:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)")
        if id < me and pl.state_time and t - pl.state_time < 5 and (not map or not P.Game or map == P.Game.map) then return end
    end
    local m = wk_mgr()
    if not m or wk_used(m) then return end
    local st = wk_read(m)
    if st then Coop.send_event("w5k", st) end
end)
Coop.on("w5k", function(from, st)
    st = tostring(st or "")
    -- (live 12-18: a section streamed in again = the puzzle is new and random again: compared with what is there now)
    if #st > 200 or from >= (P.Net.myid or 0) then return end
    local m = wk_mgr()
    if not m or wk_used(m) then return end
    if wk_read(m) == st then WK.applied = st; return end
    if wk_apply(m, st) then
        WK.applied = st
        log("ch5w: workshop puzzle taken over from player %s (code %s)", tostring(from), st:match("^%d+") or "?")
    end
end)
table.insert(P.Handlers.unload, function() WK.applied = nil end)
end

local ns, nt = 0, 0
for _, d in pairs(CLASSES) do if type(d) == "table" then ns = ns + 1 elseif type(d) == "string" then nt = nt + 1 end end
log("Chapter 5 world sync loaded (%d class lines shared, %d still to do)", ns, nt)
