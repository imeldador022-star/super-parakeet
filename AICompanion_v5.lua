local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local TextChatService = game:GetService("TextChatService")
local StarterGui = game:GetService("StarterGui")
local RunService = game:GetService("RunService")
local PathfindingService = game:GetService("PathfindingService")
local UserInputService = game:GetService("UserInputService")
local SoundService = game:GetService("SoundService")
local VoiceChatService = game:GetService("VoiceChatService")

local LocalPlayer = Players.LocalPlayer

local CONFIG = {
	API_KEY = "YOUR_GROQ_API_KEY_HERE",
	MODEL = "openai/gpt-oss-20b",
	OWNERS = { "Deric_dador" },
	PREFIX = "",
	WAKE_WORD = "",
	VOICE_ON_START = true,
	PERSONALITY = "friendly and casual",
	COOLDOWN = 1.5,
	FOLLOW_DISTANCE = 5,
	ORBIT_RADIUS = 8,
	GUARD_RANGE = 15,
	GREET_RANGE = 12,
	WANDER_RADIUS = 30,
	MEMORY_TURNS = 4,
	MAX_ACTIONS = 10,
	SHOW_NOTIFICATIONS = true,
	TRY_CHAT_REPLY = true,
	SHOW_PANEL = true,
}

local env = (getgenv and getgenv()) or _G
if env.StopGroqAI then
	env.StopGroqAI()
end

local httpRequest = request or http_request or (syn and syn.request) or (fluxus and fluxus.request)
if not httpRequest then
	warn("[GroqAI] Your executor does not support request() / http_request().")
	return
end

local GROQ_URL = "https://api.groq.com/openai/v1/chat/completions"
local SAVE_FILE = "GroqAI_save.json"
local PLACE_KEY = tostring(game.PlaceId)
local FLAT = Vector3.new(1, 0, 1)
local DARK = Color3.fromRGB(45, 47, 60)
local GREEN = Color3.fromRGB(45, 140, 95)
local PURPLE = Color3.fromRGB(100, 80, 230)
local RED = Color3.fromRGB(190, 60, 70)

local FORMATION_ORDER = { "near", "behind", "left", "right", "front" }
local FORMATIONS = {
	near = Vector3.new(0, 0, 0),
	behind = Vector3.new(0, 0, 1),
	left = Vector3.new(-1, 0, 0),
	right = Vector3.new(1, 0, 0),
	front = Vector3.new(0, 0, -1),
}

local STOP_WORDS = { ["stop"] = true, ["stop it"] = true, ["cancel"] = true, ["halt"] = true, ["tigil"] = true }

local QUICK_COMMANDS = {
	["follow me"] = "follow",
	["come"] = "come",
	["come here"] = "come",
	["guard me"] = "guard",
	["wander"] = "wander",
	["patrol"] = "patrol",
	["jump"] = "jump",
	["sit"] = "sit",
	["stand up"] = "stand",
	["dance"] = "dance",
	["go back"] = "goback",
}

local MOVEMENT_ANIMATIONS = {
	idle = true, walk = true, run = true, jump = true, fall = true, climb = true,
	swim = true, swimidle = true, sit = true, toolnone = true, mood = true, pose = true,
}

local SYSTEM_PROMPT = [==[
You control a Roblox character. Turn the speaker's message (any language) into JSON only:
{"actions":[{"type":"..."}],"append":false,"reply":"short reply under 80 characters, in the speaker's language"}

Action types and their fields:
follow, guard, orbit, mimic {target, seconds optional}: guard protects the target, mimic copies their jumps, sitting, tools and emotes
come {target}
wander {seconds optional}
patrol {points optional list of spot names, seconds optional}: walk saved spots in a loop
goto {name}: walk to a saved spot
save {name}: save where the speaker stands
forget_spot {name}
formation {name: near, behind, left, right or front}: where to walk while following
goback, stop, sit, stand, unequip
face {target}
jump {count 1-10}
spin {seconds}
dance {count 1-3 picks the style}
emote {name: wave, point, cheer or laugh}
equip {name}
use {count 1-10}: click the held tool
wait {seconds}
greet {on: true or false}: greet players who come near
personality {name: how you should talk from now on}
friend_add {target}, friend_remove {target}: who else may give commands
queue: show waiting tasks
reset: only if explicitly asked to respawn

"target" is "me", "nearest", or a name from the player list.
Chain actions in order. "seconds" limits how long a movement lasts before the next action.
"append" is true only when the speaker wants this after the current tasks.
Use the conversation history for words like "again", "him" or "her".
If a voice message is ordinary talk not meant for you, return no actions and an empty reply.
If you cannot do something, say so in the reply.
]==]

local running = true
local connections = {}
local history = {}
local recentReplies = {}
local seenMessages = {}
local greeted = {}
local queue = {}
local stored = {}
local ui = {}
local mode = nil
local pending = nil
local returnPosition = nil
local greeting = false
local busy = false
local queueRunning = false
local generation = 0
local requestId = 0
local lastRequestTime = 0
local lastGreetCheck = 0
local lastGreet = 0
local lastThreatAlert = 0

local save = { friends = {}, waypoints = {}, personality = nil, formation = "near" }
local nav = { token = 0, waypoints = nil, index = 1, goal = nil, computedAt = 0, lastPosition = nil, lastCheck = 0 }
local voice = { source = "off", token = 0, objects = {}, connections = {}, stt = nil, detected = false, heard = false, warned = false, startedAt = 0 }

local function connect(signal, callback)
	local connection = signal:Connect(callback)
	table.insert(connections, connection)
	return connection
end

local function trim(text)
	return (string.match(tostring(text or ""), "^%s*(.-)%s*$"))
end

local function getCharacter()
	local character = LocalPlayer.Character
	if not character then return nil end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local root = character:FindFirstChild("HumanoidRootPart")
	if not (humanoid and root) or humanoid.Health <= 0 then return nil end
	return humanoid, root, character
end

local function getRoot(player)
	local character = player and player.Character
	return character and character:FindFirstChild("HumanoidRootPart")
end

local function flatDistance(a, b)
	return ((a - b) * FLAT).Magnitude
end

local function log(text)
	print("[GroqAI]", text)
	if ui.log then
		ui.log.Text = tostring(text)
	end
end

local function notify(title, text)
	if not CONFIG.SHOW_NOTIFICATIONS then return end
	pcall(function()
		StarterGui:SetCore("SendNotification", { Title = title, Text = tostring(text), Duration = 3 })
	end)
end

local function sendReply(text)
	if type(text) ~= "string" or text == "" then return end
	local cut = utf8.offset(text, 181)
	if cut then
		text = string.sub(text, 1, cut - 1)
	end
	log(text)
	notify("AI Control", text)

	if CONFIG.TRY_CHAT_REPLY then
		recentReplies[text] = os.clock()
		task.spawn(function()
			pcall(function()
				local channels = TextChatService:FindFirstChild("TextChannels")
				local general = channels and channels:FindFirstChild("RBXGeneral")
				if general then
					general:SendAsync(text)
				end
			end)
		end)
	end
end

local function nameIndex(list, name)
	local q = string.lower(tostring(name))
	for index, value in ipairs(list) do
		if string.lower(tostring(value)) == q then
			return index
		end
	end
	return nil
end

local function isMain(player)
	return nameIndex(CONFIG.OWNERS, player.Name) ~= nil
end

local function isAllowed(player)
	return isMain(player) or nameIndex(save.friends, player.Name) ~= nil
end

local function canManage(player)
	return player == LocalPlayer or isMain(player)
end

local function otherOwner()
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer and isMain(player) then
			return player
		end
	end
	return nil
end

local function panelSpeaker()
	return otherOwner() or LocalPlayer
end

local function loadSave()
	if not (readfile and isfile) then return end
	local ok, err = pcall(function()
		if not isfile(SAVE_FILE) then return end
		stored = HttpService:JSONDecode(readfile(SAVE_FILE))
		save.friends = stored.friends or {}
		save.personality = stored.personality
		save.formation = FORMATIONS[stored.formation or "near"] and stored.formation or "near"
		save.waypoints = stored.places and stored.places[PLACE_KEY] or {}
	end)
	if not ok then
		warn("[GroqAI] Could not load save:", err)
	end
end

local function persist()
	if not writefile then return end
	pcall(function()
		stored.friends = save.friends
		stored.personality = save.personality
		stored.formation = save.formation
		stored.places = stored.places or {}
		stored.places[PLACE_KEY] = save.waypoints
		writefile(SAVE_FILE, HttpService:JSONEncode(stored))
	end)
end

local function spotIndex(name)
	local q = string.lower(trim(name))
	for index, spot in ipairs(save.waypoints) do
		if string.lower(spot.name) == q then
			return index
		end
	end
	return nil
end

local function findSpot(name)
	local index = spotIndex(name)
	if index then return save.waypoints[index] end
	local q = string.lower(trim(name))
	if q == "" then return nil end
	for _, spot in ipairs(save.waypoints) do
		if string.find(string.lower(spot.name), q, 1, true) then
			return spot
		end
	end
	return nil
end

local function spotPosition(spot)
	return Vector3.new(spot.x, spot.y, spot.z)
end

local function saveSpot(name, player)
	local root = getRoot(player) or getRoot(LocalPlayer)
	if not root then return end
	name = string.sub(trim(name), 1, 30)
	if name == "" then
		local number = 1
		while spotIndex("spot" .. number) do
			number += 1
		end
		name = "spot" .. number
	end
	local position = root.Position
	local entry = { name = name, x = position.X, y = position.Y, z = position.Z }
	local index = spotIndex(name)
	if index then
		save.waypoints[index] = entry
	else
		table.insert(save.waypoints, entry)
	end
	persist()
	log("Saved spot: " .. name)
end

local function resetNav()
	nav.token += 1
	nav.waypoints = nil
	nav.index = 1
	nav.goal = nil
	nav.computedAt = 0
	nav.lastPosition = nil
	nav.lastCheck = os.clock()
end

local function stopWalking()
	local humanoid, root = getCharacter()
	if humanoid then
		humanoid:MoveTo(root.Position)
	end
	nav.lastPosition = nil
