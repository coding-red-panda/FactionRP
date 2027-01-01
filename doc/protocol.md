# FactionRP Wire Protocol

This document describes the on-the-wire behavior of FactionRP: message
formats, chunking, the FRP1 control channel, the BNet peer handshake, and the
pull exchange that moves profile data cross-faction. All constants referenced
live in `src/Constants.lua`.

## Transport

Protocol traffic uses the addon-message prefix `FRP` (`C.MSG_PREFIX`, ≤16
bytes), apart from the one-way legacy `VER` copy described below, and travels
over these mediums:

| Medium     | API path                                         | Reach                        |
|------------|--------------------------------------------------|------------------------------|
| `CHANNEL`  | `SendAddonMessage` on the `frpcomms` channel     | same-faction subscribers     |
| `WHISPER`  | `SendAddonMessage` to a player                   | cross-faction club members   |
| `BNET`     | `BNSendGameData` to a `gameAccountID`            | BNet friends, any faction    |

The send primitives accept group kinds (`PARTY`/`RAID`/`INSTANCE_CHAT`) but
nothing uses them — group comms are TRP3's domain.

`FactionRP` (`C.LEGACY_MSG_PREFIX`) was the transport prefix before it was
shortened. Current clients do not accept legacy-prefix traffic; outbound
`VER` announcements are duplicated onto it only so pre-shortening clients
still receive an update notice. Setting `C.LEGACY_MSG_PREFIX` to nil retires
those duplicates after the transition.

`frpcomms` is an ordinary custom chat channel (like `/1`), joined via
`JoinTemporaryChannel`. Its name is fixed since generation 6: the
generation travels inside the envelope now, so all future generations
share one channel instead of minting a fresh `frp<N>comms` per bump.
While a previous generation's dialect is still supported, its old channel
is also joined (`C.LEGACY_CHANNELS`, currently empty) — channel
REQs broadcast there in the matching dialect so the older fleet keeps
serving and being served during the transition. Deleting a dialect's
entry retires its bridge.
Custom channels are faction-scoped — an
opposite-faction player can never be on it — so its job in the exchange is
the **same-faction holder pool**: every faction-mate who previously pulled
a subject is a candidate server, and one channel chunk reaches all of them.
Channel sends echo back to the sender; those self-echoes are dropped on
receipt (`sender == our GUID`).

There is no "COMMUNITY" medium — a club cannot carry addon messages at
all. Cross-faction addon whispers are only possible between members of the
same community/guild club, so club membership is what makes `WHISPER`
deliveries *legal* across factions; the roster exists purely to enumerate
those whisper-reachable targets. BNet works between any friends and ignores
faction entirely.

**Every leg is a single hop.** The requester unicasts `REQ` to one contact
at a time; a recipient that can serve replies `ACK` and, once granted
with `OK`, sends the profile *directly* to the requester — always as a
`WHISPER` or `BNET` leg; data never travels on the channel or group media.
"Relay" in this document means a reachable
cross-faction *endpoint* — never a forwarder: no client relays or re-sends
anything on behalf of another. `REQ`s are broadcast only as a fallback,
once per request and only for stranger subjects (see "The pull exchange");
a channel answer can only be a faction-mate's cached copy.

Sends are routed through the embedded Chomp's
`SendAddonMessage`/`BNSendGameData` (raw ChatThrottleLib passthrough — the
prefix and text reach receivers unwrapped).

## Message envelope

A logical message is a single string of eight `||`-separated fields
(`C.SEPARATOR`):

```
sender || subject || unitID || addon || originTime || contentVersion || protoMajor || data
```

| Field            | Meaning                                                          |
|------------------|------------------------------------------------------------------|
| `sender`         | GUID of the *immediate* sender (us whenever we originate/serve)  |
| `subject`        | GUID of the profile owner, or the reserved token `_frp`          |
| `unitID`         | "Name-Realm" of the subject                                      |
| `addon`          | source RP AddOn id (`TRP3`) — `"FRP"` on control messages        |
| `originTime`     | freshness claim: `time()` for self-serves; the holder's last-seen "as of" stamp otherwise |
| `contentVersion` | opaque version string (`c#:k#:m#` section versions)              |
| `protoMajor`     | the sender's wire-protocol generation (`C.PROTO_MAJOR`, now 6)    |
| `data`           | payload; may itself contain `\|\|` — it is always the last field   |

A message is malformed unless all seven separators are present and
`originTime` parses as a number.

### Protocol versioning

`protoMajor` stamps the sender's *true* generation on every envelope,
even when the payload was downgraded for the recipient. Each supported
generation is described by a frozen dialect table (`DIALECTS` in
`src/Dialects.lua`): its ctlProto marker, its control-verb argument
schemas, and its profile codec. Dialects are written once at bump time
and never edited later; dropping a generation means deleting its entry.

Negotiation works because every leg encodes at
`min(sender generation, recipient generation)`:

- A peer's generation is knowable from the stamps on its own envelopes
  and is recorded per session (`relays[].proto`, `bnetPeers[].proto`).
- Unicast legs encode at `min(own, peerGen)`; channel-context sends
  encode at the sender's own generation; a REQ's `pendingServe` stores
  the requester's stamp so the serve comes back in the right dialect.
- Inbound, the receiver decodes via `DIALECTS[min(stamp, own)]` — the
  sender's clamp and the receiver's clamp resolve to the same dialect
  whenever both know each other's generation.

