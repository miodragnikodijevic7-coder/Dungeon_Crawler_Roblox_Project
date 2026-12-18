--!strict

-- Unified Client Ground-Projected Telegraph Renderer for ALL enemies & hazards in Vespera.
-- Renders 3 universal ground shapes pinned right above raycasted floorY + 0.05:
--   - Circle (SurfaceGui radial outline + smoothly expanding inner fill)
--   - Line   (3D thin Neon border frame + smoothly expanding inner fill along Direction)
--   - Cone   (3D thin Neon side rails + arc rim + smoothly expanding inner fan)
-- Uses 2 universal threat languages:
--   - Parriable:   Muted crimson-red outline + expanding inner fill, flashing crisp white/gold
--                  during the final 0.15s before impact to telegraph the exact Parry (F) window.
--   - Unparriable: Pale Aether-violet outline + expanding inner fill signaling a must-Dash (Q) attack.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local SfxRouter = require(script.Parent.SfxRouter)

type TelegraphShape = "Circle" | "Line" | "Cone"
type ThreatType = "Parriable" | "Unparriable"

type ActiveTelegraphVisual = {
	Id: string,
	Shape: TelegraphShape,
	ThreatType: ThreatType,
	RootFolder: Folder,
	OriginXZ: Vector3,
	DirectionXZ: Vector3,
	FloorY: number,
	Radius: number,
	Length: number,
	Width: number,
	AngleDeg: number,
	Duration: number,
	StartedAt: number,
	Flashed: boolean,
	Finished: boolean,
	-- Circle SurfaceGui handles
	CircleOuter: Frame?,
	CircleStroke: UIStroke?,
	CircleFill: Frame?,
	-- Line handles
	LineOutlineParts: { Part }?,
	LineFillPart: Part?,
	-- Cone handles
	ConeOutlineParts: { Part }?,
	ConeFillParts: { Part }?,
	ConeSegmentCount: number,
}

local TELEGRAPH_FOLDER_NAME = "CombatTelegraphs"
local FLOOR_OFFSET_Y = 0.05
local FILL_OFFSET_Y = 0.065
local BORDER_THICKNESS = 0.18
local PARRY_FLASH_WINDOW_SECONDS = 0.15
local COMMIT_FLASH_FADE_SECONDS = 0.12

-- Universal threat colors
local PARRIABLE_OUTLINE_COLOR = Color3.fromRGB(214, 62, 68) -- muted crimson-red
local PARRIABLE_FILL_COLOR = Color3.fromRGB(228, 72, 76)
local PARRIABLE_FLASH_COLOR = Color3.fromRGB(255, 238, 172) -- crisp white/gold parry timing flash
local PARRIABLE_FLASH_STROKE_COLOR = Color3.fromRGB(255, 255, 240)

local UNPARRIABLE_OUTLINE_COLOR = Color3.fromRGB(186, 134, 255) -- pale Aether-violet
local UNPARRIABLE_FILL_COLOR = Color3.fromRGB(168, 108, 255)
local UNPARRIABLE_PULSE_COLOR = Color3.fromRGB(218, 178, 255)

local _running = false
local _presentationConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil
local _telegraphFolder: Folder? = nil
local _activeTelegraphs: { [string]: ActiveTelegraphVisual } = {}

