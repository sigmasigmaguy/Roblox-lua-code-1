--!strict
-- ShipDownwash: the jet blast under a hovering ship, like a helicopter's rotor wash.
--  * over water: a dimple and fast outward ripples on the live sea (OceanWaveRenderer), a low sheet
--    of spray racing outward and a mist cloud rolling away from it
--  * over land: dust / sand / snow powder blown out in a ring (by the ground's material), bits of
--    grass and leaves, the terrain's grass blades thrashing (GlobalWind gust via PlanetWind), and
--    trees and bushes leaning away from the blast
-- Strength fades with the height above the surface (gone ~85 studs up, about 3 hull widths), when
-- the ship is parked, and when it flies past fast.

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local M = {}

local RANGE = 85 -- studs between the hull's belly and the surface where the blast still reaches
local HULL_HALF = 6 -- hull centre to belly
local CAM_RANGE = 900 -- ships further from the camera than this get no effects
local MAX_SHIPS = 2
local G_VIS = 30 -- visual gravity for droplets and grit (studs/s^2)
local SMOKE = "rbxasset://textures/particles/smoke_main.dds"

local registry: any = nil
local Ocean: any = nil
local Wind: any = nil
local started = false
local folder: Folder? = nil

local function smoothstep(e0: number, e1: number, x: number): number
	local t = math.clamp((x - e0) / (e1 - e0), 0, 1)
	return t * t * (3 - 2 * t)
end

------------------------------------------------------------------------------------------------
-- What the ground throws up, by terrain material: dust colour, dust amount, grit colour, grit
-- amount (grit = grass clippings, sand grains, snow flecks)
------------------------------------------------------------------------------------------------
-- Colours come from the planet's own terrain palette (SphericalVoxelTerrainStreamer recolours every
-- material per world: red sand on a scorched world, black basalt on a lava world), so the dust always
-- matches the ground it comes off. DustFrom: the material whose colour the dust takes (grass throws
-- up soil, not green dust). Embers: molten ground throws glowing sparks.
type Kick = { Dust: Color3, DustK: number, Grit: Color3, GritK: number, Embers: number? }
type KickDef = { DustK: number, GritK: number, DustFrom: Enum.Material?, Embers: number? }
local Mat = Enum.Material
local KICK_DEF: { [Enum.Material]: KickDef } = {
	[Mat.Grass] = { DustK = 0.5, GritK = 1, DustFrom = Mat.Ground },
	[Mat.LeafyGrass] = { DustK = 0.5, GritK = 1, DustFrom = Mat.Ground },
	[Mat.Sand] = { DustK = 1, GritK = 0.6 },
	[Mat.Snow] = { DustK = 1, GritK = 0.7 },
	[Mat.Glacier] = { DustK = 0.5, GritK = 0.3 },
	[Mat.Ice] = { DustK = 0.35, GritK = 0.2 },
	-- (Salt is drawn as wet sand on beaches: wet sand barely blows)
	[Mat.Salt] = { DustK = 0.12, GritK = 0.2 },
	[Mat.Ground] = { DustK = 0.75, GritK = 0.4 },
	[Mat.Mud] = { DustK = 0.15, GritK = 0.3 },
	[Mat.Sandstone] = { DustK = 0.7, GritK = 0.35 },
	[Mat.Limestone] = { DustK = 0.45, GritK = 0.2 },
	[Mat.Slate] = { DustK = 0.25, GritK = 0.15 },
	[Mat.Rock] = { DustK = 0.25, GritK = 0.15 },
	[Mat.Basalt] = { DustK = 0.45, GritK = 0.25 },
	-- lava fields: ash and glowing sparks
	[Mat.CrackedLava] = { DustK = 0.7, GritK = 0.2, DustFrom = Mat.Basalt, Embers = 1 },
}
local KICK_DEF_OTHER: KickDef = { DustK = 0.25, GritK = 0.15 }
local AIRBORNE = Color3.fromRGB(205, 200, 192)
local function kickFor(mat: Enum.Material, partColor: Color3?): Kick
	local def = KICK_DEF[mat] or KICK_DEF_OTHER
	local terrain = workspace.Terrain
	local base: Color3 = partColor or Color3.fromRGB(150, 144, 136)
	local dustBase = base
	if not partColor then
		local ok, c = pcall(terrain.GetMaterialColor, terrain, mat)
		if ok and typeof(c) == "Color3" then
			base = c
		end
		dustBase = base
		if def.DustFrom then
			local ok2, c2 = pcall(terrain.GetMaterialColor, terrain, def.DustFrom)
			if ok2 and typeof(c2) == "Color3" then
				dustBase = c2
			end
		end
	end
	-- fine dust in the air looks paler and greyer than the ground it came from
	return {
		Dust = dustBase:Lerp(AIRBORNE, 0.3),
		DustK = def.DustK,
		Grit = base,
		GritK = def.GritK,
		Embers = def.Embers,
	}
