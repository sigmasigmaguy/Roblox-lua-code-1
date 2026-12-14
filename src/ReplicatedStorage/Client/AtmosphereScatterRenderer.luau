--!strict
-- AtmosphereScatterRenderer.luau
-- Physically based sky and atmosphere: single-scattering Rayleigh + Mie (+ ozone-like absorption)
-- integrated along view rays through an exponential atmosphere, with sun optical depth from a
-- Chapman-function approximation (so the planet's own shadow, sunsets and the terminator come out
-- of the maths, not hand-tuned colours).
--
-- Rendering: for every atmospheric body that is close enough to matter, a camera-centred dome
-- (EditableMesh, unlit Neon, per-vertex colour + alpha) is drawn at DOME_RADIUS. Its pole points at
-- the planet centre and its ring spacing is concentrated on the planet's limb, so the same mesh
-- works as a sky dome on the surface and as the limb glow / terminator from orbit. Alpha blending
-- gives  colour = inscatter + transmittance * background,  i.e. aerial perspective over far
-- terrain, the globe, moons and the star behind it, while nearby geometry (< DOME_RADIUS) draws
-- in front of it. The pattern only depends on (distance, sun angle) because the dome's azimuth
-- axis follows the sun, so it is recomputed only when those change; camera rotation is free.

local AssetService = game:GetService("AssetService")
local RunService = game:GetService("RunService")

local M = {}

local DOME_RADIUS = 1000
local NA = 48 -- azimuth segments (even)
local NRA = 16 -- rings between the pole and the ground limb
local NRB = 30 -- rings between the ground limb and the outer edge
local NR = NRA + NRB
local SAMPLES = 12
local MAX_DOMES = 2
local MIN_ANGULAR = 0.004 -- sin of the atmosphere's angular radius below which no dome is drawn
local EXPOSURE = 13
local NEON_GAIN = 0.55
local COLOR_GAMMA = 0.72
local GROUND_GAIN = 0.3
local GROUND_ALPHA = 0.6 -- share of the real extinction drawn as haze over terrain
-- Seen from outside the air (orbit), the limb is drawn with its real brightness as alpha and a
-- lower exposure so the blue stays deep instead of saturating to cyan (Earth-photo look).
local OUTER_EXPOSURE = 0.45
local OUTER_OPACITY = 1.4
local NIGHT_ALPHA = 0.93
local SKY_OPACITY = 10 -- (was 4: the daytime zenith let the starfield through, worse a few hundred studs up)
local HORIZON_FLOOR = 0.3
local SUN_WINDOW = 1.3 -- window radius in units of the star's angular radius
local SUN_WINDOW_DEPTH = 0 -- the star renderer now draws the disc and aureole in front of the dome (was 0.8)
local HORIZON_BAND = 0.08 -- radians above the geometric horizon
local BAND_SEGMENTS = 64
local BAND_RADIUS = 2650 -- behind TERRAIN_MAX (2500) and the in-atmosphere star (2560), in front of the starfield
local BAND_TOP = 0.14 -- backdrop reaches this far above the horizon (radians), past HORIZON_BAND
local BAND_GAMMA = 0.85
local BAND_BRIGHTNESS = 1.8
local SCALE_HEIGHTS = 3 -- atmosphere top = this many Rayleigh scale heights (was 4: hills a few hundred studs
-- up stood above most of the air, so even a low sun lit a blue-white sky around itself)
-- (was 9: the sky went near-black by ~400 studs, i.e. inside the cloud layer. The extinction
-- coefficients are divided by the scale height, so the ground-level sky is unchanged; the air just
-- thins more gently with height and the limb seen from orbit is a little softer.)
local MIE_H_RATIO = 0.3
-- Sunlight path length: game planets are far smaller relative to their air than real ones (R/H ~ 50
-- instead of ~800), so a low sun crossed far too little air and sunsets stayed blue-white. The sun's
-- optical depth uses an effective R/H this many times larger: an Earth-like ~25-40 airmasses at the
-- horizon, golden light and amber horizons, still per planet from its own scattering colours.
local SUN_PATH_X = 10
-- Sky brightness is kept relative to the brightest part of the sky (share below), so the zenith turns
-- deeper blue and the sky dims at dusk instead of every direction being normalised to the same glow.
local SKY_REL = 0.3
local PI = math.pi
local PHASE_R_K = 3 / (16 * PI)

local planetRegistry: any = nil
local enabled = true
local domes: { any } = {}
local surfaceLighting: any = nil
local exp, sqrt, max, min, clamp = math.exp, math.sqrt, math.max, math.min, math.clamp

-- Chapman grazing-incidence function (Schuler 2012), optical depth to infinity in units of H*rho0.
-- X = R/H, h = altitude/H, mu = cos(zenith angle of the ray).
local SQ_HALF_PI = sqrt(PI * 0.5)
local function chapman(X: number, h: number, mu: number): number
	local c = SQ_HALF_PI * sqrt(X + h)
	if mu >= 0 then
		return c / (c * mu + 1) * exp(-h)
	end
	local x0 = sqrt(max(1 - mu * mu, 0)) * (X + h)
	local c0 = SQ_HALF_PI * sqrt(x0)
	local e = X - x0
	if e > 60 then
		return 1e9
	end
	return 2 * c0 * exp(e) - c / (1 - c * mu) * exp(-h)
end

