--!strict

-- ScrollService: handles seeded Scroll rolling from RunContentPool, eligibility checks via
-- ModifyCanLearnScroll, Learn vs Burn (tier upgrade or permanent stat boost), and CastScroll
-- (ModifyScrollCast -> Cancelled/Cooldown -> SpendMana -> "Scroll:" cooldown -> OnCast -> OnScrollCast -> PresentationBus).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local AbilityContext = require(script.Parent.Parent.Combat.AbilityContext)
local DefenseService = require(script.Parent.Parent.Combat.DefenseService)
local ManaService = require(script.Parent.Parent.Combat.ManaService)
local MotionService = require(script.Parent.Parent.Combat.MotionService)

export type ScrollRollOptions = {
	ClassId: string?,
	Rarity: ContentTypes.RarityType?,
	Element: ContentTypes.ElementType?,
	Count: number?,
	AllowDuplicates: boolean?,
	ExcludeIds: { [string]: boolean }?,
	Rng: Random?,
	Seed: number?,
}

export type BurnScrollMode = "UpgradeScroll" | "StatBoost"

export type BurnScrollOptions = {
	Mode: BurnScrollMode?,
	TargetSlotIndex: number?,
	TargetScrollId: string?,
	StatName: string?,
	StatAmount: number?,
	ConsumeEquippedSlot: number?,
}

export type BurnScrollResult = {
	BurnedScrollId: string,
	Mode: BurnScrollMode,
	UpgradedScrollId: string?,
	NewTier: number?,
	StatName: string?,
	StatBonus: number?,
	ModifierId: string?,
}

local SCROLL_COOLDOWN_PREFIX = "Scroll:"
local MAX_SCROLL_SLOTS = CombatConstants.MaxScrollSlots
local MAX_SCROLL_TIER = 6
local TIER_POWER_STEP = 0.20
local SCROLL_BURN_SOURCE = "ScrollBurn"

local RARITY_WEIGHTS: { [string]: number } = {
	Common = 50,
	Uncommon = 30,
	Rare = 15,
	Epic = 4,
	Legendary = 1,
	Mythic = 0.5,
}
table.freeze(RARITY_WEIGHTS)

local DEFAULT_BURN_STAT_BONUSES: { [string]: number } = {
	AttackPower = 3,
	MaxHP = 10,
	MaxMana = 10,
	MaxPoise = 8,
	MoveSpeed = 0.5,
}
table.freeze(DEFAULT_BURN_STAT_BONUSES)

local _burnModSeq = 0
local _clockOverride: (() -> number)? = nil

local function getNow(now: number?): number
	if now ~= nil then
		return now
	end
	if _clockOverride ~= nil then
		return _clockOverride()
	end
	return os.clock()
end

local function resolveScrollDamageType(element: ContentTypes.ElementType): CombatTypes.DamageType
	if element == "Earth" then
		return "Earth"
	elseif element == "Water" then
		return "Water"
	elseif element == "Fire" then
		return "Fire"
	elseif element == "Air" then
		return "Air"
	elseif element == "Spirit" then
		return "Spirit"
	end
	return "Aether"
end

local function getScrollDef(scrollId: string): ContentTypes.ScrollDef?
	if ContentRegistry:GetCategory(scrollId) ~= "Scrolls" then
		return nil
	end
	return ContentRegistry:GetById(scrollId) :: ContentTypes.ScrollDef?
end

local function containsString(list: { string }, target: string): boolean
	for _, item in ipairs(list) do
		if item == target then
			return true
		end
	end
	return false
end

local function findScrollSlot(entity: CombatTypes.Entity, scrollId: string): number?
	for index, equippedId in ipairs(entity.Equipped.ScrollIds) do
		if equippedId == scrollId then
			return index
		end
	end
	return nil
end

local function removeEquippedSlot(entity: CombatTypes.Entity, slotIndex: number): string?
	local removedId = entity.Equipped.ScrollIds[slotIndex]
	if removedId == nil then
		return nil
	end
	table.remove(entity.Equipped.ScrollIds, slotIndex)
	entity.Equipped.ScrollTiers[removedId] = nil
	return removedId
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

local ScrollService = {}
ScrollService.MaxScrollSlots = MAX_SCROLL_SLOTS
ScrollService.MaxScrollTier = MAX_SCROLL_TIER
ScrollService.CooldownPrefix = SCROLL_COOLDOWN_PREFIX
ScrollService.DefaultBurnStatBonuses = DEFAULT_BURN_STAT_BONUSES

function ScrollService:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function ScrollService:GetScrollCooldownKey(scrollId: string): string
	return SCROLL_COOLDOWN_PREFIX .. scrollId
