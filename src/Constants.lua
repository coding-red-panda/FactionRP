-- Constants.lua
--
-- Central configuration for the AddOn; every magic value lives here.

local _, ns = ...

local C = {}
ns.Const = C

-- Identity -----------------------------------------------------------------

C.ADDON_NAME = "FactionRP"
C.VERSION = "0.5.2"

-- Wire-protocol generation, stamped into every envelope. Peers below the
-- supported dialect floor are rejected; bump on breaking changes.
C.PROTO_MAJOR = 6

-- Communication -------------------------------------------------------------

-- Addon-message prefix registered with the client; max 16 characters.
C.MSG_PREFIX = "FRP"
-- Transport prefix used before the shortening; VER duplicates reach outdated clients.
-- Set nil after the transition to stop the duplicate announcements.
C.LEGACY_MSG_PREFIX = "FactionRP"

-- "about" rides ordinary envelopes on the ABOUT_SUBJECT endpoint and speaks
-- the FRP1 dialect verb schemas like every other service (see Dialects.lua).
C.ABOUT_MAX_RAW = 131072
C.ABOUT_MAX_ENCODED = 32768
C.ABOUT_TIMEOUT = 600
C.ABOUT_STALL = 30
C.ABOUT_COOLDOWN = 60
C.ABOUT_SOURCE_TTL = 600
C.ABOUT_SOURCE_CAP = 64

-- Estimated envelope + chunk header bytes around the ctl data field. Only
-- feeds the requester-side drain estimate for the loading deadline.
C.ABOUT_ENVELOPE_OVERHEAD = 160
-- Covers "FRP1 " + verb + spaces + id (<=32).
C.ABOUT_FRAME_OVERHEAD = 48
-- Min gap between offer replies to discovery broadcasts.
C.ABOUT_QUERY_INTERVAL = 2

-- Freshness gate for pulled Abouts. TTL scales linearly with the
-- advertised encoded size between these bounds.
C.ABOUT_CACHE_TTL_MIN = 120
C.ABOUT_CACHE_TTL_MAX = 900
C.ABOUT_CACHE_CAP = 64

-- Hidden channel for same-faction traffic, fixed since generation 6. The
-- generation travels in the envelope, so all future generations share it.
C.COMM_CHANNEL = "frpcomms"
-- Transitional bridge: channels of still-supported generations join beside
-- the unified one. Delete an entry when its dialect is dropped.
C.LEGACY_CHANNELS = {}
-- A fully amputated generation's channel, briefly joined to announce VER
-- there (stragglers still parse a newer-stamped FRP1 VER). Repoint on bumps.
C.VER_STRAY_CHANNEL = "frp5comms"

-- Field separator inside a message payload; virtually never appears in data.
C.SEPARATOR = "||"

-- Addon messages cap at 255 bytes; payload per chunk stays below this
-- to leave room for the chunk-framing header.
C.CHUNK_SIZE = 220

-- Outbound pacing. With the budget bucket disabled, SEND_RATE chunks per
-- second release on a SEND_INTERVAL tick via the legacy fractional bucket.
C.SEND_INTERVAL = 0.2
C.SEND_RATE = 2

-- Per-prefix send budget: burst up to the usable cap, then refill. The
-- reserve keeps one token unused as slack against client/server timing edges.
C.SEND_BUCKET_ENABLED = true
C.SEND_BUCKET_CAP = 10
C.SEND_BUCKET_REFILL = 1
C.SEND_BUCKET_RESERVE = 1

-- CTL pressure pacing. The sampler is read-only. Pressure scales refill and
-- burst down to a one-message floor, with short hard holds for external load.
C.SEND_BUCKET_MIN_REFILL = 0.5
C.CTL_SAMPLE_INTERVAL = 0.5
C.CTL_PRESSURE_BUSY = 0.7
C.CTL_PRESSURE_SCALE = 0.45
C.CTL_PRESSURE_CLEAR = 0.3
C.CTL_PRESSURE_IDLE = 0.05
C.CTL_BUSY_SECONDS = 2
C.CTL_RATE_WINDOW = 4
C.CTL_HOLD_MAX = 3
C.CTL_RECOVERY_SECONDS = 6
C.CTL_SCAN_MESSAGE_CAP = 512
C.CTL_SLOWLOG_CAP = 200
C.CTL_BACKLOG_DEPTH = 64
C.CTL_BACKLOG_DWELL = 4
C.CTL_WIRE_GRACE = 5

