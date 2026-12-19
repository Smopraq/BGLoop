-- BGLoop: auto-queue a chosen battleground, leave when it ends, requeue when back in the world.
-- One addon for two clients: vanilla 1.12.1 and Classic Era 1.14.2. The client is detected at load.
-- Queueing goes through the server's ".join <bg>" command, which opens the battlemaster list.
--
-- 1.12.1: the join happens by itself. Entering a battleground that pops is always left to the
--   player. If the client refuses the join, the "BGLoop: Join / Accept" keybinding does whichever
--   step is pending (accept, leave queue, join); with nothing pending it (re)sends .join.
-- 1.14.2: JoinBattlefield and AcceptBattlefieldPort are blocked without a keypress, so the
--   "BGLoop: Join / Accept" keybinding does whichever one is pending.
--
-- This file must stay valid Lua 5.0 (1.12.1) and Lua 5.1 (1.14.2): no "#", no "...",
-- no string methods (s:find), no "%" operator.

local ADDON = "BGLoop"
local P = "|cFF33CCFF[BGLoop]|r "

-- true on the 1.12.1 client, false on 1.14.2
local VANILLA = (GetBuildInfo == nil) or (SetOverrideBindingClick == nil)
    or (string.find(GetBuildInfo() or "", "^1%.12") ~= nil)

BINDING_HEADER_BGLOOP = "BGLoop"
BINDING_NAME_BGLOOP_ACTION = "Join / Accept battleground"

local BGS = { wsg = "Warsong Gulch", ab = "Arathi Basin", av = "Alterac Valley" }

local JOIN_DELAY = 0        -- send .join the moment you are back in the world
local JOIN_THROTTLE = 20    -- never send .join more often than this

-- Default key for the BGLoop action, bound only when the action has no key and this key is free.
local DEFAULT_KEY = VANILLA and "J" or "Y"
-- Where the BGLoop binding shows in the Key Bindings window.
local BIND_MENU = VANILLA and "Key Bindings > BGLoop" or "Key Bindings > AddOns"

local db
local lastJoinSent = 0
local listOpen = false
local joinArmed = false   -- 1.14: the key is overridden to click Join. 1.12: "press <key> to join" was shown
local armed = false       -- a BG was picked since the addon was last turned on (never reuse an old pick)
local listShown = false   -- the list opened since the last .join (stop retrying)
local lastSig = ""
local leaveScheduled = false
local alert
local joinGen = 0          -- only the newest .join retry chain runs (older ones stop)
local pendingNext = false  -- a queue changed while the list was open: send the next .join when it closes
local staleActive = false  -- just left a BG: its slot can still read "active" for a moment, ignore it
local wasInPvp = false
local autoJoinTried = false   -- 1.12: once per join window

local function out(msg)
    if VANILLA then DEFAULT_CHAT_FRAME:AddMessage(msg) else print(msg) end
end

local function say(msg) out(P .. msg) end

-- Number of entries in a list (works in Lua 5.0 and 5.1).
local function count(t)
    local n = 0
    for _ in ipairs(t) do n = n + 1 end
    return n
end

-- Timers ----------------------------------------------------------------------

local after
if VANILLA then
    -- 1.12 has no C_Timer
    local timers = {}
    local timerFrame = CreateFrame("Frame")
    timerFrame:SetScript("OnUpdate", function()
        local now = GetTime()
        local i = 1
        while i <= table.getn(timers) do
            local t = timers[i]
            if now >= t.at then
                table.remove(timers, i)
                t.fn()
            else
                i = i + 1
            end
        end
    end)
    after = function(delay, fn)
        table.insert(timers, { at = GetTime() + delay, fn = fn })
    end
else
    after = function(delay, fn) C_Timer.After(delay, fn) end
end

-- Battlefield state ---------------------------------------------------------

local function maxSlots()
    if VANILLA then return MAX_BATTLEFIELD_QUEUES or 3 end
    return (GetMaxBattlefieldID and GetMaxBattlefieldID()) or 3
