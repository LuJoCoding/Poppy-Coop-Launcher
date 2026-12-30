--[[
  PoppyCoop - co-op multiplayer for Poppy Playtime Chapter 1 (UE 5.2, UE4SS 3.x)
  =============================================================================
  Architecture
    * Every player runs their own normal copy of the game.
    * PoppyCoopNet.exe (next to this mod) does all networking (UDP, reliable
      events, host relay). This script talks to it through two named pipes.
    * This script: sends the local player's state, draws other players as
      puppets, and (later modules) mirrors gameplay events.

  Config: Mods/PoppyCoop/config.txt   (mode=host|join|off, host_ip, port, name)
  Console (F10):  coop_status | coop_host [name] | coop_join <ip[:port]> [name] | coop_off
]]
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
-- And for every such call it takes a place in Lua's registry and never gives it back (12-30, LIVE: 245 a second in Chapter 3, 340 in Chapter 2 with the
-- minimap = 8 MB and more in half an hour). _G.POUT_FREE, every 5 s from the tick: a table that sits there more than 64 times is an out table; its
-- places that were already there the last time are emptied - 5 s old, no call can still be waiting for them.
_G.POUT_FREE = (function()
    local K, V, n, c = {}, {}, 0, {}                                    -- places and tables seen the last time
    return function()
        local reg, freed = debug and debug.getregistry and debug.getregistry(), 0
        if not reg then return 0 end
        for i = 1, n do local k = K[i]; if rawequal(reg[k], V[i]) then reg[k] = nil; freed = freed + 1 end end
        for v in pairs(c) do c[v] = nil end
        for k, v in next, reg do if type(k) == "number" and type(v) == "table" then c[v] = (c[v] or 0) + 1 end end
        local m = 0
        for k, v in next, reg do if type(k) == "number" and type(v) == "table" and c[v] > 64 then m = m + 1; K[m], V[m] = k, v end end
        for i = m + 1, n do K[i], V[i] = nil, nil end
        n = m
        return freed
    end
end)()
-- (12-30, LIVE: Chapter 5's friend figure failed) UE4SS names the fields of a struct as the engine spells them, and the engine keeps the spelling it
-- met first: there FName("Pitch") reads "pitch", so r.Pitch was nil and a { Pitch = .. } was dropped. ROT(p, y, r) = a rotation for an engine call
-- (both spellings), ROTIN(r) = one the engine returned, with our names. World:SpawnActor is UE4SS's own and compares with "Pitch": plain tables there.
_G.FIELDS = (function()                              -- the struct fields we use that are spelled differently in this game: ours -> the engine's
    local o = {}
    for n in ("X Y Z W Pitch Yaw Roll R G B A Rotation Translation Scale3D ImpactPoint Time Left Top Right Bottom KeyName TagName Name Association Index SpecifiedColor Size Value SizeRule OutlineSize TypefaceFontName PackageName AssetName ObjectPath"):gmatch("%S+") do
        local ok, s = pcall(function() return FName(n):ToString() end)
        if ok and type(s) == "string" and s ~= n and s:lower() == n:lower() then o[n] = s end
    end
    return o
end)()
_G.ROT, _G.ROTIN = (function(F)
    local p, y, r = F.Pitch or "Pitch", F.Yaw or "Yaw", F.Roll or "Roll"
    if p == "Pitch" and y == "Yaw" and r == "Roll" then
        return function(a, b, c) return { Pitch = a, Yaw = b, Roll = c } end, function(t) return t end
    end
    return function(a, b, c) return { Pitch = a, Yaw = b, Roll = c, [p] = a, [y] = b, [r] = c } end, function(t)
        if type(t) == "table" then t.Pitch, t.Yaw, t.Roll = t.Pitch or t[p], t.Yaw or t[y], t.Roll or t[r] end
        return t
    end
end)(_G.FIELDS)

local VERSION = "1.9.3"   -- 1.9.2: sync, crash and freeze fixes for all chapters (list: FIXED_SYNC_BUGS_1.9.2.md); 1.9.5: merged with MushyMeow's Chapter 5 line (M = Mushy's own version numbers, based on our 1.8.7); M1.9.4: CH5 fight guard only counts the games undoing each other (own lever/button use no longer stops syncing), teleport holds longer on each retry, net poll timing split; M1.9.3: CH5 softlocks (Lily's section): story flags off by default (opt-in sync_story=true: no sequence/do-once/fired flags, no removals, not re-applied after reloads), puzzle/event managers + items not synced, flip-flop guard; M1.9.2: CH5 story tags really shared (GrantGameTag takes 3 parameters - every call failed with an engine error), level streaming tags not shared, sync read spread over 4 frames, unwanted objects skipped before engine calls, hands only moved when the arm moves; M1.9.1: CH5 items no longer vanish (only the one copy a friend picks up is removed, nothing after loads), items shown by events appear for everyone; M1.9.0: CH5 teleport holds you until the floor is there (no more falling through after F6), no false "older mod version" warning while a friend loads, no "0 left" after a rejoin; M1.8.9: CH5 shared checkpoints (furthest level wins, never backwards), CH5 puzzle/event objects synced; M1.8.8: CH5 crash with the GrabPack hands on friends' figures (after level loads); 1.9.2: blue battery no longer doubled, CatNap hatch shown moving; 1.8.9: Counselor's Office CatNap battery sequence shared, F6 area route (no Dome<->area ping-pong, story-only areas), map render targets outside the world (world-leak crash); 1.8.8: playtest fixes (crashes CH1-3, CH3 sync: scanners, batteries, toy cars, turrets, poles, teddy, Miss Delight, hand switch, battery hand); 1.8.0: CH3 checkpoints by story order (higher id = further), map auto brightness no longer reads pixels every capture (CH1/CH2 lag spikes), CH3 friend figure parts set only when moved, crash report version/log; 1.7.9: launcher map options (map_hz, map_res), 60 fps limit removed; 1.7.8: minimap (radar, key N, launcher switch), friend-frozen message, failed hooks never retried (UE4SS stack); 1.7.7: CH2 freezes (hooks spread, fewer), levers, button presses, catch-up kept at start, out-of-bounds, broken settings save, light repair; 1.7.5: Chapter 5 world sync (MushyMeow: levers, valves, scanners, doors, story progress), friend figures + colours in CH3-5, call param-count check, census speed-up; 1.7.4: CH1 tapes + VHS players shared, two-hand scanners, settings check with friends, start banner, F6 debounce; 1.7.3: CH1 power puzzles live only (teleport back), MAF levers pulled, hallway+storage loaded for friends, bg_levels off in CH1; 1.7.2: launcher update list, friends invite + direct join; 1.7.1: CH1 area loading shared again, Huggy chase start local, load-time level events not shared (teleports), breakers (blue + inventory), pickups verified; 1.7.0: CH1 MAF tubes, no door-close/streaming sharing, spawned pickups, team hands, flashlight key F, local host auto-join, crouch figure, world-reload crash; 1.6.9: CH1 Load Game -> team checkpoint, breaker colours, Huggy key + pickups gone for all (also speedrun), MAF vent door; CH2 hook crash fix; 1.6.8: CH1 Storage breakers synced (layout + pickups), GrabPack box not synced; 1.6.7: CH1 crash at the Steam Hallway (Storage loading): level slots by path, assets re-found; 1.6.6: CH1 power room short circuit + power puzzle sync, stale part crash; 1.6.5: CH1 crash on area streaming, scanner sync with power, New Game resets poses, CH2 furnace doors; 1.6.4: crash fixes on level changes, CH1 hand scanners live, code door, New Game; 1.5.6: Chapter 1 speedrun mode, shared checkpoints (Load Game -> furthest), keys and doors fixed; 1.5.5: merge of 1.5.0 (ch3-5 experimental, several games per PC) with chat menu/text boxes/solid friends/commands; 1.4.9: status key F11 (F10 is the console); 1.4.8: level-script lever sync, checkpoint follow, census perf, CH2 hand pose; 1.4.1: scan performance; 1.4.0: Launcher 3, CH2 props/minigames; 1.3.5: Chapter 1 pose/puzzle sync, crash fixes for streamed-out levels
local UEHelpers = require("UEHelpers")

-- Crash fix (2026-11-16): UE4SS's UEHelpers caches the PlayerController across level loads and then calls
-- IsValid() on the freed object (crash at UE4SS.dll+0x67881f, ~1 in 5 checkpoint reloads). Keep only
-- objects that live for the whole game (GameplayStatics CDO, GameInstance) and ask for the rest fresh.
local SafeUE = { gs = nil, gi = nil }
function SafeUE.gameplay_statics()
    if not SafeUE.gs then
        local ok, o = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
        if ok and o and o:IsValid() then SafeUE.gs = o end
    end
    return SafeUE.gs
end
function SafeUE.game_instance()
    if SafeUE.gi then return SafeUE.gi end
    local gs = SafeUE.gameplay_statics()
    if not gs then return nil end
    local ok, gi = pcall(function()
        local pc = nil                                      -- fresh, used only right now
        for _, c in ipairs(FindAllOf("PlayerController") or {}) do
            if c:IsValid() and c.Pawn and c.Pawn:IsValid() then pc = c; break end
        end
        if not pc then return nil end
        return gs:GetGameInstance(pc)
    end)
    if ok and gi and gi:IsValid() then SafeUE.gi = gi end
    return SafeUE.gi
end
function SafeUE.player_controller()                      -- never cache the result
    local gs, gi = SafeUE.gameplay_statics(), SafeUE.game_instance()
    if not (gs and gi) then return nil end
    local ok, pc = pcall(function() return gs:GetPlayerController(gi, 0) end)
    if ok and pc and pc:IsValid() then return pc end
    -- after RestartLevel the old controller (no pawn) can still be found first and the GameInstance lookup
    -- returns nothing (seen in Chapter 1): take the controller that really has a pawn
    local ok2, pc2 = pcall(function()
        for _, c in ipairs(FindAllOf("PlayerController") or {}) do
            if c:IsValid() and c.Pawn and c.Pawn:IsValid() then return c end
        end
    end)
    SafeUE.gi = nil                                       -- look the GameInstance up again next time
    if ok2 and pc2 then return pc2 end
    return nil
end
function SafeUE.world()
    local pc = SafeUE.player_controller()
    if not pc then return nil end
    local ok, w = pcall(function() return pc:GetWorld() end)
    if ok and w and w:IsValid() then return w end
    return nil
end
-- 1.8.8 (crash fix, CH2 ACCESS_VIOLATION in UE4SS+0x44c12b - 8 of 8 CH2 reports 2026-12-06/07, the same signature
-- since 1.6.7): UE4SS 3.0.1 converts every member name used on an engine object (obj.Name, obj[name], obj:Fn())
-- through a global cache keyed by a std::string_view that points INTO THE LUA STRING (disassembly: FNV-1a hash,
-- bucket walk, memcmp against the stored pointer). A name built at run time ("L" .. " Rope Electricity Travel",
-- event names from the network, names read from the engine) is freed by Lua's garbage collector -> the cache keeps
-- a dangling pointer and a later lookup compares against freed memory -> crash. Every such name goes through
-- SafeUE.nm(): the first string object of each name is kept alive for the whole session (names are few).
-- 1.8.8 (CH3 test crash 0xe06d7363 = std::bad_function_call, 2026-12-07 17:59 + 19:50): in UE4SS 3.0.1 the FIRST
-- ExecuteInGameThread call of a mod appends that mod's callback to UE4SS's global ProcessEvent pre-callback vector
-- (no lock). Done from the async thread (ExecuteWithDelay / LoopAsync) while the game thread walks that vector in
-- its ProcessEvent detour -> the vector reallocates under it -> empty std::function called -> crash. So the
-- registration happens once, here, at mod start - never later from an async thread.
if ExecuteInGameThread then pcall(ExecuteInGameThread, function() end) end
SafeUE.names = {}
function SafeUE.nm(s)
    if s ~= nil and SafeUE.names[s] == nil then SafeUE.names[s] = true end
    return s
end
-- 1.8.8: the Unreal Engine version of THIS game build (Chapter 1 exists as UE 4.26 = v1.1, 4.27 and 5.2 = v1.3):
-- functions and properties that differ between engines are chosen by it, not by the chapter number (a CH1 4.27
-- player crashed: TextStyle exists only in UE5, the failed read leaked the C stack every 2 s - 0xe06d7363)
function SafeUE.engine()
    if SafeUE.ue then return SafeUE.ue[1], SafeUE.ue[2] end
    local okv, ma, mi = pcall(function() return UnrealVersion.GetMajor(), UnrealVersion.GetMinor() end)
    if not (okv and tonumber(ma)) then
        -- (no UnrealVersion: World Partition only exists in UE5)
        -- (pcall here: try/valid are declared further down in this file)
        local okw, isv = pcall(function() local w = StaticFindObject("/Script/Engine.WorldPartition"); return w ~= nil and w:IsValid() end)
        ma, mi = (okw and isv) and 5 or 4, 0
    end
    SafeUE.ue = { tonumber(ma) or 4, tonumber(mi) or 0 }
    return SafeUE.ue[1], SafeUE.ue[2]
end
UEHelpers.GetPlayerController = SafeUE.player_controller   -- also used by coop_world / coop_extra (same Lua state)
UEHelpers.GetWorld = SafeUE.world
UEHelpers.GetWorldContextObject = SafeUE.player_controller

------------------------------------------------------------------------ util
local function log(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    if not ok then
        -- 1.8.8: the format itself failed - this happens when UE4SS has leaked Lua's C stack (every further C call
        -- fails with "C stack overflow"). Before, only the raw format was printed ("tick error: %s", 1800 times in
        -- a CH1 player log) and the real error was lost. Now the arguments are appended as they are.
        local t, msg = { ... }, tostring(fmt)
        for i = 1, select("#", ...) do msg = msg .. " | " .. tostring(t[i]) end
        s = msg .. " [log: " .. tostring(s) .. "]"
    end
    print("[PoppyCoop] " .. s .. "\n")
end
local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v
end
local function try(f, ...)
    local ok, r = pcall(f, ...)
    if not ok then
        return nil, r
    end
    return r
end

---------------------------------------------------------------------- paths
local MOD_DIR
for _, cand in ipairs({ "ue4ss\\Mods\\PoppyCoop", "Mods\\PoppyCoop", "..\\Mods\\PoppyCoop" }) do
    local f = io.open(cand .. "\\Scripts\\main.lua", "r")
    if f then f:close(); MOD_DIR = cand; break end
end
MOD_DIR = MOD_DIR or "ue4ss\\Mods\\PoppyCoop"

------------------------------------------------- started by the PoppyCoop launcher?
-- The mod only runs when the launcher started the game: right before a start it writes the time (unix seconds)
-- into launch.txt ("always" = launcher setting "Co-op without the launcher"). Started from Steam or the exe
-- directly, the game stays normal - other UE4SS mods keep working. Several windows / test scripts pass env vars.
local LAUNCH_MAX_AGE = 600     -- seconds between the launcher's PLAY and this script loading (Steam can be slow)
local function started_by_launcher()
    if os.getenv and (os.getenv("POPPYCOOP_NAME") or os.getenv("POPPYCOOP_INSTANCE") or os.getenv("POPPYCOOP_ALWAYS")) then return true end
    local src = tostring(debug and debug.getinfo and debug.getinfo(1, "S").source or "")
    if src:lower():match("[\\/]instance%d+[\\/]") then return true end   -- Nucleus Co-op copy
    local f = io.open(MOD_DIR .. "\\launch.txt", "r")
    if not f then return os.getenv and os.getenv("POPPYCOOP_LAUNCHED") ~= nil end
    local line = f:read("*l") or ""
    f:close()
    if line:match("^%s*always") then return true end
    -- 1.7.9: a PLAY mark counts for ONE game start (before, a Steam start within 10 minutes of a PLAY had the
    -- mod on too). The launcher also hands its own starts POPPYCOOP_LAUNCHED in the environment.
    local function consume() local o = io.open(MOD_DIR .. "\\launch.txt", "w"); if o then o:write("used\n"); o:close() end end
    if os.getenv and os.getenv("POPPYCOOP_LAUNCHED") then consume(); return true end
    local t = tonumber(line:match("%d+"))
    if t ~= nil and os.time and math.abs(os.time() - t) <= LAUNCH_MAX_AGE then consume(); return true end
    return false
end
if not started_by_launcher() then
    print("[PoppyCoop] v" .. VERSION .. " is OFF: the game was not started with the PoppyCoop launcher (start it with PLAY in the launcher to play co-op)\n")
    return
end

--------------------------------------------------------------------- config
local Config = { mode = "off", host_ip = "127.0.0.1", port = 27777, name = "Player", room = "public", autostart_helper = true,
                 send_hz = 20, color = "yellow" }

-- Normalize a server/relay address. Returns the address to use, or nil if it is unusable.
--   "wss://host/..." -> unchanged      "wss:host" / "wss:/host" -> "wss://host"   (repairs mangled input)
--   "host.workers.dev" -> "wss://host.workers.dev"   (the F10 console drops everything after "//")
--   "1.2.3.4" / "example.com" -> unchanged (plain UDP host)       "wss:" / "wss" -> nil
local function normalize_server(s)
    s = tostring(s or ""):match("^%s*(.-)%s*$")
    if s == "" then return nil end
    local scheme, rest = s:match("^(wss?):/*(.*)$")
    if scheme then
        if rest == "" then return nil end
        return scheme .. "://" .. rest
    end
    if s == "ws" or s == "wss" then return nil end
    if s:lower():match("%.workers%.dev/?$") or s:lower():match("%.workers%.dev/") then return "wss://" .. s end
    return s
end
local function is_relay(s) return tostring(s or ""):match("^wss?://") ~= nil end

-- Which game window is this when several run on one PC? 0 = the first / only one.
-- POPPYCOOP_INSTANCE (set by a Nucleus handler or script), else a Nucleus "Instance<N>" folder in our path.
local SLOT = 0
do
    local v = os and os.getenv and tonumber(os.getenv("POPPYCOOP_INSTANCE") or "")
    if v then SLOT = math.max(0, math.floor(v))
    else
        local src = tostring(debug and debug.getinfo and debug.getinfo(1, "S").source or "")
        local n = src:lower():match("[\\/]instance(%d+)[\\/]")
        if n then SLOT = tonumber(n) or 0 end
    end
end

local function load_config()
    local f = io.open(MOD_DIR .. "\\config.txt", "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and not line:match("^%s*#") then
            if v == "true" then v = true elseif v == "false" then v = false
            elseif tonumber(v) then v = tonumber(v) end
            Config[k] = v
        end
    end
    f:close()
    -- test launchers can give each game window its own identity (several games share one config.txt)
    for k, env in pairs({ name = "POPPYCOOP_NAME", room = "POPPYCOOP_ROOM", color = "POPPYCOOP_COLOR", tag = "POPPYCOOP_TAG" }) do
        local v = os and os.getenv and os.getenv(env)
        if v and v ~= "" then Config[k] = v end
    end
    -- Nucleus Co-op runs every game from its own "...\Instance<N>\" folder copy: window 2, 3... get
    -- "Name_2", "Name_3" and the next colour automatically (unless the launcher already set a name)
    if SLOT > 0 and not (os.getenv and os.getenv("POPPYCOOP_NAME")) then
        Config.name = tostring(Config.name):sub(1, 20) .. "_" .. tostring(SLOT + 1)
        if not (os.getenv and os.getenv("POPPYCOOP_COLOR")) then
            local cols = { "yellow", "orange", "pink", "purple", "green", "teal", "blue" }   -- launcher order
            local ci = 1
            for i, c in ipairs(cols) do if c == tostring(Config.color) then ci = i end end
            Config.color = cols[(ci - 1 + SLOT) % #cols + 1]
        end
    end
    Config.name = tostring(Config.name):gsub("[^%w_%-]", "_"):sub(1, 24)
    -- launcher "Speedrun mode": only what a run needs is shared (doors/switches/puzzles, inventory, hands,
    -- checkpoints), everything costly or distracting is off, performance mode on
    -- (the launcher sets the switches when speedrun mode is turned on; what the player then changes there wins,
    -- so only the settings the launcher has no switch for are set here)
    if Config.speedrun == true then
        local SPEEDRUN = { footsteps = false, boost = false, share_checkpoints = true }
        for k, v in pairs(SPEEDRUN) do if Config[k] == nil then Config[k] = v end end
        -- a co-op run needs picked-up things gone for everyone (Huggy's key, the Make-A-Friend toy, breakers):
        -- on in speedrun mode even when the switch was turned off by the earlier speedrun preset
        Config.sync_destroy = true
    end
    local hs = normalize_server(Config.host_ip)
    if hs then Config.host_ip = hs
    else print("[PoppyCoop] config.txt host_ip '" .. tostring(Config.host_ip) .. "' is not a usable address\n") end
end

local function save_config()
    local f = io.open(MOD_DIR .. "\\config.txt", "w")
    if not f then return end
    f:write("# PoppyCoop config. mode = host | join | off\n")
    for _, k in ipairs({ "mode", "name", "host_ip", "port", "room", "autostart_helper", "send_hz", "color" }) do
        f:write(("%s=%s\n"):format(k, tostring(Config[k])))
    end
    f:close()
end

-------------------------------------------------------------------- network
local Net = {
    gone = {},              -- id -> game_time it left (late state lines of it are ignored for a while)
    up = nil, down = nil, connected = false, launched_at = -100, last_try = -100,
    myid = -1, status = "offline", npeers = 0, rtt = -1,
    outbox = {},          -- reliable lines queued for next poll
    players = {},         -- [id] = { name=, state=, ... }
}
-- bug-report recorder: the last ~5 minutes of your own state (every 0.5 s) and every event received, kept in a
-- ring buffer; "/report" in the chat writes it to bugreport.txt (the launcher's problem report includes it)
Net.rec, Net.rec_i = {}, 0
function Net.rec_add(line)
    Net.rec_i = Net.rec_i % 3000 + 1
    Net.rec[Net.rec_i] = line
end

-- Unique per running game: two copies on one PC (even with the same player name) must never share a
-- helper pipe. tostring({}) is a memory address, different in every process.
local INSTANCE = (tostring({}):match("0x(%x+)") or tostring(os.time())):sub(-8) .. tostring(math.floor((os.clock() * 1000) % 1000))
local function pipe_base()
    return ("poppycoop_%s_%s"):format(Config.mode, INSTANCE)
end

local function net_close()
    if Net.up then pcall(function() Net.up:close() end) end
    if Net.down then pcall(function() Net.down:close() end) end
    Net.up, Net.down, Net.connected = nil, nil, false
    Net.inq = nil          -- (lines left from a broken-off poll must not run after a reconnect with old ids)
    Net.back, Net.back_s = nil, nil      -- (modreview 12-23: nor what the menu kept: after a room switch the old room's players + events ran in the new one)
end
Net.close = net_close

-- Which chapter is this? Chapter 2's project folder is "Playtime_Prototype4" (Chapter 1: "Poppy_Playtime").
-- Rooms are kept per chapter, so "public" in Chapter 2 never mixes with "public" in Chapter 1.
-- (UE4SS runs with the game's Win64 folder as working directory, so look for the game exe there)
local function file_exists(f) local h = io.open(f, "rb"); if h then h:close(); return true end; return false end
-- Chapters 3+ (experimental): the launcher writes chapter=N into config.txt; their exe names aren't known here.
local function config_chapter()
    local f = io.open(MOD_DIR .. "\\config.txt", "r")
    if not f then return nil end
    local n
    for line in f:lines() do n = n or tonumber(line:match("^%s*chapter%s*=%s*(%d+)")) end
    f:close()
    return n
end
local CHAPTER
if file_exists("Poppy_Playtime-Win64-Shipping.exe") then CHAPTER = 1
elseif MOD_DIR:lower():find("playtime_prototype4", 1, true) or file_exists("Playtime_Prototype4-Win64-Shipping.exe") then CHAPTER = 2
else CHAPTER = config_chapter() or 1 end
if os.getenv and tonumber(os.getenv("POPPYCOOP_CHAPTER") or "") then CHAPTER = tonumber(os.getenv("POPPYCOOP_CHAPTER")) end   -- testing
-- experimental chapters: players, teleport, ping, chat only (no chapter-specific code runs)
local EXPERIMENTAL = CHAPTER >= 3
local function wire_room()
    local r = (tostring(Config.room):gsub("[^%w_%-]", "_"))
    return CHAPTER == 1 and r or ("c" .. CHAPTER .. "-" .. r)
end

-- "Host on this PC" with several games on this PC: only the first one hosts. It writes a heartbeat file to
-- %TEMP% every 2 s; another game that is set to host sees it and joins 127.0.0.1 instead (before, the second
-- game had to be switched to a local server by hand, and two games started quickly both tried to host).
-- (in the mod folder - shared by every game started from this game folder, whatever Wine prefix - and in %TEMP%)
Net.host_files = { MOD_DIR .. "\\host_running.txt", ((os.getenv and os.getenv("TEMP")) or MOD_DIR) .. "\\PoppyCoop_host.txt" }
Net.sid = tostring(os.time()) .. "_" .. tostring(math.floor((os.clock() * 1000000) % 1000000)) .. "_" .. tostring(SLOT)
Net.other_host = function()
    for _, fn in ipairs(Net.host_files) do
        local f = io.open(fn, "r")
        if f then
            local t, id, port = (f:read("*a") or ""):match("^(%d+) (%S+) (%d+)")
            f:close()
            if t and id ~= Net.sid and tonumber(port) == tonumber(Config.port) and os.time() - tonumber(t) <= 6 then return true end
        end
    end
    return false
end
Net.host_beat = function()
    if Config.mode ~= "host" then return end
    for _, fn in ipairs(Net.host_files) do
        local f = io.open(fn, "w")
        if f then f:write(("%d %s %d"):format(os.time(), Net.sid, tonumber(Config.port) or 27777)); f:close() end
    end
end
local function launch_helper()
    if Config.mode == "host" and (SLOT > 0 or Net.other_host()) then
        Config.mode, Config.host_ip = "join", "127.0.0.1"
        log("another game on this PC is already hosting: joining it (127.0.0.1:%d)", Config.port)
    end
    Net.host_beat()
    local exe = MOD_DIR .. "\\PoppyCoopNet.exe"
    local f = io.open(exe, "rb")
    if not f then log("helper missing: %s", exe); return end
    f:close()
    local role = Config.mode == "host" and ("--host %d"):format(Config.port)
        or (is_relay(Config.host_ip) and ("--join %s --room %s"):format(Config.host_ip, wire_room())
            or ("--join %s:%d --room %s"):format(Config.host_ip, Config.port, wire_room()))
    -- separate log per test window when several games share this folder (see POPPYCOOP_NAME)
    local tag = ((os.getenv and os.getenv("POPPYCOOP_NAME")) or SLOT > 0) and ("_" .. tostring(Config.name):gsub("[^%w_%-]", "_")) or ""
    local cmd = ('start "" /B "%s" %s --name %s --pipe %s --log "%s\\net_%s%s.log"'):format(
        exe, role, Config.name, pipe_base(), MOD_DIR, Config.mode, tag)
    if not os or not os.execute then log("os.execute unavailable; start the helper manually"); return end
    log("launching helper: %s", cmd)
    os.execute(cmd)
end

local clock = os.clock  -- replaced by game time once ticking
local game_time = 0

local function net_try_connect()
    if Config.mode == "host" and os.time() ~= Net.beat_t then Net.beat_t = os.time(); if os.time() % 2 == 0 then Net.host_beat() end end
    if Net.connected or Config.mode == "off" then return end
    if game_time - Net.last_try < 1.0 then return end
    Net.last_try = game_time
    local base = "\\\\.\\pipe\\" .. pipe_base()
    local up = io.open(base .. "_up", "wb")
    if not up then
        if Config.autostart_helper and game_time - Net.launched_at > 8 then
            Net.launched_at = game_time
            launch_helper()
        end
        return
    end
    local down = io.open(base .. "_down", "rb")
    if not down then up:close(); return end
    Net.up, Net.down, Net.connected = up, down, true
    Net.players = {}
    log("connected to helper (%s)", pipe_base())
    if Net.was_lost then
        Net.was_lost = false
        local P2 = _G.PoppyCoop
        if P2 and P2.popup then pcall(P2.popup, "Reconnected", "join") end
    end
end

local Handlers = { event = {}, join = {}, leave = {}, tick = {}, restart = {}, unload = {}, state = {} }   -- module hooks

-- Freeze hunting (developers, crumbs_on.txt): before each block that calls into the engine, the block's
-- name is written to crumb_<name>.txt (overwritten, flushed). When a game freezes, that file names the
-- exact place. Off for players.
local Crumb = { on = nil, frame = 0, path = nil }
local function crumb(label)
    if Crumb.on == false then return end
    if Crumb.on == nil then
        local f = io.open(MOD_DIR .. "\\crumbs_on.txt", "r")
        Crumb.on = f ~= nil
        if f then f:close() end
        if not Crumb.on then return end
    end
    Crumb.path = Crumb.path or (MOD_DIR .. "\\crumb_" .. tostring(Config.name) .. ".txt")
    local f = io.open(Crumb.path, "w")              -- open/write/close: flush alone left the file empty
    if not f then return end
    f:write(("f%d %s %s\n"):format(Crumb.frame, os.date("%H:%M:%S"), tostring(label)))
    f:close()
end

-- LATE QUEUE. Anything that touches skeletal-mesh animation (PlayAnimation, SetAnimationMode, GetPosition,
-- GetSocketLocation on an animated mesh...) must NOT run inside the player's tick: it waits for the engine's
-- parallel animation tasks while UE4SS holds its lock, and those tasks call ProcessEvent, which needs the
-- same lock -> deadlock, the game freezes (proven with a debugger). Such work is queued here and run from
-- the crosshair widget's Tick (Chapter 1: CrosshairUI_C, on screen during gameplay). Widgets tick in the
-- UI pass after the whole world tick, when all animation tasks of the frame are finished. (HUD draw was
-- tried first: this game never fires it.) Without a crosshair the queue just stays small.
-- Chapter 3 (round 3): the mod tick now runs inside BP_WiredHand_C:ReceiveTick (an actor tick), so the same
-- rule applies there. Its late point is the first Blueprint widget Tick of Late.CH3 that exists in the game
-- (config "late_hook" = a "<widget class path>:Tick" to try first). The names come from the game's pak index
-- (/Game/Blueprints/Interface/HUDComponents/...); whether their Blueprint implements Event Tick could not be
-- checked offline - the log says "late queue (...): on" or "none". Until a hook is on, Chapter 3 runs late jobs
-- right away like Chapter 2: code that animates a mesh in Chapter 3 must check P.Late.hooked first. A hidden
-- widget doesn't tick: jobs then wait (64 at most, the oldest dropped) - Late.at = os.clock() of the last run.
-- Round 6 (Chapter 3): Late.eframe = engine frame counter (advanced by Late.engine_frame() whenever the engine's
-- real-time clock has a new value - set up in hook_tick; it advances offline too). Late.reset[label] = function
-- that clears a "queued" flag when a job with that label is dropped (64 cap, world change). Late.drive = the
-- Chapter 3 mod-tick driver called from the widget tick (drives the mod tick while the hands don't tick).
local Late = { jobs = {}, hooked = false, every = {}, eframe = 0, reset = {}, failed = {},
    CH3 = { "/Game/Blueprints/Interface/HUDComponents/UI_CrosshairComponent.UI_CrosshairComponent_C:Tick",
            "/Game/Blueprints/Interface/HUDComponents/BPW_Game_UI.BPW_Game_UI_C:Tick" } }
local function late(fn, label)
    -- Chapter 2 has no late hook (and never froze like this): run right away, as before; Chapter 3 the same
    -- until one of its widget hooks is on
    if CHAPTER ~= 1 and not (CHAPTER == 3 and Late.hooked) then pcall(fn); return end
    if #Late.jobs >= 64 then Late.drop({ table.remove(Late.jobs, 1) }) end
    Late.jobs[#Late.jobs + 1] = { fn, label }
end
-- jobs thrown away without running: clear their owners' "queued" flags (else e.g. H2.job stays true forever)
Late.drop = function(jobs)
    for _, j in ipairs(jobs or {}) do
        local r = Late.reset[j[2]]
        if r then pcall(r) end
    end
end
local function late_run()
    -- the crosshair widget can tick in a NEW world (respawn / Load Game) before the player tick has noticed
    -- it: queued jobs hold objects of the old world - drop them, and clear every cache first
    local G0 = _G.PoppyCoop and _G.PoppyCoop.Game        -- (Game is declared further down in this file)
    if G0 and G0.world_check and not G0.world_check() then Late.drop(Late.jobs); Late.jobs = {}; return end
    -- (Chapter 3: a widget class can have several instances ticking: run once per ENGINE frame - Late.eframe
    -- advances offline too; Crumb.frame only counted connected mod ticks, so offline it ran once, then never)
    if CHAPTER == 3 then
        local ef = Late.engine_frame and Late.engine_frame() or Crumb.frame
        if Late.frame == ef then return end
        Late.frame = ef
    end
    Late.runs = (Late.runs or 0) + 1
    local c0 = os.clock()
    Late.at = c0
    if Late.stuck then Late.stuck = false; log("late queue: running again") end
    -- 1.9.6: a friend's replayed game calls first (coop_world P.apply_drain - they ran before the late jobs until now)
    if Late.first then crumb("late first"); local ok, err = pcall(Late.first); if not ok then log("late first: %s", tostring(err)) end end
    local jobs = Late.jobs
    Late.jobs = {}
    for _, j in ipairs(jobs) do
        crumb("late " .. tostring(j[2]))
        local ok, err = pcall(j[1])
        if not ok then log("late job %s: %s", tostring(j[2]), tostring(err)) end
    end
    for _, h in ipairs(Late.every) do
        crumb("late every " .. tostring(h[2]))
        local ok, err = pcall(h[1])
        if not ok then log("late %s: %s", tostring(h[2]), tostring(err)) end
    end
    crumb("late done")
    local P0 = _G.PoppyCoop
    if P0 and P0.Perf then P0.Perf.sec.late = (P0.Perf.sec.late or 0) + os.clock() - c0; P0.Perf.lua = P0.Perf.lua + os.clock() - c0 end
end
local LATE_HOOK = "/Game/Assets/Widgets/CrosshairUI.CrosshairUI_C:Tick"
local function late_hook()
    if Late.hooked or (CHAPTER ~= 1 and CHAPTER ~= 3) then return end
    if Late.next_try and os.clock() < Late.next_try then return end
    Late.next_try = os.clock() + 2
    if CHAPTER == 3 then
        -- a widget's Tick UFunction exists only once its Blueprint is loaded (and only if it has Event Tick):
        -- looked up by path first, never RegisterHook on a name that isn't there
        Late.ch3_tries = (Late.ch3_tries or 0) + 1
        local list = {}
        if type(Config.late_hook) == "string" and Config.late_hook:find(":Tick$") then list[1] = Config.late_hook end
        for _, h in ipairs(Late.CH3) do list[#list + 1] = h end
        for _, h in ipairs(list) do
            local fn = (Late.failed[h] or 0) < 3 and try(StaticFindObject, h)
            if valid(fn) then
                -- (the widget tick also drives the mod tick while the GrabPack hands don't tick: Late.drive)
                local ok, err = pcall(RegisterHook, h, function()
                    if Late.drive then pcall(Late.drive) end
                    late_run()
                end)
                Late.hooked = ok
                if ok then Late.hooked_at = os.clock() else Late.failed[h] = (Late.failed[h] or 0) + 1 end
                if ok or Late.failed[h] == 1 then log("late queue (%s): %s", h, ok and "on" or ("FAILED " .. tostring(err))) end
                if ok then return end
            end
        end
        if Late.ch3_tries == 30 then log("late queue: none of the Chapter 3 widget ticks found yet (animation jobs run in the tick)") end
        return
    end
    if not StaticFindObject("/Game/Assets/Widgets/CrosshairUI.CrosshairUI_C") then return end   -- not loaded yet
    local ok, err = pcall(RegisterHook, LATE_HOOK, function() late_run() end)
    Late.hooked = ok
    log("late queue (crosshair tick): %s", ok and "on" or ("FAILED " .. tostring(err)))
end

-- (modreview 12-23) our own connection broke and came back: we get a new id and a "J" line for everybody, as if they had just joined. What we
-- remember from before the break is older than theirs: Coop.news(t) = may a join handler send what we know since t? (true for real newcomers)
-- (net 12-23, measured with the real helper: Net.Back) the helper notices a break only after ~10 s. Connection closed: the others see us leave and join.
-- Connection only silent > 10 s (wifi): they never see it and go on counting their messages, our helper starts at 1 again: we get NO reliable line any
-- more until the helper is started again. So: what our joins send waits until a friend's first reliable line; only figures for 4 s = new helper.
Net.Back = { seen = {}, ran = {}, held = {}, tries = 0 }
function Net.id_change(old)
    local B = Net.Back
    if old >= 0 then
        if not B.relink then Net.lost_from, B.tries = Net.heard or -100, 0 end      -- (nothing we did after the last sign of life may have reached them)
        B.on, B.held, B.s, B.relink = nil, {}, nil, nil
        if not B.told and _G.PoppyCoop and _G.PoppyCoop.popup then B.told = true; pcall(_G.PoppyCoop.popup, "Connection lost - reconnecting...", "warn") end
    end
    if Net.myid >= 0 and Net.lost_from then B.on, B.s = true, nil end
end
function Net.Back.join(id, name)                     -- a join line: true = wait with the join handlers
    local B = Net.Back
    local old = B.seen[name]
    B.seen[name] = true
    if id >= 900 then return false end
    if not old then Net.push("D " .. id, "fresh 1") end      -- (we know nothing of what he did: see the "fresh" event)
    if not (B.on and old) then return false end
    B.held[#B.held + 1] = { id, name }
    Net.push("D " .. id, "alive 1")
    return true
end
function Net.Back.release()
    local B, held = Net.Back, Net.Back.held
    B.on, B.held, B.s, B.tries = nil, {}, nil, 0
    if B.told and _G.PoppyCoop and _G.PoppyCoop.popup then pcall(_G.PoppyCoop.popup, "Reconnected", "join") end
    B.told = nil
    for _, h in ipairs(held) do
        if Net.players[h[1]] and Net.players[h[1]].name == h[2] then
            B.ran[h[1]], Net.old_friend = game_time, true
            for _, f in ipairs(Handlers.join) do pcall(f, h[1], h[2]) end
            Net.old_friend = nil
        end
    end
end
function Net.Back.tick()                             -- (from net_poll, all lines handled)
    local B = Net.Back
    if not (B.on and B.s) or game_time - B.s < 4 or not Net.connected then return end
    if B.tries >= 3 then log("network: still no reliable line - giving up"); return B.release() end
    B.tries = B.tries + 1
    log("network: we see the friends move but nothing else arrives - starting the helper again (%d)", B.tries)
    pcall(function() Net.up:write("QUIT\n"); Net.up:flush() end)
    Net.close()
    Net.quiet_leave = true
    for id in pairs(Net.players) do for _, h in ipairs(Handlers.leave) do pcall(h, id) end end
    Net.quiet_leave = nil
    Net.players, Net.launched_at, Net.last_try, B.relink = {}, -100, -100, true
    local old = Net.myid
    Net.myid = -1
    Net.id_change(old)
end
local function on_line(line)
    local k = line:sub(1, 1)
    if k == "I" then
        local id, st, np, rtt = line:match("^I (%-?%d+) (%S+) (%d+) (%-?%d+)")
        local old = Net.myid
        Net.myid, Net.status, Net.npeers, Net.rtt = tonumber(id), st, tonumber(np), tonumber(rtt)
        if Net.myid ~= old then Net.id_change(old) end
    elseif k == "S" then
        local id, payload = line:match("^S (%d+) (.*)$")
        id = tonumber(id)
        -- a late state line of a player who just left must not bring them back as a figure nobody removes
        if id and Net.gone[id] and game_time - Net.gone[id] < 15 then id = nil end
        if id then
            local p = Net.players[id] or { name = "P" .. id }
            Net.players[id] = p
            p.state, p.state_time = payload, game_time
            Net.heard = game_time
            if Net.Back.on and not Net.Back.s and id < 900 then Net.Back.s = game_time end
        end
    elseif k == "R" then
        local id, payload = line:match("^R (%d+) (.*)$")
        id = tonumber(id)
        if Net.Back.on and id and id < 900 then Net.Back.release() end
        local parts = { payload }
        if payload:sub(1, 5) == "bulk " then
            parts = {}
            for part in (payload:sub(6) .. "\30"):gmatch("([^\30]*)\30") do parts[#parts + 1] = part end
        end
        for _, pl in ipairs(parts) do
            local kind, rest = pl:match("^(%S+)%s?(.*)$")
            Net.rec_add(("%.2f R %s %s"):format(game_time, tostring(id), pl:sub(1, 200)))
            local h = kind and Handlers.event[kind]
            if h then
                crumb("event " .. tostring(kind) .. " " .. tostring(rest):sub(1, 80))
                local ok, err = pcall(h, id, rest)
                if not ok then log("event %s failed: %s", kind, tostring(err)) end
            end
        end
    elseif k == "J" then
        crumb("join " .. line:sub(1, 60))
        local id, name = line:match("^J (%d+) (.*)$")
        id = tonumber(id)
        Net.gone[id] = nil
        -- the same player again under a new id (connection dropped and came back): the old entry is a ghost
        for oid, op in pairs(Net.players) do
            if oid ~= id and oid < 900 and op.name == name and game_time - (op.state_time or 0) > 3 then
                log("%s rejoined (id %d -> %d): old figure removed", name, oid, id)
                Net.quiet_leave = CHAPTER == 2        -- (no "left the game" message: they are back)
                for _, h in ipairs(Handlers.leave) do pcall(h, oid) end
                Net.quiet_leave = nil
                Net.players[oid] = nil
                Net.gone[oid] = game_time
            end
        end
        Net.players[id] = Net.players[id] or {}
        Net.players[id].name = name
        log("%s joined (id %d)", name, id)
        if Net.Back.join(id, name) then return end
        for _, h in ipairs(Handlers.join) do pcall(h, id, name) end
    elseif k == "L" then
        local id = tonumber(line:match("^L (%d+)"))
        local p = Net.players[id]
        -- 1.9.0: the old id of a player who already rejoined (removed above) leaves later: nothing to do
        -- (it logged "0 left" and ran the leave handlers a second time)
        if p then
            log("%s left", p.name or tostring(id))
            Net.quiet_leave = Net.myid < 0 or Net.quiet_l or nil         -- (modreview 12-23: the relay link broke at OUR end, the helper reports everybody as gone)
            for _, h in ipairs(Handlers.leave) do pcall(h, id) end
            Net.quiet_leave = nil
        end
        Net.players[id] = nil
        if id then Net.gone[id] = game_time end
    end
end

-- The helper (PoppyCoopNet.exe, no source) keeps unacknowledged reliable messages in a small queue per link;
-- when it is full it DROPS everything after that ("reliable queue full" in net_*.log). A (re)join made every
-- module send its whole history at once (hundreds of poses, props, ledger events), which overflowed it and
-- lost doors/levers/items for good. So messages are packed: consecutive messages to the same target go into
-- one "bulk" message (up to BULK_BYTES, parts separated by \30), and at most BULK_PER_POLL go out per poll -
-- the rest waits for the next poll, in order.
-- 1.9.5: was 1400, but the helper silently cuts every reliable message (and the state line) at 1100 bytes - the
-- last part of a full message arrived broken (a cut tag / id that was still applied). Nothing longer than
-- BULK_BYTES is ever sent now: lists of entries are split between two entries, anything else that long is not
-- sent at all (and logged) - a cut message is worse than none.
Net.BULK_BYTES, Net.BULK_PER_POLL, Net.BULK_SEP = 1080, 3, "\30"     -- (main.lua is at Lua's 200-locals limit)
Net.STATE_BYTES = 1090
Net.SPLIT = { c3 = true, c5 = true }      -- kinds whose payload is "[!]entry;entry;...": may be split at a ";"
-- queue one reliable line; head = "R" or "D <id>", body = "<kind> <payload>"
function Net.push(head, body)
    local max = Net.BULK_BYTES
    if #body <= max then Net.outbox[#Net.outbox + 1] = head .. " " .. body; return true end
    local kind, rest = body:match("^(%S+) (.*)$")
    if kind and Net.SPLIT[kind] then
        local pre = rest:sub(1, 1) == "!" and "!" or ""
        local start = kind .. " " .. pre
        local cur = nil
        for e in rest:sub(#pre + 1):gmatch("[^;]+") do
            if #start + #e > max then log("network: an entry of %d bytes (%s) is too long - not sent", #e, kind)
            elseif cur and #cur + 1 + #e <= max then cur = cur .. ";" .. e
            else
                if cur then Net.outbox[#Net.outbox + 1] = head .. " " .. cur end
                cur = start .. e
            end
        end
        if cur then Net.outbox[#Net.outbox + 1] = head .. " " .. cur end
        return true
    end
    Net.too_long = Net.too_long or {}
    if not Net.too_long[kind or "?"] then
        Net.too_long[kind or "?"] = true
        log("network: a '%s' message of %d bytes is too long for the helper - not sent", tostring(kind), #body)
    end
    return false
end
-- the state line: whole tokens only (the helper would cut it in the middle of one)
function Net.fit_state(s)
    if #s <= Net.STATE_BYTES then return s end
    local cut = s:sub(1, Net.STATE_BYTES + 1):match("^(.*) ") or ""
    if game_time - (Net.state_cut_at or -100) > 60 then
        Net.state_cut_at = game_time
        log("network: state line of %d bytes shortened to %d", #s, #cut)
    end
    return cut
end
function Net.pack_outbox()
    local BULK_BYTES, BULK_PER_POLL, BULK_SEP = Net.BULK_BYTES, Net.BULK_PER_POLL, Net.BULK_SEP
    local out, i, n = {}, 1, #Net.outbox
    while i <= n and #out < BULK_PER_POLL do
        local line = Net.outbox[i]
        local head, body = line:match("^(R) (.*)$")
        if not head then head, body = line:match("^(D %d+) (.*)$") end
        if not head or #body + 5 > BULK_BYTES or body:find(BULK_SEP, 1, true) then
            out[#out + 1] = line; i = i + 1
        else
            local parts, size = { body }, #body + 5          -- (5 = "bulk ")
            i = i + 1
            while i <= n do
                local l2 = Net.outbox[i]
                if l2:sub(1, #head + 1) ~= head .. " " then break end
                local b2 = l2:sub(#head + 2)
                if b2:find(BULK_SEP, 1, true) or size + #b2 + 1 > BULK_BYTES then break end
                parts[#parts + 1] = b2; size = size + #b2 + 1
                i = i + 1
            end
            out[#out + 1] = #parts == 1 and line or (head .. " bulk " .. table.concat(parts, BULK_SEP))
        end
    end
    local rest = {}
    for k = i, n do rest[#rest + 1] = Net.outbox[k] end
    Net.outbox = rest
    if #rest > 2000 then log("network: %d messages waiting to be sent", #rest) end
    return out
end

-- (first 12-23, bug 29, LIVE: the mod's tick is the player's tick - in the main menu and during the intro tape of a New Game (a film of the
-- menu's PlayMenu widget) there is none: nothing was read.) Game.menu_tick runs there from that widget's own Tick: what comes in
-- waits, in order, for our level.
function Net.menu_line(line, handle)
    local k = line:sub(1, 1)
    if k == "I" then return handle(line) end
    if k == "S" then Net.back_s = Net.back_s or {}; Net.back_s[line:match("^S (%d+)") or "?"] = line; return end
    Net.back = Net.back or {}
    if #Net.back < 20000 then Net.back[#Net.back + 1] = line end
end
-- (net 12-23) lost and back between two polls: the answer has our id (never -1), "left" for EVERY friend and "joined" again; no round trip time measured yet
function Net.hidden_loss(q)
    local l, n, nm = {}, 0, nil
    local rtt
    for i = q.i, q.n do
        local s = q[i]
        local id = tonumber(s:match("^L (%d+)"))
        if s:sub(1, 2) == "I " then rtt = tonumber(s:match("(%-?%d+)%s*$")); if s:find("^I %-1") then return false end end
        if id and id < 900 and Net.players[id] then l[Net.players[id].name or ""] = 0; n = n + 1 end
        nm = s:match("^J %d+ (.*)$")
        if nm and l[nm] then l[nm] = 1 end
    end
    if n == 0 or (rtt or 0) >= 0 then return false end
    for _, v in pairs(l) do if v == 0 then return false end end
    for id in pairs(Net.players) do if id < 900 and l[Net.players[id].name or ""] == nil then return false end end
    return true
end
-- One synchronous round trip with the helper. state_line may be nil.
local function net_poll(state_line)
    if not Net.connected then return end
    local p0 = os.clock()
    -- 1.9.6: the whole answer (up to ".") is read first, then handled. An engine error inside a handler (e.g. a
    -- friend's event replayed with the wrong parameter count) is a UE4SS error that escapes pcall and aborts this
    -- whole function: before, the rest of the answer stayed in the pipe and every later poll read the answer of
    -- the poll before (one poll behind for the rest of the session), and the lines after the bad one were lost.
    -- Now the unhandled lines wait in Net.inq and are handled on the next poll.
    local q = Net.inq
    if not q then q = { i = 1, n = 0 }; Net.inq = q end
    if Net.back and not Net.menu then                 -- (what came in during the main menu / intro tape, in order: see Net.menu_line)
        for _, l in ipairs(Net.back) do q.n = q.n + 1; q[q.n] = l end
        for _, l in pairs(Net.back_s or {}) do q.n = q.n + 1; q[q.n] = l end
        Net.back, Net.back_s = nil, nil
    end
    local ok, err = pcall(function()
        if state_line then Net.up:write("S ", Net.fit_state(state_line), "\n") end
        for _, l in ipairs(Net.pack_outbox()) do Net.up:write(l, "\n") end
        Net.up:write("POLL\n")
        Net.up:flush()
        for _ = 1, 10000 do
            local line = Net.down:read("l")
            if line == nil then error("helper closed pipe") end
            if line == "." then break end
            -- a bulk line is split here: a part whose handler breaks off loses only itself, not the parts after it
            local rid, bl = line:match("^R (%d+) bulk (.*)$")
            if rid then
                for part in (bl .. "\30"):gmatch("([^\30]*)\30") do q.n = q.n + 1; q[q.n] = "R " .. rid .. " " .. part end
            else
                q.n = q.n + 1
                q[q.n] = line
            end
        end
    end)
    Net.handle_t, Net.lines_n = 0, 0
    if Net.myid >= 0 and Net.hidden_loss(q) then local id = Net.myid; Net.myid = -1; Net.id_change(id); Net.myid = id; Net.id_change(-1); Net.quiet_l = true end
    while q.i <= q.n do
        local line = q[q.i]
        q[q.i] = nil
        q.i = q.i + 1
        local h0 = os.clock()
        local okl, errl = true, nil
        if not Net.menu then okl, errl = pcall(on_line, line)
        else okl, errl = pcall(Net.menu_line, line, on_line) end
        if not okl then log("network line failed: %s", tostring(errl)) end
        Net.handle_t, Net.lines_n = Net.handle_t + (os.clock() - h0), Net.lines_n + 1
    end
    q.i, q.n, Net.quiet_l = 1, 0, nil
    do   -- 1.7.7: a stalled helper blocks the game thread - make it visible
        local pd, P0 = os.clock() - p0, _G.PoppyCoop
        if P0 and P0.Perf and P0.Perf.sec then P0.Perf.sec.net = (P0.Perf.sec.net or 0) + pd end
        -- 1.9.4: split into waiting for the helper and handling what came in (a steady ~16 ms once a second was
        -- seen in Chapter 5: one Windows timer tick = the helper, more = the mod)
        if pd > 0.015 then
            log("slow: net poll %.1f ms (handling %d message(s): %.1f ms)", pd * 1000, Net.lines_n or 0, (Net.handle_t or 0) * 1000)
        end
    end
    if not ok then
        log("helper link lost: %s", tostring(err))
        local P2 = _G.PoppyCoop
        if P2 and P2.popup then pcall(P2.popup, "Connection lost - reconnecting...", "warn") end
        Net.was_lost = true
        net_close()
        if Net.myid >= 0 then local old = Net.myid; Net.Back.told = true; Net.myid = -1; Net.id_change(old); Net.Back.told = nil end
        Net.quiet_leave = CHAPTER == 2                -- (OUR link broke: the friends did not leave)
        for id in pairs(Net.players) do for _, h in ipairs(Handlers.leave) do pcall(h, id) end end
        Net.quiet_leave = nil
        Net.players = {}
    end
    Net.Back.tick()
end

-- public API for other modules
local Coop = {}
function Coop.send_event(kind, payload) return Net.push("R", kind .. (payload and (" " .. payload) or "")) end
function Coop.send_to(id, kind, payload) return Net.push(("D %d"):format(id), ("%s %s"):format(kind, payload or "")) end
-- 1.9.5: list[i..n] as as many "<prefix>entry;entry;..." messages as needed: by BYTES (see Net.BULK_BYTES), and
-- at most `count` entries each. to = player id or nil (everyone). An entry that is too long alone is skipped.
function Coop.send_list(to, kind, prefix, list, i, n, count)
    local max = Net.BULK_BYTES - #kind - 1 - #prefix
    local cur, size = {}, 0
    local function out()
        if #cur == 0 then return end
        local s = prefix .. table.concat(cur, ";")
        if to then Coop.send_to(to, kind, s) else Coop.send_event(kind, s) end
        cur, size = {}, 0
    end
    for k = i or 1, n or #list do
        local e = list[k]
        if #e > max then log("network: an entry of %d bytes (%s) is too long - not sent", #e, kind)
        else
            if #cur > 0 and (size + 1 + #e > max or #cur >= (count or 1000)) then out() end
            size = size + #e + (#cur > 0 and 1 or 0)
            cur[#cur + 1] = e
        end
    end
    out()
end
function Coop.on(kind, fn) Handlers.event[kind] = fn end
-- The "lead" (sends world history to late joiners): the host in host mode, or on a dedicated server
-- the lowest player id in the room (the first to join; the next one takes over if they leave).
function Coop.is_host()
    if Config.mode == "host" then return true end
    if Net.myid < 0 then return false end
    -- only players whose game is really there count: after a crash the dead game's connection lingers in the
    -- room for ~30 s (same name, no state updates). With it as the "lead", nobody sent the world history to
    -- the player who came back, and everything done before was missing for them.
    for id, pl in pairs(Net.players) do
        local alive = pl.state_time and game_time - pl.state_time < 3
        if id < Net.myid and alive and pl.name ~= Config.name then return false end
    end
    return true
end
function Coop.active() return Net.connected and Net.myid >= 0 end
function Coop.away() return Net.myid < 0 and Net.lost_from ~= nil end      -- (the link to the room is broken, the helper tries again: what we do now is remembered and sent when we are back)
function Coop.news(t)
    if not Net.old_friend or not Net.lost_from or _G.PoppyCoop.Resync then return true end
    return t ~= nil and t >= Net.lost_from
end
function Coop.returned() return Net.old_friend == true and not _G.PoppyCoop.Resync end
Coop.on("alive", function() end)                      -- (any reliable line will do: see Net.Back)
Coop.on("fresh", function(from)                       -- he never met us: a newcomer or a restarted game. If we took him for somebody who knows everything: all of it now
    local pl, P2 = Net.players[from], _G.PoppyCoop
    if not pl or not Net.Back.ran[from] or game_time - Net.Back.ran[from] > 30 then return end
    Net.Back.ran[from] = nil
    P2.Resync = true
    for _, h in ipairs(Handlers.join) do pcall(h, from, pl.name) end
    P2.Resync = nil
end)

------------------------------------------------------------------- game side
local Game = { pc = nil, pawn = nil, map = "?", world = nil }

function Game.menu_tick()                             -- (from PlayMenu_C:Tick, game thread; see Net.menu_line)
    local t = os.clock()
    local dt = t - (Game.menu_at or -100)
    if dt < 0.05 or Config.mode == "off" or Game.loading then return end
    Game.menu_at = t
    game_time = game_time + math.min(dt, 0.25)
    local pc = SafeUE.player_controller()
    if not pc or try(function() return SafeUE.world():GetFName():ToString() end) ~= "MainMenu" then return end
    Game.pc, Net.menu = pc, true
    Game.chat_req = false                            -- (no chat in the menu)
    local ok, err = pcall(function() net_try_connect(); net_poll(nil) end)
    Net.menu = false
    Game.pc = nil
    if not ok and not Game.menu_err then Game.menu_err = true; log("menu tick: %s", tostring(err)) end
end
Game.MENU_FN = "/Game/Assets/Widgets/UISystems/MainMenuUI/PlayMenu.PlayMenu_C:Tick"
function Game.menu_hook()                             -- (only from a game-thread hook: ClientRestart in the menu)
    if CHAPTER ~= 2 or Game.menu_hooked then return end
    local f = try(StaticFindObject, Game.MENU_FN)
    if not valid(f) then return end
    local ok, err = pcall(RegisterHook, Game.MENU_FN, function() Game.menu_tick() end)
    Game.menu_hooked = true
    log("network in the menu / intro tape: %s", ok and "on" or tostring(err))
end

local function refresh_player()
    local pc = SafeUE.player_controller()                -- fresh every time (crash fix)
    Game.why = pc and "safe" or "safe-nil"
    if not pc and valid(Game.tick_pawn) then             -- after RestartLevel the lookups above can fail
        pc = try(function() local c = Game.tick_pawn:GetController(); return c:IsValid() and c or nil end)
        Game.why = pc and "tickpawn" or "tickpawn-nil"
    elseif not pc then Game.why = "safe-nil, no tick pawn (" .. tostring(Game.tick_pawn) .. ")" end
    Game.pc = pc
    if not pc then Game.pawn = nil; return false end
    local pawn = try(function() return pc.Pawn end)
    -- experimental chapters run without the player blueprint's tick: a menu / camera pawn has no movement
    -- component (calling it logs an engine error every frame), so only a real walking character counts
    if EXPERIMENTAL and valid(pawn) and not valid(try(function() return pawn.CharacterMovement end)) then pawn = nil end
    Game.pawn = valid(pawn) and pawn or nil
    local full = try(function() return pc:GetFullName() end) or ""
    Game.map = full:match("/Game/[%w_/]-/([%w_]+)%.[%w_]+:") or full:match("/Game/([%w_]+)%.") or "?"
    return Game.pawn ~= nil
end

local SenderCaps = {}
-- GrabPack hands are native GrabpackHand actors (HandSlot 0 = Left/blue, 1 = Right/red).
-- While a hand is launched it flies away from the player; we send its world position so other
-- players see the hand shoot out on a cable. Found once (then every few seconds), owner-checked,
-- and switched off for the session after any engine error (errors leak Lua C stack).
-- (Chapter 3: off. There is no GrabpackHand class (its hands are WiredHand, shown by coop_extra.lua from the
-- figure's own fists), so FindAllOf only walked every object every 3 s - and hand_pose_job's GetSocketLocation
-- on an animated hand would run inside the hands' actor tick there: the Chapter 1 deadlock)
-- (1.9.5: Chapter 5 off as well. Its hands are PoppyGrabPackHand, so this FindAllOf could never find one. Don't just
-- rename the class: hand_pose_job's bone reads would then run inside the player's tick = the same deadlock)
local HandScan = { at = -100, list = {}, off = CHAPTER == 3 or CHAPTER == 5, logged = false }
Late.reset.hand_pose = function() HandScan.job = false end
-- 1.7.7: never IsValid() a kept hand (an area streaming out frees it: crash in UE4SS IsValid) - find it again
-- by path and check the address
HandScan.alive = function(e)
    local o = e.path and try(StaticFindObject, e.path)
    if not (o and valid(o)) or try(function() return o:GetAddress() end) ~= e.addr then return false end
    e.a = o
    return true
end
local function owned_by(a, pawn_addr)
    local o = a
    for _ = 1, 4 do
        local ok, nxt = pcall(function() return o:GetOwner() end)
        if not ok or not valid(nxt) then return false end
        if nxt:GetAddress() == pawn_addr then return true end
        o = nxt
    end
    return false
end
local function scan_hands(pawn)
    HandScan.at = game_time
    HandScan.list = {}
    local all = try(function() return FindAllOf("GrabpackHand") end) or {}
    local pa = try(function() return pawn:GetAddress() end)
    local mine, other = {}, {}
    for _, h in ipairs(all) do
        if valid(h) then
            local slot = try(function() return h.HandSlot end)
            if type(slot) == "number" and (slot == 0 or slot == 1) then
                -- 1.7.7: path + address kept, the hand is looked up fresh before each use (HandScan.alive)
                local e = { a = h, slot = slot, addr = try(function() return h:GetAddress() end),
                            path = try(function() return h:GetFullName():match("^%S+ (.+)$") end) }
                if pa and owned_by(h, pa) then mine[#mine + 1] = e else other[#other + 1] = e end
            end
        end
    end
    -- if ownership can't be read, fall back to "the player's hands are the ones nearest the player"
    HandScan.list = #mine > 0 and mine or other
    HandScan.owned = #mine > 0
    if not HandScan.logged and #all > 0 then
        HandScan.logged = true
        log("grabpack hands: %d found, %d owned by you%s", #all, #mine, #mine == 0 and " (using nearest)" or "")
    end
end
-- (1.8.8: every property name is a fixed string here - built at run time with "..", the names left dangling
-- pointers in UE4SS's member-name cache once Lua freed them: the CH2 crash at UE4SS+0x44c12b, see SafeUE.nm)
local CH2_HANDS = { { tag = "L", ext = "Extended Hand L", obj = "Extendo Hand L", rope = "ExtendoRope L",
                      el = "L Rope Electricity Travel", eli = "L In Rope Electricity Travel" },
                    { tag = "R", ext = "Extended HandR", obj = "Extendo Hand R", rope = "ExtendoRope R",
                      el = "R Rope Electricity Travel", eli = "R In Rope Electricity Travel" } }
-- Chapter 2 hands (like Chapter 1): the flying part of an ExtendoHand is its "Hand Rig" - the same handL_rig
-- mesh the figure carries - played by a single-node animation (open, grab...). Sent: the rig's world
-- position + rotation (L=x,y,z,pitch,yaw,roll,scale,...) and the animation asset + position (LA=path,pos*1000).
-- Animation reads happen at the late point (h2_pose_job): reading a skeletal mesh's animation inside an actor
-- tick waited on animation tasks and froze the game (bridges, see coop_extra).
local H2 = { pose = {}, job = false, logged = false }
Late.reset.hand_pose2 = function() H2.job = false end
local function h2_pose_job()
    H2.job = false
    local pawn = Game.pawn
    if not valid(pawn) then return end
    for _, h in ipairs(CH2_HANDS) do
        local v = nil
        pcall(function()
            local a = pawn[h.obj]
            if not a:IsValid() then return end
            local c = a["Hand Rig"]
            local ai = c.AnimScriptInstance
            if not ai or ai:GetAddress() == 0 then return end
            local as = ai.CurrentAsset
            if as and as:GetAddress() ~= 0 then
                local path = as:GetFullName():match("^%S+ (.+)$")
                if path and not path:find("[%s,]") then v = ("%s,%d"):format(path, math.floor(c:GetPosition() * 1000 + 0.5)) end
            end
        end)
        H2.pose[h.tag] = v
        if v and not H2.logged then H2.logged = true; log("hand pose sync: %s", v) end
    end
end
-- the real cable (Extendo_Rope "Rope Points Array": launcher end, corners it wraps around, hand end): only the
-- corners are sent - points near the launcher or the hand are left out
function H2.rope_corners(pawn, h, hand)
    local r = try(function() local x = pawn[h.rope]; return x:IsValid() and x or nil end)
    if not r then return nil end
    local pts = {}
    pcall(function()
        r["Rope Points Array"]:ForEach(function(_, e) local v = e:get(); pts[#pts + 1] = { v.X, v.Y, v.Z } end)
    end)
    if #pts < 3 then return nil end
    local first = pts[1]
    local out = {}
    for i = 2, #pts - 1 do
        local v = pts[i]
        local d1 = (v[1] - first[1]) ^ 2 + (v[2] - first[2]) ^ 2 + (v[3] - first[3]) ^ 2
        local d2 = (v[1] - hand.X) ^ 2 + (v[2] - hand.Y) ^ 2 + (v[3] - hand.Z) ^ 2
        if d1 > 40 * 40 and d2 > 40 * 40 and #out < 8 then out[#out + 1] = ("%.0f,%.0f,%.0f"):format(v[1], v[2], v[3]) end
    end
    return #out > 0 and table.concat(out, ";") or nil
end
local function hand_tokens_ch2(pawn, loc)
    local out = ""
    local any = false
    for _, h in ipairs(CH2_HANDS) do
        local a = try(function() return pawn[h.obj] end)
        if a and valid(a) then
            local rig = try(function() local c = a["Hand Rig"]; return c:IsValid() and c or nil end)
            local hl, hr, sc
            if rig then
                pcall(function() hl, hr, sc = rig:K2_GetComponentLocation(), ROTIN(rig:K2_GetComponentRotation()), rig:K2_GetComponentScale() end)
            end
            -- the ExtendoHand actor stays at the launcher; its "Hand Pivot" component is what flies
            hl = hl or try(function() return a["Hand Pivot"]:K2_GetComponentLocation() end)
                or try(function() return a.Palm:K2_GetComponentLocation() end)
            if hl then
                local dx, dy, dz = hl.X - loc.X, hl.Y - loc.Y, hl.Z - loc.Z
                local d2 = dx * dx + dy * dy + dz * dz
                -- (grab 12-21, "a flower / hand on your chest at a door": a hand that is out but still at / back at its launcher (door
                -- handle animation, start / end of a shot) was drawn at the figure's chest, which is where our launcher is. Not sent then)
                local al = try(function() return a:K2_GetActorLocation() end)
                if al and (hl.X - al.X) ^ 2 + (hl.Y - al.Y) ^ 2 + (hl.Z - al.Z) ^ 2 < 45 * 45 then d2 = 0 end
                -- the ExtendoHand actor only exists while the hand is out: send it from the first frame
                if d2 > 20 * 20 and d2 < 4000 * 4000 then
                    if hr and sc then
                        out = out .. (" %s=%.0f,%.0f,%.0f,%d,%d,%d,%d,100,0,0"):format(h.tag, hl.X, hl.Y, hl.Z,
                            math.floor(hr.Pitch + 0.5), math.floor(hr.Yaw + 0.5), math.floor(hr.Roll + 0.5), math.floor(math.abs(sc.X) * 1000 + 0.5))
                        local pose = H2.pose[h.tag]
                        if pose then out = out .. (" %sA=%s"):format(h.tag, pose) end
                        local corners = H2.rope_corners(pawn, h, hl)
                        if corners then out = out .. (" %sP=%s"):format(h.tag, corners) end
                        -- power flowing through the cable (green hand carrying electricity)
                        local el = (tonumber(try(function() return pawn[h.el] end)) or 0)
                            + (tonumber(try(function() return pawn[h.eli] end)) or 0)
                        if el > 0.01 then out = out .. (" %sE=1"):format(h.tag) end
                        any = true
                    else
                        out = out .. (" %s=%.0f,%.0f,%.0f"):format(h.tag, hl.X, hl.Y, hl.Z)
                    end
                end
            end
        end
    end
    if any and not H2.job then H2.job = true; late(h2_pose_job, "hand_pose2") end
    if not any then H2.pose = {} end
    return out
end
-- runs at UE4SS's game-thread point (not inside an actor tick): reads the launched hands' bone transform
-- and grab state for the next state line
local function hand_pose_job()
    HandScan.job = false
    local pose = {}
    for _, e in ipairs(HandScan.list or {}) do
        local ok, v = pcall(function()
            if not HandScan.alive(e) then return nil end
            local par = e.a:GetAttachParentActor()
            local name = par and par:IsValid() and par:GetFName():ToString() or ""
            if name:find("Gun", 1, true) then return nil end            -- resting on its launcher
            local sk = e.a.SK_Hand
            local bone = FName("Hand_L")
            local l, r, sc = sk:GetSocketLocation(bone), ROTIN(sk:GetSocketRotation(bone)), sk:K2_GetComponentScale()
            local ai = sk.AnimScriptInstance
            local bits, dfp, th = 0, 100, 0
            if ai and ai:GetAddress() ~= 0 then
                bits = (ai["IsActive"] == true and 1 or 0) + (ai["IsTouched"] == true and 2 or 0) + (ai["IsSmacked"] == true and 4 or 0)
                dfp, th = tonumber(ai["Distance From Palm"]) or 100, tonumber(ai["Thickness"]) or 0
            end
            local hold = try(function() return e.a:GetIsGrabbing() end) == true or try(function() return e.a:GetIsHolding() end) == true
                or try(function() return e.a.bIsPulling end) == true
            if hold then bits = bits + 8 end
            return ("%.0f,%.0f,%.0f,%d,%d,%d,%d,%d,%d,%d"):format(l.X, l.Y, l.Z, math.floor(r.Pitch + 0.5), math.floor(r.Yaw + 0.5),
                math.floor(r.Roll + 0.5), math.floor(math.abs(sc.X) * 1000 + 0.5), math.floor(dfp + 0.5), math.floor(th * 10 + 0.5), bits)
        end)
        if ok and v then pose[e.slot] = v end
    end
    HandScan.pose = pose
end
-- 1.8.6: Chapter 1 power puzzles. The GrabPack's wire (native Rope) keeps its corners out of reach, but the poles
-- it wraps around say so: PowerConduit_C.PowerReceiver:IsReceivingPower() (native, no params) - in OUR world only
-- our own cable powers them. While a hand is out and poles near its cable get power: " xE=1" (green cable at the
-- friends') and " xP=corners" (those poles, chained from the hand back towards us). The pole list is cached 5 s
-- (forgotten when a level unloads), the powered ones are read at most 5x a second and shared by both hands.
H2.c1 = { at = -100, list = {}, pw_at = -100, on = {} }
function H2.ch1_powered()
    local C = H2.c1
    if game_time - C.pw_at < 0.2 then return C.on end
    C.pw_at = game_time
    if game_time - C.at > 5 then
        C.at, C.list = game_time, {}
        for _, a in ipairs(FindAllOf("PowerConduit_C") or {}) do
            if valid(a) and not a:GetFullName():find("Default__", 1, true) then C.list[#C.list + 1] = a end
        end
    end
    C.on = {}
    for _, a in ipairs(C.list) do
        if valid(a) then
            local rc = a.PowerReceiver
            if valid(rc) and rc:IsReceivingPower() == true then
                local l = a:K2_GetActorLocation()
                C.on[#C.on + 1] = { l.X, l.Y, l.Z + 150 }            -- (the top of the pole, where the cable runs)
            end
        end
    end
    return C.on
end
function H2.ch1_power(hand_xyz, me)
    local on = {}
    local hx, hy, hz = hand_xyz.X, hand_xyz.Y, hand_xyz.Z
    local reach = math.sqrt((hx - me.X) ^ 2 + (hy - me.Y) ^ 2 + (hz - me.Z) ^ 2)
    for _, v in ipairs(H2.ch1_powered()) do
        -- only poles the cable from us to this hand can run past (a loose ellipse around it): poles powered by
        -- anything else, or by the other hand's cable far away, don't bend or colour this one
        local d = math.sqrt((v[1] - hx) ^ 2 + (v[2] - hy) ^ 2 + (v[3] - hz) ^ 2)
                + math.sqrt((v[1] - me.X) ^ 2 + (v[2] - me.Y) ^ 2 + (v[3] - me.Z) ^ 2)
        if d < reach * 1.6 + 400 then on[#on + 1] = v end
    end
    if #on == 0 then return nil end
    local path, cur = {}, { hx, hy, hz }
    while #on > 0 and #path < 8 do                                  -- nearest first, from the hand towards us
        local bi, bd
        for i, v in ipairs(on) do
            local dd = (v[1] - cur[1]) ^ 2 + (v[2] - cur[2]) ^ 2 + (v[3] - cur[3]) ^ 2
            if not bd or dd < bd then bi, bd = i, dd end
        end
        cur = table.remove(on, bi)
        path[#path + 1] = cur
    end
    local r = {}
    for i = #path, 1, -1 do r[#r + 1] = ("%.0f,%.0f,%.0f"):format(path[i][1], path[i][2], path[i][3]) end   -- (launcher first)
    return table.concat(r, ";")
end
local function hand_tokens(pawn, loc)
    if CHAPTER == 2 then
        local ok, s = pcall(hand_tokens_ch2, pawn, loc)
        return ok and s or ""
    end
    if HandScan.off then return "" end
    -- both hands found (they live as long as the pawn): look again only every 30 s; FindAllOf walks every
    -- engine object (~12 ms) and ran every 3 s
    -- 1.7.7: CH1 never reports hand ownership ("0 owned"), so this FindAllOf (~12 ms) ran every 3 s all session
    if game_time - HandScan.at > ((#HandScan.list >= 2 and (HandScan.owned or CHAPTER == 1)) and 30 or 3) then scan_hands(pawn) end
    if HandScan.want and not HandScan.job then        -- bone + grab state of the real hands: read late
        HandScan.job = true
        late(function() hand_pose_job() end, "hand_pose")
    end
    HandScan.want = false
    local best = {}
    local ok, err = pcall(function()
        for _, e in ipairs(HandScan.list) do
            if HandScan.alive(e) then
                local hl = e.a:K2_GetActorLocation()
                local dx, dy, dz = hl.X - loc.X, hl.Y - loc.Y, hl.Z - loc.Z
                local d2 = dx * dx + dy * dy + dz * dz
                if not best[e.slot] or (not HandScan.owned and d2 < best[e.slot].d2) then
                    best[e.slot] = { d2 = d2, x = hl.X, y = hl.Y, z = hl.Z, e = e }
                end
            end
        end
    end)
    if not ok then HandScan.off = true; log("grabpack hand sync disabled: %s", tostring(err)); return "" end
    local out = ""
    for slot, tag in pairs({ [0] = "L", [1] = "R" }) do
        local b = best[slot]
        if b and b.d2 < 2500 * 2500 then
            local e = b.e
            -- a resting hand hangs on its launcher (attached to the GunComponent); a launched one is
            -- detached - that catches short shots too, which the old distance test (> 1.7 m) missed
            local launched = nil
            if e then                                   -- only our own two hands exist in this game
                local par = try(function() local a = e.a:GetAttachParentActor(); return a and a:IsValid() and a:GetFName():ToString() or "" end)
                if par then launched = not par:find("Gun", 1, true) end
            end
            if launched == nil then launched = b.d2 > 170 * 170 end
            if launched then
                -- the real hand's pose is read at the safe game-thread point (hand_pose_job) and cached;
                -- reading a skeletal mesh inside this tick waited on its animation task and froze the game
                HandScan.want = true
                local hp = HandScan.pose and HandScan.pose[slot]
                local extra = hp and (" %s=%s"):format(tag, hp)
                out = out .. (extra or (" %s=%.0f,%.0f,%.0f"):format(tag, b.x, b.y, b.z))
                if CHAPTER == 1 and not H2.c1_off then
                    local ok, cs = pcall(H2.ch1_power, { X = b.x, Y = b.y, Z = b.z }, loc)
                    if not ok then H2.c1_off = true; log("ch1 power cable sync off: %s", tostring(cs))
                    elseif cs then out = out .. (" %sE=1 %sP=%s"):format(tag, tag, cs) end
                end
            end
        end
    end
    return out
end

-- modules (e.g. coop_extra's motion sync) may append their own tokens to the state line
local function extra_tokens()
    local out = ""
    for _, f in ipairs(Handlers.state) do
        local ok, s = pcall(f)
        if ok and type(s) == "string" then out = out .. s end
    end
    return out
end

local function local_state()
    local pawn = Game.pawn
    local loc = pawn:K2_GetActorLocation()
    local rot = try(function() return ROTIN(Game.pc:GetControlRotation()) end) or ROTIN(pawn:K2_GetActorRotation())
    Game.myx, Game.myy, Game.myyaw = loc.X, loc.Y, rot and rot.Yaw
    local flags = 0
    -- only a real boolean true counts: a property this chapter doesn't have comes back as an
    -- (invalid) object, which Lua treats as true (Chapter 2 puppets were always crouching)
    local function yes(name) return try(function() return pawn[name] end) == true end
    if yes("IsCrouching") or yes("Wants To Crouch?") or yes("bIsCrouched") then flags = flags | 1 end
    if yes("IsSprinting") or yes("Wants to Run?") then flags = flags | 2 end
    if yes("Flashlight On?") or yes("FlashlightOn") then flags = flags | 4 end
    if CHAPTER == 2 and try(function() return pawn["CurrentRight Extendo Hand"] end) == 1 then flags = flags | 32 end   -- green hand
    if CHAPTER == 2 and yes("Has GreenHand Electricity") then flags = flags | 256 end   -- 1.8.6: green hand charged (glows)
    -- 1.9.6: Mommy took the red hand (Chapter 2 keeps hasRightHand? true; the theft sets "Broke Right Hand?") - the
    -- friends' figure of us showed it all the same ("you still have your red hand")
    -- (only while no green hand is on: flag 32)
    if CHAPTER == 2 and (flags & 32) == 0 and yes("Broke Right Hand?") then flags = flags | 128 end
    if Game.dead then flags = flags | 16 end
    if CHAPTER == 2 and Game.unplaced() then flags = flags | 512 end   -- (respawn 12-21) still in our own reload: no teleport target
    -- Chapter 1: the GrabPack and the red hand are found during the chapter (64 no left hand, 128 no right)
    if CHAPTER == 1 then
        if try(function() return pawn["hasLeftHand?"] end) == false then flags = flags | 64 end
        if try(function() return pawn["hasRightHand?"] end) == false then flags = flags | 128 end
    end
    -- airborne + capsule height: probed once; disabled for the session if the engine rejects it
    -- (engine-side errors leak Lua C stack, so never retry a failing call every frame)
    local z = loc.Z
    if SenderCaps.ok ~= false then
        local ok, falling, hh = pcall(function()
            return pawn.CharacterMovement:IsFalling(), pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
        end)
        if ok and type(hh) == "number" then
            SenderCaps.ok = true
            if falling then flags = flags | 8 end
            -- Chapter 2: crouched = the real capsule is low (in a crawl space you stay down after letting go of the
            -- key; the friend's figure stood up through the ceiling)
            if CHAPTER == 2 then flags = hh < 75 and (flags | 1) or (flags & ~1) end
            z = loc.Z - hh + 88          -- normalise: always "standing capsule centre" above the feet
        else
            SenderCaps.ok = false
            log("jump/crouch height detection unavailable: %s", tostring(falling))
        end
    end
    -- trailing token = body colour picked in the launcher (older versions simply ignore it)
    local colour = tostring(Config.color or "yellow"):lower():match("^%a+$") or "yellow"
    -- (1.7.5) Chapter 5 (UE 5.6): the control rotation read in the tick can come back without Yaw/Pitch -
    -- the whole state line failed and friends never saw each other. Fall back to the pawn's rotation, then 0.
    local yaw, pitch = tonumber(try(function() return rot.Yaw end)), tonumber(try(function() return rot.Pitch end))
    if not yaw then
        local ar = try(function() return ROTIN(pawn:K2_GetActorRotation()) end)
        yaw = tonumber(try(function() return ar.Yaw end)) or 0
        pitch = pitch or tonumber(try(function() return ar.Pitch end))
    end
    pitch = pitch or 0
    local lx, ly = tonumber(loc.X) or 0, tonumber(loc.Y) or 0
    return ("%.1f %.1f %.1f %.1f %.1f %d %s %s"):format(lx, ly, tonumber(z) or 0, yaw, pitch, flags, Game.map, colour)
        .. hand_tokens(pawn, loc) .. extra_tokens()
end

-------------------------------------------------------------------- puppets
local Puppets = {}   -- [id] = { body, head, tag, cur = {x,y,z,yaw}, tgt = {...} }
local Assets = {}

-- LoadAsset is only allowed on UE4SS's game-thread queue (calling it from our tick hook raises an
-- engine error, and every engine error leaks Lua C stack until the game crashes). So loading is
-- requested here, at most once per path per session, and the caller looks again a moment later.
local AssetRequested = {}
local function load_async(path)
    -- Chapter 1: never. A synchronous LoadAsset run from UE4SS's ExecuteInGameThread queue (inside a
    -- ProcessEvent) right after a level load is the prime suspect for the game freezes (all threads
    -- waiting); Chapter 1 has every mesh the figures use loaded anyway once the player has the GrabPack.
    -- Chapters 3-5 (Unreal 5 too): the same load during a level load ends in "Flushing async loading while
    -- creating, serializing or postloading an object is not permitted" (crash reports 1.7.4, Chapter 3).
    -- Only Chapter 2 (Unreal 4) loads; the others use what is already loaded (see resolve_assets).
    if CHAPTER ~= 2 then return end
    if not path or AssetRequested[path] or not LoadAsset or not ExecuteInGameThread then return end
    AssetRequested[path] = true
    pcall(ExecuteInGameThread, function() pcall(LoadAsset, path) end)
end
local function find_asset(path)
    local o = try(StaticFindObject, path)
    if valid(o) then return o end
    if not path:find("^/Script/") then load_async(path) end
    return nil
end

local function resolve_assets()
    if Assets.done then return end
    Assets.smactor = find_asset("/Script/Engine.StaticMeshActor")
    Assets.textactor = find_asset("/Script/Engine.TextRenderActor")
    Assets.body = find_asset("/Engine/BasicShapes/Cylinder.Cylinder")
    Assets.head = find_asset("/Engine/BasicShapes/Sphere.Sphere")
    Assets.cube = find_asset("/Engine/BasicShapes/Cube.Cube")
    -- nothing is loaded on demand in Chapters 3-5: a missing cylinder becomes a block body
    if not valid(Assets.body) and CHAPTER >= 3 then Assets.body = valid(Assets.cube) and Assets.cube or Assets.head end
    if not valid(Assets.cube) and CHAPTER >= 3 then Assets.cube = Assets.body end
    if not valid(Assets.body) and Game.pawn and CHAPTER < 3 then   -- (no "Right Gun Mesh" in Chapters 3+)
        -- fall back to borrowing the GrabPack hand mesh from our own player
        local m = try(function() return Game.pawn["Right Gun Mesh"].StaticMesh end)
        if valid(m) then Assets.body = m end
    end
    Assets.head = Assets.head or Assets.body
    -- shapes not loaded yet: a load was requested; look again on the next spawn
    Assets.done = valid(Assets.smactor) and valid(Assets.body) and valid(Assets.cube) or false
    log("assets: actor=%s text=%s body=%s head=%s", tostring(valid(Assets.smactor)), tostring(valid(Assets.textactor)),
        tostring(valid(Assets.body)), tostring(valid(Assets.head)))
end

local function spawn_mesh(mesh, x, y, z, sx, sy, sz)
    local world = UEHelpers.GetWorld()
    if not valid(world) or not Assets.smactor then return nil end
    local a = try(function() return world:SpawnActor(Assets.smactor, { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    if not valid(a) then return nil end
    pcall(function()
        local c = a.StaticMeshComponent
        c:SetMobility(2)
        if mesh then c:SetStaticMesh(mesh) end
        c:SetCollisionEnabled(0)
        c:SetCastShadow(true)
        if CHAPTER == 2 then c:SetReceivesDecals(false) end           -- (first 12-23, bug 21: see f2_spawn)
    end)
    pcall(function() a:SetActorEnableCollision(false) end)
    pcall(function() a:SetActorScale3D({ X = sx, Y = sy, Z = sz }) end)
    return a
end

local function spawn_tag(name, x, y, z)
    local world = UEHelpers.GetWorld()
    if not Assets.textactor or not valid(world) then return nil end
    local a = try(function() return world:SpawnActor(Assets.textactor, { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    if not valid(a) then return nil end
    pcall(function()
        local t = a.TextRender
        t:SetHorizontalAlignment(1)
        t:SetWorldSize(18)
        t:SetTextRenderColor({ R = 255, G = 220, B = 40, A = 255 })
        t:SetCastShadow(false)                       -- (12-18: the name was thrown onto walls as a big black shadow)
        if FText then t:K2_SetText(FText(name)) end
    end)
    pcall(function() a:SetActorEnableCollision(false) end)
    return a
end

-- GrabPack toy figure, built from engine shapes. Offsets in cm from the capsule centre
-- (x forward, y right, z up; feet at about -88). shape: c=cylinder s=sphere b=box
local YEL, TEAL, RED, BLUE, BROWN = "yellow", "teal", "red", "blue", "brown"
local TARGET_RGB = { yellow = { 1, 0.78, 0.05 }, teal = { 0.1, 0.5, 0.55 }, red = { 0.85, 0.06, 0.06 },
                     blue = { 0.12, 0.25, 0.95 }, brown = { 0.5, 0.33, 0.15 }, black = { 0.01, 0.01, 0.01 },
                     -- body colours players can pick in the launcher (used only if the game has a close material)
                     orange = { 1, 0.42, 0.02 }, pink = { 1, 0.35, 0.7 }, purple = { 0.5, 0.15, 0.9 }, green = { 0.15, 0.75, 0.2 } }
local BODY_COLOURS = { yellow = true, orange = true, red = true, pink = true, purple = true, green = true, teal = true, blue = true }
local FIGURE = {
    { "s", YEL,  0,   0,  72, 0.34, 0.34, 0.34, 0 },    -- head
    { "c", YEL,  0,   0,  50, 0.08, 0.08, 0.12, 0 },    -- neck
    { "b", YEL,  0,   0,  22, 0.30, 0.42, 0.48, 0 },    -- torso
    { "b", YEL,  0,   0,  -8, 0.24, 0.34, 0.14, 0 },    -- hips
    { "c", YEL,  0, -10, -50, 0.13, 0.13, 0.72, 0, "leg" },
    { "c", YEL,  0,  10, -50, 0.13, 0.13, 0.72, 0, "leg" },
    { "b", YEL,  6, -10, -85, 0.24, 0.13, 0.06, 0, "foot" },
    { "b", YEL,  6,  10, -85, 0.24, 0.13, 0.06, 0, "foot" },
    { "s", YEL,  0, -26,  38, 0.12, 0.12, 0.12, 0 },    -- shoulders
    { "s", YEL,  0,  26,  38, 0.12, 0.12, 0.12, 0 },
    { "c", YEL, 14, -26,  32, 0.10, 0.10, 0.30, 90, "arm" },   -- upper arms (pointing forward)
    { "c", YEL, 14,  26,  32, 0.10, 0.10, 0.30, 90, "arm" },
    { "c", TEAL, 38, -26, 32, 0.14, 0.14, 0.20, 90, "arm" },   -- GrabPack launchers
    { "c", TEAL, 38,  26, 32, 0.14, 0.14, 0.20, 90, "arm" },
    { "b", BLUE, 54, -26, 36, 0.05, 0.15, 0.20, 0, "arm" },    -- left hand (blue)
    { "b", RED,  54,  26, 36, 0.05, 0.15, 0.20, 0, "arm" },    -- right hand (red)
    { "b", RED, -22,   0, 26, 0.14, 0.40, 0.36, 0 },    -- backpack
    { "c", BROWN, -12, -30, 18, 0.06, 0.06, 0.40, 60 }, -- hose
    { "c", "black", 54, -26, 36, 0.025, 0.025, 0.001, 90, "cable", "L" },   -- launch cables (hidden until a hand flies)
    { "c", "black", 54,  26, 36, 0.025, 0.025, 0.001, 90, "cable", "R" },
}
local HAND_OF = { [BLUE] = "L", [RED] = "R" }

-- Player colours. Earlier versions scanned every material in the game for the closest colour, which
-- was slow (frame freezes) and picked odd things (vent lights, decals, copper). Now: ONE known-good
-- base material - the game's own yellow toy paint - and for each colour a dynamic copy of it with its
-- colour parameter changed. If tinting isn't possible, every part simply gets the plain base material,
-- never a random one.
local BAD_MAT = { "decal", "emiss", "glow", "light", "vent", "copper", "glass", "water", "screen", "neon", "lamp", "fx", "ui" }
local BASE_CANDIDATES = {
    -- the toy plastic with a "Tint" colour (both chapters): every colour comes out right with it
    "/Game/Assets/Materials/Environment_MATS/Instanced_Materials/yellowplastic_MATInst.yellowplastic_MATInst",
    "/Game/Materials/Instances/Environment/MI_Yellow.MI_Yellow",
    "/Game/Materials/Instances/MI_Yellow.MI_Yellow",
    "/Game/Materials/MI_Yellow.MI_Yellow",
}
local Tint = { base = nil, param = nil, mids = {}, tries = 0, next_try = 0, scanned = false, mid_ok = true }
local function bad_name(path)
    local l = tostring(path):lower()
    for _, w in ipairs(BAD_MAT) do if l:find(w, 1, true) then return true end end
    return false
end
local function color_cache_read()
    local t = {}
    local f = io.open(MOD_DIR .. "\\colors.txt", "r")
    if f then
        for line in f:lines() do local k, v = line:match("^(%w+)=(%S+)"); if k then t[k] = v end end
        f:close()
    end
    return t
end
local function color_cache_write(base)
    local f = io.open(MOD_DIR .. "\\colors.txt", "w")
    if not f then return end
    f:write("# PoppyCoop player paint (base material, tinted per player colour)\nbase=", base, "\n")
    f:close()
end
-- the colour parameter of the base material (e.g. "Color" / "Base Color"), never an emissive one
local function find_param(mat)
    -- only material instances have the parameter list: on a plain Material (Chapters 3+ fall back to the
    -- engine's BasicShapeMaterial) ForEach raises an engine error on every try, and engine errors leak
    -- Lua C stack until the game crashes (Chapter 3 test, 1.7.6)
    local cls = try(function() return mat:GetClass():GetFName():ToString() end) or ""
    if not cls:find("MaterialInstance", 1, true) then return nil end
    local found
    pcall(function()
        mat.VectorParameterValues:ForEach(function(_, e)
            if found then return end
            local v = e:get()
            local nm = v.ParameterInfo.Name:ToString()
            local l = nm:lower()
            if not l:find("emiss", 1, true) and (l:find("color", 1, true) or l:find("colour", 1, true) or l:find("tint", 1, true) or l:find("albedo", 1, true)) then
                found = nm
            end
        end)
    end)
    return found
end
local function tint_base()
    -- looked up by its path every time: the paint is a level's material in Chapter 1 (MI_PlasticYellow) and is
    -- freed when that area unloads - the cached object read freed memory (crash when Storage loaded, 1.6.x)
    if Tint.base_path then
        local o = try(StaticFindObject, Tint.base_path)
        if valid(o) then Tint.base = o; return o end
        Tint.base = nil
    end
    if game_time < Tint.next_try or Tint.tries >= 12 then return nil end
    Tint.tries = Tint.tries + 1
    Tint.next_try = game_time + 2.5
    local cands = {}
    cands[1] = BASE_CANDIDATES[1]
    local cached = color_cache_read().base or color_cache_read().yellow
    if cached and not bad_name(cached) then cands[#cands + 1] = cached end
    for i = 2, #BASE_CANDIDATES do cands[#cands + 1] = BASE_CANDIDATES[i] end
    for _, path in ipairs(cands) do
        local o = try(StaticFindObject, path)
        -- (REAL: MI_PlasticYellow, a paint without a colour value, was remembered once - every figure stayed yellow for good)
        if valid(o) and not (path == cached and CHAPTER <= 2 and not find_param(o)) then Tint.base = o; break end
        if CHAPTER == 1 then load_async(path) end   -- loads in the background; found on a later try (Ch2 has other paths)
    end
    -- last resort, at most once per session: a loaded material named "...yellow..." (names only, cheap)
    -- (Chapter 2 has "PlayerMat_.." materials made for player figures: best match there)
    if not valid(Tint.base) and not EXPERIMENTAL and Tint.tries >= (CHAPTER == 2 and 2 or 4) and not Tint.scanned then
        Tint.scanned = true
        local best, rank = nil, 99
        pcall(function()
            for _, mic in ipairs(FindAllOf("MaterialInstanceConstant") or {}) do
                local fn = valid(mic) and try(function() return mic:GetFullName() end) or ""
                local path = fn:match("^%S+%s+(%S+)$")
                local l = path and path:lower() or ""
                if path and path:find("^/Game/") and not bad_name(path) then
                    local r = l:find("playermat", 1, true) and 0 or l:find("mi_yellow", 1, true) and 1 or l:find("yellow", 1, true) and 2 or 99
                    if r < 50 and not find_param(mic) then r = r + 50 end      -- (only if there is nothing better)
                    if r < rank then best, rank = mic, r; if r == 0 then break end end
                end
            end
        end)
        if best then Tint.base = best end
    end
    -- Chapters 3+ have none of the toy paints: the engine's own shape material (every game has it) with its
    -- "Color" parameter gives every player colour exactly
    if not valid(Tint.base) and CHAPTER >= 3 then
        Tint.base = try(StaticFindObject, "/Engine/BasicShapes/BasicShapeMaterial.BasicShapeMaterial")
    end
    if valid(Tint.base) then
        Tint.param = find_param(Tint.base)
        if not Tint.param and CHAPTER >= 3 then Tint.param = "Color" end   -- a Material (not an instance): no list to read
        local fn = try(function() return Tint.base:GetFullName() end)
        local path = fn and fn:match("^%S+%s+(%S+)$")
        Tint.base_path = path
        if path and Tint.param then color_cache_write(path) end
        log("player paint: %s (colour parameter: %s)", tostring(path), tostring(Tint.param))
        return Tint.base
    end
    if Tint.tries == 1 then log("player paint not loaded yet - figures get painted when it is") end
    return nil
end

-- returns true when the actor got its final paint
local function paint(actor, key)
    local base = tint_base()
    if not base then return false end
    local comp = try(function() return actor.StaticMeshComponent end)
    if not comp then return false end
    local rgb = TARGET_RGB[key] or TARGET_RGB.yellow
    -- (no shared cache of tinted materials: one belonged to a figure part that can be gone - each part gets its own)
    local mid
    if Tint.param and Tint.mid_ok and FName then
        mid = try(function() return comp:CreateDynamicMaterialInstance(0, base, FName("None")) end)
        if valid(mid) then
            local ok = pcall(function() mid:SetVectorParameterValue(FName(Tint.param), { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 }) end)
            -- Chapter 1's MI_Yellow also glows yellow ("Emissive Color"), which drowns the colour in the dark
            if ok then pcall(function() mid:SetVectorParameterValue(FName("Emissive Color"), { R = rgb[1] * 0.5, G = rgb[2] * 0.5, B = rgb[3] * 0.5, A = 1.0 }) end) end
            if ok then return true end
        end
        Tint.mid_ok = false                          -- don't try again this session: plain paint instead
        log("player paint: tinting not available - using the plain toy paint")
    end
    pcall(function() comp:SetMaterial(0, base) end)
    return true
end

-- UE4SS sometimes invalidates a Lua wrapper ("lua state has no instance") while the actor is fine.
-- Detect that once per part and re-acquire the actor by its path instead of erroring every frame.
local function part(p, i)
    local a = p.parts[i]
    if a == nil then return nil end
    local ok, v = pcall(function() return a:IsValid() end)
    if ok then return v and a or nil end
    local path = p.paths and p.paths[i]
    local o = path and try(StaticFindObject, path)
    if valid(o) then p.parts[i] = o; return o end
    p.parts[i] = nil
    return nil
end

-------------------------------------------------------------- Chapter 2 figure
-- The game ships an unused multiplayer prototype with a full player figure ("TrainingDummy": a
-- toy-plastic mannequin with idle/walk/run/crouch/jump/down animations). We dress it with the real
-- GrabPack parts (backpack, both launchers, the player's own hand mesh) and tint it with the player's
-- colour. Falls back to the block figure if any of it can't be loaded (e.g. Chapter 1).
local F2 = {
    mesh = "/Game/Assets/Characters/TrainingDummy/SK_TrainingDummy.SK_TrainingDummy",
    paint = "/Game/Assets/Materials/Environment_MATS/Instanced_Materials/yellowplastic_MATInst.yellowplastic_MATInst",
    backpack = "/Game/Assets/Meshes/hand_launcher/hand_launcher_backpack.hand_launcher_backpack",
    bpmat = "/Game/Assets/Materials/Environment_MATS/Main_Materials/hand_launcher_backpack_MAT.hand_launcher_backpack_MAT",
    gun = "/Game/Assets/Meshes/hand_launcher/hand_launcher_zero_origin.hand_launcher_zero_origin",
    gunmat = "/Game/Assets/Materials/Environment_MATS/Main_Materials/hand_launcher_MAT.hand_launcher_MAT",
    hand = "/Game/Player/Hands/handL_rig.handL_rig",
    cable = "/Engine/BasicShapes/Cylinder.Cylinder",
}
local F2_ANIM_DIR = "/Game/Assets/Characters/TrainingDummy/Animations/"
local F2_CROUCH_DROP = 56          -- see f2_update: crouch animations lift the dummy's feet
local F2_ANIMS = { idle = "A_DummyIdle", walk = "A_Dummy_Walk_rig_rigAction", run = "A_Dummy_Run_rig_rigAction",
    cidle = "A_Dummy_CrouchIdle", cwalk = "A_Dummy_CrouchForward_rig_rigAction", air = "A_Dummy_InAir", down = "A_Down_rig_DownIdle" }
-- attachments relative to the rig's bones (the rig's bones carry a x14.7 scale). The rig's mesh faces
-- +Y, so the figure's yaw is the player's yaw - 90; "wrist_R" is the figure's LEFT wrist.
local F2_PARTS = {      -- measured with the rig in its idle pose (relative to the bone: valid in every pose)
    -- (first 12-23, bug 19: was turned by 180 degrees (R 0 -180 90) - the shoulder straps stuck out behind like cable loops)
    { key = "backpack", sock = "neck",        L = { 0, 1.8319, -1.376 },         R = { 0, 0, -90 },               S = { 0.02725, 0.02725, 0.02725 } },
    { key = "gunL",     sock = "wrist_R",     L = { -0.0045, 0.5449, -0.0119 },  R = { -19.661, 0.022, 1.331 },   S = { 0.02044, 0.02044, 0.02044 } },
    { key = "gunR",     sock = "wrist_R_001", L = { 0.0041, -0.5450, 0.0015 },   R = { -17.576, 0.386, -179.831 }, S = { 0.02044, 0.02044, 0.02044 } },
}
-- hands sit on the launcher fronts, palms forward like the player's own first-person hands (checked
-- against the first-person hand bones); 80 % of the first-person size
local F2_HAND = { L = { 0, 50.0, -12 }, RL = { 0, 0, 0 }, RR = { 0, 180, 0 }, S = 1.0667 }
local F2_COL = { L = { 0.12, 0.25, 0.95 }, R = { 0.85, 0.06, 0.06 }, G = { 0.15, 0.75, 0.2 } }
local F2A = {}           -- resolved assets
local F2_failed = false

local function f2_ready()
    -- Chapter 1 (UE5) doesn't ship the mannequin or this hand rig: it uses its own GrabPack figure
    if F2_failed or CHAPTER ~= 2 then return false end
    if F2A.ok then return true end
    -- looking assets up is not free: at most twice a second while they load
    if F2A.next_try and game_time < F2A.next_try then return false end
    F2A.next_try = game_time + 0.5
    if F2A.ok then return true end
    local all = true
    for k, path in pairs(F2) do
        if not valid(F2A[k]) then F2A[k] = find_asset(path) end
        if not valid(F2A[k]) then all = false end
    end
    for k, name in pairs(F2_ANIMS) do
        local key = "anim_" .. k
        if not valid(F2A[key]) then F2A[key] = find_asset(F2_ANIM_DIR .. name .. "." .. name) end
        if not valid(F2A[key]) then all = false end
    end
    F2A.ska = F2A.ska or find_asset("/Script/Engine.SkeletalMeshActor")
    F2A.sma = F2A.sma or find_asset("/Script/Engine.StaticMeshActor")
    F2A.kml = F2A.kml or find_asset("/Script/Engine.Default__KismetMaterialLibrary")
    all = all and valid(F2A.ska) and valid(F2A.sma) and valid(F2A.kml)
    F2A.first = F2A.first or game_time
    if all then F2A.ok = true; log("figure: game's player model ready")
    elseif game_time - F2A.first > 45 then
        F2_failed = true
        local miss = {}
        for k in pairs(F2) do if not valid(F2A[k]) then miss[#miss + 1] = k end end
        for k in pairs(F2_ANIMS) do if not valid(F2A["anim_" .. k]) then miss[#miss + 1] = k end end
        log("figure: player model not available (%s) - using the block figure", table.concat(miss, ","))
    end
    return all
end

local function f2_tint(rgb)
    local world = UEHelpers.GetWorld()
    -- 1.7.7: parent and library looked up by path - a cached material can be freed by the engine's GC, and
    -- handing a freed material to SetMaterial crashed the game (crash reports 1.6.5-1.7.6, EXE+0x2d25177)
    local parent = try(StaticFindObject, F2.paint)
    local kml = try(StaticFindObject, "/Script/Engine.Default__KismetMaterialLibrary")
    if not (valid(parent) and valid(kml)) then return nil end
    local m = try(function() return kml:CreateDynamicMaterialInstance(world, parent, FName("None"), 0) end)
    if not valid(m) then return parent end
    pcall(function() m:SetVectorParameterValue(FName("Tint"), { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 }) end)
    return m
end

local function f2_spawn(cls, x, y, z)
    -- (the cached classes / meshes are dropped when areas change - Game.assets_changed: look them up again)
    if not cls then pcall(f2_ready); return nil end
    local world = UEHelpers.GetWorld()
    if not valid(world) then return nil end
    local a = try(function() return world:SpawnActor(cls, { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    if not valid(a) then return nil end
    pcall(function() a:SetActorEnableCollision(false) end)
    -- (first 12-23, bug 21, LIVE: the red door's flower decal was painted on a friend standing in the doorway - no decals on figure parts)
    for _, k in ipairs({ "SkeletalMeshComponent", "StaticMeshComponent" }) do
        pcall(function() local c = a[k]; if valid(c) then c:SetReceivesDecals(false) end end)
    end
    return a
end

local function f2_attach(a, comp, sock, L, R, S)
    pcall(function()
        a:K2_AttachToComponent(comp, FName(sock), 0, 0, 0, false)
        local root = a:K2_GetRootComponent()
        root:K2_SetRelativeLocationAndRotation({ X = L[1], Y = L[2], Z = L[3] }, ROT(R[1], R[2], R[3]), false, POUT(), true)
        root:SetRelativeScale3D({ X = S[1], Y = S[2], Z = S[3] })
    end)
end

local function f2_hand_attach(p, tag)
    local h, g = p.f2["hand" .. tag], p.f2["gun" .. tag]
    if not (valid(h) and valid(g)) then return end
    local s = F2_HAND.S
    f2_attach(h, g.StaticMeshComponent, "None", F2_HAND.L, tag == "R" and F2_HAND.RR or F2_HAND.RL, { s, tag == "R" and -s or s, s })
    p.f2["free" .. tag] = false
end

-- build the figure; returns the puppet table or nil
local function f2_build(st)
    local x, y, z = st.x, st.y, st.z - 88
    local body = f2_spawn(F2A.ska, x, y, z)
    if not body then return nil end
    local f = { body = body }
    local colour = TARGET_RGB[(st.color and BODY_COLOURS[st.color]) and st.color or "yellow"] or TARGET_RGB.yellow
    pcall(function()
        local c = body.SkeletalMeshComponent
        c:SetSkeletalMesh(F2A.mesh, true)
        c:SetMaterial(0, f2_tint(colour))
        c:SetCollisionEnabled(0)
        c:PlayAnimation(F2A.anim_idle, true)
    end)
    f.anim = "idle"
    local bc = body.SkeletalMeshComponent
    for _, d in ipairs(F2_PARTS) do
        local a = f2_spawn(F2A.sma, x, y, z)
        if a then
            pcall(function()
                local c = a.StaticMeshComponent
                c:SetMobility(2)
                c:SetStaticMesh(d.key == "backpack" and F2A.backpack or F2A.gun)
                local mat = try(StaticFindObject, d.key == "backpack" and F2.bpmat or F2.gunmat)   -- 1.7.7: by path
                if valid(mat) then for i = 0, c:GetNumMaterials() - 1 do c:SetMaterial(i, mat) end end
                c:SetCollisionEnabled(0)
            end)
            f2_attach(a, bc, d.sock, d.L, d.R, d.S)
        end
        f[d.key] = a
    end
    for _, tag in ipairs({ "L", "R" }) do
        local h = f2_spawn(F2A.ska, x, y, z)
        if h then
            pcall(function()
                local c = h.SkeletalMeshComponent
                c:SetSkeletalMesh(F2A.hand, true)
                c:SetCollisionEnabled(0)
            end)
            f["mat" .. tag] = f2_tint(F2_COL[tag])
            pcall(function() h.SkeletalMeshComponent:SetMaterial(0, f["mat" .. tag]) end)
        end
        f["hand" .. tag] = h
        local anchor = f2_spawn(F2A.sma, x, y, z)
        -- must be movable, or it can't follow the launcher (static components ignore the attachment)
        if anchor then pcall(function() anchor.StaticMeshComponent:SetMobility(2) end) end
        if anchor and valid(f["gun" .. tag]) then
            local s = F2_HAND.S
            f2_attach(anchor, f["gun" .. tag].StaticMeshComponent, "None", F2_HAND.L, tag == "R" and F2_HAND.RR or F2_HAND.RL, { s, tag == "R" and -s or s, s })
        end
        f["anchor" .. tag] = anchor
        local cab = f2_spawn(F2A.sma, x, y, z)
        if cab then
            pcall(function()
                local c = cab.StaticMeshComponent
                c:SetMobility(2)
                c:SetStaticMesh(F2A.cable)
                c:SetMaterial(0, f2_tint(TARGET_RGB.black))
                c:SetCollisionEnabled(0)
                c:SetCastShadow(false)
                cab:SetActorHiddenInGame(true)
            end)
        end
        f["cable" .. tag] = cab
    end
    local p = { f2 = f, parts = { body }, paths = { try(function() return body:GetFullName():match("^%S+ (.+)$") end) } }
    for k, a in pairs(f) do
        if type(a) == "userdata" and k ~= "matL" and k ~= "matR" and k ~= "body" then
            p.parts[#p.parts + 1] = a
            p.paths[#p.parts] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
        end
    end
    p.f2.green = false
    f2_hand_attach(p, "L")
    f2_hand_attach(p, "R")
    return p
end

local function f2_play(f, name, rate)
    if f.anim ~= name then
        f.anim = name
        -- looked up by path (the cached asset may have been dropped / freed with an area: Game.assets_changed)
        local an = F2_ANIMS[name]
        local anim = an and try(StaticFindObject, F2_ANIM_DIR .. an .. "." .. an)
        if anim then pcall(function() f.body.SkeletalMeshComponent:PlayAnimation(anim, true) end) else f.anim = nil end
    end
    if rate and math.abs((f.rate or 1) - rate) > 0.05 then
        f.rate = rate
        pcall(function() f.body.SkeletalMeshComponent:SetPlayRate(rate) end)
    end
end

-- rotator math (UE conventions) for turning a flying hand toward where it was shot
local function rot_axes(p, y, r)
    local SP, CP, SY, CY = math.sin(math.rad(p)), math.cos(math.rad(p)), math.sin(math.rad(y)), math.cos(math.rad(y))
    local SR, CR = math.sin(math.rad(r)), math.cos(math.rad(r))
    return { CP * CY, CP * SY, SP }, { SR * SP * CY - CR * SY, SR * SP * SY + CR * CY, -SR * CP },
           { -(CR * SP * CY + SR * SY), CY * SR - CR * SP * SY, CR * CP }
end
local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end
local function axes_rot(X, Y, Z)
    local pitch = math.deg(math.atan(X[3], math.sqrt(X[1] * X[1] + X[2] * X[2])))
    local yaw = math.deg(math.atan(X[2], X[1]))
    local _, SYA = rot_axes(pitch, yaw, 0)
    local roll = math.deg(math.atan(dot(Z, SYA), dot(Y, SYA)))
    return pitch, yaw, roll
end
-- the hand's rest rotation (palm forward on the launcher) turned from "where the figure faces" to "where
-- the hand flies": shot at the floor, the palm faces the floor - like the real hands
local function aim_rotation(rr, face_yaw, dpitch, dyaw)
    local RX, RY, RZ = rot_axes(rr.p, rr.y, rr.r)
    local FX, FY, FZ = rot_axes(0, face_yaw, 0)
    local DX, DY, DZ = rot_axes(dpitch, dyaw, 0)
    local function turn(w)
        local u = { dot(w, FX), dot(w, FY), dot(w, FZ) }
        return { u[1] * DX[1] + u[2] * DY[1] + u[3] * DZ[1], u[1] * DX[2] + u[2] * DY[2] + u[3] * DZ[2], u[1] * DX[3] + u[2] * DY[3] + u[3] * DZ[3] }
    end
    return axes_rot(turn(RX), turn(RY), turn(RZ))
end

-- per frame: place the figure, pick its animation, fly the hands, recolour the green hand
-- one cylinder per cable segment; the first is the figure's own "cable" actor, more are spawned when the real
-- cable wraps around corners (kept hidden for later)
local Cab = { MAX_SEGS = 9 }
function Cab.seg(a, A, B)
    local lx, ly, lz = B[1] - A[1], B[2] - A[2], B[3] - A[3]
    local len = math.sqrt(lx * lx + ly * ly + lz * lz)
    if len < 3 then a:SetActorHiddenInGame(true); return end
    a:SetActorHiddenInGame(false)
    a:K2_SetActorLocationAndRotation({ X = (A[1] + B[1]) / 2, Y = (A[2] + B[2]) / 2, Z = (A[3] + B[3]) / 2 },
        ROT(90 + math.deg(math.atan(lz, math.sqrt(lx * lx + ly * ly))), math.deg(math.atan(ly, lx)), 0), false, POUT(), true)
    a:SetActorScale3D({ X = 0.025, Y = 0.025, Z = len / 100 })
end
function Cab.cable(p, tag, path, elec)
    local f = p.f2
    local segs = f["segs" .. tag]
    if not segs then
        segs = { f["cable" .. tag] }
        f["segs" .. tag] = segs
    end
    local need = path and (#path - 1) or 0
    if need > Cab.MAX_SEGS then need = Cab.MAX_SEGS end
    for i = #segs + 1, need do                     -- more corners than cylinders: spawn one more
        local cab = f2_spawn(F2A.sma, path[1][1], path[1][2], path[1][3])
        if not cab then break end
        pcall(function()
            local c = cab.StaticMeshComponent
            c:SetMobility(2)
            c:SetStaticMesh(F2A.cable)
            local m0 = f2_tint(TARGET_RGB.black)          -- 1.7.7: every segment its own material
            if m0 then c:SetMaterial(0, m0) end
            c:SetCollisionEnabled(0)
            c:SetCastShadow(false)
        end)
        segs[i] = cab
        f["elec" .. tag] = nil              -- re-apply the cable colour below (also to the new segment)
        p.parts[#p.parts + 1] = cab
        p.paths[#p.parts] = try(function() return cab:GetFullName():match("^%S+ (.+)$") end)
    end
    -- powered cable glows green (the material is swapped only when the state changes)
    elec = elec and true or false
    if f["elec" .. tag] ~= elec then
        f["elec" .. tag] = elec
        -- 1.7.7: recolour each segment's OWN material (kept alive by its component). Swapping two cached
        -- materials let the unused one be freed by the GC, and the next swap passed a freed material to
        -- SetMaterial - the crash at EXE+0x2d25177 / +0x2a281ab (1.6.5-1.7.6, often when power toggled)
        local rgb = elec and { 0.6, 4.0, 0.5 } or TARGET_RGB.black
        local col = { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 }
        for _, a in ipairs(segs) do
            if valid(a) then pcall(function()
                local c = a.StaticMeshComponent
                local m = c:GetMaterial(0)
                if valid(m) and m:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then
                    m:SetVectorParameterValue(FName("Tint"), col)
                else
                    local nm = f2_tint(rgb)
                    if nm then c:SetMaterial(0, nm) end
                end
            end) end
        end
    end
    for i, a in ipairs(segs) do
        if valid(a) then
            pcall(function()
                if i <= need then
                    local B = (i == need) and path[#path] or path[i + 1]
                    Cab.seg(a, path[i], B)
                else a:SetActorHiddenInGame(true) end
            end)
        end
    end
end

function Cab.flashlight(p, st, c, crouch)
    local f = p.f2
    local on = (st.flags & 4) ~= 0 and (st.flags & 16) == 0
    if on and not valid(f.light) and not f.light_failed then
        F2A.spot = F2A.spot or find_asset("/Script/Engine.SpotLight")
        local a = valid(F2A.spot) and f2_spawn(F2A.spot, c.x, c.y, c.z + 60)
        if a then
            local ok = pcall(function()
                local l = a.SpotLightComponent
                l:SetMobility(2)
                l:SetIntensity(4500)
                l:SetAttenuationRadius(2200)
                l:SetInnerConeAngle(12)
                l:SetOuterConeAngle(28)
                l:SetCastShadows(false)
                l:SetLightColor({ R = 1.0, G = 0.95, B = 0.85, A = 1.0 }, true)
            end)
            if ok then
                f.light = a
                p.parts[#p.parts + 1] = a           -- destroyed with the figure
                p.paths[#p.parts] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
            else f.light_failed = true; pcall(function() a:K2_DestroyActor() end) end
        elseif F2A.spot then f.light_failed = true end
    end
    if not valid(f.light) then return end
    pcall(function()
        f.light:SetActorHiddenInGame(not on)
        if on then
            f.light:K2_SetActorLocationAndRotation({ X = c.x, Y = c.y, Z = c.z + (crouch and 25 or 60) },
                ROT(st.pitch or 0, st.yaw or c.yaw, 0), false, POUT(), true)
        end
    end)
end
-- footsteps of a walking/running figure: the player's own footstep sounds (Chapter 2), played at the figure
Cab.STEP_CUES = { walk = "/Game/Assets/SFX/Characters/Player/PlayerWalk/footsteps/concreteWalk_Cue.concreteWalk_Cue",
                    run = "/Game/Assets/SFX/Characters/Player/PlayerWalk/footsteps/concreteRun_Cue.concreteRun_Cue" }
function Cab.footsteps(p, c, spd, quiet, dt)
    if CHAPTER ~= 2 or Config.footsteps == false or Config.footsteps == "false" then return end
    if quiet or spd < 60 then p.step_t = 0; return end
    local run = spd > 330
    local every = run and 0.32 or 0.5
    p.step_t = (p.step_t or 0) + dt
    if p.step_t < every then return end
    p.step_t = 0
    local key = run and "step_run" or "step_walk"
    if not valid(F2A[key]) then F2A[key] = find_asset(Cab.STEP_CUES[run and "run" or "walk"]) end
    local cue = F2A[key]
    local gs = SafeUE.gameplay_statics()
    if not (valid(cue) and gs) then return end
    -- (1.9.11, user: "the sound of the others could be heard by everyone, however far away") these are the player's OWN step cues:
    -- made for the listener himself, no distance falloff - a friend 100 m away sounded as if next to you. Now the volume falls off
    -- here: full up to 2 m, nothing from 20 m.
    local me = valid(Game.pawn) and try(function() return Game.pawn:K2_GetActorLocation() end)
    if not me then return end
    local d = math.sqrt((me.X - c.x) ^ 2 + (me.Y - c.y) ^ 2 + (me.Z - c.z) ^ 2)
    if d >= 2000 then return end
    local vol = 0.7 * (1 - math.max(0, d - 200) / 1800) ^ 2
    pcall(function()
        gs:PlaySoundAtLocation(Game.pawn, cue, { X = c.x, Y = c.y, Z = c.z - 85 }, ROT(0, 0, 0), vol, 1.0, 0.0, nil, nil, nil)
    end)
end
-- boost: an invisible block on the figure's head you can stand on (reach higher places together).
-- Off while the friend is dead/airborne; config boost=false turns it off.
-- (12-30: no block, no body, no line in the log, never tried again. The actor class is dropped at
-- every area change (Game.assets_changed), f2_spawn then looks it up and returns nil for this once - that counted as "failed" for good)
function Cab.again(f, k, why)                    -- a block that could not be made: again after 5 s, three times at most
    f[k .. "_n"], f[k .. "_at"] = (f[k .. "_n"] or 0) + 1, game_time + 5
    f[k .. "_failed"] = f[k .. "_n"] >= 3 or nil
    log("figure: %s block not made (%s), try %d of 3", k, why, f[k .. "_n"])
end
function Cab.boost(p, st, c, crouch, dead)
    if Config.boost == false or Config.boost == "false" then
        -- switched off during the session (/solid off): park the blocks far below
        for _, k in ipairs({ "boost", "solid" }) do
            local a = p.f2[k]
            if valid(a) and not p.f2[k .. "_parked"] then
                p.f2[k .. "_parked"] = true
                pcall(function() a:SetActorEnableCollision(false) end)   -- 1.7.7: no invisible floor 50 m down
                pcall(function() a:K2_SetActorLocation({ X = c.x, Y = c.y, Z = c.z - 5000 }, false, POUT(), true) end)
            end
        end
        return
    end
    p.f2.boost_parked, p.f2.solid_parked = nil, nil
    if not F2A.sma then pcall(f2_ready) end
    local ok, err = pcall(Cab.step, p, c, crouch, dead)
    if not ok and not p.f2.step_told then p.f2.step_told = true; log("figure: step block: %s", tostring(err)) end
    Cab.solid(p, c, crouch, dead)
end
function Cab.step(p, c, crouch, dead)            -- the block above the friend's head: a step to climb on
    local f = p.f2
    if not valid(f.boost) and not f.boost_failed and game_time >= (f.boost_at or 0) then
        F2A.cube = F2A.cube or find_asset("/Engine/BasicShapes/Cube.Cube")
        if not valid(F2A.cube) then return end
        local a = f2_spawn(F2A.sma, c.x, c.y, c.z + 200)
        if not a then return Cab.again(f, "boost", "no actor") end
        local ok = pcall(function()
            local m = a.StaticMeshComponent
            m:SetMobility(2)
            m:SetStaticMesh(F2A.cube)
            a:SetActorScale3D({ X = 0.45, Y = 0.45, Z = 0.08 })
            a:SetActorEnableCollision(true)
            m:SetCollisionProfileName(FName("BlockAllDynamic"), true)
            m:SetCollisionEnabled(3)
            a:SetActorHiddenInGame(true)
        end)
        if not ok then pcall(function() a:K2_DestroyActor() end); return Cab.again(f, "boost", "not set up") end
        f.boost = a
        p.parts[#p.parts + 1] = a
        p.paths[#p.parts] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
    end
    if not valid(f.boost) then return end
    local off = dead or (p.air or 0) > 0.5
    -- 1.7.7: parked blocks lose their collision (CH2 is stacked: slide, train, chase - a parked block 50 m below
    -- the friend was an invisible floor/wall for a player down there)
    if f.boost_coll ~= (not off) then
        f.boost_coll = not off
        pcall(function() f.boost:SetActorEnableCollision(not off) end)
    end
    pcall(function()
        f.boost:K2_SetActorLocation({ X = c.x, Y = c.y, Z = off and (c.z - 5000) or (c.z + (crouch and -4 or 92)) }, false, POUT(), true)
    end)
end
-- solid body: an invisible upright cylinder the size of the player's capsule (radius 35, 170 tall; crouched 110),
-- so you can't walk through a friend from any side. Off while they are dead.
function Cab.solid(p, c, crouch, dead)
    local f = p.f2
    if not valid(f.solid) and not f.solid_failed and game_time >= (f.solid_at or 0) then
        F2A.cyl = F2A.cyl or find_asset("/Engine/BasicShapes/Cylinder.Cylinder")
        if not valid(F2A.cyl) then return Cab.again(f, "solid", "no cylinder") end
        local a = f2_spawn(F2A.sma, c.x, c.y, c.z - 5000)
        if not a then return Cab.again(f, "solid", "no actor") end
        local ok = pcall(function()
            local m = a.StaticMeshComponent
            m:SetMobility(2)
            m:SetStaticMesh(F2A.cyl)
            a:SetActorEnableCollision(true)
            m:SetCollisionProfileName(FName("BlockAllDynamic"), true)
            m:SetCollisionEnabled(3)
            a:SetActorHiddenInGame(true)
        end)
        if not ok then pcall(function() a:K2_DestroyActor() end); return Cab.again(f, "solid", "not set up") end
        f.solid = a
        p.parts[#p.parts + 1] = a
        p.paths[#p.parts] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
    end
    if not valid(f.solid) then return end
    if f.tp_in or game_time - (Game.tpx and Game.tpx.own_at or -10) < 1 then      -- (place 12-22) F6 put us on his spot: off until we stepped out
        f.tp_in = Game.myx and (c.x - Game.myx) ^ 2 + (c.y - Game.myy) ^ 2 < 78 * 78 or nil
        dead = dead or f.tp_in
    end
    local h = crouch and 0.8 or 1.7          -- (Chapter 2: the crouched capsule is 80 high)
    if f.solid_h ~= h then
        f.solid_h = h
        pcall(function() f.solid:SetActorScale3D({ X = 0.7, Y = 0.7, Z = h }) end)
    end
    -- bottom 2 cm above the feet (c is the capsule centre, 88 above the feet standing, ~55 crouched)
    local feet = c.z - 88
    if f.solid_coll ~= (not dead) then
        f.solid_coll = not dead
        pcall(function() f.solid:SetActorEnableCollision(not dead) end)
    end
    pcall(function()
        f.solid:K2_SetActorLocation({ X = c.x, Y = c.y, Z = dead and (c.z - 5000) or (feet + 2 + h * 50) }, false, POUT(), true)
    end)
end
_G.PoppyCoop_cab = Cab      -- dev tests
local function f2_update(p, st, c, dt, crouch, dead)
    local f = p.f2
    if not valid(f.body) then return end
    local air = (p.air or 0) > 0.5
    local spd = p.spd or 0
    local emote = p.emote_until and game_time < p.emote_until and not dead and not air and spd < 30 and p.emote
    if emote == "nod" then f2_play(f, math.floor(game_time * 4) % 2 == 0 and "cidle" or "idle", 1)   -- bob = nod / bow
    elseif emote == "cheer" then f2_play(f, "air", 1)                                               -- arms up
    elseif dead then f2_play(f, "down", 1)
    elseif air then f2_play(f, "air", 1)
    elseif crouch then
        if spd > 30 then f2_play(f, "cwalk", math.max(0.6, math.min(1.6, spd / 120))) else f2_play(f, "cidle", 1) end
    elseif spd > 330 then f2_play(f, "run", math.max(0.7, math.min(1.5, spd / 420)))
    elseif spd > 30 then f2_play(f, "walk", math.max(0.5, math.min(1.6, spd / 160)))
    else f2_play(f, "idle", 1) end
    Cab.footsteps(p, c, spd, air or dead or crouch, dt)
    pcall(function()
        -- the dummy's crouch animations lift the feet ~56 cm off the root (measured: ankles at 63-65 instead of
        -- 8) - lower the figure while they play, or a crouching player floats
        local lower = (f.anim == "cidle" or f.anim == "cwalk") and F2_CROUCH_DROP or 0
        -- 1.8.5: only when it moved (a player log had "Ref was not table" here - fewer engine calls per frame)
        local z = c.z - 88 - lower
        local lp = f.last_put
        if lp and math.abs(lp[1] - c.x) < 0.5 and math.abs(lp[2] - c.y) < 0.5 and math.abs(lp[3] - z) < 0.5 and math.abs(lp[4] - c.yaw) < 0.2 then return end
        f.last_put = { c.x, c.y, z, c.yaw }
        f.body:K2_SetActorLocationAndRotation({ X = c.x, Y = c.y, Z = z }, ROT(0, c.yaw - 90, 0), false, POUT(), true)
    end)
    -- 1.9.6: no right hand (Mommy took the red one): the figure's right hand is hidden until a hand is back
    local noR = (st.flags & 128) ~= 0
    if noR ~= (f.noR or false) and valid(f.handR) then
        f.noR = noR
        pcall(function() f.handR:SetActorHiddenInGame(noR) end)
    end
    -- hands: attached to the launchers until one flies; then it travels to the sent position
    for _, tag in ipairs({ "L", "R" }) do
        local h, cab, g = f["hand" .. tag], f["cable" .. tag], f["gun" .. tag]
        local e, tgt = p.ext[tag], p.hand[tag]
        if valid(h) and valid(g) then
            local flying = e > 0.03 and tgt ~= nil
            -- where the hand rests on its launcher (an invisible anchor follows the launcher)
            local anc = f["anchor" .. tag]
            local src = valid(anc) and anc or (not f["free" .. tag] and h or nil)
            if src then
                local ok, l, r = pcall(function() return src:K2_GetActorLocation(), ROTIN(src:K2_GetActorRotation()) end)
                if ok then f["rest" .. tag], f["rrot" .. tag] = { x = l.X, y = l.Y, z = l.Z }, { p = r.Pitch, y = r.Yaw, r = r.Roll } end
            end
            local rest = f["rest" .. tag]
            if flying and rest then
                if not f["free" .. tag] then
                    pcall(function() h:K2_DetachFromActor(1, 1, 1) end)
                    -- the game's flying right hand is the handL_rig mirrored on X (rig scale -0.3, 0.3, 0.3; measured).
                    -- We copy the real hand's rotation below, so our mirror has to be on the same axis.
                    pcall(function()
                        local sc = h:GetActorScale3D()
                        local a = math.abs(sc.Z)
                        h:SetActorScale3D({ X = tag == "R" and -a or a, Y = a, Z = a })
                    end)
                    f["free" .. tag] = true
                end
                local hx, hy, hz = rest.x + (tgt.x - rest.x) * e, rest.y + (tgt.y - rest.y) * e, rest.z + (tgt.z - rest.z) * e
                local vx, vy, vz = tgt.x - rest.x, tgt.y - rest.y, tgt.z - rest.z
                local rr = f["rrot" .. tag]
                local ap, ay, ar
                if tgt.rot then ap, ay, ar = tgt.rot[1], tgt.rot[2], tgt.rot[3]       -- the real hand rig's rotation
                else ap, ay, ar = aim_rotation(rr, c.yaw, math.deg(math.atan(vz, math.sqrt(vx * vx + vy * vy))), math.deg(math.atan(vy, vx))) end
                -- the real hand's animation (open / grab / hold): same asset and position on our hand rig
                if tgt.anim and tgt.anim ~= f["pose" .. tag] then
                    f["pose" .. tag] = tgt.anim
                    local path, pos = tgt.anim:match("^(.+),(%d+)$")
                    F2A.handanim = F2A.handanim or {}
                    local asset = path and F2A.handanim[path]
                    if path and not valid(asset) then asset = find_asset(path); F2A.handanim[path] = asset end
                    if valid(asset) then
                        pcall(function()
                            local sk = h.SkeletalMeshComponent
                            if f["panim" .. tag] ~= path then sk:PlayAnimation(asset, false); f["panim" .. tag] = path end
                            sk:SetPosition(tonumber(pos) / 1000, false)
                        end)
                    end
                end
                pcall(function()
                    h:K2_SetActorLocationAndRotation({ X = hx, Y = hy, Z = hz }, ROT(ap, ay, ar), false, POUT(), true)
                end)
                -- cable: thin black cylinders (100 tall along Z) from the launcher over the corners the real cable
                -- wraps around (sent as LP=...) to the hand
                local lift = 0
                pcall(function() lift = -F2_HAND.L[3] * g:GetActorScale3D().X end)   -- hand origin sits below the tube axis
                local path = { { rest.x, rest.y, rest.z + lift } }
                for _, cp in ipairs(e > 0.9 and tgt.corners or {}) do path[#path + 1] = cp end
                path[#path + 1] = { hx, hy, hz + lift }
                Cab.cable(p, tag, path, tgt.elec)
            elseif f["free" .. tag] then
                f2_hand_attach(p, tag)
                Cab.cable(p, tag, nil)
                if f["panim" .. tag] then       -- back on the launcher: open hand again (reference pose)
                    pcall(function() h.SkeletalMeshComponent:Stop() end)
                    pcall(function() h.SkeletalMeshComponent:SetPosition(0, false) end)
                    -- 1.9.7: Chapter 2's grab poses are still pictures: their first frame is the closed hand, so the figure
                    -- kept a fist "holding air" until the next shot. The game's own resting hand pose instead
                    local rp = CHAPTER == 2 and f["panim" .. tag]:find("/Game/Player/Hands/", 1, true) and "/Game/Player/Hands/Left_Poses/handL_pose_default_Anim.handL_pose_default_Anim"
                    local ra = rp and find_asset(rp)
                    if valid(ra) then pcall(function() h.SkeletalMeshComponent:PlayAnimation(ra, false) end) end
                    f["panim" .. tag], f["pose" .. tag] = nil, nil
                end
                if valid(cab) then pcall(function() cab:SetActorHiddenInGame(true) end) end
            end
        end
    end
    -- flashlight (state flag 4): a real spot light from the figure's head along the player's view (no shadows: cheap)
    Cab.flashlight(p, st, c, crouch)
    Cab.boost(p, st, c, crouch, dead)
    -- green hand: the right hand takes the green colour while the player has it
    -- 1.8.6: charged from a green power sender, it glows like the player's own (flag 256)
    local green = (st.flags & 32) ~= 0 and (((st.flags & 256) ~= 0) and 2 or 1) or false
    if green ~= f.green then
        f.green = green
        -- 1.7.7: the material the hand really holds (a kept reference could be freed)
        local m = valid(f.handR) and try(function() return f.handR.SkeletalMeshComponent:GetMaterial(0) end)
        if valid(m) then
            local rgb = green == 2 and { 0.8, 7.0, 0.6 } or green and F2_COL.G or F2_COL.R
            -- (first 12-23, bug 20: a hand that got the plain paint - its asset was not loaded yet - has no colour to set: a new one)
            if try(function() return m:GetClass():GetFName():ToString() end) ~= "MaterialInstanceDynamic" then
                local nm = f2_tint(rgb)
                if valid(nm) then pcall(function() f.handR.SkeletalMeshComponent:SetMaterial(0, nm) end); m = nm end
            end
            pcall(function() m:SetVectorParameterValue(FName("Tint"), { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 }) end)
        end
    end
end

local function destroy_puppet(id)
    local p = Puppets[id]
    if not p then return end
    -- (1.9.6: Chapter 1's root actor last - its parts are attached to it, H2.m1_root; never touched again after)
    local root = type(p.m1root) == "number" and p.m1root or nil
    p.m1root = false
    for i in pairs(p.parts or {}) do
        local a = i ~= root and part(p, i)
        if a then pcall(function() a:K2_DestroyActor() end) end
    end
    local r = root and part(p, root)
    if r then pcall(function() r:K2_DestroyActor() end) end
    if valid(p.tag) then pcall(function() p.tag:K2_DestroyActor() end) end
    Puppets[id] = nil
end

local function parse_state(s)
    local x, y, z, yaw, pitch, flags, map = s:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%d+) (%S+)")
    if not x then return nil end
    local colour = s:match("^%S+ %S+ %S+ %S+ %S+ %d+ %S+ (%a+)")
    local hands = nil
    for tag, body in s:gmatch(" ([LR])=([%-%d,]+)") do
        local n = {}
        for v in body:gmatch("%-?%d+") do n[#n + 1] = tonumber(v) end
        if #n >= 3 then
            hands = hands or {}
            local h = { x = n[1], y = n[2], z = n[3] }
            if #n >= 10 then                    -- Chapter 1: rotation, size and grab state of the real hand
                h.rot = { math.max(-360, math.min(360, n[4])), math.max(-360, math.min(360, n[5])), math.max(-360, math.min(360, n[6])) }
                h.sc = math.max(0.02, math.min(2, n[7] / 1000))
                h.dist, h.thick, h.bits = math.max(0, math.min(1000, n[8])), math.max(0, math.min(1000, n[9])), n[10] & 15
            end
            h.anim = s:match(" " .. tag .. "A=(%S+)")          -- Chapter 2: hand animation "path,pos*1000"
            h.elec = s:find(" " .. tag .. "E=1", 1, true) ~= nil  -- Chapter 2: power flows through the cable
            h.bat = s:find(" " .. tag .. "B=1", 1, true) ~= nil   -- Chapter 3 (1.8.7): this hand carries a battery
            local cs = s:match(" " .. tag .. "P=([%-%d,;]+)")   -- Chapter 2: corners the cable wraps around
            if cs then
                h.corners = {}
                for x, y, z in cs:gmatch("(%-?%d+),(%-?%d+),(%-?%d+)") do
                    if #h.corners < 8 then h.corners[#h.corners + 1] = { tonumber(x), tonumber(y), tonumber(z) } end
                end
            end
            hands[tag] = h
        end
    end
    return { x = tonumber(x), y = tonumber(y), z = tonumber(z), yaw = tonumber(yaw), pitch = tonumber(pitch),
             flags = tonumber(flags), map = map, color = colour, hands = hands, mask = s:find(" GM=1", 1, true) ~= nil,
             ts = tonumber(s:match(" T=(%d+)")),            -- Chapter 2: the sender's clock (ms)
             cp = tonumber(s:match(" C=(%-?%d+)")),         -- checkpoint the sender's world is at (coop_world)
             base = s:match(" B=([%w_:]+),%-?%d+"), bdz = tonumber(s:match(" B=[%w_:]+,(%-?%d+)")) }   -- (coop_ch3 platforms)
end

------------------------------------------------------------ Chapter 1 GrabPack figure
-- Chapter 1 has no mannequin, so its figure keeps the shape body - but carries the real GrabPack:
-- backpack, both launchers and the real hands. The launcher and hand meshes share the first-person
-- GrabPack frame (the hand sits exactly where it sits in your own view), so both are placed with one
-- common transform per side; the right side is the same set mirrored. Hands fly like in Chapter 2.
local G1_MESH = {
    gun = "/Game/Assets/Meshes/hand_launcher/hand_launcher_L_gun.hand_launcher_L_gun",
    hand = "/Game/Assets/Meshes/hand_launcher/hand_launcher_L_hand.hand_launcher_L_hand",
    bpk = "/Game/Assets/Meshes/hand_launcher/hand_launcher_backpack.hand_launcher_backpack",
}
local G1S, G1B = 0.33, 0.40                         -- scale of launcher/hand set and of the backpack
local G1_GUN = { 65.0, 123.6, -15.1 }               -- mesh-local centres in the first-person frame
local G1_TIP = { 65.0, 168.3, -4.0 }                -- front end of the launcher tube, on its axis (the grip pulls the bounds centre down)
local G1_HAND = { 55.6, 199.5, 39.3 }
local G1_BPK = { 0.0, 27.3, -6.9 }
-- in first person the hand floats ~10 cm ahead of the tube (perspective hides it); from outside it
-- belongs on the tube end: move it back, a little outward and down (mesh-local units)
local G1_SHIFT = { 1.4, -26.0, -3.0 }
local G1A = {}
local function g1_ready()
    if CHAPTER ~= 1 then return false end
    if G1A.ok then return true end
    if G1A.next_try and game_time < G1A.next_try then return false end
    G1A.next_try = game_time + 0.5
    local all = true
    for k, path in pairs(G1_MESH) do
        if not valid(G1A[k]) then G1A[k] = find_asset(path) end
        if not valid(G1A[k]) then all = false end
    end
    G1A.ok = all or nil
    return all
end
-- parts of the shape figure that the real GrabPack replaces in Chapter 1
local function g1_replaced(d)
    return d[2] == TEAL or (d[10] == "arm" and d[1] == "b") or d[2] == BROWN or d[10] == "cable"
        or (d[1] == "b" and d[2] == RED and d[10] == nil)                    -- backpack box
end
-- the game's own animated hand (SK_LeftHand + ABP_Hand, mirrored for the right): shown while a hand
-- flies, with the sender's exact transform and grab state. Optional - without it the static hand flies.
local G1_SK = { mesh = "/Game/Player/New_Hands/SK_LeftHand.SK_LeftHand", abp = "/Game/Player/New_Hands/ABP_Hand.ABP_Hand_C",
                ska = "/Script/Engine.SkeletalMeshActor" }
local G1K = {}
-- OFF: everything animation-related called from Lua (SetAnimationMode, GetSocketLocation on an animated
-- hand, PlayAnimation...) waits for the engine's parallel animation tasks while UE4SS holds its lock -
-- and those tasks call ProcessEvent, which needs the same lock: deadlock, the game freezes (proven with
-- a debugger, 2026-11-17). Comes back only from a hook that runs after animation has finished.
local G1_SK_ON = true          -- back on: everything animation-related runs from the late queue
local function g1_sk_ready()
    if not G1_SK_ON then return false end
    if G1K.ok then return true end
    if G1K.next_try and game_time < G1K.next_try then return false end
    G1K.next_try = game_time + 1.0
    local all = true
    for k, path in pairs(G1_SK) do
        if not valid(G1K[k]) then G1K[k] = find_asset(path) end
        if not valid(G1K[k]) then all = false end
    end
    G1K.ok = all or nil
    return all
end
local function g1_sk_spawn(p)
    local g = p.g1
    local world = UEHelpers.GetWorld()
    if not valid(world) then return end
    local n = 0
    for k in pairs(p.parts) do n = math.max(n, k) end
    for _, side in ipairs({ "L", "R" }) do
        local c0 = p.cur or { x = 0, y = 0, z = 0 }
        local a = try(function() return world:SpawnActor(G1K.ska, { X = c0.x, Y = c0.y, Z = c0.z }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
        if valid(a) then
            pcall(function() a:SetActorEnableCollision(false) end)
            pcall(function()
                local c = a.SkeletalMeshComponent
                c:SetSkeletalMeshAsset(G1K.mesh)
                c:SetCollisionEnabled(0)
                -- SetAnimInstanceClass fails here (engine error): set the property; the anim instance is
                -- created when the hand is first shown (g1_anim_safe)
                c.AnimClass = G1K.abp
            end)
            -- same colour as the static hand
            pcall(function() a.SkeletalMeshComponent:SetMaterial(0, g["hand" .. side].StaticMeshComponent:GetMaterial(0)) end)
            pcall(function() a:SetActorHiddenInGame(true) end)
            g["skh" .. side] = a
            n = n + 1
            p.parts[n] = a
            p.paths[n] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
        end
    end
    g.sk = true
end
-- place the animated hand so that its hand bone has the sent world transform: read where the bone sits
-- relative to the component in the current pose, then put the component there
local G1_BONE = nil
local function g1_sk_place(g, side, a, bx, by, bz, rot)
    G1_BONE = G1_BONE or FName("Hand_L")
    local c = a.SkeletalMeshComponent
    local cl, cr = c:K2_GetComponentLocation(), ROTIN(c:K2_GetComponentRotation())
    local bl, br = c:GetSocketLocation(G1_BONE), ROTIN(c:GetSocketRotation(G1_BONE))
    local CX, CY, CZ = rot_axes(cr.Pitch, cr.Yaw, cr.Roll)
    local BX, BY, BZ = rot_axes(br.Pitch, br.Yaw, br.Roll)
    local C, B = { CX, CY, CZ }, { BX, BY, BZ }
    -- bone relative to the component (rotation and offset, component axes)
    local rel = {}
    for j = 1, 3 do rel[j] = {} for k = 1, 3 do rel[j][k] = dot(C[j], B[k]) end end
    local d = { bl.X - cl.X, bl.Y - cl.Y, bl.Z - cl.Z }
    local v = { dot(C[1], d), dot(C[2], d), dot(C[3], d) }
    -- wanted component axes: sent bone axes combined with the inverse relative rotation
    local SX, SY, SZ = rot_axes(rot[1], rot[2], rot[3])
    local S = { SX, SY, SZ }
    local N = {}
    for j = 1, 3 do
        N[j] = { 0, 0, 0 }
        for k = 1, 3 do for i = 1, 3 do N[j][i] = N[j][i] + S[k][i] * rel[j][k] end end
    end
    local np, ny, nr = axes_rot(N[1], N[2], N[3])
    local ox = bx - (N[1][1] * v[1] + N[2][1] * v[2] + N[3][1] * v[3])
    local oy = by - (N[1][2] * v[1] + N[2][2] * v[2] + N[3][2] * v[3])
    local oz = bz - (N[1][3] * v[1] + N[2][3] * v[2] + N[3][3] * v[3])
    a:K2_SetActorLocationAndRotation({ X = ox, Y = oy, Z = oz }, ROT(np, ny, nr), false, POUT(), true)
end
-- Animation calls (SetAnimationMode, PlayAnimation...) made inside the player's tick, while the engine
-- evaluates animations in parallel, are the prime suspect for two full game freezes (all threads
-- waiting on each other). Run them at UE4SS's game-thread point instead, outside any actor tick.
-- animation work goes to the late queue (see Late)
local function g1_anim_safe(fn, label)
    late(fn, label)
end
-- grab state of the animated hand: only written when it changes
local function g1_sk_anim(g, side, h)
    local key = string.format("%d %d %d", h.dist or 100, h.thick or 0, h.bits or 0)
    if g["skk" .. side] == key then return end
    g["skk" .. side] = key
    local a = g["skh" .. side]
    local hold = ((h.bits or 0) & 8) ~= 0                 -- holding on: closed hand
    pcall(function()
        local ai = a.SkeletalMeshComponent.AnimScriptInstance
        if not ai or ai:GetAddress() == 0 then return end
        ai["Distance From Palm"] = hold and 0 or (h.dist or 100)
        ai["Thickness"] = (h.thick or 0) / 10
        ai["IsActive"] = hold or ((h.bits or 0) & 1) ~= 0
        ai["IsTouched"] = hold or ((h.bits or 0) & 2) ~= 0
        ai["IsSmacked"] = ((h.bits or 0) & 4) ~= 0
    end)
end

local function g1_spawn(p, st)
    local g = {}
    for _, side in ipairs({ "L", "R" }) do
        local m = side == "L" and 1 or -1
        g["gun" .. side] = spawn_mesh(G1A.gun, st.x, st.y, st.z, G1S * m, G1S, G1S)
        local h = spawn_mesh(G1A.hand, st.x, st.y, st.z, G1S * m, G1S, G1S)
        if h then paint(h, side == "L" and BLUE or RED) end
        -- 1.7.8: always the full-detail model - the hand's far LODs were made for first person only (never
        -- seen from afar) and turned into spikes a few metres away (1 = LOD 0)
        for _, a in ipairs({ h, g["gun" .. side] }) do
            if a then pcall(function() a.StaticMeshComponent:SetForcedLodModel(1) end) end
        end
        g["hand" .. side] = h
        local cab = spawn_mesh(Assets.body, st.x, st.y, st.z, 0.025, 0.025, 0.001)
        if cab then paint(cab, "black") end
        g["cable" .. side] = cab
    end
    g.bpk = spawn_mesh(G1A.bpk, st.x, st.y, st.z, G1B, G1B, G1B)
    local n = #FIGURE                       -- after the figure's own slots (some of them stay empty)
    for k in pairs(p.parts) do n = math.max(n, k) end
    for _, a in pairs(g) do
        n = n + 1
        p.parts[n] = a
        p.paths[n] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
    end
    p.g1 = g
end
-- 1.8.6: the Chapter 1 cable over the poles it wraps around (" LP=" corners, from H2.ch1_power) and green while
-- it carries power (" LE=1"). Segment 1 is the figure's own cable actor; more are spawned once and kept.
function H2.g1_cable(p, g, side, tip, hand, e, tgt)
    local segs = g["segs" .. side]
    if not segs then segs = { g["cable" .. side] }; g["segs" .. side] = segs end
    local path = nil
    if tip then
        path = { tip }
        for _, cp in ipairs((e or 0) > 0.9 and tgt and tgt.corners or {}) do path[#path + 1] = cp end
        path[#path + 1] = hand
    end
    local need = path and math.min(#path - 1, 9) or 0
    for i = #segs + 1, need do
        local a = spawn_mesh(Assets.body, tip[1], tip[2], tip[3], 0.025, 0.025, 0.001)
        if not a then break end
        paint(a, "black")                                        -- (its own material; recoloured below)
        segs[i] = a
        local n = #FIGURE
        for k in pairs(p.parts) do n = math.max(n, k) end
        p.parts[n + 1] = a                                       -- (destroyed with the figure)
        p.paths[n + 1] = try(function() return a:GetFullName():match("^%S+ (.+)$") end)
        g["elec" .. side] = nil
    end
    local elec = (path and tgt and tgt.elec) and true or false
    if g["elec" .. side] ~= elec then                            -- recolour only on change
        g["elec" .. side] = elec
        -- each segment's OWN dynamic material gets the new colour (no new material per change, see Cab.cable)
        local rgb = elec and { 0.6, 4.0, 0.5 } or TARGET_RGB.black
        local col = { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 }
        for _, a in ipairs(segs) do
            if valid(a) then pcall(function()
                local m = a.StaticMeshComponent:GetMaterial(0)
                if valid(m) and Tint.param and m:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then
                    m:SetVectorParameterValue(FName(Tint.param), col)
                    m:SetVectorParameterValue(FName("Emissive Color"), { R = rgb[1] * 0.5, G = rgb[2] * 0.5, B = rgb[3] * 0.5, A = 1.0 })
                end
            end) end
        end
    end
    for i, a in ipairs(segs) do
        if valid(a) and (i <= need or g["shown" .. side .. i] ~= false) then pcall(function()
            g["shown" .. side .. i] = i <= need or i == 1
            if i <= need then
                local A, B = path[i], path[i + 1]
                if i == need then B = path[#path] end
                local lx, ly, lz = B[1] - A[1], B[2] - A[2], B[3] - A[3]
                local len = math.sqrt(lx * lx + ly * ly + lz * lz)
                a:SetActorHiddenInGame(false)
                a:K2_SetActorLocationAndRotation({ X = (A[1] + B[1]) / 2, Y = (A[2] + B[2]) / 2, Z = (A[3] + B[3]) / 2 },
                    ROT(90 + math.deg(math.atan(lz, math.sqrt(lx * lx + ly * ly))), math.deg(math.atan(ly, lx)), 0), false, POUT(), true)
                a:SetActorScale3D({ X = 0.025, Y = 0.025, Z = math.max(0.001, len / 100) })
            elseif i > 1 then a:SetActorHiddenInGame(true) end
        end) end
    end
end
-- figure-local point (x forward, y right, z up from the capsule centre) -> world
local function g1_world(c, x, y, z)
    local cy, sy = math.cos(math.rad(c.yaw)), math.sin(math.rad(c.yaw))
    return c.x + x * cy - y * sy, c.y + x * sy + y * cy, c.z + z
end
local function g1_show(a, show)
    if valid(a) then pcall(function() a:SetActorHiddenInGame(not show) end) end
end
local function g1_update(p, st, c, crouch)
    local g = p.g1
    -- only what the player really has: no GrabPack yet / no red hand yet
    local dead = (st.flags & 16) ~= 0                             -- lying figure: the pack would float
    local has = { L = not dead and (st.flags & 64) == 0, R = not dead and (st.flags & 128) == 0 }
    local vis = (has.L and 1 or 0) + (has.R and 2 or 0)
    if vis ~= g.vis then
        g.vis = vis
        for _, side in ipairs({ "L", "R" }) do
            g1_show(g["gun" .. side], has.L or has.R)          -- the pack carries both launchers
            g1_show(g["hand" .. side], has[side])
            g1_show(g["cable" .. side], has[side])
        end
        g1_show(g.bpk, has.L or has.R)
    end
    local ang = math.rad((p.aim or 0) + (p.air or 0) * 12)        -- arms follow the look pitch
    local dz = crouch and -30 or 0      -- (matches the mannequin: upper body 30 cm lower when crouched)
    local function aimed(x, z)                                    -- rotate around the shoulder (z = 32)
        local dx, dzz = x, z - 32
        return dx * math.cos(ang) - dzz * math.sin(ang), 32 + dx * math.sin(ang) + dzz * math.cos(ang)
    end
    local rot = ROT(0, c.yaw - 90, -math.deg(ang))
    for _, side in ipairs({ "L", "R" }) do
        local m = side == "L" and 1 or -1
        -- frame origin so that the launcher's centre lands at the arm's end (x 38, y -+26, z 32)
        local fx, fz = aimed(38 - G1_GUN[2] * G1S, 32 - G1_GUN[3] * G1S)
        local fy = -26 * m + G1_GUN[1] * G1S * m
        local ox, oy, oz = g1_world(c, fx, fy, fz + dz)
        local gun, hand, cab = g["gun" .. side], g["hand" .. side], g["cable" .. side]
        if valid(gun) then pcall(function() gun:K2_SetActorLocationAndRotation({ X = ox, Y = oy, Z = oz }, rot, false, POUT(), true) end) end
        -- where the hand rests and where the launcher tube ends, in world space
        local X, Y, Z = rot_axes(rot.Pitch, rot.Yaw, rot.Roll)
        local function w(v) return ox + X[1] * v[1] * G1S * m + Y[1] * v[2] * G1S + Z[1] * v[3] * G1S,
                                 oy + X[2] * v[1] * G1S * m + Y[2] * v[2] * G1S + Z[2] * v[3] * G1S,
                                 oz + X[3] * v[1] * G1S * m + Y[3] * v[2] * G1S + Z[3] * v[3] * G1S end
        local rx, ry, rz = w({ G1_HAND[1] + G1_SHIFT[1], G1_HAND[2] + G1_SHIFT[2], G1_HAND[3] + G1_SHIFT[3] })
        local sx, sy, sz = w(G1_SHIFT)                            -- the hand actor's origin at rest
        local tx, ty, tz = w(G1_TIP)
        local e, tgt = p.ext[side], p.hand[side]
        if valid(hand) then
            local skh = g["skh" .. side]
            local real = e > 0.03 and tgt and tgt.rot and valid(skh)
            if real ~= (g["skon" .. side] or false) then          -- swap static <-> animated hand
                g["skon" .. side] = real
                g1_show(skh, real)
                g1_show(hand, has[side] and not real)
                if real then
                    -- (re)start the hand animation now that it is visible: started while hidden at spawn
                    -- it doesn't run, and the grab pose then never shows
                    local comp = skh.SkeletalMeshComponent
                    g1_anim_safe(function() comp:SetAnimationMode(0) end, "SetAnimationMode")
                    g["skk" .. side] = nil
                end
            end
            if real then
                local hx, hy, hz = rx + (tgt.x - rx) * e, ry + (tgt.y - ry) * e, rz + (tgt.z - rz) * e
                local sc = tgt.sc or 0.15
                local trot = tgt.rot                                  -- placed outside the actor tick
                g1_anim_safe(function() if valid(skh) then g1_sk_place(g, side, skh, hx, hy, hz, trot) end end, "sk_place")
                if g["sksc" .. side] ~= sc then
                    g["sksc" .. side] = sc
                    pcall(function() skh:SetActorScale3D({ X = sc, Y = side == "R" and -sc or sc, Z = sc }) end)
                end
                local tcopy = { dist = tgt.dist, thick = tgt.thick, bits = tgt.bits }
                g1_anim_safe(function() if valid(skh) then g1_sk_anim(g, side, tcopy) end end, "sk_anim")
                H2.g1_cable(p, g, side, { tx, ty, tz }, { hx, hy, hz }, e, tgt)
                g["cab0" .. side] = nil
            elseif e > 0.03 and tgt then
                local hx, hy, hz = rx + (tgt.x - rx) * e, ry + (tgt.y - ry) * e, rz + (tgt.z - rz) * e
                local vx, vy, vz = tgt.x - rx, tgt.y - ry, tgt.z - rz
                local ap, ay, ar = aim_rotation({ p = rot.Pitch, y = rot.Yaw, r = rot.Roll }, c.yaw,
                    math.deg(math.atan(vz, math.sqrt(vx * vx + vy * vy))), math.deg(math.atan(vy, vx)))
                local X2, Y2, Z2 = rot_axes(ap, ay, ar)
                local o2x = hx - (X2[1] * G1_HAND[1] * G1S * m + Y2[1] * G1_HAND[2] * G1S + Z2[1] * G1_HAND[3] * G1S)
                local o2y = hy - (X2[2] * G1_HAND[1] * G1S * m + Y2[2] * G1_HAND[2] * G1S + Z2[2] * G1_HAND[3] * G1S)
                local o2z = hz - (X2[3] * G1_HAND[1] * G1S * m + Y2[3] * G1_HAND[2] * G1S + Z2[3] * G1_HAND[3] * G1S)
                pcall(function() hand:K2_SetActorLocationAndRotation({ X = o2x, Y = o2y, Z = o2z }, ROT(ap, ay, ar), false, POUT(), true) end)
                H2.g1_cable(p, g, side, { tx, ty, tz }, { hx, hy, hz }, e, tgt)
                g["cab0" .. side] = nil
            else
                pcall(function() hand:K2_SetActorLocationAndRotation({ X = sx, Y = sy, Z = sz }, rot, false, POUT(), true) end)
                -- 1.9.6: the cable is shrunk once when the hand is back, not again every frame (2 engine calls a frame)
                if valid(cab) and not g["cab0" .. side] then pcall(function() cab:SetActorScale3D({ X = 0.025, Y = 0.025, Z = 0.001 }) end) end
                g["cab0" .. side] = true
                H2.g1_cable(p, g, side, nil)
            end
        end
    end
    -- backpack on the back
    if valid(g.bpk) then
        local bx, by, bz = g1_world(c, (p.m1 and -15 or -26) - G1_BPK[2] * G1B, 0, (p.m1 and 28 or 24) - G1_BPK[3] * G1B + dz)   -- the mannequin is slimmer
        pcall(function() g.bpk:K2_SetActorLocationAndRotation({ X = bx, Y = by, Z = bz }, ROT(0, c.yaw - 90, 0), false, POUT(), true) end)
    end
end

------------------------------------------------------------ Chapter 1 mannequin
-- The player is a faceless mannequin with a round head (the figure Chapter 2 ships, which Chapter 1
-- doesn't have). Chapter 1 builds it from the engine's sphere and cylinder: rounded chest and pelvis,
-- jointed arms and legs (knees and elbows solved with two-bone IK), walking, crouching, jumping and
-- lying down when dead. The arms hold the real GrabPack launchers (g1_*) or swing when there is none.
-- Points are figure-local: x forward, y right, z up from the capsule centre (the floor is z = -88).
local M1_PARTS = {   -- name, mesh ("s" sphere / "c" cylinder), thickness X, Y (cm)
    { "head", "s" }, { "neck", "c", 9, 9 }, { "chest", "s" }, { "waist", "c", 18, 26 }, { "pelvis", "s" },
    { "thighL", "c", 14, 14 }, { "thighR", "c", 14, 14 }, { "shinL", "c", 11, 11 }, { "shinR", "c", 11, 11 },
    { "kneeL", "s" }, { "kneeR", "s" }, { "footL", "s" }, { "footR", "s" },
    { "uarmL", "c", 10, 10 }, { "uarmR", "c", 10, 10 }, { "farmL", "c", 9, 9 }, { "farmR", "c", 9, 9 },
    { "elbowL", "s" }, { "elbowR", "s" }, { "fistL", "s" }, { "fistR", "s" }, { "shoulderL", "s" }, { "shoulderR", "s" },
}
local M1_LEG, M1_UARM, M1_FARM = 39, 27, 25          -- thigh = shin length; upper arm; forearm
local M1_GRIP = { 33, 30 }                           -- the launcher grip (x, z) the fists hold
-- Chapter 1 and every chapter without its own figure (3-5: built from engine shapes, which every game has)
local function m1_enabled() return (CHAPTER == 1 or CHAPTER >= 3) and valid(Assets.head) and valid(Assets.body) end

local function m1_spawn(p, st, key)
    p.m1 = {}
    for i, d in ipairs(M1_PARTS) do
        local a = spawn_mesh(d[2] == "s" and Assets.head or Assets.body, st.x, st.y, st.z, 0.1, 0.1, 0.1)
        p.keys[i] = key
        if a and not paint(a, key) then p.unpainted = true end
        p.parts[i] = a
        p.paths[i] = a and try(function() return a:GetFullName():match("^%S+ (.+)$") end)
        p.m1[d[1]] = i
    end
end

-- two-bone IK in the side plane: from root (x, z) towards target, bend = +1 knee forward / -1 elbow down
local function m1_ik(rx, rz, tx, tz, l1, l2, bend)
    local dx, dz = tx - rx, tz - rz
    local d = math.sqrt(dx * dx + dz * dz)
    d = math.max(1, math.min(d, l1 + l2 - 0.5))
    local ux, uz = dx / math.max(1e-6, math.sqrt(dx * dx + dz * dz)), dz / math.max(1e-6, math.sqrt(dx * dx + dz * dz))
    local a = math.acos(math.max(-1, math.min(1, (l1 * l1 + d * d - l2 * l2) / (2 * l1 * d)))) * bend
    local jx, jz = rx + l1 * (ux * math.cos(a) - uz * math.sin(a)), rz + l1 * (ux * math.sin(a) + uz * math.cos(a))
    return jx, jz, rx + ux * d, rz + uz * d
end

-- SetActorScale3D only when the size really changes (most parts never change it): each engine call
-- costs ~0.05-0.1 ms, and the mannequin has 23 parts
local function m1_scale(p, name, a, x, y, z)
    p.m1s = p.m1s or {}
    local o = p.m1s[name]
    if o and math.abs(o[1] - x) < 0.002 and math.abs(o[2] - y) < 0.002 and math.abs(o[3] - z) < 0.002 then return end
    p.m1s[name] = { x, y, z }
    pcall(function() a:SetActorScale3D({ X = x, Y = y, Z = z }) end)
end
local function m1_update(p, st, c, crouch, dead, swing, bob, amount)
    -- nothing moved (standing still, same look pitch): skip all engine calls this frame
    local key = string.format("%.1f %.1f %.1f %.1f %.2f %.2f %.2f %.1f %s %s %d %s", c.x, c.y, c.z, c.yaw, swing, bob,
        p.air or 0, p.aim or 0, tostring(crouch), tostring(dead), st.flags, tostring(p.g1 ~= nil))
    if key == p.m1key then return false end
    p.m1key = key
    p.m1gen = (p.m1gen or 0) + 1              -- (coop_extra: the friend's GrabPack hands follow only when this changes)
    p.m1w = p.m1w or {}                       -- world position of each joint put below (no engine read needed later)
    local cy, sy = math.cos(math.rad(c.yaw)), math.sin(math.rad(c.yaw))
    -- the sender already sends a "standing capsule centre" height (feet always 88 below), also when crouched,
    -- so the figure needs no extra lift (1.7.0 lifted it by 33 cm - crouching friends floated)
    local base = 0
    local function T(x, z)                                       -- dead: lying on the back
        if dead then return -(z + 88), -80 + x * 0.3 end
        return x, z + base
    end
    local function A(name) return part(p, p.m1[name]) end
    local function put(name, x, y, z, sx, sy2, sz, pitch)
        local a = A(name); if not a then return end
        local wx, wz = T(x, z)
        local w = p.m1w[name]
        if not w then w = {}; p.m1w[name] = w end
        w.X, w.Y, w.Z = c.x + wx * cy - y * sy, c.y + wx * sy + y * cy, c.z + wz
        pcall(function()
            a:K2_SetActorLocationAndRotation({ X = w.X, Y = w.Y, Z = w.Z },
                ROT((pitch or 0) + (dead and -90 or 0), c.yaw, 0), false, POUT(), true)
        end)
        m1_scale(p, name, a, sx / 100, sy2 / 100, sz / 100)
    end
    local function seg(name, ax, az, bx, bz, y)                  -- cylinder from a to b
        local d = M1_PARTS[p.m1[name]]
        local x1, z1 = T(ax, az); local x2, z2 = T(bx, bz)
        local dx, dz = x2 - x1, z2 - z1
        local len = math.sqrt(dx * dx + dz * dz)
        local a = A(name); if not a then return end
        local mx, mz = (x1 + x2) / 2, (z1 + z2) / 2
        pcall(function()
            a:K2_SetActorLocationAndRotation({ X = c.x + mx * cy - y * sy, Y = c.y + mx * sy + y * cy, Z = c.z + mz },
                ROT(math.deg(math.atan(-dx, dz)), c.yaw, 0), false, POUT(), true)
        end)
        m1_scale(p, name, a, d[3] / 100, d[4] / 100, math.max(0.01, len / 100))
    end
    local up = (crouch and -30 or 0) + bob                       -- upper body offset
    -- torso
    put("head", 0, 0, 72 + up, 30, 30, 30)
    seg("neck", 0, 51 + up, 0, 60 + up, 0)
    put("chest", 0, 0, 34 + up, 22, 40, 36)
    seg("waist", 0, 8 + up * 0.6, 0, 20 + up * 0.8, 0)
    put("pelvis", 0, 0, (crouch and -26 or 0) + bob * 0.5, 22, 34, 20)
    -- legs
    local hipz = (crouch and -32 or -6) + bob * 0.5
    for _, s in ipairs({ { "L", -9, 1 }, { "R", 9, -1 } }) do
        local side, y, sg = s[1], s[2], s[3]
        local th = math.rad(swing * sg + p.air * (sg > 0 and 28 or -14))
        local reach = 2 * M1_LEG - (crouch and 0 or 0) - p.air * 18
        local tx, tz = reach * math.sin(th), hipz - reach * math.cos(th)
        local lift = math.max(0, math.cos(p.phase or 0) * sg) * 7 * amount
        -- crouch-walking: short steps (the feet stayed put before - no walking animation when sneaking)
        if crouch then tx, tz = 6 + 26 * math.sin(math.rad(swing * sg)), -84 end
        tz = math.max(-84, tz) + lift * (crouch and 0.6 or 1)
        local kx, kz, ax, az = m1_ik(0, hipz, tx, tz, M1_LEG, M1_LEG, 1)
        seg("thigh" .. side, 0, hipz, kx, kz, y)
        seg("shin" .. side, kx, kz, ax, az, y)
        put("knee" .. side, kx, y, kz, 13, 13, 13)
        put("foot" .. side, ax + 6, y, az - 3, 26, 11, 8)
    end
    -- arms: on the GrabPack's launchers (same frame as g1_update), or hanging and swinging
    local grab = p.g1 and ((st.flags & 64) == 0 or (st.flags & 128) == 0)
    local ang = math.rad((p.aim or 0) + (p.air or 0) * 12)
    for _, s in ipairs({ { "L", -1 }, { "R", 1 } }) do
        local side, sg = s[1], s[2]
        local shx, shz, shy = 0, 46 + up, 23 * sg
        local tx, tz
        if grab then                                                 -- the launcher's grip
            local dx, dz = M1_GRIP[1], M1_GRIP[2] - 32
            tx, tz = dx * math.cos(ang) - dz * math.sin(ang), 32 + dx * math.sin(ang) + dz * math.cos(ang) + (crouch and -30 or 0)
        else
            local th = math.rad(-swing * (side == "L" and 1 or -1) * 0.8)
            tx, tz = shx + 48 * math.sin(th) + 4, shz - 48 * math.cos(th)
        end
        local ex, ez, wx, wz = m1_ik(shx, shz, tx, tz, M1_UARM, M1_FARM, -1)
        local wy = grab and 26 * sg or 25 * sg
        put("shoulder" .. side, shx, shy, shz, 13, 13, 13)
        seg("uarm" .. side, shx, shz, ex, ez, (shy + wy) / 2)
        seg("farm" .. side, ex, ez, wx, wz, wy)
        put("elbow" .. side, ex, (shy + wy) / 2, ez, 10, 10, 10)
        put("fist" .. side, wx, wy, wz, 11, 10, 11)
    end
end
-- 1.9.6 (Chapter 1): every part of the mannequin and its GrabPack hangs on one invisible root actor at the figure's
-- position. The root moves every frame (1 engine call: the figure glides as smoothly as before), the 23 + 5 parts
-- are posed less often (update_puppets: 30 / s near, fewer far away or behind you). The moving figure cost
-- ~2.5 ms per frame in the Huggy vent chase (one engine call per part and frame). Skeletal hands are not attached
-- (moving them from the tick could wait for animation threads - they are placed in the late queue anyway).
H2.m1hz = 30
function H2.m1_root(p, c)
    if p.m1root == false then return false end
    local r = p.m1root and part(p, p.m1root)
    if p.m1root and not r then p.m1root = false; return false end       -- root lost: pose every frame as before
    if not r then
        r = spawn_mesh(nil, c.x, c.y, c.z, 1, 1, 1)                     -- no mesh: invisible
        if not r then p.m1root = false; return false end
        pcall(function() r:K2_SetActorLocationAndRotation({ X = c.x, Y = c.y, Z = c.z }, ROT(0, c.yaw, 0), false, POUT(), true) end)
        local n = #FIGURE
        for k in pairs(p.parts) do n = math.max(n, k) end
        p.parts[n + 1], p.paths[n + 1] = r, try(function() return r:GetFullName():match("^%S+ (.+)$") end)
        p.m1root, p.m1att, p.m1rk, p.m1_at = n + 1, { [n + 1] = true }, nil, nil
    end
    -- attach what is not attached yet (the GrabPack and extra cable pieces come later)
    local g = p.g1
    for i, a in pairs(p.parts) do
        if not p.m1att[i] then
            p.m1att[i] = true
            if g and (a == g.skhL or a == g.skhR) then goto skip end
            if valid(a) then pcall(function() a:K2_AttachToActor(r, FName("None"), 1, 1, 1, false) end) end   -- keep world
            p.m1rk = nil
            ::skip::
        end
    end
    local k = string.format("%.1f %.1f %.1f %.2f", c.x, c.y, c.z, c.yaw)
    if k ~= p.m1rk then
        p.m1rk = k
        pcall(function() r:K2_SetActorLocationAndRotation({ X = c.x, Y = c.y, Z = c.z }, ROT(0, c.yaw, 0), false, POUT(), true) end)
    end
    return true
end

-- Chapter 2 end cutscenes: no friend figures for `secs` seconds (call again to extend, 0 / nil = show again).
-- Figures are removed and built again by update_puppets afterwards. Public: PoppyCoop.hide_figures(secs)
function Game.hide_figures(secs)
    secs = tonumber(secs) or 0
    Game.fig_off = secs > 0 and game_time + secs or nil
end

local function update_puppets(dt)
    if Game.fig_off then
        if game_time < Game.fig_off then
            for id in pairs(Puppets) do destroy_puppet(id) end
            return
        end
        Game.fig_off = nil
    end
    -- figures spawned before the paint was loaded: paint them as soon as it is (one pass, no rescans)
    for _, p in pairs(Puppets) do
        if p.unpainted and tint_base() then
            local left = false
            for i, a in pairs(p.parts) do
                if a and p.keys and p.keys[i] and not paint(a, p.keys[i]) then left = true end
            end
            p.unpainted = left or nil
        end
    end
    for id, pl in pairs(Net.players) do
        -- 1.7.7: parsed once per incoming state (20 Hz), not every frame
        if pl.state ~= pl.ps_src then pl.ps_src, pl.ps = pl.state, pl.state and parse_state(pl.state) end
        local st = pl.ps
        -- (core 12-22, C1) Chapter 2: a friend whose game reloads (death / F6: flag 512 until his checkpoint spawn) stands at the map's
        -- start spot 170 m up in the sky for 3-7 s (LIVE: figure at -3064 -35983 17068): his figure stays where it was until he is placed
        -- (a dead one keeps lying), and none is made for him before
        if CHAPTER == 2 and st and (st.flags & 512) ~= 0 then st = Puppets[id] and Puppets[id].tgt or nil end
        -- 1.7.7: a friend whose updates stopped (their game hangs or their connection died) used to just stand
        -- still for up to 30 s - say so (states come at least once a second, even standing still)
        if id < 900 and pl.state_time and not Game.loading then
            local age = game_time - pl.state_time
            local P2 = _G.PoppyCoop
            -- 1.7.8: a paused game sends nothing either - the friend's mod says "pause 1" first (coop_extra)
            -- 1.8.2: 20 s (was 5): an area load freezes the friend's game ~5-10 s and nothing can be sent before
            -- it (the mod only sees a load when it is over) - that is no lost connection. Pause menu: 5 s.
            if age > (pl.paused and 5 or 20) and not pl.stale_said then
                pl.stale_said = true
                log("%s: no updates for %.0f s%s", tostring(pl.name), age, pl.paused and " (pause menu)" or "")
                if P2 and P2.popup then pcall(P2.popup, pl.paused and "is in the pause menu"
                    or "no connection for a few seconds (game frozen or connection lost?)", pl.paused and "info" or "warn", pl.name) end
            elseif age < 1 and pl.stale_said then
                pl.stale_said = nil
                if P2 and P2.popup then pcall(P2.popup, "is back", "join", pl.name) end
            end
            if pl.paused and pl.state_time > (pl.pause_at or 0) + 1 then pl.paused = nil end   -- playing again
        end
        local p = Puppets[id]
        if st and st.map == Game.map and Game.pawn and not (CHAPTER == 3 and _G.PoppyCoop.Fig3 and _G.PoppyCoop.Fig3.no_show()) then
            if p and not part(p, p.f2 and 1 or 3) then destroy_puppet(id); p = nil end   -- world reloaded
            if p and p.color ~= st.color then destroy_puppet(id); p = nil end    -- picked another colour
            if not p and f2_ready() then
                p = f2_build(st)
                if p then
                    p.cur, p.color = { x = st.x, y = st.y, z = st.z, yaw = st.yaw }, st.color
                    resolve_assets()
                    p.tag = spawn_tag(pl.name or ("P" .. id), st.x, st.y, st.z + 120)
                    Puppets[id] = p
                    log("spawned figure for %s", pl.name or id)
                end
            end
            if not p and CHAPTER == 3 and _G.PoppyCoop.Fig3 and _G.PoppyCoop.Fig3.ready() then
                -- Chapter 3: the Chapter-2-style toy figure of coop_fig3.lua (engine shapes + the GrabPack meshes)
                crumb("spawn fig3 " .. tostring(id))
                resolve_assets()
                p = _G.PoppyCoop.Fig3.spawn(st)
                if p then
                    p.cur, p.color = { x = st.x, y = st.y, z = st.z, yaw = st.yaw }, st.color
                    p.tag = spawn_tag(pl.name or ("P" .. id), st.x, st.y, st.z + 120)
                    Puppets[id] = p
                    log("spawned figure for %s", pl.name or id)
                end
            end
            if not p and (F2_failed or CHAPTER ~= 2) then
                crumb("spawn puppet " .. tostring(id))
                resolve_assets()
                p = { cur = { x = st.x, y = st.y, z = st.z, yaw = st.yaw }, color = st.color }
                p.parts = {}
                local meshes = { c = Assets.body, s = Assets.head, b = Assets.cube or Assets.body }
                local grab = g1_ready()
                local mann = m1_enabled()
                if mann then
                    p.keys, p.paths = {}, {}
                    m1_spawn(p, st, (st.color and BODY_COLOURS[st.color]) and st.color or YEL)
                end
                for i, d in ipairs(mann and {} or FIGURE) do
                    local a = nil
                    if not (grab and g1_replaced(d)) then a = spawn_mesh(meshes[d[1]], st.x, st.y, st.z + d[5], d[6], d[7], d[8]) end
                    p.keys = p.keys or {}
                    local key = d[2]
                    if key == YEL and st.color and BODY_COLOURS[st.color] then key = st.color end
                    p.keys[i] = key
                    if a and not paint(a, key) then p.unpainted = true end
                    p.parts[i] = a
                    p.paths = p.paths or {}
                    p.paths[i] = a and try(function() return a:GetFullName():match("^%S+ (.+)$") end)
                end
                p.paths = p.paths or {}
                if grab then pcall(g1_spawn, p, st) end
                p.tag = spawn_tag(pl.name or ("P" .. id), st.x, st.y, st.z + 120)
                Puppets[id] = p
                log("spawned puppet for %s (%s%s%s)", pl.name or id, valid(p.parts[3]) and "ok" or "FAILED", grab and ", real GrabPack" or "", mann and ", mannequin" or "")
            end
            if not p then goto next_player end      -- figure assets still loading
            -- 1.8.2: on a moving platform (coop_ch3: the Intro pistons run out of step between two games) - the
            -- figure stands that high above OUR copy of it, not at the height it has in the friend's game
            if st.base and st.bdz and _G.PoppyCoop.base_z then
                local bz = _G.PoppyCoop.base_z(st.base)
                if bz then st.z = bz + st.bdz end
            end
            -- Chapter 2: somebody who dies in the air (fall, caught while swinging) lies on the floor below, not in the air
            if CHAPTER == 2 and (st.flags & 16) ~= 0 then
                local z0 = st.z0 or st.z
                local f = p.dead_f
                if not f or game_time - f.t > 0.5 or (f.x - st.x) ^ 2 + (f.y - st.y) ^ 2 + (f.z0 - z0) ^ 2 > 30 * 30 then
                    f = { x = st.x, y = st.y, z0 = z0, z = z0, t = game_time }
                    -- (core 12-20, "bodies fly": the trace started inside the figure's own invisible "solid" cylinder and hit that at once
                    -- = "floor" at the spot of the death, kept for good. Friends' cylinders are left out; looked at again every 0.5 s)
                    local skip = { Game.pawn }
                    -- (core 12-22: the step blocks on friends' heads too - a body above a living friend lay on his head)
                    for _, q in pairs(Puppets) do for _, k in ipairs({ "solid", "boost" }) do local sd = q.f2 and q.f2[k]; if valid(sd) then skip[#skip + 1] = sd end end end
                    local fz = Game.mv.floor_z(st.x, st.y, z0, 4000, skip)
                    if fz then f.z = math.min(z0, fz + 88)
                    else f.z = z0 - 100000 end          -- (core 12-18, "bodies fly": no floor below = fell out of the map: not shown)
                    p.dead_f = f
                end
                st.z0, st.z = z0, f.z
            else p.dead_f = nil end
            p.tgt = st
            local c = p.cur
            local dx, dy, dz = st.x - c.x, st.y - c.y, st.z - c.z
            -- vertical speed from consecutive updates; while airborne, predict ahead so the figure's
            -- jump reaches the real height instead of being flattened by the smoothing
            if p.st_t ~= pl.state_time then
                if p.st_t and pl.state_time and pl.state_time > p.st_t then
                    local gap = pl.state_time - p.st_t
                    p.vz = (st.z - p.st_z) / gap
                    -- horizontal velocity too (smoothed): the figure is predicted a little ahead instead of
                    -- trailing ~70 ms behind and stuttering when updates arrive unevenly
                    local vx, vy = (st.x - p.st_x) / gap, (st.y - p.st_y) / gap
                    if vx * vx + vy * vy > 1500 * 1500 then vx, vy = 0, 0 end      -- teleport, not walking
                    if vx * vx + vy * vy < 40 * 40 then p.vx, p.vy = 0, 0       -- stopped: no prediction (no overshoot)
                    else
                        p.vx = (p.vx or 0) + (vx - (p.vx or 0)) * 0.5
                        p.vy = (p.vy or 0) + (vy - (p.vy or 0)) * 0.5
                    end
                end
                p.st_t, p.st_z, p.st_x, p.st_y = pl.state_time, st.z, st.x, st.y
                p.walk = CHAPTER == 2 and tonumber(tostring(pl.state):match(" W=(%d+)")) or nil      -- (on the train: the walking speed in the cab)
                -- Chapter 2: over the internet several updates often arrive in one frame and then none for a while: the
                -- speed from two neighbours jumped between 0 and double and the figure shook. The speed is measured over
                -- ~0.25 s of the SENDER's clock (T=), and p.lag = how late the fastest updates arrive, so each position is
                -- shown for the moment it was true (older versions send no T=: arrival time, as before).
                if CHAPTER == 2 then
                    local ts = st.ts and st.ts / 1000 or pl.state_time
                    local hs = p.hist or {}
                    p.hist = hs
                    local l = hs[#hs]
                    if l and (ts < l.t or ts - l.t > 1.5 or (st.x - l.x) ^ 2 + (st.y - l.y) ^ 2 > 400 * 400) then
                        for k = #hs, 1, -1 do hs[k] = nil end
                        p.lag = nil
                    end
                    local lag = pl.state_time - ts
                    p.lag = p.lag and math.min(lag, p.lag + 0.002) or lag        -- (creeps up: clocks drift, routes change)
                    hs[#hs + 1] = { t = ts, x = st.x, y = st.y }
                    while #hs > 2 and ts - hs[2].t >= 0.25 do table.remove(hs, 1) end
                    local gap = ts - hs[1].t
                    p.vx, p.vy, p.at = 0, 0, ts + p.lag
                    if gap > 0.04 then
                        local vx, vy = (st.x - hs[1].x) / gap, (st.y - hs[1].y) / gap
                        local n = #hs                              -- stopped just now: no overshoot
                        local still = n > 1 and (st.x - hs[n - 1].x) ^ 2 + (st.y - hs[n - 1].y) ^ 2 < 1
                        if not still and vx * vx + vy * vy > 40 * 40 then p.vx, p.vy = vx, vy end
                    end
                end
            end
            local tz = st.z
            if (st.flags & 8) ~= 0 and p.vz and pl.state_time then
                tz = st.z + p.vz * math.min(0.08, math.max(0, game_time - pl.state_time))
            end
            if p.vx and pl.state_time then
                local ahead = math.min(p.at and 0.12 or 0.07, math.max(0, game_time - (p.at or pl.state_time)))
                dx, dy = st.x + p.vx * ahead - c.x, st.y + p.vy * ahead - c.y
            end
            dz = tz - c.z
            if dx * dx + dy * dy + dz * dz > 600 * 600 then
                c.x, c.y, c.z = st.x, st.y, tz              -- teleport / respawn
            else
                local a, az = math.min(1, dt * 14), math.min(1, dt * 26)
                c.x, c.y, c.z = c.x + dx * a, c.y + dy * a, c.z + dz * az
            end
            local dyaw = ((st.yaw - c.yaw + 540) % 360) - 180
            c.yaw = c.yaw + dyaw * math.min(1, dt * 14)
            local crouch = (st.flags & 1) ~= 0
            local airborne = (st.flags & 8) ~= 0
            p.aim = (p.aim or 0) + ((math.max(-60, math.min(60, st.pitch > 180 and st.pitch - 360 or st.pitch))) - (p.aim or 0)) * math.min(1, dt * 12)
            p.air = (p.air or 0) + ((airborne and 1 or 0) - (p.air or 0)) * math.min(1, dt * 10)
            local cy, sy = math.cos(math.rad(c.yaw)), math.sin(math.rad(c.yaw))
            -- procedural walk: speed from how far the figure moved this frame
            local mvx, mvy = c.x - (p.lx or c.x), c.y - (p.ly or c.y)
            p.lx, p.ly = c.x, c.y
            local speed = dt > 0 and math.sqrt(mvx * mvx + mvy * mvy) / dt or 0
            if p.walk then speed = p.walk end
            if pl.pose == "run" or pl.pose == "stride" then speed = 450 end   -- placed figure posed as running
            p.spd = (p.spd or 0) + (speed - (p.spd or 0)) * math.min(1, dt * 8)
            local amount = math.min(1, p.spd / 350)                     -- 0 standing .. 1 sprinting
            p.phase = ((p.phase or 0) + dt * (4 + p.spd / 60) * (amount > 0.05 and 1 or 0)) % (2 * math.pi)
            if pl.pose == "stride" then p.phase = math.pi / 2 end            -- frozen mid-stride (for screenshots)
            local swing = math.sin(p.phase) * 32 * amount * (1 - p.air) -- degrees
            local bob = math.abs(math.sin(p.phase)) * 3 * amount
            -- launched hands: ease each hand out to the sent position (and back again when it retracts)
            p.ext = p.ext or { L = 0, R = 0 }
            p.hand = p.hand or {}
            local dead = (st.flags & 16) ~= 0
            for _, tag in ipairs({ "L", "R" }) do
                local h = (not dead) and st.hands and st.hands[tag]
                if h then
                    local cur = p.hand[tag]
                    if not cur or p.ext[tag] < 0.05 then p.hand[tag] = { x = h.x, y = h.y, z = h.z }
                    else local k = math.min(1, dt * (CHAPTER == 3 and 30 or 18)); cur.x, cur.y, cur.z = cur.x + (h.x - cur.x) * k, cur.y + (h.y - cur.y) * k, cur.z + (h.z - cur.z) * k end
                    local hc = p.hand[tag]
                    hc.rot, hc.sc, hc.dist, hc.thick, hc.bits = h.rot, h.sc, h.dist, h.thick, h.bits   -- real hand pose (Chapter 1)
                    hc.anim, hc.corners, hc.elec = h.anim, h.corners, h.elec                           -- (Chapter 2)
                    hc.bat = h.bat                                                                     -- (Chapter 3)
                elseif p.hand[tag] then
                    p.hand[tag].corners, p.hand[tag].elec, p.hand[tag].bat = nil, nil, nil            -- (hand back: plain cable)
                end
                p.ext[tag] = p.ext[tag] + ((h and 1 or 0) - p.ext[tag]) * math.min(1, dt * (CHAPTER == 3 and (h and 30 or 16) or h and 16 or 9))
            end
            if p.f2 then
                f2_update(p, st, c, dt, crouch, dead)
                goto figure_done
            end
            if p.f3 then
                crumb("fig3 " .. tostring(id))
                pcall(_G.PoppyCoop.Fig3.update, p, st, c, dt, crouch, dead, swing, bob, amount)
                goto figure_done
            end
            if p.m1 then
                -- Chapter 3 (23 engine calls per moving figure and frame): a friend far away or behind you is
                -- posed less often - 20 / s beyond 25 m, 10 / s beyond 50 m, 5 / s behind you (the smoothed
                -- position above still moves every frame, the name tag too)
                -- 1.9.6 Chapter 1 too, on the root (H2.m1_root): the figure itself still moves every frame, only
                -- the limbs are posed less often - 30 / s near, 20 / s beyond 10 m. Launched hands: every frame.
                local root = CHAPTER == 1 and H2.m1_root(p, c)
                if (CHAPTER == 3 or root) and Game.myx and not dead and not (root and (p.g1fly or p.ext.L > 0.002 or p.ext.R > 0.002)) then
                    local ddx, ddy = c.x - Game.myx, c.y - Game.myy
                    local d2, every = ddx * ddx + ddy * ddy, 0
                    if d2 > 300 * 300 and Game.myyaw then
                        local ang = ((math.deg(math.atan(ddy, ddx)) - Game.myyaw + 540) % 360) - 180
                        if math.abs(ang) > 110 then every = 0.2 end
                    end
                    if every == 0 then every = (d2 > 5000 * 5000 and 0.1) or (d2 > 2500 * 2500 and 0.05)
                        or (root and (d2 > 1000 * 1000 and 0.05 or 1 / H2.m1hz)) or 0 end      -- (Chapter 1: 20 / s beyond 10 m)
                    -- (Chapter 1: a few ms early is fine - else 30 / s at 60 fps becomes every third frame)
                    if every > 0 and game_time - (p.m1_at or -10) < every - (root and 0.006 or 0) then goto figure_done end
                    p.m1_at = game_time
                end
                crumb("m1 " .. tostring(id))
                if not p.g1 and g1_ready() then pcall(g1_spawn, p, st) end    -- GrabPack meshes loaded late
                if p.g1 and not p.g1.sk and not p.g1.sk_pending and g1_sk_ready() then
                    p.g1.sk_pending = true                    -- built outside the actor tick (g1_anim_safe)
                    g1_anim_safe(function() if Puppets[id] == p and not Game.loading then g1_sk_spawn(p) end end, "sk_spawn")
                end
                crumb("m1_update " .. tostring(id))
                local ok, moved = pcall(m1_update, p, st, c, crouch, dead, swing, bob, amount)
                crumb("g1_update " .. tostring(id))
                local flying = p.ext.L > 0.002 or p.ext.R > 0.002 or p.g1fly
                p.g1fly = p.ext.L > 0.002 or p.ext.R > 0.002      -- one more pass after the hands are back
                if p.g1 and (moved ~= false or flying) then pcall(g1_update, p, st, c, crouch) end
                goto figure_done
            end
            do
            local rest = {}                -- world position of each hand on its launcher, filled below
            for i, d in ipairs(FIGURE) do
                local a = part(p, i)
                if a and d[10] ~= "cable" then
                    local ox, oy, oz = d[3], d[4], d[5]
                    local zs = d[8]
                    local pitch = d[9]
                    if (d[10] == "leg" or d[10] == "foot") and not crouch then
                        local side = oy < 0 and 1 or -1                  -- legs swing opposite each other
                        -- walking swing, blended into a jump tuck (left knee forward, right leg back)
                        local th = math.rad(swing * side + p.air * (oy < 0 and 28 or -14))
                        local L = (d[10] == "leg") and 36 or 72          -- distance from the hip pivot (z = -14)
                        ox = ox + L * math.sin(th)
                        oz = -14 - L * math.cos(th)
                        if d[10] == "leg" then pitch = swing * side + p.air * (oy < 0 and 28 or -14) end
                    else
                        oz = oz + bob
                    end
                    if d[10] == "arm" then
                        -- aim: rotate around the shoulder (x=0, z=32) by look pitch, lifted a little in the air
                        local ang = math.rad(p.aim + p.air * 12)
                        local dx, dz = ox, oz - 32
                        ox = dx * math.cos(ang) - dz * math.sin(ang)
                        oz = 32 + dx * math.sin(ang) + dz * math.cos(ang)
                        pitch = pitch + p.aim + p.air * 12
                    end
                    if crouch then
                        if d[10] == "leg" then oz, zs = -66, d[8] * 0.45
                        elseif d[10] ~= "foot" then oz = oz - 30 end
                    end
                    if (st.flags & 16) ~= 0 then
                        -- dead: lying on their back, pivoting at the feet
                        local fx, fz = ox, oz + 88
                        ox, oz = -fz, -80 + fx * 0.3
                        pitch = pitch - 90
                    end
                    local wx, wy, wz, wyaw = c.x + ox * cy - oy * sy, c.y + ox * sy + oy * cy, c.z + oz, c.yaw
                    local tag = d[10] == "arm" and d[1] == "b" and HAND_OF[d[2]]
                    if tag then
                        rest[tag] = { x = wx, y = wy, z = wz }
                        local e, h = p.ext[tag], p.hand[tag]
                        if e > 0.01 and h then
                            wx, wy, wz = wx + (h.x - wx) * e, wy + (h.y - wy) * e, wz + (h.z - wz) * e
                            local vx, vy, vz = h.x - rest[tag].x, h.y - rest[tag].y, h.z - rest[tag].z
                            wyaw = math.deg(math.atan(vy, vx))
                            pitch = math.deg(math.atan(vz, math.sqrt(vx * vx + vy * vy)))
                        end
                    end
                    pcall(function()
                        a:K2_SetActorLocationAndRotation({ X = wx, Y = wy, Z = wz },
                            ROT(pitch, wyaw, 0), false, POUT(), true)
                        if crouch ~= p.crouched and d[10] == "leg" then a:SetActorScale3D({ X = d[6], Y = d[7], Z = zs }) end
                    end)
                end
            end
            -- cables: a thin cylinder (100 units tall along its axis) stretched from launcher to hand
            for i, d in ipairs(FIGURE) do
                if d[10] == "cable" then
                    local a = part(p, i)
                    local tag, r = d[11], rest[d[11]]
                    local e, h = p.ext[tag], p.hand[tag]
                    if a and r then
                        local show = e > 0.02 and h
                        local hx, hy, hz = r.x, r.y, r.z
                        if show then hx, hy, hz = r.x + (h.x - r.x) * e, r.y + (h.y - r.y) * e, r.z + (h.z - r.z) * e end
                        local vx, vy, vz = hx - r.x, hy - r.y, hz - r.z
                        local len = math.sqrt(vx * vx + vy * vy + vz * vz)
                        local key = show and len > 5
                        pcall(function()
                            if key then
                                a:K2_SetActorLocationAndRotation({ X = (r.x + hx) / 2, Y = (r.y + hy) / 2, Z = (r.z + hz) / 2 },
                                    ROT(90 + math.deg(math.atan(vz, math.sqrt(vx * vx + vy * vy))), math.deg(math.atan(vy, vx)), 0), false, POUT(), true)
                                a:SetActorScale3D({ X = d[6], Y = d[7], Z = len / 100 })
                                p["cab" .. tag] = true
                            elseif p["cab" .. tag] then
                                a:SetActorScale3D({ X = d[6], Y = d[7], Z = 0.001 })
                                p["cab" .. tag] = false
                            end
                        end)
                    end
                end
            end
            p.crouched = crouch
            local green = (st.flags & 32) ~= 0
            if green ~= (p.green or false) then
                for i, d in ipairs(FIGURE) do
                    if d[10] == "arm" and d[1] == "b" and d[2] == RED then
                        local a = part(p, i)
                        if a then paint(a, green and "green" or RED) end
                    end
                end
                p.green = green
            end
            if p.g1 then pcall(g1_update, p, st, c, crouch) end
            end
            ::figure_done::
            p.crouched = crouch
            local headZ = c.z + (crouch and 42 or 72)
            if valid(p.tag) then
                -- face the local camera
                local my = Game.pawn:K2_GetActorLocation()
                local yaw = math.deg(math.atan(my.Y - c.y, my.X - c.x))
                pcall(function()
                    p.tag:K2_SetActorLocationAndRotation({ X = c.x, Y = c.y, Z = headZ + 32 }, ROT(0, yaw, 0), false, POUT(), true)
                end)
                -- far away: show the distance ("LuJo - 34 m"); the text only changes in 5 m steps
                local d = math.sqrt((my.X - c.x) ^ 2 + (my.Y - c.y) ^ 2 + (my.Z - c.z) ^ 2) / 100
                local label = (pl and pl.name or ("P" .. id)) .. (d >= 15 and (" - %d m"):format(math.floor(d / 5 + 0.5) * 5) or "")
                if p.say and game_time < (p.say_until or 0) then label = label .. ": " .. p.say end
                if label ~= p.tag_text and FText then
                    p.tag_text = label
                    pcall(function() p.tag.TextRender:K2_SetText(FText(label)) end)
                end
            end
        elseif p then
            destroy_puppet(id)
        end
        ::next_player::
    end
    for id in pairs(Puppets) do if not Net.players[id] then destroy_puppet(id) end end
end

table.insert(Handlers.leave, function(id) destroy_puppet(id) end)


----------------------------------------------------------------------- ghosts (trailer helpers)
-- Fake second players that only exist in YOUR game, so one person can film "two players together".
--   F7 / coop_buddy [name] [colour]  a buddy walks beside you, copying your moves a moment later
--   O  / coop_record                 start/stop recording your own movement (saved to recording.txt)
--   P  / coop_play [name] [colour]   replay the recording as a second player; walk alongside it
--   (default name "Huggy Wuggy"; F8/F9 are left free for other mods)
--   coop_ghost_off                   remove the buddy / replay
-- Works online or offline (mode=off). Ghosts use the same figure as real players.
local Ghost = { buddy = nil, play = nil, rec = nil, keys = {}, placed = {}, place_req = {} }
--   coop_place [name] [colour] [pose] [distance]  put a still figure in front of you (default 200), facing you
--        pose = stand (default) | stride (frozen mid-run, best for screenshots) | run (running on the spot)
--   coop_place_at x y z yaw [name] [colour] [pose]   same, at exact coordinates
--   coop_move fwd right up [turn]    nudge the last placed figure (cm / degrees), e.g. coop_move 0 0 80
--   coop_place_off                   remove all placed figures
local BUDDY_ID, PLAY_ID = 900, 901
local GHOST_DELAY, BUDDY_SIDE, BUDDY_BACK = 0.45, 115, 35
local history = {}                   -- recent { t, st } of the local player (for the buddy's delay)

local PLACE_ID0 = 910
local function ghost_active() return Ghost.buddy ~= nil or Ghost.play ~= nil or Ghost.rec ~= nil or next(Ghost.placed) ~= nil or #Ghost.place_req > 0 end
-- trailer-helper messages go to the log only (UE4SS console / UE4SS.log)
local function gsay(fmt, ...)
    local msg = fmt:format(...)
    log("%s", msg)
    -- deliberately NOT shown on screen: these messages would end up in trailer footage
end

local function ghost_state(st, x, y, colour)
    return ("%.1f %.1f %.1f %.1f %.1f %d %s %s"):format(x, y, st.z, st.yaw, st.pitch, st.flags, st.map, colour)
end

local function start_buddy(name, colour)
    Ghost.buddy = { name = name or "Huggy Wuggy", colour = colour or "blue" }
    Net.players[BUDDY_ID] = { name = Ghost.buddy.name }
    gsay("Buddy on: %s walks beside you (F7 = off)", Ghost.buddy.name)
end
local function stop_ghosts()
    Ghost.buddy, Ghost.play = nil, nil
    Net.players[BUDDY_ID], Net.players[PLAY_ID] = nil, nil
    for id in pairs(Ghost.placed) do Net.players[id] = nil end
    Ghost.placed = {}
    gsay("Buddy / replay removed")
end
local function toggle_record()
    if Ghost.rec then
        local f = io.open(MOD_DIR .. "\\recording.txt", "w")
        if f then
            for _, e in ipairs(Ghost.rec.lines) do f:write(("%.3f\t%s\n"):format(e[1], e[2])) end
            f:close()
        end
        gsay("Recording saved (%.0f s) - reload, then P to replay", Ghost.rec.len or 0)
        Ghost.rec = nil
    else
        Ghost.rec = { start = game_time, lines = {}, len = 0 }
        gsay("REC - recording your movement (O = stop)")
    end
end
local function start_play(name, colour)
    local lines = {}
    local f = io.open(MOD_DIR .. "\\recording.txt", "r")
    if f then
        for l in f:lines() do
            local t, st = l:match("^([%d%.]+)\t(.+)$")
            if t then lines[#lines + 1] = { tonumber(t), st } end
        end
        f:close()
    end
    if #lines == 0 then gsay("No recording yet - press O to record one"); return end
    Ghost.play = { name = name or "Huggy Wuggy", colour = colour or "blue", lines = lines, start = game_time, i = 1 }
    Net.players[PLAY_ID] = { name = Ghost.play.name }
    gsay("Replaying %.0f s as %s (P = remove)", lines[#lines][1], Ghost.play.name)
end

local function ghost_tick(dt)
    for _, k in ipairs(Ghost.keys) do
        if k == "buddy" then
            if Ghost.buddy then Ghost.buddy = nil; Net.players[BUDDY_ID] = nil; gsay("Buddy off") else start_buddy() end
        elseif k == "record" then toggle_record()
        elseif k == "play" then if Ghost.play then Ghost.play = nil; Net.players[PLAY_ID] = nil; gsay("Replay removed") else start_play() end end
    end
    Ghost.keys = {}
    if not ghost_active() then return end
    local mine = try(local_state)
    local st = mine and parse_state(mine)
    if not st then return end
    -- placed figures: create any requested ones, then keep them alive every frame
    for _, r in ipairs(Ghost.place_req) do
        local id = PLACE_ID0
        while Ghost.placed[id] do id = id + 1 end
        local x, y, z, yaw = r.x, r.y, r.z, r.yaw
        if not x then
            -- never spawn inside the player: put the figure in front of you, turned to face you
            local d = r.dist or 200
            local yr = math.rad(st.yaw)
            x, y, z, yaw = st.x + math.cos(yr) * d, st.y + math.sin(yr) * d, st.z, (st.yaw + 180) % 360
        end
        Ghost.placed[id] = { x = x, y = y, z = z, yaw = yaw, map = st.map, colour = r.colour, name = r.name, pose = r.pose }
        Ghost.last_placed = id
        gsay("Placed %s (%s, %s) at %.0f %.0f %.0f yaw %.0f", r.name, r.colour, r.pose, x, y, z, yaw)
    end
    Ghost.place_req = {}
    for _, m in ipairs(Ghost.move_req or {}) do
        local g = Ghost.last_placed and Ghost.placed[Ghost.last_placed]
        if g then
            local yr = math.rad(g.yaw)
            g.x = g.x + math.cos(yr) * m.f - math.sin(yr) * m.r
            g.y = g.y + math.sin(yr) * m.f + math.cos(yr) * m.r
            g.z = g.z + m.u
            g.yaw = (g.yaw + m.turn) % 360
            gsay("Moved %s to %.0f %.0f %.0f yaw %.0f", g.name, g.x, g.y, g.z, g.yaw)
        end
    end
    Ghost.move_req = {}
    for id, g in pairs(Ghost.placed) do
        g.line = ("%.1f %.1f %.1f %.1f %.1f %d %s %s"):format(g.x, g.y, g.z, g.yaw, 0, 0, g.map, g.colour)
        local p = Net.players[id] or { name = g.name }
        Net.players[id] = p
        p.name, p.pose = g.name, g.pose
        p.state, p.state_time = g.line, game_time
    end
    -- the buddy repeats what you did GHOST_DELAY seconds ago, a step to your side
    history[#history + 1] = { t = game_time, st = st }
    while #history > 2 and history[2].t < game_time - GHOST_DELAY do table.remove(history, 1) end
    if Ghost.buddy then
        local h = history[1].st
        local yr = math.rad(h.yaw)
        local x = h.x + math.cos(yr + math.pi / 2) * BUDDY_SIDE - math.cos(yr) * BUDDY_BACK
        local y = h.y + math.sin(yr + math.pi / 2) * BUDDY_SIDE - math.sin(yr) * BUDDY_BACK
        local p = Net.players[BUDDY_ID] or { name = Ghost.buddy.name }
        Net.players[BUDDY_ID] = p
        p.state, p.state_time = ghost_state(h, x, y, Ghost.buddy.colour), game_time
    end
    if Ghost.rec then
        Ghost.rec.len = game_time - Ghost.rec.start
        Ghost.rec.lines[#Ghost.rec.lines + 1] = { Ghost.rec.len, ghost_state(st, st.x, st.y, "yellow") }
    end
    if Ghost.play then
        local g = Ghost.play
        local t = game_time - g.start
        while g.i < #g.lines and g.lines[g.i + 1][1] <= t do g.i = g.i + 1 end
        local rec = parse_state(g.lines[g.i][2])
        local p = Net.players[PLAY_ID] or { name = g.name }
        Net.players[PLAY_ID] = p
        if rec then p.state, p.state_time = ghost_state(rec, rec.x, rec.y, g.colour), game_time end
        if g.i >= #g.lines and not g.done_logged then g.done_logged = true; gsay("Replay finished (P = remove)") end
    end
end

-- Teleport key (default F6, see keybinds.txt): go to a friend (handy when someone is stuck or far behind).
-- With 3+ players every press
-- goes to the next one.
local TpReq = false        -- true, or a player name (console: coop_tp <name>)
-- Game.tp_auto: the request came from the mod itself (respawn_at_friend, an area chain): Chapter 3 then never
-- hops to another area (only F6 / coop_tp may load another area). (a field: main.lua is at the 200-locals limit)
local TpLast = nil
local Tp = nil            -- running teleport: { id, name, phase = "load"|"guard", t0, t1, z, tries }
local TP_LOAD_WAIT = 15   -- s (1.7.7: 10 -> 15, waits for floor too): longest wait for the friend's area to load before teleporting anyway
local TP_GUARD = 5        -- s: after the teleport, watch for a fall through a missing floor
local TP_FALL = 600       -- cm below the friend = falling out of the map
-- Following a player who is at a later checkpoint (Chapter 2): the game respawns us at their checkpoint
-- first (its own RestartLevel path: that part of the world - chase over, game won, doors - is then in the
-- right state), then the normal teleport runs. { name, phase = "restart"|"loading", t }
local Follow = nil
local FOLLOW_SETTLE = 3   -- s after the respawn before teleporting to the friend
local FOLLOW_TIMEOUT = 25 -- s: the restart never happened -> give up

local function tp_say(msg)
    log("%s", msg)
    local P2 = _G.PoppyCoop
    if P2 and P2.popup then pcall(P2.popup, msg) end
end

local function tp_target(id)
    local pl = Net.players[id]
    local st = pl and pl.state and parse_state(pl.state)
    if st and st.map == Game.map and (st.flags & 16) == 0 and (CHAPTER ~= 2 or (st.flags & 512) == 0) then return st, pl end
end

-- Chapter 2 movement safety (2026-12-17). Game.mv.holding: the game's own grab / swing flags of our player;
-- Game.mv.free: let go of everything and stand still (every teleport: a grab that survived F6 pulled the player back
-- across the map at full speed); Game.mv.floor_z: height of the floor below a spot.
Game.mv = { FLAGS = { "Currently Rope Swinging", "Pulling Towards SwingLoc L", "Pulling Towards SwingLoc R",
    "Hand Grabbed Obj L?", "Hand Grabbed Obj R?" }, SPAWN_WAIT = 30, DEAD_WAIT = 30 }
function Game.mv.holding(pawn)
    for _, k in ipairs(Game.mv.FLAGS) do if try(function() return pawn[k] end) == true then return true end end
    return false
end
function Game.mv.free(pawn)
    if CHAPTER ~= 2 or not valid(pawn) then return end
    Game.mv.pull = nil
    if Game.mv.release then Game.mv.release(pawn) end
end
-- (live 12-17: both take no parameters; Force Retract Back pulls a launched hand straight back, Finish Swing Session
-- ends the rope swing. Only on hands that are out: the ExtendoHand actor exists only then.)
function Game.mv.release(pawn)
    local any = false
    for _, k in ipairs({ "Extendo Hand L", "Extendo Hand R" }) do
        local h = try(function() return pawn[k] end)
        if h and valid(h) then any = true; pcall(function() h["Force Retract Back"](h) end) end
    end
    if any or Game.mv.holding(pawn) then pcall(function() pawn["Finish Swing Session"](pawn) end) end
    pcall(function() pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
end
function Game.mv.floor_z(x, y, z, down, skip)
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not (valid(Game.pawn) and ksl) then return nil end
    local hit = POUT()
    local ok = try(function() return ksl:LineTraceSingle(Game.pawn, { X = x, Y = y, Z = z }, { X = x, Y = y, Z = z - down },
        0, false, skip or { Game.pawn }, 0, hit, true, { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0) end)
    return ok == true and hit.ImpactPoint and tonumber(hit.ImpactPoint.Z) or nil
end
-- (respawn 12-21, "spawning oob 24/7" at Musical Memory, clips 21:19 + 22:05): from a death / follow reload until the game's own
-- "Load Checkpoint" our pawn stands at the map's start spot in the void (3-7 s). A friend's respawn_at_friend / follow / F6 went
-- there, we then went to him: out of bounds, again and again. true = not at our checkpoint yet (state flag 512)
function Game.unplaced()
    local P2, at = _G.PoppyCoop, Game.load_at
    return CHAPTER == 2 and at ~= nil and game_time - at < 25 and ((P2 and P2.SpawnAt) or -100) < at - 1   -- (1 s: a spawn just before the world change counts)
end
table.insert(Handlers.unload, function() Game.load_at = game_time end)
-- A reload after a death / F6 restart sometimes never reaches the game's own "Load Checkpoint": black loading screen
-- for good (12-17 18:01:28, the player had to restart the game). No spawn for SPAWN_WAIT s = the level is restarted.
function Game.mv.respawn(why)
    local P2 = _G.PoppyCoop
    if not (P2 and P2.respawn_at_cp and P2.cp_info) then return false end
    local _, mine = P2.cp_info()
    if (mine or -1) < 0 then return false end
    log("stuck (%s): restarting the level at checkpoint %d", why, mine)
    Game.mv.wait = nil
    return pcall(P2.respawn_at_cp, mine)
end
function Game.mv.tick()
    if CHAPTER ~= 2 then return end
    local M, P2 = Game.mv, _G.PoppyCoop
    if Game.dead then M.dead_at = M.dead_at or game_time else M.dead_at = nil end
    if M.dead_at and game_time - M.dead_at > M.DEAD_WAIT then
        M.dead_at = game_time                                    -- (again only after another DEAD_WAIT)
        if M.respawn("dead for too long") then return end
    end
    if M.wait then
        if P2 and (P2.SpawnAt or -100) >= M.wait then M.wait, M.tries = nil, nil
        elseif game_time - M.wait > M.SPAWN_WAIT then
            M.tries = (M.tries or 0) + 1
            if M.tries > 2 then M.wait, M.tries = nil, nil else M.respawn("no spawn after the reload") end
        end
    end
end

-- 1.7.7: is there floor under (x, y) near height z? (line trace straight down)
function Game.tp_floor(x, y, z)
    local pawn = Game.pawn
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not (valid(pawn) and ksl) then return false end
    local hit = POUT()
    local ok = try(function() return ksl:LineTraceSingle(pawn, { X = x, Y = y, Z = z + 60 }, { X = x, Y = y, Z = z - 300 },
        0, false, { pawn }, 0, hit, true, { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0) end)
    return ok == true
end
-- (place 12-22, "teleported into the wall": the old spot was 80 cm behind the friend if there was any floor - also when a wall was in
-- between, the floor of the next room or of the outside counted.) Now a body of our own size is moved (capsule trace, what blocks
-- players) from the friend's own spot outwards: what it reaches is on his side of every wall. His exact spot is the last resort.
-- sweep: nil = free all the way, else how far it got in cm (0 = does not even fit at the start)
Game.tpx = { hit = {}, C1 = { R = 1, G = 0, B = 0, A = 1 }, C2 = { R = 0, G = 1, B = 0, A = 1 } }
function Game.tpx.sweep(S, ax, ay, az, bx, by, bz)
    local X = Game.tpx
    for k in pairs(X.hit) do X.hit[k] = nil end                    -- (UE4SS keeps every out table it is given: always the same one)
    local r = S.ksl:CapsuleTraceSingleByProfile(S.pawn, { X = ax, Y = ay, Z = az }, { X = bx, Y = by, Z = bz }, S.r, S.h, S.prof,
        false, S.skip, 0, X.hit, true, X.C1, X.C2, 0)
    if r ~= true then return nil end
    return (tonumber(X.hit.Time) or 0) * math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2 + (bz - az) ^ 2)
end
-- st = the friend's state (z: 88 above his feet, also crouched). -> { x, y, z (our centre), floor, own (his exact spot), fits }
-- bad: directions already tried in vain (tpx.go)
function Game.tpx.find(st, bad)
    local pawn = Game.pawn
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not (valid(pawn) and valid(ksl)) then return nil end
    local sweep, cap = Game.tpx.sweep, pawn.CapsuleComponent
    local hh = tonumber(cap:GetScaledCapsuleHalfHeight()) or 88
    local S = { ksl = ksl, pawn = pawn, prof = FName("Pawn"), r = (tonumber(cap:GetScaledCapsuleRadius()) or 40) - 5, h = hh - 1, skip = { pawn } }
    -- (5 cm slimmer: he leans on a wall, touching it - LIVE Chapter 1: with 1 cm every direction was "blocked")
    for _, q in pairs(Puppets) do for _, k in ipairs({ "solid", "boost" }) do local a = q.f2 and q.f2[k]; if valid(a) then S.skip[#S.skip + 1] = a end end end
    local x, y, z0 = st.x, st.y, nil
    for _, up in ipairs({ 1, 15, 30, 45 }) do                      -- (a lift / floor a little higher here than at the friend's)
        local z = st.z - 88 + hh + up
        if (sweep(S, x, y, z, x, y, z + 1) or 1) > 0 then z0 = z; break end
    end
    if not z0 then return { x = x, y = y, z = st.z - 88 + hh + 2, floor = Game.tp_floor(x, y, st.z), own = true, fits = false, hh = hh } end
    local d0 = sweep(S, x, y, z0, x, y, z0 - (((st.flags or 0) & 8) ~= 0 and 500 or 150))      -- (8 = he is in the air)
    local ref, best = z0 - (d0 or 0), nil                            -- ref: our centre when standing on his floor
    for _, lift in ipairs({ 5, 30, 2 }) do                           -- (5: over an uneven floor; 30: up a step / a ramp; 2: low ceiling)
        if not best and not sweep(S, x, y, ref + 1, x, y, ref + 1 + lift) then
            for _, deg in ipairs({ 180, 135, 225, 90, 270, 45, 315, 0 }) do      -- behind him first
                local r = math.rad((tonumber(st.yaw) or 0) + deg)
                local c, s, z = math.cos(r), math.sin(r), ref + lift
                local got = bad and bad[deg] and 0 or sweep(S, x, y, z, x + c * 90, y + s * 90, z)
                local free = got and got - 8 or 90
                if free >= 50 and free > (best and best.free + 10 or 0) then
                    local d = sweep(S, x + c * free, y + s * free, z, x + c * free, y + s * free, ref - 60)
                    if d then best = { x = x + c * free, y = y + s * free, z = z - d + 2, floor = true, fits = true, free = free, hh = hh, x0 = x, y0 = y, z0 = z, deg = deg } end
                end
                if best and best.free >= 80 then break end
            end
        end
    end
    return best or { x = x, y = y, z = d0 and ref + 2 or z0, floor = d0 ~= nil, own = true, fits = true, hh = hh }
end
-- is there something under us to stand on? Also when only the game's own walking says so (LIVE Chapter 2: the floor of some vents is
-- invisible and blocks nothing but the player)
function Game.tpx.under(l)
    if Game.tp_floor(l.X, l.Y, l.Z) then return true end
    local cm = Game.pawn.CharacterMovement
    return game_time - (Tp and Tp.hold_at or 0) > 0.3 and tonumber(cm.MovementMode) == 1 and valid(Game.pawn.BasedMovement.MovementBase)
end
function Game.tpx.spot(st)
    local ok, r = pcall(Game.tpx.find, st)
    if ok and r then return r end
    if not ok then log("teleport: spot search failed: %s", tostring(r)) end
    return { x = st.x, y = st.y, z = st.z + 2, floor = Game.tp_floor(st.x, st.y, st.z), own = true, fits = true }
end
-- our own crouch (before a teleport into a vent) / up again: the engine's (Chapters 3-5) and Chapter 2's only get up where there is
-- room, Chapter 1's (LIVE) stands up into the ceiling: there we look first. true = no room yet, ask again
function Game.tpx.crouch(on)
    local p = Game.pawn
    if CHAPTER == 1 then
        if on then if p.IsCrouching ~= true then p["Start Crouch"](p) end return end
        if p.IsCrouching ~= true then return end
        local cap, l = p.CapsuleComponent, p:K2_GetActorLocation()
        local S = { ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"), pawn = p, prof = FName("Pawn"),
            r = cap:GetScaledCapsuleRadius() - 1, h = cap:GetScaledCapsuleHalfHeight() - 1, skip = { p } }
        if Game.tpx.sweep(S, l.X, l.Y, l.Z + 1, l.X, l.Y, l.Z + 100) then return true end
        p["End Crouch"](p)
    elseif CHAPTER == 2 then p["Wants To Crouch?"] = on == true           -- (its own crouch: 88 -> 40 in 0.3 s)
    elseif CHAPTER >= 3 then if on then p:Crouch(false) else p:UnCrouch(false) end end
end
-- the last metre is walked by the real body (sweep = stops at whatever really blocks it), friends' solid bodies out of the way meanwhile
-- (LIVE Chapter 2: its player is a collision type of its own, some things block only that) - stopped early: the next direction, 4 at most
function Game.tpx.go(pawn, sp, st)
    local bad = {}
    for try_n = 1, 4 do
        pawn:K2_SetActorLocation({ X = sp.x0 or sp.x, Y = sp.y0 or sp.y, Z = sp.z0 or sp.z }, false, POUT(), true)
        if not sp.x0 then return sp end
        for _, q in pairs(Puppets) do
            for _, k in ipairs({ "solid", "boost" }) do
                local a = q.f2 and q.f2[k]
                if valid(a) and q.f2[k .. "_coll"] then a:SetActorEnableCollision(false); q.f2[k .. "_coll"] = nil end      -- (nil: Cab switches it on again next frame)
            end
        end
        pawn:K2_SetActorLocation({ X = sp.x, Y = sp.y, Z = sp.z0 }, true, POUT(), true)
        local l = pawn:K2_GetActorLocation()
        local far = math.sqrt((l.X - sp.x0) ^ 2 + (l.Y - sp.y0) ^ 2)
        if far >= 50 or try_n == 4 then
            pawn:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = sp.z }, true, POUT(), true)
            sp.x, sp.y = l.X, l.Y
            return sp
        end
        bad[sp.deg] = true
        sp = Game.tpx.find(st, bad) or sp
    end
end
local function tp_place(st, sp)
    local pawn = Game.pawn
    if not valid(pawn) then return end
    sp = sp or Game.tpx.spot(st)
    Game.mv.free(pawn)
    local ok, r = pcall(Game.tpx.go, pawn, sp, st)
    if not ok then log("teleport: %s", tostring(r)) else sp = r or sp end
    local x, y, z = sp.x, sp.y, sp.z
    pcall(function() pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
    local d = math.sqrt((x - st.x) ^ 2 + (y - st.y) ^ 2)
    if d < 78 then Game.tpx.own_at = game_time end               -- (inside the friend's solid body: off until we stepped out, Cab.solid)
    log("teleport: %s, %.0f cm from the friend, floor %s", sp.own and "his own spot" or "beside him", d, tostring(sp.floor))
    -- 1.9.0 (Chapter 5): the game streams areas in by itself, so the floor at the friend can be missing (or have
    -- no collision yet) for a moment after we land: hold us there without gravity until there is floor
    if (CHAPTER == 5 or CHAPTER == 2 or not sp.floor) and Tp then
        local cm = try(function() return pawn.CharacterMovement end)
        if valid(cm) then
            if Tp.grav == nil then Tp.grav = try(function() return cm.GravityScale end) or 1.0 end
            pcall(function() cm.GravityScale = 0 end)
            Tp.hold_at, Tp.hold_x, Tp.hold_y, Tp.hold_z, Tp.floor_n = game_time, x, y, z, 0
        end
    end
end
-- 1.9.0: gravity back after a Chapter 5 hold (every way a teleport ends goes through here)
function Game.tp_release()
    if Tp and Tp.grav ~= nil then
        local g = Tp.grav
        pcall(function() Game.pawn.CharacterMovement.GravityScale = g end)
        Tp.grav, Tp.hold_at = nil, nil
    end
end

-- (place 12-22) no floor there: back to where the teleport started (standing on something that moved on meanwhile - a cable car: with it)
function Game.tpx.back()
    local f, b = Tp.from, Tp.fb
    log("teleport: no floor at the friend - back to where you were")
    tp_say("No floor at the friend yet - you were put back. Try F6 again in a moment.")
    local c = b and try(StaticFindObject, b.path)              -- (by name: the thing may have been streamed out meanwhile)
    if valid(c) then
        local l = c:K2_GetComponentLocation()
        f = { X = f.X + l.X - b.X, Y = f.Y + l.Y - b.Y, Z = f.Z + l.Z - b.Z }
    end
    Game.tp_release()
    pcall(function() Game.pawn:K2_SetActorLocation({ X = f.X, Y = f.Y, Z = f.Z + 20 }, false, POUT(), true) end)
    pcall(function() Game.pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
    Tp = nil
end
table.insert(Handlers.unload, function() Game.tpx.up_at = nil; if Tp then Tp.fb = nil end end)
-- (core 12-18, "after a death 20 s+ loading": noku died, the game reloaded at his own checkpoint, then F6 to sleep (checkpoint 32)
-- restarted the whole level a second time. F6 while dead now only saves the furthest friend's checkpoint: the game's own
-- death reload starts there - one load. A friend who is not further: as before (F6 after the respawn).)
function Game.dead_follow()
    local P2 = _G.PoppyCoop
    if not (P2 and P2.cp_info and P2.respawn_at_cp) then return false end
    local _, mine = P2.cp_info()
    local best, bst
    for id, pl in pairs(Net.players) do
        local st = id ~= BUDDY_ID and id ~= PLAY_ID and tp_target(id)
        if st and st.cp and st.cp > (mine or -1) and (not bst or st.cp > bst.cp) then best, bst = id, st end
    end
    if not best then return false end
    if Game.dead_cp == bst.cp then return true end                -- (pressed twice)
    -- (review 12-19: not for a friend on the train: tp_refuse only answers "boarding..." for a dead player. Save the checkpoint, F6 after the respawn boards)
    local rides = tostring(Net.players[best].state or ""):find(" Y=BP_Train", 1, true)
    if P2.tp_refuse and not rides then
        local okr, why = pcall(P2.tp_refuse, best, bst.cp)
        if okr and why then tp_say(why); return true end
    end
    local ok, r = pcall(P2.respawn_at_cp, bst.cp, true)
    if not (ok and r) then return false end
    Game.dead_cp = bst.cp
    local name = Net.players[best].name or ("player " .. best)
    tp_say(("You respawn at %s's checkpoint (%d)"):format(name, bst.cp))
    Follow = { name = name, phase = "restart", t = game_time + 20 }   -- (after the respawn: to the friend, as F6 does; the unload starts it)
    return true
end
-- Start a teleport: pick the friend, then tp_tick loads their area first and teleports when it's there.
local function teleport_to_friend(want, auto)
    if not valid(Game.pawn) then return end
    -- one teleport at a time, at most one per second: a held F6 (key repeat) teleported ~10 times a second and
    -- loaded areas over and over (a Chapter 2 crash report, 1.6.3)
    if CHAPTER == 5 and Tp and not auto and game_time - (Net.tp_at or 0) >= 1 then TpReq = want; return end   -- (ch5 12-24: "F6 again: to Ann in level 9" was pressed while the last teleport still watches the floor: right after it)
    if Tp or (Net.tp_at and game_time - Net.tp_at < 1) then return end
    Net.tp_at = game_time
    -- Chapter 2: a dead player is not teleported (the body hung in the air at the friend until the respawn)
    if CHAPTER == 2 and Game.dead then
        local okd, done = false, false
        if not auto then okd, done = pcall(Game.dead_follow) end
        if not auto and not (okd and done) then tp_say("You are dead - F6 works again after the respawn") end
        return
    end
    if CHAPTER == 2 and Game.mv.wait and game_time - Game.mv.wait > 10 and not auto and Game.mv.respawn("F6 on a stuck loading screen") then return end
    local ids = {}
    for id, pl in pairs(Net.players) do
        local name_ok = type(want) ~= "string" or (pl.name or ""):lower() == want:lower()
        if id ~= BUDDY_ID and id ~= PLAY_ID and name_ok and tp_target(id) then ids[#ids + 1] = id end
    end
    if CHAPTER == 5 and not auto then                            -- (ch5 12-23) a friend in another level: F6 loads it (coop_ch5w)
        local W5 = (_G.PoppyCoop or {}).W5
        local ok5, r5 = pcall(function() return W5.T5.press(want, ids) end)
        if not ok5 then log("level teleport: %s", tostring(r5)) elseif r5 then return end
    end
    if #ids == 0 then
        local P3 = _G.PoppyCoop
        if CHAPTER == 3 and P3 and P3.ch3_area_tp and not auto then
            for id, pl in pairs(Net.players) do
                local name_ok = type(want) ~= "string" or (pl.name or ""):lower() == want:lower()
                local st = id ~= BUDDY_ID and id ~= PLAY_ID and name_ok and pl.state and parse_state(pl.state)
                if st and st.map ~= Game.map and st.map ~= "?" and (st.flags & 16) == 0 then
                    local ok, r = pcall(P3.ch3_area_tp, pl.name or ("player " .. id), st.map)
                    if not ok then log("area teleport: %s", tostring(r)) elseif r then return end
                end
            end
        end
        tp_say(type(want) == "string" and ("No player named " .. want .. " to teleport to")
            or "Nobody to teleport to (others are dead, loading or in another map)")
        return
    end
    -- (core 12-18, 4 players: F6 went to the lowest player number first - an AFK friend far behind at Wack-A-Wuggy -
    -- "tp is weird with many players". Now the first press goes to whoever is furthest (checkpoint), active players
    -- (moved in the last 90 s) before idle ones, then the one with most friends around; pressing again within 20 s
    -- goes to the next one in that order.)
    local R = Game.tprank or {}
    Game.tprank = R
    local function score(id)
        local st = tp_target(id)
        local near = 0
        for o, opl in pairs(Net.players) do
            local s2 = o ~= id and opl.state and parse_state(opl.state)
            if s2 and st and (s2.x - st.x) ^ 2 + (s2.y - st.y) ^ 2 < 3000 * 3000 then near = near + 1 end
        end
        local idle = R[id] and R[id].t and game_time - R[id].t > 90
        -- (ch2 12-24, LIVE: "press F6 to get on" went to the third player on the platform) whoever rides the train comes first while we do not
        local P4 = _G.PoppyCoop
        local ride = CHAPTER == 2 and P4 and P4.TrainGo and P4.TrainGo.last ~= true and tostring(Net.players[id].state or ""):find(" Y=BP_Train", 1, true)
        -- (LIVE 12-24: F6 put a player alone on the train - the "rider" had been in the main menu for 10 minutes) silent friends come last
        local age = CHAPTER == 2 and game_time - (Net.players[id].state_time or -100) or 0
        return ((st and st.cp) or -1) * 100 + (idle and 0 or 50) + near + (ride and age < 5 and 10000 or 0) - (age > 20 and 5000 or 0)
    end
    local sc = {}
    for _, id in ipairs(ids) do sc[id] = score(id) end
    table.sort(ids, function(a, b) if sc[a] ~= sc[b] then return sc[a] > sc[b] end return a < b end)
    local pick = ids[1]
    if TpLast and Game.tp_last_at and game_time - Game.tp_last_at < 20 and not auto then
        for i, id in ipairs(ids) do if id == TpLast then pick = ids[i % #ids + 1]; break end end
    end
    TpLast, Game.tp_last_at, Game.tp_pick = pick, game_time, pick
    local name = Net.players[pick].name or ("player " .. pick)
    local P2 = _G.PoppyCoop
    local st = tp_target(pick)
    if (CHAPTER == 2 or CHAPTER == 5) and st and P2 and P2.tp_refuse then     -- (coop_world: passed chase section, moving train; coop_ch5w: friend in a cutscene)
        local okr, why = pcall(P2.tp_refuse, pick, st.cp)
        if okr and why then tp_say(why); return end
    end
    if CHAPTER == 2 and not Follow and st and st.cp and P2 and P2.cp_info and P2.respawn_at_cp then
        local _, mine = P2.cp_info()
        if st.cp > mine then
            Follow = { name = name, phase = "restart", t = game_time }
            tp_say(("Loading %s's checkpoint (%d)..."):format(name, st.cp))
            local ok, r = pcall(P2.respawn_at_cp, st.cp)
            if ok and r then return end
            log("follow: respawn failed (%s), teleporting directly", tostring(r))
            Follow = nil
        end
    end
    Tp = { id = pick, name = name, phase = "load", t0 = game_time, tries = 0,
           from = try(function() return Game.pawn:K2_GetActorLocation() end) }
    pcall(function()
        local b = Game.pawn.BasedMovement.MovementBase
        local l = valid(b) and b:K2_GetComponentLocation()
        if l then Tp.fb = { path = b:GetFullName():match("^%S+ (.+)$"), X = l.X, Y = l.Y, Z = l.Z } end
    end)
    tp_say("Loading " .. name .. "'s area...")
    do local P0 = _G.PoppyCoop; if P0 and P0.hush then P0.hush(CHAPTER == 1 and 8 or 3) end end   -- 1.7.7: 8 -> 3 s (presses were lost)   -- areas change now: hooks stay quiet (P.Quiet)
end

-- (core 12-20, "pulled to the Mommy end, fell out of bounds: the area was not loaded at mine"): after the follow's restart our player
-- stands at the friend's checkpoint while its area may still be loading: held there (no gravity) until there is floor under him
-- 3 checks in a row, at most 20 s (then F6's own load + floor check takes over). true = still holding
function Game.mv.spawn_hold(F)
    if CHAPTER ~= 2 or F.held then return false end
    -- first the game's own spawn at the checkpoint (LIVE up to 7 s after the load; the old fixed 3 s teleported before it on a slow PC)
    local P2 = _G.PoppyCoop
    if F.load_at and (P2.SpawnAt or -100) < F.load_at and game_time - F.load_at < 20 then return true end
    local pawn = Game.pawn
    local cm = pawn.CharacterMovement
    local l = pawn:K2_GetActorLocation()
    local h = F.hold
    if h and F.hold_ad ~= pawn:GetAddress() then h = nil end
    if not h then
        local g = tonumber(cm.GravityScale) or 1
        h = { x = l.X, y = l.Y, z = l.Z, g = g > 0 and g or 1, t = game_time, n = 0, at = -1 }
        F.hold, F.hold_ad = h, pawn:GetAddress()
    end
    if game_time - h.at < 0.1 then return true end
    h.at = game_time
    local d2 = (l.X - h.x) ^ 2 + (l.Y - h.y) ^ 2
    if d2 > 300 * 300 or l.Z > h.z + 300 then h.x, h.y, h.z, h.n = l.X, l.Y, l.Z, 0 end       -- (the game put us at its checkpoint only now)
    local floor = Game.mv.floor_z(h.x, h.y, h.z + 20, 600)
    h.n = floor and h.n + 1 or 0
    if h.n >= 3 or game_time - h.t > 20 then
        F.held = true
        if h.off then
            if l.Z < h.z - 30 then pawn:K2_SetActorLocation({ X = h.x, Y = h.y, Z = h.z }, false, POUT(), true) end
            cm.Velocity = { X = 0, Y = 0, Z = 0 }
            cm.GravityScale = h.g
            log("follow: %s after %.1f s", floor and "floor loaded, let go" or "still no floor, going on", game_time - h.t)
        end
        return false
    end
    if not floor then
        if not h.off then h.off = true; log("follow: no floor at the checkpoint yet - holding"); tp_say("Loading the area...") end
        cm.GravityScale = 0
        cm.Velocity = { X = 0, Y = 0, Z = 0 }
        if l.Z < h.z - 30 then pawn:K2_SetActorLocation({ X = h.x, Y = h.y, Z = h.z }, false, POUT(), true) end
    end
    return true
end
local function follow_tick()
    if not Follow then return end
    if Follow.phase == "restart" then
        if game_time - Follow.t > FOLLOW_TIMEOUT then log("follow: no respawn happened"); Follow = nil end
        return
    end
    if not valid(Game.pawn) or Game.loading then Follow.t = nil; return end
    Follow.t = Follow.t or game_time
    if Game.mv.spawn_hold(Follow) then Follow.t = game_time; return end
    if game_time - Follow.t < FOLLOW_SETTLE then return end
    local name = Follow.name
    Follow = nil
    teleport_to_friend(name)
end
table.insert(Handlers.unload, function() if Follow then Follow.phase, Follow.t, Follow.load_at = "loading", nil, game_time end end)
table.insert(Handlers.unload, function() if CHAPTER == 2 then Tp, Game.mv.pull = nil, nil end end)
-- coop_world: a friend just finished a chase we are still in -> follow them (same as F6)
_G.PoppyCoop_follow = function(id)
    local pl = Net.players[id]
    if pl and pl.name and not Follow and not Tp then teleport_to_friend(pl.name) end
end

function Game.tp_busy() return Tp ~= nil or Follow ~= nil end
local function tp_tick()
    if Game.tpx.up_at and game_time > Game.tpx.up_at then Game.tpx.up_at = nil
        if valid(Game.pawn) then
            local ok, again = pcall(Game.tpx.crouch, false)
            if ok and again then Game.tpx.up_at = game_time + 0.5 end
        end
    end
    if not Tp then return end
    local st = tp_target(Tp.id)
    if not st or not valid(Game.pawn) or (CHAPTER == 2 and Game.dead) then Game.tp_release(); tp_say("Teleport cancelled"); Tp = nil; return end
    local P2 = _G.PoppyCoop
    if Tp.phase == "load" then
        local ready, pending, which = true, 0, ""
        if P2 and P2.level_prep then
            local ok, r, n, w = pcall(P2.level_prep, Tp.id)
            if ok then ready, pending, which = r, n, w else log("teleport: level_prep error %s", tostring(r)) end
        end
        -- 1.7.7: no load pacing while teleporting (all of the friend's areas at once), and wait until there is
        -- really floor next to the friend (top-level areas loaded is not enough: the floor can be in a sub-area)
        if P2 and P2.LoadPace then P2.LoadPace.next_at, P2.LoadPace.quiet_until = 0, 0 end
        if ready and game_time - (Tp.fl_at or 0) < 0.25 then return end   -- floor traces 4x a second, not every frame
        Tp.fl_at = game_time
        local sp = nil
        if ready then
            -- (place 12-22) the friend rides a cable car: ours goes to where his is first, st = his spot inside ours (coop_ch3)
            if P2 and P2.tp_ride then
                local ok, r = pcall(P2.tp_ride, Tp.id, st)
                if not ok then log("teleport: ride %s", tostring(r)) end
                if ok and r == "area" then Game.tp_release(); Tp = nil; return end
            end
            sp = Game.tpx.spot(st)
            -- he is crouched in a vent, too low for us standing: crouch first, then go
            if not sp.fits and (st.flags & 1) ~= 0 and (sp.hh or 0) > 60 and Game.tpx.crouch and game_time - (Tp.low_at or game_time) < 2 then
                Tp.low_at = Tp.low_at or game_time
                pcall(Game.tpx.crouch, true)
                Game.tpx.up_at = game_time + 3
                return
            end
            if not sp.floor then ready, which = false, "floor" end
        end
        if not ready and game_time - Tp.t0 < TP_LOAD_WAIT then return end
        -- Chapter 2: everything is loaded but there is no floor at the friend in OUR world (they stand on a train / lift that is
        -- somewhere else here, or they are falling): never jump into the void (12-17 18:30-18:32: fell through, flew over the map)
        if CHAPTER == 2 and not ready then
            log("teleport: refused, %d area(s) loading, missing: %s", pending, tostring(which))
            tp_say(("Can't get to %s right now - no floor there yet. Try again in a moment."):format(Tp.name))
            Game.tp_release()
            Tp = nil
            return
        end
        if not ready then log("teleport: %d area(s) still loading, teleporting anyway: %s", pending, tostring(which)) end
        tp_place(st, sp)
        if Tp.low_at then Game.tpx.up_at = game_time + 0.8 end      -- (the vent's ceiling keeps us down; in the open we get up)
        Tp.phase, Tp.t1, Tp.z = "guard", game_time, st.z
        if Tp.tries == 0 then tp_say("Teleported to " .. Tp.name) end
        if CHAPTER == 2 then Game.mv.wait, Game.mv.tries = nil, nil end      -- (12-20, live: we play, so the reload did work - "stuck" threw us back a minute later)
        return
    end
    -- 1.9.0 (Chapter 5): held without gravity - let go once there is floor under us 3 checks in a row (or 4 s)
    if Tp.hold_at then
        if game_time - (Tp.hc_at or 0) >= 0.15 then
            Tp.hc_at = game_time
            local here = try(function() return Game.pawn:K2_GetActorLocation() end)
            pcall(function() Game.pawn.CharacterMovement.Velocity = { X = 0, Y = 0, Z = 0 } end)
            if here and try(Game.tpx.under, here) then Tp.floor_n = Tp.floor_n + 1 else Tp.floor_n = 0 end
            if here and here.Z < Tp.hold_z - 150 then     -- slid/pushed down anyway: back up
                pcall(function() Game.pawn:K2_SetActorLocation({ X = Tp.hold_x, Y = Tp.hold_y, Z = Tp.hold_z }, false, POUT(), true) end)
            end
        end
        -- 1.9.4: each retry holds longer - the floor answers the check before the player can stand on it (seen in
        -- logs: let go after 0.45 s, then a 2.5 m fall, again and again): 0.45 s, 1.05 s, 1.65 s ... / 4 s, 6 s, 8 s ...
        if Tp.floor_n >= 3 + 4 * Tp.tries or game_time - Tp.hold_at > 4 + 2 * Tp.tries then
            if CHAPTER ~= 5 and Tp.floor_n == 0 and Tp.from then return Game.tpx.back() end      -- (never let go over nothing)
            Game.tp_release()
            Tp.t1 = game_time                               -- the fall guard starts now
        end
        return
    end
    -- guard: falling far below the friend means the floor wasn't there yet - put us back on it
    local z = try(function() return Game.pawn:K2_GetActorLocation().Z end)
    local fall = CHAPTER == 5 and 250 or TP_FALL           -- 1.9.0: Chapter 5 catches a fall sooner (floors are closer)
    local max_tries = CHAPTER == 5 and 5 or 3
    local low = math.min(Tp.z, st.z)                       -- (place 12-22: he may ride down meanwhile, we with him)
    if z and z < low - fall and Tp.tries < max_tries then
        Tp.tries = Tp.tries + 1
        log("teleport: fell through (z %.0f vs %.0f), placing again (%d)", z, Tp.z, Tp.tries)
        tp_place(st)
        Tp.phase, Tp.t0 = "load", game_time - TP_LOAD_WAIT + 1.5   -- short re-check, then place again
        return
    end
    -- 1.7.7: still falling after 3 tries: back to where the teleport started instead of falling out of the map
    if z and z < low - fall and Tp.from then
        return Game.tpx.back()
    end
    if game_time - Tp.t1 > TP_GUARD then Game.tp_release(); Tp = nil end
end
-- Ping (default T): marks the spot you look at for everyone - a red "! name" for 6 s and a message with the
-- distance. Line trace from the camera (UE4SS fills the HitResult out-parameter table).
local Ping = { req = false, list = {}, TIME = 10, RANGE = 6000 }  -- list: { t = remove time, x, y, z }; RANGE in cm
function Ping.ping_popup(msg, kind, name)
    local P2 = _G.PoppyCoop
    if P2 and P2.popup then pcall(P2.popup, msg, kind, name) end
end
-- 1.7.8: pings only show on the minimap / big map (red dot) - no text marker in the world any more
function Ping.ping_spawn(name, x, y, z)
    Ping.list[#Ping.list + 1] = { name = name, t = game_time + Ping.TIME, x = x, y = y, z = z }
end
function Ping.ping_target()
    local pawn = Game.pawn
    local pc = valid(pawn) and try(function() return pawn:GetController() end)
    local cm = pc and try(function() return pc.PlayerCameraManager end)
    if not valid(cm) then return nil end
    local loc, rot = cm:GetCameraLocation(), ROTIN(cm:GetCameraRotation())
    local mml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local f = mml:GetForwardVector(rot)
    local a = { X = loc.X + f.X * 40, Y = loc.Y + f.Y * 40, Z = loc.Z + f.Z * 40 }
    local b = { X = loc.X + f.X * Ping.RANGE, Y = loc.Y + f.Y * Ping.RANGE, Z = loc.Z + f.Z * Ping.RANGE }
    local hit = POUT()
    local ok = try(function() return ksl:LineTraceSingle(pawn, a, b, 0, false, { pawn }, 0, hit, true,
        { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0) end)
    local p = ok == true and hit.ImpactPoint or b
    return p.X, p.Y, p.Z
end
function Ping.do_ping()
    if not valid(Game.pawn) then return end
    local x, y, z = Ping.ping_target()
    if not x then return end
    Ping.ping_spawn(tostring(Config.name or "you"), x, y, z)
    if Coop.active() then Coop.send_event("ping", ("%.0f %.0f %.0f %s"):format(x, y, z, Game.map)) end
end
function Ping.pings_tick()
    for i = #Ping.list, 1, -1 do
        if game_time > Ping.list[i].t then table.remove(Ping.list, i) end
    end
end
-- 1.8.5: the spectator camera too - after a death reload it belongs to the freed old world, and
-- spectate_end() called valid() on it (IsValid on a freed object crashes UE4SS: player crash report)
table.insert(Handlers.unload, function() Ping.list = {}; Ping.spec = nil end)
table.insert(Handlers.unload, function() H2.c1.at, H2.c1.list, H2.c1.pw_at, H2.c1.on = -100, {}, -100, {} end)   -- (old level's poles)   -- positions belong to the old level
_G.PoppyCoop_ping = function() Ping.req = true end          -- console/dev
-- chat (default Y): opens the chat menu (coop_extra UI): 1-8 send a quick phrase, or type a text + Enter.
-- Event "chat": "<n>" = quick phrase n, "t:<text>" = typed text. Everyone gets it in the message feed and it
-- floats above the sender's figure for a few seconds. Without the UI, Y cycles the phrases (sent 1.5 s after
-- the last press) like before.
Ping.PHRASES = { "Come here!", "Wait for me!", "Help!", "Follow me!", "Go ahead, I follow", "Over here!", "Thanks!", "Sorry!" }
Ping.TEXT_MAX = 120                                  -- (never cut inside a UTF-8 character)
function Ping.cut(t, n)
    if #t <= n then return t end
    while n > 0 and (t:byte(n + 1) or 0) & 0xC0 == 0x80 do n = n - 1 end
    return t:sub(1, n)
end
function Ping.clean(t) return Ping.cut((tostring(t or ""):gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")), Ping.TEXT_MAX) end
function Ping.chat_press()
    local P2 = _G.PoppyCoop
    if P2 and P2.chat_toggle and P2.UI and P2.UI.state ~= "off" then P2.chat_toggle(); return end
    Ping.chat_pick = ((Ping.chat_pick or 0) % #Ping.PHRASES) + 1
    Ping.chat_at = game_time + 1.5
    Ping.ping_popup(("Say: %s  (Y = next)"):format(Ping.PHRASES[Ping.chat_pick]), "me")
end
-- in-game settings and actions as chat commands ("/solid off", "/tp LuJo", "/help"); session only - the
-- launcher writes config.txt again on the next start
Ping.CMDS = {
    solid = { key = "boost", desc = "friends are solid / stand on them" },
    footsteps = { key = "footsteps", desc = "friends' footsteps" },
    follow = { key = "auto_follow", desc = "follow out of chases" },
    respawn = { key = "respawn_at_friend", desc = "respawn at a friend" },
}
local function cfg_on(v) return not (v == false or v == "false") end
function Ping.command(text)
    local cmd, arg = text:match("^/(%S+)%s*(.-)%s*$")
    cmd = (cmd or ""):lower()
    local function say(m) Ping.ping_popup(m, "me") end
    if cmd == "help" or cmd == "" then
        say("/tp [name]  /stats  /report  /solid  /footsteps  /follow  /respawn  /spectate  /grabfriend  (on/off)")
        return
    end
    if cmd == "tp" then TpReq, Game.tp_auto = arg ~= "" and arg or true, false; return end
    if cmd == "stats" or cmd == "status" then Game.status_req = true; return end
    if cmd == "report" then
        local f = io.open(MOD_DIR .. "\\bugreport.txt", "w")
        if not f then say("Couldn't write bugreport.txt"); return end
        f:write(("PoppyCoop %s bug report, map %s, room players %d\n"):format(VERSION, tostring(Game.map), Net.npeers or 0))
        for k = 1, #Net.rec do
            local l = Net.rec[(Net.rec_i + k - 1) % #Net.rec + 1]
            if l then f:write(l, "\n") end
        end
        f:close()
        say("bugreport.txt written - the launcher's \"Show game log\" puts it in the report zip")
        return
    end
    local c = Ping.CMDS[cmd]
    if not c then say("Unknown command - /help lists them"); return end
    local cur = cfg_on(Config[c.key])
    if c.key == "respawn_at_friend" then cur = Config[c.key] == true or Config[c.key] == "true" end
    local new
    if arg == "on" then new = true elseif arg == "off" then new = false else new = not cur end
    Config[c.key] = new
    say(("%s: %s (this session)"):format(c.desc, new and "on" or "off"))
end
-- spectator: while you are dead, the camera watches the nearest friend from behind (until the game respawns
-- you - its restart sets the view back to your new player). config spectate=false / "/spectate off" turns it off.
Ping.CMDS.spectate = { key = "spectate", desc = "watch a friend while dead" }
function Ping.spectate_end()
    local sp = Ping.spec
    Ping.spec = nil
    if sp and valid(sp.cam) then
        -- Chapter 3 respawns the same player (no restart that resets the view): give the view back to it first
        if CHAPTER == 3 and valid(Game.pawn) then
            local pc = Game.pawn:GetController()
            if valid(pc) then pc:SetViewTargetWithBlend(Game.pawn, 0, 0, 0, false) end
        end
        pcall(function() sp.cam:K2_DestroyActor() end)
    end
end
function Ping.spectate_tick()
    if Config.spectate == false or Config.spectate == "false" then return end
    if not Game.dead then Ping.spectate_end(); return end
    -- round 8: no spectator camera where a module says so (CH3 Final / CatNap fight: the game's own death flow
    -- must reload the checkpoint - b7 runs 2 + 6 stayed in spectate with the fight running; coop_boss3)
    local PC0 = _G.PoppyCoop
    if PC0 and PC0.no_spectate and PC0.no_spectate() then Ping.spectate_end(); return end
    local sp = Ping.spec
    if not sp then sp = { t0 = game_time }; Ping.spec = sp end
    if game_time - sp.t0 < 1.5 then return end            -- let the death animation play first
    local my = valid(Game.pawn) and try(function() return Game.pawn:K2_GetActorLocation() end)
    local best, bd
    for id, pl in pairs(Net.players) do
        local st = id < 900 and pl.state and parse_state(pl.state)
        if st and st.map == Game.map and (st.flags & 16) == 0 then
            local d = my and ((st.x - my.X) ^ 2 + (st.y - my.Y) ^ 2) or 0
            if not bd or d < bd then best, bd = st, d end
        end
    end
    if not best then return end
    local pc = try(function() return Game.pawn:GetController() end) or SafeUE.player_controller()
    if not valid(pc) then return end
    if not valid(sp.cam) then
        local cls = StaticFindObject("/Script/Engine.CameraActor")
        local world = UEHelpers.GetWorld()
        if not (valid(cls) and valid(world)) then return end
        sp.cam = try(function() return world:SpawnActor(cls, { X = best.x, Y = best.y, Z = best.z + 150 }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
        if not valid(sp.cam) then return end
        pcall(function() pc:SetViewTargetWithBlend(sp.cam, 0.6, 0, 0, false) end)
        local ahead, P3k = false, _G.PoppyCoop   -- (core 12-18: F6 while dead = respawn at the furthest friend's checkpoint)
        do
            local P3 = _G.PoppyCoop
            local mine = CHAPTER == 2 and P3 and P3.cp_info and select(2, P3.cp_info()) or nil
            for id in pairs(mine and Net.players or {}) do local s3 = tp_target(id); if s3 and s3.cp and s3.cp > mine then ahead = true end end
        end
        Ping.ping_popup(ahead and ("watching your friend until you respawn - %s: respawn at your friend's checkpoint"):format(tostring((P3k and P3k.KB or {}).teleport or "F6"))
            or "watching your friend until you respawn", "me")
    end
    -- 2.6 m behind and 1.2 m above the friend, looking at their head
    local yaw = math.rad(best.yaw or 0)
    local cx, cy, cz = best.x - math.cos(yaw) * 260, best.y - math.sin(yaw) * 260, best.z + 120
    local dx, dy, dz = best.x - cx, best.y - cy, (best.z + 40) - cz
    local rot = ROT(math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy))), math.deg(math.atan(dy, dx)), 0)
    pcall(function() sp.cam:K2_SetActorLocationAndRotation({ X = cx, Y = cy, Z = cz }, rot, false, POUT(), true) end)
end
-- (core 12-20, "i swing uncontrollably fast, only after the Statues"): the game's own swing: rope and pull are forces worked out once per
-- frame. On long frames (measured with real input on SwingHandles_2: 12-20 fps, so also every hitch) they overshoot: 2750-4370 cm/s up
-- and down instead of at most 1210 (35-50 fps, with and without the mod), and a pull up throws the player down. While he swings, a frame
-- longer than SWING_DT gets a heavier player (force / mass = the same push as at 1/SWING_DT fps; gravity does not change): measured
-- 1126 cm/s at 12 fps, the pull ends as high as at 50 fps. SWING_MAX is only the net below it. Normal frames: nothing is touched.
Game.mv.SWING_DT, Game.mv.SWING_MAX = 0.03, 1300
function Game.mv.swing_tick(dt)
    local M, pawn = Game.mv, Game.pawn
    local on = try(function() return pawn["Currently Rope Swinging"] end) == true
    if on then M.sw_at = game_time elseif not M.sw_at then return end
    local cm = pawn.CharacterMovement
    local ad = pawn:GetAddress()
    if M.sw_ad ~= ad then M.sw_ad, M.sw_mass, M.sw_set = ad, tonumber(cm.Mass) or 100, nil end      -- (a new pawn has its own mass)
    if on then                                            -- (the engine's own frame time: our dt is 16 ms after a frame over 0.5 s)
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        dt = gs and tonumber(try(function() return gs:GetWorldDeltaSeconds(pawn) end)) or dt
    end
    local want = on and M.sw_mass * math.max(1, (dt or 0) / M.SWING_DT) or M.sw_mass
    if want ~= (M.sw_set or M.sw_mass) then cm.Mass, M.sw_set = want, want end
    if not on and game_time - M.sw_at > 0.3 then M.sw_at, M.sw_v = nil, nil; return end
    local v = cm.Velocity
    local x, y, z = v.X, v.Y, v.Z
    local sp = math.sqrt(x * x + y * y + z * z)
    local lim = math.max(M.SWING_MAX, (M.sw_v or sp) + 1500 * math.min(dt or 0, 0.1))               -- (a fall may go on getting faster)
    if sp > lim then
        cm.Velocity = { X = x / sp * lim, Y = y / sp * lim, Z = z / sp * lim }
        if game_time - (M.sw_log or -100) > 10 then M.sw_log = game_time; log("swing: the game threw us at %.0f cm/s (frame %.0f ms) - held at %.0f", sp, (dt or 0) * 1000, lim) end
        sp = lim
    end
    M.sw_v = sp
end
-- grab a friend (Chapter 2): when your launched hand reaches a friend's figure, you are pulled to them like
-- to a swing handle. Config grab_friend=false / "/grabfriend off" turns it off.
Ping.CMDS.grabfriend = { key = "grab_friend", desc = "pull yourself to a friend with the hand" }
-- 2026-12-17: one pull per shot (it was repeated every 1.5 s while the hand stayed out: faster and faster), never while
-- the hand holds something of the game (swinging on a handle next to a friend added our launch to the game's own pull),
-- and only as fast as the jump to the friend needs (PULL_MAX), with the speed taken out on arrival.
-- (grab 12-21, "high jump / double jump after pulling to a friend", log: "pull 8.2 m / 4.9 m / 4.9 m" 0.2 s apart): the 12-20 repeat of a
-- pull that stopped short launched again from where the player stood - against a door frame / wall (no way forward) that is three
-- jumps straight up, after a long pull that landed short it is a second hop. Now ONE arc that reaches the friend (faster up to
-- PULL_FAR on long pulls instead of a higher arc), never a second launch.
Ping.PULL_MAX, Ping.PULL_STOP, Ping.PULL_FAR = 900, 250, 1500
function Ping.pull_go(pawn, dx, dy, dz, d, c, n)
    local go = d - 90                                     -- land in front of them
    local t = math.max(0.3, math.min(0.9, go / Ping.PULL_MAX))           -- (0.9 s: at most ~1.7 m high; longer pulls go faster, not higher)
    local sp = math.min(Ping.PULL_FAR, go / t)
    -- (live 12-21: the game sets GravityScale 1.7 once the player is in the air and keeps it; the arc was worked out with 1.0 -> landed short)
    local g = 980 * math.max(1.7, tonumber(pawn.CharacterMovement.GravityScale) or 1)
    local vz = math.max(150, math.min(800, dz / t + g * t / 2))
    pawn:LaunchCharacter({ X = dx / d * sp, Y = dy / d * sp, Z = vz }, true, true)
    Game.mv.pull = { t = game_time, till = game_time + t + 0.2, x = c.x, y = c.y, z = c.z, n = n, sp = math.max(Ping.PULL_MAX, sp) }
    log("pull to a friend: %.1f m", d / 100)
end
function Ping.grab_tick()
    if CHAPTER ~= 2 then return end
    local pawn = Game.pawn
    local pl = Game.mv.pull
    if pl and Game.mv.holding(pawn) then Game.mv.pull, pl = nil, nil end   -- (fix 12-18: caught a real handle: the game's swing is not capped)
    if pl then                                            -- on the way: limit, then stop at the friend
        local me, v = pawn:K2_GetActorLocation(), pawn.CharacterMovement.Velocity
        local sp = math.sqrt(v.X * v.X + v.Y * v.Y)
        local there = game_time > pl.till or (pl.x - me.X) ^ 2 + (pl.y - me.Y) ^ 2 < 130 * 130
        local lim = there and Ping.PULL_STOP or (pl.sp or Ping.PULL_MAX)
        if game_time - pl.t > 0.05 and (sp > lim or (there and v.Z > 0)) then   -- (arrived: no speed up any more either)
            local k = sp > lim and lim / sp or 1
            pawn.CharacterMovement.Velocity = { X = v.X * k, Y = v.Y * k, Z = there and math.min(v.Z, 0) or v.Z }
        end
        if there then Game.mv.pull = nil end
    end
    if Config.grab_friend == false or Config.grab_friend == "false" then Ping.shot = nil; return end
    Ping.shot = Ping.shot or {}
    for _, h in ipairs(CH2_HANDS) do
        local a = try(function() return pawn[h.obj] end)
        local rig = a and valid(a) and try(function() local c = a["Hand Rig"]; return c:IsValid() and c or nil end)
        local hl = rig and try(function() return rig:K2_GetComponentLocation() end)
        local sh = Ping.shot[h.tag]
        -- (core 12-20, "nobody can pull to friends" = a 1.9.7 fault: figures are air for the game's hand, it flies THROUGH them at
        -- 40 m/s, so "the hand stood still at the figure" was never true. Now: the hand's way between two frames passes a
        -- figure on the way out = noted; the pull starts when the hand turns back (or stops) without having caught anything.
        -- "Attached To Object?" of the hand = it hangs on a swing handle / lever / door: never a pull (Hand Grabbed Obj stays false there))
        if not hl then Ping.shot[h.tag] = nil             -- the hand is back: the next shot may pull again
        else
            local me = pawn:K2_GetActorLocation()
            local d2 = math.sqrt((hl.X - me.X) ^ 2 + (hl.Y - me.Y) ^ 2 + (hl.Z - me.Z) ^ 2)
            if not sh then sh = { max = 0, x = me.X, y = me.Y, z = me.Z, at = game_time }; Ping.shot[h.tag] = sh end
            if sh.used then                                -- this shot is used up
            elseif try(function() return a["Attached To Object?"] end) == true then sh.used, sh.p = true, nil
            elseif d2 > sh.max + 5 then                    -- on the way out: does this frame's stretch pass a figure?
                local vx, vy, vz = hl.X - sh.x, hl.Y - sh.y, hl.Z - sh.z
                local l2 = vx * vx + vy * vy + vz * vz
                for _, p in pairs(sh.p and {} or Puppets) do
                    local c = p.cur
                    if c and p.tgt and (p.tgt.flags & 16) == 0 and l2 > 0 then
                        local k = math.max(0, math.min(1, ((c.x - sh.x) * vx + (c.y - sh.y) * vy + (c.z - sh.z) * vz) / l2))
                        local ex, ey, ez = sh.x + vx * k - c.x, sh.y + vy * k - c.y, sh.z + vz * k - c.z
                        if ex * ex + ey * ey < 70 * 70 and math.abs(ez) < 110 then sh.p = p; break end
                    end
                end
                sh.max, sh.x, sh.y, sh.z, sh.at = d2, hl.X, hl.Y, hl.Z, game_time
            elseif d2 < sh.max - 30 or game_time - sh.at > 0.12 then sh.turned = true end
        end
        if sh and sh.p and sh.turned then
            local c = sh.p.cur
            sh.p, sh.used = nil, true                     -- this shot is used up, whatever happens
            local me = pawn:K2_GetActorLocation()
            local dx, dy, dz = c.x - me.X, c.y - me.Y, c.z - me.Z
            local d = math.sqrt(dx * dx + dy * dy)
            if d > 150 and d < 4000 and math.abs(dz) < 400 and not Tp and not Game.dead and not Game.mv.holding(pawn) then
                Ping.pull_go(pawn, dx, dy, dz, d, c, 0)
            end
        end
    end
end
-- n: quick phrase number, or text: typed message
function Ping.say(n, text)
    if not n and type(text) == "string" and text:sub(1, 1) == "/" then return Ping.command(text) end
    local msg = n and Ping.PHRASES[n] or Ping.clean(text)
    if not msg or msg == "" then return end
    if Coop.active() then Coop.send_event("chat", n and tostring(n) or ("t:" .. msg)) end
    Ping.ping_popup(msg, "me", "You")
end
function Ping.chat_send()
    local i = Ping.chat_pick
    Ping.chat_pick = nil
    if i then Ping.say(i) end
end
Coop.on("chat", function(from, rest)
    rest = tostring(rest or "")
    local i = tonumber(rest)
    local msg = i and Ping.PHRASES[i] or (rest:sub(1, 2) == "t:" and Ping.clean(rest:sub(3))) or nil
    if not msg or msg == "" then return end
    local pl = Net.players[from]
    Ping.ping_popup(msg, "chat", pl and pl.name or "?")
    local p = Puppets[from]
    if p then
        p.say, p.say_until = (#msg > 40 and (Ping.cut(msg, 38) .. "...") or msg), game_time + 6
        -- emote with the quick phrases: thanks / sorry = a nod, come / help / over here = arms up
        local e = ({ [1] = "cheer", [3] = "cheer", [6] = "cheer", [7] = "nod", [8] = "nod", [5] = "nod" })[i or 0]
        if e then p.emote, p.emote_until = e, game_time + 1.2 end
    end
end)
Coop.on("pause", function(from, v)
    local pl = Net.players[from]
    if pl then pl.paused, pl.pause_at = v == "1" or nil, game_time end
end)
Coop.on("ping", function(from, rest)
    local x, y, z, map = rest:match("^(%-?%d+) (%-?%d+) (%-?%d+) (%S+)")
    if not x or map ~= Game.map or not valid(Game.pawn) then return end
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    local pl = Net.players[from]
    local name = pl and pl.name or "?"
    Ping.ping_spawn(name, x, y, z)
    local my = try(function() return Game.pawn:K2_GetActorLocation() end)
    local d = my and math.sqrt((my.X - x) ^ 2 + (my.Y - y) ^ 2 + (my.Z - z) ^ 2) / 100
    Ping.ping_popup(d and ("pinged a spot %.0f m away (see map)"):format(d) or "pinged a spot (see map)", "ping", name)
end)

-- Keys come from ue4ss\Mods\PoppyCoop\keybinds.txt (written with the defaults on first run).
-- Names are UE4SS key names: F1..F12, A..Z, ONE..NINE, NUM_ZERO..NUM_NINE, INS, HOME, END, PAGE_UP ...
local KB = { teleport = "F6", buddy = "F7", record = "O", play = "P", ping = "T", status = "F11", chat = "Y", flashlight = "F", minimap = "N", bigmap = "M" }   -- F10 is the UE4SS console key
do
    local fn = MOD_DIR .. "\\keybinds.txt"
    local f = io.open(fn, "r")
    if f then
        for line in f:lines() do
            local k, v = line:match("^%s*(%w+)%s*=%s*([%w_]+)")
            if k and KB[k] then
                v = v:upper()
                if Key and Key[v] ~= nil then KB[k] = v else log("keybinds.txt: unknown key '%s' for %s, using %s", v, k, KB[k]) end
            end
        end
        f:close()
    else
        f = io.open(fn, "w")
        if f then
            f:write("# PoppyCoop keys - change a key, save, restart the game. F8/F9 are left free for other mods.\n")
            for _, k in ipairs({ "teleport", "buddy", "record", "play", "ping", "status", "chat", "flashlight", "minimap", "bigmap" }) do f:write(k, "=", KB[k], "\n") end
            f:close()
        end
    end
end
if KB.status == "F10" then KB.status = "F11" end   -- 1.4.9: F10 opens the UE4SS console, never use it twice
-- 1.7.8: record / replay movement are developer tools now (launcher: Launcher settings > Developer mode writes
-- devmode=true). Without it their keys are not bound and don't block other keys (e.g. play=M -> big map gets M).
if Config.devmode ~= true then KB.record, KB.play = nil, nil end
-- 1.7.8: the map keys are new - an older keybinds.txt may already use M / N for something else (e.g. play=M):
-- then they move to a free key
for _, k in ipairs({ "minimap", "bigmap" }) do
    local function taken(v) for o, ov in pairs(KB) do if o ~= k and ov == v then return true end end return false end
    if taken(KB[k]) then
        for _, v in ipairs({ "M", "N", "J", "K", "U", "H", "G" }) do
            if not taken(v) then log("key %s for %s is already used - %s instead", KB[k], k, v); KB[k] = v; break end
        end
    end
end
-- (core 12-18, "big map while walking": UE4SS fires a key bind only when exactly its modifier keys are down - with Shift (run)
-- or Ctrl (crouch) held, M / F6 / Y / T did nothing. Each key is bound again with those modifiers; one press = one action
-- (a second fire of the same key within 0.2 s is dropped, in case both variants fire.)
KB.mods = { {}, { "SHIFT" }, { "CONTROL" }, { "SHIFT", "CONTROL" } }
KB.fired = {}
local function bind(name, fn)
    if not KB[name] then return end                         -- record / play without developer mode
    local function cb()
        local P2 = _G.PoppyCoop
        if P2 and P2.chat_is_open and P2.chat_is_open() then return end    -- typing in the chat box
        local t = os.clock()
        if KB.fired[name] and t - KB.fired[name] < 0.2 then return end
        KB.fired[name] = t
        fn()
    end
    for i, m in ipairs(KB.mods) do
        if i == 1 then pcall(function() RegisterKeyBind(Key[KB[name]], cb) end)
        elseif ModifierKey then
            local ms = {}
            for _, k in ipairs(m) do ms[#ms + 1] = ModifierKey[k] end
            pcall(function() RegisterKeyBind(Key[KB[name]], ms, cb) end)
        end
    end
end
bind("teleport", function() TpReq, Game.tp_auto = true, false end)
bind("ping", function() Ping.req = true end)
bind("status", function() Game.status_req = true end)
bind("chat", function() Game.chat_req = true end)
bind("buddy", function() Ghost.keys[#Ghost.keys + 1] = "buddy" end)
bind("record", function() Ghost.keys[#Ghost.keys + 1] = "record" end)
bind("play", function() Ghost.keys[#Ghost.keys + 1] = "play" end)
-- Chapter 1: the flashlight on a key (the game only switches it on by triggers - after F6 into the Huggy
-- chase or a vent it stayed off)
bind("flashlight", function() Game.flash_req = true end)
-- 1.7.7: minimap on/off (coop_extra draws it)
bind("minimap", function() local P2 = _G.PoppyCoop; if P2 and P2.minimap_toggle then P2.minimap_toggle() end end)
bind("bigmap", function() local P2 = _G.PoppyCoop; if P2 and P2.bigmap_toggle then P2.bigmap_toggle() end end)
log("keys: teleport=%s buddy=%s record=%s play=%s ping=%s status=%s chat=%s", KB.teleport, KB.buddy, KB.record, KB.play, KB.ping, KB.status, KB.chat)

----------------------------------------------------------------------- tick
local send_accum, last_sent, last_sent_t = 0, nil, 0

-- perf report (every 15 s) only for developers: create ue4ss\Mods\PoppyCoop\perf_on.txt
local PERF_LOG = (function() local f = io.open(MOD_DIR .. "\\perf_on.txt", "r"); if f then f:close(); return true end return false end)()
local Perf = { frames = 0, real = 0, lua = 0, hooks = 0, by = {}, sec = {} }
-- status key (default F11; F10 is the console): fps, mod cost, ping, players, version, checkpoint as an on-screen message
function Ping.status()
    local P2 = _G.PoppyCoop
    if not (P2 and P2.popup) then return end
    local fps = Perf.real > 0.5 and Perf.frames / Perf.real or 0
    local ms = Perf.frames > 0 and Perf.lua / Perf.frames * 1000 or 0
    local n = 0
    for id in pairs(Net.players) do if id < 900 then n = n + 1 end end
    local cp = P2.cp_info and select(2, P2.cp_info()) or -1
    local t = math.floor(game_time)
    local lines = {
        ("%.0f fps  |  mod %.1f ms  |  ping %s"):format(fps, ms, (Net.rtt and Net.rtt >= 0) and (Net.rtt .. " ms") or "-"),
        ("%d:%02d:%02d played  |  %d death%s%s"):format(t // 3600, t // 60 % 60, t % 60, Game.deaths or 0, (Game.deaths or 0) == 1 and "" or "s",
            cp >= 0 and ("  |  checkpoint " .. cp) or ""),
        n == 0 and "No other players in the room" or ("%d other player%s:"):format(n, n == 1 and "" or "s"),
    }
    -- where everyone is: distance and direction like a clock (12 = straight ahead)
    local my = valid(Game.pawn) and try(function() return Game.pawn:K2_GetActorLocation() end)
    local view = valid(Game.pawn) and try(function() return ROTIN(Game.pawn:GetController():GetControlRotation()).Yaw end)
    for id, pl in pairs(Net.players) do
        local st = id < 900 and pl.state and parse_state(pl.state)
        if st and my and view and #lines < 9 then
            local dx, dy = st.x - my.X, st.y - my.Y
            local d = math.sqrt(dx * dx + dy * dy + (st.z - my.Z) ^ 2) / 100
            local rel = (math.deg(math.atan(dy, dx)) - view) % 360
            local clock = math.floor(rel / 30 + 0.5) % 12
            if clock == 0 then clock = 12 end
            local updown = (st.z - my.Z) > 300 and ", above" or ((st.z - my.Z) < -300 and ", below" or "")
            lines[#lines + 1] = ("   %s - %.0f m at %d o'clock%s%s"):format(pl.name or "?", d, clock, updown, st.map ~= Game.map and " (other map)" or "")
        end
    end
    -- session stats: deaths of everyone, last checkpoint splits
    local S = P2.Stats
    if S then
        local d = { ("You %d"):format(Game.deaths or 0) }
        for name, k in pairs(S.deaths) do d[#d + 1] = ("%s %d"):format(name, k) end
        lines[#lines + 1] = "Deaths:  " .. table.concat(d, "  |  ")
        if #S.splits > 0 then
            local sp = {}
            for i = math.max(1, #S.splits - 2), #S.splits do
                local e = S.splits[i]
                sp[#sp + 1] = ("CP %d  %d:%02d:%02d"):format(e.n, e.t // 3600, e.t // 60 % 60, e.t % 60)
            end
            lines[#lines + 1] = "Splits:  " .. table.concat(sp, "  |  ")
        end
    end
    if P2.ui_status then pcall(P2.ui_status, ("PoppyCoop v%s  -  room %s"):format(VERSION, tostring(Config.room or "-")), lines); return end
    for _, l in ipairs(lines) do pcall(P2.popup, l) end
end
local function tick(dt)
    game_time = game_time + dt
    if Game.loading then return end     -- a level is loading: don't touch any engine object
    local ghosts = ghost_active() or #Ghost.keys > 0
    if Config.mode == "off" and not ghosts then return end
    if Config.mode ~= "off" then net_try_connect() end
    if not Net.connected then
        -- 1.9.5: the connection dropped while a Chapter 5 teleport holds us without gravity: nothing below runs
        -- any more, the player would float until the link is back
        if Tp and Tp.grav ~= nil and refresh_player() then Game.tp_release(); Tp = nil; log("teleport: connection lost - let go") end
        -- offline: only the trailer ghosts run
        if ghosts and refresh_player() then
            ghost_tick(dt); update_puppets(dt)
            local P = _G.PoppyCoop
            if P and P.popups_tick then pcall(P.popups_tick) end
        end
        return
    end
    Crumb.frame = Crumb.frame + 1
    if not Late.hooked then late_hook() end
    crumb("refresh_player")
    local have = refresh_player()
    if have and ghosts then ghost_tick(dt) end
    send_accum = send_accum + dt
    -- 1.9.8 (Chapter 3, "ur hand was so delayed"): while our hand is out 30 positions a second, and drawn closer behind
    local F3 = CHAPTER == 3 and _G.PoppyCoop.Fig3
    if send_accum >= 1 / (F3 and F3.hand_out and math.max(30, Config.send_hz) or Config.send_hz) then
        send_accum = 0
        crumb("local_state")
        local st = nil
        if have then
            local ok, r = pcall(local_state)
            if ok then st = r
            elseif not Net.st_err then Net.st_err = true; log("own position can't be read: %s", tostring(r)) end
        end
        -- don't resend identical state more than once a second
        if st and st == last_sent and game_time - last_sent_t < 1 then st = nil end
        if st then last_sent, last_sent_t = st, game_time end
        if st and game_time - (Net.rec_st or 0) > 0.5 then Net.rec_st = game_time; Net.rec_add(("%.2f S me %s"):format(game_time, st:sub(1, 200))) end
        crumb("net_poll")
        -- (Chapter 2: our clock goes along, added after the "identical state" check - see p.hist in update_puppets)
        if st and CHAPTER == 2 then st = ("%s T=%d"):format(st, math.floor(game_time * 1000)) end
        net_poll(st)
    end
    local c0 = os.clock()
    crumb("update_puppets")
    if have then update_puppets(dt) end
    crumb("after update_puppets")
    Perf.sec.figures = (Perf.sec.figures or 0) + os.clock() - c0
    -- (respawn 12-21) Chapter 2: only once the game put us at our checkpoint (1 s ago; it moved us away after an earlier teleport: "the
    -- game checkpoint is still loading and im dying") and a friend really stands somewhere (not in his own reload): waits up to 25 s
    local rw = CHAPTER == 2 and Game.respawn_tp_at and have and game_time > Game.respawn_tp_at
    if rw then
        local P2 = _G.PoppyCoop
        rw = Game.unplaced() or game_time - ((P2 and P2.SpawnAt) or -100) < 1
        if not rw then rw = true; for id in pairs(Net.players) do if id ~= BUDDY_ID and id ~= PLAY_ID and tp_target(id) then rw = false; break end end end
        Game.rtp_till = Game.rtp_till or game_time + 25
        if rw and game_time > Game.rtp_till then rw = false end
        if not rw then Game.rtp_till = nil end
    end
    if Game.respawn_tp_at and have and game_time > Game.respawn_tp_at and not rw then
        Game.respawn_tp_at = nil
        -- (games 12-22, G1: the respawn put us back into PJ's game, which starts again here from the line; a teleport to the friend
        -- further on made PJ race after us and kill us - "he's so fast", "he went past you". We play it from our checkpoint, like 12-18 bug 22)
        if CHAPTER == 2 and _G.PoppyCoop and _G.PoppyCoop.PJ and _G.PoppyCoop.PJ.run then log("respawned inside PJ's game: no teleport to a friend")
        elseif next(Net.players) and not Tp then log("respawned: going to a friend (respawn_at_friend)"); TpReq, Game.tp_auto = true, true end
    end
    if Game.ahead_check_at and have and game_time > Game.ahead_check_at then
        Game.ahead_check_at = nil
        -- (after a fresh start the room connection comes up after the load: wait for the friends' checkpoints)
        local known = false
        for id in pairs(Net.players) do if tp_target(id) then known = true end end
        if not known and game_time < (Game.ahead_until or 0) then Game.ahead_check_at = game_time + 2 end
        local P2 = _G.PoppyCoop
        local cpmax, mine = -1, -1
        if P2 and P2.cp_info then cpmax, mine = P2.cp_info() end
        local target, who = cpmax, nil
        for id, pl in pairs(Net.players) do
            local st = tp_target(id)
            if st and st.cp and st.cp > target then target, who = st.cp, pl.name end
        end
        if known and target > mine then
            -- Load Game = the team's furthest checkpoint: saved here and the level restarted at its spawn point
            -- (the same as loading it - no teleport to a player)
            log("Load Game: the team's furthest checkpoint is %d (ours %d) - loading it", target, mine)
            pcall(function()
                local gm = FindFirstOf("Chapter1_Gamemode_C")
                gm["Save New Checkpoint"](gm, target)
            end)
            Game.late_load(function()                   -- (1.9.6: the restart at the late point, see Game.late_load)
                local ks = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
                local pc = SafeUE.player_controller()
                ks:ExecuteConsoleCommand(pc:GetWorld(), "RestartLevel", pc)
            end, "load game restart")
            if P2 and P2.popup then pcall(P2.popup, ("Loading checkpoint %d%s"):format(target, who and (" (" .. who .. ")") or "")) end
        end
    end
    if game_time - (Game.tprank_at or -10) > 3 then         -- (F6 order: when each friend last moved, see teleport_to_friend)
        Game.tprank_at = game_time
        Game.tprank = Game.tprank or {}
        for id, pl in pairs(Net.players) do
            local st = pl.state and parse_state(pl.state)
            local r = Game.tprank[id]
            if st and (not r or (st.x - r.x) ^ 2 + (st.y - r.y) ^ 2 > 150 * 150) then Game.tprank[id] = { x = st.x, y = st.y, t = game_time } end
        end
    end
    if TpReq then local w, au = TpReq, Game.tp_auto; TpReq, Game.tp_auto = false, false; if have then pcall(teleport_to_friend, w, au) end end
    if Game.status_req then Game.status_req = false; pcall(Ping.status) end
    if Game.flash_req then
        Game.flash_req = false
        if have and CHAPTER == 1 then
            late(function() local pw = Game.pawn; if valid(pw) then pcall(function() pw["Toggle Flashlight"](pw, pw["Flashlight On?"] ~= true) end) end end, "flashlight")
        end
    end
    if Game.chat_req then Game.chat_req = false; pcall(Ping.chat_press) end
    if Ping.chat_pick and game_time > Ping.chat_at then pcall(Ping.chat_send) end
    if Ping.req then Ping.req = false; if have then local ok, err = pcall(Ping.do_ping); if not ok then log("ping: %s", tostring(err)) end end end
    if have then pcall(Ping.pings_tick) end
    if Game.dead or Ping.spec then pcall(Ping.spectate_tick) end
    if have and next(Puppets) then pcall(Ping.grab_tick) end
    if have and CHAPTER == 2 then pcall(Game.mv.swing_tick, dt) end
    pcall(Game.mv.tick)          -- (fix 12-18: also without our pawn - it only reads timers; respawn_at_cp has a PC fallback)
    if Follow and have then local ok, err = pcall(follow_tick); if not ok then log("follow error: %s", tostring(err)); Follow = nil end end
    if (Tp or Game.tpx.up_at) and have then local ok, err = pcall(tp_tick); if not ok then log("teleport error: %s", tostring(err)); pcall(Game.tp_release); Tp = nil end end
    -- (12-20, live: some engine errors - "FFieldClassVariant ..." - are NOT caught by pcall: they end the whole frame, nothing after them runs
    -- and the stack grows until the mod is dead. A module that did not come back last frame is seen here, see PoppyAborted)
    if Game.hcur then local hi = Game.hcur; Game.hcur = nil; if PoppyAborted then pcall(PoppyAborted, hi, game_time) end end
    for i, h in ipairs(Handlers.tick) do
        crumb("module tick " .. i)
        local c1 = os.clock()
        local ok, err = true, nil
        if not (PoppyPaused and PoppyPaused(i, game_time)) then
            Game.hcur = i
            ok, err = pcall(h, dt, have)
            Game.hcur = nil
        end
        if not ok then log("module tick error: %s", tostring(err)) end
        local k = "mod" .. i
        Perf.sec[k] = (Perf.sec[k] or 0) + os.clock() - c1
    end
end

-- Performance meter: every 15 s one line in UE4SS.log + perf_<name>.txt (fps, mod time per frame,
-- hooked game-function calls per second and the busiest ones).
local function perf_report()
    local fps = Perf.frames / Perf.real
    local ms = Perf.lua * 1000 / math.max(Perf.frames, 1)
    local top = {}
    for k, n in pairs(Perf.by) do top[#top + 1] = { k = k, n = n } end
    table.sort(top, function(a, b) return a.n > b.n end)
    local t = {}
    for i = 1, math.min(5, #top) do t[#t + 1] = ("%s=%.0f/s"):format(top[i].k:match("([^/.]+:.+)$") or top[i].k, top[i].n / Perf.real) end
    local secs = {}
    for k, v in pairs(Perf.sec) do secs[#secs + 1] = ("%s=%.2f"):format(k, v * 1000 / math.max(Perf.frames, 1)) end
    table.sort(secs)
    local line = ("perf: %.1f fps | mod %.2f ms/frame (%.0f%% of frame) [%s] | hooks %.0f/s | %s"):format(
        fps, ms, ms * fps / 10, table.concat(secs, " "), Perf.hooks / Perf.real, table.concat(t, " "))
    log("%s", line)
    local f = io.open(MOD_DIR .. "\\perf_" .. tostring(Config.name):gsub("[^%w_%-]", "_") .. ".txt", "a")
    if f then f:write(os.date("%H:%M:%S "), line, "\n"); f:close() end
    Perf.frames, Perf.real, Perf.lua, Perf.hooks, Perf.by, Perf.sec = 0, 0, 0, 0, {}, {}
end

-- Drive the tick from the player's own per-frame Blueprint tick (runs on the game thread).
local tick_hooked = false
local world_unloading   -- defined below
local function hook_tick()
    if tick_hooked then return end
    local ok, err = pcall(function()
        -- Frame time from the engine's real-time clock (reading the hook's DeltaSeconds param is
        -- unreliable in UE4SS 3.0.1). Falls back to os.clock (wall time with the MSVC runtime).
        local function realtime()
            local ok, v = pcall(function()
                -- world context = GameInstance: lives for the whole game, never a stale world (crash fix)
                return SafeUE.gameplay_statics():GetRealTimeSeconds(SafeUE.game_instance())
            end)
            if ok and type(v) == "number" then return v, true end
            return os.clock(), false
        end
        local last = realtime()
        -- Round 6: one counter per rendered frame. GetRealTimeSeconds is the same value for every call within a
        -- frame (UWorld/GameInstance real time is advanced once per frame) -> a new value = a new frame. If the
        -- engine clock can't be read, os.clock 3 ms apart counts as a new frame (the old guard).
        Late.engine_frame = function()
            local now, eng = realtime()
            if eng then
                if now ~= Late.rt_last then Late.rt_last = now; Late.eframe = Late.eframe + 1 end
            elseif now - (Late.rt_last or -100) >= 0.003 then
                Late.rt_last = now; Late.eframe = Late.eframe + 1
            end
            Late.rt_now = now
            return Late.eframe
        end
        local tick_fn = "/Game/Player/PlayerBP.PlayerBP_C:ReceiveTick"
        if EXPERIMENTAL then
            -- another player blueprint: hook its own tick if it has one, else a ~60 Hz game-thread loop
            local pawn = try(function() local pc = SafeUE.player_controller(); return pc and pc.Pawn end)
            local cls = valid(pawn) and try(function() return pawn:GetClass():GetFullName() end) or ""
            local path = cls:match("^%S+%s+(/%S+)$")   -- /Game/... or a plugin (Chapter 5: /PoppyCore/...)
            local fn = path and try(StaticFindObject, path .. ":ReceiveTick")
            if CHAPTER == 5 and not valid(fn) then
                -- 1.9.5: never the LoopAsync loop below in Chapter 5 (UE4SS's lua_instances map has no lock, see
                -- there): the player blueprint is known; not loaded yet = try again at the next ClientRestart
                path = "/PoppyCore/Characters/BP_PoppyCharacter.BP_PoppyCharacter_C"
                fn = try(StaticFindObject, path .. ":ReceiveTick")
                if not valid(fn) then error("chapter 5: player blueprint not loaded yet - next try when a level starts") end
            end
            if valid(fn) then tick_fn = path .. ":ReceiveTick"
            else
                if not valid(pawn) then error("no player yet") end
                local busy = false
                local frame
                -- Chapter 3 (round-2 test): a job queued every 16 ms from the LoopAsync thread crashed the game
                -- every few minutes ("[Lua::Registry::get_function_ref] Ref was not function", C++ exception in
                -- UE4SS's ProcessEvent detour while it runs the ExecuteInGameThread queue - also seen from a
                -- loading thread). The GrabPack hands (BP_WiredHand_C) have a Blueprint tick on the game
                -- thread: once it is hooked it drives the mod tick (once per frame - there are two hands) and
                -- the queue stays empty; the loop only steps in while no hand ticked for 0.5 s.
                local HAND_FN = "/Game/Blueprints/Player/BP_WiredHand.BP_WiredHand_C:ReceiveTick"
                -- Round 6: both hands tick every frame -> the mod tick runs once per ENGINE frame (Late.eframe,
                -- see Late.engine_frame; the old os.clock 3 ms guard let the second hand run it again: timers
                -- 1.5x fast, puppets twice, perf frames doubled). Game.f3 = state of this driver (a table field:
                -- main.lua is at Lua's 200-locals limit).
                Game.f3 = { done = -1, hand_at = -100, drive_at = -100, slow_at = -100, hand_tries = 0, hand_on = false }
                local F3 = Game.f3
                local function run_once()                 -- the mod tick, at most once per engine frame
                    local ef = Late.engine_frame()
                    if ef == F3.done then return end
                    F3.done = ef
                    frame(Late.rt_now)
                end
                local function hook_hands()
                    if F3.hand_on or CHAPTER ~= 3 or F3.hand_tries >= 3 then return end
                    local t = os.clock()                  -- (from the widget tick: look at most once a second)
                    if t - (F3.look_at or -100) < 1 then return end
                    F3.look_at = t
                    if not valid(try(StaticFindObject, HAND_FN)) then return end
                    F3.hand_tries = F3.hand_tries + 1
                    local ok, err = pcall(RegisterHook, HAND_FN, function()
                        F3.hand_at = os.clock()
                        run_once()
                    end)
                    F3.hand_on = ok
                    if ok or F3.hand_tries == 1 or F3.hand_tries == 3 then
                        log("chapter 3: mod tick from the GrabPack hands' tick: %s%s", ok and "on" or ("FAILED " .. tostring(err)),
                            (not ok and F3.hand_tries == 3) and " (giving up)" or "")
                    end
                end
                -- Chapter 3: the late widget tick (main.lua Late) drives the mod tick while no hand ticked for
                -- 0.5 s (spawn, hands not loaded yet...). It runs at the late point - no actor tick around it.
                if CHAPTER == 3 then
                    Late.drive = function()
                        F3.drive_at = os.clock()
                        if F3.hand_on and F3.drive_at - F3.hand_at < 0.5 then return end
                        hook_hands()
                        run_once()
                    end
                    -- H3 (review 2026-12-07, UNTESTED -> config "pause_driver": true to try): since the async loop
                    -- stops for good, nothing drives the mod tick while hands + HUD don't tick (pause menu,
                    -- cutscenes). Pause/subtitle widgets tick there: find their class once it exists (from a normal
                    -- tick, every 5 s, by short class name - the folder path is unknown) and drive Late.drive
                    -- from its Tick too. run_once keeps it at one mod tick per engine frame.
                    if Config.pause_driver == true or Config.pause_driver == "true" then
                        local AUX = { "BPW_PauseMenu_C", "BPW_Pause_C", "BPW_PlaytimeSubtitles_C" }
                        local aux_done, aux_at = {}, -100
                        Late.aux = function()
                            local t = os.clock()
                            if t - aux_at < 5 then return end
                            aux_at = t
                            for _, cn in ipairs(AUX) do
                                if not aux_done[cn] then
                                    local o = try(FindFirstOf, cn)
                                    local cls = valid(o) and try(function() return o:GetClass():GetFullName() end)
                                    local path = cls and cls:match("^%S+%s+(/%S+)$")
                                    local fn = path and path .. ":Tick"
                                    if fn and valid(try(StaticFindObject, fn)) then
                                        aux_done[cn] = true
                                        local ok, err = pcall(RegisterHook, fn, function() pcall(Late.drive) end)
                                        log("chapter 3: extra mod-tick driver %s: %s", fn, ok and "on" or ("FAILED " .. tostring(err)))
                                    elseif path then
                                        aux_done[cn] = true   -- widget has no Event Tick: nothing to hook
                                        log("chapter 3: %s has no Tick", cn)
                                    end
                                end
                            end
                        end
                    end
                end
                frame = function(now)
                        -- the same world check as the player tick: after a level change the friend figures
                        -- and cached objects belong to the old (freed) world - drop them before tick touches
                        -- them (Chapter 3 crash right after a level load, 1.7.6 test)
                        if Game.world_check and not Game.world_check() then return end
                        if not SafeUE.world() then return end   -- no world yet (map is loading)
                        if CHAPTER == 3 and not Late.hooked then late_hook() end   -- (offline too)
                        if Late.aux then pcall(Late.aux) end
                        now = now or realtime()
                        local dt = now - last
                        if dt == 0 then return end            -- same frame: never run twice
                        last = now
                        if dt < 0 then dt = 1 end             -- (clock switched engine <-> os.clock: one normal step below)
                        -- (same fps / perf bookkeeping as the player-tick path: without it F11 showed "0 fps"
                        -- and a session-long mod time in Chapter 3, and perf_on.txt never wrote a line)
                        if dt < 5 then Perf.real = Perf.real + dt end
                        if dt > 0.5 then dt = 0.016 end      -- after a load / long pause: one normal step
                        -- late queue watchdog: jobs waiting but no widget tick for 3 s (widget hidden?) - log once
                        if CHAPTER == 3 and Late.hooked and #Late.jobs > 0 and not Late.stuck
                            and os.clock() - (Late.at or Late.hooked_at or os.clock()) > 3 then
                            Late.stuck = true
                            log("late queue: %d jobs waiting, no widget tick for %.1f s", #Late.jobs, os.clock() - (Late.at or Late.hooked_at))
                        end
                        local c0 = os.clock()
                        local ok2, e2 = pcall(tick, dt)
                        if not ok2 then log("tick error: %s", tostring(e2)) end
                        Perf.lua = Perf.lua + (os.clock() - c0)
                        Perf.frames = Perf.frames + 1
                        if Perf.real >= 15 then if PERF_LOG then pcall(perf_report) else Perf.frames, Perf.real, Perf.lua, Perf.hooks, Perf.by, Perf.sec = 0, 0, 0, 0, {}, {} end end
                end
                -- LoopAsync -> ExecuteInGameThread is not thread-safe in UE4SS 3.0.1 (E1 crash). Chapter 3 uses it
                -- only (a) as a bootstrap until a game-thread hook (hands or late widget) is on and (b) as a slow
                -- 4 Hz fallback while neither of them fired for 0.5 s (menus, cutscenes, hidden HUD). Other
                -- experimental chapters: 60 Hz as before (once per engine frame).
                LoopAsync(16, function()
                    if busy then return false end
                    -- 1.8.8: Chapter 3 - once BOTH game-thread drivers are on (hands' tick + late widget tick) the
                    -- async loop ends for good. Each pass ran Lua on UE4SS's async thread 60 times a second for the
                    -- whole session; the CH3 crash of 2026-12-06 20:07 (and CH2 1.8.3 / CH3 1.8.4 reports with the
                    -- same signature: ACCESS_VIOLATION 0x10 at UE4SS+0xb8820c) is UE4SS's lua_instances map read
                    -- while it changed - CH2 never showed it again after its async pause poll was removed (1.8.5).
                    -- (While neither hands nor HUD tick - cutscenes - the mod tick waits for them.)
                    if CHAPTER == 3 and F3.hand_on and Late.hooked then
                        if not F3.async_off then F3.async_off = true; log("chapter 3: async fallback loop stopped (hands + widget tick on)") end
                        return true
                    end
                    if CHAPTER == 3 and (F3.hand_on or Late.hooked) then
                        local t = os.clock()
                        if t - math.max(F3.hand_at, F3.drive_at) < 0.5 then return false end
                        if t - F3.slow_at < 0.25 then return false end
                        F3.slow_at = t
                    elseif CHAPTER == 3 then
                        -- 1.9.1: main menu / loading: 10x a second is enough (was 60). Every ExecuteInGameThread call
                        -- adds an entry to UE4SS's global lua_instances table from this thread, without a lock; each time
                        -- the table doubles, a lookup on the game thread can hit the half-built one = crash at
                        -- UE4SS+0xb8820c (proven from the dumps, bugreports/noku_2026-12-13/reports/crash.md)
                        local t = os.clock()
                        if t - F3.slow_at < 0.1 then return false end
                        F3.slow_at = t
                    end
                    busy = true
                    ExecuteInGameThread(function()
                        busy = false
                        hook_hands()
                        run_once()
                    end)
                    return false
                end)
                log("experimental chapter %d: no player tick (%s) - using a 60 Hz loop", CHAPTER, tostring(path))
                return
            end
            log("experimental chapter %d: tick hooked to %s", CHAPTER, tick_fn)
        end
        RegisterHook(tick_fn, function(ctx)
            -- the ticking pawn itself: a lookup that can't fail (only valid during this call)
            Game.tick_pawn = ctx and try(function() return ctx:get() end) or nil
            -- a new world (checkpoint reload) -> forget cached objects BEFORE anything touches them
            -- (1.9.6: the world of the ticking pawn's own controller first - right after RestartLevel the controller
            -- lookup can still return the OLD controller, whose old world then looked unchanged: CH1 crash in
            -- SetStaticMesh 2026-12-17. Not pawn:GetWorld(): UE4SS returns the world of the pawn's streaming level.)
            local w = Game.tick_pawn and try(function()
                local c = Game.tick_pawn.Controller
                return c and c:IsValid() and c:GetWorld() or nil
            end) or SafeUE.world()
            local wa = w and try(function() return tostring(w:GetAddress()) end)
            if wa and Game.world_addr and wa ~= Game.world_addr then world_unloading(); Game.loading = false end
            if wa then Game.world_addr = wa end
            local now = realtime()
            local dt = now - last
            last = now
            local c0 = os.clock()
            if dt > 0 and dt < 5 then Perf.real = Perf.real + dt end
            if dt <= 0 or dt > 0.5 then dt = 0.016 end
            local ok2, e2 = pcall(tick, dt)
            Game.tick_pawn = nil
            if not ok2 then log("tick error: %s", tostring(e2)) end
            Perf.lua = Perf.lua + (os.clock() - c0)
            Perf.frames = Perf.frames + 1
            if Perf.real >= 15 then if PERF_LOG then pcall(perf_report) else Perf.frames, Perf.real, Perf.lua, Perf.hooks, Perf.by, Perf.sec = 0, 0, 0, 0, {}, {} end end
        end)
    end)
    if ok then tick_hooked = true; log("tick hooked to PlayerBP") else log("tick hook failed: %s", tostring(err)) end
end

-- Register hooks directly inside this (top-level registered) hook callback, NOT from
-- ExecuteWithDelay/LoopAsync: hooks registered from async callbacks get broken params in UE4SS 3.0.1.
-- A level is about to load (checkpoint reload, death, Load Game): every cached engine object is about
-- to be destroyed. Forget them all NOW; touching a stale pointer later (even IsValid) can crash the game.
function world_unloading()
    Game.loading = true
    Game.pc, Game.pawn = nil, nil
    HandScan.list, HandScan.at = {}, -100
    for k in pairs(Puppets) do Puppets[k] = nil end   -- the engine destroys the actors itself
    for k in pairs(Assets) do Assets[k] = nil end
    for k in pairs(F2A) do F2A[k] = nil end           -- figure assets may be garbage collected with the level
    for k in pairs(G1A) do G1A[k] = nil end
    for k in pairs(G1K) do G1K[k] = nil end
    for k in pairs(AssetRequested) do AssetRequested[k] = nil end   -- ...so they may need loading again
    Tint.base, Tint.mids, Tint.tries, Tint.next_try = nil, {}, 0, 0
    -- jobs queued for the late point of the old world hold its objects: never run them in the new one
    -- (crash after a respawn, 1.6.9 report: reading a freed object right after "spawned puppet")
    Late.drop(Late.jobs)
    Late.jobs = {}
    H2.job, HandScan.job = false, false             -- (their jobs were just dropped)
    for _, h in ipairs(Handlers.unload) do pcall(h) end
    log("level loading: cleared cached objects")
end
-- An area is about to load / unload (streaming volume, level sync, power room...): the engine collects garbage
-- then, and assets cached here that nothing in the game references any more are freed. Forget them all now;
-- they are looked up again by path when needed (touching a freed one crashed UE4SS - CH1 Storage, 1.6.x).
Game.assets_changed = function()           -- (a field: main.lua is at Lua's 200-locals limit)
    HandScan.list, HandScan.at = {}, -100       -- 1.7.7: hands of an area that changed: find them again
    for k in pairs(Assets) do Assets[k] = nil end
    for k in pairs(F2A) do F2A[k] = nil end
    for k in pairs(G1A) do G1A[k] = nil end
    for k in pairs(G1K) do G1K[k] = nil end
    Tint.base, Tint.mids, Tint.tries, Tint.next_try = nil, {}, 0, 0
end
-- same check as the player tick, for code that runs outside it (late queue): false = the world changed
Game.world_check = function()
    local w = SafeUE.world()
    local wa = w and try(function() return tostring(w:GetAddress()) end)
    if wa and Game.world_addr and wa ~= Game.world_addr then
        world_unloading(); Game.loading = false; Game.world_addr = wa
        return false
    end
    if wa and not Game.world_addr then Game.world_addr = wa end
    return true
end
-- 1.9.6: a level load (RestartLevel console command, ReloadFromCheckpoint, PlayerController.RestartLevel) started from
-- Lua inside an actor tick or a hook loads the map inside that ProcessEvent: engine crash in level streaming (CH1 tests
-- 2026-12-17, 3 crashes in ~60 restarts made that way; 0 in 24 made from the late point). Such loads go to the late
-- point when it is running (Chapter 1's crosshair widget; Chapter 3's widget hook once it ticks), else run right away
-- as before (late() itself does that in Chapters 2/4/5). Returns the call's result when it ran now, true when queued.
Game.late_load = function(fn, label)
    if (CHAPTER == 1 or (CHAPTER == 3 and Late.hooked)) and Late.at and os.clock() - Late.at < 0.5 then
        late(function() local ok, err = pcall(fn); if not ok then log("%s: %s", tostring(label), tostring(err)) end end, label)
        return true
    end
    local ok, r = pcall(fn)
    if not ok then log("%s: %s", tostring(label), tostring(r)) end
    return ok and (r == nil or r)
end
-- NOTE: RegisterLoadMapPreHook crashes this game on startup with UE4SS 3.0.1, so it is NOT used.
-- Instead we notice the new world when the new player spawns (nothing ticks during a level load).

RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
    do local P2 = _G.PoppyCoop; if P2 and P2.DevKeys then pcall(P2.DevKeys.off) end end      -- (second 12-23: before the player gets his keys)
    -- fresh lookup of the current world (never through a cached object)
    local w = try(function() local wo = SafeUE.world(); return wo and tostring(wo:GetAddress()) end)
    if w and Game.world_addr and w ~= Game.world_addr then world_unloading() end
    if w then Game.world_addr = w end
    pcall(Game.menu_hook)
    -- optional (config respawn_at_friend=true, launcher switch): after dying, go to a friend once respawned
    if Game.dead then Game.deaths = (Game.deaths or 0) + 1 end
    -- (1.7.9: the launcher's "Limit to 60 fps" is gone - the game's own settings have a frame limit)
    -- launcher "Performance mode" (config low_gfx=true): lower shadows / effects / post processing
    -- The game saves these values in GameUserSettings.ini, so they outlive the switch. A marker file holds the
    -- player's values from before; once the switch is off again they are put back and saved once.
    -- Before 1.7.5 there was no marker, so players who had switched it off kept the low values (dark, flat
    -- light). Once per game folder the mod looks for exactly that leftover - shadows, effects and foliage at 1
    -- while textures/view distance/shading are higher (the game's own presets move all of them together) -
    -- and repairs it the same way.
    local low = Config.low_gfx == true or Config.low_gfx == "true"
    local function exists(fn) local f = io.open(fn, "r"); if f then f:close(); return true end return false end
    local mark, checked = MOD_DIR .. "\\low_gfx_applied.txt", MOD_DIR .. "\\gfx_checked2.txt"  -- 1.7.7: checked once more
    local marked = exists(mark)
    local check_old = not low and not marked and not exists(checked)
    if low or marked or check_old then
        pcall(function()
            local pc = SafeUE.player_controller()
            local ks = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            if not (pc and ks) then return end
            if check_old then
                local function sg(g) return tonumber(ks:GetConsoleVariableIntValue(("sg.%sQuality"):format(g))) or -1 end
                if sg("Shadow") < 0 then return end   -- not readable yet: try again next start
                local f = io.open(checked, "w"); if f then f:write("1"); f:close() end
                local leftover = sg("Shadow") == 1 and sg("Effects") == 1 and sg("Foliage") == 1
                    and (sg("Texture") >= 2 or sg("ViewDistance") >= 2 or sg("Shading") >= 2)
                if not leftover then return end
                log("graphics still lowered by an older performance mode: repairing")
            end
            local function sgv(g) return tonumber(ks:GetConsoleVariableIntValue(("sg.%sQuality"):format(g))) end
            local function set(g, v) ks:ExecuteConsoleCommand(pc:GetWorld(), ("sg.%sQuality %d"):format(g, v), pc) end
            local GROUPS = { "Shadow", "Effects", "PostProcess", "Foliage" }
            if low then
                -- remember the player's own values first (some keep them even lower on purpose, e.g. shadows 0
                -- for speedruns), and only ever lower: a value below 1 stays where it is
                if not marked then
                    local t = {}
                    for _, g in ipairs(GROUPS) do t[#t + 1] = ("%s=%d"):format(g, sgv(g) or 3) end
                    local f = io.open(mark, "w"); if f then f:write(table.concat(t, " ")); f:close() end
                end
                for _, g in ipairs(GROUPS) do if (sgv(g) or 3) > 1 then set(g, 1) end end
                ks:ExecuteConsoleCommand(pc:GetWorld(), "r.MotionBlurQuality 0", pc)
                return
            end
            -- back to the remembered values (marker from 1.7.5 or the old-leftover repair: high = 3)
            local saved = {}
            if marked then
                local f = io.open(mark, "r")
                if f then for g, v in (f:read("*a") or ""):gmatch("(%a+)=(%d+)") do saved[g] = tonumber(v) end; f:close() end
            end
            -- 1.7.7: also through GameUserSettings - its own copy of the quality levels is what the game
            -- re-applies (and saves again) later, so console values alone came back dark
            local gus
            pcall(function()
                local cdo = StaticFindObject("/Script/Engine.Default__GameUserSettings")
                if cdo and cdo:IsValid() then gus = cdo:GetGameUserSettings() end
            end)
            if not (gus and gus:IsValid()) then
                gus = FindFirstOf("GameUserSettings")
                if gus and (not gus:IsValid() or gus:GetFullName():find("Default__", 1, true)) then gus = nil end
            end
            local SETTER = { Shadow = "SetShadowQuality", Effects = "SetVisualEffectQuality",
                             PostProcess = "SetPostProcessingQuality", Foliage = "SetFoliageQuality" }
            for _, g in ipairs(GROUPS) do
                local v = math.max(0, math.min(saved[g] or 3, 4))
                set(g, v)
                if gus then pcall(function() gus[SETTER[g]](gus, v) end) end
            end
            ks:ExecuteConsoleCommand(pc:GetWorld(), "r.MotionBlurQuality 4", pc)
            if gus then pcall(function() gus:ApplyNonResolutionSettings() end); pcall(function() gus:SaveSettings() end) end
            os.remove(mark)
            log("performance mode off: shadows/effects/post processing/foliage restored (%s)", next(saved) and "your own values" or "high")
        end)
    end
    -- (Chapter 2: a reload after a death / F6 restart has to reach a spawn checkpoint, see Game.mv.tick)
    if CHAPTER == 2 and (Game.dead or Follow or Game.mv.tries) then Game.mv.wait = game_time - 3 end   -- (the spawn event can come just before this hook)
    if Game.dead and (Config.respawn_at_friend == true or Config.respawn_at_friend == "true") then Game.respawn_tp_at = game_time + 4
    end
    Game.dead_cp = nil
    -- Chapter 1: "Load Game" pressed in the main menu (coop_world hooks the button) -> start at the team's
    -- furthest checkpoint (a friend's arrives only once the room connection is up, after the load). Only on
    -- that button, never after a death by itself (speedrun rules).
    local P0 = _G.PoppyCoop
    if CHAPTER == 1 and P0 and P0.LoadPressedAt and os.clock() - P0.LoadPressedAt < 90 then
        P0.LoadPressedAt = nil
        Game.ahead_check_at, Game.ahead_until = game_time + 4, game_time + 40
    end
    Game.dead = false
    Ping.spectate_end()
    if Game.loading then log("level loaded: resuming") end
    Game.loading = false
    Game.pc = nil
    hook_tick()
    for _, h in ipairs(Handlers.restart) do
        local ok, err = pcall(h)
        if not ok then log("module restart error: %s", tostring(err)) end
    end
end)
-- if we were hot-reloaded while already in game
ExecuteWithDelay(1500, function() ExecuteInGameThread(function()
    if valid(FindFirstOf("PlayerBP_C")) or (EXPERIMENTAL and SafeUE.player_controller()) then hook_tick() end
end) end)

------------------------------------------------------------- console commands
local function status_text()
    local names = {}
    for id, p in pairs(Net.players) do names[#names + 1] = ("%d:%s"):format(id, p.name or "?") end
    return ("PoppyCoop %s | mode=%s room=%s lead=%s name=%s | helper=%s id=%d status=%s rtt=%dms | players: %s | map=%s"):format(
        VERSION, Config.mode, tostring(Config.room), tostring(Coop.is_host()), Config.name, Net.connected and "up" or "down", Net.myid, Net.status, Net.rtt or -1,
        table.concat(names, ", "), Game.map)
end

local function restart_net()
    if Net.connected then pcall(function() Net.up:write("QUIT\n"); Net.up:flush() end) end
    net_close()
    for id in pairs(Puppets) do destroy_puppet(id) end
    Net.players, Net.myid, Net.status, Net.lost_from = {}, -1, "offline", nil
    Net.Back.on, Net.Back.held, Net.Back.s, Net.Back.told, Net.Back.relink = nil, {}, nil, nil, nil
    Net.launched_at, Net.last_try = -100, -100
end

local function reply(out, s) log("%s", s); pcall(function() out:Log(s) end) end

RegisterConsoleCommandHandler("coop_status", function(_, _, out) reply(out, status_text()); return true end)
RegisterConsoleCommandHandler("coop_host", function(_, params, out)
    restart_net(); Config.mode = "host"; if params[1] then Config.name = params[1] end; save_config()
    reply(out, "hosting on port " .. Config.port .. " as " .. Config.name); return true
end)
RegisterConsoleCommandHandler("coop_join", function(full, params, out)
    -- the game console splits words like "Mushy_1" in its params list, so parse the raw line ourselves
    local toks = {}
    for w in tostring(full or ""):gmatch("%S+") do toks[#toks + 1] = w end
    if toks[1] and toks[1]:lower() == "coop_join" then table.remove(toks, 1) end
    if #toks > 0 then params = toks end
    if not params[1] then reply(out, "usage: coop_join <relay-or-ip[:port]> [name] [room]   e.g. coop_join poppycoop-relay.poppycoop.workers.dev Mushy public"); return true end
    -- prefer the URL from the full command line (params can be split on ':'), then normalize
    local raw = tostring(full or ""):match("(wss?://%S+)") or params[1]
    local addr = normalize_server(raw)
    if not addr then
        reply(out, "that address got cut off ('" .. tostring(raw) .. "'): the console drops text after '//'. Type it without wss://, e.g. coop_join poppycoop-relay.poppycoop.workers.dev Mushy public")
        return true
    end
    restart_net()
    Config.mode = "join"
    if is_relay(addr) then
        Config.host_ip = addr
    else
        local ip, port = addr:match("^([^:]+):?(%d*)$")
        Config.host_ip = ip or addr
        if port and port ~= "" then Config.port = tonumber(port) end
    end
    if params[2] then Config.name = params[2] end
    if params[3] then Config.room = params[3] end
    save_config()
    local shown = is_relay(Config.host_ip) and Config.host_ip or (Config.host_ip .. ":" .. Config.port)
    reply(out, ("joining %s room '%s' as %s"):format(shown, Config.room, Config.name)); return true
end)
RegisterConsoleCommandHandler("coop_tp", function(full, params, out)
    -- teleport to a friend: coop_tp [name]   (next other player if no name); loads their area first
    local want = tostring(full or ""):match("^%S+%s+(%S+)")
    if not valid(Game.pawn) then reply(out, "not in game"); return true end
    TpReq, Game.tp_auto = want or true, false
    reply(out, "teleport requested")
    return true
end)

local function ghost_args(full)
    local toks = {}
    for w in tostring(full or ""):gmatch("%S+") do toks[#toks + 1] = w end
    table.remove(toks, 1)
    return toks[1], toks[2] and toks[2]:lower()
end
RegisterConsoleCommandHandler("coop_buddy", function(full, _, out)
    local n, c = ghost_args(full)
    if Ghost.buddy and not n then Ghost.keys[#Ghost.keys + 1] = "buddy"; reply(out, "buddy off"); return true end
    Ghost.buddy = nil; start_buddy(n, c); reply(out, "buddy on - walk around and it follows beside you (F7 toggles)"); return true
end)
RegisterConsoleCommandHandler("coop_record", function(_, _, out) Ghost.keys[#Ghost.keys + 1] = "record"; reply(out, "recording toggled (O)"); return true end)
RegisterConsoleCommandHandler("coop_play", function(full, _, out)
    local n, c = ghost_args(full); start_play(n, c); reply(out, "replay started (P toggles)"); return true
end)
local function place_args(toks, i)
    local name, colour, pose = toks[i], toks[i + 1] and toks[i + 1]:lower(), toks[i + 2] and toks[i + 2]:lower()
    return name or "Onyx", colour or "yellow", (pose == "stride" or pose == "run") and pose or "stand"
end
RegisterConsoleCommandHandler("coop_place", function(full, _, out)
    local toks = {}
    for w in tostring(full or ""):gmatch("%S+") do toks[#toks + 1] = w end
    local n, c, pose = place_args(toks, 2)
    local dist = tonumber(toks[5])
    Ghost.place_req[#Ghost.place_req + 1] = { name = n, colour = c, pose = pose, dist = dist and math.max(80, dist) or 200 }
    reply(out, ("placed %s (%s, %s) %d in front of you, facing you"):format(n, c, pose, dist or 200)); return true
end)
RegisterConsoleCommandHandler("coop_place_at", function(full, _, out)
    local toks = {}
    for w in tostring(full or ""):gmatch("%S+") do toks[#toks + 1] = w end
    local x, y, z, yaw = tonumber(toks[2]), tonumber(toks[3]), tonumber(toks[4]), tonumber(toks[5])
    if not (x and y and z) then reply(out, "usage: coop_place_at x y z yaw [name] [colour] [pose]"); return true end
    local n, c, pose = place_args(toks, 6)
    Ghost.place_req[#Ghost.place_req + 1] = { name = n, colour = c, pose = pose, x = x, y = y, z = z, yaw = yaw or 0 }
    reply(out, ("placed %s at %.0f %.0f %.0f"):format(n, x, y, z)); return true
end)
RegisterConsoleCommandHandler("coop_move", function(full, _, out)
    -- coop_move forward right up [turn]   (cm, relative to the way the last placed figure faces)
    local toks = {}
    for w in tostring(full or ""):gmatch("%S+") do toks[#toks + 1] = w end
    local f, r, u, t = tonumber(toks[2]) or 0, tonumber(toks[3]) or 0, tonumber(toks[4]) or 0, tonumber(toks[5]) or 0
    Ghost.move_req = Ghost.move_req or {}
    Ghost.move_req[#Ghost.move_req + 1] = { f = f, r = r, u = u, turn = t }
    reply(out, ("moved last placed figure: forward %g, right %g, up %g, turn %g"):format(f, r, u, t)); return true
end)
RegisterConsoleCommandHandler("coop_place_off", function(_, _, out)
    for id in pairs(Ghost.placed) do Net.players[id] = nil end
    Ghost.placed = {}; reply(out, "placed figures removed"); return true
end)
RegisterConsoleCommandHandler("coop_ghost_off", function(_, _, out) stop_ghosts(); reply(out, "ghosts removed"); return true end)
RegisterConsoleCommandHandler("coop_off", function(_, _, out)
    restart_net(); Config.mode = "off"; save_config(); reply(out, "co-op off"); return true
end)

------------------------------------------------------------------------ version check
-- Everyone in a room needs the same mod version (events/state lines change between versions). Each player
-- tells every newcomer its version; a different one - or none within 15 s (before 1.4.8) - gets a message.
local VerCheck = {}          -- id -> { at = join time, got = version }
local function ver_popup(msg)
    log("%s", msg)
    local P2 = _G.PoppyCoop
    if P2 and P2.popup then pcall(P2.popup, msg, "warn") end
end
-- remember who you played with in which room (the launcher's friends page / "Played with: ..." reads it).
-- "<ROOM>\t<name>#<tag>" - the tag is the player's friend-code number (launcher, config tag=), told on join;
-- players with an older mod have none ("<ROOM>\t<name>").
function Net.remember_player(name, tag)
    name = tostring(name or ""):gsub("[^%w_%-]", "")
    local room = tostring(Config.room or ""):upper():gsub("[^%w]", "")
    if name == "" or room == "" then return end
    local who = name .. ((tag and tostring(tag):match("^%d%d%d%d%d$")) and ("#" .. tag) or "")
    local fn = MOD_DIR .. "\\recent_players.txt"
    local lines, seen = {}, room .. "\t" .. who
    local untagged = room .. "\t" .. name
    local f = io.open(fn, "r")
    if f then for l in f:lines() do if l ~= seen and l ~= untagged and l:find("\t", 1, true) then lines[#lines + 1] = l end end; f:close() end
    lines[#lines + 1] = seen
    while #lines > 60 do table.remove(lines, 1) end
    f = io.open(fn, "w")
    if f then f:write(table.concat(lines, "\n"), "\n"); f:close() end
end
table.insert(Handlers.join, function(id, name)
    if id >= 900 then return end
    Net.remember_player(name, nil)
    local my = tostring(Config.tag or ""):match("^%d%d%d%d%d$")
    if my then Coop.send_to(id, "tag", my) end
end)
Coop.on("tag", function(from, t)
    t = tostring(t or ""):match("^(%d%d%d%d%d)$")
    local pl = Net.players[from]
    if not t or not pl or from >= 900 then return end
    pl.tag = t
    Net.remember_player(pl.name, t)
end)
-- (VerCheck.told[name]: warned once per player per session - a shaky connection rejoins often)
VerCheck.told = {}
-- 1.9.2: the same check for the GAME itself (one of three testers played another version - half of the puzzles never reached that player,
-- and nobody knew why). Told apart by size + link time of the game's exe (Chapter 1's 1.1 and 1.2 have the same size).
VerCheck.NAMES = { ["61959507"] = { 1, "1.1" }, ["64878439"] = { 1, "1.2" }, ["67082612"] = { 1, "1.3" }, ["6276d427"] = { 2, "1.0" }, ["628d676e"] = { 2, "1.1" },
    ["65b8304b"] = { 3, "30.01.2024" }, ["65e0f427"] = { 3, "29.02.2024" }, ["8ea6d8aa"] = { 4, "" }, ["ee7f5c2a"] = { 5, "" } }
function VerCheck.game()                                    -- "<bytes>:<link time, hex>:<chapter>", "?" = not readable
    if VerCheck.mark == nil then
        VerCheck.mark = "?"
        for _, n in ipairs({ "Poppy_Playtime", "Playtime_Prototype4", "Playtime_Chapter3", "Playtime_Chapter4", "Playtime_Chapter5", "ch5_pro" }) do
            local f = io.open(n .. "-Win64-Shipping.exe", "rb")
            if f then
                pcall(function()
                    local size = f:seek("end")
                    f:seek("set", 0x3c); local off = ("<I4"):unpack(f:read(4))
                    f:seek("set", off + 8); local at = ("<I4"):unpack(f:read(4))
                    VerCheck.mark = ("%d:%08x:%d"):format(size, at, CHAPTER)
                end)
                f:close(); break
            end
        end
        local k = VerCheck.NAMES[VerCheck.mark:match(":(%x+):") or ""]
        _G.PoppyCoop.game_ver = k and k[2]
        log("game version: %s (%s)", VerCheck.mark, k and ("Chapter %d %s"):format(k[1], k[2]) or "not named")
    end
    return VerCheck.mark
end
function VerCheck.send_game(id) Coop.send_to(id, "gamever", VerCheck.game()) end
Coop.on("gamever", function(from, v)
    v = tostring(v or ""):match("^%d+:%x+:%d$")
    local mine, pl = VerCheck.game(), Net.players[from]
    if not v or mine == "?" or from >= 900 or v == mine or tonumber(v:sub(-1)) ~= CHAPTER then return end
    local a, b = VerCheck.NAMES[v:match(":(%x+):") or ""], VerCheck.NAMES[mine:match(":(%x+):") or ""]
    local who = pl and pl.name or "A player"
    log("%s plays another version of the game: %s, we have %s", who, v, mine)
    if not (a and b) or VerCheck.told[who .. "#" .. v] then return end      -- (only versions we know to be different)
    VerCheck.told[who .. "#" .. v] = true
    ver_popup(("%s has Chapter %d v%s, you have v%s. Puzzles may not sync, everyone should have the same one."):format(who, CHAPTER, a[2], b[2]))
end)
table.insert(Handlers.join, function(id, name)
    Coop.send_to(id, "ver", VERSION)
    VerCheck.send_game(id)
    VerCheck[id] = { at = game_time, name = name }
end)
-- "verq": "tell me your version" - sent when no "ver" came (it can get lost when the connection drops)
Coop.on("verq", function(from) if from < 900 then Coop.send_to(from, "ver", VERSION); VerCheck.send_game(from) end end)
table.insert(Handlers.leave, function(id) VerCheck[id] = nil end)
Coop.on("ver", function(from, v)
    v = tostring(v or ""):match("^[%w%.]+") or "?"
    local c = VerCheck[from] or {}
    c.got = v
    VerCheck[from] = c
    local pl = Net.players[from]
    local key = (pl and pl.name or "?") .. "=" .. v
    if v ~= VERSION and not VerCheck.told[key] then
        VerCheck.told[key] = true
        ver_popup(("%s has mod v%s, you have v%s - update so both use the same launcher version!"):format(pl and pl.name or "A player", v, VERSION))
    end
end)
table.insert(Handlers.tick, function()
    if _G.POUT_FREE and os.clock() - (Game.pout_at or 0) >= 5 then Game.pout_at = os.clock(); _G.POUT_FREE() end
end)
table.insert(Handlers.tick, function()
    for id, c in pairs(VerCheck) do
        -- 1.9.0: the clock starts once the friend is really in the game (their position updates arrive) - a friend
        -- still loading or in the menu sends nothing at all and was told "older mod version (before 1.4.8)"
        local pl = type(id) == "number" and Net.players[id]
        if pl and not c.live and (pl.state_time or -1) > (c.at or 0) then c.live = true; c.at = game_time end
        if type(id) == "number" and not c.live then c.at = game_time end
        if type(id) == "number" and not c.got and not c.asked and game_time - (c.at or game_time) > 8 and id ~= BUDDY_ID and id ~= PLAY_ID then
            c.asked = true
            Coop.send_to(id, "verq", "")
            Coop.send_to(id, "ver", VERSION)
        end
        if type(id) == "number" and not c.got and not c.told and game_time - (c.at or game_time) > 25 and id ~= BUDDY_ID and id ~= PLAY_ID
           and Net.players[id] and not VerCheck.told[tostring(c.name)] then
            c.told = true
            VerCheck.told[tostring(c.name)] = true
            ver_popup(("%s has an older mod version (before 1.4.8) - update so both use the same launcher version!"):format(c.name or "A player"))
        end
    end
end)

------------------------------------------------------------------------ settings check
-- Friends with different launcher switches (speedrun, harder enemies, shared items...) play different games.
-- Each player tells every newcomer its switches ("cfg"); a difference is shown in the game and written to
-- settings_friend.txt - the launcher then offers to take the friend's switches and restarts the game.
-- (only switches that change what others see; fps / graphics / messages are each player's own)
Net.SET_KEYS = { speedrun = "Speedrun mode", sync_activations = "Doors & puzzles", sync_destroy = "Picked-up items",
    sync_inventory = "Shared inventory", sync_hands = "Shared hands", sync_physics = "Pullable objects",
    bg_levels = "Friends' areas loaded", sync_minigames = "Minigames", auto_follow = "Follow out of chases",
    respawn_at_friend = "Respawn at a friend", boost = "Solid friends", hard_mode = "Harder enemies",
    sync_huggy = "Shared monsters" }
Net.set_diff, Net.set_told = {}, {}
Net.SET_FILE = MOD_DIR .. "\\settings_friend.txt"
function Net.settings_line()
    local t = {}
    for k in pairs(Net.SET_KEYS) do
        local v = Config[k]
        if v == true or v == false then t[#t + 1] = k .. "=" .. (v and "1" or "0") end
    end
    table.sort(t)
    return table.concat(t, ",")
end
-- one offer at a time: the friend with the lowest id who differs
function Net.write_set_diff()
    local best
    for id, d in pairs(Net.set_diff) do if not best or id < best then best = id end end
    local d = best and Net.set_diff[best]
    if not d then pcall(os.remove, Net.SET_FILE); return end
    local f = io.open(Net.SET_FILE, "w")
    if not f then return end
    f:write("name=", d.name, "\n")
    local ks = {}
    for k in pairs(d.keys) do ks[#ks + 1] = k end
    table.sort(ks)
    for _, k in ipairs(ks) do f:write(k, "=", d.keys[k] and "true" or "false", "\n") end
    f:close()
end
table.insert(Handlers.join, function(id) if id < 900 then Coop.send_to(id, "cfg", Net.settings_line()) end end)
table.insert(Handlers.leave, function(id)
    if Net.set_diff[id] then Net.set_diff[id] = nil; Net.write_set_diff() end
end)
Coop.on("cfg", function(from, s)
    if from >= 900 then return end
    local pl = Net.players[from]
    local name = pl and pl.name or "A player"
    local keys, words = {}, {}
    for k, v in tostring(s or ""):gmatch("([%w_]+)=([01])") do
        local mine = Config[k]
        if Net.SET_KEYS[k] and (mine == true or mine == false) and (v == "1") ~= mine then
            keys[k] = v == "1"
            words[#words + 1] = Net.SET_KEYS[k] .. (v == "1" and " on" or " off")
        end
    end
    Net.set_diff[from] = #words > 0 and { name = name, keys = keys } or nil
    Net.write_set_diff()
    local key = name .. "=" .. tostring(s)
    if #words > 0 and not Net.set_told[key] then
        Net.set_told[key] = true
        table.sort(words)
        ver_popup(("%s plays with other settings: %s. Switch to the launcher to take them."):format(name, table.concat(words, ", ")))
    end
end)

-- a short line when the game starts: mod version and the room code (1.8.2: once per game start - it came after
-- every area load / checkpoint reload before)
table.insert(Handlers.tick, function(_, have)
    if Net.banner_done then return end
    if not have then Net.banner_at = nil; return end
    Net.banner_at = Net.banner_at or game_time + 2.5
    if game_time < Net.banner_at then return end
    Net.banner_done, Net.banner_at = true, nil
    local P2 = _G.PoppyCoop
    local room = tostring(Config.room or ""):upper()
    if P2 and P2.popup then
        pcall(P2.popup, ("v%s  -  code: %s"):format(VERSION, room ~= "" and room or "-"), "join", "PoppyCoop")
    end
end)

------------------------------------------------------------------------ init
load_config()
pcall(os.remove, Net.SET_FILE)        -- an offer from the last session is out of date
-- 1.7.7: a settings save the game left empty (game killed while saving) breaks its options menu - nothing
-- can be changed any more and brightness/graphics stay wrong. Move it aside; the game writes a new one.
if CHAPTER == 2 then
    pcall(function()
        local d = (os.getenv("LOCALAPPDATA") or "") .. "\\Playtime_Prototype4\\Saved\\SaveGames\\"
        for _, n in ipairs({ "SG_Graphics2.sav", "SG_Audio2.sav" }) do
            local f = io.open(d .. n, "rb")
            if f then
                local head = f:read(4); f:close()
                if head ~= "GVAS" then
                    pcall(os.remove, d .. n .. ".broken")
                    os.rename(d .. n, d .. n .. ".broken")
                    log("game save %s was broken (empty) - moved aside, the game makes a new one", n)
                end
            end
        end
    end)
end
log("v%s loaded from %s | chapter %d%s | window %d | mode=%s name=%s host=%s:%d", VERSION, MOD_DIR, CHAPTER, EXPERIMENTAL and " (experimental)" or "", SLOT + 1, Config.mode, Config.name, Config.host_ip, Config.port)
do local t = {}; for a, b in pairs(_G.FIELDS) do t[#t + 1] = a .. " = " .. b end; table.sort(t); log("struct fields: %s", #t == 0 and "all as we write them" or "different in this game: " .. table.concat(t, ", ")) end

-- Expose for sibling modules (doors/puzzles etc. live in separate files)
_G.PoppyCoop = { KB = KB, TARGET_RGB = TARGET_RGB, net_now = function() net_poll(nil) end, PingList = function() return Ping.list end, assets_changed = Game.assets_changed, crumb = crumb, late = late, Late = Late, Coop = Coop, Net = Net, Game = Game, Config = Config, log = log, valid = valid, try = try, CHAPTER = CHAPTER, load_async = load_async,
                 Handlers = Handlers, MOD_DIR = MOD_DIR, Puppets = Puppets, Perf = Perf, Tint = Tint, G1A = G1A, SafeUE = SafeUE, nm = SafeUE.nm, engine = SafeUE.engine, G1_SHIFT = G1_SHIFT, M1_GRIP = M1_GRIP, G1_TIP = G1_TIP, game_time = function() return game_time end,
                 EXPERIMENTAL = EXPERIMENTAL, SLOT = SLOT, H2 = H2, tp_request = function(w, auto) TpReq, Game.tp_auto = w or true, auto == true end }
_G.PoppyCoop.chat_send = Ping.say
_G.PoppyCoop.VERSION = VERSION
_G.PoppyCoop.VerCheck = VerCheck                -- (own_script, tests)
_G.PoppyCoop.hide_figures = Game.hide_figures
-- experimental chapters: world sync (doors, items, levels...) only when the launcher's "Try world sync" is on
local EXP_WORLD = Config.exp_world == true or Config.exp_world == "true"
-- (no new local here: main.lua is at Lua's 200-locals limit) Chapter 5 has its own, state based world sync
-- Chapter 3 too (coop_ch3.lua: state based like Chapter 5, always on - no "Try world sync" / coop_world needed)
for _, m in ipairs(CHAPTER == 5 and { "coop_ch5", "coop_ch5w", "coop_extra" } or CHAPTER == 3 and { "coop_ch3", "coop_extra" } or ((EXPERIMENTAL and not EXP_WORLD) and { "coop_extra" } or { "coop_world", "coop_extra" })) do
    local ok, err = pcall(require, m)
    if not ok and not tostring(err):find("not found") then log("module %s: %s", m, tostring(err)) end
end
-- end of a late joiner's catch-up batch (all modules' join handlers above sent theirs; see coop_world P.Fresh)
table.insert(Handlers.join, function(id) Coop.send_to(id, "lend", "1") end)
