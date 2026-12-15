--!strict
-- RingPhysics.luau
-- Radial structure of a planet's rings from physics, shared by the ring texture (far) and the
-- ring particle field (close up):
--   * gaps and ring edges at the moons' inner Lindblad (mean-motion) resonances p:q, at
--     a = a_moon * (q/p)^(2/3); width grows with the moon's mass (mu^(1/3)) and the resonance's
--     strength (low-order 2:1, 3:2 clear gaps; weaker ones raise density-wave ringlets)
--   * narrow gaps swept by small embedded moonlets (about 5 Hill radii wide)
--   * optical depth: thin dusty inner ring, dense middle ring ending at the strongest gap,
--     medium outer ring thinning toward its edge, plus fine irregular ringlets
--   * particles follow the observed n(s) ~ s^-3 size law; bigger, more massive ring systems hold
--     bigger boulders, rocky/dusty rings are darker, thinner and finer

local RingPhysics = {}

local N = 1024 -- radial samples

-- {p, q, strength}
local RES = {
	{ 2, 1, 1.0 },
	{ 3, 2, 0.65 },
	{ 4, 3, 0.45 },
	{ 3, 1, 0.4 },
	{ 5, 4, 0.32 },
	{ 5, 3, 0.26 },
	{ 6, 5, 0.24 },
	{ 7, 6, 0.18 },
}
local GAP_THRESHOLD = 0.012 -- strength * mu^(1/3) above this clears a gap

export type Gap = { R: number, W: number, Label: string }
export type Profile = {
	Inner: number,
	Outer: number,
	Tau: { number },
	Gaps: { Gap },
	Waves: { { R: number, A: number } },
	Icy: boolean,
	SMin: number,
	SMax: number,
	HalfThick: number,
	ColA: Color3,
	ColB: Color3,
	Key: string,
}

local cache: { [string]: Profile } = {}

local function smoothstep(a: number, b: number, x: number): number
	local t = math.clamp((x - a) / (b - a), 0, 1)
	return t * t * (3 - 2 * t)
end

local function hash(a: number, b: number): number
	local h = math.sin(a * 127.1 + b * 311.7) * 43758.5453
	return h - math.floor(h)
end

