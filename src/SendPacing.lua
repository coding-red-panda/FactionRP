-- SendPacing.lua
--
-- Read-only ChatThrottleLib pressure probe, adaptive send pacing policy,
-- wire-completion tracking, and the bounded slowdown incident log.

local _, ns = ...
local C = ns.Const

local SendPacing = ns.Class("SendPacing")
ns.SendPacing = SendPacing

local GetTime = GetTime
local time = time
local floor = math.floor
local min = math.min
local max = math.max
local pairs = pairs
local type = type
local tonumber = tonumber
local wipe = wipe
local date = date
local format = string.format
local concat = table.concat
local SEND_SUCCESS = Enum.SendAddonMessageResult.Success
local OWN_PREFIX = C.MSG_PREFIX
local OWN_LEGACY_PREFIX = C.LEGACY_MSG_PREFIX

local function clamp01(v)
	if v < 0 then
		return 0
	end
	if v > 1 then
		return 1
	end
	return v
end

local function fmtBytes(n)
	if n >= 1024 then
		return format("%.1fKB", n / 1024)
	end
	return format("%dB", n or 0)
end

local RESULT_NAMES = {
	[0] = "Success",
	[1] = "InvalidPrefix",
	[2] = "InvalidMessage",
	[3] = "AddonMessageThrottle",
	[4] = "InvalidChatType",
	[5] = "NotInGroup",
	[6] = "TargetRequired",
	[7] = "InvalidChannel",
	[8] = "ChannelThrottle",
	[9] = "GeneralError",
	[10] = "NotInGuild",
	[11] = "AddOnMessageLockdown",
	[12] = "TargetOffline",
}

local function resultName(result)
	return RESULT_NAMES[result] or "unknown"
end

local function resetSample(s)
	s.queuedMsgs = 0
	s.queuedBytes = 0
	s.ownMsgs = 0
	s.ownBytes = 0
	s.externalMsgs = 0
	s.externalBytes = 0
	s.blockedPipes = 0
	s.ownBlocked = 0
	s.externalCtlBps = 0
	s.bypassBps = 0
	s.cause = "unknown"
	s.externalEvidence = false
	s.holdEvidence = false
end

--- Count pipes in a CTL blocked ring, split out FRP-owned pipes.
local function scanBlocked(ring)
	local pipe = ring and ring.pos
	local count, own = 0, 0
	if not pipe then
		return count, own
	end
	local first = pipe
	repeat
		count = count + 1
		local name = pipe.name
		if name == OWN_PREFIX or name == OWN_LEGACY_PREFIX then
			own = own + 1
		end
		pipe = pipe.next
	until not pipe or pipe == first or count >= 1024
	return count, own
end

--- Sum message sizes in one pipe, estimating once the scan budget runs out.
local function pipeBytes(pipe, count, scanBudget, overhead)
	local maxSize = 255 + overhead
	if scanBudget <= 0 then
		return count * maxSize, 0
	end
	local scanned = min(count, scanBudget)
	local bytes = (count - scanned) * maxSize
	for i = 1, scanned do
		local msg = pipe[i]
		bytes = bytes + (type(msg) == "table" and tonumber(msg.nSize) or maxSize)
	end
	return bytes, scanned
end

function SendPacing:init()
	self.sample = { at = 0, cps = 800 }
	resetSample(self.sample)
	self.sampleAt = 0
	self.pressure = 0
	self.pressureAt = GetTime()
	self.state = "CLEAR"
	self.holdUntil = 0
	self.refill = C.SEND_BUCKET_REFILL
	self.cap = C.SEND_BUCKET_CAP
	self.queueDepth = 0
	self.ctlSeq = 0
	self.ctlInFlight = {}
	self.ctlOutstanding = 0
	self.ctlOutstandingBytes = 0
	self.ctlWireBytesTotal = 0
	self.ctlOverhead = 40
	self.sentRateEwma = 0
	self.bypassRateEwma = 0
	self.latencyEwma = 0
	self.trackAcquire, self.trackRelease = ns.Util.newPool(C.POOL_SEND_DESC)
	self.slow = { cap = C.CTL_SLOWLOG_CAP, n = 0, i = 0 }
	self.logSeq = 0
	self.lastLogAt = {}
	self.lastBlockedPipes = 0
	self.observerDegraded = false
	self:computePolicy()
