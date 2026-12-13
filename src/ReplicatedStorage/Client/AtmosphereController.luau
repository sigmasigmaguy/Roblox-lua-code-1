--!strict
-- AtmosphereController.luau
-- Physical Star-Atmosphere-Planet Lighting, Sky, Sunset & Eclipse Controller.
-- Evaluates AtmosphericScattering.EvaluateAtSurface using true local solar zenith angle (cosZ),
-- camera view-to-sun angle (viewDotSun), host star spectral flux, and StarRenderer solar eclipses.

local Players = game:GetService("Players")
local AssetService = game:GetService("AssetService")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local AtmosphereController = {}
local LocalPlayer = Players.LocalPlayer

local RENDER_BIND_NAME = "AtmosphereLightingStep"

local SPACE_ATMO = {
	Density = 0.0,
	Offset = 0.0,
	Color = Color3.fromRGB(10, 14, 26),
	Decay = Color3.fromRGB(4, 6, 14),
	Glare = 0.0,
	Haze = 0.0,
}

local SPACE_LIGHTING = {
	Brightness = 2.75,
	Ambient = Color3.fromRGB(24, 30, 44),
	OutdoorAmbient = Color3.fromRGB(44, 52, 70),
}

local SPACE_CC = {
	TintColor = Color3.fromRGB(238, 245, 255),
	Saturation = 0.05,
	Contrast = 0.08,
}

local planetRegistry: any = nil
local atmosphericScattering: any = nil
local referenceFrameController: any = nil
local starRenderer: any = nil
local hudController: any = nil
local audioController: any = nil
local quadtreeRenderer: any = nil
local testingModeController: any = nil
local scatterRenderer: any = nil

local atmosphereInst: Atmosphere? = nil
local colorCorrection: ColorCorrectionEffect? = nil
local sunRaysEffect: SunRaysEffect? = nil
local bloomEffect: BloomEffect? = nil
local skyInst: Sky? = nil
local spaceSkyImage: EditableImage? = nil
local spaceSkyApplied = false

local currentLocationId: string? = nil
local currentAtmoAlpha = 0
local nearestPlanetCache: any = nil
local nearestDistCache = math.huge
local currentSampleCache: any = nil
local currentCosZ = 0.5
local currentSkyRGB = SPACE_ATMO.Color
local currentEclipseFactor = 1.0
local isPilotingFlag = false
local opticsExposureOffset = 0.0
local opticsBloomIntensityBoost = 0.0
local opticsBloomThresholdDelta = 0.0
local initialized = false

