--!strict
-- DiscoveryService.luau
-- Server-authoritative live moving-body scanning for Host Stars, Planets, Moons, Stations & POIs.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ProfileService = require(script.Parent:WaitForChild("ProfileService"))
local SolarSystemService = require(script.Parent:WaitForChild("SolarSystemService"))
local ShipService = require(script.Parent:WaitForChild("ShipService"))

local PLANET_SCAN_RANGE = 2600
local POI_SCAN_RANGE = 320
local STAR_REWARD_UNITS = 500
local DEFAULT_BODY_REWARD_UNITS = 250
local DEFAULT_POI_REWARD_UNITS = 150

local DiscoveryService = {}

local firstBodyDiscoverer: { [string]: string } = {}
local firstPOIDiscoverer: { [string]: string } = {}
local initialized = false

local function getSubmitScanRemote(): RemoteFunction?
	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")
	if sharedFolder then
		local remotesModule = sharedFolder:FindFirstChild("Remotes")
		if remotesModule and remotesModule:IsA("ModuleScript") then
			local ok, remotes = pcall(require, remotesModule)
			if ok and type(remotes) == "table" and remotes.SubmitScan then
				return remotes.SubmitScan
			end
		end
	end
	local remotesFolder = ReplicatedStorage:WaitForChild("Remotes", 15)
	if remotesFolder then
		local remote = remotesFolder:WaitForChild("SubmitScan", 15)
		if remote and remote:IsA("RemoteFunction") then
			return remote
		end
	end
	return nil
end

local function getPlayerReferencePosition(player: Player): Vector3?
	local ship = ShipService.GetPlayerShip(player)
	if ship and ship:GetAttribute("PilotUserId") == player.UserId then
		local primary = ship.PrimaryPart or ship:FindFirstChild("HullRoot", true)
		if primary and primary:IsA("BasePart") then
			return primary.Position
		end
		return ship:GetPivot().Position
	end
	local character = player.Character
	if character then
		local hrp = character:FindFirstChild("HumanoidRootPart")
		if hrp and hrp:IsA("BasePart") then
			return hrp.Position
		end
	end
	return nil
end

