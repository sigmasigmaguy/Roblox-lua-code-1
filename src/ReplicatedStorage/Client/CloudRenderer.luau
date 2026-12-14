--!strict
--!native
-- CloudRenderer.luau
-- Dual-layer procedural EditableImage (256x128 RGBA) Coriolis weather bands & spiraling storm cyclones.
-- Features:
--   * 2 differentially rotating DoubleSided cloud shells per atmospheric planet (visible from BOTH orbit AND surface!)
--   * Star-spectral & twilight-terminator cloud tinting (golden/crimson sunsets, M-dwarf red clouds, B-star cyan)
--   * Smooth altitude feathering when flying through cloud decks (zero hard clipping!)
--   * Volumetric star-tinted ClientCloudPassMist ParticleEmitter for ANY cloudy planet
--   * Atomic BulkMoveTo sync with live orbiting/rotating body.WorldCF

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local CloudRenderer = {}

local CLOUD_W = 256
local CLOUD_H = 128
local PARK_CF = CFrame.new(0, -90000, 0)

-- Close-range detail: the nearest cloudy planet gets a 1024x512 texture (EditableImage max width 1024),
-- upsampled from the global 256x128 pattern with domain warp + fine fBm so edges turn wispy instead of blocky.
-- Built in the background with a per-frame time budget; only one planet holds it at a time.
-- The nearest cloudy planet's low deck is drawn as two half-spheres, each with its own 1024x1024
-- texture (2048x1024 over the globe: ~50 studs per texel on a 16k planet), so the clouds you see
-- from orbit are the individual clouds you later fly through. The two images and meshes are
-- reserved at start-up, before the terrain streamers fill the shared EditableImage budget
-- (allocating them on approach used to fail and left the blurry 256x128 map up for good).
-- 768 (was 1024): two 1024 images took 8 MB of the shared EditableImage budget, which left the
-- terrain tiles below untextured (flat dark green) in exactly the high view; 768 frees ~3.7 MB.
local HEMI_T = 768
local HI_ENTER_ALT = 3.0 -- upgrade when altitude < R * this
local HI_FRAME_BUDGET = 0.006
-- (smaller while near the ground, where the terrain streamers need the frame time)
local hiBudget = 0.0025
local hiEIs: { EditableImage } = {}
local hemiProtos: { MeshPart } = {}

type CloudLayer = {
	Parts: { BasePart },
	LocalCFs: { CFrame },
	SurfaceApps: { SurfaceAppearance },
	Offset: number,
	AngularSpeed: number,
	Angle: number,
	AxialTiltOffset: CFrame,
	EI: EditableImage?,
	BaseAlphaScale: number,
	MinTransparency: number,
	Low: any?,
	HiParts: { BasePart }?, -- the two half-spheres (nearest planet only)
	HiLocalCFs: { CFrame }?,
	HiOn: boolean?,
}

type PlanetCloudRig = {
	Id: string,
	Body: any,
	Layers: { CloudLayer },
	Coverage: number,
	TintBase: Color3,
	HiState: string?,
}

local planetRegistry: any = nil
local planetMath: any = nil
local atmoScattering: any = nil
local meshFactory: any = nil

local cloudsFolder: Folder? = nil
local cloudRigs: { [string]: PlanetCloudRig } = {}
local cloudRigOrder: { PlanetCloudRig } = {}

local mistPart: Part? = nil
local mistEmitter: ParticleEmitter? = nil

local scaledSpace: any = nil
local quadRenderer: any = nil
local cloudField: any = nil -- VolumetricCloudField: churning 3D cumulus near the camera
-- Earth-like worlds: live weather (WeatherSystem). Their low layer drifts with server time so the
-- clouds and the weather they carry stay together (and are the same on every client).
local weatherSys: any = nil
do
	local ok, m = pcall(function()
		return require(game:GetService("ReplicatedStorage"):WaitForChild("Shared"):WaitForChild("WeatherSystem", 10) :: ModuleScript)
	end)
	if ok then
		weatherSys = m
	end
end

-- Altitude hand-off between the near volumetric field and the orbital shell (studs above surface)
local FIELD_MAX_ALT = 4500
local FIELD_FADE_ALT = 2500
local SHELL_FADE_IN_LO = 450
local SHELL_FADE_IN_HI = 2600
-- the near field floats its cumulus a little above the orbital deck so they clear hills and the
-- treeline over the curved horizon, while staying low in the air (the sky above ~3 scale heights
-- turns dark, so higher clouds would sit against a near-black sky)
local FIELD_DECK_MIN = 320

local isEnabled = true
local isInitialized = false
local regenConn: RBXScriptConnection? = nil
local lastBuiltStar: any = nil
local hiRig: any = nil -- rig currently holding (or building) the hi-res textures
local hiToken = 0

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

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp01((x - e0) / (e1 - e0))
	return t * t * (3 - 2 * t)
end

local function getBodyWorldCF(body: any): CFrame
	if body.WorldCF then
		return body.WorldCF
	end
	return CFrame.new(body.Center or Vector3.zero)
end

local function getStarData(): any
	return if planetRegistry then planetRegistry.Star else nil
end

local function getStarCenter(): Vector3
	if planetRegistry and planetRegistry.Star and planetRegistry.Star.Center then
		return planetRegistry.Star.Center
	end
	return Vector3.zero
end