end

-- Returns "active", "confirm", "queued" or nil, plus the slot for that status.
local function bgState()
    local best, slot
    for i = 1, maxSlots() do
        local status = GetBattlefieldStatus(i)
        if status == "active" and staleActive then status = "none" end
        if status == "active" then return "active", i end
        if status == "confirm" then best, slot = "confirm", i
        elseif status == "queued" and not best then best, slot = "queued", i end
    end
    return best, slot
end

local function label(bg) return bg == "all" and "all 3 battlegrounds" or BGS[bg] end

-- Status of the queue for one battleground (queues for others are ignored).
local function stateOf(bg)
    for i = 1, maxSlots() do
        local status, mapName = GetBattlefieldStatus(i)
        if status == "active" and staleActive then status = "none" end
        if mapName == BGS[bg] and status ~= "none" and status ~= "error" then return status, i end
    end
end

-- The battleground to send .join for next, or nil when everything wanted is queued.
-- "all" mode (/bgq) walks AV, WSG, AB and picks the first one not queued yet.
local function nextBG()
    if db.bg ~= "all" then
        if not stateOf(db.bg) then return db.bg end
        return nil
    end
    for _, bg in ipairs({ "av", "wsg", "ab" }) do
        if not stateOf(bg) then return bg end
    end
end

-- Names of other battlegrounds we're still queued for.
local function otherQueues()
    local list = {}
    for i = 1, maxSlots() do
        local status, mapName = GetBattlefieldStatus(i)
        if db.bg ~= "all" and (status == "queued" or status == "confirm") and mapName ~= BGS[db.bg] then table.insert(list, mapName) end
    end
    return list
end

-- Nothing to queue: inside a BG, the selected BG is already queued/invited,
-- or an old queue for another BG still has to be left first (never queue for two).
local function busy()
    return not armed or bgState() == "active" or nextBG() == nil or count(otherQueues()) > 0
end

-- Actions -------------------------------------------------------------------

local function isListOpen()
    return BattlefieldFrame and BattlefieldFrame:IsShown() and true or false
end

local function sendJoin(retry, gen)
    retry = retry or 0
    if not db.enabled then return end
    if retry > 0 and gen ~= joinGen then return end        -- a newer .join replaced this retry chain
    if busy() or isListOpen() then return end             -- inside, selected BG already queued/invited, or list open
    if retry == 0 and GetTime() - lastJoinSent < JOIN_THROTTLE then return end
    if retry == 0 then listShown = false; joinGen = joinGen + 1; gen = joinGen end
    lastJoinSent = GetTime()
    SendChatMessage(".join " .. nextBG(), "WHISPER", nil, UnitName("player"))
    -- If the server dropped it, try again every 1s, up to 3 times (one chain at a time).
    if retry < 3 then
        after(1, function()
            if not listShown and not isListOpen() and not busy() then sendJoin(retry + 1, gen) end
        end)
    end
end

-- A .join went out and its window hasn't opened yet (the retry chain is still covering it).
local function joinWaiting()
    return not listShown and GetTime() - lastJoinSent < 3.5
end

-- Key, join, accept and leave: these differ per client ---------------------------

local leavePending = false
local leaveAll = false   -- /bgx: leave every queue and don't requeue

local armKey, clearKey, leaveTargets, armLeave, autoJoin

