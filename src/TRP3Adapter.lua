-- TRP3Adapter.lua
--
-- Concrete ProfileAdapter for Total RP 3; all TRP3-specific knowledge lives
-- here. TRP3 may load after us, so TRP3_API is resolved lazily at call time.
--
-- v1 replicates three profile sections: characteristics, character and misc.
-- The "about" section is intentionally excluded (see README "Additional Plans").
--
-- The adapter-private `data` payload we produce/consume looks like:
--   { profileID = "abc123", sections = { characteristics = {...}, character = {...}, misc = {...} }, clientInfo = {...} } <--- //edit: new field
-- profileID is required by TRP3's register on injection (saveCurrentProfileID).

local _, ns = ...
local C = ns.Const

local TRP3Adapter = ns.Class("TRP3Adapter", ns.ProfileAdapter)

function TRP3Adapter:init()
	ns.ProfileAdapter.init(self, C.SOURCE.TRP3)
	self.refreshQueries = {}
	self.sandbox = nil
end

--- True only when TRP3 is loaded and every API we depend on is present.
function TRP3Adapter:isAvailable()
	local api = TRP3_API
	if not api or not api.register or not api.profile or not api.dashboard then
		return false
	end
	local reg = api.register
	return reg.getUnitIDProfile ~= nil
		and reg.getUnitIDProfileID ~= nil
		and reg.isUnitIDKnown ~= nil
		and reg.hasProfile ~= nil
		and reg.profileExists ~= nil
		and reg.saveInformation ~= nil
		and reg.saveCurrentProfileID ~= nil
		and reg.addCharacter ~= nil
		and reg.registerInfoTypes ~= nil
-- //edit only be ready when all trp3 functions are ready
		and type(reg.saveClientInformation) == "function"
		and type(reg.getUnitIDCharacter) == "function"
		and type(api.utils) == "table"
		and type(api.utils.str) == "table"
		and type(api.utils.str.sanitizeVersion) == "function"
		and type(api.utils.str.getUnitID) == "function"
		and type(api.globals) == "table"
		and api.profile.isDefaultProfile ~= nil
end

--- Use TRP3's own unit-id helper so our keys match its register exactly.
function TRP3Adapter:getUnitID(unit)
	if self:isAvailable() and TRP3_API.utils and TRP3_API.utils.str then
		return TRP3_API.utils.str.getUnitID(unit)
	end
	return ns.Util.getUnitID(unit)
end

--- TRP3 keys the local player by its own globals.player_id; use it so the
--- self-extraction branch and update events line up exactly.
function TRP3Adapter:getPlayerUnitID()
	if self:isAvailable() and TRP3_API.globals then
		return TRP3_API.globals.player_id
	end
	return ns.ProfileAdapter.getPlayerUnitID(self)
end

--- //edit: check if we are set IC in TRP3, returns a bool or nil
function TRP3Adapter:isPlayerIC()
	if not ns.Util.fieldsUsable(AddOn_TotalRP3, "Player") then
		return nil
	end

	local playerAPI = AddOn_TotalRP3.Player
	if not ns.Util.fieldsUsable(playerAPI, "GetCurrentUser")
		or type(playerAPI.GetCurrentUser) ~= "function" then
		return nil
	end

	local ok, player = pcall(playerAPI.GetCurrentUser)
	if not ok or not ns.Util.fieldsUsable(player, "IsInCharacter")
		or type(player.IsInCharacter) ~= "function" then
		return nil
	end

	local statusOK, isIC = pcall(player.IsInCharacter, player)
	if not statusOK or not ns.Util.canWeUse(isIC) or type(isIC) ~= "boolean" then
		return nil
	end

	return isIC
end

function TRP3Adapter:isPlayerOOC()
	local isIC = self:isPlayerIC()
	if isIC == nil then
		return nil
	end

	return not isIC
end

-- Build the opaque content-version from the sections' per-section counters;
-- missing sections contribute 0. MSP-sourced profiles lack .v counters, so
-- profile.mspver CRC versions fold in as a sorted suffix.
local mspFields = {} -- scratch: refilled per buildContentVersion call

