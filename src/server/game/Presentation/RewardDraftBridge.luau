--!strict

-- Server-side per-player Rune & Scroll reward draft bridge (non-frozen Presentation layer).
-- Listens to RunBus.OnEncounterClear + PresentationBus (EventChoiceResolved, PuzzleSolved),
-- rolls deterministic dynamic Rune/Scroll drafts from RunContentPool + ContentRegistry,
-- and resolves ClaimReward / SkipReward via RuneService and ScrollService without touching frozen Systems.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local RunDirector = require(script.Parent.Parent.Systems.RunDirector)
local RuneService = require(script.Parent.Parent.Systems.RuneService)
local ScrollService = require(script.Parent.Parent.Systems.ScrollService)

export type RewardKind = "Rune" | "Scroll"

export type RewardChoiceSnapshot = {
	ContentId: string,
	Kind: RewardKind,
	CurrentTier: number,
	NextTier: number,
	MaxTier: number,
	IsUpgrade: boolean,
}

export type RewardOfferSnapshot = {
	OfferId: string,
	Kind: RewardKind,
	SourceNodeId: string,
	SourceLabel: string,
	PreferredElement: string?,
	SlotsFull: boolean,
	MaxScrollSlots: number,
	EquippedScrollIds: { string },
	EquippedScrollTiers: { [string]: number },
	Choices: { RewardChoiceSnapshot },
}

type PendingNodeGrant = {
	GrantRune: boolean,
	GrantRuneElement: ContentTypes.ElementType?,
	GrantScroll: boolean,
}

type OfferChangedCallback = () -> ()

local MAX_DRAFT_CHOICES = 3

local RARITY_WEIGHTS: { [string]: number } = {
	Common = 45,
	Uncommon = 30,
	Rare = 16,
	Epic = 6,
	Legendary = 2.5,
	Mythic = 0.5,
}
table.freeze(RARITY_WEIGHTS)

local _initialized = false
local _offerSeq = 0
local _offersByUserId: { [number]: { RewardOfferSnapshot } } = {}
local _pendingNodeGrants: { [string]: PendingNodeGrant } = {}
local _runBusHandles: { CombatTypes.DisconnectHandle } = {}
local _presentationHandle: CombatTypes.DisconnectHandle? = nil
local _onChangedCallback: OfferChangedCallback? = nil

local function hashString(str: string): number
	local h = 2166136261
	for i = 1, #str do
		h = bit32.bxor(h, string.byte(str, i))
		h = (h * 16777619) % 2147483647
	end
	return math.max(1, h)
end

local function cloneNumberMap(source: { [string]: number }): { [string]: number }
	local out: { [string]: number } = {}
	for k, v in pairs(source) do
		out[k] = v
	end
	return out
end

local function pickWeightedIndex(weights: { number }, rng: Random): number
	local total = 0
	for _, w in ipairs(weights) do
		total += w
	end
	if total <= 0 then
		return 1
	end
	local roll = rng:NextNumber() * total
	local cumulative = 0
	for index, w in ipairs(weights) do
		cumulative += w
		if roll <= cumulative then
			return index
		end
	end
	return #weights
end

local function notifyChanged(): ()
	local cb = _onChangedCallback
	if cb ~= nil then
		cb()
	end
end