The version gate is now a *floor*: receivers reject any envelope stamped
below the lowest supported generation (`statsError("proto_old")`), before
any peer-state side effect — a too-old or forged message cannot confirm a
relay, serve a request, or enter the cache. That is the semantic
amputation: generations whose dialect was removed are ignored entirely,
while supported generations interoperate. Newer-than-own stamps pass and
decode against our newest dialect, which is correct by construction when
the sender downgraded for us and merely best-effort when they did not.
On load and on every (re)join we *leave* the legacy `FactionRP` channel
and every `frp<N>comms` channel outside our join set — channel membership
survives `/reload` (until logout), so an upgraded client would otherwise
keep hearing dead-generation traffic for the session.
Bump `C.PROTO_MAJOR` on any wire-incompatible change and write the new
dialect table then.

Because the version field lives inside the envelope, a chunk cannot be
classified until its message is fully reassembled. To keep old-protocol
senders from burning inbound processing anyway, any sender whose completed
message fails the version gate (or fails to parse at all) is recorded in a
sender-level blocklist: subsequent chunks from that sender are dropped
before reassembly for `REJECTED_SENDER_TTL`. The block decays so a
peer that upgrades mid-session recovers automatically; blocked traffic is
still counted in inbound byte stats, it just never reaches the assembler.

- **Data envelopes**: `data` is the dialect-serialized, deflate-compressed,
  NUL-escaped profile table `{ profileID, sections, clientInfo }` —
  native `C_EncodingUtil` CBOR under dialect 6.
  The decompressed payload is size-checked before deserialization
  (`PROFILE_MAX_RAW`): the chunk cap bounds compressed bytes only, and
  deflate expansion is unbounded — ~100 MB of zeros inflates from ~97 KB,
  so a hostile leg under the chunk cap can force a ~100 MB inflate before
  the check rejects it. The client API has no bounded or streaming
  inflate, so that residual is accepted. Servers apply the same bound
  before serving and refuse rather than queue a guaranteed reject.
- **Control envelopes**: `subject` is `_frp`; `data` is plain text
  `FRP1 <verb> <args>` per the negotiated dialect's verb schema.

## Chunking and reassembly

Addon messages cap at 255 bytes. Each logical message is split into chunks
of at most `C.CHUNK_SIZE` payload bytes with a framing header:

```
<messageId>:<index>:<total>:<payload>
```

Receivers reassemble per `(senderKey, messageId)` (two-level map — senderKey
is the whisper name/channel sender or `bn:<gameAccountID>`). Partial buffers
expire after `C.REASSEMBLY_TIMEOUT`; duplicate chunks are counted and
ignored. Chunk framing is validated on arrival: `total` may not exceed
`REASSEMBLY_MAX_CHUNKS`, `index` must sit inside `[1,total]`, a
stream's `total` cannot change mid-flight, and at most
`REASSEMBLY_PER_SENDER` partial streams are kept per sender. Violating
chunks are dropped without consequence to the sender — buggy is not hostile.

## Pacing and the send queue

Every outbound chunk — data or control — queues through a paced send queue:

- **Budget mode** (default): a per-prefix token bucket with
  `SEND_BUCKET_CAP` burst capacity refilling at `SEND_BUCKET_REFILL`
  messages per second. `SEND_BUCKET_RESERVE` is held back as timing slack,
  so the defaults permit a 9-chunk burst and a sustained 1 chunk/second.
  The local budget starts empty at addon load because the real remaining
  allowance is not queryable; it refills by elapsed time even while sends
  are held.
- **Legacy mode**: setting `SEND_BUCKET_ENABLED = false` restores the old
  fixed-rate limiter, `C.SEND_RATE` chunks per second released on a
  `C.SEND_INTERVAL` tick.
- **CTL pressure pacing**: because Blizzard's real allowance is not
  queryable, `SendPacing` treats ChatThrottleLib congestion as the cooperative
  pressure signal. It passively samples queued bytes, blocked pipes,
  time-smoothed throughput, and bypass traffic without calling or hooking CTL.
  FRP-owned pipes are accounted separately from external traffic so an
  ordinary burst does not look like someone else's backlog. Chomp completion
  callbacks also measure handoff-to-wire latency and stamp wire completion
  metadata.
- **Adaptive rate**: pressure scales budget refill linearly down to
  `SEND_BUCKET_MIN_REFILL` (one chunk every two seconds) and the usable burst
  down from 9 toward 1. High external pressure hard-holds release for at most
  `CTL_HOLD_MAX` seconds (including active CTL throttling), then the sender
  resumes at the scaled floor rather than stalling forever. Recovery is
  gradual over `CTL_RECOVERY_SECONDS`.
  Legacy mode honors the same hard hold but keeps its fixed rate.
- **Bound**: `C.SEND_QUEUE_CAP` chunks. A *leg* (one message to one
  destination) that cannot fit entirely is dropped whole — partial legs only
  produce guaranteed-incomplete messages downstream.

Pressure incidents go into a bounded 200-entry ring: scaling and hard-hold
transitions, inferred CTL throttle episodes, non-success send results, queue
backlogs, whole-leg drops, and observer degradation if a future CTL layout no
longer matches the probe. The ring stores structured fields only and formats
entries for `/frp stats slow [n]` or the debug UI on demand. Request and
About deadlines add the current queue drain estimate plus a bounded CTL delay
margin, and response timers use callback wire time when it is known.

