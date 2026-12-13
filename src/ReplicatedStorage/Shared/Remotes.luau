--!strict
-- Remotes.luau
-- Shared RemoteEvent / RemoteFunction manifest for Client & Server.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local function getOrCreateFolder(): Folder
	local folder = ReplicatedStorage:FindFirstChild("Remotes")
	if folder and folder:IsA("Folder") then
		return folder
	end
	if RunService:IsServer() then
		local created = Instance.new("Folder")
		created.Name = "Remotes"
		created.Parent = ReplicatedStorage
		return created
	end
	return ReplicatedStorage:WaitForChild("Remotes") :: Folder
end

local function getOrCreateRemote(folder: Folder, name: string, className: "RemoteEvent" | "RemoteFunction"): Instance
	local existing = folder:FindFirstChild(name)
	if existing and existing.ClassName == className then
		return existing
	end
	if RunService:IsServer() then
		local created = Instance.new(className)
		created.Name = name
		created.Parent = folder
		return created
	end
	return folder:WaitForChild(name)
end

local folder = getOrCreateFolder()

local Remotes = {
	Folder = folder,
	ShipAction = getOrCreateRemote(folder, "ShipAction", "RemoteEvent") :: RemoteEvent,
	SubmitScan = getOrCreateRemote(folder, "SubmitScan", "RemoteFunction") :: RemoteFunction,
	ProfileSync = getOrCreateRemote(folder, "ProfileSync", "RemoteEvent") :: RemoteEvent,
	SystemSync = getOrCreateRemote(folder, "SystemSync", "RemoteEvent") :: RemoteEvent,
	-- Client -> Server: which floating-origin frame this player's coordinates are in
	FrameReport = getOrCreateRemote(folder, "FrameReport", "RemoteEvent") :: RemoteEvent,
}

return table.freeze(Remotes)
