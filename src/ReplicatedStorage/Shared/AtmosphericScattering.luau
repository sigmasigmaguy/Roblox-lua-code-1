--!strict
-- AtmosphericScattering.luau
-- Pillar 2: Physically Grounded Star-Atmosphere-Planet Spectral Coupling.
-- Implements Kasten-Young airmass, Beer-Lambert spectral transmittance, Rayleigh (lambda^-4),
-- Henyey-Greenstein Mie forward scattering, ozone/methane/tholin absorption, and scale height H = kT/(mg).

local Constants = require(script.Parent:WaitForChild("AstrophysicsConstants"))
local StarPhysics = require(script.Parent:WaitForChild("StarPhysics"))

local AtmosphericScattering = {}

export type StarData = StarPhysics.StarData

export type AtmosphereParams = {
	HasAtmosphere: boolean,
	SurfacePressureAtm: number,   -- 0 = vacuum, 1 = Earth, 0.008 = Mars, 1.5 = Titan, 40+ = GasGiant
	ScaleHeightKm: number,        -- H = kT/(mg)
	AtmoHeightStuds: number,      -- Outer visual/physical atmosphere height above Radius
	RayleighBeta: Vector3,        -- Scattering coeffs at (650nm, 532nm, 460nm)
	MieBeta: Vector3,             -- Aerosol/dust Mie scattering coeffs
	AbsorptionBeta: Vector3,      -- Ozone / methane / tholin absorption coeffs
	MieAnisotropyG: number,       -- Henyey-Greenstein g in [0.55, 0.88]
	CloudCoverage: number,        -- 0..1
	CloudBaseOffset: number,      -- Altitude above Radius for Layer 1
	CloudTopOffset: number,       -- Altitude above Radius for Layer 2
	CloudTintBase: Color3,        -- Intrinsic cloud composition color (white H2O, yellow H2SO4, amber CH4)
}

export type CoupledLightingSample = {
	DirectSunRGB: Color3,         -- StarSPD * Transmittance(cosZ) -> illuminates surface, clouds, ocean
	SkyZenithRGB: Color3,         -- Rayleigh + Mie overhead sky coupled to StarSPD
	SunsetHorizonRGB: Color3,     -- Twilight/horizon scatter coupled to StarSPD
	AmbientRGB: Color3,           -- Sky + ground bounce ambient
	OutdoorAmbientRGB: Color3,
	WaterTintRGB: Color3,         -- Star-coupled ocean color
	CloudTopRGB: Color3,          -- Star-coupled cloud illumination
	LimbDayRGB: Color3,           -- Orbital Fresnel limb sunlit color
	LimbTerminatorRGB: Color3,    -- Orbital twilight band color
	SunAltitudeRad: number,       -- asin(cosZ)
	MappedClockTime: number,      -- Roblox Lighting.ClockTime aligned to true solar zenith!
	AtmoDensity: number,          -- Roblox Lighting.Atmosphere.Density
	AtmoOffset: number,
	AtmoGlare: number,
	AtmoHaze: number,
	Brightness: number,
	DayFactor: number,            -- 0 (deep night) .. 1 (full day)
	TwilightFactor: number,       -- peaks at sunset/sunrise terminator
}

local FOUR_PI = 4.0 * math.pi

local function smoothstep(edge0: number, edge1: number, x: number): number
	if edge1 == edge0 then
		return if x >= edge1 then 1 else 0
	end
	local t = math.clamp((x - edge0) / (edge1 - edge0), 0, 1)
	return t * t * (3 - 2 * t)
end

local function vecMul(a: Vector3, b: Vector3): Vector3
	return Vector3.new(a.X * b.X, a.Y * b.Y, a.Z * b.Z)
end

local function vecExpNeg(tau: Vector3): Vector3
	return Vector3.new(
		math.exp(-math.max(tau.X, 0)),
		math.exp(-math.max(tau.Y, 0)),
		math.exp(-math.max(tau.Z, 0))
	)
end

