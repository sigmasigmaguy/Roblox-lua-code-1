--!strict
-- ScannerController.luau
-- Analysis Visor & Starship Orbital Scanner upgraded for live orbiting celestial bodies:
--   * Scans Host Star, Planets, Moons, Stations, and moving POIs against live body.Center
--   * Displays rich astrophysical readouts (spectral class, temp, luminosity, gravity,
--     atmospheric pressure & sky composition, orbital period, moon count)
--   * Orbital Scan billboards dynamically track moving bodies & POIs in real time!

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local CollectionService = game:GetService("CollectionService")

local ScannerController = {}
local LocalPlayer = Players.LocalPlayer

local SCAN_DURATION = 1.2
local ORBITAL_SCAN_COOLDOWN = 3.0
local VISOR_POI_RANGE = 340
local PING_LIFETIME = 14

local COLOR_CYAN = Color3.fromRGB(72, 214, 255)
local COLOR_GOLD = Color3.fromRGB(255, 206, 92)
local COLOR_GREEN = Color3.fromRGB(88, 232, 164)

local planetRegistry: any = nil
local remotes: any = nil
local hudController: any = nil
local starshipController: any = nil
local audioController: any = nil
local actOrbitalScan: InputAction? = nil
local actToggleVisor: InputAction? = nil
local actScanTarget: InputAction? = nil

local isVisorActive = false
local lastOrbitalScanTime = 0
local activePingFolder: Folder? = nil

type VisorTarget = {
	Key: string,
	SubmitKind: string,
	TargetId: string,
	Name: string,
	Category: string,
	Distance: number,
	RewardUnits: number,
	AlreadyDiscovered: boolean,
	DetailLine1: string,
	DetailLine2: string,
}

type TrackedPing = {
	Anchor: BasePart,
	BodyId: string?,
	IsStar: boolean,
	Model: Model?,
	OffsetY: number,
	SubLabel: TextLabel,
	TagText: string,
	ExpireAt: number,
}

local currentTargetKey: string? = nil
local scanProgress = 0
local submittingKey: string? = nil
local trackedPings: { TrackedPing } = {}

local function formatDistance(dist: number): string
	if dist >= 10000 then
		return string.format("%.1fk u", dist / 1000)
	elseif dist >= 1000 then
		return string.format("%.2fk u", dist / 1000)
	end
	return string.format("%d u", math.floor(dist + 0.5))
end

local function formatPeriod(periodSec: number?): string
	if not periodSec or periodSec <= 0 then
		return "N/A"
	end
	if periodSec >= 3600 then
		return string.format("%.1fh", periodSec / 3600)
	elseif periodSec >= 60 then
		return string.format("%.1fm", periodSec / 60)
	end
	return string.format("%ds", math.floor(periodSec + 0.5))
end

local function describeAtmosphereComposition(body: any): string
	local atmo = body.AtmosphereParams
	if not atmo or not atmo.HasAtmosphere or (atmo.SurfacePressureAtm or 0) <= 0.001 then
		return "VACUUM"
	end
	local arch = tostring(body.Archetype or "")
	if arch == "Terrestrial" or arch == "Oceanic" or arch == "SuperEarth" then
		return "N2/O2 RAYLEIGH"
	elseif arch == "Desert" then
		return "CO2 DUST MIE"
	elseif arch == "Volcanic" or arch == "VolcanicSulfur" then
		return "SO2 SULFUR HAZE"
	elseif arch == "HazyAtmospheric" then
		return "N2/CH4 THOLIN"
	elseif arch == "Cryogenic" or arch == "CryovolcanicIcy" then
		return "N2/CH4 FROST"
	elseif arch == "GasGiant" then
		return "H2/He BANDED"
	elseif arch == "IceGiant" then
		return "H2/He/CH4 AZURE"
	end
	return "MIXED GAS"
end

