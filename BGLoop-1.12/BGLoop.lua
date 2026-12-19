-- BGLoop (1.12.1 port): auto-queue a chosen battleground, leave when it ends, requeue when back in the world.
-- Queueing goes through the server's ".join <bg>" command, which opens the battlemaster list.
-- Join happens by itself; entering a battleground that pops is always left to the player.
-- If the client refuses the join, the "BGLoop: Join / Accept" keybinding does whichever step is
-- pending (accept, leave queue, join); with nothing pending it (re)sends .join.

local ADDON = "BGLoop"
local P = "|cFF33CCFF[BGLoop]|r "

BINDING_HEADER_BGLOOP = "BGLoop"
BINDING_NAME_BGLOOP_ACTION = "Join / Accept battleground"

local BGS = { wsg = "Warsong Gulch", ab = "Arathi Basin", av = "Alterac Valley" }

local JOIN_DELAY = 0        -- send .join the moment you are back in the world
local JOIN_THROTTLE = 20    -- never send .join more often than this

local db
local lastJoinSent = 0
local listOpen = false
local joinArmed = false   -- "press <key> to join" was shown for the open window
local armed = false       -- a BG was picked since the addon was last turned on (never reuse an old pick)
local listShown = false   -- the list opened since the last .join (stop retrying)
local lastSig = ""
local leaveScheduled = false
local alert
local joinGen = 0          -- only the newest .join retry chain runs (older ones stop)
local pendingNext = false  -- a queue changed while the list was open: send the next .join when it closes
local staleActive = false  -- just left a BG: its slot can still read "active" for a moment, ignore it
local wasInPvp = false

local function say(msg) DEFAULT_CHAT_FRAME:AddMessage(P .. msg) end

-- Timers (1.12 has no C_Timer) -------------------------------------------------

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
local function after(delay, fn)
    table.insert(timers, { at = GetTime() + delay, fn = fn })
end

-- Battlefield state ---------------------------------------------------------

local function maxSlots()
    return MAX_BATTLEFIELD_QUEUES or 3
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
    return not armed or bgState() == "active" or nextBG() == nil or table.getn(otherQueues()) > 0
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

-- The BGLoop key text (key 1 of the action), never a hardcoded key; nil when the action has no key.
local function keyText()
    local k1 = GetBindingKey("BGLOOP_ACTION")
    if not k1 then return nil end
    return GetBindingText and GetBindingText(k1, "KEY_") or k1
end

local function prompt(text)
    local key = keyText()
    if not key then say("no key bound to BGLoop (Key Bindings > BGLoop)."); return false end
    say("press |cFFFFD100" .. key .. "|r " .. text)
    return true
end

-- which: "join" or "accept". On 1.12 the key itself does the step (see BGLoop_DoAction).
local function armKey(which)
    if which == "join" then
        if not isListOpen() then return end
        joinArmed = true
    end
    prompt("to " .. which .. ".")
end

alert = armKey

-- No key press needed on 1.12: try the join straight away. If the client refuses
-- (nothing changes within 1s) the "press <key>" prompt shows and the key does it instead.
-- A pop is never entered automatically: the player clicks Enter Battle (or presses the key) themselves.
local autoJoinTried = false   -- once per join window

local function autoJoin()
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

local function clearKey()
    joinArmed = false
end

-- Leaving a queue: the key leaves the targeted queues directly (same call as the minimap "Leave Queue").
local leavePending = false
local leaveAll = false   -- /bgx: leave every queue and don't requeue

-- Queue slots to drop: all of them for /bgx, otherwise the ones not for the selected BG.
local function leaveTargets()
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

local function armLeave()
    local slots, any = leaveTargets()
    if not any then leaveAll = false; return false end
    if not leavePending then
        leavePending = true
        if not prompt("to leave " .. table.getn(slots) .. " queue(s).") then
            say("right-click the minimap PvP icon > Leave Queue.")
        end
    end
    return true
end

