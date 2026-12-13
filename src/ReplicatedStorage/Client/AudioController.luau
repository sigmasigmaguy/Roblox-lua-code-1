--!strict
-- AudioController: 7-layer dynamic spacecraft & planetary audio engine
-- Built exclusively from the 6 verified free Roblox Creator Store audio assets,
-- shaped via EqualizerSoundEffect, PitchShiftSoundEffect, DistortionSoundEffect,
-- and ReverbSoundEffect for rich layered realism.

local SoundService = game:GetService("SoundService")

local AudioController = {}

-- ONLY verified free Creator Store sound IDs (from game_audit.md)
local ASSETS = {
	EngineHum = "rbxassetid://9112795571",       -- ProSoundEffects: Hollow Rumble 2 (Loop)
	PulseRoar = "rbxassetid://9126232239",       -- ProSoundEffects: Whoosh Phased Fiery
	ScanPing = "rbxassetid://9119103113",        -- ProSoundEffects: Shortwave Telemetry
	DiscoveryChime = "rbxassetid://79679432766240", -- Quest Complete Chime
	SpaceAmbience = "rbxassetid://9112775624",   -- ProSoundEffects: Eerie Presence 3 (Loop)
	PlanetAmbience = "rbxassetid://9112775414",  -- ProSoundEffects: Eerie Ambience 2 (Loop)
}

-- Planet-archetype atmospheric ambience tonal profiles
local ARCHETYPE_PROFILES: { [string]: { Speed: number, Low: number, Mid: number, High: number, VolScale: number } } = {
	Terrestrial = { Speed = 1.00, Low = 0, Mid = 1, High = 2, VolScale = 1.00 },
	Oceanic = { Speed = 0.94, Low = 2, Mid = 2, High = 1, VolScale = 1.05 },
	Desert = { Speed = 1.12, Low = -4, Mid = 3, High = 5, VolScale = 1.10 },
	Volcanic = { Speed = 0.68, Low = 6, Mid = 1, High = -6, VolScale = 1.20 },
	VolcanicSulfur = { Speed = 0.74, Low = 5, Mid = 2, High = -4, VolScale = 1.15 },
	Cryogenic = { Speed = 1.24, Low = -8, Mid = 0, High = 7, VolScale = 0.95 },
	CryovolcanicIcy = { Speed = 1.20, Low = -6, Mid = 0, High = 6, VolScale = 0.90 },
	HazyAtmospheric = { Speed = 0.84, Low = 3, Mid = 2, High = -5, VolScale = 1.15 },
	SuperEarth = { Speed = 0.92, Low = 3, Mid = 2, High = 1, VolScale = 1.10 },
	GasGiant = { Speed = 0.62, Low = 7, Mid = 2, High = -8, VolScale = 1.25 },
	IceGiant = { Speed = 0.78, Low = 4, Mid = 1, High = 4, VolScale = 1.15 },
	Barren = { Speed = 0.88, Low = -4, Mid = -4, High = -6, VolScale = 0.25 },
	CrateredRocky = { Speed = 0.88, Low = -4, Mid = -4, High = -6, VolScale = 0.25 },
	CapturedIrregular = { Speed = 0.88, Low = -4, Mid = -4, High = -6, VolScale = 0.20 },
}

local audioGroup: SoundGroup? = nil

-- Layer 1: Dual-layer main engine (sub-bass rumble + plasma turbine)
local sndEngineBass: Sound? = nil
local sndEngineTurbine: Sound? = nil
local turbinePitchEffect: PitchShiftSoundEffect? = nil

-- Layer 2: Pulse drive / afterburner roar
local sndPulse: Sound? = nil

-- Layer 3: RCS thruster nitrogen gas puffs (continuous + burst)
local sndRCSLoop: Sound? = nil
local sndRCSBurst: Sound? = nil

-- Layer 4: Landing gear & canopy hydraulics + mechanical lock
local sndHydraulic: Sound? = nil
local sndMechLock: Sound? = nil

-- Layer 5: Atmospheric wind & re-entry plasma roar
local sndAtmoWind: Sound? = nil
local sndReentryRoar: Sound? = nil

-- Layer 6: Cockpit avionics hum + Deep Space / Planet-Archetype ambience
local sndCockpitHum: Sound? = nil
local sndSpaceAmb: Sound? = nil
local sndPlanetAmb: Sound? = nil
local planetAmbEQ: EqualizerSoundEffect? = nil

-- Layer 7: Telemetry, landing, warning & discovery chimes
local sndScan: Sound? = nil
local sndChime: Sound? = nil
local sndWarning: Sound? = nil

local lastRCSBurstTime = 0
local lastWarningTime = 0
local currentArchetype = "Terrestrial"
local initialized = false

