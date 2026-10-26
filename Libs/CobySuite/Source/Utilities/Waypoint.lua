-------------------------------------------------------------------------------
-- CobySuite.Utilities.Waypoint: a waypoint to a place, from a player's click
-- or key: the game's own map pin and, when TomTom is loaded, TomTom's arrow
--
--   local Waypoint = CobySuite.Utilities.Waypoint.New({ from = MyAddon.TITLE })
--   local how, why, result = Waypoint.Set(mapID, x, y, {
--     title = "Er'inye",   -- TomTom's label (the game's pin has none)
--     tomtom = false,      -- optional: the game's pin only, TomTom loaded or not
--     pin = "fallback",    -- optional: TomTom first, the pin only when TomTom
--                          -- isn't used or refuses (default "always": both)
--   })
--   -- how: "both", "map" or "TomTom"; nil when nothing was placed, and why
--   -- (words for the player). result: pin (true or false), pinMapID, pinX,
--   -- pinY (where it landed), pinWhy; tomtom (true, false, or nil when not
--   -- asked or not loaded), tomtomWhy, arrowNow (TomTom can point there now)
--   Waypoint.Placeable(mapID, x, y)   -- the map, x and y a pin takes, or nil
--   Waypoint.TomTomLoaded()
--   Waypoint.seams                    -- this instance's client calls; tests
--                                     -- replace entries with Tests.Override
--
-- The pin is set as Blizzard's own map click and /mappin set it
-- (WaypointLocationDataProvider.lua): C_Map.CanSetUserWaypointOnMap, then
-- C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(...)) and
-- C_SuperTrack.SetSuperTrackedUserWaypoint(true). A map that takes no pin (a
-- city's or a cave's inner map) is climbed to its parent, the point moved
-- through world coordinates; a point that lands off the parent's map fails.
-- It never opens or writes the world map.
--
-- TomTom is an optional third party, every call under pcall: its own
-- TomTom:AddWaypoint(mapID, x, y, opts) on the map as given, not saved
-- between sessions (persistent = false) and with the arrow asked for (crazy =
-- true), then TomTom:SetCrazyArrow on the waypoint it returns, since
-- AddWaypoint hands back a waypoint it already holds without pointing the
-- arrow at it again. TomTom hides its arrow while it can't measure the
-- distance (the player in an instance, or on another continent than the
-- waypoint): arrowNow says whether it can now, so a caller can say the arrow
-- shows on the way rather than claim it is up.
-------------------------------------------------------------------------------
local U = CobySuite_Recollect.Utilities

local Waypoint = {}
U.Waypoint = Waypoint

local MAX_CLIMB = 4
local ARRIVAL = 15   -- TomTom's own default arrival distance, in yards

-- The words a caller shows after "No waypoint: "
Waypoint.WHY = {
  noPlace = "no place known",
  noMap = "that map takes no waypoint",
  noPoint = "the waypoint could not be made",
  refused = "the game did not set the waypoint",
  tomtomRefused = "TomTom refused the waypoint",
}

local function DefaultSeams()
  return {
    CanSet = function(mapID) return C_Map.CanSetUserWaypointOnMap(mapID) end,
    Point = function(mapID, x, y) return UiMapPoint.CreateFromCoordinates(mapID, x, y) end,
    Set = function(point) return C_Map.SetUserWaypoint(point) end,
    SuperTrack = function() return C_SuperTrack.SetSuperTrackedUserWaypoint(true) end,
    MapInfo = function(mapID) return C_Map.GetMapInfo(mapID) end,
    WorldPos = function(mapID, x, y) return C_Map.GetWorldPosFromMapPos(mapID, CreateVector2D(x, y)) end,
    MapPos = function(continentID, worldPos, mapID) return C_Map.GetMapPosFromWorldPos(continentID, worldPos, mapID) end,
    -- TomTom: its global with AddWaypoint, or nil
    TomTom = function()
      local tomtom = rawget(_G, "TomTom")
      return type(tomtom) == "table" and type(tomtom.AddWaypoint) == "function" and tomtom or nil
    end,
    AddTomTom = function(tomtom, mapID, x, y, opts) return tomtom:AddWaypoint(mapID, x, y, opts) end,
    PointArrow = function(tomtom, uid, title)
      if type(tomtom.SetCrazyArrow) ~= "function" then return end
      local arrival = type(uid) == "table" and tonumber(rawget(uid, "arrivaldistance")) or ARRIVAL
      tomtom:SetCrazyArrow(uid, arrival, title)
    end,
    Distance = function(tomtom, uid)
      if type(tomtom.GetDistanceToWaypoint) ~= "function" then return nil end
      return tomtom:GetDistanceToWaypoint(uid)
    end,
  }
