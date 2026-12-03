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
local P = _G.PoppyCoop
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
local BATCH = 12          -- entries per network message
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
end
-- merge a received value; true = it is news (newer than what we knew)
local function merge(key, val)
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
    elseif k == "W" or k == "B" then
        local n, o2 = tonumber(tostring(val):match("^(%d+)")), tonumber(tostring(old or ""):match("^(%d+)"))
        if not n or (o2 and n <= o2) then return false end
    elseif k == "E" then
        if gen_rank(val) < 0 then return false end
        if old ~= nil and gen_rank(val) <= gen_rank(old) then return false end
    elseif old == val then return false end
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
    for i = 1, n, BATCH do
        Coop.send_event(EVENT, table.concat(Outbox, ";", i, math.min(n, i + BATCH - 1)))
    end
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
        local c = a[name]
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
        pcall(RegisterHook, cpath .. ":" .. ev, function(ctx)
            pcall(function() DoorCls.pole_pw[ctx:get():GetAddress()] = on end)   -- (guarded: never raise in a hook)
        end)
    end
end
function DoorCls.pole_read(a)
    local c = a.PoleRotatorComp
    if not valid(c) then return nil end
    local r = c:K2_GetComponentRotation()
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
        local c = a[name]
        if valid(c) then c:StartMovement(0, true) end
    end