end
local KICK_DEFAULT: Kick = { Dust = Color3.fromRGB(150, 144, 136), DustK = 0.25, Grit = Color3.fromRGB(120, 116, 110), GritK = 0.15 }

------------------------------------------------------------------------------------------------
-- Emitters (one rig per ship)
------------------------------------------------------------------------------------------------
-- Each effect is a group of emitters, one per attachment around a ring, so the blast throws
-- material out evenly all the way round (a part's own Cylinder shape only emitted from two sides)
type Group = { ParticleEmitter }
type Rig = {
	Host: Part, -- invisible marker at the surface under the ship
	Ring: { Attachment }, -- around the rim, Y axis pointing outward and a little up
	Flat: { Attachment }, -- inside the rim, Y axis straight up (foam lying on the water)
	Radius: number,
	Spray: Group,
	Mist: Group,
	Foam: Group,
	Dust: Group,
	Grit: Group,
	Embers: Group,
	S: number, -- smoothed strength
}
local N_RING = 12
local rigs: { [Model]: Rig } = {}

local function ns(...: number): NumberSequence
	local a = { ... }
	local kp = {}
	for i = 1, #a, 2 do
		table.insert(kp, NumberSequenceKeypoint.new(a[i], a[i + 1]))
	end
	return NumberSequence.new(kp)
end

-- one template emitter, cloned onto every attachment of a ring
local function template(name: string): ParticleEmitter
	local pe = Instance.new("ParticleEmitter")
	pe.Name = name
	pe.EmissionDirection = Enum.NormalId.Top
	pe.Texture = SMOKE
	pe.Rate = 0
	pe.LightInfluence = 1
	pe.Rotation = NumberRange.new(0, 360)
	return pe
end
local function spread(tpl: ParticleEmitter, atts: { Attachment }): Group
	local g = {}
	for _, a in ipairs(atts) do
		local pe = tpl:Clone()
		pe.Parent = a
		table.insert(g, pe)
	end
	tpl:Destroy()
	return g
end
local RING_TILT = math.rad(18) -- how far above the surface the outflow leaves
-- place the attachments for a ring of the given radius (host-local; host Y = surface up)
local function layoutRing(r: Rig, radius: number)
	r.Radius = radius
	for i, a in ipairs(r.Ring) do
		local th = (i - 1) / N_RING * 2 * math.pi
		local out = Vector3.new(math.cos(th), 0, math.sin(th))
		local dir = (out * math.cos(RING_TILT) + Vector3.yAxis * math.sin(RING_TILT)).Unit
		local right = dir:Cross(out:Cross(Vector3.yAxis)).Unit
		a.CFrame = CFrame.fromMatrix(out * radius, right, dir)
	end
	for i, a in ipairs(r.Flat) do
		local th = (i - 0.5) / N_RING * 2 * math.pi
		a.CFrame = CFrame.new(Vector3.new(math.cos(th), 0, math.sin(th)) * radius * 0.75)
	end
end

local function newRig(): Rig
	local host = Instance.new("Part")
	host.Name = "DownwashRing"
	host.Anchored = true
	host.CanCollide = false
	host.CanQuery = false
	host.CanTouch = false
	host.CastShadow = false
	host.Transparency = 1
	host.Size = Vector3.new(1, 0.4, 1)
	host.CFrame = CFrame.new(0, -1e6, 0)
	local ring, flat = {}, {}
	for i = 1, N_RING do
		local a = Instance.new("Attachment")
		a.Name = "Ring" .. i
		a.Parent = host
		table.insert(ring, a)
		local f = Instance.new("Attachment")
		f.Name = "Flat" .. i
		f.Parent = host
		table.insert(flat, f)
	end

	-- water: a low, wide fan of fine droplets blasted outward all round, raining back
	local spray = template("Spray")
	spray.Lifetime = NumberRange.new(0.6, 1.3)
	spray.Speed = NumberRange.new(34, 62)
	-- 12 jets 30 degrees apart: spread sideways enough to close the gaps
	spray.SpreadAngle = Vector2.new(17, 14)
	spray.Drag = 2.4
	-- small: big soft particles read as cotton-wool puffs instead of droplets
	spray.Size = ns(0, 0.3, 0.3, 0.9, 1, 1.5)
	spray.Transparency = ns(0, 0.25, 0.6, 0.55, 1, 1)
	spray.Color = ColorSequence.new(Color3.fromRGB(236, 243, 247))
	spray.RotSpeed = NumberRange.new(-40, 40)

	-- mist rolling away from the blast and lifting
	local mist = template("Mist")
	mist.Lifetime = NumberRange.new(1.8, 3.4)
	mist.Speed = NumberRange.new(14, 26)
	mist.SpreadAngle = Vector2.new(17, 20)
	mist.Drag = 1.1
	mist.Size = ns(0, 5, 0.4, 14, 1, 24)
	mist.Transparency = ns(0, 0.76, 0.3, 0.7, 1, 1)
	mist.Color = ColorSequence.new(Color3.fromRGB(232, 240, 245))
	mist.RotSpeed = NumberRange.new(-15, 15)
	-- mostly self-lit: under the ship they are in its shadow and its cyan lights tint them
	mist.LightInfluence = 0.35
	mist.Brightness = 1.8
	mist.LightEmission = 0.1
	-- drawn in front of the sea sheet's own sorting
	mist.ZOffset = 4
	spray.ZOffset = 4
	spray.LightInfluence = 0.35
	spray.Brightness = 1.8
	spray.LightEmission = 0.15

	-- water: churned white water lying flat on the sea, spreading as it ages (flat because the
	-- particles face across their velocity, which is straight up and tiny)
	local foam = template("Foam")
	foam.Orientation = Enum.ParticleOrientation.VelocityPerpendicular
	foam.Lifetime = NumberRange.new(1.2, 2.2)
	foam.Speed = NumberRange.new(0.3, 0.6)
	foam.SpreadAngle = Vector2.new(0, 0)
	-- a ring of white water with the calmer, pressed-down patch left clear in the middle
	foam.Size = ns(0, 3, 0.5, 8, 1, 12)
	foam.Transparency = ns(0, 0.55, 0.4, 0.65, 1, 1)
	foam.Color = ColorSequence.new(Color3.fromRGB(232, 240, 242))
	foam.RotSpeed = NumberRange.new(-25, 25)
	foam.LightInfluence = 0.6
	foam.Brightness = 1.4
	foam.ZOffset = 2

	-- land: dust / sand / snow powder
	local dust = template("Dust")
	dust.Lifetime = NumberRange.new(1.6, 3.2)
	dust.Speed = NumberRange.new(16, 34)
	dust.SpreadAngle = Vector2.new(17, 20)
	dust.Drag = 1.3
	dust.Size = ns(0, 4, 0.4, 12, 1, 22)
	dust.Transparency = ns(0, 0.2, 0.35, 0.25, 1, 1)
	dust.RotSpeed = NumberRange.new(-20, 20)
	-- the dust is mostly in the ship's shadow: let some of the sky light through so it still reads
	dust.LightInfluence = 0.35
	dust.Brightness = 1.6

	-- land: grit (grass clippings, sand grains, snow flecks): small, fast, falling
	local grit = template("Grit")
	grit.Lifetime = NumberRange.new(0.5, 1.2)
	grit.Speed = NumberRange.new(22, 44)
	grit.SpreadAngle = Vector2.new(17, 25)
	grit.Drag = 1.6
	grit.Size = ns(0, 0.6, 1, 0.4)
	grit.Transparency = ns(0, 0, 0.8, 0.1, 1, 1)
	grit.RotSpeed = NumberRange.new(-400, 400)
	grit.LightInfluence = 0.6

	-- molten ground: glowing sparks torn off the lava, carried up by the hot air
	local embers = template("Embers")
	embers.Lifetime = NumberRange.new(0.8, 1.8)
	embers.Speed = NumberRange.new(20, 46)
	embers.SpreadAngle = Vector2.new(17, 30)
	embers.Drag = 1.4
	embers.Size = ns(0, 0.9, 0.6, 0.55, 1, 0.15)
	embers.Transparency = ns(0, 0, 0.7, 0.2, 1, 1)
	embers.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 214, 120)),
		ColorSequenceKeypoint.new(0.4, Color3.fromRGB(255, 120, 30)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(150, 30, 10)),
	})
	embers.LightEmission = 1
	embers.LightInfluence = 0
	embers.Brightness = 3
	embers.Texture = "rbxasset://textures/particles/sparkles_main.dds"
	embers.RotSpeed = NumberRange.new(-200, 200)

	local r: Rig = {
		Host = host,
		Ring = ring,
		Flat = flat,
		Radius = 0,
		Spray = spread(spray, ring),
		Mist = spread(mist, ring),
		Foam = spread(foam, flat),
		Dust = spread(dust, ring),
		Grit = spread(grit, ring),
		Embers = spread(embers, ring),
		S = 0,
	}
	layoutRing(r, 10)
	host.Parent = folder
	return r