-- Sample NASA ISS-style wispy Coriolis weather bands & spiraling cyclone density in [0, 1]
local function sampleCloudPattern(dir: Vector3, seed: number, layerIdx: number, coverage: number): (number, number)
	-- Keep terrestrial worlds around 42-50% crisp open coverage so continents & turquoise coasts shine through!
	local effCov = if layerIdx == 1
		then math.clamp(coverage * 0.84, 0.08, 0.72)
		else math.clamp(coverage * 0.62, 0.05, 0.54)

	local baseDens: number? = nil
	local baseStorm: number = 0
	if planetMath and planetMath.SampleCloudLayer then
		local ok, dens, storm = pcall(planetMath.SampleCloudLayer, dir, seed, 0, layerIdx, effCov)
		if ok and typeof(dens) == "number" then
			baseDens = clamp01(dens)
			baseStorm = clamp01(storm or 0)
		end
	end

	local lat = dir.Y
	local absLat = math.abs(lat)
	-- Equatorial ITCZ & mid-latitude storm tracks with clearer subtropical high-pressure belts (NASA Earth look!)
	local subtropClear = 1.0 - 0.30 * math.exp(-math.pow((absLat - 0.36) / 0.14, 2))
	local swirlFreq = if layerIdx == 1 then 2.35 else 3.65
	local sOff = seed * 0.13 + layerIdx * 37.4

	-- Domain-warped Coriolis shear + cyclonic spiral curl
	local px, py, pz = dir.X * swirlFreq, dir.Y * (swirlFreq * 2.15), dir.Z * swirlFreq
	local w1 = math.noise(px * 1.2 + sOff, py * 1.2, pz * 1.2 + 14.2) * 1.22
	local w2 = math.noise(px * 1.2 + 7.9, py * 1.2 + sOff, pz * 1.2) * 1.22
	local curl = math.sign(lat) * 0.62
	local qx = px + w1 - w2 * curl
	local qy = py + w2 * 0.32
	local qz = pz + w2 + w1 * curl

	local n1 = math.noise(qx + sOff, qy, qz)
	local n2 = math.noise(qx * 2.5 + sOff + 23.1, qy * 2.5, qz * 2.5) * 0.44
	local n3 = math.noise(qx * 5.6 + sOff + 51.7, qy * 5.6, qz * 5.6) * 0.24
	local wispDetail = (n1 + n2 + n3) * 0.52 + 0.48

	if baseDens ~= nil then
		-- Sculpt SampleCloudLayer with crisp wispy filaments & clear ocean/continent breaks
		local sculpted = (baseDens * 0.68 + wispDetail * 0.32) * subtropClear
		local cut = if layerIdx == 1 then 0.34 else 0.44
		local dens = smoothstep(cut, cut + 0.34, sculpted)
		local wispy = math.pow(dens, if layerIdx == 1 then 1.15 else 1.35)
		return wispy, clamp01(baseStorm * wispy)
	end

	local thresh = 0.72 - effCov * 0.44 + (layerIdx - 1) * 0.08
	local density = smoothstep(thresh, thresh + 0.26, wispDetail * subtropClear)
	local storm = smoothstep(thresh + 0.20, thresh + 0.42, wispDetail * subtropClear)
	return math.pow(density, 1.15), storm
end

-- Generate procedural 256x128 RGBA NASA ISS Coriolis cloud texture (seamless 360-deg wrap!)
local function buildCloudEditableImage(body: any, star: any, layerIdx: number, coverage: number, tintBase: Color3): (EditableImage?, any)
	local ei = meshFactory.CreateEditableImageSafe(CLOUD_W, CLOUD_H)
	if not ei then return nil, nil end

	local seed: number = (body.Seed or 42) + layerIdx * 17.3
	local spd: Vector3 = if star and star.SPD then star.SPD else Vector3.new(1, 0.96, 0.90)
	local baseR = clamp01(tintBase.R * (0.68 + 0.32 * spd.X))
	local baseG = clamp01(tintBase.G * (0.68 + 0.32 * spd.Y))
	local baseB = clamp01(tintBase.B * (0.68 + 0.32 * spd.Z))
	-- (the upper deck has no counterpart in the near field, so it stays faint: what you see from
	-- orbit is what you fly through)
	local maxAlpha = if layerIdx == 1 then 0.86 else 0.16

	local buf = buffer.create(CLOUD_W * CLOUD_H * 4)
	local densBuf = buffer.create(CLOUD_W * CLOUD_H * 4)
	local stormBuf = buffer.create(CLOUD_W * CLOUD_H * 4)

	for iy = 0, CLOUD_H - 1 do
		local v = (iy + 0.5) / CLOUD_H
		local theta = v * math.pi
		local sinT = math.sin(theta)
		local cosT = math.cos(theta)

		for ix = 0, CLOUD_W - 1 do
			local u = ix / CLOUD_W
			local phi = u * math.pi * 2
			local dir = Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi))
			local dens, storm = sampleCloudPattern(dir, seed, layerIdx, coverage)
			buffer.writef32(densBuf, (iy * CLOUD_W + ix) * 4, dens)
			buffer.writef32(stormBuf, (iy * CLOUD_W + ix) * 4, storm)

			-- Crisp wispy edges, bright convective cloud tops, subtle shaded cyclone cores
			local alpha = clamp01(dens * maxAlpha)
			local bright = 0.88 + 0.12 * dens - 0.12 * storm
			local off = (iy * CLOUD_W + ix) * 4
			buffer.writeu8(buf, off, math.floor(clamp01(baseR * bright) * 255))
			buffer.writeu8(buf, off + 1, math.floor(clamp01(baseG * bright) * 255))
			buffer.writeu8(buf, off + 2, math.floor(clamp01(baseB * bright) * 255))
			buffer.writeu8(buf, off + 3, math.floor(alpha * 255))
		end
	end

	pcall(function()
		ei:WritePixelsBuffer(Vector2.zero, Vector2.new(CLOUD_W, CLOUD_H), buf)
	end)
	return ei, {
		Dens = densBuf,
		Storm = stormBuf,
		R = baseR,
		G = baseG,
		B = baseB,
		MaxAlpha = maxAlpha,
		Seed = seed,
	}
end

local MID_W = 512
local MID_H = 256

local function sampleLow(b: buffer, fx: number, fy: number): number
	-- bilinear on the MID grid, wrapping in u, clamped in v
	fy = math.clamp(fy, 0, MID_H - 1)
	local x0 = math.floor(fx)
	local y0 = math.floor(fy)
	local tx = fx - x0
	local ty = fy - y0
	local y1 = math.min(y0 + 1, MID_H - 1)
	x0 = x0 % MID_W
	local x1 = (x0 + 1) % MID_W
	local a = buffer.readf32(b, (y0 * MID_W + x0) * 4)
	local c = buffer.readf32(b, (y0 * MID_W + x1) * 4)
	local d = buffer.readf32(b, (y1 * MID_W + x0) * 4)
	local e = buffer.readf32(b, (y1 * MID_W + x1) * 4)
	local top = a + (c - a) * tx
	local bot = d + (e - d) * tx
	return top + (bot - top) * ty
end

-- Re-evaluate the true cloud pattern on a 512x256 grid (so the upsample has half-size steps).
local function buildMidGrid(low: any, layerIdx: number, coverage: number, token: number): (buffer?, buffer?)
	local dens = buffer.create(MID_W * MID_H * 4)
	local storm = buffer.create(MID_W * MID_H * 4)
	local t0 = os.clock()
	for iy = 0, MID_H - 1 do
		local theta = (iy + 0.5) / MID_H * math.pi
		local sinT = math.sin(theta)
		local cosT = math.cos(theta)
		for ix = 0, MID_W - 1 do
			local phi = ix / MID_W * math.pi * 2
			local dd, st = sampleCloudPattern(Vector3.new(sinT * math.cos(phi), cosT, sinT * math.sin(phi)), low.Seed, layerIdx, coverage)
			buffer.writef32(dens, (iy * MID_W + ix) * 4, dd)
			buffer.writef32(storm, (iy * MID_W + ix) * 4, st)
			if os.clock() - t0 > hiBudget then
				task.wait()
				if token ~= hiToken then return nil, nil end
				t0 = os.clock()
			end
		end
	end
	return dens, storm
