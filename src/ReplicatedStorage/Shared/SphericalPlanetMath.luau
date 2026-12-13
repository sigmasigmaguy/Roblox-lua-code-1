--!strict
-- SphericalPlanetMath.luau
-- Multi-Archetype 3D Planetary Geology, 3D Voronoi Spherical Impact Craters, Oblate Banded Giants,
-- Analytical Planet-Local Smooth Normals, and Dual-Layer Swirling Coriolis Cloud Sampler.

local AtmosphericScattering = require(script.Parent:WaitForChild("AtmosphericScattering"))

local SphericalPlanetMath = {}

export type CubeFace = {
	Index: number,
	Name: string,
	Normal: Vector3,
	Right: Vector3,
	Up: Vector3,
}

SphericalPlanetMath.Faces = {
	{ Index = 1, Name = "Top",    Normal = Vector3.new(0, 1, 0),  Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 0, -1) },
	{ Index = 2, Name = "Bottom", Normal = Vector3.new(0, -1, 0), Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 0, 1) },
	{ Index = 3, Name = "Right",  Normal = Vector3.new(1, 0, 0),  Right = Vector3.new(0, 0, -1), Up = Vector3.new(0, 1, 0) },
	{ Index = 4, Name = "Left",   Normal = Vector3.new(-1, 0, 0), Right = Vector3.new(0, 0, 1),  Up = Vector3.new(0, 1, 0) },
	{ Index = 5, Name = "Front",  Normal = Vector3.new(0, 0, 1),  Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 1, 0) },
	{ Index = 6, Name = "Back",   Normal = Vector3.new(0, 0, -1), Right = Vector3.new(-1, 0, 0), Up = Vector3.new(0, 1, 0) },
} :: { CubeFace }

local PI_OVER_4 = math.pi * 0.25

local function smoothstep(edge0: number, edge1: number, x: number): number
	if edge1 == edge0 then
		return if x >= edge1 then 1 else 0
	end
	local t = math.clamp((x - edge0) / (edge1 - edge0), 0, 1)
	return t * t * (3 - 2 * t)
end

-- Fast zero-allocation deterministic 3D integer cell hash in [0, 1)
local function hash3(ix: number, iy: number, iz: number, seed: number): number
	local h = math.sin(ix * 127.1 + iy * 311.7 + iz * 74.7 + seed * 19.19) * 43758.5453
	return h - math.floor(h)
end

-- Deterministic 3D Voronoi Spherical Impact Crater Field
-- Returns (heightDeltaNorm, rimIntensity, bowlDepth)
-- Bowl depression + raised terraced rim + central rebound peak for large basins!
local function sampleCraterOctave(
	px: number,
	py: number,
	pz: number,
	freq: number,
	seed: number,
	fillProb: number
): (number, number, number)
	local sx = px * freq
	local sy = py * freq
	local sz = pz * freq
	local bx = math.floor(sx)
	local by = math.floor(sy)
	local bz = math.floor(sz)

	local bestDelta = 0.0
	local bestRim = 0.0
	local bestBowl = 0.0

	for dx = -1, 1 do
		local cx = bx + dx
		for dy = -1, 1 do
			local cy = by + dy
			for dz = -1, 1 do
				local cz = bz + dz
				local prob = hash3(cx, cy, cz, seed + 1.3)
				if prob < fillProb then
					local ox = cx + 0.18 + hash3(cx, cy, cz, seed + 11.7) * 0.64
					local oy = cy + 0.18 + hash3(cx, cy, cz, seed + 23.3) * 0.64
					local oz = cz + 0.18 + hash3(cx, cy, cz, seed + 37.9) * 0.64

					local ddx = sx - ox
					local ddy = sy - oy
					local ddz = sz - oz
					local d2 = ddx * ddx + ddy * ddy + ddz * ddz

					local craterR = 0.24 + hash3(cx, cy, cz, seed + 53.1) * 0.30
					local maxR = craterR * 1.35
					if d2 < maxR * maxR then
						local d = math.sqrt(d2) / craterR -- Normalized radial distance (1.0 = rim crest)
						local delta = 0.0
						local rim = 0.0
						local bowl = 0.0

						if d < 0.82 then
							-- Parabolic excavated bowl
							local u = d / 0.82
							delta = -(1.0 - u * u) * 0.85
							bowl = 1.0 - u * u
							-- Central rebound peak for larger basins
							if craterR > 0.40 and d < 0.24 then
								local pu = 1.0 - (d / 0.24)
								delta += pu * pu * 0.36
							end
						elseif d < 1.35 then
							-- Raised ejecta rim sloping outward
							local rt = (d - 0.82) / 0.53
							local rimShape = math.sin(rt * math.pi)
							delta = rimShape * rimShape * 0.30
							rim = rimShape
						end

						if math.abs(delta) > math.abs(bestDelta) then
							bestDelta = delta
						end
						if rim > bestRim then
							bestRim = rim
						end
						if bowl > bestBowl then
							bestBowl = bowl
						end
					end
				end
			end
		end
	end

	return bestDelta, bestRim, bestBowl
end

function SphericalPlanetMath.CubeFaceUVToUnitDir(faceIndex: number, u: number, v: number): Vector3
	local face = SphericalPlanetMath.Faces[faceIndex]
	local tu = math.tan(u * PI_OVER_4)
	local tv = math.tan(v * PI_OVER_4)
	return (face.Normal + face.Right * tu + face.Up * tv).Unit
end

function SphericalPlanetMath.GetTangentBasis(unitDir: Vector3): (Vector3, Vector3)
	local ref = if math.abs(unitDir.Y) < 0.92 then Vector3.yAxis else Vector3.zAxis
	local right = ref:Cross(unitDir).Unit
	local forward = unitDir:Cross(right).Unit
	return right, forward
end

-- Computes planet-local radial height across all 14 planetary & lunar archetypes
local sampleRawRadiusBase: (any, Vector3) -> number