end

--- Pressure contribution from measured handoff-to-wire latency alone.
function SendPacing:latencyPressure(now)
	local latency = self.latencyEwma
	if now and self.lastCtlDoneAt then
		local age = max(0, now - self.lastCtlDoneAt - C.CTL_HOLD_MAX)
		latency = latency * clamp01(1 - age / C.CTL_RECOVERY_SECONDS)
	end
	return clamp01((latency - 0.5) / 2) * 0.8
end

--- Pressure contribution from callback latency and outstanding self traffic.
function SendPacing:completionPressure(cps, now)
	local outstanding = clamp01((self.ctlOutstandingBytes / max(cps or 800, 1))
		/ (C.CTL_BUSY_SECONDS * 2)) * 0.6
	return max(self:latencyPressure(now), outstanding)
end

--- Smooth a raw pressure sample upward quickly and downward over seconds.
function SendPacing:applyPressure(raw, now)
	local dt = max(0, now - self.pressureAt)
	if raw > self.pressure then
		self.pressure = self.pressure + (raw - self.pressure) * 0.65
	else
		self.pressure = max(raw, self.pressure - dt / C.CTL_RECOVERY_SECONDS)
	end
	self.pressureAt = now
end

--- Sample CTL queue internals without mutating or invoking the library.
function SendPacing:sampleCtl(now)
	self.sampleAt = now
	local s = self.sample
	resetSample(s)
	s.at = now

	local ctl = ChatThrottleLib
	local prios = type(ctl) == "table" and ctl.Prio or nil
	local bulk = type(prios) == "table" and prios.BULK or nil
	if type(bulk) ~= "table" or type(bulk.ByName) ~= "table"
		or type(bulk.Blocked) ~= "table"
	then
		if not self.observerDegraded then
			self.observerDegraded = true
			local e = self:logIncident("observer-degraded", nil, now)
			if e then
				e.cause = "layout"
			end
		end
		self:applyPressure(self:completionPressure(s.cps, now), now)
		return
	end

	s.cps = tonumber(ctl.MAX_CPS) or 800
	local overhead = tonumber(ctl.MSG_OVERHEAD) or 40
	self.ctlOverhead = overhead
	local scanBudget = C.CTL_SCAN_MESSAGE_CAP
	local totalSent = 0

	for prioName, prio in pairs(prios) do
		if type(prio) == "table" then
			if type(prio.nTotalSent) == "number" then
				totalSent = totalSent + prio.nTotalSent
			end
			local blocked, ownBlocked = scanBlocked(prio.Blocked)
			s.blockedPipes = s.blockedPipes + blocked
			s.ownBlocked = s.ownBlocked + ownBlocked

			local byName = prio.ByName
			if type(byName) == "table" then
				for name, pipe in pairs(byName) do
					local count = #pipe
					if count > 0 then
						local bytes, used = pipeBytes(pipe, count, scanBudget, overhead)
						scanBudget = scanBudget - used
						s.queuedMsgs = s.queuedMsgs + count
						s.queuedBytes = s.queuedBytes + bytes
						if name == OWN_PREFIX or name == OWN_LEGACY_PREFIX then
							s.ownMsgs = s.ownMsgs + count
							s.ownBytes = s.ownBytes + bytes
						else
							s.externalMsgs = s.externalMsgs + count
							s.externalBytes = s.externalBytes + bytes
						end
					end
				end
			end
		end
	end

	local bypass = tonumber(ctl.nBypass) or 0
	if self.prevSampleAt and now > self.prevSampleAt then
		local dt = now - self.prevSampleAt
		local ctlBps = max(0, (totalSent - self.prevSent) / dt)
		local ownBps = max(0, (self.ctlWireBytesTotal - self.prevOwnSent) / dt)
		local sentBps = max(0, ctlBps - ownBps)
		local bypassBps = max(0, (bypass - self.prevBypass) / dt)
		local alpha = min(1, dt / C.CTL_RATE_WINDOW)
		self.sentRateEwma = self.sentRateEwma
			+ (sentBps - self.sentRateEwma) * alpha
		self.bypassRateEwma = self.bypassRateEwma
			+ (bypassBps - self.bypassRateEwma) * alpha
	end
	s.externalCtlBps = self.sentRateEwma
	s.bypassBps = self.bypassRateEwma
	self.prevSampleAt = now
	self.prevSent = totalSent
	self.prevOwnSent = self.ctlWireBytesTotal
	self.prevBypass = bypass

	local cps = max(s.cps, 1)
	local external = clamp01((s.externalBytes / cps) / C.CTL_BUSY_SECONDS)
	local total = clamp01((s.queuedBytes / cps) / (C.CTL_BUSY_SECONDS * 1.5)) * 0.55
	local throughput = clamp01((((s.externalCtlBps + s.bypassBps) / cps) - 0.65) / 0.35) * 0.8
	local blockedPressure = s.blockedPipes > 0 and 1 or 0
	local raw = max(external, total, throughput, blockedPressure,
		self:completionPressure(cps, now))

	local externalRate = s.externalCtlBps + s.bypassBps
	local externalEvidence = s.blockedPipes > s.ownBlocked
		or s.externalBytes > 0 or externalRate > cps * 0.35
	s.externalEvidence = externalEvidence
	local selfEvidence = s.ownBytes > 0 or s.ownBlocked > 0
	if externalEvidence and selfEvidence then
		s.cause = "mixed"
	elseif externalEvidence then
		s.cause = "external"
	elseif selfEvidence then
		s.cause = "self"
	end
	s.holdEvidence = s.blockedPipes > 0 or externalEvidence

	self:applyPressure(raw, now)

	if s.blockedPipes > 0 and self.lastBlockedPipes == 0 then
		self:logIncident("ctl-throttle", 5, now)
	end
	self.lastBlockedPipes = s.blockedPipes