end

-- One cumulus tower seen from above (alpha at tangent offset px, pz from its centre).
local function cuBlob(px: number, pz: number, W: number, dens: number, wob: number): number
	local rr = math.sqrt(px * px + pz * pz)
	return (1 - smoothstep(0.2, 1, rr / (W * 0.5) * (1 + 0.45 * wob))) * (0.55 + 0.4 * math.min(1, dens * 2.5))
end

-- One cloud of the shared weather map, seen from above: alpha at tangent offset (px, pz) studs.
local function blobAlpha(e: any, px: number, pz: number, wob: number): number
	local form, W = e.Form, e.W
	if form == 5 or form == 6 then
		local cs, sn = math.cos(e.Streak), math.sin(e.Streak)
		local along = px * cs + pz * sn
		local across = -px * sn + pz * cs
		if form == 6 then
			local r = math.sqrt((along / (W * 0.55)) ^ 2 + (across / (W * 0.13)) ^ 2) * (1 + 0.3 * wob)
			return (1 - smoothstep(0.2, 1, r)) * 0.2
		end
		local r = math.sqrt((along / (W * 0.5)) ^ 2 + (across / (W * 0.22)) ^ 2) * (1 + 0.25 * wob)
		return (1 - smoothstep(0.5, 1, r)) * 0.6
	end
	local rr = math.sqrt(px * px + pz * pz)
	if form == 2 then
		return (1 - smoothstep(0.45, 1, rr / (W * 0.6) * (1 + 0.25 * wob))) * 0.97
	elseif form == 3 then
		return (1 - smoothstep(0.25, 1, rr / (W * 0.6) * (1 + 0.45 * wob))) * 0.75
	elseif form == 4 then
		return (1 - smoothstep(0.2, 1, rr / (W * 0.65) * (1 + 0.3 * wob))) * 0.55
	end
	-- cumulus: main tower plus its satellite turrets (same layout as the near field)
	local a = cuBlob(px, pz, W, e.Dens, wob)
	local subs = e.Subs
	if subs then
		for _, s in ipairs(subs) do
			local b = cuBlob(px - s.X, pz - s.Z, W * s.S, e.Dens * 0.8, wob)
			if b > a then
				a = b
			end
		end
	end
	return a
end

-- How far (studs) a weather-map cloud's top-view footprint can reach from its centre.
local function splatRadius(e: any): number
	local W = e.W
	if e.Form == 1 then
		local r = W * 0.74
		if e.Subs then
			for _, sb in ipairs(e.Subs) do
				local q = math.sqrt(sb.X * sb.X + sb.Z * sb.Z) + W * sb.S * 0.74
				if q > r then
					r = q
				end
			end
		end
		return r
	end
	-- (every footprint below stays inside this with the edge wobble clamped to +-0.6)
	return W * 1.0
end

-- Pixels of one half-sphere texture (half 0: phi 0..pi, half 1: pi..2pi), yielding to keep the
-- frame budget. Pixel (i, j) sits at phi = (half + i / (T - 1)) * pi, theta = j / (T - 1) * pi,
-- matching CelestialMeshFactory.CreateCloudHemisphere's UVs. Pass 1 splats every cloud of the
-- shared weather map (cat) over its own footprint only; pass 2 adds the faint veil of the broad
-- pattern and the texture. Returns nil if cancelled.
local function buildHemiBuffer(low: any, mid: any, half: number, token: number, cat: any?): buffer?
	local T = HEMI_T
	local PI = math.pi
	local buf = buffer.create(T * T * 4)
	local bestB = buffer.create(T * T)
	local s = (low.Seed or 0) * 0.37 + 11.1
	local noise = math.noise
	local floor, max, min = math.floor, math.max, math.min
	local lr, lg, lb, maxA = low.R, low.G, low.B, low.MaxAlpha
	local sinT, cosT, cosP, sinP = table.create(T, 0), table.create(T, 0), table.create(T, 0), table.create(T, 0)
	for i = 0, T - 1 do
		local th = i / (T - 1) * PI
		sinT[i + 1] = math.sin(th)
		cosT[i + 1] = math.cos(th)
		local ph = (half + i / (T - 1)) * PI
		cosP[i + 1] = math.cos(ph)
		sinP[i + 1] = math.sin(ph)
	end
	local t0 = os.clock()
	local function tick(): boolean
		if os.clock() - t0 > hiBudget then
			task.wait()
			if token ~= hiToken then
				return false
			end
			t0 = os.clock()
		end
		return true
	end

	-- pass 1: the clouds of the weather map, each over its own footprint
	if cat then
		local deckR = cat.DeckR
		local k = (T - 1) / PI
		local phiLo = half * PI
		local n = 0
		for _, e in pairs(cat.Cells) do
			local rad = splatRadius(e)
			local rad2 = rad * rad
			local d = e.Dir
			local dX, dY, dZ = d.X, d.Y, d.Z
			local tx, tz = e.TX, e.TZ
			local txX, txY, txZ, tzX, tzY, tzZ = tx.X, tx.Y, tx.Z, tz.X, tz.Y, tz.Z
			local th = math.acos(math.clamp(dY, -1, 1))
			local ph = math.atan2(dZ, dX)
			if ph < 0 then
				ph += PI * 2
			end
			local ar = rad / deckR
			local y0 = max(0, floor((th - ar) * k))
			local y1 = min(T - 1, math.ceil((th + ar) * k))
			local sMin = min(math.sin(math.max(th - ar, 0)), math.sin(math.min(th + ar, PI)))
			local dphi = if sMin > 1e-3 then ar / sMin else 10
			for o = -1, 1 do
				local lo, hi = ph - dphi + o * PI * 2, ph + dphi + o * PI * 2
				if dphi >= PI then
					lo, hi = phiLo, phiLo + PI
				end
				local x0 = max(0, math.ceil((lo - phiLo) * k))
				local x1 = min(T - 1, floor((hi - phiLo) * k))
				if x0 <= x1 then
					for hy = y0, y1 do
						local st, ct = sinT[hy + 1], cosT[hy + 1]
						local row = hy * T
						for hx = x0, x1 do
							local x, z = st * cosP[hx + 1], st * sinP[hx + 1]
							local dx, dy, dz = x - dX, ct - dY, z - dZ
							local px = (dx * txX + dy * txY + dz * txZ) * deckR
							local pz = (dx * tzX + dy * tzY + dz * tzZ) * deckR
							if px * px + pz * pz < rad2 then
								local wob = math.clamp(noise(x * 170 + s * 0.5, ct * 170, z * 170 + s) * 0.6 + noise(x * 390, ct * 390 + s * 0.3, z * 390) * 0.45, -0.6, 0.6)
								local ba = blobAlpha(e, px, pz, wob)
								if ba > 0.004 then
									local v = floor(min(ba, 1) * 255)
									if v > buffer.readu8(bestB, row + hx) then
										buffer.writeu8(bestB, row + hx, v)
									end
								end
							end
						end
						-- (a cloud near a pole spans many columns: keep the frame budget per row)
						if not tick() then
							return nil
						end
					end
				end
				if dphi >= PI then
					break
				end
			end
			n += 1
			if n % 4 == 0 and not tick() then
				return nil
			end
		end
	end

	-- pass 2: veil of the broad pattern + texture, written as RGBA
	for hy = 0, T - 1 do
		local st, ct = sinT[hy + 1], cosT[hy + 1]
		local v = hy / (T - 1)
		local fy = v * MID_H - 0.5
		local row = hy * T
		for hx = 0, T - 1 do
			local u = (half + hx / (T - 1)) * 0.5
			local base = sampleLow(mid.Dens, u * MID_W, fy)
			local best = buffer.readu8(bestB, row + hx) / 255
			local alpha, bright = 0, 0.8
			if best > 0.003 or base > 0.18 then
				local x, z = st * cosP[hx + 1], st * sinP[hx + 1]
				local f2 = noise(x * 96, ct * 96 + s, z * 96)
				local f3 = noise(x * 210 + s * 0.5, ct * 210, z * 210 + s)
				local puff = f2 * 0.6 + f3 * 0.45
				if cat then
					-- thin veil over the weather systems, densest where the broad pattern is thick
					local veil = clamp01(smoothstep(0.25, 0.85, base + f2 * 0.25) * maxA * 0.26)
					alpha = max(veil, best * (0.9 + 0.12 * puff))
					-- optically thick cores are bright white, thin edges and veil greyer
					bright = 0.8 + 0.2 * best + 0.06 * puff * best
				else
					local edge = 0.30 + 2.8 * base * (1 - base)
					local dd = smoothstep(0.16, 0.84, base + (f2 * 0.6 + f3 * 0.4) * 0.34 * edge)
					alpha = clamp01(dd * maxA * (0.86 + 0.22 * puff))
					bright = 0.80 + 0.18 * dd + puff * 0.16 * dd
				end
			end
			local off = (row + hx) * 4
			buffer.writeu8(buf, off, floor(clamp01(lr * bright) * 255))
			buffer.writeu8(buf, off + 1, floor(clamp01(lg * bright) * 255))
			buffer.writeu8(buf, off + 2, floor(clamp01(lb * bright) * 255))
			buffer.writeu8(buf, off + 3, floor(clamp01(alpha) * 255))
		end
		if not tick() then
			return nil
		end
	end
	return buf
