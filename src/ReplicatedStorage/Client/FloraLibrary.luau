--!native
-- FloraLibrary (v2, decoration revamp 2026-12-09)
-- Procedural, vertex-coloured 3D models for planet surfaces, built at start-up and cloned by the
-- terrain streamer:
--   green worlds : Norway spruce, Scots pine, oak, birch, shrubs, dead snags, fallen logs
--   every world  : rocks in 4 shapes (boulder, slab, standing stone, layered) + mossy rocks
--   desert       : layered sandstone hoodoos      volcanic : basalt column clusters, vent cones
--   ice          : ice crystal clusters           hazy     : layered mud-rock spires
-- Lower-detail copies (LOD) are made FROM each full model, so a switch keeps the outline, size and
-- colours: broadleaf crowns are k-means clustered into a few lumps (each with its cluster's colours),
-- conifer crowns are measured in height slices and redrawn as jagged cones, rocks are rebuilt from the
-- same random cuts with fewer facets. Every LOD belongs to one variant, so the streamer can draw the
-- same tree near and far (Place / PlaceLod with the same Variant roll).
-- Real-world sizes (1 stud = 0.28 m): spruce and pine 14-19 m, oak and birch 10-13 m.

local AssetService = game:GetService("AssetService")

local FloraLibrary = {}
FloraLibrary.Ready = false
FloraLibrary.LodReady = false

local noise = math.noise
local sin, cos, pi, clamp, abs, floor, max, min, sqrt =
	math.sin, math.cos, math.pi, math.clamp, math.abs, math.floor, math.max, math.min, math.sqrt
local V3 = Vector3.new
local UP = Vector3.yAxis
local C3 = Color3.fromRGB

local FLIP = false
FloraLibrary.ORIGIN_KEPT = true

local templates: { [string]: { any } } = {}
local groupsBuilt: { [string]: boolean } = {}
local groupsBusy: { [string]: boolean } = {}
local started = false

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

-- Geometry builder -----------------------------------------------------------------------------

local function newB()
	return { P = {}, N = {}, C = {}, T = {} }
end

local function addV(b, p: Vector3, n: Vector3, c: Color3): number
	local i = #b.P + 1
	b.P[i] = p
	b.N[i] = n
	b.C[i] = c
	return i
end

-- triangles are wound so their face normal agrees with the vertex normals
local function addT(b, i: number, j: number, k: number)
	local P, N = b.P, b.N
	local fn = (P[j] - P[i]):Cross(P[k] - P[i])
	local nn = N[i] + N[j] + N[k]
	if (fn:Dot(nn) < 0) ~= FLIP then
		j, k = k, j
	end
	local T = b.T
	T[#T + 1] = i
	T[#T + 1] = j
	T[#T + 1] = k
end

local function quad(b, a: number, bb: number, c: number, d: number)
	addT(b, a, bb, c)
	addT(b, a, c, d)
end

local function shade(c: Color3, f: number): Color3
	return Color3.new(min(c.R * f, 1), min(c.G * f, 1), min(c.B * f, 1))
end

-- flat-shaded triangle (own vertices, face normal pointing away from `outside`)
local function flatTri(b, p1: Vector3, p2: Vector3, p3: Vector3, col: Color3, outside: Vector3)
	local fn = (p2 - p1):Cross(p3 - p1)
	if fn.Magnitude < 1e-7 then
		return
	end
	fn = fn.Unit
	if fn:Dot((p1 + p2 + p3) / 3 - outside) < 0 then
		fn = -fn
	end
	local i1 = addV(b, p1, fn, col)
	local i2 = addV(b, p2, fn, col)
	local i3 = addV(b, p3, fn, col)
	addT(b, i1, i2, i3)
end

-- Tube along a path (trunks, limbs, logs) with parallel-transported rings
local function tube(b, pts: { Vector3 }, rad: { number }, sides: number, colFn: (number, number, Vector3) -> Color3, tipCap: boolean, baseCap: boolean?)
	local n = #pts
	local rings = table.create(n)
	local prevRight: Vector3? = nil
	local firstDir, lastDir = UP, UP
	for i = 1, n do
		local dir
		if i == 1 then
			dir = pts[2] - pts[1]
		elseif i == n then
			dir = pts[n] - pts[n - 1]
		else
			dir = pts[i + 1] - pts[i - 1]
		end
		dir = dir.Unit
		if i == 1 then
			firstDir = dir
		end
		lastDir = dir
		local right: Vector3? = nil
		if prevRight then
			local r = prevRight - dir * prevRight:Dot(dir)
			if r.Magnitude > 1e-3 then
				right = r.Unit
			end
		end
		if not right then
			local ref = if abs(dir.Y) < 0.95 then UP else Vector3.xAxis
			right = ref:Cross(dir).Unit
		end
		local rr = right :: Vector3
		prevRight = rr
		local fwd = dir:Cross(rr)
		local ring = table.create(sides)
		local t = (i - 1) / (n - 1)
		for s = 0, sides - 1 do
			local a = s / sides * 2 * pi
			local nrm = rr * cos(a) + fwd * sin(a)
			local p = pts[i] + nrm * rad[i]
			ring[s + 1] = addV(b, p, nrm, colFn(t, a, p))
		end
		rings[i] = ring
	end
	for i = 1, n - 1 do
		local r0, r1 = rings[i], rings[i + 1]
		for s = 1, sides do
			local s2 = s % sides + 1
			quad(b, r0[s], r0[s2], r1[s2], r1[s])
		end
	end
	if tipCap then
		local tip = addV(b, pts[n] + lastDir * rad[n] * 0.8, lastDir, colFn(1, 0, pts[n]))
		local r1 = rings[n]
		for s = 1, sides do
			addT(b, r1[s], r1[s % sides + 1], tip)
		end
	end
	if baseCap then
		local c0 = addV(b, pts[1] - firstDir * rad[1] * 0.25, -firstDir, colFn(0, 0, pts[1]))
		local r0 = rings[1]
		for s = 1, sides do
			addT(b, r0[s], r0[s % sides + 1], c0)
		end
	end
	return rings
end

-- Wandering path: starts along dir, bends toward the light (upPull) with random wiggle
local function growPath(start: Vector3, dir: Vector3, len: number, segs: number, upPull: number, wiggle: number, rng: Random): { Vector3 }
	local pts = { start }
	local p, d = start, dir.Unit
	local stepL = len / segs
	for _ = 1, segs do
		local rv = V3(rng:NextNumber() - 0.5, rng:NextNumber() - 0.5, rng:NextNumber() - 0.5)
		d = (d + UP * upPull + rv * wiggle).Unit
		p += d * stepL
		pts[#pts + 1] = p
	end
	return pts
end

local function taper(n: number, r0: number, r1: number): { number }
	local r = table.create(n)
	for i = 1, n do
		local t = (i - 1) / math.max(n - 1, 1)
		r[i] = r0 + (r1 - r0) * t
	end
	return r
end

local function pathAt(pts: { Vector3 }, f: number): Vector3
	local x = clamp(f, 0, 1) * (#pts - 1) + 1
	local i = math.min(floor(x), #pts - 1)
	return pts[i]:Lerp(pts[i + 1], x - i)
end

-- Bark: vertical furrows (stretched noise), darker toward the root
local function barkFn(light: Color3, dark: Color3, seed: number)
	return function(t: number, _a: number, p: Vector3): Color3
		local n = noise(p.X * 1.3 + seed, p.Y * 0.22, p.Z * 1.3 - seed)
		local n2 = noise(p.X * 0.4, p.Y * 0.9 + seed, p.Z * 0.4)
		return dark:Lerp(light, clamp(0.5 + n * 1.1 + n2 * 0.3 + t * 0.15, 0, 1))
	end
end

-- Leaf clump. Normals lean away from the crown centre so a whole crown shades as one soft volume;
-- colour goes dark in the crown core and underneath, bright on the outer, upper surface. `rough`
-- adds tufts (high-frequency bumps) so the outline is broken up instead of a smooth ball.
local function clump(b, c: Vector3, rx: number, ry: number, rz: number, crownC: Vector3, crownR: number, dark: Color3, light: Color3, rng: Random, rings: number?, segs: number?, rough: number?)
	local nr = rings or 6
	local ns = segs or 9
	local ro = rough or 1
	local so = rng:NextNumber() * 100
	local grid = {}
	local floorY = c.Y - ry * 0.5
	for i = 0, nr do
		local th = i / nr * pi
		local row = {}
		for s = 0, ns - 1 do
			if (i == 0 or i == nr) and s > 0 then
				row[s] = row[0]
				continue
			end
			local ph = s / ns * 2 * pi + (if i % 2 == 1 then pi / ns else 0)
			local d = V3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph))
			local lump = 1 + ro * (0.3 * noise(d.X * 1.6 + so, d.Y * 1.6, d.Z * 1.6 - so) + 0.16 * noise(d.X * 3.7 - so, d.Y * 3.7 + so, d.Z * 3.7) + 0.2 * noise(d.X * 7.9 + so, d.Y * 7.9 - so, d.Z * 7.9))
			local p = c + V3(d.X * rx, d.Y * ry, d.Z * rz) * lump
			if p.Y < floorY then
				p = V3(p.X, floorY - (floorY - p.Y) * 0.35, p.Z)
			end
			local out = p - crownC
			local outU = if out.Magnitude > 1e-3 then out.Unit else d
			local nrm = (outU * 0.55 + d * 0.45).Unit
			local depth = clamp(out.Magnitude / crownR, 0, 1.2)
			local lit = clamp(0.08 + 0.5 * depth + 0.32 * d.Y + 0.15 * noise(p.X * 0.45, p.Y * 0.45 + so, p.Z * 0.45) + 0.12 * (lump - 1), 0, 1)
			row[s] = addV(b, p, nrm, dark:Lerp(light, lit))
		end
		grid[i] = row
	end
	for i = 0, nr - 1 do
		local r0, r1 = grid[i], grid[i + 1]
		for s = 0, ns - 1 do
			local s2 = (s + 1) % ns
			if i == 0 then
				addT(b, r0[0], r1[s], r1[s2])
			elseif i == nr - 1 then
				addT(b, r0[s], r0[s2], r1[0])
			else
				quad(b, r0[s], r0[s2], r1[s2], r1[s])
			end
		end
	end
end

-- Leaf mass with smaller tufted masses budding off its surface: breaks up the round silhouette the
-- way separate branch sprays do on a real crown
local function leafMass(b, c: Vector3, rx: number, ry: number, rz: number, crownC: Vector3, crownR: number, dark: Color3, light: Color3, rng: Random)
	clump(b, c, rx, ry, rz, crownC, crownR, dark, light, rng, 4, 7, 1.1)
	local nb = 2 + rng:NextInteger(0, 1)
	for _ = 1, nb do
		local ang = rng:NextNumber() * 2 * pi
		local el = (rng:NextNumber() - 0.2) * 1.3
		local d = V3(cos(ang) * cos(el), sin(el), sin(ang) * cos(el))
		local s = 0.32 + rng:NextNumber() * 0.18
		local p = c + V3(d.X * rx, d.Y * ry, d.Z * rz) * 0.9
		clump(b, p, rx * s, ry * s * 0.85, rz * s, crownC, crownR, dark, light, rng, 3, 5, 1.3)
	end
end

-- Hanging strip (birch twig curtains): a narrow ribbon that falls from `top`, drawn on both sides
local function curtain(b, top: Vector3, len: number, width: number, outward: Vector3, cTop: Color3, cBot: Color3)
	local side = UP:Cross(outward)
	if side.Magnitude < 1e-3 then
		side = Vector3.xAxis
	end
	side = side.Unit
	local nrm = outward.Unit
	local segs = 3
	local front, back = {}, {}
	for k = 0, segs do
		local t = k / segs
		local p = top + outward * (len * 0.18 * sin(t * 1.4)) - UP * len * t
		local w = width * (1 - 0.55 * t)
		local col = cTop:Lerp(cBot, t)
		front[k] = { addV(b, p - side * w, nrm, col), addV(b, p + side * w, nrm, col) }
		back[k] = { addV(b, p - side * w, -nrm, shade(col, 0.8)), addV(b, p + side * w, -nrm, shade(col, 0.8)) }
	end
	for k = 0, segs - 1 do
		quad(b, front[k][1], front[k][2], front[k + 1][2], front[k + 1][1])
		quad(b, back[k][1], back[k][2], back[k + 1][2], back[k + 1][1])
	end
end

-- Small splinter spikes around a broken end (snags, logs)
local function splinters(b, centre: Vector3, axis: Vector3, r: number, count: number, len: number, col: Color3, rng: Random)
	local ref = if abs(axis.Y) < 0.9 then UP else Vector3.xAxis
	local u = ref:Cross(axis).Unit
	local v = axis:Cross(u)
	for k = 1, count do
		local a = k / count * 2 * pi + rng:NextNumber() * 0.6
		local base = centre + (u * cos(a) + v * sin(a)) * r * (0.55 + rng:NextNumber() * 0.35)
		local tipP = base + axis * len * (0.4 + rng:NextNumber() * 0.8) + (u * cos(a) + v * sin(a)) * r * 0.15
		tube(b, { base, tipP }, { r * 0.22, r * 0.03 }, 3, function()
			return col
		end, false)
	end
end

-- Species --------------------------------------------------------------------------------------

-- One spruce branch: a ridged needle spray that leaves the trunk, droops and turns its tip up again.
-- The top is a shallow roof (centre ridge, edges hanging), the underside is dark.
local function spruceBranch(b, y: number, ang: number, R: number, droop: number, dark: Color3, light: Color3, rng: Random)
	local h = V3(cos(ang), 0, sin(ang))
	local side = V3(-h.Z, 0, h.X)
	local rise = R * (0.12 + rng:NextNumber() * 0.12)
	local NSEG = 2
	local rows = {}
	for k = 0, NSEG do
		local t = k / NSEG
		local r = R * (0.08 + 0.92 * t)
		local yy = y + rise * t - droop * t * t + droop * 0.45 * t ^ 4
		local p = V3(h.X * r, yy, h.Z * r)
		local w = R * (0.3 - 0.2 * t) + 0.45
		local hang = w * (0.5 + 0.2 * t)
		local lit = 0.2 + 0.75 * t
		local cTop = dark:Lerp(light, lit)
		local cEdge = dark:Lerp(light, lit * 0.7)
		local cBot = shade(dark:Lerp(light, 0.2 + 0.15 * t), 0.85)
		local nUp = (UP * 0.85 + h * 0.35).Unit
		rows[k] = {
			c = addV(b, p + UP * w * 0.16, nUp, cTop),
			l = addV(b, p + side * w - UP * hang, (side * 0.6 + UP * 0.6).Unit, cEdge),
			r = addV(b, p - side * w - UP * hang, (-side * 0.6 + UP * 0.6).Unit, cEdge),
			bc = addV(b, p - UP * w * 0.14, -UP, cBot),
			bl = addV(b, p + side * w - UP * hang, (side * 0.4 - UP * 0.8).Unit, cBot),
			br = addV(b, p - side * w - UP * hang, (-side * 0.4 - UP * 0.8).Unit, cBot),
		}
	end
	for k = 0, NSEG - 1 do
		local a, c = rows[k], rows[k + 1]
		quad(b, a.l, a.c, c.c, c.l)
		quad(b, a.c, a.r, c.r, c.c)
		quad(b, a.bl, a.bc, c.bc, c.bl)
		quad(b, a.bc, a.br, c.br, c.bc)
	end
	-- tip
	local last = rows[NSEG]
	local tipP = V3(h.X * R * 1.12, y + rise - droop * 0.55 + droop * 0.45 * 1.2, h.Z * R * 1.12)
	local tipT = addV(b, tipP, (UP + h).Unit, light)
	local tipB = addV(b, tipP, (h - UP).Unit, dark:Lerp(light, 0.35))
	addT(b, last.l, last.c, tipT)
	addT(b, last.c, last.r, tipT)
	addT(b, last.bl, last.bc, tipB)
	addT(b, last.bc, last.br, tipB)
end
-- Norway spruce: straight trunk, whorls of separate drooping branches with gaps between them,
-- a dark core of dense inner twigs, dead stubs low on the bole and a narrow spire
local function buildSpruce(rng: Random)
	local H = 50 + rng:NextNumber() * 16
	local trunk, fol = newB(), newB()
	local so = rng:NextNumber() * 50
	local pts = {}
	for i = 0, 5 do
		pts[#pts + 1] = V3((rng:NextNumber() - 0.5) * 0.35, H * 0.93 * i / 5, (rng:NextNumber() - 0.5) * 0.35)
	end
	local r0 = 0.8 + H * 0.012
	local rad = taper(#pts, r0, r0 * 0.1)
	rad[1] = r0 * 1.45
	local bark = barkFn(C3(104, 80, 64), C3(44, 34, 28), so)
	tube(trunk, pts, rad, 7, bark, true)
	local dark = C3(16, 34, 24)
	local light = C3(66, 100, 58)
	local crownBase = H * (0.1 + rng:NextNumber() * 0.1)
	-- dead stubs below the crown
	for _ = 1, 5 do
		local y = crownBase * (0.35 + rng:NextNumber() * 0.6)
		local a = rng:NextNumber() * 2 * pi
		local d = (V3(cos(a), -0.15, sin(a))).Unit
		local s = V3(0, y, 0) + d * r0 * 0.8
		tube(trunk, { s, s + d * (1.5 + rng:NextNumber() * 2.5) }, { r0 * 0.14, r0 * 0.04 }, 3, function()
			return C3(70, 60, 52)
		end, false)
	end
	-- dense dark core inside the crown (what you see through the gaps between whorls)
	local coreTop = H * 0.9
	tube(fol, { V3(0, crownBase, 0), V3(0, coreTop, 0) }, { H * 0.07, 0.4 }, 6, function(t)
		return shade(dark, 0.7 + 0.3 * t)
	end, true)
	local tiers = floor(clamp((H - crownBase) / 3.6, 11, 15))
	for t = 0, tiers - 1 do
		local f = t / (tiers - 1)
		local y = crownBase + (H - crownBase - 3) * f
		local R = H * 0.2 * (1 - f) ^ 0.85 * (0.85 + rng:NextNumber() * 0.28) + 1.3
		local droop = R * (0.42 + 0.28 * (1 - f))
		local N = clamp(floor(3.5 + R * 0.3), 4, 7)
		local rot = rng:NextNumber() * 2 * pi
		for k = 0, N - 1 do
			local ang = rot + k / N * 2 * pi + (rng:NextNumber() - 0.5) * 0.5
			spruceBranch(fol, y + (rng:NextNumber() - 0.5) * 0.8, ang, R * (0.85 + rng:NextNumber() * 0.3), droop, dark, light, rng)
		end
	end
	-- leader shoot at the very top
	tube(fol, { V3(0, H - 4, 0), V3(0, H + 1.5, 0) }, { 0.9, 0.1 }, 5, function()
		return light
	end, true)
	return trunk, fol, { H = H, TrunkR = r0, CrownR = H * 0.19, Conifer = true, TrunkH = crownBase + 2 }
end

-- Scots pine: tall bare bole that turns orange higher up; a flat-topped crown of separate needle
-- pads (flattened tufts) on crooked limbs
local function buildPine(rng: Random)
	local H = 46 + rng:NextNumber() * 14
	local trunk, fol = newB(), newB()
	local so = rng:NextNumber() * 50
	local lean = V3(rng:NextNumber() - 0.5, 0, rng:NextNumber() - 0.5) * 0.12
	local pts = growPath(Vector3.zero, (UP + lean).Unit, H * 0.84, 6, 0.02, 0.07, rng)
	local r0 = 0.75 + H * 0.013
	local rad = taper(#pts, r0, r0 * 0.3)
	rad[1] = r0 * 1.35
	local grey, orange, dk = C3(92, 74, 62), C3(176, 104, 64), C3(46, 36, 30)
	local function pineBark(t: number, _a: number, p: Vector3): Color3
		local base = grey:Lerp(orange, smoothstep(0.35, 0.65, t))
		local n = noise(p.X * 1.2 + so, p.Y * 0.3, p.Z * 1.2)
		return dk:Lerp(base, clamp(0.62 + n * 1.0, 0, 1))
	end
	tube(trunk, pts, rad, 7, pineBark, true)
	local dark = C3(20, 42, 34)
	local light = C3(78, 106, 62)
	local crownC = pathAt(pts, 0.9) + UP * H * 0.04
	local crownR = H * 0.2
	local nb = 7 + rng:NextInteger(0, 3)
	for k = 1, nb do
		local f = 0.58 + 0.38 * (k - 1) / nb
		local start = pathAt(pts, f)
		local ang = k * 2.4 + rng:NextNumber() * 0.6
		local dir = (V3(cos(ang), 0, sin(ang)) + UP * (0.35 + rng:NextNumber() * 0.4)).Unit
		local len = H * (0.17 - 0.08 * (k - 1) / nb) * (0.8 + rng:NextNumber() * 0.4)
		local bp = growPath(start, dir, len, 3, 0.16, 0.35, rng)
		tube(trunk, bp, taper(#bp, r0 * 0.3, r0 * 0.09), 5, pineBark, true)
		-- 2-3 flat needle pads fanned around the limb tip
		local tip = bp[#bp]
		local s = len * (0.42 + rng:NextNumber() * 0.12) + 1.6
		local np = 2 + rng:NextInteger(0, 1)
		for q = 1, np do
			local qa = ang + (q - (np + 1) / 2) * 0.9 + (rng:NextNumber() - 0.5) * 0.4
			local off = V3(cos(qa), 0, sin(qa)) * s * 0.55 + UP * (rng:NextNumber() * s * 0.25)
			local ss = s * (0.75 + rng:NextNumber() * 0.3)
			clump(fol, tip + off, ss, ss * 0.45, ss, crownC, crownR, dark, light, rng, 4, 9, 1.5)
		end
	end
	local top = pts[#pts]
	clump(fol, top + UP * 1.5, crownR * 0.48, crownR * 0.26, crownR * 0.48, crownC, crownR, dark, light, rng, 4, 9, 1.4)
	return trunk, fol, { H = H, TrunkR = r0, CrownR = crownR, TrunkH = H * 0.8 }
end

-- Oak: root flare, short thick bole splitting into 3-5 limbs, each forking twice, tufted leaf masses
-- at every tip, plus inner masses that close the gaps
local function buildOak(rng: Random)
	local H = 34 + rng:NextNumber() * 12
	local trunk, fol = newB(), newB()
	local so = rng:NextNumber() * 50
	local trunkH = H * (0.3 + rng:NextNumber() * 0.08)
	local r0 = 1.3 + H * 0.025
	local pts = growPath(Vector3.zero, UP, trunkH, 4, 0, 0.12, rng)
	local rad = taper(#pts, r0, r0 * 0.78)
	rad[1] = r0 * 1.3
	local bark = barkFn(C3(108, 96, 82), C3(48, 42, 36), so)
	tube(trunk, pts, rad, 8, bark, true)
	-- root flare: buttress roots spreading into the ground
	local nr = 4 + rng:NextInteger(0, 1)
	for k = 1, nr do
		local a = k / nr * 2 * pi + rng:NextNumber() * 0.5
		local d = V3(cos(a), 0, sin(a))
		local s = V3(0, r0 * 1.1, 0) + d * r0 * 0.5
		local e = d * r0 * (2.2 + rng:NextNumber() * 0.8) - UP * 0.6
		tube(trunk, { s, s:Lerp(e, 0.5) + UP * 0.1, e }, { r0 * 0.5, r0 * 0.32, r0 * 0.1 }, 5, bark, true)
	end
	local dark = C3(24, 46, 22)
	local light = C3(100, 132, 50)
	local top = pts[#pts]
	local crownC = V3(top.X, trunkH + (H - trunkH) * 0.48, top.Z)
	local crownR = H * 0.4
	clump(fol, crownC, crownR * 0.55, (H - trunkH) * 0.3, crownR * 0.55, crownC, crownR, dark, light, rng, 4, 8, 0.8)
	local nL = 3 + rng:NextInteger(0, 2)
	for l = 1, nL do
		local ang = l / nL * 2 * pi + rng:NextNumber() * 0.7
		local dir = (V3(cos(ang), 0, sin(ang)) * 0.9 + UP * (0.65 + rng:NextNumber() * 0.4)).Unit
		local len = (H - trunkH) * (0.5 + rng:NextNumber() * 0.2)
		local lp = growPath(top - UP * 0.5, dir, len, 4, 0.1, 0.35, rng)
		tube(trunk, lp, taper(#lp, r0 * 0.6, r0 * 0.22), 6, bark, true)
		local ld = (lp[#lp] - lp[#lp - 1]).Unit
		for s = 1, 2 do
			local side = V3(rng:NextNumber() - 0.5, 0, rng:NextNumber() - 0.5)
			local d2 = (ld + side * 1.4 + UP * 0.25).Unit
			local from = pathAt(lp, 0.6 + s * 0.12)
			local sp = growPath(from, d2, len * (0.45 + rng:NextNumber() * 0.15), 3, 0.05, 0.3, rng)
			tube(trunk, sp, taper(#sp, r0 * 0.2, r0 * 0.07), 5, bark, true)
			-- second fork: a twig off the branch
			local tw = growPath(pathAt(sp, 0.6), (d2 + V3(rng:NextNumber() - 0.5, 0.3, rng:NextNumber() - 0.5)).Unit, len * 0.25, 2, 0.1, 0.3, rng)
			tube(trunk, tw, { r0 * 0.09, r0 * 0.06, r0 * 0.03 }, 4, bark, true)
			local sz = crownR * (0.28 + rng:NextNumber() * 0.12)
			clump(fol, sp[#sp], sz * 1.15, sz * 0.75, sz * 1.15, crownC, crownR, dark, light, rng, 4, 7, 1.35)
			local tz = crownR * (0.16 + rng:NextNumber() * 0.06)
			clump(fol, tw[#tw], tz * 1.1, tz * 0.8, tz * 1.1, crownC, crownR, dark, light, rng, 3, 7, 1.3)
		end
		local sz = crownR * (0.28 + rng:NextNumber() * 0.1)
		leafMass(fol, lp[#lp] + UP * sz * 0.2, sz * 1.1, sz * 0.85, sz * 1.1, crownC, crownR, dark, light, rng)
		local mz = crownR * (0.24 + rng:NextNumber() * 0.08)
		clump(fol, pathAt(lp, 0.55) + UP * mz * 0.5, mz, mz * 0.8, mz, crownC, crownR, dark, light, rng, 4, 7, 1.0)
	end
	local sz = crownR * 0.4
	leafMass(fol, crownC + UP * (H - trunkH) * 0.28, sz * 1.1, sz * 0.7, sz * 1.1, crownC, crownR, dark, light, rng)
	return trunk, fol, { H = H, TrunkR = r0, CrownR = crownR, TrunkH = trunkH + 2 }
end

-- Birch: slender white trunk with black marks, narrow crown of small leaf masses with drooping
-- twig curtains hanging from them
local function buildBirch(rng: Random)
	local H = 34 + rng:NextNumber() * 12
	local trunk, fol = newB(), newB()
	local so = rng:NextNumber() * 50
	local lean = V3(rng:NextNumber() - 0.5, 0, rng:NextNumber() - 0.5) * 0.18
	local pts = growPath(Vector3.zero, (UP + lean).Unit, H * 0.92, 6, 0.04, 0.08, rng)
	local r0 = 0.6 + H * 0.01
	local rad = taper(#pts, r0, r0 * 0.2)
	rad[1] = r0 * 1.25
	local white, black, foot = C3(214, 206, 190), C3(46, 42, 38), C3(84, 74, 64)
	local function birchBark(t: number, a: number, p: Vector3): Color3
		local n = noise(p.Y * 1.1 + so, cos(a) * 1.5, sin(a) * 1.5)
		local c = if n > 0.3 then black else white
		return foot:Lerp(c, smoothstep(0.0, 0.12, t))
	end
	tube(trunk, pts, rad, 7, birchBark, true)
	local dark = C3(46, 76, 30)
	local light = C3(136, 166, 68)
	local crownC = pathAt(pts, 0.7)
	local crownR = H * 0.22
	local nb = 8 + rng:NextInteger(0, 4)
	for k = 1, nb do
		local f = 0.42 + 0.55 * (k - 1) / nb
		local start = pathAt(pts, f)
		local ang = k * 2.4 + rng:NextNumber() * 0.5
		local dir = (V3(cos(ang), 0, sin(ang)) + UP * 0.6).Unit
		local len = H * (0.16 - 0.07 * (k - 1) / nb) * (0.8 + rng:NextNumber() * 0.4)
		local bp = growPath(start, dir, len, 3, -0.1, 0.25, rng)
		tube(trunk, bp, taper(#bp, r0 * 0.25, r0 * 0.08), 4, birchBark, true)
		local s = H * (0.07 + rng:NextNumber() * 0.03)
		local tip = bp[#bp]
		leafMass(fol, tip - UP * s * 0.25, s * 0.85, s * 1.0, s * 0.85, crownC, crownR, dark, light, rng)
		local out = V3(tip.X - crownC.X, 0, tip.Z - crownC.Z)
		if out.Magnitude < 1e-3 then
			out = V3(cos(ang), 0, sin(ang))
		end
		out = out.Unit
		local nc = 2 + rng:NextInteger(0, 1)
		for q = 1, nc do
			local a2 = (q - (nc + 1) / 2) * 0.8
			local o2 = (out * cos(a2) + UP:Cross(out) * sin(a2)).Unit
			curtain(fol, tip + o2 * s * 0.6 - UP * s * 0.3, s * (1.2 + rng:NextNumber() * 0.6), s * 0.28, o2, dark:Lerp(light, 0.65), dark:Lerp(light, 0.35))
		end
	end
	clump(fol, pts[#pts], crownR * 0.3, crownR * 0.45, crownR * 0.3, crownC, crownR, dark, light, rng, 5, 8, 1.2)
	return trunk, fol, { H = H, TrunkR = r0, CrownR = crownR, TrunkH = H * 0.7 }
end

-- Shrub: several thin stems from one root, tufted leaf clusters on them
local function buildBush(rng: Random)
	local H = 4 + rng:NextNumber() * 3
	local trunk, fol = newB(), newB()
	local dark = C3(30, 52, 24)
	local light = C3(96, 126, 52)
	local stemC = C3(70, 56, 44)
	local crownC = V3(0, H * 0.4, 0)
	local n = 4 + rng:NextInteger(0, 2)
	for k = 1, n do
		local ang = k / n * 2 * pi + rng:NextNumber()
		local dir = (V3(cos(ang), 0, sin(ang)) * (0.4 + rng:NextNumber() * 0.4) + UP).Unit
		local len = H * (0.55 + rng:NextNumber() * 0.3)
		local sp = growPath(V3(0, -0.3, 0), dir, len, 2, 0.05, 0.3, rng)
		tube(trunk, sp, { 0.22, 0.14, 0.06 }, 3, function()
			return stemC
		end, false)
		local s = H * (0.26 + rng:NextNumber() * 0.12)
		clump(fol, sp[#sp], s * 1.15, s * 0.85, s * 1.15, crownC, H * 0.6, dark, light, rng, 4, 7, 1.4)
	end
	clump(fol, V3(0, H * 0.28, 0), H * 0.35, H * 0.25, H * 0.35, crownC, H * 0.6, dark, light, rng, 3, 7, 1.2)
	return trunk, fol, { H = H, CrownR = H * 0.6 }
end

-- Standing dead tree: grey snag with a splintered broken top, peeling bark and bare forked branches
local function buildSnag(rng: Random)
	local H = 22 + rng:NextNumber() * 12
	local trunk = newB()
	local so = rng:NextNumber() * 50
	local pts = growPath(Vector3.zero, UP, H, 5, 0.02, 0.1, rng)
	local r0 = 0.8 + H * 0.014
	local rad = taper(#pts, r0, r0 * 0.45)
	rad[1] = r0 * 1.35
	local barkL, barkD, wood = C3(126, 116, 104), C3(58, 52, 46), C3(170, 158, 136)
	local function snagCol(t: number, a: number, p: Vector3): Color3
		local c = barkD:Lerp(barkL, clamp(0.5 + noise(p.X * 1.3 + so, p.Y * 0.22, p.Z * 1.3) * 1.1, 0, 1))
		-- bare wood where the bark has peeled off
		if noise(p.Y * 0.35 + so, cos(a) * 1.2, sin(a) * 1.2) > 0.25 then
			c = wood:Lerp(c, 0.3)
		end
		return c
	end
	tube(trunk, pts, rad, 6, snagCol, false)
	local topDir = (pts[#pts] - pts[#pts - 1]).Unit
	splinters(trunk, pts[#pts], topDir, rad[#rad], 5, r0 * 2.4, wood, rng)
	local nb = 3 + rng:NextInteger(0, 3)
	for k = 1, nb do
		local start = pathAt(pts, 0.35 + 0.55 * k / nb)
		local ang = rng:NextNumber() * 2 * pi
		local dir = (V3(cos(ang), 0, sin(ang)) + UP * (rng:NextNumber() * 0.5 - 0.1)).Unit
		local bp = growPath(start, dir, H * (0.08 + rng:NextNumber() * 0.1), 2, 0.05, 0.3, rng)
		tube(trunk, bp, taper(#bp, r0 * 0.25, r0 * 0.08), 4, snagCol, true)
		local fk = growPath(pathAt(bp, 0.6), (dir + V3(rng:NextNumber() - 0.5, 0.4, rng:NextNumber() - 0.5)).Unit, H * 0.05, 1, 0, 0.2, rng)
		tube(trunk, fk, { r0 * 0.1, r0 * 0.03 }, 3, snagCol, false)
	end
	return trunk, nil, { H = H, TrunkR = r0, Path = pts, Rad = rad }
end

-- Fallen log lying along X, origin at its middle on the ground (half sunk), moss on its upper side,
-- broken splintered ends and stub branches
local function buildLog(rng: Random)
	local L = 22 + rng:NextNumber() * 10
	local r = 1.4 + rng:NextNumber() * 0.7
	local trunk = newB()
	local so = rng:NextNumber() * 50
	local pts = {}
	for i = 0, 5 do
		local x = -L / 2 + L * i / 5
		pts[#pts + 1] = V3(x, r * 0.7 + sin(i * 0.9 + so) * 0.25, cos(i * 1.3 + so) * 0.5)
	end
	local rad = taper(#pts, r, r * 0.8)
	local bark = barkFn(C3(104, 86, 70), C3(46, 38, 32), so)
	local moss = C3(72, 98, 40)
	local function logCol(t: number, a: number, p: Vector3): Color3
		local c = bark(t, a, p)
		local m = smoothstep(r * 1.15, r * 1.6, p.Y) * clamp(0.6 + noise(p.X * 0.4 + so, p.Z * 0.4, so) * 1.2, 0, 1)
		return c:Lerp(moss, m)
	end
	tube(trunk, pts, rad, 8, logCol, false, false)
	local wood = C3(150, 120, 88)
	splinters(trunk, pts[#pts], (pts[#pts] - pts[#pts - 1]).Unit, rad[#rad], 5, r * 1.1, wood, rng)
	splinters(trunk, pts[1], (pts[1] - pts[2]).Unit, rad[1], 4, r * 0.8, wood, rng)
	-- end faces (dark rotten wood) so the hollow does not show through
	for _, e in ipairs({ { pts[1], (pts[1] - pts[2]).Unit, rad[1] }, { pts[#pts], (pts[#pts] - pts[#pts - 1]).Unit, rad[#rad] } }) do
		local c0 = addV(trunk, e[1], e[2], C3(70, 54, 40))
		local ref = if abs(e[2].Y) < 0.9 then UP else Vector3.xAxis
		local u = ref:Cross(e[2]).Unit
		local v = e[2]:Cross(u)
		local ring = {}
		for s = 0, 7 do
			local a = s / 8 * 2 * pi
			ring[s] = addV(trunk, e[1] + (u * cos(a) + v * sin(a)) * e[3] * 0.98, e[2], C3(96, 76, 56))
		end
		for s = 0, 7 do
			addT(trunk, c0, ring[s], ring[(s + 1) % 8])
		end
	end
	for _ = 1, 2 do
		local f = 0.2 + rng:NextNumber() * 0.6
		local s = pathAt(pts, f)
		local a = rng:NextNumber() * pi
		local d = V3(rng:NextNumber() - 0.5, sin(a), cos(a)).Unit
		tube(trunk, { s, s + d * (r + 1.5 + rng:NextNumber() * 2) }, { r * 0.3, r * 0.12 }, 4, logCol, true)
	end
	return trunk, nil, { H = r * 2, TrunkR = r, Length = L, Path = pts, Rad = rad }
end
-- Rocks: an icosphere cut by random planes (fracture faces), roughened, flattened underneath and
-- flat shaded. 4 shapes; vertex colours are light greys (tinted per planet by the part colour);
-- moss/lichen on upward faces for the "mossrock" variant. `subdiv` 2 = full, 1 / 0 = LOD (same cuts).
local ICO: { [number]: { any } } = {}
local function icosphere(subdiv: number)
	if ICO[subdiv] then
		return ICO[subdiv][1], ICO[subdiv][2]
	end
	local t = (1 + sqrt(5)) / 2
	local verts = { V3(-1, t, 0), V3(1, t, 0), V3(-1, -t, 0), V3(1, -t, 0), V3(0, -1, t), V3(0, 1, t), V3(0, -1, -t), V3(0, 1, -t), V3(t, 0, -1), V3(t, 0, 1), V3(-t, 0, -1), V3(-t, 0, 1) }
	for i, v in ipairs(verts) do
		verts[i] = v.Unit
	end
	local faces = { { 1, 12, 6 }, { 1, 6, 2 }, { 1, 2, 8 }, { 1, 8, 11 }, { 1, 11, 12 }, { 2, 6, 10 }, { 6, 12, 5 }, { 12, 11, 3 }, { 11, 8, 7 }, { 8, 2, 9 }, { 4, 10, 5 }, { 4, 5, 3 }, { 4, 3, 7 }, { 4, 7, 9 }, { 4, 9, 10 }, { 5, 10, 6 }, { 3, 5, 12 }, { 7, 3, 11 }, { 9, 7, 8 }, { 10, 9, 2 } }
	for _ = 1, subdiv do
		local cache = {}
		local function mid(a: number, b: number): number
			local k = if a < b then a * 4096 + b else b * 4096 + a
			local m = cache[k]
			if m then
				return m
			end
			verts[#verts + 1] = ((verts[a] + verts[b]) * 0.5).Unit
			cache[k] = #verts
			return #verts
		end
		local nf = {}
		for _, f in ipairs(faces) do
			local a, b, c = f[1], f[2], f[3]
			local ab, bc, ca = mid(a, b), mid(b, c), mid(c, a)
			nf[#nf + 1] = { a, ab, ca }
			nf[#nf + 1] = { b, bc, ab }
			nf[#nf + 1] = { c, ca, bc }
			nf[#nf + 1] = { ab, bc, ca }
		end
		faces = nf
	end
	ICO[subdiv] = { verts, faces }
	return verts, faces
end

local ROCK_SHAPES = {
	boulder = { sx = { 1.0, 0.25 }, sy = { 0.55, 0.25 }, sz = { 0.8, 0.25 }, cuts = { 9, 5 }, d = { 0.6, 0.3 } },
	slab = { sx = { 1.35, 0.35 }, sy = { 0.3, 0.12 }, sz = { 0.95, 0.25 }, cuts = { 6, 3 }, d = { 0.7, 0.25 }, flatTop = true },
	standing = { sx = { 0.55, 0.15 }, sy = { 1.3, 0.4 }, sz = { 0.5, 0.15 }, cuts = { 8, 4 }, d = { 0.6, 0.3 } },
	layered = { sx = { 1.05, 0.2 }, sy = { 0.75, 0.25 }, sz = { 0.9, 0.2 }, cuts = { 7, 4 }, d = { 0.65, 0.3 }, strata = true },
	spire = { sx = { 0.6, 0.15 }, sy = { 2.0, 0.5 }, sz = { 0.55, 0.15 }, cuts = { 7, 3 }, d = { 0.65, 0.25 }, strata = true },
}

local function buildRockShape(seed: number, mossy: boolean, shapeName: string, subdiv: number, palette: string?)
	local rng = Random.new(seed)
	local S = ROCK_SHAPES[shapeName] or ROCK_SHAPES.boulder
	local base, faces = icosphere(subdiv)
	local so = rng:NextNumber() * 100
	local v = table.create(#base)
	for i, p in ipairs(base) do
		v[i] = p
	end
	local cuts = S.cuts[1] + rng:NextInteger(0, S.cuts[2])
	local planes = {}
	for _ = 1, cuts do
		local n = V3(rng:NextNumber() - 0.5, rng:NextNumber() - 0.5, rng:NextNumber() - 0.5)
		local d = S.d[1] + rng:NextNumber() * S.d[2]
		if n.Magnitude > 1e-3 then
			table.insert(planes, { n.Unit, d })
		end
	end
	if S.flatTop then
		table.insert(planes, { V3((rng:NextNumber() - 0.5) * 0.25, 1, (rng:NextNumber() - 0.5) * 0.25).Unit, 0.55 })
	end
	for _, pl in ipairs(planes) do
		local n, d = pl[1], pl[2]
		for i, p in ipairs(v) do
			local k = p:Dot(n)
			if k > d then
				v[i] = p - n * (k - d)
			end
		end
	end
	local sx = S.sx[1] + rng:NextNumber() * S.sx[2]
	local sy = S.sy[1] + rng:NextNumber() * S.sy[2]
	local sz = S.sz[1] + rng:NextNumber() * S.sz[2]
	local bands = 4 + rng:NextInteger(0, 3)
	local bandInset = {}
	for k = 0, 12 do
		bandInset[k] = 0.86 + rng:NextNumber() * 0.14
	end
	for i, p in ipairs(v) do
		local r = 1 + 0.07 * noise(p.X * 2.3 + so, p.Y * 2.3, p.Z * 2.3) + 0.03 * noise(p.X * 6 - so, p.Y * 6, p.Z * 6)
		local y = p.Y
		-- buried, flat base
		if y < -0.6 then
			y = -0.6
		end
		if S.strata then
			local band = floor((y + 1) * 0.5 * bands)
			r *= bandInset[clamp(band, 0, 12)]
		end
		v[i] = V3(p.X * sx * r, y * sy, p.Z * sz * r)
	end
	local b = newB()
	local moss, lichen = C3(110, 132, 70), C3(196, 190, 150)
	local bandLight, bandDark = Color3.new(1, 0.97, 0.92), Color3.new(0.78, 0.72, 0.66)
	local outside = Vector3.zero
	for _, f in ipairs(faces) do
		local p1, p2, p3 = v[f[1]], v[f[2]], v[f[3]]
		local cen = (p1 + p2 + p3) / 3
		local fn = (p2 - p1):Cross(p3 - p1)
		if fn.Magnitude < 1e-7 then
			continue
		end
		fn = fn.Unit
		if fn:Dot(cen) < 0 then
			fn = -fn
		end
		local g = 0.72 + 0.2 * (noise(cen.X * 3 + so, cen.Y * 3, cen.Z * 3) + 0.5) + 0.08 * fn.Y
		local col = Color3.new(g, g * 0.985, g * 0.96)
		if S.strata then
			local band = floor((cen.Y / sy + 1) * 0.5 * bands * 2)
			local bc = if band % 2 == 0 then bandLight else bandDark
			col = Color3.new(col.R * bc.R, col.G * bc.G, col.B * bc.B)
		end
		if cen.Y < -sy * 0.3 then
			col = shade(col, 0.8)
		end
		if fn.Y > 0.45 then
			local m = noise(cen.X * 2.2 - so, cen.Y * 2.2, cen.Z * 2.2 + so)
			if mossy and m > -0.1 then
				col = col:Lerp(moss, clamp((m + 0.1) * 3, 0, 0.85))
			elseif palette == "Ice" and m > -0.2 then
				col = col:Lerp(Color3.new(0.95, 0.97, 1), 0.7) -- frost on top
			elseif m > 0.3 and not palette then
				col = col:Lerp(lichen, 0.35)
			end
		end
		flatTri(b, p1, p2, p3, col, outside)
	end
	return b, nil, { H = sy * 2, Radius = 1 }
end

-- Desert hoodoo: a pillar of soft layered sandstone, pinched below a hard, wider caprock
local function buildHoodoo(rng: Random)
	local H = 18 + rng:NextNumber() * 20
	local r0 = 3.5 + rng:NextNumber() * 3
	local b = newB()
	local so = rng:NextNumber() * 50
	local red, orange, pale, cap = C3(176, 96, 62), C3(206, 136, 84), C3(226, 190, 150), C3(120, 84, 64)
	local NR = 14
	local pts, rad = {}, {}
	local neck = 0.62 + rng:NextNumber() * 0.12
	for i = 0, NR do
		local t = i / NR
		local y = H * t
		local prof
		if t < neck then
			prof = 1 - 0.55 * smoothstep(0.1, neck, t) -- tapering soft column
		elseif t < 0.86 then
			prof = 0.45 + 0.1 * (t - neck)
		else
			prof = 0.95 + 0.08 * sin(t * 30 + so) -- caprock
		end
		-- ledges where harder beds stick out
		prof *= 1 + 0.08 * sin(t * 22 + so) + 0.05 * noise(t * 9, so, 0)
		pts[#pts + 1] = V3((noise(t * 2, so, 1) * 0.6), y, (noise(t * 2, so, 2) * 0.6))
		rad[#rad + 1] = r0 * prof
	end
	rad[#rad] = r0 * 0.7
	tube(b, pts, rad, 9, function(t: number, a: number, p: Vector3): Color3
		if t > 0.85 then
			return cap:Lerp(red, clamp(0.4 + noise(p.X * 0.5, p.Y * 0.5, so) * 0.8, 0, 1))
		end
		local band = (sin(p.Y * 0.9 + so) + 1) * 0.5
		local c = red:Lerp(orange, band):Lerp(pale, smoothstep(0.75, 1, (sin(p.Y * 0.37 + so * 2) + 1) * 0.5) * 0.6)
		return shade(c, 0.85 + 0.15 * cos(a))
	end, true, false)
	-- talus at the foot
	for _ = 1, 4 do
		local a = rng:NextNumber() * 2 * pi
		local d = r0 * (1.1 + rng:NextNumber() * 0.6)
		local s = 0.8 + rng:NextNumber() * 1.2
		local c = V3(cos(a) * d, 0, sin(a) * d)
		tube(b, { c - UP * s * 0.5, c + UP * s * 0.6 }, { s, s * 0.4 }, 5, function()
			return orange
		end, true)
	end
	return b, nil, { H = H, Radius = r0 }
end

-- Basalt columns: a cluster of hexagonal prisms (cooling joints), tallest in the middle, tilted tops
local function hexPrism(b, c: Vector3, r: number, h: number, tilt: Vector3, side: Color3, top: Color3, rot: number)
	local bot, tp = {}, {}
	for k = 0, 5 do
		local a = rot + k / 6 * 2 * pi
		local o = V3(cos(a) * r, 0, sin(a) * r)
		bot[k] = c + o - UP * 2
		tp[k] = c + o + UP * (h + o:Dot(tilt))
	end
	local mid = c + UP * h
	for k = 0, 5 do
		local k2 = (k + 1) % 6
		local f = 0.85 + 0.15 * cos(rot + k)
		flatTri(b, bot[k], bot[k2], tp[k2], shade(side, f), c + UP * h * 0.5)
		flatTri(b, bot[k], tp[k2], tp[k], shade(side, f), c + UP * h * 0.5)
		flatTri(b, tp[k], tp[k2], mid, top, c)
	end
end

local function buildBasalt(rng: Random)
	local b = newB()
	local side, top = C3(70, 68, 72), C3(110, 106, 104)
	local n = 6 + rng:NextInteger(0, 4)
	local Hmax = 8 + rng:NextNumber() * 10
	local rot = rng:NextNumber() * pi
	local r = 1.3 + rng:NextNumber() * 0.5
	local spots = { V3(0, 0, 0) }
	for k = 0, 5 do
		local a = rot + k / 6 * 2 * pi + pi / 6
		table.insert(spots, V3(cos(a), 0, sin(a)) * r * 1.75)
	end
	for k = 0, 5 do
		local a = rot + k / 6 * 2 * pi
		table.insert(spots, V3(cos(a), 0, sin(a)) * r * 3.0)
	end
	for i = 1, math.min(n, #spots) do
		local c = spots[i]
		local h = Hmax * (1 - c.Magnitude / (r * 4.2)) * (0.7 + rng:NextNumber() * 0.4)
		local tilt = V3(rng:NextNumber() - 0.5, 0, rng:NextNumber() - 0.5) * 0.35
		hexPrism(b, c, r * 0.97, max(h, 1.2), tilt, side, top, rot)
	end
	return b, nil, { H = Hmax, Radius = r * 3.5 }
end

-- Volcanic vent: a low cinder cone with a crater, sulphur-stained rim
local function buildVent(rng: Random)
	local b = newB()
	local R = 9 + rng:NextNumber() * 5
	local Hc = R * (0.4 + rng:NextNumber() * 0.15)
	local prof = { { R, -1 }, { R * 0.75, Hc * 0.35 }, { R * 0.4, Hc * 0.9 }, { R * 0.3, Hc }, { R * 0.22, Hc * 0.75 }, { 0, Hc * 0.45 } }
	local cols = { C3(60, 54, 52), C3(74, 64, 58), C3(96, 76, 60), C3(190, 170, 70), C3(150, 110, 50), C3(60, 30, 22) }
	local S = 14
	local so = rng:NextNumber() * 50
	local rings = {}
	for i, pr in ipairs(prof) do
		local ring = {}
		for s = 0, S - 1 do
			local a = s / S * 2 * pi
			local wob = 1 + 0.08 * noise(cos(a) * 2 + so, sin(a) * 2, i)
			ring[s] = V3(cos(a) * pr[1] * wob, pr[2], sin(a) * pr[1] * wob)
		end
		rings[i] = ring
	end
	for i = 1, #prof - 1 do
		for s = 0, S - 1 do
			local s2 = (s + 1) % S
			local cen = V3(0, (prof[i][2] + prof[i + 1][2]) * 0.5 - R, 0)
			if i >= 4 then
				cen = V3(0, Hc * 3, 0) -- crater walls face inward/up
			end
			flatTri(b, rings[i][s], rings[i][s2], rings[i + 1][s2], cols[i], cen)
			flatTri(b, rings[i][s], rings[i + 1][s2], rings[i + 1][s], cols[i], cen)
		end
	end
	return b, nil, { H = Hc, Radius = R }
end

-- Ice crystals: a cluster of hexagonal crystals with pointed tips, splaying out of the ice
local function buildIceCrystal(rng: Random)
	local b = newB()
	local n = 4 + rng:NextInteger(0, 3)
	local deep, pale = C3(120, 180, 220), C3(230, 246, 255)
	for k = 1, n do
		local a = rng:NextNumber() * 2 * pi
		local tiltA = (if k == 1 then 0.05 else 0.25 + rng:NextNumber() * 0.45)
		local axis = (UP * cos(tiltA) + V3(cos(a), 0, sin(a)) * sin(tiltA)).Unit
		local L = (if k == 1 then 12 else 5) + rng:NextNumber() * 7
		local r = L * (0.1 + rng:NextNumber() * 0.04)
		local base = V3(cos(a), 0, sin(a)) * (if k == 1 then 0 else rng:NextNumber() * 2) - axis * 1.5
		local ref = if abs(axis.Y) < 0.9 then UP else Vector3.xAxis
		local u = ref:Cross(axis).Unit
		local v = axis:Cross(u)
		local bot, top = {}, {}
		for s = 0, 5 do
			local aa = s / 6 * 2 * pi
			local o = (u * cos(aa) + v * sin(aa)) * r
			bot[s] = base + o
			top[s] = base + o + axis * L * 0.78
		end
		local tipP = base + axis * L
		for s = 0, 5 do
			local s2 = (s + 1) % 6
			local f = 0.8 + 0.2 * cos(s * 1.3 + k)
			flatTri(b, bot[s], bot[s2], top[s2], deep:Lerp(pale, 0.35 * f), base + axis * L * 0.4)
			flatTri(b, bot[s], top[s2], top[s], deep:Lerp(pale, 0.35 * f), base + axis * L * 0.4)
			flatTri(b, top[s], top[s2], tipP, deep:Lerp(pale, 0.85), base + axis * L * 0.5)
		end
	end
	return b, nil, { H = 14, Radius = 4 }
end
-- LOD generation ----------------------------------------------------------------------------------

local function meanColour(b, from: number?, to: number?): Color3
	local r, g, bl, n = 0, 0, 0, 0
	for i = from or 1, to or #b.C do
		local c = b.C[i]
		r += c.R
		g += c.G
		bl += c.B
		n += 1
	end
	if n == 0 then
		return Color3.new(0.4, 0.4, 0.4)
	end
	return Color3.new(r / n, g / n, bl / n)
end

local function lodTrunk(b, h: number, r: number, sides: number, col: Color3)
	tube(b, { V3(0, -1, 0), V3(0, h, 0) }, { r * 1.1, r * 0.55 }, sides, function()
		return col
	end, false)
end

-- jagged cone (conifer tier): long and short points alternate like branch tips
local function lodCone(b, y0: number, y1: number, R: number, sides: number, dark: Color3, light: Color3, rot: number, jag: number)
	local apex = addV(b, V3(0, y1, 0), UP, dark:Lerp(light, 0.5))
	local under = addV(b, V3(0, y0 + (y1 - y0) * 0.22, 0), -UP, shade(dark, 0.6))
	local top, bot = {}, {}
	for s = 0, sides - 1 do
		local a = rot + s / sides * 2 * pi
		local h = V3(cos(a), 0, sin(a))
		local rr = if s % 2 == 0 then R else R * (1 - jag)
		local yy = y0 + (if s % 2 == 0 then 0 else (y1 - y0) * jag * 0.35)
		local p = V3(h.X * rr, yy, h.Z * rr)
		top[s] = addV(b, p, (h * 0.75 + UP * 0.65).Unit, dark:Lerp(light, if s % 2 == 0 then 0.85 else 0.55))
		bot[s] = addV(b, p, (h * 0.4 - UP * 0.9).Unit, shade(dark, 0.72))
	end
	for s = 0, sides - 1 do
		local s2 = (s + 1) % sides
		addT(b, apex, top[s], top[s2])
		addT(b, under, bot[s2], bot[s])
	end
end

-- Conifer crown measured in height slices -> stacked jagged cones
local function lodConifer(fol, info, level: number, trunkCol: Color3, rng: Random)
	local b = newB()
	local H = info.H
	lodTrunk(b, H * 0.35, info.TrunkR, if level == 1 then 5 else 3, trunkCol)
	local P, C = fol.P, fol.C
	local ymin, ymax = math.huge, -math.huge
	for i = 1, #P do
		local y = P[i].Y
		if y < ymin then
			ymin = y
		end
		if y > ymax then
			ymax = y
		end
	end
	local T = if level == 1 then 6 else 3
	local binR, binC, binN = {}, {}, {}
	for k = 1, T do
		binR[k], binN[k] = {}, 0
		binC[k] = { 0, 0, 0 }
	end
	for i = 1, #P do
		local p = P[i]
		local k = clamp(floor((p.Y - ymin) / (ymax - ymin + 1e-3) * T) + 1, 1, T)
		local r = sqrt(p.X * p.X + p.Z * p.Z)
		table.insert(binR[k], r)
		local cc = binC[k]
		cc[1] += C[i].R
		cc[2] += C[i].G
		cc[3] += C[i].B
		binN[k] += 1
	end
	local sides = if level == 1 then 12 else 8
	for k = 1, T do
		local rs = binR[k]
		if #rs == 0 then
			continue
		end
		table.sort(rs)
		local R = rs[max(1, floor(#rs * 0.93))]
		local n = binN[k]
		local m = Color3.new(binC[k][1] / n, binC[k][2] / n, binC[k][3] / n)
		local y0 = ymin + (ymax - ymin) * (k - 1) / T
		local y1 = if k == T then ymax + 1 else ymin + (ymax - ymin) * (k + 0.9) / T
		lodCone(b, y0, y1, R * 1.02, sides, shade(m, 0.6), shade(m, 1.45), rng:NextNumber() * 2 * pi, if level == 1 then 0.32 else 0.2)
	end
	return b
end

-- Broadleaf crown -> k-means clusters of the leaf vertices, one tufted lump per cluster with that
-- cluster's own position, size and colour
local function lodBroadleaf(fol, info, level: number, trunkCol: Color3, K: number, rng: Random)
	local b = newB()
	if info.TrunkR then
		lodTrunk(b, info.TrunkH or info.H * 0.4, info.TrunkR, if level == 1 then 5 else 3, trunkCol)
	end
	local P, C = fol.P, fol.C
	local n = #P
	local cent = { P[1] }
	local dmin = {}
	for k = 2, K do
		local best, bi = -1, 1
		local last = cent[k - 1]
		for i = 1, n, 3 do
			local d = (P[i] - last).Magnitude
			local dm = dmin[i]
			if not dm or d < dm then
				dmin[i] = d
				dm = d
			end
			if dm > best then
				best, bi = dm, i
			end
		end
		cent[k] = P[bi]
	end
	local assign = table.create(n, 1)
	for _ = 1, 8 do
		local sum, cnt = {}, {}
		for k = 1, K do
			sum[k], cnt[k] = Vector3.zero, 0
		end
		for i = 1, n do
			local p = P[i]
			local bk, bd = 1, math.huge
			for k = 1, K do
				local d = (p - cent[k]).Magnitude
				if d < bd then
					bd, bk = d, k
				end
			end
			assign[i] = bk
			sum[bk] += p
			cnt[bk] += 1
		end
		for k = 1, K do
			if cnt[k] > 0 then
				cent[k] = sum[k] / cnt[k]
			end
		end
	end
	local all = Vector3.zero
	for i = 1, n do
		all += P[i]
	end
	local crownC = all / math.max(n, 1)
	local crownR = 1
	for i = 1, n, 2 do
		crownR = max(crownR, (P[i] - crownC).Magnitude)
	end
	for k = 1, K do
		local ex, ey, ez, cnt = {}, {}, {}, 0
		local cr, cg, cb = 0, 0, 0
		for i = 1, n do
			if assign[i] == k then
				local d = P[i] - cent[k]
				ex[#ex + 1] = abs(d.X)
				ey[#ey + 1] = abs(d.Y)
				ez[#ez + 1] = abs(d.Z)
				cr += C[i].R
				cg += C[i].G
				cb += C[i].B
				cnt += 1
			end
		end
		if cnt < 4 then
			continue
		end
		table.sort(ex)
		table.sort(ey)
		table.sort(ez)
		local q = max(1, floor(cnt * 0.9))
		local m = Color3.new(cr / cnt, cg / cnt, cb / cnt)
		clump(b, cent[k], max(ex[q], 0.5) * 1.05, max(ey[q], 0.5) * 1.05, max(ez[q], 0.5) * 1.05, crownC, crownR, shade(m, 0.55), shade(m, 1.5), rng, if level == 1 then 4 else 3, if level == 1 then 7 else 5, if level == 1 then 1.0 else 0.6)
	end
	return b
end

-- Path-based LOD (snags, logs): same path, fewer sides
local function lodPath(info, col: Color3)
	local b = newB()
	local pts, rad = info.Path, info.Rad
	local p2, r2 = { pts[1] }, { rad[1] }
	for i = 2, #pts, 2 do
		table.insert(p2, pts[i])
		table.insert(r2, rad[i])
	end
	if p2[#p2] ~= pts[#pts] then
		table.insert(p2, pts[#pts])
		table.insert(r2, rad[#rad])
	end
	tube(b, p2, r2, 4, function()
		return col
	end, true, true)
	return b
end
-- Baking ---------------------------------------------------------------------------------------

local function bake(b, material: Enum.Material, uvScale: number, collision: Enum.CollisionFidelity?): (MeshPart?, Vector3)
	local nV = #b.P
	local lo, hi = V3(math.huge, math.huge, math.huge), V3(-math.huge, -math.huge, -math.huge)
	for i = 1, nV do
		lo = lo:Min(b.P[i])
		hi = hi:Max(b.P[i])
	end
	local centre = (lo + hi) * 0.5
	local em = AssetService:CreateEditableMesh({})
	if not em then
		return nil, centre
	end
	-- shared positions / normals / colours / UVs (flat-shaded rocks repeat each corner up to 6 times):
	-- a much smaller mesh in the EditableMesh memory budget, same look
	local vid, nid, cid, uid = table.create(nV), table.create(nV), table.create(nV), table.create(nV)
	local vmap, nmap, cmap, umap = {}, {}, {}, {}
	for i = 1, nV do
		local p, n, c = b.P[i], b.N[i], b.C[i]
		local pk = vector.create(floor(p.X * 256 + 0.5), floor(p.Y * 256 + 0.5), floor(p.Z * 256 + 0.5))
		local v0 = vmap[pk]
		if not v0 then
			v0 = em:AddVertex(p)
			vmap[pk] = v0
		end
		vid[i] = v0
		local nk = vector.create(floor(n.X * 128 + 0.5), floor(n.Y * 128 + 0.5), floor(n.Z * 128 + 0.5))
		local n0 = nmap[nk]
		if not n0 then
			n0 = em:AddNormal(n)
			nmap[nk] = n0
		end
		nid[i] = n0
		local ck = floor(c.R * 255 + 0.5) * 65536 + floor(c.G * 255 + 0.5) * 256 + floor(c.B * 255 + 0.5)
		local c0 = cmap[ck]
		if not c0 then
			c0 = em:AddColor(c, 1)
			cmap[ck] = c0
		end
		cid[i] = c0
		local ax, ay, az = abs(n.X), abs(n.Y), abs(n.Z)
		local u, v
		if ay >= ax and ay >= az then
			u, v = p.X, p.Z
		elseif ax >= az then
			u, v = p.Z, p.Y
		else
			u, v = p.X, p.Y
		end
		local uk = vector.create(floor(u * uvScale * 64 + 0.5), floor(v * uvScale * 64 + 0.5), 0)
		local u0 = umap[uk]
		if not u0 then
			u0 = em:AddUV(Vector2.new(u * uvScale, v * uvScale))
			umap[uk] = u0
		end
		uid[i] = u0
	end
	local T = b.T
	for t = 1, #T, 3 do
		local i, j, k = T[t], T[t + 1], T[t + 2]
		local f = em:AddTriangle(vid[i], vid[j], vid[k])
		em:SetFaceNormals(f, { nid[i], nid[j], nid[k] })
		em:SetFaceColors(f, { cid[i], cid[j], cid[k] })
		em:SetFaceUVs(f, { uid[i], uid[j], uid[k] })
	end
	local src: any = em
	local okF, fixed = pcall(function()
		return AssetService:CreateEditableMeshAsync(Content.fromObject(em), { FixedSize = true })
	end)
	if okF and fixed then
		pcall(function()
			em:Destroy()
		end)
		src = fixed
	end
	local okP, part = pcall(function()
		return AssetService:CreateMeshPartAsync(Content.fromObject(src), { CollisionFidelity = collision or Enum.CollisionFidelity.Box })
	end)
	if not okP or not part then
		warn("[FloraLibrary] mesh part failed: " .. tostring(part))
		return nil, centre
	end
	local mp = part :: MeshPart
	mp.Anchored = true
	mp.CanCollide = false
	mp.CanQuery = false
	mp.CanTouch = false
	mp.CastShadow = true
	mp.Material = material
	mp.Color = Color3.new(1, 1, 1)
	mp.Reflectance = 0
	mp:SetAttribute("MeshSize", mp.Size)
	mp:SetAttribute("Tris", #T // 3)
	return mp, centre
end

-- Recipes ----------------------------------------------------------------------------------------
-- Lod: "conifer" | "broadleaf" (K1, K2 clusters) | "rock" | "path" | "self" (clone of the full model)
local RECIPES = {
	{ Group = "core", Kind = "spruce", N = 4, Fn = buildSpruce, Mat = Enum.Material.Wood, UV = 0.4, FolMat = Enum.Material.Grass, Lod = "conifer" },
	{ Group = "core", Kind = "pine", N = 3, Fn = buildPine, Mat = Enum.Material.Wood, UV = 0.4, FolMat = Enum.Material.Grass, Lod = "broadleaf", K1 = 6, K2 = 2 },
	{ Group = "core", Kind = "oak", N = 3, Fn = buildOak, Mat = Enum.Material.Wood, UV = 0.35, Lod = "broadleaf", K1 = 7, K2 = 2 },
	{ Group = "core", Kind = "birch", N = 3, Fn = buildBirch, Mat = Enum.Material.Wood, UV = 0.25, Lod = "broadleaf", K1 = 6, K2 = 2 },
	{ Group = "core", Kind = "bush", N = 3, Fn = buildBush, Mat = Enum.Material.Wood, UV = 0.4, Lod = "none" }, -- near-only: no LOD meshes (saves mesh budget)
	{ Group = "core", Kind = "snag", N = 2, Fn = buildSnag, Mat = Enum.Material.Wood, UV = 0.4, Lod = "none" }, -- near-only
	{ Group = "core", Kind = "log", N = 2, Fn = buildLog, Mat = Enum.Material.Wood, UV = 0.4, Coll = Enum.CollisionFidelity.Box, Lod = "none" }, -- near-only
	{ Group = "core", Kind = "rock", N = 6, Rock = true, Shapes = { "boulder", "slab", "layered", "boulder", "standing", "slab" }, Mat = Enum.Material.Rock, UV = 0.5, Coll = Enum.CollisionFidelity.Hull, Lod = "rock" },
	{ Group = "core", Kind = "mossrock", N = 3, Rock = true, Mossy = true, Shapes = { "boulder", "slab", "layered" }, Mat = Enum.Material.Rock, UV = 0.5, Coll = Enum.CollisionFidelity.Hull, Lod = "rock" },
	{ Group = "Desert", Kind = "hoodoo", N = 3, Fn = buildHoodoo, Mat = Enum.Material.Sandstone, UV = 0.3, Coll = Enum.CollisionFidelity.Hull, Lod = "self" },
	{ Group = "Volcanic", Kind = "basalt", N = 3, Fn = buildBasalt, Mat = Enum.Material.Basalt, UV = 0.4, Coll = Enum.CollisionFidelity.Hull, Lod = "self" },
	{ Group = "Volcanic", Kind = "vent", N = 2, Fn = buildVent, Mat = Enum.Material.Basalt, UV = 0.3, Coll = Enum.CollisionFidelity.Hull, Lod = "self" },
	{ Group = "Ice", Kind = "icecrystal", N = 3, Fn = buildIceCrystal, Mat = Enum.Material.Ice, UV = 0.4, Coll = Enum.CollisionFidelity.Hull, Lod = "self" },
	{ Group = "Ice", Kind = "icerock", N = 3, Rock = true, Palette = "Ice", Shapes = { "boulder", "slab", "standing" }, Mat = Enum.Material.Rock, UV = 0.5, Coll = Enum.CollisionFidelity.Hull, Lod = "rock" },
	{ Group = "Hazy", Kind = "spire", N = 3, Rock = true, Palette = "Hazy", Shapes = { "spire", "spire", "layered" }, Mat = Enum.Material.Sandstone, UV = 0.4, Coll = Enum.CollisionFidelity.Hull, Lod = "rock" },
}

local function finishLod(mp: MeshPart?, name: string)
	if mp then
		mp.CastShadow = false
		mp.Name = name
	end
	return mp
end

local function buildOne(r, rng: Random, idx: number)
	local seed = rng:NextInteger(1, 2 ^ 30)
	local tb, fb, info
	if r.Rock then
		local shape = r.Shapes[(idx - 1) % #r.Shapes + 1]
		tb, fb, info = buildRockShape(seed, r.Mossy == true, shape, 2, r.Palette)
		info.Shape = shape
	else
		tb, fb, info = r.Fn(Random.new(seed))
	end
	local tpl = info or {}
	tpl.Kind = r.Kind
	tpl.Index = idx
	if tb and #tb.T > 0 then
		tpl.Trunk, tpl.TrunkC = bake(tb, r.Mat, r.UV, r.Coll)
	end
	if fb and #fb.T > 0 then
		tpl.Foliage, tpl.FolC = bake(fb, r.FolMat or Enum.Material.Grass, 0.3, nil)
	end
	-- lower-detail copies made from this very model
	tpl.Lod = {}
	local lrng = Random.new(seed + 7)
	local ok, err = pcall(function()
		if r.Lod == "conifer" then
			local tc = meanColour(tb)
			for level = 1, 2 do
				tpl.Lod[level] = finishLod(bake(lodConifer(fb, info, level, shade(tc, 0.9), lrng), Enum.Material.Grass, 0.3, nil), r.Kind .. "_lod" .. level)
				task.wait()
			end
		elseif r.Lod == "broadleaf" then
			local tc = meanColour(tb)
			for level = 1, 2 do
				local K = if level == 1 then r.K1 else r.K2
				tpl.Lod[level] = finishLod(bake(lodBroadleaf(fb, info, level, tc, K, lrng), Enum.Material.Grass, 0.3, nil), r.Kind .. "_lod" .. level)
				task.wait()
			end
		elseif r.Lod == "rock" then
			local lb = buildRockShape(seed, r.Mossy == true, info.Shape, 1, r.Palette)
			tpl.Lod[1] = finishLod(bake(lb, r.Mat, r.UV, nil), r.Kind .. "_lod1")
			local lb2 = buildRockShape(seed, r.Mossy == true, info.Shape, 0, r.Palette)
			tpl.Lod[2] = finishLod(bake(lb2, r.Mat, r.UV, nil), r.Kind .. "_lod2")
		elseif r.Lod == "path" then
			tpl.Lod[1] = finishLod(bake(lodPath(info, meanColour(tb)), r.Mat, r.UV, nil), r.Kind .. "_lod1")
			tpl.Lod[2] = tpl.Lod[1]
		elseif r.Lod == "self" and tpl.Trunk then
			local lp = tpl.Trunk:Clone()
			tpl.Lod[1] = finishLod(lp, r.Kind .. "_lod1")
			tpl.Lod[2] = tpl.Lod[1]
		end
	end)
	if not ok then
		warn("[FloraLibrary] lod " .. r.Kind .. ": " .. tostring(err))
	end
	return tpl
end

local pendingRepair: { any } = {}
local repairing = false
-- Kinds that came out short (mesh budget full at load) are rebuilt in the background once there is room.
local function repairLater()
	if repairing or #pendingRepair == 0 then
		return
	end
	repairing = true
	task.spawn(function()
		for round = 1, 6 do
			task.wait(6 + round * 4)
			for k = #pendingRepair, 1, -1 do
				local r = pendingRepair[k]
				local list = templates[r.Kind] or {}
				templates[r.Kind] = list
				local rng = Random.new(5501 + round * 31 + #list)
				local ok, res = pcall(buildOne, r, rng, #list + 1)
				if ok and res and (res.Trunk or res.Foliage) then
					table.insert(list, res)
				end
				if #list >= r.N then
					table.remove(pendingRepair, k)
				end
				task.wait()
			end
			if #pendingRepair == 0 then
				break
			end
		end
		repairing = false
	end)
end

local function buildGroup(group: string)
	if groupsBuilt[group] or groupsBusy[group] then
		return 0
	end
	groupsBusy[group] = true
	local rng = Random.new(90731 + #group * 101)
	local count = 0
	for _, r in ipairs(RECIPES) do
		if r.Group ~= group then
			continue
		end
		local list = {}
		templates[r.Kind] = list
		for i = 1, r.N do
			-- the shared EditableMesh budget can be momentarily full while the planet tiles bake:
			-- retry a few times (same seed, so the variant comes out identical)
			local st = rng:NextInteger(1, 2 ^ 30)
			for try = 1, 4 do
				local ok, res = pcall(buildOne, r, Random.new(st), i)
				if ok and res and (res.Trunk or res.Foliage) then
					table.insert(list, res)
					count += 1
					break
				elseif not ok then
					warn("[FloraLibrary] " .. r.Kind .. ": " .. tostring(res))
					break
				end
				task.wait(0.5 * try)
			end
			task.wait()
		end
		if #list < r.N then
			table.insert(pendingRepair, r)
		end
	end
	groupsBuilt[group] = true
	groupsBusy[group] = false
	repairLater()
	return count
end

function FloraLibrary.Init()
	if started then
		return
	end
	started = true
	-- QA hook: script.ShowcaseHook:Invoke(baseCFrame, kinds?) lays out every model and its LODs
	pcall(function()
		local hook = Instance.new("BindableFunction")
		hook.Name = "ShowcaseHook"
		hook.OnInvoke = function(base: CFrame, kinds: any, groups: any)
			if groups then
				for _, g in ipairs(groups) do
					buildGroup(g)
				end
			end
			local old = workspace:FindFirstChild("FloraShowcase")
			if old then
				old:Destroy()
			end
			if base then
				FloraLibrary.Showcase(base, kinds)
			end
			local tris = {}
			for kind, l in pairs(templates) do
				local t = l[1]
				if t then
					tris[kind] = tostring(((t.Trunk and t.Trunk:GetAttribute("Tris")) or 0) + ((t.Foliage and t.Foliage:GetAttribute("Tris")) or 0))
						.. "/" .. tostring(t.Lod and t.Lod[1] and t.Lod[1]:GetAttribute("Tris"))
						.. "/" .. tostring(t.Lod and t.Lod[2] and t.Lod[2]:GetAttribute("Tris"))
						.. " x" .. #l
				end
			end
			return tris, FloraLibrary.BuildSeconds
		end
		hook.Parent = script
	end)
	task.spawn(function()
		local t0 = os.clock()
		-- the other world types' objects are small: build them first, while the mesh memory budget is free
		for _, g in ipairs({ "Desert", "Volcanic", "Ice", "Hazy" }) do
			buildGroup(g)
		end
		local count = buildGroup("core")
		FloraLibrary.Ready = (count or 0) > 0
		FloraLibrary.LodReady = FloraLibrary.Ready
		FloraLibrary.BuildSeconds = os.clock() - t0
	end)
end

-- Builds the extra objects for a world type ("Desert", "Volcanic", "Ice", "Hazy") in the background.
function FloraLibrary.EnsureGroup(group: string)
	if groupsBuilt[group] or groupsBusy[group] then
		return
	end
	local any = false
	for _, r in ipairs(RECIPES) do
		if r.Group == group then
			any = true
			break
		end
	end
	if not any then
		groupsBuilt[group] = true
		return
	end
	task.spawn(buildGroup, group)
end

function FloraLibrary.Has(kind: string): boolean
	local l = templates[kind]
	return l ~= nil and #l > 0
end

function FloraLibrary.GetTemplates()
	return templates
end

local function pickTemplate(list, rng: Random, variant: number?)
	if variant then
		return list[clamp(floor(variant * #list) + 1, 1, #list)]
	end
	return list[rng:NextInteger(1, #list)]
end

-- Places a low-detail copy (level 1 or 2) of one variant. variant: 0..1 roll (same as Place's opts.Variant
-- so near and far draw the same model). scale: number or Vector3 (rocks). No collider.
function FloraLibrary.PlaceLod(kind: string, level: number, rng: Random, base: CFrame, scale: any, parent: Instance, tint: Color3?, variant: number?): boolean
	local list = templates[kind]
	if not list or #list == 0 then
		return false
	end
	local tpl = pickTemplate(list, rng, variant)
	local src = tpl.Lod and (tpl.Lod[level] or tpl.Lod[1])
	if not src then
		return false
	end
	local sv: Vector3 = if typeof(scale) == "Vector3" then scale else Vector3.one * scale
	local p = src:Clone()
	p.Size = src.Size * sv
	p.CFrame = base
	if tint then
		p.Color = tint
	end
	p.Parent = parent
	return true
end

-- Places one model. base: CFrame at the foot of the model (Y = up). scale: uniform, or a Vector3
-- for rocks. opts.Tint colours the foliage (or the rock); opts.TrunkTint the bark; opts.Collide adds an
-- invisible trunk collider; opts.Variant (0..1) picks the variant. Returns the template used (nil if none).
function FloraLibrary.Place(kind: string, rng: Random, base: CFrame, scale: any, parent: Instance, opts: any?)
	local list = templates[kind]
	if not list or #list == 0 then
		return nil
	end
	local o = opts or {}
	local tpl = pickTemplate(list, rng, o.Variant)
	local sv: Vector3 = if typeof(scale) == "Vector3" then scale else Vector3.one * scale
	local treeKind = tpl.TrunkR ~= nil and kind ~= "log"
	local function put(src: MeshPart?, centre: Vector3?, tint: Color3?)
		if not src then
			return
		end
		local p = src:Clone()
		p.Size = src.Size * sv
		if FloraLibrary.ORIGIN_KEPT or not centre then
			p.CFrame = base
			if centre then
				-- mesh keeps its build origin (the plant's base); remember where its visual middle is
				p:SetAttribute("VisCentre", centre * sv)
			end
		else
			p.CFrame = base * CFrame.new(centre * sv)
		end
		if tint then
			p.Color = tint
		end
		if o.Collide and not treeKind then
			p.CanCollide = true
			p.CanQuery = true
		end
		p.Parent = parent
	end
	put(tpl.Trunk, tpl.TrunkC, o.TrunkTint or (if tpl.Foliage then nil else o.Tint))
	put(tpl.Foliage, tpl.FolC, o.Tint)
	if o.Collide and treeKind then
		local h = tpl.H * (if kind == "snag" then 0.9 else 0.55) * sv.Y
		local d = tpl.TrunkR * 2 * sv.X
		local c = Instance.new("Part")
		c.Name = "TrunkCollider"
		c.Shape = Enum.PartType.Cylinder
		c.Anchored = true
		c.Transparency = 1
		c.CanCollide = true
		c.CanQuery = true
		c.CanTouch = false
		c.CastShadow = false
		c.Size = Vector3.new(h, d, d)
		c.CFrame = base * CFrame.new(0, h * 0.5, 0) * CFrame.Angles(0, 0, pi / 2)
		c.Parent = parent
	end
	return tpl
end

-- Dev/QA: lays out every template (full row, then LOD 1 and LOD 2 rows behind it) at `base`.
function FloraLibrary.Showcase(base: CFrame, kinds: { string }?, parent: Instance?)
	local f = Instance.new("Folder")
	f.Name = "FloraShowcase"
	local rng = Random.new(1)
	local x = 0
	local list = kinds or { "spruce", "pine", "oak", "birch", "bush", "snag", "log", "rock", "mossrock", "hoodoo", "basalt", "vent", "icecrystal", "icerock", "spire" }
	for _, kind in ipairs(list) do
		local l = templates[kind]
		if not l then
			continue
		end
		for i, tpl in ipairs(l) do
			local isRock = tpl.Radius == 1
			local w = if isRock then 7 else (tpl.CrownR or tpl.Radius or tpl.Length or 3)
			local s: any = if isRock then Vector3.new(6, 6, 6) else 1
			x += max(w, 3) + 3
			local v = (i - 0.5) / #l
			FloraLibrary.Place(kind, rng, base * CFrame.new(x, 0, 0), s, f, { Variant = v })
			FloraLibrary.PlaceLod(kind, 1, rng, base * CFrame.new(x, 0, 70), s, f, nil, v)
			FloraLibrary.PlaceLod(kind, 2, rng, base * CFrame.new(x, 0, 140), s, f, nil, v)
			x += max(w, 3) + 3
		end
	end
	f.Parent = parent or workspace
	return f
end

return FloraLibrary

