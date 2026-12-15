--!strict
-- GalacticSkyBaker.luau
-- Bakes a physically accurate 6-face night-sky cubemap (EditableImage) directly from the
-- 30,000 real stars in GalaxyGenerator as viewed from the player's current star position.
-- Zero fake Roblox stars (DeepSpaceSky.StarCount = 0). Renders the 6 baked faces on a
-- camera-centered 3x3-tiled celestial cube (half-extent 3,072 studs, behind terrain/atmosphere)
-- rotated by the live inertial-to-frame transform so the Milky Way & real stars wheel across
-- the night sky and re-bake automatically when the player's star changes.

local AssetService = game:GetService("AssetService")
local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local sharedFolder = ReplicatedStorage:WaitForChild("Shared")
local GalaxyGenerator = require(sharedFolder:WaitForChild("GalaxyGenerator"))

local GalacticSkyBaker = {}

local TILE_GRID = 3
local TILE_SIZE = 2048
local HALF_EXTENT = (TILE_GRID * TILE_SIZE) * 0.5 -- 3072 studs (behind terrain 2500 & scatter band 2650)

-- Pinned EditableImage instances (reused on re-bake so memory never grows)
local faceImages: { EditableImage } = {}
local faceSize = 512
local lastBakedStarIndex: number? = nil
local lastBakedSeed: number? = nil
local planetRegistryRef: any = nil

type TileEntry = {
	Part: Part,
	LocalCF: CFrame,
	Img: ImageLabel,
	FaceIndex: number,
}
local skyFolder: Folder? = nil
local tileEntries: { TileEntry } = {}
local renderConn: RBXScriptConnection? = nil

local function clearRobloxFakeStars()
	local sky = Lighting:FindFirstChildOfClass("Sky")
	if not sky then
		sky = Instance.new("Sky")
		sky.Name = "DeepSpaceSky"
		sky.Parent = Lighting
	end
	sky.StarCount = 0
	sky.CelestialBodiesShown = false
	-- Replace stock starry skybox textures with empty black void so ONLY our baked 30,000 real stars exist
	sky.SkyboxBk = ""
	sky.SkyboxDn = ""
	sky.SkyboxFt = ""
	sky.SkyboxLf = ""
	sky.SkyboxRt = ""
	sky.SkyboxUp = ""
end

local function ensureFaceImages(): boolean
	if #faceImages == 6 then
		return true
	end
	table.clear(faceImages)

	for _, trySize in ipairs({ 512, 256 }) do
		local okAll = true
		local created: { EditableImage } = {}
		for i = 1, 6 do
			local ok, ei = pcall(function()
				return AssetService:CreateEditableImage({ Size = Vector2.new(trySize, trySize) })
			end)
			if ok and ei then
				created[i] = ei
			else
				okAll = false
				break
			end
		end
		if okAll and #created == 6 then
			faceImages = created
			faceSize = trySize
			return true
		else
			for _, ei in ipairs(created) do
				pcall(function() ei:Destroy() end)
			end
		end
	end

	warn("[GalacticSkyBaker] Could not allocate 6 EditableImages for galactic skybox")
	return false
end

