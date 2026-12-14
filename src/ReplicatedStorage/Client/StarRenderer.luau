--!strict
-- StarRenderer.luau
-- Photorealistic NASA/SDO Astrophysical Host Star Renderer:
--   * High-res 256x256 true 3D view-dependent spherical-projected EditableImage photosphere:
--     domain-warped cellular convective granulation, active-belt sunspot groups (dark umbra +
--     radially striated penumbra + limb-brightened magnetic faculae), quadratic Eddington limb
--     darkening I(nz), and warm chromospheric limb glow; time-sliced with parallax boost on orbit
--   * High-res 256x256 deep-space radial helmet-streamer solar corona BillboardGui (EditableImage)
--   * High-res 256x256 silky atmospheric Mie forward-scattering sun-glare BillboardGui (EditableImage)
--   * Close-up 3D volumetric plasma depth: 128x64 equirectangular animated 3D plasma filament shell
--     (cloned from shared unit sphere -> 0 dynamic EMs!) + 10 anchored 3D limb spicule/flare plumes
--   * Smooth physical Space <-> Planet Atmosphere <-> Sunset/Horizon transition coupled live to
--     AtmosphereController.GetCurrentBlend() and AtmosphericScattering.EvaluateAtSurface()
--   * Perspective-projected depth scaling (R_render <= 850 studs) with exact angular size
--   * Real-time analytical circle-circle solar eclipse disc-occlusion (GetEclipseFactor)
--   * Auto-rebuilds seamlessly across O/B/A/F/G/K/M spectral classes on SystemRegenerated (zero EI leaks)

local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local StarRenderer = {}

local PHOTO_SIZE_LOW = 128
local PHOTO_SIZE_HI = 384
local CORONA_SIZE_LOW = 128
local CORONA_SIZE_HI = 512
local ATMO_GLARE_SIZE_LOW = 128
local ATMO_GLARE_SIZE_HI = 384
local SHELL_W_LOW, SHELL_H_LOW = 128, 64
local SHELL_W_HI, SHELL_H_HI = 256, 128

local PHOTO_SIZE = PHOTO_SIZE_LOW
local CORONA_SIZE = CORONA_SIZE_LOW
local ATMO_GLARE_SIZE = ATMO_GLARE_SIZE_LOW
local SHELL_W = SHELL_W_LOW
local SHELL_H = SHELL_H_LOW
local starUpgradeToken = 0

local MAX_RENDER_RADIUS = 980
local STAR_DEPTH = 9000 -- fallback only (ScaledSpace.BodyK is used when available)
local scaledSpaceMod: any = nil
local MIN_RENDER_RADIUS = 40
-- In the air the disc and aureole are drawn in front of the 1000-stud sky dome (it used to sit behind
-- the dome, which then had to open a see-through window round the sun: washed-out colour and a dark
-- box). Distant hills hide it through terrainSunVisibility() instead of the depth buffer.
-- 420, not 950: the dome is drawn in pieces whose sort depth is ~750-930 studs, so at 950 the sky
-- was painted over the disc and the core vanished. Cloud puffs draw within 330, so they still cover it.
local ATMO_STAR_DEPTH = 420
-- The aureole is no longer veiled by the dome either: scale it so only the air right round the disc
-- reaches white and the disc itself stays readable (tunable live via Lighting attribute StarGlareGain)
local ATMO_GLARE_GAIN = 0.35
-- Apparent size: the real Sun is 0.00465 AU in radius (0.27 deg from 1 AU). The game's star body is
-- ~20x that; the true size only shows when flying close to the star.
local SOLAR_RADIUS_AU = 0.00465047
local APPARENT_SIZE_GAIN = 6 -- user's choice (2026-12-13): 4x the old 1.5x, so the core reads on a screen
local ATMO_GLARE_OFFSET = 14
-- angular radius (radians) of the disc as drawn this frame; the lens flare overlay sizes itself from it
local apparentAngR = 0.0047 * 6
local FLARE_PLUME_COUNT = 10

local PHOTO_ROWS_BASE = 16
local PHOTO_ROWS_ORBIT = 48
local PHOTO_STEP_INTERVAL = 1 / 24 -- 16 rows/step @ 24 Hz in steady state; boosts smoothly during close orbit

local planetRegistry: any = nil
local starPhysics: any = nil
local meshFactory: any = nil
local atmosphereController: any = nil
local atmosphericScattering: any = nil
local scatterMod: any = nil -- AtmosphereScatterRenderer (physical transmittance)

local starFolder: Folder? = nil
local photospherePart: BasePart? = nil
local filamentShellPart: BasePart? = nil
local photoDiscPart: Part? = nil
local photoDiscBillboard: BillboardGui? = nil
local photoDiscImage: ImageLabel? = nil
local streamerPart: Part? = nil
local streamerBillboard: BillboardGui? = nil
local streamerImage: ImageLabel? = nil
local atmoGlarePart: Part? = nil
local atmoGlareBillboard: BillboardGui? = nil
local atmoGlareImage: ImageLabel? = nil

-- Retained & reused across RebuildForNewSystem() (3 x 256x256 + 1 x 128x64 = zero leaks)
local photosphereEI: EditableImage? = nil
local photosphereBuf: buffer? = nil
local usePhotosphereDisc = false
local coronaEI: EditableImage? = nil
local atmoGlareEI: EditableImage? = nil
local atmoGlareBaked = false
local filamentShellEI: EditableImage? = nil

type FlarePlume = {
	Attachment: Attachment,
	Emitter: ParticleEmitter,
	Dir: Vector3,
	BaseRate: number,
	BaseSpeed: number,
	BaseSize: number,
}

local flarePlumes: { FlarePlume } = {}

local currentStar: any = nil
local eclipseFactor = 1.0
local starSpinAngle = 0
local photoRowCursor = 0
local photoAccum = 0
local animTime = 0
local lastRenderRadius = 0
local lastBakeToStarDir = Vector3.zAxis
local lastBakeCamUp = Vector3.yAxis
local isInitialized = false
local renderConn: RBXScriptConnection? = nil
local regenConn: RBXScriptConnection? = nil

local STAR_AXIAL_TILT = 0.12

-- Photosphere colour lookup: Planck colour vs local temperature / Teff
local GRAN_CONTRAST = 0.24
local DISC_SPACE_BRIGHTNESS = 5.8
-- Naked eye vs analysis visor: fiery plasma granulation & bright convective filaments read even
-- without the visor; the visor acts as a solar filter revealing deep sunspot umbrae & faculae.
local NAKED_GRAN = 0.58 -- vivid fiery convective plasma visible to the naked eye
local VISOR_DISC_BRIGHTNESS = 2.1 -- filtered disc stays under bloom so the spots read
local spotVis = 0 -- 0 = naked eye, 1 = visor (used by updatePhotosphereRows)
local visorOn = false
-- Physical brightness model
local SUN_TEFF = 5778
local AU_REF = 1500000 -- AstrophysicsConstants.AU_REF_STUDS (1 AU in studs)
-- display grade applied to the photosphere (a pure 5800 K Planck colour reads as grey-white on
-- screen; real solar imagery is graded warm). Applied more strongly as regions get cooler.
local WARM_G, WARM_B = 0.95, 0.80
local LUT_N = 32
local LUT_MIN, LUT_MAX = 0.45, 1.08
local lutR: { number } = {}
local lutG: { number } = {}
local lutB: { number } = {}
local photoLutTeff: number? = nil

local function safeRequire(folderName: string, modName: string): any
	local folder = ReplicatedStorage:FindFirstChild(folderName)
	if not folder then return nil end
	local mod = folder:FindFirstChild(modName)
	if not mod or not mod:IsA("ModuleScript") then return nil end
	local ok, res = pcall(require, mod)
	return if ok then res else nil
end

local function clamp01(x: number): number
	return if x < 0 then 0 elseif x > 1 then 1 else x
end

local function lerpNum(a: number, b: number, t: number): number
	return a + (b - a) * t
end

local function smoothstep(edge0: number, edge1: number, x: number): number
	if edge1 == edge0 then
		return if x >= edge1 then 1 else 0
	end
	local t = clamp01((x - edge0) / (edge1 - edge0))
	return t * t * (3 - 2 * t)
end

local function sampleLimbDarkening(mu: number, u1: number, u2: number): number
	if starPhysics and starPhysics.SampleLimbDarkening then
		return starPhysics.SampleLimbDarkening(mu, u1, u2)
	end
	local om = 1 - clamp01(mu)
	return math.clamp(1 - u1 * om - u2 * om * om, 0.12, 1.0)
end

-- Normalize a Color3 by its max channel so attenuated sunset colors stay luminous & chromatic
local function normalizeChromaticity(c: Color3): Color3
	local m = math.max(c.R, c.G, c.B, 0.001)
	return Color3.new(clamp01(c.R / m), clamp01(c.G / m), clamp01(c.B / m))
end

-- Exact analytical overlap fraction of circle B (radius rB) occluding circle A (radius rA) at angular separation d
local function computeCircleOcclusion(rA: number, rB: number, d: number): number
	if d >= rA + rB then
		return 0
	end
	if d <= math.abs(rB - rA) then
		if rB >= rA then
			return 1
		else
			return math.clamp((rB * rB) / math.max(rA * rA, 1e-8), 0, 1)
		end
	end
	local rA2 = rA * rA
	local rB2 = rB * rB
	local d2 = d * d
	local c1 = math.clamp((d2 + rA2 - rB2) / (2 * d * rA), -1, 1)
	local c2 = math.clamp((d2 + rB2 - rA2) / (2 * d * rB), -1, 1)
	local term = math.max(0, (-d + rA + rB) * (d + rA - rB) * (d - rA + rB) * (d + rA + rB))
	local areaOverlap = rA2 * math.acos(c1) + rB2 * math.acos(c2) - 0.5 * math.sqrt(term)
	local areaA = math.pi * rA2
	return math.clamp(areaOverlap / math.max(areaA, 1e-8), 0, 1)
end

