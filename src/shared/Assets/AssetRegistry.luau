--!strict

-- Asset & World Object Contract (`ReplicatedStorage/Assets/{Weapons,Monsters,Projectiles,Arenas,Props}/<Id>`).
-- Convention-over-configuration: clones real Studio models if present, otherwise builds clean labeled
-- graybox fallback Models with exact HITBOX_SPEC.md & ShapecastHitbox (v0.2.5) attachment conventions.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentIds = require(script.Parent.Parent.Config.ContentIds)
local ContentRegistry = require(script.Parent.Parent.Content.ContentRegistry)
local CombatTypes = require(script.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Types.ContentTypes)

export type AssetCategory = "Weapons" | "Monsters" | "Projectiles" | "Arenas" | "Props"

export type MonsterModelOptions = {
	Tier: ("Normal" | "Elite" | "Boss")?,
	EliteElement: string?,
	DisplayName: string?,
	IsTrainingDummy: boolean?,
}

local ASSETS_ROOT_NAME = "Assets"
local DMG_POINT_TAG = "DmgPoint"

local ELEMENT_COLORS: { [string]: Color3 } = {
	Earth = Color3.fromRGB(185, 138, 72),
	Water = Color3.fromRGB(64, 184, 245),
	Fire = Color3.fromRGB(245, 108, 42),
	Air = Color3.fromRGB(165, 240, 225),
	Spirit = Color3.fromRGB(185, 95, 250),
	Aether = Color3.fromRGB(85, 220, 255),
	Neutral = Color3.fromRGB(180, 188, 198),
}
table.freeze(ELEMENT_COLORS)

local TIER_SCALES: { [string]: number } = {
	Normal = 1.0,
	Elite = 1.35,
	Boss = 2.05,
}
table.freeze(TIER_SCALES)

local function findAssetTemplate(category: AssetCategory, assetId: string): Instance?
	local root = ReplicatedStorage:FindFirstChild(ASSETS_ROOT_NAME)
	if root == nil then
		return nil
	end
	local categoryFolder = root:FindFirstChild(category)
	if categoryFolder == nil then
		return nil
	end
	return categoryFolder:FindFirstChild(assetId)
end

local function makePart(props: {
	Name: string,
	Size: Vector3,
	Color: Color3,
	Material: Enum.Material?,
	Transparency: number?,
	Shape: Enum.PartType?,
	CanCollide: boolean?,
	CanQuery: boolean?,
	CanTouch: boolean?,
	Anchored: boolean?,
	Massless: boolean?,
	CastShadow: boolean?,
	CFrame: CFrame?,
	Parent: Instance?,
}): Part
	local part = Instance.new("Part")
	part.Name = props.Name
	part.Size = props.Size
	part.Color = props.Color
	part.Material = props.Material or Enum.Material.SmoothPlastic
	part.Transparency = props.Transparency or 0
	if props.Shape ~= nil then
		part.Shape = props.Shape
	end
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part.CanCollide = if props.CanCollide ~= nil then props.CanCollide else false
	part.CanQuery = if props.CanQuery ~= nil then props.CanQuery else false
	part.CanTouch = if props.CanTouch ~= nil then props.CanTouch else false
	part.Anchored = if props.Anchored ~= nil then props.Anchored else false
	part.Massless = if props.Massless ~= nil then props.Massless else true
	part.CastShadow = if props.CastShadow ~= nil then props.CastShadow else true
	if props.CFrame ~= nil then
		part.CFrame = props.CFrame
	end
	if props.Parent ~= nil then
		part.Parent = props.Parent
	end
	return part
end

local function weldParts(part0: BasePart, part1: BasePart, name: string?): WeldConstraint
	local weld = Instance.new("WeldConstraint")
	weld.Name = name or (part1.Name .. "_Weld")
	weld.Part0 = part0
	weld.Part1 = part1
	weld.Parent = part1
	return weld
end

