--!strict
-- WeatherController.luau
-- Live weather on Earth-like worlds, from WeatherSystem (Shared). Every 0.2 s the weather at the
-- camera's spot is sampled and smoothed (a front or a shower arrives over tens of seconds), and:
--   * rain (slanted by the wind, fast streaks), sleet, snow (drifting flakes, blowing sideways in
--     a blizzard) and hail fall around the camera, with splashes on the ground
--   * fog, mist and the grey veil of heavy rain or snow: camera-facing unlit sheets at increasing
--     depths whose opacities add up to real exponential extinction (visibility in studs)
--   * lightning in thunderstorms: branched bolts from the cloud base, sky flashes, and thunder that
--     arrives late by the distance over the speed of sound
--   * the light: AtmosphereController reads GetLight() (direct sun through the clouds from the cloud
--     field, grey overcast skylight, lightning flash); the sky dome turns grey under an overcast
--     (AtmosphereScatterRenderer.SetWeather); StarRenderer hides the sun behind thick cloud
--   * wet ground darkens in rain and dries out afterwards; rain sound follows the intensity
-- Forced weather for testing: workspace attribute "WeatherOverride" (WeatherSystem.PRESET_ORDER).
-- QA: workspace.ClientWeather.WeatherQA:Invoke() returns the live state.

local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local WeatherController = {}

local clamp, max, min, exp, sqrt = math.clamp, math.max, math.min, math.exp, math.sqrt

local SAMPLE_INTERVAL = 0.2
-- Precipitation is drawn by three nested boxes around the camera: one emitter can only make about
-- 400 particles a second, and spread over one big box that was too thin to see. Near layers give
-- the crisp drops, the far layer the grey sheets in the distance.
local PRECIP_LAYERS = {
	{ W = 36, H = 18, RainSize = 3.2, SnowSize = 0.32 },
	{ W = 80, H = 38, RainSize = 4.6, SnowSize = 0.42 },
	{ W = 160, H = 72, RainSize = 7.5, SnowSize = 0.55 },
}
local MAX_RATE = 400 -- particles/s an emitter really makes
-- uploaded textures (EditableImage content does not render on ParticleEmitters)
local TEX_RAIN = "rbxassetid://115424873365728" -- soft-edged sheet of motion-blurred streaks
local TEX_DROP = "rbxassetid://121420577616557" -- one streak
local TEX_SPLASH = "rbxassetid://89786072328601"
local TEX_FLAKE = "rbxassetid://131973941265616"
local RAIN_VT = 48 -- studs/s: fall speed (terminal velocity, a little above real for the streak look)
local SNOW_VT = 5
local SOUND_SPEED = 1225 -- studs/s (343 m/s at ~0.28 m per stud)
-- depths (studs); many thin slices so the line where each one cuts into the ground stays invisible;
-- the last stays in front of the sky dome
local FOG_SHEETS = { 4, 6, 9, 12, 16, 21, 27, 34, 42, 52, 64, 80, 100, 125, 160, 210, 270, 330 }
local MAX_VIS = 20000

local registry: any = nil
local planetMath: any = nil
local W: any = nil
local audio: any = nil
local cloudField: any = nil
local scatter: any = nil

local folder: Folder? = nil
local precipParts: { Part } = {}
local groundPart: Part? = nil
local rainEms: { ParticleEmitter } = {}
local snowEms: { ParticleEmitter } = {}
local hailEms: { ParticleEmitter } = {}
local splashEm: ParticleEmitter? = nil
local fogParts: { Part } = {}
local fogShown = false
-- smoothed state
local cur = {
	Active = 0, -- 0..1 weather applies here (Earth-like world, low enough)
	Cover = 0,
	Precip = 0,
	Storm = 0,
	Fog = 0,
	Snow = 0, -- share of the precipitation that is snow (0 rain .. 1 snow; sleet in between)
	Hail = 0,
	Gust = 0,
	SunK = 1,
	Overcast = 0,
	Dark = 0,
	Wet = 0,
	Flash = 0,
}
local target: any = nil
local lastSample = -1e9
local stateName = "None"
local bodyNow: any = nil
local up = Vector3.yAxis
local groundDist = 0
local camGroundPos = Vector3.zero
local underCloud = 1
local nextStrike = 0
local flashT = -1e9
local flashPeak = 0
local boltUntil = 0 -- a visible channel is lit until then (it outshines the rain veil)
local enabled = true

