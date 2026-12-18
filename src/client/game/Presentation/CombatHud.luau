--!strict

-- Graybox Combat HUD ScreenGui driven 100% by RunStateSync (`Hud` + `State`).
-- Renders HP/Shield/Mana/Poise bars, dynamic Combo pips, Weapon + 2 Scroll slots with live cooldowns,
-- Dash/Parry cooldown badges, Rune badges + tiers, Run header, and compact keybind legend.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

type CooldownTileRefs = {
	Root: Frame,
	TitleLabel: TextLabel,
	SubLabel: TextLabel,
	CdOverlay: Frame,
	CdLabel: TextLabel,
	Stroke: UIStroke,
}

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
local _syncConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil
local _gui: ScreenGui? = nil

-- Cached HUD references
local _headerMainLabel: TextLabel? = nil
local _headerSubLabel: TextLabel? = nil
local _hpFill: Frame? = nil
local _shieldOverlay: Frame? = nil
local _hpText: TextLabel? = nil
local _manaFill: Frame? = nil
local _manaText: TextLabel? = nil
local _poiseFill: Frame? = nil
local _poiseText: TextLabel? = nil
local _comboContainer: Frame? = nil
local _comboPips: { Frame } = {}
local _weaponTile: CooldownTileRefs? = nil
local _scrollTiles: { CooldownTileRefs } = {}
local _dashTile: CooldownTileRefs? = nil
local _parryTile: CooldownTileRefs? = nil
local _runeContainer: Frame? = nil

-- Client-side smooth cooldown interpolation synced to server Hud snapshots
local _lastHudClock = 0
local _cooldownsRemaining: { [string]: number } = {}
local _equippedScrollIds: { string } = {}
local _equippedScrollTiers: { [string]: number } = {}
local _equippedWeaponId: string? = nil
local _equippedClassId: string? = nil
local _equippedRaceId: string? = nil
local _lastStateRunText = "Act 1 | MapSelect | Shards: 0 (0 Banked) | 1.00x"

local function lookupDisplayName(contentId: string?): string
	if contentId == nil or contentId == "" then
		return "None"
	end
	local def = ContentRegistry:GetById(contentId)
	if def ~= nil then
		return def.Name
	end
	return contentId
end

local function lookupRuneElement(runeId: string): string
	if ContentRegistry:GetCategory(runeId) == "Runes" then
		local raw = ContentRegistry:GetById(runeId)
		if raw ~= nil then
			local def = (raw :: unknown) :: ContentTypes.RuneDef
			return def.Element
		end
	end
	return "Neutral"
end

local function addCorner(parent: GuiObject, radius: number): ()
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius)
	corner.Parent = parent
end

local function addStroke(parent: GuiObject, color: Color3, thickness: number?): UIStroke
	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Thickness = thickness or 1.2
	stroke.Parent = parent
	return stroke
end

local function createStatBar(
	parent: Instance,
	name: string,
	yPos: number,
	height: number,
	bgColor: Color3,
	fillColor: Color3,
	hasShieldOverlay: boolean
): (Frame, TextLabel, Frame?)
	local track = Instance.new("Frame")
	track.Name = name
	track.Size = UDim2.new(1, 0, 0, height)
	track.Position = UDim2.fromOffset(0, yPos)
	track.BackgroundColor3 = bgColor
	track.BorderSizePixel = 0
	track.ClipsDescendants = true
	track.Parent = parent
	addCorner(track, 5)
	addStroke(track, Color3.fromRGB(54, 60, 74), 1)

	local fill = Instance.new("Frame")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(1, 1)
	fill.BackgroundColor3 = fillColor
	fill.BorderSizePixel = 0
	fill.Parent = track
	addCorner(fill, 4)

	local shieldOverlay: Frame? = nil
	if hasShieldOverlay then
		local overlay = Instance.new("Frame")
		overlay.Name = "ShieldOverlay"
		overlay.Size = UDim2.fromScale(0, 1)
		overlay.AnchorPoint = Vector2.new(1, 0)
		overlay.Position = UDim2.fromScale(1, 0)
		overlay.BackgroundColor3 = Color3.fromRGB(95, 224, 255)
		overlay.BackgroundTransparency = 0.22
		overlay.BorderSizePixel = 0
		overlay.ZIndex = 2
		overlay.Parent = track
		addCorner(overlay, 4)
		shieldOverlay = overlay
	end

	local label = Instance.new("TextLabel")
	label.Name = "ValueLabel"
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.GothamBold
	label.Text = ""
	label.TextColor3 = Color3.fromRGB(248, 250, 254)
	label.TextStrokeColor3 = Color3.fromRGB(10, 12, 16)
	label.TextStrokeTransparency = 0.45
	label.TextSize = if height >= 18 then 12 else 10
	label.ZIndex = 3
	label.Parent = track

	return fill, label, shieldOverlay