local function atmoParamsFor(body: any): any?
	local P = body.AtmosphereParams
	if not (P and P.HasAtmosphere) or body.IsStation then
		return nil
	end
	local Rg = body.Radius or 0
	local Rt = body.OuterAtmosphere or 0
	if Rt <= Rg + 1 then
		return nil
	end
	local H = Rt - Rg
	local HR = H / SCALE_HEIGHTS
	local HM = HR * MIE_H_RATIO
	local pScale = clamp(max(P.SurfacePressureAtm or 1, 0.04) ^ 0.34, 0.35, 2.2)
	local rb, mb, ab = P.RayleighBeta, P.MieBeta, P.AbsorptionBeta
	return {
		Rg = Rg,
		Rt = Rt,
		HR = HR,
		HM = HM,
		XR = Rg / HR,
		XM = Rg / HM,
		bR = { rb.X * pScale / HR, rb.Y * pScale / HR, rb.Z * pScale / HR },
		bM = { mb.X * pScale / HM, mb.Y * pScale / HM, mb.Z * pScale / HM },
		bA = { ab.X * pScale / HR, ab.Y * pScale / HR, ab.Z * pScale / HR },
		g = clamp(P.MieAnisotropyG or 0.76, 0, 0.95),
	}
end

local function starSPD(): (number, number, number)
	local star = planetRegistry and planetRegistry.Star
	local spd = star and star.SPD
	if typeof(spd) == "Vector3" then
		local m = max(spd.X, spd.Y, spd.Z, 1e-4)
		return spd.X / m, spd.Y / m, spd.Z / m
	end
	return 1, 0.97, 0.92
end

-- Single-scattering integral. Camera at (0,0,d) relative to the planet centre, ray direction
-- (dx,dy,dz), sun direction (sx,0,sz). Returns inscattered radiance (r,g,b, before exposure),
-- mean view transmittance and whether the ray hits the ground.
local function integrate(A: any, d: number, dx: number, dy: number, dz: number, sx: number, sz: number, sr: number, sg: number, sb: number)
	local Rt, Rg = A.Rt, A.Rg
	local b = d * dz
	local disc = b * b - (d * d - Rt * Rt)
	if disc <= 0 then
		return 0, 0, 0, 1, false
	end
	local sq = sqrt(disc)
	local t1 = -b + sq
	if t1 <= 0 then
		return 0, 0, 0, 1, false
	end
	local t0 = max(-b - sq, 0)
	local hitG = false
	local discG = b * b - (d * d - Rg * Rg)
	if discG > 0 then
		local tg = -b - sqrt(discG)
		if tg > 0 and tg < t1 then
			t1 = tg
			hitG = true
		end
	end
	local HR, HM, XR, XM = A.HR, A.HM, A.XR, A.XM
	local bR, bM, bA = A.bR, A.bM, A.bA
	local eR1, eR2, eR3 = bR[1] + bA[1], bR[2] + bA[2], bR[3] + bA[3]
	local eM1, eM2, eM3 = bM[1] * 1.1, bM[2] * 1.1, bM[3] * 1.1
	local ds = (t1 - t0) / SAMPLES
	local odR, odM = 0, 0
	local sR1, sR2, sR3, sM1, sM2, sM3 = 0, 0, 0, 0, 0, 0
	for i = 0, SAMPLES - 1 do
		local t = t0 + (i + 0.5) * ds
		local px, py, pz = dx * t, dy * t, d + dz * t
		local r = sqrt(px * px + py * py + pz * pz)
		local h = max(r - Rg, 0)
		local dR = exp(-h / HR) * ds
		local dM = exp(-h / HM) * ds
		odR += dR * 0.5
		odM += dM * 0.5
		local mu = (px * sx + pz * sz) / r
		local tauR = odR + HR * chapman(XR * SUN_PATH_X, h / HR, mu)
		local tauM = odM + HM * chapman(XM * SUN_PATH_X, h / HM, mu)
		local T1 = exp(-eR1 * tauR - eM1 * tauM)
		local T2 = exp(-eR2 * tauR - eM2 * tauM)
		local T3 = exp(-eR3 * tauR - eM3 * tauM)
		sR1 += T1 * dR
		sR2 += T2 * dR
		sR3 += T3 * dR
		sM1 += T1 * dM
		sM2 += T2 * dM
		sM3 += T3 * dM
		odR += dR * 0.5
		odM += dM * 0.5
	end
	local cosT = dx * sx + dz * sz
	local phR = PHASE_R_K * (1 + cosT * cosT)
	local g = A.g
	local g2 = g * g
	-- Cornette-Shanks Mie phase
	local phM = (3 / (8 * PI)) * ((1 - g2) * (1 + cosT * cosT)) / ((2 + g2) * max(1 + g2 - 2 * g * cosT, 1e-4) ^ 1.5)
	-- Cheap multiple-scattering floor: a small isotropic share of the single-scattered light
	local ms = 0.025
	local Lr = sr * (bR[1] * (phR + ms) * sR1 + bM[1] * (phM + ms) * sM1)
	local Lg = sg * (bR[2] * (phR + ms) * sR2 + bM[2] * (phM + ms) * sM2)
	local Lb = sb * (bR[3] * (phR + ms) * sR3 + bM[3] * (phM + ms) * sM3)
	local Tv = (exp(-eR1 * odR - eM1 * odM) + exp(-eR2 * odR - eM2 * odM) + exp(-eR3 * odR - eM3 * odM)) / 3
	return Lr, Lg, Lb, Tv, hitG
end

-- Transmittance of direct starlight reaching altitude h with sun zenith cosine mu
local function sunTransmittance(A: any, h: number, mu: number): (number, number, number)
	local tauR = A.HR * chapman(A.XR * SUN_PATH_X, h / A.HR, mu)
	local tauM = A.HM * chapman(A.XM * SUN_PATH_X, h / A.HM, mu)
	local bR, bM, bA = A.bR, A.bM, A.bA
	return exp(-(bR[1] + bA[1]) * tauR - bM[1] * 1.1 * tauM),
		exp(-(bR[2] + bA[2]) * tauR - bM[2] * 1.1 * tauM),
		exp(-(bR[3] + bA[3]) * tauR - bM[3] * 1.1 * tauM)
