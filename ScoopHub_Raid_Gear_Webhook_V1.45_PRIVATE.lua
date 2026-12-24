-- ScoopHub Premium V1.45 | Raid Gear Monitor + Auto Raid + Auto Summon + Private Dashboard
-- Gear monitor, direct normal raid repeat, manual-button fallback and optional Pixelmas PLAY AGAIN.
local SCOOPHUB_GUI_LIBRARY_URL = "https://raw.githubusercontent.com/rhiannamilagros-png/new/refs/heads/main/new26.lua"
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local player = Players.LocalPlayer
local runtimeKey = "ScoopHubRaidGearMonitor"
local env = type(getgenv) == "function" and getgenv() or _G
if game.PlaceId ~= 127888232241302 then
    warn("[ScoopHub] This monitor is configured for place 127888232241302.")
    return
end
if type(env[runtimeKey]) == "function" then pcall(env[runtimeKey]) end
local function child(parent, name)
    local v = parent:WaitForChild(name, 15)
    assert(v, "Missing game object: " .. name)
    return v
end
local shared = child(RS, "Shared")
local Equip = require(child(shared, "Equip"))
local Meta = require(child(shared, "Meta"))
local Images = RS:FindFirstChild("Images") -- Gear icons are individual StringValues.
local battle = child(child(RS, "Remotes"), "Battle")
assert(battle:IsA("RemoteEvent"), "Battle is not a RemoteEvent")

-- Preserve the GUI library's built-in startup initialization, including
-- its automatic EnabledAFK() call. An additional Space tap is enabled below.
local source = game:HttpGet(SCOOPHUB_GUI_LIBRARY_URL)
source = source:gsub("\r\n", "\n")
local chunk, compileError = loadstring(source)
assert(chunk, compileError)
local Library = chunk()
assert(type(Library) == "table" and type(Library.CreateWindow) == "function", "Incompatible GUI library")
local alive, enabled = true, false
local connection, window, tab, urlInput, statusLabel
local pending, running, revision = {}, false, 0
local replay: {[string]: any} = {enabled = false, delay = 0, running = false, pending = nil, usedButtons = setmetatable({}, {__mode = "k"})}
local replayStatusLabel
local stopNormalOnClose, replayTabRefresh, normalResultListener, normalBattleListener
-- Exact-match selection: each gear rarity can be enabled independently.
-- All enabled by default, preserving the previous monitor behavior.
local selectedRarities = {}
for rarityId in ipairs(Meta.GearRarities) do
    selectedRarities[rarityId] = true
end
local function rarityAllowed(rarityId)
    return selectedRarities[rarityId] == true
end
local function jobAllowed(job)
    return job.test or rarityAllowed(job.rarityId)
end
local seenIds, seenObjects = {}, setmetatable({}, {__mode = "k"})
local function cleanup()
    if not alive then return end
    if replay.stopDashboard then pcall(replay.stopDashboard) end
    if replay.stopSummon then pcall(replay.stopSummon) end
    if stopNormalOnClose then pcall(stopNormalOnClose) end
    alive, enabled = false, false
    replay.enabled, replay.pending = false, nil
    revision += 1
    table.clear(pending)
    if connection then connection:Disconnect(); connection = nil end
    if env[runtimeKey] == cleanup then env[runtimeKey] = nil end
    if window and not window.Closed then window:Destroy() end
end
env[runtimeKey] = cleanup
local function status(message, good)
    if not alive then return end
    if statusLabel and statusLabel.Parent then
        statusLabel.Text = tostring(message)
        statusLabel.TextColor3 = good == true and Library.Theme.Success or good == false and Library.Theme.Text or Library.Theme.Muted
    end
    if tab then tab:SetStatus(enabled and "WEBHOOK ON" or "WEBHOOK OFF", enabled and true or nil) end
end
local function validUrl(url)
    url = tostring(url or ""):match("^%s*(.-)%s*$")
    if url:match("^https://discord%.com/api/webhooks/%d+/[%w_%-]+$") then return url end
    return nil