local function smoothstep(e0: number, e1: number, x: number): number
	local t = clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

------------------------------------------------------------------------------------------------
-- Build
------------------------------------------------------------------------------------------------
local function makePart(name: string, size: Vector3): Part
	local p = Instance.new("Part")
	p.Name = name
	p.Anchored = true
	p.CanCollide = false
	p.CanQuery = false
	p.CanTouch = false
	p.CastShadow = false
	p.Transparency = 1
	p.Size = size
	p.CFrame = CFrame.new(0, -95000, 0)
	p.Parent = folder
	return p
end

local function emitter(parent: Part, props: { [string]: any }): ParticleEmitter
	local e = Instance.new("ParticleEmitter")
	e.Rate = 0
	e.Enabled = false
	e.Shape = Enum.ParticleEmitterShape.Box
	e.ShapeStyle = Enum.ParticleEmitterShapeStyle.Volume
	e.ShapeInOut = Enum.ParticleEmitterShapeInOut.Outward
	e.LockedToPart = false
	for k, v in pairs(props) do
		(e :: any)[k] = v
	end
	e.Parent = parent
	return e
end

local function build()
	if folder then
		return
	end
	local f = Instance.new("Folder")
	f.Name = "ClientWeather"
	f.Parent = workspace
	folder = f
	groundPart = makePart("WxGround", Vector3.new(80, 0.5, 80))
	local gp = groundPart :: Part

	for i, L in ipairs(PRECIP_LAYERS) do
		local rp = makePart("WxPrecip" .. i, Vector3.new(L.W, 1, L.W))
		precipParts[i] = rp
		-- rain: camera-facing streak sheets (the streaks stay upright on screen)
		local fallT = L.H / RAIN_VT
		rainEms[i] = emitter(rp, {
			Name = "Rain",
			Texture = if i == 1 then TEX_DROP else TEX_RAIN,
			Color = ColorSequence.new(Color3.fromRGB(205, 215, 228)),
			Size = NumberSequence.new(if i == 1 then L.RainSize * 0.6 else L.RainSize),
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1),
				NumberSequenceKeypoint.new(0.12, if i == 1 then 0.55 else 0.72),
				NumberSequenceKeypoint.new(0.85, if i == 1 then 0.55 else 0.72),
				NumberSequenceKeypoint.new(1, 1),
			}),
			Lifetime = NumberRange.new(fallT * 1.5, fallT * 1.7),
			Speed = NumberRange.new(RAIN_VT * 0.95, RAIN_VT * 1.05),
			SpreadAngle = Vector2.new(1.5, 1.5),
			Orientation = Enum.ParticleOrientation.FacingCamera,
			EmissionDirection = Enum.NormalId.Bottom,
			LightInfluence = 0.6,
			LightEmission = 0.1,
		})
		hailEms[i] = emitter(rp, {
			Name = "Hail",
			Texture = TEX_FLAKE,
			Color = ColorSequence.new(Color3.fromRGB(236, 240, 246)),
			Size = NumberSequence.new(0.22 + 0.12 * i),
			Transparency = NumberSequence.new(0.1),
			Lifetime = NumberRange.new(L.H / 60 * 1.6, L.H / 60 * 1.8),
			Speed = NumberRange.new(55, 65),
			SpreadAngle = Vector2.new(3, 3),
			EmissionDirection = Enum.NormalId.Bottom,
			LightInfluence = 0.9,
		})
		-- snow starts lower (it falls slowly) and lives long enough to reach the ground
		local snowT = L.H * 0.55 / SNOW_VT
		snowEms[i] = emitter(rp, {
			Name = "Snow",
			Texture = TEX_FLAKE,
			Color = ColorSequence.new(Color3.fromRGB(250, 252, 255)),
			Size = NumberSequence.new({
				NumberSequenceKeypoint.new(0, L.SnowSize, L.SnowSize * 0.4),
				NumberSequenceKeypoint.new(1, L.SnowSize, L.SnowSize * 0.4),
			}),
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1),
				NumberSequenceKeypoint.new(0.08, 0.05),
				NumberSequenceKeypoint.new(0.9, 0.05),
				NumberSequenceKeypoint.new(1, 1),
			}),
			Lifetime = NumberRange.new(snowT * 1.4, snowT * 1.8),
			Speed = NumberRange.new(SNOW_VT * 0.7, SNOW_VT * 1.2),
			SpreadAngle = Vector2.new(30, 30),
			Rotation = NumberRange.new(0, 360),
			RotSpeed = NumberRange.new(-90, 90),
			EmissionDirection = Enum.NormalId.Bottom,
			LightInfluence = 0.8,
			WindAffectsDrag = true,
			Drag = 1.2,
		})
	end

	splashEm = emitter(gp, {
		Name = "Splash",
		Texture = TEX_SPLASH,
		Color = ColorSequence.new(Color3.fromRGB(214, 222, 232)),
		Size = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.3), NumberSequenceKeypoint.new(1, 1.0) }),
		Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.35), NumberSequenceKeypoint.new(1, 1) }),
		Lifetime = NumberRange.new(0.18, 0.3),
		Speed = NumberRange.new(0.5, 1.5),
		SpreadAngle = Vector2.new(20, 20),
		EmissionDirection = Enum.NormalId.Top,
		LightInfluence = 0.7,
		Rotation = NumberRange.new(-10, 10),
	})

	for i = 1, #FOG_SHEETS do
		local p = makePart("WxFog" .. i, Vector3.new(4, 4, 0.05))
		p.Material = Enum.Material.Neon
		fogParts[i] = p
	end

	local qa = Instance.new("BindableFunction")
	qa.Name = "WeatherQA"
	qa.OnInvoke = function()
		return WeatherController.GetState()
	end
	qa.Parent = f