end

local function createActionTile(
	parent: Instance,
	name: string,
	width: number,
	height: number,
	keybindText: string,
	defaultTitle: string
): CooldownTileRefs
	local root = Instance.new("Frame")
	root.Name = name
	root.Size = UDim2.fromOffset(width, height)
	root.BackgroundColor3 = Color3.fromRGB(20, 24, 32)
	root.BackgroundTransparency = 0.14
	root.BorderSizePixel = 0
	root.ClipsDescendants = true
	root.Parent = parent
	addCorner(root, 6)
	local stroke = addStroke(root, Color3.fromRGB(76, 86, 106), 1.3)

	local keyBadge = Instance.new("TextLabel")
	keyBadge.Name = "Keybind"
	keyBadge.Size = UDim2.fromOffset(30, 16)
	keyBadge.Position = UDim2.fromOffset(4, 3)
	keyBadge.BackgroundColor3 = Color3.fromRGB(38, 44, 58)
	keyBadge.BorderSizePixel = 0
	keyBadge.Font = Enum.Font.GothamBold
	keyBadge.Text = keybindText
	keyBadge.TextColor3 = Color3.fromRGB(230, 236, 248)
	keyBadge.TextSize = 10
	keyBadge.Parent = root
	addCorner(keyBadge, 3)

	local title = Instance.new("TextLabel")
	title.Name = "Title"
	title.Size = UDim2.new(1, -10, 0, 20)
	title.Position = UDim2.fromOffset(5, 20)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamBold
	title.Text = defaultTitle
	title.TextColor3 = Color3.fromRGB(240, 244, 250)
	title.TextSize = 11
	title.TextTruncate = Enum.TextTruncate.AtEnd
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Parent = root

	local sub = Instance.new("TextLabel")
	sub.Name = "Subtitle"
	sub.Size = UDim2.new(1, -10, 0, 14)
	sub.Position = UDim2.fromOffset(5, height - 17)
	sub.BackgroundTransparency = 1
	sub.Font = Enum.Font.GothamMedium
	sub.Text = ""
	sub.TextColor3 = Color3.fromRGB(152, 174, 204)
	sub.TextSize = 10
	sub.TextXAlignment = Enum.TextXAlignment.Left
	sub.Parent = root

	local cdOverlay = Instance.new("Frame")
	cdOverlay.Name = "CdOverlay"
	cdOverlay.Size = UDim2.fromScale(1, 1)
	cdOverlay.BackgroundColor3 = Color3.fromRGB(8, 10, 14)
	cdOverlay.BackgroundTransparency = 0.35
	cdOverlay.BorderSizePixel = 0
	cdOverlay.Visible = false
	cdOverlay.ZIndex = 4
	cdOverlay.Parent = root

	local cdLabel = Instance.new("TextLabel")
	cdLabel.Name = "CdText"
	cdLabel.Size = UDim2.fromScale(1, 1)
	cdLabel.BackgroundTransparency = 1
	cdLabel.Font = Enum.Font.GothamBlack
	cdLabel.Text = ""
	cdLabel.TextColor3 = Color3.fromRGB(255, 230, 140)
	cdLabel.TextSize = 16
	cdLabel.ZIndex = 5
	cdLabel.Parent = cdOverlay

	return {
		Root = root,
		TitleLabel = title,
		SubLabel = sub,
		CdOverlay = cdOverlay,
		CdLabel = cdLabel,
		Stroke = stroke,
	}
end