local function vecToColor3(v: Vector3): Color3
	return Color3.new(
		math.clamp(v.X, 0, 1),
		math.clamp(v.Y, 0, 1),
		math.clamp(v.Z, 0, 1)
	)
end

local function color3ToVec(c: Color3): Vector3
	return Vector3.new(c.R, c.G, c.B)
end

-- Soft Reinhard tone-mapping so bright scattering never clips harshly to white
local function toneMapVec(v: Vector3, exposure: number): Vector3
	local r = math.max(v.X * exposure, 0)
	local g = math.max(v.Y * exposure, 0)
	local b = math.max(v.Z * exposure, 0)
	return Vector3.new(
		r / (1.0 + r * 0.45),
		g / (1.0 + g * 0.45),
		b / (1.0 + b * 0.45)
	)
end

-- Kasten-Young (1989) optical airmass approximation
function AtmosphericScattering.ComputeAirmass(cosZ: number): number
	local mu = math.max(cosZ, 0.0)
	local denom = mu + 0.14 * math.pow(math.max(mu * 90.0 + 3.885, 0.5), -1.253)
	return math.clamp(1.0 / math.max(denom, 1e-4), 1.0, 28.0)
end

-- Henyey-Greenstein Mie phase function
function AtmosphericScattering.HenyeyGreensteinPhase(cosTheta: number, g: number): number
	local gClamped = math.clamp(g, -0.95, 0.95)
	local g2 = gClamped * gClamped
	local denom = math.max(1.0 + g2 - 2.0 * gClamped * math.clamp(cosTheta, -1, 1), 1e-4)
	return (1.0 - g2) / (FOUR_PI * math.pow(denom, 1.5))
end

-- Real physical scale height H = k * T / (m * g) in km
local function computeScaleHeightKm(tempK: number, gravityStuds: number, meanMolMassAMU: number): number
	local gSI = math.max((gravityStuds / Constants.GRAV_EARTH) * Constants.GRAV_EARTH_SI, 0.5)
	local mKg = math.max(meanMolMassAMU, 2.0) * Constants.AMU_KG
	local hMeters = (Constants.BOLTZMANN_K * math.max(tempK, 40)) / (mKg * gSI)
	return math.clamp(hMeters / 1000.0, 1.5, 95.0)
end