local function lerpNum(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function smoothstep(t: number): number
	local c = math.clamp(t, 0, 1)
	return c * c * (3 - 2 * c)
end

local function scaleColor(c: Color3, s: number): Color3
	return Color3.new(
		math.clamp(c.R * s, 0, 1),
		math.clamp(c.G * s, 0, 1),
		math.clamp(c.B * s, 0, 1)
	)
end

local function multiplyColor(a: Color3, b: Color3): Color3
	return Color3.new(
		math.clamp(a.R * b.R, 0, 1),
		math.clamp(a.G * b.G, 0, 1),
		math.clamp(a.B * b.B, 0, 1)
	)
end

-- Gently lifts color saturation/chroma while keeping luminance natural so planetary skies & star-class shifts stay unmistakable
local function boostChroma(c: Color3, boost: number): Color3
	local lum = c.R * 0.299 + c.G * 0.587 + c.B * 0.114
	return Color3.new(
		math.clamp(lum + (c.R - lum) * boost, 0, 1),
		math.clamp(lum + (c.G - lum) * boost, 0, 1),
		math.clamp(lum + (c.B - lum) * boost, 0, 1)
	)
end

local function applyProceduralDeepSpaceSkybox(sky: Sky)
	if spaceSkyApplied then
		return
	end
	-- Preserve any custom user-authored space skybox asset IDs; only replace empty or default daytime skybox
	local curBk = sky.SkyboxBk
	if curBk ~= "" and not string.find(curBk, "rbxasset://sky/") then
		return
	end

	local ok = pcall(function()
		local size = 128
		local ei = AssetService:CreateEditableImage({ Size = Vector2.new(size, size) })
		if not ei then
			return
		end

		local buf = buffer.create(size * size * 4)
		-- Fill deep cosmic void + ultra-subtle Milky Way dust band
		for y = 0, size - 1 do
			local ny = y / (size - 1)
			for x = 0, size - 1 do
				local nx = x / (size - 1)
				local bandDist = math.abs((nx * 0.65 + ny * 0.76) - 0.72)
				local dust = math.exp(-((bandDist / 0.16) ^ 2))
				local n1 = math.noise(nx * 5.5 + 1.3, ny * 5.5 - 2.1, 0.7) * 0.5 + 0.5
				local dustAmt = dust * n1
				local r = math.clamp(math.floor(2 + dustAmt * 7), 0, 255)
				local g = math.clamp(math.floor(3 + dustAmt * 8), 0, 255)
				local b = math.clamp(math.floor(7 + dustAmt * 14), 0, 255)
				local off = (y * size + x) * 4
				buffer.writeu8(buf, off, r)
				buffer.writeu8(buf, off + 1, g)
				buffer.writeu8(buf, off + 2, b)
				buffer.writeu8(buf, off + 3, 255)
			end
		end

		-- Scatter crisp pinprick astronomical stars with realistic O/B/A/F/G/K/M chromaticity
		local rng = Random.new(420713)
		for _ = 1, 175 do
			local sx = rng:NextInteger(1, size - 2)
			local sy = rng:NextInteger(1, size - 2)
			local mag = rng:NextNumber() ^ 3.2 -- Mostly subtle faint stars, rare bright stars
			local lum = 0.28 + mag * 0.72
			local tintPick = rng:NextNumber()
			local cr, cg, cb = 1.0, 0.98, 0.95
			if tintPick < 0.22 then
				cr, cg, cb = 0.76, 0.88, 1.0 -- Blue-white B/A star
			elseif tintPick > 0.80 then
				cr, cg, cb = 1.0, 0.84, 0.68 -- Warm K/M star
			end

			local off = (sy * size + sx) * 4
			buffer.writeu8(buf, off, math.clamp(math.floor(cr * lum * 255), 0, 255))
			buffer.writeu8(buf, off + 1, math.clamp(math.floor(cg * lum * 255), 0, 255))
			buffer.writeu8(buf, off + 2, math.clamp(math.floor(cb * lum * 255), 0, 255))
			buffer.writeu8(buf, off + 3, 255)

			-- Soft 1px cross halo only on brightest stars
			if mag > 0.62 then
				local hLum = lum * 0.34
				for _, d in ipairs({ { -1, 0 }, { 1, 0 }, { 0, -1 }, { 0, 1 } }) do
					local hOff = ((sy + d[2]) * size + (sx + d[1])) * 4
					local nr = math.min(255, buffer.readu8(buf, hOff) + math.floor(cr * hLum * 255))
					local ng = math.min(255, buffer.readu8(buf, hOff + 1) + math.floor(cg * hLum * 255))
					local nb = math.min(255, buffer.readu8(buf, hOff + 2) + math.floor(cb * hLum * 255))
					buffer.writeu8(buf, hOff, nr)
					buffer.writeu8(buf, hOff + 1, ng)
					buffer.writeu8(buf, hOff + 2, nb)
				end
			end
		end

		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(size, size), buf)
		local content = Content.fromObject(ei)
		local skyAny: any = sky
		skyAny.SkyboxBkContent = content
		skyAny.SkyboxDnContent = content
		skyAny.SkyboxFtContent = content
		skyAny.SkyboxLfContent = content
		skyAny.SkyboxRtContent = content
		skyAny.SkyboxUpContent = content

		-- Keep live EditableImage reference pinned at module scope so Content.fromObject never gets GC'd
		spaceSkyImage = ei
		spaceSkyApplied = true
	end)

	if not ok then
		spaceSkyApplied = false
	end
end

local function ensureLightingInstances()
	local atmo = Lighting:FindFirstChildOfClass("Atmosphere")
	if not atmo then
		atmo = Instance.new("Atmosphere")
		atmo.Name = "SpaceAtmosphere"
		atmo.Parent = Lighting
	end
	atmosphereInst = atmo

	local cc = (Lighting:FindFirstChild("SpaceColorCorrection") :: ColorCorrectionEffect?)
		or Lighting:FindFirstChildOfClass("ColorCorrectionEffect")
	if not cc then
		cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "SpaceColorCorrection"
		cc.Parent = Lighting
	end
	cc.Enabled = true
	colorCorrection = cc

	local sr = (Lighting:FindFirstChild("SunRays") :: SunRaysEffect?)
		or Lighting:FindFirstChildOfClass("SunRaysEffect")
	if not sr then
		sr = Instance.new("SunRaysEffect")
		sr.Name = "SunRays"
		sr.Parent = Lighting
	end
	sr.Enabled = true
	sunRaysEffect = sr

	local bloom = (Lighting:FindFirstChild("Bloom") :: BloomEffect?)
		or Lighting:FindFirstChildOfClass("BloomEffect")
	if not bloom then
		bloom = Instance.new("BloomEffect")
		bloom.Name = "Bloom"
		bloom.Parent = Lighting
	end
	bloom.Enabled = true
	bloomEffect = bloom

	-- Keep DepthOfField off so distant stars, rings, and planets remain razor-sharp
	local dof = Lighting:FindFirstChildOfClass("DepthOfFieldEffect")
	if dof then
		dof.Enabled = false
	end

	local sky = Lighting:FindFirstChildOfClass("Sky")
	if not sky then
		sky = Instance.new("Sky")
		sky.Name = "DeepSpaceSky"
		sky.Parent = Lighting
	end
	sky.StarCount = 5000
	sky.CelestialBodiesShown = false
	applyProceduralDeepSpaceSkybox(sky)
	skyInst = sky
end

