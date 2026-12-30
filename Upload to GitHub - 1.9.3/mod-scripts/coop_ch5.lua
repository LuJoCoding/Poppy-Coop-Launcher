-- PoppyCoop - Chapter 5: items, checkpoints, story tags, popups, GrabPack hands on the friends' figures
--
-- Chapter 5 runs its world on gameplay tags, set from C++ where UE4SS hooks can't see them. So instead of
-- hooking calls we WATCH the state about once a second and send what changed.
-- 1.9.5: the OBJECTS (doors, levers, power, puzzle parts: tags on their NotifyReceiverComponent) are shared by
-- coop_ch5w.lua now ("w5" messages). Here are only:
--   * items        - the inventory (keys, notes, tapes, collectibles, hands)
--   * checkpoints  - (1.8.9) a checkpoint one player reaches is triggered in every game that is in the SAME level
--                    (Checkpoint:Trigger(), the game's own save)
--   * game tags    - global progress flags in GameTagsSubsystem (off by default, see SYNC_GAME)
-- Message "c5": "[!]+I item;+C checkpoint level;+G tag;..." ("!" = catch-up for a late joiner). Players with an older
-- version also send "+L object tag" in it: handed to coop_ch5w.lua.
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
if not P or P.CHAPTER ~= 5 then return end
-- 12-18 (core): spawned-at-run-time actor names end in a 10-digit number that counts DOWN from 2147483647 - after ~1.5 h
-- it no longer starts with 21474. Same rule as P.spawned_name (coop_world): any _2xxxxxxxxx ending, UAID names excluded.
local function c5_spawned(s) return s:match("_2%d%d%d%d%d%d%d%d%d$") ~= nil and not s:find("UAID_", 1, true) end
local Coop, log, valid, try, Cfg = P.Coop, P.log, P.valid, P.try, P.Config

local function on(v, def) if v == nil then return def end return v == true or v == "true" end
-- 1.9.3: story flags OFF unless sync_story=true. Once GrantGameTag worked (1.9.2) it softlocked Lily's section:
-- a flag like "Sequence.Level09.DoOnceCrumpetsDelivered" says a sequence already ran - in the friend's game it
-- never did, so nothing it does (Lily, doors, progress) ever happened there. Flags were also re-applied after every
-- reload (flags from further ahead on an earlier checkpoint) and removals were shared (undoing real progress).
local SYNC_GAME = on(Cfg.sync_story, false)
local SYNC_ITEMS = on(Cfg.sync_inventory, true)   -- 1.7.5: picked-up items (keys, notes, tapes, collectibles, hands)
local SYNC_CPS = on(Cfg.sync_checkpoints, true)  -- 1.8.9: shared checkpoints
local POLL = 1.0                         -- seconds between state reads
local MAX_SEND = 80                      -- changes sent per read at most; the rest follows with the next read
local INBOX_MAX, INBOX_PER_TICK = 600, 20   -- received entries: waiting at most / handled per frame
local ITEMS_PER_TICK = 2                 -- items put into the inventory per frame
local PENDING_MAX, PENDING_TTL = 200, 120   -- entries that can't be applied yet: at most / for how long (s)
local POPUPS = on(Cfg.popups, true)

-- 1.9.2: LevelStreaming.* = which map pieces are loaded around THAT player - granting it to a friend somewhere
-- else could stream their floor away
-- 1.9.3: never sequence flags / do-once guards / "already fired" markers (see SYNC_GAME)
local GAME_SKIP = { "^Tutorial%.", "^UI%.", "^Debug%.", "^LevelStreaming%.", "^Sequence%.", "[Dd]o[Oo]nce", "[Ff]ired" }
local function wanted_game(tag)
    if #tag > 100 or not tag:match("^%a[%w_%.%-]*$") then return false end
    for _, p in ipairs(GAME_SKIP) do if tag:find(p) then return false end end
    return true
end

local function tag_list(container)
    local out = {}
    pcall(function() container.GameplayTags:ForEach(function(_, e) out[#out + 1] = e:get().TagName:ToString() end) end)
    return out
end
local function as_set(l) local s = {} for _, v in ipairs(l) do s[v] = true end return s end
local function tagarg(t) return { TagName = FName((P.nm or tostring)(t)) } end
-- an object again by its path, never through a kept wrapper (its area may have streamed out: even IsValid() on a
-- freed object can crash, and pcall doesn't catch that); nil = gone, or another object is there now
local function again(path, addr)
    local o = try(StaticFindObject, path)
    if not valid(o) or try(function() return o:GetAddress() end) ~= addr then return nil end
    return o
end
-- Fresh actors for THIS frame, cheaply (1.9.5 playtest). In this Unreal 5.6 build StaticFindObject of a level object
-- costs about 2.8 ms (measured: 698 calls in 2 s wall time, found or not), FindAllOf 7-13 ms: "again()" on every
-- object read made the mod take 20 ms of every frame in level 09. GameplayStatics:GetAllActorsOfClass with a NATIVE
-- class (/Script/..., never unloaded) is cheap (09: 121 MobSaveActorBase in 1 ms, 9 receivers in < 0.1 ms) and
-- returns only live actors. The address map is used in the frame it was made ONLY (Fresh.tick clears it): a wrapper
-- kept longer can point at a freed object after a streaming GC (IsValid on it crashes UE4SS).
local Fresh = { maps = {}, cls = {}, nat = {}, size = {} }
P.C5F = Fresh
function Fresh.tick() Fresh.maps = {} end
-- the cached native class object (native classes live for the whole game)
function Fresh.class(path)
    local c = Fresh.cls[path]
    if c == nil then
        c = try(StaticFindObject, path)
        if not (valid(c) and (try(function() return c:GetFullName() end) or ""):match("^Class /Script/")) then c = false end
        Fresh.cls[path] = c
    end
    return c or nil
end
-- "/Script/Module.Class" of the nearest native class of an actor (cached by its class name)
function Fresh.native_of(a)
    local c = try(function() return a:GetClass() end)
    local first = c and try(function() return c:GetFName():ToString() end)
    if not first then return nil end
    if Fresh.nat[first] ~= nil then return Fresh.nat[first] or nil end
    local res = false
    for _ = 1, 16 do
        if not valid(c) then break end
        local f = try(function() return c:GetFullName() end) or ""
        local p = f:match("^Class (/Script/[%w_]+%.[%w_]+)$")
        if p then res = p; break end
        c = try(function() return c:GetSuperStruct() end)
    end
    Fresh.nat[first] = res
    return res or nil
end
-- address -> live actor of that native class (and its children), made once per frame. nil = can't be asked now
-- (no pawn / no class): the caller falls back to its slow lookup
function Fresh.of(path)
    local m = Fresh.maps[path]
    if m ~= nil then return m or nil end
    Fresh.maps[path] = false
    local gs, pawn, c = P.SafeUE and P.SafeUE.gameplay_statics and P.SafeUE.gameplay_statics(), P.Game and P.Game.pawn, Fresh.class(path)
    if not (gs and c and valid(pawn)) then return nil end
    local t = _G.POUT()                            -- (12-24: a new table per call stayed in memory for ever with all its actors: 100 MB a minute in level 10)
    if not pcall(function() gs:GetAllActorsOfClass(pawn, c, t) end) then return nil end
    m = {}
    for i = 1, #t do
        pcall(function() local a = t[i]:get(); m[a:GetAddress()] = a end)
    end
    Fresh.maps[path] = m
    Fresh.size[path] = #t                          -- (a broad class, e.g. StaticMeshActor: thousands; callers read those less often)
    return m
end
-- the live actor at addr: actor / false = gone / nil = can't be asked now
function Fresh.actor(path, addr)
    local m = path and addr and Fresh.of(path)
    if not m then return nil end
    return m[addr] or false
end
table.insert(P.Handlers.tick, 1, function() Fresh.tick() end)
table.insert(P.Handlers.restart, function() Fresh.tick() end)
table.insert(P.Handlers.unload, function() Fresh.tick() end)
local CP_CLASS = "/Script/NotifyInteractables.Checkpoint"       -- (read in the game: the checkpoints' native class)

-- "05_LabsRAD_Main" / "05-02_LabsRAD_Biolab" -> 5
local function level_no(map) return tonumber(tostring(map or ""):match("^(%d+)")) end
local function my_map() return P.Game and P.Game.map or "?" end
local function friend_map(from)
    local pl = from and P.Net.players[from]
    local s = pl and pl.state
    return type(s) == "string" and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") or nil
end
-- 1.9.5: one player only answers a joiner (every player sent his whole list): the lowest id whose game is really
-- there, the joiner himself not counted (a number can be given out again)
function P.answers(joiner)
    local t = P.game_time and P.game_time() or os.clock()
    for id, pl in pairs(P.Net.players or {}) do
        if id ~= joiner and id < (P.Net.myid or -1) and pl.state_time and t - pl.state_time < 3 then return false end
    end
    return true
end

-- state -------------------------------------------------------------------------------------------------
local GameSeen = nil  -- set of game tags at the last read
local Ledger = {}     -- "I <path>" / "G <tag>" -> { map = level it happened in (nil = unknown) }: what the team has
local Order = {}      -- ledger keys in the order they first happened
local LEDGER_MAX = 600
local stats = { sent = 0, applied = 0, pending = 0 }
local timer = 0
local function remember(key, map)
    if Ledger[key] then return end
    if #Order >= LEDGER_MAX then return end
    Order[#Order + 1] = key
    Ledger[key] = { map = map }
end
local Outbox = {}
local function send(key)
    remember(key, my_map())
    if Ledger[key] then Ledger[key].mine = true end
    Outbox[#Outbox + 1] = "+" .. key
end

-- story tags -------------------------------------------------------------------------------------------------
local function game_subsystem() return try(function() return FindFirstOf("GameTagsSubsystem") end) end
-- 1.9.2: GrantGameTag / RevokeGameTag take (WorldContext, Tag, bFireDelegate) - they were called with the tag
-- only, so every shared story tag failed with an engine error (which also leaks memory in UE4SS 3.0.1).
local GameFails = 0
local function apply_game(tag)
    if not SYNC_GAME or not wanted_game(tag) then return true end
    if GameFails >= 3 then return true end                 -- broken in this game build: stop (no error spam)
    local g = game_subsystem()
    if not valid(g) then return false end
    if GameSeen and GameSeen[tag] then return true end
    local ctx = P.SafeUE and P.SafeUE.player_controller and P.SafeUE.player_controller()
    if not valid(ctx) then return false end                -- (no player controller yet: try again later)
    local ok, err = pcall(function() g:GrantGameTag(ctx, tagarg(tag), true) end)
    if not ok then
        GameFails = GameFails + 1
        log("ch5: game tag %s failed: %s", tag, tostring(err))
        if GameFails >= 3 then log("ch5: story tags can't be set in this game version - story tag sharing is off") end
        return true
    end
    if GameSeen then GameSeen[tag] = true end
    stats.applied = stats.applied + 1
    return true
end

-- items ----------------------------------------------------------------------------------------------------
-- (1.7.5) Picking something up (BP_Item: keys, notes, cassettes, collectibles) only changes the picker's
-- PoppyInventoryManagerComponent - no tag. Without this a key stayed in the friend's world and the friend
-- never got it (locked doors close again by themselves). The inventory is read like the tags: a new item
-- definition is sent as "I <class path>"; the others add it and remove that item from their world.
local ItemsSeen = nil   -- set of item definition paths at the last read (nil = not read yet in this level)
local ItemTodo = {}     -- { path, near }: items to add, a few per frame
local function inventory()
    local p = P.Game and P.Game.pawn
    return valid(p) and try(function() return p.PoppyInventoryManagerComponent end) or nil
end
local function item_defs(m)
    local out = {}
    pcall(function()
        local defs = m:GetAllItemDefinitions()
        for i = 1, #defs do pcall(function() out[#out + 1] = defs[i]:get():GetFullName():match("^%S+ (.+)$") end) end
    end)
    return out
end
local function item_path_ok(p) return #p <= 200 and p:match("^/[%w_/%-]+%.[%w_%-]+_C$") ~= nil end
-- 1.9.5: only a real item definition class goes into AddItemByDefinition (any object path was accepted)
local ItemClass = {}      -- path -> true / false
local function item_class(d, path)
    if ItemClass[path] == nil then
        local ok = false
        pcall(function()
            if not d:GetFullName():match("^%S*BlueprintGeneratedClass ") then return end
            local c = d
            for _ = 1, 8 do
                c = c:GetSuperStruct()
                if not valid(c) then return end
                if c:GetFName():ToString() == "InventoryItemDefinition" then ok = true; return end
            end
        end)
        ItemClass[path] = ok
        if not ok then log("ch5: %s is not an item - ignored", path) end
    end
    return ItemClass[path]
end
local function item_level(path, map)
    -- (where it was picked up; unknown = catch-up for a joiner: the number in its name, if it has one)
    return level_no(map) or tonumber(path:match("_Level(%d%d?)") or path:match("/Level_(%d%d?)/") or "")
end
-- an item of a later level waits until we are there (it is in the ledger: the first read there takes it)
local function item_for_here(path, map)
    local l, m = item_level(path, map), level_no(my_map())
    return not l or not m or l <= m
end
-- 1.9.1: only the ONE item a friend just picked up goes away here: the copy of that item closest to the friend
-- (within 6 m). It removed every copy of that item in the world - also after every level load and after our own
-- pickups - so items the story still needed (hands, keys, notes ... whose pickup grants tags, opens doors or
-- starts a sequence) never showed up. An item left in the world is harmless: picking it up again just runs
-- the game's own pickup (and its story steps).
local ITEM_CLASS = "/Script/WorldAssetsChapters.ItemBase"    -- (read in the game: BP_Item_C's native class)
-- the pickup of that item in our loaded world: the one closest to "near" (within 6 m), or without "near" any copy
local function world_pickup(path, near)
    local best, bd = nil, near and 600 * 600 or math.huge
    for _, a in pairs(Fresh.of(ITEM_CLASS) or {}) do
        pcall(function()
            if a.ItemDefinition:GetFullName():match("^%S+ (.+)$") == path and a.bHidden ~= true then
                local d = 0
                if near then local l = a:K2_GetActorLocation(); d = (l.X - near.x) ^ 2 + (l.Y - near.y) ^ 2 + (l.Z - near.z) ^ 2 end
                if d < bd then best, bd = a, d end
            end
        end)
    end
    return best
end
local function friend_pos(from)
    local p = from and P.Puppets and P.Puppets[from]
    local c = p and p.cur
    if c and c.x and c.y and c.z then return { x = c.x, y = c.y, z = c.z } end
end
-- Playtest + review #5/#9: ONE way to get a friend's item. If its pickup lies in our loaded world, we pick THAT up
-- with the player's E (HandMagnet:OnInteract, verified in LEVELS_A: 03 flashlight -> exits 9803/4804 unlock): the
-- game's own pickup runs, with its OnPickedUp wires and story steps. Before, AddItemByDefinition gave the item without
-- the wires and then DESTROYED the pickup, so coop_ch5w's wire replay found nothing to pick up (exits stayed locked),
-- or it picked it up a second time after AddItemByDefinition. coop_ch5w's item replay skips items we already have.
-- No pickup here (other level, or already gone): AddItemByDefinition as before.
local function apply_item(path, near)
    local m = inventory()
    if not valid(m) then return false end
    if not (ItemsSeen and ItemsSeen[path]) then
        local d = try(StaticFindObject, path)
        if not valid(d) then return false end          -- (its level isn't loaded yet)
        if not item_class(d, path) then return true end
        local has = try(function() return m:ContainsItemDefinition(d) end)
        if not has then
            local pk, pawn = world_pickup(path, near), P.Game and P.Game.pawn
            local hm = pk and try(function() return pk.HandMagnet end)
            if valid(hm) and valid(pawn) and pcall(function() hm:OnInteract(pawn, hm, {}) end)
               and try(function() return m:ContainsItemDefinition(d) end) then
                log("ch5: friend's item %s picked up here (its own pickup)", path:match("([^%.]+)$") or path)
            else
                local ok, err = pcall(function() m:AddItemByDefinition(d) end)
                if not ok then log("ch5: item %s failed: %s", path, tostring(err)); return true end
                log("ch5: friend's item %s added", path:match("([^%.]+)$") or path)
            end
        end
        if ItemsSeen then ItemsSeen[path] = true end   -- so the next read doesn't send it back
        stats.applied = stats.applied + 1
    end
    return true
end

-- checkpoints (1.8.9) ------------------------------------------------------------------------------------------
-- Checkpoint actors (NotifyInteractables.Checkpoint) carry bTriggered + Trigger(). 1.9.5: only for players in the
-- same level (a checkpoint of a later level waited in the list and then fired the moment we came in there: saved at
-- the friend's point, without that level's doors and items). The level in the message is not trusted: the sender's
-- own state line says where he is. Within one level the order of the checkpoints is unknown.
local Cps = {}        -- checkpoint name -> { path, addr, seen = bTriggered at the last read }
local CpApplied = {}  -- checkpoint name -> true when WE triggered it for a friend (not sent back)
local CpScan, CpGen = -100, nil
local CP_TTL = 60     -- s: how long a friend's checkpoint is tried here
local function cp_triggered(a) return try(function() return a.bTriggered end) == true end
local function cp_list()
    -- (playtest: GetAllActorsOfClass of the native class instead of FindAllOf, which walked every object: 7-13 ms)
    local list, m = {}, Fresh.of(CP_CLASS)
    if m then for _, a in pairs(m) do list[#list + 1] = a end
    else list = try(function() return FindAllOf("Checkpoint") end) or {} end      -- (no pawn yet: the old way)
    local new = {}
    for _, a in ipairs(list) do
        if valid(a) then
            local full = try(function() return a:GetFullName() end) or ""
            local path = full:match("^%S+ (.+)$")
            local name = path and path:match(":PersistentLevel%.([%w_%-]+)$")
            if name and not c5_spawned(name) then     -- (placed in the level: same name in every game)
                local addr = try(function() return a:GetAddress() end)
                local old = Cps[name]
                new[name] = { path = path, addr = addr, seen = old and old.addr == addr and old.seen or nil,
                    lvl = level_no(path:match("([%w_%-]+)%.[%w_%-]+:PersistentLevel")) or 0 }
            end
        end
    end
    Cps = new
end
local function apply_cp(name, from)
    local G = P.Game
    if G and (G.loading or G.dead) then return false end
    if friend_map(from) ~= my_map() then return true end   -- (he moved on, or we did)
    local c = Cps[name]
    local a = c and Fresh.actor(CP_CLASS, c.addr)
    if a == nil and c then a = again(c.path, c.addr) end
    if not a then return false end                         -- its area isn't loaded here yet
    if cp_triggered(a) then c.seen = true; return true end
    CpApplied[name] = true
    local ok, r = pcall(function() return a:Trigger() end)
    if not ok then log("ch5: checkpoint %s failed: %s", name, tostring(r)); return true end
    if r == false and not cp_triggered(a) then             -- not allowed yet (needs story tags still coming in)
        CpApplied[name] = nil
        return false
    end
    c.seen = true
    stats.applied = stats.applied + 1
    log("ch5: friend's checkpoint %s reached here too", name)
    return true
end

-- popups ---------------------------------------------------------------------------------------------------
-- "BP_HandScanner_C_UAID_74563CBB8A33578A02_1074243720" -> "hand scanner"
local function kind_of(obj)
    local k = obj:gsub("_C_UAID.*$", ""):gsub("_UAID.*$", ""):gsub("_C_%d+$", ""):gsub("^BP_", ""):gsub("_C$", "")
    k = k:gsub("PivotLockedMoveable_", ""):gsub("_?Variant$", ""):gsub("_", " ")
    k = k:gsub("(%l)(%u)", "%1 %2"):lower():gsub("^base ", "")
    return k
end
local function pretty_tag(t)
    local last = t:match("([^%.]+)$") or t
    return (last:gsub("(%l)(%u)", "%1 %2"):gsub("_", " "))
end
local LastPopup = {}
local function popup_from(from, text)
    if not POPUPS or not P.popup then return end
    if Cfg.activity_popups ~= true and Cfg.activity_popups ~= "true" then return end   -- 1.8.2: all of these are activity
    local now = os.clock()
    if (LastPopup[from] or -10) + 3 > now then return end      -- one per friend every 3 s
    LastPopup[from] = now
    local who = "A friend"
    pcall(function() local pl = P.Net.players[from]; if pl and pl.name then who = pl.name end end)
    pcall(P.popup, who .. " " .. text)
end
local function popup_for(from, kind, rest)
    if kind == "C" then popup_from(from, "reached a checkpoint")
    elseif rest:find("^Inventory%.Items%.") then popup_from(from, "found " .. pretty_tag(rest))
    elseif kind == "I" then
        local n = rest:match("ID_([%w_]+)_C$") or rest:match("([^%.]+)$") or rest
        n = n:gsub("_Level%d+", ""):gsub("^Notes_", "note "):gsub("^Key_", "key "):gsub("^Cassette_", "tape "):gsub("^Collectible_", "")
        popup_from(from, "found " .. pretty_tag(n))
    end
end
P.C5 = { popup_used = function(from, obj) popup_from(from, "used a " .. kind_of(obj)) end, stats = stats }
-- (modreview2 12-23: New Game / an older save without friends here, see coop_ch5w forget_from)
function P.C5.forget_from(lvl)
    for i = #Order, 1, -1 do
        if (level_no(Ledger[Order[i]].map) or 99) >= lvl then Ledger[Order[i]] = nil; table.remove(Order, i) end
    end
    ItemTodo = {}
    if lvl == 0 and P.C5.forget_net then P.C5.forget_net() end
end

-- run ids (12-23, P1: the whole team stays in the room and starts a New Game together: the old run came back) -------
-- As P.Run of Chapter 2: every New Game with this mod gets an id. What a friend of ANOTHER run did (items, doors, levers,
-- story) is not taken over; "0" = nobody pressed New Game since we met: then nothing is different from before.
-- New Game: a friend who plays a newer run already = we join that run, else a new one. F6 to a friend = his run. Two runs that
-- stand in the same level for a while become one again (a New Game to catch up, a menu trip). wire: "c5run <id> <0|1>",
-- 1 = he was in a team before (who just came into the room takes the team's run).
local Run = { id = "0", known = false, peers = {}, meet = {}, at = 0 }
P.C5R = Run
local function rtime() return P.game_time and P.game_time() or os.clock() end
function Run.num(r) return tonumber(tostring(r):match("^(%d+)")) or 0 end
function Run.better(a, b) local x, y = Run.num(a), Run.num(b); return x > y or (x == y and a < b) end
function Run.same(from) local r = Run.peers[from]; return r == nil or r == Run.id end
function Run.tell(id)
    local s = Run.id .. " " .. (Run.known and "1" or "0")
    if id then Coop.send_to(id, "c5run", s) else Coop.send_event("c5run", s) end
end
function Run.share(id)                                     -- we play the same run from now on: all we have, his world is compared with ours
    local list = {}
    for _, key in ipairs(Order) do list[#list + 1] = "+" .. key end
    if #list > 0 then Coop.send_list(id, "c5", "!", list) end
    if P.W5 and P.W5.meet_again then P.W5.meet_again(id) end
end
function Run.set(id, why)
    log("ch5: run %s -> %s (%s)", Run.id, id, why)
    Run.id, Run.meet = id, {}
    Run.tell()
    for from, r in pairs(Run.peers) do if r == id and P.Net.players[from] then Run.share(from) end end
end
function Run.new_game()                                     -- (coop_ch5w: level 1 after New Game; everything is forgotten already)
    local best
    for id, r in pairs(Run.peers) do if P.Net.players[id] and (not best or Run.better(r, best)) then best = r end end
    -- (pressed = our run when the button was pressed: while the game loads we may have heard of the team's run already)
    if best and Run.num(best) > Run.num(Run.pressed) then return Run.set(best, "New Game, a friend plays it already") end
    Run.made = rtime()
    Run.set(("%d-%s-%d"):format(math.max(Run.num(Run.id), Run.num(best or "0")) + 1, tostring(Cfg.name or "x"):gsub("[^%w]", ""):sub(1, 12), os.time() % 1000000), "New Game")
end
function Run.follow(id)                                     -- F6 to him: his run is ours from now on
    local r = Run.peers[id]
    if not r or r == Run.id then return end
    if P.W5 and P.W5.forget_run then P.W5.forget_run("to a friend of another run") end
    Run.set(r, "F6")
end
Coop.on("c5run", function(from, s)
    local r, k = tostring(s or ""):match("^(%d+[%w%-]*) ([01])$")
    if not r or #r > 40 then return end
    local was, t = Run.peers[from], rtime()
    Run.peers[from] = r
    if r == Run.id then if was and was ~= r then Run.share(from) end
    elseif (not Run.known and k == "1") or ((not Run.known or t - Run.at < 10 or (Run.made and t - Run.made < 60)) and Run.better(r, Run.id)) then
        Run.set(r, Run.known and "started at the same time" or "the team's")
    end
    if not Run.known then Run.known, Run.at = true, t end
end)
table.insert(P.Handlers.join, function(id) if id < 900 then Run.tell(id) end end)
table.insert(P.Handlers.leave, function(id) Run.peers[id], Run.meet[id] = nil, nil end)
P.RoomReset = P.RoomReset or {}
table.insert(P.RoomReset, function() Run.id, Run.known, Run.peers, Run.meet, Run.made, Run.at = "0", false, {}, {}, nil, 0 end)
if not _G.PoppyCoopC5New then                               -- (the native function: the menu's New Game goes through it)
    _G.PoppyCoopC5New = {}
    local ok, err = pcall(RegisterHook, "/Script/MobSaveSystem.MobSaveSubsystem:StartNewGame", function() local f = _G.PoppyCoopC5New.f; if f then f() end end)
    if not ok then log("ch5: New Game can't be seen here (%s)", tostring(err)) end
end
_G.PoppyCoopC5New.f = function() Run.pressed = Run.id; log("ch5: New Game pressed") end
table.insert(P.Handlers.tick, function(dt, have)
    local t = rtime()
    if not have or t - (Run.look or 0) < 2 then return end
    Run.look = t
    for id, pl in pairs(P.Net.players or {}) do
        local r, map = Run.peers[id], type(pl.state) == "string" and pl.state:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)")
        if r and r ~= Run.id and map == my_map() and pl.state_time and t - pl.state_time < 3 then
            Run.meet[id] = Run.meet[id] or t
            -- (level 1: he may still stand there in the old run, about to press New Game himself)
            if t - Run.meet[id] > ((level_no(map) or 1) > 1 and 20 or 120) and Run.better(r, Run.id) then Run.set(r, "we play the same level"); return end
        else Run.meet[id] = nil end
    end
end)

-- network --------------------------------------------------------------------------------------------------
local Inbox = {}            -- { e, from, live }, in the order they came
local Pending = {}          -- entry -> { from, at, ttl }: can't be applied yet (one line per entry, however often it came)
local PendingN = 0
local function pend(e, from, ttl)
    if Pending[e] then Pending[e].from = from; return end
    if PendingN >= PENDING_MAX then return end
    Pending[e] = { from = from, at = os.clock(), ttl = ttl }
    PendingN = PendingN + 1
end
-- true = done, false = try again later
local function apply_entry(kind, rest, from)
    if kind == "C" then return apply_cp(rest:match("^(%S+)"), from) end
    if kind == "G" then return apply_game(rest) end
    if not item_for_here(rest, Ledger["I " .. rest] and Ledger["I " .. rest].map) then return true end
    return apply_item(rest, nil)
end
local function receive(r)
    local sign, kind, rest = r.e:match("^([%+%-])([GIC]) (.+)$")
    if sign ~= "+" then return end                     -- (used up / dropped: everyone keeps theirs)
    if kind == "C" then
        local name = rest:match("^([%w_%-]+) %-?%d+$")
        if not SYNC_CPS or not r.live or not name or #name > 120 then return end
        if friend_map(r.from) ~= my_map() then return end
        popup_for(r.from, kind, rest)
        if not apply_cp(name, r.from) then pend("C " .. name, r.from, CP_TTL) end
        return
    end
    if kind == "I" then
        if not SYNC_ITEMS or not item_path_ok(rest) then return end
        remember("I " .. rest, friend_map(r.from))
        if r.live then popup_for(r.from, kind, rest) end
        if not item_for_here(rest, r.live and friend_map(r.from) or nil) then return end
        ItemTodo[#ItemTodo + 1] = { rest, r.live and friend_map(r.from) == my_map() and friend_pos(r.from) or nil, r.from }
        return
    end
    if not SYNC_GAME or not wanted_game(rest) then return end
    remember("G " .. rest, friend_map(r.from))
    if r.live then popup_for(r.from, kind, rest) end
    if not apply_game(rest) then pend("G " .. rest, r.from, PENDING_TTL) end
end
Coop.on("c5", function(from, payload)
    if not Run.same(from) then return end
    local s = tostring(payload or "")
    local live = not s:find("^!")                      -- "!" = catch-up for a late joiner: no popups
    local old = {}
    for e in s:gsub("^!", ""):gmatch("[^;]+") do
        if e:find("^[%+%-]L ") then old[#old + 1] = e   -- (objects, from a player with an older version)
        elseif #Inbox < INBOX_MAX then Inbox[#Inbox + 1] = { e = e, from = from, live = live } end
    end
    if #old > 0 and P.W5 and P.W5.old_entries then P.W5.old_entries(from, old, live) end
end)
local function inbox_tick()
    if #Inbox > 0 then
        local rest = {}
        for i, r in ipairs(Inbox) do
            if i <= INBOX_PER_TICK then
                local ok, err = pcall(receive, r)
                if not ok then log("ch5: entry %s: %s", r.e:sub(1, 80), tostring(err)) end
            else rest[#rest + 1] = r end
        end
        Inbox = rest
    end
    for _ = 1, math.min(ITEMS_PER_TICK, #ItemTodo) do
        local t = table.remove(ItemTodo, 1)
        if not apply_item(t[1], t[2]) then pend("I " .. t[1], t[3], PENDING_TTL) end
    end
end
local function flush()
    if #Outbox == 0 then return end
    if not Coop.active() then Outbox = {}; return end      -- (nobody to tell: the ledger catches them up on join)
    local n = math.min(#Outbox, MAX_SEND)
    Coop.send_list(nil, "c5", "", Outbox, 1, n)
    stats.sent = stats.sent + n
    local rest = {}
    for i = n + 1, #Outbox do rest[#rest + 1] = Outbox[i] end
    if #rest > 0 then log("ch5: %d changes at once - %d sent, %d follow", #Outbox, n, #rest) end
    Outbox = rest
end
function P.C5.forget_net()                                  -- (12-23: another run)
    for k in pairs(Pending) do Pending[k] = nil end
    PendingN, Outbox, Inbox = 0, {}, {}
end
-- (2.0, coop_bridge: another room without a restart: our solo progress is not for the new room's players)
P.RoomReset = P.RoomReset or {}
table.insert(P.RoomReset, function()
    for k in pairs(Ledger) do Ledger[k] = nil end
    for i = #Order, 1, -1 do Order[i] = nil end
    for k in pairs(Pending) do Pending[k] = nil end
    PendingN, Outbox, Inbox = 0, {}, {}
end)
-- a friend joins: tell them what the team has (in order)
table.insert(P.Handlers.join, function(id)
    if id >= 900 or #Order == 0 or not P.answers(id) then return end
    local list = {}
    for _, key in ipairs(Order) do list[#list + 1] = "+" .. key end
    Coop.send_list(id, "c5", "!", list)
    log("ch5: sent %d items to player %d", #Order, id)
end)

-- watching --------------------------------------------------------------------------------------------------
local function read_game()
    local g = game_subsystem()
    if not valid(g) then return end
    local list = {}
    pcall(function() g.GameTagsArray:ForEach(function(_, e) list[#list + 1] = e:get().TagName:ToString() end) end)
    if #list == 0 then list = tag_list(g.GameTags) end
    local now = as_set(list)
    -- 1.9.3: after a (re)load only remember what is there - the friend's flags are NOT applied again (on an earlier
    -- checkpoint they would be flags from further ahead); only new flags are shared, never removals
    if GameSeen == nil then GameSeen = now; return end
    for t in pairs(now) do if not GameSeen[t] and wanted_game(t) then send("G " .. t) end end
    GameSeen = now
end

local function read_items()
    local m = inventory()
    if not valid(m) then return end
    local now = as_set(item_defs(m))
    if ItemsSeen == nil then
        -- first read in this level: what we have is shared too (a friend may not have it), and what the
        -- team has goes into our inventory (a few per frame)
        ItemsSeen = now
        local alone = not next(P.Net.players or {})           -- (modreview2: then our own items are our save's business)
        for path in pairs(now) do if Ledger["I " .. path] == nil then send("I " .. path) end end
        for _, key in ipairs(Order) do
            local path = key:match("^I (.+)$")
            if path and not now[path] and not (alone and Ledger[key].mine) and item_for_here(path, Ledger[key].map) then ItemTodo[#ItemTodo + 1] = { path } end
        end
        return
    end
    for path in pairs(now) do
        -- (playtest: an item the team has already - e.g. picked up here by coop_ch5w's replay of the friend's
        -- pickup - is not sent back)
        if not ItemsSeen[path] and not Ledger["I " .. path] then send("I " .. path) end
    end
    ItemsSeen = now
end

local function read_checkpoints()
    -- 1.9.5: looked up again only when the loaded areas changed (coop_ch5w.lua counts that), or every 30 s
    local gen = P.W5 and P.W5.gen
    if gen ~= CpGen or os.clock() - CpScan > (gen and 30 or 5) then CpGen, CpScan = gen, os.clock(); cp_list() end
    for name, c in pairs(Cps) do
        local a = Fresh.actor(CP_CLASS, c.addr)          -- (playtest: was StaticFindObject, 2.8 ms per checkpoint per second)
        if a == nil then a = again(c.path, c.addr) end
        if not a then Cps[name] = nil
        else
            local t = cp_triggered(a)
            if t and c.seen == false and not CpApplied[name] then
                log("ch5: checkpoint %s reached (level %d)", name, c.lvl)
                Outbox[#Outbox + 1] = "+C " .. name .. " " .. c.lvl     -- (live only: not in the ledger)
            end
            c.seen = t
        end
    end
end

-- 1.9.2: the once-a-second read is spread over 4 frames (story tags / items / checkpoints / pending + send)
-- instead of all in one frame - one short step per frame instead of one hitch per second
local phase = 0
table.insert(P.Handlers.tick, function(dt, have)
    if not have then return end
    inbox_tick()
    if phase == 0 then
        timer = timer + (dt or 0)
        if timer < POLL then return end
        timer = 0
        phase = 1
    end
    if P.crumb then P.crumb("ch5: read " .. phase) end
    if phase == 1 then
        if SYNC_GAME then read_game() end
    elseif phase == 2 then
        if SYNC_ITEMS then read_items() end
    elseif phase == 3 then
        if SYNC_CPS then read_checkpoints() end
    else
        local t = os.clock()
        for e, p in pairs(Pending) do
            local kind, rest = e:match("^(%u) (.+)$")
            if t - p.at > p.ttl or apply_entry(kind, rest, p.from) then Pending[e] = nil; PendingN = PendingN - 1 end
        end
        stats.pending = PendingN
        flush()
        phase = -1
    end
    phase = phase + 1
end)
-- level loaded / respawned: everything is new again. 1.9.5: also when the old level goes away (nothing of it may be
-- touched any more)
local function reset_world()
    GameSeen, ItemsSeen, Cps, CpApplied, CpScan, ItemClass, ItemTodo = nil, nil, {}, {}, -100, {}, {}
    for e in pairs(Pending) do if e:sub(1, 1) == "C" then Pending[e] = nil; PendingN = PendingN - 1 end end
    phase, timer = 0, 0
end
table.insert(P.Handlers.restart, reset_world)
table.insert(P.Handlers.unload, reset_world)

-- GrabPack hands on the friends' figures (blue left, red right), on the fists, along elbow -> fist.
-- 1.8.8 crash fix: the hand is a skeletal mesh with a physics asset - collision off and skeleton/anim
-- updates off BEFORE the mesh is set (no physics bodies, no parallel anim tasks), assets looked up again
-- after every level load, and no hands until 3 s after a load or a new figure. P.H5 = live tuning.
local UEHelpers = require("UEHelpers")
local H5 = { on = on(Cfg.ch5_hands, true), scale = tonumber(Cfg.ch5_hand_scale) or 0.32, pitch = 0, yaw = -90, roll = 0, fwd = 2 }
P.H5 = H5
local HA = { mesh = "/PoppyCore/PoppyGrabPack/Hands/Meshes/SK_GrabpackHand.SK_GrabpackHand",
             ska = "/Script/Engine.SkeletalMeshActor",
             L = "/PoppyCore/PoppyGrabPack/Hands/MaterialInstances/MI_BaseHandBlue.MI_BaseHandBlue",
             R = "/Game/ch5_pro/Characters/GrabpackHands/MaterialInstances/MI_BaseHandRedOld.MI_BaseHandRedOld" }
local HAsset, hand_next, hand_hold, hand_said = {}, 0, os.clock() + 3, false
table.insert(P.Handlers.restart, function() HAsset = {}; hand_hold = os.clock() + 3 end)
local function hand_assets()
    if os.clock() < hand_next then return false end
    hand_next = os.clock() + 3
    for k, path in pairs(HA) do HAsset[k] = try(StaticFindObject, path) end
    local ok = valid(HAsset.mesh) and valid(HAsset.ska)
    if ok and not hand_said then hand_said = true; log("ch5: GrabPack hands for the figures (red material %s)", valid(HAsset.R) and "found" or "missing") end
    return ok
end
local function spawn_hand(p, side, at, world)
    local a = try(function() return world:SpawnActor(HAsset.ska, { X = at.X, Y = at.Y, Z = at.Z }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    if not valid(a) then return nil end
    -- in the figure's parts first, so it is destroyed with the figure whatever happens below
    local n = 0
    for k in pairs(p.parts) do n = math.max(n, k) end
    p.parts[n + 1] = a
    p.paths = p.paths or {}
    p.paths[n + 1] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
    pcall(function() a:SetActorEnableCollision(false) end)
    local ok = pcall(function()
        local c = a.SkeletalMeshComponent
        c:SetCollisionEnabled(0)
        c.CastShadow = false
        pcall(function() c.bNoSkeletonUpdate = true end)
        pcall(function() c.bDisablePostProcessBlueprint = true end)
        pcall(function() c.bEnablePhysicsOnDedicatedServer = false end)
        c:SetSkeletalMeshAsset(HAsset.mesh)
    end)
    if not ok then pcall(function() a:SetActorHiddenInGame(true) end); return nil end
    local mat = valid(HAsset[side]) and HAsset[side] or HAsset.L
    if valid(mat) then pcall(function() a.SkeletalMeshComponent:SetMaterial(0, mat) end) end
    return a
end
local function loc_of(a) return try(function() return a:K2_GetActorLocation() end) end
local function hands_tick()
    local G = P.Game
    if G and (G.loading or G.dead) then hand_hold = os.clock() + 3; return end
    local now = os.clock()
    local tune = H5.pitch .. "/" .. H5.yaw .. "/" .. H5.roll .. "/" .. H5.fwd .. "/" .. H5.scale
    for _, p in pairs(P.Puppets or {}) do
        if p.m1 and p.parts then
            p.h5born = p.h5born or now
            if not p.h5 and now >= hand_hold and now - p.h5born >= 3 and hand_assets() then
                local world = UEHelpers.GetWorld()
                if valid(world) then
                    p.h5 = {}
                    for _, side in ipairs({ "L", "R" }) do
                        local fist = p.parts[p.m1["fist" .. side]]
                        local at = valid(fist) and loc_of(fist)
                        if at then
                            p.h5[side] = spawn_hand(p, side, at, world)
                            if p.h5[side] then pcall(function() fist:SetActorHiddenInGame(true) end) end
                        end
                    end
                end
            end
            for side, hand in pairs(p.h5 or {}) do
                local fist, elbow = p.parts[p.m1["fist" .. side]], p.parts[p.m1["elbow" .. side]]
                local f, e = valid(hand) and valid(fist) and loc_of(fist), valid(elbow) and loc_of(elbow)
                -- 1.9.2: only when the arm moved (or P.H5 was tuned): a standing friend costs two reads, no move
                local last = p.h5last and p.h5last[side]
                if f and e and last and last[7] == tune and p.h5scale == H5.scale
                   and math.abs(f.X - last[1]) + math.abs(f.Y - last[2]) + math.abs(f.Z - last[3])
                     + math.abs(e.X - last[4]) + math.abs(e.Y - last[5]) + math.abs(e.Z - last[6]) < 0.2 then
                    f = nil
                end
                if f and e then
                    p.h5last = p.h5last or {}
                    p.h5last[side] = { f.X, f.Y, f.Z, e.X, e.Y, e.Z, tune }
                    local dx, dy, dz = f.X - e.X, f.Y - e.Y, f.Z - e.Z
                    local len = math.max(0.001, math.sqrt(dx * dx + dy * dy + dz * dz))
                    local yaw = math.deg(math.atan(dy, dx))
                    local pitch = math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy)))
                    pcall(function()
                        hand:K2_SetActorLocationAndRotation(
                            { X = f.X + dx / len * H5.fwd, Y = f.Y + dy / len * H5.fwd, Z = f.Z + dz / len * H5.fwd },
                            ROT(pitch + H5.pitch, yaw + H5.yaw, (side == "L" and H5.roll or -H5.roll)), false, _G.POUT(), true)
                    end)
                    if p.h5scale ~= H5.scale then
                        pcall(function() hand:SetActorScale3D({ X = H5.scale, Y = H5.scale, Z = H5.scale }) end)
                    end
                end
            end
            if p.h5 then p.h5scale = H5.scale end
        end
    end
end
if H5.on then
    table.insert(P.Handlers.tick, function(dt, have)
        if not have or not next(P.Puppets or {}) then return end
        if P.crumb then P.crumb("ch5: hands") end
        hands_tick()
    end)
end

-- 12-18 (#45): friends' figures and name tags cast no shadow in Chapter 5. Its lamps are close and strong: a friend
-- next to us (after F6 he stands right behind the camera) threw a big black figure + "Springcontroller" onto the wall
-- (beta 00:58, 01:04 screenshots). Once per new part (figures are built again after loads), 1 check a second.
local Shade = { at = 0 }
table.insert(P.Handlers.tick, function(dt, have)
    if not have or os.clock() - Shade.at < 1 then return end
    Shade.at = os.clock()
    for _, p in pairs(P.Puppets or {}) do
        local n = 0
        for _ in pairs(p.parts or {}) do n = n + 1 end
        if valid(p.tag) then n = n + 1000 end
        if p.c5shade ~= n then
            p.c5shade = n
            for _, a in pairs(p.parts or {}) do
                local c = valid(a) and try(function() return a.StaticMeshComponent end)
                if c and valid(c) then pcall(function() c:SetCastShadow(false) end) end
            end
            local t = valid(p.tag) and try(function() return p.tag.TextRender end)
            if t and valid(t) then pcall(function() t:SetCastShadow(false) end) end
        end
    end
end)

-- 12-18 (#45b): a friend who went on into the next level simply vanished ("Did you leave?" - "i think it
-- disconnected me", beta 00:18): say where he is when his level changes.
local Where = {}
table.insert(P.Handlers.tick, function(dt, have)
    if not have or os.clock() - (Where.at or 0) < 1 then return end
    Where.at = os.clock()
    local mine = level_no(my_map())
    for id, pl in pairs(P.Net.players or {}) do
        local lv = id < 900 and level_no(friend_map(id))
        if lv and mine then
            if Where[id] and Where[id] ~= lv and P.popup then
                local txt = lv == mine and "is in your level now" or lv > mine and ("went on to level %d (you: %d) - F6 or walk on"):format(lv, mine)
                    or ("is back in level %d (you: %d) - F6 takes you there"):format(lv, mine)
                pcall(P.popup, txt, "info", pl.name)
            end
            Where[id] = lv
        end
    end
end)
table.insert(P.Handlers.leave, function(id) Where[id] = nil end)

log("Chapter 5 items and checkpoints loaded (story=%s items=%s checkpoints=%s)", tostring(SYNC_GAME), tostring(SYNC_ITEMS), tostring(SYNC_CPS))