-- Cap on the reusable send-descriptor pool; sends beyond it just allocate.
C.POOL_SEND_DESC = 256

-- Hard bound on queued send chunks. A leg that cannot fit is dropped whole;
-- dropping individual chunks yields an incomplete message anyway.
C.SEND_QUEUE_CAP = 384

-- //edit: we let names and club data settle before starting to work again
C.LOADING_RESUME_DELAY = 3
C.WHISPER_FAILURE_TTL = 60
C.WHISPER_ERROR_WINDOW = 10
C.REFRESH_QUERY_INTERVAL = 10

-- FRP1 control channel -----------------------------------------------------
-- Control messages are envelopes whose subject is CTL_SUBJECT (subjects are
-- always GUIDs, so "_frp" never collides). The data field carries
-- "FRP1 <verb> <args>".
--   HELLO <version>  BNet peer probe ("I run FactionRP")
--   HI <version>     handshake reply
--   VER <version>    one-time version broadcast on login
-- These three are the frozen handshake vocabulary: every generation emits
-- and parses them identically so peers can be discovered before their
-- generation is known.
--   REQ/ACK/OK/NOK   negotiated pull-exchange verbs. Their argument schemas
--   live in the per-generation dialect tables (src/Dialects.lua); dispatch
--   reads named fields, never positional args.
-- Control messages are never cached, injected, or relayed.
C.CTL_SUBJECT = "_frp"
C.CTL_PROTO = "FRP1"

-- Reserved envelope subject for the About exchange; never a GUID.
C.ABOUT_SUBJECT = "_frpabout"

-- Seconds a partial multi-chunk message is kept before discard, measured
-- from its first chunk. Must exceed the sender's worst-case drain at the
-- minimum pressure-aware rate: the largest legit leg is the About data
-- payload, ~150 chunks.
C.REASSEMBLY_TIMEOUT = 330

-- Bounds on inbound chunk streams. No legit send should
-- come even close to these.
C.REASSEMBLY_MAX_CHUNKS = 512 -- ~112KB per logical message
C.REASSEMBLY_PER_SENDER = 4   -- concurrent partial streams per sender

-- Decompressed payload bound for inbound profile data. The chunk cap bounds
-- compressed bytes only and deflate expansion is unbounded, so the
-- serialized profile is size-checked before CBOR deserialization.
C.PROFILE_MAX_RAW = 131072

-- Seconds the online BNet game-account list is memoized; enumeration
-- allocates client tables per account, so stale presence is acceptable.
C.BNET_MEMO = 15

-- BNet peer confirmation (FRP1 HELLO/HI handshake). Data goes only to
-- confirmed accounts; unconfirmed ones get rotating HELLO probes.
-- One HELLO per eligibility window: an unanswered probe ignores the
-- account after BNET_PROBE_DEADLINE until BNET_IGNORE_TTL decays it or
-- the account comes online. Confirmations expire BNET_CONFIRM_TTL after
-- the peer's last proof.
C.BNET_CONFIRM_TTL = 1800
C.BNET_PROBE_INTERVAL = 5   -- probe ticker cadence (burst + sweep tick)
C.BNET_PROBE_DEADLINE = 60  -- an awaiting probe older than this is ignored
C.BNET_IGNORE_TTL = 600     -- ignore-list decay
C.BNET_HI_COOLDOWN = 30     -- min gap between HI replies to the same account

-- Seconds a sender failing the protocol/malformed gates is blocked at
-- chunk level. Decays so a peer upgrading mid-session recovers.
C.REJECTED_SENDER_TTL = 300