-- Build 6-face x (3x3 tiles) inverted celestial cube inside CurrentCamera
local function ensureSkyCube()
	if skyFolder and skyFolder.Parent then
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end

	local old = cam:FindFirstChild("GalacticBakedSkyCube")
	if old then
		old:Destroy()
	end
	table.clear(tileEntries)

	local folder = Instance.new("Folder")
	folder.Name = "GalacticBakedSkyCube"
	folder.Parent = cam
	skyFolder = folder

	-- 6 faces looking INWARD toward the camera origin:
	-- 1: Ft (-Z), 2: Bk (+Z), 3: Rt (+X), 4: Lf (-X), 5: Up (+Y), 6: Dn (-Y)
	-- Each face's local +X = right on image (u+), local +Y = up on image (v-), Front face points inward.
	local faceBases: { { Center: Vector3, Right: Vector3, Up: Vector3 } } = {
		-- 1: Front (-Z): u goes +X, v goes -Y
		{ Center = Vector3.new(0, 0, -HALF_EXTENT), Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 1, 0) },
		-- 2: Back (+Z): u goes -X, v goes -Y
		{ Center = Vector3.new(0, 0, HALF_EXTENT),  Right = Vector3.new(-1, 0, 0), Up = Vector3.new(0, 1, 0) },
		-- 3: Right (+X): u goes +Z, v goes -Y
		{ Center = Vector3.new(HALF_EXTENT, 0, 0),  Right = Vector3.new(0, 0, 1),  Up = Vector3.new(0, 1, 0) },
		-- 4: Left (-X): u goes -Z, v goes -Y
		{ Center = Vector3.new(-HALF_EXTENT, 0, 0), Right = Vector3.new(0, 0, -1), Up = Vector3.new(0, 1, 0) },
		-- 5: Up (+Y): u goes +X, v goes +Z (so Up vector on face is -Z)
		{ Center = Vector3.new(0, HALF_EXTENT, 0),  Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 0, -1) },
		-- 6: Down (-Y): u goes +X, v goes -Z (so Up vector on face is +Z)
		{ Center = Vector3.new(0, -HALF_EXTENT, 0), Right = Vector3.new(1, 0, 0),  Up = Vector3.new(0, 0, 1) },
	}

	local tilePx = faceSize / TILE_GRID

	for fIdx, fb in ipairs(faceBases) do
		local inward = -fb.Center.Unit
		-- Part's Front face is -Z, so Back (+Z) points outward (= -inward)
		local faceRot = CFrame.fromMatrix(Vector3.zero, fb.Right, fb.Up, -inward)

		for ty = 0, TILE_GRID - 1 do
			for tx = 0, TILE_GRID - 1 do
				-- Map tx=0..2 -> -TILE_SIZE, 0, +TILE_SIZE along Right; ty=0..2 -> +TILE_SIZE, 0, -TILE_SIZE along Up
				local offX = (tx - 1) * TILE_SIZE
				local offY = (1 - ty) * TILE_SIZE
				local localPos = fb.Center + fb.Right * offX + fb.Up * offY
				local localCF = CFrame.new(localPos) * faceRot

				local part = Instance.new("Part")
				part.Name = string.format("SkyF%d_%d_%d", fIdx, tx, ty)
				part.Anchored = true
				part.CanCollide = false
				part.CanQuery = false
				part.CanTouch = false
				part.CastShadow = false
				part.Transparency = 1
				part.Size = Vector3.new(TILE_SIZE + 2, TILE_SIZE + 2, 1)
				part.CFrame = localCF
				part.Parent = folder

				local sgui = Instance.new("SurfaceGui")
				sgui.Face = Enum.NormalId.Front
				sgui.LightInfluence = 0
				sgui.Brightness = 1.65
				sgui.AlwaysOnTop = false
				sgui.MaxDistance = 0
				sgui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
				sgui.CanvasSize = Vector2.new(256, 256)
				sgui.Parent = part

				local img = Instance.new("ImageLabel")
				img.Size = UDim2.fromScale(1, 1)
				img.BackgroundTransparency = 1
				img.BorderSizePixel = 0
				img.ScaleType = Enum.ScaleType.Stretch
				img.ImageRectOffset = Vector2.new(tx * tilePx, ty * tilePx)
				img.ImageRectSize = Vector2.new(tilePx, tilePx)
				img.Parent = sgui

				table.insert(tileEntries, {
					Part = part,
					LocalCF = localCF,
					Img = img,
					FaceIndex = fIdx,
				})
			end
		end
	end

	if not renderConn then
		renderConn = RunService.RenderStepped:Connect(function()
			local curCam = workspace.CurrentCamera
			if not curCam then
				return
			end
			local camPos = curCam.CFrame.Position
			-- Align celestial sphere with inertial galactic frame (rotates accurately as planets spin!)
			local skyRot = CFrame.identity
			if planetRegistryRef and planetRegistryRef.GetFrameState then
				local _, _, _, _, _, _, frameRot = planetRegistryRef.GetFrameState()
				if typeof(frameRot) == "CFrame" then
					skyRot = frameRot:Inverse()
				end
			end
			local baseCF = CFrame.new(camPos) * skyRot
			for _, te in ipairs(tileEntries) do
				te.Part.CFrame = baseCF * te.LocalCF
			end
		end)
	end
end

