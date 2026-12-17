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
export type CombatState = "Idle" | "Attacking" | "Dashing" | "Parrying" | "Casting" | "Staggered" | "Dead"
export type DamageType = "Physical" | "Aether" | "Fire" | "Water" | "Earth" | "Air" | "Spirit" | "True"
export type HitboxShape = "Box" | "Sphere" | "Cone" | "Capsule" | "Projectile"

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
	SpendMana: (self: CombatAPI, entity: Entity, amount: number) -> boolean,
	AddMana: (self: CombatAPI, entity: Entity, amount: number) -> number,
	AddShield: (self: CombatAPI, entity: Entity, amount: number, duration: number?) -> number,
	Heal: (self: CombatAPI, entity: Entity, amount: number) -> (number, number),
	SetCooldownReduction: (self: CombatAPI, entity: Entity, cdr: number) -> (),
	TrimCooldowns: (self: CombatAPI, entity: Entity, prefix: string?, seconds: number) -> (),
	ApplyTempStatMod: (self: CombatAPI, entity: Entity, mod: TempStatModSpec) -> string,
}

return table.freeze({})