-- Walking-scale micro relief. The large-scale geology above is authored on the unit sphere, so at the
-- new 16,400-stud radius its finest octave is ~2.5k studs wide. These octaves are defined in STUDS
-- (frequency proportional to R) so ground under the player has hills, knolls and rubble at any scale.
local function sampleMicroRelief(planet: any, unitDir: Vector3, R: number): number
	if R < 2500 then
		return 0
	end
	local archetype: string = planet.Archetype or "Terrestrial"
	if archetype == "GasGiant" or archetype == "IceGiant" then
		return 0
	end
	local seed: number = (planet.Seed or 42.7) * 0.37
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z
	local s1, s2, s3 = R / 620, R / 170, R / 46
	local n1 = math.noise(px * s1 + seed, py * s1 - seed, pz * s1)
	local r2 = 1 - math.abs(math.noise(px * s2 - seed, py * s2, pz * s2 + seed))
	local n3 = math.noise(px * s3 + 3.3, py * s3 + seed, pz * s3 - 7.1)
	local amp = 1.0
	if archetype == "Barren" or archetype == "CrateredRocky" or archetype == "CapturedIrregular" then
		amp = 0.8
	elseif archetype == "CryovolcanicIcy" or archetype == "Cryogenic" then
		amp = 0.55
	elseif archetype == "Desert" then
		amp = 0.7
	end
	local relief = n1 * 16 + (r2 * r2 - 0.45) * 6 + n3 * 1.4
	-- keep the starter plateau walkable
	if planet.LocalSpawnDir and planet.StarterPlateauRadius then
		local northArc = (unitDir - (planet.LocalSpawnDir :: Vector3)).Magnitude * R
		local flatOuter = math.max(R * 0.115, 108)
		amp *= 0.15 + 0.85 * smoothstep(R * 0.03, flatOuter, northArc)
	end
	return relief * amp
end

-- Walking-scale mountain sculpting. The continental ridges above are ~3.5k studs wide and only
-- ~140 m high, so mountain areas read as smooth domes up close. Where the base terrain is already
-- mountainous this adds a domain-warped ridged multifractal in STUDS: 1.1k-stud ridgelines with
-- sharp crests, 380-stud spurs that are strongest on the crests (as erosion leaves them), 130-stud
-- crags, and V-shaped gullies cut into the flanks. Peaks gain up to ~190 studs, valleys lose ~60.
local function sampleMountainDetail(planet: any, unitDir: Vector3, R: number, base: number): number
	if R < 2500 then
		return 0
	end
	local archetype: string = planet.Archetype or "Terrestrial"
	local gain = 0
	if archetype == "Terrestrial" or archetype == "Oceanic" or archetype == "SuperEarth" then
		gain = 1
	elseif archetype == "Desert" then
		gain = 0.55
	elseif archetype == "Cryogenic" then
		gain = 0.45
	end
	if gain == 0 then
		return 0
	end
	local oceanR: number = planet.OceanRadius or R
	local maxElev: number = math.max(planet.MaxElevation or 82, 1)
	local e01 = (base - oceanR) / maxElev
	local mtn = smoothstep(0.26, 0.6, e01)
	if mtn <= 0 then
		return 0
	end
	-- keep the starter plateau and the equator outpost as they are
	if planet.LocalSpawnDir then
		local northArc = (unitDir - (planet.LocalSpawnDir :: Vector3)).Magnitude * R
		mtn *= smoothstep(math.max(R * 0.115, 108), math.max(R * 0.2, 400), northArc)
		local eqArc = (unitDir - Vector3.xAxis).Magnitude * R
		mtn *= smoothstep(80, 320, eqArc)
		if mtn <= 0 then
			return 0
		end
	end
	local seed: number = (planet.Seed or 42.7) * 0.53
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z
	-- domain warp (~1.6k-stud field, up to ~380 studs of displacement) so ridgelines wander
	local sw = R / 1600
	local wa = 380 / R
	local qx = px + math.noise(px * sw + seed, py * sw, pz * sw) * wa
	local qy = py + math.noise(px * sw, py * sw + seed + 5.2, pz * sw) * wa
	local qz = pz + math.noise(px * sw, py * sw, pz * sw + seed + 9.7) * wa
	local s1, s2, s3, s4 = R / 1100, R / 380, R / 130, R / 240
	local n1 = math.clamp(1 - math.abs(math.noise(qx * s1 + seed, qy * s1, qz * s1)) * 2.2, 0, 1)
	local r1 = n1 * n1
	local n2 = math.clamp(1 - math.abs(math.noise(qx * s2 - seed, qy * s2 + 3.1, qz * s2)) * 2.2, 0, 1)
	local r2 = n2 * n2 * (0.3 + 0.7 * r1)
	local n3 = math.clamp(1 - math.abs(math.noise(qx * s3 + 7.7, qy * s3 - seed, qz * s3)) * 2.0, 0, 1)
	local r3 = n3 * n3 * (0.35 + 0.65 * r2)
	-- gullies: narrow valleys on the flanks (not on the crest lines)
	local gq = math.abs(math.noise(qx * s4 + 21.3, qy * s4, qz * s4 - seed))
	local gully = (1 - smoothstep(0.0, 0.07, gq)) * (1 - r1) * 34
	return mtn * gain * (r1 * 170 + r2 * 60 + r3 * 16 - gully - 55)
end

function SphericalPlanetMath.SampleRawRadius(planet: any, unitDir: Vector3): number
	local R: number = planet.Radius or 820
	local base = sampleRawRadiusBase(planet, unitDir)
	return base + sampleMicroRelief(planet, unitDir, R) + sampleMountainDetail(planet, unitDir, R, base)
end

