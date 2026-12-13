--!strict
-- SystemGenerator.luau
-- Pillars 1, 3, 6, 7: Deterministic Seeded Solar System Generator.
-- Generates Host Star (O-M), 8 diverse planets across all 9 archetypes, hierarchical moons
-- across all 5 moon archetypes (respecting Roche limit, Hill sphere, tidal locking & heating),
-- Aegis Orbital Station, planetary rings, and Main Asteroid Belt configuration.

local Constants = require(script.Parent:WaitForChild("AstrophysicsConstants"))
local StarPhysics = require(script.Parent:WaitForChild("StarPhysics"))
local AtmosphericScattering = require(script.Parent:WaitForChild("AtmosphericScattering"))
local OrbitalMechanics = require(script.Parent:WaitForChild("OrbitalMechanics"))

local SystemGenerator = {}

export type StarData = StarPhysics.StarData
export type AtmosphereParams = AtmosphericScattering.AtmosphereParams
export type OrbitalElements = OrbitalMechanics.OrbitalElements
export type BodyKinematicState = OrbitalMechanics.BodyKinematicState

export type CelestialBody = {
	-- Identity & Backward-Compatible Fields
	Id: string,
	Name: string,
	Description: string,
	Kind: string, -- "Planet" | "Moon" | "Station"
	Archetype: string,
	ParentId: string?,
	IsSpherical: boolean,
	IsStation: boolean,
	IsLandable: boolean,

	-- Live Orbital Kinematics (updated every frame by PlanetRegistry.StepOrbits)
	Center: Vector3,
	Velocity: Vector3,
	WorldCF: CFrame,
	SpinAngle: number,
	KinematicState: BodyKinematicState?,
	Orbit: OrbitalElements,

	-- Geometry & Physical Dimensions
	Radius: number,
	OceanRadius: number,
	MaxElevation: number,
	StarterPlateauRadius: number?,
	SurfaceY: number,
	PlayableRadius: number,
	OuterAtmosphere: number,
	InnerAtmosphere: number,
	GravityRadius: number,
	HillRadius: number,
	SurfaceGravity: number,
	GravityMultiplier: number,
	Oblateness: number,

	-- Rotation & Axial Tilt
	AxialTiltDeg: number,
	TiltCF: CFrame,
	RotationPeriod: number,
	InitialSpin: number,
	TidallyLocked: boolean,

	-- Astrophysics & Climate
	Seed: number,
	MassEarth: number,
	MuLocal: number,
	StellarFlux: number,
	EquilibriumTempK: number,
	SurfaceTempK: number,
	TidalHeatingK: number,

	-- Surface, Ocean & Appearance
	HasOcean: boolean,
	OceanColor: Color3,
	OceanDeepColor: Color3,
	BiomeColor: Color3,
	AtmosphereShellColor: Color3,
	AtmosphereOuterColor: Color3,
	AtmosphereParams: AtmosphereParams,

	-- Backward-Compatible Legacy Lighting/Atmo Snapshots
	Atmosphere: {
		Density: number,
		Offset: number,
		Color: Color3,
		Decay: Color3,
		Glare: number,
		Haze: number,
	},
	Lighting: {
		Brightness: number,
		Ambient: Color3,
		OutdoorAmbient: Color3,
		ClockTime: number,
	},

	-- Rings, Moons & Gameplay Metadata
	HasRings: boolean,
	RingInnerRadius: number?,
	RingOuterRadius: number?,
	RingColorA: Color3?,
	RingColorB: Color3?,
	RingTiltCF: CFrame?,
	MoonIds: { string },
	LocalSpawnDir: Vector3?,
	SpawnPosition: Vector3,
	RewardUnits: number,
}

export type AsteroidBeltConfig = {
	InnerRadius: number,
	OuterRadius: number,
	Count: number,
	Seed: number,
	VerticalThickness: number,
	Center: Vector3,
	MuStar: number,
	RingletParentIds: { string },
	RingletCount: number,
}

export type GeneratedSystem = {
	Seed: number,
	ForcedStarClass: string?,
	Star: StarData,
	Bodies: { [string]: CelestialBody },
	Order: { string },
	AsteroidBeltConfig: AsteroidBeltConfig,
}

local PLANET_NAME_SYLLABLES_A = {
	"Pyro", "Ares", "Pela", "Jovi", "Azur", "Bore", "Vesp", "Cind",
	"Kael", "Nere", "Orph", "Sola", "Thal", "Xylo", "Zeph", "Kryo",
}
local PLANET_NAME_SYLLABLES_B = {
	"clast", "ia", "gia", "an", "ea", "alis", "era", "on",
	"is", "os", "ara", "une", "oria", "ix", "ion", "es",
}
local ROMAN_NUMERALS = { "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X" }

local MOON_NAMES = {
	"Selene", "Phobor", "Nereid", "Io", "Europa", "Titanis", "Tritona",
	"Obera", "Mirand", "Encel", "Rhea", "Dione", "Callix", "Charis", "Vesta", "Iapeta",
}

local ARCHETYPE_ALBEDO: { [string]: number } = {
	Terrestrial = 0.30,
	Oceanic = 0.24,
	Desert = 0.25,
	Volcanic = 0.14,
	Cryogenic = 0.62,
	Barren = 0.12,
	SuperEarth = 0.28,
	GasGiant = 0.42,
	IceGiant = 0.38,
	CrateredRocky = 0.12,
	CryovolcanicIcy = 0.68,
	VolcanicSulfur = 0.45,
	HazyAtmospheric = 0.22,
	CapturedIrregular = 0.08,
}

local ARCHETYPE_GREENHOUSE_K: { [string]: number } = {
	Terrestrial = 33,
	Oceanic = 38,
	Desert = 8,
	Volcanic = 140,
	Cryogenic = 4,
	Barren = 0,
	SuperEarth = 48,
	GasGiant = 45,
	IceGiant = 20,
	CrateredRocky = 0,
	CryovolcanicIcy = 0,
	VolcanicSulfur = 22,
	HazyAtmospheric = 18,
	CapturedIrregular = 0,
}