end

local function tone(L: number, k: number): number
	return 1 - exp(-L * k)
end

-- Dome mesh -----------------------------------------------------------------------------------
-- The dome is split into many small pieces: a cap under the planet, three ring bands of eight
-- azimuth sectors, and a cap overhead. The engine sorts transparent objects by the view depth of
-- their geometry bounds: one camera-enclosing mesh always sorts as nearest and is drawn last,
-- painting the sky over every transparent object (cloud puffs, glass, plumes). A small piece's bounds
-- centre lies close to its own direction, so wherever it is on screen its depth is a good fraction of
-- DOME_RADIUS and transparent things drawn within a few hundred studs sort in front of it.
-- Ring bands (by index; ringAngles places them, inside an atmosphere at the surface):
--   strips 0..2  : bottom cap (< ~40 deg from the nadir)
--   strips 3..17 : band A, below the horizon (ground haze)
--   strips 18..33: band B, horizon to ~30 deg up
--   strips 34..39: band C, ~30 to ~60 deg up
--   strips 40..  : top cap (zenith)
local DOME_BANDS = { 3, 18, 34, 40 }
local DOME_SECTORS = 8

local function domeInitPos(idx: number): Vector3
	if idx == 0 then
		return Vector3.new(0, 0, -1)
	end
	local ri = (idx - 1) // NA
	local j = (idx - 1) % NA
	local th = (ri + 1) / (NR + 1) * PI
	local phi = j / NA * 2 * PI
	return Vector3.new(math.sin(th) * math.cos(phi), math.sin(th) * math.sin(phi), -math.cos(th))
end

local function buildDomePiece(tris: { { number } }): any?
	local ok, em0 = pcall(function()
		return AssetService:CreateEditableMesh({})
	end)
	if not ok or not em0 then
		return nil
	end
	local em: EditableMesh = em0
	local vOf: { [number]: number } = {}
	local cOf: { [number]: number } = {}
	local okB = pcall(function()
		local function get(idx: number): number
			local v = vOf[idx]
			if not v then
				v = em:AddVertex(domeInitPos(idx))
				vOf[idx] = v
				cOf[idx] = em:AddColor(Color3.new(0, 0, 0), 0)
			end
			return v
		end
		for _, t in ipairs(tris) do
			local va, vb, vc = get(t[1]), get(t[2]), get(t[3])
			local f = em:AddTriangle(va, vb, vc)
			em:SetFaceColors(f, { cOf[t[1]], cOf[t[2]], cOf[t[3]] })
		end
	end)
	if not okB then
		pcall(function() em:Destroy() end)
		return nil
	end
	-- Re-bake as a FixedSize mesh: far cheaper against the shared EditableMesh memory budget
	-- (the terrain bakers need it); positions and colours stay editable.
	local okF, fixedRes = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(em), { FixedSize = true })
	end)
	if okF and fixedRes then
		local fx: EditableMesh = fixedRes
		local function key(p: Vector3): string
			return string.format("%.4f,%.4f,%.4f", p.X, p.Y, p.Z)
		end
		local idxByKey = {}
		for idx, vid in pairs(vOf) do
			idxByKey[key(em:GetPosition(vid))] = idx
		end
		local nV, nC = {}, {}
		local vMap = {}
		for _, vid in ipairs(fx:GetVertices()) do
			local idx = idxByKey[key(fx:GetPosition(vid))]
			if idx then
				nV[idx] = vid
				vMap[vid] = idx
			end
		end
		for _, f in ipairs(fx:GetFaces()) do
			local fv = fx:GetFaceVertices(f)
			local fc = fx:GetFaceColors(f)
			for q = 1, 3 do
				local idx = vMap[fv[q]]
				if idx then
					nC[idx] = fc[q]
				end
			end
		end
		local complete = true
		for idx in pairs(vOf) do
			if not nV[idx] or not nC[idx] then
				complete = false
				break
			end
		end
		if complete then
			complete = pcall(function()
				local i0 = next(nV) :: number
				fx:SetColorAlpha(nC[i0], 0)
				fx:SetPosition(nV[i0], fx:GetPosition(nV[i0]))
			end)
		end
		if complete then
			pcall(function() em:Destroy() end)
			em, vOf, cOf = fx, nV, nC
		else
			pcall(function() fx:Destroy() end)
		end
	end
	local okP, part = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(em))
	end)
	if not okP or not part then
		warn("[AtmosphereScatter] CreateMeshPartAsync failed: " .. tostring(part))
		pcall(function() em:Destroy() end)
		return nil
	end
	local mp = part :: MeshPart
	mp.Name = "AtmosphereDome"
	mp.Anchored = true
	mp.CanCollide = false
	mp.CanQuery = false
	mp.CanTouch = false
	mp.CastShadow = false
	mp.Material = Enum.Material.Neon
	mp.Color = Color3.new(1, 1, 1)
	-- Must be clearly above 0: at 0.001 the engine still takes the opaque path (vertex alpha becomes a
	-- cutout), which painted the whole day-side disc solid from orbit.
	mp.Transparency = 0.02
	pcall(function()
		local anyMp: any = mp
		anyMp.DoubleSided = true
	end)
	-- The render scale is fixed at creation (Size / MeshSize); the vertices then move freely on the
	-- unit sphere, so this maps the unit sphere to DOME_RADIUS for the lifetime of the part.
	mp.Size = mp.MeshSize * DOME_RADIUS
	return { EM = em, Part = mp, V = vOf, C = cOf }
end

