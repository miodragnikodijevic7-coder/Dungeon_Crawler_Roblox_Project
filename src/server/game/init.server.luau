--!strict

-- Game Place server bootstrap.
-- Initialization order:
--   1. ContentRegistry:Init()
--   2. Remotes.EnsureGameRemotes() (CombatIntent, MapAction, CampfireAction, ExtractionAction, PresentationEvent, RunStateSync)
--   3. EventBus RunBus + CombatController:Init() (registers Services:SetCombatAPI FIRST!)
--   4. WeaponComboEngine + Build Systems (RuneService, ScrollService, ClassService, RaceService, CampfireService)
--   5. EncounterResolver + RunDirector + RewardDraftBridge
--   6. Game RemoteEvent handlers + PlayerAdded/PlayerRemoving + Heartbeat loop.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")

local PlaceIds = require(ReplicatedStorage.Shared.Config.PlaceIds)
local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EventBus = require(ServerScriptService.Shared.EventBus)
local Services = require(ServerScriptService.Shared.Services)
local TeleportAdapter = require(ServerScriptService.Shared.TeleportAdapter)

local CombatController = require(script.Combat.CombatController)
local HitboxService = require(script.Combat.HitboxService)
local WeaponComboEngine = require(script.Combat.WeaponComboEngine)

local ArenaBridge = require(script.Presentation.ArenaBridge)
local EnemyAiBridge = require(script.Presentation.EnemyAiBridge)
local LiveHitboxAdapter = require(script.Presentation.LiveHitboxAdapter)
local RewardDraftBridge = require(script.Presentation.RewardDraftBridge)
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
EnemyAiBridge:Init()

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

-- 4. Initialize RunDirector, RewardDraftBridge, and enriched RunStateSync broadcasting.
local _latestSnapshot: RunDirector.RunStateSnapshot? = nil
local _totalNodesCleared = 0
local _playerNamesByUserId: { [number]: string } = {}

runBus.OnEncounterClear:Subscribe(function(_ev: CombatTypes.EncounterEvent)
	_totalNodesCleared += 1
end, 40)

local function cloneNumberMap(source: { [string]: number }): { [string]: number }
	local out: { [string]: number } = {}
	for k, v in pairs(source) do
		out[k] = v
	end
	return out
end

local function hashSeed(baseSeed: number, text: string): number
	local h = math.abs(math.floor(baseSeed)) % 2147483647
	for i = 1, #text do
		h = (h * 33 + string.byte(text, i)) % 2147483647
	end
	return math.max(1, h)
end