local ARCHETYPE_BIOME_COLOR: { [string]: Color3 } = {
	Terrestrial = Color3.fromRGB(58, 178, 138),
	Oceanic = Color3.fromRGB(36, 168, 214),
	Desert = Color3.fromRGB(214, 126, 76),
	Volcanic = Color3.fromRGB(238, 94, 42),
	Cryogenic = Color3.fromRGB(168, 224, 248),
	Barren = Color3.fromRGB(152, 146, 142),
	SuperEarth = Color3.fromRGB(48, 198, 164),
	GasGiant = Color3.fromRGB(224, 176, 122),
	IceGiant = Color3.fromRGB(78, 164, 242),
	CrateredRocky = Color3.fromRGB(172, 170, 166),
	CryovolcanicIcy = Color3.fromRGB(196, 224, 240),
	VolcanicSulfur = Color3.fromRGB(232, 206, 78),
	HazyAtmospheric = Color3.fromRGB(224, 168, 76),
	CapturedIrregular = Color3.fromRGB(134, 124, 118),
}

local function computeClimate(star: StarData, orbitStuds: number, archetype: string, tidalHeatingK: number): (number, number, number)
	-- orbitStuds is authored in legacy compact units; star.AUToStuds is in final (rescaled) units
	local aAU = math.max(orbitStuds * Constants.ORBIT_SCALE / math.max(star.AUToStuds, 1), 0.05)
	local stellarFlux = star.LuminositySolar / (aAU * aAU)
	local bondAlbedo = ARCHETYPE_ALBEDO[archetype] or 0.25
	local tEq = 278.0 * math.pow(math.max(stellarFlux * (1.0 - bondAlbedo), 0.002), 0.25)
	local tSurf = tEq + (ARCHETYPE_GREENHOUSE_K[archetype] or 0) + tidalHeatingK
	return stellarFlux, math.floor(tEq + 0.5), math.floor(tSurf + 0.5)
end

local function makeBody(cfg: {
	Id: string,
	Name: string,
	Description: string,
	Kind: string,
	Archetype: string,
	ParentId: string?,
	Star: StarData,
	Orbit: OrbitalElements,
	EffectiveStarDist: number,
	Radius: number,
	MaxElevation: number,
	StarterPlateauRadius: number?,
	SurfaceGravity: number,
	HillRadius: number,
	GravityRadius: number,
	AxialTiltDeg: number,
	TiltCF: CFrame?,
	RotationPeriod: number,
	InitialSpin: number,
	TidallyLocked: boolean,
	Oblateness: number,
	MassEarth: number,
	MuLocal: number,
	TidalHeatingK: number,
	Seed: number,
	HasOcean: boolean,
	OceanColor: Color3?,
	OceanDeepColor: Color3?,
	IsLandable: boolean,
	HasRings: boolean?,
	RingInnerRadius: number?,
	RingOuterRadius: number?,
	RingColorA: Color3?,
	RingColorB: Color3?,
	LocalSpawnDir: Vector3?,
	RewardUnits: number,
}): CelestialBody
	local isStation = (cfg.Kind == Constants.BODY_KINDS.Station)
	local stellarFlux, tEq, tSurf = computeClimate(cfg.Star, cfg.EffectiveStarDist, cfg.Archetype, cfg.TidalHeatingK)

	local atmoParams = AtmosphericScattering.BuildPresetForBody(
		if isStation then "Station" else cfg.Archetype,
		tSurf,
		cfg.SurfaceGravity,
		cfg.Seed
	)

	-- (Legacy 985-stud single-mesh cap removed: worlds are now rendered through the scaled-space /
	-- floating-origin pipeline, and the final rescale pass sets physical atmosphere thickness.)

	local outerAtmo = if atmoParams.HasAtmosphere then (cfg.Radius + atmoParams.AtmoHeightStuds) else 0
	local innerAtmo = if atmoParams.HasAtmosphere then (cfg.Radius + atmoParams.AtmoHeightStuds * 0.34) else 0

	-- Sample canonical daylight lighting for backward-compatible body.Atmosphere / body.Lighting fields
	local sample = AtmosphericScattering.EvaluateAtSurface(cfg.Star, atmoParams, 0.78, 0.45, 0.0)
	local tiltCF = cfg.TiltCF or CFrame.Angles(0, 0, math.rad(cfg.AxialTiltDeg))

	local oceanColor = cfg.OceanColor or Color3.fromRGB(16, 72, 126)
	local oceanDeepColor = cfg.OceanDeepColor or Color3.fromRGB(8, 22, 52)
	if cfg.Archetype == "HazyAtmospheric" then
		oceanColor = Color3.fromRGB(36, 62, 54)
		oceanDeepColor = Color3.fromRGB(12, 24, 22)
	elseif cfg.Archetype == "Oceanic" then
		oceanColor = Color3.fromRGB(18, 92, 144)
		oceanDeepColor = Color3.fromRGB(6, 22, 56)
	end

	local body: CelestialBody = {
		Id = cfg.Id,
		Name = cfg.Name,
		Description = cfg.Description,
		Kind = cfg.Kind,
		Archetype = cfg.Archetype,
		ParentId = cfg.ParentId,
		IsSpherical = not isStation,
		IsStation = isStation,
		IsLandable = cfg.IsLandable,

		Center = Vector3.zero,
		Velocity = Vector3.zero,
		WorldCF = CFrame.identity,
		SpinAngle = cfg.InitialSpin,
		KinematicState = nil,
		Orbit = cfg.Orbit,

		Radius = cfg.Radius,
		OceanRadius = cfg.Radius,
		MaxElevation = cfg.MaxElevation,
		StarterPlateauRadius = cfg.StarterPlateauRadius,
		SurfaceY = cfg.StarterPlateauRadius or cfg.Radius,
		PlayableRadius = cfg.Radius,
		OuterAtmosphere = outerAtmo,
		InnerAtmosphere = innerAtmo,
		GravityRadius = cfg.GravityRadius,
		HillRadius = cfg.HillRadius,
		SurfaceGravity = cfg.SurfaceGravity,
		GravityMultiplier = cfg.SurfaceGravity / Constants.GRAV_EARTH,
		Oblateness = cfg.Oblateness,

		AxialTiltDeg = cfg.AxialTiltDeg,
		TiltCF = tiltCF,
		RotationPeriod = cfg.RotationPeriod,
		InitialSpin = cfg.InitialSpin,
		TidallyLocked = cfg.TidallyLocked,

		Seed = cfg.Seed,
		MassEarth = cfg.MassEarth,
		MuLocal = cfg.MuLocal,
		StellarFlux = stellarFlux,
		EquilibriumTempK = tEq,
		SurfaceTempK = tSurf,
		TidalHeatingK = cfg.TidalHeatingK,

		HasOcean = cfg.HasOcean,
		OceanColor = oceanColor,
		OceanDeepColor = oceanDeepColor,
		BiomeColor = ARCHETYPE_BIOME_COLOR[cfg.Archetype] or Color3.fromRGB(140, 175, 210),
		AtmosphereShellColor = sample.LimbDayRGB,
		AtmosphereOuterColor = sample.LimbTerminatorRGB,
		AtmosphereParams = atmoParams,

		Atmosphere = {
			Density = sample.AtmoDensity,
			Offset = sample.AtmoOffset,
			Color = sample.SkyZenithRGB,
			Decay = sample.SunsetHorizonRGB,
			Glare = sample.AtmoGlare,
			Haze = sample.AtmoHaze,
		},
		Lighting = {
			Brightness = sample.Brightness,
			Ambient = sample.AmbientRGB,
			OutdoorAmbient = sample.OutdoorAmbientRGB,
			ClockTime = sample.MappedClockTime,
		},

		HasRings = cfg.HasRings == true,
		RingInnerRadius = cfg.RingInnerRadius,
		RingOuterRadius = cfg.RingOuterRadius,
		RingColorA = cfg.RingColorA,
		RingColorB = cfg.RingColorB,
		RingTiltCF = if cfg.HasRings then tiltCF else nil,
		MoonIds = {},
		LocalSpawnDir = cfg.LocalSpawnDir,
		SpawnPosition = Vector3.new(0, (cfg.StarterPlateauRadius or cfg.Radius) + 4, 24),
		RewardUnits = cfg.RewardUnits,
	}

	return body
