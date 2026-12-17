--!strict

-- CampfireService: builds per-entity Campfire options using the Dual-Dispatch Rule
-- (both entity.Bus.ModifyCampfireOptions AND Services:GetRunBus().ModifyCampfireOptions),
-- emits OnCampfireEnter on RunBus + PresentationBus, enforces strictly 1 choice per visit per entity,
-- and resolves Rest (Heal), BurnScroll (ScrollService), UpgradeRune (RuneService, no HP heal),
-- plus optional custom DLC option handlers.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local RuneService = require(script.Parent.RuneService)
local ScrollService = require(script.Parent.ScrollService)

export type CampfireVisitParams = {
	VisitId: string?,
	ActIndex: number,
	CampfireIndex: number,
	NodeId: string,
	Entities: { CombatTypes.Entity },
	ParticipantUserIds: { number }?,
	RestHealPercent: number?,
}

export type CampfireChoicePayload = {
	OptionId: string,
	BurnedScrollId: string?,
	BurnOptions: ScrollService.BurnScrollOptions?,
	RuneId: string?,
}

export type CampfireChoiceResult = {
	OptionId: string,
	Kind: string,
	HealedAmount: number?,
	OverhealAmount: number?,
	BurnResult: ScrollService.BurnScrollResult?,
	UpgradedRuneId: string?,
	NewRuneTier: number?,
}

export type CampfireSession = {
	VisitId: string,
	ActIndex: number,
	CampfireIndex: number,
	NodeId: string,
	ParticipantUserIds: { number },
	RestHealPercent: number,
	OptionsByEntityId: { [string]: { RunTypes.CampfireOption } },
	ChoicesMade: { [string]: CampfireChoiceResult },
}

export type CustomOptionHandler = (
	session: CampfireSession,
	entity: CombatTypes.Entity,
	option: RunTypes.CampfireOption,
	payload: CampfireChoicePayload
) -> (boolean, CampfireChoiceResult?, string?)

local DEFAULT_REST_HEAL_PERCENT = 0.35

local _sessions: { [string]: CampfireSession } = {}
local _customHandlers: { [string]: CustomOptionHandler } = {}
local _nextVisitSeq = 0

local function cloneOption(option: RunTypes.CampfireOption): RunTypes.CampfireOption
	return {
		OptionId = option.OptionId,
		Kind = option.Kind,
		Title = option.Title,
		Description = option.Description,
		Enabled = option.Enabled,
		CostShards = option.CostShards,
		HealPercent = option.HealPercent,
		TargetId = option.TargetId,
		Tags = if option.Tags ~= nil then table.clone(option.Tags) else nil,
	}
end

local function cloneOptionList(options: { RunTypes.CampfireOption }): { RunTypes.CampfireOption }
	local copy: { RunTypes.CampfireOption } = {}
	for _, option in ipairs(options) do
		table.insert(copy, cloneOption(option))
	end
	return copy
end

local function findOptionById(options: { RunTypes.CampfireOption }, optionId: string): RunTypes.CampfireOption?
	for _, option in ipairs(options) do
		if option.OptionId == optionId then
			return option
		end
	end
	return nil
end

local function collectParticipantUserIds(
	entities: { CombatTypes.Entity },
	explicitIds: { number }?
): { number }
	if explicitIds ~= nil then
		return table.clone(explicitIds)
	end
	local ids: { number } = {}
	for _, entity in ipairs(entities) do
		if entity.UserId ~= nil then
			table.insert(ids, entity.UserId)
		end
	end
	return ids
end

local CampfireService = {}
CampfireService.DefaultRestHealPercent = DEFAULT_REST_HEAL_PERCENT

function CampfireService:RegisterOptionHandler(kind: string, handler: CustomOptionHandler): ()
	assert(typeof(kind) == "string" and kind ~= "", "Campfire option handler kind must be a non-empty string")
	_customHandlers[kind] = handler
end

function CampfireService:UnregisterOptionHandler(kind: string): ()
	_customHandlers[kind] = nil
end

function CampfireService:BuildOptionsForEntity(
	entity: CombatTypes.Entity,
	actIndex: number,
	campfireIndex: number,
	participantUserIds: { number },
	restHealPercent: number?
): { RunTypes.CampfireOption }
	local healPercent = if restHealPercent ~= nil then restHealPercent else DEFAULT_REST_HEAL_PERCENT
	local isAlive = entity.CombatState ~= "Dead" and entity.HP > 0

	local options: { RunTypes.CampfireOption } = {
		{
			OptionId = "Rest",
			Kind = "Rest",
			Title = "Rest by the Campfire",
			Description = string.format("Recover %d%% of your Max HP.", math.floor(healPercent * 100 + 0.5)),
			Enabled = isAlive,
			HealPercent = healPercent,
			Tags = { "Heal", "Default" },
		},
		{
			OptionId = "BurnScroll",
			Kind = "BurnScroll",
			Title = "Burn a Scroll",
			Description = "Destroy a Scroll to upgrade an equipped Scroll (+1 Tier) or gain a permanent stat boost.",
			Enabled = isAlive,
			Tags = { "Scroll", "Default" },
		},
	}

	local ctx: CombatTypes.CampfireOptionsContext = {
		Entity = entity,
		ActIndex = actIndex,
		CampfireIndex = campfireIndex,
		ParticipantUserIds = table.clone(participantUserIds),
		Options = options,
	}

	-- Campfire Dual-Dispatch Rule (SPEC.md §4):
	-- MUST run BOTH entity.Bus.ModifyCampfireOptions AND Services:GetRunBus().ModifyCampfireOptions.
	entity.Bus.ModifyCampfireOptions:Run(ctx)
	Services:GetRunBus().ModifyCampfireOptions:Run(ctx)

	return ctx.Options