end

--- Calculate the pressure-scaled token bucket policy.
function SendPacing:computePolicy()
	local pressure = clamp01(self.pressure)
	local baseUsable = C.SEND_BUCKET_CAP - C.SEND_BUCKET_RESERVE
	local usable = 1 + floor((baseUsable - 1) * (1 - pressure) + 0.5)
	usable = min(baseUsable, max(1, usable))
	self.refill = max(C.SEND_BUCKET_MIN_REFILL,
		C.SEND_BUCKET_REFILL * (1 - 0.5 * pressure))
	self.cap = C.SEND_BUCKET_RESERVE + usable
end

--- Reuse one table per incident slot and store only structured fields.
function SendPacing:pushLog(kind, now)
	local r = self.slow
	local cap = r.cap
	local i = r.i + 1
	if i > cap then
		i = 1
	end
	r.i = i
	if r.n < cap then
		r.n = r.n + 1
	end
	local e = r[i]
	if not e then
		e = {}
		r[i] = e
	end
	wipe(e)
	self.logSeq = self.logSeq + 1

	local s = self.sample
	e.id = self.logSeq
	e.at = now
	e.wall = time()
	e.kind = kind
	e.state = self.state
	e.cause = s.cause
	e.pressure = self.pressure
	e.refill = self.refill
	e.cap = self.cap
	e.queueDepth = self.queueDepth
	e.ctlMsgs = s.queuedMsgs
	e.ctlBytes = s.queuedBytes
	e.ownBytes = s.ownBytes
	e.externalBytes = s.externalBytes
	e.blockedPipes = s.blockedPipes
	e.ctlOutstanding = self.ctlOutstanding
	e.ctlOutstandingBytes = self.ctlOutstandingBytes
	e.latencyMs = self.latencyEwma * 1000
	return e
end

--- Append an incident, optionally suppressing repeats inside `dedupe` seconds.
function SendPacing:logIncident(kind, dedupe, now)
	now = now or GetTime()
	if dedupe then
		local last = self.lastLogAt[kind]
		if last and now - last < dedupe then
			return nil
		end
		self.lastLogAt[kind] = now
	end
	return self:pushLog(kind, now)
end

