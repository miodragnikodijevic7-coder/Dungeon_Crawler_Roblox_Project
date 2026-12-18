--!strict

-- Encounter & Reward Draft UI (`EncounterUi.luau`).
-- Dynamically renders three modes strictly from ContentRegistry + RunStateSync:
--   1. Event choice cards (title, flavor text, cost/effect preview chips, ambush warning).
--   2. Puzzle sequence/alignment prompts (clue text, step slots, attempts remaining, clickable glyph tokens).
--   3. Post-combat / Event / Puzzle Rune & Scroll reward drafts (element, rarity, tier upgrade preview,
--      and inline Slot 1 / Slot 2 replacement when Scroll slots are full).
-- Submits via the existing MapAction remote (`EventChoice`, `PuzzleStep`, `ClaimReward`, `SkipReward`).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local UiModalState = require(script.Parent.UiModalState)

type EventEncounterView = {
	Kind: "Event",
	NodeId: string,
	EncounterId: string,
	Status: string,
	SelectedChoiceId: string?,
}

type PuzzleEncounterView = {
	Kind: "Puzzle",
	NodeId: string,
	EncounterId: string,
	Status: string,
	CurrentStepIndex: number,
	TotalSteps: number,
	SubmittedSteps: { string },
	MaxAttempts: number,
	AttemptsUsed: number,
	RemainingAttempts: number,
	AvailableTokens: { string },
}

type RewardChoiceView = {
	ContentId: string,
	Kind: "Rune" | "Scroll",
	CurrentTier: number,
	NextTier: number,
	MaxTier: number,
	IsUpgrade: boolean,
}

type RewardOfferView = {
	OfferId: string,
	Kind: "Rune" | "Scroll",
	SourceNodeId: string,
	SourceLabel: string,
	PreferredElement: string?,
	SlotsFull: boolean,
	MaxScrollSlots: number,
	EquippedScrollIds: { string },
	EquippedScrollTiers: { [string]: number },
	Choices: { RewardChoiceView },
}

local Theme = UiModalState.Theme
local ElementColors = UiModalState.ElementColors
local RarityColors = UiModalState.RarityColors

local _running = false
local _isOpen = false
local _gui: ScreenGui? = nil
local _backdrop: Frame? = nil
local _panelStroke: UIStroke? = nil
local _tagLabel: TextLabel? = nil
local _titleLabel: TextLabel? = nil
local _descLabel: TextLabel? = nil
local _bodyFrame: Frame? = nil
local _footerStatus: TextLabel? = nil
local _footerActionBtn: TextButton? = nil
local _closeBtn: TextButton? = nil

local _syncConn: RBXScriptConnection? = nil
local _presConn: RBXScriptConnection? = nil
local _mapActionRemote: RemoteEvent? = nil

local _activeEvent: EventEncounterView? = nil
local _activePuzzle: PuzzleEncounterView? = nil
local _pendingReward: RewardOfferView? = nil
local _pendingShards = 0
local _localClassId: string? = nil
local _dismissedKey: string? = nil
local _transientFeedbackText = ""
local _transientFeedbackColor: Color3 = Theme.TextMuted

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
		return "Empty"
	end
	local def = ContentRegistry:GetById(contentId)
	if def ~= nil and def.Name ~= "" then
		return def.Name
	end
	return contentId
end

local function parseEncounter(raw: unknown): (EventEncounterView?, PuzzleEncounterView?)
	if typeof(raw) ~= "table" then
		return nil, nil
	end
	local t = raw :: { [string]: unknown }
	local kind = t["Kind"]
	local nodeId = if typeof(t["NodeId"]) == "string" then t["NodeId"] :: string else ""
	local encounterId = if typeof(t["EncounterId"]) == "string" then t["EncounterId"] :: string else ""
	local status = if typeof(t["Status"]) == "string" then t["Status"] :: string else ""

	if kind == "Event" and encounterId ~= "" then
		return {
			Kind = "Event",
			NodeId = nodeId,
			EncounterId = encounterId,
			Status = status,
			SelectedChoiceId = if typeof(t["SelectedChoiceId"]) == "string"
				then t["SelectedChoiceId"] :: string
				else nil,
		}, nil
	end

	if kind == "Puzzle" and encounterId ~= "" then
		local submitted: { string } = {}
		if typeof(t["SubmittedSteps"]) == "table" then
			for _, v in ipairs(t["SubmittedSteps"] :: { unknown }) do
				if typeof(v) == "string" then
					table.insert(submitted, v)
				end
			end
		end
		local tokens: { string } = {}
		if typeof(t["AvailableTokens"]) == "table" then
			for _, v in ipairs(t["AvailableTokens"] :: { unknown }) do
				if typeof(v) == "string" then
					table.insert(tokens, v)
				end
			end
		end
		return nil, {
			Kind = "Puzzle",
			NodeId = nodeId,
			EncounterId = encounterId,
			Status = status,
			CurrentStepIndex = if typeof(t["CurrentStepIndex"]) == "number" then t["CurrentStepIndex"] :: number else 1,
			TotalSteps = if typeof(t["TotalSteps"]) == "number" then t["TotalSteps"] :: number else #tokens,
			SubmittedSteps = submitted,
			MaxAttempts = if typeof(t["MaxAttempts"]) == "number" then t["MaxAttempts"] :: number else 3,
			AttemptsUsed = if typeof(t["AttemptsUsed"]) == "number" then t["AttemptsUsed"] :: number else 0,
			RemainingAttempts = if typeof(t["RemainingAttempts"]) == "number"
				then t["RemainingAttempts"] :: number
				else 3,
			AvailableTokens = tokens,
		}
	end

	return nil, nil
end

