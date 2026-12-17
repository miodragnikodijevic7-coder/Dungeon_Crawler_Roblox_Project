--!strict

-- Deterministic seeded branching DAG map generator for an Act.
-- Structure:
--   - Depth 0: Entry StartNode leading into all Depth 1 encounter choices.
--   - CampfiresBeforeBoss (5) segments, each with EncountersPerCampfire (4) branching layers (2-3 nodes)
--     converging onto 1 Campfire node.
--   - Final Depth: Single Boss node after the final Campfire.
-- Guardrails:
--   - Deterministic via Random.new(seed) only.
--   - ZERO back-to-back Puzzle->Puzzle or Elite->Elite directed edges.
--   - Standard Rune pacing (OffersRune = true) every RuneInterval.Min..Max (4-5) encounters on every path,
--     while permitting Rune-hinted Event/Elite paths via RewardHint.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EnemyPoolRoller = require(script.Parent.EnemyPoolRoller)

local DEFAULT_PLACE_WEIGHTS: { [string]: number } = table.freeze({
	Combat = 48,
	Elite = 18,
	Event = 20,
	Puzzle = 14,
})

local PLACE_TYPE_ORDER: { RunTypes.PlaceType } = table.freeze({
	"Combat" :: RunTypes.PlaceType,
	"Elite" :: RunTypes.PlaceType,
	"Event" :: RunTypes.PlaceType,
	"Puzzle" :: RunTypes.PlaceType,
})

local PLACE_SHORT_LABELS: { [string]: string } = table.freeze({
	Combat = "CMB",
	Elite = "ELT",
	Event = "EVT",
	Puzzle = "PZL",
	Campfire = "CMP",
	Boss = "BSS",
})

local ELITE_BONUS_RUNE_HINT_CHANCE = 0.50

local function makeNodeId(actIndex: number, depth: number, lane: number): string
	return string.format("A%d_D%d_L%d", actIndex, depth, lane)
end

local function buildStringSet(list: { string }?): { [string]: boolean }
	local set: { [string]: boolean } = {}
	if list ~= nil then
		for _, id in ipairs(list) do
			set[id] = true
		end
	end
	return set
end

local function isEventRuneShrine(eventDef: ContentTypes.EventDef): boolean
	if eventDef.Tags ~= nil then
		for _, tag in ipairs(eventDef.Tags) do
			if tag == "RuneShrine" then
				return true
			end
		end
	end
	for _, choice in ipairs(eventDef.Choices) do
		if choice.GrantRune == true and choice.TriggerAmbushThreatBudget == nil then
			return true
		end
	end
	return false
end

local function collectEligibleEvents(
	actDef: ContentTypes.ActDef,
	contentPool: RunTypes.RunContentPool
): { ContentTypes.EventDef }
	local actSet = buildStringSet(actDef.EventPoolIds)
	local hasActPool = #actDef.EventPoolIds > 0
	local results: { ContentTypes.EventDef } = {}
	local fallback: { ContentTypes.EventDef } = {}
	local seen: { [string]: boolean } = {}

	for _, eventId in ipairs(contentPool.AllowedEventIds) do
		if not seen[eventId] then
			seen[eventId] = true
			if ContentRegistry:GetCategory(eventId) == "Events" then
				local rawDef = ContentRegistry:GetById(eventId)
				if rawDef ~= nil then
					local def = (rawDef :: unknown) :: ContentTypes.EventDef
					table.insert(fallback, def)
					if def.PackId ~= actDef.PackId or not hasActPool or actSet[def.Id] == true then
						table.insert(results, def)
					end
				end
			end
		end
	end

	if #results == 0 then
		results = fallback
	end

	table.sort(results, function(a: ContentTypes.EventDef, b: ContentTypes.EventDef): boolean
		return a.Id < b.Id
	end)
	return results
end

