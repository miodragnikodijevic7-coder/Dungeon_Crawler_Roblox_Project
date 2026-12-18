--!strict

-- Client SFX Router listening to Remotes.PresentationEvent.
-- Registry table maps every SfxKey to audio settings with real SoundIds always taking priority.
-- Includes clean category/element fallback resolution and an optional Studio-safe procedural
-- placeholder synthesizer using Roblox's built-in Audio API (silently no-ops if unavailable).

local ContentProvider = game:GetService("ContentProvider")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local Remotes = require(ReplicatedStorage.Shared.Net.Remotes)

local ENABLE_PROCEDURAL_PLACEHOLDER_SFX = true
local MAX_CONCURRENT_SYNTH_VOICES = 6
local CHARGE_PITCH_START = 0.85
local CHARGE_PITCH_MAX = 1.45
local CHARGE_SYNTH_BASE_HZ = 210

export type SfxCategory = "Swing" | "Hit" | "Crit" | "Parry" | "Dash" | "Cast" | "Impact" | "EnemyHit" | "Telegraph"

export type SfxEntry = {
	SoundId: string,
	Volume: number,
	PitchMin: number,
	PitchMax: number,
	Is2D: boolean?,
}

type SynthProfile = {
	StartHz: number,
	EndHz: number,
	Duration: number,
	Volume: number,
	Waveform: string,
}

local function makeSfx(volume: number?, pitchMin: number?, pitchMax: number?, is2D: boolean?): SfxEntry
	return {
		SoundId = "",
		Volume = volume or 0.65,
		PitchMin = pitchMin or 0.95,
		PitchMax = pitchMax or 1.05,
		Is2D = is2D,
	}
end