sampleRawRadiusBase = function(planet: any, unitDir: Vector3): number
	local R: number = planet.Radius or 820
	local oceanR: number = planet.OceanRadius or R
	local maxElev: number = planet.MaxElevation or 82
	local seed: number = planet.Seed or 42.7
	local archetype: string = planet.Archetype or "Terrestrial"

	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z

	-- Gas Giant & Ice Giant: smooth oblate spheroid (equatorial bulge from fast rotation)
	if archetype == "GasGiant" or archetype == "IceGiant" then
		local oblateness: number = planet.Oblateness or (if archetype == "GasGiant" then 0.09 else 0.05)
		return R * (1.0 - oblateness * py * py)
	end

	-- Captured Irregular Moon (e.g., Phobos): tri-axial potato ellipsoid + heavy craters
	if archetype == "CapturedIrregular" then
		local ellip = 1.0 + 0.22 * (px * px) - 0.14 * (py * py) - 0.08 * (pz * pz)
		local lumpy = math.noise(px * 2.1 + seed, py * 2.1, pz * 2.1) * 0.14
			+ math.noise(px * 4.5 + seed + 13.7, py * 4.5, pz * 4.5) * 0.06
		local c1 = sampleCraterOctave(px, py, pz, 2.8, seed + 5.1, 0.72)
		local c2 = sampleCraterOctave(px, py, pz, 6.4, seed + 29.4, 0.60)
		return R * (ellip + lumpy) + (c1 * 0.72 + c2 * 0.28) * maxElev
	end

	-- Cratered Airless Worlds (Barren / CrateredRocky like Selene)
	if archetype == "Barren" or archetype == "CrateredRocky" then
		local maria = math.noise(px * 1.6 + seed, py * 1.6, pz * 1.6)
		local highland = smoothstep(-0.15, 0.35, maria) * (maxElev * 0.48)
		local rough = math.noise(px * 6.5 + seed + 19.2, py * 6.5, pz * 6.5) * (maxElev * 0.18)
			+ math.noise(px * 18.0 + seed + 44.1, py * 18.0, pz * 18.0) * (maxElev * 0.06)
		local c1 = sampleCraterOctave(px, py, pz, 2.4, seed + 3.7, 0.65)
		local c2 = sampleCraterOctave(px, py, pz, 5.8, seed + 41.2, 0.68)
		local c3 = sampleCraterOctave(px, py, pz, 12.5, seed + 88.9, 0.55)
		local craterH = (c1 * 0.62 + c2 * 0.28 + c3 * 0.10) * maxElev
		return R + highland + rough + craterH
	end

	-- Cryovolcanic Icy Moons (Europa / Triton) & Outer Cryogenic Ice Worlds
	if archetype == "CryovolcanicIcy" or archetype == "Cryogenic" then
		local wx = math.noise(px * 2.4 + seed, py * 2.4, pz * 2.4) * 0.24
		local wy = math.noise(px * 2.4, py * 2.4 + seed + 9.3, pz * 2.4) * 0.24
		local wz = math.noise(px * 2.4, py * 2.4, pz * 2.4 + seed + 18.7) * 0.24
		local qx, qy, qz = px + wx, py + wy, pz + wz

		-- Tectonic fracture lineae (sharp narrow canyons cutting across smooth ice plains)
		local l1 = math.abs(math.noise(qx * 4.2 + seed + 12.4, qy * 4.2, qz * 4.2))
		local l2 = math.abs(math.noise(qx * 8.6 + seed + 51.2, qy * 8.6, qz * 8.6))
		local crack1 = 1.0 - smoothstep(0.0, 0.095, l1)
		local crack2 = 1.0 - smoothstep(0.0, 0.08, l2)
		local lineaeCut = -(crack1 * 0.68 + crack2 * 0.32) * (maxElev * 0.58)

		local plains = math.noise(qx * 2.0 + seed, qy * 2.0, qz * 2.0) * (maxElev * 0.34)
		local ridges = (1.0 - math.abs(math.noise(qx * 5.2 + seed + 71.1, qy * 5.2, qz * 5.2)))
		local frostRidge = (ridges * ridges * ridges) * (maxElev * (if archetype == "Cryogenic" then 0.72 else 0.32))
		local c1 = sampleCraterOctave(px, py, pz, 4.4, seed + 15.5, 0.32) * (maxElev * 0.35)
		return R + plains + frostRidge + lineaeCut + c1
	end

	-- Volcanic & VolcanicSulfur Worlds (lava rifts, obsidian mesas, volcanic calderas)
	if archetype == "Volcanic" or archetype == "VolcanicSulfur" then
		local wx = math.noise(px * 2.2 + seed, py * 2.2, pz * 2.2) * 0.30
		local wy = math.noise(px * 2.2, py * 2.2 + seed + 11.4, pz * 2.2) * 0.30
		local wz = math.noise(px * 2.2, py * 2.2, pz * 2.2 + seed + 22.8) * 0.30
		local qx, qy, qz = px + wx, py + wy, pz + wz

		local riftField = math.abs(math.noise(qx * 3.4 + seed + 7.2, qy * 3.4, qz * 3.4))
		local isRift = 1.0 - smoothstep(0.0, 0.14, riftField)
		local caldera = sampleCraterOctave(px, py, pz, 3.2, seed + 61.3, 0.45)

		local r1 = 1.0 - math.abs(math.noise(qx * 4.8 + seed + 33.1, qy * 4.8, qz * 4.8))
		local basaltPeaks = (r1 * r1 * r1) * (maxElev * 0.82)
		local rough = math.noise(px * 12.0 + seed, py * 12.0, pz * 12.0) * (maxElev * 0.14)
		local elev = basaltPeaks + rough + caldera * (maxElev * 0.45) - isRift * (maxElev * 0.55)
		return R + elev
	end

	-- Desert / Martian World (canyonlands, stepped mesas, dunes, weathered craters)
	if archetype == "Desert" then
		local wx = math.noise(px * 1.9 + seed, py * 1.9, pz * 1.9) * 0.25
		local wy = math.noise(px * 1.9, py * 1.9 + seed + 14.1, pz * 1.9) * 0.25
		local wz = math.noise(px * 1.9, py * 1.9, pz * 1.9 + seed + 28.2) * 0.25
		local qx, qy, qz = px + wx, py + wy, pz + wz

		local basePlate = math.noise(qx * 1.8 + seed, qy * 1.8, qz * 1.8)
		-- Stepped mesa plateau terraces
		local mesa = math.clamp(basePlate * 0.8 + 0.35, 0, 1)
		local terraced = (math.floor(mesa * 4.0) + smoothstep(0.25, 0.75, (mesa * 4.0) % 1.0)) * 0.25
		local canyonField = math.abs(math.noise(qx * 3.6 + seed + 44.5, qy * 3.6, qz * 3.6))
		local canyonCut = -(1.0 - smoothstep(0.0, 0.11, canyonField)) * (maxElev * 0.55)
		local dunes = math.sin((px * 24.0 + pz * 18.0 + math.noise(px * 6, py * 6, pz * 6) * 4.0)) * (maxElev * 0.04)
		local craterH = sampleCraterOctave(px, py, pz, 3.6, seed + 19.8, 0.42) * (maxElev * 0.42)

		return R + (terraced - 0.35) * maxElev * 0.95 + canyonCut + dunes + craterH
	end

	-- Hazy Atmospheric Moon (Titanis): dark hydrocarbon basins/lakes + frost highlands
	if archetype == "HazyAtmospheric" then
		local basin = math.noise(px * 2.1 + seed, py * 2.1, pz * 2.1)
			+ math.noise(px * 4.6 + seed + 17.3, py * 4.6, pz * 4.6) * 0.38
		local elev: number
		if basin > -0.06 then
			local lf = math.clamp((basin + 0.06) / 0.85, 0, 1)
			local hills = math.noise(px * 10.0 + seed + 51.0, py * 10.0, pz * 10.0) * (maxElev * 0.22)
			elev = math.pow(lf, 0.9) * maxElev * 0.78 + hills
		else
			local depth = math.clamp((-0.06 - basin) / 0.55, 0, 1)
			elev = -depth * (maxElev * 0.50)
		end
		return oceanR + elev
	end

	-- ------------------------------------------------------------------------
	-- CONTINENTAL / OCEANIC / SUPER-EARTH WORLDS (Terrestrial, Oceanic, SuperEarth)
	-- ------------------------------------------------------------------------
	local wx = math.noise(px * 2.1 + seed + 3.1, py * 2.1, pz * 2.1) * 0.28
	local wy = math.noise(px * 2.1, py * 2.1 + seed + 17.7, pz * 2.1) * 0.28
	local wz = math.noise(px * 2.1, py * 2.1, pz * 2.1 + seed + 31.3) * 0.28
	local qx, qy, qz = px + wx, py + wy, pz + wz

	local c1 = math.noise(qx * 1.45 + seed, qy * 1.45 + seed, qz * 1.45)
	local c2 = math.noise(qx * 3.1 + seed + 13.1, qy * 3.1, qz * 3.1 + 7.4) * 0.48
	local c3 = math.noise(qx * 6.8 + seed + 29.3, qy * 6.8 + 4.1, qz * 6.8) * 0.22
	local c4 = math.noise(qx * 14.0 + seed + 55.2, qy * 14.0, qz * 14.0) * 0.09
	local cont = c1 + c2 + c3 + c4

	-- Adjust sea-level threshold by archetype (Oceanic = 86% water island arcs; SuperEarth = bold tectonic continents)
	local seaThreshold = 0.03
	if archetype == "Oceanic" then
		seaThreshold = 0.34
	elseif archetype == "SuperEarth" then
		seaThreshold = -0.05
	end

	-- Encourage lush northern continent around starter outpost & equatorial landmark on hero world
	local northArc = math.huge
	if planet.LocalSpawnDir then
		local spawnDir: Vector3 = planet.LocalSpawnDir
		northArc = (unitDir - spawnDir).Magnitude * R
		cont += (1.0 - smoothstep(R * 0.06, R * 0.24, northArc)) * 0.42
		-- Equatorial landmark land guarantee (+X)
		local eqArc = (unitDir - Vector3.xAxis).Magnitude * R
		cont += (1.0 - smoothstep(R * 0.04, R * 0.16, eqArc)) * 0.34
	end

	local rawElev: number
	if cont > seaThreshold then
		local landFactor = math.clamp((cont - seaThreshold) / 0.85, 0, 1)

		-- Sharp ridged multifractal mountain chains along continental spines
		local r1 = 1.0 - math.abs(math.noise(qx * 4.6 + seed + 61.3, qy * 4.6, qz * 4.6 + 19.8))
		local r2 = 1.0 - math.abs(math.noise(qx * 10.2 + seed + 91.2, qy * 10.2 + 14.4, qz * 10.2))
		local r3 = 1.0 - math.abs(math.noise(px * 22.0 + seed + 12.6, py * 22.0, pz * 22.0))
		local ridge = (r1 * r1 * r1) * 0.65 + (r2 * r2) * 0.25 + (r3 * r3) * 0.10
		local mtnMask = smoothstep(0.14, 0.56, landFactor)

		-- Rolling hills & fine walkable undulations scaled proportionally to maxElev
		local hills = math.noise(px * 16.0 + seed + 44.1, py * 16.0, pz * 16.0) * (maxElev * 0.085)
		local fine = math.noise(px * 42.0 + seed + 77.7, py * 42.0, pz * 42.0) * (maxElev * 0.025)

		local coastalCurve = math.pow(landFactor, 0.85) * (maxElev * 0.32)
		rawElev = coastalCurve + ridge * mtnMask * (maxElev * 0.72) + (hills + fine) * smoothstep(0.0, 0.12, landFactor)

		if archetype == "SuperEarth" then
			-- Terraced alien tectonic shelves
			local stepH = maxElev * 0.18
			local stepIdx = math.floor(rawElev / stepH)
			local frac = (rawElev / stepH) - stepIdx
			rawElev = (stepIdx + smoothstep(0.2, 0.8, frac)) * stepH
		end
	else
		-- Ocean bathymetry (continental shelves dropping into abyssal basins, ~ -52u on verdant_prime)
		local seaDepth = math.clamp((seaThreshold - cont) / 0.68, 0, 1)
		local maxDepth = math.max(maxElev * 0.54, 42)
		rawElev = -math.pow(seaDepth, 1.15) * maxDepth
	end

	local radius = oceanR + rawElev

	-- Flatten a welcoming highland plateau right around Verdant North Outpost (R = 980 -> flat 44u, blend to 108u)
	local plateauR: number? = planet.StarterPlateauRadius
	if plateauR and northArc < math.huge then
		local flatInner = math.max(R * 0.045, 42)
		local flatOuter = math.max(R * 0.115, 108)
		local plateauBlend = 1.0 - smoothstep(flatInner, flatOuter, northArc)
		if plateauBlend > 0 then
			radius = radius + (plateauR - radius) * plateauBlend
		end
	end

	return radius
