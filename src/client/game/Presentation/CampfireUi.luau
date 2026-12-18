--!strict

-- Sanctuary Campfire UI (`CampfireUi.luau`).
-- Opens on Campfire phase or InteractPromptTriggered on a Campfire prop.
-- Displays party HP/Shield/Shards/Scrolls/Runes and dynamically renders all CampfireService options
-- (Rest, BurnScroll with UpgradeScroll / StatBoost configurator, UpgradeRune picker for RuneWhisperer,
-- and any future DLC options), wired directly to Remotes.CampfireAction.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local UiModalState = require(script.Parent.UiModalState)

type CampfireOptionView = {
	OptionId: string,
	Kind: string,
	Title: string,
	Description: string,
	Enabled: boolean,
	CostShards: number?,
	HealPercent: number?,
	TargetId: string?,
}

type PartyMemberView = {
	UserId: number,
	Name: string,
	IsHost: boolean,
	Alive: boolean,
	HP: number,
	MaxHP: number,
	Shield: number,
	ClassId: string?,
	ScrollIds: { string },
	ScrollTiers: { [string]: number },
	RuneTiers: { [string]: number },
	HasChosenCampfire: boolean,
}

type StatChoiceDef = {
	StatName: string,
	Label: string,
}

local Theme = UiModalState.Theme
local ElementColors = UiModalState.ElementColors

local BURN_STAT_CHOICES: { StatChoiceDef } = table.freeze({
	{ StatName = "AttackPower", Label = "+3 Attack Power" },
	{ StatName = "MaxHP", Label = "+10 Max HP" },
	{ StatName = "MaxMana", Label = "+10 Max Mana" },
	{ StatName = "MaxPoise", Label = "+8 Max Poise" },
	{ StatName = "MoveSpeed", Label = "+0.5 Move Speed" },
})

local _running = false
local _isOpen = false
local _gui: ScreenGui? = nil
local _backdrop: Frame? = nil
local _metaLabel: TextLabel? = nil
local _partyRow: Frame? = nil
local _optionsContainer: Frame? = nil
local _subPanel: Frame? = nil
local _statusLabel: TextLabel? = nil

local _syncConn: RBXScriptConnection? = nil
local _presConn: RBXScriptConnection? = nil
local _campfireActionRemote: RemoteEvent? = nil

local _currentPhase = "MapSelect"
local _pendingShards = 0
local _bankedShards = 0
local _activeVisitId: string? = nil
local _hasChosen = false
local _options: { CampfireOptionView } = {}
local _partyMembers: { PartyMemberView } = {}
local _localScrollIds: { string } = {}
local _localScrollTiers: { [string]: number } = {}
local _localRuneTiers: { [string]: number } = {}
local _localHp = 100
local _localMaxHp = 100

local _expandedOptionKind: string? = nil
local _expandedOptionId: string? = nil
local _selectedBurnSlot = 1
local _selectedBurnMode: "UpgradeScroll" | "StatBoost" = "StatBoost"
local _selectedBurnStat = "AttackPower"
local _selectedUpgradeRuneId: string? = nil
local _dismissedVisitId: string? = nil
local _feedbackText = ""
local _feedbackColor: Color3 = Theme.TextMuted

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

local function lookupRuneInfo(runeId: string): (string, string, number)
	local name = lookupDisplayName(runeId)
	local elem = "Neutral"
	local maxTier = 6
	if ContentRegistry:GetCategory(runeId) == "Runes" then
		local raw = ContentRegistry:GetById(runeId)
		if raw ~= nil then
			local def = (raw :: unknown) :: ContentTypes.RuneDef
			elem = def.Element
			if def.MaxTier ~= nil then
				maxTier = def.MaxTier
			end
		end
	end
	return name, elem, maxTier
end

local function parseOptions(raw: unknown): { CampfireOptionView }
	local out: { CampfireOptionView } = {}
	if typeof(raw) ~= "table" then
		return out
	end
	for _, entry in ipairs(raw :: { unknown }) do
		if typeof(entry) == "table" then
			local t = entry :: { [string]: unknown }
			local optionId = t["OptionId"]
			local kind = t["Kind"]
			if typeof(optionId) == "string" and typeof(kind) == "string" then
				table.insert(out, {
					OptionId = optionId,
					Kind = kind,
					Title = if typeof(t["Title"]) == "string" then t["Title"] :: string else optionId,
					Description = if typeof(t["Description"]) == "string" then t["Description"] :: string else "",
					Enabled = t["Enabled"] ~= false,
					CostShards = if typeof(t["CostShards"]) == "number" then t["CostShards"] :: number else nil,
					HealPercent = if typeof(t["HealPercent"]) == "number" then t["HealPercent"] :: number else nil,
					TargetId = if typeof(t["TargetId"]) == "string" then t["TargetId"] :: string else nil,
				})
			end
		end
	end
	return out
end