end

-- ===========================================================================
-- FINAL PHYSICAL RESCALE PASS (Phase 1 large-scale universe)
-- Bodies are authored in legacy compact units; this converts every distance to the new scale while
-- preserving orbital periods (mu * k^3), surface gravity (1 g on Verdant Prime), optical depth of the
-- atmospheres (handled in AtmosphericScattering via thickness ratio) and all geometric ratios.
-- ===========================================================================
local function radiusScaleFor(body: any): number
	if body.IsStation then
		return 1
	end
	if body.Archetype == "GasGiant" then
		return Constants.GAS_GIANT_RADIUS / math.max(body.Radius, 1)
	elseif body.Archetype == "IceGiant" then
		return Constants.ICE_GIANT_RADIUS / math.max(body.Radius, 1)
	end
	return Constants.ROCKY_RADIUS_SCALE
end

function SystemGenerator.ApplyGameScale(bodies: { [string]: any }, order: { string }, star: any)
	local kOrbit = Constants.ORBIT_SCALE
	local radiusScale: { [string]: number } = {}
	local legacyRadius: { [string]: number } = {}
	for id, body in pairs(bodies) do
		radiusScale[id] = radiusScaleFor(body)
		legacyRadius[id] = body.Radius
	end

	for _, id in ipairs(order) do
		local body = bodies[id]
		if body then
			local kR = radiusScale[id]
			local isGiant = (body.Archetype == "GasGiant" or body.Archetype == "IceGiant")
			local oldR = body.Radius
			local newR = oldR * kR
			local kElev = if isGiant then kR else Constants.ELEVATION_SCALE

			-- Geometry
			body.Radius = newR
			body.OceanRadius = (body.OceanRadius or oldR) - oldR + newR
			body.PlayableRadius = newR
			body.MaxElevation = (body.MaxElevation or 0) * kElev
			if body.StarterPlateauRadius then
				body.StarterPlateauRadius = newR + (body.StarterPlateauRadius - oldR) * kElev
			end
			body.SurfaceY = body.StarterPlateauRadius or newR
			body.GravityRadius = (body.GravityRadius or 0) * kR

			-- Atmosphere: physical thickness tied to radius, cloud decks keep their relative altitude
			local atmo = body.AtmosphereParams
			if atmo and atmo.HasAtmosphere and not body.IsStation then
				local oldH = math.max(atmo.AtmoHeightStuds or 1, 1)
				local newH = if isGiant then oldH * kR * 0.55 else newR * Constants.ATMO_THICKNESS_FRAC
				local kH = newH / oldH
				atmo.LegacyAtmoHeightStuds = oldH
				atmo.AtmoHeightStuds = newH
				atmo.CloudBaseOffset = (atmo.CloudBaseOffset or 0) * kH
				atmo.CloudTopOffset = (atmo.CloudTopOffset or 0) * kH
				atmo.ThicknessScale = kH
				body.OuterAtmosphere = newR + newH
				body.InnerAtmosphere = newR + newH * 0.34
			else
				body.OuterAtmosphere = 0
				body.InnerAtmosphere = 0
			end

			-- Rings scale with their planet
			if body.HasRings then
				body.RingInnerRadius = (body.RingInnerRadius or 0) * kR
				body.RingOuterRadius = (body.RingOuterRadius or 0) * kR
			end

			-- Orbits
			local orbit = body.Orbit
			if orbit then
				local parentId = orbit.ParentId
				local kA: number
				if parentId == nil or bodies[parentId] == nil then
					kA = kOrbit
					body.HillRadius = (body.HillRadius or 0) * kOrbit
				elseif body.IsStation then
					-- Stations keep a low orbit: altitude above the parent grows x2 (structure itself unscaled)
					local pOld = legacyRadius[parentId] or 0
					local pNew = pOld * (radiusScale[parentId] or 1)
					local newA = pNew + (orbit.SemiMajorAxis - pOld) * 2
					kA = newA / math.max(orbit.SemiMajorAxis, 1)
				else
					kA = radiusScale[parentId] or kR
					body.HillRadius = (body.HillRadius or 0) * kA
				end
				local kMu = if parentId and bodies[parentId] then (radiusScale[parentId] or 1) ^ 3 else kOrbit ^ 3
				body.Orbit = OrbitalMechanics.CreateElements(
					parentId,
					orbit.SemiMajorAxis * kA,
					orbit.Eccentricity,
					orbit.Inclination,
					orbit.LongAscNode,
					orbit.ArgPeriapsis,
					orbit.MeanAnomalyEpoch,
					orbit.GravitationalParam * kMu
				)
			end
			if body.MuLocal and body.MuLocal > 0 then
				body.MuLocal *= kR ^ 3
			end

			body.SpawnPosition = Vector3.new(0, (body.StarterPlateauRadius or newR) + 4, 24)
		end
	end

	star.LegacyRadiusStuds = star.RadiusStuds
	star.DangerRadius = 1.65 * star.RadiusStuds