--- Advance the hold/polite/recover state machine.
function SendPacing:updateState(now)
	local pressure = self.pressure
	local holdEvidence = self.sample.holdEvidence

	if self.state == "CLEAR" then
		if pressure >= C.CTL_PRESSURE_BUSY and holdEvidence then
			self.state = "HOLD"
			self.holdUntil = now + C.CTL_HOLD_MAX
			self:logIncident("pressure-hold", nil, now)
		end
	elseif self.state == "HOLD" then
		if pressure <= C.CTL_PRESSURE_CLEAR then
			self.state = "RECOVER"
			self:logIncident("pressure-recover", nil, now)
		elseif now >= self.holdUntil then
			self.state = "POLITE"
			self:logIncident("pressure-floor", nil, now)
		end
	elseif self.state == "POLITE" then
		if pressure <= C.CTL_PRESSURE_CLEAR then
			self.state = "RECOVER"
			self:logIncident("pressure-recover", nil, now)
		end
	elseif self.state == "RECOVER" then
		if pressure >= C.CTL_PRESSURE_BUSY and holdEvidence then
			self.state = "HOLD"
			self.holdUntil = now + C.CTL_HOLD_MAX
			self:logIncident("pressure-hold", nil, now)
		elseif pressure <= C.CTL_PRESSURE_IDLE then
			self.state = "CLEAR"
			self:logIncident("pressure-clear", nil, now)
		end
	end
end

--- One policy update per flush tick. Returns mayRelease, refill, cap.
function SendPacing:update(now, queueDepth, oldestDwell)
	self.queueDepth = queueDepth or 0
	if now - self.sampleAt >= C.CTL_SAMPLE_INTERVAL then
		self:sampleCtl(now)
	end
	self:computePolicy()
	self:updateState(now)

	local scaling = self.pressure >= C.CTL_PRESSURE_SCALE
		and self.pressure < C.CTL_PRESSURE_BUSY
		and self.sample.externalEvidence
	if scaling and not self.scaleActive then
		self.scaleActive = true
		self:logIncident("pressure-scale", 5, now)
	elseif self.scaleActive and not scaling then
		self.scaleActive = false
		if self.pressure <= C.CTL_PRESSURE_CLEAR then
			self:logIncident("pressure-ease", 5, now)
		end
	end

	if self.queueDepth >= C.CTL_BACKLOG_DEPTH
		and (oldestDwell or 0) >= C.CTL_BACKLOG_DWELL
	then
		local e = self:logIncident("queue-backlog", 5, now)
		if e then
			e.dwell = oldestDwell
		end
	end

	return self.state ~= "HOLD", self.refill, self.cap
end

--- Current pressure-aware refill and cap without advancing the sampler.
function SendPacing:currentPolicy()
	return self.refill, self.cap
end

--- Extra transport delay expected inside CTL, capped for deadline estimates.
function SendPacing:delayMargin()
	local margin = 0
	if self.state == "HOLD" then
		margin = max(0, self.holdUntil - GetTime())
	end
	local cps = self.sample.cps
	if cps and cps > 0 then
		margin = margin + min(C.CTL_WIRE_GRACE, self.sample.queuedBytes / cps)
	end
	return margin
end

--- Track one handoff until CTL reports the message reached the client API.
function SendPacing:trackHandoff(text, desc)
	local seq = self.ctlSeq + 1
	self.ctlSeq = seq
	local rec = self.trackAcquire()
	rec.at = GetTime()
	rec.bytes = #text
	rec.wireBytes = rec.bytes + self.ctlOverhead
	rec.medium = desc.kind
	rec.target = desc.target
	rec.request = desc.contactRequest
	rec.contactLast = desc.contactLast
	rec.aboutFrame = desc.aboutFrame
	self.ctlInFlight[seq] = rec
	self.ctlOutstanding = self.ctlOutstanding + 1
	self.ctlOutstandingBytes = self.ctlOutstandingBytes + rec.wireBytes
	return seq
end

--- Drop a tracking record after Chomp rejects a send before enqueueing it.
function SendPacing:untrack(seq)
	local rec = self.ctlInFlight[seq]
	if not rec then
		return
	end
	self.ctlInFlight[seq] = nil
	self.ctlOutstanding = max(0, self.ctlOutstanding - 1)
	self.ctlOutstandingBytes = max(0, self.ctlOutstandingBytes - rec.wireBytes)
	wipe(rec)
	self.trackRelease(rec)
end

