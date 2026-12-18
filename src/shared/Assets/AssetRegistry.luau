--!strict

-- Asset & World Object Contract (`ReplicatedStorage/Assets/{Weapons,Monsters,Projectiles,Arenas,Props}/<Id>`).
-- Convention-over-configuration: clones real Studio models if present, otherwise builds clean labeled
-- graybox fallback Models with exact HITBOX_SPEC.md & ShapecastHitbox (v0.2.5) attachment conventions.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentIds = require(script.Parent.Parent.Config.ContentIds)
local ContentRegistry = require(script.Parent.Parent.Content.ContentRegistry)
local CombatTypes = require(script.Parent.Parent.Types.CombatTypes)
local ContentTypes = require(script.Parent.Parent.Types.ContentTypes)
local BiomePresentationRegistry = require(script.Parent.BiomePresentationRegistry)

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

local function findArenaTemplate(actId: string, arenaId: string): Instance?
	local root = ReplicatedStorage:FindFirstChild(ASSETS_ROOT_NAME)
	if root == nil then
		return nil
	end
	local arenasFolder = root:FindFirstChild("Arenas")
	if arenasFolder == nil then
		return nil
	end
	local actFolder = arenasFolder:FindFirstChild(actId)
	if actFolder ~= nil then
		local scoped = actFolder:FindFirstChild(arenaId)
		if scoped ~= nil then
			return scoped
		end
	end
	return arenasFolder:FindFirstChild(arenaId)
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
		Transparency = 1,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = cf,
		Parent = parent,
	})
end

local function computeArenaBounds(dims: BiomePresentationRegistry.RoomDimensions): (number, number, number, number)
	local halfX = dims.LengthX * 0.5
	local halfZ = dims.DepthZ * 0.5
	local marginX = math.clamp(dims.LengthX * 0.22, 9.0, 15.0)
	local marginZ = math.clamp(dims.DepthZ * 0.22, 6.0, 12.0)
	local boundHalfX = math.max(4.0, halfX - marginX)
	local boundHalfZ = math.max(4.0, halfZ - marginZ)
	return -boundHalfX, boundHalfX, -boundHalfZ, boundHalfZ
end

local function ensureArenaMarkersContract(
	model: Model,
	dims: BiomePresentationRegistry.RoomDimensions
): Folder
	local markersInst = model:FindFirstChild("Markers")
	local markers: Folder
	if markersInst ~= nil and markersInst:IsA("Folder") then
		markers = markersInst
	else
		markers = Instance.new("Folder")
		markers.Name = "Markers"
		markers.Parent = model
	end

	local boundsInst = markers:FindFirstChild("CameraBounds")
	local boundsPart: BasePart
	if boundsInst ~= nil and boundsInst:IsA("BasePart") then
		boundsPart = boundsInst
	else
		boundsPart = buildMarkerPart(markers, "CameraBounds", CFrame.identity, Color3.fromRGB(160, 180, 220))
	end

	local minX, maxX, minZ, maxZ = computeArenaBounds(dims)
	if typeof(boundsPart:GetAttribute("MinX")) ~= "number" then
		boundsPart:SetAttribute("MinX", minX)
	end
	if typeof(boundsPart:GetAttribute("MaxX")) ~= "number" then
		boundsPart:SetAttribute("MaxX", maxX)
	end
	if typeof(boundsPart:GetAttribute("MinZ")) ~= "number" then
		boundsPart:SetAttribute("MinZ", minZ)
	end
	if typeof(boundsPart:GetAttribute("MaxZ")) ~= "number" then
		boundsPart:SetAttribute("MaxZ", maxZ)
	end

	return markers
end