-- Synthesize 256x256 radial helmet-streamer solar corona texture into coronaEI (deep space)
local function rebuildCoronaTextureLegacy(star: any)
	if not coronaEI then return end
	local coreCol: Color3 = star.CoreColorRGB or star.ColorRGB or Color3.fromRGB(255, 248, 224)
	local limbCol: Color3 = star.LimbColorRGB or star.ColorRGB or Color3.fromRGB(255, 198, 118)
	local coronaCol: Color3 = star.CoronaColorRGB or limbCol
	local seed = (star.Seed or 42) * 0.173
	local flareAct = math.clamp(star.FlareActivity or 0.45, 0.1, 1.0)

	local coreR, coreG, coreB = coreCol.R, coreCol.G, coreCol.B
	local limbR, limbG, limbB = limbCol.R, limbCol.G, limbCol.B
	local corR, corG, corB = coronaCol.R, coronaCol.G, coronaCol.B

	local buf = buffer.create(CORONA_SIZE * CORONA_SIZE * 4)
	local half = (CORONA_SIZE - 1) * 0.5
	local invHalf = 1 / half

	for iy = 0, CORONA_SIZE - 1 do
		local dy = (iy - half) * invHalf
		local dy2 = dy * dy
		local rowOff = iy * CORONA_SIZE
		for ix = 0, CORONA_SIZE - 1 do
			local dx = (ix - half) * invHalf
			local r2 = dx * dx + dy2
			local off = (rowOff + ix) * 4

			if r2 >= 1.0 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				local r = math.sqrt(r2)
				local invR = if r > 1e-4 then (1 / r) else 0
				local ux = dx * invR
				local uy = dy * invR
				local ang = math.atan2(dy, dx)

				-- Equatorial helmet streamers + fine polar magnetic brush plumes
				local eqBias = 0.66 + 0.34 * math.cos(ang * 2 + seed)
				local polarMask = math.pow(math.abs(uy), 2.4)
				local s1 = 0.5 + 0.5 * math.noise(ux * 2.5 + seed, uy * 2.5, 0.45 + r * 0.55)
				local s2 = 0.5 + 0.5 * math.noise(ux * 6.4 + seed + 9.1, uy * 6.4, 1.7 + r * 0.85)
				local s3 = 0.5 + 0.5 * math.noise(ux * 14.0 + seed + 23.7, uy * 14.0, 3.1 + r * 0.4)
				local polarBrush = 0.5 + 0.5 * math.noise(ux * 18.0 + seed, uy * 18.0, 5.2)

				local streamerVal = (0.44 + 0.34 * s1 + 0.22 * s2 + 0.14 * s3) * eqBias
					+ polarMask * polarBrush * 0.22

				-- Subtle photographic 4-point optical diffraction cross
				local sx = math.max(0, 1 - math.abs(dx) * 10.5)
				local sy = math.max(0, 1 - math.abs(dy) * 10.5)
				local spike = (sx * sx * sx + sy * sy * sy) * math.exp(-r * 2.6)

				-- Smooth radial profiles peaking cleanly at photosphere limb (r ~ 0.14)
				local rLimb = math.max(0, r - 0.12)
				local innerGlow = math.exp(-rLimb * 6.4)
				local midCorona = math.exp(-rLimb * 3.1) * streamerVal * (0.62 + 0.38 * flareAct)
				local outerVeil = math.exp(-rLimb * 1.85) * (0.35 + 0.65 * s1) * eqBias * 0.28

				-- Smooth outer fade to zero well before billboard square boundary
				local edgeCut = smoothstep(1.0, 0.68, r)
				local alpha = clamp01((innerGlow * 0.94 + midCorona * 0.56 + outerVeil + spike * 0.15) * edgeCut)

				local cr, cg, cb: number
				if r < 0.26 then
					local k = clamp01((r - 0.11) / 0.15)
					cr = coreR + (limbR - coreR) * k
					cg = coreG + (limbG - coreG) * k
					cb = coreB + (limbB - coreB) * k
				else
					local k = clamp01((r - 0.26) / 0.48)
					cr = limbR + (corR - limbR) * k
					cg = limbG + (corG - limbG) * k
					cb = limbB + (corB - limbB) * k
				end

				buffer.writeu8(buf, off, math.floor(clamp01(cr) * 255))
				buffer.writeu8(buf, off + 1, math.floor(clamp01(cg) * 255))
				buffer.writeu8(buf, off + 2, math.floor(clamp01(cb) * 255))
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end

	pcall(function()
		coronaEI:WritePixelsBuffer(Vector2.zero, Vector2.new(CORONA_SIZE, CORONA_SIZE), buf)
	end)
end

-- Corona from the observed white-light (K+F) brightness profile, Baumbach (1937):
--   B(rho)/B_sun ~ 2.565 rho^-17 + 1.425 rho^-7 + 0.0532 rho^-2.5   (rho = r / R_star)
-- modulated by equatorial helmet streamers (broad at the base, narrowing to stalks), fine polar
-- plumes and radial striations, plus a thin chromospheric (H-alpha) rim at the limb. The disc
-- itself is left transparent so an eclipsing body shows the corona around it, not through it.
local CORONA_SPAN = 10 -- billboard width in stellar radii
local function rebuildCoronaTexture(star: any)
	if not coronaEI then return end
	local starCol: Color3 = star.ColorRGB or Color3.fromRGB(255, 244, 224)
	local limbCol: Color3 = star.LimbColorRGB or starCol
	local seed = (star.Seed or 42) * 0.173
	local act = math.clamp(star.FlareActivity or 0.45, 0.1, 1.0)
	local rng = Random.new(math.floor((star.Seed or 42) * 977) + 13)

	local lobes = {}
	local nLobes = 4 + math.floor(act * 4)
	for i = 1, nLobes do
		local base = if i % 2 == 0 then 0 else math.pi
		-- streamers sit over the activity belts; a more active star spreads them to higher latitude
		local spread = 0.25 + act * 0.45
		table.insert(lobes, {
			Ang = base + rng:NextNumber(-spread, spread),
			Width = rng:NextNumber(0.10, 0.24),
			Amp = rng:NextNumber(0.55, 1.35),
		})
	end

	local buf = buffer.create(CORONA_SIZE * CORONA_SIZE * 4)
	local half = (CORONA_SIZE - 1) * 0.5
	local invHalf = 1 / half
	local rL = 2 / CORONA_SPAN
	local B1 = 2.565 + 1.425 + 0.0532
	local TAU = math.pi * 2
	for iy = 0, CORONA_SIZE - 1 do
		local dy = (half - iy) * invHalf
		local rowOff = iy * CORONA_SIZE
		for ix = 0, CORONA_SIZE - 1 do
			local dx = (ix - half) * invHalf
			local r = math.sqrt(dx * dx + dy * dy)
			local off = (rowOff + ix) * 4
			local rho = r / rL
			if r >= 1 or rho < 0.985 then
				buffer.writeu32(buf, off, 0)
			else
				local ang = math.atan2(dy, dx)
				local ca, sa = dx / math.max(r, 1e-5), dy / math.max(r, 1e-5)
				local rr = math.max(rho, 1)
				local B = (2.565 * rr ^ -17 + 1.425 * rr ^ -7 + 0.0532 * rr ^ -2.5) / B1

				local S = 0
				for _, lobe in ipairs(lobes) do
					local d = (ang - lobe.Ang + math.pi) % TAU - math.pi
					local w = lobe.Width * (1.6 / (0.6 + rr)) -- helmet base, then a narrowing stalk
					S += lobe.Amp * math.exp(-(d / w) ^ 2)
				end
				local rays = 0.72 + 0.56 * (0.5 + 0.5 * math.noise(ca * 11 + seed, sa * 11, rr * 0.35))
				local fine = 0.85 + 0.3 * (0.5 + 0.5 * math.noise(ca * 31 + seed, sa * 31, rr * 0.15))
				local polar = math.abs(sa) ^ 5 * (0.25 + 0.75 * (0.5 + 0.5 * math.noise(ca * 38 + seed, sa * 38, rr * 0.2))) * 0.7
				local M = (0.32 + S * 0.95 + polar) * rays * fine
				M = 1 + (M - 1) * smoothstep(1.0, 1.3, rr)

				local Ic = B * M * 6.4
				local glare = 0.10 * math.exp(-(rr - 1) * 0.78)
				local chrom = 1.15 * math.exp(-((rho - 1.012) / 0.015) ^ 2)
				local tot = Ic + glare + chrom
				local edge = smoothstep(1.0, 0.78, r)
				local alpha = clamp01((1 - math.exp(-tot * 1.95)) * edge)

				local kw = smoothstep(1.0, 1.45, rr)
				-- Thomson-scattered photospheric light: pearly white, warmer close to the limb
				local wr = lerpNum(limbCol.R, 1.0, kw)
				local wg = lerpNum(limbCol.G, 0.97, kw)
				local wb = lerpNum(limbCol.B, 0.93, kw)
				local inv = 1 / math.max(tot, 1e-6)
				local cr = (wr * Ic + starCol.R * glare + 1.0 * chrom) * inv
				local cg = (wg * Ic + starCol.G * glare + 0.40 * chrom) * inv
				local cb = (wb * Ic + starCol.B * glare + 0.50 * chrom) * inv
				buffer.writeu8(buf, off, math.floor(clamp01(cr) * 255))
				buffer.writeu8(buf, off + 1, math.floor(clamp01(cg) * 255))
				buffer.writeu8(buf, off + 2, math.floor(clamp01(cb) * 255))
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end
	pcall(function()
		coronaEI:WritePixelsBuffer(Vector2.zero, Vector2.new(CORONA_SIZE, CORONA_SIZE), buf)
	end)
end