local function rebuildComboPips(maxSteps: number, currentStep: number): ()
	local container = _comboContainer
	if container == nil then
		return
	end
	local count = math.clamp(maxSteps, 1, 8)
	if #_comboPips ~= count then
		for _, pip in ipairs(_comboPips) do
			pip:Destroy()
		end
		table.clear(_comboPips)

		for i = 1, count do
			local pip = Instance.new("Frame")
			pip.Name = "Pip_" .. tostring(i)
			pip.Size = UDim2.fromOffset(if i == count then 28 else 20, 8)
			pip.BackgroundColor3 = Color3.fromRGB(40, 46, 58)
			pip.BorderSizePixel = 0
			pip.Parent = container
			addCorner(pip, 3)
			addStroke(pip, if i == count then Color3.fromRGB(245, 202, 78) else Color3.fromRGB(76, 84, 102), 1)
			table.insert(_comboPips, pip)
		end
	end

	for i, pip in ipairs(_comboPips) do
		local isFinal = i == count
		local isLit = i <= currentStep
		if isLit then
			pip.BackgroundColor3 = if isFinal then Color3.fromRGB(255, 210, 72) else Color3.fromRGB(110, 224, 255)
		else
			pip.BackgroundColor3 = if isFinal and currentStep == count - 1
				then Color3.fromRGB(130, 102, 36)
				else Color3.fromRGB(36, 42, 54)
		end
	end
end

local function rebuildRuneBadges(runeTiers: { [string]: number }): ()
	local container = _runeContainer
	if container == nil then
		return
	end
	for _, child in ipairs(container:GetChildren()) do
		if child:IsA("Frame") then
			child:Destroy()
		end
	end

	local sortedIds: { string } = {}
	for runeId, tier in pairs(runeTiers) do
		if typeof(runeId) == "string" and typeof(tier) == "number" and tier > 0 then
			table.insert(sortedIds, runeId)
		end
	end
	table.sort(sortedIds)

	for _, runeId in ipairs(sortedIds) do
		local tier = math.floor(runeTiers[runeId])
		local elem = lookupRuneElement(runeId)
		local color = ELEMENT_COLORS[elem] or ELEMENT_COLORS.Neutral

		local badge = Instance.new("Frame")
		badge.Name = "Rune_" .. runeId
		badge.Size = UDim2.fromOffset(146, 26)
		badge.BackgroundColor3 = Color3.fromRGB(18, 22, 30)
		badge.BackgroundTransparency = 0.16
		badge.BorderSizePixel = 0
		badge.Parent = container
		addCorner(badge, 5)
		addStroke(badge, color, 1.3)

		local label = Instance.new("TextLabel")
		label.Size = UDim2.new(1, -12, 1, 0)
		label.Position = UDim2.fromOffset(6, 0)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = string.format("%s  T%d", lookupDisplayName(runeId), tier)
		label.TextColor3 = color
		label.TextSize = 11
		label.TextTruncate = Enum.TextTruncate.AtEnd
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.Parent = badge
	end
end

local function updateCooldownTile(tile: CooldownTileRefs?, remaining: number): ()
	if tile == nil then
		return
	end
	if remaining > 0.05 then
		tile.CdOverlay.Visible = true
		tile.CdLabel.Text = string.format("%.1fs", remaining)
	else
		tile.CdOverlay.Visible = false
		tile.CdLabel.Text = ""
	end
end

local function refreshCooldownDisplays(): ()
	local elapsed = math.max(0, os.clock() - _lastHudClock)

	local m2Rem = math.max(0, (_cooldownsRemaining["M2"] or 0) - elapsed)
	updateCooldownTile(_weaponTile, m2Rem)

	local dashRem = math.max(0, (_cooldownsRemaining["Dash"] or 0) - elapsed)
	updateCooldownTile(_dashTile, dashRem)

	local parryRem = math.max(0, (_cooldownsRemaining["Parry"] or 0) - elapsed)
	updateCooldownTile(_parryTile, parryRem)

	for slot = 1, 2 do
		local tile = _scrollTiles[slot]
		local scrollId = _equippedScrollIds[slot]
		if scrollId ~= nil and scrollId ~= "" then
			local key = "Scroll:" .. scrollId
			local rem = math.max(0, (_cooldownsRemaining[key] or 0) - elapsed)
			updateCooldownTile(tile, rem)
		else
			updateCooldownTile(tile, 0)
		end
	end
