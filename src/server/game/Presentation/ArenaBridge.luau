--!strict

-- Server Physical Map Bridge coordinating RunDirector / RunBus / WorldBridge with physical 2.5D arenas:
--   1. Deterministically picks ArenaId from BiomePresentationRegistry per NodeId and mounts Workspace/ActiveArena.
--   2. Stamps ActId, ActIndex, NodeId, NodeType, ArenaId, and RoomGeneration attributes for client Camera/Atmosphere.
--   3. Teleports active party members cleanly to PlayerSpawn_1..3 facing +X on room entry.
--   4. Exposes GetEnemySpawnCFrame(slotIndex) and hooks WorldBridge so monsters/bosses place onto EnemySpawn_1..6.
--   5. Spawns Event/Puzzle/Campfire props at Interact_Anchor with ProximityPrompts emitting "InteractPromptTriggered".
--   6. Manages visible Exit_Portal beacon + ProximityPrompt activating on clear/MapSelect/Extraction ("ExitPortalTriggered").
--   7. Keeps Studio Training Dummies strictly in the initial Act 1 Start clearing and despawns them on real encounters.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")

local AssetRegistry = require(ReplicatedStorage.Shared.Assets.AssetRegistry)
local BiomePresentationRegistry = require(ReplicatedStorage.Shared.Assets.BiomePresentationRegistry)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local RunDirector = require(script.Parent.Parent.Systems.RunDirector)
local WorldBridge = require(script.Parent.WorldBridge)

local ACTIVE_ARENA_NAME = "ActiveArena"
local ARENA_ORIGIN_Y = 0.25 -- Slight vertical lift avoids Z-fighting with any default Y=0 Studio Baseplate.
local DEFAULT_PLAYABLE_INSET_STUDS = 2.5 -- Inset inside ClipWalls so enemies never clip perimeter walls.

local PORTAL_INACTIVE_COLOR = Color3.fromRGB(62, 70, 82)
local PORTAL_ACTIVE_COLOR = Color3.fromRGB(92, 224, 255)
local PORTAL_EXTRACTION_COLOR = Color3.fromRGB(224, 152, 255)

type PortalVisualRefs = {
	Model: Model,
	CorePart: Part,
	Light: PointLight,
	Prompt: ProximityPrompt,
}

local _initialized = false
local _roomGeneration = 0
local _currentRoomKey: string? = nil
local _currentActId: string = "Act1_Forest"
local _currentActIndex: number = 1
local _currentNodeId: string = ""
local _currentNodeType: BiomePresentationRegistry.ArenaNodeType = "Start"
local _currentArenaId: string = ""
local _currentEncounterId: string? = nil
local _currentPhase: RunTypes.RunPhase = "MapSelect"

local _activeArena: Model? = nil
local _portalVisual: PortalVisualRefs? = nil
local _arenaConnections: { RBXScriptConnection } = {}
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}

local function disconnectArenaConnections(): ()
	for _, conn in ipairs(_arenaConnections) do
		conn:Disconnect()
	end
	table.clear(_arenaConnections)
end

local function disconnectRunBusHandles(): ()
	for _, handle in ipairs(_runBusHandles) do
		handle:Disconnect()
	end
	table.clear(_runBusHandles)
end

local function findMarker(arena: Model?, markerName: string): BasePart?
	if arena == nil or arena.Parent == nil then
		return nil
	end
	local markers = arena:FindFirstChild("Markers")
	if markers ~= nil then
		local direct = markers:FindFirstChild(markerName)
		if direct ~= nil and direct:IsA("BasePart") then
			return direct
		end
	end
	local fallback = arena:FindFirstChild(markerName, true)
	if fallback ~= nil and fallback:IsA("BasePart") then
		return fallback
	end
	return nil
end

local function computeBottomOffset(model: Model): number
	local primary = model.PrimaryPart
	local bbCF, bbSize = model:GetBoundingBox()
	local bottomY = bbCF.Position.Y - bbSize.Y * 0.5
	if primary ~= nil then
		return math.max(0, primary.Position.Y - bottomY)
	end
	return math.max(0, bbSize.Y * 0.5)
end

