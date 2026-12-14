-- PoppyCoop extras: in-game popups, physics-object sync and Huggy sync.
--
-- POPUPS   Messages in a feed of boxes at the left edge, a status panel (F11) and a chat menu (chat key),
--          built from plain UMG widgets; fallback: floating TextRenderActor text in front of the camera.
--
-- MOTION   One system for anything that moves on its own: physics props the GrabPack can pull
--          and Huggy. Each game watches those actors; when one starts moving locally, that game
--          "drives" it and sends its transform inside the normal player-state line (unreliable,
--          20 Hz, no extra messages). Other games then move their copy to match (physics switched
--          off while a remote player drives it, so the two simulations can't fight).
--          If two games drive the same actor at once, the one whose player is closer wins -
--          so the person pushing the box, or the person Huggy is chasing, is in charge.
--          Actors are named by their level path (identical on every PC) and get a short number
--          per sender ("mvid <n> <path>" sent once, reliably).
local P = _G.PoppyCoop
if not P then return end
local Coop, Net, Game, log, valid, try, Handlers = P.Coop, P.Net, P.Game, P.log, P.valid, P.try, P.Handlers
local UEHelpers = require("UEHelpers")
local now = P.game_time
-- 1.8.8: engine of this game build (P.engine in main.lua). Chapter 1 exists as UE 4.26 (v1.1), 4.27 and 5.2 (v1.3):
-- engine-specific calls/properties go by this, never by the chapter (TextStyle / bFlushInput / 7-arg
-- CreateRenderTarget2D are UE5 only - on a 4.27 Chapter 1 the TextStyle read failed every 2 s and the leaked C stack
-- crashed the game, 0xe06d7363 2026-12-06 01:44). UE.v5 = UE5 or newer, UE.rt7 = CreateRenderTarget2D has 7 args.
local UE = { major = 4, minor = 0 }
do
    local ma, mi = 4, 0
    if P.engine then ma, mi = P.engine() else ma = (P.CHAPTER == 2) and 4 or 5 end
    UE.major, UE.minor = ma, mi
    UE.v5 = ma >= 5
    UE.rt7 = ma > 5 or (ma == 5 and mi >= 2)
    log("engine: Unreal %d.%d", ma, mi)
end
P.nm = P.nm or function(x) return x end

-- Physics-prop and monster syncing take control of game objects on the other player's machine. That was
-- experimental and could stop a scripted chase or crash, so it is OFF unless config.txt asks for it:
--   sync_physics=true / sync_huggy=true
local Cfg = (P and P.Config) or {}
local ENABLE_POPUPS = Cfg.popups ~= false and Cfg.popups ~= "false"
-- 1.8.2: launcher "Friend activity messages" (picked up / got a hand / reached a checkpoint); joined, died, cutscene
-- and connection messages stay. A function: the speedrun preset may change the config after load.
local function ACTIVITY() return Cfg.activity_popups == true or Cfg.activity_popups == "true" end   -- (off by default)
-- Chapter 1: boxes, crates, toy blocks, chairs... are part of the puzzles and get pulled around a lot, so
-- physics sync is on there unless config.txt says sync_physics=false
-- (was on by default in Chapter 1 for a while: the games froze right after a player joined - suspected:
-- moving physics bodies while Chaos simulates them. Back to opt-in until that is solved.)
local ENABLE_PHYSICS = Cfg.sync_physics == true or Cfg.sync_physics == "true"
    or ((P.CHAPTER == 1 or P.CHAPTER == 2) and Cfg.sync_physics ~= false and Cfg.sync_physics ~= "false")   -- writes run late in CH1 (see motion_apply)
local ENABLE_HUGGY = Cfg.sync_huggy == true or Cfg.sync_huggy == "true"

local function fullpath(o)
    local n = try(function() return o:GetFullName() end)
    return n and n:match("^%S+ (.+)$")
end
local function unesc(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end
local function pname(id) local p = Net.players[id]; return p and p.name or ("Player " .. tostring(id)) end
-- "VHSSecurity" -> "VHS Security", "Blue_VHS_Tape" -> "Blue VHS Tape"
local function pretty(s)
    s = tostring(s or ""):gsub("_", " ")
    s = s:gsub("(%l)(%u)", "%1 %2"):gsub("(%u)(%u%l)", "%1 %2")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

------------------------------------------------------------------ popups / chat UI
-- Messages appear in a feed of dark boxes at the left edge of the screen (coloured bar + sender name), the
-- status (F11) in a panel at the top right, and the chat key opens a chat menu: 1-8 send a quick message,
-- or type a text and press Enter (Esc closes). Built from plain UMG widgets (UserWidget + WidgetTree
-- constructed here). If that fails, the old floating text in front of the camera is used.
local Popup = { list = {}, actors = {}, cls = nil, off = false }
local Radar = { on = Cfg.minimap == true or Cfg.minimap == "true", req = false }   -- 1.7.7 minimap state
-- map switched off in the launcher: no map at all (neither key opens one)
Radar.disabled = Cfg.minimap == false or Cfg.minimap == "false"
local popups_tick        -- defined below; exported for offline use (trailer ghosts)
local POPUP_TIME, POPUP_MAX = 4.5, 3
local UI = { state = "new", feed = {}, FEED_MAX = 6, FEED_TIME = 7, CHAT_TIME = 11, FADE = 0.6, seq = 0,
    chat = { open = false } }
P.UI = UI
-- accent colours per kind of message
UI.KIND = {
    info = { 1.00, 0.80, 0.20 }, chat = { 0.35, 0.80, 1.00 }, warn = { 1.00, 0.35, 0.30 }, ping = { 1.00, 0.30, 0.25 },
    cp = { 0.40, 0.90, 0.45 }, join = { 0.40, 0.90, 0.45 }, leave = { 0.60, 0.60, 0.65 }, me = { 0.75, 0.75, 0.80 },
}
UI.PHRASES = { "Come here!", "Wait for me!", "Help!", "Follow me!", "Go ahead, I follow", "Over here!", "Thanks!", "Sorry!" }
P.CHAT_PHRASES = UI.PHRASES

local function popup_fallback(msg)
    table.insert(Popup.list, 1, { text = msg, t = now() })
    while #Popup.list > POPUP_MAX do table.remove(Popup.list) end
    Popup.dirty = true
end

-- msg: text; kind: key of UI.KIND (default info); name: sender shown in front in the accent colour
local function popup(msg, kind, name)
    if not ENABLE_POPUPS then return end
    log("popup: %s%s", name and (name .. ": ") or "", msg)
    if UI.state == "off" then
        popup_fallback(name and (name .. ": " .. msg) or msg)
        return
    end
    table.insert(UI.feed, { text = tostring(msg), kind = UI.KIND[kind] and kind or "info", name = name, t = now(), new = true })
    while #UI.feed > UI.FEED_MAX do table.remove(UI.feed, 1) end
    UI.dirty = true
end
P.popup = popup
P.popups_tick = function() return popups_tick() end
P.chat_is_open = function() return UI.chat.open end

-- widget helpers -----------------------------------------------------------
function UI.cls(n)
    UI.classes = UI.classes or {}
    local c = UI.classes[n]
    if not (c and valid(c)) then c = StaticFindObject("/Script/UMG." .. n); UI.classes[n] = c end
    return c
end
function UI.new(cls)
    UI.seq = UI.seq + 1
    return StaticConstructObject(UI.cls(cls), UI.tree, FName(("PoppyCoopUI_%s_%d"):format(cls, UI.seq)))
end
local function lin(c, a) return { R = c[1], G = c[2], B = c[3], A = a or 1 } end
function UI.text(s, size, col, bold)
    local t = UI.new("TextBlock")
    t:SetText(FText(s or ""))
    -- (SetFont with a table fails in UE4SS 3.0.1; the widget isn't built yet, so writing the struct in place is
    -- enough - it is applied when the widget goes to the viewport)
    pcall(function() t.Font.Size = size or 15 end)
    if bold then pcall(function() t.Font.TypefaceFontName = FName("Bold") end) end
    pcall(function() t:SetShadowOffset({ X = 1, Y = 1 }); t:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 }) end)
    -- colour also written in place (SetColorAndOpacity with a table leaves it transparent in UE4SS 3.0.1)
    col = col or { 1, 1, 1 }
    pcall(function()
        local c = t.ColorAndOpacity.SpecifiedColor
        c.R, c.G, c.B, c.A = col[1], col[2], col[3], 1
    end)
    return t
end
function UI.box(content, pad, alpha)
    local b = UI.new("Border")
    b:SetBrushColor({ R = 0.01, G = 0.01, B = 0.02, A = alpha or 0.85 })
    pad = pad or { 12, 6, 14, 6 }
    b:SetPadding({ Left = pad[1], Top = pad[2], Right = pad[3], Bottom = pad[4] })
    if content then b:SetContent(content) end
    -- 1.7.7: boxes must not catch mouse clicks over the game's own menus (UMG default is Visible = hit-testable);
    -- the chat panel switches itself back to Visible while it is open
    pcall(function() b:SetVisibility(3) end)   -- HitTestInvisible
    return b
end
function UI.bar(col)
    local b = UI.new("Border")
    b:SetBrushColor(lin(col, 1))
    b:SetPadding({ Left = 2, Top = 0, Right = 2, Bottom = 0 })
    pcall(function() b:SetVisibility(3) end)
    return b
end
-- canvas slot: anchor (ax, ay) of the screen, alignment (px, py) of the widget, offset in slate units
function UI.place(w, ax, ay, px, py, x, y)
    local s = UI.canvas:AddChildToCanvas(w)
    local a = s.LayoutData.Anchors          -- in place: SetAnchors with a table is ignored
    a.Minimum.X, a.Minimum.Y, a.Maximum.X, a.Maximum.Y = ax, ay, ax, ay
    s:SetAlignment({ X = px, Y = py })
    s:SetPosition({ X = x, Y = y })
    s:SetAutoSize(true)
    return s
end
function UI.vadd(vbox, w, top)
    local s = vbox:AddChildToVerticalBox(w)
    pcall(function() s:SetPadding({ Left = 0, Top = top or 0, Right = 0, Bottom = 0 }) end)
    pcall(function() s:SetHorizontalAlignment(1) end)     -- left
    return s
end
function UI.hadd(hbox, w, left)
    local s = hbox:AddChildToHorizontalBox(w)
    pcall(function() s:SetPadding({ Left = left or 0, Top = 0, Right = 0, Bottom = 0 }) end)
    pcall(function() s:SetVerticalAlignment(0) end)       -- fill (bar as tall as the text box)
    return s
end
function UI.vis(w, on) pcall(function() w:SetVisibility(on and 4 or 1) end) end   -- 4 = SelfHitTestInvisible, 1 = Collapsed

-- build the whole overlay once per world (the viewport drops widgets on level change)
function UI.build()
    local pc = Game.pc
    if not valid(pc) then return false end
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    -- 1.8.0 Chapter 3: our widget belongs to the game instance and survives a level change - the old one stayed
    -- on screen under the new one (a second, frozen minimap / feed; seen with the big map open). Take every
    -- earlier one off the screen first (FindAllOf only lists live objects; plain UserWidget = only ours).
    if P.CHAPTER == 3 then
        for _, ow in ipairs(FindAllOf("UserWidget") or {}) do
            pcall(function()
                if not ow:IsValid() then return end
                local tr = ow.WidgetTree
                if tr and tr:IsValid() and tr:GetFName():ToString() == "PoppyCoopUITree" and ow:IsInViewport() then
                    ow:RemoveFromParent()
                end
            end)
        end
    end
    local w = wbl:Create(pc, UI.cls("UserWidget"), pc)
    if not valid(w) then error("no widget") end
    UI.tree = StaticConstructObject(UI.cls("WidgetTree"), w, FName("PoppyCoopUITree"))
    w.WidgetTree = UI.tree
    UI.canvas = UI.new("CanvasPanel")
    UI.tree.RootWidget = UI.canvas
    UI.vis(UI.canvas, true)
    -- feed: left edge, a bit above the middle
    UI.feedbox = UI.new("VerticalBox")
    UI.place(UI.feedbox, 0, 0.30, 0, 0, 24, 0)
    UI.rows = {}
    for i = 1, UI.FEED_MAX do
        local row = UI.new("HorizontalBox")
        local bar = UI.bar(UI.KIND.info)
        local inner = UI.new("HorizontalBox")
        local name = UI.text("", 15, { 1.0, 0.86, 0.45 }, true)
        local msg = UI.text("", 15, { 0.95, 0.95, 0.95 })
        pcall(function() msg.WrapTextAt = 460 end)     -- property (no setter in 4.27)
        UI.hadd(inner, name, 0)
        UI.hadd(inner, msg, 0)
        local box = UI.box(inner)
        UI.hadd(row, bar, 0)
        UI.hadd(row, box, 0)
        UI.vadd(UI.feedbox, row, i == 1 and 0 or 5)
        UI.vis(row, false)
        UI.rows[i] = { row = row, bar = bar, name = name, msg = msg }
    end
    -- status panel: top right
    UI.statbox = UI.new("VerticalBox")
    UI.stat_title = UI.text("PoppyCoop", 17, UI.KIND.info, true)
    UI.vadd(UI.statbox, UI.stat_title, 0)
    UI.stat_lines = {}
    for i = 1, 11 do
        local t = UI.text("", 14, { 0.92, 0.92, 0.92 })
        UI.vadd(UI.statbox, t, i == 1 and 6 or 2)
        UI.stat_lines[i] = t
    end
    UI.stat = UI.box(UI.statbox, { 16, 10, 18, 12 }, 0.82)
    UI.place(UI.stat, 1, 0, 1, 0, -24, 24)
    UI.vis(UI.stat, false)
    do local okr, er = pcall(UI.radar_build); if not okr then log("minimap build failed: %s", tostring(er)) end end
    -- chat menu: left, below the feed
    local cv = UI.new("VerticalBox")
    UI.vadd(cv, UI.text("CHAT", 18, UI.KIND.chat, true), 0)
    for i, ph in ipairs(UI.PHRASES) do
        local h = UI.new("HorizontalBox")
        UI.hadd(h, UI.text(tostring(i), 15, UI.KIND.chat, true), 0)
        UI.hadd(h, UI.text(ph, 15, { 0.95, 0.95, 0.95 }), 12)
        UI.vadd(cv, h, i == 1 and 8 or 3)
    end
    UI.input = UI.new("EditableTextBox")
    pcall(function() UI.input:SetHintText(FText("Type a message...")) end)
    if not UE.v5 then pcall(function() UI.input.WidgetStyle.Font.Size = 15 end) end   -- in place (UE5 style differs)
    -- typed text: the default is dark (almost the panel colour) - light, written in place before AddToViewport.
    -- UE4 (Chapter 2, Chapter 1 v1.1/4.27) colours it with ForegroundColor, UE5 with TextStyle.ColorAndOpacity.
    -- (1.8.8: by engine, not chapter - a UE4 Chapter 1 has no TextStyle: that read failed, see UE above)
    local function light(c) c.R, c.G, c.B, c.A = 0.96, 0.96, 0.96, 1 end
    local st = UI.input.WidgetStyle
    if not UE.v5 then
        pcall(function() light(st.ForegroundColor.SpecifiedColor) end)
    else
        pcall(function() light(st.TextStyle.ColorAndOpacity.SpecifiedColor) end)
        pcall(function() light(st.ForegroundColor.SpecifiedColor) end)
    end
    pcall(function() local b = st.BackgroundColor.SpecifiedColor; b.R, b.G, b.B, b.A = 0.12, 0.12, 0.15, 1 end)
    local inbox = UI.new("SizeBox")
    pcall(function() inbox:SetWidthOverride(380) end)
    inbox:SetContent(UI.input)
    UI.vadd(cv, inbox, 10)
    UI.vadd(cv, UI.text("1-8 quick message  |  Enter send  |  Esc close  |  /help", 12, { 0.65, 0.65, 0.7 }), 6)
    UI.chatpanel = UI.box(cv, { 16, 12, 18, 12 }, 0.86)
    UI.place(UI.chatpanel, 0, 0.52, 0, 0, 24, 0)
    UI.vis(UI.chatpanel, false)
    UI.vis(w, true)
    w:AddToViewport(60)
    UI.widget, UI.wbl = w, wbl
    UI.world = try(function() return UEHelpers.GetWorld():GetAddress() end)
    UI.dirty = true
    return true
end

-- forget every widget we made (they belong to a world that is going away); UI.ensure builds new ones
function UI.drop()
    UI.widget, UI.canvas, UI.chatpanel, UI.feedbox, UI.input, UI.tree = nil, nil, nil, nil, nil, nil
    UI.stat, UI.statbox, UI.stat_lines, UI.stat_title = nil, nil, nil, nil
    UI.rows, UI.world, UI.dirty = {}, nil, true
    UI.radar = nil
    if UI.mapcam_drop then UI.mapcam_drop() end
    if UI.chat then UI.chat.open = false end
end
table.insert(Handlers.unload, function() UI.drop() end)

function UI.ensure()
    if UI.state == "off" then return false end
    local world = UEHelpers.GetWorld()
    local waddr = valid(world) and try(function() return world:GetAddress() end)
    -- the world changed (respawn / Load Game): the old widgets died with it. Never touch them again - even
    -- IsValid() on a freed widget crashes the game (UE4SS +0x67881f). Compare the world FIRST.
    if UI.widget and UI.world ~= waddr then UI.drop() end
    if UI.widget and valid(UI.widget) and try(function() return UI.widget:IsInViewport() end) then return true end
    if not valid(Game.pc) then return false end
    if UI.next_try and now() < UI.next_try then return false end
    UI.next_try = now() + 2
    if UI.chat.open then UI.chat.open = false end
    local ok, err = pcall(UI.build)
    if ok and err then
        if UI.state == "new" then log("chat/message UI ready") end
        UI.state = "on"
        return true
    end
    UI.fails = (UI.fails or 0) + 1
    log("UI build failed (%d): %s", UI.fails, tostring(err))
    if UI.fails >= 3 then
        UI.state = "off"
        log("UI off - using floating text")
        for _, e in ipairs(UI.feed) do popup_fallback(e.name and (e.name .. ": " .. e.text) or e.text) end
    end
    return false
end

function UI.feed_tick(t)
    for i = #UI.feed, 1, -1 do
        local e = UI.feed[i]
        if t - e.t > (e.kind == "chat" and UI.CHAT_TIME or UI.FEED_TIME) then table.remove(UI.feed, i); UI.dirty = true end
    end
    for i = 1, UI.FEED_MAX do
        local r, e = UI.rows[i], UI.feed[i]
        if UI.dirty then
            UI.vis(r.row, e ~= nil)
            if e then
                local col = UI.KIND[e.kind]
                pcall(function() r.bar:SetBrushColor(lin(col, 1)) end)
                pcall(function() r.name:SetText(FText(e.name and (e.name .. "  ") or "")) end)
                pcall(function() r.msg:SetText(FText(e.text)) end)
            end
        end
        if e then
            local left = (e.kind == "chat" and UI.CHAT_TIME or UI.FEED_TIME) - (t - e.t)
            local op = math.max(0, math.min(1, left / UI.FADE, (t - e.t) / 0.15))
            if r.op ~= op then r.op = op; pcall(function() r.row:SetRenderOpacity(op) end) end
        end
    end
    UI.dirty = false
end

-- status panel (F11): title + lines, shown for 8 s; pressing again hides it
function P.ui_status(title, lines)
    if UI.state == "off" or not UI.ensure() then
        popup(title)
        for _, l in ipairs(lines) do popup(l) end
        return
    end
    if UI.stat_until and now() < UI.stat_until then UI.stat_until = 0; UI.vis(UI.stat, false); return end
    pcall(function() UI.stat_title:SetText(FText(title)) end)
    for i, t in ipairs(UI.stat_lines) do
        UI.vis(t, lines[i] ~= nil)
        if lines[i] then pcall(function() t:SetText(FText(lines[i])) end) end
    end
    UI.vis(UI.stat, true)
    UI.stat_until = now() + 8
end

