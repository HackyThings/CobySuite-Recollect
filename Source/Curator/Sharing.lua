-------------------------------------------------------------------------------
-- Curator.Sharing: the curator's side of the conversation with the author
-- (curator spec, "Message types", "Who may send what", walkthroughs 1 to 9)
--
-- Honoured only from the author: a message addressed to this account's
-- curator ID (or "*" for the presence H), whose server-stamped sender is
-- one of the author's collector characters (Const.COLLECTORS, by roster
-- GUID) holding Owner or Leader in the community (Membership.IsCollector;
-- security design B, T9: no other Leader can collect or delete), and, in
-- test mode, sent by this very character (only Cobanyte's own curator side
-- acts on test traffic, D23). Every answer goes to the character that
-- asked, by name.
--   H  presence or challenge: answered with R whether or not curator mode is
--      on (state "off" when opted out, "nodata" when the data files failed
--      their check); a challenge's checksum is Protocol.Challenge over this
--      character's own name. While curator mode is on, R ends with the kind
--      of instance this character is in and, while Const.SEND_ZONE is on,
--      its zone, then the codecs it can send (Protocol.Caps, Task #419);
--      with it off, R stops after the waiting list (Task #299)
--   Q  a pull: refused with S (busy, off, nodata, empty, declined, pack, large,
--      codec, restart)
--      or started: one block of the pending records, stamps and notes (at
--      most Protocol.OBSERVATIONS, fewer until it packs within BLOCK_RAW
--      bytes, or LARGE_RAW when Q asks for a large pull; a frozen block or
--      a quest base that fits only a large pull refuses "large") with the
--      contexts and quest entries they name is packed, the S announces the
--      chunk count, size, checksum and how many observations are left for
--      the next pull, and the D chunks follow at the adaptive rate. Q
--      names a codec (Task #419): the block is Deflated, its S carries a
--      sixth field (the CBOR's size), its parts go as D in Base64 ("z") or
--      B in the binary form ("b"); a Q without one is refused "codec"
--      (Task #420: every pull is compressed). Q also
--      hands out the store token the payload carries back, and the
--      author's pin hint (Store.SetPinned). A
--      new Q replaces a transfer only waiting for its K. With "Ask me
--      before each collection" on, a prompt comes first (D4): a window when
--      resting and out of combat, else a chat line with [Review request];
--      it expires after 30 minutes.
--   N  resend the listed chunks; K  the author verified the payload: its
--      revisions count as delivered and wait for V (Store.Acknowledged),
--      except the ones K names quarantined, which get no marker;
--   V  the author's dispositions (protocol 2): saved (Trusted or General,
--      by V's trusted list), lost, quarantined and rejected requests
--      (Store.Saved / Lost / Quarantined / RejectedRequest, and the notes a
--      pull carried), only for requests waiting for it; X  cancel, or
--      "rejected:<why>": the collection's revisions are never sent again
--      until they change. An X for a pull not started yet takes back its
--      ask-first prompt, or keeps a start still waiting its frame from
--      beginning (the author's Stop and keep).
-- A pull carries the curator's notes not sent yet (flags, feedback, errors)
-- beside the findings, so a store holding only notes is not "empty".
-- A pull session (Task #519; Cobanyte, 2026-10-25: a pull of 1,000 items
-- went as 5 or 6 blocks, each with its own thank-you line, and "the curator
-- shouldn't mark off items as transferred until my client records them as
-- completed"): one pull of several blocks is one session. Its Q's 7th field
-- ("1" the first block, "0" a later one; Protocol.SESSION_CAP) opens or
-- continues it; the blocks K acknowledged are held here, out of the next
-- block's snapshot but not marked, until the K of the block whose S said
-- more:0 marks them all (Store.Acknowledged, Notes.Acknowledged, the
-- history) and says the one thank-you; an X saying Protocol.STOP_REASON
-- marks them too (the author keeps what he has), and a refusal "empty"
-- after held blocks ends the pull as done. Anything else drops the session
-- unmarked, so its findings all go again: a "1" (the author started over),
-- an X saying Protocol.ABORT_REASON, the curator's own cancel, a reload or
-- logout here (the session lives only in memory), or SESSION_IDLE with no
-- next block. A "0" with no session is refused "restart", and an N for a
-- pull not held here is answered with X Protocol.LOST_REASON. One line says
-- the pull started, and ask-first prompts only before its first block. A Q
-- without the field (an older console) marks each block at its K, as before.
-- The curator also sends O once per login (and again after joining the
-- community) when it is a member with curator mode on, and L when it opts out. Nothing here deletes a record: only V.
-- Each step is also written to the curator's own collection history
-- (Curator.History: the request, the start, refusals, K, V, cancels), which
-- nothing sends.
-------------------------------------------------------------------------------
local Curator = Recollect.Curator
local Host = Curator.Host
local Protocol = Curator.Protocol
local Transport = Curator.Transport
local Membership = Curator.Membership

local Sharing = {}
Curator.Sharing = Sharing

Sharing.PROMPT_EXPIRES = 30 * 60
Sharing.LINK = "addon:RecollectCurator:review"

local transfer = nil   -- { request, mode, sender, pending, payload, chunks, checksum, sent, localOnly, kind, codec, session
                       --   (part of a pull session), taken, left, waitingK }
local prompt = nil     -- { request, mode, sender, at, localOnly, opts }
local cancelled = {}   -- { { request, sender } }: X for a pull not started yet (a deferred start never begins)
local CANCELLED_KEPT = 20
-- the pull session (Task #519): { sender, mode, localOnly, blocks = { { request,
-- pending, quarantined } }, recs, confirms, notes ([key] = rev held back),
-- frozen ([block] = true), sent (observations acknowledged), total, last,
-- announced, lastRequest (the newest block started, for a cancel between
-- blocks) }
local session = nil
Sharing.SESSION_IDLE = 15 * 60

local function CuratorID()
  return Curator.Main.CuratorID()
end

-- The last message this client left unanswered from someone who might be
-- the author, and why ({ kind, sender, why, at }), for /rec curator diag
Sharing.lastDropped = nil

local function Dropped(msg, why)
  Sharing.lastDropped = { kind = msg.kind, sender = msg.sender, why = why, at = GetServerTime() }
  Host.Log("Curator did not answer %s from %s: %s", tostring(msg.kind), tostring(msg.sender), why)
  return false
end

-- Whether a message counts as the author's, and is for this account
local function FromAuthor(msg)
  local toMe = msg.to == CuratorID() or (msg.to == Protocol.ALL and msg.kind == "H")
  if not toMe then return false end   -- another curator's: nothing to say about it
  if not Membership.MayPull(msg.sender) then
    local role = Membership.RoleOf(msg.sender)
    if role == nil then
      -- the roster may not have had their name yet: read it again for the next message
      if Membership.RefreshSoon then Membership.RefreshSoon() end
      return Dropped(msg, "the sender isn't in this character's list of community members yet (it's read again now)")
    end
    return Dropped(msg, ("the sender is a %s here, and only Recollect's author's own characters can collect"):format(
      Membership.ROLE_NAMES[role] or "member"))
  end
  if not Membership.IsCollector(msg.sender) then
    return Dropped(msg, "the sender isn't one of Recollect's author's own characters")
  end
  if Protocol.IsTest(msg.mode) and not msg.self then return Dropped(msg, "a test message from another character") end
  if msg.kind == "H" then Sharing.lastHello = { sender = msg.sender, at = GetServerTime() } end
  return true
end
Sharing.FromAuthor = FromAuthor

-- "on", "ask", "off" or "nodata"
function Sharing.State()
  if not Curator.Main.IsEnabled() then return "off" end
  if Host.Versions().ok ~= true then return "nodata" end
  if Curator.Config.Get("curator_ask") == true then return "ask" end
  return "on"
end

local function Send(kind, mode, ...)
  return Transport.Send(kind, mode, Protocol.AUTHOR, ...)
end

-- A message of a pull: handed over locally when the author is this very
-- character (Transport.IsLocalPull), else whispered to the author
local function SendFor(localOnly, kind, mode, ...)
  if localOnly then return Transport.SendLocal(kind, mode, Protocol.AUTHOR, ...) end
  return Send(kind, mode, ...)
end

-- SendTo(sender, localOnly, kind, mode, ...): a message of one collection, to
-- the author character who asked for it (sender), never whoever spoke as the
-- author since; test mode keeps its own route
local function SendTo(sender, localOnly, kind, mode, ...)
  if localOnly or mode == Protocol.TEST or type(sender) ~= "string" then return SendFor(localOnly, kind, mode, ...) end
  return Transport.Enqueue(Protocol.Encode(kind, mode, Protocol.AUTHOR, ...), nil, nil, true, sender)
end

-------------------------------------------------------------------------------
-- H and R
-------------------------------------------------------------------------------
-- Where this character is, for R's instance and zone fields (Task #299; Cobanyte,
-- 2026-10-06: the author's side pulls nobody inside an instance by itself).
-- The calls are Blizzard's generated docs' (12.1.0, 69933): IsInInstance
-- (InstanceDocumentation), C_PartyInfo.IsDelveInProgress (PartyInfo),
-- GetZoneText (ZoneScript); which type a delve reports is unmeasured, so a
-- delve in progress wins over any type
Sharing.seams = {
  Instance = function() return IsInInstance() end,
  DelveInProgress = function() return C_PartyInfo.IsDelveInProgress() end,
  Zone = function() return GetZoneText() end,
}

-- IsInInstance's types to the wire's kinds (Protocol.INSTANCE_KINDS); the
-- housing ones are a house or neighborhood
local INSTANCE_KINDS = { party = "party", raid = "raid", scenario = "scenario", pvp = "pvp", arena = "arena",
  neighborhood = "home", interior = "home" }

-- Instance(): the kind of instance this character is in, "none" outside one,
-- "?" when it can't be read (the author's side counts that as inside one)
function Sharing.Instance()
  local ok, inside, kind = pcall(Sharing.seams.Instance)
  if not ok or Host.IsSecret(inside) or Host.IsSecret(kind) then return "?" end
  if inside == false then return "none" end
  if inside ~= true then return "?" end
  local okDelve, delve = pcall(Sharing.seams.DelveInProgress)
  if okDelve and not Host.IsSecret(delve) and delve == true then return "delve" end
  return INSTANCE_KINDS[kind] or "other"
end

-- Zone(): the zone's name, cleaned to what R may carry, while
-- Const.SEND_ZONE is on; "" when it is off or the name can't be read (OnHello
-- asks only while curator mode is on)
function Sharing.Zone()
  if Curator.Const.SEND_ZONE ~= true then return "" end
  local ok, text = pcall(Sharing.seams.Zone)
  if not ok or Host.IsSecret(text) then return "" end
  return Protocol.CleanZone(text)
end

function Sharing.OnHello(msg)
  if not Curator.Main.Available() or not FromAuthor(msg) then return end
  local f = msg.fields
  local state = Sharing.State()
  local checksum = ""
  if f[3] ~= "" and state ~= "nodata" then
    checksum = Protocol.Challenge(f[3], f[4], f[5], f[6], Transport.Self()) or ""
  end
  local versions = Host.Versions()
  local counts = Curator.Store.Counts()
  Host.Log("Curator answering the presence check from %s: state %s, %d findings and %d notes pending, %s", msg.sender,
    state, counts.pending, Curator.Notes.Counts().pending, f[3] ~= "" and "with the installation check" or "presence only")
  local fields = { CuratorID(), versions.addon, versions.data, versions.format, Protocol.VERSION, checksum, state,
    Transport.Activity(), counts.pending + Curator.Notes.Counts().pending, counts.pendingBytes }
  -- where this character is, only while curator mode is on (Task #299; the
  -- consent text says so): an answer with curator mode off stays the basic
  -- one, which stops after the waiting list, sending neither field. The
  -- codecs it can send follow the zone (Task #419), so they too ride only
  -- with curator mode on, when a pull can start
  local where = Curator.Main.IsEnabled()
  local instance, zone = where and Sharing.Instance() or nil, where and Sharing.Zone() or ""
  local caps = where and Protocol.Caps() or nil
  -- the requests waiting for V, as many as fit the message (a dozen made
  -- the R too long to send), in ID order; the rest ride the next R, once V
  -- has settled these; measured as Send builds it, addressee, the instance,
  -- the zone and the codecs included (an empty list keeps its separator). A
  -- zone that leaves no room at all is left out
  local function Base(withZone)
    if not where then
      return Protocol.Encode("R", msg.mode, Protocol.AUTHOR, f[1], fields[1], fields[2], fields[3], fields[4], fields[5],
        fields[6], fields[7], fields[8], fields[9], fields[10], "")
    end
    return Protocol.Encode("R", msg.mode, Protocol.AUTHOR, f[1], fields[1], fields[2], fields[3], fields[4], fields[5],
      fields[6], fields[7], fields[8], fields[9], fields[10], "", instance, withZone, caps)
  end
  local base = Base(zone)
  if not base and zone ~= "" then
    zone = ""
    base = Base(zone)
  end
  local room = Protocol.MAX_MESSAGE - (base and #base or Protocol.MAX_MESSAGE)
  local awaiting = Sharing.AwaitingIDs()
  local list, n = Protocol.ListWithin(awaiting, math.max(0, room), Protocol.LIST_MAX)
  if n < #awaiting then
    Host.Log("Curator presence answer names %d of %d requests waiting for V; the rest go in the next one", n, #awaiting)
  end
  fields[#fields + 1] = list
  if where then
    fields[#fields + 1] = instance
    fields[#fields + 1] = zone
    fields[#fields + 1] = caps
  end
  SendTo(msg.sender, false, "R", msg.mode, f[1], unpack(fields, 1, #fields))
end

-- The requests waiting for V: the store's and the notes' (which keep their
-- own, since a new database empties the store's when nothing handed over
-- stays live, Main.Freeze), each once
function Sharing.AwaitingIDs()
  local seen, out = {}, {}
  for _, list in ipairs({ Curator.Store.AwaitingIDs(), Curator.Notes.AwaitingIDs() }) do
    for _, request in ipairs(list) do
      if not seen[request] then
        seen[request] = true
        out[#out + 1] = request
      end
    end
  end
  table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
  return out
end

-------------------------------------------------------------------------------
-- The snapshot
-------------------------------------------------------------------------------
local Copy = Curator.Main.Copy

local function AddQuest(db, out, index)
  local entry = db.quests[index]
  if not entry or out.quests[index] then return end
  local copy = { char = entry.char, at = entry.at, kind = entry.kind, base = entry.base, data = entry.data }
  if entry.kind == "base" then copy.data = Curator.Context.BaseText(entry) end
  out.quests[index] = copy
  if entry.kind == "delta" and entry.base then AddQuest(db, out, entry.base) end
end

-- SortedKeys(tbl): a table's keys sorted as text, so the same store always cuts the same way
local function SortedKeys(tbl)
  local keys = {}
  for key in pairs(tbl or {}) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

-- AddNotes(out, held, room, skip): the notes not sent yet, in key order, as
-- many as room allows, less those skip holds at the same revision (a pull
-- session's); returns how many were taken and how many are left
local function AddNotes(out, held, room, skip)
  local wire, keys = Curator.Notes.Pending()
  out.notes, held.notes = {}, {}
  local taken, left = 0, 0
  for _, key in ipairs(SortedKeys(wire)) do
    if skip and skip[key] ~= nil and skip[key] == keys[key] then
      -- already in this pull, acknowledged and waiting for its end
    elseif taken < room then
      out.notes[key], held.notes[key] = wire[key], keys[key]
      taken = taken + 1
    else
      left = left + 1
    end
  end
  return taken, left
end

-- FrozenLeft(except, skip): the findings and stamps of the frozen blocks
-- still to send, other than except and those skip holds (a pull session's).
-- S's "more" counts them, so the author's collection goes on through them by
-- itself and leaves nothing pending
local function FrozenLeft(except, skip)
  local n = 0
  for _, block in ipairs(Curator.Store.DB().frozen) do
    if block ~= except and not block.awaiting and not block.rejected and not (skip and skip[block]) then
      n = n + CobySuite_Recollect.Utilities.TableCount(block.records or {}) + CobySuite_Recollect.Utilities.TableCount(block.confirms or {})
    end
  end
  return n
end

-- A frozen block as a payload: every finding in it as it was, and the
-- versions it was made under (the data build reads it by those). A block of
-- this layout gets its quest bases written out as live ones do; one of
-- another layout goes exactly as stored
local function FrozenSnapshot(block)
  local out = { protocol = Protocol.VERSION, curator = CuratorID(), frozen = true, frozenAt = block.frozenAt,
    records = Copy(block.records or {}), confirms = Copy(block.confirms or {}), contexts = Copy(block.contexts or {}),
    quests = {},
    versions = { addon = block.addonVersion, data = block.dataVersion, format = block.formatVersion,
      protocol = Protocol.VERSION, schema = block.schema } }
  for index, entry in pairs(block.quests or {}) do
    if block.schema == Curator.Main.SCHEMA and type(entry) == "table" then
      local copy = { char = entry.char, at = entry.at, kind = entry.kind, base = entry.base, data = entry.data }
      if entry.kind == "base" then copy.data = Curator.Context.BaseText(entry) end
      out.quests[index] = copy
    else
      out.quests[index] = Copy(entry)
    end
  end
  return out
end

-- Snapshot(limit, store, except): the payload table (the intake shape's
-- fields), what it holds for K (Store.Pending's shape, or { block } for a
-- frozen block) and how many observations are left for a later pull. At
-- most limit observations (records, then stamps, then notes, each in key
-- order, so the same store always cuts the same way); store is the token
-- the author's Q handed out, carried back; except, a pull session: what its
-- acknowledged blocks hold is left out (a record or stamp only at the
-- revision held, so one changed since goes again). The live findings go
-- first; once none is pending, the oldest frozen block not waiting for V
-- goes whole
function Sharing.Snapshot(limit, store, except)
  limit = limit or Protocol.OBSERVATIONS
  local db = Curator.Store.DB()
  local pending = Curator.Store.Pending()
  local versions = Host.Versions()
  if except then
    for id, rev in pairs(except.recs) do
      if pending.recs[id] == rev then pending.recs[id] = nil end
    end
    for key, rev in pairs(except.confirms) do
      if pending.confirms[key] == rev then pending.confirms[key] = nil end
    end
  end
  local skipNotes, skipFrozen = except and except.notes, except and except.frozen
  if not next(pending.recs) and not next(pending.confirms) then
    local block = Curator.Store.NextFrozen(skipFrozen)
    if block then
      local out = FrozenSnapshot(block)
      out.store = store
      local held = { block = block }
      local _, left = AddNotes(out, held, limit, skipNotes)
      return out, held, left + FrozenLeft(block, skipFrozen)
    end
  end
  local out = { protocol = Protocol.VERSION, curator = CuratorID(), store = store, records = {}, confirms = {}, contexts = {},
    quests = {}, versions = { addon = versions.addon, data = versions.data, format = versions.format,
      protocol = Protocol.VERSION, schema = Curator.Main.SCHEMA } }
  local held = { recs = {}, confirms = {} }
  local used, taken, left = {}, 0, 0
  for _, id in ipairs(SortedKeys(pending.recs)) do
    if taken < limit then
      taken = taken + 1
      held.recs[id] = pending.recs[id]
      local record = db.records[id]
      out.records[id] = Copy(record)
      for index in pairs(record.ctx or {}) do used[index] = true end
      for _, variant in pairs(record.variants or {}) do
        if type(variant.quests) == "number" then AddQuest(db, out, variant.quests) end
      end
    else
      left = left + 1
    end
  end
  for _, key in ipairs(SortedKeys(pending.confirms)) do
    if taken < limit then
      taken = taken + 1
      held.confirms[key] = pending.confirms[key]
      out.confirms[key] = Copy(db.confirms[key])
      for index in pairs(db.confirms[key].ctx or {}) do used[index] = true end
    else
      left = left + 1
    end
  end
  for index in pairs(used) do out.contexts[index] = Copy(db.contexts[index]) end
  -- the notes not sent yet (flags, feedback, errors: Curator.Notes)
  local _, notesLeft = AddNotes(out, held, limit - taken, skipNotes)
  return out, held, left + notesLeft + FrozenLeft(nil, skipFrozen)
end

local Count = CobySuite_Recollect.Utilities.TableCount

-- Remember(step, ...): one step into the collection history; a history that
-- fails never stops a pull
local function Remember(step, ...)
  local history = Curator.History
  if not (history and history[step]) then return nil end
  local ok, result = pcall(history[step], ...)
  if not ok then Host.Log("Curator history (%s) failed: %s", tostring(step), tostring(result)) end
  return ok and result or nil
end

-------------------------------------------------------------------------------
-- The pull session (Task #519)
-------------------------------------------------------------------------------
local THANKS = "Curator findings sent: the author has them. Thank you."

-- Observations(snapshot): what one block carries, as S's info counts it
local function Observations(snapshot)
  return Count(snapshot.records) + Count(snapshot.confirms) + Count(snapshot.notes)
end

-- Commit(): the session's acknowledged blocks are marked sent, each as its
-- own K would have marked it, in the order they came; the session ends
local function Commit()
  local s = session
  if not s then return end
  session = nil
  for _, held in ipairs(s.blocks) do
    if held.pending.block then
      Curator.Store.FrozenAcknowledged(held.pending.block, held.request, held.quarantined)
    else
      Curator.Store.Acknowledged(held.request, held.pending, held.quarantined)
    end
    Curator.Notes.Acknowledged(held.request, held.pending.notes)
    Remember("Acknowledged", held.request)
  end
  Host.Log("Curator pull for %s marked sent: %d %s, %d observations", tostring(s.sender), #s.blocks,
    #s.blocks == 1 and "block" or "blocks", s.sent)
end

-- Drop(by): the session ends unmarked: everything it held stays pending and
-- goes with the next collection; by ("author", "you", "expired") goes in
-- each block's history entry
local function Drop(by)
  local s = session
  if not s then return nil end
  session = nil
  for _, held in ipairs(s.blocks) do Remember("Cancelled", held.request, by) end
  Host.Log("Curator pull for %s dropped (%s): %d %s acknowledged, none marked sent", tostring(s.sender), tostring(by),
    #s.blocks, #s.blocks == 1 and "block" or "blocks")
  return s
end

-- ExpireIdle(): a session with no block in flight and none asked for within
-- SESSION_IDLE is dropped. Checked wherever a later block's Q would be honoured
-- (not only when the transfer window polls Status), so a stale session never
-- answers a "0" from the author
local function ExpireIdle()
  if session and not transfer and GetServerTime() - (session.last or 0) > Sharing.SESSION_IDLE then Drop("expired") end
end

-- Hold(t, quarantined): a block K acknowledged joins the session, out of
-- the next block's snapshot, not marked yet
local function Hold(t, quarantined)
  local s = session
  s.blocks[#s.blocks + 1] = { request = t.request, pending = t.pending, quarantined = quarantined }
  if t.pending.block then s.frozen[t.pending.block] = true end
  for id, rev in pairs(t.pending.recs or {}) do s.recs[id] = rev end
  for key, rev in pairs(t.pending.confirms or {}) do s.confirms[key] = rev end
  for key, rev in pairs(t.pending.notes or {}) do s.notes[key] = rev end
  s.sent, s.last = s.sent + (t.taken or 0), GetServerTime()
end

-- Ours(sender): whether the open session is that author character's
local function Ours(sender)
  return session ~= nil and session.sender == sender
end

-------------------------------------------------------------------------------
-- A pull
-------------------------------------------------------------------------------
local function Refuse(request, mode, reason, localOnly, sender)
  Host.Log("Curator collection %s refused: %s", tostring(request), tostring(reason))
  Remember("Refused", request, reason, sender, mode)
  SendTo(sender, localOnly, "S", mode, request, 0, 0, "", "refused:" .. reason)
end

local function SendChunk(seq)
  if not transfer or not transfer.chunks[seq] then return end
  local current = transfer
  -- D parts, or B parts in the binary form (codec "b", Task #419)
  local text = Protocol.Encode(current.kind or "D", current.mode, Protocol.AUTHOR, current.request, seq, current.chunks[seq])
  local function OnSent()
    if transfer ~= current then return end
    current.sent = current.sent + 1
    if current.sent >= #current.chunks then current.waitingK = true end
    if Sharing.OnChanged then pcall(Sharing.OnChanged) end
  end
  if current.localOnly then
    -- tagged with the request, so a stopped collection's parts still waiting
    -- for their frame are never handed over (Transport.Drop)
    Transport.EnqueueLocal(text, OnSent, current.request)
  else
    -- to the author who asked (NET-01); test mode keeps its own route
    Transport.Enqueue(text, current.request, OnSent, false, current.mode ~= Protocol.TEST and current.sender or nil)
  end
end

-- PackBlock(opts): the snapshot, what it holds, how many are left, its
-- payload and its size in CBOR bytes, halving the observations until it
-- packs within the block's bytes (LARGE_RAW for a large pull); nil and the
-- refusal's word otherwise. The block is compressed with opts.codec (Task
-- #419; a pull names one since Task #420): the CBOR's size decides, and the
-- payload as sent must also fit what the author receives for such a block
-- (the binary form's worst case is twice the size); a caller naming none
-- (the development timing benchmark) packs Base64 Deflate, "z". Start calls
-- it through the module, so a development timing probe reaches it (Task #294)
function Sharing.PackBlock(opts)
  local codec = opts.codec or "z"
  local maxRaw = opts.large and Protocol.LARGE_RAW or Protocol.BLOCK_RAW
  local wireMax = Protocol.EncodedSize(maxRaw)
  local limit = Protocol.OBSERVATIONS
  while true do
    local snapshot, pending, left = Sharing.Snapshot(limit, opts.store, opts.except)
    if not next(snapshot.records) and not next(snapshot.confirms) and not next(snapshot.notes) then return nil, "empty" end
    local payload, raw = Protocol.Pack(snapshot, codec)
    -- a codec that failed here is the codec's, which the author retries
    -- (another codec after a few), never a reason to stop the collection
    if not payload then return nil, (raw == "compress failed" or raw == "codec") and "codec" or "pack" end
    if raw <= maxRaw and #payload <= wireMax then return snapshot, pending, left, payload, raw end
    -- a frozen block goes whole, and one observation is as small as it gets:
    -- what's left needs a large pull
    if pending.block or limit <= 1 then return nil, "large" end
    limit = math.floor(limit / 2)
  end
end

-- TakeCancelled(request, sender): whether the author cancelled that pull
-- before it started (its X came while the start waited its frame); the
-- mark is used up
local function TakeCancelled(request, sender)
  for i = #cancelled, 1, -1 do
    local entry = cancelled[i]
    if entry.request == request and entry.sender == sender then
      table.remove(cancelled, i)
      return true
    end
  end
  return false
end

-- OpenSession(request, mode, sender, localOnly, opts): the session this
-- block belongs to (Task #519), set in opts.except; false when a later
-- block's Q finds none (refused "restart": this client reloaded mid-pull,
-- or its curator cancelled it)
local function OpenSession(request, mode, sender, localOnly, opts)
  if opts.session == "1" then
    -- the author starts a pull: whatever an earlier one held goes unmarked
    -- (he dropped those blocks when it ended)
    if session then Drop("author") end
  elseif opts.session == "0" then
    ExpireIdle()
    if not Ours(sender) then
      Refuse(request, mode, "restart", localOnly, sender)
      return false
    end
  else
    -- a Q without the field: an older console, which marks each block at its K
    if Ours(sender) then Commit() end
    return true
  end
  session = session or { sender = sender, mode = mode, localOnly = localOnly, blocks = {}, recs = {}, confirms = {},
    notes = {}, frozen = {}, sent = 0 }
  session.last = GetServerTime()
  opts.except = session
  return true
end

-- Starts sending a pull's collection (in a later frame: packing a big
-- store is the costliest step); localOnly: the author is this very
-- character, so nothing is whispered; opts = { store, large, codec, session } from Q
function Sharing.Start(request, mode, sender, localOnly, opts)
  if TakeCancelled(request, sender) then
    Host.Log("Curator collection %s not started: the author cancelled it first", tostring(request))
    Remember("Cancelled", request, "author")
    return false
  end
  opts = opts or {}
  -- the codec Q named (OnRequest refuses a Q without one); a start made
  -- with none packs as PackBlock does
  local codec = Protocol.IsCodec(opts.codec) and opts.codec or "z"
  opts.codec = codec
  if not OpenSession(request, mode, sender, localOnly, opts) then return false end
  local snapshot, pending, left, payload, raw = Sharing.PackBlock(opts)
  if not snapshot then
    if opts.except and session == opts.except then
      if pending == "empty" and #session.blocks > 0 then
        -- nothing left after the blocks already acknowledged: the pull is done
        Commit()
        if mode == Protocol.LIVE then Host.Print(THANKS) end
      elseif #session.blocks == 0 then
        session = nil
      end
    end
    Refuse(request, mode, pending, localOnly, sender)
    if Sharing.OnChanged then pcall(Sharing.OnChanged) end
    return false
  end
  transfer = { request = request, mode = mode, sender = sender, pending = pending, payload = payload,
    chunks = Protocol.Chunks(payload, request), checksum = Protocol.Checksum(payload), sent = 0, localOnly = localOnly,
    kind = Protocol.DataKind(codec), codec = codec, session = opts.except ~= nil, taken = Observations(snapshot),
    left = left }
  local announce = false
  if session and transfer.session then
    announce = not session.announced
    session.announced = true
    session.lastRequest = request
    session.total = session.sent + transfer.taken + left
  end
  Remember("Started", request, sender, mode, snapshot, #payload, #transfer.chunks, localOnly)
  Host.Log("Curator collection %s for %s: %d findings, %d stamps, %d notes, %d bytes in %d parts%s%s", tostring(request),
    tostring(sender), Count(snapshot.records), Count(snapshot.confirms), Count(snapshot.notes), #payload, #transfer.chunks,
    (" (compressed, %s, from %d bytes)"):format(codec, raw), localOnly and " (on this client)" or "")
  local info = ("records:%d,confirms:%d,notes:%d,more:%d"):format(Count(snapshot.records), Count(snapshot.confirms),
    Count(snapshot.notes), left)
  -- S carries the CBOR's size before compression (Task #419)
  SendTo(sender, localOnly, "S", mode, request, #transfer.chunks, #payload, transfer.checksum, info, raw)
  for seq = 1, #transfer.chunks do SendChunk(seq) end
  if mode == Protocol.LIVE and not localOnly then
    if announce then
      -- one line for the whole pull, however many blocks it takes
      Host.Print(("Sending %d curator %s to the author. /rec curator to watch or cancel."):format(session.total,
        session.total == 1 and "finding" or "findings"))
    elseif not transfer.session then
      Host.Print(("Sending curator findings (%d KB). /rec curator to watch or cancel."):format(
        math.max(1, math.ceil(#payload / 1024))))
    end
  end
  if Sharing.OnChanged then pcall(Sharing.OnChanged) end
  return true
end

function Sharing.OnRequest(msg)
  if not Curator.Main.Available() or not FromAuthor(msg) then return end
  local request = msg.fields[1]
  -- codec: Q's sixth field (Task #419), nil from a five-field Q (an
  -- uncompressed pull, refused since Task #420)
  -- session: Q's seventh (Task #519), nil from a Q of six or five
  local opts = { store = msg.fields[3], large = msg.fields[5] == "1", codec = msg.fields[6] ~= "" and msg.fields[6] or nil,
    session = msg.fields[7] }
  -- the author's hint that he pinned this character (Trusted stamps; Store.Wanted)
  Curator.Store.SetPinned(msg.fields[4] == "1")
  local localOnly = Transport.IsLocalPull(msg.mode, msg.sender)
  if transfer and not transfer.waitingK then
    Refuse(request, msg.mode, "busy", localOnly, msg.sender)
    return
  end
  -- no codec (every pull is compressed, Task #420), or one this client
  -- can't send (the author picks only from R's caps): refused before it
  -- replaces a transfer waiting for its K
  if not Protocol.IsCodec(opts.codec) or not Protocol.Caps():find(opts.codec, 1, true) then
    Refuse(request, msg.mode, "codec", localOnly, msg.sender)
    return
  end
  if transfer then
    Transport.Drop(transfer.request)
    Remember("Replaced", transfer.request)
    transfer = nil
  end
  local state = Sharing.State()
  if state == "off" or state == "nodata" then
    Refuse(request, msg.mode, state, localOnly, msg.sender)
    return
  end
  -- a later block of a pull this client no longer holds is refused at once,
  -- never prompted for (Task #519)
  if opts.session == "0" then ExpireIdle() end
  if opts.session == "0" and not Ours(msg.sender) then
    Refuse(request, msg.mode, "restart", localOnly, msg.sender)
    return
  end
  Host.Log("Curator collection %s requested by %s (%s)", tostring(request), tostring(msg.sender), state)
  -- a later block of a pull the curator already allowed asks nothing (Task #519)
  local ask = state == "ask" and opts.session ~= "0"
  Remember("Asked", request, msg.sender, msg.mode, { prompt = ask, localOnly = localOnly })
  if ask then
    prompt = { request = request, mode = msg.mode, sender = msg.sender, at = GetServerTime(),
      localOnly = localOnly, opts = opts }
    if Sharing.OnPrompt then pcall(Sharing.OnPrompt, prompt) end
    return
  end
  Curator.Main.Defer(function() Sharing.Start(request, msg.mode, msg.sender, localOnly, opts) end, true)
end

-- The prompt's answer (D4); an expired prompt does nothing
function Sharing.AnswerPrompt(allow)
  local asked = prompt
  prompt = nil
  if not asked or GetServerTime() - asked.at > Sharing.PROMPT_EXPIRES then return false end
  if allow then
    Curator.Main.Defer(function() Sharing.Start(asked.request, asked.mode, asked.sender, asked.localOnly, asked.opts) end, true)
  else
    Refuse(asked.request, asked.mode, "declined", asked.localOnly, asked.sender)
  end
  if Sharing.OnChanged then pcall(Sharing.OnChanged) end
  return true
end

function Sharing.Prompt()
  if prompt and GetServerTime() - prompt.at > Sharing.PROMPT_EXPIRES then prompt = nil end
  return prompt
end

function Sharing.OnResend(msg)
  if not FromAuthor(msg) then return end
  if not transfer or msg.fields[1] ~= transfer.request then
    -- a block this client doesn't hold (it reloaded or logged out mid-block):
    -- said at once, so the author ends the pull rather than waiting out his
    -- resends (Task #519)
    Host.Log("Curator resend asked for %s, which this client doesn't hold: telling the author it is lost",
      tostring(msg.fields[1]))
    SendTo(msg.sender, Transport.IsLocalPull(msg.mode, msg.sender), "X", msg.mode, msg.fields[1], Protocol.LOST_REASON)
    return
  end
  for _, seq in ipairs(Protocol.ParseList(msg.fields[2])) do SendChunk(tonumber(seq)) end
end

function Sharing.OnAcknowledge(msg)
  if not FromAuthor(msg) or not transfer or msg.fields[1] ~= transfer.request then return end
  if msg.fields[2] ~= transfer.checksum then
    Host.Log("Curator acknowledgement for %s ignored: its checksum doesn't match", tostring(transfer.request))
    return
  end
  Host.Log("Curator collection %s acknowledged: the author has it", tostring(transfer.request))
  local current, quarantined = transfer, Protocol.ParseList(msg.fields[3])
  transfer = nil
  if current.session and Ours(current.sender) then
    -- a block of a pull: held until the pull's last block (Task #519)
    Hold(current, quarantined)
    if current.left == 0 then
      Commit()
      if current.mode == Protocol.LIVE then Host.Print(THANKS) end
    end
  else
    if current.pending.block then
      Curator.Store.FrozenAcknowledged(current.pending.block, current.request, quarantined)
    else
      Curator.Store.Acknowledged(current.request, current.pending, quarantined)
    end
    Curator.Notes.Acknowledged(current.request, current.pending.notes)
    Remember("Acknowledged", current.request)
    if current.mode == Protocol.LIVE then Host.Print(THANKS) end
  end
  if Sharing.OnChanged then pcall(Sharing.OnChanged) end
end

-- V: the author's dispositions (saved, lost, quarantined, rejected, and
-- which saved ones he received as Trusted); any other request ID is ignored
function Sharing.OnSaved(msg)
  if not FromAuthor(msg) then return end
  local db, Store, f = Curator.Store.DB(), Curator.Store, msg.fields
  Host.Log("Curator saved report from %s: saved %s; lost %s; quarantined %s; rejected %s; trusted %s", tostring(msg.sender),
    tostring(f[1]), tostring(f[2]), tostring(f[3]), tostring(f[4]), tostring(f[5]))
  local trusted = {}
  for _, request in ipairs(Protocol.ParseList(f[5])) do trusted[request] = true end
  for _, request in ipairs(Protocol.ParseList(f[1])) do
    local held = db.awaiting[request] ~= nil and Store.Saved(request, trusted[request])
    held = Store.FrozenSaved(request, trusted[request]) or held
    held = Curator.Notes.Saved(request) or held
    if held then Remember("Saved", request) end
  end
  for _, request in ipairs(Protocol.ParseList(f[2])) do
    local held = db.awaiting[request] ~= nil and Store.Lost(request)
    held = Store.FrozenLost(request) or held
    held = Curator.Notes.Lost(request) or held
    if held then Remember("Lost", request) end
  end
  -- kept by the author only as a lead: gone from here, with no marker
  for _, request in ipairs(Protocol.ParseList(f[3])) do
    local held = db.awaiting[request] ~= nil and Store.Quarantined(request)
    held = Store.FrozenSaved(request, false, true) or held
    held = Curator.Notes.Saved(request) or held
    if held then Remember("Kept", request) end
  end
  -- refused for good: never sent again until it changes (a note is done with)
  for _, request in ipairs(Protocol.ParseList(f[4])) do
    local held = db.awaiting[request] ~= nil and Store.RejectedRequest(request)
    held = Store.FrozenRejected(request) or held
    held = Curator.Notes.Saved(request) or held
    if held then Remember("Rejected", request) end
  end
end

-- Stop(printed, by, rejected): the transfer ends unacknowledged; by ("you"
-- or "author") says who cancelled it; rejected: the author turned it down
-- for good (its findings aren't sent again unless they change)
local function Stop(printed, by, rejected)
  if not transfer then return end
  Transport.Drop(transfer.request)
  if rejected then Remember("Rejected", transfer.request) else Remember("Cancelled", transfer.request, by) end
  Host.Log("Curator collection %s stopped (%s)", tostring(transfer.request), rejected and "rejected by the author" or tostring(by))
  local mode = transfer.mode
  transfer = nil
  if printed and mode == Protocol.LIVE then
    Host.Print(rejected and "The author turned this collection down. Nothing was deleted; these findings aren't sent again unless they change."
      or "Curator collection cancelled. Nothing was deleted.")
  end
  if Sharing.OnChanged then pcall(Sharing.OnChanged) end
end

-- EndSession(reason, mode): the author's X about a pull session (Task #519):
-- STOP_REASON marks what he has, ABORT_REASON drops it all unmarked; true
-- when it was one of those
local function EndSession(reason, mode)
  local live = mode == Protocol.LIVE
  if reason == Protocol.STOP_REASON then
    Commit()
    if live then Host.Print("The author paused this curator collection. What reached the author is kept; the rest goes later.") end
    return true
  end
  if reason == Protocol.ABORT_REASON then
    Drop("author")
    if live then
      Host.Print("The author stopped this curator collection before it finished. Nothing was marked sent; your findings go with the next collection.")
    end
    return true
  end
  return false
end

function Sharing.OnCancel(msg)
  if not FromAuthor(msg) then return end
  local request, reason = msg.fields[1], msg.fields[2]
  -- between two blocks of a pull (a start still waiting its frame never begins)
  if (not transfer or request ~= transfer.request) and Ours(msg.sender) and EndSession(reason, msg.mode) then
    cancelled[#cancelled + 1] = { request = request, sender = msg.sender }
    while #cancelled > CANCELLED_KEPT do table.remove(cancelled, 1) end
    if Sharing.OnChanged then pcall(Sharing.OnChanged) end
    return
  end
  if not transfer or request ~= transfer.request then
    -- a pull not started yet: an ask-first prompt is taken back, and a
    -- start still waiting its frame never begins (the author's Stop and keep)
    if prompt and prompt.request == request and prompt.sender == msg.sender then
      prompt = nil
      Host.Log("Curator collection %s cancelled by the author before it was answered", tostring(request))
      Remember("Cancelled", request, "author")
      if Sharing.OnChanged then pcall(Sharing.OnChanged) end
    else
      cancelled[#cancelled + 1] = { request = request, sender = msg.sender }
      while #cancelled > CANCELLED_KEPT do table.remove(cancelled, 1) end
    end
    return
  end
  -- refused for good: those revisions (or that frozen block) aren't sent again until they change
  local rejected = msg.fields[2]:find("^rejected:") ~= nil
  if rejected then
    Host.Log("Curator collection %s rejected by the author: %s", tostring(transfer.request), msg.fields[2])
    if transfer.pending.block then Curator.Store.RejectBlock(transfer.pending.block) else Curator.Store.Rejected(transfer.pending) end
    -- the notes it carried too: they were left pending and sent again (review CUR-02)
    if transfer.pending.notes then Curator.Notes.Rejected(transfer.pending.notes) end
  end
  if transfer.session and Ours(msg.sender) then
    -- a block of a pull: a rejection or another X (a retry) leaves the pull
    -- going; the author's next Q goes on with it (Task #519)
    Stop(rejected, "author", rejected)
    EndSession(reason, msg.mode)
    if Sharing.OnChanged then pcall(Sharing.OnChanged) end
    return
  end
  Stop(true, "author", rejected)
end

-- Cancel(): the curator stops the transfer (the transfer window, /rec
-- curator cancel); a pull session goes unmarked, between blocks too
function Sharing.Cancel()
  if not transfer and not session then return false end
  local s = session
  if transfer then
    SendTo(transfer.sender, transfer.localOnly, "X", transfer.mode, transfer.request, "cancelled")
    Stop(s == nil, "you")
  else
    -- between two blocks: the newest acknowledged block's request, else the
    -- newest one started (a session whose first block was stopped holds none)
    local request = #s.blocks > 0 and s.blocks[#s.blocks].request or s.lastRequest
    if request then SendTo(s.sender, s.localOnly, "X", s.mode, request, "cancelled") end
  end
  if s then
    Drop("you")
    if s.mode == Protocol.LIVE then
      Host.Print("Curator collection cancelled. Nothing was marked sent; your findings go with the next collection.")
    end
    if Sharing.OnChanged then pcall(Sharing.OnChanged) end
  end
  return true
end

-- Status(): { request, sent, total, bytes, waitingK, paused, pull } or nil.
-- sent, total and bytes are the block being sent (0 between two blocks);
-- pull, during a pull session (Task #519): { done, total, blocks, between },
-- the observations sent of the whole pull, the block in progress counted by
-- its parts. A session idle past SESSION_IDLE is dropped here
function Sharing.Status()
  ExpireIdle()
  if not transfer and not session then return nil end
  local out = { sent = 0, total = 0, bytes = 0, waitingK = false, paused = Transport.IsPaused() }
  if transfer then
    out.request, out.sent, out.total, out.bytes = transfer.request, transfer.sent, #transfer.chunks, #transfer.payload
    out.waitingK = transfer.waitingK == true
  end
  if session then
    local block = 0
    if transfer and transfer.session and out.total > 0 then
      block = math.floor((transfer.taken or 0) * math.min(out.sent, out.total) / out.total)
    end
    out.pull = { done = session.sent + block, total = math.max(session.total or 0, session.sent), blocks = #session.blocks,
      between = transfer == nil }
  end
  return out
end

-- InSession(request): whether that block was acknowledged and waits for the
-- rest of its pull (Task #519)
function Sharing.InSession(request)
  for _, held in ipairs(session and session.blocks or {}) do
    if held.request == request then return true end
  end
  return false
end

-- Holds(key): whether the running collection, or the pull it belongs to,
-- carries this record ID or stamp key as it was when the collection began
-- (a frozen block goes whole: HoldsBlock)
function Sharing.Holds(key)
  if session and (session.recs[key] ~= nil or session.confirms[key] ~= nil) then return true end
  local held = transfer and transfer.pending
  if not held or held.block then return false end
  return (held.recs ~= nil and held.recs[key] ~= nil) or (held.confirms ~= nil and held.confirms[key] ~= nil)
end

-- HoldsBlock(block): whether the running collection, or its pull, is that frozen block
function Sharing.HoldsBlock(block)
  if session and session.frozen[block] then return true end
  return transfer ~= nil and transfer.pending ~= nil and transfer.pending.block == block
end

-------------------------------------------------------------------------------
-- O, L and the login line
-------------------------------------------------------------------------------
function Sharing.Announce()
  if not Curator.Main.IsEnabled() or not Transport.IsMember() then return false end
  local versions = Host.Versions()
  return Send("O", Protocol.LIVE, CuratorID(), versions.addon, versions.data, versions.format, Protocol.VERSION)
end

function Sharing.SendLeaving()
  if not Transport.IsMember() then return false end
  return Send("L", Protocol.LIVE, CuratorID())
end

-- D27, since 2026-09-28 a window: a curator on a character outside the
-- community is asked once whether to add it (UI/JoinPrompt.lua)
function Sharing.LoginNotice(guid)
  if not Curator.JoinPrompt then return false end
  return Curator.JoinPrompt.Offer(guid)
end

-------------------------------------------------------------------------------
-- Wiring
-------------------------------------------------------------------------------
-- A stale K arriving after a new transfer began carries another request ID,
-- and each handler checks it
Transport.On("H", Sharing.OnHello)
Transport.On("Q", Sharing.OnRequest)
Transport.On("N", Sharing.OnResend)
Transport.On("K", Sharing.OnAcknowledge)
Transport.On("V", Sharing.OnSaved)
Transport.On("X", Sharing.OnCancel)

-- [Review request] in chat opens the prompt
if EventRegistry and EventRegistry.RegisterCallback then
  EventRegistry:RegisterCallback("SetItemRef", function(_, link)
    if link == Sharing.LINK and Sharing.OnPromptLink then pcall(Sharing.OnPromptLink) end
  end, Sharing)
end

local announced = false
local frame = CreateFrame("Frame")
pcall(frame.RegisterEvent, frame, "PLAYER_ENTERING_WORLD")
pcall(frame.RegisterEvent, frame, "CLUB_ADDED")
frame:SetScript("OnEvent", function(_, event)
  if event == "CLUB_ADDED" then announced = false end
  if announced then return end
  C_Timer.After(10, function()
    if announced then return end
    local ok = pcall(function()
      announced = Sharing.Announce() == true
      Sharing.LoginNotice(UnitGUID("player"))
    end)
    if not ok then Host.Log("Curator login notice failed") end
  end)
end)

-------------------------------------------------------------------------------
-- Tests: _test.Swap(state) puts state in place of the transfer, the
-- prompt and the pull session (none when state is nil) and returns what it
-- replaced (the loopback's set-aside, as Transport._test.Swap);
-- _test.Session() the pull session, as it stands
-------------------------------------------------------------------------------
Sharing._test = {}
function Sharing._test.Swap(state)
  local old = { transfer = transfer, prompt = prompt, cancelled = cancelled, session = session }
  state = state or {}
  transfer, prompt, cancelled, session = state.transfer, state.prompt, state.cancelled or {}, state.session
  return old
end
function Sharing._test.Session() return session end