-- Safe fallback scattering evaluator if AtmosphericScattering module is unavailable
local function fallbackEvaluateAtSurface(star: any, body: any, cosZ: number, altitude01: number): any
	local starCol = (star and typeof(star.ColorRGB) == "Color3" and star.ColorRGB) or Color3.fromRGB(255, 246, 232)
	local dayFactor = smoothstep((cosZ + 0.16) / 0.52)
	local twilight = math.exp(-(((cosZ - 0.03) / 0.24) ^ 2))
	local baseCol = (body and body.BiomeColor) or Color3.fromRGB(92, 168, 255)
	local zenith = multiplyColor(baseCol:Lerp(Color3.fromRGB(72, 152, 248), 0.45), starCol)
	local sunset = multiplyColor(Color3.fromRGB(255, 118, 56), starCol)
	local mappedCT = if cosZ >= 0 then 12 + (1 - cosZ) * 6.0 else 18 + math.min(math.abs(cosZ), 1) * 4.0
	local densityScale = 1 - altitude01 * 0.65
	return {
		DirectSunRGB = starCol:Lerp(sunset, twilight * 0.65),
		SkyZenithRGB = scaleColor(zenith, 0.15 + 0.85 * dayFactor),
		SunsetHorizonRGB = scaleColor(sunset, 0.22 + 0.78 * math.max(dayFactor, twilight)),
		AmbientRGB = scaleColor(zenith:Lerp(Color3.fromRGB(54, 68, 86), 0.5), 0.22 + 0.78 * dayFactor),
		OutdoorAmbientRGB = scaleColor(starCol:Lerp(zenith, 0.35), 0.20 + 0.80 * dayFactor),
		MappedClockTime = mappedCT,
		AtmoDensity = 0.32 * densityScale,
		AtmoOffset = 0.26,
		AtmoGlare = 0.42 * (0.4 + 0.6 * twilight),
		AtmoHaze = 1.65 * densityScale,
		Brightness = 0.35 + 2.35 * dayFactor,
		DayFactor = dayFactor,
		TwilightFactor = twilight,
	}
end

-- Exact inverse of Roblox's sun model (measured): with h = ClockTime/24*2pi and
-- delta = GeographicLatitude - 23.5deg, GetSunDirection() = (sin h cos delta, -cos h cos delta, sin delta).
-- Solving for (ClockTime, GeographicLatitude) points Roblox's sun exactly at the real star.
local SUN_TILT_DEG = 23.5
local function applySunDirection(d: Vector3)
	if d.Magnitude < 1e-6 then
		return
	end
	local u = d.Unit
	local delta = math.deg(math.asin(math.clamp(u.Z, -1, 1)))
	local h = math.atan2(u.X, -u.Y)
	Lighting.GeographicLatitude = delta + SUN_TILT_DEG
	Lighting.ClockTime = (h / (2 * math.pi) * 24) % 24
end

local function getLocationSubtitle(body: any, bestAlpha: number, surfDist: number): string
	if body.IsStation then
		return "HIGH ORBIT STATION"
	end
	if body.Archetype == "GasGiant" or body.Archetype == "IceGiant" then
		return if bestAlpha >= 0.65 then "UPPER CLOUD DECK" else "GAS GIANT ORBIT"
	end
	local isMoon = (body.Kind == "Moon")
	if bestAlpha >= 0.72 then
		return if isMoon then "LUNAR SURFACE" else "PLANETARY SURFACE"
	elseif bestAlpha >= 0.12 then
		return if isMoon then "LUNAR ATMOSPHERE" else "UPPER ATMOSPHERE"
	else
		local radius = body.Radius or 300
		if surfDist <= math.max(110, radius * 0.22) then
			return if isMoon then "LUNAR SURFACE" else "VACUUM SURFACE"
		end
		return if isMoon then "LUNAR ORBIT" else "LOW ORBIT"
	end
end

