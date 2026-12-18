--!strict

-- Vespera Lobby Place UI Medium (`LobbyUi.luau`).
-- Dynamically reads all Classes, Races, Starter Weapons, Acts/Vigils, DLC Packs, and Meta-Shop items
-- from ContentRegistry + LobbyStateSync (zero hardcoded content lists).
-- Wires directly to frozen Lobby remotes: LobbyAction, LoadoutAction, MetaShopAction, LobbyStateSync.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

type LobbyTab = "Loadout" | "Campaign" | "Shop"

type ProfileStatsView = {
	RunsStarted: number,
	RunsCleared: number,
	BossesDefeated: number,
	TotalKills: number,
	TotalShardsEarned: number,
	DeepestActReached: number,
}

type ProfileView = {
	AetherShards: number,
	UnlockedIds: { [string]: boolean },
	PendingPackUnlocksCount: number,
	SavedLoadout: RunTypes.PlayerLoadout,
	Stats: ProfileStatsView,
}

type PartyMemberView = {
	UserId: number,
	Name: string,
	IsHost: boolean,
	IsReady: boolean,
	Loadout: RunTypes.PlayerLoadout,
}

type PartyView = {
	PartyId: string,
	HostUserId: number,
	Config: RunTypes.LobbyConfig,
	Members: { PartyMemberView },
	IsLaunching: boolean,
}

type OpenPartyView = {
	PartyId: string,
	HostUserId: number,
	HostName: string,
	ActId: string,
	EnabledPackIds: { string },
	MemberCount: number,
	MaxPlayers: number,
}

type RegisteredPackView = {
	Id: string,
	Name: string,
	Description: string,
	IsBase: boolean,
	Owned: boolean,
}

type ShopEntryView = {
	ContentId: string,
	Category: string,
	Name: string,
	Description: string,
	PackId: string,
	ShardCost: number,
	IsUnlocked: boolean,
	OwnsPack: boolean,
	CanAfford: boolean,
}

local Theme = table.freeze({
	BgOuter = Color3.fromRGB(11, 14, 20),
	PanelBg = Color3.fromRGB(16, 20, 28),
	PanelAlt = Color3.fromRGB(22, 27, 38),
	CardBg = Color3.fromRGB(24, 29, 40),
	CardHover = Color3.fromRGB(33, 40, 56),
	CardSelected = Color3.fromRGB(24, 42, 54),
	CardDisabled = Color3.fromRGB(18, 21, 28),
	StrokeMuted = Color3.fromRGB(68, 78, 98),
	TextBone = Color3.fromRGB(238, 236, 228),
	TextMuted = Color3.fromRGB(156, 168, 188),
	TextDim = Color3.fromRGB(110, 120, 138),
	Aether = Color3.fromRGB(95, 212, 255),
	AetherDim = Color3.fromRGB(48, 114, 148),
	Gold = Color3.fromRGB(242, 198, 96),
	Success = Color3.fromRGB(98, 214, 146),
	Danger = Color3.fromRGB(228, 86, 86),
	Ember = Color3.fromRGB(245, 134, 66),
	Spirit = Color3.fromRGB(192, 116, 252),
})

local ELEMENT_COLORS: { [string]: Color3 } = {
	Earth = Color3.fromRGB(198, 150, 78),
	Water = Color3.fromRGB(68, 190, 250),
	Fire = Color3.fromRGB(245, 112, 48),
	Air = Color3.fromRGB(162, 240, 224),
	Spirit = Color3.fromRGB(192, 102, 252),
	Neutral = Color3.fromRGB(152, 164, 184),
}
table.freeze(ELEMENT_COLORS)

local _running = false
local _isOpen = false
local _gui: ScreenGui? = nil
local _syncConn: RBXScriptConnection? = nil
local _arenaEventConn: RBXScriptConnection? = nil
local _remotesChildConn: RBXScriptConnection? = nil
local _remotes: Remotes.LobbyRemotes? = nil

local function setLobbyModalAttr(isOpen: boolean): ()
	local localPlayer = Players.LocalPlayer
	if localPlayer ~= nil then
		localPlayer:SetAttribute("LobbyUiOpen", isOpen)
	end
end

-- UI container refs
local _shardLabel: TextLabel? = nil
local _statsLabel: TextLabel? = nil
local _tabButtons: { [LobbyTab]: { Button: TextButton, Stroke: UIStroke } } = {}
local _workspaceBody: Frame? = nil
local _feedbackBar: TextLabel? = nil
local _partyLeftFrame: Frame? = nil
local _partyRightFrame: Frame? = nil

-- Live client state hydrated from LobbyStateSync
local _activeTab: LobbyTab = "Loadout"
local _shopCategoryFilter = "All"
local _previewFocusKind: "Class" | "Race" | "Weapon" = "Class"
local _previewFocusId: string? = nil

local _profile: ProfileView? = nil
local _party: PartyView? = nil
local _openParties: { OpenPartyView } = {}
local _catalog: { ShopEntryView } = {}
local _ownedPackIds: { [string]: boolean } = {
	[ContentIds.Packs.Base] = true,
}
local _registeredPacks: { RegisteredPackView } = {}
local _isStudio = RunService:IsStudio()

local _pendingConfig: RunTypes.LobbyConfig = {
	ActId = ContentIds.Acts.Act1_Forest,
	EnabledPackIds = { ContentIds.Packs.Base },
	MixMonsters = false,
	MixWeapons = false,
	MixEncounters = false,
	MaxPlayers = 4,
	Difficulty = 1,
}

local _feedbackText = "Connected to Vespera Sanctuary Lobby."
local _feedbackColor: Color3 = Theme.TextMuted

local function addCorner(parent: GuiObject, radius: number): UICorner
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius)
	c.Parent = parent
	return c
end

local function addStroke(parent: GuiObject, color: Color3, thickness: number?): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = thickness or 1.2
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = parent
	return s
end

local function createButton(
	parent: Instance,
	name: string,
	text: string,
	size: UDim2,
	accent: Color3?
): (TextButton, UIStroke)
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = size
	btn.BackgroundColor3 = Theme.CardBg
	btn.BackgroundTransparency = 0.06
	btn.BorderSizePixel = 0
	btn.AutoButtonColor = false
	btn.Active = true
	btn.Font = Enum.Font.GothamBold
	btn.Text = text
	btn.TextColor3 = Theme.TextBone
	btn.TextSize = 12
	btn.Parent = parent
	addCorner(btn, 6)
	local stroke = addStroke(btn, accent or Theme.StrokeMuted, 1.3)

	btn.MouseEnter:Connect(function()
		if btn.Active then
			btn.BackgroundColor3 = Theme.CardHover
		end
	end)
	btn.MouseLeave:Connect(function()
		btn.BackgroundColor3 = Theme.CardBg
	end)
	return btn, stroke
end

local function containsString(list: { string }?, target: string): boolean
	if list == nil then
		return false
	end
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function lookupDisplayName(contentId: string?): string
	if contentId == nil or contentId == "" then
		return "None"
	end
	local def = ContentRegistry:GetById(contentId)
	if def ~= nil and def.Name ~= "" then
		return def.Name
	end
	return contentId
end

local function getPackDisplayName(packId: string): string
	if packId == ContentIds.Packs.Base then
		return "The First Vigil (Base)"
	end
	for _, pack in ipairs(_registeredPacks) do
		if pack.Id == packId then
			return pack.Name
		end
	end
	return packId
end

local function getEffectiveConfig(): RunTypes.LobbyConfig
	if _party ~= nil then
		return _party.Config
	end
	return _pendingConfig
end

local function isLocalHost(): boolean
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return false
	end
	if _party == nil then
		return true
	end
	return _party.HostUserId == localPlayer.UserId
end

local function isItemUnlockedForLocal(def: ContentTypes.AnyContentDef): (boolean, string)
	local packId = if def.PackId ~= "" then def.PackId else ContentIds.Packs.Base
	if packId ~= ContentIds.Packs.Base and _ownedPackIds[packId] ~= true then
		return false, "Pack Required: " .. getPackDisplayName(packId)
	end
	local reqPack = def.Unlock.RequiredPackId
	if reqPack ~= nil and reqPack ~= "" and reqPack ~= ContentIds.Packs.Base and _ownedPackIds[reqPack] ~= true then
		return false, "Pack Required: " .. getPackDisplayName(reqPack)
	end

	local method = def.Unlock.Method
	if method == "Default" or method == "PackOwned" then
		return true, "Unlocked"
	end

	if _profile ~= nil and _profile.UnlockedIds[def.Id] == true then
		return true, "Unlocked"
	end

	if method == "Shards" and def.Unlock.ShardCost ~= nil then
		return false, string.format("Locked · %d Shards", def.Unlock.ShardCost)
	end
	if method == "Achievement" then
		local reqKey = def.Unlock.RequirementKey or "Milestone"
		return false, "Achievement: " .. reqKey
	end
	return false, "Locked"
end

local function collectStarterWeapons(): { ContentTypes.WeaponDef }
	local out: { ContentTypes.WeaponDef } = {}
	for _, rawDef in ipairs(ContentRegistry:GetByCategory("Weapons")) do
		local w = (rawDef :: unknown) :: ContentTypes.WeaponDef
		local isStarter = w.IsStarter == true
			or w.Id == ContentIds.Weapons.Sword
			or w.Id == ContentIds.Weapons.Staff
			or w.Id == ContentIds.Weapons.Knife
		if isStarter then
			table.insert(out, w)
		end
	end
	table.sort(out, function(a: ContentTypes.WeaponDef, b: ContentTypes.WeaponDef): boolean
		return a.Id < b.Id
	end)
	return out
end

local function collectClasses(): { ContentTypes.ClassDef }
	local out: { ContentTypes.ClassDef } = {}
	for _, rawDef in ipairs(ContentRegistry:GetByCategory("Classes")) do
		table.insert(out, (rawDef :: unknown) :: ContentTypes.ClassDef)
	end
	table.sort(out, function(a: ContentTypes.ClassDef, b: ContentTypes.ClassDef): boolean
		return a.Id < b.Id
	end)
	return out
end

local function collectRaces(): { ContentTypes.RaceDef }
	local out: { ContentTypes.RaceDef } = {}
	for _, rawDef in ipairs(ContentRegistry:GetByCategory("Races")) do
		table.insert(out, (rawDef :: unknown) :: ContentTypes.RaceDef)
	end
	table.sort(out, function(a: ContentTypes.RaceDef, b: ContentTypes.RaceDef): boolean
		return a.Id < b.Id
	end)
	return out
end

local function collectActs(): { ContentTypes.ActDef }
	local out: { ContentTypes.ActDef } = {}
	for _, rawDef in ipairs(ContentRegistry:GetByCategory("Acts")) do
		table.insert(out, (rawDef :: unknown) :: ContentTypes.ActDef)
	end
	table.sort(out, function(a: ContentTypes.ActDef, b: ContentTypes.ActDef): boolean
		if a.ActOrder ~= b.ActOrder then
			return a.ActOrder < b.ActOrder
		end
		return a.Id < b.Id
	end)
	return out