-- Synthesize 256x256 silky isotropic + Mie forward-scattering atmospheric sun-glare texture (white RGB, tinted live)
local function bakeAtmoGlareTexture()
	if not atmoGlareEI or atmoGlareBaked then return end
	local buf = buffer.create(ATMO_GLARE_SIZE * ATMO_GLARE_SIZE * 4)
	local half = (ATMO_GLARE_SIZE - 1) * 0.5
	local invHalf = 1 / half

	for iy = 0, ATMO_GLARE_SIZE - 1 do
		local dy = (iy - half) * invHalf
		local dy2 = dy * dy
		local rowOff = iy * ATMO_GLARE_SIZE
		for ix = 0, ATMO_GLARE_SIZE - 1 do
			local dx = (ix - half) * invHalf
			local r2 = dx * dx + dy2
			local off = (rowOff + ix) * 4

			if r2 >= 1.0 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				local r = math.sqrt(r2)
				-- Tight bright solar aureole + silky exponential Mie forward-scattering veil (zero spikes!)
				-- (inner terms strong: the sky right round a real sun is the brightest part of it, and this
				-- also fills the sky dome's sun window so dark space or another world's rings can't show)
				local aureole = math.exp(-r * 6.4) * 1.1
				local mieInner = math.exp(-r * 2.9) * 0.72
				local mieOuter = math.exp(-r * 1.45) * 0.24
				local edgeCut = smoothstep(1.0, 0.58, r)
				local alpha = clamp01((aureole + mieInner + mieOuter) * edgeCut)

				-- Subtle warm-white core to pure tintable white outer halo
				buffer.writeu8(buf, off, 255)
				buffer.writeu8(buf, off + 1, 255)
				buffer.writeu8(buf, off + 2, 255)
				buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
			end
		end
	end

	local ok = pcall(function()
		atmoGlareEI:WritePixelsBuffer(Vector2.zero, Vector2.new(ATMO_GLARE_SIZE, ATMO_GLARE_SIZE), buf)
	end)
	if ok then
		atmoGlareBaked = true
	end
end

-- Synthesize 128x64 seamless equirectangular 3D coronal plasma / magnetic filament shell texture
local function rebuildFilamentShellTexture(star: any)
	if not filamentShellEI then return end
	local coreCol: Color3 = star.CoreColorRGB or star.ColorRGB or Color3.fromRGB(255, 248, 224)
	local limbCol: Color3 = star.LimbColorRGB or Color3.fromRGB(255, 178, 86)
	local coronaCol: Color3 = star.CoronaColorRGB or limbCol
	local seed = (star.Seed or 42) * 0.237
	local flareAct = math.clamp(star.FlareActivity or 0.45, 0.1, 1.0)

	local coreR, coreG, coreB = coreCol.R, coreCol.G, coreCol.B
	local limbR, limbG, limbB = limbCol.R, limbCol.G, limbCol.B
	local corR, corG, corB = coronaCol.R, coronaCol.G, coronaCol.B

	local buf = buffer.create(SHELL_W * SHELL_H * 4)

	for iy = 0, SHELL_H - 1 do
		local v = (iy + 0.5) / SHELL_H
		local theta = v * math.pi
		local sinT = math.sin(theta)
		local cosT = math.cos(theta)
		local beltBoost = 0.65 + 0.45 * sinT
		local rowOff = iy * SHELL_W

		for ix = 0, SHELL_W - 1 do
			local u = (ix + 0.5) / SHELL_W
			local phi = u * math.pi * 2
			local sx = sinT * math.cos(phi)
			local sy = cosT
			local sz = sinT * math.sin(phi)

			-- Domain-warped wispy magnetic plasma filaments wrapping seamlessly around the 3D sphere
			local w1 = math.noise(sx * 2.8 + seed, sy * 2.8, sz * 2.8)
			local w2 = math.noise(sx * 2.8 + seed + 17.3, sy * 2.8 + 5.1, sz * 2.8 - 9.4)
			local wx = sx * 4.6 + w1 * 1.15
			local wy = sy * 4.6 + w2 * 1.15
			local wz = sz * 4.6 - w1 * 0.85

			local f1 = 1.0 - math.abs(math.noise(wx + seed + 3.1, wy, wz)) * 1.85
			local fil1 = math.pow(clamp01(f1), 2.8)
			local f2 = 1.0 - math.abs(math.noise(wx * 2.1 + seed + 31.4, wy * 2.1, wz * 2.1)) * 1.75
			local fil2 = math.pow(clamp01(f2), 3.4)
			local veil = 0.5 + 0.5 * math.noise(sx * 3.2 + seed + 51.2, sy * 3.2, sz * 3.2)

			local intensity = clamp01((fil1 * 0.72 + fil2 * 0.46 + veil * 0.22) * beltBoost * (0.78 + 0.30 * flareAct))
			local alpha = clamp01(intensity * 0.92)

			local cr, cg, cb: number
			if intensity < 0.55 then
				local k = intensity / 0.55
				cr = corR + (limbR - corR) * k
				cg = corG + (limbG - corG) * k
				cb = corB + (limbB - corB) * k
			else
				local k = (intensity - 0.55) / 0.45
				cr = limbR + (coreR - limbR) * k
				cg = limbG + (coreG - limbG) * k
				cb = limbB + (coreB - limbB) * k
			end

			local off = (rowOff + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(cr) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(cg) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(cb) * 255))
			buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
		end
	end

	pcall(function()
		filamentShellEI:WritePixelsBuffer(Vector2.zero, Vector2.new(SHELL_W, SHELL_H), buf)
	end)
end

