--!strict
-- AstrophysicsConstants.luau
-- Central physical & game-scaling constants for the Realistic Space Exploration Overhaul.

local AstrophysicsConstants = {}

-- Gravity & Reference Scales
AstrophysicsConstants.GRAV_EARTH = 196.2 -- Roblox studs/s^2 equivalent to 1.00 G
AstrophysicsConstants.GRAV_EARTH_SI = 9.80665 -- m/s^2 for real scale-height equations
AstrophysicsConstants.DEFAULT_SYSTEM_SEED = 4207
AstrophysicsConstants.DEFAULT_ORBIT_TIME_SCALE = 1.0

-- Gravitational parameter for a 1.0 M_sun star in stud^3 / s^2
-- Calm NASA/Interstellar orbital pace: verdant_prime at a = 35,000 orbits at ~3.16 u/s
-- (T ~= 69,550 s, shifting ~950 studs over 5 minutes; smooth full orbits at 200x–1000x Time-Warp)
AstrophysicsConstants.MU_STAR_BASE = 3.5e5

-- ===== LARGE-SCALE UNIVERSE (Phase 1 revamp) =====
-- The generator still authors bodies in the legacy compact units (HZ centre = 35,000 studs,
-- Verdant Prime R = 820). SystemGenerator applies a final physical rescale pass:
--   * rocky planets & moons: radius x ROCKY_RADIUS_SCALE  (Verdant Prime R = 16,400 -> 32,800-stud diameter)
--   * gas / ice giants: fixed hero radii (GAS_GIANT_RADIUS / ICE_GIANT_RADIUS)
--   * planetary orbits: x ORBIT_SCALE (1 AU of the HZ centre = 1,500,000 studs)
--   * moon orbits: x parent radius scale (keeps Roche / ring geometry)
--   * mu scaled by k^3 so every orbital PERIOD (game pacing) is unchanged
-- Everything is simulated in double precision and rendered through a client floating origin.
AstrophysicsConstants.LEGACY_AU_STUDS = 35000
AstrophysicsConstants.AU_REF_STUDS = 1500000
AstrophysicsConstants.ORBIT_SCALE = 1500000 / 35000 -- ~42.857
AstrophysicsConstants.ROCKY_RADIUS_SCALE = 20
AstrophysicsConstants.ELEVATION_SCALE = 6 -- relief grows slower than radius (Verdant peaks ~490 studs = 3% R)
AstrophysicsConstants.GAS_GIANT_RADIUS = 52000
AstrophysicsConstants.ICE_GIANT_RADIUS = 32000
AstrophysicsConstants.ATMO_THICKNESS_FRAC = 0.08 -- visible atmosphere top as fraction of R (rocky worlds)
AstrophysicsConstants.STAR_RADIUS_REF = 120000 -- studs for a 1.0 R_sun star (visual ~9 deg disc at 1 AU, as before)
-- Floating origin: keep everything the client simulates inside this radius of (0,0,0)
AstrophysicsConstants.FRAME_RECENTER_DIST = 8000
AstrophysicsConstants.FRAME_BODY_LOCK_MARGIN = 14000 -- body becomes the origin when within R + this

-- Physical SI constants (for scale height H = k*T/(m*g) & Planckian blackbody SPD)
AstrophysicsConstants.BOLTZMANN_K = 1.380649e-23
AstrophysicsConstants.AMU_KG = 1.66053906660e-27
AstrophysicsConstants.SOLAR_TEMP_K = 5778
AstrophysicsConstants.PLANCK_C1 = 1.1910429e-16 -- 2 * h * c^2 (W * m^2)
AstrophysicsConstants.PLANCK_C2 = 0.014387769 -- h * c / k_B (m * K)

-- Engine Safety Limits (MeshPart hard limit = 2048 studs/axis)
AstrophysicsConstants.MAX_MESHPART_SIZE = 2000
AstrophysicsConstants.SINGLE_MESH_MAX_RADIUS = 990
AstrophysicsConstants.OCTANT_MESH_MAX_RADIUS = 1980

-- Orbital envelope (legacy units; scaled by ORBIT_SCALE). Positions are doubles, never Vector3, beyond the frame.
AstrophysicsConstants.MIN_PLANET_ORBIT_STUDS = 14500
AstrophysicsConstants.MAX_PLANET_ORBIT_STUDS = 95000

-- Enumerations
AstrophysicsConstants.BODY_KINDS = table.freeze({
	Star = "Star",
	Planet = "Planet",
	Moon = "Moon",
	Station = "Station",
})

AstrophysicsConstants.PLANET_ARCHETYPES = table.freeze({
	"Terrestrial",
	"Oceanic",
	"Desert",
	"Volcanic",
	"Cryogenic",
	"Barren",
	"SuperEarth",
	"GasGiant",
	"IceGiant",
})

AstrophysicsConstants.MOON_ARCHETYPES = table.freeze({
	"CrateredRocky",
	"CryovolcanicIcy",
	"VolcanicSulfur",
	"HazyAtmospheric",
	"CapturedIrregular",
})

AstrophysicsConstants.SPECTRAL_CLASSES = table.freeze({
	"O",
	"B",
	"A",
	"F",
	"G",
	"K",
	"M",
})

-- Cumulative weights for seeded star generation (weighted for scenic diversity while respecting astrophysics)
AstrophysicsConstants.SPECTRAL_WEIGHTS = table.freeze({
	{ Class = "O", Weight = 0.04 },
	{ Class = "B", Weight = 0.09 },
	{ Class = "A", Weight = 0.14 },
	{ Class = "F", Weight = 0.18 },
	{ Class = "G", Weight = 0.23 },
	{ Class = "K", Weight = 0.18 },
	{ Class = "M", Weight = 0.14 },
})

-- Default Deep Space lighting/atmosphere preset (backward compatible with PlanetRegistry.DeepSpace)
AstrophysicsConstants.DEEP_SPACE_PRESET = table.freeze({
	Atmosphere = table.freeze({
		Density = 0.0,
		Offset = 0.0,
		Color = Color3.fromRGB(10, 14, 26),
		Decay = Color3.fromRGB(6, 8, 18),
		Glare = 0.0,
		Haze = 0.0,
	}),
	Lighting = table.freeze({
		Brightness = 1.45,
		Ambient = Color3.fromRGB(24, 30, 46),
		OutdoorAmbient = Color3.fromRGB(36, 46, 68),
		ClockTime = 0.5,
	}),
})

return table.freeze(AstrophysicsConstants)