local SFX_REGISTRY: { [string]: SfxEntry } = {
	-- Equip & Weapons
	Weapon_Equip = makeSfx(0.55, 0.98, 1.04),
	Sword_Draw = makeSfx(0.60, 0.96, 1.04),
	Sword_Swing_1 = makeSfx(0.65, 0.94, 1.04),
	Sword_Swing_2 = makeSfx(0.65, 0.98, 1.08),
	Sword_Swing_3 = makeSfx(0.75, 0.90, 1.00),
	Sword_Crit_Impact = makeSfx(0.85, 0.92, 1.02),
	Sword_GuardBreak = makeSfx(0.85, 0.88, 0.98),

	Staff_Draw = makeSfx(0.55, 0.96, 1.04),
	Staff_Bolt_1 = makeSfx(0.60, 0.95, 1.06),
	Staff_Bolt_2 = makeSfx(0.60, 1.00, 1.10),
	Staff_Bolt_3 = makeSfx(0.70, 0.92, 1.04),
	Staff_Crit_Impact = makeSfx(0.85, 0.92, 1.02),
	Staff_Orb_Launch = makeSfx(0.75, 0.88, 0.98),

	Knife_Draw = makeSfx(0.55, 1.00, 1.08),
	Knife_Swipe_1 = makeSfx(0.55, 1.00, 1.10),
	Knife_Swipe_2 = makeSfx(0.55, 1.02, 1.12),
	Knife_Swipe_3 = makeSfx(0.58, 1.04, 1.14),
	Knife_Swipe_4 = makeSfx(0.60, 1.06, 1.16),
	Knife_Swipe_5 = makeSfx(0.68, 0.96, 1.06),
	Knife_Crit_Rend = makeSfx(0.82, 0.95, 1.05),
	Knife_Lunge = makeSfx(0.70, 0.98, 1.08),

	-- Charge M2
	M2_ChargeLoop = makeSfx(0.45, 0.85, 0.85),
	M2_ChargeTier = makeSfx(0.68, 1.05, 1.15),
	M2_Release = makeSfx(0.80, 0.92, 1.04),
	M2_ChargeCancel = makeSfx(0.42, 0.72, 0.82),

	-- Defense, Status & Core Feedback
	Dash_Whoosh = makeSfx(0.62, 0.95, 1.08),
	Air_PhaseBlink = makeSfx(0.72, 0.95, 1.08),
	Dodge_Whoosh = makeSfx(0.65, 1.00, 1.12),
	Parry_Ready = makeSfx(0.55, 0.96, 1.04),
	Parry_Clang = makeSfx(0.85, 0.96, 1.06),
	Parry_Fail = makeSfx(0.55, 0.85, 0.95),
	Shield_Apply = makeSfx(0.65, 0.95, 1.05),
	Shield_Break = makeSfx(0.85, 0.90, 1.02),
	Poise_Shatter = makeSfx(0.90, 0.88, 0.98),
	Heal_Chime = makeSfx(0.65, 0.98, 1.05),
	Death_Impact = makeSfx(0.80, 0.88, 0.98),
	TelegraphCue = makeSfx(0.55, 0.98, 1.04),
	Telegraph_Parriable = makeSfx(0.48, 0.98, 1.05),
	Telegraph_Unparriable = makeSfx(0.62, 0.88, 0.96),
	Telegraph_Flash = makeSfx(0.58, 1.00, 1.06),

	-- Scrolls & Runes
	Scroll_Cast = makeSfx(0.65, 0.96, 1.04),
	Scroll_Aether_Lance_Fire = makeSfx(0.75, 0.96, 1.06),
	Scroll_Aether_Hit = makeSfx(0.72, 0.94, 1.06),
	Scroll_Aether_Nova_Blast = makeSfx(0.88, 0.88, 0.98),
	Scroll_Aether_Nova_Impact = makeSfx(0.80, 0.90, 1.02),
	Scroll_Whisper_Ward_Chime = makeSfx(0.70, 0.96, 1.04),
	Scroll_Earth_Pulse = makeSfx(0.75, 0.88, 0.98),
	Scroll_Whisper_Glyph_Shatter = makeSfx(0.82, 0.92, 1.04),
	Scroll_Spirit_Detonate = makeSfx(0.80, 0.92, 1.04),
	Scroll_Learn_Chime = makeSfx(0.65, 1.0, 1.0, true),
	Scroll_Burn_Chime = makeSfx(0.65, 1.0, 1.0, true),
	Scroll_Burn_Ember = makeSfx(0.65, 1.0, 1.0, true),

	Rune_Earth_Impact = makeSfx(0.78, 0.90, 1.00),
	Earth_Shockwave_Hit = makeSfx(0.75, 0.88, 0.98),
	Rune_Fire_Burst = makeSfx(0.80, 0.92, 1.02),
	Fire_Ignite_Burst = makeSfx(0.78, 0.92, 1.04),
	Rune_Water_Chime = makeSfx(0.65, 0.98, 1.06),
	Rune_Spirit_Resonance = makeSfx(0.72, 0.95, 1.05),
	Run_Player_Spawn = makeSfx(0.60, 1.0, 1.0, true),
	UI_Unlock_Reconciled = makeSfx(0.60, 1.0, 1.0, true),
}

local CATEGORY_FALLBACKS: { [SfxCategory]: SfxEntry } = {
	Swing = makeSfx(0.55, 0.94, 1.06),
	Hit = makeSfx(0.65, 0.94, 1.06),
	Crit = makeSfx(0.80, 0.92, 1.04),
	Parry = makeSfx(0.82, 0.96, 1.06),
	Dash = makeSfx(0.58, 0.95, 1.08),
	Cast = makeSfx(0.65, 0.95, 1.06),
	Impact = makeSfx(0.78, 0.88, 1.00),
	EnemyHit = makeSfx(0.68, 0.90, 1.02),
	Telegraph = makeSfx(0.55, 0.96, 1.04),
}

local CATEGORY_SYNTH_PROFILES: { [string]: SynthProfile } = {
	Swing = { StartHz = 320, EndHz = 150, Duration = 0.09, Volume = 0.14, Waveform = "Triangle" },
	Hit = { StartHz = 220, EndHz = 95, Duration = 0.08, Volume = 0.18, Waveform = "Square" },
	Crit = { StartHz = 520, EndHz = 180, Duration = 0.15, Volume = 0.24, Waveform = "Sawtooth" },
	Parry = { StartHz = 940, EndHz = 620, Duration = 0.16, Volume = 0.24, Waveform = "Sine" },
	Dash = { StartHz = 440, EndHz = 210, Duration = 0.10, Volume = 0.14, Waveform = "Sine" },
	Cast = { StartHz = 360, EndHz = 640, Duration = 0.14, Volume = 0.18, Waveform = "Sine" },
	Impact = { StartHz = 165, EndHz = 58, Duration = 0.18, Volume = 0.24, Waveform = "Sawtooth" },
	EnemyHit = { StartHz = 195, EndHz = 82, Duration = 0.10, Volume = 0.18, Waveform = "Square" },
	Telegraph = { StartHz = 680, EndHz = 820, Duration = 0.09, Volume = 0.11, Waveform = "Sine" },
}
table.freeze(CATEGORY_SYNTH_PROFILES)

