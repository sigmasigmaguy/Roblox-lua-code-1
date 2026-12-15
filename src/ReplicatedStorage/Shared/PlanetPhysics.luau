--!strict
-- PlanetPhysics.luau
-- Works out a rocky planet's or moon's climate from physical inputs instead of a hand-picked type.
-- The factors react with each other, and the planet settles where they balance:
--
--   * Air kept or lost ("cosmic shoreline", Zahnle & Catling 2017): a world keeps an atmosphere when
--     its escape speed is high for the starlight it gets (v_esc^4 against insolation). Heavy or cold
--     worlds keep air (Earth, Titan); light, hot ones lose it (Mercury, the Moon, Callisto).
--   * What the air is made of: volcanic outgassing of CO2 and N2, removed again by oceans + active
--     geology (carbonate-silicate cycle); methane survives on cold worlds (Titan) and is broken by
--     sunlight into orange tholin haze; tidal volcanism keeps a thin SO2 veil (Io); life adds O2.
--   * Greenhouse: optical depth from CO2, water vapour and N2/CH4, from pressure; the surface
--     temperature follows a grey-atmosphere law T = Teq (1 + 0.75 tau)^(1/4) (fits Venus, Earth, Mars).
--   * Feedbacks, iterated to a stable state: water vapour (warmer -> more vapour -> warmer), ice-albedo
--     (colder -> more ice -> brighter -> colder: snowball), clouds, the CO2 thermostat (colder -> less
--     weathering -> CO2 builds up -> warmer) and the runaway greenhouse (too much sunlight on an
--     ocean: the seas boil, the water is lost to space and a dry CO2 shroud is left, like Venus).
--   * Heat spreading: thick air (and cold air, which cools slowly) evens out equator and poles; tilt
--     spreads sunlight toward the poles; a world tidally locked to its star with thin air freezes on
--     its night side.
--   * Surface: liquids that can exist (water, methane/ethane, sulfur, lava), ice shells with hidden
--     oceans when tides heat them, crater density from geological activity and air, space weathering.
--   * Life: vegetation only with liquid water, mild temperatures, air and time; its colour depends on
--     the star (red dwarfs: near-black/purple plants, K: olive-orange, G: green, F: blue-green).
-- Used by SystemGenerator for every rocky body; the result feeds PlanetClimate (surface, seas,
-- sky) and the archetype renderers.

local PlanetPhysics = {}

export type Inputs = {
	Flux: number, -- starlight relative to Earth's
	StarTempK: number,
	StarClass: string?,
	MassEarth: number,
	Water: number, -- water inventory: 0 dry, 1 Earth, 3+ ocean world
	IceRich: boolean, -- formed beyond the frost line: ice crust, volatile-rich
	Volatiles: number, -- N2 / CO2 / CH4 inventory relative to Earth/Venus (1 = typical)
	TidalHeat: number, -- tidal heating strength (K-equivalent scale used by SystemGenerator)
	TidallyLocked: boolean,
	LockedToStar: boolean,
	TiltDeg: number,
	AgeGyr: number,
	Life: boolean?, -- nil = allowed when conditions are met
}

export type Result = {
	MassEarth: number,
	RadiusEarth: number,
	EscapeKms: number,
	Flux: number,
	Shoreline: number, -- > 1 keeps air, < 1 loses it
	PressureAtm: number, -- physical surface pressure
	VisualPressure: number, -- pressure used by the scattering renderer (log-compressed)
	Composition: string, -- None | SO2 | CO2 | N2CO2 | N2O2 | N2CH4 | Steam | RockVapour
	CO2Atm: number,
	Haze: number, -- 0..1 photochemical / sulfur haze
	HazeTint: Color3,
	Clouds: number, -- 0..1 cover
	CloudKind: string, -- None | Water | H2SO4 | Methane | CO2Ice | Dust | Silicate
	CloudTint: Color3,
	Albedo: number,
	TeqK: number,
	GreenhouseK: number,
	SurfaceTempK: number,
	LatDelta: number, -- equator-to-pole contrast (K)
	DayNightK: number, -- day-to-night contrast for a star-locked world (K)
	WaterState: string, -- Dry | Oceans | OceanWorld | Frozen | IceShell | SubsurfaceOcean | Boiled
	SurfaceLiquid: string?, -- Water | Hydrocarbon | Sulfur | Lava
	IceFrac: number,
	Volcanism: number, -- 0..1+
	Tectonics: boolean,
	Craters: number, -- 0..1 crater density
	Weathering: number, -- 0..1 space-weathering darkening of airless ground
	Life: boolean,
	PlantColor: Color3,
	Runaway: boolean,
	Thermostat: boolean,
	Snowball: boolean,
	Eyeball: boolean,
	Notes: { string },
	Label: string,
	Description: string,
}