local function createAttachment(parent: BasePart, name: string, cf: CFrame): Attachment
	local existing = parent:FindFirstChild(name)
	if existing ~= nil and existing:IsA("Attachment") then
		return existing
	end
	local att = Instance.new("Attachment")
	att.Name = name
	att.CFrame = cf
	att.Parent = parent
	return att
end

-- Exact attribute convention read by src/shared/Vendor/ShapecastHitbox/Hitbox.luau:
--   Tag/Name = "DmgPoint"
--   Attributes: CastType ("Spherecast"|"Blockcast"|"Raycast"), CastRadius, CastSize, CastCFrame
local function createDmgPointAttachment(
	parent: BasePart,
	localPosition: Vector3,
	castType: string,
	radius: number,
	size: Vector3?,
	castCFrame: CFrame?
): Attachment
	local att = Instance.new("Attachment")
	att.Name = DMG_POINT_TAG
	att.Position = localPosition
	att:AddTag(DMG_POINT_TAG)
	att:SetAttribute("CastType", castType)
	att:SetAttribute("CastRadius", radius)
	att:SetAttribute("CastSize", size or Vector3.new(radius * 2, radius * 2, radius * 2))
	att:SetAttribute("CastCFrame", castCFrame or CFrame.identity)
	att.Parent = parent
	return att
end

local function countDmgPoints(model: Instance): number
	local count = 0
	for _, desc in ipairs(model:GetDescendants()) do
		if desc:IsA("Attachment") or desc:IsA("Bone") then
			if desc:HasTag(DMG_POINT_TAG) or desc.Name == DMG_POINT_TAG then
				count += 1
			end
		end
	end
	return count
end

local function getWeaponDef(weaponId: string): ContentTypes.WeaponDef?
	if ContentRegistry:GetCategory(weaponId) ~= "Weapons" then
		return nil
	end
	local raw = ContentRegistry:GetById(weaponId)
	if raw == nil then
		return nil
	end
	return (raw :: unknown) :: ContentTypes.WeaponDef
end

local function getMonsterDef(monsterId: string): ContentTypes.MonsterDef?
	if ContentRegistry:GetCategory(monsterId) ~= "Monsters" then
		return nil
	end
	local raw = ContentRegistry:GetById(monsterId)
	if raw == nil then
		return nil
	end
	return (raw :: unknown) :: ContentTypes.MonsterDef
end

local function deriveWeaponSphereRadius(weaponId: string, weaponDef: ContentTypes.WeaponDef?): number
	if weaponId == ContentIds.Weapons.Knife then
		return 1.0
	elseif weaponId == ContentIds.Weapons.Staff then
		return 1.15
	elseif weaponId == ContentIds.Weapons.Sword then
		return 1.4
	end

	if weaponDef ~= nil and #weaponDef.ComboSteps > 0 then
		local firstBox = weaponDef.ComboSteps[1].Hitbox
		if firstBox.Radius ~= nil and firstBox.Radius > 0 then
			return math.clamp(firstBox.Radius * 0.65, 0.75, 2.2)
		end
		if firstBox.Range ~= nil and firstBox.Range > 0 then
			return math.clamp(firstBox.Range * 0.18, 0.85, 2.0)
		end
	end

	return 1.25
end

local function ensurePrimaryPart(model: Model): BasePart
	if model.PrimaryPart ~= nil then
		return model.PrimaryPart
	end
	local firstPart = model:FindFirstChildWhichIsA("BasePart", true)
	if firstPart ~= nil then
		model.PrimaryPart = firstPart
		return firstPart
	end
	local fallback = makePart({
		Name = "Root",
		Size = Vector3.new(1, 1, 1),
		Color = Color3.fromRGB(160, 160, 160),
		Parent = model,
	})
	model.PrimaryPart = fallback
	return fallback
end