--- CTL completion callback. `seq` is the callback argument.
function SendPacing:onCtlDone(seq, didSend, result)
	local rec = self.ctlInFlight[seq]
	if not rec then
		return
	end
	self.ctlInFlight[seq] = nil
	self.ctlOutstanding = max(0, self.ctlOutstanding - 1)
	self.ctlOutstandingBytes = max(0, self.ctlOutstandingBytes - rec.wireBytes)

	local now = GetTime()
	self.lastCtlDoneAt = now
	local latency = max(0, now - rec.at)
	if self.latencyEwma == 0 then
		self.latencyEwma = latency
	else
		self.latencyEwma = self.latencyEwma + (latency - self.latencyEwma) * 0.5
	end

	if rec.contactLast and rec.request and rec.request.state == "contact" then
		rec.request.wireAt = now
		rec.request.sentAt = now
		rec.request.at = now
	end
	if rec.aboutFrame then
		rec.aboutFrame.wireAt = now
	end
	if didSend then
		self.ctlWireBytesTotal = self.ctlWireBytesTotal + rec.wireBytes
	end

	if didSend == false or (result and result ~= SEND_SUCCESS) then
		local e = self:logIncident("send-result", 2, now)
		if e then
			e.result = result
			e.medium = rec.medium
			e.target = rec.target
			e.bytes = rec.bytes
			e.latencyMs = latency * 1000
		end
	end

	wipe(rec)
	self.trackRelease(rec)
end

--- Record a whole-leg queue drop.
function SendPacing:noteQueueDrop(chunks, depth)
	self.queueDepth = depth or self.queueDepth
	local e = self:logIncident("queue-drop")
	if e then
		e.droppedChunks = chunks
	end
end

--- Compact live state for stats and the debug UI.
function SendPacing:statusLine()
	local s = self.sample
	return format(
		"pacing %s | pressure %.2f | refill %.2f/s cap %d | ctl %d/%s own %s ext %s blocked %d | wire %d/%s out lat %.2fs%s",
		self.state, self.pressure, self.refill, self.cap,
		s.queuedMsgs, fmtBytes(s.queuedBytes), fmtBytes(s.ownBytes),
		fmtBytes(s.externalBytes), s.blockedPipes,
		self.ctlOutstanding, fmtBytes(self.ctlOutstandingBytes), self.latencyEwma,
		self.observerDegraded and " | observer degraded" or "")
end

--- Format one incident. Display path only. Recording stores raw fields.
function SendPacing:formatEntry(e)
	local line = format(
		"%s %-16s state=%s cause=%s p=%.2f q=%d ctl=%d/%s own=%s ext=%s blocked=%d out=%d lat=%.0fms refill=%.2f cap=%d",
		date("%H:%M:%S", e.wall or 0), e.kind or "?", e.state or "?",
		e.cause or "?", e.pressure or 0, e.queueDepth or 0,
		e.ctlMsgs or 0, fmtBytes(e.ctlBytes or 0), fmtBytes(e.ownBytes or 0),
		fmtBytes(e.externalBytes or 0), e.blockedPipes or 0,
		e.ctlOutstanding or 0, e.latencyMs or 0, e.refill or 0, e.cap or 0)
	if e.kind == "send-result" then
		local target = e.target ~= nil and (" " .. tostring(e.target)) or ""
		line = line .. format(" | %s%s %s %s", e.medium or "?",
			target, resultName(e.result), fmtBytes(e.bytes or 0))
	elseif e.kind == "queue-drop" then
		line = line .. format(" | dropped %d chunks", e.droppedChunks or 0)
	elseif e.kind == "queue-backlog" and e.dwell then
		line = line .. format(" | dwell %.1fs", e.dwell)
	end
	return line
end

--- Newest-first formatted incidents, cached by ring generation for the UI.
function SendPacing:slowLogText(maxEntries)
	local r = self.slow
	if r.n == 0 then
		return "(no pacing incidents)"
	end
	maxEntries = min(maxEntries or 30, r.n)
	if self._slowTextSeq == self.logSeq and self._slowTextN == maxEntries then
		return self._slowText
	end
	local lines = {}
	for k = 0, maxEntries - 1 do
		local idx = ((r.i - 1 - k) % r.cap) + 1
		local e = r[idx]
		if e then
			lines[#lines + 1] = self:formatEntry(e)
		end
	end
	self._slowText = concat(lines, "\n")
	self._slowTextSeq = self.logSeq
	self._slowTextN = maxEntries
	return self._slowText
end

local pacing = SendPacing:new()

function pacing.ctlCallback(seq, didSend, result)
	pacing:onCtlDone(seq, didSend, result)
end

ns.sendPacing = pacing