local function clamp01(x: number): number
	return math.clamp(x, 0, 1)
end

local function smoothstep(e0: number, e1: number, x: number): number
	if e0 == e1 then
		return if x >= e1 then 1 else 0
	end
	local t = clamp01((x - e0) / (e1 - e0))
	return t * t * (3 - 2 * t)
end

local function lerp(a: number, b: number, t: number): number
	return a + (b - a) * t
end

-- Mass-radius relation (rocky: R ~ M^0.27; ice-rich bodies are ~13% larger for the same mass)
function PlanetPhysics.RadiusEarth(massEarth: number, iceRich: boolean): number
	local r = math.pow(math.max(massEarth, 1e-5), 0.27)
	return if iceRich then r * 1.13 else r
end

-- Cosmic shoreline: v_esc / 6.2 km/s to the 4th power against insolation (fits Mars as the edge,
-- Titan inside, Callisto / Mercury / the Moon outside). Red dwarfs strip harder (flares, XUV).
local SHORE_V0 = 6.2
local function shoreline(vEsc: number, flux: number, starClass: string?): number
	local xuv = if starClass == "M" then 3 elseif starClass == "K" then 1.5 elseif starClass == "O" or starClass == "B" then 2 else 1
	return math.pow(vEsc / SHORE_V0, 4) / math.max(flux * xuv, 1e-4)
end

-- Grey optical depths (tuned: Venus 92 bar CO2 -> 737 K, Mars 6 mbar -> +5 K, Earth -> 288 K)
local function tauCO2(p: number): number
	-- band-centre saturation at low pressure, pressure broadening at high (Mars ~+3 K, Venus ~3.2x Teq)
	p = math.max(p, 0)
	return 0.6 * math.pow(p, 0.4) + 0.5 * math.pow(p, 1.25)
end

local function tauWater(t: number, water: number, totalP: number): number
	if water <= 0.01 or t < 200 then
		return 0
	end
	-- vapour rises ~exponentially with temperature (Clausius-Clapeyron); more air broadens the lines
	-- Real water feedback roughly doubles a warming, it does not run away below the runaway limit
	-- (that is handled separately from the sunlight). The old e-folding of 20 K tipped an Earth with
	-- 20% more mass or 50% more water into a 380 K steam bath, so: 34 K, more water only helps a
	-- little (the air is already near saturation), and a soft ceiling.
	local v = 0.81 * math.exp((t - 288) / 34) * math.pow(math.min(water, 3), 0.25) * math.pow(math.clamp(totalP, 0.05, 4), 0.25)
	return 3.5 * v / (3.5 + v)
end

local function tauN2CH4(p: number, t: number): number
	-- collision-induced N2/CH4/H2 absorption (Titan); only matters on cold worlds
	return 0.95 * math.pow(math.max(p, 0), 1.25) * smoothstep(260, 120, t)
end

-- Physical pressure -> the pressure the scattering renderer expects (its presets were tuned with
-- Mars ~0.16 and Venus-like shrouds ~2.5 for a good-looking sky)
function PlanetPhysics.VisualPressure(p: number): number
	if p <= 1e-5 then
		return 0
	end
	if p < 1 then
		return math.pow(p, 0.4)
	end
	return 1 + 0.8 * math.log10(p)
end

-- Plant pigment by star colour (light-harvesting tuned to the peak of the spectrum reaching the ground)
function PlanetPhysics.PlantColor(starTempK: number): Color3
	if starTempK < 3900 then
		return Color3.fromRGB(46, 24, 44) -- near-black purple: absorb every photon of a dim red sun
	elseif starTempK < 5200 then
		return Color3.fromRGB(86, 82, 34) -- olive / ochre
	elseif starTempK < 6300 then
		return Color3.fromRGB(44, 86, 40) -- green
	end
	return Color3.fromRGB(34, 86, 96) -- blue-green: reflect the harsh blue
end