local function ensureWeaponAttachmentsInternal(model: Model, weaponId: string, weaponDef: ContentTypes.WeaponDef?): ()
	local primary = ensurePrimaryPart(model)
	local halfLen = math.max(1.0, primary.Size.Y * 0.5)

	local grip = createAttachment(primary, "Grip", CFrame.new(0, -halfLen * 0.75, 0))
	createAttachment(primary, "TrailStart", CFrame.new(0, -halfLen * 0.15, 0))
	createAttachment(primary, "TrailEnd", CFrame.new(0, halfLen * 0.95, 0))
	local vfxTip = createAttachment(primary, "VfxTip", CFrame.new(0, halfLen, 0))

	-- Auto-generate 2-3 evenly spaced ShapecastHitbox Spherecast DmgPoints along Grip -> VfxTip if missing.
	if countDmgPoints(model) == 0 then
		local radius = deriveWeaponSphereRadius(weaponId, weaponDef)
		local pointCount = if weaponId == ContentIds.Weapons.Knife then 2 else 3
		local startPos = grip.Position:Lerp(vfxTip.Position, 0.35)
		local endPos = vfxTip.Position

		for i = 1, pointCount do
			local alpha = if pointCount == 1 then 1.0 else (i - 1) / (pointCount - 1)
			local pos = startPos:Lerp(endPos, alpha)
			createDmgPointAttachment(primary, pos, "Spherecast", radius)
		end
	end
end

