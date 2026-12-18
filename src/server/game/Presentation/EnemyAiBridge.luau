--!strict

-- Live 360° Kinematic Enemy AI Bridge (runs strictly under src/server/game/Presentation/).
-- Drives all living non-dummy monsters in Workspace/ActiveEncounter:
--   - Ground-raycasted kinematic XZ steering clamped strictly inside ArenaBridge:GetPlayableBounds().
--   - Halts cleanly on Stun/Suspend (StatusEffectService:IsControlLocked), MotionService lift,
--     CombatState == "Staggered", death, or mid-attack commitment.
--   - Data-driven archetypes: Rusher, Bruiser, Zoner, Disruptor, Boss (with optional OnAiTick escape hatch).
--   - Emits unified TelegraphService ground telegraphs -> resolves via geometric HitboxService:Query
--     or strict-direction LiveHitboxAdapter projectile (DisableSoftAim = true) -> DamagePipeline.
--   - Strictly excludes TrainingDummy / passive test dummies.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local ContentRegistry = require(ReplicatedStorage.Shared.Content.ContentRegistry)
local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)
local ContentTypes = require(ReplicatedStorage.Shared.Types.ContentTypes)

local EntityManager = require(ServerScriptService.Shared.EntityManager)
local PresentationBus = require(ServerScriptService.Shared.PresentationBus)
local Services = require(ServerScriptService.Shared.Services)

local DamagePipeline = require(script.Parent.Parent.Combat.DamagePipeline)
local HitboxService = require(script.Parent.Parent.Combat.HitboxService)
local MotionService = require(script.Parent.Parent.Combat.MotionService)
local StatusEffectService = require(script.Parent.Parent.Combat.StatusEffectService)
local TelegraphService = require(script.Parent.Parent.Combat.TelegraphService)

local AiContextModule = require(script.Parent.AiContext)
local ArenaBridge = require(script.Parent.ArenaBridge)
local WorldBridge = require(script.Parent.WorldBridge)

type EnemyAiPhase = "Idle" | "WindingUp" | "Recovery"

type EnemyAiState = {
	EntityId: string,
	Phase: EnemyAiPhase,
	PhaseEndsAt: number,
	ActiveTelegraphId: string?,
	ActiveAttackId: string?,
	Cooldowns: { [string]: number },
	StrafeClockwise: boolean,
	NextStrafeFlipAt: number,
	MoveDirXZ: Vector3,
	MoveSpeedMult: number,
	FaceDirXZ: Vector3?,
}

local DEFAULT_MOVE_SPEED = 14.0
local DEFAULT_RECOVERY_SECONDS = 0.55
local DEFAULT_WINDUP_SECONDS = 0.50
local DEFAULT_ZONER_PREFERRED_RANGE = 22.0
local DEFAULT_DISRUPTOR_PREFERRED_RANGE = 14.0
local DEFAULT_BRUISER_PREFERRED_RANGE = 7.0
local DEFAULT_RUSHER_PREFERRED_RANGE = 5.5
local DEFAULT_BOSS_PREFERRED_RANGE = 11.0
local WALL_AVOID_DISTANCE = 6.5
local SEPARATION_RADIUS = 5.2
local SEPARATION_WEIGHT = 0.65
local STRAFE_FLIP_MIN = 2.0
local STRAFE_FLIP_MAX = 3.8
local EPSILON = 1e-4

local _initialized = false
local _statesByEntityId: { [string]: EnemyAiState } = {}
local _rng = Random.new()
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

local function isLiving(entity: CombatTypes.Entity): boolean
	return entity.CombatState ~= "Dead" and entity.HP > 0
end

local function isTrainingDummy(entity: CombatTypes.Entity): boolean
	if entity.Tags["TrainingDummy"] == true then
		return true
	end
	local contentId = entity.ContentId
	if contentId ~= nil and string.sub(contentId, 1, 13) == "TrainingDummy" then
		return true
	end
	return false
end

local function flattenXZ(vec: Vector3, fallback: Vector3?): Vector3
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude > EPSILON then
		return flat.Unit
	end
	return fallback or Vector3.new(-1, 0, 0)
end

local function getMonsterDef(entity: CombatTypes.Entity): ContentTypes.MonsterDef?
	local contentId = entity.ContentId
	if contentId == nil or contentId == "" then
		return nil
	end
	if ContentRegistry:GetCategory(contentId) ~= "Monsters" then
		return nil
	end
	local raw = ContentRegistry:GetById(contentId)
	if raw == nil then
		return nil
	end
	return (raw :: unknown) :: ContentTypes.MonsterDef
end

