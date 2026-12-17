--!strict

-- Track C verification suite (Hard Rule 6: returns function(): () using assert()).
-- Verifies:
--   1. Deterministic seeded Act 1 DAG generation (identical seed -> identical DAG, nodes, edges, squads)
--      + full Act 1 ASCII DAG printout.
--   2. Campfire spacing (every 4 encounters, 5 Campfires before Boss), 2-3 choices per encounter layer,
--      full reachability from StartNodeId, and all paths converging on BossNodeId.
--   3. Guardrails across ALL directed edges: ZERO Puzzle->Puzzle, ZERO Elite->Elite (including extreme-weight stress test).
--   4. Rune pacing (~1 per 4-5 encounters on every path) + Rune-hinted Event/Elite paths.
--   5. DLC monster toggle filtering via PackService:BuildRunContentPool + Elemental Elites + depth-scaled ThreatBudget.
--   6. EventService choice resolution (Rune Shrine reward, HP cost risk/reward, ambush squad rolling).
--   7. PuzzleService multi-step validation (solve after retry, fail on exhausted MaxAttempts with HP penalty).
--   8. EncounterResolver full node lifecycle (adjacency, EnterNode, SubmitNodeAction, CompleteNode, RunBus & PresentationBus).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local CombatConstants = require(ReplicatedStorage.Shared.Config.CombatConstants)
local ContentIds = require(ReplicatedStorage.Shared.Config.ContentIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local ProfileTypes = require(ReplicatedStorage.Shared.Types.ProfileTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local EventBus = require(ServerScriptService.Shared.EventBus)
local PackService = require(ServerScriptService.Shared.PackService)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local EncounterResolver = require(script.Parent.Parent.Systems.EncounterResolver)
local EnemyPoolRoller = require(script.Parent.Parent.Systems.EnemyPoolRoller)
local EventService = require(script.Parent.Parent.Systems.EventService)
local MapGenerator = require(script.Parent.Parent.Systems.MapGenerator)
local PuzzleService = require(script.Parent.Parent.Systems.PuzzleService)

local VALID_ELITE_ELEMENTS: { [string]: boolean } = {
	Earth = true,
	Water = true,
	Fire = true,
	Air = true,
	Aether = true,
}

local function containsString(list: { string }, target: string): boolean
	for _, value in ipairs(list) do
		if value == target then
			return true
		end
	end
	return false
end

local function hasCapturedEvent(eventType: string): boolean
	for _, record in ipairs(PresentationBus:GetCaptured()) do
		if record.EventType == eventType then
			return true
		end
	end
	return false
end

local function assertSquadsEqual(
	a: { RunTypes.RolledSquadEntry }?,
	b: { RunTypes.RolledSquadEntry }?,
	context: string
): ()
	if a == nil and b == nil then
		return
	end
	assert(a ~= nil and b ~= nil, string.format("%s: squad nil mismatch", context))
	assert(#a == #b, string.format("%s: squad length mismatch (%d vs %d)", context, #a, #b))
	for i = 1, #a do
		assert(
			a[i].MonsterId == b[i].MonsterId,
			string.format("%s: squad[%d].MonsterId mismatch (%s vs %s)", context, i, a[i].MonsterId, b[i].MonsterId)
		)
		assert(
			a[i].EliteElement == b[i].EliteElement,
			string.format(
				"%s: squad[%d].EliteElement mismatch (%s vs %s)",
				context,
				i,
				tostring(a[i].EliteElement),
				tostring(b[i].EliteElement)
			)
		)
	end
end

local function assertMapsIdentical(mapA: RunTypes.ActMap, mapB: RunTypes.ActMap): ()
	assert(mapA.ActId == mapB.ActId, "ActId mismatch")
	assert(mapA.ActIndex == mapB.ActIndex, "ActIndex mismatch")
	assert(mapA.Seed == mapB.Seed, "Seed mismatch")
	assert(mapA.StartNodeId == mapB.StartNodeId, "StartNodeId mismatch")
	assert(mapA.BossNodeId == mapB.BossNodeId, "BossNodeId mismatch")

	local countA = 0
	for nodeId, nodeA in pairs(mapA.Nodes) do
		countA += 1
		local nodeB = mapB.Nodes[nodeId]
		assert(nodeB ~= nil, string.format("Missing node '%s' in second map", nodeId))
		assert(nodeA.Depth == nodeB.Depth, string.format("Depth mismatch on %s", nodeId))
		assert(nodeA.Lane == nodeB.Lane, string.format("Lane mismatch on %s", nodeId))
		assert(nodeA.PlaceType == nodeB.PlaceType, string.format("PlaceType mismatch on %s", nodeId))
		assert(nodeA.EncounterId == nodeB.EncounterId, string.format("EncounterId mismatch on %s", nodeId))
		assert(nodeA.RewardHint == nodeB.RewardHint, string.format("RewardHint mismatch on %s", nodeId))
		assert(nodeA.OffersRune == nodeB.OffersRune, string.format("OffersRune mismatch on %s", nodeId))
		assert(#nodeA.NextNodeIds == #nodeB.NextNodeIds, string.format("Edge count mismatch on %s", nodeId))
		for i = 1, #nodeA.NextNodeIds do
			assert(nodeA.NextNodeIds[i] == nodeB.NextNodeIds[i], string.format("Edge[%d] mismatch on %s", i, nodeId))
		end
		assertSquadsEqual(nodeA.RolledSquad, nodeB.RolledSquad, nodeId)
	end

	local countB = 0
	for _ in pairs(mapB.Nodes) do
		countB += 1
	end
	assert(countA == countB, string.format("Total node count mismatch (%d vs %d)", countA, countB))
end

local function getAct1Def(): ContentTypes.ActDef
	local rawDef = ContentRegistry:GetById(ContentIds.Acts.Act1_Forest)
	assert(rawDef ~= nil, "Act1_Forest must be registered in ContentRegistry")
	assert(ContentRegistry:GetCategory(ContentIds.Acts.Act1_Forest) == "Acts", "Act1_Forest must be in Acts category")
	return (rawDef :: unknown) :: ContentTypes.ActDef
end

local function buildBasePool(host: ProfileTypes.PlayerRef): RunTypes.RunContentPool
	local lobbyConfig: RunTypes.LobbyConfig = {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base },
		MixMonsters = false,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	}
	return PackService:BuildRunContentPool(host, lobbyConfig)
end

local function makeTestRunState(
	ticketId: string,
	seed: number,
	hostUserId: number,
	contentPool: RunTypes.RunContentPool,
	actMap: RunTypes.ActMap,
	participantUserIds: { number }
): RunTypes.RunState
	return {
		TicketId = ticketId,
		Seed = seed,
		HostUserId = hostUserId,
		Phase = "MapSelect",
		ActIndex = actMap.ActIndex,
		CurrentActId = actMap.ActId,
		CurrentMap = actMap,
		EncountersClearedInAct = 0,
		EncountersSinceLastRune = 0,
		CampfiresVisited = 0,
		RewardMultiplier = 1.0,
		BankedShards = 0,
		PendingShards = 0,
		ContentPool = contentPool,
		ParticipantUserIds = participantUserIds,
		ExtractionVotes = {},
	}
end

local function testSeedDeterminismAndAsciiPrint(host: ProfileTypes.PlayerRef): ()
	local act1Def = getAct1Def()
	local basePool = buildBasePool(host)

	local seed = 20260401
	local mapA = MapGenerator:Generate(act1Def, basePool, seed)
	local mapB = MapGenerator:Generate(act1Def, basePool, seed)
	assertMapsIdentical(mapA, mapB)

	-- Different seed must produce a distinct DAG layout or assignments.
	local mapOther = MapGenerator:Generate(act1Def, basePool, seed + 77777)
	local asciiA = MapGenerator:PrintMap(mapA)
	local asciiOther = MapGenerator:FormatAsciiMap(mapOther)
	assert(string.find(asciiA, ContentIds.Acts.Act1_Forest, 1, true) ~= nil, "ASCII map must contain ActId")
	assert(string.find(asciiA, "[CMP:", 1, true) ~= nil, "ASCII map must render Campfire nodes")
	assert(string.find(asciiA, "[BSS:", 1, true) ~= nil, "ASCII map must render Boss node")
	assert(string.find(asciiA, "D00:", 1, true) ~= nil and string.find(asciiA, "D26:", 1, true) ~= nil, "ASCII map must render D00..D26")
	assert(asciiA ~= asciiOther, "Different seeds should produce different Act maps")
end

local function testPacingGuardrailsAndRuneCadence(host: ProfileTypes.PlayerRef): ()
	local act1Def = getAct1Def()
	local basePool = buildBasePool(host)

	local expectedEncountersPerCampfire = CombatConstants.ActPacing.EncountersPerCampfire
	local expectedCampfires = CombatConstants.ActPacing.CampfiresBeforeBoss
	local runeMin = CombatConstants.ActPacing.RuneInterval.Min
	local runeMax = CombatConstants.ActPacing.RuneInterval.Max

	local sawRuneShrineHint = false
	local sawEliteRuneHint = false
	local sawStandardRuneHint = false

	-- Verify invariants exhaustively across 10 distinct seeds.
	for seedIndex = 1, 10 do
		local seed = 10000 + seedIndex * 7919
		local actMap = MapGenerator:Generate(act1Def, basePool, seed)

		local valid, validErr = MapGenerator:ValidateMap(actMap)
		assert(valid, string.format("MapGenerator:ValidateMap failed for seed %d: %s", seed, tostring(validErr)))

		local layers = MapGenerator:GetSortedDepthLayers(actMap)
		local expectedTotalLayers = expectedCampfires * (expectedEncountersPerCampfire + 1) + 2
		assert(
			#layers == expectedTotalLayers,
			string.format("Expected %d depth layers (D0..D26), got %d", expectedTotalLayers, #layers)
		)

		local campfireDepths: { number } = {}
		local standardRuneEncounterDepths: { number } = {}

		for _, layer in ipairs(layers) do
			local depth = layer[1].Depth
			if depth == 0 then
				assert(#layer == 1 and layer[1].NodeId == actMap.StartNodeId, "Depth 0 must contain only StartNodeId")
			elseif layer[1].PlaceType == "Boss" then
				assert(#layer == 1 and layer[1].NodeId == actMap.BossNodeId, "Final depth must contain only BossNodeId")
			elseif layer[1].PlaceType == "Campfire" then
				assert(#layer == 1, string.format("Campfire depth %d must converge to 1 node", depth))
				table.insert(campfireDepths, depth)
			else
				assert(
					#layer >= 2 and #layer <= 3,
					string.format("Encounter depth %d must have 2-3 choices, got %d", depth, #layer)
				)
				local allOfferRune = true
				for _, node in ipairs(layer) do
					if not node.OffersRune then
						allOfferRune = false
					end
					if node.RewardHint == "RuneShrine" then
						sawRuneShrineHint = true
					elseif node.RewardHint == "EliteRune" then
						sawEliteRuneHint = true
					elseif node.RewardHint == "Rune" then
						sawStandardRuneHint = true
					end
				end
				if allOfferRune then
					table.insert(standardRuneEncounterDepths, depth)
				end
			end
		end

		-- Exact Campfire spacing: depths 5, 10, 15, 20, 25 (every 4 encounters, 5 Campfires before Boss).
		assert(#campfireDepths == expectedCampfires, string.format("Expected %d Campfires, got %d", expectedCampfires, #campfireDepths))
		for i = 1, expectedCampfires do
			local expectedDepth = i * (expectedEncountersPerCampfire + 1)
			assert(
				campfireDepths[i] == expectedDepth,
				string.format("Campfire #%d at depth %d (expected %d)", i, campfireDepths[i], expectedDepth)
			)
		end

		-- Standard Rune pacing: 4-5 Rune layers across 20 encounters, with gaps strictly in [Min, Max].
		assert(
			#standardRuneEncounterDepths >= 4 and #standardRuneEncounterDepths <= 5,
			string.format("Expected 4-5 standard Rune layers across 20 encounters, got %d", #standardRuneEncounterDepths)
		)

		-- Verify ZERO Puzzle->Puzzle and ZERO Elite->Elite across every directed edge explicitly.
		for _, node in pairs(actMap.Nodes) do
			for _, nextId in ipairs(node.NextNodeIds) do
				local nextNode = actMap.Nodes[nextId]
				assert(nextNode ~= nil, string.format("Broken edge %s -> %s", node.NodeId, nextId))
				assert(
					not (node.PlaceType == "Puzzle" and nextNode.PlaceType == "Puzzle"),
					string.format("Forbidden Puzzle->Puzzle edge on seed %d: %s -> %s", seed, node.NodeId, nextId)
				)
				assert(
					not (node.PlaceType == "Elite" and nextNode.PlaceType == "Elite"),
					string.format("Forbidden Elite->Elite edge on seed %d: %s -> %s", seed, node.NodeId, nextId)
				)
			end
		end

		-- Verify exact encounter gap between standard Rune layers along a concrete traversal from Start to Boss.
		local cursorId = actMap.StartNodeId
		local encSinceRune = 0
		local encSinceCampfire = 0
		local campfiresHit = 0
		while cursorId ~= actMap.BossNodeId do
			local current = actMap.Nodes[cursorId]
			assert(current ~= nil, string.format("Missing node %s during traversal", cursorId))
			assert(#current.NextNodeIds >= 1, string.format("Node %s has no outgoing edge", cursorId))
			local nextId = current.NextNodeIds[1]
			local nextNode = actMap.Nodes[nextId]
			assert(nextNode ~= nil, string.format("Missing next node %s during traversal", nextId))
			if nextNode.PlaceType == "Campfire" then
				assert(encSinceCampfire == expectedEncountersPerCampfire, "Expected 4 encounters before Campfire")
				encSinceCampfire = 0
				campfiresHit += 1
			elseif nextNode.PlaceType == "Boss" then
				assert(campfiresHit == expectedCampfires, "Expected 5 Campfires before Boss")
				assert(encSinceCampfire == 0, "Boss must immediately follow final Campfire")
				assert(encSinceRune <= runeMax, "Trailing Rune gap must not exceed RuneInterval.Max")
			else
				encSinceCampfire += 1
				encSinceRune += 1
				if nextNode.OffersRune then
					assert(
						encSinceRune >= runeMin and encSinceRune <= runeMax,
						string.format("Standard Rune interval %d outside [%d, %d]", encSinceRune, runeMin, runeMax)
					)
					encSinceRune = 0
				end
			end
			cursorId = nextId
		end
	end

	assert(sawStandardRuneHint, "Expected standard 'Rune' RewardHint across generated Act 1 maps")
	assert(sawRuneShrineHint, "Expected 'RuneShrine' RewardHint on Event paths across generated maps")
	assert(sawEliteRuneHint, "Expected 'EliteRune' RewardHint on Elite paths across generated maps")

	-- Stress-test guardrails under extreme PlaceWeights (1000x Elite, 1000x Puzzle).
	local eliteStressAct: ContentTypes.ActDef = table.clone(act1Def)
	eliteStressAct.PlaceWeights = { Combat = 1, Elite = 1000, Event = 0, Puzzle = 0 }
	local eliteStressMap = MapGenerator:Generate(eliteStressAct, basePool, 424242)
	local eliteValid, eliteErr = MapGenerator:ValidateMap(eliteStressMap)
	assert(eliteValid, string.format("Extreme Elite-weight map violated guardrails: %s", tostring(eliteErr)))

	local puzzleStressAct: ContentTypes.ActDef = table.clone(act1Def)
	puzzleStressAct.PlaceWeights = { Combat = 1, Elite = 0, Event = 0, Puzzle = 1000 }
	local puzzleStressMap = MapGenerator:Generate(puzzleStressAct, basePool, 535353)
	local puzzleValid, puzzleErr = MapGenerator:ValidateMap(puzzleStressMap)
	assert(puzzleValid, string.format("Extreme Puzzle-weight map violated guardrails: %s", tostring(puzzleErr)))
end

local function testDlcMonsterFilteringAndEnemyRoller(host: ProfileTypes.PlayerRef): ()
	local act1Def = getAct1Def()
	PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack })

	-- Case 1: DLC_TestPack NOT enabled -> DLC_RiftProwler excluded from pool and every rolled squad.
	local poolDlcDisabled = PackService:BuildRunContentPool(host, {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base },
		MixMonsters = true,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
	assert(
		not containsString(poolDlcDisabled.AllowedMonsterIds, "DLC_RiftProwler"),
		"DLC_RiftProwler must be excluded when DLC_TestPack is disabled"
	)

	-- Case 2: DLC_TestPack enabled, MixMonsters = false -> DLC_RiftProwler still excluded.
	local poolMixOff = PackService:BuildRunContentPool(host, {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = false,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
	assert(
		not containsString(poolMixOff.AllowedMonsterIds, "DLC_RiftProwler"),
		"DLC_RiftProwler must be excluded when MixMonsters = false"
	)

	-- Case 3: DLC_TestPack enabled AND MixMonsters = true -> DLC_RiftProwler included.
	local poolMixOn = PackService:BuildRunContentPool(host, {
		ActId = ContentIds.Acts.Act1_Forest,
		EnabledPackIds = { ContentIds.Packs.Base, ContentIds.Packs.DLC_TestPack },
		MixMonsters = true,
		MixWeapons = false,
		MixEncounters = false,
		MaxPlayers = 4,
	})
	assert(
		containsString(poolMixOn.AllowedMonsterIds, "DLC_RiftProwler"),
		"DLC_RiftProwler must be included when DLC_TestPack is enabled and MixMonsters = true"
	)

	-- Verify rolling across 30 deterministic seeds never rolls DLC monster when disabled/MixOff,
	-- and DOES roll DLC monster when enabled + MixMonsters = true.
	for i = 1, 30 do
		local squadDisabled = EnemyPoolRoller:RollSquad({
			ActDef = act1Def,
			ContentPool = poolDlcDisabled,
			Depth = 5,
			PlaceType = "Combat",
			Seed = 700 + i,
		})
		assert(#squadDisabled >= 1, "Combat squad must roll at least 1 monster")
		for _, entry in ipairs(squadDisabled) do
			assert(entry.MonsterId ~= "DLC_RiftProwler", "Disabled DLC monster must never be rolled")
			assert(entry.MonsterId ~= act1Def.BossMonsterId, "Boss monster must never be rolled in normal Combat")
		end

		local squadMixOff = EnemyPoolRoller:RollSquad({
			ActDef = act1Def,
			ContentPool = poolMixOff,
			Depth = 8,
			PlaceType = "Elite",
			Seed = 900 + i,
		})
		assert(#squadMixOff >= 1, "Elite squad must roll at least 1 monster")
		local hasElementalElite = false
		for _, entry in ipairs(squadMixOff) do
			assert(entry.MonsterId ~= "DLC_RiftProwler", "DLC monster must never be rolled when MixMonsters = false")
			if entry.EliteElement ~= nil then
				assert(VALID_ELITE_ELEMENTS[entry.EliteElement] == true, "Invalid ElementalEliteType: " .. tostring(entry.EliteElement))
				hasElementalElite = true
			end
		end
		assert(hasElementalElite, "Elite encounter must assign at least one Elemental Elite")
	end

	local sawDlcMonster = false
	for i = 1, 40 do
		local squadMixOn = EnemyPoolRoller:RollSquad({
			ActDef = act1Def,
			ContentPool = poolMixOn,
			Depth = 6,
			PlaceType = "Combat",
			Seed = 2000 + i,
		})
		for _, entry in ipairs(squadMixOn) do
			if entry.MonsterId == "DLC_RiftProwler" then
				sawDlcMonster = true
			end
		end
	end
	assert(sawDlcMonster, "DLC_RiftProwler must appear in rolled squads when DLC_TestPack + MixMonsters = true")

	-- Verify depth-scaled ThreatBudget increases with depth and Elite boosts budget.
	local shallowBudget = EnemyPoolRoller:GetThreatBudget(act1Def, 1, "Combat")
	local deepBudget = EnemyPoolRoller:GetThreatBudget(act1Def, 20, "Combat")
	local eliteDeepBudget = EnemyPoolRoller:GetThreatBudget(act1Def, 20, "Elite")
	assert(deepBudget > shallowBudget, "Deeper depth must produce higher ThreatBudget")
	assert(eliteDeepBudget > deepBudget, "Elite encounter must produce higher ThreatBudget than Combat at same depth")

	-- Verify identical seed rolls identical squad.
	local detA = EnemyPoolRoller:RollSquad({
		ActDef = act1Def,
		ContentPool = poolMixOn,
		Depth = 12,
		PlaceType = "Elite",
		Seed = 88888,
	})
	local detB = EnemyPoolRoller:RollSquad({
		ActDef = act1Def,
		ContentPool = poolMixOn,
		Depth = 12,
		PlaceType = "Elite",
		Seed = 88888,
	})
	assertSquadsEqual(detA, detB, "EnemyPoolRoller determinism")
end

local function testEventServiceAndPuzzleService(host: ProfileTypes.PlayerRef): ()
	local act1Def = getAct1Def()
	local basePool = buildBasePool(host)
	local actMap = MapGenerator:Generate(act1Def, basePool, 314159)

	local playerEntity = EntityManager:CreatePlayerEntity(host, {
		ClassId = ContentIds.Classes.AetherSpellcaster,
		RaceId = ContentIds.Races.Vessel,
		StarterWeaponId = ContentIds.Weapons.Sword,
	})
	local runState = makeTestRunState("Ticket_EventPuzzle", 314159, host.UserId, basePool, actMap, { host.UserId })

	PresentationBus:ClearCaptured()

	-- 1. Rune Shrine Event (GrantRune + GrantRuneElement)
	local shrineSession, shrineErr = EventService:StartEvent("evt_shrine", "Act1_Event_VerdantRuneShrine", {
		ActDef = act1Def,
		ContentPool = basePool,
		Depth = 2,
		Seed = 111,
		RunState = runState,
	})
	assert(shrineSession ~= nil and shrineErr == nil, "Failed to start Rune Shrine event")
	assert(EventService:GetSession("evt_shrine") == shrineSession, "GetSession must return active EventSession")

	local shrineOk, shrineOutcome, shrineChoiceErr = EventService:SubmitChoice("evt_shrine", "AttuneEarth", runState)
	assert(shrineOk and shrineOutcome ~= nil and shrineChoiceErr == nil, "Rune Shrine choice should succeed")
	assert(shrineOutcome.GrantRune == true, "AttuneEarth must grant a Rune")
	assert(shrineOutcome.GrantRuneElement == "Earth", "AttuneEarth must specify Earth GrantRuneElement")
	assert(shrineOutcome.TriggeredAmbush == false, "AttuneEarth must not trigger an ambush")
	assert(shrineSession.Status == "Resolved", "Non-ambush event session must transition to Resolved")

	-- Second submission on resolved event must be rejected.
	local dupOk, _, dupErr = EventService:SubmitChoice("evt_shrine", "GatherOfferings", runState)
	assert(not dupOk and dupErr == "SessionNotAwaitingChoice", "Resolved event must reject duplicate choices")
	assert(EventService:ClearSession("evt_shrine"), "ClearSession must remove existing EventSession")
	assert(EventService:GetSession("evt_shrine") == nil, "Cleared EventSession must return nil")

	-- 2. HP-Cost Risk/Reward Event
	playerEntity.HP = playerEntity.MaxHP
	local initialHP = playerEntity.HP
	local initialShards = runState.PendingShards

	local altarSession = EventService:StartEvent("evt_altar", "Act1_Event_BloodsapAltar", {
		ActDef = act1Def,
		ContentPool = basePool,
		Depth = 4,
		Seed = 222,
		RunState = runState,
	})
	assert(altarSession ~= nil, "Failed to start Bloodsap Altar event")

	local altarOk, altarOutcome = EventService:SubmitChoice("evt_altar", "PayBloodTribute", runState)
	assert(altarOk and altarOutcome ~= nil, "Bloodsap Altar HP-cost choice should succeed")
	assert(altarOutcome.HpCostPercent == 0.20, "Expected 20% HpCostPercent")
	assert(altarOutcome.GrantScroll == true, "PayBloodTribute must grant a Scroll")
	assert(runState.PendingShards == initialShards + 65, "PendingShards must increase by ShardDelta (65)")
	assert(playerEntity.HP < initialHP, "Player HP must decrease after HpCostPercent sacrifice")
	EventService:ClearSession("evt_altar")

	-- 3. Ambush Choice Event (TriggerAmbushThreatBudget rolls deterministic ambush squad)
	local cacheSession = EventService:StartEvent("evt_cache", "Act1_Event_TangledCache", {
		ActDef = act1Def,
		ContentPool = basePool,
		Depth = 6,
		Seed = 333,
		RunState = runState,
	})
	assert(cacheSession ~= nil, "Failed to start Tangled Cache event")

	local cacheOk, cacheOutcome = EventService:SubmitChoice("evt_cache", "PryOpenCache", runState)
	assert(cacheOk and cacheOutcome ~= nil, "PryOpenCache ambush choice should succeed")
	assert(cacheOutcome.TriggeredAmbush == true, "PryOpenCache must trigger ambush")
	assert(cacheOutcome.AmbushSquad ~= nil and #cacheOutcome.AmbushSquad >= 1, "Ambush choice must roll a non-empty squad")
	assert(cacheSession.Status == "AmbushActive", "Ambush choice must put session in AmbushActive state")
	assert(hasCapturedEvent("EventAmbushTriggered"), "EventAmbushTriggered must emit on PresentationBus")
	assert(EventService:MarkAmbushCleared("evt_cache"), "MarkAmbushCleared should resolve active ambush session")
	assert(cacheSession.Status == "Resolved", "Session must be Resolved after MarkAmbushCleared")
	EventService:ClearSession("evt_cache")

	-- 4. Puzzle Solve (including recovery from 1 wrong input before MaxAttempts exhausted)
	local shardsBeforePuzzle = runState.PendingShards
	local puzzleA, puzzleAErr = PuzzleService:StartPuzzle("pzl_solve", "Act1_Puzzle_AetherSundial")
	assert(puzzleA ~= nil and puzzleAErr == nil, "Failed to start Aether Sundial puzzle")
	assert(PuzzleService:GetSession("pzl_solve") == puzzleA, "GetSession must return active PuzzleSession")
	assert(puzzleA.MaxAttempts == 2 and puzzleA.RemainingAttempts == 2, "Aether Sundial must have MaxAttempts = 2")

	-- Submit correct step 1, then wrong step 2 -> resets sequence to step 1 and consumes 1 attempt.
	local step1Ok, step1Res = PuzzleService:SubmitStep("pzl_solve", "Dawn", runState)
	assert(step1Ok and step1Res ~= nil and step1Res.Correct and step1Res.CurrentStepIndex == 2, "Step 1 'Dawn' must succeed")

	local wrongOk, wrongRes = PuzzleService:SubmitStep("pzl_solve", "WrongPhase", runState)
	assert(wrongOk and wrongRes ~= nil and not wrongRes.Correct, "Wrong input must report Correct = false")
	assert(wrongRes.Status == "Active" and wrongRes.RemainingAttempts == 1, "1 attempt must remain after 1 wrong input")
	assert(wrongRes.CurrentStepIndex == 1, "Wrong input must reset sequence back to step 1")

	-- Now enter full valid sequence: Dawn -> Zenith -> Dusk -> Eclipse
	local solution = { "Dawn", "Zenith", "Dusk", "Eclipse" }
	local finalRes: PuzzleService.PuzzleStepResult? = nil
	for _, step in ipairs(solution) do
		local ok, res = PuzzleService:SubmitStep("pzl_solve", step, runState)
		assert(ok and res ~= nil and res.Correct, string.format("Solution step '%s' must succeed", step))
		finalRes = res
	end

	assert(finalRes ~= nil and finalRes.Status == "Solved", "Puzzle must transition to Solved after all steps")
	assert(finalRes.Outcome ~= nil and finalRes.Outcome.Solved and finalRes.Outcome.GrantsRune, "Aether Sundial solve must grant Rune")
	assert(runState.PendingShards == shardsBeforePuzzle + 60, "Puzzle solve must award SuccessShardReward (60)")
	assert(hasCapturedEvent("PuzzleSolved"), "PuzzleSolved must emit on PresentationBus")
	assert(PuzzleService:ClearSession("pzl_solve"), "ClearSession must clear puzzle session")

	-- 5. Puzzle Fail on Exhausted MaxAttempts (applies FailureDamagePercent)
	playerEntity.HP = playerEntity.MaxHP
	local hpBeforeFail = playerEntity.HP

	local puzzleB = PuzzleService:StartPuzzle("pzl_fail", "Act1_Puzzle_WhisperingObelisks")
	assert(puzzleB ~= nil and puzzleB.MaxAttempts == 3, "Whispering Obelisks must have MaxAttempts = 3")

	for attempt = 1, 2 do
		local ok, res = PuzzleService:SubmitStep("pzl_fail", "BadGuess", runState)
		assert(ok and res ~= nil and not res.Correct and res.Status == "Active", "Pre-final wrong guess should remain Active")
		assert(res.RemainingAttempts == 3 - attempt, "RemainingAttempts must decrement each wrong attempt")
	end

	local failOk, failRes = PuzzleService:SubmitStep("pzl_fail", "FinalBadGuess", runState)
	assert(failOk and failRes ~= nil and not failRes.Correct and failRes.Status == "Failed", "Exhausting MaxAttempts must fail puzzle")
	assert(failRes.RemainingAttempts == 0, "RemainingAttempts must be 0 on failure")
	assert(failRes.Outcome ~= nil and failRes.Outcome.Failed and failRes.Outcome.FailureDamagePercent == 0.12, "Failure outcome must record 12% FailureDamagePercent")
	assert(playerEntity.HP < hpBeforeFail, "Player HP must take failure penalty when puzzle fails")
	assert(hasCapturedEvent("PuzzleFailed"), "PuzzleFailed must emit on PresentationBus")

	-- Further input on failed puzzle must be rejected.
	local postFailOk, _, postFailErr = PuzzleService:SubmitStep("pzl_fail", "Root", runState)
	assert(not postFailOk and postFailErr == "SessionNotActive", "Failed puzzle must reject subsequent submissions")
	PuzzleService:ClearSession("pzl_fail")
end

local function testEncounterResolverLifecycle(host: ProfileTypes.PlayerRef): ()
	local act1Def = getAct1Def()
	local basePool = buildBasePool(host)
	local actMap = MapGenerator:Generate(act1Def, basePool, 98765)

	local runBus = EventBus.new()
	Services:SetRunBus(runBus)

	local startedEvents: { CombatTypes.EncounterEvent } = {}
	local clearedEvents: { CombatTypes.EncounterEvent } = {}
	local startHandle = runBus.OnEncounterStart:Subscribe(function(evt: CombatTypes.EncounterEvent)
		table.insert(startedEvents, evt)
	end)
	local clearHandle = runBus.OnEncounterClear:Subscribe(function(evt: CombatTypes.EncounterEvent)
		table.insert(clearedEvents, evt)
	end)

	local runState = makeTestRunState("Ticket_Resolver", 98765, host.UserId, basePool, actMap, { host.UserId })

	-- 1. Reject non-adjacent jump directly to Boss from Start.
	local badJumpOk, _, badJumpErr = EncounterResolver:EnterNode(runState, actMap.BossNodeId)
	assert(not badJumpOk and badJumpErr == "NodeNotAdjacent", "EnterNode must reject non-adjacent Boss jump")

	-- 2. Traverse first 4 encounters + Campfire 1 via EncounterResolver!
	local expectedEncounters = CombatConstants.ActPacing.EncountersPerCampfire
	for step = 1, expectedEncounters do
		local choices = EncounterResolver:GetAvailableNextNodeIds(runState)
		assert(#choices >= 1, string.format("Expected available next nodes at step %d", step))

		local targetNodeId = choices[1]
		local targetNode = actMap.Nodes[targetNodeId]
		assert(targetNode ~= nil, string.format("Missing target node %s", targetNodeId))
		local enterOk, activeState, enterErr = EncounterResolver:EnterNode(runState, targetNodeId)
		assert(enterOk and activeState ~= nil and enterErr == nil, string.format("EnterNode failed on %s: %s", targetNodeId, tostring(enterErr)))
		assert(targetNode.Visited == true, "EnterNode must mark node Visited = true")
		assert(actMap.CurrentNodeId == targetNodeId, "EnterNode must update CurrentNodeId")

		-- Reject moving to next node before completing current node.
		local prematureNext = targetNode.NextNodeIds[1]
		local premOk, _, premErr = EncounterResolver:EnterNode(runState, prematureNext)
		assert(not premOk and premErr == "CurrentNodeNotCleared", "EnterNode must reject leaving uncleared node")

		-- Exercise SubmitNodeAction when landing on Event or Puzzle.
		if targetNode.PlaceType == "Event" and activeState.EventSession ~= nil then
			local firstChoiceId = activeState.EventSession.EventDef.Choices[1].ChoiceId
			local actOk, actRes, actErr = EncounterResolver:SubmitNodeAction(runState, {
				Kind = "EventChoice",
				ChoiceId = firstChoiceId,
			})
			assert(actOk and actRes ~= nil and actErr == nil, "SubmitNodeAction must resolve EventChoice cleanly")
		elseif targetNode.PlaceType == "Puzzle" and activeState.PuzzleSession ~= nil then
			for _, stepToken in ipairs(activeState.PuzzleSession.SolutionSteps) do
				local actOk, actRes, actErr = EncounterResolver:SubmitNodeAction(runState, {
					Kind = "PuzzleStep",
					StepInput = stepToken,
				})
				assert(actOk and actRes ~= nil and actErr == nil, "SubmitNodeAction must resolve PuzzleStep cleanly")
			end
		elseif targetNode.PlaceType == "Combat" or targetNode.PlaceType == "Elite" then
			assert(activeState.RolledSquad ~= nil and #activeState.RolledSquad >= 1, "Combat/Elite node must have RolledSquad")
		end

		local completeOk, summary, completeErr = EncounterResolver:CompleteNode(runState, { ShardReward = 15 })
		assert(completeOk and summary ~= nil and completeErr == nil, string.format("CompleteNode failed: %s", tostring(completeErr)))
		assert(targetNode.Cleared == true, "CompleteNode must mark node Cleared = true")
		assert(runState.EncountersClearedInAct == step, "EncountersClearedInAct must increment per cleared encounter")
		assert(runState.Phase == "MapSelect", "Phase must return to MapSelect after encounter clear")
	end

	-- 3. Next node must be Campfire #1!
	local campfireChoices = EncounterResolver:GetAvailableNextNodeIds(runState)
	assert(#campfireChoices == 1, "Pre-Campfire encounter must converge onto 1 Campfire choice")
	local campfireId = campfireChoices[1]
	local campfireNode = actMap.Nodes[campfireId]
	assert(campfireNode ~= nil and campfireNode.PlaceType == "Campfire", "5th node on path must be Campfire")

	local enterCampOk, _, enterCampErr = EncounterResolver:EnterNode(runState, campfireId)
	assert(enterCampOk and enterCampErr == nil, "EnterNode on Campfire must succeed")
	assert(runState.Phase == "Campfire", "Entering Campfire node must set RunState.Phase = 'Campfire'")

	local completeCampOk, campSummary, completeCampErr = EncounterResolver:CompleteNode(runState)
	assert(completeCampOk and campSummary ~= nil and completeCampErr == nil, "CompleteNode on Campfire must succeed")
	assert(runState.CampfiresVisited == 1, "CampfiresVisited must increment on Campfire clear")
	assert(runState.Phase == "MapSelect", "Phase must return to MapSelect after Campfire clear")

	-- Verify RunBus emitted OnEncounterStart and OnEncounterClear for all 5 entered nodes (4 encounters + 1 Campfire).
	assert(#startedEvents == 5, string.format("Expected 5 OnEncounterStart events, got %d", #startedEvents))
	assert(#clearedEvents == 5, string.format("Expected 5 OnEncounterClear events, got %d", #clearedEvents))
	assert(hasCapturedEvent("EncounterStart"), "EncounterStart must emit on PresentationBus")
	assert(hasCapturedEvent("EncounterClear"), "EncounterClear must emit on PresentationBus")

	startHandle:Disconnect()
	clearHandle:Disconnect()
	runBus:ClearAll()
end

return function(): ()
	local ok, err = pcall(function()
		ContentRegistry:Reset()
		ContentRegistry:Init()
		PackService:ResetForTests()
		EntityManager:ClearAll()
		EncounterResolver:ResetForTests()
		PresentationBus:Reset()
		Services:Reset()

		PresentationBus:SetRemoteBroadcastEnabled(false)
		PresentationBus:SetCaptureEnabled(true)

		local host: ProfileTypes.PlayerRef = { UserId = 41001, Name = "MapRngHost" }
		PackService:SetMockOwnedPacks(host.UserId, { ContentIds.Packs.Base })

		testSeedDeterminismAndAsciiPrint(host)
		testPacingGuardrailsAndRuneCadence(host)
		testDlcMonsterFilteringAndEnemyRoller(host)
		testEventServiceAndPuzzleService(host)
		testEncounterResolverLifecycle(host)
	end)

	-- Always restore global state even if an assertion failed.
	EncounterResolver:ResetForTests()
	EventService:ClearAllSessions()
	PuzzleService:ClearAllSessions()
	EntityManager:ClearAll()
	PackService:ResetForTests()
	PresentationBus:Reset()
	Services:Reset()
	ContentRegistry:Reset()

	if not ok then
		error(err, 0)
	end
end