end

local function getKnownPacksFallback(): { RegisteredPackView }
	if #_registeredPacks > 0 then
		return _registeredPacks
	end
	local seen: { [string]: boolean } = { [ContentIds.Packs.Base] = true }
	local ids: { string } = { ContentIds.Packs.Base }
	for _, def in ipairs(ContentRegistry:Query({})) do
		if def.PackId ~= "" and not seen[def.PackId] then
			seen[def.PackId] = true
			table.insert(ids, def.PackId)
		end
	end
	local out: { RegisteredPackView } = {}
	for _, id in ipairs(ids) do
		table.insert(out, {
			Id = id,
			Name = if id == ContentIds.Packs.Base then "Base Game" else id,
			Description = if id == ContentIds.Packs.Base
				then "Core Vespera campaign owned by all players."
				else "Registered Vigil / Effigy DLC pack.",
			IsBase = id == ContentIds.Packs.Base,
			Owned = _ownedPackIds[id] == true,
		})
	end
	return out
end

local renderAll: () -> ()

local function applyConfigPatch(patch: { [string]: unknown }): ()
	if _party ~= nil then
		if not isLocalHost() then
			return
		end
		if _remotes ~= nil then
			_remotes.LobbyAction:FireServer("UpdateConfig", patch)
		end
		return
	end

	-- Update local pending config before creating a party.
	if typeof(patch["ActId"]) == "string" then
		_pendingConfig.ActId = patch["ActId"] :: string
	end
	if typeof(patch["EnabledPackIds"]) == "table" then
		local list: { string } = {}
		for _, v in ipairs(patch["EnabledPackIds"] :: { unknown }) do
			if typeof(v) == "string" then
				table.insert(list, v)
			end
		end
		_pendingConfig.EnabledPackIds = list
	end
	if typeof(patch["MixMonsters"]) == "boolean" then
		_pendingConfig.MixMonsters = patch["MixMonsters"] :: boolean
	end
	if typeof(patch["MixWeapons"]) == "boolean" then
		_pendingConfig.MixWeapons = patch["MixWeapons"] :: boolean
	end
	if typeof(patch["MixEncounters"]) == "boolean" then
		_pendingConfig.MixEncounters = patch["MixEncounters"] :: boolean
	end
	if typeof(patch["MaxPlayers"]) == "number" then
		_pendingConfig.MaxPlayers = patch["MaxPlayers"] :: number
	end
	if typeof(patch["Difficulty"]) == "number" then
		_pendingConfig.Difficulty = patch["Difficulty"] :: number
	end
	renderAll()
end

local function renderHeader(): ()
	local profile = _profile
	if _shardLabel ~= nil then
		local shards = if profile ~= nil then profile.AetherShards else 0
		_shardLabel.Text = string.format("%d SHARDS", shards)
	end
	if _statsLabel ~= nil then
		if profile ~= nil then
			local pendingSuffix = if profile.PendingPackUnlocksCount > 0
				then string.format("   |   Pending DLC Unlocks: %d", profile.PendingPackUnlocksCount)
				else ""
			_statsLabel.Text = string.format(
				"Clears: %d  ·  Bosses: %d  ·  Deepest Act: %d  ·  Kills: %d%s",
				profile.Stats.RunsCleared,
				profile.Stats.BossesDefeated,
				profile.Stats.DeepestActReached,
				profile.Stats.TotalKills,
				pendingSuffix
			)
		else
			_statsLabel.Text = "Loading Vespera profile..."
		end
	end

	for tabKey, refs in pairs(_tabButtons) do
		local isSelected = (tabKey == _activeTab)
		refs.Button.BackgroundColor3 = if isSelected then Theme.CardSelected else Theme.CardBg
		refs.Button.TextColor3 = if isSelected then Theme.Aether else Theme.TextBone
		refs.Stroke.Color = if isSelected then Theme.Aether else Theme.StrokeMuted
		refs.Stroke.Thickness = if isSelected then 1.8 else 1.2
	end
end