local function getOrCreateState(entityId: string, now: number): EnemyAiState
	local existing = _statesByEntityId[entityId]
	if existing ~= nil then
		return existing
	end
	local created: EnemyAiState = {
		EntityId = entityId,
		Phase = "Idle",
		PhaseEndsAt = 0,
		ActiveTelegraphId = nil,
		ActiveAttackId = nil,
		Cooldowns = {},
		StrafeClockwise = _rng:NextNumber() >= 0.5,
		NextStrafeFlipAt = now + _rng:NextNumber(STRAFE_FLIP_MIN, STRAFE_FLIP_MAX),
		MoveDirXZ = Vector3.zero,
		MoveSpeedMult = 1.0,
		FaceDirXZ = nil,
	}
	_statesByEntityId[entityId] = created
	return created
end

local function resolveAttackDelivery(attack: ContentTypes.MonsterAttackDef): ContentTypes.MonsterAttackDelivery
	if attack.Delivery ~= nil then
		return attack.Delivery
	end
	if attack.Hitbox.Shape == "Projectile" then
		return "Projectile"
	elseif attack.Hitbox.Shape == "Sphere" then
		return "AoE"
	end
	return "Melee"
end

local function resolveAttackTelegraphShape(
	attack: ContentTypes.MonsterAttackDef,
	delivery: ContentTypes.MonsterAttackDelivery
): CombatTypes.TelegraphShape
	if attack.TelegraphShape ~= nil then
		return attack.TelegraphShape
	end
	if delivery == "Projectile" or attack.Hitbox.Shape == "Capsule" or attack.Hitbox.Shape == "Box" then
		return "Line"
	elseif delivery == "AoE" then
		return "Circle"
	end
	return "Cone"
end

local function resolveAttackThreatType(attack: ContentTypes.MonsterAttackDef): CombatTypes.TelegraphThreatType
	if attack.ThreatType ~= nil then
		return attack.ThreatType
	end
	if attack.CanParry == false then
		return "Unparriable"
	end
	return "Parriable"
end

local function resolveAttackWindup(attack: ContentTypes.MonsterAttackDef): number
	return math.max(0.05, attack.Windup or attack.WindupSeconds or DEFAULT_WINDUP_SECONDS)
end

local function resolveAttackRecovery(attack: ContentTypes.MonsterAttackDef): number
	return math.max(0.05, attack.Recovery or DEFAULT_RECOVERY_SECONDS)
end

local function resolveAttackRangeBounds(attack: ContentTypes.MonsterAttackDef): (number, number)
	local minRange = math.max(0, attack.MinRange or 0)
	local maxRange = attack.MaxRange
	if maxRange == nil then
		if attack.Hitbox.Range ~= nil then
			maxRange = attack.Hitbox.Range
		elseif attack.Hitbox.Radius ~= nil then
			local offsetZ = if attack.Hitbox.Offset ~= nil then math.abs(attack.Hitbox.Offset.Position.Z) else 0
			maxRange = attack.Hitbox.Radius + offsetZ
		elseif attack.Hitbox.Size ~= nil then
			local offsetZ = if attack.Hitbox.Offset ~= nil then math.abs(attack.Hitbox.Offset.Position.Z) else 0
			maxRange = attack.Hitbox.Size.Z + offsetZ
		else
			maxRange = 8.0
		end
	end
	return minRange, math.max(minRange + 0.5, maxRange)
end

local function resolvePreferredRange(monsterDef: ContentTypes.MonsterDef?, archetype: string): number
	if monsterDef ~= nil and monsterDef.PreferredRange ~= nil then
		return monsterDef.PreferredRange
	end
	if archetype == "Zoner" then
		return DEFAULT_ZONER_PREFERRED_RANGE
	elseif archetype == "Disruptor" then
		return DEFAULT_DISRUPTOR_PREFERRED_RANGE
	elseif archetype == "Bruiser" then
		return DEFAULT_BRUISER_PREFERRED_RANGE
	elseif archetype == "Boss" then
		return DEFAULT_BOSS_PREFERRED_RANGE
	end
	return DEFAULT_RUSHER_PREFERRED_RANGE
end

local function resolveArchetype(monsterDef: ContentTypes.MonsterDef?): string
	if monsterDef ~= nil and monsterDef.Archetype ~= nil then
		return monsterDef.Archetype
	end
	if monsterDef ~= nil and monsterDef.Tier == "Boss" then
		return "Boss"
	end
	return "Rusher"
end

local function resolveMonsterDamageType(monsterDef: ContentTypes.MonsterDef?): CombatTypes.DamageType
	if monsterDef ~= nil and monsterDef.Element ~= nil and monsterDef.Element ~= "Neutral" then
		return monsterDef.Element :: CombatTypes.DamageType
	end
	return "Physical"
end

