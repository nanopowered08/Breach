--!nonstrict
-- M9a (lockdown phases, awareness) tests: BreachCombat. Run via tests/run.luau or alone: `luau tests/combat.luau`
local Combat = require("../BreachCombat")
local Alert = require("../BreachAlert")
local Trespass = require("../BreachTrespass")
local Sight = require("../BreachSight")
local Bots = require("../BreachBots")
local Nav = require("../BreachNav")
local Logic = require("../BreachLogic")
local Props = require("../BreachProps")
local Explosives = require("../BreachExplosives")

local DT = 1 / 20

return function(check)
	local function kinds(evs, kind) local out = {} for _, e in ipairs(evs) do if kind == nil or e.Kind == kind then out[#out + 1] = e end end return out end

	local counter = 0
	local function part(name, x, y, z, attrs, eulerY)
		counter += 1
		return { Name = name, ClassName = "Part", Path = "DebugMission/Nodes/" .. name .. counter, Id = "p" .. counter, Attrs = attrs or {}, Children = {},
			Props = { CFrame = { Position = { X = x, Y = y, Z = z }, EulerXYZ = { X = 0, Y = eulerY or 0, Z = 0 } }, Size = { X = 4, Y = 4, Z = 4 } } }
	end
	local function folder(name, children) counter += 1 return { Name = name, ClassName = "Folder", Path = "DebugMission/" .. name .. counter, Id = "f" .. counter, Attrs = {}, Children = children or {} } end
	local function botNode(name, attrs) counter += 1 return { Name = name, ClassName = "BoolValue", Path = "DebugMission/Bots/" .. name, Id = "b" .. counter, Attrs = attrs or {}, Children = {} } end
	local FACE_PLUS_X = -math.pi / 2
	local function liveWorld()
		local cells = { { Index = 1, Node = { Name = "Public" } } }
		return { Cells = cells, Links = {}, cellAt = function() return cells[1] end }
	end
	local function straight(a, b) return { { X = a.X, Y = a.Y or 0, Z = a.Z }, { X = b.X, Y = b.Y or 0, Z = b.Z } } end

	-- botDefs: { X, Z } (all guards of class Sec, facing +X, public space). opts: { enabled, setup, params }
	local function live(botDefs, opts)
		opts = opts or {}
		local list, routes = {}, {}
		for i, d in ipairs(botDefs) do
			local rname = "Post" .. i
			list[#list + 1] = botNode("bot" .. i, { Behavior = "PatrolWalk", Nodes = rname, PatrolCycleLength = 99999, Class = "Sec" })
			local nodeParts = {}
			for j, n in ipairs(d.Route or { { X = d.X, Z = d.Z } }) do nodeParts[#nodeParts + 1] = part("Node" .. j, n.X, 0, n.Z or 0, {}, FACE_PLUS_X) end
			routes[#routes + 1] = folder(rname, nodeParts)
		end
		local botsF, nodesF = folder("Bots", list), folder("Nodes", routes)
		local m = { folder = function(_, n) if n == "Bots" then return botsF elseif n == "Nodes" then return nodesF end end, byComponent = function() return {} end }
		local l = Logic.fromSpec({ Globals = {} }, {})
		local nav = Nav.new({ pathfinder = straight })
		local w = liveWorld()
		local bots = Bots.new(m, w, l, nav, { seed = 1 })
		local pr = Props.fromNodes({}, w, l)
		pr:addPlayer("p1", -10, 0, 0)
		local players = Sight.propsPlayers(pr)
		local sight = Sight.new(w, bots, players)
		local tr = Trespass.new(w, { Cells = { Public = {} } }, l)
		tr:attach(sight, bots, players)
		local al = Alert.new(l, { mission = m, bots = bots, sight = sight, trespass = tr, players = players, world = w })
		local combat
		local ex = Explosives.new({ players = players, bots = bots, damagePlayer = function(id, amount, by) return combat:hurtPlayer(id, amount, by) end,
			damageBot = function(id, amount, by) return combat:damageBot(id, amount, by) end })
		combat = Combat.new({ bots = bots, sight = sight, alert = al, players = players, setup = opts.setup, explosives = (not opts.noExplosives) and ex or nil, classInfo = opts.classInfo, detector = opts.detector, hidesWeapon = opts.hidesWeapon,
			setStance = function(id, st) return pr:setStance(id, st) end, movePlayer = function(id, x, y, z) return pr:move(id, x, y, z) end,
			trespassStatus = opts.trespassStatus or function(id) return (tr:statusOf(id)) end, safePlaces = opts.safePlaces }, { enabled = opts.enabled ~= false, params = opts.params, seed = opts.seed })
		local function run(seconds) for _ = 1, math.floor(seconds / DT + 0.5) do l:advance(DT) bots:step(DT) sight:step(DT) tr:step(DT) al:step(DT) combat:step(DT) ex:step(DT) end end
		return combat, al, bots, pr, run, ex
	end
	local function botId(bots, i) return bots:all()[i].Id end

	do -- off by default
		local combat, al, bots, pr, run = live({ { X = -20 } }, { enabled = false })
		pr:setWeapon("p1", "drawn")
		run(4)
		check("combat: not opted in: the phase is Off", combat:phase() == "Off")
		check("combat: not opted in: a drawn weapon in plain view changes nothing (no events, no alert)", #combat:drainEvents() == 0 and al:level() == 0 and combat:knows(botId(bots, 1)) == nil)
		check("combat: not opted in: a noise is ignored", combat:noise("shot", 0, 0, 0, "p1") == 0)
	end

	do -- the opt-in key in the mission setup
		local combat = live({ { X = -20 } }, { enabled = false, setup = { BreachLockdown = "TwoPhase" } })
		check("combat: MissionSetup.BreachLockdown = \"TwoPhase\" turns it on", combat:phase() == "Calm")
		local off = live({ { X = -20 } }, { enabled = false, setup = { BreachLockdown = "OnePhase" } })
		check("combat: any other value leaves it off", off:phase() == "Off")
	end

	do -- a holstered or concealed weapon is not seen
		local combat, al, bots, pr, run = live({ { X = -20 } })
		check("combat: opted in it starts Calm", combat:phase() == "Calm")
		run(4)
		check("combat: a holstered weapon in plain view stays Calm", combat:phase() == "Calm" and #kinds(combat:drainEvents(), "WeaponSeen") == 0)
		check("combat: setWeapon rejects an unknown state", pr:setWeapon("p1", "bazooka") == false and pr:setWeapon("nobody", "drawn") == false)
		check("combat: concealed is not armed", pr:setWeapon("p1", "concealed") == true and Sight.propsPlayers(pr)()[1].Armed == false and Sight.propsPlayers(pr)()[1].Weapon == "concealed")
	end

	-- M9a.1: concealed weapons
	local function timeToAttacking(weapon, opts, disguise, seconds)
		local combat, al, bots, pr, run = live({ { X = -20 } }, opts)
		if disguise then pr:setDisguise("p1", disguise) end
		pr:setWeapon("p1", weapon)
		local t = 0
		while t < (seconds or 30) and combat:phase() ~= "Attacking" do
			run(0.25)
			t += 0.25
		end
		return combat:phase() == "Attacking" and t or nil, combat, al, bots
	end

	do
		local tDrawn = timeToAttacking("drawn", nil)
		local tConc, combat = timeToAttacking("concealed", nil)
		check("combat: a drawn weapon is noticed", tDrawn ~= nil, tDrawn)
		check("combat: an ordinary guard notices a concealed weapon too, when no disguise hides it [P]", tConc ~= nil, tConc)
		check("combat: ... in about ConcealedSlowdown (2) times as long as a drawn one", tDrawn ~= nil and tConc ~= nil and tConc >= tDrawn * 1.6 and tConc <= tDrawn * 2.6, tostring(tDrawn) .. " vs " .. tostring(tConc))
		local evs = combat:drainEvents()
		check("combat: ConcealedWeaponSeen then WeaponSeen, then Attacking", #kinds(evs, "ConcealedWeaponSeen") == 1 and #kinds(evs, "WeaponSeen") == 1 and combat:phase() == "Attacking")
		local fast = timeToAttacking("concealed", { params = { ConcealedSlowdown = 1 } })
		check("combat: ConcealedSlowdown = 1 makes it as quick as a drawn weapon", fast ~= nil and tDrawn ~= nil and math.abs(fast - tDrawn) <= 0.5, tostring(fast))
	end

	do -- a disguise that hides weapons protects against ordinary guards, not against detectors
		local hides = function(pl) return pl.Disguise == "Pro" end
		local never = timeToAttacking("concealed", { hidesWeapon = hides }, "Pro", 40)
		check("combat: a hiding disguise: an ordinary guard never notices a concealed weapon", never == nil)
		local seen, combat = timeToAttacking("concealed", { hidesWeapon = hides, detector = function() return "SetAlarmedWithAlert" end }, "Pro", 40)
		check("combat: ... but a detector guard does, whatever the disguise", seen ~= nil)
		local ev = kinds(combat:drainEvents(), "ConcealedWeaponSeen")[1]
		check("combat: ... and the event carries its reaction", ev ~= nil and ev.Reaction == "SetAlarmedWithAlert")
		local other = timeToAttacking("concealed", { hidesWeapon = hides }, "Guard", 40)
		check("combat: a disguise that does not hide weapons does not protect", other ~= nil)
	end

	do -- holstering in time resets the count; drawing is still instant
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:setWeapon("p1", "concealed")
		run(1.5)
		pr:setWeapon("p1", "holstered")
		run(10)
		check("combat: holstered before the guard is sure: nothing seen", combat:phase() == "Calm")
		pr:setWeapon("p1", "drawn")
		run(2)
		check("combat: ... and drawing afterwards is a normal sighting", combat:phase() == "Attacking")
	end

	-- M9b: the hostage pose
	local function searching(botDefs, opts)
		local combat, al, bots, pr, run = live(botDefs, opts)
		al:addAnomaly("Body", 0, 0, 0)
		local t = 0
		while combat:phase() ~= "Searching" and t < 20 do run(0.5) t += 0.5 end
		combat:drainEvents()
		return combat, al, bots, pr, run
	end
	local function stanceOf(pr, id) for _, p in ipairs(Sight.propsPlayers(pr)()) do if p.Id == id then return p.Stance end end end

	do -- refusals
		local calm, _, _, prC = live({ { X = -20 } })
		local ok, why = calm:lieDown("p1")
		check("pose: in Calm it is refused (NotSearching)", ok == false and why == "NotSearching")
		local off = live({ { X = -20 } }, { enabled = false })
		check("pose: not opted in it is refused (Off)", select(2, off:lieDown("p1")) == "Off")
		check("pose: an unknown player is refused (Gone)", select(2, calm:lieDown("nobody")) == "Gone")
		local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } })
		check("pose: the lockdown without a known weapon is Searching", combat:phase() == "Searching", combat:phase())
		pr:setWeapon("p1", "drawn")
		check("pose: with a drawn weapon it is refused (Armed)", select(2, combat:lieDown("p1")) == "Armed")
		pr:setWeapon("p1", "holstered")
		local tr = "allowed"
		local c2, _, _, pr2 = searching({ { X = -20 }, { X = -25 } }, { trespassStatus = function() return tr end })
		tr = "minor"
		check("pose: inside a trespass cell it is refused (Trespass)", select(2, c2:lieDown("p1")) == "Trespass")
		local c3, _, _, pr3, run3 = searching({ { X = -20 }, { X = -25 } })
		pr3:addPlayer("p2", -12, 0, 2)
		pr3:setWeapon("p2", "drawn")
		run3(3)
		check("pose: in Attacking it is refused (Attacking)", c3:phase() == "Attacking" and select(2, c3:lieDown("p1")) == "Attacking", c3:phase())
	end

	do -- lying down and standing up, stance reaches the sight layer
		local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } }, { safePlaces = {} })
		check("pose: lying down works in Searching", combat:lieDown("p1") == true and combat:posing("p1") and stanceOf(pr, "p1") == "lying")
		check("pose: PoseStarted is reported", #kinds(combat:drainEvents(), "PoseStarted") == 1)
		check("pose: standing up ends it", combat:standUp("p1") == true and not combat:posing("p1") and stanceOf(pr, "p1") == "stand")
		local ev = kinds(combat:drainEvents(), "PoseEnded")[1]
		check("pose: ... with the reason StoodUp", ev ~= nil and ev.Why == "StoodUp")
		check("pose: standing up when not lying does nothing", combat:standUp("p1") == false)
		check("pose: a lying player is harder to spot (range factor)", Sight.Defaults.StanceRange.lying < Sight.Defaults.StanceRange.crouch)
	end

	do -- a free guard helps up and escorts to the nearest safe place
		local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } }, { safePlaces = { { X = 40, Y = 0, Z = 0 }, { X = -80, Y = 0, Z = 60 } } })
		combat:lieDown("p1")
		run(40)
		local evs = combat:drainEvents()
		local helps, upEv, started, arrived = kinds(evs, "GuardHelps")[1], kinds(evs, "PlayerHelpedUp")[1], kinds(evs, "EscortStarted")[1], kinds(evs, "EscortArrived")[1]
		check("pose: a guard that sees the lying player goes to help", helps ~= nil and helps.Player == "p1")
		check("pose: it helps them up, after the hold time", upEv ~= nil and upEv.Time - helps.Time >= combat.Params.HelpUpSeconds, upEv and helps and (upEv.Time - helps.Time))
		check("pose: the pose ends with HelpedUp and the player stands", stanceOf(pr, "p1") == "stand" and #kinds(evs, "PoseEnded") == 1 and kinds(evs, "PoseEnded")[1].Why == "HelpedUp")
		check("pose: it escorts them to the NEAREST safe place", started ~= nil and started.X == 40 and started.Z == 0, started and started.X)
		check("pose: the escort arrives", arrived ~= nil)
		local px, py, pz = pr.Players.p1.Pos[1], pr.Players.p1.Pos[2], pr.Players.p1.Pos[3]
		check("pose: the player ends up at the safe place (moved along with the guard)", math.abs(px - 40) <= 4 and math.abs(pz) <= 4, px)
		check("pose: the guard goes back to its job (not stuck)", bots:bot(helps.Bot).Command ~= "Escorting")
	end

	do -- no safe place: it only helps up
		local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } }, { safePlaces = {} })
		combat:lieDown("p1")
		run(30)
		local evs = combat:drainEvents()
		check("pose: with no safe place the guard still helps them up", #kinds(evs, "PlayerHelpedUp") == 1 and #kinds(evs, "EscortStarted") == 0)
	end

	do -- the pose ends by itself
		local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } })
		combat:lieDown("p1")
		pr:setWeapon("p1", "drawn")
		run(0.2)
		local ev = kinds(combat:drainEvents(), "PoseEnded")[1]
		check("pose: drawing a weapon ends it (Armed)", ev ~= nil and ev.Why == "Armed" and not combat:posing("p1"))
		local c2, _, _, pr2, run2 = searching({ { X = -20 }, { X = -25 } })
		pr2:addPlayer("p2", -12, 0, 2)
		c2:lieDown("p1")
		pr2:setWeapon("p2", "drawn")
		run2(3)
		local ev2 = kinds(c2:drainEvents(), "PoseEnded")[1]
		check("pose: the phase turning Attacking ends it", ev2 ~= nil and ev2.Why == "Attacking" and stanceOf(pr2, "p1") == "stand", ev2 and ev2.Why)
		local tr = "allowed"
		local c3, _, _, pr3, run3 = searching({ { X = -20 }, { X = -25 } }, { trespassStatus = function() return tr end })
		c3:lieDown("p1")
		tr = "major"
		run3(0.2)
		local ev3 = kinds(c3:drainEvents(), "PoseEnded")[1]
		check("pose: entering a trespass cell ends it", ev3 ~= nil and ev3.Why == "Trespass")
	end

	do -- determinism
		local function trace()
			local combat, al, bots, pr, run = searching({ { X = -20 }, { X = -25 } }, { safePlaces = { { X = 40, Y = 0, Z = 0 } }, seed = 3 })
			combat:lieDown("p1")
			run(40)
			local t = {}
			for _, e in ipairs(combat:drainEvents()) do t[#t + 1] = e.Kind .. "@" .. string.format("%.2f", e.Time) .. ":" .. tostring(e.Player or "") end -- bot ids are left out: they come from a global counter in these tests
			return table.concat(t, "|")
		end
		check("pose: two runs give the same events", trace() == trace())
	end

	do -- a body is a lockdown, a lockdown is Searching (the camera/body triggers of M9a.1 need no new code)
		local combat, al, bots, pr, run = live({ { X = -20 } })
		al:addAnomaly("Body", 0, 0, 0)
		run(8)
		check("combat: a body that a guard sees raises the lockdown and the phase is Searching", al:level() >= 3 and combat:phase() == "Searching", tostring(al:level()) .. " " .. combat:phase())
	end

	do -- a drawn weapon is seen: Attacking, the guard flees and radios, the lockdown lands with its call
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:setWeapon("p1", "drawn")
		run(2)
		local evs = combat:drainEvents()
		check("combat: a drawn weapon in view is seen once", #kinds(evs, "WeaponSeen") == 1 and kinds(evs, "WeaponSeen")[1].Player == "p1")
		check("combat: ... the phase goes straight to Attacking", combat:phase() == "Attacking" and kinds(evs, "PhaseChanged")[1].Phase == "Attacking" and kinds(evs, "PhaseChanged")[1].Why == "WeaponSeen")
		local k = combat:knows(botId(bots, 1))
		check("combat: ... and the guard knows where the player is", k ~= nil and k.Player == "p1" and k.Source == "Sight" and math.abs(k.X - -10) < 1e-6)
		local aev = al:drainEvents()
		check("combat: ... it radios while it flees (BotRadioStarted), no lockdown yet", #kinds(aev, "BotRadioStarted") == 1 and kinds(aev, "BotRadioStarted")[1].Why == "WeaponSeen" and al:level() == 0)
		run(5)
		check("combat: ... the lockdown lands with the call", al:level() == 3)
		check("combat: ... and the phase stays Attacking", combat:phase() == "Attacking")
	end

	do -- Alert:fleeAndRadio refuses what it cannot do
		local combat, al, bots, pr, run = live({ { X = -20 } })
		check("combat: fleeAndRadio: an unknown player is refused", al:fleeAndRadio(botId(bots, 1), "nobody", "x") == false)
		check("combat: fleeAndRadio: a guard accepts once", al:fleeAndRadio(botId(bots, 1), "p1", "x") == true)
		check("combat: fleeAndRadio: ... and not again while it is already on the run", al:fleeAndRadio(botId(bots, 1), "p1", "x") == false)
		local c2, a2, b2 = live({ { X = -20 } })
		b2:setFlag(botId(b2, 1), "Dead", true)
		check("combat: fleeAndRadio: a dead guard is refused", a2:fleeAndRadio(botId(b2, 1), "p1", "x") == false)
	end

	do -- out of range, or a dead guard: nothing seen
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:move("p1", -140, 0, 0)
		pr:setWeapon("p1", "drawn")
		run(3)
		check("combat: a drawn weapon out of view range is not seen", combat:phase() == "Calm" and #kinds(combat:drainEvents(), "WeaponSeen") == 0)
		local c2, a2, b2, p2, r2 = live({ { X = -20 } })
		b2:setFlag(botId(b2, 1), "Dead", true)
		p2:setWeapon("p1", "drawn")
		r2(3)
		check("combat: a dead guard sees nothing", c2:phase() == "Calm")
	end

	do -- Searching: lockdown without a weapon seen, guards never know the player
		local combat, al, bots, pr, run = live({ { X = -20 } })
		al:lockdown("test")
		run(0.2)
		check("combat: lockdown with nobody armed: Searching", combat:phase() == "Searching" and kinds(combat:drainEvents(), "PhaseChanged")[1].Why == "Lockdown")
		check("combat: Searching: a noise is heard but does not tell the guard where the player is", combat:noise("shot", -10, 0, 0, "p1") == 1 and combat:knows(botId(bots, 1)) == nil)
		check("combat: ... the event says it was not aware", kinds(combat:drainEvents(), "NoiseHeard")[1].Aware == false)
		pr:setWeapon("p1", "drawn")
		run(2)
		check("combat: Searching: a drawn weapon seen makes it Attacking", combat:phase() == "Attacking" and combat:knows(botId(bots, 1)) ~= nil)
		check("combat: ... at lockdown the guard does not flee and radio again", #kinds(al:drainEvents(), "BotRadioStarted") == 0)
	end

	do -- hearing: kind and range
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:setWeapon("p1", "drawn")
		run(2)
		combat:drainEvents()
		check("combat: default hearing: a shot carries 80, a door 24, a footstep 16", combat:hearingRange("shot") == 80 and combat:hearingRange("door") == 24 and math.abs(combat:hearingRange("footstep") - 16) < 1e-9)
		check("combat: a shot 50 studs from the guard is heard", combat:noise("shot", 30, 0, 0, "p1") == 1)
		check("combat: a door 50 studs from the guard is not", combat:noise("door", 30, 0, 0, "p1") == 0)
		check("combat: a footstep 10 studs from the guard is", combat:noise("footstep", -10, 0, 0, "p1") == 1)
		check("combat: an unknown noise kind is ignored", combat:noise("whistle", 0, 0, 0, "p1") == 0)
		local k = combat:knows(botId(bots, 1))
		check("combat: Attacking: hearing refreshes where the guard thinks the player is", k.Source == "Noise:footstep" and k.X == -10)
		local c2 = live({ { X = 0 } }, { setup = { SoundTravelDistance = 200 } })
		check("combat: the mission's SoundTravelDistance scales the range", c2:hearingRange("shot") == 200 and c2:hearingRange("door") == 60)
	end

	do -- losing track
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:setWeapon("p1", "drawn")
		run(2)
		combat:drainEvents()
		pr:move("p1", -300, 0, 0)
		run(15)
		check("combat: out of sight for 15 s the guard still knows (LoseTrackSeconds 20)", combat:knows(botId(bots, 1)) ~= nil)
		run(7)
		local lost = kinds(combat:drainEvents(), "GuardLostTrack")
		check("combat: after 20 s without seeing or hearing it, the guard loses track", combat:knows(botId(bots, 1)) == nil and #lost == 1 and lost[1].Why == "timeout")
		check("combat: Attacking never falls back by itself", combat:phase() == "Attacking")
		local c2, a2, b2, p2, r2 = live({ { X = -20 } }, { params = { LoseTrackSeconds = 3 } })
		p2:setWeapon("p1", "drawn")
		r2(1.5)
		p2:move("p1", -300, 0, 0)
		r2(6)
		check("combat: LoseTrackSeconds is a parameter", c2:knows(botId(b2, 1)) == nil)
	end

	do -- a guard that goes down loses what it knew
		local combat, al, bots, pr, run = live({ { X = -20 } })
		pr:setWeapon("p1", "drawn")
		run(2)
		combat:drainEvents()
		bots:setFlag(botId(bots, 1), "Incapacitated", true)
		run(0.2)
		local lost = kinds(combat:drainEvents(), "GuardLostTrack")
		check("combat: an incapacitated guard drops what it knew", #lost == 1 and lost[1].Why == "out" and combat:knows(botId(bots, 1)) == nil)
	end

	do -- holstering and drawing again is a new sighting
		local combat, al, bots, pr, run = live({ { X = -20 } }, { params = { LoseTrackSeconds = 100 } })
		pr:setWeapon("p1", "drawn")
		run(2)
		pr:setWeapon("p1", "holstered")
		run(1)
		pr:setWeapon("p1", "drawn")
		run(2)
		check("combat: drawing the weapon again is seen again", #kinds(combat:drainEvents(), "WeaponSeen") == 2)
	end

	-------------------------------------------------------------------------------- M9c: what guards do once the lockdown has landed
	local function moves(evs, mode) local out = {} for _, e in ipairs(evs) do if e.Kind == "GuardMoves" and (mode == nil or e.Mode == mode) then out[#out + 1] = e end end return out end

	do -- Searching: every guard holds at its post
		local combat, al, bots, pr, run = live({ { X = -20 } })
		run(1)
		check("move: before the lockdown a guard is not touched", #moves(combat:drainEvents()) == 0 and bots:all()[1].Command == nil)
		al:lockdown("test")
		run(2)
		local m = moves(combat:drainEvents(), "Holding")
		check("move: at lockdown the guard is sent to hold at its nearest post", #m == 1 and math.abs(m[1].X - -20) < 1e-6)
		check("move: ... and holds there", bots:all()[1].State == "Holding")
		run(5)
		check("move: it is not sent again and again", #moves(combat:drainEvents()) == 0)
	end

	do -- Searching: a noise is investigated, then the guard goes back to the NEAREST post
		local combat, al, bots, pr, run = live({ { Route = { { X = -60 }, { X = -20 } } } })
		al:lockdown("test")
		run(3)
		combat:drainEvents()
		check("move: it starts at the first route node and holds at the nearest one (itself)", math.abs(bots:position(botId(bots, 1)) - -60) < 2)
		check("move: a noise 25 studs away is heard in Searching", combat:noise("shot", -35, 0, 0, "p1") == 1)
		run(0.2)
		local inv = moves(combat:drainEvents(), "Investigating")
		check("move: the guard goes to look at the noise", #inv == 1 and inv[1].X == -35)
		run(6)
		check("move: it gets there and looks around", math.abs(bots:position(botId(bots, 1)) - -35) < 3 and bots:all()[1].State == "Investigating", bots:all()[1].State)
		run(8)
		local back = moves(combat:drainEvents(), "Holding")
		check("move: after InvestigateSeconds it goes back to hold at the nearest post (-20, not -60)", #back == 1 and back[1].X == -20, back[1] and back[1].X)
		run(6)
		check("move: ... and is there", math.abs(bots:position(botId(bots, 1)) - -20) < 3 and bots:all()[1].State == "Holding")
		check("move: Searching never tells a guard where the player is", combat:knows(botId(bots, 1)) == nil)
	end

	do -- Attacking: not before the lockdown lands; then hunt; retarget; lose track; back to the post
		local combat, al, bots, pr, run = live({ { Route = { { X = -60 }, { X = -20 } } } })
		pr:setWeapon("p1", "drawn")
		run(2.5)
		check("move: a weapon seen below lockdown: the guard flees and radios, Combat does not move it", #moves(combat:drainEvents()) == 0 and al:level() == 0)
		run(6)
		check("move: the lockdown landed", al:level() == 3)
		local hunt = moves(combat:drainEvents(), "Hunting")
		check("move: then the guard hunts the position it knows (the player at -10)", #hunt >= 1 and math.abs(hunt[1].X - -10) < 1e-6, #hunt)
		run(12)
		check("move: it reaches the player", math.abs(bots:position(botId(bots, 1)) - -10) < 4 and bots:all()[1].State == "Hunting", bots:all()[1].State .. " x=" .. tostring(bots:position(botId(bots, 1))))
		combat:drainEvents()
		pr:move("p1", -2, 0, 0)
		run(2)
		local again = moves(combat:drainEvents(), "Hunting")
		check("move: the player moved 8 studs: the guard is sent again, to the new spot", #again == 1 and math.abs(again[1].X - -2) < 1e-6, #again)
		pr:move("p1", -2, 0, 3)
		run(2)
		check("move: a 3 stud move is not worth a new order", #moves(combat:drainEvents(), "Hunting") == 0)
		pr:move("p1", -400, 0, 0) -- out of sight and out of the way
		run(25)
		local lost = kinds(combat:drainEvents(), "GuardLostTrack")
		check("move: it loses track", #lost == 1 and combat:knows(botId(bots, 1)) == nil)
		run(8)
		check("move: ... and goes back to hold at its nearest post", bots:all()[1].State == "Holding" and math.abs(bots:position(botId(bots, 1)) - -20) < 5, bots:all()[1].State .. " x=" .. tostring(bots:position(botId(bots, 1))))
	end

	do -- a guard the alert is busy with, or one that is down, is not moved
		local combat, al, bots, pr, run = live({ { X = -20 }, { X = -40 } })
		al:lockdown("test")
		bots:setFlag(botId(bots, 2), "Dead", true)
		run(2)
		local m = moves(combat:drainEvents())
		check("move: a dead guard is not sent anywhere", #m == 1 and m[1].Bot == botId(bots, 1))
		pr:setWeapon("p1", "drawn")
		check("move: a guard in a reaction (here: fleeing and radioing) is left to the alert", al:fleeAndRadio(botId(bots, 1), "p1", "x") == true and al:busy(botId(bots, 1)) == true)
		run(0.2)
		check("move: ... so it is not given a Holding order meanwhile", #moves(combat:drainEvents()) == 0)
	end

	do -- off: nothing moves
		local combat, al, bots, pr, run = live({ { X = -20 } }, { enabled = false })
		al:lockdown("test")
		run(3)
		check("move: not opted in: lockdown moves nobody", #moves(combat:drainEvents()) == 0 and bots:all()[1].Command == nil)
	end

	-------------------------------------------------------------------------------- M9d: shooting, health, deaths
	local SURE = { HitChanceBase = 1, HitChanceMax = 1 } -- every round hits
	local function count(evs, kind, pred) local n = 0 for _, e in ipairs(evs) do if e.Kind == kind and (pred == nil or pred(e)) then n += 1 end end return n end
	-- lockdown first, so a weapon seen goes straight to Attacking with no flight; returns after the weapon was seen
	local function armedFight(opts)
		local combat, al, bots, pr, run, ex = live({ { X = -20 } }, opts)
		al:lockdown("test")
		pr:setWeapon("p1", "drawn")
		local waited = 0
		while combat:phase() ~= "Attacking" and waited < 5 do run(0.1) waited += 0.1 end
		return combat, al, bots, pr, run, ex
	end

	do
		local combat, al, bots, pr, run = armedFight({ params = SURE })
		combat:drainEvents()
		run(1)
		local evs = combat:drainEvents()
		local fired = count(evs, "GuardFired")
		check("shoot: the S97 fires 10 rounds a second [P]", fired >= 9 and fired <= 11, fired)
		check("shoot: every round names the weapon, the guard and the player", evs[1] ~= nil and evs[1].Kind == "GuardFired" and evs[1].Weapon == "S97" and evs[1].Player == "p1" and evs[1].Hit == true)
		run(3)
		combat:drainEvents()
		local hp, max = combat:playerHealth("p1")
		check("shoot: a whole S97 magazine (30 rounds x 0.5) takes 15 HP off a player [R: owner]", max == 100 and hp <= 85 + 1e-9 and hp >= 85 - 6, hp)
	end

	do -- exactly one magazine
		local combat, al, bots, pr, run = armedFight({ params = { HitChanceBase = 1, HitChanceMax = 1, Weapons = { S97 = { ReloadSeconds = 100 } } } })
		run(6)
		local evs = combat:drainEvents()
		check("shoot: with a long reload it stops after exactly 30 rounds, and says it is reloading", count(evs, "GuardFired") == 30 and count(evs, "GuardReloading") == 1, count(evs, "GuardFired"))
		check("shoot: 30 rounds that all hit = exactly 15 HP", math.abs(combat:playerHealth("p1") - 85) < 1e-9, combat:playerHealth("p1"))
	end

	do -- reload then shoot again
		local combat, al, bots, pr, run = armedFight({ params = SURE })
		run(3.3)
		local mag = count(combat:drainEvents(), "GuardFired")
		check("shoot: the first magazine is the 30 rounds", mag == 30, mag)
		run(2)
		check("shoot: for the next 2.5 s (the reload [P]) nothing is fired", count(combat:drainEvents(), "GuardFired") == 0)
		run(2)
		check("shoot: after the reload it fires again", count(combat:drainEvents(), "GuardFired") > 0)
	end

	do -- accuracy sharpens with time in sight, and misses happen
		local combat, al, bots, pr, run = armedFight({ params = { PlayerMaxHealth = 1e9 } })
		combat:drainEvents()
		run(40)
		local evs = combat:drainEvents()
		local fired, hits = count(evs, "GuardFired"), count(evs, "GuardFired", function(e) return e.Hit end)
		check("shoot: hit chance 0.15 sharpening to 0.6: over 40 s about half the rounds hit", fired > 200 and hits / fired > 0.35 and hits / fired < 0.62, hits .. "/" .. fired)
		local firstWindow, firstHits = 0, 0
		for i = 1, 10 do if evs[i] and evs[i].Kind == "GuardFired" then firstWindow += 1 if evs[i].Hit then firstHits += 1 end end end
		check("shoot: ... so the first rounds miss more than the later ones", firstWindow > 0 and firstHits / firstWindow < 0.5)
	end

	do -- the asymmetry: the player's S97 kills a guard in a few hits, a guard's S97 hardly hurts the player [R: owner]
		local combat, al, bots, pr, run = armedFight({ params = { HitChanceBase = 1, HitChanceMax = 1, Weapons = { S97 = { ReloadSeconds = 100 } } } })
		check("asymmetry: the S97 does 40 per round to a guard [P], and a guard's rounds are scaled by 0.0125", combat:weaponDamage("S97") == 40 and combat.Params.GuardDamageOutput == 0.0125 and combat:weaponDamage("nope") == nil)
		run(6)
		check("asymmetry: a whole magazine from a guard is 15 HP on the player", math.abs(combat:playerHealth("p1") - 85) < 1e-6, combat:playerHealth("p1"))
		local id = botId(bots, 1)
		combat:drainEvents()
		combat:damageBot(id, combat:weaponDamage("S97"), "p1")
		combat:damageBot(id, combat:weaponDamage("S97"), "p1")
		check("asymmetry: two of the player's rounds leave a placed guard (120 HP) alive", combat:botHealth(id) == 40 and #kinds(combat:drainEvents(), "BotDied") == 0)
		combat:damageBot(id, combat:weaponDamage("S97"), "p1")
		check("asymmetry: the third kills it", select(1, combat:botHealth(id)) == 0 and bots:all()[1].Flags.Dead == true)
		local c2, a2, b2, p2, r2 = armedFight({ params = { HitChanceBase = 1, HitChanceMax = 1, GuardDamageOutput = 1, Weapons = { S97 = { Damage = 0.5, ReloadSeconds = 100 } } } })
		r2(6)
		check("asymmetry: the two numbers are parameters (0.5 base, no scaling: still 15 HP)", math.abs(c2:playerHealth("p1") - 85) < 1e-6, c2:playerHealth("p1"))
	end

	do -- a player who goes down is left alone, until healed
		local combat, al, bots, pr, run = armedFight({ params = { HitChanceBase = 1, HitChanceMax = 1, PlayerMaxHealth = 1 } })
		run(3)
		local evs = combat:drainEvents()
		check("shoot: a player at 0 HP is down, once", count(evs, "PlayerDown") == 1 and select(3, combat:playerHealth("p1")) == true and combat:playerHealth("p1") == 0)
		local downAt = 0
		for i, e in ipairs(evs) do if e.Kind == "PlayerDown" then downAt = i end end
		check("shoot: ... and no round is fired at them afterwards", count({ table.unpack(evs, downAt + 1) }, "GuardFired") == 0)
		run(3)
		check("shoot: ... not even later", count(combat:drainEvents(), "GuardFired") == 0)
		combat:setPlayerHealth("p1", 1)
		run(2)
		check("shoot: healed above 0 they can be shot at again", count(combat:drainEvents(), "GuardFired") > 0)
	end

	do -- two players: the first goes down, an unrecognized second player is left alone until recognized
		local combat, al, bots, pr, run = armedFight({ params = SURE })
		pr:addPlayer("p2", -8, 0, 0)
		combat:setPlayerHealth("p1", 0)
		combat:drainEvents()
		run(1)
		local evs = combat:drainEvents()
		check("shoot: with the first player down, an unrecognized second player is NOT shot", count(evs, "GuardFired", function(e) return e.Player == "p2" end) == 0 and count(evs, "GuardFired", function(e) return e.Player == "p1" end) == 0)
		combat:recognize("p2", "MajorTrespass", botId(bots, 1))
		run(1)
		local evs2 = combat:drainEvents()
		check("shoot: once the second player is recognized, the guard shoots them even unarmed", count(evs2, "GuardFired", function(e) return e.Player == "p2" end) > 0 and count(evs2, "GuardFired", function(e) return e.Player == "p1" end) == 0)
	end

	do -- when it does NOT shoot
		local combat, al, bots, pr, run = live({ { X = -20 } }, { params = SURE })
		al:lockdown("test")
		run(4)
		check("shoot: Searching (lockdown, nobody armed): a guard that sees the player does not shoot", count(combat:drainEvents(), "GuardFired") == 0)
		local c2, a2, b2, p2, r2 = live({ { X = -20 } }, { params = SURE })
		p2:setWeapon("p1", "drawn")
		r2(3.5)
		check("shoot: Attacking but the lockdown has not landed: the guard is fleeing and radioing, not shooting", c2:phase() == "Attacking" and a2:level() == 0 and count(c2:drainEvents(), "GuardFired") == 0)
		local c3, a3, b3, p3, r3 = armedFight({ params = SURE })
		b3:setFlag(botId(b3, 1), "Dead", true)
		c3:drainEvents()
		r3(2)
		check("shoot: a dead guard does not shoot", count(c3:drainEvents(), "GuardFired") == 0)
		local c4, a4, b4, p4, r4 = armedFight({ params = SURE })
		p4:move("p1", -400, 0, 0)
		c4:drainEvents()
		r4(2)
		check("shoot: nobody in sight: nobody to shoot at", count(c4:drainEvents(), "GuardFired") == 0)
		local c5 = live({ { X = -20 } }, { enabled = false, params = SURE })
		check("shoot: not opted in: nothing is ever fired", count(c5:drainEvents(), "GuardFired") == 0)
	end

	do -- damage to a guard, death, health bar rule
		local combat, al, bots, pr, run = armedFight({ params = SURE })
		local id = botId(bots, 1)
		local hp, max, bar = combat:botHealth(id)
		check("health: a guard starts with its class health (120 for a placed guard [O]), no bar", hp == 120 and max == 120 and bar == false)
		combat:drainEvents()
		check("health: damage reported by the host lowers it", combat:damageBot(id, 50, "p1") == 70 and select(1, combat:botHealth(id)) == 70)
		check("health: ... with a BotHit event", count(combat:drainEvents(), "BotHit", function(e) return e.Bot == id and e.Damage == 50 and e.Health == 70 and e.By == "p1" end) == 1)
		check("health: lethal damage returns 0", combat:damageBot(id, 100, "p1") == 0)
		local evs = combat:drainEvents()
		check("health: ... the guard dies (BotDied) and is flagged Dead", count(evs, "BotDied") == 1 and bots:all()[1].Flags.Dead == true)
		run(1)
		check("health: a dead guard drops what it knew and stops shooting", combat:knows(id) == nil and count(combat:drainEvents(), "GuardFired") == 0)
		check("health: a dead guard cannot be hurt again", combat:damageBot(id, 1, "p1") == nil)
		check("health: an unknown guard cannot be hurt", combat:damageBot("nobody", 1, "p1") == nil)
		local off = live({ { X = -20 } }, { enabled = false })
		check("health: not opted in: the host's damage is ignored", off:damageBot("x", 1, "p1") == nil)
	end

	do -- class data: health, bar and DamageOutput come from the class table
		local info = { Health = 250, DamageOutput = 2, ShowsHealthBar = true }
		local combat, al, bots, pr, run = armedFight({ params = { HitChanceBase = 1, HitChanceMax = 1, Weapons = { S97 = { ReloadSeconds = 100 } } }, classInfo = function() return info end })
		local hp, max, bar = combat:botHealth(botId(bots, 1))
		check("health: a heavy guard (250 HP) shows a health bar", hp == 250 and max == 250 and bar == true)
		run(6)
		check("health: DamageOutput 2 doubles the damage: a magazine takes 30 HP", math.abs(combat:playerHealth("p1") - 70) < 1e-9, combat:playerHealth("p1"))
	end

	do -- the seeded stream: same seed = same shots, another seed = other shots
		local function shots(seed)
			local combat, al, bots, pr, run = armedFight({ seed = seed, params = { PlayerMaxHealth = 1e9 } })
			combat:drainEvents()
			run(10)
			local t = {}
			for _, e in ipairs(combat:drainEvents()) do if e.Kind == "GuardFired" then t[#t + 1] = e.Hit and "1" or "0" end end
			return table.concat(t)
		end
		local a, b, c = shots(7), shots(7), shots(8)
		check("shoot: the same seed fires the same hits and misses", a == b and #a > 50)
		check("shoot: another seed fires a different pattern", a ~= c)
	end

	do -- determinism
		local function trace()
			local combat, al, bots, pr, run = live({ { X = -20 }, { X = -40 } })
			pr:setWeapon("p1", "drawn")
			run(3)
			combat:noise("shot", 5, 0, 0, "p1")
			run(8)
			local index = {} -- bot ids come from a global counter of the test: compare by position in the list
			for i, b in ipairs(bots:all()) do index[b.Id] = i end
			local t = {}
			for _, e in ipairs(combat:drainEvents()) do t[#t + 1] = ("%s@%.2f:%s"):format(e.Kind, e.Time, tostring(e.Bot and index[e.Bot] or e.Phase or "")) end
			return table.concat(t, "|")
		end
		local a, b = trace(), trace()
		check("combat: two identical runs give identical events", a == b and #a > 0, a)
	end
	-------------------------------------------------------------------------------- M9e: grenades and C4
	local GRENADIER = function() return { Health = 150, DamageOutput = 1, Grenades = true, GrenadeInterval = { 2, 2 }, GrenadeRange = { 6, 25 } } end
	local TOUGH = { SURE = true, PlayerMaxHealth = 100000 }
	local function throws(combat, evs) return count(evs, "GuardThrows") end

	do
		local combat, al, bots, pr, run, ex = armedFight({ classInfo = GRENADIER, params = { PlayerMaxHealth = 100000 } })
		combat:drainEvents()
		run(10)
		local evs = combat:drainEvents()
		local th = {}
		for _, e in ipairs(evs) do if e.Kind == "GuardThrows" then th[#th + 1] = e end end
		check("grenade ai: a grenadier that knows where the player is (10 studs) throws every GrenadeInterval", #th >= 3 and #th <= 5, #th)
		check("grenade ai: each lands within the scatter of the known position", th[1] ~= nil and math.abs(th[1].X - (-10)) <= 1.5 + 1e-9 and math.abs(th[1].Z) <= 1.5 + 1e-9, th[1] and th[1].X)
		check("grenade ai: the grenades go off and hurt the player through hurtPlayer (PlayerHit, with the guard as source)", count(evs, "PlayerHit", function(e) return e.Damage > 1 end) >= 2)
		check("grenade ai: explosives are driven by the host (their own events)", #ex:drainEvents() > 0)
	end

	do -- range, class, phase, explosives
		local c1, a1, b1, p1, r1 = armedFight({ classInfo = GRENADIER, params = { PlayerMaxHealth = 100000 } })
		p1:move("p1", -17, 0, 0) -- 3 studs from the guard: closer than GrenadeRange 6
		c1:drainEvents()
		r1(8)
		check("grenade ai: a target closer than the minimum range is not grenaded", count(c1:drainEvents(), "GuardThrows") == 0)
		local c2, a2, b2, p2, r2 = armedFight({ classInfo = GRENADIER, params = { PlayerMaxHealth = 100000 } })
		p2:move("p1", 20, 0, 0) -- 40 studs: beyond GrenadeRange 25
		c2:drainEvents()
		r2(0.3)
		check("grenade ai: a target beyond the maximum range is not grenaded yet", count(c2:drainEvents(), "GuardThrows") == 0)
		r2(10)
		local ev2 = c2:drainEvents()
		local order = {}
		for _, e in ipairs(ev2) do if e.Kind == "GuardMoves" then order[#order + 1] = e.Mode end end
		check("grenade ai: it closes in until the player is in range, then holds (Covering) and throws", count(ev2, "GuardThrows") >= 1 and order[#order] == "Covering", table.concat(order, ","))
		local c3, a3, b3, p3, r3 = armedFight({ classInfo = function() return { Health = 120, DamageOutput = 1, Grenades = false } end, params = { PlayerMaxHealth = 100000 } })
		c3:drainEvents()
		r3(8)
		check("grenade ai: a class without grenades never throws", count(c3:drainEvents(), "GuardThrows") == 0)
		local c4, a4, b4, p4, r4 = armedFight({ classInfo = GRENADIER, noExplosives = true, params = { PlayerMaxHealth = 100000 } })
		c4:drainEvents()
		r4(8)
		check("grenade ai: with no explosives dependency nothing is thrown", count(c4:drainEvents(), "GuardThrows") == 0)
		local c5, a5, b5, p5, r5 = live({ { X = -20 } }, { classInfo = GRENADIER })
		p5:setWeapon("p1", "drawn")
		r5(0.5) -- below lockdown the guard flees and radios: Attacking has begun but the lockdown has not landed
		check("grenade ai: nothing is thrown before the lockdown has landed", count(c5:drainEvents(), "GuardThrows") == 0)
		local c6, a6, b6, p6, r6 = armedFight({ classInfo = function() return { Health = 150, DamageOutput = 1, Grenades = true, GrenadeInterval = { 12, 20 }, GrenadeRange = { 6, 25 } } end, params = { PlayerMaxHealth = 100000 } })
		c6:drainEvents()
		r6(11)
		check("grenade ai: with a 12 to 20 s interval nothing is thrown in the first 11 s", count(c6:drainEvents(), "GuardThrows") == 0)
		r6(10)
		check("grenade ai: ... and one has been thrown by 21 s", count(c6:drainEvents(), "GuardThrows") >= 1)
		local c7, a7, b7, p7, r7 = armedFight({ classInfo = function() return { Health = 150, DamageOutput = 0.5, Grenades = true, GrenadeInterval = { 2, 2 }, GrenadeRange = { 6, 25 } } end, params = { PlayerMaxHealth = 100000 } })
		c7:drainEvents()
		r7(6)
		local mx = 0
		for _, e in ipairs(c7:drainEvents()) do if e.Kind == "PlayerHit" and e.Damage > mx then mx = e.Damage end end
		check("grenade ai: the class DamageOutput scales the explosion (0.5: at most 30)", mx > 1 and mx <= 30 + 1e-9, mx)
	end

	do -- C4
		local HEAVY = function() return { Health = 250, DamageOutput = 1, PlantsC4 = true } end
		local combat, al, bots, pr, run, ex = armedFight({ classInfo = HEAVY, params = { PlayerMaxHealth = 100000 } })
		combat.Sight.canSee = function() return false end -- the heavy cannot see the player: it only knows where they are
		pr:move("p1", -14, 0, 0)
		combat:noise("shot", -14, 0, 0, "p1")
		combat:drainEvents()
		run(1)
		local evs = combat:drainEvents()
		check("c4 ai: a heavy that knows where the player is, cannot see them and is within 8 studs plants C4 where it stands", count(evs, "GuardPlants") == 1 and #ex:active() == 1, count(evs, "GuardPlants"))
		run(20)
		local later = combat:drainEvents()
		combat:noise("shot", -14, 0, 0, "p1") -- it lost track after 20 s: the player makes noise again
		check("c4 ai: it detonates and hurts the player through hurtPlayer", count(later, "PlayerHit", function(e) return e.Damage > 1 end) >= 1)
		check("c4 ai: it waits C4CooldownSeconds (30) before the next one", count(later, "GuardPlants") == 0)
		run(12)
		check("c4 ai: ... then plants again", count(combat:drainEvents(), "GuardPlants") >= 1)
	end

	do -- c4 only when out of sight, and only in range
		local HEAVY = function() return { Health = 250, DamageOutput = 1, PlantsC4 = true } end
		local combat, al, bots, pr, run = armedFight({ classInfo = HEAVY, params = { PlayerMaxHealth = 100000 } })
		combat:drainEvents()
		run(3)
		check("c4 ai: a heavy that SEES the player does not plant (it shoots)", count(combat:drainEvents(), "GuardPlants") == 0)
		local c2, a2, b2, p2, r2 = armedFight({ classInfo = HEAVY, params = { PlayerMaxHealth = 100000 } })
		c2.Sight.canSee = function() return false end
		p2:move("p1", -2, 0, 0)
		c2:noise("shot", 40, 0, 0, "p1") -- it knows a spot 60 studs away
		c2:drainEvents()
		r2(0.5)
		check("c4 ai: out of range of the known spot it does not plant", count(c2:drainEvents(), "GuardPlants") == 0)
	end

	do -- hurtPlayer
		local combat, al, bots, pr, run = armedFight({ params = { PlayerMaxHealth = 100 } })
		combat:drainEvents()
		check("hurt: hurtPlayer returns the health left", combat:hurtPlayer("p1", 30, "x") == 70)
		check("hurt: and reports PlayerHit with the source", count(combat:drainEvents(), "PlayerHit", function(e) return e.Bot == "x" and e.Damage == 30 and e.Health == 70 end) == 1)
		check("hurt: the last point down reports PlayerDown", combat:hurtPlayer("p1", 500, "x") == 0 and count(combat:drainEvents(), "PlayerDown") == 1)
		check("hurt: a player who is down cannot be hurt again", combat:hurtPlayer("p1", 5, "x") == nil)
		local off = live({ { X = -20 } }, { enabled = false })
		check("hurt: not opted in, nothing happens", off:hurtPlayer("p1", 5, "x") == nil)
	end

	do -- determinism
		local function trace()
			local combat, al, bots, pr, run = armedFight({ classInfo = GRENADIER, params = { PlayerMaxHealth = 100000 }, seed = 11 })
			combat:drainEvents()
			run(12)
			local t = {}
			for _, e in ipairs(combat:drainEvents()) do if e.Kind == "GuardThrows" then t[#t + 1] = string.format("%.3f,%.3f@%.2f", e.X, e.Z, e.Time) end end
			return table.concat(t, "|")
		end
		check("grenade ai: the same seed throws at the same spots and times", trace() == trace() and trace() ~= "")
	end

	-------------------------------------------------------------------------------- per-player recognition (radio descriptions)
	do -- weapon seen below lockdown: killed witness never describes; surviving witness describes p1 only
		local cKill, alKill, botsKill, prKill, runKill = live({ { X = -20 }, { X = -100 } }, { params = SURE })
		prKill:setWeapon("p1", "drawn")
		runKill(2) -- only guard 1 sees it and starts fleeing and radioing
		prKill:setWeapon("p1", "holstered")
		local witness = botId(botsKill, 1)
		check("recognize: weapon seen below lockdown starts a radio call before describing p1", alKill.Reaction[witness] ~= nil and not cKill:isRecognized("p1"))
		botsKill:setFlag(witness, "Dead", true)
		runKill(6)
		check("recognize: killing the witness before the call lands prevents description", not alKill:isDescribed("p1") and not cKill:isRecognized("p1"))
		alKill:lockdown("body")
		prKill:move("p1", -90, 0, 0) -- in view of the surviving guard 2 (at -100, facing +X)
		cKill:drainEvents()
		runKill(1.5)
		check("recognize: with no description, even in lockdown the surviving guard does NOT shoot unarmed p1", count(cKill:drainEvents(), "GuardFired") == 0)

		local cOk, alOk, botsOk, prOk, runOk = live({ { X = -20 }, { X = -24 } }, { params = SURE })
		prOk:addPlayer("p2", -12, 0, 1)
		prOk:setWeapon("p1", "drawn")
		runOk(6) -- call lands as Radio:WeaponSeen
		prOk:setWeapon("p1", "holstered") -- p1 is now unarmed
		cOk:drainEvents()
		runOk(1.5)
		local evs = cOk:drainEvents()
		check("recognize: once the radio call lands, guards recognize and shoot p1 even after holstering", cOk:isRecognized("p1") and count(evs, "GuardFired", function(e) return e.Player == "p1" end) > 0)
		check("recognize: ... and do NOT shoot unrecognized p2", not cOk:isRecognized("p2") and count(evs, "GuardFired", function(e) return e.Player == "p2" end) == 0)
	end

	do -- weapon seen in Searching: flips to Attacking, recognizes p1, still shoots p1 after holstering, ignores p2
		local combat, al, bots, pr, run = live({ { X = -20 } }, { params = SURE })
		pr:addPlayer("p2", -8, 0, 0)
		al:lockdown("body")
		run(0.2)
		check("recognize: body lockdown starts Searching with nobody recognized", combat:phase() == "Searching" and not combat:isRecognized("p1") and not combat:isRecognized("p2"))
		pr:setWeapon("p1", "drawn")
		run(1.5)
		check("recognize: weapon seen in Searching recognizes p1 and flips to Attacking", combat:phase() == "Attacking" and combat:isRecognized("p1") and not combat:isRecognized("p2"))
		pr:setWeapon("p1", "holstered")
		combat:drainEvents()
		run(1)
		local evs = combat:drainEvents()
		check("recognize: after holstering, p1 is still shot and tracked by sight", count(evs, "GuardFired", function(e) return e.Player == "p1" end) > 0 and combat:knows(botId(bots, 1)) ~= nil)
		check("recognize: unrecognized p2 is still ignored", count(evs, "GuardFired", function(e) return e.Player == "p2" end) == 0)
	end

	do -- radio descriptions from non-weapon lockdown paths
		local combat, al, bots, pr, run = live({ { X = -20 } }, { params = SURE })
		pr:addPlayer("p2", -8, 0, 0)
		al:radioIn(botId(bots, 1), "MajorTrespass", "p1")
		run(5)
		local evs = combat:drainEvents()
		check("recognize: MajorTrespass radio recognizes unarmed p1 and flips to Attacking", combat:phase() == "Attacking" and combat:isRecognized("p1") and count(evs, "PlayerRecognized", function(e) return e.Player == "p1" and e.Why == "MajorTrespass" end) == 1)
		check("recognize: guards shoot described p1 even with no weapon, not p2", count(evs, "GuardFired", function(e) return e.Player == "p1" end) > 0 and count(evs, "GuardFired", function(e) return e.Player == "p2" end) == 0)

		local cFar, alFar, botsFar, _, runFar = live({ { X = -20 } }, { params = SURE })
		alFar:radioIn(botId(botsFar, 1), "HostageRetaliation", nil) -- too far away: no description
		runFar(5)
		check("recognize: HostageRetaliation without a description stays Searching and does not shoot", cFar:phase() == "Searching" and not cFar:isRecognized("p1") and count(cFar:drainEvents(), "GuardFired") == 0)

		local cCam, alCam, botsCam, prCam, runCam = live({ { X = -20 } }, { params = SURE })
		alCam:addAnomaly("BrokenCamera", -10, 0, 0, "p1") -- guard at -20 facing +X sees both camera and p1 at -10
		runCam(8)
		check("recognize: witnessed non-body anomaly recognizes p1 (level 1 stays Calm until lockdown)", cCam:isRecognized("p1") and alCam:level() == 1 and cCam:phase() == "Calm")
		alCam:lockdown("test")
		cCam:drainEvents()
		runCam(1)
		check("recognize: ... and once lockdown lands, guards jump to Attacking and shoot p1", cCam:phase() == "Attacking" and count(cCam:drainEvents(), "GuardFired", function(e) return e.Player == "p1" end) > 0)
	end

	do -- recognized() returns a copy
		local combat = live({ { X = -20 } })
		combat:recognize("p1", "BannedReentry", "b1")
		local snap = combat:recognized()
		snap.p1.Why = "tampered"
		check("recognize: recognized() returns a defensive copy", combat:recognized().p1.Why == "BannedReentry")
	end

end