-- Pull exchange. Requests are serial: one subject at a time, REQ'd to a
-- single contact (per-tier shuffled decks over confirmed BNet peers, then
-- guild and community relays). A silent contact drops the subject outright
-- unless it is a total stranger (no shared club/guild, no group, no BNet
-- friend) AND we hold no confirmed relay: the mesh leg is cold-start
-- coverage only.
-- Such strangers fall back to a single channel REQ, collecting whispered
-- ACKs for REQ_CHANNEL_WINDOW and granting the freshest offer.
C.REQ_CONTACT_TIMEOUT = 12  -- silent contact drops the request
C.REQ_DATA_TIMEOUT = 120   -- accepted request expires without data
C.REQ_DATA_STALL = 25      -- granted serve dies if no chunk lands this long
C.REQ_DATA_JITTER_PCT = 0.25 -- upward margin on the computed data deadline
C.SERVE_REFRESH_TTL = 3600 -- held copies this fresh serve without a refresh query
C.REQ_COOLDOWN = 60        -- min gap between requests for the same subject
C.REQ_BACKLOG_CAP = 8      -- queued subjects awaiting their turn
C.MOUSEOVER_REQ_DELAY = 3  -- hover this long on an xfac unit before a REQ
C.MOUSEOVER_GRACE_PERIOD = 1 --//edit: keeping hover progress through tiny interruptions
C.MOUSEOVER_CHECK_INTERVAL = 0.1 --//edit: only while a hover request is pending
C.REQ_SENDER_INTERVAL = 2  -- min gap between inbound unicast REQs per sender
C.FANOUT_INFLIGHT_MAX = 3 -- initiated sends (HELLO probes) allowed queued
C.SERVE_PENDING_CAP = 16 -- bound on granted-or-awaiting serves per peer+subject
C.SERVE_TIMEOUT = 30     -- pending serve expires without an OK

-- Channel fallback. One broadcast REQ per request, only for stranger
-- subjects while we hold no confirmed relay. REQs park in "chan-wait"
-- while REQ_CHANNEL_INTERVAL has not
-- elapsed since our last broadcast, giving up after REQ_CHANNEL_WAIT_MAX.
-- Inbound channel REQs are throttled per requester at
-- REQ_CHANNEL_SENDER_INTERVAL; we self-rate at the same pace, so only
-- old-version or abusive clients trip it.
C.REQ_CHANNEL_WINDOW = 3          -- collect ACKs this long, then grant best
C.REQ_CHANNEL_INTERVAL = 10       -- min gap between our channel REQs
C.REQ_CHANNEL_WAIT_MAX = 30       -- chan-wait gives up after this
C.REQ_CHANNEL_SENDER_INTERVAL = 10 -- per-requester inbound channel REQ throttle
C.REQ_CHANNEL_ACK_CAP = 8         -- offers recorded per broadcast

-- Mesh sampling. Above REQ_MESH_SAMPLE_AT members the channel leg
-- whispers its REQ (flagged REQ_MESH_FLAG) to REQ_MESH_SAMPLE_SIZE
-- random members instead of broadcasting, bounding the ACK barrage.
C.REQ_MESH_SAMPLE_AT = 10   -- mesh size above which channel REQs sample
C.REQ_MESH_SAMPLE_SIZE = 3  -- random members whispered per sampled REQ
C.REQ_MESH_FLAG = "m"       -- REQ flag field: sampled mesh request

-- Held-copy suppression: after we accept a profile, local requests for the
-- subject are suppressed for REQ_HELD_TTL while the RP AddOn's register
-- still holds it (db.seen[guid].holdUntil). A register purge releases the
-- suppression early.
C.REQ_HELD_TTL = 1800