local function buildShuffledPuzzleTokens(solutionSteps: { string }, seed: number): { string }
	local unique: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, token in ipairs(solutionSteps) do
		if not seen[token] then
			seen[token] = true
			table.insert(unique, token)
		end
	end
	table.sort(unique)

	if #unique <= 1 then
		return unique
	end

	local rng = Random.new(seed)
	for i = #unique, 2, -1 do
		local j = rng:NextInteger(1, i)
		unique[i], unique[j] = unique[j], unique[i]
	end

	-- Avoid trivially matching the exact solution order when shuffling 2+ distinct tokens.
	local matchesExact = (#unique == #solutionSteps)
	if matchesExact then
		for i = 1, #unique do
			if unique[i] ~= solutionSteps[i] then
				matchesExact = false
				break
			end
		end
		if matchesExact then
			unique[1], unique[2] = unique[2], unique[1]
		end
	end

	return unique
end

local function serializeActMap(actMap: RunTypes.ActMap?): { [string]: unknown }?
	if actMap == nil then
		return nil
	end

	local nodesOut: { [string]: unknown } = {}
	for nodeId, node in pairs(actMap.Nodes) do
		nodesOut[nodeId] = {
			NodeId = node.NodeId,
			ActIndex = node.ActIndex,
			Depth = node.Depth,
			Lane = node.Lane,
			PlaceType = node.PlaceType,
			NextNodeIds = table.clone(node.NextNodeIds),
			EncounterId = node.EncounterId,
			RewardHint = node.RewardHint,
			OffersRune = node.OffersRune,
			Visited = node.Visited,
			Cleared = node.Cleared,
		}
	end

	local mapOut: { [string]: unknown } = {
		ActId = actMap.ActId,
		ActIndex = actMap.ActIndex,
		Seed = actMap.Seed,
		StartNodeId = actMap.StartNodeId,
		BossNodeId = actMap.BossNodeId,
		CurrentNodeId = actMap.CurrentNodeId,
		Nodes = nodesOut,
	}
	return mapOut
end

local function serializeActiveEncounter(runState: RunTypes.RunState?): { [string]: unknown }?
	if runState == nil then
		return nil
	end
	local active = EncounterResolver:GetActiveEncounter(runState)
	if active == nil then
		return nil
	end

	if active.EventSession ~= nil then
		local evt = active.EventSession
		local evtOut: { [string]: unknown } = {
			Kind = "Event",
			NodeId = active.NodeId,
			EncounterId = evt.EventId,
			Status = evt.Status,
			SelectedChoiceId = evt.SelectedChoiceId,
			Outcome = if evt.Outcome ~= nil
				then {
					ChoiceId = evt.Outcome.ChoiceId,
					Label = evt.Outcome.Label,
					ShardDelta = evt.Outcome.ShardDelta,
					HealPercent = evt.Outcome.HealPercent,
					HpCostPercent = evt.Outcome.HpCostPercent,
					GrantRune = evt.Outcome.GrantRune,
					GrantRuneElement = evt.Outcome.GrantRuneElement,
					GrantScroll = evt.Outcome.GrantScroll,
					TriggeredAmbush = evt.Outcome.TriggeredAmbush,
				}
				else nil,
		}
		return evtOut
	end

	if active.PuzzleSession ~= nil then
		local pzl = active.PuzzleSession
		local tokenSeed = hashSeed(runState.Seed + runState.ActIndex * 4099, active.NodeId .. "::" .. pzl.PuzzleId)
		local pzlOut: { [string]: unknown } = {
			Kind = "Puzzle",
			NodeId = active.NodeId,
			EncounterId = pzl.PuzzleId,
			Status = pzl.Status,
			CurrentStepIndex = pzl.CurrentStepIndex,
			TotalSteps = #pzl.SolutionSteps,
			SubmittedSteps = table.clone(pzl.SubmittedSteps),
			MaxAttempts = pzl.MaxAttempts,
			AttemptsUsed = pzl.AttemptsUsed,
			RemainingAttempts = pzl.RemainingAttempts,
			AvailableTokens = buildShuffledPuzzleTokens(pzl.SolutionSteps, tokenSeed),
		}
		return pzlOut
	end

	return nil
end

local function resolveParticipantDisplayName(userId: number): string
	local livePlayer = Players:GetPlayerByUserId(userId)
	if livePlayer ~= nil then
		local name = if livePlayer.DisplayName ~= "" then livePlayer.DisplayName else livePlayer.Name
		_playerNamesByUserId[userId] = name
		return name
	end
	local cached = _playerNamesByUserId[userId]
	if cached ~= nil and cached ~= "" then
		return cached
	end
	return "Vesperian " .. tostring(userId)
end

local function serializePartySummary(runState: RunTypes.RunState?): { { [string]: unknown } }
	if runState == nil then
		return {}
	end
	local visitId = RunDirector:GetActiveCampfireVisitId()
	local partyOut: { { [string]: unknown } } = {}

	for _, userId in ipairs(runState.ParticipantUserIds) do
		local entity = RunDirector:GetPlayerEntity(userId)
		local hasChosenCampfire = false
		if visitId ~= nil and entity ~= nil then
			hasChosenCampfire = CampfireService:HasChosen(visitId, entity)
		end

		local memberEntry: { [string]: unknown } = {
			UserId = userId,
			Name = resolveParticipantDisplayName(userId),
			IsHost = userId == runState.HostUserId,
			Alive = entity ~= nil and entity.CombatState ~= "Dead" and entity.HP > 0,
			HP = if entity ~= nil then math.floor(entity.HP + 0.5) else 0,
			MaxHP = if entity ~= nil then math.max(1, math.floor(entity.MaxHP + 0.5)) else 100,
			Shield = if entity ~= nil then math.floor(entity.Shield + 0.5) else 0,
			ClassId = if entity ~= nil then entity.Equipped.ClassId else nil,
			RaceId = if entity ~= nil then entity.Equipped.RaceId else nil,
			WeaponId = if entity ~= nil then entity.Equipped.WeaponId else nil,
			ScrollIds = if entity ~= nil then table.clone(entity.Equipped.ScrollIds) else {},
			ScrollTiers = if entity ~= nil then cloneNumberMap(entity.Equipped.ScrollTiers) else {},
			RuneTiers = if entity ~= nil then cloneNumberMap(entity.Equipped.RuneTiers) else {},
			HasChosenCampfire = hasChosenCampfire,
			ExtractionVote = runState.ExtractionVotes[tostring(userId)],
		}
		table.insert(partyOut, memberEntry)
	end

	return partyOut
end

local function serializeCampfireForPlayer(
	player: Player,
	runState: RunTypes.RunState?
): { [string]: unknown }?
	if runState == nil or runState.Phase ~= "Campfire" then
		return nil
	end
	local visitId = RunDirector:GetActiveCampfireVisitId()
	if visitId == nil then
		return nil
	end
	local entity = RunDirector:GetPlayerEntity(player)
	local options = RunDirector:GetCampfireOptions(player)
	local hasChosen = if entity ~= nil then CampfireService:HasChosen(visitId, entity) else false

	local cfOut: { [string]: unknown } = {
		VisitId = visitId,
		Options = options,
		HasChosen = hasChosen,
	}
	return cfOut
end

local function serializeEndSummaryForPlayer(player: Player): { [string]: unknown }?
	if not RunDirector:HasRunEnded() then
		return nil
	end
	local summary = RunDirector:GetLastEndSummary()
	if summary == nil then
		return nil
	end

	local unlockedIds: { string } = {}
	local pendingPackUnlocks: { { ContentId: string, PackId: string } } = {}
	local userUnlocks = summary.UnlockResultsByUserId[player.UserId]
	if userUnlocks ~= nil then
		local sortedIds: { string } = {}
		for contentId in pairs(userUnlocks) do
			table.insert(sortedIds, contentId)
		end
		table.sort(sortedIds)
		for _, contentId in ipairs(sortedIds) do
			local status = userUnlocks[contentId]
			if status == "Unlocked" then
				table.insert(unlockedIds, contentId)
			elseif status == "Pending" then
				table.insert(pendingPackUnlocks, {
					ContentId = contentId,
					PackId = ContentRegistry:GetPackId(contentId) or "DLC",
				})
			end
		end
	end

	local endOut: { [string]: unknown } = {
		Outcome = summary.Outcome,
		ActIndex = summary.ActIndex,
		NodesCleared = _totalNodesCleared,
		BankedShards = summary.BankedShards,
		RewardMultiplier = summary.RewardMultiplier,
		HigherActExclusiveFlags = summary.HigherActExclusiveFlags,
		UnlockedIds = unlockedIds,
		PendingPackUnlocks = pendingPackUnlocks,
		TeleportedToLobby = summary.TeleportedToLobby,
		TeleportError = summary.TeleportError,
		IsStudio = RunService:IsStudio(),
		LobbyPlaceId = PlaceIds.LobbyPlaceId,
	}
	return endOut
end

local function buildSyncPayloadForPlayer(
	player: Player,
	extra: { [string]: unknown }?
): { [string]: unknown }
	local runState = RunDirector:GetRunState()
	local payload: { [string]: unknown } = {
		State = _latestSnapshot,
		Map = serializeActMap(if runState ~= nil then runState.CurrentMap else nil),
		Encounter = serializeActiveEncounter(runState),
		PendingReward = RewardDraftBridge:GetPendingOffer(player.UserId),
		Campfire = serializeCampfireForPlayer(player, runState),
		Party = serializePartySummary(runState),
		EndSummary = serializeEndSummaryForPlayer(player),
		IsStudio = RunService:IsStudio(),
	}
	if extra ~= nil then
		for k, v in pairs(extra) do
			payload[k] = v
		end
	end
	return payload
end

local function broadcastEnrichedSync(): ()
	for _, player in ipairs(Players:GetPlayers()) do
		gameRemotes.RunStateSync:FireClient(player, buildSyncPayloadForPlayer(player, nil))
	end
end

local function pushAllPlayersHud(): ()
	for _, player in ipairs(Players:GetPlayers()) do
		WorldBridge:PushHudForPlayer(player)
	end
end

RunDirector:Init({
	BindCombatRemote = true,
	RunBus = runBus,
})

RewardDraftBridge:Init(runBus, function()
	broadcastEnrichedSync()
end)

RunDirector:SetStateSyncCallback(function(snapshot: RunDirector.RunStateSnapshot)
	_latestSnapshot = snapshot
	ArenaBridge:OnRunStateSync(snapshot)
	broadcastEnrichedSync()
end)

local function isParticipant(player: Player): boolean
	return RunDirector:GetPlayerEntity(player) ~= nil
end

local function isKnownRunMember(player: Player): boolean
	if isParticipant(player) then
		return true
	end
	local runState = RunDirector:GetRunState()
	if runState ~= nil then
		for _, userId in ipairs(runState.ParticipantUserIds) do
			if userId == player.UserId then
				return true
			end
		end
	end
	return false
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
	local feedbackExtra: { [string]: unknown } = {
		Feedback = {
			Channel = channel,
			Action = action,
			Ok = ok,
			Error = err,
		},
	}
	if extra ~= nil then
		for k, v in pairs(extra) do
			feedbackExtra[k] = v
		end
	end
	gameRemotes.RunStateSync:FireClient(player, buildSyncPayloadForPlayer(player, feedbackExtra))
end

-- 5. Wire MapAction RemoteEvent.
gameRemotes.MapAction.OnServerEvent:Connect(function(player: Player, rawAction: unknown, rawPayload: unknown)
	if typeof(rawAction) ~= "string" then
		return
	end
	if not isParticipant(player) then
		if rawAction == "RequestSync" and isKnownRunMember(player) then
			sendActionFeedback(player, "MapAction", rawAction, true, nil, nil)
		end
		return
	end

	if rawAction == "RequestSync" then
		sendActionFeedback(player, "MapAction", rawAction, true, nil, nil)
		WorldBridge:PushHudForPlayer(player)
		return
	end

	local ok = false
	local err: string? = nil
	local extra: { [string]: unknown }? = nil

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
			local actOk, actRes, actErr = RunDirector:SubmitEventChoice(choiceId, true)
			ok = actOk
			err = actErr
			if actOk then
				pushAllPlayersHud()
				if actRes ~= nil and actRes.EventOutcome ~= nil then
					local evtExtra: { [string]: unknown } = {
						LastEventOutcome = {
							ChoiceId = actRes.EventOutcome.ChoiceId,
							Label = actRes.EventOutcome.Label,
							ShardDelta = actRes.EventOutcome.ShardDelta,
							HealPercent = actRes.EventOutcome.HealPercent,
							HpCostPercent = actRes.EventOutcome.HpCostPercent,
							GrantRune = actRes.EventOutcome.GrantRune,
							GrantScroll = actRes.EventOutcome.GrantScroll,
							TriggeredAmbush = actRes.EventOutcome.TriggeredAmbush,
						},
					}
					extra = evtExtra
				end
			end
		else
			err = "InvalidChoiceId"
		end
	elseif rawAction == "PuzzleStep" then
		local stepInput = extractStringField(rawPayload, "StepInput")
		if stepInput ~= nil then
			local stepOk, stepRes, stepErr = RunDirector:SubmitPuzzleStep(stepInput, true)
			ok = stepOk
			err = stepErr
			if stepOk then
				pushAllPlayersHud()
				if stepRes ~= nil and stepRes.PuzzleStepResult ~= nil then
					local pr = stepRes.PuzzleStepResult
					local pzlExtra: { [string]: unknown } = {
						LastPuzzleStep = {
							StepInput = pr.StepInput,
							Correct = pr.Correct,
							Status = pr.Status,
							CurrentStepIndex = pr.CurrentStepIndex,
							TotalSteps = pr.TotalSteps,
							RemainingAttempts = pr.RemainingAttempts,
						},
					}
					extra = pzlExtra
				end
			end
		else
			err = "InvalidStepInput"
		end
	elseif rawAction == "ClaimReward" then
		if typeof(rawPayload) == "table" then
			local tbl = rawPayload :: { [string]: unknown }
			local offerId = tbl["OfferId"]
			local choiceId = tbl["ChoiceId"]
			local rawSlot = tbl["ReplaceSlotIndex"]
			local replaceSlot: number? = if typeof(rawSlot) == "number" then rawSlot :: number else nil
			if typeof(offerId) == "string" and typeof(choiceId) == "string" then
				local claimOk, claimErr = RewardDraftBridge:ClaimReward(player, offerId, choiceId, replaceSlot)
				ok = claimOk
				err = claimErr
				if claimOk then
					WorldBridge:PushHudForPlayer(player)
				end
			else
				err = "InvalidRewardPayload"
			end
		else
			err = "InvalidRewardPayload"
		end
	elseif rawAction == "SkipReward" then
		local offerId = extractStringField(rawPayload, "OfferId") or ""
		local skipOk, skipErr = RewardDraftBridge:SkipReward(player, offerId)
		ok = skipOk
		err = skipErr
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

	sendActionFeedback(player, "MapAction", rawAction, ok, err, extra)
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
		local optExtra: { [string]: unknown } = {
			CampfireOptions = options,
		}
		sendActionFeedback(player, "CampfireAction", rawAction, true, nil, optExtra)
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
		if ok then
			WorldBridge:PushHudForPlayer(player)
			broadcastEnrichedSync()
		end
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

-- 7. Wire ExtractionAction RemoteEvent ("SafeExtract" | "Descend" | "ReturnToLobby").
gameRemotes.ExtractionAction.OnServerEvent:Connect(function(player: Player, rawChoice: unknown)
	local choiceStr = extractStringField(rawChoice, "Choice")

	if choiceStr == "ReturnToLobby" then
		if not RunDirector:HasRunEnded() then
			sendActionFeedback(player, "ExtractionAction", "ReturnToLobby", false, "RunNotEnded", nil)
			return
		end
		if not isKnownRunMember(player) and not RunService:IsStudio() then
			return
		end

		if RunService:IsStudio() or TeleportAdapter:IsMockMode() or PlaceIds.LobbyPlaceId <= 0 then
			local simExtra: { [string]: unknown } = {
				ReturnToLobbyStatus = {
					Simulated = true,
					Message = "Studio / local mode: Return to Lobby teleport simulated (open Lobby place to start a new run).",
				},
			}
			sendActionFeedback(player, "ExtractionAction", "ReturnToLobby", true, nil, simExtra)
			return
		end

		local tpOk, tpErr = TeleportAdapter:TeleportToLobby(PlaceIds.LobbyPlaceId, { player })
		local tpExtra: { [string]: unknown } = {
			ReturnToLobbyStatus = {
				Simulated = false,
				Message = if tpOk then "Returning to Vespera Lobby..." else ("Teleport failed: " .. tostring(tpErr)),
			},
		}
		sendActionFeedback(player, "ExtractionAction", "ReturnToLobby", tpOk, tpErr, tpExtra)
		return
	end

	if not isParticipant(player) then
		return
	end

	if choiceStr ~= "SafeExtract" and choiceStr ~= "Descend" then
		sendActionFeedback(player, "ExtractionAction", "Vote", false, "InvalidExtractionChoice", nil)
		return
	end

	local ok, _, err = RunDirector:SubmitExtractionDecision(player, choiceStr :: RunTypes.ExtractionChoice)
	sendActionFeedback(player, "ExtractionAction", choiceStr, ok, err, nil)
end)

-- 8. Connect player join/leave and combat/run simulation tick.
local function onPlayerAdded(player: Player): ()
	_playerNamesByUserId[player.UserId] = if player.DisplayName ~= "" then player.DisplayName else player.Name
	local ok, entity, err = RunDirector:HandlePlayerJoin(player)
	if not ok or entity == nil then
		warn(string.format("[Game] Failed to join player %s (%d) into run: %s", player.Name, player.UserId, tostring(err)))
		sendActionFeedback(player, "System", "JoinRun", false, err, nil)
		return
	end
	WorldBridge:AttachPlayer(player, entity)
end

local function onPlayerRemoving(player: Player): ()
	RewardDraftBridge:ClearForPlayer(player.UserId)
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
	EnemyAiBridge:Step(dt)
	WorldBridge:Tick(dt)
end)