local function formatBodyDetails(body: any): (string, string)
	if body.IsStation or body.Kind == "Station" then
		local gravG = (body.SurfaceGravity or 68) / 196.2
		local periodStr = formatPeriod(body.Orbit and body.Orbit.Period)
		local parentName = "VERDANT PRIME"
		if body.ParentId and planetRegistry then
			local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
			local parentBody = bodies[body.ParentId]
			if parentBody and parentBody.Name then
				parentName = string.upper(parentBody.Name)
			end
		end
		return string.format("DECK GRAV %.2f G  •  PERIOD %s", gravG, periodStr),
			string.format("PARENT: %s  •  DOCKING ACTIVE", parentName)
	end

	local radius = math.floor((body.Radius or 500) + 0.5)
	local gravG = (body.SurfaceGravity or 196.2) / 196.2
	local tempK = math.floor((body.SurfaceTempK or body.EquilibriumTempK or 288) + 0.5)
	local atmo = body.AtmosphereParams
	local pressureStr = if atmo and atmo.HasAtmosphere and (atmo.SurfacePressureAtm or 0) > 0.001
		then string.format("%.2f ATM", atmo.SurfacePressureAtm)
		else "0.00 ATM"
	local periodStr = formatPeriod(body.Orbit and body.Orbit.Period)
	local moonCount = if type(body.MoonIds) == "table" then #body.MoonIds else 0
	local skyDesc = describeAtmosphereComposition(body)

	local line1 = string.format("R %d u  •  %.2f G  •  %d K  •  %s", radius, gravG, tempK, pressureStr)
	local line2 = if body.Kind == "Moon"
		then string.format("PERIOD %s  •  %s  •  %s", periodStr, if body.TidallyLocked then "TIDAL LOCK" else "FREE SPIN", skyDesc)
		else string.format("PERIOD %s  •  MOONS: %d  •  SKY: %s", periodStr, moonCount, skyDesc)
	return line1, line2
end

local function formatStarDetails(star: any): (string, string)
	local tempK = math.floor((star.TemperatureK or 5778) + 0.5)
	local lum = star.LuminositySolar or 1.0
	local mass = star.MassSolar or 1.0
	local rad = math.floor((star.RadiusStuds or 5500) + 0.5)
	local hzIn = star.HZInnerAU or 0.95
	local hzOut = star.HZOuterAU or 1.37
	local flare = star.FlareActivity or 0.2
	local flareTxt = if flare >= 0.65 then "HIGH" elseif flare >= 0.35 then "MOD" else "LOW"

	local line1 = string.format("TEMP %d K  •  LUM %.2f Lsun  •  MASS %.2f Msun", tempK, lum, mass)
	local line2 = string.format("R %d u  •  HZ %.2f-%.2f AU  •  FLARE %s", rad, hzIn, hzOut, flareTxt)
	return line1, line2
end

local function getOrCreatePingFolder(): Folder
	if activePingFolder and activePingFolder.Parent then return activePingFolder end
	local f = workspace:FindFirstChild("ClientScanPings") :: Folder?
	if not f then
		f = Instance.new("Folder")
		f.Name = "ClientScanPings"
		f.Parent = workspace
	end
	activePingFolder = f
	return f
end

local function clearAllPings()
	table.clear(trackedPings)
	getOrCreatePingFolder():ClearAllChildren()
end

