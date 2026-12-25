--!nonstrict
--[==[
	BreachHacking (M10): the network graph, who has compromised what, and the hack lifecycle. Pure Luau.

	Rules. [R] = the owner (plays the game) or map data, [P] = a guess to correct.
	  * every PC / network device is a node (NetworkId); NetworkLink joins nodes [R]; links work both ways [P]
	  * a program runs only on a compromised node [R]
	  * without the Advanced Protocols perk (AP 0) a player can compromise, traverse, and run the mission's REQUIRED
	    program (PrimaryHack) [R]. Any other program needs AP >= max(1, Difficulty) [R: AP1..AP3, and Difficulty is that level]
	  * the Traversal perk compromises a node one link away from a node the player accessed directly [R]; it does not chain [P]
	  * the compromised state is shared by the team [P]
	  * DeployCost is taken from a shared pool only when opts.bandwidth is set (the economy is unknown) [P]

	    local H = Hacking.new({ logic = logic, mission = mission }, { bandwidth = nil })
	    H:setPerks("p1", { AP = 2, Traversal = true })
	    H:compromise("p1", 761)          -- the host says the player is at a computer of node 761
	    H:traverse("p1", 761, 157)
	    H:available("p1", 761)           -> { { Name, Id, NodeId, Level, Time, Cost, Primary }, ... }
	    H:start("p1", "ManagerCodeSearch", input) -> true | false, reason
	    H:step(dt)  H:drainEvents()
]==]
local Hacking = {}
Hacking.VERSION = "0.1.0"

local Sim = {}
Sim.__index = Sim

local function blank(v) return v == nil or v == "" end

local function walk(node, fn, disabled)
	disabled = disabled or node.Name == "Disabled"
	if not disabled then fn(node) end
	for _, c in ipairs(node.Children or {}) do walk(c, fn, disabled) end
end

function Hacking.new(deps, opts)
	opts = opts or {}
	local self = setmetatable({
		Logic = deps.logic, Nodes = {}, Hacks = {}, Active = {}, Perks = {}, Compromised = {}, Direct = {}, Deployed = {},
		Events = {}, Warnings = {}, Bandwidth = opts.bandwidth, Used = 0,
	}, Sim)
	local function nodeFor(id)
		local n = self.Nodes[id]
		if not n then
			n = { Id = id, Devices = {}, Links = {}, StatusVariables = {}, Disabled = {} }
			self.Nodes[id] = n
		end
		return n
	end
	local links = {}
	walk(deps.mission.Root, function(node)
		local a = node.Attrs or {}
		local id = tonumber(a.NetworkId)
		if id and id > 0 then
			local n = nodeFor(id)
			if a.Type == "HackingNodeStatus" or node.Name == "HackingNodeStatus" then
				if not blank(a.CompromisedVariable) then table.insert(n.StatusVariables, a.CompromisedVariable) end
				if not blank(a.DisabledVariable) then table.insert(n.Disabled, a.DisabledVariable) end
			else
				table.insert(n.Devices, node)
				if not blank(a.NodeStatusVariable) then table.insert(n.StatusVariables, a.NodeStatusVariable) end
			end
			for other in string.gmatch(tostring(a.NetworkLink or ""), "%d+") do
				table.insert(links, { id, tonumber(other) })
			end
		end
		if a.Type == "CustomHack" then
			table.insert(self.Hacks, {
				Id = node.Id or node.Path, Name = node.Name, NodeId = tonumber(a.NodeId), Primary = a.PrimaryHack == true,
				Difficulty = a.Difficulty, DeployTime = a.DeployTime, Cost = tonumber(a.DeployCost) or 0,
				Priority = tonumber(a.Priority) or 0, Attrs = a, Order = #self.Hacks + 1,
			})
		end
	end)
	for _, l in ipairs(links) do
		local a, b = self.Nodes[l[1]], self.Nodes[l[2]]
		if a and b and a ~= b then
			a.Links[b.Id], b.Links[a.Id] = true, true
		elseif not b and l[2] ~= 0 then
			table.insert(self.Warnings, ("node %d links to %d, which no device has"):format(l[1], l[2]))
		end
	end
	table.sort(self.Hacks, function(x, y)
		if x.Priority ~= y.Priority then return x.Priority < y.Priority end
		return x.Order < y.Order
	end)
	for _, h in ipairs(self.Hacks) do
		if h.NodeId and not self.Nodes[h.NodeId] then
			table.insert(self.Warnings, ("hack %s is on node %d, which no device has"):format(h.Name, h.NodeId))
			nodeFor(h.NodeId)
		end
	end
	return self
