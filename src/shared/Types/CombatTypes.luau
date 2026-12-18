--!strict

-- Frozen combat, entity, EventBus contract, StatCalculator contract, and CombatAPI types.
-- Layer 1: depends only on RunTypes.

local RunTypes = require(script.Parent.RunTypes)

export type PresentationKeys = {
	AnimKey: string?,
	VfxKey: string?,
	SfxKey: string?,
}

export type DisconnectHandle = {
	Disconnect: (self: DisconnectHandle?) -> (),
	IsConnected: (self: DisconnectHandle?) -> boolean,
}

export type ModifyHookName =
	"ModifyM1"
	| "ModifyM2"
	| "ModifyCritical"
	| "ModifyDash"
	| "ModifyParry"
	| "ModifyScrollCast"
	| "ModifyDamageOutgoing"
	| "ModifyDamageIncoming"
	| "ModifyCampfireOptions"
	| "ModifyCanLearnScroll"

export type OnHookName =
	"OnM1Start"
	| "OnHit"
	| "OnCritical"
	| "OnM2Cast"
	| "OnDashStart"
	| "OnDashEnd"
	| "OnParrySuccess"
	| "OnParryFail"
	| "OnScrollCast"
	| "OnTakeDamage"
	| "OnShieldBreak"
	| "OnKill"
	| "OnEncounterStart"
	| "OnEncounterClear"
	| "OnCampfireEnter"

export type ModifyChannel<T> = {
	Subscribe: (
		self: ModifyChannel<T>,
		callback: (context: T) -> (),
		priority: number?,
		isSpiritOverride: boolean?
	) -> DisconnectHandle,
	Run: (self: ModifyChannel<T>, context: T) -> T,
	Clear: (self: ModifyChannel<T>) -> (),
	Count: (self: ModifyChannel<T>) -> number,
}

export type OnChannel<T> = {
	Subscribe: (self: OnChannel<T>, callback: (payload: T) -> (), priority: number?) -> DisconnectHandle,
	Emit: (self: OnChannel<T>, payload: T) -> (),
	Clear: (self: OnChannel<T>) -> (),
	Count: (self: OnChannel<T>) -> number,
}

export type StatModLayer = "Flat" | "Mult" | "Override"

export type StatModifier = {
	Id: string,
	Stat: string,
	Layer: StatModLayer,
	Value: number,
	Priority: number?,
	ExpiresAt: number?,
	Source: string?,
}

export type TempStatModSpec = {
	Id: string?,
	Stat: string,
	Layer: StatModLayer,
	Value: number,
	Duration: number,
	Priority: number?,
	Source: string?,
}

export type StatContainer = {
	SetBase: (self: StatContainer, stat: string, value: number) -> (),
	GetBase: (self: StatContainer, stat: string) -> number,
	AddModifier: (self: StatContainer, modifier: StatModifier) -> string,
	RemoveModifier: (self: StatContainer, modifierId: string) -> boolean,
	RemoveBySource: (self: StatContainer, source: string) -> number,
	PruneExpired: (self: StatContainer, now: number?) -> number,
	Get: (self: StatContainer, stat: string, now: number?) -> number,
	Snapshot: (self: StatContainer, now: number?) -> { [string]: number },
}

export type EntityKind = "Player" | "Monster"
export type Team = "Players" | "Enemies" | "Neutral"
export type CombatState = "Idle" | "Attacking" | "Charging" | "Dashing" | "Parrying" | "Casting" | "Staggered" | "Dead"
export type ActiveHand = "Right" | "Left" | "Both"
export type WieldMode = "Single" | "Dual"
export type ChargeInterruptPolicy = "AnyHit" | "PoiseBreakOnly" | "Uninterruptible"
export type ProjectileVisualStyle = "Bolt" | "Orb" | "Lance" | "AirSlash"
export type DamageType = "Physical" | "Aether" | "Fire" | "Water" | "Earth" | "Air" | "Spirit" | "True"
export type HitboxShape = "Box" | "Sphere" | "Cone" | "Capsule" | "Projectile"
export type TelegraphShape = "Circle" | "Line" | "Cone"
export type TelegraphThreatType = "Parriable" | "Unparriable"

export type TelegraphSpec = {
	Shape: TelegraphShape,
	CFrame: CFrame?,
	Position: Vector3?,
	Direction: Vector3?,
	Radius: number?,
	Length: number?,
	Width: number?,
	AngleDeg: number?,
	Duration: number,
	ThreatType: TelegraphThreatType,
	AttackId: string?,
	EncounterId: string?,
	OnCommit: ((telegraphId: string) -> ())?,
	OnCancel: ((telegraphId: string, reason: string) -> ())?,
}