local function createTrackedPing(
	worldPos: Vector3,
	title: string,
	tagText: string,
	accentColor: Color3,
	bodyId: string?,
	isStar: boolean,
	model: Model?,
	offsetY: number
)
	local anchor = Instance.new("Part")
	anchor.Name = "ScanPing_" .. title
	anchor.Size = Vector3.new(1, 1, 1)
	anchor.Position = worldPos + Vector3.new(0, offsetY, 0)
	anchor.Anchored = true
	anchor.CanCollide = false
	anchor.CanQuery = false
	anchor.CanTouch = false
	anchor.Transparency = 1
	anchor.Parent = getOrCreatePingFolder()

	local bb = Instance.new("BillboardGui")
	bb.Name = "PingBillboard"
	bb.Size = UDim2.fromOffset(186, 46)
	bb.AlwaysOnTop = true
	bb.MaxDistance = 140000
	bb.StudsOffset = Vector3.new(0, 10, 0)
	bb.Parent = anchor

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromScale(1, 1)
	frame.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	frame.BackgroundTransparency = 0.22
	frame.Parent = bb
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = frame
	local stroke = Instance.new("UIStroke")
	stroke.Color = accentColor
	stroke.Transparency = 0.28
	stroke.Thickness = 1.2
	stroke.Parent = frame

	local tLbl = Instance.new("TextLabel")
	tLbl.Position = UDim2.fromOffset(8, 4)
	tLbl.Size = UDim2.new(1, -16, 0, 18)
	tLbl.BackgroundTransparency = 1
	tLbl.Text = string.upper(title)
	tLbl.TextColor3 = accentColor
	tLbl.TextSize = 11
	tLbl.Font = Enum.Font.GothamBold
	tLbl.TextXAlignment = Enum.TextXAlignment.Left
	tLbl.TextTruncate = Enum.TextTruncate.AtEnd
	tLbl.Parent = frame

	local sLbl = Instance.new("TextLabel")
	sLbl.Position = UDim2.fromOffset(8, 22)
	sLbl.Size = UDim2.new(1, -16, 0, 16)
	sLbl.BackgroundTransparency = 1
	sLbl.Text = tagText
	sLbl.TextColor3 = Color3.fromRGB(220, 232, 250)
	sLbl.TextSize = 10
	sLbl.Font = Enum.Font.Code
	sLbl.TextXAlignment = Enum.TextXAlignment.Left
	sLbl.TextTruncate = Enum.TextTruncate.AtEnd
	sLbl.Parent = frame

	table.insert(trackedPings, {
		Anchor = anchor,
		BodyId = bodyId,
		IsStar = isStar,
		Model = model,
		OffsetY = offsetY,
		SubLabel = sLbl,
		TagText = tagText,
		ExpireAt = os.clock() + PING_LIFETIME,
	})
end

local function spawnSonarSphere(origin: Vector3)
	local sphere = Instance.new("Part")
	sphere.Name = "OrbitalSonarPulse"
	sphere.Shape = Enum.PartType.Ball
	sphere.Material = Enum.Material.Neon
	sphere.Color = COLOR_CYAN
	sphere.Anchored = true
	sphere.CanCollide = false
	sphere.CanQuery = false
	sphere.CanTouch = false
	sphere.CastShadow = false
	sphere.Transparency = 0.55
	sphere.Size = Vector3.new(16, 16, 16)
	sphere.Position = origin
	sphere.Parent = getOrCreatePingFolder()
	local tween = TweenService:Create(sphere, TweenInfo.new(1.8, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = Vector3.new(2048, 2048, 2048),
		Transparency = 1,
	})
	tween:Play()
	tween.Completed:Connect(function()
		if sphere.Parent then sphere:Destroy() end
	end)
end

local function getBodiesTable(): { [string]: any }
	if not planetRegistry then return {} end
	if type(planetRegistry.Bodies) == "table" then return planetRegistry.Bodies end
	if type(planetRegistry.Planets) == "table" then return planetRegistry.Planets end
	return {}
end