local function buildContentVersion(sections, mspver, clientInfo)
	local function v(section)
		return (section and section.v) or 0
	end
	local version = string.format(
		"%s:%s:%s",
		v(sections.characteristics),
		v(sections.character),
		v(sections.misc)
	)
	if mspver then
		local n = 0
		for field, ver in pairs(mspver) do
			n = n + 1
			mspFields[n] = tostring(field) .. "=" .. tostring(ver)
		end
		for i = #mspFields, n + 1, -1 do
			mspFields[i] = nil
		end
		if n > 0 then
			table.sort(mspFields)
			version = version .. "|msp:" .. table.concat(mspFields, ",")
		end
	end

	if clientInfo then

		local function part(value)

			return (tostring(value == nil and "" or value):gsub("[|:]", "_"))
		end

		version = version .. "|ci:" .. table.concat({
			part(clientInfo.client), 
			part(clientInfo.clientVersion),
			part(clientInfo.msp), 
			part(clientInfo.extended),
			part(clientInfo.extendedVersion), 
			part(clientInfo.isTrial),
			part(clientInfo.roleplayExperience), 
			part(clientInfo.classID),
		}, ":")
	end

	return version

end



--- Gather the three sections for the LOCAL player via TRP3's exchange getters.
local function getLocalSections()
	local reg = TRP3_API.register
	return {
		characteristics = reg.player.getCharacteristicsExchangeData(),
		character = TRP3_API.dashboard.getCharacterExchangeData(),
		misc = reg.player.getMiscExchangeData(),
	}
end

-- Register sandbox ------------------------------------------------------------
--
-- Self-tests open a sandbox on the target unit (openSandbox): the adapter
-- deep-copies the character entry and bound profile, and these shims read
-- and write the copies so the real pipeline runs with no TRP3 writes. Any
-- other unit falls through to the live register.

local function sandboxFor(self, unitID)
	local sb = self.sandbox
	return sb and sb.unitID == unitID and sb or nil
end

local function charKnown(self, unitID)
	if sandboxFor(self, unitID) then
		return true
	end
	return TRP3_API.register.isUnitIDKnown(unitID)
end

local function charAdd(self, unitID)
	if sandboxFor(self, unitID) then
		return
	end
	return TRP3_API.register.addCharacter(unitID)
end

local function charOf(self, unitID)
	local sb = sandboxFor(self, unitID)
	if sb then
		return sb.character
	end
	return TRP3_API.register.getUnitIDCharacter(unitID)
end

local function profileIDOf(self, unitID)
	local sb = sandboxFor(self, unitID)
	if sb then
		return sb.character.profileID
	end
	return TRP3_API.register.getUnitIDProfileID(unitID)
end

local function hasProfileFor(self, unitID)
	local sb = sandboxFor(self, unitID)
	if sb then
		return sb.character.profileID
	end
	return TRP3_API.register.hasProfile(unitID)
end

local function profileExistsFor(self, unitID)
	local sb = sandboxFor(self, unitID)
	if sb then
		return sb.character.profileID ~= nil and sb.profile ~= nil
	end
	return TRP3_API.register.profileExists(unitID)
end

local function profileOf(self, unitID)
	local sb = sandboxFor(self, unitID)
	if sb then
		return sb.profile, sb.character.profileID
	end
	return TRP3_API.register.getUnitIDProfile(unitID)
end

local function saveProfileIDFor(self, unitID, profileID)
	local sb = sandboxFor(self, unitID)
	if sb then
		if sb.character.profileID ~= profileID then
			-- Rebinding a different profile starts it empty.
			sb.character.profileID, sb.profile = profileID, {}
		end
		return
	end
	return TRP3_API.register.saveCurrentProfileID(unitID, profileID)
end

local function saveClientFor(self, unitID, client, clientVersion, msp,
	extended, isTrial, extendedVersion, rpExperience, classID)
	local sb = sandboxFor(self, unitID)
	if sb then
		local c = sb.character
		c.client, c.clientVersion, c.msp = client, clientVersion, msp
		c.extended, c.isTrial = extended, isTrial
		c.extendedVersion, c.roleplayExperience = extendedVersion, rpExperience
		c.classID = classID
		return
	end
	return TRP3_API.register.saveClientInformation(unitID, client,
		clientVersion, msp, extended, isTrial, extendedVersion,
		rpExperience, classID)
end

local function shouldUpdateInfo(self, unitID, infoType, version)
	local sb = sandboxFor(self, unitID)
	if sb then
		local section = sb.profile[infoType]
		return not section or not section.v or section.v ~= version
	end
	return TRP3_API.register.shouldUpdateInformation(unitID, infoType, version)
end

local function saveInfoFor(self, unitID, infoType, data)
	local sb = sandboxFor(self, unitID)
	if sb then
		sb.profile[infoType] = CopyTable(data)
		return
	end
	return TRP3_API.register.saveInformation(unitID, infoType, data)