end

-- Returns (visualRadius, biomeColor, isOcean, rawRadius, biomeId)
function SphericalPlanetMath.SampleSurface(
	planet: any,
	unitDir: Vector3,
	isOrbital: boolean?,
	star: any?
): (number, Color3, boolean, number, string)
	local R: number = planet.Radius or 820
	local oceanR: number = planet.OceanRadius or R
	local maxElev: number = math.max(planet.MaxElevation or 82, 1)
	local seed: number = planet.Seed or 42.7
	local archetype: string = planet.Archetype or "Terrestrial"
	local hasOcean: boolean = if planet.HasOcean ~= nil then planet.HasOcean else (archetype == "Terrestrial" or archetype == "Oceanic" or archetype == "SuperEarth" or archetype == "HazyAtmospheric")

	local rawR = SphericalPlanetMath.SampleRawRadius(planet, unitDir)
	local px, py, pz = unitDir.X, unitDir.Y, unitDir.Z
	local absLat = math.abs(py)

	local function finalizeColor(col: Color3): Color3
		if star and planet.AtmosphereParams then
			return AtmosphericScattering.CoupleSurfaceAlbedo(col, star, planet.AtmosphereParams, 0.72)
		end
		return col
	end

	-- ------------------------------------------------------------------------
	-- 1. GAS GIANT & ICE GIANT (Zonal Coriolis Bands + Turbulent Eddies + Great Storm)
	-- ------------------------------------------------------------------------
	if archetype == "GasGiant" or archetype == "IceGiant" then
		local swirl = math.noise(px * 3.8 + seed, py * 6.5, pz * 3.8) * 0.14
			+ math.noise(px * 9.2 + seed + 17.4, py * 14.0, pz * 9.2) * 0.05
		local latWarp = py + swirl
		local bandWave = math.sin(latWarp * (if archetype == "GasGiant" then 24.0 else 16.0) + seed)
		local fineBand = math.sin(latWarp * 46.0 + swirl * 12.0) * 0.35
		local t = math.clamp((bandWave + fineBand) * 0.38 + 0.5, 0, 1)

		local col: Color3
		local biomeId = if archetype == "GasGiant" then "GasBand" else "MethaneBand"
		if archetype == "GasGiant" then
			-- Photorealistic Juno Jupiter bands: ammonia cream zones, cinnamon-ochre belts, umber shear bands
			local colCream = Color3.fromRGB(226, 208, 178)
			local colOchre = Color3.fromRGB(178, 124, 82)
			local colRust = Color3.fromRGB(122, 74, 52)
			local colStorm = Color3.fromRGB(196, 82, 54)
			col = if t < 0.5
				then colRust:Lerp(colOchre, t * 2.0)
				else colOchre:Lerp(colCream, (t - 0.5) * 2.0)

			-- Great Anticyclonic Vortex Eye at southern tropical belt
			local eyeDir = Vector3.new(0.76, -0.34, 0.55).Unit
			local dLat = (py - eyeDir.Y) * 1.9
			local dLon = Vector3.new(px - eyeDir.X, 0, pz - eyeDir.Z).Magnitude
			local eyeDist = math.sqrt(dLat * dLat + dLon * dLon)
			if eyeDist < 0.24 then
				local eyeMask = 1.0 - smoothstep(0.05, 0.24, eyeDist)
				local spiral = 0.5 + 0.5 * math.sin(eyeDist * 28.0 + math.atan2(py - eyeDir.Y, px - eyeDir.X) * 2.0)
				col = col:Lerp(colStorm:Lerp(colCream, spiral * 0.28), eyeMask)
				if eyeMask > 0.45 then
					biomeId = "GreatStorm"
				end
			end
			-- Polar slate-indigo cyclone hexagons
			if absLat > 0.78 then
				col = col:Lerp(Color3.fromRGB(82, 96, 122), smoothstep(0.78, 0.96, absLat) * 0.72)
			end
		else
			-- Photorealistic Voyager Neptune cobalt-azure methane bands + high-altitude cirrus
			local colDeepAzure = Color3.fromRGB(32, 76, 168)
			local colCyan = Color3.fromRGB(68, 144, 214)
			local colCirrus = Color3.fromRGB(196, 228, 248)
			col = colDeepAzure:Lerp(colCyan, t)
			local cirrusMask = smoothstep(0.42, 0.72, math.noise(px * 4.5 + seed, py * 12.0, pz * 4.5))
			col = col:Lerp(colCirrus, cirrusMask * 0.55)
			-- Dark methane vortex spot
			local spotDist = (unitDir - Vector3.new(-0.62, -0.32, 0.71).Unit).Magnitude
			if spotDist < 0.18 then
				col = col:Lerp(Color3.fromRGB(18, 42, 108), (1.0 - smoothstep(0.04, 0.18, spotDist)) * 0.75)
			end
		end
		return rawR, finalizeColor(col), false, rawR, biomeId
	end

	-- ------------------------------------------------------------------------
	-- 2. OCEAN / HYDROCARBON SEA CHECK (Photorealistic NASA Blue Marble Bathymetry)
	-- ------------------------------------------------------------------------
	if hasOcean and rawR <= oceanR then
		local depth = math.clamp((oceanR - rawR) / math.max(maxElev * 0.48, 24), 0, 1)
		local col: Color3
		if archetype == "HazyAtmospheric" then
			local colShore = Color3.fromRGB(64, 88, 68)
			local colSea = Color3.fromRGB(24, 42, 40)
			local colDeep = Color3.fromRGB(10, 20, 20)
			col = if depth < 0.28 then colShore:Lerp(colSea, depth / 0.28) else colSea:Lerp(colDeep, (depth - 0.28) / 0.72)
		else
			local colReef = if archetype == "Oceanic" then Color3.fromRGB(34, 146, 162) else Color3.fromRGB(28, 128, 144)
			local colShelf = planet.OceanColor or Color3.fromRGB(14, 58, 108)
			local colAbyss = planet.OceanDeepColor or Color3.fromRGB(8, 22, 52)
			col = if depth < 0.24
				then colReef:Lerp(colShelf, smoothstep(0, 0.24, depth))
				else colShelf:Lerp(colAbyss, smoothstep(0.24, 1.0, depth))
		end
		return oceanR, finalizeColor(col), true, rawR, "Ocean"
	end

	local elev = rawR - oceanR
	local elev01 = math.clamp(elev / maxElev, 0, 1)
	local microVar = if isOrbital then 0 else math.noise(px * 26 + seed, py * 26, pz * 26) * 0.055

	local col: Color3
	local biomeId = "Rock"

	-- ------------------------------------------------------------------------
	-- 3. NON-TERRESTRIAL SOLID ARCHETYPES (NASA / Cassini / MRO / Apollo Grounded)
	-- ------------------------------------------------------------------------
	if archetype == "Volcanic" or archetype == "VolcanicSulfur" then
		local wx = math.noise(px * 2.2 + seed, py * 2.2, pz * 2.2) * 0.30
		local wy = math.noise(px * 2.2, py * 2.2 + seed + 11.4, pz * 2.2) * 0.30
		local wz = math.noise(px * 2.2, py * 2.2, pz * 2.2 + seed + 22.8) * 0.30
		local riftField = math.abs(math.noise((px + wx) * 3.4 + seed + 7.2, (py + wy) * 3.4, (pz + wz) * 3.4))
		local lavaMask = 1.0 - smoothstep(0.03, 0.13, riftField)

		if archetype == "VolcanicSulfur" then
			local sulfurNoise = math.noise(px * 4.5 + seed, py * 4.5, pz * 4.5) * 0.5 + 0.5
			local colYellow = Color3.fromRGB(218, 198, 92)
			local colOchre = Color3.fromRGB(178, 118, 48)
			local colDarkVent = Color3.fromRGB(44, 36, 32)
			local colLava = Color3.fromRGB(252, 124, 28)
			col = colOchre:Lerp(colYellow, sulfurNoise)
			if elev < -maxElev * 0.12 then
				col = col:Lerp(colDarkVent, 0.72)
				biomeId = "Caldera"
			else
				biomeId = "SulfurPlain"
			end
			if lavaMask > 0.35 then
				col = col:Lerp(colLava, lavaMask)
				biomeId = "Lava"
			end
		else
			local colBasalt = Color3.fromRGB(34, 32, 36)
			local colAsh = Color3.fromRGB(68, 60, 58)
			local colLava = Color3.fromRGB(248, 96, 22)
			local colCoreLava = Color3.fromRGB(255, 204, 88)
			col = colBasalt:Lerp(colAsh, smoothstep(0.15, 0.85, elev01))
			biomeId = "Basalt"
			if lavaMask > 0.25 or elev < -maxElev * 0.22 then
				local heat = math.clamp(lavaMask * 1.15, 0, 1)
				col = col:Lerp(colLava:Lerp(colCoreLava, smoothstep(0.65, 1.0, heat)), heat)
				biomeId = "Lava"
			end
		end
	elseif archetype == "Desert" then
		-- Mars Reconnaissance Orbiter grounded ferric-oxide ochre, rust basalt & dry-ice caps
		local oxideNoise = math.noise(px * 3.2 + seed, py * 3.2, pz * 3.2) * 0.5 + 0.5
		local colSand = Color3.fromRGB(184, 108, 66)
		local colRust = Color3.fromRGB(132, 66, 44)
		local colMesa = Color3.fromRGB(88, 52, 42)
		local colFrost = Color3.fromRGB(232, 234, 240)
		col = colRust:Lerp(colSand, oxideNoise)
		col = col:Lerp(colMesa, smoothstep(0.55, 0.92, elev01) * 0.65)
		biomeId = if elev01 > 0.6 then "Mesa" else "Desert"
		if absLat > 0.82 then
			local cap = smoothstep(0.82, 0.93, absLat)
			col = col:Lerp(colFrost, cap)
			if cap > 0.55 then
				biomeId = "Snow"
			end
		end
	elseif archetype == "Cryogenic" or archetype == "CryovolcanicIcy" then
		local wx = math.noise(px * 2.4 + seed, py * 2.4, pz * 2.4) * 0.24
		local wy = math.noise(px * 2.4, py * 2.4 + seed + 9.3, pz * 2.4) * 0.24
		local wz = math.noise(px * 2.4, py * 2.4, pz * 2.4 + seed + 18.7) * 0.24
		local l1 = math.abs(math.noise((px + wx) * 4.2 + seed + 12.4, (py + wy) * 4.2, (pz + wz) * 4.2))
		local crackMask = 1.0 - smoothstep(0.0, 0.095, l1)

		local colIce = if archetype == "CryovolcanicIcy" then Color3.fromRGB(216, 224, 232) else Color3.fromRGB(188, 214, 234)
		local colGlacier = Color3.fromRGB(108, 152, 188)
		local colLineae = if archetype == "CryovolcanicIcy" then Color3.fromRGB(132, 76, 58) else Color3.fromRGB(48, 86, 134)
		col = colGlacier:Lerp(colIce, smoothstep(0.15, 0.82, elev01 + 0.35))
		col = col:Lerp(colLineae, crackMask * 0.82)
		biomeId = if crackMask > 0.45 then "IceChasm" else "Ice"
	elseif archetype == "Barren" or archetype == "CrateredRocky" or archetype == "CapturedIrregular" then
		-- Apollo lunar basalt maria + anorthosite highland regolith + fresh ejecta rays
		local mariaNoise = math.noise(px * 1.6 + seed, py * 1.6, pz * 1.6)
		local _, rim1, bowl1 = sampleCraterOctave(px, py, pz, 2.4, seed + 3.7, 0.65)
		local colMare = Color3.fromRGB(66, 68, 72)
		local colRegolith = Color3.fromRGB(146, 144, 140)
		local colEjecta = Color3.fromRGB(192, 190, 186)
		if archetype == "CapturedIrregular" then
			colMare = Color3.fromRGB(58, 52, 48)
			colRegolith = Color3.fromRGB(108, 98, 88)
		end
		col = colMare:Lerp(colRegolith, smoothstep(-0.22, 0.35, mariaNoise))
		col = col:Lerp(colEjecta, rim1 * 0.55)
		col = col:Lerp(colMare, bowl1 * 0.32)
		biomeId = if rim1 > 0.35 then "CraterRim" else "Regolith"
	elseif archetype == "HazyAtmospheric" then
		local colDune = Color3.fromRGB(84, 66, 44)
		local colAmber = Color3.fromRGB(168, 122, 68)
		local colFrost = Color3.fromRGB(212, 182, 132)
		col = colDune:Lerp(colAmber, smoothstep(0.08, 0.55, elev01))
		col = col:Lerp(colFrost, smoothstep(0.65, 0.95, elev01))
		biomeId = if elev01 > 0.6 then "Highland" else "HydrocarbonDune"
	else
		-- --------------------------------------------------------------------
		-- 4. TERRESTRIAL / OCEANIC / SUPER-EARTH (Photorealistic NASA Blue Marble)
		-- --------------------------------------------------------------------
		local moisture = math.clamp(
			math.noise(px * 2.8 + seed + 123.4, py * 2.8, pz * 2.8) * 0.56
				+ math.noise(px * 6.5 + seed + 88.1, py * 6.5, pz * 6.5) * 0.18
				+ 0.50,
			0, 1
		)

		local colBeach = Color3.fromRGB(196, 182, 148)
		local colDesert = Color3.fromRGB(178, 144, 104):Lerp(Color3.fromRGB(146, 98, 68), 1 - moisture)
		local colMeadow = if archetype == "SuperEarth" then Color3.fromRGB(48, 114, 96) else Color3.fromRGB(68, 102, 58)
		local colForest = if archetype == "SuperEarth" then Color3.fromRGB(24, 72, 68) else Color3.fromRGB(32, 62, 38)
		local colHighland = if archetype == "SuperEarth" then Color3.fromRGB(122, 102, 68) else Color3.fromRGB(98, 96, 72)
		local colRock = Color3.fromRGB(92, 90, 88)
		local colDarkRock = Color3.fromRGB(58, 60, 64)
		local colSnow = Color3.fromRGB(234, 240, 248)

		local desertMask = smoothstep(0.56, 0.14, absLat) * smoothstep(0.46, 0.20, moisture)
		local greenBiome = colMeadow:Lerp(colForest, smoothstep(0.38, 0.78, moisture))
		local lowlandCol = greenBiome:Lerp(colDesert, desertMask)

		local beachT = 1.0 - smoothstep(0.02, 0.12, elev01)
		local highlandT = smoothstep(0.28, 0.52, elev01)
		local rockT = smoothstep(0.46, 0.70, elev01)
		local snowT = smoothstep(0.68, 0.88, elev01)

		col = lowlandCol:Lerp(colBeach, beachT)
		col = col:Lerp(colHighland, highlandT)
		col = col:Lerp(colRock:Lerp(colDarkRock, 0.32), rockT)
		col = col:Lerp(colSnow, snowT)

		-- Polar ice cap (on verdant_prime keep northern starter plateau lush green & freeze southern Antarctic pole!)
		local freezeSouth = py < -0.72
		local freezeNorth = (planet.LocalSpawnDir == nil) and (py > 0.78)
		if freezeSouth or freezeNorth then
			local iceBlend = if freezeSouth
				then smoothstep(-0.72, -0.87, py)
				else smoothstep(0.78, 0.90, py)
			local tundra = colHighland:Lerp(colRock, 0.45)
			col = col:Lerp(tundra:Lerp(colSnow, iceBlend), iceBlend)
		end

		biomeId = "Meadow"
		if (freezeSouth and py < -0.81) or (freezeNorth and py > 0.84) or snowT > 0.52 then
			biomeId = "Snow"
		elseif rockT > 0.52 then
			biomeId = "Rock"
		elseif highlandT > 0.55 then
			biomeId = "Highland"
		elseif beachT > 0.52 then
			biomeId = "Beach"
		elseif desertMask > 0.48 then
			biomeId = "Desert"
		elseif moisture > 0.55 then
			biomeId = "Forest"
		end
	end

	if microVar ~= 0 then
		col = Color3.new(
			math.clamp(col.R + microVar * 0.6, 0, 1),
			math.clamp(col.G + microVar * 0.7, 0, 1),
			math.clamp(col.B + microVar * 0.5, 0, 1)
		)
	end

	return rawR, finalizeColor(col), false, rawR, biomeId
