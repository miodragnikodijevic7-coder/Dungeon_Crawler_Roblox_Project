--!strict

-- Map node traversal and encounter lifecycle orchestrator:
--   - EnterNode(runState, nodeId): validates adjacency, marks Visited, initializes squad/Event/Puzzle/Boss/Campfire,
--     and emits RunBus.OnEncounterStart + PresentationBus.
--   - SubmitNodeAction(runState, action): routes Event choices and Puzzle steps cleanly.
--   - CompleteNode(runState, outcome?): marks Cleared, updates RunState pacing counters,
--     and emits RunBus.OnEncounterClear + PresentationBus.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local EnemyPoolRoller = require(script.Parent.EnemyPoolRoller)
local EventService = require(script.Parent.EventService)
local PuzzleService = require(script.Parent.PuzzleService)

export type NodeActionKind = "EventChoice" | "PuzzleStep"

export type NodeAction = {
	Kind: NodeActionKind,
	ChoiceId: string?,
	StepInput: string?,
	TargetEntities: { CombatTypes.Entity }?,
}

export type NodeActionResult = {
	Kind: NodeActionKind,
	EventOutcome: EventService.EventChoiceOutcome?,
	PuzzleStepResult: PuzzleService.PuzzleStepResult?,
	ReadyToComplete: boolean,
}

export type NodeCompletionOutcome = {
	ShardReward: number?,
	GrantedRune: boolean?,
	Victory: boolean?,
}

export type ActiveEncounterState = {
	SessionId: string,
	RunTicketId: string,
	ActId: string,
	NodeId: string,
	PlaceType: RunTypes.PlaceType,
	EncounterId: string,
	RolledSquad: { RunTypes.RolledSquadEntry }?,
	EventSession: EventService.EventSession?,
	PuzzleSession: PuzzleService.PuzzleSession?,
	AmbushSquad: { RunTypes.RolledSquadEntry }?,
	GrantedRuneFromSession: boolean,
}

export type NodeCompletionSummary = {
	NodeId: string,
	PlaceType: RunTypes.PlaceType,
	EncounterId: string,
	OffersRune: boolean,
	GrantedRune: boolean,
	EncountersClearedInAct: number,
	EncountersSinceLastRune: number,
	CampfiresVisited: number,
	NextPhase: RunTypes.RunPhase,
}

local _activeEncountersByRun: { [string]: ActiveEncounterState } = {}

local function containsString(list: { string }, target: string): boolean
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local function makeSessionId(ticketId: string, nodeId: string): string
	return string.format("%s::%s", ticketId, nodeId)
end

local function deriveNodeSeed(baseSeed: number, actIndex: number, depth: number, lane: number): number
	return baseSeed + actIndex * 100003 + depth * 997 + lane * 31
end

local function resolveActDef(actId: string): ContentTypes.ActDef?
	if ContentRegistry:GetCategory(actId) ~= "Acts" then
		return nil
	end
	local rawDef = ContentRegistry:GetById(actId)
	if rawDef == nil then
		return nil
	end
	return (rawDef :: unknown) :: ContentTypes.ActDef
end