end

function ScrollService:GetScrollTier(entity: CombatTypes.Entity, scrollId: string): number
	return entity.Equipped.ScrollTiers[scrollId] or 0
end

function ScrollService:GetCooldownRemaining(entity: CombatTypes.Entity, scrollId: string, now: number?): number
	local currentTime = getNow(now)
	local expiresAt = entity.Cooldowns[SCROLL_COOLDOWN_PREFIX .. scrollId] or 0
	return math.max(0, expiresAt - currentTime)
end

function ScrollService:RollScrolls(contentPool: RunTypes.RunContentPool, options: ScrollRollOptions?): { string }
	local opts = options or ({} :: ScrollRollOptions)
	local count = if opts.Count ~= nil then math.max(0, math.floor(opts.Count)) else 1
	if count == 0 then
		return {}
	end

	local candidates: { ContentTypes.ScrollDef } = {}
	for _, scrollId in ipairs(contentPool.AllowedScrollIds) do
		if opts.ExcludeIds == nil or not opts.ExcludeIds[scrollId] then
			local def = getScrollDef(scrollId)
			if def ~= nil then
				local matches = true
				if opts.ClassId ~= nil and #def.ClassPool > 0 and not containsString(def.ClassPool, opts.ClassId) then
					matches = false
				end
				if matches and opts.Rarity ~= nil and def.Rarity ~= opts.Rarity then
					matches = false
				end
				if matches and opts.Element ~= nil and def.Element ~= opts.Element then
					matches = false
				end
				if matches then
					table.insert(candidates, def)
				end
			end
		end
	end

	if #candidates == 0 then
		return {}
	end

	table.sort(candidates, function(a: ContentTypes.ScrollDef, b: ContentTypes.ScrollDef): boolean
		return a.Id < b.Id
	end)

	local rng = if opts.Rng ~= nil then opts.Rng else Random.new(opts.Seed or 1)
	local allowDuplicates = opts.AllowDuplicates == true
	local pool = table.clone(candidates)
	local rolled: { string } = {}

	for _ = 1, count do
		if #pool == 0 then
			break
		end

		local weights: { number } = {}
		for _, def in ipairs(pool) do
			table.insert(weights, RARITY_WEIGHTS[def.Rarity] or 1)
		end

		local chosenIndex = pickWeightedIndex(weights, rng)
		local chosenDef = pool[chosenIndex]
		table.insert(rolled, chosenDef.Id)

		if not allowDuplicates then
			table.remove(pool, chosenIndex)
		end
	end

	return rolled
end

function ScrollService:RollScroll(contentPool: RunTypes.RunContentPool, options: ScrollRollOptions?): string?
	local opts = if options ~= nil then table.clone(options) else ({} :: ScrollRollOptions)
	opts.Count = 1
	local rolled = ScrollService:RollScrolls(contentPool, opts)
	return rolled[1]
end

function ScrollService:CanLearnScroll(
	entity: CombatTypes.Entity,
	scrollId: string,
	replaceSlotIndex: number?
): (boolean, string?, CombatTypes.CanLearnScrollContext?)
	local scrollDef = getScrollDef(scrollId)
	if scrollDef == nil then
		return false, "UnknownScroll", nil
	end

	if findScrollSlot(entity, scrollId) ~= nil then
		return false, "ScrollAlreadyEquipped", nil
	end

	local classId = entity.Equipped.ClassId
	local inClassPool = #scrollDef.ClassPool == 0
		or (classId ~= nil and containsString(scrollDef.ClassPool, classId))

	local ctx: CombatTypes.CanLearnScrollContext = {
		Entity = entity,
		ScrollId = scrollId,
		ScrollClassPool = table.clone(scrollDef.ClassPool),
		CurrentScrollCount = #entity.Equipped.ScrollIds,
		MaxScrollSlots = MAX_SCROLL_SLOTS,
		Allowed = inClassPool,
		Reason = if inClassPool then nil else "ScrollNotInClassPool",
	}

	entity.Bus.ModifyCanLearnScroll:Run(ctx)

	if not ctx.Allowed then
		return false, ctx.Reason or "CannotLearnScroll", ctx
	end

	if replaceSlotIndex ~= nil then
		local slot = math.floor(replaceSlotIndex)
		if slot < 1 or slot > ctx.MaxScrollSlots then
			ctx.Allowed = false
			ctx.Reason = "InvalidScrollSlot"
			return false, ctx.Reason, ctx
		end
	elseif ctx.CurrentScrollCount >= ctx.MaxScrollSlots then
		ctx.Allowed = false
		ctx.Reason = "ScrollSlotsFull"
		return false, ctx.Reason, ctx
	end

	return true, nil, ctx