export type TelegraphHandle = {
	Id: string,
	Cancel: (self: TelegraphHandle, reason: string?) -> boolean,
	IsActive: (self: TelegraphHandle) -> boolean,
}

export type HitboxSpec = {
	Shape: HitboxShape,
	Size: Vector3?,
	Radius: number?,
	Range: number?,
	AngleDegrees: number?,
	ProjectileSpeed: number?,
	Offset: CFrame?,
	MaxTargets: number?,
	IncludeAllies: boolean?,
	PierceEnemies: boolean?,
	PierceWalls: boolean?,
	LifetimeSeconds: number?,
	FadeStartSeconds: number?,
	VisualStyle: ProjectileVisualStyle?,
	Width: number?,
}

export type ProjectileLaunchRequest = {
	Source: Entity,
	Spec: HitboxSpec,
	Origin: CFrame?,
	Direction: Vector3?,
	DisableSoftAim: boolean?,
	TargetPosition: Vector3?,
	WindupSeconds: number?,
	ProjectileId: string?,
	VfxKey: string?,
	SfxKey: string?,
	PierceEnemies: boolean?,
	PierceWalls: boolean?,
	LifetimeSeconds: number?,
	FadeStartSeconds: number?,
	VisualStyle: ProjectileVisualStyle?,
	Width: number?,
	OnLaunch: (() -> ())?,
	OnTargetHit: (target: Entity, hitPosition: Vector3) -> (),
	OnComplete: ((cancelled: boolean) -> ())?,
}

export type DeclarativeProjectileSpec = {
	Source: Entity?,
	Spec: HitboxSpec,
	Origin: CFrame?,
	TargetPosition: Vector3?,
	WindupSeconds: number?,
	ProjectileId: string?,
	VfxKey: string?,
	SfxKey: string?,
	PierceEnemies: boolean?,
	PierceWalls: boolean?,
	LifetimeSeconds: number?,
	FadeStartSeconds: number?,
	VisualStyle: ProjectileVisualStyle?,
	Width: number?,
	OnLaunch: (() -> ())?,
	OnTargetHit: ((target: Entity, hitPosition: Vector3) -> ())?,
	OnComplete: ((cancelled: boolean) -> ())?,
}

export type StatusEffectId =
	"Stun"
	| "Root"
	| "Silence"
	| "Suspend"
	| "Slow"
	| "Burn"
	| "Poison"
	| "HyperArmor"
	| "Invulnerable"

export type StatusEffectOpts = {
	Source: Entity?,
	SourceEntityId: string?,
	SourceId: string?,
	Stacks: number?,
	MaxStacks: number?,
	RefreshDuration: boolean?,
	SlowPercent: number?,
	SpeedMult: number?,
	TickInterval: number?,
	TickDamage: number?,
	Element: DamageType?,
	Presentation: PresentationKeys?,
	Tags: { [string]: boolean }?,
}

export type VfxCueType = "Burst" | "Ring" | "Swap" | "Beam" | string

export type VfxCueSpec = {
	CueType: VfxCueType,
	Radius: number?,
	Duration: number?,
	Width: number?,
	Color: Color3?,
	Element: string?,
	Ring: boolean?,
	RingRadius: number?,
	RingColor: Color3?,
	RingElement: string?,
	Anchor: ("Caster" | "Target" | "ResolvedTarget")?,
	Offset: Vector3?,
	SfxKey: string?,
}

export type VfxCuePayload = {
	CueType: VfxCueType?,
	Position: Vector3?,
	FromPos: Vector3?,
	ToPos: Vector3?,
	FromEntityId: string?,
	ToEntityId: string?,
	EntityId: string?,
	EntityAId: string?,
	EntityBId: string?,
	SourceId: string?,
	ScrollId: string?,
	WeaponId: string?,
	Radius: number?,
	RingRadius: number?,
	Width: number?,
	Duration: number?,
	Scale: number?,
	Color: Color3?,
	RingColor: Color3?,
	Element: string?,
	RingElement: string?,
	Ring: boolean?,
	Direction: Vector3?,
	Offset: Vector3?,
	Range: number?,
	VfxKey: string?,
	SfxKey: string?,
}