local function submitDiscoveryAsync(submitKind: string, targetId: string, displayName: string, defaultReward: number, keyToClear: string?)
	if not remotes or not remotes.SubmitScan then
		if keyToClear and submittingKey == keyToClear then
			submittingKey = nil
		end
		return
	end
	task.spawn(function()
		local ok, result = pcall(function()
			return remotes.SubmitScan:InvokeServer(submitKind, targetId)
		end)
		if keyToClear and submittingKey == keyToClear then
			submittingKey = nil
		end
		if not ok or type(result) ~= "table" then
			return
		end
		if result.Success and not result.AlreadyDiscovered and hudController then
			local prefix = if submitKind == "Star" then "STELLAR"
				elseif submitKind == "Moon" then "LUNAR"
				elseif submitKind == "POI" then "SURFACE"
				else "PLANETARY"
			local title = if result.IsFirstDiscoverer then ("FIRST " .. prefix .. " DISCOVERY") else (prefix .. " ANALYSIS COMPLETE")
			if audioController then audioController.PlayDiscoveryChime() end
			hudController.ShowToast(title, string.format("%s  (+%d u)", displayName, result.RewardUnits or defaultReward), COLOR_GOLD)
		elseif result.AlreadyDiscovered and keyToClear == nil and hudController then
			hudController.ShowToast("ORBITAL SCAN", string.format("%s already cataloged.", displayName), COLOR_CYAN)
		end
	end)
end

local function doOrbitalScan()
	if not starshipController or not starshipController.IsPiloting() then return end
	local now = os.clock()
	if now - lastOrbitalScanTime < ORBITAL_SCAN_COOLDOWN then return end
	lastOrbitalScanTime = now

	local ship = starshipController.GetPilotedShip()
	local origin: Vector3? = nil
	if ship then
		local root = ship.PrimaryPart or ship:FindFirstChild("HullRoot")
		if root and root:IsA("BasePart") then origin = root.Position end
	end
	if not origin and workspace.CurrentCamera then origin = workspace.CurrentCamera.CFrame.Position end
	if not origin then return end

	clearAllPings()
	spawnSonarSphere(origin)
	if audioController then audioController.PlayScanPing() end

	local bestScanBody: { SubmitKind: string, Id: string, Name: string, Reward: number }? = nil
	local bestScanSurfDist = math.huge

	-- 1. Ping Host Star
	local star = planetRegistry and planetRegistry.Star
	if star and typeof(star.Center) == "Vector3" then
		local sId = star.Id or "solaris_prime"
		local dist = (origin - star.Center).Magnitude
		local surfDist = math.max(0, dist - (star.RadiusStuds or 5500))
		local discovered = hudController and hudController.IsDiscovered("Star", sId) or false
		local tag = string.format("%s • %s", star.Classification or "STAR", if discovered then "SCANNED" else "UNSCANNED")
		createTrackedPing(star.Center, star.Name or "Solaris Prime", tag, if discovered then COLOR_GREEN else (star.ColorRGB or COLOR_GOLD), sId, true, nil, 0)
		if surfDist <= math.max(12000, (star.RadiusStuds or 5500) * 3.0) and surfDist < bestScanSurfDist then
			bestScanSurfDist = surfDist
			bestScanBody = { SubmitKind = "Star", Id = sId, Name = star.Name or sId, Reward = 500 }
		end
	end

	-- 2. Ping All Planets, Moons, and Stations
	for id, body in pairs(getBodiesTable()) do
		if type(body) == "table" and typeof(body.Center) == "Vector3" and body.Kind ~= "Star" then
			local bId = body.Id or id
			local dist = (origin - body.Center).Magnitude
			local radius = body.Radius or 250
			local surfDist = math.max(0, dist - radius)
			local kind = body.Kind or (if body.IsStation then "Station" else "Planet")
			local submitKind = if kind == "Moon" then "Moon" else "Planet"
			local discovered = hudController and hudController.IsDiscovered(submitKind, bId) or false
			local archTag = body.Archetype or kind
			local tag = string.format("%s • %s", string.upper(archTag), if discovered then "SCANNED" else "UNSCANNED")
			local col = if discovered then COLOR_GREEN else (body.BiomeColor or COLOR_CYAN)
			createTrackedPing(body.Center, body.Name or bId, tag, col, bId, false, nil, radius * 0.55)

			local maxRange = math.max(2600, (body.OuterAtmosphere or radius * 1.4) - radius + 1200)
			if surfDist <= maxRange and surfDist < bestScanSurfDist then
				bestScanSurfDist = surfDist
				bestScanBody = { SubmitKind = submitKind, Id = bId, Name = body.Name or bId, Reward = body.RewardUnits or 250 }
			end
		end
	end

	-- 3. Ping nearby moving POIs
	for _, poi in ipairs(CollectionService:GetTagged("ScannablePOI")) do
		if poi:IsA("Model") then
			local pivotPos = poi:GetPivot().Position
			local dist = (origin - pivotPos).Magnitude
			if dist <= 3200 then
				local poiId = tostring(poi:GetAttribute("POIId") or poi.Name)
				local dispName = tostring(poi:GetAttribute("DisplayName") or poi.Name)
				local discovered = hudController and hudController.IsDiscovered("POI", poiId) or false
				createTrackedPing(pivotPos, dispName, if discovered then "SCANNED" else "POI", if discovered then COLOR_GREEN else COLOR_GOLD, nil, false, poi, 14)
			end
		end
	end

	if bestScanBody then
		submitDiscoveryAsync(bestScanBody.SubmitKind, bestScanBody.Id, bestScanBody.Name, bestScanBody.Reward, nil)
	elseif hudController then
		hudController.ShowToast("ORBITAL SCAN", "Solar system orbital telemetry refreshed.", COLOR_CYAN)
	end