-- chat menu --------------------------------------------------------------------
function UI.input_mode(ui)
    local pc, wbl = Game.pc, UI.wbl
    if not (valid(pc) and wbl) then return end
    -- (Chapter 1 and 3-5 run on UE5, where both functions have an extra bFlushInput parameter; only Chapter 2
    -- is UE4. 1.7.8: was "Chapter 1 only" - in Chapter 3 every chat open/close failed, ~150 engine errors in a
    -- few minutes, and the game crashed inside UE4SS)
    local ue5 = UE.v5                 -- 1.8.8: by engine (Chapter 1 v1.1 / 4.27 are UE4: no bFlushInput)
    if ui then
        if ue5 then pcall(function() wbl:SetInputMode_UIOnlyEx(pc, UI.input, 0, false) end)
        else pcall(function() wbl:SetInputMode_UIOnlyEx(pc, UI.input, 0) end) end
        pcall(function() UI.input:SetKeyboardFocus() end)
    else
        -- 1.7.7: leave the input mode alone while the game's pause/options menu is open (GameOnly took the
        -- mouse away from it)
        local paused = false
        pcall(function()
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            paused = gs:IsGamePaused(pc) == true
        end)
        if paused then return end
        if ue5 then pcall(function() wbl:SetInputMode_GameOnly(pc, false) end)
        else pcall(function() wbl:SetInputMode_GameOnly(pc) end) end
    end
end
function UI.chat_text()
    local s = try(function() return UI.input:GetText():ToString() end)
    return type(s) == "string" and s or ""
end
function UI.chat_set_open(on)
    local c = UI.chat
    if on == c.open then return end
    if on and not UI.ensure() then return end
    c.open = on
    UI.vis(UI.chatpanel, on)
    pcall(function() UI.input:SetText(FText("")) end)
    c.opened_at = now()
    UI.input_mode(on)
end
-- send what was picked/typed (P.chat_send is set by main.lua: sends the event and shows "you: ...")
function UI.chat_tick()
    local c = UI.chat
    if not c.open then return end
    if not (UI.widget and valid(UI.widget)) then c.open = false; return end
    local s = UI.chat_text()
    -- the key that opened the menu may land in the box as a letter
    if now() - c.opened_at < 0.25 and #s <= 1 and not s:match("%d") then
        if s ~= "" then pcall(function() UI.input:SetText(FText("")) end) end
        return
    end
    local d = tonumber(s:match("^([1-8])$") or "")
    if d then
        UI.chat_set_open(false)
        if P.chat_send then pcall(P.chat_send, d, nil) end
        return
    end
    if c.enter then
        c.enter = false
        s = s:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
        UI.chat_set_open(false)
        if s ~= "" and P.chat_send then pcall(P.chat_send, nil, s:sub(1, 120)) end
    elseif c.esc then
        UI.chat_set_open(false)
    end
    c.enter, c.esc = false, false
end
-- keys: chat key toggles (main.lua), Enter / Escape are bound here
P.chat_toggle = function() UI.chat.want = true end
pcall(function() RegisterKeyBind(Key.RETURN, function() if UI.chat.open then UI.chat.enter = true end end) end)
pcall(function() RegisterKeyBind(Key.ESCAPE, function() if UI.chat.open then UI.chat.esc = true end end) end)