-- Builds physically grounded atmospheric scattering & cloud presets per planetary/lunar archetype
function AtmosphericScattering.BuildPresetForBody(
	archetype: string,
	tempK: number,
	gravity: number,
	seed: number
): AtmosphereParams
	local rng = Random.new(math.floor(seed * 100) + #archetype * 97)
	local jitter = rng:NextNumber(0.92, 1.08)

	if archetype == "Terrestrial" then
		-- Classic N2/O2 Rayleigh (lambda^-4 -> 1 : 2.33 : 5.71) + gentle Chappuis ozone absorption
		-- Blue daytime sky, vivid crimson-orange sunset under G2V; shifts authentically under M/B stars!
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 1.0,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 28.97),
			AtmoHeightStuds = 160,
			RayleighBeta = Vector3.new(0.058, 0.135, 0.331),
			MieBeta = Vector3.new(0.022, 0.024, 0.028),
			AbsorptionBeta = Vector3.new(0.0065, 0.0188, 0.0008),
			MieAnisotropyG = 0.76,
			CloudCoverage = 0.48,
			CloudBaseOffset = 68,
			CloudTopOffset = 94,
			CloudTintBase = Color3.fromRGB(244, 248, 254),
		}
	elseif archetype == "Oceanic" then
		-- Humid marine N2/O2/H2O world: vivid sapphire zenith, dense convective cloud belts
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 1.25 * jitter,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 27.5),
			AtmoHeightStuds = 175,
			RayleighBeta = Vector3.new(0.052, 0.145, 0.368),
			MieBeta = Vector3.new(0.030, 0.036, 0.044),
			AbsorptionBeta = Vector3.new(0.008, 0.016, 0.001),
			MieAnisotropyG = 0.78,
			CloudCoverage = 0.58,
			CloudBaseOffset = 64,
			CloudTopOffset = 92,
			CloudTintBase = Color3.fromRGB(238, 246, 254),
		}
	elseif archetype == "SuperEarth" then
		-- Dense humid atmosphere with elevated pressure & teal-sapphire twilight scatter
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 1.65 * jitter,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 29.8),
			AtmoHeightStuds = 160,
			RayleighBeta = Vector3.new(0.054, 0.162, 0.340),
			MieBeta = Vector3.new(0.034, 0.040, 0.038),
			AbsorptionBeta = Vector3.new(0.012, 0.020, 0.004),
			MieAnisotropyG = 0.75,
			CloudCoverage = 0.54,
			CloudBaseOffset = 66,
			CloudTopOffset = 96,
			CloudTintBase = Color3.fromRGB(234, 248, 244),
		}
	elseif archetype == "Desert" then
		-- Mars-like thin CO2 + ferric oxide dust: butterscotch daytime sky & iconic steel-blue Mie sunset!
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 0.16 * jitter, -- Visually scaled optical depth for dramatic butterscotch/blue sunset
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 43.3),
			AtmoHeightStuds = 165,
			RayleighBeta = Vector3.new(0.018, 0.042, 0.095),
			MieBeta = Vector3.new(0.210, 0.135, 0.068),
			AbsorptionBeta = Vector3.new(0.014, 0.052, 0.155),
			MieAnisotropyG = 0.82,
			CloudCoverage = 0.14,
			CloudBaseOffset = 54,
			CloudTopOffset = 82,
			CloudTintBase = Color3.fromRGB(234, 194, 156),
		}
	elseif archetype == "HazyAtmospheric" then
		-- Titan-like dense N2/CH4 + organic tholin smog: thick golden-amber haze!
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 1.50 * jitter,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 27.8),
			AtmoHeightStuds = 125,
			RayleighBeta = Vector3.new(0.048, 0.088, 0.175),
			MieBeta = Vector3.new(0.185, 0.138, 0.062),
			AbsorptionBeta = Vector3.new(0.024, 0.125, 0.365),
			MieAnisotropyG = 0.72,
			CloudCoverage = 0.74,
			CloudBaseOffset = 34,
			CloudTopOffset = 56,
			CloudTintBase = Color3.fromRGB(236, 184, 98),
		}
	elseif archetype == "Volcanic" or archetype == "VolcanicSulfur" then
		-- SO2 + volcanic ash haze: hazy amber-ochre sky, sulfurous cloud decks
		local isMoon = (archetype == "VolcanicSulfur")
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = (if isMoon then 0.18 else 0.65) * jitter,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 62.0),
			AtmoHeightStuds = if isMoon then 85 else 165,
			RayleighBeta = Vector3.new(0.065, 0.092, 0.115),
			MieBeta = Vector3.new(0.165, 0.118, 0.048),
			AbsorptionBeta = Vector3.new(0.022, 0.068, 0.215),
			MieAnisotropyG = 0.70,
			CloudCoverage = if isMoon then 0.22 else 0.40,
			CloudBaseOffset = if isMoon then 26 else 52,
			CloudTopOffset = if isMoon then 44 else 78,
			CloudTintBase = Color3.fromRGB(224, 190, 112),
		}
	elseif archetype == "Cryogenic" then
		-- Crisp cold N2/CH4 frost atmosphere: pale ice-cyan sky, high diamond-dust Mie glare
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 0.32 * jitter,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 28.0),
			AtmoHeightStuds = 175,
			RayleighBeta = Vector3.new(0.042, 0.128, 0.275),
			MieBeta = Vector3.new(0.036, 0.045, 0.056),
			AbsorptionBeta = Vector3.new(0.045, 0.015, 0.004),
			MieAnisotropyG = 0.84,
			CloudCoverage = 0.26,
			CloudBaseOffset = 54,
			CloudTopOffset = 82,
			CloudTintBase = Color3.fromRGB(216, 236, 250),
		}
	elseif archetype == "GasGiant" then
		-- Deep H2/He/NH3 upper envelope: warm golden-ochre bands & subtle Rayleigh upper sheen
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 42.0,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 2.3),
			AtmoHeightStuds = 460,
			RayleighBeta = Vector3.new(0.068, 0.115, 0.220),
			MieBeta = Vector3.new(0.140, 0.110, 0.072),
			AbsorptionBeta = Vector3.new(0.018, 0.045, 0.110),
			MieAnisotropyG = 0.74,
			CloudCoverage = 0.88,
			CloudBaseOffset = 75,
			CloudTopOffset = 135,
			CloudTintBase = Color3.fromRGB(238, 208, 168),
		}
	elseif archetype == "IceGiant" then
		-- Deep H2/He/CH4 envelope: strong red methane absorption -> electric azure-cyan sky & limb!
		return {
			HasAtmosphere = true,
			SurfacePressureAtm = 36.0,
			ScaleHeightKm = computeScaleHeightKm(tempK, gravity, 2.6),
			AtmoHeightStuds = 380,
			RayleighBeta = Vector3.new(0.044, 0.148, 0.355),
			MieBeta = Vector3.new(0.028, 0.052, 0.076),
			AbsorptionBeta = Vector3.new(0.245, 0.068, 0.010),
			MieAnisotropyG = 0.76,
			CloudCoverage = 0.45,
			CloudBaseOffset = 65,
			CloudTopOffset = 115,
			CloudTintBase = Color3.fromRGB(190, 232, 255),
		}
	end

	-- Airless / Vacuum worlds: Barren, CrateredRocky, CryovolcanicIcy, CapturedIrregular, Station
	return {
		HasAtmosphere = false,
		SurfacePressureAtm = 0.0,
		ScaleHeightKm = 0.0,
		AtmoHeightStuds = 0.0,
		RayleighBeta = Vector3.zero,
		MieBeta = Vector3.zero,
		AbsorptionBeta = Vector3.zero,
		MieAnisotropyG = 0.65,
		CloudCoverage = 0.0,
		CloudBaseOffset = 0.0,
		CloudTopOffset = 0.0,
		CloudTintBase = Color3.new(1, 1, 1),
	}