## The FRP1 control channel

Control messages are ordinary envelopes with `subject = "_frp"` and
`data = "FRP1 <verb> <args>"`. Control messages are
**never cached, never injected, never relayed** — they
terminate at the recipient. Clients without FRP1 parse the envelope, fail to
decode `data` as a profile, and drop it harmlessly.

Verbs split into two sets:

- **Frozen handshake vocabulary** — `HELLO`, `HI`, `VER`. Every generation
  emits and parses `FRP1 <verb> <addonVer>` identically, so a peer can be
  discovered and told its version is stale before its generation is known.
- **Negotiated verbs** — `REQ`, `ACK`, `OK`, `NOK`. Each dialect table
  declares an ordered field schema per verb; `parseCtl` decodes wire text
  into a canonical record of named fields and `buildCtlData` serializes
  fields back under the chosen generation. Schemas are append-tolerant:
  trailing args beyond the declared fields are ignored on parse.

| Verb    | Args                | Meaning                                     |
|---------|---------------------|---------------------------------------------|
| `HELLO` | version             | BNet/whisper probe — "I run FactionRP"      |
| `HI`    | version             | handshake reply                             |
| `VER`   | version             | one-time version broadcast on login (see below) |
| `REQ`   | guid [unitID] [seenAt] [pid] [cvHash] [flag] | pull request — "who can serve this profile?" |
| `ACK`   | guid seenAt [dirSeenAt]| "I can serve it, as of `seenAt`"         |
| `OK`    | guid                | grant — "you may send it"                   |
| `NOK`   | guid                | cancel — winner mid-send, data landed elsewhere |

`REQ` is the only multi-argument verb:

- `unitID` — the subject's `"Name-Realm"` as computed by the requester's RP
  AddOn — the exact key its register uses. It is optional
  (adapter-less requesters send the guid alone) and lets any server answer
  straight from its register without local guid→unitID state.
- `seenAt` — the requester's freshness floor: the best "as of" claim it has
  accepted for the subject (see *Freshness floor* below).
- `pid` — the profileID the requester's copy is bound to, or `-`.
- `cvHash` — an 8-hex-char hash of the requester's contentVersion, or `-`.
- `m` — the sampled-mesh marker: the `REQ` was whispered to a random
  channel member in place of a broadcast (see *mesh sampling* below). The
  recipient answers with channel arbitration — `ACK`, then serve only on
  `OK` — instead of serving a whispered `REQ` at once. Servers too old
  to parse the field just serve immediately, which still works.

`seenAt`/`pid`/`cvHash` are only sent when `unitID` is present. A server
whose own claim (`seenAt`) is no newer than `seenAt` *and* whose held
profileID or contentVersion matches suppresses its ACK — serving identical
or staler lineage would only cost a wasted data leg. A server holding a
*different* profileID (the subject switched profiles) still ACKs: the
requester's floor arbitrates on arrival anyway.

`ACK` carries the server's own `seenAt` claim; the requester denies (no
`OK`) an ACK whose claim is below its floor — a fast-but-stale holder can
never win the grant. `OK`/`NOK` still carry the guid only — it is the wire
identity.

### BNet peer confirmation

We never assume a silent BNet friend runs FactionRP. Per-account state
(session-only):

```
unconfirmed → awaiting → (unanswered past deadline) → ignored
                 ↑              │                         │
                 └──────────────┴── TTL / presence ───────┘
any parseable inbound message → confirmed (BNET_CONFIRM_TTL)
```

- **Probing**: every `BNET_PROBE_INTERVAL` tick we burst `HELLO <ver>`
  to every eligible account — unconfirmed, non-ignored, and not already
  awaiting — bounded only by the shared in-flight send budget; the paced
  queue does the wire throttling. Each queued probe marks the account
  awaiting. The account pool is filtered at enumeration:
  same-faction WoW characters (`factionName` matching ours) are excluded —
  the faction channel reaches them already, so they are never a valid
  cross-faction relay. Unknown/unreadable factions stay in the pool.
- **Confirming**: any complete, parseable FRP message from an account —
  `HELLO`, `HI`, `REQ`, or data — confirms it for `BNET_CONFIRM_TTL`.
- **Replying**: `HELLO` is answered with `HI <ver>` (rate-limited to one
  per `BNET_HI_COOLDOWN` per account). `HI` is never answered — the
  exchange terminates after one round-trip.