local function popup_actor(i)
    local a = Popup.actors[i]
    if a and valid(a) then return a end
    if Popup.off then return nil end
    Popup.cls = Popup.cls or try(StaticFindObject, "/Script/Engine.TextRenderActor")
    local world = UEHelpers.GetWorld()
    if not valid(Popup.cls) or not valid(world) then return nil end
    a = try(function() return world:SpawnActor(Popup.cls, { X = 0, Y = 0, Z = -100000 }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    if not valid(a) then Popup.off = true; log("popups unavailable (could not create text)"); return nil end
    pcall(function()
        local t = a.TextRender
        t:SetHorizontalAlignment(1)
        t:SetWorldSize(1.05)
        t:SetTextRenderColor({ R = 255, G = 214, B = 40, A = 255 })
        a:SetActorEnableCollision(false)
    end)
    Popup.actors[i] = a
    return a
end

local function popups_tick_fallback()
    if Popup.off then return end
    local t = now()
    for i = #Popup.list, 1, -1 do if t - Popup.list[i].t > POPUP_TIME then table.remove(Popup.list, i); Popup.dirty = true end end
    local pcm = Game.pc and try(function() return Game.pc.PlayerCameraManager end)
    local loc = valid(pcm) and try(function() return pcm:GetCameraLocation() end)
    local rot = loc and try(function() return pcm:GetCameraRotation() end)
    for i = 1, POPUP_MAX do
        local e = Popup.list[i]
        local a = (e or Popup.actors[i]) and popup_actor(i)
        if a then
            pcall(function()
                if Popup.dirty then
                    if FText then a.TextRender:K2_SetText(FText(e and e.text or "")) end
                    a:SetActorHiddenInGame(e == nil)
                end
                if e and loc and rot then
                    -- 30 cm in front of the eye, stacked downward from the top of the view
                    local cp, sp = math.cos(math.rad(rot.Pitch)), math.sin(math.rad(rot.Pitch))
                    local cy, sy = math.cos(math.rad(rot.Yaw)), math.sin(math.rad(rot.Yaw))
                    local fx, fy, fz = cp * cy, cp * sy, sp                  -- forward
                    local ux, uy, uz = -sp * cy, -sp * sy, cp                -- up
                    local d, up = 30, 9.5 - (i - 1) * 1.6
                    a:K2_SetActorLocationAndRotation({ X = loc.X + fx * d + ux * up, Y = loc.Y + fy * d + uy * up, Z = loc.Z + fz * d + uz * up },
                        { Pitch = -rot.Pitch, Yaw = rot.Yaw + 180, Roll = 0 }, false, {}, true)
                end
            end)
        end
    end
    Popup.dirty = false
end

-- minimap (radar) -------------------------------------------------------------------------------------------
-- 1.7.7: optional (launcher switch "Minimap", key N toggles): top right, you in the middle; since 1.7.8 the map
-- stays north-up and you are a triangle pointing where you look. Friends are dots in their colour with name, distance and height difference (+/- metres);
-- outside the range they stick to the edge. Pings show as a red "!". Widgets only - nothing in the world.
-- 1.7.8: dots / arrow 30 per second, picture 15 per second (4 per second looked like 5 fps lag);
-- big map ~80 % of the screen height (BIG = half its size in slate units, 1080 units = screen height)
-- ranges = world units from the centre to the edge (1.7.8: big map 80 m -> 35 m: at 80 m the building was a
-- small island in a black square)
-- Chapter 2: the picture is taken in turns into STACK pictures that lie on top of each other (opacity 1, 1/2,
-- 1/3, 1/4 = their average). Its dithered materials need the game's temporal AA, which a capture doesn't have:
-- one picture alone is full of coloured dots that change every time; the average evens them out.
UI.MAP_STACK = 1
-- (the dots turned out to be a fixed pattern, not flicker - stacking didn't help; Chapter 2 renders at twice the
-- size with mip maps instead, so the picture is averaged down when it is drawn)
UI.MAP_RT_CH2 = 1024
-- friend triangle colours (the launcher's body colours)
UI.TRI_COLORS = { "yellow", "orange", "red", "pink", "purple", "green", "teal", "blue" }
UI.RADAR = { R = 110, RANGE = 1200, X = -24, Y = 24, MAX = 8, HZ = 1 / 30,
    BIG = 430, BIG_RANGE = 3500, CAP_HZ = 1 / 15, UP = 240, FLOOR_STEP = 250, FLOOR_WAIT = 1.5, MAX_RANGE = 20000, BIG_OPACITY = 0.8, RT = 1024 }   -- 1.7.8: RT 512 -> 1024 + mip maps (sharper big map)
-- 1.7.9: launcher map options (config map_hz = pictures per second, map_res = picture size)
do
    local hz, res = tonumber(Cfg.map_hz), tonumber(Cfg.map_res)
    if hz == 15 or hz == 30 or hz == 60 then UI.RADAR.CAP_HZ = 1 / hz; UI.RADAR.HZ = math.min(UI.RADAR.HZ, 1 / hz) end
    if res == 512 or res == 1024 or res == 2048 then UI.MAP_RT_CH2 = res; UI.RADAR.RT = res end
end
-- the map picture: a camera looking straight down from just above your head (ceilings above you are not in
-- the picture), orthographic, the lit picture brightened (colour gain) so dark areas stay readable.
-- One camera for both maps: it films the small or the big area, whichever is shown, 4 times a second.
local MapCam = {}
function MapCam.drop()
    MapCam.cap, MapCam.comp, MapCam.rt, MapCam.world, MapCam.rts = nil, nil, nil, nil, nil
    MapCam.hidden, MapCam.blend, MapCam.hide_at, MapCam.fogs = {}, {}, nil, {}
    MapCam.vlights, MapCam.vnear, MapCam.vnear_at = {}, {}, nil
    MapCam.ae_want = true                           -- new world: measure the brightness again
    if MapCam.m3 then MapCam.m3.drop() end         -- Chapter 3 floor plan: its render targets / holders too
end
-- 1.8.0: Chapter 3 has no camera picture (captures crash it): an explored floor plan from traces instead
-- (coop_map3.lua; drawn with a canvas into render targets, shown in the same map views)
if P.CHAPTER == 3 then
    local okm, m3 = pcall(require, "coop_map3")
    if okm and type(m3) == "table" then MapCam.m3 = m3 else log("map: Chapter 3 floor plan not loaded: %s", tostring(m3)) end
end
-- 1.7.8: things the map camera must not show (only for the camera - the game still draws them):
-- * meshes with a translucent / additive material: the levels' fog and colour boxes ("FogDense", "FOGCAVE",
--   "ColorFade_HoleFade" ...) - huge boxes around rooms that came out as white / blue plates over the map
-- * lamps: small actors that own a light (their glowing lamp mesh was a bright spot; the light itself stays)
-- One pass over the level (~1 ms per 50 actors), when the camera starts, after areas streamed in and every 5 min.
-- (A material that isn't valid must not be touched: calling into it hung the game.)
MapCam.hidden, MapCam.blend, MapCam.fogs, MapCam.vlights, MapCam.vnear = {}, {}, {}, {}, {}
-- 1.7.8: Chapter 2 auto brightness (like the eye adaptation in the game): 16 pixels of the picture are read and
-- the colour gain moves towards a mid brightness of the lit parts (black = outside the level, not counted). One
-- fixed gain was too dark in dark rooms and too glaring in the Game Station.
-- 1.7.10: reading a pixel makes the game wait for the graphics card (~20 ms each time, measured in Chapter 2).
-- 1.7.9 read one pixel with every map picture (15 per second): ~4 ms per frame on average and lag spikes on slower
-- PCs (Discord #bugs "ch2 random lag spikes"). Now it measures only when MapCam.ae_want is set: when the camera
-- starts (new world), after areas streamed in and when the big map opens - one read batch, one short wait.
MapCam.AE = { TARGET = 55, MIN = 1.2, MAX = 5 }
MapCam.ae_want = true
function MapCam.auto_gain(comp)
    if not MapCam.ae_want then return end
    MapCam.ae_want = false
    local A = MapCam.AE
    local krl = MapCam.krl or StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    MapCam.krl = krl
    local w, rt = UEHelpers.GetWorld(), MapCam.rt
    local size = UI.MAP_RT_CH2
    local sum, n = 0, 0
    for k = 0, 15 do                                -- (the first read waits for the GPU, the others don't)
        local i, j = k % 4 + 1, math.floor(k / 4) + 1
        local px = krl:ReadRenderTargetPixel(w, rt, math.floor(size * (i - 0.5) / 4), math.floor(size * (j - 0.5) / 4))
        local v = ((px.R or 0) + (px.G or 0) + (px.B or 0)) / 3
        if v > 6 then sum, n = sum + v, n + 1 end
    end
    if n < 3 then return end
    local g = MapCam.tint or 3
    MapCam.tint = math.max(A.MIN, math.min(A.MAX, g * (A.TARGET / math.max(sum / n, 4)) ^ 0.6))
end
-- Chapter 2: raw base colour picture -> opaque shown picture (cleared black, raw added on top, brightened)
function MapCam.composite()
    local krl = MapCam.krl or StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    MapCam.krl = krl
    local w, rt, raw = UEHelpers.GetWorld(), MapCam.rt, MapCam.raw
    if not (valid(rt) and valid(raw)) then return end
    krl:ClearRenderTarget2D(w, rt, { R = 0, G = 0, B = 0, A = 1 })
    -- three DIFFERENT out tables (1.7.9): one table passed twice made UE4SS fail now and then with
    -- "Ref was not table" (not catchable) - found in Chapter 3, same call here. The canvas lands in the 1st.
    local cv, cv2, cv3 = {}, {}, {}
    krl:BeginDrawCanvasToRenderTarget(w, rt, cv, cv2, cv3)
    if not cv.Canvas and cv3.Canvas then cv = cv3 end
    local T, N = MapCam.tint or 3, UI.MAP_RT_CH2
    pcall(function()
        -- (Chapter 3, level change: BeginDraw gave no canvas -> "member function on nullptr", not catchable)
        if not (cv.Canvas and cv.Canvas:IsValid()) then return end
        cv.Canvas:K2_DrawTexture(raw, { X = 0, Y = 0 }, { X = N, Y = N }, { X = 0, Y = 0 }, { X = 1, Y = 1 },
            { R = T, G = T, B = T, A = 1 }, 3, 0, { X = 0.5, Y = 0.5 })   -- 3 = additive: the alpha stays 1
    end)
    krl:EndDrawCanvasToRenderTarget(w, cv)
end
-- the lamps near you (once a second): only these are touched around each capture
function MapCam.near_lights(me, width)
    local t = now()
    if MapCam.vnear_at and t - MapCam.vnear_at < 1 then return MapCam.vnear end
    MapCam.vnear_at = t
    local out, R = {}, width * 0.75 + 1500
    for _, e in ipairs(MapCam.vlights) do
        if math.abs(e.x - me.X) < R and math.abs(e.y - me.Y) < R then out[#out + 1] = e end
    end
    MapCam.vnear = out
    return out
end
function MapCam.hide_scan(comp)
    local t0, n = os.clock(), 0
    local hidden, blend = MapCam.hidden, MapCam.blend
    local function hide(a)
        comp:HideActorComponents(a, true); n = n + 1
    end
    for _, a in ipairs(FindAllOf("StaticMeshActor") or {}) do
        pcall(function()
            local k = a:GetAddress()
            if hidden[k] ~= nil then return end
            hidden[k] = false
            local smc = a.StaticMeshComponent           -- (Chapter 3: a call on a null object can't be caught)
            if not (smc and smc:IsValid()) then return end
            local mi = smc:GetMaterial(0)
            if not mi or not mi:IsValid() then return end
            local mk = mi:GetAddress()
            local b = blend[mk]
            if b == nil then
                local base = mi:GetBaseMaterial()
                b = (base and base:IsValid()) and (tonumber(base.BlendMode) or 0) or 0
                blend[mk] = b
            end
            if b >= 2 then hidden[k] = true; hide(a) end
        end)
    end
    for _, cn in ipairs({ "PointLightComponent", "SpotLightComponent", "RectLightComponent" }) do
        for _, c in ipairs(FindAllOf(cn) or {}) do
            pcall(function()
                local o = c:GetOwner()
                if not o or not o:IsValid() then return end
                local k = o:GetAddress()
                if hidden[k] ~= nil then return end
                hidden[k] = false
                -- lamp blueprints by name ("LongLight" ceiling tubes are 4 m long), anything else only when small
                local cls = (o:GetClass():GetFName():ToString() or ""):lower()
                local lampish = cls:find("light", 1, true) or cls:find("lamp", 1, true)
                local org, ext = {}, {}
                o:GetActorBounds(false, org, ext, false)
                local small = (ext.X or 1e9) < 300 and (ext.Y or 1e9) < 300 and (ext.Z or 1e9) < 300
                if lampish or small then hidden[k] = true; hide(o) end
            end)
        end
    end
    -- lamps with volumetric scattering (light in the fog): from above each one was a big glowing ball (CH2
    -- ceiling lamps use 5x). Kept by path - streamed levels can free them; switched off only for the capture.
    -- (only lights not seen before: the full pass took ~75 ms every time)
    for _, cn in ipairs(MapCam.SCATTER_OFF and { "PointLightComponent", "SpotLightComponent", "RectLightComponent" } or {}) do
        for _, c in ipairs(FindAllOf(cn) or {}) do
            pcall(function()
                local k = "v" .. c:GetAddress()
                if hidden[k] ~= nil then return end
                hidden[k] = false
                local v = tonumber(c.VolumetricScatteringIntensity) or 0
                if v > 0.01 then
                    local l = c:K2_GetComponentLocation()          -- (lamps don't move: position kept for the near check)
                    MapCam.vlights[#MapCam.vlights + 1] = { path = c:GetFullName():match("^%S+ (.+)$"), v = v, x = l.X, y = l.Y }
                end
            end)
        end
    end
    MapCam.vnear_at = nil
    local ms = (os.clock() - t0) * 1000
    if n > 0 or ms > 8 then log("map camera: %d fog boxes / lamps hidden, %d glowing lights (%.0f ms)", n, #MapCam.vlights, ms) end
end
-- show the camera pictures in a map view (its stacked images); opacity on the whole stack
function MapCam.bind(v, op)
    if not v or not MapCam.rts or MapCam.failed then return end
    for k, img in ipairs(v.imgs) do
        pcall(function() img:SetBrushResourceObject(MapCam.rts[k] or MapCam.rt) end)
    end
    pcall(function() v.pic:SetRenderOpacity(op) end)
end
table.insert(Handlers.unload, MapCam.drop)
UI.mapcam_drop = MapCam.drop
-- the map picture off for this session (radar dots and pings stay): the last picture is hidden, not left frozen
function MapCam.off(why)
    if MapCam.failed then return end
    MapCam.failed = true
    log("map camera: %s - map picture off (radar dots only)", tostring(why))
    for _, v in ipairs({ UI.radar and UI.radar.small, UI.radar and UI.radar.big }) do
        if v and v.pic then pcall(function() v.pic:SetRenderOpacity(0) end) end
    end
end
function MapCam.new_rt(krl, world)
    local N = UI.MAP_RT_CH2
    -- parameter count per engine: Chapter 2 (UE4) and Chapter 3 (UE 5.1, checked in its PDB: no bSupportUAVs)
    -- have 6, Chapter 1 (newer UE5) 7. (1.7.9: Chapter 3 got 7 -> an error that can't be caught there, every frame)
    -- (1.8.8: by engine: UE 5.2+ = 7, UE4 Chapter 1 builds (4.26 / 4.27) = 6 like Chapter 2)
    if UE.rt7 then
        return krl:CreateRenderTarget2D(world, N, N, 2, { R = 0, G = 0, B = 0, A = 1 }, false, false)
    end
    return krl:CreateRenderTarget2D(world, N, N, 2, { R = 0, G = 0, B = 0, A = 1 }, false)
end
function MapCam.ensure()
    -- Chapter 3 (tested 2026-11-28): every SceneCapture2D CaptureScene - ortho or perspective, base colour or lit,
    -- even one picture per 2 s - crashes the render thread after a few to ~50 pictures (ACCESS_VIOLATION, the game
    -- hangs in the crash handler). Radar dots only there.
    if P.CHAPTER == 3 then MapCam.off("Chapter 3: scene captures crash the game"); return false end
    local world = UEHelpers.GetWorld()
    local wa = valid(world) and try(function() return world:GetAddress() end)
    if MapCam.cap and MapCam.world == wa then return true end
    MapCam.drop()
    if MapCam.failed or not wa then return false end
    -- Chapter 3: pcall can't catch UE4SS's own errors (a wrong engine call ends the whole Lua callback - the chat
    -- and messages too). The flag stays set when the setup below never came back: the map picture is then off for
    -- the session (radar dots only) instead of failing every frame.
    if MapCam.ens_try then
        MapCam.ens_try = nil
        MapCam.off("the setup broke off last time")
        return false
    end
    MapCam.ens_try = true
    local ok, err = pcall(function()
        local krl = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
        local rts = {}
        for k = 1, UI.MAP_STACK do
            local rt
            -- (no mip maps: the canvas copy doesn't update them - the small map read black ones)
            rt = MapCam.new_rt(krl, world)
            if not valid(rt) then error("no render target") end
            rts[k] = rt
        end
        local rt = rts[1]
        -- 1.7.8: Chapter 2 draws the map from the surfaces' own colours (no light, fog, glow or noise):
        -- an orthographic "base colour" capture into a raw picture (it has no alpha = invisible as is), copied
        -- each time onto an opaque one with additive blending and a brightness factor (canvas) - that one is shown
        -- (since 1.7.8 also Chapter 1: its dark corridors - flashlight parts, Huggy chase - were black on the map)
        MapCam.unlit = true
        if MapCam.unlit then
            MapCam.raw = MapCam.new_rt(krl, world)
            if not valid(MapCam.raw) then error("no raw render target") end
            MapCam.tint = MapCam.tint or 3
        end
        local cls = StaticFindObject("/Script/Engine.SceneCapture2D")
        local cap = world:SpawnActor(cls, { X = 0, Y = 0, Z = 0 }, { Pitch = -90, Yaw = 0, Roll = 0 })
        if not valid(cap) then error("no capture actor") end
        local c = cap.CaptureComponent2D
        -- Chapter 1 (UE5): orthographic from just above your head. Chapter 2 (UE4): its orthographic captures
        -- come out black (no light), so a perspective camera high above you whose near clip plane cuts away
        -- everything more than UP above you (the ceilings) - lit, but brightened a lot more
        MapCam.persp = false
        c.ProjectionType = MapCam.persp and 0 or 1
        c.OrthoWidth = UI.RADAR.RANGE * 2
        if MapCam.persp then c.FOVAngle = 2 * math.deg(math.atan(4 / 3)) end   -- 106 deg: height = 3/4 of the range
        -- SCS_FinalColorLDR: the lit picture (base colour alone writes alpha 0 = an invisible image); brightened
        -- in the widget (ColorAndOpacity > 1) so dark rooms stay readable
        c.CaptureSource = MapCam.unlit and 7 or 2      -- 7 = SCS_BaseColor
        -- (UE5: else large areas came out black; Chapter 3's UE 5.1 doesn't have it)
        if P.CHAPTER ~= 3 then pcall(function() c.bAutoCalculateOrthoPlanes = true end) end
        -- brighter and a bit more contrast (exposure settings are ignored by captures; colour gain works)
        pcall(function()
            local pp = c.PostProcessSettings
            -- (Chapter 2: 6 washed the rooms out to white; 1.3 was too dark; with the 1024 + mip map picture the
            -- noise is gone, so 2.6 - tested 2026-11-28)
            local gain = MapCam.persp and 2.6 or 1.7
            pp.bOverride_ColorGain = true; local g = pp.ColorGain; g.X, g.Y, g.Z, g.W = gain, gain, gain, gain
            pp.bOverride_ColorGamma = true; local m = pp.ColorGamma; m.X, m.Y, m.Z, m.W = 1.2, 1.2, 1.2, 1.2
        end)
        if MapCam.persp then
            -- CH2: depth of field / bloom turned the top view into blurry light blobs (tested 2026-11-27)
            local pp = c.PostProcessSettings
            -- film grain / AO / SSR without a history made the coloured dots that changed with every picture
            for k, v in pairs({ BloomIntensity = 0, DepthOfFieldFstop = 32, DepthOfFieldFocalDistance = 100000,
                                DepthOfFieldScale = 0, MotionBlurAmount = 0, LensFlareIntensity = 0, VignetteIntensity = 0,
                                GrainIntensity = 0, GrainJitter = 0, AmbientOcclusionIntensity = 0,
                                ScreenSpaceReflectionIntensity = 0, SceneFringeIntensity = 0 }) do
                pcall(function() pp[P.nm("bOverride_" .. k)] = true; pp[k] = v end)
            end
        end
        pcall(function() c.PostProcessBlendWeight = 1 end)
        c.bCaptureEveryFrame = false
        c.bCaptureOnMovement = false
        c.TextureTarget = MapCam.unlit and MapCam.raw or rt
        MapCam.cap, MapCam.comp, MapCam.rt, MapCam.world = cap, c, rt, wa
        MapCam.rts, MapCam.idx = rts, 1
    end)
    MapCam.ens_try = nil
    if not ok then
        MapCam.fails = (MapCam.fails or 0) + 1
        log("map camera failed (%d): %s", MapCam.fails, tostring(err))
        if MapCam.fails >= 3 then MapCam.failed = true; log("map picture off - radar dots only") end
        return false
    end
    if UI.radar then MapCam.bind(UI.radar.small, 0.92); MapCam.bind(UI.radar.big, UI.RADAR.BIG_OPACITY) end
    log("map camera ready")
    return true
end
-- height of the first thing straight above you (ceiling), nil if nothing up to top_z
function MapCam.ceiling(pawn, me, top_z)
    MapCam.ksl = MapCam.ksl or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local ksl = MapCam.ksl
    if not valid(ksl) or not valid(pawn) then return nil end
    local hit = {}
    local ok = try(function() return ksl:LineTraceSingle(pawn, { X = me.X, Y = me.Y, Z = me.Z + 20 }, { X = me.X, Y = me.Y, Z = top_z },
        0, false, { pawn }, 0, hit, true, { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0) end)
    if ok == true and hit.ImpactPoint then return hit.ImpactPoint.Z end
    return nil
end
function MapCam.shoot(me, yawdeg, width)
    if not MapCam.ensure() then return end
    local cap, comp = MapCam.cap, MapCam.comp
    local pawn = Game.pawn
    local function go()
        -- busy for more than a second = the last capture never came back (Chapter 3: an engine error there
        -- can't be caught and ends the callback) -> the map picture is off instead of breaking every frame
        if MapCam.busy and os.clock() - (MapCam.busy_at or 0) > 1 then
            MapCam.busy = false
            MapCam.off("a capture broke off")
            return
        end
        if MapCam.cap ~= cap or MapCam.busy or MapCam.failed then return end
        MapCam.busy, MapCam.busy_at = true, os.clock()   -- (a capture can run game code that ticks us again)
        pcall(function()
            -- your own body / GrabPack hands are not in the picture (they covered the middle)
            if pawn ~= MapCam.hidden_pawn and valid(pawn) then
                MapCam.hidden_pawn = pawn
                pcall(function() comp:HideActorComponents(pawn, true) end)
            end
            -- 1.7.8: height from the ground you last stood on - a jump moved the camera up and showed things
            -- that were cut off before; now they are always in (UP 150 -> 240) and a jump changes nothing
            -- 1.7.8: the floor you are on, not your height: boxes, steps and jumps (up to FLOOR_STEP) don't move
            -- it; only staying FLOOR_STEP higher / lower for FLOOR_WAIT s (a real floor change) does
            local falling = try(function() return pawn.CharacterMovement:IsFalling() end)
            local C, t = UI.RADAR, now()
            local fz = MapCam.floor_z
            if not fz or math.abs(me.Z - fz) > 3000 then fz = me.Z; MapCam.floor_z, MapCam.floor_new = fz, nil  -- teleport / level change
            elseif not falling then
                if math.abs(me.Z - fz) > C.FLOOR_STEP then
                    local nw = MapCam.floor_new
                    if not nw or math.abs(nw.z - me.Z) > 60 then MapCam.floor_new = { z = me.Z, t = t }
                    elseif t - nw.t > C.FLOOR_WAIT then fz = me.Z; MapCam.floor_z, MapCam.floor_new = fz, nil end
                else
                    MapCam.floor_new = nil
                    if me.Z < fz then fz = me.Z; MapCam.floor_z = fz end   -- a little lower (ramp down): follow
                end
            end
            local gz = fz
            -- cut height: UP above the ground, but always below the ceiling over you (standing on a box or a
            -- shelf took the camera into the ceiling - the map showed the ceiling then)
            local cut = gz + UI.RADAR.UP
            local ceil = MapCam.ceiling(pawn, me, cut + 50)
            if ceil then cut = math.max(me.Z + 20, math.min(cut, ceil - 25)) end
            local z = cut
            if MapCam.persp then
                local h = width / 2 * 0.75                     -- height for a 106 deg view to cover the width
                z = cut + h
                comp.bOverride_CustomNearClippingPlane = true
                comp.CustomNearClippingPlane = math.max(10, h)  -- near plane = the cut height
            else
                comp.OrthoWidth = width
            end
            cap:K2_SetActorLocationAndRotation({ X = me.X, Y = me.Y, Z = z }, { Pitch = -90, Yaw = yawdeg, Roll = 0 }, false, {}, true)
            -- 1.7.10: the scan (~40 ms) ran every 60 s - a hitch a minute. Now: camera start, after areas streamed in
            -- (the quiet time ends; new fog boxes / lamps) and every 5 minutes. The brightness is measured then too.
            local quiet = P.quiet and P.quiet() or false
            if MapCam.was_quiet and not quiet then MapCam.hide_at, MapCam.ae_want = nil, true end
            MapCam.was_quiet = quiet
            if (not MapCam.hide_at or now() > MapCam.hide_at) and not quiet then
                MapCam.hide_at = now() + 300
                pcall(MapCam.hide_scan, comp)
            end
            if MapCam.rts and #MapCam.rts > 1 then
                MapCam.idx = MapCam.idx % #MapCam.rts + 1
                comp.TextureTarget = MapCam.rts[MapCam.idx]
            end
            -- their glow in the fog off for the capture only (CaptureScene sends the change first; the value is
            -- back before the game's own view is drawn); each one looked up by path again (could be gone)
            local off = {}
            -- (1.7.8: off - only for the old lit Chapter 2 picture; in Chapter 1 changing lights 15 times a second
            -- made the game lag badly)
            for _, e in ipairs(MapCam.SCATTER_OFF and MapCam.near_lights(me, width) or {}) do
                pcall(function()
                    local c = StaticFindObject(e.path)
                    if c and c:IsValid() then c:SetVolumetricScatteringIntensity(0); off[#off + 1] = { c, e.v } end
                end)
            end
            comp:CaptureScene()
            for _, o in ipairs(off) do pcall(function() o[1]:SetVolumetricScatteringIntensity(o[2]) end) end
            if MapCam.unlit then
                pcall(MapCam.composite)
                pcall(MapCam.auto_gain, comp)
            end
        end)
        MapCam.busy = false
    end
    -- after the world tick (late queue in main.lua), never from inside the player's tick: in Chapter 2 a capture
    -- from the tick ran the tick again and again until the Lua stack overflowed
    if P.late then P.late(go, "map capture") end
end

-- one map view (small radar or big map): background picture + you + friend dots with labels
local function map_view(cx, cy, R, n, big, ax, ay)
    ax, ay = ax or 1, ay or 0                       -- screen anchor the offsets are measured from
    local v = { cx = cx, cy = cy, R = R, dots = {}, pings = {}, all = {} }
    local size = R * 2 + (big and 0 or 20)
    local frame = UI.new("SizeBox")
    pcall(function() frame:SetWidthOverride(size); frame:SetHeightOverride(size) end)
    v.imgs = {}
    if UI.MAP_STACK > 1 then
        local ov = UI.new("Overlay")
        for k = 1, UI.MAP_STACK do
            local img = UI.new("Image")
            pcall(function() img:SetRenderOpacity(1 / k) end)        -- bottom 1, then 1/2, 1/3, 1/4 = average
            local sl = ov:AddChildToOverlay(img)
            pcall(function() sl:SetHorizontalAlignment(0); sl:SetVerticalAlignment(0) end)   -- fill
            v.imgs[k] = img
        end
        v.pic = ov
    else
        v.imgs[1] = UI.new("Image")
        v.pic = v.imgs[1]
    end
    pcall(function() v.pic:SetRenderOpacity(0) end)                -- until the camera picture is there
    pcall(function() frame:SetContent(v.pic) end)
    v.img = v.imgs[1]
    v.bg = UI.box(frame, big and { 6, 6, 6, 6 } or { 0, 0, 0, 0 }, big and 0.4 or 0.55)
    UI.place(v.bg, ax, ay, 0.5, 0.5, cx, cy)
    v.all[#v.all + 1] = v.bg
    -- 1.7.8: the map stays north-up (it moves with you but doesn't turn); you are a triangle that turns to
    -- where you look (render transform angle, pivot = its centre)
    v.me = UI.text("\u{25B2}", big and 22 or 17, { 1, 1, 1 }, true)
    pcall(function()                                -- black outline: readable on bright lamps too
        local o = v.me.Font.OutlineSettings
        o.OutlineSize = 2
        local c = o.OutlineColor; c.R, c.G, c.B, c.A = 0, 0, 0, 1
    end)
    pcall(function()                                -- a bit longer than wide: the tip shows where you look
        local sc = v.me.RenderTransform.Scale; sc.X, sc.Y = 0.85, 1.25   -- (applied with the angle below)
    end)
    UI.place(v.me, ax, ay, 0.5, 0.5, cx, cy)
    v.north = UI.text("N", big and 15 or 11, { 0.85, 0.85, 0.9 }, true)
    UI.place(v.north, ax, ay, 0.5, 0, cx, cy - R + (big and 6 or 2))
    v.all[#v.all + 1], v.all[#v.all + 2] = v.me, v.north
    -- 1.7.8: friends are triangles too, in their colour, turned to where they look. A text colour can't be
    -- changed once the widget is on screen (UE4SS 3.0.1), so every colour has its own triangle per view; two
    -- friends with the same colour get different ones (view_fill), so one per colour is enough.
    v.tri = {}
    for _, cn in ipairs(UI.TRI_COLORS) do
        local col = (P.TARGET_RGB or {})[cn] or { 1, 0.8, 0.2 }
        local t = UI.text("\u{25B2}", big and 20 or 15, col, true)
        pcall(function()
            local o = t.Font.OutlineSettings
            o.OutlineSize = 2
            local c = o.OutlineColor; c.R, c.G, c.B, c.A = 0, 0, 0, 1
            local sc = t.RenderTransform.Scale; sc.X, sc.Y = 0.85, 1.25
        end)
        v.tri[cn] = { w = t, s = UI.place(t, ax, ay, 0.5, 0.5, cx, cy) }
    end
    -- 1.7.8: no names on the map; the big map has a legend under it instead: [colour] = name (you first, white)
    v.max = n
    if big then
        for i = 1, n + 1 do
            local sq = UI.bar({ 1, 1, 1 })
            pcall(function() sq:SetPadding({ Left = 7, Top = 7, Right = 7, Bottom = 7 }) end)
            local lb = UI.text("", 15, { 1, 1, 1 }, true)
            v.dots[i] = { sq = sq, ss = UI.place(sq, ax, ay, 0, 0.5, cx, cy + R + 22),
                          lb = lb, ls = UI.place(lb, ax, ay, 0, 0.5, cx + 20, cy + R + 22) }
        end
    end
    -- 1.7.8: pings only show on the map: a red "!" (black outline)
    for i = 1, 3 do
        local lb = UI.text("!", big and 28 or 22, { 1, 0, 0 }, true)
        pcall(function()
            local o = lb.Font.OutlineSettings
            o.OutlineSize = 2
            local c = o.OutlineColor; c.R, c.G, c.B, c.A = 0, 0, 0, 1
        end)
        local ds = UI.place(lb, ax, ay, 0.5, 0.5, cx, cy)
        v.pings[i] = { ds = ds, parts = { lb } }
    end
    return v
end
function UI.radar_build()
    local C = UI.RADAR
    local r = {}
    -- small radar: top right; big map: middle of the screen (canvas anchored top right -> offsets from there)
    r.small = map_view(C.X - (C.R + 10), C.Y + (C.R + 10), C.R, C.MAX, false)
    r.marks = {}
    for i = 0, 3 do
        local m = UI.bar({ 0.55, 0.55, 0.6 })
        pcall(function() m:SetPadding({ Left = 2, Top = 2, Right = 2, Bottom = 2 }) end)
        local a = i * math.pi / 2
        UI.place(m, 1, 0, 0.5, 0.5, r.small.cx + math.sin(a) * C.R, r.small.cy - math.cos(a) * C.R)
        r.marks[#r.marks + 1] = m
    end
    r.img = r.small.img
    r.big = nil
    UI.radar = r
    Radar.shown, Radar.bigshown = nil, nil
    UI.radar_show(false)
    -- the big map too, now: anchors written after the widget is on screen are ignored (it ended up top left)
    UI.radar_big_build()
end
-- the big map (built with the rest, hidden until opened)
function UI.radar_big_build()
    local r = UI.radar
    if not r or r.big then return r and r.big end
    -- anchored in the middle of the screen (offsets from there)
    r.big = map_view(0, 0, UI.RADAR.BIG, UI.RADAR.MAX, true, 0.5, 0.5)
    r.bigimg = r.big.img
    r.bighint = UI.text(("MAP  -  %s closes"):format((P.KB or {}).bigmap or "M"), 14, { 0.85, 0.85, 0.9 }, true)
    UI.place(r.bighint, 0.5, 0.5, 0.5, 0, 0, UI.RADAR.BIG + 40)
    r.big.all[#r.big.all + 1] = r.bighint
    MapCam.bind(r.big, UI.RADAR.BIG_OPACITY)
    for _, w in ipairs(r.big.all) do UI.vis(w, false) end
    for _, d in ipairs(r.big.dots) do UI.vis(d.lb, false); UI.vis(d.sq, false) end
    for _, t in pairs(r.big.tri) do UI.vis(t.w, false) end
    for _, d in ipairs(r.big.pings) do for _, w in ipairs(d.parts) do UI.vis(w, false) end end
    return r.big
end
local function view_show(v, on)
    if not v then return end
    for _, w in ipairs(v.all) do UI.vis(w, on) end
    for _, d in ipairs(v.dots) do UI.vis(d.lb, false); UI.vis(d.sq, false); d.vis = false end
    for _, t in pairs(v.tri) do UI.vis(t.w, false); t.vis = false end
    for _, d in ipairs(v.pings) do for _, w in ipairs(d.parts) do UI.vis(w, false) end; d.vis = false end
end
function UI.radar_show(on)
    local r = UI.radar
    if not r or Radar.shown == on then return end
    Radar.shown = on
    view_show(r.small, on)
    for _, m in ipairs(r.marks) do UI.vis(m, on) end
end
-- friends / pings into one view; range = world units from the centre to the edge
local function view_fill(v, me, cyw, syw, range, edge_ok)
    local scale = v.R / range
    local function put(slot, wx, wy)
        local dx, dy = wx - me.X, wy - me.Y
        local fwd = dx * cyw + dy * syw              -- map up (north = world +X since 1.7.8)
        local right = -dx * syw + dy * cyw
        local px, py = right * scale, -fwd * scale
        local m = math.max(math.abs(px), math.abs(py))
        local edge = m > v.R
        if edge then px, py = px / m * v.R, py / m * v.R end
        -- 1.8.0: only when it moved by a pixel or more (an engine call per marker and tick was most of the map tick)
        local qx, qy = math.floor(v.cx + px + 0.5), math.floor(v.cy + py + 0.5)
        v.pos = v.pos or setmetatable({}, { __mode = "k" })
        local last = v.pos[slot]
        if not last or last[1] ~= qx or last[2] ~= qy then
            v.pos[slot] = { qx, qy }
            pcall(function() slot:SetPosition({ X = qx, Y = qy }) end)
        end
        return px, py, edge, math.sqrt(dx * dx + dy * dy)
    end
    -- friends in id order, so the colour swap for doubles is the same every time
    local ids = {}
    for id, pl in pairs(Net.players) do
        local st = pl.ps
        if id < 900 and st and st.x and st.map == Game.map then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local i, used, legend = 0, {}, {}
    for _, id in ipairs(ids) do
        if i >= v.max then break end
        local pl = Net.players[id]
        local st = pl.ps
        local cn = st.color
        if not v.tri[cn] or used[cn] then           -- unknown colour or already on the map: first free one
            cn = nil
            for _, c in ipairs(UI.TRI_COLORS) do if not used[c] then cn = c; break end end
        end
        if cn then
            used[cn] = true
            i = i + 1
            local t = v.tri[cn]
            local _, _, edge = put(t.s, st.x, st.y)
            local ang = math.floor((tonumber(st.yaw) or 0) + 0.5) % 360
            if t.ang ~= ang then t.ang = ang; pcall(function() t.w:SetRenderTransformAngle(ang) end) end
            local op = edge and 0.55 or 1
            if t.op ~= op then t.op = op; pcall(function() t.w:SetRenderOpacity(op) end) end
            if not t.vis then t.vis = true; UI.vis(t.w, true) end
            legend[#legend + 1] = { cn = cn, name = tostring(pl.name or "?"):sub(1, 14) }
        end
    end
    for cn, t in pairs(v.tri) do
        if t.vis and not used[cn] then t.vis = false; UI.vis(t.w, false) end
    end
    if #v.dots > 0 then                             -- big map legend: you, then the friends
        table.insert(legend, 1, { cn = "you", name = "You" })
        local W = 200
        local x0 = v.cx - (#legend * W) / 2 + 20
        for j, d in ipairs(v.dots) do
            local e = legend[j]
            if e then
                local key = e.cn .. "|" .. e.name .. "|" .. #legend
                if d.key ~= key then
                    d.key = key
                    local col = e.cn == "you" and { 1, 1, 1 } or ((P.TARGET_RGB or {})[e.cn] or { 1, 0.8, 0.2 })
                    pcall(function() d.sq:SetBrushColor(lin(col, 1)) end)
                    pcall(function() d.lb:SetText(FText("= " .. e.name)) end)
                    local x = x0 + (j - 1) * W
                    pcall(function() d.ss:SetPosition({ X = x, Y = v.cy + v.R + 22 }); d.ls:SetPosition({ X = x + 20, Y = v.cy + v.R + 22 }) end)
                end
                if not d.vis then d.vis = true; UI.vis(d.sq, true); UI.vis(d.lb, true) end
            elseif d.vis then
                d.vis = false; d.key = nil; UI.vis(d.sq, false); UI.vis(d.lb, false)
            end
        end
    end
    local k = 0
    for _, pg in ipairs((P.PingList and P.PingList()) or {}) do
        if k < #v.pings and pg.x then
            k = k + 1
            local d = v.pings[k]
            put(d.ds, pg.x, pg.y)
            if not d.vis then d.vis = true; for _, w in ipairs(d.parts) do UI.vis(w, true) end end
        end
    end
    for j = k + 1, #v.pings do
        local d = v.pings[j]
        if d.vis then d.vis = false; for _, w in ipairs(d.parts) do UI.vis(w, false) end end
    end
end
function UI.radar_tick(t)
    if Radar.disabled then
        if Radar.req or Radar.bigreq then
            Radar.req, Radar.bigreq = false, false
            popup("The map is switched off in the launcher (chapter settings)", "me")
        end
        return
    end
    if Radar.req then
        Radar.req = false
        Radar.on = not Radar.on
        local kb = P.KB or {}
        popup(Radar.on and ("Minimap on (%s hides it, %s = big map)"):format(kb.minimap or "N", kb.bigmap or "M")
            or ("Minimap off (%s shows it)"):format(kb.minimap or "N"), "me")
    end
    if Radar.bigreq then
        Radar.bigreq = false
        Radar.big = not Radar.big
    end
    local r = UI.radar
    if not r then return end
    local pawn_ok = valid(Game.pawn)
    -- big map (M): works even with the small radar off
    local bigon = Radar.big and pawn_ok
    if bigon and not r.big then UI.radar_big_build() end
    if r.big and Radar.bigshown ~= bigon then
        Radar.bigshown = bigon; view_show(r.big, bigon)
        if bigon then MapCam.ae_want = true end      -- (one brightness measurement when the big map opens)
    end
    local smallon = Radar.on and pawn_ok and not bigon
    UI.radar_show(smallon)
    if not (smallon or bigon) then return end
    if t - (Radar.at or -1) < UI.RADAR.HZ * 0.9 then return end
    Radar.at = t
    local C = UI.RADAR
    local me = try(function() return Game.pawn:K2_GetActorLocation() end)
    local rot = try(function() return Game.pc:GetControlRotation() end)
    if not (me and rot) then return end
    -- 1.7.8: north-up map (yaw 0 for the picture and the dots); only your triangle turns
    -- (screen right = world +Y, so the world yaw is the clockwise screen angle)
    -- 1.7.8: big map: zoom out (smoothly) until every friend in this level is on it, up to MAX_RANGE
    local want = bigon and C.BIG_RANGE or C.RANGE
    for id, pl in pairs(bigon and Net.players or {}) do   -- (only the big map zooms out)
        local st = pl.ps
        if id < 900 and st and st.x and st.map == Game.map then
            local d = math.max(math.abs(st.x - me.X), math.abs(st.y - me.Y)) * 1.15
            if d > want then want = d end
        end
    end
    want = math.min(want, C.MAX_RANGE)
    local key = bigon and "zbig" or "zsmall"
    local cur = Radar[key] or want
    cur = cur + (want - cur) * math.min(1, 6 * C.HZ)        -- ~ 0.2 s to settle
    if math.abs(cur - want) < 20 then cur = want end
    Radar[key] = cur
    local range = cur
    local v = bigon and r.big or r.small
    view_fill(v, me, 1, 0, range)
    local ang = math.floor((rot.Yaw or 0) + 0.5) % 360
    if v.ang ~= ang then v.ang = ang; pcall(function() v.me:SetRenderTransformAngle(ang) end) end
    -- 1.7.8: only a real level load stops the picture; the short quiet times when areas stream in / out
    -- (1.5-4 s, often in Chapter 1's corridors) froze the map although a capture touches no level objects
    if MapCam.m3 then
        -- Chapter 3: the floor plan (scans, draws and copies its picture itself, within a time budget)
        if not (P.Quiet and P.Quiet.load) then
            local okm, em = pcall(MapCam.m3.frame, me, range, v, bigon, t, bigon and C.BIG_OPACITY or 0.92)
            if not okm then MapCam.m3.busy = false; if not Radar.m3err then Radar.m3err = true; log("map floor plan: %s", tostring(em)) end end
        end
    elseif t - (Radar.cap_at or -1) >= C.CAP_HZ and not (P.Quiet and P.Quiet.load) then
        Radar.cap_at = t
        MapCam.shoot(me, 0, range * 2)
    end
end
P.minimap_toggle = function() Radar.req = true end
P.bigmap_toggle = function() Radar.bigreq = true end

popups_tick = function()
    if UI.state == "off" then return popups_tick_fallback() end
    local t = now()
    if UI.chat.want then
        UI.chat.want = false
        UI.chat_set_open(not UI.chat.open)
    end
    if #UI.feed == 0 and not UI.chat.open and not (UI.stat_until and UI.stat_until > 0) and not UI.dirty
        and not Radar.on and not Radar.shown and not Radar.big and not Radar.bigshown and not Radar.req
        and not Radar.bigreq then return end
    if not UI.ensure() then return end
    -- (Chapter 3: an engine error in the map can't be caught - it ended this whole tick, chat and messages too.
    -- A map tick that never came back switches itself off: only the picture when the camera was the cause)
    if Radar.inflight then
        Radar.inflight = nil
        if MapCam.m3 and MapCam.m3.busy then          -- Chapter 3 floor plan: only its picture off
            MapCam.m3.busy = false
            MapCam.m3.off("an engine call broke off the map tick")
            for _, mv in ipairs({ UI.radar and UI.radar.small, UI.radar and UI.radar.big }) do
                if mv and mv.pic then pcall(function() mv.pic:SetRenderOpacity(0) end) end
            end
        elseif MapCam.ens_try or MapCam.busy then
            MapCam.ens_try, MapCam.busy = nil, false
            MapCam.off("the camera broke off the map tick")
        elseif not Radar.broken then
            Radar.broken = true
            log("minimap: the map tick broke off - minimap off for this session")
            pcall(UI.radar_show, false)
            if UI.radar and UI.radar.big then pcall(view_show, UI.radar.big, false) end
        end
    end
    if not Radar.broken then
        Radar.inflight = true
        local okr, er = pcall(UI.radar_tick, t)
        Radar.inflight = nil
        if not okr and not Radar.err then Radar.err = true; log("minimap: %s", tostring(er)) end
    end
    UI.feed_tick(t)
    UI.chat_tick()
    if UI.stat_until and UI.stat_until > 0 and t > UI.stat_until then UI.stat_until = 0; UI.vis(UI.stat, false) end
end

-- what to pop up for: wrap the existing event handlers so the sync logic itself is untouched
local function wrap(kind, after)
    local orig = Handlers.event[kind]
    Handlers.event[kind] = function(from, rest)
        if orig then orig(from, rest) end
        local ok, err = pcall(after, from, rest)
        if not ok then log("popup %s: %s", kind, tostring(err)) end
    end
end
wrap("pfn", function(from, rest)
    local fn, args = rest:match("^([^|]+)|?(.*)$")
    if fn ~= "Add Stored Item In Inventory" then return end
    local raw = (args or ""):match("DisplayName[^=]*=([^,%s]+)")
    local item = raw and unesc(unesc(raw)):match("^s:(.*)$")
    if ACTIVITY() then popup(("%s picked up %s"):format(pname(from), item and pretty(item) or "an item")) end
end)
wrap("cfn", function(from, rest)
    -- Chapter 2: "PlayerInventoryComponent Collect3DInventoryItem|o:/Game/.../LudwigPoppyKey_Inventory_3DItem.LudwigPoppyKey_Inventory_3DItem_C"
    local fn, args = rest:match("^%S+ ([^|]+)|?(.*)$")
    if fn ~= "Collect3DInventoryItem" then return end
    local cls = unesc(unesc(args or "")):match("%.([%w_]+)$") or ""
    local item = cls:gsub("_C$", ""):gsub("_Inventory_3DItem$", ""):gsub("_3DItem$", ""):gsub("_Inventory$", "")
    if ACTIVITY() then popup(("%s picked up %s"):format(pname(from), item ~= "" and pretty(item) or "an item")) end
end)
wrap("hand", function(from, which)
    if ACTIVITY() then popup(("%s got the %s hand"):format(pname(from), which == "R" and "red" or "blue")) end
end)
wrap("rhand", function(from, n)
    if ACTIVITY() then popup(("%s got the %s hand"):format(pname(from), tostring(n) == "1" and "green" or ("new (" .. tostring(n) .. ")"))) end
end)
-- cutscenes: when a level sequence starts in your game, your friends get "X is watching a cutscene" (so they
-- know to wait). Native hook on the sequence player, registered once.
do
    local last = -100
    local ok, err = pcall(function()
        RegisterHook("/Script/MovieScene.MovieSceneSequencePlayer:Play", function(self)
            P.LocalSeqAt = now()
            if now() - last < 15 or not Coop.active() then return end
            last = now()
            local name = try(function() return self:get():GetOuter():GetFName():ToString() end) or "?"
            Coop.send_event("cutscene", tostring(name):gsub("[^%w_%-]", ""):sub(1, 60))
        end)
    end)
    if not ok then log("cutscene hook: %s", tostring(err)) end
end
-- 1.7.8: pause menu. A paused game sends nothing, so friends got "no connection" - tell them first ("pause 1",
-- sent right away: our tick stops with the pause), and close the big map (it stayed over the pause menu).
-- Two ways in: Blueprint menus that pause through GameplayStatics.SetGamePaused (native hook, Chapter 2), and a
-- check every 0.3 s in the crosshair tick (Chapter 1's menu pauses another way).
local function pause_changed(on)
    if on and (Radar.big or Radar.bigshown) then
        Radar.big, Radar.bigreq = false, false
        local r = UI.radar
        if r and r.big then pcall(view_show, r.big, false) end
        Radar.bigshown = false
    end
    if Coop.active() and P.paused_sent ~= on then
        P.paused_sent = on
        Coop.send_event("pause", on and "1" or "0")
        if P.net_now then pcall(P.net_now) end
    end
end
do
    local fn = "/Script/Engine.GameplayStatics:SetGamePaused"
    local fo = try(StaticFindObject, fn)
    local flags = valid(fo) and try(function() return fo:GetFunctionFlags() end)
    if flags and flags ~= 0 then
        local ok, err = pcall(RegisterHook, fn, function(self, world, paused)
            pause_changed(try(function() return paused:get() end) == true)
        end)
        if not ok then log("pause hook: %s", tostring(err)) end
    end
    -- 1.9.0: Chapter 1's menu pauses another way, so it needs a check every 0.3 s. Until 1.8.9 that was a LoopAsync ->
    -- ExecuteInGameThread: Lua on UE4SS's async thread for the whole session, next to the game thread (3.0.1 is not
    -- safe for that: C++ exception at UE4SS+0xb86942 in Chapter 1 reports 2026-12-06..13, same as Chapter 2 before
    -- 1.8.5). Now: the pause key's own event says when the menu opens, and the crosshair widget's tick (game thread)
    -- sees the end - the menu hides the crosshair, and a hidden widget doesn't tick, so the tick alone misses the start.
    if P.CHAPTER == 1 and P.Late then
        local gs, at, key_hooked
        local function check()
            if not valid(gs) then gs = StaticFindObject("/Script/Engine.Default__GameplayStatics") end
            local world = UEHelpers.GetWorld()
            if not valid(gs) or not valid(world) then return end
            local on = try(function() return gs:IsGamePaused(world) end)
            if on ~= nil and on ~= (P.paused_sent or false) then pause_changed(on == true) end
        end
        table.insert(P.Late.every, { function()
            local t = os.clock()
            if at and t - at < 0.3 then return end
            at = t
            if not valid(Game.pawn) or Game.loading then return end
            if not key_hooked then
                key_hooked = true
                local cls, names = Game.pawn:GetClass(), {}
                local path = fullpath(cls)
                pcall(function() cls:ForEachFunction(function(f)      -- (the node number differs between game versions)
                    local n = f:GetFName():ToString()
                    if n:find("^InpActEvt_Pause") then names[#names + 1] = n end
                end) end)
                for _, n in ipairs(names) do
                    local ok, err = pcall(RegisterHook, path .. ":" .. n, function() pcall(check) end)
                    log("pause key %s: %s", n, ok and "hooked" or ("not hooked: " .. tostring(err)))
                end
                if #names == 0 then log("pause key: no event found in %s", tostring(path)) end
            end
            check()
        end, "pause check" })
    end
end
Handlers.event.cutscene = function(from)
    -- 1.7.7: not while a sequence plays here too (it then read like a subtitle over our own cutscene)
    if now() - (P.LocalSeqAt or -100) < 30 then return end
    popup("is watching a cutscene - wait for them?", "info", pname(from))
end

-- session stats (F11 panel): deaths per player, checkpoint split times
P.Stats = P.Stats or { deaths = {}, splits = {} }
wrap("died", function(from)
    local n = pname(from)
    P.Stats.deaths[n] = (P.Stats.deaths[n] or 0) + 1
    popup("died!", "warn", n)
end)
local last_cp = -100
wrap("act", function(from, rest)
    if rest:find("Checkpoint", 1, true) and (rest:find(" Trigger Checkpoint", 1, true) or rest:find(" Save New Checkpoint", 1, true)) and now() - last_cp > 20 then
        last_cp = now()
        if ACTIVITY() then popup("reached a checkpoint", "cp", pname(from)) end
    end
end)
table.insert(Handlers.join, function(id, name) popup("joined the game", "join", name or pname(id)) end)
table.insert(Handlers.leave, function(id) popup("left the game", "leave", pname(id)) end)

------------------------------------------------------------------ motion sync
local Motion = {
    off = false, errors = 0,
    tracked = {},        -- path -> { a=actor, kind="phys"|"huggy", last={...}, moved_at, driving, remote }
    scan_at = -100,
    my_ids = {}, my_next = 0,   -- path -> n (what I send)
    their = {},          -- [player id] = { [n] = path }
}
local SEND_MAX = 8
P.Motion = Motion      -- diagnostics
-- characters synced like Huggy (Chapter 1: Huggy Wuggy; Chapter 2: Mommy Long Legs, Bunzo Bunny, PJ Pug-a-Pillar)
local MONSTERS = { "huggy", "mommy", "longlegs", "bunzo", "pugapillar", "pug_a_pillar", "pjpug", "kissy" }

local function mfail(where, err)
    Motion.errors = Motion.errors + 1
    log("motion sync %s: %s", where, tostring(err))
    if Motion.errors >= 5 then Motion.off = true; log("motion sync switched off after repeated errors") end
end

-- Is this component simulating physics? Read the BodyInstance flag; calling IsSimulatingPhysics()
-- fails on Chapter 1 (UE5 wants a bone name) and every engine error leaks Lua C stack.
local function simulating(comp)
    if not valid(comp) then return false end
    local ok, v = pcall(function() return comp.BodyInstance.bSimulatePhysics end)
    return ok and v == true
end

local PHYS_CLASSES_CH1 = { "bb_arch_small3_Blueprint_C", "bb_cube7_Blueprint_C", "bb_rect11_Blueprint_C", "bb_tri2_Blueprint_C",
    "box_a6_Blueprint_C", "box_b2_Blueprint_C", "box_c2_Blueprint_C", "BP_BrokenHandBox_C", "BP_Sign_EmployeesOnly_C", "BP_Stool_C",
    "BP_ToyPart_C", "BP_Trashcan_C", "broom_Blueprint_C", "computer2_Blueprint_C", "crate_a7_Blueprint_C", "entrance_chair_Blueprint_C",
    "huggie_box4_Blueprint_C", "officechair12_Blueprint_C", "pillow_a14_Blueprint_C", "sidetable3_Blueprint_C",
    "toybox_a30_Blueprint_C", "toybox_b3_Blueprint_C" }
-- where props came to rest after someone moved them: re-applied after reloads and sent to late joiners
Motion.final = Motion.final or {}
local prop_alive              -- defined below (safe validity check by path)
local function apply_final(t, v)
    P.late(function()
        if not prop_alive(t) then return end
        t.a:K2_SetActorLocationAndRotation({ X = v[1], Y = v[2], Z = v[3] }, { Pitch = v[4], Yaw = v[5], Roll = v[6] }, false, {}, true)
        t.cur = { X = v[1], Y = v[2], Z = v[3], P = v[4], Yw = v[5], R = v[6] }
    end, "prop final")
end
-- a prop whose physics WE switched off (another player is moving it) still counts as a physics prop -
-- dropping it from the list would leave it frozen with physics off for good
local function held(a)
    local path = fullpath(a)
    local t = path and Motion.tracked[path]
    return t ~= nil and t.remote_on == true
end
-- Chapter 2: every physics-simulated prop can be pulled with the GrabPack (barrels, buckets, boxes, bins,
-- toy blocks...) - most are plain StaticMeshActors without a grab component. Scanning all ~5000 static mesh
-- actors at once costs ~45 ms, so they are checked a few hundred per frame (see motion_scan_step), the list
-- is fetched once a minute. The BP prop classes below are cheap to find directly.
local PHYS_CLASSES_CH2 = { "bb_cube7_Blueprint_C", "bb_rect11_Blueprint_C", "toybox_a30_Blueprint_C", "huggie_box4_Blueprint_C",
    "owen_the_oven_BP_C", "BP_Barrel2_C", "pillow_a14_Blueprint_C", "bunzobox_conveyor_BP_C", "BP_folded_folding_chair_C" }
local function oaddr(o) local ok, v = pcall(function() return o:GetAddress() end); return ok and v or nil end
-- streamed-out levels free their actors: never IsValid() a cached object (UE4SS crash) - look it up by path
prop_alive = function(t)
    if not t.path then return t.a ~= nil end
    local a = StaticFindObject(t.path)
    Motion.dbg = Motion.dbg or {}
    if not (a and a:IsValid()) then Motion.dbg.gone = (Motion.dbg.gone or 0) + 1; return false end
    local ad = oaddr(a)
    if t.addr and ad ~= t.addr then Motion.dbg.addr = (Motion.dbg.addr or 0) + 1; Motion.dbg.addr_ex = tostring(t.addr) .. "/" .. tostring(ad); return false end
    t.a = a
    return true
end
local function track_prop(a, path, kind)
    local t = Motion.tracked[path]
    if t then t.a = a; t.addr = oaddr(a); return t end
    t = { a = a, kind = kind or "phys", path = path, addr = oaddr(a) }
    Motion.tracked[path] = t
    local v = Motion.final[path]                  -- newly loaded: put it where it was left
    if v then apply_final(t, v) end
    return t
end
-- a prop another player moves that this game hasn't scanned (yet): look it up by its path
local function resolve_prop(path)
    if not path or not path:find(":PersistentLevel.", 1, true) then return nil end
    local a = StaticFindObject(path)
    if not (a and a:IsValid()) then return nil end
    return track_prop(a, path, "phys")
end
local function motion_scan_step()
    if P.CHAPTER ~= 2 or not ENABLE_PHYSICS then return end
    -- the census's plain StaticMeshActors, checked in the frame the census finished (an actor list must not
    -- be kept across frames: a garbage collection frees actors). Each actor is checked once (by address):
    -- the full ~5000 after a map load (hidden by loading), later only the few hundred of a new area.
    local C = P.Census
    if not (C and C.fresh) or Motion.smgen == C.gen then return end
    Motion.smgen = C.gen
    -- every 5 minutes everything is checked again (a prop can start simulating later)
    if not Motion.smchk or now() - (Motion.smchk_at or -1000) > 300 then Motion.smchk, Motion.smchk_at = {}, now() end
    local chk, now_chk, n = Motion.smchk, {}, 0
    for _, a in ipairs((C.by or {}).StaticMeshActor or {}) do
        pcall(function()
            local ad = a:GetAddress()
            local r = chk[ad]
            if r == nil then
                n = n + 1
                r = a:K2_GetRootComponent().BodyInstance.bSimulatePhysics == true
                if r then
                    local path = fullpath(a)
                    if path and path:find(":PersistentLevel.", 1, true) then track_prop(a, path, "phys") end
                end
            end
            now_chk[ad] = r
        end)
    end
    Motion.smchk = now_chk
    Motion.dbg = Motion.dbg or {}
    Motion.dbg.fetch_n, Motion.dbg.fetch_at = n, now()
end
local census   -- one pass over all actors, by class (defined after POSE_CLASSES)
local function scan_motion()
    Motion.scan_at = now()
    local seen = {}
    local function add(a, kind)
        local path = valid(a) and fullpath(a)
        if not path or seen[path] then return end
        seen[path] = true
        track_prop(a, path, kind)
    end
    if ENABLE_PHYSICS then
        -- Chapter 1's movable props (also the ones only pushed, without a grab component)
        local by = census()
        for _, cls in ipairs(P.CHAPTER == 1 and PHYS_CLASSES_CH1 or PHYS_CLASSES_CH2) do
            for _, a in ipairs(by[cls] or {}) do
                if valid(a) and (simulating(try(function() return a:K2_GetRootComponent() end)) or held(a)) then add(a, "phys") end
            end
        end
        -- props the GrabPack can grab/pull and that are simulated by physics (Chapter 1's grab component;
        -- Chapter 2 has none - FindAllOf of a missing class still walks every object)
        -- (checked 1.4.8: all 92 grab components of Chapter 1 belong to PHYS_CLASSES_CH1 - this FindAllOf (6-10 ms)
        -- found nothing new; kept as a debug option: config grab_scan=true)
        for _, c in ipairs(P.CHAPTER == 1 and (Cfg.grab_scan == true or Cfg.grab_scan == "true") and try(function() return FindAllOf("GrabpackGrabComponent") end) or {}) do
            local a = valid(c) and try(function() return c:GetOwner() end)
            if valid(a) then
                local sim = simulating(a.RootComponent)
                if sim or held(a) then add(a, "phys") end
            end
        end
    end
    if ENABLE_HUGGY then
        -- 1.7.7: from the census (a second walk over every object here cost 5-15 ms each time)
        for _, a in ipairs(census().Character or {}) do
            local cls = valid(a) and try(function() return a:GetClass():GetFName():ToString() end) or ""
            local l = cls:lower()
            for _, w in ipairs(MONSTERS) do
                if l:find(w, 1, true) then add(a, "huggy"); break end
            end
        end
    end
    -- Chapter 2 tracks props found incrementally: those are dropped when they stop existing (prop_alive)
    if P.CHAPTER ~= 2 then
        for path, t in pairs(Motion.tracked) do if not seen[path] then Motion.tracked[path] = nil end end
    end
end

local function my_player_loc()
    local p = Game.pawn
    return p and try(function() return p:K2_GetActorLocation() end)
end
local function dist(a, b) local x, y, z = a.X - b.X, a.Y - b.Y, a.Z - b.Z; return math.sqrt(x * x + y * y + z * z) end

-- remote control on/off: physics props stop simulating, Huggy stops walking by itself
local function set_remote(t, on)
    if t.remote_on == on then return end
    t.remote_on = on
    pcall(function()
        if t.kind == "phys" then t.a.RootComponent:SetSimulatePhysics(not on)
        else
            local cm = t.a.CharacterMovement
            if on then
                t.saved_mode = try(function() return cm.MovementMode end) or 1
                cm:SetMovementMode(0, 0)                                      -- MOVE_None: stop its own walking
            else
                cm:SetMovementMode(t.saved_mode or 1, 0)
            end
        end
    end)
end

-- outgoing: tokens for the actors this game is currently moving
table.insert(Handlers.state, function()
    if Motion.off or not Coop.active() then return "" end
    local out, n = {}, 0
    local me = my_player_loc()
    for path, t in pairs(Motion.tracked) do
        if t.driving and t.cur and n < SEND_MAX then
            local id = Motion.my_ids[path]
            if not id then
                Motion.my_next = Motion.my_next + 1
                id = Motion.my_next
                Motion.my_ids[path] = id
                Coop.send_event("mvid", id .. " " .. path)
            end
            local c = t.cur
            local d = me and dist(me, c) or 99999
            out[#out + 1] = (" M%d=%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f"):format(id, c.X, c.Y, c.Z, c.P, c.Yw, c.R, math.min(d, 99999))
            n = n + 1
        end
    end
    return table.concat(out)
end)
Coop.on("mvid", function(from, rest)
    local n, path = rest:match("^(%d+) (.+)$")
    if not n then return end
    Motion.their[from] = Motion.their[from] or {}
    Motion.their[from][tonumber(n)] = path
end)
table.insert(Handlers.join, function(id)       -- a late joiner needs our numbering too
    for path, n in pairs(Motion.my_ids) do Coop.send_to(id, "mvid", n .. " " .. path) end
end)
table.insert(Handlers.leave, function(id) Motion.their[id] = nil end)
Coop.on("mvfin", function(from, rest)
    if P.old_progress and P.old_progress(from) then return end      -- (after New Game: see coop_world P.Fresh)
    local a, b, c, d, e, f, path = rest:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (.+)$")
    if not path or not path:find(":PersistentLevel.", 1, true) then return end
    local v = { tonumber(a), tonumber(b), tonumber(c), tonumber(d), tonumber(e), tonumber(f) }
    for i = 1, 6 do if not v[i] or v[i] ~= v[i] or math.abs(v[i]) > 2000000 then return end end
    Motion.final[path] = v
    local t = Motion.tracked[path] or resolve_prop(path)
    Motion.fin_rx = (Motion.fin_rx or 0) + 1
    if t and not t.driving then apply_final(t, v) end
end)
table.insert(Handlers.join, function(id)       -- late joiners: where everything was left
    for path, v in pairs(Motion.final) do
        Coop.send_to(id, "mvfin", ("%.1f %.1f %.1f %.1f %.1f %.1f %s"):format(v[1], v[2], v[3], v[4], v[5], v[6], path))
    end
end)

local motion_apply           -- defined below (runs from the late queue in Chapter 1)
local function motion_tick(dt)
    if Motion.off or not Coop.active() then return end
    if not ENABLE_PHYSICS and not ENABLE_HUGGY then return end
    if P.Census.fresh and Motion.gen ~= P.Census.gen then          -- a new census (levels changed / every 30-60 s)
        Motion.gen = P.Census.gen
        local c0 = os.clock()
        local ok, err = pcall(scan_motion)
        if not ok then mfail("scan", err) end
        local S = P.Perf and P.Perf.sec
        if S then S.x_mscan = (S.x_mscan or 0) + os.clock() - c0 end
        if os.clock() - c0 > 0.005 then log("slow: motion scan %.1f ms (%d tracked)", (os.clock() - c0) * 1000, (function() local n = 0 for _ in pairs(Motion.tracked) do n = n + 1 end return n end)()) end
    end
    local ok0, err0 = pcall(motion_scan_step)
    if not ok0 then mfail("scan step", err0) end
    local t_now = now()
    local me = my_player_loc()
    -- 1) read every tracked actor; decide whether this game is driving it
    for path, t in pairs(Motion.tracked) do
        -- props out of reach are read less often (every engine call costs): > 4 m 10x, > 8 m 4x, > 25 m once
        -- a second; a prop that moves or is being driven is read every frame
        local far = false
        if me and t.cur and not t.driving and not (t.remote and t_now - t.remote.t < 0.7) then
            local d = dist(me, t.cur)
            far = (d > 2500 and t_now - (t.read_at or 0) < 1) or (d > 800 and t_now - (t.read_at or 0) < 0.25)
                or (d > 400 and t_now - (t.read_at or 0) < 0.1)
                -- 1.7.7: a resting prop close by is read ~30x a second, not every frame
                or (t_now - (t.read_at or 0) < 0.033 and not (t.moved_at and t_now - t.moved_at < 2))
        end
        local ok, err = (far and true) or pcall(function()
            t.read_at = t_now
            if not prop_alive(t) then Motion.tracked[path] = nil; return end
            local l, r = t.a:K2_GetActorLocation(), t.a:K2_GetActorRotation()
            local c = { X = l.X, Y = l.Y, Z = l.Z, P = r.Pitch, Yw = r.Yaw, R = r.Roll }
            local remote = t.remote and t_now - t.remote.t < 0.7
            if not remote then
                if t.remote_on and not t.releasing then
                    -- remote control ended: hand back to physics, but whatever it does in the next moments
                    -- (settling, sliding) is not "this player moving it" - else it echoes back and forth.
                    -- The physics switch itself runs from the late queue.
                    t.releasing = true
                    P.late(function() t.releasing = nil; if prop_alive(t) then set_remote(t, false) end end, "prop release")
                    t.quiet_until = t_now + 2.0
                end
                local last = t.cur
                if last and t.quiet_until and t_now < t.quiet_until then
                    last = nil
                elseif last then
                    local moved = math.abs(c.X - last.X) + math.abs(c.Y - last.Y) + math.abs(c.Z - last.Z) > 1.5
                        or math.abs(((c.Yw - last.Yw + 540) % 360) - 180) > 1 or math.abs(c.P - last.P) > 1
                    if moved then t.moved_at = t_now end
                end
                -- keep sending for a second after it stops, so everyone ends on the same resting spot
                local was = t.driving
                t.driving = t.moved_at ~= nil and t_now - t.moved_at < 1.0
                if was and not t.driving and t.kind == "phys" then        -- came to rest: remember + tell everyone
                    local v = { c.X, c.Y, c.Z, c.P, c.Yw, c.R }
                    Motion.final[path] = v
                    Coop.send_event("mvfin", ("%.1f %.1f %.1f %.1f %.1f %.1f %s"):format(v[1], v[2], v[3], v[4], v[5], v[6], path))
                end
            else
                t.driving = false
            end
            t.cur = c
        end)
        if not ok then mfail("read", err) end
    end
    -- 2) apply what other players are driving
    for id, pl in pairs(Net.players) do
        local map = Motion.their[id]
        local st = pl.state
        if map and st and pl.state_time and t_now - pl.state_time < 0.7 then
            for n, x, y, z, p, yw, r, d in st:gmatch(" M(%d+)=(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),(%d+)") do
                local path = map[tonumber(n)]
                local t = path and (Motion.tracked[path] or resolve_prop(path))
                if t then
                    local theirs = tonumber(d)
                    local mine = me and t.cur and dist(me, t.cur) or 99999
                    -- both moving it: the player closer to it keeps control (ties -> lower id)
                    local keep_mine = t.driving and (mine < theirs or (mine == theirs and (Net.myid or 0) < id))
                    if not keep_mine then
                        t.remote = { t = pl.state_time, X = tonumber(x), Y = tonumber(y), Z = tonumber(z), P = tonumber(p), Yw = tonumber(yw), R = tonumber(r), from = id }
                        t.driving = false
                    end
                end
            end
        end
    end
    Motion.dt = dt
    if P.CHAPTER ~= 1 then motion_apply() end      -- Chapter 2: no late queue, apply right here as before
end
-- 3) move remotely-driven actors smoothly toward the latest received transform - from the late queue
-- (writes to physics bodies happen after the frame's simulation/animation tasks, never inside a tick)
-- Rotations are blended as quaternions: blending pitch/yaw/roll one by one turned a tumbling prop the long way
-- round (roll 179 -> -179 went through 0) and Unreal's Euler flips (pitch past 90) made it spin wildly.
local Q = {}
function Q.from(p, y, r)            -- Unreal FRotator (degrees) -> quaternion (FRotator::Quaternion)
    local d = math.pi / 360
    local sp, cp = math.sin(p * d), math.cos(p * d)
    local sy, cy = math.sin(y * d), math.cos(y * d)
    local sr, cr = math.sin(r * d), math.cos(r * d)
    return { x = cr * sp * sy - sr * cp * cy, y = -cr * sp * cy - sr * cp * sy,
             z = cr * cp * sy - sr * sp * cy, w = cr * cp * cy + sr * sp * sy }
end
function Q.to(q)                    -- quaternion -> FRotator (FQuat::Rotator)
    local x, y, z, w = q.x, q.y, q.z, q.w
    local sing = z * x - w * y
    local yaw = math.deg(math.atan(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)))
    local pitch, roll
    if sing < -0.4999995 then
        pitch = -90; roll = ((-yaw - 2 * math.deg(math.atan(x, w)) + 180) % 360) - 180
    elseif sing > 0.4999995 then
        pitch = 90; roll = ((yaw - 2 * math.deg(math.atan(x, w)) + 180) % 360) - 180
    else
        pitch = math.deg(math.asin(2 * sing))
        roll = math.deg(math.atan(-2 * (w * x + y * z), 1 - 2 * (x * x + y * y)))
    end
    return pitch, yaw, roll
end
function Q.slerp(a, b, t)           -- shortest way
    local dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
    local bx, by, bz, bw = b.x, b.y, b.z, b.w
    if dot < 0 then dot = -dot; bx, by, bz, bw = -bx, -by, -bz, -bw end
    local s0, s1
    if dot > 0.9995 then s0, s1 = 1 - t, t
    else
        local th = math.acos(dot)
        local sn = math.sin(th)
        s0, s1 = math.sin((1 - t) * th) / sn, math.sin(t * th) / sn
    end
    local q = { x = s0 * a.x + s1 * bx, y = s0 * a.y + s1 * by, z = s0 * a.z + s1 * bz, w = s0 * a.w + s1 * bw }
    local l = math.sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    if l > 0 then q.x, q.y, q.z, q.w = q.x / l, q.y / l, q.z / l, q.w / l end
    return q
end
P.Q = Q   -- (tests)

motion_apply = function()
    if Motion.off or not Coop.active() or Game.loading then return end
    local t_now, dt = now(), Motion.dt or 0.016
    for path, t in pairs(Motion.tracked) do
        local rm = t.remote
        if rm and t_now - rm.t < 0.7 and t.cur then
            local ok, err = pcall(function()
                if not prop_alive(t) then Motion.tracked[path] = nil; return end
                set_remote(t, true)
                local c, k = t.cur, math.min(1, dt * 12)
                local far = math.abs(rm.X - c.X) + math.abs(rm.Y - c.Y) + math.abs(rm.Z - c.Z) > 400
                if far then k = 1 end
                local nx = { X = c.X + (rm.X - c.X) * k, Y = c.Y + (rm.Y - c.Y) * k, Z = c.Z + (rm.Z - c.Z) * k }
                local np, nyw, nro = Q.to(Q.slerp(Q.from(c.P, c.Yw, c.R), Q.from(rm.P, rm.Yw, rm.R), k))
                local nr = { Pitch = np, Yaw = nyw, Roll = nro }
                t.a:K2_SetActorLocationAndRotation(nx, nr, false, {}, true)
                t.cur = { X = nx.X, Y = nx.Y, Z = nx.Z, P = nr.Pitch, Yw = nr.Yaw, R = nr.Roll }
            end)
            if not ok then mfail("apply", err) end
        end
    end
end

------------------------------------------------------------------ discovery dump
-- Once per session, ~40 s into a level: write the player's functions/properties and the kinds of actors
-- present (hands, monsters, physics, pickups...) to classdump_ch<N>.txt. Read-only; used to support
-- each chapter's own mechanics. One pass, every call guarded.
local Dump = { done = false, at = nil }
local DUMP_WORDS = { "hand", "grab", "death", "dead", "kill", "die", "monster", "mommy", "bunzo", "huggy", "kissy", "pug",
    "physic", "pickup", "item", "key", "door", "puzzle", "power", "battery", "elevator", "checkpoint", "inventory", "train", "game" }
local function dump_classes()
    Dump.done = true
    local lines = { ("PoppyCoop class dump - chapter %s - %s"):format(tostring(P.CHAPTER), os.date("%Y-%m-%d %H:%M:%S")) }
    local pawn = Game.pawn
    local pcls = pawn and try(function() return pawn:GetClass() end)
    if valid(pcls) then
        lines[#lines + 1] = "== player class " .. tostring(fullpath(pcls))
        local fns, props = {}, {}
        pcall(function() pcls:ForEachFunction(function(f) fns[#fns + 1] = f:GetFName():ToString() end) end)
        pcall(function() pcls:ForEachProperty(function(pr)
            props[#props + 1] = pr:GetFName():ToString() .. " : " .. pr:GetClass():GetFName():ToString()
        end) end)
        table.sort(fns); table.sort(props)
        lines[#lines + 1] = "-- functions (" .. #fns .. ")"
        for _, f in ipairs(fns) do lines[#lines + 1] = "  " .. f end
        lines[#lines + 1] = "-- properties (" .. #props .. ")"
        for _, pr in ipairs(props) do lines[#lines + 1] = "  " .. pr end
        -- components
        pcall(function()
            local comps = pawn:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent"))
            lines[#lines + 1] = "-- components"
            for i = 1, #comps do
                local c = comps[i]:get()
                if c:IsValid() then lines[#lines + 1] = "  " .. c:GetFName():ToString() .. " : " .. tostring(fullpath(c:GetClass())) end
            end
        end)
    end
    local counts = {}
    for _, a in ipairs(try(function() return FindAllOf("Actor") end) or {}) do
        local cn = valid(a) and try(function() return fullpath(a:GetClass()) end)
        if cn then
            local l = cn:lower()
            for _, w in ipairs(DUMP_WORDS) do
                if l:find(w, 1, true) then counts[cn] = (counts[cn] or 0) + 1; break end
            end
        end
    end
    local names = {}
    for cn in pairs(counts) do names[#names + 1] = cn end
    table.sort(names)
    lines[#lines + 1] = "== interesting actor classes in the world (" .. #names .. ")"
    for _, cn in ipairs(names) do lines[#lines + 1] = ("  %4d  %s"):format(counts[cn], cn) end
    -- every character / pawn type (monsters, NPCs)
    local chars = {}
    for _, a in ipairs(try(function() return FindAllOf("Pawn") end) or {}) do
        local cn = valid(a) and try(function() return fullpath(a:GetClass()) end)
        if cn then chars[cn] = (chars[cn] or 0) + 1 end
    end
    local cl = {}
    for cn in pairs(chars) do cl[#cl + 1] = cn end
    table.sort(cl)
    lines[#lines + 1] = "== pawns / characters (" .. #cl .. ")"
    for _, cn in ipairs(cl) do lines[#lines + 1] = ("  %4d  %s"):format(chars[cn], cn) end
    -- physics-simulated objects (first 40)
    local phys, n = {}, 0
    for _, a in ipairs(try(function() return FindAllOf("StaticMeshActor") end) or {}) do
        if n >= 40 then break end
        local sim = valid(a) and simulating(try(function() return a.StaticMeshComponent end))
        if sim then n = n + 1; phys[#phys + 1] = "  " .. tostring(fullpath(a)) end
    end
    for _, c in ipairs(try(function() return FindAllOf("GrabpackGrabComponent") end) or {}) do
        local a = valid(c) and try(function() return c:GetOwner() end)
        if valid(a) then phys[#phys + 1] = "  (grabbable) " .. tostring(fullpath(a)) end
    end
    lines[#lines + 1] = "== physics objects (" .. #phys .. ")"
    for _, l in ipairs(phys) do lines[#lines + 1] = l end
    local f = io.open(P.MOD_DIR .. "\\classdump_ch" .. tostring(P.CHAPTER) .. ".txt", "w")
    if f then f:write(table.concat(lines, "\n"), "\n"); f:close() end
    log("wrote class dump (%d lines)", #lines)
end

------------------------------------------------------------------ pose sync (Chapter 2)
-- Moving parts of interactive objects (door leaves, floor hatches, levers, crane handles, catwalks,
-- vent covers, cut-outs, gates...) are synced by their actual transform: while a part moves in one
-- game, its relative location/rotation is streamed and the other games follow it smoothly. The last
-- pose of every part is remembered and re-applied after a level reload or for late joiners, so an
-- opened door stays open for everyone, in the direction and at the angle it was really opened.
local POSE_CLASSES = {
    DoorBP_C = { "Right Door Pivot", "Left Door Pivot" },
    -- Chapter 1 doors swing around these pivots
    DoubleDoors_C = { "LeftDoorSwingPoint", "RightDoorSwingPoint" }, SingleDoors_BP_C = { "LeftDoorSwingPoint" },
    factorygrate_BP_C = true,
    -- Chapter 1: bridges in the factory pulled into place with the GrabPack
    TwoWayBridge_BP_C = true, MachineBridgeOneWay_BP_C = true,
    -- 1.7.7: levers (BP_PullLever_C, GarageLever_C) left out - their blueprint turns them from its own state every
    -- tick, so a synced pose fought it and the lever flipped back and forth; they are synced by function instead
    BP_FloorDoor_C = true, BP_Hub_CraneHandle_C = true,
    BP_CraneHandle_C = true, catwalk_pivot_C = true, BP_SlidingGate_C = true, PullOffVent_Office_C = true,
    PullOffVent_C = true, BP_PullOffSpiderWeb_C = true, Huggy_Grabpack_cutout_BP_C = true,
    Mommy_Text_Cutout_BP_C = true, Kissy_Train_Cutout_ButtonBP_C = true, Mommy_Train_CutoutBP_C = true,
    BP_MoveableCart_C = "actor", BP_MoveableCrane_C = "actor", ["BP_Crane-ableDino_C"] = "actor",
    BP_BreakableWoodenWall_C = true, BP_SpiderWall_Large_C = true, BP_SpiderWall_Single_C = true,
    vent_door_BP_C = true, CloseDoorVentDoor_C = true, giftshopdoor_BP_C = true, TwoStateMoveable_C = true,
    boogiebot_cutout_BP_C = true, Bunzo_CutoutBP_C = true, candycat_cutout_BP_C = true, catbee_cutout_BP_C = true,
    Dino_Cart_CutoutBP_C = true, pj_cutout_BP_C = true, Sunflower_Cutout_ButtonBP_C = true,
    ChooChooTrainPull_C = true,          -- the train handle pulled with the GrabPack
    -- not here: the furnace doors (BP_FurnaceDoor*) move themselves every tick (open / slam shut in the Mommy
    -- chase); streaming their pose fought that animation - they flickered open/closed and Mommy got through.
    -- not here: gates/doors driven by power (LargeGate_Moveable, EventRaiseLowerDoors...) - their power
    -- signal is replayed, so they animate by themselves in every game; streaming them too would jitter
}
local Pose = { parts = {}, byKey = {}, final = {}, scan_at = -100, read_at = 0, sent = {}, off = false, errors = 0, alive_cache = {} }
P.Pose = Pose      -- diagnostics
local POSE_EPS_ROT, POSE_EPS_LOC = 0.4, 0.4
local function pfail(where, err)
    Pose.errors = Pose.errors + 1
    log("pose sync %s: %s", where, tostring(err))
    if Pose.errors >= 8 then Pose.off = true; log("pose sync switched off after repeated errors") end
end
local function pkey_esc(s) return (s:gsub(" ", "%%20")) end
local function level_placed(path) return path and path:find(":PersistentLevel.", 1, true) and not path:match("_21474%d%d%d%d%d$") end

local function read_pose(c, actor)
    if actor then
        local l, r = c:K2_GetActorLocation(), c:K2_GetActorRotation()
        return { r.Pitch, r.Yaw, r.Roll, l.X, l.Y, l.Z }
    end
    local r, l = c.RelativeRotation, c.RelativeLocation
    return { r.Pitch, r.Yaw, r.Roll, l.X, l.Y, l.Z }
end
local function pose_diff(a, b)
    if not a or not b then return true end
    for i = 1, 3 do if math.abs(((a[i] - b[i] + 540) % 360) - 180) > POSE_EPS_ROT then return true end end
    for i = 4, 6 do if math.abs(a[i] - b[i]) > POSE_EPS_LOC then return true end end
    return false
end
local function write_pose(e, v)
    local c = e.comp
    if e.actor then
        c:K2_SetActorLocationAndRotation({ X = v[4], Y = v[5], Z = v[6] }, { Pitch = v[1], Yaw = v[2], Roll = v[3] }, false, {}, true)
        e.last = v
        return
    end
    if e.sim == nil then e.sim = simulating(c) end
    if e.sim then pcall(function() c:SetSimulatePhysics(false) end); e.sim = false end
    c:K2_SetRelativeLocationAndRotation({ X = v[4], Y = v[5], Z = v[6] }, { Pitch = v[1], Yaw = v[2], Roll = v[3] }, false, {}, true)
    e.last = v
end

-- Parts live in streaming levels that can be unloaded at any time (e.g. the other player's area).
-- A cached engine object must never be touched after that (IsValid on a freed object crashes UE4SS),
-- so before each use the part's actor is looked up fresh by its path and compared by address.
local function addr(o) local ok, a = pcall(function() return o:GetAddress() end); return ok and a or nil end
-- 1.8.5: whenever areas load / unload, every cached part / component is stale at once (a reloaded actor can sit at
-- the same address, its old component wrapper freed - Chapter 2 crash reports at Wack-A-Huggy / the train / respawn)
do
    local prev_ac = P.assets_changed
    P.assets_changed = function()
        if prev_ac then pcall(prev_ac) end
        P.LevelGen = (P.LevelGen or 0) + 1
    end
end
local function alive(e)
    if (e.lgen or 0) ~= (P.LevelGen or 0) then return false end     -- cached before an area loaded / unloaded
    local t = now()
    local c = Pose.alive_cache[e.apath]
    if c and c.t == t then return c.ok end
    local a = StaticFindObject(e.apath)
    local exists = a ~= nil and a:IsValid()
    local ok = exists and addr(a) == e.aaddr
    -- the level came back (new object at the same path): rescan soon so its final pose is re-applied
    if exists and not ok then P.Census.want = true end
    Pose.alive_cache[e.apath] = { t = t, ok = ok }
    return ok
end

-- Every FindAllOf("SomeClass") walks the engine's whole object list (~10-30 ms), even for a class that
-- doesn't exist in this chapter. Scanning ~50 prop/part classes that way froze the game for 200-300 ms every
-- few seconds. One FindAllOf("Actor") plus each actor's class name costs ~15 ms (Chapter 1) and finds them all.
-- Subclasses are matched through the class's parents (looked up once per class name and remembered).
local CENSUS_WANT = {}
for k in pairs(POSE_CLASSES) do CENSUS_WANT[k] = true end
for _, k in ipairs(PHYS_CLASSES_CH1) do CENSUS_WANT[k] = true end
for _, k in ipairs(PHYS_CLASSES_CH2) do CENSUS_WANT[k] = true end
if P.CHAPTER == 2 then CENSUS_WANT.StaticMeshActor = true end   -- physics props without a class of their own
-- hard mode (config hard_mode=true, launcher "Harder enemies"): enemies (every Character that isn't a player)
-- get faster with more players in the room: +15 % per extra player, at most +45 %.
local HARD = Cfg.hard_mode == true or Cfg.hard_mode == "true"
if HARD or ENABLE_HUGGY then CENSUS_WANT.Character = true end   -- 1.7.7: monsters from the census too
local HardDone = {}      -- actor address -> true (speed already raised)
local CensusKind = {}   -- class name -> wanted class it counts as, or false
-- The census runs when the set of loaded levels changes (new areas = new props/parts/classes) and otherwise
-- only every 30 s (Chapter 1) / 60 s (Chapter 2), always within ONE frame: the actor list must not be kept
-- across frames (a garbage collection in between frees actors, touching them crashes UE4SS). Each actor's
-- class is remembered by its address, so a census is FindAllOf("Actor") (~12-16 ms) plus a table lookup per
-- actor; only actors not seen before have their class read (the expensive part, ~5 us each).
local CENSUS_EVERY = P.CHAPTER == 2 and 120 or 60   -- 1.7.7: CH2 every 2 min (each census 20-80 ms)
local CENSUS_MIN_GAP = 5                -- streaming comes in bursts: at most one census per 5 s
local Census = { by = {}, classes = {}, gen = 0, at = -100, levels = -1, lv_at = -100, want = true }
P.Census = Census
P.CensusDone = P.CensusDone or {}       -- functions(classes) run when a census finished (coop_world hooks classes)
local CensusAddr = {}                    -- actor address -> class name (cleared on map change)
local function census_kind(cls)
    local sc = cls
    for _ = 1, 12 do
        if not (sc and sc:IsValid()) then break end
        local n = sc:GetFName():ToString()
        if CENSUS_WANT[n] then return n end
        if n == "Actor" or n == "Object" then break end
        sc = sc:GetSuperStruct()
    end
    return false
end
local function census_levels()
    local f = P.level_count
    return f and f() or -1
end
local function census_step()
    Census.fresh = false                 -- the last census's actor lists are only usable in the frame it ran
    local t = now()
    if t - Census.lv_at > 1 then
        Census.lv_at = t
        local n = census_levels()
        if n ~= Census.levels then Census.levels, Census.want = n, true end
    end
    if not ((Census.want and t - Census.at > CENSUS_MIN_GAP) or t - Census.at > CENSUS_EVERY) then return end
    Census.want, Census.at = false, t
    local list = try(function() return FindAllOf("Actor") end) or {}
    local by, classes, seen_now = {}, {}, {}
    -- one function for all actors (a new closure per actor in a ~10,000 actor loop was a large part of the
    -- census cost after a level load - seen: 385 ms in one frame)
    local function one(a)
        local ad = a:GetAddress()
        local cn = CensusAddr[ad]
        local cls
        if not cn then
            cls = a:GetClass()
            cn = cls:GetFName():ToString()
            CensusAddr[ad] = cn
            if CensusKind[cn] == nil then CensusKind[cn] = census_kind(cls) end
        end
        seen_now[ad] = cn
        if not classes[cn] then classes[cn] = { cls = cls or a:GetClass(), a = a } end   -- fresh: a level reload makes a new class
        local w = CensusKind[cn]
        if w then
            local l = by[w]
            if not l then l = {}; by[w] = l end
            l[#l + 1] = a
        end
    end
    for i = 1, #list do pcall(one, list[i]) end
    CensusAddr = seen_now                -- forget actors that are gone (their address may be reused)
    Census.by, Census.classes, Census.gen, Census.at, Census.fresh = by, classes, Census.gen + 1, now(), true
    for _, f in ipairs(P.CensusDone) do pcall(f, classes) end
end
P.census_step = census_step
if HARD then
    table.insert(P.CensusDone, function()
        local n = 1
        for id in pairs(Net.players) do if id < 900 then n = n + 1 end end
        if n < 2 then return end
        local f = 1 + 0.15 * math.min(3, n - 1)
        for _, a in ipairs((Census.by or {}).Character or {}) do
            local ad = try(function() return a:GetAddress() end)
            if ad and not HardDone[ad] then
                HardDone[ad] = true
                local cn = try(function() return a:GetClass():GetFName():ToString() end) or ""
                if not cn:find("PlayerBP", 1, true) then
                    pcall(function()
                        local cm = a.CharacterMovement
                        cm.MaxWalkSpeed = cm.MaxWalkSpeed * f
                    end)
                    log("hard mode: %s x%.2f", cn, f)
                end
            end
        end
    end)
    table.insert(Handlers.unload, function() HardDone = {} end)
end
census = function() return Census.by end
table.insert(Handlers.unload, function()
    Census.by, Census.classes, Census.want, Census.levels = {}, {}, true, -1
    CensusAddr = {}
end)

local function pose_scan()
    Pose.scan_at = now()
    local parts, byKey = {}, {}
    local by = census()
    for cls, spec in pairs(POSE_CLASSES) do
        for _, a in ipairs(by[cls] or {}) do
            local path = valid(a) and fullpath(a)
            if level_placed(path) then
                local comps = {}
                if spec == "actor" then
                    comps[#comps + 1] = { name = "@actor", c = a, actor = true }
                elseif type(spec) == "table" then
                    for _, prop in ipairs(spec) do
                        local c = try(function() return a[prop] end)
                        if valid(c) then comps[#comps + 1] = { name = prop, c = c } end
                    end
                else
                    local root = try(function() return a:K2_GetRootComponent() end)
                    pcall(function()
                        local list = a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SceneComponent"))
                        for i = 1, #list do
                            local c = list[i]:get()
                            if valid(c) and not (valid(root) and c:GetAddress() == root:GetAddress()) then
                                local n = c:GetFName():ToString()
                                local cn = c:GetClass():GetFName():ToString()
                                -- only things that can visibly move: meshes and plain scene pivots
                                if cn:find("Mesh") or cn == "SceneComponent" then comps[#comps + 1] = { name = n, c = c } end
                            end
                        end
                    end)
                end
                local al = try(function() return a:K2_GetActorLocation() end)
                local aaddr = addr(a)
                for _, it in ipairs(comps) do
                    local key = pkey_esc(path .. "|" .. it.name)
                    local old = Pose.byKey[key]
                    local caddr = addr(it.c)
                    local e = { key = key, comp = it.c, actor = it.actor, apath = path, aaddr = aaddr, caddr = caddr, lgen = P.LevelGen or 0 }
                    -- reuse the old entry only if it is the very same object (compared by address, never touched)
                    if old and old.caddr and old.caddr == caddr and old.aaddr == aaddr then e = old else
                        local ok, v = pcall(read_pose, it.c, it.actor)
                        e.last = ok and v or nil
                    end
                    if al then e.pos = { al.X, al.Y, al.Z } end
                    parts[#parts + 1] = e
                    byKey[key] = e
                end
            end
        end
    end
    Pose.parts, Pose.byKey = parts, byKey
end

local function pose_send(e, v, final)
    Coop.send_event("pose", ("%s %.2f %.2f %.2f %.1f %.1f %.1f %d"):format(e.key, v[1], v[2], v[3], v[4], v[5], v[6], final and 1 or 0))
end

local function pose_tick(dt)
    if Pose.off or not Coop.active() then return end
    local t = now()
    if P.Census.fresh and Pose.gen ~= P.Census.gen then       -- new census: levels changed (new areas) or every 30-60 s
        Pose.gen = P.Census.gen
        local c0 = os.clock()
        local ok, err = pcall(pose_scan)
        if not ok then pfail("scan", err) end
        local S = P.Perf and P.Perf.sec
        if S then S.x_pscan = (S.x_pscan or 0) + os.clock() - c0 end
        if os.clock() - c0 > 0.005 then log("slow: pose scan %.1f ms (%d parts)", (os.clock() - c0) * 1000, #Pose.parts) end
    end
    -- remote targets: ease towards them every frame
    for _, e in ipairs(Pose.parts) do
        if e.target and e.remote_until and t < e.remote_until and alive(e) then
            local cur, tg = e.last or e.target, e.target
            local k = math.min(1, dt * 15)
            local v = {}
            for i = 1, 3 do v[i] = cur[i] + ((((tg[i] - cur[i] + 540) % 360) - 180) * k) end
            for i = 4, 6 do v[i] = cur[i] + (tg[i] - cur[i]) * k end
            local ok, err = pcall(write_pose, e, v)
            if not ok then pfail("apply", err) end
        end
    end
    if t - Pose.read_at < 0.1 then return end
    Pose.read_at = t
    -- only parts near this player can be moved by this player; far ones are just re-checked rarely
    local me = Game.pawn and try(function() return Game.pawn:K2_GetActorLocation() end)
    local slow = t - (Pose.slow_at or 0) > 2
    if slow then Pose.slow_at = t end
    for _, e in ipairs(Pose.parts) do
        local near = true
        if me and e.pos and not e.actor then
            local dx, dy, dz = e.pos[1] - me.X, e.pos[2] - me.Y, e.pos[3] - me.Z
            near = dx * dx + dy * dy + dz * dz < 2500 * 2500
        end
        -- 1.7.7: the game settling a part right after a remote pose is not this player moving it (that echo
        -- went back as a new final pose and the two games fought over it)
        local echo = e.remote_until and t < e.remote_until + 1.5
        if echo and not (t < e.remote_until) and alive(e) then
            local okr, vr = pcall(read_pose, e.comp, e.actor); if okr then e.last = vr end
        elseif (near or e.moving) and not echo and alive(e) then
            local ok, v = pcall(read_pose, e.comp, e.actor)
            if ok then
                if pose_diff(v, e.last) then
                    e.last, e.moved_at, e.moving = v, t, true
                    if t - (e.sent_at or 0) > 0.08 then e.sent_at = t; pose_send(e, v, false) end
                elseif e.moving and t - (e.moved_at or 0) > 0.6 then
                    e.moving = false
                    Pose.final[e.key] = v
                    pose_send(e, v, true)                         -- came to rest: the final pose
                elseif not e.moving then
                    -- after a level reload a part is back at its start pose: put it where it was left
                    local fv = Pose.final[e.key]
                    if fv and pose_diff(v, fv) and not e.final_applied then   -- 1.7.7: once per object (was every 2 s)
                        e.final_applied = true
                        e.target, e.remote_until = fv, t + 0.8
                    end
                end
            end
        end
    end
end

Coop.on("pose", function(from, rest)
    if P.old_progress and P.old_progress(from) then return end
    local key, a, b, c, x, y, z, fin = rest:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%d)")
    if not key then return end
    local v = { tonumber(a), tonumber(b), tonumber(c), tonumber(x), tonumber(y), tonumber(z) }
    -- public rooms: ignore garbage (nan / absurd values)
    for i = 1, 6 do if not v[i] or v[i] ~= v[i] or math.abs(v[i]) > 2000000 then return end end
    local e = Pose.byKey[key]
    if e and not e.actor and e.last then
        -- a part moves within its object: a relative offset of more than 30 m is not a real pose
        for i = 4, 6 do if math.abs(v[i] - e.last[i]) > 3000 then return end end
    end
    if fin == "1" then Pose.final[key] = v end
    if not e then return end                       -- not loaded here: the final pose is applied when it is
    e.target, e.remote_until, e.moving = v, now() + (fin == "1" and 1.5 or 0.8), false
end)
-- late joiners get every final pose
table.insert(Handlers.join, function(id)
    for key, v in pairs(Pose.final) do
        Coop.send_to(id, "pose", ("%s %.2f %.2f %.2f %.1f %.1f %.1f 1"):format(key, v[1], v[2], v[3], v[4], v[5], v[6]))
    end
end)
table.insert(Handlers.unload, function() Pose.parts, Pose.byKey, Pose.scan_at, Pose.alive_cache = {}, {}, -100, {} end)

------------------------------------------------------------------ animation sync (Chapter 1 bridges)
-- Some pullable things are animated skeletal meshes: pulling plays an animation (the catwalks in the
-- Make-A-Friend factory). Their transforms never change, so pose sync can't see them. Instead the
-- animation asset and its position are synced (live while it plays, and the final position).
local ANIM_SYNC = { TwoWayBridge_BP_C = { "SkeletalMesh_Bridge" }, MachineBridgeOneWay_BP_C = { "SkeletalMesh" } }
local Anim = { parts = {}, byKey = {}, final = {}, scan_at = -100, read_at = 0 }
for k in pairs(ANIM_SYNC) do CENSUS_WANT[k] = true end
P.Anim = Anim      -- diagnostics
local function anim_read(c)
    local si = c.AnimScriptInstance
    local asset = si and si:GetAddress() ~= 0 and si.CurrentAsset
    local ap = (asset and asset:GetAddress() ~= 0) and fullpath(asset) or ""
    return { ap, c:GetPosition() }
end
local function anim_scan()
    Anim.scan_at = now()
    local parts, byKey = {}, {}
    for cls, props in pairs(ANIM_SYNC) do
        for _, a in ipairs(census()[cls] or {}) do
            local path = valid(a) and fullpath(a)
            if level_placed(path) then
                for _, prop in ipairs(props) do
                    local c = try(function() return a[prop] end)
                    if valid(c) then
                        local key = pkey_esc(path .. "|" .. prop)
                        local e = Anim.byKey[key]
                        local caddr = addr(c)
                        if not (e and e.caddr == caddr) then
                            e = { key = key, comp = c, apath = path, aaddr = addr(a), caddr = caddr, lgen = P.LevelGen or 0 }
                            local ok, v = pcall(anim_read, c)
                            e.last = ok and v or nil
                        end
                        parts[#parts + 1] = e
                        byKey[key] = e
                    end
                end
            end
        end
    end
    Anim.parts, Anim.byKey = parts, byKey
end
local function anim_apply(e, asset, pos)
    local c = e.comp
    if not e.last or e.last[1] ~= asset then
        local obj = StaticFindObject(asset)
        if not (obj and obj:IsValid()) then return end
        c:PlayAnimation(obj, false)
    end
    c:SetPosition(pos, false)
    -- no Stop(): stopping the bridge animation froze both games once; it plays on to its end like the sender's
    e.last = { asset, pos }
    e.remote_until = now() + 0.6
end
local function anim_tick()
    if Pose.off or not Coop.active() then return end
    local t = now()
    if P.Census.fresh and Anim.gen ~= P.Census.gen then
        Anim.gen = P.Census.gen
        local ok, err = pcall(anim_scan)
        if not ok then pfail("anim scan", err) end
    end
    if t - Anim.read_at < 0.15 then return end
    Anim.read_at = t
    for _, e in ipairs(Anim.parts) do
        if not (e.remote_until and t < e.remote_until) and alive(e) then
            local ok, v = pcall(anim_read, e.comp)
            if ok and v[1] ~= "" then
                local last = e.last
                if not last or last[1] ~= v[1] or math.abs(last[2] - v[2]) > 0.01 then
                    e.last, e.moved_at, e.moving = v, t, true
                    Coop.send_event("apose", ("%s 0 %.4f %s"):format(e.key, v[2], v[1]))
                elseif e.moving and t - (e.moved_at or 0) > 0.6 then
                    e.moving = false
                    Anim.final[e.key] = v
                    Coop.send_event("apose", ("%s 1 %.4f %s"):format(e.key, v[2], v[1]))
                elseif not e.moving then
                    local fv = Anim.final[e.key]          -- after a reload: back to where it was left
                    if fv and (fv[1] ~= v[1] or math.abs(fv[2] - v[2]) > 0.01) then
                        e.remote_until = t + 0.6
                        pcall(anim_apply, e, fv[1], fv[2])
                    end
                end
            end
        end
    end
end
Coop.on("apose", function(from, rest)
    if P.old_progress and P.old_progress(from) then return end
    local key, fin, pos, asset = rest:match("^(%S+) (%d) (%S+) (%S+)$")
    pos = tonumber(pos)
    if not key or not pos or pos ~= pos or pos < 0 or pos > 1000 or not asset:find("^/Game/") then return end
    if fin == "1" then Anim.final[key] = { asset, pos } end
    local e = Anim.byKey[key]
    if e and alive(e) then
        -- animation calls only from the late queue (main.lua Late: after the frame's animation tasks)
        P.late(function()
            if not alive(e) then return end
            local ok, err = pcall(anim_apply, e, asset, pos)
            if not ok then pfail("anim apply", err) end
        end, "anim apply")
        e.moving = false
    end
end)
table.insert(Handlers.join, function(id)
    for key, v in pairs(Anim.final) do Coop.send_to(id, "apose", ("%s 1 %.4f %s"):format(key, v[2], v[1])) end
end)
table.insert(Handlers.unload, function() Anim.parts, Anim.byKey, Anim.scan_at = {}, {}, -100 end)
-- physics props moved by other players: late queue only
-- (Chapter 1 only: the queue only ever ran there; Chapter 3 has a late hook of its own now - main.lua Late - and
-- Chapter 2 calls motion_apply right in motion_tick)
if P.Late and P.CHAPTER == 1 then table.insert(P.Late.every, { function() motion_apply() end, "motion_apply" }) end
-- reading/applying bridge animation: late queue only (never inside an actor tick)
if P.CHAPTER == 1 and P.Late then
    table.insert(P.Late.every, { function()
        if not Coop.active() or not Game.pawn or Game.loading then return end
        local ok, err = pcall(anim_tick)
        if not ok then pfail("anim", err) end
    end, "anim_tick" })
end

------------------------------------------------------------------ minigame sync (Chapter 2)
-- Shared progress in the game-station games: whoever wins the game wins it for everyone (the room opens
-- for all, nobody has to replay it). Everyone plays their own pattern; rounds/mistakes are not shared
-- (SuccessfulRound only runs part of the round logic when called from outside - tested, left out).
-- Whack-a-Wuggy is played TOGETHER: every hit ("Add Hit") counts in every game, so both players' hits add up
-- to the 40 needed. (Statues is an escape - each player has to get out themselves - so it is not shared.)
local MINIGAMES = {
    { cls = "GameshowController_C", win = "WinTheGame", wonVar = "GameWon" },                       -- Musical Memory
    -- (no direct win: "Win!"/"Complete Game" called from outside reset the game - tested. Shared hits make
    -- every game reach the 40 hits itself and win on its own.)
    { cls = "Whack-A-Mole_Controller_C", wonVar = "Won Game", share = { "Add Hit" } },               -- Whack-a-Wuggy
}
P.MINIGAMES = MINIGAMES
for _, g in ipairs(MINIGAMES) do CENSUS_WANT[g.cls] = true end
local MG = { hooked = {}, applying = false, scan_at = -100, sent = 0, applied = 0 }
P.MG = MG
local function mg_send(i, kind, obj)
    if MG.applying or not Coop.active() then return end
    local g = MINIGAMES[i]
    local path = fullpath(obj)
    if not (g and path and level_placed(path)) then return end
    local val = 0
    if kind == "round" then val = tonumber(try(function() return obj[g.roundVar] end)) or 0 end
    MG.sent = MG.sent + 1
    Coop.send_event("mg", ("%d %s %d %s"):format(i, kind, val, path))
    log("minigame: shared %s (%s %d)", kind, g.cls, val)
end
local function mg_share_cb(i, j)
    return function(ctx)
        if MG.applying or not Coop.active() then return end
        local o = try(function() return ctx:get() end)
        local path = o and fullpath(o)
        if path and level_placed(path) then Coop.send_event("mgs", ("%d %d %s"):format(i, j, path)); MG.sent = MG.sent + 1 end
    end
end
local function mg_win_cb(i)
    return function(ctx) local o = try(function() return ctx:get() end); if o then mg_send(i, "win", o) end end
end
-- Hooks are registered once per function. One registered right after a load can fail ("UFunction::Func:
-- 0x0", not linked yet): only a hook that really worked is marked done, the others are retried in 5 s.
local ENABLE_MINIGAMES = Cfg.sync_minigames ~= false and Cfg.sync_minigames ~= "false"   -- launcher setting
local function mg_hook(from_census)
    if P.CHAPTER ~= 2 or not ENABLE_MINIGAMES then return end
    MG.retry_at = nil
    MG.scan_at = now()
    MG.ok = MG.ok or {}
    for i, g in ipairs(MINIGAMES) do
        if not MG.hooked[g.cls] then
            MG.cp = MG.cp or {}
            local cp = MG.cp[g.cls]
            if not cp and from_census then
                local a = (census()[g.cls] or {})[1]
                local cls = valid(a) and try(function() return a:GetClass() end)
                cp = cls and fullpath(cls)
                MG.cp[g.cls] = cp
            end
            if cp then
                local all = true
                local wanted = {}
                if g.win then wanted[#wanted + 1] = { g.win, mg_win_cb(i) } end
                for j, fn in ipairs(g.share or {}) do wanted[#wanted + 1] = { fn, mg_share_cb(i, j) } end
                for _, w in ipairs(wanted) do
                    local key = cp .. ":" .. w[1]
                    if not MG.ok[key] then
                        -- 1.7.7: only a live function (a failed RegisterHook leaks C stack inside UE4SS; retried
                        -- every 5 s that ended in "C stack overflow" and a dead mod), and at most 6 failures
                        local fo = try(StaticFindObject, key)
                        local flags = valid(fo) and try(function() return fo:GetFunctionFlags() end)
                        local ok = false
                        if flags and flags ~= 0 then
                            ok = pcall(RegisterHook, key, w[2])
                            -- a RegisterHook that failed is never repeated (each failure leaks UE4SS stack)
                            if not ok then MG.ok[key] = "failed"; log("minigame hook %s failed - not retried", w[1]) end
                        end
                        if ok then MG.ok[key] = true elseif MG.ok[key] ~= "failed" then all = false end
                    end
                end
                MG.fails = MG.fails or {}
                if all then MG.hooked[g.cls] = true
                else
                    MG.fails[g.cls] = (MG.fails[g.cls] or 0) + 1
                    MG.cp[g.cls] = nil                          -- look the class up again next time
                    if MG.fails[g.cls] < 6 then MG.retry_at = now() + 5 end
                end
                log("minigame sync for %s: %s", g.cls, all and "on" or "retrying")
            end
        end
    end
end
-- a shared step of a minigame (e.g. a Whack-a-Wuggy hit) done by another player: do it here too
Coop.on("mgs", function(from, rest)
    local i, j, path = rest:match("^(%d+) (%d+) (%S+)$")
    local g = i and MINIGAMES[tonumber(i)]
    local fn = g and g.share and g.share[tonumber(j)]
    if not (fn and level_placed(path)) then return end
    local a = StaticFindObject(path)
    if not (a and a:IsValid()) then return end
    if try(function() return a[g.wonVar] end) == true then return end
    MG.applying = true
    pcall(function() a[fn](a) end)
    MG.applying = false
    MG.applied = MG.applied + 1
end)
Coop.on("mg", function(from, rest)
    local i, kind, val, path = rest:match("^(%d+) (%a+) (%-?%d+) (%S+)$")
    i, val = tonumber(i), tonumber(val)
    local g = i and MINIGAMES[i]
    if not (g and (kind == "round" or kind == "win") and level_placed(path)) then return end
    local a = StaticFindObject(path)
    if not (a and a:IsValid()) then return end
    if try(function() return a[g.wonVar] end) == true then return end          -- already won here
    if kind == "round" then
        local r = tonumber(try(function() return a[g.roundVar] end))
        if r ~= val then return end                                         -- not on that round (any more)
    end
    MG.applying = true
    local ok, err = pcall(function() a[kind == "win" and g.win or g.round](a) end)
    MG.applying = false
    MG.applied = MG.applied + 1
    log("minigame: %s from %s applied (%s) %s", kind, pname(from), g.cls, ok and "" or tostring(err))
    popup(kind == "win" and (pname(from) .. " won the game for everyone") or (pname(from) .. " cleared the round"))
end)

------------------------------------------------------------------ wiring
-- Alone in a room for a while: the usual reason is a different code or a different chapter (rooms are
-- per chapter - a Chapter 2 code typed into Chapter 1 opens an empty Chapter 1 room). Say so once.
local Alone = { since = nil, told = false }
local function alone_tick()
    if Alone.told or not Coop.active() then return end
    if next(Net.players) ~= nil then Alone.told = true; return end      -- someone was here: never nag
    if tostring(P.Config.room or "") == "public" then return end
    Alone.since = Alone.since or now()
    if now() - Alone.since > 45 then
        Alone.told = true
        popup(("Nobody in room %s yet. Everyone needs the same code AND the same chapter (Chapter %d)."):format(tostring(P.Config.room), P.CHAPTER or 0))
    end
end

table.insert(Handlers.tick, function(dt, have)
    if not have then return end
    local crumb = P.crumb or function() end
    -- experimental chapters: only popups (no prop / pose / minigame scans) unless "Try world sync" is on
    if P.EXPERIMENTAL and not (Cfg.exp_world == true or Cfg.exp_world == "true") then
        crumb("extra: popups"); popups_tick()
        crumb("extra: alone"); pcall(alone_tick)
        return
    end
    -- levels are being torn down / loaded (dying, teleport, area unloaded): no scans over the world's objects
    -- and no moving of props until it is over (see P.Quiet in coop_world)
    if P.quiet and P.quiet() then crumb("extra: popups (quiet)"); popups_tick(); return end
    crumb("extra: census")
    local cc = os.clock()
    pcall(census_step)
    if os.clock() - cc > 0.008 then log("slow: census step %.1f ms", (os.clock() - cc) * 1000) end
    crumb("extra: popups"); popups_tick()
    crumb("extra: alone"); pcall(alone_tick)
    local c0 = os.clock()
    crumb("extra: motion"); motion_tick(dt)
    local c1 = os.clock()
    crumb("extra: pose"); pose_tick(dt)
    local S = P.Perf and P.Perf.sec
    if S then S.x_motion = (S.x_motion or 0) + c1 - c0; S.x_pose = (S.x_pose or 0) + os.clock() - c1 end
    if P.CHAPTER == 2 and P.Census.fresh and MG.gen ~= P.Census.gen then MG.gen = P.Census.gen; crumb("extra: minigames"); pcall(mg_hook, true)
    elseif MG.retry_at and now() > MG.retry_at then pcall(mg_hook, false) end
    crumb("extra: done")
    -- bridges are skeletal meshes animated in parallel worker tasks: reading/setting their animation
    -- inside the player's tick waited on those tasks and froze the game (seen in a debugger). Run it at
    -- UE4SS's game-thread point instead (outside any actor tick), at most one job queued at a time.
    -- (bridge animation sync runs from the late queue, see below / main.lua Late)
end)
table.insert(Handlers.unload, function()
    -- the level is going away: forget every engine object
    Popup.actors, Popup.cls = {}, nil
    Motion.tracked, Motion.scan_at = {}, -100
    -- the candidate list holds objects of the old world; the next list is fetched 10 s after the load
    -- (right after it only a handful of actors exist yet)
    Motion.smchk = {}
end)
-- the class dump (debug) used to run automatically and froze/crashed big levels; now only on request
RegisterConsoleCommandHandler("coop_dump", function(_, _, out)
    local ok, err = pcall(dump_classes)
    pcall(function() out:Log(ok and "class dump written" or ("class dump failed: " .. tostring(err))) end)
    return true
end)

------------------------------------------------------------------ deep dump (file trigger, CH2 has no console)
-- Create ue4ss\Mods\PoppyCoop\dump_now.txt (content = label). Writes deepdump_<label>.txt with the player's,
-- its components' and GrabPack/hand actors' functions and current property values. Read-only.
local SIMPLE = { BoolProperty = 1, IntProperty = 1, ByteProperty = 1, FloatProperty = 1, EnumProperty = 1, ObjectProperty = 1, NameProperty = 1 }
local function fmtval(v, ptype)
    local t = type(v)
    if t == "boolean" or t == "number" or t == "string" then return tostring(v) end
    if t == "userdata" and ptype == "ObjectProperty" then
        local ok, r = pcall(function() if v:IsValid() then return v:GetFName():ToString() end return "None" end)
        return ok and tostring(r) or "?"
    end
    if t == "userdata" and ptype == "NameProperty" then
        local ok, r = pcall(function() return v:ToString() end)
        return ok and tostring(r) or "?"
    end
    return "(" .. t .. ")"
end
local function dump_obj(lines, obj, title)
    local cls = try(function() return obj:GetClass() end)
    if not valid(cls) then return end
    local cname = tostring(fullpath(cls))
    lines[#lines + 1] = ("== %s %s (class %s)"):format(title, tostring(try(function() return obj:GetFName():ToString() end)), cname)
    if cname:find("/Script/", 1, true) == 1 then return end           -- engine/native class: name only
    local fns, props = {}, {}
    pcall(function() cls:ForEachFunction(function(f) fns[#fns + 1] = f:GetFName():ToString() end) end)
    pcall(function() cls:ForEachProperty(function(pr)
        props[#props + 1] = { pr:GetFName():ToString(), pr:GetClass():GetFName():ToString() }
    end) end)
    table.sort(fns)
    lines[#lines + 1] = ("  %d functions, %d properties (own class only)"):format(#fns, #props)
    for _, f in ipairs(fns) do lines[#lines + 1] = "    fn " .. f end
    for _, pr in ipairs(props) do
        local n, ty = pr[1], pr[2]
        local v = ""
        if SIMPLE[ty] then
            local ok, raw = pcall(function() return obj[P.nm(n)] end)
            v = " = " .. (ok and fmtval(raw, ty) or "?")
        end
        lines[#lines + 1] = ("    pr %s : %s%s"):format(n, ty, v)
    end
end
local function deep_dump(label)
    local lines = { ("PoppyCoop deep dump '%s' - player %s - chapter %s - %s"):format(label, tostring(P.Config.name), tostring(P.CHAPTER), os.date("%Y-%m-%d %H:%M:%S")) }
    local gi = try(function() return FindFirstOf("GameInstance") end)
    if valid(gi) then dump_obj(lines, gi, "GAMEINSTANCE") end
    local pc = try(function() return UEHelpers.GetPlayerController() end)
    if valid(pc) then dump_obj(lines, pc, "CONTROLLER") end
    local pawn = Game.pawn
    if not valid(pawn) then lines[#lines + 1] = "no pawn" else
        dump_obj(lines, pawn, "PAWN")
        local comps = try(function() return pawn:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent")) end)
        if comps then
            for i = 1, math.min(#comps, 80) do
                local c = try(function() return comps[i]:get() end)
                if valid(c) then
                    dump_obj(lines, c, "COMPONENT")
                    local ca = try(function() return c.ChildActor end)
                    if valid(ca) then dump_obj(lines, ca, "CHILDACTOR") end
                end
            end
        end
    end
    local f = io.open(P.MOD_DIR .. "\\deepdump_" .. label .. ".txt", "w")
    if f then f:write(table.concat(lines, "\n"), "\n"); f:close() end
    log("wrote deep dump '%s' (%d lines)", label, #lines)
end
-- dev exec (CH2 debugging without restarts): ue4ss\Mods\PoppyCoop\exec_now.txt = "<player name>" on the
-- first line, Lua code below. Runs in the game thread; result/errors -> exec_out_<name>.txt
local function run_exec()
    local fn = P.MOD_DIR .. "\\exec_now.txt"
    local f = io.open(fn, "r")
    if not f then return end
    local who = f:read("*l") or ""
    local code = f:read("*a") or ""
    f:close()
    if who ~= tostring(P.Config.name) then return end
    os.remove(fn)
    local out = {}
    local env = setmetatable({ P = P, Game = Game, log = log, try = try, valid = valid,
        out = function(...) local t = {} for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end out[#out + 1] = table.concat(t, "\t") end },
        { __index = _G })
    if P.crumb then P.crumb("dev exec: " .. code:gsub("%s+", " "):sub(1, 70)) end
    local chunk, err = load(code, "exec", "t", env)
    local res
    if chunk then local ok, r = pcall(chunk); res = (ok and "OK " or "ERROR ") .. tostring(r) else res = "COMPILE " .. tostring(err) end
    out[#out + 1] = res
    local o = io.open(P.MOD_DIR .. "\\exec_out_" .. tostring(P.Config.name) .. ".txt", "w")
    if o then o:write(table.concat(out, "\n"), "\n"); o:close() end
end
local dump_check = 0
-- developer tools (deep dump, exec) only run when ue4ss\Mods\PoppyCoop\dev_exec_on.txt exists
local DEV_TOOLS = (function() local f = io.open(P.MOD_DIR .. "\\dev_exec_on.txt", "r"); if f then f:close(); return true end return false end)()
table.insert(Handlers.tick, function(dt, have)
    if not DEV_TOOLS then return end
    dump_check = dump_check + (dt or 0)
    if dump_check < 2 then return end
    dump_check = 0
    pcall(run_exec)
    local fn = P.MOD_DIR .. "\\dump_now.txt"
    local f = io.open(fn, "r")
    if not f then return end
    local line = f:read("*l") or "x"
    f:close()
    local lbl, who = line:match("^(%S+)%s+(%S+)")
    if who and who ~= tostring(P.Config.name) then return end   -- meant for the other game window
    os.remove(fn)
    local label = ((lbl or line) .. "_" .. tostring(P.Config.name)):gsub("[^%w_%-]", "_")
    if label == "" then label = "x" end
    local ok, err = pcall(deep_dump, label)
    if not ok then log("deep dump failed: %s", tostring(err)) end
end)
-- dev exec also outside of gameplay (main menu, loading): poll once a second on the game thread.
-- Only when a dev file exists, so normal players never run anything here.
local function dev_exec_enabled()
    local f = io.open(P.MOD_DIR .. "\\dev_exec_on.txt", "r")
    if f then f:close(); return true end
    return false
end
if dev_exec_enabled() then
    LoopAsync(1000, function()
        -- in game the tick runs the exec file; queueing a job every second as well put Lua on UE4SS's
        -- ExecuteInGameThread queue all the time (suspected in the freezes) - menu only now
        -- round 8 (crash group D: UE4SS+0xb8820c = RegisterHook on the game thread while a LoopAsync runs Lua, e.g. the
        -- level-script hooks after a death reload): once we are in game this loop ENDS for good - in game the mod tick
        -- (a game-thread hook) runs the exec file every 2 s (DEV_TOOLS handler above). Test tools start the map from
        -- the main menu once; a later return to the menu has no menu poller any more (test-only file, accepted).
        if Game.pawn ~= nil or (P.game_time and P.game_time() > 0 and Game.map ~= "?" and Game.map ~= "MainMenu") then
            log("dev exec: in game - menu poller stopped (the mod tick runs the exec file)")
            return true
        end
        ExecuteInGameThread(function()
            -- never touch cached objects here: during a level change they are already freed
            -- (IsValid on a freed object crashes UE4SS). The exec file is consumed once, so running
            -- it from here and from the game tick is harmless.
            pcall(run_exec)
        end)
        return false
    end)
    log("dev exec: menu poller on")
end
Coop.on("ping_popup", function(from, msg) popup(pname(from) .. ": " .. tostring(msg)) end)

log("extras loaded (popups=%s physics=%s huggy=%s)", tostring(ENABLE_POPUPS), tostring(ENABLE_PHYSICS), tostring(ENABLE_HUGGY))
-- 1.9.1: name the other mods that can crash the game together with any Lua mod (UE4SS 3.0.1: LoopAsync that calls
-- ExecuteInGameThread all the time, see main.lua's CH3 loop). Log only, so a crash report shows it at once.
pcall(function()
    local f = io.open(P.MOD_DIR .. "\\..\\mods.txt", "r")
    if not f then return end
    local bad = {}
    for line in f:lines() do
        local m = line:match("^%s*([%w_%-]+)%s*:%s*1")
        local s = m and m ~= "PoppyCoop" and io.open(P.MOD_DIR .. "\\..\\" .. m .. "\\Scripts\\main.lua", "r")
        if s then
            local code = (s:read("*a") or ""):gsub("%-%-[^\n]*", "")
            s:close()
            if code:find("LoopAsync%s*%(") and code:find("ExecuteInGameThread%s*%(") then bad[#bad + 1] = m end
        end
    end
    f:close()
    if #bad > 0 then log("WARNING: mod(s) %s run LoopAsync + ExecuteInGameThread - known to crash UE4SS 3.0.1 now and then", table.concat(bad, ", ")) end
end)

-- New Game: forget where doors, hatches, gates and props were left (they were put back there after every
-- load - in the new game too)
if P.NewGameReset then
    table.insert(P.NewGameReset, function()
        Motion.final, Pose.final, Anim.final = {}, {}, {}
        Pose.sent = {}
    end)
end

-- a streamed area loaded / unloaded: cached parts may belong to freed actors that a reload put at the same
-- address (looked alive, crashed UE4SS) - drop them and rescan
if P.LevelsChanged then
    table.insert(P.LevelsChanged, function()
        P.LevelGen = (P.LevelGen or 0) + 1
        Pose.parts, Pose.byKey, Pose.alive_cache = {}, {}, {}
        Anim.parts, Anim.byKey = {}, {}
        P.Census.want = true
    end)
end

-- a whole new world (respawn, Load Game): parts cached or queued before belong to the old one
table.insert(Handlers.unload, function() P.LevelGen = (P.LevelGen or 0) + 1 end)

-- Chapter 3 (Deep Sleep) ---------------------------------------------------------------------------------------
-- UE 5.1 with UE4SS 3.0.1: pcall does NOT catch UE4SS's own errors there (a wrong engine call ends the whole Lua
-- callback), so every call below has its exact parameter count from the game's PDB, and every object is checked
-- with IsValid before it is used. (in a do-block: its locals don't count against this file's 200)
do
if P.CHAPTER == 3 then
    local SKC = "/Script/Engine.SkeletalMeshComponent"
    -- the friends' figure: a Chapter-2-style toy figure with the GrabPack (coop_fig3.lua; main.lua uses P.Fig3).
    -- Without it (file missing / config ch3_figure=false) the jointed mannequin below with GrabPack hands is used.
    do
        local okf, f3 = pcall(require, "coop_fig3")
        if not okf or type(f3) ~= "table" then log("figure: coop_fig3 not loaded (%s) - mannequin figure", tostring(f3)) end
    end

    -- GrabPack hands on the friends' figures: the jointed figure (main.lua, m1) ends its arms in round fists.
    -- Like Chapter 5 (coop_ch5.lua), each fist gets a real GrabPack hand: the mesh and materials of the local
    -- player's own first-person hands (already loaded - nothing is loaded in UE5 chapters), placed on the fist and
    -- pointing along the forearm. Rotation / scale / offset are tunable live (dev exec: P.H3.yaw = 90 ...).
    local H3 = { on = Cfg.ch3_hands ~= false and Cfg.ch3_hands ~= "false", scale = 1.0, pitch = 0, yaw = -90, roll = 0, fwd = 2 }
    P.H3 = H3
    local Src = { tries = 0, next = 0 }     -- Src.L / Src.R = { mesh = path, mats = { path or false ... }, mirror }
    -- "left" / "right" from a component / actor / mesh name ("SK_LeftHand", "..._Blue", "RightHand" ...)
    local function side_of(txt)
        local l = tostring(txt or ""):lower()
        if not l:find("hand", 1, true) then return nil end
        if l:find("left", 1, true) then return "L" end
        if l:find("right", 1, true) then return "R" end
        if l:find("blue", 1, true) then return "L" end
        if l:find("red", 1, true) then return "R" end
        return nil
    end
    -- the skeletal hand meshes of one actor: { side, mesh path, material paths, mirrored }
    local function hand_comps(actor, cands, seen, extra)
        local cls = StaticFindObject(SKC)
        if not valid(cls) or not valid(actor) then return end
        local list = actor:K2_GetComponentsByClass(cls) or {}
        for i = 1, #list do
            local c = list[i]:get()
            if valid(c) then
                local cname = c:GetFName():ToString()
                local mesh = c:GetSkeletalMeshAsset()
                local mpath = valid(mesh) and fullpath(mesh)
                if mpath then
                    seen[#seen + 1] = cname .. "=" .. mpath
                    local side = side_of(cname) or side_of(extra) or side_of(mpath:match("([^/]+)$"))
                    if side and not cands[side] then
                        local mats = {}
                        local n = tonumber(c:GetNumMaterials()) or 0
                        for k = 0, math.min(n, 8) - 1 do
                            local m = c:GetMaterial(k)
                            mats[k + 1] = valid(m) and fullpath(m) or false
                        end
                        local s = c:K2_GetComponentScale()
                        local mirror = s and ((s.X or 1) * (s.Y or 1) * (s.Z or 1)) < 0 or false
                        cands[side] = { mesh = mpath, mats = mats, mirror = mirror }
                    end
                end
            end
        end
    end
    local function find_hands()
        if Src.ok then return true end
        if Src.tries >= 6 or os.clock() < Src.next then return false end
        Src.tries, Src.next = Src.tries + 1, os.clock() + 5
        local pawn = Game.pawn
        if not valid(pawn) then return false end
        local cands, seen = {}, {}
        -- the player's own components first, then the hand actors (WiredHand) if the hands are actors of their own
        hand_comps(pawn, cands, seen, nil)
        if not (cands.L or cands.R) then
            for _, a in ipairs(FindAllOf("WiredHand") or {}) do
                if valid(a) and not (cands.L and cands.R) then
                    local an = fullpath(a) or ""
                    if not an:find("Default__", 1, true) then
                        hand_comps(a, cands, seen, a:GetClass():GetFName():ToString() .. " " .. a:GetFName():ToString())
                    end
                end
            end
        end
        if Src.tries == 1 or cands.L or cands.R then log("ch3 hands: skeletal meshes seen: %s", table.concat(seen, ", ")) end
        -- one side only: the other one is the same hand mirrored
        if cands.L and not cands.R then cands.R = { mesh = cands.L.mesh, mats = cands.L.mats, mirror = not cands.L.mirror } end
        if cands.R and not cands.L then cands.L = { mesh = cands.R.mesh, mats = cands.R.mats, mirror = not cands.R.mirror } end
        if not cands.L then
            if Src.tries >= 6 then log("ch3 hands: no GrabPack hand mesh found on the player - figures keep their fists") end
            return false
        end
        Src.L, Src.R, Src.ok = cands.L, cands.R, true
        log("ch3 hands: L=%s R=%s", Src.L.mesh, Src.R.mesh)
        return true
    end
    local function spawn_hand(p, side, at)
        local s = Src[side]
        local world = UEHelpers.GetWorld()
        local cls = StaticFindObject("/Script/Engine.SkeletalMeshActor")
        local mesh = s and StaticFindObject(s.mesh)
        if not (valid(world) and valid(cls) and valid(mesh)) then return nil end
        local a = world:SpawnActor(cls, { X = at.X, Y = at.Y, Z = at.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
        if not valid(a) then return nil end
        a:SetActorEnableCollision(false)
        local c = a.SkeletalMeshComponent
        if not valid(c) then a:K2_DestroyActor(); return nil end
        c:SetSkeletalMeshAsset(mesh)
        c:SetCollisionEnabled(0)
        c:SetCastShadow(false)
        for k, mp in ipairs(s.mats) do
            local m = mp and StaticFindObject(mp)
            if valid(m) then c:SetMaterial(k - 1, m) end      -- else the mesh's own material stays
        end
        -- in the figure's parts, so it is destroyed together with the figure
        local n = 0
        for k in pairs(p.parts) do n = math.max(n, k) end
        p.parts[n + 1] = a
        p.paths = p.paths or {}
        p.paths[n + 1] = fullpath(a)
        return a
    end
    local function loc_of(a) return valid(a) and a:K2_GetActorLocation() or nil end
    -- where the figure's fist / elbow is: main.lua's m1_update keeps the world positions it just set (p.m1w),
    -- so no engine read is needed (4 K2_GetActorLocation per figure and frame before)
    local function part_at(p, name)
        local w = p.m1w and p.m1w[name]
        if w then return w end
        return loc_of(p.parts[p.m1[name]])
    end
    local function hands_tick()
        local t = now()
        for _, p in pairs(P.Puppets or {}) do
            if p.m1 and p.parts then
                -- a side that could not be made yet (mesh not found / spawn failed) is tried again every 2 s,
                -- 5 times at most (before, an empty p.h3 left the fists for the rest of the session)
                if (not p.h3 or (p.h3_miss and t >= (p.h3_next or 0))) and (p.h3_tries or 0) < 5 and find_hands() then
                    p.h3 = p.h3 or {}
                    p.h3_tries, p.h3_next, p.h3_miss = (p.h3_tries or 0) + 1, t + 2, nil
                    for _, side in ipairs({ "L", "R" }) do
                        if not p.h3[side] then
                            local fist = p.parts[p.m1["fist" .. side]]
                            local at = valid(fist) and part_at(p, "fist" .. side)
                            if at then p.h3[side] = spawn_hand(p, side, at) end
                            if p.h3[side] then fist:SetActorHiddenInGame(true); p.h3gen = nil else p.h3_miss = true end
                        end
                    end
                end
                -- the figure didn't move (m1_update skipped its engine calls) and nothing was tuned: hands stay too
                local key = (p.m1gen or 0) .. " " .. H3.scale .. " " .. H3.pitch .. " " .. H3.yaw .. " " .. H3.roll .. " " .. H3.fwd
                if p.h3gen == key then goto next_fig end
                p.h3gen = key
                for side, hand in pairs(p.h3 or {}) do
                    local f = valid(hand) and part_at(p, "fist" .. side)
                    local e = f and part_at(p, "elbow" .. side)
                    if f and e then
                        local dx, dy, dz = f.X - e.X, f.Y - e.Y, f.Z - e.Z
                        local len = math.max(0.001, math.sqrt(dx * dx + dy * dy + dz * dz))
                        local yaw = math.deg(math.atan(dy, dx))
                        local pitch = math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy)))
                        hand:K2_SetActorLocationAndRotation(
                            { X = f.X + dx / len * H3.fwd, Y = f.Y + dy / len * H3.fwd, Z = f.Z + dz / len * H3.fwd },
                            { Pitch = pitch + H3.pitch, Yaw = yaw + H3.yaw, Roll = (side == "L" and H3.roll or -H3.roll) }, false, {}, true)
                        local sc = H3.scale
                        local key = sc .. (Src[side] and Src[side].mirror and "m" or "")
                        if p["h3sc" .. side] ~= key then
                            p["h3sc" .. side] = key
                            hand:SetActorScale3D({ X = sc, Y = (Src[side] and Src[side].mirror) and -sc or sc, Z = sc })
                        end
                    end
                end
            end
            ::next_fig::
        end
    end
    if H3.on then
        table.insert(Handlers.tick, function(dt, have)
            if not have or not next(P.Puppets or {}) then return end
            if P.crumb then P.crumb("ch3: hands") end
            hands_tick()
        end)
    end
    -- a new world: the player (and its hands) are new - look again (paths only are kept, but they can be gone)
    table.insert(Handlers.unload, function() Src.L, Src.R, Src.ok, Src.tries, Src.next = nil, nil, nil, 0, 0 end)

    -- death: Chapter 3 has no level reload (InstantDeath -> death screen ~6 s -> the SAME player respawns at the
    -- checkpoint), so main.lua's ClientRestart never runs. The player's IsPlayerAlive() (native, no parameters)
    -- is read 4 times a second: Game.dead drives the fallen figure (state flag 16), the spectator camera and
    -- "Respawn at a friend".
    local D3 = { at = -100 }
    local RESPAWN_TP = Cfg.respawn_at_friend == true or Cfg.respawn_at_friend == "true"
    table.insert(Handlers.tick, function(dt, have)
        if not have then return end
        local t = now()
        if t - D3.at < 0.25 then return end
        D3.at = t
        local pawn = Game.pawn
        if not valid(pawn) then return end
        local pa = pawn:GetAddress()
        if pa ~= D3.pawn then
            -- only a WireCharacter has IsPlayerAlive (calling a function that isn't there can't be caught here)
            D3.pawn, D3.seen_alive, D3.ok = pa, false, false
            local sc = pawn:GetClass()
            for _ = 1, 12 do
                if not (sc and sc:IsValid()) then break end
                local n = sc:GetFName():ToString()
                if n == "WireCharacter" then D3.ok = true; break end
                if n == "Actor" or n == "Object" then break end
                sc = sc:GetSuperStruct()
            end
            if not D3.ok then log("ch3: the player is no WireCharacter - no death check") end
        end
        if not D3.ok then return end
        if Game.loading then D3.false_at = nil; return end
        local alive = pawn:IsPlayerAlive()
        if alive == false and P.CH3 and P.CH3.in_ending and P.CH3.in_ending() then alive = true end   -- (1.8.2)
        if alive == true then D3.seen_alive = true end
        if not D3.seen_alive then return end           -- (not alive yet while the game starts)
        -- one "not alive" sample is not a death (a cutscene / a load can flip it for a moment): it has to stay
        -- so for at least 1 s (5 samples in a row)
        if alive == false then D3.false_at = D3.false_at or t else D3.false_at = nil end
        if alive == false and not Game.dead and t - D3.false_at >= 1 then
            Game.dead = true
            Coop.send_event("died", "InstantDeath")
            log("you died - your friends see you fall")
        elseif alive == true and Game.dead then
            Game.dead = false
            Game.deaths = (Game.deaths or 0) + 1
            -- the same world, but the game put it back to the checkpoint: read everything again and apply the
            -- friends' doors / tags / items / checkpoint once more (coop_ch3.lua)
            if P.CH3 and P.CH3.reset then pcall(P.CH3.reset) end
            if RESPAWN_TP and next(Net.players) then Game.respawn_tp_at = now() + 1.5 end
            log("respawned at the checkpoint%s", RESPAWN_TP and " - going to a friend in a moment" or "")
        end
    end)

    -- hard mode (launcher "Harder enemies"): Chapter 3 runs no census, so the enemies are looked up here every
    -- 8 s (FindAllOf("Character"), ~10-30 ms) - every Character that isn't the player gets +15 % speed per extra
    -- player (at most +45 %), once.
    if Cfg.hard_mode == true or Cfg.hard_mode == "true" then
        local Hd = { at = -100, done = {} }
        table.insert(Handlers.tick, function(dt, have)
            if not have then return end
            local t = now()
            if t - Hd.at < 8 then return end
            Hd.at = t
            local n = 1
            for id in pairs(Net.players) do if id < 900 then n = n + 1 end end
            if n < 2 then return end
            local f = 1 + 0.15 * math.min(3, n - 1)
            local me = valid(Game.pawn) and Game.pawn:GetAddress()
            local keep = {}               -- (only the Characters that still exist: done no longer grows all session)
            for _, a in ipairs(FindAllOf("Character") or {}) do
                if valid(a) then
                    local ad = a:GetAddress()
                    local fn = ad ~= me and fullpath(a) or ""
                    local hk = tostring(ad) .. fn
                    if ad ~= me then keep[hk] = true end
                    if ad ~= me and not Hd.done[hk] then
                        Hd.done[hk] = true
                        local cn = a:GetClass():GetFName():ToString()
                        if not fn:find("Default__", 1, true) and not cn:find("WireCharacter", 1, true) and not cn:find("PlayerBP", 1, true) then
                            local cm = a.CharacterMovement
                            if cm and cm:IsValid() then
                                local v = tonumber(cm.MaxWalkSpeed)
                                if v and v > 0 then cm.MaxWalkSpeed = v * f; log("hard mode: %s x%.2f", cn, f) end
                            end
                        end
                    end
                end
            end
            Hd.done = keep
        end)
        table.insert(Handlers.unload, function() Hd.done = {} end)
    end
    log("Chapter 3 extras: friend hands=%s, death check, hard mode=%s", tostring(H3.on), tostring(Cfg.hard_mode == true or Cfg.hard_mode == "true"))
end
end
