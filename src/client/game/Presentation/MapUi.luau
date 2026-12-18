--!strict

-- Clickable Branching Act DAG Map UI (`MapUi.luau`).
-- Renders Depth columns left-to-right and Lane rows top-to-bottom with rotated edge connectors,
-- node type tags (CMB, ELT, EVT, PZL, CMP, BSS), reward hints, current/visited states, and
-- pulsing clickable next nodes. Opens automatically on MapSelect (after pending reward drafts)
-- or ExitPortalTriggered; toggleable anytime via M (read-only peek during combat).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local UiModalState = require(script.Parent.UiModalState)

type MapNodeView = {
	NodeId: string,
	ActIndex: number,
	Depth: number,
	Lane: number,
	PlaceType: string,
	NextNodeIds: { string },
	EncounterId: string?,
	RewardHint: string?,
	OffersRune: boolean,
	Visited: boolean,
	Cleared: boolean,
}

type ActMapView = {
	ActId: string,
	ActIndex: number,
	StartNodeId: string,
	BossNodeId: string,
	CurrentNodeId: string?,
	Nodes: { [string]: MapNodeView },
}

type PulsingNodeRef = {
	Stroke: UIStroke,
	Button: TextButton,
	BaseColor: Color3,
}

local Theme = UiModalState.Theme

local SHORT_CODES: { [string]: string } = {
	Start = "STR",
	Combat = "CMB",
	Elite = "ELT",
	Event = "EVT",
	Puzzle = "PZL",
	Campfire = "CMP",
	Boss = "BSS",
}
table.freeze(SHORT_CODES)

local PLACE_ACCENTS: { [string]: Color3 } = {
	Start = Color3.fromRGB(130, 198, 224),
	Combat = Color3.fromRGB(186, 194, 210),
	Elite = Color3.fromRGB(244, 186, 78),
	Event = Color3.fromRGB(112, 206, 245),
	Puzzle = Color3.fromRGB(182, 134, 248),
	Campfire = Color3.fromRGB(245, 138, 68),
	Boss = Color3.fromRGB(238, 86, 98),
}
table.freeze(PLACE_ACCENTS)

local COL_WIDTH = 132
local NODE_WIDTH = 92
local NODE_HEIGHT = 64
local CANVAS_HEIGHT = 360
local CANVAS_PAD_X = 64

local _running = false
local _isOpen = false
local _gui: ScreenGui? = nil
local _backdrop: Frame? = nil
local _titleLabel: TextLabel? = nil
local _metaLabel: TextLabel? = nil
local _modeBadge: TextLabel? = nil
local _statusLabel: TextLabel? = nil
local _scrollFrame: ScrollingFrame? = nil
local _canvas: Frame? = nil

local _syncConn: RBXScriptConnection? = nil
local _presConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil
local _mapActionRemote: RemoteEvent? = nil

local _currentMap: ActMapView? = nil
local _currentPhase = "MapSelect"
local _currentActIndex = 1
local _currentActId = "Act1_Forest"
local _pendingShards = 0
local _bankedShards = 0
local _rewardMultiplier = 1.0
local _availableNextSet: { [string]: boolean } = {}
local _hasPendingReward = false
local _hadPendingReward = false
local _lastAutoOpenedKey: string? = nil

local _pulsingRefs: { PulsingNodeRef } = {}
local _pulseClock = 0

local function parseMapNode(raw: unknown): MapNodeView?
	if typeof(raw) ~= "table" then
		return nil
	end
	local t = raw :: { [string]: unknown }
	local nodeId = t["NodeId"]
	if typeof(nodeId) ~= "string" or nodeId == "" then
		return nil
	end
	local nextIds: { string } = {}
	local rawNext = t["NextNodeIds"]
	if typeof(rawNext) == "table" then
		for _, v in ipairs(rawNext :: { unknown }) do
			if typeof(v) == "string" then
				table.insert(nextIds, v)
			end
		end
	end

	return {
		NodeId = nodeId,
		ActIndex = if typeof(t["ActIndex"]) == "number" then t["ActIndex"] :: number else 1,
		Depth = if typeof(t["Depth"]) == "number" then t["Depth"] :: number else 0,
		Lane = if typeof(t["Lane"]) == "number" then t["Lane"] :: number else 1,
		PlaceType = if typeof(t["PlaceType"]) == "string" then t["PlaceType"] :: string else "Combat",
		NextNodeIds = nextIds,
		EncounterId = if typeof(t["EncounterId"]) == "string" then t["EncounterId"] :: string else nil,
		RewardHint = if typeof(t["RewardHint"]) == "string" then t["RewardHint"] :: string else nil,
		OffersRune = t["OffersRune"] == true,
		Visited = t["Visited"] == true,
		Cleared = t["Cleared"] == true,
	}