local function pickFallbackId(ids: { string }, seed: number): string?
	if #ids == 0 then
		return nil
	end
	local sorted = table.clone(ids)
	table.sort(sorted)
	local rng = Random.new(seed)
	return sorted[rng:NextInteger(1, #sorted)]
end

local EncounterResolver = {}

function EncounterResolver:GetActiveEncounter(runState: RunTypes.RunState): ActiveEncounterState?
	return _activeEncountersByRun[runState.TicketId]
end

function EncounterResolver:GetAvailableNextNodeIds(runState: RunTypes.RunState): { string }
	local actMap = runState.CurrentMap
	if actMap == nil then
		return {}
	end

	local currentId = actMap.CurrentNodeId
	if currentId == nil then
		local startNode = actMap.Nodes[actMap.StartNodeId]
		if startNode == nil then
			return {}
		end
		return table.clone(startNode.NextNodeIds)
	end

	local currentNode = actMap.Nodes[currentId]
	if currentNode == nil or not currentNode.Cleared then
		return {}
	end

	return table.clone(currentNode.NextNodeIds)
end

function EncounterResolver:EnterNode(
	runState: RunTypes.RunState,
	nodeId: string
): (boolean, ActiveEncounterState?, string?)
	local actMap = runState.CurrentMap
	if actMap == nil then
		return false, nil, "NoActiveMap"
	end

	local targetNode = actMap.Nodes[nodeId]
	if targetNode == nil then
		return false, nil, "NodeNotFound"
	end

	local currentNodeId = actMap.CurrentNodeId
	if currentNodeId == nil then
		local startNode = actMap.Nodes[actMap.StartNodeId]
		local validStartTransition = nodeId == actMap.StartNodeId
			or (startNode ~= nil and containsString(startNode.NextNodeIds, nodeId))
		if not validStartTransition then
			return false, nil, "NodeNotAdjacent"
		end
	else
		local currentNode = actMap.Nodes[currentNodeId]
		if currentNode == nil then
			return false, nil, "CurrentNodeMissing"
		end
		if not currentNode.Cleared then
			return false, nil, "CurrentNodeNotCleared"
		end
		if not containsString(currentNode.NextNodeIds, nodeId) then
			return false, nil, "NodeNotAdjacent"
		end
	end

	if targetNode.Cleared and not (currentNodeId == nil and nodeId == actMap.StartNodeId) then
		return false, nil, "NodeAlreadyCleared"
	end

	-- Depth-0 Start entry is already cleared; selecting it when CurrentNodeId is nil simply positions at Start.
	if currentNodeId == nil and nodeId == actMap.StartNodeId and targetNode.Depth == 0 and targetNode.Cleared then
		targetNode.Visited = true
		actMap.CurrentNodeId = nodeId
		runState.Phase = "MapSelect"
		local startState: ActiveEncounterState = {
			SessionId = makeSessionId(runState.TicketId, nodeId),
			RunTicketId = runState.TicketId,
			ActId = actMap.ActId,
			NodeId = targetNode.NodeId,
			PlaceType = targetNode.PlaceType,
			EncounterId = targetNode.NodeId,
			RolledSquad = nil,
			EventSession = nil,
			PuzzleSession = nil,
			AmbushSquad = nil,
			GrantedRuneFromSession = false,
		}
		return true, startState, nil
	end

	local actDef = resolveActDef(actMap.ActId)
	local nodeSeed = deriveNodeSeed(runState.Seed, targetNode.ActIndex, targetNode.Depth, targetNode.Lane)
	local sessionId = makeSessionId(runState.TicketId, nodeId)

	local rolledSquad: { RunTypes.RolledSquadEntry }? = targetNode.RolledSquad
	local eventSession: EventService.EventSession? = nil
	local puzzleSession: PuzzleService.PuzzleSession? = nil

	if targetNode.PlaceType == "Combat" or targetNode.PlaceType == "Elite" then
		if rolledSquad == nil or #rolledSquad == 0 then
			rolledSquad = EnemyPoolRoller:RollSquad({
				ActDef = actDef,
				ContentPool = runState.ContentPool,
				Depth = targetNode.Depth,
				PlaceType = targetNode.PlaceType,
				Seed = nodeSeed,
			})
			targetNode.RolledSquad = rolledSquad
		end
		runState.Phase = "Encounter"
	elseif targetNode.PlaceType == "Boss" then
		if (targetNode.EncounterId == nil or targetNode.EncounterId == "") and actDef ~= nil then
			targetNode.EncounterId = actDef.BossMonsterId
		end
		if rolledSquad == nil or #rolledSquad == 0 then
			rolledSquad = EnemyPoolRoller:RollBossSquad(actDef, runState.ContentPool)
			targetNode.RolledSquad = rolledSquad
		end
		runState.Phase = "Boss"
	elseif targetNode.PlaceType == "Event" then
		local eventId = if targetNode.EncounterId ~= nil and targetNode.EncounterId ~= ""
			then targetNode.EncounterId
			else pickFallbackId(runState.ContentPool.AllowedEventIds, nodeSeed)
		if eventId == nil then
			return false, nil, "NoEligibleEvent"
		end
		targetNode.EncounterId = eventId
		local startedEvent, startErr = EventService:StartEvent(sessionId, eventId, {
			ActDef = actDef,
			ContentPool = runState.ContentPool,
			Depth = targetNode.Depth,
			Seed = nodeSeed,
			RunState = runState,
		})
		if startedEvent == nil then
			return false, nil, startErr or "EventStartFailed"
		end
		eventSession = startedEvent
		runState.Phase = "Encounter"
	elseif targetNode.PlaceType == "Puzzle" then
		local puzzleId = if targetNode.EncounterId ~= nil and targetNode.EncounterId ~= ""
			then targetNode.EncounterId
			else pickFallbackId(runState.ContentPool.AllowedPuzzleIds, nodeSeed)
		if puzzleId == nil then
			return false, nil, "NoEligiblePuzzle"
		end
		targetNode.EncounterId = puzzleId
		local startedPuzzle, startErr = PuzzleService:StartPuzzle(sessionId, puzzleId)
		if startedPuzzle == nil then
			return false, nil, startErr or "PuzzleStartFailed"
		end
		puzzleSession = startedPuzzle
		runState.Phase = "Encounter"
	elseif targetNode.PlaceType == "Campfire" then
		runState.Phase = "Campfire"
	end

	targetNode.Visited = true
	actMap.CurrentNodeId = nodeId

	local encounterId = if targetNode.EncounterId ~= nil and targetNode.EncounterId ~= ""
		then targetNode.EncounterId
		else targetNode.NodeId

	local activeState: ActiveEncounterState = {
		SessionId = sessionId,
		RunTicketId = runState.TicketId,
		ActId = actMap.ActId,
		NodeId = targetNode.NodeId,
		PlaceType = targetNode.PlaceType,
		EncounterId = encounterId,
		RolledSquad = rolledSquad,
		EventSession = eventSession,
		PuzzleSession = puzzleSession,
		AmbushSquad = nil,
		GrantedRuneFromSession = false,
	}
	_activeEncountersByRun[runState.TicketId] = activeState

	local encounterEvent: CombatTypes.EncounterEvent = {
		EncounterId = encounterId,
		ActId = actMap.ActId,
		NodeId = targetNode.NodeId,
		PlaceType = targetNode.PlaceType,
		ParticipantUserIds = table.clone(runState.ParticipantUserIds),
	}

	if Services.RunBus ~= nil then
		Services:GetRunBus().OnEncounterStart:Emit(encounterEvent)
	end

	PresentationBus:Emit("EncounterStart", {
		ActId = actMap.ActId,
		NodeId = targetNode.NodeId,
		Depth = targetNode.Depth,
		Lane = targetNode.Lane,
		PlaceType = targetNode.PlaceType,
		EncounterId = encounterId,
		OffersRune = targetNode.OffersRune,
		RewardHint = targetNode.RewardHint,
		SquadSize = if rolledSquad ~= nil then #rolledSquad else 0,
		VfxKey = "Vfx_Encounter_Enter_" .. targetNode.PlaceType,
		SfxKey = "Sfx_Encounter_Enter_" .. targetNode.PlaceType,
	})

	return true, activeState, nil
end

function EncounterResolver:SubmitNodeAction(
	runState: RunTypes.RunState,
	action: NodeAction
): (boolean, NodeActionResult?, string?)
	local active = _activeEncountersByRun[runState.TicketId]
	if active == nil then
		return false, nil, "NoActiveEncounter"
	end

	if action.Kind == "EventChoice" then
		if active.PlaceType ~= "Event" or active.EventSession == nil then
			return false, nil, "ActiveNodeNotEvent"
		end
		if action.ChoiceId == nil or action.ChoiceId == "" then
			return false, nil, "MissingChoiceId"
		end

		local ok, outcome, err = EventService:SubmitChoice(
			active.SessionId,
			action.ChoiceId,
			runState,
			action.TargetEntities
		)
		if not ok or outcome == nil then
			return false, nil, err or "EventChoiceFailed"
		end

		if outcome.GrantRune then
			active.GrantedRuneFromSession = true
		end
		if outcome.TriggeredAmbush then
			active.AmbushSquad = outcome.AmbushSquad
		end

		return true,
			{
				Kind = "EventChoice",
				EventOutcome = outcome,
				PuzzleStepResult = nil,
				ReadyToComplete = not outcome.TriggeredAmbush,
			},
			nil
	elseif action.Kind == "PuzzleStep" then
		if active.PlaceType ~= "Puzzle" or active.PuzzleSession == nil then
			return false, nil, "ActiveNodeNotPuzzle"
		end
		if action.StepInput == nil or action.StepInput == "" then
			return false, nil, "MissingStepInput"
		end

		local ok, stepResult, err = PuzzleService:SubmitStep(
			active.SessionId,
			action.StepInput,
			runState,
			action.TargetEntities
		)
		if not ok or stepResult == nil then
			return false, nil, err or "PuzzleStepFailed"
		end

		if stepResult.Outcome ~= nil and stepResult.Outcome.GrantsRune then
			active.GrantedRuneFromSession = true
		end

		return true,
			{
				Kind = "PuzzleStep",
				EventOutcome = nil,
				PuzzleStepResult = stepResult,
				ReadyToComplete = stepResult.Status ~= "Active",
			},
			nil
	end

	return false, nil, "UnsupportedActionKind"
end

function EncounterResolver:CompleteNode(
	runState: RunTypes.RunState,
	outcome: NodeCompletionOutcome?
): (boolean, NodeCompletionSummary?, string?)
	local actMap = runState.CurrentMap
	if actMap == nil then
		return false, nil, "NoActiveMap"
	end

	local currentNodeId = actMap.CurrentNodeId
	if currentNodeId == nil then
		return false, nil, "NoCurrentNode"
	end

	local node = actMap.Nodes[currentNodeId]
	if node == nil then
		return false, nil, "CurrentNodeMissing"
	end

	if node.Cleared then
		return false, nil, "NodeAlreadyCleared"
	end

	local active = _activeEncountersByRun[runState.TicketId]
	local grantedRuneFromSession = false

	if active ~= nil and active.NodeId == node.NodeId then
		grantedRuneFromSession = active.GrantedRuneFromSession
		if active.EventSession ~= nil then
			if active.EventSession.Status == "AmbushActive" then
				EventService:MarkAmbushCleared(active.SessionId)
			end
			EventService:ClearSession(active.SessionId)
		end
		if active.PuzzleSession ~= nil then
			PuzzleService:ClearSession(active.SessionId)
		end
		_activeEncountersByRun[runState.TicketId] = nil
	end

	node.Cleared = true

	if outcome ~= nil and outcome.ShardReward ~= nil and outcome.ShardReward ~= 0 then
		runState.PendingShards = math.max(0, runState.PendingShards + outcome.ShardReward)
	end

	local grantedRune = node.OffersRune
		or grantedRuneFromSession
		or (outcome ~= nil and outcome.GrantedRune == true)

	if node.PlaceType == "Campfire" then
		runState.CampfiresVisited += 1
		runState.Phase = "MapSelect"
	elseif node.PlaceType == "Boss" then
		runState.EncountersClearedInAct += 1
		if grantedRune then
			runState.EncountersSinceLastRune = 0
		else
			runState.EncountersSinceLastRune += 1
		end
		runState.Phase = if outcome ~= nil and outcome.Victory == false then "Defeat" else "Extraction"
	else
		runState.EncountersClearedInAct += 1
		if grantedRune then
			runState.EncountersSinceLastRune = 0
		else
			runState.EncountersSinceLastRune += 1
		end
		runState.Phase = "MapSelect"
	end

	local encounterId = if node.EncounterId ~= nil and node.EncounterId ~= ""
		then node.EncounterId
		else node.NodeId

	local encounterEvent: CombatTypes.EncounterEvent = {
		EncounterId = encounterId,
		ActId = actMap.ActId,
		NodeId = node.NodeId,
		PlaceType = node.PlaceType,
		ParticipantUserIds = table.clone(runState.ParticipantUserIds),
	}

	if Services.RunBus ~= nil then
		Services:GetRunBus().OnEncounterClear:Emit(encounterEvent)
	end

	PresentationBus:Emit("EncounterClear", {
		ActId = actMap.ActId,
		NodeId = node.NodeId,
		PlaceType = node.PlaceType,
		EncounterId = encounterId,
		OffersRune = node.OffersRune,
		GrantedRune = grantedRune,
		EncountersClearedInAct = runState.EncountersClearedInAct,
		EncountersSinceLastRune = runState.EncountersSinceLastRune,
		CampfiresVisited = runState.CampfiresVisited,
		NextPhase = runState.Phase,
		VfxKey = "Vfx_Encounter_Clear_" .. node.PlaceType,
		SfxKey = "Sfx_Encounter_Clear_" .. node.PlaceType,
	})

	local summary: NodeCompletionSummary = {
		NodeId = node.NodeId,
		PlaceType = node.PlaceType,
		EncounterId = encounterId,
		OffersRune = node.OffersRune,
		GrantedRune = grantedRune,
		EncountersClearedInAct = runState.EncountersClearedInAct,
		EncountersSinceLastRune = runState.EncountersSinceLastRune,
		CampfiresVisited = runState.CampfiresVisited,
		NextPhase = runState.Phase,
	}

	return true, summary, nil
end

function EncounterResolver:ClearRunEncounter(runTicketId: string): ()
	local active = _activeEncountersByRun[runTicketId]
	if active ~= nil then
		EventService:ClearSession(active.SessionId)
		PuzzleService:ClearSession(active.SessionId)
		_activeEncountersByRun[runTicketId] = nil
	end
end

function EncounterResolver:ResetForTests(): ()
	table.clear(_activeEncountersByRun)
	EventService:ClearAllSessions()
	PuzzleService:ClearAllSessions()
end

return EncounterResolver