local ELEMENT_PITCH_MULT: { [string]: number } = {
	Fire = 0.94,
	Water = 1.06,
	Earth = 0.78,
	Air = 1.18,
	Spirit = 1.12,
	Aether = 1.15,
	Physical = 1.00,
	True = 1.08,
}
table.freeze(ELEMENT_PITCH_MULT)

type ActiveChargeLoop = {
	EntityId: string,
	StartedAt: number,
	MaxChargeSeconds: number,
	Sound: Sound?,
	Osc: Instance?,
	Fader: AudioFader?,
	Wires: { Wire },
	BaseHz: number,
}

local _running = false
local _presentationConn: RBXScriptConnection? = nil
local _heartbeatConn: RBXScriptConnection? = nil
local _synthOutput: AudioDeviceOutput? = nil
local _synthContainer: Folder? = nil
local _synthChecked = false
local _synthAvailable = false
local _activeSynthVoices = 0
local _activeChargeLoopsByEntityId: { [string]: ActiveChargeLoop } = {}

local function preloadRegisteredSounds(): ()
	local instances: { Instance } = {}
	local seen: { [string]: boolean } = {}
	for _, entry in pairs(SFX_REGISTRY) do
		if entry.SoundId ~= "" and not seen[entry.SoundId] then
			seen[entry.SoundId] = true
			local sound = Instance.new("Sound")
			sound.SoundId = entry.SoundId
			table.insert(instances, sound)
		end
	end
	for _, entry in pairs(CATEGORY_FALLBACKS) do
		if entry.SoundId ~= "" and not seen[entry.SoundId] then
			seen[entry.SoundId] = true
			local sound = Instance.new("Sound")
			sound.SoundId = entry.SoundId
			table.insert(instances, sound)
		end
	end
	if #instances == 0 then
		return
	end
	task.spawn(function()
		pcall(function()
			ContentProvider:PreloadAsync(instances)
		end)
		for _, inst in ipairs(instances) do
			inst:Destroy()
		end
	end)
end

local function findEntityRootPart(entityId: string?): BasePart?
	if entityId == nil or entityId == "" then
		return nil
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char ~= nil and char:GetAttribute("EntityId") == entityId then
			local hrp = char:FindFirstChild("HumanoidRootPart")
			if hrp ~= nil and hrp:IsA("BasePart") then
				return hrp
			end
		end
	end
	local encounter = Workspace:FindFirstChild("ActiveEncounter")
	if encounter ~= nil then
		for _, child in ipairs(encounter:GetChildren()) do
			if child:IsA("Model") and child:GetAttribute("EntityId") == entityId then
				if child.PrimaryPart ~= nil then
					return child.PrimaryPart
				end
			end
		end
	end
	return nil
end

local function resolveElementFromHints(sfxKey: string, payload: { [string]: unknown }?): string?
	if payload ~= nil then
		local rawElem = payload["Element"] or payload["DamageType"]
		if typeof(rawElem) == "string" and ELEMENT_PITCH_MULT[rawElem] ~= nil then
			return rawElem
		end
	end
	for elemName in pairs(ELEMENT_PITCH_MULT) do
		if string.find(sfxKey, elemName, 1, true) ~= nil then
			return elemName
		end
	end
	if string.find(sfxKey, "Cinder", 1, true) ~= nil or string.find(sfxKey, "Ember", 1, true) ~= nil then
		return "Fire"
	elseif string.find(sfxKey, "Tidal", 1, true) ~= nil then
		return "Water"
	elseif string.find(sfxKey, "Bastion", 1, true) ~= nil or string.find(sfxKey, "Ward", 1, true) ~= nil then
		return "Earth"
	elseif string.find(sfxKey, "Gale", 1, true) ~= nil or string.find(sfxKey, "Blink", 1, true) ~= nil then
		return "Air"
	elseif string.find(sfxKey, "Glyph", 1, true) ~= nil then
		return "Spirit"
	elseif string.find(sfxKey, "Nova", 1, true) ~= nil or string.find(sfxKey, "Lance", 1, true) ~= nil or string.find(sfxKey, "Staff", 1, true) ~= nil then
		return "Aether"
	end
	return nil
