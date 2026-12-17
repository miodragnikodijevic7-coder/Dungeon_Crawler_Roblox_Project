--!strict

-- Animation timing abstraction layer.
-- Reads step durations from ComboStepDef today, while exposing override and custom provider
-- hooks so live AnimationTrack lengths and keyframe markers plug in later with zero refactor.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local CombatTypes = require(ReplicatedStorage.Shared.Types.CombatTypes)

export type TimingSpec = {
	WindupSeconds: number,
	ActiveSeconds: number,
	RecoverySeconds: number,
}

export type TimingWindow = {
	WindupSeconds: number,
	ActiveSeconds: number,
	RecoverySeconds: number,
	TotalSeconds: number,
	Source: "ComboStepDef" | "KeyOverride" | "CustomProvider",
}

export type TimingResolver = (animKey: string?, stepDef: CombatTypes.ComboStepDef?) -> TimingSpec?

local DEFAULT_WINDUP = 0.15
local DEFAULT_ACTIVE = 0.10
local DEFAULT_RECOVERY = 0.20

local _overridesByAnimKey: { [string]: TimingSpec } = {}
local _customProvider: TimingResolver? = nil

local function buildWindow(
	spec: TimingSpec,
	source: "ComboStepDef" | "KeyOverride" | "CustomProvider",
	recoveryScale: number?
): TimingWindow
	local windup = math.max(0, spec.WindupSeconds)
	local active = math.max(0, spec.ActiveSeconds)
	local scale = if recoveryScale ~= nil then math.clamp(recoveryScale, 0.1, 5.0) else 1.0
	local recovery = math.max(0, spec.RecoverySeconds * scale)
	return {
		WindupSeconds = windup,
		ActiveSeconds = active,
		RecoverySeconds = recovery,
		TotalSeconds = windup + active + recovery,
		Source = source,
	}
end

local AnimationTimingProvider = {}

function AnimationTimingProvider:SetProvider(resolver: TimingResolver?): ()
	_customProvider = resolver
end

function AnimationTimingProvider:RegisterOverride(animKey: string, timing: TimingSpec): ()
	assert(typeof(animKey) == "string" and animKey ~= "", "animKey must be a non-empty string")
	_overridesByAnimKey[animKey] = {
		WindupSeconds = math.max(0, timing.WindupSeconds),
		ActiveSeconds = math.max(0, timing.ActiveSeconds),
		RecoverySeconds = math.max(0, timing.RecoverySeconds),
	}
end

function AnimationTimingProvider:ClearOverride(animKey: string): ()
	_overridesByAnimKey[animKey] = nil
end

function AnimationTimingProvider:GetStepTiming(
	stepDef: CombatTypes.ComboStepDef,
	recoveryScale: number?
): TimingWindow
	local animKey = stepDef.Presentation.AnimKey

	if _customProvider ~= nil then
		local resolved = _customProvider(animKey, stepDef)
		if resolved ~= nil then
			return buildWindow(resolved, "CustomProvider", recoveryScale)
		end
	end

	if animKey ~= nil then
		local override = _overridesByAnimKey[animKey]
		if override ~= nil then
			return buildWindow(override, "KeyOverride", recoveryScale)
		end
	end

	return buildWindow({
		WindupSeconds = stepDef.WindupSeconds,
		ActiveSeconds = stepDef.ActiveSeconds,
		RecoverySeconds = stepDef.RecoverySeconds,
	}, "ComboStepDef", recoveryScale)
end

function AnimationTimingProvider:GetTimingByAnimKey(
	animKey: string?,
	fallback: TimingSpec?,
	recoveryScale: number?
): TimingWindow
	if _customProvider ~= nil then
		local resolved = _customProvider(animKey, nil)
		if resolved ~= nil then
			return buildWindow(resolved, "CustomProvider", recoveryScale)
		end
	end

	if animKey ~= nil then
		local override = _overridesByAnimKey[animKey]
		if override ~= nil then
			return buildWindow(override, "KeyOverride", recoveryScale)
		end
	end

	local spec: TimingSpec = if fallback ~= nil
		then fallback
		else {
			WindupSeconds = DEFAULT_WINDUP,
			ActiveSeconds = DEFAULT_ACTIVE,
			RecoverySeconds = DEFAULT_RECOVERY,
		}

	return buildWindow(spec, "ComboStepDef", recoveryScale)
end

function AnimationTimingProvider:Reset(): ()
	table.clear(_overridesByAnimKey)
	_customProvider = nil
end

return AnimationTimingProvider