local function makeSound(name: string, id: string, looped: boolean, volume: number, speed: number?): Sound
	local s = Instance.new("Sound")
	s.Name = name
	s.SoundId = id
	s.Looped = looped
	s.Volume = volume
	s.PlaybackSpeed = speed or 1.0
	s.SoundGroup = audioGroup
	s.Parent = audioGroup
	return s
end

local function addEQ(parent: Sound, low: number, mid: number, high: number): EqualizerSoundEffect
	local eq = Instance.new("EqualizerSoundEffect")
	eq.LowGain = low
	eq.MidGain = mid
	eq.HighGain = high
	eq.Parent = parent
	return eq
end

local function addPitch(parent: Sound, octave: number): PitchShiftSoundEffect
	local ps = Instance.new("PitchShiftSoundEffect")
	ps.Octave = octave
	ps.Parent = parent
	return ps
end

local function addDistortion(parent: Sound, level: number): DistortionSoundEffect
	local dist = Instance.new("DistortionSoundEffect")
	dist.Level = level
	dist.Parent = parent
	return dist
end

local function addReverb(parent: Sound, decayTime: number, wetLevel: number, dryLevel: number): ReverbSoundEffect
	local rev = Instance.new("ReverbSoundEffect")
	rev.DecayTime = decayTime
	rev.WetLevel = wetLevel
	rev.DryLevel = dryLevel
	rev.Parent = parent
	return rev
end

function AudioController.Init()
	if initialized and audioGroup and audioGroup.Parent then
		return
	end
	initialized = true

	local existing = SoundService:FindFirstChild("SpaceAudio")
	if existing then
		existing:Destroy()
	end

	local grp = Instance.new("SoundGroup")
	grp.Name = "SpaceAudio"
	grp.Volume = 0.88
	grp.Parent = SoundService
	audioGroup = grp

	-- Layer 1: Dual-layer Main Engine
	sndEngineBass = makeSound("EngineSubBass", ASSETS.EngineHum, true, 0, 0.56)
	addEQ(sndEngineBass :: Sound, 7, -8, -22)

	sndEngineTurbine = makeSound("EngineTurbine", ASSETS.EngineHum, true, 0, 1.05)
	addEQ(sndEngineTurbine :: Sound, -14, 5, 6)
	turbinePitchEffect = addPitch(sndEngineTurbine :: Sound, 1.48)

	-- Layer 2: Pulse Drive / Afterburner Roar
	sndPulse = makeSound("PulseRoar", ASSETS.PulseRoar, true, 0, 1.15)
	addEQ(sndPulse :: Sound, 4, 2, 1)
	addDistortion(sndPulse :: Sound, 0.16)

	-- Layer 3: RCS Thruster Nitrogen Gas Puffs
	sndRCSLoop = makeSound("RCSLoop", ASSETS.PulseRoar, true, 0, 2.55)
	addEQ(sndRCSLoop :: Sound, -32, -8, 10)
	addPitch(sndRCSLoop :: Sound, 1.55)

	sndRCSBurst = makeSound("RCSBurst", ASSETS.PulseRoar, false, 0.24, 2.75)
	addEQ(sndRCSBurst :: Sound, -34, -10, 10)
	addPitch(sndRCSBurst :: Sound, 1.65)

	-- Layer 4: Landing Gear & Canopy Hydraulics + Mechanical Lock
	sndHydraulic = makeSound("HydraulicServo", ASSETS.EngineHum, false, 0.34, 1.72)
	addEQ(sndHydraulic :: Sound, -14, 7, 3)
	addPitch(sndHydraulic :: Sound, 1.45)

	sndMechLock = makeSound("MechLock", ASSETS.ScanPing, false, 0.32, 0.44)
	addEQ(sndMechLock :: Sound, 6, -4, -18)

	-- Layer 5: Atmospheric Wind & Re-Entry Plasma Roar
	sndAtmoWind = makeSound("AtmoWind", ASSETS.PlanetAmbience, true, 0, 1.35)
	addEQ(sndAtmoWind :: Sound, -10, 3, 7)

	sndReentryRoar = makeSound("ReentryPlasma", ASSETS.PulseRoar, true, 0, 0.86)
	addEQ(sndReentryRoar :: Sound, 6, 4, -2)
	addDistortion(sndReentryRoar :: Sound, 0.38)

	-- Layer 6: Cockpit Avionics Hum + Space/Planet Ambience
	sndCockpitHum = makeSound("CockpitAvionics", ASSETS.SpaceAmbience, true, 0, 1.28)
	addEQ(sndCockpitHum :: Sound, -6, 4, -8)

	sndSpaceAmb = makeSound("SpaceAmbience", ASSETS.SpaceAmbience, true, 0.12, 0.88)
	addReverb(sndSpaceAmb :: Sound, 2.4, -10, 0)

	sndPlanetAmb = makeSound("PlanetAmbience", ASSETS.PlanetAmbience, true, 0.14, 1.0)
	planetAmbEQ = addEQ(sndPlanetAmb :: Sound, 0, 1, 2)

	-- Layer 7: Telemetry, Discovery & Warning Chimes
	sndScan = makeSound("ScanPing", ASSETS.ScanPing, false, 0.42, 1.06)
	sndChime = makeSound("DiscoveryChime", ASSETS.DiscoveryChime, false, 0.50, 1.0)
	addReverb(sndChime :: Sound, 1.8, -14, 0)

	sndWarning = makeSound("WarningBeep", ASSETS.ScanPing, false, 0.36, 1.72)
	addEQ(sndWarning :: Sound, -12, 6, 8)

	-- Start continuous layers silently
	for _, s in {
		sndEngineBass,
		sndEngineTurbine,
		sndPulse,
		sndRCSLoop,
		sndAtmoWind,
		sndReentryRoar,
		sndCockpitHum,
		sndSpaceAmb,
		sndPlanetAmb,
	} do
		if s then
			s:Play()
		end
	end