end

local function resolveCategory(sfxKey: string, eventType: string?, payload: { [string]: unknown }?): SfxCategory
	local lowerKey = string.lower(sfxKey)
	if payload ~= nil and payload["IsCritical"] == true then
		return "Crit"
	end
	if string.find(lowerKey, "crit", 1, true) ~= nil or eventType == "WeaponCritical" then
		return "Crit"
	end
	if string.find(lowerKey, "telegraph", 1, true) ~= nil or eventType == "TelegraphCue" or eventType == "TelegraphStart" then
		return "Telegraph"
	end
	if string.find(lowerKey, "parry", 1, true) ~= nil or eventType == "ParrySuccess" or eventType == "ParryStart" or eventType == "ParryFail" then
		return "Parry"
	end
	if
		string.find(lowerKey, "dash", 1, true) ~= nil
		or string.find(lowerKey, "blink", 1, true) ~= nil
		or string.find(lowerKey, "dodge", 1, true) ~= nil
		or string.find(lowerKey, "swap", 1, true) ~= nil
		or eventType == "DashStart"
		or eventType == "DamageDodged"
	then
		return "Dash"
	end
	if
		string.find(lowerKey, "swing", 1, true) ~= nil
		or string.find(lowerKey, "swipe", 1, true) ~= nil
		or string.find(lowerKey, "lunge", 1, true) ~= nil
		or string.find(lowerKey, "bolt", 1, true) ~= nil
		or string.find(lowerKey, "draw", 1, true) ~= nil
		or eventType == "WeaponM1"
	then
		return "Swing"
	end
	if
		string.find(lowerKey, "blast", 1, true) ~= nil
		or string.find(lowerKey, "impact", 1, true) ~= nil
		or string.find(lowerKey, "shatter", 1, true) ~= nil
		or string.find(lowerKey, "break", 1, true) ~= nil
		or string.find(lowerKey, "detonate", 1, true) ~= nil
		or string.find(lowerKey, "burst", 1, true) ~= nil
		or string.find(lowerKey, "slam", 1, true) ~= nil
		or string.find(lowerKey, "death", 1, true) ~= nil
		or eventType == "ProjectileImpact"
		or eventType == "PoiseBreak"
		or eventType == "ShieldBreak"
		or eventType == "EntityKilled"
	then
		return "Impact"
	end
	if
		string.find(lowerKey, "monster", 1, true) ~= nil
		or string.find(lowerKey, "enemy", 1, true) ~= nil
		or string.find(lowerKey, "boss", 1, true) ~= nil
	then
		return "EnemyHit"
	end
	if
		string.find(lowerKey, "cast", 1, true) ~= nil
		or string.find(lowerKey, "scroll", 1, true) ~= nil
		or string.find(lowerKey, "chime", 1, true) ~= nil
		or string.find(lowerKey, "ward", 1, true) ~= nil
		or string.find(lowerKey, "heal", 1, true) ~= nil
		or string.find(lowerKey, "shield", 1, true) ~= nil
		or eventType == "ScrollCast"
		or eventType == "WeaponM2"
	then
		return "Cast"
	end
	if eventType == "DamageApplied" then
		local targetId = if payload ~= nil then payload["TargetId"] else nil
		if typeof(targetId) == "string" and string.sub(targetId, 1, 7) ~= "Player_" then
			return "EnemyHit"
		end
		return "Hit"
	end
	return "Hit"
end

local function createDynamicInstance(className: string): Instance?
	local ok, inst = pcall(function(): Instance
		return (Instance.new :: (string) -> Instance)(className)
	end)
	if ok and typeof(inst) == "Instance" then
		return inst
	end
	return nil
end

