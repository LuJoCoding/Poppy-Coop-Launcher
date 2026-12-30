-- PoppyCoop - Chapter 3 shared "watcher" monsters (playtest 2026-12-07: B8 Miss Delight, B9 CatNap, B10 teddy)
--
-- Every game runs its own copy of a monster against its own pawn. These monsters only make sense as ONE monster
-- for the whole team, so for each of them ONE player is the AUTHORITY - the player the monster focuses: the
-- NEARER one (hysteresis, so it doesn't flip back and forth). The authority's game runs the monster as the game
-- does (it already focuses its own pawn = the nearer player); every other game turns its own copy's brain off
-- and shows the authority's monster (transform / rotation from the authority's state line, smoothed per frame).
-- When the friend comes nearer, the roles swap: the friend's game takes over from the same pose.
--
--   B10 teddy statue (HSH, BP_RotatingStatue_C): the Blueprint tick turns RotatePivot toward the player in its
--       sight sphere (BeginSight r 1000) while it has its battery (IsPowered). Authority = nearer player in the
--       zone. The mod turns RotatePivot in every game (Blueprint tick off): the authority toward itself, the others follow its yaw.
--       A battery taken in one game (IsPowered false) stops the statue for everybody.
--       state token " T3=<zone 0|1>,<powered 0|1>,<pivot yaw>,<my distance>,<authority 0|1>"
--   B8 Miss Delight (School, BP_Teacher_C : SchoolToyCharacter, native sight check + SchoolToyController BT):
--       Authority = nearer player while the chase runs (level script IsTeacherChaseActive). Followers:
--       DisableAI() + her transform follows the authority's (interpolated per frame); each player sends "I see
--       her" (camera cone + LineOfSightTo) and the authority freezes her (CustomTimeDilation 0) while a friend
--       looks - the game itself freezes her for its own player.
--       state token " M3=<active>,<sees>,<auth>,<frozen>,<dist>,<x>,<y>,<z>,<yaw>,<speed>,<final chase>"
--   B9 CatNap (Final Encounter, NappyCatEncounterManager): only observed + logged so far (see the CatNap section).
--
-- Config: boss3 (default on). Kept actors are found again by path every time (an area can stream out and free
-- them). UE4SS in Chapter 3: pcall doesn't catch every engine error - only UFunctions with known parameters.
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
if not P then return nil end
if P.Boss3 and P.Boss3.unhook then P.Boss3.unhook() end   -- (dev reload: dofile again replaces the old handlers)
local Coop, plog, valid, try, Game, Cfg = P.Coop, P.log, P.valid, P.try, P.Game, P.Config