if VANILLA then
    -- 1.12.1: the BGLoop key action calls the same functions Blizzard's buttons call
    -- (see BGLoop_DoAction), so no override bindings are needed.

    -- The BGLoop key text (key 1 of the action), never a hardcoded key; nil when the action has no key.
    local function keyText()
        local k1 = GetBindingKey("BGLOOP_ACTION")
        if not k1 then return nil end
        return GetBindingText and GetBindingText(k1, "KEY_") or k1
    end

    local function prompt(text)
        local key = keyText()
        if not key then say("no key bound to BGLoop (" .. BIND_MENU .. ")."); return false end
        say("press |cFFFFD100" .. key .. "|r " .. text)
        return true
    end

    -- which: "join" or "accept". On 1.12 the key itself does the step (see BGLoop_DoAction).
    armKey = function(which)
        if which == "join" then
            if not isListOpen() then return end
            joinArmed = true
        end
        prompt("to " .. which .. ".")
    end

    -- No key press needed on 1.12: try the join straight away. If the client refuses
    -- (nothing changes within 1s) the "press <key>" prompt shows and the key does it instead.
    -- A pop is never entered automatically: the player clicks Enter Battle (or presses the key) themselves.
    autoJoin = function()
        if autoJoinTried or not db.enabled or not isListOpen() then return end
        if busy() or GetTime() - lastJoinSent > 5 then       -- only the window our own .join opened
            if not joinArmed then alert("join") end
            return
        end
        autoJoinTried = true
        local bg = nextBG()
        JoinBattlefield(GetSelectedBattlefield())
        after(1, function()
            if stateOf(bg) then
                if isListOpen() then HideUIPanel(BattlefieldFrame) end
            elseif isListOpen() and db.enabled and not joinArmed then
                alert("join")
            end
        end)
    end

    clearKey = function()
        joinArmed = false
    end

    -- Queue slots to drop: all of them for /bgx, otherwise the ones not for the selected BG.
    leaveTargets = function()
        local slots, any = {}, false
        for i = 1, maxSlots() do
            local status, mapName = GetBattlefieldStatus(i)
            if (status == "queued" or status == "confirm")
                and (leaveAll or db.bg == "all" or mapName ~= BGS[db.bg]) then
                if leaveAll or db.bg ~= "all" then table.insert(slots, i); any = true end
            end
        end
        return slots, any
    end

    -- Leaving a queue: the key leaves the targeted queues directly (same call as the minimap "Leave Queue").
    armLeave = function()
        local slots, any = leaveTargets()
        if not any then leaveAll = false; return false end
        if not leavePending then
            leavePending = true
            if not prompt("to leave " .. count(slots) .. " queue(s).") then
                say("right-click the minimap PvP icon > Leave Queue.")
            end
        end
        return true
    end