local function buildGrayboxWeapon(weaponId: string, weaponDef: ContentTypes.WeaponDef?): Model
	local model = Instance.new("Model")
	model.Name = weaponId
	model:SetAttribute("AssetId", weaponId)
	model:SetAttribute("AssetCategory", "Weapons")
	model:SetAttribute("IsGrayboxFallback", true)

	if weaponId == ContentIds.Weapons.Sword then
		-- Balanced broadsword silhouette: Grip at base, blade extending along +Y (tilted forward via Grip CFrame).
		local blade = makePart({
			Name = "Blade",
			Size = Vector3.new(0.22, 4.6, 0.52),
			Color = Color3.fromRGB(205, 214, 224),
			Material = Enum.Material.Metal,
			Parent = model,
		})
		model.PrimaryPart = blade

		local handle = makePart({
			Name = "Handle",
			Size = Vector3.new(0.28, 1.15, 0.28),
			Color = Color3.fromRGB(68, 48, 36),
			Material = Enum.Material.Wood,
			CFrame = blade.CFrame * CFrame.new(0, -2.55, 0),
			Parent = model,
		})
		weldParts(blade, handle)

		local guard = makePart({
			Name = "Crossguard",
			Size = Vector3.new(0.32, 0.22, 1.35),
			Color = Color3.fromRGB(165, 140, 82),
			Material = Enum.Material.Metal,
			CFrame = blade.CFrame * CFrame.new(0, -1.95, 0),
			Parent = model,
		})
		weldParts(blade, guard)

		local pommel = makePart({
			Name = "Pommel",
			Size = Vector3.new(0.38, 0.32, 0.38),
			Color = Color3.fromRGB(165, 140, 82),
			Material = Enum.Material.Metal,
			Shape = Enum.PartType.Ball,
			CFrame = blade.CFrame * CFrame.new(0, -3.18, 0),
			Parent = model,
		})
		weldParts(blade, pommel)

		-- Orient Grip so +Y blade points forward/up naturally from RightHand.
		createAttachment(blade, "Grip", CFrame.new(0, -2.55, 0) * CFrame.Angles(math.rad(-75), 0, 0))
		createAttachment(blade, "TrailStart", CFrame.new(0, -1.6, 0))
		createAttachment(blade, "TrailEnd", CFrame.new(0, 2.25, 0))
		createAttachment(blade, "VfxTip", CFrame.new(0, 2.35, 0))
	elseif weaponId == ContentIds.Weapons.Staff then
		-- Aether focus staff: dark oak shaft + glowing cyan crystal head at tip.
		local shaft = makePart({
			Name = "Shaft",
			Size = Vector3.new(0.28, 5.4, 0.28),
			Color = Color3.fromRGB(76, 56, 44),
			Material = Enum.Material.Wood,
			Parent = model,
		})
		model.PrimaryPart = shaft

		local collar = makePart({
			Name = "FocusCollar",
			Size = Vector3.new(0.46, 0.36, 0.46),
			Color = Color3.fromRGB(150, 165, 185),
			Material = Enum.Material.Metal,
			CFrame = shaft.CFrame * CFrame.new(0, 2.55, 0),
			Parent = model,
		})
		weldParts(shaft, collar)

		local crystal = makePart({
			Name = "AetherCrystal",
			Size = Vector3.new(0.72, 0.92, 0.72),
			Color = Color3.fromRGB(85, 225, 255),
			Material = Enum.Material.Neon,
			Shape = Enum.PartType.Ball,
			CFrame = shaft.CFrame * CFrame.new(0, 3.12, 0),
			Parent = model,
		})
		weldParts(shaft, crystal)

		createAttachment(shaft, "Grip", CFrame.new(0, -0.35, 0) * CFrame.Angles(math.rad(-75), 0, 0))
		createAttachment(shaft, "TrailStart", CFrame.new(0, 2.2, 0))
		createAttachment(shaft, "TrailEnd", CFrame.new(0, 3.4, 0))
		createAttachment(shaft, "VfxTip", CFrame.new(0, 3.55, 0))
	elseif weaponId == ContentIds.Weapons.Knife then
		-- Shadowfang fast dagger: compact dark steel blade + crimson-wrapped hilt.
		local blade = makePart({
			Name = "Blade",
			Size = Vector3.new(0.16, 2.3, 0.34),
			Color = Color3.fromRGB(88, 96, 112),
			Material = Enum.Material.Metal,
			Parent = model,
		})
		model.PrimaryPart = blade

		local hilt = makePart({
			Name = "Hilt",
			Size = Vector3.new(0.24, 0.85, 0.24),
			Color = Color3.fromRGB(122, 34, 46),
			Material = Enum.Material.Fabric,
			CFrame = blade.CFrame * CFrame.new(0, -1.35, 0),
			Parent = model,
		})
		weldParts(blade, hilt)

		local guard = makePart({
			Name = "Guard",
			Size = Vector3.new(0.26, 0.16, 0.72),
			Color = Color3.fromRGB(54, 58, 66),
			Material = Enum.Material.Metal,
			CFrame = blade.CFrame * CFrame.new(0, -0.92, 0),
			Parent = model,
		})
		weldParts(blade, guard)

		createAttachment(blade, "Grip", CFrame.new(0, -1.35, 0) * CFrame.Angles(math.rad(-80), 0, 0))
		createAttachment(blade, "TrailStart", CFrame.new(0, -0.7, 0))
		createAttachment(blade, "TrailEnd", CFrame.new(0, 1.1, 0))
		createAttachment(blade, "VfxTip", CFrame.new(0, 1.2, 0))
	else
		local elemColor = if weaponDef ~= nil and weaponDef.Element ~= nil
			then (ELEMENT_COLORS[weaponDef.Element] or ELEMENT_COLORS.Neutral)
			else ELEMENT_COLORS.Neutral
		local blade = makePart({
			Name = "WeaponBody",
			Size = Vector3.new(0.25, 3.8, 0.45),
			Color = elemColor,
			Material = Enum.Material.Metal,
			Parent = model,
		})
		model.PrimaryPart = blade

		createAttachment(blade, "Grip", CFrame.new(0, -1.5, 0) * CFrame.Angles(math.rad(-75), 0, 0))
		createAttachment(blade, "TrailStart", CFrame.new(0, -1.0, 0))
		createAttachment(blade, "TrailEnd", CFrame.new(0, 1.85, 0))
		createAttachment(blade, "VfxTip", CFrame.new(0, 1.95, 0))
	end

	ensureWeaponAttachmentsInternal(model, weaponId, weaponDef)
	return model
end

