local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local DATASTORE_NAME = "NMS_PlayerProfiles_v1"
local AUTO_SAVE_INTERVAL = 120

local ProfileService = {}
local dataStore = nil
local useMemoryFallback = false
local profiles = {}
local dirtyFlags = {}
local profileSyncRemote = nil
local initialized = false

local function createDefaultProfile()
	return {
		Units = 500,
		DiscoveredPlanets = {},
		DiscoveredPOIs = {},
		LastPlanetId = "verdant_prime",
	}
end

local function sanitizeProfile(raw)
	local default = createDefaultProfile()
	if type(raw) ~= "table" then return default end
	local units = (type(raw.Units) == "number" and raw.Units >= 0) and math.floor(raw.Units) or default.Units
	local lastPlanetId = (type(raw.LastPlanetId) == "string" and #raw.LastPlanetId > 0) and raw.LastPlanetId or default.LastPlanetId
	local discoveredPlanets = {}
	if type(raw.DiscoveredPlanets) == "table" then
		for k, v in pairs(raw.DiscoveredPlanets) do
			if type(k) == "string" and v == true then discoveredPlanets[k] = true end
		end
	end
	local discoveredPOIs = {}
	if type(raw.DiscoveredPOIs) == "table" then
		for k, v in pairs(raw.DiscoveredPOIs) do
			if type(k) == "string" and v == true then discoveredPOIs[k] = true end
		end
	end
	return {
		Units = units,
		DiscoveredPlanets = discoveredPlanets,
		DiscoveredPOIs = discoveredPOIs,
		LastPlanetId = lastPlanetId,
	}
end

local function cloneProfile(profile)
	local planetsCopy = {}
	for k, v in pairs(profile.DiscoveredPlanets) do planetsCopy[k] = v end
	local poisCopy = {}
	for k, v in pairs(profile.DiscoveredPOIs) do poisCopy[k] = v end
	return {
		Units = profile.Units,
		DiscoveredPlanets = planetsCopy,
		DiscoveredPOIs = poisCopy,
		LastPlanetId = profile.LastPlanetId,
	}
end

local function getProfileSyncRemote()
	if profileSyncRemote and profileSyncRemote.Parent then return profileSyncRemote end
	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")
	if sharedFolder then
		local remotesModule = sharedFolder:FindFirstChild("Remotes")
		if remotesModule and remotesModule:IsA("ModuleScript") then
			local ok, remotes = pcall(require, remotesModule)
			if ok and type(remotes) == "table" and remotes.ProfileSync then
				profileSyncRemote = remotes.ProfileSync
				return profileSyncRemote
			end
		end
	end
	local remotesFolder = ReplicatedStorage:FindFirstChild("Remotes") or ReplicatedStorage:WaitForChild("Remotes", 10)
	if remotesFolder then
		local remote = remotesFolder:FindFirstChild("ProfileSync") or remotesFolder:WaitForChild("ProfileSync", 10)
		if remote and remote:IsA("RemoteEvent") then
			profileSyncRemote = remote
			return profileSyncRemote
		end
	end
	return nil
end

local function getKey(userId) return "Player_" .. tostring(userId) end

function ProfileService.Init()
	if initialized then return end
	initialized = true
	local ok, storeOrErr = pcall(function() return DataStoreService:GetDataStore(DATASTORE_NAME) end)
	if ok and storeOrErr then
		dataStore = storeOrErr
	else
		useMemoryFallback = true
		warn("[ProfileService] DataStoreService unavailable; using in-memory session fallback:", storeOrErr)
	end
	task.spawn(function()
		while true do
			task.wait(AUTO_SAVE_INTERVAL)
			for _, player in ipairs(Players:GetPlayers()) do
				if dirtyFlags[player.UserId] then ProfileService.SaveProfile(player) end
			end
		end
	end)
	game:BindToClose(function()
		if RunService:IsStudio() and useMemoryFallback then return end
		for _, player in ipairs(Players:GetPlayers()) do ProfileService.SaveProfile(player) end
	end)
end

function ProfileService.LoadProfile(player)
	local userId = player.UserId
	if profiles[userId] then return profiles[userId] end
	local loaded = createDefaultProfile()
	if dataStore and not useMemoryFallback then
		local ok, result = pcall(function() return dataStore:GetAsync(getKey(userId)) end)
		if ok then
			if result ~= nil then loaded = sanitizeProfile(result) end
		else
			local errStr = tostring(result)
			if string.find(errStr, "Studio") or string.find(errStr, "API") or string.find(errStr, "502") then
				useMemoryFallback = true
				warn("[ProfileService] Studio API Services disabled; switching to in-memory fallback.")
			else
				warn("[ProfileService] Failed to load profile for", player.Name, ":", errStr)
			end
		end
	end
	profiles[userId] = loaded
	dirtyFlags[userId] = false
	ProfileService.SyncToClient(player)
	return loaded
end

function ProfileService.GetProfile(player)
	local profile = profiles[player.UserId]
	if not profile then return ProfileService.LoadProfile(player) end
	return profile
end

function ProfileService.AddUnits(player, amount)
	local profile = ProfileService.GetProfile(player)
	if type(amount) ~= "number" or amount == 0 then return profile.Units end
	profile.Units = math.max(0, math.floor(profile.Units + amount))
	dirtyFlags[player.UserId] = true
	ProfileService.SyncToClient(player)
	return profile.Units
end

function ProfileService.SetLastPlanet(player, planetId)
	if type(planetId) ~= "string" or #planetId == 0 then return end
	local profile = ProfileService.GetProfile(player)
	if profile.LastPlanetId ~= planetId then
		profile.LastPlanetId = planetId
		dirtyFlags[player.UserId] = true
	end
end

function ProfileService.RecordDiscovery(player, kind, id)
	if type(id) ~= "string" or #id == 0 then return false end
	local profile = ProfileService.GetProfile(player)
	if kind == "Planet" then
		if profile.DiscoveredPlanets[id] then return false end
		profile.DiscoveredPlanets[id] = true
		dirtyFlags[player.UserId] = true
		ProfileService.SyncToClient(player)
		return true
	elseif kind == "POI" then
		if profile.DiscoveredPOIs[id] then return false end
		profile.DiscoveredPOIs[id] = true
		dirtyFlags[player.UserId] = true
		ProfileService.SyncToClient(player)
		return true
	end
	return false
end

function ProfileService.SaveProfile(player)
	local userId = player.UserId
	local profile = profiles[userId]
	if not profile then return false end
	if useMemoryFallback or not dataStore then
		dirtyFlags[userId] = false
		return true
	end
	local snapshot = cloneProfile(profile)
	local ok, err = pcall(function() dataStore:SetAsync(getKey(userId), snapshot) end)
	if ok then
		dirtyFlags[userId] = false
		return true
	else
		local errStr = tostring(err)
		if string.find(errStr, "Studio") or string.find(errStr, "API") then
			useMemoryFallback = true
			warn("[ProfileService] Studio API Services disabled during save; using in-memory fallback.")
		else
			warn("[ProfileService] Failed to save profile for", player.Name, ":", errStr)
		end
		return false
	end
end

function ProfileService.SyncToClient(player, extraPayload)
	local profile = profiles[player.UserId]
	if not profile then return end
	local remote = getProfileSyncRemote()
	if not remote then return end
	local payload = {
		Units = profile.Units,
		DiscoveredPlanets = profile.DiscoveredPlanets,
		DiscoveredPOIs = profile.DiscoveredPOIs,
		LastPlanetId = profile.LastPlanetId,
	}
	if type(extraPayload) == "table" then
		for k, v in pairs(extraPayload) do payload[k] = v end
	end
	remote:FireClient(player, payload)
end

function ProfileService.BroadcastToast(toastPayload)
	local remote = getProfileSyncRemote()
	if not remote then return end
	for _, player in ipairs(Players:GetPlayers()) do
		local profile = profiles[player.UserId]
		if profile then
			remote:FireClient(player, {
				Units = profile.Units,
				DiscoveredPlanets = profile.DiscoveredPlanets,
				DiscoveredPOIs = profile.DiscoveredPOIs,
				LastPlanetId = profile.LastPlanetId,
				Toast = toastPayload,
			})
		end
	end
end

function ProfileService.OnPlayerRemoving(player)
	ProfileService.SaveProfile(player)
	profiles[player.UserId] = nil
	dirtyFlags[player.UserId] = nil
end

return ProfileService