end

local function setLayerTexture(layer: any, ei: EditableImage?)
	if not ei then return end
	for _, sa in ipairs(layer.SurfaceApps) do
		pcall(function()
			sa.ColorMapContent = Content.fromObject(ei)
		end)
	end
	if #layer.SurfaceApps == 0 then
		-- runtime SurfaceAppearance is unavailable here: the shells use MeshPart.TextureContent
		for _, p in ipairs(layer.Parts) do
			if p:IsA("MeshPart") then
				pcall(function()
					p.TextureContent = Content.fromObject(ei)
				end)
			end
		end
	end
end

-- GPU side of the hi-res deck. The images share the engine's EditableImage/EditableMesh memory
-- budget with the planet quadtree and the terrain, which grow until that budget is full, so they
-- are reserved at start-up and kept for the session (the planet switch reuses them). The pixels
-- are painted into Luau buffers in the background and uploaded once the camera is high enough to
-- see the deck.
local HI_GPU_ALT = 450 -- show the hi-res deck above this altitude (studs; the shell is hidden below)
local HI_DROP_ALT = 1000 -- (bake budget switch)
local hiNextTry = 0

-- The two half-sphere meshes are small (fixed-size) but the planet quadtree fills the mesh budget
-- within seconds, so they are made at start-up and kept.
local function ensureHemiProtos(): boolean
	if #hemiProtos == 2 then
		return true
	end
	if not meshFactory or not meshFactory.CreateCloudHemisphere then
		return false
	end
	table.clear(hemiProtos)
	for h = 1, 2 do
		local mp = meshFactory.CreateCloudHemisphere(h - 1, HEMI_T)
		if not mp then
			table.clear(hemiProtos)
			return false
		end
		mp.Transparency = 1
		mp.CFrame = PARK_CF
		hemiProtos[h] = mp
	end
	return true
end

local function acquireHiGPU(): boolean
	if #hiEIs == 2 then
		return true
	end
	if not meshFactory or os.clock() < hiNextTry then
		return false
	end
	hiNextTry = os.clock() + 3
	for h = 1, 2 do
		local ei = meshFactory.CreateEditableImageSafe(HEMI_T, HEMI_T)
		if not ei then
			break
		end
		hiEIs[h] = ei
	end
	if #hiEIs < 2 then
		for _, e in ipairs(hiEIs) do
			pcall(function() e:Destroy() end)
		end
		table.clear(hiEIs)
		return false
	end
	if not ensureHemiProtos() then
		for _, e in ipairs(hiEIs) do
			pcall(function() e:Destroy() end)
		end
		table.clear(hiEIs)
		return false
	end
	return true
end

local function setHiOn(layer: any, on: boolean)
	layer.HiOn = on
	if not on then
		for _, p in ipairs(layer.HiParts or {}) do
			p.Transparency = 1
			p.CFrame = PARK_CF
		end
	end
end

