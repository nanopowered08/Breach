--!nonstrict
-- BreachHacking: nodes, compromise, traversal, programs and levels.
local Hacking = require("../BreachHacking")
local World = require("../BreachWorld")

return function(check)
	local function node(name, attrs, children, class)
		return { ClassName = class or "Part", Name = name, Path = name, Attrs = attrs or {}, Children = children or {}, Props = {} }
	end
	local function hack(name, nodeId, extra)
		local a = { Type = "CustomHack", NodeId = nodeId, DeployTime = "2", DeployCost = 10, DeployedVariable = name .. "Done", Visible = "", PrimaryHack = false, Difficulty = "" }
		for k, v in extra or {} do a[k] = v end
		return node(name, a, nil, "BoolValue")
	end
	local vars = {}
	local logic = { set = function(_, n, v) vars[n] = v end, get = function(_, n) return vars[n] or 0 end,
		eval = function(_, src) if tonumber(src) then return tonumber(src) end return vars[src] or 0 end }
	local root = node("root", {}, {
		node("Props", {}, {
			node("HackableComputer", { NetworkId = 1, NetworkLink = "2" }),
			node("NetworkSwitch", { NetworkId = 2 }),
			node("SecurityCamera", { NetworkId = 3, NetworkLink = "2" }),
			node("Laptop", { NetworkId = 4, PhysicalAccessBlocked = "1" }),
		}),
		node("StateComponents", {}, {
			hack("Required", 1, { PrimaryHack = true, Difficulty = "2" }),
			hack("Easy", 1),
			hack("Hard", 1, { Difficulty = "3" }),
			hack("Coded", 2, { RequiresInput = "{Code}" }),
			hack("Stopper", 1, { PauseCondition = "Halt", PrimaryHack = true }),
			node("HackingNodeStatus", { Type = "HackingNodeStatus", NetworkId = 2, CompromisedVariable = "SwitchOwned", DisabledVariable = "SwitchOff" }, nil, "BoolValue"),
		}),
		node("Disabled", {}, { hack("Ignored", 1) }),
	})
	local H = Hacking.new({ logic = logic, mission = { Root = root } })
	check("hack: nodes and two-way links are read from NetworkId/NetworkLink", H.Nodes[2].Links[1] and H.Nodes[2].Links[3] and H.Nodes[1].Links[2])
	check("hack: components under Disabled are inert", #H.Hacks == 5)
	check("hack: nothing runs on a node that is not compromised", #H:available("p") == 0 and select(2, H:start("p", "Required")) == "not-compromised")
	check("hack: a blocked computer cannot be compromised", select(2, H:compromise("p", 4)) == "access-blocked")
	check("hack: direct compromise", H:compromise("p", 1) == true)
	local names = {}
	for _, h in H:available("p", 1) do names[h.Name] = true end
	check("hack: without Advanced Protocols only the required programs run", names.Required and names.Stopper and not names.Easy and not names.Hard)
	check("hack: without Traversal a neighbour stays closed", select(2, H:traverse("p", 1, 2)) == "no-traversal-perk")
	H:setPerks("p", { AP = 1, Traversal = true })
	local at1 = {}
	for _, h in H:available("p", 1) do at1[h.Name] = true end
	check("hack: AP1 opens level 1 programs, not level 3", at1.Easy and not at1.Hard)
	check("hack: traversal reaches one link away and sets the status variable", H:traverse("p", 1, 2) == true and vars.SwitchOwned == 1)
	check("hack: traversal does not chain", select(2, H:traverse("p", 2, 3)) == "no-access")
	check("hack: a code is needed where RequiresInput says so", select(2, H:start("p", "Coded", "1")) == "wrong-input")
	vars.Code = 4821
	check("hack: the right code starts it", H:start("p", "Coded", "4821") == true)
	H:step(1)
	check("hack: it deploys only after DeployTime", vars.CodedDone == nil)
	H:step(1)
	check("hack: deployed: the variable is written and it cannot run twice", vars.CodedDone == 1 and select(2, H:start("p", "Coded", "4821")) == "already-deployed")
	H:start("p", "Stopper")
	vars.Halt = 1
	H:step(5)
	check("hack: PauseCondition pauses progress", vars.StopperDone == nil)
	vars.Halt = 0
	H:step(2)
	check("hack: and it resumes", vars.StopperDone == 1)
	H:start("p", "Easy")
	check("hack: cancel", H:cancel("p", "Easy") == true and select(1, H:start("p", "Easy")) == true)
	vars.SwitchOff = 1
	check("hack: a disabled node refuses", select(2, H:compromise("p", 2)) == "disabled")

	local door = { Attrs = { PathReq1 = "BasicKeycard SecurityKeycard", PathReq2 = "Never", PathIgnoreOpen = 1, PathRecover = 1 } }
	check("door: one matching item is enough", World.doorAllows(door, 1, { items = { SecurityKeycard = true } }))
	check("door: no item, no entry", not World.doorAllows(door, 1, { items = {} }))
	check("door: ignored while open, on the flagged side", World.doorAllows(door, 1, { open = true }))
	check("door: recovery", World.doorAllows(door, 1, { recovering = true }))
	check("door: Never beats everything", not World.doorAllows(door, 2, { recovering = true, open = true, items = { BasicKeycard = true } }))
	check("door: Combat doors are for combat bots", World.doorAllows({ Attrs = { PathReq1 = "Combat NoRecover" } }, 1, { combat = true }) and not World.doorAllows({ Attrs = { PathReq1 = "Combat" } }, 1, {}))
end
