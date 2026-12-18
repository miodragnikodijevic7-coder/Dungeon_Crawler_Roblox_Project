--!strict

-- Client Automatic Ground Z-Depth Shadow Controller (`ShadowController.luau`).
-- Runs on RenderStepped to track every player character and every Model inside Workspace/ActiveEncounter,
-- raycasting downward from each entity's HumanoidRootPart (ignoring characters, projectiles, VFX, and
-- shadows) to pin a clean dark matte circular shadow disc at `floorY + 0.04` that subtly shrinks and
-- softens with height above ground. Zero content or Blender setup required.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

type TrackedEntity = {
	Model: Model,
	RootPart: BasePart,
	Humanoid: Humanoid?,
	IsPlayer: boolean,
}

type ShadowEntry = {
	Part: Part,
	BaseDiameter: number,
	NominalFootOffset: number,
}

local SHADOWS_FOLDER_NAME = "EntityShadows"
local ENCOUNTER_FOLDER_NAME = "ActiveEncounter"
local PROJECTILES_FOLDER_NAME = "CombatProjectiles"
local VFX_FOLDER_NAME = "CombatVfx"

local SHADOW_SURFACE_OFFSET_Y = 0.04
local SHADOW_THICKNESS = 0.05
local SHADOW_COLOR = Color3.fromRGB(10, 12, 16)
local BASE_TRANSPARENCY = 0.42
local MAX_TRANSPARENCY = 0.78
local HEIGHT_SHRINK_PER_STUD = 0.045
local HEIGHT_FADE_PER_STUD = 0.025
local MIN_HEIGHT_SCALE = 0.50
local PLAYER_BASE_DIAMETER = 3.6
local MAX_RAY_DISTANCE = 64.0
local RAY_START_OFFSET_Y = 0.5

local HORIZONTAL_CYLINDER_ROT = CFrame.Angles(0, 0, math.rad(90))

local _running = false
local _renderConn: RBXScriptConnection? = nil
local _shadowFolder: Folder? = nil
local _shadowsByModel: { [Model]: ShadowEntry } = {}
local _rayParams = RaycastParams.new()
_rayParams.FilterType = Enum.RaycastFilterType.Exclude
_rayParams.RespectCanCollide = true

local function getOrCreateShadowFolder(): Folder
	if _shadowFolder ~= nil and _shadowFolder.Parent ~= nil then
		return _shadowFolder
	end
	local existing = Workspace:FindFirstChild(SHADOWS_FOLDER_NAME)
	if existing ~= nil and existing:IsA("Folder") then
		_shadowFolder = existing
		return existing
	end
	local folder = Instance.new("Folder")
	folder.Name = SHADOWS_FOLDER_NAME
	folder.Parent = Workspace
	_shadowFolder = folder
	return folder
end

local function resolveModelRoot(model: Model): BasePart?
	local hrp = model:FindFirstChild("HumanoidRootPart")
	if hrp ~= nil and hrp:IsA("BasePart") then
		return hrp
	end
	local primary = model.PrimaryPart
	if primary ~= nil then
		return primary
	end
	return nil
end

local function createShadowDisc(name: string, diameter: number): Part
	local part = Instance.new("Part")
	part.Name = "Shadow_" .. name
	part.Shape = Enum.PartType.Cylinder
	part.Size = Vector3.new(SHADOW_THICKNESS, diameter, diameter)
	part.Color = SHADOW_COLOR
	part.Material = Enum.Material.SmoothPlastic
	part.Reflectance = 0
	part.Transparency = BASE_TRANSPARENCY
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Massless = true
	part.Parent = getOrCreateShadowFolder()
	return part
end

local function computeEntityShadowMetrics(tracked: TrackedEntity): (number, number)
	local hrp = tracked.RootPart
	if tracked.IsPlayer then
		local footOffset = if tracked.Humanoid ~= nil
			then math.max(2.0, tracked.Humanoid.HipHeight + hrp.Size.Y * 0.5)
			else math.max(2.0, hrp.Size.Y * 0.5 + 2.0)
		return PLAYER_BASE_DIAMETER, footOffset
	end

	local footprint = math.max(hrp.Size.X, hrp.Size.Z)
	local baseDiameter = math.clamp(footprint * 1.35, 3.0, 9.5)

	local bbCF, bbSize = tracked.Model:GetBoundingBox()
	local bottomY = bbCF.Position.Y - bbSize.Y * 0.5
	local footOffset = math.max(hrp.Size.Y * 0.5, hrp.Position.Y - bottomY)
	return baseDiameter, footOffset
end

local function ensureShadowEntry(tracked: TrackedEntity): ShadowEntry
	local existing = _shadowsByModel[tracked.Model]
	if existing ~= nil and existing.Part.Parent ~= nil then
		if tracked.IsPlayer and tracked.Humanoid ~= nil then
			existing.NominalFootOffset = math.max(2.0, tracked.Humanoid.HipHeight + tracked.RootPart.Size.Y * 0.5)
		end
		return existing
	end

	if existing ~= nil and existing.Part.Parent ~= nil then
		existing.Part:Destroy()
	end

	local baseDiameter, footOffset = computeEntityShadowMetrics(tracked)
	local entry: ShadowEntry = {
		Part = createShadowDisc(tracked.Model.Name, baseDiameter),
		BaseDiameter = baseDiameter,
		NominalFootOffset = footOffset,
	}
	_shadowsByModel[tracked.Model] = entry
	return entry
