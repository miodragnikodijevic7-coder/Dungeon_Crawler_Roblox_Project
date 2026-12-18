--!strict

-- Post-Boss Extraction Vote & Run Summary UI (`ExtractionUi.luau`).
-- Mode 1 (Phase == "Extraction"): Safe Extract (100% Shards kept) vs. Descend Deeper (1.75x multiplier risk)
--         with live party vote indicators wired to Remotes.ExtractionAction.
-- Mode 2 (Phase == "Victory" | "Defeat"): Run Summary overlay displaying Act reached, Nodes cleared,
--         Shards banked, unlocked content & PendingPackUnlocks, and Return to Lobby button (Studio-safe).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local UiModalState = require(script.Parent.UiModalState)

type PartyVoteMember = {
	UserId: number,
	Name: string,
	IsHost: boolean,
	Vote: string?,
}

type PendingPackUnlockView = {
	ContentId: string,
	PackId: string,
}

type EndSummaryView = {
	Outcome: "Victory" | "Defeat",
	ActIndex: number,
	NodesCleared: number,
	BankedShards: number,
	RewardMultiplier: number,
	HigherActExclusiveFlags: { string },
	UnlockedIds: { string },
	PendingPackUnlocks: { PendingPackUnlockView },
	TeleportedToLobby: boolean,
	TeleportError: string?,
	IsStudio: boolean,
	LobbyPlaceId: number,
}

local Theme = UiModalState.Theme

local _running = false
local _isOpen = false
local _gui: ScreenGui? = nil
local _backdrop: Frame? = nil
local _panelStroke: UIStroke? = nil
local _tagLabel: TextLabel? = nil
local _titleLabel: TextLabel? = nil
local _subtitleLabel: TextLabel? = nil
local _bodyFrame: Frame? = nil
local _footerStatus: TextLabel? = nil
local _hideBtn: TextButton? = nil

local _syncConn: RBXScriptConnection? = nil
local _presConn: RBXScriptConnection? = nil
local _extractionActionRemote: RemoteEvent? = nil

local _currentPhase = "MapSelect"
local _actIndex = 1
local _actId = "Act1_Forest"
local _pendingShards = 0
local _bankedShards = 0
local _rewardMultiplier = 1.0
local _encountersClearedInAct = 0
local _partyVotes: { PartyVoteMember } = {}
local _endSummary: EndSummaryView? = nil
local _dismissedExtractionAct: number? = nil
local _returnStatusMsg = ""
local _returnStatusColor: Color3 = Theme.TextMuted

local function lookupDisplayName(contentId: string?): string
	if contentId == nil or contentId == "" then
		return "Unknown"
	end
	local def = ContentRegistry:GetById(contentId)
	if def ~= nil and def.Name ~= "" then
		return def.Name
	end
	return contentId
end