local function ensureProceduralSynthOutput(): (AudioDeviceOutput?, Folder?)
	if not ENABLE_PROCEDURAL_PLACEHOLDER_SFX then
		return nil, nil
	end
	if _synthChecked and not _synthAvailable then
		return nil, nil
	end
	if _synthOutput ~= nil and _synthOutput.Parent ~= nil and _synthContainer ~= nil and _synthContainer.Parent ~= nil then
		return _synthOutput, _synthContainer
	end

	_synthChecked = true
	local probeOsc = createDynamicInstance("AudioOscillator")
	if probeOsc == nil then
		_synthAvailable = false
		return nil, nil
	end
	probeOsc:Destroy()

	local ok, createdOutput, createdContainer = pcall(function(): (AudioDeviceOutput, Folder)
		local container = Instance.new("Folder")
		container.Name = "CombatPlaceholderSynth"
		container.Parent = SoundService

		local output = Instance.new("AudioDeviceOutput")
		output.Name = "PlaceholderOutput"
		output.Parent = container
		return output, container
	end)

	if not ok or createdOutput == nil or createdContainer == nil then
		_synthAvailable = false
		return nil, nil
	end

	_synthAvailable = true
	_synthOutput = createdOutput
	_synthContainer = createdContainer
	return createdOutput, createdContainer
end

local function playProceduralPlaceholder(
	category: SfxCategory,
	element: string?,
	volumeScale: number?
): ()
	if not ENABLE_PROCEDURAL_PLACEHOLDER_SFX then
		return
	end
	if _activeSynthVoices >= MAX_CONCURRENT_SYNTH_VOICES then
		return
	end

	local output, container = ensureProceduralSynthOutput()
	if output == nil or container == nil then
		return
	end

	local profile = CATEGORY_SYNTH_PROFILES[category] or CATEGORY_SYNTH_PROFILES["Hit"]
	local elemMult = if element ~= nil then (ELEMENT_PITCH_MULT[element] or 1.0) else 1.0
	local jitter = 0.96 + math.random() * 0.08
	local startHz = math.clamp(profile.StartHz * elemMult * jitter, 40, 2400)
	local endHz = math.clamp(profile.EndHz * elemMult * jitter, 35, 2400)
	local peakVol = math.clamp(profile.Volume * (volumeScale or 1.0), 0.02, 0.35)
	local duration = profile.Duration

	local voiceOk = pcall(function()
		local osc = createDynamicInstance("AudioOscillator")
		if osc == nil then
			return
		end

		local fader = Instance.new("AudioFader")
		fader.Volume = peakVol
		fader.Parent = container

		osc.Parent = container
		local oscProps = (osc :: unknown) :: { [string]: unknown }
		pcall(function()
			oscProps["Frequency"] = startHz
		end)
		pcall(function()
			oscProps["Waveform"] = profile.Waveform
		end)

		local wireOscToFader = Instance.new("Wire")
		wireOscToFader.SourceInstance = osc
		wireOscToFader.TargetInstance = fader
		wireOscToFader.Parent = fader

		local wireFaderToOut = Instance.new("Wire")
		wireFaderToOut.SourceInstance = fader
		wireFaderToOut.TargetInstance = output
		wireFaderToOut.Parent = fader

		_activeSynthVoices += 1

		pcall(function()
			local freqTween = TweenService:Create(
				osc,
				TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
				{ Frequency = endHz }
			)
			freqTween:Play()
		end)

		local volTween = TweenService:Create(
			fader,
			TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
			{ Volume = 0 }
		)
		volTween:Play()

		task.delay(duration + 0.03, function()
			_activeSynthVoices = math.max(0, _activeSynthVoices - 1)
			if wireFaderToOut.Parent ~= nil then
				wireFaderToOut:Destroy()
			end
			if wireOscToFader.Parent ~= nil then
				wireOscToFader:Destroy()
			end
			if fader.Parent ~= nil then
				fader:Destroy()
			end
			if osc.Parent ~= nil then
				osc:Destroy()
			end
		end)
	end)

	if not voiceOk then
		_synthAvailable = false
	end
end

