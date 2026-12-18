--!strict

-- Game Place server bootstrap.
-- Initialization order:
--   1. ContentRegistry:Init()
--   2. Remotes.EnsureGameRemotes() (CombatIntent, MapAction, CampfireAction, ExtractionAction, PresentationEvent, RunStateSync)
--   3. EventBus RunBus + CombatController:Init() (registers Services:SetCombatAPI FIRST!)
--   4. WeaponComboEngine + Build Systems (RuneService, ScrollService, ClassService, RaceService, CampfireService)
--   5. EncounterResolver + RunDirector
--   6. Game RemoteEvent handlers + PlayerAdded/PlayerRemoving + Heartbeat loop.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EventBus = require(ServerScriptService.Shared.EventBus)
local Services = require(ServerScriptService.Shared.Services)

local CombatController = require(script.Combat.CombatController)
local HitboxService = require(script.Combat.HitboxService)
local WeaponComboEngine = require(script.Combat.WeaponComboEngine)

local ArenaBridge = require(script.Presentation.ArenaBridge)
local LiveHitboxAdapter = require(script.Presentation.LiveHitboxAdapter)
local WorldBridge = require(script.Presentation.WorldBridge)

local CampfireService = require(script.Systems.CampfireService)
local ClassService = require(script.Systems.ClassService)
local EncounterResolver = require(script.Systems.EncounterResolver)
local RaceService = require(script.Systems.RaceService)
local RunDirector = require(script.Systems.RunDirector)
local RuneService = require(script.Systems.RuneService)
local ScrollService = require(script.Systems.ScrollService)

-- 1. Index all shared content definitions and create Game RemoteEvents.
ContentRegistry:Init()
local gameRemotes = Remotes.EnsureGameRemotes()

-- 2. Register RunBus and CombatController FIRST so Services:SetCombatAPI is live before any equips.
local runBus = EventBus.new()
Services:SetRunBus(runBus)

local _combatApi = CombatController:Init({
	BindRemote = true,
	RunBus = runBus,
})

-- 2b. Register LiveHitboxAdapter into HitboxService & initialize WorldBridge + ArenaBridge for live 2.5D gameplay.
HitboxService:SetLiveAdapter(LiveHitboxAdapter)
WorldBridge:Init()
ArenaBridge:Init(runBus)

-- 3. Bind Build Systems & WeaponComboEngine / EncounterResolver dependencies cleanly.
CombatController:SetScrollHandler(function(
	entity: CombatTypes.Entity,
	slotIndex: number,
	payload: CombatController.CombatIntentPayload?,
	now: number
): (boolean, string?, CombatTypes.ScrollCastContext?)
	local targetPos = if payload ~= nil then payload.TargetPosition else nil
	return ScrollService:CastScroll(entity, slotIndex, targetPos, now)
end)

RaceService:SyncRunBus()

-- Keep explicit bootstrap references for strict initialization verification.
local _bootstrappedSystems = {
	WeaponComboEngine = WeaponComboEngine,
	RuneService = RuneService,
	ScrollService = ScrollService,
	ClassService = ClassService,
	RaceService = RaceService,
	CampfireService = CampfireService,
	EncounterResolver = EncounterResolver,
}
assert(_bootstrappedSystems.WeaponComboEngine ~= nil, "WeaponComboEngine failed to load")

-- 4. Initialize RunDirector and wire RunStateSync broadcasting.
local _latestSnapshot: RunDirector.RunStateSnapshot? = nil

RunDirector:Init({
	BindCombatRemote = true,
	RunBus = runBus,
})

RunDirector:SetStateSyncCallback(function(snapshot: RunDirector.RunStateSnapshot)
	_latestSnapshot = snapshot
	ArenaBridge:OnRunStateSync(snapshot)
	gameRemotes.RunStateSync:FireAllClients({
		State = snapshot,
	})
end)

local function isParticipant(player: Player): boolean
	return RunDirector:GetPlayerEntity(player) ~= nil
end

local function extractStringField(raw: unknown, fieldName: string): string?
	if typeof(raw) == "string" and raw ~= "" then
		return raw
	end
	if typeof(raw) == "table" then
		local value = (raw :: { [string]: unknown })[fieldName]
		if typeof(value) == "string" and value ~= "" then
			return value
		end
	end
	return nil
end

local function sendActionFeedback(
	player: Player,
	channel: string,
	action: string,
	ok: boolean,
	err: string?,
	extra: { [string]: unknown }?
): ()
	local payload: { [string]: unknown } = {
		State = _latestSnapshot,
		Feedback = {
			Channel = channel,
			Action = action,
			Ok = ok,
			Error = err,
		},
	}
	if extra ~= nil then
		for k, v in pairs(extra) do
			payload[k] = v
		end
	end
	gameRemotes.RunStateSync:FireClient(player, payload)
end