local function buildRuneChoices(
	entity: CombatTypes.Entity,
	contentPool: RunTypes.RunContentPool,
	preferredElement: ContentTypes.ElementType?,
	rng: Random
): { RewardChoiceSnapshot }
	local preferredPool: { ContentTypes.RuneDef } = {}
	local generalPool: { ContentTypes.RuneDef } = {}
	local seen: { [string]: boolean } = {}

	local candidateIds: { string } = {}
	if #contentPool.AllowedRuneIds > 0 then
		for _, id in ipairs(contentPool.AllowedRuneIds) do
			table.insert(candidateIds, id)
		end
	else
		for _, def in ipairs(ContentRegistry:GetByCategory("Runes")) do
			table.insert(candidateIds, def.Id)
		end
	end
	table.sort(candidateIds)

	for _, runeId in ipairs(candidateIds) do
		if not seen[runeId] and ContentRegistry:GetCategory(runeId) == "Runes" then
			seen[runeId] = true
			local rawDef = ContentRegistry:GetById(runeId)
			if rawDef ~= nil then
				local runeDef = (rawDef :: unknown) :: ContentTypes.RuneDef
				local currentTier = RuneService:GetRuneTier(entity, runeId)
				local maxTier = RuneService:GetMaxTier(runeId)
				if currentTier < maxTier then
					if preferredElement ~= nil and runeDef.Element == preferredElement then
						table.insert(preferredPool, runeDef)
					else
						table.insert(generalPool, runeDef)
					end
				end
			end
		end
	end

	local chosenDefs: { ContentTypes.RuneDef } = {}

	local function drawFrom(pool: { ContentTypes.RuneDef }): ()
		while #chosenDefs < MAX_DRAFT_CHOICES and #pool > 0 do
			local weights: { number } = {}
			for _, def in ipairs(pool) do
				table.insert(weights, RARITY_WEIGHTS[def.Rarity] or 10)
			end
			local idx = pickWeightedIndex(weights, rng)
			local picked = pool[idx]
			table.remove(pool, idx)
			table.insert(chosenDefs, picked)
		end
	end

	drawFrom(preferredPool)
	drawFrom(generalPool)

	local choices: { RewardChoiceSnapshot } = {}
	for _, def in ipairs(chosenDefs) do
		local currentTier = RuneService:GetRuneTier(entity, def.Id)
		local maxTier = RuneService:GetMaxTier(def.Id)
		local item: RewardChoiceSnapshot = {
			ContentId = def.Id,
			Kind = "Rune" :: RewardKind,
			CurrentTier = currentTier,
			NextTier = math.min(maxTier, currentTier + 1),
			MaxTier = maxTier,
			IsUpgrade = currentTier > 0,
		}
		table.insert(choices, item)
	end

	return choices
end

local function buildScrollChoices(
	entity: CombatTypes.Entity,
	contentPool: RunTypes.RunContentPool,
	rng: Random
): { RewardChoiceSnapshot }
	local exclude: { [string]: boolean } = {}
	local allowedIds = contentPool.AllowedScrollIds

	for _, scrollId in ipairs(allowedIds) do
		-- Check learnability with slot 1 override so full slots still permit replacement drafts,
		-- while rejecting already-equipped or disallowed class-pool scrolls cleanly.
		local canLearn = ScrollService:CanLearnScroll(entity, scrollId, 1)
		if not canLearn then
			exclude[scrollId] = true
		end
	end

	local rolledIds = ScrollService:RollScrolls(contentPool, {
		Count = MAX_DRAFT_CHOICES,
		AllowDuplicates = false,
		ExcludeIds = exclude,
		Rng = rng,
	})

	local choices: { RewardChoiceSnapshot } = {}
	for _, scrollId in ipairs(rolledIds) do
		local item: RewardChoiceSnapshot = {
			ContentId = scrollId,
			Kind = "Scroll" :: RewardKind,
			CurrentTier = 0,
			NextTier = 1,
			MaxTier = ScrollService.MaxScrollTier,
			IsUpgrade = false,
		}
		table.insert(choices, item)
	end

	return choices
end

local function queueOfferForUser(userId: number, offer: RewardOfferSnapshot): ()
	local queue = _offersByUserId[userId]
	if queue == nil then
		queue = {}
		_offersByUserId[userId] = queue
	end
	table.insert(queue, offer)
end