local function releaseHiGPU()
	if hiRig then
		for _, layer in ipairs(hiRig.Layers) do
			setHiOn(layer, false)
			for _, p in ipairs(layer.HiParts or {}) do
				p:Destroy()
			end
			layer.HiParts = nil
		end
		if hiRig.HiState == "live" then
			hiRig.HiState = "ready"
		end
	end
	-- (the images stay reserved: the next system's planet reuses them)
end

local function releaseHiRes(rig: any)
	if not rig then return end
	for _, layer in ipairs(rig.Layers) do
		setHiOn(layer, false)
		for _, p in ipairs(layer.HiParts or {}) do
			p:Destroy()
		end
		layer.HiParts = nil
	end
	rig.HiState = nil
	rig.HiBufs = nil
end

local function ensureHiParts(rig: any, layer: any): boolean
	if layer.HiParts then
		return true
	end
	if #hemiProtos < 2 or #hiEIs < 2 then
		return false
	end
	local body = rig.Body
	local r = (body.Radius or 800) + layer.Offset
	local yScale = 1 - math.clamp(body.Oblateness or 0, 0, 0.25)
	local parts, cfs = {}, {}
	for h = 1, 2 do
		local p = hemiProtos[h]:Clone()
		p.Name = string.format("Clouds_%s_Hemi%d", rig.Id, h)
		p.DoubleSided = false
		p.Material = Enum.Material.SmoothPlastic
		p.Color = rig.TintBase
		p.CastShadow = false
		p.Transparency = 1
		p:SetAttribute("TrueSize", Vector3.new(r * 2, r * 2 * yScale, r))
		pcall(function()
			p.TextureContent = Content.fromObject(hiEIs[h])
		end)
		p.Parent = cloudsFolder
		parts[h] = p
		local c = p:GetAttribute("UnitCenter") :: Vector3?
		cfs[h] = CFrame.new(0, 0, (if c then c.Z else (if h == 1 then 0.5 else -0.5)) * r)
	end
	layer.HiParts = parts
	layer.HiLocalCFs = cfs
	return true
end

-- Upload the built pixels and switch the deck over (called from the render step when high enough).
local function goLive(rig: any): boolean
	local layer = rig.Layers[1]
	local bufs = rig.HiBufs
	if not layer or not bufs or not acquireHiGPU() or not ensureHiParts(rig, layer) then
		return false
	end
	for h = 1, 2 do
		local ok = pcall(function()
			hiEIs[h]:WritePixelsBuffer(Vector2.zero, Vector2.new(HEMI_T, HEMI_T), bufs[h])
		end)
		if not ok then
			return false
		end
	end
	setHiOn(layer, true)
	rig.HiState = "live"
	return true
end

-- CPU side: paint both halves into buffers in the background (no engine budget used).
local function requestHiRes(rig: any)
	if hiRig == rig then return end
	if hiRig then releaseHiRes(hiRig) end
	hiToken += 1
	local token = hiToken
	hiRig = rig
	rig.HiState = "building"
	task.spawn(function()
		-- only the low deck: it carries the near field's clouds (the upper veil stays low-res)
		local layer = rig.Layers[1]
		if not layer or not layer.Low then
			rig.HiState = "failed"
			return
		end
		local t0 = os.clock()
		rig.HiState = "building:mid"
		local md, ms = buildMidGrid(layer.Low, 1, rig.Coverage, token)
		if not md or token ~= hiToken then return end
		local cat: any = nil
		if cloudField and cloudField.GetCatalog then
			local body = rig.Body
			local seed = (body.Seed or 42) + 17.3
			local cov = rig.Coverage
			local deckR = (body.Radius or 800) + math.max(layer.Offset, FIELD_DECK_MIN)
			local okC, c = pcall(cloudField.GetCatalog, rig.Id, deckR, function(dir: Vector3): number
				return (sampleCloudPattern(dir, seed, 1, cov))
			end, seed)
			if okC and c then
				local waited = 0
				while not c.Ready and waited < 60 do
					waited += task.wait(0.25)
					if token ~= hiToken then return end
				end
				if c.Ready then
					cat = c
				end
			end
		end
		local bufs = {}
		for half = 0, 1 do
			rig.HiState = "building:half" .. half
			local buf = buildHemiBuffer(layer.Low, { Dens = md, Storm = ms }, half, token, cat)
			if not buf or token ~= hiToken then return end
			bufs[half + 1] = buf
		end
		rig.HiBufs = bufs
		rig.HiBuildSec = os.clock() - t0
		rig.HiState = "ready"
	end)
end

local function ensureCloudPassMist()
	if mistPart and mistPart.Parent and mistEmitter and mistEmitter.Parent then
		return
	end
	local existing = workspace:FindFirstChild("ClientCloudPassMist")
	if existing then existing:Destroy() end

	local p = Instance.new("Part")
	p.Name = "ClientCloudPassMist"
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Transparency = 1
	p.Size = Vector3.new(44, 24, 44)
	p.CFrame = PARK_CF
	p.Parent = workspace

	local em = Instance.new("ParticleEmitter")
	em.Name = "CloudMistPuffs"
	em.Enabled = false
	em.Rate = 0
	em.Lifetime = NumberRange.new(0.75, 1.45)
	em.Speed = NumberRange.new(6, 22)
	em.SpreadAngle = Vector2.new(180, 180)
	em.RotSpeed = NumberRange.new(-35, 35)
	em.Rotation = NumberRange.new(0, 360)
	em.LightInfluence = 0.65
	em.Size = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 14),
		NumberSequenceKeypoint.new(0.45, 38),
		NumberSequenceKeypoint.new(1, 52),
	})
	em.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1),
		NumberSequenceKeypoint.new(0.28, 0.64),
		NumberSequenceKeypoint.new(0.7, 0.78),
		NumberSequenceKeypoint.new(1, 1),
	})
	em.Color = ColorSequence.new(Color3.fromRGB(238, 244, 255))
	em.Parent = p

	mistPart = p
	mistEmitter = em
end

local function clearCloudRigs()
	hiToken += 1
	releaseHiGPU()
	hiRig = nil
	for _, rig in ipairs(cloudRigOrder) do
		for _, layer in ipairs(rig.Layers) do
			-- (the hi-res images are reserved for the session and reused by the next system)
			for _, p in ipairs(layer.HiParts or {}) do
				p:Destroy()
			end
			layer.HiParts = nil
			for _, p in ipairs(layer.Parts) do
				p:Destroy()
			end
			if layer.EI then
				pcall(function()
					(layer.EI :: EditableImage):Destroy()
				end)
			end
		end
	end
	table.clear(cloudRigs)
	table.clear(cloudRigOrder)
end