end

local function parseActMap(raw: unknown): ActMapView?
	if typeof(raw) ~= "table" then
		return nil
	end
	local t = raw :: { [string]: unknown }
	local rawNodes = t["Nodes"]
	if typeof(rawNodes) ~= "table" then
		return nil
	end

	local nodes: { [string]: MapNodeView } = {}
	for _, rawNode in pairs(rawNodes :: { [unknown]: unknown }) do
		local parsed = parseMapNode(rawNode)
		if parsed ~= nil then
			nodes[parsed.NodeId] = parsed
		end
	end

	return {
		ActId = if typeof(t["ActId"]) == "string" then t["ActId"] :: string else "Act1_Forest",
		ActIndex = if typeof(t["ActIndex"]) == "number" then t["ActIndex"] :: number else 1,
		StartNodeId = if typeof(t["StartNodeId"]) == "string" then t["StartNodeId"] :: string else "",
		BossNodeId = if typeof(t["BossNodeId"]) == "string" then t["BossNodeId"] :: string else "",
		CurrentNodeId = if typeof(t["CurrentNodeId"]) == "string" then t["CurrentNodeId"] :: string else nil,
		Nodes = nodes,
	}
end

local function lookupActDisplayName(actId: string): string
	local def = ContentRegistry:GetById(actId)
	if def ~= nil and def.Name ~= "" then
		return def.Name
	end
	return actId
end

local function formatRewardHint(node: MapNodeView, isStart: boolean): string
	if isStart then
		return "START"
	end
	local hint = node.RewardHint
	if hint == "EliteRune" then
		return "ELITE + RUNE"
	elseif hint == "RuneShrine" then
		return "RUNE SHRINE"
	elseif hint == "PuzzleRune" then
		return "PUZZLE RUNE"
	elseif hint == "Rune" or node.OffersRune then
		return "RUNE DRAFT"
	elseif hint == "Campfire" then
		return "REST / BURN"
	elseif hint == "Boss" then
		return "ACT BOSS"
	elseif hint == "Shards" then
		return "SHARDS"
	elseif hint == "Elite" then
		return "ELITE SPOILS"
	elseif hint ~= nil and hint ~= "" then
		return string.upper(hint)
	end
	return string.upper(node.PlaceType)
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
	UiModalState:SetModalOpen("Map", open)
end

local function setStatusText(text: string, color: Color3?): ()
	if _statusLabel ~= nil then
		_statusLabel.Text = text
		_statusLabel.TextColor3 = color or Theme.TextMuted
	end
end