end

local function destroyAllShadows(): ()
	for model, entry in pairs(_shadowsByModel) do
		if entry.Part.Parent ~= nil then
			entry.Part:Destroy()
		end
		_shadowsByModel[model] = nil
	end
	if _shadowFolder ~= nil and _shadowFolder.Parent ~= nil then
		_shadowFolder:Destroy()
	end
	_shadowFolder = nil
end

local function updateShadows(_dt: number): ()
	if not _running then
		return
	end

	local shadowFolder = getOrCreateShadowFolder()
	local trackedList: { TrackedEntity } = {}
	local activeModels: { [Model]: boolean } = {}
	local excludeList: { Instance } = { shadowFolder }

	local projectilesFolder = Workspace:FindFirstChild(PROJECTILES_FOLDER_NAME)
	if projectilesFolder ~= nil then
		table.insert(excludeList, projectilesFolder)
	end
	local vfxFolder = Workspace:FindFirstChild(VFX_FOLDER_NAME)
	if vfxFolder ~= nil then
		table.insert(excludeList, vfxFolder)
	end

	-- 1. Track all player characters.
	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character ~= nil and character.Parent ~= nil then
			table.insert(excludeList, character)
			local hrp = resolveModelRoot(character)
			if hrp ~= nil then
				activeModels[character] = true
				table.insert(trackedList, {
					Model = character,
					RootPart = hrp,
					Humanoid = character:FindFirstChildOfClass("Humanoid"),
					IsPlayer = true,
				})
			end
		end
	end

	-- 2. Track every Model inside Workspace/ActiveEncounter (excluding each entity Model individually
	--    so walkable non-Model platform Parts like TrainingPlatform_Elevated still receive shadows).
	local encounterFolder = Workspace:FindFirstChild(ENCOUNTER_FOLDER_NAME)
	if encounterFolder ~= nil then
		for _, child in ipairs(encounterFolder:GetChildren()) do
			if child:IsA("Model") then
				table.insert(excludeList, child)
				if not activeModels[child] then
					local hrp = resolveModelRoot(child)
					if hrp ~= nil then
						activeModels[child] = true
						table.insert(trackedList, {
							Model = child,
							RootPart = hrp,
							Humanoid = child:FindFirstChildOfClass("Humanoid"),
							IsPlayer = false,
						})
					end
				end
			end
		end
	end

	-- 3. Remove shadows for despawned / departed models.
	for model, entry in pairs(_shadowsByModel) do
		if not activeModels[model] or model.Parent == nil then
			if entry.Part.Parent ~= nil then
				entry.Part:Destroy()
			end
			_shadowsByModel[model] = nil
		end
	end

	if #trackedList == 0 then
		return
	end

	_rayParams.FilterDescendantsInstances = excludeList
	local rayDir = Vector3.new(0, -MAX_RAY_DISTANCE, 0)

	-- 4. Raycast straight down from each entity's HumanoidRootPart and pin shadow disc at floorY + 0.04.
	for _, tracked in ipairs(trackedList) do
		local entry = ensureShadowEntry(tracked)
		local rootPos = tracked.RootPart.Position
		local rayOrigin = Vector3.new(rootPos.X, rootPos.Y + RAY_START_OFFSET_Y, rootPos.Z)
		local hit = Workspace:Raycast(rayOrigin, rayDir, _rayParams)

		if hit ~= nil then
			local floorY = hit.Position.Y
			local heightAboveGround = math.max(0, (rootPos.Y - floorY) - entry.NominalFootOffset)
			local scale = math.clamp(1.0 - heightAboveGround * HEIGHT_SHRINK_PER_STUD, MIN_HEIGHT_SCALE, 1.0)
			local diameter = entry.BaseDiameter * scale
			local transparency = math.clamp(
				BASE_TRANSPARENCY + heightAboveGround * HEIGHT_FADE_PER_STUD,
				BASE_TRANSPARENCY,
				MAX_TRANSPARENCY
			)

			local disc = entry.Part
			disc.Size = Vector3.new(SHADOW_THICKNESS, diameter, diameter)
			disc.CFrame = CFrame.new(rootPos.X, floorY + SHADOW_SURFACE_OFFSET_Y, rootPos.Z) * HORIZONTAL_CYLINDER_ROT
			disc.Transparency = transparency
		else
			entry.Part.Transparency = 1
		end
	end
end

local ShadowController = {}

function ShadowController:Start(): ()
	if _running then
		return
	end
	_running = true
	getOrCreateShadowFolder()
	_renderConn = RunService.RenderStepped:Connect(updateShadows)
end

function ShadowController:Stop(): ()
	if not _running then
		return
	end
	_running = false
	if _renderConn ~= nil then
		_renderConn:Disconnect()
		_renderConn = nil
	end
	destroyAllShadows()
end

return ShadowController