local function buildCloudRigs()
	clearCloudRigs()
	if not planetRegistry or not cloudsFolder or not meshFactory then return end

	local star = getStarData()
	local bodies = planetRegistry.Bodies or planetRegistry.Planets
	if not bodies then return end

	for id, body in pairs(bodies) do
		local atmo = body.AtmosphereParams
		if body.IsSpherical and not body.IsStation and body.Kind ~= "Star" and atmo and atmo.HasAtmosphere then
			local coverage: number = atmo.CloudCoverage or 0
			-- a giant's clouds are its bands (drawn in its own map); a speckled weather shell on top hid them
			if body.Archetype == "GasGiant" or body.Archetype == "IceGiant" then
				coverage = 0
			end
			if coverage > 0.05 then
				local R: number = body.Radius or 800
				local oblate: number = body.Oblateness or 0
				local tintBase: Color3 = atmo.CloudTintBase or Color3.fromRGB(246, 248, 252)
				local baseOff: number = atmo.CloudBaseOffset or math.max(36, R * 0.068)
				local topOff: number = atmo.CloudTopOffset or (baseOff + math.max(22, R * 0.036))
				-- Weather lives in the lowest part of the atmosphere (troposphere): keep decks low relative
				-- to the atmosphere so the cloud limb hugs the planet like on real worlds.
				local atmoH = math.max((body.OuterAtmosphere or (R * 1.08)) - R, 40)
				baseOff = math.min(baseOff, atmoH * 0.16)
				topOff = math.min(topOff, baseOff + atmoH * 0.07)

				local layers: { CloudLayer } = {}
				local layerSpecs = {
					-- real weather drifts slowly (~15 studs/s at the deck), not a spinning shell
					{ Offset = baseOff, Speed = 0.0009, Tilt = CFrame.identity, AlphaScale = 1.0 },
					{ Offset = topOff,  Speed = 0.0015, Tilt = CFrame.Angles(0.05, 1.2, -0.04), AlphaScale = 0.85 },
				}

				for lIdx, spec in ipairs(layerSpecs) do
					-- True radius: shells are drawn through ScaledSpace, so no part-size cap is needed here
					local layerR = R + spec.Offset
					if lIdx == 2 and math.abs(layerR - (R + baseOff)) < 12 then
						continue
					end

					local parts, localCFs = meshFactory.CreateShellPartsForBody(
						body,
						layerR,
						oblate,
						string.format("Clouds_%s_L%d", id, lIdx),
						cloudsFolder
					)
					local ei, lowInfo = buildCloudEditableImage(body, star, lIdx, coverage, tintBase)
					local surfaceApps: { SurfaceAppearance } = {}
					local minTrans = 0.0

					for _, p in ipairs(parts) do
						p.Material = Enum.Material.SmoothPlastic
						p.Color = tintBase
						p.CastShadow = false
						if p:IsA("MeshPart") then
							-- single-sided: the shell is only seen from above (it fades out below ~450 studs), and
							-- the far half's inner faces were showing through as dark ghost clouds from orbit
							p.DoubleSided = false
						end
						if ei then
							local sa = Instance.new("SurfaceAppearance")
							sa.AlphaMode = Enum.AlphaMode.Transparency
							sa.Color = Color3.new(1, 1, 1)
							local okSA = pcall(function()
								sa.ColorMapContent = Content.fromObject(ei)
							end)
							if okSA then
								sa.Parent = p
								surfaceApps[#surfaceApps + 1] = sa
							else
								sa:Destroy()
								local okTex = p:IsA("MeshPart") and pcall(function()
									p.TextureContent = Content.fromObject(ei)
								end)
								if okTex then
									p.Transparency = 0.02
									minTrans = math.max(minTrans, 0.02)
								else
									p.Transparency = 0.65
									minTrans = math.max(minTrans, 0.65)
								end
							end
						else
							p.Transparency = 0.65
							minTrans = math.max(minTrans, 0.65)
						end
					end

					layers[#layers + 1] = {
						Parts = parts,
						LocalCFs = localCFs,
						SurfaceApps = surfaceApps,
						Offset = spec.Offset,
						AngularSpeed = spec.Speed,
						Angle = (lIdx - 1) * 1.57,
						AxialTiltOffset = spec.Tilt,
						EI = ei,
						BaseAlphaScale = spec.AlphaScale,
						MinTransparency = minTrans,
						Low = lowInfo,
					}
				end

				if #layers > 0 then
					local rig: PlanetCloudRig = {
						Id = id,
						Body = body,
						Layers = layers,
						Coverage = coverage,
						TintBase = tintBase,
					}
					cloudRigs[id] = rig
					cloudRigOrder[#cloudRigOrder + 1] = rig
				end
			end
		end
	end
end

-- Public API (Section 6.4 of architecture_spec.md)
function CloudRenderer.SetEnabled(enabled: boolean)
	isEnabled = enabled
	if not enabled and mistEmitter then
		mistEmitter.Enabled = false
		mistEmitter.Rate = 0
	end
end

-- QA: hi-res deck state of the nearest cloudy planet
function CloudRenderer.GetHiState(): (string?, string?, number?, number)
	return if hiRig then hiRig.Id else nil, if hiRig then hiRig.HiState else nil, if hiRig then hiRig.HiBuildSec else nil, #hiEIs
end

function CloudRenderer.IsEnabled(): boolean
	return isEnabled
end

function CloudRenderer.GetCloudDensityAt(body: any, worldPos: Vector3): number
	if not isEnabled or not body then return 0 end
	local rig = cloudRigs[body.Id]
	if not rig then return 0 end

	local worldCF = getBodyWorldCF(body)
	local localPos = worldCF:PointToObjectSpace(worldPos)
	local dist = localPos.Magnitude
	local R: number = body.Radius or 800
	local alt = dist - R
	local unitDir = if dist > 1 then localPos / dist else Vector3.yAxis

	local maxDens = 0
	for lIdx, layer in ipairs(rig.Layers) do
		local verticalBand = 1 - smoothstep(10, 34, math.abs(alt - layer.Offset))
		if verticalBand > 0.01 then
			local rotDir = (CFrame.Angles(0, -layer.Angle, 0)):VectorToWorldSpace(unitDir)
			local d = sampleCloudPattern(rotDir, (body.Seed or 42) + lIdx * 17.3, lIdx, rig.Coverage)
			maxDens = math.max(maxDens, d * verticalBand)
		end
	end
	return clamp01(maxDens)
end

-- Dynamic star-tinted volumetric cloud-pass mist for ANY cloudy planet!
function CloudRenderer.UpdateCloudPass(shipPos: Vector3, speed: number, cameraCF: CFrame)
	ensureCloudPassMist()
	if not mistPart or not mistEmitter or not isEnabled or not planetRegistry then
		if mistEmitter then
			mistEmitter.Enabled = false
			mistEmitter.Rate = 0
		end
		return
	end

	local nearestBody, surfDist = planetRegistry.GetNearestPlanet(shipPos)
	if not nearestBody or not cloudRigs[nearestBody.Id] then
		mistEmitter.Enabled = false
		mistEmitter.Rate = 0
		return
	end

	local rig = cloudRigs[nearestBody.Id]
	local bandStrength = 0
	-- near the surface the clouds are the volumetric field's cumulus: mist when inside one of them
	local fieldInside = if cloudField and cloudField.GetInside then cloudField.GetInside() else 0
	if cloudField then
		bandStrength = fieldInside
	else
		for _, layer in ipairs(rig.Layers) do
			local b = 1 - smoothstep(8, 36, math.abs(surfDist - layer.Offset))
			bandStrength = math.max(bandStrength, b)
		end
	end

	if bandStrength < 0.03 then
		mistEmitter.Enabled = false
		mistEmitter.Rate = 0
		return
	end

	local dens = if cloudField then fieldInside else CloudRenderer.GetCloudDensityAt(nearestBody, shipPos)
	local intensity = bandStrength * (0.35 + 0.65 * dens) * smoothstep(12, 90, speed)

	-- Couple mist tint to star & local solar zenith (warm sunset mist at terminator, cool indigo at night!)
	local star = getStarData()
	local upDir = (shipPos - (nearestBody.Center or Vector3.zero))
	upDir = if upDir.Magnitude > 1 then upDir.Unit else Vector3.yAxis
	local toStar = getStarCenter() - shipPos
	toStar = if toStar.Magnitude > 1 then toStar.Unit else Vector3.yAxis
	local cosZ = math.clamp(upDir:Dot(toStar), -1, 1)

	local mistCol = rig.TintBase
	if atmoScattering and atmoScattering.EvaluateAtSurface and star and nearestBody.AtmosphereParams then
		local ok, sample = pcall(atmoScattering.EvaluateAtSurface, star, nearestBody.AtmosphereParams, cosZ, cameraCF.LookVector:Dot(toStar), 0.5)
		if ok and sample and sample.CloudTopRGB then
			mistCol = sample.CloudTopRGB
		end
	end

	mistPart.CFrame = CFrame.new(shipPos + cameraCF.LookVector * 28)
	mistEmitter.Color = ColorSequence.new(mistCol)
	mistEmitter.Rate = math.clamp(intensity * 65, 0, 75)
	mistEmitter.Speed = NumberRange.new(8 + speed * 0.08, 22 + speed * 0.16)
	mistEmitter.Enabled = intensity > 0.04
end

function CloudRenderer.RebuildForNewSystem()
	local star = getStarData()
	if star ~= nil and star == lastBuiltStar and #cloudRigOrder > 0 then
		return
	end
	lastBuiltStar = star
	buildCloudRigs()
end

function CloudRenderer.Init(deps: { [string]: any }?)
	local d = deps or {}
	-- reserve the near-field cloud assets before the terrain streamers fill the shared budgets
	if not cloudField then
		cloudField = safeRequire("Client", "VolumetricCloudField")
		if cloudField then
			pcall(cloudField.Init)
		end
	end
	planetRegistry = d.PlanetRegistry or safeRequire("Shared", "PlanetRegistry")
	planetMath = d.SphericalPlanetMath or safeRequire("Shared", "SphericalPlanetMath")
	atmoScattering = d.AtmosphericScattering or safeRequire("Shared", "AtmosphericScattering")
	meshFactory = d.CelestialMeshFactory or safeRequire("Client", "CelestialMeshFactory")
	scaledSpace = safeRequire("Client", "ScaledSpace")
	if meshFactory and not acquireHiGPU() then
		warn("[CloudRenderer] no EditableImage/EditableMesh budget for the hi-res cloud deck")
	end
	quadRenderer = d.PlanetQuadtreeRenderer or safeRequire("Client", "PlanetQuadtreeRenderer")

	if not planetRegistry or not meshFactory then
		warn("[CloudRenderer] Missing PlanetRegistry or CelestialMeshFactory")
		return
	end

	if not cloudsFolder or not cloudsFolder.Parent then
		local existing = workspace:FindFirstChild("ClientClouds")
		if existing then existing:Destroy() end
		local folder = Instance.new("Folder")
		folder.Name = "ClientClouds"
		folder.Parent = workspace
		cloudsFolder = folder
	end

	ensureCloudPassMist()
	if cloudsFolder and not cloudsFolder:FindFirstChild("CloudQA") then
		local qa = Instance.new("BindableFunction")
		qa.Name = "CloudQA"
		qa.OnInvoke = function()
			return CloudRenderer.GetHiState()
		end
		qa.Parent = cloudsFolder
	end
	lastBuiltStar = getStarData()
	buildCloudRigs()

	if regenConn then
		regenConn:Disconnect()
		regenConn = nil
	end
	if planetRegistry.SystemRegenerated and planetRegistry.SystemRegenerated.Event then
		regenConn = planetRegistry.SystemRegenerated.Event:Connect(function()
			CloudRenderer.RebuildForNewSystem()
		end)
	end

	if isInitialized then
		return
	end
	isInitialized = true

	-- Runs AFTER the camera (Camera + 3): every cloud part is placed relative to this frame's camera.
	-- Before the camera it used last frame's position, so clouds lagged a frame and jittered while moving.
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("CloudRendererStep", Enum.RenderPriority.Camera.Value + 3, function(dt: number)
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local cam = workspace.CurrentCamera
		if not cam then return end
		local camCF = cam.CFrame
		local camPos = camCF.Position
		local star = getStarData()
		local starPos = getStarCenter()

		local moveParts: { BasePart } = {}
		local moveCFs: { CFrame } = {}
		local moveCount = 0
		local fieldInput: any = nil
		local fieldAlt = math.huge

		-- hi-res detail for the nearest cloudy planet in range (kept until another one takes over)
		do
			local best, bestAlt = nil, math.huge
			for _, rig in ipairs(cloudRigOrder) do
				local c: Vector3 = rig.Body.Center or getBodyWorldCF(rig.Body).Position
				local R: number = rig.Body.Radius or 800
				local altR = ((camPos - c).Magnitude - R) / R
				if altR < bestAlt then
					best, bestAlt = rig, altR
				end
			end
			if best and bestAlt < HI_ENTER_ALT and best ~= hiRig then
				requestHiRes(best)
			end
			if hiRig then
				local c: Vector3 = hiRig.Body.Center or getBodyWorldCF(hiRig.Body).Position
				local alt = (camPos - c).Magnitude - (hiRig.Body.Radius or 800)
				hiBudget = if alt < HI_DROP_ALT then 0.0025 else HI_FRAME_BUDGET
				if hiRig.HiState == "ready" and alt > HI_GPU_ALT and isEnabled then
					goLive(hiRig)
				end
			end
		end

		for _, rig in ipairs(cloudRigOrder) do
			local body = rig.Body
			local worldCF = getBodyWorldCF(body)
			local center: Vector3 = body.Center or worldCF.Position
			local R: number = body.Radius or 800
			local toCam = camPos - center
			local camDist = math.max(toCam.Magnitude, 1)
			local surfDist = camDist - R

			-- Compute star-spectral & sunset cloud tint for this body
			local cloudTint = Color3.new(1, 1, 1)
			local fieldTint: Color3? = nil -- view-independent (the field adds forward scattering per puff)
			local fieldSky: Color3? = nil
			local toStar = starPos - center
			local toStarUnit = if toStar.Magnitude > 1 then toStar.Unit else Vector3.yAxis
			if surfDist < R * 1.4 and atmoScattering and atmoScattering.EvaluateAtSurface and star and body.AtmosphereParams then
				local upDir = toCam / camDist
				local cosZ = math.clamp(upDir:Dot(toStarUnit), -1, 1)
				local ok, sample = pcall(atmoScattering.EvaluateAtSurface, star, body.AtmosphereParams, cosZ, camCF.LookVector:Dot(toStarUnit), clamp01(surfDist / math.max(120, R * 0.4)))
				if ok and sample and sample.CloudTopRGB then
					-- Blend from pure orbital tint (1,1,1) to atmospheric sunset/night tint near surface
					local nearT = 1 - smoothstep(R * 0.25, R * 1.25, surfDist)
					cloudTint = Color3.new(1, 1, 1):Lerp(sample.CloudTopRGB, nearT * 0.90)
					if cloudField and surfDist < FIELD_MAX_ALT then
						local ok2, s2 = pcall(atmoScattering.EvaluateAtSurface, star, body.AtmosphereParams, cosZ, 0, clamp01(surfDist / math.max(120, R * 0.4)))
						if ok2 and s2 and s2.CloudTopRGB then
							fieldTint = Color3.new(1, 1, 1):Lerp(s2.CloudTopRGB, nearT * 0.90)
							fieldSky = s2.SkyZenithRGB
						end
					end
				end
			end

			-- near the surface the shell fades out and the volumetric field takes over
			local shellAlt = smoothstep(SHELL_FADE_IN_LO, SHELL_FADE_IN_HI, surfDist)
			for lIdx, layer in ipairs(rig.Layers) do
				local wxOn = lIdx == 1 and weatherSys ~= nil and weatherSys.IsEnabled(body)
				if wxOn then
					layer.Angle = weatherSys.LayerAngle(workspace:GetServerTimeNow())
				else
					layer.Angle = (layer.Angle + dt * layer.AngularSpeed) % (math.pi * 2)
				end
				local layerRotCF = worldCF * layer.AxialTiltOffset * CFrame.Angles(0, layer.Angle, 0)
				if lIdx == 1 and isEnabled and cloudField and surfDist < FIELD_MAX_ALT and surfDist < fieldAlt then
					fieldAlt = surfDist
					local seed = (body.Seed or 42) + 17.3
					local cov = rig.Coverage
					fieldInput = {
						BodyId = rig.Id,
						LayerCF = layerRotCF,
						DeckR = R + math.max(layer.Offset, FIELD_DECK_MIN),
						SurfR = R,
						Seed = seed,
						Sampler = function(dir: Vector3): number
							local dd = sampleCloudPattern(dir, seed, 1, cov)
							return dd
						end,
						Tint = rig.TintBase:Lerp(fieldTint or cloudTint, 0.78),
						Alpha = 1 - smoothstep(FIELD_FADE_ALT, FIELD_MAX_ALT, surfDist),
						SunDir = toStarUnit,
						Sky = fieldSky,
						BodyCF = worldCF,
						Weather = if wxOn then { Body = body, Sys = weatherSys } else nil,
						RawR = if planetMath and planetMath.SampleRawRadius then function(d: Vector3): number
							local r = planetMath.SampleRawRadius(body, d)
							local oR = body.OceanRadius
							if oR and r < oR then
								r = oR
							end
							return r
						end else nil,
					}
				end

				-- Feather transparency gently ONLY right as the camera passes through the thin cloud plane (zero clipping seam!)
				local distToDeck = math.abs(surfDist - layer.Offset)
				local passFeather = smoothstep(4, 24, distToDeck) * (if cloudField then shellAlt else 1)
				-- Scaled space: the deck is one huge shell, so it is drawn with the same homothety as its
				-- planet. Below the deck the shell cannot be drawn (it would exceed the part size limit).
				local shellK: number? = nil
				if scaledSpace and quadRenderer and quadRenderer.GetShellScale then
					shellK = quadRenderer.GetShellScale(rig.Id, camPos, R + layer.Offset)
				end
				local belowDeck = surfDist < layer.Offset + 30
				local showLayer = isEnabled and (passFeather > 0.02) and shellK ~= nil and not belowDeck
				local hiOn = layer.HiOn == true and layer.HiParts ~= nil

				local function place(p: BasePart, localCF: CFrame, show: boolean, sa: SurfaceAppearance?)
					if show then
						if sa then
							sa.Color = cloudTint
						end
						p.Color = rig.TintBase:Lerp(cloudTint, 0.78)
						p.Transparency = math.clamp(1 - passFeather * layer.BaseAlphaScale, layer.MinTransparency, 1)
						local k = shellK :: number
						local ts = p:GetAttribute("TrueSize")
						if typeof(ts) == "Vector3" then
							local s = ts * k
							if math.abs(p.Size.X - s.X) > s.X * 0.002 then
								p.Size = s
							end
						end
						moveCount += 1
						moveParts[moveCount] = p
						moveCFs[moveCount] = scaledSpace.Place(camPos, layerRotCF * localCF, k)
					elseif p.Transparency < 1 or p.Position.Y > -80000 then
						p.Transparency = 1
						moveCount += 1
						moveParts[moveCount] = p
						moveCFs[moveCount] = PARK_CF
					end
				end
				for i, p in ipairs(layer.Parts) do
					place(p, layer.LocalCFs[i], showLayer and not hiOn, layer.SurfaceApps[i])
				end
				local hp = layer.HiParts
				if hp then
					local hcf = layer.HiLocalCFs :: { CFrame }
					for i, p in ipairs(hp) do
						place(p, hcf[i], showLayer and hiOn, nil)
					end
				end
			end
		end

		if moveCount > 0 then
			workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
		end
		if cloudField then
			local ok, err = pcall(cloudField.Update, dt, camPos, fieldInput)
			if not ok then
				warn("[CloudRenderer] cloud field: " .. tostring(err))
			end
		end
	end)
end

return CloudRenderer