local function collectEligiblePuzzles(
	actDef: ContentTypes.ActDef,
	contentPool: RunTypes.RunContentPool
): { ContentTypes.PuzzleDef }
	local actSet = buildStringSet(actDef.PuzzlePoolIds)
	local hasActPool = #actDef.PuzzlePoolIds > 0
	local results: { ContentTypes.PuzzleDef } = {}
	local fallback: { ContentTypes.PuzzleDef } = {}
	local seen: { [string]: boolean } = {}

	for _, puzzleId in ipairs(contentPool.AllowedPuzzleIds) do
		if not seen[puzzleId] then
			seen[puzzleId] = true
			if ContentRegistry:GetCategory(puzzleId) == "Puzzles" then
				local rawDef = ContentRegistry:GetById(puzzleId)
				if rawDef ~= nil then
					local def = (rawDef :: unknown) :: ContentTypes.PuzzleDef
					table.insert(fallback, def)
					if def.PackId ~= actDef.PackId or not hasActPool or actSet[def.Id] == true then
						table.insert(results, def)
					end
				end
			end
		end
	end

	if #results == 0 then
		results = fallback
	end

	table.sort(results, function(a: ContentTypes.PuzzleDef, b: ContentTypes.PuzzleDef): boolean
		return a.Id < b.Id
	end)
	return results
end

local function addEdge(
	fromNode: RunTypes.MapNode,
	toNode: RunTypes.MapNode,
	parentsByNodeId: { [string]: { string } }
): ()
	for _, existingId in ipairs(fromNode.NextNodeIds) do
		if existingId == toNode.NodeId then
			return
		end
	end
	table.insert(fromNode.NextNodeIds, toNode.NodeId)

	local parents = parentsByNodeId[toNode.NodeId]
	if parents == nil then
		parents = {}
		parentsByNodeId[toNode.NodeId] = parents
	end
	table.insert(parents, fromNode.NodeId)
end

local function connectEncounterLayers(
	prevLayer: { RunTypes.MapNode },
	nextLayer: { RunTypes.MapNode },
	parentsByNodeId: { [string]: { string } },
	rng: Random
): ()
	local k1 = #prevLayer
	local k2 = #nextLayer

	if k1 == k2 then
		for i = 1, k1 do
			addEdge(prevLayer[i], nextLayer[i], parentsByNodeId)
		end

		if k1 == 2 then
			local branchRoll = rng:NextInteger(1, 4)
			if branchRoll == 1 or branchRoll == 3 then
				addEdge(prevLayer[1], nextLayer[2], parentsByNodeId)
			elseif branchRoll == 2 then
				addEdge(prevLayer[2], nextLayer[1], parentsByNodeId)
			end
		elseif k1 == 3 then
			if rng:NextNumber() < 0.55 then
				addEdge(prevLayer[2], nextLayer[1], parentsByNodeId)
			end
			if rng:NextNumber() < 0.55 then
				addEdge(prevLayer[2], nextLayer[3], parentsByNodeId)
			end
			if rng:NextNumber() < 0.45 then
				addEdge(prevLayer[1], nextLayer[2], parentsByNodeId)
			end
			if rng:NextNumber() < 0.45 then
				addEdge(prevLayer[3], nextLayer[2], parentsByNodeId)
			end
		end
	elseif k1 == 2 and k2 == 3 then
		addEdge(prevLayer[1], nextLayer[1], parentsByNodeId)
		addEdge(prevLayer[2], nextLayer[3], parentsByNodeId)

		local midRoll = rng:NextInteger(1, 3)
		if midRoll == 1 then
			addEdge(prevLayer[1], nextLayer[2], parentsByNodeId)
		elseif midRoll == 2 then
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		else
			addEdge(prevLayer[1], nextLayer[2], parentsByNodeId)
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		end

		if midRoll == 1 and rng:NextNumber() < 0.50 then
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		elseif midRoll == 2 and rng:NextNumber() < 0.50 then
			addEdge(prevLayer[1], nextLayer[2], parentsByNodeId)
		end
	elseif k1 == 3 and k2 == 2 then
		addEdge(prevLayer[1], nextLayer[1], parentsByNodeId)
		addEdge(prevLayer[3], nextLayer[2], parentsByNodeId)

		local midRoll = rng:NextInteger(1, 3)
		if midRoll == 1 then
			addEdge(prevLayer[2], nextLayer[1], parentsByNodeId)
		elseif midRoll == 2 then
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		else
			addEdge(prevLayer[2], nextLayer[1], parentsByNodeId)
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		end

		if midRoll ~= 3 and rng:NextNumber() < 0.45 then
			addEdge(prevLayer[2], nextLayer[1], parentsByNodeId)
			addEdge(prevLayer[2], nextLayer[2], parentsByNodeId)
		end
	else
		-- Generic fallback for any non-standard layer widths.
		for u = 1, k1 do
			local targetLane = math.clamp(math.floor(((u - 1) * k2) / k1) + 1, 1, k2)
			addEdge(prevLayer[u], nextLayer[targetLane], parentsByNodeId)
		end
		for v = 1, k2 do
			local parents = parentsByNodeId[nextLayer[v].NodeId]
			if parents == nil or #parents == 0 then
				local sourceLane = math.clamp(math.floor(((v - 1) * k1) / k2) + 1, 1, k1)
				addEdge(prevLayer[sourceLane], nextLayer[v], parentsByNodeId)
			end
		end
	end

	-- Sort outgoing edges deterministically by destination lane.
	local laneById: { [string]: number } = {}
	for _, target in ipairs(nextLayer) do
		laneById[target.NodeId] = target.Lane
	end
	for _, source in ipairs(prevLayer) do
		table.sort(source.NextNodeIds, function(a: string, b: string): boolean
			local laneA = laneById[a] or 0
			local laneB = laneById[b] or 0
			if laneA ~= laneB then
				return laneA < laneB
			end
			return a < b
		end)
	end