end

-- Supports both legacy 4-arg call and extended 7-arg call; `isReentry` may be boolean or heat01 number
function AudioController.UpdateFlightAudio(
	isPiloting: boolean,
	speed: number,
	isPulse: boolean,
	isReentry: boolean | number,
	atmoAlpha: number?,
	throttle01: number?,
	rcsActive: boolean?
)
	local safeSpeed = math.max(0, speed or 0)
	local aAlpha = math.clamp(atmoAlpha or 0, 0, 1)
	local heat01 = if type(isReentry) == "number"
		then math.clamp(isReentry, 0, 1)
		elseif isReentry == true then 0.85
		else 0

	local speedNorm = math.clamp(safeSpeed / 480, 0, 1.5)
	local thr = if type(throttle01) == "number"
		then math.clamp(math.abs(throttle01), 0, 1)
		else math.clamp(speedNorm, 0, 1)

	-- Layer 1: Dual-layer Main Engine
	if sndEngineBass then
		local targetVol = if isPiloting then math.clamp(0.10 + thr * 0.26 + speedNorm * 0.10, 0.10, 0.46) else 0
		local targetPitch = if isPiloting then math.clamp(0.50 + thr * 0.28 + speedNorm * 0.16, 0.50, 0.98) else 0.52
		sndEngineBass.Volume += (targetVol - sndEngineBass.Volume) * 0.14
		sndEngineBass.PlaybackSpeed += (targetPitch - sndEngineBass.PlaybackSpeed) * 0.14
	end

	if sndEngineTurbine then
		local targetVol = if isPiloting then math.clamp(0.04 + thr * 0.20 + (if isPulse then 0.12 else 0), 0, 0.36) else 0
		local targetPitch = if isPiloting
			then math.clamp(0.88 + thr * 0.65 + (if isPulse then 0.35 else 0), 0.85, 1.95)
			else 0.9
		sndEngineTurbine.Volume += (targetVol - sndEngineTurbine.Volume) * 0.14
		sndEngineTurbine.PlaybackSpeed += (targetPitch - sndEngineTurbine.PlaybackSpeed) * 0.14
		if turbinePitchEffect then
			local targetOctave = if isPulse then 1.72 else (1.35 + thr * 0.28)
			turbinePitchEffect.Octave += (targetOctave - turbinePitchEffect.Octave) * 0.12
		end
	end

	-- Layer 2: Pulse Drive / Afterburner Roar
	if sndPulse then
		local targetVol = if isPiloting and isPulse then 0.40 else 0
		local targetPitch = if isPulse then 1.28 else 1.0
		sndPulse.Volume += (targetVol - sndPulse.Volume) * 0.12
		sndPulse.PlaybackSpeed += (targetPitch - sndPulse.PlaybackSpeed) * 0.12
	end

	-- Layer 3: Continuous RCS hiss while maneuvering
	if sndRCSLoop then
		local targetVol = if isPiloting and rcsActive == true then 0.14 else 0
		sndRCSLoop.Volume += (targetVol - sndRCSLoop.Volume) * 0.28
	end

	-- Layer 5: Atmospheric Wind & Re-Entry Plasma Roar
	if sndAtmoWind then
		local windFactor = if isPiloting then (aAlpha * math.clamp(safeSpeed / 260, 0, 1)) else 0
		local targetVol = windFactor * 0.28
		local targetPitch = 0.95 + windFactor * 0.72
		sndAtmoWind.Volume += (targetVol - sndAtmoWind.Volume) * 0.12
		sndAtmoWind.PlaybackSpeed += (targetPitch - sndAtmoWind.PlaybackSpeed) * 0.12
	end

	if sndReentryRoar then
		local targetVol = if isPiloting and heat01 > 0.05 then math.clamp(heat01 * 0.46, 0, 0.46) else 0
		local targetPitch = 0.78 + heat01 * 0.32
		sndReentryRoar.Volume += (targetVol - sndReentryRoar.Volume) * 0.12
		sndReentryRoar.PlaybackSpeed += (targetPitch - sndReentryRoar.PlaybackSpeed) * 0.12
	end

	-- Layer 6: Cockpit Avionics Hum
	if sndCockpitHum then
		local targetVol = if isPiloting then 0.085 else 0
		sndCockpitHum.Volume += (targetVol - sndCockpitHum.Volume) * 0.10
	end