local function placeModelFlushOnMarker(model: Model, markerCF: CFrame): ()
	local pivot = model:GetPivot()
	local bbCF, bbSize = model:GetBoundingBox()
	local bottomY = bbCF.Position.Y - bbSize.Y * 0.5
	local pivotToBottom = pivot.Position.Y - bottomY
	if math.abs(pivotToBottom) < 1e-3 and model.PrimaryPart ~= nil then
		-- Ensure custom models whose WorldPivot is at PrimaryPart center still rest cleanly on surface.
		local primaryBottom = computeBottomOffset(model)
		if (pivot.Position - model.PrimaryPart.Position).Magnitude < 0.05 then
			pivotToBottom = primaryBottom
		end
	end
	local targetCF = CFrame.new(markerCF.Position + Vector3.new(0, pivotToBottom, 0)) * markerCF.Rotation
	model:PivotTo(targetCF)
end

local function resolveParticipantPlayersOrdered(): { Player }
	local ordered: { Player } = {}
	local seen: { [number]: boolean } = {}
	local runState = RunDirector:GetRunState()

	if runState ~= nil then
		for _, userId in ipairs(runState.ParticipantUserIds) do
			local player = Players:GetPlayerByUserId(userId)
			if player ~= nil and not seen[userId] and RunDirector:GetPlayerEntity(player) ~= nil then
				seen[userId] = true
				table.insert(ordered, player)
			end
		end
	end

	local extras: { Player } = {}
	for _, player in ipairs(Players:GetPlayers()) do
		if not seen[player.UserId] and RunDirector:GetPlayerEntity(player) ~= nil then
			table.insert(extras, player)
		end
	end
	table.sort(extras, function(a: Player, b: Player): boolean
		return a.UserId < b.UserId
	end)
	for _, player in ipairs(extras) do
		table.insert(ordered, player)
	end

	return ordered
end

local function getPlayerSlotIndex(player: Player): number
	local participants = resolveParticipantPlayersOrdered()
	for index, member in ipairs(participants) do
		if member == player then
			return ((index - 1) % 3) + 1
		end
	end
	return 1
end

local function getPlayerSpawnCFrameBySlot(slotIndex: number): CFrame
	local clampedSlot = ((math.max(1, slotIndex) - 1) % 3) + 1
	local marker = findMarker(_activeArena, string.format("PlayerSpawn_%d", clampedSlot))
		or findMarker(_activeArena, "PlayerSpawn_1")
	if marker ~= nil then
		return marker.CFrame
	end
	local zOffset = (clampedSlot - 2) * 3.5
	local fallbackPos = Vector3.new(-28, ARENA_ORIGIN_Y, zOffset)
	return CFrame.lookAt(fallbackPos, fallbackPos + Vector3.new(1, 0, 0))
end

local function getEnemySpawnCFrameBySlot(slotIndex: number): CFrame
	local clampedSlot = ((math.max(1, slotIndex) - 1) % 6) + 1
	local marker = findMarker(_activeArena, string.format("EnemySpawn_%d", clampedSlot))
		or findMarker(_activeArena, "EnemySpawn_1")
	if marker ~= nil then
		return marker.CFrame
	end
	local xOffset = 10 + (clampedSlot - 1) * 4.5
	local zOffset = ((clampedSlot % 3) - 1) * 4.5
	local fallbackPos = Vector3.new(xOffset, ARENA_ORIGIN_Y, zOffset)
	return CFrame.lookAt(fallbackPos, fallbackPos + Vector3.new(-1, 0, 0))
end

local function resolveNodeDisplayName(propId: string, nodeType: string): string
	local def = ContentRegistry:GetById(propId)
	if def ~= nil and def.Name ~= "" then
		return def.Name
	end
	if nodeType == "Campfire" then
		return "Sanctuary Campfire"
	elseif nodeType == "Event" then
		return "Ancient Shrine"
	elseif nodeType == "Puzzle" then
		return "Runic Mechanism"
	end
	return propId
end