end
local function bp_event(ev)
    return function(a)
        local fn = a[ev]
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
    { cls = "BP_Car_C", maps = { M_HSH }, verified = true, read = function(o, a) return a.Finished == true end,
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
    [M_SCH] = { cls = "1_Functionality_School_Proto4_2_C", busy = { "IsTeacherChaseActive" }, flags = {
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
    { cls = "SimulatedHandInteractable", k = "sim" },   -- doors, buttons, cabinets, switchboxes, cutouts
    { cls = "BP_Lever_C", k = "lever" },
    { cls = "GenericHandScanner", k = "scan" },
    -- (only battery receivers: GeneratorBase / BP_GeneratorReceiver_C / SteamBlockerReceiver are ReceiverBase too)
    { cls = "ReceiverBase", k = "recv", allow = { BP_ReceiverNew_C = true } },
    { cls = "Item", k = "item" },                      -- world pickups (BP_InventoryItem_C, BP_VHS_Tape_C...)
    { cls = "CheckpointTrigger", k = "cp" },
    -- 1.8.4: batteries lying somewhere (where they came to rest: Y) and green receivers powered by the green hand (W)
    { cls = "BP_PickUpBattery_C", k = "batt" },
    -- 1.8.5: other things players carry / drag around in puzzles: same rest-position + carried sync as batteries
    -- (all HandInteractable: IsAttachedToHand; K2_SetActorLocation(AndRotation) like the batteries)
    -- (only HandInteractable classes - IsAttachedToHand checked in a live dump 2026-12-02)
    { cls = "BP_PickUp_C", k = "batt" }, { cls = "BP_Power_Cube_C", k = "batt" }, { cls = "BP_GeneratorPlug_C", k = "batt" },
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
    -- 1.8.6: everything players drag with the hand (BP_Pull_C: blocks to climb on, tables, cabinets, barrels -
    -- HandInteractable, FindAllOf includes the subclasses): like batteries (dragged live BT, rest Y)
    { cls = "BP_Pull_C", k = "batt" },
    { cls = "BP_GreenReceiverBasic_C", k = "green" },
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
    if kind == "R" then return opt("sync_power", false) end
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
    if not lvl or name:match("_21474%d%d%d%d%d$") then return false, short, cls end   -- spawned at runtime: differs per game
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
local function loc_of(a)
    local l = try(function() return a:K2_GetActorLocation() end)
    if not l then return nil end
    return { X = l.X, Y = l.Y, Z = l.Z }
end

local function read_state(o)
    local a = o.a
    if o.k == "sim" then
        local u, lk = a.CurUses, a.bLocked
        return { u = tonumber(u) or 0, lk = lk == true }
    elseif o.k == "lever" then return { up = a["Up?"] == true }
    elseif o.k == "scan" then
        local pw, sc = a.bIsPowered, a.bScanCompletedOnce
        return { pw = pw == true, sc = sc == true }
    elseif o.k == "recv" then return { hp = a.HasPower == true }
    elseif o.k == "batt" then
        local l = a:K2_GetActorLocation()               -- AActor::K2_GetActorLocation() (no params)
        if not l then return nil end
        local r = a:K2_GetActorRotation()               -- AActor::K2_GetActorRotation() (no params)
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
            local c = a[o.rec.comp]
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
            if n % 2 ~= (o.seen.u or 0) % 2 and o.want_par ~= n % 2 then
                o.want_par, o.tries, o.next_try, o.last_u = n % 2, 0, 0, o.seen.u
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
        o.l_quiet = now() + 4                 -- (our own read of this flip is no news: no echo)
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
        if o.cls == "BP_ReturnToDraggable_C" then DoorCls.hold_set(o, to) end
        if o.seen.pos and dist(o.seen.pos, to) < 20 then return end
        local a = fresh(o)
        if not a then return end
        o.h_quiet, o.home, o.h_last = now() + 3, to, to
        if o.cls == "BP_PuzzlePlatform_C" then
            local t = a.Timeline
            if valid(t) then t:SetPlaybackPosition(math.max(0, to.X / 1000), true, true) end
        else
            a.HorizontalDistance, a.VerticalDistance = to.X, to.Y
        end
        stats.applied = stats.applied + 1
        if now() >= (o.h_log or 0) then o.h_log = now() + 5; log("ch3: friend's %s moved here", o.id) end   -- (live: many)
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
        local x, y, z, rp, ry, rr = tostring(v):match("^(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),?(%-?[%d.]*),?(%-?[%d.]*),?(%-?[%d.]*)$")
        if not x or o.seen.held or now() - (o.y_sent_at or -100) < 3 then return end   -- (both at once: ours stays)
        local to = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
        local rot = tonumber(ry) and { Pitch = tonumber(rp) or 0, Yaw = tonumber(ry), Roll = tonumber(rr) or 0 }
        if o.seen.pos and dist(o.seen.pos, to) < 3 and not rot then return end
        local a = fresh(o)
        if not a then return end
        if rot then a:K2_SetActorLocationAndRotation(to, rot, false, {}, true)
        else a:K2_SetActorLocation(to, false, {}, true) end   -- AActor::K2_SetActorLocation(loc, sweep, hit, teleport)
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
        if o.seen.act or first or W_NOT_LIVE then return end   -- (timed: an old one is never replayed - load / catch-up)
        local a = fresh(o)
        local c = a and a.GreenPowerReceiver
        if not valid(c) then return end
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
    o.a:AttemptActivate(true)                 -- ASimulatedHandInteractable::AttemptActivate(bool bForce)
    stats.applied = stats.applied + 1
end
-- doors: open/closed like the friend's (parity of the uses), one try per DOOR_RETRY s, DOOR_TRIES at most
local function retry_door(o, cur, t)
    if cur.u % 2 == o.want_par then o.want_par = nil; return end
    if cur.u ~= (o.last_u or cur.u) then o.tries = 0 end
    o.last_u = cur.u
    if o.tries >= DOOR_TRIES then log("ch3: door %s does not follow (uses %d) - given up", o.id, cur.u); o.want_par = nil; return end
    if t < (o.next_try or 0) or Acts >= MAX_ACT then return end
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
        if o.toggle then
            -- a door changed here: its state differs from the team's -> the next value (odd = open)
            local L = tonumber(Ledger["U " .. o.id]) or 0
            if cur.u ~= s.u and cur.u % 2 ~= L % 2 then send("U " .. o.id, L + 1); stats.urgent = true end   -- (1.8.5: out now)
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
        if now() < (o.bt_until or 0) then o.home = cur.pos; return end   -- (a friend carries it: theirs, not news)
        -- 1.8.5: let go of (put into a socket / dropped): the exact transform goes out NOW
        if s.held and not cur.held then
            local r = cur.rot or { 0, 0, 0 }
            send("Y " .. o.id, ("%.0f,%.0f,%.0f,%.0f,%.0f,%.0f"):format(cur.pos.X, cur.pos.Y, cur.pos.Z, r[1], r[2], r[3]))
            o.y_sent_at, o.home, stats.urgent = now(), cur.pos, true
            log("ch3: battery %s let go here", o.id)
            return
        end
        -- came to rest somewhere new (not in a hand, not moving any more): tell the friends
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
            if field_on("L") and now() >= (o.l_quiet or 0) and o.reads > 3 and Ledger["L " .. o.id] ~= v then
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
local NO_SYNC = { ["MP_FinalEncounter_Functionality:BP_InteractableButton_C_0"] = true }
local function kind_on(kind)
    if kind.maps and not kind.maps[Game.map] then return false end
    if kind.k == "item" then return opt("sync_inventory") or opt("sync_destroy") end
    if kind.k == "cp" then return opt("share_checkpoints") end
    if not opt("sync_activations") then return false end
    if kind.k == "recv" then return field_on("R") end   -- (sync_power off: nothing to read or send)
    if kind.k == "mov" then return field_on("M") and (kind.rec.verified or opt("sync_doors_exp", false)) end
    if kind.k == "ride" then return opt("sync_rides") or opt("sync_rides_exp", false) end
    return true
end
local function scan_step()
    if not KINDS.partial then
        local n = 0
        repeat
            ScanAt, n = ScanAt % #KINDS + 1, n + 1
        until kind_on(KINDS[ScanAt]) or n >= #KINDS
    end
    KINDS.partial = nil
    local kind = KINDS[ScanAt]
    if not kind_on(kind) then return end
    if P.crumb then P.crumb("ch3: scan " .. kind.cls) end
    local all = try(function() return FindAllOf(kind.cls) end) or {}
    -- (caches per CLASS: several mover classes share the kind "mov")
    local verify = #all ~= Counts[kind.cls]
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
                    if id and NO_SYNC[id] then id = false end
                    if id and DoorCls.is(cls) then DoorCls.ids[id] = true end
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
                    if kind.k == "cp" then o.cpid = tonumber(try(function() return a.CheckpointID end)); o.loc = loc_of(a) end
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
local function apply_tag(t, v, from)
    if v ~= "1" or state_tag(t) then return true end
    local also = TAG_ALSO[t] == Game.map
    if tag_map(t) ~= Game.map and not also then return true end   -- another area: applied when we get there
    if also and lock_state() ~= false then return false end      -- boss fight / level script not read yet: later
    local gs = game_state()
    if not gs or TagSeen == nil then return false end
    if TagSeen[t] then return true end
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
    if id == 2 and map == "MP_FinalEncounter_Main" then return 1000 end
    return id
end
-- the checkpoint ids of each area (walkthrough 2026-11-28/29) - "is ours in this area?" must not depend on its
-- trigger being streamed in right now (an unloaded part of the area would look like another area)
local CP_IDS = { MP_IntroTunnels_Main = "1 2 3 4", MP_Dome_Main = "5 6 12 18 29 36 37", MP_GasProductionZone_Main = "7 8 9 10 40",
    MP_DreamOne_Main = "13", MP_HomeSweetHome_Main = "14 15 16 17", MP_School_Main = "19 20", MP_Bridge_Main = "21 22",
    MP_Playhouse_Main = "23 24 25 26 27 28", MP_CounselorsOffice_Main = "30 31 32 33 34 35", MP_FinalEncounter_Main = "2" }
local function cp_in_map(map, id)
    local ids = CP_IDS[map]
    if not ids then return cp_obj(id) ~= nil end  -- (an area we don't know: its triggers that are loaded now)
    return (" " .. ids .. " "):find(" " .. tostring(id) .. " ", 1, true) ~= nil
end
-- may the friend's checkpoint id replace ours (cur)? true / false + why
local function cp_take(map, cur, id)
    if not cp_in_map(map, cur) then return true end   -- ours belongs to another area: theirs is always better
    if cp_rank(map, id) > cp_rank(map, cur) then return true end
    return false, ("ours (%d) is as far or further in the story"):format(cur)
end
local function apply_cp(map, id, from)
    if not opt("share_checkpoints") or not id or map ~= Game.map then return true end   -- (taken when we get to that map)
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
    gs:SetCheckpointID(id)                        -- APlaytimeGameState::SetCheckpointID(uint8 CheckpointID) (never ReloadFromCheckpoint)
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
    local id = tonumber(try(function() return gs:GetCheckpointID() end))
    local map = Game.map
    if not id or not map or map == "?" then return end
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
        local fn = a[d.scan]
        if P.crumb then P.crumb("ch3: level script " .. d.scan) end
        if fn then fn(a); stats.applied = stats.applied + 1; log("ch3: friend's scan %s -> level script %s()", id, d.scan) end
    end
    for _, f in ipairs(d.flags) do
        local n, ev = f[1], f[2]
        if ev and not LS.done[n] and Ledger[ls_key(n)] == "1" and LS.seen and not LS.seen[n] then
            LS.done[n] = true                     -- once per world, set BEFORE the call (an arity error aborts it)
            if a[n] ~= true then                  -- (read right before: our game may have done it meanwhile)
                local fn = a[ev]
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
        local v = a[n]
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
LS.B = { hooked = {}, arity = {}, applying = false, done = {}, pend = {}, world = nil, quiet = {} }
LS.B_WANT = { "On Powered__", "OnReceive__", "GreenReceiverActivated__", "Hand Scanner Pressed", "OnButtonPressed_Event",
    "On Power Finished__",
    -- 1.8.5: Playhouse pressure plates (a friend standing on one counts here too), GPZ generator story steps
    "PlateActivated__", "PlateDeactivated__", "On Generator Overcharged__", "Gas Transformed__" }   -- (not levers / buttons: FlipUp / AttemptActivate on the friend run their handlers already)
function LS.b_wanted(fn)
    if Game.map == M_FIN then return false end                          -- (the boss fight runs per player)
    if Game.map == M_OFF and fn:find("OnReceive__", 1, true) then return false end   -- (Office: batteries go in and out)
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
    for _, fn in ipairs(names) do
        if LS.b_wanted(fn) then
            local map = Game.map
            local nargs_fn = function(...) return select("#", ...) end
            local ok = pcall(RegisterHook, cpath .. ":" .. fn, function(ctx, ...)
                -- 1.8.5: fully guarded - an error raised in a hook becomes a C++ exception through ProcessEvent
                -- (player crash 0xe06d7363 in 1.8.4). Quiet window: the hook of a handler WE called (or one that
                -- just ran) can fire after our call returned - that echoed the event back and forth.
                local n = nargs_fn(...)
                pcall(function()
                    B.arity[fn] = n
                    local t = now()
                    if B.applying or Game.map ~= map or t < (B.quiet[fn] or 0) then return end
                    B.quiet[fn] = t + 3
                    local key = "B " .. map .. ":" .. fn
                    local cnt = (tonumber(tostring(Ledger[key] or ""):match("^(%d+)")) or 0) + 1
                    B.done[key] = cnt
                    send(key, ("%d,%d"):format(cnt, n))
                    log("ch3: level script event here: %s (%d params)", fn, n)
                end)
            end)
            if ok then n = n + 1 end
        end
    end
    log("ch3: level script events hooked in %s: %d", tostring(Game.map), n)
end
-- 1.8.5: pressure plates are "someone stands on it NOW": never replayed when arriving in the area, and not when
-- OUR plate already is in that state (we stand on it: their "left it" must not release it under us)
function LS.b_skip(fn, arrive)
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
function LS.b_apply(a)
    local B = LS.B
    if LS.busy == true then return end                                   -- (not during a scripted sequence)
    if B.world ~= LS.addr then                                          -- arrived in this area: the team's events
        B.world = LS.addr
        for key in pairs(Ledger) do if key:sub(1, 2) == "B " then B.pend[key] = true end end
        B.arrive = true
    end
    local arrive = B.arrive
    B.arrive = nil
    for key in pairs(B.pend) do
        B.pend[key] = nil
        local map, fn = key:match("^B ([^:]+):(.+)$")
        local n, ar = tostring(Ledger[key] or ""):match("^(%d+),(%d+)$")
        n, ar = tonumber(n), tonumber(ar)
        if map == Game.map and n and n > (B.done[key] or 0) then
            B.done[key] = n
            local skip = LS.b_skip(fn, arrive)
            if skip then
                log("ch3: friend's level script event %s skipped (%s)", fn, skip)
            elseif ar == 0 and try(function() return a[fn] end) then
                B.quiet[fn] = now() + 5                 -- (its hook may fire after the call: no echo)
                B.applying = true
                local ok = pcall(function() a[fn](a) end)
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
    if opt("sync_lsevents", true) and opt("sync_activations") then LS.b_hook(a); LS.b_apply(a) end
    local cur = {}
    for _, f in ipairs(d.flags) do cur[f[1]] = a[f[1]] == true end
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
local function read_dome_state(gs, arrival)
    local d = try(function() return gs:GetDomeState() end)   -- APlaytimeGameState::GetDomeState()
    d = tonumber(d)                           -- (try may return nothing: tonumber() needs an argument)
    if not d then return false end
    local L = tonumber(Ledger["D dome"])
    if d > (L or 0) then send("D dome", d); return false end
    if not L or L <= d then return false end
    if not story_ok(arrival) then wait_note(L); return false end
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
    local fn = a[o.rec.ev]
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
                        local c = try(function() return a[part] end)
                        if valid(c) then c:K2_DestroyComponent(a); n = n + 1 end   -- K2_DestroyComponent(UObject*): the owner
                    end
                    local box = try(function() return a.Box end)
                    if valid(box) and n > 0 then box:SetCollisionEnabled(0) end    -- (no second pick-up)
                    if n > 0 then log("ch3: capsule %s emptied (%s is in the team)", a:GetFName():ToString(), item) end
                end
            end
        end
    end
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
        local fn = try(function() return pawn[ev] end)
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
local function area_tp(name, map, hops)
    local gt = P.game_time and P.game_time() or now()
    if AreaTp and not AreaTp.arrived and gt - AreaTp.t < 10 then return true end   -- already on the way
    local cur, want = MAP_IDX[Game.map], MAP_IDX[map]
    local pawn = Game.pawn
    if not (cur and want) or cur == want or not valid(pawn) then return false end
    local me = loc_of(pawn)
    local best, bscore, bd, blv = nil, math.huge, math.huge, nil
    for _, a in ipairs(try(function() return FindAllOf("BP_LevelTransitionTrigger_C") end) or {}) do
        if valid(a) then
            local full = try(function() return a:GetFullName() end) or "Default__"
            local lv = not full:find("Default__", 1, true) and tonumber(try(function() return a.LevelToLoad end))
            if lv and lv ~= cur then
                local score = (lv == want and 0) or ((lv == HUB and cur ~= HUB) and 1)
                    or (math.abs(lv - want) < math.abs(cur - want) and 10 + math.abs(lv - want)) or nil
                local l = score and loc_of(a)
                local d = l and dist(l, me) or math.huge
                if l and (score < bscore or (score == bscore and d < bd)) then best, bscore, bd, blv = l, score, d, lv end
            end
        end
    end
    if not best then return false end
    if P.crumb then P.crumb("ch3: area teleport") end
    pawn:K2_SetActorLocation({ X = best.X, Y = best.Y, Z = best.Z }, false, {}, true)
    pcall(function() pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
    AreaTp = { name = name, map = map, from = me, from_map = Game.map, expect = MAPS[blv + 1], t = gt, hops = hops or 0 }
    log("ch3: going to %s's area %s through the transition to %s", name, map, tostring(MAPS[blv + 1]))
    if P.popup then pcall(P.popup, ("Going to %s's area..."):format(name)) end
    return true
end
P.ch3_area_tp = function(name, map) return area_tp(name, map, 0) end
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
        if a.from and valid(pawn) then pawn:K2_SetActorLocation({ X = a.from.X, Y = a.from.Y, Z = a.from.Z }, false, {}, true) end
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
        if not tonumber(id) or tonumber(id) >= GEN_N or not opt("sync_generators", false) then return end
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
        LS.B.pend[key] = true
        return
    elseif not FIELDS[kind] then return end
    if not merge(key, val) then return end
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
        if o and o.seen then apply_obj(o, kind) end    -- not loaded yet: done when it is first seen
        W_NOT_LIVE = nil
        -- 1.8.5: a friend's door opens here right away (not on the next read of its slice: up to 1 s later)
        if kind == "U" and r.live and o and o.seen and o.k == "sim" and fresh(o) then
            local u = tonumber(o.a.CurUses)
            if u then retry_uses(o, { u = u }, now()) end
        end
        return
    end
    if not handle(kind, val, id, r.live and r.from or nil) then Pending[#Pending + 1] = key end
end

-- a friend joins: tell them everything that happened so far (in order)
table.insert(P.Handlers.join, function(id)
    local batch = {}
    for _, key in ipairs(Order) do
        batch[#batch + 1] = entry_of(key)
        if #batch >= BATCH then Coop.send_to(id, EVENT, "!" .. table.concat(batch, ";")); batch = {} end
    end
    if #batch > 0 then Coop.send_to(id, EVENT, "!" .. table.concat(batch, ";")) end
    if #Order > 0 then log("ch3: sent %d world changes to player %d", #Order, id) end
end)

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
    if not have or Game.loading then return end
    if P.quiet and P.quiet() then return end
    local n = 0
    while InHead <= InTail and n < INBOX_PER_TICK do
        local r = Inbox[InHead]
        Inbox[InHead], InHead = nil, InHead + 1
        receive(r)
        n = n + 1
    end
    if InHead > InTail and InTail > 0 then InHead, InTail = 1, 0 end   -- empty: the indices start over
    if Game.dead then return end
    if opt("sync_activations") then pcall(DoorCls.bat_tick, dt); pcall(DoorCls.aim_tick); pcall(DoorCls.hold_tick) end   -- 1.8.5: batteries / pole aim of friends
    dt = dt or 0
    timer_scan, timer_poll, timer_obj = timer_scan + dt, timer_poll + dt, timer_obj + dt
    local step = ScanFast > 0 and SCAN_FAST or SCAN_STEP
    -- 1.8.7: whatever is waiting goes out at the next frame (level script events, hooks), not at the next read
    if #Outbox > 0 and now() - (stats.flushed or 0) >= 0.05 then stats.flushed = now(); flush() end
    if timer_scan < step and timer_poll < POLL and timer_obj < Slice.step then return end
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
    if timer_poll >= POLL then timer_poll = 0; poll(now()) end
end)

-- level loaded / respawned (in place or by a reload) / unloading: every object is new again (it gets the shared
-- state when it's seen), story tags / inventory / checkpoint are read afresh and the friends' progress is
-- applied again (the game may have reset what came from them to the checkpoint's save)
local function reset_world()
    Objs, NameAt, ShortAt, Counts, RecentGone, PathOf = {}, {}, {}, {}, {}, {}
    KINDS.partial = nil
    Slice.list, Slice.i = nil, 0
    ScanFast = 14             -- ~two rounds of what an area has (switched-off / other-area kinds cost no step)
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
table.insert(P.Handlers.state, function()
    local out = ""
    pcall(function()
        -- (every carryable each time: carried() keeps each one's previous position; the attached one wins)
        local best, bestv
        for id, o in pairs(Objs) do
            if o.k == "batt" then
                local a = fresh(o)
                local c = a and DoorCls.carried(o, a)
                if c and (not best or c == "attached") then
                    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
                    best, bestv = c, (" BT=%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%s"):format(l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, id)
                    P.CH3.bat_at = { X = l.X, Y = l.Y, Z = l.Z, t = now() }   -- 1.8.7: for the figure (coop_fig3 "LB=1")
                end
            end
        end
        out = bestv or ""
    end)
    return out
end)
-- is this battery / carryable in OUR hand? IsAttachedToHand() read false in one live hold test (2026-12-02), so
-- also: attached to a hand actor, or moving right next to us (nobody else moves our copy - the friend's copy only
-- moves while THEY carry it: o.bt_until). Sets o.carry_until for the rest/release logic (read_one).
function DoorCls.carried(o, a)
    local t = now()
    local l = a:K2_GetActorLocation()
    local prev = o.bt_prev
    o.bt_prev = l and { X = l.X, Y = l.Y, Z = l.Z }
    local held = a:IsAttachedToHand() == true
    if not held then
        local par = a:GetAttachParentActor()                       -- AActor::GetAttachParentActor() (no params)
        held = valid(par) and par:GetFName():ToString():find("Hand", 1, true) ~= nil
    end
    local attached = held
    if not held and l and prev and t >= (o.bt_until or 0) and t - (o.y_applied or -100) > 1.5
       and PawnLoc and dist(l, PawnLoc) < 350 then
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
                        out = (" GT=%.0f,%.0f,%s"):format(y:K2_GetComponentRotation().Yaw, pm:K2_GetComponentRotation().Pitch, id)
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
function DoorCls.turret_tick()
    local pc = Game.pc
    local pca = valid(pc) and pc:GetAddress()
    if not pca then return end
    for _, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        local yw, pt, id
        if type(s) == "string" then yw, pt, id = s:match(" GT=(%-?%d+),(%-?%d+),(%S+)") end   -- (not "x and match": keeps 1 value)
        if id and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            local o = Objs[id]
            local a = o and o.k == "turret" and fresh(o)
            local ctl = a and a.Controller
            if a and not (valid(ctl) and ctl:GetAddress() == pca) then          -- (never the one WE sit in)
                local y, pm = a.YawMesh, a.PitchMesh
                if valid(y) and valid(pm) then
                    local r1, r2 = y:K2_GetComponentRotation(), pm:K2_GetComponentRotation()
                    y:K2_SetWorldRotation({ Pitch = r1.Pitch, Yaw = tonumber(yw), Roll = r1.Roll }, false, {}, true)
                    pm:K2_SetWorldRotation({ Pitch = tonumber(pt), Yaw = tonumber(yw), Roll = r2.Roll }, false, {}, true)
                end
            end
        end
    end
end
DoorCls.aim = { shown = {}, next = 0 }
-- 1.8.7: the Intro hanging platform (BP_ReturnToDraggable_C) runs back every frame while no hand of THIS player
-- holds it (its tick sets the velocity to -max - ResetTime / MaxHorizontalSpeed don't stop it, checked live): while
-- a friend pulls it, their position is set again every frame (the tick then moves it back ~1 frame: ~30 cm).
-- The puller repeats the position every second while it is out, so a held platform stays out here; after 2.5 s
-- without news (or the friend's at 0) ours is let go and runs back like theirs.
DoorCls.held = {}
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
        if a then a.HorizontalDistance, a.VerticalDistance = o.h_hold.X, o.h_hold.Y
        else DoorCls.held[id] = nil end
    end
end
-- 1.8.6: rail-pulled parts (rocket pad, HSH platform) follow the puller live: every 0.15 s (from aim_tick) the
-- position goes out when it moved since the last send - not while a friend's position is being applied (h_quiet)
function DoorCls.slide_tick()
    if not field_on("H") then return end
    for id, o in pairs(Objs) do
        if o.k == "slide" and now() >= (o.h_quiet or 0) then
            local a = fresh(o)
            local cur = a and read_state(o)
            if cur and cur.pos then
                local last = o.h_last or o.home
                if not last then o.h_last = cur.pos
                elseif dist(cur.pos, last) > 12 or (o.cls == "BP_ReturnToDraggable_C" and now() - (o.h_sent or 0) >= 1
                        and (math.abs(cur.pos.X) > 12 or math.abs(cur.pos.Y) > 12)) then
                    o.h_last, o.home, o.h_sent = cur.pos, cur.pos, now()
                    -- (the return platform: a counter behind, so the repeat isn't dropped as "same value")
                    local seq = ""
                    if o.cls == "BP_ReturnToDraggable_C" then o.h_seq = (o.h_seq or 0) + 1; seq = "," .. o.h_seq end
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
    pcall(DoorCls.turret_tick)
    pcall(DoorCls.slide_tick)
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
function DoorCls.bat_tick(dt)
    local t = now()
    for _, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        if type(s) == "string" and s:find(" BT=", 1, true) and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            local x, y, z, p, yw, r, id = s:match(" BT=(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%S+)")
            local o = id and Objs[id]
            local a = o and o.k == "batt" and fresh(o)
            if a and not a:IsAttachedToHand() then
                local T = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
                local q = (t < (o.bt_until or 0) and o.btp) or T          -- (a new carry starts where it is)
                local k = math.min(1, (dt or 0.016) * 15)          -- (smooth the 20 Hz samples)
                o.btp = { X = q.X + (T.X - q.X) * k, Y = q.Y + (T.Y - q.Y) * k, Z = q.Z + (T.Z - q.Z) * k }
                o.bt_until = t + 1.5
                a:K2_SetActorLocationAndRotation(o.btp, { Pitch = tonumber(p), Yaw = tonumber(yw), Roll = tonumber(r) }, false, {}, true)
            end
        end
    end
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
    tag_map = tag_map, LS = LS, Dome = Dome,
    -- 1.8.2: CatNap is beaten and we are in the GPZ = the ending sequence (it sets the player "not alive" for its
    -- fades: no death, no spectator camera there)
    in_ending = function() return Game.map == M_GPZ and TagSeen ~= nil and TagSeen["Playtime.GPZ.CatnapDefeated"] == true end,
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