export type EntityQueryFilter = {
	Team: ("Enemies" | "Allies" | "Any")?,
	RequiredTags: { string }?,
	ExcludedTags: { string }?,
	Origin: Vector3?,
	Direction: Vector3?,
	Radius: number?,
	ConeOrigin: CFrame?,
	ConeAngleDeg: number?,
	IncludeSelf: boolean?,
	IncludeDead: boolean?,
	SortBy: ("Closest" | "Furthest" | "LowestHpRatio")?,
	MaxCount: number?,
}

export type ForwardTargetOpts = {
	Origin: CFrame?,
	Direction: Vector3?,
	CorridorHalfWidth: number?,
	ConeAngleDeg: number?,
	IncludeAllies: boolean?,
	RequiredTags: { string }?,
	ExcludedTags: { string }?,
	FallbackPosition: Vector3?,
}

export type AbilityDamageOpts = {
	Amount: number?,
	BaseDamage: number?,
	AttackPowerScale: number?,
	PowerMult: number?,
	DamageType: DamageType?,
	Element: DamageType?,
	PoiseDamage: number?,
	IsCritical: boolean?,
	CanParry: boolean?,
	IgnoreShield: boolean?,
	ActionKind: string?,
	SourceId: string?,
	Presentation: PresentationKeys?,
	Tags: { [string]: boolean }?,
}

export type SafeMoveOpts = {
	AllowAirborne: boolean?,
	PreserveRotation: boolean?,
	ZeroVelocity: boolean?,
	ClampToArena: boolean?,
}

export type SwapCueOpts = {
	Color: Color3?,
	Element: string?,
	Duration: number?,
	SfxKey: string?,
}

export type PlayAnimOpts = {
	Duration: number?,
	TotalSeconds: number?,
	Speed: number?,
	AttackSpeed: number?,
	Looped: boolean?,
	FallbackWobble: boolean?,
}

export type AbilityContextMeta = {
	SourceId: string?,
	ActionKind: string?,
	Element: DamageType?,
	PowerMult: number?,
	TargetPosition: Vector3?,
	EncounterId: string?,
	Presentation: PresentationKeys?,
	Tags: { [string]: boolean }?,
}

export type TimerHandle = {
	Cancel: (self: TimerHandle) -> (),
	IsActive: (self: TimerHandle) -> boolean,
}

export type AbilityContext = {
	Source: Entity,
	API: CombatAPI,
	SourceId: string?,
	ActionKind: string?,
	Element: DamageType?,
	PowerMult: number,
	TargetPosition: Vector3?,
	EncounterId: string?,
	GetEntities: (self: AbilityContext, filter: EntityQueryFilter?) -> { Entity },
	ResolveForwardTargetPosition: (
		self: AbilityContext,
		range: number,
		opts: ForwardTargetOpts?
	) -> (Vector3, Entity?),
	DealDamage: (self: AbilityContext, target: Entity, opts: AbilityDamageOpts) -> DamageResult,
	QueryHitbox: (self: AbilityContext, spec: HitboxSpec, origin: CFrame?) -> { Entity },
	LaunchProjectile: (self: AbilityContext, request: ProjectileLaunchRequest) -> boolean,
	ApplyStatus: (
		self: AbilityContext,
		target: Entity,
		statusId: StatusEffectId,
		duration: number,
		opts: StatusEffectOpts?
	) -> (boolean, string?),
	GetCFrame: (self: AbilityContext, entity: Entity?) -> CFrame,
	SafeMove: (
		self: AbilityContext,
		entity: Entity,
		targetCFrame: CFrame,
		opts: SafeMoveOpts?
	) -> (boolean, CFrame),
	Swap: (self: AbilityContext, entityA: Entity, entityB: Entity, cueOpts: SwapCueOpts?) -> boolean,
	ApplyImpulse: (
		self: AbilityContext,
		entity: Entity,
		velocityVector: Vector3,
		durationSeconds: number?
	) -> boolean,
	Lift: (
		self: AbilityContext,
		entity: Entity,
		heightOffset: number,
		durationSeconds: number
	) -> (boolean, string?),
	ReleaseLift: (self: AbilityContext, entity: Entity, slamFloor: boolean?) -> boolean,
	StepLunge: (
		self: AbilityContext,
		entity: Entity,
		directionXZ: Vector3?,
		speed: number?,
		durationSeconds: number?
	) -> boolean,
	Delay: (self: AbilityContext, seconds: number, fn: () -> ()) -> TimerHandle,
	Every: (self: AbilityContext, interval: number, duration: number, fn: () -> ()) -> TimerHandle,
	PlayAnim: (self: AbilityContext, targetEntity: Entity, animKey: string, opts: PlayAnimOpts?) -> (),
	EmitCue: (self: AbilityContext, cueType: VfxCueType, payload: VfxCuePayload) -> (),
	PlaySfx: (self: AbilityContext, sfxKey: string, position: Vector3?, entityId: string?) -> (),
	StartTelegraph: ((self: AbilityContext, spec: TelegraphSpec) -> TelegraphHandle)?,
	CancelTelegraphs: ((self: AbilityContext, reason: string?) -> number)?,
	CancelTimers: (self: AbilityContext) -> (),
}