local function buildExitPortalVisual(arena: Model, exitMarkerCF: CFrame): PortalVisualRefs
	local portalModel = Instance.new("Model")
	portalModel.Name = "ExitPortalVisual"

	-- exitMarkerCF faces -X (local -Z = world -X, local +X = world -Z across corridor depth).
	-- Orient archway width along local X and portal plane facing local -Z (directly toward entering players).
	local base = Instance.new("Part")
	base.Name = "PortalBase"
	base.Size = Vector3.new(6.2, 0.55, 2.4)
	base.Color = Color3.fromRGB(72, 78, 88)
	base.Material = Enum.Material.Cobblestone
	base.TopSurface = Enum.SurfaceType.Smooth
	base.BottomSurface = Enum.SurfaceType.Smooth
	base.Anchored = true
	base.CanCollide = false
	base.CanQuery = false
	base.CanTouch = false
	base.CFrame = CFrame.new(exitMarkerCF.Position + Vector3.new(0, 0.275, 0)) * exitMarkerCF.Rotation
	base.Parent = portalModel
	portalModel.PrimaryPart = base

	for _, sideX in ipairs({ -2.5, 2.5 }) do
		local pillar = Instance.new("Part")
		pillar.Name = if sideX < 0 then "Pillar_Near" else "Pillar_Far"
		pillar.Size = Vector3.new(1.1, 7.6, 1.1)
		pillar.Color = Color3.fromRGB(82, 88, 98)
		pillar.Material = Enum.Material.Slate
		pillar.TopSurface = Enum.SurfaceType.Smooth
		pillar.BottomSurface = Enum.SurfaceType.Smooth
		pillar.Anchored = true
		pillar.CanCollide = false
		pillar.CanQuery = false
		pillar.CanTouch = false
		pillar.CFrame = base.CFrame * CFrame.new(sideX, 3.8, 0)
		pillar.Parent = portalModel
	end

	local arch = Instance.new("Part")
	arch.Name = "PortalArch"
	arch.Size = Vector3.new(6.4, 1.1, 1.3)
	arch.Color = Color3.fromRGB(82, 88, 98)
	arch.Material = Enum.Material.Slate
	arch.TopSurface = Enum.SurfaceType.Smooth
	arch.BottomSurface = Enum.SurfaceType.Smooth
	arch.Anchored = true
	arch.CanCollide = false
	arch.CanQuery = false
	arch.CanTouch = false
	arch.CFrame = base.CFrame * CFrame.new(0, 7.8, 0)
	arch.Parent = portalModel

	local core = Instance.new("Part")
	core.Name = "PortalCore"
	core.Size = Vector3.new(4.0, 6.6, 0.45)
	core.Color = PORTAL_INACTIVE_COLOR
	core.Material = Enum.Material.SmoothPlastic
	core.Transparency = 0.55
	core.TopSurface = Enum.SurfaceType.Smooth
	core.BottomSurface = Enum.SurfaceType.Smooth
	core.Anchored = true
	core.CanCollide = false
	core.CanQuery = false
	core.CanTouch = false
	core.CastShadow = false
	core.CFrame = base.CFrame * CFrame.new(0, 3.8, 0)
	core.Parent = portalModel

	local light = Instance.new("PointLight")
	light.Name = "PortalGlow"
	light.Color = PORTAL_ACTIVE_COLOR
	light.Brightness = 2.4
	light.Range = 18
	light.Enabled = false
	light.Parent = core

	local promptAnchor = Instance.new("Attachment")
	promptAnchor.Name = "PromptAnchor"
	promptAnchor.CFrame = CFrame.new(0, 0.4, 0)
	promptAnchor.Parent = core

	local prompt = Instance.new("ProximityPrompt")
	prompt.Name = "ExitPortalPrompt"
	prompt.ActionText = "Proceed"
	prompt.ObjectText = "Exit Portal"
	prompt.KeyboardKeyCode = Enum.KeyCode.E
	prompt.HoldDuration = 0
	prompt.MaxActivationDistance = 14
	prompt.RequiresLineOfSight = false
	prompt.Enabled = false
	prompt.Parent = promptAnchor

	local conn = prompt.Triggered:Connect(function(triggerPlayer: Player)
		if RunDirector:GetPlayerEntity(triggerPlayer) == nil then
			return
		end
		local availableNext = RunDirector:GetAvailableNextNodeIds()
		PresentationBus:Emit("ExitPortalTriggered", {
			UserId = triggerPlayer.UserId,
			ActId = _currentActId,
			ActIndex = _currentActIndex,
			NodeId = _currentNodeId,
			NodeType = _currentNodeType,
			ArenaId = _currentArenaId,
			Phase = _currentPhase,
			AvailableNextNodeIds = availableNext,
			SfxKey = "Sfx_Portal_Activate",
		})
	end)
	table.insert(_arenaConnections, conn)

	portalModel.Parent = arena
	return {
		Model = portalModel,
		CorePart = core,
		Light = light,
		Prompt = prompt,
	}