end

local function InMap(value)
  return U.IsFiniteNumber(value) and value >= 0 and value <= 1
end

-- New(opts): a waypoint setter with its own seams. opts.from names the
-- addon in TomTom's list (Set's opts.from overrides it)
function Waypoint.New(opts)
  opts = opts or {}
  local seams = DefaultSeams()
  local instance = { seams = seams }

  local function Call(count, name, ...)
    return U.SafeCall(U.IsSecret, count, seams[name], ...)
  end

  -- The position on mapID, or on the nearest parent map that takes a pin:
  -- mapID, x, y or nil
  function instance.Placeable(mapID, x, y)
    for _ = 1, MAX_CLIMB do
      if Call(1, "CanSet", mapID) == true then return mapID, x, y end
      local info = Call(1, "MapInfo", mapID)
      local parent = type(info) == "table" and info.parentMapID
      if not parent or parent == 0 then return nil end
      local continentID, worldPos = Call(2, "WorldPos", mapID, x, y)
      if not continentID or not worldPos then return nil end
      local _, mapPos = Call(2, "MapPos", continentID, worldPos, parent)
      if type(mapPos) ~= "table" or not InMap(mapPos.x) or not InMap(mapPos.y) then return nil end
      mapID, x, y = parent, mapPos.x, mapPos.y
    end
    return nil
  end

  function instance.TomTomLoaded()
    return Call(1, "TomTom") ~= nil
  end

  local function PlacePin(mapID, x, y, result)
    local pinMap, pinX, pinY = instance.Placeable(mapID, x, y)
    result.pin = false
    if not pinMap then result.pinWhy = Waypoint.WHY.noMap return end
    local point = Call(1, "Point", pinMap, pinX, pinY)
    if not point then result.pinWhy = Waypoint.WHY.noPoint return end
    local ok, wasSet = pcall(seams.Set, point)
    if not ok or wasSet == false then result.pinWhy = Waypoint.WHY.refused return end
    pcall(seams.SuperTrack)
    result.pin, result.pinMapID, result.pinX, result.pinY = true, pinMap, pinX, pinY
  end

  local function AddTomTom(mapID, x, y, setOpts, result)
    local tomtom = Call(1, "TomTom")
    if not tomtom then return end
    local title = setOpts.title
    local ok, uid = pcall(seams.AddTomTom, tomtom, mapID, x, y,
      { title = title, from = setOpts.from or opts.from, persistent = false, crazy = true })
    if not ok then
      result.tomtom, result.tomtomWhy = false, Waypoint.WHY.tomtomRefused
      return
    end
    result.tomtom = true
    if type(uid) ~= "table" then return end
    pcall(seams.PointArrow, tomtom, uid, title)
    local okDistance, distance = pcall(seams.Distance, tomtom, uid)
    if okDistance then result.arrowNow = U.IsFiniteNumber(distance) end
  end

  -- Set(mapID, x, y, opts): how, why, result (see the header)
  function instance.Set(mapID, x, y, setOpts)
    setOpts = setOpts or {}
    local result = {}
    if not (U.IsFiniteNumber(mapID) and InMap(x) and InMap(y)) then
      return nil, Waypoint.WHY.noPlace, result
    end
    local useTomTom = setOpts.tomtom ~= false
    local fallback = setOpts.pin == "fallback"
    if useTomTom and fallback then AddTomTom(mapID, x, y, setOpts, result) end
    if not (fallback and result.tomtom) then PlacePin(mapID, x, y, result) end
    if useTomTom and not fallback then AddTomTom(mapID, x, y, setOpts, result) end
    local how = (result.pin and result.tomtom and "both") or (result.pin and "map") or (result.tomtom and "TomTom") or nil
    if how then return how, nil, result end
    return nil, result.pinWhy or result.tomtomWhy, result
  end

  return instance
end