end

local function refreshHeaderSub(): ()
	if _headerSubLabel == nil then
		return
	end
	local className = lookupDisplayName(_equippedClassId)
	local raceName = lookupDisplayName(_equippedRaceId)
	local weaponName = lookupDisplayName(_equippedWeaponId)
	_headerSubLabel.Text = string.format("%s  •  %s  •  %s", className, raceName, weaponName)
end

local function applyRunState(stateTbl: { [string]: unknown }): ()
	local actIdx = if typeof(stateTbl["ActIndex"]) == "number" then stateTbl["ActIndex"] :: number else 1
	local phase = if typeof(stateTbl["Phase"]) == "string" then stateTbl["Phase"] :: string else "MapSelect"
	local nodeId = if typeof(stateTbl["CurrentNodeId"]) == "string" then stateTbl["CurrentNodeId"] :: string else "Start"
	local pending = if typeof(stateTbl["PendingShards"]) == "number" then stateTbl["PendingShards"] :: number else 0
	local banked = if typeof(stateTbl["BankedShards"]) == "number" then stateTbl["BankedShards"] :: number else 0
	local mult = if typeof(stateTbl["RewardMultiplier"]) == "number" then stateTbl["RewardMultiplier"] :: number else 1.0

	_lastStateRunText = string.format(
		"ACT %d  |  %s  |  Node: %s  |  Shards: %d (+%d Banked)  |  %.2fx",
		actIdx,
		phase,
		nodeId,
		pending,
		banked,
		mult
	)
	if _headerMainLabel ~= nil then
		_headerMainLabel.Text = _lastStateRunText
	end
end

