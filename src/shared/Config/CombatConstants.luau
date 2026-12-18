--!strict

-- Frozen combat, pacing, and extraction constants shared across Lobby and Game places.

local CombatConstants = table.freeze({
	Defaults = table.freeze({
		MaxHP = 100,
		MaxMana = 100,
		MaxPoise = 100,
		MoveSpeed = 16,
		AttackPower = 10,
	}),

	Mana = table.freeze({
		GainOnHit = 12,
		GainOnParry = 25,
		OocRegenDelaySeconds = 4.0,
		OocRegenPerSecond = 15.0,
	}),

	Parry = table.freeze({
		WindowSeconds = 0.25,
		PerfectWindowSeconds = 0.12,
		CooldownSeconds = 0.60,
		FailLockoutSeconds = 0.35,
		PoiseDamageOnParry = 40,
	}),

	Combo = table.freeze({
		ResetTimeoutSeconds = 1.5,
	}),

	Dash = table.freeze({
		CooldownSeconds = 1.2,
		IFrameSeconds = 0.22,
		Distance = 10.8, -- ~23% tighter than 14 studs for controlled, non-volatile dashes
		DurationSeconds = 0.22,
		AttackCancelRatio = 0.50, -- Final 50% of dash can cancel cleanly into attacks/scrolls
	}),

	ActPacing = table.freeze({
		EncountersPerCampfire = 4,
		CampfiresBeforeBoss = 5,
		RuneInterval = table.freeze({
			Min = 4,
			Max = 5,
		}),
	}),

	Extraction = table.freeze({
		Safe = 1.0,
		DescendMult = 1.75,
		Act2DefeatKeep = 0.40,
	}),

	MaxScrollSlots = 2,
})

return CombatConstants
