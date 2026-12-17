--!strict

-- Deterministic seeded enemy squad roller.
-- Draws strictly from RunContentPool.AllowedMonsterIds (honoring PackService DLC mix toggles),
-- scales ThreatBudget by depth, and assigns optional Elemental Elites cleanly.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

export type RollSquadOptions = {
	ActDef: ContentTypes.ActDef?,
	ContentPool: RunTypes.RunContentPool,
	Depth: number,
	PlaceType: RunTypes.PlaceType?,
	Seed: number?,
	Rng: Random?,
	ThreatBudgetOverride: number?,
	ForceEliteElement: boolean?,
	MinMonsters: number?,
	MaxMonsters: number?,
}

local ELEMENTAL_ELITE_TYPES: { RunTypes.ElementalEliteType } = table.freeze({
	"Earth" :: RunTypes.ElementalEliteType,
	"Water" :: RunTypes.ElementalEliteType,
	"Fire" :: RunTypes.ElementalEliteType,
	"Air" :: RunTypes.ElementalEliteType,
	"Aether" :: RunTypes.ElementalEliteType,
})

local DEFAULT_THREAT_BUDGET_BASE = 5
local DEFAULT_THREAT_BUDGET_PER_DEPTH = 1
local ELITE_BUDGET_MULT = 1.35
local DEFAULT_MONSTER_THREAT_COST = 2
local DEFAULT_MIN_MONSTERS = 1
local DEFAULT_MAX_MONSTERS = 6
local SCALED_SECOND_ELITE_MIN_DEPTH = 12
local SCALED_SECOND_ELITE_CHANCE = 0.35

local function buildStringSet(list: { string }?): { [string]: boolean }
	local set: { [string]: boolean } = {}
	if list ~= nil then
		for _, id in ipairs(list) do
			set[id] = true
		end
	end
	return set
end

local function getMonsterCost(def: ContentTypes.MonsterDef): number
	local rawCost = def.ThreatCost
	if rawCost == nil or rawCost < 1 then
		return DEFAULT_MONSTER_THREAT_COST
	end
	return rawCost
end

local function lookupMonsterDef(monsterId: string): ContentTypes.MonsterDef?
	if ContentRegistry:GetCategory(monsterId) ~= "Monsters" then
		return nil
	end
	local rawDef = ContentRegistry:GetById(monsterId)
	if rawDef == nil then
		return nil
	end
	return (rawDef :: unknown) :: ContentTypes.MonsterDef
end

local function sortMonstersById(list: { ContentTypes.MonsterDef }): ()
	table.sort(list, function(a: ContentTypes.MonsterDef, b: ContentTypes.MonsterDef): boolean
		return a.Id < b.Id
	end)
end

local function findCheapestMonster(list: { ContentTypes.MonsterDef }): ContentTypes.MonsterDef
	local cheapest = list[1]
	local cheapestCost = getMonsterCost(cheapest)
	for i = 2, #list do
		local candidate = list[i]
		local cost = getMonsterCost(candidate)
		if cost < cheapestCost or (cost == cheapestCost and candidate.Id < cheapest.Id) then
			cheapest = candidate
			cheapestCost = cost
		end
	end
	return cheapest
end