end

local function updateExitPortalState(phase: RunTypes.RunPhase, isNodeCleared: boolean): ()
	local portal = _portalVisual
	if portal == nil or portal.CorePart.Parent == nil then
		return
	end

	local isExtraction = (phase == "Extraction")
	local isActive = (phase == "MapSelect") or isExtraction or isNodeCleared

	if isActive then
		local glowColor = if isExtraction then PORTAL_EXTRACTION_COLOR else PORTAL_ACTIVE_COLOR
		portal.CorePart.Color = glowColor
		portal.CorePart.Material = Enum.Material.Neon
		portal.CorePart.Transparency = 0.14
		portal.Light.Color = glowColor
		portal.Light.Enabled = true
		portal.Prompt.ActionText = if isExtraction then "Open Extraction Rift" else "Advance to Next Room"
		portal.Prompt.ObjectText = if isExtraction then "Extraction Rift" else "Exit Portal"
		portal.Prompt.Enabled = true
	else
		portal.CorePart.Color = PORTAL_INACTIVE_COLOR
		portal.CorePart.Material = Enum.Material.SmoothPlastic
		portal.CorePart.Transparency = 0.58
		portal.Light.Enabled = false
		portal.Prompt.Enabled = false
	end
end

local function spawnNodeInteractableProp(
	arena: Model,
	nodeId: string,
	nodeType: BiomePresentationRegistry.ArenaNodeType,
	encounterId: string?
): ()
	if nodeType ~= "Event" and nodeType ~= "Puzzle" and nodeType ~= "Campfire" then
		return
	end

	local interactMarker = findMarker(arena, "Interact_Anchor")
	local anchorCF = if interactMarker ~= nil
		then interactMarker.CFrame
		else CFrame.lookAt(Vector3.new(8, ARENA_ORIGIN_Y, -2), Vector3.new(0, ARENA_ORIGIN_Y, -2))

	local propId: string
	if nodeType == "Campfire" then
		propId = "Campfire"
	elseif encounterId ~= nil and encounterId ~= "" then
		propId = encounterId
	elseif nodeType == "Event" then
		propId = "Event_Shrine"
	else
		propId = "Puzzle_Shrine"
	end

	local propModel = AssetRegistry:GetProp(propId)
	propModel.Name = "NodeInteractable_" .. propId
	propModel:SetAttribute("NodeId", nodeId)
	propModel:SetAttribute("NodeType", nodeType)
	propModel:SetAttribute("PropId", propId)

	local interactablesFolder = Instance.new("Folder")
	interactablesFolder.Name = "Interactables"
	interactablesFolder.Parent = arena

	propModel.Parent = interactablesFolder
	placeModelFlushOnMarker(propModel, anchorCF)

	local promptAnchor = AssetRegistry:GetAttachment(propModel, "PromptAnchor")
	local promptParent: Instance = if promptAnchor ~= nil
		then promptAnchor
		elseif propModel.PrimaryPart ~= nil then propModel.PrimaryPart
		else propModel

	local prompt = Instance.new("ProximityPrompt")
	prompt.Name = "NodeInteractPrompt"
	prompt.ActionText = if nodeType == "Campfire"
		then "Rest at Campfire"
		elseif nodeType == "Event" then "Inspect Shrine"
		else "Examine Puzzle"
	prompt.ObjectText = resolveNodeDisplayName(propId, nodeType)
	prompt.KeyboardKeyCode = Enum.KeyCode.E
	prompt.HoldDuration = 0
	prompt.MaxActivationDistance = 13
	prompt.RequiresLineOfSight = false
	prompt.Enabled = true
	prompt.Parent = promptParent

	local conn = prompt.Triggered:Connect(function(triggerPlayer: Player)
		if RunDirector:GetPlayerEntity(triggerPlayer) == nil then
			return
		end
		PresentationBus:EmitToPlayer(triggerPlayer, "InteractPromptTriggered", {
			UserId = triggerPlayer.UserId,
			NodeId = nodeId,
			NodeType = nodeType,
			PropId = propId,
			EncounterId = encounterId,
			SfxKey = "Sfx_UI_Interact_Open",
		})
	end)
	table.insert(_arenaConnections, conn)