local B = { stats = {}, ring = {} }
-- (round 10) the last 60 boss3 log lines are kept in B.ring as well: the UE4SS.log of a test install belongs to the
-- window started last, so a test tool reads the other window's lines from here
local function log(fmt, ...)
    plog(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    local r = B.ring
    r[#r + 1] = ("%.1f %s"):format(os.clock(), ok and s or tostring(fmt))
    if #r > 60 then table.remove(r, 1) end
end
P.Boss3 = B
local M_HSH, M_SCH, M_FIN = "MP_HomeSweetHome_Main", "MP_School_Main", "MP_FinalEncounter_Main"
local STALE = 3          -- s: a friend's state line older than this doesn't count
local function now() return P.game_time and P.game_time() or os.clock() end
local function enabled() local v = Cfg.boss3; return v == nil or v == true or v == "true" end
local function adiff(a, b) return (a - b + 540) % 360 - 180 end
local function d3(a, b) local x, y, z = a.X - b.X, a.Y - b.Y, a.Z - b.Z; return math.sqrt(x * x + y * y + z * z) end
local function v3(l) return l and { X = l.X, Y = l.Y, Z = l.Z } end
local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end

local Logged = {}
local function log1(key, fmt, ...) if not Logged[key] then Logged[key] = true; log("boss3: " .. fmt, ...) end end

-- friends in our map: { id, pos, dead, s = state line }
function B.friends()
    local out, t = {}, now()
    for id, pl in pairs(P.Net.players or {}) do
        local s = pl.state
        if type(s) == "string" and (not pl.state_time or t - pl.state_time < STALE) then
            local x, y, z, fl, map = s:match("^(%S+) (%S+) (%S+) %S+ %S+ (%d+) (%S+)")
            if map == Game.map and tonumber(x) then
                out[#out + 1] = { id = id, pos = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) },
                    dead = ((tonumber(fl) or 0) & 16) ~= 0, s = s }
            end
        end
    end
    return out
end
local function my_pos()
    local pawn = Game.pawn
    if not valid(pawn) then return nil end
    return v3(try(function() return pawn:K2_GetActorLocation() end))
end

-- one actor of a class, cached by its path (never the old wrapper: its level may have been freed)
local Find = {}
function B.find(cls)
    local c = Find[cls]
    if not c then c = {}; Find[cls] = c end
    if c.path then
        local a = try(StaticFindObject, c.path)
        if valid(a) then return a end
        c.path = nil
    end
    local t = now()
    if t < (c.next or 0) then return nil end
    -- (review 2026-12-07 perf: FindAllOf walks the whole object array - several ms; not there -> 2 s, then 4 s)
    c.miss = (c.miss or 0) + 1
    c.next = t + (c.miss > 2 and 4 or 2)
    for _, a in ipairs(try(function() return FindAllOf(cls) end) or {}) do
        local full = valid(a) and try(function() return a:GetFullName() end)
        if full and not full:find("Default__", 1, true) then
            c.path, c.miss = full:match("^%S+ (.+)$"), 0
            log1("found " .. cls .. c.path, "%s = %s", cls, c.path)
            return a
        end
    end
    return nil
end

-- authority = the nearest candidate, but the player who already holds it (claims it in his state line) keeps it
-- until another one is HYST nearer. Distances are the ones each player measures in his own game and sends, so all
-- games decide on the same numbers; when two claim at once (a hand-over) the nearer claimant wins everywhere.
-- cands = { { id = "me" | player id, d = distance, claim = true/false } }  (our own claim = st.owner == "me")
local function pick(st, cands, hyst)
    local best, holder
    local function nearer(a, b) return not b or a.d < b.d or (a.d == b.d and tostring(a.id) < tostring(b.id)) end
    for _, c in ipairs(cands) do
        if c.id == "me" then c.claim = st.owner == "me" end
        if nearer(c, best) then best = c end
        if c.claim and nearer(c, holder) then holder = c end
    end
    local o = nil
    if best then o = (holder and holder.d <= best.d + hyst) and holder.id or best.id end
    if st.owner ~= o then
        log("boss3: %s focuses %s", st.name, o == "me" and "me" or o and ("player " .. tostring(o)) or "nobody")
        st.owner = o
    end
    return o
end

------------------------------------------------------------------------------------------- B10 teddy statue
local TD = { name = "teddy", token = "", owner = nil, frozen_tick = false, yaw = nil }
B.TD = TD
-- With friends here the statue's own Blueprint tick is switched off in every game (its BeginSight overlap
-- switches it on: checked every frame) and the mod turns RotatePivot itself: the authority toward its own pawn,
-- the others to the authority's yaw. Checked live: the Blueprint only turns while its player moves, CustomTimeDilation
-- 0 doesn't stop it, and after its tick was off and on again it sometimes didn't turn any more - so it is not used
-- while friends are here. Alone (no friend's T3 token) the game runs it as before.
local TURN = 150           -- deg/s
local function td_set_tick(a, own, zone)
    if own then
        if zone and not a:IsActorTickEnabled() then a:SetActorTickEnabled(true) end
        if TD.frozen_tick then TD.frozen_tick = false; log("boss3: teddy runs on its own again (no friend here)") end
        return
    end
    if a:IsActorTickEnabled() then a:SetActorTickEnabled(false) end
    if not TD.frozen_tick then TD.frozen_tick = true; log("boss3: teddy turned by the mod (shared)") end
end
local function td_turn(piv, r, to, dt, rate)
    local d = adiff(to, r.Yaw)
    if math.abs(d) < 0.05 then return end
    local step = rate and clamp(d, -rate * dt, rate * dt) or d * math.min(1, dt * 12)
    piv:K2_SetWorldRotation(ROT(r.Pitch, r.Yaw + step, r.Roll), false, POUT(), true)
end
function TD.tick(dt)
    dt = dt or 0.03
    if Game.map ~= M_HSH then TD.token = ""; return end
    -- (review 2026-12-07 perf: nobody in its sight sphere = nothing turns -> 4x a second is enough)
    if now() < (TD.idle_until or 0) then return end
    local a = B.find("BP_RotatingStatue_C")
    if not a then TD.token = ""; return end
    local piv = a.RotatePivot
    if not valid(piv) then log1("td piv", "teddy: no RotatePivot"); return end
    local sl, r = a:K2_GetActorLocation(), ROTIN(piv:K2_GetComponentRotation())
    local me = my_pos()
    -- in its sight = inside its BeginSight sphere (r 1000; EndSight r 1100 lets go)
    local myd = me and d3(me, sl) or 1e9
    TD.zone = myd < (TD.zone and 1100 or 1000)
    local zone, pw = TD.zone, a.IsPowered == true
    TD.token = (" T3=%d,%d,%.1f,%.0f,%d"):format(zone and 1 or 0, pw and 1 or 0, r.Yaw, myd, TD.owner == "me" and 1 or 0)
    local cands, by, any = {}, {}, false
    if zone and not Game.dead then cands[#cands + 1] = { id = "me", d = myd } end
    local stopped                                         -- a friend's statue lost its battery: frozen for all
    for _, f in ipairs(B.friends()) do
        local z, p, y, fd, au = f.s:match(" T3=(%d),(%d),(%-?[%d%.]+),([%d%.]+),(%d)")
        if z then
            any = true
            by[f.id] = tonumber(y)
            if z == "1" and not f.dead then cands[#cands + 1] = { id = f.id, d = tonumber(fd), claim = au == "1" } end
            if p == "0" then stopped = tonumber(y) end
        end
    end
    TD.idle_until = (#cands == 0) and now() + 0.25 or nil
    if not any then TD.owner = nil; td_set_tick(a, true, zone); return end
    td_set_tick(a, false)
    local owner = pick(TD, cands, 120)
    if not pw then return end                              -- (no battery here: it stands still)
    if stopped then td_turn(piv, r, stopped, dt); return end
    if owner == "me" then
        td_turn(piv, r, math.deg(math.atan(me.Y - sl.Y, me.X - sl.X)), dt, TURN)
    elseif owner ~= nil and by[owner] then
        td_turn(piv, r, by[owner], dt)
    end
end
function TD.reset() TD.owner, TD.frozen_tick, TD.token, TD.idle_until = nil, false, "", nil end

------------------------------------------------------------------------------------------- B8 Miss Delight
local MD = { name = "Miss Delight", token = "", owner = nil, ai_off = false, frozen = false, tgt = nil, sees = false,
    next_see = 0, ls_next = 0, active = false }
B.MD = MD
local LS_SCH = "1_Functionality_School_Proto4_2_C"
local SEE_COS = 0.72       -- cos of the half view angle that counts as "looking at her" (~44 deg)
local SEE_MAX = 4000       -- uu
-- she hunts in this game: level script flag IsTeacherChaseActive (read twice a second), or - round 9 LIVE - her own
-- hunt state: the School's final chase (TriggerBox_1, y 17825) sets ASchoolToyCharacter.bInFinalSequence + PlayerCharacter
-- and IsTeacherChaseActive stays FALSE the whole time (the round-1 code never saw that chase). PlayerCharacter (her
-- target pawn) is set whenever the level script let her hunt. Not while hidden.
local function md_active(a)
    local t = now()
    if t >= MD.ls_next then
        MD.ls_next = t + 0.5
        local ls = B.find(LS_SCH)
        local v = ls and try(function() return ls.IsTeacherChaseActive end)
        MD.chase = v == true
        MD.fin = try(function() return a.bInFinalSequence end) == true
        MD.hunt = valid(try(function() return a.PlayerCharacter end))
    end
    return (MD.chase or MD.fin or MD.hunt) and a.bHidden ~= true
end
-- do we look at her? (camera cone + the controller's line of sight)
local function md_sees(a)
    local pc = Game.pc
    local cm = valid(pc) and try(function() return pc.PlayerCameraManager end)
    if not valid(cm) then return false end
    local cl, cr = cm:GetCameraLocation(), ROTIN(cm:GetCameraRotation())
    local al = a:K2_GetActorLocation()
    local dx, dy, dz = al.X - cl.X, al.Y - cl.Y, al.Z + 40 - cl.Z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist > SEE_MAX or dist < 1 then return dist < 1 end
    local p, y = math.rad(cr.Pitch), math.rad(cr.Yaw)
    local fx, fy, fz = math.cos(p) * math.cos(y), math.cos(p) * math.sin(y), math.sin(p)
    if (fx * dx + fy * dy + fz * dz) / dist < SEE_COS then return false end
    return pc:LineOfSightTo(a, { X = 0, Y = 0, Z = 0 }, false) == true
end
-- her brain on/off. Off (follower): DisableAI + no jumpscare here (bDisableJumpScare - she can only catch the
-- authority = the nearer player in his own game; a follower who comes nearer becomes the authority). Re-sent every
-- 3 s while off (the level script may switch her on again, e.g. when the follower walks into the final-chase box).
-- On after being a follower (round 9 hand-over): she gets OUR pawn as target (PlayerCharacter) and the friend's
-- final-chase mode, then EnableAI + SetBBCanMove(true) (LIVE b9: EnableAI alone does not make her walk).
local function md_ai(a, on, fin)
    local t = now()
    if MD.ai_off == not on and (on or t < (MD.ai_t or 0)) then return end
    local was_off = MD.ai_off
    MD.ai_off, MD.ai_t = not on, t + 3
    local path = try(function() return a:GetFullName() end)
    path = path and path:match("^%S+ (.+)$")
    -- (BT start/stop: in the late queue, outside the actor tick)
    P.late(function()
        local m = path and StaticFindObject(path)
        if not valid(m) then return end
        if on then
            m.bDisableJumpScare = MD.djs0 == true
            if was_off then
                local pawn = Game.pawn
                if valid(pawn) then m.PlayerCharacter = pawn end
                if fin then m.bInFinalSequence = true end
            end
            m:EnableAI()
            local c = m.Controller
            if was_off and valid(c) then c:SetBBCanMove(true) end
        else
            if MD.djs0 == nil then MD.djs0 = m.bDisableJumpScare == true end
            m.bDisableJumpScare = true
            m:DisableAI()
        end
    end, "boss3 ai")
    if was_off ~= MD.ai_off then log("boss3: Miss Delight %s", on and "AI on (runs here)" or "AI off (follows the friend's)") end
end
local function md_freeze(a, on)
    if MD.frozen == on then return end
    MD.frozen = on
    a.CustomTimeDilation = on and 0.0 or 1.0
    log("boss3: Miss Delight %s", on and "frozen (a friend looks at her)" or "moves again")
end
-- the chase is over here: time runs again; her AI is NOT switched back on (the game ends the chase with her brain
-- off - switching it on here could wake her up after the chase)
local function md_release(a)
    if a then
        md_freeze(a, false)
        if MD.djs0 ~= nil then a.bDisableJumpScare = MD.djs0; MD.djs0 = nil end
        -- (round 9: we only showed the friend's hunt - our game never started its own: she goes back to the spot
        -- where our game keeps her, so our level script finds her where it expects her)
        if MD.home and not (MD.fin or MD.chase or MD.hunt) then
            a:K2_SetActorLocationAndRotation(MD.home.l, ROT(0, MD.home.yaw, 0), false, POUT(), true)
        end
    end
    MD.home = nil
    MD.ai_off, MD.owner, MD.tgt = false, nil, nil
end
function MD.tick(dt)
    if Game.map ~= M_SCH then MD.token = ""; if MD.ai_off or MD.frozen then MD.ai_off, MD.frozen = false, false end; return end
    local t = now()
    if t < (MD.idle_until or 0) then return end           -- (review perf: nobody hunted here or by a friend -> 4x a second)
    local a = B.find("BP_Teacher_C")
    if not a then MD.token = ""; return end
    local act = md_active(a) and not Game.dead
    MD.active = act
    local al = a:K2_GetActorLocation()
    local me = my_pos()
    local myd = me and d3(me, al) or 1e9
    local fr = B.friends()
    local cands, info = {}, {}
    if act then cands[#cands + 1] = { id = "me", d = myd } end
    local friend_sees, any = false, false
    for _, f in ipairs(fr) do
        local ac, se, au, fz, dd, x, y, z, yw, sp, fi = f.s:match(" M3=(%d),(%d),(%d),(%d),([%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+),([%d%.]+),?(%d?)")
        if ac == "1" and not f.dead then
            any = true
            -- distance as that player measures it in his own game (both games then pick the same player)
            cands[#cands + 1] = { id = f.id, d = tonumber(dd), claim = au == "1" }
            info[f.id] = { auth = au == "1", frozen = fz == "1", pos = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) },
                yaw = tonumber(yw), speed = tonumber(sp), fin = fi == "1" }
        end
        -- (round 9 LIVE: a friend whose own game never started her hunt - follower only - looks at her too)
        if se == "1" and not f.dead then friend_sees = true end
    end
    -- (round 9: a friend's hunt counts even if ours never started - she is ONE monster: we show his)
    if not act and not any then
        if MD.ai_off or MD.frozen or MD.owner then md_release(a) end
        MD.token = (" M3=0,0,0,0,0,%.0f,%.0f,%.0f,0,0,0"):format(al.X, al.Y, al.Z)
        MD.idle_until = t + 0.25
        return
    end
    if t >= MD.next_see then MD.next_see = t + 0.1; MD.sees = md_sees(a) end
    local owner = pick(MD, cands, 300)
    local r = ROTIN(a:K2_GetActorRotation())
    local fin = (MD.fin and 1 or 0)
    if owner == "me" then
        local src = MD.last_src
        md_ai(a, true, src and src.fin)
        md_freeze(a, friend_sees)              -- a friend looks at her: she stands still for all
        local vel = try(function() return a:GetVelocity() end)
        local sp = vel and math.sqrt(vel.X * vel.X + vel.Y * vel.Y) or 0
        MD.token = (" M3=1,%d,1,%d,%.0f,%.0f,%.0f,%.0f,%.1f,%.0f,%d"):format(MD.sees and 1 or 0, MD.frozen and 1 or 0, myd,
            al.X, al.Y, al.Z, r.Yaw, sp, fin)
        return
    end
    -- follower: no brain here; her pose comes from the authority (smoothed). Our own "active" is still sent (a dead
    -- or not-yet-hunted game is no candidate), our "I see her" too - the authority freezes her for it.
    if not MD.home and not act then MD.home = { l = { X = al.X, Y = al.Y, Z = al.Z }, yaw = r.Yaw } end
    md_ai(a, false)
    MD.token = (" M3=%d,%d,0,0,%.0f,%.0f,%.0f,%.0f,%.1f,0,%d"):format(act and 1 or 0, MD.sees and 1 or 0, myd, al.X, al.Y, al.Z, r.Yaw, fin)
    local src = owner and info[owner]
    if not src or not src.auth then return end            -- (the new authority hasn't sent its pose yet)
    MD.last_src = src
    md_freeze(a, src.frozen)
    if src.frozen then return end
    local k = math.min(1, (dt or 0.03) * 10)
    local to = src.pos
    -- far off: jump there - but only once the far pose stays 1.5 s (round 9 LIVE: when she catches the authority
    -- his game puts her back to her start BEFORE his death shows (1 s rule) - the new authority must keep her
    -- where she was, not walk her back across the School)
    if d3(al, to) > 800 then
        MD.jump_t = MD.jump_t or now()
        if now() - MD.jump_t < 1.5 then return end
        k = 1
    else
        MD.jump_t = nil
    end
    local nl = { X = al.X + (to.X - al.X) * k, Y = al.Y + (to.Y - al.Y) * k, Z = al.Z + (to.Z - al.Z) * k }
    local ny = r.Yaw + adiff(src.yaw, r.Yaw) * k
    a:K2_SetActorLocationAndRotation(nl, ROT(0, ny, 0), false, POUT(), true)
end
function MD.reset() MD.owner, MD.ai_off, MD.frozen, MD.token, MD.chase, MD.idle_until, MD.fin, MD.hunt, MD.djs0, MD.last_src, MD.ai_t, MD.dead_t, MD.reload_sent, MD.home, MD.jump_t = nil, false, false, "", false, nil, false, false, nil, nil, nil, nil, nil, nil, nil end

------------------------------------------------------------------------------------------- B9 CatNap (observer)
-- NOT shared yet - only watched and LOGGED, so the next 2-player playtest tells us what to sync. What is known
-- (PDB + live 2026-12-07): BP_NappyCatEncounterManager_C (NappyCatEncounterManager: Paranoia, CurrentBossCat,
-- SpawnFakeNappyCat(), UpdateCatsState(Cat), EndEncounter(), SetRealCatEnabled(b), SetCanHatchAttack(b)) spawns
-- fake cats (AFakeNappyCat, runtime names) and moves the real one (NappyCatBase, CurrentCatState ECatState 0 Waiting
-- 1 Patrolling 2 Attacking 3 HatchAttack, bIsRealCat, bHitByFlare, SetHitByFlare(b)) along random attack splines -
-- so every game picks its own direction. Steam blockers (SteamBlockers.bPowered, EnableSteam(bContinuous) /
-- DisableSteam(bContinuous)) block a spline / the hatch. The fight could not be started in the test save (its
-- trigger had already run), so nothing below changes the game.
local CN = { name = "CatNap", token = "", next = 0, scan = 0, cats = {}, seen = {}, par = nil }
B.CN = CN
local function num(v) return type(v) == "number" and v or nil end
local function short(full) return full and full:match("([%w_]+)$") or "?" end
-- review M4: the cat properties (CurrentCatState, bHitByFlare, bIsRealCat) are only read on objects whose class
-- really derives from NappyCatBase (a guessed property read on another class can escape pcall in UE4SS)
CN.nb = {}
local function is_nappy(path, c)
    local v = CN.nb[path]
    if v == nil then
        v = false
        local k = try(function() return c:GetClass() end)
        for _ = 1, 12 do
            if not valid(k) then break end
            if try(function() return k:GetFName():ToString() end) == "NappyCatBase" then v = true; break end
            k = try(function() return k:GetSuperStruct() end)
        end
        CN.nb[path] = v
        if not v then log("boss3 catnap: %s is no NappyCatBase - its cat state is not read", short(path)) end
    end
    return v
end
-- Corridor blocks ("steam"/fog) - round 9: POLLED, no hooks. LIVE b8: BP_SteamBlocker_C.bPowered never changes and the
-- Niagara/MetaSound components look the same with and without fog (b9 probe: IsActive/IsPlaying/IsVisible identical).
-- Round 8 took the state from RegisterHook on BP_SteamBlocker_C:OnEnableSteam/OnDisableSteam - and both follower failures
-- of round 8 (22:56 freeze, 23:34 crash group D UE4SS+0xb8820c) came ~25 s after those hooks were registered, i.e.
-- when they first fired (FinishSteamReceiverTut in the follower). Group D = UE4SS lua_instances map race with the
-- 10 ms LoopAsync of the other CH3 mods (AsyncLoadToggle/FullBright) -> no new hooks in the Final at all.
-- What is polled instead (both are the CAUSES of a block, read with properties/UFunctions confirmed live b9):
--   * battery block (permanent): BP_SteamBlockerReceiver_C (pillar sockets A/B) HasPower. Its Blockers field is a
--     TSet (UE4SS 3.0.1 can't read it - exec TIMEOUT b9), so the blocker = the one nearest the socket (A -> C4
--     BP_SteamBlocker_C_0 220 uu, B -> C1 _3 263 uu; LIVE b8 socket A -> fog C4).
--   * green block (short): BP_GreenReceiverBasic_C.GreenPowerReceiver:GetPoweredTime() > 0 (-1 = off; LIVE b9).
--     Shared by calling the same receiver's BeginPower(seconds) in the other games (LIVE b9: GR1 BeginPower(5) ->
--     fog in C1 + the game's own logic), so no receiver -> corridor table is needed for green power.
local function cn_sorted(cls)
    local out = {}
    for _, a in ipairs(try(function() return FindAllOf(cls) end) or {}) do
        local full = valid(a) and try(function() return a:GetFullName() end)
        if full and not full:find("Default__", 1, true) then out[#out + 1] = full:match("^%S+ (.+)$") end
    end
    table.sort(out)
    return out
end
CN.sock, CN.sockb, CN.gr = {}, {}, {}
function CN.observe()
    local t = now()
    if t < CN.next then return end
    CN.next = t + 0.5
    local steam_now = false
    if t >= CN.scan then
        -- (review 2026-12-07 perf: ONE FindAllOf per step (each walks the whole object array, several ms) - all three
        -- in one frame every 0.5-2 s were a visible hitch in the Final)
        CN.scan = t + (CN.enc and 0.5 or 2)
        CN.step = (CN.step or 0) % 3 + 1
        CN.found = CN.found or {}
        local cls = ({ "NappyCatBase", "FakeNappyCat" })[CN.step]
        steam_now = CN.step == 3
        if cls then
            local got = {}
            for _, c in ipairs(try(function() return FindAllOf(cls) end) or {}) do
                local full = valid(c) and try(function() return c:GetFullName() end)
                local path = full and not full:find("Default__", 1, true) and full:match("^%S+ (.+)$")
                if path then
                    got[#got + 1] = path
                    if not CN.seen[path] then CN.seen[path] = {}; log("boss3 catnap: new %s %s", cls, short(path)) end
                end
            end
            CN.found[cls] = got
            local cats, dup = {}, {}
            for _, k in ipairs({ "NappyCatBase", "FakeNappyCat" }) do
                for _, path in ipairs(CN.found[k] or {}) do
                    if not dup[path] then dup[path] = true; cats[#cats + 1] = path end   -- (a subclass is found twice)
                end
            end
            CN.cats = cats
        end
    end
    if steam_now then
        CN.bpath = cn_sorted("SteamBlockers")
        if #CN.sock == 0 or #CN.gr == 0 then
            CN.sock, CN.gr, CN.sockb = cn_sorted("BP_SteamBlockerReceiver_C"), cn_sorted("BP_GreenReceiverBasic_C"), {}
            -- socket j -> nearest blocker (path), once per level
            for j, sp in ipairs(CN.sock) do
                local r = try(StaticFindObject, sp)
                local rl = valid(r) and try(function() return r:K2_GetActorLocation() end)
                local best, bd
                for _, bp in ipairs(CN.bpath) do
                    local b = try(StaticFindObject, bp)
                    local bl = rl and valid(b) and try(function() return b:K2_GetActorLocation() end)
                    if bl and (not bd or d3(rl, bl) < bd) then best, bd = bp, d3(rl, bl) end
                end
                CN.sockb[j] = best
                if best then log("boss3 catnap: steam socket %s -> blocker %s (%.0f uu)", short(sp), short(best), bd) end
            end
        end
    end
    local m = B.find("BP_NappyCatEncounterManager_C")
    local par = m and num(try(function() return m.Paranoia end))
    if par and CN.par and math.abs(par - CN.par) > 0.05 then log("boss3 catnap: paranoia %.2f", par) end
    CN.par = par or CN.par
    for _, path in ipairs(CN.cats) do
        local c = try(StaticFindObject, path)
        local o = CN.seen[path]
        if valid(c) and o and is_nappy(path, c) then
            local st = num(try(function() return c.CurrentCatState end))
            local hit = try(function() return c.bHitByFlare end) == true
            local hid = try(function() return c.bHidden end) == true
            if st ~= o.st or hit ~= o.hit or hid ~= o.hid then
                local l = try(function() return c:K2_GetActorLocation() end)
                -- (1.9.1, X5: the normal waves 0 <-> 1 of the fakes filled a fifth of the log)
                local real = try(function() return c.bIsRealCat end) == true
                if o.st == nil or real or o.real or hid ~= o.hid or st == 3 then log("boss3 catnap: %s state=%s flare=%s hidden=%s real=%s at %s", short(path), tostring(st), tostring(hit),
                    tostring(hid), tostring(try(function() return c.bIsRealCat end) == true),
                    l and ("%.0f %.0f %.0f"):format(l.X, l.Y, l.Z) or "?") end
                o.st, o.hit, o.hid, o.real = st, hit, hid, real
            end
        end
    end
end

-- SHARED FIGHT (FIGHT_GUIDE.md from the user's video 2026-12-08). Every game in the Final sends its fight state
-- " N3=<running>,<console slots bits>,<steam socket bits>,<hatch>,<tutorial bits>" (slots = BP_ReceiverNew_C_0..3 with a
-- battery, sockets = BP_SteamBlockerReceiver_C with a battery in path order, hatch = LS bHatchAttackOngoing). The
-- SHARED fight = the running fight that already is the shared one (sticky), else the lowest player id among the
-- running fights. Its game runs CatNap and appends its cats "/<x>,<y>,<z>,<yaw>,<state>,<hidden>,<real>" (path
-- order). Every other game:
--   * shows the shared fight's cats as VISUAL-ONLY puppets (b7) = engine SkeletalMeshActors with the CatNap mesh +
--     materials of the cutscene cat already loaded in this game (no AI, no collision, no game logic, still pose), at
--     most 8, hidden like the authority's cats. Real cat Blueprints spawned here crashed/froze the follower in all 3
--     b6 runs. Our flare: the torch gun's GetCurrentTorches() drops -> the camera ray of that shot is checked against
--     the visible puppets -> "b3 H <i>" -> the authority calls SetHitByFlare(true) on cat i (fake dissolves).
--   * if its OWN fight runs too (it filled its own console slot 1): that fight is muted (cn_mute), not puppeted.
--   * corridor blocks are shared between all games (cn_corridors; round 9 polled, no hooks).
--   * console batteries, timer, hatch, death/reset: the authority's game decides; others get popups (start,
--     battery n of 4, hatch attack, fight over). (Inserting a battery by script is impossible - checked.)
-- Round 8 kept it default OFF (follower freeze/crash ~25 s after the steam-event hooks were registered); round 9 removed
-- every hook from this module -> default ON (Cfg.boss3_catnap = false switches it off), see reports/boss.md round 9.
local function cn_on() local v = Cfg.boss3_catnap; return v == nil or v == true or v == "true" end   -- (round 9: default ON)
-- b7: visual-only puppets in a follower whose own fight does not run (Cfg.boss3_catnap_spawn = false switches them off;
-- the b6 option of spawning real NappyCatClass actors is gone - it crashed the follower)
local function cn_spawn_on() local v = Cfg.boss3_catnap_spawn; return v == nil or v == true or v == "true" end
-- (1.9.0) the puppets play the cat's walk montage (Cfg.boss3_catnap_anim = false: still pose as before)
local function cn_anim_on() local v = Cfg.boss3_catnap_anim; return v == nil or v == true or v == "true" end
local FIN_LVL = "/Game/Maps/FinalEncounter/Sublevels/MP_FinalEncounter_Functionality.MP_FinalEncounter_Functionality:PersistentLevel."
CN.puppet, CN.hits, CN.sent, CN.bpath, CN.fr = {}, {}, {}, {}, {}
CN.vis, CN.src, CN.pool, CN.froz = {}, nil, {}, {}
local function cn_enc()
    local ls = B.find("MP_FinalEncounter_Functionality_C")
    return ls ~= nil and try(function() return ls.bEncounterOngoing end) == true
end
local function cn_list()
    local out = {}
    for _, path in ipairs(CN.cats) do
        if not path:find("Cutscene", 1, true) then
            local c = try(StaticFindObject, path)
            if valid(c) and is_nappy(path, c) then out[#out + 1] = { path = path, a = c } end
        end
    end
    table.sort(out, function(x, y) return x.path < y.path end)
    return out
end
-- console slot bits (bit i = BP_ReceiverNew_C_i has a battery) and their count. Round 10: bits 4 and 6 = the two
-- sockets by the hexagon green node (BP_ReceiverNew_C_4 -9900 6820 - holds a battery at the level start, _6 -9500 6820
-- under BP_GreenPower_C_0); they are not counted (n = console batteries only)
local SLOTS = { 0, 1, 2, 3, 4, 6 }
local function cn_slots()
    local bits, n = 0, 0
    for _, i in ipairs(SLOTS) do
        local r = try(StaticFindObject, FIN_LVL .. "BP_ReceiverNew_C_" .. i)
        if valid(r) and try(function() return r.HasPower end) == true then bits = bits + (1 << i); if i <= 3 then n = n + 1 end end
    end
    return bits, n
end
local function cn_blocker(i)
    local path = CN.bpath[i]
    local b = path and try(StaticFindObject, path)
    return valid(b) and b or nil
end
-- socket bits: bit j-1 = pillar socket j (BP_SteamBlockerReceiver_C, path order) holds a battery in THIS game
local function cn_sock_bits()
    local bits = 0
    for j, sp in ipairs(CN.sock) do
        local r = try(StaticFindObject, sp)
        if valid(r) and try(function() return r.HasPower end) == true then bits = bits + (1 << (j - 1)) end
    end
    return bits
end
-- does the object's class (chain) really have this property? (a guessed property read can escape pcall in UE4SS -
-- checked once per class with ForEachProperty, which is safe on classes)
local Props = {}
local function has_prop(o, name)
    local k = try(function() return o:GetClass() end)
    local kn = valid(k) and try(function() return k:GetFName():ToString() end)
    if not kn then return false end
    local key = kn .. "." .. name
    if Props[key] == nil then
        local found = false
        for _ = 1, 12 do
            if not valid(k) or found then break end
            pcall(function() k:ForEachProperty(function(pr) if pr:GetFName():ToString() == name then found = true end end) end)
            k = try(function() return k:GetSuperStruct() end)
        end
        Props[key] = found
        if not found then log("boss3 catnap: %s has no property %s", kn, name) end
    end
    return Props[key]
end
-- hatch attack running = level script bHatchAttackOngoing (only read when the class really has it)
local function cn_hatch()
    local ls = B.find("MP_FinalEncounter_Functionality_C")
    if ls ~= nil and has_prop(ls, "bHatchAttackOngoing") and try(function() return ls.bHatchAttackOngoing end) == true then return true end
    -- (round 10, LIVE b10: the hatch Blueprint's own StartHatchAttack() opens the hatch without the level script's flag -
    -- the hatch's own bIsHatchAttacking counts as well)
    local h = B.find("BP_Nappy_Hatch_C")
    return h ~= nil and try(function() return h.bIsHatchAttacking end) == true
end
-- Poppy's tutorial before the fight (user 2026-12-08: first a battery in a corridor's pillar socket, then a corridor
-- blocked with green power - only then the console takes the first battery). Bits of SecurityRoomTerminal:
-- 1 bTutSteamReceiver, 2 bTutGreenReceiver, 4 bTutGreenPower. A friend ahead of us -> our terminal finishes the same
-- step with its own native functions (0 params): FinishSteamReceiverTut(), FinishGreenSteamTut() (verified live).
CN.tutn = {}
local TUT = { { "bTutSteamReceiver", "FinishSteamReceiverTut" }, { "bTutGreenReceiver", "FinishGreenSteamTut" },
    { "bTutGreenPower", "FinishGreenSteamTut" } }
local function cn_tut_bits()
    local t = B.find("BP_SecurityTerminal_C")
    if not t then return 0 end
    local bits = 0
    for i, d in ipairs(TUT) do if try(function() return t[d[1]] end) == true then bits = bits + (1 << (i - 1)) end end
    return bits
end
-- (round 9: bTutGreenPower is only set by the console start itself - FinishGreenSteamTut() does not set it, so it was
-- called every 3 s forever (LIVE b9 R6). Every step is tried at most twice per level now (CN.tutn).)
local function cn_tut_follow(friend_bits)
    local mine = cn_tut_bits()
    if now() < (CN.tut_t or 0) then return end
    -- (round 10) Poppy's tutorial has not started here (nobody looked at the monitor yet - TutorialCurr 1): start it with
    -- the terminal's own native StartTutorial() (0 params) first - LIVE b10: a follower whose fight was started by the
    -- console mirror without it had a blank monitor, and after a reload the steps only advanced from step 2 on
    local term = B.find("BP_SecurityTerminal_C")
    if term and not CN.tut_started and (num(try(function() return term.TutorialCurr end)) or 0) <= 1 then
        CN.tut_started, CN.tut_t = true, now() + 3
        term:StartTutorial()
        log("boss3 catnap: friend is ahead in Poppy's tutorial -> StartTutorial() here")
        return
    end
    for i, d in ipairs(TUT) do
        local m = 1 << (i - 1)
        if friend_bits & m ~= 0 and mine & m == 0 and (CN.tutn[i] or 0) < 2 then
            local t = B.find("BP_SecurityTerminal_C")
            if t then
                CN.tut_t = now() + 3
                CN.tutn[i] = (CN.tutn[i] or 0) + 1
                t[d[2]](t)
                log("boss3 catnap: friend finished tutorial step %s -> %s()", d[1], d[2])
                return
            end
        end
    end
end
-- b7 VISUAL puppets (follower whose own fight does not run): plain engine SkeletalMeshActors, no AI / collision /
-- game logic, no animation. Mesh + materials come from a cat already loaded in this game (the cutscene cat
-- BP_NappyBase_Cutscene_C_0 - always in the Final level; LIVE b7 probe: SK_NappyCat_Main, MI_NappyCat_Main/_Eye,
-- mesh -225 uu below the actor, yaw -90). Only paths are kept (looked up again every use);
-- the engine destroys the actors with the level (CN.reset forgets them), cn_restore destroys them when the fight ends.
local SKA_CLS, SKC_CLS = "/Script/Engine.SkeletalMeshActor", "/Script/Engine.SkeletalMeshComponent"
local VIS_MAX = 8
local FLARE_R, FLARE_H, FLARE_LEN, FLARE_WIN = 140, 260, 4000, 1.0   -- puppet hit cylinder (uu), ray length, s after a shot
local function pathof(o)
    local f = valid(o) and try(function() return o:GetFullName() end)
    return f and f:match("^%S+ (.+)$") or nil
end
local function cn_src()
    if CN.src then return CN.src end
    local t = now()
    if t < (CN.src_t or 0) then return nil end
    CN.src_t = t + 5
    local skc = try(StaticFindObject, SKC_CLS)
    if not valid(skc) then return nil end
    -- (1.9.1, C2 LIVE: the fight's cats are SK_NappyCat_Nightmare in EVERY state, real and fake; only the cutscene cat
    -- is the normal SK_NappyCat_Main that 1.9.0 copied) -> the look comes from the fight cats' class defaults: there
    -- before the fight too, and after a death when we have no cats of our own
    local cdo = try(StaticFindObject, "/Game/Developers/Daniel/FinalEncounter/Blueprints/NappyCat/BP_NappyBase.Default__BP_NappyBase_C")
    local cm = valid(cdo) and try(function() return cdo.Mesh end)
    local cmesh = valid(cm) and pathof(try(function() return cm:GetSkeletalMeshAsset() end))
    local cl = cmesh and try(function() return v3(cm.RelativeLocation) end)
    if cl then
        local src = { mesh = cmesh, mats = {}, ox = cl.X, oy = cl.Y, oz = cl.Z, oyaw = num(try(function() return cm.RelativeRotation.Yaw end)) or -90,
            anim = pathof(try(function() return cdo.WalkingMontage end)), hatch = pathof(try(function() return cdo.HatchMontage end)),
            smoke = "/Game/VFX/Niagara/Systems/NS_RedGasBurst.NS_RedGasBurst" }
        local n = num(try(function() return cm:GetNumMaterials() end)) or 0
        for i = 0, math.min(n, 8) - 1 do src.mats[i + 1] = pathof(try(function() return cm:GetMaterial(i) end)) or false end
        CN.src = src
        log("boss3 catnap: visual puppet look from the fight cats' class: %s, %d materials, anim %s, offset %.0f %.0f %.0f yaw %.0f",
            short(src.mesh), #src.mats, short(src.anim), src.ox, src.oy, src.oz, src.oyaw)
        return src
    end
    local paths, cut = {}, {}
    for _, path in ipairs(CN.cats) do
        if path:find("Cutscene", 1, true) then cut[#cut + 1] = path else paths[#paths + 1] = path end
    end
    CN.src_w = CN.src_w or t
    if #paths == 0 and t - CN.src_w < 8 then CN.src_t = t + 0.5; return nil end
    for _, path in ipairs(cut) do paths[#paths + 1] = path end
    for _, path in ipairs(paths) do
        local c = try(StaticFindObject, path)
        local m = valid(c) and is_nappy(path, c) and try(function() return c:GetComponentByClass(skc) end)
        local mesh = valid(m) and pathof(try(function() return m:GetSkeletalMeshAsset() end))
        if mesh then
            local l, r = c:K2_GetActorLocation(), ROTIN(c:K2_GetActorRotation())
            local ml, mr = m:K2_GetComponentLocation(), ROTIN(m:K2_GetComponentRotation())
            local yr = math.rad(-r.Yaw)
            local dx, dy = ml.X - l.X, ml.Y - l.Y
            local src = { mesh = mesh, mats = {}, ox = dx * math.cos(yr) - dy * math.sin(yr),
                oy = dx * math.sin(yr) + dy * math.cos(yr), oz = ml.Z - l.Z, oyaw = adiff(mr.Yaw, r.Yaw),
                anim = pathof(try(function() return c.WalkingMontage end)), hatch = pathof(try(function() return c.HatchMontage end)) }
            local ns = not path:find("Cutscene", 1, true) and try(function() return c.NS_RedGasBurst end)
            src.smoke = valid(ns) and pathof(try(function() return ns.Asset end)) or nil
            local n = num(try(function() return m:GetNumMaterials() end)) or 0
            for i = 0, math.min(n, 8) - 1 do src.mats[i + 1] = pathof(try(function() return m:GetMaterial(i) end)) or false end
            CN.src = src
            log("boss3 catnap: visual puppet look from %s: %s, %d materials, anim %s, offset %.0f %.0f %.0f yaw %.0f", short(path),
                short(mesh), #src.mats, short(src.anim), src.ox, src.oy, src.oz, src.oyaw)
            return src
        end
    end
    return nil
end
-- where the puppet actor goes for the authority's cat c (the cat's mesh offset applied in the cat's yaw)
local function cn_vis_pose(src, c)
    local yr = math.rad(c.yaw)
    local co, si = math.cos(yr), math.sin(yr)
    return { X = c.X + src.ox * co - src.oy * si, Y = c.Y + src.ox * si + src.oy * co, Z = c.Z + src.oz }, c.yaw + src.oyaw
end
local function cn_vis_spawn(src, c, anim)
    local pawn = Game.pawn
    local world = valid(pawn) and try(function() return pawn:GetWorld() end)
    local cls, mesh = try(StaticFindObject, SKA_CLS), try(StaticFindObject, src.mesh)
    if not (valid(world) and valid(cls) and valid(mesh)) then return nil end
    local at, yaw = cn_vis_pose(src, c)
    local a = world:SpawnActor(cls, at, { Pitch = 0, Yaw = yaw, Roll = 0 })
    if not valid(a) then return nil end
    a:SetActorEnableCollision(false)
    local m = try(function() return a.SkeletalMeshComponent end)
    if not valid(m) then a:K2_DestroyActor(); return nil end
    m:SetSkeletalMeshAsset(mesh)
    m:SetCollisionEnabled(0)
    for k, mp in ipairs(src.mats) do
        local mt = mp and try(StaticFindObject, mp)
        if valid(mt) then m:SetMaterial(k - 1, mt) end
    end
    -- 1.9.0 (agent B, playtest 12-11: "CatNap is a T-pose"): the walk montage is played looped RIGHT HERE, on the
    -- mesh that was created a moment ago in this same call. b7 LIVE 21:45 (run 4): the looped walk montage itself
    -- worked; W2 deadlocked (GameThread futex wait) when it DESTROYED its animated puppets from the actor-tick hook:
    -- destroying / re-animating a mesh whose parallel anim task is in flight waits for that task while the anim
    -- workers wait for UE4SS's lock (memory poppycoop-ue4ss-anim-deadlock). A mesh that has never ticked has no anim
    -- task, so PlayAnimation here cannot wait on anything. Afterwards the puppet is only moved / hidden (no waits) and
    -- NEVER destroyed from the tick: cn_drop_vis hides it into CN.pool (reused by the next fight) and destroys it only
    -- in main.lua's late queue while that queue really runs (else the engine destroys it with the level).
    local an = anim and try(StaticFindObject, anim)
    if valid(an) and cn_anim_on() then
        local ok = pcall(function() m:PlayAnimation(an, true) end)   -- (USkeletalMeshComponent::PlayAnimation(asset, bLooping))
        log1("vis anim " .. short(anim) .. tostring(ok), "catnap: visual puppets animated with %s: %s", short(anim), tostring(ok))
    end
    a:SetActorHiddenInGame(true)            -- (shown by cn_vis once it stands where the authority's cat is)
    return pathof(a)
end
-- (1.9.0) puppets are animated now: never destroyed from the tick (see cn_vis_spawn). Hidden + kept in CN.pool for
-- the next fight; destroyed in the late queue only while that queue really runs (else the level unload does it).
local function cn_late_alive() local L = P.Late; return P.late ~= nil and L ~= nil and L.hooked and L.at ~= nil and os.clock() - L.at < 0.5 end
local function cn_drop_vis()
    if #CN.vis == 0 then return end
    for _, v in ipairs(CN.vis) do
        local a = try(StaticFindObject, v.path)
        if valid(a) then
            if not v.hid then a:SetActorHiddenInGame(true) end
            CN.pool[#CN.pool + 1] = v.path
        end
        local h = v.hpath and try(StaticFindObject, v.hpath)      -- (the hatch pose: hidden, gone with the level)
        if valid(h) then h:SetActorHiddenInGame(true) end
    end
    log("boss3 catnap: %d visual puppets removed (hidden, %d kept for reuse)", #CN.vis, #CN.pool)
    CN.vis = {}
    if cn_late_alive() and #CN.pool > 0 then
        local paths = CN.pool
        CN.pool = {}
        P.late(function()
            for _, p in ipairs(paths) do local a = try(StaticFindObject, p); if valid(a) then a:K2_DestroyActor() end end
        end, "boss3 catnap puppets")
    end
end
-- FLARES (1.9.1, playtest 12-13: C1 C3 C5). What the game does, read from the native code (PDB disassembly) and LIVE:
--   * TorchGunPrototype:GetCurrentTorches() drops by one per shot; the BurningTorch (BP_BurnSphere_C, a pool) flies at
--     6000 uu/s (gravity, damping 0.1) and attaches itself to what it hits.
--   * its Tip overlapping a cat's BoxCollision -> ANappyCatBase::OnOverlapBegin -> sound "OnHitByFlare" +
--     OnFlareHit(bIsRealCat). FAKE: the flare flies THROUGH, the mesh is gone at once, 5 s later the cat is back in
--     the pool (state 0) and the manager sends a new one. REAL: same sound, the flare flies through him too (LIVE 12-14,
--     3 shots: it sticks to the wall behind), he stays visible and keeps coming.
--   * SetHitByFlare(b) (used up to 1.9.0 for a friend's hit) only writes a flag: the authority's fake just kept coming
--     and the puppet showed up again 2 s later.
-- So: the shooter sends "b3 F <map> <n> <pos> <velocity>" (the ball flies here as a visual-only copy: no collision, no
-- physics), then "S <map> <n> <pos>" (stuck there). A puppet hit by our own flare -> "H <cat>" -> the authority runs the game's own OnOverlapBegin on that cat.
local FL = { n = 0, clones = {}, pool = {}, mine = {}, due = {} }
B.FL = FL
local BURN = "/Game/Blueprints/Player/BP_BurnSphere.BP_BurnSphere_C"
local FL_LIFE, FL_DAMP, FL_G = 11, 0.1, 980
local function shown(c)                      -- the cat is really to be seen (a fake that was hit only hides its mesh)
    local m = try(function() return c.Mesh end)
    return c.bHidden ~= true and (not valid(m) or try(function() return m:IsVisible() end) ~= false)
end
CN.shown = shown
-- the shared fight's cat i as it stands on THIS screen: pos (actor origin), yaw, shown
function CN.cat_at(i)
    if CN.auth ~= nil and CN.auth == (P.Net.myid or -1) then
        local m = cn_list()[i]
        if not m then return nil end
        return v3(m.a:K2_GetActorLocation()), ROTIN(m.a:K2_GetActorRotation()).Yaw, shown(m.a)
    end
    local v = CN.vis[i]
    if not (v and v.at) then return nil end
    return v.at, v.yaw, not v.hid
end
local function fl_hide(q)
    local a = q.path and try(StaticFindObject, q.path)
    if valid(a) then a:SetActorHiddenInGame(true); pcall(function() a.PointLight:SetIntensity(0) end); FL.pool[#FL.pool + 1] = q.path end
end
local function fl_spawn(at)
    while #FL.pool > 0 do
        local p = table.remove(FL.pool)
        local a = try(StaticFindObject, p)
        if valid(a) then
            a:K2_SetActorLocation(at, false, POUT(), true)
            a.PointLight:SetIntensity(5)
            a:SetActorHiddenInGame(false)
            return p
        end
    end
    local pawn, cls = Game.pawn, try(StaticFindObject, BURN)
    local world = valid(pawn) and try(function() return pawn:GetWorld() end)
    if not (valid(world) and valid(cls)) then log1("flare cls", "flare: %s is not loaded here - friend's flares not shown", short(BURN)); return nil end
    local a = world:SpawnActor(cls, at, { Pitch = 0, Yaw = 0, Roll = 0 })
    if not valid(a) then return nil end
    a:SetActorEnableCollision(false)
    local mc = try(function() return a.MainCollision end)
    if valid(mc) then mc:SetSimulatePhysics(false) end
    a.PointLight:SetIntensity(5)                    -- (the gun's own torches: 5; a bare one starts with a blinding 5000)
    local p = pathof(a)
    if p then FL.mine[p] = true end
    return p
end
function FL.recv(from, kind, id, n)
    local key = tostring(from) .. ":" .. id
    local q = FL.clones[key]
    if kind == "F" then
        FL.clones[key] = { o = { X = n[1], Y = n[2], Z = n[3] }, v = { X = n[4], Y = n[5], Z = n[6] }, t0 = now() }
        log1("flare in", "flare: a friend's flare is shown here")
    elseif q and kind == "S" then q.stop = { X = n[1], Y = n[2], Z = n[3] } end
end
local function fl_clones()
    local t = now()
    for key, q in pairs(FL.clones) do
        local a = q.path and try(StaticFindObject, q.path)
        local age, at = t - q.t0, nil
        if age > FL_LIFE or (q.path and not valid(a)) or (not q.path and q.tried) then
            fl_hide(q); FL.clones[key] = nil
        else
            if q.stop then at = q.stop
            else
                local e = math.min(age, 1.5)
                local k = (1 - math.exp(-FL_DAMP * e)) / FL_DAMP
                at = { X = q.o.X + q.v.X * k, Y = q.o.Y + q.v.Y * k, Z = q.o.Z + q.v.Z * k - FL_G * (e - k) / FL_DAMP }
            end
            if not q.path then
                q.tried = true
                q.path = at and fl_spawn(at)
            elseif valid(a) then
                if at and not (q.stop and q.still) then a:K2_SetActorLocation(at, false, POUT(), true); q.still = q.stop ~= nil end
            end
        end
    end
end
-- a torch actor of this game (for OnOverlapBegin): a friend's copy or one of our own gun
local function fl_any()
    for p in pairs(FL.mine) do local a = try(StaticFindObject, p); if valid(a) then return a end end
    for _, a in ipairs(try(function() return FindAllOf("BurningTorch") end) or {}) do
        local p = pathof(a)
        if p and not p:find("Default__", 1, true) then return a end
    end
    return nil
end
FL.any = fl_any
local function fl_send(kind, id, ...)
    local s = {}
    for _, x in ipairs({ ... }) do s[#s + 1] = ("%.0f"):format(x) end
    Coop.send_event("b3", ("%s %s %d %s"):format(kind, Game.map, id, table.concat(s, " ")))
end
-- our own flare: found right after the shot, then followed by its path until it sticks
local function fl_own()
    local t = now()
    local s = FL.s
    if not s and not tostring(P.Fig3 and P.Fig3.look_v or ""):find("Flare", 1, true) and Game.map ~= M_FIN then FL.torch_n = nil; return end
    local g = B.find("TorchGunPrototype")
    local n = g and num(try(function() return g:GetCurrentTorches() end))
    if n and FL.torch_n and n < FL.torch_n then
        FL.n = FL.n + 1
        s = { id = FL.n, t0 = t, hit = {} }
        FL.s = s
    end
    FL.torch_n = n
    if s and not s.path then
        local pos, bk = my_pos(), nil
        for _, a in ipairs(try(function() return FindAllOf("BurningTorch") end) or {}) do
            local p = pathof(a)
            if pos and p and not FL.mine[p] and not p:find("Default__", 1, true) then
                local v, l = v3(a:GetVelocity()), v3(a:K2_GetActorLocation())
                local sp = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
                if sp > 1500 and d3(l, pos) < 4000 and (not bk or d3(l, pos) < bk) then bk = d3(l, pos); s.path, s.p, s.v = p, l, v end
            end
        end
        if s.path then
            fl_send("F", s.id, s.p.X, s.p.Y, s.p.Z, s.v.X, s.v.Y, s.v.Z)
            if Game.map == M_FIN then log("boss3 catnap: our flare %d fired from %.0f %.0f %.0f", s.id, s.p.X, s.p.Y, s.p.Z) end
            -- (the way from the gun to where it was first seen counts too)
            local l = pos and { X = pos.X, Y = pos.Y, Z = pos.Z + 60 }
            if l and CN.seg then CN.seg(s, l, s.p) end
        elseif t - s.t0 > 0.6 then FL.s = nil end
        return
    end
    if s then
        local a = try(StaticFindObject, s.path)
        if not valid(a) or t - s.t0 > 5 then FL.s = nil
        else
            local l, v = v3(a:K2_GetActorLocation()), v3(a:GetVelocity())
            local par = pathof(try(function() return a:GetAttachParentActor() end))      -- (stuck: attached to the wall)
            if d3(l, s.p) > 1 and CN.seg then CN.seg(s, s.p, l) end
            s.p = l
            if par or math.abs(v.X) + math.abs(v.Y) + math.abs(v.Z) < 30 then
                FL.s = nil
                fl_send("S", s.id, l.X, l.Y, l.Z)
            end
        end
    end
end
function FL.tick()
    if valid(Game.pawn) and not Game.dead and next(P.Net.players or {}) then fl_own() end
    if next(FL.clones) then fl_clones() end
end
function FL.reset() FL.clones, FL.pool, FL.mine, FL.s, FL.torch_n = {}, {}, {}, nil, nil end
-- a cat's own sound / smoke on a follower: the sound component of OUR cat i (muted otherwise, cn_mute) - else of the
-- cutscene cat - is put where the puppet stands
local function cn_hit_fx(i, at, sound)
    local own = cn_list()[i]
    local c = own and own.a
    if not valid(c) then
        for _, p in ipairs(CN.cats) do if p:find("Cutscene", 1, true) then c = try(StaticFindObject, p) end end
    end
    if not valid(c) then return end
    local m = sound and try(function() return c.MetaSoundsComponent end)
    if valid(m) then
        m:K2_SetWorldLocation(at, false, POUT(), true)
        m:SetVolumeMultiplier(1)
        m:Play(0)
        m:SetTriggerParameter(FName("OnHitByFlare"))
        CN.snd_t = os.clock() + 3                                  -- (cn_mute turns it down again then)
    end
    -- the red smoke puff (our own cats are hidden actors, their components don't render -> one-shot system in the world)
    local smoke = CN.src and CN.src.smoke and try(StaticFindObject, CN.src.smoke)
    local lib = valid(smoke) and StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary")
    if valid(lib) and valid(Game.pawn) then
        lib:SpawnSystemAtLocation(Game.pawn, smoke, at, ROT(0, 0, 0), { X = 1, Y = 1, Z = 1 }, true, true, 0, true)
    end
end
-- our flare flew from p0 to p1: the first visible puppet whose cylinder it crossed
function CN.seg(s, p0, p1)
    local af = CN.af
    if not af or CN.auth == (P.Net.myid or -1) then return end
    local dx, dy = p1.X - p0.X, p1.Y - p0.Y
    local hh = dx * dx + dy * dy
    local bi, bk
    for i, v in ipairs(CN.vis) do
        local c = af.cats[i]
        if c and v.at and not v.hid and not v.hit and not s.hit[i] then
            local k = hh > 1e-6 and clamp(((v.at.X - p0.X) * dx + (v.at.Y - p0.Y) * dy) / hh, 0, 1) or 0
            local x, y, z = p0.X + dx * k, p0.Y + dy * k, p0.Z + (p1.Z - p0.Z) * k
            if (x - v.at.X) ^ 2 + (y - v.at.Y) ^ 2 <= FLARE_R * FLARE_R and math.abs(z - v.at.Z) <= FLARE_H and (not bk or k < bk) then
                bi, bk = i, k
            end
        end
    end
    if not bi then return end
    local v, c = CN.vis[bi], af.cats[bi]
    s.hit[bi] = true
    Coop.send_event("b3", "H " .. bi)
    cn_hit_fx(bi, v.at, true)
    if not c.real then
        v.hit = now()                              -- (gone until the authority's cat is gone too / a new one comes, see cn_vis)
        v.burst = true
    end
    log("boss3 catnap: our flare %d hit puppet %d (%s) at %.0f %.0f -> sent to the fight's authority", s.id, bi,
        c.real and "the REAL cat - he keeps coming" or "fake - dissolved", v.at.X, v.at.Y)
end
local function cn_vis(af, dt)
    if not cn_spawn_on() then cn_drop_vis(); return end
    CN.af = af
    local src = cn_src()
    if not src then return end
    local t = now()
    local want = math.min(#af.cats, VIS_MAX)
    if #CN.vis < want and t >= (CN.spawn_t or 0) then
        CN.spawn_t = t + 0.5                                     -- (one spawn per 0.5 s at most)
        local path
        while not path and #CN.pool > 0 do                       -- (1.9.0: a hidden puppet of an earlier fight first)
            local p = table.remove(CN.pool)
            if valid(try(StaticFindObject, p)) then path = p end
        end
        path = path or cn_vis_spawn(src, af.cats[#CN.vis + 1], src.anim)
        if path then
            CN.vis[#CN.vis + 1] = { path = path, hid = true, whid = true }
            log("boss3 catnap: visual puppet %d of %d spawned (%s)", #CN.vis, #af.cats, short(path))
        else
            CN.spawn_t = t + 3
        end
    end
    local k = math.min(1, (dt or 0.03) * 12)
    local mine = CN.muted and cn_list() or {}
    for i, v in ipairs(CN.vis) do
        local c = af.cats[i]
        if v.hit and c then
            -- (1.9.1) a fake we hit stays away until the authority's cat is gone as well (its mesh hidden / back in the
            -- pool) - then its next appearance is a new cat. Not confirmed after 2.5 s, or really the real one -> shown
            -- again: he is still coming there, and nobody may be killed by a cat the other one can't see (C7)
            if c.hid or c.st == 0 then v.hit = nil
            elseif c.real or t - v.hit > 2.5 then
                v.hit = nil
                log("boss3 catnap: puppet %d shown again - the authority's cat is still there (real=%s state=%s)", i, tostring(c.real), tostring(c.st))
            end
        end
        -- (parked: state 0 under the level, z -2346, or 0 0 0)
        local hide = c == nil or c.hid or v.hit ~= nil or c.Z < 3000
        if not hide then
            local jump = v.hid or not v.at or d3(v.at, c) > 600      -- (snap when it appears or is far off)
            local kk = jump and 1 or k
            local o = jump and c or v.at
            v.at = { X = o.X + (c.X - o.X) * kk, Y = o.Y + (c.Y - o.Y) * kk, Z = o.Z + (c.Z - o.Z) * kk }
            v.yaw = jump and c.yaw or v.yaw + adiff(c.yaw, v.yaw) * kk
        end
        -- he was to be seen and is gone although he still runs his way = hit by a flare there (or faded at the end of the hall)
        if hide and not v.hid and c and c.hid and c.st ~= 0 and v.at and not v.burst then cn_hit_fx(i, v.at, false) end
        if not hide then v.burst = nil end
        -- the pose: walking, or hanging in the hatch (state 3) = a second puppet with that montage (the animation of a
        -- living mesh is never changed - see cn_vis_spawn)
        local up = c ~= nil and c.st == 3 and src.hatch ~= nil
        if up and not hide and not v.hpath and t >= (CN.spawn_t or 0) then
            CN.spawn_t = t + 0.5
            v.hpath, v.hhid = cn_vis_spawn(src, c, src.hatch), true
            log("boss3 catnap: hatch puppet %d: %s", i, short(v.hpath))
        end
        up = up and v.hpath ~= nil
        for _, w in ipairs({ { v.path, "whid", hide or up }, { v.hpath, "hhid", hide or not up } }) do
            local a = w[1] and try(StaticFindObject, w[1])
            if valid(a) then
                if not w[3] then
                    local at, yaw = cn_vis_pose(src, { X = v.at.X, Y = v.at.Y, Z = v.at.Z, yaw = v.yaw })
                    a:K2_SetActorLocationAndRotation(at, ROT(0, yaw, 0), false, POUT(), true)
                end
                if v[w[2]] ~= w[3] then v[w[2]] = w[3]; a:SetActorHiddenInGame(w[3]) end
            end
        end
        v.hid = hide
        -- his steps: our own cat i walks muted and unseen somewhere else - its step sound is put where the puppet is
        local own = CN.muted and mine[i]
        local f = own and try(function() return own.a.FootstepMetaSoundsComponent end)
        if valid(f) then
            if not hide then f:K2_SetWorldLocation(v.at, false, POUT(), true) end
            if v.vol ~= not hide then v.vol = not hide; f:SetVolumeMultiplier(hide and 0 or 1) end
        end
    end
end
local function cn_restore()
    for path, st in pairs(CN.puppet) do
        local c = try(StaticFindObject, path)
        if valid(c) then
            c:SetActorEnableCollision(true)
            local mc = try(function() return c:GetSplineMovementComponent() end)   -- (ANappyCatBase UFunction, 0 params)
            if valid(mc) then mc:SetComponentTickEnabled(true) end
            c:SetActorHiddenInGame(st.hid0 == true)
        end
    end
    if next(CN.puppet) then log("boss3 catnap: own cats back (no shared fight)") end
    CN.puppet = {}
    cn_drop_vis()
end
local function cn_popup(id, text)
    if not P.popup then return end
    local who = "A friend"
    pcall(function() local pl = P.Net.players[id]; if pl and pl.name then who = pl.name end end)
    pcall(P.popup, who .. " " .. text)
end
-- popups about the authority's fight (start, battery n of 4, hatch, over)
local function cn_news(id, f)
    local o = CN.fr
    if f.run and (o.id ~= id or not o.run) then cn_popup(id, "started the CatNap fight") end
    if o.id == id then
        if CN.nb_old and f.run and f.n > (o.n or 0) then cn_popup(id, ("put battery %d of 4 into the console"):format(f.n)) end
        if f.run and f.hatch and not o.hatch then cn_popup(id, "- CatNap is coming through the hatch!") end
    end
    if o.run and (not f.run or o.id ~= id) then cn_popup(o.id or id, "- the CatNap fight is over / was reset") end
    CN.fr = { id = id, run = f.run, n = f.n, hatch = f.hatch }
end
local function cn_parse(rest)
    local run, sl, sb, h, tu, cl, gn, pc = rest:match("^(%d),(%d+),(%d+),(%d),?(%d*),?(%d*),?(%d*),?(%d*)")
    if not run then return nil end
    local f = { run = run == "1", slots = tonumber(sl), steam = tonumber(sb), hatch = h == "1", tut = tonumber(tu) or 0, n = 0, cats = {},
        claim = cl == "1",                                    -- (round 10: "I am the shared fight's authority")
        pct = tonumber(pc),                                   -- (1.9.1: the console's charge bar, 0..1000)
        node = tonumber(gn) }                                 -- (1.9.0: green node bits, nil from an older version)
    for i = 0, 3 do if f.slots & (1 << i) ~= 0 then f.n = f.n + 1 end end
    for c in rest:gmatch("/([^/]+)") do
        local x, y, z, yw, st, hid, real = c:match("^(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%d+),(%d),?(%d?)")
        if x then f.cats[#f.cats + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z), yaw = tonumber(yw), hid = hid == "1",
            st = tonumber(st), real = real == "1" } end
    end
    return f
end
-- corridor blocks, shared between ALL games in the Final (not only during the fight; round 9, polled - see cn_sorted):
--   * pillar socket j holds a battery in a friend's game -> the same corridor's blocker is switched on here with
--     EnableSteam(true) (continuous, as the socket does; the manager stops CatNap on that spline) while it does - unless
--     our own socket j holds a battery (then the game does it itself). Gone in every friend's game -> DisableSteam(true).
--   * green receiver i powered in our game (GetPoweredTime -1 -> > 0) -> "b3 G <i> <s>" -> every friend's game calls
--     the same receiver's BeginPower(s) (its own level script makes the fog and blocks CatNap there). An edge we caused
--     ourselves (BeginPower from a friend's event) is not sent back.
CN.sapp, CN.gprev, CN.gapp, CN.gin, CN.sown = {}, {}, {}, {}, {}
local function cn_blocker_at(path)
    local b = path and try(StaticFindObject, path)
    return valid(b) and b or nil
end
local function cn_corridors(friends)
    local t = now()
    if t < (CN.cor_t or 0) then return end
    CN.cor_t = t + 0.1                                   -- (10x a second is plenty)
    local want = 0
    if CN.nb_old then for _, f in ipairs(friends) do want = want | (f.steam or 0) end end   -- (1.9.1 NB: the same battery is in the
                                                             -- same socket here - our own game makes the steam)
    local own = cn_sock_bits()
    for j = 1, #CN.sock do
        local m = 1 << (j - 1)
        local b = cn_blocker_at(CN.sockb[j])
        local mine, w = own & m ~= 0, want & m ~= 0
        if b then
            if mine then
                CN.sapp[j] = nil                                      -- (our own battery: the game keeps the steam on)
            elseif w and (not CN.sapp[j] or CN.sown[j]) then
                b:EnableSteam(true)                                   -- (also again when our own battery just left: its
                CN.sapp[j] = true                                     --  removal switched the steam off)
                log("boss3 catnap: friend's battery in steam socket %d -> corridor blocked here too", j)
            elseif not w and CN.sapp[j] then
                b:DisableSteam(true)
                CN.sapp[j] = nil
                log("boss3 catnap: friend's battery out of steam socket %d -> corridor open here too", j)
            end
        end
        CN.sown[j] = mine
    end
    -- green receivers
    for i, gp in ipairs(CN.gr) do
        local a = try(StaticFindObject, gp)
        local g = valid(a) and try(function() return a.GreenPowerReceiver end)
        if valid(g) then
            local pt = num(try(function() return g:GetPoweredTime() end)) or -1
            local s = CN.gin[i]
            if s then
                CN.gin[i] = nil
                if pt > 0 and s > pt + 0.7 then                   -- (1.9.1: charged again while still on: longer, not twice)
                    g:SetPoweredTime(s)                           -- UGreenPowerReceiverComponent::SetPoweredTime(float)
                    CN.gapp[i] = t + 1.5
                    pt = s
                    log("boss3 catnap: friend charged receiver %d again -> on for %.1f s here", i, s)
                elseif pt <= 0 then
                    g:BeginPower(s)
                    CN.gapp[i] = t + 1.5
                    pt = num(try(function() return g:GetPoweredTime() end)) or s
                    log("boss3 catnap: friend's green power on receiver %d -> powered here for %.1f s", i, s)
                end
            elseif pt > 0 and ((CN.gprev[i] or -1) <= 0 or pt > CN.gprev[i] + 0.7) and t >= (CN.gapp[i] or 0) then
                Coop.send_event("b3", ("G %d %.1f"):format(i, math.max(1, pt)))
                log("boss3 catnap: our green power on receiver %d (%.1f s) -> sent to friends", i, pt)
            end
            CN.gprev[i] = pt
        end
    end
end
-- round 10 (user: the fight must be played TOGETHER): the console slots are shared BOTH ways, so every game runs the
-- same fight in lockstep - the authority's with the real CatNap, the others muted (cn_mute). A friend whose fight runs
-- has console slot k (BP_ReceiverNew_C_k) filled and ours is empty -> a free battery of ours goes into our slot k with
-- AReceiverBase::PowerOn(battery, true) (native, PDB: PickUp, PlayAudio). Disassembly + LIVE b10: PowerOn does nothing
-- unless the battery's primitive component simulates physics (it moves the battery into the slot, switches physics off,
-- sets HasPower and fires OnReceive) - so SetSimulatePhysics(true) first. The start slot (R1) also starts our own fight
-- (LIVE b10: W2 enc false -> true), but only once our terminal's tutorial is at the console step (TutorialCurr >= 7),
-- the other slots only while our fight runs. Each slot is filled at most once per fight (a used-up battery must not be
-- replaced twice). The free battery = not in a hand, not in a powered receiver, nearest to the slot (coop_ch3's battery
-- sync has usually put the friend's battery copy right into our empty slot - LIVE b10 it was otherwise skipped).
local CON_START, CON_TUT = 1, 7
CN.cfill = {}
local function cn_free_battery(at)
    local recv = {}
    for _, cls in ipairs({ "BP_ReceiverNew_C", "BP_SteamBlockerReceiver_C" }) do
        for _, a in ipairs(try(function() return FindAllOf(cls) end) or {}) do
            local l = valid(a) and try(function() return a.HasPower end) == true and try(function() return a:K2_GetActorLocation() end)
            if l then recv[#recv + 1] = l end           -- (only receivers holding a battery here: the friend's battery copy
                                                        --  that coop_ch3 put at OUR empty slot is the best pick)
        end
    end
    -- (and not a battery a friend carries right now: coop_ch3 moves its copy along with his hand - state " BT=x,y,z,...")
    for _, f in ipairs(B.friends()) do
        for x, y, z in f.s:gmatch(" BT=(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),") do recv[#recv + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
    end
    -- (1.9.0) the target receiver itself never excludes: a battery copy sitting in it is the best pick
    for i = #recv, 1, -1 do if d3(recv[i], at) < 30 then table.remove(recv, i) end end
    local best, bd
    for _, b in ipairs(try(function() return FindAllOf("BP_PickUpBattery_C") end) or {}) do
        local full = valid(b) and try(function() return b:GetFullName() end)
        local l = full and not full:find("Default__", 1, true) and try(function() return b:K2_GetActorLocation() end)
        if l and try(function() return b:IsAttachedToHand() end) ~= true then
            local inside = false
            for _, rl in ipairs(recv) do if d3(l, rl) < 120 then inside = true; break end end
            if not inside and (not bd or d3(l, at) < bd) then best, bd = b, d3(l, at) end
        end
    end
    return best
end
-- a job that moves physics / starts the level script's fight (PowerOn -> OnReceive -> encounter start, cats spawn):
-- in the late queue while it really runs (no physics/anim work from the actor tick - memory poppycoop-ue4ss-anim-
-- deadlock), else right away (the queue stalls while the flare gun is out, b7/b8; then as verified live in b10)
local function cn_late(fn, label)
    local L = P.Late
    if P.late and L and L.hooked and L.at and os.clock() - L.at < 0.5 then P.late(fn, label) else pcall(fn) end
end
-- put battery bat into receiver k (round 10, LIVE b10: PowerOn only takes a battery whose root simulates physics)
local function cn_fill(k, bat, why)
    local rp, bp = FIN_LVL .. "BP_ReceiverNew_C_" .. k, pathof(bat)
    CN.cpend[k] = now() + 2
    cn_late(function()
        CN.cpend[k] = nil
        local r, b = try(StaticFindObject, rp), bp and try(StaticFindObject, bp)
        if not (valid(r) and valid(b)) or try(function() return r.HasPower end) == true then return end
        if try(function() return b:IsAttachedToHand() end) == true then return end      -- (picked up meanwhile)
        local root = try(function() return b.RootComponent end)
        if valid(root) then root:SetSimulatePhysics(true) end
        r:PowerOn(b, true)                                    -- AReceiverBase::PowerOn(AActor* PickUp, bool PlayAudio)
        local ok = try(function() return r.HasPower end) == true
        log("boss3 catnap: friend's battery in %s %d -> %s here (%s)%s", k <= 3 and "console slot" or "node socket", k,
            ok and "filled" or "NOT filled", short(bp), why or "")
    end, "boss3 catnap fill")
end
-- 1.9.1 (playtest 12-13: "a battery I put in a slot was not there for my friend") NB = the Final's 5 batteries
-- (BP_PickUpBattery_C_0..4, level-placed: the same in every game) as one shared table instead of single events. Every
-- game sends for each battery that was ever touched " NB=1;<i>,<version>,<owner>,<where>,<x,y,z,pitch,yaw,roll>...":
--   * taking a battery in the hand = a new version with the taker as owner; only the owner's game says where it is:
--     h hand, m flying, f lying, R<k> / S<k> in BP_ReceiverNew_C_<k> / BP_SteamBlockerReceiver_C_<k>.
--   * the higher version wins, at the same version the lower owner id (two grabs at once: the other hand lets go,
--     AWiredHand::ReleaseHold(FVector)). Taking one a friend is carrying: our hand lets go too.
--   * everybody else makes his own copy of THAT battery match: out of a socket = AReceiverBase::PowerOff() (0 params),
--     into one = PowerOn(battery, true), lying = put there, physics off. The whole state goes out with every state line,
--     so nothing can get lost and a late / respawned player catches up by himself.
--   * the owner is gone (dead, left) with the battery in his hand: the lowest id here lets it drop.
-- Disassembly (shipped PDB): PowerOn(nil) does nothing at all; a battery that leaves the receiver's box powers it off
-- by itself; the console closes its slots (SetClosed) until the alarm, PowerOn() ignores that.
-- A friend with an older version in the Final: NB is off (CN.nb_old), the 1.9.0 mirror below does it.
CN.NB, CN.NBS, CN.nb_tok, CN.nb_old, CN.nb_t = {}, {}, " NB=1", false, 0
local NOBODY = 999          -- owner of a battery nobody speaks for (player ids start at 0)
local function nb_path(key)
    return FIN_LVL .. (key:sub(1, 1) == "S" and "BP_SteamBlockerReceiver_C_" or "BP_ReceiverNew_C_") .. key:sub(2)
end
local function nb_bat(i) local b = try(StaticFindObject, FIN_LVL .. "BP_PickUpBattery_C_" .. i); return valid(b) and b or nil end
local function nb_prim(b) local c = try(function() return b.RootComponent end); return valid(c) and c or nil end
-- in OUR hand? (IsAttachedToHand() alone can stay true for good, see DoorCls.bat_held in coop_ch3)
local function nb_held(b)
    local D = P.CH3 and P.CH3.DoorCls
    if D and D.bat_held then return D.bat_held(b) == true end
    return b:IsAttachedToHand() == true
end
-- for coop_ch3 (DoorCls.nb): whose word counts for this battery right now
function CN.nb_of(id)
    if CN.nb_old or not cn_on() or not enabled() then return nil end
    local i = tonumber(id:match("^MP_FinalEncounter_Functionality:BP_PickUpBattery_C_(%d)$"))
    if not i then return nil end
    local r = CN.NB[i]
    if not r then return "none" end
    if r.own == (P.Net.myid or -1) then return "mine" end
    return (r.st == "h" or r.st == "m") and "theirs" or "set"
end
function CN.green_on() return cn_on() and enabled() and #CN.gr > 0 end
local function nb_parse(s)
    local body = s:match(" NB=(%S*)")
    if not body then return nil end
    local out = {}
    for i, v, own, st, x, y, z, p, w, r in body:gmatch(";(%d),(%d+),(%-?%d+),(%w+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)") do
        out[tonumber(i)] = { v = tonumber(v), own = tonumber(own), st = st, X = tonumber(x), Y = tonumber(y), Z = tonumber(z),
            p = tonumber(p), w = tonumber(w), r = tonumber(r) }
    end
    return out
end
-- battery i out of its receiver (key) here: receiver off, battery loose
local function nb_out(i, key)
    cn_late(function()
        local r, b = try(StaticFindObject, nb_path(key)), nb_bat(i)
        if valid(r) and r.HasPower == true then r:PowerOff() end                 -- AReceiverBase::PowerOff(), 0 params
        if b and valid(try(function() return b:GetAttachParentActor() end)) and not nb_held(b) then
            b:K2_DetachFromActor(1, 1, 1)                                        -- (EDetachmentRule KeepWorld)
        end
    end, "boss3 nb out")
    log("boss3 catnap: friend took battery %d out of %s -> out here too", i, key)
end
local function nb_place(i, rec)
    cn_late(function()
        local b = nb_bat(i)
        if not b or nb_held(b) then return end
        if valid(try(function() return b:GetAttachParentActor() end)) then b:K2_DetachFromActor(1, 1, 1) end
        local c = nb_prim(b)
        if c then c:SetSimulatePhysics(false) end
        b:K2_SetActorLocationAndRotation({ X = rec.X, Y = rec.Y, Z = rec.Z }, ROT(rec.p, rec.w, rec.r), false, POUT(), true)
    end, "boss3 nb place")
end
-- lies where the friend left it: physics on again, otherwise nobody here can pick it up; the game's "in a hand" byte off
-- if it is stale (AHandInteractable::HandleAttachmentStateChange(1) = detached)
local function nb_loose(i)
    local b = nb_bat(i)
    local c = b and nb_prim(b)
    if not c then return end
    local sim = try(function() return c:IsSimulatingPhysics(FName("None")) end) == true
    if sim and b:IsAttachedToHand() ~= true then return end
    cn_late(function()
        local x = nb_bat(i)
        local p = x and nb_prim(x)
        if not p or nb_held(x) then return end
        if x:IsAttachedToHand() == true then x:HandleAttachmentStateChange(1) end
        p:SetSimulatePhysics(true)
    end, "boss3 nb loose")
end
local function nb_clean(i)
    cn_late(function()
        local x = nb_bat(i)
        if not x or nb_held(x) then return end
        local m = x:GetHandMagnetComponent()
        if valid(m) then m:DetachAllHands() end                                  -- (UHandMagnetComponent, 0 params)
        if x:IsAttachedToHand() == true then x:HandleAttachmentStateChange(1) end
    end, "boss3 nb clean")
end
local function nb_fill(i, rec)
    local key = rec.st
    cn_late(function()
        local r, b = try(StaticFindObject, nb_path(key)), nb_bat(i)
        if not (valid(r) and b) or r.HasPower == true or nb_held(b) then return end
        local c = nb_prim(b)
        if c then c:SetSimulatePhysics(true) end                                 -- (PowerOn only takes a simulating battery)
        r:PowerOn(b, true)
        local ok = try(function() return r.HasPower end) == true
        log("boss3 catnap: friend's battery %d in %s -> %s here", i, key, ok and "in" or "NOT in")
        local k = tonumber(key:match("^R([0-3])$"))
        if ok and k and rec.live then
            local _, n = cn_slots()
            cn_popup(rec.own, ("put battery %d of 4 into the console"):format(n))
        end
    end, "boss3 nb fill")
end
local function nb_claim(i, rec, own, st, why)
    rec.v, rec.own, rec.st = (rec.v or 0) + 1, own, st
    log("boss3 catnap: battery %d %s (v%d)", i, why, rec.v)
end
function CN.nb_tick(fl, enc)
    local t = now()
    if t < CN.nb_t then return end
    CN.nb_t = t + 0.1
    CN.nb_t0 = CN.nb_t0 or t
    -- (the first StaticFindObject of a path walks all objects, 5-25 ms: one battery per pass after a load, no hitch)
    CN.nb_w = CN.nb_w or 0
    if CN.nb_w < 5 then nb_bat(CN.nb_w); CN.nb_w = CN.nb_w + 1; return end
    local me = P.Net.myid or -1
    if CN.nb_me and CN.nb_me ~= me then for _, r in pairs(CN.NB) do if r.own == CN.nb_me then r.own = me end end end
    CN.nb_me = me
    local old, here = false, {}
    for _, f in ipairs(fl) do
        if not f.nb then old = true end
        if not f.dead then here[f.id] = f end
    end
    if old ~= CN.nb_old then log("boss3 catnap: shared battery table %s", old and "off (a friend has an older version)" or "on") end
    CN.nb_old = old
    if old then CN.NB, CN.NBS, CN.nb_tok = {}, {}, " NB=1"; return end
    -- which receiver holds what here
    local keys, recv = { "R0", "R1", "R2", "R3", "R4", "R6" }, {}
    for _, sp in ipairs(CN.sock) do keys[#keys + 1] = "S" .. (sp:match("(%d+)$") or "0") end
    CN.nb_rl = CN.nb_rl or {}
    for _, k in ipairs(keys) do
        local r = try(StaticFindObject, nb_path(k))
        if valid(r) then
            CN.nb_rl[k] = CN.nb_rl[k] or v3(try(function() return r:K2_GetActorLocation() end))
            recv[k] = { on = try(function() return r.HasPower end) == true, l = CN.nb_rl[k] }
        end
    end
    local LV = P.CH3 and P.CH3.DoorCls and P.CH3.DoorCls.LV
    -- (a receiver belongs to the battery NEAREST to it: one that only flies past a full socket is not "in" it - LIVE
    -- 12-14: battery 4 thrown past R2 switched the friend's R2 off for 0.1 s)
    for j = 0, 4 do
        local x = nb_bat(j)
        local xl = x and v3(try(function() return x:K2_GetActorLocation() end))
        for _, r in pairs(recv) do
            local d = r.on and r.l and xl and d3(r.l, xl)
            if d and d < 70 and (not r.bd or d < r.bd) then r.bd, r.bi = d, j end
        end
    end
    local lowest = true
    for id in pairs(here) do if id < me then lowest = false end end
    local parts = { " NB=1" }
    for i = 0, 4 do
        local b = nb_bat(i)
        local l = b and v3(try(function() return b:K2_GetActorLocation() end))
        if l then
            local S = CN.NBS[i] or {}
            CN.NBS[i] = S
            local e = LV and LV.live["MP_FinalEncounter_Functionality:BP_PickUpBattery_C_" .. i]
            local hand = try(nb_held, b) == true
                or (e ~= nil and (e.held == "attached" or e.held == "grabbed") and t < (e.until_t or 0) - 0.3)
            local key, kd
            if not hand then
                for k, r in pairs(recv) do
                    local d = r.on and r.l and r.bi == i and d3(r.l, l)
                    if d and d < 70 and (not kd or d < kd) then key, kd = k, d end
                end
            end
            local rec = CN.NB[i]
            -- 1) what the friends know
            for _, f in pairs(here) do
                local n = f.nb[i]
                if n then
                    local v = rec and rec.v or 0
                    if n.v > v or (n.v == v and n.own < rec.own) then
                        n.live = rec ~= nil
                        if n.own == me then                                      -- (ours from before our reload: nobody's now)
                            n.v, n.own = n.v + 1, NOBODY
                            if n.st == "h" or n.st == "m" then n.st = "f" end
                        end
                        rec = n
                        CN.NB[i], S.tries, S.next, S.occ = rec, 0, nil, nil
                    elseif n.v == v and n.own == rec.own and f.id == rec.own then
                        if n.st ~= rec.st then S.tries, S.next, S.occ, n.live = 0, nil, nil, true else n.live = rec.live end
                        rec = n
                        CN.NB[i] = rec
                    end
                end
            end
            -- (1 s after our hand had to let go: the battery's magnet still lists that hand and takes no other one until
            --  DetachAllHands() - LIVE: without it the loser of a race could never pick this battery up again)
            if S.clean and not hand and t >= S.clean then S.clean = nil; nb_clean(i) end
            -- 2) it is in our hand
            if hand then
                if rec and rec.own ~= me and rec.st == "h" and here[rec.own] then
                    if t >= (S.drop or 0) then                                   -- (a friend has it: our hand lets go)
                        S.drop, S.clean = t + 0.5, t + 1
                        log("boss3 catnap: battery %d is in a friend's hand - ours lets go", i)
                        if t >= (S.drop_pop or 0) then S.drop_pop = t + 10; cn_popup(rec.own, "already holds this battery") end
                        cn_late(function()
                            local x = nb_bat(i)
                            local ad = x and x:GetAddress()
                            for _, h in ipairs(ad and FindAllOf("WiredHand") or {}) do
                                local full = valid(h) and h:GetFullName()
                                if full and not full:find("Default__", 1, true) then
                                    local c = h:GetCarryingObject()
                                    local g = not valid(c) and h:GetGrabbedMagnetComponent()
                                    local go = valid(g) and g:GetOwner()
                                    if valid(c) and c:GetAddress() == ad then
                                        local p = x:K2_GetActorLocation()        -- (LIVE: lets go at once, the hand is free again;
                                        h:ReleaseHold({ X = p.X, Y = p.Y, Z = p.Z })   --  DetachAllHands() did nothing)
                                    elseif valid(go) and go:GetAddress() == ad then h:DetachAndRetract() end
                                end
                            end
                        end, "boss3 nb drop")
                    end
                elseif not rec or rec.own ~= me or rec.st ~= "h" then
                    rec = rec or { v = 0 }
                    CN.NB[i] = rec
                    if rec.own == me then rec.st = "h" else nb_claim(i, rec, me, "h", "taken here") end
                end
            end
            -- (moved into a socket without our hand - a script, a test tool: ours as well)
            -- (not in the first 5 s: the level itself powers R4 with battery 1 shortly after the load)
            if not S.key0 or t - CN.nb_t0 < 5 then S.key0 = key or "-" end
            if not rec and key and key ~= S.key0 then
                rec = { v = 0 }
                CN.NB[i] = rec
                nb_claim(i, rec, me, key, "is in " .. key .. " here")
            end
            -- 3) ours: say where it is
            if rec and rec.own == me then
                local mv = S.l and d3(S.l, l) or 0
                if mv > 1 then S.mv = t end
                local st = hand and "h" or key or (t - (S.mv or 0) < 0.4 and "m") or "f"
                if rec.st == "h" and st ~= "h" and not key then
                    local c = nb_prim(b)                                         -- (we took a copy with its physics off: on again)
                    if c and try(function() return c:IsSimulatingPhysics(FName("None")) end) ~= true then
                        cn_late(function() local x = nb_bat(i); local p = x and nb_prim(x); if p and not nb_held(x) then p:SetSimulatePhysics(true) end end, "boss3 nb phys")
                        S.mv = t
                        st = "m"
                    end
                end
                if st ~= rec.st and st ~= "m" then log("boss3 catnap: our battery %d -> %s", i, st == "h" and "hand" or st == "f" and "lies" or st) end
                rec.st = st
                local rt = try(function() return ROTIN(b:K2_GetActorRotation()) end)
                rec.X, rec.Y, rec.Z = l.X, l.Y, l.Z
                if rt then rec.p, rec.w, rec.r = rt.Pitch, rt.Yaw, rt.Roll end
            -- 4) a friend's (or nobody's): ours follows
            elseif rec and not hand then
                if rec.st == "h" or rec.st == "m" then
                    if key then nb_out(i, key) end
                    if here[rec.own] then S.gone = nil
                    else
                        S.gone = S.gone or t
                        if t - S.gone > 4 and lowest then         -- (4 s: a short freeze of his game is no leaving)
                            S.gone = nil
                            nb_claim(i, rec, me, "m", "was in the hand of a friend who is gone - dropped here")
                            S.mv = t
                            cn_late(function() local x = nb_bat(i); local p = x and nb_prim(x); if p then p:SetSimulatePhysics(true) end end, "boss3 nb phys")
                        end
                    end
                elseif rec.st == "f" then
                    if key then nb_out(i, key)
                    elseif t >= (S.next or 0) then
                        if d3(l, rec) > 12 then
                            S.ptry = (S.ptry or 0) + 1
                            S.next = t + (S.ptry < 6 and 0.5 or 3)
                            nb_place(i, rec)
                        else                                                     -- (LIVE: a hand only takes a battery with its physics on)
                            S.next, S.ptry = t + 0.5, nil
                            nb_loose(i)
                        end
                    end
                elseif key ~= rec.st and recv[rec.st] then
                    local R = recv[rec.st]
                    local k = tonumber(rec.st:match("^R([0-3])$"))
                    local ready = true
                    if k and not enc then                                        -- (console: the start slot first, at its tutorial step)
                        local term = k == 1 and B.find("BP_SecurityTerminal_C")
                        ready = term and (num(try(function() return term.TutorialCurr end)) or 0) >= 7 or false
                    end
                    if key then nb_out(i, key)
                    elseif not ready then
                        if d3(l, rec) > 12 and t >= (S.next or 0) then S.next = t + 0.5; nb_place(i, rec) end
                    elseif t >= (S.next or 0) then
                        if R.on then                                             -- (another battery / none in it here)
                            S.occ = S.occ or t
                            if t - S.occ > 1 then
                                S.occ, S.next = nil, t + 0.3
                                log("boss3 catnap: %s reads powered without battery %d -> switched off first", rec.st, i)
                                cn_late(function() local r = try(StaticFindObject, nb_path(rec.st)); if valid(r) then r:PowerOff() end end, "boss3 nb off")
                            end
                        else
                            S.tries = (S.tries or 0) + 1
                            S.next = t + (S.tries < 6 and 0.6 or 5)
                            nb_fill(i, rec)
                        end
                    end
                end
            end
            S.l = l
            if rec and rec.X then
                parts[#parts + 1] = (";%d,%d,%d,%s,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f"):format(i, rec.v, rec.own, rec.st, rec.X, rec.Y, rec.Z,
                    rec.p or 0, rec.w or 0, rec.r or 0)
            end
        end
    end
    CN.nb_tok = table.concat(parts)
end
-- 1.9.1 the console's charge bar (its countdown + alarm): ASecurityRoomTerminal::Tick adds the frame time and stands
-- still at each quarter until the next battery is in, so two games drift by the time a battery needs to get over, and a
-- player who comes back starts at 0 with all slots full. The one BEHIND catches up: its terminal's own clock runs
-- faster (AActor.CustomTimeDilation, up to 20x) until the bars are equal. Bar = TerminalWidget.Widget.ProgressBar.Percent.
function CN.clock(fl, enc)
    local t = now()
    if t < (CN.clk_t or 0) then return CN.pct or 0 end
    CN.clk_t = t + 0.25
    local term = B.find("BP_SecurityTerminal_C")
    local w = enc and term and try(function() return term.TerminalWidget end)
    w = valid(w) and try(function() return w.Widget end)                     -- (UWidgetComponent -> UFinalEncounterTerminalUI)
    local bar = valid(w) and try(function() return w.ProgressBar end)
    local p = valid(bar) and num(try(function() return bar.Percent end)) or 0
    CN.pct = math.floor(clamp(p, 0, 1) * 1000)
    local best = CN.pct
    if enc then for _, f in ipairs(fl) do if f.run and (f.pct or 0) > best then best = f.pct end end end
    local ahead = best - CN.pct                                              -- (1000 = EncounterDuration, 180 s)
    local dil = enc and ahead >= 5 and clamp(1 + ahead * 0.18 / 1.5, 1.5, 20) or 1
    if term and dil ~= (CN.dil or 1) then
        -- (logged only from 3 s on: small steps came twice a second)
        if dil == 1 then if CN.clk_far then CN.clk_far = nil; log("boss3 catnap: console clock equal again (%d)", CN.pct) end
        elseif (CN.dil or 1) == 1 and ahead >= 17 then CN.clk_far = true; log("boss3 catnap: console clock %.1f s behind a friend's -> faster", ahead * 0.18) end
        CN.dil = dil
        term.CustomTimeDilation = dil
    end
    return CN.pct
end
CN.cpend, CN.nfill, CN.nseen, CN.wsince = {}, {}, {}, {}
function CN.waited(k, t)            -- a friend's slot k first seen filled (ours empty) at least 1.2 s ago
    if not CN.wsince[k] then CN.wsince[k] = t end
    return t - CN.wsince[k] >= 1.2
end
-- (1.9.0) green nodes lit here: bit 0 = BP_GreenPower_C_0 (north wall, powered by the battery in R6 / R4 under it -
-- the node that charges the green hand for the corridor receivers), bit 1 = _1 (above the console). Lit = its
-- PointLight visible (b10 probe gnode.lua).
local function cn_node_bits()
    local t = os.clock()
    if t < (CN.gn_t or 0) then return CN.gn or 0 end
    CN.gn_t = t + 0.5
    local bits = 0
    for i = 0, 1 do
        local g = try(StaticFindObject, FIN_LVL .. "BP_GreenPower_C_" .. i)
        local pl = valid(g) and try(function() return g.PointLight end)
        -- (1.9.0 live test: G0's light is VISIBLE while dark - dark = Intensity 0, lit = 500; G1 dark = hidden)
        if valid(pl) and try(function() return pl:IsVisible() end) == true and (num(try(function() return pl.Intensity end)) or 0) > 0 then
            bits = bits | (1 << i)
        end
    end
    CN.gn = bits
    return bits
end
-- (1.9.0, playtest 12-11: "the battery for the green-hand power - the other player can't see/use that power") a
-- friend's north green node is lit, ours stays dark for 2 s -> our node sockets 4/6 get a REAL battery where the
-- friend has one. Cause seen in the user's log: coop_ch3's receiver sync ("R" -> PowerOn(nil, true)) marked our R6 as
-- powered WITHOUT a battery, so the once-per-level mirror below never ran and the node never got power. A socket that
-- reads HasPower while the node stays dark is switched off first (AReceiverBase::PowerOff(), 0 params). At most every
-- 8 s, 4 times per level.
local function cn_node_fix(fl, t, wnode)
    local fgn = 0
    for _, f in ipairs(fl) do fgn = fgn | (f.node or 0) end
    if fgn & 1 == 0 or cn_node_bits() & 1 ~= 0 then CN.gdark = nil; return false end
    CN.gdark = CN.gdark or t
    if t - CN.gdark < 2 or t < (CN.grep_t or 0) or (CN.grep_n or 0) >= 4 then return false end
    -- an EMPTY socket the friend has filled first; else one that reads powered (no battery / no effect) - switched off
    -- and filled again with a real battery (alternating 6 / 4)
    local pick, hp
    for pass = 1, 2 do
        for _, k in ipairs((pass == 2 and (CN.grep_n or 0) % 2 == 1) and { 4, 6 } or { 6, 4 }) do
            local r = try(StaticFindObject, FIN_LVL .. "BP_ReceiverNew_C_" .. k)
            if not pick and valid(r) and wnode & (1 << k) ~= 0 and t >= (CN.cpend[k] or 0) then
                local h = try(function() return r.HasPower end) == true
                -- (1.9.1: a socket with a battery in it is fine - the node is dark because our own hand just took its
                -- charge; playtest 12-13: 7 false repairs, each one also gave a free new charge)
                local full, rl = false, h and v3(try(function() return r:K2_GetActorLocation() end))
                for i = 0, 4 do
                    local b = rl and nb_bat(i)
                    local bl = b and v3(try(function() return b:K2_GetActorLocation() end))
                    if bl and d3(bl, rl) < 70 then full = true end
                end
                if (pass == 1) ~= h and not full then pick, hp = k, h end
            end
        end
    end
    if not pick then return false end
    CN.grep_t, CN.grep_n = t + 8, (CN.grep_n or 0) + 1
    local r = try(StaticFindObject, FIN_LVL .. "BP_ReceiverNew_C_" .. pick)
    local rl = valid(r) and try(function() return r:K2_GetActorLocation() end)
    if not rl then return false end
    if hp then
        pcall(function() r:PowerOff() end)
        log("boss3 catnap: friend's green node is lit, ours dark - node socket %d switched off to be filled again", pick)
    end
    local bat = cn_free_battery(rl)
    if bat then cn_fill(pick, bat, " - the friend's green node is lit, ours was dark"); return true end
    log("boss3 catnap: friend's green node is lit, ours dark - no free battery for node socket %d", pick)
    return false
end
local function cn_console(fl, enc)
    local t = now()
    if t < (CN.con_t or 0) then return end
    CN.con_t = t + 0.3
    if not CN.nb_old then return end                          -- (1.9.1: NB does it, battery by battery)
    if not enc and next(CN.cfill) then CN.cfill = {} end      -- (our fight is over / was reset: a new one may be filled again)
    local want, wnode = 0, 0
    for _, f in ipairs(fl) do
        if f.run then want = want | ((f.slots or 0) & 15) end
        wnode = wnode | ((f.slots or 0) & 80)                 -- (node sockets 4 + 6: any friend, fight or not)
    end
    if cn_node_fix(fl, t, wnode) then return end
    local mine = cn_slots()
    -- (1.9.0 live test: the friend's slot bit came 0.4 s BEFORE coop_ch3 put his battery copy into our slot, so a
    -- second battery (one the console needs later) was put in and the copy landed on top: wait 1.2 s for the copy)
    for k = 0, 6 do if (want | wnode) & (1 << k) == 0 or mine & (1 << k) ~= 0 then CN.wsince[k] = nil end end
    -- a slot that held a battery in OUR fight is never filled again in this fight (a used-up battery stays used)
    for k = 0, 3 do if enc and mine & (1 << k) ~= 0 then CN.cfill[k] = 2 end end
    for _, k in ipairs({ 4, 6 }) do if mine & (1 << k) ~= 0 then CN.nseen[k] = true end end
    -- node sockets: a friend put a battery in, ours never held one in this level -> once per level (taking it out
    -- again is not mirrored: that battery is usually carried to the console next)
    for _, k in ipairs({ 4, 6 }) do
        local m = 1 << k
        if wnode & m ~= 0 and mine & m == 0 and not CN.nseen[k] and not CN.nfill[k] and t >= (CN.cpend[k] or 0) and CN.waited(k, t) then
            local r = try(StaticFindObject, FIN_LVL .. "BP_ReceiverNew_C_" .. k)
            local rl = valid(r) and try(function() return r:K2_GetActorLocation() end)
            local bat = rl and cn_free_battery(rl)
            if bat then CN.nfill[k] = true; cn_fill(k, bat); return end
            log1("node nobat" .. k, "catnap: no free battery for node socket %d", k)
        end
    end
    if want == 0 then return end
    for k = 0, 3 do
        local m = 1 << k
        if want & m ~= 0 and mine & m == 0 and (CN.cfill[k] or 0) < 2 and (enc or k == CON_START) and t >= (CN.cpend[k] or 0) and CN.waited(k, t) then
            if not enc then
                local term = B.find("BP_SecurityTerminal_C")
                local tc = term and num(try(function() return term.TutorialCurr end)) or 0
                if tc < CON_TUT then log1("con tut" .. tc, "catnap: a friend started the fight - ours waits for the console step of Poppy's tutorial (%d)", tc); return end
            end
            local r = try(StaticFindObject, FIN_LVL .. "BP_ReceiverNew_C_" .. k)
            local rl = valid(r) and try(function() return r:K2_GetActorLocation() end)
            local bat = rl and cn_free_battery(rl)
            if not bat then log1("con nobat" .. k, "catnap: no free battery for console slot %d", k); return end
            CN.cfill[k] = (CN.cfill[k] or 0) + 1
            cn_fill(k, bat, (not enc and k == CON_START) and " - our fight starts with it" or "")
            return                                                -- (one slot per pass)
        end
    end
end
-- round 10: the hatch attack is pulled shut by EITHER player (user: the fight is played together). Only the authority's
-- game has the real hatch attack (followers: SetCanHatchAttack(false)). When it starts (N3 hatch bit) a follower opens
-- ITS hatch with the hatch Blueprint's own StartHatchAttack() - its jumpscare timer pushed out first, so it can't hurt
-- the follower - and can grab and pull it like the authority. His hatch pulled shut (bIsHatchAttacking true -> false
-- while the authority's attack still runs) -> "b3 P" -> the authority ends its attack the way its own pull does
-- (ANappyCatEncounterManager::EndHatchAttack(), native, 0 params). The authority's attack over first (he pulled it /
-- jumpscare) -> the follower's open hatch is closed again (the Blueprint's EndHatchAttack()).
local HATCH_JS = 100000          -- s: the follower's own hatch jumpscare timer while it mirrors the authority's attack
local function cn_hatch_actor() return B.find("BP_Nappy_Hatch_C") end
local function cn_hatch_follow(af)
    local h = cn_hatch_actor()
    if not h then return end
    local open = try(function() return h.bIsHatchAttacking end) == true
    local hp = pathof(h)
    if af and af.hatch and not CN.hopen and not open and not CN.hsent then
        CN.hopen, CN.hwas = true, false
        CN.hjs0 = CN.hjs0 or num(try(function() return h.JumpscareTimer end))
        cn_late(function()
            local x = hp and try(StaticFindObject, hp)
            if not valid(x) then return end
            x.JumpscareTimer = HATCH_JS
            x:StartHatchAttack()
        end, "boss3 catnap hatch open")
        log("boss3 catnap: the friend's hatch attack -> our hatch opened (pull it shut to help)")
        return
    end
    if not CN.hopen then
        if CN.hsent and not (af and af.hatch) then CN.hsent = nil end         -- (that attack is over everywhere)
        return
    end
    if open then CN.hwas = true end
    if af and af.hatch then
        if CN.hwas and not open then                                          -- we pulled ours shut
            CN.hopen, CN.hsent = false, true
            local js0 = CN.hjs0
            if js0 then cn_late(function() local x = hp and try(StaticFindObject, hp); if valid(x) then x.JumpscareTimer = js0 end end, "boss3 catnap hatch js") end
            Coop.send_event("b3", "P")
            log("boss3 catnap: we pulled the hatch shut -> sent to the fight's authority")
        end
        return
    end
    -- the authority's attack is over (he pulled it, or the cat jumped): ours closes as well
    CN.hopen = false
    local js0 = CN.hjs0
    cn_late(function()
        local x = hp and try(StaticFindObject, hp)
        if not valid(x) then return end
        if x.bIsHatchAttacking == true then x:EndHatchAttack() end
        if js0 then x.JumpscareTimer = js0 end
    end, "boss3 catnap hatch close")
    log("boss3 catnap: the friend's hatch attack is over -> our hatch closed")
end
-- authority: a friend pulled his copy of the hatch shut while our attack runs -> end ours the way the Blueprint ends
-- it after a pull (its own EndHatchAttack(), 0 params - LIVE b10: closes the hatch at once, bIsHatchAttacking false);
-- still running 1.5 s later (level script flag) -> the manager's native EndHatchAttack() as well, once
local function cn_hatch_pulled()
    if CN.hend_t and now() >= CN.hend_t then
        CN.hend_t = nil
        if cn_hatch() then
            cn_late(function() local mg = B.find("BP_NappyCatEncounterManager_C"); if mg then mg:EndHatchAttack() end end, "boss3 catnap hatch end 2")
            log("boss3 catnap: hatch attack still on after the friend's pull -> manager EndHatchAttack()")
        end
    end
    if not CN.hpull then return end
    CN.hpull = nil
    if not cn_hatch() then return end
    local h = cn_hatch_actor()
    local hp = h and pathof(h)
    cn_late(function()
        local x = hp and try(StaticFindObject, hp)
        if valid(x) and x.bIsHatchAttacking == true then x:EndHatchAttack() end
    end, "boss3 catnap hatch end")
    CN.hend_t = now() + 1.5
    log("boss3 catnap: friend pulled the hatch shut -> our hatch attack ends")
end
-- our OWN fight runs while a friend's fight is the shared one (round 9: e.g. the follower also put a battery into his
-- own console): our fight is muted instead of puppeted - real cat off (SetRealCatEnabled(false): it can't kill us),
-- no hatch attacks (SetCanHatchAttack(false)), our cats hidden; the friend's cats are shown as visual puppets like in
-- a game without a fight. Our cats are NOT moved: moving/destroying animated cat actors from the actor tick is the
-- anim deadlock class (b7 run 4, memory poppycoop-ue4ss-anim-deadlock). Undone when we are no longer a follower.
-- (1.9.1, C7) native ANappyCatEncounterManager::HandlePlayerLeavingEarly, called by the arena's 4 LeaveBossKillBoxes (the
-- hall mouths) when the player touches one during HIS running fight: it makes a cat the real one and lets it jump AT
-- ONCE, from anywhere ("DON'T BE SELFISH"). LIVE 12-14: a muted follower stood in a hall mouth, the friend died, the
-- fight was taken over -> killed 1.4 s later by a cat nobody could see.
-- (user 12-14: leaving = death stays, for two players too.) The boxes are on once we stood inside the arena; off only in
-- the take-over grace and in the ending. A muted follower who touches one: the cat the game picks is taken out of the
-- mute (seen, heard, real) and gets him - CN.kill_cat.
function CN.leave_box(n)
    local t = os.clock()
    if t < (CN.box_t or 0) then return end
    CN.box_t = t + 0.5
    local p = my_pos()
    local inside = p and p.X > -10250 and p.X < -9100 and p.Y > 5680
    local off = CN.grace_t ~= nil or CN.tag_now() == true
    if not off and CN.box_off ~= false and not inside then off = true end   -- (armed only once we stood inside)
    CN.boxes = CN.boxes or cn_sorted("LeaveBossKillBox")
    for _, q in ipairs(CN.boxes) do
        local b = try(StaticFindObject, q)
        if valid(b) and (b:GetActorEnableCollision() == true) == off then b:SetActorEnableCollision(not off) end
    end
    if CN.box_off ~= off then
        CN.box_off = off
        log("boss3 catnap: the leaving-early kill boxes are %s", off and "off" or "on (leaving the arena = death)")
    end
end
function CN.mute_cat(c, off)
    for n, v in pairs({ CapsuleComponent = 3, BoxCollision = 1 }) do         -- (LIVE: the values of a running cat)
        local m = try(function() return c[n] end)
        if valid(m) then m:SetCollisionEnabled(off and 0 or v) end
    end
    for _, n in ipairs({ "MetaSoundsComponent", "StereoMetaSoundsComponent", "FootstepMetaSoundsComponent" }) do
        local m = try(function() return c[n] end)
        if valid(m) then m:SetVolumeMultiplier(off and 0 or 1) end
    end
end
-- a muted follower left the arena: which cat may kill him (nil = none). Only near a hall mouth box and with the boxes on.
function CN.at_box()
    local p = CN.box_off == false and my_pos()
    if not p or (p.X > -10250 and p.X < -9100 and p.Y > 5680) then return false end
    for _, q in ipairs(CN.boxes or {}) do
        local b = try(StaticFindObject, q)
        local l = valid(b) and v3(try(function() return b:K2_GetActorLocation() end))
        if l and (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 < 700 * 700 then return true end
    end
    return false
end
local function cn_mute(on)
    if (CN.muted == true) == on then
        if on then
            local t = os.clock()
            if CN.kill_cat and (Game.dead or t > CN.kill_t) then CN.kill_cat = nil end
            local chk = t >= (CN.froz_t or 0)
            if chk then CN.froz_t = t + 0.25 end
            for _, m in ipairs(cn_list()) do
              if not CN.kill_cat and m.a.bIsRealCat == true and not Game.dead and CN.at_box() then
                CN.kill_cat, CN.kill_t = m.path, t + 12
                m.a:SetActorHiddenInGame(false); CN.mhid[m.path] = nil
                CN.mute_cat(m.a, false); CN.froz[m.path] = nil
                log("boss3 catnap: we left the arena - %s is shown and may kill us", short(m.path))
              end
              if m.path ~= CN.kill_cat then
                if m.a.bHidden ~= true then m.a:SetActorHiddenInGame(true); CN.mhid[m.path] = true end
                -- (1.9.1, C7) native code: at the end of an attack the game kills only if the cat's bIsRealCat is true - and
                -- "leaving early" / the hatch make a cat the real one even with SetRealCatEnabled(false). A muted cat is
                -- never real -> it can't kill. (1.9.0 froze attackers with CustomTimeDilation 0: not needed any more, and
                -- it left cats standing in the halls for a take-over.)
                if m.a.bIsRealCat == true then
                    m.a.bIsRealCat = false
                    CN.nreal = (CN.nreal or 0) + 1
                    if CN.nreal <= 5 or CN.nreal % 50 == 0 then log("boss3 catnap: our muted cat %s became the real one (state %s) -> switched back, can't kill us (%d)", short(m.path), tostring(num(m.a.CurrentCatState)), CN.nreal) end
                end
                if chk then pcall(function() m.a:SetKillMagnetOn(false) end) end
                -- unseen = also not to be bumped into, not to be hit by our flare (its hit sound!) and not to be heard
                if not CN.froz[m.path] then
                    CN.froz[m.path] = true
                    CN.mute_cat(m.a, true)
                end
              end
            end
            if CN.snd_t and t > CN.snd_t then
                CN.snd_t = nil
                for _, m in ipairs(cn_list()) do if m.path ~= CN.kill_cat then pcall(function() m.a.MetaSoundsComponent:SetVolumeMultiplier(0) end) end end
            end
            -- (round 9 LIVE: a muted fight still spawned its boss cat ~4 s after the mute and killed the follower
            -- ~50 s later - "DON'T BE SELFISH". The game can switch the real cat on again: re-send every 2 s -
            -- 1.9.0: every 1 s)
            if t >= (CN.mute_next or 0) and not CN.kill_cat then
                CN.mute_next = t + 1
                local mg = B.find("BP_NappyCatEncounterManager_C")
                if mg then mg:SetRealCatEnabled(false); mg:SetCanHatchAttack(false) end
            end
        end
        return
    end
    CN.muted = on
    local mg = B.find("BP_NappyCatEncounterManager_C")
    if mg then
        mg:SetRealCatEnabled(not on)            -- (ANappyCatEncounterManager, 1 bool param - PDB newVal)
        mg:SetCanHatchAttack(not on)
    end
    if not on then
        for path in pairs(CN.mhid) do
            local c = try(StaticFindObject, path)
            if valid(c) then c:SetActorHiddenInGame(false) end
        end
        CN.mhid = {}
        for path in pairs(CN.froz) do
            local c = try(StaticFindObject, path)
            if valid(c) then CN.mute_cat(c, false) end
        end
        CN.froz = {}
    end
    log("boss3 catnap: our own fight %s", on and "muted (the friend's fight is the shared one)" or "runs normally again")
end
CN.mhid = {}
local WIN_WAIT = 6                -- (round 11: 4 -> 6, the friend's "b3 W" comes ~2 s after his fight ended)
local GRACE = 5                  -- s: real cat off after taking over a friend's fight (round 11)
local function cn_won() return P.CH3 ~= nil and P.CH3.Ledger ~= nil and P.CH3.Ledger["G Playtime.GPZ.CatnapDefeated"] == "1" end
-- 1.9.1 (playtest 2026-12-13): the win for everybody. Level script function "Nappy Cat Death Win" (0 params) = the real
-- win: the ending scene (~43 s), the tag CatnapDefeated, the encounter's end, the elevator (LIVE 2026-12-13, called from
-- here in a running fight). The winner's game says so the moment its own win tag appears (not 44 s later, when its scene is over):
-- "b3 W" -> every friend in the arena sees the ending in his own game; one who was dead or comes in with F6 within
-- WIN_KEEP s sees it 3 s after he stands in the arena.
CN.WIN_TAG, CN.WIN_KEEP = "Playtime.GPZ.CatnapDefeated", 90
function CN.tag_now() return P.CH3 ~= nil and P.CH3.tag_seen ~= nil and P.CH3.tag_seen(CN.WIN_TAG) end
-- the cutscene CatNap waits above the arena (z ~5760, visible), lies on its floor in the ending and is hidden after it (LIVE)
function CN.cat_down()
    local c = B.find("BP_NappyBase_Cutscene_C")
    local l = c and v3(try(function() return c:K2_GetActorLocation() end))
    return l ~= nil and (l.Z < 5000 or try(function() return c.bHidden end) == true)
end
function CN.play_ending(from)
    local ls = B.find("MP_FinalEncounter_Functionality_C")
    if not ls then return false end
    CN.ending, CN.win_sent = true, true
    CN.token = ""
    cn_restore()
    if CN.hopen then cn_hatch_follow(nil) end
    -- (our fight's cats stay muted during the scene, see win_tick: LIVE 12-14 un-muted, the real cat came back and killed
    -- the partner 31 s into the ending)
    log("boss3 catnap: friend %s beat CatNap - the ending plays here too", tostring(from))
    -- the winner's green hand brought the cutscene CatNap down into the arena and switched his mesh on (LIVE: z 5764 -> 4424);
    -- that didn't happen here: without it the scene has no CatNap. The game hides him again at its end.
    pcall(function()
        local c = B.find("BP_NappyBase_Cutscene_C")
        if not c then return end
        c:SetActorHiddenInGame(false)
        c:K2_SetActorLocation({ X = -10327, Y = 6249, Z = 4424 }, false, POUT(), true)
        c.Mesh:SetVisibility(true, false)
    end)
    ls["Nappy Cat Death Win"](ls)
    return true
end
function CN.win_tick(enc)
    if CN.ending then
        if enc then cn_mute(true) end                  -- the fight's cats can't kill anybody during the scene (winner, too)
        return true
    end
    local w = B.fwin
    if w then
        if os.clock() - w.t > CN.WIN_KEEP then B.fwin = nil
        elseif Game.dead or not valid(Game.pawn) then CN.alive_t = nil
        else
            CN.alive_t = CN.alive_t or os.clock()
            if enc or os.clock() - CN.alive_t >= 3 then
                B.fwin = nil
                if CN.play_ending(w.from) then return true end
            end
        end
    end
    if enc and not CN.win_sent then
        CN.enc_seen, CN.enc_off = true, nil
        local has = CN.tag_now()
        if CN.tag0 == nil then CN.tag0 = has end       -- (a save from after the win has the tag already)
        if has and not CN.tag0 then
            CN.win_sent, CN.ending, CN.token = true, true, ""
            log("boss3 catnap: we beat CatNap -> friends")
            Coop.send_event("b3", "W")
            cn_restore()
            return true
        end
    elseif not enc and CN.enc_seen and not CN.win_sent and not Game.dead then
        -- the tag was there before this fight: a win only if CatNap lies on the floor (a fight that was reset, e.g. by
        -- leaving the arena, is none - before 1.9.1 that was sent as a win, too)
        CN.enc_off = CN.enc_off or os.clock()
        if os.clock() - CN.enc_off >= 2 then
            CN.enc_seen = nil
            if CN.cat_down() then
                CN.win_sent = true
                log("boss3 catnap: our fight ended with CatNap down (win) -> friends")
                Coop.send_event("b3", "W")
            end
        end
    end
    return false
end
function CN.share(dt)
    if CN.ending and Game.map == M_FIN then CN.enc = cn_enc(); CN.win_tick(CN.enc); return end    -- (also when the friends leave now)
    if not cn_on() then CN.token = ""; cn_restore(); if CN.muted then cn_mute(false) end; return end
    local enc = cn_enc()
    CN.enc = enc
    local myid = P.Net.myid or -1
    if CN.win_tick(enc) then return end              -- 1.9.1 (was: RestartLevel of the friend's fight - no ending for him)
    -- every friend's N3 header; the shared fight = the running fight that is ALREADY the shared one (sticky: a second
    -- fight started later never takes over), else the lowest player id among the running fights
    local fl, run = {}, {}
    if enc then run[myid] = true end
    for _, fr in ipairs(B.friends()) do
        local rest = fr.s:match(" N3=(%S+)")
        local f = rest and cn_parse(rest)
        if f then fl[#fl + 1] = f; f.id = fr.id; f.dead = fr.dead; f.nb = nb_parse(fr.s); if f.run then run[fr.id] = f end end
    end
    -- (round 9) the shared fight (CN.auth, a friend's) just ended with a WIN (coop_ch3 ledger: a friend got Playtime.GPZ.CatnapDefeated) while
    -- our own fight was muted (= we were a follower in the last 10 s): taking it over would leave us alone with
    -- CatNap. Reset our fight instead (RestartLevel, as the death watchdog): the arena comes back without a fight and
    -- coop_ch3 grants the win tag there -> the elevator to the ending works. Once per level. (The winner himself is
    -- never muted: a muted game has no real cat to beat.)
    -- The win tag comes over coop_ch3's 1 s poll, so taking over waits up to WIN_WAIT s after the friend's fight ended.
    if enc and CN.auth and CN.auth ~= myid and not run[CN.auth] and CN.muted_at and os.clock() - CN.muted_at < 10 and not CN.won_reset then
        CN.end_t = CN.end_t or os.clock()
        if cn_won() and CN.won0 == false then
            CN.won_reset = true
            B.fwin = B.fwin or { from = CN.auth, t = os.clock() }      -- 1.9.1: the ending here too (was: RestartLevel)
            return
        end
        -- 1.9.1: the friend is dead or gone (no winner): no waiting, we take his fight over at once
        local alive = false
        for _, fr in ipairs(B.friends()) do if fr.id == CN.auth and not fr.dead then alive = true end end
        if alive and os.clock() - CN.end_t < WIN_WAIT then return end
    end
    CN.end_t = nil
    local auth = (CN.auth ~= nil and run[CN.auth]) and CN.auth or nil
    -- (round 10) two fights started at the same moment (each game saw only its own one first) -> both claim to be the
    -- authority: the lower player id keeps it, the other yields (its fight is then muted; the console slots are
    -- mirrored both ways, so no progress is lost)
    if auth == myid then
        for _, f in ipairs(fl) do
            if f.run and f.claim and f.id < myid then auth = f.id; log("boss3 catnap: both fights claimed the lead - player %s keeps it", tostring(f.id)) end
        end
    end
    -- (modreview2 12-23: the one we follow gave the lead to another fight: a third player stayed with him and saw no CatNap at all)
    if auth and auth ~= myid and not run[auth].claim then
        local lead
        for id, f in pairs(run) do if id ~= myid and f.claim and (not lead or id < lead) then lead = id end end
        auth = lead or auth
    end
    if not auth then for id in pairs(run) do if auth == nil or id < auth then auth = id end end end
    if auth ~= CN.auth then
        log("boss3 catnap: shared fight = %s", auth == myid and "ours" or auth and ("player " .. tostring(auth)) or "none")
        -- (round 11) we take over a friend's running fight (he died / left): our real cat is wherever our muted fight
        -- left it and killed the new authority within seconds (LIVE b10) -> GRACE s with the real cat + hatch off
        if auth == myid and CN.auth ~= nil and enc then
            CN.grace_t = os.clock() + GRACE
            log("boss3 catnap: took over the fight - real cat off for %d s", GRACE)
        end
        CN.auth = auth
    end
    local af = auth ~= myid and run[auth] or nil
    if enc then CN.leave_box(#fl) end
    CN.nb_tick(fl, enc)                             -- (1.9.1: the batteries, one shared table)
    cn_corridors(fl)                                -- (also with no friend here: clears what we mirrored for a friend who left)
    cn_console(fl, enc)                             -- (round 10: console slots both ways)
    local sbits = cn_slots()
    local tut = cn_tut_bits()
    local head = (" N3=%d,%d,%d,%d,%d,%d,%d,%d"):format(enc and 1 or 0, sbits, cn_sock_bits(), cn_hatch() and 1 or 0, tut, auth == myid and 1 or 0,
        cn_node_bits(), CN.clock(fl, enc))                                -- (1.9.0: 7th field = green node bits; 1.9.1: 8th = charge bar)
    -- tutorial progress is shared while OUR fight does not run: the friend furthest ahead leads (round 10: also while a
    -- friend's fight runs - a player who died/reloaded or joined late is at tutorial step 1 again, and the console only
    -- takes the mirrored start battery at the console step, LIVE b10)
    if not enc then
        local best = tut
        for _, f in ipairs(fl) do if f.tut | best ~= best then best = best | f.tut end end
        if best ~= tut then cn_tut_follow(best) end
    end
    -- (test only, B.test_god set at runtime by a test tool - survives a level change: our real cat stays off while
    -- our fight runs, so a test player survives long tests; "all" = no hatch attacks either)
    if B.test_god and enc and os.clock() >= (CN.god_t or 0) then
        CN.god_t = os.clock() + 1
        local mg = B.find("BP_NappyCatEncounterManager_C")
        if mg then mg:SetRealCatEnabled(false); if B.test_god == "all" then mg:SetCanHatchAttack(false) end end
    end
    if auth == myid then
        cn_restore()
        if CN.muted then cn_mute(false) end
        if CN.grace_t then
            local mg = B.find("BP_NappyCatEncounterManager_C")
            if os.clock() < CN.grace_t then
                if mg and os.clock() >= (CN.grace_n or 0) then CN.grace_n = os.clock() + 1; mg:SetRealCatEnabled(false); mg:SetCanHatchAttack(false) end
            else
                CN.grace_t = nil
                if mg and not B.test_god then mg:SetRealCatEnabled(true); mg:SetCanHatchAttack(true) end
                log("boss3 catnap: grace over - real cat on")
            end
        end
        CN.fr = {}
        if CN.hopen then cn_hatch_follow(nil) end   -- (we were a follower with our hatch open: close it)
        cn_hatch_pulled()
        -- authority: the friends' flare hits, then our cats
        local mine = cn_list()
        for i in pairs(CN.hits) do
            local m = mine[i]
            if m then
                -- (the hit starts the cat's dissolve / death montage: in the late queue if possible - no anim work in the tick)
                -- (the late queue only while it really runs - it stalls when the flare gun is out, b7; else right here,
                -- as verified live in b6/b7 runs 1-4)
                local path = m.path
                -- (1.9.1: the game's own handler with a torch actor - LIVE on a fake: mesh gone at once, 5 s later back in the
                -- pool, as with our own shot. SetHitByFlare only wrote a flag.)
                local function hit()
                    local c = try(StaticFindObject, path)
                    if not valid(c) or not CN.shown(c) then return end           -- (hit already)
                    local tc = B.FL.any()
                    local tip = tc and try(function() return tc.Tip end)
                    if valid(tip) then c:OnOverlapBegin(c.BoxCollision, tc, tip, 0, false, POUT()) else c:OnFlareHit(c.bIsRealCat == true) end
                end
                local L = P.Late
                if P.late and L and L.hooked and L.at and os.clock() - L.at < 0.5 then P.late(hit, "boss3 catnap flare hit") else hit() end
                log("boss3 catnap: friend's flare hit our cat %d (%s, real=%s)", i, short(m.path), tostring(m.a.bIsRealCat == true))
            end
            CN.hits[i] = nil
        end
        local parts = { head }
        for _, m in ipairs(mine) do
            local l, r = m.a:K2_GetActorLocation(), ROTIN(m.a:K2_GetActorRotation())
            parts[#parts + 1] = ("%.0f,%.0f,%.0f,%.0f,%d,%d,%d"):format(l.X, l.Y, l.Z, r.Yaw, num(m.a.CurrentCatState) or 0,
                CN.shown(m.a) and 0 or 1, m.a.bIsRealCat == true and 1 or 0)
        end
        CN.token = table.concat(parts, "/")
        return
    end
    CN.token = head
    CN.hits = {}                                    -- (hits only count for the shared fight's game)
    if not af then
        if CN.fr.run then cn_news(CN.fr.id, { run = false, n = 0 }) end
        if CN.hopen then cn_hatch_follow(nil) end
        cn_restore()
        if CN.muted then cn_mute(false) end
        return
    end
    cn_news(auth, af)
    cn_hatch_follow(af)                             -- (round 10: we can pull the authority's hatch attack shut too)
    cn_mute(enc)                                    -- (our own fight runs too: muted, see cn_mute)
    if CN.muted then
        CN.muted_at = os.clock()
        -- (the win tag can already be in the ledger before this fight - LIVE b9 session 10 - only a NEW one is a win)
        if CN.won0 == nil then CN.won0 = cn_won() end
    end
    cn_vis(af, dt)                                  -- the shared fight's cats as visual-only puppets (b7)
end
if Coop and Coop.on then Coop.on("b3", function(from, payload)
    if payload == "W" then
        log("boss3 catnap: friend %s beat CatNap", tostring(from))
        if not CN.ending then
            B.fwin = { from = from, t = os.clock() }
            cn_popup(from, Game.map == M_FIN and "beat CatNap!" or "beat CatNap - F6 takes you there")
        end
        return
    end
    if Game.map ~= M_FIN and not (payload or ""):match("^[FS] %S+ %d") then return end
    local i = tonumber((payload or ""):match("^H (%d+)"))
    if i then CN.hits[i] = true; return end
    if payload == "P" then CN.hpull = true; return end
    local fk, fmap, fid, frest = (payload or ""):match("^([FS]) (%S+) (%d+) (.+)$")      -- (1.9.1: a friend's flare)
    if fk then
        local n = {}
        for x in frest:gmatch("%S+") do n[#n + 1] = tonumber(x) or 0 end
        if fmap == Game.map and #n >= 3 then B.FL.recv(from, fk, fid, n) end
        return
    end
    local gi, gs = (payload or ""):match("^G (%d+) ([%d%.]+)")
    if gi then CN.gin[tonumber(gi)] = math.min(30, tonumber(gs) or 3) end
end) end
-- round 8 (item 3): death during the CatNap fight. In the real game the CatNap kill -> "GET UP" -> loading -> the
-- fight is reset. LIVE b8 run 3 (and b7 runs 2 + 6): sometimes the kill never brings up the death screen
-- (BPW_DeathScreen_C not in the viewport, IsPlayerAlive false, fight running) and the game waits forever - with
-- main.lua's spectator camera off as well, so that camera was not the cause. Reloads that work come ~20 s after the
-- death. (a) main.lua's spectator camera is not used in the Final anyway (P.no_spectate: the game's own death view);
-- (b) safety net: still dead DEATH_WAIT s later while our fight still runs -> APlayerController::RestartLevel()
-- (engine, 0 params): LIVE b8 it reloaded the Final with the fight reset and the player alive at the arena start.
-- (Tried first, no effect on the stuck game: APlaytimeGameState::ReloadFromCheckpoint(), AWireCharacter::
-- ShowDeathScreen(true), the death screen widget's AddToViewport + ActivateDeathScreen(true).) Once per death.
local DEATH_WAIT = 30
P.no_spectate = function() return Game.map == M_FIN end
-- (round 9: the same stuck death LIVE in the School - Miss Delight's final chase kill at checkpoint 20: IsPlayerAlive
-- false, BPW_DeathScreen_C not in the viewport, nothing for minutes; RestartLevel there too -> School start, alive.)
local function stuck_death(st, running, what)
    if not Game.dead then st.dead_t, st.reload_sent = nil, nil; return end
    local t = os.clock()
    st.dead_t = st.dead_t or t
    if st.reload_sent or t - st.dead_t < DEATH_WAIT or not running then return end
    st.reload_sent = true
    local pc = valid(Game.pawn) and try(function() return Game.pawn:GetController() end)
    if not valid(pc) then log("boss3 %s: dead for %d s - no player controller to restart", what, DEATH_WAIT); return end
    log("boss3 %s: dead for %d s and no death screen - restarting the level", what, DEATH_WAIT)
    -- (1.9.6: at the late point when it runs - a level load from inside a tick can crash, see main.lua Game.late_load)
    if Game.late_load then Game.late_load(function() if valid(pc) then pc:RestartLevel() end end, "boss3 restart")
    else pc:RestartLevel() end
end
B.stuck_death = stuck_death
-- (1.9.1, C7: a friend died in the fight with no CatNap on the other's screen) who killed us: twice a second while a
-- fight runs a line with our own cats + what we were shown is kept; the last 4 are logged when we die (or the level goes)
function CN.witness()
    local t = os.clock()
    if t < (CN.hist_t or 0) then return end
    CN.hist_t = t + 0.5
    local pos, mine = my_pos(), cn_list()
    if not (CN.enc or CN.fr.run) then CN.hist = nil end
    if not pos or not (CN.enc or CN.fr.run) then return end
    local s = { ("%.1f me %.0f %.0f %.0f %s hatch=%s"):format(t, pos.X, pos.Y, pos.Z, CN.muted and "MUTED (friend's fight)" or CN.auth == (P.Net.myid or -1) and "AUTHORITY" or "no shared fight",
        tostring(cn_hatch())) }
    for i, m in ipairs(mine) do
        local l = v3(m.a:K2_GetActorLocation())
        if l.Z > 3000 or m.a.bIsRealCat == true then
            s[#s + 1] = ("own%d st%s%s%s d%.0f"):format(i, tostring(num(m.a.CurrentCatState)), m.a.bIsRealCat == true and " REAL" or "", CN.shown(m.a) and "" or " unseen", d3(l, pos))
        end
    end
    for i, v in ipairs(CN.vis) do
        local c = CN.af and CN.af.cats[i]
        if c and c.Z > 3000 then s[#s + 1] = ("friend's%d st%s%s d%.0f %s"):format(i, tostring(c.st), c.real and " REAL" or "", d3(c, pos), v.hid and (v.hit and "hidden(our hit)" or "hidden") or "shown") end
    end
    CN.hist = CN.hist or {}
    CN.hist[#CN.hist + 1] = table.concat(s, " | ")
    if #CN.hist > 4 then table.remove(CN.hist, 1) end
end
function CN.death_log(what)
    if not CN.hist or #CN.hist == 0 then return end
    log("boss3 catnap: %s - the last 2 s:", what)
    for _, l in ipairs(CN.hist) do log("boss3 catnap:   %s", l) end
    CN.hist = nil
end
function CN.death_watch()
    if Game.dead then
        if not CN.dead_log then CN.dead_log = true; CN.death_log("WE DIED in the fight") end
    else CN.dead_log = nil; CN.witness() end
    stuck_death(CN, cn_enc(), "catnap")
end
-- (round 11, TEST ONLY) B.test_green set at runtime by a test tool: the test save has Items.GreenHandDestroyed, so
-- every death/reload takes the lent green hand away -> give it again to every new pawn (3 s after it appears)
local function cn_test_green()
    local pawn = Game.pawn
    if not B.test_green or Game.dead or not valid(pawn) then return end
    local pp = pathof(pawn)
    if pp ~= CN.gg_pawn then CN.gg_pawn, CN.gg_t = pp, os.clock() + 3; return end
    if not CN.gg_t or os.clock() < CN.gg_t then return end
    CN.gg_t = nil
    cn_late(function()
        local p = try(StaticFindObject, pp)
        local cls = StaticFindObject("/Script/Playtime_Chapter3.GreenWireGunPrototype")
        if not (valid(p) and valid(cls)) then return end
        p:SwitchGun(cls, 1, false)
        local m = try(function() return p.SK_RightHand end)
        if valid(m) then m:SetVisibility(true, true) end
        -- the save's Items.GreenHandDestroyed leaves the hand "destroyed" (IsDestroyed true: it can't take green power,
        -- LIVE b11) -> HandPrototype::RestoreHand() (0 params, PDB)
        for _, g in ipairs(FindAllOf("GreenWireGunPrototype") or {}) do
            local h = valid(g) and try(function() return g:GetHand() end)
            if valid(h) and h:IsDestroyed() then h:RestoreHand() end
        end
        log("boss3 test: green hand given to %s", short(pp))
    end, "boss3 test green")
end
-- 1.9.2 (Noku 12-14: the flap on the ceiling was only ever open or shut, nothing in between): the door is the hatch's
-- Pivot, relative roll 0 = shut, -60 = open. LIVE 12-14: StartHatchAttack() plays the opening (2.4 s) in every game, a
-- pull plays the closing timeline (2.4 s, let go = it runs back), but only where the hand is; EndHatchAttack() snaps
-- -60 -> 0 in one frame. Now:
--   * " HP=<roll * 10>,<pulling 0/1>" in the state line while OUR hand moves the flap (from the closing timeline's own
--     alpha - never a mirrored angle, else two games would hold each other's flap); the friends' flap follows, eased;
--   * not only the look (user 12-14: "half shut and open again, for ever" must keep CatNap out for both): the game's rule,
--     LIVE: the jumpscare timer (7.5 s) starts when the flap is fully open, runs out without a jumpscare while the flap is
--     being pulled, and every let-go starts it again in full. The attack's game (the authority) does the same for a
--     FRIEND's pull: StartJumpScareTimer() (0 params) shortly before it would run out while he pulls, and when he lets go;
--   * a flap that snapped shut is shown closing from where it was (look only, the attack itself is over at once).
CN.HA = { tok = "", ALPHA = "Hatch_Closing_Animation_Alpha_FFCA70474F29C48F180DA0AD4FADF390", OPEN = -60, SPEED = 40 }
function CN.hatch_anim(dt)
    local H = CN.HA
    H.tok = ""
    local h = cn_hatch_actor()
    local pv = h and h.Pivot
    if not valid(pv) then H.ang, H.shut, H.mir = nil, nil, nil; return end
    local t = os.clock()
    local cur = pv.RelativeRotation.Roll
    local atk, can = h.bIsHatchAttacking == true, h.bCanBePulled == true
    local set
    -- shut by a script (ours or the game's own): close it visibly
    if H.atk and not atk and H.ang and H.ang < -2 then H.shut, H.shut_t, H.mir = H.ang, t, nil end
    H.atk = atk
    if atk then H.shut = nil end
    if H.shut then
        H.shut = math.min(0, H.shut + dt * H.SPEED)
        set = H.shut
        -- (ended while it was still opening: that timeline runs on for up to 2.4 s and would leave the flap open)
        if H.shut == 0 and t - H.shut_t > 3 then H.shut = nil end
    end
    if atk and can and has_prop(h, H.ALPHA) then
        local raw = H.OPEN * (1 - math.max(0, math.min(1, num(h[H.ALPHA]) or 0)))
        -- (bIsPulling = our own hand: the mirroring never writes it)
        local mine = h.bIsPulling == true
        if mine or raw > H.OPEN + 0.5 then H.tok = (" HP=%d,%d"):format(math.floor(raw * 10 + 0.5), mine and 1 or 0) end
        local want, fpull = nil, false
        for _, fr in ipairs(B.friends()) do
            local v, p = fr.s:match(" HP=(%-?%d+),?(%d?)")
            v = not fr.dead and tonumber(v)
            if v and p == "1" then fpull = true end
            if v then v = math.max(H.OPEN, math.min(0, v / 10)); if not want or v > want then want = v end end
        end
        if not CN.hopen then                                    -- (a follower's own timer is pushed out: cn_hatch_follow)
            if fpull then
                local K = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
                local rem = num(K:K2_GetTimerRemainingTime(h, "JumpscareTimerFinished")) or -1
                if rem < 0.5 then h:StartJumpScareTimer() end
            elseif H.fpull then
                h:StartJumpScareTimer()
                log("boss3 catnap: the friend let go of the hatch - CatNap's timer starts again")
            end
        end
        H.fpull = fpull
        if want then
            if not H.mir then log("boss3 catnap: the friend pulls the hatch - our flap follows") end
            H.want, H.want_t = want, t
        elseif H.mir and H.want > -12 and t - H.want_t < 1 then want = H.want       -- (nearly shut: his "shut" arrives in a moment)
        end
        if want or H.mir then
            local from = H.mir or raw
            H.mir = from + ((want or raw) - from) * math.min(1, dt * 14)
            if H.mir <= raw or (not want and H.mir - raw < 0.3) then
                set = raw
                if not want then H.mir = nil end
            else set = H.mir end
        end
    elseif not atk then H.mir, H.fpull = nil, nil end
    if set and math.abs(set - cur) > 0.02 then
        pv:K2_SetRelativeRotation(ROT(0, 0, set), false, POUT(), false)
        cur = set
    end
    H.ang = cur
end
function CN.tick(dt)
    CN.death_watch(); CN.observe(); CN.share(dt)
    if cn_on() then CN.hatch_anim(dt) else CN.HA.tok = "" end
    if B.test_green then cn_test_green() end
end
function CN.reset()
    CN.death_log("the level went away during the fight")
    CN.cats, CN.seen, CN.par, CN.next, CN.scan, CN.puppet, CN.hits, CN.sent, CN.token = {}, {}, nil, 0, 0, {}, {}, {}, ""
    CN.found, CN.step, CN.nb, CN.bpath, CN.fr, CN.spawn_t = {}, 0, {}, {}, {}, 0
    CN.sock, CN.sockb, CN.gr, CN.sapp, CN.gprev, CN.gapp, CN.gin, CN.sown = {}, {}, {}, {}, {}, {}, {}, {}   -- (round 9 corridor state)
    CN.vis, CN.src, CN.src_t, CN.src_w, CN.af, CN.snd_t, CN.nreal, CN.hist, CN.dead_log, CN.boxes, CN.box_off = {}, nil, 0, nil, nil, nil, nil, nil, nil, nil   -- (level unloaded: the engine destroys the visual puppets)
    CN.dead_t, CN.reload_sent, CN.auth, CN.muted, CN.mhid, CN.tutn, CN.won_reset, CN.muted_at, CN.end_t, CN.won0 = nil, nil, nil, nil, {}, {}, nil, nil, nil, nil
    CN.cfill, CN.con_t, CN.tut_started, CN.cpend, CN.nfill, CN.nseen = {}, nil, nil, {}, {}, {}
    CN.wsince = {}   -- (round 10 console mirror)
    CN.NB, CN.NBS, CN.nb_tok, CN.nb_old, CN.nb_t, CN.nb_rl, CN.nb_t0, CN.nb_w = {}, {}, " NB=1", false, 0, nil, nil, nil   -- (1.9.1 batteries)
    CN.clk_t, CN.pct, CN.dil = nil, nil, nil   -- (1.9.1 console clock)
    CN.hopen, CN.hwas, CN.hsent, CN.hjs0, CN.hpull, CN.hend_t = nil, nil, nil, nil, nil, nil                 -- (round 10 hatch)
    CN.HA.tok, CN.HA.ang, CN.HA.atk, CN.HA.shut, CN.HA.mir, CN.HA.fpull = "", nil, nil, nil, nil, nil                             -- (1.9.2)
    CN.ending, CN.tag0, CN.alive_t = nil, nil, nil   -- (1.9.1; B.fwin stays: a friend's win outlives our respawn)
    CN.enc_seen, CN.enc_off, CN.win_sent, CN.fwin, CN.grace_t, CN.grace_n, CN.gg_pawn = nil, nil, nil, nil, nil, nil, nil   -- (round 11)
    CN.pool, CN.froz, CN.froz_t, CN.gdark, CN.grep_t, CN.grep_n, CN.gn, CN.gn_t = {}, {}, nil, nil, nil, nil, nil, nil   -- (1.9.0; the level's puppets die with it)
end

------------------------------------------------------------------------------------------- module glue
local function tick(dt, have)
    if not have or Game.loading or not enabled() then return end
    if P.quiet and P.quiet() then return end
    if B.FL then
        local ok, err = pcall(B.FL.tick)
        if not ok then log1("fl " .. tostring(err), "flare: %s", tostring(err)) end
    end
    if Game.map == M_HSH then
        local ok, err = pcall(TD.tick, dt)
        if not ok then log1("td " .. tostring(err), "teddy: %s", tostring(err)) end
    elseif Game.map == "MP_Dome_Main" then
        B.dome_st = B.dome_st or {}
        B.stuck_death(B.dome_st, true, "dome")             -- (1.9.8: a Dome kill volume left you dead for good)
    elseif Game.map == M_SCH then
        B.stuck_death(MD, true, "school")
        local ok, err = pcall(MD.tick, dt)
        if not ok then log1("md " .. tostring(err), "Miss Delight: %s", tostring(err)) end
    elseif Game.map == M_FIN and B.CN then
        local ok, err = pcall(B.CN.tick, dt)
        if not ok then log1("cn " .. tostring(err), "CatNap: %s", tostring(err)) end
    end
end
local function reset()
    Find = {}
    TD.reset(); MD.reset()
    if B.CN then B.CN.reset() end
    if B.FL then B.FL.reset() end
end
local function state_tokens()
    if not enabled() then return "" end
    if Game.map == M_HSH then return TD.token or "" end
    if Game.map == M_SCH then return MD.token or "" end
    -- 1.9.1: dead = our fight can't be the shared one any more. Before, the friends saw it "running" until our respawn
    -- ~20 s later and only then took over (playtest 2026-12-13: died 17:41:20, taken over 17:41:46)
    if Game.map == M_FIN and B.CN then 
        local tok = not Game.dead and B.CN.token or ""
        return tok ~= "" and tok .. B.CN.nb_tok .. B.CN.HA.tok or ""      -- (1.9.1: + the battery table)
    end
    return ""
end
local HOOKS = { tick = tick, unload = reset, restart = reset, state = state_tokens }
for k, f in pairs(HOOKS) do table.insert(P.Handlers[k], f) end
function B.unhook()
    for k, f in pairs(HOOKS) do
        local l = P.Handlers[k]
        for i = #l, 1, -1 do if l[i] == f then table.remove(l, i) end end
    end
end
log("Chapter 3 shared monsters loaded (teddy, Miss Delight%s), boss3=%s", B.CN and ", CatNap observer" or "", tostring(enabled()))
return B
