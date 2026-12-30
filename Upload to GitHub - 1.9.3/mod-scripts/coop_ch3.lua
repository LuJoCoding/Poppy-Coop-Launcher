-- PoppyCoop - Chapter 3 ("Deep Sleep", Unreal 5) world sync (state based, modelled on coop_ch5.lua)
--
-- Chapter 3 runs its puzzles in C++ that UE4SS hooks don't see, so (like Chapter 5) the world STATE is read
-- about once a second and what changed is sent to the friends:
--   G  story/progress tags      PlaytimeGameState.GameTags            -> GrantGameTag (allow-listed area tags only)
--   U  doors, buttons, switches SimulatedHandInteractable.CurUses     -> AttemptActivate(true) until as many uses
--                                (doors: open/closed = CurUses odd/even -> one AttemptActivate when it differs)
--   K  unlocked                 HandInteractable.bLocked true->false  -> Unlock(false)   (locking stays local)
--   L  levers                   BP_Lever_C "Up?" -> true              -> FlipUp()
--   P  hand scanner powered     GenericHandScanner.bIsPowered         -> SetIsPowered(true)
--   Q  hand scanner scanned     GenericHandScanner.bScanCompletedOnce -> OnScanComplete()  (config sync_scanners, off)
--   R  power receivers          ReceiverBase.HasPower -> true         -> PowerOn(nil, true) (config sync_power, off)
--                                ONLY battery receivers (class BP_ReceiverNew_C): generators (BP_GeneratorBase_C),
--                                generator receivers and the final boss's BP_SteamBlockerReceiver_C derive from
--                                ReceiverBase too and are never read or powered (round 4, WALK.md item 6)
--   D  dome state               gs:GetDomeState() (EDomeState 0..5)   -> gs:SetDomeState(n)   "D <n> dome"
--                                highest wins, never set back (config sync_dome_state, on)
--   E  generator state          gs:GetGeneratorState(id 0..5)         -> gs:SetGeneratorState(id, st)  "E <st> <id>"
--                                sent only when it CHANGES while we play (never a first read: an unset save may
--                                read 0 = Online); only "forward" by GEN_RANK (config sync_generators, OFF since
--                                round 5: GEN_RANK is a guess - every generator transition is LOGGED to learn it)
--                                (round 5: D/E are applied only right after an area load / respawn (ARRIVE s), never
--                                while the area's level script says a scripted sequence runs (LSD busy); in the
--                                Dome later too with sync_dome_live)
--   M  doors/movers outside SimulatedHandInteractable (MOVERS below)  "M 1|0 <id>" (1 open, 0 closed again)
--                                open-only apply; Blockout_LockdownDoor_BP_C (HSH) verified: OpenDoor()
--                                (sync_doors_ext, on); the other classes have unverified BP arities (sync_doors_exp, off)
--                                lockdown doors (round 5): never applied while a lockdown runs here (one of ours was
--                                closed by the game, a level-script lock/busy flag) - see lock_state()
--   F  level script flags       MP_*_Functionality_C bools (LSD below) "F 1 <map>:<flag>" -> its custom event
--                                (sync_levelscript_exp, off: no event arity is verified; flag changes are LOGGED always)
--                                + scanners in Intro/Bridge: a friend's Q calls the level script's scanner handler
--   V  ride started             an elevator / cable car started moving here "V 1 <id>" - transient, not in the
--                                ledger: popup on the friends (sync_rides, on); ride along (sync_rides_exp, off)
--                                (the first move after a ride streams in is ignored; one per ride per RIDE_COOLDOWN s)
--   I  items                   pawn.InventoryComponent.Items (DisplayName x Quantity) -> upgrade event / AddToInventory
--                                (+ "I 1 Grabpack2Upgrade" when the tag Items.Grabpack2 appears -> "Activate Grabpack 2")
--   X  picked-up world item     the Item actor next to the player when the item came in -> K2_DestroyActor on the friends
--   C  checkpoint               GetCheckpointID() "seq,id": the furthest checkpoint reached in that map -> SetCheckpointID(id)
--                                when it is further in the story than ours (1.7.10: cp_rank - the ids count up through
--                                the chapter, only the Final's id 2 is out of line)
--                                keyed by MAP (world name) + id: GPZ/Final triggers have LevelToLoad 0 and Final's id 2
--                                is Intro's id 2 too - "C MP_FinalEncounter_Main" and "C MP_IntroTunnels_Main" are apart
-- Network: event "c3", entries "<K> <value> <id>" joined by ";" ("!" in front of the payload = late-join catch-up).
--   U <uses> <obj>  K 1 <obj>  L 1 <obj>  P 1 <obj>  Q 1 <obj>  R 1 <obj>  M 1|0 <obj>  V 1 <obj>
--   G 1|0 <tag>  I <qty> <item name>  X <norm name> <obj>  C <seq>,<id> <map>  D <n> dome  E <st> <gen id>
--   F 1 <map>:<flag>          (<obj> = "<sublevel>:<actor name>"; unknown kinds are ignored by older versions)
-- Config keys (Cfg, read live): sync_activations sync_story sync_inventory sync_hands sync_destroy share_checkpoints
--   popups (on) sync_power sync_scanners (off) | round 4: sync_dome_state sync_doors_ext sync_rides (on)
--   sync_generators (off since round 5) sync_dome_live sync_dome_save sync_doors_exp sync_levelscript_exp sync_rides_exp (off)
-- Objects are named "<sublevel>:<actor>" (level placed actors have the same name in every game). Everything
-- that happened is kept in a ledger: late joiners get it, and an object that streams in (again) is brought to
-- the shared state when it is first seen. A change that came from the network is in the ledger already, so
-- reading it back locally never sends it again (no echo loops).
--
-- UE4SS 3.0.1 in Chapter 3: pcall does NOT catch UE4SS errors (wrong arity/type abort the whole callback), so
-- every UFunction below is called with the exact parameters from the game's PDB (see the report / comments).
-- Kept actors are never touched through an old wrapper: an area that streams out frees them (IsValid on a
-- freed actor crashed UE4SS before) - each read finds the actor again by its path and checks its address.
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
-- 1.8.8: every UE member name built at run time goes through (P.nm or tostring)()  (no top-level local: 200 limit) (keeps the Lua string alive: UE4SS caches its
-- pointer - GC of a concatenated name caused the CH2 memcmp crashes, see SafeUE.nm in main.lua)
if not P or P.CHAPTER ~= 3 then return end
local Coop, log, valid, try, Cfg, Game = P.Coop, P.log, P.valid, P.try, P.Config, P.Game

local function on(v, def) if v == nil then return def end return v == true or v == "true" end
-- read live: the host's room settings can arrive after this file is loaded
local function opt(k, def) return on(Cfg[k], def ~= false) end

local EVENT = "c3"
local POLL = 1.0          -- seconds between state reads (tags, inventory, checkpoint, sending)
local SLICES = 4          -- the objects are read in 4 slices spread over each POLL (no spike once a second)
local SCAN_STEP = 1.0     -- one actor class is looked up (FindAllOf, several ms) per step: a full round every ~6 s
local SCAN_FAST = 0.5     -- ...faster for the first two rounds in a new world
local MAX_SEND = 80       -- changes sent per read at most
local BATCH = 12          -- entries per network message at most (1.9.5: and by bytes, see Coop.send_list in main.lua)
local INBOX_PER_TICK = 40 -- received entries handled per frame at most
local RETRY = 2.0         -- seconds between AttemptActivate tries on one object
local MAX_TRIES = 4       -- tries without progress before giving up on an object
local MAX_ACT = 8         -- AttemptActivate calls per pass at most (an area full of open doors streaming in)
local NEAR = 800          -- an item with the picked-up item's row name this close to the player is the one
                          -- (no "any item nearby" fallback: an X entry destroys that actor for every friend)
local OBJ_PER_SLICE = 60  -- objects read per slice at most...
local SLICE_BUDGET = 0.0015 -- ...and for at most this long (s); the rest waits for the next slice (big areas)
local NAMES_PER_STEP = 120  -- new actors named (GetFullName) per scan step at most; the rest the next step
local TAG_HOLD = 2.0      -- a new story tag is sent once it has stayed this long (short-lived state tags don't)
local RECV_ITEM_TTL = 10  -- s: how long a friend's new item can still remove "the same" pickup here (fallback)
local FRIEND_NEAR = 1500  -- ...and only an item this close to where the friend was
local stats = { sent = 0, recv = 0, applied = 0, pending = 0 }

-- areas: every area is its own world (MP_*_Main). Index = the game's ELevelSpawn / LevelToLoad enum.
local MAPS = { "MP_IntroTunnels_Main", "MP_Dome_Main", "MP_GasProductionZone_Main", "MP_DreamOne_Main",
    "MP_HomeSweetHome_Main", "MP_School_Main", "MP_Bridge_Main", "MP_Playhouse_Main", "MP_CounselorsOffice_Main",
    "MP_DreamTwo_Main", "MP_FinalEncounter_Main" }
local MAP_IDX = {}
for i, m in ipairs(MAPS) do MAP_IDX[m] = i - 1 end
local HUB = 1             -- the Dome: the hub between the areas

-- story tags: ALLOW-LIST. Only "Playtime.<Area>.<...>" tags are shared (sample: "Playtime.Dome.Day"), and only
-- applied in that area. Not shared: Playtime.LevelStreaming.*, Items.* (an item tag without the item breaks the
-- game's own checks), and anything that sounds like a cutscene / chase / UI / player / streaming state.
-- Every tag seen is logged once ("ch3: game tag ... shared/kept local") to extend the list from real logs.
local TAG_AREA = { introtunnels = 1, intro = 1, tunnels = 1, dome = 2, gasproductionzone = 3, gpz = 3, gas = 3,
    dreamone = 4, dream1 = 4, homesweethome = 5, hsh = 5, school = 6, bridge = 7, playhouse = 8,
    counselorsoffice = 9, office = 9, counselors = 9, dreamtwo = 10, dream2 = 10, finalencounter = 11, final = 11 }
local TAG_SUB = { "cutscene", "cinematic", "sequence", "tutorial", "hint", "death", "dead", "jumpscare", "scare",
    "chase", "checkpoint", "music", "audio", "sound", "dialog", "subtitle", "voice", "load", "stream", "teleport",
    "debug", "cheat", "widget", "camera", "player", "item", "inventory", "pickup", "grabpack", "hand", "mask",
    "tape", "note", "collect", "save", "spawn", "overlap", "trigger", "enter", "inside", "temp", "transient", "menu" }
local TAG_SEG = { ui = true, hud = true, vo = true, cam = true, key = true, keys = true }
-- STATE tags (REVIEW2 M5): a tag that flips back and forth (day/night, power on/off...) must not be shared:
-- grants are applied, revokes are not, so a friend would end up with both halves of a pair. Known ones go here
-- (exact name, or a prefix ending in "."), e.g.
--   ["Playtime.Dome.Night"] = true, ["Playtime.Dome.Day"] = true     -- if the Dome's day turns out to cycle
--   ["Playtime.School.Blackout."] = true                             -- a whole namespace
-- Empty until real logs show such a pair (round-2 test: only Playtime.Dome.Day was shared, never revoked).
-- Besides, a shared tag that the game REVOKES itself (here, or a friend's "G 0") is learned as a state tag for
-- this session: it is not applied or sent again, and logged "ch3: ... looks like a state tag" to extend the list.
local STATE_TAGS = {}
local StateLearned = {}
local function state_tag(t)
    if StateLearned[t] or STATE_TAGS[t] then return true end
    for k in pairs(STATE_TAGS) do
        if k:sub(-1) == "." and t:sub(1, #k) == k then return true end
    end
    return false
end
local function learn_state(t, why)
    if StateLearned[t] or STATE_TAGS[t] then return end
    StateLearned[t] = true
    log("ch3: %s looks like a state tag (%s) - not shared any more (add it to STATE_TAGS)", t, why)
end
local TagMap = {}   -- tag -> map name (false = not shared); cached
local function tag_map(t)
    local c = TagMap[t]
    if c ~= nil then return c end
    c = false
    local segs = {}
    for s in t:lower():gmatch("[^%.]+") do segs[#segs + 1] = s end
    local area = #segs >= 3 and segs[1] == "playtime" and TAG_AREA[segs[2]]
    if area then
        c = MAPS[area]
        local rest = table.concat(segs, ".", 3)
        for _, w in ipairs(TAG_SUB) do if rest:find(w, 1, true) then c = false; break end end
        for i = 3, #segs do if TAG_SEG[segs[i]] then c = false end end
    end
    TagMap[t] = c
    return c
end
local function wanted_tag(t) return tag_map(t) ~= false and not state_tag(t) end

local function norm(s) return (tostring(s or ""):lower():gsub("[^%w]", "")) end
local function now() return os.clock() end

-- ledger -------------------------------------------------------------------------------------------------------
-- key "<K> <id>" -> value string ("1"/"0", a number, for X the item's normalised name, for C "seq,id")
local Ledger, Order = {}, {}
P.c3_at = {}
local NUMERIC = { U = true, I = true, D = true }   -- (D: EDomeState only goes up: 0 FirstTimeDome .. 5 Sky_Dome_Finished)
-- EGeneratorState 0 Online, 1 Offline, 2 Rerouted, 3 NoConnection: the story order is NOT verified - assumed
-- NoConnection < Offline < Rerouted < Online (a generator is brought back online). Only a higher rank is applied.
local GEN_RANK = { [3] = 0, [1] = 1, [2] = 2, [0] = 3 }
local function gen_rank(v) return GEN_RANK[tonumber(v) or -1] or -1 end
local function cp_val(v)
    local s, i = tostring(v or ""):match("^(%d+),(%d+)$")
    return tonumber(s), tonumber(i)
end
local function remember(key, val)
    if Ledger[key] == nil then Order[#Order + 1] = key end
    Ledger[key] = val
    P.c3_at[key] = P.game_time()                       -- (modreview 12-23: see the join handler)
end
-- merge a received value; true = it is news (newer than what we knew)
local function merge(key, val, live)
    local old = Ledger[key]
    local k = key:sub(1, 1)
    if NUMERIC[k] then
        local n, o = tonumber(val), tonumber(old)
        if not n then return false end
        if o and n <= o then return false end
    elseif k == "C" then
        -- the newest checkpoint wins (seq counts up with every new checkpoint anyone reaches in that map)
        local s, i = cp_val(val)
        if not s then return false end
        local os_, oi = cp_val(old)
        if os_ and (s < os_ or (s == os_ and i <= oi)) then return false end
    elseif k == "W" or k == "B" or k == "S" then                          -- (1.9.8: S = battery sockets, DoorCls.seat_tick)
        local n, o2 = tonumber(tostring(val):match("^(%d+)")), tonumber(tostring(old or ""):match("^(%d+)"))
        if not n or (o2 and n <= o2 and not (k == "S" and n == o2 and tostring(val) > tostring(old))) then return false end   -- (S: both at once = one winner)
    elseif k == "E" then
        -- 1.9.7 (sleep 12-17): with sync_generators off only "Rerouted" (2 = power sent to the Dome, the last step of
        -- every generator; the Dome's progress % counts them) is taken - nothing else is known to be "forward"
        if not opt("sync_generators", false) then
            if tostring(val) ~= "2" or old == "2" then return false end
            remember(key, val)
            return true
        end
        if gen_rank(val) < 0 then return false end
        if old ~= nil and gen_rank(val) <= gen_rank(old) then return false end
    elseif old == val and not (live and k == "Y") then return false end   -- (1.9.1: Y = put back where it was: apply again)
    remember(key, val)
    return true
end
local function entry_of(key) return key:sub(1, 1) .. " " .. tostring(Ledger[key]) .. " " .. key:sub(3) end

local Outbox = {}
local Inbox, Pending = {}, {}   -- received entries to handle / entries waiting for their target to load
local InHead, InTail = 1, 0     -- Inbox is a queue: Inbox[InHead..InTail] (REVIEW3 L4: no table.remove(1))
local function send(key, val)
    remember(key, tostring(val))
    Outbox[#Outbox + 1] = entry_of(key)
end
local function flush()
    if #Outbox == 0 then return end
    if not Coop.active() then Outbox = {}; return end     -- (nobody to tell: the ledger catches them up on join)
    -- MAX_SEND per read at most; the rest is carried over to the next read (REVIEW3 L2: was dropped)
    local n = math.min(#Outbox, MAX_SEND)
    Coop.send_list(nil, EVENT, "", Outbox, 1, n, BATCH)
    stats.sent = stats.sent + n
    if #Outbox > n then
        local rest = {}
        for i = n + 1, #Outbox do rest[#rest + 1] = Outbox[i] end
        log("ch3: %d changes at once - %d sent, %d follow with the next read", #Outbox, n, #rest)
        Outbox = rest
    else
        Outbox = {}
    end
end

-- popups -------------------------------------------------------------------------------------------------------
local LastPopup = {}
local function friend_name(from)
    local who = "A friend"
    pcall(function() local pl = P.Net.players[from]; if pl and pl.name then who = pl.name end end)
    return who
end
local function popup_from(from, text, always, kind)
    if not opt("popups") or not P.popup then return end
    local t = now()
    if not always and (LastPopup[from] or -10) + 3 > t then return end   -- one per friend every 3 s
    LastPopup[from] = t
    pcall(P.popup, friend_name(from) .. " " .. text, kind)
end
-- where a friend is (their last state, same map only): { X, Y, Z } or nil
local function friend_pos(from)
    local pl = P.Net.players[from]
    local s = pl and pl.state
    if type(s) ~= "string" then return nil end
    local x, y, z, map = s:match("^(%S+) (%S+) (%S+) %S+ %S+ %d+ (%S+)")
    if map ~= Game.map or not tonumber(x) then return nil end
    return { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
end
-- "MP_School_Functionality:BP_Door_B_Clean_C_3" -> "door" (nil = no popup: drawers, cabinets...)
local function what(id)
    local n = (id:match(":(.+)$") or id):lower()
    for _, w in ipairs({ "cabinet", "counter", "fridge", "drawer", "filing" }) do if n:find(w, 1, true) then return nil end end
    for _, w in ipairs({ { "door", "door" }, { "gate", "gate" }, { "button", "button" }, { "switchbox", "switchbox" }, { "vent", "vent cover" },
        { "cutout", "cutout" }, { "receiver", "receiver" }, { "panel", "panel" } }) do
        if n:find(w[1], 1, true) then return w[2] end
    end
    return "switch"
end
-- 1.8.4: a door by its CLASS as well (actors named StaticMeshActor_* are doors too: Office frame doors, School
-- Door_G, HSH Door_HSH_01, Playhouse Door_F) - by name only they were counted like buttons, not open/closed
-- (one table: this file's main chunk is at Lua's 200-locals limit)
local DoorCls = { ids = {} }
function DoorCls.is(cls)
    local c = (cls or ""):lower()
    for _, w in ipairs({ "cabinet", "counter", "fridge", "drawer", "filing" }) do if c:find(w, 1, true) then return false end end
    return c:find("door", 1, true) ~= nil
end
function DoorCls.what(id) if DoorCls.ids[id] then return "door" end return what(id) end
local function popup_for(from, kind, val, id)
    if not opt("activity_popups", false) then return end    -- 1.8.2: launcher "Friend activity messages" off
    if kind == "U" then
        local w = DoorCls.what(id)
        if not w then return end
        if w == "door" then popup_from(from, ((tonumber(val) or 1) % 2 == 1 and "opened" or "closed") .. " a door")
        else popup_from(from, "used a " .. w) end
    elseif kind == "K" then local w = DoorCls.what(id); if w then popup_from(from, "unlocked a " .. w) end
    elseif kind == "L" then popup_from(from, "pulled a lever")
    elseif kind == "P" then popup_from(from, "powered a hand scanner")
    elseif kind == "Q" then popup_from(from, "used a hand scanner")
    elseif kind == "R" then popup_from(from, "restored power")
    elseif kind == "I" then popup_from(from, "found " .. (id == "Grabpack2Upgrade" and "Grabpack 2" or id), true)
    elseif kind == "M" and val == "1" then
        popup_from(from, id:find("BP_Car_C", 1, true) and "moved a car" or ("opened a " .. (what(id) or "door")))
    elseif kind == "D" then popup_from(from, "moved the story on - the Dome changes", true)
    elseif kind == "E" and tonumber(val) == 0 then popup_from(from, "brought a generator online", true)
    elseif kind == "E" and tonumber(val) == 2 then popup_from(from, "sent a generator's power to the Dome", true)
    elseif kind == "F" then popup_from(from, "solved a puzzle step")
    end
end

-- world objects ------------------------------------------------------------------------------------------------
local function dist(a, b)
    if not (a and b) then return math.huge end
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end
local function set_of(list) local s = {}; for _, v in ipairs(list) do s[v] = true end return s end
local M_HSH, M_SCH, M_BRI, M_PLH, M_OFF = "MP_HomeSweetHome_Main", "MP_School_Main", "MP_Bridge_Main", "MP_Playhouse_Main", "MP_CounselorsOffice_Main"
local M_INTRO, M_DOME, M_GPZ, M_FIN = "MP_IntroTunnels_Main", "MP_Dome_Main", "MP_GasProductionZone_Main", "MP_FinalEncounter_Main"
-- doors / movers that are no SimulatedHandInteractable (WALK.md item 3). Looked up only in the areas where the
-- census found them (maps). read(o, a) -> open? (true/false, nil = can't read now); open(a) = the apply call.
-- verified = the apply's arity was tested in game; the others are BP custom events whose arity UE4SS 3.0.1 can't
-- read ("()" by name only) - a wrong arity is an uncatchable "Error:" that aborts this frame's callback, so they
-- only run with sync_doors_exp (each object is tried once per stream-in: o.done is set BEFORE the call).
local MOVE_MIN = 40       -- uu: a mover's part this far from where it was first seen = open (no state property)
local function comp_open(name)
    return function(o, a)
        local c = a[(P.nm or tostring)(name)]
        if not valid(c) then return nil end
        local l = c:K2_GetComponentLocation()           -- USceneComponent::K2_GetComponentLocation() (no params)
        if not l then return nil end
        local p = { X = l.X, Y = l.Y, Z = l.Z }
        o.p0 = o.p0 or p                                -- (first seen = closed; a door restored open by the save
        return dist(p, o.p0) > MOVE_MIN                 --  reads closed until it moves - documented risk)
    end
end
-- 1.8.4: native open for every door that moves through a SimulatedTransform component:
-- USimulatedTransformComponent::StartMovement(EMovementDirection, bool bForceMovement) - 2 params (PDB);
-- tested 2026-12-01 on the Intro pull door: direction 0 = open (moved up 200), 1 = closed again
-- power poles: PoleRotatorComp is a USimulatedTransformComponent (checked live: K2_GetComponentRotation / IsMoving);
-- AEnhancedElectricalPole::RotatePole(bool bPositiveForce) turns it one step (live: true = yaw -45 in the Intro)
function DoorCls.adiff(a, b) return (a - b + 540) % 360 - 180 end
-- powered: the pole's own OnPoweredBegin / OnPoweredEnd (no params, PDB) are hooked once per class; the hook only
-- records the state by address (tested 2026-12-02: OnPoweredBegin() on a pole = its powered glow)
DoorCls.pole_pw, DoorCls.pole_hooked = {}, {}
function DoorCls.pole_hook(a)
    local cls = a:GetClass()
    local full = cls and cls:GetFullName()
    local cpath = full and full:match("^%S+ (.+)$")
    local caddr = cls and cls:GetAddress()
    if not cpath or DoorCls.pole_hooked[cpath] == caddr then return end
    DoorCls.pole_hooked[cpath] = caddr
    for _, ev in ipairs({ "OnPoweredBegin", "OnPoweredEnd" }) do
        local on = ev == "OnPoweredBegin"
        -- 1.8.8: hook it where the function IS (a subclass such as BP_EnhancedElectricalPole_WithHeight_C doesn't
        -- declare it: RegisterHook on "<subclass>:OnPoweredBegin" raised "no UFunction with the specified name" -
        -- a UE4SS error pcall can't catch - and aborted the whole object pass; playtest log 2026-12-06 19:54)
        local c, path = cls, nil
        for _ = 1, 6 do
            local f = c and c:IsValid() and c:GetFullName()
            local cp = f and f:match("^%S+ (.+)$")
            if not cp then break end
            local fn = try(StaticFindObject, cp .. ":" .. ev)
            if valid(fn) then path = cp .. ":" .. ev; break end
            c = c:GetSuperStruct()
        end
        local key = path and ("fn " .. path)
        if path and not DoorCls.pole_hooked[key] then
            DoorCls.pole_hooked[key] = true
            local B = DoorCls.LSB                                        -- (= LS.B, declared later; queued: b_hook_step)
            B.queue = B.queue or {}
            B.queue[#B.queue + 1] = { path = (P.nm or tostring)(path), fn = ev, map = Game.map, cpath = cpath,
                cb = function(ctx)
                    pcall(function() DoorCls.pole_pw[ctx:get():GetAddress()] = on end)   -- (guarded: never raise in a hook)
                end }
        end
    end
end
function DoorCls.pole_read(a)
    local c = a.PoleRotatorComp
    if not valid(c) then return nil end
    local r = ROTIN(c:K2_GetComponentRotation())
    if not r then return nil end
    DoorCls.pole_hook(a)
    return { yaw = math.floor(r.Yaw + 0.5) % 360, mv = c:IsMoving() == true, hh = a:IsAnyHandAttachedToHandles() == true,
             pw = DoorCls.pole_pw[a:GetAddress()] == true }
end
function DoorCls.pole_step(o, cur, t)
    if cur.mv or cur.hh or t < (o.o_next or 0) then return end
    if o.o_last then                                   -- what did the last step do? (sign learned once)
        local moved = DoorCls.adiff(cur.yaw, o.o_last.yaw)
        if math.abs(moved) < 2 then o.o_dead = (o.o_dead or 0) + 1
        elseif o.flip == nil then o.flip = (moved > 0) == o.o_last.pos end   -- (true turned it UP: inverted pole)
        o.o_last = nil
    end
    local d = DoorCls.adiff(o.o_goal, cur.yaw)
    if math.abs(d) < 10 then log("ch3: pole %s at the friend's angle %d", o.id, cur.yaw); o.o_goal = nil; return end
    if (o.o_tries or 0) >= 12 or (o.o_dead or 0) >= 3 then
        log("ch3: pole %s does not turn - given up", o.id)
        o.o_goal, o.yaw_ignore, o.yaw_stuck = nil, Ledger["O " .. o.id], cur.yaw   -- (no sending ours back over theirs)
        return
    end
    local a = DoorCls.fresh(o)                         -- (fresh is defined further down: through DoorCls)
    if not a then return end
    local pos = d < 0                                  -- (live: true turns it to a smaller yaw)
    if o.flip then pos = not pos end
    o.o_last, o.o_tries, o.o_next, o.o_quiet = { yaw = cur.yaw, pos = pos }, (o.o_tries or 0) + 1, t + 0.35, t + 4
    a:RotatePole(pos)
    stats.applied = stats.applied + 1
end
function DoorCls.sim_start(name)                  -- (in DoorCls: the main chunk is at the 200-locals limit)
    return function(a)
        local c = a[(P.nm or tostring)(name)]
        if valid(c) then c:StartMovement(0, true) end
    end
end
local function bp_event(ev)
    return function(a)
        local fn = a[(P.nm or tostring)(ev)]
        if not fn then log("ch3: %s has no %s", tostring(a:GetFName():ToString()), ev); return end
        fn(a)                                           -- BP custom event, by name "()" (UNVERIFIED arity)
    end
end
local MOVERS = {
    -- HSH x21, SaveableActor. State enum 0 closed / 1 open. OpenDoor() VERIFIED (moved 295u, State 0->1),
    -- SetObjectState(1) VERIFIED (1 param, opens too) = the fallback if it is still closed 3 s later
    -- lockdown = only applied while no lockdown runs here (lock_state, REVIEW3 M6)
    { cls = "Blockout_LockdownDoor_BP_C", maps = { M_HSH }, verified = true, closes = true, lockdown = true,
      read = function(o, a) return tonumber(a.State) == 1 end,
      open = function(a) a:OpenDoor() end,
      fallback = function(a) a:SetObjectState(1) end },
    -- 1.8.4: opened through the component's native StartMovement (sim_start) - on by default
    { cls = "Blockout_SimSlideDoor_BP_C", maps = { M_HSH }, verified = true, read = comp_open("SimulatedTransform"), open = DoorCls.sim_start("SimulatedTransform") },
    -- 1.8.8 (B3, sync census: not covered): the HSH secret doors of the later house puzzle (HSHSecretDoorOpen/2 in
    -- the level script) - moved by the same SimulatedTransform component as the slide doors above
    { cls = "Blockout_HSHSecretDoorSecondary_Bp_C", maps = { M_HSH }, verified = true, read = comp_open("SimulatedTransform"), open = DoorCls.sim_start("SimulatedTransform") },
    { cls = "BP_Door_HSH_Final_C", maps = { M_HSH }, verified = true, read = comp_open("Simulator"), open = DoorCls.sim_start("Simulator") },
    { cls = "BP_SlideDoor_01_C", maps = { M_BRI }, verified = true, read = comp_open("SimulatedTransform"), open = DoorCls.sim_start("SimulatedTransform") },
    -- Intro: the door behind the battery hand scanner. OpenLockedDoor() VERIFIED 2026-12-01 (0 params, moved 200 up)
    { cls = "Blockout_TriggerablePullDoor_BP_C", maps = { M_INTRO }, verified = true, read = comp_open("SimulatedTransform"),
      open = function(a) a:OpenLockedDoor() end, fallback = DoorCls.sim_start("SimulatedTransform") },
    -- timeline float 0 closed .. 1 open (track name is the asset's, same in every game)
    { cls = "BP_SimpleDoor_C", maps = { M_BRI, M_OFF },
      read = function(o, a) local v = tonumber(a["Timeline_NewTrack_0_6103C6DF47198AB292F410889D78A76F"]); if v then return v > 0.5 end end,
      open = bp_event("Open") },
    { cls = "BP_SimpleRotatingDoor_C", maps = { M_OFF },
      read = function(o, a) local v = tonumber(a.Alpha); if v then return v > 0.5 end end, open = bp_event("Open") },
    { cls = "Blockout_RotatingKeyDoor_BP_C", maps = { M_PLH },
      read = function(o, a) local v, d = tonumber(a.Angle), tonumber(a.DefaultAngle); if v and d then return math.abs(v - d) > 20 end end,
      open = bp_event("OpenDoor") },
    -- SimulatedInteractable (not Hand): Activate is native and not callable; its BP_HeavyLever_C IS synced as U.
    -- Read only (log + popup), no apply.
    { cls = "BP_HeavyGate_C", maps = { M_PLH }, read = function(o, a) return a.bFullyOpen == true end },
    -- 1.8.5: StartDrive() (BP event, no params) VERIFIED live 2026-12-03: the car winds up, drives its route and ends
    -- Finished=true / ObjectState=1 like a player's pull (SetObjectState(1) only set the flag, the car stayed)
    { cls = "BP_Car_C", maps = { M_HSH }, verified = true,
      -- 1.8.8 (B5): "open" as soon as it starts DRIVING (actor moved > 40 from where first seen), not only when
      -- Finished: the friend's car used to start only after ours had arrived (user: "cars not synced")
      read = function(o, a)
          -- 1.9.8 (H3, clip 12): StartDrive sets ObjectState = 1 at once; the 40 cm came late (slow start of the drive)
          if a.Finished == true or (tonumber(a.ObjectState) or 0) > 0 then return true end
          local l = a:K2_GetActorLocation()
          if not l then return nil end
          o.p0 = o.p0 or { X = l.X, Y = l.Y, Z = l.Z }
          return dist(l, o.p0) > MOVE_MIN
      end,
      open = function(a) if a.Finished ~= true then a:StartDrive() end end },
}
-- rides (WALK.md item 4): where the ride is (actor or a component) - a start is it moving after standing still.
-- ev = the start event (BP, UNVERIFIED arity) for sync_rides_exp ("ride along": only when we stand on/at ours)
local RIDES = {
    { cls = "BP_Elevator_Freight_C", maps = { M_HSH }, ev = "MoveElevator" },
    { cls = "BP_Elevator_DoubleGate_C", maps = { M_BRI, M_PLH, M_OFF }, ev = "MoveElevator" },
    { cls = "BP_HatchElevator_C", maps = { M_GPZ }, comp = "SimulatedTransform", ev = "Start Elevator" },
    { cls = "BP_TelefericCar_C", maps = { M_DOME, M_GPZ, M_INTRO }, ev = "StartMovement", what = "the cable car" },
}
-- level scripts (WALK.md item 2/9): flags = { property, event } (event nil = read + logged + sent, never applied).
-- Flag -> event pairs are taken from the names and from which actors the event references (MERGED_RefProperty
-- lists in clsx_hsh.txt: ActivateFullPower -> the HSH final door + moon, the head room buttons -> lockdown doors);
-- all UNVERIFIED, so only with sync_levelscript_exp. scan = the handler the scanner calls (Intro / Bridge).
-- busy = flags that say a scripted sequence / chase runs (no dome / generator state and no lockdown door is
--   applied then); lock = flags that say a lockdown / scare runs (only lockdown doors wait for those).
--   Names from the census (clsx_*.txt), meaning UNVERIFIED. A name the actor doesn't have is logged once; when
--   none of them can be read the state is "unknown" (then nothing is applied live, only right after a load).
local LSD = {
    [M_HSH] = { cls = "MP_HomeSweetHome_Functionality_C", flags = {
        { "HalfPower?", "Activate Half Power" }, { "FullPower?", "ActivateFullPower" },
        { "GirlsWingPowered?", "Girl Head Room Button Pressed" }, { "BoysWingPowered?", "Boy Head Room Button Pressed" },
        { "PuzzleComplete?" }, { "HVACPowered?" }, { "DoubleDoorUnlocked" }, { "HSHSecretDoorOpen" }, { "HSHSecretDoorOpen2" },
        { "Vent1Path?" }, { "Vent2Path?" }, { "Receiver1Activated" }, { "Receiver2Activated" }, { "PulledPlatform" } },
        lock = { "ActivateTimeOutJumpScare", "ActivateFinalNCScare" } },
    [M_SCH] = { cls = "1_Functionality_School_Proto4_2_C", busy = { "IsTeacherChaseActive" },
        -- 1.8.8 (B7): the Miss Delight chase only holds back story state / lockdown doors - the friends' puzzle events
        -- (batteries, power, green receivers) still run during it (playtest: "nothing synced in the chase")
        soft = { IsTeacherChaseActive = true }, flags = {
        { "LibraryDoorOpened" }, { "Door2Opened" }, { "Door3Opened" }, { "VideoDoorOpened" } } },
    [M_GPZ] = { cls = "1_Functionality_GasProductionZone_Proto3_2_C", busy = { "bInElevator" }, flags = {
        { "GasBeenTransformed?" }, { "FinishedBossFight?" }, { "PowerDestroyed" } } },
    [M_OFF] = { cls = "MP_CounselorsOffice_Functionality_C", flags = { { "Puzzle half completed" }, { "bHasPower" } } },
    [M_PLH] = { cls = "MP_Playhouse_Functionality_C", busy = { "AttackStarted?" }, flags = { { "PressurePlate1Active?" }, { "PressurePlate2Active?" } } },
    [M_INTRO] = { cls = "MP_IntroTunnels_Functionality_C", scan = "OnButtonPressed_Event", flags = {
        { "Level1_On" }, { "Level2_On" }, { "BreakRoomIsPowered0" }, { "BreakRoomIsPowered1" } } },
    [M_BRI] = { cls = "MP_Bridge_Functionality_C", scan = "Hand Scanner Pressed", flags = {} },
    [M_DOME] = { cls = "MP_Dome_Functionality_C", busy = { "Kissy Poppy Sequence Started" }, flags = {} },
    [M_FIN] = { cls = "MP_FinalEncounter_Functionality_C", flags = {},
        busy = { "bEncounterOngoing", "bHatchAttackOngoing", "bWaitingToStartCutscene" } },
}

local KINDS = {
    { cls = "SimulatedHandInteractable", k = "sim", deny = { BP_GreenReceiver_C = true } },   -- (1.8.8: green, see below)   -- doors, buttons, cabinets, switchboxes, cutouts
    { cls = "BP_Lever_C", k = "lever" },
    { cls = "GenericHandScanner", k = "scan" },
    -- (only battery receivers: GeneratorBase / BP_GeneratorReceiver_C / SteamBlockerReceiver are ReceiverBase too)
    { cls = "ReceiverBase", k = "recv", allow = { BP_ReceiverNew_C = true, BP_SteamBlockerReceiver_C = true } },   -- (1.8.8: + Final steam blockers, boss agent)
    { cls = "Item", k = "item" },                      -- world pickups (BP_InventoryItem_C, BP_VHS_Tape_C...)
    { cls = "CheckpointTrigger", k = "cp" },
    -- 1.8.4: batteries lying somewhere (where they came to rest: Y) and green receivers powered by the green hand (W)
    { cls = "BP_PickUpBattery_C", k = "batt" },
    { cls = "BP_PickUpBattery_Intense_C", k = "batt" },          -- 1.8.8: GPZ (runtime-spawned: spawn_id)
    -- 1.8.5: other things players carry / drag around in puzzles: same rest-position + carried sync as batteries
    -- (all HandInteractable: IsAttachedToHand; K2_SetActorLocation(AndRotation) like the batteries)
    -- (only HandInteractable classes - IsAttachedToHand checked in a live dump 2026-12-02)
    { cls = "BP_PickUp_C", k = "batt" }, { cls = "BP_Power_Cube_C", k = "batt" }, { cls = "BP_GeneratorPlug_C", k = "batt" },
    -- 1.8.8 (sync census): a copy of BP_PickUp_C that doesn't derive from it (HandInteractable too): the School's
    -- Limon (BP_Limon_C). (Not the GPZ BP_PickUpBattery_Intense_C: spawned at runtime, its name differs per game.)
    { cls = "BP_Limon_C", k = "batt" },
    -- grab turrets (HSH, Bridge, Office): a pawn the player gets into; aim + its hand are shown to the friends
    { cls = "GrabTurret", k = "turret" },
    -- 1.8.5: GPZ rocket pad, pulled along 2 rails: its HorizontalDistance / VerticalDistance (its tick places the
    -- platform from them - setting the platform itself snaps back; checked live 2026-12-03)
    { cls = "BP_DraggableRocketPad_C", k = "slide" },
    -- 1.8.6: HSH rail platform (pulled along its spline, slides back when let go): its timeline position, set with
    -- UTimelineComponent::SetPlaybackPosition(pos, fire events, fire update) - moves it, checked live 2026-12-03
    { cls = "BP_PuzzlePlatform_C", k = "slide" },
    -- 1.8.7: Intro hanging platform pulled with the hand that runs back when let go (BP_ReturnToDraggable_C: the
    -- same HorizontalDistance / VerticalDistance as the rocket pad, checked live 2026-12-03; user report: not synced)
    { cls = "BP_ReturnToDraggable_C", k = "slide" },
    -- 1.8.8 (sync census): Final Encounter platform pulled along its spline with two handles (BP_PullSpline_C): the
    -- same HorizontalDistance and the same run-back when let go (held at 600 here -> its platform moved, live 2026-12-03)
    { cls = "BP_PullSpline_C", k = "slide" },
    -- 1.8.6: everything players drag with the hand (BP_Pull_C: blocks to climb on, tables, cabinets, barrels -
    -- HandInteractable, FindAllOf includes the subclasses): like batteries (dragged live BT, rest Y)
    { cls = "BP_Pull_C", k = "batt" },
    { cls = "BP_GreenReceiverBasic_C", k = "green" },
    -- 1.8.8 (B1/B7): the School's door "hand scanners" are green receivers (BP_GreenReceiver_C, a
    -- SimulatedHandInteractable: AttemptActivate did nothing - "does not activate" in the playtest log): green power W
    { cls = "BP_GreenReceiver_C", k = "green" },
    { cls = "BP_VHS_Player_C", k = "vhs" },                      -- 1.9.8 (H2): tapes, see DoorCls.vhs_tick
    -- 1.8.5: power poles (rotate to aim the laser): their angle (O)
    { cls = "EnhancedElectricalPole", k = "pole" },
}
for _, r in ipairs(MOVERS) do KINDS[#KINDS + 1] = { cls = r.cls, k = "mov", maps = set_of(r.maps), rec = r } end
for _, r in ipairs(RIDES) do KINDS[#KINDS + 1] = { cls = r.cls, k = "ride", maps = set_of(r.maps), rec = r } end
-- what each ledger kind reads / wants
local FIELDS = {
    U = { k = "sim", f = "u" },
    K = { k = "sim", f = "lk", want = false },
    L = { k = "lever", f = "up", want = true },
    P = { k = "scan", f = "pw", want = true },
    Q = { k = "scan", f = "sc", want = true },
    R = { k = "recv", f = "hp", want = true },
    M = { k = "mov", f = "op", want = true },
    Y = { k = "batt", f = "pos" },          -- "Y x,y,z <id>": where that battery came to rest
    W = { k = "green", f = "act" },         -- "W n,secs <id>": the n-th time it got green power, for secs
    O = { k = "pole", f = "yaw" },          -- "O <yaw> <id>": the pole's angle (whole degrees)
    H = { k = "slide", f = "pos" },         -- "H h,v <id>": where a rail-pulled part came to rest (rail distances)
    Z = { k = "pole", f = "pw" },           -- "Z 1|0 <id>": the pole carries power (its glow; OnPoweredBegin/End)
}
local KEYS_OF = { sim = { "U", "K" }, lever = { "L" }, scan = { "P", "Q" }, recv = { "R" }, mov = { "M" }, ride = {},
    batt = { "Y" }, green = { "W" }, pole = { "O", "Z" }, turret = {}, slide = { "H" } }
local function scan_handler() local d = LSD[Game.map]; return d and d.scan end
-- (also what is SENT: a kind the friends don't apply by default isn't sent either - REVIEW2 M1 / LOW)
local function field_on(kind)
    if not opt("sync_activations") then return false end
    -- AReceiverBase::PowerOn(nil, true): no benefit seen in the round-2 test, a power-up run twice could break a
    -- puzzle: off by default (config sync_power=true to try it)
    -- 1.8.8: on in the Final (boss agent: hatch / 4 receivers / terminal are plain BP_ReceiverNew +
    -- BP_SteamBlockerReceiver_C - the shared boss fight needs them shared)
    if kind == "R" then return opt("sync_power", false) or Game.map == M_FIN end
    -- AGenericHandScanner::OnScanComplete does nothing visible (tested in HSH): off by default. In Intro/Bridge
    -- the level script's own scanner handler is used instead (sync_levelscript_exp)
    if kind == "Q" then return opt("sync_scanners", false) or (opt("sync_levelscript_exp", false) and scan_handler() ~= nil) end
    if kind == "M" then return opt("sync_doors_ext") end
    return true
end
-- an M object's recipe may run here (unverified ones only with sync_doors_exp)
local function mover_on(o) return o.rec and (o.rec.verified or opt("sync_doors_exp", false)) end

local Objs = {}         -- id -> { a, k, id, name, path, addr, seen, done, want_u, tries, next_try, last_u, row, loc }
local NameAt = {}       -- kind -> address -> id (false = not level placed)
local ShortAt = {}      -- kind -> address -> the actor's short name when it was named (to see a reused address)
local PathOf = {}       -- id -> object path (for StaticFindObject)
local Counts = {}       -- kind -> number of actors at the last lookup
local ScanAt = 0        -- round robin index into KINDS
local ScanFast = 0      -- steps left at the fast rate
local RecentGone = {}   -- items that vanished recently: { id, row, loc, t }
local RecvItem = {}     -- normalised item name a friend got (live) -> { t, pos } (fallback for the X entry)
local XFor = {}         -- normalised item name -> time a friend told us which world actor it was (cleared after RECV_ITEM_TTL)
local Slice = { list = nil, i = 0, step = 0.05, pass_min = 0.3, t0 = 0 }   -- objects read in slices
-- 1.8.7: a slice every 50 ms (each at most SLICE_BUDGET), a new pass over all objects at most every 0.3 s - was 4
-- slices per second, so in big areas one pass took 2-3 s and a friend saw a change that much later (user report)
-- the current area's level script actor (LSD): path/address cache, flags at the last read, events called
-- busy: true (a sequence runs: busy_why) / false / "unknown" (none of the flags readable) / nil (not read yet)
-- lock: name of a set lock flag / false / nil
local LS = { path = nil, addr = nil, next = 0, fails = 0, seen = nil, done = {}, busy = nil, busy_why = nil, lock = nil,
    scan_pending = nil, logged = {}, missing = {} }

-- "<class> /Game/.../MP_X_Functionality.MP_X_Functionality:PersistentLevel.BP_Door_C_3" -> "MP_X_Functionality:BP_Door_C_3"
local function obj_id(a)
    local full = try(function() return a:GetFullName() end)
    if not full then return false, nil end
    local short = full:match("[%.:]([%w_]+)$")
    local lvl, name = full:match("([%w_]+)%.[%w_]+:PersistentLevel%.([%w_]+)$")
    local cls = full:match("^(%S+) ")
    -- spawned at runtime: differs per game (1.9.7, core: any 10-digit _2xxxxxxxxx ending - the suffix counts down
    -- from 2147483647, after ~1.5 h it no longer starts with 21474; UE5 UAID names excluded)
    if not lvl or (name:match("_2%d%d%d%d%d%d%d%d%d$") and not name:find("UAID_", 1, true)) then return false, short, cls end
    local id = lvl .. ":" .. name
    PathOf[id] = full:match("^%S+ (.+)$")
    return id, short, cls
end
-- the actor again, found by its path (never through the kept wrapper: its area may have streamed out and freed
-- it); nil = gone or another object at that path now
local function fresh(o)
    if not o.path then return nil end
    local a = try(StaticFindObject, o.path)
    if not valid(a) then return nil end
    if try(function() return a:GetAddress() end) ~= o.addr then return nil end
    o.a = a
    return a
end
local function still(o) return fresh(o) ~= nil end
DoorCls.fresh = fresh
-- 1.8.8 (B1): the hand scanner's own animation on the friend. The scanner blueprint's events OnScanStarted /
-- OnScanStopped / OnScanComplete / OnScanFailed (AGenericHandScanner, PDB: BlueprintImplementableEvent thunks, no
-- params) are hooked (queued, 1 per second like the level-script hooks); each one is sent live on "c3s" and the
-- friend calls the same event on its copy (guarded: our own call must not echo back).
DoorCls.SC = { hooked = {}, applying = false, inbox = {} }
DoorCls.SC_EV = { "OnScanStarted", "OnScanStopped", "OnScanComplete", "OnScanFailed" }
function DoorCls.scan_hook(a)
    local SC = DoorCls.SC
    local cls = a:GetClass()
    local full = valid(cls) and cls:GetFullName()
    local cpath = full and full:match("^%S+ (.+)$")
    local caddr = cpath and cls:GetAddress()
    if not cpath or SC.hooked[cpath] == caddr then return end
    SC.hooked[cpath] = caddr
    local B = LS.B
    B.queue = B.queue or {}
    for _, ev in ipairs(DoorCls.SC_EV) do
        if valid(try(StaticFindObject, cpath .. ":" .. ev)) then           -- (only where the class declares it)
            local e = (P.nm or tostring)(ev)
            B.queue[#B.queue + 1] = { path = (P.nm or tostring)(cpath .. ":" .. ev), fn = e, map = Game.map, cpath = cpath,
                cb = function(ctx) if not DoorCls.SC.applying then pcall(DoorCls.scan_ev, ctx, e) end end }
        end
    end
end
function DoorCls.scan_ev(ctx, ev)
    local addr = ctx:get():GetAddress()
    for id, o in pairs(Objs) do
        if o.k == "scan" and o.addr == addr then
            Coop.send_event("c3s", ("%s %s %s"):format(Game.map, ev, id))
            log("ch3: scanner %s %s here", o.name or id, ev)
            return
        end
    end
end
Coop.on("c3s", function(from, payload)
    local map, ev, id = tostring(payload or ""):match("^(%S+) (%a+) (%S+)$")
    if id and #id <= 200 and #DoorCls.SC.inbox < 50 then DoorCls.SC.inbox[#DoorCls.SC.inbox + 1] = { map = map, ev = ev, id = id } end
end)
function DoorCls.scan_in_tick()
    local SC = DoorCls.SC
    if not SC.inbox[1] then return end
    local list = SC.inbox
    SC.inbox = {}
    local okev = {}
    for _, e in ipairs(DoorCls.SC_EV) do okev[e] = true end
    for _, r in ipairs(list) do
        local o = r.map == Game.map and okev[r.ev] and Objs[r.id]
        local a = o and o.k == "scan" and fresh(o)
        if a then
            SC.applying, LS.B.applying = true, true                       -- (our own hooks must not send it back)
            local ok = pcall(function() a[(P.nm or tostring)(r.ev)](a) end)
            SC.applying, LS.B.applying = false, false
            if r.ev == "OnScanComplete" then SC.played_until = now() + 4 end
            log("ch3: friend's scanner %s %s -> %s", o.name or r.id, r.ev, ok and "played" or "failed")
        end
    end
end
-- 1.9.8 (clip 04): Ollie's first call (Intro wall phone, BP_Phone_C) played only for the one who took the handset, and
-- only his battery fell. Its hand magnet handler (1 param: 1 = attached, a DoOnce) is hooked and run for the friends in
-- the Intro too, LIVE only (later arrivals can still take their own phone).
DoorCls.PH = { map = "MP_IntroTunnels_Main", cls = "BP_Phone_C", next = 0,
    fn = "BndEvt__BP_Phone_BPC_HandMagnet_K2Node_ComponentBoundEvent_0_AttachmentStateChangeSignature__DelegateSignature" }
function DoorCls.phone_tick()
    pcall(DoorCls.call_tick)                                               -- (2.0.0: Ollie's calls in the Dome)
    local H, t = DoorCls.PH, now()
    if Game.map ~= H.map or Game.loading or t < H.next then return end
    H.next = t + (H.ring and 0.2 or 2)
    if H.seen and not H.ring then return end
    local a = FindFirstOf(H.cls)
    if not valid(a) then return end
    local cls = a:GetClass()
    local caddr = cls:GetAddress()
    H.seen = true
    if H.hooked ~= caddr then
        H.hooked = caddr
        local cpath = cls:GetFullName():match("^%S+ (.+)$")
        LS.B.queue = LS.B.queue or {}
        table.insert(LS.B.queue, { path = (P.nm or tostring)(cpath .. ":" .. H.fn), fn = "phone", map = Game.map, cpath = cpath,
            cb = function(_, st) pcall(function()
                if tonumber(st:get()) ~= 1 or H.taken or Game.map ~= H.map then return end
                H.taken = true
                Coop.send_event("c3ph", Game.map)
                log("ch3: Ollie's phone taken here")
            end) end })
    end
    if H.ring then
        H.ring = nil
        if H.taken then return end
        H.taken = true
        local function go()
            local b = FindFirstOf(H.cls)
            if not valid(b) then return end
            local box = b.PhoneCallTrigger
            if valid(box) then
                -- 2.0.0 (S2): who was not at the phone yet has no picture of the caller (made by this box): it touches us first
                if not valid(b[(P.nm or tostring)("Ollie Phone Widget")]) then pcall(DoorCls.box_touch, box) end
                box:SetCollisionEnabled(0)                                  -- (it must not start ringing afterwards)
            end
            b[(P.nm or tostring)(H.fn)](b, 1)
            log("ch3: friend took Ollie's phone - the call plays here too")
        end
        if P.late then P.late(go, "ch3 phone") else go() end
    end
end
table.insert(P.Handlers.unload, function() DoorCls.PH.seen, DoorCls.PH.taken, DoorCls.PH.ring = nil, nil, nil end)
Coop.on("c3ph", function(_, payload) if payload == Game.map then DoorCls.PH.ring, DoorCls.PH.next = true, 0 end end)
-- 1.9.8 (clip 01): the opening cutscene ends at a different time for everyone. Whoever is through first stays put
-- (walking only, looking / hands work) until the friends in the same scene are through too - 20 s at most, nobody
-- else is waited for (loading, menu, later arrivals). State token " CS=1" = my opening scene still plays.
DoorCls.CS = { map = "MP_IntroTunnels_Main", next = 0, MAX = 20 }
function DoorCls.cs_tick()
    local C, t = DoorCls.CS, now()
    if C.done or Game.map ~= C.map or Game.loading or t < C.next or not valid(Game.pawn) then return end
    C.next = t + 0.5
    C.t0 = C.t0 or t
    local playing = false
    for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do
        local sp = valid(a) and a.SequencePlayer
        if valid(sp) and sp:IsPlaying() then playing = true end
    end
    if playing and not C.over then C.on = true; return end
    if not C.on then C.done = t - C.t0 > 30; return end                   -- (no scene: loaded from a save / F6)
    C.on = nil
    C.over = C.over or t
    local who
    for id, pl in pairs(P.Net.players or {}) do
        local st = pl.state
        if type(st) == "string" and st:find(" CS=1", 1, true) and st:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then who = id end
    end
    local pc = try(function() return Game.pawn:GetController() end)
    local hold = who ~= nil and t - C.over < C.MAX and not Game.dead and valid(pc)
    if hold and not C.held then
        C.held = true
        pc:SetIgnoreMoveInput(true)                                        -- (counted: exactly one false below)
        log("ch3: opening scene over here - waiting for %s", friend_name(who))
        if P.popup then pcall(P.popup, "Waiting for " .. friend_name(who) .. "'s cutscene (" .. C.MAX .. " s at most)") end
    end
    if not hold then
        if C.held and valid(pc) then pc:SetIgnoreMoveInput(false); log("ch3: opening scene: go") end
        C.held, C.done = nil, true
    else C.on = true end
end
table.insert(P.Handlers.state, function() return DoorCls.CS.on and not DoorCls.CS.over and Game.map == DoorCls.CS.map and " CS=1" or "" end)
table.insert(P.Handlers.unload, function() local C = DoorCls.CS; C.on, C.over, C.held, C.done, C.t0 = nil, nil, nil, nil, nil end)
DoorCls.SP = { by_addr = {}, used = {} }
function DoorCls.spawn_id(a, cls)
    local SP = DoorCls.SP
    local addr = try(function() return a:GetAddress() end)
    if not addr then return nil end
    local full = try(function() return a:GetFullName() end) or ""
    local path = full:match("^%S+ (.+)$")
    local known = SP.by_addr[addr]
    if known and known.path == path then return known.id end
    local lvl = full:match("([%w_]+)%.[%w_]+:PersistentLevel%.")
    local l = try(function() return a:K2_GetActorLocation() end)
    if not (lvl and path and l) then return nil end
    local c = tostring(cls):match("([%w_]+)$") or "batt"
    local base
    -- held by a level-placed actor (the HSH teddy statue holds its battery and TURNS toward the player: its spot
    -- differs per game - live 2026-12-07: 22,-43 vs 23,-42) -> named after that actor
    local par = try(function() return a:GetAttachParentActor() end)        -- AActor::GetAttachParentActor() (no params)
    local pid = valid(par) and obj_id(par)
    if pid then base = pid .. "~att~" .. c
    else
        -- free: only once it rests (a falling battery would get the spot of the moment)
        local v = try(function() return a:GetVelocity() end)               -- AActor::GetVelocity() (no params)
        if not v or math.abs(v.X) + math.abs(v.Y) + math.abs(v.Z) > 5 then return nil end
        base = ("%s:spawn~%s@%d,%d,%d"):format(lvl, c, math.floor(l.X / 100 + 0.5), math.floor(l.Y / 100 + 0.5), math.floor(l.Z / 100 + 0.5))
    end
    local id, k = base, 1
    while SP.used[id] and SP.used[id] ~= addr do k = k + 1; id = base .. "#" .. k end
    SP.used[id], SP.by_addr[addr] = addr, { id = id, path = path }
    PathOf[id] = path
    return id
end
local function loc_of(a)
    local l = try(function() return a:K2_GetActorLocation() end)
    if not l then return nil end
    return { X = l.X, Y = l.Y, Z = l.Z }
end

-- 1.9.8 (GPZ softlock, live 2026-12-20): "open = odd CurUses" is wrong - after a load / ResetSimulator a door with 1
-- use is shut, and doors with bReverseAfterUse = false open on every use. The moving part (Simulator, USimulated-
-- TransformComponent) tells it: off its rest position = open. Right after a use (it still moves) bReversed tells
-- where it goes. raw = the real CurUses; u = 1 open / 0 shut. Turned or lifted counts (many doors rest at X -56).
-- One that is turned / lifted with 0 uses = another rest position: uses as before (by_uses).
function DoorCls.door_off(sim)
    local l, r = sim.RelativeLocation, sim.RelativeRotation
    return math.max(math.abs(l.Z), math.abs(DoorCls.adiff(r.Pitch, 0)), math.abs(DoorCls.adiff(r.Yaw, 0)),
        math.abs(DoorCls.adiff(r.Roll, 0))) > 5
end
-- (merge, live survey of 164 doors: a turning door (SimulationType 3) whose turn is 0 - the School's front door, only the
-- way into the next area - or that turns about another pivot (type 0) never moves its Simulator: uses as before)
function DoorCls.door_fixed(sim)
    if tonumber(sim.SimulationType) ~= 3 then return false end
    local r = sim.RotationSimParams
    local d = r.DesiredRotation
    return tonumber(r.RotationPivotType) == 0 or math.abs(d.Pitch) + math.abs(d.Yaw) + math.abs(d.Roll) < 1
end
function DoorCls.door_read(o, a, raw, lk)
    local t = now()
    if raw ~= o.raw then
        if o.raw then o.raw_t = t end
        o.raw = raw
    end
    local sim = a.Simulator
    if o.by_uses == nil then
        o.two_way, o.by_uses = a.bReverseAfterUse == true, not valid(sim)
        if not o.by_uses and (raw == 0 and DoorCls.door_off(sim) or DoorCls.door_fixed(sim)) then o.by_uses = true end
    end
    if o.by_uses then return { u = raw, lk = lk, raw = raw } end
    if o.raw_t and t - o.raw_t < 5 then
        return { u = (not o.two_way or a.bReversed == true) and 1 or 0, lk = lk, raw = raw }
    end
    return { u = DoorCls.door_off(sim) and 1 or 0, lk = lk, raw = raw }
end
-- our door shut again by a friend's level script event that ran here too (a cable that opens it = a second toggle):
-- no news for the team, opened again instead
function DoorCls.door_heal(o, cur, L)
    if L % 2 == 1 and cur.u % 2 == 0 and now() < (DoorCls.LSB.heal_until or 0) then
        o.want_par, o.tries, o.next_try, o.last_u = 1, 0, now() + 1.5, cur.u
        log("ch3: door %s shut by a shared event - opened again", o.id)
        return true
    end
end
-- a friend's "closed" while we stand at that door: later (they walked through and shut it in front of us)
function DoorCls.door_wait(o, t)
    if o.want_par ~= 0 then return false end
    o.close_t = o.close_t or t
    local d = valid(Game.pawn) and dist(loc_of(Game.pawn), loc_of(o.a)) or math.huge
    if (d < 700 and t - o.close_t < 12) or (d < 180 and t - o.close_t < 40) then return true end
    return false
end
local function read_state(o)
    local a = o.a
    if o.k == "sim" then
        local u, lk = a.CurUses, a.bLocked
        if o.toggle then return DoorCls.door_read(o, a, tonumber(u) or 0, lk == true) end
        return { u = tonumber(u) or 0, lk = lk == true }
    elseif o.k == "lever" then return { up = a["Up?"] == true }
    elseif o.k == "scan" then
        local pw, sc = a.bIsPowered, a.bScanCompletedOnce
        return { pw = pw == true, sc = sc == true }
    elseif o.k == "recv" then return { hp = a.HasPower == true }
    elseif o.k == "batt" then
        local l = a:K2_GetActorLocation()               -- AActor::K2_GetActorLocation() (no params)
        if not l then return nil end
        local r = ROTIN(a:K2_GetActorRotation())               -- AActor::K2_GetActorRotation() (no params)
        return { pos = { X = l.X, Y = l.Y, Z = l.Z }, rot = r and { r.Pitch, r.Yaw, r.Roll },
                 held = a:IsAttachedToHand() == true or now() < (o.carry_until or 0) }
    elseif o.k == "pole" then return DoorCls.pole_read(a)
    elseif o.k == "slide" then
        if o.cls == "BP_PuzzlePlatform_C" then
            local t = a.Timeline
            if not valid(t) then return nil end
            local pos = t:GetPlaybackPosition()
            return type(pos) == "number" and { pos = { X = pos * 1000, Y = 0, Z = 0 } } or nil
        end
        local h, v = a.HorizontalDistance, a.VerticalDistance
        return type(h) == "number" and type(v) == "number" and { pos = { X = h, Y = v, Z = 0 } } or nil
    elseif o.k == "green" then
        local c = a.GreenPowerReceiver                  -- its UGreenPowerReceiverComponent
        if not valid(c) then return nil end
        local tm = tonumber(c:GetPoweredTime()) or -1   -- UGreenPowerReceiverComponent::GetPoweredTime() (no params; -1 = off)
        return { act = tm > 0, t = tm }
    elseif o.k == "mov" then
        local op = o.rec.read(o, a)
        if op == nil then return nil end
        return { op = op == true }
    elseif o.k == "ride" then
        local l
        if o.rec.comp then
            local c = a[(P.nm or tostring)(o.rec.comp)]
            if not valid(c) then return nil end
            l = c:K2_GetComponentLocation()             -- USceneComponent::K2_GetComponentLocation() (no params)
        else l = a:K2_GetActorLocation() end            -- AActor::K2_GetActorLocation() (no params)
        if not l then return nil end
        return { pos = { X = l.X, Y = l.Y, Z = l.Z } }
    end
    return nil
end

-- lockdowns (REVIEW3 M6): the game closes Blockout_LockdownDoor_BP_C doors for a lockdown / chase and opens them
-- again itself. A friend's "M 1" (their door opened - by a button, or by THEIR game after THEIR lockdown) must not
-- open ours while a lockdown runs here. Signals, in this order:
--   * one of our lockdown doors was closed by the game in this world (State 1 -> 0) and not all of those are open
--     again (LOCK_HOLD s at most: a door that stays shut for good doesn't block forever)
--   * the level script's busy flags (a sequence / chase) or lock flags (LSD) are set
-- Unknown (level script not read yet): wait; "unknown" (no busy flag readable): only on first sight after a load,
-- never live. A door skipped because of a lockdown is not tried again in this world: it gets the friend's state
-- when it is first seen after the next load (respawn / area change) - if no lockdown flag is set then.
local LOCK_HOLD = 120
local Lock = { closed = {}, at = 0 }
local function lock_state(first)
    if next(Lock.closed) and now() - Lock.at < LOCK_HOLD then return true, "a lockdown door was closed by the game here" end
    if LS.busy == true then return true, "scripted sequence (" .. tostring(LS.busy_why) .. ")" end
    if LS.lock then return true, "level script flag " .. tostring(LS.lock) end
    if LS.busy == nil then return nil end
    if LS.busy == "unknown" and not first then return true, "sequence guard unknown - only applied right after a load" end
    return false
end

-- bring one object to the ledger's state for one kind (only after it was read once: o.seen)
-- first = the object was just seen for the first time in this world (streamed in / loaded)
local function apply_obj(o, kind, first)
    local v = Ledger[kind .. " " .. o.id]
    local F = FIELDS[kind]
    if v == nil or not F or F.k ~= o.k or not o.seen or not field_on(kind) then return end
    if kind == "U" then
        local n = tonumber(v)
        if n and o.toggle then
            -- a door: open = odd uses. The counts differ between games (the checkpoint restore after a respawn
            -- toggles doors too: 1 -> 2), so only the open/closed state is compared - one AttemptActivate
            if n % 2 == 0 and not o.by_uses and not o.two_way then return end   -- (1.9.8: such a door can't be shut by a use)
            if n % 2 ~= (o.seen.u or 0) % 2 and o.want_par ~= n % 2 then
                -- (1.9.8: a shared event is opening it here already -> first see if it does)
                o.want_par, o.tries, o.last_u, o.close_t = n % 2, 0, o.seen.u, nil
                o.next_try = n % 2 == 1 and not first and now() < (DoorCls.LSB.chain_until or 0) and now() + 6 or 0
            elseif n % 2 == (o.seen.u or 0) % 2 then o.want_par = nil end
            return
        end
        if n and n > (o.seen.u or 0) and n > (o.want_u or -1) then
            o.want_u, o.tries, o.next_try, o.last_u = n, 0, 0, o.seen.u
        end
        return
    end
    if kind == "L" then
        -- 1.8.4: levers both ways ("L 1" up, "L 0" down - the Dome's cable car levers start up and are pulled
        -- DOWN). BP_Lever_C::FlipUp() flips it (tested 2026-12-02: Up? true -> false), so: one flip when ours
        -- differs, once per value (no flapping)
        local want = v == "1"
        if o.seen.up == want or o.l_done == v then return end
        local a = fresh(o)
        if not a then return end
        if (a["Up?"] == true) == want then o.seen.up = want; return end   -- (read fresh: seen can be 1 s old)
        o.l_done = v
        o.l_quiet, o.l_want = now() + 4, v    -- (our own read of this flip is no news: no echo; a pull back in that time is)
        a:FlipUp()
        stats.applied = stats.applied + 1
        log("ch3: friend's lever %s -> %s (%s)", o.id, want and "up" or "down", first and "first sight" or "live")
        return
    end
    if kind == "Z" then
        local want = v == "1"
        if o.seen.pw == want or o.z_done == v then return end
        local a = fresh(o)
        if not a then return end
        o.z_done, o.z_quiet = v, now() + 4
        if want then a:OnPoweredBegin() else a:OnPoweredEnd() end          -- (no params, PDB)
        log("ch3: friend's pole %s power %s", o.id, want and "on" or "off")
        return
    end
    if kind == "H" then
        local x, y = tostring(v):match("^(%-?%d+),(%-?%d+)")   -- (1.8.7: may have ",<counter>" behind)
        if not x then return end
        local to = { X = tonumber(x), Y = tonumber(y), Z = 0 }
        if DoorCls.RETURNS[o.cls] then DoorCls.hold_set(o, to) end
        local a = fresh(o)
        if not a then return end
        o.h_quiet, o.home, o.h_last = now() + 3, to, to
        stats.applied = stats.applied + 1
        if now() >= (o.h_log or 0) then o.h_log = now() + 5; log("ch3: friend's %s moved here", o.id) end   -- (live: many)
        if first or not o.seen.pos then
            if o.seen.pos and dist(o.seen.pos, to) < 3 then return end
            DoorCls.slide_set(o, a, to, true)
            return
        end
        -- 1.8.8 (A1): live = eased there every frame (slide_in_tick), no snapping at the send rate
        local S = DoorCls.SI[o.id]
        if not S then S = { cur = { X = o.seen.pos.X, Y = o.seen.pos.Y } }; DoorCls.SI[o.id] = S end
        S.tgt, S.until_t = to, now() + 0.6
        return
    end
    if kind == "O" then
        local w = tonumber(v)
        if w and math.abs(DoorCls.adiff(w, o.seen.yaw)) >= 10 then o.o_goal, o.o_tries, o.o_dead = w, 0, 0 end
        return
    end
    if kind == "Y" then
        -- our copy of that battery to where the friend's came to rest (not while we carry it, not if it is there)
        -- "x,y,z" (1.8.4) or "x,y,z,pitch,yaw,roll" (1.8.5: the exact transform, sent the moment it was let go)
        local x, y, z, rp, ry, rr, seat = tostring(v):match("^(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),?(%-?[%d.]*),?(%-?[%d.]*),?(%-?[%d.]*),?(%d?)$")
        if DoorCls.nb(o.id) or DoorCls.in_seat(o.id, x and { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }) then return end   -- (1.9.1: the Final's batteries are coop_boss3's NB)
        if not x or o.seen.held or now() - (o.y_sent_at or -100) < 3 then return end   -- (both at once: ours stays)
        local to = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
        local rot = tonumber(ry) and ROT(tonumber(rp) or 0, tonumber(ry), tonumber(rr) or 0)
        if o.seen.pos and dist(o.seen.pos, to) < 3 and not rot then return end
        local a = fresh(o)
        if not a then return end
        -- 1.9.0: in a socket (theirs says so, or one of our receivers is right there) = physics off, so it stays
        -- seated exactly like theirs instead of tipping over in our slot; anywhere else physics on again
        o.seated = rot and (seat == "1" or DoorCls.seated(a, to, 100)) or nil
        if o.seated then DoorCls.phys(o, a, false)
        elseif o.phys_off then DoorCls.phys(o, a, true) end
        DoorCls.BTP[o.id] = nil
        if rot then a:K2_SetActorLocationAndRotation(to, rot, false, POUT(), true)
        else a:K2_SetActorLocation(to, false, POUT(), true) end   -- AActor::K2_SetActorLocation(loc, sweep, hit, teleport)
        o.seen.pos, o.home, o.y_applied = to, to, now()
        stats.applied = stats.applied + 1
        log("ch3: friend's battery %s moved here (%s)", o.id, first and "first sight" or "live")
        return
    end
    if kind == "W" then
        -- green power: the friend powered it once more than we did -> power ours (BeginPower(secs), PDB 1 param)
        local n, secs = tostring(v):match("^(%d+),(%d+)$")
        n, secs = tonumber(n), tonumber(secs)
        if not n or n <= (o.wn or 0) then return end
        o.wn = n
        if Game.map == M_FIN and P.Boss3 and P.Boss3.CN and P.Boss3.CN.green_on and P.Boss3.CN.green_on() then return end   -- (1.9.1)
        if o.seen.act or first or W_NOT_LIVE then return end   -- (timed: an old one is never replayed - load / catch-up)
        local a = fresh(o)
        local c = a and a.GreenPowerReceiver
        if not valid(c) then return end
        if (tonumber(c:GetPoweredTime()) or -1) > 0 then o.seen.act = true; return end   -- 1.8.8: on already (no 2nd BeginPower)
        o.w_quiet = now() + 5                 -- (our own read of this power-up is no news: no echo)
        c:BeginPower(math.max(3, math.min(secs or 10, 120)))
        stats.applied = stats.applied + 1
        log("ch3: friend's green power applied to %s (%s s)", o.id, tostring(secs))
        return
    end
    if kind == "K" and first and v == "1" then o.k_check = now() + 5 end   -- (a level script may lock it after the load)
    if v ~= "1" then return end               -- (M "0" = closed again: recorded, never applied - open-only)
    if kind == "M" and (not mover_on(o) or not o.rec.open) then return end
    if o.seen[F.f] == F.want or o.done[kind] then return end
    if kind == "M" and o.rec.lockdown then
        local st, why = lock_state(first)
        if st == nil then o.lock_wait = first and "first" or "live"; return end   -- (read_one tries again later)
        o.lock_wait = nil
        if st then
            o.done[kind] = true
            log("ch3: friend's open of %s not applied: %s (it gets it after the next load)", o.id, why)
            return
        end
    end
    o.done[kind] = true                       -- one call per object (per time it streams in)
    if kind == "Q" and scan_handler() and opt("sync_levelscript_exp", false) then
        -- the level script's handler (Intro OnButtonPressed_Event, Bridge "Hand Scanner Pressed"), called by
        -- the level script pass (it finds the level script actor)
        LS.scan_pending = o.id
        o.seen[F.f] = F.want
        return
    end
    local a = fresh(o)
    if not a then return end
    if P.crumb then P.crumb("ch3: apply " .. kind .. " " .. o.id) end
    if kind == "K" then
        a:Unlock(false)                                     -- AHandInteractable::Unlock(bool bPlayAudio)
        -- 1.8.4: a level script can lock it again right after (School Door_F_Red on area load): check later
        o.k_check, o.k_tries = now() + 5, (o.k_tries or 0) + 1
    elseif kind == "L" then a:FlipUp()                      -- BP_Lever_C::FlipUp() (no params)
    elseif kind == "P" then a:SetIsPowered(true)            -- AGenericHandScanner::SetIsPowered(bool bInIsPowered)
    elseif kind == "Q" then
        if not o.seen.pw then a:SetIsPowered(true) end
        a:OnScanComplete()                                  -- AGenericHandScanner::OnScanComplete() (no params)
    elseif kind == "M" then
        o.retry_at = now() + 3                              -- (the fallback, if any, 3 s later when still closed)
        o.rec.open(a)                                       -- see MOVERS (Lockdown: OpenDoor() verified)
    elseif kind == "R" then
        -- read again right before: PowerOn on a powered receiver could run its power-up twice (the seen state
        -- can be up to a second old when this comes from the network)
        if a.HasPower == true then o.seen.hp = true; return end
        -- 1.9.0 (boss agent): Final receivers C_0..C_4 / C_6 are mirrored by coop_boss3 with real batteries;
        -- PowerOn(nil) here powered R6 without a battery and the north green node stayed dark (user log 20:51:42)
        if Game.map == M_FIN and (o.id or ""):match("BP_ReceiverNew_C_[0-46]$") then return end
        a:PowerOn(nil, true)                                -- AReceiverBase::PowerOn(AActor* PickUp, bool PlayAudio)
    end
    -- (the ledger also blocks sending it back. Not for M: a door that didn't open must read closed -> no "M 0"
    -- echo, and its fallback runs)
    if kind ~= "M" then o.seen[F.f] = F.want end
    stats.applied = stats.applied + 1
    log("ch3: friend's %s applied to %s (%s)", kind, o.id, first and "first sight" or "live")
end

local Acts = 0   -- AttemptActivate calls in this pass
local DOOR_RETRY, DOOR_TRIES = 3.0, 2   -- doors: an open/close animation must not be toggled twice (no flapping)
local function activate(o, t, retry)
    Acts = Acts + 1
    o.tries, o.next_try = o.tries + 1, t + retry
    if P.crumb then P.crumb("ch3: activate " .. o.id) end
    if o.tries == 1 then log("ch3: friend's U -> AttemptActivate %s", o.id) end   -- 1.8.4: applies are visible in the log
    -- 1.9.8 (H4, clip 13): AttemptActivate on a locked door only rattles. The friend's copy is open -> unlock ours first
    if o.want_par == 1 and o.a.bLocked == true then
        log("ch3: friend's door %s is locked here - unlocked", o.id)
        o.a:Unlock(false)                     -- AHandInteractable::Unlock(bool bPlaySound)
    end
    o.a:AttemptActivate(true)                 -- ASimulatedHandInteractable::AttemptActivate(bool bForce)
    stats.applied = stats.applied + 1
end
-- doors: open/closed like the friend's (parity of the uses), one try per DOOR_RETRY s, DOOR_TRIES at most
local function retry_door(o, cur, t)
    if cur.u % 2 == o.want_par then o.want_par = nil; return end
    if cur.u ~= (o.last_u or cur.u) then o.tries = 0 end
    o.last_u = cur.u
    if o.tries >= DOOR_TRIES then log("ch3: door %s does not follow (uses %d) - given up", o.id, cur.u); o.want_par = nil; return end
    if t < (o.next_try or 0) or Acts >= MAX_ACT or DoorCls.door_wait(o, t) then return end
    activate(o, t, DOOR_RETRY)
end
-- doors etc.: one AttemptActivate per RETRY seconds until the object has as many uses as the friend's
local function retry_uses(o, cur, t)
    if o.want_par then return retry_door(o, cur, t) end
    if not o.want_u then return end
    if cur.u >= o.want_u then o.want_u = nil; return end
    if cur.u > (o.last_u or 0) then o.tries = 0 end
    o.last_u = cur.u
    if o.tries >= MAX_TRIES then log("ch3: %s does not activate (uses %d, friend %d) - given up", o.id, cur.u, o.want_u); o.want_u = nil; return end
    if t < (o.next_try or 0) or Acts >= MAX_ACT then return end
    activate(o, t, RETRY)
end

local function detect(o, cur)
    local s = o.seen
    if o.k == "sim" then
        if o.toggle and (cur.u ~= s.u or cur.lk ~= s.lk) then DoorCls.ST.next = 0; pcall(DoorCls.seat_tick) end   -- (1.9.8: the socket's news first)
        if o.toggle then
            -- a door changed here: its state differs from the team's -> the next value (odd = open)
            local L = tonumber(Ledger["U " .. o.id]) or 0
            -- (1.9.8: only a real use (raw) is news, not a ResetSimulator / a position read after a load)
            if cur.raw == s.raw and cur.u ~= s.u then
                if cur.u % 2 ~= L % 2 then DoorCls.door_heal(o, cur, L) end
            elseif cur.u ~= s.u and cur.u % 2 ~= L % 2 and not DoorCls.door_heal(o, cur, L) then send("U " .. o.id, L + 1); stats.urgent = true end   -- (1.8.5: out now)
        elseif cur.u > s.u and cur.u > (tonumber(Ledger["U " .. o.id]) or -1) and cur.u > (o.want_u or -1) then send("U " .. o.id, cur.u) end
        if s.lk and not cur.lk and Ledger["K " .. o.id] ~= "1" then send("K " .. o.id, "1") end
        return
    end
    if o.k == "mov" then
        if not field_on("M") or not mover_on(o) then return end
        local key = "M " .. o.id
        if cur.op and not s.op then
            if Lock.closed[o.id] then
                Lock.closed[o.id] = nil
                if not next(Lock.closed) then log("ch3: lockdown over - the game opened its doors again") end
            end
            if Ledger[key] ~= "1" then
                send(key, "1")
                log("ch3: %s opened here", o.id)
            end
        elseif s.op and not cur.op and o.rec.closes then
            if o.rec.lockdown then
                if not next(Lock.closed) then log("ch3: %s closed by the game - lockdown: friends' door opens wait", o.id) end
                Lock.closed[o.id], Lock.at = true, now()
            end
            -- closed again by the game (a lockdown): recorded, so a respawn doesn't reopen it on anyone
            if Ledger[key] == "1" then send(key, "0") end
        end
        return
    end
    if o.k == "batt" then
        o.home = o.home or s.pos
        if not field_on("Y") then return end
        if DoorCls.nb(o.id) then o.home, o.seated, o.phys_off = cur.pos, nil, nil; return end   -- (1.9.1: see DoorCls.nb)
        if now() < (o.bt_until or 0) then o.home = cur.pos; return end   -- (a friend carries it: theirs, not news)
        -- 1.8.5: let go of (put into a socket / dropped): the exact transform goes out NOW
        if s.held and not cur.held then
            local r = cur.rot or { 0, 0, 0 }
            -- 1.9.0: ",1" = it sits in a socket here (attached to something / next to a receiver): the friends keep
            -- their copy exactly there with its physics off (it settled crooked in their slot, user 2026-12-11)
            local a = fresh(o)
            local seat = a and DoorCls.seated(a, cur.pos)
            if a and o.phys_off and not seat then DoorCls.phys(o, a, true) end
            o.seated = nil
            send("Y " .. o.id, ("%.0f,%.0f,%.0f,%.0f,%.0f,%.0f%s"):format(cur.pos.X, cur.pos.Y, cur.pos.Z, r[1], r[2], r[3], seat and ",1" or ""))
            o.y_sent_at, o.home, stats.urgent = now(), cur.pos, true
            log("ch3: battery %s let go here", o.id)
            return
        end
        -- came to rest somewhere new (not in a hand, not moving any more): tell the friends
        -- 1.8.8: only objects WE moved (held / dragged / moving next to us in the last 10 s), not right after a
        -- friend's position was put in, at most one per 1.5 s - the playtest log had a School chair "put down" every
        -- 0.3 s for minutes (it kept moving by itself / friend and we set it back and forth)
        local t = now()
        if t - (o.touched or -100) > 10 or t - (o.y_applied or -100) < 3 or t - (o.y_sent_at or -100) < 1.5 then return end
        if not cur.held and s.pos and dist(cur.pos, s.pos) < 5 then
            local x, y, z = tostring(Ledger["Y " .. o.id] or ""):match("^(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+)$")
            local ref = x and { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } or o.home
            -- (dragged blocks: every 40 cm counts - a block pulled a little to climb on must stand there for all)
            if ref and dist(cur.pos, ref) > (o.cls == "BP_Pull_C" and 40 or 150) then
                send("Y " .. o.id, ("%.0f,%.0f,%.0f"):format(cur.pos.X, cur.pos.Y, cur.pos.Z))
                o.y_sent_at = now()
                o.home = cur.pos
                log("ch3: battery %s put down here", o.id)
            end
        end
        return
    end
    if o.k == "slide" then
        o.home = o.home or s.pos
        if field_on("H") and now() >= (o.h_quiet or 0) and s.pos and dist(cur.pos, s.pos) < 3 and dist(cur.pos, o.home) > 30 then
            send("H " .. o.id, ("%.0f,%.0f"):format(cur.pos.X, cur.pos.Y))
            o.home, stats.urgent = cur.pos, true
            log("ch3: %s moved here", o.id)
        end
        return
    end
    if o.k == "pole" then
        if cur.pw ~= s.pw and now() >= (o.z_quiet or 0) and field_on("Z") then
            local v = cur.pw and "1" or "0"
            if Ledger["Z " .. o.id] ~= v then send("Z " .. o.id, v); o.z_done = v; stats.urgent = true; log("ch3: pole %s power %s here", o.id, v) end
        end
        o.yaw0 = o.yaw0 or s.yaw
        if field_on("O") and not cur.mv and not o.o_goal and now() >= (o.o_quiet or 0) then
            local ref = tonumber(Ledger["O " .. o.id]) or o.yaw0
            -- (after a give-up: not while it still stands where it got stuck and the friend's value is unchanged)
            local stuck = o.yaw_ignore and o.yaw_ignore == Ledger["O " .. o.id] and o.yaw_stuck
                and math.abs(DoorCls.adiff(cur.yaw, o.yaw_stuck)) < 10
            if ref and not stuck and math.abs(DoorCls.adiff(cur.yaw, ref)) >= 10 then
                send("O " .. o.id, cur.yaw); stats.urgent = true
                log("ch3: pole %s turned here -> %d", o.id, cur.yaw)
            end
        end
        return
    end
    if o.k == "green" then
        if not field_on("W") then return end
        if Game.map == M_FIN and P.Boss3 and P.Boss3.CN and P.Boss3.CN.green_on and P.Boss3.CN.green_on() then return end   -- (1.9.1: the
        -- Final's corridor receivers go through coop_boss3's "b3 G" only - both at once powered one twice / echoed it)
        if cur.act and not s.act and now() >= (o.w_quiet or 0) then
            local ln = tonumber(tostring(Ledger["W " .. o.id] or ""):match("^(%d+)")) or 0
            o.wn = math.max(o.wn or 0, ln) + 1
            send("W " .. o.id, ("%d,%d"):format(o.wn, math.floor(cur.t + 0.5)))
            log("ch3: green receiver %s powered here (%.0f s)", o.id, cur.t)
        end
        return
    end
    if o.k == "ride" then
        -- (REVIEW3 L1) the first move after it streamed in is no start: a ride placed / snapped into position on
        -- stream-in "moved" between its first two reads
        o.reads = (o.reads or 0) + 1
        if o.reads <= 1 then return end
        local moving = s.pos and cur.pos and dist(s.pos, cur.pos) > 15
        local t = now()
        if moving and not o.moving and opt("sync_rides") and t > (o.quiet_until or 0) then
            o.quiet_until = t + 30                -- one per ride (and never back for one a friend started)
            Outbox[#Outbox + 1] = "V 1 " .. o.id  -- transient: not in the ledger (late joiners don't need it)
            log("ch3: ride %s started here", o.id)
        end
        o.moving = moving
        return
    end
    if o.k == "lever" then
        o.reads = (o.reads or 0) + 1
        if cur.up ~= s.up then
            local v = cur.up and "1" or "0"
            -- (a change in the first reads after it streamed in is the game restoring it, not a player)
            if field_on("L") and (now() >= (o.l_quiet or 0) or v ~= o.l_want) and o.reads > 3 and Ledger["L " .. o.id] ~= v then
                send("L " .. o.id, v); o.l_done = v
            elseif now() >= (o.l_quiet or 0) then o.l_done = nil end
        end
        return
    end
    for _, kind in ipairs(KEYS_OF[o.k] or {}) do
        local F = FIELDS[kind]
        if field_on(kind) and s[F.f] ~= F.want and cur[F.f] == F.want and Ledger[kind .. " " .. o.id] ~= "1" then send(kind .. " " .. o.id, "1") end
    end
end

-- items in the world ------------------------------------------------------------------------------------------
local function destroy_item(o, why)
    if not opt("sync_destroy") or o.k ~= "item" or o.gone then return end
    local a = fresh(o)
    if not a then return end
    o.gone = true
    if P.crumb then P.crumb("ch3: destroy " .. o.id) end
    a:K2_DestroyActor()                       -- AActor::K2_DestroyActor() on an Item actor from FindAllOf("Item")
    log("ch3: removed picked-up item %s (%s)", o.id, why)
    if o.id:find("BP_DoorKey", 1, true) then pcall(DoorCls.key_give, o) end
end
local function item_seen(o)
    o.row = try(function() return o.a.TableRow.RowName:ToString() end) or ""
    o.loc = loc_of(o.a)
    if Ledger["X " .. o.id] then destroy_item(o, "friend picked it up") end
end
-- fallback when no friend said which actor it was: the only loaded item with that row name, near where the
-- friend was when they got it (live news only, at most RECV_ITEM_TTL s old)
local function item_fallback(t)
    for n, x in pairs(XFor) do if t - x > RECV_ITEM_TTL then XFor[n] = nil end end
    for n, rv in pairs(RecvItem) do
        if t - rv.t > RECV_ITEM_TTL or XFor[n] then RecvItem[n] = nil
        elseif t - rv.t > 6 then
            RecvItem[n] = nil                 -- one try
            if opt("sync_destroy") and rv.pos then
                local hit, cnt = nil, 0
                for _, o in pairs(Objs) do
                    if o.k == "item" and not o.gone and o.row and norm(o.row) == n then hit, cnt = o, cnt + 1 end
                end
                if cnt == 1 and dist(hit.loc, rv.pos) < FRIEND_NEAR then destroy_item(hit, "same item as the friend's, where they were") end
            end
        end
    end
end

-- one actor class per step ---------------------------------------------------------------------------------------
-- Names are resolved incrementally (REVIEW2 M7): an address seen before keeps its id; when the count changed
-- (an area streamed in/out) a known address is checked with its short name (GetFName, cheap) - only new or
-- reused addresses get the GetFullName, NAMES_PER_STEP per step at most (a big area streaming in is named over
-- a few steps; that class is looked up again on the next step until it is done).
-- is this lookup needed now? (a class switched off, or one that only exists in other areas, costs no step)
local Excluded = {}   -- class -> logged once (a ReceiverBase that is no battery receiver)
-- single objects that are never synced: the Final arena's elevator button sends whoever presses it down to the
-- ending - pressed for a friend it would leave without them (each player presses their own)
-- 1.8.9: the same for the GPZ elevator up to the Final (call button C_3, cage button C_1): the friend's press started
-- OUR elevator without us (Discord log 2026-12-06: friend's U C_3/C_1 -> bInElevator here) and we were stuck in the GPZ
local NO_SYNC = { ["MP_FinalEncounter_Functionality:BP_InteractableButton_C_0"] = true,
    -- 1.9.8 (H6): Playhouse doors opened / slammed / locked by the runner's own triggers (a friend ahead must not shut them)
    ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_0"] = true, ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_1"] = true,
    ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_2"] = true, ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_3"] = true,
    ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_4"] = true, ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_5"] = true,
    ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_6"] = true, ["MP_Playhouse_Functionality:BP_RotatingKeyDoor_C_7"] = true,
    ["MP_GasProductionZone_Functionality:BP_InteractableButton_C_3"] = true, ["MP_GasProductionZone_Functionality:BP_InteractableButton_C_1"] = true,
    -- 2.0.0 (S1, live 12-22): the house door in front of the dream: everybody opens his own (behind it is only the dream's trigger)
    ["LVL_Load_DomeToHSH_Environment_DreamOne:BP_Door_HSH_02_C_0"] = true }
local function kind_on(kind)
    if kind.maps and not kind.maps[Game.map] then return false end
    if kind.k == "item" then return opt("sync_inventory") or opt("sync_destroy") end
    if kind.k == "cp" then return opt("share_checkpoints") end
    if not opt("sync_activations") then return false end
    if kind.k == "recv" then return field_on("R") or DoorCls.seat_on() end   -- (1.9.8: the sockets, DoorCls.seat_tick)
    if kind.k == "mov" then return field_on("M") and (kind.rec.verified or opt("sync_doors_exp", false)) end
    if kind.k == "ride" then return opt("sync_rides") or opt("sync_rides_exp", false) end
    return true
end
local function scan_step()
    if not KINDS.partial then
        local n = 0
        -- 1.9.8 (H4, clip 14): every 3rd lookup = the doors / buttons (KINDS[1]): one class per second over 25 classes
        -- left a door that streamed in unknown for up to 25 s - opened in that time it was never sent / not applied
        KINDS.turn = ((KINDS.turn or 0) + 1) % 3
        if KINDS.turn == 1 and kind_on(KINDS[1]) then KINDS.back, ScanAt = ScanAt, 1
        else
            ScanAt, KINDS.back = KINDS.back or ScanAt, nil
            repeat
                ScanAt, n = ScanAt % #KINDS + 1, n + 1
            until (ScanAt > 1 and kind_on(KINDS[ScanAt])) or n >= #KINDS
        end
    end
    KINDS.partial = nil
    local kind = KINDS[ScanAt]
    if not kind_on(kind) then return end
    if P.crumb then P.crumb("ch3: scan " .. kind.cls) end
    local all = try(function() return FindAllOf(kind.cls) end) or {}
    -- (caches per CLASS: several mover classes share the kind "mov")
    local verify = #all ~= Counts[kind.cls]
    if ScanAt == 1 and #all > (Counts[kind.cls] or #all) then ScanFast = math.max(ScanFast, 30) end   -- 1.9.8: a part streamed in
    Counts[kind.cls] = #all
    local names = NameAt[kind.cls] or {}
    local shorts = ShortAt[kind.cls] or {}
    NameAt[kind.cls], ShortAt[kind.cls] = names, shorts
    local found, live, budget, partial = {}, {}, NAMES_PER_STEP, false
    for _, a in ipairs(all) do
        if valid(a) then
            local addr = try(function() return a:GetAddress() end)
            local id = addr and names[addr]
            if id ~= nil and verify then
                local sn = try(function() return a:GetFName():ToString() end)
                if sn ~= shorts[addr] then id = nil end   -- another actor at that address now
            end
            if id == nil then
                if budget <= 0 then partial = true
                else
                    budget = budget - 1
                    local short, cls
                    id, short, cls = obj_id(a)
                    -- 1.8.8 (B2): a carryable spawned by a ChildActorComponent (Battery_GEN_VARIABLE_..., runtime name
                    -- different in every game) is named after its level-placed parent actor + its class
                    if id == false and kind.k == "batt" then
                        local par = try(function() return a:GetParentActor() end)       -- AActor::GetParentActor() (no params)
                        local pid = valid(par) and obj_id(par)
                        if pid then
                            id = pid .. "~" .. tostring(cls)
                            PathOf[id] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
                        end
                    end
                    -- 1.8.8 (B2): a battery spawned by a script (BP_PickUpBattery_C_21474..., Dome SpawnBattery, Intro
                    -- phone battery) has no parent: named after its level + class + the spot where we first saw it
                    -- (rounded to 1 m - both games spawn it at the same place from the same script). The id stays
                    -- with the actor (by address) when it is carried away later.
                    if id == false and kind.k == "batt" then id = DoorCls.spawn_id(a, cls) or false end
                    -- (2.0.0, S1: the Dome's copies of the corridor doors (LVL_Load_*) lie BEHIND the area change: nothing is
                    -- loaded there. A hand shot from the entrance opened one for everybody, for good -> look out of bounds)
                    if id and (NO_SYNC[id] or (Game.map == M_DOME and id:sub(1, 9) == "LVL_Load_")) then id = false end
                    if id and DoorCls.is(cls) then DoorCls.ids[id] = true end
                    if id and kind.deny and kind.deny[cls] then id = false end
                    if id and kind.allow and not kind.allow[cls] then
                        if cls and not Excluded[cls] then
                            Excluded[cls] = true
                            log("ch3: %s is a %s but not synced (generator / boss part)", tostring(cls), kind.cls)
                        end
                        id = false
                    end
                    if addr then names[addr], shorts[addr] = id, short end
                end
            end
            if addr then live[addr] = true end
            if id then
                found[id] = true
                local o = Objs[id]
                if not o or o.addr ~= addr or o.cls ~= kind.cls then
                    o = { a = a, k = kind.k, cls = kind.cls, rec = kind.rec, comp = kind.comp, id = id, name = id:match(":(.+)$"), path = PathOf[id], addr = addr, done = {} }
                    if kind.k == "sim" then o.toggle = DoorCls.what(id) == "door" end
                    Objs[id] = o
                    if Slice.list and KEYS_OF[kind.k] then Slice.list[#Slice.list + 1] = id end   -- read in this pass
                    if kind.k == "item" then item_seen(o) end
                    if kind.k == "scan" then pcall(DoorCls.scan_hook, a) end               -- 1.8.8: scan animation
                    if kind.k == "cp" then o.cpid = tonumber(try(function() return a:GetCheckpointID() end)); o.loc = loc_of(a) end
                else
                    o.a = a                   -- the fresh wrapper from this lookup
                end
            end
        end
    end
    if verify then
        for addr in pairs(names) do if not live[addr] then names[addr], shorts[addr] = nil, nil end end
    end
    if partial then
        -- not every actor has a name yet: nothing is dropped as "gone", this class is looked up again next step
        KINDS.partial = true
        return
    end
    local t = now()
    for id, o in pairs(Objs) do
        if o.cls == kind.cls and not found[id] then
            if o.k == "item" and not o.gone then RecentGone[#RecentGone + 1] = { id = id, row = o.row, loc = o.loc, t = t } end
            Objs[id] = nil                    -- (its slice entry is skipped)
        end
    end
end

-- game state: tags + checkpoint ------------------------------------------------------------------------------------
local GS = { path = nil, addr = nil, next = 0 }
local function game_state()
    if GS.path then
        local g = try(StaticFindObject, GS.path)
        if valid(g) and try(function() return g:GetAddress() end) == GS.addr then return g end
        GS.path, GS.addr = nil, nil
    end
    if now() < GS.next then return nil end
    GS.next = now() + 2
    local g = try(function() return FindFirstOf("PlaytimeGameState") end)
    if not valid(g) then return nil end
    local full = try(function() return g:GetFullName() end) or "Default__"
    if full:find("Default__", 1, true) then return nil end
    GS.path, GS.addr = full:match("^%S+ (.+)$"), try(function() return g:GetAddress() end)
    return g
end

local TagSeen = nil   -- set of game tags at the last read (nil = not read yet in this world)
local TagNew = {}     -- tag -> time it first appeared (sent once it stays TAG_HOLD s)
local TagLogged, TagLogN = {}, 0
function DoorCls.has_tag(n) return TagSeen ~= nil and TagSeen[n] == true end     -- (1.9.8: coop_fig3)
local Session = { tags_read = false }
-- Grants fire the game's delegate (bFireDelegate = true): what reacts to story progress (doors, lights, the
-- Dome's day/night...) listens to OnGameTagAdded - a silent grant would change nothing until the next load.
-- The allow-list keeps cutscene / chase / UI tags local, so the delegate can't start those for the friend.
-- Revokes are NOT applied on the friends (only recorded, so the tag isn't given again later): the game removes
-- its own state tags when it moves on, and a remote revoke could undo progress or restart something.
-- tags that are also needed in another area than the one in their name. The CatNap win is a GPZ tag, but the
-- Final arena's elevator down to the ending checks it (verified 2026-11-30: tag granted live in the Final -> the
-- elevator button works without fighting there). Only while no boss fight runs in this world.
local TAG_ALSO = { ["Playtime.GPZ.CatnapDefeated"] = M_FIN }
-- 1.9.1: what the fight's end leaves behind. A player who came to the Final with F6 from far earlier in his own story gets
-- these into his save with the next area change (the ending grants them): the first GPZ visit of his own story would then be
-- "after CatNap", and Items.GreenHandDestroyed takes his green hand away. So (a) a friend's are only taken in the GPZ when we
-- were in the Final this session or our own story is there, (b) after an F6 trip into the Final (P.fin.go, which notes what
-- was there before: P.fin.before) those that came on top are taken out again in the next area that is not the GPZ. Without
-- such a trip nothing is ever removed: the tags may be our own progress.
P.late_tags = { CP = 34, ["Playtime.GPZ.CatnapDefeated"] = true, ["Playtime.GPZ.RestoredGas"] = true, ["Playtime.GPZ.Fixed"] = true,
    ["Playtime.Items.GreenHandDestroyed"] = true }
function P.late_tags.own(gs)                          -- is our own story at the Final already? (nil = can't tell now)
    local id = tonumber(try(function() return gs:GetCheckpointID() end))
    if not id then return nil end
    return id >= P.late_tags.CP
end
function P.late_tags.clean(gs, cur)                   -- at the first tag read of a world, before anything is told to the friends
    local before = P.fin.before
    if not before or Game.map == M_GPZ or Game.map == M_FIN or P.late_tags.own(gs) ~= false then return end
    for _, t in ipairs({ "Playtime.GPZ.CatnapDefeated", "Playtime.GPZ.RestoredGas", "Playtime.GPZ.Fixed", "Playtime.Items.GreenHandDestroyed" }) do
        if cur[t] and not before[t] then
            gs:RevokeGameTag(gs, { TagName = FName(t) }, false)       -- (WorldContext, Tag, bFireDelegate) static
            cur[t] = nil
            log("ch3: %s taken out of our own story again (it came from a friend's CatNap fight, our checkpoint is before it)", t)
        end
    end
end
local function apply_tag(t, v, from)
    if v ~= "1" or state_tag(t) then return true end
    local also = TAG_ALSO[t] == Game.map
    if tag_map(t) ~= Game.map and not also then return true end   -- another area: applied when we get there
    if also and lock_state() ~= false then return false end      -- boss fight / level script not read yet: later
    local gs = game_state()
    if not gs or TagSeen == nil then return false end
    if TagSeen[t] then return true end
    if P.late_tags[t] == true and not also and not P.fin.seen and P.late_tags.own(gs) == false then
        log("ch3: friend's story tag %s not taken: our own story is before the CatNap fight", t)
        return true
    end
    if P.crumb then P.crumb("ch3: tag " .. t) end
    -- APlaytimeGameState::GrantGameTag(UObject* WorldContext, FGameplayTag Tag, bool bFireDelegate) (static)
    gs:GrantGameTag(gs, { TagName = FName(t) }, true)
    TagSeen[t] = true
    stats.applied = stats.applied + 1
    log("ch3: friend's story tag + %s", t)
    if also then popup_from(from, "beat CatNap - the elevator takes you to the ending now", true) end
    return true
end
local function read_tags(gs, tnow)
    local list = {}
    local ok = pcall(function() gs.GameTags.GameplayTags:ForEach(function(_, e) list[#list + 1] = e:get().TagName:ToString() end) end)
    if not ok then return end
    local cur = {}
    if Game.map == M_FIN then P.fin.seen = true end
    if TagSeen == nil then
        local has = {}
        for _, t in ipairs(list) do has[t] = true end
        pcall(P.late_tags.clean, gs, has)
        for i = #list, 1, -1 do if not has[list[i]] then table.remove(list, i) end end
    end
    for _, t in ipairs(list) do
        cur[t] = true
        if not TagLogged[t] and TagLogN < 300 then
            TagLogged[t], TagLogN = true, TagLogN + 1
            log("ch3: game tag %s (%s)", t, wanted_tag(t) and "shared" or "kept local")
        end
    end
    if TagSeen == nil then
        -- first read in this world: our progress goes into the ledger (sent to the friends - except on the
        -- session's very first read, which is the save we started from: late joiners get that from the ledger),
        -- then the shared state of this area is applied here
        TagSeen = cur
        for t in pairs(cur) do
            if wanted_tag(t) and Ledger["G " .. t] == nil then
                if Session.tags_read then send("G " .. t, "1") else remember("G " .. t, "1") end
            end
        end
        Session.tags_read = true
        for _, key in ipairs(Order) do
            local t = key:match("^G (.+)$")
            if t and wanted_tag(t) and apply_tag(t, Ledger[key]) == false then Pending[#Pending + 1] = key end
        end
        return
    end
    for t in pairs(cur) do
        if not TagSeen[t] and wanted_tag(t) and Ledger["G " .. t] ~= "1" then TagNew[t] = TagNew[t] or tnow end
    end
    for t, t0 in pairs(TagNew) do
        if not cur[t] then TagNew[t] = nil                          -- came and went: a state, not progress
        elseif tnow - t0 >= TAG_HOLD then
            TagNew[t] = nil
            if Ledger["G " .. t] ~= "1" then send("G " .. t, "1") end
        end
    end
    for t in pairs(TagSeen) do
        if not cur[t] and wanted_tag(t) and Ledger["G " .. t] == "1" then
            learn_state(t, "the game removed it")
            send("G " .. t, "0")              -- (the friends learn it too)
        end
    end
    TagSeen = cur
end

-- checkpoints. 1.7.10: the ids DO count up with the story through the whole chapter (walkthrough of all 11 areas:
-- Intro 1-4, Dome 5 6, GPZ 7-10, Dome 12, Dream1 13, HSH 14-17, Dome 18, School 19 20, Bridge 21 22, Playhouse
-- 23-28, Dome 29, Office 30-35, Dome 36 37, GPZ 40); the Dome only has scattered ids because you come back to it
-- again and again. The one exception: the Final's trigger has id 2 (Intro's 2 too) - it ranks last (cp_rank).
-- Rounds 3-5 read "Dome: 5, 6, 12, 18 ..." as "not in story order" and took a friend's checkpoint only when it was
-- near us - so a friend AHEAD of us often wasn't taken ("ours (7) is nearer", Discord #bugs: saves not shared).
-- Ledger "C <map>" = "seq,id" of the furthest checkpoint anyone reached in that map. A friend's checkpoint is
-- taken when it ranks higher than ours (never sets anyone back), or when ours has no trigger in this map at all
-- (we came by a transition / F6: dying would reload another area).
--  * only an id whose CheckpointTrigger is in the current map counts: after an area change GetCheckpointID()
--    still says the previous area's id for a while ("C MP_Dome_Main=1,1" made the friends retry forever)
--  * the session's very first read (the save we started from) is recorded with seq 0 and not sent
local CP = { map = nil, id = nil }
local CpLive = {}     -- "C <map>" -> true when the ledger value came live (or from us)
local Visited = {}    -- map -> checkpoint id -> true (reached or taken, this session)
local function visited(map) Visited[map] = Visited[map] or {}; return Visited[map] end
local function cp_obj(id)
    for _, o in pairs(Objs) do
        if o.k == "cp" and o.cpid == id then return o end
    end
    return nil
end
-- is checkpoint id's trigger in this map? true / false, nil = the triggers weren't looked up yet in this world
local function cp_here(id)
    if Counts.CheckpointTrigger == nil then return nil end
    return cp_obj(id) ~= nil
end
-- story position of a checkpoint id (higher = further); the Final's id 2 is the chapter's last checkpoint
local function cp_rank(map, id)
    if not id then return -1 end
    if map == M_FIN then return 1000 end
    if id == 26 and map == M_DOME then return 27.3 end     -- (2.0.0: after the Playhouse's 27)
    if id == 27 and map == M_OFF then return 27.6 end
    return id
end
-- the checkpoint ids of each area (walkthrough 2026-11-28/29) - "is ours in this area?" must not depend on its
-- trigger being streamed in right now (an unloaded part of the area would look like another area)
-- 2.0.0 (S3, all 11 areas read live 12-22): the trigger's property CheckpointID (the numbers in the comment above) is NOT what the game
-- stores: ACheckpointTrigger::GetCheckpointID() is (they differ from the 8th on: Dome basement 12 -> 11, HSH 14-17 -> 13-16 ...).
-- 26 and 27 exist twice (Playhouse + Dome / Office).
local CP_IDS = { MP_IntroTunnels_Main = "1 2 3 4", MP_Dome_Main = "5 6 11 17 26 33 34", MP_GasProductionZone_Main = "7 8 9 10 36",
    MP_DreamOne_Main = "12", MP_HomeSweetHome_Main = "13 14 15 16", MP_School_Main = "18 19", MP_Bridge_Main = "20 21",
    MP_Playhouse_Main = "22 23 24 25 26 27", MP_CounselorsOffice_Main = "27 28 29 30 31 32", MP_FinalEncounter_Main = "35" }
local function cp_in_map(map, id)
    local ids = CP_IDS[map]
    if not ids then return cp_obj(id) ~= nil end  -- (an area we don't know: its triggers that are loaded now)
    return (" " .. ids .. " "):find(" " .. tostring(id) .. " ", 1, true) ~= nil
end
-- 2.0.0 (S3): the ELevelSpawn a checkpoint id belongs to (map first; 26 / 27: before the Playhouse was finished = the Playhouse)
function DoorCls.cp_level(id, map, dome)
    if map and cp_in_map(map, id) then return MAP_IDX[map] end
    if dome and dome >= 3 then
        if id == 26 then return MAP_IDX[M_DOME] elseif id == 27 then return MAP_IDX[M_OFF] end
    end
    for _, m in ipairs(MAPS) do if CP_IDS[m] and cp_in_map(m, id) then return MAP_IDX[m] end end
end
-- 2.0.0 (S3, live 12-22): gs:SetCheckpointID(id) writes { id, LevelSpawn = 0 } into the save = the Intro Tunnels: after a friend's
-- checkpoint the next death / Continue started the chapter from the beginning. The level script's own way (LoadHSHFromDream1):
-- SetCheckpointIdAndMap (memory) + SaveGameProgress.
function DoorCls.cp_set(gs, id, lvl, save)
    gs:SetCheckpointIdAndMap(id, lvl)                       -- (uint8 ID, ELevelSpawn Map)
    if save then gs:SaveGameProgress(false) end            -- (bool ShowUI)
end
-- may the friend's checkpoint id replace ours (cur)? true / false + why
local function cp_take(map, cur, id)
    -- 1.9.7: 34 (from the Office) is what the game has in the Dome at the end: its SpawnBattery only gives the blue battery
    -- with EXACTLY 34. It counted as "another area's", so any older Dome checkpoint of a friend replaced it.
    if map == M_DOME and cur == 34 then return false, "ours (34) is the Dome's last one" end
    -- (2.0.0: also when ours belongs to another area - an older Dome checkpoint of a friend replaced the one from HSH: 16 -> 6)
    if cp_rank(map, id) > cp_rank(map, cur) then return true end
    return false, ("ours (%d) is as far or further in the story"):format(cur)
end
local function apply_cp(map, id, from)
    -- 1.9.1: never in the Final: SetCheckpointID writes the own save, and the trigger's id there is not what its property says
    -- (LIVE: own save "Intro 4" became "Intro 2"). The respawn in the Final works without it (P.fin).
    -- (2.0.0: nor in the first dream: with its 12 in place the next load locks the house door in front of it)
    if map == M_FIN or map == "MP_DreamOne_Main" then return true end
    if not opt("share_checkpoints") or not id or map ~= Game.map then return true end   -- (taken when we get to that map)
    if DoorCls.blue_hold then return false end              -- (1.9.7: blue_guard has 34 in for 3 s)
    if visited(map)[id] then return true end                -- we were there already: it is behind us
    local gs = game_state()
    if not gs then return false end
    local cur = tonumber(try(function() return gs:GetCheckpointID() end))   -- APlaytimeGameState::GetCheckpointID() -> uint8
    if not cur then return false end
    if cur == id then visited(map)[id] = true; return true end
    -- its trigger isn't streamed in (yet): respawning there could fail - tried again each read (no engine call)
    if not cp_here(id) then return false end
    local ok, why = cp_take(map, cur, id)
    if not ok then
        log("ch3: friend's checkpoint %d in %s not taken: %s", id, map, why)
        return true
    end
    if P.crumb then P.crumb("ch3: checkpoint " .. id) end
    DoorCls.cp_set(gs, id, MAP_IDX[map], true)     -- (2.0.0: with its area; never ReloadFromCheckpoint)
    visited(map)[id] = true
    CP.map, CP.id = map, id
    stats.applied = stats.applied + 1
    log("ch3: checkpoint %d -> %d (friend's)", cur, id)
    if from and opt("activity_popups", false) then popup_from(from, "reached a checkpoint - you respawn there too", true, "cp") end
    return true
end
local function send_cp(key, seq, id)
    send(key, ((seq or 0) + 1) .. "," .. id)
    CpLive[key] = true
end
local function read_cp(gs)
    if DoorCls.blue_hold then return end                    -- (1.9.7: blue_guard has 34 in for 3 s)
    local id = tonumber(try(function() return gs:GetCheckpointID() end))
    local map = Game.map
    if not id or not map or map == "?" or map == M_FIN or map == "MP_DreamOne_Main" then return end   -- (1.9.1: the Final's is never shared, see apply_cp)
    -- 2.0.0 (S3): in the Intro with a checkpoint from further on = a save broken by 1.7.10 - 1.9.11 (see cp_set): its area put back
    if map == M_INTRO and id >= 5 and not CP.fixed then
        CP.fixed = true
        local lvl = DoorCls.cp_level(id, nil, tonumber(gs:GetDomeState()))
        if lvl then
            DoorCls.cp_set(gs, id, lvl, true)
            log("ch3: the save's checkpoint %d had lost its area (older version) - set to %s", id, MAPS[lvl + 1])
            if P.popup then pcall(P.popup, "Your save had lost its area (bug in older versions) - fixed: load the last checkpoint in the pause menu") end
        end
    end
    local key = "C " .. map
    local seq, lid = cp_val(Ledger[key])
    local V = visited(map)
    if CP.map ~= map then
        -- first read in this world (new area, or reloaded after a death) - once the triggers were looked up
        local here = cp_here(id)
        if here == nil then return end
        local first = not Session.cp_read
        Session.cp_read = true
        local prev = CP.prev
        CP.prev = nil
        if not first and prev and prev.map ~= map and prev.id == id then
            -- still the previous area's id (an area with a trigger of the same id would take it for ours):
            -- it counts once it changes
            CP.map, CP.id = map, id
            here = false
        else
            CP.map, CP.id = map, here and id or nil
        end
        local new = here and not V[id]
        if here then V[id] = true end
        if first then
            -- the save we started from: ours stays, nothing is sent (seq 0: any friend's live news wins);
            -- its trigger not streamed in yet: still ours, never sent as news later
            V[id] = true
            if here and Ledger[key] == nil then remember(key, "0," .. id) end
            -- (1.7.10) a friend is further in this map already (late join / catch-up): take theirs
            if lid and here and cp_rank(map, lid) > cp_rank(map, id) and not V[lid] then
                if not apply_cp(map, lid) then Pending[#Pending + 1] = key end
            end
            return
        end
        if lid and lid ~= id and not V[lid] and (cp_rank(map, lid) > cp_rank(map, id) or not here) then
            if not apply_cp(map, lid) then Pending[#Pending + 1] = key end
        elseif new and id ~= lid and cp_rank(map, id) > cp_rank(map, lid) then send_cp(key, seq, id) end
        return
    end
    -- a changed id counts once its trigger is in this map (re-checked every read until then; a stale id
    -- from the previous area never is)
    if id ~= CP.id and cp_here(id) then
        CP.id = id
        if not V[id] then
            V[id] = true
            if id ~= lid and cp_rank(map, id) > cp_rank(map, lid) then send_cp(key, seq, id) end   -- only news that is further
        end
    end
end

-- level script flags (LSD) ------------------------------------------------------------------------------------------
-- The puzzle progress of an area is in its level script actor's bools. Reading them is safe (plain properties) and
-- every change is logged ("ch3: level script ...") to map flags to events from real play. Sending / applying them
-- is experimental (sync_levelscript_exp): the events are BP custom events whose arity is unverified.
local function ls_actor()
    local d = LSD[Game.map]
    if not d then return nil, nil end
    if LS.path then
        local a = try(StaticFindObject, LS.path)
        if valid(a) and try(function() return a:GetAddress() end) == LS.addr then return a, d end
        LS.path, LS.addr = nil, nil
    end
    if now() < LS.next or LS.fails >= 12 then return nil, d end   -- (not there after a minute: stop looking)
    LS.next, LS.fails = now() + 5, LS.fails + 1
    for _, a in ipairs(try(function() return FindAllOf(d.cls) end) or {}) do
        if valid(a) then
            local full = try(function() return a:GetFullName() end) or "Default__"
            if not full:find("Default__", 1, true) then
                LS.path, LS.addr = full:match("^%S+ (.+)$"), try(function() return a:GetAddress() end)
                return a, d
            end
        end
    end
    return nil, d
end
local function ls_key(n) return "F " .. Game.map .. ":" .. n end
local function ls_apply(a, d)
    if not opt("sync_levelscript_exp", false) then return end
    if LS.scan_pending and d.scan then
        local id = LS.scan_pending
        LS.scan_pending = nil
        local fn = a[(P.nm or tostring)(d.scan)]
        if P.crumb then P.crumb("ch3: level script " .. d.scan) end
        if fn then fn(a); stats.applied = stats.applied + 1; log("ch3: friend's scan %s -> level script %s()", id, d.scan) end
    end
    for _, f in ipairs(d.flags) do
        local n, ev = f[1], f[2]
        if ev and not LS.done[n] and Ledger[ls_key(n)] == "1" and LS.seen and not LS.seen[n] then
            LS.done[n] = true                     -- once per world, set BEFORE the call (an arity error aborts it)
            if a[(P.nm or tostring)(n)] ~= true then                  -- (read right before: our game may have done it meanwhile)
                local fn = a[(P.nm or tostring)(ev)]
                if P.crumb then P.crumb("ch3: level script " .. ev) end
                if fn then
                    fn(a)                         -- BP custom event "()" - UNVERIFIED arity
                    stats.applied = stats.applied + 1
                    log("ch3: friend's %s -> level script %s()", n, ev)
                else log("ch3: level script has no %s", ev) end
            end
        end
    end
end
-- guard flags (busy / lock, REVIEW3 M4): a property the actor doesn't have reads nil - that is NOT "false"
-- (round 4 took a wrong name for "no scene running" and the guard was silently off)
local function has_guards(d) return d and ((d.busy and #d.busy > 0) or (d.lock and #d.lock > 0)) end
-- one group: the name of the first set flag / false (the readable ones are all clear) / "unknown" (none readable)
local function read_guard(a, d, list)
    if not list or #list == 0 then return false end
    local readable, hit = false, nil
    for _, n in ipairs(list) do
        local v = a[(P.nm or tostring)(n)]
        -- (final test 2026-11-29) a property the actor doesn't have does NOT read nil in UE4SS 3.0.1: it reads an
        -- invalid UObject (verified) - every guard is a bool, anything else = missing
        if type(v) ~= "boolean" then
            local k = d.cls .. "." .. n
            if not LS.missing[k] then LS.missing[k] = true; log("ch3: level script %s has no %s - that guard is unknown", d.cls, n) end
        else
            readable = true
            if v == true and not hit then hit = n end
        end
    end
    if hit then return hit end
    if readable then return false end
    return "unknown"
end
local function read_guards(a, d)
    local b, was = read_guard(a, d, d.busy), LS.busy
    if b == "AttackStarted?" and LS.dog_over and LS.dog_over() then b = nil end     -- (1.9.8: the flag stays on after the chase)
    if b == "unknown" then LS.busy, LS.busy_why = "unknown", nil
    elseif b then LS.busy, LS.busy_why = true, b
    else LS.busy, LS.busy_why = false, nil end
    if (was == true) ~= (LS.busy == true) and (was ~= nil or LS.busy == true) then
        log("ch3: level script %s: %s", d.cls, LS.busy == true and ("sequence running (" .. b .. ")") or "sequence over")
    end
    local l, wl = read_guard(a, d, d.lock), LS.lock
    LS.lock = (l and l ~= "unknown") and l or false   -- (an unreadable lock flag: only the doors' own signal counts)
    if LS.lock and LS.lock ~= wl then log("ch3: level script %s: lock flag %s set", d.cls, LS.lock) end
end
-- 1.8.4: level-script puzzle events (B). The level script's handlers for "power input powered", "battery in a
-- receiver", "green receiver on", "hand scanner pressed" are hooked; when one runs here it is sent ("B n,arity
-- <map>:<handler>") and the friends call the same handler on their level script - their game then does the
-- puzzle's result itself (tested 2026-12-02: Intro "On Powered" handler called with no params -> all 4
-- turnstiles on). Only handlers that got 0 params here are called (a wrong param count aborts the callback).
LS.B = { hooked = {}, arity = {}, applying = false, done = {}, pend = {}, world = nil, quiet = {}, ran = {}, wait = {} }
DoorCls.LSB = LS.B                                                     -- (pole_hook, defined above LS, queues here)
-- 1.8.8: "GreenReceiverActivated__" no longer hooked: it has 1 param (never called on a friend - W powers their
-- receiver, which fires it there), and the playtest crash (School, 2026-12-06 20:07) came right after its hook ran.
-- "_OnButtonPressed__": HSH hand scanners (Blockout_HandScanner_BP_C) bound in the level script (B1)
LS.B_WANT = { "On Powered__", "OnReceive__", "_OnButtonPressed__", "Hand Scanner Pressed", "OnButtonPressed_Event",
    "On Power Finished__",
    -- 1.8.5: Playhouse pressure plates (a friend standing on one counts here too), GPZ generator story steps
    "PlateActivated__", "PlateDeactivated__", "On Generator Overcharged__", "Gas Transformed__",
    -- 1.8.8 (scout): power LOSS (HSH contraband receivers -> TV puzzle, Office power inputs, Bridge), Office battery
    -- props, Office vent key drop, Playhouse planks. NOT "Toggle Locked Door" (a toggle run twice undoes itself)
    "On Lost Power__", "PowerOnBattery", "PowerOffBattery", "SetKeyPhysics", "Try Collapse Wood Planks",
    -- 1.8.9 (user 2026-12-11): Counselor's Office battery room = CatNap's first appearance (LS_CounselorsOffice_
    -- NappyCat_GassingToy_01 / _Knocked1 -> Dream Two). Picking up the room's battery (BP_PickUpBattery_C_1 OnCarry)
    -- and putting it in (OnDream2BatteryAttach) run only for the player who did it: the friend saw no CatNap and was
    -- left behind (Dream Two is story-only, F6 can't follow). LIVE only (LS.b_skip): you wake up in the Office again.
    "_BP_PickUpBattery_C_1_K2Node_ActorBoundEvent_1_OnCarry__", "OnDream2BatteryAttach" }   -- (not levers / buttons: FlipUp / AttemptActivate on the friend run their handlers already)
LS.OFF_WANT = { RocketPadOn = true, RocketPadOff = true, PlatformPoweredOn = true, PlatformPoweredOff = true, OnPowered = true }
function LS.b_wanted(fn)
    if Game.map == M_FIN then return false end                          -- (the boss fight runs per player)
    if Game.map ~= M_OFF and (fn:find("_OnCarry__", 1, true) or fn:find("OnDream2", 1, true)) then return false end   -- (1.8.9: Office only)
    if Game.map == M_OFF and fn:find("OnReceive__", 1, true) then return false end   -- (Office: batteries go in and out)
    if Game.map == M_OFF then                          -- 1.9.8 (sleep 12-17: the jump pads / the lift worked for one only)
        -- "On Power Finished" of the pads' cable is a TOGGLE in the level script and runs in every game anyway (the cable
        -- is started by "On Powered"): the friend's on top switched the pads off again
        if fn:find("On Power Finished__", 1, true) then return false end
        if LS.OFF_WANT[fn] then return true end
    end
    for _, w in ipairs(LS.B_WANT) do if fn:find(w, 1, true) then return true end end
    return false
end
function LS.b_hook(a)
    local B = LS.B
    local cls = try(function() return a:GetClass() end)
    local full = cls and try(function() return cls:GetFullName() end)
    local cpath = full and full:match("^%S+ (.+)$")
    local addr = cls and try(function() return cls:GetAddress() end)
    if not cpath or B.hooked[cpath] == addr then return end
    B.hooked[cpath] = addr                                              -- (a reloaded level = a new class: hooked again)
    local names, n = {}, 0
    try(function() cls:ForEachFunction(function(f) names[#names + 1] = f:GetFName():ToString() end) end)
    -- 1.8.8: NOT registered here. 11 RegisterHook calls in one burst right after a level load were followed 0.1 s
    -- later by a worker thread jumping to garbage through the ProcessEvent detour (GPZ crash 2026-12-06T2012,
    -- reports/crash.md group E) -> queued, registered one per second from P.late, >= 3 s after the load (b_hook_step)
    B.queue = B.queue or {}
    for _, fn in ipairs(names) do
        if LS.b_wanted(fn) then B.queue[#B.queue + 1] = { path = (P.nm or tostring)(cpath .. ":" .. fn), fn = (P.nm or tostring)(fn), map = Game.map, cpath = cpath }; n = n + 1 end
    end
    if n > 0 then log("ch3: level script events queued in %s: %d (1 per second)", tostring(Game.map), n) end
end
function LS.b_reg(q)
    local B, fn, map = LS.B, q.fn, q.map
    if q.cb then                                                         -- (1.8.8: other hooks share the queue)
        local ok = pcall(RegisterHook, q.path, q.cb)
        B.reg[q.path] = ok or nil
        log("ch3: hook %s (%s)", q.path:match("[^%.]+$") or q.path, ok and "ok" or "failed")
        return
    end
    do
        do
            local nargs_fn = function(...) return select("#", ...) end
            local ok = pcall(RegisterHook, q.path, function(ctx, ...)
                -- 1.8.5: fully guarded - an error raised in a hook becomes a C++ exception through ProcessEvent
                -- (player crash 0xe06d7363 in 1.8.4). Quiet window: the hook of a handler WE called (or one that
                -- just ran) can fire after our call returned - that echoed the event back and forth.
                local n = nargs_fn(...)
                pcall(function()
                    B.arity[fn] = n
                    local t = now()
                    if Game.map == map then B.ran[fn] = t end              -- (1.9.8: for LS.b_wait)
                    if B.applying or Game.map ~= map or t < (B.quiet[fn] or 0) then return end
                    local rn = fn:match("(BP_ReceiverNew_C_%d+)_K2Node")
                    if rn and t < (DoorCls.ST.quiet[rn] or 0) then return end     -- (1.9.8: seat_tick put the battery in)
                    B.quiet[fn] = t + 0.5            -- (1.9.8: was 3 s: power on -> off -> on again was lost)
                    local key = "B " .. map .. ":" .. fn
                    if B.pend[key] then              -- (1.9.8: the friend's event waits here and ours just ran by itself)
                        B.pend[key] = nil
                        B.done[key] = tonumber(tostring(Ledger[key] or ""):match("^(%d+)")) or 0
                        return
                    end
                    local cnt = (tonumber(tostring(Ledger[key] or ""):match("^(%d+)")) or 0) + 1
                    B.done[key] = cnt
                    if fn:find("OnDream2", 1, true) or fn:find("_OnCarry__", 1, true) then B.once = B.once or {}; B.once[fn] = true end   -- (1.8.9: played here)
                    send(key, ("%d,%d"):format(cnt, n))
                    log("ch3: level script event here: %s (%d params)", fn, n)
                end)
            end)
            B.reg[q.path] = ok or nil
            log("ch3: level script event hooked: %s (%s)", fn, ok and "ok" or "failed")
        end
    end
end
-- one queued level-script hook per second, game thread (P.late), never while loading or < 3 s after a load
function LS.b_hook_step()
    local B, t = LS.B, now()
    -- (modreview 12-23, REAL 23:59: 6 loads / deaths = one scan sent and played 6 times) UE4SS keeps a hook by function path for the whole
    -- session: once per path, not again after every load
    B.reg = B.reg or {}
    while B.queue and B.queue[1] and B.reg[B.queue[1].path] do table.remove(B.queue, 1) end
    if not (B.queue and B.queue[1]) or t < (B.reg_busy or 0) then return end
    if Game.loading then LS.b_load_t = t; return end
    if LS.b_map ~= Game.map then LS.b_map, LS.b_load_t = Game.map, t end
    if t - (LS.b_load_t or t) < 3 or t < (B.reg_next or 0) then return end
    -- (and never while main.lua's CH3 LoopAsync fallback still runs Lua on the async thread: RegisterHook changes
    -- UE4SS's lua_instances map -> ACCESS_VIOLATION 0x10 at UE4SS+0xb8820c, crash.md group D; hit live by my own
    -- test window 2026-12-07 19:31 ~10 s after the HSH load)
    local f3 = Game.f3
    if not (f3 and f3.async_off) then return end
    B.reg_next = t + 1
    local q = B.queue[1]
    if q.map ~= Game.map or (not q.cb and LS.B.hooked[q.cpath] == nil) then              -- (area changed: dropped ... and queued again next time)
        table.remove(B.queue, 1)
        B.hooked[q.cpath], DoorCls.SC.hooked[q.cpath], DoorCls.pole_hooked[q.cpath], DoorCls.pole_hooked["fn " .. q.path] = nil, nil, nil, nil
        if q.fn == "phone" then DoorCls.PH.hooked = nil end
        return
    end
    B.reg_busy = t + 5                                                   -- (P.late lost on a level change: retry later)
    local function go() B.reg_busy = nil; if q.map == Game.map and not Game.loading and B.queue[1] == q then table.remove(B.queue, 1); pcall(LS.b_reg, q) end end
    if P.late then P.late(go, "ch3 ls hook") else go() end
end
-- 1.8.5: pressure plates are "someone stands on it NOW": never replayed when arriving in the area, and not when
-- OUR plate already is in that state (we stand on it: their "left it" must not release it under us)
function LS.b_skip(fn, arrive)
    local rn = fn:find("OnReceive__", 1, true) and fn:match("(BP_ReceiverNew_C_%d+)_K2Node")
    if rn and DoorCls.seat_full(rn) then return "our own socket ran it" end          -- (1.9.8)
    -- 1.8.8: the friend's scanner animation played here (OnScanComplete) already fired our own button handler
    -- (seen live: the handler ran twice on the friend)
    if fn:find("_OnButtonPressed__", 1, true) and now() < (DoorCls.SC.played_until or 0) then return "scanner animation ran it" end
    -- 1.9.8: arriving: power on / off pairs - only what is on now (they were replayed in any order)
    if arrive then
        local b, e = fn:match("^(.-BP_PowerInputReceiver_C_%d+_)K2Node_%w+_%d+_On (%a+)")
        if not b then b, e = fn:match("^(%a-)(On)$"); if not b then b, e = fn:match("^(%a-)(Off)$") end end
        if e == "On" or e == "Powered" or e == "Off" or e == "Lost" then
            local pre, on, off = "B " .. Game.map .. ":" .. b, 0, 0
            for k, v in pairs(Ledger) do
                if k:sub(1, #pre) == pre then
                    local c = tonumber(tostring(v):match("^(%d+)")) or 0
                    if k:sub(#pre + 1) == "Off" or k:find("_On Lost Power__", #pre, true) then off = c elseif k == pre .. "On" or k:find("_On Powered__", #pre, true) then on = c end
                end
            end
            if e == "On" or e == "Powered" then if off >= on and off > 0 then return "off again by now" end
            elseif on > off then return "on again by now" end
        end
    end
    if fn == LS.GPZ_CHASE then return arrive and "only live" or nil end   -- (1.8.9: GPZ CatNap chase, LS.gpz_chase)
    -- 1.8.9: the Office CatNap sequence (knock-out -> Dream Two -> you wake up in the Office again): a replay on
    -- arrival would knock the player out again -> only live, and only once per session
    if fn:find("OnDream2", 1, true) or fn:find("_OnCarry__", 1, true) then
        if arrive then return "only live" end
        LS.B.once = LS.B.once or {}
        if LS.B.once[fn] then return "already played" end
        LS.B.once[fn] = true
        return nil
    end
    local plate, on = fn:match("(Blockout_PressurePlate_BP_C_%d+)_K2Node_%w+_%d+_Plate(%a+)__")
    if not plate then return nil end
    if arrive then return "only live" end
    local mine
    for _, x in ipairs(FindAllOf("Blockout_PressurePlate_BP_C") or {}) do
        if valid(x) and x:GetFName():ToString() == plate then mine = x end
    end
    -- (our plate pressed for real = our level script already got "Activated", and "Deactivated" would release it
    -- under our feet. ActivatePlate? is only OUR plate: the friend's events don't change it)
    if mine and (mine["ActivatePlate?"] == true or (tonumber(mine.OverlappingCounter) or 0) > 0) then return "we stand on it" end
    return nil
end
-- 1.8.9/1.9.0 (user 2026-12-11): GPZ late visit -> CatNap chase -> elevator to the Final, for BOTH players.
-- The chase starts when the player walks through the power room doorway (BP_CutsceneTriggerVolume_C_1) and the
-- level script's CanStartCatnapChase(out bCanStart) - it reads that volume (..._CanStartCatnapChase_MERGED_RefProperty)
-- - is true: LS_GPZ_NappyCat_Doorway, BP_CatNap_Chase_C, game tag Playtime.GPZ.CatNapChaseStart (kept local).
-- 1.9.0 playtest 2026-12-11 (both logs): the gate is NOT the power room receiver (1.8.9 popped BP_PickUpBattery_C_1
-- out of BP_ReceiverNew_C_1 - the user's own chase had started with that battery still in, State 1). Both of Noku's
-- chases started with the blue battery IN HIS HAND (a runtime BP_PickUpBattery_Intense_C carried in from the Dome,
-- "let go" 0.06-0.4 s around the chase tag; it later goes into the elevator receiver C_0). The user had followed
-- with F6 and had no blue battery -> bCanStart=false on him, the volume handler did nothing, no CatNap, and no
-- battery for the elevator. Also: the chase tag goes away again soon -> "ours runs already" (TagSeen) missed a
-- running chase, so a friend's event started a SECOND chase on a player whose own one already ran (session 1).
-- Now: the chase seen here (tag new in this GPZ world, once) -> "B <GPZ>:GPZ_CatNapChase"; the friend (live, in the
-- GPZ, his chase not run in this world - B.gpz_had stays set for the world) starts the same scene: LS.gpz_step.
-- Each player rides his own elevator (C_1/C_3 NO_SYNC).
LS.GPZ_CHASE, LS.GPZ_TAG = "GPZ_CatNapChase", "Playtime.GPZ.CatNapChaseStart"
function LS.gpz_tick(a)
    if Game.map ~= M_GPZ or TagSeen == nil or not LS.addr then return end
    local B, has = LS.B, TagSeen[LS.GPZ_TAG] == true
    if B.gpz_w ~= LS.addr then B.gpz_w, B.gpz_had, B.gpz_go = LS.addr, has, nil; return end   -- (first look in this world)
    if B.gpz_go then LS.gpz_step(a) end
    if not has or B.gpz_had then return end
    B.gpz_had, B.gpz_go = true, nil                                     -- (sticky: the tag itself goes away again)
    if now() < (B.gpz_quiet or 0) then log("ch3: GPZ CatNap chase started here (the friend's event)"); return end
    local key = "B " .. M_GPZ .. ":" .. LS.GPZ_CHASE
    local cnt = (tonumber(tostring(Ledger[key] or ""):match("^(%d+)")) or 0) + 1
    B.done[key] = cnt
    send(key, ("%d,0"):format(cnt))
    log("ch3: GPZ CatNap chase started here - sent to the friends")
end
function LS.gpz_chase(a)
    local B = LS.B
    if (TagSeen and TagSeen[LS.GPZ_TAG]) or (B.gpz_w == LS.addr and B.gpz_had) then
        log("ch3: friend's GPZ CatNap chase: ours ran already in this world"); return
    end
    if B.gpz_go then return end
    B.gpz_quiet = now() + 45                       -- (the chase it starts here is no news for the friends)
    B.gpz_go = { t0 = now(), step = 0 }
    LS.gpz_step(a)
end
-- 1.9.1 (user 12-14, LIVE): the REAL event instead of the battery trick. The doorway volume itself has
-- Activate(out Success): with its prerequisite set it plays the game's own scene (red gas, objective RUN, CatNap comes
-- out of the door and hunts) wherever the player stands - no battery, no teleport. The elevator needs
-- no battery either (3 real runs in the logs: bInElevator 11-37 s after the start, twice without one in C_0).
function LS.gpz_step(a)
    local B, G = LS.B, LS.B.gpz_go
    if now() < (G.next or 0) then return end
    G.next = now() + 0.5
    local vol, pawn = try(function() return a.BP_CutsceneTriggerVolume_C_1_CanStartCatnapChase_MERGED_RefProperty end), Game.pawn
    local late = now() - G.t0 > 20
    if not (valid(vol) and valid(pawn)) or Game.dead then
        if late then B.gpz_go = nil; log("ch3: friend's GPZ CatNap chase: no doorway volume / pawn here") end
        return
    end
    if vol.bTriggered == true then B.gpz_go, B.gpz_had = nil, true; log("ch3: friend's GPZ CatNap chase: our scene was triggered already"); return end
    local t = POUT()
    local ok, err = pcall(function() vol.bHasPrerequisiteOccurred = true; vol:Activate(t) end)
    local yes = ok and t.Success == true
    if not yes and not late then return end                            -- (asked again: e.g. another scene still runs)
    B.gpz_go = nil
    if yes then B.gpz_had = true end
    log("ch3: friend's GPZ CatNap chase -> the real scene %s%s", yes and "started" or "did not start", ok and "" or " (" .. tostring(err) .. ")")
    if P.popup then pcall(P.popup, yes and "CatNap is coming - run to the elevator!" or "Your friend's CatNap chase could not start here - use F6 to follow") end
end
-- 1.9.8 (GPZ softlock, clip 07): "On Power Finished" is the END of a cable our own "On Powered" already started here
-- (same handler, called for the friend) -> called once more it toggled the door shut again. So: wait for our own
-- cable (10 s), call the friend's event only if it never came.
function LS.b_wait(key, fn)
    local B, t = LS.B, now()
    if not fn:find("On Power Finished__", 1, true) then return false end
    if t - (B.ran[fn] or -100) < 20 then B.wait[key] = nil; return "ran" end
    B.wait[key] = B.wait[key] or t + 10
    B.quiet[fn] = t + 5                                                  -- (our own one is no news)
    if t < B.wait[key] then return "wait" end
    B.wait[key] = nil
    return false
end
-- 1.9.8 (hand scanner, clip 03/04): the Intro's scanner opens its door only if BOTH receivers' own HasPower is true
-- (OnButtonPressed_Event). Our copy of the friend's battery lies there without physics and never sets it, so with one
-- battery each nobody could open it, not even after a reload. Once put in by anybody = powered for everybody.
LS.HP = { map = "MP_IntroTunnels_Main", next = 0 }
-- (merge: seat_tick knows this socket - it puts the real battery in, or it is out again. Only if that failed 5 times: by hand)
function LS.recv_seated(n)
    for id, o in pairs(Objs) do
        if o.k == "recv" and o.name == n then
            local want = tostring(Ledger["S " .. id] or ""):match("^%d+,(%S+)$")
            return want ~= nil and (want == "-" or (o.st_tries or 0) < 5)
        end
    end
    return false
end
function LS.recv_power()
    local t = now()
    if Game.map ~= LS.HP.map or t < LS.HP.next then return end
    LS.HP.next = t + 2
    local want
    for key in pairs(Ledger) do
        local n = key:match("^B " .. LS.HP.map .. ":.*_(BP_ReceiverNew_C_%d+)_K2Node.*OnReceive__")
        if n then want = want or {}; want[n] = true end
    end
    if not want then return end
    for _, rc in ipairs(FindAllOf("BP_ReceiverNew_C") or {}) do
        local n = valid(rc) and rc:GetFName():ToString()
        if n and want[n] and rc.HasPower ~= true and not LS.recv_seated(n) then
            rc.HasPower = true
            log("ch3: receiver %s: power set (a battery was put in by the team)", n)
        end
    end
end
function LS.b_apply(a)
    local B = LS.B
    pcall(LS.recv_power)
    local d0 = LSD[Game.map]
    if LS.busy == true and not (d0 and d0.soft and d0.soft[LS.busy_why]) then return end   -- (not during a scripted sequence)
    if B.world ~= LS.addr then                                          -- arrived in this area: the team's events
        B.world = LS.addr
        B.ran, B.wait = {}, {}
        for key in pairs(Ledger) do if key:sub(1, 2) == "B " then B.pend[key] = true end end
        B.arrive = true
    end
    local arrive = B.arrive
    B.arrive = nil
    local todo = {}
    for key in pairs(B.pend) do if not DoorCls.seat_wait(key) then todo[#todo + 1] = key end end
    table.sort(todo, function(x, y) return (tonumber(B.pend[x]) or 0) < (tonumber(B.pend[y]) or 0) end)
    for _, key in ipairs(todo) do
        local map, fn = key:match("^B ([^:]+):(.+)$")
        local w = map == Game.map and LS.b_wait(key, fn)
        if w ~= "wait" then B.pend[key] = nil end
        if w == "ran" then B.done[key] = tonumber(tostring(Ledger[key] or ""):match("^(%d+)")) or B.done[key] end
        local n, ar = tostring(Ledger[key] or ""):match("^(%d+),(%d+)$")
        n, ar = tonumber(n), tonumber(ar)
        if map == Game.map and n and n > (B.done[key] or 0) and w ~= "wait" then
            B.done[key] = n
            if fn:find("Power", 1, true) or fn:find("OnReceive__", 1, true) then   -- (1.9.8: doors it moves, see door_heal)
                B.heal_until, B.chain_until = now() + 20, now() + 12
            end
            local skip = LS.b_skip(fn, arrive)
            if skip then
                log("ch3: friend's level script event %s skipped (%s)", fn, skip)
            elseif fn == LS.GPZ_CHASE then
                LS.gpz_chase(a)
            elseif ar == 0 and try(function() return a[(P.nm or tostring)(fn)] end) then
                B.quiet[fn] = now() + 5                 -- (its hook may fire after the call: no echo)
                B.applying = true
                local ok = pcall(function() a[(P.nm or tostring)(fn)](a) end)
                B.applying = false
                stats.applied = stats.applied + 1
                log("ch3: friend's level script event %s -> called (%s)", fn, ok and "ok" or "failed")
            else
                log("ch3: friend's level script event %s not called (%s params)", fn, tostring(ar))
            end
        end
    end
end
local function read_ls()
    local a, d = ls_actor()
    if not a then
        if not has_guards(d) then LS.busy, LS.lock = false, false          -- (no guard flags in this area)
        elseif LS.fails >= 12 then
            if LS.busy ~= "unknown" then log("ch3: level script %s not found - sequence guard unknown", d.cls) end
            LS.busy, LS.lock = "unknown", false
        else LS.busy, LS.lock = nil, nil end                               -- (not read yet: wait)
        return
    end
    read_guards(a, d)
    if opt("sync_lsevents", true) and opt("sync_activations") then LS.b_hook(a); LS.b_apply(a); LS.gpz_tick(a) end
    local cur = {}
    for _, f in ipairs(d.flags) do cur[f[1]] = a[(P.nm or tostring)(f[1])] == true end
    local exp = opt("sync_levelscript_exp", false)
    local first = LS.seen == nil
    for _, f in ipairs(d.flags) do
        local n = f[1]
        if not first and cur[n] ~= LS.seen[n] then log("ch3: level script %s.%s -> %s", d.cls, n, tostring(cur[n])) end
        if cur[n] then LS.done[n] = true end      -- (ours in this world: never "applied" again if it goes back)
        if cur[n] and (first or not LS.seen[n]) then
            if first and not LS.logged[n] then LS.logged[n] = true; log("ch3: level script %s.%s is set", d.cls, n) end
            -- (true -> false is not sent: the pressure plates etc. go back by themselves; progress stays)
            if exp and Ledger[ls_key(n)] ~= "1" then send(ls_key(n), "1") end
        end
    end
    LS.seen = cur
    ls_apply(a, d)
end

-- 2.0.0 (S2): Ollie's first call in the Dome (BP_PhoneTrigger_C_0 at the cable car, dome state 0; "SW_Ollie_PhoneCall_02a") and the one
-- after the Office (C_1, dome state 4) started for each player only when he walked through the trigger box himself. Now the first
-- one's call starts the friends' too (live, same moment): their own trigger box is put on them for a moment = the game's own event
-- (voice, subtitles, picture, objective, once only). Not for who still sits in the cable car (he walks into his own), and a friend's
-- later dome state waits until the arriving player has had this call (call_hold: the box only answers in its own dome state).
-- (C_2, the Playhouse slide, stays each player's own: it belongs to the slide)
function DoorCls.box_touch(box)                          -- (late queue only: overlap events run inside)
    local l, h = Game.pawn:K2_GetActorLocation(), box:K2_GetComponentLocation()
    local home = { X = h.X, Y = h.Y, Z = h.Z }
    -- USceneComponent::K2_SetWorldLocation(loc, bSweep, SweepHitResult, bTeleport); first away: only a NEW overlap is an event
    box:K2_SetWorldLocation({ X = l.X, Y = l.Y, Z = l.Z + 9000 }, false, POUT(), false)
    box:K2_SetWorldLocation({ X = l.X, Y = l.Y, Z = l.Z }, false, POUT(), false)
    box:K2_SetWorldLocation(home, false, POUT(), false)
end
DoorCls.CALL = { next = 0, look = 0, want = {}, names = { BP_PhoneTrigger_C_0 = true, BP_PhoneTrigger_C_1 = true } }
function DoorCls.call_tick()
    local C, t = DoorCls.CALL, now()
    if Game.map ~= M_DOME or Game.loading or t < C.next or not valid(Game.pawn) then return end
    C.next = t + 0.3
    if not C.list then
        if t < C.look then return end
        C.look = t + 3
        local l = {}
        for _, a in ipairs(FindAllOf("BP_PhoneTrigger_C") or {}) do
            local id = valid(a) and obj_id(a)
            local n = id and id:match(":(.+)$")
            if n and C.names[n] then l[n] = { path = PathOf[id], addr = a:GetAddress() } end
        end
        if not next(l) then return end
        C.list = l
    end
    for n, o in pairs(C.list) do
        local a = fresh(o)
        if not a then C.list = nil; return end
        if not o.on and valid(a[(P.nm or tostring)("Ollie Phone Widget")]) then   -- (made when the call starts, kept afterwards)
            o.on = true
            Coop.send_event("c3call", M_DOME .. " " .. n)
            log("ch3: Ollie's call %s started here", n)
        end
        local w = C.want[n]
        if w and (o.on or t - w > 15) then C.want[n] = nil
        elseif w and Game.pawn:K2_GetActorLocation().X > -15000 then       -- (further west: still in the cable car)
            local gs = game_state()
            if gs and tonumber(gs:GetDomeState()) == tonumber(a.RequiredDomeState) then
                C.want[n], o.on = nil, true
                local function go()
                    local b = fresh(o)
                    if not b or not valid(Game.pawn) or not valid(b.PhoneTrigger) then return end
                    DoorCls.box_touch(b.PhoneTrigger)
                    log("ch3: friend's Ollie call %s -> %s", n, valid(b[(P.nm or tostring)("Ollie Phone Widget")]) and "plays here too" or "did not start here")
                end
                if P.late then P.late(go, "ch3 call") else go() end
            end
        end
    end
end
function DoorCls.call_hold(d)                            -- our own dome state is 0 and our first call is still to come
    local C = DoorCls.CALL
    local o = C.list and C.list.BP_PhoneTrigger_C_0
    local l = d == 0 and Game.map == M_DOME and not (o and o.on) and loc_of(Game.pawn)
    if not l then return false end
    if l.X < -15000 then C.near = nil; return true end
    if dist(l, { X = -4462, Y = 584, Z = 1395 }) > 1500 then return false end   -- (F6 to a friend further in: no waiting)
    C.near = C.near or now()
    return now() - C.near < 20
end
Coop.on("c3call", function(_, payload)
    local map, n = tostring(payload or ""):match("^(%S+) ([%w_]+)$")
    if map == M_DOME and Game.map == M_DOME and DoorCls.CALL.names[n] then DoorCls.CALL.want[n] = now() end
end)
table.insert(P.Handlers.unload, function() local C = DoorCls.CALL; C.list, C.near, C.want, C.look = nil, nil, {}, 0 end)

-- dome state + generator states (story gates) -------------------------------------------------------------------------
-- gs:GetDomeState() / gs:GetGeneratorState(id) are native and safe (NEVER GetAllGeneratorsStates: its Map return
-- aborts the callback). Level scripts react to a change (the Dome's OnDomeStateChanged / OnGeneratorStateChanged:
-- lights, the Kissy/Poppy elevator scene...; HSH/School/... set their power from the generator), so since round 5
-- (REVIEW3 M4) a friend's state is put in ONLY on arrival: the first ARRIVE s after an area load / respawn (the area
-- is set up from it anyway), and never while the level script says a sequence runs (LSD busy true; "unknown" =
-- no busy flag readable: arrival only, never live). In the Dome later too with sync_dome_live (busy false only).
-- The transition saves it (BP_LevelTransitionTrigger_C SaveData), so the next area loads with it.
-- gs:SaveGameProgress(bool ShowUI) (1 param, PDB) would persist it right away, but saving mid-area is UNTESTED:
-- only with sync_dome_save (a death reload re-applies it from the ledger anyway).
-- Generators: sync_generators is OFF by default (GEN_RANK is a guess); their states are read and every change
-- is logged anyway ("ch3: generator <id> state a -> b") to learn the real story order. A generator that changed
-- HERE in this world (a scripted power cut: Online -> Offline) is the game's: the friend's state is not put back
-- over it in this world.
local Dome = { gen = nil, tries = {}, told = nil, t0 = nil, own = {}, logged = false }
local GEN_N = 6           -- EGeneratorID 0 HSH, 1 School, 2 Playhouse, 3 Offices, 4 SkyDome, 5 BigPowerCord
local MAX_SET = 3         -- SetDomeState / SetGeneratorState tries per value per world (it might not stick)
local ARRIVE = 10         -- s after the first read in a world that count as "arrival"
-- may a friend's dome / generator state be put in now? (arrival = the first ARRIVE s in this world)
local function story_ok(arrival)
    local b = LS.busy
    if b == true or b == nil then return false end      -- a sequence runs / the level script isn't read yet
    if b == "unknown" then return arrival end           -- can't tell: never live
    if Game.map == M_DOME and opt("sync_dome_live", false) then return true end
    return arrival
end
local function try_set(key, from_v, to_v, call, what_s)
    local k = key .. "=" .. tostring(to_v)
    local n = Dome.tries[k] or 0
    if n >= MAX_SET then return end
    Dome.tries[k] = n + 1
    if P.crumb then P.crumb("ch3: " .. what_s) end
    call()
    stats.applied = stats.applied + 1
    log("ch3: friend's %s: %s -> %s (%s)", what_s, tostring(from_v), tostring(to_v), Game.map)
    if n + 1 == MAX_SET then log("ch3: %s does not stick - given up in this area", what_s) end
    return true
end
local function wait_note(L)
    if Dome.told == L then return end
    Dome.told = L
    log("ch3: friend's dome state %d waits (applied after the next area load / respawn, no sequence running)", L)
    if P.popup then pcall(P.popup, "A friend moved the story on - your world catches up after the next area change or respawn") end
end
-- 1.9.7: the Dome itself, no scripted sequence running (the Kissy/Poppy elevator scene is the only busy flag there)
function Dome.live_ok() return Game.map == M_DOME and LS.busy == false end
-- 1.9.7 (sleep 12-17: 100 % but no blue battery): the Dome level script's SpawnBattery (2 s delay) only spawns it with dome
-- state 5, CatNap not beaten, no such battery there AND checkpoint id == 34. Who followed with F6 / took over a friend's
-- progress has another id -> none, for good. Here: dome state 5 and still none after 8 s -> 34 in, SpawnBattery, id back.
-- The game itself refuses a second one. A found battery ends the check for this world (FindAllOf ~15 ms: rarely asked).
function Dome.blue_guard(gs)
    local a = Game.map == M_DOME and LS.addr and ls_actor()
    if not a then return end
    local B, t = Dome.blue, now()
    if not B or B.w ~= LS.addr then B = { w = LS.addr, n = 0 }; Dome.blue = B; DoorCls.blue_hold = nil end
    if B.done or Game.loading then return end
    if not (tonumber(gs:GetDomeState()) == 5 and LS.busy == false and TagSeen) or TagSeen["Playtime.GPZ.CatnapDefeated"] then B.at = nil; return end
    B.at = B.at or t + 8
    if t < B.at then return end
    if not B.pct then                                                 -- (the basement monitor follows only an own plug: 96 % stayed)
        B.pct = true
        local d = FindFirstOf("BP_GeneratorDisplay_C")
        if valid(d) then d:SetGeneratorProgress(100.0, false) end       -- (NewProgress 0..100, bPlayAnimation)
    end
    local have = false
    for _, b in ipairs(FindAllOf("BP_PickUpBattery_Intense_C") or {}) do if valid(b) then have = true end end
    if B.old then                                                     -- (3 s after our call: the own checkpoint back)
        if tonumber(gs:GetCheckpointID()) == 34 then DoorCls.cp_set(gs, B.old, DoorCls.cp_level(B.old, M_DOME, 5)) end   -- (2.0.0: memory only)
        log("ch3: blue battery %s (checkpoint %d back)", have and "spawned" or "did not come", B.old)
        B.old, DoorCls.blue_hold = nil, nil
    end
    if have or B.n >= 3 then B.done = true; return end
    B.n, B.at = B.n + 1, t + 4
    local cur = tonumber(gs:GetCheckpointID())
    if cur and cur ~= 34 then B.old, DoorCls.blue_hold = cur, true; DoorCls.cp_set(gs, 34, MAP_IDX[M_DOME]) end
    log("ch3: dome at 100 %% but no blue battery here (checkpoint %s) - asking the game for it", tostring(cur))
    a.SpawnBattery(a)
end
local function read_dome_state(gs, arrival)
    local d = try(function() return gs:GetDomeState() end)   -- APlaytimeGameState::GetDomeState()
    d = tonumber(d)                           -- (try may return nothing: tonumber() needs an argument)
    if not d then return false end
    local L = tonumber(Ledger["D dome"])
    if d > (L or 0) then send("D dome", d); return false end
    if not L or L <= d then return false end
    -- 1.9.7 (sleep 12-17, "the cord just wont show up"): Office finished (4) shows the Sky Dome's plug + switchbox (level
    -- script OnDomeStateChanged -> SetupSkyDomeSwitchBox, nothing else happens there). Whoever stood in the Dome while the
    -- friend came back from the Office never got it (arrival only) -> from 3 on live too.
    if DoorCls.call_hold(d) then Dome.held = LS.addr; return false end        -- (2.0.0, S2: first our own first call from Ollie)
    if not (story_ok(arrival or (Dome.held ~= nil and Dome.held == LS.addr)) or (d >= 3 and Dome.live_ok())) then wait_note(L); return false end
    -- APlaytimeGameState::SetDomeState(EDomeState NewState) (1 param, verified: reads back)
    return try_set("D", d, L, function() gs:SetDomeState(L) end, "dome state") or false
end
local function read_generators(gs, arrival)
    local on_ = opt("sync_generators", false)
    local cur = {}
    for i = 0, GEN_N - 1 do
        -- APlaytimeGameState::GetGeneratorState(EGeneratorID Generator) -> EGeneratorState (1 param)
        local g = try(function() return gs:GetGeneratorState(i) end)
        cur[i] = tonumber(g)
    end
    local prev, changed = Dome.gen, false
    if not prev and not Dome.logged then
        Dome.logged = true
        log("ch3: generator states in %s: %s %s %s %s %s %s (0 Online 1 Offline 2 Rerouted 3 NoConnection)", tostring(Game.map),
            tostring(cur[0]), tostring(cur[1]), tostring(cur[2]), tostring(cur[3]), tostring(cur[4]), tostring(cur[5]))
    end
    for i = 0, GEN_N - 1 do
        local g, key = cur[i], "E " .. i
        local L = Ledger[key]
        -- only a change while we play counts as news (a first read may be an unset default: 0 = Online)
        if g and prev and prev[i] and g ~= prev[i] then
            log("ch3: generator %d state %d -> %d (%s)", i, prev[i], g, tostring(Game.map))
            Dome.own[i] = true                    -- the game's own change: never overwritten in this world
            if on_ and gen_rank(g) > gen_rank(L) then send(key, g) end
            if not on_ and g == 2 and L ~= "2" then send(key, g) end            -- (1.9.7: Rerouted here -> the team)
        elseif not on_ and g == 2 and L ~= "2" then
            send(key, g)                          -- (1.9.7: Rerouted is never a default: a first read counts too)
        elseif not on_ and g and g ~= 2 and L == "2" and not Dome.own[i] and Game.map == M_DOME
            and (story_ok(arrival) or Dome.live_ok()) then
            -- 1.9.7 (sleep 12-17): a friend rerouted this generator: the Dome's progress % counts it here too, and the
            -- Dome level script spawns the blue battery from it (OnGeneratorStateChanged). In the Dome only (arrival
            -- or live, no sequence running): an area whose own generator it is (HSH...) is never changed under you.
            if try_set(key, g, 2, function() gs:SetGeneratorState(i, 2) end, "generator " .. i .. " state") then
                changed = true
                cur[i] = 2
            end
        elseif on_ and g and L and gen_rank(L) > gen_rank(g) and not Dome.own[i] and story_ok(arrival) then
            local st = tonumber(L)
            -- APlaytimeGameState::SetGeneratorState(EGeneratorID, EGeneratorState) (2 params, verified: reads back)
            if try_set(key, g, st, function() gs:SetGeneratorState(i, st) end, "generator " .. i .. " state") then
                changed = true
                cur[i] = st                       -- (ours now: reading it back next time is no news)
            end
        end
    end
    Dome.gen = cur
    return changed
end
local function read_dome(gs)
    Dome.t0 = Dome.t0 or now()
    local arrival = now() - Dome.t0 < ARRIVE   -- "right after the load" (the level script may need a read or two)
    local changed = false
    if opt("sync_dome_state") then changed = read_dome_state(gs, arrival) end
    changed = read_generators(gs, arrival) or changed
    Dome.blue_guard(gs)
    if changed and opt("sync_dome_save", false) then
        if P.crumb then P.crumb("ch3: SaveGameProgress") end
        gs:SaveGameProgress(false)                -- APlaytimeGameState::SaveGameProgress(bool ShowUI) - UNTESTED
        log("ch3: game saved after the friend's dome/generator state")
    end
end

-- rides: a friend's ride started ------------------------------------------------------------------------------------
local RIDE_NEAR = 600     -- uu: we "are at" our copy of the ride (on it / at its door) this close
local RIDE_COOLDOWN = 60  -- s: one popup / ride-along per ride (a looping cable car sends one every 30 s)
local RideRecv = {}       -- ride id -> time a friend's start was last handled here
local function ride_news(from, id)
    local o = Objs[id]
    local wht = (o and o.rec and o.rec.what) or "an elevator"
    if not o or o.k ~= "ride" then
        -- not loaded here (another area / part of the area): nothing to do
        return
    end
    local t = now()
    if t < (RideRecv[id] or -math.huge) + RIDE_COOLDOWN then return end
    RideRecv[id] = t
    -- (the normal per-friend popup throttle applies: REVIEW3 L1)
    if opt("sync_rides") then popup_from(from, "started " .. wht .. " - F6 to go along") end
    if not opt("sync_rides_exp", false) or not o.rec.ev then return end
    if o.moving or t < (o.quiet_until or 0) then return end   -- ours runs already / we started it ourselves
    local pawn = Game.pawn
    local me = valid(pawn) and loc_of(pawn)
    local here = o.seen and o.seen.pos
    if not (me and here) or dist(me, here) > RIDE_NEAR then return end
    local a = fresh(o)
    if not a then return end
    o.quiet_until = t + 60                      -- (our ride moving now is no news for the friends)
    local fn = a[(P.nm or tostring)(o.rec.ev)]
    if P.crumb then P.crumb("ch3: ride " .. o.rec.ev) end
    if fn then
        fn(a)                                   -- BP custom event "()" - UNVERIFIED arity
        stats.applied = stats.applied + 1
        log("ch3: friend's ride %s -> %s()", id, o.rec.ev)
    end
end

-- inventory -----------------------------------------------------------------------------------------------------
-- GrabPack upgrades are given by the pawn's own events (they also put the item in the inventory). Exact
-- display names only (a tape called "Tape_Grabpack" fired "Activate Grabpack 2" before).
local UPGRADES = { flarehand = "Activate Flare Hand", rockethand = "Activate Rocket Hand",
    gasmask = "Activate Gas Mask", grabpack2 = "Activate Grabpack 2", grabpack2upgrade = "Activate Grabpack 2" }
-- Grabpack 2 is no inventory item: "Activate Grabpack 2" only adds the game tag Items.Grabpack2 (round-2 test).
-- So when that tag appears here, the entry "I 1 Grabpack2Upgrade" is sent; a friend calls the event only if
-- their game doesn't have the tag yet (APlaytimeGameState::HasGameTag(WorldContext, Tag), verified 2026-11-28).
local GP2_TAG, GP2_ITEM = "Items.Grabpack2", "Grabpack2Upgrade"
local function has_tag(t)          -- true / false, nil = no game state yet
    local gs = game_state()
    if not gs then return nil end
    return gs:HasGameTag(gs, { TagName = FName(t) }) == true
end
local function upgrade_of(name) return UPGRADES[norm(name)] end
local function skip_item(name) local l = name:lower(); return name == "" or l == "none" or l == "wire hand" end
local Inv = { seen = nil, now = nil, t0 = nil, retry = nil }
-- 1.8.7: GrabPack upgrades only once the game has restored its own state (save tags such as Items.Grabpack2 come
-- ~1 s AFTER the first inventory read: a joining friend called "Activate Grabpack 2" a second time and got doubled
-- hands - seen live 2026-12-03, the old "Wire Hand x2" report)
Inv.SETTLE = 6
local Had = {}       -- item name -> most we had (this world)
local Used = {}      -- item name -> count we had before it went down (a used-up key is never given back)
local Upgraded = {}  -- upgrade event already called (this world)
local PawnLoc, PrevLoc = nil, nil
local function inventory()
    local pawn = Game.pawn
    if not valid(pawn) then return nil end
    -- (the component is NAMED "Inventory", but the property is APrototypeCharacter::InventoryComponent -
    -- pawn.Inventory is nil: no item was ever read or given, tested 2026-11-28)
    local inv = try(function() return pawn.InventoryComponent end)
    return valid(inv) and inv or nil
end
local function read_inventory_items(inv)
    local m = {}
    local ok = pcall(function()
        inv.Items:ForEach(function(_, e)
            local s = e:get()
            local n = s.DisplayName:ToString():gsub("[;\r\n]", ",")   -- (";" separates network entries)
            m[n] = (m[n] or 0) + (tonumber(s.Quantity) or 1)
        end)
    end)
    return ok and m or nil
end
-- 1.8.7: the Rocket / Flare Hand lies in a capsule (BP_RocketGun_Capsule_C / BP_FlareGun_Capsule_C: no Item actor,
-- so it never vanished for the friend - user report). Picking it up makes the game destroy the hand and glass
-- components (checked live 2026-12-03: RocketHand + SM_Capsule_A invalid after). Once anyone in the team has that
-- hand (it is in our inventory: picked up here or given by the friend) our capsule is emptied the same way.
Inv.CAPSULES = { "BP_RocketGun_Capsule_C", "BP_FlareGun_Capsule_C" }
Inv.CAPSULE_PARTS = { "RocketHand", "FlareHand", "SM_Capsule_A" }
Inv.cap_done = {}            -- capsule address -> emptied (per world)
Inv.given = {}               -- hand name -> the friend gave it to us (kept over worlds: also after a reload)
function Inv.empty_capsules()
    local t = now()
    if t < (Inv.cap_next or 0) then return end
    Inv.cap_next = t + 2
    if not Inv.now then return end
    for _, cn in ipairs(Inv.CAPSULES) do
        local list = FindAllOf(cn)
        for _, a in ipairs(list or {}) do
            if valid(a) then
                local item = try(function() return a.Item.DisplayName:ToString() end)
                local addr = try(function() return a:GetAddress() end)
                -- only a hand the FRIEND gave us (Inv.given): where WE picked it up, the game already emptied the
                -- capsule - and its hand component lives on (on our GrabPack? valid after the pickup, live test)
                if item and Inv.given[item] and addr and not Inv.cap_done[addr] then
                    Inv.cap_done[addr] = true
                    local n = 0
                    for _, part in ipairs(Inv.CAPSULE_PARTS) do
                        local c = try(function() return a[(P.nm or tostring)(part)] end)
                        if valid(c) then c:K2_DestroyComponent(a); n = n + 1 end   -- K2_DestroyComponent(UObject*): the owner
                    end
                    local box = try(function() return a.Box end)
                    if valid(box) and n > 0 then box:SetCollisionEnabled(0) end    -- (no second pick-up)
                    if n > 0 then log("ch3: capsule %s emptied (%s is in the team)", a:GetFName():ToString(), item) end
                end
            end
        end
    end
    pcall(Inv.take_mask)
end
-- 1.8.8 (sync census): the HSH gas mask (BP_GasMaskPickUp_C, no Item: picked up with the hand magnet) stayed in
-- the world of the friend who got the mask from the team - same as the capsules: emptied once the friend's was given
Inv.MASK_CLS, Inv.MASK_PARTS = "BP_GasMaskPickUp_C", { "SkeletalMesh", "StaticMesh" }
function Inv.take_mask()
    local given = false
    for nm in pairs(Inv.given) do if norm(nm) == "gasmask" then given = true end end
    if not given then return end
    for _, a in ipairs(FindAllOf(Inv.MASK_CLS) or {}) do
        local addr = valid(a) and try(function() return a:GetAddress() end)
        if addr and not Inv.cap_done[addr] then
            Inv.cap_done[addr] = true
            local n = 0
            for _, part in ipairs(Inv.MASK_PARTS) do
                local c = try(function() return a[(P.nm or tostring)(part)] end)
                if valid(c) then c:K2_DestroyComponent(a); n = n + 1 end
            end
            local box = try(function() return a.Box end)
            if valid(box) then box:SetCollisionEnabled(0) end
            log("ch3: gas mask pickup %s emptied (%d parts, the mask is in the team)", a:GetFName():ToString(), n)
        end
    end
end
-- 1.9.8 (key clips 06/08/17/20): the Dome's keys are spawned at runtime (tube under the statue) - no shared id, so the
-- friend's copy never vanished, and one pickup looked "not synced". By state: a key we already had (our inventory
-- or the team's) is never left lying here. Only once it rests (the tube moves it along), never while it spawns.
-- a level-placed key (Counselor's Office vent key, clip 20): its item has the name of the key from the Dome, which the
-- team "had" already (ledger) -> picked up without any news. Now the pickup is told (read_inventory) and whoever
-- loses his copy that way gets the key itself.
Inv.KEY_NAMES = { hshkey = "Home Sweet Home Key", schkey = "School Key", gpzkey = "Gas Production Zone Key",
    officekey = "Counselor's Office Key", skykey = "Sky Dome Key" }
function DoorCls.key_give(o)
    local name = Inv.KEY_NAMES[norm(o.row)]
    local inv = name and inventory()
    if not inv or not Inv.now or (Inv.now[name] or 0) > 0 then return end
    inv:AddToInventory({ DisplayName = FName(name), Quantity = 1 })
    Had[name], Inv.now[name] = 1, 1
    if Inv.seen then Inv.seen[name] = 1 end
    log("ch3: friend's key %s added here too", name)
end
Inv.key_at, Inv.key_gone = {}, {}
table.insert(P.Handlers.unload, function() Inv.key_at, Inv.key_gone = {}, {} end)
function Inv.clear_keys()
    local t = now()
    if Game.map ~= "MP_Dome_Main" or t < (Inv.key_next or 0) or not opt("sync_destroy") then return end
    Inv.key_next = t + 1
    local have
    for n, q in pairs(Had) do
        if q > 0 and n:lower():find("key", 1, true) then have = have or {}; have[norm(n)] = true end
    end
    if not have then return end
    local at = {}
    for _, a in ipairs(FindAllOf("BP_DoorKey_C") or {}) do
        local full = valid(a) and a:GetFullName() or "Default__"
        if not full:find("Default__", 1, true) and not Inv.key_gone[full] then
            local r = norm(a.KeyName:ToString())
            if have[r] or have[norm(Inv.KEY_NAMES[r])] then
                local l, old = loc_of(a), Inv.key_at[full]
                if old and l and dist(old.l, l) < 2 then
                    if t - old.t >= 2 then
                        a:K2_DestroyActor()
                        Inv.key_gone[full] = true                          -- (found until the garbage collection)
                        log("ch3: key %s removed here (the team has it)", r)
                    else at[full] = old end
                else at[full] = { l = l, t = t } end
            end
        end
    end
    Inv.key_at = at
end
local function apply_item(name, qty)
    if skip_item(name) then return true end
    if not Inv.now then return false end              -- inventory not read yet in this world
    local inv = inventory()
    if not inv then return false end
    local have = math.max(Inv.now[name] or 0, Had[name] or 0)
    if qty <= have then return true end
    if (name == GP2_ITEM or upgrade_of(name)) and opt("sync_hands") and (not Inv.t0 or now() - Inv.t0 < Inv.SETTLE) then
        Inv.retry = true
        return false                                  -- (again in a moment)
    end
    if name == GP2_ITEM then
        if not opt("sync_hands") then return true end
        local h = has_tag(GP2_TAG)
        if h == nil then return false end
        if h then Had[name] = qty; return true end    -- (our own Grabpack 2 already)
    end
    local ev = upgrade_of(name)
    if ev then
        if not opt("sync_hands") or Upgraded[name] then return true end
        local pawn = Game.pawn
        local full = try(function() return pawn:GetFullName() end) or ""
        if not full:find("BP_WireCharacter_C", 1, true) then return false end
        local fn = try(function() return pawn[(P.nm or tostring)(ev)] end)
        if not fn then log("ch3: pawn has no %s", ev); return true end
        Upgraded[name] = true
        Inv.given[name] = true
        if P.crumb then P.crumb("ch3: " .. ev) end
        fn(pawn)                                      -- BP_WireCharacter_C "<event>" (no params)
        log("ch3: friend's %s -> %s", name, ev)
    else
        if P.crumb then P.crumb("ch3: add item " .. name) end
        -- UInventoryComponent::AddToInventory(FItemStruct Item): only FName/number fields (UObject fields fail)
        inv:AddToInventory({ DisplayName = FName(name), Quantity = qty - have })
        log("ch3: friend's item %s x%d added", name, qty - have)
    end
    Had[name] = qty
    Inv.now[name] = math.max(Inv.now[name] or 0, qty)
    if Inv.seen then Inv.seen[name] = Inv.now[name] end
    stats.applied = stats.applied + 1
    return true
end
-- which world item did we just pick up? -> "X" entry so the friends remove theirs. A picked-up actor stays
-- "valid" until garbage collection (so "the one that vanished" came too late): instead the item next to the
-- player (where they were at this or the last read) with that row name. (No "any item within reach" fallback
-- any more - REVIEW2 M3: X destroys that actor for every friend, an unrelated item must never be it.)
local function find_pickup(name, t)
    local n = norm(name)
    local best, bd = nil, math.huge
    local function consider(c)
        if Ledger["X " .. c.id] ~= nil or not c.loc then return end     -- (L9: already reported)
        local d = math.min(dist(c.loc, PawnLoc), dist(c.loc, PrevLoc))
        local r = norm(c.row)
        local rowm = r ~= "" and n ~= "" and (r == n or (#n >= 4 and r:find(n, 1, true)) or (#r >= 4 and n:find(r, 1, true)))
        if rowm and d < NEAR and d < bd then best, bd = c, d end
    end
    for _, o in pairs(Objs) do if o.k == "item" and not o.gone then consider(o) end end
    for _, g in ipairs(RecentGone) do if t - g.t < 4 then consider(g) end end
    -- 1.8.4: tapes and keys have a display name ("WELCOME TO PLAYTIME", "Gas Production Zone Key") that matches
    -- no row name - the world copy then never vanished for the friends (bug report). Fallback: the only tape /
    -- key actor right next to us. (Not in Dream One: its tape drives the dream - each player keeps their own.)
    if not best and Game.map ~= "MP_DreamOne_Main" then
        local want = n:find("key", 1, true) and "key" or "vhs_tape"
        local hits = {}
        local function near(c)
            if Ledger["X " .. c.id] ~= nil or not c.loc or not c.id:lower():find(want, 1, true) then return end
            local d = math.min(dist(c.loc, PawnLoc), dist(c.loc, PrevLoc))
            if d < 300 then hits[#hits + 1] = c end
        end
        -- (review: only a tape / key actor that just VANISHED here - one still lying around is never taken)
        for _, g in ipairs(RecentGone) do if t - g.t < 4 then near(g) end end
        if #hits == 1 then best = hits[1] end
    end
    if best then
        send("X " .. best.id, n ~= "" and n or "-")
        local o = Objs[best.id]
        if o then o.gone = true end               -- ours is in the inventory now (never picked twice)
        log("ch3: picked up %s = %s", name, best.id)
    end
end
local function read_inventory(t)
    local inv = inventory()
    if not inv then return end
    -- our Grabpack 2 (a game tag, not an item): told once (the ledger keeps it for late joiners)
    if Ledger["I " .. GP2_ITEM] == nil and opt("sync_hands") and has_tag(GP2_TAG) then
        Had[GP2_ITEM] = 1
        send("I " .. GP2_ITEM, 1)
        log("ch3: we have Grabpack 2 - telling the friends")
    end
    local cur = read_inventory_items(inv)
    if not cur then return end
    Inv.now = cur
    if Inv.retry and Inv.t0 and now() - Inv.t0 >= Inv.SETTLE then
        Inv.retry = nil
        for _, key in ipairs(Order) do
            local name = key:match("^I (.+)$")
            if name and (name == GP2_ITEM or upgrade_of(name)) then apply_item(name, tonumber(Ledger[key]) or 0) end
        end
    end
    pcall(Inv.empty_capsules)
    pcall(Inv.clear_keys)
    if Inv.seen == nil then
        Inv.t0 = now()
        -- first read in this world: what we have is shared too, what the team has comes to us (apply pending)
        Inv.seen = cur
        for name, q in pairs(cur) do
            Had[name] = math.max(Had[name] or 0, q)
            if not skip_item(name) and q > (tonumber(Ledger["I " .. name]) or 0) then send("I " .. name, q) end
        end
        for _, key in ipairs(Order) do
            local name = key:match("^I (.+)$")
            if name then apply_item(name, tonumber(Ledger[key]) or 0) end
        end
        return
    end
    for name, q in pairs(cur) do
        if q > (Inv.seen[name] or 0) then
            Had[name] = math.max(Had[name] or 0, q)
            if not skip_item(name) and q > (tonumber(Ledger["I " .. name]) or 0) then
                send("I " .. name, q)
                find_pickup(name, t)
            elseif name:lower():find("key", 1, true) then find_pickup(name, t)     -- (1.9.8: see DoorCls.key_give)
            end
        end
    end
    for name, q in pairs(Inv.seen) do
        if (cur[name] or 0) < q then Used[name] = math.max(Used[name] or 0, Had[name] or q) end   -- used up
    end
    Inv.seen = cur
end

-- teleport to a friend in ANOTHER area ------------------------------------------------------------------------------
-- Each area is its own world. Standing in a BP_LevelTransitionTrigger_C loads the area in its LevelToLoad (game
-- state and inventory kept - verified 2026-11-28; the console "open" would start it fresh). So F6 with the friend
-- elsewhere moves you into the transition leading to their area (or to the Dome hub on the way); once there the
-- normal teleport to them follows. Nothing loaded within 8 s (a trigger that is still switched off) -> back.
-- (REVIEW2 M4) Only F6 / coop_tp start this (main.lua: the automatic respawn_at_friend teleport never changes
-- area); after the load the area must be the one the transition leads to, else the chain stops; the move back
-- happens only while we are still in the area we left. LevelToLoad = ELevelSpawn = MAPS order (verified in game).
local AreaTp = nil    -- { name, map, from, from_map, expect, t, hops, arrived, at }
-- 1.8.9 (user 2026-12-11: F6 to a friend in the Final put him in the Counselor's Office, then Dome <-> Counselor's
-- Office back and forth, stuck): the areas a route already went through are never taken again (kept 3 min for the
-- same target, also across F6 presses), and the dream / Final areas (DreamOne 3, DreamTwo 9, Final 10) are only
-- reached through the story, never by walking: only a transition straight into them counts.
-- (fields of P: coop_ch3 is at Lua's 200-locals limit)
P.area_route = { map = nil, seen = {}, t = -1e9, story = { [3] = true, [9] = true, [10] = true } }
local function area_tp(name, map, hops)
    local AreaRoute, STORY_ONLY = P.area_route, P.area_route.story
    local gt = P.game_time and P.game_time() or now()
    if AreaTp and not AreaTp.arrived and gt - AreaTp.t < 10 then return true end   -- already on the way
    local cur, want = MAP_IDX[Game.map], MAP_IDX[map]
    local pawn = Game.pawn
    if not (cur and want) or cur == want or not valid(pawn) then return false end
    if AreaRoute.map ~= map or os.clock() - AreaRoute.t > 180 then AreaRoute.map, AreaRoute.seen = map, {} end
    AreaRoute.t = os.clock()
    AreaRoute.seen[cur] = true
    local me = loc_of(pawn)
    local best, bscore, bd, blv = nil, math.huge, math.huge, nil
    for _, a in ipairs(try(function() return FindAllOf("BP_LevelTransitionTrigger_C") end) or {}) do
        if valid(a) then
            local full = try(function() return a:GetFullName() end) or "Default__"
            local lv = not full:find("Default__", 1, true) and tonumber(try(function() return a.LevelToLoad end))
            if lv and lv ~= cur and (lv == want or not (AreaRoute.seen[lv] or STORY_ONLY[want] or STORY_ONLY[lv])) then
                local score = (lv == want and 0) or ((lv == HUB and cur ~= HUB) and 1)
                    or (math.abs(lv - want) < math.abs(cur - want) and 10 + math.abs(lv - want)) or nil
                local l = score and loc_of(a)
                local d = l and dist(l, me) or math.huge
                if l and (score < bscore or (score == bscore and d < bd)) then best, bscore, bd, blv = l, score, d, lv end
            end
        end
    end
    if not best and want == P.fin.LVL and P.fin.go(name) then
        -- 1.9.1: no transition into the Final from here (only the GPZ elevator has one): straight there
        AreaTp = { name = name, map = map, from = nil, from_map = Game.map, expect = M_FIN, t = gt, hops = hops or 0 }
        log("ch3: going to %s in the Final from %s (checkpoint load, own save keeps its checkpoint)", name, tostring(Game.map))
        if P.popup then pcall(P.popup, ("Going to %s's area..."):format(name)) end
        return true
    end
    if not best then
        -- (1.8.9) say why instead of "nobody to teleport to"; we stay where we are
        log("ch3: no way from %s to %s's area %s (by walking)", tostring(Game.map), name, map)
        if P.popup then
            pcall(P.popup, STORY_ONLY[want] and ("%s is in a story-only area - get there through the story (F6 works once you are in the same area)"):format(name)
                or ("Can't get to %s's area from here - walk on, then F6 again"):format(name))
        end
        return true
    end
    if P.crumb then P.crumb("ch3: area teleport") end
    pawn:K2_SetActorLocation({ X = best.X, Y = best.Y, Z = best.Z }, false, POUT(), true)
    pcall(function() pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
    AreaTp = { name = name, map = map, from = me, from_map = Game.map, expect = MAPS[blv + 1], t = gt, hops = hops or 0 }
    if blv == P.fin.LVL then pcall(P.fin.note) end       -- (1.9.1: the copy of the own save + its tags, as in P.fin.go)
    log("ch3: going to %s's area %s through the transition to %s", name, map, tostring(MAPS[blv + 1]))
    if P.popup then pcall(P.popup, ("Going to %s's area..."):format(name)) end
    return true
end
-- 1.9.1 (playtest 2026-12-13: died in the CatNap fight -> respawned in his own save's Intro Tunnels, F6 "story-only
-- area", locked out of the fight and the win). How the game does it (disassembled from the shipped PDB/exe):
--  * APlaytimeGameState::ReloadFromCheckpoint() respawns at GameState.LastCheckpointData { ID, LevelSpawn }: the same level
--    as PlaytimeGameInstance.CurrentLevel -> in place, else OpenLevel(that level). Every new world reads
--    LastCheckpointData / tags / items again from the save. A transition (F6 too) keeps the checkpoint of the own save.
--  * SetCheckpointIdAndMap(ID, Level) only changes that value in memory; SetCheckpointID(ID) and SaveGameProgress WRITE the save.
-- So: while dead in the Final, the checkpoint in memory says "Final" -> the game's own death reload comes back to the
-- arena, and the new world reads the own save's checkpoint again: the save file never gets the Final's checkpoint.
P.fin = { LVL = 10, CP = 35 }     -- ELevelSpawn::FinalEncounter, its trigger's GetCheckpointID() (the property CheckpointID says 2)
function P.fin.arm()
    local gs = game_state()
    if not gs then return nil end
    gs:SetCheckpointIdAndMap(P.fin.CP, P.fin.LVL)     -- (uint8 ID, ELevelSpawn Map; memory only)
    return gs
end
-- dead in the Final with a friend connected: the game's own respawn (some seconds later) loads the Final again
function P.fin.on_dead()
    local F = P.fin
    if F.armed or Game.map ~= M_FIN or not next(P.Net.players) then return end
    if P.crumb then P.crumb("ch3: final respawn") end
    if F.arm() then
        F.armed = true
        log("ch3: died in the Final - the respawn comes back to the Final (own save untouched)")
    end
end
-- once per session, before the first trip into the Final: a copy of the own save (the trip itself keeps its
-- checkpoint, but the items / story tags of the fight end up in it, as after every area change)
function P.fin.backup()
    local F = P.fin
    if F.saved then return end
    F.saved = true
    local dir = os.getenv("LOCALAPPDATA")
    local f = dir and io.open(dir .. "\\Playtime_Chapter3\\Saved\\SaveGames\\Playtime.sav", "rb")
    if not f then log("ch3: own save not found for a backup"); return end
    local d = f:read("*a"); f:close()
    local bak = dir .. "\\Playtime_Chapter3\\Saved\\SaveGames\\Playtime_before_final.bak"
    if d:find("CatnapDefeated", 1, true) then         -- a save from after the fight never replaces an older copy
        local old = io.open(bak, "rb")
        if old then old:close(); return end
    end
    local g = #d > 0 and io.open(bak, "wb")
    if g then g:write(d); g:close(); log("ch3: own save copied to Playtime_before_final.bak (%d bytes)", #d) end
end
-- before any F6 trip into the Final (checkpoint load or transition): the copy + our own story's "after the fight" tags
function P.fin.note()
    pcall(P.fin.backup)
    P.fin.before = P.fin.before or {}                  -- (P.late_tags.clean)
    if TagSeen then for t in pairs(TagSeen) do P.fin.before[t] = true end else P.fin.before = nil end
end
-- F6 to a friend in the Final from an area without a transition into it: the game's own checkpoint reload, with the
-- Final as the checkpoint in memory only. Before that the progress is saved as at every transition (own checkpoint).
function P.fin.go(name)
    local gs = game_state()
    local gi = try(function() return FindFirstOf("PlaytimeGameInstance") end)
    if not gs or not valid(gi) or Game.dead then return false end
    if P.crumb then P.crumb("ch3: to the final") end
    P.fin.note()
    gs:SaveGameProgress(false)                        -- (bool ShowUI) items / tags: the new world reads them from the save
    gi.CurrentLevel = MAP_IDX[Game.map]                -- where we really are (else the game could respawn in place)
    P.fin.arm()
    -- (0 params) -> OpenLevel(MP_FinalEncounter_Main); 1.9.6: at the late point when it runs (main.lua Game.late_load)
    if Game.late_load then Game.late_load(function() if valid(gs) then gs:ReloadFromCheckpoint() end end, "final reload")
    else gs:ReloadFromCheckpoint() end
    return true
end
P.ch3_area_tp = function(name, map) return area_tp(name, map, 0) end
-- 2.0.0 (S3, live 12-22): who follows a friend into Home Sweet Home gets his own wake-up scene there. Teleported during it, its
-- camera flew from the hall through the walls to the friend (whole house open, no hands). main.lua's F6 waits for P.level_prep
-- (15 s at most): not while a scene has the camera, and until it has come back to the player.
function P.level_prep()
    local t = now()
    local scene = try(function()
        local pc = Game.pawn:GetController()
        local vt = pc:GetViewTarget()
        return valid(vt) and vt:GetAddress() ~= Game.pawn:GetAddress()
    end)
    if scene then DoorCls.scene_t = t end
    if t - (DoorCls.scene_t or -100) < 1.5 then return false, 0, "a scene has the camera" end
    return true, 0, ""
end
-- after the area loaded: same map as the friend -> the normal teleport; still another area -> next transition
local function area_tp_tick()
    if not AreaTp then return end
    local gt = P.game_time and P.game_time() or now()
    if not AreaTp.arrived then
        if gt - AreaTp.t < 8 then return end
        local a = AreaTp
        AreaTp = nil
        if Game.map ~= a.from_map then log("ch3: area teleport: in %s now - no move back", tostring(Game.map)); return end
        local pawn = Game.pawn
        if a.from and valid(pawn) then pawn:K2_SetActorLocation({ X = a.from.X, Y = a.from.Y, Z = a.from.Z }, false, POUT(), true) end
        log("ch3: the transition to %s's area did not load - back", a.name)
        if P.popup then pcall(P.popup, ("Can't get to %s's area from here yet"):format(a.name)) end
        return
    end
    if not valid(Game.pawn) then return end
    AreaTp.at = AreaTp.at or gt
    if gt - AreaTp.at < 3 then return end
    local a = AreaTp
    AreaTp = nil
    if Game.map ~= a.expect then
        -- a respawn in place / another load came in between: not where the transition leads - stop here
        log("ch3: area teleport: expected %s, in %s - stopped", tostring(a.expect), tostring(Game.map))
        return
    end
    for id, pl in pairs(P.Net.players) do
        if pl.name == a.name and type(pl.state) == "string" then
            local flags, map = pl.state:match("^%S+ %S+ %S+ %S+ %S+ (%d+) (%S+)")
            if map == Game.map then
                if P.tp_request then P.tp_request(a.name, true) end   -- (same map only: no further area hop)
            elseif map and MAP_IDX[map] and (tonumber(flags) or 0) & 16 == 0 and a.hops < 3 then
                area_tp(a.name, map, a.hops + 1)
            end
            return
        end
    end
end

-- network ---------------------------------------------------------------------------------------------------------
-- "c3" payload: entries "<K> <value> <id>" separated by ";" ("!" in front = catch-up for a late joiner)
Coop.on(EVENT, function(from, payload)
    local s = tostring(payload or "")
    local live = not s:find("^!")
    for e in s:gsub("^!", ""):gmatch("[^;]+") do
        if InTail - InHead + 1 < 4000 then InTail = InTail + 1; Inbox[InTail] = { from = from, e = e, live = live } end
    end
end)

local function handle(kind, val, id, from)   -- true = done, false = try again later
    if kind == "G" then return apply_tag(id, val, from) end
    if kind == "I" then return apply_item(id, tonumber(val) or 0) end
    if kind == "C" then local _, cid = cp_val(val); return apply_cp(id, cid, from) end
    return true
end
local function receive(r)
    if DoorCls.RUN.old(r.from) then return end       -- (a friend who still plays the run before our New Game)
    local kind, val, id = r.e:match("^(%u) (%S+) (.+)$")
    if not kind or #id > 200 then return end
    stats.recv = stats.recv + 1
    local key = kind .. " " .. id
    if kind == "G" then
        if not opt("sync_story") or (val ~= "1" and val ~= "0") then return end
        if val == "0" and tag_map(id) then learn_state(id, "a friend's game removed it") end
        if not wanted_tag(id) then
            if val == "0" then merge(key, val) end    -- (recorded: never granted from an older "1" later)
            return
        end
    elseif kind == "I" then
        if not opt("sync_inventory") or not tonumber(val) then return end
    elseif kind == "C" then
        if not cp_val(val) then return end
    elseif kind == "X" then
        if r.live then XFor[val] = now() end
    elseif kind == "D" then
        -- (applied by read_dome each poll, catch-up too: a late joiner takes the team's story state)
        if id ~= "dome" or not tonumber(val) or not opt("sync_dome_state") then return end
    elseif kind == "E" then
        if not tonumber(id) or tonumber(id) >= GEN_N then return end
        if not opt("sync_generators", false) and val ~= "2" then return end   -- (1.9.7: Rerouted only, see merge)
    elseif kind == "F" then
        -- (applied by read_ls in that area)
        if val ~= "1" or not id:find(":", 1, true) or not opt("sync_levelscript_exp", false) then return end
    elseif kind == "V" then
        if r.live and val == "1" then ride_news(r.from, id) end   -- transient: never in the ledger
        return
    elseif kind == "M" or kind == "L" or kind == "Z" then
        if val ~= "1" and val ~= "0" then return end
    elseif kind == "B" then
        if not val:match("^%d+,%d+$") or not id:find(":", 1, true) then return end
        if not merge(key, val) then return end
        LS.B.pend[key] = stats.recv                     -- (1.9.8: in the order they came)
        if r.live then LS.b_now = true end              -- 1.9.8: at once (tick), not with the next poll (up to 1 s)
        return
    elseif kind == "S" then
        if val:match("^%d+,%S+$") and merge(key, val) then
            DoorCls.ST.next = 0
            if r.live then DoorCls.ST.hold = now() + 1.2 end
        end
        return
    elseif kind == "J" then
        if val == "1" and merge(key, val) then DoorCls.ST.next = 0 end
        return
    elseif not FIELDS[kind] then return end
    if not merge(key, val, r.live) then return end
    if kind == "C" then
        CpLive[key] = r.live or nil
        if not r.live then return end             -- catch-up: recorded (seq), never applied (REVIEW2 M2)
    end
    if r.live then popup_for(r.from, kind, val, id) end
    -- (catch-up entries never feed the destructive fallback: that item may be long gone or another one)
    if kind == "I" and tonumber(val) > 0 and r.live and id ~= GP2_ITEM then RecvItem[norm(id)] = { t = now(), pos = friend_pos(r.from) } end
    local o = Objs[id]
    if kind == "X" then
        if o then destroy_item(o, "friend picked it up") end
        return
    end
    if FIELDS[kind] then
        W_NOT_LIVE = not r.live                         -- (global flag: no new local in this chunk)
        if (kind == "U" or kind == "K") and r.live and now() < DoorCls.ST.hold and o and o.seen and o.toggle then
            DoorCls.ST.after[key] = true; W_NOT_LIVE = nil     -- (1.9.8: first the socket that moves this door, seat_tick)
            return
        end
        if o and o.seen then apply_obj(o, kind) end    -- not loaded yet: done when it is first seen
        W_NOT_LIVE = nil
        -- 1.8.5: a friend's door opens here right away (not on the next read of its slice: up to 1 s later)
        if kind == "U" and r.live and o and o.seen and o.k == "sim" and fresh(o) then
            local cur = read_state(o)                  -- (1.9.8: doors = their real position, not CurUses)
            if cur then retry_uses(o, cur, now()) end
        end
        return
    end
    if not handle(kind, val, id, r.live and r.from or nil) then Pending[#Pending + 1] = key end
end

-- (2.0, coop_bridge: another room without a restart: our solo progress is not for the new room's players)
P.RoomReset = P.RoomReset or {}
table.insert(P.RoomReset, function()
    for k in pairs(Ledger) do Ledger[k] = nil end
    for i = #Order, 1, -1 do Order[i] = nil end
    Outbox, Inbox, Pending, InHead, InTail = {}, {}, {}, 1, 0
end)
-- (ch3 12-24, REAL with 3 windows) menu + New Game in the same session: the old run's batteries, sockets, doors came back at once, for the
-- whole team (the first puzzle was solved before anybody touched it). Every New Game is a run of its own now (as P.Run in Chapter 2): what we
-- remember is dropped; who presses New Game while a friend already plays a newer run joins that one and gets his whole state.
-- wire: "c3run <n>-<name>-<x>" which run I play ("0" = the session's first), "c3want 1" send me your state
DoorCls.RUN = { id = "0", peers = {}, ask = {}, loads = 0, next = 0 }
function DoorCls.RUN.num(r) return tonumber(tostring(r or ""):match("^(%d+)")) or 0 end
function DoorCls.RUN.before(a, b) local x, y = DoorCls.RUN.num(a), DoorCls.RUN.num(b); if x ~= y then return x < y end return a < b end
function DoorCls.RUN.tell(id) if id then Coop.send_to(id, "c3run", DoorCls.RUN.id) else Coop.send_event("c3run", DoorCls.RUN.id) end end
function DoorCls.RUN.old(id) local r = DoorCls.RUN.peers[id]; return r ~= nil and DoorCls.RUN.num(r) < DoorCls.RUN.num(DoorCls.RUN.id) end
function DoorCls.RUN.forget()
    local n = #Order
    for k in pairs(Ledger) do Ledger[k] = nil end
    for i = #Order, 1, -1 do Order[i] = nil end
    Outbox, Inbox, Pending, InHead, InTail = {}, {}, {}, 1, 0
    CpLive, Visited, Used, Had, RecvItem, Inv.given, LS.B.once = {}, {}, {}, {}, {}, {}, nil
    return n
end
function DoorCls.RUN.join(run, why)                  -- we play that run now: every friend in it sends all he knows, one after the other
    local R, ids = DoorCls.RUN, {}
    R.id = run
    for id, r in pairs(R.peers) do if r == run and P.Net.players[id] then ids[#ids + 1] = id end end
    table.sort(ids)
    for i, id in ipairs(ids) do R.ask[id] = now() + 1 + 3 * (i - 1) end
    log("ch3: %s: we play run %s of %d friend(s) now", why, run, #ids)
    R.tell()
end
function DoorCls.RUN.spawn()                         -- first tick after a load; false = not known yet
    local R, best = DoorCls.RUN, nil
    if not tostring(Game.map):find("^MP_") then return true end          -- (the menu: no spawn, the loads go on counting)
    -- New Game: through the menu (2 loads; a death = 1) and the opening scene plays (it does from the first tick on, LIVE 12-24; after a
    -- death, F6 or Continue none does. The scene's story tag is no sign: it is there in all of these)
    local loads, played, fresh = R.loads, R.played, false
    if Game.map == M_INTRO and loads >= 2 then
        local t = now()
        R.wait = R.wait or t
        if t < (R.look or 0) then return false end
        R.look = t + 0.25
        for _, a in ipairs(FindAllOf("LevelSequenceActor") or {}) do
            local sp = valid(a) and a.SequencePlayer
            if valid(sp) and sp:IsPlaying() then fresh = true end
        end
        local gs = fresh and game_state()
        if (not fresh or not gs) and t - R.wait < 2 then return false end
        if gs and (tonumber(try(function() return gs:GetCheckpointID() end)) or 0) > 1 then fresh = false end
        log("ch3: Intro through the menu: %s", fresh and "New Game" or "Continue")
    end
    R.due, R.wait, R.look, R.loads, R.played = nil, nil, nil, 0, true
    for id, r in pairs(R.peers) do if P.Net.players[id] and (not best or R.num(r) > R.num(best) or (R.num(r) == R.num(best) and r < best)) then best = r end end
    if not played then                               -- (the session's first world: the friends' run, their state came with the join)
        if best and R.before(R.id, best) then R.id = best end
        R.fresh_t = fresh and now() or nil
        R.tell()
    elseif fresh then
        R.fresh_t = now()
        log("ch3: New Game: %d remembered changes of the old run forgotten", R.forget())
        if best and R.num(best) > R.num(R.id) then R.join(best, "New Game")
        else
            R.id = ("%d-%s-%d"):format(math.max(R.num(R.id), R.num(best)) + 1, tostring(P.Config.name):gsub("[^%w]", ""):sub(1, 12), os.time() % 1000000)
            log("ch3: new run %s", R.id)
            R.tell()
        end
    end
    return true
end
function DoorCls.RUN.tick()
    local R, t = DoorCls.RUN, now()
    if t < R.next then return end
    R.next = t + 1
    for id, at in pairs(R.ask) do if t >= at then R.ask[id] = nil; Coop.send_to(id, "c3want", "1") end end
    -- together again (same area; in the Intro next to each other, away from the start; 8 s: who rejoins says "0" at first): one run again, the
    -- one more of us play; as many here as there: the older one (she started over alone and went back to him)
    local near, count = nil, { [R.id] = 1 }
    for id, r in pairs(R.peers) do
        local pl = P.Net.players[id]
        if pl and pl.state_time and P.game_time() - pl.state_time < 3 then count[r] = (count[r] or 0) + 1 end      -- (in the menu: does not count)
    end
    for id, r in pairs(R.peers) do
        local x, y, z, map = tostring((P.Net.players[id] or {}).state):match("^(%S+) (%S+) (%S+) %S+ %S+ %d+ (%S+)")
        if r ~= R.id and count[r] and (count[r] > count[R.id] or (count[r] == count[R.id] and R.before(r, R.id))) and map == Game.map and PawnLoc
            and (map ~= M_INTRO or (dist(PawnLoc, { X = -50992, Y = 269, Z = 12133 }) > 1500
            and dist(PawnLoc, { X = tonumber(x) or 0, Y = tonumber(y) or 0, Z = tonumber(z) or 0 }) < 2000)) then near = r end
    end
    if not near then R.near_t = nil; return end
    R.near_t = R.near_t or t
    if t - R.near_t >= 8 then R.near_t = nil; R.join(near, "together again") end
end
Coop.on("c3run", function(from, r)
    r = tostring(r or ""):match("^%d[%w%-]*$")
    if not r or #r > 40 then return end
    local R = DoorCls.RUN
    R.peers[from] = r
    -- (all pressed New Game at about the same time: one run)
    if R.fresh_t and now() - R.fresh_t < 120 and r ~= R.id and (R.num(r) > R.num(R.id) or (R.num(r) == R.num(R.id) and r < R.id)) then
        R.forget(); R.join(r, "started together")
    end
end)
Coop.on("c3want", function(from)
    if P.Net.players[from] then log("ch3: %s plays our run from the start now", friend_name(from)); DoorCls.send_all(from) end
end)
table.insert(P.RoomReset, function() local R = DoorCls.RUN; R.id, R.peers, R.ask, R.fresh_t = "0", {}, {}, nil end)
table.insert(P.Handlers.leave, function(id) DoorCls.RUN.peers[id], DoorCls.RUN.ask[id] = nil, nil end)
table.insert(P.Handlers.unload, function() DoorCls.RUN.loads, DoorCls.RUN.due = DoorCls.RUN.loads + 1, true end)
-- a friend joins: tell them everything that happened so far (in order)
function DoorCls.send_all(id)
    local batch = {}
    for _, key in ipairs(Order) do if Coop.news(P.c3_at[key]) then batch[#batch + 1] = entry_of(key) end end      -- (modreview 12-23: back after a broken connection: not our old lever / door / pole values)
    Coop.send_list(id, EVENT, "!", batch, 1, #batch, BATCH)
    if #batch > 0 then log("ch3: sent %d world changes to player %d", #batch, id) end
end
table.insert(P.Handlers.join, function(id) DoorCls.RUN.tell(id); DoorCls.send_all(id) end)

-- reading ----------------------------------------------------------------------------------------------------------
local function read_one(id, t)
    local o = Objs[id]
    if not o or not KEYS_OF[o.k] then return end
    if not fresh(o) then Objs[id] = nil; return end
    local cur = read_state(o)
    if not cur then return end
    if not o.seen then
        -- first time we see it (streamed in / reloaded): bring it to the shared state
        o.seen = cur
        if DoorCls.NR.k[o.k] then o.loc, o.seen_t = o.loc or loc_of(o.a), t end     -- (1.9.8: near_tick)
        for _, kind in ipairs(KEYS_OF[o.k]) do apply_obj(o, kind, true) end
    else
        detect(o, cur)
        o.seen = cur
        -- a lockdown door that waited for the level script (first sight still: nothing else happened to it)
        if o.lock_wait then apply_obj(o, "M", o.lock_wait == "first") end
    end
    if o.k == "sim" and o.k_check and t >= o.k_check then
        o.k_check = nil
        if cur.lk and Ledger["K " .. o.id] == "1" and (o.k_tries or 0) < 3 then
            o.done.K = nil
            log("ch3: %s locked again by the game - unlocking once more", o.id)
            apply_obj(o, "K")
        end
    end
    if o.k == "pole" and o.o_goal then DoorCls.pole_step(o, cur, t) end
    if o.k == "sim" then retry_uses(o, cur, t)
    elseif o.k == "mov" and o.retry_at and t >= o.retry_at then
        -- applied 3 s ago: still closed -> the recipe's fallback once (Lockdown: SetObjectState(1), verified)
        o.retry_at = nil
        if not cur.op and o.rec.fallback and Ledger["M " .. o.id] == "1" then
            local a = fresh(o)
            if a then
                if P.crumb then P.crumb("ch3: fallback " .. o.id) end
                o.rec.fallback(a)
                log("ch3: %s still closed - fallback applied", o.id)
            end
        end
    end
end
-- one slice of the objects (every object is read once per POLL)
local function read_slice(t)
    if not Slice.list or Slice.i >= #Slice.list then
        if t - Slice.t0 < Slice.pass_min then return end
        if Slice.list and #Slice.list > 0 then stats.pass, stats.pass_n = t - Slice.t0, #Slice.list end   -- (1.9.8: how long a round takes)
        Slice.t0 = t
        local l = {}
        for id, o in pairs(Objs) do if KEYS_OF[o.k] then l[#l + 1] = id end end
        Slice.list, Slice.i, Acts = l, 0, 0
    end
    -- a quarter of the objects, but at most OBJ_PER_SLICE and SLICE_BUDGET s (each read is a StaticFindObject +
    -- address check + a few properties): in a big area one pass just takes longer than POLL (REVIEW2 M7)
    local n = OBJ_PER_SLICE
    local c0 = os.clock()
    for _ = 1, n do
        Slice.i = Slice.i + 1
        local id = Slice.list[Slice.i]
        if not id then break end
        read_one(id, t)
        if os.clock() - c0 > SLICE_BUDGET then break end
    end
end

-- 1.9.8 (sleep 12-19: "opened a door" seconds late): what WE do here is found by reading the objects one after another,
-- a round through a big area takes seconds -> the doors, levers, scanners around us are read every 0.1 s on top
DoorCls.NR = { on = true, next = 0, list_t = 0, list = {}, R = 1500, MAX = 30, k = { sim = true, lever = true, scan = true, mov = true } }
function DoorCls.near_tick()
    local N, t = DoorCls.NR, now()
    if not N.on or t < N.next then return end
    N.next = t + 0.1
    if t >= N.list_t then
        N.list_t, N.list = t + 0.5, {}
        local me = valid(Game.pawn) and loc_of(Game.pawn)
        if not me then return end
        for id, o in pairs(Objs) do
            local d = o.seen and o.loc and N.k[o.k] and t - (o.seen_t or t) > 4 and dist(o.loc, me)   -- (not while the load still restores it)
            if d and d < N.R then N.list[#N.list + 1] = { id, d } end
        end
        table.sort(N.list, function(a, b) return a[2] < b[2] end)
    end
    for i = 1, math.min(#N.list, N.MAX) do read_one(N.list[i][1], t) end
    if stats.urgent then stats.urgent = nil; flush() end
end
local function poll(t)
    local pawn = Game.pawn
    local l = valid(pawn) and loc_of(pawn)
    if l then PrevLoc, PawnLoc = PawnLoc or l, l end
    local gs = game_state()
    if gs then
        if P.crumb then P.crumb("ch3: game state") end
        if opt("sync_story") then read_tags(gs, t) end
        if opt("share_checkpoints") then read_cp(gs) end
        if P.crumb then P.crumb("ch3: level script") end
        read_ls()                                 -- (before the dome: it says whether the Dome's scene runs)
        if P.crumb then P.crumb("ch3: dome") end
        read_dome(gs)
    end
    if opt("sync_inventory") then
        if P.crumb then P.crumb("ch3: inventory") end
        read_inventory(t)
    end
    if #Pending > 0 then
        local still_p = {}
        for _, key in ipairs(Pending) do
            local v = Ledger[key]
            if v ~= nil and not handle(key:sub(1, 1), v, key:sub(3)) then still_p[#still_p + 1] = key end
        end
        Pending = still_p
    end
    stats.pending = #Pending
    local keep = {}
    for _, g in ipairs(RecentGone) do if t - g.t < 4 then keep[#keep + 1] = g end end
    RecentGone = keep
    if next(RecvItem) then item_fallback(t) end
    pcall(area_tp_tick)
    flush()
end

local timer_poll, timer_scan, timer_obj = 0, 0, 0
table.insert(P.Handlers.tick, function(dt, have)
    if Game.loading then return end
    if not have then                                                   -- 1.8.8: in a grab turret (no walking pawn)
        if opt("sync_activations") and not Game.dead then pcall(DoorCls.gt_send) end
        return
    end
    if P.quiet and P.quiet() then return end
    if DoorCls.RUN.due and not DoorCls.RUN.spawn() then return end
    DoorCls.RUN.tick()
    local n = 0
    while InHead <= InTail and n < INBOX_PER_TICK do
        local r = Inbox[InHead]
        Inbox[InHead], InHead = nil, InHead + 1
        receive(r)
        n = n + 1
    end
    if InHead > InTail and InTail > 0 then InHead, InTail = 1, 0 end   -- empty: the indices start over
    if Game.dead then pcall(P.fin.on_dead); return end                  -- 1.9.1: respawn in the Final, not in the own save
    if P.fin.armed then P.fin.armed = nil end
    if opt("sync_activations") then pcall(DoorCls.seat_tick); pcall(DoorCls.near_tick); pcall(DoorCls.bat_tick, dt); pcall(DoorCls.turret_tick, dt); pcall(DoorCls.scan_in_tick); pcall(DoorCls.phone_tick); pcall(DoorCls.cs_tick); pcall(LS.b_hook_step); pcall(DoorCls.slide_in_tick, dt); pcall(DoorCls.slide_tick); pcall(DoorCls.aim_tick); pcall(DoorCls.hold_tick); pcall(DoorCls.ghost_tick, dt); pcall(DoorCls.ride_tick) end   -- 1.8.5: batteries / pole aim of friends
    dt = dt or 0
    timer_scan, timer_poll, timer_obj = timer_scan + dt, timer_poll + dt, timer_obj + dt
    local step = ScanFast > 0 and SCAN_FAST or SCAN_STEP
    -- 1.8.7: whatever is waiting goes out at the next frame (level script events, hooks), not at the next read
    if #Outbox > 0 and now() - (stats.flushed or 0) >= 0.05 then stats.flushed = now(); flush() end
    if timer_scan < step and timer_poll < POLL and timer_obj < Slice.step and not LS.b_now then return end
    -- world changed under us (respawn / area load): caches are cleared by the unload handler, start over
    if Game.world_check and not Game.world_check() then timer_scan, timer_poll, timer_obj = 0, 0, 0; return end
    if timer_scan >= step then timer_scan = 0; ScanFast = math.max(0, ScanFast - 1); scan_step() end
    if timer_obj >= Slice.step then
        timer_obj = 0
        if opt("sync_activations") then
            if P.crumb then P.crumb("ch3: objects") end
            read_slice(now())
            if stats.urgent then stats.urgent = nil; flush() end   -- 1.8.5: a door opened here goes out at once
        end
    end
    if timer_poll >= POLL then timer_poll, LS.b_now = 0, nil; poll(now())
    elseif LS.b_now then LS.b_now = nil; read_ls() end
end)

-- level loaded / respawned (in place or by a reload) / unloading: every object is new again (it gets the shared
-- state when it's seen), story tags / inventory / checkpoint are read afresh and the friends' progress is
-- applied again (the game may have reset what came from them to the checkpoint's save)
local function reset_world()
    Objs, NameAt, ShortAt, Counts, RecentGone, PathOf = {}, {}, {}, {}, {}, {}
    DoorCls.SP = { by_addr = {}, used = {} }                           -- 1.8.8: spawn-spot battery ids
    KINDS.partial = nil
    Slice.list, Slice.i = nil, 0
    ScanFast = 30             -- ~two rounds of what an area has (switched-off / other-area kinds cost no step)
    GS.path, GS.addr, GS.next = nil, nil, 0
    TagSeen, TagNew, Inv.seen, Inv.now, Inv.t0, Inv.retry, Inv.cap_done = nil, {}, nil, nil, nil, nil, {}
    if CP.map then CP.prev = { map = CP.map, id = CP.id } end
    CP.map, CP.id = nil, nil
    Upgraded = {}
    LS.path, LS.addr, LS.next, LS.fails, LS.seen, LS.done, LS.busy, LS.scan_pending = nil, nil, 0, 0, nil, {}, nil, nil
    LS.busy_why, LS.lock = nil, nil
    Dome.gen, Dome.tries, Dome.told, Dome.t0, Dome.own, Dome.logged = nil, {}, nil, nil, {}, false
    Lock.closed, Lock.at = {}, 0
    Had = {}
    for name, q in pairs(Used) do Had[name] = q end   -- (the first read adds what we really have)
    PawnLoc, PrevLoc = nil, nil
    if AreaTp then AreaTp.arrived = true end
    -- 1.8.5 (review): a reloaded level script = fresh puzzle state -> the team's events again; lasers / pole power
    -- by address belonged to the old actors
    LS.B.done, LS.B.pend, LS.B.world = {}, {}, nil
    DoorCls.ST.quiet, DoorCls.ST.wait, DoorCls.ST.after, DoorCls.ST.cage, DoorCls.ST.keep, DoorCls.ST.hold, LS.b_now = {}, {}, {}, {}, {}, 0, nil
    DoorCls.aim.shown, DoorCls.pole_pw = {}, {}
end
table.insert(P.Handlers.restart, reset_world)
table.insert(P.Handlers.unload, reset_world)

-- developer exec: P.CH3.dump(); P.CH3.reset() (coop_extra calls it after an in-place respawn)
-- moving platforms (1.8.2) ----------------------------------------------------------------------------------------
-- The Intro pistons loop on their own timeline in every world, so in two games they are out of step: a friend
-- standing on one floated in the air (or stood inside it) in your game. While we stand on one, our state carries
-- " B=<level:actor>,<height above it>" and the friend's game puts our figure that high above ITS piston
-- (main.lua update_puppets via P.base_z). Only the height: the pistons only move up and down (both classes move
-- their StaticMesh component - verified 2026-12-01, the player's BasedMovement base is that component).
-- 1.8.5: a battery we carry is shown to the friends: " BT=x,y,z,pitch,yaw,roll,<id>" in our state line (20 Hz);
-- their game moves ITS copy of that battery along (batteries lying around have no physics - checked live)
-- 1.8.8 (playtest A1: dragged things arrived at ~5 fps): every object that moves because of us is tracked and its
-- transform goes out with each state line (20 Hz) while it moves - several at once (" BT=..." per object), nothing
-- while it stands still. Found by: our own GrabPack hands (AWiredHand::GetCarryingObject / GetGrabbedPrimitiveComponent,
-- no params - PDB: exact, also a dresser dragged from far away), and every 0.25 s the old scan (attached to a hand /
-- moving right next to us). The friends interpolate it every frame (bat_tick).
DoorCls.LV = { live = {}, scan_next = 0, idx = nil, idx_t = -1, MAX = 4, pawn = nil, NEAR = 6 }
function DoorCls.addr_index()
    local L, t = DoorCls.LV, now()
    if L.idx and t < L.idx_t then return L.idx end
    local m = {}
    for id, o in pairs(Objs) do if o.k == "batt" and o.addr then m[o.addr] = id end end
    L.idx, L.idx_t = m, t + 1
    return m
end
-- 1.9.1 (user 12-14): the blue battery (BP_PickUpBattery_Intense_C) is spawned at runtime in ONE player's game, the
-- friends have no such object: they saw an empty hand. The last one we carried goes out as " XB=x,y,z,yaw,<held 0/1>";
-- coop_fig3 draws a look-only copy in the figure's hand / where it lies.
-- Found by the battery's own IsAttachedToHand() (the hands' GetCarryingObject / GetGrabbedPrimitiveComponent stay empty
-- for it, LIVE 12-14). FindAllOf costs ~15 ms here -> only asked 4 times after one of our hands went
-- out / took something (coop_fig3 F.hand_out), then only the battery found is asked.
DoorCls.XB = { n = 0, WHEN = { 0.3, 1, 2, 4 } }
function DoorCls.blue_token()
    local X, t = DoorCls.XB, now()
    if Game.loading then return "" end
    if X.map ~= Game.map then X.map, X.path, X.held, X.t0 = Game.map, nil, nil, nil end
    if P.Fig3 and P.Fig3.hand_out then if not X.t0 then X.t0, X.n = t, 0 end else X.t0 = nil end
    local a = X.path and try(StaticFindObject, X.path)
    if X.path and not (valid(a) and a:GetAddress() == X.addr) then X.path, X.held, a = nil, nil, nil end
    if X.t0 and not X.held and X.WHEN[X.n + 1] and t - X.t0 >= X.WHEN[X.n + 1] then
        X.n = X.n + 1
        for _, b in ipairs(FindAllOf("BP_PickUpBattery_Intense_C") or {}) do
            if valid(b) and b:IsAttachedToHand() == true then
                local ad = b:GetAddress()
                if not X.path or ad ~= X.addr then log("ch3: blue battery in our hand - shown to the friends") end
                X.path, X.addr, X.held, a = b:GetFullName():match("^%S+ (.+)$"), ad, true, b
                break
            end
        end
    end
    if not X.path then return "" end
    X.held = a:IsAttachedToHand() == true
    local l, r = a:K2_GetActorLocation(), ROTIN(a:K2_GetActorRotation())
    if X.held then P.CH3.bat_at = { X = l.X, Y = l.Y, Z = l.Z, t = t } end
    -- (1.9.2, Noku 12-14: after the fight BOTH games have one, spawned at the same place = the same spawn_id, and it is
    -- already moved along by " BT=" - the copy was a second one on top. The id goes out too: a friend who has that
    -- object himself draws no copy.)
    return (" XB=%.0f,%.0f,%.0f,%.0f,%d,%s"):format(l.X, l.Y, l.Z, r.Yaw, X.held and 1 or 0, DoorCls.addr_index()[X.addr] or "-")
end
function DoorCls.hand_held()
    local out = {}
    local F = P.Fig3
    local list = F and F.HS and F.HS.list
    if not list or DoorCls.LV.hands_off then return out end
    local idx = DoorCls.addr_index()
    for _, e in ipairs(list) do
        local h = try(StaticFindObject, e.path)
        if valid(h) and try(function() return h:GetAddress() end) == e.addr then
            local c = h:GetCarryingObject()
            if valid(c) then
                local ad = c:GetAddress()
                local id = idx[ad]
                if id then out[id] = "attached" end
            end
            local g = h:GetGrabbedPrimitiveComponent()
            local ow = valid(g) and g:GetOwner()
            if valid(ow) then local ad = ow:GetAddress(); local id = idx[ad]; if id then out[id] = out[id] or "grabbed" end end
        end
    end
    return out
end
-- 1.9.1 (playtest 12-13): the 5 batteries of the Final are kept equal by coop_boss3 (NB: who moved each one last and
-- where it is now - hand, socket, floor). "mine" / "theirs" / "none" for such a battery while every friend there has it
-- too; nil = any other object, or a friend with an older version (then Y + BT alone, as before). With NB only the BT
-- motion of the owner is used here: Y lost batteries (a Y with the same place as before was "no news" -> friend's
-- battery put back into the same socket fell out here: BP_PickUpBattery_C_0, steam socket 0, 17:40:00)
function DoorCls.nb(id)
    if Game.map ~= M_FIN then return nil end
    local CN = P.Boss3 and P.Boss3.CN
    return CN and CN.nb_of and CN.nb_of(id) or nil
end
function DoorCls.live_out()
    local L, t = DoorCls.LV, now()
    local c0 = os.clock()
    -- (our hands: every state line while something moves, else 5x a second - a new carry starts within 0.2 s)
    local ok, held = true, {}
    -- (review 2026-12-07 perf: 10 Hz while something moves - a live entry lasts 0.6 s, so 0.1 s keeps it; the hand
    -- lookup measured up to 4 ms per call)
    if t >= (L.hand_next or 0) then
        L.hand_next = t + (next(L.live) and 0.1 or 0.2)
        ok, held = pcall(DoorCls.hand_held)
        if not ok then L.hands_off = true; log("ch3: hand carry lookup off: %s", tostring(held)); held = {} end
    end
    L.prof_h, L.prof_s, L.prof_n = os.clock() - c0, 0, 0
    for id, how in pairs(held) do
        local e = L.live[id] or {}
        e.held, e.until_t = how, t + 0.6
        L.live[id] = e
    end
    if t >= L.scan_next then
        L.scan_next = t + 0.25
        L.pawn = valid(Game.pawn) and loc_of(Game.pawn) or nil
    end
    -- review 2026-12-07 (perf): each near object is still checked every 0.25 s, but spread over the state lines
    -- (at most NEAR per line) - all at once was a 2-3 ms burst every 0.25 s in HSH ("slow: ch3 carry tracking")
    do
        local c1, cap = os.clock(), L.NEAR or 6
        for id, o in pairs(Objs) do
            if cap <= 0 or os.clock() - c1 > 0.004 then break end   -- 1.9.1: the first StaticFindObject of a path costs 5-25 ms
            -- (only what was last seen near us: no UE calls for the 50+ blocks elsewhere in the area - ~3 ms before)
            local p0 = o.seen and o.seen.pos
            if o.k == "batt" and t >= (o.lv_next or 0) and not L.live[id] and L.pawn and (not p0 or dist(p0, L.pawn) < 700) then
                o.lv_next = t + 0.25
                cap = cap - 1
                local a = fresh(o)
                local c = a and DoorCls.carried(o, a)
                L.prof_n = L.prof_n + 1
                if c then L.live[id] = { held = c, until_t = t + 0.6 } end
            end
        end
        L.prof_s = os.clock() - c1
    end
    local out, n = "", 0
    for id, e in pairs(L.live) do
        local o = Objs[id]
        local a = o and o.k == "batt" and t >= (o.bt_until or 0) and DoorCls.nb(id) ~= "theirs" and fresh(o)
        if not a then L.live[id] = nil
        else
            local l, r = a:K2_GetActorLocation(), ROTIN(a:K2_GetActorRotation())
            local moved = not e.last or dist(l, e.last) > 0.5 or math.abs(DoorCls.adiff(r.Yaw, e.r[2])) > 0.3
                or math.abs(DoorCls.adiff(r.Pitch, e.r[1])) > 0.3 or math.abs(DoorCls.adiff(r.Roll, e.r[3])) > 0.3
            if held[id] then o.carry_until = t + 0.6 end
            if moved or held[id] then o.touched = t end
            if moved then e.until_t = math.max(e.until_t, t + 0.6) end
            if t > e.until_t then L.live[id] = nil
            -- 1.9.0: held still = a sample 4x a second anyway (no samples for 1.5 s let the friends' copy drop out
            -- of our figure's hand and jump back when we moved again - user 2026-12-11)
            elseif (moved or (e.held and t >= (e.ka or 0))) and n < L.MAX then
                e.ka = t + 0.25
                n = n + 1
                e.last, e.r = { X = l.X, Y = l.Y, Z = l.Z }, { r.Pitch, r.Yaw, r.Roll }
                out = out .. (" BT=%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%s"):format(l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, id)
            end
            if e.held then
                P.CH3.bat_at = { X = l.X, Y = l.Y, Z = l.Z, t = t }   -- 1.8.7: for the figure (coop_fig3 "LB=1")
            end
        end
    end
    return out
end
table.insert(P.Handlers.state, function()
    local out = ""
    local c0 = os.clock()
    local ok, r = pcall(DoorCls.live_out)
    if ok and r then out = r end
    local okb, xb = pcall(DoorCls.blue_token)
    if okb then out = out .. xb end
    local ms = (os.clock() - c0) * 1000
    if ms > 2 and now() >= (DoorCls.LV.slow_log or 0) then DoorCls.LV.slow_log = now() + 10; local L = DoorCls.LV
        log("slow: ch3 carry tracking %.1f ms (hands %.1f, scan %.1f ms / %d near, %d live)", ms, (L.prof_h or 0) * 1000,
            (L.prof_s or 0) * 1000, L.prof_n or 0, (function() local n = 0 for _ in pairs(L.live) do n = n + 1 end return n end)()) end
    return out
end)
-- is this battery / carryable in OUR hand? IsAttachedToHand() read false in one live hold test (2026-12-02), so
-- also: attached to a hand actor, or moving right next to us (nobody else moves our copy - the friend's copy only
-- moves while THEY carry it: o.bt_until). Sets o.carry_until for the rest/release logic (read_one).
-- 1.9.1 (LIVE race test): when the hand loses a battery because our copy was moved away, the game's IsAttachedToHand()
-- stays true for good (a native byte, not resettable). So a battery only counts as held when a hand really has it.
function DoorCls.bat_held(a)
    if a:IsAttachedToHand() ~= true then return false end
    if not a:GetFullName():find("PickUpBattery", 1, true) then return true end
    local C, t = DoorCls.hd_c, now()
    if not C or t >= C.t then
        C = { t = t + 2, h = {} }
        for _, h in ipairs(FindAllOf("WiredHand") or {}) do
            if valid(h) and not h:GetFullName():find("Default__", 1, true) then C.h[#C.h + 1] = h end
        end
        DoorCls.hd_c = C
    end
    local ad, any = a:GetAddress(), false
    for _, h in ipairs(C.h) do
        if valid(h) then
            any = true
            local c = h:GetCarryingObject()
            if valid(c) and c:GetAddress() == ad then return true end
            local g = h:GetGrabbedMagnetComponent()
            local go = valid(g) and g:GetOwner()
            if valid(go) and go:GetAddress() == ad then return true end
        end
    end
    return not any
end
function DoorCls.carried(o, a)
    local t = now()
    local l = a:K2_GetActorLocation()
    local prev = o.bt_prev
    o.bt_prev = l and { X = l.X, Y = l.Y, Z = l.Z }
    local held = DoorCls.bat_held(a)
    if not held then
        local par = a:GetAttachParentActor()                       -- AActor::GetAttachParentActor() (no params)
        held = valid(par) and par:GetFName():ToString():find("Hand", 1, true) ~= nil
    end
    local attached = held
    if not held and l and prev and t >= (o.bt_until or 0) and t - (o.y_applied or -100) > 1.5
       and (DoorCls.LV.pawn or PawnLoc) and dist(l, DoorCls.LV.pawn or PawnLoc) < 350 then
        held = dist(l, prev) > 2 and t < (o.carry_until or 0) + 0.6 or dist(l, prev) > 6
    end
    if held then o.carry_until = t + 0.6 end
    return held and (attached and "attached" or "moving") or false
end
-- 1.8.5: the aim laser of a power pole a friend turns: while their hand is on its handles their state line has
-- " PA=<pole id>"; our copy of that pole shows its laser (LaserSplineMesh is hidden in game - SetHiddenInGame(false,
-- true) + UpdateLaser(), checked live 2026-12-02) and hides it again when they let go
table.insert(P.Handlers.state, function()
    local C = DoorCls.pa_cache                          -- (5 Hz is enough to show / hide a laser - review: cost)
    if C and now() < C.t then return C.v end
    local out = ""
    pcall(function()
        for id, o in pairs(Objs) do
            if o.k == "pole" then
                local a = fresh(o)
                if a and a:IsAnyHandAttachedToHandles() then out = " PA=" .. id; return end
            end
        end
    end)
    DoorCls.pa_cache = { t = now() + 0.2, v = out }
    return out
end)
-- 1.8.5: grab turrets. The player possessing one sends " GT=<yaw>,<pitch>,<id>" (its YawMesh / PitchMesh) and, while
-- its hand (TempGun:GetHand(), AWireGunPrototype - PDB) is out, that hand as " L=x,y,z" (drawn like a player's hand)
table.insert(P.Handlers.state, function()
    if now() < (DoorCls.gt_none or 0) then return "" end    -- (not in a turret: look again in 0.5 s)
    local out = ""
    pcall(function()
        local pc = Game.pc
        local pca = valid(pc) and pc:GetAddress()
        if not pca then return end
        for id, o in pairs(Objs) do
            if o.k == "turret" then
                local a = fresh(o)
                local ctl = a and a.Controller
                if valid(ctl) and ctl:GetAddress() == pca then
                    local y, pm = a.YawMesh, a.PitchMesh
                    if valid(y) and valid(pm) then
                        out = (" GT=%.0f,%.0f,%s"):format(ROTIN(y:K2_GetComponentRotation()).Yaw, ROTIN(pm:K2_GetComponentRotation()).Pitch, id)
                    end
                    local g = a.TempGun
                    local h = valid(g) and g:GetHand()
                    local pv = a.LaunchPivot
                    if valid(h) and valid(pv) then
                        local l, q = h:K2_GetActorLocation(), pv:K2_GetComponentLocation()
                        if dist(l, q) > 80 then out = out .. (" L=%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) end
                    end
                    return
                end
            end
        end
    end)
    if out == "" then DoorCls.gt_none = now() + 0.5 end
    return out
end)
-- 1.8.8 (B6): a player sitting in a grab turret sent NOTHING - main.lua's refresh_player() only counts a pawn with
-- CharacterMovement in CH3 (EXPERIMENTAL), the turret is a plain Pawn -> no state line (no GT, no L) for as long as
-- someone sat in it, so the friend's turret never turned and its hand never flew. Now: our module tick still runs
-- (have = false) -> DoorCls.gt_send sends aim + hand on its own event "c3t" at 20 Hz (deduped, 1/s while still);
-- the friend eases the turret per frame and moves the turret's own hand while it is out.
DoorCls.GT = { next = 0, last = nil, last_t = 0, rx = {}, cur = {}, hand_moved = {} }
function DoorCls.gt_send()
    local G, t = DoorCls.GT, now()
    if t < G.next then return end
    G.next = t + 0.05
    local pc = Game.pc
    local pawn = valid(pc) and try(function() return pc.Pawn end)
    if not valid(pawn) then return end
    -- (not through Objs: entering the turret changes the pawn -> our world cache is reset and not rebuilt while
    -- have = false - live: 2 turrets in Objs before, 0 while sitting in one. The pawn IS the turret.)
    if G.pawn_addr ~= pawn:GetAddress() then
        G.pawn_addr = pawn:GetAddress()
        -- (review: class checked first - YawMesh is read only on a grab turret, never guessed on another pawn)
        local full = try(function() return pawn:GetFullName() end) or ""
        G.pawn_id = full:find("GrabTurret", 1, true) and valid(try(function() return pawn.YawMesh end)) and obj_id(pawn) or false
    end
    local id = G.pawn_id
    if id then
        local a = pawn
        do
            local y, pm = a.YawMesh, a.PitchMesh
            if not (valid(y) and valid(pm)) then return end
            local hand = "-"
            local g = a.TempGun
            local h = valid(g) and g:GetHand()
            local pv = a.LaunchPivot
            if valid(h) and valid(pv) then
                local l, q = h:K2_GetActorLocation(), pv:K2_GetComponentLocation()
                if dist(l, q) > 80 then hand = ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) end
            end
            local msg = ("%s %.1f %.1f %s %s"):format(Game.map, ROTIN(y:K2_GetComponentRotation()).Yaw, ROTIN(pm:K2_GetComponentRotation()).Pitch, hand, id)
            if msg == G.last and t - G.last_t < 1 then return end
            G.last, G.last_t = msg, t
            Coop.send_event("c3t", msg)
            return
        end
    end
end
Coop.on("c3t", function(from, payload)
    local map, yw, pt, hand, id = tostring(payload or ""):match("^(%S+) (%-?[%d%.]+) (%-?[%d%.]+) (%S+) (%S+)$")
    if not id or #id > 200 then return end
    DoorCls.GT.rx[from] = { map = map, yaw = tonumber(yw), pitch = tonumber(pt), hand = hand, id = id, t = now() }
end)
function DoorCls.turret_tick(dt)
    local G, t = DoorCls.GT, now()
    local pc = Game.pc
    local pca = valid(pc) and pc:GetAddress()
    if not pca then return end
    local want = {}
    for from, r in pairs(G.rx) do
        if t - r.t > 3 or r.map ~= Game.map then G.rx[from] = nil else want[r.id] = r end
    end
    for _, pl in pairs(P.Net.players or {}) do                          -- (old path: GT in the state line)
        local s = pl.state
        local yw, pt, id
        if type(s) == "string" then yw, pt, id = s:match(" GT=(%-?%d+),(%-?%d+),(%S+)") end
        if id and not want[id] and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            want[id] = { yaw = tonumber(yw), pitch = tonumber(pt), hand = "-", id = id }
        end
    end
    local k = math.min(1, (dt or 0.016) * 14)
    for id, r in pairs(want) do
        local o = Objs[id]
        local a = o and o.k == "turret" and fresh(o)
        local ctl = a and a.Controller
        if a and r.yaw and r.pitch and not (valid(ctl) and ctl:GetAddress() == pca) then   -- (never the one WE sit in)
            local c0 = G.cur[id]
            local y, pm
            if c0 and t - c0.t <= 1 and math.abs(DoorCls.adiff(r.yaw, c0.yaw)) < 0.01 and math.abs(DoorCls.adiff(r.pitch, c0.pitch)) < 0.01 then
                c0.t = t                                 -- (review: already there - no 4 engine calls per frame)
            else y, pm = a.YawMesh, a.PitchMesh end
            if valid(y) and valid(pm) then
                local r1, r2 = ROTIN(y:K2_GetComponentRotation()), ROTIN(pm:K2_GetComponentRotation())
                local c = G.cur[id]
                if not c or t - c.t > 1 then c = { yaw = r1.Yaw, pitch = r2.Pitch } end
                c.yaw = c.yaw + DoorCls.adiff(r.yaw, c.yaw) * k
                c.pitch = c.pitch + DoorCls.adiff(r.pitch, c.pitch) * k
                c.t = t
                G.cur[id] = c
                y:K2_SetWorldRotation(ROT(r1.Pitch, c.yaw, r1.Roll), false, POUT(), true)
                pm:K2_SetWorldRotation(ROT(c.pitch, c.yaw, r2.Roll), false, POUT(), true)
            end
            if not G.hand_off then
                local ok, err = pcall(DoorCls.gt_hand, a, id, r.hand, k)
                if not ok then G.hand_off = true; log("ch3: turret hand sync off: %s", tostring(err)) end
            end
        end
    end
    for id in pairs(G.hand_moved) do                                     -- (friend left the turret: hand back)
        if not want[id] then pcall(DoorCls.gt_hand, nil, id, "-", 1) end
    end
end
-- the friend's turret hand: our copy of the turret's hand flies to where theirs is (eased), and back to the
-- launch pivot when theirs is back (TempGun:GetHand(), AWireGunPrototype - PDB)
function DoorCls.gt_hand(a, id, hand, k)
    local G = DoorCls.GT
    if hand == "-" and not G.hand_moved[id] then return end              -- (review: nothing to do, no UE calls)
    if not a then
        local o = Objs[id]
        a = o and fresh(o)
        if not a then G.hand_moved[id] = nil; return end
    end
    local g = a.TempGun
    local h = valid(g) and g:GetHand()
    local pv = a.LaunchPivot
    if not (valid(h) and valid(pv)) then return end
    local x, y, z = tostring(hand):match("^(%-?%d+),(%-?%d+),(%-?%d+)$")
    if x then
        local l = h:K2_GetActorLocation()
        local T = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
        h:K2_SetActorLocation({ X = l.X + (T.X - l.X) * k, Y = l.Y + (T.Y - l.Y) * k, Z = l.Z + (T.Z - l.Z) * k }, false, POUT(), true)
        G.hand_moved[id] = true
    elseif G.hand_moved[id] then
        G.hand_moved[id] = nil
        h:K2_SetActorLocation(pv:K2_GetComponentLocation(), false, POUT(), true)
    end
end
DoorCls.aim = { shown = {}, next = 0 }
-- 1.8.7: the Intro hanging platform (BP_ReturnToDraggable_C) runs back every frame while no hand of THIS player
-- holds it (its tick sets the velocity to -max - ResetTime / MaxHorizontalSpeed don't stop it, checked live): while
-- a friend pulls it, their position is set again every frame (the tick then moves it back ~1 frame: ~30 cm).
-- The puller repeats the position every second while it is out, so a held platform stays out here; after 2.5 s
-- without news (or the friend's at 0) ours is let go and runs back like theirs.
DoorCls.held = {}
DoorCls.SI = {}      -- 1.8.8: id -> { cur, tgt, until_t } friend's rail part being eased to its new place
function DoorCls.slide_set(o, a, p, final)
    if o.cls == "BP_PuzzlePlatform_C" then
        local tl = a.Timeline
        if valid(tl) then tl:SetPlaybackPosition(math.max(0, p.X / 1000), final == true, true) end
    else
        a.HorizontalDistance, a.VerticalDistance = p.X, p.Y
    end
end
function DoorCls.slide_in_tick(dt)
    if not next(DoorCls.SI) then return end
    local t, k = now(), math.min(1, (dt or 0.016) * 14)
    for id, S in pairs(DoorCls.SI) do
        local o = Objs[id]
        local a = o and fresh(o)
        if not a then DoorCls.SI[id] = nil
        elseif t > S.until_t then
            DoorCls.slide_set(o, a, S.tgt, true)
            DoorCls.SI[id] = nil
        else
            S.cur = { X = S.cur.X + (S.tgt.X - S.cur.X) * k, Y = S.cur.Y + (S.tgt.Y - S.cur.Y) * k }
            DoorCls.slide_set(o, a, S.cur, false)
            o.h_quiet = t + 3
        end
    end
end
DoorCls.RETURNS = { BP_ReturnToDraggable_C = true, BP_PullSpline_C = true }   -- slide parts that run back when let go
function DoorCls.hold_set(o, to)
    if math.abs(to.X) < 5 and math.abs(to.Y) < 5 then DoorCls.held[o.id] = nil; return end
    o.h_hold, o.h_hold_until = to, now() + 2.5
    DoorCls.held[o.id] = true
end
function DoorCls.hold_tick()
    if not next(DoorCls.held) then return end
    local t = now()
    for id in pairs(DoorCls.held) do
        local o = Objs[id]
        local a = o and t < (o.h_hold_until or 0) and fresh(o)
        if a and DoorCls.SI[id] then -- (being eased there: slide_in_tick sets it)
        elseif a then a.HorizontalDistance, a.VerticalDistance = o.h_hold.X, o.h_hold.Y
        else DoorCls.held[id] = nil end
    end
end
-- 1.8.6: rail-pulled parts (rocket pad, HSH platform) follow the puller live: every 0.15 s (from aim_tick) the
-- position goes out when it moved since the last send - not while a friend's position is being applied (h_quiet)
function DoorCls.slide_tick()
    if not field_on("H") or now() < (DoorCls.sl_next or 0) then return end
    DoorCls.sl_next = now() + 0.05                     -- 1.8.8 (A1): 20 Hz while it moves (was 0.15 s / 12 units)
    for id, o in pairs(Objs) do
        if o.k == "slide" and now() >= (o.h_quiet or 0) then
            local a = fresh(o)
            local cur = a and read_state(o)
            if cur and cur.pos then
                local last = o.h_last or o.home
                if not last then o.h_last = cur.pos
                elseif dist(cur.pos, last) > 2 or (DoorCls.RETURNS[o.cls] and now() - (o.h_sent or 0) >= 1
                        and (math.abs(cur.pos.X) > 12 or math.abs(cur.pos.Y) > 12)) then
                    o.h_last, o.home, o.h_sent = cur.pos, cur.pos, now()
                    -- (the return platform: a counter behind, so the repeat isn't dropped as "same value")
                    local seq = ""
                    if DoorCls.RETURNS[o.cls] then o.h_seq = (o.h_seq or 0) + 1; seq = "," .. o.h_seq end
                    send("H " .. id, ("%.0f,%.0f"):format(cur.pos.X, cur.pos.Y) .. seq)
                end
            end
        end
    end
end
function DoorCls.aim_tick()
    local A, t = DoorCls.aim, now()
    if t < A.next then return end
    A.next = t + 0.15
    local want = {}
    for _, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        local id = type(s) == "string" and s:match(" PA=(%S+)")
        if id and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then want[id] = true end
    end
    for id in pairs(want) do
        local o = Objs[id]
        local a = o and o.k == "pole" and fresh(o)
        if a then
            local m = a.LaserSplineMesh
            if valid(m) then
                if not A.shown[id] then m:SetHiddenInGame(false, true); A.shown[id] = true end
                -- (UpdateLaser follows the pole as it turns)
                a:UpdateLaser()                                   -- (no params, PDB) follows the pole as it turns
            end
        end
    end
    for id in pairs(A.shown) do
        if not want[id] then
            A.shown[id] = nil
            local o = Objs[id]
            local a = o and fresh(o)
            -- (not while OUR hand is on it: then the game shows its own laser)
            if a and not a:IsAnyHandAttachedToHandles() and valid(a.LaserSplineMesh) then a.LaserSplineMesh:SetHiddenInGame(true, true) end
        end
    end
end
-- 1.8.8 (A1): the friends' moving objects, every frame: each new sample (20 Hz) sets a target + velocity; drawn at
-- the target extrapolated up to 0.1 s ahead and eased towards it (no 20 Hz steps, no lag when it stops)
-- 1.9.8 (sleep 12-19: a friend's battery hung crooked in the socket, the gate behind it stayed shut for him): a battery
-- in a socket is shared as what it IS - "S <n>,<battery id | ->  <receiver id>" (n counts up, the newest wins) - and put
-- into our own socket for real: AReceiverBase::PowerOn(battery, true) (it only takes a simulating battery), the game then
-- seats it, has the power and runs its own handlers; out = PowerOff(). As state, so a late / reloaded game gets it too.
-- Not in the Final (coop_boss3's NB). The Office sockets TOGGLE a door (open + unlock / shut + lock, disassembled): a
-- friend's door news in the same moment wait until our socket has done it (hold / after), and a door that already was
-- what the team knows stays so (doors). cage: the Office batteries inside a breakable block (BP_Destroyable_Pull_C) are
-- hidden until it breaks - only in the game where it broke ("invis battery", "look how big it is") -> "J 1 <block id>".
DoorCls.ST = { next = 0, quiet = {}, wait = {}, hold = 0, after = {}, cage = {}, keep = {} }
function DoorCls.cage_tick()
    local C = DoorCls.ST.cage
    for id, o in pairs(Objs) do
        if o.k == "batt" and not C[id] and id:find("Destroyable_Pull", 1, true) then
            local a = fresh(o)
            local b = a and a.ActorToShow
            if valid(b) then C[id] = { path = o.path, addr = o.addr, bat = b:GetFullName():match("^%S+ (.+)$"), bid = obj_id(b), hid = b.bHidden == true } end
        end
    end
    for id, c in pairs(C) do
        local a, b = try(StaticFindObject, c.path), try(StaticFindObject, c.bat)
        local whole = valid(a) and a:GetAddress() == c.addr
        if whole and Ledger["J " .. id] == "1" and not c.told then
            c.told = true
            local function go()
                local x = try(StaticFindObject, c.path)
                if Game.loading or not valid(x) or x:GetAddress() ~= c.addr then return end
                x:OnBreak()                                                  -- (its own event, 0 params: battery out, block gone)
                log("ch3: friend broke %s - broken here too", id)
                local bo = c.bid and Objs[c.bid]
                if bo and bo.seen and fresh(bo) then apply_obj(bo, "Y") end
            end
            if P.late and P.Late and P.Late.hooked then P.late(go, "ch3 block") else go() end
        elseif c.hid and valid(b) and b.bHidden ~= true and Ledger["J " .. id] ~= "1" then   -- (the battery shows = it broke; the block's
            c.told = true                                                    -- actor lives on for up to 10 s, LIVE)
            send("J " .. id, "1")
            stats.urgent = true
            log("ch3: %s broken here", id)
        end
    end
end
function DoorCls.seat_doors()
    local d = {}
    for id, x in pairs(Objs) do
        if x.k == "sim" and x.toggle and x.seen then
            local a = fresh(x)
            local c = a and read_state(x)
            if c then d[id] = c end
        end
    end
    return d
end
-- doors our socket just moved: no news for the team (seen), and 1 s later - the friend's own door news is in by then -
-- a door that was what the team has before and is not now goes back (late arrival: the door news was applied first)
function DoorCls.seat_keep(was)
    for id, q in pairs(DoorCls.seat_doors()) do
        local b, x = was[id], Objs[id]
        if b and (q.u ~= b.u or q.lk ~= b.lk) then
            x.seen = q
            DoorCls.ST.keep[id] = { t = now() + 1, u = b.u, lk = b.lk }
        end
    end
end
function DoorCls.seat_kept(t)
    for id, b in pairs(DoorCls.ST.keep) do
        local x = Objs[id]
        local L, a = tonumber(Ledger["U " .. id]), x and fresh(x)
        if not a then DoorCls.ST.keep[id] = nil
        elseif t >= b.t then
            DoorCls.ST.keep[id] = nil
            local q = read_state(x)
            if L and b.u % 2 == L % 2 and q.u % 2 ~= L % 2 then
                if q.lk and not b.lk then a:Unlock(false); q.lk = false end  -- AHandInteractable::Unlock(bool bPlaySound)
                x.seen = q
                x.want_par, x.tries, x.next_try, x.last_u = L % 2, 0, 0, q.u
                log("ch3: door %s goes back to what the team has", id)
            end
        end
    end
end
function DoorCls.seat_on() return Game.map ~= M_FIN and opt("sync_sockets", true) end
-- battery id in one of OUR sockets (and pos, if given, at that socket)?
function DoorCls.in_seat(id, pos)
    for _, o in pairs(Objs) do
        if o.k == "recv" and o.st_hp and o.st_bid == id then return not pos or not o.loc or dist(o.loc, pos) < 120 end
    end
    return false
end
function DoorCls.seat_full(name)
    for _, o in pairs(Objs) do if o.k == "recv" and o.name == name then return o.st_hp == true end end
    return false
end
-- a friend's "OnReceive" event waits for the battery itself (which runs that handler here): 3 s, 25 s if it is known
function DoorCls.seat_wait(key)
    local rn = key:find("OnReceive__", 1, true) and key:match("(BP_ReceiverNew_C_%d+)_K2Node")
    if not rn or not DoorCls.seat_on() or DoorCls.seat_full(rn) then DoorCls.ST.wait[key] = nil; return false end
    local w = DoorCls.ST.wait
    w[key] = w[key] or now()
    local s = Ledger["S " .. tostring(key:match("^B ([^:]+)_Main:")) .. "_Functionality:" .. rn]
    if now() - w[key] < (s and not s:find(",-", 1, true) and 25 or 3) then return true end
    w[key] = nil
    return false
end
function DoorCls.seat_bat(l)                                 -- the battery sitting at l
    local best, bd
    for id, o in pairs(Objs) do
        if o.k == "batt" and o.cls:find("PickUpBattery", 1, true) then
            local a = fresh(o)
            local p = a and loc_of(a)
            local d = p and dist(p, l)
            if d and d < 120 and (not bd or d < bd) then best, bd = id, d end
        end
    end
    return best
end
function DoorCls.seat_do(o, bo, want)
    local rp, bp = o.path, bo and bo.path
    DoorCls.ST.quiet[o.name] = now() + 5
    local function go()
        local r = try(StaticFindObject, rp)
        if not valid(r) or Game.loading then return end
        local was = DoorCls.seat_doors()
        if r.HasPower == true then r:PowerOff() end                          -- AReceiverBase::PowerOff() (0 params)
        local b = bp and try(StaticFindObject, bp)
        if valid(b) and not DoorCls.bat_held(b) then
            if b:IsAttachedToHand() == true then b:HandleAttachmentStateChange(1) end
            if valid(b:GetAttachParentActor()) then b:K2_DetachFromActor(1, 1, 1) end
            local c = b.RootComponent
            if valid(c) then c:SetSimulatePhysics(true) end
            r:PowerOn(b, true)                                               -- AReceiverBase::PowerOn(AActor*, bool PlayAudio)
        end
        local on = r.HasPower == true
        o.st_hp, o.st_bid = on, on and want or nil
        DoorCls.seat_keep(was)
        if bo and on then bo.seated, bo.phys_off, bo.home = true, nil, loc_of(b) end
        stats.applied = stats.applied + 1
        log("ch3: friend's socket %s: %s -> %s here", o.id, want == "-" and "battery out" or want, on and "powered" or "no power")
    end
    if P.late and P.Late and P.Late.hooked then P.late(go, "ch3 socket") else go() end
end
function DoorCls.seat_tick()
    local S, t = DoorCls.ST, now()
    if t < S.next or not DoorCls.seat_on() then return end
    S.next = t + 0.15
    pcall(DoorCls.cage_tick)
    pcall(DoorCls.seat_kept, t)
    if t >= S.hold and next(S.after) then
        local l = S.after
        S.after = {}
        for key in pairs(l) do
            local o = Objs[key:sub(3)]
            local cur = o and o.seen and fresh(o) and read_state(o)
            if cur then o.seen = cur; apply_obj(o, key:sub(1, 1)) end
        end
    end
    for id, o in pairs(Objs) do
        local a = o.k == "recv" and o.cls == "ReceiverBase" and fresh(o)
        if a then
            o.loc = o.loc or loc_of(a)
            local hp = a.HasPower == true
            local key = "S " .. id
            local n, want = tostring(Ledger[key] or ""):match("^(%d+),(%S+)$")
            if o.st_hp == nil or hp and not o.st_bid and (not o.st_hp or t >= (o.st_look or 0)) then
                o.st_look = t + 2
                o.st_bid = hp and o.loc and DoorCls.seat_bat(o.loc) or nil
            end
            if o.st_hp == nil then o.st_hp = hp
            elseif hp ~= o.st_hp then
                o.st_hp = hp
                if not hp then o.st_bid = nil end
                local v = hp and (o.st_bid or "?") or "-"
                if v ~= "?" and v ~= want and (v ~= "-" or want) then
                    n, want = (tonumber(n) or 0) + 1, v
                    send(key, n .. "," .. v)
                    stats.urgent = true
                    log("ch3: socket %s: %s here", id, hp and v or "battery out")
                end
            end
            if want and want ~= "?" and (want == "-" and hp or want ~= "-" and o.st_bid ~= want)
               and t >= (o.st_next or 0) and (o.st_for ~= n or (o.st_tries or 0) < 5) then
                local bo = want ~= "-" and Objs[want]
                if o.st_for ~= n then o.st_for, o.st_tries = n, 0 end
                local b = bo and fresh(bo)
                if want == "-" or (b and b.bHidden ~= true and not DoorCls.bat_held(b)) then
                    o.st_tries, o.st_next = o.st_tries + 1, t + 1
                    DoorCls.seat_do(o, bo or nil, want)
                end
            end
        end
    end
end
DoorCls.BTP = {}            -- 1.9.0: ids of friends' batteries we drive (physics off) - see bat_tick
DoorCls.SEAT_CLS = { "BP_ReceiverNew_C", "BP_GeneratorReceiver_C", "BP_SteamBlockerReceiver_C", "BP_GeneratorBase_C",
    "BP_Battery_ReceiverProp_C", "BP_Battery_ReceiverProp_Dummy_C" }
-- physics of a battery's mesh off (remembered: only what WE turned off is turned on again) / back on
function DoorCls.phys(o, a, on)
    local c = try(function() return a.StaticMeshComponent end)
    if not valid(c) then return end
    if not on then
        if o.phys_off or try(function() return c:IsSimulatingPhysics(FName("None")) end) ~= true then return end
        o.phys_off = true
        pcall(function() c:SetSimulatePhysics(false) end)
    elseif o.phys_off then
        o.phys_off = nil
        pcall(function() c:SetSimulatePhysics(true) end)
    end
end
-- does a battery at pos sit in a socket? attached to an actor, or a receiver within 1.6 m (list cached 10 s per area)
function DoorCls.seated(a, pos, near)
    if valid(try(function() return a:GetAttachParentActor() end)) then return true end
    local C = DoorCls.seat_cache
    if not C or C.map ~= Game.map or now() > C.t then
        C = { map = Game.map, t = now() + 10, at = {} }
        for _, cn in ipairs(DoorCls.SEAT_CLS) do
            for _, r in ipairs(FindAllOf(cn) or {}) do local l = valid(r) and loc_of(r); if l then C.at[#C.at + 1] = l end end
        end
        DoorCls.seat_cache = C
    end
    for _, l in ipairs(C.at) do if dist(l, pos) < (near or 160) then return true end end
    return false
end
function DoorCls.bat_tick(dt)
    local t = now()
    dt = dt or 0.016
    local seen = nil
    -- (review 2026-12-07: the id is the token's last field and may contain commas - spawn ids
    -- "<lvl>:spawn~<cls>@x,y,z" - so it runs to the next space; ([^%s,]+) cut those ids off and such a battery never moved)
    for _, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        if type(s) == "string" and s:find(" BT=", 1, true) and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            for x, y, z, p, yw, r, id in s:gmatch(" BT=(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%S+)") do
                seen = seen or {}
                seen[id] = { tonumber(x), tonumber(y), tonumber(z), tonumber(p), tonumber(yw), tonumber(r), x .. y .. z .. p .. yw .. r }
            end
        end
    end
    for id in pairs(DoorCls.BTP) do                         -- 1.9.0: carry over -> physics back on
        local o = Objs[id]
        if not o then DoorCls.BTP[id] = nil
        elseif t > (o.bt_until or 0) then
            DoorCls.BTP[id] = nil
            local a = fresh(o)
            if a and o.phys_off and not o.seated and not DoorCls.nb(id) then DoorCls.phys(o, a, true) end
        end
    end
    if not seen then return end
    local k = math.min(1, dt * 14)
    for id, v in pairs(seen) do
        local o = Objs[id]
        local a = o and o.k == "batt" and DoorCls.nb(id) ~= "mine" and fresh(o)
        local T = { X = v[1], Y = v[2], Z = v[3] }
        -- (1.9.8: bat_held, not IsAttachedToHand(): that byte can stay on for good - the friend's battery stayed invisible)
        if a and not DoorCls.bat_held(a) and not DoorCls.in_seat(id, T) then
            local S = o.bts
            if not S or t > (o.bt_until or 0) then             -- a new carry: start where ours is
                o.seated = nil
                local l, r0 = a:K2_GetActorLocation(), ROTIN(a:K2_GetActorRotation())
                S = { pos = { X = l.X, Y = l.Y, Z = l.Z }, rot = { r0.Pitch, r0.Yaw, r0.Roll }, T = T, R = { v[4], v[5], v[6] },
                      vel = { X = 0, Y = 0, Z = 0 }, ts = t, key = v[7] }
                o.bts = S
            elseif v[7] ~= S.key then
                local gap = t - S.ts
                local vel = { X = 0, Y = 0, Z = 0 }
                if gap > 0.02 and gap < 0.4 then
                    vel = { X = (T.X - S.T.X) / gap, Y = (T.Y - S.T.Y) / gap, Z = (T.Z - S.T.Z) / gap }
                    local m = math.sqrt(vel.X * vel.X + vel.Y * vel.Y + vel.Z * vel.Z)
                    if m > 1500 then vel = { X = vel.X * 1500 / m, Y = vel.Y * 1500 / m, Z = vel.Z * 1500 / m } end
                end
                -- (smoothed: the samples arrive bunched - every other frame - so one gap says little)
                local pv = S.vel
                S.vel = { X = pv.X * 0.5 + vel.X * 0.5, Y = pv.Y * 0.5 + vel.Y * 0.5, Z = pv.Z * 0.5 + vel.Z * 0.5 }
                S.T, S.R, S.ts, S.key = T, { v[4], v[5], v[6] }, t, v[7]
            end
            -- target = last sample + a FIXED small lead along the motion (a lead growing with the sample's age made
            -- the target jump back at every new sample: +-0.5 cm flicker measured live); no lead once samples stop
            local lead = (t - S.ts < 0.15) and 0.06 or 0
            local G = { X = S.T.X + S.vel.X * lead, Y = S.T.Y + S.vel.Y * lead, Z = S.T.Z + S.vel.Z * lead }
            S.pos = { X = S.pos.X + (G.X - S.pos.X) * k, Y = S.pos.Y + (G.Y - S.pos.Y) * k, Z = S.pos.Z + (G.Z - S.pos.Z) * k }
            for i = 1, 3 do S.rot[i] = S.rot[i] + DoorCls.adiff(S.R[i], S.rot[i]) * k end
            o.bt_until = t + 1.5
            -- 1.9.0: physics off while the friend carries it (teleported every frame, gravity still pulled it
            -- down in between and the speed added up: it kept dropping out of the figure's hand)
            if not DoorCls.BTP[id] then DoorCls.BTP[id] = true; DoorCls.phys(o, a, false) end
            a:K2_SetActorLocationAndRotation(S.pos, ROT(S.rot[1], S.rot[2], S.rot[3]), false, POUT(), true)
        end
    end
end
-- 1.8.8: ghost cable car (user report: a friend riding the cable car later flew through the air here - there is one
-- car per world and ours still stood at its station). Starting OUR car with theirs was ruled out (we might be
-- elsewhere and then have no car left; teleporting is worse). So: whoever stands in a cable car sends its transform
-- (" GC=x,y,z,pitch,yaw,roll,<id>", rider = its BasedMovement base belongs to the car); the friends show a look-only
-- copy of their own car (its visible static meshes, no collision) there - hidden while it is where ours is.
DoorCls.GC = { cls = "BP_TelefericCar_C", cars = {}, base_addr = nil, base_id = nil, MAX_PARTS = 80, SAME = 150, KEEP = 2 }
P.CH3_GC = DoorCls.GC      -- (diagnostics: dev exec reads the ghost's root / parts here)
table.insert(P.Handlers.state, function()
    local G, pawn = DoorCls.GC, Game.pawn
    if Game.loading or not valid(pawn) then return "" end
    local comp = try(function() return pawn.BasedMovement.MovementBase end)
    if not valid(comp) then return "" end
    local a = try(function() return comp:GetOwner() end)
    if not valid(a) then return "" end
    local addr = try(function() return a:GetAddress() end)
    if addr ~= G.base_addr then
        G.base_addr, G.base_id = addr, false
        local cls = try(function() return a:GetClass():GetFName():ToString() end)
        if cls == G.cls then G.base_id = obj_id(a) or false end
    end
    if not G.base_id then return "" end
    local l = loc_of(a)
    local r = try(function() return ROTIN(a:K2_GetActorRotation()) end)       -- AActor::K2_GetActorRotation() (no params)
    if not (l and r) then return "" end
    return (" GC=%.0f,%.0f,%.0f,%.1f,%.1f,%.1f,%s GD=%.0f,%.0f"):format(l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, G.base_id,
        tonumber(a.Distance) or 0, tonumber(a.Speed) or 0)          -- (GD: how far along the cable, speed - see P.tp_ride)
end)
-- (place 12-22, "tilted / flipped cars" for one player: UE4SS 3.0.1's SpawnActor turns the rotation wrong as soon as Pitch is not 0
-- (asked -23.9 0 0 -> spawned +23.9 0 0; -23.9 90 0 -> 0 90 23.9; yaw alone is right). Who was on the slope of the cable when a
-- friend's car was first shown built its copy up to 48 degrees off for good.) So: the rotation is set again after the spawn.
function DoorCls.spawn_rot(world, cls, l, r)
    local a = world:SpawnActor(cls, { X = l.X, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
    if not valid(a) then return nil end
    a:SetActorEnableCollision(false)
    a.StaticMeshComponent:SetMobility(2)
    a:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z }, ROT(r.Pitch, r.Yaw, r.Roll), false, POUT(), true)
    return a
end
-- the copy: one StaticMeshActor per visible StaticMeshComponent of OUR car, spawned where the component is and
-- attached (keep world) to an empty root at our car - moving the root then carries the whole cabin
function DoorCls.ghost_build(a)
    local G = DoorCls.GC
    local cls = StaticFindObject("/Script/Engine.StaticMeshActor")
    local smc = StaticFindObject("/Script/Engine.StaticMeshComponent")
    local world = a:GetWorld()
    if not (valid(cls) and valid(smc) and valid(world)) then return nil end
    local l, r = a:K2_GetActorLocation(), ROTIN(a:K2_GetActorRotation())
    local root = DoorCls.spawn_rot(world, cls, l, r)
    if not root then return nil end
    local g = { root = root, parts = {}, shown = true }
    local comps = a:K2_GetComponentsByClass(smc)
    for i = 1, #comps do
        if #g.parts >= G.MAX_PARTS then break end
        local c = comps[i]:get()
        local mesh = valid(c) and c:IsVisible() and c.StaticMesh
        if valid(mesh) then
            local cl, cr, cs = c:K2_GetComponentLocation(), ROTIN(c:K2_GetComponentRotation()), c:K2_GetComponentScale()
            local pa = DoorCls.spawn_rot(world, cls, cl, cr)
            local pc = valid(pa) and pa.StaticMeshComponent
            if valid(pc) then
                pc:SetStaticMesh(mesh)
                pc:SetCollisionEnabled(0)
                pa:SetActorScale3D({ X = cs.X, Y = cs.Y, Z = cs.Z })
                for m = 0, (c:GetNumMaterials() or 0) - 1 do
                    local mi = c:GetMaterial(m)
                    if valid(mi) then pc:SetMaterial(m, mi) end
                end
                pa:K2_AttachToActor(root, FName("None"), 1, 1, 1, false)   -- EAttachmentRule::KeepWorld
                g.parts[#g.parts + 1] = pa
            elseif valid(pa) then pa:K2_DestroyActor() end
        end
    end
    -- the cabin's own lamp (PointLight component): without it the copy is a black box in the dark Dome
    pcall(function()
        local lc, lcls = a.PointLight, StaticFindObject("/Script/Engine.PointLight")
        if not (valid(lc) and valid(lcls)) then return end
        local ll = lc:K2_GetComponentLocation()
        local la = world:SpawnActor(lcls, { X = ll.X, Y = ll.Y, Z = ll.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
        local c = valid(la) and la.PointLightComponent
        if not valid(c) then return end
        c:SetMobility(2)
        c:SetIntensity(lc.Intensity)
        local col = lc.LightColor                     -- FColor (0..255) -> FLinearColor
        c:SetLightColor({ R = col.R / 255, G = col.G / 255, B = col.B / 255, A = 1 }, true)
        c:SetAttenuationRadius(lc.AttenuationRadius)
        la:K2_AttachToActor(root, FName("None"), 1, 1, 1, false)
        g.parts[#g.parts + 1] = la
    end)
    log("ch3: ghost cable car built (%d parts)", #g.parts)
    return g
end
function DoorCls.ghost_show(g, on)
    if g.shown == on then return end
    g.shown = on
    for _, pa in ipairs(g.parts) do if valid(pa) then pa:SetActorHiddenInGame(not on) end end
end
-- 1.9.8 (3 players, 2 friends in "the same" car = one copy for both): one copy per FRIEND (cars[player id]). And
-- none left over a level change: the transition trigger sets bCanPause = false on our pawn 2 s before OpenLevel
function DoorCls.ghost_leaving()
    local p = Game.pawn
    return Game.loading or not valid(p) or p.bCanPause == false
end
function DoorCls.ghost_drop(id)
    local g = DoorCls.GC.cars[id]
    DoorCls.GC.cars[id] = nil
    if not g then return end
    for _, pa in ipairs(g.parts) do if valid(pa) then pa:K2_DestroyActor() end end
    if valid(g.root) then g.root:K2_DestroyActor() end
end
function DoorCls.ghost_tick(dt)
    local G, t = DoorCls.GC, now()
    if next(G.cars) and DoorCls.ghost_leaving() then
        for pid in pairs(G.cars) do DoorCls.ghost_drop(pid) end
        log("ch3: ghost cable cars removed (level change / no player)")
    end
    local shown = {}
    for pid, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        if type(s) == "string" and s:find(" GC=", 1, true) and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            local x, y, z, p, yw, r, id = s:match(" GC=(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%S+)")
            local o = id and Objs[id]
            local a = o and o.k == "ride" and fresh(o)
            if a then
                local T = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
                local g = G.cars[pid]
                if not g and not G.failed and not DoorCls.ghost_leaving() then
                    local ok, res = pcall(DoorCls.ghost_build, a)
                    if not ok then G.failed = true; log("ch3: ghost cable car failed: %s", tostring(res)) end
                    g = ok and res or nil
                    G.cars[pid] = g
                end
                if g and valid(g.root) then
                    local mine = loc_of(a)
                    local on = not (mine and dist(mine, T) < G.SAME)              -- (where ours is: ours shows)
                    for _, T2 in ipairs(shown) do if dist(T2, T) < G.SAME then on = false end end   -- (two friends in one car)
                    if on then shown[#shown + 1] = T end
                    DoorCls.ghost_show(g, on)
                    local q = (g.pos and t < (g.until_t or 0)) and g.pos or T
                    local k = math.min(1, (dt or 0.016) * 15)                     -- (smooth the 20 Hz samples)
                    g.pos = { X = q.X + (T.X - q.X) * k, Y = q.Y + (T.Y - q.Y) * k, Z = q.Z + (T.Z - q.Z) * k }
                    g.until_t = t + G.KEEP
                    g.root:K2_SetActorLocationAndRotation(g.pos, ROT(tonumber(p), tonumber(yw), tonumber(r)), false, POUT(), true)
                end
            end
        end
    end
    for pid, g in pairs(G.cars) do
        if t > (g.until_t or 0) + 0.5 or not valid(g.root) then DoorCls.ghost_drop(pid) end
    end
end
table.insert(P.Handlers.unload, function() DoorCls.GC.cars, DoorCls.GC.failed, DoorCls.GC.with = {}, nil, nil end)   -- (freed with the world)
-- after F6 into a car: his stood at the start -> ours leaves with his (the game's own start trigger works only once); arrived -> its
-- driving sound off (the game stops it 137 s after the start, we got in on the way)
function DoorCls.ride_tick()
    local W, t = DoorCls.GC.with, now()
    if not W or t < W.t then return end
    W.t = t + 0.5
    local a, pawn = fresh(W.o), Game.pawn
    if not a or not valid(pawn) then DoorCls.GC.with = nil; return end
    local D, V = tonumber(a.Distance) or 0, tonumber(a.Speed) or 0
    if W.wait then
        local his = tonumber(tostring((P.Net.players[W.id] or {}).state):match(" GD=%-?%d+,(%-?%d+)"))
        if V > 0 or not his or DoorCls.GC.base_id ~= W.o.id then W.wait = false     -- (runs / he got out / we got out)
        elseif his > 0 then
            W.wait = false
            if a.IsEntranceDoorOpen == true then a:CloseEntranceDoor() end
            W.o.quiet_until = t + 60
            a:StartMovement(pawn)
            log("ch3: friend's cable car left - ours too")
        end
    elseif V <= 1 then
        DoorCls.GC.with = nil
        if D > 1000 then local c = a["Audio Movement"]; if valid(c) then c:Stop() end end
    end
end
-- (place 12-22, "how did u fall" - "f6") F6 to a friend who rides a cable car (main.lua tp_tick, right before it looks for a spot):
-- his car is only a picture here, so F6 dropped us into the air. Now OUR car goes to the same place on the cable, with the same
-- speed (it is the same ride in every world), and st becomes his spot inside our car. true = done, "area" = off to the Dome
function P.tp_ride(id, st)
    local s = tostring((P.Net.players[id] or {}).state)
    local x, y, z, p, yw, r, oid = s:match(" GC=(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%S+)")
    local D, V = s:match(" GD=(%-?%d+),(%-?%d+)")
    D, V = tonumber(D), tonumber(V)
    local o = oid and Objs[oid]
    local a = D and o and o.k == "ride" and fresh(o)
    if not a then return false end
    -- in the Intro the way into the car is the way to the Dome (level change 2 s later): through it as well, then F6 goes on there
    if Game.map == M_INTRO then return P.ch3_area_tp(P.Net.players[id].name or "?", M_DOME) and "area" end
    -- his place in the car: offset in the car's own axes (FRotationMatrix)
    local function axes(P0, Y0, R0)
        local cp, sp, cy, sy, cr, sr = math.cos(math.rad(P0)), math.sin(math.rad(P0)), math.cos(math.rad(Y0)), math.sin(math.rad(Y0)),
            math.cos(math.rad(R0)), math.sin(math.rad(R0))
        return { cp * cy, cp * sy, sp }, { sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, -sr * cp },
            { -(cr * sp * cy + sr * sy), cy * sr - cr * sp * sy, cr * cp }
    end
    local d = { st.x - tonumber(x), st.y - tonumber(y), st.z - tonumber(z) }
    local ax = { axes(tonumber(p), tonumber(yw), tonumber(r)) }
    local q = {}
    for i = 1, 3 do q[i] = d[1] * ax[i][1] + d[2] * ax[i][2] + d[3] * ax[i][3] end
    local mine, speed = tonumber(a.Distance) or 0, tonumber(a.Speed) or 0
    if math.abs(mine - D) > 150 or (V > 0) ~= (speed > 0) then
        o.quiet_until = now() + 60                                  -- (no "started the cable car" to the others)
        if V > 0 then
            if a.IsEntranceDoorOpen == true then a:CloseEntranceDoor() end
            if a.IsExitDoorOpen == true then a:CloseExitDoor() end
            if speed <= 0 then a:StartMovement(Game.pawn) end       -- (its tick, sound, door block; sets Distance = Speed = 0)
        else a:SetActorTickEnabled(false) end                       -- (his stands still: at the start or arrived)
        local cm = Game.pawn.CharacterMovement
        if valid(cm) then cm:SetMovementMode(3, 0) end               -- (falling = no base: if we stood in our car, its jump took us along on top)
        a.Distance, a.Speed = D, V
        -- (its own SetLocationAndRotationFromSpline moves without "teleport": after such a jump the floor of the car was missing a frame
        -- later - LIVE, we fell through it)
        local sp = a.SplineToFollow.Spline
        local L, R = sp:GetLocationAtDistanceAlongSpline(D, 1), ROTIN(sp:GetRotationAtDistanceAlongSpline(D, 1))
        a:K2_SetActorLocationAndRotation({ X = L.X, Y = L.Y, Z = L.Z }, ROT(R.Pitch, R.Yaw, R.Roll), false, POUT(), true)
        DoorCls.GC.with = { o = o, id = id, wait = V <= 0 and D < 100, t = now() + 1 }
        log("ch3: F6 into the cable car: ours %.0f -> %.0f (speed %.0f)", mine, D, V)
    end
    local l, r2 = a:K2_GetActorLocation(), ROTIN(a:K2_GetActorRotation())
    ax = { axes(r2.Pitch, r2.Yaw, r2.Roll) }
    st.x = l.X + q[1] * ax[1][1] + q[2] * ax[2][1] + q[3] * ax[3][1]
    st.y = l.Y + q[1] * ax[1][2] + q[2] * ax[2][2] + q[3] * ax[3][2]
    st.z = l.Z + q[1] * ax[1][3] + q[2] * ax[2][3] + q[3] * ax[3][3]
    return true
end
local BASE_CLS = { BP_Piston_C = true, BP_Piston_01_C = true }
local BaseOut = { addr = nil, id = nil }
table.insert(P.Handlers.state, function()
    local pawn = Game.pawn
    if Game.loading or not valid(pawn) then return "" end
    -- (the BasedMovement property, not GetMovementBase(): that one logs an error every call while on no base)
    local comp = try(function() return pawn.BasedMovement.MovementBase end)
    if not valid(comp) then return "" end
    local a = try(function() return comp:GetOwner() end)
    if not valid(a) then return "" end
    local addr = try(function() return a:GetAddress() end)
    if addr ~= BaseOut.addr then
        BaseOut.addr, BaseOut.id = addr, false
        local cls = try(function() return a:GetClass():GetFName():ToString() end)
        local cn = try(function() return comp:GetFName():ToString() end)
        if BASE_CLS[cls] and cn == "StaticMesh" then BaseOut.id = obj_id(a) or false end
    end
    if not BaseOut.id then return "" end
    -- (the piston actor stays put - its StaticMesh component is what moves)
    local cl = try(function() return comp:K2_GetComponentLocation() end)
    local pl = loc_of(pawn)
    if not (cl and pl) then return "" end
    return (" B=%s,%.0f"):format(BaseOut.id, pl.Z - cl.Z)
end)
-- the friend's platform in OUR world: its height now (nil = not here / not loaded)
local BaseIn = { map = nil, path = {}, scan_at = -100 }
P.base_z = function(id)
    if BaseIn.map ~= Game.map then BaseIn.map, BaseIn.path, BaseIn.scan_at = Game.map, {}, -100 end
    local path = BaseIn.path[id]
    if path == nil then
        if now() - BaseIn.scan_at < 5 then return nil end
        BaseIn.scan_at = now()
        for cls in pairs(BASE_CLS) do
            for _, a in ipairs(try(function() return FindAllOf(cls) end) or {}) do
                if valid(a) then
                    local oid = obj_id(a)
                    if oid then BaseIn.path[oid] = PathOf[oid] end
                end
            end
        end
        path = BaseIn.path[id]
        if path == nil then BaseIn.path[id] = false; return nil end
    end
    if not path then return nil end
    local a = try(StaticFindObject, path)
    if not valid(a) then return nil end
    local l = try(function() return a.StaticMesh:K2_GetComponentLocation() end)
    return l and l.Z
end

P.CH3 = { Ledger = Ledger, Order = Order, stats = stats, Objs = function() return Objs end, reset = reset_world,
    tag_map = tag_map, LS = LS, Dome = Dome, DoorCls = DoorCls,
    -- 1.8.2: CatNap is beaten and we are in the GPZ = the ending sequence (it sets the player "not alive" for its
    -- fades: no death, no spectator camera there)
    tag_seen = function(t) return TagSeen ~= nil and TagSeen[t] == true end,      -- 1.9.1 (coop_boss3: the win)
    -- 2.0.0 (S3, live 12-22): the end of the first dream too (Huggy gets you = the way into the house, up to 14 s "not alive"): the
    -- camera "watching your friend" stood behind the walls of the dream's corridors (picture beta_21_1832)
    in_ending = function()
        return Game.map == "MP_DreamOne_Main" or (Game.map == M_GPZ and TagSeen ~= nil and TagSeen["Playtime.GPZ.CatnapDefeated"] == true)
    end,
    dump = function()
        local n, m = 0, 0
        for _, o in pairs(Objs) do n = n + 1; if o.k == "mov" or o.k == "ride" then m = m + 1 end end
        return ("ch3: %d objects (%d movers/rides), ledger %d, sent %d recv %d applied %d pending %d, dome %s, level script %s"):format(
            n, m, #Order, stats.sent, stats.recv, stats.applied, stats.pending, tostring(Ledger["D dome"]),
            LS.path and "found" or "-")
    end }

log("Chapter 3 world sync loaded (activations=%s story=%s items=%s hands=%s destroy=%s checkpoints=%s power=%s scanners=%s)",
    tostring(opt("sync_activations")), tostring(opt("sync_story")), tostring(opt("sync_inventory")), tostring(opt("sync_hands")),
    tostring(opt("sync_destroy")), tostring(opt("share_checkpoints")), tostring(opt("sync_power", false)), tostring(opt("sync_scanners", false)))
log("ch3 round 4: dome=%s generators=%s dome_live=%s dome_save=%s doors_ext=%s doors_exp=%s levelscript_exp=%s rides=%s rides_exp=%s",
    tostring(opt("sync_dome_state")), tostring(opt("sync_generators", false)), tostring(opt("sync_dome_live", false)),
    tostring(opt("sync_dome_save", false)), tostring(opt("sync_doors_ext")), tostring(opt("sync_doors_exp", false)),
    tostring(opt("sync_levelscript_exp", false)), tostring(opt("sync_rides")), tostring(opt("sync_rides_exp", false)))
log("ch3 round 5: story state on arrival only (%d s), generators sync=%s (logged always), lockdown guard on, checkpoints by story order",
    ARRIVE, tostring(opt("sync_generators", false)))

-- MONSTERS / CHASES - design note (not implemented; WALK.md "Monsters / chases"):
-- There is no second real pawn: friends are puppet actors, and the AI (BP_CatNap_Chase_C + behavior tree in GPZ,
-- BP_Teacher_C / SchoolToyController in the School, BP_DogDay_Chase_C on splines + PlayHouseEncounterManager toys in
-- the Playhouse, the Nightmare Huggy sequence in Dream1, NappyCatEncounterManager in the Final encounter) can only
-- target / jumpscare a real WireCharacter. Recommendation:
--  A (now, recommended): every player runs his OWN chase against his own pawn, as today. Only the OUTCOME is synced
--    through the normal kinds (doors / elevators / tags / dome + generator state / level script flags / checkpoint);
--    death stays local (respawn_at_friend exists). Optional later: when a chase starts for one player (level
--    script flag such as School IsTeacherChaseActive, GPZ CanStartCatnapChase), pop up / pull the friend into its
--    start volume so both run it together.
--  B (later): host-authoritative monster. The host's AI runs; the client stops its own (Teacher: DisableAI(),
--    native 0 params) and each frame sets its monster to the host's transform (spline monsters are easiest: sync
--    spline distance). Kills: the host's jumpscare only fires on the host pawn, so the client needs a distance check
--    to the puppet monster. Mind the CH1 anim-deadlock rule (no PlayAnimation / GetSocketLocation inside the actor
--    tick: use the late queue).
--  C (not recommended): retargeting the AI to the nearest player needs a dummy WireCharacter (perception and the
--    jumpscare code cast to it).
-- Never call InstantDeath / ReloadFromCheckpoint / chase-start or cutscene events from here.
-- 1.9.8 (H2, clips 10/11/20): tapes. The recorder takes the tape out of the player's own bag, so only his TV played. Its
-- insert animation ("Timeline") starts = "c3vhs <map> <recorder>"; the friends' recorder then does the game's own
-- StartPlayingTape(true): tape slides in, film, sound, subtitles and the events the level waits for (first dream).
DoorCls.VHS = { next = 0, quiet = {}, was = {}, inbox = {}, NEAR = 4000 }
table.insert(P.Handlers.unload, function() DoorCls.VHS.once = nil end)
Coop.on("c3vhs", function(from, payload)
    local map, id = tostring(payload or ""):match("^(%S+) (%S+)$")
    local V = DoorCls.VHS
    if id and #id <= 200 and #V.inbox < 20 then V.inbox[#V.inbox + 1] = { map = map, id = id, t = now() } end
end)
function DoorCls.vhs_tick()
    local V, t = DoorCls.VHS, now()
    if t < V.next then return end
    V.next = t + 0.2
    for id, o in pairs(Objs) do
        local a = o.k == "vhs" and fresh(o)
        if a then
            local on = try(function() return a.Timeline:IsPlaying() end) == true
            if on and not V.was[id] and t >= (V.quiet[id] or 0) then
                V.quiet[id] = t + 4
                if Coop.active() then Coop.send_event("c3vhs", Game.map .. " " .. id) end
                log("ch3: tape put into %s here", id)
            end
            if on then V.once = V.once or {}; V.once[id] = true end
            V.was[id] = on
        end
    end
    local keep = {}
    for _, r in ipairs(V.inbox) do
        local o = r.map == Game.map and Objs[r.id]
        local a = o and o.k == "vhs" and fresh(o)
        if not a then
            if r.map == Game.map and t - r.t < 10 then keep[#keep + 1] = r end           -- (not looked up yet)
        elseif t >= (V.quiet[r.id] or 0) and not V.was[r.id] then                        -- (else: both put it in at once)
            local l, me = loc_of(a), valid(Game.pawn) and loc_of(Game.pawn)
            -- (2.0.0, S3: in the first dream only for who is in the TV room with him. It starts the dream's end there - view
            -- turned to the TV, steel door, Huggy - and ran for friends still at the start. They have the tape too: their own turn)
            if not (l and me and dist(l, me) < (r.map == "MP_DreamOne_Main" and 1500 or V.NEAR)) then
                log("ch3: friend's tape in %s: too far away here", r.id)                 -- (the subtitles have no distance)
            elseif r.map == "MP_DreamOne_Main" and V.once and V.once[r.id] then
                log("ch3: friend's tape in %s: the dream's end runs here already", r.id)
            else
                V.quiet[r.id] = t + 4
                P.late(function()
                    local b = fresh(o)
                    if not b or Game.loading then return end
                    local ok = pcall(function() b:StartPlayingTape(true) end)            -- ATapePlayer::StartPlayingTape(bool bNotify)
                    log("ch3: friend's tape plays in %s here (%s)", r.id, ok and "ok" or "failed")
                end, "ch3 vhs")
            end
        end
    end
    V.inbox = keep
end
-- 1.9.8 (H5/H6, clips 15/16): DogDay's scene and chase in the Playhouse. BP_CutsceneTriggerVolume_C_1 starts the speech, the
-- level script shuts the prison and lets him loose 92.4 s later - both only for the player who walked in, both minus the
-- volume's StartTime (the game's own way to skip the speech after a death). So:
--  * who runs the scene says "c3dog <map> <seconds since its start>" every 2 s;
--  * a friend in the same room gets it at once at that second (the volume is grown over him for a moment: the game's own
--    trigger does the rest); a friend elsewhere only gets the StartTime: no scene, no shut door, he joins when he walks in;
--  * the first one through the last door ends it for the team (ledger, late joiners too): no DogDay starts or kills any more,
--    the planks still give way.
LS.DOG_KEY = "B " .. M_PLH .. ":DogDay_Passed"
LS.DG = { next = 0, rx = {}, RUN = { { "BP_Spline_C_2", "BP_DogDayMoveAlongSpline_C_1" }, { "BP_Spline_C_1", "BP_DogDay_Chase_C_2" },
    { "BP_Spline_C_3", "BP_DogDay_Chase_C_4" }, { "BP_Spline_C_4", "BP_DogDay_Chase_C_6" } } }
function LS.dog_over() return Ledger[LS.DOG_KEY] ~= nil end
function LS.dog_ref(a, n)
    local o = try(function() return a[(P.nm or tostring)(n .. "_ExecuteUbergraph_MP_Playhouse_Functionality_RefProperty")] end)
    return valid(o) and o or nil
end
Coop.on("c3dog", function(from, payload)
    local map, e = tostring(payload or ""):match("^(%S+) (%d+%.?%d*)$")
    if map == M_PLH then LS.DG.rx[from] = { e = tonumber(e), t = now() } end
end)
function LS.dog_join(st)                                         -- (late queue)
    local a = ls_actor()
    local vol = a and LS.dog_ref(a, "BP_CutsceneTriggerVolume_C_1")
    local l, v = valid(Game.pawn) and loc_of(Game.pawn), vol and loc_of(vol)
    local box = vol and try(function() return vol.CollisionComponent end)
    if not (l and v and valid(box)) or Game.loading or vol.bTriggered == true then return end
    local e = box:GetUnscaledBoxExtent()
    local function grow(x) return math.max(x, 1200) end
    local old = { X = e.X, Y = e.Y, Z = e.Z }
    vol.StartTime = st
    box:SetBoxExtent({ X = grow(e.X), Y = grow(e.Y), Z = grow(e.Z) }, true)
    local yes = vol.bTriggered == true
    box:SetBoxExtent(old, true)
    LS.DG.joined = yes
    log("ch3: friend's DogDay scene -> ours %s at %.0f s", yes and "started" or "did not start", st)
end
function LS.dog_tick()
    local D, t = LS.DG, now()
    if t < D.next then return end
    D.next = t + 0.25
    if Game.map ~= M_PLH then return end
    local a = ls_actor()
    local vol = a and LS.dog_ref(a, "BP_CutsceneTriggerVolume_C_1")
    local l = valid(Game.pawn) and loc_of(Game.pawn)
    if not (vol and l) then return end
    if D.w ~= LS.addr then D.w, D.on, D.t0, D.orig, D.off, D.try_at, D.said = LS.addr, vol.bTriggered == true, nil, nil, nil, nil, nil end
    local on = vol.bTriggered == true
    if on ~= D.on then
        D.on, D.orig, D.send_at = on, nil, 0
        D.t0 = on and t - (tonumber(vol.StartTime) or 0) or nil
        log("ch3: DogDay scene %s here", on and "started" or "reset")
    end
    if not LS.dog_over() and l.X < -1800 and l.X > -2600 and l.Y > 3900 and l.Y < 4800 and l.Z < -700 then
        send(LS.DOG_KEY, "1,9")                                  -- (",9": no level script handler behind it, LS.b_apply)
        stats.urgent = true
        log("ch3: DogDay chase passed here")
    end
    if LS.dog_over() then
        if D.orig then vol.StartTime, D.orig = D.orig, nil end
        if not on then                                           -- no scene any more, the planks break without it
            vol:SetActorEnableCollision(false)
            if a["AttackStarted?"] ~= true then a["AttackStarted?"] = true; log("ch3: DogDay is over for the team - way open") end
        end
        for _, r in ipairs(D.RUN) do
            local dog = LS.dog_ref(a, r[2])
            if dog and dog.IsActive == true then
                dog.IsActive = false                             -- (no kill: touch and spline jumpscare both ask for it)
                dog:SetActorHiddenInGame(true)
                P.late(function()
                    local a2 = ls_actor()
                    local sp = a2 and LS.dog_ref(a2, r[1])
                    if sp then sp:Deactivate() end
                end, "ch3 dog")
                log("ch3: DogDay is over for the team - %s stopped here", r[2])
            end
        end
        return
    end
    if on then
        if D.t0 and t >= (D.send_at or 0) and Coop.active() then
            D.send_at = t + 2
            Coop.send_event("c3dog", ("%s %.1f"):format(M_PLH, t - D.t0))
        end
        return
    end
    local best, who
    for id, r in pairs(D.rx) do
        if t - r.t < 6 and (not best or r.e + t - r.t > best) then best, who = r.e + t - r.t, id end
    end
    if not best then
        if D.orig then vol.StartTime, D.orig = D.orig, nil end
        return
    end
    local skip = tonumber(vol.ResetStartTime) or 0
    local st = math.min(best, skip > 0 and skip or 80)
    D.orig = D.orig or tonumber(vol.StartTime) or 0
    if st > (tonumber(vol.StartTime) or 0) then vol.StartTime = st end
    local inside = l.X > -1750 and l.X < -950 and l.Y > 15850 and l.Y < 17400 and l.Z < -300
    if inside and t >= (D.try_at or 0) then
        D.try_at = t + 3
        P.late(function() LS.dog_join(st) end, "ch3 dog")
    elseif not inside and not D.said then
        D.said = true
        popup_from(who, "met DogDay in the prison - go to them!", true)
    end
end
table.insert(P.Handlers.tick, function(dt, have)
    if Game.loading or not have or Game.dead or (P.quiet and P.quiet()) or not opt("sync_activations") then return end
    if Game.world_check and not Game.world_check() then return end
    pcall(LS.dog_tick)
    pcall(DoorCls.vhs_tick)
end)
pcall(function() local ok, err = pcall(require, "coop_boss3"); if not ok then log("coop_boss3: %s", tostring(err)) end end)   -- boss3 hook (shared monsters, coop_boss3.lua)
