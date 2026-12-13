--!strict
-- StarPhysics.luau
-- Pillar 1: Realistic O/B/A/F/G/K/M Main-Sequence Star Generator & Planckian Blackbody SPD Engine.

local Constants = require(script.Parent:WaitForChild("AstrophysicsConstants"))

local StarPhysics = {}

export type SpectralClass = "O" | "B" | "A" | "F" | "G" | "K" | "M"

export type StarData = {
	Id: string,
	Name: string,
	Seed: number,
	SpectralClass: SpectralClass,
	SubType: number,              -- 0..9 (e.g. G2V -> Class="G", SubType=2)
	Classification: string,       -- e.g. "G2V"
	MassSolar: number,            -- M / M_sun
	LuminositySolar: number,      -- L / L_sun
	RadiusSolar: number,          -- R / R_sun
	RadiusStuds: number,          -- Visual/game radius in studs (0.62..1.9 x STAR_RADIUS_REF)
	TemperatureK: number,         -- Effective blackbody temperature (2800..38000 K)
	ColorRGB: Color3,             -- Normalized sRGB chromaticity from Planckian SPD
	CoreColorRGB: Color3,         -- Hot center photosphere color
	LimbColorRGB: Color3,         -- Limb-darkened edge color
	CoronaColorRGB: Color3,       -- Outer corona tint
	SPD: Vector3,                 -- Normalized spectral flux (R=650nm, G=532nm, B=460nm), max channel = 1.0
	LimbDarkeningU1: number,      -- Quadratic Eddington limb-darkening coeff u1
	LimbDarkeningU2: number,      -- Quadratic Eddington limb-darkening coeff u2
	FlareActivity: number,        -- 0..1 (higher on M/K and O stars)
	GranulationScale: number,     -- Convective cell frequency
	SunspotCoverage: number,      -- 0..0.35
	HZInnerAU: number,            -- sqrt(L / 1.1)
	HZOuterAU: number,            -- sqrt(L / 0.53)
	FrostLineAU: number,          -- 4.85 * sqrt(L)
	AUToStuds: number,            -- Normalization mapping HZ center to AU_REF_STUDS (1.5M studs)
	Center: Vector3,              -- Vector3.zero
	DangerRadius: number,         -- 1.65 * RadiusStuds
}

type SpectralBand = {
	Class: SpectralClass,
	MinMass: number,
	MaxMass: number,
	MinTemp: number,
	MaxTemp: number,
	FlareBase: number,
	GranScale: number,
	SpotBase: number,
	U1: number,
	U2: number,
}

local SPECTRAL_BANDS: { [string]: SpectralBand } = {
	O = { Class = "O", MinMass = 16.0, MaxMass = 36.0, MinTemp = 30000, MaxTemp = 40000, FlareBase = 0.72, GranScale = 3.2, SpotBase = 0.04, U1 = 0.20, U2 = 0.16 },
	B = { Class = "B", MinMass = 2.60, MaxMass = 15.0, MinTemp = 10500, MaxTemp = 29000, FlareBase = 0.35, GranScale = 4.0, SpotBase = 0.05, U1 = 0.25, U2 = 0.18 },
	A = { Class = "A", MinMass = 1.48, MaxMass = 2.45, MinTemp = 7500,  MaxTemp = 10200, FlareBase = 0.18, GranScale = 5.2, SpotBase = 0.06, U1 = 0.31, U2 = 0.21 },
	F = { Class = "F", MinMass = 1.08, MaxMass = 1.45, MinTemp = 6050,  MaxTemp = 7400,  FlareBase = 0.24, GranScale = 6.4, SpotBase = 0.09, U1 = 0.38, U2 = 0.23 },
	G = { Class = "G", MinMass = 0.85, MaxMass = 1.06, MinTemp = 5250,  MaxTemp = 6000,  FlareBase = 0.32, GranScale = 7.6, SpotBase = 0.14, U1 = 0.44, U2 = 0.24 },
	K = { Class = "K", MinMass = 0.52, MaxMass = 0.84, MinTemp = 3800,  MaxTemp = 5200,  FlareBase = 0.58, GranScale = 9.0, SpotBase = 0.22, U1 = 0.52, U2 = 0.24 },
	M = { Class = "M", MinMass = 0.14, MaxMass = 0.50, MinTemp = 2750,  MaxTemp = 3750,  FlareBase = 0.86, GranScale = 10.5, SpotBase = 0.30, U1 = 0.58, U2 = 0.22 },
}

