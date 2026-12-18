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

local AnimationRouter = require(script.Parent.AnimationRouter)

type ArcSegment = {
	Part: Part,
	LocalOffset: CFrame,
}

type LocalProjectile = {
	Id: string,
	Part: Part,
	Parts: { Part },
	BaseTransparencies: { number },
	ArcSegments: { ArcSegment },
	Trails: { Trail },
	Light: PointLight?,
	BaseLightBrightness: number,
	Direction: Vector3,
	Speed: number,
	Range: number,
	Traveled: number,
	Elapsed: number,
	LifetimeSeconds: number?,
	FadeStartSeconds: number?,
	VisualStyle: string?,
	Color: Color3,
	Radius: number,
	Finished: boolean,
}

type ActiveChargeVfx = {
	EntityId: string,
	IsLocal: boolean,
	StartedAt: number,
	MaxChargeSeconds: number,
	ColorStart: Color3,
	ColorMax: Color3,
	Highlights: { Highlight },
	GaugeAnchor: Part?,
	GaugeFill: Frame?,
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
local EQUIPPED_WEAPON_L_NAME = "EquippedWeapon_L"
local DEFAULT_CHARGE_COLOR_START = Color3.fromRGB(190, 220, 255)
local DEFAULT_CHARGE_COLOR_MAX = Color3.fromRGB(255, 204, 86)
local HIT_FLASH_DURATION_SECONDS = 0.10
local HIT_FLASH_HIGHLIGHT_NAME = "CombatHitFlashHighlight"
local HITSTOP_LIGHT_SECONDS = 0.035
local HITSTOP_HEAVY_SECONDS = 0.055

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
local _stateSyncConn: RBXScriptConnection? = nil
local _renderConn: RBXScriptConnection? = nil
local _vfxFolder: Folder? = nil
local _localEntityId: string? = nil
local _trailTokensByKey: { [string]: number } = {}
local _trailSeq = 0
local _activeProjectiles: { [string]: LocalProjectile } = {}
local _activeBeams: { ActiveBeam } = {}
local _activeChargesByEntityId: { [string]: ActiveChargeVfx } = {}
local _hitFlashByEntityId: { [string]: { Highlight: Highlight, Token: number } } = {}
local _hitFlashSeq = 0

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

local function ensureWeaponTrailForHand(character: Model, hand: "Right" | "Left"): Trail?
	local weaponName = if hand == "Left" then EQUIPPED_WEAPON_L_NAME else EQUIPPED_WEAPON_NAME
	local weapon = character:FindFirstChild(weaponName)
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

local function triggerSingleHandTrail(
	entityId: string,
	hand: "Right" | "Left",
	windupSeconds: number,
	activeSeconds: number,
	color: Color3
): ()
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end
	local trail = ensureWeaponTrailForHand(model, hand)
	if trail == nil then
		return
	end

	_trailSeq += 1
	local token = _trailSeq
	local tokenKey = entityId .. "_" .. hand
	_trailTokensByKey[tokenKey] = token

	task.spawn(function()
		if windupSeconds > 0.01 then
			task.wait(windupSeconds * 0.75)
		end
		if _trailTokensByKey[tokenKey] ~= token or trail.Parent == nil then
			return
		end
		trail.Color = ColorSequence.new(color, Color3.fromRGB(255, 255, 255))
		trail.Enabled = true

		task.wait(math.max(0.08, activeSeconds + 0.08))
		if _trailTokensByKey[tokenKey] == token and trail.Parent ~= nil then
			trail.Enabled = false
		end
	end)
end

local function triggerWeaponTrail(
	entityId: string,
	windupSeconds: number,
	activeSeconds: number,
	color: Color3,
	activeHand: string?
): ()
	local hand = activeHand or "Right"
	if hand == "Left" then
		triggerSingleHandTrail(entityId, "Left", windupSeconds, activeSeconds, color)
	elseif hand == "Both" then
		triggerSingleHandTrail(entityId, "Right", windupSeconds, activeSeconds, color)
		triggerSingleHandTrail(entityId, "Left", windupSeconds, activeSeconds, color)
	else
		triggerSingleHandTrail(entityId, "Right", windupSeconds, activeSeconds, color)
	end
end

local function disableWeaponTrailNow(entityId: string): ()
	_trailTokensByKey[entityId .. "_Right"] = -1
	_trailTokensByKey[entityId .. "_Left"] = -1
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end
	for _, weaponName in ipairs({ EQUIPPED_WEAPON_NAME, EQUIPPED_WEAPON_L_NAME }) do
		local weapon = model:FindFirstChild(weaponName)
		if weapon ~= nil then
			local trail = weapon:FindFirstChild("CombatSwingTrail", true)
			if trail ~= nil and trail:IsA("Trail") then
				trail.Enabled = false
			end
		end
	end
end

local function clearChargeVfx(entityId: string): ()
	local charge = _activeChargesByEntityId[entityId]
	if charge == nil then
		return
	end
	_activeChargesByEntityId[entityId] = nil

	for _, hl in ipairs(charge.Highlights) do
		if hl.Parent ~= nil then
			hl:Destroy()
		end
	end
	if charge.GaugeAnchor ~= nil and charge.GaugeAnchor.Parent ~= nil then
		charge.GaugeAnchor:Destroy()
	end
end

local function startChargeVfx(entityId: string, payload: { [string]: unknown }): ()
	clearChargeVfx(entityId)
	local model = findEntityModelById(entityId)
	if model == nil then
		return
	end

	local maxCharge = if typeof(payload["MaxChargeSeconds"]) == "number"
		then math.max(0.1, payload["MaxChargeSeconds"] :: number)
		else 0.85
	local colorStart = if typeof(payload["ChargeColorStart"]) == "Color3"
		then payload["ChargeColorStart"] :: Color3
		else DEFAULT_CHARGE_COLOR_START
	local colorMax = if typeof(payload["ChargeColorMax"]) == "Color3"
		then payload["ChargeColorMax"] :: Color3
		else DEFAULT_CHARGE_COLOR_MAX

	local highlights: { Highlight } = {}
	for _, weaponName in ipairs({ EQUIPPED_WEAPON_NAME, EQUIPPED_WEAPON_L_NAME }) do
		local weapon = model:FindFirstChild(weaponName)
		if weapon ~= nil and weapon:IsA("Model") then
			local hl = Instance.new("Highlight")
			hl.Name = "CombatChargeHighlight"
			hl.Adornee = weapon
			hl.DepthMode = Enum.HighlightDepthMode.Occluded
			hl.FillColor = colorStart
			hl.OutlineColor = colorStart
			hl.FillTransparency = 1.0
			hl.OutlineTransparency = 0.25
			hl.Parent = weapon
			table.insert(highlights, hl)
		end
	end

	local localPlayer = Players.LocalPlayer
	local isLocal = localPlayer ~= nil and localPlayer.Character == model
	local gaugeAnchor: Part? = nil
	local gaugeFill: Frame? = nil

	if isLocal then
		local hrp = model:FindFirstChild("HumanoidRootPart")
		local anchorPos = if hrp ~= nil and hrp:IsA("BasePart")
			then (hrp.Position - Vector3.new(0, 2.75, 0))
			else (model:GetPivot().Position - Vector3.new(0, 2.75, 0))
		local anchor = makeVfxPart(
			"FootChargeGauge_" .. entityId,
			Vector3.new(0.2, 0.2, 0.2),
			CFrame.new(anchorPos),
			colorStart,
			1.0,
			Enum.PartType.Block
		)

		local bb = Instance.new("BillboardGui")
		bb.Name = "ChargeGaugeGui"
		bb.Size = UDim2.fromOffset(78, 9)
		bb.AlwaysOnTop = true
		bb.LightInfluence = 0
		bb.Adornee = anchor
		bb.Parent = anchor

		local track = Instance.new("Frame")
		track.Name = "Track"
		track.Size = UDim2.fromScale(1, 1)
		track.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
		track.BackgroundTransparency = 0.25
		track.BorderSizePixel = 0
		track.Parent = bb

		local trackCorner = Instance.new("UICorner")
		trackCorner.CornerRadius = UDim.new(1, 0)
		trackCorner.Parent = track

		local trackStroke = Instance.new("UIStroke")
		trackStroke.Color = Color3.fromRGB(220, 226, 236)
		trackStroke.Transparency = 0.45
		trackStroke.Thickness = 1
		trackStroke.Parent = track

		local fill = Instance.new("Frame")
		fill.Name = "Fill"
		fill.Size = UDim2.fromScale(0, 1)
		fill.BackgroundColor3 = colorStart
		fill.BorderSizePixel = 0
		fill.Parent = track

		local fillCorner = Instance.new("UICorner")
		fillCorner.CornerRadius = UDim.new(1, 0)
		fillCorner.Parent = fill

		gaugeAnchor = anchor
		gaugeFill = fill
	end

	_activeChargesByEntityId[entityId] = {
		EntityId = entityId,
		IsLocal = isLocal,
		StartedAt = os.clock(),
		MaxChargeSeconds = maxCharge,
		ColorStart = colorStart,
		ColorMax = colorMax,
		Highlights = highlights,
		GaugeAnchor = gaugeAnchor,
		GaugeFill = gaugeFill,
	}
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

local function resolveLocalEntityId(): string?
	if _localEntityId ~= nil and _localEntityId ~= "" then
		return _localEntityId
	end
	local localPlayer = Players.LocalPlayer
	local char = if localPlayer ~= nil then localPlayer.Character else nil
	if char ~= nil then
		local rawId = char:GetAttribute("EntityId")
		if typeof(rawId) == "string" and rawId ~= "" then
			_localEntityId = rawId
			return rawId
		end
	end
	return nil
end

local function isMonsterModel(model: Model): boolean
	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	return encounter ~= nil and model:IsDescendantOf(encounter)
end

local function clearEnemyHitFlash(entityId: string): ()
	local entry = _hitFlashByEntityId[entityId]
	if entry == nil then
		return
	end
	_hitFlashByEntityId[entityId] = nil
	if entry.Highlight.Parent ~= nil then
		entry.Highlight:Destroy()
	end
end

-- Crisp 0.10s white Highlight flash on enemies without clobbering weapon CombatChargeHighlight.
local function triggerEnemyHitFlash(entityId: string): ()
	local model = findEntityModelById(entityId)
	if model == nil or not isMonsterModel(model) then
		return
	end

	_hitFlashSeq += 1
	local token = _hitFlashSeq
	local existing = _hitFlashByEntityId[entityId]
	local hl: Highlight
	if existing ~= nil and existing.Highlight.Parent ~= nil then
		hl = existing.Highlight
		existing.Token = token
	else
		hl = Instance.new("Highlight")
		hl.Name = HIT_FLASH_HIGHLIGHT_NAME
		hl.Adornee = model
		hl.DepthMode = Enum.HighlightDepthMode.Occluded
		hl.Parent = model
		_hitFlashByEntityId[entityId] = {
			Highlight = hl,
			Token = token,
		}
	end

	hl.FillColor = Color3.fromRGB(255, 255, 255)
	hl.FillTransparency = 0.25
	hl.OutlineColor = Color3.fromRGB(255, 255, 255)
	hl.OutlineTransparency = 0.1

	task.delay(HIT_FLASH_DURATION_SECONDS, function()
		local current = _hitFlashByEntityId[entityId]
		if current ~= nil and current.Token == token then
			clearEnemyHitFlash(entityId)
		end
	end)
end

local function spawnParrySparkBurst(originPos: Vector3, isPerfect: boolean): ()
	local sparkCount = if isPerfect then 12 else 8
	local goldColor = Color3.fromRGB(255, 224, 96)
	local whiteColor = Color3.fromRGB(255, 252, 232)
	local maxDist = if isPerfect then 6.2 else 4.2
	local duration = if isPerfect then 0.28 else 0.22

	for i = 1, sparkCount do
		local azimuth = ((i - 1) / sparkCount) * (math.pi * 2) + (math.random() - 0.5) * 0.25
		local elev = ((i % 3) - 1) * 0.35 + (math.random() - 0.5) * 0.25
		local dir = Vector3.new(math.cos(azimuth), elev, math.sin(azimuth)).Unit
		local startPos = originPos + dir * 0.5
		local endPos = originPos + dir * (maxDist * (0.75 + math.random() * 0.4))
		local sparkColor = if i % 2 == 0 then whiteColor else goldColor
		local streakLen = if isPerfect then 2.1 else 1.4
		local streak = makeVfxPart(
			"ParrySpark",
			Vector3.new(0.14, 0.14, streakLen),
			CFrame.lookAt(startPos, startPos + dir),
			sparkColor,
			0.04,
			Enum.PartType.Block
		)
		local tween = TweenService:Create(
			streak,
			TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{
				CFrame = CFrame.lookAt(endPos, endPos + dir),
				Size = Vector3.new(0.04, 0.04, 0.25),
				Transparency = 1,
			}
		)
		tween:Play()
		tween.Completed:Connect(function()
			if streak.Parent ~= nil then
				streak:Destroy()
			end
		end)
	end
end

local function spawnParryFlash(entityId: string, isPerfect: boolean, failed: boolean, isSuccess: boolean?): ()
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

	if isSuccess == true then
		spawnGroundRing(frontPos, if isPerfect then 5.8 else 4.2, color, if isPerfect then 0.32 else 0.24)
		spawnParrySparkBurst(frontPos, isPerfect)
	end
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
	local widthVal = if typeof(payload["Width"]) == "number" then payload["Width"] :: number else nil
	local rawLifetime = payload["LifetimeSeconds"] or payload["MaxLifetime"]
	local lifetimeSeconds = if typeof(rawLifetime) == "number" and rawLifetime > 0 then rawLifetime :: number else nil
	local fadeStartSeconds = if typeof(payload["FadeStartSeconds"]) == "number"
		then math.max(0, payload["FadeStartSeconds"] :: number)
		else nil
	local visualStyle = if typeof(payload["VisualStyle"]) == "string" then payload["VisualStyle"] :: string else nil
	local vfxKey = if typeof(payload["VfxKey"]) == "string" then payload["VfxKey"] :: string else nil
	local color = resolveColorFromKey(vfxKey, nil, false)

	local isAirSlash = visualStyle == "AirSlash"
	local isLance = visualStyle == "Lance"
		or (visualStyle == nil and vfxKey ~= nil and string.find(vfxKey, "Lance", 1, true) ~= nil)
	local isOrb = visualStyle == "Orb"
		or (visualStyle == nil and vfxKey ~= nil and string.find(vfxKey, "Orb", 1, true) ~= nil)

	local startCF = CFrame.lookAt(origin :: Vector3, (origin :: Vector3) + dirUnit)
	local parts: { Part } = {}
	local baseTransparencies: { number } = {}
	local arcSegments: { ArcSegment } = {}
	local trails: { Trail } = {}
	local part: Part
	local light: PointLight? = nil
	local baseLightBrightness = 2.2

	if isAirSlash then
		local slashWidth = math.max(widthVal or (radius * 2.8), 4.0)
		local halfW = slashWidth * 0.5
		part = makeVfxPart("LocalProjectile_" .. projId, Vector3.new(0.2, 0.2, 0.2), startCF, color, 1.0, Enum.PartType.Block)

		local segCount = 5
		local bowDepth = math.clamp(slashWidth * 0.18, 0.6, 2.2)
		local segLength = (slashWidth / segCount) * 1.18
		for i = 1, segCount do
			local u = ((i - 0.5) / segCount) * 2 - 1 -- [-1, 1] across arc width
			local x = u * halfW
			local z = -bowDepth * (1 - u * u) -- bow forward along -Z LookVector
			local yaw = math.atan2(-2 * bowDepth * u, halfW)
			local taper = 1 - 0.45 * math.abs(u)
			local segSize = Vector3.new(segLength, 0.34 * taper, 0.95 * taper)
			local localOffset = CFrame.new(x, 0, z) * CFrame.Angles(0, yaw, 0)
			local segTrans = 0.08 + 0.16 * math.abs(u)
			local segPart = makeVfxPart(
				"AirSlashSeg_" .. tostring(i),
				segSize,
				startCF * localOffset,
				color:Lerp(Color3.fromRGB(255, 255, 255), 0.35 * (1 - math.abs(u))),
				segTrans,
				Enum.PartType.Block
			)
			table.insert(parts, segPart)
			table.insert(baseTransparencies, segTrans)
			table.insert(arcSegments, { Part = segPart, LocalOffset = localOffset })
		end

		local pl = Instance.new("PointLight")
		pl.Color = color
		pl.Brightness = baseLightBrightness
		pl.Range = math.clamp(slashWidth * 1.8, 10, 24)
		pl.Parent = part
		light = pl

		local att0 = Instance.new("Attachment")
		att0.Position = Vector3.new(-halfW * 0.92, 0, 0)
		att0.Parent = part

		local att1 = Instance.new("Attachment")
		att1.Position = Vector3.new(halfW * 0.92, 0, 0)
		att1.Parent = part

		local trail = Instance.new("Trail")
		trail.Attachment0 = att0
		trail.Attachment1 = att1
		trail.Color = ColorSequence.new(color, Color3.fromRGB(255, 255, 255))
		trail.Lifetime = 0.24
		trail.FaceCamera = false
		trail.LightEmission = 0.95
		trail.Transparency = NumberSequence.new(0.25, 1)
		trail.WidthScale = NumberSequence.new(1, 0.15)
		trail.Parent = part
		table.insert(trails, trail)
	else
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

		part = makeVfxPart("LocalProjectile_" .. projId, size, startCF, color, 0.08, shape)
		table.insert(parts, part)
		table.insert(baseTransparencies, 0.08)

		local pl = Instance.new("PointLight")
		pl.Color = color
		pl.Brightness = baseLightBrightness
		pl.Range = math.clamp(radius * 4, 8, 18)
		pl.Parent = part
		light = pl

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
		table.insert(trails, trail)
	end

	-- Subtle muzzle flash at launch point.
	spawnExpandingBurst(origin :: Vector3, 0.35, math.clamp(radius * 0.8, 1.0, 2.4), color, 0.16)

	_activeProjectiles[projId] = {
		Id = projId,
		Part = part,
		Parts = parts,
		BaseTransparencies = baseTransparencies,
		ArcSegments = arcSegments,
		Trails = trails,
		Light = light,
		BaseLightBrightness = baseLightBrightness,
		Direction = dirUnit,
		Speed = speed,
		Range = range,
		Traveled = 0,
		Elapsed = 0,
		LifetimeSeconds = lifetimeSeconds,
		FadeStartSeconds = fadeStartSeconds,
		VisualStyle = visualStyle,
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

	-- Hide visible geometry immediately; keep trail carrier alive briefly before cleanup.
	for _, subPart in ipairs(proj.Parts) do
		if subPart.Parent ~= nil then
			subPart.Transparency = 1
		end
	end
	if proj.Light ~= nil then
		proj.Light.Enabled = false
	end
	task.delay(0.24, function()
		for _, seg in ipairs(proj.ArcSegments) do
			if seg.Part.Parent ~= nil then
				seg.Part:Destroy()
			end
		end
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

	if eventType == "M2ChargeStart" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			startChargeVfx(entityId, payload)
		end
	elseif eventType == "M2ChargeTier" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			local pos = getEntityWorldPosition(entityId)
			if pos ~= nil then
				local isMax = payload["IsMax"] == true
				local color = resolveCueColor(payload["Color"], nil, vfxKey, DEFAULT_CHARGE_COLOR_MAX)
				spawnGroundRing(pos - Vector3.new(0, 2.35, 0), if isMax then 6.2 else 4.2, color, if isMax then 0.34 else 0.24)
			end
		end
	elseif eventType == "M2ChargeCancel" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			clearChargeVfx(entityId)
		end
	elseif eventType == "WeaponM1" or eventType == "WeaponCritical" or eventType == "WeaponM2" then
		local entityId = payload["EntityId"]
		if typeof(entityId) == "string" then
			if eventType == "WeaponM2" then
				clearChargeVfx(entityId)
			end
			local windup = if typeof(payload["WindupSeconds"]) == "number" then payload["WindupSeconds"] :: number else 0.12
			local active = if typeof(payload["ActiveSeconds"]) == "number" then payload["ActiveSeconds"] :: number else 0.12
			local isCrit = eventType == "WeaponCritical" or payload["IsCritical"] == true
			local activeHand = if typeof(payload["ActiveHand"]) == "string" then payload["ActiveHand"] :: string else "Right"
			local color = resolveColorFromKey(vfxKey, nil, isCrit)
			triggerWeaponTrail(entityId, windup, active, color, activeHand)

			if eventType == "WeaponCritical" then
				local localId = resolveLocalEntityId()
				if localId ~= nil and entityId == localId then
					AnimationRouter:TriggerHitstop(HITSTOP_HEAVY_SECONDS)
				end
			end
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
		local sourceId = if typeof(payload["SourceId"]) == "string" then payload["SourceId"] :: string else nil
		local targetId = if typeof(payload["TargetId"]) == "string" then payload["TargetId"] :: string else nil
		local amount = if typeof(payload["Amount"]) == "number" then payload["Amount"] :: number else 0
		local damageType = if typeof(payload["DamageType"]) == "string" then payload["DamageType"] :: string else "Physical"
		local isCrit = payload["IsCritical"] == true
		if targetId ~= nil then
			triggerEnemyHitFlash(targetId)
		end
		local localId = resolveLocalEntityId()
		if localId ~= nil and sourceId == localId and targetId ~= localId then
			AnimationRouter:TriggerHitstop(if isCrit then HITSTOP_HEAVY_SECONDS else HITSTOP_LIGHT_SECONDS)
		end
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
			local localId = resolveLocalEntityId()
			if localId ~= nil and defenderId == localId then
				AnimationRouter:TriggerHitstop(HITSTOP_HEAVY_SECONDS)
			end
			spawnParryFlash(defenderId, isPerfect, false, true)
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
		for entityId in pairs(table.clone(_activeChargesByEntityId)) do
			clearChargeVfx(entityId)
		end
		for entityId in pairs(table.clone(_hitFlashByEntityId)) do
			clearEnemyHitFlash(entityId)
		end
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
			clearChargeVfx(victimId)
			clearEnemyHitFlash(victimId)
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

		proj.Elapsed += dt
		local stepDist = proj.Speed * dt
		proj.Traveled += stepDist
		local nextPos = proj.Part.Position + proj.Direction * stepDist
		local nextCF = CFrame.lookAt(nextPos, nextPos + proj.Direction)
		proj.Part.CFrame = nextCF
		for _, seg in ipairs(proj.ArcSegments) do
			if seg.Part.Parent ~= nil then
				seg.Part.CFrame = nextCF * seg.LocalOffset
			end
		end

		-- Smooth timed fade interpolation when FadeStartSeconds & LifetimeSeconds are configured.
		if proj.FadeStartSeconds ~= nil and proj.LifetimeSeconds ~= nil and proj.LifetimeSeconds > proj.FadeStartSeconds then
			if proj.Elapsed >= proj.FadeStartSeconds then
				local fadeAlpha = math.clamp(
					(proj.Elapsed - proj.FadeStartSeconds) / (proj.LifetimeSeconds - proj.FadeStartSeconds),
					0,
					1
				)
				for i, subPart in ipairs(proj.Parts) do
					if subPart.Parent ~= nil then
						local baseT = proj.BaseTransparencies[i] or 0.08
						subPart.Transparency = baseT + (1 - baseT) * fadeAlpha
					end
				end
				for _, tr in ipairs(proj.Trails) do
					if tr.Parent ~= nil then
						tr.Transparency = NumberSequence.new(0.15 + 0.85 * fadeAlpha, 1)
					end
				end
				if proj.Light ~= nil then
					proj.Light.Brightness = proj.BaseLightBrightness * (1 - fadeAlpha)
				end
			end
		end

		-- Failsafe cleanup in case ProjectileExpired packet was missed or delayed.
		local expired = if proj.LifetimeSeconds ~= nil
			then (proj.Elapsed >= proj.LifetimeSeconds + 0.25)
			else (proj.Traveled >= proj.Range + 4.0)
		if expired then
			destroyLocalProjectile(projId, nextPos, false)
		end
	end

	if next(_activeChargesByEntityId) ~= nil then
		local now = os.clock()
		for entityId, charge in pairs(table.clone(_activeChargesByEntityId)) do
			local model = findEntityModelById(entityId)
			if model == nil then
				clearChargeVfx(entityId)
				continue
			end
			local ratio = math.clamp((now - charge.StartedAt) / charge.MaxChargeSeconds, 0, 1)
			local lerpColor = charge.ColorStart:Lerp(charge.ColorMax, ratio)
			local fillTransparency = 1.0 - (0.65 * ratio) -- 1.0 -> 0.35

			for _, hl in ipairs(charge.Highlights) do
				if hl.Parent ~= nil then
					hl.FillTransparency = fillTransparency
					hl.FillColor = lerpColor
					hl.OutlineColor = lerpColor
				end
			end

			if charge.GaugeAnchor ~= nil and charge.GaugeAnchor.Parent ~= nil then
				local hrp = model:FindFirstChild("HumanoidRootPart")
				if hrp ~= nil and hrp:IsA("BasePart") then
					charge.GaugeAnchor.CFrame = CFrame.new(hrp.Position - Vector3.new(0, 2.75, 0))
				end
			end
			if charge.GaugeFill ~= nil and charge.GaugeFill.Parent ~= nil then
				charge.GaugeFill.Size = UDim2.fromScale(ratio, 1)
				charge.GaugeFill.BackgroundColor3 = lerpColor
			end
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

local function handleRunStateSync(rawSync: unknown): ()
	if typeof(rawSync) ~= "table" then
		return
	end
	local tbl = rawSync :: { [string]: unknown }
	local hud = tbl["Hud"]
	if typeof(hud) == "table" then
		local entityId = (hud :: { [string]: unknown })["EntityId"]
		if typeof(entityId) == "string" and entityId ~= "" then
			_localEntityId = entityId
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
	_stateSyncConn = gameRemotes.RunStateSync.OnClientEvent:Connect(handleRunStateSync)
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
	if _stateSyncConn ~= nil then
		_stateSyncConn:Disconnect()
		_stateSyncConn = nil
	end
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	for projId in pairs(table.clone(_activeProjectiles)) do
		destroyLocalProjectile(projId, nil, false)
	end
	for entityId in pairs(table.clone(_activeChargesByEntityId)) do
		clearChargeVfx(entityId)
	end
	for entityId in pairs(table.clone(_hitFlashByEntityId)) do
		clearEnemyHitFlash(entityId)
	end
	clearAllBeams()
	table.clear(_trailTokensByKey)
end

return VfxRouter