local function buildLedgePlatform(
	parent: Instance,
	name: string,
	centerX: number,
	centerZ: number,
	heightY: number,
	palette: BiomePresentationRegistry.GrayboxPalette
): ()
	local widthX = 7.5
	local depthZ = 7.5

	makePart({
		Name = name,
		Size = Vector3.new(widthX, heightY, depthZ),
		Color = palette.LedgeColor,
		Material = palette.LedgeMaterial,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		CFrame = CFrame.new(centerX, heightY * 0.5, centerZ),
		Parent = parent,
	})

	-- Matte top lip trim so elevated platforms read cleanly against twilight haze.
	makePart({
		Name = name .. "_Cap",
		Size = Vector3.new(widthX + 0.4, 0.35, depthZ + 0.4),
		Color = palette.LaneTrimColor,
		Material = Enum.Material.Slate,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		CFrame = CFrame.new(centerX, heightY - 0.16, centerZ),
		Parent = parent,
	})

	-- Subtle side step block on the +X side so melee players can hop up cleanly if desired.
	local stepHeight = heightY * 0.5
	makePart({
		Name = name .. "_Step",
		Size = Vector3.new(2.4, stepHeight, 3.6),
		Color = palette.LedgeColor,
		Material = palette.LedgeMaterial,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		CFrame = CFrame.new(centerX + widthX * 0.5 + 1.2, stepHeight * 0.5, centerZ),
		Parent = parent,
	})
end

local function buildArenaBackdrop(
	parent: Instance,
	dims: BiomePresentationRegistry.RoomDimensions,
	palette: BiomePresentationRegistry.GrayboxPalette
): ()
	local halfX = dims.LengthX * 0.5
	local halfZ = dims.DepthZ * 0.5
	local farZ = -halfZ

	-- Low matte retaining rim along -Z (never on +Z camera side!).
	makePart({
		Name = "FarRidgeRim",
		Size = Vector3.new(dims.LengthX + 18, 2.2, 2.6),
		Color = palette.BackdropPrimaryColor,
		Material = palette.BackdropMaterial,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		CFrame = CFrame.new(0, 1.0, farZ - 1.4),
		Parent = parent,
	})

	local spacing = 14
	local count = math.max(4, math.floor((dims.LengthX + 20) / spacing))
	local startX = -halfX - 6
	local stepX = (dims.LengthX + 12) / math.max(1, count - 1)

	if palette.StyleTag == "Forest" then
		-- Matte twilight woodland backdrop: staggered tree trunks, canopy volumes, and mossy outcrops along -Z.
		for i = 1, count do
			local x = startX + (i - 1) * stepX
			local alt = (i % 2 == 0)
			local zDepth = farZ - (if alt then 7.5 else 4.2)
			local trunkHeight = if alt then 18 else 14
			local trunkWidth = if alt then 2.6 else 2.0

			makePart({
				Name = string.format("TreeTrunk_%d", i),
				Size = Vector3.new(trunkWidth, trunkHeight, trunkWidth),
				Color = palette.BackdropPrimaryColor,
				Material = Enum.Material.Wood,
				CanCollide = false,
				CanQuery = false,
				CanTouch = false,
				Anchored = true,
				CFrame = CFrame.new(x, trunkHeight * 0.5, zDepth),
				Parent = parent,
			})

			local canopyW = if alt then 11.5 else 9.0
			local canopyH = if alt then 7.5 else 6.0
			makePart({
				Name = string.format("TreeCanopy_%d", i),
				Size = Vector3.new(canopyW, canopyH, 7.5),
				Color = palette.BackdropSecondaryColor,
				Material = Enum.Material.Slate,
				CanCollide = false,
				CanQuery = false,
				CanTouch = false,
				Anchored = true,
				CFrame = CFrame.new(x, trunkHeight + canopyH * 0.25, zDepth),
				Parent = parent,
			})

			if i % 3 == 1 then
				makePart({
					Name = string.format("MossBoulder_%d", i),
					Size = Vector3.new(4.8, 3.2, 3.6),
					Color = palette.LedgeColor,
					Material = Enum.Material.Rock,
					CanCollide = false,
					CanQuery = false,
					CanTouch = false,
					Anchored = true,
					CFrame = CFrame.new(x + 3.2, 1.5, farZ - 2.6) * CFrame.Angles(0, math.rad(14 * i), 0),
					Parent = parent,
				})
			end
		end
	elseif palette.StyleTag == "Dungeon" then
		-- Muted stone-shadow crypt back wall, buttress pillars, and recessed arches along -Z.
		makePart({
			Name = "CryptBackWall",
			Size = Vector3.new(dims.LengthX + 24, 20, 2.4),
			Color = palette.BackdropPrimaryColor,
			Material = Enum.Material.Concrete,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			Anchored = true,
			CFrame = CFrame.new(0, 10, farZ - 5.2),
			Parent = parent,
		})

		for i = 1, count do
			local x = startX + (i - 1) * stepX
			makePart({
				Name = string.format("CryptPillar_%d", i),
				Size = Vector3.new(3.2, 20.5, 4.2),
				Color = palette.BackdropSecondaryColor,
				Material = Enum.Material.Slate,
				CanCollide = false,
				CanQuery = false,
				CanTouch = false,
				Anchored = true,
				CFrame = CFrame.new(x, 10.25, farZ - 3.4),
				Parent = parent,
			})

			if i % 2 == 0 then
				makePart({
					Name = string.format("WallSconceTrim_%d", i),
					Size = Vector3.new(0.7, 1.6, 0.5),
					Color = palette.AccentColor,
					Material = Enum.Material.Neon,
					Transparency = 0.25,
					CanCollide = false,
					CanQuery = false,
					CanTouch = false,
					Anchored = true,
					CastShadow = false,
					CFrame = CFrame.new(x, 8.2, farZ - 1.25),
					Parent = parent,
				})
			end
		end
	else
		-- Clean muted monolith silhouettes along -Z for default/future Vigil DLC acts.
		for i = 1, count do
			local x = startX + (i - 1) * stepX
			local h = if i % 2 == 0 then 14 else 10
			makePart({
				Name = string.format("BackdropMonolith_%d", i),
				Size = Vector3.new(4.0, h, 3.0),
				Color = if i % 2 == 0 then palette.BackdropPrimaryColor else palette.BackdropSecondaryColor,
				Material = palette.BackdropMaterial,
				CanCollide = false,
				CanQuery = false,
				CanTouch = false,
				Anchored = true,
				CFrame = CFrame.new(x, h * 0.5, farZ - 4.5),
				Parent = parent,
			})
		end
	end