-- Update rows [startRow .. endRow] of true 3D view-dependent 256x256 spherical photosphere EditableImage.
-- Projects each pixel's 3D hemisphere normal (rightVec*nx + upVec*ny - toStarDir*nz) into star-local
-- rotating coordinates so sunspots, faculae & granulation clusters physically rotate & foreshorten in 3D!
local function updatePhotosphereRows(
	star: any,
	startRow: number,
	endRow: number,
	t: number,
	spinRad: number,
	rightVec: Vector3,
	upVec: Vector3,
	toStarDir: Vector3
)
	if not photosphereEI or not photosphereBuf then return end

	local coreCol: Color3 = star.CoreColorRGB or star.ColorRGB or Color3.fromRGB(255, 246, 220)
	local limbCol: Color3 = star.LimbColorRGB or Color3.fromRGB(255, 168, 72)
	local coronaCol: Color3 = star.CoronaColorRGB or limbCol
	local granScale: number = math.clamp(star.GranulationScale or 7.6, 3.2, 13.5)
	local spotCov: number = math.clamp(star.SunspotCoverage or 0.14, 0.0, 0.40)
	local u1: number = star.LimbDarkeningU1 or 0.44
	local u2: number = star.LimbDarkeningU2 or 0.24
	local seed: number = (star.Seed or 42) * 0.193
	local buf = photosphereBuf

	local coreR, coreG, coreB = coreCol.R, coreCol.G, coreCol.B
	local limbR, limbG, limbB = limbCol.R, limbCol.G, limbCol.B
	local teff: number = star.TemperatureK or 5780
	if photoLutTeff ~= teff then
		photoLutTeff = teff
		for i = 1, LUT_N + 1 do
			local ratio = LUT_MIN + (LUT_MAX - LUT_MIN) * math.min(i - 1, LUT_N - 1) / (LUT_N - 1)
			local c: Color3
			if starPhysics and starPhysics.BlackbodyToRGBAndSPD then
				c = starPhysics.BlackbodyToRGBAndSPD(teff * ratio)
			else
				c = limbCol:Lerp(coreCol, clamp01((ratio - 0.75) / 0.25))
			end
			lutR[i], lutG[i], lutB[i] = c.R, c.G, c.B
		end
	end
	local rimR = limbR * 0.65 + coronaCol.R * 0.35
	local rimG = limbG * 0.65 + coronaCol.G * 0.35
	local rimB = limbB * 0.65 + coronaCol.B * 0.35

	-- Pre-transform camera billboard basis (rightVec, upVec, -toStarDir) into star-local rotating space
	local invStarRot = (CFrame.Angles(STAR_AXIAL_TILT, spinRad, 0)):Inverse()
	local rL = invStarRot:VectorToWorldSpace(rightVec)
	local uL = invStarRot:VectorToWorldSpace(upVec)
	local fL = invStarRot:VectorToWorldSpace(-toStarDir)

	local rLx, rLy, rLz = rL.X, rL.Y, rL.Z
	local uLx, uLy, uLz = uL.X, uL.Y, uL.Z
	local fLx, fLy, fLz = fL.X, fL.Y, fL.Z

	local half = (PHOTO_SIZE - 1) * 0.5
	local invHalf = 1 / half
	local spotThresh = 0.44 - spotCov * 0.46
	local granK = lerpNum(NAKED_GRAN, 1, spotVis)
	local warpScale = granScale * 0.38
	local fineScale = granScale * 2.15
	local tFlow1 = t * 0.15
	local tFlow2 = t * 0.09
	local tFlow3 = t * 0.21
	local tSpot = t * 0.012

	for iy = startRow, endRow do
		local ny = (half - iy) * invHalf
		local ny2 = ny * ny
		local uNx = uLx * ny
		local uNy = uLy * ny
		local uNz = uLz * ny
		local rowOff = iy * PHOTO_SIZE

		for ix = 0, PHOTO_SIZE - 1 do
			local nx = (ix - half) * invHalf
			local r2 = nx * nx + ny2
			local off = (rowOff + ix) * 4

			if r2 >= 1.0 then
				buffer.writeu8(buf, off, 0)
				buffer.writeu8(buf, off + 1, 0)
				buffer.writeu8(buf, off + 2, 0)
				buffer.writeu8(buf, off + 3, 0)
			else
				local r = math.sqrt(r2)
				local nz = math.sqrt(math.max(0, 1.0 - r2))
				local ld = sampleLimbDarkening(nz, u1, u2)
				-- to the naked eye the dazzled disc looks almost evenly bright; the filter shows the full darkening
				ld = 1 - (1 - ld) * lerpNum(0.35, 1, spotVis)

				-- True 3D star-local unit surface normal
				local lx = rLx * nx + uNx + fLx * nz
				local ly = rLy * nx + uNy + fLy * nz
				local lz = rLz * nx + uNz + fLz * nz

				-- 1. Domain-warped multi-scale cellular convective granulation
				-- Zero-crossings of 3D noise form crisp dark intergranular lanes; interiors form bright hot granules!
				local warp = math.noise(lx * warpScale + seed, ly * warpScale + tFlow2, lz * warpScale - tFlow2) * 0.34
				local gx = lx * granScale + warp
				local gy = ly * granScale - warp * 0.7
				local gz = lz * granScale + warp * 0.85

				local g1 = math.noise(gx + seed + tFlow1, gy + tFlow2, gz - tFlow1)
				local cell1 = math.sqrt(clamp01(math.abs(g1) * 2.55))

				local g2 = math.noise(lx * fineScale + seed + 19.3 - tFlow3, ly * fineScale + warp * 1.4, lz * fineScale + tFlow3)
				local cell2 = math.sqrt(clamp01(math.abs(g2) * 2.45))

				-- Fiery plasma filament ridges & hot convective bright-points
				local filNoise = 1.0 - math.abs(math.noise(gx * 0.65 + seed + 37.1 - tFlow2, gy * 0.65 + tFlow1, gz * 0.65)) * 2.1
				local plasmaFilament = math.pow(clamp01(filNoise), 2.4) * 0.24
				local hotSparks = math.pow(clamp01(0.5 + 0.5 * math.noise(lx * fineScale * 1.35 + seed + tFlow3, ly * fineScale * 1.35, lz * fineScale * 1.35 - tFlow2)), 5.0) * 0.22

				local superG = 0.5 + 0.5 * math.noise(lx * 2.4 + seed + 41.2, ly * 2.4, lz * 2.4 + tFlow2 * 0.4)
				local plasma = 1 + (((cell1 * 0.64 + cell2 * 0.36) - 0.52) * GRAN_CONTRAST + (superG - 0.5) * 0.08 + plasmaFilament + hotSparks) * granK

				-- 2. Active-belt sunspot groups: dark umbra + radially striated penumbra + limb-bright faculae!
				local latDist = (math.abs(ly) - 0.28) / 0.21
				local latActivity = math.exp(-(latDist * latDist))
				local spotBase = math.noise(lx * 3.2 + seed + 71.7, ly * 3.2, lz * 3.2 + tSpot)
				local spotSub = math.noise(lx * 9.2 + seed + 13.4, ly * 9.2, lz * 9.2 - tSpot)
				local spotVal = (spotBase * 0.76 + spotSub * 0.24) * (0.46 + 0.72 * latActivity)

				local spotDim = 1.0
				local facula = 0.0
				if spotVal > spotThresh then
					local excess = spotVal - spotThresh
					if excess > 0.088 then
						-- Deep dark magnetic umbra
						local uDepth = clamp01((excess - 0.088) / 0.11)
						spotDim = 0.32 - uDepth * 0.22
					else
						-- Radially striated fibrous penumbra
						local pFrac = excess / 0.088
						local striation = 0.5 + 0.5 * math.noise(lx * 24.0 + seed, ly * 24.0, lz * 24.0)
						spotDim = lerpNum(0.84, 0.34, pFrac) * (0.82 + 0.36 * striation)
					end
				elseif spotVal > (spotThresh - 0.13) then
					-- Bright glowing magnetic faculae/plages (crispest near the solar limb!)
					local fNorm = clamp01((spotVal - (spotThresh - 0.13)) / 0.13)
					local limbFaculaBoost = 1.0 + (1.0 - nz) * 1.45
					facula = fNorm * fNorm * 0.26 * limbFaculaBoost
				end

				-- naked eye: no sunspots or faculae; visor: full detail
				spotDim = 1 + (spotDim - 1) * spotVis
				facula *= spotVis

				-- 3. Intensity -> local brightness temperature -> Planck colour. Limb darkening is the
				-- view grazing cooler, higher layers (I ~ T^4 bolometrically), so the limb is both darker
				-- and redder; umbrae (~0.7 Teff) come out deep red-brown.
				local I = math.clamp((plasma * spotDim + facula) * ld, 0.02, 1.25)
				local tRatio = I ^ 0.25
				local li = math.clamp((tRatio - LUT_MIN) / (LUT_MAX - LUT_MIN) * (LUT_N - 1), 0, LUT_N - 1.001)
				local i0 = math.floor(li)
				local fr = li - i0
				local bright = math.min(I, 1.1) ^ 1.15
				-- display grading: deepen the chroma of cooler regions so the limb and umbrae read warm
				-- under bloom (the disc centre stays the star's own white)
				local sat = 1 + 4.5 * math.max(0, 1 - tRatio)
				local warm = clamp01(r * 1.15) -- centre stays white, grading grows toward the limb
				local cr = (lutR[i0 + 1] * (1 - fr) + lutR[i0 + 2] * fr) ^ sat * bright
				local cg = (lutG[i0 + 1] * (1 - fr) + lutG[i0 + 2] * fr) ^ sat * bright * lerpNum(1, WARM_G, warm)
				local cb = (lutB[i0 + 1] * (1 - fr) + lutB[i0 + 2] * fr) ^ sat * bright * lerpNum(1, WARM_B, warm)
				local heat = I
				-- naked eye: the dazzled disc saturates to white (only the very limb keeps the star's warmth)
				local wk = 0.72 * (1 - spotVis) * (1 - r2 * r2)
				if wk > 0 then
					local wv = math.min(bright * 1.08, 1)
					cr += (wv - cr) * wk
					cg += (wv - cg) * wk
					cb += (wv - cb) * wk
				end

				-- Subtle warm chromospheric rim glow at r in [0.945, 1.0] + crisp anti-aliased limb feather
				if r > 0.945 then
					local rimT = smoothstep(0.945, 0.986, r) * 0.62 * lerpNum(0.65, 1, spotVis)
					cr = cr + (rimR - cr) * rimT
					cg = cg + (rimG - cg) * rimT
					cb = cb + (rimB - cb) * rimT
				end

				local edgeAlpha = if r > 0.970 then smoothstep(1.0, 0.970, r) else 1.0
				local gain = 1

				buffer.writeu8(buf, off, math.floor(clamp01(cr * gain) * 255))
				buffer.writeu8(buf, off + 1, math.floor(clamp01(cg * gain) * 255))
				buffer.writeu8(buf, off + 2, math.floor(clamp01(cb * gain) * 255))
				buffer.writeu8(buf, off + 3, math.floor(edgeAlpha * 255))
			end
		end
	end

	pcall(function()
		photosphereEI:WritePixelsBuffer(Vector2.zero, Vector2.new(PHOTO_SIZE, PHOTO_SIZE), buf)
	end)
end

-- Daytime sky: other worlds (globes, rings, cloud shells) sitting right next to the sun can't be seen
-- through the bright aureole. They are drawn far behind the sky dome's sun window, so without this a
-- backlit ring or moon showed as a dark streak/dot across the glare.
local NEAR_SUN_FOLDERS = { "ClientPlanets", "ClientClouds" }
local nearSunParts: { BasePart } = {}
local nearSunScanAt = 0
local nearSunFaded: { [BasePart]: number } = {}
local function fadeBodiesNearSun(camPos: Vector3, toStarDir: Vector3, rStarAng: number, k: number)
	local now = os.clock()
	if now >= nearSunScanAt then
		nearSunScanAt = now + 1.5
		table.clear(nearSunParts)
		for _, fname in ipairs(NEAR_SUN_FOLDERS) do
			local f = workspace:FindFirstChild(fname)
			if f then
				for _, d in ipairs(f:GetDescendants()) do
					if d:IsA("BasePart") then
						nearSunParts[#nearSunParts + 1] = d
					end
				end
			end
		end
	end
	local window = math.max(rStarAng, 0.004) * 3.6
	for _, p in ipairs(nearSunParts) do
		local want = 0
		if k > 0.01 and p.Parent then
			local v = p.Position - camPos
			local d = v.Magnitude
			if d > 1 then
				local angR = math.asin(math.min(p.Size.Magnitude * 0.5 / d, 1))
				-- never the world underfoot (huge angular size)
				if angR < 0.35 then
					local ang = math.acos(math.clamp(v:Dot(toStarDir) / d, -1, 1)) - angR
					want = k * smoothstep(window * 1.3, window * 0.75, ang)
				end
			end
		end
		local cur = nearSunFaded[p] or 0
		if math.abs(want - cur) > 0.01 or (want == 0 and cur ~= 0) then
			p.LocalTransparencyModifier = want
			nearSunFaded[p] = if want > 0 then want else nil
		end
	end
	for p in pairs(nearSunFaded) do
		if not p.Parent then
			nearSunFaded[p] = nil
		end
	end
end

-- Share of the sun's disc not hidden by the planet's terrain (0..1). Near ground draws in front of the
-- disc by depth; beyond that the true surface height is marched along three lines through the disc.
local planetMathMod: any = nil
local occVis, occAt = 1, 0
-- Live weather: the sun disc and its glare fade behind thick cloud (WeatherController.GetLight)
local wxCtl: any = nil
local function weatherSunK(): number
	if wxCtl == nil then
		local m = script.Parent:FindFirstChild("WeatherController")
		local ok, r = false, nil
		if m then
			ok, r = pcall(require, m)
		end
		wxCtl = if ok then r else false
	end
	if wxCtl and wxCtl.GetLight then
		local ok, k = pcall(wxCtl.GetLight)
		if ok and type(k) == "number" then
			return math.clamp(k, 0, 1)
		end
	end
	return 1
end

local function terrainSunVisibility(body: any, camPos: Vector3, toStarDir: Vector3, localUp: Vector3, rStarAng: number): number
	local now = os.clock()
	if now < occAt then
		return occVis
	end
	occAt = now + 0.15
	local elev = math.asin(math.clamp(localUp:Dot(toStarDir), -1, 1))
	if elev > rStarAng + 0.12 or not body or typeof(body.Center) ~= "Vector3" then
		occVis = 1
		return 1
	end
	if not planetMathMod then
		planetMathMod = safeRequire("Shared", "SphericalPlanetMath")
	end
	if not planetMathMod or not planetMathMod.SampleRawRadius then
		occVis = 1
		return 1
	end
	local side = localUp:Cross(toStarDir)
	side = if side.Magnitude < 1e-3 then Vector3.xAxis else side.Unit
	local skyUp = side:Cross(toStarDir).Unit
	if skyUp:Dot(localUp) < 0 then
		skyUp = -skyUp
	end
	local floorR = body.OceanRadius or 0
	local seen = 0
	for _, o in ipairs({ -0.7, 0, 0.7 }) do
		local dir = (toStarDir + skyUp * (o * rStarAng)).Unit
		local blocked = false
		local t = ATMO_STAR_DEPTH * 0.9
		while t < 14000 do
			local off = camPos + dir * t - body.Center
			local r = off.Magnitude
			local ok, sr = pcall(planetMathMod.SampleRawRadius, body, off / r)
			if ok and type(sr) == "number" and r < math.max(sr, floorR) then
				blocked = true
				break
			end
			t *= 1.2
		end
		if not blocked then
			seen += 1
		end
	end
	occVis = seen / 3
	return occVis
end

local function clearStarRig()
	table.clear(flarePlumes)
	if starFolder then
		starFolder:Destroy()
		starFolder = nil
	end
	photospherePart = nil
	filamentShellPart = nil
	photoDiscPart = nil
	photoDiscBillboard = nil
	photoDiscImage = nil
	streamerPart = nil
	streamerBillboard = nil
	streamerImage = nil
	atmoGlarePart = nil
	atmoGlareBillboard = nil
	atmoGlareImage = nil
	usePhotosphereDisc = false
	lastRenderRadius = 0
end

local function createAnchorPart(name: string, parent: Instance): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Transparency = 1
	p.Size = Vector3.new(1, 1, 1)
	p.Parent = parent
	return p
end

local function computeBillboardBasis(toStarDir: Vector3, camUpRef: Vector3, camRightRef: Vector3): (Vector3, Vector3)
	local rightVec = toStarDir:Cross(camUpRef)
	if rightVec.Magnitude < 1e-4 then
		rightVec = camRightRef
	else
		rightVec = rightVec.Unit
	end
	local upVec = rightVec:Cross(toStarDir)
	if upVec.Magnitude < 1e-4 then
		upVec = camUpRef
	else
		upVec = upVec.Unit
	end
	return rightVec, upVec
end

local function buildStarRig(star: any)
	clearStarRig()
	currentStar = star

	local existing = workspace:FindFirstChild("ClientStar")
	if existing then existing:Destroy() end

	local folder = Instance.new("Folder")
	folder.Name = "ClientStar"
	folder.Parent = workspace
	starFolder = folder

	local coreCol: Color3 = star.CoreColorRGB or star.ColorRGB or Color3.fromRGB(255, 246, 220)
	local limbCol: Color3 = star.LimbColorRGB or Color3.fromRGB(255, 184, 92)
	local coronaCol: Color3 = star.CoronaColorRGB or limbCol
	local flareAct: number = math.clamp(star.FlareActivity or 0.45, 0.1, 1.0)

	-- 1. Baked FixedSize=true shared unit-sphere clone (0 dynamic EMs) as 3D plume anchor + fallback sphere
	local photo = meshFactory.CreateUnitSphereClone("StarPhotosphere", folder)
	photo.Material = Enum.Material.Neon
	photo.Color = coreCol:Lerp(Color3.new(1, 1, 1), 0.30)
	photo.CastShadow = false
	photospherePart = photo

	-- 2. 256x256 true 3D spherical-projected photosphere EditableImage BillboardGui
	if not photosphereEI then
		photosphereEI = meshFactory.CreateEditableImageSafe(PHOTO_SIZE, PHOTO_SIZE)
		if photosphereEI then
			photosphereBuf = buffer.create(PHOTO_SIZE * PHOTO_SIZE * 4)
		end
	end
	if photosphereEI then
		local cam = workspace.CurrentCamera
		local initToStar = Vector3.new(0, 0, -1)
		local initRight = Vector3.xAxis
		local initUp = Vector3.yAxis
		if cam then
			local delta = (star.Center or Vector3.zero) - cam.CFrame.Position
			if delta.Magnitude > 1 then
				initToStar = delta.Unit
			end
			initRight, initUp = computeBillboardBasis(initToStar, cam.CFrame.UpVector, cam.CFrame.RightVector)
		end
		lastBakeToStarDir = initToStar
		lastBakeCamUp = initUp
		updatePhotosphereRows(star, 0, PHOTO_SIZE - 1, 0, starSpinAngle, initRight, initUp, initToStar)

		local dPart = createAnchorPart("StarPhotosphereDisc", folder)
		photoDiscPart = dPart

		local pbb = Instance.new("BillboardGui")
		pbb.Name = "PhotosphereBillboard"
		pbb.Size = UDim2.new(400, 0, 400, 0)
		pbb.AlwaysOnTop = false
		pbb.LightInfluence = 0
		pbb.Brightness = 2.2
		pbb.MaxDistance = math.huge
		pbb.Active = false
		pbb.Parent = dPart
		photoDiscBillboard = pbb

		local pimg = Instance.new("ImageLabel")
		pimg.Size = UDim2.fromScale(1, 1)
		pimg.BackgroundTransparency = 1
		pimg.ImageColor3 = Color3.new(1, 1, 1)
		pimg.ImageTransparency = 0
		pimg.Parent = pbb
		photoDiscImage = pimg

		local okDisc = pcall(function()
			pimg.ImageContent = Content.fromObject(photosphereEI :: EditableImage)
		end)
		if okDisc then
			usePhotosphereDisc = true
			photo.Transparency = 1
		else
			dPart:Destroy()
			photoDiscPart = nil
			photoDiscBillboard = nil
			photoDiscImage = nil
			usePhotosphereDisc = false
		end
	end

	-- 3. Close-up 3D Translucent Plasma Filament Shell (cloned shared unit sphere + 128x64 equirectangular EI!)
	local shell = meshFactory.CreateUnitSphereClone("StarPlasmaFilamentShell", folder)
	shell.Material = Enum.Material.Neon
	shell.Color = coreCol:Lerp(limbCol, 0.35)
	shell.Transparency = 1.0
	shell.CastShadow = false
	filamentShellPart = shell

	if not filamentShellEI then
		filamentShellEI = meshFactory.CreateEditableImageSafe(SHELL_W, SHELL_H)
	end
	if filamentShellEI and shell:IsA("MeshPart") then
		rebuildFilamentShellTexture(star)
		pcall(function()
			(shell :: MeshPart).TextureContent = Content.fromObject(filamentShellEI :: EditableImage)
		end)
	end

	-- 4. 256x256 Deep-Space Radial Helmet-Streamer Corona BillboardGui
	local sPart = createAnchorPart("StarCoronaStreamers", folder)
	streamerPart = sPart

	local bb = Instance.new("BillboardGui")
	bb.Name = "CoronaBillboard"
	bb.Size = UDim2.new(1200, 0, 1200, 0)
	bb.AlwaysOnTop = false
	bb.LightInfluence = 0
	bb.Brightness = 3.4 + flareAct * 0.95
	bb.MaxDistance = math.huge
	bb.Active = false
	bb.Parent = sPart
	streamerBillboard = bb

	local img = Instance.new("ImageLabel")
	img.Size = UDim2.fromScale(1, 1)
	img.BackgroundTransparency = 1
	img.ImageColor3 = Color3.new(1, 1, 1)
	img.ImageTransparency = 0.04
	img.Parent = bb
	streamerImage = img

	if not coronaEI then
		coronaEI = meshFactory.CreateEditableImageSafe(CORONA_SIZE, CORONA_SIZE)
	end
	if coronaEI then
		rebuildCoronaTexture(star)
		pcall(function()
			img.ImageContent = Content.fromObject(coronaEI :: EditableImage)
		end)
	end

	-- 5. 256x256 Atmospheric Mie Forward-Scattering Sun-Glare BillboardGui (crossfades in inside atmospheres!)
	local gPart = createAnchorPart("StarAtmoGlare", folder)
	atmoGlarePart = gPart

	local gbb = Instance.new("BillboardGui")
	gbb.Name = "AtmoGlareBillboard"
	gbb.Size = UDim2.new(900, 0, 900, 0)
	gbb.AlwaysOnTop = false
	gbb.LightInfluence = 0
	gbb.Brightness = 1.8
	gbb.MaxDistance = math.huge
	gbb.Active = false
	gbb.Parent = gPart
	atmoGlareBillboard = gbb

	local gimg = Instance.new("ImageLabel")
	gimg.Size = UDim2.fromScale(1, 1)
	gimg.BackgroundTransparency = 1
	gimg.ImageColor3 = Color3.new(1, 1, 1)
	gimg.ImageTransparency = 1.0
	gimg.Parent = gbb
	atmoGlareImage = gimg

	if not atmoGlareEI then
		atmoGlareEI = meshFactory.CreateEditableImageSafe(ATMO_GLARE_SIZE, ATMO_GLARE_SIZE)
	end
	if atmoGlareEI then
		bakeAtmoGlareTexture()
		pcall(function()
			gimg.ImageContent = Content.fromObject(atmoGlareEI :: EditableImage)
		end)
	end

	-- 6. 10 Anchored 3D Limb Spicule & Coronal Eruption Plumes (soft glowing particles, scaled with closeFactor)
	local rng = Random.new(math.floor((star.Seed or 42) * 131 + 29))
	for i = 1, FLARE_PLUME_COUNT do
		local lon = ((i - 1) / FLARE_PLUME_COUNT) * math.pi * 2 + rng:NextNumber(-0.24, 0.24)
		-- Concentrate eruptions in active mid-latitude magnetic belts (+/- 10..42 deg)
		local hemi = if (i % 2 == 0) then 1 else -1
		local lat = hemi * rng:NextNumber(0.14, 0.68)
		local cosLat = math.cos(lat)
		local dir = Vector3.new(cosLat * math.cos(lon), math.sin(lat), cosLat * math.sin(lon)).Unit

		-- Orient attachment so its +Y (Top) axis points radially outward from the star
		local refUp = if math.abs(dir.Y) < 0.92 then Vector3.yAxis else Vector3.xAxis
		local tangentX = refUp:Cross(dir).Unit
		local tangentZ = dir:Cross(tangentX).Unit
		local att = Instance.new("Attachment")
		att.Name = "SolarPlume_" .. i
		att.CFrame = CFrame.fromMatrix(dir * 100, tangentX, dir, tangentZ)
		att.Parent = photo

		local baseRate = (3.5 + flareAct * 7.5) * rng:NextNumber(0.75, 1.35)
		local baseSpeed = rng:NextNumber(42, 105) * (0.85 + 0.35 * flareAct)
		local baseSize = rng:NextNumber(24, 48)

		local emitter = Instance.new("ParticleEmitter")
		emitter.Name = "CoronalPlumeEmitter_" .. i
		emitter.EmissionDirection = Enum.NormalId.Top
		emitter.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, coreCol),
			ColorSequenceKeypoint.new(0.35, limbCol),
			ColorSequenceKeypoint.new(1, coronaCol),
		})
		emitter.LightEmission = 1
		emitter.LightInfluence = 0
		emitter.Rate = 0
		emitter.Enabled = false
		emitter.Lifetime = NumberRange.new(1.4, 3.2)
		emitter.Speed = NumberRange.new(baseSpeed * 0.6, baseSpeed)
		emitter.Drag = 0.65
		emitter.SpreadAngle = Vector2.new(34, 34)
		emitter.RotSpeed = NumberRange.new(-35, 35)
		emitter.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.94),
			NumberSequenceKeypoint.new(0.22, 0.38),
			NumberSequenceKeypoint.new(0.65, 0.62),
			NumberSequenceKeypoint.new(1, 1.0),
		})
		emitter.Size = NumberSequence.new({
			NumberSequenceKeypoint.new(0, baseSize * 0.45),
			NumberSequenceKeypoint.new(0.45, baseSize),
			NumberSequenceKeypoint.new(1, baseSize * 0.25),
		})
		emitter.Parent = att

		flarePlumes[#flarePlumes + 1] = {
			Attachment = att,
			Emitter = emitter,
			Dir = dir,
			BaseRate = baseRate,
			BaseSpeed = baseSpeed,
			BaseSize = baseSize,
		}
	end

	-- 7. Progressive High-Resolution Upgrade (starts fast at low-res, refines to crisp hi-res asynchronously)
	starUpgradeToken += 1
	local myToken = starUpgradeToken
	task.spawn(function()
		task.wait(0.6)
		if myToken ~= starUpgradeToken or currentStar ~= star then return end

		-- Upgrade 1: Photosphere 128 -> 384 (time-sliced so zero frame drop)
		if PHOTO_SIZE < PHOTO_SIZE_HI and photoDiscImage then
			local hiEI = meshFactory.CreateEditableImageSafe(PHOTO_SIZE_HI, PHOTO_SIZE_HI)
			if hiEI and myToken == starUpgradeToken and currentStar == star then
				local oldEI = photosphereEI
				PHOTO_SIZE = PHOTO_SIZE_HI
				photosphereEI = hiEI
				photosphereBuf = buffer.create(PHOTO_SIZE_HI * PHOTO_SIZE_HI * 4)
				local cam = workspace.CurrentCamera
				local toDir = lastBakeToStarDir
				local upV = lastBakeCamUp
				local rightV = Vector3.xAxis
				if cam then
					local delta = (star.Center or Vector3.zero) - cam.CFrame.Position
					if delta.Magnitude > 1 then toDir = delta.Unit end
					rightV, upV = computeBillboardBasis(toDir, cam.CFrame.UpVector, cam.CFrame.RightVector)
				end
				for r0 = 0, PHOTO_SIZE_HI - 1, 24 do
					if myToken ~= starUpgradeToken or currentStar ~= star then return end
					local r1 = math.min(PHOTO_SIZE_HI - 1, r0 + 23)
					updatePhotosphereRows(star, r0, r1, animTime, starSpinAngle, rightV, upV, toDir)
					task.wait()
				end
				if photoDiscImage and photoDiscImage.Parent and myToken == starUpgradeToken then
					local okBind = pcall(function()
						(photoDiscImage :: ImageLabel).ImageContent = Content.fromObject(hiEI)
					end)
					if okBind and oldEI and oldEI ~= hiEI then
						pcall(function() (oldEI :: EditableImage):Destroy() end)
					end
					photoRowCursor = 0
				end
			end
		end

		task.wait(0.35)
		if myToken ~= starUpgradeToken or currentStar ~= star then return end

		-- Upgrade 2: Corona 128 -> 512
		if CORONA_SIZE < CORONA_SIZE_HI and streamerImage then
			local hiCorona = meshFactory.CreateEditableImageSafe(CORONA_SIZE_HI, CORONA_SIZE_HI)
			if hiCorona and myToken == starUpgradeToken and currentStar == star then
				local oldCorona = coronaEI
				CORONA_SIZE = CORONA_SIZE_HI
				coronaEI = hiCorona
				rebuildCoronaTexture(star)
				if streamerImage and streamerImage.Parent and myToken == starUpgradeToken then
					local okBind = pcall(function()
						(streamerImage :: ImageLabel).ImageContent = Content.fromObject(hiCorona)
					end)
					if okBind and oldCorona and oldCorona ~= hiCorona then
						pcall(function() (oldCorona :: EditableImage):Destroy() end)
					end
				end
			end
		end

		task.wait(0.35)
		if myToken ~= starUpgradeToken or currentStar ~= star then return end

		-- Upgrade 3: Atmospheric Glare 128 -> 384
		if ATMO_GLARE_SIZE < ATMO_GLARE_SIZE_HI and atmoGlareImage then
			local hiGlare = meshFactory.CreateEditableImageSafe(ATMO_GLARE_SIZE_HI, ATMO_GLARE_SIZE_HI)
			if hiGlare and myToken == starUpgradeToken and currentStar == star then
				local oldGlare = atmoGlareEI
				ATMO_GLARE_SIZE = ATMO_GLARE_SIZE_HI
				atmoGlareEI = hiGlare
				atmoGlareBaked = false
				bakeAtmoGlareTexture()
				if atmoGlareImage and atmoGlareImage.Parent and myToken == starUpgradeToken then
					local okBind = pcall(function()
						(atmoGlareImage :: ImageLabel).ImageContent = Content.fromObject(hiGlare)
					end)
					if okBind and oldGlare and oldGlare ~= hiGlare then
						pcall(function() (oldGlare :: EditableImage):Destroy() end)
					end
				end
			end
		end

		task.wait(0.35)
		if myToken ~= starUpgradeToken or currentStar ~= star then return end

		-- Upgrade 4: 3D Plasma Filament Shell 128x64 -> 256x128
		if SHELL_W < SHELL_W_HI and filamentShellPart and filamentShellPart:IsA("MeshPart") then
			local hiShell = meshFactory.CreateEditableImageSafe(SHELL_W_HI, SHELL_H_HI)
			if hiShell and myToken == starUpgradeToken and currentStar == star then
				local oldShell = filamentShellEI
				SHELL_W, SHELL_H = SHELL_W_HI, SHELL_H_HI
				filamentShellEI = hiShell
				rebuildFilamentShellTexture(star)
				if filamentShellPart and filamentShellPart.Parent and myToken == starUpgradeToken then
					local okBind = pcall(function()
						(filamentShellPart :: MeshPart).TextureContent = Content.fromObject(hiShell)
					end)
					if okBind and oldShell and oldShell ~= hiShell then
						pcall(function() (oldShell :: EditableImage):Destroy() end)
					end
				end
			end
		end
	end)