local function updateAtmosphere()
	if not planetRegistry then
		return
	end

	local camera = workspace.CurrentCamera
	local refPos: Vector3? = if camera
		then camera.CFrame.Position
		elseif LocalPlayer and LocalPlayer.Character and LocalPlayer.Character.PrimaryPart
		then LocalPlayer.Character.PrimaryPart.Position
		else nil
	if not refPos then
		return
	end

	local bodies = planetRegistry.Bodies or planetRegistry.Planets or {}
	local star = planetRegistry.Star
	local starCenter = (star and typeof(star.Center) == "Vector3" and star.Center) or Vector3.zero
	local starColor = (star and typeof(star.ColorRGB) == "Color3" and star.ColorRGB) or Color3.fromRGB(255, 248, 236)

	local nearestBody: any = nil
	local nearestBodySurfDist = math.huge
	local nearestAtmoPlanet: any = nil
	local nearestAtmoSurfDist = math.huge
	local bestAlpha = 0

	for id, body in pairs(bodies) do
		if type(body) == "table" and body.Kind ~= "Star" and typeof(body.Center) == "Vector3" then
			local radius = body.Radius or 0
			local centerDist = (refPos - body.Center).Magnitude
			local surfDist = centerDist - radius
			if surfDist < nearestBodySurfDist then
				nearestBodySurfDist = surfDist
				nearestBody = body
			end

			local atmoParams = body.AtmosphereParams
			local hasAtmo = if atmoParams ~= nil then (atmoParams.HasAtmosphere == true) else ((body.OuterAtmosphere or 0) > radius)

			if not body.IsStation and (body.OuterAtmosphere or 0) > radius then
				local outer = body.OuterAtmosphere
				local inner = body.InnerAtmosphere or (radius + (outer - radius) * 0.28)
				local sAlpha = if hasAtmo
					then smoothstep(math.clamp((outer - centerDist) / math.max(outer - inner, 1), 0, 1))
					else 0

				if quadtreeRenderer and quadtreeRenderer.SetAtmosphereFade then
					quadtreeRenderer.SetAtmosphereFade(body.Id or id, sAlpha)
				end

				if sAlpha > bestAlpha or (sAlpha > 0 and sAlpha == bestAlpha and surfDist < nearestAtmoSurfDist) then
					bestAlpha = sAlpha
					nearestAtmoPlanet = body
					nearestAtmoSurfDist = surfDist
				end
			end
		end
	end

	-- Respect Testing Mode Atmosphere & Sun Time overrides when active
	local timeOverride: number? = nil
	local forcedPlanetSurfaceAtmo = false
	if testingModeController and testingModeController.IsTestingMode and testingModeController.IsTestingMode() then
		local atmoMode, tOv = testingModeController.GetAtmosphereOverride()
		timeOverride = tOv
		if atmoMode == "Space" then
			bestAlpha = 0
		elseif atmoMode == "Planet" then
			bestAlpha = 1
			forcedPlanetSurfaceAtmo = true
			if not nearestAtmoPlanet then
				if nearestBody and nearestBody.AtmosphereParams and nearestBody.AtmosphereParams.HasAtmosphere then
					nearestAtmoPlanet = nearestBody
					nearestAtmoSurfDist = 0
				else
					nearestAtmoPlanet = bodies.verdant_prime or nearestBody
					nearestAtmoSurfDist = 0
				end
			end
		end
	end

	nearestPlanetCache = nearestBody
	nearestDistCache = nearestBodySurfDist
	currentAtmoAlpha = bestAlpha

	-- True star direction & analytical solar eclipse dimming from StarRenderer
	local toStarDir: Vector3
	if starRenderer and starRenderer.GetStarDirectionFrom then
		toStarDir = starRenderer.GetStarDirectionFrom(refPos)
	else
		local diff = starCenter - refPos
		toStarDir = if diff.Magnitude > 1e-3 then diff.Unit else Vector3.new(0.6, 0.5, -0.6).Unit
	end

	local eclipseFactor = 1.0
	if starRenderer and starRenderer.GetEclipseFactor then
		eclipseFactor = math.clamp(starRenderer.GetEclipseFactor(), 0, 1)
	end
	currentEclipseFactor = eclipseFactor
	local eclipseLightMul = lerpNum(0.14, 1.0, eclipseFactor)

	-- True local solar zenith angle (cosZ) & view-to-sun angle (viewDotSun)
	local localUp = Vector3.yAxis
	local altitude01 = 1.0
	local sampleBody = nearestAtmoPlanet or nearestBody
	if sampleBody and sampleBody.IsSpherical and typeof(sampleBody.Center) == "Vector3" then
		local offset = refPos - sampleBody.Center
		if offset.Magnitude > 1 then
			localUp = offset.Unit
		end
		if nearestAtmoPlanet then
			local atmoHeight = math.max((nearestAtmoPlanet.OuterAtmosphere or 0) - (nearestAtmoPlanet.Radius or 0), 1)
			altitude01 = if forcedPlanetSurfaceAtmo then 0 else math.clamp(math.max(nearestAtmoSurfDist, 0) / atmoHeight, 0, 1)
		end
	end

	local cosZ = math.clamp(localUp:Dot(toStarDir), -1, 1)
	if timeOverride ~= nil then
		-- Map TestingMode ClockTime (0..24) to physical solar zenith cosine so Dawn/Noon/Sunset/Night scatter realistically!
		cosZ = math.clamp(math.cos(((timeOverride - 12) / 12) * math.pi), -1, 1)
	end
	currentCosZ = cosZ

	local camLook = if camera then camera.CFrame.LookVector else toStarDir
	local viewDotSun = math.clamp(camLook:Dot(toStarDir), -1, 1)

	-- Evaluate coupled physical Rayleigh + Mie scattering when in/near an atmosphere
	local sample: any = nil
	if nearestAtmoPlanet and bestAlpha > 0.001 then
		local atmoParams = nearestAtmoPlanet.AtmosphereParams
		if atmosphericScattering and atmosphericScattering.EvaluateAtSurface and star and atmoParams then
			sample = atmosphericScattering.EvaluateAtSurface(star, atmoParams, cosZ, viewDotSun, altitude01)
		else
			sample = fallbackEvaluateAtSurface(star, nearestAtmoPlanet, cosZ, altitude01)
		end
	end
	currentSampleCache = sample

	-- Star-tinted Deep Space baseline (vivid star-lit daysides + dramatic deep-space nightsides!)
	local starChroma = boostChroma(starColor, 1.25)
	local spaceColorShift = Color3.new(1, 1, 1):Lerp(starChroma, 0.85)
	local spaceAmbient = SPACE_LIGHTING.Ambient:Lerp(multiplyColor(SPACE_LIGHTING.Ambient, starChroma), 0.55)
	local spaceOutdoor = SPACE_LIGHTING.OutdoorAmbient:Lerp(multiplyColor(SPACE_LIGHTING.OutdoorAmbient, starChroma), 0.65)

	-- Compute sunlit Deep Space ClockTime in [7.2, 16.8] from true Host Star direction so planets,
	-- clouds, rings, moons, asteroids & ships in space always receive crisp directional sunlight!
	local starAnchorPos = if nearestBody and typeof(nearestBody.Center) == "Vector3" and nearestBodySurfDist < 12000
		then nearestBody.Center
		else refPos
	local starDiff = starCenter - starAnchorPos
	local spaceToStar = if starDiff.Magnitude > 1e-3 then starDiff.Unit else toStarDir
	local rawClockOffset = spaceToStar.X * 4.5
	if math.abs(rawClockOffset) < 1.2 then
		rawClockOffset = if spaceToStar.Z >= 0 then 1.5 else -1.5
	end
	local spaceClockTime = math.clamp(12.0 + math.clamp(rawClockOffset, -4.5, 4.5), 7.2, 16.8)

	if sample and bestAlpha > 0.001 then
		local dayFactor = math.clamp(sample.DayFactor or 0.5, 0, 1)
		local twilight = math.clamp(sample.TwilightFactor or 0, 0, 1)

		local skyZenith: Color3 = boostChroma(sample.SkyZenithRGB or Color3.fromRGB(92, 168, 248), 1.18)
		local sunsetHorizon: Color3 = boostChroma(sample.SunsetHorizonRGB or Color3.fromRGB(255, 128, 66), 1.24)
		local directSun: Color3 = boostChroma(sample.DirectSunRGB or starColor, 1.18)
		local ambientRGB: Color3 = sample.AmbientRGB or Color3.fromRGB(70, 84, 98)
		local outdoorRGB: Color3 = sample.OutdoorAmbientRGB or Color3.fromRGB(132, 144, 152)

		-- Distinct archetype atmospheric presence & sunset contrast (coupled to live host star!)
		local archetype = if nearestAtmoPlanet then (nearestAtmoPlanet.Archetype or "") else ""
		local glareBoost = 1.0
		local hazeFloor = 0.0
		if archetype == "HazyAtmospheric" then
			-- Titan-like thick golden-amber organic haze
			hazeFloor = 3.8
			glareBoost = 1.35
		elseif archetype == "Desert" then
			-- Mars-like butterscotch dust sky with forward-Mie blue sunset glow
			hazeFloor = 2.4
			glareBoost = 1.45
		elseif archetype == "Volcanic" or archetype == "VolcanicSulfur" then
			-- Smoky sulfurous ember haze
			hazeFloor = 2.6
			glareBoost = 1.2
		elseif archetype == "Terrestrial" or archetype == "Oceanic" or archetype == "SuperEarth" then
			-- Crisp cobalt Rayleigh sky transitioning into blazing crimson/gold (or star-shifted!) sunset
			hazeFloor = if spaceSkyApplied then 2.25 else 1.45
			glareBoost = 1.25
		elseif archetype == "Cryogenic" then
			hazeFloor = if spaceSkyApplied then 1.65 else 1.15
			glareBoost = 1.15
		end

		-- Blend zenith sky with sunset horizon glow during twilight & forward-sun look
		local forwardSunGlow = math.max(viewDotSun, 0) ^ 2
		local horizonWeight = math.clamp(twilight * (0.58 + 0.34 * forwardSunGlow), 0, 0.90)
		local atmoColorTarget = skyZenith:Lerp(sunsetHorizon, horizonWeight)
		-- Keep Atmosphere.Decay strongly anchored to SunsetHorizonRGB so horizon & twilight hues stay unmistakable!
		local atmoDecayTarget = sunsetHorizon:Lerp(skyZenith, math.clamp(dayFactor * 0.14 * (1 - twilight), 0, 0.16))

		-- Dim atmospheric glow during solar eclipse
		atmoColorTarget = scaleColor(atmoColorTarget, lerpNum(0.22, 1.0, eclipseFactor))
		atmoDecayTarget = scaleColor(atmoDecayTarget, lerpNum(0.25, 1.0, eclipseFactor))
		currentSkyRGB = SPACE_ATMO.Color:Lerp(atmoColorTarget, bestAlpha)

		local targetGlare = math.clamp((sample.AtmoGlare or 0.42) * glareBoost * (1.0 + twilight * 0.95) * eclipseLightMul, 0, 2.4)
		local targetHaze = math.clamp(math.max(sample.AtmoHaze or 1.4, hazeFloor * (1 - altitude01 * 0.72)) * (0.78 + 0.42 * twilight), 0, 5.5)

		-- Physically integrated sky (AtmosphereScatterRenderer) drives sun colour, ambient and haze
		local sl = if scatterRenderer and scatterRenderer.GetSurfaceLighting and timeOverride == nil
			then scatterRenderer.GetSurfaceLighting()
			else nil
		if sl and nearestAtmoPlanet and sl.BodyId ~= nearestAtmoPlanet.Id then
			sl = nil
		end
		if sl then
			local horizon: Color3 = sl.HorizonSunRGB:Lerp(sl.HorizonAntiRGB, 0.5)
			local sunT = math.clamp(sl.SunTransmittance, 0, 1)
			directSun = boostChroma(sl.SunRGB, 1.05)
			skyZenith = sl.ZenithRGB
			sunsetHorizon = sl.HorizonSunRGB
			-- Skylight: the skybox is a starfield, so environment lighting is near black and the sky's
			-- contribution has to come through the ambient terms (shadowed slopes stay readable).
			-- (raised for the voxel forests: tree and cliff shadows were reading as pure black)
			ambientRGB = scaleColor(sl.ZenithRGB:Lerp(horizon, 0.4), 1.0):Lerp(Color3.fromRGB(14, 16, 24), 0.2)
			outdoorRGB = scaleColor(sl.ZenithRGB:Lerp(horizon, 0.45), 2.2):Lerp(Color3.fromRGB(20, 24, 34), 0.12)
			atmoColorTarget = horizon
			atmoDecayTarget = sl.HorizonSunRGB
			currentSkyRGB = SPACE_ATMO.Color:Lerp(horizon, bestAlpha)
			targetGlare = 0
			targetHaze = 0
			sample = table.clone(sample)
			-- Aerial perspective for terrain plus a horizon band filled with the same colour, under the
			-- thinned bottom of the scattering dome. Fades out with altitude.
			local low = (1 - sl.Altitude01) ^ 2
			sample.AtmoDensity = 0.3 * low
			sample.AtmoOffset = 0.6 * low
			sample.Brightness = 0.35 + 2.6 * sunT * math.clamp((sl.SunCosZ + 0.05) * 6, 0, 1)
		end

		if atmosphereInst then
			local dens = lerpNum(SPACE_ATMO.Density, math.clamp(sample.AtmoDensity or 0.34, 0, 0.88), bestAlpha)
			local offs = lerpNum(SPACE_ATMO.Offset, math.clamp(sample.AtmoOffset or 0.25, 0, 1), bestAlpha)
			local col = currentSkyRGB
			local decay = SPACE_ATMO.Decay:Lerp(atmoDecayTarget, bestAlpha)
			local haze = lerpNum(SPACE_ATMO.Haze, targetHaze, bestAlpha)
			-- (the fly-through mist is drawn by VolumetricCloudField: the Atmosphere's fog is lit by the
			-- starfield skybox here and turns black when thickened)
			atmosphereInst.Density = dens
			atmosphereInst.Offset = offs
			atmosphereInst.Color = col
			atmosphereInst.Decay = decay
			atmosphereInst.Glare = lerpNum(SPACE_ATMO.Glare, targetGlare, bestAlpha)
			atmosphereInst.Haze = haze
		end

		if timeOverride ~= nil then
			Lighting.GeographicLatitude = SUN_TILT_DEG
			Lighting.ClockTime = timeOverride
		else
			applySunDirection(toStarDir)
		end

		local targetBrightness = math.clamp((sample.Brightness or 2.35) * eclipseLightMul, 0.25, 3.0)
		Lighting.Brightness = lerpNum(SPACE_LIGHTING.Brightness * eclipseLightMul, targetBrightness, bestAlpha)
		Lighting.Ambient = spaceAmbient:Lerp(scaleColor(ambientRGB, lerpNum(0.35, 1.0, eclipseFactor)), bestAlpha)
		Lighting.OutdoorAmbient = spaceOutdoor:Lerp(scaleColor(outdoorRGB, lerpNum(0.32, 1.0, eclipseFactor)), bestAlpha)
		Lighting.ColorShift_Top = spaceColorShift:Lerp(directSun, bestAlpha)
		Lighting.ColorShift_Bottom = Color3.new(0, 0, 0):Lerp(scaleColor(ambientRGB, 0.42), bestAlpha)

		local targetExposure = lerpNum(0.10, -0.02, dayFactor) - (1 - eclipseFactor) * 0.22
		local baseExposure = lerpNum(0.02 - (1 - eclipseFactor) * 0.15, targetExposure, bestAlpha)
		Lighting.ExposureCompensation = math.clamp(baseExposure + opticsExposureOffset, -2.5, 2.0)

		if colorCorrection then
			local ccTint = Color3.new(1, 1, 1):Lerp(directSun:Lerp(sunsetHorizon, twilight * 0.42), 0.20)
			colorCorrection.TintColor = SPACE_CC.TintColor:Lerp(ccTint, bestAlpha)
			colorCorrection.Brightness = 0
			colorCorrection.Saturation = lerpNum(SPACE_CC.Saturation, 0.08 + twilight * 0.09, bestAlpha)
			colorCorrection.Contrast = lerpNum(SPACE_CC.Contrast, 0.06 + twilight * 0.03, bestAlpha)
		end

		if sunRaysEffect then
			local sunAlign = math.max(viewDotSun, 0)
			local rayIntensity = (0.025 + 0.13 * bestAlpha * (0.30 + 0.50 * dayFactor + 0.55 * twilight))
				* (0.22 + 0.78 * sunAlign)
				* eclipseFactor
			sunRaysEffect.Intensity = math.clamp(rayIntensity, 0, 0.22)
			sunRaysEffect.Spread = lerpNum(0.42, 0.58 + twilight * 0.24, bestAlpha)
		end

		if bloomEffect then
			-- Higher Threshold (1.28) keeps sunlit terrain crisp while stars, lava, engines & sunsets glow cinematically!
			local baseBloomIntensity = lerpNum(0.30, 0.20 + twilight * 0.12, bestAlpha) * lerpNum(0.5, 1.0, eclipseFactor)
			bloomEffect.Intensity = math.clamp(baseBloomIntensity + opticsBloomIntensityBoost, 0, 2.5)
			bloomEffect.Size = 22
			bloomEffect.Threshold = math.clamp(1.28 + opticsBloomThresholdDelta, 0.45, 2.5)
		end
	else
		-- Pure deep space or airless vacuum moon/planet: full directional starlight + crisp dark space nightside!
		currentSkyRGB = SPACE_ATMO.Color
		if atmosphereInst then
			atmosphereInst.Density = SPACE_ATMO.Density
			atmosphereInst.Offset = SPACE_ATMO.Offset
			atmosphereInst.Color = SPACE_ATMO.Color
			atmosphereInst.Decay = SPACE_ATMO.Decay
			atmosphereInst.Glare = SPACE_ATMO.Glare
			atmosphereInst.Haze = SPACE_ATMO.Haze
		end

		if timeOverride ~= nil then
			Lighting.GeographicLatitude = SUN_TILT_DEG
			Lighting.ClockTime = timeOverride
		else
			applySunDirection(toStarDir)
		end
		-- Inverse-square starlight (perceptually compressed): 1 AU = 1.5M studs
		local starDist = (starCenter - refPos).Magnitude
		local flux = math.clamp((1500000 / math.max(starDist, 1)) ^ 2, 0.12, 4)
		Lighting.Brightness = SPACE_LIGHTING.Brightness * eclipseLightMul * math.sqrt(flux)
		Lighting.Ambient = scaleColor(spaceAmbient, lerpNum(0.55, 1.0, eclipseFactor))
		Lighting.OutdoorAmbient = scaleColor(spaceOutdoor, lerpNum(0.45, 1.0, eclipseFactor))
		Lighting.ColorShift_Top = spaceColorShift
		Lighting.ColorShift_Bottom = Color3.new(0, 0, 0)
		Lighting.ExposureCompensation = math.clamp((0.02 - (1 - eclipseFactor) * 0.18) + opticsExposureOffset, -2.5, 2.0)

		if colorCorrection then
			local spaceTint = SPACE_CC.TintColor:Lerp(starChroma, 0.16)
			colorCorrection.TintColor = spaceTint
			colorCorrection.Brightness = 0
			colorCorrection.Saturation = SPACE_CC.Saturation
			colorCorrection.Contrast = SPACE_CC.Contrast
		end

		if sunRaysEffect then
			local sunAlign = math.max(viewDotSun, 0)
			sunRaysEffect.Intensity = math.clamp(0.055 * sunAlign * eclipseFactor, 0, 0.09)
			sunRaysEffect.Spread = 0.45
		end

		if bloomEffect then
			local baseBloomIntensity = 0.30 * lerpNum(0.55, 1.0, eclipseFactor)
			bloomEffect.Intensity = math.clamp(baseBloomIntensity + opticsBloomIntensityBoost, 0, 2.5)
			bloomEffect.Size = 22
			bloomEffect.Threshold = math.clamp(1.28 + opticsBloomThresholdDelta, 0.45, 2.5)
		end
	end

	-- Keep DeepSpaceSky clean (no Roblox default sun/moon discs)
	if skyInst and skyInst.CelestialBodiesShown then
		skyInst.CelestialBodiesShown = false
	end

	-- Compute HUD location & arrival/departure banner
	local starLabel = if star then string.upper((star.Name or "SOLARIS") .. " • " .. (star.Classification or "G2V")) else "SOLAR SYSTEM"
	local newLocId = "deep_space"
	local newLocName = "DEEP SPACE"
	local newLocSub = starLabel
	local newLocColor = starColor

	if nearestBody and nearestBody.IsStation and nearestBodySurfDist <= 550 then
		newLocId = nearestBody.Id or "aegis_station"
		newLocName = nearestBody.Name or "Aegis Orbital Station"
		newLocSub = "HIGH ORBIT STATION"
		newLocColor = nearestBody.BiomeColor or Color3.fromRGB(90, 210, 255)
	elseif nearestAtmoPlanet and bestAlpha >= 0.12 then
		newLocId = nearestAtmoPlanet.Id or "verdant_prime"
		newLocName = nearestAtmoPlanet.Name or "Verdant Prime"
		newLocSub = getLocationSubtitle(nearestAtmoPlanet, bestAlpha, nearestAtmoSurfDist)
		newLocColor = nearestAtmoPlanet.BiomeColor or Color3.fromRGB(64, 220, 170)
	elseif nearestBody and nearestBody.Kind ~= "Star" and nearestBodySurfDist <= math.max(360, (nearestBody.Radius or 0) * 0.55) then
		newLocId = nearestBody.Id or "body"
		newLocName = nearestBody.Name or "Unknown Body"
		newLocSub = getLocationSubtitle(nearestBody, 0, nearestBodySurfDist)
		newLocColor = nearestBody.BiomeColor or Color3.fromRGB(185, 194, 206)
	end

	if hudController then
		if hudController.SetLocation then
			hudController.SetLocation(newLocName, newLocSub, newLocColor)
		end
		if newLocId ~= currentLocationId then
			local prev = currentLocationId
			currentLocationId = newLocId
			if prev ~= nil and hudController.ShowBanner then
				if newLocId == "deep_space" then
					hudController.ShowBanner("ENTERING DEEP SPACE", starLabel, newLocColor)
				elseif nearestBody and nearestBody.IsStation and newLocId == nearestBody.Id then
					hudController.ShowBanner("APPROACHING STATION", newLocName, newLocColor)
				elseif nearestAtmoPlanet and newLocId == nearestAtmoPlanet.Id then
					hudController.ShowBanner("ENTERING ATMOSPHERE", newLocName, newLocColor)
				else
					hudController.ShowBanner("APPROACHING WORLD", newLocName, newLocColor)
				end
			end
		end
	end

	if audioController and audioController.UpdateAtmosphere then
		local activeArchetype = if nearestAtmoPlanet and bestAlpha >= 0.05 then nearestAtmoPlanet.Archetype else nil
		audioController.UpdateAtmosphere(bestAlpha, activeArchetype)
	end