local function parseRewardOffer(raw: unknown): RewardOfferView?
	if typeof(raw) ~= "table" then
		return nil
	end
	local t = raw :: { [string]: unknown }
	local offerId = t["OfferId"]
	local kind = t["Kind"]
	if typeof(offerId) ~= "string" or (kind ~= "Rune" and kind ~= "Scroll") then
		return nil
	end

	local scrollIds: { string } = {}
	if typeof(t["EquippedScrollIds"]) == "table" then
		for _, v in ipairs(t["EquippedScrollIds"] :: { unknown }) do
			if typeof(v) == "string" then
				table.insert(scrollIds, v)
			end
		end
	end

	local scrollTiers: { [string]: number } = {}
	if typeof(t["EquippedScrollTiers"]) == "table" then
		for k, v in pairs(t["EquippedScrollTiers"] :: { [unknown]: unknown }) do
			if typeof(k) == "string" and typeof(v) == "number" then
				scrollTiers[k] = v
			end
		end
	end

	local choices: { RewardChoiceView } = {}
	if typeof(t["Choices"]) == "table" then
		for _, rawChoice in ipairs(t["Choices"] :: { unknown }) do
			if typeof(rawChoice) == "table" then
				local ct = rawChoice :: { [string]: unknown }
				local cid = ct["ContentId"]
				local ckind = ct["Kind"]
				if typeof(cid) == "string" and (ckind == "Rune" or ckind == "Scroll") then
					table.insert(choices, {
						ContentId = cid,
						Kind = ckind :: ("Rune" | "Scroll"),
						CurrentTier = if typeof(ct["CurrentTier"]) == "number" then ct["CurrentTier"] :: number else 0,
						NextTier = if typeof(ct["NextTier"]) == "number" then ct["NextTier"] :: number else 1,
						MaxTier = if typeof(ct["MaxTier"]) == "number" then ct["MaxTier"] :: number else 6,
						IsUpgrade = ct["IsUpgrade"] == true,
					})
				end
			end
		end
	end

	if #choices == 0 then
		return nil
	end

	return {
		OfferId = offerId,
		Kind = kind :: ("Rune" | "Scroll"),
		SourceNodeId = if typeof(t["SourceNodeId"]) == "string" then t["SourceNodeId"] :: string else "",
		SourceLabel = if typeof(t["SourceLabel"]) == "string" then t["SourceLabel"] :: string else "Reward Draft",
		PreferredElement = if typeof(t["PreferredElement"]) == "string" then t["PreferredElement"] :: string else nil,
		SlotsFull = t["SlotsFull"] == true,
		MaxScrollSlots = if typeof(t["MaxScrollSlots"]) == "number" then t["MaxScrollSlots"] :: number else 2,
		EquippedScrollIds = scrollIds,
		EquippedScrollTiers = scrollTiers,
		Choices = choices,
	}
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
	UiModalState:SetModalOpen("Encounter", open)
end

local function clearBody(): ()
	if _bodyFrame == nil then
		return
	end
	for _, child in ipairs(_bodyFrame:GetChildren()) do
		child:Destroy()
	end
end

local function createPreviewChip(parent: Instance, text: string, color: Color3): TextLabel
	local chip = Instance.new("TextLabel")
	chip.AutomaticSize = Enum.AutomaticSize.X
	chip.Size = UDim2.fromOffset(0, 20)
	chip.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
	chip.BorderSizePixel = 0
	chip.Font = Enum.Font.GothamBold
	chip.Text = "  " .. text .. "  "
	chip.TextColor3 = color
	chip.TextSize = 10
	chip.ZIndex = 6
	chip.Parent = parent
	UiModalState.AddCorner(chip, 4)
	UiModalState.AddStroke(chip, color, 1)
	return chip
end