end

--- Deep-copy the unit's character entry and bound profile so a self-test
--- runs the real read/write pipeline with zero TRP3 writes.
function TRP3Adapter:openSandbox(unitID)
	if not self:isAvailable() then
		return false, "unavailable"
	end
	if self.sandbox then
		return false, "busy"
	end
	local reg = TRP3_API.register
	local ok, character, profile = pcall(function()
		return reg.getUnitIDCharacter(unitID), reg.getUnitIDProfile(unitID)
	end)
	if not (ok and type(character) == "table" and type(profile) == "table") then
		return false, "unavailable"
	end
	self.sandbox = { unitID = unitID,
		character = CopyTable(character), profile = CopyTable(profile) }
	return true
end

--- Drop the sandboxed copies; reads and writes hit the live register again.
function TRP3Adapter:closeSandbox()
	self.sandbox = nil
end

--- The unit's profile table: the sandboxed copy during a self-test, else
--- the register's live table. For Debug's pre-flight checks.
function TRP3Adapter:profileFor(unitID)
	if not self:isAvailable() then
		return nil
	end
	local ok, profile = pcall(profileOf, self, unitID)
	return ok and profile or nil
end

--- Gather the three sections for a known unit plus the profile's mspver
--- table (nil for non-MSP profiles) for the content version.
local function getRegisteredSections(self, unitID)
	local profile = profileOf(self, unitID)
	if not profile then
		return nil
	end
	return {
		characteristics = profile.characteristics,
		character = profile.character,
		misc = profile.misc,
	}, profile.mspver
end

-- //edit: TotalRP3 turns unknown versions into "0", we don't need to relay those

local function validateTRPVersion(value)
    if type(value) ~= "string" or value == "" then
        return nil
    end

    local version = TRP3_API.utils.str.sanitizeVersion(value)

    if type(version) ~= "string" or version == "" then
        return nil
    end

    local numericPart = version:match("^v?([%d%.]+)")

    if numericPart and numericPart:match("^[0%.]+$") then
        return nil
    end

    return version
end

local function getClientInfo(self, unitID)

	local reg = TRP3_API.register
	local g = TRP3_API.globals
	local info

	if g and unitID == g.player_id then

		local extended = tonumber(g.extended_version) or 0
		local playerAPI = AddOn_TotalRP3 and AddOn_TotalRP3.Player
		local me = playerAPI and playerAPI.GetCurrentUser and playerAPI.GetCurrentUser()
		info = {
			client = extended > 0 and g.addon_name_extended or g.addon_name,
			clientVersion = validateTRPVersion(g.version_display),
			msp = false,
			extended = extended,
			isTrial = g.is_trial_account,
			extendedVersion = extended > 0 and validateTRPVersion(g.extended_display_version) or nil,
			roleplayExperience = me and me.GetRoleplayExperience and me:GetRoleplayExperience(),
			classID = g.player_class_index,
		}

	elseif reg.getUnitIDCharacter and charKnown(self, unitID) then

		local c = charOf(self, unitID)
		info = {
			client = c.client,
			clientVersion = validateTRPVersion(c.clientVersion),
			msp = c.msp,
			extended = c.extended,
			isTrial = c.isTrial,
			extendedVersion = (tonumber(c.extended) or 0) > 0 and validateTRPVersion(c.extendedVersion) or nil,
			roleplayExperience = c.roleplayExperience,
			classID = c.classID,
		}
	end

	if not info or type(info.client) ~= "string" or info.client == ""
		or not info.clientVersion then
		return nil
	end

	-- //edit: TRP3 uses "casual" as fallback if there is no roleplay experience
	if info.roleplayExperience == nil then
		local enums = AddOn_TotalRP3 and AddOn_TotalRP3.Enums
		local values = enums and enums.ROLEPLAY_EXPERIENCE
		info.roleplayExperience = values and values.CASUAL
	end
	return info
end