end

local function buildGrayboxArena(
	actId: string,
	arenaId: string,
	nodeType: string,
	roomDimensions: BiomePresentationRegistry.RoomDimensions?
): Model
	local biome = BiomePresentationRegistry:GetBiome(actId)
	local dims = roomDimensions or BiomePresentationRegistry:GetRoomDimensions(actId, nodeType)
	local palette = biome.Palette

	local halfX = dims.LengthX * 0.5
	local halfZ = dims.DepthZ * 0.5
	local wallPadding = math.max(3, dims.WallPadding)
	local maxSafeSpreadZ = math.max(4, halfZ - wallPadding - 2.0)
	local spreadZ = math.min(dims.SpawnSpreadZ, maxSafeSpreadZ * 2)

	local model = Instance.new("Model")
	model.Name = arenaId
	model:SetAttribute("AssetId", arenaId)
	model:SetAttribute("ActId", biome.ActId)
	model:SetAttribute("NodeType", nodeType)
	model:SetAttribute("AssetCategory", "Arenas")
	model:SetAttribute("IsGrayboxFallback", true)

	local geometryFolder = Instance.new("Folder")
	geometryFolder.Name = "Geometry"
	geometryFolder.Parent = model

	-- 1. Main matte playable floor (top surface at Y = 0).
	local floor = makePart({
		Name = "ArenaFloor",
		Size = Vector3.new(dims.LengthX, 2, dims.DepthZ),
		Color = palette.FloorColor,
		Material = palette.FloorMaterial,
		CanCollide = true,
		CanQuery = true,
		CanTouch = true,
		Anchored = true,
		Massless = false,
		CFrame = CFrame.new(0, -1, 0),
		Parent = geometryFolder,
	})
	model.PrimaryPart = floor

	-- Subtle central path strip + edge curbs along X so open-clearing entry -> exit reads crisply.
	makePart({
		Name = "CenterTrailStrip",
		Size = Vector3.new(dims.LengthX - 2, 0.12, math.clamp(dims.DepthZ * 0.24, 7.0, 13.0)),
		Color = palette.TrailColor,
		Material = palette.TrailMaterial,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = CFrame.new(0, -0.02, 0),
		Parent = geometryFolder,
	})

	for _, sideZ in ipairs({ -1, 1 }) do
		makePart({
			Name = if sideZ < 0 then "FarFloorCurb" else "NearFloorCurb",
			Size = Vector3.new(dims.LengthX, 0.45, 0.8),
			Color = palette.LaneTrimColor,
			Material = Enum.Material.Slate,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			Anchored = true,
			CastShadow = false,
			CFrame = CFrame.new(0, 0.14, sideZ * (halfZ - 0.4)),
			Parent = geometryFolder,
		})
	end

	-- 2. Faux trail extensions on -X (entry) and +X (exit) so the clearing sits along a continuous path.
	local trailLen = 28
	local trailWidth = math.clamp(dims.DepthZ * 0.32, 10.0, 16.0)
	for _, dirX in ipairs({ -1, 1 }) do
		local extName = if dirX < 0 then "EntryTrailExtension" else "ExitTrailExtension"
		makePart({
			Name = extName,
			Size = Vector3.new(trailLen, 1.9, trailWidth),
			Color = palette.TrailColor,
			Material = palette.TrailMaterial,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			Anchored = true,
			CFrame = CFrame.new(dirX * (halfX + trailLen * 0.5), -1.05, 0),
			Parent = geometryFolder,
		})

		-- Matte threshold posts framing the -Z side of the entry/exit mouth (zero +Z camera occlusion).
		makePart({
			Name = if dirX < 0 then "EntryGatePost" else "ExitGatePost",
			Size = Vector3.new(1.8, 7.5, 1.8),
			Color = palette.LedgeColor,
			Material = palette.LedgeMaterial,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			Anchored = true,
			CFrame = CFrame.new(dirX * (halfX - 0.8), 3.75, -trailWidth * 0.5 - 1.2),
			Parent = geometryFolder,
		})
	end

	-- 3. Invisible Z-depth and X-edge clip walls keeping characters safely inside the 2.5D lane.
	local clipWalls = Instance.new("Folder")
	clipWalls.Name = "ClipWalls"
	clipWalls.Parent = model

	local wallHeight = 32
	local wallThick = 2
	makePart({
		Name = "ClipWall_FarZ",
		Size = Vector3.new(dims.LengthX + wallThick * 2, wallHeight, wallThick),
		Color = Color3.fromRGB(255, 255, 255),
		Transparency = 1,
		CanCollide = true,
		CanQuery = true,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = CFrame.new(0, wallHeight * 0.5 - 1, -(halfZ + wallThick * 0.5)),
		Parent = clipWalls,
	})
	makePart({
		Name = "ClipWall_NearZ",
		Size = Vector3.new(dims.LengthX + wallThick * 2, wallHeight, wallThick),
		Color = Color3.fromRGB(255, 255, 255),
		Transparency = 1,
		CanCollide = true,
		CanQuery = true,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = CFrame.new(0, wallHeight * 0.5 - 1, halfZ + wallThick * 0.5),
		Parent = clipWalls,
	})
	makePart({
		Name = "ClipWall_EntryX",
		Size = Vector3.new(wallThick, wallHeight, dims.DepthZ + wallThick * 2),
		Color = Color3.fromRGB(255, 255, 255),
		Transparency = 1,
		CanCollide = true,
		CanQuery = true,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = CFrame.new(-(halfX + wallThick * 0.5), wallHeight * 0.5 - 1, 0),
		Parent = clipWalls,
	})
	makePart({
		Name = "ClipWall_ExitX",
		Size = Vector3.new(wallThick, wallHeight, dims.DepthZ + wallThick * 2),
		Color = Color3.fromRGB(255, 255, 255),
		Transparency = 1,
		CanCollide = true,
		CanQuery = true,
		CanTouch = false,
		Anchored = true,
		CastShadow = false,
		CFrame = CFrame.new(halfX + wallThick * 0.5, wallHeight * 0.5 - 1, 0),
		Parent = clipWalls,
	})

	-- 4. Subtle visual backdrop silhouettes strictly along -Z (never blocking camera on +Z).
	local backdropFolder = Instance.new("Folder")
	backdropFolder.Name = "Backdrop"
	backdropFolder.Parent = model
	buildArenaBackdrop(backdropFolder, dims, palette)

	-- 5. Standardized Markers folder (anchored invisible parts).
	local markers = ensureArenaMarkersContract(model, dims)

	-- PlayerSpawn_1..3 on the -X entry side, spread gently in Z, facing +X.
	local playerBaseX = -halfX + wallPadding + 4.5
	local playerSpreadZ = math.clamp(spreadZ * 0.24, 3.5, math.min(6.5, maxSafeSpreadZ * 0.45))
	local playerSlots: { Vector3 } = {
		Vector3.new(playerBaseX, 0, 0),
		Vector3.new(playerBaseX - 2.0, 0, -playerSpreadZ),
		Vector3.new(playerBaseX - 2.0, 0, playerSpreadZ),
	}
	for i, pos in ipairs(playerSlots) do
		local cf = CFrame.lookAt(pos, pos + Vector3.new(1, 0, 0))
		buildMarkerPart(markers, string.format("PlayerSpawn_%d", i), cf, Color3.fromRGB(80, 210, 120))
	end

	-- Collect positive elevation variants for raised Combat/Elite/Boss/Start ledges.
	local positiveElevations: { number } = {}
	for _, elev in ipairs(dims.ElevationVariants) do
		if elev > 0.5 then
			table.insert(positiveElevations, elev)
		end
	end
	local primaryLedgeHeight = if #positiveElevations >= 1 then positiveElevations[1] else 0
	local secondaryLedgeHeight = if #positiveElevations >= 2 then positiveElevations[2] else 0

	-- EnemySpawn_1..6 distributed across the wider open XZ clearing (keeping -X entry, +X exit,
	-- -Z backdrop & raised ledges on the far half so +Z camera sightlines stay completely open).
	local enemyZBand = math.min(spreadZ * 0.5, maxSafeSpreadZ)
	local enemyCoords: { { X: number, Y: number, Z: number, HasLedge: boolean } }

	if nodeType == "Start" then
		-- Position EnemySpawn_1 (ground) and EnemySpawn_2 (elevated ledge) comfortably ahead of PlayerSpawn_1
		-- so Studio Training Dummies sit cleanly in frame for melee, 360° XZ aim, and auto-pitch testing.
		local s1X = math.min(playerBaseX + 15.0, -3.0)
		local s2X = math.min(playerBaseX + 23.0, 5.5)
		local s2Z = -math.min(8.5, enemyZBand * 0.72)
		enemyCoords = {
			{ X = s1X, Y = 0, Z = 0, HasLedge = false },
			{ X = s2X, Y = primaryLedgeHeight, Z = s2Z, HasLedge = primaryLedgeHeight > 0 },
			{ X = 6.0, Y = 0, Z = enemyZBand * 0.72, HasLedge = false },
			{ X = 12.0, Y = 0, Z = -enemyZBand * 0.15, HasLedge = false },
			{ X = 16.0, Y = 0, Z = -enemyZBand * 0.70, HasLedge = false },
			{ X = 17.0, Y = 0, Z = enemyZBand * 0.62, HasLedge = false },
		}
	else
		local enemyStartX = math.max(2.0, halfX * 0.06)
		local enemyEndX = math.max(enemyStartX + 16.0, halfX - wallPadding - 8.5)
		local midX = (enemyStartX + enemyEndX) * 0.5

		enemyCoords = {
			{ X = enemyStartX, Y = 0, Z = 0, HasLedge = false },
			{ X = midX - 2.0, Y = primaryLedgeHeight, Z = -enemyZBand * 0.72, HasLedge = primaryLedgeHeight > 0 },
			{ X = enemyStartX + 3.5, Y = 0, Z = enemyZBand * 0.68, HasLedge = false },
			{ X = midX + 3.0, Y = 0, Z = enemyZBand * 0.16, HasLedge = false },
			{ X = enemyEndX - 1.5, Y = secondaryLedgeHeight, Z = -enemyZBand * 0.68, HasLedge = secondaryLedgeHeight > 0 },
			{ X = enemyEndX - 1.0, Y = 0, Z = enemyZBand * 0.66, HasLedge = false },
		}
	end

	local ledgeMaxZ = math.max(2.0, halfZ - wallPadding - 4.5)
	local ledgeMinX = -halfX + wallPadding + 4.5
	local ledgeMaxX = math.max(ledgeMinX, halfX - wallPadding - 7.0)

	local ledgeIndex = 0
	for i, slot in ipairs(enemyCoords) do
		local clampedX: number
		local clampedZ: number
		if slot.HasLedge and slot.Y > 0.5 then
			clampedX = math.clamp(slot.X, ledgeMinX, ledgeMaxX)
			clampedZ = math.clamp(slot.Z, -ledgeMaxZ, ledgeMaxZ)
			ledgeIndex += 1
			buildLedgePlatform(geometryFolder, string.format("RaisedLedge_%d", ledgeIndex), clampedX, clampedZ, slot.Y, palette)
		else
			clampedX = math.clamp(slot.X, -halfX + wallPadding + 2, halfX - wallPadding - 4)
			clampedZ = math.clamp(slot.Z, -maxSafeSpreadZ, maxSafeSpreadZ)
		end

		local pos = Vector3.new(clampedX, slot.Y, clampedZ)
		local cf = CFrame.lookAt(pos, pos + Vector3.new(-1, 0, 0))
		local marker = buildMarkerPart(markers, string.format("EnemySpawn_%d", i), cf, Color3.fromRGB(235, 85, 85))
		marker:SetAttribute("ElevationY", slot.Y)
	end

	-- Interact_Anchor (center-right for Event/Puzzle/Campfire props) facing -X toward entering party.
	local interactPos = Vector3.new(math.min(6.0, halfX * 0.18), 0, -math.min(3.0, maxSafeSpreadZ * 0.25))
	buildMarkerPart(
		markers,
		"Interact_Anchor",
		CFrame.lookAt(interactPos, interactPos + Vector3.new(-1, 0, 0)),
		Color3.fromRGB(245, 200, 75)
	)

	-- Exit_Portal at far +X edge facing -X.
	local exitPos = Vector3.new(halfX - wallPadding - 1.5, 0, 0)
	buildMarkerPart(
		markers,
		"Exit_Portal",
		CFrame.lookAt(exitPos, exitPos + Vector3.new(-1, 0, 0)),
		Color3.fromRGB(115, 225, 255)
	)

	-- Author WorldPivot cleanly on the floor surface at (0, 0, 0) to match Blender export contract.
	model.WorldPivot = CFrame.identity
	return model