else
    -- 1.14.2: JoinBattlefield and AcceptBattlefieldPort can only be called by Blizzard's own UI
    -- (addon calls are blocked even on a keypress, tested 2026-11-06). So while a join or
    -- accept is pending, we temporarily point the BGLoop key at Blizzard's own button with an
    -- override "click" binding: pressing the key clicks that button exactly as a mouse would.
    local owner = CreateFrame("Frame")

    local function findAcceptButton()
        for i = 1, (STATICPOPUP_NUMDIALOGS or 4) do
            local popup = _G["StaticPopup" .. i]
            if popup and popup:IsShown() and popup.which
                and string.find(tostring(popup.which), "BATTLEFIELD") then
                return "StaticPopup" .. i .. "Button1"
            end
        end
    end

    clearKey = function()
        if InCombatLockdown() then return end   -- joinArmed stays set so the watcher retries after combat
        joinArmed = false
        ClearOverrideBindings(owner)
    end

    -- Every key the user has on the BGLoop action (key 1 and key 2), never a hardcoded key.
    -- Returns the display text, or nil when the action has no key.
    local function overrideKeys(button, mouse)
        local k1, k2 = GetBindingKey("BGLOOP_ACTION")
        if not k1 then return nil end
        SetOverrideBindingClick(owner, true, k1, button, mouse)
        if k2 then SetOverrideBindingClick(owner, true, k2, button, mouse) end
        return GetBindingText and GetBindingText(k1, "KEY_") or k1
    end

    -- which: "join" or "accept"
    armKey = function(which)
        local button = (which == "join") and "BattlefieldFrameJoinButton" or findAcceptButton()
        if not button or not _G[button] then return end
        if InCombatLockdown() then
            say("in combat, click the button yourself to " .. which .. ".")
            return
        end
        ClearOverrideBindings(owner)
        local key = overrideKeys(button, "LeftButton")
        if not key then say("no key bound to BGLoop (" .. BIND_MENU .. ")."); return end
        joinArmed = (which == "join")
        say("press |cFFFFD100" .. key .. "|r to " .. which .. ".")
    end

    -- Leaving a queue is Blizzard-only too, so the key clicks Blizzard's minimap PvP menu:
    -- first press opens it (right-click), second press clicks "Leave Queue" for the old BG.
    local function bindKeyTo(button, mouse, text)
        if InCombatLockdown() or not _G[button] then return false end
        ClearOverrideBindings(owner)
        joinArmed = false
        local key = overrideKeys(button, mouse)
        if not key then say("no key bound to BGLoop (" .. BIND_MENU .. ")."); return false end
        say("press |cFFFFD100" .. key .. "|r " .. text)
        return true
    end

    -- Queues to drop: all of them for /bgx, otherwise the ones not for the selected BG.
    leaveTargets = function()
        local set, any = {}, false
        for i = 1, maxSlots() do
            local status, mapName = GetBattlefieldStatus(i)
            if (status == "queued" or status == "confirm")
                and (leaveAll or db.bg == "all" or mapName ~= BGS[db.bg]) then
                if leaveAll or db.bg ~= "all" then set[mapName] = true; any = true end
            end
        end
        return set, any
    end

    -- "Leave Queue" entries in the open minimap PvP menu, for the targeted BGs.
    local function findLeaveButtons()
        local targets = leaveTargets()
        local list, title = {}, nil
        for i = 1, (UIDROPDOWNMENU_MAXBUTTONS or 32) do
            local b = _G["DropDownList1Button" .. i]
            if not b or not b:IsShown() then break end
            local t = b:GetText()
            if t == LEAVE_QUEUE then
                if title and targets[title] then table.insert(list, "DropDownList1Button" .. i) end
            else
                title = t
            end
        end
        return list
    end

    -- One key press clicks every "Leave Queue" entry at once through a Blizzard /click macro.
    local leaveBtn = CreateFrame("Button", "BGLoopLeaveButton", UIParent, "SecureActionButtonTemplate")
    leaveBtn:RegisterForClicks("AnyUp", "AnyDown")
    leaveBtn:SetAttribute("type", "macro")

    armLeave = function()
        local _, any = leaveTargets()
        if not any then leaveAll = false; return false end
        leavePending = true
        if DropDownList1 and DropDownList1:IsShown() and not InCombatLockdown() then
            local list = findLeaveButtons()
            local n = count(list)
            if n > 0 then
                local lines = {}
                for i = n, 1, -1 do table.insert(lines, "/click " .. list[i]) end
                leaveBtn:SetAttribute("macrotext", table.concat(lines, "\n"))
                return bindKeyTo("BGLoopLeaveButton", "LeftButton", "to leave " .. n .. " queue(s).")
            end
        end
        if bindKeyTo("MiniMapBattlefieldFrame", "RightButton", "twice to leave the queue(s).") then return true end
        say("right-click the minimap PvP icon > Leave Queue.")
        return true
    end

    if DropDownList1 then
        DropDownList1:HookScript("OnShow", function()
            if leavePending and db and (db.enabled or leaveAll) then armLeave() end
        end)
    end

    -- Moving away closes the join window without a reliable event, which left the key stuck on a
    -- hidden Join button. Watch it: once the button is gone, hand the key back so it reopens the list.
    local watch, wacc = CreateFrame("Frame"), 0
    watch:SetScript("OnUpdate", function(_, elapsed)
        wacc = wacc + elapsed
        if wacc < 0.2 then return end
        wacc = 0
        if joinArmed then
            local b = _G.BattlefieldFrameJoinButton
            if not (b and b:IsVisible()) then clearKey() end   -- joinArmed means the key is bound to Join only
        end
    end)