end

-- Analytical finite-difference smooth normal in planet-local coordinates
function SphericalPlanetMath.SampleNormal(planet: any, unitDir: Vector3, angularEps: number?): Vector3
	local oceanR: number = planet.OceanRadius or planet.Radius or 820
	local archetype: string = planet.Archetype or "Terrestrial"
	local hasOcean: boolean = if planet.HasOcean ~= nil then planet.HasOcean else (archetype == "Terrestrial" or archetype == "Oceanic" or archetype == "SuperEarth" or archetype == "HazyAtmospheric")

	if archetype == "GasGiant" or archetype == "IceGiant" then
		local oblateness: number = planet.Oblateness or 0.06
		local scaleY = 1.0 / math.max(1.0 - oblateness, 0.5)
		return Vector3.new(unitDir.X, unitDir.Y * scaleY * scaleY, unitDir.Z).Unit
	end

	local centerR = SphericalPlanetMath.SampleRawRadius(planet, unitDir)
	if hasOcean and centerR <= oceanR then
		return unitDir
	end

	local eps = angularEps or 0.0022
	local right, forward = SphericalPlanetMath.GetTangentBasis(unitDir)

	local dRp = (unitDir + right * eps).Unit
	local dRm = (unitDir - right * eps).Unit
	local dFp = (unitDir + forward * eps).Unit
	local dFm = (unitDir - forward * eps).Unit

	local rRp = SphericalPlanetMath.SampleRawRadius(planet, dRp)
	local rRm = SphericalPlanetMath.SampleRawRadius(planet, dRm)
	local rFp = SphericalPlanetMath.SampleRawRadius(planet, dFp)
	local rFm = SphericalPlanetMath.SampleRawRadius(planet, dFm)

	if hasOcean then
		rRp = math.max(oceanR, rRp)
		rRm = math.max(oceanR, rRm)
		rFp = math.max(oceanR, rFp)
		rFm = math.max(oceanR, rFm)
	end

	local tangentR = dRp * rRp - dRm * rRm
	local tangentF = dFp * rFp - dFm * rFm
	local n = tangentF:Cross(tangentR)
	if n.Magnitude < 1e-6 then
		return unitDir
	end
	n = n.Unit
	if n:Dot(unitDir) < 0 then
		n = -n
	end
	return n