local function renderEventView(evtView: EventEncounterView): ()
	local body = _bodyFrame
	if body == nil then
		return
	end
	clearBody()

	local rawDef = ContentRegistry:GetById(evtView.EncounterId)
	local eventDef: ContentTypes.EventDef? = if rawDef ~= nil and ContentRegistry:GetCategory(evtView.EncounterId) == "Events"
		then (rawDef :: unknown) :: ContentTypes.EventDef
		else nil

	local elem = if eventDef ~= nil and eventDef.Element ~= nil then eventDef.Element else "Neutral"
	local accent = ElementColors[elem] or Theme.Aether
	local rarity = if eventDef ~= nil then eventDef.Rarity else "Common"

	if _panelStroke ~= nil then
		_panelStroke.Color = accent
	end
	if _tagLabel ~= nil then
		_tagLabel.Text = string.format("EVENT  ·  %s  ·  %s", string.upper(elem), string.upper(rarity))
		_tagLabel.TextColor3 = accent
	end
	if _titleLabel ~= nil then
		_titleLabel.Text = if eventDef ~= nil then eventDef.Name else evtView.EncounterId
	end
	if _descLabel ~= nil then
		_descLabel.Text = if eventDef ~= nil then eventDef.Description else "Choose how your party responds."
	end
	if _footerActionBtn ~= nil then
		_footerActionBtn.Visible = false
	end
	if _closeBtn ~= nil then
		_closeBtn.Visible = true
	end

	local listLayout = Instance.new("UIListLayout")
	listLayout.FillDirection = Enum.FillDirection.Vertical
	listLayout.Padding = UDim.new(0, 10)
	listLayout.SortOrder = Enum.SortOrder.LayoutOrder
	listLayout.Parent = body

	if eventDef == nil then
		local fallback = Instance.new("TextLabel")
		fallback.Size = UDim2.new(1, 0, 0, 40)
		fallback.BackgroundTransparency = 1
		fallback.Font = Enum.Font.GothamMedium
		fallback.Text = "Event definition not found in ContentRegistry."
		fallback.TextColor3 = Theme.Danger
		fallback.TextSize = 13
		fallback.Parent = body
		return
	end

	for index, choice in ipairs(eventDef.Choices) do
		local shardDelta = choice.ShardDelta or 0
		local canAfford = shardDelta >= 0 or _pendingShards >= -shardDelta

		local card = Instance.new("TextButton")
		card.Name = "Choice_" .. choice.ChoiceId
		card.LayoutOrder = index
		card.Size = UDim2.new(1, 0, 0, 84)
		card.BackgroundColor3 = if canAfford then Theme.CardBg else Theme.CardDisabled
		card.BackgroundTransparency = if canAfford then 0.06 else 0.30
		card.BorderSizePixel = 0
		card.AutoButtonColor = false
		card.Active = canAfford
		card.Modal = true
		card.Text = ""
		card.ZIndex = 4
		card.Parent = body
		UiModalState.AddCorner(card, 8)
		local cardStroke = UiModalState.AddStroke(
			card,
			if not canAfford
				then Theme.StrokeMuted
				elseif choice.TriggerAmbushThreatBudget ~= nil or choice.TriggerCombatEncounterId ~= nil
				then Theme.Danger
				else accent,
			1.3
		)

		local label = Instance.new("TextLabel")
		label.Size = UDim2.new(1, -24, 0, 22)
		label.Position = UDim2.fromOffset(14, 8)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = string.format("%d.  %s", index, choice.Label)
		label.TextColor3 = if canAfford then Theme.TextBone else Theme.TextDim
		label.TextSize = 14
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.ZIndex = 5
		label.Parent = card

		local desc = Instance.new("TextLabel")
		desc.Size = UDim2.new(1, -24, 0, 18)
		desc.Position = UDim2.fromOffset(14, 31)
		desc.BackgroundTransparency = 1
		desc.Font = Enum.Font.Gotham
		desc.Text = choice.Description
		desc.TextColor3 = Theme.TextMuted
		desc.TextSize = 12
		desc.TextTruncate = Enum.TextTruncate.AtEnd
		desc.TextXAlignment = Enum.TextXAlignment.Left
		desc.ZIndex = 5
		desc.Parent = card

		local chipRow = Instance.new("Frame")
		chipRow.Position = UDim2.fromOffset(14, 54)
		chipRow.Size = UDim2.new(1, -28, 0, 22)
		chipRow.BackgroundTransparency = 1
		chipRow.ZIndex = 5
		chipRow.Parent = card

		local chipLayout = Instance.new("UIListLayout")
		chipLayout.FillDirection = Enum.FillDirection.Horizontal
		chipLayout.Padding = UDim.new(0, 6)
		chipLayout.VerticalAlignment = Enum.VerticalAlignment.Center
		chipLayout.Parent = chipRow

		if shardDelta > 0 then
			createPreviewChip(chipRow, string.format("+%d SHARDS", shardDelta), Theme.Gold)
		elseif shardDelta < 0 then
			createPreviewChip(
				chipRow,
				string.format("%d SHARDS%s", shardDelta, if canAfford then "" else " (INSUFFICIENT)"),
				if canAfford then Theme.Gold else Theme.Danger
			)
		end
		if choice.HpCostPercent ~= nil and choice.HpCostPercent > 0 then
			createPreviewChip(chipRow, string.format("-%d%% MAX HP", math.floor(choice.HpCostPercent * 100 + 0.5)), Theme.Danger)
		end
		if choice.HealPercent ~= nil and choice.HealPercent > 0 then
			createPreviewChip(chipRow, string.format("+%d%% HEAL", math.floor(choice.HealPercent * 100 + 0.5)), Theme.Success)
		end
		if choice.GrantRune == true then
			local runeText = if choice.GrantRuneElement ~= nil
				then string.format("%s RUNE DRAFT", string.upper(choice.GrantRuneElement))
				else "RUNE DRAFT"
			local runeCol = if choice.GrantRuneElement ~= nil
				then (ElementColors[choice.GrantRuneElement] or Theme.Spirit)
				else Theme.Spirit
			createPreviewChip(chipRow, runeText, runeCol)
		end
		if choice.GrantScroll == true then
			createPreviewChip(chipRow, "SCROLL DRAFT", Theme.Aether)
		end
		if choice.TriggerAmbushThreatBudget ~= nil or choice.TriggerCombatEncounterId ~= nil then
			createPreviewChip(chipRow, "TRIGGERS AMBUSH", Theme.Danger)
		end

		if canAfford then
			local choiceId = choice.ChoiceId
			card.MouseEnter:Connect(function()
				card.BackgroundColor3 = Theme.CardHover
				cardStroke.Thickness = 2.0
			end)
			card.MouseLeave:Connect(function()
				card.BackgroundColor3 = Theme.CardBg
				cardStroke.Thickness = 1.3
			end)
			card.Activated:Connect(function()
				if _mapActionRemote ~= nil then
					_mapActionRemote:FireServer("EventChoice", { ChoiceId = choiceId })
				end
			end)
		end
	end

	if _footerStatus ~= nil then
		if _transientFeedbackText ~= "" then
			_footerStatus.Text = _transientFeedbackText
			_footerStatus.TextColor3 = _transientFeedbackColor
		else
			_footerStatus.Text = string.format("Party Pending Shards: %d  ·  Select an option to resolve this shrine.", _pendingShards)
			_footerStatus.TextColor3 = Theme.TextMuted
		end
	end
end