local STAR_PREFIXES = {
	"Solaris", "Helios", "Aurelia", "Vega", "Cygnus", "Altair", "Lyra",
	"Draconis", "Caelum", "Hyperion", "Kepler", "Proxima", "Arcturus", "Sirius",
}
local STAR_SUFFIXES = {
	"Prime", "Alpha", "Majoris", "Centauri", "Vortex", "Reach", "Crown", "Beacon",
}

-- 16 evenly spaced wavelengths across visible spectrum (380 nm .. 700 nm)
local SAMPLE_WAVELENGTHS_NM = {
	380, 401.3, 422.7, 444.0, 465.3, 486.7, 508.0, 529.3,
	550.7, 572.0, 593.3, 614.7, 636.0, 657.3, 678.7, 700.0,
}

-- Wyman, Sloan & Shirley (2013) piecewise Gaussian analytic fit to CIE 1931 2-deg color matching functions
local function cieX(lambdaNm: number): number
	local t1 = (lambdaNm - 442.0) * (if lambdaNm < 442.0 then 0.0624 else 0.0374)
	local t2 = (lambdaNm - 599.8) * (if lambdaNm < 599.8 then 0.0264 else 0.0323)
	local t3 = (lambdaNm - 501.1) * (if lambdaNm < 501.1 then 0.0490 else 0.0382)
	return 0.362 * math.exp(-0.5 * t1 * t1)
		+ 1.056 * math.exp(-0.5 * t2 * t2)
		- 0.065 * math.exp(-0.5 * t3 * t3)
end

local function cieY(lambdaNm: number): number
	local t1 = (lambdaNm - 568.8) * (if lambdaNm < 568.8 then 0.0213 else 0.0247)
	local t2 = (lambdaNm - 530.9) * (if lambdaNm < 530.9 then 0.0613 else 0.0322)
	return 0.821 * math.exp(-0.5 * t1 * t1)
		+ 0.286 * math.exp(-0.5 * t2 * t2)
end

local function cieZ(lambdaNm: number): number
	local t1 = (lambdaNm - 437.0) * (if lambdaNm < 437.0 then 0.0845 else 0.0278)
	local t2 = (lambdaNm - 459.0) * (if lambdaNm < 459.0 then 0.0385 else 0.0725)
	return 1.217 * math.exp(-0.5 * t1 * t1)
		+ 0.681 * math.exp(-0.5 * t2 * t2)
end

local function linearToSRGB(c: number): number
	local clamped = math.clamp(c, 0, 1)
	if clamped <= 0.0031308 then
		return 12.92 * clamped
	end
	return 1.055 * math.pow(clamped, 1.0 / 2.4) - 0.055
end

-- Exact Planckian spectral radiance B(lambda, T)
function StarPhysics.PlanckRadiance(lambdaMeters: number, tempK: number): number
	local T = math.max(tempK, 500)
	local l = math.max(lambdaMeters, 1e-9)
	local exponent = math.clamp(Constants.PLANCK_C2 / (l * T), 1e-6, 700)
	local denom = math.exp(exponent) - 1.0
	if denom <= 1e-18 then
		return 0
	end
	return (Constants.PLANCK_C1 / math.pow(l, 5)) / denom
end