end

function ScrollService:LearnScroll(
	entity: CombatTypes.Entity,
	scrollId: string,
	replaceSlotIndex: number?
): (boolean, number?, string?)
	local canLearn, reason, ctx = ScrollService:CanLearnScroll(entity, scrollId, replaceSlotIndex)
	if not canLearn or ctx == nil then
		return false, nil, reason
	end

	local scrollDef = getScrollDef(scrollId)
	if scrollDef == nil then
		return false, nil, "UnknownScroll"
	end

	local slotIndex: number
	local replacedScrollId: string? = nil

	if replaceSlotIndex ~= nil then
		local requestedSlot = math.floor(replaceSlotIndex)
		if requestedSlot <= #entity.Equipped.ScrollIds then
			replacedScrollId = entity.Equipped.ScrollIds[requestedSlot]
			if replacedScrollId ~= nil then
				entity.Equipped.ScrollTiers[replacedScrollId] = nil
			end
			entity.Equipped.ScrollIds[requestedSlot] = scrollId
			slotIndex = requestedSlot
		else
			table.insert(entity.Equipped.ScrollIds, scrollId)
			slotIndex = #entity.Equipped.ScrollIds
		end
	else
		table.insert(entity.Equipped.ScrollIds, scrollId)
		slotIndex = #entity.Equipped.ScrollIds
	end

	entity.Equipped.ScrollTiers[scrollId] = 1

	PresentationBus:Emit("ScrollLearned", {
		EntityId = entity.Id,
		ScrollId = scrollId,
		SlotIndex = slotIndex,
		ReplacedScrollId = replacedScrollId,
		Tier = 1,
		VfxKey = if scrollDef.Presentation ~= nil then scrollDef.Presentation.VfxKey else "Scroll_Learn_Flash",
		SfxKey = if scrollDef.Presentation ~= nil then scrollDef.Presentation.SfxKey else "Scroll_Learn_Chime",
	})

	return true, slotIndex, nil
end

function ScrollService:BurnScroll(
	entity: CombatTypes.Entity,
	burnedScrollId: string,
	options: BurnScrollOptions?
): (boolean, BurnScrollResult?, string?)
	local opts = options or ({} :: BurnScrollOptions)

	local resolvedBurnId = burnedScrollId
	local consumeSlot: number? = nil
	if opts.ConsumeEquippedSlot ~= nil then
		local slot = math.floor(opts.ConsumeEquippedSlot)
		local equippedAtSlot = entity.Equipped.ScrollIds[slot]
		if equippedAtSlot == nil then
			return false, nil, "EmptyScrollSlot"
		end
		if resolvedBurnId ~= "" and resolvedBurnId ~= equippedAtSlot then
			return false, nil, "ScrollSlotMismatch"
		end
		resolvedBurnId = equippedAtSlot
		consumeSlot = slot
	end

	local burnedDef = getScrollDef(resolvedBurnId)
	if burnedDef == nil then
		return false, nil, "UnknownScroll"
	end

	local mode: BurnScrollMode
	if opts.Mode ~= nil then
		mode = opts.Mode
	elseif opts.TargetSlotIndex ~= nil or opts.TargetScrollId ~= nil then
		mode = "UpgradeScroll"
	else
		mode = "StatBoost"
	end

	if mode == "UpgradeScroll" then
		local targetScrollId: string? = nil

		if opts.TargetSlotIndex ~= nil then
			local targetSlot = math.floor(opts.TargetSlotIndex)
			if consumeSlot ~= nil and targetSlot == consumeSlot then
				return false, nil, "CannotUpgradeConsumedScroll"
			end
			targetScrollId = entity.Equipped.ScrollIds[targetSlot]
		elseif opts.TargetScrollId ~= nil then
			if findScrollSlot(entity, opts.TargetScrollId) ~= nil then
				if consumeSlot ~= nil and entity.Equipped.ScrollIds[consumeSlot] == opts.TargetScrollId then
					return false, nil, "CannotUpgradeConsumedScroll"
				end
				targetScrollId = opts.TargetScrollId
			end
		else
			for index, equippedId in ipairs(entity.Equipped.ScrollIds) do
				if consumeSlot == nil or index ~= consumeSlot then
					targetScrollId = equippedId
					break
				end
			end
		end

		if targetScrollId == nil then
			return false, nil, "NoTargetScrollEquipped"
		end

		local currentTier = entity.Equipped.ScrollTiers[targetScrollId] or 1
		if currentTier >= MAX_SCROLL_TIER then
			return false, nil, "ScrollAtMaxTier"
		end

		if consumeSlot ~= nil then
			removeEquippedSlot(entity, consumeSlot)
		end

		local newTier = currentTier + 1
		entity.Equipped.ScrollTiers[targetScrollId] = newTier

		local result: BurnScrollResult = {
			BurnedScrollId = resolvedBurnId,
			Mode = "UpgradeScroll",
			UpgradedScrollId = targetScrollId,
			NewTier = newTier,
			StatName = nil,
			StatBonus = nil,
			ModifierId = nil,
		}

		PresentationBus:Emit("ScrollBurned", {
			EntityId = entity.Id,
			BurnedScrollId = resolvedBurnId,
			Mode = "UpgradeScroll",
			UpgradedScrollId = targetScrollId,
			NewTier = newTier,
			VfxKey = "Scroll_Burn_Upgrade",
			SfxKey = "Scroll_Burn_Chime",
		})

		return true, result, nil
	end

	-- Mode == "StatBoost"
	local statName = if opts.StatName ~= nil and opts.StatName ~= "" then opts.StatName else "AttackPower"
	local statBonus = if opts.StatAmount ~= nil
		then opts.StatAmount
		else (DEFAULT_BURN_STAT_BONUSES[statName] or 3)

	if statBonus <= 0 then
		return false, nil, "InvalidStatBonus"
	end

	if consumeSlot ~= nil then
		removeEquippedSlot(entity, consumeSlot)
	end

	_burnModSeq += 1
	local modifierId = string.format("ScrollBurn_%s_%d", statName, _burnModSeq)
	entity.Stats:AddModifier({
		Id = modifierId,
		Stat = statName,
		Layer = "Flat",
		Value = statBonus,
		Source = SCROLL_BURN_SOURCE,
	})
	EntityManager:SyncDerivedStats(entity)

	local result: BurnScrollResult = {
		BurnedScrollId = resolvedBurnId,
		Mode = "StatBoost",
		UpgradedScrollId = nil,
		NewTier = nil,
		StatName = statName,
		StatBonus = statBonus,
		ModifierId = modifierId,
	}

	PresentationBus:Emit("ScrollBurned", {
		EntityId = entity.Id,
		BurnedScrollId = resolvedBurnId,
		Mode = "StatBoost",
		StatName = statName,
		StatBonus = statBonus,
		ModifierId = modifierId,
		VfxKey = "Scroll_Burn_Empower",
		SfxKey = "Scroll_Burn_Ember",
	})

	return true, result, nil