local function renderPuzzleView(pzlView: PuzzleEncounterView): ()
	local body = _bodyFrame
	if body == nil then
		return
	end
	clearBody()

	local rawDef = ContentRegistry:GetById(pzlView.EncounterId)
	local puzzleDef: ContentTypes.PuzzleDef? = if rawDef ~= nil and ContentRegistry:GetCategory(pzlView.EncounterId) == "Puzzles"
		then (rawDef :: unknown) :: ContentTypes.PuzzleDef
		else nil

	local elem = if puzzleDef ~= nil and puzzleDef.Element ~= nil then puzzleDef.Element else "Spirit"
	local accent = ElementColors[elem] or Theme.Spirit
	local kindLabel = if puzzleDef ~= nil then puzzleDef.PuzzleKind else "Mechanism"

	if _panelStroke ~= nil then
		_panelStroke.Color = accent
	end
	if _tagLabel ~= nil then
		_tagLabel.Text = string.format("PUZZLE  ·  %s  ·  %s", string.upper(kindLabel), string.upper(elem))
		_tagLabel.TextColor3 = accent
	end
	if _titleLabel ~= nil then
		_titleLabel.Text = if puzzleDef ~= nil then puzzleDef.Name else pzlView.EncounterId
	end
	if _descLabel ~= nil then
		_descLabel.Text = if puzzleDef ~= nil then puzzleDef.Description else "Activate the runic sequence in the proper order."
	end
	if _footerActionBtn ~= nil then
		_footerActionBtn.Visible = false
	end
	if _closeBtn ~= nil then
		_closeBtn.Visible = true
	end

	-- Reward / Penalty + Attempts header row
	local infoBar = Instance.new("Frame")
	infoBar.Name = "PuzzleInfoBar"
	infoBar.Size = UDim2.new(1, 0, 0, 34)
	infoBar.BackgroundColor3 = Theme.PanelAlt
	infoBar.BackgroundTransparency = 0.16
	infoBar.BorderSizePixel = 0
	infoBar.ZIndex = 4
	infoBar.Parent = body
	UiModalState.AddCorner(infoBar, 6)
	UiModalState.AddStroke(infoBar, Theme.StrokeMuted, 1)

	local infoLayout = Instance.new("UIListLayout")
	infoLayout.FillDirection = Enum.FillDirection.Horizontal
	infoLayout.Padding = UDim.new(0, 8)
	infoLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	infoLayout.Parent = infoBar
	UiModalState.AddPadding(infoBar, 10, 0)

	createPreviewChip(
		infoBar,
		string.format("ATTEMPTS: %d / %d", pzlView.RemainingAttempts, pzlView.MaxAttempts),
		if pzlView.RemainingAttempts <= 1 then Theme.Danger else Theme.Aether
	)
	if puzzleDef ~= nil then
		if puzzleDef.SuccessShardReward > 0 then
			createPreviewChip(infoBar, string.format("REWARD: +%d SHARDS", puzzleDef.SuccessShardReward), Theme.Gold)
		end
		if puzzleDef.SuccessGrantsRune == true then
			createPreviewChip(infoBar, "REWARD: RUNE DRAFT", Theme.Spirit)
		end
		if puzzleDef.FailureDamagePercent ~= nil and puzzleDef.FailureDamagePercent > 0 then
			createPreviewChip(
				infoBar,
				string.format("TRAP ON FAIL: -%d%% HP", math.floor(puzzleDef.FailureDamagePercent * 100 + 0.5)),
				Theme.Danger
			)
		end
	end

	-- Sequence progress slots
	local seqLabel = Instance.new("TextLabel")
	seqLabel.Position = UDim2.fromOffset(0, 48)
	seqLabel.Size = UDim2.new(1, 0, 0, 18)
	seqLabel.BackgroundTransparency = 1
	seqLabel.Font = Enum.Font.GothamBold
	seqLabel.Text = string.format("SEQUENCE PROGRESS (%d / %d)", #pzlView.SubmittedSteps, pzlView.TotalSteps)
	seqLabel.TextColor3 = Theme.TextMuted
	seqLabel.TextSize = 11
	seqLabel.TextXAlignment = Enum.TextXAlignment.Left
	seqLabel.ZIndex = 4
	seqLabel.Parent = body

	local slotRow = Instance.new("Frame")
	slotRow.Name = "SequenceSlots"
	slotRow.Position = UDim2.fromOffset(0, 70)
	slotRow.Size = UDim2.new(1, 0, 0, 48)
	slotRow.BackgroundTransparency = 1
	slotRow.ZIndex = 4
	slotRow.Parent = body

	local slotLayout = Instance.new("UIListLayout")
	slotLayout.FillDirection = Enum.FillDirection.Horizontal
	slotLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	slotLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	slotLayout.Padding = UDim.new(0, 10)
	slotLayout.Parent = slotRow

	local totalSteps = math.max(1, pzlView.TotalSteps)
	for stepIdx = 1, totalSteps do
		local submittedToken = pzlView.SubmittedSteps[stepIdx]
		local isCurrent = (stepIdx == pzlView.CurrentStepIndex)

		local slot = Instance.new("Frame")
		slot.Name = "Slot_" .. tostring(stepIdx)
		slot.Size = UDim2.fromOffset(132, 42)
		slot.BackgroundColor3 = if submittedToken ~= nil
			then Color3.fromRGB(22, 46, 36)
			elseif isCurrent then Color3.fromRGB(24, 34, 48)
			else Theme.CardDisabled
		slot.BorderSizePixel = 0
		slot.ZIndex = 5
		slot.Parent = slotRow
		UiModalState.AddCorner(slot, 6)
		UiModalState.AddStroke(
			slot,
			if submittedToken ~= nil then Theme.Success elseif isCurrent then accent else Theme.StrokeMuted,
			if isCurrent then 1.8 else 1.1
		)

		local slotText = Instance.new("TextLabel")
		slotText.Size = UDim2.fromScale(1, 1)
		slotText.BackgroundTransparency = 1
		slotText.Font = Enum.Font.GothamBold
		slotText.Text = if submittedToken ~= nil
			then string.format("%d. %s", stepIdx, submittedToken)
			elseif isCurrent then string.format("%d. [SELECT]", stepIdx)
			else string.format("%d. —", stepIdx)
		slotText.TextColor3 = if submittedToken ~= nil
			then Theme.Success
			elseif isCurrent then Theme.TextBone
			else Theme.TextDim
		slotText.TextSize = 12
		slotText.ZIndex = 6
		slotText.Parent = slot
	end

	-- Clickable token glyph buttons
	local promptLabel = Instance.new("TextLabel")
	promptLabel.Position = UDim2.fromOffset(0, 134)
	promptLabel.Size = UDim2.new(1, 0, 0, 18)
	promptLabel.BackgroundTransparency = 1
	promptLabel.Font = Enum.Font.GothamBold
	promptLabel.Text = "ACTIVATE GLYPH / MECHANISM:"
	promptLabel.TextColor3 = Theme.TextMuted
	promptLabel.TextSize = 11
	promptLabel.TextXAlignment = Enum.TextXAlignment.Left
	promptLabel.ZIndex = 4
	promptLabel.Parent = body

	local tokenRow = Instance.new("Frame")
	tokenRow.Name = "TokenButtons"
	tokenRow.Position = UDim2.fromOffset(0, 158)
	tokenRow.Size = UDim2.new(1, 0, 0, 96)
	tokenRow.BackgroundTransparency = 1
	tokenRow.ZIndex = 4
	tokenRow.Parent = body

	local tokenLayout = Instance.new("UIListLayout")
	tokenLayout.FillDirection = Enum.FillDirection.Horizontal
	tokenLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	tokenLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	tokenLayout.Padding = UDim.new(0, 12)
	tokenLayout.Parent = tokenRow

	for _, token in ipairs(pzlView.AvailableTokens) do
		local alreadyUsed = containsString(pzlView.SubmittedSteps, token)
		local btn, stroke = UiModalState.CreateActionButton(
			tokenRow,
			"Token_" .. token,
			token,
			UDim2.fromOffset(146, 56),
			if alreadyUsed then Theme.Success else accent
		)
		btn.TextSize = 15
		btn.ZIndex = 5
		if alreadyUsed then
			btn.BackgroundColor3 = Color3.fromRGB(22, 42, 34)
			btn.TextColor3 = Theme.Success
			stroke.Thickness = 1.6
		end

		local capturedToken = token
		btn.Activated:Connect(function()
			if _mapActionRemote ~= nil then
				_mapActionRemote:FireServer("PuzzleStep", { StepInput = capturedToken })
			end
		end)
	end

	if _footerStatus ~= nil then
		if _transientFeedbackText ~= "" then
			_footerStatus.Text = _transientFeedbackText
			_footerStatus.TextColor3 = _transientFeedbackColor
		else
			_footerStatus.Text = "Read the inscription clue above and strike the glyphs in sequence. Wrong inputs reset progress."
			_footerStatus.TextColor3 = Theme.TextMuted
		end
	end
end

local function renderRewardDraftView(offer: RewardOfferView): ()
	local body = _bodyFrame
	if body == nil then
		return
	end
	clearBody()

	local isRune = (offer.Kind == "Rune")
	local headerAccent = if isRune then Theme.Spirit else Theme.Aether
	if offer.PreferredElement ~= nil then
		headerAccent = ElementColors[offer.PreferredElement] or headerAccent
	end

	if _panelStroke ~= nil then
		_panelStroke.Color = headerAccent
	end
	if _tagLabel ~= nil then
		_tagLabel.Text = string.format("%s  ·  %s DRAFT", string.upper(offer.SourceLabel), string.upper(offer.Kind))
		_tagLabel.TextColor3 = headerAccent
	end
	if _titleLabel ~= nil then
		_titleLabel.Text = if isRune then "Choose a Rune Inscription" else "Choose a Scroll"
	end
	if _descLabel ~= nil then
		if isRune then
			_descLabel.Text = "Bind a new elemental Rune or temper an equipped Rune to the next Tier."
		elseif offer.SlotsFull then
			_descLabel.Text = string.format(
				"Scroll slots full (%d/%d). Select which slot to replace on any Scroll card below, or Skip.",
				#offer.EquippedScrollIds,
				offer.MaxScrollSlots
			)
		else
			_descLabel.Text = "Inscribe a new Scroll into an open slot to expand your combat kit."
		end
	end

	if _closeBtn ~= nil then
		_closeBtn.Visible = false
	end
	if _footerActionBtn ~= nil then
		_footerActionBtn.Visible = true
		_footerActionBtn.Text = "Skip Reward"
	end

	local cardsRow = Instance.new("Frame")
	cardsRow.Name = "RewardCards"
	cardsRow.Size = UDim2.new(1, 0, 1, 0)
	cardsRow.BackgroundTransparency = 1
	cardsRow.ZIndex = 4
	cardsRow.Parent = body

	local rowLayout = Instance.new("UIListLayout")
	rowLayout.FillDirection = Enum.FillDirection.Horizontal
	rowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	rowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rowLayout.Padding = UDim.new(0, 14)
	rowLayout.Parent = cardsRow

	local cardCount = math.max(1, #offer.Choices)
	local cardWidth = math.clamp(math.floor((740 - (cardCount - 1) * 14) / cardCount), 205, 250)

	for _, choice in ipairs(offer.Choices) do
		local rawDef = ContentRegistry:GetById(choice.ContentId)
		local name = if rawDef ~= nil then rawDef.Name else choice.ContentId
		local desc = if rawDef ~= nil then rawDef.Description else ""
		local element = if rawDef ~= nil and rawDef.Element ~= nil then rawDef.Element else "Neutral"
		local rarity = if rawDef ~= nil and rawDef.Rarity ~= nil then rawDef.Rarity else "Common"
		local elemColor = ElementColors[element] or Theme.Aether
		local rarityColor = RarityColors[rarity] or Theme.TextBone

		local card = Instance.new("Frame")
		card.Name = "Card_" .. choice.ContentId
		card.Size = UDim2.fromOffset(cardWidth, 272)
		card.BackgroundColor3 = Theme.CardBg
		card.BackgroundTransparency = 0.04
		card.BorderSizePixel = 0
		card.Active = true
		card.ZIndex = 5
		card.Parent = cardsRow
		UiModalState.AddCorner(card, 9)
		UiModalState.AddStroke(card, elemColor, 1.6)

		-- Top element accent stripe
		local stripe = Instance.new("Frame")
		stripe.Size = UDim2.new(1, 0, 0, 5)
		stripe.BackgroundColor3 = elemColor
		stripe.BorderSizePixel = 0
		stripe.ZIndex = 6
		stripe.Parent = card
		UiModalState.AddCorner(stripe, 4)

		-- Element + Rarity row
		local metaRow = Instance.new("Frame")
		metaRow.Position = UDim2.fromOffset(12, 12)
		metaRow.Size = UDim2.new(1, -24, 0, 20)
		metaRow.BackgroundTransparency = 1
		metaRow.ZIndex = 6
		metaRow.Parent = card

		local elemPill = Instance.new("TextLabel")
		elemPill.Size = UDim2.new(0.5, 0, 1, 0)
		elemPill.BackgroundTransparency = 1
		elemPill.Font = Enum.Font.GothamBold
		elemPill.Text = string.upper(element)
		elemPill.TextColor3 = elemColor
		elemPill.TextSize = 11
		elemPill.TextXAlignment = Enum.TextXAlignment.Left
		elemPill.ZIndex = 6
		elemPill.Parent = metaRow

		local rarityPill = Instance.new("TextLabel")
		rarityPill.AnchorPoint = Vector2.new(1, 0)
		rarityPill.Position = UDim2.fromScale(1, 0)
		rarityPill.Size = UDim2.new(0.5, 0, 1, 0)
		rarityPill.BackgroundTransparency = 1
		rarityPill.Font = Enum.Font.GothamBold
		rarityPill.Text = string.upper(rarity)
		rarityPill.TextColor3 = rarityColor
		rarityPill.TextSize = 11
		rarityPill.TextXAlignment = Enum.TextXAlignment.Right
		rarityPill.ZIndex = 6
		rarityPill.Parent = metaRow

		local nameLabel = Instance.new("TextLabel")
		nameLabel.Position = UDim2.fromOffset(12, 34)
		nameLabel.Size = UDim2.new(1, -24, 0, 26)
		nameLabel.BackgroundTransparency = 1
		nameLabel.Font = Enum.Font.GothamBlack
		nameLabel.Text = name
		nameLabel.TextColor3 = Theme.TextBone
		nameLabel.TextSize = 15
		nameLabel.TextTruncate = Enum.TextTruncate.AtEnd
		nameLabel.TextXAlignment = Enum.TextXAlignment.Left
		nameLabel.ZIndex = 6
		nameLabel.Parent = card

		local tierBadge = Instance.new("TextLabel")
		tierBadge.Position = UDim2.fromOffset(12, 62)
		tierBadge.Size = UDim2.new(1, -24, 0, 20)
		tierBadge.BackgroundColor3 = Color3.fromRGB(16, 20, 28)
		tierBadge.BorderSizePixel = 0
		tierBadge.Font = Enum.Font.GothamBold
		tierBadge.TextSize = 11
		tierBadge.ZIndex = 6
		tierBadge.Parent = card
		UiModalState.AddCorner(tierBadge, 4)

		local extraInfoText = ""
		if choice.Kind == "Rune" then
			if choice.IsUpgrade then
				tierBadge.Text = string.format("UPGRADE  ·  TIER %d -> TIER %d", choice.CurrentTier, choice.NextTier)
				tierBadge.TextColor3 = Theme.Gold
			else
				tierBadge.Text = string.format("NEW RUNE  ·  TIER 1 / %d", choice.MaxTier)
				tierBadge.TextColor3 = Theme.Aether
			end
		else
			local scrollDef: ContentTypes.ScrollDef? = if rawDef ~= nil and ContentRegistry:GetCategory(choice.ContentId) == "Scrolls"
				then (rawDef :: unknown) :: ContentTypes.ScrollDef
				else nil
			if scrollDef ~= nil then
				local classId = _localClassId
				local isOffClass = classId ~= nil
					and #scrollDef.ClassPool > 0
					and not containsString(scrollDef.ClassPool, classId)
				tierBadge.Text = string.format(
					"MANA %d  ·  CD %.1fs%s",
					math.floor(scrollDef.ManaCost + 0.5),
					scrollDef.Cooldown,
					if isOffClass then " (1.4x)" else ""
				)
				tierBadge.TextColor3 = if isOffClass then Theme.Ember else Theme.Aether
				if #scrollDef.ClassPool > 0 then
					local classNames: { string } = {}
					for _, cid in ipairs(scrollDef.ClassPool) do
						table.insert(classNames, lookupDisplayName(cid))
					end
					extraInfoText = "Pool: " .. table.concat(classNames, ", ")
				end
			else
				tierBadge.Text = "SCROLL  ·  TIER 1"
				tierBadge.TextColor3 = Theme.Aether
			end
		end

		local descLabel = Instance.new("TextLabel")
		descLabel.Position = UDim2.fromOffset(12, 88)
		descLabel.Size = UDim2.new(1, -24, 0, if offer.SlotsFull and choice.Kind == "Scroll" then 72 else 108)
		descLabel.BackgroundTransparency = 1
		descLabel.Font = Enum.Font.Gotham
		descLabel.Text = if extraInfoText ~= "" then (desc .. "\n\n" .. extraInfoText) else desc
		descLabel.TextColor3 = Theme.TextMuted
		descLabel.TextSize = 11
		descLabel.TextWrapped = true
		descLabel.TextXAlignment = Enum.TextXAlignment.Left
		descLabel.TextYAlignment = Enum.TextYAlignment.Top
		descLabel.ZIndex = 6
		descLabel.Parent = card

		local capturedOfferId = offer.OfferId
		local capturedChoiceId = choice.ContentId

		if choice.Kind == "Scroll" and offer.SlotsFull then
			-- Inline Slot 1 / Slot 2 replacement buttons
			for slotIdx = 1, math.max(1, offer.MaxScrollSlots) do
				local existingId = offer.EquippedScrollIds[slotIdx]
				local existingTier = if existingId ~= nil then (offer.EquippedScrollTiers[existingId] or 1) else 0
				local btnText = if existingId ~= nil
					then string.format("Replace [%d] %s T%d", slotIdx, lookupDisplayName(existingId), existingTier)
					else string.format("Equip Slot %d", slotIdx)
				local yOff = 186 + (slotIdx - 1) * 38
				local repBtn = UiModalState.CreateActionButton(
					card,
					"ReplaceSlot_" .. tostring(slotIdx),
					btnText,
					UDim2.new(1, -24, 0, 32),
					elemColor
				)
				repBtn.Position = UDim2.fromOffset(12, yOff)
				repBtn.TextSize = 11
				repBtn.TextTruncate = Enum.TextTruncate.AtEnd
				repBtn.ZIndex = 6

				local capturedSlot = slotIdx
				repBtn.Activated:Connect(function()
					if _mapActionRemote ~= nil then
						_mapActionRemote:FireServer("ClaimReward", {
							OfferId = capturedOfferId,
							ChoiceId = capturedChoiceId,
							ReplaceSlotIndex = capturedSlot,
						})
					end
				end)
			end
		else
			local claimText = if choice.Kind == "Rune" and choice.IsUpgrade
				then string.format("Temper to Tier %d", choice.NextTier)
				elseif choice.Kind == "Rune" then "Bind Rune"
				else "Learn Scroll"
			local claimBtn = UiModalState.CreateActionButton(
				card,
				"ClaimButton",
				claimText,
				UDim2.new(1, -24, 0, 36),
				elemColor
			)
			claimBtn.AnchorPoint = Vector2.new(0, 1)
			claimBtn.Position = UDim2.new(0, 12, 1, -12)
			claimBtn.ZIndex = 6
			claimBtn.Activated:Connect(function()
				if _mapActionRemote ~= nil then
					_mapActionRemote:FireServer("ClaimReward", {
						OfferId = capturedOfferId,
						ChoiceId = capturedChoiceId,
					})
				end
			end)
		end
	end

	if _footerStatus ~= nil then
		if _transientFeedbackText ~= "" then
			_footerStatus.Text = _transientFeedbackText
			_footerStatus.TextColor3 = _transientFeedbackColor
		else
			_footerStatus.Text = "Select one reward card to immediately empower your build, or Skip to continue."
			_footerStatus.TextColor3 = Theme.TextMuted
		end
	end
end

local function refreshActiveView(forceOpen: boolean): ()
	-- Priority 1: Pending Reward Draft (Rune / Scroll)
	if _pendingReward ~= nil then
		renderRewardDraftView(_pendingReward)
		setOpen(true)
		return
	end

	-- Priority 2: Active Event awaiting choice (close immediately if AmbushActive!)
	if _activeEvent ~= nil and _activeEvent.Status == "AwaitingChoice" then
		local key = "Event::" .. _activeEvent.NodeId .. "::" .. _activeEvent.EncounterId
		renderEventView(_activeEvent)
		if forceOpen or _dismissedKey ~= key then
			setOpen(true)
		end
		return
	end

	-- Priority 3: Active Puzzle awaiting steps
	if _activePuzzle ~= nil and _activePuzzle.Status == "Active" then
		local key = "Puzzle::" .. _activePuzzle.NodeId .. "::" .. _activePuzzle.EncounterId
		renderPuzzleView(_activePuzzle)
		if forceOpen or _dismissedKey ~= key then
			setOpen(true)
		end
		return
	end

	-- Otherwise nothing interactive is pending -> close cleanly.
	setOpen(false)
end

local function buildGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("EncounterUi")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "EncounterUi"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 30
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	local backdrop = UiModalState.CreateModalBackdrop(gui, "EncounterBackdrop", 30)
	_backdrop = backdrop

	local panel = Instance.new("Frame")
	panel.Name = "EncounterPanel"
	panel.AnchorPoint = Vector2.new(0.5, 0.5)
	panel.Position = UDim2.fromScale(0.5, 0.5)
	panel.Size = UDim2.fromOffset(800, 480)
	panel.BackgroundColor3 = Theme.PanelBg
	panel.BackgroundTransparency = 0.05
	panel.BorderSizePixel = 0
	panel.Active = true
	panel.ZIndex = 2
	panel.Parent = backdrop
	UiModalState.AddCorner(panel, 10)
	_panelStroke = UiModalState.AddStroke(panel, Theme.Aether, 1.6)

	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 102)
	header.BackgroundColor3 = Theme.PanelAlt
	header.BackgroundTransparency = 0.12
	header.BorderSizePixel = 0
	header.ZIndex = 3
	header.Parent = panel
	UiModalState.AddCorner(header, 10)

	local tagLabel = Instance.new("TextLabel")
	tagLabel.Name = "Tag"
	tagLabel.Position = UDim2.fromOffset(20, 10)
	tagLabel.Size = UDim2.new(1, -120, 0, 16)
	tagLabel.BackgroundTransparency = 1
	tagLabel.Font = Enum.Font.GothamBold
	tagLabel.Text = "ENCOUNTER"
	tagLabel.TextColor3 = Theme.Aether
	tagLabel.TextSize = 11
	tagLabel.TextXAlignment = Enum.TextXAlignment.Left
	tagLabel.ZIndex = 4
	tagLabel.Parent = header
	_tagLabel = tagLabel

	local titleLabel = Instance.new("TextLabel")
	titleLabel.Name = "Title"
	titleLabel.Position = UDim2.fromOffset(20, 28)
	titleLabel.Size = UDim2.new(1, -120, 0, 28)
	titleLabel.BackgroundTransparency = 1
	titleLabel.Font = Enum.Font.GothamBlack
	titleLabel.Text = "Encounter"
	titleLabel.TextColor3 = Theme.TextBone
	titleLabel.TextSize = 20
	titleLabel.TextXAlignment = Enum.TextXAlignment.Left
	titleLabel.ZIndex = 4
	titleLabel.Parent = header
	_titleLabel = titleLabel

	local descLabel = Instance.new("TextLabel")
	descLabel.Name = "Description"
	descLabel.Position = UDim2.fromOffset(20, 58)
	descLabel.Size = UDim2.new(1, -40, 0, 38)
	descLabel.BackgroundTransparency = 1
	descLabel.Font = Enum.Font.Gotham
	descLabel.Text = ""
	descLabel.TextColor3 = Theme.TextMuted
	descLabel.TextSize = 12
	descLabel.TextWrapped = true
	descLabel.TextXAlignment = Enum.TextXAlignment.Left
	descLabel.TextYAlignment = Enum.TextYAlignment.Top
	descLabel.ZIndex = 4
	descLabel.Parent = header
	_descLabel = descLabel

	local closeBtn = UiModalState.CreateActionButton(
		header,
		"CloseButton",
		"Hide",
		UDim2.fromOffset(72, 28),
		Theme.StrokeMuted
	)
	closeBtn.AnchorPoint = Vector2.new(1, 0)
	closeBtn.Position = UDim2.new(1, -16, 0, 14)
	closeBtn.ZIndex = 4
	closeBtn.Activated:Connect(function()
		if _activeEvent ~= nil then
			_dismissedKey = "Event::" .. _activeEvent.NodeId .. "::" .. _activeEvent.EncounterId
		elseif _activePuzzle ~= nil then
			_dismissedKey = "Puzzle::" .. _activePuzzle.NodeId .. "::" .. _activePuzzle.EncounterId
		end
		setOpen(false)
	end)
	_closeBtn = closeBtn

	local body = Instance.new("Frame")
	body.Name = "Body"
	body.Position = UDim2.fromOffset(20, 114)
	body.Size = UDim2.new(1, -40, 1, -172)
	body.BackgroundTransparency = 1
	body.ZIndex = 3
	body.Parent = panel
	_bodyFrame = body

	local footer = Instance.new("Frame")
	footer.Name = "Footer"
	footer.AnchorPoint = Vector2.new(0, 1)
	footer.Position = UDim2.new(0, 20, 1, -12)
	footer.Size = UDim2.new(1, -40, 0, 38)
	footer.BackgroundTransparency = 1
	footer.ZIndex = 3
	footer.Parent = panel

	local footerStatus = Instance.new("TextLabel")
	footerStatus.Name = "Status"
	footerStatus.Size = UDim2.new(1, -138, 1, 0)
	footerStatus.BackgroundTransparency = 1
	footerStatus.Font = Enum.Font.GothamMedium
	footerStatus.Text = ""
	footerStatus.TextColor3 = Theme.TextMuted
	footerStatus.TextSize = 12
	footerStatus.TextWrapped = true
	footerStatus.TextXAlignment = Enum.TextXAlignment.Left
	footerStatus.ZIndex = 4
	footerStatus.Parent = footer
	_footerStatus = footerStatus

	local skipBtn = UiModalState.CreateActionButton(
		footer,
		"SkipRewardButton",
		"Skip Reward",
		UDim2.fromOffset(124, 32),
		Theme.StrokeMuted
	)
	skipBtn.AnchorPoint = Vector2.new(1, 0.5)
	skipBtn.Position = UDim2.new(1, 0, 0.5, 0)
	skipBtn.Visible = false
	skipBtn.ZIndex = 4
	skipBtn.Activated:Connect(function()
		if _pendingReward ~= nil and _mapActionRemote ~= nil then
			_mapActionRemote:FireServer("SkipReward", { OfferId = _pendingReward.OfferId })
		end
	end)
	_footerActionBtn = skipBtn

	return gui
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }

	local rawHud = tbl["Hud"]
	if typeof(rawHud) == "table" then
		local cid = (rawHud :: { [string]: unknown })["ClassId"]
		if typeof(cid) == "string" then
			_localClassId = cid
		end
	end

	local rawState = tbl["State"]
	if typeof(rawState) ~= "table" then
		return
	end

	local s = rawState :: { [string]: unknown }
	if typeof(s["PendingShards"]) == "number" then
		_pendingShards = s["PendingShards"] :: number
	end

	-- Parse optional action feedback for puzzle steps / reward errors.
	_transientFeedbackText = ""
	_transientFeedbackColor = Theme.TextMuted

	local rawPuzzleStep = tbl["LastPuzzleStep"]
	if typeof(rawPuzzleStep) == "table" then
		local ps = rawPuzzleStep :: { [string]: unknown }
		if ps["Correct"] == true then
			_transientFeedbackText = string.format(
				"Glyph aligned: %s (%d/%d)",
				tostring(ps["StepInput"]),
				math.max(0, (if typeof(ps["CurrentStepIndex"]) == "number" then ps["CurrentStepIndex"] :: number else 1) - 1),
				if typeof(ps["TotalSteps"]) == "number" then ps["TotalSteps"] :: number else 1
			)
			_transientFeedbackColor = Theme.Success
		else
			_transientFeedbackText = string.format(
				"Incorrect glyph '%s' — sequence reset (%d attempts left).",
				tostring(ps["StepInput"]),
				if typeof(ps["RemainingAttempts"]) == "number" then ps["RemainingAttempts"] :: number else 0
			)
			_transientFeedbackColor = Theme.Danger
		end
	end

	local rawFeedback = tbl["Feedback"]
	if typeof(rawFeedback) == "table" then
		local fb = rawFeedback :: { [string]: unknown }
		if fb["Ok"] == false and typeof(fb["Error"]) == "string" then
			_transientFeedbackText = "Action failed: " .. (fb["Error"] :: string)
			_transientFeedbackColor = Theme.Danger
		end
	end

	local prevEventKey = if _activeEvent ~= nil then (_activeEvent.NodeId .. "::" .. _activeEvent.EncounterId) else nil
	local prevPuzzleKey = if _activePuzzle ~= nil then (_activePuzzle.NodeId .. "::" .. _activePuzzle.EncounterId) else nil

	_activeEvent, _activePuzzle = parseEncounter(tbl["Encounter"])
	_pendingReward = parseRewardOffer(tbl["PendingReward"])

	local nextEventKey = if _activeEvent ~= nil then (_activeEvent.NodeId .. "::" .. _activeEvent.EncounterId) else nil
	local nextPuzzleKey = if _activePuzzle ~= nil then (_activePuzzle.NodeId .. "::" .. _activePuzzle.EncounterId) else nil
	if nextEventKey ~= prevEventKey or nextPuzzleKey ~= prevPuzzleKey then
		_dismissedKey = nil
	end

	refreshActiveView(false)
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if eventType ~= "InteractPromptTriggered" then
		return
	end
	if typeof(rawPayload) ~= "table" then
		return
	end
	local p = rawPayload :: { [string]: unknown }
	local nodeType = p["NodeType"]
	if nodeType ~= "Event" and nodeType ~= "Puzzle" then
		return
	end
	_dismissedKey = nil
	refreshActiveView(true)
end

local EncounterUi = {}

function EncounterUi:IsOpen(): boolean
	return _isOpen
end

function EncounterUi:HasPendingReward(): boolean
	return _pendingReward ~= nil
end

function EncounterUi:Close(): ()
	setOpen(false)
end

function EncounterUi:Start(): ()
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
	_mapActionRemote = gameRemotes.MapAction
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_presConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
end

function EncounterUi:Stop(): ()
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

return EncounterUi