end

local function teleportPartyToSpawns(): ()
	local participants = resolveParticipantPlayersOrdered()
	for index, player in ipairs(participants) do
		local spawnCF = getPlayerSpawnCFrameBySlot(index)
		WorldBridge:TeleportPlayerToCFrame(player, spawnCF)
	end
end

local function resolveNodeContextFromRunState(
	actIdHint: string?,
	actIndexHint: number?,
	nodeIdHint: string?,
	nodeTypeHint: string?,
	encounterIdHint: string?
): (string, number, string, BiomePresentationRegistry.ArenaNodeType, string?, number, boolean, number)
	local runState = RunDirector:GetRunState()
	local actIndex = actIndexHint or (if runState ~= nil then runState.ActIndex else 1)
	local rawActId = actIdHint or (if runState ~= nil then runState.CurrentActId else "Act1_Forest")
	local resolvedActId = BiomePresentationRegistry:ResolveBiomeId(rawActId, actIndex)
	local runSeed = if runState ~= nil then runState.Seed else 0
	local encountersCleared = if runState ~= nil then runState.EncountersClearedInAct else 0

	local actMap = if runState ~= nil then runState.CurrentMap else nil
	local nodeId = nodeIdHint
		or (if actMap ~= nil and actMap.CurrentNodeId ~= nil then actMap.CurrentNodeId else nil)
		or (if actMap ~= nil then actMap.StartNodeId else "A1_D0_L1")

	local mapNode: RunTypes.MapNode? = if actMap ~= nil then actMap.Nodes[nodeId] else nil
	local isStartNode = (actMap ~= nil and nodeId == actMap.StartNodeId)
		or (mapNode ~= nil and mapNode.Depth == 0)
		or (nodeTypeHint == "Start")

	local nodeType: BiomePresentationRegistry.ArenaNodeType
	if isStartNode then
		nodeType = "Start"
	elseif nodeTypeHint ~= nil and nodeTypeHint ~= "" then
		nodeType = nodeTypeHint :: BiomePresentationRegistry.ArenaNodeType
	elseif mapNode ~= nil then
		nodeType = mapNode.PlaceType
	else
		nodeType = "Combat"
	end

	local encounterId = encounterIdHint or (if mapNode ~= nil then mapNode.EncounterId else nil)
	local isCleared = if mapNode ~= nil then mapNode.Cleared else isStartNode

	return resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, isCleared, encountersCleared
end