local function buildDamagePacket(
	source: CombatTypes.Entity,
	target: CombatTypes.Entity,
	monsterDef: ContentTypes.MonsterDef?,
	attack: ContentTypes.MonsterAttackDef,
	threatType: CombatTypes.TelegraphThreatType
): CombatTypes.DamagePacket
	return {
		Source = source,
		Target = target,
		Amount = math.max(0, attack.Damage),
		DamageType = resolveMonsterDamageType(monsterDef),
		PoiseDamage = math.max(0, attack.PoiseDamage),
		IsCritical = false,
		CanParry = threatType == "Parriable",
		IgnoreShield = false,
		Cancelled = false,
		ActionKind = "MonsterAttack",
		SourceId = attack.AttackId,
		Presentation = attack.Presentation,
		Tags = {
			MonsterAttack = true,
			[threatType] = true,
		},
	}
end

local function isCooldownReady(state: EnemyAiState, moveId: string, now: number): boolean
	return (state.Cooldowns[moveId] or 0) <= now + EPSILON
end

local function pickWeightedAttack(
	state: EnemyAiState,
	attacks: { ContentTypes.MonsterAttackDef },
	distance: number,
	now: number
): ContentTypes.MonsterAttackDef?
	local eligible: { ContentTypes.MonsterAttackDef } = {}
	local totalWeight = 0

	for _, attack in ipairs(attacks) do
		if isCooldownReady(state, attack.AttackId, now) then
			local minRange, maxRange = resolveAttackRangeBounds(attack)
			if distance >= minRange and distance <= maxRange then
				local weight = math.max(0.01, attack.Weight or 1.0)
				totalWeight += weight
				table.insert(eligible, attack)
			end
		end
	end

	if #eligible == 0 then
		return nil
	end
	if #eligible == 1 then
		return eligible[1]
	end

	local roll = _rng:NextNumber(0, totalWeight)
	local accum = 0
	for _, attack in ipairs(eligible) do
		accum += math.max(0.01, attack.Weight or 1.0)
		if roll <= accum then
			return attack
		end
	end
	return eligible[#eligible]
end

local function isActionLocked(entity: CombatTypes.Entity, now: number): boolean
	return not isLiving(entity)
		or entity.CombatState == "Staggered"
		or StatusEffectService:IsControlLocked(entity, now)
		or MotionService:IsLifted(entity)
end

local function startTelegraphAttack(
	entity: CombatTypes.Entity,
	state: EnemyAiState,
	monsterDef: ContentTypes.MonsterDef?,
	attack: ContentTypes.MonsterAttackDef,
	aimDirOrPos: Vector3?,
	targetPosHint: Vector3?,
	now: number
): boolean
	if state.Phase ~= "Idle" or isActionLocked(entity, now) then
		return false
	end

	local delivery = resolveAttackDelivery(attack)
	local telegraphShape = resolveAttackTelegraphShape(attack, delivery)
	local threatType = resolveAttackThreatType(attack)
	local windup = resolveAttackWindup(attack)
	local recovery = resolveAttackRecovery(attack)
	local selfPos = entity.CFrame.Position
	local defaultFacing = flattenXZ(entity.CFrame.LookVector, Vector3.new(-1, 0, 0))

	local aimDir: Vector3 = defaultFacing
	local resolvedCircleCenter: Vector3 = selfPos
	if aimDirOrPos ~= nil then
		-- Treat unit-ish vectors as directions when close to magnitude 1, otherwise treat as world positions.
		if math.abs(aimDirOrPos.Magnitude - 1.0) <= 0.08 and (aimDirOrPos - selfPos).Magnitude > 0.5 then
			aimDir = flattenXZ(aimDirOrPos, defaultFacing)
			resolvedCircleCenter = targetPosHint or (selfPos + aimDir * 6.0)
		else
			aimDir = flattenXZ(aimDirOrPos - selfPos, defaultFacing)
			resolvedCircleCenter = aimDirOrPos
		end
	elseif targetPosHint ~= nil then
		aimDir = flattenXZ(targetPosHint - selfPos, defaultFacing)
		resolvedCircleCenter = targetPosHint
	end

	-- Snap monster facing immediately toward the committed telegraph direction.
	local facedCF = CFrame.lookAt(selfPos, selfPos + aimDir, Vector3.yAxis)
	WorldBridge:SetMonsterKinematicCFrame(entity.Id, facedCF, true)

	local telePos = selfPos
	local teleRadius = attack.Hitbox.Radius or 6.5
	local teleLength = attack.Hitbox.Range or 12.0
	local teleWidth = math.max(1.5, attack.Hitbox.Width or (if attack.Hitbox.Size ~= nil then attack.Hitbox.Size.X else (teleRadius * 2)))
	local teleAngleDeg = attack.Hitbox.AngleDegrees or 75.0

	if telegraphShape == "Circle" then
		local offsetZ = if attack.Hitbox.Offset ~= nil then math.abs(attack.Hitbox.Offset.Position.Z) else 0
		if delivery == "AoE" and attack.Hitbox.Offset == nil and targetPosHint ~= nil then
			local bounds = ArenaBridge:GetPlayableBounds()
			telePos = AiContextModule.ClampToBounds(resolvedCircleCenter, bounds)
		elseif offsetZ > 0.1 then
			telePos = selfPos + aimDir * offsetZ
		else
			telePos = selfPos
		end
		teleRadius = attack.Hitbox.Radius or 7.5
	elseif telegraphShape == "Line" then
		telePos = selfPos
		teleLength = attack.Hitbox.Range or (if attack.Hitbox.Size ~= nil then attack.Hitbox.Size.Z else 12.0)
		if delivery == "Projectile" then
			teleWidth = math.max(2.0, (attack.Hitbox.Radius or 1.6) * 2)
		end
	else
		-- Cone
		telePos = selfPos
		teleLength = attack.Hitbox.Range or 8.0
		teleAngleDeg = attack.Hitbox.AngleDegrees or 75.0
	end

	local capturedTelePos = telePos
	local capturedAimDir = aimDir
	local capturedFaceCF = CFrame.lookAt(selfPos, selfPos + aimDir, Vector3.yAxis)

	state.Phase = "WindingUp"
	state.PhaseEndsAt = now + windup
	state.ActiveAttackId = attack.AttackId
	state.Cooldowns[attack.AttackId] = now + math.max(0.1, attack.Cooldown)
	state.MoveDirXZ = Vector3.zero
	state.FaceDirXZ = aimDir

	if attack.Presentation.AnimKey ~= nil and attack.Presentation.AnimKey ~= "" then
		PresentationBus:Emit("PlayAnim", {
			EntityId = entity.Id,
			TargetId = entity.Id,
			AnimKey = attack.Presentation.AnimKey,
			Duration = windup + recovery,
			FallbackWobble = false,
		})
	end

	local handle = TelegraphService:StartTelegraph(entity, {
		Shape = telegraphShape,
		Position = capturedTelePos,
		Direction = capturedAimDir,
		CFrame = CFrame.lookAt(capturedTelePos, capturedTelePos + capturedAimDir, Vector3.yAxis),
		Radius = teleRadius,
		Length = teleLength,
		Width = teleWidth,
		AngleDeg = teleAngleDeg,
		Duration = windup,
		ThreatType = threatType,
		AttackId = attack.AttackId,

		OnCommit = function(_telegraphId: string)
			state.ActiveTelegraphId = nil
			local commitNow = getNow(nil)
			if isActionLocked(entity, commitNow) then
				state.Phase = "Idle"
				state.ActiveAttackId = nil
				return
			end

			state.Phase = "Recovery"
			state.PhaseEndsAt = commitNow + recovery

			if attack.Presentation.SfxKey ~= nil and attack.Presentation.SfxKey ~= "" then
				PresentationBus:Emit("PlaySfx", {
					SfxKey = attack.Presentation.SfxKey,
					EntityId = entity.Id,
					Position = entity.CFrame.Position,
				})
			end

			if delivery == "Projectile" then
				local projSpec: CombatTypes.HitboxSpec = {
					Shape = "Projectile",
					Radius = attack.Hitbox.Radius or 1.6,
					Range = teleLength,
					ProjectileSpeed = attack.ProjectileSpeed or attack.Hitbox.ProjectileSpeed or 42,
					MaxTargets = attack.Hitbox.MaxTargets or 1,
					Width = attack.Hitbox.Width,
					VisualStyle = attack.Hitbox.VisualStyle or "Orb",
				}
				local launchOrigin = CFrame.lookAt(
					entity.CFrame.Position,
					entity.CFrame.Position + capturedAimDir,
					Vector3.yAxis
				)
				if HitboxService:HasLiveAdapter() then
					HitboxService:LaunchProjectile({
						Source = entity,
						Spec = projSpec,
						Origin = launchOrigin,
						Direction = capturedAimDir,
						DisableSoftAim = true,
						WindupSeconds = 0,
						ProjectileId = attack.AttackId,
						VfxKey = attack.Presentation.VfxKey,
						SfxKey = attack.Presentation.SfxKey,
						OnTargetHit = function(target: CombatTypes.Entity, _hitPos: Vector3)
							if isLiving(target) then
								DamagePipeline:ApplyDamage(
									buildDamagePacket(entity, target, monsterDef, attack, threatType),
									getNow(nil)
								)
							end
						end,
					})
				else
					-- Headless / Edit Mode pure-math fallback matching the telegraphed Line.
					local hits = HitboxService:Query(entity, projSpec, launchOrigin)
					for _, target in ipairs(hits) do
						DamagePipeline:ApplyDamage(
							buildDamagePacket(entity, target, monsterDef, attack, threatType),
							commitNow
						)
					end
				end
			else
				local querySpec: CombatTypes.HitboxSpec
				local queryOrigin: CFrame
				if telegraphShape == "Circle" then
					querySpec = {
						Shape = "Sphere",
						Radius = teleRadius,
						MaxTargets = attack.Hitbox.MaxTargets,
					}
					queryOrigin = CFrame.new(capturedTelePos)
				elseif telegraphShape == "Line" then
					querySpec = {
						Shape = "Box",
						Size = Vector3.new(teleWidth, 8.0, teleLength),
						Offset = CFrame.new(0, 0, -teleLength * 0.5),
						MaxTargets = attack.Hitbox.MaxTargets,
					}
					queryOrigin = CFrame.lookAt(
						entity.CFrame.Position,
						entity.CFrame.Position + capturedAimDir,
						Vector3.yAxis
					)
				else
					querySpec = {
						Shape = "Cone",
						Range = teleLength,
						AngleDegrees = teleAngleDeg,
						MaxTargets = attack.Hitbox.MaxTargets,
					}
					queryOrigin = CFrame.lookAt(
						entity.CFrame.Position,
						entity.CFrame.Position + capturedAimDir,
						Vector3.yAxis
					)
				end

				local hits = HitboxService:Query(entity, querySpec, queryOrigin)
				for _, target in ipairs(hits) do
					DamagePipeline:ApplyDamage(
						buildDamagePacket(entity, target, monsterDef, attack, threatType),
						commitNow
					)
				end
			end

			local _ = capturedFaceCF
		end,

		OnCancel = function(_telegraphId: string, _reason: string)
			state.ActiveTelegraphId = nil
			state.ActiveAttackId = nil
			if state.Phase == "WindingUp" then
				state.Phase = "Idle"
				state.PhaseEndsAt = 0
			end
		end,
	})

	if handle:IsActive() then
		state.ActiveTelegraphId = handle.Id
		return true
	end
	return false
end

local function computeSeparationVector(entity: CombatTypes.Entity, nearbyAllies: { CombatTypes.Entity }): Vector3
	local selfPos = entity.CFrame.Position
	local push = Vector3.zero
	for _, ally in ipairs(nearbyAllies) do
		local allyPos = ally.CFrame.Position
		local delta = Vector3.new(selfPos.X - allyPos.X, 0, selfPos.Z - allyPos.Z)
		local dist = delta.Magnitude
		if dist > 0.01 and dist < SEPARATION_RADIUS then
			local weight = (SEPARATION_RADIUS - dist) / SEPARATION_RADIUS
			push += (delta / dist) * weight
		end
	end
	return push
end

local function buildContextForEntity(
	entity: CombatTypes.Entity,
	state: EnemyAiState,
	monsterDef: ContentTypes.MonsterDef?,
	target: CombatTypes.Entity?,
	flankSlot: Vector3?,
	playableBounds: ContentTypes.PlayableBounds?,
	nearbyAllies: { CombatTypes.Entity },
	now: number
): AiContextModule.AiContext
	local targetPosHint = if target ~= nil then target.CFrame.Position else nil

	return AiContextModule.Build({
		Self = entity,
		Target = target,
		FlankSlot = flankSlot,
		PlayableBounds = playableBounds,
		NearbyAllies = nearbyAllies,
		Now = now,
		Hooks = {
			MoveTo = function(pos: Vector3, speedMult: number?): ()
				local selfPos = entity.CFrame.Position
				local delta = Vector3.new(pos.X - selfPos.X, 0, pos.Z - selfPos.Z)
				if delta.Magnitude > 0.6 then
					state.MoveDirXZ = delta.Unit
					state.MoveSpeedMult = math.max(0, speedMult or 1.0)
				end
			end,

			Strafe = function(centerPos: Vector3, clockwise: boolean, speedMult: number?): ()
				local selfPos = entity.CFrame.Position
				local radial = flattenXZ(centerPos - selfPos, Vector3.new(-1, 0, 0))
				local tangent = if clockwise
					then Vector3.new(-radial.Z, 0, radial.X)
					else Vector3.new(radial.Z, 0, -radial.X)
				state.MoveDirXZ = tangent
				state.MoveSpeedMult = math.max(0, speedMult or 0.9)
				state.FaceDirXZ = radial
			end,

			Face = function(pos: Vector3): ()
				local selfPos = entity.CFrame.Position
				local delta = Vector3.new(pos.X - selfPos.X, 0, pos.Z - selfPos.Z)
				if delta.Magnitude > EPSILON then
					state.FaceDirXZ = delta.Unit
				end
			end,

			TelegraphAttack = function(attackDef: ContentTypes.MonsterAttackDef, aimDirOrPos: Vector3?): boolean
				return startTelegraphAttack(entity, state, monsterDef, attackDef, aimDirOrPos, targetPosHint, now)
			end,

			IsCooldownReady = function(moveId: string): boolean
				return isCooldownReady(state, moveId, now)
			end,

			SetCooldown = function(moveId: string, sec: number): ()
				state.Cooldowns[moveId] = now + math.max(0, sec)
			end,

			GetAbilityContext = function(): CombatTypes.AbilityContext?
				local api = Services.CombatAPI
				if api ~= nil and api.CreateContext ~= nil then
					return api:CreateContext(entity, {
						SourceId = entity.ContentId or entity.Id,
						ActionKind = "MonsterAbility",
						TargetPosition = targetPosHint,
					})
				end
				return nil
			end,
		},
	})
end

local function runDataDrivenArchetype(
	archetype: string,
	monsterDef: ContentTypes.MonsterDef?,
	aiCtx: AiContextModule.AiContext,
	state: EnemyAiState,
	now: number
): ()
	if aiCtx.Target == nil or aiCtx.TargetPosition == nil or aiCtx.IsDead then
		return
	end

	local targetPos = aiCtx.TargetPosition
	local dist = aiCtx.Distance
	local preferredRange = resolvePreferredRange(monsterDef, archetype)

	if now >= state.NextStrafeFlipAt then
		state.StrafeClockwise = not state.StrafeClockwise
		state.NextStrafeFlipAt = now + _rng:NextNumber(STRAFE_FLIP_MIN, STRAFE_FLIP_MAX)
	end

	-- Face target while idling/moving.
	aiCtx:Face(targetPos)

	-- Try weighted ready attack in range (normal mobs NEVER read IsDashing or IsParrying).
	if monsterDef ~= nil and #monsterDef.Attacks > 0 then
		local chosen = pickWeightedAttack(state, monsterDef.Attacks, dist, now)
		if chosen ~= nil then
			local delivery = resolveAttackDelivery(chosen)
			local aimArg = if delivery == "AoE" then targetPos else flattenXZ(targetPos - aiCtx.Position)
			if aiCtx:TelegraphAttack(chosen, aimArg) then
				return
			end
		end
	end

	-- Archetype-specific 360° positioning.
	if archetype == "Rusher" then
		local pressureBonus = if aiCtx.IsChargingM2 or aiCtx.MoveDirection.Magnitude < 0.1 then 1.12 else 1.0
		local goal = if dist > (preferredRange + 2.5) and aiCtx.FlankSlot ~= nil
			then aiCtx.FlankSlot
			else targetPos
		if dist > preferredRange then
			aiCtx:MoveTo(goal, pressureBonus)
		else
			aiCtx:Strafe(targetPos, state.StrafeClockwise, 0.55)
		end
	elseif archetype == "Bruiser" then
		local goal = if dist > (preferredRange + 3.0) and aiCtx.FlankSlot ~= nil
			then aiCtx.FlankSlot
			else targetPos
		if dist > preferredRange then
			aiCtx:MoveTo(goal, 1.0)
		end
	elseif archetype == "Zoner" then
		local retreatThreshold = math.max(6.0, preferredRange - 5.5)
		local chaseThreshold = preferredRange + 4.5
		if dist < retreatThreshold then
			if aiCtx.WallProximity < WALL_AVOID_DISTANCE then
				-- Near arena edge: smoothly strafe sideways along perimeter instead of pinning into walls.
				aiCtx:Strafe(targetPos, state.StrafeClockwise, 0.95)
			else
				local awayDir = flattenXZ(aiCtx.Position - targetPos, Vector3.new(1, 0, 0))
				local retreatPos = aiCtx.Position + awayDir * 8.0
				if aiCtx.PlayableBounds ~= nil then
					retreatPos = AiContextModule.ClampToBounds(retreatPos, aiCtx.PlayableBounds)
				end
				aiCtx:MoveTo(retreatPos, 0.95)
			end
		elseif dist > chaseThreshold then
			aiCtx:MoveTo(targetPos, 0.95)
		else
			aiCtx:Strafe(targetPos, state.StrafeClockwise, 0.6)
		end
	elseif archetype == "Disruptor" then
		if dist > preferredRange + 3.0 then
			aiCtx:MoveTo(aiCtx.FlankSlot or targetPos, 1.0)
		elseif dist < math.max(5.0, preferredRange - 4.5) then
			if aiCtx.WallProximity < WALL_AVOID_DISTANCE then
				aiCtx:Strafe(targetPos, state.StrafeClockwise, 1.0)
			else
				local awayDir = flattenXZ(aiCtx.Position - targetPos, Vector3.new(1, 0, 0))
				local diagonal = (awayDir + Vector3.new(-awayDir.Z, 0, awayDir.X) * (if state.StrafeClockwise then 1 else -1)).Unit
				aiCtx:MoveTo(aiCtx.Position + diagonal * 7.0, 0.95)
			end
		else
			aiCtx:Strafe(targetPos, state.StrafeClockwise, 0.85)
		end
	else
		-- Boss fallback (when OnAiTick absent or returns false)
		if dist > preferredRange then
			aiCtx:MoveTo(targetPos, 1.0)
		else
			aiCtx:Strafe(targetPos, state.StrafeClockwise, 0.45)
		end
	end
end

local EnemyAiBridge = {}

function EnemyAiBridge:Init(): ()
	_initialized = true
end

function EnemyAiBridge:Start(): ()
	EnemyAiBridge:Init()
end

function EnemyAiBridge:SetClock(clockFn: (() -> number)?): ()
	_clockOverride = clockFn
end

function EnemyAiBridge:GetState(entityId: string): EnemyAiState?
	return _statesByEntityId[entityId]
end

function EnemyAiBridge:IsEntityControlled(entityId: string): boolean
	return _statesByEntityId[entityId] ~= nil
end

function EnemyAiBridge:BuildAiContext(
	entity: CombatTypes.Entity,
	now: number?
): AiContextModule.AiContext
	local currentTime = getNow(now)
	local state = getOrCreateState(entity.Id, currentTime)
	local monsterDef = getMonsterDef(entity)
	local target = AiContextModule.FindNearestLivingPlayer(entity)
	local bounds = ArenaBridge:GetPlayableBounds()
	local nearbyAllies = AiContextModule.FindNearbyAllies(entity)

	local flankSlot: Vector3? = nil
	if target ~= nil then
		local packIds: { string } = { entity.Id }
		for _, ally in ipairs(nearbyAllies) do
			if not isTrainingDummy(ally) then
				table.insert(packIds, ally.Id)
			end
		end
		local slots = AiContextModule.ComputeFlankSlots(target.CFrame.Position, packIds, 6.5, bounds)
		flankSlot = slots[entity.Id]
	end

	return buildContextForEntity(entity, state, monsterDef, target, flankSlot, bounds, nearbyAllies, currentTime)
end

function EnemyAiBridge:TriggerAttack(
	entity: CombatTypes.Entity,
	attackDef: ContentTypes.MonsterAttackDef,
	aimDirOrPos: Vector3?,
	now: number?
): boolean
	local currentTime = getNow(now)
	local state = getOrCreateState(entity.Id, currentTime)
	local monsterDef = getMonsterDef(entity)
	local target = AiContextModule.FindNearestLivingPlayer(entity)
	local targetPosHint = if target ~= nil then target.CFrame.Position else nil
	return startTelegraphAttack(entity, state, monsterDef, attackDef, aimDirOrPos, targetPosHint, currentTime)
end

function EnemyAiBridge:Step(dt: number, now: number?): ()
	if not _initialized then
		return
	end
	if dt <= 0 then
		return
	end

	local currentTime = getNow(now)
	local playableBounds = ArenaBridge:GetPlayableBounds()
	local activeMonsters: { CombatTypes.Entity } = {}
	local activeIds: { [string]: boolean } = {}

	for _, entity in ipairs(EntityManager:GetAllEntities()) do
		if entity.Kind == "Monster" and not isTrainingDummy(entity) and isLiving(entity) then
			table.insert(activeMonsters, entity)
			activeIds[entity.Id] = true
		end
	end

	-- Prune dead or despawned monster AI states.
	for entityId in pairs(_statesByEntityId) do
		if not activeIds[entityId] then
			_statesByEntityId[entityId] = nil
		end
	end

	if #activeMonsters == 0 then
		return
	end

	-- Pre-compute 360° radial flank slots per target so packs surround cleanly instead of stacking.
	local flankGroups: { [string]: { TargetPos: Vector3, AllyIds: { string } } } = {}
	local targetByMonsterId: { [string]: CombatTypes.Entity? } = {}

	for _, monster in ipairs(activeMonsters) do
		local target = AiContextModule.FindNearestLivingPlayer(monster)
		targetByMonsterId[monster.Id] = target
		if target ~= nil then
			local grp = flankGroups[target.Id]
			if grp == nil then
				grp = {
					TargetPos = target.CFrame.Position,
					AllyIds = {},
				}
				flankGroups[target.Id] = grp
			end
			table.insert(grp.AllyIds, monster.Id)
		end
	end

	local flankSlotByMonsterId: { [string]: Vector3 } = {}
	for _, grp in pairs(flankGroups) do
		local slots = AiContextModule.ComputeFlankSlots(grp.TargetPos, grp.AllyIds, 6.5, playableBounds)
		for allyId, slotPos in pairs(slots) do
			flankSlotByMonsterId[allyId] = slotPos
		end
	end

	for _, monster in ipairs(activeMonsters) do
		local state = getOrCreateState(monster.Id, currentTime)
		local monsterDef = getMonsterDef(monster)

		-- Reset per-tick steering commands.
		state.MoveDirXZ = Vector3.zero
		state.MoveSpeedMult = 1.0
		state.FaceDirXZ = nil

		-- Cancel active telegraph and halt completely on Stagger, Stun, Suspend, or Lift.
		if isActionLocked(monster, currentTime) then
			if state.ActiveTelegraphId ~= nil then
				TelegraphService:CancelTelegraph(state.ActiveTelegraphId, "ControlLocked")
				state.ActiveTelegraphId = nil
			end
			if state.Phase == "WindingUp" then
				state.Phase = "Idle"
				state.ActiveAttackId = nil
			end
			continue
		end

		-- Recovery window timer completion.
		if state.Phase == "Recovery" then
			if currentTime >= state.PhaseEndsAt - EPSILON then
				state.Phase = "Idle"
				state.ActiveAttackId = nil
			else
				continue
			end
		end

		-- Hold position during windup commitment.
		if state.Phase == "WindingUp" then
			if state.ActiveTelegraphId == nil and currentTime >= state.PhaseEndsAt - EPSILON then
				state.Phase = "Idle"
				state.ActiveAttackId = nil
			end
			continue
		end

		local target = targetByMonsterId[monster.Id]
		local nearbyAllies = AiContextModule.FindNearbyAllies(monster)
		local aiCtx = buildContextForEntity(
			monster,
			state,
			monsterDef,
			target,
			flankSlotByMonsterId[monster.Id],
			playableBounds,
			nearbyAllies,
			currentTime
		)

		local archetype = resolveArchetype(monsterDef)
		local handledByCustomBoss = false
		if archetype == "Boss" and monsterDef ~= nil and monsterDef.OnAiTick ~= nil then
			handledByCustomBoss = monsterDef.OnAiTick(aiCtx) == true
		end
		if not handledByCustomBoss then
			runDataDrivenArchetype(archetype, monsterDef, aiCtx, state, currentTime)
		end

		-- If the AI started a telegraph this tick, stop steering immediately to respect commitment.
		if state.Phase ~= "Idle" then
			continue
		end

		-- Apply kinematic movement + subtle ally separation clamped strictly inside PlayableBounds.
		local baseMoveSpeed = if monsterDef ~= nil then monsterDef.MoveSpeed else DEFAULT_MOVE_SPEED
		local statMoveSpeed = monster.Stats:Get("MoveSpeed", currentTime)
		local effectiveSpeed = if statMoveSpeed > 0 then statMoveSpeed else baseMoveSpeed
		local statusSpeedMult = StatusEffectService:GetMoveSpeedMultiplier(monster, currentTime)
		effectiveSpeed *= state.MoveSpeedMult * statusSpeedMult

		local moveVec = state.MoveDirXZ
		if moveVec.Magnitude > EPSILON then
			local sep = computeSeparationVector(monster, nearbyAllies)
			if sep.Magnitude > EPSILON then
				moveVec = flattenXZ(moveVec + sep * SEPARATION_WEIGHT, moveVec)
			end
		end

		local currentPos = monster.CFrame.Position
		local nextPos = currentPos
		if moveVec.Magnitude > EPSILON and effectiveSpeed > 0.05 then
			local candidatePos = currentPos + moveVec * (effectiveSpeed * dt)
			nextPos = AiContextModule.ClampToBounds(candidatePos, playableBounds)
		end

		local faceDir = state.FaceDirXZ or (if moveVec.Magnitude > EPSILON then moveVec else flattenXZ(monster.CFrame.LookVector))
		local nextCF = CFrame.lookAt(nextPos, nextPos + faceDir, Vector3.yAxis)
		if (nextPos - currentPos).Magnitude > 1e-4 or faceDir:Dot(flattenXZ(monster.CFrame.LookVector)) < 0.999 then
			WorldBridge:SetMonsterKinematicCFrame(monster.Id, nextCF, true)
		end
	end
end

function EnemyAiBridge:Tick(dt: number, now: number?): ()
	EnemyAiBridge:Step(dt, now)
end

function EnemyAiBridge:Reset(): ()
	table.clear(_statesByEntityId)
	_clockOverride = nil
	_initialized = false
end

return EnemyAiBridge