end

-- Writing Rate every frame restarts the emitter's clock and it never emits: only write real changes.
-- total = particles per second for the whole ring
local function setRate(g: Group, total: number)
	local v = total / #g
	for _, pe in ipairs(g) do
		local cur = pe.Rate
		if v < 0.2 then
			if cur ~= 0 then
				pe.Rate = 0
			end
		elseif cur == 0 or math.abs(v - cur) > math.max(0.4, cur * 0.12) then
			pe.Rate = v
		end
	end
end
local function setAccel(g: Group, v: Vector3)
	for _, pe in ipairs(g) do
		if (pe.Acceleration - v).Magnitude > 0.3 then
			pe.Acceleration = v
		end
	end
end
local lastCol: { [ParticleEmitter]: Color3 } = setmetatable({}, { __mode = "k" }) :: any
local function setColor(g: Group, c: Color3)
	for _, pe in ipairs(g) do
		if lastCol[pe] ~= c then
			lastCol[pe] = c
			pe.Color = ColorSequence.new(c)
		end
	end
end

local function rigOff(r: Rig)
	setRate(r.Spray, 0)
	setRate(r.Mist, 0)
	setRate(r.Foam, 0)
	setRate(r.Dust, 0)
	setRate(r.Grit, 0)
	setRate(r.Embers, 0)
