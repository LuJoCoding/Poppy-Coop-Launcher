-- PoppyCoop: the friends' figure in Chapter 3 (Deep Sleep).
--
-- Chapter 2 shows friends as the game's own "TrainingDummy" (a toy-plastic mannequin in the player's colour with
-- the GrabPack: backpack, a launcher on each forearm, the real hands upright in front of them). Chapter 3 ships no
-- humanoid rig at all (only monsters and the first-person arms), so this builds the same look from what every
-- chapter has loaded: the engine's sphere / cylinder / cube (/Engine/BasicShapes, painted with the player colour
-- through BasicShapeMaterial's "Color"), the GrabPack launcher mesh of the player's own pawn (SM_GrabPack_Classic,
-- "Left Gun Mesh"), and the player's own GrabPack hand meshes (SK_LeftHand / SK_RightHand) at a real hand size.
--
--   * rounded body: capsule limbs (cylinders with sphere joints), a rounded torso (elliptic cylinder + domed chest),
--     round head; CH2 proportions (177 cm, shoulders 46 cm, hands ~19 cm).
--   * every engine call from Lua costs ~55 us (argument marshalling), so rigid groups hang on invisible root actors
--     and only the roots are moved: the trunk (pelvis .. head + backpack, 11 parts), each forearm (elbow, forearm,
--     launcher), each shin (knee, shin). Legs and arms are posed with two-bone IK (walk / run cycle, crouch, jump
--     tuck, lying prone when dead): 13 engine calls per moving figure and frame, none when nothing moved (pose key).
--   * arms hold the GrabPack like the Chapter 2 dummy: upper arms down, forearms forward, following the look pitch.
--   * launched hands fly out to the position the friend's game sends ("L=x,y,z" / "R=x,y,z" state tokens, written
--     by this file from the local WiredHand actors) on a thin cable, palm first, and come back.
--
-- UE 5.1 + UE4SS 3.0.1: pcall does NOT catch UE4SS's own errors (wrong argument count / type, method on a null
-- object end the whole Lua callback), so every engine call has its exact parameter count (game PDB) and every object
-- is IsValid-checked. No animation calls (the mod's tick runs inside an actor tick in Chapter 3), no asset loads.
-- Tunables (P.Fig3.T, dev exec) apply to figures spawned afterwards (hand: also live).
_G.POUT = _G.POUT or (function() local t = {} return function() for k in pairs(t) do t[k] = nil end return t end end)()   -- out table for engine calls: UE4SS keeps every table it is given (2.9 KB each, for ever) - always the same one
local P = _G.PoppyCoop
if not P or P.CHAPTER ~= 3 then return nil end
local Game, log, valid, try = P.Game, P.log, P.valid, P.try
local UEHelpers = require("UEHelpers")
local Cfg = P.Config or {}

local F = { on = Cfg.ch3_figure ~= false and Cfg.ch3_figure ~= "false" }
P.Fig3 = F

local T = {
    hand = 0.32,        -- GrabPack hand mesh scale: ~19 cm wrist to finger tip (first person uses 0.1 at the camera)
    gun = 0.65,         -- launcher mesh scale (SM_GrabPack_Classic is 39 cm long at 1.0)
    gun_at = 0.75,      -- launcher centre along the forearm (0 elbow .. 1 wrist)
    gun_up = 1.5,       -- launcher centre above the forearm axis (cm)
    wrist = 5,          -- hand wrist in front of the forearm end (cm)
    cable = 2.2,        -- launch cable thickness (cm)
    uarm = 38,          -- upper arm forward from straight down (degrees): elbows at chest height like the CH2 dummy
}
F.T = T

local A = {
    sphere = "/Engine/BasicShapes/Sphere.Sphere", cyl = "/Engine/BasicShapes/Cylinder.Cylinder",
    cube = "/Engine/BasicShapes/Cube.Cube", mat = "/Engine/BasicShapes/BasicShapeMaterial.BasicShapeMaterial",
    gun = "/Game/World/Geometry/Characters/PlayerCharacter/SM_GrabPack_Classic.SM_GrabPack_Classic",
    sma = "/Script/Engine.StaticMeshActor", ska = "/Script/Engine.SkeletalMeshActor",
    -- (final test 2026-11-29) BasicShapes/Sphere is NOT always loaded: after an area change (GPZ, Dome) it was gone
    -- and every ball part (head, pelvis, chest, joints, feet) spawned without a mesh. The engine's own sphere
    -- (radius 160 instead of 50) is always loaded: used instead, scaled by SPH2 (no LoadAsset: crashes in CH3)
    sphere2 = "/Engine/EngineMeshes/Sphere.Sphere",
}
local SPH2 = 320                                -- cm per scale unit of the EngineMeshes sphere (BasicShapes: 100)
local COL = { pack = { 0.045, 0.045, 0.05 }, tank = { 0.62, 0.035, 0.03 }, band = { 1.0, 0.70, 0.04 },
              hose = { 0.025, 0.025, 0.028 }, cable = { 0.02, 0.02, 0.02 }, gun = { 1.0, 0.72, 0.05 },
              mask = { 0.07, 0.07, 0.075 }, lens = { 0.30, 0.42, 0.48 } }

local HIP = -2                                  -- hip pivot height (capsule frame: floor = -88)
local LEG, UARM, FARM = 39, 27, 25              -- thigh = shin; upper arm; forearm (cm)
-- the trunk: { name, shape, size x y z, centre x y z (standing, capsule frame), lying along y?, colour key }
local TRUNK = {
    { "pelvis", "s", 22, 33, 21, 0, 0, 4 },
    { "waist", "c", 20, 27, 18, 0, 0, 17 },
    { "torso", "c", 24, 37, 28, 0, 0, 33 },
    { "chest", "s", 25, 41, 21, 0, 0, 46 },
    { "shoulderL", "s", 14, 14, 14, 0, -21, 46 },
    { "shoulderR", "s", 14, 14, 14, 0, 21, 46 },
    { "neck", "c", 9.5, 9.5, 12, 0, 0, 58 },
    { "head", "s", 26, 26, 27, 0, 0, 76 },
    { "plate", "b", 6, 27, 31, -14, 0, 33, false, "pack" },
    { "tank", "c", 16, 16, 34, -22, 0, 39, true, "tank" },
    { "band", "c", 17.6, 17.6, 9, -22, 0, 39, true, "band" },
    -- 1.8.8: the gas mask (hidden until the friend wears theirs: " GM=1"); "x" = cylinder lying along x (forward)
    { "maskface", "s", 10, 22, 22, 10, 0, 73, nil, "mask" },
    { "masklensL", "c", 8, 8, 3, 14.5, -5.5, 79, "x", "lens" },
    { "masklensR", "c", 8, 8, 3, 14.5, 5.5, 79, "x", "lens" },
    { "maskfilter", "c", 9, 9, 8, 17, 0, 67, "x", "mask" },
    { "maskstrap", "c", 27.5, 27.5, 3, 0, 0, 79, nil, "mask" },
}
F.MASK = { "maskface", "masklensL", "masklensR", "maskfilter", "maskstrap" }
-- single parts posed one by one: { name, shape, size x, y (cylinders: length from the pose), colour key, no shadow }
local LIMBS = {
    { "thighL", "c", 14, 14 }, { "thighR", "c", 14, 14 }, { "footL", "s", 25, 12, 10 }, { "footR", "s", 25, 12, 10 },
    { "cableL", "c", T.cable, T.cable, "cable", true }, { "cableR", "c", T.cable, T.cable, "cable", true },
}
-- rigid groups on a root at the joint: { name, shape, size x y z, position x y z in the root's frame, rotator p y r }
--   forearm root: at the elbow, X along the forearm, Z = "up" across it;  shin root: at the knee, Z up the shin
--   arm root: at the shoulder; the whole arm (upper arm, elbow, forearm, launcher; the hand while it rests) in the
--   Chapter 2 holding pose, turned up / down with the look pitch
local ARM_OUT = 6                               -- elbow / forearm this much further out than the shoulder (cm)
local function arm_elbow()                      -- elbow in the arm root's frame (x forward, z up), right side
    local th = math.rad(T.uarm)
    return UARM * math.sin(th), -UARM * math.cos(th)
end
local function arm_group(side)
    local sg = side == "R" and 1 or -1
    local ex, ez = arm_elbow()
    return {
        { "uarm" .. side, "c", 10.5, 10.5, UARM, ex / 2, ARM_OUT * sg / 2, ez / 2, math.deg(math.atan(-ex, ez)), 0, 0 },
        { "elbow" .. side, "s", 11.5, 11.5, 11.5, ex, ARM_OUT * sg, ez, 0, 0, 0 },
        { "farm" .. side, "c", 9.5, 9.5, FARM, ex + FARM / 2, ARM_OUT * sg, ez, -90, 0, 0 },
    }
end
local SHIN = { { "knee", "s", 13.5, 13.5, 13.5, 0, 0, 0, 0, 0, 0 }, { "shin", "c", 12, 12, LEG, 0, 0, -LEG / 2, 0, 0, 0 } }

local function obj(path)
    local o = StaticFindObject(path)
    if o and o:IsValid() then return o end
    return nil
end
local function fullpath(o)
    local n = try(function() return o:GetFullName() end)
    return n and n:match("^%S+ (.+)$")
end

-- everything needed is loaded (engine shapes always are; checked at most twice a second)
F.ready_at = -10
function F.ready()
    if not F.on then return false end
    if F.ok then return true end
    local t = P.game_time()
    if t - F.ready_at < 0.5 then return false end
    F.ready_at = t
    F.ok = (obj(A.sphere) or obj(A.sphere2)) ~= nil and obj(A.cyl) ~= nil and obj(A.cube) ~= nil and obj(A.mat) ~= nil and obj(A.sma) ~= nil
    return F.ok
end

local function tint(comp, rgb)
    local base = obj(A.mat)
    if not base then return end
    local mid = comp:CreateDynamicMaterialInstance(0, base, FName("None"))
    if mid and mid:IsValid() then
        mid:SetVectorParameterValue(FName("Color"), { R = rgb[1], G = rgb[2], B = rgb[3], A = 1.0 })
    end
end

F.CABLE_EXTRA = 5      -- extra cable pieces per hand (a cable with up to 5 corners)
-- 1.8.8: a friend carrying a battery (" LB=1" on that hand). Their hand is then back at their GrabPack (measured live:
-- hand actor ~25 cm in front of the pawn) and the battery hangs in front of their CAMERA at 0.3 scale (first-person
-- trick) - drawn at full size there in our world it went right through the figure's head and chest (C1). So the
-- figure holds it like a person: hand resting on the launcher, forearm level, the battery's near face at the palm.
-- SM_Battery: actor origin at its top, 36 x 36 x 76 cm below it (bounds measured live).
F.CARRY = {
    near = 95,      -- the carrying hand counts as "back at the GrabPack" this close to the friend's pawn (cm)
    elev = 0,       -- forearm angle while carrying (degrees, level)
    fwd = 21,       -- battery centre this far in front of the hand's wrist (half its depth + the palm)
    up = 43,        -- battery top (= actor origin) this far above the wrist: its middle (-35) at the palm (1.9.1, user; was 17)
    blue_up = 61, blue_fwd = 26,    -- the blue one is bigger: 53 x 53 x 113 cm, middle 53.5 below its origin (measured)
    other_fwd = 22, -- other carryables (cubes, plugs, ...): their origin in front of the hand
    match = 220,    -- a BT battery belongs to the figure whose sent position is this close (cm)
}
F.BEAM_RGB = { 0.05, 0.75, 1.0 }   -- 1.8.7: a cable carrying power (bright cyan, like the game's beam)
function F.ckey(h)
    local c = h and h.corners
    if not c or #c == 0 then return "" end
    local t = {}
    for _, v in ipairs(c) do t[#t + 1] = ("%d,%d,%d"):format(v[1], v[2], v[3]) end
    return "|" .. table.concat(t, ";")
end
local function spawn_sm(world, mesh, x, y, z, rgb, noshadow)
    local cls = obj(A.sma)
    if not cls then return nil end
    local a = world:SpawnActor(cls, { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 })
    if not (a and a:IsValid()) then return nil end
    a:SetActorEnableCollision(false)
    local c = a.StaticMeshComponent
    if not (c and c:IsValid()) then a:K2_DestroyActor(); return nil end
    c:SetMobility(2)
    if mesh then c:SetStaticMesh(mesh) end
    c:SetCollisionEnabled(0)
    c:SetCastShadow(not noshadow)
    if rgb then tint(c, rgb) end
    return a
end

local function add(p, name, a)
    if not a then return end
    local i = #p.parts + 1
    p.parts[i] = a
    p.paths[i] = fullpath(a)
    p.f3.idx[name] = i
end
-- last position / rotation set on each figure part (weak keys: a freed part's wrapper goes away with it)
local PlacedAt = setmetatable({}, { __mode = "k" })
local Figs = setmetatable({}, { __mode = "k" })    -- 1.8.8: our friends' figures (hand look, F.look_tick)
F.Figs = Figs
local function get(p, name)
    local i = p.f3.idx[name]
    local a = i and p.parts[i]
    if a and a:IsValid() then return a end
    return nil
end
function F.cable_look(p, side, beam)
    local rgb = beam and F.BEAM_RGB or nil
    for i = 0, F.CABLE_EXTRA do
        local sa = get(p, i == 0 and ("cable" .. side) or ("cable" .. side .. i))
        if sa then pcall(function()
            local comp = sa.StaticMeshComponent
            local m = comp and comp:IsValid() and comp:GetMaterial(0)
            if not (m and m:IsValid()) then return end
            local c = rgb or COL.cable
            if m:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then
                m:SetVectorParameterValue(FName("Color"), { R = c[1], G = c[2], B = c[3], A = 1.0 })
            else
                tint(comp, c)
            end
        end) end
    end
end

-- the local player's GrabPack hands (mesh + the materials its components really use): the friend gets the same
local function hand_source()
    local pawn = Game.pawn
    if not valid(pawn) then return nil end
    local src = {}
    for side, n in pairs({ L = "SK_LeftHand", R = "SK_RightHand" }) do
        local c = pawn[n]
        if c and c:IsValid() then
            local m = c:GetSkeletalMeshAsset()
            if m and m:IsValid() then
                local mats = {}
                local k = tonumber(c:GetNumMaterials()) or 0
                for i = 0, math.min(k, 8) - 1 do
                    local mt = c:GetMaterial(i)
                    mats[i + 1] = (mt and mt:IsValid()) and mt or false
                end
                src[side] = { mesh = m, mats = mats }
            end
        end
    end
    if src.L and not src.R then src.R = src.L end
    if src.R and not src.L then src.L = src.R end
    return src.L and src or nil
end

-- 1.9.8 (H1, clip 09): the first dream is played without GrabPack and hands - the friends' figures have none there either
F.BARE = { MP_DreamOne_Main = true }
local function spawn_hands(p)
    local f = p.f3
    f.hand_tries = (f.hand_tries or 0) + 1
    if F.BARE[Game.map] then return end
    local world = UEHelpers.GetWorld()
    local cls = obj(A.ska)
    local src = hand_source()
    if not (world and world:IsValid() and cls and src) then return end
    for _, side in ipairs({ "L", "R" }) do
        if not get(p, "hand" .. side) then
            local a = world:SpawnActor(cls, { X = p.cur.x, Y = p.cur.y, Z = p.cur.z }, { Pitch = 0, Yaw = 0, Roll = 0 })
            if a and a:IsValid() then
                a:SetActorEnableCollision(false)
                local c = a.SkeletalMeshComponent
                if c and c:IsValid() then
                    c:SetSkeletalMeshAsset(src[side].mesh)
                    c:SetCollisionEnabled(0)
                    for k, m in ipairs(src[side].mats) do if m and m:IsValid() then c:SetMaterial(k - 1, m) end end
                    -- the hand meshes are left hands: the right one is mirrored (like the first-person SK_RightHand)
                    a:SetActorScale3D({ X = side == "R" and -T.hand or T.hand, Y = T.hand, Z = T.hand })
                    f["hsc" .. side] = T.hand
                    add(p, "hand" .. side, a)
                    f.key = nil
                    f.hk, f["hk" .. side] = nil, nil      -- (1.8.8: the friend's hand look applied again)
                else
                    a:K2_DestroyActor()
                end
            end
        end
    end
end

-- a rigid group: an invisible root actor at (x, y, z) with its children laid out around it (root frame = world
-- axes at spawn), attached keeping that layout - later only the root is moved
local function group(p, world, rname, x, y, z, list, rgb, mesh)
    local root = spawn_sm(world, nil, x, y, z, nil, true)
    if not root then return nil end
    add(p, rname, root)
    for _, d in ipairs(list) do
        local m = d[2] == "gun" and mesh.gun or mesh[d[2]]
        local a = spawn_sm(world, m, x + d[6], y + d[7], z + d[8], d[12] and COL[d[12]] or (d[2] ~= "gun" and rgb or nil))
        if a then
            a:K2_SetActorLocationAndRotation({ X = x + d[6], Y = y + d[7], Z = z + d[8] }, ROT(d[9], d[10], d[11]), false, POUT(), true)
            a:SetActorScale3D({ X = d[3], Y = d[4], Z = d[5] })
            a:K2_AttachToActor(root, FName("None"), 1, 1, 1, false)       -- keep world transform
            add(p, d[1], a)
        end
    end
    return root
end
local function sized(list, sdiv) -- sizes in cm -> scales (sdiv: cm per scale unit of the sphere mesh)
    local out = {}
    for i, d in ipairs(list) do
        local e = { table.unpack(d) }
        local k = e[2] == "s" and (sdiv or 100) or 100
        if e[2] ~= "gun" then e[3], e[4], e[5] = e[3] / k, e[4] / k, e[5] / k end
        out[i] = e
    end
    return out
end

-- build the figure; returns the puppet table (main.lua adds the name tag and keeps it in Puppets)
function F.spawn(st)
    if not F.ready() then return nil end
    local world = UEHelpers.GetWorld()
    if not (world and world:IsValid()) then return nil end
    local rgb = P.TARGET_RGB[(st.color and P.TARGET_RGB[st.color]) and st.color or "yellow"] or { 1, 0.78, 0.05 }
    local gun = obj(A.gun)
    local sph, sdiv = obj(A.sphere), 100
    if not sph then sph, sdiv = obj(A.sphere2), SPH2 end
    local mesh = { s = sph, c = obj(A.cyl), b = obj(A.cube), gun = gun }
    local p = { parts = {}, paths = {}, keys = {}, f3 = { idx = {}, sc = {}, cable = {}, cn = {}, sdiv = sdiv }, cur = { x = st.x, y = st.y, z = st.z, yaw = st.yaw } }
    local x, y, z = st.x, st.y, st.z
    -- the trunk on its root at the hip pivot (index 1; parts 2 and 3 are pelvis and waist: main.lua checks part 3)
    local trunk = {}
    for i, d in ipairs(TRUNK) do
        trunk[i] = { d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8] - HIP, d[9] == "x" and 90 or 0, 0, (d[9] and d[9] ~= "x") and 90 or 0, d[10] }
    end
    if not group(p, world, "root", x, y, z + HIP, sized(trunk, sdiv), rgb, mesh) then return nil end
    for _, n in ipairs(F.MASK) do local a = get(p, n); if a then a:SetActorHiddenInGame(true) end end
    for _, d in ipairs(LIMBS) do
        add(p, d[1], spawn_sm(world, mesh[d[2]], x, y, z, d[5] and COL[d[5]] or rgb, d[6]))
    end
    for _, n in ipairs({ "cableL", "cableR" }) do
        local a = get(p, n)
        if a then a:SetActorHiddenInGame(true) end
        -- 1.8.5: more cable pieces for a cable bent at power poles / hand launchers (the friend's corners)
        for i = 1, F.CABLE_EXTRA do
            local seg = spawn_sm(world, mesh.c, x, y, z, COL.cable, true)
            if seg then seg:SetActorHiddenInGame(true); add(p, n .. i, seg) end
        end
    end
    for _, side in ipairs({ "L", "R" }) do
        -- forearm with the launcher: the GrabPack mesh of the player's own pawn (front = -X, grip down), or a tube
        local arm = sized(arm_group(side), sdiv)
        local g = T.gun
        local ex, ez = arm_elbow()
        local oy = side == "R" and ARM_OUT or -ARM_OUT
        arm[#arm + 1] = gun and { "gun" .. side, "gun", g, side == "R" and -g or g, g, ex + FARM * T.gun_at, oy, ez + T.gun_up, 0, 180, 0 }
            or { "gun" .. side, "c", 0.10, 0.10, 0.24, ex + FARM * T.gun_at, oy, ez + T.gun_up, -90, 0, 0, "gun" }
        group(p, world, "arm" .. side, x, y, z, arm, rgb, mesh)
        local shin = {}
        for i, d in ipairs(SHIN) do shin[i] = { d[1] .. side, table.unpack(d, 2) } end
        group(p, world, "shinroot" .. side, x, y, z, sized(shin, sdiv), rgb, mesh)
    end
    spawn_hands(p)
    if F.BARE[Game.map] then
        for _, n in ipairs({ "plate", "tank", "band", "gunL", "gunR" }) do local a = get(p, n); if a then a:SetActorHiddenInGame(true) end end
    end
    Figs[p] = true
    log("figure (Chapter 3): %d parts, launcher %s, hands %s", #p.parts, gun and "mesh" or "tube", get(p, "handL") and "yes" or "later")
    return p
end

-------------------------------------------------------------------------------------------------- posing
local sin, cos, rad, deg, atan, sqrt = math.sin, math.cos, math.rad, math.deg, math.atan, math.sqrt
local function clamp(v, a, b) return v < a and a or (v > b and b or v) end

-- rotator whose X / Z axes are the given (unit, orthogonal) world vectors (FMatrix::Rotator)
local function rot_xz(Xx, Xy, Xz, Zx, Zy, Zz)
    local pitch = deg(atan(Xz, sqrt(Xx * Xx + Xy * Xy)))
    local yaw = atan(Xy, Xx)
    local Yx, Yy = Zy * Xz - Zz * Xy, Zz * Xx - Zx * Xz            -- Y = Z x X (z part not needed)
    local sx, sy = -sin(yaw), cos(yaw)                            -- Y axis of (pitch, yaw, 0)
    return ROT(pitch, deg(yaw), deg(atan(Zx * sx + Zy * sy, Yx * sx + Yy * sy)))
end
local function norm(x, y, z)
    local l = sqrt(x * x + y * y + z * z)
    if l < 1e-6 then return 0, 0, 1, 0 end
    return x / l, y / l, z / l, l
end

-- two-bone IK in the figure's side plane: root (x, z) towards target; bend +1 knee forward / -1 elbow back
local function ik(rx, rz, tx, tz, l1, l2, bend)
    local dx, dz = tx - rx, tz - rz
    local d0 = sqrt(dx * dx + dz * dz)
    local d = clamp(d0, 1, l1 + l2 - 0.5)
    local ux, uz = dx / math.max(1e-6, d0), dz / math.max(1e-6, d0)
    local a = math.acos(clamp((l1 * l1 + d * d - l2 * l2) / (2 * l1 * d), -1, 1)) * bend
    return rx + l1 * (ux * cos(a) - uz * sin(a)), rz + l1 * (ux * sin(a) + uz * cos(a)), rx + ux * d, rz + uz * d
end

local function scale(f, name, a, x, y, z)
    local o = f.sc[name]
    if o and math.abs(o[1] - x) < 0.002 and math.abs(o[2] - y) < 0.002 and math.abs(o[3] - z) < 0.002 then return end
    f.sc[name] = { x, y, z }
    a:SetActorScale3D({ X = x, Y = y, Z = z })
end

-- 1.8.8: the point at fraction e (0 .. 1) of the way along a polyline { {x,y,z}, ... } and the index of the last
-- point already passed (the hand flies along its cable around the corners instead of straight through the wall)
function F.along(route, e)
    local n, total, len = #route, 0, {}
    for i = 1, n - 1 do
        local a, b = route[i], route[i + 1]
        local l = sqrt((b[1] - a[1]) ^ 2 + (b[2] - a[2]) ^ 2 + (b[3] - a[3]) ^ 2)
        len[i] = l
        total = total + l
    end
    local s = clamp(e, 0, 1) * total
    for i = 1, n - 1 do
        local l = len[i]
        if s <= l or i == n - 1 then
            local k = l > 1e-3 and clamp(s / l, 0, 1) or 1
            local a, b = route[i], route[i + 1]
            return a[1] + (b[1] - a[1]) * k, a[2] + (b[2] - a[2]) * k, a[3] + (b[3] - a[3]) * k, i
        end
        s = s - l
    end
    local z = route[n]
    return z[1], z[2], z[3], n - 1
end
-- figure -> where its carried battery is shown this frame (set by F.update, used by F.carry_tick); weak keys
local Carry = setmetatable({}, { __mode = "k" })
F.Carry = Carry

function F.update(p, st, c, dt, crouch, dead, swing, bob, amount)
    local f = p.f3
    local t = P.game_time()
    -- a friend far away or behind you is posed less often: 30 / s beyond 12 m, 20 / s beyond 25 m, 10 / s beyond
    -- 50 m, 5 / s behind you beyond 3 m (the name tag still glides every frame)
    if Game.myx and not dead then
        local ddx, ddy = c.x - Game.myx, c.y - Game.myy
        local d2, every = ddx * ddx + ddy * ddy, 0
        if d2 > 300 * 300 and Game.myyaw then
            local ang = ((deg(atan(ddy, ddx)) - Game.myyaw + 540) % 360) - 180
            if math.abs(ang) > 110 then every = 0.2 end
        end
        if every == 0 then every = (d2 > 5000 * 5000 and 0.1) or (d2 > 2500 * 2500 and 0.05) or (d2 > 1200 * 1200 and 0.033) or 0 end
        if every > 0 and t - (f.at or -10) < every then return end
    end
    f.at = t
    -- 1.8.8: the friend wears their gas mask (" GM=1", user wish) - shown / hidden only when it changes
    local mask = st.mask == true
    if mask ~= (f.mask or false) then
        f.mask = mask
        for _, n in ipairs(F.MASK) do local a = get(p, n); if a then a:SetActorHiddenInGame(not mask) end end
    end
    if not get(p, "handL") and (f.hand_tries or 0) < 6 and t >= (f.hand_next or 0) then
        f.hand_next = t + 2
        spawn_hands(p)
    end
    local ext, hand = p.ext or { L = 0, R = 0 }, p.hand or {}
    -- 1.8.8: how far each hand is in "carrying at rest" (0 .. 1, eased per frame): the friend carries a battery /
    -- carryable on that hand (" LB=1") and the hand is back at their GrabPack (not flying out to fetch it)
    local fdt = clamp(t - (f.kt or t), 0, 0.25)
    f.kt = t
    f.kc = f.kc or { L = 0, R = 0 }
    for _, side in ipairs({ "L", "R" }) do
        local tg = hand[side]
        local want = 0
        if tg and tg.bat and (ext[side] or 0) > 0.03 and not dead and st.x then
            local dx, dy, dz = tg.x - st.x, tg.y - st.y, tg.z - st.z
            if dx * dx + dy * dy + dz * dz < F.CARRY.near * F.CARRY.near then want = 1 end
        end
        local k0 = f.kc[side]
        local k1 = k0 + (want - k0) * math.min(1, fdt * 12)
        if math.abs(k1 - want) < 0.01 then k1 = want end
        f.kc[side] = k1
    end
    local key = ("%.1f %.1f %.1f %.1f %.2f %.2f %.2f %.1f %s %s %.3f %.3f %s %s %s %s %.2f %.2f"):format(c.x, c.y, c.z, c.yaw, swing, bob,
        p.air or 0, p.aim or 0, tostring(crouch), tostring(dead), ext.L, ext.R,
        hand.L and ("%.0f,%.0f,%.0f"):format(hand.L.x, hand.L.y, hand.L.z) or "-", hand.R and ("%.0f,%.0f,%.0f"):format(hand.R.x, hand.R.y, hand.R.z) or "-",
        T.hand .. T.wrist .. T.uarm .. F.ckey(hand.L) .. F.ckey(hand.R), tostring(f.hand_tries), f.kc.L, f.kc.R)
    if key == f.key then return false end
    f.key = key
    local cy, sy = cos(rad(c.yaw)), sin(rad(c.yaw))
    local Rx, Ry = -sy, cy                                         -- the figure's right (world, horizontal)
    -- figure point / direction -> world (dead: lying face down on the floor, hips where the player was)
    local function W(x, y, z)
        if dead then x, z = z, -x - 76 end
        return c.x + x * cy - y * sy, c.y + x * sy + y * cy, c.z + z
    end
    local function D(x, y, z)
        if dead then x, z = z, -x end
        return x * cy - y * sy, x * sy + y * cy, z
    end
    -- 1.8.0: a part that didn't move isn't set again. Every set passes UE4SS a new out-table (the sweep hit), and
    -- 36 parts x every frame made UE4SS 3.0.1 fail now and then with "Ref was not table" (can't be caught; seen
    -- twice in a player's Chapter 3 log). A friend standing still now costs no engine calls at all.
    local function place(a, wx, wy, wz, r)
        local l = PlacedAt[a]
        local pt, yw, rl = r.Pitch or 0, r.Yaw or 0, r.Roll or 0
        if l and math.abs(l[1] - wx) < 0.05 and math.abs(l[2] - wy) < 0.05 and math.abs(l[3] - wz) < 0.05
            and math.abs(l[4] - pt) < 0.05 and math.abs(l[5] - yw) < 0.05 and math.abs(l[6] - rl) < 0.05 then return end
        a:K2_SetActorLocationAndRotation({ X = wx, Y = wy, Z = wz }, r, false, POUT(), true)
        if l then l[1], l[2], l[3], l[4], l[5], l[6] = wx, wy, wz, pt, yw, rl
        else PlacedAt[a] = { wx, wy, wz, pt, yw, rl } end
    end
    -- a cylinder from figure point a to b (any direction)
    local function seg(name, ax, ay, az, bx, by, bz, thick_x, thick_y)
        local a = get(p, name); if not a then return end
        local x1, y1, z1 = W(ax, ay, az)
        local x2, y2, z2 = W(bx, by, bz)
        local dx, dy, dz, len = norm(x2 - x1, y2 - y1, z2 - z1)
        local Xx, Xy, Xz = norm(Ry * dz, -Rx * dz, Rx * dy - Ry * dx)    -- right x d: across the segment
        place(a, (x1 + x2) / 2, (y1 + y2) / 2, (z1 + z2) / 2, rot_xz(Xx, Xy, Xz, dx, dy, dz))
        scale(f, name, a, thick_x / 100, thick_y / 100, math.max(0.01, len / 100))
    end
    local BX, BY, BZ = D(1, 0, 0)
    local UX, UY, UZ = D(0, 0, 1)
    local function ball(name, x, y, z, sx, sy2, sz)                -- a ball / ellipsoid, upright in the figure
        local a = get(p, name); if not a then return end
        local wx, wy, wz = W(x, y, z)
        place(a, wx, wy, wz, rot_xz(BX, BY, BZ, UX, UY, UZ))
        local k = f.sdiv or 100
        scale(f, name, a, sx / k, sy2 / k, sz / k)
    end

    -- trunk: hips drop when crouching, the body leans forward (crouch, running), bobs with the steps
    local air = p.air or 0
    local hipz = HIP + (crouch and -34 or 0) + bob * 0.5
    local lean = rad((crouch and 22 or 0) + 6 * amount * (1 - air))
    if dead then hipz, lean = HIP, 0 end
    local cl, sl = cos(lean), sin(lean)
    local function trunk(rx, ry, rz)        -- a point fixed on the trunk (relative to the hip pivot) -> figure point
        return rx * cl + rz * sl, ry, hipz - rx * sl + rz * cl
    end
    do
        local root = get(p, "root")
        if root then
            local wx, wy, wz = W(0, 0, hipz)
            local Xx, Xy, Xz = D(cl, 0, -sl)
            local Zx, Zy, Zz = D(sl, 0, cl)
            place(root, wx, wy, wz, rot_xz(Xx, Xy, Xz, Zx, Zy, Zz))
        end
    end
    -- an invisible group root at figure point (x, y, z) with figure-frame X / Z axes
    local function root_at(name, x, y, z, xx, xz, zx, zz)
        local a = get(p, name); if not a then return end
        local wx, wy, wz = W(x, y, z)
        local Xx, Xy, Xz = D(xx, 0, xz)
        local Zx, Zy, Zz = D(zx, 0, zz)
        place(a, wx, wy, wz, rot_xz(Xx, Xy, Xz, Zx, Zy, Zz))
    end
    -- legs
    for _, s in ipairs({ { "L", -9, 1 }, { "R", 9, -1 } }) do
        local side, y, sg = s[1], s[2], s[3]
        local tx, tz
        if dead then
            tx, tz = 0, -80
        elseif crouch then
            tx, tz = 8 + 24 * sin(rad(swing * sg)), -80 + math.max(0, cos(p.phase or 0) * sg) * 5 * amount
        else
            local th = rad(swing * sg + air * (sg > 0 and 30 or -16))
            local reach = 2 * LEG - air * 20
            tx, tz = reach * sin(th), hipz - reach * cos(th)
            tz = math.max(-80, tz) + math.max(0, cos(p.phase or 0) * sg) * 7 * amount
        end
        local kx, kz, ax, az = ik(0, hipz, tx, tz, LEG, LEG, 1)
        seg("thigh" .. side, 0, y, hipz, kx, y, kz, 14, 14)
        local sx, sz = (kx - ax) / LEG, (kz - az) / LEG     -- up the shin (IK keeps it exactly LEG long)
        root_at("shinroot" .. side, kx, y, kz, sz, -sx, sx, sz)
        -- the foot stays flat on the floor
        ball("foot" .. side, ax + 7, y, az - 4, 25, 12, 10)
    end
    -- arms: holding the GrabPack forward like the Chapter 2 dummy; the forearms follow the look pitch
    local aim = clamp(p.aim or 0, -60, 60)
    local elev = rad(clamp(aim * 0.85 + air * 12 + (crouch and 12 or 0), -40, 60))     -- (crouching: hands a bit up)
    local aex, aez = arm_elbow()
    local carry = nil
    for _, s in ipairs({ { "L", -1 }, { "R", 1 } }) do
        local side, sg = s[1], s[2]
        local kc = f.kc[side] or 0
        local shx, shy, shz = trunk(0, 21 * sg, 46 - HIP)
        -- the arm root turns the whole holding pose: up / down with the look pitch, a little swing when walking;
        -- dead: stretched out above the head (= forward along the floor); carrying: held level (1.8.8)
        local a = dead and rad(90) or (elev + rad(swing * 0.10 * sg))
        if kc > 0 then a = a + (rad(F.CARRY.elev) - a) * kc end
        if dead then shx = shx - 15 end                            -- (lying: lifted so the forearm rests on the floor)
        local dx, dz, ux, uz = cos(a), sin(a), -sin(a), cos(a)    -- the arm frame's forward / up in the figure
        root_at("arm" .. side, shx, shy, shz, dx, dz, ux, uz)
        local ey = shy + ARM_OUT * sg
        local ex, ez = shx + aex * dx + aez * ux, shz + aex * dz + aez * uz     -- the elbow (figure frame)
        -- the hand: upright in front of the launcher, palm forward (palm normal = mesh +Y, fingers = +Z);
        -- launched: out at the sent position, palm first, on a cable from the launcher
        local fdx, fdy, fdz = D(dx, 0, dz)
        local fux, fuy, fuz = D(ux, 0, uz)
        local h = get(p, "hand" .. side)
        local rx, ry, rz = W(ex + dx * (FARM + T.wrist), ey, ez + dz * (FARM + T.wrist))
        local e, tg = ext[side] or 0, hand[side]
        local cab = get(p, "cable" .. side)
        if kc > 0 and not dead then
            -- 1.8.8: the battery is shown in front of THIS hand (F.carry_tick moves the friend's battery copy there)
            carry = carry or { side = side, kc = kc, x = rx + cy * F.CARRY.fwd, y = ry + sy * F.CARRY.fwd, z = rz,
                               yaw = c.yaw, syaw = st.yaw or c.yaw, sx = st.x, sy = st.y }
        end
        if h then
            if f["hsc" .. side] ~= T.hand then
                f["hsc" .. side] = T.hand
                h:SetActorScale3D({ X = side == "R" and -T.hand or T.hand, Y = T.hand, Z = T.hand })
            end
            local Yx, Yy, Yz, Zx, Zy, Zz = fdx, fdy, fdz, fux, fuy, fuz
            local hx2, hy2, hz2 = rx, ry, rz
            -- 1.8.8: the cable's corners (the friend's real cable wraps around walls / poles: " LP="). Kept while
            -- the hand flies back without news (the last ones the friend sent), so it returns the way it went
            local cn = nil
            if tg and e > 0.03 and not dead then
                if st.hands and st.hands[side] then cn = tg.corners; f.cn[side] = cn else cn = f.cn[side] end
            else
                f.cn[side] = nil
            end
            local route = nil                                      -- launcher -> corners -> hand target
            if e > 0.002 and tg and not dead then
                route = { { rx, ry, rz } }
                for i, cp in ipairs(cn or {}) do if i <= F.CABLE_EXTRA then route[#route + 1] = cp end end
                route[#route + 1] = { tg.x, tg.y, tg.z }
                -- the flying hand moves ALONG the cable (around the corners, not through the wall): e of the way
                local px, py, pz, seg_i = F.along(route, e)
                hx2, hy2, hz2 = px, py, pz
                route.upto = seg_i
                local q = route[#route - 1]
                local vx, vy, vz, vl = norm(tg.x - q[1], tg.y - q[2], tg.z - q[3])
                if vl > 5 and kc < 0.5 then
                    -- palm along the flight, fingers as close to "up" as possible
                    Yx, Yy, Yz = vx, vy, vz
                    Zx, Zy, Zz = norm(-vz * vx, -vz * vy, 1 - vz * vz)
                    if Zz < 0.05 then Zx, Zy, Zz = fux, fuy, fuz end
                end
                if kc > 0 then                                     -- carrying at rest: back on the launcher
                    hx2, hy2, hz2 = hx2 + (rx - hx2) * kc, hy2 + (ry - hy2) * kc, hz2 + (rz - hz2) * kc
                end
            end
            local Xx, Xy, Xz = Yy * Zz - Yz * Zy, Yz * Zx - Yx * Zz, Yx * Zy - Yy * Zx      -- X = Y x Z
            place(h, hx2, hy2, hz2, rot_xz(Xx, Xy, Xz, Zx, Zy, Zz))
            if cab then
                local out = e > 0.03 and tg ~= nil and not dead and kc < 0.5
                if out ~= (f.cable[side] or false) then f.cable[side] = out; cab:SetActorHiddenInGame(not out) end
                -- 1.8.7: power in the friend's cable: a thick glowing blue beam like the game's (was a thin black
                -- cable - user report); recoloured only on change, every piece's own material
                local beam = out and tg.elec == true
                if (f.cable["beam" .. side] or false) ~= beam then
                    f.cable["beam" .. side] = beam
                    F.cable_look(p, side, beam)
                end
                -- the cable: launcher -> the corners the hand has already passed -> hand
                local path = {}
                if out and route then
                    local gfx, gfy, gfz = W(ex + dx * FARM, ey, ez + dz * FARM)
                    path[1] = { gfx, gfy, gfz }
                    for i = 2, (route.upto or 1) do path[#path + 1] = route[i] end
                    path[#path + 1] = { hx2, hy2, hz2 }
                end
                for i = 0, F.CABLE_EXTRA do
                    local name = i == 0 and ("cable" .. side) or ("cable" .. side .. i)
                    local sa = i == 0 and cab or get(p, name)
                    local P0, P1 = path[i + 1], path[i + 2]
                    if sa then
                        local show = P0 ~= nil and P1 ~= nil
                        local key2 = name .. "h"
                        if i > 0 and (f.cable[key2] or false) ~= show then f.cable[key2] = show; sa:SetActorHiddenInGame(not show) end
                        if show then
                            local cx, cy2, cz, len = norm(P1[1] - P0[1], P1[2] - P0[2], P1[3] - P0[3])
                            local Xx2, Xy2, Xz2 = norm(Ry * cz, -Rx * cz, Rx * cy2 - Ry * cx)
                            place(sa, (P0[1] + P1[1]) / 2, (P0[2] + P1[2]) / 2, (P0[3] + P1[3]) / 2, rot_xz(Xx2, Xy2, Xz2, cx, cy2, cz))
                            local th = (f.cable["beam" .. side] and 3.5 or 1) * T.cable / 100
                            scale(f, name, sa, th, th, math.max(0.01, len / 100))
                        end
                    end
                end
            end
        end
    end
    Carry[p] = carry
    return true
end

-- 1.8.8: the battery a friend carries, shown in front of their figure's hand (C1). coop_ch3 moves our copy of it
-- to the friend's world position every frame (DoorCls.bat_tick, " BT="); that position is in front of THEIR camera
-- (where the game draws it at 0.3 scale), at full size it stuck through the figure's head and chest. This tick runs
-- after coop_ch3's (registered later) and puts the battery where the figure holds it - blended by the carry factor,
-- so it glides between the friend's real position (hand flying to fetch it) and the figure's hand. 1-2 engine calls
-- per frame and carried battery, nothing while nobody carries one.
local BatA = {}                     -- (kept for the unload handler; no wrappers are cached any more)
F.BatA = BatA
-- review 2026-12-07: found again by path + address every time (coop_ch3 DoorCls.fresh) - a cached wrapper of an
-- actor whose sublevel streamed out is freed memory (IsValid on it crashed UE4SS before, see coop_ch3 header)
local function bat_actor(id)
    local objs = P.CH3 and P.CH3.Objs and P.CH3.Objs()
    local o = objs and objs[id]
    if not (o and o.path) then return nil end
    local D = P.CH3.DoorCls
    if D and D.fresh then return D.fresh(o) end
    local a = StaticFindObject(o.path)
    if not (a and a:IsValid()) or (o.addr and a:GetAddress() ~= o.addr) then return nil end
    return a
end
-- 1.9.1: a friend's blue battery (" XB=", coop_ch3 DoorCls.blue_token): one look-only copy per player
F.XB = {}
F.XB_MESH = "/Game/World/Environment/Assets/Gameplay/Battery_Box/Models/SM_Battery_Intense.SM_Battery_Intense"
function F.blue_tick()
    local seen = {}
    if not Game.loading then
        for id, pl in pairs(P.Net and P.Net.players or {}) do
            local s = pl.state
            local x, y, z, yw, held
            if type(s) == "string" and s:find(" XB=", 1, true) and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
                x, y, z, yw, held = s:match(" XB=(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%d)")
                local oid = s:match(" XB=[%-%d,]+,(%S+:%S+)")
                if x and oid and bat_actor(oid) then            -- (1.9.2: we have this battery ourselves, BT moves it)
                    if F.xb_own ~= oid then F.xb_own = oid; log("figure: player %s's blue battery is here as well (%s) - no copy", tostring(id), oid) end
                    x = nil
                end
            end
            if x then
                x, y, z, yw = tonumber(x), tonumber(y), tonumber(z), tonumber(yw)
                if held == "1" then
                    local best, bd = nil, F.CARRY.match * F.CARRY.match
                    for _, cr in pairs(Carry) do
                        local d = (cr.sx - x) ^ 2 + (cr.sy - y) ^ 2
                        if d < bd then best, bd = cr, d end
                    end
                    if best then
                        local k = best.kc
                        local d = F.CARRY.blue_fwd - F.CARRY.fwd
                        x = x + (best.x + d * cos(rad(best.yaw)) - x) * k
                        y = y + (best.y + d * sin(rad(best.yaw)) - y) * k
                        z = z + (best.z + F.CARRY.blue_up - z) * k
                        yw = yw + (best.yaw - best.syaw) * k
                    end
                end
                local g = F.XB[id]
                local a = g and StaticFindObject(g.path)
                if g and not (a and a:IsValid() and a:GetAddress() == g.addr) then F.XB[id], g, a = nil, nil, nil end
                if not g and os.clock() >= (F.xb_next or 0) then
                    F.xb_next = os.clock() + 2
                    local mesh = StaticFindObject(F.XB_MESH)
                    local world = Game.pawn and Game.pawn:IsValid() and Game.pawn:GetWorld()
                    if mesh and mesh:IsValid() and world and world:IsValid() then
                        a = spawn_sm(world, mesh, x, y, z, nil)
                        if a then
                            F.XB[id] = { path = a:GetFullName():match("^%S+ (.+)$"), addr = a:GetAddress() }
                            log("figure: player %s carries a blue battery - copy shown", tostring(id))
                        end
                    elseif not F.xb_miss then F.xb_miss = true; log("figure: blue battery mesh not loaded here") end
                end
                if a then
                    seen[id] = true
                    a:K2_SetActorLocationAndRotation({ X = x, Y = y, Z = z }, ROT(0, yw, 0), false, POUT(), true)
                end
            end
        end
    end
    for id, g in pairs(F.XB) do
        if not seen[id] then
            F.XB[id] = nil
            local a = StaticFindObject(g.path)
            if a and a:IsValid() and a:GetAddress() == g.addr then a:K2_DestroyActor() end
        end
    end
end
local BT_PAT = " BT=(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%S+)"
function F.carry_tick()
    if not next(Carry) or Game.loading then return end
    for _, pl in pairs(P.Net and P.Net.players or {}) do
        local s = pl.state
        if type(s) == "string" and s:find(" BT=", 1, true) and s:match("^%S+ %S+ %S+ %S+ %S+ %d+ (%S+)") == Game.map then
            -- (review: coop_ch3 sends several " BT=" per line since 1.8.8 - the carried one is the one nearest to a
            -- carrying figure, not just the first)
            local x, y, z, pt, yw, rl, id
            local best, bd = nil, F.CARRY.match * F.CARRY.match
            for x1, y1, z1, p1, w1, r1, i1 in s:gmatch(BT_PAT) do
                local nx, ny = tonumber(x1), tonumber(y1)
                if nx and ny then
                    for _, cr in pairs(Carry) do
                        local d = (cr.sx - nx) ^ 2 + (cr.sy - ny) ^ 2
                        if d < bd then best, bd, x, y, z, pt, yw, rl, id = cr, d, nx, ny, tonumber(z1), p1, w1, r1, i1 end
                    end
                end
            end
            local a = best and bat_actor(id)
            if a and not a:IsAttachedToHand() then
                local k = best.kc
                local bx, by, bz = best.x, best.y, best.z
                if id:find("Battery", 1, true) then
                    bz = bz + F.CARRY.up
                else
                    bx, by = bx + (F.CARRY.other_fwd - F.CARRY.fwd) * cos(rad(best.yaw)), by + (F.CARRY.other_fwd - F.CARRY.fwd) * sin(rad(best.yaw))
                end
                -- the battery keeps its turn relative to the friend's view; upright (their tilt is the camera pitch)
                local fy = best.yaw + ((tonumber(yw) - best.syaw + 540) % 360) - 180
                local dyaw = ((fy - tonumber(yw) + 540) % 360) - 180
                a:K2_SetActorLocationAndRotation({ X = x + (bx - x) * k, Y = y + (by - y) * k, Z = z + (bz - z) * k },
                    ROT(tonumber(pt) * (1 - k), tonumber(yw) + dyaw * k, tonumber(rl) * (1 - k)), false, POUT(), true)
            end
        end
    end
end

-------------------------------------------------------------------------------------------- sending
-- This player's launched hands: the two WiredHand actors of the local pawn (found once per world, then looked up
-- by path). A hand counts as launched while it is shooting out / holding something / far from the player; its
-- actor position goes into the state line as " L=x,y,z" (main.lua parses it into the friends' p.hand / p.ext).
local HS = { list = nil, next = 0, tries = 0 }
F.HS = HS
-- 1.8.7: which side a hand belongs to, from its gun: the hand hangs on its wire gun, the gun on the pawn's
-- "Left Gun Scene" / "Right Gun Scene" (checked live in the Intro). Nil if not attached like that. The old guess
-- from the camera direction swapped the hands for good when the scan ran while a cutscene / respawn camera faced
-- the other way (user report 1.8.6: a friend saw the green hand fly while the blue one was shot).
function HS.gun_side(a)
    local g = a:GetAttachParentActor()
    if not (g and g:IsValid()) then return nil end
    local rc = g:K2_GetRootComponent()
    if not (rc and rc:IsValid()) then return nil end
    local pc = rc:GetAttachParent()
    if not (pc and pc:IsValid()) then return nil end
    local n = pc:GetFName():ToString()
    if n:find("Left", 1, true) then return "L" end
    if n:find("Right", 1, true) then return "R" end
    return nil
end
-- 1.8.7: the hand's gun (path), if it is a PoweredWireGun (both CH3 guns: PoweredWireGun / GreenWireGunPrototype)
function HS.gun_path(a)
    local g = a:GetAttachParentActor()
    if not (g and g:IsValid()) then return nil end
    local c, ok = g:GetClass(), false
    while c and c:IsValid() do
        if c:GetFName():ToString() == "PoweredWireGun" then ok = true; break end
        c = c:GetSuperStruct()
    end
    return ok and fullpath(g) or nil
end
local function scan_hands(pawn)
    HS.tries = HS.tries + 1
    HS.next = P.game_time() + (HS.tries < 4 and 5 or 30)
    local pl = pawn:K2_GetActorLocation()
    local r = (Game.pc and try(function() return ROTIN(Game.pc:GetControlRotation()) end))
        or try(function() return ROTIN(pawn:K2_GetActorRotation()) end)
    local yr = rad(r and r.Yaw or 0)
    local list = {}
    for _, a in ipairs(FindAllOf("WiredHand") or {}) do
        if a and a:IsValid() then
            local path = fullpath(a)
            if path and not path:find("Default__", 1, true) then
                local l = a:K2_GetActorLocation()
                local dx, dy, dz = l.X - pl.X, l.Y - pl.Y, l.Z - pl.Z
                -- 1.8.8: a hand holding something next to us counts too if its gun says the side (after a hand
                -- switch while carrying a battery the carrying hand was dropped: no " LB=1" any more)
                local busy = a:IsShootingForward() or a:IsHolding()
                local gun = try(function() return HS.gun_side(a) end)
                if dx * dx + dy * dy + dz * dz < 150 * 150 and (not busy or gun) then
                    list[#list + 1] = { path = path, addr = a:GetAddress(), lat = dx * -sin(yr) + dy * cos(yr),
                                        gun = gun, gpath = try(function() return HS.gun_path(a) end), a = a }
                end
            end
        end
    end
    -- 1.8.8: with more guns than slots (Rocket / Flare hand switched in) the unused hands still hang there,
    -- hidden: one hand per gun side, the visible one
    if #list > 2 then
        -- (review: visible = one of its skeletal meshes is visible - K2_GetComponentsByClass, a UFunction; the
        -- former read of a guessed member "Hand" is a property read that may not exist on every hand class)
        local skc = obj("/Script/Engine.SkeletalMeshComponent")
        for _, h in ipairs(list) do
            local vis = skc == nil
            if skc then
                pcall(function()
                    local cs = h.a:K2_GetComponentsByClass(skc) or {}
                    for i = 1, #cs do
                        local c = cs[i]:get()
                        if c and c:IsValid() and c:IsVisible() == true then vis = true; break end
                    end
                end)
            end
            h.vis = vis
        end
        local by = {}
        for _, h in ipairs(list) do
            if h.gun and (not by[h.gun] or (h.vis and not by[h.gun].vis)) then by[h.gun] = h end
        end
        list = {}
        for _, sd in ipairs({ "L", "R" }) do if by[sd] and by[sd].vis then list[#list + 1] = by[sd] end end
    end
    for _, h in ipairs(list) do h.a = nil end                -- (never keep a wrapper: HS.list lives on)
    -- 1.8.4: sides by ORDER (the hand more to the left = L) and only for two resting hands clearly apart - the
    -- old per-hand test ran right at a load / respawn, when both hands could sit on one side: then both were
    -- labelled the same and a friend saw the wrong hand fly (bug report: "hands swapped"). Else: try again later.
    if #list == 2 and list[1].gun and list[2].gun and list[1].gun ~= list[2].gun then
        list[1].side, list[2].side = list[1].gun, list[2].gun; HS.list = list
    elseif #list == 1 and list[1].gun then
        list[1].side = list[1].gun; HS.list = list
    elseif #list == 2 then
        table.sort(list, function(a, b) return a.lat < b.lat end)
        if list[2].lat - list[1].lat >= 10 then list[1].side, list[2].side = "L", "R"; HS.list = list end
    elseif #list == 1 and HS.tries >= 3 then          -- one hand only (the other one not given yet / destroyed)
        list[1].side = list[1].lat > 0 and "R" or "L"; HS.list = list
    end
    -- (1.9.1: every hand switch scans again - the same result is logged at most once a minute)
    local key = #list .. (HS.list and ((HS.list[1].side or "?") .. (HS.list[2] and HS.list[2].side or "")) or "rejected")
    local t = P.game_time()
    if (HS.list or HS.tries >= 8) and (key ~= HS.log_key or t - (HS.log_at or -100) > 60) then
        HS.log_key, HS.log_at = key, t
        log("figure: own GrabPack hands found: %d by %s (%s)", #list, (list[1] and list[1].gun) and "gun" or "position", HS.list and (HS.list[1].side .. "=" .. ("%.0f"):format(HS.list[1].lat)
            .. (HS.list[2] and (" " .. HS.list[2].side .. "=" .. ("%.0f"):format(HS.list[2].lat)) or "")) or "rejected")
    end
end
-- 1.8.5: the corners of our cable (bent at power poles / hand launchers): the wire gun of that hand
-- (AWireGunPrototype::GetHand(), PDB) owns a SplineComponent while the hand is out (none while resting - checked
-- live); its points (USplineComponent::GetNumberOfSplinePoints / GetLocationAtSplinePoint(i, 1=world), PDB)
-- without the two ends go out as " LP=x,y,z;..." (main.lua parses them into the friends' hand.corners)
local WS = {}
F.WS = WS
function F.wire_corners(e, a, l)
    local t = P.game_time()
    local w = WS[e.side] or {}
    WS[e.side] = w
    local sp = w.spath and StaticFindObject(w.spath)
    if not (sp and sp:IsValid() and sp:GetAddress() == w.saddr) then
        sp = nil
        if t < (w.next or 0) then return nil end
        -- 1.8.8: the spline is looked up on the gun itself (AActor::K2_GetComponentsByClass(class), 1 param) - one
        -- engine call, so it can be retried 4x a second. The old search over ALL SplineComponents of the world ran
        -- at most every 3 s: the gun makes a new spline for every shot, so most shots never sent their corners and
        -- the friend's cable went straight through the walls (C2)
        w.next = t + 0.25
        local g = w.gpath and StaticFindObject(w.gpath)
        if not (g and g:IsValid() and g:GetAddress() == w.gaddr) then
            g = nil
            local ha = a:GetAddress()
            for _, gg in ipairs(FindAllOf("WireGunPrototype") or {}) do          -- (2-3 objects: cheap)
                if gg:IsValid() then
                    local h = gg:GetHand()
                    if h and h:IsValid() and h:GetAddress() == ha then g = gg; break end
                end
            end
            if not g then w.next = t + 3; return nil end
            w.gpath, w.gaddr = fullpath(g), g:GetAddress()
        end
        local cls = obj("/Script/Engine.SplineComponent")
        if not cls then return nil end
        for _, it in ipairs(g:K2_GetComponentsByClass(cls) or {}) do
            local c = it:get()
            if c and c:IsValid() then
                w.spath, w.saddr, sp = fullpath(c), c:GetAddress(), c
                break
            end
        end
        if not sp then return nil end
    end
    local n = sp:GetNumberOfSplinePoints()
    if not n or n < 3 or n > F.CABLE_EXTRA + 2 + 8 then return nil end   -- (more bends than we can draw: straight)
    local pts = {}
    for i = 0, n - 1 do local v = sp:GetLocationAtSplinePoint(i, 1); pts[#pts + 1] = { v.X, v.Y, v.Z } end
    local first, last = pts[1], pts[#pts]
    local function d2(p) return (p[1] - l.X) ^ 2 + (p[2] - l.Y) ^ 2 + (p[3] - l.Z) ^ 2 end
    if d2(first) < d2(last) then                              -- (launcher first, hand last)
        local r = {}
        for i = #pts, 1, -1 do r[#r + 1] = pts[i] end
        pts = r
    end
    local out = {}
    for i = 2, #pts - 1 do
        if #out < F.CABLE_EXTRA then out[#out + 1] = ("%.0f,%.0f,%.0f"):format(pts[i][1], pts[i][2], pts[i][3]) end
    end
    return #out > 0 and table.concat(out, ";") or nil
end
function F.hand_tokens()
    local pawn = Game.pawn
    F.hand_out = false                                  -- (1.9.1: one of our hands is out / holds something - coop_ch3 blue_token)
    if not valid(pawn) or Game.dead then return "" end
    if not HS.list then
        if P.game_time() >= HS.next and HS.tries < 8 then scan_hands(pawn) end
        if not HS.list then return "" end
    end
    local pl = pawn:K2_GetActorLocation()
    local out = ""
    -- 1.8.7: the hand that carries a battery (the one nearest to it): its actor sits INSIDE the battery's grip, so
    -- the friend's figure drew its hand stuck in the battery (user screenshots) - "LB=1" lets them draw it in front
    local bat = P.CH3 and P.CH3.bat_at
    if bat and os.clock() - (bat.t or 0) > 0.5 then bat = nil end         -- (coop_ch3 times are os.clock())
    local bat_side, bat_d = nil, 120 * 120
    if bat then
        for _, e in ipairs(HS.list) do
            local a = StaticFindObject(e.path)
            if a and a:IsValid() and a:GetAddress() == e.addr then
                local l = a:K2_GetActorLocation()
                local d = (l.X - bat.X) ^ 2 + (l.Y - bat.Y) ^ 2 + (l.Z - bat.Z) ^ 2
                if d < bat_d then bat_side, bat_d = e.side, d end
            end
        end
    end
    for _, e in ipairs(HS.list) do
        local a = StaticFindObject(e.path)
        if a and a:IsValid() and a:GetAddress() == e.addr then
            local l = a:K2_GetActorLocation()
            local dx, dy, dz = l.X - pl.X, l.Y - pl.Y, l.Z - pl.Z
            local far = dx * dx + dy * dy + dz * dz > 110 * 110
            -- 1.8.5: also while it grabs something / moves (a hand plugged into a power pole entrance is close
            -- and "not holding" - the friend saw it resting on the launcher). AWiredHand: no params (PDB)
            if far or a:IsShootingForward() or a:IsHolding() or a:IsGrabbingSomething() or a:IsMoving() then
                out = out .. (" %s=%.0f,%.0f,%.0f"):format(e.side, l.X, l.Y, l.Z)
                -- 1.8.7: power flows through this cable (hand on a power source: the game draws a glowing beam) -
                -- APoweredWireGun::IsReceivingPower() (no params, PDB; checked live: true while holding the source)
                local g = e.gpath and StaticFindObject(e.gpath)
                if g and g:IsValid() and g:IsReceivingPower() == true then out = out .. (" %sE=1"):format(e.side) end
                if e.side == bat_side then out = out .. (" %sB=1"):format(e.side) end
                local okc, cs = pcall(F.wire_corners, e, a, l)
                if okc and cs then out = out .. (" %sP=%s"):format(e.side, cs) end
            end
        else
            HS.list = nil                                        -- gone (new world): find them again
            HS.tries, HS.next = 0, P.game_time() + 2
            return out
        end
    end
    F.hand_out = out ~= ""
    return out
end
-- 1.8.8: " GM=1" while we wear the gas mask (APrototypeCharacter::bGasMaskOn; checked once a second is plenty)
F.mask_at, F.mask_on = -10, false
function F.mask_token()
    local t = P.game_time()
    if t - F.mask_at >= 1 then
        F.mask_at = t
        local pawn = Game.pawn
        F.mask_on = valid(pawn) and not Game.dead and pawn.bGasMaskOn == true
    end
    return F.mask_on and " GM=1" or ""
end
-- 1.8.8 (C3): which GrabPack hands we have on right now (blue / green / purple Rocket / Flare ...): the meshes and
-- materials of the pawn's first-person hands SK_LeftHand / SK_RightHand (APrototypeCharacter; checked live: CycleGuns
-- swaps SK_RightHand to SK_GrabpackHand_Rocket + MI_BaseHand_Purple / MI_RocketHand, hidden while that slot has no
-- hand). " HK=<L>|<R>", each "mesh;mat0,mat1" (names in the GrabPack hand folders, else the full object path; "-" =
-- hidden). Read twice a second (4-6 engine calls). The friend's figure used to show the VIEWER's own hands - only
-- refreshed at a level load.
local HK_MESH, HK_MAT = "/Game/World/Characters/GrabpackHand/Meshes/", "/Game/World/Characters/GrabpackHand/Materials/"
local function asset_name(o, dir)
    local full = fullpath(o)
    if not full then return nil end
    local pkg, name = full:match("^(.-)%.([^%.:]+)$")
    if pkg and pkg == dir .. name then return name end
    return full
end
local function hand_look(c)
    -- (review 2026-12-07: NOT by visibility - the first-person hand is hidden while that hand is shot out / holds
    -- something; "-" then hid the friend's figure hand during every flight and the HK change reset the own-hand
    -- list on every shot (the rescan then found only the resting hand: the flying one was no longer sent))
    if not (c and c:IsValid()) then return "-" end
    local m = c:GetSkeletalMeshAsset()
    local mn = m and m:IsValid() and asset_name(m, HK_MESH)
    if not mn then return "-" end
    local mats = {}
    local k = math.min(tonumber(c:GetNumMaterials()) or 0, 4)
    for i = 0, k - 1 do
        local mt = c:GetMaterial(i)
        -- a dynamic instance (green hand: tint changes) lives only in that game: its parent asset is sent
        if mt and mt:IsValid() and mt:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then mt = mt.Parent end
        mats[#mats + 1] = (mt and mt:IsValid() and asset_name(mt, HK_MAT)) or "?"
    end
    return mn .. ";" .. table.concat(mats, ",")
end
F.look_at, F.look_v = -10, ""
-- 1.9.8 (sleep 12-19: "can u make player model invis here for that cutscene"): no figures in Dream Two (a scene, both
-- players sit on the same spot) and while a scene's own camera is on (view target = neither our pawn nor a turret)
F.ns = { t = 0, v = false, MAPS = { MP_DreamTwo_Main = true } }
function F.no_show()
    local S, t = F.ns, P.game_time()
    if S.MAPS[Game.map] then return true end
    if t < S.t and t > S.t - 1 then return S.v end
    S.t = t + 0.2
    S.v = not Game.dead and try(function()
        local pc = Game.pc
        local vt, own = pc:GetViewTarget(), pc.Pawn
        if not (vt:IsValid() and own:IsValid()) then return false end
        return vt:GetAddress() ~= own:GetAddress() and vt:GetClass():GetFName():ToString():find("Camera", 1, true) ~= nil
    end) == true
    return S.v
end
function F.look_token()
    local t = P.game_time()
    if t - F.look_at >= 0.5 then
        F.look_at = t
        local pawn = Game.pawn
        local v = ""
        if valid(pawn) and not Game.dead then
            local ok, l, r = pcall(function() return hand_look(pawn.SK_LeftHand), hand_look(pawn.SK_RightHand) end)
            -- 1.9.8 (sleep 12-19): after the CatNap fight the green hand is gone for good, the arm stays empty
            if ok and r:find("Green", 1, true) and P.CH3 and P.CH3.DoorCls and P.CH3.DoorCls.has_tag("Playtime.Items.GreenHandDestroyed") then r = "-" end
            if ok then v = " HK=" .. l .. "|" .. r end
        end
        -- another hand MESH on the gun (not just other materials): the flying-hand list (one WiredHand per gun)
        -- is found again
        local mk = v:gsub(";[^|]*", "")
        if mk ~= F.look_mk and F.look_v ~= "" then
            HS.list, HS.tries, HS.next = nil, 0, t + 0.3
            for k in pairs(WS) do WS[k] = nil end
        end
        F.look_v, F.look_mk = v, mk
    end
    return F.look_v
end
-- receiver: the friend's " HK=" applied to their figure's hands when it changes (assets that aren't loaded in our
-- game can't be loaded in CH3 - then the hand keeps its look and it is tried again later)
local function find_asset(n, dir)
    if n:find("/", 1, true) then return obj(n) end
    return obj(dir .. n .. "." .. n)
end
function F.apply_look(p, hk)
    local f = p.f3
    local L, R = hk:match("^([^|]*)|(.*)$")
    local done = true
    for side, spec in pairs({ L = L, R = R }) do
        local h = get(p, "hand" .. side)
        local c = h and h.SkeletalMeshComponent
        if c and c:IsValid() and spec and spec ~= f["hk" .. side] then
            if spec == "-" then
                h:SetActorHiddenInGame(true)
                f["hk" .. side] = spec
            else
                local mn, ms = spec:match("^([^;]+);?(.*)$")
                local mesh = mn and find_asset(mn, HK_MESH)
                if mesh then
                    if c:GetSkeletalMeshAsset() ~= mesh then c:SetSkeletalMeshAsset(mesh) end
                    local i = 0
                    for mt in (ms or ""):gmatch("[^,]+") do
                        local m = mt ~= "?" and find_asset(mt, HK_MAT)
                        if m then c:SetMaterial(i, m) end
                        i = i + 1
                    end
                    h:SetActorHiddenInGame(false)
                    f["hk" .. side] = spec
                    log("figure: friend's %s hand -> %s", side, mn)
                else
                    done = false
                end
            end
        end
    end
    return done
end
function F.look_tick()
    local t = P.game_time()
    if t < (F.look_next or 0) or not next(Figs) or Game.loading then return end
    F.look_next = t + 0.25
    for p in pairs(Figs) do
        local st, f = p.tgt, p.f3
        if st and st.x and f and t >= (f.hk_retry or 0) then
            for _, pl in pairs(P.Net and P.Net.players or {}) do
                local s = pl.state
                if type(s) == "string" then
                    local x, y = s:match("^(%S+) (%S+)")
                    if tonumber(x) == st.x and tonumber(y) == st.y then
                        local hk = s:match(" HK=(%S+)")
                        if hk and hk ~= f.hk then
                            if F.apply_look(p, hk) then f.hk = hk else f.hk_retry = t + 3 end
                        end
                        break
                    end
                end
            end
        end
    end
end
if F.on and not P.Fig3_hooked then                -- (once: a reloaded file (dev) keeps the same handlers)
    P.Fig3_hooked = true
    table.insert(P.Handlers.state, function() local f = P.Fig3; return f and f.on and (f.hand_tokens() .. f.mask_token() .. f.look_token()) or "" end)
    table.insert(P.Handlers.tick, function() local f = P.Fig3; if f and f.carry_tick then f.carry_tick() end; if f and f.blue_tick then f.blue_tick() end; if f and f.look_tick then f.look_tick() end end)   -- (main pcalls handlers)
    table.insert(P.Handlers.unload, function() local f = P.Fig3; if f and f.HS then f.HS.list, f.HS.tries, f.HS.next = nil, 0, 0 end; if f and f.WS then for k in pairs(f.WS) do f.WS[k] = nil end end; if f and f.BatA then for k in pairs(f.BatA) do f.BatA[k] = nil end end; if f and f.Carry then for k in pairs(f.Carry) do f.Carry[k] = nil end end end)
end

log("Chapter 3 figure: %s", F.on and "on" or "off (config ch3_figure=false)")
return F
