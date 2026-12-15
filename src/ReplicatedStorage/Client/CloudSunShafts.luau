--!strict
-- CloudSunShafts.luau
-- Crepuscular rays: shafts of sunlit air streaming past the edges of near cumulus clouds.
--
-- Light that grazes a cloud's silhouette keeps going in the sun's direction, and the hazy air it
-- crosses scatters a little of it toward the viewer, so a bright shaft appears in the air beside
-- and below the cloud (never on the cloud itself). The shafts are parallel in the world, so in
-- perspective they fan out from the sun or converge toward the antisolar point on their own.
--
-- How it is drawn:
--   * Each shaft is an invisible card carrying an unlit SurfaceGui image (a soft, slightly streaky
--     beam that fades in at the cloud edge and out toward the ground), like the cloud puffs. The
--     card's long axis follows the light direction and it turns about that axis to face the camera.
--   * Strength follows physics: Henyey-Greenstein forward scattering (strong looking toward the sun,
--     faint with the sun behind you), a lower sun means a longer hazy path and warmer light, and the
--     shafts fade with the cloud field's own visibility (field hand-off, terrain hiding, cloud life).
--   * Cards farther than NEAR_TRUE are drawn scaled toward the camera on the same line of sight with
--     the same distance mapping as the puffs, so they sort with the clouds in front of the sky dome.
--     A uniform scale about the camera leaves the shaft's look on screen unchanged.

local M = {}

-- ===== Settings you can tune =====
local STRENGTH = 0.3 -- peak opacity of one shaft (looking toward the sun through hazy air)
local SHAFTS_PER_CLOUD = 6
local MAX_CLOUDS = 14 -- nearest clouds that cast shafts
local MAX_LEN = 4200 -- studs, longest shaft (they also stop at the ground)
local HG_G = 0.72 -- forward-scattering asymmetry of the haze (0.7-0.8 for aerosols)
-- ==================================

local NEAR_TRUE = 120
local DRAW_MAX = 330
local DRAW_FALLOFF = 2600
local TEX_W, TEX_H = 128, 32
local PARK = CFrame.new(0, -95000, 0)

local clamp, min, max, exp, sqrt = math.clamp, math.min, math.max, math.exp, math.sqrt
local cos, sin, noise = math.cos, math.sin, math.noise

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

type Card = { Part: Part, Label: ImageLabel, LastT: number, LastSize: Vector3? }

local folder: Folder? = nil
local image: EditableImage? = nil
local cards: { Card } = {}
local used = 0
local ready = false
local moveParts: { BasePart } = {}
local moveCFs: { CFrame } = {}

local function buildImage(ei: EditableImage)
	local buf = buffer.create(TEX_W * TEX_H * 4)
	for y = 0, TEX_H - 1 do
		local v = (y + 0.5) / TEX_H * 2 - 1 -- across the shaft
		for x = 0, TEX_W - 1 do
			local u = (x + 0.5) / TEX_W -- along the shaft, 0 = cloud edge
			-- soft cross-section with a few faint lengthwise streaks; the beam widens a little with
			-- distance (the sun is not a point: penumbra)
			local w = 1 + u * 0.35
			local prof = exp(-((v / w) * 1.9) ^ 2)
			local streak = 0.72 + 0.28 * (noise(v * 5.3, 0.37, 1.7) + 0.5) + 0.12 * noise(v * 13.1, u * 2.2, 4.1)
			local along = smoothstep(0, 0.07, u) * (1 - u) ^ 1.5
			local a = clamp(prof * streak * along, 0, 1)
			local o = (y * TEX_W + x) * 4
			buffer.writeu8(buf, o, 255)
			buffer.writeu8(buf, o + 1, 255)
			buffer.writeu8(buf, o + 2, 255)
			buffer.writeu8(buf, o + 3, math.floor(a * 255 + 0.5))
		end
	end
	ei:WritePixelsBuffer(Vector2.zero, Vector2.new(TEX_W, TEX_H), buf)
end

function M.Init(parent: Instance)
	if folder then
		return
	end
	local ok, ei = pcall(function()
		return game:GetService("AssetService"):CreateEditableImage({ Size = Vector2.new(TEX_W, TEX_H) })
	end)
	if not ok or not ei then
		warn("[CloudSunShafts] no EditableImage budget; sun shafts disabled")
		return
	end
	image = ei
	local f = Instance.new("Folder")
	f.Name = "SunShafts"
	f.Parent = parent
	folder = f
	task.spawn(function()
		buildImage(ei)
		ready = true
	end)
end

local function getCard(i: number): Card?
	local c = cards[i]
	if c then
		return c
	end
	if not folder or not image then
		return nil
	end
	local p = Instance.new("Part")
	p.Name = "SunShaft"
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Transparency = 1
	p.Size = Vector3.new(4, 1, 0.05)
	p.CFrame = PARK
	local g = Instance.new("SurfaceGui")
	g.Face = Enum.NormalId.Back
	g.LightInfluence = 0
	g.Brightness = 1.6
	g.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	g.CanvasSize = Vector2.new(256, 32)
	g.ResetOnSpawn = false
	g.Adornee = p
	local l = Instance.new("ImageLabel")
	l.Size = UDim2.fromScale(1, 1)
	l.BackgroundTransparency = 1
	l.BorderSizePixel = 0
	l.ImageContent = Content.fromObject(image :: EditableImage)
	l.ImageTransparency = 1
	l.Parent = g
	g.Parent = p
	p.Parent = folder
	c = { Part = p, Label = l, LastT = 1 }
	cards[i] = c
	return c