-- Integrates 16-wavelength Planckian SPD -> CIE 1931 XYZ -> gamma sRGB Color3 + 3-band normalized SPD
function StarPhysics.BlackbodyToRGBAndSPD(tempK: number): (Color3, Vector3)
	local T = math.clamp(tempK, 1200, 50000)

	local X = 0
	local Y = 0
	local Z = 0
	for i = 1, #SAMPLE_WAVELENGTHS_NM do
		local nm = SAMPLE_WAVELENGTHS_NM[i]
		local B = StarPhysics.PlanckRadiance(nm * 1e-9, T)
		X += B * cieX(nm)
		Y += B * cieY(nm)
		Z += B * cieZ(nm)
	end

	-- CIE XYZ -> linear sRGB (D65)
	local linR = math.max(0, 3.2406 * X - 1.5372 * Y - 0.4986 * Z)
	local linG = math.max(0, -0.9689 * X + 1.8758 * Y + 0.0415 * Z)
	local linB = math.max(0, 0.0557 * X - 0.2040 * Y + 1.0570 * Z)

	local maxLin = math.max(linR, linG, linB, 1e-12)
	local col = Color3.new(
		linearToSRGB(linR / maxLin),
		linearToSRGB(linG / maxLin),
		linearToSRGB(linB / maxLin)
	)

	-- Direct 3-band spectral flux at R=650nm, G=532nm, B=460nm normalized so max channel = 1.0
	local fluxR = StarPhysics.PlanckRadiance(650e-9, T)
	local fluxG = StarPhysics.PlanckRadiance(532e-9, T)
	local fluxB = StarPhysics.PlanckRadiance(460e-9, T)
	local maxFlux = math.max(fluxR, fluxG, fluxB, 1e-12)
	local spd = Vector3.new(
		math.clamp(fluxR / maxFlux, 0.04, 1.0),
		math.clamp(fluxG / maxFlux, 0.04, 1.0),
		math.clamp(fluxB / maxFlux, 0.04, 1.0)
	)

	return col, spd
end

-- Quadratic Eddington limb darkening I(mu)/I(1) = 1 - u1*(1-mu) - u2*(1-mu)^2
function StarPhysics.SampleLimbDarkening(mu: number, u1: number, u2: number): number
	local om = 1.0 - math.clamp(mu, 0, 1)
	return math.clamp(1.0 - u1 * om - u2 * om * om, 0.05, 1.0)
end

local function computeMainSequenceLuminosity(massSolar: number): number
	if massSolar < 0.43 then
		return 0.23 * math.pow(massSolar, 2.3)
	elseif massSolar < 2.0 then
		return math.pow(massSolar, 4.0)
	elseif massSolar < 20.0 then
		return 1.4 * math.pow(massSolar, 3.5)
	else
		return 32000.0 * massSolar
	end
end

local function computeMainSequenceRadius(massSolar: number): number
	if massSolar < 1.0 then
		return math.pow(massSolar, 0.8)
	end
	return math.pow(massSolar, 0.57)
end

local function pickSpectralClass(rng: Random, forcedClass: string?): SpectralClass
	if forcedClass and SPECTRAL_BANDS[forcedClass] then
		return forcedClass :: SpectralClass
	end
	local roll = rng:NextNumber()
	local accum = 0
	for _, entry in ipairs(Constants.SPECTRAL_WEIGHTS) do
		accum += entry.Weight
		if roll <= accum then
			return entry.Class :: SpectralClass
		end
	end
	return "G"
end