local function applyHudSnapshot(hud: { [string]: unknown }): ()
	local hp = if typeof(hud["HP"]) == "number" then hud["HP"] :: number else 100
	local maxHp = math.max(1, if typeof(hud["MaxHP"]) == "number" then hud["MaxHP"] :: number else 100)
	local shield = math.max(0, if typeof(hud["Shield"]) == "number" then hud["Shield"] :: number else 0)
	local mana = if typeof(hud["Mana"]) == "number" then hud["Mana"] :: number else 100
	local maxMana = math.max(1, if typeof(hud["MaxMana"]) == "number" then hud["MaxMana"] :: number else 100)
	local poise = if typeof(hud["Poise"]) == "number" then hud["Poise"] :: number else 100
	local maxPoise = math.max(1, if typeof(hud["MaxPoise"]) == "number" then hud["MaxPoise"] :: number else 100)
	local comboStep = if typeof(hud["ComboStep"]) == "number" then hud["ComboStep"] :: number else 0
	local comboMax = if typeof(hud["ComboMaxSteps"]) == "number" then hud["ComboMaxSteps"] :: number else 3
	local combatState = if typeof(hud["CombatState"]) == "string" then hud["CombatState"] :: string else "Idle"

	if _hpFill ~= nil and _hpText ~= nil then
		_hpFill.Size = UDim2.fromScale(math.clamp(hp / maxHp, 0, 1), 1)
		if shield > 0 then
			_hpText.Text = string.format("HP  %d / %d  (+%d Shield)", hp, maxHp, shield)
		else
			_hpText.Text = string.format("HP  %d / %d", hp, maxHp)
		end
	end
	if _shieldOverlay ~= nil then
		_shieldOverlay.Size = UDim2.fromScale(math.clamp(shield / maxHp, 0, 1), 1)
	end

	if _manaFill ~= nil and _manaText ~= nil then
		_manaFill.Size = UDim2.fromScale(math.clamp(mana / maxMana, 0, 1), 1)
		_manaText.Text = string.format("MANA  %d / %d", mana, maxMana)
	end

	if _poiseFill ~= nil and _poiseText ~= nil then
		_poiseFill.Size = UDim2.fromScale(math.clamp(poise / maxPoise, 0, 1), 1)
		if combatState == "Staggered" then
			_poiseFill.BackgroundColor3 = Color3.fromRGB(255, 86, 86)
			_poiseText.Text = "POISE  STAGGERED!"
		else
			_poiseFill.BackgroundColor3 = Color3.fromRGB(238, 186, 62)
			_poiseText.Text = string.format("POISE  %d / %d", poise, maxPoise)
		end
	end

	rebuildComboPips(comboMax, comboStep)

	_equippedWeaponId = if typeof(hud["WeaponId"]) == "string" then hud["WeaponId"] :: string else nil
	_equippedClassId = if typeof(hud["ClassId"]) == "string" then hud["ClassId"] :: string else nil
	_equippedRaceId = if typeof(hud["RaceId"]) == "string" then hud["RaceId"] :: string else nil
	refreshHeaderSub()

	if _weaponTile ~= nil then
		_weaponTile.TitleLabel.Text = lookupDisplayName(_equippedWeaponId)
		_weaponTile.SubLabel.Text = "LMB / RMB"
	end

	table.clear(_equippedScrollIds)
	local rawScrolls = hud["ScrollIds"]
	if typeof(rawScrolls) == "table" then
		for index, val in ipairs(rawScrolls :: { unknown }) do
			if typeof(val) == "string" then
				_equippedScrollIds[index] = val
			end
		end
	end

	table.clear(_equippedScrollTiers)
	local rawScrollTiers = hud["ScrollTiers"]
	if typeof(rawScrollTiers) == "table" then
		for k, v in pairs(rawScrollTiers :: { [unknown]: unknown }) do
			if typeof(k) == "string" and typeof(v) == "number" then
				_equippedScrollTiers[k] = v
			end
		end
	end

	for slot = 1, 2 do
		local tile = _scrollTiles[slot]
		if tile ~= nil then
			local scrollId = _equippedScrollIds[slot]
			if scrollId ~= nil and scrollId ~= "" then
				local tier = _equippedScrollTiers[scrollId] or 1
				tile.TitleLabel.Text = lookupDisplayName(scrollId)
				tile.SubLabel.Text = string.format("Tier %d", tier)
				tile.Stroke.Color = Color3.fromRGB(95, 212, 255)
			else
				tile.TitleLabel.Text = "Empty Scroll"
				tile.SubLabel.Text = "Slot " .. tostring(slot)
				tile.Stroke.Color = Color3.fromRGB(64, 72, 88)
			end
		end
	end

	local rawRuneTiers = hud["RuneTiers"]
	if typeof(rawRuneTiers) == "table" then
		local runeMap: { [string]: number } = {}
		for k, v in pairs(rawRuneTiers :: { [unknown]: unknown }) do
			if typeof(k) == "string" and typeof(v) == "number" then
				runeMap[k] = v
			end
		end
		rebuildRuneBadges(runeMap)
	else
		rebuildRuneBadges({})
	end

	table.clear(_cooldownsRemaining)
	local rawCooldowns = hud["CooldownsRemaining"]
	if typeof(rawCooldowns) == "table" then
		for k, v in pairs(rawCooldowns :: { [unknown]: unknown }) do
			if typeof(k) == "string" and typeof(v) == "number" then
				_cooldownsRemaining[k] = v
			end
		end
	end
	_lastHudClock = os.clock()
	refreshCooldownDisplays()
end