local function getOrCreateFolder(): Folder
	if _telegraphFolder ~= nil and _telegraphFolder.Parent ~= nil then
		return _telegraphFolder
	end
	local existing = Workspace:FindFirstChild(TELEGRAPH_FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		_telegraphFolder = existing
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = TELEGRAPH_FOLDER_NAME
	folder.Parent = Workspace
	_telegraphFolder = folder
	return folder
end

local function flattenXZ(vec: Vector3?): Vector3
	if vec == nil then
		return Vector3.new(0, 0, -1)
	end
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > 1e-4 then
		return flat.Unit
	end
	return Vector3.new(0, 0, -1)
end

local function raycastFloorY(samplePos: Vector3, fallbackY: number): number
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.RespectCanCollide = true

	local exclude: { Instance } = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character ~= nil then
			table.insert(exclude, p.Character)
		end
	end
	for _, name in ipairs({ "ActiveEncounter", "CombatVfx", "CombatProjectiles", TELEGRAPH_FOLDER_NAME }) do
		local found = Workspace:FindFirstChild(name)
		if found ~= nil then
			table.insert(exclude, found)
		end
	end
	local activeArena = Workspace:FindFirstChild("ActiveArena")
	if activeArena ~= nil then
		for _, ignoreName in ipairs({ "ClipWalls", "Backdrop", "Markers", "Interactables", "ExitPortalVisual" }) do
			local sub = activeArena:FindFirstChild(ignoreName)
			if sub ~= nil then
				table.insert(exclude, sub)
			end
		end
	end
	params.FilterDescendantsInstances = exclude

	local castStart = Vector3.new(samplePos.X, math.max(samplePos.Y + 12, 24), samplePos.Z)
	local hit = Workspace:Raycast(castStart, Vector3.new(0, -64, 0), params)
	if hit ~= nil and hit.Normal.Y >= 0.45 then
		return hit.Position.Y
	end

	if activeArena ~= nil and activeArena:IsA("Model") then
		local geometry = activeArena:FindFirstChild("Geometry")
		local arenaFloor = if geometry ~= nil then geometry:FindFirstChild("ArenaFloor") else activeArena.PrimaryPart
		if arenaFloor ~= nil and arenaFloor:IsA("BasePart") then
			return arenaFloor.Position.Y + arenaFloor.Size.Y * 0.5
		end
	end

	return fallbackY
end

local function makeTelegraphPart(
	parent: Instance,
	name: string,
	size: Vector3,
	cf: CFrame,
	color: Color3,
	transparency: number
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Size = size
	part.CFrame = cf
	part.Color = color
	part.Material = Enum.Material.Neon
	part.Transparency = transparency
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Parent = parent
	return part
end

local function getThreatPalette(threatType: ThreatType): (Color3, Color3)
	if threatType == "Unparriable" then
		return UNPARRIABLE_OUTLINE_COLOR, UNPARRIABLE_FILL_COLOR
	end
	return PARRIABLE_OUTLINE_COLOR, PARRIABLE_FILL_COLOR
end

local function buildCircleVisual(
	rootFolder: Folder,
	originXZ: Vector3,
	floorY: number,
	radius: number,
	outlineColor: Color3,
	fillColor: Color3
): (Frame, UIStroke, Frame)
	local sizeXZ = radius * 2
	local carrier = Instance.new("Part")
	carrier.Name = "CircleCarrier"
	carrier.Size = Vector3.new(sizeXZ, 0.04, sizeXZ)
	carrier.CFrame = CFrame.new(originXZ.X, floorY + FLOOR_OFFSET_Y, originXZ.Z)
	carrier.Transparency = 1
	carrier.Anchored = true
	carrier.CanCollide = false
	carrier.CanQuery = false
	carrier.CanTouch = false
	carrier.CastShadow = false
	carrier.Parent = rootFolder

	local surfaceGui = Instance.new("SurfaceGui")
	surfaceGui.Name = "TelegraphCircleGui"
	surfaceGui.Face = Enum.NormalId.Top
	surfaceGui.SizingMode = Enum.SurfaceGuiSizingMode.FixedSize
	surfaceGui.CanvasSize = Vector2.new(256, 256)
	surfaceGui.LightInfluence = 0
	surfaceGui.AlwaysOnTop = false
	surfaceGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	surfaceGui.Adornee = carrier
	surfaceGui.Parent = carrier

	local outer = Instance.new("Frame")
	outer.Name = "OuterRim"
	outer.AnchorPoint = Vector2.new(0.5, 0.5)
	outer.Position = UDim2.fromScale(0.5, 0.5)
	outer.Size = UDim2.fromScale(0.95, 0.95)
	outer.BackgroundColor3 = fillColor
	outer.BackgroundTransparency = 0.88
	outer.BorderSizePixel = 0
	outer.Parent = surfaceGui

	local outerCorner = Instance.new("UICorner")
	outerCorner.CornerRadius = UDim.new(0.5, 0)
	outerCorner.Parent = outer

	local stroke = Instance.new("UIStroke")
	stroke.Color = outlineColor
	stroke.Thickness = 6
	stroke.Transparency = 0.12
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = outer

	local fill = Instance.new("Frame")
	fill.Name = "InnerFill"
	fill.AnchorPoint = Vector2.new(0.5, 0.5)
	fill.Position = UDim2.fromScale(0.5, 0.5)
	fill.Size = UDim2.fromScale(0.05, 0.05)
	fill.BackgroundColor3 = fillColor
	fill.BackgroundTransparency = 0.62
	fill.BorderSizePixel = 0
	fill.Parent = outer

	local fillCorner = Instance.new("UICorner")
	fillCorner.CornerRadius = UDim.new(0.5, 0)
	fillCorner.Parent = fill

	return outer, stroke, fill
end

local function buildLineVisual(
	rootFolder: Folder,
	originXZ: Vector3,
	dirXZ: Vector3,
	floorY: number,
	length: number,
	width: number,
	outlineColor: Color3,
	fillColor: Color3
): ({ Part }, Part)
	local basePos = Vector3.new(originXZ.X, floorY + FLOOR_OFFSET_Y, originXZ.Z)
	local baseCF = CFrame.lookAt(basePos, basePos + dirXZ, Vector3.yAxis)
	local halfW = width * 0.5
	local railH = 0.035

	local outlineParts: { Part } = {}
	-- Left rail, Right rail, Back cap, Front cap
	table.insert(
		outlineParts,
		makeTelegraphPart(
			rootFolder,
			"LineLeft",
			Vector3.new(BORDER_THICKNESS, railH, length),
			baseCF * CFrame.new(-halfW, 0, -length * 0.5),
			outlineColor,
			0.12
		)
	)
	table.insert(
		outlineParts,
		makeTelegraphPart(
			rootFolder,
			"LineRight",
			Vector3.new(BORDER_THICKNESS, railH, length),
			baseCF * CFrame.new(halfW, 0, -length * 0.5),
			outlineColor,
			0.12
		)
	)
	table.insert(
		outlineParts,
		makeTelegraphPart(
			rootFolder,
			"LineBack",
			Vector3.new(width + BORDER_THICKNESS, railH, BORDER_THICKNESS),
			baseCF * CFrame.new(0, 0, 0),
			outlineColor,
			0.12
		)
	)
	table.insert(
		outlineParts,
		makeTelegraphPart(
			rootFolder,
			"LineFront",
			Vector3.new(width + BORDER_THICKNESS, railH, BORDER_THICKNESS),
			baseCF * CFrame.new(0, 0, -length),
			outlineColor,
			0.12
		)
	)

	-- Faint static lane backing for readability
	local laneBacking = makeTelegraphPart(
		rootFolder,
		"LineBacking",
		Vector3.new(math.max(0.2, width - BORDER_THICKNESS), 0.02, length),
		baseCF * CFrame.new(0, -0.005, -length * 0.5),
		fillColor,
		0.86
	)
	table.insert(outlineParts, laneBacking)

	local fillPos = Vector3.new(originXZ.X, floorY + FILL_OFFSET_Y, originXZ.Z)
	local fillCF = CFrame.lookAt(fillPos, fillPos + dirXZ, Vector3.yAxis)
	local fillPart = makeTelegraphPart(
		rootFolder,
		"LineFill",
		Vector3.new(math.max(0.2, width - BORDER_THICKNESS), 0.025, 0.2),
		fillCF * CFrame.new(0, 0, -0.1),
		fillColor,
		0.58
	)

	return outlineParts, fillPart
end

local function buildConeVisual(
	rootFolder: Folder,
	originXZ: Vector3,
	dirXZ: Vector3,
	floorY: number,
	length: number,
	angleDeg: number,
	outlineColor: Color3,
	fillColor: Color3
): ({ Part }, { Part }, number)
	local basePos = Vector3.new(originXZ.X, floorY + FLOOR_OFFSET_Y, originXZ.Z)
	local baseCF = CFrame.lookAt(basePos, basePos + dirXZ, Vector3.yAxis)
	local halfRad = math.rad(math.clamp(angleDeg, 5, 360) * 0.5)
	local segCount = math.clamp(math.ceil(angleDeg / 14), 4, 14)
	local railH = 0.035

	local outlineParts: { Part } = {}
	-- Side rails at -halfRad and +halfRad
	for _, sign in ipairs({ -1, 1 }) do
		local sideCF = baseCF * CFrame.Angles(0, sign * halfRad, 0) * CFrame.new(0, 0, -length * 0.5)
		table.insert(
			outlineParts,
			makeTelegraphPart(
				rootFolder,
				if sign < 0 then "ConeSideL" else "ConeSideR",
				Vector3.new(BORDER_THICKNESS, railH, length),
				sideCF,
				outlineColor,
				0.12
			)
		)
	end

	-- Arc rim segments
	local stepAngle = (halfRad * 2) / segCount
	local chordLen = math.max(0.25, 2 * length * math.sin(stepAngle * 0.5) + BORDER_THICKNESS * 0.6)
	for i = 1, segCount do
		local a = -halfRad + (i - 0.5) * stepAngle
		local arcPos = baseCF * (CFrame.Angles(0, a, 0) * CFrame.new(0, 0, -length))
		table.insert(
			outlineParts,
			makeTelegraphPart(
				rootFolder,
				"ConeArc_" .. tostring(i),
				Vector3.new(chordLen, railH, BORDER_THICKNESS),
				arcPos,
				outlineColor,
				0.12
			)
		)
	end

	-- Inner expanding fan strips (each strip stretches along its sector angle from origin outward)
	local fillParts: { Part } = {}
	local fillBasePos = Vector3.new(originXZ.X, floorY + FILL_OFFSET_Y, originXZ.Z)
	local fillBaseCF = CFrame.lookAt(fillBasePos, fillBasePos + dirXZ, Vector3.yAxis)
	local initLen = math.max(0.25, length * 0.05)
	for i = 1, segCount do
		local a = -halfRad + (i - 0.5) * stepAngle
		local stripW = math.max(0.18, 2 * (initLen * 0.72) * math.sin(stepAngle * 0.5))
		local stripCF = fillBaseCF * CFrame.Angles(0, a, 0) * CFrame.new(0, 0, -initLen * 0.5)
		local strip = makeTelegraphPart(
			rootFolder,
			"ConeFill_" .. tostring(i),
			Vector3.new(stripW, 0.025, initLen),
			stripCF,
			fillColor,
			0.58
		)
		table.insert(fillParts, strip)
	end

	return outlineParts, fillParts, segCount
end

local function destroyVisualNow(visual: ActiveTelegraphVisual): ()
	if visual.Finished then
		return
	end
	visual.Finished = true
	if _activeTelegraphs[visual.Id] == visual then
		_activeTelegraphs[visual.Id] = nil
	end
	if visual.RootFolder.Parent ~= nil then
		visual.RootFolder:Destroy()
	end
end

local function commitFlashVisual(visual: ActiveTelegraphVisual): ()
	if visual.Finished then
		return
	end
	visual.Finished = true
	if _activeTelegraphs[visual.Id] == visual then
		_activeTelegraphs[visual.Id] = nil
	end

	local flashColor = if visual.ThreatType == "Unparriable"
		then UNPARRIABLE_PULSE_COLOR
		else PARRIABLE_FLASH_COLOR

	local fadeInfo = TweenInfo.new(COMMIT_FLASH_FADE_SECONDS, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	if visual.CircleStroke ~= nil then
		visual.CircleStroke.Color = flashColor
		TweenService:Create(visual.CircleStroke, fadeInfo, { Transparency = 1 }):Play()
	end
	if visual.CircleOuter ~= nil then
		TweenService:Create(visual.CircleOuter, fadeInfo, { BackgroundTransparency = 1 }):Play()
	end
	if visual.CircleFill ~= nil then
		visual.CircleFill.BackgroundColor3 = flashColor
		visual.CircleFill.Size = UDim2.fromScale(1, 1)
		TweenService:Create(visual.CircleFill, fadeInfo, { BackgroundTransparency = 1 }):Play()
	end
	if visual.LineOutlineParts ~= nil then
		for _, p in ipairs(visual.LineOutlineParts) do
			if p.Parent ~= nil then
				p.Color = flashColor
				TweenService:Create(p, fadeInfo, { Transparency = 1 }):Play()
			end
		end
	end
	if visual.LineFillPart ~= nil and visual.LineFillPart.Parent ~= nil then
		visual.LineFillPart.Color = flashColor
		TweenService:Create(visual.LineFillPart, fadeInfo, { Transparency = 1 }):Play()
	end
	if visual.ConeOutlineParts ~= nil then
		for _, p in ipairs(visual.ConeOutlineParts) do
			if p.Parent ~= nil then
				p.Color = flashColor
				TweenService:Create(p, fadeInfo, { Transparency = 1 }):Play()
			end
		end
	end
	if visual.ConeFillParts ~= nil then
		for _, p in ipairs(visual.ConeFillParts) do
			if p.Parent ~= nil then
				p.Color = flashColor
				TweenService:Create(p, fadeInfo, { Transparency = 1 }):Play()
			end
		end
	end

	local folder = visual.RootFolder
	task.delay(COMMIT_FLASH_FADE_SECONDS + 0.04, function()
		if folder.Parent ~= nil then
			folder:Destroy()
		end
	end)
end

local function clearAllTelegraphs(): ()
	local snapshot: { ActiveTelegraphVisual } = {}
	for _, visual in pairs(_activeTelegraphs) do
		table.insert(snapshot, visual)
	end
	table.clear(_activeTelegraphs)
	for _, visual in ipairs(snapshot) do
		destroyVisualNow(visual)
	end
end

local function spawnTelegraphVisual(payload: { [string]: unknown }): ()
	local telegraphId = payload["TelegraphId"]
	if typeof(telegraphId) ~= "string" or telegraphId == "" then
		return
	end

	-- Replace any stale entry with the same ID.
	local existing = _activeTelegraphs[telegraphId]
	if existing ~= nil then
		destroyVisualNow(existing)
	end

	local rawShape = payload["Shape"]
	local shape: TelegraphShape = if rawShape == "Line" or rawShape == "Cone" or rawShape == "Circle"
		then rawShape :: TelegraphShape
		else "Circle"
	local rawThreat = payload["ThreatType"]
	local threatType: ThreatType = if rawThreat == "Unparriable" then "Unparriable" else "Parriable"

	local rawPos = payload["Position"]
	local rawCF = payload["CFrame"]
	local pos: Vector3 = if typeof(rawPos) == "Vector3"
		then rawPos :: Vector3
		elseif typeof(rawCF) == "CFrame" then (rawCF :: CFrame).Position
		else Vector3.zero
	local rawDir = payload["Direction"]
	local dirXZ = flattenXZ(
		if typeof(rawDir) == "Vector3"
			then rawDir :: Vector3
			elseif typeof(rawCF) == "CFrame" then (rawCF :: CFrame).LookVector
			else nil
	)

	local radius = if typeof(payload["Radius"]) == "number" then math.max(0.5, payload["Radius"] :: number) else 6.0
	local length = if typeof(payload["Length"]) == "number" then math.max(0.5, payload["Length"] :: number) else 12.0
	local width = if typeof(payload["Width"]) == "number" then math.max(0.5, payload["Width"] :: number) else 3.0
	local angleDeg = if typeof(payload["AngleDeg"]) == "number" then math.clamp(payload["AngleDeg"] :: number, 5, 360) else 75.0
	local duration = if typeof(payload["Duration"]) == "number" then math.max(0.05, payload["Duration"] :: number) else 0.6

	local floorY = raycastFloorY(pos, pos.Y)
	local originXZ = Vector3.new(pos.X, floorY, pos.Z)
	local outlineColor, fillColor = getThreatPalette(threatType)

	local rootFolder = Instance.new("Folder")
	rootFolder.Name = "Telegraph_" .. telegraphId
	rootFolder.Parent = getOrCreateFolder()

	local visual: ActiveTelegraphVisual = {
		Id = telegraphId,
		Shape = shape,
		ThreatType = threatType,
		RootFolder = rootFolder,
		OriginXZ = originXZ,
		DirectionXZ = dirXZ,
		FloorY = floorY,
		Radius = radius,
		Length = length,
		Width = width,
		AngleDeg = angleDeg,
		Duration = duration,
		StartedAt = os.clock(),
		Flashed = false,
		Finished = false,
		CircleOuter = nil,
		CircleStroke = nil,
		CircleFill = nil,
		LineOutlineParts = nil,
		LineFillPart = nil,
		ConeOutlineParts = nil,
		ConeFillParts = nil,
		ConeSegmentCount = 0,
	}

	if shape == "Circle" then
		local outer, stroke, fill = buildCircleVisual(rootFolder, originXZ, floorY, radius, outlineColor, fillColor)
		visual.CircleOuter = outer
		visual.CircleStroke = stroke
		visual.CircleFill = fill
	elseif shape == "Line" then
		local outlines, fillPart = buildLineVisual(rootFolder, originXZ, dirXZ, floorY, length, width, outlineColor, fillColor)
		visual.LineOutlineParts = outlines
		visual.LineFillPart = fillPart
	else
		local outlines, fills, segCount = buildConeVisual(rootFolder, originXZ, dirXZ, floorY, length, angleDeg, outlineColor, fillColor)
		visual.ConeOutlineParts = outlines
		visual.ConeFillParts = fills
		visual.ConeSegmentCount = segCount
	end

	_activeTelegraphs[telegraphId] = visual
end

local function stepTelegraphs(_dt: number): ()
	if next(_activeTelegraphs) == nil then
		return
	end

	local now = os.clock()
	for id, visual in pairs(table.clone(_activeTelegraphs)) do
		if visual.Finished or visual.RootFolder.Parent == nil then
			_activeTelegraphs[id] = nil
			continue
		end

		local elapsed = now - visual.StartedAt
		local remaining = visual.Duration - elapsed
		local progress = math.clamp(elapsed / visual.Duration, 0, 1)
		local inFlashWindow = remaining <= PARRY_FLASH_WINDOW_SECONDS

		if inFlashWindow and not visual.Flashed then
			visual.Flashed = true
			if visual.ThreatType == "Parriable" then
				SfxRouter:Play("Telegraph_Flash", nil, visual.OriginXZ)
			end
		end

		local outlineColor, fillColor = getThreatPalette(visual.ThreatType)
		local activeOutline = outlineColor
		local activeFill = fillColor
		local fillTrans = 0.68 - 0.30 * progress -- 0.68 -> 0.38

		if inFlashWindow then
			if visual.ThreatType == "Parriable" then
				-- Crisp white/gold flash telegraphing the exact Parry (F) window.
				local pulse = 0.5 + 0.5 * math.sin((now * 48))
				activeOutline = PARRIABLE_FLASH_STROKE_COLOR:Lerp(PARRIABLE_FLASH_COLOR, pulse)
				activeFill = PARRIABLE_FLASH_COLOR
				fillTrans = 0.22
			else
				-- Brighter pale Aether-violet warning (never gold/white) for must-Dash (Q) attacks.
				activeOutline = UNPARRIABLE_PULSE_COLOR
				activeFill = UNPARRIABLE_PULSE_COLOR
				fillTrans = 0.28
			end
		end

		if visual.Shape == "Circle" then
			if visual.CircleStroke ~= nil then
				visual.CircleStroke.Color = activeOutline
				visual.CircleStroke.Transparency = if inFlashWindow then 0.02 else 0.12
			end
			if visual.CircleFill ~= nil then
				local fillScale = math.max(0.05, progress)
				visual.CircleFill.Size = UDim2.fromScale(fillScale, fillScale)
				visual.CircleFill.BackgroundColor3 = activeFill
				visual.CircleFill.BackgroundTransparency = fillTrans
			end
		elseif visual.Shape == "Line" then
			local curLen = math.max(0.25, visual.Length * progress)
			local fillBase = Vector3.new(visual.OriginXZ.X, visual.FloorY + FILL_OFFSET_Y, visual.OriginXZ.Z)
			local fillBaseCF = CFrame.lookAt(fillBase, fillBase + visual.DirectionXZ, Vector3.yAxis)
			if visual.LineFillPart ~= nil and visual.LineFillPart.Parent ~= nil then
				visual.LineFillPart.Size = Vector3.new(math.max(0.2, visual.Width - BORDER_THICKNESS), 0.025, curLen)
				visual.LineFillPart.CFrame = fillBaseCF * CFrame.new(0, 0, -curLen * 0.5)
				visual.LineFillPart.Color = activeFill
				visual.LineFillPart.Transparency = fillTrans
			end
			if visual.LineOutlineParts ~= nil then
				for i = 1, math.min(4, #visual.LineOutlineParts) do
					local rail = visual.LineOutlineParts[i]
					if rail.Parent ~= nil then
						rail.Color = activeOutline
						rail.Transparency = if inFlashWindow then 0.02 else 0.12
					end
				end
			end
		else
			-- Cone
			local curLen = math.max(0.25, visual.Length * progress)
			local halfRad = math.rad(math.clamp(visual.AngleDeg, 5, 360) * 0.5)
			local segCount = math.max(1, visual.ConeSegmentCount)
			local stepAngle = (halfRad * 2) / segCount
			local fillBase = Vector3.new(visual.OriginXZ.X, visual.FloorY + FILL_OFFSET_Y, visual.OriginXZ.Z)
			local fillBaseCF = CFrame.lookAt(fillBase, fillBase + visual.DirectionXZ, Vector3.yAxis)
			if visual.ConeFillParts ~= nil then
				for i, strip in ipairs(visual.ConeFillParts) do
					if strip.Parent ~= nil then
						local a = -halfRad + (i - 0.5) * stepAngle
						local stripW = math.max(0.18, 2 * (curLen * 0.72) * math.sin(stepAngle * 0.5))
						strip.Size = Vector3.new(stripW, 0.025, curLen)
						strip.CFrame = fillBaseCF * CFrame.Angles(0, a, 0) * CFrame.new(0, 0, -curLen * 0.5)
						strip.Color = activeFill
						strip.Transparency = fillTrans
					end
				end
			end
			if visual.ConeOutlineParts ~= nil then
				for _, rail in ipairs(visual.ConeOutlineParts) do
					if rail.Parent ~= nil then
						rail.Color = activeOutline
						rail.Transparency = if inFlashWindow then 0.02 else 0.12
					end
				end
			end
		end

		-- Safety cleanup in case commit/cancel packet was dropped.
		if elapsed >= visual.Duration + 0.35 then
			destroyVisualNow(visual)
		end
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" then
		return
	end
	if eventType == "ArenaLoaded" then
		clearAllTelegraphs()
		return
	end
	if typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }

	if eventType == "TelegraphStart" then
		spawnTelegraphVisual(payload)
	elseif eventType == "TelegraphCommit" then
		local id = payload["TelegraphId"]
		if typeof(id) == "string" then
			local visual = _activeTelegraphs[id]
			if visual ~= nil then
				commitFlashVisual(visual)
			end
		end
	elseif eventType == "TelegraphCancel" then
		local id = payload["TelegraphId"]
		if typeof(id) == "string" then
			local visual = _activeTelegraphs[id]
			if visual ~= nil then
				destroyVisualNow(visual)
			end
		end
	end
end

local TelegraphRouter = {}

function TelegraphRouter:GetActiveCount(): number
	local count = 0
	for _ in pairs(_activeTelegraphs) do
		count += 1
	end
	return count
end

function TelegraphRouter:ClearAll(): ()
	clearAllTelegraphs()
end

function TelegraphRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	getOrCreateFolder()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_renderConn = RunService.RenderStepped:Connect(stepTelegraphs)
end

function TelegraphRouter:Stop(): ()
	if not _running then
		return
	end
	_running = false

	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	clearAllTelegraphs()
end

return TelegraphRouter