end

local function pickWeightedPlaceType(
	allowed: { RunTypes.PlaceType },
	weights: { [string]: number },
	rng: Random
): RunTypes.PlaceType
	local totalWeight = 0
	for _, placeType in ipairs(allowed) do
		local w = weights[placeType]
		if w ~= nil and w > 0 then
			totalWeight += w
		end
	end

	if totalWeight <= 0 then
		return "Combat"
	end

	local roll = rng:NextNumber() * totalWeight
	local cumulative = 0
	for _, placeType in ipairs(allowed) do
		local w = weights[placeType]
		if w ~= nil and w > 0 then
			cumulative += w
			if roll <= cumulative then
				return placeType
			end
		end
	end

	return allowed[#allowed]
end

local function pickDistinctFromList<T>(
	list: { T },
	usedIds: { [string]: boolean },
	getId: (item: T) -> string,
	rng: Random
): T
	local unused: { T } = {}
	for _, item in ipairs(list) do
		if not usedIds[getId(item)] then
			table.insert(unused, item)
		end
	end

	local pool = if #unused > 0 then unused else list
	local picked = pool[rng:NextInteger(1, #pool)]
	usedIds[getId(picked)] = true
	return picked
end

local MapGenerator = {}

function MapGenerator:Generate(
	actDef: ContentTypes.ActDef,
	contentPool: RunTypes.RunContentPool,
	seed: number,
	actIndexOverride: number?
): RunTypes.ActMap
	local actIndex = if actIndexOverride ~= nil then actIndexOverride else actDef.ActOrder
	local rng = Random.new(seed)

	local encountersPerCampfire = CombatConstants.ActPacing.EncountersPerCampfire
	local campfiresBeforeBoss = CombatConstants.ActPacing.CampfiresBeforeBoss
	local runeIntervalMin = CombatConstants.ActPacing.RuneInterval.Min
	local runeIntervalMax = CombatConstants.ActPacing.RuneInterval.Max

	local totalEncounters = campfiresBeforeBoss * encountersPerCampfire
	local segmentSpan = encountersPerCampfire + 1
	local bossDepth = campfiresBeforeBoss * segmentSpan + 1

	local weights = if actDef.PlaceWeights ~= nil then actDef.PlaceWeights else DEFAULT_PLACE_WEIGHTS
	local eligibleEvents = collectEligibleEvents(actDef, contentPool)
	local eligiblePuzzles = collectEligiblePuzzles(actDef, contentPool)

	local nodes: { [string]: RunTypes.MapNode } = {}
	local layersByDepth: { [number]: { RunTypes.MapNode } } = {}
	local parentsByNodeId: { [string]: { string } } = {}

	-- Depth 0: Start entry node cleanly branching into Depth 1 encounter choices.
	local startNodeId = makeNodeId(actIndex, 0, 1)
	local startNode: RunTypes.MapNode = {
		NodeId = startNodeId,
		ActIndex = actIndex,
		Depth = 0,
		Lane = 1,
		PlaceType = "Event",
		NextNodeIds = {},
		EncounterId = nil,
		RewardHint = "Start",
		RolledSquad = nil,
		OffersRune = false,
		Visited = true,
		Cleared = true,
	}
	nodes[startNodeId] = startNode
	layersByDepth[0] = { startNode }

	-- Phase 1: Create all layers (5 segments of 4 encounter layers + 1 Campfire, then Boss).
	local encounterIndexByDepth: { [number]: number } = {}
	local runningEncounterIndex = 0

	for segment = 1, campfiresBeforeBoss do
		local segmentBaseDepth = (segment - 1) * segmentSpan

		for offset = 1, encountersPerCampfire do
			local depth = segmentBaseDepth + offset
			runningEncounterIndex += 1
			encounterIndexByDepth[depth] = runningEncounterIndex

			local laneCount = rng:NextInteger(2, 3)
			local layer: { RunTypes.MapNode } = {}

			for lane = 1, laneCount do
				local nodeId = makeNodeId(actIndex, depth, lane)
				local node: RunTypes.MapNode = {
					NodeId = nodeId,
					ActIndex = actIndex,
					Depth = depth,
					Lane = lane,
					PlaceType = "Combat",
					NextNodeIds = {},
					EncounterId = nil,
					RewardHint = nil,
					RolledSquad = nil,
					OffersRune = false,
					Visited = false,
					Cleared = false,
				}
				nodes[nodeId] = node
				table.insert(layer, node)
			end

			layersByDepth[depth] = layer
		end

		local campfireDepth = segment * segmentSpan
		local campfireId = makeNodeId(actIndex, campfireDepth, 1)
		local campfireNode: RunTypes.MapNode = {
			NodeId = campfireId,
			ActIndex = actIndex,
			Depth = campfireDepth,
			Lane = 1,
			PlaceType = "Campfire",
			NextNodeIds = {},
			EncounterId = nil,
			RewardHint = "Campfire",
			RolledSquad = nil,
			OffersRune = false,
			Visited = false,
			Cleared = false,
		}
		nodes[campfireId] = campfireNode
		layersByDepth[campfireDepth] = { campfireNode }
	end

	local bossNodeId = makeNodeId(actIndex, bossDepth, 1)
	local bossNode: RunTypes.MapNode = {
		NodeId = bossNodeId,
		ActIndex = actIndex,
		Depth = bossDepth,
		Lane = 1,
		PlaceType = "Boss",
		NextNodeIds = {},
		EncounterId = actDef.BossMonsterId,
		RewardHint = "Boss",
		RolledSquad = EnemyPoolRoller:RollBossSquad(actDef, contentPool),
		OffersRune = false,
		Visited = false,
		Cleared = false,
	}
	nodes[bossNodeId] = bossNode
	layersByDepth[bossDepth] = { bossNode }

	-- Phase 2: Wire all directed DAG edges across consecutive depths.
	for depth = 0, bossDepth - 1 do
		local currentLayer = layersByDepth[depth]
		local nextLayer = layersByDepth[depth + 1]
		if currentLayer ~= nil and nextLayer ~= nil then
			if #currentLayer == 1 then
				-- Entry node or Campfire fans out cleanly to every choice in the next layer.
				local singleSource = currentLayer[1]
				for _, target in ipairs(nextLayer) do
					addEdge(singleSource, target, parentsByNodeId)
				end
			elseif #nextLayer == 1 then
				-- Pre-Campfire or pre-Boss layer converges cleanly onto the single target node.
				local singleTarget = nextLayer[1]
				for _, source in ipairs(currentLayer) do
					addEdge(source, singleTarget, parentsByNodeId)
				end
			else
				connectEncounterLayers(currentLayer, nextLayer, parentsByNodeId, rng)
			end
		end
	end

	-- Phase 3: Select deterministic standard Rune encounter indices paced every RuneInterval.Min..Max encounters.
	local standardRuneEncounterIndices: { [number]: boolean } = {}
	local runeCursor = rng:NextInteger(runeIntervalMin, runeIntervalMax)
	while runeCursor <= totalEncounters do
		standardRuneEncounterIndices[runeCursor] = true
		runeCursor += rng:NextInteger(runeIntervalMin, runeIntervalMax)
	end

	-- Phase 4: Assign PlaceTypes, EncounterIds, RolledSquads, OffersRune, and RewardHints enforcing guardrails.
	for depth = 1, bossDepth - 1 do
		local encounterIndex = encounterIndexByDepth[depth]
		local layer = layersByDepth[depth]
		if encounterIndex ~= nil and layer ~= nil then
			local offersStandardRune = standardRuneEncounterIndices[encounterIndex] == true
			local usedEventIdsInLayer: { [string]: boolean } = {}
			local usedPuzzleIdsInLayer: { [string]: boolean } = {}

			for _, node in ipairs(layer) do
				local hasPuzzleParent = false
				local hasEliteParent = false
				local parents = parentsByNodeId[node.NodeId]
				if parents ~= nil then
					for _, parentId in ipairs(parents) do
						local parentNode = nodes[parentId]
						if parentNode ~= nil then
							if parentNode.PlaceType == "Puzzle" then
								hasPuzzleParent = true
							elseif parentNode.PlaceType == "Elite" then
								hasEliteParent = true
							end
						end
					end
				end

				local allowed: { RunTypes.PlaceType } = {}
				for _, placeType in ipairs(PLACE_TYPE_ORDER) do
					if placeType == "Combat" then
						table.insert(allowed, placeType)
					elseif placeType == "Elite" then
						if not hasEliteParent then
							table.insert(allowed, placeType)
						end
					elseif placeType == "Event" then
						if #eligibleEvents > 0 then
							table.insert(allowed, placeType)
						end
					elseif placeType == "Puzzle" then
						if not hasPuzzleParent and #eligiblePuzzles > 0 then
							table.insert(allowed, placeType)
						end
					end
				end

				local chosenType = pickWeightedPlaceType(allowed, weights, rng)
				node.PlaceType = chosenType
				node.OffersRune = offersStandardRune

				if chosenType == "Combat" then
					node.RolledSquad = EnemyPoolRoller:RollSquad({
						ActDef = actDef,
						ContentPool = contentPool,
						Depth = depth,
						PlaceType = "Combat",
						Rng = rng,
					})
					node.RewardHint = if offersStandardRune then "Rune" else "Shards"
				elseif chosenType == "Elite" then
					node.RolledSquad = EnemyPoolRoller:RollSquad({
						ActDef = actDef,
						ContentPool = contentPool,
						Depth = depth,
						PlaceType = "Elite",
						Rng = rng,
					})
					local hintEliteRune = offersStandardRune or (rng:NextNumber() < ELITE_BONUS_RUNE_HINT_CHANCE)
					node.RewardHint = if hintEliteRune then "EliteRune" else "Elite"
				elseif chosenType == "Event" then
					local pickedEvent = pickDistinctFromList(
						eligibleEvents,
						usedEventIdsInLayer,
						function(item: ContentTypes.EventDef): string
							return item.Id
						end,
						rng
					)
					node.EncounterId = pickedEvent.Id
					if isEventRuneShrine(pickedEvent) then
						node.RewardHint = "RuneShrine"
					elseif offersStandardRune then
						node.RewardHint = "Rune"
					else
						node.RewardHint = "Event"
					end
				elseif chosenType == "Puzzle" then
					local pickedPuzzle = pickDistinctFromList(
						eligiblePuzzles,
						usedPuzzleIdsInLayer,
						function(item: ContentTypes.PuzzleDef): string
							return item.Id
						end,
						rng
					)
					node.EncounterId = pickedPuzzle.Id
					if offersStandardRune then
						node.RewardHint = "Rune"
					elseif pickedPuzzle.SuccessGrantsRune == true then
						node.RewardHint = "PuzzleRune"
					else
						node.RewardHint = "Shards"
					end
				end
			end
		end
	end

	local actMap: RunTypes.ActMap = {
		ActId = actDef.Id,
		ActIndex = actIndex,
		Seed = seed,
		StartNodeId = startNodeId,
		BossNodeId = bossNodeId,
		CurrentNodeId = startNodeId,
		Nodes = nodes,
	}

	return actMap
end

function MapGenerator:GenerateFromActId(
	actId: string,
	contentPool: RunTypes.RunContentPool,
	seed: number,
	actIndexOverride: number?
): RunTypes.ActMap
	assert(ContentRegistry:GetCategory(actId) == "Acts", string.format("Unknown ActId '%s'", actId))
	local rawDef = ContentRegistry:GetById(actId)
	assert(rawDef ~= nil, string.format("Act definition '%s' not found in ContentRegistry", actId))
	local actDef = (rawDef :: unknown) :: ContentTypes.ActDef
	return MapGenerator:Generate(actDef, contentPool, seed, actIndexOverride)
end

function MapGenerator:GetSortedDepthLayers(actMap: RunTypes.ActMap): { { RunTypes.MapNode } }
	local byDepth: { [number]: { RunTypes.MapNode } } = {}
	local depths: { number } = {}

	for _, node in pairs(actMap.Nodes) do
		local bucket = byDepth[node.Depth]
		if bucket == nil then
			bucket = {}
			byDepth[node.Depth] = bucket
			table.insert(depths, node.Depth)
		end
		table.insert(bucket, node)
	end

	table.sort(depths)

	local orderedLayers: { { RunTypes.MapNode } } = {}
	for _, depth in ipairs(depths) do
		local bucket = byDepth[depth]
		if bucket ~= nil then
			table.sort(bucket, function(a: RunTypes.MapNode, b: RunTypes.MapNode): boolean
				if a.Lane ~= b.Lane then
					return a.Lane < b.Lane
				end
				return a.NodeId < b.NodeId
			end)
			table.insert(orderedLayers, bucket)
		end
	end

	return orderedLayers
end

function MapGenerator:ValidateMap(actMap: RunTypes.ActMap): (boolean, string?)
	local startNode = actMap.Nodes[actMap.StartNodeId]
	if startNode == nil then
		return false, "StartNodeId missing from Nodes"
	end

	local bossNode = actMap.Nodes[actMap.BossNodeId]
	if bossNode == nil then
		return false, "BossNodeId missing from Nodes"
	end
	if bossNode.PlaceType ~= "Boss" then
		return false, "BossNode must have PlaceType == 'Boss'"
	end
	if #bossNode.NextNodeIds ~= 0 then
		return false, "BossNode must have zero outgoing edges"
	end

	-- Reachability BFS from StartNodeId + edge guardrail checks.
	local reachable: { [string]: boolean } = { [actMap.StartNodeId] = true }
	local queue: { string } = { actMap.StartNodeId }
	local head = 1

	while head <= #queue do
		local currentId = queue[head]
		head += 1
		local currentNode = actMap.Nodes[currentId]
		if currentNode == nil then
			return false, string.format("Missing node '%s'", currentId)
		end

		if currentId ~= actMap.BossNodeId and #currentNode.NextNodeIds == 0 then
			return false, string.format("Dead-end node '%s' does not lead to Boss", currentId)
		end

		for _, nextId in ipairs(currentNode.NextNodeIds) do
			local nextNode = actMap.Nodes[nextId]
			if nextNode == nil then
				return false, string.format("Broken edge '%s' -> '%s'", currentId, nextId)
			end
			if nextNode.Depth <= currentNode.Depth then
				return false, string.format("Non-forward edge '%s' (D%d) -> '%s' (D%d)", currentId, currentNode.Depth, nextId, nextNode.Depth)
			end
			if currentNode.PlaceType == "Puzzle" and nextNode.PlaceType == "Puzzle" then
				return false, string.format("Forbidden Puzzle->Puzzle edge: '%s' -> '%s'", currentId, nextId)
			end
			if currentNode.PlaceType == "Elite" and nextNode.PlaceType == "Elite" then
				return false, string.format("Forbidden Elite->Elite edge: '%s' -> '%s'", currentId, nextId)
			end
			if not reachable[nextId] then
				reachable[nextId] = true
				table.insert(queue, nextId)
			end
		end
	end

	local totalNodeCount = 0
	local campfireCount = 0
	for nodeId, node in pairs(actMap.Nodes) do
		totalNodeCount += 1
		if not reachable[nodeId] then
			return false, string.format("Unreachable node '%s' from StartNodeId", nodeId)
		end
		if node.PlaceType == "Campfire" then
			campfireCount += 1
		end
	end

	if not reachable[actMap.BossNodeId] then
		return false, "BossNodeId is not reachable from StartNodeId"
	end

	if campfireCount ~= CombatConstants.ActPacing.CampfiresBeforeBoss then
		return false,
			string.format(
				"Expected %d Campfires, found %d",
				CombatConstants.ActPacing.CampfiresBeforeBoss,
				campfireCount
			)
	end

	if totalNodeCount == 0 then
		return false, "ActMap has zero nodes"
	end

	-- Dynamic programming in topological (depth) order to verify ALL paths satisfy Campfire & Rune pacing.
	local layers = MapGenerator:GetSortedDepthLayers(actMap)
	local expectedEncountersPerCampfire = CombatConstants.ActPacing.EncountersPerCampfire
	local expectedCampfires = CombatConstants.ActPacing.CampfiresBeforeBoss
	local runeMin = CombatConstants.ActPacing.RuneInterval.Min
	local runeMax = CombatConstants.ActPacing.RuneInterval.Max

	-- Track exact sets of (encountersSinceCampfire, campfiresSeen, encountersSinceRune) states at each node.
	type PathMetricState = {
		EncountersSinceCampfire: number,
		CampfiresSeen: number,
		EncountersSinceRune: number,
		StandardRunesSeen: number,
	}

	local statesByNode: { [string]: { [string]: PathMetricState } } = {}
	statesByNode[actMap.StartNodeId] = {
		["0:0:0:0"] = {
			EncountersSinceCampfire = 0,
			CampfiresSeen = 0,
			EncountersSinceRune = 0,
			StandardRunesSeen = 0,
		},
	}

	for _, layer in ipairs(layers) do
		if #layer > 0 then
			local firstNode = layer[1]
			if firstNode.Depth > 0 and firstNode.PlaceType ~= "Campfire" and firstNode.PlaceType ~= "Boss" then
				if #layer < 2 or #layer > 3 then
					return false,
						string.format("Encounter depth %d must have 2-3 nodes, found %d", firstNode.Depth, #layer)
				end
			end
		end

		for _, node in ipairs(layer) do
			local nodeStates = statesByNode[node.NodeId]
			if nodeStates ~= nil then
				for _, nextId in ipairs(node.NextNodeIds) do
					local nextNode = actMap.Nodes[nextId]
					if nextNode == nil then
						return false, string.format("Broken edge '%s' -> '%s'", node.NodeId, nextId)
					end
					local nextBucket = statesByNode[nextId]
					if nextBucket == nil then
						nextBucket = {}
						statesByNode[nextId] = nextBucket
					end

					for _, state in pairs(nodeStates) do
						local nextEncSinceCamp = state.EncountersSinceCampfire
						local nextCampfires = state.CampfiresSeen
						local nextEncSinceRune = state.EncountersSinceRune
						local nextRunes = state.StandardRunesSeen

						if nextNode.PlaceType == "Campfire" then
							if nextEncSinceCamp ~= expectedEncountersPerCampfire then
								return false,
									string.format(
										"Campfire '%s' reached after %d encounters (expected %d)",
										nextId,
										nextEncSinceCamp,
										expectedEncountersPerCampfire
									)
							end
							nextEncSinceCamp = 0
							nextCampfires += 1
						elseif nextNode.PlaceType == "Boss" then
							if nextCampfires ~= expectedCampfires then
								return false,
									string.format(
										"Boss '%s' reached after %d Campfires (expected %d)",
										nextId,
										nextCampfires,
										expectedCampfires
									)
							end
							if nextEncSinceCamp ~= 0 then
								return false,
									string.format(
										"Boss '%s' reached with %d encounters since final Campfire (expected 0)",
										nextId,
										nextEncSinceCamp
									)
							end
							if nextEncSinceRune > runeMax then
								return false,
									string.format(
										"Trailing gap of %d encounters after last Rune exceeds max %d",
										nextEncSinceRune,
										runeMax
									)
							end
						else
							nextEncSinceCamp += 1
							nextEncSinceRune += 1
							if nextNode.OffersRune then
								if nextEncSinceRune < runeMin or nextEncSinceRune > runeMax then
									return false,
										string.format(
											"Standard Rune at '%s' offered after %d encounters (expected %d..%d)",
											nextId,
											nextEncSinceRune,
											runeMin,
											runeMax
										)
								end
								nextEncSinceRune = 0
								nextRunes += 1
							elseif nextEncSinceRune > runeMax then
								return false,
									string.format(
										"Encounter '%s' exceeded max Rune interval %d (gap=%d)",
										nextId,
										runeMax,
										nextEncSinceRune
									)
							end
						end

						local key = string.format(
							"%d:%d:%d:%d",
							nextEncSinceCamp,
							nextCampfires,
							nextEncSinceRune,
							nextRunes
						)
						if nextBucket[key] == nil then
							nextBucket[key] = {
								EncountersSinceCampfire = nextEncSinceCamp,
								CampfiresSeen = nextCampfires,
								EncountersSinceRune = nextEncSinceRune,
								StandardRunesSeen = nextRunes,
							}
						end
					end
				end
			end
		end
	end

	return true, nil
end

function MapGenerator:FormatAsciiMap(actMap: RunTypes.ActMap): string
	local lines: { string } = {}
	table.insert(
		lines,
		string.format("=== Act Map: %s (Act %d | Seed: %d) ===", actMap.ActId, actMap.ActIndex, actMap.Seed)
	)
	table.insert(
		lines,
		"Legend: [CMB]=Combat [ELT]=Elite [EVT]=Event [PZL]=Puzzle [CMP]=Campfire [BSS]=Boss | (*)=OffersRune | {hint}"
	)

	local layers = MapGenerator:GetSortedDepthLayers(actMap)
	for _, layer in ipairs(layers) do
		if #layer > 0 then
			local depth = layer[1].Depth
			local nodeParts: { string } = {}

			for _, node in ipairs(layer) do
				local shortCode = PLACE_SHORT_LABELS[node.PlaceType] or node.PlaceType
				local runeFlag = if node.OffersRune then "(*)" else ""
				local hintPart = if node.RewardHint ~= nil and node.RewardHint ~= ""
					then string.format("{%s}", node.RewardHint)
					else ""
				local encounterPart = if node.EncounterId ~= nil and node.EncounterId ~= ""
					then string.format("<%s>", node.EncounterId)
					elseif node.RolledSquad ~= nil and #node.RolledSquad > 0
					then string.format("<x%d>", #node.RolledSquad)
					else ""
				local edgesPart = if #node.NextNodeIds > 0
					then " -> " .. table.concat(node.NextNodeIds, ",")
					else ""

				table.insert(
					nodeParts,
					string.format("[%s:%s]%s%s%s%s", shortCode, node.NodeId, runeFlag, hintPart, encounterPart, edgesPart)
				)
			end

			table.insert(lines, string.format("D%02d: %s", depth, table.concat(nodeParts, " | ")))
		end
	end

	return table.concat(lines, "\n")
end

function MapGenerator:PrintMap(actMap: RunTypes.ActMap): string
	local formatted = MapGenerator:FormatAsciiMap(actMap)
	print(formatted)
	return formatted
end

return MapGenerator