end

local function halt()
	local old = mode
	mode = nil
	if old and old.connection then
		old.connection:Disconnect()
	end
	resetNav()
	stopWalking()
end

local function faceToward(position)
	local _, root = getCharacter()
	if not root then return end
	local look = Vector3.new(position.X, root.Position.Y, position.Z)
	if (look - root.Position).Magnitude > 0.5 then
		root.CFrame = CFrame.lookAt(root.Position, look)
	end
end

local function hasClearLine(root, goal, ignore)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local filter = { LocalPlayer.Character }
	if ignore then
		table.insert(filter, ignore)
	end
	params.FilterDescendantsInstances = filter
	return workspace:Raycast(root.Position, goal - root.Position, params) == nil
end

local function computePath(from, to)
	local path = PathfindingService:CreatePath({ AgentRadius = 2, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 })
	local ok = pcall(function()
		path:ComputeAsync(from, to)
	end)
	if ok and path.Status == Enum.PathStatus.Success then
		return path:GetWaypoints()
	end
	return nil
end

local function navigate(goal, ignore)
	local humanoid, root = getCharacter()
	if not humanoid then return end

	if humanoid.Sit then
		humanoid.Sit = false
		humanoid.Jump = true
	end

	local now = os.clock()
	local stuck = false
	if now - nav.lastCheck >= 0.7 then
		if nav.lastPosition and (root.Position - nav.lastPosition).Magnitude < 0.6 then
			stuck = true
			humanoid.Jump = true
		end
		nav.lastPosition = root.Position
		nav.lastCheck = now
	end

	local offset = goal - root.Position
	if not stuck and offset.Magnitude < 30 and math.abs(offset.Y) < 3 and hasClearLine(root, goal, ignore) then
		nav.waypoints = nil
		humanoid:MoveTo(goal)
		return
	end

	local goalMoved = not nav.goal or (nav.goal - goal).Magnitude > 6
	if now - nav.computedAt > 1 and (stuck or goalMoved or not nav.waypoints) then
		local token = nav.token
		nav.computedAt = now
		nav.goal = goal
		local waypoints = computePath(root.Position, goal)
		if not running or token ~= nav.token then return end
		nav.waypoints = waypoints
		nav.index = 2
	end

	local waypoint = nav.waypoints and nav.waypoints[nav.index]
	while waypoint and flatDistance(waypoint.Position, root.Position) <= 3 do
		nav.index += 1
		waypoint = nav.waypoints[nav.index]
	end

	if waypoint then
		if waypoint.Action == Enum.PathWaypointAction.Jump then
			humanoid.Jump = true
		end
		humanoid:MoveTo(waypoint.Position)
	else
		nav.waypoints = nil
		humanoid:MoveTo(goal)
	end
end

local function nearestPlayer()
	local _, root = getCharacter()
	if not root then return nil end
	local best, bestDistance = nil, math.huge
	for _, player in ipairs(Players:GetPlayers()) do
		local other = player ~= LocalPlayer and getRoot(player)
		if other then
			local distance = (other.Position - root.Position).Magnitude
			if distance < bestDistance then
				best, bestDistance = player, distance
			end
		end
	end
	return best
end

local function findPlayer(query, speaker)
	local q = string.lower(trim(query))
	if q == "" or q == "me" then return speaker end
	if q == "nearest" then return nearestPlayer() end
	for _, player in ipairs(Players:GetPlayers()) do
		if string.lower(player.Name) == q or string.lower(player.DisplayName) == q then
			return player
		end
	end
	for _, player in ipairs(Players:GetPlayers()) do
		if string.find(string.lower(player.Name), q, 1, true) or string.find(string.lower(player.DisplayName), q, 1, true) then
			return player
		end
	end
	return nil
end

local function resolveTarget(query, speaker)
	local target = findPlayer(query, speaker)
	if target == LocalPlayer then
		return nearestPlayer()
	end
	return target
end

local function getTools()
	local list = {}
	local containers = { LocalPlayer.Character, LocalPlayer:FindFirstChildOfClass("Backpack") }
	for _, container in pairs(containers) do
		for _, item in ipairs(container:GetChildren()) do
			if item:IsA("Tool") then
				table.insert(list, item)
			end
		end
	end
	return list
end

local function findTool(name)
	local q = string.lower(trim(name))
	if q == "" then return nil end
	for _, tool in ipairs(getTools()) do
		if string.find(string.lower(tool.Name), q, 1, true) then
			return tool
		end
	end
	return nil
end

local function heldTool()
	local character = LocalPlayer.Character
	return character and character:FindFirstChildOfClass("Tool")
end

local function playEmote(name)
	local humanoid, _, character = getCharacter()
	if not humanoid then return end
	pcall(function()
		local animate = character:FindFirstChild("Animate")
		local bindable = animate and animate:FindFirstChild("PlayEmote")
		if bindable then
			bindable:Invoke(name)
		else
			humanoid:PlayEmote(name)
		end
	end)
end

local function isMovementAnimation(character, animationId)
	local animate = character:FindFirstChild("Animate")
	if not animate then return false end
	for _, item in ipairs(animate:GetDescendants()) do
		if item:IsA("Animation") and item.AnimationId == animationId then
			return MOVEMENT_ANIMATIONS[string.lower(item.Parent.Name)] == true
		end
	end
	return false
end

local function copyAnimation(target, track)
	if not mode or mode.kind ~= "mimic" or mode.target ~= target then return end
	local animation = track.Animation
	local character = target.Character
	if not (animation and character) or isMovementAnimation(character, animation.AnimationId) then return end

	local tool = heldTool()
	if tool and character:FindFirstChildOfClass("Tool") then
		tool:Activate()
		return
	end

	local humanoid = getCharacter()
	local animator = humanoid and humanoid:FindFirstChildOfClass("Animator")
	if not animator then return end
	local copy = animator:LoadAnimation(animation)
	copy.Priority = Enum.AnimationPriority.Action
	copy:Play()
	track.Stopped:Once(function()
		copy:Stop()
	end)
end

local function followTarget(root, targetRoot, formation)
	if formation == "near" then
		if (targetRoot.Position - root.Position).Magnitude > CONFIG.FOLLOW_DISTANCE then
			navigate(targetRoot.Position, targetRoot.Parent)
		else
			stopWalking()
		end
		return
	end
	local goal = targetRoot.CFrame:PointToWorldSpace(FORMATIONS[formation] * CONFIG.FOLLOW_DISTANCE)
	if flatDistance(goal, root.Position) > 2 or math.abs(goal.Y - root.Position.Y) > 4 then
		navigate(goal, targetRoot.Parent)
	else
		stopWalking()
	end
end

local function updateMimic(current, humanoid, root, targetHumanoid, targetRoot)
	local animator = targetHumanoid:FindFirstChildOfClass("Animator")
	if animator and animator ~= current.animator then
		if current.connection then
			current.connection:Disconnect()
		end
		current.animator = animator
		current.connection = animator.AnimationPlayed:Connect(function(track)
			pcall(copyAnimation, current.target, track)
		end)
	end

	if targetRoot.AssemblyLinearVelocity.Y > 20 and os.clock() - (current.jumpedAt or 0) > 0.8 then
		current.jumpedAt = os.clock()
		humanoid.Jump = true
	end

	local tool = targetRoot.Parent:FindFirstChildOfClass("Tool")
	local toolName = tool and tool.Name or ""
	if toolName ~= current.toolName then
		current.toolName = toolName
		if toolName == "" then
			humanoid:UnequipTools()
		else
			local mine = findTool(toolName)
			if mine then
				humanoid:EquipTool(mine)
			end
		end
	end

	local sitting = targetHumanoid.Sit or targetHumanoid.SeatPart ~= nil
	if sitting and (targetRoot.Position - root.Position).Magnitude <= CONFIG.FOLLOW_DISTANCE + 4 then
		if not humanoid.Sit then
			stopWalking()
			humanoid.Sit = true
			current.sat = true
		end
	else
		if current.sat then
			current.sat = false
			humanoid.Sit = false
			humanoid.Jump = true
		end
		followTarget(root, targetRoot, save.formation)
	end
end

local function findThreat(target, targetRoot)
	local best, bestDistance = nil, CONFIG.GUARD_RANGE
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer and player ~= target and not isAllowed(player) then
			local other = getRoot(player)
			if other then
				local distance = (other.Position - targetRoot.Position).Magnitude
				if distance < bestDistance then
					best, bestDistance = player, distance
				end
			end
		end
	end
	return best
end

local function updateGuard(current, root, targetRoot)
	local threat = findThreat(current.target, targetRoot)
	if not threat then
		current.threat = nil
		followTarget(root, targetRoot, "behind")
		return
	end

	local threatRoot = getRoot(threat)
	local direction = (threatRoot.Position - targetRoot.Position) * FLAT
	if direction.Magnitude < 0.5 then
		direction = Vector3.new(0, 0, 1)
	end
	local goal = targetRoot.Position + direction.Unit * math.min(4, direction.Magnitude * 0.5)

	if current.threat ~= threat and os.clock() - lastThreatAlert > 8 then
		lastThreatAlert = os.clock()
		log(threat.DisplayName .. " is close!")
		notify("Guard", threat.DisplayName .. " is close!")
	end
	current.threat = threat

	if flatDistance(goal, root.Position) > 2 then
		navigate(goal, threatRoot.Parent)
	else
		stopWalking()
		faceToward(threatRoot.Position)
	end
end