end
local function maskedName(name)
    return name:sub(1, math.min(3, math.max(0, #name - 1))) .. "**"
end
local function colorNumber(c)
    if typeof(c) ~= "Color3" then return 16761902 end
    return math.round(c.R*255)*65536 + math.round(c.G*255)*256 + math.round(c.B*255)
end
local function makeEmbed(name, rarity, color, salvaged, test)
    return {
        title = test and "GEAR WEBHOOK TEST" or (salvaged and "GEAR DROPPED" or "GEAR SECURED"),
        description = test and "This is a sample notification, not a real drop."
            or ("**" .. name .. "** " .. (salvaged and "dropped and was salvaged in-game." or "was secured successfully.")),
        color = color,
        fields = {
            {name = "PLAYER", value = maskedName(player.Name), inline = true},
            {name = "GEAR", value = name, inline = true},
            {name = "RARITY", value = rarity, inline = true},
        },
        footer = {text = "SCOOPHUB PREMIUM V1.45  •  discord.gg/WxgqUa9Qz"},
        timestamp = DateTime.now():ToIsoDate(),
    }
end
local function requestFunction()
    return (syn and syn.request) or (http and http.request) or http_request or request
end
-- UIKit.addPieceIcon uses Assets.Id(item.t), which reads Images[item.t].Value.
-- Discord cannot render rbxassetid:// URLs. Resolve public Roblox thumbnails
-- to HTTPS CDN URLs; never use credentials or attempt to bypass private assets.
local thumbnailCache = {}
local function resolveGearThumbnail(gearType, fn)
    if type(gearType) ~= "string" then return nil end
    Images = Images or RS:FindFirstChild("Images")
    local image = Images and Images:FindFirstChild(gearType)
    if not image or not image:IsA("StringValue") then return nil end
    local raw = image.Value
    local assetId = raw:match("^rbxassetid://(%d+)$")
        or raw:match("^%d+$")
        or raw:match("^https://www%.roblox%.com/asset/%?id=(%d+)$")
        or raw:match("^http://www%.roblox%.com/asset/%?id=(%d+)$")
        or raw:match("^rbxthumb://type=Asset&id=(%d+)&")
    if not assetId then return nil end
    local cached = thumbnailCache[assetId]
    if cached and os.clock() < cached.expires then return cached.url end
    local endpoint = "https://thumbnails.roblox.com/v1/assets?assetIds=" .. assetId
        .. "&size=150x150&format=Png&isCircular=false&returnPolicy=PlaceHolder"
    local url
    local ok, response = pcall(fn, {Url = endpoint, Method = "GET"})
    if ok and type(response) == "table" and tonumber(response.StatusCode or response.Status) == 200 then
        local decoded, payload = pcall(HttpService.JSONDecode, HttpService, response.Body or "")
        if decoded and type(payload) == "table" and type(payload.data) == "table" then
            for _, row in ipairs(payload.data) do
                if type(row) == "table" and (tostring(row.targetId) == assetId or (tonumber(row.targetId) ~= nil and tonumber(row.targetId) == tonumber(assetId))) and row.state == "Completed"
                    and type(row.imageUrl) == "string" and row.imageUrl:match("^https://[%w%-]+%.rbxcdn%.com/") then
                    url = row.imageUrl
                    break
                end
            end
        end
    end
    -- Cache valid URLs for the session; retry failed or pending lookups later.
    thumbnailCache[assetId] = {url = url, expires = os.clock() + (url and 3600 or 30)}
    return url
end
local function post(job)
    local fn = requestFunction()
    if type(fn) ~= "function" then return false, "HTTP unavailable" end
    if not alive or job.revision ~= revision or (not job.test and not enabled) then return false, "Canceled" end
    if not jobAllowed(job) then return false, "Filtered" end
    local imageOk, thumbnail = pcall(resolveGearThumbnail, job.gearType, fn)
    if imageOk and thumbnail then job.embed.thumbnail = {url = thumbnail} end
    local body = HttpService:JSONEncode({username = "ScoopHub | Gear Monitor", allowed_mentions = {parse = {}}, embeds = {job.embed}})
    for attempt = 1, 3 do
        if not alive or job.revision ~= revision or (not job.test and not enabled) then return false, "Canceled" end
        if not jobAllowed(job) then return false, "Filtered" end
        local ok, result = pcall(fn, {Url = job.url, Method = "POST", Headers = {["Content-Type"] = "application/json"}, Body = body})
        if not ok or type(result) ~= "table" then return false, "Request failed" end
        local code = tonumber(result.StatusCode or result.Status)
        if code and code >= 200 and code < 300 then return true, (job.gearType and not job.embed.thumbnail) and "Image unavailable" or nil end
        if code ~= 429 or attempt == 3 then return false, "HTTP " .. tostring(code or "unknown") end
        local delay = 2
        local parsed, payload = pcall(HttpService.JSONDecode, HttpService, result.Body or "")
        if parsed and type(payload) == "table" then delay = math.clamp(tonumber(payload.retry_after) or 2, 0.25, 60) end
        task.wait(delay)
    end
    return false, "Request failed"
end
local function enqueue(embed, test, gearType, rarityId)
    if not test and not rarityAllowed(rarityId) then return false end
    local url = validUrl(urlInput:Get())
    if not url then status("Enter a valid webhook URL", false); return false end
    if #pending >= 100 then status("Webhook queue full", false); return false end
    pending[#pending+1] = {embed = embed, url = url, test = test, revision = revision, gearType = gearType, rarityId = rarityId}
    if running then return true end
    running = true
    task.spawn(function()
        while alive and #pending > 0 do
            local job = table.remove(pending, 1)
            local safe, ok, reason = pcall(post, job)
            if alive and job.revision == revision and reason ~= "Filtered" then
                status(safe and ok and ((job.test and "Test sent" or "Gear alert sent") .. (reason == "Image unavailable" and " (no image)" or "")) or (safe and reason or "Webhook error"), safe and ok == true)
            end
            if alive and #pending > 0 then task.wait(0.4) end
        end
        running = false
    end)
    return true
end
local function handleGear(item)
    if type(item) ~= "table" or type(item.t) ~= "string" then return end
    local def = Equip.Def(item.t)
    local rarityId = tonumber(item.r)
    local rarity = Meta.GearRarities[rarityId]
    if not def or not rarity then status("Unrecognized gear data", false); return end
    if not rarityAllowed(rarityId) then return end
    local name = tostring(def.name or item.t)
    local id = item.id
    local key = (type(id) == "string" or type(id) == "number") and tostring(id) or nil
    -- A definition ID is not an individual drop ID. Never deduplicate by type.
    if key == item.t then key = nil end
    if seenObjects[item] or (key and seenIds[key]) then return end
    local accepted = enqueue(makeEmbed(name, rarity.name, colorNumber(rarity.color), item.auto ~= nil and item.auto ~= false, false), false, item.t, rarityId)
    if accepted then
        seenObjects[item] = true
        if key then seenIds[key] = true end
    end
end
window = Library:CreateWindow({GuiName = "ScoopHubRaidGearMonitor", BrandPrimary = "SCOOPHUB", BrandAccent = "PREMIUM", Version = "V1.45", Byline = "By Scoop", Discord = "discord.gg/WxgqUa9Qz", OnClose = cleanup})
tab = window:AddTab({Name = "Webhook", Order = 10})
-- Grow a Garden 2 Auto Buy Pet webhook layout, adapted for a single gear URL.
-- Keep new26.lua as the window shell, but draw a full-width custom panel.
local theme = Library.Theme
local function new(class, props, parent)
    local object = Instance.new(class)
    for key, value in pairs(props) do object[key] = value end
    object.Parent = parent
    return object
end
local function corner(object, radius)
    new("UICorner", {CornerRadius = UDim.new(0, radius or 5)}, object)
    return object
end
local function text(parent, value, x, y, size, color, font)
    return new("TextLabel", {Text = value, Position = UDim2.new(0, x, 0, y), Size = size,
        Font = font or theme.Font, TextSize = 12, TextColor3 = color or theme.Dim,
        BackgroundTransparency = 1, TextXAlignment = Enum.TextXAlignment.Left}, parent)
end
local function button(parent, value, pos, size, bg)
    return corner(new("TextButton", {Text = value, Position = pos, Size = size,
        Font = theme.Font, TextSize = 11, TextColor3 = theme.White,
        BackgroundColor3 = bg or theme.RedDark, BorderSizePixel = 0}, parent), 5)
end
-- Use the library's own scrolling/touch handling, not its half-width sections.
tab:_build()
local totalRarities = #Meta.GearRarities
local rarityRows = math.ceil(totalRarities / 2)
local panelHeight = 230 + rarityRows * 30
local panel = corner(new("Frame", {Name = "WebhookPanel", Position = UDim2.fromOffset(12, 8),
    Size = UDim2.new(1, -28, 0, panelHeight), BackgroundColor3 = theme.Panel,
    BackgroundTransparency = .12, BorderSizePixel = 0, ClipsDescendants = true}, tab.Scroll), 8)
new("UIGradient", {Color = ColorSequence.new(Color3.fromRGB(43,17,24), Color3.fromRGB(18,8,12)), Rotation = 20}, panel)
new("UIStroke", {Color = theme.Line, Thickness = 1.1, Transparency = .42}, panel)
-- The library normally reflows left/right cards on orientation changes. Keep
-- this single custom panel full width and its canvas scrollable instead.
function tab:_reflow()
    if not self.Scroll or not self.Scroll.Parent then return end
    local bottom = panelHeight + 8 + 24
    self.Scroll.CanvasSize = UDim2.fromOffset(0, bottom)
    if self.CanvasEnd then self.CanvasEnd.Position = UDim2.fromOffset(0, bottom - 1) end
end
tab:_reflow()
text(panel, "WEBHOOK ALERTS", 10, 6, UDim2.new(1,-20,0,14), theme.Text).TextSize = 11
local intro = text(panel, "Receive Discord alerts for selected raid gear rarities only.", 12, 26, UDim2.new(1,-24,0,24), theme.Muted, Enum.Font.Gotham)
intro.TextWrapped = true
text(panel, "Discord Webhook URL", 12, 58, UDim2.new(1,-24,0,14))
local box = corner(new("TextBox", {Name = "WebhookUrlBox", Text = "",
    PlaceholderText = "https://discord.com/api/webhooks/...", Font = Enum.Font.Gotham,
    TextSize = 12, TextColor3 = theme.White, PlaceholderColor3 = theme.Muted,
    BackgroundColor3 = theme.Input, BorderSizePixel = 0, ClipsDescendants = true,
    ClearTextOnFocus = false, TextTruncate = Enum.TextTruncate.AtEnd,
    TextXAlignment = Enum.TextXAlignment.Left, Position = UDim2.fromOffset(12,76),
    Size = UDim2.new(1,-96,0,28), Visible = false}, panel), 5)
new("UIPadding", {PaddingLeft = UDim.new(0,8), PaddingRight = UDim.new(0,8)}, box)
local masked = button(panel, "Tap to enter webhook URL", box.Position, box.Size, theme.Input)
masked.Font = Enum.Font.Gotham
masked.TextColor3 = theme.Muted
masked.TextXAlignment = Enum.TextXAlignment.Left
new("UIPadding", {PaddingLeft = UDim.new(0,8), PaddingRight = UDim.new(0,8)}, masked)
local show = button(panel, "SHOW", UDim2.new(1,-76,0,76), UDim2.fromOffset(64,28), theme.Surface3)
local revealed = false
local function refreshMask()
    masked.Text = box.Text == "" and "Tap to enter webhook URL" or string.rep("•", 18)
    box.Visible = revealed
    masked.Visible = not revealed
    show.Text = revealed and "HIDE" or "SHOW"
end
local function reveal(on, focus)
    if not on and box:IsFocused() then box:ReleaseFocus() end
    revealed = on
    refreshMask()
    if on and focus then box:CaptureFocus() end
end
show.Activated:Connect(function() reveal(not revealed, false) end)
masked.Activated:Connect(function() reveal(true, true) end)
urlInput = {Get = function() return box.Text end}
text(panel, "Enable Gear Webhook", 12, 117, UDim2.new(1,-100,0,16))
local switch = corner(new("TextButton", {Name = "WebhookToggle", Text = "", BackgroundColor3 = theme.RedDark,
    BorderSizePixel = 0, AutoButtonColor = false, Position = UDim2.new(1,-62,0,113), Size = UDim2.fromOffset(48,24)}, panel), 12)
local knob = corner(new("Frame", {BackgroundColor3 = theme.White, BorderSizePixel = 0,
    AnchorPoint = Vector2.new(0,.5), Position = UDim2.new(0,3,.5,0), Size = UDim2.fromOffset(18,18)}, switch), 9)
local function switchState(on)
    switch.BackgroundColor3 = on and theme.Success or theme.RedDark
    knob.Position = on and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
end
switch.Activated:Connect(function()
    revision += 1
    table.clear(pending)
    if not enabled and not validUrl(urlInput:Get()) then
        status("Enter webhook URL first", false)
        reveal(true, true)
        return
    end
    enabled = not enabled
    switchState(enabled)
    status(enabled and "Listening for gear" or "Webhook disabled", enabled and true or nil)
end)
box:GetPropertyChangedSignal("Text"):Connect(function()
    revision += 1
    table.clear(pending)
    local valid = validUrl(box.Text) ~= nil
    if enabled and not valid then enabled = false; switchState(false) end
    refreshMask()
    status(valid and (enabled and "Listening for gear" or "Webhook URL set") or "Enter webhook URL", valid and true or nil)
end)
local test = button(panel, "TEST WEBHOOK", UDim2.fromOffset(12,148), UDim2.new(1,-24,0,26), theme.RedDark)
test.Activated:Connect(function()
    local testId = "eq_gl_core"
    local def = Equip.Def(testId)
    local rarity = Meta.GearRarities[4]
    enqueue(makeEmbed(def and def.name or "Crimson Core", rarity and rarity.name or "Legendary", rarity and colorNumber(rarity.color) or 16761902, false, true), true, testId)
end)
text(panel, "RARITY FILTER", 12, 188, UDim2.new(.5,-12,0,14), theme.Dim).TextSize = 10
local filterCount = text(panel, "", 12, 188, UDim2.new(1,-24,0,14), theme.Muted, Enum.Font.Gotham)
filterCount.TextSize = 11
filterCount.TextXAlignment = Enum.TextXAlignment.Right
local rarityButtons = {}
local function updateFilterStatus()
    local count = 0
    for rarityId, rarity in ipairs(Meta.GearRarities) do
        local selected = rarityAllowed(rarityId)
        if selected then count += 1 end
        local b = rarityButtons[rarityId]
        if b then
            b.Text = rarity.name .. (selected and ": ON" or ": OFF")
            b.BackgroundColor3 = selected and theme.Success or theme.RedDark
            b.TextColor3 = theme.White
        end
    end
    for index = #pending, 1, -1 do
        if not jobAllowed(pending[index]) then table.remove(pending, index) end
    end
    filterCount.Text = tostring(count) .. "/" .. tostring(totalRarities) .. " selected"
    status(count == 0 and "No rarities selected; gear alerts paused" or (enabled and "Listening for selected gear" or "Webhook disabled"), enabled and count > 0 and true or nil)
end
for rarityId, rarity in ipairs(Meta.GearRarities) do
    local id = rarityId
    local col = (id-1) % 2
    local y = 206 + math.floor((id-1)/2) * 30
    local b = button(panel, rarity.name, UDim2.new(col*.5, col==0 and 12 or 4, 0, y), UDim2.new(.5,-16,0,24), theme.Success)
    rarityButtons[id] = b
    b.Activated:Connect(function()
        selectedRarities[id] = not rarityAllowed(id)
        updateFilterStatus()
    end)
end
statusLabel = text(panel, "Webhook disabled", 12, panelHeight-22, UDim2.new(1,-24,0,14), theme.Muted, Enum.Font.Gotham)
statusLabel.Name = "WebhookStatusLabel"
statusLabel.TextSize = 11
statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
refreshMask()
updateFilterStatus()
-- Dashboard adapters expose only explicit GUI settings, not arbitrary commands.
replay.dashboardAdapters={}
replay.dashboardAdapters.webhook={
    blocked=function() return box:IsFocused() end,
    read=function()
        local mask=0
        for id in ipairs(Meta.GearRarities) do if selectedRarities[id] then mask=mask+2^(id-1) end end
        local url=validUrl(box.Text) or ""
        return {enabled=enabled and url~="",url=url,rarityMask=mask}
    end,
    apply=function(v)
        if box:IsFocused() then return false,"finish editing the webhook URL" end
        if type(v.url)~="string" or (v.url~="" and not validUrl(v.url)) or type(v.enabled)~="boolean"
            or type(v.rarityMask)~="number" or v.rarityMask<0 or v.rarityMask>255 or v.rarityMask%1~=0
            or (v.enabled and v.url=="") then return false,"invalid webhook settings" end
        if box.Text~=v.url then box.Text=v.url end
        revision=revision+1; table.clear(pending)
        enabled=v.enabled
        for id in ipairs(Meta.GearRarities) do selectedRarities[id]=math.floor(v.rarityMask/2^(id-1))%2==1 end
        switchState(enabled); refreshMask(); updateFilterStatus()
        return true
    end,
    activity=function() return enabled and "ON" or "OFF" end
}

-- Auto Raid tab: only use the visible, native Winter Raid replay button.
-- No raid remotes, party changes, or cooldown bypasses are added.
local function replayStatus(message, good)
    if not alive then return end
    if replayStatusLabel and replayStatusLabel.Parent and replayStatusLabel.Text ~= message then
        replayStatusLabel.Text = message
        replayStatusLabel.TextColor3 = good and theme.Success or theme.Muted
    end
end

local function visibleInGui(object, root)
    if not object or not object:IsDescendantOf(root) then return false end
    local node = object
    while node and node ~= root do
        if node:IsA("GuiObject") and not node.Visible then return false end
        if node:IsA("LayerCollector") and not node.Enabled then return false end
        node = node.Parent
    end
    return node == root
end

local function replayButtonText(object)
    if object:IsA("TextButton") then
        return string.upper(object.Text:match("^%s*(.-)%s*$"))
    end
    for _, childObject in ipairs(object:GetChildren()) do
        if childObject:IsA("TextLabel") and childObject.Visible then
            return string.upper(childObject.Text:match("^%s*(.-)%s*$"))
        end
    end
    return ""
end

local function replayTick()
    local pendingResult = replay.pending
    if not alive or not replay.enabled or not pendingResult then return end
    local now = os.clock()
    if now >= pendingResult.expires then
        replay.pending = nil
        replayStatus("Replay window expired")
        return
    end
    -- Allow the game's raid-end handler to build the result screen.
    if now < pendingResult.earliest then return end
    local gui = player:FindFirstChildOfClass("PlayerGui")
    local resultFrame = gui and gui:FindFirstChild("RaidResult", true)
    if not resultFrame or not visibleInGui(resultFrame, gui) then
        if pendingResult.sawPanel then
            replay.pending = nil
            replayStatus("Waiting for next raid")
        else
            replayStatus("Waiting for raid results")
        end
        return
    end
    pendingResult.sawPanel = true
    local autoButton = resultFrame:FindFirstChild("WinterAuto", true)
    if autoButton and autoButton:IsA("GuiButton") and visibleInGui(autoButton, gui)
        and replayButtonText(autoButton) == "STOP AUTO" then
        replay.pending = nil
        replayStatus("Native Auto Raid active", true)
        return
    end
    local replayButton = resultFrame:FindFirstChild("RaidReplay", true)
    if not replayButton or not replayButton:IsA("GuiButton")
        or not visibleInGui(replayButton, gui)
        or replayButton.AbsoluteSize.X <= 0 or replayButton.AbsoluteSize.Y <= 0 then
        pendingResult.readySince = nil
        replayStatus("Waiting for available replay")
        return
    end
    if replay.usedButtons[replayButton] then
        replay.pending = nil
        replayStatus("Replay already clicked", true)
        return
    end
    local label = replayButtonText(replayButton)
    if label ~= "PLAY AGAIN" then
        pendingResult.readySince = nil
        replayStatus(label:match("^WAIT %d+S$") and ("Cooldown: " .. label) or "Waiting for PLAY AGAIN")
        return
    end
    -- The UI already enforces party leader eligibility and event availability.
    -- Also honor the normal GUI enabled state if this property is supported.
    local readable, interactable = pcall(function() return replayButton.Interactable end)
    if readable and interactable == false then
        pendingResult.readySince = nil
        replayStatus("Replay button disabled")
        return
    end
    if pendingResult.button ~= replayButton then
        pendingResult.button = replayButton
        pendingResult.readySince = nil
    end
    pendingResult.readySince = pendingResult.readySince or now
    if now - pendingResult.readySince < replay.delay then
        replayStatus("PLAY AGAIN ready; waiting " .. tostring(replay.delay) .. "s")
        return
    end
    -- Use exactly the existing button event. Its own handler checks cooldown,
    -- native auto state, and the current result token before making a request.
    if type(firesignal) ~= "function" then
        replay.pending = nil
        replayStatus("UI click unavailable in this executor")
        return
    end
    replay.usedButtons[replayButton] = true
    replay.pending = nil
    local ok = pcall(firesignal, replayButton.Activated, nil, 1)
    replayStatus(ok and "PLAY AGAIN clicked; waiting for next raid" or "Replay click failed; use game button", ok)
end

local function startReplayWorker()
    if replay.running or not alive or not replay.enabled or not replay.pending then return end
    replay.running = true
    task.spawn(function()
        while alive and replay.enabled and replay.pending do
            local ok = pcall(replayTick)
            if not ok then
                replay.pending = nil
                replayStatus("Replay UI error; use game button")
                break
            end
            if replay.pending then task.wait(0.15) end
        end
        replay.running = false
    end)
end

local function onReplayResult(result)
    -- The latest game's ResultBody only displays RaidReplay on a Krampus win.
    -- All other raid types retain their existing native Auto Raid functionality.
    if result.result ~= "win" or result.boss ~= "krampus" then
        replay.pending = nil
        if replay.enabled then replayStatus("Waiting for Winter Raid clear") end
        return
    end
    local id = result.replayId
    if type(id) == "string" or type(id) == "number" then
        if replay.lastId == id then return end
        replay.lastId = id
    else
        replay.lastId = nil
    end
    local now = os.clock()
    replay.pending = {earliest = now + 0.25, expires = now + 40}
    if replay.enabled then
        replayStatus("Waiting for PLAY AGAIN")
        startReplayWorker()
    end
end

local autoTab = window:AddTab({Name = "Auto Raid", Order = 20})
autoTab:_build()
local autoHeight = 218
local autoPanel = corner(new("Frame", {Name = "AutoRaidPanel", Position = UDim2.fromOffset(12, 8),
    Size = UDim2.new(1, -28, 0, autoHeight), BackgroundColor3 = theme.Panel,
    BackgroundTransparency = .12, BorderSizePixel = 0, ClipsDescendants = true}, autoTab.Scroll), 8)
new("UIGradient", {Color = ColorSequence.new(Color3.fromRGB(43,17,24), Color3.fromRGB(18,8,12)), Rotation = 20}, autoPanel)
new("UIStroke", {Color = theme.Line, Thickness = 1.1, Transparency = .42}, autoPanel)
function autoTab:_reflow()
    if not self.Scroll or not self.Scroll.Parent then return end
    local bottom = autoHeight + 32
    self.Scroll.CanvasSize = UDim2.fromOffset(0, bottom)
    if self.CanvasEnd then self.CanvasEnd.Position = UDim2.fromOffset(0, bottom - 1) end
end
autoTab:_reflow()
text(autoPanel, "PIXELMAS RAID", 10, 6, UDim2.new(1,-20,0,14), theme.Text).TextSize = 11
local replayIntro = text(autoPanel, "Automatically press PLAY AGAIN after a Winter Raid clear, once the button is ready.", 12, 25, UDim2.new(1,-24,0,32), theme.Muted, Enum.Font.Gotham)
replayIntro.TextWrapped = true
text(autoPanel, "Auto Play Again", 12, 69, UDim2.new(1,-100,0,16))
local replaySwitch = corner(new("TextButton", {Name = "AutoReplayToggle", Text = "",
    BackgroundColor3 = theme.RedDark, BorderSizePixel = 0, AutoButtonColor = false,
    Position = UDim2.new(1,-62,0,65), Size = UDim2.fromOffset(48,24)}, autoPanel), 12)
local replayKnob = corner(new("Frame", {BackgroundColor3 = theme.White, BorderSizePixel = 0,
    AnchorPoint = Vector2.new(0,.5), Position = UDim2.new(0,3,.5,0), Size = UDim2.fromOffset(18,18)}, replaySwitch), 9)
text(autoPanel, "Replay delay after cooldown", 12, 101, UDim2.new(1,-24,0,14))
local delayButtons = {}
local function updateDelayButtons()
    for seconds, control in pairs(delayButtons) do
        control.BackgroundColor3 = replay.delay == seconds and theme.Success or theme.RedDark
    end
end
for index, seconds in ipairs({0, 1, 3}) do
    local delayValue = seconds
    local control = button(autoPanel, seconds == 0 and "INSTANT" or tostring(seconds) .. "S",
        UDim2.new((index-1)/3, index == 1 and 12 or 4, 0, 123),
        UDim2.new(1/3,-12,0,27), theme.RedDark)
    delayButtons[seconds] = control
    control.Activated:Connect(function()
        replay.delay = delayValue
        if replay.pending then replay.pending.readySince = nil end
        updateDelayButtons()
    end)
end
updateDelayButtons()
local replayNote = text(autoPanel, "Respects in-game cooldown, native Auto Raid and party-leader availability.", 12, 158,
    UDim2.new(1,-24,0,28), theme.Muted, Enum.Font.Gotham)
replayNote.TextWrapped = true
replayStatusLabel = text(autoPanel, "Auto Play Again disabled", 12, 196, UDim2.new(1,-24,0,14), theme.Muted, Enum.Font.Gotham)
replayStatusLabel.TextSize = 11
replayStatusLabel.TextTruncate = Enum.TextTruncate.AtEnd
local function updateReplayToggle()
    replaySwitch.BackgroundColor3 = replay.enabled and theme.Success or theme.RedDark
    replayKnob.Position = replay.enabled and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
    if replayTabRefresh then replayTabRefresh()
    else autoTab:SetStatus(replay.enabled and "AUTO REPLAY ON" or "AUTO REPLAY OFF", replay.enabled and true or nil) end
end
replaySwitch.Activated:Connect(function()
    if not replay.enabled and type(firesignal) ~= "function" then
        replayStatus("UI click unavailable in this executor")
        return
    end
    replay.enabled = not replay.enabled
    if replay.pending then replay.pending.readySince = nil end
    updateReplayToggle()
    if replay.enabled then
        replayStatus("Waiting for Winter Raid clear", true)
        startReplayWorker()
    else
        replayStatus("Auto Play Again disabled")
    end
end)
updateReplayToggle()

replay.dashboardAdapters.pixelmas={
    read=function() return {enabled=replay.enabled,delay=replay.delay} end,
    apply=function(v)
        if type(v.enabled)~="boolean" or (v.delay~=0 and v.delay~=1 and v.delay~=3) then return false,"invalid replay settings" end
        if v.enabled and type(firesignal)~="function" then return false,"native click unavailable" end
        replay.delay=v.delay
        if replay.pending then replay.pending.readySince=nil end
        updateDelayButtons()
        if replay.enabled~=v.enabled then
            replay.enabled=v.enabled; updateReplayToggle()
            if replay.enabled then replayStatus("Waiting for Winter Raid clear",true); startReplayWorker()
            else replayStatus("Auto Play Again disabled") end
        end
        return true
    end,
    activity=function() return replay.enabled and "ON" or "OFF" end
}

-- Normal Raid Bosses: direct game-native raid requests or GUI repeat fallback.
do
    local bosses = {
        {key = "raid_gun", name = "Arsenal Horror"},
        {key = "rb_golem", name = "Siege Golem"},
        {key = "rb_twin", name = "Twin Devils"},
    }
    local difficulties = {"NORMAL", "NIGHTMARE", "ABYSS"}
    local normalBossByKey = {}
    for _, boss in ipairs(bosses) do normalBossByKey[boss.key] = boss end
    local normal: {[string]: any} = {boss = 1, diff = 1, mode = "direct", role = "leader", enabled = false, epoch = 0,
        running = false, stopping = false, config = nil, active = false, completed = 0}
    local normalStatusLabel, normalSwitch, normalKnob
    local bossButtons, diffButtons, modeButtons = {}, {}, {}
    local roleButtons, multiNames = {}, {leader = "", member = ""}
    local multiInput, multiInputLabel, multiPane, normalToggleLabel, multiLayout
    normal.picker = {open = false, height = 0, connections = {}}
    -- Fast local UI response; retain the game's own readiness checks.
    local UI_POLL = 0.03
    local FIGHT_WATCHDOG = 0.35
    local BACK_SETTLE = 0.35
    local RECOVERY_SETTLE = 0.80
    local LAUNCH_TIMEOUT = 12
    local SOLO_LOBBY_GRACE = 0.75
    local MAX_LAUNCH_ATTEMPTS = 4
    local visibleCache: {[string]: any} = {}

    local function normalStatus(message, good)
        if alive and normalStatusLabel and normalStatusLabel.Parent then
            normalStatusLabel.Text = message
            normalStatusLabel.TextColor3 = good and theme.Success or theme.Muted
        end
    end

    local function refreshNormalControls()
        if not alive then return end
        local locked = normal.enabled or normal.running or normal.stopping
        local following = normal.mode == "multi" and normal.role == "member"
        for i, control in ipairs(bossButtons) do
            control.BackgroundColor3 = not following and i == normal.boss and theme.Success or theme.RedDark
            control.AutoButtonColor = not locked and not following
        end
        for i, control in ipairs(diffButtons) do
            control.BackgroundColor3 = not following and i == normal.diff and theme.Success or theme.RedDark
            control.AutoButtonColor = not locked and not following
        end
        for mode, control in pairs(modeButtons) do
            control.BackgroundColor3 = mode == normal.mode and theme.Success or theme.RedDark
            control.AutoButtonColor = not locked
        end
        for role, control in pairs(roleButtons) do
            control.BackgroundColor3 = role == normal.role and theme.Success or theme.RedDark
            control.AutoButtonColor = not locked
        end
        if multiInput then
            multiInput.AutoButtonColor = not locked
            multiInputLabel.Text = normal.role == "leader" and "Member usernames (select 1-3)" or "Leader username (select 1)"
            if normal.picker.update then normal.picker.update() end
        end
        if multiLayout then multiLayout() end
        normalSwitch.BackgroundColor3 = normal.enabled and theme.Success or theme.RedDark
        normalKnob.Position = normal.enabled and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
        local label = normal.stopping and "STOPPING" or normal.enabled and (normal.active and (normal.mode == "multi" and "PARTY ON" or normal.mode == "direct" and "DIRECT ON" or "BOSS REPEAT ON") or (following and "MEMBER WAITING" or "STARTING"))
            or replay.enabled and "PIXELMAS ON" or "AUTO RAID OFF"
        autoTab:SetStatus(label, (normal.active or (normal.enabled and following) or replay.enabled) and true or nil)
    end

    -- Use only the live RollBrawl UI. Avoid requiring the game's Screens
    -- modules from an executor thread (that can wait on another context).
    local function guiRoot()
        local gui = player:FindFirstChildOfClass("PlayerGui")
        local root = gui and gui:FindFirstChild("RollBrawl")
        if root and root:IsA("ScreenGui") and root.Enabled then return root, gui end
        return nil, nil
    end

    local function usableButton(object, gui)
        if not object or not gui or not object:IsA("GuiButton") or not visibleInGui(object, gui)
            or object.AbsoluteSize.X <= 0 or object.AbsoluteSize.Y <= 0 then return false end
        local ok, value = pcall(function() return object.Interactable end)
        return not ok or value ~= false
    end

    local function hasText(object, gui, expected)
        if object:IsA("TextButton") and string.upper(object.Text) == expected then return true end
        for _, label in ipairs(object:GetChildren()) do
            if label:IsA("TextLabel") and visibleInGui(label, gui)
                and string.upper(label.Text:match("^%s*(.-)%s*$")) == expected then return true end
        end
        return false
    end

    local function findButton(name, expected, scope, zIndex)
        local root, gui = guiRoot()
        if not root then return nil end
        for _, object in ipairs((scope or root):GetDescendants()) do
            if (not name or object.Name == name) and (not zIndex or object.ZIndex == zIndex)
                and usableButton(object, gui) and (not expected or hasText(object, gui, expected)) then
                return object
            end
        end
        return nil
    end

    local function findVisible(name)
        local root, gui = guiRoot()
        if not root then return nil end
        -- The raid result and battle HUD controls persist across battles.
        -- Reuse them while they belong to the active game's ScreenGui.
        local cached = visibleCache[name]
        if cached and cached.Parent and cached.Name == name and cached:IsDescendantOf(root) then
            if visibleInGui(cached, gui) then return cached end
            if name ~= "RaidResult" or os.clock() < (visibleCache.resultScanAt or 0) then return nil end
        end
        if name == "RaidResult" then visibleCache.resultScanAt = os.clock() + 0.20 end
        local hidden
        for _, object in ipairs(root:GetDescendants()) do
            if object.Name == name and object:IsA("GuiObject") then
                if visibleInGui(object, gui) then
                    visibleCache[name] = object
                    return object
                end
                hidden = hidden or object
            end
        end
        visibleCache[name] = hidden
        return nil
    end

    local function stillStarting(epoch)
        return alive and normal.enabled and normal.epoch == epoch
    end

    local function waitFor(epoch, seconds, predicate, stopping, fastPoll)
        local began = os.clock()
        local deadline = began + seconds
        repeat
            if not alive or normal.epoch ~= epoch or (not stopping and not normal.enabled) then return nil end
            local result = predicate()
            if result then return result end
            task.wait((fastPoll or os.clock() - began < 1) and UI_POLL or 0.12)
        until os.clock() >= deadline
        return nil
    end

    local function clickNative(object, epoch, stopping, preferConnection)
        local root, gui = guiRoot()
        if not root or not object or not object:IsDescendantOf(root)
            or not usableButton(object, gui) or (type(firesignal) ~= "function" and not (preferConnection and type(getconnections) == "function")) then return false end
        -- The original handler may yield while submitting its own request.
        -- Run it separately and let the main worker verify UI changes with
        -- a timeout rather than waiting indefinitely for the handler.
        normal.lastClickError = nil
        local ticket = {done = false}
        task.spawn(function()
            if not alive or normal.epoch ~= epoch or (not stopping and not normal.enabled) then
                ticket.done = true
                return
            end
            local ok, err = pcall(function()
                -- Revalidate the exact button before dispatch. Potassium's
                -- documented Connection:Fire is an alternate event route
                -- only after a prior attempt left the same panel visible.
                if not usableButton(object, gui) then return end
                if preferConnection and type(getconnections) == "function" then
                    local inspected, connections = pcall(getconnections, object.Activated)
                    if inspected and type(connections) == "table" then
                        local candidate, count = nil, 0
                        for _, entry in pairs(connections) do
                            if entry.Enabled == true and entry.LuaConnection == true and entry.ForeignState ~= true then
                                candidate, count = entry, count + 1
                            end
                        end
                        if count == 1 and candidate then
                            candidate:Fire(nil, 1)
                            return
                        end
                    end
                end
                if type(firesignal) == "function" then firesignal(object.Activated, nil, 1)
                else error("Native BACK signal unavailable") end
            end)
            ticket.done = true
            if not ok and normal.epoch == epoch then
                normal.lastClickError = tostring(err)
                warn("[ScoopHub] Native GUI click: " .. tostring(err))
            end
        end)
        return true, ticket
    end

    local function homePage()
        local _, gui = guiRoot()
        if not gui then return nil end
        local solo = findButton("PlaySolo", "PLAY SOLO")
        if not solo then return nil end
        local page = solo.Parent
        while page and page ~= gui and page.Name ~= "Page" do page = page.Parent end
        if not page or page == gui or not visibleInGui(page, gui) then return nil end
        return page, solo, gui
    end

    local function selectedBoss(page, gui, config)
        if not page or not gui then return false end
        for _, label in ipairs(page:GetDescendants()) do
            if label:IsA("TextLabel") and label.ZIndex == 43
                and string.upper(label.Text) == string.upper(config.name)
                and visibleInGui(label, gui) then return true end
        end
        return false
    end

    local function pageFor(buttonObject)
        local _, gui = guiRoot()
        if not gui or not buttonObject then return nil end
        local page = buttonObject.Parent
        while page and page ~= gui and page.Name ~= "Page" do page = page.Parent end
        if not page or page == gui or not visibleInGui(page, gui) then return nil end
        return page, buttonObject, gui
    end

    local function lobbyPage()
        return pageFor(findButton("StartRaid", "START RAID"))
    end

    local function lobbyMatches(page, gui, config)
        if not page or not gui then return false end
        for _, label in ipairs(page:GetDescendants()) do
            if label:IsA("TextLabel") and label.ZIndex == 43 and visibleInGui(label, gui) then
                local value = string.upper(label.Text):gsub("%s+", " ")
                if value:find("'S PARTY - " .. string.upper(config.name) .. " - ", 1, true) then
                    -- The game's leader-only START RAID button plus the
                    -- lobby header must describe the selected solo party.
                    return tonumber(value:match("(%d+)%s*/%s*%d+%s+PLAYERS")) == 1
                end
            end
        end
        return false
    end

    local function difficultyIndex(page, gui)
        if not page or not gui then return nil end
        for _, label in ipairs(page:GetDescendants()) do
            if label.Name == "DiffName" and label:IsA("TextLabel") and visibleInGui(label, gui) then
                local value = string.upper(label.Text):match("^%s*(%a+)")
                for i, name in ipairs(difficulties) do if value == name then return i end end
            end
        end
        return nil
    end

    local function getRaidTile()
        local tile = findButton("Tile_raids")
        if not tile then return nil end
        return findButton("Go", "VIEW BOSSES", tile)
    end

    local function inFight()
        -- LeaveRaid is visible during a raid, even with native Auto Raid OFF.
        return findVisible("LeaveRaid") or findVisible("RaidAutoFight")
    end

    local function openRaidMenu(epoch)
        if homePage() or lobbyPage() then return true end
        if findVisible("RaidResult") or inFight() then return false, "Waiting for the current raid to finish" end
        local go = getRaidTile()
        if not go then
            normalStatus("Opening PLAY menu...")
            local play = waitFor(epoch, 8, function() return findButton("Tab_play") end)
            if not play or not clickNative(play, epoch, false) then return false, "PLAY button unavailable" end
            normalStatus("Waiting for RAIDS tile...")
            go = waitFor(epoch, 6, getRaidTile)
        end
        if not go then return false, "RAIDS tile did not open; check the game menu" end
        normalStatus("Opening RAID BOSS menu...")
        if not clickNative(go, epoch, false) then return false, "VIEW BOSSES click failed" end
        if not waitFor(epoch, 8, function() return homePage() or lobbyPage() end) then
            return false, "Raid menu did not open; check in-game messages"
        end
        return true
    end

    local function selectDifficulty(epoch, config, isLobby)
        local getPage = isLobby and lobbyPage or homePage
        for _ = 1, 3 do
            if not stillStarting(epoch) then return false, "Canceled" end
            local page, _, gui = getPage()
            local matches = isLobby and lobbyMatches(page, gui, config) or (not isLobby and selectedBoss(page, gui, config))
            if not matches then return false, "Selected raid or solo party changed" end
            local current = difficultyIndex(page, gui)
            if not current then return false, "Could not read the game difficulty" end
            if current == config.diff then return true end
            normalStatus("Selecting " .. difficulties[config.diff] .. "...")
            local prefix = isLobby and "LobbyDiff" or "Diff"
            local step = findButton(prefix .. (current < config.diff and "Next" or "Prev"), nil, page)
            if not clickNative(step, epoch, false) then return false, "Difficulty arrow unavailable" end
            local expected = current + (current < config.diff and 1 or -1)
            if not waitFor(epoch, 5, function()
                local p, _, g = getPage()
                return difficultyIndex(p, g) == expected
            end) then return false, "Difficulty button did not respond" end
        end
        local page, _, gui = getPage()
        return difficultyIndex(page, gui) == config.diff, "Difficulty not confirmed"
    end

    local function ensureNativeOff(page)
        -- Do not click or modify any native Auto Raid setting. If it is
        -- already enabled, pause instead of interfering with its replay.
        return not findButton("RaidAuto", "AUTO RAID: ON", page)
    end

    local function bagWarning()
        local root, gui = guiRoot()
        -- Notes.BagCheck opens a window named BagWarn. Never acknowledge
        -- PLAY ANYWAY automatically: the game may salvage new gear.
        local warning = root and root:FindFirstChild("BagWarn", true)
        return warning and visibleInGui(warning, gui)
    end

    local function launchState()
        if findVisible("RaidResult") or inFight() then return "fight" end
        if bagWarning() then return "bag" end
        return nil
    end

    local function launchClick(object, epoch)
        if normal.launchTicket and not normal.launchTicket.done then return false end
        local ok, ticket = clickNative(object, epoch, false)
        if ok then normal.launchTicket = ticket end
        return ok
    end

    local function startLobby(epoch, config)
        local page, start, gui = lobbyPage()
        if not lobbyMatches(page, gui, config) then
            return false, "The lobby does not match your selected solo boss"
        end
        local ok, reason = selectDifficulty(epoch, config, true)
        if not ok then return false, reason end
        page, start, gui = lobbyPage()
        if not lobbyMatches(page, gui, config) or difficultyIndex(page, gui) ~= config.diff then
            return false, "Lobby boss or difficulty is not confirmed"
        end
        if not ensureNativeOff(page) then return false, "Turn the game's native Auto Raid OFF first" end
        if not stillStarting(epoch) then return false, "Canceled" end
        if bagWarning() then return false, "Storage warning: clear your bag or choose manually" end
        if launchState() == "fight" then return true end
        normalStatus("Clicking START RAID...")
        if not launchClick(start, epoch) then return false, "START RAID click failed", true end
        return true
    end

    local function startSelectedOnce(epoch, config)
        local initial = launchState()
        if initial == "fight" then return true end
        if initial == "bag" then return false, "Storage warning: clear your bag or choose manually" end
        local opened, reason = openRaidMenu(epoch)
        if not opened then return false, reason end
        if lobbyPage() then
            local ok, why, retry = startLobby(epoch, config)
            if not ok then return false, why, retry end
        else
            local page, _, gui = homePage()
            if not selectedBoss(page, gui, config) then
                normalStatus("Selecting " .. config.name .. "...")
                local tabButton = findButton(nil, string.upper(config.name), page, 44)
                if not tabButton or not clickNative(tabButton, epoch, false) then return false, "Selected boss button unavailable" end
                if not waitFor(epoch, 5, function()
                    local p, _, g = homePage()
                    return selectedBoss(p, g, config)
                end) then return false, "Boss selection did not change" end
            end
            local ok, why = selectDifficulty(epoch, config, false)
            if not ok then return false, why end
            local p, solo, g = homePage()
            if not selectedBoss(p, g, config) or difficultyIndex(p, g) ~= config.diff then
                return false, "Boss or difficulty is not confirmed"
            end
            if not ensureNativeOff(p) then return false, "Turn the game's native Auto Raid OFF first" end
            if not stillStarting(epoch) then return false, "Canceled" end
            if bagWarning() then return false, "Storage warning: clear your bag or choose manually" end
            if launchState() == "fight" then return true end
            normalStatus("Clicking PLAY SOLO...")
            if not launchClick(solo, epoch) then return false, "PLAY SOLO click failed", true end

            -- The native PLAY SOLO handler creates a party and immediately
            -- requests start. The lobby can briefly appear between those
            -- operations. Give the native handler a chance to finish.
            local reached = waitFor(epoch, LAUNCH_TIMEOUT, function()
                return launchState() or (lobbyPage() and "lobby")
            end)
            if reached == "bag" then return false, "Storage warning: clear your bag or choose manually" end
            if not reached then return false, "PLAY SOLO did not start", true end
            if reached == "fight" then return true end
            if reached == "lobby" then
                normalStatus("Waiting for solo party to start...")
                local automatic = waitFor(epoch, SOLO_LOBBY_GRACE, launchState)
                if automatic == "fight" then return true end
                if automatic == "bag" then return false, "Storage warning: clear your bag or choose manually" end
                -- Never send START RAID when the PLAY SOLO click is still
                -- running. If the executor returns early, allow the grace
                -- period above and verify the leader's lobby again.
                if normal.launchTicket and not normal.launchTicket.done then
                    automatic = waitFor(epoch, LAUNCH_TIMEOUT, function()
                        return launchState() or (normal.launchTicket.done and "done")
                    end)
                    if automatic == "fight" then return true end
                    if automatic == "bag" then return false, "Storage warning: clear your bag or choose manually" end
                    if not automatic then return false, "PLAY SOLO request still pending", true end
                end
                local started, whyStart, retry = startLobby(epoch, config)
                if not started then return false, whyStart, retry end
            end
        end
        normalStatus("Waiting for raid to start...")
        local entered = waitFor(epoch, LAUNCH_TIMEOUT, launchState)
        if entered == "bag" then return false, "Storage warning: clear your bag or choose manually" end
        if entered ~= "fight" then return false, "START RAID did not begin", true end
        return true
    end

    local function canRetryLaunch(config)
        if bagWarning() or findVisible("RaidResult") or inFight() then return false end
        local p, _, g = lobbyPage()
        if p then
            return lobbyMatches(p, g, config) and difficultyIndex(p, g) == config.diff and ensureNativeOff(p)
        end
        p, _, g = homePage()
        return p and selectedBoss(p, g, config) and difficultyIndex(p, g) == config.diff and ensureNativeOff(p)
    end

    local function startSelected(epoch, config)
        local lastReason
        for attempt = 1, MAX_LAUNCH_ATTEMPTS do
            if not stillStarting(epoch) then return false, "Canceled" end
            if normal.foreignResult then return false, "Unexpected raid result; stopped" end
            local ok, reason, retry = startSelectedOnce(epoch, config)
            if ok then return true end
            lastReason = reason
            if not retry then return false, reason end
            if not stillStarting(epoch) then return false, "Canceled" end
            if launchState() == "fight" then return true end
            if bagWarning() then return false, "Storage warning: clear your bag or choose manually" end
            if attempt == MAX_LAUNCH_ATTEMPTS then break end
            -- Back off only for failed launches. No concurrent clicks,
            -- blind retries, or retries when the menu/configuration changes.
            normal.recoverySettle = RECOVERY_SETTLE
            normalStatus(reason .. " - retry " .. (attempt + 1) .. "/" .. MAX_LAUNCH_ATTEMPTS .. "...")
            local earliest = os.clock() + 0.75 * 2^(attempt - 1)
            local ready = waitFor(epoch, LAUNCH_TIMEOUT, function()
                local state = launchState()
                if state then return state end
                if os.clock() >= earliest and (not normal.launchTicket or normal.launchTicket.done)
                    and canRetryLaunch(config) then return "retry" end
                return nil
            end)
            if ready == "fight" then return true end
            if ready == "bag" then return false, "Storage warning: clear your bag or choose manually" end
            if ready ~= "retry" then
                return false, reason .. " - retry unsafe or request still pending"
            end
        end
        return false, (lastReason or "Raid launch failed") .. " after " .. MAX_LAUNCH_ATTEMPTS .. " attempts; check game"
    end

    local function matchingResult(frame, config)
        local _, gui = guiRoot()
        if not frame or not gui then return false end
        local wanted = string.upper(config.name) .. " - " .. difficulties[config.diff]
        for _, label in ipairs(frame:GetDescendants()) do
            if label:IsA("TextLabel") and label.ZIndex == 63 and visibleInGui(label, gui) then
                local value = string.upper(label.Text):gsub("%s+", " "):match("^%s*(.-)%s*$")
                if value == wanted then return true end
            end
        end
        return false
    end

    local function handleResult(epoch, config)
        local result = findVisible("RaidResult")
        if not result then return false, "Raid result disappeared" end
        if normal.foreignResult then return false, "Unexpected raid result; stopped" end
        if not waitFor(epoch, 0.5, function()
            return normal.foreignResult or (findVisible("RaidResult") == result and matchingResult(result, config))
        end) then return false, "Result is for a different boss or difficulty" end
        if normal.foreignResult then return false, "Unexpected raid result; stopped" end
        -- Only BACK is valid for manual replay. Never click LEAVE or a
        -- native STOP AUTO button, which would change the game's own mode.
        local back = waitFor(epoch, 5, function()
            local frame = findVisible("RaidResult")
            if frame == result and matchingResult(frame, config) then
                return findButton("RaidBack", "BACK", frame)
            end
            return nil
        end)
        if not back then return false, "BACK unavailable; check native Auto Raid is OFF" end
        normalStatus("Raid finished - clicking BACK...", true)
        local clicked, backTicket = clickNative(back, epoch, false)
        if not clicked then return false, "BACK click failed" end
        if not waitFor(epoch, 7, function() return not findVisible("RaidResult") end) then
            return false, "BACK did not close the result"
        end
        normal.completed = normal.completed + 1
        normal.lastResult = nil
        -- BACK hides the result immediately, before the game's server
        -- request finishes. Wait for HUD exit AND a short settle period.
        -- If a launch was missed earlier, give subsequent rounds more time.
        local earliest = os.clock() + (normal.recoverySettle or BACK_SETTLE)
        if not waitFor(epoch, 15, function()
            if os.clock() < earliest or not backTicket.done or findVisible("RaidResult") or inFight() then return nil end
            return homePage() or lobbyPage() or not inFight()
        end) then return false, "Game did not return to raid menu after BACK" end
        return true
    end

    -- Wake on the game's result panel changing rather than repeatedly
    -- scanning its HUD throughout a fight. The watchdog handles a missed
    -- signal, rebuilt HUD, or a battle ending without a result.
    local function waitForFightResult(epoch)
        local gate = Instance.new("BindableEvent")
        local watched, watchConnection, timer
        local gateActive = true
        local function wake()
            if gateActive then gate:Fire() end
        end
        normal.wakeFight = wake
        local safe, result, reason = pcall(function()
            local missingSince
            while stillStarting(epoch) and not findVisible("RaidResult") do
                if normal.foreignResult then return false, "Unexpected raid result; stopped" end
                if not inFight() then
                    missingSince = missingSince or os.clock()
                    if os.clock() - missingSince > 10 then return false, "Raid ended without a visible result" end
                else
                    missingSince = nil
                end
                local frame = visibleCache.RaidResult
                if watched ~= frame then
                    if watchConnection then watchConnection:Disconnect(); watchConnection = nil end
                    watched = frame
                    if watched and watched.Parent then
                        watchConnection = watched:GetPropertyChangedSignal("Visible"):Connect(wake)
                    end
                end
                timer = task.delay(FIGHT_WATCHDOG, wake)
                gate.Event:Wait()
                pcall(task.cancel, timer)
                timer = nil
            end
            return true
        end)
        normal.wakeFight = nil
        gateActive = false
        if timer then pcall(task.cancel, timer) end
        if watchConnection then watchConnection:Disconnect() end
        gate:Destroy()
        if not safe then error(result) end
        return result, reason
    end

    local function normalStart(epoch, config)
        normalStatus("Finding the game HUD...")
        if not waitFor(epoch, 10, guiRoot) then return false, "Game HUD not found (RollBrawl)" end
        -- Starting from an already visible raid result or in-progress raid
        -- is supported. The exact boss/difficulty is verified at results.
        while stillStarting(epoch) do
            if normal.foreignResult then return false, "Unexpected raid result; stopped" end
            local resultFrame = findVisible("RaidResult")
            if resultFrame then
                normal.active = true
                refreshNormalControls()
                local ok, reason = handleResult(epoch, config)
                if not ok then return false, reason end
                normalStatus("Starting next " .. config.name .. " raid...", true)
            elseif inFight() then
                normal.active = true
                refreshNormalControls()
                normalStatus(config.name .. " / " .. difficulties[config.diff] .. " - waiting for result", true)
                -- Do not touch the fight. Wait for the actual results panel.
                local ok, reason = waitForFightResult(epoch)
                if not ok then return false, reason end
            else
                normalStatus("Starting " .. config.name .. " / " .. difficulties[config.diff] .. "...")
                local ok, reason = startSelected(epoch, config)
                if not ok then return false, reason end
                normal.active = true
                refreshNormalControls()
            end
        end
        return false, "Canceled"
    end

    -- Direct mode uses only the game's own Raid request protocol and read-only
    -- Party/Battle events. No menu navigation, native Auto Raid changes, or
    -- client-side battle manipulation. Keep one request outstanding at a time.
    local directCtx
    local DIRECT_START_GAP = 8 -- Shared.Raid.StartGap in the supplied game dump
    local DIRECT_REPLY_TIMEOUT = 20
    local DIRECT_FIGHT_TIMEOUT = 900
    -- Explicit temporary mode rejections may last hours. Never use a
    -- retry-count limit or increasing backoff for these refusals.
    local DIRECT_MODE_RETRY_DELAY = 1

    local function multiPartyMatches(party, config)
        if type(party) ~= "table" or party.auto == true or tonumber(party.leader) ~= config.leaderId
            or not normalBossByKey[party.boss] or not tonumber(party.diff) or tonumber(party.diff) < 1 or tonumber(party.diff) > 3
            or (config.key and party.boss ~= config.key) or (config.diff and tonumber(party.diff) ~= config.diff)
            or type(party.members) ~= "table" or #party.members < 1 or #party.members > 4 then return false end
        local seen = {}
        for _, member in ipairs(party.members) do
            local id = type(member) == "table" and tonumber(member.id)
            if not id or seen[id] or (config.role == "leader" and not config.expected[id]) then return false end
            seen[id] = true
        end
        return seen[config.leaderId] == true and seen[player.UserId] == true
    end

    local function multiPartyFull(party, config)
        return multiPartyMatches(party, config) and config.role == "leader" and #party.members == config.expectedCount
    end

    -- Native lobby fallback for a missing/stale party event. Require the
    -- leader-only START RAID button, the exact selected boss/difficulty,
    -- actual username labels, and the configured number of real players.
    -- Filled-in heroes do not count as members.
    local function multiVisibleRoster(config, requireFull)
        if config.role ~= "leader" or not config.expectedNames then return false end
        local page, start, gui = lobbyPage()
        if not page or not start or not gui or not ensureNativeOff(page) or difficultyIndex(page, gui) ~= config.diff then return false end
        local headerCount
        local prefix = string.upper(config.leaderName) .. "'S PARTY - " .. string.upper(config.name) .. " - "
        for _, label in ipairs(page:GetDescendants()) do
            if label:IsA("TextLabel") and label.ZIndex == 43 and visibleInGui(label, gui) then
                local value = string.upper(label.Text):gsub("%s+", " ")
                if value:sub(1,#prefix) == prefix then
                    headerCount = tonumber(value:match("(%d+)%s*/%s*%d+%s+PLAYERS"))
                    break
                end
            end
        end
        if not headerCount or headerCount < 1 or headerCount > config.expectedCount
            or (requireFull and headerCount ~= config.expectedCount) then return false end
        local seen, count = {}, 0
        for _, spot in ipairs(page:GetDescendants()) do
            if spot:IsA("GuiObject") and spot.Name:match("^Spot[1-4]$") and visibleInGui(spot, gui) then
                for _, label in ipairs(spot:GetDescendants()) do
                    if label:IsA("TextLabel") and label.ZIndex == 45 and visibleInGui(label, gui)
                        and label.Position and label.Position.X.Offset == 8 and label.Position.Y.Offset == 163 then
                        local name = string.upper(label.Text):gsub("^%s*%[VIP[^%]]*%]%s*", "")
                            :gsub("%s*%(LEADER%)%s*$", ""):match("^%s*(.-)%s*$")
                        if name and name ~= "" and not name:find("FILLED IN BY ", 1, true) then
                            if not config.expectedNames[name] or seen[name] then return false end
                            seen[name] = true; count = count + 1
                        end
                    end
                end
            end
        end
        return count == headerCount and seen[string.upper(config.leaderName)] == true
    end

    local function multiRosterReady(ctx)
        -- An authoritative matching party remains the preferred source;
        -- a verified visible lobby can recover an outdated member count.
        if ctx.abort then return false end
        if ctx.party and (not multiPartyMatches(ctx.party, ctx.config) or ctx.party.state ~= "lobby") then return false end
        return multiPartyFull(ctx.party, ctx.config) or multiVisibleRoster(ctx.config, true)
    end

    local function directPartyMatches(party, config)
        if config.role then return multiPartyMatches(party, config) end
        return type(party) == "table"
            and party.boss == config.key and tonumber(party.diff) == config.diff
            and tonumber(party.leader) == player.UserId
            and type(party.members) == "table" and #party.members == 1
            and type(party.members[1]) == "table"
            and tonumber(party.members[1].id) == player.UserId
            and party.auto ~= true
    end

    local function loadDirectPlayerData(epoch)
        local client = RS:FindFirstChild("Client")
        local module = client and client:FindFirstChild("PlayerData")
        if not module or not module:IsA("ModuleScript") then
            return nil, "PlayerData unavailable; select GUI mode"
        end
        -- Some executors use a different module context. Never call Init or
        -- block the whole script waiting for the game's client data to load.
        if not normal.directDataTicket or (normal.directDataTicket.done and not normal.directDataTicket.data) then
            local ticket = {done = false}
            normal.directDataTicket = ticket
            task.spawn(function()
                local ok, value = pcall(require, module)
                if ok and type(value) == "table" then ticket.data = value end
                ticket.done = true
            end)
        end
        local ticket = normal.directDataTicket
        normalStatus("Direct: checking loaded player data...")
        local data = waitFor(epoch, 6, function()
            if not ticket.done or not ticket.data then return nil end
            local ok, loaded = pcall(function() return ticket.data.IsLoaded() end)
            if ok and loaded then return ticket.data end
            return nil
        end)
        if not data then return nil, "Direct data unavailable; select GUI mode" end
        return data
    end

    local function directGuard(ctx, checkBag)
        if not stillStarting(ctx.epoch) then return false, "Canceled" end
        if ctx.abort then return false, ctx.abort end
        local safe, reason = pcall(function()
            if not ctx.data.IsLoaded() then return "Player data not loaded" end
            local state = ctx.data.Get()
            if type(state) ~= "table" then return "Player data unavailable" end
            if state.raidAuto == true then return "Turn the game's native Auto Raid OFF first" end
            -- Do not disable Auto Repeat merely because the locally
            -- observed inventory is near its warning threshold. The game's
            -- actual storage dialog and server decisions remain authoritative.
            if checkBag and bagWarning() then
                return "Storage warning; resolve it manually"
            end
            return nil
        end)
        if not safe then return false, "Direct state check failed; select GUI mode" end
        if reason then return false, reason end
        if ctx.party and ctx.party.auto == true then return false, "Native Auto Raid is active; no direct request sent" end
        return true
    end

    local recovery: {[string]: any} = {}
    function recovery.isLobby(party)
        if type(party) ~= "table" or party.state ~= "lobby" or party.auto == true
            or not tonumber(party.leader) or type(party.members) ~= "table" then return false end
        for _, member in ipairs(party.members) do
            if type(member) == "table" and tonumber(member.id) == player.UserId then return true end
        end
        return false
    end

    local function directRequest(ctx, action: string, a, b)
        if not stillStarting(ctx.epoch) then return nil, "Canceled" end
        if ctx.abort then return nil, ctx.abort end
        if normal.directTicket and not normal.directTicket.done then return nil, "Previous raid request still pending" end
        local revisionBefore = ctx.partyRevision
        local clearsOnLeave = action == "leave" and ctx.config.role == "leader"
        local requestedAt = os.clock()
        local ticket = {done = false}
        normal.directTicket = ticket
        task.spawn(function()
            if not stillStarting(ctx.epoch) or ctx.abort then ticket.done = true; return end
            local ok, reply = pcall(function()
                -- Shared.Net.Func("Raid") resolves this exact RemoteFunction.
                return ctx.remote:InvokeServer(action, a, b)
            end)
            ticket.safe, ticket.reply, ticket.done = ok, reply, true
        end)
        if not waitFor(ctx.epoch, DIRECT_REPLY_TIMEOUT, function() return ticket.done end, false, ctx.config.role ~= nil) then
            return nil, stillStarting(ctx.epoch) and (action .. " response timed out; no further requests sent") or "Canceled"
        end
        if ctx.config.role then ctx.lastRoundTrip = os.clock() - requestedAt end
        local reply = ticket.reply
        if not ticket.safe or type(reply) ~= "table" then
            return nil, action .. " returned no confirmed response; stopped"
        end
        -- list can provide a parties snapshot; the mutating actions must be acknowledged.
        if reply.ok ~= true and not (action == "list" and reply.ok ~= false and type(reply.parties) == "table") then
            local msg = type(reply.msg) == "string" and reply.msg:sub(1, 120) or "server refused the request"
            local lower = string.lower(msg)
            local modeBusy = (action == "create" or action == "start" or action == "join")
                and lower:find("finish your story stage", 1, true)
                and lower:find("boss rush first", 1, true)
            local partyRace = action == "join" and ctx.config.role == "member"
                and (lower:find("party not found", 1, true) or lower:find("party is full", 1, true)
                    or lower:find("party no longer exists", 1, true))
            local cooldown = action == "start" and tonumber(lower:match("the next raid can start in%s+(%d+%.?%d*)%s*s"))
            if cooldown and cooldown >= 0 and cooldown < math.huge then
                return nil, action .. ": " .. msg, "start-cooldown", cooldown
            end
            if action == "create" and ctx.config.role == "leader"
                and lower:find("you are already in a party", 1, true) then
                -- Some refusals include the current lobby, which the
                -- following read-only reconciliation can verify.
                if ctx.partyRevision == revisionBefore and type(reply.party) == "table" then
                    ctx.party = reply.party
                end
                return nil, action .. ": " .. msg, "existing-party"
            end
            if action == "back" and reply.ok == false then
                if type(reply.party) == "table" and not directPartyMatches(reply.party,ctx.config) then
                    ctx.abort = "Server reported a different party or native Auto Raid; BACK stopped"
                    return nil,ctx.abort
                end
                return nil, action .. ": " .. msg, "back-refused"
            end
            return nil, action .. ": " .. msg, modeBusy and "mode-busy" or partyRace and "party-race" or nil
        end
        if ctx.partyRevision == revisionBefore then
            if type(reply.party) == "table" then
                ctx.party = reply.party
            elseif (action == "list" or action == "back") and (not ctx.config.role or reply.party == false) then
                ctx.party = nil
            elseif clearsOnLeave then
                ctx.party = nil
            end
        end
        if type(reply.party) == "table" and not directPartyMatches(reply.party, ctx.config)
            and not (ctx.reconcileCreate and (action == "list" or action == "leave") and recovery.isLobby(reply.party)) then
            return nil, "Server reported a different party or native auto is ON"
        end
        return reply
    end

    local function directOnParty(ctx, kind, party)
        if directCtx ~= ctx or not stillStarting(ctx.epoch) then return end
        if kind == "party" and type(party) == "table" then
            ctx.partyRevision = ctx.partyRevision + 1
            ctx.party = party
            if not directPartyMatches(party, ctx.config) and not (ctx.reconcileCreate and recovery.isLobby(party)) then
                ctx.abort = "Party boss, difficulty, owner, size or native auto changed"
            elseif ctx.config.role and ctx.phase == "returning" then
                if party.state == "lobby" or party.state == "vote" then ctx.returnLobbySeen = true end
                if party.state == "fight" and ctx.returnLobbySeen then ctx.nextFight = true end
            elseif party.state == "fight" and (ctx.phase == "starting" or ctx.phase == "fight") then
                ctx.fightSeen = true
            end
        elseif kind == "closed" then
            ctx.partyRevision = ctx.partyRevision + 1
            ctx.party = nil
            if ctx.config.role and ctx.phase == "returning" then ctx.returnLobbySeen = true end
        elseif kind == "auto" then
            ctx.abort = "Native Auto Raid became active; direct repeat stopped"
        end
    end

    function recovery.multiFightProof(config, key, diff, leaderId, fresh)
        local numericDiff = tonumber(diff)
        if not normal.enabled or normal.mode ~= "multi" or not config or not config.role
            or not normalBossByKey[key] or not numericDiff or not difficulties[numericDiff] then return nil end
        leaderId = tonumber(leaderId)
        if not leaderId or leaderId ~= config.leaderId or (config.key and key ~= config.key)
            or (config.diff and numericDiff ~= config.diff) then return nil end
        local previous = normal.multiFight
        if not fresh and previous and previous.epoch == normal.epoch and previous.key == key
            and previous.diff == numericDiff and previous.leaderId == leaderId then return previous end
        local proof = {epoch=normal.epoch,key=key,name=normalBossByKey[key].name,
            diff=numericDiff,leaderId=leaderId,role=config.role}
        normal.multiFight = proof
        return proof
    end

    function recovery.multiResultProof(config, result, uiOnly)
        if not normal.enabled or normal.mode ~= "multi" or not config or not config.role
            or type(result) ~= "table" or result.autoIn ~= nil or not normalBossByKey[result.boss]
            or not config.leaderId then return nil end
        local numericDiff = tonumber(result.diff)
        if not numericDiff or not difficulties[numericDiff] then return nil end
        if config.key and result.boss ~= config.key or config.diff and numericDiff ~= config.diff then return nil end
        local proof = normal.multiFight
        if not proof or proof.counted or proof.epoch ~= normal.epoch or proof.key ~= result.boss
            or proof.diff ~= tonumber(result.diff) or proof.leaderId ~= config.leaderId then
            proof = recovery.multiFightProof(config,result.boss,result.diff,config.leaderId,true)
        end
        if not proof then return end
        if proof.finished and normal.multiReturn == proof then
            -- Late delivery of raidend upgrades a UI-only result; no duplicate
            -- count or second return for the same fight.
            if not uiOnly then proof.event = true end
            return proof
        end
        proof.finished, proof.event, proof.receivedAt = true, not uiOnly, os.clock()
        normal.multiReturn = proof
        return proof
    end

    normalBattleListener = function(kind, state)
        if normal.resuming then return end
        local ctx = directCtx
        if type(state) ~= "table" or (kind ~= "state" and kind ~= "wave") then return end
        local raid = state.raid
        local config = normal.config
        if normal.enabled and normal.mode == "multi" and config and type(raid) == "table"
            and config.leaderId and (tonumber(raid.leader) == config.leaderId
                or (raid.leader == nil and ctx and ctx.party and directPartyMatches(ctx.party,config)
                    and ctx.party.state == "fight")) then
            local previous = normal.multiFight
            local fresh = (ctx and ctx.phase == "starting" and not ctx.fightSeen)
                or (ctx and ctx.phase == "returning" and ctx.returnLobbySeen and not ctx.nextFight)
                or (not ctx and previous and previous.counted)
            recovery.multiFightProof(config,raid.boss,raid.diff,raid.leader or config.leaderId,fresh)
        end
        if not ctx or not stillStarting(ctx.epoch) then return end
        if ctx.config.role and ctx.phase == "returning" and not raid and tonumber(state.wave) then
            ctx.returnBattleExited = true
        end
        local nextRound = ctx.config.role and ctx.phase == "returning"
            and (ctx.returnLobbySeen or (ctx.returnBattleExited and kind == "state"))
        if type(raid) == "table" and (ctx.phase == "starting" or ctx.phase == "fight" or nextRound) then
            if raid.boss ~= ctx.config.key or tonumber(raid.diff) ~= ctx.config.diff
                or (raid.leader ~= nil and tonumber(raid.leader) ~= (ctx.config.leaderId or player.UserId)) then
                ctx.abort = "A different raid started; direct repeat stopped"
            elseif nextRound then
                ctx.nextFight = true
            else
                ctx.fightSeen = true
            end
        end
    end

    local function directOnResult(ctx, result)
        local nextRound = ctx.config.role and ctx.phase == "returning" and ctx.nextFight
        if ctx.phase ~= "starting" and ctx.phase ~= "fight" and not nextRound then return end
        if result.boss ~= ctx.config.key or tonumber(result.diff) ~= ctx.config.diff then
            ctx.abort = "Unexpected raid result; direct repeat stopped"
            return
        end
        if result.autoIn ~= nil then
            ctx.abort = "Native Auto Raid is active; direct repeat stopped"
            return
        end
        if type(result.result) ~= "string" then
            ctx.abort = "Invalid raid-end result; stopped"
            return
        end
        if nextRound then ctx.nextResult = result else ctx.result = result end
        if ctx.config.role then
            if nextRound then normal.multiFight = nil end
            local proof = recovery.multiResultProof(ctx.config,result,false)
            if nextRound then ctx.nextProof = proof else ctx.returnProof = proof end
        end
    end

    function recovery.check(ctx)
        local valid, why = directGuard(ctx, true)
        if not valid then return false, why end
        if ctx.phase == "starting" and (ctx.fightSeen or ctx.result) then
            return false, "Raid started during recovery; no duplicate request sent"
        end
        local root, gui = guiRoot()
        if not root then return false, "Game HUD unavailable", "wait-mode" end
        if inFight() or findVisible("RaidResult") then
            return false, "Another battle or result is active; no retry sent"
        end
        for _, name in ipairs({"LeaveStory", "GiveUpRush"}) do
            local control = root:FindFirstChild(name, true)
            if control and visibleInGui(control, gui) then
                return false, "Story/Boss Rush is active", "wait-mode"
            end
        end
        return true
    end

    function recovery.waitRetryReady(ctx)
        while stillStarting(ctx.epoch) do
            local valid, why, classification = recovery.check(ctx)
            if valid then return true end
            if classification ~= "wait-mode" then return false,why end
            -- Never force the other mode to end or send repeated mutating
            -- requests while its HUD explicitly shows it is still active.
            normalStatus("Raid retry paused: "..tostring(why).." - waiting...",true)
            task.wait(0.20)
        end
        return false,"Canceled"
    end

    -- Only used when the leader has explicitly received "already in a
    -- party", or is enabling repeat from a confirmed mismatched lobby.
    -- Keep the normal membership validation suspended only for this
    -- inspection/leave sequence, and never leave an active battle.
    function recovery.existingParty(ctx)
        local valid, why = recovery.check(ctx)
        if not valid then return nil, why end
        normalStatus("Leader: checking existing party...", true)
        local listed, listWhy = directRequest(ctx, "list", nil, nil)
        if not listed then return nil, listWhy end
        valid, why = recovery.check(ctx)
        if not valid then return nil, why end
        if not ctx.party then
            -- The list may omit the personal party. No blind LEAVE or
            -- rapid CREATE loop: keep waiting and retry a confirmed refusal.
            local due = os.clock() + 0.5
            if not waitFor(ctx.epoch, 1.5, function() return ctx.abort or os.clock() >= due end) then
                return nil, "Canceled"
            end
            valid, why = recovery.check(ctx)
            if not valid then return nil, why end
            if not ctx.party then return true, "retry" end
        end
        if not recovery.isLobby(ctx.party) then return nil, "Existing party is not a safe idle lobby" end
        if directPartyMatches(ctx.party, ctx.config) then
            normalStatus("Leader: matching party found - continuing", true)
            return {ok = true, party = ctx.party}
        end
        normalStatus("Leader: leaving mismatched party...", true)
        -- Repeated inconsistent server replies should not create a rapid
        -- close/create loop. No extra wait on the first confirmed conflict.
        local due = (ctx.lastConflictLeaveAt or -math.huge) + 0.5
        if os.clock() < due then
            if not waitFor(ctx.epoch, 1.5, function() return ctx.abort or os.clock() >= due end) then
                return nil, "Canceled"
            end
            valid, why = recovery.check(ctx)
            if not valid then return nil, why end
            if not ctx.party then return true, "retry" end
            if not recovery.isLobby(ctx.party) then return nil, "Party changed during recovery" end
            if directPartyMatches(ctx.party, ctx.config) then return {ok = true, party = ctx.party} end
        end
        ctx.lastConflictLeaveAt = os.clock()
        local closed, closeWhy = directRequest(ctx, "leave", nil, nil)
        if not closed and ctx.party then return nil, closeWhy end
        if ctx.abort then return nil, ctx.abort end
        local deadline, lastListAt = os.clock() + 15, os.clock()
        while ctx.party and stillStarting(ctx.epoch) do
            valid, why = recovery.check(ctx)
            if not valid then return nil, why end
            if not recovery.isLobby(ctx.party) then return nil, "Party changed during recovery" end
            if os.clock() >= deadline then return nil, "Previous party closure not confirmed" end
            if os.clock() - lastListAt >= 0.5 then
                lastListAt = os.clock()
                local snapshot, failure = directRequest(ctx, "list", nil, nil)
                if not snapshot then return nil, failure end
            end
            task.wait(UI_POLL)
        end
        if not stillStarting(ctx.epoch) then return nil, "Canceled" end
        valid, why = recovery.check(ctx)
        if not valid then return nil, why end
        ctx.forceNewParty = true
        return true, "retry"
    end

    -- Explicit temporary rejections retry indefinitely at a fixed interval.
    -- Server-reported cooldowns, party identity and in-flight requests keep
    -- their normal checks; unknown failures are not silently treated as refusals.
    local function directLaunchRequest(ctx, action, a, b)
        local modeRetries = 0
        while stillStarting(ctx.epoch) do
            if action == "start" and ctx.config.role == "leader"
                and not multiRosterReady(ctx) then
                return nil, "Party roster changed before START; no incomplete raid started"
            end
            -- Scope mismatch inspection to a leader's CREATE. A successful
            -- mismatching CREATE is still rejected by directRequest.
            local inspect = action == "create" and ctx.config.role == "leader"
            ctx.reconcileCreate = inspect or nil
            local previousStart = normal.lastDirectStartAt
            if action == "start" then normal.lastDirectStartAt = os.clock() end
            local reply, reason, refusal, seconds = directRequest(ctx, action, a, b)
            if refusal == "existing-party" then
                local recovered, recoveryWhy = recovery.existingParty(ctx)
                ctx.reconcileCreate = nil
                if not recovered then return nil, recoveryWhy end
                if type(recovered) == "table" then return recovered end
                -- Reconcile again after every explicit refusal, rather
                -- than turning off the user's toggle.
            else
                ctx.reconcileCreate = nil
                if reply then return reply end
                if refusal ~= "mode-busy" and refusal ~= "start-cooldown" then return nil, reason end
                local delay
                if refusal == "start-cooldown" then
                    -- A rejected START did not start another raid. Do not
                    -- reset the full 8-second local gap; honor the server's
                    -- remaining cooldown plus a small timing margin.
                    normal.lastDirectStartAt = previousStart
                    delay = math.max(0.25, seconds + 0.10,
                        (previousStart or -math.huge) + DIRECT_START_GAP - os.clock())
                    normalStatus(string.format("Raid cooldown: retrying in %.1fs", delay), true)
                else
                    modeRetries = modeRetries + 1
                    delay = DIRECT_MODE_RETRY_DELAY
                    if action == "start" then
                        -- The explicit rejection did not start a raid. Keep
                        -- the last real/acknowledged start's gap, not a new
                        -- eight-second timer for each refused start.
                        normal.lastDirectStartAt = previousStart
                        delay = math.max(delay, (previousStart or -math.huge) + DIRECT_START_GAP - os.clock())
                    end
                    local roleLabel = ctx.config.role == "leader" and "Leader" or "Direct"
                    normalStatus(string.format("%s: %s rejected - retry #%d in %.1fs",roleLabel,action,modeRetries,delay),true)
                end
                local earliest = os.clock() + delay
                local ready = waitFor(ctx.epoch, delay + 1, function()
                    return ctx.abort or (ctx.phase == "starting" and (ctx.fightSeen or ctx.result))
                        or os.clock() >= earliest
                end)
                if not ready or not stillStarting(ctx.epoch) then return nil, "Canceled" end
                local valid, why = recovery.waitRetryReady(ctx)
                if not valid then return nil, why end

                local snapshot, snapshotWhy = directRequest(ctx, "list", nil, nil)
                if not snapshot then return nil, snapshotWhy end
                valid, why = recovery.waitRetryReady(ctx)
                if not valid then return nil, why end
                if ctx.party and (not directPartyMatches(ctx.party, ctx.config) or ctx.party.state ~= "lobby") then
                    return nil, "Party changed during recovery; no retry sent"
                end
                if action == "create" and ctx.party then
                    return {ok = true, party = ctx.party}
                elseif action == "start" and not ctx.party and not (ctx.config.role == "leader" and multiVisibleRoster(ctx.config, true)) then
                    return nil, "Raid lobby disappeared during recovery; stopped"
                end
            end
        end
        return nil, "Canceled"
    end

    local function directCycle(ctx)
        local epoch, config = ctx.epoch, ctx.config
        local ok, reason = directGuard(ctx, true)
        if not ok then return false, reason end
        if inFight() or findVisible("RaidResult") then
            local resumed,resumeWhy=recovery.resumeExistingRaid(epoch,config)
            if not resumed then return false,resumeWhy end
        end
        normalStatus("Direct: checking current party...")
        local listed, why = directRequest(ctx, "list", nil, nil)
        if not listed then return false, why end
        local ready,readyWhy=recovery.awaitStartupLobby(ctx)
        if not ready then return false,readyWhy end
        config.resumePendingLobby=nil
        while stillStarting(epoch) do
            ok, reason = directGuard(ctx, true)
            if not ok then return false, reason end
            ctx.phase = "idle"
            -- Respect the game's shared start gap instead of racing its request cooldown.
            local nextStart = (normal.lastDirectStartAt or -math.huge) + DIRECT_START_GAP
            if os.clock() < nextStart then
                normalStatus("Direct: waiting for raid start cooldown...")
                if not waitFor(epoch, DIRECT_START_GAP + 1, function()
                    return ctx.abort or os.clock() >= nextStart
                end) then return false, "Canceled" end
                ok, reason = directGuard(ctx, true)
                if not ok then return false, reason end
            end
            if not ctx.party then
                normalStatus("Direct: creating " .. config.name .. " / " .. difficulties[config.diff] .. "...")
                local created, failure = directLaunchRequest(ctx, "create", config.diff, config.key)
                if not created then return false, failure end
                if not ctx.party and not waitFor(epoch, 5, function() return ctx.party or ctx.abort end) then
                    return false, "Create acknowledged without a confirmed party; stopped"
                end
            end
            ok, reason = directGuard(ctx, true)
            if not ok then return false, reason end
            if not directPartyMatches(ctx.party, config) or ctx.party.state ~= "lobby" then
                return false, "Current party does not match your selected solo raid lobby"
            end
            ctx.phase, ctx.result, ctx.fightSeen = "starting", nil, false
            normalStatus("Direct: starting " .. config.name .. "...")
            local started, failure = directLaunchRequest(ctx, "start", nil, nil)
            if not started then return false, failure end
            if ctx.party and ctx.party.state == "fight" and directPartyMatches(ctx.party, config) then
                ctx.fightSeen = true
            end
            if not waitFor(epoch, DIRECT_REPLY_TIMEOUT, function()
                return ctx.result or ctx.abort or ctx.fightSeen
            end) then return false, "Start acknowledged but no fight confirmed; stopped" end
            if ctx.abort then return false, ctx.abort end
            ctx.phase = "fight"
            normal.active = true
            refreshNormalControls()
            normalStatus("Direct: " .. config.name .. " / " .. difficulties[config.diff] .. " - waiting for result", true)
            -- Only cheap event state is checked while fighting; never scan menus.
            if not waitFor(epoch, DIRECT_FIGHT_TIMEOUT, function() return ctx.result or ctx.abort end) then
                return false, stillStarting(epoch) and "No raid result received; stopped without sending BACK" or "Canceled"
            end
            if ctx.abort then return false, ctx.abort end
            ok, reason = directGuard(ctx, false)
            if not ok then return false, reason end
            if ctx.party and not directPartyMatches(ctx.party, config) then
                return false, "Party changed; BACK not sent"
            end
            ctx.phase = "returning"
            normalStatus("Direct: raid finished, returning...", true)
            local returned, backWhy = directRequest(ctx, "back", nil, nil)
            if not returned then return false, backWhy end
            -- Native BACK normally hides its own panel first; the direct path
            -- waits for the game's server-driven HUD exit instead.
            local earliest = os.clock() + 0.10
            if not waitFor(epoch, 15, function()
                return ctx.abort or (os.clock() >= earliest and guiRoot() and not inFight() and not findVisible("RaidResult"))
            end) then return false, "BACK acknowledged but game HUD did not exit; stopped" end
            if ctx.abort then return false, ctx.abort end
            normal.completed = normal.completed + 1
            ctx.result = nil
            if ctx.party and ctx.party.state ~= "lobby" then
                local snapshot, snapshotWhy = directRequest(ctx, "list", nil, nil)
                if not snapshot then return false, snapshotWhy end
            end
            normalStatus("Direct: completed " .. normal.completed .. " raids - repeating", true)
        end
        return false, "Canceled"
    end

    -- Normal multiplayer parties (2-4 accounts). Exact same start/BACK
    -- cadence as Solo, with native party membership and vote readiness.
    local MULTI_LIST_GAP = 1
    local MULTI_RESTART_LIST_GAP = 0.25
    local MULTI_RESTART_WINDOW = 3
    local MEMBER_FAST_SCAN_GAP = 0.20
    local MEMBER_FAST_SCAN_WINDOW = 6
    local MEMBER_IDLE_SCAN_GAP = 0.50

    local function memberScanGap(ctx)
        return os.clock() < (ctx.memberFastUntil or 0)
            and MEMBER_FAST_SCAN_GAP or MEMBER_IDLE_SCAN_GAP
    end

    local function multiScanGap(ctx)
        return os.clock() < (ctx.fastUntil or 0) and MULTI_RESTART_LIST_GAP or MULTI_LIST_GAP
    end
    local MULTI_VOTE_WINDOW = 45 -- shared Raid.VoteTime is 20 seconds
    local MULTI_RETURN_TIMEOUT = 30

    local function multiSnapshot(ctx)
        local ok, why = directGuard(ctx, true)
        if not ok then return nil, why end
        return directRequest(ctx, "list", nil, nil)
    end

    local function multiPause(ctx, delay)
        local due = os.clock() + delay
        local ready = waitFor(ctx.epoch, delay + 1, function()
            return ctx.abort or os.clock() >= due
        end)
        if not ready or not stillStarting(ctx.epoch) then return false, "Canceled" end
        if ctx.abort then return false, ctx.abort end
        return true
    end

    local function multiSyncMemberConfig(ctx, party)
        if ctx.config.role ~= "member" then return true end
        if not directPartyMatches(party, ctx.config) then return false end
        local boss = normalBossByKey[party.boss]
        if not boss then return false end
        ctx.config.key, ctx.config.name, ctx.config.diff = party.boss, boss.name, tonumber(party.diff)
        return true
    end

    local function multiFindLeaderParty(reply, config)
        -- Public party-list row is different from one's own party:
        -- leaderId, id, boss, diff and n, as in RaidUI.OpenPartyRow.
        if type(reply.parties) ~= "table" then return nil end
        for _, row in pairs(reply.parties) do
            if type(row) == "table" and tonumber(row.leaderId) == config.leaderId
                and normalBossByKey[row.boss] and (tonumber(row.diff) or 0) >= 1
                and (tonumber(row.diff) or 4) <= 3
                and (type(row.id) == "string" or type(row.id) == "number")
                and (row.state == nil or row.state == "lobby")
                and (tonumber(row.n) or 4) < 4 then
                return row
            end
        end
        return nil
    end

    local function multiJoin(ctx)
        local config = ctx.config
        local refusals = 0
        local nextJoinAt = 0
        ctx.memberFastUntil = os.clock() + MEMBER_FAST_SCAN_WINDOW
        while stillStarting(ctx.epoch) do
            local safe, why = directGuard(ctx, true)
            if not safe then return false, why end
            if ctx.party then
                if not multiSyncMemberConfig(ctx, ctx.party) then return false, "Joined party does not match configured leader" end
                return true
            end
            config.key, config.name, config.diff = nil, nil, nil
            normalStatus("Member: waiting for " .. config.leaderName .. "'s party...")
            local scanAt = os.clock()
            local listed, listWhy = multiSnapshot(ctx)
            if not listed then return false, listWhy end
            if ctx.party then
                if not multiSyncMemberConfig(ctx, ctx.party) then return false, "Current party does not match leader" end
                return true
            end
            local row = multiFindLeaderParty(listed, config)
            if row and config.blockedJoinId == tostring(row.id) then
                normalStatus("Member: " .. tostring(config.blockedJoinWhy or "join not confirmed") .. "; waiting for new party")
                row = nil
            elseif row and config.blockedJoinId then
                config.blockedJoinId, config.blockedJoinWhy = nil, nil
            end
            if row and os.clock() >= nextJoinAt then
                local root, gui = guiRoot()
                if not root or inFight() or findVisible("RaidResult") then
                    return false, "Another battle or result is active; no join sent"
                end
                for _, name in ipairs({"LeaveStory", "GiveUpRush"}) do
                    local control = root:FindFirstChild(name, true)
                    if control and visibleInGui(control, gui) then
                        return false, "Story/Boss Rush is active; finish it before joining"
                    end
                end
                config.key, config.name, config.diff = row.boss, normalBossByKey[row.boss].name, tonumber(row.diff)
                ctx.phase, ctx.result, ctx.fightSeen = "starting", nil, false
                normalStatus("Member: joining " .. config.leaderName .. " / " .. config.name .. "...")
                local joined, joinWhy, refusal = directRequest(ctx, "join", row.id, nil)
                if joined then
                    if not ctx.party and not waitFor(ctx.epoch, 5, function() return ctx.party or ctx.abort end) then
                        config.blockedJoinId, config.blockedJoinWhy = tostring(row.id), "join unconfirmed"
                        return false, "Join acknowledged without a confirmed party"
                    end
                    if ctx.abort then return false, ctx.abort end
                    if not ctx.party or not multiSyncMemberConfig(ctx, ctx.party)
                        or (ctx.party.id ~= nil and tostring(ctx.party.id) ~= tostring(row.id)) then
                        return false, "Joined party ID or leader changed; stopped"
                    end
                    config.blockedJoinId, config.blockedJoinWhy = nil, nil
                    return true
                end
                if refusal ~= "mode-busy" and refusal ~= "party-race" then
                    config.blockedJoinId, config.blockedJoinWhy = tostring(row.id), joinWhy
                    return false, joinWhy
                end
                refusals = refusals + 1
                -- Only failed join attempts use the fixed one-second gap.
                -- Successful join/discovery and normal repeat stay fast.
                local gap = DIRECT_MODE_RETRY_DELAY
                nextJoinAt = os.clock() + gap
                normalStatus(string.format("Member: join rejected - retry #%d in %.1fs",refusals,gap), true)
                if ctx.fightSeen or ctx.result then
                    return false, "Raid started during join recovery; no duplicate join sent"
                end
                local available, availableWhy = recovery.waitRetryReady(ctx)
                if not available then return false,availableWhy end
                -- Reconcile with a fresh list; don't issue a second join
                -- before the previous response or the minimum retry gap.
                -- If membership was confirmed meanwhile, the next loop
                -- uses it directly instead of sending a duplicate request.
                if not ctx.party then
                    local remaining = nextJoinAt-os.clock()
                    if remaining>0 then
                        local paused, pauseWhy = multiPause(ctx, remaining)
                        if not paused then return false, pauseWhy end
                    end
                end
            else
                local due = scanAt + memberScanGap(ctx)
                if row then due = math.max(due, nextJoinAt) end
                local paused, pauseWhy = multiPause(ctx, math.max(UI_POLL, due - os.clock()))
                if not paused then return false, pauseWhy end
            end
        end
        return false, "Canceled"
    end

    local function multiWaitRoster(ctx)
        local config = ctx.config
        local lastListAt = ctx.party and os.clock() or -math.huge
        while stillStarting(ctx.epoch) do
            local valid, why = directGuard(ctx, true)
            if not valid then return false, why end
            if not ctx.party and not multiVisibleRoster(config, false) then return true, "recreate" end
            if ctx.party and (not directPartyMatches(ctx.party, config) or ctx.party.state ~= "lobby") then
                return false, "Leader: party is not a matching lobby"
            end
            if multiRosterReady(ctx) then
                local due = (normal.lastDirectStartAt or -math.huge) + DIRECT_START_GAP
                if os.clock() >= due then return true end
                normalStatus("Leader: waiting for raid start cooldown...")
            else
                normalStatus("Leader: waiting for players (" .. tostring(ctx.party and #ctx.party.members or "?")
                    .. "/" .. tostring(config.expectedCount) .. ")")
            end
            -- Events make a complete roster immediately usable. Only use
            -- the faster snapshot fallback during the brief restart window.
            if os.clock() - lastListAt >= multiScanGap(ctx) then
                lastListAt = os.clock()
                local listed, listWhy = multiSnapshot(ctx)
                if not listed then return false, listWhy end
            end
            task.wait(UI_POLL)
        end
        return false, "Canceled"
    end

    local function multiWaitFight(ctx)
        local config = ctx.config
        local launchedAt = os.clock()
        local lastListAt = os.clock()
        local voted = false
        local voteAt
        while stillStarting(ctx.epoch) do
            if ctx.abort then return false, ctx.abort end
            if ctx.fightSeen or ctx.result then return true end
            local valid, why = directGuard(ctx, true)
            if not valid then return false, why end
            local party = ctx.party
            if not party then
                if config.role == "member" then return true, "rejoin" end
                return false, "Leader: party closed before raid started"
            end
            if not directPartyMatches(party, config) then return false, "Party changed before fight" end
            if party.state == "fight" then ctx.fightSeen = true; return true end
            if party.state == "vote" then
                voteAt = voteAt or os.clock()
                normalStatus("Party: native pet vote...", true)
                -- If available, vote for the leader's pet; no vote for an
                -- unknown candidate, and never repeat an already cast vote.
                if not voted then
                    local already = type(party.votes) == "table" and party.votes[tostring(player.UserId)]
                    if tonumber(already) == config.leaderId then
                        voted = true
                    elseif type(party.cands) == "table" then
                        for _, candidate in ipairs(party.cands) do
                            if type(candidate) == "table" and tonumber(candidate.owner) == config.leaderId then
                                voted = true
                                local vote, voteWhy = directRequest(ctx, "vote", candidate.owner, nil)
                                if not vote and not ctx.fightSeen and not ctx.result then return false, voteWhy end
                                break
                            end
                        end
                    end
                end
            elseif party.state == "lobby" then
                normalStatus(config.role == "member" and ("Member: waiting for " .. config.leaderName .. " to start...")
                    or "Leader: waiting for fight confirmation...")
            else
                return false, "Unrecognized party state: " .. tostring(party.state)
            end
            if voteAt and os.clock() - voteAt >= MULTI_VOTE_WINDOW then return false, "Pet vote did not finish" end
            if config.role == "leader" and os.clock() - launchedAt >= MULTI_VOTE_WINDOW then
                return false, "Start acknowledged but no fight confirmed"
            end
            if os.clock() - lastListAt >= MULTI_LIST_GAP then
                lastListAt = os.clock()
                local listed, listWhy = multiSnapshot(ctx)
                if not listed then return false, listWhy end
            end
            task.wait(UI_POLL)
        end
        return false, "Canceled"
    end

    recovery.MULTI_BACK_RETRY_GAP = 0.30
    recovery.MULTI_BACK_UI_GRACE = 0.30
    recovery.MULTI_BACK_HUD_TIMEOUT = 15

    function recovery.normalResultIdentity(frame)
        if not frame then return nil end
        local _, gui = guiRoot()
        if not gui then return nil end
        for _, label in ipairs(frame:GetDescendants()) do
            if label:IsA("TextLabel") and label.ZIndex == 63 and visibleInGui(label,gui) then
                local value = string.upper(label.Text):gsub("%s+"," "):match("^%s*(.-)%s*$")
                if value:find("KRAMPUS - ",1,true)==1 then return "krampus",0 end
                for _, boss in ipairs(bosses) do
                    for diff, name in ipairs(difficulties) do
                        if value == string.upper(boss.name) .. " - " .. name then return boss.key,diff end
                    end
                end
            end
        end
        return nil, nil
    end

    function recovery.nativeResultHeader(frame)
        local _,gui = guiRoot()
        if not frame or not gui then return false end
        for _,label in ipairs(frame:GetDescendants()) do
            if label:IsA("TextLabel") and visibleInGui(label,gui) then
                local value = string.upper(label.Text):match("^%s*(.-)%s*$")
                if value == "RAID CLEARED!" or value == "THE RAID FAILED..." then return true end
            end
        end
        return false
    end

    function recovery.visibleMultiProof(config, epoch)
        if not stillStarting(epoch) or not config or not config.role then return nil end
        local proof = normal.multiReturn
        local frame = findVisible("RaidResult")
        if proof and proof.epoch == epoch and proof.leaderId == config.leaderId and not proof.counted
            and not proof.blocked then return proof end
        if not frame then return nil end
        local key,diff = recovery.normalResultIdentity(frame)
        local back = key and key ~= "krampus" and findButton("RaidBack","BACK",frame)
        if not back or not normalBossByKey[key] or not difficulties[diff]
            or findButton("RaidBack","LEAVE",frame) or findButton("RaidAutoStop","STOP AUTO",frame)
            or frame:FindFirstChild("RaidReplay",true) or frame:FindFirstChild("WinterAuto",true) then return nil end
        local fight = normal.multiFight
        if fight and fight.epoch == epoch and fight.leaderId == config.leaderId and not fight.finished then
            if key ~= fight.key or diff ~= fight.diff then return nil end
            return recovery.multiResultProof({role=config.role,key=fight.key,diff=fight.diff,leaderId=fight.leaderId},
                {boss=key,diff=diff,result="visible"},true)
        end
        -- A detached member can lose its event/party proof entirely (e.g.
        -- an interrupted party request). The actual game's normal-result
        -- header, boss/difficulty and BACK button are sufficient for the
        -- local return that the enabled member repeat requested. Do not
        -- reconstruct or send a Raid/back RPC from this UI-only evidence.
        -- If a live context still exists, require its exact boss/difficulty.
        local ctx = directCtx
        if config.role ~= "member" or not recovery.nativeResultHeader(frame)
            or (ctx and (ctx.abort or ctx.config.key ~= key or ctx.config.diff ~= diff)) then return nil end
        if proof and proof.epoch == epoch then
            if not proof.counted and (proof.key ~= key or proof.diff ~= diff) then return nil end
            if proof.blocked and proof.key == key and proof.diff == diff then
                -- A blocked controller is not permission to invoke a remote.
                -- Its verified native BACK button can still return locally.
                if proof.nativeAttempted or proof.directState then return nil end
            elseif (proof.counted or proof.resultHidden or proof.nativeHidden) and proof.panelButton == back then
                return nil
            end
        end
        proof = {epoch=epoch,key=key,name=normalBossByKey[key].name,diff=diff,leaderId=config.leaderId,
            role=config.role,finished=true,event=false,nativeOnly=true,receivedAt=os.clock(),panelButton=back}
        normal.multiFight,normal.multiReturn = proof,proof
        return proof
    end

    function recovery.countMultiReturn(proof)
        if not proof.counted then
            proof.counted = true
            normal.completed = normal.completed + 1
        end
    end

    -- Prefer the *game's own* BACK button: its native handler hides the panel
    -- before calling Raid/back. Calling the remote directly can leave a
    -- stale results panel. Never issue another request while a tracked
    -- click/RPC is unresolved; retry only a still-visible matching panel or
    -- an explicitly refused direct request.
    function recovery.smartMultiBack(epoch, config, proof, ctx)
        if not proof or proof.epoch ~= epoch or proof.leaderId ~= config.leaderId or proof.blocked then
            return false,"Unverified raid result; waiting for manual BACK"
        end
        local startAt = os.clock()
        local nextTry = proof.nextTry or startAt
        local lastAttempt = proof.lastAttempt or startAt
        local noFrameSince
        while stillStarting(epoch) do
            if proof.blocked or (ctx and ctx.abort) then return false,ctx and ctx.abort or "Raid result changed" end
            if ctx and ctx.nextFight then
                -- An actual new fight is stronger evidence than an old HUD.
                if not normal.directTicket or normal.directTicket.done then return true end
            elseif normal.multiReturn and normal.multiReturn ~= proof then
                return false,"Different raid result detected; no duplicate BACK sent"
            else
                local now = os.clock()
                local frame = findVisible("RaidResult")
                local pending = normal.directTicket and not normal.directTicket.done
                if frame then proof.sawFrame=true;noFrameSince=nil else noFrameSince=noFrameSince or now; if proof.sawFrame and proof.lastAttempt then proof.resultHidden=true end end
                if not frame and proof.nativeAttempted then proof.nativeHidden = true end
                if not frame and not inFight() and guiRoot() and not pending
                    and (proof.lastAttempt or now-startAt >= recovery.MULTI_BACK_UI_GRACE) then return true end

                if pending then
                    normalStatus("Party: BACK request pending...",true)
                elseif proof.directState == "acked" or proof.directState == "uncertain" or proof.nativeHidden or proof.resultHidden then
                    normalStatus("Party: BACK sent - waiting for game to return...",true)
                    -- ACK/unknown replies cannot be retried safely. A native
                    -- BACK that really hid the result must not be fired twice.
                    if now-lastAttempt >= recovery.MULTI_BACK_HUD_TIMEOUT then
                        return false,"BACK sent; waiting for return confirmation"
                    end
                elseif now >= nextTry then
                    local key,diff = recovery.normalResultIdentity(frame)
                    if key and (key ~= proof.key or diff ~= proof.diff) then
                        proof.blocked = true;return false,"Different raid result; BACK not sent"
                    end
                    if frame and (findButton("RaidBack","LEAVE",frame) or findButton("RaidAutoStop","STOP AUTO",frame)
                        or frame:FindFirstChild("RaidReplay",true) or frame:FindFirstChild("WinterAuto",true)) then
                        proof.blocked = true;return false,"Native Auto Raid result; BACK not sent"
                    end
                    local back = frame and key == proof.key and diff == proof.diff and findButton("RaidBack","BACK",frame)
                    if back and (type(firesignal) == "function" or type(getconnections) == "function") then
                        if ctx then
                            local ok,why = directGuard(ctx,false)
                            if not ok then return false,why end
                        end
                        normalStatus(normal.resuming and "Resuming: clicking existing raid BACK..." or proof.nativeOnly and "Member: visible result - clicking BACK..." or "Party: clicking BACK / retrying...",true)
                        local alternate = proof.nativeAttempted or type(firesignal) ~= "function"
                        local sent,ticket = clickNative(back,epoch,false,alternate)
                        if sent then
                            normal.directTicket = ticket
                            proof.nativeAttempted,proof.lastAttempt = true,now
                            proof.panelButton = back
                            lastAttempt = now
                        end
                        nextTry = now + recovery.MULTI_BACK_RETRY_GAP;proof.nextTry = nextTry
                    elseif ctx and proof.event and not proof.nativeOnly and not proof.nativeAttempted
                        and (now-startAt >= recovery.MULTI_BACK_UI_GRACE or proof.directState == "refused") then
                        -- Confirmed raidend permits direct fallback when there
                        -- is no usable native result button. Do not fall back
                        -- on a different or native-auto result.
                        local ok,why = directGuard(ctx,false)
                        if not ok then return false,why end
                        proof.lastAttempt,lastAttempt = now,now
                        normalStatus("Party: sending BACK...",true)
                        local reply,reason,refusal = directRequest(ctx,"back",nil,nil)
                        if reply then proof.directState = "acked"
                        elseif refusal == "back-refused" then
                            proof.directState = "refused"
                            normalStatus("Party: BACK rejected - retrying...",true)
                        else
                            proof.directState = "uncertain"
                            normalStatus(reason or "BACK response unconfirmed",false)
                        end
                        -- A completed reply (including an explicit refusal)
                        -- is the earliest point at which another attempt is legal.
                        nextTry = os.clock()+recovery.MULTI_BACK_RETRY_GAP;proof.nextTry = nextTry
                    else
                        normalStatus("Party: waiting for matching BACK button...",true)
                        if not frame and noFrameSince and now-noFrameSince >= recovery.MULTI_BACK_HUD_TIMEOUT then
                            return false,"Result UI unavailable; waiting for game"
                        end
                        nextTry=now+recovery.MULTI_BACK_RETRY_GAP;proof.nextTry=nextTry
                    end
                end
            end
            task.wait(UI_POLL)
        end
        return false,"Canceled"
    end

    -- Re-execution loses the previous script's local fight proof. Keep
    -- the user's ON setting while finishing that existing raid naturally.
    -- This path uses only the exact normal result GUI, never a guessed
    -- direct BACK request, and never changes the native Auto Raid setting.
    function recovery.resumeExistingRaid(epoch, config)
        if not stillStarting(epoch) then return false,"Canceled" end
        if not inFight() and not findVisible("RaidResult") then return true end
        normal.resuming,normal.active = true,true
        normal.multiFight,normal.multiReturn = nil,nil
        normal.foreignResult,normal.lastResult = false,nil
        refreshNormalControls()
        local proof
        local idleSince
        local sawNormal = false
        while stillStarting(epoch) do
            local frame = findVisible("RaidResult")
            local pending = normal.directTicket and not normal.directTicket.done
            if frame then
                idleSince=nil
                local key,diff = recovery.normalResultIdentity(frame)
                local back = key and normalBossByKey[key] and type(diff)=="number" and difficulties[diff]
                    and recovery.nativeResultHeader(frame) and findButton("RaidBack","BACK",frame)
                local nativeAuto = findButton("RaidBack","LEAVE",frame) or findButton("RaidAutoStop","STOP AUTO",frame)
                    or frame:FindFirstChild("RaidReplay",true) or frame:FindFirstChild("WinterAuto",true)
                if back and not nativeAuto then
                    sawNormal = true
                    if not proof then
                        proof={epoch=epoch,key=key,name=normalBossByKey[key].name,diff=diff,leaderId=config.leaderId,
                            role=config.role,finished=true,event=false,nativeOnly=true,receivedAt=os.clock(),panelButton=back}
                        normal.multiReturn=proof
                    end
                    if not proof.blocked and not pending then
                        local returned,why = recovery.smartMultiBack(epoch,config,proof,nil)
                        if returned then
                            recovery.countMultiReturn(proof)
                            break
                        end
                        normalStatus("Resuming: "..tostring(why),true)
                    end
                else
                    -- Pixelmas, native Auto Raid or an unrecognized panel
                    -- remains under game/user control. Do not press LEAVE.
                    normalStatus("Resuming: waiting for a normal raid BACK...",true)
                end
            elseif guiRoot() and not inFight() and not pending then
                idleSince=idleSince or os.clock()
                -- Avoid starting during the tiny HUD-to-result transition.
                if os.clock()-idleSince >= 0.35 then
                    if proof and proof.lastAttempt and not proof.counted then recovery.countMultiReturn(proof) end
                    break
                end
            else
                idleSince=nil
                normalStatus("Resuming: current raid in progress - waiting for result",true)
            end
            task.wait(0.10)
        end
        normal.resuming,normal.active=false,false
        normal.foreignResult,normal.lastResult=false,nil
        if not stillStarting(epoch) then return false,"Canceled" end
        -- After BACK, the local HUD can be idle while other players are
        -- still returning. The next controller reconciles that old party.
        if normal.mode ~= "gui" then config.resumePendingLobby=true end
        refreshNormalControls()
        normalStatus(sawNormal and "Current raid returned - resuming Auto Repeat" or "Current raid ended - resuming Auto Repeat",true)
        return true
    end

    function recovery.awaitStartupLobby(ctx)
        local config,epoch=ctx.config,ctx.epoch
        if not config.resumePendingLobby and (not ctx.party or ctx.party.state=="lobby")
            and not inFight() and not findVisible("RaidResult") then return true end
        if ctx.party and (ctx.party.state=="fight" or ctx.party.state=="vote") then config.resumePendingLobby=true end
        local nextList=0
        while stillStarting(epoch) do
            if ctx.abort then return false,ctx.abort end
            if inFight() or findVisible("RaidResult") then
                local returned,why=recovery.resumeExistingRaid(epoch,config)
                if not returned then return false,why end
            elseif not ctx.party or ctx.party.state=="lobby" then
                return true
            end
            if ctx.party and not directPartyMatches(ctx.party,config) then return false,"Current party does not match configured raid" end
            if ctx.party and ctx.party.state~="fight" and ctx.party.state~="vote" and ctx.party.state~="lobby" then
                return false,"Unrecognized current party state"
            end
            normalStatus("Resuming: waiting for previous party to return...",true)
            if os.clock()>=nextList then
                local listed,why=directRequest(ctx,"list",nil,nil)
                if not listed then return false,why end
                nextList=os.clock()+0.50
            end
            task.wait(0.10)
        end
        return false,"Canceled"
    end

    local function multiFinishRound(ctx)
        local config, epoch = ctx.config, ctx.epoch
        ctx.phase, ctx.returnLobbySeen, ctx.returnBattleExited, ctx.nextFight, ctx.nextResult = "returning", false, false, false, nil
        normalStatus("Party: raid finished, returning...", true)
        local proof = ctx.returnProof or recovery.visibleMultiProof(config,epoch)
        if not proof and ctx.result then proof = recovery.multiResultProof(config,ctx.result,false) end
        local returned, why = recovery.smartMultiBack(epoch,config,proof,ctx)
        if not returned then return false,why end
        if not ctx.party or ctx.party.state == "lobby" then ctx.returnLobbySeen = true end
        if ctx.abort then return false,ctx.abort end
        recovery.countMultiReturn(proof)
        ctx.returnProof = nil
        ctx.result = nil
        -- Server owns party state. If BACK keeps the party in fight until
        -- the other members return, INSPECT it until lobby or closure.
        local deadline = os.clock() + MULTI_RETURN_TIMEOUT
        ctx.fastUntil = os.clock() + MULTI_RESTART_WINDOW
        local lastListAt = os.clock()
        while stillStarting(epoch) do
            if ctx.abort then return false, ctx.abort end
            if ctx.nextFight then return true end
            if not ctx.party or ctx.party.state == "lobby" then ctx.returnLobbySeen = true; return true end
            if ctx.party.state == "vote" and config.role == "member" and (ctx.returnLobbySeen or ctx.returnBattleExited) then
                ctx.returnLobbySeen = true; return true
            end
            if os.clock() >= deadline then return false, "Party did not return to lobby" end
            normalStatus("Party: waiting for other players to return...", true)
            if os.clock() - lastListAt >= multiScanGap(ctx) then
                lastListAt = os.clock()
                local listed, listWhy = multiSnapshot(ctx)
                if not listed then return false, listWhy end
            end
            task.wait(UI_POLL)
        end
        return false, "Canceled"
    end

    -- New-party repeat: once BACK has returned the players, the leader
    -- closes the old lobby using the same "leave" request as CLOSE PARTY.
    -- Members wait for closure rather than attempting to rejoin the old lobby.
    local function multiResetParty(ctx)
        local config, epoch = ctx.config, ctx.epoch
        if ctx.nextFight then return false, "A raid started before the old party was closed" end
        if not ctx.party then
            if config.role == "leader" then ctx.forceNewParty = true end
            ctx.fastUntil = os.clock() + MULTI_RESTART_WINDOW
            return true
        end
        if not directPartyMatches(ctx.party, config) or ctx.party.state ~= "lobby" then
            return false, "Old party is not a matching lobby"
        end
        ctx.phase = "resetting"
        normal.active = false
        refreshNormalControls()
        if config.role == "leader" then
            normalStatus("Leader: closing completed party...", true)
            local allowed, guardWhy = directGuard(ctx, true)
            if not allowed then return false, guardWhy end
            -- Send exactly one closure request. An uncertain response must
            -- not cause a second close or create against a live party.
            local closed, closeWhy = directRequest(ctx, "leave", nil, nil)
            if not closed and ctx.party then return false, closeWhy end
            if ctx.abort then return false, ctx.abort end
            local deadline, lastListAt = os.clock() + 15, os.clock()
            while ctx.party and stillStarting(epoch) do
                if ctx.abort then return false, ctx.abort end
                if ctx.party.state ~= "lobby" then return false, "Party changed during closure" end
                if os.clock() >= deadline then return false, "Close Party was not confirmed; no new party created" end
                if os.clock() - lastListAt >= multiScanGap(ctx) then
                    lastListAt = os.clock()
                    local listed, listWhy = multiSnapshot(ctx)
                    if not listed then return false, listWhy end
                end
                task.wait(UI_POLL)
            end
            if not stillStarting(epoch) then return false, "Canceled" end
            -- A stale visible lobby may briefly remain after acknowledged
            -- closure. The next iteration must create a genuinely new party.
            ctx.forceNewParty = true
            normalStatus("Leader: old party closed - creating new party", true)
        else
            normalStatus("Member: waiting for leader to create a new party...")
            ctx.memberFastUntil = os.clock() + MEMBER_FAST_SCAN_WINDOW
            local lastListAt = os.clock()
            while ctx.party and stillStarting(epoch) do
                if ctx.abort then return false, ctx.abort end
                if ctx.party.state ~= "lobby" then return false, "Old party changed; waiting to recover" end
                if os.clock() - lastListAt >= memberScanGap(ctx) then
                    lastListAt = os.clock()
                    local listed, listWhy = multiSnapshot(ctx)
                    if not listed then return false, listWhy end
                end
                task.wait(UI_POLL)
            end
            if not stillStarting(epoch) then return false, "Canceled" end
            -- Do not keep the previous boss/difficulty after the host
            -- closes: Member automatically follows the next valid lobby.
            config.key, config.name, config.diff = nil, nil, nil
            -- No intentional delay after verified closure: the member
            -- immediately starts discovering the leader's next lobby.
        end
        -- New party discovery gets a fresh short window after closure.
        ctx.fastUntil = os.clock() + MULTI_RESTART_WINDOW
        return true
    end

    local function multiCycle(ctx)
        local config, epoch = ctx.config, ctx.epoch
        local valid, why = directGuard(ctx, true)
        if not valid then return false, why end
        if inFight() or findVisible("RaidResult") then
            local resumed,resumeWhy=recovery.resumeExistingRaid(epoch,config)
            if not resumed then return false,resumeWhy end
        end
        ctx.reconcileCreate = config.role == "leader" or nil
        local listed, listWhy = multiSnapshot(ctx)
        if not listed then ctx.reconcileCreate = nil; return false, listWhy end
        if config.role == "leader" and ctx.party and not directPartyMatches(ctx.party, config) then
            local recovered, recoveryWhy = recovery.existingParty(ctx)
            ctx.reconcileCreate = nil
            if not recovered then return false, recoveryWhy end
        end
        ctx.reconcileCreate = nil
        local ready,readyWhy=recovery.awaitStartupLobby(ctx)
        if not ready then return false,readyWhy end
        if ctx.party and config.role == "member" and not multiSyncMemberConfig(ctx, ctx.party) then
            return false, "Current party does not match your leader"
        end
        if config.resumePendingLobby then
            -- Both roles follow the original close/recreate cycle, but only
            -- after the old lobby is confirmed idle. No duplicate START.
            local reset,resetWhy=multiResetParty(ctx)
            if not reset then return false,resetWhy end
            config.resumePendingLobby=nil
        end
        while stillStarting(epoch) do
            valid, why = directGuard(ctx, true)
            if not valid then return false, why end
            if ctx.nextFight then
                ctx.phase, ctx.fightSeen, ctx.result = "fight", true, ctx.nextResult
                ctx.returnProof = ctx.nextProof
                ctx.nextFight, ctx.nextResult, ctx.nextProof = false, nil, nil
            else
                ctx.phase, ctx.fightSeen, ctx.result = config.role == "member" and "starting" or "idle", false, nil
                ctx.returnProof = nil
                if config.role == "leader" then
                    -- A matching existing lobby can be used on initial
                    -- activation only. Every completed raid closes the old
                    -- lobby and requests a fresh party on the next round.
                    if not ctx.party and (ctx.forceNewParty or not multiVisibleRoster(config, false)) then
                        normalStatus("Leader: creating " .. config.name .. " / " .. difficulties[config.diff] .. "...")
                        local made, makeWhy = directLaunchRequest(ctx, "create", config.diff, config.key)
                        if not made then return false, makeWhy end
                        if not ctx.party and not waitFor(epoch, 5, function() return ctx.party or ctx.abort end) then
                            return false, "Create acknowledged without a party"
                        end
                        ctx.forceNewParty = nil
                    end
                    local ready, rosterWhy = multiWaitRoster(ctx)
                    if not ready then return false, rosterWhy end
                    if rosterWhy == "recreate" then
                        -- A party closed while waiting. A tiny pause avoids
                        -- a tight loop; no delay on successful normal rounds.
                        local paused, pauseWhy = multiPause(ctx, MULTI_LIST_GAP)
                        if not paused then return false, pauseWhy end
                    else
                        ctx.phase = "starting"
                        normalStatus("Leader: " .. config.expectedCount .. "/" .. config.expectedCount .. " ready - starting " .. config.name .. "...")
                        local started, startWhy = directLaunchRequest(ctx, "start", nil, nil)
                        if not started then return false, startWhy end
                    end
                else
                    local joined, joinWhy = multiJoin(ctx)
                    if not joined then return false, joinWhy end
                end
                if ctx.phase == "starting" and (ctx.party or config.role == "leader" or ctx.fightSeen or ctx.result) then
                    if config.role == "leader" and not ctx.party and not ctx.fightSeen and not ctx.result then
                        -- A UI-confirmed lobby may first produce a battle
                        -- event rather than a party snapshot after START.
                        if not waitFor(epoch, DIRECT_REPLY_TIMEOUT, function()
                            return ctx.party or ctx.fightSeen or ctx.result or ctx.abort
                        end) then return false, "Start acknowledged but no fight confirmed" end
                    end
                    local ready, fightWhy = multiWaitFight(ctx)
                    if not ready then return false, fightWhy end
                    if fightWhy ~= "rejoin" then ctx.phase = "fight" end
                end
            end
            if ctx.phase == "fight" then
                normal.active = true; refreshNormalControls()
                normalStatus("Party: " .. config.name .. " / " .. difficulties[config.diff] .. " - waiting for result", true)
                if not ctx.result and ctx.fightSeen then
                    local previous=normal.multiFight
                    recovery.multiFightProof(config,config.key,config.diff,config.leaderId,not previous or previous.finished)
                end
                local nextPanelCheck=0
                if not waitFor(epoch,DIRECT_FIGHT_TIMEOUT,function()
                    if ctx.result or ctx.abort then return true end
                    if os.clock() >= nextPanelCheck then
                        nextPanelCheck=os.clock()+0.20
                        local proof=recovery.visibleMultiProof(config,epoch)
                        if proof and not proof.counted and matchingResult(findVisible("RaidResult"),proof) then
                            ctx.returnProof=proof
                            ctx.result={boss=proof.key,diff=proof.diff,result="visible"}
                            return true
                        end
                    end
                    return nil
                end,false,true) then
                    return false,stillStarting(epoch) and "No multiplayer result received; stopped" or "Canceled"
                end
                if ctx.abort then return false, ctx.abort end
                valid, why = directGuard(ctx, false)
                if not valid then return false, why end
                if ctx.party and not directPartyMatches(ctx.party, config) then return false, "Party changed; BACK not sent" end
                local back, backWhy = multiFinishRound(ctx)
                if not back then return false, backWhy end
                local reset, resetWhy = multiResetParty(ctx)
                if not reset then return false, resetWhy end
                normalStatus("Party: completed " .. normal.completed .. " raids - new party next", true)
            end
        end
        return false, "Canceled"
    end

    local function directStart(epoch, config)
        local remotes = RS:FindFirstChild("Remotes")
        local remote = remotes and remotes:FindFirstChild("Raid")
        local partyEvent = remotes and remotes:FindFirstChild("Party")
        if not remote or not remote:IsA("RemoteFunction") or not partyEvent or not partyEvent:IsA("RemoteEvent") then
            return false, "Direct raid protocol unavailable; select GUI mode"
        end
        if not waitFor(epoch, 10, guiRoot) then return false, "Game HUD not ready; try again after loading" end
        local resumed,resumeWhy=recovery.resumeExistingRaid(epoch,config)
        if not resumed then return false,resumeWhy end
        local data, why = loadDirectPlayerData(epoch)
        if not data then return false, why end
        if not stillStarting(epoch) then return false, "Canceled" end
        local ctx: {[string]: any} = {epoch = epoch, config = config, data = data, remote = remote, phase = "idle", partyRevision = 0}
        directCtx = ctx
        local connection = partyEvent.OnClientEvent:Connect(function(kind, party) directOnParty(ctx, kind, party) end)
        ctx.connection = connection
        local safe, result, reason = pcall(config.role and multiCycle or directCycle, ctx)
        -- A temporary context failure can occur just as the matching result
        -- appears. Recover it before disconnecting party events, then use
        -- the normal lobby reset/rejoin logic. Never recover a safety abort.
        if safe and config.role and stillStarting(epoch) and not ctx.abort and findVisible("RaidResult") then
            local proof = recovery.visibleMultiProof(config,epoch)
            if proof and not proof.counted and not proof.blocked and not proof.nativeHidden
                and not proof.resultHidden and proof.directState ~= "acked" and proof.directState ~= "uncertain" then
                ctx.returnProof=proof
                safe,result,reason=pcall(function()
                    local returned,why=multiFinishRound(ctx)
                    if not returned then return false,why end
                    local reset,resetWhy=multiResetParty(ctx)
                    if not reset then return false,resetWhy end
                    return multiCycle(ctx)
                end)
            end
        end
        if ctx.abort and normal.multiReturn and normal.multiReturn.epoch==epoch then normal.multiReturn.blocked=true end
        connection:Disconnect()
        if directCtx == ctx then directCtx = nil end
        if not safe then error(result) end
        return result, reason
    end

    normalResultListener = function(result)
        if not normal.enabled or not normal.config or normal.resuming then return end
        if normal.mode == "direct" or normal.mode == "multi" then
            if directCtx then directOnResult(directCtx, result) end
            if normal.mode == "multi" and not directCtx then
                local fight = normal.multiFight
                if fight and fight.epoch == normal.epoch and not fight.finished
                    and fight.key == result.boss and fight.diff == tonumber(result.diff)
                    and result.autoIn == nil and type(result.result) == "string" then
                    recovery.multiResultProof(fight,result,false)
                end
            end
            return
        end
        if (result.boss and result.boss ~= normal.config.key)
            or (result.diff and tonumber(result.diff) ~= normal.config.diff) then
            normal.foreignResult = true
            if normal.wakeFight then normal.wakeFight() end
            return
        end
        normal.lastResult = result
        if normal.active then normalStatus(normal.config.name .. " completed; waiting for BACK", true) end
        if normal.wakeFight then normal.wakeFight() end
    end

    local function requestStop()
        normal.enabled, normal.active = false, false
        normal.epoch = normal.epoch + 1
        if normal.wakeFight then normal.wakeFight() end
        normal.stopping = false
        refreshNormalControls()
        normalStatus("Auto Repeat OFF - current raid can finish")
    end

    local function makeMultiConfig()
        local role = normal.role
        local config = {role = role, expected = {}, expectedNames = {}, expectedCount = 1}
        local names, seen = {}, {}
        local lookup = {}
        for _, p in ipairs(Players:GetPlayers()) do lookup[string.lower(p.Name)] = p end
        local raw = multiNames[role]
        for name in tostring(raw or ""):gmatch("[^,%s]+") do
            name = name:gsub("^@", "")
            if not name:match("^[%w_]+$") or #name > 20 then return nil, "Enter an exact Roblox username" end
            if string.lower(name) == string.lower(player.Name) then return nil, "Enter the other account's username" end
            local key = string.lower(name)
            if not seen[key] then seen[key] = true; names[#names+1] = name end
        end
        if role == "leader" then
            if #names < 1 or #names > 3 then return nil, "Select 1-3 member usernames" end
            config.key, config.name, config.diff = bosses[normal.boss].key, bosses[normal.boss].name, normal.diff
            config.leaderId, config.leaderName = player.UserId, player.Name
            config.expected[player.UserId] = true
            config.expectedNames[string.upper(player.Name)] = true
            for _, name in ipairs(names) do
                local p = lookup[string.lower(name)]
                if not p then return nil, "Not in this server: " .. name end
                config.expected[p.UserId] = true
                config.expectedNames[string.upper(p.Name)] = true
            end
            config.expectedCount = #names + 1
        else
            if #names ~= 1 then return nil, "Select exactly one leader username" end
            local p = lookup[string.lower(names[1])]
            config.leaderId, config.leaderName = p and p.UserId or nil, p and p.Name or names[1]
        end
        return config
    end

    -- Member is a persistent watcher. Losing the leader/party or getting a
    -- rejected request does not disable the user's toggle. A session ending
    -- with an unfinished RPC/battle waits safely before any new join.
    local function memberSupervisor(epoch, config)
        if not normal.multiFight and not normal.multiReturn and guiRoot() then
            local resumed,why=recovery.resumeExistingRaid(epoch,config)
            if not resumed then return false,why end
        end
        while stillStarting(epoch) do
            local ready,recovered = false,false
            if normal.directTicket and not normal.directTicket.done then
                normalStatus("Member: waiting for previous request to finish")
            elseif not guiRoot() then
                normalStatus("Member: waiting for game HUD...")
            elseif findVisible("RaidResult") then
                local proof=recovery.visibleMultiProof(config,epoch)
                if proof then
                    local returned,why=recovery.smartMultiBack(epoch,config,proof,nil)
                    if returned then
                        recovery.countMultiReturn(proof);normal.active=false;refreshNormalControls()
                        normalStatus("Member: BACK recovered - finding leader's party...",true)
                        recovered=true
                    else normalStatus("Member: "..tostring(why),false) end
                else
                    normalStatus("Member: result visible - waiting for a valid normal BACK")
                end
            elseif inFight() then
                normalStatus("Member: waiting for current raid to finish / BACK")
            elseif normal.multiReturn and normal.multiReturn.epoch==epoch
                and normal.multiReturn.leaderId==config.leaderId and normal.multiReturn.lastAttempt
                and not normal.multiReturn.counted and not normal.multiReturn.blocked then
                recovery.countMultiReturn(normal.multiReturn)
                normal.active=false;refreshNormalControls()
                normalStatus("Member: return confirmed - finding leader's party...",true)
                recovered=true
            else
                local leader
                for _, p in ipairs(Players:GetPlayers()) do
                    if (config.leaderId and p.UserId == config.leaderId)
                        or (not config.leaderId and string.lower(p.Name) == string.lower(config.leaderName)) then
                        leader = p; break
                    end
                end
                if leader and leader.UserId ~= player.UserId then
                    config.leaderId, config.leaderName = leader.UserId, leader.Name
                    config.key, config.name, config.diff = nil, nil, nil
                    ready = true
                else
                    normalStatus("Member: waiting for " .. config.leaderName .. " to join this server")
                end
            end
            if ready then
                local safe, workerResult, reason = pcall(directStart, epoch, config)
                if not stillStarting(epoch) then break end
                normal.active = false
                refreshNormalControls()
                if not safe then
                    warn("[ScoopHub] Member recovery: " .. tostring(workerResult))
                    reason = "temporary controller error"
                end
                normalStatus("Member: " .. tostring(reason or "party ended") .. " - waiting to recover")
            end
            local delay = (recovered or (findVisible("RaidResult") and recovery.visibleMultiProof(config,epoch))) and UI_POLL or ready and DIRECT_MODE_RETRY_DELAY or MEMBER_FAST_SCAN_GAP
            local due = os.clock() + delay
            waitFor(epoch, delay + 1, function()
                return os.clock() >= due or (not (normal.directTicket and not normal.directTicket.done)
                    and findVisible("RaidResult") and recovery.visibleMultiProof(config,epoch))
            end,false,true)
        end
        return false, "Canceled"
    end

    local function toggleNormal()
        if normal.enabled then requestStop(); return end
        if normal.running or (normal.launchTicket and not normal.launchTicket.done)
            or (normal.directTicket and not normal.directTicket.done) then
            normalStatus("Finishing previous click; try again shortly"); return
        end
        if normal.mode == "gui" and type(firesignal) ~= "function" then normalStatus("UI click unavailable in this executor"); return end
        local config
        if normal.mode == "multi" then
            local why
            config, why = makeMultiConfig()
            if not config then normalStatus(why); return end
        else
            config = {key = bosses[normal.boss].key, name = bosses[normal.boss].name, diff = normal.diff}
        end
        normal.enabled, normal.active = true, false
        normal.foreignResult, normal.lastClickError, normal.lastResult = false, nil, nil
        normal.recoverySettle, normal.launchTicket = nil, nil
        normal.multiFight,normal.multiReturn = nil,nil
        normal.resuming=false
        normal.completed = 0
        normal.epoch = normal.epoch + 1
        local epoch = normal.epoch
        normal.config = config
        normal.running = true
        refreshNormalControls()
        normalStatus(config.role == "member" and ("Member: waiting for " .. config.leaderName .. "...")
            or ("Starting " .. config.name .. " / " .. difficulties[config.diff] .. "..."))
        task.spawn(function()
            local worker = config.role == "member" and memberSupervisor or normal.mode == "gui" and normalStart or directStart
            local safe, result, message = pcall(function()
                if normal.mode=="gui" then
                    if not waitFor(epoch,10,guiRoot) then return false,"Game HUD not ready" end
                    local resumed,why=recovery.resumeExistingRaid(epoch,config)
                    if not resumed then return false,why end
                end
                return worker(epoch,config)
            end)
            if not safe then warn("[ScoopHub] Auto Repeat: " .. tostring(result)) end
            normal.running = false
            if not alive then return end
            if normal.epoch ~= epoch then refreshNormalControls(); return end
            local reason = safe and (message or "Auto Repeat stopped") or "Auto Repeat error; see console"
            if normal.lastClickError then reason = reason .. " (click error; see console)" end
            normal.enabled, normal.active = false, false
            refreshNormalControls()
            normalStatus(reason)
        end)
    end

    stopNormalOnClose = function()
        for _, connection in ipairs(normal.picker.connections) do
            pcall(function() connection:Disconnect() end)
        end
        normal.picker.connections = {}
        if directCtx and directCtx.connection then
            pcall(function() directCtx.connection:Disconnect() end)
        end
        normal.enabled, normal.active = false, false
        normal.epoch = normal.epoch + 1
        if normal.wakeFight then normal.wakeFight() end
    end

    local normalHeight = 324
    local normalPanel = corner(new("Frame", {Name = "NormalRaidPanel", Position = UDim2.fromOffset(12,8),
        Size = UDim2.new(1,-28,0,normalHeight), BackgroundColor3 = theme.Panel,
        BackgroundTransparency = .12, BorderSizePixel = 0, ClipsDescendants = true}, autoTab.Scroll), 8)
    new("UIGradient", {Color = ColorSequence.new(Color3.fromRGB(43,17,24), Color3.fromRGB(18,8,12)), Rotation = 20}, normalPanel)
    new("UIStroke", {Color = theme.Line, Thickness = 1.1, Transparency = .42}, normalPanel)
    text(normalPanel, "NORMAL RAID BOSSES", 10, 6, UDim2.new(1,-20,0,14), theme.Text).TextSize = 11
    text(normalPanel, "Select raid boss", 12, 30, UDim2.new(1,-24,0,14))
    for index, boss in ipairs(bosses) do
        local choice = index
        local control = button(normalPanel, boss.name, UDim2.fromOffset(12,50+(index-1)*29),
            UDim2.new(1,-24,0,25), theme.RedDark)
        bossButtons[index] = control
        control.Activated:Connect(function()
            if normal.enabled or normal.running or normal.stopping or (normal.mode == "multi" and normal.role == "member") then return end
            normal.boss = choice
            refreshNormalControls()
        end)
    end
    text(normalPanel, "Difficulty", 12, 140, UDim2.new(1,-24,0,14))
    for index, name in ipairs(difficulties) do
        local choice = index
        local control = button(normalPanel, name, UDim2.new((index-1)/3,index==1 and 12 or 4,0,159),
            UDim2.new(1/3,-12,0,27), theme.RedDark)
        diffButtons[index] = control
        control.Activated:Connect(function()
            if normal.enabled or normal.running or normal.stopping or (normal.mode == "multi" and normal.role == "member") then return end
            normal.diff = choice
            refreshNormalControls()
        end)
    end
    text(normalPanel, "Start method", 12, 197, UDim2.new(1,-24,0,14))
    for index, choice in ipairs({{"direct", "DIRECT"}, {"gui", "GUI FALLBACK"}, {"multi", "MULTIPLAYER"}}) do
        local mode = choice[1]
        local control = button(normalPanel, choice[2], UDim2.new((index-1)/3,index==1 and 12 or 4,0,215),
            UDim2.new(1/3,-12,0,27), theme.RedDark)
        control.TextSize = 10
        modeButtons[mode] = control
        control.Activated:Connect(function()
            if normal.enabled or normal.running or normal.stopping then return end
            normal.mode = mode
            refreshNormalControls()
            normalStatus(mode == "multi" and "Choose a role and the other account(s)" or mode == "direct" and "Direct mode ready" or "GUI fallback ready")
        end)
    end
    multiPane = new("Frame", {Name = "MultiplayerSettings", Position = UDim2.fromOffset(12,249),
        Size = UDim2.new(1,-24,0,104), BackgroundTransparency = 1, Visible = false}, normalPanel)
    text(multiPane, "Party role", 0, 0, UDim2.new(1,0,0,14))
    for index, role in ipairs({"leader", "member"}) do
        local chosen = role
        local control = button(multiPane, string.upper(role), UDim2.new((index-1)/2,index==1 and 0 or 3,0,18),
            UDim2.new(.5,-3,0,25), theme.RedDark)
        roleButtons[role] = control
        control.Activated:Connect(function()
            if normal.enabled or normal.running or normal.stopping or normal.role == chosen then return end
            normal.picker.open = false
            normal.role = chosen
            refreshNormalControls()
            normalStatus(chosen == "leader" and "Leader creates the selected party" or "Member follows leader automatically")
        end)
    end
    multiInputLabel = text(multiPane, "Member usernames (select 1-3)", 0, 48, UDim2.new(1,0,0,14))
    multiInputLabel.TextSize = 11
    multiInput = button(multiPane, "Select members", UDim2.fromOffset(0,65), UDim2.new(1,0,0,29), theme.Input)
    multiInput.Name = "PartyUserPicker"
    multiInput.Font = Enum.Font.Gotham
    multiInput.TextXAlignment = Enum.TextXAlignment.Left
    multiInput.TextTruncate = Enum.TextTruncate.AtEnd
    new("UIPadding", {PaddingLeft = UDim.new(0,8), PaddingRight = UDim.new(0,25)}, multiInput)
    normal.picker.arrow = new("TextLabel", {Name = "PickerArrow", Text = "▼", TextColor3 = theme.Muted,
        TextSize = 12, Font = Enum.Font.Gotham, BackgroundTransparency = 1,
        Position = UDim2.new(1,-17,0,0), Size = UDim2.fromOffset(17,29)}, multiInput)
    normal.picker.panel = corner(new("Frame", {Name = "PartyDropdown", Position = UDim2.fromOffset(0,98),
        Size = UDim2.new(1,0,0,0), BackgroundColor3 = Color3.fromRGB(24,19,22), BorderSizePixel = 0,
        Visible = false, ClipsDescendants = true}, multiPane), 6)
    new("UIStroke", {Color = theme.Line, Thickness = 1, Transparency = .48}, normal.picker.panel)
    normal.picker.search = corner(new("TextBox", {Name = "PlayerSearch", Text = "", PlaceholderText = "Search username...",
        PlaceholderColor3 = theme.Muted, TextColor3 = theme.White, Font = Enum.Font.Gotham, TextSize = 11,
        TextXAlignment = Enum.TextXAlignment.Left, ClearTextOnFocus = false,
        BackgroundColor3 = theme.Input, BorderSizePixel = 0, Position = UDim2.fromOffset(6,6),
        Size = UDim2.new(1,-12,0,28)}, normal.picker.panel), 5)
    new("UIPadding", {PaddingLeft = UDim.new(0,9), PaddingRight = UDim.new(0,28)}, normal.picker.search)
    normal.picker.clear = button(normal.picker.panel, "×", UDim2.new(1,-32,0,6), UDim2.fromOffset(26,28), theme.Input)
    normal.picker.clear.Name = "ClearPlayerSearch"
    normal.picker.clear.BackgroundTransparency = 1
    normal.picker.clear.TextColor3 = theme.Muted
    normal.picker.clear.TextSize = 17
    normal.picker.clear.Visible = false
    normal.picker.list = new("ScrollingFrame", {Name = "PartyPlayers", Position = UDim2.fromOffset(6,39),
        Size = UDim2.new(1,-12,0,0), BackgroundTransparency = 1, BorderSizePixel = 0, Visible = false,
        Active = true, ClipsDescendants = true, ScrollingDirection = Enum.ScrollingDirection.Y,
        VerticalScrollBarInset = Enum.ScrollBarInset.ScrollBar,
        CanvasSize = UDim2.fromOffset(0,0), ScrollBarThickness = 3,
        ScrollBarImageColor3 = theme.Muted, ScrollBarImageTransparency = .15}, normal.picker.panel)

    function normal.picker.selected()
        local selected = {}
        for name in tostring(multiNames[normal.role] or ""):gmatch("[^,%s]+") do
            selected[#selected+1] = name
        end
        return selected
    end

    function normal.picker.locked()
        return normal.enabled or normal.running or normal.stopping or normal.mode ~= "multi"
    end

    function normal.picker.update()
        local picker = normal.picker
        if picker.locked() then picker.open = false end
        local selected = picker.selected()
        multiInput.Text = #selected == 0 and (normal.role == "leader" and "Select members" or "Select leader")
            or (normal.role == "leader" and tostring(#selected) .. "/3 selected: " or "") .. table.concat(selected, ", ")
        multiInput.TextColor3 = #selected == 0 and theme.Muted or theme.White
        picker.arrow.Text = picker.open and "▲" or "▼"
        if not picker.open and picker.panel.Visible then
            pcall(function() picker.search:ReleaseFocus() end)
        end
        picker.panel.Visible = picker.open
        picker.list.Visible = picker.open
        picker.clear.Visible = picker.open and picker.search.Text ~= ""
        if not picker.open then picker.height = 0 end
    end

    function normal.picker.rebuild(excludeId, resetScroll)
        local picker = normal.picker
        if not picker.open or picker.locked() then return end
        local list = picker.list
        local oldScroll = list.CanvasPosition
        for _, child in ipairs(list:GetChildren()) do child:Destroy() end
        local selected = picker.selected()
        local chosen, present, rows = {}, {}, {}
        for _, name in ipairs(selected) do chosen[string.lower(name)] = true end
        for _, p in ipairs(Players:GetPlayers()) do
            if p.UserId ~= player.UserId and p.UserId ~= excludeId then
                local key = string.lower(p.Name)
                if not present[key] then
                    present[key] = true
                    rows[#rows+1] = {name = p.Name, online = true}
                end
            end
        end
        table.sort(rows, function(a, b) return string.lower(a.name) < string.lower(b.name) end)
        -- A previously selected player may leave. Keep that selection
        -- visible and removable, rather than silently changing the target.
        for _, name in ipairs(selected) do
            if not present[string.lower(name)] then rows[#rows+1] = {name = name, online = false} end
        end
        local listHeight = math.min(math.max(1, #rows) * 28 + 4, 144)
        local query = string.lower(picker.search.Text):match("^%s*(.-)%s*$") or ""
        if query ~= "" then
            local matches = {}
            for _, row in ipairs(rows) do
                if string.lower(row.name):find(query, 1, true) then matches[#matches+1] = row end
            end
            rows = matches
        end
        -- Keep search and list in the same surface. Only the results
        -- scroll; typing a filter does not scroll the overall form.
        local contentHeight = math.max(1, #rows) * 28 + 4
        picker.height = listHeight + 45
        picker.panel.Size = UDim2.new(1,0,0,picker.height)
        list.Size = UDim2.new(1,-12,0,listHeight)
        list.CanvasSize = UDim2.fromOffset(0,contentHeight)
        if #rows == 0 then
            text(list, query == "" and "No other players in this server" or "No matching usernames",
                8, 2, UDim2.new(1,-16,0,28), theme.Muted, Enum.Font.Gotham)
        end
        for index, row in ipairs(rows) do
            local name, online = row.name, row.online
            local marked = chosen[string.lower(name)] == true
            local control = button(list, name .. (online and "" or " (offline)"),
                UDim2.fromOffset(1,2+(index-1)*28), UDim2.new(1,-5,0,26), marked and theme.Success or theme.Input)
            control.Name = "PartyPlayer_" .. name
            control.Font = Enum.Font.Gotham
            control.TextSize = 11
            control.TextXAlignment = Enum.TextXAlignment.Left
            control.TextTruncate = Enum.TextTruncate.AtEnd
            control.BackgroundTransparency = marked and .84 or .72
            control.TextColor3 = marked and theme.Success or (online and theme.White or theme.Muted)
            new("UIPadding", {PaddingLeft = UDim.new(0,9), PaddingRight = UDim.new(0,24)}, control)
            if marked then
                new("TextLabel", {Name = "SelectedCheck", Text = "✓", Font = Enum.Font.Gotham,
                    TextSize = 13, TextColor3 = theme.Success, BackgroundTransparency = 1,
                    Position = UDim2.new(1,-19,0,0), Size = UDim2.fromOffset(19,26)}, control)
            end
            control.Activated:Connect(function()
                if picker.locked() or not picker.open then return end
                local names = picker.selected()
                local current
                for i, n in ipairs(names) do
                    if string.lower(n) == string.lower(name) then current = i; break end
                end
                if current then
                    table.remove(names, current)
                else
                    -- Revalidate live presence on click; a stale row never
                    -- adds an offline player from a different server.
                    local available = false
                    for _, p in ipairs(Players:GetPlayers()) do
                        if p.UserId ~= player.UserId and string.lower(p.Name) == string.lower(name) then available = true; break end
                    end
                    if not available then picker.rebuild(); refreshNormalControls(); return end
                    if normal.role == "member" then
                        names = {name}
                        picker.open = false
                    elseif #names < 3 then
                        names[#names+1] = name
                    else
                        normalStatus("Select up to 3 members")
                        return
                    end
                end
                multiNames[normal.role] = table.concat(names, ", ")
                if picker.open then picker.rebuild() end
                refreshNormalControls()
            end)
        end
        list.CanvasPosition = resetScroll and Vector2.new(0,0)
            or Vector2.new(0, math.max(0, math.min(oldScroll.Y, contentHeight - listHeight)))
    end

    multiInput.Activated:Connect(function()
        local picker = normal.picker
        if picker.locked() then return end
        picker.open = not picker.open
        if picker.open then
            picker.suppressSearch = true
            picker.search.Text = ""
            picker.suppressSearch = false
            picker.rebuild(nil, true)
        end
        refreshNormalControls()
    end)
    normal.picker.clear.Activated:Connect(function()
        local picker = normal.picker
        if picker.locked() or not picker.open then return end
        picker.search.Text = ""
    end)
    table.insert(normal.picker.connections, normal.picker.search:GetPropertyChangedSignal("Text"):Connect(function()
        local picker = normal.picker
        if not alive or picker.suppressSearch or not picker.open or picker.locked() then return end
        picker.rebuild(nil, true)
        refreshNormalControls()
    end))
    table.insert(normal.picker.connections, Players.PlayerAdded:Connect(function()
        if alive and normal.picker.open then normal.picker.rebuild(); refreshNormalControls() end
    end))
    table.insert(normal.picker.connections, Players.PlayerRemoving:Connect(function(p)
        if alive and normal.picker.open then normal.picker.rebuild(p.UserId); refreshNormalControls() end
    end))
    normalToggleLabel = text(normalPanel, "Auto Repeat (Solo)", 12, 253, UDim2.new(1,-100,0,16))
    normalSwitch = corner(new("TextButton", {Name="NormalAutoRaidToggle", Text="", BackgroundColor3=theme.RedDark,
        BorderSizePixel=0, AutoButtonColor=false, Position=UDim2.new(1,-62,0,249), Size=UDim2.fromOffset(48,24)}, normalPanel), 12)
    normalKnob = corner(new("Frame", {BackgroundColor3=theme.White, BorderSizePixel=0,
        AnchorPoint=Vector2.new(0,.5), Position=UDim2.new(0,3,.5,0), Size=UDim2.fromOffset(18,18)},normalSwitch),9)
    normalStatusLabel = text(normalPanel, "Auto Repeat disabled", 12, 282, UDim2.new(1,-24,0,32), theme.Muted, Enum.Font.Gotham)
    normalStatusLabel.TextWrapped = true
    normalSwitch.Activated:Connect(toggleNormal)

    -- Pixelmas keeps its independent PLAY AGAIN fallback below this section.
    multiLayout = function()
        local expanded = normal.mode == "multi"
        local dropHeight = expanded and normal.picker.open and normal.picker.height or 0
        local extra = expanded and 110 + dropHeight or 0
        local desiredHeight = 324 + extra
        multiPane.Visible = expanded
        multiPane.Size = UDim2.new(1,-24,0,104+dropHeight)
        normalToggleLabel.Text = expanded and "Auto Repeat (Multiplayer)" or "Auto Repeat (Solo)"
        normalToggleLabel.Position = UDim2.fromOffset(12,253+extra)
        normalSwitch.Position = UDim2.new(1,-62,0,249+extra)
        normalStatusLabel.Position = UDim2.fromOffset(12,282+extra)
        if normalHeight ~= desiredHeight then
            normalHeight = desiredHeight
            normalPanel.Size = UDim2.new(1,-28,0,normalHeight)
            autoPanel.Position = UDim2.fromOffset(12,8+normalHeight+10)
            if autoTab._reflow then autoTab:_reflow() end
        end
    end
    autoPanel.Position = UDim2.fromOffset(12, 8+normalHeight+10)
    function autoTab:_reflow()
        if not self.Scroll or not self.Scroll.Parent then return end
        local bottom = normalHeight + 10 + autoHeight + 32
        self.Scroll.CanvasSize = UDim2.fromOffset(0, bottom)
        if self.CanvasEnd then self.CanvasEnd.Position = UDim2.fromOffset(0,bottom-1) end
    end
    autoTab:_reflow()
    refreshNormalControls()
    replayTabRefresh = refreshNormalControls
    replay.dashboardAdapters.raid={
        read=function()
            return {enabled=normal.enabled,boss=normal.boss,difficulty=normal.diff,mode=normal.mode,role=normal.role,
                leaderName=multiNames.member,memberNames=multiNames.leader}
        end,
        apply=function(v)
            if type(v.enabled)~="boolean" or not bosses[v.boss] or not difficulties[v.difficulty]
                or (v.mode~="direct" and v.mode~="gui" and v.mode~="multi")
                or (v.role~="leader" and v.role~="member") or type(v.leaderName)~="string" or type(v.memberNames)~="string" then
                return false,"invalid raid settings"
            end
            local changed=normal.boss~=v.boss or normal.diff~=v.difficulty or normal.mode~=v.mode or normal.role~=v.role
                or multiNames.member~=v.leaderName or multiNames.leader~=v.memberNames
            if normal.enabled and (changed or not v.enabled) then requestStop() end
            if normal.running or (normal.launchTicket and not normal.launchTicket.done)
                or (normal.directTicket and not normal.directTicket.done) then
                if changed or v.enabled~=normal.enabled then return false,"waiting for previous raid worker" end
            end
            normal.boss=v.boss; normal.diff=v.difficulty; normal.mode=v.mode; normal.role=v.role
            multiNames.member=v.leaderName; multiNames.leader=v.memberNames
            normal.picker.open=false; refreshNormalControls()
            if v.enabled and not normal.enabled then
                toggleNormal()
                if not normal.enabled then return false,normalStatusLabel.Text end
            end
            return true
        end,
        activity=function()
            return normal.enabled and (normal.resuming and "Resuming current raid" or normal.active and "Raiding" or normalStatusLabel.Text) or "OFF"
        end
    }
end

-- Summon: operate the game's own controls, never call the Roll remote.
do
    local summon = {banner="queenshounds", luck="normal", count=10, fast=true, enabled=false,
        owned=false, startEnabled=false, phase="off", epoch=0}
    local summonTab = window:AddTab({Name="Summon", Order=30})
    summonTab:_build()
    local height = 390
    local pane = corner(new("Frame", {Name="SummonPanel", Position=UDim2.fromOffset(12,8),
        Size=UDim2.new(1,-28,0,height), BackgroundColor3=theme.Panel, BackgroundTransparency=.12,
        BorderSizePixel=0, ClipsDescendants=true}, summonTab.Scroll),8)
    new("UIGradient", {Color=ColorSequence.new(Color3.fromRGB(43,17,24),Color3.fromRGB(18,8,12)), Rotation=20},pane)
    new("UIStroke",{Color=theme.Line,Thickness=1.1,Transparency=.42},pane)
    function summonTab:_reflow()
        if not self.Scroll or not self.Scroll.Parent then return end
        self.Scroll.CanvasSize=UDim2.fromOffset(0,height+32)
        if self.CanvasEnd then self.CanvasEnd.Position=UDim2.fromOffset(0,height+31) end
    end
    summonTab:_reflow()
    text(pane,"AUTO SUMMON",10,6,UDim2.new(1,-20,0,14),theme.Text).TextSize=11
    local choices={}
    local function choiceRow(key, title, y, options)
        text(pane,title,12,y,UDim2.new(1,-24,0,15))
        for i,option in ipairs(options) do
            local n=#options
            local b=button(pane,option[2],UDim2.new((i-1)/n,12-(i-1)*20/n,0,y+20),UDim2.new(1/n,-(24+(n-1)*4)/n,0,27))
            choices[#choices+1]={key=key,value=option[1],button=b}
            b.Activated:Connect(function()
                if summon.enabled then return end
                summon[key]=option[1]
                for _,c in ipairs(choices) do c.button.BackgroundColor3=summon[c.key]==c.value and theme.Success or theme.RedDark end
            end)
        end
    end
    choiceRow("banner","Select banner",27,{{"queenshounds","THE QUEEN'S HOUNDS"},{"standard","STANDARD"}})
    choiceRow("luck","Luck",84,{{"normal","NORMAL"},{"gold","GOLD"},{"diamond","DIAMOND"}})
    choiceRow("count","Summon amount",141,{{1,"x1"},{10,"x10"},{50,"x50"}})
    local function makeSwitch(label,y,name)
        text(pane,label,12,y+4,UDim2.new(1,-84,0,16))
        local b=corner(new("TextButton",{Name=name,Text="",AutoButtonColor=false,BorderSizePixel=0,
            BackgroundColor3=theme.RedDark,Position=UDim2.new(1,-62,0,y),Size=UDim2.fromOffset(48,24)},pane),12)
        local k=corner(new("Frame",{BackgroundColor3=theme.White,BorderSizePixel=0,AnchorPoint=Vector2.new(0,.5),
            Position=UDim2.new(0,3,.5,0),Size=UDim2.fromOffset(18,18)},b),9)
        return b,k
    end
    local fastSwitch,fastKnob=makeSwitch("Fast card reveal",200,"FastSummonCards")
    local autoSwitch,autoKnob=makeSwitch("Auto Summon (in-game)",233,"NativeAutoSummonToggle")
    local startSwitch,startKnob=makeSwitch("Start Summon",266,"StartNativeSummon")
    local note=text(pane,"Gold / Diamond require the game's gem-cost confirmation.",12,299,UDim2.new(1,-24,0,22),theme.Muted,Enum.Font.Gotham)
    note.TextSize=11; note.TextWrapped=true
    local label=text(pane,"Auto Summon OFF",12,324,UDim2.new(1,-24,0,57),theme.Muted,Enum.Font.Gotham)
    label.TextWrapped=true
    local function refresh()
        for _,c in ipairs(choices) do c.button.BackgroundColor3=summon[c.key]==c.value and theme.Success or theme.RedDark end
        fastSwitch.BackgroundColor3=summon.fast and theme.Success or theme.RedDark
        fastKnob.Position=summon.fast and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
        autoSwitch.BackgroundColor3=summon.enabled and theme.Success or theme.RedDark
        autoKnob.Position=summon.enabled and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
        startSwitch.BackgroundColor3=summon.startEnabled and theme.Success or theme.RedDark
        startKnob.Position=summon.startEnabled and UDim2.new(1,-21,.5,0) or UDim2.new(0,3,.5,0)
        local status=summon.phase=="active" and "SUMMON ON" or (summon.startEnabled and "STARTING" or "READY")
        summonTab:SetStatus(summon.enabled and status or "SUMMON OFF",summon.enabled and true or nil)
    end
    local function say(message)
        if label.Parent and label.Text~=message then label.Text=message end
    end
    local function roots()
        local gui=player:FindFirstChildOfClass("PlayerGui")
        local root=gui and gui:FindFirstChild("RollBrawl")
        local hud=root and root:FindFirstChild("HUD",true)
        if root and root:IsA("ScreenGui") and root.Enabled and hud then return hud,gui end
        return nil,nil
    end
    local function caption(obj)
        if not obj then return "" end
        if obj:IsA("TextButton") and obj.Text~="" then return string.upper(obj.Text) end
        local l=obj:FindFirstChild("Label")
        if l and l:IsA("TextLabel") then return string.upper(l.Text) end
        return replayButtonText(obj)
    end
    local function valid(obj,gui)
        if not obj or not obj:IsA("GuiButton") or not visibleInGui(obj,gui) or obj.AbsoluteSize.X<=0 or obj.AbsoluteSize.Y<=0 then return false end
        local ok,value=pcall(function() return obj.Interactable end)
        return not ok or value~=false
    end
    local function find(scope,gui,name,expected)
        if not scope then return nil end
        for _,obj in ipairs(scope:GetDescendants()) do
            if (not name or obj.Name==name) and valid(obj,gui) and (not expected or caption(obj)==expected) then return obj end
        end
        return nil
    end
    local function nativeState(roll,hud,gui)
        local b=roll and roll:FindFirstChild("AutoSummon",true)
        local stopButton=hud and hud:FindFirstChild("AutoSummonStop")
        local stopText=caption(stopButton)
        -- RefreshAuto exposes this separate HUD control even when the
        -- Roll page is closed during the reveal animation.
        if stopButton and gui and visibleInGui(stopButton,gui)
            and stopText:match("^STOP AUTO SUMMON %(%d+%)$") then
            return "active",b,stopText
        end
        local t=caption(b)
        if t=="AUTO SUMMON: OFF" then return "off",b end
        if t=="AUTO: PICK A SUMMON" then return "armed",b end
        if t:match("^STOP AUTO %(%d+%)$") then return "active",b,t end
        return "unknown",b
    end
    local function fire(obj,gui,epoch,stop)
        if type(firesignal)~="function" or not obj or not obj:IsA("GuiButton") then return false end
        if not stop and not valid(obj,gui) then return false end
        task.spawn(function()
            if not alive or summon.epoch~=epoch or (not stop and not summon.enabled) or not obj.Parent then return end
            if not stop and not valid(obj,gui) then return end
            local ok,err=pcall(firesignal,obj.Activated,nil,1)
            if not ok then warn("[ScoopHub] Summon input: "..tostring(err)) end
        end)
        return true
    end
    local function pageFor(roll,gui)
        if not roll then return nil end
        for _,obj in ipairs(roll:GetDescendants()) do
            if obj:IsA("GuiObject") and visibleInGui(obj,gui) then
                if summon.banner=="standard" and obj.Name=="FeaturedPage" then return obj end
                if summon.banner=="queenshounds" and obj:GetAttribute("Banner")=="queenshounds" then return obj end
            end
        end
        return nil
    end
    local function isFree(pull)
        local strip=pull and pull:FindFirstChild("PriceStrip")
        local price=strip and strip:FindFirstChild("Price")
        return price and price:IsA("TextLabel") and string.upper(price.Text)=="FREE"
    end
    local function validatePull(obj,gui,epoch)
        assert(alive and summon.enabled and summon.startEnabled and summon.epoch==epoch and valid(obj,gui),"Summon button is no longer available")
        local hud,liveGui=roots()
        local roll=hud and hud:FindFirstChild("Roll")
        local modal=hud and hud:FindFirstChild("PityWarn")
        local page=pageFor(roll,gui)
        local tier=page and find(page,gui,"TierTab")
        assert(liveGui==gui and page and obj:IsDescendantOf(page)
            and obj.Name=="Pull"..summon.count
            and caption(tier):match("^LUCK:%s+"..string.upper(summon.luck).."%f[%W]")
            and not (modal and visibleInGui(modal,gui)),"Selected summon options changed or confirmation is open")
        local state=nativeState(roll,hud,gui)
        assert((summon.phase=="waitFree" and state=="off" and isFree(obj))
            or (summon.phase=="waitStart" and state=="armed" and not isFree(obj)),"Native Auto Summon or price changed")
    end
    -- A manual press works in the live game, whereas the previous
    -- direct UI.DoRoll call got the native ROLL FAILED toast. Use the
    -- actual engine mouse-input path, not direct handler/remote calls.
    local managerOk,manager=pcall(function() return game:GetService("VirtualInputManager") end)
    local inputOk,input=pcall(function() return game:GetService("UserInputService") end)
    local guiOk,guiService=pcall(function() return game:GetService("GuiService") end)
    if not managerOk then manager=nil end
    if not inputOk then input=nil end
    if not guiOk then guiService=nil end
    local function hubScreen()
        local node=pane
        while node do
            if node:IsA("ScreenGui") then return node end
            node=node.Parent
        end
        return nil
    end
    local function exactHit(obj,gui,x,y)
        local hits=gui:GetGuiObjectsAtPosition(x,y)
        local targetSeen=false
        for _,hit in ipairs(hits) do
            if hit==obj or hit:IsDescendantOf(obj) then
                targetSeen=true
            elseif hit:IsA("GuiButton") and not obj:IsDescendantOf(hit) and valid(hit,gui) then
                if not targetSeen or hit.ZIndex>=obj.ZIndex then return false end
            end
        end
        return targetSeen
    end
    local function corePosition(obj)
        local pos,size=obj.AbsolutePosition,obj.AbsoluteSize
        return Vector2.new(math.floor(pos.X+size.X/2),math.floor(pos.Y+size.Y/2))
    end
    local function screenPosition(core)
        -- AbsolutePosition and GetGuiObjectsAtPosition are measured from
        -- CoreUISafeInsets. Legacy screen mouse input needs the screen
        -- origin, not the bare GUI coordinates.
        assert(guiService,"GuiService unavailable")
        local inset=guiService:GetGuiInset()
        return Vector2.new(core.X+inset.X,core.Y+inset.Y)
    end
    local function selectInput(core,ticket)
        if input then
            local available,virtual=pcall(function() return input:CreateVirtualInput() end)
            if available and virtual then
                local usable,methods=pcall(function()
                    return type(virtual.SendMouseButton)=="function" and type(virtual.SendMousePosition)=="function"
                end)
                if usable and methods then
                    ticket.route="VirtualInput"
                    local point=core
                    local setInsets=pcall(function()
                        virtual.ScreenInsets=Enum.ScreenInsets.CoreUISafeInsets
                    end)
                    if not setInsets then
                        -- Older VirtualInput builds use the full screen.
                        point=screenPosition(core)
                    end
                    -- If the engine rejects this position (e.g. CoreGui
                    -- overlap), report it instead of bypassing that check.
                    virtual:SendMousePosition(point)
                    return function(down)
                        virtual:SendMouseButton(point,Enum.UserInputType.MouseButton1,down,0)
                    end
                end
                ticket.virtualError="VirtualInput mouse methods unavailable"
            else
                ticket.virtualError=tostring(virtual or "CreateVirtualInput returned nil")
            end
        end
        -- No button press was dispatched; an older client may use VIM.
        assert(manager and type(manager.SendMouseButtonEvent)=="function",
            "VirtualInput/VIM unavailable: "..tostring(ticket.virtualError or "no engine input"))
        local point=screenPosition(core)
        ticket.route="VIM + inset"
        if type(manager.SendMouseMoveEvent)=="function" then
            manager:SendMouseMoveEvent(point.X,point.Y,game)
        end
        return function(down)
            manager:SendMouseButtonEvent(point.X,point.Y,0,down,game,0)
        end
    end
    local function nativeRoll(obj,gui,epoch)
        local previous=summon.inputTicket
        if previous and not previous.done then return previous end
        local ticket={done=false,ok=false,why=nil,route="engine input",dispatched=false,activated=false}
        summon.inputTicket=ticket
        task.spawn(function()
            local screen,oldEnabled,pressed,send,observer
            local ok,err=pcall(function()
                validatePull(obj,gui,epoch)
                if input then
                    assert(not input:GetFocusedTextBox(),"Close the focused text box first")
                    assert(not input:IsMouseButtonPressed(Enum.UserInputType.MouseButton1),"Release the mouse button first")
                end
                if guiService then assert(not guiService.MenuIsOpen,"Close the Roblox menu first") end
                screen=hubScreen()
                if screen then oldEnabled=screen.Enabled; screen.Enabled=false end
                task.wait(.04)
                validatePull(obj,gui,epoch)
                local core=corePosition(obj)
                assert(exactHit(obj,gui,core.X,core.Y),"Another control covers the selected summon button")
                send=selectInput(core,ticket)
                -- Give the native input router a frame to see pointer
                -- motion. Recheck exact selection and hit before clicking.
                task.wait(.04)
                validatePull(obj,gui,epoch)
                local check=corePosition(obj)
                assert(check.X==core.X and check.Y==core.Y
                    and exactHit(obj,gui,check.X,check.Y),"Summon button moved or is covered")
                if input then
                    assert(not input:GetFocusedTextBox() and not input:IsMouseButtonPressed(Enum.UserInputType.MouseButton1),"User input is busy")
                end
                if guiService then assert(not guiService.MenuIsOpen,"Roblox menu is open") end
                observer=obj.Activated:Connect(function()
                    ticket.activated=true
                    ticket.activatedAt=os.clock()
                end)
                ticket.dispatched=true
                -- Press and release together; never click a second time
                -- just because the result of the first is still unknown.
                pressed=true
                send(true)
                send(false)
                pressed=false
                local untilAt=os.clock()+.7
                repeat
                    local hud,liveGui=roots()
                    local roll=hud and hud:FindFirstChild("Roll")
                    local state=nativeState(roll,hud,liveGui)
                    if ticket.activated or state=="active" or (roll and roll:FindFirstChild("SummonPress")) then
                        ticket.ok=true
                        return
                    end
                    if summon.epoch~=epoch or not alive or not summon.enabled then return end
                    task.wait(.035)
                until os.clock()>=untilAt
                -- No additional gesture is sent. The observer gives a
                -- useful distinction between input loss and game rejection.
                error("No Activated event observed on "..obj.Name)
            end)
            if pressed and send then pcall(send,false) end
            if observer then pcall(function() observer:Disconnect() end) end
            if screen and screen.Parent and oldEnabled~=nil then pcall(function() screen.Enabled=oldEnabled end) end
            ticket.why=not ok and tostring(err) or nil
            ticket.done=true
            if not ok then warn("[ScoopHub] Native summon "..ticket.route..": "..tostring(err)) end
        end)
        return ticket
    end
    local function exactConnection(obj)
        if type(getconnections)~="function" then return nil end
        local ok,candidate=pcall(function()
            local entries=getconnections(obj.Activated)
            if type(entries)~="table" then return nil end
            local found,n,action,actions,sounds=nil,0,nil,0,0
            for _,entry in pairs(entries) do
                if entry.Enabled==true and entry.LuaConnection==true and entry.ForeignState~=true and type(entry.Fire)=="function" then
                    found,n=entry,n+1
                    -- Components.BuildSlice attaches PlayClick (sound only)
                    -- before Components.Button connects the actual action.
                    -- Never guess connection index/order.
                    local named,name=pcall(function()
                        return debug.info(entry.Function,"n")
                    end)
                    if named and name=="PlayClick" then
                        sounds=sounds+1
                    else
                        action,actions=entry,actions+1
                    end
                end
            end
            if n==1 then return found end
            if n==2 and sounds==1 and actions==1 then return action end
            return nil
        end)
        if ok then return candidate end
        return nil
    end
    local function rememberToasts(hud)
        summon.seenToasts=setmetatable({},{__mode="k"})
        for _,name in ipairs({"Toasts","QuietToasts"}) do
            local stack=hud:FindFirstChild(name)
            if stack then for _,t in ipairs(stack:GetChildren()) do summon.seenToasts[t]=true end end
        end
    end
    local function newRollError(hud)
        for _,name in ipairs({"Toasts","QuietToasts"}) do
            local stack=hud:FindFirstChild(name)
            if stack then
                for _,t in ipairs(stack:GetChildren()) do
                    if t:IsA("TextLabel") and not summon.seenToasts[t] then
                        summon.seenToasts[t]=true
                        local value=string.upper(t.Text)
                        if value=="ROLL FAILED, TRY AGAIN" or value:find("NOT ENOUGH GEMS",1,true)
                            or value:find("SUMMON COSTS",1,true) or value:find("BANNER HAS ENDED",1,true)
                            or value:find("FREE SUMMON ISN'T READY",1,true)
                            or value:find("TOO FAST",1,true) then return value end
                    end
                end
            end
        end
        return nil
    end
    local function stop(message)
        local hud,gui=roots()
        local roll=hud and hud:FindFirstChild("Roll")
        local state=nativeState(roll,hud,gui)
        local owned=summon.owned
        summon.epoch=summon.epoch+1
        summon.enabled=false; summon.startEnabled=false; summon.owned=false; summon.freeClaim=false; summon.phase="off"
        -- The game's dedicated stop action calls StopAutoSummon even when its
        -- overlay is temporarily hidden during an animation. Never toggle
        -- a hidden start button or restart a stopped run.
        if owned and hud and (state=="armed" or state=="active" or state=="unknown") then
            local b=hud:FindFirstChild("AutoSummonStop")
            if b and b:IsA("GuiButton") then
                pcall(firesignal,b.Activated,nil,1)
            else
                message="Stop Auto Summon in-game (stop button unavailable)"
            end
        end
        say(message or "Auto Summon OFF")
        refresh()
    end
    replay.stopSummon=function() if summon.enabled then stop("Auto Summon OFF") end end
    -- Fast reveal is independent of the first-roll controller. The game's
    -- OpenScreen creates a full-HUD ZIndex 60 TextButton with an unparented
    -- BindableEvent captured by its single Activated callback. WaitForTap
    -- listens on that event, including the final TAP TO CLOSE results page.
    local revealInput={overlay=nil,hint=nil,lastTap=-math.huge,attempts=0}
    local function revealOverlay(overlay,hud,gui)
        return overlay and overlay.Parent==hud and overlay:IsA("TextButton")
            and overlay.Name=="TextButton" and overlay.ZIndex==60 and overlay.Text=="" and valid(overlay,gui)
            and overlay.Size.X.Scale==1 and overlay.Size.Y.Scale==1
    end
    local function revealHint(hint,overlay,gui)
        if not hint or hint.Parent~=overlay or not hint:IsA("TextLabel")
            or hint.ZIndex~=66 or math.abs(hint.Position.Y.Scale-.93)>.005
            or not visibleInGui(hint,gui) then return false end
        local t=string.upper(hint.Text):gsub("^%s+",""):gsub("%s+$","")
        return t=="TAP TO CONTINUE" or t=="TAP TO CLOSE"
            or t:match("^%d+%s*/%s*%d+%s*%(TAP%s+FOR%s+NEXT%)$")~=nil
    end
    local function revealRoute(overlay)
        local connection=exactConnection(overlay)
        if not connection then return nil,nil end
        local ok,event=pcall(function()
            if type(connection.Function)~="function" or type(debug.getupvalues)~="function" then return nil end
            local captured=debug.getupvalues(connection.Function)
            local found,n=nil,0
            for _,v in pairs(captured) do
                if typeof(v)=="Instance" and v:IsA("BindableEvent") and v.Parent==nil then
                    found,n=v,n+1
                end
            end
            if n==1 then return found end
            return nil
        end)
        return connection,ok and event or nil
    end
    local function tapReveal(overlay,hint,hud,gui)
        if not alive or not summon.fast or not revealOverlay(overlay,hud,gui)
            or not revealHint(hint,overlay,gui) then return end
        if revealInput.overlay~=overlay then
            revealInput.overlay=overlay; revealInput.hint=nil
            revealInput.connection,revealInput.event=revealRoute(overlay)
        end
        if revealInput.hint~=hint then
            revealInput.hint=hint; revealInput.attempts=0; revealInput.lastTap=-math.huge
        end
        local now=os.clock()
        if now-revealInput.lastTap<.05 then return end
        revealInput.lastTap=now
        revealInput.attempts=revealInput.attempts+1
        -- The hint is built immediately before WaitForTap connects. A
        -- short retry on that same hint covers the frame-order race.
        -- This only releases a local reveal wait, not a summon request,
        -- and therefore never performs another paid roll by itself.
        local success=false
        if revealInput.event and revealInput.attempts<=3 then
            success=pcall(function() revealInput.event:Fire() end)
        end
        if not success and revealInput.connection and revealInput.attempts<=6 then
            success=pcall(function()
                assert(revealInput.connection.Enabled==true)
                revealInput.connection:Fire(nil,1)
            end)
        end
        if not success and type(firesignal)=="function" then
            pcall(firesignal,overlay.Activated,nil,1)
        elseif not success and revealInput.connection then
            pcall(function() revealInput.connection:Fire(nil,1) end)
        end
    end
    local function advanceCards(hud,gui)
        if not summon.fast then return false end
        -- Scan only direct HUD children and the known summon overlay.
        -- Keep a faster cadence while that overlay is present, even if a
        -- mythic intro or charge animation has not made the hint yet.
        local overlayPresent=false
        for _,overlay in ipairs(hud:GetChildren()) do
            if revealOverlay(overlay,hud,gui) then
                overlayPresent=true
                for _,hint in ipairs(overlay:GetChildren()) do
                    if revealHint(hint,overlay,gui) then
                        tapReveal(overlay,hint,hud,gui)
                        return true
                    end
                end
            end
        end
        return overlayPresent
    end
    local function phase(p,seconds)
        summon.phase=p; summon.deadline=os.clock()+(seconds or 8)
        refresh()
    end
    local function tick()
        local hud,gui=roots()
        if not hud then
            if os.clock()>summon.deadline and summon.phase~="active" then stop("Game summon UI unavailable") end
            return
        end
        local roll=hud:FindFirstChild("Roll")
        local state,auto,nativeText=nativeState(roll,hud,gui)
        if summon.owned then
            if state=="active" then
                if summon.phase~="active" then summon.startEnabled=true; summon.retryAt=nil; phase("active") end
                say("Native Auto Summon running • "..(nativeText and nativeText:match("%((%d+)%)") or "0").." batches")
                return
            elseif summon.phase=="active" and state=="off" then
                -- Respect native stop (including no gems / user cancellation).
                summon.owned=false
                stop("Native Auto Summon stopped")
                return
            elseif summon.phase=="active" then
                return
            end
        end
        local now=os.clock()
        -- A locally armed summon never spends gems until Start is ON.
        -- Keep waiting indefinitely rather than timing out the armed menu.
        if summon.phase=="armedIdle" then
            if state=="off" then summon.owned=false; stop("Native Auto Summon cancelled"); return end
            if summon.startEnabled and state=="armed" then phase("pull")
            else return end
        end
        if summon.phase=="freeReady" then
            if summon.startEnabled then phase("arm") else return end
        end
        if summon.phase=="waitFree" or summon.phase=="freeManual" then
            -- A standard/normal free x10 does not arm the native loop.
            -- Claim it separately, advance its results, then arm the
            -- requested gem-based x10 after the free price disappears.
            local page=pageFor(roll,gui)
            local pull=page and find(page,gui,"Pull10")
            if pull and not isFree(pull) and state=="off" then
                summon.freeClaim=false
                summon.inputTicket=nil
                phase("arm")
            else
                local problem=newRollError(hud)
                local ticket=summon.inputTicket
                if problem or (ticket and ticket.done and not ticket.ok) or now>summon.deadline then
                    summon.phase="freeManual"
                    say("Claim the in-game FREE x10 manually; Auto Summon will continue after it.")
                end
                return
            end
        end
        if summon.phase=="waitStart" or summon.phase=="waitManual" then
            local confirm=hud:FindFirstChild("PityWarn")
            local yes=confirm and find(confirm,gui,"WarnYes","START AUTO")
            if yes then
                summon.deadline=now+15
                say("Confirm START AUTO in-game to begin")
                return
            end
            if state=="off" then summon.owned=false; stop("Native summon cancelled"); return end
            local problem=newRollError(hud)
            if problem then
                -- The generic ROLL FAILED message can mean an unknown
                -- response after a request. Retry only an explicit cooldown.
                if problem:find("TOO FAST",1,true)
                    and summon.attempts<2 and summon.phase=="waitStart" then
                    summon.retryAt=now+2.5
                    summon.deadline=now+12
                    say("Game cooldown; retrying in 2.5s...")
                else
                    summon.retryAt=nil
                    summon.phase="waitManual"
                    local ticket=summon.inputTicket
                    local detail=ticket and (" ["..ticket.route..", "..(ticket.activated and "Activated" or "not observed").."]") or ""
                    say(problem..detail..". Check game summon.")
                end
            end
            if summon.retryAt and now>=summon.retryAt then
                local page=pageFor(roll,gui)
                local tier=page and find(page,gui,"TierTab")
                local pull=page and find(page,gui,"Pull"..summon.count)
                local previous=summon.inputTicket
                if state=="armed" and pull and not isFree(pull)
                    and (not previous or previous.done)
                    and caption(tier):match("^LUCK:%s+"..string.upper(summon.luck).."%f[%W]") then
                    summon.retryAt=nil
                    summon.attempts=summon.attempts+1
                    summon.deadline=now+15
                    rememberToasts(hud)
                    local ticket=nativeRoll(pull,gui,summon.epoch)
                    say("Retrying native x"..summon.count.." ("..ticket.route..")...")
                end
            end
            if summon.retryAt and now>summon.deadline then summon.retryAt=nil end
            local ticket=summon.inputTicket
            if summon.phase=="waitStart" and not summon.retryAt then
                if ticket and ticket.done and not ticket.ok then
                    summon.phase="waitManual"
                    say("Input "..ticket.route.." failed: "..tostring(ticket.why)..". Check the in-game summon.")
                elseif now>summon.deadline then
                    summon.phase="waitManual"
                    say("No native roll confirmation ("..(ticket and ticket.route or "input").."). Check x"..summon.count.." in-game.")
                elseif ticket and ticket.activated then
                    say("x"..summon.count.." Activated ("..ticket.route.."); waiting for game...")
                elseif roll and roll:FindFirstChild("SummonPress") then
                    say("Native x"..summon.count.." request started; waiting for the game...")
                end
            end
            return
        end
        if now>summon.deadline then stop("Could not complete "..summon.phase.."; check the in-game summon menu."); return end
        if summon.phase=="opening" then
            if not roll or not visibleInGui(roll,gui) then
                if not summon.clicked then
                    local b=find(hud,gui,"Summon")
                    if b and fire(b,gui,summon.epoch) then summon.clicked=true end
                end
                say("Opening summon menu...")
                return
            end
            if state~="off" then
                if state~="unknown" then stop("Turn off the existing in-game Auto Summon first") end
                return
            end
            phase("banner")
        end
        if summon.phase=="banner" then
            if pageFor(roll,gui) then phase("luck")
            else
                local name=summon.banner=="standard" and "STANDARD" or "THE QUEEN'S HOUNDS"
                local b=find(roll,gui,nil,name)
                if b and not summon.bannerClicked then
                    summon.bannerClicked=fire(b,gui,summon.epoch)
                end
                say("Selecting "..name.."...")
                return
            end
        end
        if summon.phase=="luck" then
            local page=pageFor(roll,gui)
            if not page then stop("Selected banner is no longer available"); return end
            local tier=find(page,gui,"TierTab")
            local current=caption(tier)
            if current:match("^LUCK:%s+"..string.upper(summon.luck).."%f[%W]") then phase("arm")
            else
                local target=find(page,gui,"Tier_"..summon.luck)
                if target and not summon.luckClicked then summon.luckClicked=fire(target,gui,summon.epoch)
                elseif tier and not summon.tierOpened then summon.tierOpened=fire(tier,gui,summon.epoch) end
                say("Selecting "..string.upper(summon.luck).." luck...")
                return
            end
        end
        if summon.phase=="arm" then
            local page=pageFor(roll,gui)
            local pull=page and find(page,gui,"Pull"..summon.count)
            if not pull then return end
            if isFree(pull) then
                if not summon.startEnabled and state=="off" then
                    phase("freeReady")
                    say("FREE x10 ready. Turn on Start Summon to claim and begin.")
                    return
                end
                if state=="off" and not summon.freeClaim then
                    summon.freeClaim=true
                    rememberToasts(hud)
                    phase("waitFree",45)
                    say("Claiming native FREE x10 before Auto Summon...")
                    local ticket=nativeRoll(pull,gui,summon.epoch)
                    say("Claiming native FREE x10 ("..ticket.route..")...")
                else
                    stop("Claim the free x10 before starting Auto Summon.")
                end
                return
            end
            if state=="armed" and summon.owned then
                if summon.startEnabled then phase("pull")
                else
                    phase("armedIdle")
                    say("Native Auto Summon ready. Turn ON Start Summon.")
                    return
                end
            elseif state=="off" and not summon.owned and valid(auto,gui) then
                summon.owned=fire(auto,gui,summon.epoch)
                say("Enabling native Auto Summon...")
                return
            else return end
        end
        if summon.phase=="pull" then
            local page=pageFor(roll,gui)
            local tier=page and find(page,gui,"TierTab")
            local pull=page and find(page,gui,"Pull"..summon.count)
            if state~="armed" or not page or not caption(tier):match("^LUCK:%s+"..string.upper(summon.luck).."%f[%W]") then
                stop("Selected summon options changed; stopped")
                return
            end
            if pull then
                if isFree(pull) then stop("Free x10 became available. Enable Auto Summon again to claim it first."); return end
                summon.attempts=1
                rememberToasts(hud)
                phase("waitStart",15)
                local ticket=nativeRoll(pull,gui,summon.epoch)
                say("Starting native x"..summon.count.." ("..ticket.route..")...")
            end
        end
    end
    fastSwitch.Activated:Connect(function() summon.fast=not summon.fast; refresh() end)
    local function toggleSummon(startNow)
        if summon.enabled then stop(); return end
        if type(firesignal)~="function" then say("Native GUI input is unavailable in this executor"); return end
        local hud,gui=roots()
        if not hud then say("Game HUD unavailable"); return end
        if summon.inputTicket and not summon.inputTicket.done then say("Previous summon input is still pending"); return end
        local state=nativeState(hud:FindFirstChild("Roll"),hud,gui)
        local modal=hud:FindFirstChild("PityWarn")
        if modal and visibleInGui(modal,gui) then say("Close the in-game confirmation first"); return end
        if state=="active" or state=="armed" then say("Turn off the existing in-game Auto Summon first"); return end
        summon.epoch=summon.epoch+1
        summon.enabled=true; summon.startEnabled=startNow==true; summon.owned=false
        summon.clicked=false; summon.bannerClicked=false; summon.luckClicked=false; summon.tierOpened=false
        summon.freeClaim=false; summon.inputTicket=nil; summon.retryAt=nil; summon.attempts=0
        phase("opening")
        say("Opening summon menu...")
    end
    autoSwitch.Activated:Connect(function() toggleSummon(false) end)
    startSwitch.Activated:Connect(function()
        if summon.startEnabled then
            stop("Summon stopped")
        elseif not summon.enabled then
            say("Turn ON Auto Summon first")
        else
            summon.startEnabled=true
            refresh()
            say("Starting selected summon...")
        end
    end)
    replay.dashboardAdapters.summon={
        -- Dashboard ON retains the old one-click start behavior. Local
        -- Auto Summon alone only arms, so report enabled once Start is ON.
        read=function() return {enabled=summon.enabled and summon.startEnabled,banner=summon.banner,luck=summon.luck,count=summon.count,fast=summon.fast} end,
        apply=function(v)
            if type(v.enabled)~="boolean" or type(v.fast)~="boolean"
                or (v.banner~="standard" and v.banner~="queenshounds") or (v.luck~="normal" and v.luck~="gold" and v.luck~="diamond")
                or (v.count~=1 and v.count~=10 and v.count~=50) then return false,"invalid summon settings" end
            local changed=summon.banner~=v.banner or summon.luck~=v.luck or summon.count~=v.count
            if summon.enabled and (changed or not v.enabled) then stop() end
            summon.banner=v.banner; summon.luck=v.luck; summon.count=v.count; summon.fast=v.fast
            refresh()
            if v.enabled then
                if not summon.enabled then
                    toggleSummon(true)
                    if not summon.enabled then return false,label.Text end
                elseif not summon.startEnabled then
                    summon.startEnabled=true
                    refresh()
                end
            end
            return true
        end,
        activity=function() return summon.enabled and (summon.phase=="active" and "Summoning" or label.Text) or "OFF" end
    }
    refresh()
    task.spawn(function()
        while alive do
            if summon.enabled then
                local ok,err=pcall(tick)
                if not ok then warn("[ScoopHub] Summon: "..tostring(err)); stop("Summon control error") end
            end
            task.wait(summon.enabled and .08 or .4)
        end
    end)
    -- Separate from tick and any yielding roll request. Works on manual
    -- summons, a free claim, active auto, and a temporarily hidden Roll UI.
    task.spawn(function()
        local lastWarning=-math.huge
        while alive do
            local revealing=false
            if summon.fast then
                local ok,result=pcall(function()
                    local hud,gui=roots()
                    return hud and advanceCards(hud,gui) or false
                end)
                if ok then revealing=result==true
                elseif os.clock()-lastWarning>=5 then
                    lastWarning=os.clock()
                    warn("[ScoopHub] Fast card reveal: "..tostring(result))
                end
            else
                revealInput.overlay=nil; revealInput.hint=nil
            end
            task.wait(revealing and .025 or (summon.fast and .12 or .4))
        end
    end)
end

-- Private dashboard sync: fixed, validated settings only. No remote code execution.
do
    local adapters=replay.dashboardAdapters
    -- Setup_Account_Stats_Update.ps1 replaces this placeholder locally. Never publish
    -- the personalized script or include the dashboard admin password here.
    local AUTO_PAIR_KEY="44bc5d49165722993657cf0e8d0616d94765b3799b8bec33e9d5db5cb71f1717"
    local DASHBOARD_URL="https://scoophub-private-dashboard.scoophubapl.workers.dev"
    local cloud={url=DASHBOARD_URL,token="",registrationId="",autoNext=0,busy=false,revisions={},baseline={},pending={},generation=0,nextPoll=0,lastApply=0,
        socket=nil,pushConnecting=false,pushNext=0,wake=false,localCheck=0,retryAt=0,rejectedValues={},lastSyncEnd=0}
    local heartbeatSeconds=15
    local fallbackSeconds=10
    local storage="ScoopHubDashboard_"..tostring(player.UserId)..".json"
    local cloudTab=window:AddTab({Name="Dashboard",Order=40})
    cloudTab:_build()
    local h=146
    local pane=corner(new("Frame",{Name="DashboardPanel",Position=UDim2.fromOffset(12,8),
        Size=UDim2.new(1,-28,0,h),BackgroundColor3=theme.Panel,BackgroundTransparency=.12,
        BorderSizePixel=0,ClipsDescendants=true},cloudTab.Scroll),8)
    new("UIStroke",{Color=theme.Line,Thickness=1.1,Transparency=.42},pane)
    function cloudTab:_reflow()
        if not self.Scroll or not self.Scroll.Parent then return end
        self.Scroll.CanvasSize=UDim2.fromOffset(0,h+32)
        if self.CanvasEnd then self.CanvasEnd.Position=UDim2.fromOffset(0,h+31) end
    end
    cloudTab:_reflow()
    text(pane,"PRIVATE DASHBOARD",10,6,UDim2.new(1,-20,0,15),theme.Text)
    text(pane,"Automatically connects to your private dashboard.",12,31,UDim2.new(1,-24,0,18),theme.Muted)
    local retryBtn=button(pane,"RETRY CONNECTION",UDim2.fromOffset(12,58),UDim2.new(.5,-16,0,30),theme.RedDark)
    local syncBtn=button(pane,"SYNC NOW",UDim2.new(.5,4,0,58),UDim2.new(.5,-16,0,30),theme.RedDark)
    local lbl=text(pane,"Connecting automatically...",12,92,UDim2.new(1,-24,0,47),theme.Muted,Enum.Font.Gotham)
    lbl.TextWrapped=true
    local function say(message,ok)
        if not alive then return end
        lbl.Text=message
        lbl.TextColor3=ok and theme.Success or theme.Muted
        cloudTab:SetStatus(cloud.token~="" and (ok and (cloud.socket and "LIVE SYNC" or "SYNCED") or "PAIRED") or "NOT PAIRED",ok and true or nil)
    end
    local function validSecret(v) return type(v)=="string" and #v==64 and v:match("^[a-f0-9]+$")~=nil end
    local function registrationId()
        local id=(HttpService:GenerateGUID(false)..HttpService:GenerateGUID(false)):gsub("-",""):lower()
        assert(validSecret(id),"Invalid registration ID")
        return id
    end
    local function persist()
        if type(writefile)=="function" then
            local ok=pcall(function() writefile(storage,HttpService:JSONEncode({url=cloud.url,token=cloud.token,registrationId=cloud.registrationId})) end)
            return ok
        end
        return false
    end
    local function closeLive()
        local ws=cloud.socket; cloud.socket=nil
        if ws then pcall(function() ws:Close() end) end
    end
    local function reset()
        cloud.generation=cloud.generation+1
        closeLive()
        cloud.revisions={}; cloud.baseline={}; cloud.pending={}; cloud.rejectedValues={}
        cloud.nextPoll=0; cloud.lastApply=0; cloud.pushNext=0; cloud.pushConnecting=false
        cloud.wake=false; cloud.localCheck=0; cloud.retryAt=0; cloud.lastSyncEnd=0
    end
    -- Closing/re-executing the script closes the socket but preserves pairing.
    replay.stopDashboard=function() cloud.generation=cloud.generation+1; closeLive() end
    local function disconnect(message)
        reset()
        cloud.token=""; cloud.registrationId=""; cloud.autoNext=os.clock()+2
        if type(delfile)=="function" then pcall(delfile,storage) end
        -- Overwrite if deletion is unsupported. Do not retain a revoked token.
        if type(writefile)=="function" then pcall(function() writefile(storage,HttpService:JSONEncode({url=cloud.url,token=""})) end) end
        say(message or "Dashboard disconnected. Local game features continue.",false)
    end
    local function httpCall(path,payload,token,origin)
        local request=requestFunction()
        if type(request)~="function" then return nil,0,"HTTP requests unavailable in this executor" end
        local headers={["Content-Type"]="application/json",["Accept"]="application/json"}
        if token and token~="" then headers.Authorization="Bearer "..token end
        local ok,result=pcall(request,{Url=origin..path,Method="POST",Headers=headers,Body=HttpService:JSONEncode(payload),FollowRedirects=false})
        if not ok or type(result)~="table" then return nil,0,"Connection failed" end
        local statusCode=tonumber(result.StatusCode or result.Status or result.status_code) or 0
        local success,decoded=pcall(HttpService.JSONDecode,HttpService,result.Body or "")
        if not success or type(decoded)~="table" then return nil,statusCode,"Invalid dashboard response" end
        if statusCode<200 or statusCode>=300 then return nil,statusCode,tostring(decoded.error or "Request rejected") end
        return decoded,statusCode
    end
    local function equal(a,b)
        if type(a)~="table" or type(b)~="table" then return false end
        for k,v in pairs(a) do if b[k]~=v then return false end end
        for k,v in pairs(b) do if a[k]~=v then return false end end
        return true
    end
    local function changesNow()
        local changes={}
        for section,adapter in pairs(adapters) do
            if not cloud.pending[section] and not (adapter.blocked and adapter.blocked()) then
                local current=adapter.read()
                if (not cloud.revisions[section] or not equal(current,cloud.baseline[section]))
                    and not equal(current,cloud.rejectedValues[section]) then
                    changes[section]={revision=cloud.revisions[section] or 0,value=current}
                end
            end
        end
        return changes
    end
    local function liveLabel()
        return cloud.socket and "Live sync • connected" or "Connected • polling fallback"
    end
    local function applyPending()
        local count=0; local reason=""
        for section,target in pairs(cloud.pending) do
            local adapter=adapters[section]
            if adapter then
                local ok,accepted,why=pcall(adapter.apply,target)
                if ok and accepted then
                    cloud.baseline[section]=adapter.read()
                    cloud.pending[section]=nil
                else
                    count=count+1; reason=section..": "..tostring(ok and why or "apply error")
                end
            end
        end
        return count,reason
    end
    -- Read only the current client's loaded data, like the game's BAG header.
    -- Module loading happens off the synchronization path; never initialize or
    -- mutate PlayerData, request extra game remotes, or wait for an inventory.
    local statsSource,statsLoading,statsRetryAt=nil,false,0
    local function validStat(value)
        return type(value)=="number" and value>=0 and value<=9007199254740991
            and value==math.floor(value)
    end
    local function readAccountStats()
        if not statsSource then
            if not statsLoading and os.clock()>=statsRetryAt then
                statsLoading=true
                task.spawn(function()
                    local ok,value=pcall(function()
                        local client=RS:FindFirstChild("Client")
                        local module=client and client:FindFirstChild("PlayerData")
                        if module and module:IsA("ModuleScript") then return require(module) end
                    end)
                    if ok and type(value)=="table" and type(value.IsLoaded)=="function"
                        and type(value.Get)=="function" then statsSource=value end
                    statsLoading=false; statsRetryAt=os.clock()+10
                end)
            end
            if not statsSource then return nil end
        end
        local ok,data=pcall(function()
            if statsSource.IsLoaded() then return statsSource.Get() end
        end)
        if not ok or type(data)~="table" then return nil end
        local stats={}
        if validStat(data.gems) then stats.gems=data.gems end
        -- Gear.Base.BagCount counts every entry in data.gear (including
        -- equipped gear). Meta.BagCap includes passes and crown perks.
        if type(data.gear)=="table" then
            local bagOk,used,capacity=pcall(function()
                local count=0
                for _ in pairs(data.gear) do count=count+1 end
                return count,Meta.BagCap(data)
            end)
            if bagOk and validStat(used) and validStat(capacity) and capacity>0 then
                stats.bagUsed=used; stats.bagCapacity=capacity
            end
        end
        if next(stats) then return stats end
        return nil
    end
    local function activity()
        local result={}
        for key,adapter in pairs(adapters) do
            local ok,value=pcall(adapter.activity)
            result[key]=ok and tostring(value):sub(1,160) or "Unavailable"
        end
        local p=0; for _ in pairs(cloud.pending) do p=p+1 end
        result.sync=p>0 and "Pending game settings" or "Synced"
        local statsOk,stats=pcall(readAccountStats)
        if statsOk and stats then result.stats=stats end
        -- Report the current instance identity for the private dashboard's
        -- same-server grouping. Never send a private server access code.
        local serverOk,job,place=pcall(function() return game.JobId,tostring(game.PlaceId) end)
        if serverOk and type(job)=="string" and #job==36 and job:match("^[%x%-]+$")
            and type(place)=="string" and place:match("^%d+$") and place~="0" then
            result.serverJobId=job:lower()
            result.serverPlaceId=place
        end
        -- Upload only current server usernames to the paired owner's private
        -- dashboard. The existing Players service already supplies these
        -- names for the in-game picker; no additional profile lookups.
        local ok,players=pcall(function() return Players:GetPlayers() end)
        if ok and type(players)=="table" then
            local names,seen={},{}
            for _,other in ipairs(players) do
                local name=other.Name
                if type(name)=="string" and #name<=20 and name:match("^[%w_]+$") and not seen[string.lower(name)] then
                    names[#names+1]=name; seen[string.lower(name)]=true
                    if #names>=100 then break end
                end
            end
            table.sort(names,function(a,b) return string.lower(a)<string.lower(b) end)
            result.serverPlayers=names
        end
        return result
    end
    local function sync()
        if cloud.token=="" or not alive then return end
        if cloud.busy then cloud.wake=true; return end
        cloud.busy=true; cloud.wake=false
        local generation=cloud.generation
        local succeeded=false
        local ok=pcall(function()
            local changes=changesNow()
            local data,statusCode,why=httpCall("/api/sync",{userId=tostring(player.UserId),username=player.Name,
                version="V1.45",changes=changes,activity=activity()},cloud.token,cloud.url)
            if not alive or generation~=cloud.generation then return end
            if not data then
                if statusCode==401 or statusCode==403 then disconnect("Device access ended. Re-pair from the website to reconnect.")
                else say("Sync unavailable: "..tostring(why)..". Retrying...",false) end
                return
            end
            if type(data.settings)~="table" then say("Invalid dashboard response",false); return end
            succeeded=true
            -- Each section has an independent revision. A concurrent remote
            -- edit wins only that section; other local edits remain intact.
            local warnings={}
            for section,adapter in pairs(adapters) do
                local record=data.settings[section]
                if type(record)=="table" and type(record.value)=="table" and type(record.revision)=="number" then
                    local old=cloud.revisions[section]
                    if old~=record.revision then
                        cloud.revisions[section]=record.revision
                        cloud.rejectedValues[section]=nil
                        local sent=changes[section]
                        if sent and data.accepted and data.accepted[section] and equal(sent.value,record.value) then
                            cloud.baseline[section]=sent.value
                        else
                            cloud.pending[section]=record.value
                        end
                    end
                end
                local reject=data.rejected and data.rejected[section]
                if reject and reject~="conflict" then
                    if changes[section] then cloud.rejectedValues[section]=changes[section].value end
                    warnings[#warnings+1]=section..": "..tostring(reject)
                end
            end
            local count,reason=applyPending()
            if count>0 then say("Waiting to apply "..reason,false)
            elseif #warnings>0 then say(table.concat(warnings,"; "),false)
            else say(liveLabel(),true) end
        end)
        cloud.busy=false
        if generation==cloud.generation then
            cloud.lastSyncEnd=os.clock()
            cloud.retryAt=succeeded and 0 or os.clock()+3
            cloud.nextPoll=os.clock()+(cloud.socket and heartbeatSeconds or fallbackSeconds)
            if not ok and alive then say("Sync error; local controls remain available",false) end
        end
    end
    local function startLive()
        if not alive or cloud.token=="" or cloud.socket or cloud.pushConnecting or os.clock()<cloud.pushNext then return end
        local lib=WebSocket or websocket or (syn and syn.websocket)
        local found,connect=pcall(function() return lib and (lib.connect or lib.new) end)
        if not found or type(connect)~="function" then cloud.pushNext=os.clock()+45; return end
        cloud.pushConnecting=true
        local generation=cloud.generation
        local token,url=cloud.token,cloud.url
        task.spawn(function()
            local ws
            local ok=pcall(function()
                local data,statusCode=httpCall("/api/push-ticket",{},token,url)
                if not alive or cloud.generation~=generation then return end
                if not data then
                    if statusCode==401 or statusCode==403 then disconnect("Device access ended. Re-pair from the website to reconnect.") end
                    return
                end
                local ticket=data.ticket
                assert(type(ticket)=="string" and #ticket<200 and ticket:match("^[%w%.]+$"),"Invalid live ticket")
                -- Never put the long-lived device token in the WebSocket URL.
                ws=connect((url:gsub("^https://","wss://")).."/api/push?ticket="..ticket)
                if not alive or cloud.generation~=generation then return end
                assert(ws and ws.OnMessage and ws.OnClose,"WebSocket events unavailable")
                cloud.socket=ws
                ws.OnMessage:Connect(function(message)
                    if not alive or cloud.generation~=generation or cloud.socket~=ws then return end
                    if type(message)~="string" or #message>200 then return end
                    local decoded,event=pcall(HttpService.JSONDecode,HttpService,message)
                    if decoded and type(event)=="table" and event.type=="sync" then
                        -- Run authenticated HTTP sync; no remote code/config on socket.
                        cloud.wake=true
                    end
                end)
                ws.OnClose:Connect(function()
                    if cloud.generation~=generation or cloud.socket~=ws then return end
                    cloud.socket=nil; cloud.pushNext=os.clock()+5; cloud.wake=true
                    say("Live connection closed • reconnecting",false)
                end)
                cloud.wake=true -- reconcile any settings saved during connection setup
            end)
            if not alive or cloud.generation~=generation then
                if ws then pcall(function() ws:Close() end) end
                return
            end
            cloud.pushConnecting=false
            if not ok or not cloud.socket then
                if cloud.socket==ws then closeLive()
                elseif ws then pcall(function() ws:Close() end) end
                cloud.pushNext=os.clock()+15
            else
                say("Live sync • connected",true)
            end
        end)
    end
    local function autoPair()
        if not alive or cloud.busy or cloud.token~="" or os.clock()<cloud.autoNext then return end
        if not validSecret(AUTO_PAIR_KEY) then
            cloud.autoNext=os.clock()+60
            say("Use the personalized script generated by Update_Private_Script.ps1. Saved connections still work.",false)
            return
        end
        if not validSecret(cloud.registrationId) then
            local ok,id=pcall(registrationId)
            if not ok then cloud.autoNext=os.clock()+30; say("Unable to generate a registration ID",false); return end
            cloud.registrationId=id
            persist() -- Keep the request ID across retries, including a lost response.
        end
        cloud.busy=true
        say("Connecting account automatically...",false)
        local generation=cloud.generation
        task.spawn(function()
            local ok,data,statusCode,why=pcall(httpCall,"/api/auto-pair",{
                registrationId=cloud.registrationId,userId=tostring(player.UserId),
                username=player.Name,displayName=player.DisplayName,version="V1.45"
            },AUTO_PAIR_KEY,DASHBOARD_URL)
            cloud.busy=false
            if not alive or generation~=cloud.generation then return end
            if not ok or type(data)~="table" or data.userId~=tostring(player.UserId) or not validSecret(data.token) then
                cloud.autoNext=os.clock()+(statusCode==409 and 15 or statusCode==401 and 60 or 5)
                say(ok and tostring(why or "Auto-pair unavailable; retrying...") or "Connection unavailable; retrying...",false)
                return
            end
            cloud.token=data.token
            reset()
            local saved=persist()
            say(saved and "Paired automatically. Syncing..." or "Paired for this session. Executor storage unavailable.",false)
            sync()
        end)
    end
    retryBtn.Activated:Connect(function()
        if cloud.busy then return end
        if cloud.token=="" then
            cloud.autoNext=0
            autoPair()
        else
            cloud.retryAt=0; cloud.pushNext=0; cloud.wake=true
        end
    end)
    syncBtn.Activated:Connect(function()
        if cloud.token=="" then cloud.autoNext=0; autoPair(); return end
        cloud.rejectedValues={}; cloud.retryAt=0
        task.spawn(sync)
    end)
    if type(readfile)=="function" then
        local ok,data=pcall(function() return HttpService:JSONDecode(readfile(storage)) end)
        if ok and type(data)=="table" and data.url==DASHBOARD_URL then
            if validSecret(data.registrationId) then cloud.registrationId=data.registrationId end
            if validSecret(data.token) then
                cloud.token=data.token
                say("Restoring saved connection...",false)
            end
        end
    end
    task.spawn(function()
        while alive do
            if cloud.token~="" then
                local now=os.clock()
                if not cloud.socket and not cloud.pushConnecting and now>=cloud.pushNext then startLive() end
                if not cloud.busy then
                    if now>=cloud.localCheck then
                        cloud.localCheck=now+.25
                        -- Inspect GUI values locally. Submit only actual changes,
                        -- not HTTP requests on every timer tick.
                        if next(changesNow()) then cloud.wake=true end
                    end
                    if now>=cloud.retryAt and (now>=cloud.nextPoll or (cloud.wake and now-cloud.lastSyncEnd>=.2)) then
                        sync()
                    elseif next(cloud.pending) and now-cloud.lastApply>=.75 then
                        cloud.lastApply=now
                        local count,reason=applyPending()
                        if count>0 then say("Waiting to apply "..reason,false)
                        else say(liveLabel(),true) end
                    end
                end
            elseif not cloud.busy then
                autoPair()
            end
            task.wait(.10)
        end
        closeLive()
    end)
end

window:SelectTab("Webhook")
connection = battle.OnClientEvent:Connect(function(eventName, result)
    if not alive or type(result) ~= "table" then return end
    if eventName ~= "raidend" then
        if normalBattleListener and (eventName == "state" or eventName == "wave") then
            normalBattleListener(eventName, result)
        end
        return
    end
    onReplayResult(result)
    if normalResultListener then normalResultListener(result) end
    if not enabled or result.result ~= "win" then return end
    local ok = pcall(function()
        handleGear(result.item)
        handleGear(result.secret)
    end)
    if not ok then status("Gear detection error", false) end
end)

-- Automatic supplemental AFK input through VirtualInputManager.
-- This is a restricted internal Roblox service; an executor may or may
-- not expose SendKeyEvent. No identity changes or forced window focus.
-- The library's existing startup Anti-AFK remains enabled.
do
    local managerOk, manager = pcall(function() return game:GetService("VirtualInputManager") end)
    local inputOk, input = pcall(function() return game:GetService("UserInputService") end)
    if managerOk and manager and inputOk and input then
        task.spawn(function()
            local warned = false
            while alive do
                task.wait(60)
                if not alive then break end
                local checked, safe = pcall(function()
                    return input:GetFocusedTextBox() == nil and not input:IsKeyDown(Enum.KeyCode.Space)
                end)
                if checked and safe then
                    local pressed, pressWhy = pcall(function()
                        manager:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
                    end)
                    if pressed then
                        task.wait(0.05)
                        -- Release even if the script was closed during the
                        -- tap. Never leave a simulated key held down.
                        local released, releaseWhy = pcall(function()
                            manager:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
                        end)
                        if not released then
                            -- One best-effort release, then stop this worker
                            -- rather than repeatedly pressing a stuck key.
                            local retry = pcall(function()
                                manager:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
                            end)
                            if not retry then
                                warn("[ScoopHub] VirtualInputManager Space release failed: " .. tostring(releaseWhy))
                                break
                            end
                        end
                    elseif not warned then
                        warned = true
                        warn("[ScoopHub] VirtualInputManager Space tap unavailable: " .. tostring(pressWhy))
                    end
                end
            end
        end)
    else
        warn("[ScoopHub] VirtualInputManager Space tap skipped: input services unavailable")
    end
end
