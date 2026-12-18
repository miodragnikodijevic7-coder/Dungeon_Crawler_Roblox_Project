--!strict

-- Client VFX Router listening to Remotes.PresentationEvent:
--   1. Weapon swing Trail auto-toggle between TrailStart & TrailEnd attachments.
--   2. Smooth local RenderStepped projectiles from ProjectileSpawned / ProjectilePierce / ProjectileImpact / ProjectileExpired.
--   3. Colored elemental bursts, parry flashes, dodge afterimages, shield break shards, and floating damage numbers.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

type LocalProjectile = {
	Id: string,
	Part: Part,
	Direction: Vector3,
	Speed: number,
	Range: number,
	Traveled: number,
	Color: Color3,
	Radius: number,
	Finished: boolean,
}

type ActiveBeam = {
	Beam: Beam,
	Part0: Part,
	Part1: Part,
	FromEntityId: string?,
	ToEntityId: string?,
	FromPos: Vector3,
	ToPos: Vector3,
	Width: number,
	StartTime: number,
	Duration: number,
	Finished: boolean,
}

local VFX_FOLDER_NAME = "CombatVfx"
local EQUIPPED_WEAPON_NAME = "EquippedWeapon"

local DAMAGE_TYPE_COLORS: { [string]: Color3 } = {
	Fire = Color3.fromRGB(255, 110, 38),
	Water = Color3.fromRGB(64, 192, 255),
	Earth = Color3.fromRGB(205, 152, 78),
	Air = Color3.fromRGB(178, 248, 236),
	Spirit = Color3.fromRGB(196, 102, 255),
	Aether = Color3.fromRGB(90, 224, 255),
	Physical = Color3.fromRGB(242, 246, 255),
	True = Color3.fromRGB(255, 255, 255),
	Neutral = Color3.fromRGB(230, 236, 245),
}
table.freeze(DAMAGE_TYPE_COLORS)

local _running = false
local _presentationConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil
local _vfxFolder: Folder? = nil
local _trailTokensByEntityId: { [string]: number } = {}
local _trailSeq = 0
local _activeProjectiles: { [string]: LocalProjectile } = {}
local _activeBeams: { ActiveBeam } = {}