local function updateMovement()
	local current = mode
	if not current then return end
	local humanoid, root = getCharacter()
	if not humanoid then return end
	local kind = current.kind

	if kind == "wander" then
		if not current.goal or os.clock() >= current.nextPick or flatDistance(current.goal, root.Position) < 4 then
			local angle = math.random() * math.pi * 2
			local distance = math.random(8, CONFIG.WANDER_RADIUS)
			current.goal = current.origin + Vector3.new(math.cos(angle) * distance, 0, math.sin(angle) * distance)
			current.nextPick = os.clock() + math.random(4, 8)
			resetNav()
		end
		navigate(current.goal)
		return
	elseif kind == "point" then
		if flatDistance(current.goal, root.Position) <= 3 then
			halt()
		else
			navigate(current.goal)
		end
		return
	elseif kind == "patrol" then
		if flatDistance(current.points[current.index], root.Position) <= 4 or os.clock() - current.since > 25 then
			current.index = current.index % #current.points + 1
			current.since = os.clock()
			resetNav()
		end
		navigate(current.points[current.index])
		return
	end

	if not current.target.Parent then
		log(current.target.DisplayName .. " left the game")
		halt()
		return
	end

	local targetRoot = getRoot(current.target)
	if not targetRoot then return end
	local targetHumanoid = targetRoot.Parent:FindFirstChildOfClass("Humanoid")

	if kind == "come" then
		if (targetRoot.Position - root.Position).Magnitude <= CONFIG.FOLLOW_DISTANCE then
			halt()
		else
			navigate(targetRoot.Position, targetRoot.Parent)
		end
	elseif kind == "orbit" then
		local relative = (root.Position - targetRoot.Position) * FLAT
		if relative.Magnitude > CONFIG.ORBIT_RADIUS * 2 then
			navigate(targetRoot.Position, targetRoot.Parent)
		else
			local angle = math.atan2(relative.Z, relative.X) + 0.6
			humanoid:MoveTo(targetRoot.Position + Vector3.new(math.cos(angle) * CONFIG.ORBIT_RADIUS, 0, math.sin(angle) * CONFIG.ORBIT_RADIUS))
		end
	elseif kind == "guard" then
		updateGuard(current, root, targetRoot)
	elseif kind == "mimic" and targetHumanoid then
		updateMimic(current, humanoid, root, targetHumanoid, targetRoot)
	else
		followTarget(root, targetRoot, save.formation)
	end
end

local function updateGreeter()
	if not greeting or os.clock() - lastGreetCheck < 0.5 then return end
	lastGreetCheck = os.clock()
	local _, root = getCharacter()
	if not root then return end
	for _, player in ipairs(Players:GetPlayers()) do
		local other = player ~= LocalPlayer and not isAllowed(player) and getRoot(player)
		if other and (other.Position - root.Position).Magnitude <= CONFIG.GREET_RANGE then
			local seen = greeted[player]
			if seen and os.clock() - seen < 60 then
				greeted[player] = os.clock()
			elseif os.clock() - lastGreet > 5 then
				greeted[player] = os.clock()
				lastGreet = os.clock()
				if not mode and not queueRunning then
					faceToward(other.Position)
					playEmote("wave")
				end
				sendReply("Hi, " .. player.DisplayName .. "!")
			end
		end
	end
end

local handlers = {}
local instant = {}

local function pause(seconds, myGeneration)
	local finish = os.clock() + seconds
	while running and generation == myGeneration and os.clock() < finish do
		task.wait(0.05)
	end
end

local function startMode(kind, data)
	local _, root = getCharacter()
	halt()
	if root then
		returnPosition = root.Position
	end
	data.kind = kind
	mode = data
	return data
end

local function waitForMode(myMode, myGeneration, limit)
	local finish = os.clock() + limit
	while running and generation == myGeneration and mode == myMode and os.clock() < finish do
		task.wait(0.1)
	end
	if generation == myGeneration and mode == myMode then
		halt()
	end
end

local function targetHandler(kind)
	return function(action, speaker, myGeneration)
		local target = resolveTarget(action.target, speaker)
		if not target then
			log("Can't find a player to " .. kind)
			return
		end
		local started = startMode(kind, { target = target, toolName = "" })
		local seconds = tonumber(action.seconds)
		if kind == "come" then
			waitForMode(started, myGeneration, 30)
		elseif seconds then
			waitForMode(started, myGeneration, math.clamp(seconds, 1, 600))
		end
	end
end

handlers.follow = targetHandler("follow")
handlers.come = targetHandler("come")
handlers.orbit = targetHandler("orbit")
handlers.guard = targetHandler("guard")
handlers.mimic = targetHandler("mimic")

handlers.wander = function(action, _, myGeneration)
	local _, root = getCharacter()
	if not root then return end
	local started = startMode("wander", { origin = root.Position, nextPick = 0 })
	local seconds = tonumber(action.seconds)
	if seconds then
		waitForMode(started, myGeneration, math.clamp(seconds, 5, 600))
	end
end

handlers.patrol = function(action, _, myGeneration)
	local points = {}
	if type(action.points) == "table" and #action.points > 0 then
		for _, name in ipairs(action.points) do
			local spot = findSpot(name)
			if spot then
				table.insert(points, spotPosition(spot))
			end
		end
	else
		for _, spot in ipairs(save.waypoints) do
			table.insert(points, spotPosition(spot))
		end
	end
	if #points < 2 then
		log("Save at least 2 spots before patrolling")
		notify("AI Control", "Save at least 2 spots before patrolling")
		return
	end
	local started = startMode("patrol", { points = points, index = 1, since = os.clock() })
	local seconds = tonumber(action.seconds)
	if seconds then
		waitForMode(started, myGeneration, math.clamp(seconds, 5, 600))
	end
end

local function walkTo(position, myGeneration)
	local started = startMode("point", { goal = position })
	waitForMode(started, myGeneration, 60)
end

handlers["goto"] = function(action, _, myGeneration)
	local spot = findSpot(action.name)
	if not spot then
		log("No saved spot called " .. tostring(action.name))
		return
	end
	walkTo(spotPosition(spot), myGeneration)
end

handlers.goback = function(_, _, myGeneration)
	if not returnPosition then
		log("Nowhere to go back to yet")
		return
	end
	walkTo(returnPosition, myGeneration)
end

handlers.stop = function()
	halt()
end

handlers.face = function(action, speaker)
	local targetRoot = getRoot(resolveTarget(action.target, speaker))
	if not targetRoot then return end
	halt()
	faceToward(targetRoot.Position)
end

handlers.jump = function(action, _, myGeneration)
	for _ = 1, math.clamp(math.floor(tonumber(action.count) or 1), 1, 10) do
		if generation ~= myGeneration then break end
		local humanoid = getCharacter()
		if humanoid then
			humanoid.Jump = true
		end
		pause(0.25, myGeneration)
		local started = os.clock()
		while running and generation == myGeneration and os.clock() - started < 1.5 do
			local current = getCharacter()
			if current and current.FloorMaterial ~= Enum.Material.Air then break end
			task.wait(0.05)
		end
		pause(0.1, myGeneration)
	end
end

handlers.sit = function()
	halt()
	local humanoid = getCharacter()
	if humanoid then
		humanoid.Sit = true
	end
end

handlers.stand = function()
	local humanoid = getCharacter()
	if humanoid then
		humanoid.Sit = false
		humanoid.Jump = true
	end
end

handlers.spin = function(action, _, myGeneration)
	halt()
	local finish = os.clock() + math.clamp(tonumber(action.seconds) or 3, 1, 30)
	while running and generation == myGeneration and os.clock() < finish do
		local dt = RunService.Heartbeat:Wait()
		local _, root = getCharacter()
		if root then
			root.CFrame *= CFrame.Angles(0, math.pi * 2 * dt, 0)
		end
	end
end

handlers.dance = function(action)
	halt()
	local style = math.clamp(math.floor(tonumber(action.count) or 1), 1, 3)
	playEmote(style == 1 and "dance" or "dance" .. style)
end

handlers.emote = function(action)
	local allowed = { wave = true, point = true, cheer = true, laugh = true }
	local name = string.lower(tostring(action.name or "wave"))
	if allowed[name] then
		halt()
		playEmote(name)
	end
end

handlers.equip = function(action)
	local humanoid = getCharacter()
	local tool = findTool(action.name)
	if humanoid and tool then
		humanoid:EquipTool(tool)
	else
		log("Tool not found: " .. tostring(action.name))
	end
end

handlers.unequip = function()
	local humanoid = getCharacter()
	if humanoid then
		humanoid:UnequipTools()
	end
end

handlers.use = function(action, _, myGeneration)
	for _ = 1, math.clamp(math.floor(tonumber(action.count) or 1), 1, 10) do
		if generation ~= myGeneration then break end
		local tool = heldTool()
		if not tool then break end
		tool:Activate()
		pause(0.4, myGeneration)
	end
end

handlers.wait = function(action, _, myGeneration)
	pause(math.clamp(tonumber(action.seconds) or 1, 0.1, 30), myGeneration)
end

handlers.reset = function()
	halt()
	local humanoid = getCharacter()
	if humanoid then
		humanoid.Health = 0
	end
end

local function describe(job)
	local detail = job.action.name or job.action.target
	return detail and job.kind .. " " .. tostring(detail) or job.kind
end

instant.save = function(action, speaker)
	saveSpot(action.name, speaker)
end

instant.forget_spot = function(action)
	local index = spotIndex(action.name)
	if not index then
		log("No saved spot called " .. tostring(action.name))
		return
	end
	table.remove(save.waypoints, index)
	persist()
	log("Removed spot: " .. trim(action.name))
end

instant.formation = function(action)
	local name = string.lower(trim(action.name))
	if FORMATIONS[name] then
		save.formation = name
		persist()
		log("Formation: " .. name)
	end
end

instant.greet = function(action)
	greeting = action.on ~= false and action.on ~= "false"
	log(greeting and "Greeter on" or "Greeter off")
end

instant.personality = function(action)
	local style = trim(action.name or action.style)
	if style == "" then return end
	save.personality = string.sub(style, 1, 200)
	persist()
	log("Personality: " .. save.personality)
end

instant.friend_add = function(action, speaker)
	if not canManage(speaker) then
		log("Only the main owner can add friends")
		return
	end
	local player = findPlayer(action.target, speaker)
	if not player or player == LocalPlayer or isMain(player) then
		log("Can't add that player")
		return
	end
	if not nameIndex(save.friends, player.Name) then
		table.insert(save.friends, player.Name)
		persist()
	end
	log(player.DisplayName .. " can now give commands")
end