local function mountArenaRoom(
	resolvedActId: string,
	actIndex: number,
	nodeId: string,
	nodeType: BiomePresentationRegistry.ArenaNodeType,
	encounterId: string?,
	runSeed: number,
	phase: RunTypes.RunPhase,
	isCleared: boolean,
	encountersCleared: number
): ()
	local roomKey = string.format("%d::%s::%s", actIndex, resolvedActId, nodeId)
	if _currentRoomKey == roomKey and _activeArena ~= nil and _activeArena.Parent ~= nil then
		_currentPhase = phase
		updateExitPortalState(phase, isCleared)
		return
	end

	-- Studio Sandbox Harmony: Training Dummies live ONLY in the initial Act 1 Start clearing.
	local isInitialStartClearing = (nodeType == "Start") and (actIndex == 1) and (encountersCleared == 0)
	if not isInitialStartClearing then
		WorldBridge:SetStartClearingActive(false)
	end
	WorldBridge:ResetEnemySpawnSlots()

	disconnectArenaConnections()
	_portalVisual = nil

	-- Clear any previous ActiveArena in Workspace.
	if _activeArena ~= nil and _activeArena.Parent ~= nil then
		_activeArena:Destroy()
	end
	_activeArena = nil
	local staleArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
	if staleArena ~= nil then
		staleArena:Destroy()
	end

	local arenaId = BiomePresentationRegistry:PickArenaId(resolvedActId, nodeType, nodeId, runSeed, actIndex)
	local dims = BiomePresentationRegistry:GetRoomDimensions(resolvedActId, nodeType, actIndex)
	local arenaModel = AssetRegistry:GetArena(resolvedActId, arenaId, nodeType, dims)

	_roomGeneration += 1
	arenaModel.Name = ACTIVE_ARENA_NAME
	arenaModel:SetAttribute("ActId", resolvedActId)
	arenaModel:SetAttribute("ActIndex", actIndex)
	arenaModel:SetAttribute("NodeId", nodeId)
	arenaModel:SetAttribute("NodeType", nodeType)
	arenaModel:SetAttribute("ArenaId", arenaId)
	arenaModel:SetAttribute("RoomGeneration", _roomGeneration)

	arenaModel:PivotTo(CFrame.new(0, ARENA_ORIGIN_Y, 0))
	arenaModel.Parent = Workspace

	_activeArena = arenaModel
	_currentRoomKey = roomKey
	_currentActId = resolvedActId
	_currentActIndex = actIndex
	_currentNodeId = nodeId
	_currentNodeType = nodeType
	_currentArenaId = arenaId
	_currentEncounterId = encounterId
	_currentPhase = phase

	-- Build visible Exit_Portal beacon & prompt at Markers/Exit_Portal.
	local exitMarker = findMarker(arenaModel, "Exit_Portal")
	local exitCF = if exitMarker ~= nil
		then exitMarker.CFrame
		else CFrame.lookAt(Vector3.new(30, ARENA_ORIGIN_Y, 0), Vector3.new(0, ARENA_ORIGIN_Y, 0))
	_portalVisual = buildExitPortalVisual(arenaModel, exitCF)
	updateExitPortalState(phase, isCleared)

	-- Spawn Event / Puzzle / Campfire prop at Markers/Interact_Anchor.
	spawnNodeInteractableProp(arenaModel, nodeId, nodeType, encounterId)

	-- Teleport all active participant characters to PlayerSpawn_1..3 facing +X.
	teleportPartyToSpawns()

	-- In Studio initial Start clearing, mount Ground + Elevated Training Dummies neatly on EnemySpawn_1 & EnemySpawn_2.
	if isInitialStartClearing then
		WorldBridge:SetStartClearingActive(true)
		if RunService:IsStudio() then
			WorldBridge:SpawnStartTrainingDummies(getEnemySpawnCFrameBySlot(1), getEnemySpawnCFrameBySlot(2))
		end
	end

	PresentationBus:Emit("ArenaLoaded", {
		ActId = resolvedActId,
		ActIndex = actIndex,
		NodeId = nodeId,
		NodeType = nodeType,
		ArenaId = arenaId,
		RoomGeneration = _roomGeneration,
	})
end

local ArenaBridge = {}