end

-- Evaluates full physically coupled surface & sky lighting given live star SPD, solar zenith, view angle, and altitude
function AtmosphericScattering.EvaluateAtSurface(
	star: StarData,
	atmo: AtmosphereParams,
	cosZ: number,
	viewDotSun: number,
	altitude01: number
): CoupledLightingSample
	local clampedCosZ = math.clamp(cosZ, -1, 1)
	local alt01 = math.clamp(altitude01, 0, 1)
	local sunAltRad = math.asin(clampedCosZ)

	-- Map true solar altitude smoothly to Roblox Lighting.ClockTime:
	-- cosZ = -1 -> 0.5 (midnight), cosZ = 0 -> 6.0 (sunrise/sunset horizon), cosZ = +1 -> 12.2 (high noon)
	local mappedClockTime = math.clamp(6.0 + (sunAltRad / (math.pi * 0.5)) * 6.2, 0.5, 12.5)
	local dayFactor = smoothstep(-0.14, 0.24, clampedCosZ)
	local twilightFactor = math.exp(-math.pow((clampedCosZ - 0.02) / 0.22, 2))

	local spd = star.SPD

	-- Vacuum world fast path: zero scattering, crisp direct Star.SPD illumination, dark starry sky
	if not atmo.HasAtmosphere or atmo.SurfacePressureAtm <= 1e-4 then
		local directCol = vecToColor3(spd)
		local ambVec = spd * (0.08 + 0.14 * dayFactor) + Vector3.new(0.05, 0.06, 0.10)
		return {
			DirectSunRGB = directCol,
			SkyZenithRGB = Color3.fromRGB(8, 11, 22),
			SunsetHorizonRGB = Color3.fromRGB(12, 16, 28),
			AmbientRGB = vecToColor3(ambVec),
			OutdoorAmbientRGB = vecToColor3(ambVec * 1.35),
			WaterTintRGB = vecToColor3(vecMul(spd, Vector3.new(0.14, 0.42, 0.72))),
			CloudTopRGB = directCol,
			LimbDayRGB = Color3.fromRGB(16, 20, 34),
			LimbTerminatorRGB = Color3.fromRGB(10, 12, 22),
			SunAltitudeRad = sunAltRad,
			MappedClockTime = mappedClockTime,
			AtmoDensity = 0.0,
			AtmoOffset = 0.0,
			AtmoGlare = 0.0,
			AtmoHaze = 0.0,
			Brightness = 0.65 + 1.85 * dayFactor,
			DayFactor = dayFactor,
			TwilightFactor = twilightFactor,
		}
	end

	-- 1. Kasten-Young Airmass & Beer-Lambert Spectral Transmittance
	local airmass = AtmosphericScattering.ComputeAirmass(clampedCosZ)
	local pressureScale = math.clamp(math.pow(math.max(atmo.SurfacePressureAtm, 0.04), 0.34), 0.35, 2.2)
		* (1.0 - alt01 * 0.80)

	local totalExtinction = atmo.RayleighBeta + atmo.MieBeta * 0.85 + atmo.AbsorptionBeta * 0.65
	local tau = totalExtinction * (airmass * pressureScale)
	local transmittance = vecExpNeg(tau)

	-- Direct sun light reaching the surface / clouds / ocean (Star.SPD * exp(-tau))
	local directSunVec = vecMul(spd, transmittance)

	-- 2. Zenith Rayleigh & Mie Sky Scatter (coupled to Star.SPD)
	local tauZenith = totalExtinction * (1.25 * pressureScale)
	local scatterFraction = Vector3.new(
		1.0 - math.exp(-tauZenith.X),
		1.0 - math.exp(-tauZenith.Y),
		1.0 - math.exp(-tauZenith.Z)
	)
	local rayleighNorm = atmo.RayleighBeta / math.max(atmo.RayleighBeta.X + atmo.RayleighBeta.Y + atmo.RayleighBeta.Z, 1e-4)
	local mieNorm = atmo.MieBeta / math.max(atmo.MieBeta.X + atmo.MieBeta.Y + atmo.MieBeta.Z, 1e-4)

	local rayleighWeight = (atmo.RayleighBeta.X + atmo.RayleighBeta.Y + atmo.RayleighBeta.Z)
	local mieWeight = (atmo.MieBeta.X + atmo.MieBeta.Y + atmo.MieBeta.Z)
	local totalScatterWeight = math.max(rayleighWeight + mieWeight, 1e-4)
	local rayleighShare = rayleighWeight / totalScatterWeight
	local mieShare = mieWeight / totalScatterWeight

	-- Absorption tint shapes overhead sky (e.g., Mars absorbs blue dust; Titan absorbs blue tholin; Neptune absorbs red CH4)
	local zenithAbsorb = vecExpNeg(atmo.AbsorptionBeta * (1.8 * pressureScale))
	local rayleighSkyVec = vecMul(vecMul(spd, rayleighNorm), scatterFraction) * (2.6 * rayleighShare)
	local mieSkyVec = vecMul(vecMul(spd, mieNorm), scatterFraction) * (1.9 * mieShare)
	local skyZenithRaw = vecMul(rayleighSkyVec + mieSkyVec, zenithAbsorb)

	-- Night sky floor (faint starlight + airglow)
	local nightFloor = Vector3.new(0.028, 0.038, 0.072)
	local skyZenithVec = toneMapVec(skyZenithRaw * (0.20 + 0.85 * dayFactor) + nightFloor * (1.0 - dayFactor), 1.45)

	-- 3. Sunset / Twilight Horizon Scatter (Rayleigh red sunset vs Mars blue forward-Mie sunset vs Titan amber)
	local horizonAirmass = math.min(airmass * 1.45, 22.0)
	local tauHorizon = totalExtinction * (horizonAirmass * pressureScale * 0.58)
	local horizonTrans = vecExpNeg(tauHorizon)
	local miePhase = AtmosphericScattering.HenyeyGreensteinPhase(viewDotSun, atmo.MieAnisotropyG)
	local forwardBoost = math.clamp(miePhase * 4.2, 0.08, 3.2)

	-- Detect Mars-like dust-dominated atmosphere (Mie >> Rayleigh and red-dominant Mie) for authentic blue forward-Mie sunset!
	local isDustDominated = (mieShare > 0.58) and (atmo.MieBeta.X > atmo.MieBeta.Z * 1.8)
		and (atmo.AbsorptionBeta.Z < 0.25)

	local sunsetRaw: Vector3
	if isDustDominated then
		-- Forward-scattered fine dust produces a cool steel-blue halo near the setting sun,
		-- while dust away from the sun stays warm ochre-amber, still spectrally coupled to Star.SPD!
		local sunForwardMask = smoothstep(0.15, 0.85, viewDotSun)
		local blueSunsetScatter = vecMul(spd, Vector3.new(0.32, 0.56, 0.92)) * (0.85 + 0.65 * forwardBoost)
		local dustyHorizon = vecMul(spd, Vector3.new(0.95, 0.54, 0.26)) * (0.70 + 0.35 * horizonTrans.X)
		sunsetRaw = dustyHorizon:Lerp(blueSunsetScatter, sunForwardMask * 0.78)
	else
		-- Rayleigh extinction removes blue along the long slant path -> Star.SPD * horizonTrans glows crimson-gold!
		-- Under a B-star (blue-heavy SPD), residual blue + red creates electric magenta-violet sunsets!
		-- Under an M-dwarf (red-heavy SPD), sunsets deepen into rich blood-crimson!
		local slantSun = vecMul(spd, horizonTrans)
		local forwardMieGlow = vecMul(slantSun, mieNorm + Vector3.new(0.35, 0.22, 0.14)) * (0.45 + 0.55 * forwardBoost)
		sunsetRaw = slantSun * 1.35 + forwardMieGlow * 0.55
	end

	local sunsetHorizonVec = toneMapVec(
		sunsetRaw * (0.22 + 0.95 * math.max(twilightFactor, dayFactor * 0.65)) + nightFloor * (1.0 - dayFactor),
		1.35
	)

	-- 4. Surface Ambient, Ocean & Cloud Top Coupling
	local ambientVec = skyZenithVec * (0.26 + 0.24 * dayFactor)
		+ sunsetHorizonVec * (0.18 * twilightFactor)
		+ directSunVec * (0.10 * dayFactor)
		+ Vector3.new(0.04, 0.05, 0.08)

	local outdoorAmbientVec = skyZenithVec * (0.38 + 0.22 * dayFactor)
		+ directSunVec * (0.28 * dayFactor)
		+ sunsetHorizonVec * (0.22 * twilightFactor)
		+ Vector3.new(0.05, 0.06, 0.09)

	-- Water absorbs red deeply and reflects star-coupled sky + direct sun
	local waterBase = Vector3.new(0.08, 0.36, 0.64)
	local waterTintVec = toneMapVec(
		vecMul(waterBase, spd) * (0.55 + 0.55 * dayFactor) + skyZenithVec * 0.38,
		1.25
	)

	-- Clouds inherit intrinsic composition tint * direct sun transmittance + twilight crimson/gold tops!
	local cloudBase = color3ToVec(atmo.CloudTintBase)
	local cloudSunLight = directSunVec * (0.72 * dayFactor) + sunsetHorizonVec * (0.58 * twilightFactor)
		+ skyZenithVec * (0.24 * dayFactor) + nightFloor * 0.55
	local cloudTopVec = toneMapVec(vecMul(cloudBase, cloudSunLight), 1.30)

	-- Orbital limb preview colors
	local limbDayVec = toneMapVec(vecMul(spd, rayleighNorm * 1.45 + mieNorm * 0.55) * zenithAbsorb, 1.35)
	local limbTermVec = toneMapVec(sunsetRaw * 1.25, 1.35)

	-- Roblox Lighting.Atmosphere parameters scaled by pressure, altitude & twilight
	local altFade = 1.0 - smoothstep(0.15, 0.98, alt01)
	local baseDensity = math.clamp(0.18 + math.log(1.0 + atmo.SurfacePressureAtm) * 0.26, 0.16, 0.62)
	local atmoDensity = baseDensity * altFade * (0.62 + 0.38 * dayFactor)
	local atmoOffset = math.clamp(0.22 + (1.0 - dayFactor) * 0.18 + twilightFactor * 0.16, 0.12, 0.58)
	local atmoGlare = math.clamp((0.28 + atmo.MieAnisotropyG * 0.45) * (0.45 + 0.55 * twilightFactor) * dayFactor * altFade, 0, 1.2)
	local atmoHaze = math.clamp((1.15 + mieShare * 2.4 + twilightFactor * 1.35) * altFade, 0, 5.5)
	local brightness = 0.55 + 2.15 * dayFactor + 0.35 * twilightFactor

	return {
		DirectSunRGB = vecToColor3(toneMapVec(directSunVec, 1.25)),
		SkyZenithRGB = vecToColor3(skyZenithVec),
		SunsetHorizonRGB = vecToColor3(sunsetHorizonVec),
		AmbientRGB = vecToColor3(ambientVec),
		OutdoorAmbientRGB = vecToColor3(outdoorAmbientVec),
		WaterTintRGB = vecToColor3(waterTintVec),
		CloudTopRGB = vecToColor3(cloudTopVec),
		LimbDayRGB = vecToColor3(limbDayVec),
		LimbTerminatorRGB = vecToColor3(limbTermVec),
		SunAltitudeRad = sunAltRad,
		MappedClockTime = mappedClockTime,
		AtmoDensity = atmoDensity,
		AtmoOffset = atmoOffset,
		AtmoGlare = atmoGlare,
		AtmoHaze = atmoHaze,
		Brightness = brightness,
		DayFactor = dayFactor,
		TwilightFactor = twilightFactor,
	}