local function ensureMonsterAttachmentsInternal(model: Model, scale: number): ()
	local primary = ensurePrimaryPart(model)
	createAttachment(primary, "HitOrigin", CFrame.new(0, 0.25 * scale, -primary.Size.Z * 0.6))
	createAttachment(primary, "VfxRoot", CFrame.identity)

	if countDmgPoints(model) == 0 then
		local radius = math.clamp(1.25 * scale, 0.9, 3.5)
		createDmgPointAttachment(primary, Vector3.new(-primary.Size.X * 0.45, 0, -primary.Size.Z * 0.7), "Spherecast", radius)
		createDmgPointAttachment(primary, Vector3.new(primary.Size.X * 0.45, 0, -primary.Size.Z * 0.7), "Spherecast", radius)
	end
end

local function buildGrayboxMonster(
	monsterId: string,
	monsterDef: ContentTypes.MonsterDef?,
	options: MonsterModelOptions?
): Model
	local isDummy = (options ~= nil and options.IsTrainingDummy == true)
		or string.find(monsterId, "TrainingDummy", 1, true) ~= nil

	local tier = if options ~= nil and options.Tier ~= nil
		then options.Tier
		elseif monsterDef ~= nil then monsterDef.Tier
		else "Normal"
	local scale = TIER_SCALES[tier] or 1.0

	local elementKey = if options ~= nil and options.EliteElement ~= nil
		then options.EliteElement
		elseif monsterDef ~= nil and monsterDef.Element ~= nil then monsterDef.Element
		else "Neutral"

	local primaryColor: Color3
	local accentColor = ELEMENT_COLORS[elementKey] or ELEMENT_COLORS.Neutral

	if isDummy then
		primaryColor = Color3.fromRGB(168, 126, 78)
		accentColor = if string.find(monsterId, "Elevated", 1, true) ~= nil
			then Color3.fromRGB(95, 220, 255)
			else Color3.fromRGB(245, 196, 82)
	elseif tier == "Boss" then
		primaryColor = Color3.fromRGB(74, 42, 86)
	elseif tier == "Elite" then
		primaryColor = Color3.fromRGB(66, 72, 92)
	else
		primaryColor = Color3.fromRGB(102, 110, 120)
	end

	local model = Instance.new("Model")
	model.Name = monsterId
	model:SetAttribute("AssetId", monsterId)
	model:SetAttribute("AssetCategory", "Monsters")
	model:SetAttribute("MonsterTier", tier)
	model:SetAttribute("IsGrayboxFallback", true)

	-- PrimaryPart named HumanoidRootPart for compatibility with rig lookups; CanQuery = true for ShapecastHitbox.
	local torsoSize = Vector3.new(2.8 * scale, 3.6 * scale, 1.9 * scale)
	local torso = makePart({
		Name = "HumanoidRootPart",
		Size = torsoSize,
		Color = primaryColor,
		Material = if isDummy then Enum.Material.Wood else Enum.Material.Slate,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		Parent = model,
	})
	model.PrimaryPart = torso

	local headSize = Vector3.new(1.8 * scale, 1.6 * scale, 1.8 * scale)
	local head = makePart({
		Name = "Head",
		Size = headSize,
		Color = if isDummy then Color3.fromRGB(186, 144, 94) else primaryColor,
		Material = if isDummy then Enum.Material.Wood else Enum.Material.SmoothPlastic,
		CanCollide = false,
		CanQuery = true,
		Anchored = false,
		CFrame = torso.CFrame * CFrame.new(0, (torsoSize.Y + headSize.Y) * 0.5 + 0.1 * scale, 0),
		Parent = model,
	})
	weldParts(torso, head)

	-- Visor / target ring on the front (-Z face) so facing is immediately readable.
	local frontAccent = makePart({
		Name = if isDummy then "TargetCore" else "Visor",
		Size = if isDummy
			then Vector3.new(1.5 * scale, 1.5 * scale, 0.25 * scale)
			else Vector3.new(1.3 * scale, 0.42 * scale, 0.25 * scale),
		Color = accentColor,
		Material = Enum.Material.Neon,
		CanCollide = false,
		CanQuery = true,
		Anchored = false,
		CFrame = if isDummy
			then torso.CFrame * CFrame.new(0, 0.15 * scale, -torsoSize.Z * 0.5 - 0.08 * scale)
			else head.CFrame * CFrame.new(0, 0.08 * scale, -headSize.Z * 0.5 - 0.06 * scale),
		Parent = model,
	})
	weldParts(torso, frontAccent)

	if isDummy then
		-- Wooden post + crossbar arms for unmistakable Training Dummy silhouette.
		local post = makePart({
			Name = "StandPost",
			Size = Vector3.new(0.65 * scale, 2.2 * scale, 0.65 * scale),
			Color = Color3.fromRGB(98, 70, 44),
			Material = Enum.Material.Wood,
			CanCollide = true,
			CanQuery = true,
			Anchored = false,
			CFrame = torso.CFrame * CFrame.new(0, -(torsoSize.Y * 0.5 + 0.9 * scale), 0),
			Parent = model,
		})
		weldParts(torso, post)

		local crossbar = makePart({
			Name = "Crossbar",
			Size = Vector3.new(5.0 * scale, 0.5 * scale, 0.5 * scale),
			Color = Color3.fromRGB(115, 84, 54),
			Material = Enum.Material.Wood,
			CanCollide = false,
			CanQuery = true,
			Anchored = false,
			CFrame = torso.CFrame * CFrame.new(0, 0.75 * scale, 0),
			Parent = model,
		})
		weldParts(torso, crossbar)
	else
		-- Shoulders / arms scaled by tier; Elites & Bosses get luminous elemental pauldrons.
		local armMat = if tier == "Normal" then Enum.Material.Slate else Enum.Material.Neon
		local armColor = if tier == "Normal" then primaryColor else accentColor
		for _, side in ipairs({ -1, 1 }) do
			local arm = makePart({
				Name = if side < 0 then "LeftArm" else "RightArm",
				Size = Vector3.new(0.95 * scale, 2.8 * scale, 0.95 * scale),
				Color = armColor,
				Material = armMat,
				CanCollide = false,
				CanQuery = true,
				Anchored = false,
				CFrame = torso.CFrame * CFrame.new(side * (torsoSize.X * 0.5 + 0.6 * scale), 0.1 * scale, 0),
				Parent = model,
			})
			weldParts(torso, arm)
		end

		if tier == "Boss" then
			local crown = makePart({
				Name = "BossCrown",
				Size = Vector3.new(2.2 * scale, 0.55 * scale, 2.2 * scale),
				Color = accentColor,
				Material = Enum.Material.Neon,
				CanCollide = false,
				CanQuery = false,
				Anchored = false,
				CFrame = head.CFrame * CFrame.new(0, headSize.Y * 0.5 + 0.35 * scale, 0),
				Parent = model,
			})
			weldParts(torso, crown)
		end
	end

	ensureMonsterAttachmentsInternal(model, scale)
	return model