end

-- clouds: { { Pos = Vector3 (base centre, world), Up = Vector3, W = number, H = number, A = number (0..1), Key = number } }
-- groundR: planet surface radius, centre: planet centre (world)
local scatterMod: any = nil
local registryMod: any = nil
local triedMods = false
-- surface lighting of the planet the camera is in (sun colour after the air) and its air parameters
local function atmoLookup(): (any, any)
	if not triedMods then
		triedMods = true
		local RS = game:GetService("ReplicatedStorage")
		local c = RS:FindFirstChild("Client")
		local m = c and c:FindFirstChild("AtmosphereScatterRenderer")
		if m then
			local ok, r = pcall(require, m)
			if ok then scatterMod = r end
		end
		local sh = RS:FindFirstChild("Shared")
		local rm = sh and sh:FindFirstChild("PlanetRegistry")
		if rm then
			local ok, r = pcall(require, rm)
			if ok then registryMod = r end
		end
	end
	local sl = scatterMod and scatterMod.GetSurfaceLighting and scatterMod.GetSurfaceLighting()
	if not sl or not registryMod or not registryMod.Bodies then
		return nil, nil
	end
	local body = registryMod.Bodies[sl.BodyId]
	local P = body and body.AtmosphereParams
	if not (P and P.MieBeta and P.RayleighBeta) then
		return nil, nil
	end
	return sl, P
end