end

function Sim:emit(kind, fields)
	fields = fields or {}
	fields.Kind = kind
	table.insert(self.Events, fields)
end

function Sim:drainEvents()
	local e = self.Events
	self.Events = {}
	return e
end

-- an expression or number attribute -> value; `default` when blank or unreadable
function Sim:value(src, default)
	if blank(src) then return default end
	if type(src) ~= "string" then return src end
	local ok, v = pcall(function() return self.Logic:eval(src) end)
	if ok and v ~= nil then return v end
	return default
end

function Sim:truthy(src, default)
	local v = self:value(src, default)
	return v == true or (type(v) == "number" and v ~= 0) or (type(v) == "string" and v ~= "")
end

function Sim:setVar(name, value)
	if not blank(name) then self.Logic:set(name, value) end
end

function Sim:setPerks(playerId, perks)
	self.Perks[playerId] = { AP = math.clamp(math.floor(tonumber(perks and perks.AP) or 0), 0, 3), Traversal = perks ~= nil and perks.Traversal == true }
end

function Sim:perks(playerId)
	return self.Perks[playerId] or { AP = 0, Traversal = false }
end

function Sim:disabled(nodeId)
	local n = self.Nodes[nodeId]
	for _, v in ipairs(n and n.Disabled or {}) do
		if self:truthy(v, false) then return true end
	end
	return false
end

local function mark(self, playerId, n, how)
	if self.Compromised[n.Id] then return end
	self.Compromised[n.Id] = playerId
	for _, v in ipairs(n.StatusVariables) do self:setVar(v, 1) end
	self:emit("NodeCompromised", { Player = playerId, Node = n.Id, Via = how })
end

-- Direct access: the host has checked that the player is using a device of this node.
function Sim:compromise(playerId, nodeId)
	local n = self.Nodes[nodeId]
	if not n then return false, "no-such-node" end
	if self:disabled(nodeId) then return false, "disabled" end
	local open = #n.Devices == 0
	for _, d in ipairs(n.Devices) do
		if not self:truthy(d.Attrs.PhysicalAccessBlocked, false) then open = true end
	end
	if not open then return false, "access-blocked" end
	self.Direct[playerId] = self.Direct[playerId] or {}
	self.Direct[playerId][nodeId] = true
	mark(self, playerId, n, "direct")
	return true
end

function Sim:traverse(playerId, fromId, toId)
	local from, to = self.Nodes[fromId], self.Nodes[toId]
	if not from or not to then return false, "no-such-node" end
	if not self:perks(playerId).Traversal then return false, "no-traversal-perk" end
	if not (self.Direct[playerId] and self.Direct[playerId][fromId]) then return false, "no-access" end
	if not from.Links[toId] then return false, "not-linked" end
	if self:disabled(fromId) or self:disabled(toId) then return false, "disabled" end
	mark(self, playerId, to, "traversal")
	return true
end

function Sim:requiredLevel(hack)
	if hack.Primary then return 0 end
	return math.max(1, math.floor(tonumber(self:value(hack.Difficulty, 0)) or 0))
end