end

local function ensureProjectileAttachmentsInternal(model: Model, spec: CombatTypes.HitboxSpec?): ()
	local primary = ensurePrimaryPart(model)
	local radius = math.max(0.25, if spec ~= nil and spec.Radius ~= nil then spec.Radius else 1.5)

	if countDmgPoints(model) == 0 then
		createDmgPointAttachment(primary, Vector3.zero, "Spherecast", radius)
	else
		-- Ensure existing DmgPoints have CastRadius synced if spec specifies an explicit Radius.
		if spec ~= nil and spec.Radius ~= nil then
			for _, desc in ipairs(model:GetDescendants()) do
				if (desc:IsA("Attachment") or desc:IsA("Bone")) and (desc:HasTag(DMG_POINT_TAG) or desc.Name == DMG_POINT_TAG) then
					if desc:GetAttribute("CastType") == nil then
						desc:SetAttribute("CastType", "Spherecast")
					end
					if desc:GetAttribute("CastRadius") == nil then
						desc:SetAttribute("CastRadius", radius)
					end
				end
			end
		end
	end
end

local function buildGrayboxProjectile(projectileId: string, spec: CombatTypes.HitboxSpec?): Model
	local model = Instance.new("Model")
	model.Name = projectileId
	model:SetAttribute("AssetId", projectileId)
	model:SetAttribute("AssetCategory", "Projectiles")
	model:SetAttribute("IsGrayboxFallback", true)

	local carrier = makePart({
		Name = "Carrier",
		Size = Vector3.new(0.5, 0.5, 0.5),
		Color = Color3.fromRGB(95, 225, 255),
		Transparency = 1,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		Massless = true,
		CastShadow = false,
		Parent = model,
	})
	model.PrimaryPart = carrier

	ensureProjectileAttachmentsInternal(model, spec)
	return model