end

local function buildGrayboxProp(propId: string): Model
	local model = Instance.new("Model")
	model.Name = propId
	model:SetAttribute("AssetId", propId)
	model:SetAttribute("AssetCategory", "Props")
	model:SetAttribute("IsGrayboxFallback", true)

	local lowerId = string.lower(propId)
	local isCampfire = string.find(lowerId, "campfire", 1, true) ~= nil
	local isPuzzle = string.find(lowerId, "puzzle", 1, true) ~= nil
		or string.find(lowerId, "obelisk", 1, true) ~= nil
		or string.find(lowerId, "sundial", 1, true) ~= nil
	local isEvent = string.find(lowerId, "event", 1, true) ~= nil
		or string.find(lowerId, "shrine", 1, true) ~= nil
		or string.find(lowerId, "altar", 1, true) ~= nil
		or string.find(lowerId, "cache", 1, true) ~= nil

	if isCampfire then
		-- Distinct Campfire silhouette: stone fire ring, crossed charred logs, warm glowing ember core + PointLight.
		local hearth = makePart({
			Name = "HearthBase",
			Size = Vector3.new(0.55, 5.2, 5.2),
			Color = Color3.fromRGB(68, 64, 62),
			Material = Enum.Material.Cobblestone,
			Shape = Enum.PartType.Cylinder,
			CanCollide = true,
			CanQuery = true,
			CanTouch = true,
			Anchored = true,
			Massless = false,
			CFrame = CFrame.new(0, 0.275, 0) * CFrame.Angles(0, 0, math.rad(90)),
			Parent = model,
		})
		model.PrimaryPart = hearth

		for i = 1, 8 do
			local angle = (i / 8) * math.pi * 2
			makePart({
				Name = string.format("HearthStone_%d", i),
				Size = Vector3.new(1.1, 0.85, 0.9),
				Color = Color3.fromRGB(92, 96, 100),
				Material = Enum.Material.Rock,
				CanCollide = false,
				CanQuery = false,
				Anchored = true,
				CFrame = CFrame.new(math.cos(angle) * 2.15, 0.65, math.sin(angle) * 2.15) * CFrame.Angles(0, -angle, 0),
				Parent = model,
			})
		end

		for i = 1, 3 do
			local angle = math.rad(60 * (i - 1))
			makePart({
				Name = string.format("FireLog_%d", i),
				Size = Vector3.new(2.8, 0.45, 0.5),
				Color = Color3.fromRGB(58, 42, 34),
				Material = Enum.Material.Wood,
				CanCollide = false,
				CanQuery = false,
				Anchored = true,
				CFrame = CFrame.new(0, 0.72, 0) * CFrame.Angles(math.rad(16), angle, math.rad(8)),
				Parent = model,
			})
		end

		local flameCore = makePart({
			Name = "EmberCore",
			Size = Vector3.new(1.5, 2.0, 1.5),
			Color = Color3.fromRGB(248, 138, 52),
			Material = Enum.Material.Neon,
			Transparency = 0.12,
			CanCollide = false,
			CanQuery = false,
			Anchored = true,
			CastShadow = false,
			CFrame = CFrame.new(0, 1.45, 0) * CFrame.Angles(0, math.rad(45), 0),
			Parent = model,
		})

		local light = Instance.new("PointLight")
		light.Color = Color3.fromRGB(255, 168, 92)
		light.Brightness = 2.4
		light.Range = 20
		light.Parent = flameCore

		-- HearthBase is rotated 90 deg on Z (cylinder), so place PromptAnchor cleanly on a dedicated upright anchor part.
		local anchorHost = makePart({
			Name = "PromptHost",
			Size = Vector3.new(0.5, 0.5, 0.5),
			Color = Color3.fromRGB(255, 255, 255),
			Transparency = 1,
			CanCollide = false,
			CanQuery = false,
			Anchored = true,
			CastShadow = false,
			CFrame = CFrame.new(0, 3.0, 0),
			Parent = model,
		})
		createAttachment(anchorHost, "PromptAnchor", CFrame.identity)
	elseif isPuzzle then
		-- Distinct Puzzle Shrine silhouette: wide stone dais, 3 rune obelisk pillars, hovering arcane orb.
		local dais = makePart({
			Name = "PuzzleDais",
			Size = Vector3.new(6.4, 0.8, 6.4),
			Color = Color3.fromRGB(80, 86, 98),
			Material = Enum.Material.Slate,
			CanCollide = true,
			CanQuery = true,
			CanTouch = true,
			Anchored = true,
			Massless = false,
			CFrame = CFrame.new(0, 0.4, 0),
			Parent = model,
		})
		model.PrimaryPart = dais

		for i = 1, 3 do
			local angle = math.rad(-90 + (i - 1) * 120)
			local px = math.cos(angle) * 2.15
			local pz = math.sin(angle) * 2.15
			makePart({
				Name = string.format("RuneObelisk_%d", i),
				Size = Vector3.new(1.05, 4.4, 1.05),
				Color = Color3.fromRGB(96, 104, 118),
				Material = Enum.Material.Cobblestone,
				CanCollide = true,
				CanQuery = true,
				Anchored = true,
				CFrame = CFrame.new(px, 2.8, pz) * CFrame.Angles(0, -angle, 0),
				Parent = model,
			})
			makePart({
				Name = string.format("RuneGlyph_%d", i),
				Size = Vector3.new(0.25, 1.4, 0.55),
				Color = Color3.fromRGB(115, 212, 255),
				Material = Enum.Material.Neon,
				CanCollide = false,
				CanQuery = false,
				Anchored = true,
				CastShadow = false,
				CFrame = CFrame.new(px * 0.72, 3.2, pz * 0.72) * CFrame.Angles(0, -angle, 0),
				Parent = model,
			})
		end

		local focusOrb = makePart({
			Name = "ArcaneFocus",
			Size = Vector3.new(1.4, 1.4, 1.4),
			Color = Color3.fromRGB(135, 224, 255),
			Material = Enum.Material.Neon,
			Shape = Enum.PartType.Ball,
			CanCollide = false,
			CanQuery = false,
			Anchored = true,
			CastShadow = false,
			CFrame = CFrame.new(0, 3.8, 0),
			Parent = model,
		})

		local light = Instance.new("PointLight")
		light.Color = Color3.fromRGB(120, 212, 255)
		light.Brightness = 1.8
		light.Range = 16
		light.Parent = focusOrb

		createAttachment(dais, "PromptAnchor", CFrame.new(0, 3.6, 0))
	elseif isEvent then
		-- Distinct Event Shrine silhouette: stepped monolith altar + floating emerald/amber sigil diamond.
		local plinth = makePart({
			Name = "ShrinePlinth",
			Size = Vector3.new(4.8, 0.9, 4.2),
			Color = Color3.fromRGB(78, 86, 82),
			Material = Enum.Material.Cobblestone,
			CanCollide = true,
			CanQuery = true,
			CanTouch = true,
			Anchored = true,
			Massless = false,
			CFrame = CFrame.new(0, 0.45, 0),
			Parent = model,
		})
		model.PrimaryPart = plinth

		makePart({
			Name = "ShrineMonolith",
			Size = Vector3.new(2.0, 5.2, 1.5),
			Color = Color3.fromRGB(90, 98, 94),
			Material = Enum.Material.Slate,
			CanCollide = true,
			CanQuery = true,
			Anchored = true,
			CFrame = CFrame.new(0, 3.4, 0),
			Parent = model,
		})

		local sigil = makePart({
			Name = "ShrineSigil",
			Size = Vector3.new(1.2, 1.2, 1.2),
			Color = Color3.fromRGB(122, 224, 168),
			Material = Enum.Material.Neon,
			CanCollide = false,
			CanQuery = false,
			Anchored = true,
			CastShadow = false,
			CFrame = CFrame.new(0, 6.8, 0) * CFrame.Angles(math.rad(45), math.rad(45), 0),
			Parent = model,
		})

		local light = Instance.new("PointLight")
		light.Color = Color3.fromRGB(126, 228, 174)
		light.Brightness = 1.8
		light.Range = 16
		light.Parent = sigil

		createAttachment(plinth, "PromptAnchor", CFrame.new(0, 3.6, 0))
	else
		local body = makePart({
			Name = "PropBody",
			Size = Vector3.new(3, 3.5, 3),
			Color = Color3.fromRGB(118, 126, 136),
			Material = Enum.Material.Cobblestone,
			CanCollide = true,
			CanQuery = true,
			CanTouch = true,
			Anchored = true,
			Massless = false,
			CFrame = CFrame.new(0, 1.75, 0),
			Parent = model,
		})
		model.PrimaryPart = body

		createAttachment(body, "PromptAnchor", CFrame.new(0, 2.2, 0))
	end

	model.WorldPivot = CFrame.identity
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