local function playSfx(
	sfxKey: string,
	entityId: string?,
	worldPosition: Vector3?,
	eventType: string?,
	payload: { [string]: unknown }?
): ()
	local entry = SFX_REGISTRY[sfxKey]
	local resolvedEntry: SfxEntry? = if entry ~= nil and entry.SoundId ~= "" then entry else nil

	local category = resolveCategory(sfxKey, eventType, payload)
	if resolvedEntry == nil then
		local catFallback = CATEGORY_FALLBACKS[category]
		if catFallback ~= nil and catFallback.SoundId ~= "" then
			resolvedEntry = catFallback
		end
	end

	if resolvedEntry == nil then
		local element = resolveElementFromHints(sfxKey, payload)
		local volScale = if entry ~= nil then entry.Volume else nil
		playProceduralPlaceholder(category, element, volScale)
		return
	end

	local pitch = resolvedEntry.PitchMin + math.random() * math.max(0, resolvedEntry.PitchMax - resolvedEntry.PitchMin)
	local sound = Instance.new("Sound")
	sound.Name = "Sfx_" .. sfxKey
	sound.SoundId = resolvedEntry.SoundId
	sound.Volume = resolvedEntry.Volume
	sound.PlaybackSpeed = pitch

	if resolvedEntry.Is2D == true then
		SoundService:PlayLocalSound(sound)
		sound:Destroy()
		return
	end

	local parentPart = findEntityRootPart(entityId)
	if parentPart ~= nil then
		sound.RollOffMaxDistance = 75
		sound.Parent = parentPart
		sound:Play()
		sound.Ended:Connect(function()
			sound:Destroy()
		end)
		return
	end

	if worldPosition ~= nil then
		local anchor = Instance.new("Part")
		anchor.Name = "SfxAnchor"
		anchor.Size = Vector3.new(0.2, 0.2, 0.2)
		anchor.Transparency = 1
		anchor.Anchored = true
		anchor.CanCollide = false
		anchor.CanQuery = false
		anchor.CanTouch = false
		anchor.CFrame = CFrame.new(worldPosition)
		anchor.Parent = Workspace

		sound.RollOffMaxDistance = 75
		sound.Parent = anchor
		sound:Play()
		sound.Ended:Connect(function()
			anchor:Destroy()
		end)
		return
	end

	SoundService:PlayLocalSound(sound)
	sound:Destroy()
end

local function stopChargeLoop(entityId: string): ()
	local loop = _activeChargeLoopsByEntityId[entityId]
	if loop == nil then
		return
	end
	_activeChargeLoopsByEntityId[entityId] = nil

	if loop.Sound ~= nil then
		pcall(function()
			loop.Sound:Stop()
		end)
		if loop.Sound.Parent ~= nil then
			loop.Sound:Destroy()
		end
	end
	for _, w in ipairs(loop.Wires) do
		if w.Parent ~= nil then
			w:Destroy()
		end
	end
	if loop.Fader ~= nil and loop.Fader.Parent ~= nil then
		loop.Fader:Destroy()
	end
	if loop.Osc ~= nil and loop.Osc.Parent ~= nil then
		loop.Osc:Destroy()
	end
end

local function startChargeLoop(entityId: string, maxChargeSeconds: number, sfxKey: string): ()
	stopChargeLoop(entityId)

	local safeMax = math.max(0.1, maxChargeSeconds)
	local entry = SFX_REGISTRY[sfxKey] or SFX_REGISTRY["M2_ChargeLoop"]
	if entry ~= nil and entry.SoundId ~= "" then
		local sound = Instance.new("Sound")
		sound.Name = "Sfx_ChargeLoop_" .. entityId
		sound.SoundId = entry.SoundId
		sound.Volume = entry.Volume
		sound.Looped = true
		sound.PlaybackSpeed = CHARGE_PITCH_START
		sound.RollOffMaxDistance = 75

		local parentPart = findEntityRootPart(entityId)
		sound.Parent = parentPart or SoundService
		sound:Play()

		_activeChargeLoopsByEntityId[entityId] = {
			EntityId = entityId,
			StartedAt = os.clock(),
			MaxChargeSeconds = safeMax,
			Sound = sound,
			Osc = nil,
			Fader = nil,
			Wires = {},
			BaseHz = CHARGE_SYNTH_BASE_HZ,
		}
		return
	end

	-- Safe procedural Audio API fallback for looping charge tone.
	if not ENABLE_PROCEDURAL_PLACEHOLDER_SFX then
		return
	end
	local output, container = ensureProceduralSynthOutput()
	if output == nil or container == nil then
		return
	end

	local ok = pcall(function()
		local osc = createDynamicInstance("AudioOscillator")
		if osc == nil then
			return
		end
		local fader = Instance.new("AudioFader")
		fader.Volume = 0.08
		fader.Parent = container

		osc.Parent = container
		local oscProps = (osc :: unknown) :: { [string]: unknown }
		pcall(function()
			oscProps["Frequency"] = CHARGE_SYNTH_BASE_HZ * CHARGE_PITCH_START
		end)
		pcall(function()
			oscProps["Waveform"] = "Triangle"
		end)

		local wire1 = Instance.new("Wire")
		wire1.SourceInstance = osc
		wire1.TargetInstance = fader
		wire1.Parent = fader

		local wire2 = Instance.new("Wire")
		wire2.SourceInstance = fader
		wire2.TargetInstance = output
		wire2.Parent = fader

		_activeChargeLoopsByEntityId[entityId] = {
			EntityId = entityId,
			StartedAt = os.clock(),
			MaxChargeSeconds = safeMax,
			Sound = nil,
			Osc = osc,
			Fader = fader,
			Wires = { wire1, wire2 },
			BaseHz = CHARGE_SYNTH_BASE_HZ,
		}
	end)
	if not ok then
		stopChargeLoop(entityId)
	end