function PlanetPhysics.Evaluate(i: Inputs): Result
	local notes: { string } = {}
	local M = math.max(i.MassEarth, 1e-5)
	local Rr = PlanetPhysics.RadiusEarth(M, i.IceRich)
	local vEsc = 11.19 * math.sqrt(M / Rr)
	local flux = math.max(i.Flux, 1e-5)
	local shore = shoreline(vEsc, flux, i.StarClass)
	local retain = smoothstep(0.45, 2.5, shore) -- 0 = all air lost, 1 = fully kept
	local tidal = math.max(i.TidalHeat, 0)

	-- interior: radiogenic heat (bigger worlds stay active longer) + tidal flexing
	local radiogenic = math.pow(M, 0.5) * math.clamp(1.6 - i.AgeGyr * 0.18, 0.25, 1.6)
	local volcanism = radiogenic * 0.55 + tidal / 160
	local tectonics = (M > 0.3 and M < 6 and i.Water > 0.08 and not i.IceRich and radiogenic > 0.45)

	-- internal heat flux shows up as a floor on the surface temperature (tidal hot moons)
	local tInternal = tidal * 0.35

	local water = math.max(i.Water, 0)
	local waterInventory = water
	local volatiles = math.max(i.Volatiles, 0)

	local albedo = 0.3
	local co2 = 0.0004
	local n2 = 0.78 * volatiles * math.pow(M, 0.6) * retain * retain
	local ch4 = 0
	local comp = "None"
	local runaway = false
	local thermostat = false
	local snowball = false
	local clouds = 0
	local cloudKind = "None"
	local haze = 0
	local iceFrac = 0
	local t = 250
	local teq = 250
	local tau = 0
	local waterLeft = water
	-- weak grip on air: water vapour is split by starlight and the hydrogen escapes (Mars)
	if not i.IceRich and water > 0.05 then
		local keep = smoothstep(0.12, 0.45, retain)
		waterLeft = water * keep
		if keep < 0.5 then
			table.insert(notes, "Too weak a grip on its air: most of its water escaped to space, what is left is frozen at the poles")
		end
	end

	-- 1) Runaway greenhouse: an ocean under too much sunlight boils; hydrogen escapes and the CO2
	--    that oceans would have locked away stays in the air (Venus). Threshold ~1.1 x Earth's
	--    sunlight for Earth-size worlds, lower for small ones (weaker gravity, taller moist layer).
	local runawayFlux = 1.1 * math.pow(M, 0.06)
	if water > 0.05 and not i.IceRich and flux > runawayFlux and retain > 0.05 then
		runaway = true
		if i.AgeGyr > 0.6 then
			waterLeft = 0
			table.insert(notes, "Too much sunlight for its oceans: they boiled away (runaway greenhouse) and the water was lost to space")
		else
			table.insert(notes, "Too much sunlight for its oceans: they are boiling into a steam atmosphere (runaway greenhouse)")
		end
	end

	-- 2) Composition and pressure (before temperature iteration)
	if retain <= 0.08 then
		comp = "None"
		n2 = 0
		co2 = 0
		if tidal >= 150 and not i.IceRich then
			comp = "SO2" -- volcanic plumes keep a thin veil (Io)
			table.insert(notes, "Too light to hold air in this sunlight, but tidal volcanoes keep a thin sulfur-dioxide veil")
		else
			table.insert(notes, if shore < 0.45 then "Too light to hold air in this much sunlight: airless" else "Air mostly lost to space")
		end
	elseif i.IceRich then
		-- cold, volatile-rich: N2 with methane (Titan / Triton / Pluto)
		ch4 = 0.05 * volatiles * retain
		n2 = 1.2 * volatiles * math.pow(M / 0.0225, 0.5) * retain * retain
		comp = "N2CH4"
	else
		-- outgassed CO2: kept in the air unless oceans + plate tectonics lock it into rock
		local outgassedCO2 = 90 * math.pow(M / 0.815, 1.0) * volatiles * retain
		if runaway then
			co2 = outgassedCO2
			comp = if waterLeft > 0 then "Steam" else "CO2"
		elseif waterLeft > 0.05 and tectonics then
			co2 = 0.0004 -- regulated below by the thermostat
			comp = "N2CO2"
			thermostat = true
		elseif waterLeft > 0.05 then
			-- stagnant lid: little recycling, moderate CO2 build-up
			co2 = math.min(outgassedCO2, 0.6 * volatiles * retain + 0.002)
			comp = "N2CO2"
		else
			-- dry: CO2 stays, scaled by how much air the world can keep (Mars thin, Venus thick)
			co2 = outgassedCO2 * math.pow(retain, 4)
			comp = "CO2"
		end
	end

	-- 3) Energy balance with feedbacks
	local lifeAllowed = i.Life ~= false
	for iter = 1, 40 do
		local p = n2 + co2 + ch4 + (if comp == "Steam" then 0.5 * waterLeft * retain * 100 else 0)
		if waterLeft > 0.05 and not i.IceRich then
			iceFrac = smoothstep(272, 228, t) * 0.92 + smoothstep(282, 262, t) * 0.08
			local wet = math.min(waterLeft, 2)
			clouds = clamp01((0.32 + 0.22 * wet) * smoothstep(230, 290, t) + smoothstep(320, 380, t) * 0.35)
			cloudKind = "Water"
		elseif i.IceRich then
			iceFrac = 1
			clouds = if ch4 > 0.01 and p > 0.3 then 0.2 else 0
			cloudKind = if clouds > 0 then "Methane" else "None"
		else
			iceFrac = 0
			clouds = 0
			cloudKind = "None"
		end
		if comp == "CO2" and p > 10 then
			clouds = clamp01(0.92 + 0.08 * smoothstep(10, 30, p)) -- H2SO4 cloud deck of a Venus
			cloudKind = "H2SO4"
		elseif comp == "CO2" and p > 0.002 then
			clouds = 0.08 -- dust and thin CO2 / water-ice cloud (Mars)
			cloudKind = "Dust"
		elseif comp == "Steam" then
			clouds = 0.95
			cloudKind = "Water"
		end

		-- photochemical haze: methane broken by starlight into tholins (Titan, orange); SO2 aerosols
		haze = 0
		if ch4 > 0.005 and p > 0.15 then
			haze = clamp01(0.35 + 0.5 * smoothstep(0.3, 1.8, p)) * smoothstep(0.0004, 0.008, flux)
		elseif comp == "CO2" and p > 10 then
			haze = 0.6
		end

		local surfA: number
		if i.IceRich then
			surfA = if haze > 0.3 then 0.22 else 0.6
		elseif waterLeft > 0.05 then
			local seaFrac = math.clamp(0.45 + 0.18 * waterLeft, 0, 0.98)
			surfA = lerp(seaFrac * 0.07 + (1 - seaFrac) * 0.24, 0.62, iceFrac)
		elseif comp == "None" or comp == "SO2" then
			surfA = if tidal >= 150 then 0.5 else 0.12 -- sulfur frost is bright, old regolith dark
		else
			surfA = 0.22
		end
		local cloudA = if cloudKind == "H2SO4" then 0.8 elseif cloudKind == "Water" then 0.5 else 0.35
		albedo = lerp(surfA, cloudA, clouds)
		albedo = lerp(albedo, 0.3, haze * 0.4)

		-- haze absorbs high up and cools the ground a little (anti-greenhouse, Titan ~9 K)
		local absorbed = flux * (1 - albedo) * (1 - 0.1 * haze)
		teq = 278.6 * math.pow(math.max(absorbed, 1e-6), 0.25)
		local teqInt = math.pow(teq ^ 4 + tInternal ^ 4, 0.25)

		tau = tauCO2(co2) * math.pow(math.clamp(p, 0.01, 100) / math.max(co2, 1e-6), 0.12)
			+ tauWater(t, if comp == "Steam" then 3 else waterLeft, p) + tauN2CH4(n2 + ch4, t)
		if comp == "None" or comp == "SO2" then
			tau = 0
		end
		local tNew = teqInt * math.pow(1 + 0.75 * tau, 0.25)

		-- CO2 thermostat: weathering slows when cold (CO2 builds up), speeds up when warm
		if thermostat then
			local target = 286 + 22 * (math.sqrt(flux) - 1)
			co2 = math.clamp(co2 * math.exp((target - tNew) / (if iter < 20 then 14 else 40)), 0.0002, 8 * volatiles + 0.5)
		end
		t = lerp(t, tNew, if iter < 30 then 0.5 else 1)
		-- freeze-out: too cold and the air itself snows onto the ground (Triton, Pluto, cold CO2 worlds)
		n2 = math.min(n2, math.exp(10.9 - 839 / math.max(t, 20)))
		ch4 = math.min(ch4, math.exp(9.59 - 1064 / math.max(t, 20)))
		if not thermostat or t < 205 then
			co2 = math.min(co2, math.exp(17.06 - 3327 / math.max(t, 40)))
		end
	end

	local pressure = n2 + co2 + ch4
	if comp == "Steam" then
		pressure += 0.5 * waterLeft * retain * 100
	end
	if comp == "SO2" then
		pressure = 1e-6
	end
	if comp == "N2CO2" and lifeAllowed and t > 262 and t < 330 and i.AgeGyr > 1.2 then
		comp = "N2O2"
	end
	if t > 1500 and comp ~= "None" then
		comp = "RockVapour"
	end

	if waterLeft > 0.05 and not i.IceRich and iceFrac > 0.85 then
		snowball = true
		table.insert(notes, if thermostat then "Too little sunlight even for a CO2-thick sky: ice spread, reflected the light and froze it over (snowball)" else "Ice spread, reflected the sunlight and froze the whole world over (snowball)")
	end
	if thermostat and not snowball then
		table.insert(notes, string.format("Oceans and active geology hold CO2 at %.2g bar, keeping it mild (carbonate-silicate thermostat)", co2))
	end
	if comp == "CO2" and pressure > 10 and not runaway then
		table.insert(notes, "No oceans to lock CO2 into rock: a thick CO2 shroud traps the heat")
	end
	if comp == "N2CH4" and haze > 0.3 then
		table.insert(notes, "Sunlight breaks the methane into an orange tholin haze")
	end

	local pEff = pressure * math.pow(288 / math.max(t, 40), 1.5)
	local latDelta = 70 / (1 + 0.52 * math.pow(pEff, 0.7))
	local s2 = math.sin(math.rad(i.TiltDeg)) ^ 2
	latDelta *= math.clamp(1.25 - 1.6 * s2, -0.4, 1.25)
	local dayNight = 0
	local eyeball = false
	if i.LockedToStar then
		dayNight = 160 / (1 + 1.6 * math.pow(pEff, 0.8))
		if dayNight > 60 and waterLeft > 0.05 and t > 200 and t < 320 then
			eyeball = true
			table.insert(notes, "Locked facing its star with thin air: open sea under the sun, ice on the night side (eyeball world)")
		end
	end

	local waterState = "Dry"
	local liquid: string? = nil
	if i.IceRich then
		if tidal >= 30 or (M > 0.3) then
			waterState = "SubsurfaceOcean"
			table.insert(notes, "Tidal heating keeps an ocean liquid under the ice shell: cracked, resurfaced ice")
		else
			waterState = "IceShell"
		end
		if comp == "N2CH4" and pressure > 0.4 and t > 86 and t < 184 + 20 * (pressure - 1) then
			liquid = "Hydrocarbon"
			table.insert(notes, if t < 112 then "Cold enough for methane-ethane seas and methane rain" else "Methane boils here, but ethane seas survive")
		end
	elseif runaway and waterLeft <= 0 then
		waterState = "Boiled"
	elseif waterLeft > 0.05 then
		waterState = if snowball then "Frozen" elseif water >= 2 then "OceanWorld" else "Oceans"
		if t < 200 then
			waterState = "Frozen"
		end
		if not snowball and t >= 200 and t < 390 then
			liquid = "Water"
		end
	end
	if waterState == "Dry" and not runaway and not i.IceRich and waterInventory > 0.05 and t < 290 then
		waterState = "PolarIce"
	end
	if tidal >= 150 and not i.IceRich and t < 600 then
		liquid = liquid or "Sulfur"
		table.insert(notes, "Tidal flexing drives constant volcanism: sulfur plains and lava calderas")
	end
	if t > 950 then
		liquid = "Lava"
	end

	local resurf = clamp01(volcanism * 0.6 + (if tectonics then 0.5 else 0) + smoothstep(0.05, 1, pressure) * 0.6 + (if waterState == "SubsurfaceOcean" then 0.5 else 0))
	local craters = clamp01((1 - resurf) * smoothstep(0.2, 3, i.AgeGyr))
	local weathering = if pressure < 0.01 then smoothstep(0.3, 3.5, i.AgeGyr) else 0

	local life = lifeAllowed and liquid == "Water" and t > 258 and t < 330 and pressure > 0.3 and i.AgeGyr > 0.8 and not snowball
	if life then
		table.insert(notes, "Liquid water, mild climate and time: plant life, coloured for this star")
	end

	local hazeTint = if comp == "N2CH4" then Color3.fromRGB(214, 150, 70) elseif comp == "CO2" then Color3.fromRGB(232, 214, 160) else Color3.fromRGB(220, 220, 220)
	local cloudTint = if cloudKind == "H2SO4" then Color3.fromRGB(240, 226, 178)
		elseif cloudKind == "Methane" then Color3.fromRGB(232, 196, 140)
		elseif cloudKind == "Dust" then Color3.fromRGB(226, 190, 150)
		else Color3.fromRGB(244, 248, 254)

	local res: Result = {
		MassEarth = M,
		RadiusEarth = Rr,
		EscapeKms = vEsc,
		Flux = flux,
		Shoreline = shore,
		PressureAtm = pressure,
		VisualPressure = PlanetPhysics.VisualPressure(pressure),
		Composition = comp,
		CO2Atm = co2,
		Haze = haze,
		HazeTint = hazeTint,
		Clouds = clouds,
		CloudKind = cloudKind,
		CloudTint = cloudTint,
		Albedo = albedo,
		TeqK = teq,
		GreenhouseK = t - math.pow(teq ^ 4 + tInternal ^ 4, 0.25),
		SurfaceTempK = t,
		LatDelta = latDelta,
		DayNightK = dayNight,
		WaterState = waterState,
		SurfaceLiquid = liquid,
		IceFrac = iceFrac,
		Volcanism = volcanism,
		Tectonics = tectonics,
		Craters = craters,
		Weathering = weathering,
		Life = life,
		PlantColor = PlanetPhysics.PlantColor(i.StarTempK),
		Runaway = runaway,
		Thermostat = thermostat,
		Snowball = snowball,
		Eyeball = eyeball,
		Notes = notes,
		Label = "",
		Description = "",
	}
	res.Label, res.Description = PlanetPhysics.Describe(res, i)
	return res