end

function CampfireService:EnterCampfire(params: CampfireVisitParams): CampfireSession
	_nextVisitSeq += 1
	local visitId = if params.VisitId ~= nil and params.VisitId ~= ""
		then params.VisitId
		else string.format("Campfire_%d_%d_%s_%d", params.ActIndex, params.CampfireIndex, params.NodeId, _nextVisitSeq)

	local restHealPercent = if params.RestHealPercent ~= nil then params.RestHealPercent else DEFAULT_REST_HEAL_PERCENT
	local participantUserIds = collectParticipantUserIds(params.Entities, params.ParticipantUserIds)

	local optionsByEntityId: { [string]: { RunTypes.CampfireOption } } = {}
	local summaryOptions: { RunTypes.CampfireOption } = {}
	local seenOptionIds: { [string]: boolean } = {}

	for _, entity in ipairs(params.Entities) do
		local entityOptions = CampfireService:BuildOptionsForEntity(
			entity,
			params.ActIndex,
			params.CampfireIndex,
			participantUserIds,
			restHealPercent
		)
		optionsByEntityId[entity.Id] = entityOptions

		for _, opt in ipairs(entityOptions) do
			if not seenOptionIds[opt.OptionId] then
				seenOptionIds[opt.OptionId] = true
				table.insert(summaryOptions, cloneOption(opt))
			end
		end
	end

	local session: CampfireSession = {
		VisitId = visitId,
		ActIndex = params.ActIndex,
		CampfireIndex = params.CampfireIndex,
		NodeId = params.NodeId,
		ParticipantUserIds = participantUserIds,
		RestHealPercent = restHealPercent,
		OptionsByEntityId = optionsByEntityId,
		ChoicesMade = {},
	}
	_sessions[visitId] = session

	local enterEvent: CombatTypes.CampfireEnterEvent = {
		ActIndex = params.ActIndex,
		CampfireIndex = params.CampfireIndex,
		NodeId = params.NodeId,
		ParticipantUserIds = table.clone(participantUserIds),
		Options = summaryOptions,
	}
	Services:GetRunBus().OnCampfireEnter:Emit(enterEvent)

	PresentationBus:Emit("CampfireEntered", {
		VisitId = visitId,
		ActIndex = params.ActIndex,
		CampfireIndex = params.CampfireIndex,
		NodeId = params.NodeId,
		ParticipantUserIds = table.clone(participantUserIds),
		VfxKey = "Campfire_WarmGlow",
		SfxKey = "Campfire_Crackle",
	})

	return session
end

function CampfireService:GetSession(visitId: string): CampfireSession?
	return _sessions[visitId]
end

function CampfireService:GetOptions(visitId: string, entity: CombatTypes.Entity): { RunTypes.CampfireOption }
	local session = _sessions[visitId]
	if session == nil then
		return {}
	end
	local cached = session.OptionsByEntityId[entity.Id]
	if cached == nil then
		cached = CampfireService:BuildOptionsForEntity(
			entity,
			session.ActIndex,
			session.CampfireIndex,
			session.ParticipantUserIds,
			session.RestHealPercent
		)
		session.OptionsByEntityId[entity.Id] = cached
	end
	return cloneOptionList(cached)
end

function CampfireService:HasChosen(visitId: string, entity: CombatTypes.Entity): boolean
	local session = _sessions[visitId]
	return session ~= nil and session.ChoicesMade[entity.Id] ~= nil
end