export type ComboStepDef = {
	StepIndex: number,
	DamageMult: number,
	WindupSeconds: number,
	ActiveSeconds: number,
	RecoverySeconds: number,
	Hitbox: HitboxSpec,
	ManaGain: number?,
	PoiseDamage: number?,
	ActiveHand: ActiveHand?,
	StepImpulse: number?,
	StepDuration: number?,
	Presentation: PresentationKeys,
}

export type EquippedRefs = {
	WeaponId: string?,
	ClassId: string?,
	RaceId: string?,
	RuneIds: { string },
	RuneTiers: { [string]: number },
	ScrollIds: { string },
	ScrollTiers: { [string]: number },
}

export type Entity = {
	Id: string,
	Kind: EntityKind,
	Team: Team,
	UserId: number?,
	Player: Player?,
	ContentId: string?,
	HP: number,
	MaxHP: number,
	Shield: number,
	Mana: number,
	MaxMana: number,
	Poise: number,
	MaxPoise: number,
	CFrame: CFrame,
	CombatState: CombatState,
	LastCombatTime: number,
	ComboStep: number,
	LastAttackTime: number,
	CooldownReduction: number,
	Cooldowns: { [string]: number },
	Equipped: EquippedRefs,
	Stats: StatContainer,
	Bus: EventBus,
	Tags: { [string]: boolean },
}

export type ActionContext = {
	Source: Entity,
	ActionKind: "M1" | "M2" | "Critical",
	WeaponId: string?,
	ComboStep: number,
	RequiredComboSteps: number?,
	DamageMult: number,
	PoiseDamage: number?,
	IsCritical: boolean?,
	ManaCost: number,
	Cooldown: number,
	WindupSeconds: number,
	Hitbox: HitboxSpec?,
	ExtraHits: number,
	Cancelled: boolean,
	Presentation: PresentationKeys,
	Tags: { [string]: boolean },
}

export type DamagePacket = {
	Source: Entity?,
	Target: Entity,
	Amount: number,
	DamageType: DamageType,
	PoiseDamage: number,
	IsCritical: boolean,
	CanParry: boolean,
	IgnoreShield: boolean,
	Cancelled: boolean,
	ActionKind: string?,
	SourceId: string?,
	Presentation: PresentationKeys,
	Tags: { [string]: boolean },
}

export type DamageResult = {
	Applied: boolean,
	FinalDamage: number,
	ShieldAbsorbed: number,
	HpDamage: number,
	ShieldBroken: boolean,
	WasParried: boolean,
	WasDodged: boolean?,
	TargetKilled: boolean,
}

export type DashContext = {
	Entity: Entity,
	Direction: Vector3,
	Distance: number,
	IFrameSeconds: number,
	Cooldown: number,
	ManaCost: number,
	IsBlink: boolean,
	DashMode: string?,
	Cancelled: boolean,
	Presentation: PresentationKeys,
	Tags: { [string]: boolean },
}

export type ParryContext = {
	Defender: Entity,
	Attacker: Entity?,
	IncomingPacket: DamagePacket?,
	WindowSeconds: number,
	PerfectWindowSeconds: number,
	IsPerfect: boolean,
	ManaGain: number,
	ShieldGain: number,
	CounterDamageMult: number,
	ReflectPoiseDamage: number,
	Succeeded: boolean,
	Cancelled: boolean,
	Presentation: PresentationKeys,
	Tags: { [string]: boolean },
}

export type ScrollCastContext = {
	Caster: Entity,
	ScrollId: string,
	ScrollClassPool: { string }?,
	ScrollTier: number?,
	SlotIndex: number?,
	ManaCost: number,
	Cooldown: number,
	PowerMult: number,
	TargetPosition: Vector3?,
	Ctx: AbilityContext?,
	Cancelled: boolean,
	Presentation: PresentationKeys,
	Tags: { [string]: boolean },
}