local function buildHudGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("CombatHud")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "CombatHud"
	gui.ResetOnSpawn = false
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	-- 1. Top-Center Run Header
	local header = Instance.new("Frame")
	header.Name = "RunHeader"
	header.AnchorPoint = Vector2.new(0.5, 0)
	header.Position = UDim2.new(0.5, 0, 0, 12)
	header.Size = UDim2.fromOffset(520, 44)
	header.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	header.BackgroundTransparency = 0.20
	header.BorderSizePixel = 0
	header.Parent = gui
	addCorner(header, 8)
	addStroke(header, Color3.fromRGB(68, 78, 98), 1.2)

	local headerMain = Instance.new("TextLabel")
	headerMain.Name = "RunLine"
	headerMain.Size = UDim2.new(1, -16, 0, 22)
	headerMain.Position = UDim2.fromOffset(8, 3)
	headerMain.BackgroundTransparency = 1
	headerMain.Font = Enum.Font.GothamBold
	headerMain.Text = _lastStateRunText
	headerMain.TextColor3 = Color3.fromRGB(240, 244, 250)
	headerMain.TextSize = 12
	headerMain.Parent = header
	_headerMainLabel = headerMain

	local headerSub = Instance.new("TextLabel")
	headerSub.Name = "BuildLine"
	headerSub.Size = UDim2.new(1, -16, 0, 16)
	headerSub.Position = UDim2.fromOffset(8, 24)
	headerSub.BackgroundTransparency = 1
	headerSub.Font = Enum.Font.GothamMedium
	headerSub.Text = "Loading loadout..."
	headerSub.TextColor3 = Color3.fromRGB(152, 184, 218)
	headerSub.TextSize = 11
	headerSub.Parent = header
	_headerSubLabel = headerSub

	-- 2. Bottom-Center Vitals + Combo Pips + Action Bar
	local combatCluster = Instance.new("Frame")
	combatCluster.Name = "CombatCluster"
	combatCluster.AnchorPoint = Vector2.new(0.5, 1)
	combatCluster.Position = UDim2.new(0.5, 0, 1, -14)
	combatCluster.Size = UDim2.fromOffset(520, 148)
	combatCluster.BackgroundTransparency = 1
	combatCluster.Parent = gui

	local vitalsPanel = Instance.new("Frame")
	vitalsPanel.Name = "VitalsPanel"
	vitalsPanel.Size = UDim2.new(1, 0, 0, 74)
	vitalsPanel.Position = UDim2.fromOffset(0, 0)
	vitalsPanel.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	vitalsPanel.BackgroundTransparency = 0.22
	vitalsPanel.BorderSizePixel = 0
	vitalsPanel.Parent = combatCluster
	addCorner(vitalsPanel, 8)
	addStroke(vitalsPanel, Color3.fromRGB(64, 72, 92), 1.2)

	local barsHolder = Instance.new("Frame")
	barsHolder.Name = "Bars"
	barsHolder.Size = UDim2.new(1, -16, 1, -12)
	barsHolder.Position = UDim2.fromOffset(8, 6)
	barsHolder.BackgroundTransparency = 1
	barsHolder.Parent = vitalsPanel

	local hpFill, hpText, shieldOverlay =
		createStatBar(barsHolder, "HpBar", 0, 22, Color3.fromRGB(48, 20, 24), Color3.fromRGB(218, 62, 68), true)
	local manaFill, manaText =
		createStatBar(barsHolder, "ManaBar", 26, 18, Color3.fromRGB(18, 34, 52), Color3.fromRGB(58, 166, 245), false)
	local poiseFill, poiseText =
		createStatBar(barsHolder, "PoiseBar", 48, 14, Color3.fromRGB(46, 36, 18), Color3.fromRGB(238, 186, 62), false)

	_hpFill = hpFill
	_hpText = hpText
	_shieldOverlay = shieldOverlay
	_manaFill = manaFill
	_manaText = manaText
	_poiseFill = poiseFill
	_poiseText = poiseText

	-- Combo Pips row
	local comboRow = Instance.new("Frame")
	comboRow.Name = "ComboPips"
	comboRow.AnchorPoint = Vector2.new(0.5, 0)
	comboRow.Position = UDim2.new(0.5, 0, 0, 79)
	comboRow.Size = UDim2.new(1, 0, 0, 12)
	comboRow.BackgroundTransparency = 1
	comboRow.Parent = combatCluster

	local comboLayout = Instance.new("UIListLayout")
	comboLayout.FillDirection = Enum.FillDirection.Horizontal
	comboLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	comboLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	comboLayout.Padding = UDim.new(0, 6)
	comboLayout.Parent = comboRow
	_comboContainer = comboRow
	rebuildComboPips(3, 0)

	-- Action Bar row: Weapon + Scroll 1 + Scroll 2 + Dash + Parry
	local actionRow = Instance.new("Frame")
	actionRow.Name = "ActionRow"
	actionRow.Position = UDim2.fromOffset(0, 96)
	actionRow.Size = UDim2.new(1, 0, 0, 52)
	actionRow.BackgroundTransparency = 1
	actionRow.Parent = combatCluster

	local actionLayout = Instance.new("UIListLayout")
	actionLayout.FillDirection = Enum.FillDirection.Horizontal
	actionLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	actionLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	actionLayout.Padding = UDim.new(0, 8)
	actionLayout.Parent = actionRow

	_weaponTile = createActionTile(actionRow, "WeaponTile", 132, 52, "M1/2", "Weapon")
	_scrollTiles = {
		createActionTile(actionRow, "ScrollSlot1", 118, 52, "1", "Empty Scroll"),
		createActionTile(actionRow, "ScrollSlot2", 118, 52, "2", "Empty Scroll"),
	}
	_dashTile = createActionTile(actionRow, "DashTile", 60, 52, "Q", "Dash")
	_parryTile = createActionTile(actionRow, "ParryTile", 60, 52, "F", "Parry")

	-- 3. Bottom-Left Rune Badges
	local runePanel = Instance.new("Frame")
	runePanel.Name = "RuneBadges"
	runePanel.AnchorPoint = Vector2.new(0, 1)
	runePanel.Position = UDim2.new(0, 16, 1, -16)
	runePanel.Size = UDim2.fromOffset(160, 200)
	runePanel.BackgroundTransparency = 1
	runePanel.Parent = gui

	local runeLayout = Instance.new("UIListLayout")
	runeLayout.FillDirection = Enum.FillDirection.Vertical
	runeLayout.VerticalAlignment = Enum.VerticalAlignment.Bottom
	runeLayout.Padding = UDim.new(0, 5)
	runeLayout.Parent = runePanel
	_runeContainer = runePanel

	-- 4. Bottom-Right Compact Keybind Legend
	local legend = Instance.new("Frame")
	legend.Name = "KeybindLegend"
	legend.AnchorPoint = Vector2.new(1, 1)
	legend.Position = UDim2.new(1, -16, 1, -16)
	legend.Size = UDim2.fromOffset(220, 62)
	legend.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	legend.BackgroundTransparency = 0.28
	legend.BorderSizePixel = 0
	legend.Parent = gui
	addCorner(legend, 6)
	addStroke(legend, Color3.fromRGB(60, 68, 86), 1)

	local legendLabel = Instance.new("TextLabel")
	legendLabel.Size = UDim2.new(1, -12, 1, -8)
	legendLabel.Position = UDim2.fromOffset(6, 4)
	legendLabel.BackgroundTransparency = 1
	legendLabel.Font = Enum.Font.GothamMedium
	legendLabel.Text = "LMB: M1 Combo   |   RMB: M2 Skill\nQ: Dash   |   F: Parry   |   1/2: Scrolls\nM: Act Map   |   E: Interact   |   F8: Log"
	legendLabel.TextColor3 = Color3.fromRGB(186, 198, 216)
	legendLabel.TextSize = 10
	legendLabel.TextXAlignment = Enum.TextXAlignment.Left
	legendLabel.TextYAlignment = Enum.TextYAlignment.Center
	legendLabel.Parent = legend

	return gui
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local state = tbl["State"]
	if typeof(state) == "table" then
		applyRunState(state :: { [string]: unknown })
	end
	local hud = tbl["Hud"]
	if typeof(hud) == "table" then
		applyHudSnapshot(hud :: { [string]: unknown })
	end
end

local CombatHud = {}

function CombatHud:Start(): ()
	if _running then
		return
	end
	_running = true

	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return
	end

	local playerGui = localPlayer:WaitForChild("PlayerGui")
	assert(playerGui:IsA("PlayerGui"), "PlayerGui expected")
	_gui = buildHudGui(playerGui)

	local gameRemotes = Remotes.GetGameRemotes()
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_renderConn = RunService.RenderStepped:Connect(refreshCooldownDisplays)
end

function CombatHud:Stop(): ()
	if not _running then
		return
	end
	_running = false

	if _syncConn ~= nil then
		_syncConn:Disconnect()
		_syncConn = nil
	end
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	if _gui ~= nil then
		_gui:Destroy()
		_gui = nil
	end
	table.clear(_comboPips)
	table.clear(_scrollTiles)
	table.clear(_cooldownsRemaining)
end

return CombatHud