-- Project a 3D direction vector onto face (1..6) and UV (0..1)
local function dirToFaceUV(dx: number, dy: number, dz: number): (number, number, number)
	local ax = math.abs(dx)
	local ay = math.abs(dy)
	local az = math.abs(dz)

	if az >= ax and az >= ay then
		if dz < 0 then
			return 1, (dx / (-dz) + 1) * 0.5, (1 - dy / (-dz)) * 0.5
		else
			return 2, (-dx / dz + 1) * 0.5, (1 - dy / dz) * 0.5
		end
	elseif ax >= ay and ax >= az then
		if dx > 0 then
			return 3, (dz / dx + 1) * 0.5, (1 - dy / dx) * 0.5
		else
			return 4, (-dz / (-dx) + 1) * 0.5, (1 - dy / (-dx)) * 0.5
		end
	else
		if dy > 0 then
			return 5, (dx / dy + 1) * 0.5, (dz / dy + 1) * 0.5
		else
			return 6, (dx / (-dy) + 1) * 0.5, (-dz / (-dy) + 1) * 0.5
		end
	end
end

local function addPixel(buf: buffer, size: number, px: number, py: number, ar: number, ag: number, ab: number)
	if px < 0 or px >= size or py < 0 or py >= size then
		return
	end
	local off = (py * size + px) * 4
	local r = buffer.readu8(buf, off) + ar
	local g = buffer.readu8(buf, off + 1) + ag
	local b = buffer.readu8(buf, off + 2) + ab
	buffer.writeu8(buf, off, if r > 255 then 255 else r)
	buffer.writeu8(buf, off + 1, if g > 255 then 255 else g)
	buffer.writeu8(buf, off + 2, if b > 255 then 255 else b)
end

