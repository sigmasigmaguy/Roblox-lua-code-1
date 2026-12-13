--!strict
-- ServerMain.luau
-- Authoritative server boot sequence for the Realistic Space Exploration Overhaul.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

ReplicatedStorage:WaitForChild("Shared", 15)
-- Ensure Remotes folder and all 4 remotes exist before services bind
require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Remotes"))

-- Ensure StarterStarship exists in ReplicatedStorage.Assets (fallback runtime build if needed)
do
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	if not assets then
		assets = Instance.new("Folder")
		assets.Name = "Assets"
		assets.Parent = ReplicatedStorage
	end
	if not assets:FindFirstChild("StarterStarship") then
		local toolsFolder = script.Parent:FindFirstChild("Tools")
		local builderMod = if toolsFolder then toolsFolder:FindFirstChild("ShipModelBuilder") else nil
		if builderMod and builderMod:IsA("ModuleScript") then
			local ok, builder = pcall(require, builderMod)
			if ok and type(builder) == "table" and type(builder.BuildAndInstall) == "function" then
				local buildOk, err = pcall(builder.BuildAndInstall)
				if not buildOk then
					warn("[ServerMain] ShipModelBuilder.BuildAndInstall failed:", err)
				end
			end
		end
	end
end

local Services = script.Parent:WaitForChild("Services")
local SolarSystemService = require(Services:WaitForChild("SolarSystemService"))
local ProfileService = require(Services:WaitForChild("ProfileService"))
local ShipService = require(Services:WaitForChild("ShipService"))
local DiscoveryService = require(Services:WaitForChild("DiscoveryService"))

-- Initialize SolarSystemService FIRST so authoritative SystemSeed/Epoch, live orbits,
-- moving SpawnLocation, Aegis Station, and POIs are active before ShipService spawns ships!
SolarSystemService.Init()
ProfileService.Init()
ShipService.Init()
DiscoveryService.Init()

local function alignCharacterToLiveSpawn(character: Model)
	local hrp = character:WaitForChild("HumanoidRootPart", 10)
	if not hrp or not hrp:IsA("BasePart") then
		return
	end
	-- Snap freshly spawned character onto Verdant Prime's live orbiting North Outpost pad.
	-- Keep velocity zeroed (planet-relative) because SphericalGravityController transports
	-- walking characters rigidly via deltaCF every frame.
	local spawnCF = SolarSystemService.GetSpawnCFrame(Vector3.new(0, 3.5, 22))
	character:PivotTo(spawnCF)
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
end

local function onPlayerAdded(player: Player)
	SolarSystemService.OnPlayerAdded(player)
	ProfileService.LoadProfile(player)
	ShipService.OnPlayerAdded(player)

	player.CharacterAdded:Connect(function(character)
		task.defer(alignCharacterToLiveSpawn, character)
	end)
	if player.Character then
		task.defer(alignCharacterToLiveSpawn, player.Character)
	end
end

local function onPlayerRemoving(player: Player)
	ShipService.OnPlayerRemoving(player)
	ProfileService.OnPlayerRemoving(player)
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
for _, player in ipairs(Players:GetPlayers()) do
	task.spawn(onPlayerAdded, player)
end

print("[ServerMain] Realistic Space Exploration server services initialized.")