end

local function buildMarkerPart(parent: Instance, name: string, cf: CFrame, color: Color3): Part
	return makePart({
		Name = name,
		Size = Vector3.new(2, 0.25, 2),
		Color = color,
		Material = Enum.Material.Neon,
		Transparency = 0.75,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = cf,
		Parent = parent,
	})
end

local function buildGrayboxArena(arenaId: string): Model
	local model = Instance.new("Model")
	model.Name = arenaId
	model:SetAttribute("AssetId", arenaId)
	model:SetAttribute("AssetCategory", "Arenas")
	model:SetAttribute("IsGrayboxFallback", true)

	local floor = makePart({
		Name = "ArenaFloor",
		Size = Vector3.new(90, 2, 90),
		Color = Color3.fromRGB(72, 78, 84),
		Material = Enum.Material.Concrete,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		CFrame = CFrame.new(0, -1, 0),
		Parent = model,
	})
	model.PrimaryPart = floor

	local markers = Instance.new("Folder")
	markers.Name = "Markers"
	markers.Parent = model

	-- PlayerSpawn_1..3 along south side facing -Z
	for i = 1, 3 do
		local x = (i - 2) * 5
		buildMarkerPart(markers, string.format("PlayerSpawn_%d", i), CFrame.new(x, 0.5, 24), Color3.fromRGB(80, 210, 120))
	end

	-- EnemySpawn_1..6 along north arc facing +Z
	for i = 1, 6 do
		local angle = math.rad(-50 + (i - 1) * 20)
		local pos = Vector3.new(math.sin(angle) * 20, 0.5, -math.cos(angle) * 20)
		buildMarkerPart(
			markers,
			string.format("EnemySpawn_%d", i),
			CFrame.lookAt(pos, Vector3.new(0, 0.5, 24)),
			Color3.fromRGB(235, 85, 85)
		)
	end

	buildMarkerPart(markers, "Interact_Anchor", CFrame.new(0, 0.5, 0), Color3.fromRGB(245, 200, 75))
	buildMarkerPart(markers, "Exit_Portal", CFrame.new(0, 0.5, -36), Color3.fromRGB(115, 225, 255))

	return model
end

local function buildGrayboxProp(propId: string): Model
	local model = Instance.new("Model")
	model.Name = propId
	model:SetAttribute("AssetId", propId)
	model:SetAttribute("AssetCategory", "Props")
	model:SetAttribute("IsGrayboxFallback", true)

	local body = makePart({
		Name = "PropBody",
		Size = Vector3.new(3, 3.5, 3),
		Color = Color3.fromRGB(130, 138, 150),
		Material = Enum.Material.Cobblestone,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		Parent = model,
	})
	model.PrimaryPart = body

	createAttachment(body, "PromptAnchor", CFrame.new(0, 2.2, 0))
	return model
end

local AssetRegistry = {}

function AssetRegistry:HasAsset(category: AssetCategory, assetId: string): boolean
	return findAssetTemplate(category, assetId) ~= nil