local function rebuildDagCanvas(): ()
	local canvas = _canvas
	local scrollFrame = _scrollFrame
	if canvas == nil or scrollFrame == nil then
		return
	end

	for _, child in ipairs(canvas:GetChildren()) do
		child:Destroy()
	end
	table.clear(_pulsingRefs)

	local actMap = _currentMap
	local canSelect = (_currentPhase == "MapSelect")

	if _titleLabel ~= nil then
		local actName = lookupActDisplayName(_currentActId)
		_titleLabel.Text = string.format("ACT %d  ·  %s", _currentActIndex, string.upper(actName))
	end
	if _metaLabel ~= nil then
		_metaLabel.Text = string.format(
			"Pending Shards: %d   |   Banked: %d   |   Risk Mult: %.2fx",
			_pendingShards,
			_bankedShards,
			_rewardMultiplier
		)
	end
	if _modeBadge ~= nil then
		if canSelect then
			_modeBadge.Text = "SELECT NEXT ROOM"
			_modeBadge.TextColor3 = Theme.Aether
			_modeBadge.BackgroundColor3 = Color3.fromRGB(22, 42, 54)
		else
			_modeBadge.Text = string.format("PEEK ONLY (%s)", string.upper(_currentPhase))
			_modeBadge.TextColor3 = Theme.Gold
			_modeBadge.BackgroundColor3 = Color3.fromRGB(48, 38, 22)
		end
	end

	if actMap == nil then
		setStatusText("Waiting for Act map synchronization...", Theme.TextMuted)
		return
	end

	-- Group nodes by Depth column and sort Lanes top-to-bottom.
	local byDepth: { [number]: { MapNodeView } } = {}
	local depths: { number } = {}
	for _, node in pairs(actMap.Nodes) do
		local bucket = byDepth[node.Depth]
		if bucket == nil then
			bucket = {}
			byDepth[node.Depth] = bucket
			table.insert(depths, node.Depth)
		end
		table.insert(bucket, node)
	end
	table.sort(depths)

	local maxDepthIndex = math.max(1, #depths)
	local totalWidth = CANVAS_PAD_X * 2 + (maxDepthIndex - 1) * COL_WIDTH + NODE_WIDTH
	canvas.Size = UDim2.fromOffset(totalWidth, CANVAS_HEIGHT)
	scrollFrame.CanvasSize = UDim2.fromOffset(totalWidth, CANVAS_HEIGHT)

	-- Precompute node center coordinates.
	local posById: { [string]: Vector2? } = {}
	local currentNodeX: number? = nil

	for colIdx, depth in ipairs(depths) do
		local layer = byDepth[depth]
		table.sort(layer, function(a: MapNodeView, b: MapNodeView): boolean
			if a.Lane ~= b.Lane then
				return a.Lane < b.Lane
			end
			return a.NodeId < b.NodeId
		end)

		local xCenter = CANVAS_PAD_X + NODE_WIDTH * 0.5 + (colIdx - 1) * COL_WIDTH
		local count = #layer

		-- Subtle depth column header
		local depthTag = Instance.new("TextLabel")
		depthTag.Name = "Depth_" .. tostring(depth)
		depthTag.AnchorPoint = Vector2.new(0.5, 0)
		depthTag.Position = UDim2.fromOffset(xCenter, 8)
		depthTag.Size = UDim2.fromOffset(72, 16)
		depthTag.BackgroundTransparency = 1
		depthTag.Font = Enum.Font.GothamMedium
		depthTag.Text = if depth == 0 then "ENTRY" else ("DEPTH " .. tostring(depth))
		depthTag.TextColor3 = Theme.TextDim
		depthTag.TextSize = 10
		depthTag.ZIndex = 1
		depthTag.Parent = canvas

		for idx, node in ipairs(layer) do
			local usableTop = 44
			local usableBottom = CANVAS_HEIGHT - 24
			local usableSpan = usableBottom - usableTop
			local yCenter = if count == 1
				then usableTop + usableSpan * 0.5
				else usableTop + (usableSpan / (count + 1)) * idx
			posById[node.NodeId] = Vector2.new(xCenter, yCenter)
			if node.NodeId == actMap.CurrentNodeId then
				currentNodeX = xCenter
			end
		end
	end

	-- 1. Render connecting path lines behind node tiles.
	local edgeFolder = Instance.new("Folder")
	edgeFolder.Name = "Edges"
	edgeFolder.Parent = canvas

	for _, node in pairs(actMap.Nodes) do
		local p1 = posById[node.NodeId]
		if p1 ~= nil then
			for _, targetId in ipairs(node.NextNodeIds) do
				local p2 = posById[targetId]
				local targetNode = actMap.Nodes[targetId]
				if p2 ~= nil and targetNode ~= nil then
					local delta = p2 - p1
					local dist = delta.Magnitude
					local mid = (p1 + p2) * 0.5
					local angle = math.deg(math.atan2(delta.Y, delta.X))

					local isSelectableEdge = canSelect
						and node.NodeId == actMap.CurrentNodeId
						and _availableNextSet[targetId] == true
					local isTraversedEdge = node.Visited and targetNode.Visited

					local line = Instance.new("Frame")
					line.Name = node.NodeId .. "_to_" .. targetId
					line.AnchorPoint = Vector2.new(0.5, 0.5)
					line.Position = UDim2.fromOffset(mid.X, mid.Y)
					line.Size = UDim2.fromOffset(math.max(1, dist), if isSelectableEdge then 3 else 2)
					line.Rotation = angle
					line.BorderSizePixel = 0
					line.ZIndex = if isSelectableEdge then 3 else 2
					if isSelectableEdge then
						line.BackgroundColor3 = Theme.Aether
						line.BackgroundTransparency = 0.08
					elseif isTraversedEdge then
						line.BackgroundColor3 = Theme.Success
						line.BackgroundTransparency = 0.35
					else
						line.BackgroundColor3 = Theme.StrokeMuted
						line.BackgroundTransparency = 0.55
					end
					line.Parent = edgeFolder
				end
			end
		end
	end

	-- 2. Render node tiles.
	local nodeFolder = Instance.new("Folder")
	nodeFolder.Name = "Nodes"
	nodeFolder.Parent = canvas

	local selectableCount = 0

	for _, node in pairs(actMap.Nodes) do
		local center = posById[node.NodeId]
		if center ~= nil then
			local isStart = (node.NodeId == actMap.StartNodeId) or (node.Depth == 0)
			local isCurrent = (node.NodeId == actMap.CurrentNodeId)
			local isSelectable = canSelect and (_availableNextSet[node.NodeId] == true)
			if isSelectable then
				selectableCount += 1
			end

			local placeKey = if isStart then "Start" else node.PlaceType
			local code = SHORT_CODES[placeKey] or string.upper(string.sub(placeKey, 1, 3))
			local accent = PLACE_ACCENTS[placeKey] or Theme.StrokeMuted

			local btn = Instance.new("TextButton")
			btn.Name = "Node_" .. node.NodeId
			btn.AnchorPoint = Vector2.new(0.5, 0.5)
			btn.Position = UDim2.fromOffset(center.X, center.Y)
			btn.Size = UDim2.fromOffset(NODE_WIDTH, NODE_HEIGHT)
			btn.AutoButtonColor = false
			btn.Active = true
			btn.Modal = true
			btn.Text = ""
			btn.BorderSizePixel = 0
			btn.ZIndex = 5

			if isCurrent then
				btn.BackgroundColor3 = Color3.fromRGB(24, 42, 54)
				btn.BackgroundTransparency = 0.04
			elseif isSelectable then
				btn.BackgroundColor3 = Theme.CardBg
				btn.BackgroundTransparency = 0.04
			elseif node.Cleared or node.Visited then
				btn.BackgroundColor3 = Color3.fromRGB(16, 22, 26)
				btn.BackgroundTransparency = 0.25
			else
				btn.BackgroundColor3 = Theme.CardDisabled
				btn.BackgroundTransparency = 0.24
			end
			btn.Parent = nodeFolder
			UiModalState.AddCorner(btn, 7)

			local borderColor = if isCurrent
				then Theme.Aether
				elseif isSelectable then accent
				elseif node.Cleared then Theme.Success
				else Theme.StrokeMuted
			local stroke = UiModalState.AddStroke(
				btn,
				borderColor,
				if isCurrent or isSelectable then 2.0 else 1.1
			)

			-- Top bar: Short code + status pill / rune pip
			local codeLabel = Instance.new("TextLabel")
			codeLabel.Name = "Code"
			codeLabel.Size = UDim2.new(1, -12, 0, 22)
			codeLabel.Position = UDim2.fromOffset(6, 5)
			codeLabel.BackgroundTransparency = 1
			codeLabel.Font = Enum.Font.GothamBlack
			codeLabel.Text = code
			codeLabel.TextColor3 = if isSelectable or isCurrent
				then accent
				elseif node.Cleared then Theme.TextMuted
				else Theme.TextBone
			codeLabel.TextSize = 15
			codeLabel.TextXAlignment = Enum.TextXAlignment.Left
			codeLabel.ZIndex = 6
			codeLabel.Parent = btn

			if node.OffersRune then
				local runePip = Instance.new("TextLabel")
				runePip.Name = "RunePip"
				runePip.AnchorPoint = Vector2.new(1, 0)
				runePip.Position = UDim2.new(1, -5, 0, 5)
				runePip.Size = UDim2.fromOffset(36, 15)
				runePip.BackgroundColor3 = Color3.fromRGB(36, 28, 54)
				runePip.BorderSizePixel = 0
				runePip.Font = Enum.Font.GothamBold
				runePip.Text = "RUNE"
				runePip.TextColor3 = Theme.Spirit
				runePip.TextSize = 9
				runePip.ZIndex = 6
				runePip.Parent = btn
				UiModalState.AddCorner(runePip, 3)
			elseif isCurrent then
				local herePip = Instance.new("TextLabel")
				herePip.Name = "HerePip"
				herePip.AnchorPoint = Vector2.new(1, 0)
				herePip.Position = UDim2.new(1, -5, 0, 5)
				herePip.Size = UDim2.fromOffset(36, 15)
				herePip.BackgroundColor3 = Color3.fromRGB(20, 52, 68)
				herePip.BorderSizePixel = 0
				herePip.Font = Enum.Font.GothamBold
				herePip.Text = "HERE"
				herePip.TextColor3 = Theme.Aether
				herePip.TextSize = 9
				herePip.ZIndex = 6
				herePip.Parent = btn
				UiModalState.AddCorner(herePip, 3)
			elseif node.Cleared then
				local donePip = Instance.new("TextLabel")
				donePip.Name = "DonePip"
				donePip.AnchorPoint = Vector2.new(1, 0)
				donePip.Position = UDim2.new(1, -5, 0, 5)
				donePip.Size = UDim2.fromOffset(22, 15)
				donePip.BackgroundTransparency = 1
				donePip.Font = Enum.Font.GothamBold
				donePip.Text = "OK"
				donePip.TextColor3 = Theme.Success
				donePip.TextSize = 9
				donePip.ZIndex = 6
				donePip.Parent = btn
			end

			local hintLabel = Instance.new("TextLabel")
			hintLabel.Name = "Hint"
			hintLabel.Size = UDim2.new(1, -10, 0, 15)
			hintLabel.Position = UDim2.fromOffset(5, 29)
			hintLabel.BackgroundTransparency = 1
			hintLabel.Font = Enum.Font.GothamMedium
			hintLabel.Text = formatRewardHint(node, isStart)
			hintLabel.TextColor3 = if isSelectable then Theme.TextBone else Theme.TextMuted
			hintLabel.TextSize = 9
			hintLabel.TextTruncate = Enum.TextTruncate.AtEnd
			hintLabel.TextXAlignment = Enum.TextXAlignment.Left
			hintLabel.ZIndex = 6
			hintLabel.Parent = btn

			local subLabel = Instance.new("TextLabel")
			subLabel.Name = "Sub"
			subLabel.Size = UDim2.new(1, -10, 0, 14)
			subLabel.Position = UDim2.fromOffset(5, 45)
			subLabel.BackgroundTransparency = 1
			subLabel.Font = Enum.Font.Gotham
			local subText = node.PlaceType
			if isStart then
				subText = "Clearing"
			elseif node.EncounterId ~= nil and node.EncounterId ~= "" then
				local encDef = ContentRegistry:GetById(node.EncounterId)
				if encDef ~= nil then
					subText = encDef.Name
				end
			end
			subLabel.Text = subText
			subLabel.TextColor3 = Theme.TextDim
			subLabel.TextSize = 9
			subLabel.TextTruncate = Enum.TextTruncate.AtEnd
			subLabel.TextXAlignment = Enum.TextXAlignment.Left
			subLabel.ZIndex = 6
			subLabel.Parent = btn

			if isSelectable then
				table.insert(_pulsingRefs, {
					Stroke = stroke,
					Button = btn,
					BaseColor = accent,
				})

				local capturedNodeId = node.NodeId
				btn.MouseEnter:Connect(function()
					btn.BackgroundColor3 = Theme.CardHover
					setStatusText(
						string.format("Click to enter %s [%s] — %s", capturedNodeId, code, formatRewardHint(node, isStart)),
						Theme.Aether
					)
				end)
				btn.MouseLeave:Connect(function()
					btn.BackgroundColor3 = Theme.CardBg
				end)
				btn.Activated:Connect(function()
					if _currentPhase ~= "MapSelect" or not _availableNextSet[capturedNodeId] then
						return
					end
					if _mapActionRemote ~= nil then
						_mapActionRemote:FireServer("SelectNode", { NodeId = capturedNodeId })
					end
					setOpen(false)
				end)
			else
				btn.MouseEnter:Connect(function()
					local stateDesc = if isCurrent
						then "Current Room"
						elseif node.Cleared then "Cleared"
						elseif not canSelect then "Complete current encounter to advance"
						else "Reachable later on this Act path"
					setStatusText(string.format("%s [%s] — %s", node.NodeId, code, stateDesc), Theme.TextMuted)
				end)
			end
		end
	end

	-- Scroll smoothly so the current node + upcoming selectable column are centered.
	if currentNodeX ~= nil then
		local viewportW = scrollFrame.AbsoluteSize.X
		if viewportW <= 1 then
			viewportW = 820
		end
		local targetX = math.clamp(currentNodeX - viewportW * 0.30, 0, math.max(0, totalWidth - viewportW))
		scrollFrame.CanvasPosition = Vector2.new(targetX, 0)
	end

	if canSelect and selectableCount > 0 then
		setStatusText(
			string.format("Choose your next destination (%d connected path%s available).", selectableCount, if selectableCount == 1 then "" else "s"),
			Theme.TextBone
		)
	elseif canSelect then
		setStatusText("No forward nodes available.", Theme.TextMuted)
	else
		setStatusText("Read-only map peek — press M or Close to return to combat.", Theme.Gold)
	end
end

local function buildGui(playerGui: PlayerGui): ScreenGui
	local existing = playerGui:FindFirstChild("MapUi")
	if existing ~= nil then
		existing:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "MapUi"
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 25
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = playerGui

	local backdrop = UiModalState.CreateModalBackdrop(gui, "MapBackdrop", 25)
	_backdrop = backdrop

	local panel = Instance.new("Frame")
	panel.Name = "MapPanel"
	panel.AnchorPoint = Vector2.new(0.5, 0.5)
	panel.Position = UDim2.fromScale(0.5, 0.5)
	panel.Size = UDim2.new(0.86, 0, 0, 496)
	panel.BackgroundColor3 = Theme.PanelBg
	panel.BackgroundTransparency = 0.06
	panel.BorderSizePixel = 0
	panel.Active = true
	panel.ZIndex = 2
	panel.Parent = backdrop
	UiModalState.AddCorner(panel, 10)
	UiModalState.AddStroke(panel, Theme.AetherDim, 1.5)

	local sizeConstraint = Instance.new("UISizeConstraint")
	sizeConstraint.MaxSize = Vector2.new(1080, 520)
	sizeConstraint.MinSize = Vector2.new(540, 440)
	sizeConstraint.Parent = panel

	-- Header bar
	local header = Instance.new("Frame")
	header.Name = "Header"
	header.Size = UDim2.new(1, 0, 0, 64)
	header.BackgroundColor3 = Theme.PanelAlt
	header.BackgroundTransparency = 0.12
	header.BorderSizePixel = 0
	header.ZIndex = 3
	header.Parent = panel
	UiModalState.AddCorner(header, 10)

	local title = Instance.new("TextLabel")
	title.Name = "ActTitle"
	title.Size = UDim2.new(0.62, 0, 0, 26)
	title.Position = UDim2.fromOffset(18, 8)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamBlack
	title.Text = "ACT 1  ·  THE WHISPERING CANOPY"
	title.TextColor3 = Theme.TextBone
	title.TextSize = 18
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.ZIndex = 4
	title.Parent = header
	_titleLabel = title

	local meta = Instance.new("TextLabel")
	meta.Name = "RunMeta"
	meta.Size = UDim2.new(0.62, 0, 0, 18)
	meta.Position = UDim2.fromOffset(18, 36)
	meta.BackgroundTransparency = 1
	meta.Font = Enum.Font.GothamMedium
	meta.Text = "Pending Shards: 0   |   Banked: 0   |   Risk Mult: 1.00x"
	meta.TextColor3 = Theme.TextMuted
	meta.TextSize = 12
	meta.TextXAlignment = Enum.TextXAlignment.Left
	meta.ZIndex = 4
	meta.Parent = header
	_metaLabel = meta

	local modeBadge = Instance.new("TextLabel")
	modeBadge.Name = "ModeBadge"
	modeBadge.AnchorPoint = Vector2.new(1, 0.5)
	modeBadge.Position = UDim2.new(1, -112, 0.5, 0)
	modeBadge.Size = UDim2.fromOffset(168, 28)
	modeBadge.BackgroundColor3 = Color3.fromRGB(22, 42, 54)
	modeBadge.BorderSizePixel = 0
	modeBadge.Font = Enum.Font.GothamBold
	modeBadge.Text = "SELECT NEXT ROOM"
	modeBadge.TextColor3 = Theme.Aether
	modeBadge.TextSize = 11
	modeBadge.ZIndex = 4
	modeBadge.Parent = header
	UiModalState.AddCorner(modeBadge, 5)
	_modeBadge = modeBadge

	local closeBtn = UiModalState.CreateActionButton(
		header,
		"CloseButton",
		"Close [M]",
		UDim2.fromOffset(88, 30),
		Theme.StrokeMuted
	)
	closeBtn.AnchorPoint = Vector2.new(1, 0.5)
	closeBtn.Position = UDim2.new(1, -14, 0.5, 0)
	closeBtn.ZIndex = 4
	closeBtn.Activated:Connect(function()
		setOpen(false)
	end)

	-- Scrolling DAG container
	local scrollFrame = Instance.new("ScrollingFrame")
	scrollFrame.Name = "DagScroll"
	scrollFrame.Position = UDim2.fromOffset(14, 74)
	scrollFrame.Size = UDim2.new(1, -28, 0, CANVAS_HEIGHT + 12)
	scrollFrame.BackgroundColor3 = Color3.fromRGB(12, 15, 22)
	scrollFrame.BackgroundTransparency = 0.14
	scrollFrame.BorderSizePixel = 0
	scrollFrame.ScrollingDirection = Enum.ScrollingDirection.X
	scrollFrame.ScrollBarThickness = 7
	scrollFrame.ScrollBarImageColor3 = Theme.AetherDim
	scrollFrame.CanvasSize = UDim2.fromOffset(900, CANVAS_HEIGHT)
	scrollFrame.Active = true
	scrollFrame.ZIndex = 3
	scrollFrame.Parent = panel
	UiModalState.AddCorner(scrollFrame, 8)
	UiModalState.AddStroke(scrollFrame, Theme.StrokeMuted, 1)
	_scrollFrame = scrollFrame

	local canvas = Instance.new("Frame")
	canvas.Name = "DagCanvas"
	canvas.Size = UDim2.fromOffset(900, CANVAS_HEIGHT)
	canvas.BackgroundTransparency = 1
	canvas.ZIndex = 3
	canvas.Parent = scrollFrame
	_canvas = canvas

	-- Footer legend + status bar
	local footer = Instance.new("Frame")
	footer.Name = "Footer"
	footer.AnchorPoint = Vector2.new(0, 1)
	footer.Position = UDim2.new(0, 14, 1, -10)
	footer.Size = UDim2.new(1, -28, 0, 36)
	footer.BackgroundTransparency = 1
	footer.ZIndex = 3
	footer.Parent = panel

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Name = "StatusText"
	statusLabel.Size = UDim2.new(0.56, 0, 1, 0)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Font = Enum.Font.GothamMedium
	statusLabel.Text = "Select a pulsing node to proceed."
	statusLabel.TextColor3 = Theme.TextBone
	statusLabel.TextSize = 12
	statusLabel.TextXAlignment = Enum.TextXAlignment.Left
	statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
	statusLabel.ZIndex = 4
	statusLabel.Parent = footer
	_statusLabel = statusLabel

	local legend = Instance.new("TextLabel")
	legend.Name = "Legend"
	legend.AnchorPoint = Vector2.new(1, 0)
	legend.Position = UDim2.fromScale(1, 0)
	legend.Size = UDim2.new(0.44, 0, 1, 0)
	legend.BackgroundTransparency = 1
	legend.Font = Enum.Font.GothamMedium
	legend.Text = "CMB Combat  ·  ELT Elite  ·  EVT Event  ·  PZL Puzzle  ·  CMP Campfire  ·  BSS Boss"
	legend.TextColor3 = Theme.TextDim
	legend.TextSize = 10
	legend.TextXAlignment = Enum.TextXAlignment.Right
	legend.ZIndex = 4
	legend.Parent = footer

	return gui
end

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }

	local rawState = tbl["State"]
	if typeof(rawState) == "table" then
		local s = rawState :: { [string]: unknown }
		if typeof(s["Phase"]) == "string" then
			_currentPhase = s["Phase"] :: string
		end
		if typeof(s["ActIndex"]) == "number" then
			_currentActIndex = s["ActIndex"] :: number
		end
		if typeof(s["CurrentActId"]) == "string" then
			_currentActId = s["CurrentActId"] :: string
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

		table.clear(_availableNextSet)
		local rawNext = s["AvailableNextNodeIds"]
		if typeof(rawNext) == "table" then
			for _, id in ipairs(rawNext :: { unknown }) do
				if typeof(id) == "string" then
					_availableNextSet[id] = true
				end
			end
		end
	end

	local rawMap = tbl["Map"]
	if rawMap ~= nil then
		local parsed = parseActMap(rawMap)
		if parsed ~= nil then
			_currentMap = parsed
		end
	end

	-- Only update pending reward flag on full state packets (not lightweight HUD-only packets).
	if rawState ~= nil then
		local prevPending = _hasPendingReward
		_hasPendingReward = typeof(tbl["PendingReward"]) == "table"
		_hadPendingReward = prevPending

		rebuildDagCanvas()

		-- Close map automatically when entering active combat, campfire, extraction, or end screen.
		if _currentPhase ~= "MapSelect" then
			if _isOpen and (_currentPhase == "Encounter" or _currentPhase == "Boss" or _currentPhase == "Campfire" or _currentPhase == "Extraction" or _currentPhase == "Victory" or _currentPhase == "Defeat") then
				setOpen(false)
			end
			return
		end

		-- Auto-open once per (ActIndex, CurrentNodeId) on entering MapSelect (after any reward draft finishes).
		if not _hasPendingReward and _currentMap ~= nil then
			local nodeKey = string.format("%d::%s", _currentActIndex, tostring(_currentMap.CurrentNodeId))
			local justFinishedReward = _hadPendingReward and not _hasPendingReward
			if _lastAutoOpenedKey ~= nodeKey or justFinishedReward then
				_lastAutoOpenedKey = nodeKey
				if not UiModalState:IsModalOpen("Encounter") and not UiModalState:IsModalOpen("Extraction") then
					setOpen(true)
				end
			end
		end
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if eventType ~= "ExitPortalTriggered" then
		return
	end
	local phase = _currentPhase
	if typeof(rawPayload) == "table" then
		local p = (rawPayload :: { [string]: unknown })["Phase"]
		if typeof(p) == "string" then
			phase = p
		end
	end
	-- During Extraction phase, ExtractionUi handles ExitPortalTriggered instead.
	if phase == "Extraction" or phase == "Victory" or phase == "Defeat" then
		return
	end
	rebuildDagCanvas()
	setOpen(true)