end

local function findPOIModelFromInstance(inst: Instance?): Model?
	local cur = inst
	while cur and cur ~= workspace do
		if cur:IsA("Model") and CollectionService:HasTag(cur, "ScannablePOI") then return cur end
		cur = cur.Parent
	end
	return nil
end

local function findVisorTarget(camera: Camera): VisorTarget?
	local origin = camera.CFrame.Position
	local look = camera.CFrame.LookVector

	-- Priority 1: Direct raycast or close angular lock on nearby ScannablePOI models
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = if LocalPlayer.Character then { LocalPlayer.Character } else {}
	local hit = workspace:Raycast(origin, look * VISOR_POI_RANGE, params)
	local chosenPoi: Model? = nil
	local chosenPoiDist = VISOR_POI_RANGE

	if hit and hit.Instance then
		local poi = findPOIModelFromInstance(hit.Instance)
		if poi then
			chosenPoi = poi
			chosenPoiDist = hit.Distance
		end
	end

	if not chosenPoi then
		local bestDot = math.cos(math.rad(8.5))
		for _, tagged in ipairs(CollectionService:GetTagged("ScannablePOI")) do
			if tagged:IsA("Model") then
				local toPoi = tagged:GetPivot().Position - origin
				local dist = toPoi.Magnitude
				if dist > 1 and dist <= VISOR_POI_RANGE then
					local dot = look:Dot(toPoi.Unit)
					if dot >= bestDot and dist < chosenPoiDist then
						bestDot = dot
						chosenPoiDist = dist
						chosenPoi = tagged
					end
				end
			end
		end
	end

	if chosenPoi then
		local poiId = tostring(chosenPoi:GetAttribute("POIId") or chosenPoi.Name)
		local dispName = tostring(chosenPoi:GetAttribute("DisplayName") or chosenPoi.Name)
		local category = tostring(chosenPoi:GetAttribute("Category") or "Landmark")
		local rewardUnits = tonumber(chosenPoi:GetAttribute("RewardUnits")) or 150
		local discovered = hudController and hudController.IsDiscovered("POI", poiId) or false
		return {
			Key = "POI:" .. poiId,
			SubmitKind = "POI",
			TargetId = poiId,
			Name = dispName,
			Category = "POI • " .. category,
			Distance = chosenPoiDist,
			RewardUnits = rewardUnits,
			AlreadyDiscovered = discovered,
			DetailLine1 = string.format("SURFACE LANDMARK  •  CATEGORY: %s", string.upper(category)),
			DetailLine2 = if discovered then "TELEMETRY ARCHIVED IN EXPLORER LOG" else "SIGNAL LOCKED  •  HOLD SCAN TO ANALYZE",
		}
	end

	-- Priority 2: Aiming at Host Star, Planets, Moons, or Stations across the solar system!
	local bestCelestial: VisorTarget? = nil
	local bestAngleError = math.rad(12)

	-- Check Host Star
	local star = planetRegistry and planetRegistry.Star
	if star and typeof(star.Center) == "Vector3" then
		local toStar = star.Center - origin
		local dist = toStar.Magnitude
		if dist > 10 then
			local angle = math.acos(math.clamp(look:Dot(toStar.Unit), -1, 1))
			local angularRadius = math.atan2(star.RadiusStuds or 5500, dist)
			local allowedCone = math.max(math.rad(5.5), angularRadius + math.rad(2.5))
			if angle <= allowedCone and angle < bestAngleError then
				bestAngleError = angle
				local sId = star.Id or "solaris_prime"
				local l1, l2 = formatStarDetails(star)
				bestCelestial = {
					Key = "Star:" .. sId,
					SubmitKind = "Star",
					TargetId = sId,
					Name = star.Name or "Solaris Prime",
					Category = "STAR • " .. (star.Classification or "G2V"),
					Distance = dist,
					RewardUnits = 500,
					AlreadyDiscovered = hudController and hudController.IsDiscovered("Star", sId) or false,
					DetailLine1 = l1,
					DetailLine2 = l2,
				}
			end
		end
	end

	-- Check all Planets, Moons & Stations
	for id, body in pairs(getBodiesTable()) do
		if type(body) == "table" and typeof(body.Center) == "Vector3" and body.Kind ~= "Star" then
			local toBody = body.Center - origin
			local dist = toBody.Magnitude
			local radius = body.Radius or 250
			local standingOnBody = dist < radius * 1.35

			-- Skip the body we are currently standing on when looking upward into the sky
			local skipSelf = false
			if standingOnBody and dist > 1 then
				local radialUp = (-toBody).Unit
				if look:Dot(radialUp) > -0.25 then
					skipSelf = true
				end
			end

			if not skipSelf and dist > 10 then
				local angle = math.acos(math.clamp(look:Dot(toBody.Unit), -1, 1))
				local angularRadius = math.atan2(radius, dist)
				local allowedCone = math.max(math.rad(4.2), angularRadius + math.rad(2.0))
				if angle <= allowedCone and angle < bestAngleError then
					bestAngleError = angle
					local bId = body.Id or id
					local kind = body.Kind or (if body.IsStation then "Station" else "Planet")
					local submitKind = if kind == "Moon" then "Moon" else "Planet"
					local archStr = body.Archetype or kind
					local l1, l2 = formatBodyDetails(body)
					bestCelestial = {
						Key = submitKind .. ":" .. bId,
						SubmitKind = submitKind,
						TargetId = bId,
						Name = body.Name or bId,
						Category = string.upper(kind .. " • " .. archStr),
						Distance = math.max(0, dist - radius),
						RewardUnits = body.RewardUnits or (if kind == "Moon" then 300 else 250),
						AlreadyDiscovered = hudController and hudController.IsDiscovered(submitKind, bId) or false,
						DetailLine1 = l1,
						DetailLine2 = l2,
					}
				end
			end
		end
	end

	return bestCelestial