end

alert = function(which) armKey(which) end

-- One key press: does whichever step is pending; with nothing pending it (re)sends .join,
-- at most once per JOIN_THROTTLE. On 1.14 a pending step is handled by the override click
-- binding instead, so this function only runs when no override is active.
function BGLoop_DoAction()
    if VANILLA then
        -- accept, leave old queue(s), click Join
        if db and db.enabled then
            local state, slot = bgState()
            if state == "confirm" then
                AcceptBattlefieldPort(slot, 1)
                StaticPopup_Hide("CONFIRM_BATTLEFIELD_ENTRY", slot)
                return
            end
        end
        if db and leavePending then
            local slots, any = leaveTargets()
            if any then
                for _, i in ipairs(slots) do AcceptBattlefieldPort(i, nil) end
                return
            end
        end
        if db and db.enabled and isListOpen() then
            BattlefieldFrameJoinButton_OnClick()
            return
        end
    end
    -- Safe to press repeatedly: sendJoin is throttled, so idle presses do nothing.
    -- Trace: one line per key press showing which path ran.
    if not db or not db.enabled then say("Key: addon is off."); return end
    if not armed then say("Key: no BG picked, use /bga /bgb /bgw /bgq."); return end
    if bgState() == "active" then say("Key: inside a battleground."); return end
    if nextBG() == nil then say("Key: " .. label(db.bg) .. " already queued or invited."); return end
    if count(otherQueues()) > 0 then say("Key: still queued for another BG."); return end
    if not VANILLA and isListOpen() then say("Key: join window is open (key not clicking Join: override missing)."); return end
    if joinWaiting() then say("Key: .join sent, waiting for the window."); return end
    say("Key: sending .join " .. nextBG())
    lastJoinSent = 0   -- a key press always reopens the window now
    sendJoin()
end

-- Leave the instant a winner exists. Checked on several events plus a fast poll, because
-- the winner can arrive with the scoreboard update rather than a status update.
local function checkLeave()
    if not db or not db.enabled or leaveScheduled then return end
    if GetBattlefieldWinner() and bgState() == "active" then
        leaveScheduled = true
        LeaveBattlefield()
        say("battle over, left.")
    end
end

local poll = CreateFrame("Frame")
local acc = 0
poll:SetScript("OnUpdate", function(_, elapsed)
    acc = acc + (elapsed or arg1)      -- 1.14 passes elapsed, 1.12 sets arg1
    if acc < 0.1 then return end
    acc = 0
    checkLeave()
end)
poll:Hide()

local function scheduleRequeue()
    if not db.enabled then return end
    local inInstance = IsInInstance()
    if inInstance then return end
    if JOIN_DELAY > 0 then after(JOIN_DELAY, function() sendJoin() end) else sendJoin() end
end

-- Events --------------------------------------------------------------------

-- Moving away closes the join window, and BATTLEFIELDS_CLOSED does not always fire for that.
-- Drop the join key state then, so the key goes back to reopening the list.
local function onListHide()
    listOpen = false
    autoJoinTried = false
    if joinArmed then clearKey() end
    if pendingNext and db and db.enabled then        -- a queue was joined while the list was open
        pendingNext = false
        after(0, function() lastJoinSent = 0; sendJoin() end)
    end
end

if BattlefieldFrame then
    if VANILLA then
        local oldOnHide = BattlefieldFrame:GetScript("OnHide")
        BattlefieldFrame:SetScript("OnHide", function()
            if oldOnHide then oldOnHide() end
            onListHide()
        end)
    else
        BattlefieldFrame:HookScript("OnHide", onListHide)
    end
end