-- 5. Wire MapAction RemoteEvent.
gameRemotes.MapAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end
	if not isParticipant(player) then
		return
	end

	if rawAction == "RequestSync" then
		sendActionFeedback(player, "MapAction", rawAction, true, nil, nil)
		WorldBridge:PushHudForPlayer(player)
		return
	end

	local ok = false
	local err: string? = nil

	if rawAction == "SelectNode" then
		local nodeId = extractStringField(rawPayload, "NodeId")
		if nodeId ~= nil then
			local enterOk, _, enterErr = RunDirector:SelectNode(nodeId)
			ok = enterOk
			err = enterErr
		else
			err = "InvalidNodeId"
		end
	elseif rawAction == "EventChoice" then
		local choiceId = extractStringField(rawPayload, "ChoiceId")
		if choiceId ~= nil then
			local actOk, _, actErr = RunDirector:SubmitEventChoice(choiceId, true)
			ok = actOk
			err = actErr
		else
			err = "InvalidChoiceId"
		end
	elseif rawAction == "PuzzleStep" then
		local stepInput = extractStringField(rawPayload, "StepInput")
		if stepInput ~= nil then
			local stepOk, _, stepErr = RunDirector:SubmitPuzzleStep(stepInput, true)
			ok = stepOk
			err = stepErr
		else
			err = "InvalidStepInput"
		end
	elseif rawAction == "CompleteNode" then
		if RunService:IsStudio() then
			local completeOk, _, completeErr = RunDirector:CompleteCurrentNode({ Victory = true })
			ok = completeOk
			err = completeErr
		else
			err = "StudioDebugOnly"
		end
	elseif rawAction == "StudioStepRoom" then
		if RunService:IsStudio() then
			local stepOk, stepErr = ArenaBridge:HandleStudioStepRoom()
			ok = stepOk
			err = stepErr
		else
			err = "StudioDebugOnly"
		end
	else
		err = "UnknownMapAction"
	end

	sendActionFeedback(player, "MapAction", rawAction, ok, err, nil)
end)

-- 6. Wire CampfireAction RemoteEvent.
gameRemotes.CampfireAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end
	if not isParticipant(player) then
		return
	end

	if rawAction == "GetOptions" then
		local options = RunDirector:GetCampfireOptions(player)
		sendActionFeedback(player, "CampfireAction", rawAction, true, nil, {
			CampfireOptions = options,
		})
		return
	end

	if rawAction == "SubmitChoice" then
		local optionId = extractStringField(rawPayload, "OptionId")
		if optionId == nil then
			sendActionFeedback(player, "CampfireAction", rawAction, false, "MissingOptionId", nil)
			return
		end

		local choicePayload: CampfireService.CampfireChoicePayload = {
			OptionId = optionId,
		}
		if typeof(rawPayload) == "table" then
			local tbl = rawPayload :: { [string]: unknown }
			if typeof(tbl["BurnedScrollId"]) == "string" then
				choicePayload.BurnedScrollId = tbl["BurnedScrollId"] :: string
			end
			if typeof(tbl["RuneId"]) == "string" then
				choicePayload.RuneId = tbl["RuneId"] :: string
			end
			if typeof(tbl["BurnOptions"]) == "table" then
				local rawBurn = tbl["BurnOptions"] :: { [string]: unknown }
				local burnOpts: ScrollService.BurnScrollOptions = {}
				if rawBurn["Mode"] == "UpgradeScroll" or rawBurn["Mode"] == "StatBoost" then
					burnOpts.Mode = rawBurn["Mode"] :: ScrollService.BurnScrollMode
				end
				if typeof(rawBurn["TargetSlotIndex"]) == "number" then
					burnOpts.TargetSlotIndex = rawBurn["TargetSlotIndex"] :: number
				end
				if typeof(rawBurn["TargetScrollId"]) == "string" then
					burnOpts.TargetScrollId = rawBurn["TargetScrollId"] :: string
				end
				if typeof(rawBurn["StatName"]) == "string" then
					burnOpts.StatName = rawBurn["StatName"] :: string
				end
				if typeof(rawBurn["ConsumeEquippedSlot"]) == "number" then
					burnOpts.ConsumeEquippedSlot = rawBurn["ConsumeEquippedSlot"] :: number
				end
				choicePayload.BurnOptions = burnOpts
			end
		end

		local ok, _, err = RunDirector:SubmitCampfireChoice(player, choicePayload, true)
		sendActionFeedback(player, "CampfireAction", rawAction, ok, err, nil)
		return
	end

	if rawAction == "CompleteCampfire" then
		local ok, _, err = RunDirector:CompleteCampfire()
		sendActionFeedback(player, "CampfireAction", rawAction, ok, err, nil)
		return
	end

	sendActionFeedback(player, "CampfireAction", rawAction, false, "UnknownCampfireAction", nil)
end)

-- 7. Wire ExtractionAction RemoteEvent ("SafeExtract" | "Descend").
gameRemotes.ExtractionAction.OnServerEvent:Connect(function(player: Player, rawChoice: unknown)
	if not isParticipant(player) then
		return
	end

	local choiceStr = extractStringField(rawChoice, "Choice")
	if choiceStr ~= "SafeExtract" and choiceStr ~= "Descend" then
		sendActionFeedback(player, "ExtractionAction", "Vote", false, "InvalidExtractionChoice", nil)
		return
	end

	local ok, _, err = RunDirector:SubmitExtractionDecision(player, choiceStr :: RunTypes.ExtractionChoice)
	sendActionFeedback(player, "ExtractionAction", choiceStr, ok, err, nil)
end)

-- 8. Connect player join/leave and combat/run simulation tick.
local function onPlayerAdded(player: Player): ()
	local ok, entity, err = RunDirector:HandlePlayerJoin(player)
	if not ok or entity == nil then
		warn(string.format("[Game] Failed to join player %s (%d) into run: %s", player.Name, player.UserId, tostring(err)))
		sendActionFeedback(player, "System", "JoinRun", false, err, nil)
		return
	end
	WorldBridge:AttachPlayer(player, entity)
end

local function onPlayerRemoving(player: Player): ()
	WorldBridge:DetachPlayer(player)
	RunDirector:HandlePlayerLeave(player)
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
for _, existingPlayer in ipairs(Players:GetPlayers()) do
	task.spawn(onPlayerAdded, existingPlayer)
end

RunService.Heartbeat:Connect(function(dt: number)
	CombatController:Tick(dt)
	RunDirector:Tick(dt)
	WorldBridge:Tick(dt)
end)