end

local function updateTrackedPings()
	if #trackedPings == 0 then
		return
	end
	local now = os.clock()
	local cam = workspace.CurrentCamera
	local camPos = if cam then cam.CFrame.Position else Vector3.zero
	local bodies = getBodiesTable()
	local star = planetRegistry and planetRegistry.Star

	for i = #trackedPings, 1, -1 do
		local tp = trackedPings[i]
		if now >= tp.ExpireAt or not tp.Anchor.Parent then
			if tp.Anchor.Parent then
				tp.Anchor:Destroy()
			end
			table.remove(trackedPings, i)
		else
			local livePos: Vector3? = nil
			if tp.IsStar and star and typeof(star.Center) == "Vector3" then
				livePos = star.Center
			elseif tp.BodyId and bodies[tp.BodyId] and typeof(bodies[tp.BodyId].Center) == "Vector3" then
				livePos = bodies[tp.BodyId].Center
			elseif tp.Model and tp.Model.Parent then
				livePos = tp.Model:GetPivot().Position
			end
			if livePos then
				tp.Anchor.Position = livePos + Vector3.new(0, tp.OffsetY, 0)
				local dist = (livePos - camPos).Magnitude
				tp.SubLabel.Text = string.format("%s  •  %s", formatDistance(dist), tp.TagText)
			end
		end
	end