local function renderLoadoutTab(container: Frame): ()
	local loadout: RunTypes.PlayerLoadout = if _profile ~= nil
		then _profile.SavedLoadout
		else {
			ClassId = ContentIds.Classes.AetherSpellcaster,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Sword,
		}

	local classes = collectClasses()
	local races = collectRaces()
	local weapons = collectStarterWeapons()

	local activeClassDef: ContentTypes.ClassDef? = nil
	for _, c in ipairs(classes) do
		if c.Id == loadout.ClassId then
			activeClassDef = c
			break
		end
	end

	local leftPane = Instance.new("Frame")
	leftPane.Name = "LoadoutColumns"
	leftPane.Size = UDim2.new(1, -346, 1, 0)
	leftPane.BackgroundTransparency = 1
	leftPane.Parent = container

	local colLayout = Instance.new("UIListLayout")
	colLayout.FillDirection = Enum.FillDirection.Horizontal
	colLayout.Padding = UDim.new(0, 12)
	colLayout.Parent = leftPane

	local function createSelectorColumn(titleText: string, accent: Color3): ScrollingFrame
		local col = Instance.new("Frame")
		col.Name = "Col_" .. titleText
		col.Size = UDim2.new(0.333, -8, 1, 0)
		col.BackgroundColor3 = Theme.PanelBg
		col.BackgroundTransparency = 0.08
		col.BorderSizePixel = 0
		col.Parent = leftPane
		addCorner(col, 8)
		addStroke(col, Theme.StrokeMuted, 1.1)

		local header = Instance.new("TextLabel")
		header.Position = UDim2.fromOffset(12, 8)
		header.Size = UDim2.new(1, -24, 0, 20)
		header.BackgroundTransparency = 1
		header.Font = Enum.Font.GothamBlack
		header.Text = titleText
		header.TextColor3 = accent
		header.TextSize = 12
		header.TextXAlignment = Enum.TextXAlignment.Left
		header.Parent = col

		local scroll = Instance.new("ScrollingFrame")
		scroll.Position = UDim2.fromOffset(8, 34)
		scroll.Size = UDim2.new(1, -16, 1, -42)
		scroll.BackgroundTransparency = 1
		scroll.BorderSizePixel = 0
		scroll.ScrollBarThickness = 5
		scroll.ScrollBarImageColor3 = Theme.AetherDim
		scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
		scroll.CanvasSize = UDim2.fromScale(0, 0)
		scroll.Parent = col

		local list = Instance.new("UIListLayout")
		list.FillDirection = Enum.FillDirection.Vertical
		list.Padding = UDim.new(0, 8)
		list.Parent = scroll

		return scroll
	end

	local classCol = createSelectorColumn("CLASS", Theme.Aether)
	local raceCol = createSelectorColumn("RACE", Theme.Ember)
	local weaponCol = createSelectorColumn("STARTER WEAPON", Theme.Gold)

	local function addLoadoutCard(
		parent: ScrollingFrame,
		kind: "Class" | "Race" | "Weapon",
		def: ContentTypes.AnyContentDef,
		isEquipped: boolean,
		subtitle: string,
		allowedForClass: boolean
	): ()
		local unlocked, lockLabel = isItemUnlockedForLocal(def)
		local selectable = unlocked and allowedForClass
		local isFocused = (_previewFocusKind == kind and _previewFocusId == def.Id)
		local elemColor: Color3 = if def.Element ~= nil
			then (ELEMENT_COLORS[def.Element] or Theme.Aether)
			else Theme.Aether

		local card = Instance.new("TextButton")
		card.Name = kind .. "_" .. def.Id
		card.Size = UDim2.new(1, -4, 0, 74)
		card.BackgroundColor3 = if isEquipped
			then Theme.CardSelected
			elseif not selectable then Theme.CardDisabled
			else Theme.CardBg
		card.BackgroundTransparency = if selectable or isEquipped then 0.04 else 0.28
		card.BorderSizePixel = 0
		card.AutoButtonColor = false
		card.Active = true
		card.Text = ""
		card.Parent = parent
		addCorner(card, 7)

		local strokeColor = if isEquipped
			then Theme.Aether
			elseif isFocused then elemColor
			elseif not selectable then Theme.StrokeMuted
			else Theme.StrokeMuted
		local stroke = addStroke(card, strokeColor, if isEquipped or isFocused then 1.8 else 1.1)

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Position = UDim2.fromOffset(10, 7)
		nameLbl.Size = UDim2.new(1, -78, 0, 20)
		nameLbl.BackgroundTransparency = 1
		nameLbl.Font = Enum.Font.GothamBold
		nameLbl.Text = def.Name
		nameLbl.TextColor3 = if selectable or isEquipped then Theme.TextBone else Theme.TextDim
		nameLbl.TextSize = 13
		nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.Parent = card

		local statusLbl = Instance.new("TextLabel")
		statusLbl.AnchorPoint = Vector2.new(1, 0)
		statusLbl.Position = UDim2.new(1, -8, 0, 8)
		statusLbl.Size = UDim2.fromOffset(66, 16)
		statusLbl.BackgroundTransparency = 1
		statusLbl.Font = Enum.Font.GothamBold
		statusLbl.Text = if isEquipped
			then "EQUIPPED"
			elseif not allowedForClass then "CLASS LOCK"
			elseif not unlocked then "LOCKED"
			else "SELECT"
		statusLbl.TextColor3 = if isEquipped
			then Theme.Success
			elseif not selectable then Theme.Danger
			else Theme.Aether
		statusLbl.TextSize = 9
		statusLbl.TextXAlignment = Enum.TextXAlignment.Right
		statusLbl.Parent = card

		local subLbl = Instance.new("TextLabel")
		subLbl.Position = UDim2.fromOffset(10, 29)
		subLbl.Size = UDim2.new(1, -20, 0, 16)
		subLbl.BackgroundTransparency = 1
		subLbl.Font = Enum.Font.GothamMedium
		subLbl.Text = subtitle
		subLbl.TextColor3 = Theme.TextMuted
		subLbl.TextSize = 10
		subLbl.TextTruncate = Enum.TextTruncate.AtEnd
		subLbl.TextXAlignment = Enum.TextXAlignment.Left
		subLbl.Parent = card

		local lockRow = Instance.new("TextLabel")
		lockRow.Position = UDim2.fromOffset(10, 49)
		lockRow.Size = UDim2.new(1, -20, 0, 16)
		lockRow.BackgroundTransparency = 1
		lockRow.Font = Enum.Font.GothamBold
		local footerText = if not unlocked
			then lockLabel
			elseif not allowedForClass then "Not permitted by equipped Class"
			elseif def.PackId ~= "" and def.PackId ~= ContentIds.Packs.Base then ("Vigil Pack: " .. getPackDisplayName(def.PackId))
			else "Base Kit"
		lockRow.Text = footerText
		lockRow.TextColor3 = if not selectable then Theme.Gold else Theme.TextDim
		lockRow.TextSize = 9
		lockRow.TextTruncate = Enum.TextTruncate.AtEnd
		lockRow.TextXAlignment = Enum.TextXAlignment.Left
		lockRow.Parent = card

		card.MouseEnter:Connect(function()
			card.BackgroundColor3 = if isEquipped then Theme.CardSelected else Theme.CardHover
			stroke.Thickness = 1.8
		end)
		card.MouseLeave:Connect(function()
			card.BackgroundColor3 = if isEquipped
				then Theme.CardSelected
				elseif not selectable then Theme.CardDisabled
				else Theme.CardBg
			stroke.Thickness = if isEquipped or isFocused then 1.8 else 1.1
		end)

		card.Activated:Connect(function()
			_previewFocusKind = kind
			_previewFocusId = def.Id
			if selectable and _remotes ~= nil then
				if kind == "Class" then
					_remotes.LoadoutAction:FireServer("SetClass", def.Id)
				elseif kind == "Race" then
					_remotes.LoadoutAction:FireServer("SetRace", def.Id)
				else
					_remotes.LoadoutAction:FireServer("SetStarterWeapon", def.Id)
				end
			else
				renderAll()
			end
		end)
	end

	for _, cDef in ipairs(classes) do
		local hp = cDef.BaseStats["MaxHP"] or 100
		local mana = cDef.BaseStats["MaxMana"] or 100
		local atk = cDef.BaseStats["AttackPower"] or 10
		addLoadoutCard(
			classCol,
			"Class",
			cDef,
			cDef.Id == loadout.ClassId,
			string.format("HP %d  ·  Mana %d  ·  ATK %d", hp, mana, atk),
			true
		)
	end

	for _, rDef in ipairs(races) do
		local bonuses: { string } = {}
		local keys: { string } = {}
		for k in pairs(rDef.StatBonuses) do
			table.insert(keys, k)
		end
		table.sort(keys)
		for _, k in ipairs(keys) do
			local v = rDef.StatBonuses[k]
			table.insert(bonuses, string.format("%s %+g", k, v))
		end
		local sub = if #bonuses > 0 then table.concat(bonuses, " · ") else "Balanced Lineage"
		addLoadoutCard(raceCol, "Race", rDef, rDef.Id == loadout.RaceId, sub, true)
	end

	for _, wDef in ipairs(weapons) do
		local allowed = true
		if activeClassDef ~= nil and activeClassDef.AllowedStarterWeapons ~= nil then
			allowed = containsString(activeClassDef.AllowedStarterWeapons, wDef.Id)
		end
		addLoadoutCard(
			weaponCol,
			"Weapon",
			wDef,
			wDef.Id == loadout.StarterWeaponId,
			string.format("DMG %d  ·  %d-Hit Combo  ·  M2 %d Mana", wDef.BaseDamage, #wDef.ComboSteps, wDef.M2ManaCost),
			allowed
		)
	end

	-- Right Inspector Preview Panel
	local inspector = Instance.new("Frame")
	inspector.Name = "LoadoutInspector"
	inspector.AnchorPoint = Vector2.new(1, 0)
	inspector.Position = UDim2.fromScale(1, 0)
	inspector.Size = UDim2.new(0, 334, 1, 0)
	inspector.BackgroundColor3 = Theme.PanelBg
	inspector.BackgroundTransparency = 0.06
	inspector.BorderSizePixel = 0
	inspector.Parent = container
	addCorner(inspector, 8)
	addStroke(inspector, Theme.AetherDim, 1.3)

	local inspScroll = Instance.new("ScrollingFrame")
	inspScroll.Position = UDim2.fromOffset(14, 12)
	inspScroll.Size = UDim2.new(1, -28, 1, -24)
	inspScroll.BackgroundTransparency = 1
	inspScroll.BorderSizePixel = 0
	inspScroll.ScrollBarThickness = 4
	inspScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	inspScroll.CanvasSize = UDim2.fromScale(0, 0)
	inspScroll.Parent = inspector

	local inspLayout = Instance.new("UIListLayout")
	inspLayout.FillDirection = Enum.FillDirection.Vertical
	inspLayout.Padding = UDim.new(0, 8)
	inspLayout.Parent = inspScroll

	local function addInspText(text: string, font: Enum.Font, size: number, color: Color3, height: number?): ()
		local l = Instance.new("TextLabel")
		l.AutomaticSize = if height == nil then Enum.AutomaticSize.Y else Enum.AutomaticSize.None
		l.Size = UDim2.new(1, 0, 0, height or 0)
		l.BackgroundTransparency = 1
		l.Font = font
		l.Text = text
		l.TextColor3 = color
		l.TextSize = size
		l.TextWrapped = true
		l.TextXAlignment = Enum.TextXAlignment.Left
		l.Parent = inspScroll
	end

	-- Determine previewed item (if locked/focused) AND current active build summary
	local focusedDef = if _previewFocusId ~= nil then ContentRegistry:GetById(_previewFocusId) else nil
	local currentClassDef = activeClassDef
	local rawRace = ContentRegistry:GetById(loadout.RaceId)
	local currentRaceDef: ContentTypes.RaceDef? = if rawRace ~= nil and ContentRegistry:GetCategory(loadout.RaceId) == "Races"
		then (rawRace :: unknown) :: ContentTypes.RaceDef
		else nil
	local rawWeapon = ContentRegistry:GetById(loadout.StarterWeaponId)
	local currentWeaponDef: ContentTypes.WeaponDef? = if rawWeapon ~= nil and ContentRegistry:GetCategory(loadout.StarterWeaponId) == "Weapons"
		then (rawWeapon :: unknown) :: ContentTypes.WeaponDef
		else nil

	addInspText("ACTIVE BUILD PREVIEW", Enum.Font.GothamBlack, 12, Theme.Aether, 18)

	local effectiveStats: { [string]: number } = {}
	if currentClassDef ~= nil then
		for k, v in pairs(currentClassDef.BaseStats) do
			effectiveStats[k] = v
		end
	end
	if currentRaceDef ~= nil then
		for k, v in pairs(currentRaceDef.StatBonuses) do
			effectiveStats[k] = (effectiveStats[k] or 0) + v
		end
	end

	local statSummary = string.format(
		"MaxHP: %g   |   MaxMana: %g   |   Poise: %g\nAttackPower: %g   |   MoveSpeed: %g   |   AtkSpd: %.2fx",
		effectiveStats["MaxHP"] or 100,
		effectiveStats["MaxMana"] or 100,
		effectiveStats["MaxPoise"] or 100,
		effectiveStats["AttackPower"] or 10,
		effectiveStats["MoveSpeed"] or 16,
		effectiveStats["AttackSpeed"] or 1.0
	)
	addInspText(statSummary, Enum.Font.GothamBold, 11, Theme.TextBone, nil)

	if currentClassDef ~= nil then
		addInspText("CLASS  ·  " .. currentClassDef.Name, Enum.Font.GothamBold, 12, Theme.Aether, nil)
		addInspText(currentClassDef.Description, Enum.Font.Gotham, 11, Theme.TextMuted, nil)
	end

	if currentRaceDef ~= nil then
		addInspText("RACE  ·  " .. currentRaceDef.Name, Enum.Font.GothamBold, 12, Theme.Ember, nil)
		addInspText(currentRaceDef.Description, Enum.Font.Gotham, 11, Theme.TextMuted, nil)
	end

	if currentWeaponDef ~= nil then
		addInspText("WEAPON KIT  ·  " .. currentWeaponDef.Name, Enum.Font.GothamBold, 12, Theme.Gold, nil)
		addInspText(
			string.format(
				"Base Damage: %d  |  Combo Chain: %d Hits  |  Crit Mult: %.2fx\nM2 Skill: %d Mana, %.1fs Cooldown",
				currentWeaponDef.BaseDamage,
				#currentWeaponDef.ComboSteps,
				currentWeaponDef.CriticalDamageMult,
				currentWeaponDef.M2ManaCost,
				currentWeaponDef.M2Cooldown
			),
			Enum.Font.GothamMedium,
			11,
			Theme.TextBone,
			nil
		)
		addInspText(currentWeaponDef.Description, Enum.Font.Gotham, 11, Theme.TextMuted, nil)
	end

	if focusedDef ~= nil then
		local unlocked, lockLabel = isItemUnlockedForLocal(focusedDef)
		if not unlocked then
			addInspText("INSPECTING LOCKED ITEM  ·  " .. focusedDef.Name, Enum.Font.GothamBold, 12, Theme.Danger, nil)
			addInspText(focusedDef.Description, Enum.Font.Gotham, 11, Theme.TextMuted, nil)
			addInspText("Requirement: " .. lockLabel, Enum.Font.GothamBold, 11, Theme.Gold, nil)

			if focusedDef.Unlock.Method == "Shards" then
				local jumpBtn = createButton(
					inspScroll,
					"JumpToShop",
					"Open Meta-Unlock Shop",
					UDim2.new(1, 0, 0, 32),
					Theme.Gold
				)
				jumpBtn.Activated:Connect(function()
					_activeTab = "Shop"
					_shopCategoryFilter = "All"
					if _remotes ~= nil then
						_remotes.MetaShopAction:FireServer("GetCatalog")
					end
					renderAll()
				end)
			end
		end
	end
end

local function renderCampaignTab(container: Frame): ()
	local config = getEffectiveConfig()
	local hostControlsEnabled = isLocalHost()
	local acts = collectActs()
	local packs = getKnownPacksFallback()

	-- Left column: Acts / Campaigns
	local leftCol = Instance.new("Frame")
	leftCol.Name = "ActsColumn"
	leftCol.Size = UDim2.new(0.52, -8, 1, 0)
	leftCol.BackgroundColor3 = Theme.PanelBg
	leftCol.BackgroundTransparency = 0.08
	leftCol.BorderSizePixel = 0
	leftCol.Parent = container
	addCorner(leftCol, 8)
	addStroke(leftCol, Theme.StrokeMuted, 1.1)

	local leftHeader = Instance.new("TextLabel")
	leftHeader.Position = UDim2.fromOffset(14, 10)
	leftHeader.Size = UDim2.new(1, -28, 0, 22)
	leftHeader.BackgroundTransparency = 1
	leftHeader.Font = Enum.Font.GothamBlack
	leftHeader.Text = "CAMPAIGN & VIGIL SELECTION"
	leftHeader.TextColor3 = Theme.Aether
	leftHeader.TextSize = 13
	leftHeader.TextXAlignment = Enum.TextXAlignment.Left
	leftHeader.Parent = leftCol

	local actScroll = Instance.new("ScrollingFrame")
	actScroll.Position = UDim2.fromOffset(12, 38)
	actScroll.Size = UDim2.new(1, -24, 1, -48)
	actScroll.BackgroundTransparency = 1
	actScroll.BorderSizePixel = 0
	actScroll.ScrollBarThickness = 5
	actScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	actScroll.CanvasSize = UDim2.fromScale(0, 0)
	actScroll.Parent = leftCol

	local actList = Instance.new("UIListLayout")
	actList.FillDirection = Enum.FillDirection.Vertical
	actList.Padding = UDim.new(0, 10)
	actList.Parent = actScroll

	for _, actDef in ipairs(acts) do
		local isSelected = (config.ActId == actDef.Id)
		local packId = if actDef.PackId ~= "" then actDef.PackId else ContentIds.Packs.Base
		local ownsPack = _ownedPackIds[packId] == true
		local hostShared = not ownsPack and _party ~= nil and not hostControlsEnabled and containsString(config.EnabledPackIds, packId)
		local unlocked, lockLabel = isItemUnlockedForLocal(actDef)
		local canPick = hostControlsEnabled and unlocked

		local card = Instance.new("TextButton")
		card.Name = "Act_" .. actDef.Id
		card.Size = UDim2.new(1, -4, 0, 114)
		card.BackgroundColor3 = if isSelected
			then Theme.CardSelected
			elseif canPick or hostShared then Theme.CardBg
			else Theme.CardDisabled
		card.BackgroundTransparency = 0.04
		card.BorderSizePixel = 0
		card.AutoButtonColor = false
		card.Active = true
		card.Text = ""
		card.Parent = actScroll
		addCorner(card, 8)
		addStroke(
			card,
			if isSelected then Theme.Aether elseif hostShared then Theme.Spirit else Theme.StrokeMuted,
			if isSelected then 2.0 else 1.2
		)

		local vigilTag = Instance.new("TextLabel")
		vigilTag.Position = UDim2.fromOffset(12, 8)
		vigilTag.Size = UDim2.new(0.65, 0, 0, 16)
		vigilTag.BackgroundTransparency = 1
		vigilTag.Font = Enum.Font.GothamBold
		vigilTag.Text = string.upper(getPackDisplayName(packId))
		vigilTag.TextColor3 = if packId == ContentIds.Packs.Base then Theme.Aether else Theme.Spirit
		vigilTag.TextSize = 10
		vigilTag.TextXAlignment = Enum.TextXAlignment.Left
		vigilTag.Parent = card

		local statusBadge = Instance.new("TextLabel")
		statusBadge.AnchorPoint = Vector2.new(1, 0)
		statusBadge.Position = UDim2.new(1, -12, 0, 8)
		statusBadge.Size = UDim2.fromOffset(124, 16)
		statusBadge.BackgroundTransparency = 1
		statusBadge.Font = Enum.Font.GothamBold
		statusBadge.Text = if isSelected
			then "SELECTED"
			elseif hostShared then "HOST SHARED"
			elseif not unlocked then string.upper(lockLabel)
			elseif not hostControlsEnabled then "HOST CONTROLS"
			else "OWNED"
		statusBadge.TextColor3 = if isSelected
			then Theme.Success
			elseif hostShared then Theme.Aether
			elseif not unlocked then Theme.Gold
			else Theme.TextMuted
		statusBadge.TextSize = 10
		statusBadge.TextXAlignment = Enum.TextXAlignment.Right
		statusBadge.Parent = card

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Position = UDim2.fromOffset(12, 26)
		nameLbl.Size = UDim2.new(1, -24, 0, 22)
		nameLbl.BackgroundTransparency = 1
		nameLbl.Font = Enum.Font.GothamBlack
		nameLbl.Text = actDef.Name
		nameLbl.TextColor3 = Theme.TextBone
		nameLbl.TextSize = 15
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.Parent = card

		local descLbl = Instance.new("TextLabel")
		descLbl.Position = UDim2.fromOffset(12, 50)
		descLbl.Size = UDim2.new(1, -24, 0, 34)
		descLbl.BackgroundTransparency = 1
		descLbl.Font = Enum.Font.Gotham
		descLbl.Text = actDef.Description
		descLbl.TextColor3 = Theme.TextMuted
		descLbl.TextSize = 11
		descLbl.TextWrapped = true
		descLbl.TextXAlignment = Enum.TextXAlignment.Left
		descLbl.TextYAlignment = Enum.TextYAlignment.Top
		descLbl.Parent = card

		local bossLbl = Instance.new("TextLabel")
		bossLbl.Position = UDim2.fromOffset(12, 88)
		bossLbl.Size = UDim2.new(1, -24, 0, 18)
		bossLbl.BackgroundTransparency = 1
		bossLbl.Font = Enum.Font.GothamMedium
		bossLbl.Text = string.format(
			"Act Boss: %s   |   Base Reward: %d Shards",
			lookupDisplayName(actDef.BossMonsterId),
			actDef.BaseShardReward
		)
		bossLbl.TextColor3 = Theme.Gold
		bossLbl.TextSize = 10
		bossLbl.TextXAlignment = Enum.TextXAlignment.Left
		bossLbl.Parent = card

		if canPick then
			card.Activated:Connect(function()
				local nextPacks = table.clone(config.EnabledPackIds)
				if not containsString(nextPacks, packId) then
					table.insert(nextPacks, packId)
				end
				applyConfigPatch({
					ActId = actDef.Id,
					EnabledPackIds = nextPacks,
				})
			end)
		end
	end

	-- Right column: Registered DLC Vigils / Effigies + Mix-and-Match & Run Config
	local rightCol = Instance.new("Frame")
	rightCol.Name = "PacksAndConfigColumn"
	rightCol.AnchorPoint = Vector2.new(1, 0)
	rightCol.Position = UDim2.fromScale(1, 0)
	rightCol.Size = UDim2.new(0.48, -8, 1, 0)
	rightCol.BackgroundColor3 = Theme.PanelBg
	rightCol.BackgroundTransparency = 0.08
	rightCol.BorderSizePixel = 0
	rightCol.Parent = container
	addCorner(rightCol, 8)
	addStroke(rightCol, Theme.StrokeMuted, 1.1)

	local rightHeader = Instance.new("TextLabel")
	rightHeader.Position = UDim2.fromOffset(14, 10)
	rightHeader.Size = UDim2.new(1, -28, 0, 22)
	rightHeader.BackgroundTransparency = 1
	rightHeader.Font = Enum.Font.GothamBlack
	rightHeader.Text = "VIGIL & EFFIGY PACKS  ·  HOST MODIFIERS"
	rightHeader.TextColor3 = Theme.Spirit
	rightHeader.TextSize = 13
	rightHeader.TextXAlignment = Enum.TextXAlignment.Left
	rightHeader.Parent = rightCol

	local rightScroll = Instance.new("ScrollingFrame")
	rightScroll.Position = UDim2.fromOffset(12, 38)
	rightScroll.Size = UDim2.new(1, -24, 1, -48)
	rightScroll.BackgroundTransparency = 1
	rightScroll.BorderSizePixel = 0
	rightScroll.ScrollBarThickness = 5
	rightScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	rightScroll.CanvasSize = UDim2.fromScale(0, 0)
	rightScroll.Parent = rightCol

	local rightList = Instance.new("UIListLayout")
	rightList.FillDirection = Enum.FillDirection.Vertical
	rightList.Padding = UDim.new(0, 8)
	rightList.Parent = rightScroll

	for _, pack in ipairs(packs) do
		local enabled = containsString(config.EnabledPackIds, pack.Id)
		local isHostShared = enabled and not pack.Owned and _party ~= nil and not hostControlsEnabled
		local canToggle = hostControlsEnabled and pack.Owned and not pack.IsBase

		local pCard = Instance.new("TextButton")
		pCard.Name = "Pack_" .. pack.Id
		pCard.Size = UDim2.new(1, -4, 0, 66)
		pCard.BackgroundColor3 = if enabled then Theme.CardSelected else Theme.CardBg
		pCard.BackgroundTransparency = 0.06
		pCard.BorderSizePixel = 0
		pCard.AutoButtonColor = false
		pCard.Active = true
		pCard.Text = ""
		pCard.Parent = rightScroll
		addCorner(pCard, 7)
		addStroke(
			pCard,
			if isHostShared then Theme.Aether elseif enabled then Theme.Success else Theme.StrokeMuted,
			1.2
		)

		local pTitle = Instance.new("TextLabel")
		pTitle.Position = UDim2.fromOffset(12, 7)
		pTitle.Size = UDim2.new(0.62, 0, 0, 18)
		pTitle.BackgroundTransparency = 1
		pTitle.Font = Enum.Font.GothamBold
		pTitle.Text = if pack.IsBase then "The First Vigil (Base)" else pack.Name
		pTitle.TextColor3 = Theme.TextBone
		pTitle.TextSize = 13
		pTitle.TextTruncate = Enum.TextTruncate.AtEnd
		pTitle.TextXAlignment = Enum.TextXAlignment.Left
		pTitle.Parent = pCard

		local badge = Instance.new("TextLabel")
		badge.AnchorPoint = Vector2.new(1, 0)
		badge.Position = UDim2.new(1, -10, 0, 7)
		badge.Size = UDim2.fromOffset(128, 18)
		badge.BackgroundTransparency = 1
		badge.Font = Enum.Font.GothamBold
		badge.Text = if pack.IsBase
			then "OWNED · ACTIVE"
			elseif isHostShared then "HOST SHARED"
			elseif pack.Owned and enabled then "OWNED · ENABLED"
			elseif pack.Owned then "OWNED · OFF"
			else "NOT OWNED"
		badge.TextColor3 = if isHostShared
			then Theme.Aether
			elseif pack.Owned and enabled then Theme.Success
			elseif pack.Owned then Theme.TextMuted
			else Theme.Gold
		badge.TextSize = 10
		badge.TextXAlignment = Enum.TextXAlignment.Right
		badge.Parent = pCard

		local pDesc = Instance.new("TextLabel")
		pDesc.Position = UDim2.fromOffset(12, 28)
		pDesc.Size = UDim2.new(1, -24, 0, 32)
		pDesc.BackgroundTransparency = 1
		pDesc.Font = Enum.Font.Gotham
		pDesc.Text = if isHostShared
			then (pack.Description .. " (Shared by Party Host; unlocks bank as PendingPackUnlocks.)")
			else pack.Description
		pDesc.TextColor3 = Theme.TextMuted
		pDesc.TextSize = 10
		pDesc.TextWrapped = true
		pDesc.TextXAlignment = Enum.TextXAlignment.Left
		pDesc.TextYAlignment = Enum.TextYAlignment.Top
		pDesc.Parent = pCard

		if canToggle then
			pCard.Activated:Connect(function()
				local updated: { string } = {}
				if enabled then
					for _, id in ipairs(config.EnabledPackIds) do
						if id ~= pack.Id then
							table.insert(updated, id)
						end
					end
				else
					updated = table.clone(config.EnabledPackIds)
					table.insert(updated, pack.Id)
				end
				applyConfigPatch({ EnabledPackIds = updated })
			end)
		end
	end

	-- Mix-and-Match + MaxPlayers / Difficulty toggles
	local modHeader = Instance.new("TextLabel")
	modHeader.Size = UDim2.new(1, 0, 0, 20)
	modHeader.BackgroundTransparency = 1
	modHeader.Font = Enum.Font.GothamBold
	modHeader.Text = if hostControlsEnabled
		then "RUN CONFIGURATION (HOST)"
		else "RUN CONFIGURATION (VIEWING HOST SETTINGS)"
	modHeader.TextColor3 = Theme.TextMuted
	modHeader.TextSize = 11
	modHeader.TextXAlignment = Enum.TextXAlignment.Left
	modHeader.Parent = rightScroll

	local function addToggleRow(labelText: string, fieldKey: string, currentVal: boolean): ()
		local btn = createButton(
			rightScroll,
			"Toggle_" .. fieldKey,
			string.format("%s:  %s", labelText, if currentVal then "ON" else "OFF"),
			UDim2.new(1, -4, 0, 32),
			if currentVal then Theme.Aether else Theme.StrokeMuted
		)
		btn.Active = hostControlsEnabled
		btn.TextColor3 = if currentVal then Theme.Aether else Theme.TextMuted
		if hostControlsEnabled then
			btn.Activated:Connect(function()
				local patch: { [string]: unknown } = {}
				patch[fieldKey] = not currentVal
				applyConfigPatch(patch)
			end)
		end
	end

	addToggleRow("Mix Monsters Across Enabled Packs", "MixMonsters", config.MixMonsters)
	addToggleRow("Mix Weapons Across Enabled Packs", "MixWeapons", config.MixWeapons)
	addToggleRow("Mix Encounters Across Enabled Packs", "MixEncounters", config.MixEncounters)

	local numRow = Instance.new("Frame")
	numRow.Size = UDim2.new(1, -4, 0, 34)
	numRow.BackgroundTransparency = 1
	numRow.Parent = rightScroll

	local numLayout = Instance.new("UIListLayout")
	numLayout.FillDirection = Enum.FillDirection.Horizontal
	numLayout.Padding = UDim.new(0, 8)
	numLayout.Parent = numRow

	local maxPBtn = createButton(
		numRow,
		"MaxPlayersBtn",
		string.format("Max Players: %d", config.MaxPlayers),
		UDim2.new(0.5, -4, 1, 0),
		Theme.StrokeMuted
	)
	maxPBtn.Active = hostControlsEnabled
	if hostControlsEnabled then
		maxPBtn.Activated:Connect(function()
			local minAllowed = if _party ~= nil then math.max(1, #_party.Members) else 1
			local nextMax = (config.MaxPlayers % 4) + 1
			if nextMax < minAllowed then
				nextMax = minAllowed
			end
			applyConfigPatch({ MaxPlayers = nextMax })
		end)
	end

	local diffVal = config.Difficulty or 1
	local diffBtn = createButton(
		numRow,
		"DifficultyBtn",
		string.format("Difficulty Tier: %d", diffVal),
		UDim2.new(0.5, -4, 1, 0),
		Theme.StrokeMuted
	)
	diffBtn.Active = hostControlsEnabled
	if hostControlsEnabled then
		diffBtn.Activated:Connect(function()
			local nextDiff = (diffVal % 3) + 1
			applyConfigPatch({ Difficulty = nextDiff })
		end)
	end
end

local function renderShopTab(container: Frame): ()
	local panel = Instance.new("Frame")
	panel.Size = UDim2.fromScale(1, 1)
	panel.BackgroundColor3 = Theme.PanelBg
	panel.BackgroundTransparency = 0.08
	panel.BorderSizePixel = 0
	panel.Parent = container
	addCorner(panel, 8)
	addStroke(panel, Theme.Gold, 1.1)

	-- Dynamic category filter bar
	local filterBar = Instance.new("Frame")
	filterBar.Position = UDim2.fromOffset(14, 10)
	filterBar.Size = UDim2.new(1, -28, 0, 32)
	filterBar.BackgroundTransparency = 1
	filterBar.Parent = panel

	local filterLayout = Instance.new("UIListLayout")
	filterLayout.FillDirection = Enum.FillDirection.Horizontal
	filterLayout.Padding = UDim.new(0, 6)
	filterLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	filterLayout.Parent = filterBar

	local categories: { string } = { "All" }
	local seenCat: { [string]: boolean } = { All = true }
	for _, entry in ipairs(_catalog) do
		if not seenCat[entry.Category] then
			seenCat[entry.Category] = true
			table.insert(categories, entry.Category)
		end
	end
	table.sort(categories, function(a: string, b: string): boolean
		if a == "All" then
			return true
		end
		if b == "All" then
			return false
		end
		return a < b
	end)

	for _, cat in ipairs(categories) do
		local selected = (_shopCategoryFilter == cat)
		local fBtn = createButton(
			filterBar,
			"Cat_" .. cat,
			cat,
			UDim2.fromOffset(82, 28),
			if selected then Theme.Gold else Theme.StrokeMuted
		)
		fBtn.TextSize = 11
		fBtn.TextColor3 = if selected then Theme.Gold else Theme.TextBone
		if selected then
			fBtn.BackgroundColor3 = Color3.fromRGB(46, 38, 22)
		end
		local capturedCat = cat
		fBtn.Activated:Connect(function()
			_shopCategoryFilter = capturedCat
			renderAll()
		end)
	end

	local refreshBtn = createButton(
		panel,
		"RefreshShop",
		"Refresh Catalog",
		UDim2.fromOffset(124, 28),
		Theme.AetherDim
	)
	refreshBtn.AnchorPoint = Vector2.new(1, 0)
	refreshBtn.Position = UDim2.new(1, -14, 0, 12)
	refreshBtn.TextSize = 11
	refreshBtn.Activated:Connect(function()
		if _remotes ~= nil then
			_remotes.MetaShopAction:FireServer("GetCatalog")
		end
	end)

	local gridScroll = Instance.new("ScrollingFrame")
	gridScroll.Position = UDim2.fromOffset(14, 52)
	gridScroll.Size = UDim2.new(1, -28, 1, -64)
	gridScroll.BackgroundTransparency = 1
	gridScroll.BorderSizePixel = 0
	gridScroll.ScrollBarThickness = 6
	gridScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	gridScroll.CanvasSize = UDim2.fromScale(0, 0)
	gridScroll.Parent = panel

	local filtered: { ShopEntryView } = {}
	for _, entry in ipairs(_catalog) do
		if _shopCategoryFilter == "All" or entry.Category == _shopCategoryFilter then
			table.insert(filtered, entry)
		end
	end

	if #filtered == 0 then
		local emptyLbl = Instance.new("TextLabel")
		emptyLbl.Size = UDim2.new(1, 0, 0, 80)
		emptyLbl.BackgroundTransparency = 1
		emptyLbl.Font = Enum.Font.GothamMedium
		emptyLbl.Text = "No shard-purchasable unlocks found for this category."
		emptyLbl.TextColor3 = Theme.TextMuted
		emptyLbl.TextSize = 13
		emptyLbl.Parent = gridScroll
		return
	end

	local gridLayout = Instance.new("UIGridLayout")
	gridLayout.CellSize = UDim2.fromOffset(276, 134)
	gridLayout.CellPadding = UDim2.fromOffset(12, 12)
	gridLayout.SortOrder = Enum.SortOrder.LayoutOrder
	gridLayout.Parent = gridScroll

	local playerShards = if _profile ~= nil then _profile.AetherShards else 0

	for idx, entry in ipairs(filtered) do
		local card = Instance.new("Frame")
		card.Name = "Shop_" .. entry.ContentId
		card.LayoutOrder = idx
		card.BackgroundColor3 = if entry.IsUnlocked then Theme.CardSelected else Theme.CardBg
		card.BackgroundTransparency = 0.05
		card.BorderSizePixel = 0
		card.Parent = gridScroll
		addCorner(card, 8)
		addStroke(
			card,
			if entry.IsUnlocked then Theme.Success elseif entry.CanAfford and entry.OwnsPack then Theme.Gold else Theme.StrokeMuted,
			1.3
		)

		local tag = Instance.new("TextLabel")
		tag.Position = UDim2.fromOffset(12, 8)
		tag.Size = UDim2.new(1, -24, 0, 14)
		tag.BackgroundTransparency = 1
		tag.Font = Enum.Font.GothamBold
		tag.Text = string.format("%s  ·  %s", string.upper(entry.Category), string.upper(entry.PackId))
		tag.TextColor3 = Theme.Aether
		tag.TextSize = 10
		tag.TextXAlignment = Enum.TextXAlignment.Left
		tag.Parent = card

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Position = UDim2.fromOffset(12, 24)
		nameLbl.Size = UDim2.new(1, -24, 0, 20)
		nameLbl.BackgroundTransparency = 1
		nameLbl.Font = Enum.Font.GothamBlack
		nameLbl.Text = entry.Name
		nameLbl.TextColor3 = Theme.TextBone
		nameLbl.TextSize = 14
		nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.Parent = card

		local descLbl = Instance.new("TextLabel")
		descLbl.Position = UDim2.fromOffset(12, 46)
		descLbl.Size = UDim2.new(1, -24, 0, 42)
		descLbl.BackgroundTransparency = 1
		descLbl.Font = Enum.Font.Gotham
		descLbl.Text = entry.Description
		descLbl.TextColor3 = Theme.TextMuted
		descLbl.TextSize = 10
		descLbl.TextWrapped = true
		descLbl.TextXAlignment = Enum.TextXAlignment.Left
		descLbl.TextYAlignment = Enum.TextYAlignment.Top
		descLbl.Parent = card

		local canBuy = (not entry.IsUnlocked) and entry.OwnsPack and (playerShards >= entry.ShardCost)
		local btnText = if entry.IsUnlocked
			then "UNLOCKED"
			elseif not entry.OwnsPack then "PACK REQUIRED"
			elseif canBuy then string.format("UNLOCK  ·  %d SHARDS", entry.ShardCost)
			else string.format("NEED %d MORE SHARDS (%d)", entry.ShardCost - playerShards, entry.ShardCost)

		local buyBtn = createButton(
			card,
			"BuyButton",
			btnText,
			UDim2.new(1, -24, 0, 30),
			if entry.IsUnlocked then Theme.Success elseif canBuy then Theme.Gold else Theme.StrokeMuted
		)
		buyBtn.AnchorPoint = Vector2.new(0, 1)
		buyBtn.Position = UDim2.new(0, 12, 1, -10)
		buyBtn.Active = canBuy
		buyBtn.TextSize = 11
		buyBtn.TextColor3 = if entry.IsUnlocked
			then Theme.Success
			elseif canBuy then Theme.Gold
			else Theme.TextDim

		if canBuy then
			local capturedId = entry.ContentId
			buyBtn.Activated:Connect(function()
				if _remotes ~= nil then
					_remotes.MetaShopAction:FireServer("PurchaseUnlock", { ContentId = capturedId })
				end
			end)
		end
	end
end

local function renderPartyBar(): ()
	if _feedbackBar ~= nil then
		_feedbackBar.Text = _feedbackText
		_feedbackBar.TextColor3 = _feedbackColor
	end

	local left = _partyLeftFrame
	local right = _partyRightFrame
	if left == nil or right == nil then
		return
	end

	for _, child in ipairs(left:GetChildren()) do
		child:Destroy()
	end
	for _, child in ipairs(right:GetChildren()) do
		child:Destroy()
	end

	local localPlayer = Players.LocalPlayer
	local localUserId = if localPlayer ~= nil then localPlayer.UserId else 0
	local party = _party

	if party == nil then
		local title = Instance.new("TextLabel")
		title.Position = UDim2.fromOffset(0, 4)
		title.Size = UDim2.new(1, 0, 0, 18)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.GothamBold
		title.Text = string.format(
			"NOT IN A PARTY  ·  SELECTED VIGIL: %s",
			string.upper(lookupDisplayName(_pendingConfig.ActId))
		)
		title.TextColor3 = Theme.TextBone
		title.TextSize = 12
		title.TextXAlignment = Enum.TextXAlignment.Left
		title.Parent = left

		local openRow = Instance.new("Frame")
		openRow.Position = UDim2.fromOffset(0, 26)
		openRow.Size = UDim2.new(1, 0, 0, 44)
		openRow.BackgroundTransparency = 1
		openRow.Parent = left

		local openLayout = Instance.new("UIListLayout")
		openLayout.FillDirection = Enum.FillDirection.Horizontal
		openLayout.Padding = UDim.new(0, 8)
		openLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		openLayout.Parent = openRow

		if #_openParties == 0 then
			local hint = Instance.new("TextLabel")
			hint.Size = UDim2.new(1, 0, 1, 0)
			hint.BackgroundTransparency = 1
			hint.Font = Enum.Font.Gotham
			hint.Text = "Create a Party to embark solo or invite co-op allies in this Lobby server."
			hint.TextColor3 = Theme.TextMuted
			hint.TextSize = 12
			hint.TextXAlignment = Enum.TextXAlignment.Left
			hint.Parent = openRow
		else
			for _, openParty in ipairs(_openParties) do
				local joinBtn = createButton(
					openRow,
					"Join_" .. openParty.PartyId,
					string.format(
						"Join %s's Party (%d/%d · %s)",
						openParty.HostName,
						openParty.MemberCount,
						openParty.MaxPlayers,
						lookupDisplayName(openParty.ActId)
					),
					UDim2.fromOffset(260, 36),
					Theme.Aether
				)
				joinBtn.TextSize = 11
				joinBtn.TextTruncate = Enum.TextTruncate.AtEnd
				local capturedPartyId = openParty.PartyId
				joinBtn.Activated:Connect(function()
					if _remotes ~= nil then
						_remotes.LobbyAction:FireServer("JoinParty", { PartyId = capturedPartyId })
					end
				end)
			end
		end

		local rightLayout = Instance.new("UIListLayout")
		rightLayout.FillDirection = Enum.FillDirection.Horizontal
		rightLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
		rightLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		rightLayout.Padding = UDim.new(0, 10)
		rightLayout.Parent = right

		local createBtn = createButton(
			right,
			"CreatePartyButton",
			"Create Party",
			UDim2.fromOffset(180, 44),
			Theme.Aether
		)
		createBtn.TextSize = 14
		createBtn.BackgroundColor3 = Theme.CardSelected
		createBtn.Activated:Connect(function()
			if _remotes ~= nil then
				_remotes.LobbyAction:FireServer("CreateParty", {
					ActId = _pendingConfig.ActId,
					EnabledPackIds = table.clone(_pendingConfig.EnabledPackIds),
					MixMonsters = _pendingConfig.MixMonsters,
					MixWeapons = _pendingConfig.MixWeapons,
					MixEncounters = _pendingConfig.MixEncounters,
					MaxPlayers = _pendingConfig.MaxPlayers,
					Difficulty = _pendingConfig.Difficulty,
				})
			end
		end)
		return
	end

	-- Active Party members strip
	local partyHeader = Instance.new("TextLabel")
	partyHeader.Position = UDim2.fromOffset(0, 2)
	partyHeader.Size = UDim2.new(1, 0, 0, 16)
	partyHeader.BackgroundTransparency = 1
	partyHeader.Font = Enum.Font.GothamBold
	partyHeader.Text = string.format(
		"PARTY (%d/%d)  ·  %s  ·  %d Pack%s Active",
		#party.Members,
		party.Config.MaxPlayers,
		string.upper(lookupDisplayName(party.Config.ActId)),
		#party.Config.EnabledPackIds,
		if #party.Config.EnabledPackIds == 1 then "" else "s"
	)
	partyHeader.TextColor3 = Theme.Aether
	partyHeader.TextSize = 11
	partyHeader.TextXAlignment = Enum.TextXAlignment.Left
	partyHeader.Parent = left

	local membersRow = Instance.new("Frame")
	membersRow.Position = UDim2.fromOffset(0, 22)
	membersRow.Size = UDim2.new(1, 0, 0, 48)
	membersRow.BackgroundTransparency = 1
	membersRow.Parent = left

	local memLayout = Instance.new("UIListLayout")
	memLayout.FillDirection = Enum.FillDirection.Horizontal
	memLayout.Padding = UDim.new(0, 8)
	memLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	memLayout.Parent = membersRow

	local localIsReady = false
	local allReady = (#party.Members > 0)
	local hostLocal = (party.HostUserId == localUserId)

	for _, member in ipairs(party.Members) do
		if member.UserId == localUserId then
			localIsReady = member.IsReady
		end
		if not member.IsReady then
			allReady = false
		end

		local chip = Instance.new("Frame")
		chip.Name = "Member_" .. tostring(member.UserId)
		chip.Size = UDim2.fromOffset(188, 44)
		chip.BackgroundColor3 = Theme.CardBg
		chip.BackgroundTransparency = 0.05
		chip.BorderSizePixel = 0
		chip.Parent = membersRow
		addCorner(chip, 6)
		addStroke(chip, if member.IsReady then Theme.Success else Theme.StrokeMuted, 1.3)

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Position = UDim2.fromOffset(8, 4)
		nameLbl.Size = UDim2.new(1, -64, 0, 16)
		nameLbl.BackgroundTransparency = 1
		nameLbl.Font = Enum.Font.GothamBold
		nameLbl.Text = if member.IsHost then (member.Name .. " [HOST]") else member.Name
		nameLbl.TextColor3 = if member.IsHost then Theme.Gold else Theme.TextBone
		nameLbl.TextSize = 11
		nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.Parent = chip

		local rdyLbl = Instance.new("TextLabel")
		rdyLbl.AnchorPoint = Vector2.new(1, 0)
		rdyLbl.Position = UDim2.new(1, -6, 0, 4)
		rdyLbl.Size = UDim2.fromOffset(56, 16)
		rdyLbl.BackgroundTransparency = 1
		rdyLbl.Font = Enum.Font.GothamBold
		rdyLbl.Text = if member.IsReady then "READY" else "NOT RDY"
		rdyLbl.TextColor3 = if member.IsReady then Theme.Success else Theme.TextDim
		rdyLbl.TextSize = 9
		rdyLbl.TextXAlignment = Enum.TextXAlignment.Right
		rdyLbl.Parent = chip

		local kitLbl = Instance.new("TextLabel")
		kitLbl.Position = UDim2.fromOffset(8, 22)
		kitLbl.Size = UDim2.new(1, -16, 0, 16)
		kitLbl.BackgroundTransparency = 1
		kitLbl.Font = Enum.Font.Gotham
		kitLbl.Text = string.format(
			"%s · %s · %s",
			lookupDisplayName(member.Loadout.ClassId),
			lookupDisplayName(member.Loadout.RaceId),
			lookupDisplayName(member.Loadout.StarterWeaponId)
		)
		kitLbl.TextColor3 = Theme.TextMuted
		kitLbl.TextSize = 9
		kitLbl.TextTruncate = Enum.TextTruncate.AtEnd
		kitLbl.TextXAlignment = Enum.TextXAlignment.Left
		kitLbl.Parent = chip
	end

	-- Right controls: Leave/Disband + Ready Toggle + Start Run (Host)
	local rightLayout = Instance.new("UIListLayout")
	rightLayout.FillDirection = Enum.FillDirection.Horizontal
	rightLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
	rightLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rightLayout.Padding = UDim.new(0, 8)
	rightLayout.Parent = right

	local leaveBtn = createButton(
		right,
		"LeaveButton",
		if hostLocal then "Disband" else "Leave",
		UDim2.fromOffset(84, 42),
		Theme.Danger
	)
	leaveBtn.TextSize = 12
	leaveBtn.Active = not party.IsLaunching
	leaveBtn.Activated:Connect(function()
		if _remotes ~= nil then
			_remotes.LobbyAction:FireServer(if hostLocal then "DisbandParty" else "LeaveParty")
		end
	end)

	local readyBtn = createButton(
		right,
		"ReadyButton",
		if localIsReady then "Ready [ON]" else "Ready Up",
		UDim2.fromOffset(118, 42),
		if localIsReady then Theme.Success else Theme.Aether
	)
	readyBtn.TextSize = 13
	readyBtn.Active = not party.IsLaunching
	if localIsReady then
		readyBtn.BackgroundColor3 = Color3.fromRGB(22, 46, 36)
		readyBtn.TextColor3 = Theme.Success
	end
	readyBtn.Activated:Connect(function()
		if _remotes ~= nil then
			_remotes.LobbyAction:FireServer("SetReady", not localIsReady)
		end
	end)

	if hostLocal then
		local canLaunch = allReady and not party.IsLaunching
		local launchBtn = createButton(
			right,
			"StartRunButton",
			if party.IsLaunching then "Launching..." elseif canLaunch then "Start Run" else "Ready All to Start",
			UDim2.fromOffset(154, 42),
			if canLaunch then Theme.Gold else Theme.StrokeMuted
		)
		launchBtn.TextSize = 13
		launchBtn.Active = canLaunch
		launchBtn.TextColor3 = if canLaunch then Theme.Gold else Theme.TextDim
		if canLaunch then
			launchBtn.BackgroundColor3 = Color3.fromRGB(48, 38, 20)
			launchBtn.Activated:Connect(function()
				if _remotes ~= nil then
					_remotes.LobbyAction:FireServer("LaunchParty")
				end
			end)
		end
	end
end

renderAll = function(): ()
	if not _isOpen then
		return
	end
	renderHeader()
	local body = _workspaceBody
	if body ~= nil then
		for _, child in ipairs(body:GetChildren()) do
			child:Destroy()
		end
		if _activeTab == "Loadout" then
			renderLoadoutTab(body)
		elseif _activeTab == "Campaign" then
			renderCampaignTab(body)
		else
			renderShopTab(body)
		end
	end
	renderPartyBar()
end

local function buildGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("LobbyUi")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "LobbyUi"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 10
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	local root = Instance.new("Frame")
	root.Name = "LobbyRoot"
	root.Size = UDim2.fromScale(1, 1)
	root.BackgroundColor3 = Theme.BgOuter
	root.BackgroundTransparency = 0.08
	root.BorderSizePixel = 0
	root.Active = true
	root.Parent = gui

	-- 1. Top Title Header
	local header = Instance.new("Frame")
	header.Name = "TitleHeader"
	header.Position = UDim2.fromOffset(16, 12)
	header.Size = UDim2.new(1, -32, 0, 74)
	header.BackgroundColor3 = Theme.PanelBg
	header.BackgroundTransparency = 0.06
	header.BorderSizePixel = 0
	header.Parent = root
	addCorner(header, 9)
	addStroke(header, Theme.AetherDim, 1.3)

	local brandTitle = Instance.new("TextLabel")
	brandTitle.Name = "Brand"
	brandTitle.Position = UDim2.fromOffset(18, 10)
	brandTitle.Size = UDim2.fromOffset(220, 32)
	brandTitle.BackgroundTransparency = 1
	brandTitle.Font = Enum.Font.GothamBlack
	brandTitle.Text = "VESPERA"
	brandTitle.TextColor3 = Theme.TextBone
	brandTitle.TextSize = 26
	brandTitle.TextXAlignment = Enum.TextXAlignment.Left
	brandTitle.Parent = header

	local brandSub = Instance.new("TextLabel")
	brandSub.Position = UDim2.fromOffset(18, 44)
	brandSub.Size = UDim2.fromOffset(240, 18)
	brandSub.BackgroundTransparency = 1
	brandSub.Font = Enum.Font.GothamMedium
	brandSub.Text = if _isStudio then "SANCTUARY LOBBY  ·  STUDIO MODE" else "SANCTUARY LOBBY"
	brandSub.TextColor3 = Theme.Aether
	brandSub.TextSize = 11
	brandSub.TextXAlignment = Enum.TextXAlignment.Left
	brandSub.Parent = header

	-- Navigation tabs
	local tabHolder = Instance.new("Frame")
	tabHolder.Name = "NavTabs"
	tabHolder.AnchorPoint = Vector2.new(0.5, 0.5)
	tabHolder.Position = UDim2.new(0.47, 0, 0.5, 0)
	tabHolder.Size = UDim2.fromOffset(420, 38)
	tabHolder.BackgroundTransparency = 1
	tabHolder.Parent = header

	local tabLayout = Instance.new("UIListLayout")
	tabLayout.FillDirection = Enum.FillDirection.Horizontal
	tabLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	tabLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	tabLayout.Padding = UDim.new(0, 10)
	tabLayout.Parent = tabHolder

	table.clear(_tabButtons)
	local function addNavTab(tabKey: LobbyTab, labelText: string, width: number): ()
		local btn, stroke = createButton(tabHolder, "Tab_" .. tabKey, labelText, UDim2.fromOffset(width, 34))
		_tabButtons[tabKey] = { Button = btn, Stroke = stroke }
		btn.Activated:Connect(function()
			_activeTab = tabKey
			if tabKey == "Shop" and _remotes ~= nil then
				_remotes.MetaShopAction:FireServer("GetCatalog")
			end
			renderAll()
		end)
	end
	addNavTab("Loadout", "LOADOUT", 118)
	addNavTab("Campaign", "CAMPAIGN & VIGILS", 156)
	addNavTab("Shop", "META SHOP", 118)

	-- Right Profile Summary & Shard Balance
	local shardPill = Instance.new("TextLabel")
	shardPill.Name = "ShardBalance"
	shardPill.AnchorPoint = Vector2.new(1, 0)
	shardPill.Position = UDim2.new(1, -16, 0, 10)
	shardPill.Size = UDim2.fromOffset(162, 28)
	shardPill.BackgroundColor3 = Color3.fromRGB(40, 33, 18)
	shardPill.BorderSizePixel = 0
	shardPill.Font = Enum.Font.GothamBlack
	shardPill.Text = "0 SHARDS"
	shardPill.TextColor3 = Theme.Gold
	shardPill.TextSize = 14
	shardPill.Parent = header
	addCorner(shardPill, 6)
	addStroke(shardPill, Theme.Gold, 1.3)
	_shardLabel = shardPill

	local statsLbl = Instance.new("TextLabel")
	statsLbl.Name = "ProfileSummary"
	statsLbl.AnchorPoint = Vector2.new(1, 1)
	statsLbl.Position = UDim2.new(1, -16, 1, -8)
	statsLbl.Size = UDim2.fromOffset(360, 18)
	statsLbl.BackgroundTransparency = 1
	statsLbl.Font = Enum.Font.GothamMedium
	statsLbl.Text = "Loading profile..."
	statsLbl.TextColor3 = Theme.TextMuted
	statsLbl.TextSize = 11
	statsLbl.TextXAlignment = Enum.TextXAlignment.Right
	statsLbl.Parent = header
	_statsLabel = statsLbl

	-- 2. Center Dynamic Workspace
	local body = Instance.new("Frame")
	body.Name = "WorkspaceBody"
	body.Position = UDim2.fromOffset(16, 98)
	body.Size = UDim2.new(1, -32, 1, -222)
	body.BackgroundTransparency = 1
	body.Parent = root
	_workspaceBody = body

	-- 3. Bottom Party & Launch Bar
	local partyBar = Instance.new("Frame")
	partyBar.Name = "PartyLaunchBar"
	partyBar.AnchorPoint = Vector2.new(0, 1)
	partyBar.Position = UDim2.new(0, 16, 1, -12)
	partyBar.Size = UDim2.new(1, -32, 0, 102)
	partyBar.BackgroundColor3 = Theme.PanelBg
	partyBar.BackgroundTransparency = 0.05
	partyBar.BorderSizePixel = 0
	partyBar.Parent = root
	addCorner(partyBar, 9)
	addStroke(partyBar, Theme.StrokeMuted, 1.3)

	local feedbackBar = Instance.new("TextLabel")
	feedbackBar.Name = "FeedbackBanner"
	feedbackBar.Position = UDim2.fromOffset(16, 6)
	feedbackBar.Size = UDim2.new(1, -32, 0, 18)
	feedbackBar.BackgroundTransparency = 1
	feedbackBar.Font = Enum.Font.GothamMedium
	feedbackBar.Text = _feedbackText
	feedbackBar.TextColor3 = Theme.TextMuted
	feedbackBar.TextSize = 11
	feedbackBar.TextXAlignment = Enum.TextXAlignment.Left
	feedbackBar.TextTruncate = Enum.TextTruncate.AtEnd
	feedbackBar.Parent = partyBar
	_feedbackBar = feedbackBar

	local partyLeft = Instance.new("Frame")
	partyLeft.Name = "PartyMembers"
	partyLeft.Position = UDim2.fromOffset(16, 26)
	partyLeft.Size = UDim2.new(1, -404, 0, 70)
	partyLeft.BackgroundTransparency = 1
	partyLeft.Parent = partyBar
	_partyLeftFrame = partyLeft

	local partyRight = Instance.new("Frame")
	partyRight.Name = "LaunchControls"
	partyRight.AnchorPoint = Vector2.new(1, 0)
	partyRight.Position = UDim2.new(1, -16, 0, 26)
	partyRight.Size = UDim2.fromOffset(378, 70)
	partyRight.BackgroundTransparency = 1
	partyRight.Parent = partyBar
	_partyRightFrame = partyRight

	return gui
end

local function parseLobbySync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }

	if typeof(tbl["IsStudio"]) == "boolean" then
		_isStudio = tbl["IsStudio"] :: boolean
	end

	-- Profile
	if typeof(tbl["Profile"]) == "table" then
		local p = tbl["Profile"] :: { [string]: unknown }
		local unlockedIds: { [string]: boolean } = {}
		if typeof(p["UnlockedIds"]) == "table" then
			for k, v in pairs(p["UnlockedIds"] :: { [unknown]: unknown }) do
				if typeof(k) == "string" and v == true then
					unlockedIds[k] = true
				end
			end
		end

		local pendingCount = 0
		if typeof(p["PendingPackUnlocks"]) == "table" then
			for _, bucket in pairs(p["PendingPackUnlocks"] :: { [unknown]: unknown }) do
				if typeof(bucket) == "table" then
					for _, flag in pairs(bucket :: { [unknown]: unknown }) do
						if flag == true then
							pendingCount += 1
						end
					end
				end
			end
		end

		local savedLoadout: RunTypes.PlayerLoadout = {
			ClassId = ContentIds.Classes.AetherSpellcaster,
			RaceId = ContentIds.Races.Vessel,
			StarterWeaponId = ContentIds.Weapons.Sword,
		}
		if typeof(p["SavedLoadout"]) == "table" then
			local l = p["SavedLoadout"] :: { [string]: unknown }
			if typeof(l["ClassId"]) == "string" then
				savedLoadout.ClassId = l["ClassId"] :: string
			end
			if typeof(l["RaceId"]) == "string" then
				savedLoadout.RaceId = l["RaceId"] :: string
			end
			if typeof(l["StarterWeaponId"]) == "string" then
				savedLoadout.StarterWeaponId = l["StarterWeaponId"] :: string
			end
		end

		local stats: ProfileStatsView = {
			RunsStarted = 0,
			RunsCleared = 0,
			BossesDefeated = 0,
			TotalKills = 0,
			TotalShardsEarned = 0,
			DeepestActReached = 0,
		}
		if typeof(p["Stats"]) == "table" then
			local st = p["Stats"] :: { [string]: unknown }
			stats.RunsStarted = if typeof(st["RunsStarted"]) == "number" then st["RunsStarted"] :: number else 0
			stats.RunsCleared = if typeof(st["RunsCleared"]) == "number" then st["RunsCleared"] :: number else 0
			stats.BossesDefeated = if typeof(st["BossesDefeated"]) == "number" then st["BossesDefeated"] :: number else 0
			stats.TotalKills = if typeof(st["TotalKills"]) == "number" then st["TotalKills"] :: number else 0
			stats.TotalShardsEarned = if typeof(st["TotalShardsEarned"]) == "number" then st["TotalShardsEarned"] :: number else 0
			stats.DeepestActReached = if typeof(st["DeepestActReached"]) == "number" then st["DeepestActReached"] :: number else 0
		end

		_profile = {
			AetherShards = if typeof(p["AetherShards"]) == "number" then p["AetherShards"] :: number else 0,
			UnlockedIds = unlockedIds,
			PendingPackUnlocksCount = pendingCount,
			SavedLoadout = savedLoadout,
			Stats = stats,
		}
	end

	-- Party (explicitly handle nil when disbanded/left!)
	if typeof(tbl["Party"]) == "table" then
		local pt = tbl["Party"] :: { [string]: unknown }
		local rawCfg = pt["Config"]
		local cfg: RunTypes.LobbyConfig = {
			ActId = ContentIds.Acts.Act1_Forest,
			EnabledPackIds = { ContentIds.Packs.Base },
			MixMonsters = false,
			MixWeapons = false,
			MixEncounters = false,
			MaxPlayers = 4,
			Difficulty = 1,
		}
		if typeof(rawCfg) == "table" then
			local c = rawCfg :: { [string]: unknown }
			if typeof(c["ActId"]) == "string" then
				cfg.ActId = c["ActId"] :: string
			end
			if typeof(c["EnabledPackIds"]) == "table" then
				local packs: { string } = {}
				for _, v in ipairs(c["EnabledPackIds"] :: { unknown }) do
					if typeof(v) == "string" then
						table.insert(packs, v)
					end
				end
				cfg.EnabledPackIds = packs
			end
			cfg.MixMonsters = c["MixMonsters"] == true
			cfg.MixWeapons = c["MixWeapons"] == true
			cfg.MixEncounters = c["MixEncounters"] == true
			if typeof(c["MaxPlayers"]) == "number" then
				cfg.MaxPlayers = c["MaxPlayers"] :: number
			end
			if typeof(c["Difficulty"]) == "number" then
				cfg.Difficulty = c["Difficulty"] :: number
			end
		end

		local members: { PartyMemberView } = {}
		if typeof(pt["Members"]) == "table" then
			for _, rawMem in ipairs(pt["Members"] :: { unknown }) do
				if typeof(rawMem) == "table" then
					local m = rawMem :: { [string]: unknown }
					local ml: RunTypes.PlayerLoadout = {
						ClassId = ContentIds.Classes.AetherSpellcaster,
						RaceId = ContentIds.Races.Vessel,
						StarterWeaponId = ContentIds.Weapons.Sword,
					}
					if typeof(m["Loadout"]) == "table" then
						local l = m["Loadout"] :: { [string]: unknown }
						if typeof(l["ClassId"]) == "string" then
							ml.ClassId = l["ClassId"] :: string
						end
						if typeof(l["RaceId"]) == "string" then
							ml.RaceId = l["RaceId"] :: string
						end
						if typeof(l["StarterWeaponId"]) == "string" then
							ml.StarterWeaponId = l["StarterWeaponId"] :: string
						end
					end
					if typeof(m["UserId"]) == "number" then
						table.insert(members, {
							UserId = m["UserId"] :: number,
							Name = if typeof(m["Name"]) == "string" then m["Name"] :: string else "Player",
							IsHost = m["IsHost"] == true,
							IsReady = m["IsReady"] == true,
							Loadout = ml,
						})
					end
				end
			end
		end

		_party = {
			PartyId = if typeof(pt["PartyId"]) == "string" then pt["PartyId"] :: string else "",
			HostUserId = if typeof(pt["HostUserId"]) == "number" then pt["HostUserId"] :: number else 0,
			Config = cfg,
			Members = members,
			IsLaunching = pt["IsLaunching"] == true,
		}
	else
		_party = nil
	end

	-- OwnedPackIds & RegisteredPacks
	if typeof(tbl["OwnedPackIds"]) == "table" then
		table.clear(_ownedPackIds)
		_ownedPackIds[ContentIds.Packs.Base] = true
		for k, v in pairs(tbl["OwnedPackIds"] :: { [unknown]: unknown }) do
			if typeof(k) == "string" then
				_ownedPackIds[k] = (v == true)
			end
		end
	end

	if typeof(tbl["RegisteredPacks"]) == "table" then
		table.clear(_registeredPacks)
		for _, item in ipairs(tbl["RegisteredPacks"] :: { unknown }) do
			if typeof(item) == "table" then
				local p = item :: { [string]: unknown }
				if typeof(p["Id"]) == "string" then
					table.insert(_registeredPacks, {
						Id = p["Id"] :: string,
						Name = if typeof(p["Name"]) == "string" then p["Name"] :: string else (p["Id"] :: string),
						Description = if typeof(p["Description"]) == "string" then p["Description"] :: string else "",
						IsBase = p["IsBase"] == true,
						Owned = p["Owned"] == true,
					})
				end
			end
		end
	end

	-- OpenParties
	if typeof(tbl["OpenParties"]) == "table" then
		table.clear(_openParties)
		for _, item in ipairs(tbl["OpenParties"] :: { unknown }) do
			if typeof(item) == "table" then
				local op = item :: { [string]: unknown }
				if typeof(op["PartyId"]) == "string" then
					local packs: { string } = {}
					if typeof(op["EnabledPackIds"]) == "table" then
						for _, pid in ipairs(op["EnabledPackIds"] :: { unknown }) do
							if typeof(pid) == "string" then
								table.insert(packs, pid)
							end
						end
					end
					table.insert(_openParties, {
						PartyId = op["PartyId"] :: string,
						HostUserId = if typeof(op["HostUserId"]) == "number" then op["HostUserId"] :: number else 0,
						HostName = if typeof(op["HostName"]) == "string" then op["HostName"] :: string else "Host",
						ActId = if typeof(op["ActId"]) == "string" then op["ActId"] :: string else ContentIds.Acts.Act1_Forest,
						EnabledPackIds = packs,
						MemberCount = if typeof(op["MemberCount"]) == "number" then op["MemberCount"] :: number else 1,
						MaxPlayers = if typeof(op["MaxPlayers"]) == "number" then op["MaxPlayers"] :: number else 4,
					})
				end
			end
		end
	end

	-- MetaShop Catalog
	if typeof(tbl["Catalog"]) == "table" then
		table.clear(_catalog)
		for _, item in ipairs(tbl["Catalog"] :: { unknown }) do
			if typeof(item) == "table" then
				local e = item :: { [string]: unknown }
				if typeof(e["ContentId"]) == "string" then
					table.insert(_catalog, {
						ContentId = e["ContentId"] :: string,
						Category = if typeof(e["Category"]) == "string" then e["Category"] :: string else "Other",
						Name = if typeof(e["Name"]) == "string" then e["Name"] :: string else (e["ContentId"] :: string),
						Description = if typeof(e["Description"]) == "string" then e["Description"] :: string else "",
						PackId = if typeof(e["PackId"]) == "string" then e["PackId"] :: string else ContentIds.Packs.Base,
						ShardCost = if typeof(e["ShardCost"]) == "number" then e["ShardCost"] :: number else 0,
						IsUnlocked = e["IsUnlocked"] == true,
						OwnsPack = e["OwnsPack"] == true,
						CanAfford = e["CanAfford"] == true,
					})
				end
			end
		end
	end

	-- Close Lobby UI immediately when a party starts launching or transitions into active gameplay.
	local shouldCloseForLaunch = false
	if typeof(tbl["StudioLaunch"]) == "table" then
		local sl = tbl["StudioLaunch"] :: { [string]: unknown }
		_feedbackText = string.format(
			"Studio Teleport Simulated! RunManifest Ticket [%s] written for %s — open Game place to play.",
			tostring(sl["TicketId"]),
			lookupDisplayName(if typeof(sl["ActId"]) == "string" then sl["ActId"] :: string else nil)
		)
		_feedbackColor = Theme.Gold
		shouldCloseForLaunch = true
	elseif typeof(tbl["Feedback"]) == "table" then
		local fb = tbl["Feedback"] :: { [string]: unknown }
		local ok = fb["Ok"] == true
		local action = tostring(fb["Action"])
		local err = fb["Error"]
		if not ok then
			_feedbackText = string.format("%s failed: %s", action, tostring(err or "UnknownError"))
			_feedbackColor = Theme.Danger
		elseif action == "PurchaseUnlock" then
			_feedbackText = "Meta-Shop unlock purchased and saved to your profile!"
			_feedbackColor = Theme.Success
		elseif action == "SetClass" or action == "SetRace" or action == "SetStarterWeapon" or action == "SetLoadout" then
			_feedbackText = "Loadout updated."
			_feedbackColor = Theme.Aether
		elseif action == "LaunchParty" then
			_feedbackText = "Launching party into Vespera..."
			_feedbackColor = Theme.Success
			shouldCloseForLaunch = true
		elseif action == "CreateParty" then
			_feedbackText = "Party created! Configure your Vigil, Ready Up, and Start Run."
			_feedbackColor = Theme.Aether
		elseif action == "DisbandParty" or action == "LeaveParty" then
			_feedbackText = "Returned to solo Lobby."
			_feedbackColor = Theme.TextMuted
		end
	end

	if _party ~= nil and _party.IsLaunching then
		shouldCloseForLaunch = true
	end

	if shouldCloseForLaunch then
		_isOpen = false
		if _gui ~= nil then
			_gui.Enabled = false
		end
		setLobbyModalAttr(false)
		return
	end

	renderAll()
end

local LobbyUi = {}

local function connectArenaLoadedWatcher(): ()
	if _arenaEventConn ~= nil then
		_arenaEventConn:Disconnect()
		_arenaEventConn = nil
	end
	if _remotesChildConn ~= nil then
		_remotesChildConn:Disconnect()
		_remotesChildConn = nil
	end

	local function bindIfPresent(inst: Instance?): boolean
		if inst ~= nil and inst:IsA("RemoteEvent") and inst.Name == Remotes.Names.Game.PresentationEvent then
			_arenaEventConn = inst.OnClientEvent:Connect(function(eventType: unknown)
				if eventType == "ArenaLoaded" then
					LobbyUi:Close()
				end
			end)
			return true
		end
		return false
	end

	local remotesFolder = ReplicatedStorage:FindFirstChild("Remotes")
	if remotesFolder == nil then
		return
	end
	if bindIfPresent(remotesFolder:FindFirstChild(Remotes.Names.Game.PresentationEvent)) then
		return
	end
	_remotesChildConn = remotesFolder.ChildAdded:Connect(function(child: Instance)
		if bindIfPresent(child) and _remotesChildConn ~= nil then
			_remotesChildConn:Disconnect()
			_remotesChildConn = nil
		end
	end)
end

function LobbyUi:IsOpen(): boolean
	return _isOpen
end

function LobbyUi:Close(): ()
	_isOpen = false
	if _gui ~= nil then
		_gui.Enabled = false
	end
	setLobbyModalAttr(false)
end

function LobbyUi:Start(): ()
	if _running then
		return
	end
	_running = true
	_isOpen = true

	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return
	end
	local playerGui = localPlayer:WaitForChild("PlayerGui")
	assert(playerGui:IsA("PlayerGui"), "PlayerGui expected")

	setLobbyModalAttr(true)
	local gui = buildGui(playerGui)
	gui.Enabled = true
	_gui = gui
	local remotes = Remotes.GetLobbyRemotes()
	_remotes = remotes
	_syncConn = remotes.LobbyStateSync.OnClientEvent:Connect(parseLobbySync)
	connectArenaLoadedWatcher()

	renderAll()
	remotes.LobbyAction:FireServer("RequestSync")
	remotes.MetaShopAction:FireServer("GetCatalog")
end

function LobbyUi:Stop(): ()
	if not _running then
		return
	end
	_running = false
	_isOpen = false
	setLobbyModalAttr(false)

	if _syncConn ~= nil then
		_syncConn:Disconnect()
		_syncConn = nil
	end
	if _arenaEventConn ~= nil then
		_arenaEventConn:Disconnect()
		_arenaEventConn = nil
	end
	if _remotesChildConn ~= nil then
		_remotesChildConn:Disconnect()
		_remotesChildConn = nil
	end
	if _gui ~= nil then
		_gui:Destroy()
		_gui = nil
	end
	table.clear(_tabButtons)
end

return LobbyUi