local function parseParty(raw: unknown): { PartyMemberView }
	local out: { PartyMemberView } = {}
	if typeof(raw) ~= "table" then
		return out
	end
	for _, entry in ipairs(raw :: { unknown }) do
		if typeof(entry) == "table" then
			local t = entry :: { [string]: unknown }
			local userId = t["UserId"]
			if typeof(userId) == "number" then
				local scrollIds: { string } = {}
				if typeof(t["ScrollIds"]) == "table" then
					for _, s in ipairs(t["ScrollIds"] :: { unknown }) do
						if typeof(s) == "string" then
							table.insert(scrollIds, s)
						end
					end
				end
				local scrollTiers: { [string]: number } = {}
				if typeof(t["ScrollTiers"]) == "table" then
					for k, v in pairs(t["ScrollTiers"] :: { [unknown]: unknown }) do
						if typeof(k) == "string" and typeof(v) == "number" then
							scrollTiers[k] = v
						end
					end
				end
				local runeTiers: { [string]: number } = {}
				if typeof(t["RuneTiers"]) == "table" then
					for k, v in pairs(t["RuneTiers"] :: { [unknown]: unknown }) do
						if typeof(k) == "string" and typeof(v) == "number" then
							runeTiers[k] = v
						end
					end
				end

				table.insert(out, {
					UserId = userId,
					Name = if typeof(t["Name"]) == "string" then t["Name"] :: string else ("User " .. tostring(userId)),
					IsHost = t["IsHost"] == true,
					Alive = t["Alive"] ~= false,
					HP = if typeof(t["HP"]) == "number" then t["HP"] :: number else 0,
					MaxHP = math.max(1, if typeof(t["MaxHP"]) == "number" then t["MaxHP"] :: number else 100),
					Shield = if typeof(t["Shield"]) == "number" then t["Shield"] :: number else 0,
					ClassId = if typeof(t["ClassId"]) == "string" then t["ClassId"] :: string else nil,
					ScrollIds = scrollIds,
					ScrollTiers = scrollTiers,
					RuneTiers = runeTiers,
					HasChosenCampfire = t["HasChosenCampfire"] == true,
				})
			end
		end
	end
	return out
end

local function setOpen(open: boolean): ()
	if _backdrop == nil then
		return
	end
	if _isOpen == open then
		return
	end
	_isOpen = open
	_backdrop.Visible = open
	UiModalState:SetModalOpen("Campfire", open)
end

local function getSortedEquippedRuneIds(): { string }
	local ids: { string } = {}
	for runeId, tier in pairs(_localRuneTiers) do
		if tier > 0 then
			table.insert(ids, runeId)
		end
	end
	table.sort(ids)
	return ids
end