instant.friend_remove = function(action, speaker)
	if not canManage(speaker) then
		log("Only the main owner can remove friends")
		return
	end
	local q = string.lower(trim(action.target))
	if q == "" then return end
	for index = #save.friends, 1, -1 do
		local name = save.friends[index]
		local player = Players:FindFirstChild(name)
		local display = player and string.lower(player.DisplayName) or ""
		if q == "all" or string.find(string.lower(name), q, 1, true) or string.find(display, q, 1, true) then
			table.remove(save.friends, index)
			log(name .. " removed")
		end
	end
	persist()
end

instant.queue = function()
	local names = {}
	for _, job in ipairs(queue) do
		table.insert(names, describe(job))
	end
	local text = #names > 0 and "Queue: " .. table.concat(names, ", ") or "Queue is empty"
	log(text)
	notify("AI Control", text)
end

local function runQueue()
	if queueRunning then return end
	queueRunning = true
	task.spawn(function()
		while running and #queue > 0 do
			local job = table.remove(queue, 1)
			local handler = handlers[job.kind] or instant[job.kind]
			local ok, err = pcall(handler, job.action, job.speaker, generation)
			if not ok then
				warn("[GroqAI] Action failed:", err)
			end
		end
		queueRunning = false
	end)
end

local function dispatch(actions, speaker, append)
	local jobs = {}
	local needsQueue = false
	for _, action in ipairs(actions) do
		if #jobs >= CONFIG.MAX_ACTIONS then break end
		local kind = type(action) == "table" and string.lower(tostring(action.type)) or "none"
		if handlers[kind] or instant[kind] then
			table.insert(jobs, { kind = kind, action = action, speaker = speaker })
			needsQueue = needsQueue or handlers[kind] ~= nil
		end
	end

	if not needsQueue then
		for _, job in ipairs(jobs) do
			local ok, err = pcall(instant[job.kind], job.action, job.speaker)
			if not ok then
				warn("[GroqAI] Action failed:", err)
			end
		end
		return
	end

	if not append then
		table.clear(queue)
		generation += 1
	end
	for _, job in ipairs(jobs) do
		table.insert(queue, job)
	end
	runQueue()
end

local function emergencyStop()
	requestId += 1
	generation += 1
	pending = nil
	table.clear(queue)
	halt()
	log("Stopped")
end