end

-- Evaluates per-vertex color & alpha for orbital atmosphere shells (Fresnel limb + twilight terminator + star coupling)
function AtmosphericScattering.EvaluateOrbitalShellVertex(
	star: StarData,
	atmo: AtmosphereParams,
	normalDir: Vector3,
	viewDir: Vector3,
	toStarDir: Vector3,
	isOuterShell: boolean
): (Color3, number)
	if not atmo.HasAtmosphere or atmo.SurfacePressureAtm <= 1e-4 then
		return Color3.new(0, 0, 0), 0
	end

	local ndotl = normalDir:Dot(toStarDir)
	local ndotv = math.clamp(math.abs(normalDir:Dot(viewDir)), 0, 1)

	-- Fresnel limb intensification (strong peak at grazing planetary horizon!)
	local fresnelPow = if isOuterShell then 2.8 else 1.75
	local fresnel = math.pow(1.0 - ndotv, fresnelPow)

	-- Smooth sunlit hemisphere & glowing twilight terminator band
	local dayMask = smoothstep(-0.22, 0.32, ndotl)
	local termMask = math.exp(-math.pow((ndotl - 0.02) / 0.25, 2))
	local nightMask = 1.0 - dayMask

	local spd = star.SPD
	local rSum = math.max(atmo.RayleighBeta.X + atmo.RayleighBeta.Y + atmo.RayleighBeta.Z, 1e-4)
	local mSum = math.max(atmo.MieBeta.X + atmo.MieBeta.Y + atmo.MieBeta.Z, 1e-4)
	local totalW = math.max(rSum + mSum, 1e-4)
	local rShare = rSum / totalW
	local mShare = mSum / totalW

	local rayNorm = atmo.RayleighBeta / rSum
	local mieNorm = atmo.MieBeta / mSum
	local absorbTint = vecExpNeg(atmo.AbsorptionBeta * 1.45)

	-- Sunlit limb scatter coupled to Star.SPD
	local dayScatter = vecMul(vecMul(spd, rayNorm * (1.55 * rShare) + mieNorm * (1.15 * mShare)), absorbTint)

	-- Long slant path at twilight terminator reddens Rayleigh atmospheres & produces dust glow
	local slantTau = (atmo.RayleighBeta + atmo.MieBeta * 0.75 + atmo.AbsorptionBeta * 0.55) * 3.8
	local slantTrans = vecExpNeg(slantTau)
	local termScatter = vecMul(spd, slantTrans) * 1.55

	-- Forward Mie halo when viewing near eclipse / backlit limb
	local viewSunCos = math.clamp((-viewDir):Dot(toStarDir), -1, 1)
	local backlitBoost = smoothstep(0.35, 0.98, viewSunCos) * fresnel

	local finalVec = dayScatter * (dayMask * (0.55 + 0.85 * fresnel))
		+ termScatter * (termMask * (0.75 + 0.95 * fresnel))
		+ (termScatter + dayScatter * 0.4) * (backlitBoost * 0.9)
		+ dayScatter * (nightMask * 0.04 * fresnel)

	local col = vecToColor3(toneMapVec(finalVec, 1.40))

	local pressureFactor = math.clamp(math.pow(math.max(atmo.SurfacePressureAtm, 0.06), 0.28), 0.45, 1.35)
	local baseAlpha: number
	if isOuterShell then
		baseAlpha = (fresnel * 0.78 + backlitBoost * 0.35) * (dayMask * 0.85 + termMask * 0.65 + 0.05) * pressureFactor
		baseAlpha = math.clamp(baseAlpha, 0, 0.82)
	else
		baseAlpha = (0.14 + fresnel * 0.72) * (dayMask * 0.88 + termMask * 0.72 + 0.04) * pressureFactor
		baseAlpha = math.clamp(baseAlpha, 0, 0.90)
	end

	return col, baseAlpha