--- Extract a profile for `unitID` from TRP3's own data, deep-copying so we
--- never alias (and later serialize) TRP3's live tables.
--- @return table|nil A profile object, or nil if TRP3 has no data for the unit.
function TRP3Adapter:extract(unitID)
	if ns.Util.isPaused() then
		return nil
	end

	if not self:isAvailable() then
		return nil
	end
	local reg = TRP3_API.register

	local profileID, rawSections, mspver
	if unitID == TRP3_API.globals.player_id then
		-- Ourselves: pull from the player profile getters.
		profileID = TRP3_API.profile.getPlayerCurrentProfileID()
		rawSections = getLocalSections()
	else
		-- Someone else: only possible if TRP3 already exchanged with them.
		if not charKnown(self, unitID) or not hasProfileFor(self, unitID) then
			return nil
		end
		profileID = profileIDOf(self, unitID)
		rawSections, mspver = getRegisteredSections(self, unitID)
	end

	-- No profile id means the receiver cannot inject it; not shareable.
	if not profileID or not rawSections then
		return nil
	end

	-- Deep-copy only the sections that exist.
	local sections = {}
	for key, section in pairs(rawSections) do
		sections[key] = CopyTable(section)
	end

	local clientInfo = getClientInfo(self, unitID)

	return {
		addon = self.name,
		contentVersion = buildContentVersion(sections, mspver, clientInfo),

		data = { 
		profileID = profileID, 
		sections = sections, 
		clientInfo = clientInfo 
		},
	}
end

local function aboutValueIsSafe(value, depth, state)
	if not ns.Util.canWeUse(value) then
		return false, "invalid-about"
	end

	state.nodes = state.nodes + 1
	if state.nodes > 2048 then
		return false, "about-too-large"
	end

	local valueType = type(value)
	if valueType == "string" then
		state.bytes = state.bytes + #value
		if state.bytes > C.ABOUT_MAX_RAW then
			return false, "about-too-large"
		end
	elseif valueType == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			return false, "invalid-about"
		end
	elseif valueType == "table" then
		if depth > 12 then
			return false, "about-too-large"
		end
		if state.active[value] or getmetatable(value) ~= nil then
			return false, "invalid-about"
		end

		state.active[value] = true
		for key, item in pairs(value) do
			if type(key) ~= "string" and type(key) ~= "number" then
				return false, "invalid-about"
			end

			local ok, reason = aboutValueIsSafe(key, depth, state)
			if not ok then
				return false, reason
			end
			ok, reason = aboutValueIsSafe(item, depth + 1, state)
			if not ok then
				return false, reason
			end
		end
		state.active[value] = nil
	elseif valueType ~= "boolean" then
		return false, "invalid-about"
	end

	return true
end

local function aboutMediaIsSafe(value)
	return value == nil or type(value) == "string" or type(value) == "number"
end

local function aboutFrameIsSafe(frame)
	return type(frame) == "table"
		and (frame.TX == nil or type(frame.TX) == "string")
		and aboutMediaIsSafe(frame.IC)
		and aboutMediaIsSafe(frame.BK)
end

function TRP3Adapter:validateAbout(about)
	if type(about) ~= "table" then
		return false, "invalid-about"
	end

	local ok, reason = aboutValueIsSafe(about, 1, { nodes = 0, bytes = 0, active = {} })
	if not ok then
		return false, reason
	end

	local template = about.TE == nil and 1 or about.TE
	if type(about.v) ~= "number" or about.v < 0 or about.v % 1 ~= 0
		or (template ~= 1 and template ~= 2 and template ~= 3)
		or about.read ~= nil
		or not aboutMediaIsSafe(about.BK)
		or not aboutMediaIsSafe(about.MU)
	then
		return false, "invalid-about"
	end

	for i = 1, 3 do
		if i ~= template and about["T" .. i] ~= nil then
			return false, "invalid-about"
		end
	end

	local data = about["T" .. template]
	if data == nil then
		return true
	end
	if type(data) ~= "table" then
		return false, "invalid-about"
	end

	if template == 1 then
		if not aboutFrameIsSafe(data) then
			return false, "invalid-about"
		end
	elseif template == 2 then
		for key, frame in pairs(data) do
			if type(key) ~= "number" or key < 1 or key % 1 ~= 0
				or not aboutFrameIsSafe(frame)
			then
				return false, "invalid-about"
			end
		end
	else
		for _, key in ipairs({ "PH", "PS", "HI" }) do
			if data[key] ~= nil and not aboutFrameIsSafe(data[key]) then
				return false, "invalid-about"
			end
		end
	end

	return true
end