end

local function stepChargeLoops(_dt: number): ()
	if next(_activeChargeLoopsByEntityId) == nil then
		return
	end
	local now = os.clock()
	for entityId, loop in pairs(table.clone(_activeChargeLoopsByEntityId)) do
		local ratio = math.clamp((now - loop.StartedAt) / loop.MaxChargeSeconds, 0, 1)
		local speed = CHARGE_PITCH_START + (CHARGE_PITCH_MAX - CHARGE_PITCH_START) * ratio
		if loop.Sound ~= nil then
			if loop.Sound.Parent == nil then
				stopChargeLoop(entityId)
			else
				loop.Sound.PlaybackSpeed = speed
			end
		elseif loop.Osc ~= nil then
			if loop.Osc.Parent == nil then
				stopChargeLoop(entityId)
			else
				local oscProps = (loop.Osc :: unknown) :: { [string]: unknown }
				pcall(function()
					oscProps["Frequency"] = loop.BaseHz * speed
				end)
				if loop.Fader ~= nil and loop.Fader.Parent ~= nil then
					loop.Fader.Volume = 0.06 + 0.10 * ratio
				end
			end
		end
	end
end

local function handlePresentationEvent(eventType: unknown, rawPayload: unknown): ()
	if typeof(rawPayload) ~= "table" then
		return
	end
	local payload = rawPayload :: { [string]: unknown }
	local eventTypeStr = if typeof(eventType) == "string" then eventType else nil
	local rawEntityId = payload["EntityId"] or payload["TargetId"] or payload["DefenderId"] or payload["SourceId"]
	local entityId = if typeof(rawEntityId) == "string" then rawEntityId else nil
	local rawPos = payload["Position"] or payload["Origin"]
	local worldPos = if typeof(rawPos) == "Vector3" then rawPos :: Vector3 else nil

	if eventTypeStr == "M2ChargeStart" and entityId ~= nil then
		local maxCharge = if typeof(payload["MaxChargeSeconds"]) == "number" then payload["MaxChargeSeconds"] :: number else 0.85
		local key = if typeof(payload["SfxKey"]) == "string" then payload["SfxKey"] :: string else "M2_ChargeLoop"
		startChargeLoop(entityId, maxCharge, key)
		return
	elseif eventTypeStr == "M2ChargeCancel" and entityId ~= nil then
		stopChargeLoop(entityId)
		playSfx("M2_ChargeCancel", entityId, worldPos, eventTypeStr, payload)
		return
	elseif eventTypeStr == "M2ChargeTier" and entityId ~= nil then
		playSfx("M2_ChargeTier", entityId, worldPos, eventTypeStr, payload)
		return
	elseif eventTypeStr == "WeaponM2" and entityId ~= nil then
		stopChargeLoop(entityId)
		local chargeRatio = payload["ChargeRatio"]
		if typeof(chargeRatio) == "number" then
			local key = if typeof(payload["SfxKey"]) == "string" then payload["SfxKey"] :: string else "M2_Release"
			local volScale = 0.85 + 0.35 * math.clamp(chargeRatio :: number, 0, 1)
			local entry = SFX_REGISTRY[key] or SFX_REGISTRY["M2_Release"]
			if entry ~= nil and entry.SoundId ~= "" then
				local sound = Instance.new("Sound")
				sound.Name = "Sfx_" .. key
				sound.SoundId = entry.SoundId
				sound.Volume = math.clamp(entry.Volume * volScale, 0.1, 1.0)
				sound.PlaybackSpeed = 0.92 + 0.24 * math.clamp(chargeRatio :: number, 0, 1)
				local parentPart = findEntityRootPart(entityId)
				sound.RollOffMaxDistance = 75
				sound.Parent = parentPart or SoundService
				sound:Play()
				sound.Ended:Connect(function()
					sound:Destroy()
				end)
			else
				playProceduralPlaceholder(resolveCategory(key, eventTypeStr, payload), resolveElementFromHints(key, payload), volScale)
			end
			return
		end
	elseif eventTypeStr == "TelegraphStart" then
		local threatType = payload["ThreatType"]
		if threatType == "Unparriable" then
			playSfx("Telegraph_Unparriable", entityId, worldPos, eventTypeStr, { Element = "Earth" })
		else
			playSfx("Telegraph_Parriable", entityId, worldPos, eventTypeStr, payload)
		end
		return
	elseif eventTypeStr == "TelegraphCue" then
		local threatType = payload["ThreatType"]
		if threatType == "Unparriable" then
			playSfx("Telegraph_Unparriable", entityId, worldPos, eventTypeStr, { Element = "Earth" })
		else
			playSfx("Telegraph_Flash", entityId, worldPos, eventTypeStr, payload)
		end
		return
	elseif (eventTypeStr == "DashStart" or eventTypeStr == "ParryStart" or eventTypeStr == "PoiseBreak" or eventTypeStr == "EntityKilled") and entityId ~= nil then
		stopChargeLoop(entityId)
	elseif eventTypeStr == "ArenaLoaded" then
		for id in pairs(table.clone(_activeChargeLoopsByEntityId)) do
			stopChargeLoop(id)
		end
	end

	local sfxKey = payload["SfxKey"]
	if typeof(sfxKey) ~= "string" or sfxKey == "" then
		return
	end

	playSfx(sfxKey, entityId, worldPos, eventTypeStr, payload)
