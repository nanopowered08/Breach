--!nonstrict
--[==[
	BreachCombat — the lockdown phases and what guards know (BreachEngine M9a; plan: docs/BreachEngine_M9_Combat_Plan.md).

	Pure Luau, deterministic (no randomness), no Roblox APIs. OPT-IN: a mission turns it on with `MissionSetup.BreachLockdown = "TwoPhase"`
	[P: the key], or `Combat.new(..., { enabled = true })`. Off, it does nothing, so every current mission runs unchanged.

	    local combat = Combat.new({ bots = bots, sight = sight, alert = alert, players = playersFn, setup = setup }, { enabled = true })
	    combat:step(dt)                       -- after alert:step(dt)
	    combat:phase()      -> "Off" | "Calm" | "Searching" | "Attacking"
	    combat:isRecognized(playerId) -> bool   combat:recognized() -> { [playerId] = { Why, Bot, Time } }
	    combat:recognize(playerId, why, botId) -> bool   -- marks a player as described/recognized as a threat
	    combat:knows(botId) -> { Player, X, Y, Z, Age, Source } | nil        where the guard believes the player is
	    combat:noise(kind, x, y, z, playerId) -> how many guards heard it     kind: "shot" | "door" | "footstep"
	    combat:drainEvents()  PhaseChanged {Phase, Prev, Why}  WeaponSeen {Bot, Player}  PlayerRecognized {Player, Why, Bot}
	                          GuardKnows {Bot, Player, X, Y, Z, Source}  GuardLostTrack {Bot, Player, Why}  NoiseHeard {Bot, Kind, X, Y, Z, Aware}

	Phases [R: the plan, section 2]:
	  * Calm        no lockdown yet.
	  * Searching   the alert reached lockdown (level 3) but nobody knows who: guards NEVER know the player's position.
	  * Attacking   a guard has SEEN A DRAWN WEAPON (the sight meter for that player reached 1) or a player's description landed over the radio
	                (MajorTrespass, BannedReentry, FailedAnswer, EscortFailed, DisguisePierced, WeaponSeen, close HostageRetaliation, or a
	                witnessed non-body anomaly). It never falls back by itself.
	A guard that sees a drawn weapon while the level is below lockdown flees and radios at the same time [R: owner, Nov 2026]; the lockdown
	and the player's description land when its call does (killing/subduing the witness first prevents both). At lockdown the guards do not flee:
	they recognize that player immediately and fight (M9c, M9d).
	Per-player recognition [R: owner]: guards only shoot and sight-track RECOGNIZED players (even when those players have no weapon drawn).
	Unrecognized players are not shot, even if another player has already been recognized. Body anomalies, unwitnessed non-body anomalies,
	minor trespass, far hostage retaliation, AlertRaiseCondition, MapWrite and alert:lockdown do not recognize anyone.

	Awareness (Attacking only): a guard that sees a drawn weapon (or sees a recognized player), or hears a noise within range, knows the player's
	position; it keeps that for LoseTrackSeconds after it last saw them or heard something [P], then loses track.
	Hearing range = MissionSetup.SoundTravelDistance x NoiseScale[kind] [P: the scales]. In Searching a noise is only reported (Aware = false).
	M9a.1, CONCEALED weapons [P: the rules are guesses for the owner to tune]: a player whose weapon is `concealed` is noticed by
	  * every DETECTOR guard (`deps.detector(bot)` returns its reaction; the data says which bots carry DetectConcealedWeapons), and
	  * by ordinary guards too, unless the player wears a disguise that hides weapons (`deps.hidesWeapon(player)`, MissionSetup.ConcealedWeaponDisguise);
	the detection takes ConcealedSlowdown (2) times as long as a drawn weapon: the sight meter must be full, and then the time it took to fill is
	waited once more. A concealed weapon that is noticed counts as a weapon seen (flee + radio, lockdown, Attacking). Event: ConcealedWeaponSeen
	{Bot, Player, Reaction}. Camera and body incidents need nothing here: the alert already turns a body into a lockdown, and a lockdown is Searching.

	M9c, what guards DO once the lockdown has landed (alert level 3), still opt-in and never touching a guard the alert is busy with
	(fleeing, radioing, questioning, escorting):
	  * Holding        every guard goes to the nearest of its own route nodes and holds there (the engine has no separate Meadow nodes yet) [R: plan]
	  * Investigating  (Searching) a guard that hears a noise goes to the spot, waits InvestigateSeconds, then goes back to hold [P: the time]
	  * Hunting        (Attacking) a guard that knows where the player is goes there, and again when that moves more than HuntRetargetDistance;
	                   when it loses track it goes back to its post [R: plan: "hold, then hunt only after noise or sight"]
	Event: GuardMoves {Bot, Mode, X, Y, Z}.

	M9d, shooting, health and deaths (Attacking phase, lockdown landed, only guards the alert is not busy with):
	  * A guard that SEES a RECOGNIZED player (and the player is not down) fires its weapon, even if they have no weapon drawn, one round at a time, RoundsPerSecond, hitscan. Every guard
	    carries the S97 [R: owner]: 30 rounds per magazine. Damage is asymmetric [R: owner: "a few hits kill a guard, but a guard hardly hurts you"]:
	    the weapon has ONE base damage (S97: 40 [P], so a placed guard of 120 HP dies in 3 hits of the player's own S97), and a guard's rounds are
	    scaled by GuardDamageOutput (0.0125) x its class DamageOutput: 40 x 0.0125 = 0.5 HP per round, a whole magazine on a player = 15 HP [R: owner].
	    Rate of fire and reload time are [P]. combat:weaponDamage("S97") is what the player's own rounds do to a guard.
	  * Hit chance per round = clamp(HitChanceBase + HitChancePerSecond x seconds the player has been in its sight, base, max) [P: plan], so
	    shooting starts inaccurate and sharpens. The rolls come from a seeded stream: same seed, same shots.
	  * Players have PlayerMaxHealth (100) [P]; at 0 they are down (PlayerDown), and are not shot at again. The host reports healing with
	    setPlayerHealth. Guards have the health of their class (BreachCombatData class table, 120 for a placed guard [O]) and die at 0.
	  * Damage TO a guard comes from the host (the player's own weapon): combat:damageBot(botId, amount, playerId) -> BotHit / BotDied.
	  * Health bar rule: a guard shows one iff its class says so (MaxHealth above 200, or ForceHealthDisplay) [O].
	Events: GuardFired {Bot, Player, Hit, Weapon}  GuardReloading {Bot}  PlayerHit {Bot, Player, Damage, Health}  PlayerDown {Player, By}
	        BotHit {Bot, Damage, Health, By}  BotDied {Bot, By}
	M9b, the HOSTAGE POSE [R: the plan, section 2; the numbers are P]: a player may lie down (`combat:lieDown(playerId)` -> true | false, reason) only in
	Searching, outside trespass cells, and without a drawn weapon; reasons: Off, NotSearching, Attacking, Armed, Trespass, Gone. A lying player is not a threat.
	A free guard that sees them walks over, waits SuspicionSeconds (0: it helps up straight away [P: open question 2]) plus HelpUpSeconds (3 [R: plan]),
	helps them up and escorts them to the nearest safe place (`deps.safePlaces`, the mission's HostageEscapePoint parts; with none, it only helps up);
	the player is moved along with the guard through `deps.movePlayer`. The pose ends by itself in Attacking, in a trespass cell, or when a weapon is drawn.
	combat:standUp(playerId), combat:posing(playerId).
	Events: PoseStarted {Player}  PoseEnded {Player, Why: StoodUp | HelpedUp | Attacking | Trespass | Armed | Gone}  GuardHelps {Bot, Player}
	        PlayerHelpedUp {Bot, Player}  EscortStarted {Bot, Player, X, Y, Z}  EscortArrived {Bot, Player, X, Y, Z}  EscortAborted {Bot, Player, Why}
	M9e, grenades and C4 (needs `deps.explosives`, a BreachExplosives; without it a guard never throws or plants) [P: the plan, section 4]:
	  * a guard whose class says Grenades (CombatData.Classes: Grenadier) that KNOWS where the player is (not older than GrenadeKnowSeconds, 3) and is
	    GrenadeRange (6 to 25 studs) away throws a grenade at that spot, off by up to GrenadeScatter (1.5 studs), then waits a random GrenadeInterval
	    (12 to 20 s) from the seeded stream; the wait only counts down while it has a target;
	  * a guard whose class says PlantsC4 (Heavy) that knows where the player is, cannot SEE them and stands within C4PlantRange (8) of that spot
	    plants a C4 where it stands, then waits C4CooldownSeconds (30);
	  * both only in the Attacking phase after the lockdown has landed, never for a guard the alert is busy with, and damage is scaled by the class DamageOutput.
	A grenadier does not rush the player: once they are inside its throwing range it holds where it stands (Mode "Covering") and throws.
	combat:inform(botId, playerId, source) tells a guard where a player is (used for reinforcements).
	combat:hurtPlayer(playerId, amount, byId) is how explosives (and anything else) hurt a player: the same PlayerHit / PlayerDown events as a round.
	Events: GuardThrows {Bot, X, Y, Z}  GuardPlants {Bot, X, Y, Z}
]==]

local Random = (function()
--[[
	BreachRandom — the one place BreachEngine makes seeded decisions (main doc §7.5).

	Pure Luau, no requires. Only 32-bit integer arithmetic, so the same seed gives the same numbers on every host
	(desktop Luau, Roblox, an embedded C++ runtime). It does NOT reproduce Entry Point's own random numbers —
	nobody outside the game knows that algorithm — it only guarantees that a (mission seed, caller seed) pair
	always yields the same answer.

	    Random.derive(missionSeed, callerSeed, min, max)   -- stateless: integer in [min, max], used by the `RNG` expression
	    local r = Random.new(seed)                          -- stream, for shuffles etc. (later milestones)
	    r:nextFloat()  r:nextInt(min, max)
]]

local Random = {}

local TWO32 = 4294967296

-- 32-bit multiply without losing precision (doubles hold 2^53 exactly; a*b would not).
local function mul32(a, b)
	local ah = a // 65536
	local al = a % 65536
	return (((ah * b) % 65536) * 65536 + al * b) % TWO32
end

-- murmur3 finaliser: every input bit affects every output bit.
local function mix(h)
	h = bit32.bxor(h, bit32.rshift(h, 16))
	h = mul32(h, 0x85EBCA6B)
	h = bit32.bxor(h, bit32.rshift(h, 13))
	h = mul32(h, 0xC2B2AE35)
	h = bit32.bxor(h, bit32.rshift(h, 16))
	return h
end

-- Any seed -> uint32. Numbers: floor, wrap (negatives fine). Strings: FNV-1a. Anything else: 0.
local function toSeed(x)
	if type(x) == "number" then
		if x ~= x or x == math.huge or x == -math.huge then
			return 0
		end
		return math.floor(x) % TWO32
	elseif type(x) == "string" then
		local h = 2166136261
		for i = 1, #x do
			h = mul32(bit32.bxor(h, string.byte(x, i)), 16777619)
		end
		return h
	end
	return 0
end
Random.toSeed = toSeed

-- Uniform float in [0, 1) from a uint32.
local function unit(h)
	return h / TWO32
end

local function intIn(u, min, max)
	min, max = math.floor(min), math.floor(max)
	if max < min then
		min, max = max, min
	end
	return min + math.floor(u * (max - min + 1))
end

function Random.derive(missionSeed, callerSeed, min, max)
	local h = mix((mul32(mix(toSeed(missionSeed)), 0x01000193) + mix((toSeed(callerSeed) + 0x9E3779B9) % TWO32)) % TWO32)
	return intIn(unit(h), min, max)
end

local Stream = {}
Stream.__index = Stream

function Random.new(seed)
	return setmetatable({ State = toSeed(seed) }, Stream)
end

function Stream:nextU32()
	self.State = (self.State + 0x9E3779B9) % TWO32
	return mix(self.State)
end

function Stream:nextFloat()
	return unit(self:nextU32())
end

function Stream:nextInt(min, max)
	return intIn(self:nextFloat(), min, max)
end

return Random
end)()

local Combat = {}
Combat.VERSION = "0.1.0"

Combat.Defaults = {
	LoseTrackSeconds = 20, -- [P]
	SoundTravelDistance = 80, -- studs, used when the mission setup has none [P]
	NoticeMeter = 1, -- the sight meter at which a drawn weapon counts as seen
	NoiseScale = { shot = 1.0, door = 0.3, footstep = 0.2 }, -- [P]
	Weapons = { S97 = { Damage = 40, MagSize = 30, RoundsPerSecond = 10, ReloadSeconds = 2.5 } }, -- MagSize [R: owner]; Damage [P: "a few hits kill a 120 HP guard"]; the rest [P]
	GuardDamageOutput = 0.0125, -- the share of a weapon's damage a guard's round does to a player: 40 x 0.0125 = 0.5 HP, 15 HP per magazine [R: owner]
	GuardWeapon = "S97", -- what every guard carries for now [R: owner: "use an S97"]
	HitChanceBase = 0.15, HitChancePerSecond = 0.1, HitChanceMax = 0.6, -- [P: plan]
	PlayerMaxHealth = 100, -- [P] (to confirm with the owner)
	HuntRetargetDistance = 4, -- studs the known position must move before a hunting guard is sent again [P]
	InvestigateSeconds = 6, -- how long a guard looks around a noise before going back to its post [P]
	ConcealedSlowdown = 2, -- a concealed weapon takes this many times longer to notice than a drawn one [P: plan, M9a.1]
	HelpUpSeconds = 3, -- the guard holds the lying player this long before helping them up [R: plan, HoldTime 3 s]
	SuspicionSeconds = 0, -- extra pause before helping (guards "may first get suspicious") [P: open question 2]
	HelpUpRange = 3, -- studs from the player at which the guard starts helping [P]
	EscortArriveDistance = 2.5, -- studs from the safe place at which the escort is over [P]
	EscortFollowDistance = 1.5, -- the escorted player is kept this far behind the guard [P]
	GrenadeKnowSeconds = 3, -- a guard throws only at a position it learned this recently [P]
	GrenadeScatter = 1.5, -- studs a thrown grenade lands off the known position, at most [P]
	GrenadeIntervalDefault = { 12, 20 }, GrenadeRangeDefault = { 6, 25 }, -- when the class does not say [P: plan]
	C4PlantRange = 8, C4CooldownSeconds = 30, -- [P]
}

local Sim = {}
Sim.__index = Sim

local function out(bot)
	return bot == nil or bot.State == "Despawned" or bot.State == "Dead" or bot.Flags.Dead or bot.Flags.Incapacitated
end

local function drawn(pl)
	return pl.Weapon == "drawn" or (pl.Weapon == nil and pl.Armed == true)
end

local function sortedKeys(t)
	local keys = {}
	for k in pairs(t) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	return keys
end

local function emit(self, kind, fields)
	fields.Kind = kind
	fields.Time = self.Time
	self.Events[#self.Events + 1] = fields
end

function Combat.new(deps, opts)
	opts = opts or {}
	local params = {}
	for k, v in pairs(Combat.Defaults) do
		params[k] = v
	end
	params.NoiseScale = {}
	for k, v in pairs(Combat.Defaults.NoiseScale) do
		params.NoiseScale[k] = v
	end
	params.Weapons = {}
	for name, w in pairs(Combat.Defaults.Weapons) do
		local copy = {}
		for k, v in pairs(w) do
			copy[k] = v
		end
		params.Weapons[name] = copy
	end
	for k, v in pairs(opts.params or {}) do
		if k == "NoiseScale" and type(v) == "table" then
			for kind, scale in pairs(v) do
				params.NoiseScale[kind] = scale
			end
		elseif k == "Weapons" and type(v) == "table" then
			for name, fields in pairs(v) do -- merged field by field: { S97 = { ReloadSeconds = 5 } } keeps the rest of the S97
				local w = params.Weapons[name] or {}
				for f, x in pairs(fields) do
					w[f] = x
				end
				params.Weapons[name] = w
			end
		else
			params[k] = v
		end
	end
	local setup = deps.setup
	local enabled = opts.enabled == true or (type(setup) == "table" and setup.BreachLockdown == "TwoPhase")
	return setmetatable({
		Bots = deps.bots, Sight = deps.sight, Alert = deps.alert, PlayersFn = deps.players, Setup = setup,
		Params = params, Phase = enabled and "Calm" or "Off", Knows = {}, Seen = {}, Recognized = {}, Events = {}, Time = 0,
		Mode = {}, Goal = {}, Wait = {}, Investigate = {}, Conceal = {}, Pose = {}, Helper = {}, BotHelp = {},
		Explosives = deps.explosives, GrenadeT = {}, C4Next = {},
		SetStanceFn = deps.setStance, MovePlayerFn = deps.movePlayer, TrespassFn = deps.trespassStatus, SafePlaces = deps.safePlaces or {},
		DetectorFn = deps.detector, HidesFn = deps.hidesWeapon,
		Health = {}, Down = {}, BotHealth = {}, Ammo = {}, Reload = {}, Fire = {}, Exposure = {},
		Stream = Random.new(opts.seed or 0),
		ClassInfo = deps.classInfo or function() return { Health = 120, DamageOutput = 1, ShowsHealthBar = false } end,
	}, Sim)
end

function Sim:phase()
	return self.Phase
end

function Sim:drainEvents()
	local e = self.Events
	self.Events = {}
	return e
end

function Sim:knows(botId)
	local k = self.Knows[botId]
	if not k then
		return nil
	end
	return { Player = k.Player, X = k.X, Y = k.Y, Z = k.Z, Age = self.Time - k.T, Source = k.Source }
end

function Sim:_setPhase(phase, why)
	if self.Phase == phase then
		return
	end
	local prev = self.Phase
	self.Phase = phase
	emit(self, "PhaseChanged", { Phase = phase, Prev = prev, Why = why })
end

function Sim:_know(bot, pl, source)
	local k = self.Knows[bot.Id]
	local first = k == nil or k.Player ~= pl.Id
	self.Knows[bot.Id] = { Player = pl.Id, X = pl.X, Y = pl.Y, Z = pl.Z, T = self.Time, Source = source }
	if first then
		emit(self, "GuardKnows", { Bot = bot.Id, Player = pl.Id, X = pl.X, Y = pl.Y, Z = pl.Z, Source = source })
	end
end

function Sim:isRecognized(playerId)
	return playerId ~= nil and self.Recognized[playerId] ~= nil
end

function Sim:recognized()
	local copy = {}
	for id, info in pairs(self.Recognized) do
		copy[id] = { Why = info.Why, Bot = info.Bot, Time = info.Time }
	end
	return copy
end

function Sim:recognize(playerId, why, botId)
	if self.Phase == "Off" or not playerId then
		return false
	end
	local first = self.Recognized[playerId] == nil
	self.Recognized[playerId] = { Why = why, Bot = botId, Time = self.Time }
	if first then
		emit(self, "PlayerRecognized", { Player = playerId, Why = why, Bot = botId })
	end
	if self.Alert:level() >= 3 then
		self:_setPhase("Attacking", why or "PlayerRecognized")
	end
	return first
end

function Sim:_syncDescriptions()
	if not (self.Alert and self.Alert.described) then
		return
	end
	local desc = self.Alert:described()
	for _, id in ipairs(sortedKeys(desc)) do
		if not self.Recognized[id] then
			local info = desc[id]
			self:recognize(id, info and info.Why or "Radio", info and info.Bot or nil)
		end
	end
end

function Sim:_weaponSeen(bot, pl)
	emit(self, "WeaponSeen", { Bot = bot.Id, Player = pl.Id })
	self:_setPhase("Attacking", "WeaponSeen")
	self:_know(bot, pl, "Sight")
	if self.Alert:level() < 3 then
		self.Alert:fleeAndRadio(bot.Id, pl.Id, "WeaponSeen") -- the lockdown and description land with its call
	else
		self:recognize(pl.Id, "WeaponSeen", bot.Id)
	end
end

-- M9a.1: does this guard notice a concealed weapon, and when? (see the header)
function Sim:_concealed(bot, pl, key)
	local reaction = self.DetectorFn and self.DetectorFn(bot) or nil
	local hides = self.HidesFn and self.HidesFn(pl) == true
	if reaction == nil and hides then
		self.Conceal[key] = nil -- an ordinary guard cannot tell: the disguise hides the weapon
		return
	end
	if self.Seen[key] then
		if self.Phase == "Attacking" and self.Sight:canSee(bot.Id, pl.Id) then
			self:_know(bot, pl, "Sight")
		end
		return
	end
	local sees = self.Sight:canSee(bot.Id, pl.Id)
	local m = self.Sight:meter(bot.Id, pl.Id)
	local st = self.Conceal[key]
	if sees and m > 0 then
		if not st then
			st = { T0 = self.Time }
			self.Conceal[key] = st
		end
		if m >= self.Params.NoticeMeter and not st.Full then
			st.Full = self.Time
		end
		if st.Full and self.Time >= st.Full + (st.Full - st.T0) * (self.Params.ConcealedSlowdown - 1) then
			self.Seen[key] = true
			self.Conceal[key] = nil
			emit(self, "ConcealedWeaponSeen", { Bot = bot.Id, Player = pl.Id, Reaction = reaction })
			self:_weaponSeen(bot, pl)
		end
	elseif not sees and m <= 0 then
		self.Conceal[key] = nil
	end
end

function Sim:step(dt)
	self.Time += dt
	if self.Phase == "Off" then
		return
	end
	self:_syncDescriptions()
	if self.Alert:level() >= 3 then
		if self.Phase ~= "Attacking" and next(self.Recognized) then
			self:_setPhase("Attacking", "PlayerRecognized")
		elseif self.Phase == "Calm" then
			self:_setPhase("Searching", "Lockdown")
		end
	end
	local bots = self.Bots:all()
	for _, pl in ipairs(self.PlayersFn()) do
		local isDrawn = drawn(pl)
		for _, bot in ipairs(bots) do
			if not out(bot) and not bot.Flags.Hostage then
				local key = bot.Id .. "|" .. pl.Id
				if pl.Weapon == "concealed" then
					self:_concealed(bot, pl, key)
				elseif isDrawn then
					local sees = self.Sight:canSee(bot.Id, pl.Id)
					if sees and self.Sight:meter(bot.Id, pl.Id) >= self.Params.NoticeMeter then
						if not self.Seen[key] then
							self.Seen[key] = true
							self:_weaponSeen(bot, pl)
						elseif self.Phase == "Attacking" then
							self:_know(bot, pl, "Sight") -- still in view: keep the position fresh
						end
					end
				else
					self.Seen[key] = nil -- holstered: the next time it is drawn is a new sighting
					self.Conceal[key] = nil
				end
				if self.Phase == "Attacking" and not isDrawn and self:isRecognized(pl.Id) and self.Sight:canSee(bot.Id, pl.Id) then
					self:_know(bot, pl, "Sight") -- recognized threat: keep tracking even with no weapon
				end
			end
		end
	end
	for _, bot in ipairs(bots) do
		local k = self.Knows[bot.Id]
		if k then
			if out(bot) then
				self.Knows[bot.Id] = nil
				emit(self, "GuardLostTrack", { Bot = bot.Id, Player = k.Player, Why = "out" })
			elseif self.Time - k.T > self.Params.LoseTrackSeconds then
				self.Knows[bot.Id] = nil
				self.Seen[bot.Id .. "|" .. k.Player] = nil
				emit(self, "GuardLostTrack", { Bot = bot.Id, Player = k.Player, Why = "timeout" })
			end
		end
	end
	self:_pose(bots, dt)
	self:_move(bots, dt)
	self:_shoot(bots, dt)
	self:_explosives(bots, dt)
end

local function dist3(ax, ay, az, bx, by, bz)
	return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
end

-- the nearest of the guard's own route nodes (ties: the first)
function Sim:_nearestNode(bot)
	local bx, by, bz = self.Bots:position(bot.Id)
	local best, bestD
	for _, node in ipairs(bot.Route or {}) do
		local d = bx and dist3(bx, by, bz, node.X, node.Y, node.Z) or 0
		if not best or d < bestD then
			best, bestD = node, d
		end
	end
	return best
end

function Sim:_send(bot, mode, state, x, y, z)
	self.Mode[bot.Id] = mode
	self.Goal[bot.Id] = { X = x, Y = y, Z = z }
	self.Bots:command(bot.Id, state, x, y, z)
	emit(self, "GuardMoves", { Bot = bot.Id, Mode = mode, X = x, Y = y, Z = z })
end

-- M9c: what each guard does once the lockdown has landed
function Sim:_move(bots, dt)
	if self.Phase ~= "Searching" and self.Phase ~= "Attacking" then
		return
	end
	local p = self.Params
	local lockdown = self.Alert:level() >= 3
	for _, bot in ipairs(bots) do
		local id = bot.Id
		if out(bot) or bot.Flags.Hostage then
			self.Mode[id], self.Goal[id], self.Wait[id], self.Investigate[id] = nil, nil, nil, nil
		elseif self.BotHelp[id] then
			-- helping up or escorting a lying player (M9b): that walk is not the lockdown's to change
		elseif self.Alert:busy(id) then
			self.Mode[id] = nil -- the alert has the guard: not ours to move
		elseif not lockdown then
			if self.Mode[id] then
				self.Mode[id] = nil
				self.Bots:resume(id)
			end
		else
			local k = self.Knows[id]
			local inv = self.Investigate[id]
			if k then
				local g = self.Goal[id]
				-- a grenadier throws from where it stands once the player is inside its throwing range (M9e: "throws from cover"); it does not rush them
				local covering = false
				if self.Explosives then
					local info = self:_botInfo(bot)
					if info.Grenades then
						local range = info.GrenadeRange or p.GrenadeRangeDefault
						local bx, by, bz = self.Bots:position(id)
						if bx then
							local d = dist3(bx, by, bz, k.X, k.Y, k.Z)
							covering = d >= range[1] and d <= range[2]
						end
					end
				end
				if covering then
					if self.Mode[id] ~= "Covering" then
						self.Investigate[id], self.Wait[id], self.Goal[id] = nil, nil, nil
						self.Mode[id] = "Covering"
						self.Bots:hold(id, "Covering")
						emit(self, "GuardMoves", { Bot = id, Mode = "Covering" })
					end
				elseif self.Mode[id] ~= "Hunting" or not g or dist3(g.X, g.Y, g.Z, k.X, k.Y, k.Z) > p.HuntRetargetDistance then
					self.Investigate[id], self.Wait[id] = nil, nil
					self:_send(bot, "Hunting", "Hunting", k.X, k.Y, k.Z)
				end
			elseif inv then
				self.Investigate[id], self.Wait[id] = nil, nil
				self:_send(bot, "Investigating", "Investigating", inv.X, inv.Y, inv.Z)
			else
				local mode = self.Mode[id]
				if mode == "Investigating" and bot.State == "Investigating" then -- arrived: look around, then go back
					self.Wait[id] = (self.Wait[id] or p.InvestigateSeconds) - dt
					if self.Wait[id] <= 0 then
						self.Wait[id], mode = nil, nil
					end
				end
				if mode ~= "Investigating" and mode ~= "Holding" then -- nothing to do: back to the nearest post
					local node = self:_nearestNode(bot)
					if node then
						self:_send(bot, "Holding", "Holding", node.X, node.Y, node.Z)
					else
						self.Mode[id] = "Holding"
						self.Bots:hold(id, "Holding")
					end
				end
			end
		end
	end
end

---------------------------------------------------------------------------------------------------------- M9b: the hostage pose
function Sim:posing(playerId)
	return self.Pose[playerId] ~= nil
end

local function playerById(self, id)
	for _, pl in ipairs(self.PlayersFn()) do
		if pl.Id == id then
			return pl
		end
	end
	return nil
end

function Sim:_trespassing(id)
	if not self.TrespassFn then
		return false
	end
	local st = self.TrespassFn(id)
	return st ~= nil and st ~= "allowed"
end

-- Lie down like a hostage. Only in Searching, outside trespass cells, without a drawn weapon. Returns true, or false and the reason.
function Sim:lieDown(playerId)
	local pl = playerById(self, playerId)
	if not pl or pl.Exited then
		return false, "Gone"
	end
	if self.Phase == "Off" then
		return false, "Off"
	elseif self.Phase == "Attacking" then
		return false, "Attacking"
	elseif self.Phase ~= "Searching" then
		return false, "NotSearching"
	elseif drawn(pl) then
		return false, "Armed"
	elseif self:_trespassing(playerId) then
		return false, "Trespass"
	end
	if self.Pose[playerId] then
		return true
	end
	self.Pose[playerId] = { Since = self.Time }
	if self.SetStanceFn then
		self.SetStanceFn(playerId, "lying")
	end
	emit(self, "PoseStarted", { Player = playerId })
	return true
end

function Sim:_endPose(playerId, why)
	if not self.Pose[playerId] then
		return
	end
	self.Pose[playerId] = nil
	if self.SetStanceFn then
		self.SetStanceFn(playerId, "stand")
	end
	emit(self, "PoseEnded", { Player = playerId, Why = why })
end

function Sim:standUp(playerId)
	if not self.Pose[playerId] then
		return false
	end
	self:_endPose(playerId, "StoodUp")
	local h = self.Helper[playerId]
	if h and h.Stage ~= "Escorting" then
		self:_dropHelper(playerId, "StoodUp")
	end
	return true
end

function Sim:_dropHelper(playerId, why)
	local h = self.Helper[playerId]
	if not h then
		return
	end
	self.Helper[playerId] = nil
	self.BotHelp[h.Bot] = nil
	local bot = self.Bots:bot(h.Bot)
	if bot and not out(bot) then
		self.Mode[h.Bot] = nil
		self.Bots:resume(h.Bot)
	end
	emit(self, "EscortAborted", { Bot = h.Bot, Player = playerId, Why = why })
end

function Sim:_nearestSafePlace(x, z)
	local best, bd
	for _, spot in ipairs(self.SafePlaces) do
		local d = (spot.X - x) ^ 2 + (spot.Z - z) ^ 2
		if not bd or d < bd then
			best, bd = spot, d
		end
	end
	return best
end

function Sim:_pose(bots, dt)
	local p = self.Params
	-- the pose ends by itself
	for _, id in ipairs(sortedKeys(self.Pose)) do
		local pl = playerById(self, id)
		if not pl or pl.Exited then
			self:_endPose(id, "Gone")
		elseif drawn(pl) then
			self:_endPose(id, "Armed") -- the weapon is the cause, even when it also turned the phase to Attacking
		elseif self.Phase == "Attacking" then
			self:_endPose(id, "Attacking")
		elseif self:_trespassing(id) then
			self:_endPose(id, "Trespass")
		end
	end
	-- a helper that is gone or busy elsewhere is dropped
	for _, id in ipairs(sortedKeys(self.Helper)) do
		local h = self.Helper[id]
		local bot = self.Bots:bot(h.Bot)
		if out(bot) or bot.Flags.Hostage then
			self:_dropHelper(id, "GuardOut")
		elseif h.Stage ~= "Escorting" and not self.Pose[id] then
			self:_dropHelper(id, "PoseEnded")
		end
	end
	-- a free guard that sees a lying player goes to help
	for _, id in ipairs(sortedKeys(self.Pose)) do
		if not self.Helper[id] then
			for _, bot in ipairs(bots) do
				if not out(bot) and not bot.Flags.Hostage and not self.BotHelp[bot.Id] and not self.Alert:busy(bot.Id) and self.Sight:canSee(bot.Id, id) then
					local pl = playerById(self, id)
					self.Helper[id] = { Bot = bot.Id, Stage = "Going" }
					self.BotHelp[bot.Id] = id
					self.Investigate[bot.Id], self.Knows[bot.Id] = nil, nil
					emit(self, "GuardHelps", { Bot = bot.Id, Player = id })
					self:_send(bot, "HelpingUp", "HelpingUp", pl.X, pl.Y, pl.Z)
					break
				end
			end
		end
	end
	-- walk the helpers through their stages
	for _, id in ipairs(sortedKeys(self.Helper)) do
		local h = self.Helper[id]
		local bot = self.Bots:bot(h.Bot)
		local pl = playerById(self, id)
		if not pl then
			self:_dropHelper(id, "Gone")
		elseif h.Stage == "Going" then
			local bx, by, bz = self.Bots:position(bot.Id)
			if bot.State == "HelpingUp" or (bx and dist3(bx, by, bz, pl.X, pl.Y, pl.Z) <= p.HelpUpRange) then
				h.Stage, h.Wait = "Holding", p.SuspicionSeconds + p.HelpUpSeconds
				self.Bots:hold(bot.Id, "HelpingUp")
			end
		elseif h.Stage == "Holding" then
			h.Wait -= dt
			if h.Wait <= 0 then
				self:_endPose(id, "HelpedUp")
				emit(self, "PlayerHelpedUp", { Bot = bot.Id, Player = id })
				local spot = self:_nearestSafePlace(pl.X, pl.Z)
				if spot then
					h.Stage, h.Dest = "Escorting", { X = spot.X, Y = spot.Y or 0, Z = spot.Z }
					emit(self, "EscortStarted", { Bot = bot.Id, Player = id, X = h.Dest.X, Y = h.Dest.Y, Z = h.Dest.Z })
					self:_send(bot, "Escorting", "Escorting", h.Dest.X, h.Dest.Y, h.Dest.Z)
				else
					self.Helper[id] = nil
					self.BotHelp[bot.Id] = nil
					self.Mode[bot.Id] = nil
					self.Bots:resume(bot.Id)
				end
			end
		elseif h.Stage == "Escorting" then
			local bx, by, bz = self.Bots:position(bot.Id)
			if bx and self.MovePlayerFn then
				local dx, dz = h.Dest.X - bx, h.Dest.Z - bz
				local len = math.sqrt(dx * dx + dz * dz)
				local ux, uz = 0, 0
				if len > 1e-6 then
					ux, uz = dx / len, dz / len
				end
				self.MovePlayerFn(id, bx - ux * p.EscortFollowDistance, by, bz - uz * p.EscortFollowDistance)
			end
			if bot.State == "Escorting" or (bx and dist3(bx, by, bz, h.Dest.X, h.Dest.Y, h.Dest.Z) <= p.EscortArriveDistance) then
				emit(self, "EscortArrived", { Bot = bot.Id, Player = id, X = h.Dest.X, Y = h.Dest.Y, Z = h.Dest.Z })
				self.Helper[id] = nil
				self.BotHelp[bot.Id] = nil
				self.Mode[bot.Id] = nil
				self.Bots:resume(bot.Id)
			end
		end
	end
end

---------------------------------------------------------------------------------------------------------- M9d: shooting, health, deaths
local function clamp(v, lo, hi)
	return math.max(lo, math.min(hi, v))
end

function Sim:playerHealth(id)
	local max = self.Params.PlayerMaxHealth
	local hp = self.Health[id]
	if hp == nil then
		hp = max
	end
	return hp, max, self.Down[id] == true
end

-- the host reports healing (or a respawn): back above 0 the player can be shot at again
function Sim:setPlayerHealth(id, hp)
	self.Health[id] = clamp(hp, 0, self.Params.PlayerMaxHealth)
	self.Down[id] = self.Health[id] <= 0 or nil
end

-- Damage to a player from anything (a round, a grenade, C4). Returns the player's health afterwards, or nil if they are already down.
function Sim:hurtPlayer(playerId, amount, byId)
	if self.Phase == "Off" or self.Down[playerId] then
		return nil
	end
	local hp = self:playerHealth(playerId)
	hp = math.max(0, hp - amount)
	self.Health[playerId] = hp
	emit(self, "PlayerHit", { Bot = byId, Player = playerId, Damage = amount, Health = hp })
	if hp <= 0 then
		self.Down[playerId] = true
		emit(self, "PlayerDown", { Player = playerId, By = byId })
	end
	return hp
end

-- Tell a guard where a player is (a reinforcement that "pathfinds to the player" [Play], or a script): it knows them from now on. Returns true if it took.
function Sim:inform(botId, playerId, source)
	if self.Phase == "Off" then
		return false
	end
	local bot = self.Bots:bot(botId)
	local pl = playerById(self, playerId)
	if out(bot) or not pl then
		return false
	end
	self:_know(bot, pl, source or "Told")
	return true
end

function Sim:_damagePlayer(bot, pl, amount)
	self:hurtPlayer(pl.Id, amount, bot.Id)
end

function Sim:_botInfo(bot)
	local info = self.ClassInfo(bot)
	return { Health = info.Health or 120, DamageOutput = info.DamageOutput or 1, ShowsHealthBar = info.ShowsHealthBar == true,
		Grenades = info.Grenades == true, GrenadeInterval = info.GrenadeInterval, GrenadeRange = info.GrenadeRange, PlantsC4 = info.PlantsC4 == true }
end

function Sim:botHealth(botId)
	local bot = self.Bots:bot(botId)
	if not bot then
		return nil
	end
	local info = self:_botInfo(bot)
	local hp = self.BotHealth[botId]
	if hp == nil then
		hp = info.Health
	end
	return hp, info.Health, info.ShowsHealthBar
end

-- What one round of a weapon does to a GUARD (the player's own rounds are the host's: it reports them with damageBot).
function Sim:weaponDamage(name)
	local w = self.Params.Weapons[name or self.Params.GuardWeapon]
	return w and w.Damage or nil
end

-- The host reports damage dealt TO a guard (the player's own weapon). Returns the guard's health after it, or nil for an unknown or dead guard.
function Sim:damageBot(botId, amount, playerId)
	local bot = self.Bots:bot(botId)
	if out(bot) or self.Phase == "Off" then
		return nil
	end
	local hp = self:botHealth(botId)
	hp = math.max(0, hp - amount)
	self.BotHealth[botId] = hp
	emit(self, "BotHit", { Bot = botId, Damage = amount, Health = hp, By = playerId })
	if hp <= 0 then
		self.Bots:setFlag(botId, "Dead", true)
		emit(self, "BotDied", { Bot = botId, By = playerId })
	end
	return hp
end

function Sim:_shoot(bots, dt)
	if self.Phase ~= "Attacking" or self.Alert:level() < 3 then
		self.Exposure = {}
		return
	end
	local p = self.Params
	local w = p.Weapons[p.GuardWeapon]
	if not w then
		return
	end
	local interval = 1 / w.RoundsPerSecond
	local players = self.PlayersFn()
	for _, bot in ipairs(bots) do
		local id = bot.Id
		if out(bot) or bot.Flags.Hostage or self.Alert:busy(id) then
			self.Fire[id] = nil
		else
			local target
			for _, pl in ipairs(players) do
				local key = id .. "|" .. pl.Id
				if not self.Down[pl.Id] and self:isRecognized(pl.Id) and self.Sight:canSee(id, pl.Id) then
					self.Exposure[key] = (self.Exposure[key] or 0) + dt
					target = target or pl
				else
					self.Exposure[key] = nil
				end
			end
			if self.Reload[id] then
				self.Reload[id] -= dt
				if self.Reload[id] <= 0 then
					self.Reload[id], self.Ammo[id] = nil, w.MagSize
				end
			elseif target then
				self.Fire[id] = (self.Fire[id] or 0) + dt
				local damage = w.Damage * self:_botInfo(bot).DamageOutput * p.GuardDamageOutput
				while self.Fire[id] >= interval and not self.Down[target.Id] do
					local ammo = self.Ammo[id]
					if ammo == nil then
						ammo = w.MagSize
					end
					if ammo <= 0 then
						break
					end
					self.Fire[id] -= interval
					self.Ammo[id] = ammo - 1
					local chance = clamp(p.HitChanceBase + p.HitChancePerSecond * (self.Exposure[id .. "|" .. target.Id] or 0), p.HitChanceBase, p.HitChanceMax)
					local hit = self.Stream:nextFloat() < chance
					emit(self, "GuardFired", { Bot = id, Player = target.Id, Hit = hit, Weapon = p.GuardWeapon })
					if hit then
						self:_damagePlayer(bot, target, damage)
					end
				end
				if (self.Ammo[id] or w.MagSize) <= 0 then
					self.Reload[id], self.Fire[id] = w.ReloadSeconds, 0
					emit(self, "GuardReloading", { Bot = id })
				end
			else
				self.Fire[id] = 0
			end
		end
	end
end

---------------------------------------------------------------------------------------------------------- M9e: grenades and C4
local function between(self, range)
	local lo, hi = range[1], range[2]
	return lo + (hi - lo) * self.Stream:nextFloat()
end

function Sim:_explosives(bots, dt)
	local ex = self.Explosives
	if not ex or self.Phase ~= "Attacking" or self.Alert:level() < 3 then
		return
	end
	local p = self.Params
	for _, bot in ipairs(bots) do
		local id = bot.Id
		if not out(bot) and not bot.Flags.Hostage and not self.Alert:busy(id) and not self.BotHelp[id] then
			local k = self.Knows[id]
			local info = self:_botInfo(bot)
			local bx, by, bz = self.Bots:position(id)
			if k and bx then
				local d = dist3(bx, by, bz, k.X, k.Y, k.Z)
				local age = self.Time - k.T
				if info.Grenades then
					local range = info.GrenadeRange or p.GrenadeRangeDefault
					if age <= p.GrenadeKnowSeconds and d >= range[1] and d <= range[2] then
						if self.GrenadeT[id] == nil then
							self.GrenadeT[id] = between(self, info.GrenadeInterval or p.GrenadeIntervalDefault)
						end
						self.GrenadeT[id] -= dt
						if self.GrenadeT[id] <= 0 then
							local tx = k.X + (self.Stream:nextFloat() * 2 - 1) * p.GrenadeScatter
							local tz = k.Z + (self.Stream:nextFloat() * 2 - 1) * p.GrenadeScatter
							ex:throwGrenade({ Kind = "Bot", Id = id }, tx, k.Y, tz, info.DamageOutput)
							emit(self, "GuardThrows", { Bot = id, X = tx, Y = k.Y, Z = tz })
							self.GrenadeT[id] = between(self, info.GrenadeInterval or p.GrenadeIntervalDefault)
						end
					end
				end
				if info.PlantsC4 and (self.C4Next[id] or 0) <= self.Time and d <= p.C4PlantRange and not self.Sight:canSee(id, k.Player) then
					ex:plantC4({ Kind = "Bot", Id = id }, bx, by, bz, info.DamageOutput)
					emit(self, "GuardPlants", { Bot = id, X = bx, Y = by, Z = bz })
					self.C4Next[id] = self.Time + p.C4CooldownSeconds
				end
			end
		end
	end
end

function Sim:hearingRange(kind)
	local scale = self.Params.NoiseScale[kind]
	if not scale then
		return nil
	end
	local d = type(self.Setup) == "table" and tonumber(self.Setup.SoundTravelDistance) or nil
	return (d or self.Params.SoundTravelDistance) * scale
end

function Sim:noise(kind, x, y, z, playerId)
	local range = self.Phase ~= "Off" and self:hearingRange(kind) or nil
	if not range then
		return 0
	end
	local heard = 0
	for _, bot in ipairs(self.Bots:all()) do
		if not out(bot) and not bot.Flags.Hostage then
			local bx, by, bz = self.Bots:position(bot.Id)
			if bx then
				local d = math.sqrt((bx - x) ^ 2 + (by - y) ^ 2 + (bz - z) ^ 2)
				if d <= range then
					heard += 1
					local aware = self.Phase == "Attacking"
					emit(self, "NoiseHeard", { Bot = bot.Id, Noise = kind, X = x, Y = y, Z = z, Aware = aware })
					if aware then
						self:_know(bot, { Id = playerId or "?", X = x, Y = y, Z = z }, "Noise:" .. kind)
					else
						self.Investigate[bot.Id] = { X = x, Y = y, Z = z } -- Searching: go and look (M9c)
					end
				end
			end
		end
	end
	return heard
end

return Combat