export type CampfireOptionsContext = {
	Entity: Entity?,
	ActIndex: number,
	CampfireIndex: number,
	ParticipantUserIds: { number },
	Options: { RunTypes.CampfireOption },
}

export type CanLearnScrollContext = {
	Entity: Entity,
	ScrollId: string,
	ScrollClassPool: { string },
	CurrentScrollCount: number,
	MaxScrollSlots: number,
	Allowed: boolean,
	Reason: string?,
}

export type HitEvent = {
	Source: Entity,
	Target: Entity,
	Packet: DamagePacket,
	Result: DamageResult,
}

export type TakeDamageEvent = {
	Source: Entity?,
	Target: Entity,
	Packet: DamagePacket,
	Result: DamageResult,
}

export type ShieldBreakEvent = {
	Source: Entity?,
	Target: Entity,
	OverflowDamage: number,
}

export type KillEvent = {
	Killer: Entity?,
	Victim: Entity,
	Packet: DamagePacket?,
}

export type EncounterEvent = {
	EncounterId: string,
	ActId: string,
	NodeId: string,
	PlaceType: RunTypes.PlaceType,
	ParticipantUserIds: { number },
}

export type CampfireEnterEvent = {
	ActIndex: number,
	CampfireIndex: number,
	NodeId: string,
	ParticipantUserIds: { number },
	Options: { RunTypes.CampfireOption },
}

export type EventBus = {
	-- Phase 1: Modify* (mutable context, ascending Priority, Spirit overrides last)
	ModifyM1: ModifyChannel<ActionContext>,
	ModifyM2: ModifyChannel<ActionContext>,
	ModifyCritical: ModifyChannel<ActionContext>,
	ModifyDash: ModifyChannel<DashContext>,
	ModifyParry: ModifyChannel<ParryContext>,
	ModifyScrollCast: ModifyChannel<ScrollCastContext>,
	ModifyDamageOutgoing: ModifyChannel<DamagePacket>,
	ModifyDamageIncoming: ModifyChannel<DamagePacket>,
	ModifyCampfireOptions: ModifyChannel<CampfireOptionsContext>,
	ModifyCanLearnScroll: ModifyChannel<CanLearnScrollContext>,

	-- Phase 2: On* (post-resolution notifications)
	OnM1Start: OnChannel<ActionContext>,
	OnHit: OnChannel<HitEvent>,
	OnCritical: OnChannel<ActionContext>,
	OnM2Cast: OnChannel<ActionContext>,
	OnDashStart: OnChannel<DashContext>,
	OnDashEnd: OnChannel<DashContext>,
	OnParrySuccess: OnChannel<ParryContext>,
	OnParryFail: OnChannel<ParryContext>,
	OnScrollCast: OnChannel<ScrollCastContext>,
	OnTakeDamage: OnChannel<TakeDamageEvent>,
	OnShieldBreak: OnChannel<ShieldBreakEvent>,
	OnKill: OnChannel<KillEvent>,
	OnEncounterStart: OnChannel<EncounterEvent>,
	OnEncounterClear: OnChannel<EncounterEvent>,
	OnCampfireEnter: OnChannel<CampfireEnterEvent>,

	ClearAll: (self: EventBus) -> (),
}

export type CombatAPI = {
	ApplyDamage: (self: CombatAPI, packet: DamagePacket) -> DamageResult,
	QueryHitbox: (self: CombatAPI, source: Entity, spec: HitboxSpec, origin: CFrame?) -> { Entity },
	LaunchProjectile: ((self: CombatAPI, request: ProjectileLaunchRequest) -> boolean)?,
	CreateContext: ((self: CombatAPI, source: Entity, meta: AbilityContextMeta?) -> AbilityContext)?,
	SpendMana: (self: CombatAPI, entity: Entity, amount: number) -> boolean,
	AddMana: (self: CombatAPI, entity: Entity, amount: number) -> number,
	AddShield: (self: CombatAPI, entity: Entity, amount: number, duration: number?) -> number,
	Heal: (self: CombatAPI, entity: Entity, amount: number) -> (number, number),
	SetCooldownReduction: (self: CombatAPI, entity: Entity, cdr: number) -> (),
	TrimCooldowns: (self: CombatAPI, entity: Entity, prefix: string?, seconds: number) -> (),
	ApplyTempStatMod: (self: CombatAPI, entity: Entity, mod: TempStatModSpec) -> string,
}

return table.freeze({})