end

function ScrollService:CastScroll(
	entity: CombatTypes.Entity,
	slotIndex: number,
	targetPos: Vector3?,
	now: number?
): (boolean, string?, CombatTypes.ScrollCastContext?)
	local slot = math.floor(slotIndex)
	if slot < 1 or slot > MAX_SCROLL_SLOTS then
		return false, "InvalidScrollSlot", nil
	end

	local currentTime = getNow(now)
	local canAct, blockReason = DefenseService:CanPerformAction(entity, currentTime, "Scroll")
	if not canAct then
		return false, blockReason, nil
	end

	local scrollId = entity.Equipped.ScrollIds[slot]
	if scrollId == nil or scrollId == "" then
		return false, "EmptyScrollSlot", nil
	end

	local scrollDef = getScrollDef(scrollId)
	if scrollDef == nil then
		return false, "UnknownScroll", nil
	end

	local cooldownKey = SCROLL_COOLDOWN_PREFIX .. scrollId
	if (entity.Cooldowns[cooldownKey] or 0) > currentTime then
		return false, "OnCooldown", nil
	end

	local tier = entity.Equipped.ScrollTiers[scrollId] or 1
	local powerMult = 1.0 + (tier - 1) * TIER_POWER_STEP

	local presentation: CombatTypes.PresentationKeys = if scrollDef.Presentation ~= nil
		then {
			AnimKey = scrollDef.Presentation.AnimKey,
			VfxKey = scrollDef.Presentation.VfxKey,
			SfxKey = scrollDef.Presentation.SfxKey,
		}
		else {
			AnimKey = "Scroll_Cast",
			VfxKey = "Scroll_Burst",
			SfxKey = "Scroll_Cast",
		}

	local api = Services:GetCombatAPI()
	local ctxMeta: CombatTypes.AbilityContextMeta = {
		SourceId = scrollId,
		ActionKind = "Scroll",
		Element = resolveScrollDamageType(scrollDef.Element),
		PowerMult = powerMult,
		TargetPosition = targetPos,
		Presentation = presentation,
		Tags = { ScrollCast = true },
	}
	local createCtxFn = api.CreateContext
	local abilityCtx: CombatTypes.AbilityContext = if createCtxFn ~= nil
		then createCtxFn(api, entity, ctxMeta)
		else AbilityContext.new(entity, api, ctxMeta)

	local ctx: CombatTypes.ScrollCastContext = {
		Caster = entity,
		ScrollId = scrollId,
		ScrollClassPool = table.clone(scrollDef.ClassPool),
		ScrollTier = tier,
		SlotIndex = slot,
		ManaCost = scrollDef.ManaCost,
		Cooldown = scrollDef.Cooldown,
		PowerMult = powerMult,
		TargetPosition = targetPos,
		Ctx = abilityCtx,
		Cancelled = false,
		Presentation = presentation,
		Tags = {},
	}

	-- Phase 1: ModifyScrollCast (e.g. AetherSpellcaster 1.4x non-native Mana cost or Cooldown tweaks)
	entity.Bus.ModifyScrollCast:Run(ctx)

	if ctx.Cancelled then
		return false, "Cancelled", ctx
	end

	abilityCtx.PowerMult = ctx.PowerMult
	abilityCtx.TargetPosition = ctx.TargetPosition

	local manaCost = math.max(0, ctx.ManaCost)
	if manaCost > 0 then
		local spent = api:SpendMana(entity, manaCost)
		if not spent then
			return false, "InsufficientMana", ctx
		end
	end

	-- Apply CDR after ModifyScrollCast and store absolute os.clock() expiration timestamp.
	local cdr = math.clamp(entity.CooldownReduction, 0, 0.80)
	local effectiveCooldown = math.max(0, ctx.Cooldown * (1 - cdr))
	ctx.Cooldown = effectiveCooldown
	if effectiveCooldown > 0 then
		entity.Cooldowns[cooldownKey] = currentTime + effectiveCooldown
	end

	ManaService:MarkInCombat(entity, currentTime)
	entity.CombatState = "Casting"

	if scrollDef.OnCast ~= nil then
		scrollDef.OnCast(ctx, api)
	end

	-- Auto-emit declarative VfxCue when present (unless OnCast already emitted its own cue).
	if scrollDef.VfxCue ~= nil and ctx.Tags["VfxCueEmitted"] ~= true then
		local cue = scrollDef.VfxCue
		local cuePos: Vector3 = if cue.Anchor == "Caster"
			then MotionService:GetCFrame(entity).Position
			else (ctx.TargetPosition or MotionService:GetCFrame(entity).Position)
		if cue.Offset ~= nil then
			cuePos += cue.Offset
		end
		abilityCtx:EmitCue(cue.CueType, {
			Position = cuePos,
			Radius = cue.Radius,
			Duration = cue.Duration,
			Width = cue.Width,
			Color = cue.Color,
			Element = cue.Element or scrollDef.Element,
			Ring = cue.Ring,
			RingRadius = cue.RingRadius,
			RingColor = cue.RingColor,
			RingElement = cue.RingElement,
			ScrollId = scrollId,
			VfxKey = ctx.Presentation.VfxKey,
			SfxKey = cue.SfxKey,
		})
		ctx.Tags["VfxCueEmitted"] = true
	end

	-- Phase 2: OnScrollCast notification
	entity.Bus.OnScrollCast:Emit(ctx)

	PresentationBus:Emit("ScrollCast", {
		EntityId = entity.Id,
		ScrollId = scrollId,
		SlotIndex = slot,
		Tier = tier,
		ManaCost = manaCost,
		Cooldown = effectiveCooldown,
		TargetPosition = ctx.TargetPosition,
		AnimKey = ctx.Presentation.AnimKey,
		VfxKey = ctx.Presentation.VfxKey,
		SfxKey = ctx.Presentation.SfxKey,
	})

	if entity.CombatState == "Casting" then
		entity.CombatState = "Idle"
	end

	return true, nil, ctx
end

function ScrollService:ClearEntity(entity: CombatTypes.Entity): ()
	for key in pairs(entity.Cooldowns) do
		if string.sub(key, 1, #SCROLL_COOLDOWN_PREFIX) == SCROLL_COOLDOWN_PREFIX then
			entity.Cooldowns[key] = nil
		end
	end
	table.clear(entity.Equipped.ScrollIds)
	table.clear(entity.Equipped.ScrollTiers)
	entity.Stats:RemoveBySource(SCROLL_BURN_SOURCE)
	EntityManager:SyncDerivedStats(entity)
end

function ScrollService:Reset(): ()
	_burnModSeq = 0
	_clockOverride = nil
end

return ScrollService