end

function AtmosphereController.GetNearestPlanet(pos: Vector3): (any?, number)
	if planetRegistry and planetRegistry.GetNearestPlanet then
		return planetRegistry.GetNearestPlanet(pos)
	end
	return nil, math.huge
end

function AtmosphereController.GetCurrentBlend(): (any?, number, number)
	return nearestPlanetCache, nearestDistCache, currentAtmoAlpha
end

function AtmosphereController.GetCurrentSample(): any?
	return currentSampleCache
end

function AtmosphereController.GetSolarZenithCos(): number
	return currentCosZ
end

function AtmosphereController.GetSkyRGB(): Color3
	return currentSkyRGB
end

function AtmosphereController.GetEclipseFactor(): number
	return currentEclipseFactor
end

function AtmosphereController.SetPiloting(piloting: boolean)
	isPilotingFlag = piloting
end

function AtmosphereController.SetOpticsExposureOffset(offset: number)
	opticsExposureOffset = math.clamp(offset, -2.0, 1.5)
end

function AtmosphereController.SetOpticsBloomBoost(intensityBoost: number, thresholdDelta: number)
	opticsBloomIntensityBoost = math.clamp(intensityBoost, -0.5, 2.0)
	opticsBloomThresholdDelta = math.clamp(thresholdDelta, -0.8, 0.8)