function CampfireService:SubmitChoice(
	visitId: string,
	entity: CombatTypes.Entity,
	payload: CampfireChoicePayload
): (boolean, CampfireChoiceResult?, string?)
	local session = _sessions[visitId]
	if session == nil then
		return false, nil, "UnknownCampfireVisit"
	end

	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return false, nil, "EntityDead"
	end

	-- Strictly enforce 1 choice per campfire visit per entity.
	if session.ChoicesMade[entity.Id] ~= nil then
		return false, nil, "ChoiceAlreadyMade"
	end

	local entityOptions = session.OptionsByEntityId[entity.Id]
	if entityOptions == nil then
		entityOptions = CampfireService:BuildOptionsForEntity(
			entity,
			session.ActIndex,
			session.CampfireIndex,
			session.ParticipantUserIds,
			session.RestHealPercent
		)
		session.OptionsByEntityId[entity.Id] = entityOptions
	end

	local chosenOption = findOptionById(entityOptions, payload.OptionId)
	if chosenOption == nil then
		return false, nil, "OptionNotAvailable"
	end
	if not chosenOption.Enabled then
		return false, nil, "OptionDisabled"
	end

	if chosenOption.Kind == "Rest" then
		local healPct = if chosenOption.HealPercent ~= nil then chosenOption.HealPercent else session.RestHealPercent
		local healAmount = math.max(1, math.floor(entity.MaxHP * healPct + 0.5))
		local api = Services:GetCombatAPI()
		local healed, overheal = api:Heal(entity, healAmount)

		local result: CampfireChoiceResult = {
			OptionId = chosenOption.OptionId,
			Kind = "Rest",
			HealedAmount = healed,
			OverhealAmount = overheal,
			BurnResult = nil,
			UpgradedRuneId = nil,
			NewRuneTier = nil,
		}
		session.ChoicesMade[entity.Id] = result

		PresentationBus:Emit("CampfireChoiceResolved", {
			VisitId = visitId,
			EntityId = entity.Id,
			OptionId = chosenOption.OptionId,
			Kind = "Rest",
			HealedAmount = healed,
			OverhealAmount = overheal,
			VfxKey = "Campfire_Rest_Heal",
			SfxKey = "Campfire_Rest_Chime",
		})

		return true, result, nil
	elseif chosenOption.Kind == "BurnScroll" then
		local burnedScrollId = payload.BurnedScrollId
		local burnOpts = payload.BurnOptions
		local consumeSlot = if burnOpts ~= nil then burnOpts.ConsumeEquippedSlot else nil
		if (burnedScrollId == nil or burnedScrollId == "") and consumeSlot ~= nil then
			burnedScrollId = entity.Equipped.ScrollIds[math.floor(consumeSlot)]
		end
		if burnedScrollId == nil or burnedScrollId == "" then
			return false, nil, "MissingScrollId"
		end

		local ok, burnRes, err = ScrollService:BurnScroll(entity, burnedScrollId, burnOpts)
		if not ok or burnRes == nil then
			return false, nil, err
		end

		local result: CampfireChoiceResult = {
			OptionId = chosenOption.OptionId,
			Kind = "BurnScroll",
			HealedAmount = 0,
			OverhealAmount = 0,
			BurnResult = burnRes,
			UpgradedRuneId = nil,
			NewRuneTier = nil,
		}
		session.ChoicesMade[entity.Id] = result

		PresentationBus:Emit("CampfireChoiceResolved", {
			VisitId = visitId,
			EntityId = entity.Id,
			OptionId = chosenOption.OptionId,
			Kind = "BurnScroll",
			BurnedScrollId = burnRes.BurnedScrollId,
			BurnMode = burnRes.Mode,
			VfxKey = "Campfire_BurnScroll",
			SfxKey = "Campfire_Ember_Burst",
		})

		return true, result, nil
	elseif chosenOption.Kind == "UpgradeRune" then
		local targetRuneId = payload.RuneId or chosenOption.TargetId or entity.Equipped.RuneIds[1]
		if targetRuneId == nil or targetRuneId == "" then
			return false, nil, "MissingRuneId"
		end

		-- Consumes Rest turn (zero HP healing) to upgrade an equipped Rune +1 tier.
		local ok, newTier, err = RuneService:UpgradeRune(entity, targetRuneId)
		if not ok or newTier == nil then
			return false, nil, err
		end

		local result: CampfireChoiceResult = {
			OptionId = chosenOption.OptionId,
			Kind = "UpgradeRune",
			HealedAmount = 0,
			OverhealAmount = 0,
			BurnResult = nil,
			UpgradedRuneId = targetRuneId,
			NewRuneTier = newTier,
		}
		session.ChoicesMade[entity.Id] = result

		PresentationBus:Emit("CampfireChoiceResolved", {
			VisitId = visitId,
			EntityId = entity.Id,
			OptionId = chosenOption.OptionId,
			Kind = "UpgradeRune",
			RuneId = targetRuneId,
			NewRuneTier = newTier,
			VfxKey = "Campfire_UpgradeRune",
			SfxKey = "Rune_Whisper_Temper",
		})

		return true, result, nil
	end

	local customHandler = _customHandlers[chosenOption.Kind]
	if customHandler ~= nil then
		local ok, customRes, err = customHandler(session, entity, chosenOption, payload)
		if not ok or customRes == nil then
			return false, nil, err
		end
		session.ChoicesMade[entity.Id] = customRes
		PresentationBus:Emit("CampfireChoiceResolved", {
			VisitId = visitId,
			EntityId = entity.Id,
			OptionId = chosenOption.OptionId,
			Kind = chosenOption.Kind,
			VfxKey = "Campfire_Custom_Action",
			SfxKey = "Campfire_Action_Chime",
		})
		return true, customRes, nil
	end

	return false, nil, "UnsupportedCampfireOption"
end

function CampfireService:CloseSession(visitId: string): boolean
	if _sessions[visitId] == nil then
		return false
	end
	_sessions[visitId] = nil
	return true
end

function CampfireService:Reset(): ()
	table.clear(_sessions)
	table.clear(_customHandlers)
	_nextVisitSeq = 0
end

return CampfireService