function StarPhysics.GenerateStar(seed: number, forcedClass: SpectralClass?): StarData
	local cleanSeed = math.floor(seed)
	local rng = Random.new(cleanSeed * 31 + 17)
	local isDefaultShowcase = (cleanSeed == Constants.DEFAULT_SYSTEM_SEED)

	local spectralClass: SpectralClass
	if forcedClass and SPECTRAL_BANDS[forcedClass] then
		spectralClass = forcedClass :: SpectralClass
	elseif isDefaultShowcase then
		spectralClass = "G"
	else
		spectralClass = pickSpectralClass(rng, nil)
	end

	local band = SPECTRAL_BANDS[spectralClass]
	local massSolar: number
	local subType: number
	if isDefaultShowcase and spectralClass == "G" then
		-- Canonical G2V Solar analog for default seed 4207
		massSolar = 1.00
		subType = 2
	else
		local tMass = rng:NextNumber(0.15, 0.88)
		-- Log-interpolate mass smoothly within class range
		massSolar = band.MinMass * math.pow(band.MaxMass / band.MinMass, tMass)
		subType = math.clamp(math.floor((1.0 - tMass) * 9.99), 0, 9)
	end

	local lumSolar = computeMainSequenceLuminosity(massSolar)
	local radSolar = computeMainSequenceRadius(massSolar)
	local tempK = Constants.SOLAR_TEMP_K * math.pow(lumSolar / math.max(radSolar * radSolar, 1e-6), 0.25)
	-- Keep effective temperature physically consistent with spectral class bounds
	tempK = math.clamp(tempK, band.MinTemp, band.MaxTemp)
	if isDefaultShowcase and spectralClass == "G" then
		tempK = 5780
	end

	-- Same angular-size compression as the legacy 5500-stud sun, at the new 1.5M-stud AU
	local refR = Constants.STAR_RADIUS_REF
	local radiusStuds = math.clamp(refR * math.pow(radSolar, 0.42), refR * 0.62, refR * 1.9)
	if isDefaultShowcase and spectralClass == "G" then
		radiusStuds = refR
	end

	local colorRGB, spd = StarPhysics.BlackbodyToRGBAndSPD(tempK)
	local coreColorRGB, _ = StarPhysics.BlackbodyToRGBAndSPD(math.min(tempK * 1.18 + 600, 48000))
	coreColorRGB = coreColorRGB:Lerp(Color3.new(1, 1, 1), 0.42)
	local limbColorRGB, _ = StarPhysics.BlackbodyToRGBAndSPD(math.max(tempK * 0.74, 1800))
	local coronaColorRGB = colorRGB:Lerp(limbColorRGB, 0.35)

	local hzInnerAU = math.sqrt(lumSolar / 1.1)
	local hzOuterAU = math.sqrt(lumSolar / 0.53)
	local hzCenterAU = 0.5 * (hzInnerAU + hzOuterAU)
	local frostLineAU = 4.85 * math.sqrt(lumSolar)
	local auToStuds = Constants.AU_REF_STUDS / math.max(hzCenterAU, 0.005)

	local flareActivity = math.clamp(band.FlareBase + rng:NextNumber(-0.10, 0.12), 0.05, 1.0)
	local granulationScale = band.GranScale * rng:NextNumber(0.90, 1.12)
	local sunspotCoverage = math.clamp(band.SpotBase + rng:NextNumber(-0.03, 0.05), 0.01, 0.35)

	local starId = "solaris_prime"
	local starName = "Solaris Prime"
	if not isDefaultShowcase then
		local pIdx = rng:NextInteger(1, #STAR_PREFIXES)
		local sIdx = rng:NextInteger(1, #STAR_SUFFIXES)
		starName = STAR_PREFIXES[pIdx] .. " " .. STAR_SUFFIXES[sIdx]
	end

	local starData: StarData = {
		Id = starId,
		Name = starName,
		Seed = cleanSeed,
		SpectralClass = spectralClass,
		SubType = subType,
		Classification = string.format("%s%dV", spectralClass, subType),
		MassSolar = massSolar,
		LuminositySolar = lumSolar,
		RadiusSolar = radSolar,
		RadiusStuds = radiusStuds,
		TemperatureK = math.floor(tempK + 0.5),
		ColorRGB = colorRGB,
		CoreColorRGB = coreColorRGB,
		LimbColorRGB = limbColorRGB,
		CoronaColorRGB = coronaColorRGB,
		SPD = spd,
		LimbDarkeningU1 = band.U1,
		LimbDarkeningU2 = band.U2,
		FlareActivity = flareActivity,
		GranulationScale = granulationScale,
		SunspotCoverage = sunspotCoverage,
		HZInnerAU = hzInnerAU,
		HZOuterAU = hzOuterAU,
		FrostLineAU = frostLineAU,
		AUToStuds = auToStuds,
		Center = Vector3.zero,
		DangerRadius = 1.65 * radiusStuds,
	}

	return starData
end

return StarPhysics