local function handleSubmitScan(player: Player, kind: any, targetId: any): { [string]: any }
	if type(kind) ~= "string" or type(targetId) ~= "string" or #targetId == 0 then
		return { Success = false, Message = "Invalid scan request." }
	end

	local playerPos = getPlayerReferencePosition(player)
	if not playerPos then
		return { Success = false, Message = "Unable to determine player position." }
	end

	-- 1. Host Star Spectral Scan
	if kind == "Star" then
		local star = SolarSystemService.GetStar()
		if not star or (targetId ~= star.Id and targetId ~= "Star") then
			return { Success = false, Message = "Unknown star: " .. targetId }
		end
		local maxRange = math.max((star.RadiusStuds or 5500) * 12, 55000)
		local dist = (playerPos - (star.Center or Vector3.zero)).Magnitude
		if dist > maxRange then
			return {
				Success = false,
				Message = "Move closer to perform stellar spectroscopy.",
				Distance = math.floor(dist),
				MaxRange = math.floor(maxRange),
			}
		end

		local isNewForPlayer = ProfileService.RecordDiscovery(player, "Planet", star.Id)
		local rewardUnits = 0
		if isNewForPlayer then
			rewardUnits = STAR_REWARD_UNITS
			ProfileService.AddUnits(player, rewardUnits)
		end

		local isFirstDiscoverer = false
		if not firstBodyDiscoverer[star.Id] then
			firstBodyDiscoverer[star.Id] = player.Name
			isFirstDiscoverer = true
			ProfileService.BroadcastToast({
				Kind = "FirstDiscovery",
				TargetKind = "Star",
				TargetId = star.Id,
				TargetName = star.Name,
				DiscovererName = player.Name,
				Message = string.format("%s charted %s (%s, %dK)!", player.Name, star.Name, star.Classification or "G2V", star.TemperatureK or 5780),
			})
		end

		return {
			Success = true,
			Kind = "Star",
			TargetId = star.Id,
			TargetName = star.Name,
			Classification = star.Classification,
			AlreadyDiscovered = not isNewForPlayer,
			IsFirstDiscoverer = isFirstDiscoverer,
			FirstDiscoverer = firstBodyDiscoverer[star.Id],
			RewardUnits = rewardUnits,
		}
	end

	-- 2. Orbiting Planet, Moon, or Station Scan (validated against live moving body.Center!)
	if kind == "Planet" or kind == "Moon" or kind == "Station" then
		local body = SolarSystemService.GetBody(targetId)
		if not body then
			return { Success = false, Message = "Unknown celestial body: " .. targetId }
		end
		-- Handle case where caller passed kind="Planet" for the Star ID
		if body.SpectralClass ~= nil then
			return handleSubmitScan(player, "Star", body.Id)
		end

		local maxRange = math.max(
			PLANET_SCAN_RANGE,
			(body.OuterAtmosphere or 0) + 1200,
			(body.HillRadius or 0) + 600,
			(body.Radius or 500) * 3.5
		)
		local dist = (playerPos - body.Center).Magnitude
		if dist > maxRange then
			return {
				Success = false,
				Message = "Target out of orbital scan range.",
				Distance = math.floor(dist),
				MaxRange = math.floor(maxRange),
			}
		end

		local isNewForPlayer = ProfileService.RecordDiscovery(player, "Planet", body.Id)
		local rewardUnits = 0
		if isNewForPlayer then
			rewardUnits = if type(body.RewardUnits) == "number" and body.RewardUnits > 0
				then body.RewardUnits
				else DEFAULT_BODY_REWARD_UNITS
			ProfileService.AddUnits(player, rewardUnits)
		end

		local isFirstDiscoverer = false
		if not firstBodyDiscoverer[body.Id] then
			firstBodyDiscoverer[body.Id] = player.Name
			isFirstDiscoverer = true
			local label = body.Archetype or body.Kind or kind
			ProfileService.BroadcastToast({
				Kind = "FirstDiscovery",
				TargetKind = body.Kind or kind,
				TargetId = body.Id,
				TargetName = body.Name,
				DiscovererName = player.Name,
				Message = string.format("%s discovered %s (%s)!", player.Name, body.Name, label),
			})
		end

		return {
			Success = true,
			Kind = body.Kind or kind,
			TargetId = body.Id,
			TargetName = body.Name,
			Archetype = body.Archetype,
			AlreadyDiscovered = not isNewForPlayer,
			IsFirstDiscoverer = isFirstDiscoverer,
			FirstDiscoverer = firstBodyDiscoverer[body.Id],
			RewardUnits = rewardUnits,
		}
	end

	-- 3. Moving Surface / Station POI Scan
	if kind == "POI" then
		local poi = SolarSystemService.GetPOI(targetId)
		if not poi then
			return { Success = false, Message = "Unknown POI: " .. targetId }
		end
		local dist = (playerPos - poi.GetPosition()).Magnitude
		if dist > POI_SCAN_RANGE then
			return {
				Success = false,
				Message = "Move closer to scan this point of interest.",
				Distance = math.floor(dist),
				MaxRange = POI_SCAN_RANGE,
			}
		end

		local isNewForPlayer = ProfileService.RecordDiscovery(player, "POI", poi.POIId)
		local rewardUnits = 0
		if isNewForPlayer then
			rewardUnits = poi.RewardUnits or DEFAULT_POI_REWARD_UNITS
			ProfileService.AddUnits(player, rewardUnits)
		end

		local isFirstDiscoverer = false
		if not firstPOIDiscoverer[poi.POIId] then
			firstPOIDiscoverer[poi.POIId] = player.Name
			isFirstDiscoverer = true
			if poi.Instance and poi.Instance.Parent then
				poi.Instance:SetAttribute("FirstDiscoverer", player.Name)
			end
			ProfileService.BroadcastToast({
				Kind = "FirstDiscovery",
				TargetKind = "POI",
				TargetId = poi.POIId,
				TargetName = poi.DisplayName,
				Category = poi.Category,
				DiscovererName = player.Name,
				Message = string.format("%s charted %s (%s)!", player.Name, poi.DisplayName, poi.Category),
			})
		end

		return {
			Success = true,
			Kind = "POI",
			TargetId = poi.POIId,
			TargetName = poi.DisplayName,
			Category = poi.Category,
			AlreadyDiscovered = not isNewForPlayer,
			IsFirstDiscoverer = isFirstDiscoverer,
			FirstDiscoverer = firstPOIDiscoverer[poi.POIId],
			RewardUnits = rewardUnits,
		}
	end

	return { Success = false, Message = "Unsupported scan kind: " .. kind }
end

function DiscoveryService.Init()
	if initialized then
		return
	end
	initialized = true

	local submitScanRemote = getSubmitScanRemote()
	if not submitScanRemote then
		warn("[DiscoveryService] Remotes.SubmitScan not found")
		return
	end
	submitScanRemote.OnServerInvoke = handleSubmitScan
end

return DiscoveryService