local function onLoaded()
    BGLoopDB = BGLoopDB or {}
    db = BGLoopDB
    if db.remember == nil then db.remember = true end
    if VANILLA then db.autoEnter = nil end              -- old 1.12 /bge setting, feature removed
    db.bg = (BGS[db.bg or ""] or db.bg == "all") and db.bg or "av"
    -- /bgs on: after a reload/relog carry on with the last pick (queues are kept, only missing ones are sent).
    if db.remember and db.picked then
        db.enabled = true
        armed = true
        say("loaded, |cFF00FF00ON|r for " .. label(db.bg) .. " (remembered, /bgs to turn off).")
    else
        db.enabled = false
        db.picked = false
        say("loaded, |cFFFF4444OFF|r. Pick a battleground: /bga /bgb /bgw /bgq. /bgh for help.")
    end
end

local function onEnteringWorld()
    leaveScheduled = false
    local _, it = IsInInstance()
    if it == "pvp" then wasInPvp = true; staleActive = false
    else
        if wasInPvp then staleActive = true end      -- requeue now, don't wait for the old slot to clear
        wasInPvp = false
    end
    -- Checked every login: use whatever key the user has for BGLoop; only if none, bind the
    -- default key (Y on 1.14, J on 1.12) when it is free.
    if (VANILLA or not InCombatLockdown()) and not GetBindingKey("BGLOOP_ACTION") then
        local cur = GetBindingAction(DEFAULT_KEY)
        if cur == nil or cur == "" then
            SetBinding(DEFAULT_KEY, "BGLOOP_ACTION")
            SaveBindings(GetCurrentBindingSet())
            say("bound " .. DEFAULT_KEY .. " to BGLoop (change it in " .. BIND_MENU .. ").")
        else
            say("no key bound to BGLoop (" .. DEFAULT_KEY .. " is used by " .. cur .. "). Set one in " .. BIND_MENU .. ".")
        end
    end
    clearKey()
    if it == "pvp" then poll:Show() else poll:Hide() end
    scheduleRequeue()
end

-- Leaving the old queues finished (or /bgx is done).
local function onLeaveStatus(state)
    if state ~= "confirm" and state ~= "active" then
        local _, any = leaveTargets()
        if any then
            if leavePending then armLeave() end
        elseif leavePending then
            leavePending = false
            clearKey()
            if leaveAll then
                leaveAll = false
                say("left all queues.")
            else
                lastJoinSent = 0
                sendJoin()
            end
        end
    end
end

local function onBattlefieldStatus()
    if leaveAll and not db.enabled then          -- /bgx in progress (BGLoop is off)
        local _, any = leaveTargets()
        if any then armLeave() else leaveAll = false; leavePending = false; clearKey(); say("left all queues.") end
        return
    end
    if staleActive then
        local still = false
        for i = 1, maxSlots() do if GetBattlefieldStatus(i) == "active" then still = true end end
        if not still then staleActive = false end
    end
    if not db.enabled then return end
    local state = bgState()
    if not VANILLA then
        -- 1.14: a pop arms the key to click Accept. 1.12: a pop does nothing (never auto-enter).
        if state == "queued" or state == "active" then clearKey() end
        if state == "confirm" then
            if FlashClientIcon then FlashClientIcon() end
            PlaySound(SOUNDKIT and SOUNDKIT.PVP_THROUGH_QUEUE or 8459)
            after(0.1, function() alert("accept") end)
        end
    end
    if state == "active" then
        checkLeave()
    end
    local sig = ""
    for i = 1, maxSlots() do sig = sig .. tostring(GetBattlefieldStatus(i)) end
    local changed = sig ~= lastSig
    lastSig = sig
    if changed and armed and state ~= "confirm" and state ~= "active" and not IsInInstance() then
        if isListOpen() then pendingNext = true        -- send it as soon as the list closes
        else
            lastJoinSent = 0
            sendJoin()                                 -- queue the next one / requeue right away
        end
    end
    onLeaveStatus(state)
end