end

------------------------------------------------------------------------------------------------
-- Sampling
------------------------------------------------------------------------------------------------
local function bodyFrame(body: any): CFrame
	return if typeof(body.WorldCF) == "CFrame" then body.WorldCF else CFrame.new(body.Center)
end

local function sample(camPos: Vector3)
	target = nil
	bodyNow = nil
	if not registry or not W or not enabled then
		return
	end
	local okB, body = pcall(registry.GetNearestBody, camPos, false)
	if not okB or type(body) ~= "table" or not W.IsEnabled(body) then
		return
	end
	local cf = bodyFrame(body)
	local lp = cf:PointToObjectSpace(camPos)
	local dist = lp.Magnitude
	if dist < 1 then
		return
	end
	local dl = lp / dist
	local rawR: number = body.Radius
	if planetMath and planetMath.SampleRawRadius then
		local ok, r = pcall(planetMath.SampleRawRadius, body, dl)
		if ok and type(r) == "number" then
			rawR = r
		end
	end
	local seaR: number = body.OceanRadius or body.Radius
	local surfR = max(rawR, if body.HasOcean then seaR else rawR)
	groundDist = dist - surfR
	up = cf:VectorToWorldSpace(dl)
	camGroundPos = camPos - up * groundDist
	local sunUp = up:Dot(Lighting:GetSunDirection())
	local okS, s = pcall(W.Sample, body, dl, workspace:GetServerTimeNow(), { SunUp = sunUp, ElevStuds = rawR - seaR })
	if not okS then
		warn("[Weather] " .. tostring(s))
		return
	end
	bodyNow = body
	target = s
	-- the weather near the ground fades out above the cloud deck (and with it the sky effects)
	local R: number = body.Radius
	local atmoH = max((body.OuterAtmosphere or (R * 1.08)) - R, 40)
	local deck = min(max(36, R * 0.068), atmoH * 0.16)
	underCloud = 1 - smoothstep(deck * 0.9, deck * 1.6, groundDist)
	target.Active = 1 - smoothstep(deck * 2, deck * 4, groundDist)
end

------------------------------------------------------------------------------------------------
-- Lightning
------------------------------------------------------------------------------------------------
local function boltPoints(a: Vector3, b: Vector3, rough: number, depth: number, rng: Random): { Vector3 }
	local pts = { a, b }
	for _ = 1, depth do
		local nxt = { pts[1] }
		for i = 1, #pts - 1 do
			local p, q = pts[i], pts[i + 1]
			local m = (p + q) / 2
			local seg = (q - p).Magnitude
			local off = Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-1, 1), rng:NextNumber(-1, 1)) * seg * rough
			table.insert(nxt, m + off)
			table.insert(nxt, q)
		end
		pts = nxt
	end
	return pts