end

local COMP_NAME: { [string]: string } = {
	None = "no air",
	SO2 = "a trace of sulfur dioxide",
	CO2 = "carbon dioxide",
	N2CO2 = "nitrogen and carbon dioxide",
	N2O2 = "nitrogen and oxygen",
	N2CH4 = "nitrogen and methane",
	Steam = "steam and carbon dioxide",
	RockVapour = "rock vapour",
}

function PlanetPhysics.Describe(r: Result, i: Inputs): (string, string)
	local t = r.SurfaceTempK
	local label: string
	if r.Composition == "None" or r.Composition == "SO2" then
		if r.SurfaceLiquid == "Sulfur" then
			label = "Tidally heated volcanic moon"
		elseif i.IceRich then
			label = if r.WaterState == "SubsurfaceOcean" then "Ice shell over a hidden ocean" else "Airless ice world"
		elseif t > 950 then
			label = "Airless lava world"
		else
			label = if r.Craters > 0.5 then "Airless cratered world" else "Airless rocky world"
		end
	elseif r.SurfaceLiquid == "Hydrocarbon" then
		label = "Hazy world with methane seas"
	elseif i.IceRich then
		label = if r.Haze > 0.3 then "Hazy icy world" elseif r.WaterState == "SubsurfaceOcean" then "Frozen world with a hidden ocean" else "Frozen nitrogen world"
	elseif r.Runaway then
		label = if r.Composition == "Steam" then "Steam world (runaway greenhouse)" else "Runaway greenhouse world"
	elseif r.Eyeball then
		label = "Eyeball world"
	elseif r.Snowball then
		label = "Snowball world"
	elseif r.SurfaceLiquid == "Water" then
		label = if t > 310 then "Hot ocean world" elseif t < 270 then "Cold ocean world" else (if r.Life then "Living world" else "Temperate world")
	elseif r.PressureAtm > 10 then
		label = "Greenhouse shroud world"
	elseif r.PressureAtm < 0.05 then
		label = if r.WaterState == "PolarIce" then "Cold desert with ice caps" else "Thin-air desert world"
	else
		label = "Dry desert world"
	end
	local desc = string.format("%d K average, %s at %s bar.", math.floor(t + 0.5), COMP_NAME[r.Composition] or r.Composition,
		if r.PressureAtm >= 0.01 then string.format("%.2g", r.PressureAtm) else "~0")
	if #r.Notes > 0 then
		desc ..= " " .. table.concat(r.Notes, ". ") .. "."
	end
	return label, desc
end

return PlanetPhysics

