--!strict

-- Narrative & choice Event state machine (StartEvent, SubmitChoice, GetSession, ClearSession).
-- Resolves ShardDelta, HealPercent, HpCostPercent, GrantRune (+ GrantRuneElement), GrantScroll,
-- and ambush payloads via EnemyPoolRoller, emitting PresentationBus string keys.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local EnemyPoolRoller = require(script.Parent.EnemyPoolRoller)

export type EventSessionStatus = "AwaitingChoice" | "AmbushActive" | "Resolved"

export type EventChoiceOutcome = {
	EventId: string,
	ChoiceId: string,
	Label: string,
	ShardDelta: number,
	HealPercent: number,
	HpCostPercent: number,
	GrantRune: boolean,
	GrantRuneElement: ContentTypes.ElementType?,
	GrantScroll: boolean,
	TriggerCombatEncounterId: string?,
	AmbushSquad: { RunTypes.RolledSquadEntry }?,
	TriggeredAmbush: boolean,
}

export type EventSession = {
	SessionId: string,
	EventId: string,
	EventDef: ContentTypes.EventDef,
	ActDef: ContentTypes.ActDef?,
	ContentPool: RunTypes.RunContentPool?,
	Depth: number,
	Seed: number,
	Status: EventSessionStatus,
	SelectedChoiceId: string?,
	Outcome: EventChoiceOutcome?,
}

export type StartEventOptions = {
	ActDef: ContentTypes.ActDef?,
	ContentPool: RunTypes.RunContentPool?,
	Depth: number?,
	Seed: number?,
	RunState: RunTypes.RunState?,
}

local _sessions: { [string]: EventSession } = {}

local function resolveEventDef(eventIdOrDef: string | ContentTypes.EventDef): ContentTypes.EventDef?
	if typeof(eventIdOrDef) == "string" then
		if ContentRegistry:GetCategory(eventIdOrDef) ~= "Events" then
			return nil
		end
		local rawDef = ContentRegistry:GetById(eventIdOrDef)
		if rawDef == nil then
			return nil
		end
		return (rawDef :: unknown) :: ContentTypes.EventDef
	end
	return eventIdOrDef
end

local function resolveActDef(actDefOption: ContentTypes.ActDef?, runState: RunTypes.RunState?): ContentTypes.ActDef?
	if actDefOption ~= nil then
		return actDefOption
	end
	if runState ~= nil and ContentRegistry:GetCategory(runState.CurrentActId) == "Acts" then
		local rawDef = ContentRegistry:GetById(runState.CurrentActId)
		if rawDef ~= nil then
			return (rawDef :: unknown) :: ContentTypes.ActDef
		end
	end
	return nil
end

local function findChoice(eventDef: ContentTypes.EventDef, choiceId: string): ContentTypes.EventChoiceDef?
	for _, choice in ipairs(eventDef.Choices) do
		if choice.ChoiceId == choiceId then
			return choice
		end
	end
	return nil
end

local function resolveTargetEntities(
	runState: RunTypes.RunState?,
	targetEntities: { CombatTypes.Entity }?
): { CombatTypes.Entity }
	if targetEntities ~= nil then
		return targetEntities
	end

	local entities: { CombatTypes.Entity } = {}
	if runState ~= nil then
		for _, userId in ipairs(runState.ParticipantUserIds) do
			local entity = EntityManager:GetEntityByUserId(userId)
			if entity ~= nil then
				table.insert(entities, entity)
			end
		end
	end
	return entities
end

local EventService = {}

