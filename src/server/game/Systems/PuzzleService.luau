--!strict

-- Multi-step Puzzle input validator and attempt-limit state machine
-- (StartPuzzle, SubmitStep, GetSession, ClearSession).
-- Validates SolutionSteps in sequence, enforces MaxAttempts, resolves success rewards
-- or failure HP penalty, and emits PresentationBus string keys.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local RunTypes = require(ReplicatedStorage.Shared.Types.RunTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)

export type PuzzleSessionStatus = "Active" | "Solved" | "Failed"

export type PuzzleOutcome = {
	PuzzleId: string,
	Solved: boolean,
	Failed: boolean,
	ShardReward: number,
	GrantsRune: boolean,
	FailureDamagePercent: number,
	AttemptsUsed: number,
}

export type PuzzleSession = {
	SessionId: string,
	PuzzleId: string,
	PuzzleDef: ContentTypes.PuzzleDef,
	SolutionSteps: { string },
	CurrentStepIndex: number,
	SubmittedSteps: { string },
	MaxAttempts: number,
	AttemptsUsed: number,
	RemainingAttempts: number,
	Status: PuzzleSessionStatus,
	Outcome: PuzzleOutcome?,
}

export type PuzzleStepResult = {
	PuzzleId: string,
	StepInput: string,
	Correct: boolean,
	Status: PuzzleSessionStatus,
	CurrentStepIndex: number,
	TotalSteps: number,
	AttemptsUsed: number,
	RemainingAttempts: number,
	Outcome: PuzzleOutcome?,
}

export type StartPuzzleOptions = {
	MaxAttemptsOverride: number?,
}

local DEFAULT_MAX_ATTEMPTS = 3

local _sessions: { [string]: PuzzleSession } = {}

local function resolvePuzzleDef(puzzleIdOrDef: string | ContentTypes.PuzzleDef): ContentTypes.PuzzleDef?
	if typeof(puzzleIdOrDef) == "string" then
		if ContentRegistry:GetCategory(puzzleIdOrDef) ~= "Puzzles" then
			return nil
		end
		local rawDef = ContentRegistry:GetById(puzzleIdOrDef)
		if rawDef == nil then
			return nil
		end
		return (rawDef :: unknown) :: ContentTypes.PuzzleDef
	end
	return puzzleIdOrDef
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

local PuzzleService = {}

function PuzzleService:StartPuzzle(
	sessionId: string,
	puzzleIdOrDef: string | ContentTypes.PuzzleDef,
	options: StartPuzzleOptions?
): (PuzzleSession?, string?)
	if sessionId == "" then
		return nil, "InvalidSessionId"
	end

	local puzzleDef = resolvePuzzleDef(puzzleIdOrDef)
	if puzzleDef == nil then
		return nil, "PuzzleNotFound"
	end

	local solutionSteps: { string }
	if puzzleDef.SolutionSteps ~= nil and #puzzleDef.SolutionSteps > 0 then
		solutionSteps = table.clone(puzzleDef.SolutionSteps)
	else
		solutionSteps = { "Activate" }
	end

	local opts = options or ({} :: StartPuzzleOptions)
	local rawMaxAttempts = if opts.MaxAttemptsOverride ~= nil
		then opts.MaxAttemptsOverride
		elseif puzzleDef.MaxAttempts ~= nil then puzzleDef.MaxAttempts
		else DEFAULT_MAX_ATTEMPTS
	local maxAttempts = math.max(1, math.floor(rawMaxAttempts))

	local session: PuzzleSession = {
		SessionId = sessionId,
		PuzzleId = puzzleDef.Id,
		PuzzleDef = puzzleDef,
		SolutionSteps = solutionSteps,
		CurrentStepIndex = 1,
		SubmittedSteps = {},
		MaxAttempts = maxAttempts,
		AttemptsUsed = 0,
		RemainingAttempts = maxAttempts,
		Status = "Active",
		Outcome = nil,
	}

	_sessions[sessionId] = session

	local pres = puzzleDef.Presentation
	PresentationBus:Emit("PuzzleStart", {
		SessionId = sessionId,
		PuzzleId = puzzleDef.Id,
		PuzzleKind = puzzleDef.PuzzleKind,
		TotalSteps = #solutionSteps,
		MaxAttempts = maxAttempts,
		AnimKey = if pres ~= nil then pres.AnimKey else nil,
		VfxKey = if pres ~= nil and pres.VfxKey ~= nil then pres.VfxKey else "Vfx_Puzzle_Start",
		SfxKey = if pres ~= nil and pres.SfxKey ~= nil then pres.SfxKey else "Sfx_Puzzle_Start",
	})

	return session, nil
end