end

function ScannerController.SetVisorActive(active: boolean)
	if active and starshipController and starshipController.IsPiloting() then active = false end
	isVisorActive = active
	if not active then
		currentTargetKey = nil
		scanProgress = 0
	end
	if hudController then hudController.SetVisorActive(active) end
end

function ScannerController.RebuildForNewSystem()
	clearAllPings()
	currentTargetKey = nil
	scanProgress = 0
end

function ScannerController.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	remotes = deps.Remotes
	hudController = deps.HUDController
	starshipController = deps.StarshipController
	audioController = deps.AudioController

	local inputs = deps.Inputs
	local onFootCtx = inputs:WaitForChild("OnFootContext")
	local shipCtx = inputs:WaitForChild("StarshipContext")
	actToggleVisor = onFootCtx:WaitForChild("ToggleVisor") :: InputAction
	actScanTarget = onFootCtx:WaitForChild("ScanTarget") :: InputAction
	actOrbitalScan = shipCtx:WaitForChild("OrbitalScan") :: InputAction

	if actOrbitalScan then
		actOrbitalScan.Pressed:Connect(function()
			doOrbitalScan()
		end)
	end
	if actToggleVisor then
		actToggleVisor.Pressed:Connect(function()
			if starshipController and starshipController.IsPiloting() then return end
			ScannerController.SetVisorActive(not isVisorActive)
		end)
	end
	if starshipController and starshipController.SetOnPilotChanged then
		starshipController.SetOnPilotChanged(function(piloting: boolean)
			if piloting and isVisorActive then
				ScannerController.SetVisorActive(false)
			end
		end)
	end

	RunService.RenderStepped:Connect(function(dt: number)
		updateTrackedPings()

		if starshipController and starshipController.IsPiloting() then return end
		local camera = workspace.CurrentCamera
		if not camera then return end

		local targetFov = if isVisorActive then 50 else 70
		if math.abs(camera.FieldOfView - targetFov) > 0.05 then
			camera.FieldOfView = camera.FieldOfView + (targetFov - camera.FieldOfView) * math.clamp(10 * dt, 0, 1)
		end
		if not isVisorActive then return end

		local target = findVisorTarget(camera)
		if not target then
			currentTargetKey = nil
			scanProgress = math.max(0, scanProgress - dt * 2.5)
			if hudController then hudController.UpdateVisorTarget(nil, 0) end
			return
		end

		if currentTargetKey ~= target.Key then
			currentTargetKey = target.Key
			scanProgress = 0
		end

		local holdingScan = (actScanTarget ~= nil) and (actScanTarget:GetState() == true)
		if holdingScan and not target.AlreadyDiscovered and submittingKey ~= target.Key then
			scanProgress = math.clamp(scanProgress + (dt / SCAN_DURATION), 0, 1)
			if scanProgress >= 1.0 then
				submittingKey = target.Key
				submitDiscoveryAsync(target.SubmitKind, target.TargetId, target.Name, target.RewardUnits, target.Key)
			end
		else
			scanProgress = math.max(0, scanProgress - dt * 2.0)
		end

		if hudController then
			hudController.UpdateVisorTarget({
				Name = target.Name,
				Category = target.Category,
				Distance = target.Distance,
				AlreadyDiscovered = target.AlreadyDiscovered,
				RewardUnits = target.RewardUnits,
				DetailLine1 = target.DetailLine1,
				DetailLine2 = target.DetailLine2,
			}, scanProgress)
		end
	end)
end

return ScannerController