- **Ignoring**: a probe unanswered past `BNET_PROBE_DEADLINE` (covers
  a busy peer's queue drain) benches the account for `BNET_IGNORE_TTL`.
  `BN_FRIEND_ACCOUNT_ONLINE` clears
  the ignore *of the account that logged in* (resolved friendId →
  gameAccountInfo) with a fresh probe slate — other accounts' ignores stay
  put. `BN_DISCONNECTED` wipes the map. The online-account memo is
  TTL-governed only (`BNET_MEMO`); presence events
  (`BN_FRIEND_INFO_CHANGED`/`FRIENDLIST_UPDATE`) do not invalidate it.
  They fire on zone/status churn, and invalidating on each drove
  re-enumeration at the probe-tick cadence instead of the memo baseline
  (issue #103). Stale presence in the memo is accepted by design.
- **Data and REQ legs on BNet go to confirmed accounts only.**

Whisper peers (cross-faction club members) use the same probe/confirm/ignore
lifecycle as BNet accounts:

- **Probing**: bursts of up to `RELAY_PROBE_BURST` whispered
  `HELLO <ver>`s every `RELAY_PROBE_INTERVAL`, walked in order by a
  rotating cursor — guild members before community members, so every
  candidate gets a turn and unanswered probes never repeat on the same
  people. Each candidate gets exactly `RELAY_PROBE_MAX` probe; a
  whispered `HELLO` is answered `HI` (rate-limited per sender by
  `RELAY_HI_COOLDOWN`).
- **Confirming**: any parseable inbound whisper from an opposite-faction
  club member — `HI`, `ACK`, `REQ`, or data — confirms them for
  `RELAY_CONFIRM_TTL` and clears probe/ignore state. Confirmed
  relays get fanout priority and are never probed — real inbound traffic
  is the only thing keeping them warm, so a relay that goes silent decays
  back to unconfirmed on its own.
- **Ignoring**: an unanswered probe past its answer window
  (`RELAY_PROBE_COOLDOWN`) kicks the target to the ignore list at the
  next rotation pass. Ignore is *offline-aware*, not time-driven: a
  member stays ignored while continuously online — their silence is the
  answer — and is un-ignored only after being observed *offline* by the
  roster scan, since silence during an absence explains itself. They earn
  a retry when they return. Ignored targets are skipped by `REQ` fanouts
  too. The underlying club roster is memoized `COMM_ROSTER_MEMO`
  and rebuilt incrementally; opening the Communities UI forces an early
  rebuild (rate-gated `ROSTER_UI_REFRESH`) because member data streams
  in for the UI anyway. `startRosterBuild` itself no-ops while a build is
  in flight, so neither entry point can start or queue an overlapping
  scan. Member data streams only on demand: each unready club gets a
  `C_Club.FocusMembers` request (the same call the Communities UI makes
  when a club is selected) and is parked for one end-of-build revisit,
  then skipped if still unready — a laggy club never vetoes the rest of
  the roster. `CLUB_MEMBERS_UPDATED` kicks an early rebuild through the
  same rate gate when a requested stream lands.

`REQ` whisper legs reach only proven targets — confirmed BNet peers and
confirmed whisper relays; the unconfirmed roster is the probe rotation's
job, so a request never whispers strangers.

### Version announcement (`VER <addonVer>`)

Once per session, shortly after login, every client broadcasts its addon
version — a `VER <addonVer>` control chunk (addonVer read from the
.toc's `## Version:` via `C_AddOns.GetAddOnMetadata`) on every channel it
sits on (no BNet/whisper legs): the unified `frpcomms` plus each joined
legacy channel, so every still-supported generation hears it in the
frozen handshake form. The most recently amputated generation gets one
courtesy notice too:
the broadcast joins the pinned stray channel
(`C.VER_STRAY_CHANNEL`, currently `frp5comms`) just long enough to
launch the chunk there — membership is dropped `VER_PREV_CHANNEL_HOLD`
later. Generations older than the pinned one get no notice at all.
Stray-generation clients accept a higher-generation `VER`
(their gate only rejects *lower* generations), so the notice still
reaches them. Repoint `VER_STRAY_CHANNEL` on every `PROTO_MAJOR` bump
that strands a channel. While `C.LEGACY_MSG_PREFIX` is set, every channel
launch carries the same `VER` chunk twice: once on the current `FRP` prefix
and once on the pre-shortening `FactionRP` prefix. The legacy copy is
strictly a one-way migration notice; legacy-prefix replies and data are not
accepted. A receiver that hears a
newer version than its own prints a chat notice that it is outdated.
Notices are deduped by the highest version already announced that session,
so a wave of peers logging in cannot spam the chat; `/frp status` shows the
newest version announced by any peer. No reply is ever sent —
discovery/backpressure is not the goal, awareness is.

## The pull exchange

Profiles move on demand. A pull is triggered when the user mouseovers or
targets an opposite-faction player whose profile we do not hold fresh.
Pulls only run while the player is in character — requested while out of
character they are skipped rather than queued, and the tooltip indicator
explains the gate. The gate is user-toggleable:
`/frp iccheck off` (persisted in `FactionRPDB.icCheck`) lets pulls run
while OOC. Requests are **serial**: at most
one subject is in flight, and each subject is tried against exactly one
contact. Picks come from per-tier shuffled
decks so every contact serves at most one request per cycle:

1. confirmed BNet peers (subject-first when the subject themselves is a
   BNet-reachable FRP peer — a self-serve is authoritative),
2. confirmed guild-club relays,
3. confirmed community-club relays.

Each tier holds a *draw* and a *spent* pile: newly eligible contacts
insert at a random draw position, and picks pop the draw head into
spent. Tier order is cycle ordering, not exhaustion — picks take BNet
draws until drained, then guild, then community, and only once *every*
tier's draw is empty do all spent piles reshuffle back for the next
cycle. The decks decorrelate pick order across clients — a fixed roster
order would have every holder's first picks land on the same member —
while contacts that go stale mid-cycle (offline, decayed confirmation)
drop out at pop time.

```
requester                                one contact
    │  REQ <guid> [unitID] [seenAt] [pid] [cvHash] ─► (direct whisper/BNet)
    │                                          └ can serve? → ACK
    │                                            cannot?  → silence
    │  ◄── ACK <guid> <seenAt> [dirSeenAt] ── opens the data window
    │  ── OK <guid> ──► grants the pendingServe
    │  ◄── data envelope ── holder serves direct
```

Silence is the only rejection — there is no `NOK` on the unicast path.
After the ACK the requester grants the offer with `OK` and waits for the
profile; an ungranted pendingServe expires via `SERVE_TIMEOUT`. The window
is bounded
by a stall watch — no chunk from the grantee for `REQ_DATA_STALL`
ends it early — and by a deadline that starts as `REQ_DATA_TIMEOUT`
and recomputes once the serve's first chunk lands: `total` divided by the
conservative peer sustained rate, scaled by per-request upward jitter
(`REQ_DATA_JITTER_PCT`, up to +25%) plus queued-traffic headroom and a
stall-length grace. The peer rate is the slower of the legacy fixed rate and
the budget refill rate, so peers in either send mode remain inside the
deadline. A serve that keeps landing chunks gets the time its own size
provably needs.

**Channel fallback.** When the unicast leg fails — no reachable contact,
a silent contact, or a serve that stalled or expired — the subject gets
one channel attempt *if it is a stranger*: the fallback is skipped when
the subject shares a guild or community club with us, is a BNet friend,
or sits in our group, because those relations already provide a native
or direct pull path. It is also skipped whenever we hold any confirmed
relay at all — a fresh BNet peer or an online club relay — since the
mesh exists to cover having *no* proven contacts, not to rescue ones
that failed. On a thin mesh the fallback broadcasts a single
`REQ` on `frpcomms` (plus one per joined legacy channel, in that channel's
dialect); on a mesh larger than `REQ_MESH_SAMPLE_AT`
members it instead whispers the `REQ` — flagged with the `m` marker —
to `REQ_MESH_SAMPLE_SIZE` random channel members, because a dense
mesh would have every holder `ACK` at once. The sample is drawn from
`C_ChatInfo.GetChannelRosterInfo` (kept current by
`CHANNEL_COUNT_UPDATE`/`CHANNEL_ROSTER_UPDATE`); if the roster has not
streamed yet the request simply stays parked in `chan-wait` rather than
spending a full broadcast. Either way the requester collects whispered
`ACK` offers for
`REQ_CHANNEL_WINDOW`, then `OK`s the offer with the best score —
`max(seenAt claim, dirSeenAt)` where `dirSeenAt` is the server's TRP3
directory last-seen stamp (`profile.time`), a second freshness signal
for when a holder has touched the subject's register entry more recently
than its copy's claim suggests. All other offerers get silence; their
pending serves expire via `SERVE_TIMEOUT`. A request parks in
`chan-wait` while `REQ_CHANNEL_INTERVAL` has not elapsed since our
last broadcast, giving up after `REQ_CHANNEL_WAIT_MAX`:

```
listeners                                channel requester (fallback)
    │  ◄── REQ <guid> ... ── one chunk, realm-wide same-faction subscribers
    │                              └ can serve? → freshen, then whisper ACK
    │                                cannot?  → silent
    │  ── ACK <guid> <seenAt> <dirSeenAt> ──► collects offers (cap 8)
    │  ◄── OK <guid> ── best-scoring offer granted: extract, serve direct
    │       other ACKers: silence — pendingServe expires via SERVE_TIMEOUT
    │  ── data envelope ──►
```

The broadcast is spent at most once per request (`channeled` flag): a
channel-granted serve that stalls drops the subject to cooldown. A server
whose grant already failed us is excluded from a rebroadcast. The extra
`dirSeenAt` ACK field is optional on the wire — senders may omit it and
receivers tolerate its absence. Broadcast `REQ`s from
fanout-era builds are still answered with the same freshness and serve
rules (they just hit the per-requester channel throttle harder).

**Requester rules**
- Skip if the subject is already cached-fresh, a request is pending or
  queued, or the subject is on `REQ_COOLDOWN` after a prior attempt.
- Skip while the subject is held-suppressed: `db.seen[guid].holdUntil`
  re-arms to `time() + REQ_HELD_TTL` on every accepted store, and
  while it is in the future *and* the RP AddOn's register still holds the
  profile (`profileMeta` non-nil), local requests do not fire. A register
  purge ends the suppression early.
- The same freshness gate (`Broadcast:profileFresh` = cached-fresh or
  held-suppressed) applies *at selection*, before any pull machinery runs:
  a fresh subject skips unit-ID resolution, REQ scheduling, and the hover
  countdown entirely. An armed countdown cancels mid-hover if the cache
  entry lands through another exchange.
- The hover countdown only *arms* on sustained mouseover (`MOUSEOVER_REQ_DELAY`,
  polled on `MOUSEOVER_CHECK_INTERVAL`, with `MOUSEOVER_GRACE_PERIOD` of
  interruption credit). The tooltip indicator reports request state:
  "Requesting profile in Ns" while the countdown runs, "Please wait... N%"
  while a serve is in flight, "No response. Try again in Ns" after a
  contact-silent failure inside `REQ_COOLDOWN`, and "Go IC to request the
  profile." while the player is OOC.
- Subjects with a native pull path — shared club, BNet friend, or group
  member — are filtered at selection, before the countdown arms or any
  REQ schedules. Guild membership is checked directly on the selected
  unit before the club roster is consulted. The RP AddOn's own query on
  the same mouseover/target already pulls them (TRP3's vernum exchange,
  deliverable over the shared club's cross-faction whisper route or
  Chomp's automatic BNet reroute for friends) — a `REQ` would duplicate
  the native pull, whose landing fills our cache via the received listener
  anyway. The indicator stays silent for them too: no countdown, no Go-IC
  hint.
- Pending subjects queue dedup'd (`REQ_BACKLOG_CAP`=8, oldest dropped on
  overflow) and are re-validated on release — a subject cached or served
  while waiting never sends.
- `contact` state expires after `REQ_CONTACT_TIMEOUT` without an ACK;
  `awaiting-data` ends on stall (`REQ_DATA_STALL`, counted from the grant
  or the server's last chunk, whichever is newer) or on a deadline computed
  from the serve's own chunk `total` once its first chunk lands — fixed
  `REQ_DATA_TIMEOUT` until then. Every outcome frees the pump for
  the next queued subject.
- An `ACK` whose `seenAt` claim sits at or below our freshness floor is
  denied silently — a stale offer cannot win a grant. On the unicast leg
  the sole candidate's ACK opens the data window directly.
- On the channel leg, `ACK`s from any sender collect into a bounded offer
  list (`REQ_CHANNEL_ACK_CAP`=8); the window close grants the best score.
- A slow contact's `ACK` still lands while the request parks in
  `chan-wait` — it is granted there, skipping the broadcast entirely.
- If we hold the subject's profile ourselves, the fallback publishes it
  locally before broadcasting: the honest (possibly stale) originTime is
  a floor the mesh can only beat, and the pull yields content even when
  the mesh misses.
- Data received for a pending subject completes the request, whichever
  participant it came from.
- **Data leg gate.** A data envelope is only honoured when it could be a
  serve we asked for: it must arrive on `WHISPER` or `BNET` (`sendToPeer`
  emits nothing else), its subject must be a guid we requested this session
  (pending or `recentReqs`), and its sender must be a peer that pull
  actually engaged — the REQ'd contact, a sampled mesh member, or an
  `ACK` offerer, the grantee included. The participant set rides the
  request and is kept for the `recentReqs` cooldown so a late serve still
  lands; a BNet identity also records its character name where the account
  resolves, so a serve crossing to the whisper leg still matches. Its
  `addon` must map to a loaded adapter, and
  its asserted `unitID` must agree — case-insensitively — with every claim
  we hold for the subject GUID (cache entry, client player-info, club
  roster, persisted `seen` record, the pending request, and the wire claim
  itself). A conflicting identity is forged: the message is dropped and the
  sender blocklisted. Unsolicited or unverifiable data dies before `peek`,
  so it neither touches the cache nor ends a pending request early.
- Misses get no reply — relay confirmation rides the `HELLO`/`HI` probes
  instead of paying a reply per non-holder.

**Server rules**
- A `REQ` is answered only when we can actually extract the profile: the
  subject resolves to a unitID *and* the RP AddOn's register holds the
  profile (`adapter:canServe` reads the register live — including profiles
  received in earlier sessions; the register is persisted state, unlike
  our cache).
- A servable REQ asks the RP AddOn to **refresh our held copy from the
  author** (`adapter:refreshQuery` — for TRP3, its own vernum and MSP
  queries, the same headless calls `/trp3 open` makes). The query is
  skipped entirely when the held copy is already fresh enough to serve:
  seen within `SERVE_REFRESH_TTL`, or newer than the requester's
  `seenAt` claim by more than `FRESHNESS_SKEW`. On the unicast
  path the `ACK` goes out immediately (it only marks the requester's data
  window); the serve waits for the `OK` grant and, while a freshen is in
  flight, for updated profile data (`REGISTER_DATA_UPDATED`) or
  `REQ_FRESHEN_DELAY`, so the payload carries post-refresh content. On the channel path the whole `ACK`
  decision defers the same way, since the claim it advertises must reflect
  the refreshed copy. Deferred replies are bounded (`REQ_FRESHEN_MAX`=16,
  overflow answers immediately) and are never self-requests — we are the
  authority on ourselves. If the adapter cannot or will not refresh, the
  REQ answers exactly as it would without the feature. An unserved unit
  IS pulled on demand (unicast path): the REQ defers as a fetch, queries
  the author, and serves when data lands or `REQ_FETCH_DELAY`
  lapses. Pull parity with `/trp3 open` — the queries are directed at a
  name-realm string, so any resolved unitID qualifies (`canPull`); the
  throttle and pending caps bound the abuse surface.
- Unicast REQs are throttled per sender (`REQ_SENDER_INTERVAL`).
  Channel REQs — including `m`-flagged REQs that arrive by whisper —
  are throttled per requester at
  `REQ_CHANNEL_SENDER_INTERVAL` — the same pace clients self-rate
  their own broadcasts at — and bounded by the serve cooldown below, since
  a broadcast can reach many holders at once.
- Auto-generated default profiles are never served or stored. TRP3 marks
  them with a trailing `*` on the profileID; holders answer as if the
  subject were a miss, and wire data carrying a `*` profileID is rejected
  on ingest. The refresh query itself is not gated: a held default profile
  still triggers one, so an author's newly-created real profile can be
  discovered and served.
- Subject identity resolves by **consensus**: every claim we hold for the
  guid — our cache's guid→unitID map, the client player-info cache
  (`GetPlayerInfoByGUID`), the club roster, and the requester-asserted
  wire unitID — must agree on one unitID. Any disagreement is a silent
  miss: we never serve on conflicting identities. A guid-only `REQ`
  (older peer, or a requester that could not compute the unitID) resolves
  from local claims alone. `REQ` for our own guid answers directly —
  we are the authority on ourselves.
- Misses stay silent — a reply per non-holder costs more than the
  requester's timeout.
- Every `ACK <guid> <seenAt> <dirSeenAt>` records a
  *pending serve* (`SERVE_PENDING_CAP`, expires at `SERVE_TIMEOUT`).
  `dirSeenAt` is our TRP3 directory last-seen stamp (`profile.time`) for
  the subject — a second freshness signal the requester weighs alongside
  the content claim. `OK` triggers extraction and a direct send; `NOK`
  discards it.
- Channel serves are cooldown-limited and drain-aware: while a granted
  serve's chunks sit in our send queue we ACK no broadcast REQs at all,
  and once a mesh serve's last chunk leaves the queue we stay muted for
  `SERVE_CHANNEL_COOLDOWN_MIN`–`MAX`, scaling linearly with the
  comms channel's `CHANNEL_COUNT_UPDATE` member count up to
  `SERVE_MESH_DENSE`. On a thin mesh availability beats dedup — we
  may be the only holder — while a dense mesh spreads each profile, so
  back-to-back serves are redundant load. Only granted serves count —
  an ungranted ACK never cost real work, and grants already ACKed
  complete their serve without extending the mute. This is a silent
  bow-out, not a message — the requester's own timeout and
  subject-cooldown *are* the backpressure signal, so no wire traffic is
  spent reporting saturation. REQs for our own GUID bypass the cooldown
  (we are the authoritative server for ourselves).
- Served data uses a normal data envelope. Its `originTime` is the holder's
  *claim* for that copy — the persisted record's as-of stamp, or the
  register's own last-seen stamp when it holds content the record does not
  cover — never plain `time()`. Stamping "now" would launder an old copy
  into looking freshly authored; a stale relay must stay stale on the
  wire. Self-serves claim `time()` (we are the author).

### Traffic shape

The serial pipeline exists to bound per-request traffic. Per subject,
before profile data:

- **REQ legs**: 1 whisper to a single contact; +1 channel chunk per joined
  channel (or a `REQ_MESH_SAMPLE_SIZE` whispered sample on the unified
  channel) only on stranger fallback.
- **ACKs**: 1 on the contact leg; ≤`REQ_CHANNEL_ACK_CAP` collected offers
  on fallback.
- **Arbitration**: 1 OK to the best-scoring offer; losers expire silently.
- **TRP3 refreshes at the subject**: ≤1 unicast; on fallback, one per
  holder that ACKs.
- **Data legs**: 1, to the grantee only.

A dead contact costs REQ_CONTACT_TIMEOUT of silence then a single channel
chunk; a contact that ACKs but cannot deliver costs a stall-bounded window
(≤`REQ_DATA_TIMEOUT`), then the channel fallback. The fallback fires at
most once per request and only for strangers, and channel REQs are spaced
by REQ_CHANNEL_INTERVAL — so a crowded scene produces a trickle of
single-chunk broadcasts, not a flood. Repeated cycles repeat the
single-contact pattern — the decks reshuffle rather than fanning out.

### Freshness floor

Every client keeps a persisted per-subject record,
`FactionRPDB.seen[guid] = { at, unitID, pid, cv, addon, holdUntil }`, where
`at` is the highest "as of" claim ever accepted for that subject and
`holdUntil` suppresses local re-requests while the register still holds
the copy (REQ_HELD_TTL, see "Requester rules"). The record
survives relog (the session cache does not), so a stale serve cannot
re-enter after a restart once a fresher copy has landed.

- `at` advances on accepted NEW/UPDATED stores and on same-content
  REFRESHED sightings — never on rejects. Claims are clamped to
  `time() + FRESHNESS_SKEW` so a far-future claim cannot poison the floor.
- When no record exists, the floor seeds from the RP AddOn's own last-seen
  stamp (TRP3 `profile.time`) for the copy we hold.
- Candidates claiming `originTime < floor - FRESHNESS_SKEW` are REJECTED
  whether or not a cache entry exists. `FRESHNESS_SKEW` absorbs
  cross-client clock skew: `time()` is each client's local epoch, not a
  shared clock.
- The record — not the register's `profile.time` — is authoritative once
  present: TRP3 re-stamps `profile.time` on every profile bind, including
  the binds our own injections perform, so the register stamp alone would
  let injected stale data launder itself as fresh.
- Records are reconciled against the RP AddOn's register on the cache
  sweep: a record whose unit no longer holds a profile is dropped (this
  follows the user's manual purges and the AddOn's own auto-purge, both of
  which can bypass observable events), and a record whose register-bound
  profileID has changed re-anchors `at` to the register's stamp — the
  subject switched profiles, so the old lineage's floor is released.
- Records cap at `SEEN_CAP`: overflow evicts the lowest-claim record, on
  the create path and from the sweep when a pass counts the table over cap
  (self-corrects a table persisted past the cap). A pathological flood
  cannot grow the table without bound; normal growth stays bounded by the
  register sweep above. The sweep is not hitch-free: the key snapshot and
  the over-cap trim each run O(n) in one frame, and the create-path cap
  check scans the table per new record while at cap — bounded costs that
  only matter for tables far above the cap.
- Ordering is timestamp-only. A profileID is compared for *equality* (REQ
  suppression, sweep re-anchor), never for freshness: TRP3 mints IDs
  locally with no shared ordering, and a stale copy carrying an unfamiliar
  ID is still stale.

**What changed vs. push-gossip**: there is no relay leg for data at all.
Inbound data is cached and injected into the RP AddOn's register — never
re-sent. Same-faction distribution remains the RP AddOn's own job; FactionRP
only bridges faction boundaries.

## The About exchange

The About pull (a TRP3 profile's long-form biography section, fetched on
demand from the About button) is a second service on the envelope
pipeline: `subject` is the reserved token `_frpabout`, and `data` carries
ordinary `FRP1 <VERB> <args>` control text governed by per-generation
schemas in `Dialects.lua` — the same language as the pull exchange, not
a private side-channel. It is generation 6 onwards: older dialects have
no About verbs, so `parseCtl` rejects them and the envelopes drop
silently. This is the proof that the dialect transports arbitrary
service traffic, not just profiles.

Like profile pulls, an About request only starts while the player is in
character — the button greys out and its tooltip explains the gate while
out of character. The same `/frp iccheck` toggle lifts it.

```
requester                              holder
    │  AQ <id> <unitID> <pid> ────────► (whisper/BNet contact)
    │  ◄── AO <id> <pid> <size> ── encoded length advertised up front
    │  ── AG <id> ──► grants the serve
    │  ◄── AD <id> <encoded {profileID, about}> ── raw arg, chunked
    │  ── AC <id> ──► cancel (also accepted mid-drain)
    │  ◄── AN <id> <reason> ── explicit negative: too-large | missing | busy
```

`AR` is the discovery broadcast on `frpcomms` with the same argument
shape as `AQ`: it asks the mesh who holds a given `unitID`/`pid`, and
holders answer with a whispered `AO`. `AR` leg broadcasts get silence in
reply — an `AN` per broadcast would amplify traffic by mesh size — while
directed one-to-one exchanges (`AQ`, and the post-grant `AD` leg) use
explicit `AN` negatives. `AN busy` is sent when the `AD` leg cannot fit
the send queue: the leg drops whole per the queue-cap rule, but a
1-chunk `AN` still fits in the congestion window that rejected the data,
so the requester fails fast with a distinct reason instead of waiting
out the timeout.

`AD`'s payload arg uses the schema's `raw` field type: the terminal
field captures the remainder verbatim, spaces and binary bytes
included, which is what lets a dialect verb carry an encoded blob. That
field type is the mechanism future consumer-API verbs will use for
arbitrary data.

Contact policy mirrors the pull exchange: a confirmed contact's answer —
including silence — is genuine, so `AN`, timeouts, and load failures end
the request. The `AR` mesh broadcast only fires when no confirmed
contact ever engaged (no route found, or the route died before the
query dispatched). `failedRoute`/`failedName` dedup keeps the failed
contact from re-offering during discovery.

Codec and bounds: the `{profileID, about}` payload encodes via
`Dialect.encodeProfile(data, sendGen(peerGen))` and decodes via
`Dialect.decodeProfile(encoded, msg.protoVer, C.ABOUT_MAX_RAW)` — the
envelope stamp picks the dialect deterministically, no probing. The
server bounds the payload before offering (`ABOUT_MAX_RAW` serialized,
`ABOUT_MAX_ENCODED` on the wire); the `AO` advertisement lets the
requester reject oversized Abouts before granting, and the same number
drives the loading deadline (the pressure-aware local drain estimate, plus
expected chunks at the conservative peer rate, plus `ABOUT_STALL`).
`ABOUT_TIMEOUT` bounds the whole exchange,
`ABOUT_COOLDOWN` rate-limits button presses, and `ABOUT_SOURCE_*` tracks
which peer served the profile so the About pull can prefer them.

Injection guards: the served `about` must validate structurally, the
register's state must not have changed since the request opened
(`expectedState` — a mid-pull native fill rejects the serve outright),
and a serve whose `about.v` is both lower than the held version and
content-free is refused as stale — the only provably-stale shape, since
a reset profile's version can legitimately restart below our cached one
and we keep no wall-clock records to disambiguate. TRP3's
`shouldUpdateInformation` updates on any version *difference* — correct
for its first-party exchange where the subject's version is
authoritative either direction, wrong for third-party serves whose copy
can lag. A refused serve closes quietly as `cached`: the held data is
already the wanted end-state.

**Freshness cache.** A successful pull caches `(unitID, profileID)`
metadata — it is a freshness gate, not a payload store. Repeat requests
inside the TTL report `cooldown`/`cached` with a countdown instead of
re-pulling, the About-side equivalent of the profile cache's TTL gate.
The TTL scales linearly with the advertised `encodedLen`: tiny Abouts get
`ABOUT_CACHE_TTL_MIN` (120s) since their edits are visible and dramatic,
max-size Abouts get `ABOUT_CACHE_TTL_MAX` (900s) since they cost the most
shared-queue bandwidth and change slowly. Entries cap at
`ABOUT_CACHE_CAP` with oldest-first eviction and are session-only.

**Compatibility note.** The exchange never shipped, so there is no
released fleet to interoperate with; proto-5 About builds on dev
branches simply cannot parse these verbs and drop the envelopes.
Cross-version proto-6 builds degrade the same way: an old build without
the About service ignores `_frpabout` subjects entirely, and a new build
receiving retired `A2|` text fails `parseCtl` on the unknown proto tag.
Both directions end in timeout, never error.