end

function AssetRegistry:GetAttachment(model: Model, attachmentName: string): Attachment?
	if model.PrimaryPart ~= nil then
		local direct = model.PrimaryPart:FindFirstChild(attachmentName)
		if direct ~= nil and direct:IsA("Attachment") then
			return direct
		end
	end
	local desc = model:FindFirstChild(attachmentName, true)
	if desc ~= nil and desc:IsA("Attachment") then
		return desc
	end
	return nil
end

function AssetRegistry:EnsureWeaponAttachments(model: Model, weaponId: string?): ()
	local resolvedId = weaponId or model.Name
	ensureWeaponAttachmentsInternal(model, resolvedId, getWeaponDef(resolvedId))
end

function AssetRegistry:EnsureMonsterAttachments(model: Model, scale: number?): ()
	ensureMonsterAttachmentsInternal(model, scale or 1.0)
end

function AssetRegistry:EnsureProjectileAttachments(model: Model, spec: CombatTypes.HitboxSpec?): ()
	ensureProjectileAttachmentsInternal(model, spec)
end

function AssetRegistry:GetWeaponModel(weaponId: string): Model
	local weaponDef = getWeaponDef(weaponId)
	local template = findAssetTemplate("Weapons", weaponId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", weaponId)
		cloned:SetAttribute("AssetCategory", "Weapons")
		-- Guarantee weapon geometry never collides or blocks raycasts.
		for _, desc in ipairs(cloned:GetDescendants()) do
			if desc:IsA("BasePart") then
				desc.CanCollide = false
				desc.CanTouch = false
				desc.CanQuery = false
				desc.Massless = true
				desc.Anchored = false
			end
		end
		ensureWeaponAttachmentsInternal(cloned, weaponId, weaponDef)
		return cloned
	end
	return buildGrayboxWeapon(weaponId, weaponDef)
end

function AssetRegistry:GetMonsterModel(monsterId: string, options: MonsterModelOptions?): Model
	local monsterDef = getMonsterDef(monsterId)
	local template = findAssetTemplate("Monsters", monsterId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", monsterId)
		cloned:SetAttribute("AssetCategory", "Monsters")
		local tier = if options ~= nil and options.Tier ~= nil
			then options.Tier
			elseif monsterDef ~= nil then monsterDef.Tier
			else "Normal"
		ensureMonsterAttachmentsInternal(cloned, TIER_SCALES[tier] or 1.0)
		return cloned
	end
	return buildGrayboxMonster(monsterId, monsterDef, options)
end

function AssetRegistry:GetProjectileModel(projectileId: string, spec: CombatTypes.HitboxSpec?): Model
	local template = findAssetTemplate("Projectiles", projectileId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", projectileId)
		cloned:SetAttribute("AssetCategory", "Projectiles")
		for _, desc in ipairs(cloned:GetDescendants()) do
			if desc:IsA("BasePart") then
				desc.CanCollide = false
				desc.CanQuery = false
				desc.CanTouch = false
				desc.Anchored = true
				desc.Massless = true
			end
		end
		ensureProjectileAttachmentsInternal(cloned, spec)
		return cloned
	end
	return buildGrayboxProjectile(projectileId, spec)
end

function AssetRegistry:GetArenaModel(arenaId: string): Model
	local template = findAssetTemplate("Arenas", arenaId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", arenaId)
		cloned:SetAttribute("AssetCategory", "Arenas")
		return cloned
	end
	return buildGrayboxArena(arenaId)
end

function AssetRegistry:GetPropModel(propId: string): Model
	local template = findAssetTemplate("Props", propId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", propId)
		cloned:SetAttribute("AssetCategory", "Props")
		local primary = ensurePrimaryPart(cloned)
		createAttachment(primary, "PromptAnchor", CFrame.new(0, primary.Size.Y * 0.6, 0))
		return cloned
	end
	return buildGrayboxProp(propId)
end

return AssetRegistry
