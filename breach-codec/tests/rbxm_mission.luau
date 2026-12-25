--!nonstrict
-- Builds a Mission from a module made by tools/rbxm_to_lua.py. Returns nil when that (gitignored) module is absent.
local Mission = require("../BreachMission")
local Setup = require("../BreachSetup")

local function find(node, name)
	for _, c in ipairs(node.Children) do
		if c.Name == name then return c end
	end
	for _, c in ipairs(node.Children) do
		local f = find(c, name)
		if f then return f end
	end
	return nil
end

return function(tag)
	local ok, roots = pcall(require, "./_embedded_" .. tag)
	if not ok then return nil end
	local root = roots[1]
	if not find(root, "Cells") and find(root, "DebugMission") then root = find(root, "DebugMission") end
	local setupNode = find(root, "MissionSetup")
	local source = setupNode and (setupNode.Props.Source or setupNode.Props.Value)
	local mission = Mission.build({ Root = root, SetupSource = source, Warnings = {} })
	local setup, err
	if source then setup, err = Setup.parse(source) end
	return mission, setup, err
end
