-------------------------------------------------------------------------------
-- UI.Waypoint: a key that sets a map waypoint to the place the audit panel
-- names (Alt+W by default; the settings window changes or turns it off)
--
-- While the panel shows an item with a known place (UI.UsedFor's first: a
-- key's treasure or an NPC it is used at, a currency's vendor, a vendor that
-- takes it or that it buys from, then a source such as a seller, a creature
-- or a spot), the key
-- is bound to a hidden button with SetOverrideBindingClick, and the binding
-- is cleared when the panel hides, as the details key's binding is
-- (UI.DetailWindow). Binding calls are blocked in combat, so
-- none is made there: a panel first shown in combat has no key (its hint
-- says "after combat") until PLAYER_REGEN_ENABLED binds it for the panel
-- still showing, and a clear that falls in combat waits for that event. A
-- key bound before combat keeps serving a panel shown in it, so its queued
-- clear is dropped. The button reads the target when clicked, so a key
-- already bound is left alone: a bag slot's tooltip, set again 5 times a
-- second, makes no binding calls. Arm says whether the key is live, and the
-- panel names it only then.
--
-- The button sets the waypoint through the shared setter
-- (CobySuite.Utilities.Waypoint): the game's own pin as Blizzard's map click
-- sets it, a map that takes none (a city's inner map) climbed to its parent,
-- never opening the world map (contract rule 29).
--
-- With TomTom loaded and the waypoint_provider option on "auto" (the
-- default; Cobanyte, 2026-09-28), the waypoint goes to TomTom first, on the
-- map it is given (no climbing), its arrow pointed at it; a TomTom call that
-- fails falls back to the game's pin. Other navigation addons that take
-- TomTom's calls work the same. TomTom hides its arrow while it can't measure
-- the distance (the player in an instance, or on another continent than the
-- waypoint), and the chat line says so.
-------------------------------------------------------------------------------
local Waypoint = {}
Recollect.UI.Waypoint = Waypoint

local Try = Recollect.Utilities.Try
local Config = Recollect.Config

local BUTTON_NAME = "RecollectWaypointButton"

-- The shared setter's seams (CanSet, Point, Set, SuperTrack, MapInfo,
-- WorldPos, MapPos, TomTom, AddTomTom and TomTom's arrow and distance), with
-- this file's own added, so a suite replaces any of them in one table
local setter = CobySuite_Recollect.Utilities.Waypoint.New({ from = "Recollect" })
local seams = setter.seams
seams.InCombat = function() return InCombatLockdown() end
seams.Bind = function(owner, key) SetOverrideBindingClick(owner, true, key, BUTTON_NAME) end
seams.Clear = function(owner) ClearOverrideBindings(owner) end
seams.NpcName = function(npcID) return Recollect.Facts.Vendors.NpcName(npcID) end
seams.ItemName = function(itemID) return Recollect.Facts.Item.Name(itemID) end
seams.CurrencyName = function(currencyID)
  local info = Recollect.Purposes.client.GetCurrencyInfo(currencyID)
  return type(info) == "table" and info.name or nil
end
seams.QuestTitle = function(questID) return C_QuestLog.GetTitleForQuestID(questID) end
-- Whether the item's G code on this creature (data format 22) is Pick
-- Pocket: true, false for another spell, nil when none names it
seams.Pickpocket = function(itemID, npcID)
  local Relations = Recollect.Facts.Relations
  for _, relation in ipairs(Relations.Of(itemID, "gatheredBy")) do
    if relation.npc == npcID then return relation.id == Relations.PICK_POCKET end
  end
  return nil
end

local target = nil        -- the waypoint the key sets now
local bound = false
local boundKey = nil      -- the key bound now ("ALT-W")
local clearAfterCombat = false
local button

-- The configured key ("ALT-W"), or nil when the key is turned off
function Waypoint.Key()
  if Config.Get(Config.Options.WAYPOINT_ENABLED) == false then return nil end
  local key = Config.Get(Config.Options.WAYPOINT_KEY)
  return type(key) == "string" and key ~= "" and key or nil
end

-- "ALT-W" as "Alt+W" (CobySuite.Utilities.FormatKeyText, as the settings show keys)
function Waypoint.KeyText(key)
  return CobySuite_Recollect.Utilities.FormatKeyText(key)
end

-- A place names itself and why it was picked: npcID (an NPC's), role (a
-- ROLE_WORDS key), itemID or currencyID (what the trip is for) and questID
-- (a quest start's). Names are read when asked for, so one that loaded after
-- the panel showed is used
local ROLE_WORDS = {
  usedAt = "use %s here",
  soldBy = "sells %s",
  dropsFrom = "drops %s",
  skinnedFrom = "skin it for %s",
  -- a G on a creature (data format 22, Task #449): a profession or spell on
  -- it; Title words Pick Pocket's as "pick its pocket for"
  gatheredBy = "gather %s from it",
  payment = "takes %s as payment",
  spend = "spend %s here",
  opens = "open it with %s",
  spot = "use %s here",
  found = "find %s here",
  workOrder = "get %s from a work order",
}
-- A place whose name isn't read yet, by what the panel calls it
local NOUNS = { ["the NPC"] = "An NPC", ["the vendor"] = "A vendor", ["the creature"] = "A creature",
  ["the treasure"] = "A treasure", ["the spot"] = "A spot", ["where the quest starts"] = "A quest giver" }

local function Named(read, id)
  if id == nil then return nil end
  local ok, name = Try(read, id)
  return ok and type(name) == "string" and name ~= "" and name or nil
end

-- What the hint and the chat line call the place: its NPC's name once read,
-- else "the vendor", "the NPC", "the treasure" and the like
function Waypoint.PlaceName(waypoint)
  return Named(seams.NpcName, waypoint.npcID) or waypoint.what or "the vendor"
end

-- The pin's title (TomTom shows it; the game's own pin has none): who or
-- what is there, then why: "Grimgrin: use Forgotten Trinket here", "A
-- treasure: open it with Forgotten Trinket", "Kalia: starts The Last Stand"
function Waypoint.Title(waypoint)
  local head = Named(seams.NpcName, waypoint.npcID) or NOUNS[waypoint.what or "the vendor"] or waypoint.what
  if waypoint.role == "questStart" then
    local quest = Named(seams.QuestTitle, waypoint.questID)
    return quest and ("%s: starts %s"):format(head, quest) or head
  end
  local words = waypoint.role and ROLE_WORDS[waypoint.role]
  if not words then return head end
  if waypoint.role == "gatheredBy" and waypoint.npcID and waypoint.itemID then
    local ok, pick = Try(seams.Pickpocket, waypoint.itemID, waypoint.npcID)
    if ok and pick == true then words = "pick its pocket for %s" end
  end
  local subject
  if waypoint.role == "spend" then
    subject = Named(seams.CurrencyName, waypoint.currencyID)   -- the currency, not the item worth it
  else
    subject = Named(seams.ItemName, waypoint.itemID)
  end
  return subject and ("%s: %s"):format(head, words:format(subject)) or head
end

-- The panel's line for a waypoint, or nil when the key is off; afterCombat
-- when combat keeps the key from being bound until it ends
function Waypoint.HintText(waypoint, afterCombat)
  local key = Waypoint.Key()
  if not key or type(waypoint) ~= "table" then return nil end
  local zone = waypoint.zone or ("map " .. tostring(waypoint.mapID))
  local when = afterCombat and " after combat" or ""
  return ("%s%s: waypoint to %s in %s"):format(Waypoint.KeyText(key), when, Waypoint.PlaceName(waypoint), zone)
end

-- The position on mapID, or on the nearest parent map that takes a waypoint:
-- mapID, x, y or nil
function Waypoint.Placeable(mapID, x, y)
  return setter.Placeable(mapID, x, y)
end

-- Whether TomTom is loaded (it has AddWaypoint)
function Waypoint.TomTomLoaded()
  return setter.TomTomLoaded()
end

-- Whether a waypoint goes to TomTom now: the option and TomTom loaded
function Waypoint.UsesTomTom()
  if Config.Get(Config.Options.WAYPOINT_PROVIDER) == "game" then return false end
  return Waypoint.TomTomLoaded()
end

-- Set(waypoint, provider): TomTom's or the game's map pin, as the option
-- says (Waypoint.UsesTomTom), or as provider picks ("tomtom", "game": the
-- item details menu's choice). Returns true and "TomTom" or "map" on
-- success, else false and why; then the setter's result (arrowNow: TomTom
-- can point there now)
function Waypoint.Set(waypoint, provider)
  if type(waypoint) ~= "table" then return false, CobySuite_Recollect.Utilities.Waypoint.WHY.noPlace end
  local tomtom
  if provider == "tomtom" then tomtom = true
  elseif provider == "game" then tomtom = false
  else tomtom = Waypoint.UsesTomTom() end
  local how, why, result = setter.Set(waypoint.mapID, waypoint.x, waypoint.y,
    { title = tomtom and Waypoint.Title(waypoint) or nil, tomtom = tomtom, pin = "fallback" })
  if how then return true, how, result end
  return false, why, result
end

-- What a chat line adds when TomTom took a waypoint its arrow can't point
-- to yet, or ""
function Waypoint.ArrowNote(result)
  if type(result) == "table" and result.tomtom and result.arrowNow == false then
    return " TomTom's arrow shows once you're on that continent and out of any instance."
  end
  return ""
end

local function Unbind()
  if not bound then return end
  if seams.InCombat() then
    clearAfterCombat = true
    return
  end
  local ok, err = pcall(seams.Clear, button)
  if not ok then Recollect.Debug.Log("UI", "Waypoint key clear failed: %s", tostring(err)) end
  bound, boundKey, clearAfterCombat = false, nil, false
end

-- The panel shows a waypoint (or nil): bind the key out of combat, or unbind.
-- Returns live (the key sets this waypoint now) and afterCombat (a key is
-- set but combat keeps it unbound until it ends)
function Waypoint.Arm(waypoint)
  target = waypoint
  local key = waypoint and Waypoint.Key()
  if not key then
    Unbind()
    return false, false
  end
  if bound and boundKey == key then
    clearAfterCombat = false   -- it serves this panel: a clear queued in combat by an earlier one is dropped
    return true, false
  end
  if seams.InCombat() then return false, true end
  if bound then
    local cleared, clearErr = pcall(seams.Clear, button)
    if not cleared then Recollect.Debug.Log("UI", "Waypoint key clear failed: %s", tostring(clearErr)) end
  end
  local ok, err = pcall(seams.Bind, button, key)
  if not ok then Recollect.Debug.Log("UI", "Waypoint key bind failed: %s", tostring(err)) end
  bound, boundKey, clearAfterCombat = ok, ok and key or nil, false
  return bound, false
end

function Waypoint.Disarm()
  target = nil
  Unbind()
end

-- Combat is over: bind the key for the panel still showing a place, else
-- run the clear that waited for this
local function OnCombatEnded()
  if target then
    Waypoint.Arm(target)
  elseif clearAfterCombat then
    Unbind()
  end
end

local function OnClick()
  if not target then return end
  local ok, why, result = Waypoint.Set(target)
  if ok then
    -- the same words as the details menu's (UI.DetailWindow SetWaypoint)
    Recollect.Utilities.Message(("%s waypoint set to %s in %s.%s"):format(why == "TomTom" and "TomTom" or "Map",
      Waypoint.PlaceName(target), target.zone or "that zone", Waypoint.ArrowNote(result)))
  else
    Recollect.Utilities.Message.Warn("No waypoint: " .. tostring(why) .. ".")
  end
end

button = CreateFrame("Button", BUTTON_NAME, UIParent)
button:Hide()
button:SetScript("OnClick", OnClick)
button:RegisterEvent("PLAYER_REGEN_ENABLED")
button:SetScript("OnEvent", OnCombatEnded)

Waypoint._test = {
  seams = seams,
  RoleWords = ROLE_WORDS,
  Click = OnClick,
  CombatEnded = OnCombatEnded,
  -- The live state, to save before a suite scripts it and restore after
  State = function()
    return { target = target, bound = bound, boundKey = boundKey, clearAfterCombat = clearAfterCombat }
  end,
  SetState = function(saved)
    saved = type(saved) == "table" and saved or {}
    target, bound, boundKey = saved.target, saved.bound == true, saved.boundKey
    clearAfterCombat = saved.clearAfterCombat == true
  end,
  Reset = function() target, bound, boundKey, clearAfterCombat = nil, false, nil, false end,
}