end

function AtmosphereController.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	atmosphericScattering = deps.AtmosphericScattering
	referenceFrameController = deps.ReferenceFrameController
	starRenderer = deps.StarRenderer
	hudController = deps.HUDController
	audioController = deps.AudioController
	quadtreeRenderer = deps.PlanetQuadtreeRenderer
	testingModeController = deps.TestingModeController
	scatterRenderer = deps.AtmosphereScatterRenderer

	local sharedFolder = ReplicatedStorage:FindFirstChild("Shared")
	if not planetRegistry and sharedFolder then
		local mod = sharedFolder:FindFirstChild("PlanetRegistry")
		if mod and mod:IsA("ModuleScript") then
			planetRegistry = require(mod)
		end
	end
	if not atmosphericScattering and sharedFolder then
		local mod = sharedFolder:FindFirstChild("AtmosphericScattering")
		if mod and mod:IsA("ModuleScript") then
			atmosphericScattering = require(mod)
		end
	end

	if referenceFrameController and referenceFrameController.SetTestingModeController and testingModeController then
		referenceFrameController.SetTestingModeController(testingModeController)
	end

	ensureLightingInstances()

	if initialized then
		return
	end
	initialized = true

	-- Run right after ReferenceFrameStep and StarRenderer so star direction, eclipse, and body positions are fresh
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND_NAME)
	end)
	RunService:BindToRenderStep(RENDER_BIND_NAME, Enum.RenderPriority.First.Value + 15, function(_dt: number)
		updateAtmosphere()
	end)
end

return AtmosphereController