local function queueDraftsForEncounterClear(ev: CombatTypes.EncounterEvent): ()
	local runState = RunDirector:GetRunState()
	if runState == nil or runState.CurrentMap == nil then
		return
	end
	if ev.PlaceType == "Campfire" or ev.PlaceType == "Boss" then
		_pendingNodeGrants[ev.NodeId] = nil
		return
	end

	local node = runState.CurrentMap.Nodes[ev.NodeId]
	local pendingGrant = _pendingNodeGrants[ev.NodeId]
	_pendingNodeGrants[ev.NodeId] = nil

	local shouldGrantRune = (node ~= nil and (node.OffersRune or node.RewardHint == "Rune" or node.RewardHint == "EliteRune"))
		or (pendingGrant ~= nil and pendingGrant.GrantRune)
	local preferredElement: ContentTypes.ElementType? = if pendingGrant ~= nil then pendingGrant.GrantRuneElement else nil
	local explicitGrantScroll = pendingGrant ~= nil and pendingGrant.GrantScroll

	local sourceLabel = if ev.PlaceType == "Elite"
		then "Elite Victory Spoils"
		elseif ev.PlaceType == "Event" then "Shrine Blessing"
		elseif ev.PlaceType == "Puzzle" then "Puzzle Vault Reward"
		else "Encounter Spoils"

	local queuedAny = false

	for _, userId in ipairs(runState.ParticipantUserIds) do
		local entity = RunDirector:GetPlayerEntity(userId)
		if entity ~= nil and entity.CombatState ~= "Dead" and entity.HP > 0 then
			local baseSeed = runState.Seed + runState.ActIndex * 7919 + hashString(ev.NodeId) + userId * 131

			if shouldGrantRune then
				local runeChoices = buildRuneChoices(entity, runState.ContentPool, preferredElement, Random.new(baseSeed + 17))
				if #runeChoices > 0 then
					_offerSeq += 1
					queueOfferForUser(userId, {
						OfferId = string.format("Offer_%d_%s_Rune", _offerSeq, ev.NodeId),
						Kind = "Rune",
						SourceNodeId = ev.NodeId,
						SourceLabel = sourceLabel,
						PreferredElement = preferredElement,
						SlotsFull = false,
						MaxScrollSlots = CombatConstants.MaxScrollSlots,
						EquippedScrollIds = table.clone(entity.Equipped.ScrollIds),
						EquippedScrollTiers = cloneNumberMap(entity.Equipped.ScrollTiers),
						Choices = runeChoices,
					})
					queuedAny = true
				end
			end

			local shouldGrantScroll = explicitGrantScroll
				or (
					not shouldGrantRune
					and (ev.PlaceType == "Combat" or ev.PlaceType == "Elite")
					and (#entity.Equipped.ScrollIds < CombatConstants.MaxScrollSlots or (runState.EncountersClearedInAct % 2 == 0))
				)

			if shouldGrantScroll then
				local scrollChoices = buildScrollChoices(entity, runState.ContentPool, Random.new(baseSeed + 53))
				if #scrollChoices > 0 then
					_offerSeq += 1
					queueOfferForUser(userId, {
						OfferId = string.format("Offer_%d_%s_Scroll", _offerSeq, ev.NodeId),
						Kind = "Scroll",
						SourceNodeId = ev.NodeId,
						SourceLabel = sourceLabel,
						PreferredElement = nil,
						SlotsFull = #entity.Equipped.ScrollIds >= CombatConstants.MaxScrollSlots,
						MaxScrollSlots = CombatConstants.MaxScrollSlots,
						EquippedScrollIds = table.clone(entity.Equipped.ScrollIds),
						EquippedScrollTiers = cloneNumberMap(entity.Equipped.ScrollTiers),
						Choices = scrollChoices,
					})
					queuedAny = true
				end
			end
		end
	end

	if queuedAny then
		notifyChanged()
	end
end

local function handlePresentationEvent(eventType: string, payload: PresentationBus.PresentationPayload): ()
	local runState = RunDirector:GetRunState()
	if runState == nil or runState.CurrentMap == nil then
		return
	end
	local nodeId = runState.CurrentMap.CurrentNodeId
	if nodeId == nil or nodeId == "" then
		return
	end

	if eventType == "EventChoiceResolved" then
		local grantRune = payload["GrantRune"] == true
		local grantScroll = payload["GrantScroll"] == true
		if grantRune or grantScroll then
			local existing: PendingNodeGrant? = _pendingNodeGrants[nodeId]
			local grant: PendingNodeGrant
			if existing ~= nil then
				grant = existing
			else
				local freshGrant: PendingNodeGrant = {
					GrantRune = false,
					GrantRuneElement = nil :: ContentTypes.ElementType?,
					GrantScroll = false,
				}
				grant = freshGrant
				_pendingNodeGrants[nodeId] = freshGrant
			end
			if grantRune then
				grant.GrantRune = true
				local elem = payload["GrantRuneElement"]
				if typeof(elem) == "string" and elem ~= "" then
					grant.GrantRuneElement = elem :: ContentTypes.ElementType
				end
			end
			if grantScroll then
				grant.GrantScroll = true
			end
		end
	elseif eventType == "PuzzleSolved" then
		if payload["GrantsRune"] == true then
			local existing: PendingNodeGrant? = _pendingNodeGrants[nodeId]
			if existing == nil then
				local grant: PendingNodeGrant = {
					GrantRune = true,
					GrantRuneElement = nil :: ContentTypes.ElementType?,
					GrantScroll = false,
				}
				_pendingNodeGrants[nodeId] = grant
			else
				existing.GrantRune = true
			end
		end
	end
end

local function clearAllPendingOffers(): ()
	if next(_offersByUserId) ~= nil then
		table.clear(_offersByUserId)
		notifyChanged()
	end
end

local RewardDraftBridge = {}

function RewardDraftBridge:Init(runBus: CombatTypes.EventBus?, onChanged: OfferChangedCallback?): ()
	if onChanged ~= nil then
		_onChangedCallback = onChanged
	end
	if _initialized then
		return
	end
	_initialized = true

	local bus = runBus or Services.RunBus
	if bus ~= nil then
		table.insert(
			_runBusHandles,
			bus.OnEncounterStart:Subscribe(function(_ev: CombatTypes.EncounterEvent)
				clearAllPendingOffers()
			end, 60)
		)

		table.insert(
			_runBusHandles,
			bus.OnCampfireEnter:Subscribe(function(_ev: CombatTypes.CampfireEnterEvent)
				clearAllPendingOffers()
			end, 60)
		)

		table.insert(
			_runBusHandles,
			bus.OnEncounterClear:Subscribe(function(ev: CombatTypes.EncounterEvent)
				queueDraftsForEncounterClear(ev)
			end, 120)
		)
	end

	_presentationHandle = PresentationBus:Subscribe(handlePresentationEvent)
end

function RewardDraftBridge:GetPendingOffer(userId: number): RewardOfferSnapshot?
	local queue = _offersByUserId[userId]
	if queue == nil or #queue == 0 then
		return nil
	end
	local head = queue[1]

	-- Refresh live equipped scroll snapshot in case player state changed between offers.
	local entity = RunDirector:GetPlayerEntity(userId)
	if entity ~= nil then
		head.SlotsFull = #entity.Equipped.ScrollIds >= CombatConstants.MaxScrollSlots
		head.EquippedScrollIds = table.clone(entity.Equipped.ScrollIds)
		head.EquippedScrollTiers = cloneNumberMap(entity.Equipped.ScrollTiers)
	end

	return head
end

function RewardDraftBridge:HasPendingOffer(userId: number): boolean
	local queue = _offersByUserId[userId]
	return queue ~= nil and #queue > 0
end

function RewardDraftBridge:ClaimReward(
	player: Player,
	offerId: string,
	choiceId: string,
	replaceSlotIndex: number?
): (boolean, string?)
	local queue = _offersByUserId[player.UserId]
	if queue == nil or #queue == 0 then
		return false, "NoPendingReward"
	end

	local offer = queue[1]
	if offer.OfferId ~= offerId then
		return false, "OfferIdMismatch"
	end

	local entity = RunDirector:GetPlayerEntity(player)
	if entity == nil then
		return false, "EntityNotFound"
	end
	if entity.CombatState == "Dead" or entity.HP <= 0 then
		return false, "EntityDead"
	end

	local matchedChoice: RewardChoiceSnapshot? = nil
	for _, choice in ipairs(offer.Choices) do
		if choice.ContentId == choiceId then
			matchedChoice = choice
			break
		end
	end
	if matchedChoice == nil then
		return false, "InvalidRewardChoice"
	end

	if offer.Kind == "Rune" then
		if RuneService:HasRune(entity, choiceId) then
			local ok, _, err = RuneService:UpgradeRune(entity, choiceId)
			if not ok then
				return false, err or "RuneUpgradeFailed"
			end
		else
			local ok, err = RuneService:Equip(entity, choiceId, 1)
			if not ok then
				return false, err or "RuneEquipFailed"
			end
		end
	elseif offer.Kind == "Scroll" then
		local ok, _, err = ScrollService:LearnScroll(entity, choiceId, replaceSlotIndex)
		if not ok then
			return false, err or "LearnScrollFailed"
		end
	else
		return false, "UnsupportedRewardKind"
	end

	table.remove(queue, 1)
	if #queue == 0 then
		_offersByUserId[player.UserId] = nil
	end

	return true, nil
end

function RewardDraftBridge:SkipReward(player: Player, offerId: string): (boolean, string?)
	local queue = _offersByUserId[player.UserId]
	if queue == nil or #queue == 0 then
		return false, "NoPendingReward"
	end

	local offer = queue[1]
	if offerId ~= "" and offer.OfferId ~= offerId then
		return false, "OfferIdMismatch"
	end

	table.remove(queue, 1)
	if #queue == 0 then
		_offersByUserId[player.UserId] = nil
	end

	return true, nil
end

function RewardDraftBridge:ClearForPlayer(userId: number): ()
	_offersByUserId[userId] = nil
end

function RewardDraftBridge:Reset(): ()
	for _, handle in ipairs(_runBusHandles) do
		handle:Disconnect()
	end
	table.clear(_runBusHandles)
	if _presentationHandle ~= nil then
		_presentationHandle:Disconnect()
		_presentationHandle = nil
	end
	table.clear(_offersByUserId)
	table.clear(_pendingNodeGrants)
	_offerSeq = 0
	_onChangedCallback = nil
	_initialized = false
end

return RewardDraftBridge
