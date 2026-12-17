--!strict

-- Minimal Lobby client debug stub (zero UI/VFX/SFX).
-- Connects to LobbyStateSync and exposes lightweight debug remote helpers + Studio hotkeys
-- for testing Loadout, MetaShop, Party, and LaunchParty flows.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local lobbyRemotes = Remotes.GetLobbyRemotes()

local STARTER_WEAPONS: { string } = {
	ContentIds.Weapons.Sword,
	ContentIds.Weapons.Staff,
	ContentIds.Weapons.Knife,
}
local _weaponCycleIndex = 1
local _isReady = false

local function formatSummary(syncData: unknown): string
	if typeof(syncData) ~= "table" then
		return tostring(syncData)
	end
	local tbl = syncData :: { [string]: unknown }
	local parts: { string } = {}

	local feedback = tbl["Feedback"]
	if typeof(feedback) == "table" then
		local fb = feedback :: { [string]: unknown }
		table.insert(
			parts,
			string.format(
				"Feedback=%s.%s(Ok=%s,Err=%s)",
				tostring(fb["Channel"]),
				tostring(fb["Action"]),
				tostring(fb["Ok"]),
				tostring(fb["Error"])
			)
		)
	end

	local profile = tbl["Profile"]
	if typeof(profile) == "table" then
		local prof = profile :: { [string]: unknown }
		local loadout = prof["SavedLoadout"]
		local loadoutStr = "nil"
		if typeof(loadout) == "table" then
			local l = loadout :: { [string]: unknown }
			loadoutStr = string.format(
				"%s/%s/%s",
				tostring(l["ClassId"]),
				tostring(l["RaceId"]),
				tostring(l["StarterWeaponId"])
			)
		end
		table.insert(
			parts,
			string.format("Shards=%s Loadout=[%s]", tostring(prof["AetherShards"]), loadoutStr)
		)
	end

	local party = tbl["Party"]
	if typeof(party) == "table" then
		local p = party :: { [string]: unknown }
		local members = p["Members"]
		local memberCount = if typeof(members) == "table" then #(members :: { unknown }) else 0
		table.insert(
			parts,
			string.format(
				"Party=%s(Members=%d,Launching=%s)",
				tostring(p["PartyId"]),
				memberCount,
				tostring(p["IsLaunching"])
			)
		)
	else
		table.insert(parts, "Party=none")
	end

	return table.concat(parts, " | ")
end

local function setLoadout(classId: string, raceId: string, starterWeaponId: string): ()
	lobbyRemotes.LoadoutAction:FireServer("SetLoadout", {
		ClassId = classId,
		RaceId = raceId,
		StarterWeaponId = starterWeaponId,
	})
end

local function setStarterWeapon(weaponId: string): ()
	lobbyRemotes.LoadoutAction:FireServer("SetStarterWeapon", weaponId)
end

local function createParty(): ()
	lobbyRemotes.LobbyAction:FireServer("CreateParty", {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base },
		MixMonsters = false,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
end

local function setReady(ready: boolean): ()
	lobbyRemotes.LobbyAction:FireServer("SetReady", ready)
end

local function launchParty(): ()
	lobbyRemotes.LobbyAction:FireServer("LaunchParty")
end

local function requestSync(): ()
	lobbyRemotes.LobbyAction:FireServer("RequestSync")
end

local function requestCatalog(): ()
	lobbyRemotes.MetaShopAction:FireServer("GetCatalog")
end

lobbyRemotes.LobbyStateSync.OnClientEvent:Connect(function(syncData: unknown)
	print("[LobbyClient] Sync:", formatSummary(syncData))
end)

UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
	if gameProcessedEvent then
		return
	end

	if input.KeyCode == Enum.KeyCode.F5 then
		print("[LobbyClient] Debug: CreateParty")
		createParty()
	elseif input.KeyCode == Enum.KeyCode.F6 then
		_isReady = not _isReady
		print("[LobbyClient] Debug: SetReady ->", _isReady)
		setReady(_isReady)
	elseif input.KeyCode == Enum.KeyCode.F7 then
		print("[LobbyClient] Debug: LaunchParty")
		launchParty()
	elseif input.KeyCode == Enum.KeyCode.F8 then
		_weaponCycleIndex = (_weaponCycleIndex % #STARTER_WEAPONS) + 1
		local nextWeapon = STARTER_WEAPONS[_weaponCycleIndex]
		print("[LobbyClient] Debug: SetStarterWeapon ->", nextWeapon)
		setStarterWeapon(nextWeapon)
	elseif input.KeyCode == Enum.KeyCode.F9 then
		print("[LobbyClient] Debug: RequestSync + Catalog")
		requestSync()
		requestCatalog()
	elseif input.KeyCode == Enum.KeyCode.F10 then
		print("[LobbyClient] Debug: Reset Default Loadout")
		setLoadout(
			ContentIds.Classes.AetherSpellcaster,
			ContentIds.Races.Vessel,
			ContentIds.Weapons.Sword
		)
	end
end)

requestSync()
print("[LobbyClient] Debug stub ready (F5=CreateParty, F6=ToggleReady, F7=Launch, F8=CycleWeapon, F9=Sync, F10=DefaultLoadout)")