function M.Update(camPos: Vector3, clouds: { any }, sunDir: Vector3?, light: Color3, fieldAlpha: number, centre: Vector3, groundR: number?)
	if not ready or not folder then
		return
	end
	local n = 0
	if sunDir and fieldAlpha > 0.01 then
		local camUp = (camPos - centre).Unit
		local sunEl = sunDir:Dot(camUp)
		-- daytime only; strongest with the sun low (long hazy path), gone at night
		local dayK = smoothstep(-0.02, 0.08, sunEl) * (1 - 0.45 * smoothstep(0.35, 0.9, sunEl))
		if dayK > 0.01 then
			local L = -sunDir -- light travel direction
			-- basis across the light direction
			local e1 = L:Cross(camUp)
			if e1.Magnitude < 0.05 then
				e1 = L:Cross(Vector3.xAxis)
			end
			e1 = e1.Unit
			local e2 = e1:Cross(L).Unit
			-- warm the light with a low sun, and lift it so it reads as glowing air
			local lm = max(light.R, light.G, light.B, 0.05)
			local warm = smoothstep(0.35, 0.0, sunEl)
			local lr = min(1, light.R / lm * (0.95 + 0.05 * warm))
			local lg = min(1, light.G / lm * (0.93 - 0.08 * warm))
			local lb = min(1, light.B / lm * (0.88 - 0.25 * warm))
			local col = Color3.new(lr, lg, lb)
			-- Real colour: the star's own light after its path through this planet's air (white at
			-- noon, gold to red with a low sun, tinted by the star's spectrum), scattered by the haze
			-- (neutral) plus a trace of air (bluish). Hazy, dusty or thick air gives stronger shafts.
			local hazeK = 1
			local sl, P = atmoLookup()
			if sl and P then
				local mb, rb = P.MieBeta, P.RayleighBeta
				local sr, sg, sb = sl.SunRGB.R, sl.SunRGB.G, sl.SunRGB.B
				local cr = sr * (mb.X + 0.05 * rb.X)
				local cg = sg * (mb.Y + 0.05 * rb.Y)
				local cb = sb * (mb.Z + 0.05 * rb.Z)
				local cm = max(cr, cg, cb, 1e-6)
				-- slightly lifted toward white: the eye reads the brightest shafts as near-white
				col = Color3.new(min(1, cr / cm * 0.85 + 0.15), min(1, cg / cm * 0.85 + 0.15), min(1, cb / cm * 0.85 + 0.15))
				local pScale = clamp(max(P.SurfacePressureAtm or 1, 0.04) ^ 0.34, 0.35, 2.2)
				local mieTau = (mb.X + mb.Y + mb.Z) / 3 * pScale
				hazeK = clamp(sqrt(mieTau / 0.025), 0.5, 1.8)
				-- light dimmed by the long path also makes dimmer shafts
				hazeK *= clamp(0.35 + 0.65 * (sl.SunTransmittance or 1) / 0.8, 0.35, 1)
			end
			-- nearest clouds first
			local order = {}
			for _, c in ipairs(clouds) do
				order[#order + 1] = { C = c, D = (c.Pos - camPos).Magnitude }
			end
			table.sort(order, function(a, b)
				return a.D < b.D
			end)
			local g2 = HG_G * HG_G
			for oi = 1, min(#order, MAX_CLOUDS) do
				local c = order[oi].C
				if c.A > 0.02 then
					local mid = c.Pos + c.Up * (c.H * 0.45)
					local rad = c.W * 0.5
					local rng = Random.new(c.Key)
					for s = 1, SHAFTS_PER_CLOUD do
						-- a point just outside the cloud's silhouette as seen from the sun, mostly on the
						-- sides and underside of the cloud (light skimming its flanks and base)
						local th = (s - 1) / SHAFTS_PER_CLOUD * 2 * math.pi + rng:NextNumber() * 0.9
						local rr = rad * (1.02 + rng:NextNumber() * 0.12)
						local start = mid + (e1 * cos(th) + e2 * sin(th)) * rr
						-- length: until the shaft reaches the ground (or MAX_LEN)
						local len = MAX_LEN * (0.6 + 0.4 * rng:NextNumber())
						if groundR then
							local h = (start - centre).Magnitude - groundR
							local down = -L:Dot((start - centre).Unit) -- > 0: light goes downward
							if down > 0.02 then
								len = min(len, max(h, 0) / down * 1.05)
							end
						end
						local width = 1.5 * (c.W * (0.22 + rng:NextNumber() * 0.3) ) -- 1.5x wider: broad beams (user, 2026-12-13)
						if len > width * 2 then
							local centreP = start + L * (len * 0.5)
							local v = centreP - camPos
							local dist = v.Magnitude
							if dist > 1 then
								local vu = v / dist
								-- forward scattering toward the viewer: angle between the light's travel
								-- direction and the direction from the air to the camera
								local mu = L:Dot(-vu)
								local hg = (1 - g2) / (1 + g2 - 2 * HG_G * mu) ^ 1.5
								local hgN = hg / ((1 - g2) / (1 - HG_G) ^ 3) -- 1 looking straight at the sun
								local scatter = 0.08 + 0.92 * hgN ^ 0.55
								-- seen end-on a shaft is a blob: fade when the view runs along it
								local side = smoothstep(0.985, 0.9, math.abs(vu:Dot(L)))
								-- inside the shaft volume: fade instead of covering the screen
								local near = smoothstep(width * 0.6, width * 2.5, (camPos - start - L * clamp((camPos - start):Dot(L), 0, len)).Magnitude)
								-- shafts are a view from inside the air: seen from above the cloud they read as stray streaks
								local aboveK = 1
								if groundR then
									local camAlt = (camPos - centre).Magnitude - groundR
									local cloudTop = (mid - centre).Magnitude - groundR + (c.H or 0) * 0.5
									aboveK = 1 - smoothstep(cloudTop - 50, cloudTop + 250, camAlt)
								end
								local a = STRENGTH * dayK * c.A * fieldAlpha * scatter * side * near * aboveK * hazeK
								if a > 0.004 then
									n += 1
									local card = getCard(n)
									if not card then
										break
									end
									-- draw distance like the puffs (keeps sort order with the clouds)
									local dd = dist
									if dist > NEAR_TRUE then
										dd = NEAR_TRUE + (DRAW_MAX - NEAR_TRUE) * (1 - exp(-(dist - NEAR_TRUE) / DRAW_FALLOFF))
									end
									local k = min(1, dd / dist, (DRAW_MAX + 40) / (dist + len * 0.5))
									local drawP = camPos + v * k
									-- card: X along the light, Z toward the camera
									local toCam = -(vu - L * vu:Dot(L))
									if toCam.Magnitude < 1e-3 then
										toCam = e1
									end
									toCam = toCam.Unit
									local y = toCam:Cross(L)
									moveParts[n] = card.Part
									moveCFs[n] = CFrame.fromMatrix(drawP, L, y, toCam)
									local sz = Vector3.new(len * k, width * k, 0.05)
									local ls = card.LastSize
									if not ls or math.abs(ls.X - sz.X) > ls.X * 0.02 or math.abs(ls.Y - sz.Y) > ls.Y * 0.02 then
										card.Part.Size = sz
										card.LastSize = sz
									end
									local tr = 1 - min(a, 0.85)
									if math.abs(tr - card.LastT) > 0.005 then
										card.Label.ImageTransparency = tr
										card.LastT = tr
									end
									card.Label.ImageColor3 = col
								end
							end
						end
					end
				end
			end
		end
	end
	-- park the cards not used this frame
	for j = n + 1, used do
		local card = cards[j]
		if card then
			moveParts[j] = card.Part
			moveCFs[j] = PARK
			if card.LastT < 1 then
				card.Label.ImageTransparency = 1
				card.LastT = 1
			end
		end
	end
	local total = max(n, used)
	used = n
	for j = total + 1, #moveParts do
		moveParts[j] = nil
		moveCFs[j] = nil
	end
	if total > 0 then
		workspace:BulkMoveTo(moveParts, moveCFs, Enum.BulkMoveMode.FireCFrameChanged)
	end
end

function M.GetCount(): number
	return used
end

return M