end

function StarRenderer.GetEclipseFactor(): number
	return eclipseFactor
end

function StarRenderer.GetApparentAngularRadius(): number
	return apparentAngR
end

function StarRenderer.GetStarDirectionFrom(pos: Vector3): Vector3
	local starCenter: Vector3 = if currentStar and currentStar.Center then currentStar.Center else Vector3.zero
	local delta = starCenter - pos
	if delta.Magnitude < 1e-3 then
		return Vector3.yAxis
	end
	return delta.Unit
end

function StarRenderer.RebuildForNewSystem()
	if not planetRegistry then return end
	local star = planetRegistry.Star
	if not star then return end
	if star == currentStar and starFolder and starFolder.Parent then
		return
	end
	buildStarRig(star)
end

function StarRenderer.Init(deps: { [string]: any }?)
	local d = deps or {}
	planetRegistry = d.PlanetRegistry or safeRequire("Shared", "PlanetRegistry")
	starPhysics = d.StarPhysics or safeRequire("Shared", "StarPhysics")
	meshFactory = d.CelestialMeshFactory or safeRequire("Client", "CelestialMeshFactory")
	scaledSpaceMod = safeRequire("Client", "ScaledSpace")
	atmosphereController = d.AtmosphereController or safeRequire("Client", "AtmosphereController")
	atmosphericScattering = d.AtmosphericScattering or safeRequire("Shared", "AtmosphericScattering")
	scatterMod = d.AtmosphereScatterRenderer or safeRequire("Client", "AtmosphereScatterRenderer")

	if not planetRegistry or not meshFactory then
		warn("[StarRenderer] Missing PlanetRegistry or CelestialMeshFactory")
		return
	end

	StarRenderer.RebuildForNewSystem()

	if regenConn then
		regenConn:Disconnect()
		regenConn = nil
	end
	if planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		regenConn = planetRegistry.SystemRegenerated.Event:Connect(function()
			StarRenderer.RebuildForNewSystem()
		end)
	end

	if isInitialized then
		return
	end
	isInitialized = true

	renderConn = RunService.RenderStepped:Connect(function(dt: number)
		if Lighting:GetAttribute("GalaxyMapOpen") then return end
		local star = planetRegistry and planetRegistry.Star or currentStar
		if not star then return end
		if star ~= currentStar then
			buildStarRig(star)
		end

		local cam = workspace.CurrentCamera
		if not cam then return end
		local camCF = cam.CFrame
		local camPos = camCF.Position
		local starCenter: Vector3 = star.Center or Vector3.zero
		local trueR: number = star.RadiusStuds or 5500

		local toStar = starCenter - camPos
		local starDist = math.max(toStar.Magnitude, trueR * 1.02)
		local toStarDir = toStar / starDist
		local realR = (star.RadiusSolar or 1) * SOLAR_RADIUS_AU * APPARENT_SIZE_GAIN * (star.AUToStuds or AU_REF)
		local visR = trueR * lerpNum(math.min(realR / trueR, 1), 1, smoothstep(10 * trueR, 3 * trueR, starDist))

		-- Physical brightness:
		--  * the disc's surface brightness (radiance) goes as Teff^4 and does NOT change with distance
		--    (closer = bigger, not brighter per area); compressed like the eye does
		--  * Planck colours are normalised to their brightest channel, so orange/red discs lose
		--    luminance on screen; compensate so cool stars still blaze
		--  * total light reaching you = L / d^2 (luminosity and distance): drives the glare/aureole
		--  * the atmosphere's transmittance along the line of sight (sunT below) dims and reddens it
		local teffNow: number = star.TemperatureK or SUN_TEFF
		local surfGain = math.clamp(((teffNow / SUN_TEFF) ^ 4) ^ 0.06, 0.9, 1.3)
		local cc0: Color3 = star.ColorRGB or Color3.new(1, 0.95, 0.9)
		local lumY = math.max(0.2126 * cc0.R + 0.7152 * cc0.G + 0.0722 * cc0.B, 0.2)
		local colourComp = math.clamp((0.97 / lumY) ^ 1.3, 1, 1.8)
		local discGain = surfGain * colourComp
		-- real distance in AU (planets of other star types sit at their own habitable-zone AU)
		local dAU = math.max(starDist / (star.AUToStuds or AU_REF), 0.02)
		local flux = math.max(star.LuminositySolar or 1, 1e-4) / (dAU * dAU)
		local fluxGain = math.clamp(flux ^ 0.2, 0.5, 2.0)

		-- Visor (solar filter) toggle: repaint the whole photosphere at once so the spots appear/vanish
		local wantVisor = Lighting:GetAttribute("StarVisor") == true
		if wantVisor ~= visorOn then
			visorOn = wantVisor
			spotVis = if wantVisor then 1 else 0
			if photosphereEI and usePhotosphereDisc then
				local rv, uv = computeBillboardBasis(toStarDir, camCF.UpVector, camCF.RightVector)
				updatePhotosphereRows(star, 0, PHOTO_SIZE - 1, animTime, starSpinAngle, rv, uv, toStarDir)
				photoRowCursor = 0
				lastBakeToStarDir = toStarDir
				lastBakeCamUp = uv
			end
		end
		if starFolder then
			starFolder:SetAttribute("DiscGain", math.floor(discGain * 100 + 0.5) / 100)
			starFolder:SetAttribute("FluxGain", math.floor(fluxGain * 100 + 0.5) / 100)
			starFolder:SetAttribute("Visor", visorOn)
		end

		-- 1. Analytical solar eclipse occlusion against every spherical planet & moon
		local rStarAng = math.asin(math.clamp(visR / starDist, 0.0005, 0.999))
		local minVis = 1.0
		local bodies = planetRegistry.Bodies or planetRegistry.Planets
		if bodies then
			for _, body in pairs(bodies) do
				if body.IsSpherical and not body.IsStation and body.Kind ~= "Star" and body.Center and body.Radius then
					local toBody = body.Center - camPos
					local bodyDist = toBody.Magnitude
					if bodyDist > 1 and bodyDist < starDist then
						local bodyDir = toBody / bodyDist
						local dot = toStarDir:Dot(bodyDir)
						if dot > 0.25 then
							local sep = math.acos(math.clamp(dot, -1, 1))
							local rBodyAng = math.asin(math.clamp(body.Radius / bodyDist, 0.0002, 0.999))
							if sep < (rStarAng + rBodyAng) then
								local occ = computeCircleOcclusion(rStarAng, rBodyAng, sep)
								minVis = math.min(minVis, 1 - occ)
							end
						end
					end
				end
			end
		end
		eclipseFactor = clamp01(minVis)

		-- 2. Live Atmospheric Coupling (Space <-> Planet Atmosphere <-> Sunset/Horizon)
		local atmoAlpha = 0.0
		local horizonFade = 1.0
		local atmoDiscTint = Color3.new(1, 1, 1)
		local atmoGlareTint = star.ColorRGB or Color3.fromRGB(255, 244, 224)
		local atmoTwilight = 0.0
		local atmoGlareParam = 0.35
		local atmoHazeParam = 1.2
		local sunT = 1.0

		if atmosphereController and atmosphereController.GetCurrentBlend then
			local nearestBody, surfDist, blendAlpha = atmosphereController.GetCurrentBlend()
			atmoAlpha = clamp01(blendAlpha or 0)
			if atmoAlpha > 0.001 then
				local localUp = Vector3.yAxis
				local altitude01 = 0.0
				if nearestBody and typeof(nearestBody.Center) == "Vector3" then
					local off = camPos - nearestBody.Center
					if off.Magnitude > 1 then
						localUp = off.Unit
					end
					local atmoHeight = math.max((nearestBody.OuterAtmosphere or 0) - (nearestBody.Radius or 0), 1)
					altitude01 = clamp01(math.max(surfDist or 0, 0) / atmoHeight)
				end

				local cosZ = math.clamp(localUp:Dot(toStarDir), -1, 1)
				if atmosphereController.GetSolarZenithCos then
					local atmoCosZ = math.clamp(atmosphereController.GetSolarZenithCos(), -1, 1)
					if math.abs(atmoCosZ - cosZ) > 0.05 then
						cosZ = atmoCosZ
					end
				end
				local viewDotSun = math.clamp(camCF.LookVector:Dot(toStarDir), -1, 1)

				-- Evaluate physical Rayleigh + Mie scattering directly via AtmosphericScattering.EvaluateAtSurface
				local sample: any = nil
				if atmosphericScattering and atmosphericScattering.EvaluateAtSurface
					and nearestBody and nearestBody.AtmosphereParams and nearestBody.AtmosphereParams.HasAtmosphere
				then
					sample = atmosphericScattering.EvaluateAtSurface(
						star,
						nearestBody.AtmosphereParams,
						cosZ,
						viewDotSun,
						altitude01
					)
				elseif atmosphereController.GetCurrentSample then
					sample = atmosphereController.GetCurrentSample()
					if atmosphereController.GetSolarZenithCos then
						cosZ = math.clamp(atmosphereController.GetSolarZenithCos(), -1, 1)
					end
				end

				if sample then
					atmoTwilight = clamp01(sample.TwilightFactor or 0)
					atmoGlareParam = math.max(sample.AtmoGlare or 0.35, 0)
					atmoHazeParam = math.max(sample.AtmoHaze or 1.2, 0)

					local rawDirect: Color3 = sample.DirectSunRGB or star.ColorRGB or Color3.new(1, 1, 1)
					local rawSunset: Color3 = sample.SunsetHorizonRGB or rawDirect
					local normDirect = normalizeChromaticity(rawDirect)
					local normSunset = normalizeChromaticity(rawSunset)

					-- Crisp warm-white at noon; fiery orange-crimson at Earth sunset; steel-blue at Mars sunset; ruby under M-dwarfs
					local discCol = normDirect:Lerp(normSunset, atmoTwilight * 0.48)
					atmoDiscTint = discCol:Lerp(Color3.new(1, 1, 1), (1 - atmoTwilight) * 0.22)
					atmoGlareTint = normDirect:Lerp(normSunset, math.clamp(atmoTwilight * 0.78 + 0.16, 0, 1))
				end

				-- Same optical depths as the sky dome: the disc is the star's spectrum times the real
				-- transmittance along the line of sight (dims and reddens toward the horizon)
				if scatterMod and scatterMod.GetSunTransmittanceAt and nearestBody and nearestBody.AtmosphereParams then
					local okT, tr, tg, tb = pcall(scatterMod.GetSunTransmittanceAt, nearestBody, camPos, toStarDir)
					if okT and type(tr) == "number" then
						local sc: Color3 = star.ColorRGB or Color3.fromRGB(255, 244, 224)
						local rr, gg, bb2 = sc.R * tr, sc.G * tg, sc.B * tb
						local chroma = normalizeChromaticity(Color3.new(rr, gg, bb2))
						sunT = clamp01((tr + tg + tb) / 3)
						atmoTwilight = clamp01((0.85 - tb / math.max(tr, 1e-4)) / 0.75)
						atmoDiscTint = chroma
						atmoGlareTint = chroma:Lerp(Color3.new(1, 1, 1), 0.45 * (1 - atmoTwilight))
					end
				end

				-- Smooth horizon setting/rising behind planet limb when inside an atmosphere
				if atmoAlpha > 0.05 then
					-- the horizon dips below level as you climb (sqrt(2h/R)): from a hilltop or a plane the
					-- sun is still up at 0 deg elevation; terrainSunVisibility() handles the real skyline
					local dipS = 0
					if nearestBody and nearestBody.Radius then
						dipS = math.min(math.sqrt(2 * math.max(surfDist or 0, 0) / math.max(nearestBody.Radius, 1)), 0.5)
					end
					local horizonVis = smoothstep(-0.07, 0.05, cosZ + dipS)
					horizonFade = lerpNum(1.0, horizonVis, atmoAlpha)
					-- hills and mountains between us and a low sun
					horizonFade *= lerpNum(1, terrainSunVisibility(nearestBody, camPos, toStarDir, localUp, rStarAng), atmoAlpha)
					-- clouds: a thin veil leaves a pale disc, a deck hides it
					horizonFade *= lerpNum(1, weatherSunK() ^ 0.8, atmoAlpha)
				end
			end
		end

		-- 3. Perspective-projected virtual depth rig (exact angular size, R_render <= 850 studs!)
		-- Scaled-space homothety about the camera: the star is drawn at STAR_DEPTH (behind every
		-- planet's scaled depth) with exact angular size; parts are capped at ~2000 studs.
		-- Same monotonic depth mapping as the planets, so a world behind the star is drawn behind it
		local kStar = math.min(STAR_DEPTH / starDist, 1)
		if scaledSpaceMod then
			kStar = scaledSpaceMod.BodyK(math.max(starDist - trueR, 1), trueR * 2)
		end
		local projDist = starDist * kStar
		local rRender = visR * kStar
		if rRender > MAX_RENDER_RADIUS then
			local shrink = MAX_RENDER_RADIUS / rRender
			projDist *= shrink
			rRender = MAX_RENDER_RADIUS
		end
		-- Inside an atmosphere, draw the star just behind the farthest terrain (TERRAIN_MAX 2500) and in
		-- front of the horizon backdrop ring (2650): hills still hide a setting sun, the backdrop never does.
		-- Same angular size, only the depth changes.
		if atmoAlpha > 0.02 and projDist > ATMO_STAR_DEPTH then
			local s = ATMO_STAR_DEPTH / projDist
			projDist = ATMO_STAR_DEPTH
			rRender *= s
		end
		rRender = math.max(rRender, 0.5)

		local renderPos = camPos + toStarDir * projDist
		starSpinAngle = (starSpinAngle + dt * 0.032) % (math.pi * 2)
		animTime += dt

		local starCF = CFrame.new(renderPos) * CFrame.Angles(STAR_AXIAL_TILT, starSpinAngle, 0)
		local hiddenByEclipse = (eclipseFactor < 0.015) or (horizonFade < 0.005)
		local closeFactor = smoothstep(12.0 * trueR, 2.2 * trueR, starDist)
		local needsRescale = math.abs(rRender - lastRenderRadius) > 0.5

		-- Alive fiery dimming & brightening (multi-harmonic solar convective breathing + flare surge)
		local flareActNow = math.clamp(star.FlareActivity or 0.45, 0.1, 1.0)
		local pulseAmp = 0.10 + 0.08 * flareActNow
		local slowSwell = math.sin(animTime * 0.78) * 0.50
		local midSurge = math.sin(animTime * 2.05 + 1.1) * 0.32
		local plasmaShimmer = math.sin(animTime * 4.9 + 0.4) * math.sin(animTime * 1.45) * 0.18
		local firePulse = 1 + pulseAmp * (slowSwell + midSurge + plasmaShimmer)
		local coronaPulse = 1 + (pulseAmp * 1.6) * (slowSwell * 0.8 + midSurge * 0.7 + plasmaShimmer * 0.6)

		if photospherePart then
			photospherePart.CFrame = starCF
			if needsRescale then
				local diam = rRender * 2
				photospherePart.Size = Vector3.new(diam, diam, diam)
			end
			if hiddenByEclipse or usePhotosphereDisc then
				photospherePart.Transparency = 1
			else
				photospherePart.Transparency = 0
			end
		end

		-- 4. 256x256 Photosphere Billboard (spectral attenuation, atmospheric wash-out, horizon fade)
		if photoDiscPart and photoDiscBillboard and photoDiscImage then
			photoDiscPart.CFrame = CFrame.new(renderPos - toStarDir * (rRender * 0.04))
			-- Slightly bloom apparent solar disc inside thick midday atmosphere; stay crisp at sunset & in space
			local atmoDiscScale = 1.0 + atmoAlpha * (0.04 * (1 - atmoTwilight) + math.min(atmoHazeParam, 4) * 0.008)
			-- irradiation: a blinding source spreads past its true edge on the eye/sensor, so the unfiltered
			-- core reads a little larger (never resolved: the glare stays on top). Off for the visor, a dim
			-- low sun and eclipses (the Moon must cover the true disc).
			local irr = 1 + lerpNum(0.8, 0.3 * sunT * sunT, atmoAlpha) * (1 - spotVis) * smoothstep(0.97, 1, eclipseFactor)
			local discDiam = rRender * 2.02 * atmoDiscScale * irr
			apparentAngR = math.atan(discDiam * 0.5 / math.max(projDist, 1))
			photoDiscBillboard.Size = UDim2.new(discDiam, 0, discDiam, 0)
			-- In space keep the disc below clipping so limb darkening and granulation read; through air
			-- it scales with the transmitted flux
			-- low sun: the dimmed, reddened disc should read as a distinct disc inside its aureole
			local airBright = lerpNum(22, 5.2, atmoTwilight) * (0.28 + 0.72 * math.sqrt(sunT))
			local nakedBright = lerpNum(DISC_SPACE_BRIGHTNESS, airBright, atmoAlpha) * discGain * firePulse
			-- the filter cuts the disc to well under bloom (scaled by transmittance so a sunset disc is dimmer)
			local visorBright = VISOR_DISC_BRIGHTNESS * lerpNum(1, 0.35 + 0.65 * math.sqrt(sunT), atmoAlpha) * lerpNum(1, firePulse, 0.4)
			photoDiscBillboard.Brightness = lerpNum(nakedBright, visorBright, spotVis)
			-- a high sun reads white-hot; the transmitted colour shows as it sinks
			-- (a low sun crosses a long air path: deepen the transmitted colour so the disc goes amber/red)
			-- (a sunset sun is a yellow-white core with an orange rim, never blood red: keep some green and
			-- blue in the tint; the texture's warm limb supplies the rim)
			local lowSun = clamp01(1 - sunT)
			local dc = normalizeChromaticity(atmoDiscTint)
			local discTint = Color3.new(1, math.max(dc.G, 0.6), math.max(dc.B, 0.3))
			local tintK = atmoAlpha * math.min(0.36 + 0.6 * atmoTwilight + 0.6 * lowSun, 0.85)
			photoDiscImage.ImageColor3 = Color3.new(1, 1, 1):Lerp(discTint, tintK)

			if hiddenByEclipse then
				photoDiscImage.ImageTransparency = 1
			else
				local baseVis = (1 - math.clamp((1 - eclipseFactor) * 0.35, 0, 0.85)) * horizonFade
				photoDiscImage.ImageTransparency = math.clamp(1 - baseVis, 0, 1)
			end
		end

		-- 5. Close-Up 3D Translucent Plasma Filament Shell (differentially rotating in 3D above photosphere!)
		if filamentShellPart then
			local shellSpin = (starSpinAngle * 1.45 + animTime * 0.025) % (math.pi * 2)
			filamentShellPart.CFrame = CFrame.new(renderPos) * CFrame.Angles(STAR_AXIAL_TILT + 0.04, shellSpin, 0.05)
			if needsRescale then
				local shellDiam = rRender * 2.036 -- 1.018 * rRender radius
				filamentShellPart.Size = Vector3.new(shellDiam, shellDiam, shellDiam)
			end
			local shellVis = closeFactor * (1 - atmoAlpha) * eclipseFactor * horizonFade
			if hiddenByEclipse or shellVis < 0.01 then
				filamentShellPart.Transparency = 1.0
			else
				local shellGlow = clamp01(shellVis * lerpNum(0.85, 1.18, clamp01((firePulse - 0.85) / 0.3)))
				filamentShellPart.Transparency = lerpNum(1.0, 0.40, shellGlow)
			end
		end

		-- 6. Deep-Space Helmet-Streamer Corona <-> Atmospheric Mie Sun-Glare Crossfade
		local flareScalePulse = 1 + 0.055 * (slowSwell * 0.7 + midSurge * 0.55)
		if streamerPart and streamerBillboard and streamerImage then
			streamerPart.CFrame = CFrame.new(renderPos + toStarDir * (rRender * 0.35))
			local bbSize = rRender * CORONA_SPAN * flareScalePulse
			streamerBillboard.Size = UDim2.new(bbSize, 0, bbSize, 0)
			streamerBillboard.Brightness = (3.4 + flareActNow * 0.95) * coronaPulse
			local spaceFade = math.pow(1 - atmoAlpha, 1.4)
			-- the corona is always there; the glare that hides it is the photosphere, so it holds up
			-- (slightly brighter, relatively) during an eclipse
			local coronaVis = spaceFade * (0.88 + 0.12 * (1 - eclipseFactor)) * horizonFade
				* lerpNum(1, 0.35, spotVis) -- the solar filter blocks most of the faint corona
			streamerImage.ImageTransparency = math.clamp(1 - coronaVis * 0.97, 0.03, 1.0)
		end

		if atmoGlarePart and atmoGlareBillboard and atmoGlareImage then
			local gOff = if atmoAlpha > 0.02 then math.min(rRender * 0.45, ATMO_GLARE_OFFSET) else rRender * 0.45
			atmoGlarePart.CFrame = CFrame.new(renderPos + toStarDir * gOff)
			if atmoAlpha > 0.002 and horizonFade > 0.005 then
				local glareMul = 4.6 + math.clamp(atmoGlareParam, 0, 1.5) * 1.55
					+ math.clamp(atmoHazeParam, 0, 5.5) * 0.40
					+ atmoTwilight * 1.35
				-- aureole size and strength follow the light actually arriving (L/d^2, times transmittance)
				-- sized in angle, not by the disc (a real aureole spans degrees round a 0.27-degree sun)
				local gSize = projDist * 2 * math.tan(math.rad(0.62) * glareMul) * (0.8 + 0.2 * fluxGain)
				atmoGlareBillboard.Size = UDim2.new(gSize, 0, gSize, 0)
				-- aureole (Mie forward scattering) scales with the transmitted flux
				local gg = Lighting:GetAttribute("StarGlareGain")
				atmoGlareBillboard.Brightness = (6.8 + (1 - atmoTwilight) * 5.4 + math.min(atmoGlareParam, 1.2) * 1.5) * (0.3 + 0.7 * sunT)
					* fluxGain * math.sqrt(colourComp) * (if type(gg) == "number" then gg else ATMO_GLARE_GAIN) * lerpNum(1, firePulse, 0.55)
				atmoGlareImage.ImageColor3 = atmoGlareTint
				local atmoGlareVis = atmoAlpha * (0.45 + 0.55 * eclipseFactor) * horizonFade
					* (0.72 + 0.28 * clamp01(atmoGlareParam + atmoTwilight * 0.45)) * (0.55 + 0.45 * sunT)
					* lerpNum(1, 0.25, spotVis) -- the filter removes most of the sky glare round the disc
				atmoGlareImage.ImageTransparency = math.clamp(1 - atmoGlareVis * 0.92, 0.08, 1.0)
			else
				atmoGlareImage.ImageTransparency = 1.0
			end
		end

		fadeBodiesNearSun(camPos, toStarDir, rStarAng, atmoAlpha * horizonFade)

		-- 7. Close-Up 3D Limb Spicule & Coronal Eruption Jets
		local plumeVis = closeFactor * (1 - atmoAlpha) * eclipseFactor * horizonFade
		local plumesActive = (plumeVis > 0.02) and (not hiddenByEclipse)
		local pScale = math.clamp(rRender / 420, 0.15, 2.2)

		for _, plume in ipairs(flarePlumes) do
			if needsRescale then
				local refUp = if math.abs(plume.Dir.Y) < 0.92 then Vector3.yAxis else Vector3.xAxis
				local tX = refUp:Cross(plume.Dir).Unit
				local tZ = plume.Dir:Cross(tX).Unit
				plume.Attachment.CFrame = CFrame.fromMatrix(plume.Dir * (rRender * 0.99), tX, plume.Dir, tZ)
				local spd = plume.BaseSpeed * pScale
				local sz = plume.BaseSize * pScale
				plume.Emitter.Speed = NumberRange.new(spd * 0.6, spd)
				plume.Emitter.Size = NumberSequence.new({
					NumberSequenceKeypoint.new(0, sz * 0.45),
					NumberSequenceKeypoint.new(0.45, sz),
					NumberSequenceKeypoint.new(1, sz * 0.25),
				})
			end
			if plumesActive then
				plume.Emitter.Enabled = true
				plume.Emitter.Rate = plume.BaseRate * plumeVis * coronaPulse
			else
				if plume.Emitter.Enabled then
					plume.Emitter.Enabled = false
					plume.Emitter.Rate = 0
				end
			end
		end

		if needsRescale then
			lastRenderRadius = rRender
		end

		-- 8. Modulate SunRays gently during solar eclipses
		local sunRays = Lighting:FindFirstChildOfClass("SunRaysEffect")
		-- Crepuscular rays need air to scatter in: none in vacuum (in space the effect only washed the
		-- whole frame grey around a large disc), and they fade as the sun's flux is cut by the air.
		if sunRays then
			local target = 0.06 * atmoAlpha * eclipseFactor * horizonFade * (0.4 + 0.6 * sunT) * lerpNum(1, 0.15, spotVis)
			if math.abs(sunRays.Intensity - target) > 0.002 then
				sunRays.Intensity = target
			end
		end

		-- 9. Time-sliced animated 3D spherical photosphere update (boosts smoothly when orbiting!)
		photoAccum += dt
		-- Only redraw what can be seen: nothing while the disc is off screen, and a slow refresh while it
		-- is only a few dozen pixels wide (granulation detail is far below one screen pixel there).
		local photoInterval = PHOTO_STEP_INTERVAL
		do
			local vpY = math.max(cam.ViewportSize.Y, 1)
			local aspect = cam.ViewportSize.X / vpY
			local tanHalf = math.tan(math.rad(cam.FieldOfView) * 0.5)
			local angR = math.asin(math.clamp(rRender / math.max(projDist, 1e-3), 0, 0.999))
			local pixDiam = math.tan(angR) / math.max(tanHalf, 1e-3) * vpY
			local halfDiag = math.atan(tanHalf * math.sqrt(1 + aspect * aspect))
			local offAxis = math.acos(math.clamp(camCF.LookVector:Dot(toStarDir), -1, 1))
			if offAxis > halfDiag + angR + 0.05 then
				photoInterval = math.huge
			elseif pixDiam < 48 then
				photoInterval = PHOTO_STEP_INTERVAL * 6
			end
		end
		if photoAccum >= photoInterval and photosphereEI and usePhotosphereDisc and not hiddenByEclipse then
			photoAccum = 0
			local rightVec, upVec = computeBillboardBasis(toStarDir, camCF.UpVector, camCF.RightVector)
			local dirChange = 1 - lastBakeToStarDir:Dot(toStarDir)
			local upChange = 1 - lastBakeCamUp:Dot(upVec)
			local isOrbiting = (dirChange > 0.0008) or (upChange > 0.0025)
			local rowsThisStep = if isOrbiting then PHOTO_ROWS_ORBIT else PHOTO_ROWS_BASE

			local r0 = photoRowCursor
			local r1 = math.min(PHOTO_SIZE - 1, r0 + rowsThisStep - 1)
			updatePhotosphereRows(star, r0, r1, animTime, starSpinAngle, rightVec, upVec, toStarDir)
			if r1 >= (PHOTO_SIZE - 1) then
				photoRowCursor = 0
				lastBakeToStarDir = toStarDir
				lastBakeCamUp = upVec
			else
				photoRowCursor = r1 + 1
			end
		end
	end)
end

return StarRenderer