local function parseEndSummary(raw: unknown): EndSummaryView?
	if typeof(raw) ~= "table" then
		return nil
	end
	local t = raw :: { [string]: unknown }
	local outcome = t["Outcome"]
	if outcome ~= "Victory" and outcome ~= "Defeat" then
		return nil
	end

	local flags: { string } = {}
	if typeof(t["HigherActExclusiveFlags"]) == "table" then
		for k, v in pairs(t["HigherActExclusiveFlags"] :: { [unknown]: unknown }) do
			if typeof(k) == "string" and v == true then
				table.insert(flags, k)
			end
		end
		table.sort(flags)
	end

	local unlocked: { string } = {}
	if typeof(t["UnlockedIds"]) == "table" then
		for _, v in ipairs(t["UnlockedIds"] :: { unknown }) do
			if typeof(v) == "string" then
				table.insert(unlocked, v)
			end
		end
	end

	local pendingUnlocks: { PendingPackUnlockView } = {}
	if typeof(t["PendingPackUnlocks"]) == "table" then
		for _, item in ipairs(t["PendingPackUnlocks"] :: { unknown }) do
			if typeof(item) == "table" then
				local it = item :: { [string]: unknown }
				if typeof(it["ContentId"]) == "string" then
					table.insert(pendingUnlocks, {
						ContentId = it["ContentId"] :: string,
						PackId = if typeof(it["PackId"]) == "string" then it["PackId"] :: string else "DLC",
					})
				end
			end
		end
	end

	return {
		Outcome = outcome :: ("Victory" | "Defeat"),
		ActIndex = if typeof(t["ActIndex"]) == "number" then t["ActIndex"] :: number else _actIndex,
		NodesCleared = if typeof(t["NodesCleared"]) == "number" then t["NodesCleared"] :: number else _encountersClearedInAct,
		BankedShards = if typeof(t["BankedShards"]) == "number" then t["BankedShards"] :: number else _bankedShards,
		RewardMultiplier = if typeof(t["RewardMultiplier"]) == "number" then t["RewardMultiplier"] :: number else _rewardMultiplier,
		HigherActExclusiveFlags = flags,
		UnlockedIds = unlocked,
		PendingPackUnlocks = pendingUnlocks,
		TeleportedToLobby = t["TeleportedToLobby"] == true,
		TeleportError = if typeof(t["TeleportError"]) == "string" then t["TeleportError"] :: string else nil,
		IsStudio = t["IsStudio"] == true or RunService:IsStudio(),
		LobbyPlaceId = if typeof(t["LobbyPlaceId"]) == "number" then t["LobbyPlaceId"] :: number else 0,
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
	UiModalState:SetModalOpen("Extraction", open)
end

local function clearBody(): ()
	if _bodyFrame == nil then
		return
	end
	for _, child in ipairs(_bodyFrame:GetChildren()) do
		child:Destroy()
	end
end

local function getLocalVote(): string?
	local localPlayer = Players.LocalPlayer
	if localPlayer == nil then
		return nil
	end
	for _, member in ipairs(_partyVotes) do
		if member.UserId == localPlayer.UserId then
			return member.Vote
		end
	end
	return nil
end

local function renderExtractionVote(): ()
	local body = _bodyFrame
	if body == nil then
		return
	end
	clearBody()

	local safeMult = CombatConstants.Extraction.Safe
	local descendMult = CombatConstants.Extraction.DescendMult
	local defeatKeepPct = math.floor(CombatConstants.Extraction.Act2DefeatKeep * 100 + 0.5)
	local projectedSafeShards = _bankedShards + math.floor(_pendingShards * _rewardMultiplier * safeMult + 0.5)
	local nextMultiplier = _rewardMultiplier * descendMult
	local localVote = getLocalVote()

	if _panelStroke ~= nil then
		_panelStroke.Color = Theme.Spirit
	end
	if _tagLabel ~= nil then
		_tagLabel.Text = string.format("EXTRACTION RIFT  ·  ACT %d CLEARED", _actIndex)
		_tagLabel.TextColor3 = Theme.Spirit
	end
	if _titleLabel ~= nil then
		_titleLabel.Text = "Extract or Descend Deeper?"
		_titleLabel.TextColor3 = Theme.TextBone
	end
	if _subtitleLabel ~= nil then
		_subtitleLabel.Text = string.format(
			"%s conquered  ·  Pending Shards: %d   |   Banked: %d   |   Current Risk Mult: %.2fx",
			lookupDisplayName(_actId),
			_pendingShards,
			_bankedShards,
			_rewardMultiplier
		)
	end
	if _hideBtn ~= nil then
		_hideBtn.Visible = true
	end

	-- Two decision cards side-by-side
	local cardsRow = Instance.new("Frame")
	cardsRow.Name = "ChoiceCards"
	cardsRow.Size = UDim2.new(1, 0, 0, 210)
	cardsRow.BackgroundTransparency = 1
	cardsRow.ZIndex = 4
	cardsRow.Parent = body

	local rowLayout = Instance.new("UIListLayout")
	rowLayout.FillDirection = Enum.FillDirection.Horizontal
	rowLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	rowLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	rowLayout.Padding = UDim.new(0, 18)
	rowLayout.Parent = cardsRow

	local function buildVoteCard(
		choiceKey: "SafeExtract" | "Descend",
		badgeText: string,
		titleText: string,
		accent: Color3,
		bullets: { string },
		ctaText: string
	): ()
		local isSelected = (localVote == choiceKey)
		local card = Instance.new("Frame")
		card.Name = "Card_" .. choiceKey
		card.Size = UDim2.fromOffset(358, 206)
		card.BackgroundColor3 = if isSelected then Color3.fromRGB(26, 36, 48) else Theme.CardBg
		card.BackgroundTransparency = 0.04
		card.BorderSizePixel = 0
		card.ZIndex = 5
		card.Parent = cardsRow
		UiModalState.AddCorner(card, 9)
		UiModalState.AddStroke(card, accent, if isSelected then 2.4 else 1.4)

		local topBar = Instance.new("Frame")
		topBar.Size = UDim2.new(1, 0, 0, 5)
		topBar.BackgroundColor3 = accent
		topBar.BorderSizePixel = 0
		topBar.ZIndex = 6
		topBar.Parent = card
		UiModalState.AddCorner(topBar, 4)

		local badge = Instance.new("TextLabel")
		badge.Position = UDim2.fromOffset(14, 12)
		badge.Size = UDim2.new(1, -28, 0, 16)
		badge.BackgroundTransparency = 1
		badge.Font = Enum.Font.GothamBold
		badge.Text = badgeText
		badge.TextColor3 = accent
		badge.TextSize = 11
		badge.TextXAlignment = Enum.TextXAlignment.Left
		badge.ZIndex = 6
		badge.Parent = card

		local title = Instance.new("TextLabel")
		title.Position = UDim2.fromOffset(14, 30)
		title.Size = UDim2.new(1, -28, 0, 26)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.GothamBlack
		title.Text = titleText
		title.TextColor3 = Theme.TextBone
		title.TextSize = 18
		title.TextXAlignment = Enum.TextXAlignment.Left
		title.ZIndex = 6
		title.Parent = card

		local details = Instance.new("TextLabel")
		details.Position = UDim2.fromOffset(14, 62)
		details.Size = UDim2.new(1, -28, 0, 86)
		details.BackgroundTransparency = 1
		details.Font = Enum.Font.Gotham
		details.Text = table.concat(bullets, "\n")
		details.TextColor3 = Theme.TextMuted
		details.TextSize = 12
		details.TextWrapped = true
		details.TextXAlignment = Enum.TextXAlignment.Left
		details.TextYAlignment = Enum.TextYAlignment.Top
		details.ZIndex = 6
		details.Parent = card

		local voteBtn = UiModalState.CreateActionButton(
			card,
			"Vote_" .. choiceKey,
			if isSelected then ("VOTED: " .. ctaText) else ctaText,
			UDim2.new(1, -28, 0, 38),
			accent
		)
		voteBtn.AnchorPoint = Vector2.new(0, 1)
		voteBtn.Position = UDim2.new(0, 14, 1, -14)
		voteBtn.TextSize = 13
		voteBtn.ZIndex = 6
		if isSelected then
			voteBtn.BackgroundColor3 = Color3.fromRGB(28, 44, 58)
		end
		voteBtn.Activated:Connect(function()
			if _extractionActionRemote ~= nil then
				_extractionActionRemote:FireServer(choiceKey)
			end
		end)
	end

	buildVoteCard(
		"SafeExtract",
		"100% SHARDS KEPT  ·  VICTORY",
		"Safe Extract",
		Theme.Success,
		{
			string.format("• Bank %d total Aether Shards safely.", projectedSafeShards),
			"• Keep all run unlocks & PendingPackUnlocks.",
			"• Conclude the Vigil cleanly and return to Lobby.",
		},
		"Vote Safe Extract"
	)

	buildVoteCard(
		"Descend",
		string.format("%.2fx RISK MULTIPLIER  ·  ACT %d", nextMultiplier, _actIndex + 1),
		"Descend Deeper",
		Theme.Spirit,
		{
			string.format("• Escalate Reward Multiplier to %.2fx (%.2fx boost).", nextMultiplier, descendMult),
			"• Unlock Higher-Act Exclusive flags & deeper encounters.",
			string.format("• Risk: Act 2+ defeat keeps %d%% shards (loses multiplier).", defeatKeepPct),
		},
		"Vote Descend Deeper"
	)

	-- Live Party Votes Strip
	local voteHeader = Instance.new("TextLabel")
	voteHeader.Position = UDim2.fromOffset(0, 224)
	voteHeader.Size = UDim2.new(1, 0, 0, 18)
	voteHeader.BackgroundTransparency = 1
	voteHeader.Font = Enum.Font.GothamBold
	voteHeader.Text = "PARTY EXTRACTION VOTES  (MAJORITY WINS · HOST BREAKS TIES)"
	voteHeader.TextColor3 = Theme.TextMuted
	voteHeader.TextSize = 11
	voteHeader.TextXAlignment = Enum.TextXAlignment.Left
	voteHeader.ZIndex = 4
	voteHeader.Parent = body

	local voteStrip = Instance.new("Frame")
	voteStrip.Name = "VoteStrip"
	voteStrip.Position = UDim2.fromOffset(0, 246)
	voteStrip.Size = UDim2.new(1, 0, 0, 52)
	voteStrip.BackgroundTransparency = 1
	voteStrip.ZIndex = 4
	voteStrip.Parent = body

	local voteLayout = Instance.new("UIListLayout")
	voteLayout.FillDirection = Enum.FillDirection.Horizontal
	voteLayout.Padding = UDim.new(0, 10)
	voteLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	voteLayout.Parent = voteStrip

	for _, member in ipairs(_partyVotes) do
		local voteColor = if member.Vote == "SafeExtract"
			then Theme.Success
			elseif member.Vote == "Descend" then Theme.Spirit
			else Theme.StrokeMuted
		local voteText = if member.Vote == "SafeExtract"
			then "SAFE EXTRACT"
			elseif member.Vote == "Descend" then "DESCEND"
			else "WAITING..."

		local chip = Instance.new("Frame")
		chip.Name = "Voter_" .. tostring(member.UserId)
		chip.Size = UDim2.fromOffset(176, 46)
		chip.BackgroundColor3 = Theme.CardBg
		chip.BackgroundTransparency = 0.08
		chip.BorderSizePixel = 0
		chip.ZIndex = 5
		chip.Parent = voteStrip
		UiModalState.AddCorner(chip, 6)
		UiModalState.AddStroke(chip, voteColor, 1.3)

		local nameLbl = Instance.new("TextLabel")
		nameLbl.Position = UDim2.fromOffset(10, 5)
		nameLbl.Size = UDim2.new(1, -20, 0, 16)
		nameLbl.BackgroundTransparency = 1
		nameLbl.Font = Enum.Font.GothamBold
		nameLbl.Text = if member.IsHost then (member.Name .. " [HOST]") else member.Name
		nameLbl.TextColor3 = Theme.TextBone
		nameLbl.TextSize = 11
		nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
		nameLbl.TextXAlignment = Enum.TextXAlignment.Left
		nameLbl.ZIndex = 6
		nameLbl.Parent = chip

		local stateLbl = Instance.new("TextLabel")
		stateLbl.Position = UDim2.fromOffset(10, 23)
		stateLbl.Size = UDim2.new(1, -20, 0, 16)
		stateLbl.BackgroundTransparency = 1
		stateLbl.Font = Enum.Font.GothamBold
		stateLbl.Text = voteText
		stateLbl.TextColor3 = if member.Vote ~= nil then voteColor else Theme.TextDim
		stateLbl.TextSize = 11
		stateLbl.TextXAlignment = Enum.TextXAlignment.Left
		stateLbl.ZIndex = 6
		stateLbl.Parent = chip
	end

	if _footerStatus ~= nil then
		if localVote ~= nil then
			_footerStatus.Text = string.format("Your vote (%s) is locked in. Waiting for remaining party members...", localVote)
			_footerStatus.TextColor3 = Theme.Aether
		else
			_footerStatus.Text = "Cast your vote to decide whether the party extracts safely or descends to the next Act."
			_footerStatus.TextColor3 = Theme.TextMuted
		end
	end
end

local function createStatTile(parent: Instance, labelText: string, valueText: string, accent: Color3): ()
	local tile = Instance.new("Frame")
	tile.Size = UDim2.fromOffset(172, 68)
	tile.BackgroundColor3 = Theme.CardBg
	tile.BackgroundTransparency = 0.06
	tile.BorderSizePixel = 0
	tile.ZIndex = 5
	tile.Parent = parent
	UiModalState.AddCorner(tile, 7)
	UiModalState.AddStroke(tile, accent, 1.3)

	local lbl = Instance.new("TextLabel")
	lbl.Position = UDim2.fromOffset(10, 8)
	lbl.Size = UDim2.new(1, -20, 0, 16)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamBold
	lbl.Text = labelText
	lbl.TextColor3 = Theme.TextMuted
	lbl.TextSize = 10
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.ZIndex = 6
	lbl.Parent = tile

	local val = Instance.new("TextLabel")
	val.Position = UDim2.fromOffset(10, 28)
	val.Size = UDim2.new(1, -20, 0, 28)
	val.BackgroundTransparency = 1
	val.Font = Enum.Font.GothamBlack
	val.Text = valueText
	val.TextColor3 = accent
	val.TextSize = 20
	val.TextXAlignment = Enum.TextXAlignment.Left
	val.ZIndex = 6
	val.Parent = tile
end

local function renderRunSummary(): ()
	local body = _bodyFrame
	if body == nil then
		return
	end
	clearBody()

	local summary: EndSummaryView = _endSummary
		or {
			Outcome = if _currentPhase == "Victory" then "Victory" else "Defeat",
			ActIndex = _actIndex,
			NodesCleared = _encountersClearedInAct,
			BankedShards = _bankedShards,
			RewardMultiplier = _rewardMultiplier,
			HigherActExclusiveFlags = {},
			UnlockedIds = {},
			PendingPackUnlocks = {},
			TeleportedToLobby = false,
			TeleportError = nil,
			IsStudio = RunService:IsStudio(),
			LobbyPlaceId = 0,
		}

	local isVictory = (summary.Outcome == "Victory")
	local accent = if isVictory then Theme.Gold else Theme.Danger

	if _panelStroke ~= nil then
		_panelStroke.Color = accent
	end
	if _tagLabel ~= nil then
		_tagLabel.Text = if isVictory then "VIGIL CONCLUDED  ·  EXTRACTION COMPLETE" else "VIGIL FALLEN  ·  RUN TERMINATED"
		_tagLabel.TextColor3 = accent
	end
	if _titleLabel ~= nil then
		_titleLabel.Text = if isVictory then "VICTORY" else "DEFEAT"
		_titleLabel.TextColor3 = accent
	end
	if _subtitleLabel ~= nil then
		_subtitleLabel.Text = if isVictory
			then "Your Aether Shards and discoveries have been committed to your profile."
			else "The expedition fell in the gloom. Retained shards and unlocks have been archived."
	end
	if _hideBtn ~= nil then
		_hideBtn.Visible = false
	end

	-- Metrics row
	local statsRow = Instance.new("Frame")
	statsRow.Name = "SummaryStats"
	statsRow.Size = UDim2.new(1, 0, 0, 72)
	statsRow.BackgroundTransparency = 1
	statsRow.ZIndex = 4
	statsRow.Parent = body

	local statsLayout = Instance.new("UIListLayout")
	statsLayout.FillDirection = Enum.FillDirection.Horizontal
	statsLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	statsLayout.Padding = UDim.new(0, 12)
	statsLayout.Parent = statsRow

	createStatTile(statsRow, "ACT REACHED", "ACT " .. tostring(summary.ActIndex), Theme.Aether)
	createStatTile(statsRow, "NODES CLEARED", tostring(summary.NodesCleared), Theme.TextBone)
	createStatTile(statsRow, "SHARDS BANKED", "+" .. tostring(summary.BankedShards), Theme.Gold)
	createStatTile(statsRow, "RISK MULTIPLIER", string.format("%.2fx", summary.RewardMultiplier), Theme.Spirit)

	-- Unlocks & PendingPackUnlocks panel
	local unlockBox = Instance.new("Frame")
	unlockBox.Name = "UnlocksPanel"
	unlockBox.Position = UDim2.fromOffset(0, 86)
	unlockBox.Size = UDim2.new(1, 0, 0, 148)
	unlockBox.BackgroundColor3 = Theme.PanelAlt
	unlockBox.BackgroundTransparency = 0.12
	unlockBox.BorderSizePixel = 0
	unlockBox.ZIndex = 4
	unlockBox.Parent = body
	UiModalState.AddCorner(unlockBox, 8)
	UiModalState.AddStroke(unlockBox, Theme.StrokeMuted, 1.1)

	local unlockTitle = Instance.new("TextLabel")
	unlockTitle.Position = UDim2.fromOffset(14, 10)
	unlockTitle.Size = UDim2.new(1, -28, 0, 18)
	unlockTitle.BackgroundTransparency = 1
	unlockTitle.Font = Enum.Font.GothamBold
	unlockTitle.Text = "UNLOCKS, HIGHER-ACT FLAGS & PENDING PACK UNLOCKS"
	unlockTitle.TextColor3 = Theme.TextMuted
	unlockTitle.TextSize = 11
	unlockTitle.TextXAlignment = Enum.TextXAlignment.Left
	unlockTitle.ZIndex = 5
	unlockTitle.Parent = unlockBox

	local lines: { string } = {}
	if #summary.UnlockedIds > 0 then
		local names: { string } = {}
		for _, id in ipairs(summary.UnlockedIds) do
			table.insert(names, lookupDisplayName(id))
		end
		table.insert(lines, "Unlocked Permanently: " .. table.concat(names, ", "))
	end
	if #summary.PendingPackUnlocks > 0 then
		local pendingNames: { string } = {}
		for _, item in ipairs(summary.PendingPackUnlocks) do
			table.insert(pendingNames, string.format("%s [%s]", lookupDisplayName(item.ContentId), item.PackId))
		end
		table.insert(
			lines,
			"Pending Pack Unlocks (auto-claimed upon owning pack): " .. table.concat(pendingNames, ", ")
		)
	end
	if #summary.HigherActExclusiveFlags > 0 then
		table.insert(lines, "Higher-Act Milestones: " .. table.concat(summary.HigherActExclusiveFlags, ", "))
	end
	if #lines == 0 then
		table.insert(lines, "No new pack or milestone unlocks recorded on this run.")
	end

	local unlockBody = Instance.new("TextLabel")
	unlockBody.Position = UDim2.fromOffset(14, 34)
	unlockBody.Size = UDim2.new(1, -28, 1, -44)
	unlockBody.BackgroundTransparency = 1
	unlockBody.Font = Enum.Font.GothamMedium
	unlockBody.Text = table.concat(lines, "\n\n")
	unlockBody.TextColor3 = Theme.TextBone
	unlockBody.TextSize = 12
	unlockBody.TextWrapped = true
	unlockBody.TextXAlignment = Enum.TextXAlignment.Left
	unlockBody.TextYAlignment = Enum.TextYAlignment.Top
	unlockBody.ZIndex = 5
	unlockBody.Parent = unlockBox

	-- Return to Lobby CTA
	local returnBtn = UiModalState.CreateActionButton(
		body,
		"ReturnToLobbyButton",
		"Return to Lobby",
		UDim2.fromOffset(240, 44),
		accent
	)
	returnBtn.AnchorPoint = Vector2.new(0.5, 1)
	returnBtn.Position = UDim2.new(0.5, 0, 1, -6)
	returnBtn.TextSize = 15
	returnBtn.ZIndex = 5
	returnBtn.Activated:Connect(function()
		if _extractionActionRemote ~= nil then
			_extractionActionRemote:FireServer("ReturnToLobby")
		elseif RunService:IsStudio() then
			_returnStatusMsg = "Studio mode: Return to Lobby simulated (TeleportService disabled locally)."
			_returnStatusColor = Theme.Gold
			if _footerStatus ~= nil then
				_footerStatus.Text = _returnStatusMsg
				_footerStatus.TextColor3 = _returnStatusColor
			end
		end
	end)

	if _footerStatus ~= nil then
		if _returnStatusMsg ~= "" then
			_footerStatus.Text = _returnStatusMsg
			_footerStatus.TextColor3 = _returnStatusColor
		elseif summary.IsStudio or summary.LobbyPlaceId <= 0 then
			_footerStatus.Text = "Studio / local environment: TeleportService is mocked — click Return to Lobby to verify handoff."
			_footerStatus.TextColor3 = Theme.Gold
		else
			_footerStatus.Text = "Profile saved and session released. Click Return to Lobby to travel back."
			_footerStatus.TextColor3 = Theme.TextMuted
		end
	end
end

local function refreshView(forceOpen: boolean): ()
	if _currentPhase == "Extraction" then
		renderExtractionVote()
		if forceOpen or _dismissedExtractionAct ~= _actIndex then
			setOpen(true)
		end
		return
	end

	if _currentPhase == "Victory" or _currentPhase == "Defeat" then
		renderRunSummary()
		setOpen(true)
		return
	end

	setOpen(false)
end

local function buildGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("ExtractionUi")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "ExtractionUi"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 35
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	local backdrop = UiModalState.CreateModalBackdrop(gui, "ExtractionBackdrop", 35)
	_backdrop = backdrop

	local panel = Instance.new("Frame")
	panel.Name = "ExtractionPanel"
	panel.AnchorPoint = Vector2.new(0.5, 0.5)
	panel.Position = UDim2.fromScale(0.5, 0.5)
	panel.Size = UDim2.fromOffset(790, 486)
	panel.BackgroundColor3 = Theme.PanelBg
	panel.BackgroundTransparency = 0.04
	panel.BorderSizePixel = 0
	panel.Active = true
	panel.ZIndex = 2
	panel.Parent = backdrop
	UiModalState.AddCorner(panel, 10)
	_panelStroke = UiModalState.AddStroke(panel, Theme.Spirit, 1.8)

	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 92)
	header.BackgroundColor3 = Theme.PanelAlt
	header.BackgroundTransparency = 0.12
	header.BorderSizePixel = 0
	header.ZIndex = 3
	header.Parent = panel
	UiModalState.AddCorner(header, 10)

	local tag = Instance.new("TextLabel")
	tag.Position = UDim2.fromOffset(22, 12)
	tag.Size = UDim2.new(1, -120, 0, 16)
	tag.BackgroundTransparency = 1
	tag.Font = Enum.Font.GothamBold
	tag.Text = "EXTRACTION"
	tag.TextColor3 = Theme.Spirit
	tag.TextSize = 11
	tag.TextXAlignment = Enum.TextXAlignment.Left
	tag.ZIndex = 4
	tag.Parent = header
	_tagLabel = tag

	local title = Instance.new("TextLabel")
	title.Position = UDim2.fromOffset(22, 30)
	title.Size = UDim2.new(1, -120, 0, 30)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamBlack
	title.Text = "Extraction Decision"
	title.TextColor3 = Theme.TextBone
	title.TextSize = 22
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.ZIndex = 4
	title.Parent = header
	_titleLabel = title

	local sub = Instance.new("TextLabel")
	sub.Position = UDim2.fromOffset(22, 64)
	sub.Size = UDim2.new(1, -44, 0, 20)
	sub.BackgroundTransparency = 1
	sub.Font = Enum.Font.GothamMedium
	sub.Text = ""
	sub.TextColor3 = Theme.TextMuted
	sub.TextSize = 12
	sub.TextXAlignment = Enum.TextXAlignment.Left
	sub.ZIndex = 4
	sub.Parent = header
	_subtitleLabel = sub

	local hideBtn = UiModalState.CreateActionButton(
		header,
		"HideButton",
		"Hide",
		UDim2.fromOffset(72, 28),
		Theme.StrokeMuted
	)
	hideBtn.AnchorPoint = Vector2.new(1, 0)
	hideBtn.Position = UDim2.new(1, -16, 0, 14)
	hideBtn.ZIndex = 4
	hideBtn.Activated:Connect(function()
		_dismissedExtractionAct = _actIndex
		setOpen(false)
	end)
	_hideBtn = hideBtn

	local body = Instance.new("Frame")
	body.Name = "Body"
	body.Position = UDim2.fromOffset(22, 106)
	body.Size = UDim2.new(1, -44, 1, -158)
	body.BackgroundTransparency = 1
	body.ZIndex = 3
	body.Parent = panel
	_bodyFrame = body

	local footerStatus = Instance.new("TextLabel")
	footerStatus.Name = "FooterStatus"
	footerStatus.AnchorPoint = Vector2.new(0, 1)
	footerStatus.Position = UDim2.new(0, 22, 1, -14)
	footerStatus.Size = UDim2.new(1, -44, 0, 28)
	footerStatus.BackgroundTransparency = 1
	footerStatus.Font = Enum.Font.GothamMedium
	footerStatus.Text = ""
	footerStatus.TextColor3 = Theme.TextMuted
	footerStatus.TextSize = 12
	footerStatus.TextXAlignment = Enum.TextXAlignment.Left
	footerStatus.TextTruncate = Enum.TextTruncate.AtEnd
	footerStatus.ZIndex = 4
	footerStatus.Parent = panel
	_footerStatus = footerStatus

	return gui
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local rawState = tbl["State"]
	if typeof(rawState) ~= "table" then
		return
	end

	local s = rawState :: { [string]: unknown }
	local prevPhase = _currentPhase
	if typeof(s["Phase"]) == "string" then
		_currentPhase = s["Phase"] :: string
	end
	if typeof(s["ActIndex"]) == "number" then
		_actIndex = s["ActIndex"] :: number
	end
	if typeof(s["CurrentActId"]) == "string" then
		_actId = s["CurrentActId"] :: string
	end
	if typeof(s["PendingShards"]) == "number" then
		_pendingShards = s["PendingShards"] :: number
	end
	if typeof(s["BankedShards"]) == "number" then
		_bankedShards = s["BankedShards"] :: number
	end
	if typeof(s["RewardMultiplier"]) == "number" then
		_rewardMultiplier = s["RewardMultiplier"] :: number
	end
	if typeof(s["EncountersClearedInAct"]) == "number" then
		_encountersClearedInAct = s["EncountersClearedInAct"] :: number
	end

	-- Hydrate party votes from enriched Party array (with fallback to State.ExtractionVotes).
	table.clear(_partyVotes)
	local votesMap: { [string]: string } = {}
	if typeof(s["ExtractionVotes"]) == "table" then
		for k, v in pairs(s["ExtractionVotes"] :: { [unknown]: unknown }) do
			if typeof(k) == "string" and typeof(v) == "string" then
				votesMap[k] = v
			end
		end
	end

	if typeof(tbl["Party"]) == "table" then
		for _, entry in ipairs(tbl["Party"] :: { unknown }) do
			if typeof(entry) == "table" then
				local mt = entry :: { [string]: unknown }
				local uid = mt["UserId"]
				if typeof(uid) == "number" then
					local vote = if typeof(mt["ExtractionVote"]) == "string"
						then mt["ExtractionVote"] :: string
						else votesMap[tostring(uid)]
					table.insert(_partyVotes, {
						UserId = uid,
						Name = if typeof(mt["Name"]) == "string" then mt["Name"] :: string else ("User " .. tostring(uid)),
						IsHost = mt["IsHost"] == true,
						Vote = vote,
					})
				end
			end
		end
	elseif typeof(s["ParticipantUserIds"]) == "table" then
		for _, uid in ipairs(s["ParticipantUserIds"] :: { unknown }) do
			if typeof(uid) == "number" then
				table.insert(_partyVotes, {
					UserId = uid,
					Name = "User " .. tostring(uid),
					IsHost = false,
					Vote = votesMap[tostring(uid)],
				})
			end
		end
	end

	if tbl["EndSummary"] ~= nil then
		_endSummary = parseEndSummary(tbl["EndSummary"])
	end

	local rawReturnStatus = tbl["ReturnToLobbyStatus"]
	if typeof(rawReturnStatus) == "table" then
		local rs = rawReturnStatus :: { [string]: unknown }
		if typeof(rs["Message"]) == "string" then
			_returnStatusMsg = rs["Message"] :: string
			_returnStatusColor = if rs["Simulated"] == true then Theme.Gold else Theme.Success
		end
	end

	if prevPhase ~= _currentPhase and _currentPhase == "Extraction" then
		_dismissedExtractionAct = nil
	end

	refreshView(false)
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if eventType == "ExitPortalTriggered" then
		local phase = _currentPhase
		if typeof(rawPayload) == "table" then
			local p = (rawPayload :: { [string]: unknown })["Phase"]
			if typeof(p) == "string" then
				phase = p
			end
		end
		if phase == "Extraction" then
			_dismissedExtractionAct = nil
			refreshView(true)
		end
	elseif eventType == "ExtractionPrompted" then
		_dismissedExtractionAct = nil
		refreshView(true)
	end
end

local ExtractionUi = {}

function ExtractionUi:IsOpen(): boolean
	return _isOpen
end

function ExtractionUi:Close(): ()
	if _currentPhase == "Victory" or _currentPhase == "Defeat" then
		return
	end
	setOpen(false)
end

function ExtractionUi:Start(): ()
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
	_extractionActionRemote = gameRemotes.ExtractionAction
	_syncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
	_presConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
end

function ExtractionUi:Stop(): ()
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

return ExtractionUi
