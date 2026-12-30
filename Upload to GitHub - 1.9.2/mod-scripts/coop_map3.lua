-- PoppyCoop: Chapter 3 map picture without a camera.
--
-- Chapter 3 (UE 5.1) crashes its render thread on every SceneCapture2D picture (tested 2026-11-28/29), so the
-- minimap / big map draw an "explored floor plan" instead:
--   SCAN   Box traces (50 x 50 uu footprint, straight down from 150 above the floor you stand on to 400 below)
--          around you, nearest cells first, a few per map tick (time budget). Each 50 uu cell stores the height
--          it hit, "wall" (the box started inside something) or "nothing" (a drop / outside the level).
--          Friends in the same level are scanned around too, once everything around you is known.
--          Cells belong to a FLOOR (band): the height of the ground you stand on, with the same hysteresis as
--          the camera map (a floor change counts after FLOOR_WAIT s more than FLOOR_STEP higher / lower).
--   DRAW   Every cell is one pixel of a 2048 x 2048 "atlas" render target (north = up, world +Y = right),
--          drawn once with a canvas when it is traced (1 px quads of a small white render target, tinted by
--          the height relative to the floor). Shown picture = a canvas copy of the window around you from
--          the atlas (one textured quad, 15 times a second) - the same pipeline as the CH1/CH2 composite.
--          Canvas drawing into render targets was stress-tested in Chapter 3 (5570 redraws of 150 quads +
--          a copy, 20 per second for 4.6 min: no crash).
-- 1.8.0: BAKED COLOUR MAPS first. Every area has pre-baked top-down pictures (Mods/PoppyCoop/maps3/*.jpg, one per
-- floor "slice", listed in maps3/index.txt with their world placement), loaded with
-- KismetRenderingLibrary:ImportFileAsTexture2D and copied (the window around you) into the shown render target.
-- The floor plan below is only the fallback for a map without pictures (or outside every picture).
-- The grid is kept per map name for the session (respawn / reload / coming back keep the explored floor plan).
-- Render targets are referenced by collapsed images on the mod's widget canvas (else the GC frees them in ~30 s)
-- and are dropped (never touched again) when the world or the widgets change.
-- UE4SS 3.0.1 in Chapter 3: errors in engine calls can't be caught by pcall - every call has its exact
-- parameter count (checked in the game's PDB), and every object is IsValid-checked before use.
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local NOIGN = {}   -- traces: nobody to ignore (never the same table as the result)
local P = _G.PoppyCoop
if not P or P.CHAPTER ~= 3 then return nil end
local Game, log, valid, try = P.Game, P.log, P.valid, P.try

local M = {
    CELL = 50, ATLAS = 2048, SHOW = 1024,
    TOP = 150, DROP = 400, HALF = 22,           -- trace start / end around the floor, box half size
    FLOOR_STEP = 250, FLOOR_WAIT = 1.5,         -- same as the camera map (UI.RADAR)
    BAND = 200,                                 -- a floor within this height of a known one is that one
    TRACE_MS = 0.45, TRACE_MAX = 6,              -- per map tick (<= 30 per second; os.clock is ~1 ms coarse in Wine)
    DRAW_MS = 0.5, DRAW_MAX = 24,
    LOOK_MAX = 1500,                            -- cell lookups per map tick
    SCAN_MAX = 80,                              -- scan radius cap in cells (4000 uu)
    NEAR_R = 3, NEAR_EVERY = 3,                 -- the cells right around you are traced again (doors)
    VOID_R = 10, VOID_EVERY = 6,                -- ...and "nothing" / wall cells a bit further (a floor that streamed
                                                --    in late, a door that was closed when it was traced)
    VOID_MAX = 2,                               -- ...with their own traces per map tick (not TRACE_MAX: REVIEW3 L3);
                                                --    a pass starts again VOID_EVERY s after the last one FINISHED
    DIRTY_MAX = 20000,                          -- queued cell draws at most (no canvas for a while: redraw instead)
    FRIEND_R = 24,
    MAX_CELLS = 300000,                         -- all maps together; the oldest other map is dropped beyond
    SHOW_HZ = 1 / 15,
}
-- the launcher's map options (map_res = picture size, map_hz = pictures per second, read into UI.RADAR by
-- coop_extra); the 0.9 keeps a picture that is due on this frame from waiting for the next one
do
    local R = P.UI and P.UI.RADAR
    if R then
        M.SHOW = R.RT or M.SHOW
        M.SHOW_HZ = (R.CAP_HZ or M.SHOW_HZ) * 0.9
        log("map: quality %d, at most %.0f pictures per second", M.SHOW, 1 / (R.CAP_HZ or 1 / 15))
    end
end
local WALL, VOID = 1e9, -1e9
-- colours per class: 1 wall, 2 high obstacle, 3 low obstacle, 4 floor, 5 lower, 6 far below, 7 nothing
M.COL = {
    { 0.12, 0.12, 0.16 }, { 0.22, 0.22, 0.27 }, { 0.34, 0.34, 0.40 }, { 0.66, 0.68, 0.74 },
    { 0.44, 0.45, 0.50 }, { 0.28, 0.29, 0.33 }, { 0, 0, 0 },
}
local function class_of(z, bz)
    if z == WALL then return 1 end
    if z == VOID then return 7 end
    local d = z - bz
    if d > 110 then return 2 end
    if d > 55 then return 3 end
    if d >= -60 then return 4 end
    if d >= -220 then return 5 end
    return 6
end

M.maps, M.total, M.stat = {}, 0, { traces = 0, draws = 0, tms = 0, dms = 0, frames = 0, fms = 0 }
local KSL, KRL
local C1, C2 = { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }
local ROT0 = ROT(0, 0, 0)
local function ok_obj(o) return o ~= nil and valid(o) end

-- offsets around a cell, nearest first (built once, radius SCAN_MAX); LIM[r] = how many are within r
local OX, OY, LIM
local function offsets()
    if OX then return end
    local R, l = M.SCAN_MAX, {}
    for dx = -R, R do
        for dy = -R, R do
            local d = dx * dx + dy * dy
            if d <= R * R then l[#l + 1] = { d, dx, dy } end
        end
    end
    table.sort(l, function(a, b) return a[1] < b[1] end)
    OX, OY, LIM = {}, {}, {}
    local r = 0
    for i, e in ipairs(l) do
        OX[i], OY[i] = e[2], e[3]
        while e[1] > r * r do LIM[r] = i - 1; r = r + 1 end
    end
    for k = r, R do LIM[k] = #l end
end

-- per map: floors (bands) with their cells rows[ix][iy] = height / WALL / VOID
local function map_data(name)
    local m = M.maps[name]
    if not m then m = { bands = {}, n = 0 }; M.maps[name] = m end
    m.used = os.clock()
    return m
end
local function band_for(m, z, create)
    local best, bd
    for _, b in ipairs(m.bands) do
        local d = math.abs(b.z - z)
        if d <= M.BAND and (not bd or d < bd) then best, bd = b, d end
    end
    if best or not create then return best end
    best = { z = z, rows = {} }
    m.bands[#m.bands + 1] = best
    return best
end
local function trim_memory(keep)
    while M.total > M.MAX_CELLS do
        local old, on
        for name, m in pairs(M.maps) do
            if m ~= keep and (not old or m.used < old.used) then old, on = m, name end
        end
        if not old then return false end
        M.total = M.total - old.n
        M.maps[on] = nil
        log("map: forgot the floor plan of %s (memory cap)", tostring(on))
    end
    return true
end

-- one box trace straight down: height hit, WALL (started inside something) or VOID (nothing)
local function trace(pawn, x, y, fz)
    local hit = POUT()
    local r = KSL:BoxTraceSingle(pawn, { X = x, Y = y, Z = fz + M.TOP }, { X = x, Y = y, Z = fz - M.DROP },
        { X = M.HALF, Y = M.HALF, Z = 5 }, ROT0, 0, false, NOIGN, 0, hit, true, C1, C2, 0)
    if r ~= true then return VOID end
    if (tonumber(hit.Time) or 1) <= 0.0001 then return WALL end
    local ip = hit.ImpactPoint
    return ip and math.floor((tonumber(ip.Z) or 0) + 0.5) or VOID
end

-- render targets + their holders ----------------------------------------------------------------------------
function M.drop()
    -- (the world / widgets went away: never touch these objects again)
    M.atlas, M.show, M.white, M.holders, M.world, M.ax0, M.dirty, M.rb = nil, nil, nil, nil, nil, nil, nil, nil
    M.shown_key, M.bound_small, M.bound_big = nil, nil, nil
    M.img = nil
end
function M.off(why)
    if M.failed then return end
    M.failed = true
    log("map (Chapter 3 floor plan): %s - map picture off", tostring(why))
    M.drop()
end
local function new_rt(world, n, col)
    -- Chapter 3 (UE 5.1): 6 parameters (no bSupportUAVs)
    -- 1.8.9: CreateRenderTarget2D makes the render target INSIDE its world-context object. With the UWorld there,
    -- our widget (it belongs to the game instance and outlives the level, see coop_extra UI.build) kept the old
    -- world alive through the image brush -> "Fatal world leaks detected" on the next level load (user 2026-12-11,
    -- F6 area change). The game instance as context: the render target lives outside every world.
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local gi = ok_obj(gs) and try(function() return gs:GetGameInstance(world) end)
    local rt = KRL:CreateRenderTarget2D(ok_obj(gi) and gi or world, n, n, 2, col, false)
    if not ok_obj(rt) then error("no render target") end
    return rt
end
local function ensure(world)
    if M.failed then return false end
    local UI = P.UI
    if not (UI and UI.canvas and ok_obj(UI.canvas)) then return false end
    local wa = try(function() return world:GetAddress() end)
    if not wa then return false end
    if M.atlas and (M.world ~= wa or M.canvas ~= UI.canvas) then M.drop() end
    if M.atlas then
        if ok_obj(M.atlas) and ok_obj(M.show) and ok_obj(M.white) then return true end
        M.drop()
    end
    if M.next_try and os.clock() < M.next_try then return false end
    M.next_try = os.clock() + 3
    KRL = KRL or StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    KSL = KSL or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not (ok_obj(KRL) and ok_obj(KSL)) then return false end
    local black = { R = 0, G = 0, B = 0, A = 1 }
    local atlas = new_rt(world, M.ATLAS, black)
    local show = new_rt(world, M.SHOW, black)
    local white = new_rt(world, 4, { R = 1, G = 1, B = 1, A = 1 })
    KRL:ClearRenderTarget2D(world, white, { R = 1, G = 1, B = 1, A = 1 })
    KRL:ClearRenderTarget2D(world, atlas, black)
    -- collapsed images keep the atlas and the white texture referenced (the shown one is in the map views)
    -- (the same two images again while the widget canvas is the same: re-created render targets used to add
    -- two more images each time)
    local H = M.himg
    local holders = {}
    for k, rt in ipairs({ atlas, white }) do
        local img = H and H.canvas == UI.canvas and H.imgs[k]
        if not ok_obj(img) then
            img = UI.new("Image")
            UI.place(img, 0, 0, 0, 0, -100, -100)
            UI.vis(img, false)
        end
        img:SetBrushResourceObject(rt)
        holders[#holders + 1] = img
    end
    M.himg = { canvas = UI.canvas, imgs = holders }
    M.atlas, M.show, M.white, M.holders, M.world, M.canvas = atlas, show, white, holders, wa, UI.canvas
    M.ax0, M.dirty, M.rb, M.shown_key = nil, {}, nil, nil
    log("map (Chapter 3 floor plan): render targets ready")
    return true
end

M.cv_out = { {}, {}, {} }
-- canvas on a render target. UE4SS 3.0.1 writes the out parameters shifted: Canvas AND Size land in the 1st
-- table, the Context in the 2nd, nothing in the 3rd (checked in Chapter 3). Three DIFFERENT tables: the old
-- "cv, {}, cv" (one table twice) failed now and then with "Ref was not table" - an error pcall can't catch.
-- End gets an empty context (a table with the RenderTarget object can't be passed back): it flushes the
-- canvas, as before.
local function canvas_begin(world, rt)
    local o = M.cv_out                                       -- (ch3 12-24: always the same three, emptied: UE4SS keeps every out table for ever)
    for i = 1, 3 do for k in pairs(o[i]) do o[i][k] = nil end end
    KRL:BeginDrawCanvasToRenderTarget(world, rt, o[1], o[2], o[3])
    return o[1].Canvas
end
local function canvas_end(world)
    KRL:EndDrawCanvasToRenderTarget(world, POUT())
end

-- atlas placement / rebuild ------------------------------------------------------------------------------
-- pixel (u, v) of cell (ix, iy): u = iy - ay0, v = ax0 + ATLAS - 1 - ix (north = world +X = up)
local function recenter(ix, iy)
    M.ax0, M.ay0 = ix - M.ATLAS // 2, iy - M.ATLAS // 2
    KRL:ClearRenderTarget2D(M.wobj, M.atlas, { R = 0, G = 0, B = 0, A = 1 })
    M.dirty = {}
    -- redraw the known cells of this floor, rows nearest to you first (spread over the next ticks)
    local rows = {}
    local b = M.band
    if b then
        for rx in pairs(b.rows) do
            if rx >= M.ax0 and rx < M.ax0 + M.ATLAS then rows[#rows + 1] = rx end
        end
        table.sort(rows, function(a, c) return math.abs(a - ix) < math.abs(c - ix) end)
    end
    M.rb = { rows = rows, i = 0, runs = {}, j = 1, band = b }
    M.shown_key = nil
end
local function row_runs(b, rx)
    local row = b.rows[rx]
    if not row then return {} end
    local ys = {}
    for iy in pairs(row) do
        if iy >= M.ay0 and iy < M.ay0 + M.ATLAS then ys[#ys + 1] = iy end
    end
    table.sort(ys)
    local runs, cur = {}, nil
    for _, iy in ipairs(ys) do
        local c = class_of(row[iy], b.z)
        if c ~= 7 then
            if cur and cur.c == c and cur.y1 == iy - 1 then cur.y1 = iy
            else cur = { x = rx, y0 = iy, y1 = iy, c = c }; runs[#runs + 1] = cur end
        end
    end
    return runs
end
-- canvas pass on the atlas: queued single cells, then the rebuild rows; time budget
local function draw_atlas(world)
    local dq, rb = M.dirty, M.rb
    if #dq == 0 and not rb then return end
    local canvas = canvas_begin(world, M.atlas)
    if canvas and canvas:IsValid() then
        local t0, n = os.clock(), 0
        local W, A, ax0, ay0, b = M.white, M.ATLAS, M.ax0, M.ay0, M.band
        local uv0, uv1, piv = { X = 0, Y = 0 }, { X = 1, Y = 1 }, { X = 0, Y = 0 }
        local function quad(rx, y0, y1, c)
            local col = M.COL[c]
            canvas:K2_DrawTexture(W, { X = y0 - ay0, Y = ax0 + A - 1 - rx }, { X = y1 - y0 + 1, Y = 1 }, uv0, uv1,
                { R = col[1], G = col[2], B = col[3], A = 1 }, 0, 0, piv)
            n = n + 1
        end
        -- single cells first (what you just explored), then the rebuild
        local k = 1
        while k <= #dq and n < M.DRAW_MAX and (os.clock() - t0) * 1000 < M.DRAW_MS do
            local e = dq[k]
            if b and e[3] == b and e[1] >= ax0 and e[1] < ax0 + A and e[2] >= ay0 and e[2] < ay0 + A then
                local z = b.rows[e[1]] and b.rows[e[1]][e[2]]
                if z then quad(e[1], e[2], e[2], class_of(z, b.z)) end
            end
            k = k + 1
        end
        if k > 1 then
            local rest = {}
            for i = k, #dq do rest[#rest + 1] = dq[i] end
            M.dirty = rest
        end
        while rb and n < M.DRAW_MAX and (os.clock() - t0) * 1000 < M.DRAW_MS do
            if rb.band ~= b then M.rb = nil; rb = nil; break end
            local r = rb.runs[rb.j]
            if r then
                quad(r.x, r.y0, r.y1, r.c); rb.j = rb.j + 1
            else
                rb.i = rb.i + 1
                local rx = rb.rows[rb.i]
                if not rx then M.rb = nil; rb = nil; break end
                rb.runs, rb.j = row_runs(b, rx), 1
            end
        end
        local st = M.stat
        st.draws, st.dms = st.draws + n, st.dms + (os.clock() - t0) * 1000
        M.drawn = n > 0 or M.drawn
    end
    canvas_end(world)
end

-- floor you stand on (with hysteresis) -> the band shown ---------------------------------------------------
local function update_floor(pawn, me, m, t)
    if not M.fz_at or t - M.fz_at > 0.25 then
        M.fz_at = t
        local falling = try(function()
            local cm = pawn.CharacterMovement
            return cm and cm:IsValid() and cm:IsFalling()
        end)
        M.falling = falling == true
        if not falling then
            local hit = POUT()
            local r = KSL:LineTraceSingle(pawn, { X = me.X, Y = me.Y, Z = me.Z }, { X = me.X, Y = me.Y, Z = me.Z - 300 },
                0, false, NOIGN, 0, hit, true, C1, C2, 0)
            if r == true and hit.ImpactPoint then M.ground = tonumber(hit.ImpactPoint.Z) end
        end
    end
    local g = M.ground or (me.Z - 90)
    local fz = M.fz
    if not fz or math.abs(g - fz) > 3000 or M.fz_map ~= m then
        fz = g; M.fz_new = nil                                -- teleport / level change
    elseif math.abs(g - fz) > M.FLOOR_STEP then
        local nw = M.fz_new
        if not nw or math.abs(nw.z - g) > 60 then M.fz_new = { z = g, t = t }
        elseif t - nw.t > M.FLOOR_WAIT then fz = g; M.fz_new = nil end
    else
        M.fz_new = nil
    end
    M.fz, M.fz_map = fz, m
    local b = band_for(m, fz, true)
    if b ~= M.band then
        M.band = b
        M.ax0 = nil                                           -- new floor: redraw the atlas from its cells
        M.cur, M.anchor = nil, nil
    end
    return g
end

-- scanning -------------------------------------------------------------------------------------------------
local function store(m, b, ix, iy, z)
    local row = b.rows[ix]
    if not row then row = {}; b.rows[ix] = row end
    local old = row[iy]
    if old == nil then
        if M.total >= M.MAX_CELLS and not trim_memory(m) then return end
        m.n, M.total = m.n + 1, M.total + 1
    end
    row[iy] = z
    if b == M.band and (old == nil or class_of(old, b.z) ~= class_of(z, b.z)) then
        if #M.dirty >= M.DIRTY_MAX then M.dirty, M.ax0 = {}, nil      -- too many queued: rebuild the atlas instead
        else M.dirty[#M.dirty + 1] = { ix, iy, b } end
    end
end
local function scan(pawn, me, ground, m, radius, t)
    local b, CELL = M.band, M.CELL
    local t0, n, looks = os.clock(), 0, 0
    local px, py = math.floor(me.X / CELL), math.floor(me.Y / CELL)
    local function budget() return n < M.TRACE_MAX and (os.clock() - t0) * 1000 < M.TRACE_MS end
    -- 1) the cells right around you again every NEAR_EVERY s (doors that opened / closed)
    if not M.near_at or t - M.near_at > M.NEAR_EVERY then
        M.near_at, M.near_i = t, 1
    end
    while M.near_i and budget() do
        local i = M.near_i
        if i > LIM[M.NEAR_R] then M.near_i = nil; break end
        local ix, iy = px + OX[i], py + OY[i]
        store(m, b, ix, iy, trace(pawn, (ix + 0.5) * CELL, (iy + 0.5) * CELL, ground))
        n = n + 1
        M.near_i = i + 1
    end
    -- 1b) "nothing" / wall cells a bit further (only those: known floor stays). Own small trace budget (VOID_MAX
    --     per tick, the time budget is shared) so it never eats the unknown-cell scan below; a new pass starts only
    --     VOID_EVERY s after the previous one finished (no restart in the middle of a pass)
    if not M.void_i and (not M.void_at or t - M.void_at > M.VOID_EVERY) then M.void_i = 1 end
    local nv = 0
    while M.void_i and nv < M.VOID_MAX and (os.clock() - t0) * 1000 < M.TRACE_MS and looks < M.LOOK_MAX do
        local i = M.void_i
        if i > LIM[M.VOID_R] then M.void_i, M.void_at = nil, t; break end
        local ix, iy = px + OX[i], py + OY[i]
        local row = b.rows[ix]
        local z = row and row[iy]
        looks = looks + 1
        if (z == VOID or z == WALL) and i > LIM[M.NEAR_R] then
            store(m, b, ix, iy, trace(pawn, (ix + 0.5) * CELL, (iy + 0.5) * CELL, ground))
            nv = nv + 1
        end
        M.void_i = i + 1
    end
    -- 2) unknown cells, nearest first; the cursor starts again when you moved more than 4 cells away
    local an = M.anchor
    if not an or math.abs(an[1] - px) > 4 or math.abs(an[2] - py) > 4 or an[3] ~= b then
        an = { px, py, b }; M.anchor, M.cur = an, 1
    end
    local lim = LIM[math.min(M.SCAN_MAX, radius)]
    local i = M.cur or 1
    while i <= lim and budget() and looks < M.LOOK_MAX do
        local ix, iy = an[1] + OX[i], an[2] + OY[i]
        local row = b.rows[ix]
        looks = looks + 1
        if not (row and row[iy] ~= nil) then
            store(m, b, ix, iy, trace(pawn, (ix + 0.5) * CELL, (iy + 0.5) * CELL, ground))
            n = n + 1
        end
        i = i + 1
    end
    M.cur = i
    -- 3) everything around you known: around friends in this level (their floor, their band)
    if i > lim and budget() then
        local list = {}
        for id, pl in pairs(P.Net and P.Net.players or {}) do
            local st = pl.ps
            if id < 900 and st and st.x and st.z and st.map == Game.map then list[#list + 1] = st end
        end
        if #list > 0 then
            M.fr_k = (M.fr_k or 0) % #list + 1
            local st = list[M.fr_k]
            local fz = st.z - 88
            local fb = band_for(m, fz, true)
            local fx, fy = math.floor(st.x / CELL), math.floor(st.y / CELL)
            local fc = M.fcur or {}
            M.fcur = fc
            local key = M.fr_k
            local c = fc[key]
            if not c or math.abs(c.x - fx) > 4 or math.abs(c.y - fy) > 4 or c.b ~= fb then
                c = { x = fx, y = fy, b = fb, i = 1 }; fc[key] = c
            end
            local fl = LIM[M.FRIEND_R]
            while c.i <= fl and budget() and looks < M.LOOK_MAX do
                local ix, iy = c.x + OX[c.i], c.y + OY[c.i]
                local row = fb.rows[ix]
                looks = looks + 1
                if not (row and row[iy] ~= nil) then
                    store(m, fb, ix, iy, trace(pawn, (ix + 0.5) * CELL, (iy + 0.5) * CELL, fz))
                    n = n + 1
                end
                c.i = c.i + 1
            end
        end
    end
    local s = M.stat
    s.traces, s.tms = s.traces + n + nv, s.tms + (os.clock() - t0) * 1000
end

-- the shown picture: the window around you copied out of the atlas -----------------------------------------
local function compose(world, me, half, t)
    local CELL, A = M.CELL, M.ATLAS
    local uc = me.Y / CELL - M.ay0
    local vc = M.ax0 + A - me.X / CELL
    local h = half / CELL
    local key = ("%.1f %.1f %.1f"):format(uc, vc, h)
    if key == M.shown_key and not M.drawn then return end
    if M.show_at and t - M.show_at < M.SHOW_HZ then return end
    M.show_at, M.shown_key, M.drawn = t, key, false
    local canvas = canvas_begin(world, M.show)
    if canvas and canvas:IsValid() then
        local N = M.SHOW
        canvas:K2_DrawTexture(M.atlas, { X = 0, Y = 0 }, { X = N, Y = N }, { X = (uc - h) / A, Y = (vc - h) / A },
            { X = 2 * h / A, Y = 2 * h / A }, { R = 1, G = 1, B = 1, A = 1 }, 0, 0, { X = 0, Y = 0 })
    end
    canvas_end(world)
end
local function bind(v, op)
    if not v or v.m3_rt == M.show then return end
    v.m3_rt = M.show
    for _, img in ipairs(v.imgs or {}) do img:SetBrushResourceObject(M.show) end
    if v.pic then v.pic:SetRenderOpacity(op) end
end


-- baked colour maps ---------------------------------------------------------------------------------------------
-- maps3/index.txt: "<map> <file> <xtop> <yleft> <upp> <w> <h> <zlo> <zhi>" per slice (# = comment). Picture
-- pixel (u, v) = ((Y - yleft) / upp, (xtop - X) / upp): north (world +X) up, world +Y right, like the map views.
-- A slice is shown while your feet are between zlo and zhi (HYST more to leave it: stairs don't flicker).
M.IMG = { HYST = 120, BG = { R = 0.003, G = 0.003, B = 0.004, A = 1 }, FEET = 90 }   -- (linear colour: 0.035 showed as grey)
local function index_load()
    if M.index then return M.index end
    M.index = {}
    local f = io.open(P.MOD_DIR .. "\\maps3\\index.txt", "r")
    if not f then log("map: no baked Chapter 3 maps (maps3\\index.txt missing) - floor plan only"); return M.index end
    local n = 0
    for ln in f:lines() do
        local mp, file, xt, yl, upp, w, h, zlo, zhi = ln:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
        if mp and not mp:find("^#") and tonumber(upp) and tonumber(w) and tonumber(h) then
            local l = M.index[mp] or {}
            M.index[mp] = l
            l[#l + 1] = { file = file, xt = tonumber(xt), yl = tonumber(yl), upp = tonumber(upp), w = tonumber(w),
                h = tonumber(h), zlo = tonumber(zlo) or -1e9, zhi = tonumber(zhi) or 1e9 }
            n = n + 1
        end
    end
    f:close()
    log("map: %d baked Chapter 3 map pictures listed", n)
    return M.index
end
-- the slice for your height (keeps the current one within HYST)
local function pick_slice(list, z, cur)
    if cur then
        for _, s in ipairs(list) do
            if s == cur and z >= s.zlo - M.IMG.HYST and z < s.zhi + M.IMG.HYST then return s end
        end
    end
    local best, bd
    for _, s in ipairs(list) do
        if z >= s.zlo and z < s.zhi then return s end
        local d = z < s.zlo and s.zlo - z or z - s.zhi
        if not bd or d < bd then best, bd = s, d end
    end
    return best
end
-- quality levels of the colour picture (launcher map_res 512 / 1024 / 2048 = Low / Medium / High): pixels of
-- the copied window for the minimap and the big map. High = the full detail of the baked pictures (6-7 units
-- per pixel: about 400 of their pixels across the minimap, 1100 across the big map)
M.IMG.SIZE = { [512] = { small = 128, big = 320 }, [1024] = { small = 256, big = 640 },
    [2048] = { small = 512, big = 1152 } }
-- keep an engine object alive with a collapsed image (else the GC frees it); slots are reused per canvas
local function hold(I, obj)
    local UI = P.UI
    local h = M.hold_imgs and M.hold_imgs.canvas == UI.canvas and M.hold_imgs.list or {}
    M.hold_imgs = { canvas = UI.canvas, list = h }
    local k = #I.holders + 1
    local img = h[k]
    if not ok_obj(img) then
        img = UI.new("Image")
        UI.place(img, 0, 0, 0, 0, -100, -100)
        UI.vis(img, false)
        h[k] = img
    end
    img:SetBrushResourceObject(obj)
    I.holders[k] = img
end
-- the render target + texture holders for this world / widget canvas (dropped with M.drop like the floor plan's)
local function img_ensure(world)
    local UI = P.UI
    if not (UI and UI.canvas and ok_obj(UI.canvas)) then return nil end
    local wa = try(function() return world:GetAddress() end)
    if not wa then return nil end
    local I = M.img
    if I and (I.world ~= wa or I.canvas ~= UI.canvas) then M.img, I = nil, nil end
    if I then return I end
    if M.img_next and os.clock() < M.img_next then return nil end
    M.img_next = os.clock() + 3
    KRL = KRL or StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    if not ok_obj(KRL) then return nil end
    I = { world = wa, canvas = UI.canvas, show = {}, size = {}, key = {}, tex = {}, holders = {} }
    M.img = I
    return I
end
-- a slice's texture (imported once per world; a collapsed image holds it, else the GC frees it)
local function img_tex(world, I, s)
    local t = I.tex[s.file]
    if t ~= nil then return t or nil end
    local t0 = os.clock()
    local tex = KRL:ImportFileAsTexture2D(world, P.MOD_DIR .. "\\maps3\\" .. s.file)
    if not ok_obj(tex) then
        I.tex[s.file] = false
        log("map: baked picture %s could not be loaded", s.file)
        return nil
    end
    hold(I, tex)
    I.tex[s.file] = tex
    log("map: baked picture %s loaded (%.0f ms)", s.file, (os.clock() - t0) * 1000)
    return tex
end
-- copy the window around you out of the slice picture; false = no picture here (use the floor plan)
local function img_frame(world, me, half, v, big, op, t)
    local list = index_load()[tostring(Game.map)]
    if not list then return false end
    local I = img_ensure(world)
    if not I then return false end
    local s = pick_slice(list, me.Z - M.IMG.FEET, M.slice)
    M.slice = s
    local tex = s and img_tex(world, I, s)
    if not tex then return false end
    local mode = big and "big" or "small"
    local show, N = I.show[mode], I.size[mode]
    if not ok_obj(show) then
        N = (M.IMG.SIZE[M.SHOW] or M.IMG.SIZE[1024])[mode]
        show = new_rt(world, N, M.IMG.BG)
        hold(I, show)
        I.show[mode], I.size[mode], I.key[mode] = show, N, nil
        log("map: %s map picture %d px", mode, N)
    end
    local upp, w, h = s.upp, s.w, s.h
    local u0 = (me.Y - half - s.yl) / upp
    local v0 = (s.xt - me.X - half) / upp
    local span = 2 * half / upp
    local key = ("%s %.1f %.1f %.1f"):format(s.file, u0, v0, span)
    if key ~= I.key[mode] and not (I.at and t - I.at < M.SHOW_HZ) then
        I.key[mode], I.at = key, t
        local cu0, cv0 = math.max(0, u0), math.max(0, v0)
        local cu1, cv1 = math.min(w, u0 + span), math.min(h, v0 + span)
        KRL:ClearRenderTarget2D(world, show, M.IMG.BG)
        if cu1 > cu0 and cv1 > cv0 then
            local canvas = canvas_begin(world, show)
            if canvas and canvas:IsValid() then
                canvas:K2_DrawTexture(tex, { X = (cu0 - u0) / span * N, Y = (cv0 - v0) / span * N },
                    { X = (cu1 - cu0) / span * N, Y = (cv1 - cv0) / span * N }, { X = cu0 / w, Y = cv0 / h },
                    { X = (cu1 - cu0) / w, Y = (cv1 - cv0) / h }, { R = 1, G = 1, B = 1, A = 1 }, 0, 0, { X = 0, Y = 0 })
            end
            canvas_end(world)
        end
    end
    if v and v.m3_rt ~= show then
        v.m3_rt = show
        for _, img in ipairs(v.imgs or {}) do img:SetBrushResourceObject(show) end
        if v.pic then v.pic:SetRenderOpacity(op) end
    end
    return true
end

-- called from the map tick (coop_extra UI.radar_tick, 30 per second while a map is shown)
-- me = your position, range = world units from the centre to the view's R, v = the view, big = big map
function M.frame(me, range, v, big, t, op)
    if M.failed or Game.loading or (P.Quiet and P.Quiet.load) then return end
    -- only in the playable levels (MP_*_Main); the main menu has a plain DefaultPawn and nothing to map
    if not tostring(Game.map):find("^MP_") then return end
    local pawn = Game.pawn
    if not ok_obj(pawn) then return end
    local world = try(function() return pawn:GetWorld() end)
    if not ok_obj(world) then return end
    M.busy = true
    local f0 = os.clock()
    -- 1.8.0: the baked colour picture of this area (the floor plan only where there is none)
    local half0 = range * (v.R + (big and 0 or 10)) / v.R
    if img_frame(world, me, half0, v, big, op, t) then
        local s = M.stat
        s.frames, s.fms, s.img = s.frames + 1, s.fms + (os.clock() - f0) * 1000, (s.img or 0) + 1
        M.busy = false
        return
    end
    offsets()
    if not ensure(world) then M.busy = false; return end
    M.wobj = world
    local m = map_data(tostring(Game.map))
    local ground = update_floor(pawn, me, m, t)
    -- the picture covers the whole frame: small map frame = 2 (R + 10) px, big = 2 R px
    local half = range * (v.R + (big and 0 or 10)) / v.R
    local CELL = M.CELL
    local px, py = math.floor(me.X / CELL), math.floor(me.Y / CELL)
    if not M.ax0 or math.abs(px - (M.ax0 + M.ATLAS // 2)) + half / CELL > M.ATLAS // 2 - 8
        or math.abs(py - (M.ay0 + M.ATLAS // 2)) + half / CELL > M.ATLAS // 2 - 8 then
        recenter(px, py)
    end
    local radius = math.ceil(half * 1.2 / CELL)
    -- (not while falling / jumping: the floor height is the one before the fall, cells would land in the wrong
    -- band or read as "nothing")
    if not (P.quiet and P.quiet()) and not M.falling then scan(pawn, me, ground, m, radius, t) end
    draw_atlas(world)
    compose(world, me, half, t)
    bind(v, op)
    local s = M.stat
    s.frames, s.fms = s.frames + 1, s.fms + (os.clock() - f0) * 1000
    M.busy = false
end

-- dev / status: "explored cells, traces, ms per tick" (reset = start counting again)
function M.info(reset)
    local s = M.stat
    local f = math.max(1, s.frames)
    if (s.img or 0) > 0 then
        local r = ("baked picture %s, %d ticks, %.3f ms per tick"):format(M.slice and M.slice.file or "-", s.img, s.fms / f)
        if reset then M.stat = { traces = 0, draws = 0, tms = 0, dms = 0, frames = 0, fms = 0 }; r = r .. " (reset)" end
        return r
    end
    return ("cells %d (map %s, %d floors) traces %d draws %d | per tick: %.3f ms (trace %.3f, draw %.3f)"):format(
        M.total, tostring(Game.map), M.maps[tostring(Game.map)] and #M.maps[tostring(Game.map)].bands or 0,
        s.traces, s.draws, s.fms / f, s.tms / f, s.dms / f) .. (reset and (function()
            M.stat = { traces = 0, draws = 0, tms = 0, dms = 0, frames = 0, fms = 0 }; return " (reset)" end)() or "")
end
P.Map3 = M
return M