function EventService:StartEvent(
	sessionId: string,
	eventIdOrDef: string | ContentTypes.EventDef,
	options: StartEventOptions?
): (EventSession?, string?)
	if sessionId == "" then
		return nil, "InvalidSessionId"
	end

	local eventDef = resolveEventDef(eventIdOrDef)
	if eventDef == nil then
		return nil, "EventNotFound"
	end

	local opts = options or ({} :: StartEventOptions)
	local runState = opts.RunState
	local contentPool = if opts.ContentPool ~= nil
		then opts.ContentPool
		elseif runState ~= nil then runState.ContentPool
		else nil
	local actDef = resolveActDef(opts.ActDef, runState)
	local depth = if opts.Depth ~= nil then opts.Depth else 1
	local seed = if opts.Seed ~= nil
		then opts.Seed
		elseif runState ~= nil then runState.Seed
		else 1

	local session: EventSession = {
		SessionId = sessionId,
		EventId = eventDef.Id,
		EventDef = eventDef,
		ActDef = actDef,
		ContentPool = contentPool,
		Depth = depth,
		Seed = seed,
		Status = "AwaitingChoice",
		SelectedChoiceId = nil,
		Outcome = nil,
	}

	_sessions[sessionId] = session

	local pres = eventDef.Presentation
	PresentationBus:Emit("EventStart", {
		SessionId = sessionId,
		EventId = eventDef.Id,
		EventName = eventDef.Name,
		ChoiceCount = #eventDef.Choices,
		AnimKey = if pres ~= nil then pres.AnimKey else nil,
		VfxKey = if pres ~= nil and pres.VfxKey ~= nil then pres.VfxKey else "Vfx_Event_Open",
		SfxKey = if pres ~= nil and pres.SfxKey ~= nil then pres.SfxKey else "Sfx_Event_Open",
	})

	return session, nil
end