end

------------------------------------------------------------------------------------------------
-- Finding the surface under a ship
------------------------------------------------------------------------------------------------
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = false
local lastFilter = 0
local EXCLUDE_NAMES = {
	"PlayerShips", "ClientOcean", "ClientClouds", "ClientCloudField", "ClimateEffects", "ClientPulseWarpField",
	"ClientCloudPassMist", "AtmosphereHorizonBackdrop", "ClientStar", "ClientForest", "ClientSurfaceProps",
	"ClientShipWash", "DownwashQAShips",
}
local function refreshFilter()
	local list = {}
	for _, c in ipairs(workspace:GetChildren()) do
		if table.find(EXCLUDE_NAMES, c.Name) then
			table.insert(list, c)
		end
	end
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character then
			table.insert(list, p.Character)
		end
	end
	rayParams.FilterDescendantsInstances = list
end

type Surface = {
	Point: Vector3,
	Up: Vector3,
	Height: number, -- belly above the surface
	Water: boolean,
	Kick: Kick,
}

local function findSurface(pos: Vector3): Surface?
	if not registry or not registry.GetNearestPlanet then
		return nil
	end
	local ok, body, surfDist = pcall(registry.GetNearestPlanet, pos)
	if not ok or not body or not body.IsSpherical or not surfDist or surfDist > RANGE + 400 then
		return nil
	end
	local C: Vector3 = body.Center or (if typeof(body.WorldCF) == "CFrame" then body.WorldCF.Position else nil)
	if typeof(C) ~= "Vector3" then
		return nil
	end
	local rel = pos - C
	if rel.Magnitude < 1 then
		return nil
	end
	local up = rel.Unit
	local reach = RANGE + HULL_HALF + 10
	local hit = workspace:Raycast(pos, -up * reach, rayParams)
	-- the live sea is a drawn sheet, not voxels: ask it for the water height here
	local seaPt: Vector3? = nil
	if body.HasOcean and Ocean and Ocean.SampleHeight then
		local okS, h = pcall(Ocean.SampleHeight, pos)
		if okS and typeof(h) == "number" then
			seaPt = C + up * ((body.OceanRadius or body.Radius) + h)
		end
	end
	if seaPt and (not hit or (seaPt - hit.Position):Dot(up) > -0.2) then
		local hgt = (pos - seaPt):Dot(up) - HULL_HALF
		if hgt > -HULL_HALF and hgt < RANGE then
			return { Point = seaPt, Up = up, Height = math.max(hgt, 0), Water = true, Kick = KICK_DEFAULT }
		end
		return nil
	end
	if not hit then
		return nil
	end
	local hgt = math.max((pos - hit.Position):Dot(up) - HULL_HALF, 0)
	if hit.Material == Mat.Water then
		return { Point = hit.Position, Up = up, Height = hgt, Water = true, Kick = KICK_DEFAULT }
	end
	local inst = hit.Instance
	local kick: Kick
	if inst and inst:IsA("BasePart") and inst ~= workspace.Terrain then
		-- far ground tiles and props: their own colour
		kick = kickFor(hit.Material, inst.Color)
	else
		kick = kickFor(hit.Material, nil)
	end
	-- on a lava world (Planet Generator climate) all the ground is hot enough to shed sparks, not
	-- just the open lava cracks
	local climate = body.Climate
	if climate and typeof(climate.TempK) == "number" then
		local heat = smoothstep(800, 1300, climate.TempK)
		if heat > (kick.Embers or 0) then
			kick.Embers = heat
		end
		-- hot rock dust is pale ash, not dark basalt powder
		if heat > 0 then
			kick.Dust = kick.Dust:Lerp(Color3.fromRGB(150, 142, 135), 0.45 * heat)
		end
	end
	return { Point = hit.Position, Up = up, Height = hgt, Water = false, Kick = kick }