-- One key press: accept, leave old queue(s), click Join, or (re)send .join, whichever is pending.
function BGLoop_DoAction()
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
    -- Safe to press repeatedly: sendJoin is throttled, so idle presses do nothing.
    if not db or not db.enabled then say("Key: addon is off."); return end
    if not armed then say("Key: no BG picked, use /bga /bgb /bgw /bgq."); return end
    if bgState() == "active" then say("Key: inside a battleground."); return end
    if nextBG() == nil then say("Key: " .. label(db.bg) .. " already queued or invited."); return end
    if table.getn(otherQueues()) > 0 then say("Key: still queued for another BG."); return end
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
poll:SetScript("OnUpdate", function()
    acc = acc + arg1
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
if BattlefieldFrame then
    local oldOnHide = BattlefieldFrame:GetScript("OnHide")
    BattlefieldFrame:SetScript("OnHide", function()
        if oldOnHide then oldOnHide() end
        listOpen = false
        autoJoinTried = false
        if joinArmed then clearKey() end
        if pendingNext and db and db.enabled then        -- a queue was joined while the list was open
            pendingNext = false
            after(0, function() lastJoinSent = 0; sendJoin() end)
        end
    end)
end

local f = CreateFrame("Frame")
for _, ev in ipairs({ "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "UPDATE_BATTLEFIELD_STATUS", "BATTLEFIELDS_SHOW", "BATTLEFIELDS_CLOSED", "UPDATE_BATTLEFIELD_SCORE", "CHAT_MSG_BG_SYSTEM_NEUTRAL" }) do
    pcall(f.RegisterEvent, f, ev)
end

f:SetScript("OnEvent", function()
    if event == "ADDON_LOADED" then
        if arg1 ~= ADDON then return end
        BGLoopDB = BGLoopDB or {}
        db = BGLoopDB
        if db.remember == nil then db.remember = true end
        db.autoEnter = nil                               -- old /bge setting, feature removed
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
        return
    end
    if not db then return end

    if event == "UPDATE_BATTLEFIELD_SCORE"
        or event == "CHAT_MSG_BG_SYSTEM_NEUTRAL" then
        checkLeave()
        return
    end

    if event == "PLAYER_ENTERING_WORLD" then
        leaveScheduled = false
        local _, it = IsInInstance()
        if it == "pvp" then wasInPvp = true; staleActive = false
        else
            if wasInPvp then staleActive = true end      -- requeue now, don't wait for the old slot to clear
            wasInPvp = false
        end
        -- Use whatever key the user has for BGLoop; only if none, bind J when free.
        if not GetBindingKey("BGLOOP_ACTION") then
            local cur = GetBindingAction("J")
            if cur == nil or cur == "" then
                SetBinding("J", "BGLOOP_ACTION")
                SaveBindings(GetCurrentBindingSet())
                say("bound J to BGLoop (change it in Key Bindings > BGLoop).")
            else
                say("no key bound to BGLoop (J is used by " .. cur .. "). Set one in Key Bindings > BGLoop.")
            end
        end
        clearKey()
        if it == "pvp" then poll:Show() else poll:Hide() end
        scheduleRequeue()

    elseif event == "BATTLEFIELDS_SHOW" then
        listOpen = true
        listShown = true
        after(0, autoJoin)                                       -- once per window, not per server reply

    elseif event == "BATTLEFIELDS_CLOSED" then
        listOpen = false
        autoJoinTried = false
        if joinArmed then clearKey() end

    elseif event == "UPDATE_BATTLEFIELD_STATUS" then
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
end)

-- Slash command ---------------------------------------------------------------

local function showHelp()
    DEFAULT_CHAT_FRAME:AddMessage("--BGLOOP CHAT COMMANDS--")
    DEFAULT_CHAT_FRAME:AddMessage("/BGA - AV")
    DEFAULT_CHAT_FRAME:AddMessage("/BGB - AB")
    DEFAULT_CHAT_FRAME:AddMessage("/BGW - WSG")
    DEFAULT_CHAT_FRAME:AddMessage("/BGQ - All of them")
    DEFAULT_CHAT_FRAME:AddMessage("/BGX - Leave all of them")
    DEFAULT_CHAT_FRAME:AddMessage("/BGS - Remember the pick after reload (toggle)")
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
        leavePending = false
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
            leavePending = false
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
    setglobal("SLASH_" .. id .. "1", "/bg" .. key)
    SlashCmdList[id] = function() run(key) end
end
SLASH_BGLOOPHELP1 = "/bghelp"
SLASH_BGLOOPHELP2 = "/bgh"
SlashCmdList["BGLOOPHELP"] = function() showHelp() end