function EventService:SubmitChoice(
	sessionId: string,
	choiceId: string,
	runState: RunTypes.RunState?,
	targetEntities: { CombatTypes.Entity }?
): (boolean, EventChoiceOutcome?, string?)
	local session = _sessions[sessionId]
	if session == nil then
		return false, nil, "SessionNotFound"
	end

	if session.Status ~= "AwaitingChoice" then
		return false, nil, "SessionNotAwaitingChoice"
	end

	local choice = findChoice(session.EventDef, choiceId)
	if choice == nil then
		return false, nil, "InvalidChoiceId"
	end

	local shardDelta = choice.ShardDelta or 0
	if runState ~= nil and shardDelta < 0 and runState.PendingShards < -shardDelta then
		return false, nil, "InsufficientShards"
	end

	local healPercent = math.max(0, choice.HealPercent or 0)
	local hpCostPercent = math.max(0, choice.HpCostPercent or 0)
	local grantRune = choice.GrantRune == true
	local grantScroll = choice.GrantScroll == true

	-- Apply shard mutation on RunState when provided.
	if runState ~= nil and shardDelta ~= 0 then
		runState.PendingShards = math.max(0, runState.PendingShards + shardDelta)
	end

	-- Apply HP cost and heal percent to target/participant entities if present.
	local entities = resolveTargetEntities(runState, targetEntities)
	for _, entity in ipairs(entities) do
		if entity.CombatState ~= "Dead" and entity.HP > 0 then
			if hpCostPercent > 0 then
				local hpLoss = math.max(1, math.floor(entity.MaxHP * hpCostPercent + 0.5))
				entity.HP = math.max(1, entity.HP - hpLoss)
			end
			if healPercent > 0 then
				local healAmount = math.max(1, math.floor(entity.MaxHP * healPercent + 0.5))
				if Services.CombatAPI ~= nil then
					Services.CombatAPI:Heal(entity, healAmount)
				else
					entity.HP = math.min(entity.MaxHP, entity.HP + healAmount)
				end
			end
		end
	end

	-- Resolve optional ambush payload deterministically via EnemyPoolRoller.
	local ambushBudget = choice.TriggerAmbushThreatBudget
	local combatEncounterId = choice.TriggerCombatEncounterId
	local triggersAmbush = (ambushBudget ~= nil and ambushBudget > 0)
		or (combatEncounterId ~= nil and combatEncounterId ~= "")

	local ambushSquad: { RunTypes.RolledSquadEntry }? = nil
	if triggersAmbush then
		local pool: RunTypes.RunContentPool? = if session.ContentPool ~= nil
			then session.ContentPool
			elseif runState ~= nil then runState.ContentPool
			else nil
		local actDef = resolveActDef(session.ActDef, runState)
		if pool ~= nil then
			if ambushBudget ~= nil and ambushBudget > 0 then
				ambushSquad = EnemyPoolRoller:RollAmbushSquad(actDef, pool, ambushBudget, session.Depth, session.Seed)
			else
				ambushSquad = EnemyPoolRoller:RollSquad({
					ActDef = actDef,
					ContentPool = pool,
					Depth = session.Depth,
					PlaceType = "Combat",
					Seed = session.Seed,
				})
			end
		else
			ambushSquad = {}
		end
	end

	local outcome: EventChoiceOutcome = {
		EventId = session.EventId,
		ChoiceId = choice.ChoiceId,
		Label = choice.Label,
		ShardDelta = shardDelta,
		HealPercent = healPercent,
		HpCostPercent = hpCostPercent,
		GrantRune = grantRune,
		GrantRuneElement = choice.GrantRuneElement,
		GrantScroll = grantScroll,
		TriggerCombatEncounterId = combatEncounterId,
		AmbushSquad = ambushSquad,
		TriggeredAmbush = triggersAmbush,
	}

	session.SelectedChoiceId = choice.ChoiceId
	session.Outcome = outcome
	session.Status = if triggersAmbush then "AmbushActive" else "Resolved"

	local vfxKey = "Vfx_Event_Resolve"
	local sfxKey = "Sfx_Event_Resolve"
	if triggersAmbush then
		vfxKey = "Vfx_Event_Ambush"
		sfxKey = "Sfx_Event_AmbushAlarm"
	elseif grantRune then
		vfxKey = "Vfx_Event_RuneGranted"
		sfxKey = "Sfx_Event_RuneChime"
	elseif hpCostPercent > 0 then
		vfxKey = "Vfx_Event_BloodSacrifice"
		sfxKey = "Sfx_Event_HpCost"
	elseif healPercent > 0 then
		vfxKey = "Vfx_Event_Heal"
		sfxKey = "Sfx_Event_Heal"
	end

	PresentationBus:Emit("EventChoiceResolved", {
		SessionId = sessionId,
		EventId = session.EventId,
		ChoiceId = choice.ChoiceId,
		ShardDelta = shardDelta,
		HealPercent = healPercent,
		HpCostPercent = hpCostPercent,
		GrantRune = grantRune,
		GrantRuneElement = choice.GrantRuneElement,
		GrantScroll = grantScroll,
		TriggeredAmbush = triggersAmbush,
		VfxKey = vfxKey,
		SfxKey = sfxKey,
	})

	if triggersAmbush then
		PresentationBus:Emit("EventAmbushTriggered", {
			SessionId = sessionId,
			EventId = session.EventId,
			ChoiceId = choice.ChoiceId,
			TriggerCombatEncounterId = combatEncounterId,
			ThreatBudget = ambushBudget,
			SquadSize = if ambushSquad ~= nil then #ambushSquad else 0,
			VfxKey = "Vfx_Event_AmbushSpawn",
			SfxKey = "Sfx_Event_AmbushSting",
		})
	end

	return true, outcome, nil
end

function EventService:MarkAmbushCleared(sessionId: string): boolean
	local session = _sessions[sessionId]
	if session == nil or session.Status ~= "AmbushActive" then
		return false
	end
	session.Status = "Resolved"
	PresentationBus:Emit("EventAmbushCleared", {
		SessionId = sessionId,
		EventId = session.EventId,
		VfxKey = "Vfx_Event_AmbushClear",
		SfxKey = "Sfx_Event_Victory",
	})
	return true
end

function EventService:GetSession(sessionId: string): EventSession?
	return _sessions[sessionId]
end

function EventService:ClearSession(sessionId: string): boolean
	if _sessions[sessionId] == nil then
		return false
	end
	_sessions[sessionId] = nil
	return true
end

function EventService:ClearAllSessions(): ()
	table.clear(_sessions)
end

return EventService