end

-- Dual-layer procedural Coriolis weather bands & spiraling cyclone cloud sampler
-- Returns (density01, stormIntensity) both in [0, 1]
function SphericalPlanetMath.SampleCloudLayer(
	unitDir: Vector3,
	seed: number,
	timeSec: number,
	layerIdx: number,
	coverage: number
): (number, number)
	local lat = unitDir.Y
	-- Differential zonal drift: equatorial jet stream rotates faster than mid-latitudes
	local driftSpeed = (if layerIdx == 2 then 0.018 else 0.011) * (1.0 + 0.45 * (1.0 - lat * lat))
	local angle = timeSec * driftSpeed
	local cosA = math.cos(angle)
	local sinA = math.sin(angle)

	local rx = unitDir.X * cosA - unitDir.Z * sinA
	local ry = unitDir.Y
	local rz = unitDir.X * sinA + unitDir.Z * cosA

	local layerOff = if layerIdx == 2 then 61.7 else 0.0
	local latStretch = if layerIdx == 2 then 4.6 else 3.2
	local px, py, pz = rx * 1.9, ry * latStretch, rz * 1.9

	-- Coriolis swirling cyclone domain warp
	local w1 = math.noise(px * 1.25 + seed + layerOff, py * 1.25, pz * 1.25 + 17.5) * 1.05
	local w2 = math.noise(px * 1.25 + 9.2 + layerOff, py * 1.25 + seed, pz * 1.25) * 1.05
	local n1 = math.noise(px + w1 + seed + 9.2 + layerOff, py + w2 * 0.42, pz - w1)
	local n2 = math.noise((px + w2) * 2.3 + seed + 41.0 + layerOff, py * 2.3, (pz - w1) * 2.3) * 0.44
	local n3 = math.noise(px * 5.0 + seed + 73.1 + layerOff, py * 5.0, pz * 5.0) * 0.18

	-- Hadley / Ferrel latitude band modulation (ITCZ equatorial belt + mid-latitude storm tracks)
	local beltMod = 0.08 * math.cos(lat * math.pi * 3.0)
	local raw = (n1 + n2 + n3) * 0.52 + 0.48 + beltMod

	-- Map coverage [0..1] cleanly to cloud threshold
	local cov = math.clamp(coverage, 0, 1)
	local threshold = 0.84 - cov * 0.62
	local density01 = smoothstep(threshold - 0.16, threshold + 0.24, raw)
	local stormIntensity = smoothstep(0.68, 0.96, raw) * density01
	return density01, stormIntensity
end

-- Legacy backward-compatible cloud density sampler
function SphericalPlanetMath.SampleCloudDensity(unitDir: Vector3, seed: number): number
	local density01 = SphericalPlanetMath.SampleCloudLayer(unitDir, seed, 0, 1, 0.55)
	return density01
end

-- Returns world-space (pos, normal, isOcean) from a planet-local unitDir using live body.WorldCF
function SphericalPlanetMath.GetSurfacePoint(planet: any, unitDir: Vector3, radialOffset: number?): (Vector3, Vector3, boolean)
	local r, _, isOcean = SphericalPlanetMath.SampleSurface(planet, unitDir)
	local localNormal = SphericalPlanetMath.SampleNormal(planet, unitDir, 0.002)
	local localPos = unitDir * (r + (radialOffset or 0))
	local worldCF: CFrame? = planet.WorldCF
	if worldCF then
		return worldCF:PointToWorldSpace(localPos), worldCF:VectorToWorldSpace(localNormal).Unit, isOcean
	end
	return planet.Center + localPos, localNormal, isOcean
end

return SphericalPlanetMath