function AssetRegistry:GetArena(
	actId: string?,
	arenaId: string?,
	nodeType: string?,
	roomDimensions: BiomePresentationRegistry.RoomDimensions?
): Model
	local resolvedActId = BiomePresentationRegistry:ResolveBiomeId(actId)
	local resolvedNodeType = if nodeType ~= nil and nodeType ~= "" then nodeType else "Combat"
	local resolvedArenaId = if arenaId ~= nil and arenaId ~= ""
		then arenaId
		else BiomePresentationRegistry:PickArenaId(resolvedActId, resolvedNodeType, resolvedNodeType, 0)
	local dims = roomDimensions or BiomePresentationRegistry:GetRoomDimensions(resolvedActId, resolvedNodeType)

	local template = findArenaTemplate(resolvedActId, resolvedArenaId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned.Name = resolvedArenaId
		cloned:SetAttribute("AssetId", resolvedArenaId)
		cloned:SetAttribute("ActId", resolvedActId)
		cloned:SetAttribute("NodeType", resolvedNodeType)
		cloned:SetAttribute("AssetCategory", "Arenas")
		ensureArenaMarkersContract(cloned, dims)
		return cloned
	end

	return buildGrayboxArena(resolvedActId, resolvedArenaId, resolvedNodeType, dims)
end

function AssetRegistry:GetArenaModel(arenaId: string): Model
	return AssetRegistry:GetArena(ContentIds.Acts.Act1_Forest, arenaId, "Combat", nil)
end

function AssetRegistry:GetProp(propId: string): Model
	local template = findAssetTemplate("Props", propId)
	if template ~= nil and template:IsA("Model") then
		local cloned = template:Clone()
		cloned:SetAttribute("AssetId", propId)
		cloned:SetAttribute("AssetCategory", "Props")
		local existingPromptAnchor = cloned:FindFirstChild("PromptAnchor", true)
		if existingPromptAnchor == nil or not existingPromptAnchor:IsA("Attachment") then
			local primary = ensurePrimaryPart(cloned)
			createAttachment(primary, "PromptAnchor", CFrame.new(0, primary.Size.Y * 0.6, 0))
		end
		return cloned
	end
	return buildGrayboxProp(propId)
end

function AssetRegistry:GetPropModel(propId: string): Model
	return AssetRegistry:GetProp(propId)
end

return AssetRegistry