end

local function onRenderStepped(dt: number): ()
	if not _isOpen or #_pulsingRefs == 0 then
		return
	end
	_pulseClock += dt
	local wave = 0.5 + 0.5 * math.sin(_pulseClock * 5.2)
	local thickness = 1.6 + wave * 1.6
	for _, ref in ipairs(_pulsingRefs) do
		if ref.Stroke.Parent ~= nil then
			ref.Stroke.Thickness = thickness
			ref.Stroke.Color = ref.BaseColor:Lerp(Theme.Aether, 0.35 + 0.45 * wave)
		end
	end
end

local MapUi = {}

function MapUi:IsOpen(): boolean
	return _isOpen
end

function MapUi:Open(): ()
	if not _running then
		return
	end
	rebuildDagCanvas()
	setOpen(true)
end

function MapUi:Close(): ()
	setOpen(false)
end

function MapUi:Toggle(): boolean
	if _isOpen then
		setOpen(false)
	else
		-- Don't overlap irreversible Run Summary or active Extraction modal.
		if UiModalState:IsModalOpen("Extraction") then
			return false
		end
		rebuildDagCanvas()
		setOpen(true)
	end
	return _isOpen
end

function MapUi:Start(): ()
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
	_renderConn = RunService.RenderStepped:Connect(onRenderStepped)
end

function MapUi:Stop(): ()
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
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	if _gui ~= nil then
		_gui:Destroy()
		_gui = nil
	end
	_backdrop = nil
	table.clear(_pulsingRefs)
end

return MapUi