local function getOrCreateVfxFolder(): Folder
	if _vfxFolder ~= nil and _vfxFolder.Parent ~= nil then
		return _vfxFolder
	end
	local existing = Workspace:FindFirstChild(VFX_FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		_vfxFolder = existing
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = VFX_FOLDER_NAME
	folder.Parent = Workspace
	_vfxFolder = folder
	return folder
end

local function makeVfxPart(
	name: string,
	size: Vector3,
	cf: CFrame,
	color: Color3,
	transparency: number,
	shape: Enum.PartType?
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Size = size
	part.CFrame = cf
	part.Color = color
	part.Material = Enum.Material.Neon
	part.Transparency = transparency
	if shape ~= nil then
		part.Shape = shape
	end
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.Anchored = true
	part.CastShadow = false
	part.Parent = getOrCreateVfxFolder()
	return part
end

local function resolveColorFromKey(vfxKey: string?, damageType: string?, isCritical: boolean?): Color3
	if damageType ~= nil and DAMAGE_TYPE_COLORS[damageType] ~= nil then
		if isCritical and damageType == "Physical" then
			return Color3.fromRGB(255, 215, 78)
		end
		return DAMAGE_TYPE_COLORS[damageType]
	end
	if vfxKey ~= nil then
		if string.find(vfxKey, "Fire", 1, true) ~= nil or string.find(vfxKey, "Cinder", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Fire
		elseif string.find(vfxKey, "Water", 1, true) ~= nil or string.find(vfxKey, "Tidal", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Water
		elseif string.find(vfxKey, "Earth", 1, true) ~= nil or string.find(vfxKey, "Bastion", 1, true) ~= nil or string.find(vfxKey, "Ward", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Earth
		elseif string.find(vfxKey, "Air", 1, true) ~= nil or string.find(vfxKey, "Gale", 1, true) ~= nil or string.find(vfxKey, "Blink", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Air
		elseif string.find(vfxKey, "Spirit", 1, true) ~= nil or string.find(vfxKey, "Glyph", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Spirit
		elseif string.find(vfxKey, "Aether", 1, true) ~= nil or string.find(vfxKey, "Staff", 1, true) ~= nil or string.find(vfxKey, "Lance", 1, true) ~= nil or string.find(vfxKey, "Nova", 1, true) ~= nil then
			return DAMAGE_TYPE_COLORS.Aether
		end
	end
	if isCritical then
		return Color3.fromRGB(255, 215, 78)
	end
	return DAMAGE_TYPE_COLORS.Physical
end

local function findEntityModelById(entityId: string?): Model?
	if entityId == nil or entityId == "" then
		return nil
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char ~= nil and char:GetAttribute("EntityId") == entityId then
			return char
		end
	end
	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	if encounter ~= nil then
		for _, child in ipairs(encounter:GetChildren()) do
			if child:IsA("Model") and child:GetAttribute("EntityId") == entityId then
				return child
			end
		end
	end
	return nil
end

local function getEntityWorldPosition(entityId: string?): Vector3?
	local model = findEntityModelById(entityId)
	if model == nil then
		return nil
	end
	local vfxCenter = model:FindFirstChild("VfxCenter", true) or model:FindFirstChild("VfxRoot", true)
	if vfxCenter ~= nil and vfxCenter:IsA("Attachment") then
		return vfxCenter.WorldPosition
	end
	local primary = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
	if primary ~= nil and primary:IsA("BasePart") then
		return primary.Position
	end
	return nil
end

local function ensureWeaponTrail(character: Model): Trail?
	local weapon = character:FindFirstChild(EQUIPPED_WEAPON_NAME)
	if weapon == nil or not weapon:IsA("Model") then
		return nil
	end
	local primary = weapon.PrimaryPart or weapon:FindFirstChildWhichIsA("BasePart")
	if primary == nil then
		return nil
	end

	local existing = primary:FindFirstChild("CombatSwingTrail")
	if existing ~= nil and existing:IsA("Trail") then
		return existing
	end

	local trailStart = weapon:FindFirstChild("TrailStart", true)
	local trailEnd = weapon:FindFirstChild("TrailEnd", true)
	if trailStart == nil or not trailStart:IsA("Attachment") or trailEnd == nil or not trailEnd:IsA("Attachment") then
		return nil
	end

	local trail = Instance.new("Trail")
	trail.Name = "CombatSwingTrail"
	trail.Attachment0 = trailStart
	trail.Attachment1 = trailEnd
	trail.Lifetime = 0.20
	trail.MinLength = 0.05
	trail.FaceCamera = true
	trail.LightEmission = 0.85
	trail.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0.15),
		NumberSequenceKeypoint.new(0.65, 0.55),
		NumberSequenceKeypoint.new(1, 1.0),
	})
	trail.WidthScale = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1.0),
		NumberSequenceKeypoint.new(1, 0.15),
	})
	trail.Enabled = false
	trail.Parent = primary
	return trail
end

local function triggerWeaponTrail(
	entityId: string,
	windupSeconds: number,
	activeSeconds: number,
	color: Color3
): ()
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end
	local trail = ensureWeaponTrail(model)
	if trail == nil then
		return
	end

	_trailSeq += 1
	local token = _trailSeq
	_trailTokensByEntityId[entityId] = token

	task.spawn(function()
		if windupSeconds > 0.01 then
			task.wait(windupSeconds * 0.75)
		end
		if _trailTokensByEntityId[entityId] ~= token or trail.Parent == nil then
			return
		end
		trail.Color = ColorSequence.new(color, Color3.fromRGB(255, 255, 255))
		trail.Enabled = true

		task.wait(math.max(0.08, activeSeconds + 0.08))
		if _trailTokensByEntityId[entityId] == token and trail.Parent ~= nil then
			trail.Enabled = false
		end
	end)
end

local function disableWeaponTrailNow(entityId: string): ()
	_trailTokensByEntityId[entityId] = -1
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end
	local weapon = model:FindFirstChild(EQUIPPED_WEAPON_NAME)
	if weapon ~= nil then
		local trail = weapon:FindFirstChild("CombatSwingTrail", true)
		if trail ~= nil and trail:IsA("Trail") then
			trail.Enabled = false
		end
	end
end

local function spawnExpandingBurst(pos: Vector3, startRadius: number, endRadius: number, color: Color3, duration: number): ()
	local sphere = makeVfxPart(
		"ElementalBurst",
		Vector3.one * (startRadius * 2),
		CFrame.new(pos),
		color,
		0.25,
		Enum.PartType.Ball
	)
	local tween = TweenService:Create(
		sphere,
		TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{
			Size = Vector3.one * (endRadius * 2),
			Transparency = 1,
		}
	)
	tween:Play()
	tween.Completed:Connect(function()
		if sphere.Parent ~= nil then
			sphere:Destroy()
		end
	end)
end

local function spawnGroundRing(pos: Vector3, radius: number, color: Color3, duration: number): ()
	local disc = makeVfxPart(
		"ShockRing",
		Vector3.new(0.25, 1.0, 1.0),
		CFrame.new(pos) * CFrame.Angles(0, 0, math.rad(90)),
		color,
		0.2,
		Enum.PartType.Cylinder
	)
	local tween = TweenService:Create(
		disc,
		TweenInfo.new(duration, Enum.EasingStyle.Quart, Enum.EasingDirection.Out),
		{
			Size = Vector3.new(0.08, radius * 2, radius * 2),
			Transparency = 1,
		}
	)
	tween:Play()
	tween.Completed:Connect(function()
		if disc.Parent ~= nil then
			disc:Destroy()
		end
	end)
end

local function spawnParryFlash(entityId: string, isPerfect: boolean, failed: boolean): ()
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end
	local primary = model.PrimaryPart or model:FindFirstChild("HumanoidRootPart")
	if primary == nil or not primary:IsA("BasePart") then
		return
	end

	local color = if failed
		then Color3.fromRGB(235, 78, 78)
		elseif isPerfect then Color3.fromRGB(255, 224, 92)
		else Color3.fromRGB(165, 232, 255)
	local frontPos = primary.Position + primary.CFrame.LookVector * 2.2
	local shield = makeVfxPart(
		"ParryFlash",
		Vector3.new(3.2, 4.0, 0.25),
		CFrame.lookAt(frontPos, frontPos + primary.CFrame.LookVector),
		color,
		0.22,
		Enum.PartType.Block
	)

	local targetSize = if isPerfect then Vector3.new(6.8, 6.8, 0.08) else Vector3.new(4.6, 5.2, 0.1)
	local tween = TweenService:Create(
		shield,
		TweenInfo.new(if isPerfect then 0.34 else 0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{
			Size = targetSize,
			Transparency = 1,
		}
	)
	tween:Play()
	tween.Completed:Connect(function()
		if shield.Parent ~= nil then
			shield:Destroy()
		end
	end)

	if isPerfect then
		spawnExpandingBurst(frontPos, 0.8, 5.5, color, 0.30)
	end
end

local function spawnDodgeAfterimage(entityId: string, color: Color3, duration: number): ()
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end

	local ghosts: { Part } = {}
	for _, desc in ipairs(model:GetChildren()) do
		if desc:IsA("BasePart") and desc.Name ~= "HumanoidRootPart" and desc.Transparency < 0.9 then
			local ghost = makeVfxPart("Afterimage", desc.Size, desc.CFrame, color, 0.45, Enum.PartType.Block)
			table.insert(ghosts, ghost)
		end
	end

	for _, ghost in ipairs(ghosts) do
		local tween = TweenService:Create(
			ghost,
			TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{ Transparency = 1 }
		)
		tween:Play()
		tween.Completed:Connect(function()
			if ghost.Parent ~= nil then
				ghost:Destroy()
			end
		end)
	end
end

local function spawnShieldBreakShards(pos: Vector3): ()
	local color = Color3.fromRGB(95, 225, 255)
	spawnExpandingBurst(pos, 1.4, 5.5, color, 0.28)
	for i = 1, 8 do
		local angle = (i / 8) * math.pi * 2
		local outDir = Vector3.new(math.cos(angle), 0.35 + (i % 3) * 0.2, math.sin(angle)).Unit
		local shard = makeVfxPart(
			"ShieldShard",
			Vector3.new(0.65, 0.9, 0.18),
			CFrame.lookAt(pos + outDir * 1.2, pos + outDir * 3.0),
			color,
			0.15,
			Enum.PartType.Block
		)
		local tween = TweenService:Create(
			shard,
			TweenInfo.new(0.42, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{
				CFrame = CFrame.new(pos + outDir * 5.8) * CFrame.Angles(angle, angle * 1.7, 0.5),
				Size = Vector3.new(0.15, 0.2, 0.05),
				Transparency = 1,
			}
		)
		tween:Play()
		tween.Completed:Connect(function()
			if shard.Parent ~= nil then
				shard:Destroy()
			end
		end)
	end
end

local function spawnFloatingPopup(worldPos: Vector3, text: string, color: Color3, isLarge: boolean): ()
	local jitter = Vector3.new((math.random() - 0.5) * 2.0, 1.8 + math.random() * 0.8, (math.random() - 0.5) * 2.0)
	local startPos = worldPos + jitter

	local anchor = makeVfxPart("DamageNumberAnchor", Vector3.new(0.2, 0.2, 0.2), CFrame.new(startPos), color, 1, Enum.PartType.Block)

	local bb = Instance.new("BillboardGui")
	bb.Size = UDim2.fromOffset(if isLarge then 140 else 110, if isLarge then 40 else 30)
	bb.AlwaysOnTop = true
	bb.MaxDistance = 120
	bb.Adornee = anchor
	bb.Parent = anchor

	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.GothamBlack
	label.Text = text
	label.TextColor3 = color
	label.TextStrokeColor3 = Color3.fromRGB(12, 14, 18)
	label.TextStrokeTransparency = 0.25
	label.TextSize = if isLarge then 26 else 20
	label.Parent = bb

	local moveTween = TweenService:Create(
		anchor,
		TweenInfo.new(0.75, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ CFrame = CFrame.new(startPos + Vector3.new(0, 3.4, 0)) }
	)
	local fadeTween = TweenService:Create(
		label,
		TweenInfo.new(0.75, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
		{ TextTransparency = 1, TextStrokeTransparency = 1 }
	)

	moveTween:Play()
	fadeTween:Play()
	moveTween.Completed:Connect(function()
		if anchor.Parent ~= nil then
			anchor:Destroy()
		end
	end)
end

local function spawnLocalProjectile(payload: { [string]: unknown }): ()
	local projId = payload["ProjectileId"]
	local origin = payload["Origin"]
	local direction = payload["Direction"]
	if typeof(projId) ~= "string" or typeof(origin) ~= "Vector3" or typeof(direction) ~= "Vector3" then
		return
	end
	if (direction :: Vector3).Magnitude < 1e-4 then
		return
	end

	local dirUnit = (direction :: Vector3).Unit
	local speed = if typeof(payload["Speed"]) == "number" then payload["Speed"] :: number else 60
	local range = if typeof(payload["Range"]) == "number" then payload["Range"] :: number else 30
	local radius = if typeof(payload["Radius"]) == "number" then payload["Radius"] :: number else 1.5
	local vfxKey = if typeof(payload["VfxKey"]) == "string" then payload["VfxKey"] :: string else nil
	local color = resolveColorFromKey(vfxKey, nil, false)

	local isLance = vfxKey ~= nil and string.find(vfxKey, "Lance", 1, true) ~= nil
	local isOrb = vfxKey ~= nil and string.find(vfxKey, "Orb", 1, true) ~= nil

	local size: Vector3
	local shape: Enum.PartType
	if isLance then
		size = Vector3.new(0.55, 0.55, 4.2)
		shape = Enum.PartType.Block
	elseif isOrb then
		local diam = math.clamp(radius * 0.9, 1.6, 3.6)
		size = Vector3.new(diam, diam, diam)
		shape = Enum.PartType.Ball
	else
		size = Vector3.new(0.85, 0.85, 2.2)
		shape = Enum.PartType.Ball
	end

	local startCF = CFrame.lookAt(origin :: Vector3, (origin :: Vector3) + dirUnit)
	local part = makeVfxPart("LocalProjectile_" .. projId, size, startCF, color, 0.08, shape)

	local light = Instance.new("PointLight")
	light.Color = color
	light.Brightness = 2.2
	light.Range = math.clamp(radius * 4, 8, 18)
	light.Parent = part

	local att0 = Instance.new("Attachment")
	att0.Position = Vector3.new(0, size.Y * 0.45, 0)
	att0.Parent = part

	local att1 = Instance.new("Attachment")
	att1.Position = Vector3.new(0, -size.Y * 0.45, 0)
	att1.Parent = part

	local trail = Instance.new("Trail")
	trail.Attachment0 = att0
	trail.Attachment1 = att1
	trail.Color = ColorSequence.new(color, Color3.fromRGB(255, 255, 255))
	trail.Lifetime = 0.22
	trail.FaceCamera = true
	trail.LightEmission = 0.9
	trail.Transparency = NumberSequence.new(0.15, 1)
	trail.WidthScale = NumberSequence.new(1, 0.1)
	trail.Parent = part

	-- Subtle muzzle flash at launch point.
	spawnExpandingBurst(origin :: Vector3, 0.35, math.clamp(radius * 0.8, 1.0, 2.4), color, 0.16)

	_activeProjectiles[projId] = {
		Id = projId,
		Part = part,
		Direction = dirUnit,
		Speed = speed,
		Range = range,
		Traveled = 0,
		Color = color,
		Radius = radius,
		Finished = false,
	}
end

local function destroyLocalProjectile(projId: string, impactPos: Vector3?, burstOnDestroy: boolean): ()
	local proj = _activeProjectiles[projId]
	if proj == nil then
		if burstOnDestroy and impactPos ~= nil then
			spawnExpandingBurst(impactPos, 0.5, 3.0, DAMAGE_TYPE_COLORS.Aether, 0.24)
		end
		return
	end
	_activeProjectiles[projId] = nil
	proj.Finished = true

	local finalPos = impactPos or proj.Part.Position
	if burstOnDestroy then
		spawnExpandingBurst(finalPos, 0.5, math.clamp(proj.Radius * 1.4, 2.2, 5.2), proj.Color, 0.26)
	end

	-- Keep trail alive briefly before cleanup.
	proj.Part.Transparency = 1
	local light = proj.Part:FindFirstChildOfClass("PointLight")
	if light ~= nil then
		light.Enabled = false
	end
	task.delay(0.24, function()
		if proj.Part.Parent ~= nil then
			proj.Part:Destroy()
		end
	end)
end

local function resolveCueColor(
	colorVal: unknown,
	elementVal: unknown,
	vfxKey: string?,
	fallbackColor: Color3?
): Color3
	if typeof(colorVal) == "Color3" then
		return colorVal :: Color3
	end
	if typeof(elementVal) == "string" and DAMAGE_TYPE_COLORS[elementVal] ~= nil then
		return DAMAGE_TYPE_COLORS[elementVal]
	end
	if vfxKey ~= nil then
		return resolveColorFromKey(vfxKey, nil, false)
	end
	return fallbackColor or DAMAGE_TYPE_COLORS.Aether
end

local function destroyBeam(entry: ActiveBeam): ()
	if entry.Finished then
		return
	end
	entry.Finished = true
	if entry.Beam.Parent ~= nil then
		entry.Beam:Destroy()
	end
	if entry.Part0.Parent ~= nil then
		entry.Part0:Destroy()
	end
	if entry.Part1.Parent ~= nil then
		entry.Part1:Destroy()
	end
end

local function clearAllBeams(): ()
	local snapshot = table.clone(_activeBeams)
	table.clear(_activeBeams)
	for _, entry in ipairs(snapshot) do
		destroyBeam(entry)
	end
end

local function spawnLiveBeam(
	fromEntityId: string?,
	fromPos: Vector3?,
	toEntityId: string?,
	toPos: Vector3?,
	width: number,
	color: Color3,
	duration: number
): ()
	local resolvedFrom = getEntityWorldPosition(fromEntityId) or fromPos
	local resolvedTo = getEntityWorldPosition(toEntityId) or toPos
	if resolvedFrom == nil or resolvedTo == nil then
		return
	end

	local part0 = makeVfxPart("BeamAnchor0", Vector3.new(0.2, 0.2, 0.2), CFrame.new(resolvedFrom), color, 1, Enum.PartType.Block)
	local part1 = makeVfxPart("BeamAnchor1", Vector3.new(0.2, 0.2, 0.2), CFrame.new(resolvedTo), color, 1, Enum.PartType.Block)

	local att0 = Instance.new("Attachment")
	att0.Name = "BeamAtt0"
	att0.Parent = part0

	local att1 = Instance.new("Attachment")
	att1.Name = "BeamAtt1"
	att1.Parent = part1

	local safeWidth = math.max(0.12, width)
	local beam = Instance.new("Beam")
	beam.Name = "CombatCueBeam"
	beam.Attachment0 = att0
	beam.Attachment1 = att1
	beam.Width0 = safeWidth
	beam.Width1 = safeWidth
	beam.Color = ColorSequence.new(color, Color3.fromRGB(255, 255, 255))
	beam.FaceCamera = true
	beam.LightEmission = 1
	beam.LightInfluence = 0
	beam.Segments = 6
	beam.Transparency = NumberSequence.new(0.12)
	beam.Parent = part0

	table.insert(_activeBeams, {
		Beam = beam,
		Part0 = part0,
		Part1 = part1,
		FromEntityId = fromEntityId,
		ToEntityId = toEntityId,
		FromPos = resolvedFrom,
		ToPos = resolvedTo,
		Width = safeWidth,
		StartTime = os.clock(),
		Duration = math.max(0.05, duration),
		Finished = false,
	})
end

local function handleVfxCue(payload: { [string]: unknown }, vfxKey: string?): ()
	local cueType = payload["CueType"]
	if typeof(cueType) ~= "string" or cueType == "" then
		return
	end

	local color = resolveCueColor(payload["Color"], payload["Element"], vfxKey, DAMAGE_TYPE_COLORS.Aether)

	if cueType == "Burst" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local pos = if typeof(payload["Position"]) == "Vector3"
			then payload["Position"] :: Vector3
			else getEntityWorldPosition(entityId)
		if pos == nil then
			return
		end

		local radius = if typeof(payload["Radius"]) == "number" then math.max(0.5, payload["Radius"] :: number) else 6.0
		local duration = if typeof(payload["Duration"]) == "number"
			then math.max(0.08, payload["Duration"] :: number)
			else 0.38
		local startRadius = math.clamp(radius * 0.12, 0.35, 2.0)

		spawnExpandingBurst(pos, startRadius, radius, color, duration)
		if payload["Ring"] == true then
			local ringRadius = if typeof(payload["RingRadius"]) == "number"
				then math.max(0.5, payload["RingRadius"] :: number)
				else (radius * 1.04)
			local ringColor = resolveCueColor(payload["RingColor"], payload["RingElement"], nil, color)
			spawnGroundRing(pos, ringRadius, ringColor, duration + 0.05)
		end
	elseif cueType == "Ring" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local pos = if typeof(payload["Position"]) == "Vector3"
			then payload["Position"] :: Vector3
			else getEntityWorldPosition(entityId)
		if pos == nil then
			return
		end

		local radius = if typeof(payload["Radius"]) == "number" then math.max(0.5, payload["Radius"] :: number) else 6.0
		local duration = if typeof(payload["Duration"]) == "number"
			then math.max(0.08, payload["Duration"] :: number)
			else 0.36
		spawnGroundRing(pos, radius, color, duration)
	elseif cueType == "Swap" then
		local fromEntityId = if typeof(payload["FromEntityId"]) == "string"
			then payload["FromEntityId"] :: string
			elseif typeof(payload["EntityAId"]) == "string" then payload["EntityAId"] :: string
			else nil
		local toEntityId = if typeof(payload["ToEntityId"]) == "string"
			then payload["ToEntityId"] :: string
			elseif typeof(payload["EntityBId"]) == "string" then payload["EntityBId"] :: string
			else nil
		local fromPos = if typeof(payload["FromPos"]) == "Vector3"
			then payload["FromPos"] :: Vector3
			else getEntityWorldPosition(fromEntityId)
		local toPos = if typeof(payload["ToPos"]) == "Vector3"
			then payload["ToPos"] :: Vector3
			else getEntityWorldPosition(toEntityId)
		local duration = if typeof(payload["Duration"]) == "number"
			then math.max(0.10, payload["Duration"] :: number)
			else 0.32

		if fromPos ~= nil then
			spawnExpandingBurst(fromPos, 0.6, 4.2, color, duration)
			spawnGroundRing(fromPos, 4.6, color, duration + 0.04)
		end
		if toPos ~= nil then
			spawnExpandingBurst(toPos, 0.6, 4.2, color, duration)
			spawnGroundRing(toPos, 4.6, color, duration + 0.04)
		end
		if fromPos ~= nil and toPos ~= nil and (toPos - fromPos).Magnitude > 0.25 then
			spawnLiveBeam(nil, fromPos, nil, toPos, 0.9, color, math.min(0.26, duration))
		end
	elseif cueType == "Beam" then
		local fromEntityId = if typeof(payload["FromEntityId"]) == "string"
			then payload["FromEntityId"] :: string
			else nil
		local toEntityId = if typeof(payload["ToEntityId"]) == "string"
			then payload["ToEntityId"] :: string
			else nil
		local fromPos = if typeof(payload["FromPos"]) == "Vector3" then payload["FromPos"] :: Vector3 else nil
		local toPos = if typeof(payload["ToPos"]) == "Vector3" then payload["ToPos"] :: Vector3 else nil
		local width = if typeof(payload["Width"]) == "number" then payload["Width"] :: number else 1.2
		local duration = if typeof(payload["Duration"]) == "number" then payload["Duration"] :: number else 0.45

		spawnLiveBeam(fromEntityId, fromPos, toEntityId, toPos, width, color, duration)
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(eventType) ~= "string" or typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }
	local vfxKey = if typeof(payload["VfxKey"]) == "string" then payload["VfxKey"] :: string else nil

	if eventType == "WeaponM1" or eventType == "WeaponCritical" or eventType == "WeaponM2" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else 0.12
			local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else 0.12
			local isCrit = eventType == "WeaponCritical" or payload["IsCritical"] == true
			local color = resolveColorFromKey(vfxKey, nil, isCrit)
			triggerWeaponTrail(entityId, windup, active, color)

			if isCrit or eventType == "WeaponM2" then
				local pos = getEntityWorldPosition(entityId)
				if pos ~= nil then
					task.delay(windup, function()
						if _running then
							spawnGroundRing(pos - Vector3.new(0, 2.2, 0), if isCrit then 6.5 else 5.5, color, 0.30)
						end
					end)
				end
			end
		end
	elseif eventType == "MeleeSwingStopped" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			disableWeaponTrailNow(entityId)
		end
	elseif eventType == "ProjectileSpawned" then
		spawnLocalProjectile(payload)
	elseif eventType == "ProjectilePierce" then
		local pos = payload["Position"]
		if typeof(pos) == "Vector3" then
			spawnExpandingBurst(pos :: Vector3, 0.4, 2.4, resolveColorFromKey(vfxKey, "Aether", false), 0.20)
		end
	elseif eventType == "ProjectileImpact" then
		local projId = payload["ProjectileId"]
		local pos = if typeof(payload["Position"]) == "Vector3" then payload["Position"] :: Vector3 else nil
		if typeof(projId) == "string" then
			destroyLocalProjectile(projId, pos, true)
		elseif pos ~= nil then
			spawnExpandingBurst(pos, 0.5, 3.0, resolveColorFromKey(vfxKey, "Aether", false), 0.25)
		end
	elseif eventType == "ProjectileExpired" then
		local projId = payload["ProjectileId"]
		local pos = if typeof(payload["Position"]) == "Vector3" then payload["Position"] :: Vector3 else nil
		if typeof(projId) == "string" then
			destroyLocalProjectile(projId, pos, false)
		end
	elseif eventType == "DamageApplied" then
		local targetId = if typeof(payload["TargetId"]) == "string" then payload["TargetId"] :: string else nil
		local amount = if typeof(payload["Amount"]) == "number" then payload["Amount"] :: number else 0
		local damageType = if typeof(payload["DamageType"]) == "string" then payload["DamageType"] :: string else "Physical"
		local isCrit = payload["IsCritical"] == true
		local pos = getEntityWorldPosition(targetId)
		if pos ~= nil then
			local color = resolveColorFromKey(vfxKey, damageType, isCrit)
			local rounded = math.max(1, math.floor(amount + 0.5))
			local labelText = if isCrit then string.format("%d!", rounded) else tostring(rounded)
			spawnFloatingPopup(pos, labelText, color, isCrit)
			spawnExpandingBurst(pos, 0.35, if isCrit then 3.4 else 1.9, color, 0.20)
		end
	elseif eventType == "DamageDodged" then
		local targetId = if typeof(payload["TargetId"]) == "string" then payload["TargetId"] :: string else nil
		if targetId ~= nil then
			spawnDodgeAfterimage(targetId, DAMAGE_TYPE_COLORS.Air, 0.32)
			local pos = getEntityWorldPosition(targetId)
			if pos ~= nil then
				spawnFloatingPopup(pos, "DODGED", DAMAGE_TYPE_COLORS.Air, false)
			end
		end
	elseif eventType == "DashStart" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local isBlink = payload["IsBlink"] == true or payload["DashMode"] == "PhaseBlink"
		if entityId ~= nil then
			local color = if isBlink then DAMAGE_TYPE_COLORS.Air else Color3.fromRGB(165, 200, 235)
			spawnDodgeAfterimage(entityId, color, if isBlink then 0.42 else 0.28)
			if isBlink then
				local pos = getEntityWorldPosition(entityId)
				if pos ~= nil then
					spawnExpandingBurst(pos, 0.6, 3.8, color, 0.26)
				end
			end
		end
	elseif eventType == "ParryStart" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		if entityId ~= nil then
			spawnParryFlash(entityId, false, false)
		end
	elseif eventType == "ParrySuccess" then
		local defenderId = if typeof(payload["DefenderId"]) == "string" then payload["DefenderId"] :: string else nil
		local isPerfect = payload["IsPerfect"] == true
		if defenderId ~= nil then
			spawnParryFlash(defenderId, isPerfect, false)
			local pos = getEntityWorldPosition(defenderId)
			if pos ~= nil then
				spawnFloatingPopup(
					pos,
					if isPerfect then "PERFECT PARRY!" else "PARRIED",
					if isPerfect then Color3.fromRGB(255, 224, 92) else Color3.fromRGB(165, 235, 255),
					isPerfect
				)
			end
		end
	elseif eventType == "ParryFail" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		if entityId ~= nil then
			spawnParryFlash(entityId, false, true)
		end
	elseif eventType == "ShieldGranted" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local pos = getEntityWorldPosition(entityId)
		if pos ~= nil then
			spawnExpandingBurst(pos, 1.5, 3.4, Color3.fromRGB(95, 225, 255), 0.30)
		end
	elseif eventType == "ShieldBreak" then
		local targetId = if typeof(payload["TargetId"]) == "string" then payload["TargetId"] :: string else nil
		local pos = getEntityWorldPosition(targetId)
		if pos ~= nil then
			spawnShieldBreakShards(pos)
			spawnFloatingPopup(pos, "SHIELD BREAK!", Color3.fromRGB(95, 225, 255), true)
		end
	elseif eventType == "PoiseBreak" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		if entityId ~= nil then
			disableWeaponTrailNow(entityId)
			local pos = getEntityWorldPosition(entityId)
			if pos ~= nil then
				spawnGroundRing(pos - Vector3.new(0, 2.0, 0), 7.5, Color3.fromRGB(255, 196, 66), 0.38)
				spawnFloatingPopup(pos, "STAGGER!", Color3.fromRGB(255, 206, 72), true)
			end
		end
	elseif eventType == "EntityHealed" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local healed = if typeof(payload["Healed"]) == "number" then payload["Healed"] :: number else 0
		local pos = getEntityWorldPosition(entityId)
		if pos ~= nil and healed > 0 then
			spawnGroundRing(pos - Vector3.new(0, 2.2, 0), 4.0, Color3.fromRGB(88, 238, 138), 0.35)
			spawnFloatingPopup(pos, string.format("+%d", math.floor(healed + 0.5)), Color3.fromRGB(88, 238, 138), false)
		end
	elseif eventType == "VfxCue" then
		handleVfxCue(payload, vfxKey)
	elseif eventType == "ArenaLoaded" then
		clearAllBeams()
	elseif eventType == "ScrollCast" then
		local entityId = if typeof(payload["EntityId"]) == "string" then payload["EntityId"] :: string else nil
		local casterPos = getEntityWorldPosition(entityId)
		if casterPos ~= nil then
			local color = resolveColorFromKey(vfxKey, nil, false)
			spawnExpandingBurst(casterPos, 0.5, 2.6, color, 0.24)
		end
	elseif eventType == "EntityKilled" then
		local victimId = if typeof(payload["VictimId"]) == "string" then payload["VictimId"] :: string else nil
		if victimId ~= nil then
			disableWeaponTrailNow(victimId)
			local pos = getEntityWorldPosition(victimId)
			if pos ~= nil then
				spawnExpandingBurst(pos, 1.0, 5.2, Color3.fromRGB(255, 120, 90), 0.36)
			end
		end
	end
end

local function stepLocalVisuals(dt: number): ()
	if dt <= 0 then
		return
	end
	for projId, proj in pairs(_activeProjectiles) do
		if proj.Finished or proj.Part.Parent == nil then
			_activeProjectiles[projId] = nil
			continue
		end

		local stepDist = proj.Speed * dt
		proj.Traveled += stepDist
		local nextPos = proj.Part.Position + proj.Direction * stepDist
		proj.Part.CFrame = CFrame.lookAt(nextPos, nextPos + proj.Direction)

		-- Failsafe cleanup in case ProjectileExpired packet was missed or delayed.
		if proj.Traveled >= proj.Range + 4.0 then
			destroyLocalProjectile(projId, nextPos, false)
		end
	end

	if #_activeBeams > 0 then
		local now = os.clock()
		for i = #_activeBeams, 1, -1 do
			local entry = _activeBeams[i]
			local elapsed = now - entry.StartTime
			if entry.Finished or elapsed >= entry.Duration or entry.Part0.Parent == nil or entry.Part1.Parent == nil then
				destroyBeam(entry)
				table.remove(_activeBeams, i)
			else
				local latestFrom = getEntityWorldPosition(entry.FromEntityId) or entry.FromPos
				local latestTo = getEntityWorldPosition(entry.ToEntityId) or entry.ToPos
				entry.FromPos = latestFrom
				entry.ToPos = latestTo
				entry.Part0.CFrame = CFrame.new(latestFrom)
				entry.Part1.CFrame = CFrame.new(latestTo)

				local alpha = math.clamp(elapsed / entry.Duration, 0, 1)
				if alpha > 0.65 then
					local fade = math.clamp((alpha - 0.65) / 0.35, 0, 1)
					entry.Beam.Transparency = NumberSequence.new(0.12 + 0.88 * fade)
					local shrunkWidth = entry.Width * (1 - fade * 0.55)
					entry.Beam.Width0 = shrunkWidth
					entry.Beam.Width1 = shrunkWidth
				end
			end
		end
	end
end

local VfxRouter = {}

function VfxRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	getOrCreateVfxFolder()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_renderConn = RunService.RenderStepped:Connect(stepLocalVisuals)
end

function VfxRouter:Stop(): ()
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
	for projId in pairs(table.clone(_activeProjectiles)) do
		destroyLocalProjectile(projId, nil, false)
	end
	clearAllBeams()
	table.clear(_trailTokensByEntityId)
end

return VfxRouter
