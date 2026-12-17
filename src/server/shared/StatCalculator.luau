--!strict

-- Deterministic stat calculation: (Base + Flat) * Mult + Override layer with timed modifier support.
-- Mult modifiers multiply together starting from 1.0 (e.g. 1.25 = +25%, 0.8 = -20%).
-- Override modifiers bypass (Base + Flat) * Mult; highest Priority wins (most recent wins ties).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

export type StatModLayer = CombatTypes.StatModLayer
export type StatModifier = CombatTypes.StatModifier
export type StatContainer = CombatTypes.StatContainer

type InternalModifier = {
	Id: string,
	Stat: string,
	Layer: StatModLayer,
	Value: number,
	Priority: number,
	ExpiresAt: number?,
	Source: string?,
	Order: number,
}

local StatCalculator = {}

function StatCalculator.ComputeValue(base: number, modifiers: { StatModifier }, now: number?): number
	local currentTime = if now ~= nil then now else os.clock()
	local flatSum = 0
	local multProduct = 1.0

	local hasOverride = false
	local overrideValue = 0
	local overridePriority = -math.huge
	local overrideOrder = -1

	for index, mod in ipairs(modifiers) do
		if mod.ExpiresAt == nil or currentTime < mod.ExpiresAt then
			if mod.Layer == "Override" then
				local prio = if mod.Priority ~= nil then mod.Priority else 0
				if (not hasOverride) or prio > overridePriority or (prio == overridePriority and index > overrideOrder) then
					hasOverride = true
					overrideValue = mod.Value
					overridePriority = prio
					overrideOrder = index
				end
			elseif mod.Layer == "Flat" then
				flatSum += mod.Value
			elseif mod.Layer == "Mult" then
				multProduct *= mod.Value
			end
		end
	end

	if hasOverride then
		return overrideValue
	end

	return (base + flatSum) * multProduct
end

function StatCalculator.new(initialBases: { [string]: number }?): StatContainer
	local bases: { [string]: number } = {}
	if initialBases ~= nil then
		for stat, value in pairs(initialBases) do
			bases[stat] = value
		end
	end

	local modifiersById: { [string]: InternalModifier } = {}
	local nextOrder = 0

	local function pruneExpiredAt(currentTime: number): number
		local removed = 0
		for id, mod in pairs(modifiersById) do
			if mod.ExpiresAt ~= nil and currentTime >= mod.ExpiresAt then
				modifiersById[id] = nil
				removed += 1
			end
		end
		return removed
	end

	local function computeStat(stat: string, currentTime: number): number
		pruneExpiredAt(currentTime)

		local flatSum = 0
		local multProduct = 1.0

		local hasOverride = false
		local overrideValue = 0
		local overridePriority = -math.huge
		local overrideOrder = -1

		for _, mod in pairs(modifiersById) do
			if mod.Stat == stat then
				if mod.Layer == "Override" then
					if
						(not hasOverride)
						or mod.Priority > overridePriority
						or (mod.Priority == overridePriority and mod.Order > overrideOrder)
					then
						hasOverride = true
						overrideValue = mod.Value
						overridePriority = mod.Priority
						overrideOrder = mod.Order
					end
				elseif mod.Layer == "Flat" then
					flatSum += mod.Value
				elseif mod.Layer == "Mult" then
					multProduct *= mod.Value
				end
			end
		end

		if hasOverride then
			return overrideValue
		end

		local base = bases[stat] or 0
		return (base + flatSum) * multProduct
	end

	local container: StatContainer = {
		SetBase = function(_self: StatContainer, stat: string, value: number): ()
			bases[stat] = value
		end,

		GetBase = function(_self: StatContainer, stat: string): number
			return bases[stat] or 0
		end,

		AddModifier = function(_self: StatContainer, modifier: StatModifier): string
			assert(typeof(modifier.Id) == "string" and modifier.Id ~= "", "StatModifier.Id must be a non-empty string")
			assert(typeof(modifier.Stat) == "string" and modifier.Stat ~= "", "StatModifier.Stat must be a non-empty string")
			assert(
				modifier.Layer == "Flat" or modifier.Layer == "Mult" or modifier.Layer == "Override",
				string.format("Invalid StatModifier.Layer '%s'", tostring(modifier.Layer))
			)
			assert(
				typeof(modifier.Value) == "number" and modifier.Value == modifier.Value,
				"StatModifier.Value must be a non-NaN number"
			)

			nextOrder += 1
			modifiersById[modifier.Id] = {
				Id = modifier.Id,
				Stat = modifier.Stat,
				Layer = modifier.Layer,
				Value = modifier.Value,
				Priority = if modifier.Priority ~= nil then modifier.Priority else 0,
				ExpiresAt = modifier.ExpiresAt,
				Source = modifier.Source,
				Order = nextOrder,
			}
			return modifier.Id
		end,

		RemoveModifier = function(_self: StatContainer, modifierId: string): boolean
			if modifiersById[modifierId] == nil then
				return false
			end
			modifiersById[modifierId] = nil
			return true
		end,

		RemoveBySource = function(_self: StatContainer, source: string): number
			local removed = 0
			for id, mod in pairs(modifiersById) do
				if mod.Source == source then
					modifiersById[id] = nil
					removed += 1
				end
			end
			return removed
		end,

		PruneExpired = function(_self: StatContainer, now: number?): number
			local currentTime = if now ~= nil then now else os.clock()
			return pruneExpiredAt(currentTime)
		end,

		Get = function(_self: StatContainer, stat: string, now: number?): number
			local currentTime = if now ~= nil then now else os.clock()
			return computeStat(stat, currentTime)
		end,

		Snapshot = function(_self: StatContainer, now: number?): { [string]: number }
			local currentTime = if now ~= nil then now else os.clock()
			pruneExpiredAt(currentTime)

			local statNames: { [string]: boolean } = {}
			for stat in pairs(bases) do
				statNames[stat] = true
			end
			for _, mod in pairs(modifiersById) do
				statNames[mod.Stat] = true
			end

			local result: { [string]: number } = {}
			for stat in pairs(statNames) do
				result[stat] = computeStat(stat, currentTime)
			end
			return result
		end,
	}

	return container
end

return StatCalculator