local function aboutProfileIsCurrent(self, unitID, profileID, allowPlayer)
	if not ns.Util.canWeUse(unitID, profileID)
		or type(unitID) ~= "string" or unitID == ""
		or type(profileID) ~= "string" or profileID == ""
	then
		return false, "profile-changed"
	end

	local ok, current = pcall(function()
		if unitID == TRP3_API.globals.player_id then
			return allowPlayer and TRP3_API.profile.getPlayerCurrentProfileID() == profileID
		end

		return charKnown(self, unitID) and profileExistsFor(self, unitID)
			and profileIDOf(self, unitID) == profileID
	end)
	if not ok then
		return false, "unavailable"
	end
	if not current then
		return false, "profile-changed"
	end

	return true
end

function TRP3Adapter:extractAbout(unitID, profileID)
	if ns.Util.isPaused() then
		return nil, "paused"
	end
	if not self:isAvailable() then
		return nil, "unavailable"
	end

	local current, reason = aboutProfileIsCurrent(self, unitID, profileID, true)
	if not current then
		return nil, reason
	end

	local isPlayer = unitID == TRP3_API.globals.player_id
	local ownSnapshot = false
	local ok, about = pcall(function()
		if isPlayer then
			local reg = TRP3_API.register
			if type(TRP3_API.profile.getData) == "function" then
				return TRP3_API.profile.getData("player/about")
			end
			ownSnapshot = true
			return reg.player.getAboutExchangeData()
		end

		local profile = profileOf(self, unitID)
		return profile and profile.about
	end)
	if not ok then
		return nil, "unavailable"
	end
	if not ns.Util.canWeUse(about) or type(about) ~= "table" then
		return nil, "missing-about"
	end
	if getmetatable(about) ~= nil or not ns.Util.fieldsUsable(about, "TE") then
		return nil, "invalid-about"
	end

	if not ownSnapshot then
		local source = about
		local nodes = 0
		about = {}
		for key, value in pairs(source) do
			nodes = nodes + 1
			if nodes > 2048 then
				return nil, "about-too-large"
			end
			if not ns.Util.canWeUse(key, value) then
				return nil, "invalid-about"
			end
			if key ~= "read" and key ~= "T1" and key ~= "T2" and key ~= "T3" then
				about[key] = value
			end
		end
		local template = source.TE == nil and 1 or source.TE
		if template == 1 or template == 2 or template == 3 then
			about["T" .. template] = source["T" .. template]
		end
	else
		about.read = nil
		for i = 1, 3 do
			if i ~= (about.TE == nil and 1 or about.TE) then
				about["T" .. i] = nil
			end
		end
	end

	ok, reason = self:validateAbout(about)
	if not ok then
		return nil, reason
	end
	current, reason = aboutProfileIsCurrent(self, unitID, profileID, true)
	if not current then
		return nil, reason
	end
	if ns.Util.isPaused() then
		return nil, "paused"
	end

	return ownSnapshot and about or CopyTable(about)
end

function TRP3Adapter:captureAboutState(unitID, profileID)
	if ns.Util.isPaused() then
		return nil, "paused"
	end
	if not self:isAvailable() then
		return nil, "unavailable"
	end

	local current, reason = aboutProfileIsCurrent(self, unitID, profileID, false)
	if not current then
		return nil, reason
	end
	local ok, state = pcall(function()
		local profile = profileOf(self, unitID)
		if not ns.Util.fieldsUsable(profile, "about") then
			return nil
		end
		local about = profile.about
		if about ~= nil and not ns.Util.fieldsUsable(about, "v") then
			return nil
		end

		-- //edit: Keep only references and the version. Reading About must not copy a long biography.
		return { profile = profile, about = about, version = about and about.v }
	end)
	if not ok or not state then
		return nil, "unavailable"
	end
	current, reason = aboutProfileIsCurrent(self, unitID, profileID, false)
	if not current then
		return nil, reason
	end
	if ns.Util.isPaused() then
		return nil, "paused"
	end

	return state
end