end

function AudioController.UpdateAtmosphere(atmoAlpha: number, archetype: string?)
	local a = math.clamp(atmoAlpha or 0, 0, 1)
	if type(archetype) == "string" and #archetype > 0 then
		currentArchetype = archetype
	end

	local profile = ARCHETYPE_PROFILES[currentArchetype] or ARCHETYPE_PROFILES.Terrestrial

	if sndSpaceAmb then
		local target = (1 - a) * 0.13
		sndSpaceAmb.Volume += (target - sndSpaceAmb.Volume) * 0.10
	end

	if sndPlanetAmb then
		local target = a * 0.15 * profile.VolScale
		sndPlanetAmb.Volume += (target - sndPlanetAmb.Volume) * 0.10
		sndPlanetAmb.PlaybackSpeed += (profile.Speed - sndPlanetAmb.PlaybackSpeed) * 0.08
		if planetAmbEQ then
			planetAmbEQ.LowGain += (profile.Low - planetAmbEQ.LowGain) * 0.08
			planetAmbEQ.MidGain += (profile.Mid - planetAmbEQ.MidGain) * 0.08
			planetAmbEQ.HighGain += (profile.High - planetAmbEQ.HighGain) * 0.08
		end
	end
end

function AudioController.PlayTakeoff()
	if sndPulse then
		sndPulse.PlaybackSpeed = 0.82
		sndPulse.Volume = 0.44
	end
	if sndEngineBass then
		sndEngineBass.Volume = math.max(sndEngineBass.Volume, 0.38)
	end
end

function AudioController.PlayLand()
	if sndMechLock then
		sndMechLock.PlaybackSpeed = 0.46
		sndMechLock.Volume = 0.38
		sndMechLock:Play()
	end
	if sndScan then
		sndScan.PlaybackSpeed = 0.74
		sndScan.Volume = 0.32
		sndScan:Play()
	end
end

function AudioController.PlayGearToggle(deploying: boolean)
	if sndHydraulic then
		sndHydraulic.PlaybackSpeed = if deploying then 1.55 else 1.85
		sndHydraulic.Volume = 0.30
		sndHydraulic.TimePosition = 0
		sndHydraulic:Play()
		task.delay(0.52, function()
			if sndHydraulic and sndHydraulic.IsPlaying then
				sndHydraulic:Stop()
			end
			if sndMechLock then
				sndMechLock.PlaybackSpeed = if deploying then 0.42 else 0.56
				sndMechLock.Volume = 0.30
				sndMechLock:Play()
			end
		end)
	end
end

function AudioController.PlayCanopyMove(opening: boolean)
	if sndHydraulic then
		sndHydraulic.PlaybackSpeed = if opening then 1.95 else 1.65
		sndHydraulic.Volume = 0.22
		sndHydraulic.TimePosition = 0
		sndHydraulic:Play()
		task.delay(0.40, function()
			if sndHydraulic and sndHydraulic.IsPlaying then
				sndHydraulic:Stop()
			end
		end)
	end
end

function AudioController.PlayRCSBurst()
	local now = os.clock()
	if now - lastRCSBurstTime < 0.22 then
		return
	end
	lastRCSBurstTime = now
	if sndRCSBurst then
		sndRCSBurst.PlaybackSpeed = 2.55 + math.random() * 0.35
		sndRCSBurst.TimePosition = 0
		sndRCSBurst:Play()
		task.delay(0.14, function()
			if sndRCSBurst and sndRCSBurst.IsPlaying then
				sndRCSBurst:Stop()
			end
		end)
	end
end

function AudioController.PlayWarningBeep()
	local now = os.clock()
	if now - lastWarningTime < 0.65 then
		return
	end
	lastWarningTime = now
	if sndWarning then
		sndWarning.PlaybackSpeed = 1.68
		sndWarning:Play()
	end
end

function AudioController.PlayScanPing()
	if sndScan then
		sndScan.PlaybackSpeed = 1.08
		sndScan.Volume = 0.42
		sndScan:Play()
	end
end

function AudioController.PlayDiscoveryChime()
	if sndChime then
		sndChime:Play()
	end
end

return AudioController