function Sim:canRun(playerId, hack)
	if not hack.NodeId or not self.Compromised[hack.NodeId] then return false, "not-compromised" end
	if self:disabled(hack.NodeId) then return false, "disabled" end
	if self.Deployed[hack.Id] then return false, "already-deployed" end
	if self.Active[hack.Id] then return false, "running" end
	if not self:truthy(hack.Attrs.Visible, true) then return false, "hidden" end
	if not blank(hack.Attrs.DisableReason) then return false, "disabled-by-map" end
	if self:perks(playerId).AP < self:requiredLevel(hack) then return false, "needs-advanced-protocols" end
	if self.Bandwidth and self.Used + hack.Cost > self.Bandwidth then return false, "no-bandwidth" end
	return true
end

function Sim:describe(h)
	return { Id = h.Id, Name = h.Name, NodeId = h.NodeId, Primary = h.Primary, Level = self:requiredLevel(h),
		Time = math.max(0, tonumber(self:value(h.DeployTime, 0)) or 0), Cost = h.Cost }
end

function Sim:available(playerId, nodeId)
	local out = {}
	for _, h in ipairs(self.Hacks) do
		if (nodeId == nil or h.NodeId == nodeId) and self:canRun(playerId, h) then
			table.insert(out, self:describe(h))
		end
	end
	return out
end

-- `key` is a hack's Id or Name. Maps reuse names (two LockdownHackLifted): the first one the player may run wins.
function Sim:find(playerId, key)
	local first
	for _, h in ipairs(self.Hacks) do
		if h.Id == key or h.Name == key then
			first = first or h
			if self:canRun(playerId, h) then return h end
		end
	end
	return first
end

function Sim:start(playerId, key, input)
	local h = self:find(playerId, key)
	if not h then return false, "no-such-hack" end
	local ok, why = self:canRun(playerId, h)
	if not ok then
		self:emit("HackRefused", { Player = playerId, Hack = h.Name, Why = why })
		return false, why
	end
	local need = h.Attrs.RequiresInput
	if not blank(need) then -- "{VariableName}": the code the player types must equal that variable [P]
		local var = string.match(need, "^{(.*)}$")
		local expected = var and self.Logic:get(var) or need
		if input == nil or tostring(input) ~= tostring(expected) then return false, "wrong-input" end
	end
	local time = self:describe(h).Time
	self.Used += h.Cost
	self.Active[h.Id] = { Hack = h, Player = playerId, Done = 0, Time = time }
	self:emit("HackStarted", { Player = playerId, Hack = h.Name, Node = h.NodeId, Time = time })
	return true
end

function Sim:cancel(playerId, key)
	for id, a in pairs(self.Active) do
		if a.Player == playerId and (a.Hack.Id == key or a.Hack.Name == key) then
			self.Active[id] = nil
			self.Used -= a.Hack.Cost
			self:setVar(a.Hack.Attrs.ProgressVariable, 0)
			self:emit("HackCancelled", { Player = playerId, Hack = a.Hack.Name })
			return true
		end
	end
	return false
end

function Sim:step(dt)
	for _, h in ipairs(self.Hacks) do -- hack order, so two runs give the same log
		local a = self.Active[h.Id]
		if a then
			local paused = self:truthy(h.Attrs.PauseCondition, false) or self:disabled(h.NodeId)
			if paused ~= (a.Paused == true) then
				a.Paused = paused
				self:emit(paused and "HackPaused" or "HackResumed", { Player = a.Player, Hack = h.Name })
			end
			if not paused then
				a.Done += dt
				local fraction = a.Time <= 0 and 1 or math.min(a.Done / a.Time, 1)
				self:setVar(h.Attrs.ProgressVariable, fraction)
				if fraction >= 1 - 1e-9 then
					self.Active[h.Id] = nil
					self.Deployed[h.Id] = true
					if h.Attrs.BlockDeallocation ~= true then self.Used -= h.Cost end
					self:setVar(h.Attrs.DeployedVariable, 1)
					self:setVar(h.Attrs.DeployedOnceVariable, 1)
					self:setVar(h.Attrs.IsDeployedVariable, 1)
					self:emit("HackDeployed", { Player = a.Player, Hack = h.Name, Node = h.NodeId, Suspicion = tonumber(h.Attrs.Suspicion) or 0 })
				end
			end
		end
	end
end

return Hacking