function ArenaBridge:Init(runBus: CombatTypes.EventBus?): ()
	if _initialized then
		return
	end
	_initialized = true

	-- Wire WorldBridge spawn providers without introducing any cyclic require.
	WorldBridge:SetPlayerSpawnProvider(function(player: Player): CFrame?
		if _activeArena == nil or _activeArena.Parent == nil then
			return nil
		end
		return getPlayerSpawnCFrameBySlot(getPlayerSlotIndex(player))
	end)

	WorldBridge:SetEnemySpawnProvider(function(slotIndex: number, _entity: CombatTypes.Entity): CFrame?
		if _activeArena == nil or _activeArena.Parent == nil then
			return nil
		end
		return getEnemySpawnCFrameBySlot(slotIndex)
	end)

	disconnectRunBusHandles()
	local bus = runBus or Services.RunBus
	if bus ~= nil then
		-- Fires right before RunDirector:SelectNode spawns encounter monsters, ensuring the new room is ready first.
		local startHandle = bus.OnEncounterStart:Subscribe(function(ev: CombatTypes.EncounterEvent)
			local runState = RunDirector:GetRunState()
			local phase: RunTypes.RunPhase = if runState ~= nil then runState.Phase else "Encounter"
			local resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, isCleared, encountersCleared =
				resolveNodeContextFromRunState(ev.ActId, nil, ev.NodeId, ev.PlaceType, ev.EncounterId)
			mountArenaRoom(resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, phase, isCleared, encountersCleared)
		end, 50)
		table.insert(_runBusHandles, startHandle)

		local clearHandle = bus.OnEncounterClear:Subscribe(function(_ev: CombatTypes.EncounterEvent)
			local runState = RunDirector:GetRunState()
			local phase: RunTypes.RunPhase = if runState ~= nil then runState.Phase else "MapSelect"
			_currentPhase = phase
			updateExitPortalState(phase, true)
		end, 50)
		table.insert(_runBusHandles, clearHandle)

		local campfireHandle = bus.OnCampfireEnter:Subscribe(function(ev: CombatTypes.CampfireEnterEvent)
			local runState = RunDirector:GetRunState()
			local phase: RunTypes.RunPhase = if runState ~= nil then runState.Phase else "Campfire"
			local resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, isCleared, encountersCleared =
				resolveNodeContextFromRunState(nil, ev.ActIndex, ev.NodeId, "Campfire", nil)
			mountArenaRoom(resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, phase, isCleared, encountersCleared)
		end, 50)
		table.insert(_runBusHandles, campfireHandle)
	end
end

function ArenaBridge:OnRunStateSync(snapshot: RunDirector.RunStateSnapshot): ()
	if not _initialized then
		ArenaBridge:Init(Services.RunBus)
	end

	local resolvedActId, actIndex, nodeId, nodeType, encounterId, runSeed, isCleared, encountersCleared =
		resolveNodeContextFromRunState(snapshot.CurrentActId, snapshot.ActIndex, snapshot.CurrentNodeId, nil, nil)

	mountArenaRoom(
		resolvedActId,
		actIndex,
		nodeId,
		nodeType,
		encounterId,
		runSeed,
		snapshot.Phase,
		isCleared,
		encountersCleared
	)

	-- Ensure any monsters spawned after OnEncounterStart (including Boss & Event ambushes) snap onto EnemySpawn_1..6.
	if nodeType ~= "Start" then
		WorldBridge:PlaceActiveMonstersOnArena()
	end
end

function ArenaBridge:GetActiveArena(): Model?
	if _activeArena ~= nil and _activeArena.Parent ~= nil then
		return _activeArena
	end
	return nil
end

export type PlayableBounds = ContentTypes.PlayableBounds

-- Returns the current room's walkable floor rectangle (distinct from Markers/CameraBounds),
-- inset slightly from perimeter ClipWalls so enemies never clip walls.
function ArenaBridge:GetPlayableBounds(insetStuds: number?): PlayableBounds?
	local arena = ArenaBridge:GetActiveArena()
	if arena == nil then
		local wsArena = Workspace:FindFirstChild(ACTIVE_ARENA_NAME)
		if wsArena ~= nil and wsArena:IsA("Model") then
			arena = wsArena
		end
	end
	if arena == nil then
		return nil
	end

	local floor: BasePart? = nil
	local geometry = arena:FindFirstChild("Geometry")
	if geometry ~= nil then
		local arenaFloor = geometry:FindFirstChild("ArenaFloor")
		if arenaFloor ~= nil and arenaFloor:IsA("BasePart") then
			floor = arenaFloor
		end
	end
	if floor == nil and arena.PrimaryPart ~= nil then
		floor = arena.PrimaryPart
	end
	if floor == nil then
		return nil
	end

	local halfX = floor.Size.X * 0.5
	local halfZ = floor.Size.Z * 0.5
	local corners = {
		floor.CFrame:PointToWorldSpace(Vector3.new(-halfX, 0, -halfZ)),
		floor.CFrame:PointToWorldSpace(Vector3.new(halfX, 0, -halfZ)),
		floor.CFrame:PointToWorldSpace(Vector3.new(-halfX, 0, halfZ)),
		floor.CFrame:PointToWorldSpace(Vector3.new(halfX, 0, halfZ)),
	}

	local minX = math.huge
	local maxX = -math.huge
	local minZ = math.huge
	local maxZ = -math.huge
	for _, corner in ipairs(corners) do
		if corner.X < minX then
			minX = corner.X
		end
		if corner.X > maxX then
			maxX = corner.X
		end
		if corner.Z < minZ then
			minZ = corner.Z
		end
		if corner.Z > maxZ then
			maxZ = corner.Z
		end
	end

	local inset = math.max(0, if insetStuds ~= nil then insetStuds else DEFAULT_PLAYABLE_INSET_STUDS)
	local centerX = (minX + maxX) * 0.5
	local centerZ = (minZ + maxZ) * 0.5
	local insetMinX = minX + inset
	local insetMaxX = maxX - inset
	local insetMinZ = minZ + inset
	local insetMaxZ = maxZ - inset
	if insetMinX > insetMaxX then
		insetMinX = centerX
		insetMaxX = centerX
	end
	if insetMinZ > insetMaxZ then
		insetMinZ = centerZ
		insetMaxZ = centerZ
	end

	return {
		MinX = insetMinX,
		MaxX = insetMaxX,
		MinZ = insetMinZ,
		MaxZ = insetMaxZ,
		FloorY = floor.Position.Y + floor.Size.Y * 0.5,
	}