end

local SfxRouter = {}

SfxRouter.Registry = SFX_REGISTRY
SfxRouter.CategoryFallbacks = CATEGORY_FALLBACKS
SfxRouter.ENABLE_PROCEDURAL_PLACEHOLDER_SFX = ENABLE_PROCEDURAL_PLACEHOLDER_SFX

function SfxRouter:Play(sfxKey: string, entityId: string?, worldPosition: Vector3?): ()
	playSfx(sfxKey, entityId, worldPosition, nil, nil)
end

function SfxRouter:ResolveCategory(sfxKey: string, eventType: string?): SfxCategory
	return resolveCategory(sfxKey, eventType, nil)
end

function SfxRouter:Start(): ()
	if _running then
		return
	end
	_running = true

	preloadRegisteredSounds()

	local gameRemotes = Remotes.GetGameRemotes()
	_presentationConn = gameRemotes.PresentationEvent.OnClientEvent:Connect(handlePresentationEvent)
	_heartbeatConn = RunService.Heartbeat:Connect(stepChargeLoops)
end

function SfxRouter:Stop(): ()
	if not _running then
		return
	end
	_running = false

	if _presentationConn ~= nil then
		_presentationConn:Disconnect()
		_presentationConn = nil
	end
	if _heartbeatConn ~= nil then
		_heartbeatConn:Disconnect()
		_heartbeatConn = nil
	end
	for id in pairs(table.clone(_activeChargeLoopsByEntityId)) do
		stopChargeLoop(id)
	end
	if _synthContainer ~= nil and _synthContainer.Parent ~= nil then
		_synthContainer:Destroy()
	end
	_synthContainer = nil
	_synthOutput = nil
	_activeSynthVoices = 0
end

return SfxRouter