-- A servable server refreshes its held copy before ACKing; the reply
-- defers until data lands or the delay elapses. A known-but-unserved unit
-- instead fetches the profile on demand, deferring for REQ_FETCH_DELAY.
-- A from-nothing pull runs longer than a refresh.
C.REQ_FRESHEN_DELAY = 2 -- seconds a serve waits for a refresh
C.REQ_FRESHEN_MAX = 16  -- bound on deferred replies
C.REQ_FETCH_DELAY = 20  -- seconds a fetch waits for the pull to land
C.REQ_FETCH_TTL = 600   -- a pulled subject serves from the register this
						-- long before another REQ may re-query it

-- Channel serve cooldown: while a granted serve's chunks sit in the send
-- queue we ACK no broadcast REQs at all, and once a mesh serve's last
-- chunk leaves the queue we stay muted for a window scaled by mesh size —
-- SERVE_CHANNEL_COOLDOWN_MIN on a thin mesh, growing linearly to the MAX
-- at SERVE_MESH_DENSE channel members (CHANNEL_COUNT_UPDATE count). The
-- mesh spreads each profile, so on a dense mesh back-to-back serves are
-- redundant load; on a thin one availability beats dedup. REQs for our
-- own GUID bypass it; we are authoritative for ourselves.
C.SERVE_CHANNEL_COOLDOWN_MIN = 10
C.SERVE_CHANNEL_COOLDOWN_MAX = 60
C.SERVE_MESH_DENSE = 10

-- Freshness floor ------------------------------------------------------------
--
-- db.seen[guid] persists the best "as of" claim accepted per subject
-- ({ at, unitID, pid, cv, addon }). Copies claiming older than the floor
-- are rejected; the floor is clock-derived, so a skew tolerance applies.
C.FRESHNESS_SKEW = 3600

-- Hard cap on persisted freshness records (db.seen); overflow evicts the
-- lowest-claim record.
C.SEEN_CAP = 20000