local function computeLocalHudSignature(): string
	local parts: { string } = {
		tostring(_localHp),
		tostring(_localMaxHp),
		tostring(#_localScrollIds),
	}
	for _, scrollId in ipairs(_localScrollIds) do
		table.insert(parts, scrollId .. ":" .. tostring(_localScrollTiers[scrollId] or 1))
	end
	for _, runeId in ipairs(getSortedEquippedRuneIds()) do
		table.insert(parts, runeId .. ":" .. tostring(_localRuneTiers[runeId] or 0))
	end
	return table.concat(parts, "|")
end

local renderCampfireContent: () -> ()

local function renderSubPanel(): ()
	local sub = _subPanel
	if sub == nil then
		return
	end
	for _, child in ipairs(sub:GetChildren()) do
		child:Destroy()
	end

	if _hasChosen then
		sub.Visible = true
		local doneMsg = Instance.new("TextLabel")
		doneMsg.Size = UDim2.fromScale(1, 1)
		doneMsg.BackgroundTransparency = 1
		doneMsg.Font = Enum.Font.GothamBold
		doneMsg.Text = "Campfire action resolved! Waiting for party members — or click 'Continue' to leave the Sanctuary."
		doneMsg.TextColor3 = Theme.Success
		doneMsg.TextSize = 13
		doneMsg.TextWrapped = true
		doneMsg.Active = false
		doneMsg.ZIndex = 14
		doneMsg.Parent = sub
		return
	end

	if _expandedOptionKind == "BurnScroll" and _expandedOptionId ~= nil then
		sub.Visible = true
		local optionId = _expandedOptionId

		local header = Instance.new("TextLabel")
		header.Position = UDim2.fromOffset(12, 8)
		header.Size = UDim2.new(1, -24, 0, 20)
		header.BackgroundTransparency = 1
		header.Font = Enum.Font.GothamBold
		header.Text = "BURN AN EQUIPPED SCROLL — SELECT SACRIFICE & OFFERING"
		header.TextColor3 = Theme.Ember
		header.TextSize = 11
		header.TextXAlignment = Enum.TextXAlignment.Left
		header.Active = false
		header.ZIndex = 14
		header.Parent = sub

		if #_localScrollIds == 0 then
			local emptyLbl = Instance.new("TextLabel")
			emptyLbl.Position = UDim2.fromOffset(12, 38)
			emptyLbl.Size = UDim2.new(1, -24, 0, 56)
			emptyLbl.BackgroundTransparency = 1
			emptyLbl.Font = Enum.Font.GothamMedium
			emptyLbl.Text = "You have no equipped Scrolls to burn right now. Choose Rest or another Campfire option."
			emptyLbl.TextColor3 = Theme.TextMuted
			emptyLbl.TextSize = 12
			emptyLbl.TextWrapped = true
			emptyLbl.TextXAlignment = Enum.TextXAlignment.Left
			emptyLbl.Active = false
			emptyLbl.ZIndex = 14
			emptyLbl.Parent = sub
			return
		end

		if _selectedBurnSlot < 1 or _selectedBurnSlot > #_localScrollIds then
			_selectedBurnSlot = 1
		end
		local canUpgradeOther = #_localScrollIds >= 2
		if not canUpgradeOther then
			_selectedBurnMode = "StatBoost"
		end

		-- Row 1: Which equipped Scroll slot to burn
		local slotRow = Instance.new("Frame")
		slotRow.Position = UDim2.fromOffset(12, 32)
		slotRow.Size = UDim2.new(1, -24, 0, 32)
		slotRow.BackgroundTransparency = 1
		slotRow.ZIndex = 14
		slotRow.Parent = sub

		local slotLayout = Instance.new("UIListLayout")
		slotLayout.FillDirection = Enum.FillDirection.Horizontal
		slotLayout.Padding = UDim.new(0, 8)
		slotLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		slotLayout.Parent = slotRow

		for slotIdx, scrollId in ipairs(_localScrollIds) do
			local tier = _localScrollTiers[scrollId] or 1
			local isSelected = (_selectedBurnSlot == slotIdx)
			local btn = UiModalState.CreateActionButton(
				slotRow,
				"BurnSlot_" .. tostring(slotIdx),
				string.format("Burn [%d]: %s (T%d)", slotIdx, lookupDisplayName(scrollId), tier),
				UDim2.fromOffset(220, 30),
				if isSelected then Theme.Ember else Theme.StrokeMuted
			)
			btn.TextSize = 11
			btn.ZIndex = 16
			if isSelected then
				btn.BackgroundColor3 = Color3.fromRGB(48, 30, 22)
			end
			local capturedSlot = slotIdx
			btn.Activated:Connect(function()
				_selectedBurnSlot = capturedSlot
				renderSubPanel()
			end)
		end

		-- Row 2: Mode selector (Upgrade Other Scroll vs Permanent Stat Boost)
		local modeRow = Instance.new("Frame")
		modeRow.Position = UDim2.fromOffset(12, 70)
		modeRow.Size = UDim2.new(1, -24, 0, 30)
		modeRow.BackgroundTransparency = 1
		modeRow.ZIndex = 14
		modeRow.Parent = sub

		local modeLayout = Instance.new("UIListLayout")
		modeLayout.FillDirection = Enum.FillDirection.Horizontal
		modeLayout.Padding = UDim.new(0, 8)
		modeLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		modeLayout.Parent = modeRow

		local statModeBtn = UiModalState.CreateActionButton(
			modeRow,
			"Mode_StatBoost",
			"Permanent Stat Boost",
			UDim2.fromOffset(170, 28),
			if _selectedBurnMode == "StatBoost" then Theme.Aether else Theme.StrokeMuted
		)
		statModeBtn.TextSize = 11
		statModeBtn.ZIndex = 16
		if _selectedBurnMode == "StatBoost" then
			statModeBtn.BackgroundColor3 = Color3.fromRGB(22, 42, 54)
		end
		statModeBtn.Activated:Connect(function()
			_selectedBurnMode = "StatBoost"
			renderSubPanel()
		end)

		local otherSlot = if _selectedBurnSlot == 1 then 2 else 1
		local otherScrollId = _localScrollIds[otherSlot]
		local upgLabel = if otherScrollId ~= nil
			then string.format("Upgrade [%d] %s (+1 Tier)", otherSlot, lookupDisplayName(otherScrollId))
			else "Upgrade Other Scroll (Need 2 Scrolls)"
		local upgModeBtn = UiModalState.CreateActionButton(
			modeRow,
			"Mode_UpgradeScroll",
			upgLabel,
			UDim2.fromOffset(270, 28),
			if _selectedBurnMode == "UpgradeScroll" and canUpgradeOther then Theme.Gold else Theme.StrokeMuted
		)
		upgModeBtn.TextSize = 11
		upgModeBtn.Active = canUpgradeOther
		upgModeBtn.TextColor3 = if canUpgradeOther then Theme.TextBone else Theme.TextDim
		upgModeBtn.ZIndex = 16
		if _selectedBurnMode == "UpgradeScroll" and canUpgradeOther then
			upgModeBtn.BackgroundColor3 = Color3.fromRGB(46, 38, 20)
		end
		if canUpgradeOther then
			upgModeBtn.Activated:Connect(function()
				_selectedBurnMode = "UpgradeScroll"
				renderSubPanel()
			end)
		end

		-- Row 3: Stat pills (when StatBoost) + Confirm button
		local bottomRow = Instance.new("Frame")
		bottomRow.Position = UDim2.fromOffset(12, 108)
		bottomRow.Size = UDim2.new(1, -24, 0, 34)
		bottomRow.BackgroundTransparency = 1
		bottomRow.ZIndex = 14
		bottomRow.Parent = sub

		if _selectedBurnMode == "StatBoost" then
			local statRow = Instance.new("Frame")
			statRow.Size = UDim2.new(1, -158, 1, 0)
			statRow.BackgroundTransparency = 1
			statRow.ZIndex = 14
			statRow.Parent = bottomRow

			local statLayout = Instance.new("UIListLayout")
			statLayout.FillDirection = Enum.FillDirection.Horizontal
			statLayout.Padding = UDim.new(0, 6)
			statLayout.VerticalAlignment = Enum.VerticalAlignment.Center
			statLayout.Parent = statRow

			for _, statDef in ipairs(BURN_STAT_CHOICES) do
				local isChosen = (_selectedBurnStat == statDef.StatName)
				local sBtn = UiModalState.CreateActionButton(
					statRow,
					"Stat_" .. statDef.StatName,
					statDef.Label,
					UDim2.fromOffset(112, 28),
					if isChosen then Theme.Aether else Theme.StrokeMuted
				)
				sBtn.TextSize = 10
				sBtn.ZIndex = 16
				if isChosen then
					sBtn.BackgroundColor3 = Color3.fromRGB(22, 42, 54)
				end
				local capturedStat = statDef.StatName
				sBtn.Activated:Connect(function()
					_selectedBurnStat = capturedStat
					renderSubPanel()
				end)
			end
		end

		local confirmBtn = UiModalState.CreateActionButton(
			bottomRow,
			"ConfirmBurn",
			"Confirm Burn",
			UDim2.fromOffset(144, 32),
			Theme.Ember
		)
		confirmBtn.AnchorPoint = Vector2.new(1, 0.5)
		confirmBtn.Position = UDim2.new(1, 0, 0.5, 0)
		confirmBtn.BackgroundColor3 = Color3.fromRGB(58, 30, 20)
		confirmBtn.ZIndex = 16
		confirmBtn.Activated:Connect(function()
			local scrollId = _localScrollIds[_selectedBurnSlot]
			local remote = _campfireActionRemote
			if scrollId == nil or remote == nil then
				return
			end
			local burnOptions: { [string]: unknown } = {
				Mode = _selectedBurnMode,
				ConsumeEquippedSlot = _selectedBurnSlot,
			}
			if _selectedBurnMode == "UpgradeScroll" then
				burnOptions["TargetSlotIndex"] = otherSlot
			else
				burnOptions["StatName"] = _selectedBurnStat
			end
			remote:FireServer("SubmitChoice", {
				OptionId = optionId,
				BurnedScrollId = scrollId,
				BurnOptions = burnOptions,
			})
		end)
		return
	end

	if _expandedOptionKind == "UpgradeRune" and _expandedOptionId ~= nil then
		sub.Visible = true
		local optionId = _expandedOptionId
		local runeIds = getSortedEquippedRuneIds()

		local header = Instance.new("TextLabel")
		header.Position = UDim2.fromOffset(12, 8)
		header.Size = UDim2.new(1, -24, 0, 20)
		header.BackgroundTransparency = 1
		header.Font = Enum.Font.GothamBold
		header.Text = "WHISPERED TEMPERING — SELECT AN EQUIPPED RUNE (+1 TIER, NO HP HEAL)"
		header.TextColor3 = Theme.Spirit
		header.TextSize = 11
		header.TextXAlignment = Enum.TextXAlignment.Left
		header.Active = false
		header.ZIndex = 14
		header.Parent = sub

		if #runeIds == 0 then
			local emptyLbl = Instance.new("TextLabel")
			emptyLbl.Position = UDim2.fromOffset(12, 40)
			emptyLbl.Size = UDim2.new(1, -24, 0, 44)
			emptyLbl.BackgroundTransparency = 1
			emptyLbl.Font = Enum.Font.GothamMedium
			emptyLbl.Text = "No equipped Runes available to temper."
			emptyLbl.TextColor3 = Theme.TextMuted
			emptyLbl.TextSize = 12
			emptyLbl.TextXAlignment = Enum.TextXAlignment.Left
			emptyLbl.Active = false
			emptyLbl.ZIndex = 14
			emptyLbl.Parent = sub
			return
		end

		-- Ensure valid default selection
		if _selectedUpgradeRuneId == nil or (_localRuneTiers[_selectedUpgradeRuneId] or 0) <= 0 then
			_selectedUpgradeRuneId = runeIds[1]
		end

		local runeRow = Instance.new("Frame")
		runeRow.Position = UDim2.fromOffset(12, 34)
		runeRow.Size = UDim2.new(1, -24, 0, 62)
		runeRow.BackgroundTransparency = 1
		runeRow.ZIndex = 14
		runeRow.Parent = sub

		local runeLayout = Instance.new("UIListLayout")
		runeLayout.FillDirection = Enum.FillDirection.Horizontal
		runeLayout.Padding = UDim.new(0, 8)
		runeLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		runeLayout.Parent = runeRow

		for _, runeId in ipairs(runeIds) do
			local curTier = _localRuneTiers[runeId] or 1
			local rName, rElem, maxTier = lookupRuneInfo(runeId)
			local elemCol = ElementColors[rElem] or Theme.Spirit
			local isMax = curTier >= maxTier
			local isSelected = (_selectedUpgradeRuneId == runeId)

			local rBtn = UiModalState.CreateActionButton(
				runeRow,
				"RuneOpt_" .. runeId,
				string.format("%s\n%s", rName, if isMax then "MAX TIER" else string.format("T%d -> T%d", curTier, curTier + 1)),
				UDim2.fromOffset(158, 52),
				if isSelected and not isMax then elemCol else Theme.StrokeMuted
			)
			rBtn.TextSize = 11
			rBtn.Active = not isMax
			rBtn.TextColor3 = if isMax then Theme.TextDim else elemCol
			rBtn.ZIndex = 16
			if isSelected and not isMax then
				rBtn.BackgroundColor3 = Color3.fromRGB(30, 26, 46)
			end
			if not isMax then
				local capturedRuneId = runeId
				rBtn.Activated:Connect(function()
					_selectedUpgradeRuneId = capturedRuneId
					renderSubPanel()
				end)
			end
		end

		local confirmBtn = UiModalState.CreateActionButton(
			sub,
			"ConfirmUpgradeRune",
			"Temper Selected Rune",
			UDim2.fromOffset(186, 34),
			Theme.Spirit
		)
		confirmBtn.AnchorPoint = Vector2.new(1, 1)
		confirmBtn.Position = UDim2.new(1, -12, 1, -10)
		confirmBtn.BackgroundColor3 = Color3.fromRGB(38, 24, 58)
		confirmBtn.ZIndex = 16
		confirmBtn.Activated:Connect(function()
			local runeId = _selectedUpgradeRuneId
			local remote = _campfireActionRemote
			if runeId == nil or remote == nil then
				return
			end
			remote:FireServer("SubmitChoice", {
				OptionId = optionId,
				RuneId = runeId,
			})
		end)
		return
	end

	-- Idle prompt
	sub.Visible = true
	local hint = Instance.new("TextLabel")
	hint.Size = UDim2.fromScale(1, 1)
	hint.BackgroundTransparency = 1
	hint.Font = Enum.Font.GothamMedium
	hint.Text = "Each player may take 1 Sanctuary action per Campfire visit. Select Rest, Burn a Scroll, or a Class action above."
	hint.TextColor3 = Theme.TextMuted
	hint.TextSize = 12
	hint.TextWrapped = true
	hint.Active = false
	hint.ZIndex = 14
	hint.Parent = sub
end

renderCampfireContent = function(): ()
	if _metaLabel ~= nil then
		_metaLabel.Text = string.format(
			"Pending Shards: %d   |   Banked: %d   |   Equipped Scrolls: %d   |   Runes: %d",
			_pendingShards,
			_bankedShards,
			#_localScrollIds,
			#getSortedEquippedRuneIds()
		)
	end

	-- 1. Party Vitals & Status Strip
	local partyRow = _partyRow
	if partyRow ~= nil then
		for _, child in ipairs(partyRow:GetChildren()) do
			if child:IsA("GuiObject") then
				child:Destroy()
			end
		end

		for _, member in ipairs(_partyMembers) do
			local card = Instance.new("Frame")
			card.Name = "Member_" .. tostring(member.UserId)
			card.Size = UDim2.fromOffset(186, 56)
			card.BackgroundColor3 = Theme.CardBg
			card.BackgroundTransparency = 0.08
			card.BorderSizePixel = 0
			card.ZIndex = 13
			card.Parent = partyRow
			UiModalState.AddCorner(card, 6)
			UiModalState.AddStroke(
				card,
				if member.HasChosenCampfire then Theme.Success else Theme.StrokeMuted,
				1.2
			)

			local nameLbl = Instance.new("TextLabel")
			nameLbl.Position = UDim2.fromOffset(8, 4)
			nameLbl.Size = UDim2.new(1, -66, 0, 16)
			nameLbl.BackgroundTransparency = 1
			nameLbl.Font = Enum.Font.GothamBold
			nameLbl.Text = member.Name
			nameLbl.TextColor3 = Theme.TextBone
			nameLbl.TextSize = 11
			nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
			nameLbl.TextXAlignment = Enum.TextXAlignment.Left
			nameLbl.ZIndex = 14
			nameLbl.Parent = card

			local stateTag = Instance.new("TextLabel")
			stateTag.AnchorPoint = Vector2.new(1, 0)
			stateTag.Position = UDim2.new(1, -6, 0, 4)
			stateTag.Size = UDim2.fromOffset(56, 15)
			stateTag.BackgroundTransparency = 1
			stateTag.Font = Enum.Font.GothamBold
			stateTag.Text = if member.HasChosenCampfire then "READY" else "CHOOSING"
			stateTag.TextColor3 = if member.HasChosenCampfire then Theme.Success else Theme.Ember
			stateTag.TextSize = 9
			stateTag.TextXAlignment = Enum.TextXAlignment.Right
			stateTag.ZIndex = 14
			stateTag.Parent = card

			local hpTrack = Instance.new("Frame")
			hpTrack.Position = UDim2.fromOffset(8, 24)
			hpTrack.Size = UDim2.new(1, -16, 0, 12)
			hpTrack.BackgroundColor3 = Color3.fromRGB(48, 20, 24)
			hpTrack.BorderSizePixel = 0
			hpTrack.ZIndex = 14
			hpTrack.Parent = card
			UiModalState.AddCorner(hpTrack, 3)

			local hpFill = Instance.new("Frame")
			hpFill.Size = UDim2.fromScale(math.clamp(member.HP / member.MaxHP, 0, 1), 1)
			hpFill.BackgroundColor3 = Color3.fromRGB(218, 66, 72)
			hpFill.BorderSizePixel = 0
			hpFill.ZIndex = 15
			hpFill.Parent = hpTrack
			UiModalState.AddCorner(hpFill, 3)

			local hpTxt = Instance.new("TextLabel")
			hpTxt.Size = UDim2.fromScale(1, 1)
			hpTxt.BackgroundTransparency = 1
			hpTxt.Font = Enum.Font.GothamBold
			hpTxt.Text = if member.Shield > 0
				then string.format("%d/%d (+%d)", member.HP, member.MaxHP, member.Shield)
				else string.format("%d / %d HP", member.HP, member.MaxHP)
			hpTxt.TextColor3 = Theme.TextBone
			hpTxt.TextSize = 9
			hpTxt.ZIndex = 16
			hpTxt.Parent = hpTrack

			local subLbl = Instance.new("TextLabel")
			subLbl.Position = UDim2.fromOffset(8, 39)
			subLbl.Size = UDim2.new(1, -16, 0, 14)
			subLbl.BackgroundTransparency = 1
			subLbl.Font = Enum.Font.Gotham
			subLbl.Text = string.format("%s  ·  %d Scrolls", lookupDisplayName(member.ClassId), #member.ScrollIds)
			subLbl.TextColor3 = Theme.TextMuted
			subLbl.TextSize = 9
			subLbl.TextTruncate = Enum.TextTruncate.AtEnd
			subLbl.TextXAlignment = Enum.TextXAlignment.Left
			subLbl.ZIndex = 14
			subLbl.Parent = card
		end
	end

	-- 2. Campfire Options Row
	local optContainer = _optionsContainer
	if optContainer ~= nil then
		for _, child in ipairs(optContainer:GetChildren()) do
			if child:IsA("GuiObject") then
				child:Destroy()
			end
		end

		local count = math.max(1, #_options)
		local cardW = math.clamp(math.floor((760 - (count - 1) * 12) / count), 210, 250)

		for _, opt in ipairs(_options) do
			local accent = if opt.Kind == "Rest"
				then Theme.Success
				elseif opt.Kind == "BurnScroll" then Theme.Ember
				elseif opt.Kind == "UpgradeRune" then Theme.Spirit
				else Theme.Aether

			local isExpanded = (_expandedOptionId == opt.OptionId)
			local isInteractive = opt.Enabled and not _hasChosen
			if opt.Kind == "BurnScroll" and #_localScrollIds == 0 then
				isInteractive = false
			end

			local card = Instance.new("TextButton")
			card.Name = "Option_" .. opt.OptionId
			card.Size = UDim2.fromOffset(cardW, 132)
			card.BackgroundColor3 = if isExpanded
				then Color3.fromRGB(34, 38, 52)
				elseif isInteractive then Theme.CardBg
				else Theme.CardDisabled
			card.BackgroundTransparency = if isInteractive then 0.05 else 0.30
			card.BorderSizePixel = 0
			card.AutoButtonColor = false
			card.Active = isInteractive
			card.Modal = true
			card.Text = ""
			card.ZIndex = 15
			card.Parent = optContainer
			UiModalState.AddCorner(card, 8)
			local stroke = UiModalState.AddStroke(
				card,
				if isExpanded or isInteractive then accent else Theme.StrokeMuted,
				if isExpanded then 2.2 else 1.3
			)

			local kindTag = Instance.new("TextLabel")
			kindTag.Position = UDim2.fromOffset(12, 8)
			kindTag.Size = UDim2.new(1, -24, 0, 14)
			kindTag.BackgroundTransparency = 1
			kindTag.Font = Enum.Font.GothamBold
			kindTag.Text = string.upper(opt.Kind)
			kindTag.TextColor3 = if isInteractive then accent else Theme.TextDim
			kindTag.TextSize = 10
			kindTag.TextXAlignment = Enum.TextXAlignment.Left
			kindTag.Active = false
			kindTag.ZIndex = 16
			kindTag.Parent = card

			local title = Instance.new("TextLabel")
			title.Position = UDim2.fromOffset(12, 24)
			title.Size = UDim2.new(1, -24, 0, 22)
			title.BackgroundTransparency = 1
			title.Font = Enum.Font.GothamBlack
			title.Text = opt.Title
			title.TextColor3 = if isInteractive then Theme.TextBone else Theme.TextDim
			title.TextSize = 14
			title.TextTruncate = Enum.TextTruncate.AtEnd
			title.TextXAlignment = Enum.TextXAlignment.Left
			title.Active = false
			title.ZIndex = 16
			title.Parent = card

			local descText = opt.Description
			if opt.Kind == "Rest" and opt.HealPercent ~= nil then
				local healPreview = math.max(1, math.floor(_localMaxHp * opt.HealPercent + 0.5))
				descText = string.format("%s (+%d HP preview)", opt.Description, healPreview)
			elseif opt.Kind == "BurnScroll" and #_localScrollIds == 0 then
				descText = "Requires at least 1 equipped Scroll."
			end

			local desc = Instance.new("TextLabel")
			desc.Position = UDim2.fromOffset(12, 48)
			desc.Size = UDim2.new(1, -24, 0, 52)
			desc.BackgroundTransparency = 1
			desc.Font = Enum.Font.Gotham
			desc.Text = descText
			desc.TextColor3 = Theme.TextMuted
			desc.TextSize = 11
			desc.TextWrapped = true
			desc.TextXAlignment = Enum.TextXAlignment.Left
			desc.TextYAlignment = Enum.TextYAlignment.Top
			desc.Active = false
			desc.ZIndex = 16
			desc.Parent = card

			local cta = Instance.new("TextLabel")
			cta.AnchorPoint = Vector2.new(0, 1)
			cta.Position = UDim2.new(0, 12, 1, -8)
			cta.Size = UDim2.new(1, -24, 0, 18)
			cta.BackgroundTransparency = 1
			cta.Font = Enum.Font.GothamBold
			cta.Text = if _hasChosen
				then "ACTION USED"
				elseif not isInteractive then "UNAVAILABLE"
				elseif opt.Kind == "BurnScroll" or opt.Kind == "UpgradeRune" then "CONFIGURE BELOW"
				else "CLICK TO PERFORM"
			cta.TextColor3 = if isInteractive then accent else Theme.TextDim
			cta.TextSize = 10
			cta.TextXAlignment = Enum.TextXAlignment.Left
			cta.Active = false
			cta.ZIndex = 16
			cta.Parent = card

			if isInteractive then
				local capturedOpt = opt
				card.MouseEnter:Connect(function()
					card.BackgroundColor3 = Theme.CardHover
					stroke.Thickness = 2.0
				end)
				card.MouseLeave:Connect(function()
					card.BackgroundColor3 = if _expandedOptionId == capturedOpt.OptionId
						then Color3.fromRGB(34, 38, 52)
						else Theme.CardBg
					stroke.Thickness = if _expandedOptionId == capturedOpt.OptionId then 2.2 else 1.3
				end)
				card.Activated:Connect(function()
					if _hasChosen then
						return
					end
					if capturedOpt.Kind == "BurnScroll" or capturedOpt.Kind == "UpgradeRune" then
						_expandedOptionKind = capturedOpt.Kind
						_expandedOptionId = capturedOpt.OptionId
						renderCampfireContent()
					else
						if _campfireActionRemote ~= nil then
							_campfireActionRemote:FireServer("SubmitChoice", {
								OptionId = capturedOpt.OptionId,
							})
						end
					end
				end)
			end
		end
	end

	renderSubPanel()

	if _statusLabel ~= nil then
		if _feedbackText ~= "" then
			_statusLabel.Text = _feedbackText
			_statusLabel.TextColor3 = _feedbackColor
		else
			_statusLabel.Text = string.format("Your Vitals: %d / %d HP  ·  Choose wisely before pressing onward.", _localHp, _localMaxHp)
			_statusLabel.TextColor3 = Theme.TextMuted
		end
	end
end

local function buildGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("CampfireUi")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "CampfireUi"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 28
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	-- Backdrop & ClickSink sit strictly behind CampfirePanel (ZIndex 1 < panel ZIndex 10 < buttons 15-16).
	local backdrop = UiModalState.CreateModalBackdrop(gui, "CampfireBackdrop", 1)
	local clickSink = backdrop:FindFirstChild("ClickSink")
	if clickSink ~= nil and clickSink:IsA("GuiObject") then
		clickSink.ZIndex = 1
	end
	_backdrop = backdrop

	-- Non-clickable Frame container (Active = true, NEVER a TextButton/ImageButton) above ClickSink.
	local panel = Instance.new("Frame")
	panel.Name = "CampfirePanel"
	panel.AnchorPoint = Vector2.new(0.5, 0.5)
	panel.Position = UDim2.fromScale(0.5, 0.5)
	panel.Size = UDim2.fromOffset(810, 504)
	panel.BackgroundColor3 = Theme.PanelBg
	panel.BackgroundTransparency = 0.05
	panel.BorderSizePixel = 0
	panel.Active = true
	panel.ZIndex = 10
	panel.Parent = backdrop
	UiModalState.AddCorner(panel, 10)
	UiModalState.AddStroke(panel, Theme.Ember, 1.5)

	-- Header
	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 68)
	header.BackgroundColor3 = Theme.PanelAlt
	header.BackgroundTransparency = 0.12
	header.BorderSizePixel = 0
	header.ZIndex = 12
	header.Parent = panel
	UiModalState.AddCorner(header, 10)

	local title = Instance.new("TextLabel")
	title.Position = UDim2.fromOffset(20, 10)
	title.Size = UDim2.new(1, -130, 0, 26)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamBlack
	title.Text = "SANCTUARY CAMPFIRE"
	title.TextColor3 = Theme.Ember
	title.TextSize = 20
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.ZIndex = 14
	title.Parent = header

	local meta = Instance.new("TextLabel")
	meta.Position = UDim2.fromOffset(20, 40)
	meta.Size = UDim2.new(1, -130, 0, 18)
	meta.BackgroundTransparency = 1
	meta.Font = Enum.Font.GothamMedium
	meta.Text = "Pending Shards: 0   |   Banked: 0"
	meta.TextColor3 = Theme.TextMuted
	meta.TextSize = 12
	meta.TextXAlignment = Enum.TextXAlignment.Left
	meta.ZIndex = 14
	meta.Parent = header
	_metaLabel = meta

	local hideBtn = UiModalState.CreateActionButton(
		header,
		"HideButton",
		"Hide",
		UDim2.fromOffset(78, 30),
		Theme.StrokeMuted
	)
	hideBtn.AnchorPoint = Vector2.new(1, 0.5)
	hideBtn.Position = UDim2.new(1, -16, 0.5, 0)
	hideBtn.ZIndex = 15
	hideBtn.Activated:Connect(function()
		_dismissedVisitId = _activeVisitId
		setOpen(false)
	end)

	-- Party strip
	local partyRow = Instance.new("Frame")
	partyRow.Name = "PartyStrip"
	partyRow.Position = UDim2.fromOffset(20, 78)
	partyRow.Size = UDim2.new(1, -40, 0, 58)
	partyRow.BackgroundTransparency = 1
	partyRow.ZIndex = 12
	partyRow.Parent = panel
	_partyRow = partyRow

	local partyLayout = Instance.new("UIListLayout")
	partyLayout.FillDirection = Enum.FillDirection.Horizontal
	partyLayout.Padding = UDim.new(0, 10)
	partyLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	partyLayout.Parent = partyRow

	-- Options row
	local optionsRow = Instance.new("Frame")
	optionsRow.Name = "OptionsRow"
	optionsRow.Position = UDim2.fromOffset(20, 146)
	optionsRow.Size = UDim2.new(1, -40, 0, 134)
	optionsRow.BackgroundTransparency = 1
	optionsRow.ZIndex = 12
	optionsRow.Parent = panel
	_optionsContainer = optionsRow

	local optLayout = Instance.new("UIListLayout")
	optLayout.FillDirection = Enum.FillDirection.Horizontal
	optLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	optLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	optLayout.Padding = UDim.new(0, 12)
	optLayout.Parent = optionsRow

	-- Interactive sub-panel (Burn Scroll / Upgrade Rune configurator)
	local subPanel = Instance.new("Frame")
	subPanel.Name = "SubPanel"
	subPanel.Position = UDim2.fromOffset(20, 290)
	subPanel.Size = UDim2.new(1, -40, 0, 154)
	subPanel.BackgroundColor3 = Theme.PanelAlt
	subPanel.BackgroundTransparency = 0.12
	subPanel.BorderSizePixel = 0
	subPanel.ZIndex = 12
	subPanel.Parent = panel
	UiModalState.AddCorner(subPanel, 8)
	UiModalState.AddStroke(subPanel, Theme.StrokeMuted, 1.1)
	_subPanel = subPanel

	-- Footer with Continue / Leave Campfire button
	local footer = Instance.new("Frame")
	footer.Name = "Footer"
	footer.AnchorPoint = Vector2.new(0, 1)
	footer.Position = UDim2.new(0, 20, 1, -12)
	footer.Size = UDim2.new(1, -40, 0, 38)
	footer.BackgroundTransparency = 1
	footer.ZIndex = 12
	footer.Parent = panel

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Size = UDim2.new(1, -196, 1, 0)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Font = Enum.Font.GothamMedium
	statusLabel.Text = ""
	statusLabel.TextColor3 = Theme.TextMuted
	statusLabel.TextSize = 12
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
	statusLabel.ZIndex = 14
	statusLabel.Parent = footer
	_statusLabel = statusLabel

	local continueBtn = UiModalState.CreateActionButton(
		footer,
		"ContinueButton",
		"Continue / Leave Campfire",
		UDim2.fromOffset(186, 34),
		Theme.Aether
	)
	continueBtn.AnchorPoint = Vector2.new(1, 0.5)
	continueBtn.Position = UDim2.new(1, 0, 0.5, 0)
	continueBtn.ZIndex = 15
	continueBtn.Activated:Connect(function()
		if _campfireActionRemote ~= nil then
			_campfireActionRemote:FireServer("CompleteCampfire")
		end
	end)

	return gui
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }

	-- Sync local player vitals/scrolls/runes from Hud packet if present, re-rendering ONLY on actual changes
	-- so 10Hz unchanged HUD syncs never destroy option/sub-panel buttons mid-click.
	local rawHud = tbl["Hud"]
	if typeof(rawHud) == "table" then
		local prevHudSig = computeLocalHudSignature()
		local h = rawHud :: { [string]: unknown }
		if typeof(h["HP"]) == "number" then
			_localHp = h["HP"] :: number
		end
		if typeof(h["MaxHP"]) == "number" then
			_localMaxHp = math.max(1, h["MaxHP"] :: number)
		end
		if typeof(h["ScrollIds"]) == "table" then
			table.clear(_localScrollIds)
			for _, v in ipairs(h["ScrollIds"] :: { unknown }) do
				if typeof(v) == "string" then
					table.insert(_localScrollIds, v)
				end
			end
		end
		if typeof(h["ScrollTiers"]) == "table" then
			table.clear(_localScrollTiers)
			for k, v in pairs(h["ScrollTiers"] :: { [unknown]: unknown }) do
				if typeof(k) == "string" and typeof(v) == "number" then
					_localScrollTiers[k] = v
				end
			end
		end
		if typeof(h["RuneTiers"]) == "table" then
			table.clear(_localRuneTiers)
			for k, v in pairs(h["RuneTiers"] :: { [unknown]: unknown }) do
				if typeof(k) == "string" and typeof(v) == "number" then
					_localRuneTiers[k] = v
				end
			end
		end
		if _isOpen and computeLocalHudSignature() ~= prevHudSig then
			renderCampfireContent()
		end
	end

	local rawState = tbl["State"]
	if typeof(rawState) ~= "table" then
		return
	end
	local s = rawState :: { [string]: unknown }
	local prevVisitId = _activeVisitId

	if typeof(s["Phase"]) == "string" then
		_currentPhase = s["Phase"] :: string
	end
	if typeof(s["PendingShards"]) == "number" then
		_pendingShards = s["PendingShards"] :: number
	end
	if typeof(s["BankedShards"]) == "number" then
		_bankedShards = s["BankedShards"] :: number
	end
	_activeVisitId = if typeof(s["ActiveCampfireVisitId"]) == "string"
		then s["ActiveCampfireVisitId"] :: string
		else nil

	if tbl["Party"] ~= nil then
		_partyMembers = parseParty(tbl["Party"])
		local localPlayer = Players.LocalPlayer
		if localPlayer ~= nil then
			for _, member in ipairs(_partyMembers) do
				if member.UserId == localPlayer.UserId then
					_localHp = member.HP
					_localMaxHp = member.MaxHP
					_localScrollIds = table.clone(member.ScrollIds)
					_localScrollTiers = member.ScrollTiers
					_localRuneTiers = member.RuneTiers
					_hasChosen = member.HasChosenCampfire
					break
				end
			end
		end
	end

	if typeof(tbl["Campfire"]) == "table" then
		local cf = tbl["Campfire"] :: { [string]: unknown }
		if typeof(cf["VisitId"]) == "string" then
			_activeVisitId = cf["VisitId"] :: string
		end
		_hasChosen = cf["HasChosen"] == true
		_options = parseOptions(cf["Options"])
	elseif typeof(tbl["CampfireOptions"]) == "table" then
		_options = parseOptions(tbl["CampfireOptions"])
	end

	local rawFeedback = tbl["Feedback"]
	if typeof(rawFeedback) == "table" then
		local fb = rawFeedback :: { [string]: unknown }
		if fb["Channel"] == "CampfireAction" then
			if fb["Ok"] == false and typeof(fb["Error"]) == "string" then
				_feedbackText = "Campfire action failed: " .. (fb["Error"] :: string)
				_feedbackColor = Theme.Danger
			elseif fb["Action"] == "SubmitChoice" and fb["Ok"] == true then
				_feedbackText = "Sanctuary action completed."
				_feedbackColor = Theme.Success
				_expandedOptionKind = nil
				_expandedOptionId = nil
			end
		end
	end

	if _activeVisitId ~= prevVisitId then
		_expandedOptionKind = nil
		_expandedOptionId = nil
		_dismissedVisitId = nil
		_feedbackText = ""
	end

	if _currentPhase == "Campfire" then
		if #_options == 0 and _campfireActionRemote ~= nil then
			_campfireActionRemote:FireServer("GetOptions")
		end
		renderCampfireContent()
		if _dismissedVisitId ~= _activeVisitId then
			setOpen(true)
		end
	else
		setOpen(false)
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if eventType ~= "InteractPromptTriggered" then
		return
	end
	if typeof(rawPayload) ~= "table" then
		return
	end
	local p = rawPayload :: { [string]: unknown }
	if p["NodeType"] ~= "Campfire" and p["PropId"] ~= "Campfire" then
		return
	end
	if _currentPhase ~= "Campfire" then
		return
	end
	_dismissedVisitId = nil
	if _campfireActionRemote ~= nil then
		_campfireActionRemote:FireServer("GetOptions")
	end
	renderCampfireContent()
	setOpen(true)
end

local CampfireUi = {}

function CampfireUi:IsOpen(): boolean
	return _isOpen
end

function CampfireUi:Close(): ()
	setOpen(false)
end

function CampfireUi:Start(): ()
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

	_gui = buildGui(playerGui)

	local gameRemotes = Remotes.GetGameRemotes()
	_campfireActionRemote = gameRemotes.CampfireAction
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_presConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
end

function CampfireUi:Stop(): ()
	if not _running then
		return
	end
	_running = false
	setOpen(false)

	if _syncConn ~= nil then
		_syncConn:Disconnect()
		_syncConn = nil
	end
	if _presConn ~= nil then
		_presConn:Disconnect()
		_presConn = nil
	end
	if _gui ~= nil then
		_gui:Destroy()
		_gui = nil
	end
	_backdrop = nil
end

return CampfireUi