end

------------------------------------------------------------------------------------------------
-- Trees and bushes leaning away from the blast. Each part is tilted about the ground under it, in
-- its own local frame, so the reference-frame re-centring (which moves every part) does not break
-- the undo. Rocks and logs stay put.
------------------------------------------------------------------------------------------------
type Bend = { Pivot: Vector3, Tilt: CFrame, Phase: number, Stiff: number }
local bent: { [BasePart]: Bend } = {}
local nearFlora: { BasePart } = {}
local lastGather = 0
local floraParams = OverlapParams.new()
floraParams.FilterType = Enum.RaycastFilterType.Include
local groundParams = RaycastParams.new()
groundParams.FilterType = Enum.RaycastFilterType.Include
groundParams.IgnoreWater = true

local function isPlant(p: BasePart): boolean
	if not p:IsA("MeshPart") or not p.Anchored then
		return false
	end
	local m = p.Material
	if m == Mat.Grass or m == Mat.LeafyGrass then
		return true
	end
	-- trunks stand up; logs lie down
	return m == Mat.Wood and p.Size.Y > math.max(p.Size.X, p.Size.Z) * 0.8
end

local function gatherFlora(centre: Vector3, radius: number, up: Vector3)
	table.clear(nearFlora)
	local forest = workspace:FindFirstChild("ClientForest")
	if not forest then
		return
	end
	-- flora parts are CanQuery = false, so no spatial query: walk the near chunk folders instead
	local parts = {}
	for _, fo in ipairs(forest:GetChildren()) do
		if fo:IsA("Folder") and string.sub(fo.Name, 1, 6) == "Flora_" then
			local first = fo:FindFirstChildWhichIsA("BasePart")
			if first and (first.Position - centre).Magnitude < radius + 140 then
				for _, p in ipairs(fo:GetChildren()) do
					if p:IsA("BasePart") and (p.Position - centre).Magnitude < radius + p.Size.Y * 0.5 then
						table.insert(parts, p)
					end
				end
			end
		end
	end
	groundParams.FilterDescendantsInstances = { workspace.Terrain }
	for _, p in ipairs(parts) do
		if isPlant(p) then
			table.insert(nearFlora, p)
			if not bent[p] then
				-- pivot: the ground under the part's centre (trunk and crown share it, so a tree tilts whole)
				local pos = p.Position
				local g = workspace:Raycast(pos + up * 4, -up * (p.Size.Magnitude + 40), groundParams)
				local pw = if g then g.Position else pos - up * (p.Size.Y * 0.5)
				local hgt = math.max((pos - pw):Dot(up) + p.Size.Y * 0.5, 2)
				bent[p] = {
					Pivot = p.CFrame:PointToObjectSpace(pw),
					Tilt = CFrame.identity,
					Phase = (pw.X * 0.37 + pw.Z * 0.21) % 6.283,
					-- tall trees give little, shrubs a lot
					Stiff = math.clamp(14 / hgt, 0.3, 1),
				}
			end
		end
	end