local function buildDome(): any?
	local function vi(ri: number, j: number): number
		return ri * NA + (j % NA) + 1
	end
	local nBands = #DOME_BANDS - 1
	local groups: { { { number } } } = {}
	for g = 1, 2 + nBands * DOME_SECTORS do
		groups[g] = {}
	end
	local q = NA // DOME_SECTORS
	for j = 0, NA - 1 do
		table.insert(groups[1], { 0, vi(0, j + 1), vi(0, j) })
	end
	for ri = 0, NR - 2 do
		for j = 0, NA - 1 do
			local g
			if ri < DOME_BANDS[1] then
				g = 1
			elseif ri >= DOME_BANDS[#DOME_BANDS] then
				g = 2 + nBands * DOME_SECTORS
			else
				local band = 1
				while ri >= DOME_BANDS[band + 1] do
					band += 1
				end
				local sector = ((j + q // 2) // q) % DOME_SECTORS
				g = 2 + (band - 1) * DOME_SECTORS + sector
			end
			local a, b, c, d = vi(ri, j), vi(ri, j + 1), vi(ri + 1, j + 1), vi(ri + 1, j)
			table.insert(groups[g], { a, b, c })
			table.insert(groups[g], { a, c, d })
		end
	end
	local pieces = {}
	for _, tris in ipairs(groups) do
		local piece = buildDomePiece(tris)
		if not piece then
			for _, p in ipairs(pieces) do
				pcall(function() p.Part:Destroy() end)
				pcall(function() p.EM:Destroy() end)
			end
			return nil
		end
		table.insert(pieces, piece)
	end
	-- logical vertex -> every (mesh, vertex, colour) copy of it
	local copies: { [number]: { any } } = {}
	local parts: { BasePart } = {}
	for _, piece in ipairs(pieces) do
		table.insert(parts, piece.Part)
		for idx, v in pairs(piece.V) do
			local list = copies[idx]
			if not list then
				list = {}
				copies[idx] = list
			end
			table.insert(list, piece.EM)
			table.insert(list, v)
			table.insert(list, piece.C[idx])
		end
	end
	print("[AtmosphereScatter] dome built in " .. #pieces .. " sort-safe pieces")
	return {
		Pieces = pieces,
		Parts = parts,
		Copies = copies,
		BodyId = nil,
		LastD = -1,
		LastCosA = 9,
		LastFlux = -1,
		LastT = 0,
	}
end

local function domeSetVertex(dome: any, idx: number, pos: Vector3?, col: Color3, a: number)
	local list = dome.Copies[idx]
	if not list then
		return
	end
	for k = 1, #list, 3 do
		local em: EditableMesh = list[k]
		if pos then
			em:SetPosition(list[k + 1], pos)
		end
		em:SetColor(list[k + 2], col)
		em:SetColorAlpha(list[k + 2], a)
	end
end

local function placeDome(dome: any, cf: CFrame)
	for _, p in ipairs(dome.Parts) do
		p.CFrame = cf
	end
end

-- Ring angles (from the pole = planet centre direction), concentrated on the ground limb
local function ringAngles(thG: number, thMax: number): { number }
	local out = table.create(NR)
	local span = max(thMax - thG, 1e-4)
	local delta = min(0.0012, thG * 0.02, span * 0.02)
	local aEnd = thG - delta
	for i = 1, NRA do
		local t = i / NRA
		out[i] = aEnd * (1 - (1 - t) ^ 2.2)
	end
	local bStart = thG + delta
	for i = 1, NRB do
		local t = (i - 1) / (NRB - 1)
		out[NRA + i] = bStart + (thMax - bStart) * t ^ 1.8
	end
	return out
end

-- Live weather (WeatherController): an overcast turns the sky a flat grey (darker under rain cloud)
local wxBodyId: string? = nil
local wxOvercast = 0
local wxDark = 0
function M.SetWeather(bodyId: string?, overcast: number, dark: number)
	wxBodyId = bodyId
	wxOvercast = if bodyId then clamp(overcast, 0, 1) else 0
	wxDark = if bodyId then clamp(dark, 0, 1) else 0
end
local function weatherFor(body: any): (number, number)
	if body and body.Id == wxBodyId then
		return wxOvercast, wxDark
	end
	return 0, 0
end
local function overcastGrey(col: Color3, k: number, dark: number, cap: number): Color3
	if k < 0.002 then
		return col
	end
	local lum = col.R * 0.3 + col.G * 0.59 + col.B * 0.11
	-- the sun's glow spreads into an even, dull grey; rain cloud is darker and a little blue
	local g = math.min(lum, cap) * (1 - 0.6 * dark)
	return col:Lerp(Color3.new(g * 0.98, g, g * 1.04), k)
end

local function updateDomeGeometryAndColors(dome: any, body: any, A: any, d: number, cosA: number, sinA: number, flux: number, sunAng: number?)
	local ovK, ovDark = weatherFor(body)
	dome.LastOv = ovK
	local thG = math.asin(clamp(A.Rg / d, 0, 1))
	local thMax = if d > A.Rt then math.asin(clamp(A.Rt / d, 0, 1)) else PI
	local rings = ringAngles(thG, thMax)
	local sr, sg, sb = starSPD()
	local k = EXPOSURE * flux
	local half = NA // 2
	local cosPhi = table.create(half + 1)
	local sinPhi = table.create(half + 1)
	for j = 0, half do
		local phi = j / NA * 2 * PI
		cosPhi[j + 1] = math.cos(phi)
		sinPhi[j + 1] = math.sin(phi)
	end
	local inside = d < A.Rt
	-- brightest sky value of the previous update (one update behind is invisible: the sun moves slowly)
	local relRef = if inside then (dome.MRef or 0) * SKY_REL else 0
	local newRef = 0
	local function shade(Lr: number, Lg: number, Lb: number, Tv: number, hitG: boolean?, hf: number): (Color3, number)
		local kk = if inside then k else k * OUTER_EXPOSURE
		local cr, cg, cb = tone(Lr, kk), tone(Lg, kk), tone(Lb, kk)
		if inside and not hitG then
			-- sky: tone the brightness only and keep the hue, so the bright glow round a low sun stays
			-- gold/orange instead of every channel saturating to pale white
			local lm = max(Lr, Lg, Lb)
			if lm > 0 then
				local t = tone(lm, kk) / lm
				cr, cg, cb = Lr * t, Lg * t, Lb * t
			end
		end
		local m = max(cr, cg, cb)
		-- Over the ground the overlay must be inscatter + T*ground: alpha is the real extinction and
		-- the (Neon-amplified) inscatter is scaled down to sit on top of lit terrain, not replace it.
		if hitG then
			-- Neon is emissive and blooms, so over terrain the haze is a thin veil: alpha follows the
			-- real extinction (softened) and the colour is the inscatter hue, not premultiplied up.
			local a = clamp((1 - Tv) * GROUND_ALPHA, 0, 0.75)
			if a < 0.004 or m <= 0 then
				return Color3.new(0, 0, 0), 0
			end
			-- normalise bright haze only: dim haze (near the terminator) must stay dim, not saturate
			local s = GROUND_GAIN / max(m, 0.25)
			local gc = Color3.new(min(cr * s, 1) ^ COLOR_GAMMA, min(cg * s, 1) ^ COLOR_GAMMA, min(cb * s, 1) ^ COLOR_GAMMA)
			return overcastGrey(gc, ovK * 0.8, ovDark, 1), a
		end
		local gain = NEON_GAIN
		if not inside then
			-- From space: alpha carries the brightness, colour carries the hue
			local ao = clamp(m * OUTER_OPACITY, 0, 0.95) * hf
			if ao < 0.004 then
				return Color3.new(0, 0, 0), 0
			end
			local so = 0.9 / max(m, 0.004)
			return Color3.new(min(cr * so, 1) ^ COLOR_GAMMA, min(cg * so, 1) ^ COLOR_GAMMA, min(cb * so, 1) ^ COLOR_GAMMA), ao
		end
		-- Sky rays: stars wash out when the sky is bright, not when it is optically thick, so opacity
		-- follows sky brightness (contrast), with the real extinction as a floor.
		local a = clamp(max(1 - Tv, m * SKY_OPACITY), 0, 1) * hf
		if a < 0.004 then
			return Color3.new(0, 0, 0), 0
		end
		if m > newRef then
			newRef = m
		end
		local s = gain / max(1 - Tv, m, relRef, 0.004)
		-- vertex colours are linear: encode so the tone-mapped value is what reaches the screen
		local sc = Color3.new(min(cr * s, 1) ^ COLOR_GAMMA, min(cg * s, 1) ^ COLOR_GAMMA, min(cb * s, 1) ^ COLOR_GAMMA)
		if ovK > 0.002 then
			-- overcast: a solid grey ceiling (no stars through it, no blue)
			sc = overcastGrey(sc, ovK, ovDark, 0.62)
			a += (1 - a) * ovK * 0.97
		end
		return sc, a
	end
	for ri = 1, NR do
		local th = rings[ri]
		local st, ct = math.sin(th), math.cos(th)
		for j = 0, half do
			local cp, sp = cosPhi[j + 1], sinPhi[j + 1]
			local dx, dy, dz = st * cp, st * sp, -ct
			local Lr, Lg, Lb, Tv, hitG = integrate(A, d, dx, dy, dz, sinA, cosA, sr, sg, sb)
			-- The dome sits at 1000 studs, in front of distant terrain. Just above the horizon it is
			-- thinned so mountains stay visible; the Atmosphere haze (tinted to the same horizon colour)
			-- fills that band and hazes the mountains themselves (aerial perspective).
			local hf = if inside and not hitG then HORIZON_FLOOR + (1 - HORIZON_FLOOR) * clamp((th - thG) / HORIZON_BAND, 0, 1) else 1
			local col, a = shade(Lr, Lg, Lb, Tv, hitG, hf)
			-- The dome sits in front of the star rig, so open a soft window on the sun's direction: the
			-- star renderer draws the transmitted (dimmed, reddened) disc and aureole behind it.
			if inside and not hitG and sunAng then
				local cosS = clamp(dx * sinA + dz * cosA, -1, 1)
				if cosS > 0.9 then
					local ang = math.acos(cosS)
					-- only as wide as the disc: a wider window showed the dark sky behind as a blue smudge
					local hw = max(sunAng * SUN_WINDOW, 0.012)
					a *= 1 - SUN_WINDOW_DEPTH * math.exp(-(ang / hw) ^ 2)
				end
			end
			-- Night side seen from altitude: Roblox lights the whole globe from one sun direction, so the
			-- overlay supplies the planet's own shadow (smooth terminator) for ground points facing away.
			-- (any altitude: near ground in front of the 1000-stud dome is lit correctly by the local sun;
			-- only distant ground and cloud decks beyond the terminator need the shadow)
			if hitG and d > A.Rg + 30 then
				local b = d * dz
				local disc = b * b - (d * d - A.Rg * A.Rg)
				if disc > 0 then
					local t = -b - math.sqrt(disc)
					local sunCos = ((t * dx) * sinA + (d + t * dz) * cosA) / A.Rg
					local nf = clamp((0.03 - sunCos) / 0.16, 0, 1)
					if nf > 0 then
						nf = nf * nf * (3 - 2 * nf)
						local na = max(a, NIGHT_ALPHA * nf)
						local keep = if na > 0 then a * (1 - nf) / na else 0
						col = Color3.new(col.R * keep, col.G * keep, col.B * keep)
						a = na
					end
				end
			end
			local idx = (ri - 1) * NA + j + 1
			domeSetVertex(dome, idx, Vector3.new(dx, dy, dz), col, a)
			if j > 0 and j < half then
				local idx2 = (ri - 1) * NA + (NA - j) + 1
				domeSetVertex(dome, idx2, Vector3.new(dx, -dy, dz), col, a)
			end
		end
	end
	local Lr, Lg, Lb, Tv, hitP = integrate(A, d, 0, 0, -1, sinA, cosA, sr, sg, sb)
	local pc, pa = shade(Lr, Lg, Lb, Tv, hitP, 1)
	dome.MRef = if inside then newRef else nil
	domeSetVertex(dome, 0, nil, pc, pa)

	-- Horizon backdrop colours (behind distant terrain, see updateBackdrop)
	if inside then
		local band = {}
		for kq = 1, BAND_SEGMENTS do
			local phi = (kq - 0.5) / BAND_SEGMENTS * 2 * PI
			local cp, sp = math.cos(phi), math.sin(phi)
			local pair = {}
			for q, th in ipairs({ thG + BAND_TOP, thG + 0.012 }) do
				local st, ct = math.sin(th), math.cos(th)
				local Lr, Lg, Lb, Tv = integrate(A, d, st * cp, st * sp, -ct, sinA, cosA, sr, sg, sb)
				local cr, cg, cb = tone(Lr, k), tone(Lg, k), tone(Lb, k)
				-- brightness-normalised (the thin air's long horizontal path is optically thick, so
				-- normalising by extinction made the band read as a dark stripe); dim skies stay dim
				local s = NEON_GAIN * 1.35 / max(max(cr, cg, cb), 0.18)
				pair[q] = overcastGrey(Color3.new(min(cr * s, 1) ^ BAND_GAMMA, min(cg * s, 1) ^ BAND_GAMMA, min(cb * s, 1) ^ BAND_GAMMA), ovK, ovDark, 0.62)
			end
			band[kq] = pair
		end
		dome.Band = band
		dome.BandThG = thG
		dome.SunSin, dome.SunCos, dome.SunAng = sinA, cosA, sunAng
	else
		dome.Band = nil
	end

	-- Surface lighting for the body the camera is inside
	if d < A.Rt then
		local h = max(d - A.Rg, 0)
		local tr, tg, tb = sunTransmittance(A, h, cosA)
		local zr, zg, zb = integrate(A, d, 0, 0, 1, sinA, cosA, sr, sg, sb)
		-- horizon looking toward the sun's azimuth, and away from it
		local hr1, hg1, hb1 = integrate(A, d, 1, 0, 0.02, sinA, cosA, sr, sg, sb)
		local hr2, hg2, hb2 = integrate(A, d, -1, 0, 0.02, sinA, cosA, sr, sg, sb)
		surfaceLighting = {
			BodyId = body.Id,
			SunRGB = Color3.new(sr * tr, sg * tg, sb * tb),
			SunTransmittance = (tr + tg + tb) / 3,
			ZenithRGB = Color3.new(tone(zr, k), tone(zg, k), tone(zb, k)),
			HorizonSunRGB = Color3.new(tone(hr1, k), tone(hg1, k), tone(hb1, k)),
			HorizonAntiRGB = Color3.new(tone(hr2, k), tone(hg2, k), tone(hb2, k)),
			SunCosZ = cosA,
			Altitude01 = clamp(h / (A.Rt - A.Rg), 0, 1),
		}
	end
end

local PARK = CFrame.new(0, -1e6, 0)

-- Horizon backdrop: a ring of unlit panels at BAND_RADIUS, i.e. behind the farthest terrain
-- (TERRAIN_MAX 2500) but in front of the starfield. The 1000-stud dome must sit in front of distant
-- terrain, so its bottom band is thinned and this ring shows the horizon sky behind the mountains.
local backdrop: { any } = {}
local function buildBackdrop()
	local folder = Instance.new("Folder")
	folder.Name = "AtmosphereHorizonBackdrop"
	for kq = 1, BAND_SEGMENTS do
		local p = Instance.new("Part")
		p.Name = "Band" .. kq
		p.Anchored = true
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.CastShadow = false
		p.Transparency = 1
		p.Size = Vector3.new(10, 10, 1)
		p.CFrame = PARK
		local g = Instance.new("SurfaceGui")
		g.Face = Enum.NormalId.Front
		g.LightInfluence = 0
		g.Brightness = BAND_BRIGHTNESS -- Neon dome colours read brighter than flat GUI colour
		g.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
		g.CanvasSize = Vector2.new(64, 256)
		g.MaxDistance = 0
		g.AlwaysOnTop = false
		g.Adornee = p
		local f = Instance.new("Frame")
		f.Size = UDim2.fromScale(1, 1)
		f.BorderSizePixel = 0
		f.BackgroundColor3 = Color3.new(1, 1, 1)
		local grad = Instance.new("UIGradient")
		grad.Rotation = 90
		grad.Parent = f
		f.Parent = g
		g.Parent = p
		p.Parent = folder
		backdrop[kq] = { Part = p, Grad = grad, Gui = g }
	end
	-- SurfaceGuis do not draw under the Camera, so this lives in Workspace (client-only instance)
	folder.Parent = workspace
end

local backdropShown = false
local backdropLastCam = Vector3.new(0, -1e6, 0)
local backdropLastKey: CFrame? = nil
local backdropLastThG: number? = nil
local backdropLastBand: any = nil
local function updateBackdrop(dome: any?, camPos: Vector3, xAxis: Vector3?, yAxis: Vector3?, up: Vector3?)
	if #backdrop == 0 then
		return
	end
	if not dome or not dome.Band or not xAxis then
		if backdropShown then
			local parts, cfs = table.create(#backdrop), table.create(#backdrop)
			for i, b in ipairs(backdrop) do
				parts[i] = b.Part
				cfs[i] = PARK
			end
			workspace:BulkMoveTo(parts, cfs, Enum.BulkMoveMode.FireCFrameChanged)
			backdropShown = false
			backdropLastKey = nil
		end
		return
	end
	-- SurfaceGui visibility is evaluated where the part was when it was enabled, so re-enable after
	-- showing and after camera jumps (teleports, frame changes)
	local refresh = not backdropShown or (backdropLastCam - camPos).Magnitude > 150
	backdropLastCam = camPos
	backdropShown = true
	local frame = CFrame.fromMatrix(Vector3.zero, xAxis :: Vector3, yAxis :: Vector3, up :: Vector3)
	local thG = dome.BandThG
	-- nothing moved and no new colours: the 64 panels are already where they belong
	local key = CFrame.new(camPos) * frame
	local lk = backdropLastKey
	if not refresh and lk and backdropLastThG == thG and backdropLastBand == dome.Band
		and (lk.Position - camPos).Magnitude < 1e-3
		and lk.ZVector:Dot(frame.ZVector) > 1 - 1e-9 and lk.XVector:Dot(frame.XVector) > 1 - 1e-9 then
		return
	end
	backdropLastKey = key
	backdropLastThG = thG
	backdropLastBand = dome.Band
	-- Near the ground the ring reaches a little under the horizon to fill gaps beneath far mountains.
	-- From higher up the visible sea and land run right out to the horizon, so the ring starts at the
	-- horizon there (it used to cover the far sea in a flat pale stripe seen from the air).
	local dip = PI * 0.5 - thG
	local below = 0.04 * math.clamp(1 - (dip - 0.06) / 0.06, 0, 1)
	local th0, th1 = thG - below, thG + BAND_TOP
	local thc = (th0 + th1) * 0.5
	local height = BAND_RADIUS * (th1 - th0) * 1.02
	local width = 2 * BAND_RADIUS * math.tan(PI / BAND_SEGMENTS) * 1.04
	local st, ct = math.sin(thc), math.cos(thc)
	local topFrac = BAND_TOP / (th1 - th0)
	local moveParts, moveCFs = table.create(#backdrop), table.create(#backdrop)
	for kq, b in ipairs(backdrop) do
		local phi = (kq - 0.5) / BAND_SEGMENTS * 2 * PI
		local dirW = frame:VectorToWorldSpace(Vector3.new(st * math.cos(phi), st * math.sin(phi), -ct))
		local pos = camPos + dirW * BAND_RADIUS
		local panelUp = (up :: Vector3) - dirW * dirW:Dot(up :: Vector3)
		local newSize = Vector3.new(width, height, 1)
		local resized = math.abs(b.Part.Size.Y - height) > height * 0.02
		if b.LastSize ~= newSize then
			b.LastSize = newSize
			b.Part.Size = newSize
		end
		if refresh or resized then
			-- SurfaceGuis do not re-layout after their part moves in from PARK or is resized; re-enable
			b.Gui.Enabled = false
			local gui = b.Gui
			task.delay(0.1, function()
				gui.Enabled = true
			end)
		end
		moveParts[kq] = b.Part
		moveCFs[kq] = CFrame.lookAt(pos, camPos, panelUp.Unit)
		local pair = dome.Band[kq]
		if pair and b.Last ~= pair then
			b.Last = pair
			b.Grad.Color = ColorSequence.new({
				ColorSequenceKeypoint.new(0, pair[1]),
				ColorSequenceKeypoint.new(topFrac, pair[2]),
				ColorSequenceKeypoint.new(1, pair[2]),
			})
		end
	end
	workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
end

local function step()
	if not planetRegistry then
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local star = planetRegistry.Star
	local starCenter: Vector3 = (star and typeof(star.Center) == "Vector3" and star.Center) or Vector3.zero

	-- pick the atmospheric bodies with the largest apparent size
	local cands = {}
	if enabled then
		for _, body in pairs(planetRegistry.Bodies or {}) do
			if type(body) == "table" and typeof(body.Center) == "Vector3" then
				local Rt = body.OuterAtmosphere or 0
				if Rt > (body.Radius or 0) and body.AtmosphereParams and body.AtmosphereParams.HasAtmosphere and not body.IsStation then
					local d = (body.Center - camPos).Magnitude
					local s = Rt / math.max(d, 1)
					if s > MIN_ANGULAR and d > (body.Radius or 0) then
						table.insert(cands, { Body = body, S = s, D = d })
					end
				end
			end
		end
		table.sort(cands, function(a, b)
			return a.S > b.S
		end)
		-- Domes draw at 1000 studs, in front of everything: drop a body that sits behind the disc of a
		-- nearer one, or its atmosphere ring would be painted over the nearer planet.
		local near = cands[1]
		if near then
			local nDir = (near.Body.Center - camPos).Unit
			local nAng = math.asin(clamp((near.Body.Radius or 0) / near.D, 0, 1))
			for i = #cands, 2, -1 do
				local c = cands[i]
				if c.D > near.D then
					local ang = math.acos(clamp(nDir:Dot((c.Body.Center - camPos).Unit), -1, 1))
					if ang < nAng + math.asin(clamp(c.Body.OuterAtmosphere / c.D, 0, 1)) then
						table.remove(cands, i)
					end
				end
			end
		end
	end

	local now = os.clock()
	local insideAny = false
	local bdDome, bdX, bdY, bdUp = nil, nil, nil, nil
	local didHeavy = false
	for i = 1, MAX_DOMES do
		local c = cands[i]
		local dome = domes[i]
		if dome then
			if not c then
				if dome.Parts[1].CFrame ~= PARK then
					placeDome(dome, PARK)
				end
				dome.BodyId = nil
			else
				local body = c.Body
				local A = atmoParamsFor(body)
				if A then
					local center: Vector3 = body.Center
					local toC = center - camPos
					local d = toC.Magnitude
					local up = -toC / d
					local sDir = starCenter - center
					sDir = if sDir.Magnitude > 1 then sDir.Unit else Vector3.xAxis
					local cosA = clamp(sDir:Dot(up), -1, 1)
					local perp = sDir - up * cosA
					local xAxis: Vector3
					if perp.Magnitude > 1e-5 then
						xAxis = perp.Unit
					else
						local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
						xAxis = ref:Cross(up).Unit
					end
					local sinA = math.sqrt(math.max(1 - cosA * cosA, 0))
					local yAxis = up:Cross(xAxis)
					local starDist = (starCenter - center).Magnitude
					local flux = math.sqrt(clamp((1500000 / math.max(starDist, 1)) ^ 2, 0.12, 4))
					local eclipse = 1
					local sr = M.StarRenderer
					if sr and sr.GetEclipseFactor and d < A.Rt * 1.2 then
						eclipse = clamp(sr.GetEclipseFactor(), 0.05, 1)
					end
					flux *= eclipse
					local need = dome.BodyId ~= body.Id
						or math.abs(d - dome.LastD) > d * 0.0025 + 0.5
						or math.abs(cosA - dome.LastCosA) > 0.0015
						or math.abs(flux - dome.LastFlux) > 0.01
						or math.abs((weatherFor(body)) - (dome.LastOv or 0)) > 0.02
					if need and (not didHeavy or dome.BodyId ~= body.Id) and (now - dome.LastT) > 0.04 then
						local sunAng = if star and star.RadiusStuds
							then math.asin(clamp(star.RadiusStuds / math.max((starCenter - camPos).Magnitude, 1), 0, 0.9))
							else nil
						updateDomeGeometryAndColors(dome, body, A, d, cosA, sinA, flux, sunAng)
						dome.BodyId = body.Id
						dome.LastD = d
						dome.LastCosA = cosA
						dome.LastFlux = flux
						dome.LastT = now
						didHeavy = true
					end
					if d < A.Rt then
						insideAny = true
						bdDome, bdX, bdY, bdUp = dome, xAxis, yAxis, up
					end
					placeDome(dome, CFrame.fromMatrix(camPos, xAxis, yAxis, up))
				else
					placeDome(dome, PARK)
				end
			end
		end
	end
	updateBackdrop(bdDome, camPos, bdX, bdY, bdUp)
	if not insideAny then
		surfaceLighting = nil
	end
end

-- Lighting at the camera for the atmosphere it is inside (nil in space)
function M.GetSurfaceLighting(): any?
	return surfaceLighting
end

-- Direct-starlight transmittance from a world position through a body's atmosphere (1 = clear)
function M.GetSunTransmittanceAt(body: any, worldPos: Vector3, toStar: Vector3): (number, number, number)
	local A = atmoParamsFor(body)
	if not A then
		return 1, 1, 1
	end
	local rel = worldPos - body.Center
	local r = rel.Magnitude
	if r > A.Rt then
		-- outside: ray may still graze the atmosphere; approximate with the tangent-point altitude
		local along = -rel:Dot(toStar)
		if along <= 0 then
			return 1, 1, 1
		end
		local pClose = rel + toStar * along
		local hc = pClose.Magnitude - A.Rg
		if hc < 0 then
			return 0, 0, 0
		end
		local tr, tg, tb = sunTransmittance(A, hc, 0)
		local tr2, tg2, tb2 = sunTransmittance(A, hc, 0)
		return tr * tr2, tg * tg2, tb * tb2
	end
	return sunTransmittance(A, max(r - A.Rg, 0), rel:Dot(toStar) / max(r, 1))
end

-- debug hooks (used by tests to evaluate the integral directly)
M._integrate = function(...) return integrate(...) end
M._atmo = function(b: any) return atmoParamsFor(b) end

function M.SetEnabled(on: boolean)
	enabled = on
end

function M.IsEnabled(): boolean
	return enabled
end

-- Builds the dome meshes (once). Without a dome the sky is the black starfield, so this runs as
-- early as possible (ClientMain calls Prebuild before the tree models and terrain renderers take the
-- shared EditableMesh memory budget) and keeps retrying, more slowly, for as long as it takes.
local domesStarted = false
local function ensureDomes()
	if domesStarted then
		return
	end
	domesStarted = true
	task.spawn(function()
		local tries = 0
		while #domes < MAX_DOMES do
			local dome = buildDome()
			if dome then
				placeDome(dome, PARK)
				for _, p in ipairs(dome.Parts) do
					p.Parent = workspace.CurrentCamera
				end
				table.insert(domes, dome)
			else
				tries += 1
				if tries == 1 or tries % 10 == 0 then
					warn("[AtmosphereScatter] sky dome waiting for mesh memory (try " .. tries .. ")")
				end
				task.wait(math.min(1 + tries * 0.5, 6))
			end
		end
	end)
end

function M.Prebuild()
	ensureDomes()
end

function M.Init(deps: any)
	planetRegistry = deps.PlanetRegistry
	M.StarRenderer = deps.StarRenderer
	buildBackdrop()
	ensureDomes()
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("AtmosphereScatterStep", Enum.RenderPriority.Camera.Value + 5, function()
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local ok, err = pcall(step)
		if not ok then
			warn("[AtmosphereScatter] " .. tostring(err))
		end
	end)
end

return M