-- Bake all 6 skybox faces from the exact 3D position of starIndex in the 30,000-star galaxy
function GalacticSkyBaker.BakeForStarIndex(starIndex: number, planetRegistry: any?)
	local reg = planetRegistry or planetRegistryRef
	local g = GalaxyGenerator.GetGalaxy(reg)
	if starIndex < 1 or starIndex > g.Count then
		starIndex = g.CurrentIndex
	end

	clearRobloxFakeStars()
	if not ensureFaceImages() then
		return
	end
	ensureSkyCube()

	local t0 = os.clock()
	local size = faceSize
	local byteLen = size * size * 4

	local bufs: { buffer } = table.create(6)
	for f = 1, 6 do
		local b = buffer.create(byteLen)
		-- Deep cosmic void (1, 2, 5, 255)
		for off = 0, byteLen - 4, 4 do
			buffer.writeu8(b, off, 1)
			buffer.writeu8(b, off + 1, 2)
			buffer.writeu8(b, off + 2, 5)
			buffer.writeu8(b, off + 3, 255)
		end
		bufs[f] = b
	end

	-- Tilt galactic plane 38 deg relative to ecliptic (like the real Milky Way in Earth's sky)
	local tiltC = math.cos(math.rad(38))
	local tiltS = math.sin(math.rad(38))

	local ox = g.PosX[starIndex]
	local oy = g.PosY[starIndex]
	local oz = g.PosZ[starIndex]
	local posX, posY, posZ = g.PosX, g.PosY, g.PosZ
	local lumArr = g.Lum
	local colR, colG, colB = g.ColR, g.ColG, g.ColB
	local count = g.Count
	local sizeM1 = size - 1

	for i = 1, count do
		if i ~= starIndex then
			local rx = posX[i] - ox
			local ry = posY[i] - oy
			local rz = posZ[i] - oz
			local distSq = rx * rx + ry * ry + rz * rz
			if distSq > 1e-3 then
				local dy = ry * tiltC - rz * tiltS
				local dz = ry * tiltS + rz * tiltC
				local dx = rx

				local face, u, v = dirToFaceUV(dx, dy, dz)
				local px = math.floor(u * sizeM1 + 0.5)
				local py = math.floor(v * sizeM1 + 0.5)
				local buf = bufs[face]

				local flux = lumArr[i] / distSq
				local logF = math.log10(flux * 2.2e7 + 1.0)
				local mag = math.clamp(logF * 0.52, 0.03, 1.45)

				local sr = colR[i]
				local sg = colG[i]
				local sb = colB[i]

				if mag > 0.72 then
					local coreI = math.min(255, math.floor(mag * 250))
					local cr = math.min(255, math.floor((sr * 0.5 + 0.5) * coreI))
					local cg = math.min(255, math.floor((sg * 0.5 + 0.5) * coreI))
					local cb = math.min(255, math.floor((sb * 0.5 + 0.5) * coreI))
					addPixel(buf, size, px, py, cr, cg, cb)

					local h1 = mag * 0.48
					local hr = math.floor(sr * h1 * 255)
					local hg = math.floor(sg * h1 * 255)
					local hb = math.floor(sb * h1 * 255)
					addPixel(buf, size, px - 1, py, hr, hg, hb)
					addPixel(buf, size, px + 1, py, hr, hg, hb)
					addPixel(buf, size, px, py - 1, hr, hg, hb)
					addPixel(buf, size, px, py + 1, hr, hg, hb)

					if mag > 0.96 then
						local h2 = mag * 0.25
						local dr = math.floor(sr * h2 * 255)
						local dg = math.floor(sg * h2 * 255)
						local db = math.floor(sb * h2 * 255)
						addPixel(buf, size, px - 1, py - 1, dr, dg, db)
						addPixel(buf, size, px + 1, py - 1, dr, dg, db)
						addPixel(buf, size, px - 1, py + 1, dr, dg, db)
						addPixel(buf, size, px + 1, py + 1, dr, dg, db)
					end
				elseif mag > 0.24 then
					local br = math.floor(sr * mag * 240)
					local bg = math.floor(sg * mag * 240)
					local bb = math.floor(sb * mag * 240)
					addPixel(buf, size, px, py, br, bg, bb)
				else
					-- Faint distant starlight naturally accumulates into the real Milky Way band & core!
					local br = math.max(1, math.floor(sr * mag * 155))
					local bg = math.max(1, math.floor(sg * mag * 150))
					local bb = math.max(1, math.floor(sb * mag * 168))
					addPixel(buf, size, px, py, br, bg, bb)
					if distSq > 3.5e6 then
						local gr = math.max(0, math.floor(sr * mag * 34))
						local gg = math.max(0, math.floor(sg * mag * 30))
						local gb = math.max(0, math.floor(sb * mag * 40))
						if gr > 0 or gg > 0 or gb > 0 then
							addPixel(buf, size, px - 1, py, gr, gg, gb)
							addPixel(buf, size, px + 1, py, gr, gg, gb)
							addPixel(buf, size, px, py - 1, gr, gg, gb)
							addPixel(buf, size, px, py + 1, gr, gg, gb)
						end
					end
				end
			end
		end
	end

	-- Upload all 6 baked EditableImages and bind them to the 54 celestial sky tiles
	local contents: { Content } = table.create(6)
	for f = 1, 6 do
		faceImages[f]:WritePixelsBuffer(Vector2.zero, Vector2.new(size, size), bufs[f])
		contents[f] = Content.fromObject(faceImages[f])
	end

	local tilePx = size / TILE_GRID
	for _, te in ipairs(tileEntries) do
		te.Img.ImageContent = contents[te.FaceIndex]
		te.Img.ImageRectSize = Vector2.new(tilePx, tilePx)
	end

	lastBakedStarIndex = starIndex
	lastBakedSeed = g.StarSeed[starIndex]

	print(string.format(
		"[GalacticSkyBaker] Baked 6x%d night sky from %d real stars at star #%d (seed %d) in %.0f ms (0 fake stars)",
		size, count, starIndex, g.StarSeed[starIndex], (os.clock() - t0) * 1000
	))
end

function GalacticSkyBaker.Init(deps: { PlanetRegistry: any })
	planetRegistryRef = deps.PlanetRegistry
	local g = GalaxyGenerator.GetGalaxy(planetRegistryRef)
	GalacticSkyBaker.BakeForStarIndex(g.CurrentIndex, planetRegistryRef)
end

function GalacticSkyBaker.RebuildForNewSystem()
	local g = GalaxyGenerator.GetGalaxy(planetRegistryRef)
	if lastBakedSeed ~= g.StarSeed[g.CurrentIndex] or lastBakedStarIndex ~= g.CurrentIndex then
		GalacticSkyBaker.BakeForStarIndex(g.CurrentIndex, planetRegistryRef)
	end
end

return GalacticSkyBaker