end

-- Couples intrinsic planetary terrain/ocean albedo to host star SPD & atmospheric zenith transmittance
function AtmosphericScattering.CoupleSurfaceAlbedo(
	albedo: Color3,
	star: StarData,
	atmo: AtmosphereParams,
	ndotl: number
): Color3
	local spd = star.SPD
	local filterVec = spd
	if atmo.HasAtmosphere and atmo.SurfacePressureAtm > 1e-4 then
		local pScale = math.clamp(math.pow(atmo.SurfacePressureAtm, 0.25), 0.35, 1.5)
		local airmass = AtmosphericScattering.ComputeAirmass(math.clamp(ndotl, 0.05, 1.0))
		local tau = (atmo.RayleighBeta * 0.45 + atmo.MieBeta * 0.35 + atmo.AbsorptionBeta * 0.40) * (airmass * pScale * 0.35)
		filterVec = vecMul(spd, vecExpNeg(tau))
		local maxC = math.max(filterVec.X, filterVec.Y, filterVec.Z, 1e-4)
		filterVec = filterVec / maxC
	end

	-- Blend 52% physical spectral shift with neutral white so surfaces keep crisp PBR contrast
	-- while unmistakably shifting warm/crimson under M-dwarfs or sapphire/cool under B-stars!
	local coupledR = albedo.R * (0.48 + 0.52 * filterVec.X)
	local coupledG = albedo.G * (0.48 + 0.52 * filterVec.Y)
	local coupledB = albedo.B * (0.48 + 0.52 * filterVec.Z)
	return Color3.new(
		math.clamp(coupledR, 0, 1),
		math.clamp(coupledG, 0, 1),
		math.clamp(coupledB, 0, 1)
	)
end

return AtmosphericScattering