local f = CreateFrame("Frame")
-- Register safely: some event names do not exist in every client.
for _, ev in ipairs({ "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "UPDATE_BATTLEFIELD_STATUS", "BATTLEFIELDS_SHOW", "BATTLEFIELDS_CLOSED", "UPDATE_BATTLEFIELD_SCORE", "CHAT_MSG_BG_SYSTEM_NEUTRAL" }) do
    pcall(f.RegisterEvent, f, ev)
end

-- 1.14 passes (frame, event, arg1); 1.12 passes nothing and sets the globals event and arg1.
f:SetScript("OnEvent", function(_, ev, a1)
    local e = ev or event
    local a = a1
    if ev == nil then a = arg1 end
    if e == "ADDON_LOADED" then
        if a == ADDON then onLoaded() end
        return
    end
    if not db then return end

    if e == "UPDATE_BATTLEFIELD_SCORE" or e == "CHAT_MSG_BG_SYSTEM_NEUTRAL" then
        checkLeave()
    elseif e == "PLAYER_ENTERING_WORLD" then
        onEnteringWorld()
    elseif e == "BATTLEFIELDS_SHOW" then
        listOpen = true
        listShown = true
        -- once per window, not per server reply
        if VANILLA then
            after(0, autoJoin)
        elseif db.enabled and not joinArmed then
            alert("join")
        end
    elseif e == "BATTLEFIELDS_CLOSED" then
        listOpen = false
        autoJoinTried = false
        if joinArmed then clearKey() end
    elseif e == "UPDATE_BATTLEFIELD_STATUS" then
        onBattlefieldStatus()
    end
end)

-- Slash commands --------------------------------------------------------------

local function showHelp()
    out("--BGLOOP CHAT COMMANDS--")
    out("/BGA - AV")
    out("/BGB - AB")
    out("/BGW - WSG")
    out("/BGQ - All of them")
    out("/BGX - Leave all of them")
    out("/BGS - Remember the pick after reload (toggle)")
end

local function setGlobal(name, value)
    if VANILLA then setglobal(name, value) else _G[name] = value end
end

SLASH_BGLOOP1 = "/bgloop"
SLASH_BGLOOP2 = "/bg"
local SHORT = { w = "wsg", a = "av", b = "ab", q = "all" }
local function run(msg)
    msg = SHORT[msg] or msg
    if msg == "s" then
        db.remember = not db.remember
        say("remember " .. (db.remember and "|cFF00FF00ON|r: the pick survives reloads." or "|cFFFF4444OFF|r: starts off after a reload."))
        return
    end
    if msg == "x" then
        db.enabled = false
        armed = false
        db.picked = false
        say("|cFFFF4444OFF|r.")
        leaveAll = true
        if VANILLA then leavePending = false end
        if not armLeave() then say("not queued.") end
        return
    end
    if BGS[msg] or msg == "all" then
        db.bg = msg
        armed = true
        db.picked = true
        db.enabled = true
        say("|cFF00FF00ON|r for " .. label(msg) .. ".")
        if db.enabled then
            lastJoinSent = 0
            if VANILLA then leavePending = false end
            if not armLeave() then sendJoin() end
        end
    elseif msg == "" then
        armed = false
        db.picked = false
        db.enabled = not db.enabled
        say(db.enabled and "|cFF00FF00ON|r, pick a battleground: /bga /bgb /bgw /bgq." or "|cFFFF4444OFF|r.")
    end
end

SlashCmdList["BGLOOP"] = function(msg)
    if string.find(msg or "", "%S") then showHelp() else run("") end
end

for k in pairs({ a = 1, b = 1, w = 1, q = 1, x = 1, s = 1 }) do
    local key = k
    local id = "BGLOOP_" .. string.upper(key)
    setGlobal("SLASH_" .. id .. "1", "/bg" .. key)
    SlashCmdList[id] = function() run(key) end
end
SLASH_BGLOOPHELP1 = "/bghelp"
SLASH_BGLOOPHELP2 = "/bgh"
SlashCmdList["BGLOOPHELP"] = function() showHelp() end