function RingPhysics.Get(body: any, bodies: { [string]: any }?): Profile?
	if not body or not body.HasRings then
		return nil
	end
	local inner: number = body.RingInnerRadius or (body.Radius * 1.35)
	local outer: number = body.RingOuterRadius or (body.Radius * 2.45)
	if outer <= inner + 20 then
		return nil
	end
	local key = string.format("%s:%d:%d:%d", tostring(body.Id), inner, outer, body.Seed or 0)
	if cache[key] then
		return cache[key]
	end
	local seed = (body.Seed or 77) * 0.137
	local M = math.max(body.MassEarth or 100, 1e-3)
	local icy = not (body.Giant and body.Giant.RingKind and body.Giant.RingKind ~= "Ice")
	local span = outer - inner

	-- 1. Resonances of every moon of this planet
	local gaps: { Gap } = {}
	local waves: { { R: number, A: number } } = {}
	if bodies and type(body.MoonIds) == "table" then
		for _, mid in ipairs(body.MoonIds) do
			local m = bodies[mid]
			local orbit = m and m.Orbit
			local a = orbit and orbit.SemiMajorAxis
			if type(a) == "number" and not m.IsStation then
				local mu = math.max(m.MassEarth or 0.001, 1e-6) / M
				local mu3 = mu ^ (1 / 3)
				-- a steeply inclined (captured, Triton-like) orbit drives the rings far more weakly
				local incl = math.abs(orbit.Inclination or 0)
				local tilt = math.clamp(math.cos(incl) ^ 6, 0.15, 1)
				for _, rs in ipairs(RES) do
					local ar = a * (rs[2] / rs[1]) ^ (2 / 3)
					local s = rs[3] * mu3 * tilt
					if ar > inner - span * 0.05 and ar < outer + span * 0.05 then
						if s > GAP_THRESHOLD then
							local w = ar * math.clamp(s * 0.55, 0.003, 0.04)
							table.insert(gaps, { R = ar, W = w, Label = string.format("%s %d:%d", tostring(m.Name or mid), rs[1], rs[2]) })
						else
							table.insert(waves, { R = ar, A = math.clamp(s / GAP_THRESHOLD, 0.15, 1) })
						end
					end
				end
			end
		end
	end
	-- 2. Small moonlets embedded in the outer ring sweep narrow gaps (Encke/Keeler-like)
	local nMoonlets = if span > 20000 then 2 elseif span > 6000 then 1 else 0
	for i = 1, nMoonlets do
		local x = 0.72 + hash(seed, i) * 0.22
		local r = inner + span * x
		local muL = 10 ^ (-9 + hash(seed + 3, i) * 1.3)
		local hill = r * (muL / 3) ^ (1 / 3)
		table.insert(gaps, { R = r, W = math.max(hill * 5, 40), Label = "moonlet" })
	end

	-- the dense middle ring ends at the strongest gap in the middle of the system (B ring / Cassini)
	local bEnd = 0.55
	do
		local best = 0
		for _, g in ipairs(gaps) do
			local x = (g.R - inner) / span
			if x > 0.3 and x < 0.78 and g.W > best then
				best, bEnd = g.W, x
			end
		end
	end
	local cEnd = math.min(0.18, bEnd * 0.4)

	-- 3. Optical depth
	local tau: { number } = table.create(N, 0)
	for i = 1, N do
		local x = (i - 0.5) / N
		local r = inner + span * x
		local fine = math.noise(x * 180 + seed, 1.3, 0.7) * 0.5 + math.noise(x * 520 + seed * 2, 4.1, 0.2) * 0.3
		local t
		if x < cEnd then
			-- thin, dusty inner ring with plateaus
			t = 0.08 + 0.06 * smoothstep(0.3, 0.6, math.noise(x * 60 + seed, 7.7, 0.1) + 0.5)
		elseif x < bEnd then
			-- dense middle ring with irregular ringlets (viscous overstability)
			t = 1.4 + 0.9 * fine + 0.4 * smoothstep(cEnd, cEnd + 0.08, x)
			t *= smoothstep(cEnd - 0.005, cEnd + 0.03, x) * 0.9 + 0.1
		else
			-- outer ring, thinning toward its edge
			t = 0.65 - 0.25 * (x - bEnd) / math.max(1 - bEnd, 0.05) + 0.12 * fine
		end
		-- density waves just outside weak resonances
		for _, wv in ipairs(waves) do
			local d = r - wv.R
			if d > 0 and d < span * 0.03 then
				local L = span * 0.03
				local ph = (d / L) ^ 0.5 * 18
				t *= 1 + 0.5 * wv.A * math.sin(ph) * (1 - d / L)
			end
		end
		-- gaps (soft edges; a gap can hold a faint dusty ringlet in its middle)
		for _, g in ipairs(gaps) do
			local d = math.abs(r - g.R)
			if d < g.W then
				local clear = 1 - smoothstep(g.W * 0.7, g.W, d)
				local ringlet = if g.W > span * 0.01 then math.exp(-((d / (g.W * 0.06)) ^ 2)) * 0.3 else 0
				t *= (1 - clear * 0.97) + ringlet
			end
		end
		-- sharp outer edge, softer inner edge
		t *= smoothstep(0, 0.02, x) * (1 - smoothstep(0.985, 1, x))
		if not icy then
			t *= 0.3 -- rocky/dusty rings are faint
		end
		tau[i] = math.max(t, 0)
	end

	-- 4. Particles: bigger ring systems hold bigger boulders
	local ringScale = math.clamp(span / 30000, 0.3, 2.2)
	local smax = if icy then 6 + 8 * ringScale else 2.5 + 2.5 * ringScale
	local smin = if icy then 0.35 else 0.25
	local colA: Color3 = body.RingColorA or Color3.fromRGB(214, 198, 172)
	local colB: Color3 = body.RingColorB or Color3.fromRGB(140, 126, 110)
	local p: Profile = {
		Inner = inner,
		Outer = outer,
		Tau = tau,
		Gaps = gaps,
		Waves = waves,
		Icy = icy,
		SMin = smin,
		SMax = smax,
		HalfThick = 5 + 9 * ringScale,
		ColA = colA,
		ColB = colB,
		Key = key,
	}
	cache[key] = p
	return p
end

function RingPhysics.TauAt(p: Profile, r: number): number
	local x = (r - p.Inner) / (p.Outer - p.Inner)
	if x <= 0 or x >= 1 then
		return 0
	end
	local f = x * N + 0.5
	local i = math.clamp(math.floor(f), 1, N)
	local j = math.min(i + 1, N)
	local t = f - i
	return p.Tau[i] * (1 - t) + p.Tau[j] * t
end

-- Colour of the ring material at radius r: dense regions are cleaner, brighter ice; thin regions
-- carry more dark dust and silicate
function RingPhysics.TintAt(p: Profile, r: number): Color3
	local tau = RingPhysics.TauAt(p, r)
	local k = math.clamp(tau / 1.6, 0, 1)
	return p.ColB:Lerp(p.ColA, k)
end

-- Particle size from n(s) ~ s^-3 between SMin and SMax (u uniform in 0..1)
function RingPhysics.SampleSize(p: Profile, u: number): number
	local k = (p.SMin / p.SMax) ^ 2
	return p.SMin / math.sqrt(1 - u * (1 - k))
end

return RingPhysics