end

function ArenaBridge:GetPlayerSpawnCFrame(playerOrSlot: Player | number): CFrame
	if typeof(playerOrSlot) == "number" then
		return getPlayerSpawnCFrameBySlot(playerOrSlot)
	end
	return getPlayerSpawnCFrameBySlot(getPlayerSlotIndex(playerOrSlot))
end

function ArenaBridge:GetEnemySpawnCFrame(slotIndex: number): CFrame
	return getEnemySpawnCFrameBySlot(slotIndex)
end

function ArenaBridge:GetCurrentMetadata(): {
	ActId: string,
	ActIndex: number,
	NodeId: string,
	NodeType: BiomePresentationRegistry.ArenaNodeType,
	ArenaId: string,
}
	return {
		ActId = _currentActId,
		ActIndex = _currentActIndex,
		NodeId = _currentNodeId,
		NodeType = _currentNodeType,
		ArenaId = _currentArenaId,
	}
end

-- Studio-only smooth step-through hook (F6) so developers can traverse Combat/Event/Puzzle/Campfire/Boss/Act2
-- before Pass 2B Map/Event/Campfire UI panels are built.
function ArenaBridge:HandleStudioStepRoom(): (boolean, string?)
	if not RunService:IsStudio() then
		return false, "StudioDebugOnly"
	end

	local runState = RunDirector:GetRunState()
	if runState == nil then
		return false, "RunNotInitialized"
	end

	if runState.Phase == "MapSelect" then
		local nextIds = RunDirector:GetAvailableNextNodeIds()
		if #nextIds == 0 then
			return false, "NoNextNodesAvailable"
		end
		local ok, _, err = RunDirector:SelectNode(nextIds[1])
		return ok, err
	elseif runState.Phase == "Campfire" then
		local ok, _, err = RunDirector:CompleteCampfire()
		return ok, err
	elseif runState.Phase == "Encounter" or runState.Phase == "Boss" then
		local ok, _, err = RunDirector:CompleteCurrentNode({ Victory = true })
		return ok, err
	elseif runState.Phase == "Extraction" then
		local ok, _, err = RunDirector:ResolveExtractionDecision("Descend")
		return ok, err
	end

	return false, "UnsupportedPhaseForStep:" .. runState.Phase
end

function ArenaBridge:Reset(): ()
	disconnectArenaConnections()
	disconnectRunBusHandles()
	_portalVisual = nil
	if _activeArena ~= nil and _activeArena.Parent ~= nil then
		_activeArena:Destroy()
	end
	_activeArena = nil
	_currentRoomKey = nil
	_roomGeneration = 0
	WorldBridge:SetPlayerSpawnProvider(nil)
	WorldBridge:SetEnemySpawnProvider(nil)
	WorldBridge:SetStartClearingActive(false)
	_initialized = false
end

return ArenaBridge