--- True when an about carries no content beyond its version fields:
--- every leaf string is empty and no media/scalar payload survives.
local function aboutIsEmpty(about)
	local stack = { about }
	while #stack > 0 do
		local t = table.remove(stack)
		for k, v in pairs(t) do
			if k ~= "v" and k ~= "TE" then
				if type(v) == "table" then
					stack[#stack + 1] = v
				elseif type(v) == "string" then
					if v:find("%S") then
						return false
					end
				else
					return false
				end
			end
		end
	end
	return true
end

function TRP3Adapter:injectAbout(unitID, profileID, about, expectedState)
	if ns.Util.isPaused() then
		return false, "paused"
	end
	if not self:isAvailable() then
		return false, "unavailable"
	end

	local reg = TRP3_API.register
	if type(reg.shouldUpdateInformation) ~= "function"
		or type(reg.saveInformation) ~= "function"
		or reg.registerInfoTypes.ABOUT ~= "about"
	then
		return false, "unavailable"
	end

	local current, reason = aboutProfileIsCurrent(self, unitID, profileID, false)
	if not current then
		return false, reason
	end
	local valid
	valid, reason = self:validateAbout(about)
	if not valid then
		return false, reason
	end

	local ok, shouldUpdate = pcall(shouldUpdateInfo, self, unitID, reg.registerInfoTypes.ABOUT, about.v)
	if not ok or type(shouldUpdate) ~= "boolean" then
		return false, "unavailable"
	end
	current, reason = aboutProfileIsCurrent(self, unitID, profileID, false)
	if not current then
		return false, reason
	end
	if ns.Util.isPaused() then
		return false, "paused"
	end
	if expectedState then
		local state
		state, reason = self:captureAboutState(unitID, profileID)
		if not state then
			return false, reason
		end
		if state.profile ~= expectedState.profile or state.about ~= expectedState.about
			or state.version ~= expectedState.version
		then
			return false, "profile-changed"
		end
	end
	-- shouldUpdateInformation updates on any v difference; a lower-v
	-- empty serve is the one provably-stale shape — refuse only that.
	local held = profileOf(self, unitID)
	local heldV = held and type(held.about) == "table" and held.about.v
	if type(heldV) == "number" and about.v < heldV and aboutIsEmpty(about) then
		return false, "stale-serve"
	end
	if not shouldUpdate then
		return true
	end

	ok = pcall(saveInfoFor, self, unitID, reg.registerInfoTypes.ABOUT, CopyTable(about))
	if not ok then
		return false, "unavailable"
	end

	return true
end

--- Cheap "could we serve this unit's profile" check: true when TRP3 holds
--- a profile for the unit (or it is us). Does not extract.
function TRP3Adapter:canServe(unitID)
	if not unitID or not self:isAvailable() then
		return false
	end
	if unitID == TRP3_API.globals.player_id then
		return TRP3_API.profile.getPlayerCurrentProfileID() ~= nil
	end
	return charKnown(self, unitID)
		and hasProfileFor(self, unitID)
		and profileIDOf(self, unitID) ~= nil
end

--- Freshness metadata for the register's current copy: profile.time, the
--- bound profileID, and the held sections' content version. Reads live tables.
--- @return table|nil { at, pid, cv }, or nil for self/unknown/profileless units.
function TRP3Adapter:profileMeta(unitID)
	if not self:isAvailable() then
		return nil
	end
	if not unitID
		or (TRP3_API.globals and unitID == TRP3_API.globals.player_id)
		or not charKnown(self, unitID)
		or not profileExistsFor(self, unitID)
	then
		return nil
	end
	local profile = profileOf(self, unitID)
	local cv = buildContentVersion({
		characteristics = profile.characteristics,
		character = profile.character,
		misc = profile.misc,
	}, profile.mspver, getClientInfo(self, unitID))
	return { at = profile.time, pid = profileIDOf(self, unitID), cv = cv }
end

--- The profileID inside a TRP3 `data` payload.
function TRP3Adapter:dataProfileID(data)
	return data and data.profileID
end

--- TRP3 marks auto-generated default profiles with a trailing "*" on the
--- profileID; isDefaultProfile wraps that marker.
local function isDefaultPid(pid)
	return pid ~= nil and TRP3_API.profile.isDefaultProfile(pid)
end

--- True when the unit's bound profile is TRP3's auto-generated default.
function TRP3Adapter:isDefaultUnit(unitID)
	if not unitID or not self:isAvailable() then
		return false
	end
	local pid
	if TRP3_API.globals and unitID == TRP3_API.globals.player_id then
		pid = TRP3_API.profile.getPlayerCurrentProfileID()
	elseif charKnown(self, unitID) then
		pid = profileIDOf(self, unitID)
	end
	return isDefaultPid(pid)
end

--- True when a `data` payload carries a default profileID.
function TRP3Adapter:dataIsDefault(data)
	return self:isAvailable() and isDefaultPid(data and data.profileID)
end

--- Structural gate for a decoded payload, mirroring what inject() reads:
--- string profileID, table sections holding table-shaped known sections
--- with numeric-or-absent versions, scalar clientInfo fields. Section
--- content itself is stored wholesale, matching TRP3's own exchange.
function TRP3Adapter:validateData(data)
	if type(data) ~= "table" then
		return false, "not a table"
	end
	if type(data.profileID) ~= "string" or data.profileID == "" then
		return false, "bad profileID"
	end
	if type(data.sections) ~= "table" then
		return false, "bad sections"
	end
	for _, key in ipairs({ "characteristics", "character", "misc" }) do
		local section = data.sections[key]
		if section ~= nil then
			if type(section) ~= "table" then
				return false, "bad " .. key
			end
			if section.v ~= nil and type(section.v) ~= "number" then
				return false, "bad " .. key .. " version"
			end
		end
	end
	local info = data.clientInfo
	if info ~= nil then
		if type(info) ~= "table" then
			return false, "bad clientInfo"
		end
		for _, key in ipairs({ "client", "clientVersion", "msp", "extended",
			"isTrial", "extendedVersion", "roleplayExperience", "classID" }) do
			if type(info[key]) == "table" then
				return false, "bad clientInfo " .. key
			end
		end
	end
	return true
end

--- Whether the subject's profile is pullable from its author. Matches
--- /trp3 open: sendQuery/sendMSPQuery are directed queries on a name-realm
--- string, TRP3 creates the register entry when the author responds, so
--- any resolved unitID is fair game. Only self is pointless.
function TRP3Adapter:canPull(unitID)
	return unitID ~= nil and self:isAvailable()
		and unitID ~= TRP3_API.globals.player_id
end

--- Ask TRP3 to refresh our held copy via the same headless vernum and MSP
--- queries /trp3 open makes. Missing or failing API raises one error per
--- session and disables the feature; callers then serve without a refresh.
function TRP3Adapter:refreshQuery(unitID)

	if ns.Util.isPaused() then
		return false
	end

	if self.refreshDead then
		return false
	end
	if not self:isAvailable() then
		return false -- TRP3 not loaded right now; not dead, retry later
	end

	local key = ns.Util.normalizeUnitName(unitID)

	if not key then
		return false
	end

	local now = GetTime()

	for name, at in pairs(self.refreshQueries) do
		if (now - at) >= C.REFRESH_QUERY_INTERVAL then
			self.refreshQueries[name] = nil
		end
	end

-- //edit: Multiple players can ask for the same profile while its still pending
	if self.refreshQueries[key] then
		return true
	end

	local r = TRP3_API.r
	if type(r) ~= "table"
		or type(r.sendQuery) ~= "function"
		or type(r.sendMSPQuery) ~= "function"
	then
		self.refreshDead = true
		geterrorhandler()("FactionRP: TRP3_API.r.sendQuery/sendMSPQuery missing: refreshQuery disabled")
		return false
	end
	local ok = xpcall(function()
		r.sendQuery(unitID)
		r.sendMSPQuery(unitID)
	end, geterrorhandler())
	if not ok then
		self.refreshDead = true
	else
		self.refreshQueries[key] = now
	end
	return ok
end

--- Inject a received profile into TRP3's register so TRP3 renders it.
--- Mirrors the sequence TRP3 itself uses when receiving a profile.
--- @return boolean Whether anything was injected.
function TRP3Adapter:inject(unitID, data, classID)
	if ns.Util.isPaused() then
		return false
	end

	if not self:isAvailable() then
		return false
	end
	if not data or not data.profileID or not data.sections then
		return false
	end

	local reg = TRP3_API.register
	local types = reg.registerInfoTypes

	-- Ensure the character exists, mark them a TRP3 user, and bind the profile.
	if not charKnown(self, unitID) then
		charAdd(self, unitID)
	end
	-- Minimal client info: enough for TRP3 to treat them as a TRP3 user.
	-- (client, clientVersion, msp, extended, isTrial, extendedVersion, rpExperience, classID)

	-- //edit: preserving the real client informationen and the trp3 extended. Only overwrite if values/data changed
	local info = data.clientInfo
	local clientVersion = type(info) == "table" and validateTRPVersion(info.clientVersion)
	local character = charOf(self, unitID)
	local metadataChanged = false

	if clientVersion and type(info.client) == "string" and info.client ~= "" then
		local extended = tonumber(info.extended) or 0
		local extendedVersion = extended > 0 and validateTRPVersion(info.extendedVersion) or nil

		local mspEnabled = info.msp == true
		local classToSave = classID or info.classID

		--//edit: We need to avoid (over)writing on every tooltip update. So we compare the trp3 values
		local experience = info.roleplayExperience

		if experience == nil then
			local enums = AddOn_TotalRP3 and AddOn_TotalRP3.Enums
			local values = enums and enums.ROLEPLAY_EXPERIENCE
			experience = values and values.CASUAL

		end

		metadataChanged = character.client ~= info.client
			or character.clientVersion ~= clientVersion
			or character.msp ~= mspEnabled
			or character.extended ~= extended
			or character.isTrial ~= info.isTrial
			or character.extendedVersion ~= extendedVersion
			or character.roleplayExperience ~= experience
			or character.classID ~= classToSave

		if metadataChanged then
			saveClientFor(
				self, unitID, info.client, clientVersion, mspEnabled,
				extended, info.isTrial, extendedVersion,
				experience, classToSave
			)

		end
	else

		--//edit: this is a small cleanup for the old placeholders FactionRP placed -> We clear the v0 placeholders for the trp versions
	if character
		and (character.client == "Total RP 3" or character.client == "TRP3: Extended") and not validateTRPVersion(character.clientVersion)
	then
		saveClientFor(
			self, unitID,
			nil,
			nil,
			character.msp,
			nil,
			character.isTrial,
			nil,
			character.roleplayExperience,
			character.classID
		)

		metadataChanged = true
	end

	end

	local oldProfileID = profileIDOf(self, unitID)
	local profileChanged = oldProfileID ~= data.profileID

	if profileChanged or not profileExistsFor(self, unitID) then
		saveProfileIDFor(self, unitID, data.profileID)
	end

	--//edit: Skipping unnecessary updating and writing
	local injected = false
	local section = data.sections.characteristics

	if section and shouldUpdateInfo(self, unitID, types.CHARACTERISTICS, section.v) then
		saveInfoFor(self, unitID, types.CHARACTERISTICS, section)
		injected = true
	end

	section = data.sections.character

	if section and shouldUpdateInfo(self, unitID, types.CHARACTER, section.v) then
		saveInfoFor(self, unitID, types.CHARACTER, section)
		injected = true
	end

	section = data.sections.misc

	if section and shouldUpdateInfo(self, unitID, types.MISC, section.v) then
		saveInfoFor(self, unitID, types.MISC, section)
		injected = true

	end

	if metadataChanged and not injected and oldProfileID == data.profileID
		and not sandboxFor(self, unitID)
		and TRP3_Addon and TRP3_Addon.Events	and TRP3_Addon.Events.REGISTER_DATA_UPDATED then

		TRP3_Addon:TriggerEvent(TRP3_Addon.Events.REGISTER_DATA_UPDATED,unitID, data.profileID, "unitID")
	end

	return injected or metadataChanged or profileChanged

end

--- Hook TRP3's internal "register data updated" callback so the Scanner can
--- react when a same-faction profile arrives/changes asynchronously.
--- @param callback function Invoked as callback(unitID).
function TRP3Adapter:registerUpdateListener(callback)
	if not self:isAvailable() or not TRP3_Addon or not TRP3_API.RegisterCallback then
		return
	end
	TRP3_API.RegisterCallback(TRP3_Addon, TRP3_Addon.Events.REGISTER_DATA_UPDATED, function(_, unitID)
		-- unitID is nil for some player-only events; ignore those.
		if unitID then
			callback(unitID)
		end
	end)
end

--- Hook TRP3's profile-receipt signals so the Scanner can re-publish data
--- that arrived over TRP3's own channels. Sources: REGISTER_DATA_RECEIVED
--- (TRP3 exchange) and msp.callback.received (MSP merges). Neither fires for
--- FactionRP's own injections, so this is loop-safe.
--- @param callback function Invoked as callback(unitID).
function TRP3Adapter:registerReceivedListener(callback)
	if not self:isAvailable() then
		return
	end
	if TRP3_Addon and TRP3_Addon.Events and TRP3_Addon.Events.REGISTER_DATA_RECEIVED then
		TRP3_API.RegisterCallback(TRP3_Addon, TRP3_Addon.Events.REGISTER_DATA_RECEIVED, function(_, unitID)
			if unitID then
				callback(unitID)
			end
		end)
	end
	-- Our listener appends after TRP3's own, so register writes have
	-- already landed when we fire.
	if msp and msp.callback and msp.callback.received then
		msp.callback.received[#msp.callback.received + 1] = function(unitID)
			callback(unitID)
		end
	end
end

-- Register the singleton adapter.
ns.registerAdapter(TRP3Adapter:new())