local function rollEliteElement(rng: Random): RunTypes.ElementalEliteType
	local index = rng:NextInteger(1, #ELEMENTAL_ELITE_TYPES)
	return ELEMENTAL_ELITE_TYPES[index]
end

local EnemyPoolRoller = {}
EnemyPoolRoller.ElementalEliteTypes = ELEMENTAL_ELITE_TYPES

function EnemyPoolRoller:GetThreatBudget(
	actDef: ContentTypes.ActDef?,
	depth: number,
	placeType: RunTypes.PlaceType?
): number
	local base = if actDef ~= nil and actDef.ThreatBudgetBase ~= nil
		then actDef.ThreatBudgetBase
		else DEFAULT_THREAT_BUDGET_BASE
	local perDepth = if actDef ~= nil and actDef.ThreatBudgetPerDepth ~= nil
		then actDef.ThreatBudgetPerDepth
		else DEFAULT_THREAT_BUDGET_PER_DEPTH

	local safeDepth = math.max(0, depth)
	local rawBudget = base + safeDepth * perDepth
	if placeType == "Elite" then
		rawBudget *= ELITE_BUDGET_MULT
	end

	return math.max(1, math.floor(rawBudget + 0.5))
end

function EnemyPoolRoller:GetEligibleMonsters(
	actDef: ContentTypes.ActDef?,
	contentPool: RunTypes.RunContentPool,
	placeType: RunTypes.PlaceType?
): { ContentTypes.MonsterDef }
	local resolvedPlaceType: RunTypes.PlaceType = if placeType ~= nil then placeType else "Combat"
	local actMonsterSet = buildStringSet(if actDef ~= nil then actDef.MonsterPoolIds else nil)
	local actEliteSet = buildStringSet(if actDef ~= nil then actDef.ElitePoolIds else nil)
	local hasActMonsterPool = actDef ~= nil and #actDef.MonsterPoolIds > 0
	local hasActElitePool = actDef ~= nil and #actDef.ElitePoolIds > 0

	local eligible: { ContentTypes.MonsterDef } = {}
	local fallbackNonBoss: { ContentTypes.MonsterDef } = {}
	local seen: { [string]: boolean } = {}

	-- Strictly iterate RunContentPool.AllowedMonsterIds so PackService mix-and-match toggles are never bypassed.
	for _, monsterId in ipairs(contentPool.AllowedMonsterIds) do
		if not seen[monsterId] then
			seen[monsterId] = true
			local def = lookupMonsterDef(monsterId)
			if def ~= nil then
				if resolvedPlaceType == "Boss" then
					if (actDef ~= nil and def.Id == actDef.BossMonsterId) or def.Tier == "Boss" then
						table.insert(eligible, def)
					end
				elseif def.Tier ~= "Boss" then
					table.insert(fallbackNonBoss, def)

					if actDef == nil then
						table.insert(eligible, def)
					else
						-- Same-pack monsters respect the Act's pool lists; cross-pack monsters in AllowedMonsterIds
						-- were explicitly permitted by PackService MixMonsters = true and mix in automatically.
						local isCrossPackMix = def.PackId ~= actDef.PackId
						local inSamePackPool = actMonsterSet[def.Id] == true
							or (resolvedPlaceType == "Elite" and actEliteSet[def.Id] == true)
							or (not hasActMonsterPool and not hasActElitePool)

						if isCrossPackMix or inSamePackPool then
							table.insert(eligible, def)
						end
					end
				end
			end
		end
	end

	if #eligible == 0 and resolvedPlaceType ~= "Boss" then
		eligible = fallbackNonBoss
	end

	sortMonstersById(eligible)
	return eligible
end

function EnemyPoolRoller:RollBossSquad(
	actDef: ContentTypes.ActDef?,
	contentPool: RunTypes.RunContentPool
): { RunTypes.RolledSquadEntry }
	local allowedSet = buildStringSet(contentPool.AllowedMonsterIds)

	if actDef ~= nil and actDef.BossMonsterId ~= "" then
		if allowedSet[actDef.BossMonsterId] == true or lookupMonsterDef(actDef.BossMonsterId) ~= nil then
			return {
				{
					MonsterId = actDef.BossMonsterId,
					EliteElement = nil,
				},
			}
		end
	end

	local bosses = EnemyPoolRoller:GetEligibleMonsters(actDef, contentPool, "Boss")
	if #bosses > 0 then
		return {
			{
				MonsterId = bosses[1].Id,
				EliteElement = nil,
			},
		}
	end

	return {}
end

function EnemyPoolRoller:RollSquad(options: RollSquadOptions): { RunTypes.RolledSquadEntry }
	local placeType: RunTypes.PlaceType = if options.PlaceType ~= nil then options.PlaceType else "Combat"
	if placeType == "Boss" then
		return EnemyPoolRoller:RollBossSquad(options.ActDef, options.ContentPool)
	end

	local rng = if options.Rng ~= nil then options.Rng else Random.new(options.Seed or 1)
	local eligible = EnemyPoolRoller:GetEligibleMonsters(options.ActDef, options.ContentPool, placeType)
	if #eligible == 0 then
		return {}
	end

	local budget = if options.ThreatBudgetOverride ~= nil
		then math.max(1, math.floor(options.ThreatBudgetOverride + 0.5))
		else EnemyPoolRoller:GetThreatBudget(options.ActDef, options.Depth, placeType)

	local minMonsters = math.max(1, options.MinMonsters or DEFAULT_MIN_MONSTERS)
	local maxMonsters = math.max(minMonsters, options.MaxMonsters or DEFAULT_MAX_MONSTERS)
	local shouldAssignElite = placeType == "Elite" or options.ForceEliteElement == true

	local squad: { RunTypes.RolledSquadEntry } = {}
	local remainingBudget = budget

	-- Elite encounters guarantee a primary Elemental Elite champion drawn from Elite candidates.
	if shouldAssignElite then
		local elitePoolSet = buildStringSet(if options.ActDef ~= nil then options.ActDef.ElitePoolIds else nil)
		local eliteCandidates: { ContentTypes.MonsterDef } = {}
		for _, def in ipairs(eligible) do
			local isCrossPackMix = options.ActDef ~= nil and def.PackId ~= options.ActDef.PackId
			if elitePoolSet[def.Id] == true or def.Tier == "Elite" or isCrossPackMix then
				table.insert(eliteCandidates, def)
			end
		end
		if #eliteCandidates == 0 then
			eliteCandidates = eligible
		end

		local affordableElites: { ContentTypes.MonsterDef } = {}
		for _, def in ipairs(eliteCandidates) do
			if getMonsterCost(def) <= remainingBudget then
				table.insert(affordableElites, def)
			end
		end

		local leader: ContentTypes.MonsterDef
		if #affordableElites > 0 then
			leader = affordableElites[rng:NextInteger(1, #affordableElites)]
		else
			leader = findCheapestMonster(eliteCandidates)
		end

		table.insert(squad, {
			MonsterId = leader.Id,
			EliteElement = rollEliteElement(rng),
		})
		remainingBudget -= getMonsterCost(leader)
	end

	-- Fill remaining ThreatBudget with eligible monsters up to MaxMonsters.
	while #squad < maxMonsters do
		local affordable: { ContentTypes.MonsterDef } = {}
		for _, def in ipairs(eligible) do
			if getMonsterCost(def) <= remainingBudget then
				table.insert(affordable, def)
			end
		end

		if #affordable == 0 then
			if #squad < minMonsters then
				local cheapest = findCheapestMonster(eligible)
				table.insert(squad, {
					MonsterId = cheapest.Id,
					EliteElement = nil,
				})
			end
			break
		end

		local picked = affordable[rng:NextInteger(1, #affordable)]
		local entryElement: RunTypes.ElementalEliteType? = nil

		-- Deeper Elite encounters may scale with a second Elemental Elite if budget allows.
		if
			placeType == "Elite"
			and options.Depth >= SCALED_SECOND_ELITE_MIN_DEPTH
			and #squad == 1
			and rng:NextNumber() < SCALED_SECOND_ELITE_CHANCE
		then
			entryElement = rollEliteElement(rng)
		end

		table.insert(squad, {
			MonsterId = picked.Id,
			EliteElement = entryElement,
		})
		remainingBudget -= getMonsterCost(picked)
	end

	return squad
end

function EnemyPoolRoller:RollAmbushSquad(
	actDef: ContentTypes.ActDef?,
	contentPool: RunTypes.RunContentPool,
	threatBudget: number,
	depth: number?,
	rngOrSeed: (Random | number)?
): { RunTypes.RolledSquadEntry }
	local rng: Random? = nil
	local seed: number? = nil
	if typeof(rngOrSeed) == "Random" then
		rng = rngOrSeed :: Random
	elseif typeof(rngOrSeed) == "number" then
		seed = rngOrSeed :: number
	else
		seed = 1
	end

	return EnemyPoolRoller:RollSquad({
		ActDef = actDef,
		ContentPool = contentPool,
		Depth = depth or 1,
		PlaceType = "Combat",
		Seed = seed,
		Rng = rng,
		ThreatBudgetOverride = math.max(1, threatBudget),
	})
end

return EnemyPoolRoller