end

local function setTilt(p: BasePart, b: Bend, axisW: Vector3?, ang: number)
	local base = p.CFrame * b.Tilt:Inverse()
	local tilt = CFrame.identity
	if axisW and math.abs(ang) > 1e-4 then
		local axisL = base:VectorToObjectSpace(axisW)
		local pv = b.Pivot
		tilt = CFrame.new(pv) * CFrame.fromAxisAngle(axisL, ang) * CFrame.new(-pv)
	end
	b.Tilt = tilt
	p.CFrame = base * tilt
end

local function releaseFlora(keep: { [BasePart]: boolean }?)
	for p, b in pairs(bent) do
		if not (keep and keep[p]) then
			if p.Parent then
				setTilt(p, b, nil, 0)
			end
			bent[p] = nil
		end
	end
end

local function bendFlora(centre: Vector3, up: Vector3, S: number, radius: number, t: number)
	local now = os.clock()
	if now - lastGather > 0.3 then
		lastGather = now
		gatherFlora(centre, radius, up)
		local keep = {}
		for _, p in ipairs(nearFlora) do
			keep[p] = true
		end
		releaseFlora(keep)
	end
	for _, p in ipairs(nearFlora) do
		local b = bent[p]
		if b and p.Parent then
			local pw = (p.CFrame * b.Tilt:Inverse()):PointToWorldSpace(b.Pivot)
			local off = pw - centre
			off -= up * off:Dot(up)
			local d = off.Magnitude
			if d > 0.5 then
				local fall = 1 - smoothstep(radius * 0.25, radius, d)
				-- leaning away, buffeted (a steady lean plus a fast, irregular shake)
				local gust = 0.7 + 0.2 * math.sin(t * 7.3 + b.Phase) + 0.1 * math.sin(t * 17.1 + b.Phase * 2)
				local ang = math.rad(10) * b.Stiff * S * fall * gust
				setTilt(p, b, up:Cross(off / d), ang)
			else
				setTilt(p, b, nil, 0)
			end
		end
	end
end

------------------------------------------------------------------------------------------------
-- Per frame
------------------------------------------------------------------------------------------------
local windOn = false
local floraOn = false

local function getHull(ship: Model): BasePart?
	return ship.PrimaryPart or (ship:FindFirstChild("HullRoot") :: BasePart?)
end