end

local function drawBolt(pts: { Vector3 }, width: number, parent: Instance, bright: number)
	for i = 1, #pts - 1 do
		local p, q = pts[i], pts[i + 1]
		local len = (q - p).Magnitude
		if len > 0.01 then
			local seg = Instance.new("Part")
			seg.Anchored = true
			seg.CanCollide = false
			seg.CanQuery = false
			seg.CanTouch = false
			seg.CastShadow = false
			seg.Material = Enum.Material.Neon
			seg.Color = Color3.fromRGB(216, 222, 255):Lerp(Color3.new(1, 1, 1), bright)
			seg.Size = Vector3.new(width, width, len + width * 0.5)
			seg.CFrame = CFrame.lookAt((p + q) / 2, q)
			seg.Parent = parent
		end
	end
end

local function strike(camPos: Vector3, stormK: number, aim: boolean?, qaHold: number?)
	local body = bodyNow
	if not body or not folder then
		return
	end
	local rng = Random.new()
	local cf = bodyFrame(body)
	local center: Vector3 = body.Center or cf.Position
	-- strike spot: a random place 250-4000 studs away (closer ones rarer)
	local dist = 250 + 3750 * rng:NextNumber() ^ 1.6
	local ang = rng:NextNumber(0, math.pi * 2)
	local e1 = up:Cross(Vector3.xAxis)
	if e1.Magnitude < 0.1 then
		e1 = up:Cross(Vector3.zAxis)
	end
	e1 = e1.Unit
	local e2 = up:Cross(e1)
	local horiz = (e1 * math.cos(ang) + e2 * math.sin(ang)) * dist
	local cam0 = workspace.CurrentCamera
	if aim and cam0 then
		-- QA: a cloud-to-ground bolt in front of the camera
		local lk = cam0.CFrame.LookVector
		lk = lk - up * lk:Dot(up)
		if lk.Magnitude > 0.05 then
			horiz = lk.Unit * 420
		end
	end
	local dirW = (camGroundPos + horiz - center).Unit
	local dl = cf:VectorToObjectSpace(dirW)
	local gR: number = body.Radius
	if planetMath and planetMath.SampleRawRadius then
		local ok, r = pcall(planetMath.SampleRawRadius, body, dl)
		if ok and type(r) == "number" then
			gR = max(r, if body.HasOcean then (body.OceanRadius or r) else r)
		end
	end
	local groundPt = center + dirW * gR
	local R: number = body.Radius
	local atmoH = max((body.OuterAtmosphere or (R * 1.08)) - R, 40)
	local deck = min(max(36, R * 0.068), atmoH * 0.16)
	local cloudPt = center + dirW * (gR + deck * 0.9) + (e1 * rng:NextNumber(-1, 1) + e2 * rng:NextNumber(-1, 1)) * deck * 0.25
	local cg = aim or rng:NextNumber() < 0.55 -- cloud-to-ground, else an in-cloud flash (no visible channel)
	local trueDist = (groundPt - camPos).Magnitude
	local near01 = clamp(1 - trueDist / 4500, 0, 1)
	if cg then
		-- drawn scaled toward the camera (homothety: same on screen) so it sits in front of the sky dome
		local k = min(1, 700 / max(trueDist, 1))
		local function S(p: Vector3): Vector3
			return camPos + (p - camPos) * k
		end
		local main = boltPoints(S(cloudPt), S(groundPt), 0.22, 6, rng)
		local model = Instance.new("Model")
		model.Name = "Bolt"
		local width = max(0.5, 3.4 * k) * (0.8 + 0.4 * rng:NextNumber())
		boltUntil = os.clock() + (qaHold or 0.45)
		drawBolt(main, width, model, 1)
		-- branches
		for _ = 1, rng:NextInteger(2, 5) do
			local i0 = rng:NextInteger(2, math.max(2, #main // 2))
			local a = main[i0]
			local dirB = ((main[#main] - a).Unit + Vector3.new(rng:NextNumber(-1, 1), rng:NextNumber(-0.2, 0.3), rng:NextNumber(-1, 1)) * 0.9).Unit
			local b = a + dirB * (main[1] - main[#main]).Magnitude * rng:NextNumber(0.12, 0.3)
			drawBolt(boltPoints(a, b, 0.3, 4, rng), width * 0.5, model, 0.4)
		end
		model.Parent = folder
		-- return strokes: the channel flickers 2-4 times over ~0.4 s
		task.spawn(function()
			local strokes = rng:NextInteger(2, 4)
			for s = 1, strokes do
				for _, d in ipairs(model:GetChildren()) do
					(d :: BasePart).Transparency = 0
				end
				task.wait(0.05 + rng:NextNumber() * 0.04)
				if s < strokes then
					for _, d in ipairs(model:GetChildren()) do
						(d :: BasePart).Transparency = 0.85
					end
					task.wait(0.04 + rng:NextNumber() * 0.1)
				end
			end
			if qaHold then
				task.wait(qaHold)
			end
			model:Destroy()
		end)
	end
	-- the sky lights up (more for close and cloud-to-ground strokes)
	flashT = os.clock()
	flashPeak = clamp((0.35 + 0.65 * near01) * (if cg then 1 else 0.55) * (0.6 + 0.4 * stormK), 0, 1)
	-- thunder arrives later: distance over the speed of sound
	if audio and audio.PlayThunder then
		task.delay(trueDist / SOUND_SPEED, function()
			pcall(audio.PlayThunder, clamp(trueDist / 4500, 0, 1))
		end)
	end
end

------------------------------------------------------------------------------------------------
-- Wet ground
------------------------------------------------------------------------------------------------
local WET_MATS = {
	Enum.Material.Grass, Enum.Material.LeafyGrass, Enum.Material.Ground, Enum.Material.Mud,
	Enum.Material.Sand, Enum.Material.Rock, Enum.Material.Sandstone, Enum.Material.Slate,
	Enum.Material.Limestone, Enum.Material.Basalt, Enum.Material.Cobblestone, Enum.Material.Pavement,
}
local baseCol: { [Enum.Material]: Color3 } = {}
local setCol: { [Enum.Material]: Color3 } = {}
local appliedWet = 0
local lastWetApply = 0
local function applyWet(force: boolean?)
	local terrain = workspace.Terrain
	local k = cur.Wet
	if not force and math.abs(k - appliedWet) < 0.03 then
		return
	end
	appliedWet = k
	for _, m in ipairs(WET_MATS) do
		local ok, c = pcall(terrain.GetMaterialColor, terrain, m)
		if ok then
			-- someone else (the terrain palette) set a new colour: that is the new dry colour
			local mine = setCol[m]
			if not mine or (math.abs(mine.R - c.R) + math.abs(mine.G - c.G) + math.abs(mine.B - c.B)) > 0.01 then
				baseCol[m] = c
			end
			local b = baseCol[m] or c
			-- wet ground is darker (water fills the pores) and a touch more saturated
			local d = 1 - 0.3 * k
			local nc = Color3.new(b.R * d, b.G * d, b.B * (d + 0.02 * k))
			pcall(terrain.SetMaterialColor, terrain, m, nc)
			setCol[m] = nc
		end
	end
end

------------------------------------------------------------------------------------------------
-- Per frame
------------------------------------------------------------------------------------------------
local function approach(a: number, b: number, rate: number, dt: number): number
	return a + (b - a) * (1 - exp(-rate * dt))
end

local function fogColour(): Color3
	local sl = if scatter and scatter.GetSurfaceLighting then scatter.GetSurfaceLighting() else nil
	local c = Color3.fromRGB(150, 156, 164)
	if sl and sl.ZenithRGB and sl.HorizonSunRGB then
		local h: Color3 = sl.HorizonSunRGB:Lerp(sl.HorizonAntiRGB, 0.5)
		local z: Color3 = sl.ZenithRGB
		local mix = h:Lerp(z, 0.3)
		local lum = mix.R * 0.3 + mix.G * 0.59 + mix.B * 0.11
		-- fog and rain veils are lit by the whole (grey) sky: mostly grey, a little of the sky's hue
		local g = clamp(lum * 1.15, 0.015, 0.95)
		c = Color3.new(g, g, g):Lerp(mix, 0.22)
	end
	local dk = 1 - 0.45 * cur.Dark
	return Color3.new(c.R * dk, c.G * dk, c.B * dk)
end

local function updateFog(visibility: number)
	local cam = workspace.CurrentCamera
	if not cam or #fogParts == 0 then
		return
	end
	if visibility >= MAX_VIS * 0.95 then
		if fogShown then
			for _, p in ipairs(fogParts) do
				p.Transparency = 1
				p.CFrame = CFrame.new(0, -95000, 0)
			end
			fogShown = false
		end
		return
	end
	fogShown = true
	local ccf = cam.CFrame
	local vp = cam.ViewportSize
	local tanY = math.tan(math.rad(cam.FieldOfView) * 0.5)
	local aspect = if vp.Y > 0 then vp.X / vp.Y else 1.8
	local col = fogColour()
	-- lightning lights up the murk too
	if cur.Flash > 0.01 then
		col = col:Lerp(Color3.fromRGB(200, 206, 230), cur.Flash * 0.6)
	end
	local prev = 0
	for i, d in ipairs(FOG_SHEETS) do
		local p = fogParts[i]
		-- each sheet holds the extinction of the slab of air in front of it
		local a = 1 - exp(-(d - prev) / max(visibility, 1) * 3)
		if os.clock() < boltUntil then
			-- the channel is far brighter than the murk: the veil barely dims it
			a *= 0.3
		end
		prev = d
		local hgt = 2 * d * tanY * 1.2
		p.Size = Vector3.new(hgt * aspect, hgt, 0.05)
		p.CFrame = ccf * CFrame.new(0, 0, -d)
		p.Color = col
		p.Transparency = 1 - clamp(a, 0, 0.97)
	end
end

local function onRender(dt: number)
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local now = os.clock()
	if now - lastSample > SAMPLE_INTERVAL then
		lastSample = now
		sample(camPos)
	end
	local s = target
	local act = if s then s.Active else 0
	cur.Active = approach(cur.Active, act, 1.5, dt)
	-- a front or shower takes tens of seconds to arrive; forced weather settles in a few seconds
	local rate = if s and s.Forced then 0.8 else 0.12
	local tc = if s then s.Cover else 0
	local tp = if s then s.Precip * underCloud else 0
	cur.Cover = approach(cur.Cover, tc, rate, dt)
	cur.Precip = approach(cur.Precip, tp, rate, dt)
	cur.Storm = approach(cur.Storm, if s then s.Storm else 0, rate, dt)
	cur.Fog = approach(cur.Fog, if s then s.Fog else 0, rate * 0.6, dt)
	cur.Gust = approach(cur.Gust, if s then s.Gust else 0, rate, dt)
	local snowT = 0
	local hailT = 0
	if s then
		if s.Kind == "Snow" then
			snowT = 1
		elseif s.Kind == "Sleet" then
			snowT = 0.5
		elseif s.Kind == "Hail" then
			hailT = 1
		end
	end
	cur.Snow = approach(cur.Snow, snowT, 0.3, dt)
	cur.Hail = approach(cur.Hail, hailT, 0.5, dt)
	-- sunlight through the actual clouds overhead (the near cloud field), else from the cover
	local sunK = 1 - 0.9 * cur.Cover ^ 3
	if cloudField and cloudField.GetSunTransmit then
		local ok, v = pcall(cloudField.GetSunTransmit)
		if ok and type(v) == "number" then
			sunK = min(v, 1 - 0.6 * cur.Cover ^ 4)
		end
	end
	cur.SunK = approach(cur.SunK, 1 - (1 - sunK) * cur.Active, 2.5, dt)
	cur.Overcast = smoothstep(0.55, 1, cur.Cover) * cur.Active * underCloud
	-- snow clouds hold ice, not big drops, and the falling snow scatters light: a blizzard is a bright
	-- grey-white murk, not the slate dark of a rain storm
	cur.Dark = clamp(cur.Overcast * (0.25 + 0.75 * max(cur.Precip * (1 - 0.6 * cur.Snow), cur.Storm)), 0, 1)
	-- wet ground: soaks in a minute of steady rain, dries over a few minutes (faster in sunshine)
	local rainNow = cur.Precip * (1 - cur.Snow) * cur.Active
	if rainNow > 0.05 then
		cur.Wet = min(1, cur.Wet + dt * rainNow / 40)
	else
		cur.Wet = max(0, cur.Wet - dt * (0.002 + 0.006 * cur.SunK))
	end
	if now - lastWetApply > 1 then
		lastWetApply = now
		applyWet(false)
	end

	-- lightning
	if cur.Storm > 0.15 and cur.Active > 0.5 and bodyNow then
		if nextStrike == 0 then
			nextStrike = now + 2 + math.random() * 6
		elseif now > nextStrike or workspace:GetAttribute("WxStrikeQA") then
			-- (QA: set workspace attribute WxStrikeQA to true, or to a number of seconds to hold the bolt,
			-- to force a strike in front of the camera)
			local qa = workspace:GetAttribute("WxStrikeQA")
			workspace:SetAttribute("WxStrikeQA", nil)
			strike(camPos, cur.Storm, qa ~= nil, if type(qa) == "number" then qa else nil)
			-- mean interval 6 s in a strong storm, ~30 s at its edge
			local mean = 6 / clamp(cur.Storm, 0.2, 1)
			nextStrike = now + mean * (-math.log(max(math.random(), 0.05))) + 0.6
		end
	else
		nextStrike = 0
	end
	local ft = now - flashT
	cur.Flash = if ft < 0.6 then flashPeak * (exp(-ft * 9) + 0.5 * exp(-((ft - 0.18) / 0.05) ^ 2)) else 0

	-- precipitation emitters
	local wind = workspace.GlobalWind
	local windT = wind - up * wind:Dot(up)
	local precipVis = cur.Precip * cur.Active
	local gp, spe = groundPart, splashEm
	if gp and spe then
		if precipVis > 0.01 then
			local snowK = cur.Snow
			-- fall direction: straight down plus the wind (rain slants, snow blows sideways)
			local gust = 1 + cur.Gust
			local vRain = -up * RAIN_VT + windT * 0.9 * gust
			local fall = vRain.Unit
			local right = fall:Cross(Vector3.xAxis)
			if right.Magnitude < 0.1 then
				right = fall:Cross(Vector3.zAxis)
			end
			right = right.Unit
			local fwd = right:Cross(fall)
			local lead = cam.CFrame.LookVector
			lead = lead - up * lead:Dot(up)
			-- density: light drizzle is a few drops, a downpour fills every layer
			local k = precipVis ^ 0.85
			for i, L in ipairs(PRECIP_LAYERS) do
				local rp = precipParts[i]
				local re, se, he = rainEms[i], snowEms[i], hailEms[i]
				if rp and re and se and he then
					-- the box sits upwind and up the fall line, a little ahead of where the camera looks
					local h = L.H * (1 - snowK) + L.H * 0.55 * snowK
					local fallT = h / (RAIN_VT * (1 - snowK) + SNOW_VT * snowK)
					local pos = camPos + up * h - windT * gust * fallT * (0.9 * (1 - snowK) + 1.0 * snowK)
						+ lead * (L.W * 0.3)
					-- emitter's -Y along the fall direction
					rp.CFrame = CFrame.fromMatrix(pos, right, -fall, -fwd)
					local rr = MAX_RATE * k * (1 - snowK) * (1 - cur.Hail * 0.5)
					if math.abs(re.Rate - rr) > 2 then
						re.Rate = rr
					end
					re.Enabled = rr > 1
					se.Acceleration = -up * (SNOW_VT * 1.2)
					local sr = MAX_RATE * k * snowK
					if math.abs(se.Rate - sr) > 2 then
						se.Rate = sr
					end
					se.Enabled = sr > 1
					he.Acceleration = -up * 40
					local hr = MAX_RATE * 0.8 * k * cur.Hail
					he.Rate = hr
					he.Enabled = hr > 1
				end
			end
			-- splashes on the ground around the camera (only near the ground)
			local nearG = 1 - smoothstep(15, 70, groundDist)
			local tg = right - up * right:Dot(up)
			if tg.Magnitude < 0.05 then
				tg = fwd - up * fwd:Dot(up)
			end
			local gpos = camGroundPos + up * 0.3 + lead * 15
			gp.CFrame = CFrame.lookAt(gpos, gpos + tg.Unit, up)
			local spr = MAX_RATE * k * (1 - snowK) * nearG
			spe.Rate = spr
			spe.Enabled = spr > 1
		else
			for i = 1, #PRECIP_LAYERS do
				if rainEms[i] then
					rainEms[i].Enabled = false
					snowEms[i].Enabled = false
					hailEms[i].Enabled = false
				end
			end
			spe.Enabled = false
		end
	end

	-- visibility: fog (thickest near the ground) and the veil of rain/snow
	local vis = MAX_VIS
	local fogK = cur.Fog * cur.Active * (1 - smoothstep(60, 180, groundDist))
	if fogK > 0.01 then
		vis = min(vis, 2800 * exp(-3.3 * fogK)) -- dense fog ~100 studs
	end
	if precipVis > 0.01 then
		local pv = if cur.Snow > 0.5 then 2600 * exp(-2.9 * precipVis) else 6000 * exp(-2.1 * precipVis)
		vis = min(vis, pv / (1 + 0.8 * cur.Gust * cur.Snow))
	end
	updateFog(vis)

	-- sky dome
	if scatter and scatter.SetWeather then
		pcall(scatter.SetWeather, if bodyNow then bodyNow.Id else nil, cur.Overcast, cur.Dark)
	end
	if cloudField and cloudField.SetShade then
		-- the puffs are self-lit: dim them by hand under an overcast or a storm (only below the deck)
		local below = 1 - smoothstep(1200, 2600, groundDist)
		pcall(cloudField.SetShade, (cur.Dark * 0.6 + (1 - cur.SunK) * cur.Overcast * 0.25) * cur.Active * below)
	end
	-- rain on the roof of the world
	if audio and audio.SetRain then
		pcall(audio.SetRain, clamp(precipVis * (1 - cur.Snow * 0.85) * 1.2, 0, 1))
	end

	workspace:SetAttribute("WeatherName", if cur.Active > 0.5 and s then s.Name else "None")
	stateName = if s then s.Name else "None"
end

------------------------------------------------------------------------------------------------
-- Public
------------------------------------------------------------------------------------------------
-- Lighting changes for AtmosphereController
--   SunK: share of direct sunlight getting through the clouds (0..1)
--   Overcast: grey diffuse skylight (0..1), Dark: rain-cloud darkness (0..1), Flash: lightning (0..1)
function WeatherController.GetLight(): (number, number, number, number)
	return cur.SunK, cur.Overcast, cur.Dark, cur.Flash
end

function WeatherController.GetState(): { [string]: any }
	local s = target
	return {
		Name = stateName,
		Active = cur.Active,
		Cover = cur.Cover,
		Precip = cur.Precip,
		Storm = cur.Storm,
		Fog = cur.Fog,
		Snow = cur.Snow,
		Hail = cur.Hail,
		SunK = cur.SunK,
		Overcast = cur.Overcast,
		Dark = cur.Dark,
		Wet = cur.Wet,
		Gust = cur.Gust,
		GroundDist = groundDist,
		UnderCloud = underCloud,
		TempC = if s then s.TempK - 273.15 else nil,
		Pressure = if s then s.Pressure else nil,
		Front = if s then s.Front else nil,
		Conv = if s then s.Conv else nil,
		Kind = if s then s.Kind else nil,
		Forced = if s then s.Forced else nil,
		Override = if W then W.GetOverride() else nil,
	}
end

function WeatherController.SetOverride(name: string?)
	workspace:SetAttribute("WeatherOverride", if name == "Auto" then nil else name)
	lastSample = -1e9
end

function WeatherController.SetEnabled(on: boolean)
	enabled = on
end

function WeatherController.Init(deps: { [string]: any })
	registry = deps.PlanetRegistry
	planetMath = deps.SphericalPlanetMath
	audio = deps.AudioController
	cloudField = deps.VolumetricCloudField
	scatter = deps.AtmosphereScatterRenderer
	local RS = game:GetService("ReplicatedStorage")
	W = require(RS:WaitForChild("Shared"):WaitForChild("WeatherSystem") :: ModuleScript)
	build()
	local lightingSvc = game:GetService("Lighting")
	RunService:BindToRenderStep("WeatherStep", Enum.RenderPriority.Camera.Value + 6, function(dt: number)
		if lightingSvc:GetAttribute("GalaxyMapOpen") then return end
		local ok, err = pcall(onRender, dt)
		if not ok then
			warn("[Weather] " .. tostring(err))
		end
	end)
end

return WeatherController