end

local function generateProceduralName(rng: Random, slotIndex: number): (string, string)
	local a = PLANET_NAME_SYLLABLES_A[rng:NextInteger(1, #PLANET_NAME_SYLLABLES_A)]
	local b = PLANET_NAME_SYLLABLES_B[rng:NextInteger(1, #PLANET_NAME_SYLLABLES_B)]
	local roman = ROMAN_NUMERALS[slotIndex] or tostring(slotIndex)
	local displayName = a .. b .. " " .. roman
	local id = string.lower(a .. b .. "_" .. roman)
	return id, displayName
end

-- Generates the complete deterministic solar system for any seed & optional forced Star SpectralClass
function SystemGenerator.Generate(seed: number, forcedStarClass: string?): GeneratedSystem
	local cleanSeed = math.floor(seed)
	local rng = Random.new(cleanSeed * 73 + 101)
	local isShowcase = (cleanSeed == Constants.DEFAULT_SYSTEM_SEED)

	local star = StarPhysics.GenerateStar(cleanSeed, forcedStarClass :: StarPhysics.SpectralClass?)
	-- Scale orbital mu gently with star mass^0.35 so orbital speeds remain smooth across O..M stars
	local muStar = Constants.MU_STAR_BASE * math.pow(math.clamp(star.MassSolar, 0.15, 25.0), 0.25)

	local bodies: { [string]: CelestialBody } = {}
	local order: { string } = {}
	local ringletParents: { string } = {}

	local function register(body: CelestialBody)
		bodies[body.Id] = body
		table.insert(order, body.Id)
		if body.ParentId and bodies[body.ParentId] then
			table.insert(bodies[body.ParentId].MoonIds, body.Id)
		end
		if body.HasRings then
			table.insert(ringletParents, body.Id)
		end
	end

	-- ------------------------------------------------------------------------
	-- 1. HERO HABITABLE-ZONE WORLD: verdant_prime + aegis_station + selene
	-- Always present on every seed so player spawns, POIs & ship pads always work!
	-- ------------------------------------------------------------------------
	local vpA = 35000
	local vpMu = 1.2e4 -- Calm orbital pace: aegis_station v~=2.42 u/s (T~=88 min, ISS-like), selene v~=1.91 u/s (T~=3 hr)
	-- Tilt +Y toward -X (toward Star when planet is at (+35000, 0, 0) at t=0) so North Outpost has warm sunlit sky!
	local vpTiltCF = CFrame.Angles(0, 0, math.rad(22))
	local verdantPrime = makeBody({
		Id = "verdant_prime",
		Name = "Verdant Prime",
		Description = "Temperate habitable-zone world with tectonic continents, bathymetric oceans, alpine peaks, and swirling cyclone clouds.",
		Kind = Constants.BODY_KINDS.Planet,
		Archetype = "Terrestrial",
		ParentId = nil,
		Star = star,
		Orbit = OrbitalMechanics.CreateElements(nil, vpA, 0.012, 0.008, 0.0, 0.0, 0.0, muStar),
		EffectiveStarDist = vpA,
		Radius = 820,
		MaxElevation = 82,
		StarterPlateauRadius = 832,
		SurfaceGravity = Constants.GRAV_EARTH,
		HillRadius = 4600,
		GravityRadius = 1360,
		AxialTiltDeg = 22,
		TiltCF = vpTiltCF,
		RotationPeriod = 2400,
		InitialSpin = 0.0,
		TidallyLocked = false,
		Oblateness = 0.0,
		MassEarth = 1.0,
		MuLocal = vpMu,
		TidalHeatingK = 0,
		Seed = if isShowcase then 42.7 else rng:NextNumber(10, 999),
		HasOcean = true,
		IsLandable = true,
		LocalSpawnDir = Vector3.yAxis,
		RewardUnits = 250,
	})
	register(verdantPrime)

	local aegisStation = makeBody({
		Id = "aegis_station",
		Name = "Aegis Orbital Station",
		Description = "High-orbit navigation beacon & docking deck in Keplerian orbit above Verdant Prime.",
		Kind = Constants.BODY_KINDS.Station,
		Archetype = "Station",
		ParentId = "verdant_prime",
		Star = star,
		Orbit = OrbitalMechanics.CreateElements("verdant_prime", 2050, 0.002, 0.14, 0.6, 0.0, 0.85, vpMu),
		EffectiveStarDist = vpA,
		Radius = 220,
		MaxElevation = 0,
		SurfaceGravity = 68.0,
		HillRadius = 480,
		GravityRadius = 420,
		AxialTiltDeg = 0,
		TiltCF = CFrame.identity,
		RotationPeriod = 0,
		InitialSpin = 0,
		TidallyLocked = true,
		Oblateness = 0.0,
		MassEarth = 0.0001,
		MuLocal = 0,
		TidalHeatingK = 0,
		Seed = 101,
		HasOcean = false,
		IsLandable = true,
		RewardUnits = 350,
	})
	register(aegisStation)

	local selene = makeBody({
		Id = "selene",
		Name = "Selene",
		Description = "Tidally locked cratered rocky moon with ancient basalt maria, terraced impact basins, and stark airless horizons.",
		Kind = Constants.BODY_KINDS.Moon,
		Archetype = "CrateredRocky",
		ParentId = "verdant_prime",
		Star = star,
		Orbit = OrbitalMechanics.CreateElements("verdant_prime", 3300, 0.025, 0.09, 1.2, 0.4, 2.35, vpMu),
		EffectiveStarDist = vpA,
		Radius = 260,
		MaxElevation = 30,
		SurfaceGravity = 42.0,
		HillRadius = 860,
		GravityRadius = 560,
		AxialTiltDeg = 3.5,
		RotationPeriod = 0,
		InitialSpin = 0,
		TidallyLocked = true,
		Oblateness = 0.0,
		MassEarth = 0.012,
		MuLocal = 0,
		TidalHeatingK = 0,
		Seed = if isShowcase then 77.3 else rng:NextNumber(10, 999),
		HasOcean = false,
		IsLandable = true,
		RewardUnits = 300,
	})
	register(selene)

	-- ------------------------------------------------------------------------
	-- 2. SHOWCASE DEFAULT SYSTEM (Seed 4207) vs PROCEDURAL MULTI-SEED SYSTEM
	-- ------------------------------------------------------------------------
	if isShowcase then
		-- Inner Volcanic World
		register(makeBody({
			Id = "pyroclast_i",
			Name = "Pyroclast I",
			Description = "Scorched inner volcanic world fractured by incandescent magma rifts under a dense sulfurous haze.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "Volcanic",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 16500, 0.04, 0.05, 0.4, 1.1, 1.05, muStar),
			EffectiveStarDist = 16500,
			Radius = 640,
			MaxElevation = 68,
			SurfaceGravity = 148.0,
			HillRadius = 2600,
			GravityRadius = 1120,
			AxialTiltDeg = 7,
			RotationPeriod = 3200,
			InitialSpin = 0.5,
			TidallyLocked = false,
			Oblateness = 0.0,
			MassEarth = 0.55,
			MuLocal = 4.5e3,
			TidalHeatingK = 180,
			Seed = 11.4,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 320,
		}))

		-- Inner Barren Cratered World
		register(makeBody({
			Id = "cinder_ii",
			Name = "Cinder II",
			Description = "Sun-baked airless rocky world scarred by overlapping multi-ring impact basins and dark regolith plains.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "Barren",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 21200, 0.06, 0.04, 2.1, 0.5, 4.15, muStar),
			EffectiveStarDist = 21200,
			Radius = 560,
			MaxElevation = 52,
			SurfaceGravity = 112.0,
			HillRadius = 2200,
			GravityRadius = 960,
			AxialTiltDeg = 2,
			RotationPeriod = 3800,
			InitialSpin = 1.2,
			TidallyLocked = false,
			Oblateness = 0.0,
			MassEarth = 0.34,
			MuLocal = 2.8e3,
			TidalHeatingK = 0,
			Seed = 23.8,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 280,
		}))

		-- Martian Desert World + Captured Irregular Moon
		local aresiaMu = 7.5e3
		register(makeBody({
			Id = "aresia_iii",
			Name = "Aresia III",
			Description = "Arid ferric-oxide canyon world with butterscotch dust skies, steel-blue Mie sunsets, and polar dry-ice caps.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "Desert",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 27000, 0.03, 0.025, 3.6, 0.9, 5.45, muStar),
			EffectiveStarDist = 27000,
			Radius = 740,
			MaxElevation = 72,
			SurfaceGravity = 138.0,
			HillRadius = 3200,
			GravityRadius = 1240,
			AxialTiltDeg = 25,
			RotationPeriod = 2500,
			InitialSpin = 2.0,
			TidallyLocked = false,
			Oblateness = 0.0,
			MassEarth = 0.62,
			MuLocal = aresiaMu,
			TidalHeatingK = 0,
			Seed = 34.6,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 340,
		}))

		register(makeBody({
			Id = "phobor",
			Name = "Phobor",
			Description = "Captured irregular carbonaceous moonlet in low retrograde-tilted orbit over Aresia III.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "CapturedIrregular",
			ParentId = "aresia_iii",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("aresia_iii", 2150, 0.045, 0.16, 0.9, 0.3, 1.4, aresiaMu),
			EffectiveStarDist = 27000,
			Radius = 165,
			MaxElevation = 32,
			SurfaceGravity = 28.0,
			HillRadius = 620,
			GravityRadius = 420,
			AxialTiltDeg = 6,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.002,
			MuLocal = 0,
			TidalHeatingK = 0,
			Seed = 39.2,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 260,
		}))

		-- Oceanic Archipelago World + Moon
		local pelagiaMu = 1.05e4
		register(makeBody({
			Id = "pelagia_v",
			Name = "Pelagia V",
			Description = "Deep global ocean world punctuated by volcanic island arcs, turquoise coral shoals, and dense marine storm bands.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "Oceanic",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 42200, 0.02, 0.02, 1.4, 2.2, 2.45, muStar),
			EffectiveStarDist = 42200,
			Radius = 800,
			MaxElevation = 72,
			SurfaceGravity = 186.0,
			HillRadius = 4000,
			GravityRadius = 1340,
			AxialTiltDeg = 16,
			RotationPeriod = 2200,
			InitialSpin = 0.8,
			TidallyLocked = false,
			Oblateness = 0.0,
			MassEarth = 1.15,
			MuLocal = pelagiaMu,
			TidalHeatingK = 0,
			Seed = 51.9,
			HasOcean = true,
			IsLandable = true,
			RewardUnits = 380,
		}))

		register(makeBody({
			Id = "nereid_v",
			Name = "Nereid V",
			Description = "High-albedo cratered shepherd moon driving colossal oceanic tides across Pelagia V.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "CrateredRocky",
			ParentId = "pelagia_v",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("pelagia_v", 2650, 0.03, 0.08, 2.5, 0.7, 3.8, pelagiaMu),
			EffectiveStarDist = 42200,
			Radius = 190,
			MaxElevation = 24,
			SurfaceGravity = 34.0,
			HillRadius = 700,
			GravityRadius = 460,
			AxialTiltDeg = 4,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.006,
			MuLocal = 0,
			TidalHeatingK = 0,
			Seed = 58.1,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 275,
		}))

		-- Ringed Gas Giant + 3 Iconic Moons (Io / Europa / Titan analogs)
		local jovianMu = 8.5e4
		register(makeBody({
			Id = "jovian_vi",
			Name = "Jovian VI",
			Description = "Colossal oblate gas giant wrapped in supersonic Coriolis storm bands, a Great Anticyclonic Vortex, and luminous ice-dust rings.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "GasGiant",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 64500, 0.028, 0.018, 0.8, 1.7, 0.52, muStar),
			EffectiveStarDist = 64500,
			Radius = 1920,
			MaxElevation = 0,
			SurfaceGravity = 420.0,
			HillRadius = 10500,
			GravityRadius = 3200,
			AxialTiltDeg = 18,
			RotationPeriod = 1200,
			InitialSpin = 0.2,
			TidallyLocked = false,
			Oblateness = 0.09,
			MassEarth = 285.0,
			MuLocal = jovianMu,
			TidalHeatingK = 35,
			Seed = 64.5,
			HasOcean = false,
			IsLandable = false,
			HasRings = true,
			RingInnerRadius = 2550,
			RingOuterRadius = 4700,
			RingColorA = Color3.fromRGB(224, 198, 158),
			RingColorB = Color3.fromRGB(154, 134, 108),
			RewardUnits = 500,
		}))

		register(makeBody({
			Id = "io_sulfur",
			Name = "Io-Sulfur",
			Description = "Tidally flexed volcanic moon painted in yellow sulfur frost and incandescent silicate calderas.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "VolcanicSulfur",
			ParentId = "jovian_vi",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("jovian_vi", 5150, 0.015, 0.03, 0.3, 0.6, 0.9, jovianMu),
			EffectiveStarDist = 64500,
			Radius = 235,
			MaxElevation = 28,
			SurfaceGravity = 48.0,
			HillRadius = 820,
			GravityRadius = 560,
			AxialTiltDeg = 1.5,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.015,
			MuLocal = 0,
			TidalHeatingK = 420,
			Seed = 66.1,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 360,
		}))

		register(makeBody({
			Id = "europa_ice",
			Name = "Europa Ice",
			Description = "Fractured glacial moon laced with reddish tectonic lineae hiding a deep tidal-heated subsurface ocean.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "CryovolcanicIcy",
			ParentId = "jovian_vi",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("jovian_vi", 6350, 0.018, 0.04, 1.6, 1.1, 3.1, jovianMu),
			EffectiveStarDist = 64500,
			Radius = 250,
			MaxElevation = 22,
			SurfaceGravity = 44.0,
			HillRadius = 880,
			GravityRadius = 580,
			AxialTiltDeg = 2.0,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.010,
			MuLocal = 0,
			TidalHeatingK = 95,
			Seed = 68.4,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 370,
		}))

		register(makeBody({
			Id = "titanis",
			Name = "Titanis",
			Description = "Hazy golden-amber world shrouded in dense organic tholin atmosphere with liquid hydrocarbon seas.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "HazyAtmospheric",
			ParentId = "jovian_vi",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("jovian_vi", 7650, 0.028, 0.05, 2.8, 0.2, 5.1, jovianMu),
			EffectiveStarDist = 64500,
			Radius = 320,
			MaxElevation = 34,
			SurfaceGravity = 56.0,
			HillRadius = 1100,
			GravityRadius = 720,
			AxialTiltDeg = 4.0,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.022,
			MuLocal = 0,
			TidalHeatingK = 15,
			Seed = 71.7,
			HasOcean = true,
			IsLandable = true,
			RewardUnits = 420,
		}))

		-- Ice Giant + Faint Ring + Cryovolcanic Moon
		local azureaMu = 3.8e4
		register(makeBody({
			Id = "azurea_vii",
			Name = "Azurea VII",
			Description = "Deep methane-rich ice giant glowing vibrant cobalt-azure with crisp high-altitude cirrus bands and a delicate dark ring.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "IceGiant",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 79500, 0.032, 0.03, 4.1, 0.8, 3.65, muStar),
			EffectiveStarDist = 79500,
			Radius = 1500,
			MaxElevation = 0,
			SurfaceGravity = 265.0,
			HillRadius = 7200,
			GravityRadius = 2400,
			AxialTiltDeg = 28,
			RotationPeriod = 1500,
			InitialSpin = 1.4,
			TidallyLocked = false,
			Oblateness = 0.05,
			MassEarth = 17.5,
			MuLocal = azureaMu,
			TidalHeatingK = 12,
			Seed = 79.5,
			HasOcean = false,
			IsLandable = false,
			HasRings = true,
			RingInnerRadius = 2100,
			RingOuterRadius = 3150,
			RingColorA = Color3.fromRGB(142, 198, 240),
			RingColorB = Color3.fromRGB(78, 120, 168),
			RewardUnits = 460,
		}))

		register(makeBody({
			Id = "tritona",
			Name = "Tritona",
			Description = "Retrograde cryovolcanic moon etched with nitrogen frost geysers and deep glacial faults.",
			Kind = Constants.BODY_KINDS.Moon,
			Archetype = "CryovolcanicIcy",
			ParentId = "azurea_vii",
			Star = star,
			Orbit = OrbitalMechanics.CreateElements("azurea_vii", 4200, 0.02, 0.24, 1.9, 1.5, 2.2, azureaMu),
			EffectiveStarDist = 79500,
			Radius = 230,
			MaxElevation = 26,
			SurfaceGravity = 38.0,
			HillRadius = 820,
			GravityRadius = 540,
			AxialTiltDeg = 5,
			RotationPeriod = 0,
			InitialSpin = 0,
			TidallyLocked = true,
			Oblateness = 0.0,
			MassEarth = 0.008,
			MuLocal = 0,
			TidalHeatingK = 45,
			Seed = 82.3,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 340,
		}))

		-- Outermost Cryogenic Ice World
		register(makeBody({
			Id = "borealis_viii",
			Name = "Borealis VIII",
			Description = "Frozen outer-rim ice world of crystalline glacial plains, tectonic ice canyons, and pale cyan diamond-dust skies.",
			Kind = Constants.BODY_KINDS.Planet,
			Archetype = "Cryogenic",
			ParentId = nil,
			Star = star,
			Orbit = OrbitalMechanics.CreateElements(nil, 92000, 0.05, 0.06, 5.2, 2.4, 5.85, muStar),
			EffectiveStarDist = 92000,
			Radius = 760,
			MaxElevation = 68,
			SurfaceGravity = 135.0,
			HillRadius = 3400,
			GravityRadius = 1260,
			AxialTiltDeg = 32,
			RotationPeriod = 3400,
			InitialSpin = 0.4,
			TidallyLocked = false,
			Oblateness = 0.0,
			MassEarth = 0.72,
			MuLocal = 5.8e3,
			TidalHeatingK = 0,
			Seed = 92.8,
			HasOcean = false,
			IsLandable = true,
			RewardUnits = 440,
		}))
	else
		-- --------------------------------------------------------------------
		-- PROCEDURAL MULTI-SEED SYSTEM GENERATOR (All 9 Planet + 5 Moon Archetypes!)
		-- --------------------------------------------------------------------
		local slots = {
			{ A = rng:NextNumber(15800, 18200), Zone = "InnerHot" },
			{ A = rng:NextNumber(20500, 23200), Zone = "InnerRock" },
			{ A = rng:NextNumber(26200, 29000), Zone = "WarmHZ" },
			-- Slot 4 is verdant_prime at 35,000
			{ A = rng:NextNumber(41000, 44000), Zone = "OuterHZ" },
			{ A = rng:NextNumber(61500, 67500), Zone = "GasGiant" },
			{ A = rng:NextNumber(77000, 82500), Zone = "IceGiant" },
			{ A = rng:NextNumber(89000, 94000), Zone = "OuterIce" },
		}

		local moonNameCursor = 2
		for idx, slot in ipairs(slots) do
			local orbitNum = if idx >= 4 then idx + 1 else idx
			local id, displayName = generateProceduralName(rng, orbitNum)
			local archetype: string
			local radius: number
			local maxElev: number
			local grav: number
			local hasOcean = false
			local isLandable = true
			local oblateness = 0.0
			local hasRings = false
			local ringIn: number? = nil
			local ringOut: number? = nil
			local ringA: Color3? = nil
			local ringB: Color3? = nil
			local massE = 0.8
			local muLocal = 6.0e3
			local hillR = 3200
			local gravR = 1280
			local tidalK = 0
			local moonCount = 0

			if slot.Zone == "InnerHot" then
				archetype = if rng:NextNumber() < 0.7 then "Volcanic" else "Barren"
				radius = math.floor(rng:NextNumber(610, 720))
				maxElev = 66
				grav = rng:NextNumber(125, 162)
				tidalK = if archetype == "Volcanic" then 160 else 0
				hillR = 2400
				gravR = radius + 480
			elseif slot.Zone == "InnerRock" then
				archetype = if rng:NextNumber() < 0.55 then "Barren" else "Desert"
				radius = math.floor(rng:NextNumber(560, 740))
				maxElev = 58
				grav = rng:NextNumber(110, 148)
				hillR = 2400
				gravR = radius + 480
			elseif slot.Zone == "WarmHZ" then
				archetype = if rng:NextNumber() < 0.65 then "Desert" else "SuperEarth"
				radius = if archetype == "SuperEarth" then math.floor(rng:NextNumber(780, 820)) else math.floor(rng:NextNumber(700, 760))
				maxElev = if archetype == "SuperEarth" then 84 else 72
				grav = if archetype == "SuperEarth" then rng:NextNumber(220, 255) else rng:NextNumber(128, 154)
				hasOcean = (archetype == "SuperEarth")
				hillR = 3600
				gravR = radius + 520
				muLocal = 8.5e3
				moonCount = 1
			elseif slot.Zone == "OuterHZ" then
				archetype = if rng:NextNumber() < 0.5 then "Oceanic" else "SuperEarth"
				radius = if archetype == "SuperEarth" then math.floor(rng:NextNumber(790, 820)) else math.floor(rng:NextNumber(760, 810))
				maxElev = if archetype == "SuperEarth" then 84 else 74
				grav = if archetype == "SuperEarth" then rng:NextNumber(215, 255) else rng:NextNumber(175, 205)
				hasOcean = true
				hillR = 4000
				gravR = radius + 540
				muLocal = 1.1e4
				moonCount = 1
			elseif slot.Zone == "GasGiant" then
				archetype = "GasGiant"
				radius = math.floor(rng:NextNumber(1760, 1940))
				maxElev = 0
				grav = 410.0
				isLandable = false
				oblateness = 0.09
				hasRings = true
				ringIn = math.floor(radius * 1.32)
				ringOut = math.floor(radius * 2.42)
				ringA = Color3.fromRGB(224, 198, 158)
				ringB = Color3.fromRGB(148, 128, 104)
				massE = 260.0
				muLocal = 8.2e4
				hillR = 10500
				gravR = radius + 1250
				moonCount = 3
			elseif slot.Zone == "IceGiant" then
				archetype = "IceGiant"
				radius = math.floor(rng:NextNumber(1420, 1580))
				maxElev = 0
				grav = 260.0
				isLandable = false
				oblateness = 0.05
				hasRings = rng:NextNumber() < 0.8
				if hasRings then
					ringIn = math.floor(radius * 1.38)
					ringOut = math.floor(radius * 2.08)
					ringA = Color3.fromRGB(142, 198, 240)
					ringB = Color3.fromRGB(82, 124, 170)
				end
				massE = 18.0
				muLocal = 3.8e4
				hillR = 7200
				gravR = radius + 900
				moonCount = 2
			else
				archetype = "Cryogenic"
				radius = math.floor(rng:NextNumber(720, 780))
				maxElev = 68
				grav = rng:NextNumber(125, 152)
				hillR = 3400
				gravR = radius + 500
				moonCount = 0
			end

			local planet = makeBody({
				Id = id,
				Name = displayName,
				Description = string.format("%s world orbiting %s at %.2f AU.", archetype, star.Name, slot.A * Constants.ORBIT_SCALE / math.max(star.AUToStuds, 1)),
				Kind = Constants.BODY_KINDS.Planet,
				Archetype = archetype,
				ParentId = nil,
				Star = star,
				Orbit = OrbitalMechanics.CreateElements(
					nil,
					slot.A,
					rng:NextNumber(0.01, 0.065),
					rng:NextNumber(0.01, 0.06),
					rng:NextNumber(0, math.pi * 2),
					rng:NextNumber(0, math.pi * 2),
					rng:NextNumber(0, math.pi * 2),
					muStar
				),
				EffectiveStarDist = slot.A,
				Radius = radius,
				MaxElevation = maxElev,
				SurfaceGravity = grav,
				HillRadius = hillR,
				GravityRadius = gravR,
				AxialTiltDeg = rng:NextNumber(3, 32),
				RotationPeriod = rng:NextNumber(1400, 3800),
				InitialSpin = rng:NextNumber(0, math.pi * 2),
				TidallyLocked = false,
				Oblateness = oblateness,
				MassEarth = massE,
				MuLocal = muLocal,
				TidalHeatingK = tidalK,
				Seed = rng:NextNumber(5, 999),
				HasOcean = hasOcean,
				IsLandable = isLandable,
				HasRings = hasRings,
				RingInnerRadius = ringIn,
				RingOuterRadius = ringOut,
				RingColorA = ringA,
				RingColorB = ringB,
				RewardUnits = if not isLandable then 480 else 350,
			})
			register(planet)

			-- Hierarchical Moon Generator respecting Roche limit (> 2.0*R or > RingOuter + 450) and Hill sphere!
			local minSafeMoonOrbit = math.max(radius * 2.35, if ringOut then (ringOut + 480) else (radius + 1150))
			for mIdx = 1, moonCount do
				local mOrbit = minSafeMoonOrbit + (mIdx - 1) * rng:NextNumber(1100, 1380)
				if mOrbit > hillR * 0.85 then
					break
				end

				local moonArchetype: string
				local mTidalK = 0
				if archetype == "GasGiant" then
					if mIdx == 1 then
						moonArchetype = "VolcanicSulfur"
						mTidalK = 380
					elseif mIdx == 2 then
						moonArchetype = "CryovolcanicIcy"
						mTidalK = 90
					else
						moonArchetype = "HazyAtmospheric"
						mTidalK = 15
					end
				elseif archetype == "IceGiant" then
					moonArchetype = if mIdx == 1 then "CryovolcanicIcy" else "CrateredRocky"
					mTidalK = if mIdx == 1 then 40 else 0
				elseif archetype == "Desert" then
					moonArchetype = "CapturedIrregular"
				else
					moonArchetype = "CrateredRocky"
				end

				local baseMoonName = MOON_NAMES[((moonNameCursor - 1) % #MOON_NAMES) + 1]
				moonNameCursor += 1
				local mId = string.lower(baseMoonName .. "_" .. tostring(orbitNum) .. "_" .. tostring(mIdx))
				local mRadius = if moonArchetype == "HazyAtmospheric"
					then math.floor(rng:NextNumber(290, 335))
					elseif moonArchetype == "CapturedIrregular" then math.floor(rng:NextNumber(160, 195))
					else math.floor(rng:NextNumber(210, 270))

				register(makeBody({
					Id = mId,
					Name = baseMoonName,
					Description = string.format("Tidally locked %s moon orbiting %s.", moonArchetype, displayName),
					Kind = Constants.BODY_KINDS.Moon,
					Archetype = moonArchetype,
					ParentId = planet.Id,
					Star = star,
					Orbit = OrbitalMechanics.CreateElements(
						planet.Id,
						mOrbit,
						rng:NextNumber(0.01, 0.045),
						rng:NextNumber(0.02, 0.18),
						rng:NextNumber(0, math.pi * 2),
						rng:NextNumber(0, math.pi * 2),
						rng:NextNumber(0, math.pi * 2),
						muLocal
					),
					EffectiveStarDist = slot.A,
					Radius = mRadius,
					MaxElevation = math.floor(mRadius * 0.12),
					SurfaceGravity = rng:NextNumber(28, 62),
					HillRadius = math.max(mRadius * 3.2, 650),
					GravityRadius = math.max(mRadius * 2.2, 460),
					AxialTiltDeg = rng:NextNumber(1, 6),
					RotationPeriod = 0,
					InitialSpin = 0,
					TidallyLocked = true,
					Oblateness = 0.0,
					MassEarth = 0.012,
					MuLocal = 0,
					TidalHeatingK = mTidalK,
					Seed = rng:NextNumber(10, 999),
					HasOcean = (moonArchetype == "HazyAtmospheric"),
					IsLandable = true,
					RewardUnits = 320,
				}))
			end
		end
	end

	SystemGenerator.ApplyGameScale(bodies, order, star)
	muStar *= Constants.ORBIT_SCALE ^ 3

	local beltConfig: AsteroidBeltConfig = {
		InnerRadius = 47000 * Constants.ORBIT_SCALE,
		OuterRadius = 53500 * Constants.ORBIT_SCALE,
		Count = 360,
		Seed = cleanSeed + 9001,
		VerticalThickness = 1350 * Constants.ORBIT_SCALE,
		Center = Vector3.zero,
		MuStar = muStar,
		RingletParentIds = ringletParents,
		RingletCount = 160,
	}

	return {
		Seed = cleanSeed,
		ForcedStarClass = forcedStarClass,
		Star = star,
		Bodies = bodies,
		Order = order,
		AsteroidBeltConfig = beltConfig,
	}
end

return SystemGenerator

