--!strict

-- Frozen RemoteEvent definitions and lazy server/client accessors for Lobby and Game places.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

export type LobbyRemoteName = "LobbyAction" | "LoadoutAction" | "MetaShopAction" | "LobbyStateSync"

export type GameRemoteName =
	"CombatIntent"
	| "MapAction"
	| "CampfireAction"
	| "ExtractionAction"
	| "PresentationEvent"
	| "RunStateSync"

export type AnyRemoteName = LobbyRemoteName | GameRemoteName

export type LobbyRemotes = {
	LobbyAction: RemoteEvent,
	LoadoutAction: RemoteEvent,
	MetaShopAction: RemoteEvent,
	LobbyStateSync: RemoteEvent,
}

export type GameRemotes = {
	CombatIntent: RemoteEvent,
	MapAction: RemoteEvent,
	CampfireAction: RemoteEvent,
	ExtractionAction: RemoteEvent,
	PresentationEvent: RemoteEvent,
	RunStateSync: RemoteEvent,
}

local FOLDER_NAME = "Remotes"

local Names = table.freeze({
	Lobby = table.freeze({
		LobbyAction = "LobbyAction" :: LobbyRemoteName,
		LoadoutAction = "LoadoutAction" :: LobbyRemoteName,
		MetaShopAction = "MetaShopAction" :: LobbyRemoteName,
		LobbyStateSync = "LobbyStateSync" :: LobbyRemoteName,
	}),
	Game = table.freeze({
		CombatIntent = "CombatIntent" :: GameRemoteName,
		MapAction = "MapAction" :: GameRemoteName,
		CampfireAction = "CampfireAction" :: GameRemoteName,
		ExtractionAction = "ExtractionAction" :: GameRemoteName,
		PresentationEvent = "PresentationEvent" :: GameRemoteName,
		RunStateSync = "RunStateSync" :: GameRemoteName,
	}),
})

local function getOrCreateFolder(): Folder
	local existing = ReplicatedStorage:FindFirstChild(FOLDER_NAME)
	if existing ~= nil then
		assert(existing:IsA("Folder"), "ReplicatedStorage.Remotes must be a Folder")
		return existing
	end

	if RunService:IsServer() then
		local folder = Instance.new("Folder")
		folder.Name = FOLDER_NAME
		folder.Parent = ReplicatedStorage
		return folder
	end

	local waited = ReplicatedStorage:WaitForChild(FOLDER_NAME)
	assert(waited:IsA("Folder"), "ReplicatedStorage.Remotes must be a Folder")
	return waited
end

local function getOrCreateRemote(folder: Folder, name: string): RemoteEvent
	local existing = folder:FindFirstChild(name)
	if existing ~= nil then
		assert(existing:IsA("RemoteEvent"), string.format("Remote '%s' must be a RemoteEvent", name))
		return existing
	end

	if RunService:IsServer() then
		local remote = Instance.new("RemoteEvent")
		remote.Name = name
		remote.Parent = folder
		return remote
	end

	local waited = folder:WaitForChild(name)
	assert(waited:IsA("RemoteEvent"), string.format("Remote '%s' must be a RemoteEvent", name))
	return waited
end

local Remotes = {}
Remotes.Names = Names

function Remotes.GetRemote(name: AnyRemoteName): RemoteEvent
	local folder = getOrCreateFolder()
	return getOrCreateRemote(folder, name)
end

function Remotes.GetLobbyRemotes(): LobbyRemotes
	local folder = getOrCreateFolder()
	return {
		LobbyAction = getOrCreateRemote(folder, Names.Lobby.LobbyAction),
		LoadoutAction = getOrCreateRemote(folder, Names.Lobby.LoadoutAction),
		MetaShopAction = getOrCreateRemote(folder, Names.Lobby.MetaShopAction),
		LobbyStateSync = getOrCreateRemote(folder, Names.Lobby.LobbyStateSync),
	}
end

function Remotes.GetGameRemotes(): GameRemotes
	local folder = getOrCreateFolder()
	return {
		CombatIntent = getOrCreateRemote(folder, Names.Game.CombatIntent),
		MapAction = getOrCreateRemote(folder, Names.Game.MapAction),
		CampfireAction = getOrCreateRemote(folder, Names.Game.CampfireAction),
		ExtractionAction = getOrCreateRemote(folder, Names.Game.ExtractionAction),
		PresentationEvent = getOrCreateRemote(folder, Names.Game.PresentationEvent),
		RunStateSync = getOrCreateRemote(folder, Names.Game.RunStateSync),
	}
end

function Remotes.EnsureLobbyRemotes(): LobbyRemotes
	assert(RunService:IsServer(), "EnsureLobbyRemotes may only be called on the server")
	return Remotes.GetLobbyRemotes()
end

function Remotes.EnsureGameRemotes(): GameRemotes
	assert(RunService:IsServer(), "EnsureGameRemotes may only be called on the server")
	return Remotes.GetGameRemotes()
end

return Remotes