local function buildContext(job)
	local _, root = getCharacter()
	local others = {}
	for _, player in ipairs(Players:GetPlayers()) do
		if player ~= LocalPlayer then
			local other = getRoot(player)
			local distance = root and other and math.floor((other.Position - root.Position).Magnitude) or 9999
			table.insert(others, { distance = distance, text = player.Name .. " (" .. player.DisplayName .. ", " .. distance .. " studs)" })
		end
	end
	table.sort(others, function(a, b)
		return a.distance < b.distance
	end)

	local players, spots, tasks, tools = {}, {}, {}, {}
	for index = 1, math.min(#others, 15) do
		table.insert(players, others[index].text)
	end
	for _, spot in ipairs(save.waypoints) do
		table.insert(spots, spot.name)
	end
	for _, waiting in ipairs(queue) do
		table.insert(tasks, describe(waiting))
	end
	for _, tool in ipairs(getTools()) do
		table.insert(tools, tool.Name)
	end

	return table.concat({
		"Source: " .. job.source,
		"Speaker: " .. job.speaker.Name,
		"State: " .. (mode and mode.kind or "idle"),
		"Waiting tasks: " .. table.concat(tasks, ", "),
		"Saved spots: " .. table.concat(spots, ", "),
		"Players: " .. table.concat(players, ", "),
		"Tools: " .. table.concat(tools, ", "),
		"Message: " .. job.text,
	}, "\n")
end

local function retryDelay(response, attempt)
	local headers = response and response.Headers
	local value = headers and (headers["retry-after"] or headers["Retry-After"])
	return math.clamp(tonumber(value) or 2 ^ (attempt - 1), 1, 15)
end

local function askGroq(job)
	if CONFIG.API_KEY == "YOUR_GROQ_API_KEY_HERE" then
		return nil, "Add your Groq API key in CONFIG"
	end

	local style = save.personality or CONFIG.PERSONALITY
	local messages = { { role = "system", content = SYSTEM_PROMPT .. "\nReply style: " .. style } }
	for _, entry in ipairs(history) do
		table.insert(messages, entry)
	end
	table.insert(messages, { role = "user", content = buildContext(job) })

	local body = HttpService:JSONEncode({
		model = CONFIG.MODEL,
		messages = messages,
		temperature = 0.2,
		reasoning_effort = "low",
		include_reasoning = false,
		max_completion_tokens = 1024,
		response_format = { type = "json_object" },
	})

	local response
	for attempt = 1, 3 do
		local ok, result = pcall(httpRequest, {
			Url = GROQ_URL,
			Method = "POST",
			Headers = { ["Content-Type"] = "application/json", ["Authorization"] = "Bearer " .. CONFIG.API_KEY },
			Body = body,
		})
		response = ok and result or nil
		local code = response and response.StatusCode
		if code and code >= 200 and code < 300 then break end
		if code and code ~= 429 and code < 500 then
			warn("[GroqAI] API error", code, response.Body)
			return nil, code == 401 and "Invalid API key" or "API error " .. code
		end
		if attempt == 3 or not running then
			return nil, code == 429 and "Rate limited, try again soon" or "Request failed"
		end
		task.wait(retryDelay(response, attempt))
	end

	local ok, data = pcall(function()
		local decoded = HttpService:JSONDecode(response.Body)
		local content = decoded.choices[1].message.content
		content = content:gsub("^%s*```%a*%s*", ""):gsub("%s*```%s*$", "")
		return HttpService:JSONDecode(content)
	end)
	if not ok or type(data) ~= "table" then
		warn("[GroqAI] Could not read reply:", response.Body)
		return nil, "Bad AI response"
	end

	table.insert(history, { role = "user", content = job.speaker.Name .. ": " .. job.text })
	table.insert(history, { role = "assistant", content = HttpService:JSONEncode(data) })
	while #history > CONFIG.MEMORY_TURNS * 2 do
		table.remove(history, 1)
	end

	return data
end

local function handleRequest(job)
	lastRequestTime = os.clock()
	local myRequest = requestId
	local data, problem = askGroq(job)
	if not running or requestId ~= myRequest then return end
	if not data then
		log(problem)
		notify("AI Control", problem)
		return
	end
	sendReply(data.reply)
	if type(data.actions) == "table" then
		dispatch(data.actions, job.speaker, data.append == true)
	end
end

local function processRequests()
	if busy then return end
	busy = true
	task.spawn(function()
		while running and pending do
			local remaining = CONFIG.COOLDOWN - (os.clock() - lastRequestTime)
			if remaining > 0 then
				task.wait(remaining)
			end
			local job = pending
			pending = nil
			if job and running then
				local ok, err = pcall(handleRequest, job)
				if not ok then
					warn("[GroqAI] Request error:", err)
				end
			end
		end
		busy = false
	end)
end

local function submit(speaker, rawText, source)
	if not running or not speaker then return end
	local text = trim(rawText)
	if text == "" then return end
	local key = trim((string.gsub(string.lower(text), "%p", "")))

	if STOP_WORDS[key] or (key ~= "" and string.gsub(key, "stop%s*", "") == "") then
		emergencyStop()
	elseif key == "forget" then
		table.clear(history)
		log("Memory cleared")
	elseif key == "queue" then
		instant.queue()
	elseif QUICK_COMMANDS[key] then
		log("OK: " .. key)
		dispatch({ { type = QUICK_COMMANDS[key] } }, speaker, false)
	else
		pending = { speaker = speaker, text = text, source = source }
		processRequests()
	end
end

local function stopVoice()
	voice.token += 1
	for _, connection in ipairs(voice.connections) do
		connection:Disconnect()
	end
	table.clear(voice.connections)
	for _, object in ipairs(voice.objects) do
		object:Destroy()
	end
	table.clear(voice.objects)
	voice.stt = nil
	voice.detected = false
	voice.source = "off"
end

local function onSpeech(player, text)
	local heard = trim(text)
	if heard == "" then return end
	voice.heard = true
	if CONFIG.WAKE_WORD ~= "" then
		local first, last = string.find(string.lower(heard), string.lower(CONFIG.WAKE_WORD), 1, true)
		if not first then return end
		heard = trim((string.gsub(string.sub(heard, last + 1), "^[%p%s]+", "")))
		if heard == "" then return end
	end
	local speaker = player == LocalPlayer and panelSpeaker() or player
	log("Heard: " .. heard)
	submit(speaker, heard, "voice")
end

local function startVoice(source)
	stopVoice()
	local token = voice.token
	if source == "off" then
		log("Mic off")
		return
	end

	local player = LocalPlayer
	if source == "main" then
		player = otherOwner()
	end
	if not player then
		log("Your main account isn't in this server")
		return
	end

	if player == LocalPlayer then
		local ok, enabled = pcall(function()
			return VoiceChatService:IsVoiceEnabledForUserIdAsync(LocalPlayer.UserId)
		end)
		if not running or token ~= voice.token then return end
		if ok and not enabled then
			log("Voice chat isn't enabled on this account")
			return
		end
	end

	local ok, err = pcall(function()
		local input = player:FindFirstChildWhichIsA("AudioDeviceInput")
		if not input and player == LocalPlayer then
			input = Instance.new("AudioDeviceInput")
			table.insert(voice.objects, input)
			input.Player = LocalPlayer
			input.Parent = LocalPlayer
		end
		assert(input, "no mic found for " .. player.DisplayName)

		local stt = Instance.new("AudioSpeechToText")
		table.insert(voice.objects, stt)
		stt.Parent = SoundService

		local wire = Instance.new("Wire")
		table.insert(voice.objects, wire)
		wire.SourceInstance = input
		wire.TargetInstance = stt
		wire.Parent = stt
		stt.Enabled = true

		table.insert(voice.connections, stt:GetPropertyChangedSignal("Text"):Connect(function()
			local text = stt.Text
			if text == "" then return end
			stt.Text = ""
			onSpeech(player, text)
		end))
		voice.stt = stt
	end)

	if not ok then
		stopVoice()
		log("Voice failed: " .. tostring(err))
		return
	end

	voice.source = source
	voice.heard = false
	voice.warned = false
	voice.startedAt = os.clock()
	log(source == "main" and "Listening for your main account" or "Listening to this mic")
end

local function cycleVoice()
	local nextSource = "me"
	if voice.source == "me" then
		nextSource = otherOwner() and "main" or "off"
	elseif voice.source == "main" then
		nextSource = "off"
	end
	task.spawn(startVoice, nextSource)
end

local function updateVoice()
	if not voice.stt then return end
	voice.detected = voice.stt.VoiceDetected
	if voice.detected then
		voice.heard = true
	end
	if not voice.heard and not voice.warned and os.clock() - voice.startedAt > 30 then
		voice.warned = true
		log("Not hearing you. Turn your mic on, or this game has no voice")
	end
end

local function create(className, properties, parent)
	local object = Instance.new(className)
	for key, value in pairs(properties) do
		object[key] = value
	end
	object.Parent = parent
	return object
end

local function round(object, radius)
	create("UICorner", { CornerRadius = UDim.new(0, radius or 8) }, object)
end

local function button(text, color, parent, size, position)
	local object = create("TextButton", {
		BackgroundColor3 = color,
		BorderSizePixel = 0,
		Text = text,
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.GothamBold,
		TextSize = 12,
	}, parent)
	if size then
		object.Size = size
		object.Position = position
	end
	round(object)
	return object
end

local function buildPanel()
	local screen = create("ScreenGui", { Name = "GroqAIPanel", ResetOnSpawn = false, DisplayOrder = 50 })
	local ok = pcall(function()
		screen.Parent = (gethui and gethui()) or game:GetService("CoreGui")
	end)
	if not ok then
		screen.Parent = LocalPlayer:WaitForChild("PlayerGui")
	end
	ui.screen = screen

	local frame = create("Frame", {
		Size = UDim2.fromOffset(270, 266),
		Position = UDim2.new(0, 12, 0, 60),
		BackgroundColor3 = Color3.fromRGB(22, 23, 30),
		BorderSizePixel = 0,
	}, screen)
	round(frame, 12)
	create("UIStroke", { Color = PURPLE, Thickness = 1.5 }, frame)
	local camera = workspace.CurrentCamera
	create("UIScale", { Scale = camera and math.clamp(camera.ViewportSize.Y / 480, 0.65, 1) or 1 }, frame)

	local header = create("TextLabel", {
		Size = UDim2.new(1, -76, 0, 30),
		Position = UDim2.fromOffset(10, 0),
		BackgroundTransparency = 1,
		Text = "AI Companion",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.GothamBold,
		TextSize = 14,
		TextXAlignment = Enum.TextXAlignment.Left,
		Active = true,
	}, frame)

	local minimize = button("–", DARK, frame, UDim2.fromOffset(28, 24), UDim2.new(1, -66, 0, 4))
	local close = button("X", RED, frame, UDim2.fromOffset(28, 24), UDim2.new(1, -34, 0, 4))

	local content = create("Frame", {
		Size = UDim2.new(1, -16, 1, -32),
		Position = UDim2.fromOffset(8, 30),
		BackgroundTransparency = 1,
	}, frame)

	local function label(y, height, color)
		return create("TextLabel", {
			Size = UDim2.new(1, 0, 0, height),
			Position = UDim2.fromOffset(0, y),
			BackgroundTransparency = 1,
			TextColor3 = color,
			Font = Enum.Font.Gotham,
			TextSize = 12,
			TextWrapped = true,
			TextTruncate = Enum.TextTruncate.AtEnd,
			TextXAlignment = Enum.TextXAlignment.Left,
			Text = "",
		}, content)
	end

	ui.status = label(0, 16, Color3.fromRGB(120, 230, 160))
	ui.log = label(18, 30, Color3.fromRGB(185, 188, 205))

	local input = create("TextBox", {
		Size = UDim2.new(1, 0, 0, 30),
		Position = UDim2.fromOffset(0, 52),
		BackgroundColor3 = DARK,
		BorderSizePixel = 0,
		PlaceholderText = "Command, player or spot name",
		Text = "",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.Gotham,
		TextSize = 13,
		ClearTextOnFocus = false,
	}, content)
	round(input)

	local send = button("SEND", PURPLE, content, UDim2.new(0.5, -2, 0, 30), UDim2.fromOffset(0, 86))
	local stop = button("STOP", RED, content, UDim2.new(0.5, -2, 0, 30), UDim2.new(0.5, 2, 0, 86))

	local grid = create("Frame", {
		Size = UDim2.new(1, 0, 0, 104),
		Position = UDim2.fromOffset(0, 122),
		BackgroundTransparency = 1,
	}, content)
	create("UIGridLayout", {
		CellSize = UDim2.new(0.25, -3, 0, 32),
		CellPadding = UDim2.fromOffset(4, 4),
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, grid)

	local function typed()
		local text = trim(input.Text)
		input.Text = ""
		return text
	end

	local function run(action)
		dispatch({ action }, panelSpeaker(), false)
	end

	local function targeted(kind)
		local name = typed()
		run({ type = kind, target = name ~= "" and name or "me" })
	end

	local order = 0
	local function gridButton(text, callback)
		order += 1
		local object = button(text, DARK, grid)
		object.LayoutOrder = order
		connect(object.Activated, callback)
		return object
	end

	gridButton("Follow", function() targeted("follow") end)
	gridButton("Come", function() targeted("come") end)
	gridButton("Guard", function() targeted("guard") end)
	gridButton("Wander", function() run({ type = "wander" }) end)
	gridButton("Save", function() saveSpot(typed(), LocalPlayer) end)
	gridButton("Go", function()
		local name = typed()
		run({ type = "goto", name = name ~= "" and name or "base" })
	end)
	gridButton("Patrol", function() run({ type = "patrol" }) end)
	ui.formation = gridButton("Near", function()
		local index = table.find(FORMATION_ORDER, save.formation) or 1
		instant.formation({ name = FORMATION_ORDER[index % #FORMATION_ORDER + 1] })
	end)
	gridButton("Mimic", function() targeted("mimic") end)
	ui.greet = gridButton("Greet", function() instant.greet({ on = not greeting }) end)
	gridButton("Dance", function() run({ type = "dance", count = math.random(1, 3) }) end)
	ui.mic = gridButton("Mic: Off", cycleVoice)

	local function sendInput()
		submit(panelSpeaker(), typed(), "panel")
	end

	connect(send.Activated, sendInput)
	connect(stop.Activated, emergencyStop)
	connect(input.FocusLost, function(enterPressed)
		if enterPressed then
			sendInput()
		end
	end)
	connect(minimize.Activated, function()
		content.Visible = not content.Visible
		frame.Size = UDim2.fromOffset(270, content.Visible and 266 or 32)
		minimize.Text = content.Visible and "–" or "+"
	end)
	connect(close.Activated, function()
		env.StopGroqAI()
	end)

	local dragInput, dragStart, startPosition
	connect(header.InputBegan, function(started)
		local kind = started.UserInputType
		if kind == Enum.UserInputType.MouseButton1 or kind == Enum.UserInputType.Touch then
			dragInput, dragStart, startPosition = started, started.Position, frame.Position
		end
	end)
	connect(UserInputService.InputChanged, function(changed)
		if not dragInput then return end
		if changed == dragInput or changed.UserInputType == Enum.UserInputType.MouseMovement then
			local delta = changed.Position - dragStart
			frame.Position = UDim2.new(
				startPosition.X.Scale, startPosition.X.Offset + delta.X,
				startPosition.Y.Scale, startPosition.Y.Offset + delta.Y
			)
		end
	end)
	connect(UserInputService.InputEnded, function(ended)
		if ended == dragInput or ended.UserInputType == Enum.UserInputType.MouseButton1 then
			dragInput = nil
		end
	end)
end

local function refreshPanel()
	if not ui.status then return end
	local text = mode and mode.kind or "idle"
	if mode and mode.target then
		text ..= " " .. mode.target.DisplayName
	end
	if busy then
		text = "thinking..."
	end
	if #queue > 0 then
		text ..= " | queue " .. #queue
	end
	if voice.detected then
		text ..= " | hearing you"
	end
	ui.status.Text = "● " .. text
	ui.formation.Text = string.upper(string.sub(save.formation, 1, 1)) .. string.sub(save.formation, 2)
	ui.mic.Text = voice.source == "me" and "Mic: Me" or voice.source == "main" and "Mic: Main" or "Mic: Off"
	ui.mic.BackgroundColor3 = voice.source == "off" and DARK or GREEN
	ui.greet.BackgroundColor3 = greeting and GREEN or DARK
end

env.StopGroqAI = function()
	running = false
	requestId += 1
	generation += 1
	pending = nil
	table.clear(queue)
	halt()
	stopVoice()
	for _, connection in ipairs(connections) do
		connection:Disconnect()
	end
	table.clear(connections)
	if ui.screen then
		ui.screen:Destroy()
	end
	table.clear(ui)
	env.StopGroqAI = nil
	print("[GroqAI] Stopped.")
end

local function onChat(speaker, text)
	if not speaker or not isAllowed(speaker) then return end
	if speaker == LocalPlayer then
		local sentAt = recentReplies[text]
		if sentAt and os.clock() - sentAt < 15 then return end
	end
	if CONFIG.PREFIX ~= "" then
		if string.sub(text, 1, #CONFIG.PREFIX) ~= CONFIG.PREFIX then return end
		text = string.sub(text, #CONFIG.PREFIX + 1)
	end
	submit(speaker, text, "chat")
end

loadSave()

if CONFIG.SHOW_PANEL then
	buildPanel()
end

if TextChatService.ChatVersion == Enum.ChatVersion.TextChatService then
	connect(TextChatService.MessageReceived, function(message)
		if not message.TextSource then return end
		if message.MessageId ~= "" then
			if seenMessages[message.MessageId] then return end
			seenMessages[message.MessageId] = true
		end
		onChat(Players:GetPlayerByUserId(message.TextSource.UserId), message.Text)
	end)
else
	local chatted = {}
	local function hook(player)
		chatted[player] = connect(player.Chatted, function(text)
			onChat(player, text)
		end)
	end
	for _, player in ipairs(Players:GetPlayers()) do
		hook(player)
	end
	connect(Players.PlayerAdded, hook)
	connect(Players.PlayerRemoving, function(player)
		if chatted[player] then
			chatted[player]:Disconnect()
			chatted[player] = nil
		end
	end)
end

connect(Players.PlayerRemoving, function(player)
	greeted[player] = nil
	if voice.source == "main" and isMain(player) then
		stopVoice()
		log("Main account left, mic off")
	end
end)

connect(LocalPlayer.CharacterAdded, function()
	resetNav()
	returnPosition = nil
end)

task.spawn(function()
	while running do
		for _, update in ipairs({ updateMovement, updateGreeter, updateVoice, refreshPanel }) do
			if not running then break end
			local ok, err = pcall(update)
			if not ok then
				warn("[GroqAI] Update error:", err)
			end
		end
		task.wait(0.1)
	end
end)

log("Ready! Talk, type or tap a button")
notify("AI Control", "Ready! Listening for " .. table.concat(CONFIG.OWNERS, ", "))
if CONFIG.API_KEY == "YOUR_GROQ_API_KEY_HERE" then
	notify("AI Control", "Add your Groq API key in CONFIG")
end
if CONFIG.VOICE_ON_START then
	task.spawn(startVoice, "me")
end

-- ===== AI ADD-ON (keep at the VERY BOTTOM) =====
do
	local OWNER = "Deric_dador"
	local KEY_FILE = "GroqAI_key.txt"

	CONFIG.OWNERS = { OWNER }
	CONFIG.COOLDOWN = 1

	-- only the owner can give chat/voice commands
	isAllowed = function(player)
		return isMain(player)
	end

	SYSTEM_PROMPT = SYSTEM_PROMPT .. "\nYour name is AI. When given an order, reply briefly like 'AI coming!'. jump count may be up to 50. 'come' means use follow."

	-- allow many jumps
	handlers.jump = function(action, _, myGeneration)
		for _ = 1, math.clamp(math.floor(tonumber(action.count) or 1), 1, 50) do
			if generation ~= myGeneration or not running then break end
			local humanoid = getCharacter()
			if not humanoid then break end
			humanoid.Sit = false
			humanoid.Jump = true
			pause(0.35, myGeneration)
			local started = os.clock()
			while running and generation == myGeneration and os.clock() - started < 1.5 do
				if humanoid.FloorMaterial ~= Enum.Material.Air then break end
				task.wait(0.05)
			end
			pause(0.1, myGeneration)
		end
	end

	-- instant commands (work even without a Groq key)
	local COMMANDS = {}
	local function add(kind, reply, phrases)
		for _, phrase in ipairs(phrases) do
			COMMANDS[phrase] = { kind = kind, reply = reply }
		end
	end
	add("follow", "AI coming!", { "come", "come here", "come to me", "follow", "follow me", "lika", "halika", "sunod" })
	add("jump", "AI jumping!", { "jump", "talon" })
	add("sit", "AI sitting!", { "sit", "sit down", "upo" })
	add("stand", "AI standing!", { "stand", "stand up", "tayo" })
	add("dance", "AI dancing!", { "dance", "sayaw" })
	add("spin", "AI spinning!", { "spin" })
	add("emote", "Hi boss!", { "hi", "hello", "wave" })
	add("guard", "AI guarding you!", { "guard", "guard me", "protect me" })
	add("goback", "AI going back!", { "go back" })

	local FILLER = { ai = true, pls = true, please = true, now = true, bro = true, a = true }
	local MANY = { many = true, more = true, lot = true, alot = true, madami = true }
	local lastKind, lastReply
	local normalSubmit = submit

	submit = function(speaker, rawText, source)
		if not running or not speaker then return end
		local words, many, count, called = {}, false, nil, false
		local clean = string.gsub(string.lower(trim(rawText)), "%p", " ")
		for word in string.gmatch(clean, "%S+") do
			if word == "ai" then called = true end
			if MANY[word] then
				many = true
			elseif tonumber(word) then
				count = tonumber(word)
			elseif not FILLER[word] then
				table.insert(words, word)
			end
		end
		local phrase = table.concat(words, " ")

		if STOP_WORDS[phrase] then
			emergencyStop()
			sendReply("AI stopping!")
			return
		end

		local command = COMMANDS[phrase]
		if not command and (phrase == "again" or (phrase == "" and many)) and lastKind then
			command = { kind = lastKind, reply = lastReply }
		end

		if not command then
			if phrase == "" and called then
				sendReply("Yes boss?")
			else
				normalSubmit(speaker, rawText, source)
			end
			return
		end

		lastKind, lastReply = command.kind, command.reply
		local action = { type = command.kind }
		if command.kind == "jump" then
			action.count = count or (many and 15) or 1
		elseif command.kind == "spin" then
			action.seconds = count or (many and 10) or 3
		elseif command.kind == "dance" then
			action.count = math.random(1, 3)
		elseif command.kind == "emote" then
			action.name = "wave"
		end
		dispatch({ action }, speaker, false)
		sendReply(command.reply)
	end

	-- auto follow the owner
	local function followOwner(player)
		if player == LocalPlayer or not isMain(player) then return end
		task.delay(3, function()
			if running and player.Parent then
				dispatch({ { type = "follow" } }, player, false)
				sendReply("AI coming, boss!")
			end
		end)
	end
	connect(Players.PlayerAdded, followOwner)
	for _, player in ipairs(Players:GetPlayers()) do
		followOwner(player)
	end

	-- Groq key panel
	local main = ui.screen and ui.screen:FindFirstChildOfClass("Frame")
	if main then

	local box = create("Frame", {
		Size = UDim2.fromOffset(230, 108),
		Position = UDim2.new(1, 6, 0, 0),
		BackgroundColor3 = Color3.fromRGB(22, 23, 30),
		BorderSizePixel = 0,
	}, main)
	round(box, 12)
	create("UIStroke", { Color = PURPLE, Thickness = 1.5 }, box)

	local status = create("TextLabel", {
		Size = UDim2.new(1, -16, 0, 20),
		Position = UDim2.fromOffset(8, 4),
		BackgroundTransparency = 1,
		Text = "Add your Groq key",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.GothamBold,
		TextSize = 12,
	}, box)

	local input = create("TextBox", {
		Size = UDim2.new(1, -16, 0, 30),
		Position = UDim2.fromOffset(8, 30),
		BackgroundColor3 = DARK,
		BorderSizePixel = 0,
		PlaceholderText = "Paste gsk_... here",
		Text = "",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.Gotham,
		TextSize = 12,
		ClearTextOnFocus = false,
		ClipsDescendants = true,
	}, box)
	round(input)

	local saveButton = button("SAVE KEY", GREEN, box, UDim2.new(0.5, -10, 0, 30), UDim2.fromOffset(8, 68))
	local getButton = button("GET KEY", PURPLE, box, UDim2.new(0.5, -10, 0, 30), UDim2.new(0.5, 2, 0, 68))

	local function useKey(key)
		status.Text = "Checking key..."
		task.spawn(function()
			local ok, response = pcall(httpRequest, {
				Url = "https://api.groq.com/openai/v1/models",
				Method = "GET",
				Headers = { ["Authorization"] = "Bearer " .. key },
			})
			if not running then return end
			local code = ok and response and response.StatusCode
			if code == 200 then
				CONFIG.API_KEY = key
				local saved = writefile and pcall(writefile, KEY_FILE, key)
				status.Text = (saved and "Key saved ✓ ..." or "Key OK (not saved) ...") .. string.sub(key, -4)
			elseif code == 401 then
				status.Text = "Wrong key ✗"
			else
				status.Text = "Can't check key, try again"
			end
		end)
	end

	connect(saveButton.Activated, function()
		local key = trim(input.Text)
		input.Text = ""
		if string.sub(key, 1, 4) ~= "gsk_" then
			status.Text = "Key must start with gsk_"
			return
		end
		useKey(key)
	end)

	connect(getButton.Activated, function()
		if setclipboard then
			setclipboard("https://console.groq.com/keys")
			status.Text = "Link copied, open browser"
		else
			status.Text = "Go to console.groq.com/keys"
		end
	end)

	connect(main:GetPropertyChangedSignal("Size"), function()
		box.Visible = main.Size.Y.Offset > 100
	end)

	-- auto load the saved key
	pcall(function()
		if isfile and readfile and isfile(KEY_FILE) then
			local key = trim(readfile(KEY_FILE))
			if key ~= "" then
				CONFIG.API_KEY = key
				useKey(key)
			end
		end
	end)
	end
end

-- ===== AI BRAIN & GAMES (keep below the first add-on) =====
do
	local OWNER_NAME = CONFIG.OWNERS[1]
	local activeGame
	local scores, cooldowns = {}, {}
	local answering = false

	SYSTEM_PROMPT = SYSTEM_PROMPT .. "\nYou are an AI bot and never claim to be human. Answer math, trivia and any other question correctly; for questions return no actions and a reply under 150 characters."

	local PUBLIC_PROMPT = "You are an AI bot in a Roblox game, owned by " .. OWNER_NAME .. ". Answer math, trivia and other questions correctly in under 150 characters, in the speaker's language. Be friendly and suitable for children. Never claim to be human. Never ask for or share personal information. Only your owner can make you move."

	local TRIVIA = {
		{ "What planet is called the Red Planet?", { "mars" } },
		{ "How many legs does a spider have?", { "8", "eight" } },
		{ "What is the largest ocean?", { "pacific", "pacific ocean" } },
		{ "What is the capital of the Philippines?", { "manila" } },
		{ "What gas do plants take in?", { "carbon dioxide", "co2" } },
		{ "How many continents are there?", { "7", "seven" } },
		{ "What is the largest animal on Earth?", { "blue whale", "whale" } },
		{ "How many colors are in a rainbow?", { "7", "seven" } },
		{ "What is the capital of Japan?", { "tokyo" } },
		{ "What is frozen water called?", { "ice" } },
	}
	local RIDDLES = {
		{ "What has keys but can't open locks?", { "piano", "keyboard" } },
		{ "What has hands but can't clap?", { "clock", "watch" } },
		{ "What gets wetter the more it dries?", { "towel" } },
		{ "What must be broken before you use it?", { "egg" } },
		{ "What has a neck but no head?", { "bottle", "shirt" } },
		{ "What goes up but never comes down?", { "age", "your age" } },
	}
	local nextIndex = { trivia = math.random(#TRIVIA), riddle = math.random(#RIDDLES) }

	local IDENTITY = {
		"are you ai", "are u ai", "r u ai", "is he ai", "hes ai", "are you a bot", "are u a bot", "r u a bot",
		"is he a bot", "are you real", "are u real", "r u real", "are you human", "r u human", "are u human", "who are you", "who r u",
	}

	local STARTERS = {
		["math"] = "math", ["math game"] = "math", ["math quiz"] = "math",
		["trivia"] = "trivia", ["trivia game"] = "trivia", ["quiz"] = "trivia",
		["riddle"] = "riddle", ["riddles"] = "riddle",
		["guess"] = "guess", ["guess number"] = "guess", ["number game"] = "guess", ["guessing game"] = "guess",
		["rps"] = "rps", ["rock paper scissors"] = "rps",
		["flip coin"] = "coin", ["coin flip"] = "coin",
		["dice"] = "dice", ["roll dice"] = "dice", ["roll"] = "dice",
		["game"] = "help", ["games"] = "help", ["help"] = "help", ["what games"] = "help", ["what do"] = "help",
		["score"] = "score", ["scores"] = "score", ["leaderboard"] = "score",
	}

	local BEATS = { rock = "scissors", paper = "rock", scissors = "paper" }

	local GAME_FILLER = {}
	for word in string.gmatch("ai pls please lets let s play a can you we me some the start give ask another", "%S+") do
		GAME_FILLER[word] = true
	end
	local ANSWER_FILLER = { ai = true, the = true, a = true, an = true, is = true, its = true, answer = true, it = true }

	local function splitWords(text)
		local clean = string.lower(trim(text))
		clean = string.gsub(clean, "'", "")
		clean = string.gsub(clean, "’", "")
		clean = string.gsub(clean, "%p", " ")
		local words = {}
		for word in string.gmatch(clean, "%S+") do
			table.insert(words, word)
		end
		return words
	end

	local function without(words, skip)
		local out = {}
		for _, word in ipairs(words) do
			if not skip[word] then
				table.insert(out, word)
			end
		end
		return table.concat(out, " ")
	end

	-- safe math solver (+ - * / ^ and brackets)
	local function evaluate(expr)
		local pos = 1
		local sum, unary
		local function peek()
			return string.sub(expr, pos, pos)
		end
		local function atom()
			if peek() == "(" then
				pos += 1
				local value = sum()
				assert(peek() == ")")
				pos += 1
				return value
			end
			local first, last = string.find(expr, "^%d*%.?%d+", pos)
			assert(first)
			pos = last + 1
			return tonumber(string.sub(expr, first, last))
		end
		local function power()
			local value = atom()
			if peek() == "^" then
				pos += 1
				value = value ^ unary()
			end
			return value
		end
		unary = function()
			if peek() == "-" then
				pos += 1
				return -unary()
			end
			return power()
		end
		local function term()
			local value = unary()
			while peek() == "*" or peek() == "/" do
				local op = peek()
				pos += 1
				if op == "*" then
					value *= unary()
				else
					value /= unary()
				end
			end
			return value
		end
		sum = function()
			local value = term()
			while peek() == "+" or peek() == "-" do
				local op = peek()
				pos += 1
				if op == "+" then
					value += term()
				else
					value -= term()
				end
			end
			return value
		end
		local result = sum()
		assert(pos > #expr)
		return result
	end

	local function solve(text)
		local s = string.lower(text)
		s = string.gsub(s, "%f[%a]ai%f[%A]", "")
		for _, pair in ipairs({
			{ "divided by", "/" }, { "times", "*" }, { "plus", "+" }, { "minus", "-" }, { "×", "*" }, { "÷", "/" },
			{ "what's", "" }, { "what’s", "" }, { "whats", "" }, { "what is", "" }, { "how much is", "" },
			{ "calculate", "" }, { "solve", "" }, { ",", "" }, { "x", "*" },
		}) do
			s = string.gsub(s, pair[1], pair[2])
		end
		s = string.gsub(s, "[%?=!%s]", "")
		if #s > 60 or not string.match(s, "^[%d%.%+%-%*/%^%(%)]+$") or not string.match(s, "[%d%)][%+%-%*/%^]") then
			return nil
		end
		local ok, value = pcall(evaluate, s)
		if not ok then return nil end
		if value ~= value or math.abs(value) == math.huge then
			return "I can't divide that!"
		end
		return s .. " = " .. string.format("%.10g", value)
	end

	local function win(speaker, text)
		activeGame = nil
		local name = speaker.DisplayName
		scores[name] = (scores[name] or 0) + 1
		sendReply(text)
		if not mode then
			playEmote("cheer")
		end
	end

	local function newRound(data, question, seconds)
		activeGame = data
		sendReply(question)
		task.delay(seconds, function()
			if running and activeGame == data then
				activeGame = nil
				if data.reveal then
					sendReply("Time's up! Answer: " .. data.reveal)
				end
			end
		end)
	end

	local function startGame(kind)
		if kind == "math" then
			local a, b, op = math.random(2, 12), math.random(2, 12), math.random(1, 3)
			local question, value = a .. " x " .. b, a * b
			if op == 1 then
				a, b = math.random(10, 60), math.random(10, 60)
				question, value = a .. " + " .. b, a + b
			elseif op == 2 then
				a, b = math.random(30, 90), math.random(5, 29)
				question, value = a .. " - " .. b, a - b
			end
			newRound({ kind = "math", answers = { tostring(value) }, reveal = tostring(value) }, "Math time! What is " .. question .. "?", 30)
		elseif kind == "trivia" or kind == "riddle" then
			local bank = kind == "trivia" and TRIVIA or RIDDLES
			nextIndex[kind] = nextIndex[kind] % #bank + 1
			local item = bank[nextIndex[kind]]
			newRound({ kind = kind, answers = item[2], reveal = item[2][1] }, item[1], 30)
		elseif kind == "guess" then
			local secret = math.random(1, 100)
			newRound({ kind = "guess", secret = secret, reveal = tostring(secret) }, "Guess my number from 1 to 100!", 90)
		elseif kind == "rps" then
			newRound({ kind = "rps" }, "Say rock, paper or scissors!", 30)
		end
	end

	-- returns true when the message was handled here
	local function extra(speaker, rawText, isOwner)
		if not running or not speaker then return false end
		local words = splitWords(rawText)
		if #words == 0 then return false end
		local called = table.find(words, "ai") ~= nil
		local full = " " .. table.concat(words, " ") .. " "

		for _, question in ipairs(IDENTITY) do
			if string.find(full, " " .. question .. " ", 1, true) then
				local mine, theirs = getRoot(LocalPlayer), getRoot(speaker)
				local near = mine and theirs and (mine.Position - theirs.Position).Magnitude <= 20
				if isOwner or called or table.find(words, "bot") or near then
					sendReply("I'm an AI bot, not a real person! My owner is " .. OWNER_NAME .. ".")
					return true
				end
				return false
			end
		end

		local phrase = without(words, GAME_FILLER)
		if isOwner and (phrase == "stop game" or phrase == "end game") then
			activeGame = nil
			sendReply("Game over!")
			return true
		end
		if isOwner and STOP_WORDS[phrase] then
			activeGame = nil
			return false
		end

		if activeGame then
			local answer = without(words, ANSWER_FILLER)
			local number = tonumber(answer)
			if activeGame.kind == "guess" and number then
				if number == activeGame.secret then
					win(speaker, speaker.DisplayName .. " got it! The number was " .. number)
				else
					sendReply(number < activeGame.secret and "Higher!" or "Lower!")
				end
				return true
			elseif activeGame.answers and table.find(activeGame.answers, answer) then
				win(speaker, "Correct, " .. speaker.DisplayName .. "!")
				return true
			elseif activeGame.kind == "math" and number then
				return true
			end
		end

		local inRps = activeGame and activeGame.kind == "rps"
		if BEATS[phrase] and (inRps or ((isOwner or called) and not activeGame)) then
			local choices = { "rock", "paper", "scissors" }
			local mine = choices[math.random(3)]
			activeGame = nil
			if mine == phrase then
				sendReply("I picked " .. mine .. ". Draw!")
			elseif BEATS[phrase] == mine then
				win(speaker, "I picked " .. mine .. ". You win!")
			else
				sendReply("I picked " .. mine .. ". AI wins!")
			end
			return true
		end

		if not (isOwner or called) then return false end

		local kind = STARTERS[phrase]
		if kind then
			if kind == "help" then
				sendReply("Say: ai math, ai trivia, ai riddle, ai guess, ai rps, ai dice, ai coin, ai score")
			elseif kind == "coin" then
				sendReply(math.random(2) == 1 and "Heads!" or "Tails!")
			elseif kind == "dice" then
				sendReply("I rolled a " .. math.random(1, 6) .. "!")
			elseif kind == "score" then
				local list = {}
				for name, points in pairs(scores) do
					table.insert(list, { name = name, points = points })
				end
				table.sort(list, function(a, b)
					return a.points > b.points
				end)
				local parts = {}
				for i = 1, math.min(3, #list) do
					table.insert(parts, list[i].name .. " " .. list[i].points)
				end
				sendReply(#parts > 0 and "Top: " .. table.concat(parts, ", ") or "No scores yet!")
			elseif activeGame then
				sendReply("Finish this game first!")
			else
				startGame(kind)
			end
			return true
		end

		local result = solve(rawText)
		if result then
			sendReply(activeGame and activeGame.kind == "math" and "No cheating!" or result)
			return true
		end
		return false
	end

	-- questions from other players (answers only, never actions)
	local function askPublic(name, text)
		if answering or CONFIG.API_KEY == "YOUR_GROQ_API_KEY_HERE" then return end
		answering = true
		task.spawn(function()
			local ok, err = pcall(function()
				local response = httpRequest({
					Url = GROQ_URL,
					Method = "POST",
					Headers = { ["Content-Type"] = "application/json", ["Authorization"] = "Bearer " .. CONFIG.API_KEY },
					Body = HttpService:JSONEncode({
						model = CONFIG.MODEL,
						messages = {
							{ role = "system", content = PUBLIC_PROMPT },
							{ role = "user", content = name .. ": " .. string.sub(text, 1, 200) },
						},
						reasoning_effort = "low",
						include_reasoning = false,
						max_completion_tokens = 600,
					}),
				})
				if response.StatusCode == 200 and running then
					local content = HttpService:JSONDecode(response.Body).choices[1].message.content
					local reply = string.gsub(content, "%s+", " ")
					sendReply(reply)
				end
			end)
			if not ok then
				warn("[GroqAI] Answer failed:", err)
			end
			answering = false
		end)
	end

	local previousSubmit = submit
	submit = function(speaker, rawText, source)
		if extra(speaker, rawText, true) then return end
		previousSubmit(speaker, rawText, source)
	end

	local previousOnChat = onChat
	onChat = function(speaker, text)
		if not speaker or speaker == LocalPlayer or isAllowed(speaker) then
			return previousOnChat(speaker, text)
		end
		if os.clock() - (cooldowns[speaker] or 0) < 4 then return end
		if extra(speaker, text, false) then
			if not activeGame then
				cooldowns[speaker] = os.clock()
			end
		elseif table.find(splitWords(text), "ai") then
			cooldowns[speaker] = os.clock()
			askPublic(speaker.DisplayName, text)
		end
	end
end

-- ===== SCRIPTS, RESET & AUTO ANSWER (keep at the very bottom) =====
do
	local SCRIPT_FILE = "AI_scripts.json"
	local autoAnswer = true
	local scripts = {}

	pcall(function()
		if isfile and readfile and isfile(SCRIPT_FILE) then
			scripts = HttpService:JSONDecode(readfile(SCRIPT_FILE))
		end
	end)

	-- run code: only from your own panel or the owner's chat, never from the AI
	local function runCode(code, label)
		if not loadstring then
			log("Your executor has no loadstring")
			return
		end
		local fn, problem = loadstring(code)
		if not fn then
			log("Script error: " .. tostring(problem))
			return
		end
		log("Running " .. label)
		task.spawn(function()
			local ok, err = pcall(fn)
			if not ok then
				log("Script failed: " .. tostring(err))
			end
		end)
		return true
	end

	-- reset, then follow the owner again
	handlers.reset = function(_, speaker)
		halt()
		local humanoid = getCharacter()
		if not humanoid then return end
		task.spawn(function()
			LocalPlayer.CharacterAdded:Wait()
			task.wait(2)
			if running and speaker and speaker ~= LocalPlayer and speaker.Parent then
				dispatch({ { type = "follow" } }, speaker, false)
			end
		end)
		humanoid.Health = 0
	end

	local previousSubmit = submit
	submit = function(speaker, rawText, source)
		if not running or not speaker then return end
		local words = {}
		for word in string.gmatch(string.gsub(string.lower(trim(rawText)), "%p", " "), "%S+") do
			if word ~= "ai" and word ~= "pls" and word ~= "please" then
				table.insert(words, word)
			end
		end
		local phrase = table.concat(words, " ")
		if phrase == "reset" or phrase == "respawn" then
			dispatch({ { type = "reset" } }, speaker, false)
			sendReply("AI resetting!")
			return
		end
		previousSubmit(speaker, rawText, source)
	end

	local FILL = {}
	for word in string.gmatch("what is whats how much solve calculate do math answer ai bot pls please can you this the hey bro", "%S+") do
		FILL[word] = true
	end

	-- finds a math problem in a chat message, like "what is 5+5"
	local function findMath(text)
		if #text > 80 then return nil end
		local s = text
		for _, pair in ipairs({ { "divided by", "/" }, { "times", "*" }, { "plus", "+" }, { "minus", "-" }, { "×", "*" }, { "÷", "/" }, { "'", "" }, { "’", "" } }) do
			s = string.gsub(s, pair[1], pair[2])
		end
		s = string.gsub(s, "(%d)%s*x%s*%f[%d]", "%1*")
		s = string.gsub(s, "[%?=!,]", " ")
		local first, last = string.find(s, "[%-%(]*%d[%d%s%.%+%-%*/%^%(%)]*")
		if not first then return nil end
		local expr = string.sub(s, first, last)
		if not string.match(expr, "[%d%)]%s*[%+%-%*/%^]%s*[%(%-]*%d") then return nil end
		local rest = string.sub(s, 1, first - 1) .. " " .. string.sub(s, last + 1)
		for word in string.gmatch(rest, "[^%s%.]+") do
			if not FILL[word] then return nil end
		end
		local result = string.gsub(expr, "[%.%s]+$", "")
		return result
	end

	local QUESTION_WORDS = { what = true, whats = true, who = true, why = true, how = true, when = true, where = true, which = true }

	local function setAuto(on)
		autoAnswer = on
		log(on and "Auto answer ON" or "Auto answer OFF")
	end

	local previousOnChat = onChat
	onChat = function(speaker, text)
		if not running or not speaker then return end
		local owner = isAllowed(speaker)
		if not owner and speaker == LocalPlayer then return end
		local lower = string.lower(trim(text))

		if owner then
			local name = string.match(lower, "^ai%s+run%s+(.+)$")
			if name then
				if scripts[name] then
					if runCode(scripts[name], name) then
						sendReply("AI running " .. name .. "!")
					end
				else
					sendReply("I don't have that script")
				end
				return
			elseif lower == "ai scripts" then
				local names = {}
				for key in pairs(scripts) do
					table.insert(names, key)
				end
				sendReply(#names > 0 and "Scripts: " .. table.concat(names, ", ") or "No saved scripts")
				return
			elseif lower == "ai auto on" or lower == "ai auto off" then
				setAuto(lower == "ai auto on")
				sendReply(autoAnswer and "Auto answer on!" or "Auto answer off!")
				return
			end
		end

		if autoAnswer then
			local expr = findMath(lower)
			if expr then
				return previousOnChat(speaker, "ai " .. expr)
			end
			if string.find(lower, "do math", 1, true) and not string.match(lower, "%d") then
				sendReply("Sure! Type any math, like 12 x 8")
				return
			end
			local first = string.match(lower, "^%a+")
			if not owner and QUESTION_WORDS[first] and string.sub(lower, -1) == "?" and #string.split(lower, " ") >= 3 then
				return previousOnChat(speaker, "ai " .. text)
			end
		end

		previousOnChat(speaker, text)
	end

	-- script panel
	local main = ui.screen and ui.screen:FindFirstChildOfClass("Frame")
	if main then
		local box = create("Frame", {
			Size = UDim2.fromOffset(230, 152),
			Position = UDim2.new(1, 6, 0, 114),
			BackgroundColor3 = Color3.fromRGB(22, 23, 30),
			BorderSizePixel = 0,
		}, main)
		round(box, 12)
		create("UIStroke", { Color = PURPLE, Thickness = 1.5 }, box)

		local function field(y, height, hint, multiline)
			local object = create("TextBox", {
				Size = UDim2.new(1, -16, 0, height),
				Position = UDim2.fromOffset(8, y),
				BackgroundColor3 = DARK,
				BorderSizePixel = 0,
				PlaceholderText = hint,
				Text = "",
				TextColor3 = Color3.new(1, 1, 1),
				Font = Enum.Font.Code,
				TextSize = 11,
				ClearTextOnFocus = false,
				ClipsDescendants = true,
				MultiLine = multiline,
				TextXAlignment = Enum.TextXAlignment.Left,
				TextYAlignment = multiline and Enum.TextYAlignment.Top or Enum.TextYAlignment.Center,
			}, box)
			round(object, 6)
			return object
		end

		local nameBox = field(6, 24, "Script name", false)
		local codeBox = field(34, 60, "Paste script here", true)
		local runButton = button("RUN", GREEN, box, UDim2.new(0.5, -10, 0, 22), UDim2.fromOffset(8, 100))
		local saveButton = button("SAVE", PURPLE, box, UDim2.new(0.5, -10, 0, 22), UDim2.new(0.5, 2, 0, 100))
		local autoButton = button("AUTO ANSWER: ON", GREEN, box, UDim2.new(1, -16, 0, 20), UDim2.fromOffset(8, 126))

		connect(runButton.Activated, function()
			local code = codeBox.Text
			local name = string.lower(trim(nameBox.Text))
			if trim(code) == "" then
				code = scripts[name]
			end
			if code then
				runCode(code, name ~= "" and name or "script")
			else
				log("Paste a script or type a saved name")
			end
		end)
		connect(saveButton.Activated, function()
			local name = string.lower(trim(nameBox.Text))
			if name == "" or trim(codeBox.Text) == "" then
				log("Add a name and a script first")
				return
			end
			scripts[name] = codeBox.Text
			local saved = writefile and pcall(writefile, SCRIPT_FILE, HttpService:JSONEncode(scripts))
			log(saved and "Saved script: " .. name or "Saved until you close: " .. name)
			codeBox.Text = ""
		end)
		connect(autoButton.Activated, function()
			setAuto(not autoAnswer)
		end)
		connect(RunService.Heartbeat, function()
			autoButton.Text = autoAnswer and "AUTO ANSWER: ON" or "AUTO ANSWER: OFF"
			autoButton.BackgroundColor3 = autoAnswer and GREEN or DARK
			box.Visible = main.Size.Y.Offset > 100
		end)
	end
end