local function step(dt: number)
	local cam = workspace.CurrentCamera
	if not cam or not folder then
		return
	end
	local now = os.clock()
	if now - lastFilter > 2 then
		lastFilter = now
		refreshFilter()
	end
	local camPos = cam.CFrame.Position
	local t = workspace:GetServerTimeNow() % 3600

	-- active ships near the camera, nearest first
	local cands = {}
	local list = {}
	for _, fname in ipairs({ "PlayerShips", "DownwashQAShips" }) do
		local fo = workspace:FindFirstChild(fname)
		if fo then
			for _, s in ipairs(fo:GetChildren()) do
				table.insert(list, s)
			end
		end
	end
	do
		for _, s in ipairs(list) do
			if s:IsA("Model") then
				local hull = getHull(s)
				if hull then
					local d = (hull.Position - camPos).Magnitude
					if d < CAM_RANGE then
						table.insert(cands, { Ship = s, Hull = hull, D = d })
					end
				end
			end
		end
	end
	table.sort(cands, function(a, b)
		return a.D < b.D
	end)

	local seen: { [Model]: boolean } = {}
	local bestWater: any = nil
	local bestLand: any = nil
	for i = 1, math.min(#cands, MAX_SHIPS) do
		local c = cands[i]
		local ship: Model = c.Ship
		seen[ship] = true
		local state = ship:GetAttribute("ShipState")
		local want = 0
		local surf: Surface? = nil
		if state ~= nil and state ~= "Landed" or ship:GetAttribute("DownwashQA") then
			surf = findSurface(c.Hull.Position)
			if surf then
				want = 1 - smoothstep(RANGE * 0.3, RANGE, surf.Height)
				-- flying past fast: the blast trails off behind and spreads thin
				local v = c.Hull.AssemblyLinearVelocity
				local hv = (v - surf.Up * v:Dot(surf.Up)).Magnitude
				want *= 1 - 0.75 * smoothstep(50, 200, hv)
			end
		end
		local qa = ship:GetAttribute("DownwashQA")
		if typeof(qa) == "number" then
			want = math.min(want, qa)
		end
		local r = rigs[ship]
		if not r and want > 0.01 then
			r = newRig()
			rigs[ship] = r
		end
		if r then
			-- fast attack (thrust spools up), slower decay (the air keeps moving)
			local k = if want > r.S then 1 - math.exp(-dt * 4) else 1 - math.exp(-dt * 1.5)
			r.S += (want - r.S) * k
			local S = r.S
			if S < 0.01 or not surf then
				rigOff(r)
			else
				local s = surf :: Surface
				-- the blast spreads as it falls: core radius grows with height
				local R0 = 11 + 0.3 * s.Height
				local up = s.Up
				local ref = if math.abs(up.Y) < 0.9 then Vector3.yAxis else Vector3.xAxis
				local rt = ref:Cross(up).Unit
				local ring = R0 * 0.75
				if math.abs(r.Radius - ring) > 1 then
					layoutRing(r, ring)
				end
				-- moving the host restarts its emitters' clocks (rate-based emission stalls if it moves every
				-- frame): only follow the ship in steps
				-- over water the host sits a little up, or the outward spray starts under the wave crests
				local hostPos = s.Point + up * (if s.Water then 2.5 else 0.4)
				local hc = r.Host.CFrame
				if (hc.Position - hostPos).Magnitude > 2.5 or hc.UpVector:Dot(up) < 0.999 then
					r.Host.CFrame = CFrame.fromMatrix(hostPos, rt, up)
				end
				local g = -up * G_VIS
				if s.Water then
					-- the outflow carries the spray up and out before it rains back
					setAccel(r.Spray, -g * 0.1)
					setAccel(r.Mist, up * 2.5)
					setRate(r.Spray, 1000 * S)
					setRate(r.Mist, 45 * S)
					setRate(r.Foam, 110 * S)
					setRate(r.Dust, 0)
					setRate(r.Grit, 0)
					setRate(r.Embers, 0)
					if not bestWater or S > bestWater.S then
						bestWater = { S = S, P = s.Point, R0 = R0 }
					end
				else
					local kick = s.Kick
					setRate(r.Spray, 0)
					setRate(r.Mist, 0)
					setRate(r.Foam, 0)
					setColor(r.Dust, kick.Dust)
					setColor(r.Grit, kick.Grit)
					setAccel(r.Dust, up * 1.5)
					setAccel(r.Grit, g)
					setRate(r.Dust, (15 + 110 * kick.DustK) * S)
					setRate(r.Grit, 140 * kick.GritK * S)
					setAccel(r.Embers, up * 6)
					setRate(r.Embers, 320 * (kick.Embers or 0) * S)
					if not bestLand or S > bestLand.S then
						bestLand = { S = S, P = s.Point, Up = up, R0 = R0 }
					end
				end
			end
			ship:SetAttribute("DownwashS", math.floor(S * 100 + 0.5) / 100)
			ship:SetAttribute("DownwashH", if surf then math.floor(surf.Height * 10 + 0.5) / 10 else -1)
			ship:SetAttribute("DownwashWater", if surf then surf.Water else nil)
		end
	end
	-- rigs for ships that are gone or far away
	for ship, r in pairs(rigs) do
		if not seen[ship] then
			if ship.Parent then
				rigOff(r)
				r.S = 0
			else
				r.Host:Destroy()
				rigs[ship] = nil
			end
		end
	end

	-- the sea surface itself
	if Ocean and Ocean.SetDownwash then
		if bestWater then
			pcall(Ocean.SetDownwash, bestWater.P, bestWater.S, bestWater.R0)
		else
			pcall(Ocean.SetDownwash, nil, 0, 0)
		end
	end

	-- grass blades: one GlobalWind for the whole map, so aim it away from the ship toward the camera
	-- (the grass you can see between you and the ship flattens away from it), gusting hard
	if bestLand and Wind and Wind.SetOverride then
		local P: Vector3, up: Vector3 = bestLand.P, bestLand.Up
		local off = camPos - P
		off -= up * off:Dot(up)
		local d = off.Magnitude
		local near = 1 - smoothstep(bestLand.R0 * 3, bestLand.R0 * 9, d)
		local S = bestLand.S * near
		if S > 0.02 then
			local dir = if d > 1 then off / d else (camPos - P - up * (camPos - P):Dot(up)).Unit
			if dir ~= dir then
				dir = up:Cross(Vector3.xAxis).Unit
			end
			local side = up:Cross(dir)
			local gust = 0.75 + 0.18 * math.sin(t * 9.1) + 0.12 * math.sin(t * 21.7 + 1.3)
			local swirl = 0.35 * math.sin(t * 5.3) + 0.15 * math.sin(t * 13.9)
			local v = (dir + side * swirl).Unit * (60 * S * gust)
			pcall(Wind.SetOverride, v)
			windOn = true
		elseif windOn then
			pcall(Wind.SetOverride, nil)
			windOn = false
		end
		-- trees and bushes in the blast
		-- the outflow along the ground reaches about three hull widths out
		bendFlora(P, up, bestLand.S, bestLand.R0 * 4.5, t)
		floraOn = true
	else
		if windOn and Wind and Wind.SetOverride then
			pcall(Wind.SetOverride, nil)
		end
		windOn = false
		if floraOn then
			releaseFlora(nil)
			table.clear(nearFlora)
			floraOn = false
		end
	end
end

function M.Init(deps: { [string]: any })
	if started then
		return
	end
	started = true
	registry = deps.PlanetRegistry
	Ocean = deps.OceanWaveRenderer
	local pw = ReplicatedStorage:FindFirstChild("Shared") and ReplicatedStorage.Shared:FindFirstChild("PlanetWind")
	if pw then
		local ok, mod = pcall(require, pw)
		if ok then
			Wind = mod
		end
	end
	local f = Instance.new("Folder")
	f.Name = "ClientShipWash"
	f.Parent = workspace
	folder = f
	refreshFilter()
	RunService.Heartbeat:Connect(function(dt: number)
		local ok, err = pcall(step, math.min(dt, 0.1))
		if not ok then
			warn("[ShipDownwash] " .. tostring(err))
		end
	end)
end

return M