-- Version announcement (issue #19) -----------------------------------------
--
-- Once per session we broadcast "VER <version>" on the comm channel, read
-- from the .toc via C_AddOns.GetAddOnMetadata. Receivers print an update
-- notice when it is newer.
C.VER_BROADCAST_DELAY = 15  -- seconds after login before the first attempt
C.VER_BROADCAST_RETRY = 30  -- gap between retries (channel join pending)
C.VER_BROADCAST_ATTEMPTS = 3 -- total attempts before giving up
-- The previous channel is joined only for the announcement; membership is
-- held this long so the queue can flush, then we leave.
C.VER_PREV_CHANNEL_HOLD = 30

-- Caching -------------------------------------------------------------------

-- Time-to-live for a cached profile, in seconds (5 minutes per the design).
C.CACHE_TTL = 300

-- How often (seconds) the cache sweeps and removes expired entries.
C.CACHE_SWEEP_INTERVAL = 60

-- Records the sliced seen-record sweep drains per frame.
C.SEEN_SWEEP_SLICE = 50

-- Received-profile re-publish ------------------------------------------------
--
-- When the RP AddOn reports profile data arriving over its own channels
-- (ProfileAdapter:registerReceivedListener), the Scanner re-extracts and
-- publishes it to the local cache. These bounds cap the extraction work.
--
-- Receipts arrive as per-section messages; RECEIVED_DEBOUNCE coalesces them
-- after the last one, and RECEIVED_JITTER staggers simultaneous updates.
C.RECEIVED_DEBOUNCE = 1.5
C.RECEIVED_JITTER = 4

-- Received-trigger publishes drain through a bounded queue: one extraction
-- per RECEIVED_ORIGIN_INTERVAL, oldest dropped on overflow.
C.RECEIVED_ORIGIN_INTERVAL = 5
C.RECEIVED_ORIGIN_QUEUE = 20

-- Seconds a GUID-resolution result is memoized, bounding roster scan cost.
C.GUID_RESOLVE_MEMO = 60

-- Whisper relay confirmation (HELLO/HI over addon whispers, same lifecycle
-- as the BNet handshake). Any parseable inbound whisper confirms the sender.
-- Ignore is offline-aware, not time-driven: a member stays ignored while
-- continuously online (their silence is the answer) and is un-ignored only
-- after being observed offline by the roster scan — silence during an
-- absence explains itself, so they earn a retry when they return.
C.RELAY_PROBE_INTERVAL = 30 -- gap between whisper probe bursts
C.RELAY_PROBE_BURST = 5     -- probe targets per burst
C.RELAY_CONFIRM_TTL = 1800  -- relay confirmation expires without fresh proof
C.RELAY_PROBE_COOLDOWN = 45 -- per-target probe gap AND the answer window
C.RELAY_PROBE_MAX = 1       -- unanswered probes before ignoring
C.RELAY_HI_COOLDOWN = 30    -- min gap between HI replies to the same target

-- Seconds the scanned club roster is memoized. Stale rosters rebuild
-- incrementally, ROSTER_SLICE member lookups per frame. Opening the
-- Communities UI triggers an early rebuild — member data streams in for
-- the UI anyway, so the scan is cheap then. The longer memo funds faster
-- probe bursts below.
C.COMM_ROSTER_MEMO = 90
C.ROSTER_SLICE = 20

-- Club member data streams in lazily; a build that raced it retries this
-- many seconds out instead of waiting a full memo window.
C.ROSTER_RETRY = 5

-- Min gap between UI-triggered roster rebuilds (Communities UI opens), so
-- frame spam cannot restart builds.
C.ROSTER_UI_REFRESH = 30

-- Injection into the RP AddOn's register is queued: register writes fire
-- the AddOn's own events, so bursts amortize at INJECT_BURST per interval.
C.INJECT_INTERVAL = 0.5
C.INJECT_BURST = 2

-- Debug & statistics ---------------------------------------------------------
--
-- Debug output splits into independently-toggleable categories
-- (ns.db.debug[category]); `all` overrides every category.
C.DEBUG_CATEGORIES = {

	{ key = "receive",   desc = "Log each fully-received inbound message" },
	{ key = "cache",     desc = "Log cache store/update/refresh results and seen-cap evictions" },
	{ key = "queue",     desc = "Log received-profile queueing and skips" },
	{ key = "fanout",    desc = "Log the REQ contact pick" },
	{ key = "chunks",    desc = "Log every wire chunk in/out (very noisy)" },
	{ key = "targets",   desc = "Allow pinned whisper targets to send" },
	{ key = "peers",     desc = "Log BNet probe/confirm and REQ exchange events" },
	{ key = "stats",     desc = "Collect traffic statistics (/frp stats)" },
	{ key = "reorders",	 desc = "Print reorder ops in chat."}
}

-- Statistics collection is session-only and bounded: reservoirs cap samples,
-- rates use a bucketed ring so memory stays flat.
C.STATS_RESERVOIR = 256 -- samples kept for median size/duration queries
C.STATS_RECENT = 50     -- per-message records kept in the recent ring buffer
C.STATS_RATE_WINDOW = 60 -- seconds covered by the rolling rate window
C.STATS_RATE_BUCKETS = 12 -- buckets the window is divided into

-- Elixir of Tongues reminder ------------------------------------------------
--
-- While the player's Elixir of Tongues buff is within ELIXIR_NOTICE_LEAD
-- seconds of expiring, a pop-up offers to consume another elixir or to
-- ignore it. The reminder fires once per application of the buff; ignoring
-- it leaves that application warned, refreshing it re-arms the reminder.
-- None of this state is persisted.
C.ELIXIR_ITEM_ID = 2460
C.ELIXIR_SPELL_ID = 2336
C.ELIXIR_NOTICE_LEAD = 180 -- three minutes left
C.ELIXIR_NOTICE_INTERVAL = 1
C.ELIXIR_NOTICE_GRACE = 3 -- pause after a refresh before polling again

-- Profiles ------------------------------------------------------------------

-- Identifiers for the AddOn a profile originated from; sent on the wire so
-- the receiver picks the right adapter.
C.SOURCE = {
	TRP3 = "TRP3",
}