function PuzzleService:SubmitStep(
	sessionId: string,
	stepInput: string,
	runState: RunTypes.RunState?,
	targetEntities: { CombatTypes.Entity }?
): (boolean, PuzzleStepResult?, string?)
	local session = _sessions[sessionId]
	if session == nil then
		return false, nil, "SessionNotFound"
	end

	if session.Status ~= "Active" then
		return false, nil, "SessionNotActive"
	end

	local totalSteps = #session.SolutionSteps
	local expectedStep = session.SolutionSteps[session.CurrentStepIndex]

	if stepInput == expectedStep then
		table.insert(session.SubmittedSteps, stepInput)
		session.CurrentStepIndex += 1

		if session.CurrentStepIndex > totalSteps then
			session.Status = "Solved"
			local shardReward = math.max(0, session.PuzzleDef.SuccessShardReward)
			local grantsRune = session.PuzzleDef.SuccessGrantsRune == true

			if runState ~= nil and shardReward > 0 then
				runState.PendingShards += shardReward
			end

			local outcome: PuzzleOutcome = {
				PuzzleId = session.PuzzleId,
				Solved = true,
				Failed = false,
				ShardReward = shardReward,
				GrantsRune = grantsRune,
				FailureDamagePercent = 0,
				AttemptsUsed = session.AttemptsUsed,
			}
			session.Outcome = outcome

			PresentationBus:Emit("PuzzleSolved", {
				SessionId = sessionId,
				PuzzleId = session.PuzzleId,
				ShardReward = shardReward,
				GrantsRune = grantsRune,
				AttemptsUsed = session.AttemptsUsed,
				VfxKey = "Vfx_Puzzle_Solved",
				SfxKey = "Sfx_Puzzle_Solved",
			})

			return true,
				{
					PuzzleId = session.PuzzleId,
					StepInput = stepInput,
					Correct = true,
					Status = session.Status,
					CurrentStepIndex = session.CurrentStepIndex,
					TotalSteps = totalSteps,
					AttemptsUsed = session.AttemptsUsed,
					RemainingAttempts = session.RemainingAttempts,
					Outcome = outcome,
				},
				nil
		end

		PresentationBus:Emit("PuzzleStepCorrect", {
			SessionId = sessionId,
			PuzzleId = session.PuzzleId,
			StepIndex = session.CurrentStepIndex - 1,
			TotalSteps = totalSteps,
			VfxKey = "Vfx_Puzzle_StepCorrect",
			SfxKey = "Sfx_Puzzle_StepChime",
		})

		return true,
			{
				PuzzleId = session.PuzzleId,
				StepInput = stepInput,
				Correct = true,
				Status = session.Status,
				CurrentStepIndex = session.CurrentStepIndex,
				TotalSteps = totalSteps,
				AttemptsUsed = session.AttemptsUsed,
				RemainingAttempts = session.RemainingAttempts,
				Outcome = nil,
			},
			nil
	end

	-- Incorrect step consumes an attempt and resets step sequence progress back to step 1.
	session.AttemptsUsed += 1
	session.RemainingAttempts = math.max(0, session.MaxAttempts - session.AttemptsUsed)
	session.CurrentStepIndex = 1
	table.clear(session.SubmittedSteps)

	if session.RemainingAttempts <= 0 then
		session.Status = "Failed"
		local failureDamagePercent = math.max(0, session.PuzzleDef.FailureDamagePercent or 0)

		if failureDamagePercent > 0 then
			local entities = resolveTargetEntities(runState, targetEntities)
			for _, entity in ipairs(entities) do
				if entity.CombatState ~= "Dead" and entity.HP > 0 then
					local hpLoss = math.max(1, math.floor(entity.MaxHP * failureDamagePercent + 0.5))
					entity.HP = math.max(1, entity.HP - hpLoss)
				end
			end
		end

		local outcome: PuzzleOutcome = {
			PuzzleId = session.PuzzleId,
			Solved = false,
			Failed = true,
			ShardReward = 0,
			GrantsRune = false,
			FailureDamagePercent = failureDamagePercent,
			AttemptsUsed = session.AttemptsUsed,
		}
		session.Outcome = outcome

		PresentationBus:Emit("PuzzleFailed", {
			SessionId = sessionId,
			PuzzleId = session.PuzzleId,
			FailureDamagePercent = failureDamagePercent,
			AttemptsUsed = session.AttemptsUsed,
			VfxKey = "Vfx_Puzzle_TrapTrigger",
			SfxKey = "Sfx_Puzzle_Fail",
		})

		return true,
			{
				PuzzleId = session.PuzzleId,
				StepInput = stepInput,
				Correct = false,
				Status = session.Status,
				CurrentStepIndex = session.CurrentStepIndex,
				TotalSteps = totalSteps,
				AttemptsUsed = session.AttemptsUsed,
				RemainingAttempts = session.RemainingAttempts,
				Outcome = outcome,
			},
			nil
	end

	PresentationBus:Emit("PuzzleStepWrong", {
		SessionId = sessionId,
		PuzzleId = session.PuzzleId,
		AttemptsUsed = session.AttemptsUsed,
		RemainingAttempts = session.RemainingAttempts,
		VfxKey = "Vfx_Puzzle_StepWrong",
		SfxKey = "Sfx_Puzzle_Buzz",
	})

	return true,
		{
			PuzzleId = session.PuzzleId,
			StepInput = stepInput,
			Correct = false,
			Status = session.Status,
			CurrentStepIndex = session.CurrentStepIndex,
			TotalSteps = totalSteps,
			AttemptsUsed = session.AttemptsUsed,
			RemainingAttempts = session.RemainingAttempts,
			Outcome = nil,
		},
		nil
end

function PuzzleService:GetSession(sessionId: string): PuzzleSession?
	return _sessions[sessionId]
end

function PuzzleService:ClearSession(sessionId: string): boolean
	if _sessions[sessionId] == nil then
		return false
	end
	_sessions[sessionId] = nil
	return true
end

function PuzzleService:ClearAllSessions(): ()
	table.clear(_sessions)
end

return PuzzleService
