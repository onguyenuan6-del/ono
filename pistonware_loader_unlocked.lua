local PUBLIC_BUILD = true

--[[ Builds the error buffer: a ring of the last 512 log entries, published as
getgenv().pistonware.buffer and dumped to pistonware/errors/<time>-<session>.txt when an error is
recorded. Every text goes through safeText, which redacts script keys. It prints to the console only
in developer mode.

Automatic dumps are spaced at least autoDumpInterval (5 s) apart, because each one rewrites the
whole file from every entry; one that comes sooner is delayed until the gap has passed, not dropped,
so the file still ends up holding every error. Explicit dump() and raise() calls are never held
back. Each entry is formatted once when it is recorded, and a dump writes that text back out. ]]
local function installPistonwareBuffer(developerMode)
	local nativePrint, nativeWarn, nativeError = print, warn, error
	local capacity = 512
	local entries = {}
	local head, count, dropped = 1, 0, 0
	local dumping, dumpScheduled, pendingDump = false, false, false
	local filesystemReady = false
	local buffer = {}

	pcall(function()
		filesystemReady = type(isfolder) == 'function' and isfolder('pistonware') and true or false
	end)

	local function timestamp(pathSafe)
		local value
		pcall(function()
			value = os.date(pathSafe and '!%Y%m%dT%H%M%SZ' or '!%Y-%m-%dT%H:%M:%SZ')
		end)
		return value or tostring(os.time())
	end

	local session = tostring(os.time())..'-'..tostring(math.floor(os.clock() * 1000))
	pcall(function()
		local guid = game:GetService('HttpService'):GenerateGUID(false)
		if type(guid) == 'string' and guid ~= '' then session = guid end
	end)
	local sessionFile = session:gsub('[^%w%-]', ''):sub(1, 16)
	local dumpPath = 'pistonware/errors/'..timestamp(true)..'-'..sessionFile..'.txt'

	local function safeText(value, limit)
		local text = tostring(value or '')
		text = text:gsub('[\r\n]+', ' ')
		text = text:gsub('([Ss]cript[_%s]*[Kk]ey%s*[:=]%s*)[^%s,;]+', '%1<redacted>')
		text = text:gsub('([?&][Kk]ey=)[^&%s]+', '%1<redacted>')
		limit = limit or 1200
		if #text > limit then text = text:sub(1, limit - 3)..'...' end
		return text
	end

	local function copyDetails(details)
		local result = {}
		if type(details) == 'table' then
			for key, value in pairs(details) do
				if type(value) ~= 'table' and type(value) ~= 'function' then
					result[safeText(key, 80)] = safeText(value, 3000)
				end
			end
		end
		return result
	end

	local function formatEntry(entry)
		local parts = {}
		for key, value in pairs(entry.details) do
			table.insert(parts, tostring(key)..'='..tostring(value))
		end
		table.sort(parts)
		local line = ('[%s] [pistonware] [%s] [%s] %s'):format(
			entry.timestamp,
			entry.level:upper(),
			entry.event,
			entry.message
		)
		if #parts > 0 then line = line..' '..table.concat(parts, ' ') end
		return line
	end

	local function orderedEntries()
		local result = {}
		for offset = 0, count - 1 do
			result[#result + 1] = entries[((head + offset - 1) % capacity) + 1]
		end
		return result
	end

	local autoDumpInterval = 5
	local lastAutoDump

	local function requestDump()
		pendingDump = true
		if not filesystemReady or dumping or dumpScheduled then return end
		dumpScheduled = true
		local function flush()
			dumpScheduled = false
			lastAutoDump = os.clock()
			buffer.dump('automatic error')
		end
		local holdFor = lastAutoDump and lastAutoDump + autoDumpInterval - os.clock() or 0
		if holdFor > 0 and task and type(task.delay) == 'function' then
			task.delay(holdFor, flush)
		elseif task and type(task.defer) == 'function' then
			task.defer(flush)
		else
			flush()
		end
	end

	local function record(level, event, message, details)
		local entry = {
			timestamp = timestamp(false),
			level = safeText(level, 20):lower(),
			event = safeText(event, 160),
			message = safeText(message, 1600),
			details = copyDetails(details)
		}
		if count < capacity then
			entries[((head + count - 1) % capacity) + 1] = entry
			count += 1
		else
			entries[head] = entry
			head = (head % capacity) + 1
			dropped += 1
		end

		local line = formatEntry(entry)
		entry.line = line
		if developerMode then
			if entry.level == 'warn' or entry.level == 'error' or entry.level == 'fatal' then
				pcall(nativeWarn, line)
			else
				pcall(nativePrint, line)
			end
		end
		if entry.level == 'error' or entry.level == 'fatal' then requestDump() end
		return line
	end

	function buffer.log(event, message, details)
		return record('info', event, message, details)
	end

	function buffer.print(event, message, details)
		return record('info', event, message, details)
	end

	function buffer.warn(event, message, details)
		return record('warn', event, message, details)
	end

	function buffer.error(event, message, details)
		return record('error', event, message, details)
	end

	function buffer.raise(event, message, details, level)
		record('error', event, message, details)
		buffer.dump('raised error')
		return nativeError(message, (tonumber(level) or 1) + 1)
	end

	function buffer.guard(stage, fatal, callback, ...)
		local args = table.pack(...)
		local result = table.pack(xpcall(function()
			return callback(table.unpack(args, 1, args.n))
		end, function(err)
			local trace
			pcall(function()
				trace = debug and type(debug.traceback) == 'function' and debug.traceback(tostring(err), 2)
			end)
			return trace or tostring(err)
		end))
		if not result[1] then
			record(fatal and 'fatal' or 'error', stage, result[2], {traceback = result[2]})
		end
		return table.unpack(result, 1, result.n)
	end

	function buffer.snapshot()
		local snapshot = {}
		for index, entry in ipairs(orderedEntries()) do
			snapshot[index] = {
				timestamp = entry.timestamp,
				level = entry.level,
				event = entry.event,
				message = entry.message,
				details = copyDetails(entry.details)
			}
		end
		return snapshot, dropped
	end

	function buffer.dump(reason)
		if dumping then return false, 'a buffer dump is already running', count end
		if not filesystemReady then
			pendingDump = true
			return false, 'the pistonware filesystem is not ready', count
		end
		if type(writefile) ~= 'function' then return false, 'writefile is unavailable', count end
		pendingDump = false
		dumping = true
		local ok, result = pcall(function()
			if type(isfolder) == 'function' and type(makefolder) == 'function' then
				if not isfolder('pistonware/errors') then makefolder('pistonware/errors') end
			end
			local release = type(shared.PistonwareRelease) == 'table' and shared.PistonwareRelease or {}
			local lines = {
				'Pistonware error buffer',
				'session='..session,
				'dumped='..timestamp(false),
				'reason='..safeText(reason or 'manual', 240),
				'channel='..safeText(release.channel or 'unknown', 80),
				'version='..safeText(release.version or 'unknown', 160),
				'placeId='..safeText(game and game.PlaceId or 0, 40),
				'entries='..tostring(count),
				'dropped='..tostring(dropped),
				''
			}
			for _, entry in ipairs(orderedEntries()) do
				lines[#lines + 1] = entry.line
			end
			writefile(dumpPath, table.concat(lines, '\n')..'\n')
			return dumpPath
		end)
		dumping = false
		if ok then
			if pendingDump then requestDump() end
			return true, result, count
		end
		pendingDump = true
		return false, tostring(result), count
	end

	local function markFilesystemReady()
		filesystemReady = true
		if pendingDump then requestDump() end
	end

	pcall(function()
		local env = type(getgenv) == 'function' and getgenv() or nil
		if type(env) ~= 'table' then return end
		local namespace = env.pistonware
		if type(namespace) ~= 'table' then
			namespace = {}
			env.pistonware = namespace
		end
		namespace.buffer = buffer
	end)

	return buffer, markFilesystemReady
end

local pistonwareBuffer, markPistonwareBufferFilesystemReady = installPistonwareBuffer(false)

local VERSION_SCHEMA = 1
local CHANNELS = {
	main = {branch = 'main', label = 'stable'},
	beta = {branch = 'beta', label = 'beta'},
	nightly = {branch = 'nightly', label = 'nightly'}
}

local function configuredValue(name)
	local value
	pcall(function()
		local env = type(getgenv) == 'function' and getgenv() or nil
		if type(env) == 'table' then
			value = env[name]
		end
	end)
	if value == nil then
		pcall(function()
			value = shared[name]
		end)
	end
	return value
end

local requestedChannel = configuredValue('PistonwareChannel')
if type(requestedChannel) ~= 'string' then
	requestedChannel = 'main'
end
requestedChannel = requestedChannel:lower():gsub('^%s*(.-)%s*$', '%1')
local channelSpec = CHANNELS[requestedChannel]
local invalidChannel = channelSpec == nil
channelSpec = channelSpec or CHANNELS.main

local release = {
	schema = VERSION_SCHEMA,
	channel = channelSpec.branch == requestedChannel and requestedChannel or 'main',
	branch = channelSpec.branch,
	label = channelSpec.label,
	sourceRef = channelSpec.branch,
	requestedChannel = requestedChannel,
	cacheReady = false,
	resolved = false
}

local function safeText(value, limit)
	local text = tostring(value or '')
	text = text:gsub('[\r\n]+', ' ')
	text = text:gsub('([Ss]cript[_%s]*[Kk]ey%s*[:=]%s*)[^%s,;]+', '%1<redacted>')
	text = text:gsub('([?&][Kk]ey=)[^&%s]+', '%1<redacted>')
	limit = limit or 900
	if #text > limit then
		text = text:sub(1, limit - 3)..'...'
	end
	return text
end

local function jsonEncode(value)
	local ok, encoded = pcall(function()
		return game:GetService('HttpService'):JSONEncode(value)
	end)
	if ok and type(encoded) == 'string' then
		return encoded
	end
	local text = safeText(value, 1800)
	text = text:gsub('\\', '\\\\'):gsub('"', '\\"')
	return '"'..text..'"'
end

local trimmedLogs = {}
local function appendText(path, text)
	if type(appendfile) == 'function' then
		if not trimmedLogs[path] and type(readfile) == 'function' and type(writefile) == 'function' then
			trimmedLogs[path] = true
			pcall(function()
				local body = readfile(path)
				if type(body) == 'string' and #body > 262144 then
					writefile(path, body:sub(-131072))
				end
			end)
		end
		local ok = pcall(appendfile, path, text)
		if ok then return true end
	end
	if type(writefile) ~= 'function' then return false end
	local previous = ''
	if type(readfile) == 'function' then
		pcall(function()
			local body = readfile(path)
			if type(body) == 'string' then previous = body end
		end)
	end
	if #previous > 262144 then
		previous = previous:sub(-131072)
	end
	return pcall(writefile, path, previous..text)
end

local heldLogText, heldLogOrder = {}, {}
local holdingLogs = true

local function writeLogText(path, text)
	if not holdingLogs then
		appendText(path, text)
		return
	end
	local held = heldLogText[path]
	if not held then
		held = {}
		heldLogText[path] = held
		table.insert(heldLogOrder, path)
	end
	table.insert(held, text)
end

local function flushLogs()
	if #heldLogOrder == 0 then return end
	local order, held = heldLogOrder, heldLogText
	heldLogText, heldLogOrder = {}, {}
	for _, path in order do
		appendText(path, table.concat(held[path]))
	end
end

local function stopHoldingLogs()
	holdingLogs = false
	flushLogs()
end

local function placeId()
	local value
	pcall(function() value = tonumber(game.PlaceId) end)
	return value or 0
end

local function sessionId()
	local guid
	pcall(function()
		guid = game:GetService('HttpService'):GenerateGUID(false)
	end)
	return type(guid) == 'string' and guid or (tostring(os.time())..'-'..tostring(math.floor(os.clock() * 1000)))
end

local function timestamp()
	local value
	pcall(function() value = os.date('!%Y-%m-%dT%H:%M:%SZ') end)
	return value or tostring(os.time())
end

local loaderSession = sessionId()
local logFiles = {'pistonware_loader.log'}
local logFileSet = {['pistonware_loader.log'] = true}
local telemetryFiles = {'pistonware_loader_telemetry.jsonl'}
local telemetryFileSet = {['pistonware_loader_telemetry.jsonl'] = true}

local function addFile(files, seen, path)
	if type(path) ~= 'string' or path == '' or seen[path] then return end
	seen[path] = true
	table.insert(files, path)
end

local logToConsole = shared.PistonwareDeveloper and true or false

local Logger = {}
Logger.__index = Logger

function Logger:addFile(path)
	addFile(logFiles, logFileSet, path)
end

function Logger:bindConsole(console)
	self.console = console
	if self.lastLine then
		pcall(function() console:SetLine(self.lastLine) end)
	end
end

function Logger:emit(level, event, message, details)
	local parts = {}
	if type(details) == 'table' then
		for key, value in pairs(details) do
			if type(value) ~= 'table' and type(value) ~= 'function' then
				table.insert(parts, tostring(key)..'='..safeText(value, 240))
			end
		end
		table.sort(parts)
	end
	local line = ('[%s] [pistonware] [%s] [%s] %s'):format(timestamp(), level:upper(), event, safeText(message, 1200))
	if #parts > 0 then line = line..' '..table.concat(parts, ' ') end
	self.lastLine = line
	for _, path in ipairs(logFiles) do
		writeLogText(path, line..'\n')
	end
	if level ~= 'info' then flushLogs() end
	if self.console then
		pcall(function() self.console:SetLine(line) end)
	end
	if level == 'error' then
		pistonwareBuffer.error(event, message, details)
	elseif level == 'warn' then
		pistonwareBuffer.warn(event, message, details)
	else
		pistonwareBuffer.log(event, message, details)
	end
	return line
end

function Logger:info(event, message, details)
	return self:emit('info', event, message, details)
end

function Logger:warn(event, message, details)
	return self:emit('warn', event, message, details)
end

function Logger:error(event, message, details)
	return self:emit('error', event, message, details)
end

local logger = setmetatable({}, Logger)

local Telemetry = {}
Telemetry.__index = Telemetry

local function telemetryValue(value)
	if type(value) == 'string' then return safeText(value, 3000) end
	if type(value) == 'number' or type(value) == 'boolean' then return value end
	return safeText(value, 3000)
end

function Telemetry:addFile(path)
	addFile(telemetryFiles, telemetryFileSet, path)
end

function Telemetry:report(event, message, details)
	local payload = {
		schema = VERSION_SCHEMA,
		event = event,
		message = safeText(message, 1600),
		session = loaderSession,
		channel = release.channel,
		branch = release.branch,
		version = release.version,
		placeId = placeId(),
		at = os.clock()
	}
	if type(details) == 'table' then
		for key, value in pairs(details) do
			if type(value) ~= 'table' and type(value) ~= 'function' then
				payload[key] = telemetryValue(value)
			end
		end
	end
	local encoded = jsonEncode(payload)
	for _, path in ipairs(telemetryFiles) do
		writeLogText(path, encoded..'\n')
	end
	flushLogs()

	local endpoint = self.endpoint
	local requestFn = self.requestFn
	if endpoint and requestFn then
		pcall(requestFn, {
			Url = endpoint,
			Method = 'POST',
			Headers = {['Content-Type'] = 'application/json'},
			Body = encoded
		})
	end
	return payload
end

local telemetry = setmetatable({}, Telemetry)
local configuredTelemetryEndpoint = configuredValue('PistonwareTelemetryEndpoint') or configuredValue('PistonwareTelemetryUrl')
if type(configuredTelemetryEndpoint) == 'string' and configuredTelemetryEndpoint:match('^https://') then
	telemetry.endpoint = configuredTelemetryEndpoint
end

pcall(function()
	local candidates = {
		request,
		http_request,
		httprequest,
		type(syn) == 'table' and syn.request or nil,
		type(http) == 'table' and http.request or nil
	}
	for index = 1, 5 do
		local candidate = candidates[index]
		if type(candidate) == 'function' then
			telemetry.requestFn = candidate
			break
		end
	end
end)

local function reportError(stage, err, trace, fatal)
	local message = safeText(err, 1600)
	logger:error('loader.error', message, {stage = stage, channel = release.channel})
	telemetry:report('loader_error', message, {
		stage = stage,
		fatal = fatal == true,
		traceback = trace and safeText(trace, 3000) or nil
	})
	return message
end

local loaderStopped = false
local function stopExecution(console, stage, err, trace, display)
	if loaderStopped then return false end
	loaderStopped = true
	local message = reportError(stage, err, trace, true)
	stopHoldingLogs()
	shared.PistonwareLoaderBoot = nil
	shared.slinkyreload = nil
	if console then
		pcall(function() console:Fail(display or ('Loader stopped: '..message)) end)
		pcall(function() console:Halt() end)
	end
	return false
end

local function errorTrace(err)
	local traceback
	pcall(function()
		if debug and type(debug.traceback) == 'function' then
			traceback = debug.traceback(tostring(err), 2)
		end
	end)
	return traceback or tostring(err)
end

logger:info('loader.start', 'loader started', {
	channel = release.channel,
	branch = release.branch,
	session = loaderSession
})
if invalidChannel then
	logger:warn('version.channel', 'unknown channel; using main', {requested = requestedChannel})
end

if PUBLIC_BUILD then
	shared.PistonwareDeveloper = nil
	pcall(function()
		if getmetatable(shared) ~= nil then return end
		setmetatable(shared, {
			__newindex = function(self, key, value)
				if key == 'PistonwareDeveloper' then return end
				rawset(self, key, value)
			end
		})
	end)
end

local isDeveloper = (not PUBLIC_BUILD) and shared.PistonwareDeveloper and true or false

local phaseClock = os.clock()
local function phase(name)
	local now = os.clock()
	local elapsed = now - phaseClock
	logger:info('boot.phase', name..' completed', {seconds = ('%.2f'):format(elapsed)})
	if isDeveloper then pistonwareBuffer.print('boot.phase', name..' completed', {seconds = ('%.2f'):format(elapsed)}) end
	phaseClock = now
	flushLogs()
end

if shared.PistonwareLoaderBoot and not shared.PistonwareKeyPrompt and os.clock() - shared.PistonwareLoaderBoot < 180 then
	logger:warn('loader.duplicate', 'loader is already running; ignoring duplicate execution')
	return
end
shared.PistonwareLoaderBoot = os.clock()
local bootStamp = shared.PistonwareLoaderBoot

local isfile = isfile or function(file)
	local suc, res = pcall(function()
		return readfile(file)
	end)
	return suc and res ~= nil and res ~= ''
end
local cloneref = cloneref or function(ref)
	return ref
end
local delfile = delfile or function(file)
	writefile(file, '')
end

local setclipboard = setclipboard or toclipboard or (Clipboard and Clipboard.set)

local SCRIPT_ID   = 'bcf715c699489c7457e00e5323c2399b'
local LOOTLABS_URL = 'https://ads.luarmor.net/get_key?for=Pistonware_LootLabs-xnpnovpEljPO'
local WORKINK_URL = 'https://ads.luarmor.net/get_key?for=Pistonware_Workink-cjPVCqOPPBCJ'
local KEY_FILE    = 'pistonwarekey.json'
local RELEASE_FILE = 'pistonware_release.json'
local HELP_URL    = 'https://discord.gg/pistonware'

local function sourceRef(ref)
	return ref or release.sourceRef or release.branch
end

local function projectRawUrl(path, ref)
	path = tostring(path or ''):gsub('^/', '')
	return 'https://raw.githubusercontent.com/themagicpiston/pistonware/'..sourceRef(ref)..'/'..path
end

local function protectedRawUrl(ref)
	return 'https://gitlab.com/pistonware/pistonware/-/raw/'..(ref or release.branch)..'/bedwars.lua'
end

local function rewriteProjectUrl(url)
	local value = tostring(url or '')
	local ref = sourceRef()
	value = value:gsub('https://raw%.githubusercontent%.com/themagicpiston/pistonware/refs/heads/main/', function() return projectRawUrl('', ref) end)
	value = value:gsub('https://raw%.githubusercontent%.com/themagicpiston/pistonware/main/', function() return projectRawUrl('', ref) end)
	value = value:gsub('https://gitlab%.com/pistonware/pistonware/%-/raw/main/', function() return protectedRawUrl(release.branch):gsub('/bedwars%.lua$', '/') end)
	value = value:gsub('(/git/trees/)main', '%1'..release.branch)
	value = value:gsub('([?&]sha=)main', '%1'..ref)
	value = value:gsub('([?&]ref=)main', '%1'..ref)
	return value
end

local function httpGet(url, nocache)
	local ok, body = pcall(function()
		return game:HttpGet(url, nocache)
	end)
	if ok then return body end
	local reason = tostring(body):lower()
	local refused = false
	for _, hint in {'not a valid member', 'lacking capability', 'lacking permission', 'cannot call'} do
		if reason:find(hint, 1, true) then
			refused = true
			break
		end
	end
	if not refused then
		local indexed, method = pcall(function()
			return game.HttpGet
		end)
		refused = not indexed or type(method) ~= 'function'
	end
	local send = telemetry.requestFn
	if not (refused and send) then error(body, 0) end
	local response = send({Url = url, Method = 'GET'})
	local status = type(response) == 'table' and tonumber(response.StatusCode) or nil
	if type(response) ~= 'table' or response.Success == false or (status and (status < 200 or status > 299))
		or type(response.Body) ~= 'string' or response.Body == '' then
		error('GET '..tostring(url)..' failed'..(status and ' (HTTP '..status..')' or ''), 0)
	end
	return response.Body
end

shared.PistonwareRawUrl = projectRawUrl
shared.PistonwareProtectedRawUrl = protectedRawUrl
shared.PistonwareRewriteUrl = rewriteProjectUrl
shared.PistonwareRelease = release
shared.PistonwareTelemetry = telemetry
shared.PistonwareChannel = release.channel
if not isDeveloper then
	shared.PistonwareDevHttpGet = function(url, nocache)
		return httpGet(rewriteProjectUrl(url), nocache)
	end
	shared.PistonwareDevProtectedHttpGet = function(url, nocache)
		return httpGet(rewriteProjectUrl(url), nocache)
	end
end

local strings = {
	enter_key       = 'Enter your key below to continue.',
	saved_expired   = 'Your key expired - renew it with Get Key, then paste it below. It is still saved.',
	saved_hwid      = 'Your key is linked to another device - reset your HWID, then submit it below. The key itself is still good and is still saved.',
	saved_incorrect = 'Saved key no longer exists - get a new one.',
	saved_banned    = 'Saved key is blacklisted.',
	placeholder     = 'Paste your key here',
	work_ink        = 'Work.ink (Recommended)',
	loot_labs       = 'LootLabs',
	paste           = 'Paste',
	submit          = 'Submit',
	footer          = 'No key? Pick a link -> finish the checkpoints -> paste the key above.',
	empty_key       = 'Enter your key first.',
	bad_format      = "That doesn't look like a valid key.",
	checking        = 'Checking key...',
	valid_loading   = 'Key valid%s - loading...',
	hwid_locked     = 'That key is linked to another device - reset your HWID via the bot, then submit it again.',
	expired         = 'That key has expired - renew it, then submit it again.',
	time_left       = '%s left',
	lifetime        = 'lifetime',
	license_expires = 'Your license expires in %s',
	license_lifetime = 'Your license never expires',
	banned          = 'Key is blacklisted.',
	incorrect       = 'Key is incorrect or has been deleted.',
	invalid_format  = 'Invalid key format.',
	check_failed    = 'Check failed: %s (%s)',
	link_copied     = '%s link copied! Finish the checkpoints, then paste your key here.',
	link_missing    = '%s is not set up yet - use LootLabs for now.',
	tip_work_ink    = 'Copies the Work.ink link. Open it in a browser to earn a key.',
	tip_loot_labs   = 'Copies the LootLabs link. Open it in a browser to earn a key.',
	tip_paste       = 'Puts whatever is on your clipboard into the box.',
	tip_submit      = 'Checks the key in the box and starts loading.',
	tip_help        = 'Copies the Discord invite in case you get stuck.',
	pasted          = 'Pasted from clipboard.',
	clipboard_empty = 'Clipboard is empty.',
	need_help       = 'Need Help?',
	help_copied     = 'Help link copied to your clipboard!',
	copy_failed     = 'Failed to copy script.',
	no_library      = "Can't reach LuaArmor (%s). Press Submit to try again.",
	check_error     = 'Key check failed: %s',
	cancelled       = 'Key entry cancelled.',
	headless        = 'No valid key saved - run the loader manually to enter one.'
}

local function t(key, ...)
	local s = strings[key] or key
	if select('#', ...) > 0 then
		return string.format(s, ...)
	end
	return s
end

local function formatDuration(seconds)
	if seconds <= 0 then return nil end
	local days = math.floor(seconds / 86400)
	if days >= 1 then return days..(days == 1 and ' day' or ' days') end
	local hours = math.floor(seconds / 3600)
	if hours >= 1 then return hours..(hours == 1 and ' hour' or ' hours') end
	local minutes = math.max(1, math.floor(seconds / 60))
	return minutes..(minutes == 1 and ' minute' or ' minutes')
end

local function keyDetail(status)
	local data = type(status) == 'table' and type(status.data) == 'table' and status.data or nil
	if not data then return '' end

	local parts = {}
	if data.note ~= nil and tostring(data.note) ~= '' then
		table.insert(parts, tostring(data.note))
	end

	local expire = tonumber(data.auth_expire)
	if expire == -1 or expire == 0 then
		table.insert(parts, t('lifetime'))
	elseif expire then
		local left = formatDuration(expire - os.time())
		if left then table.insert(parts, t('time_left', left)) end
	end

	if #parts == 0 then return '' end
	return ' ('..table.concat(parts, ', ')..')'
end

local function rememberExpiry(status)
	local data = type(status) == 'table' and type(status.data) == 'table' and status.data or nil
	local expire = data and tonumber(data.auth_expire)
	if expire == -1 or expire == 0 then
		shared.PistonwareKeyExpire = -1
	elseif expire then
		shared.PistonwareKeyExpire = expire
	end
end

local function trim(s)
	return (tostring(s):gsub('^%s*(.-)%s*$', '%1'))
end

local function hasContent(path, chunkName)
	if not isfile(path) then return false end
	local ok, body = pcall(readfile, path)
	if not ok or type(body) ~= 'string' or body == '' then return false end
	if path:match('%.lua$') then
		local compileOk, chunk = pcall(loadstring, body, chunkName or path)
		if not (compileOk and type(chunk) == 'function') then return false end
		return body, chunk
	end
	return body
end

local cacheWriteFailed = false
local function writeChecked(path, content)
	local wrote, err = pcall(writefile, path, content)
	if wrote then
		local readOk, back = pcall(readfile, path)
		if not (readOk and back == content) then
			wrote = false
			err = ('%s read back %s'):format(path,
				readOk and type(back) == 'string' and (#back..' of '..#content..' bytes') or 'nothing')
		end
	end
	if not wrote then
		cacheWriteFailed = true
	end
	return wrote, err
end

local function unusableBody(path, body)
	if type(body) ~= 'string' or body == '' or body == '404: Not Found' then return true end
	local head = body:sub(1, 200):lower()
	if body:match('^%d%d%d: ') or head:find('<!doctype html', 1, true) or head:find('<html', 1, true) then
		return true
	end
	if path:match('%.json$') or path:match('profiles/.+%.txt$') then
		local ok, decoded = pcall(function()
			return cloneref(game:GetService('HttpService')):JSONDecode(body)
		end)
		return not (ok and type(decoded) == 'table')
	end
	return false
end

local refreshedThisBoot = {}
local repairFallback = false
local repairOffline = false

local function downloadFile(path, func, chunkName)
	local body, chunk
	if release.cacheReady or refreshedThisBoot[path] then
		body, chunk = hasContent(path, chunkName)
		if body and not path:find('%.lua$') and unusableBody(path, body) then
			body, chunk = nil, nil
		end
	end
	if not body then
		local relPath = select(1, path:gsub('pistonware/', ''))
		local isBedwars = relPath == 'games/bedwars.lua'
		local isLua = path:find('%.lua$') ~= nil
		local content
		local onDisk, onDiskChunk
		local function readOnDisk()
			onDisk, onDiskChunk = hasContent(path, chunkName)
			if onDisk and not isLua and unusableBody(path, onDisk) then
				onDisk, onDiskChunk = false, nil
			end
		end
		local attempts = 0
		for attempt = 1, 4 do
			attempts = attempt
			local suc, res = pcall(function()
				if isBedwars then
					return httpGet(protectedRawUrl(), true)
				end
				return httpGet(projectRawUrl(relPath), true)
			end)
			if suc and res and res ~= '' and res ~= '404: Not Found' then
				if not isLua then
					if not unusableBody(path, res) then
						content = res
					end
				elseif chunkName then
					chunk = loadstring(res, chunkName)
					if chunk then content = res end
				elseif loadstring(res) ~= nil then
					content = res
				end
				if content then break end
			end
			if repairOffline then
				if onDisk == nil then
					readOnDisk()
				end
				if onDisk then break end
			end
			if attempt < 4 then
				task.wait(attempt)
			end
		end
		if not content and repairFallback then
			repairOffline = true
			release.repairOffline = true
			if onDisk == nil then
				readOnDisk()
			end
			if onDisk then
				logger:warn('cache.repair', 'could not fetch '..path..' again; the intact copy on disk runs')
				if func then return func(path) end
				if chunkName then return onDisk, onDiskChunk end
				return onDisk
			end
		end
		if not content then
			local message = 'failed to download '..path..' after '..attempts..(attempts == 1 and ' attempt' or ' attempts')
			reportError('source.download', message, nil, false)
			error(message, 2)
		end
		local wrote, writeError = writeChecked(path, content)
		if not wrote then
			reportError('source.cache.write', writeError, nil, false)
			if func then
				error(writeError, 2)
			end
		end
		body = content
	end
	if func then return func(path) end
	if chunkName then return body, chunk end
	return body
end

if not isDeveloper then
	shared.PistonwareDevLoadSource = function(path, chunkName)
		return downloadFile(path, nil, chunkName)
	end
end

local function joinBatch(isDone, seconds)
	local deadline = os.clock() + (seconds or 90)
	while not isDone() and os.clock() < deadline do
		task.wait(0.05)
	end
	return isDone()
end

local GITHUB_HEADERS = {['User-Agent'] = 'pistonware-loader', Accept = 'application/vnd.github+json'}

local function describeGithubFailure(status, body)
	local detail
	pcall(function()
		local decoded = cloneref(game:GetService('HttpService')):JSONDecode(body)
		if type(decoded) == 'table' and type(decoded.message) == 'string' then
			detail = decoded.message
		end
	end)
	if detail then
		detail = (detail:gsub('%d+%.%d+%.%d+%.%d+', '<ip>'))
		detail = (detail:gsub('%x*:%x*:[%x:]+', '<ip>'))
	end
	return (status and ('GitHub answered '..status) or 'GitHub refused the request')
		..(detail and (': '..safeText(detail, 200)) or '')
end

local function githubGet(url)
	local requestFn = telemetry.requestFn
	if requestFn then
		local ok, res = pcall(requestFn, {Url = url, Method = 'GET', Headers = GITHUB_HEADERS})
		if ok and type(res) == 'table' and type(res.Body) == 'string' then
			local status = tonumber(res.StatusCode) or (res.Success == false and 0 or 200)
			if status >= 200 and status < 300 then
				if res.Body ~= '' then return res.Body end
				return nil, 'GitHub sent an empty response'
			end
			if status ~= 0 then
				return nil, describeGithubFailure(status, res.Body)
			end
		end
	end
	local ok, body = pcall(function()
		return httpGet(url, true)
	end)
	if ok and type(body) == 'string' and body ~= '' then return body end
	return nil, ok and 'GitHub sent an empty response' or safeText(body, 200)
end

local function githubJson(url)
	local body, err = githubGet(url)
	if not body then return nil, err end
	local ok, decoded = pcall(function()
		return cloneref(game:GetService('HttpService')):JSONDecode(body)
	end)
	if not (ok and type(decoded) == 'table') then
		return nil, 'GitHub sent a response that is not JSON'
	end
	if type(decoded.message) == 'string' and decoded.sha == nil and decoded.commit == nil then
		return nil, describeGithubFailure(nil, body)
	end
	return decoded
end

local repoTree, repoTreeTried, repoTreeDone
local repoTreeError

local function fetchRepoTree()
	if repoTreeTried then
		if not repoTreeDone then
			joinBatch(function() return repoTreeDone end, 30)
		end
		return repoTree
	end
	repoTreeTried = true
	local ok, err = pcall(function()
		local body, treeErr = githubJson('https://api.github.com/repos/themagicpiston/pistonware/git/trees/'..(release.sourceRef or release.branch)..'?recursive=1')
		if type(body) == 'table' and type(body.tree) == 'table' and type(body.sha) == 'string' then
			repoTree = body
			shared.PistonwareRepoTree = body
		else
			error(treeErr or 'the repository tree was missing its file list', 0)
		end
	end)
	if not ok then
		repoTreeError = safeText(err)
		logger:warn('version.tree', 'could not resolve the selected branch tree', {error = repoTreeError, branch = release.branch})
		telemetry:report('loader_error', repoTreeError, {stage = 'version.tree', fatal = false})
	end
	repoTreeDone = true
	return repoTree
end

local function readReleaseMarker()
	if not isfile(RELEASE_FILE) then return nil end
	local ok, body = pcall(readfile, RELEASE_FILE)
	if not ok or type(body) ~= 'string' or body == '' then return nil end
	local decodedOk, decoded = pcall(function()
		return cloneref(game:GetService('HttpService')):JSONDecode(body)
	end)
	return decodedOk and type(decoded) == 'table' and decoded or nil
end

local function validCommit(value)
	return type(value) == 'string' and #value == 40 and value:match('^%x+$') ~= nil
end

local function commitFromGitRefs()
	local body, err = githubGet('https://github.com/themagicpiston/pistonware.git/info/refs?service=git-upload-pack')
	if not body then return nil, err end
	local wanted = 'refs/heads/'..release.branch
	for line in body:gmatch('[^\n]+') do
		local hex, ref = line:match('^(%x+) (%S+)')
		if ref then
			local nul = ref:find('\0', 1, true)
			if nul then ref = ref:sub(1, nul - 1) end
		end
		if ref == wanted and #hex >= 40 then
			local sha = hex:sub(-40)
			if validCommit(sha) then return sha end
		end
	end
	return nil, 'the git refs did not list branch '..release.branch
end

local function commitFromFeed()
	local body, err = githubGet('https://github.com/themagicpiston/pistonware/commits/'..release.branch..'.atom')
	if not body then return nil, err end
	local sha = body:match('Grit::Commit/(%x+)')
	if validCommit(sha) then return sha end
	return nil, 'the commit feed did not list a commit'
end

local branchCommit, branchCommitTried, branchCommitDone
local branchCommitError

local function fetchBranchCommit()
	if branchCommitTried then
		if not branchCommitDone then
			joinBatch(function() return branchCommitDone end, 30)
		end
		return branchCommit
	end
	branchCommitTried = true
	local reasons = {}
	local ok, err = pcall(function()
		local body, apiErr = githubJson('https://api.github.com/repos/themagicpiston/pistonware/branches/'..release.branch)
		local commit = type(body) == 'table' and type(body.commit) == 'table' and body.commit.sha
		if validCommit(commit) then
			branchCommit = commit
			return
		end
		table.insert(reasons, 'API: '..(apiErr or 'no commit in the branch metadata'))
		for _, source in {{'git refs', commitFromGitRefs}, {'commit feed', commitFromFeed}} do
			local sha, sourceErr = source[2]()
			if validCommit(sha) then
				branchCommit = sha
				return
			end
			table.insert(reasons, source[1]..': '..tostring(sourceErr))
		end
	end)
	if not ok then
		table.insert(reasons, safeText(err, 200))
	end
	if branchCommit then
		if #reasons > 0 then
			logger:info('version.branch', 'resolved the branch without the GitHub API', {reasons = table.concat(reasons, '; '), branch = release.branch})
		end
	else
		branchCommitError = 'could not find the latest commit of branch '..release.branch..' ('..table.concat(reasons, '; ')..')'
		logger:warn('version.branch', 'could not resolve the selected branch', {error = branchCommitError, branch = release.branch})
		telemetry:report('loader_error', branchCommitError, {stage = 'version.branch', fatal = false})
	end
	branchCommitDone = true
	return branchCommit
end

local function markerMatches(marker)
	return type(marker) == 'table'
		and marker.schema == VERSION_SCHEMA
		and marker.channel == release.channel
		and marker.branch == release.branch
		and validCommit(marker.commit)
end

local function resolveRelease()
	local marker = readReleaseMarker()
	local commit = fetchBranchCommit()
	if validCommit(commit) then
		release.commit = commit
		release.sourceRef = commit
		release.version = release.channel..'@'..commit:sub(1, 12)
		release.resolved = true
		release.cacheReady = markerMatches(marker) and marker.commit == commit or false
		shared.PistonwareRelease = release
		logger:info('version.resolved', 'release selected', {
			channel = release.channel,
			branch = release.branch,
			version = release.version,
			cache = release.cacheReady and 'ready' or 'refresh'
		})
		return true
	end
	local tree = fetchRepoTree()
	if tree and validCommit(tree.sha) then
		release.commit = tree.sha
		release.sourceRef = tree.sha
		release.version = release.channel..'@'..tree.sha:sub(1, 12)
		release.resolved = true
		release.cacheReady = markerMatches(marker) and marker.commit == tree.sha or false
		shared.PistonwareRelease = release
		logger:info('version.resolved', 'release selected from the repository tree', {
			channel = release.channel,
			branch = release.branch,
			version = release.version,
			cache = release.cacheReady and 'ready' or 'refresh'
		})
		return true
	end
	if markerMatches(marker) then
		release.commit = marker.commit
		release.sourceRef = marker.commit
		release.version = release.channel..'@'..marker.commit:sub(1, 12)
		release.resolved = true
		release.cacheReady = true
		release.fromMarker = true
		shared.PistonwareRelease = release
		logger:warn('version.cached', 'using the last verified release because the branch tree was unavailable', {
			channel = release.channel,
			version = release.version
		})
		return true
	end
	release.commit = nil
	release.sourceRef = release.branch
	release.version = release.channel..'@'..release.branch
	release.resolved = true
	release.cacheReady = false
	shared.PistonwareRelease = release
	local reason = branchCommitError or repoTreeError or ('branch '..release.branch..' has no verified release')
	logger:warn('version.unpinned', 'loading the branch head because no commit could be resolved', {
		channel = release.channel,
		branch = release.branch,
		reason = reason
	})
	telemetry:report('loader_error', reason, {stage = 'version.unpinned', fatal = false})
	return true
end

local function persistReleaseMarker()
	if not release.resolved or type(release.commit) ~= 'string' then return false end
	local marker = {
		schema = VERSION_SCHEMA,
		channel = release.channel,
		branch = release.branch,
		commit = release.commit,
		version = release.version,
		savedAt = os.time()
	}
	local ok, err = pcall(function()
		writefile(RELEASE_FILE, jsonEncode(marker))
	end)
	if not ok then
		logger:warn('version.marker', 'could not persist the verified release marker', {error = err})
		telemetry:report('loader_error', err, {stage = 'version.marker', fatal = false})
		return false
	end
	release.cacheReady = true
	shared.PistonwareRelease = release
	return true
end

local function fetchProfilesListing()
	local tree = fetchRepoTree()
	if not tree then return nil end
	local files = {}
	for _, v in tree.tree do
		if v.type == 'blob' and v.path:sub(1, 9) == 'profiles/' and v.path ~= 'profiles/gui.txt' and v.path ~= 'profiles/whitelist.json' then
			table.insert(files, {type = 'file', path = v.path})
		end
	end
	if #files == 0 then return nil end
	return files
end

local function mergeGuiState(path, incoming)
	if path:find('profiles/settings%.json$') then
		local ok, merged = pcall(function()
			local httpService = cloneref(game:GetService('HttpService'))
			local new = httpService:JSONDecode(incoming)
			local old = isfile(path) and httpService:JSONDecode(readfile(path))
			if type(new) ~= 'table' or type(old) ~= 'table' then return incoming end
			if old.profile ~= nil then new.profile = old.profile end
			if old.profiles ~= nil then new.profiles = old.profiles end
			return httpService:JSONEncode(new)
		end)
		return (ok and type(merged) == 'string') and merged or incoming
	end
	if not path:find('%.gui%.txt$') then return incoming end
	local ok, merged = pcall(function()
		local httpService = cloneref(game:GetService('HttpService'))
		local new = httpService:JSONDecode(incoming)
		if type(new) ~= 'table' then return incoming end
		if isfile(path) then
			local old = httpService:JSONDecode(readfile(path))
			if type(old) == 'table' then
				if old.Profiles ~= nil then new.Profiles = old.Profiles end
				if old.Profile ~= nil then new.Profile = old.Profile end

				local oldprofiles = type(old.Categories) == 'table' and old.Categories.Profiles or nil
				if type(oldprofiles) == 'table' then
					new.Categories = type(new.Categories) == 'table' and new.Categories or {}
					local newprofiles = type(new.Categories.Profiles) == 'table' and new.Categories.Profiles or {}
					new.Categories.Profiles = newprofiles
					if oldprofiles.List ~= nil then newprofiles.List = oldprofiles.List end
					if oldprofiles.ListEnabled ~= nil then newprofiles.ListEnabled = oldprofiles.ListEnabled end
				end
			end
		end
		return httpService:JSONEncode(new)
	end)
	return (ok and type(merged) == 'string') and merged or incoming
end

local function holdsBackSettings(path)
	if not path:find('profiles/settings%.json$') or isfile(path) then return false end
	for _, gameId in {'2619619496', tostring(game.GameId)} do
		if isfile('pistonware/profiles/'..gameId..'.gui.txt') then return true end
	end
	return false
end

local function noteSyncedProfiles(written, listing)
	local function stemOf(path)
		local file = path:match('^profiles/([^/]+)$')
		return file and (file:match('^(.+)6872274481%.txt$') or file:match('^(.+)6872265039%.txt$'))
	end
	local shipped, names, added = {}, {}, false
	local wanted, landed = {}, {}
	for _, v in listing do
		local path = ({v.path:gsub(' ', '%%20')})[1]
		shipped[path] = true
		local stem = stemOf(path)
		if stem then wanted[stem] = (wanted[stem] or 0) + 1 end
	end
	pcall(function()
		for name in readfile('pistonware/profiles/profilesync.txt'):gmatch('[^\n]+') do
			names[name] = true
		end
	end)
	for _, path in written do
		local stem = stemOf(path)
		if stem then landed[stem] = (landed[stem] or 0) + 1 end
	end
	local function allThere(stem)
		for path in shipped do
			if stemOf(path) == stem then
				local ok, there = pcall(isfile, 'pistonware/'..path)
				if not (ok and there) then return false end
			end
		end
		return true
	end
	for stem, count in landed do
		if count == wanted[stem] and not shipped['profiles/'..stem..'.json'] and not names[stem] and allThere(stem) then
			names[stem] = true
			added = true
		end
	end
	if not added then return end
	local list = {}
	for name in names do
		table.insert(list, name)
	end
	table.sort(list)
	pcall(writefile, 'pistonware/profiles/profilesync.txt', table.concat(list, '\n')..'\n')
end

local function downloadProfilesListing(body, commit, onProgress)
	local files = {}
	for _, v in body do
		if v.type == 'file' then
			table.insert(files, v)
		end
	end
	local completed, failed, total = 0, 0, #files
	local written = {}
	for _, v in files do
		local relPath = ({v.path:gsub(' ', '%%20')})[1]
		task.spawn(function()
			local succeeded, heldBack = false, false
			if holdsBackSettings('pistonware/'..relPath) then
				heldBack = true
			elseif not commit and relPath:match('^profiles/%d+%.gui%.txt$') and hasContent('pistonware/'..relPath) then
				heldBack = true
			elseif commit or (relPath == 'profiles/settings.json' and isfile('pistonware/'..relPath)) then
				pcall(function()
					for attempt = 1, 4 do
						local suc, res = pcall(function()
							return httpGet(projectRawUrl(relPath, commit or release.sourceRef), true)
						end)
						if suc and not unusableBody('pistonware/'..relPath, res) then
							local wrote = writeChecked('pistonware/'..relPath, mergeGuiState('pistonware/'..relPath, res))
							if wrote then
								succeeded = true
								break
							end
						end
						if attempt < 4 then
							task.wait(attempt)
						end
					end
				end)
			else
				succeeded = pcall(downloadFile, 'pistonware/'..relPath)
			end
			if succeeded then
				table.insert(written, relPath)
				noteSyncedProfiles(written, files)
			elseif not heldBack then
				failed += 1
			end
			completed += 1
			if onProgress then
				pcall(onProgress, completed, total)
			end
		end)
	end
	joinBatch(function() return completed >= total end)
	noteSyncedProfiles(written, files)
	return completed == total and failed == 0
end

local function profilesFingerprint()
	local tree = fetchRepoTree()
	if not tree then return nil end
	local parts = {}
	for _, v in tree.tree do
		if v.type == 'blob' and v.path:sub(1, 9) == 'profiles/' then
			table.insert(parts, v.path..':'..tostring(v.sha))
		end
	end
	if #parts == 0 then return nil end
	table.sort(parts)
	local joined = table.concat(parts, '\n')
	local h = 5381
	for i = 1, #joined do
		h = (h * 33 + string.byte(joined, i)) % 4294967296
	end
	return ('p1-%08x'):format(h)
end

local function updateCachedFiles(onProgress)
	local httpService = cloneref(game:GetService('HttpService'))

	local tree = fetchRepoTree()
	if not tree then return end
	local headSha = tree.sha

	local manifest = {}
	pcall(function()
		if isfile('pistonware/filecheck.json') then
			local decoded = httpService:JSONDecode(readfile('pistonware/filecheck.json'))
			if type(decoded) == 'table' then
				manifest = decoded
			end
		end
	end)

	local remote = {}
	for _, v in tree.tree do
		if v.type == 'blob' and v.path:sub(-4) == '.lua' then
			remote[v.path] = v.sha
		end
	end

	local function managed(localPath)
		if localPath == 'pistonware/loader_unlocked.lua' then return false end
		return isfile(localPath)
	end

	local toUpdate = {}
	for path, sha in remote do
		local localPath = 'pistonware/'..path
		if manifest[path] ~= sha and managed(localPath) then
			table.insert(toUpdate, path)
		end
	end

	local changed = false

	if not tree.truncated then
		for path in manifest do
			if not remote[path] then
				pcall(function()
					local localPath = 'pistonware/'..path
					if managed(localPath) then
						delfile(localPath)
					end
				end)
				manifest[path] = nil
				changed = true
			end
		end
	end

	local completed, failed, total = 0, 0, #toUpdate
	local joined = true
	if total > 0 then
		for _, path in toUpdate do
			task.spawn(function()
				local done = false
				local reached = false
				local attempts = (release.cacheReady == true and manifest[path] == nil) and 1 or 4
				for attempt = 1, attempts do
					local suc, res = pcall(function()
						return httpGet(projectRawUrl(select(1, path:gsub(' ', '%%20')), headSha), true)
					end)
					if suc and res and res ~= '' and res ~= '404: Not Found' and loadstring(res) ~= nil then
						reached = true
						local localPath = 'pistonware/'..path
						local wrote, writeError = writeChecked(localPath, res)
						if wrote then
							refreshedThisBoot[localPath] = true
							manifest[path] = remote[path]
							done = true
							changed = true
							break
						end
						reportError('cache.write', writeError, nil, false)
					end
					if attempt < attempts then
						task.wait(attempt)
					end
				end
				if not done then
					failed += 1
					if repairFallback and not reached then
						repairOffline = true
						release.repairOffline = true
					end
				end
				completed += 1
				if onProgress then
					pcall(onProgress, completed, total)
				end
			end)
		end
		joined = joinBatch(function() return completed >= total end)
	end

	if changed then
		pcall(writefile, 'pistonware/filecheck.json', httpService:JSONEncode(manifest))
	end
	return joined and failed == 0
end

local pistonFace = {
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%######',
	'######@@@@@@       ############@@@@@@       ######',
	'######@@@@@@       ############@@@@@@       ######',
	'######@@@@@@       ############@@@@@@       ######',
	'######@@@@@@       ############@@@@@@       ######',
	'######@@@@@@       ############@@@@@@       ######',
	'######@@@@@@       ############@@@@@@       ######',
	'##################################################',
	'##################################################',
	'##################################################',
	'##################################################',
	'############                         #############',
	'############                         #############',
	'############                         #############',
	'###################      @@@@@@@@@@@@#############',
	'###################      @@@@@@@@@@@@#############',
	'###################      @@@@@@@@@@@@#############',
	'##################################################',
	'##################################################',
	'##################################################'
}

local pistonFailedEyes = {
	[7] = '######XXX       XXX############XXX       XXX######',
	[8] = '######  XXX   XXX  ############  XXX   XXX  ######',
	[9] = '######    XXXXX    ############    XXXXX    ######',
	[10] = '######    XXXXX    ############    XXXXX    ######',
	[11] = '######  XXX   XXX  ############  XXX   XXX  ######',
	[12] = '######XXX       XXX############XXX       XXX######'
}

local windowWidth = 1000
local titleBarHeight = 44
local contentPadding = 26
local asciiTextSize = 20
local asciiLineHeight = 18

local asciiTop = titleBarHeight + 16
local statusY = asciiTop + #pistonFace * asciiLineHeight + 16
local lineY = statusY + 32
local answersY = lineY + 30
local baseWindowHeight = answersY + 34 + 30 + 22 + 16
local licenseY = statusY + 32
local licenseRow = 28

local palette = {
	Window = Color3.fromRGB(10, 10, 10),
	TitleBar = Color3.fromRGB(38, 38, 38),
	Border = Color3.fromRGB(52, 52, 52),
	Title = Color3.fromRGB(232, 232, 232),
	Glyph = Color3.fromRGB(190, 190, 190),
	Accent = Color3.fromRGB(240, 122, 31),
	AccentHex = '#F07A1F',
	Line = Color3.fromRGB(237, 237, 237),
	Footer = Color3.fromRGB(110, 110, 110),
	ButtonIdle = Color3.fromRGB(200, 200, 200),
	ButtonBorder = Color3.fromRGB(60, 60, 60),
	Error = Color3.fromRGB(225, 80, 70),
	Ok = Color3.fromRGB(120, 225, 150)
}

local pistonColors = {
	{'#B1B1B1', '#98784C', '#947649', '#AA9F89', '#8D816C', '#8E7645', '#8E7245', '#B1B1B1'},
	{'#878787', '#8B6F44', '#8C7242', '#90826C', '#83755E', '#91724A', '#8F7348', '#878787'},
	{'#434343', '#FFFFFF', '#000000', '#5B5B5B', '#414141', '#FFFFFF', '#000000', '#3B3B3B'},
	{'#3E3E3E', '#FFFFFF', '#000000', '#868686', '#606060', '#FFFFFF', '#000000', '#444444'},
	{'#3E3E3E', '#878787', '#7B7B7B', '#818181', '#8A8A8A', '#707070', '#6A6A6A', '#444444'},
	{'#494949', '#828282', '#000000', '#000000', '#000000', '#000000', '#737373', '#4F4F4F'},
	{'#454545', '#6E6E6E', '#747474', '#000000', '#F78328', '#F78328', '#7B7B7B', '#3C3C3C'},
	{'#444444', '#484848', '#3F3F3F', '#4F4F4F', '#434343', '#4C4C4C', '#3C3C3C', '#353535'}
}
local pistonColumns = {6, 6, 7, 6, 6, 6, 7, 6}
local pistonRows = {3, 3, 3, 3, 4, 3, 3, 3}

local function savedGuiColor()
	local presets = {
		Color3.fromRGB(250, 50, 56),
		Color3.fromRGB(243, 93, 18),
		Color3.fromRGB(252, 179, 22),
		Color3.fromRGB(5, 133, 104),
		Color3.fromRGB(47, 122, 229),
		Color3.fromRGB(126, 84, 217),
		Color3.fromRGB(232, 96, 152)
	}
	local function finite(value)
		return type(value) == 'number' and value == value and value > -math.huge and value < math.huge
	end
	local ok, color = pcall(function()
		local path = 'pistonware/profiles/settings.json'
		if not isfile(path) then return nil end
		local saved = cloneref(game:GetService('HttpService')):JSONDecode(readfile(path))
		local panes = type(saved) == 'table' and saved.settings
		local pane = type(panes) == 'table' and panes.settings
		local theme = type(pane) == 'table' and pane.gui_theme
		if type(theme) ~= 'table' then return nil end
		if finite(theme.r) and finite(theme.g) and finite(theme.b) then
			return Color3.new(math.clamp(theme.r, 0, 1), math.clamp(theme.g, 0, 1), math.clamp(theme.b, 0, 1))
		end
		if finite(theme.preset) then
			return presets[theme.preset] or presets[2]
		end
		return nil
	end)
	return ok and color or nil
end

pcall(function()
	local accent = savedGuiColor()
	if not accent then return end
	local function hex(color)
		return ('#%02X%02X%02X'):format(math.round(color.R * 255), math.round(color.G * 255), math.round(color.B * 255))
	end
	local hue, sat, value = accent:ToHSV()
	local _, baseSat, baseValue = palette.Accent:ToHSV()
	local inks = {}
	for row, colors in pistonColors do
		inks[row] = {}
		for column, color in colors do
			local _, cellSat, cellValue = Color3.fromHex(color):ToHSV()
			local ink = color
			if cellSat > 0 then
				local inkSat = math.min(cellSat * sat / baseSat, 1)
				local inkValue = math.min(cellValue * value / baseValue, 1)
				ink = hex(Color3.fromHSV(hue, inkSat, inkValue))
			end
			inks[row][column] = ink
		end
	end
	palette.Accent, palette.AccentHex = accent, hex(accent)
	for row, colors in inks do
		pistonColors[row] = colors
	end
end)

local function releaseBoot()
	if shared.PistonwareLoaderBoot ~= bootStamp then return end
	shared.PistonwareLoaderBoot = nil
	shared.PistonwareKeyPrompt = nil
	shared.slinkyreload = nil
end

local freshInstall = false
local function deleteInstall()
	releaseBoot()
	stopHoldingLogs()
	if not freshInstall then return end
	pcall(function()
		if delfolder then
			delfolder('pistonware')
			return
		end
		local function purge(folder)
			for _, path in listfiles(folder) do
				if isfolder(path) then
					purge(path)
				elseif delfile then
					delfile(path)
				end
			end
		end
		purge('pistonware')
	end)
end

local function pistonPixel(sizes, position)
	for pixel, size in sizes do
		if position <= size then
			return pixel
		end
		position -= size
	end
	return #sizes
end

local function asciiRichText(line, index)
	local colors = pistonColors[pistonPixel(pistonRows, index)]
	local out = {}
	local runColor, runStart = nil, 1
	local function flush(stop)
		if stop < runStart then return end
		local chunk = line:sub(runStart, stop)
		table.insert(out, runColor and ('<font color="'..runColor..'">'..chunk..'</font>') or chunk)
	end
	for i = 1, #line do
		local glyph = line:sub(i, i)
		local color = nil
		if glyph == 'X' then
			color = '#FFFFFF'
		elseif glyph ~= ' ' then
			color = colors[pistonPixel(pistonColumns, i)]
		end
		if i > 1 and color ~= runColor then
			flush(i - 1)
			runStart = i
		end
		runColor = color
	end
	flush(#line)
	return table.concat(out)
end

local function createConsole()
	local tweenService = cloneref(game:GetService('TweenService'))
	local inputService = cloneref(game:GetService('UserInputService'))
	local playersService = cloneref(game:GetService('Players'))

	pcall(function()
		if type(shared.PistonwareLoaderTeardown) == 'function' then
			shared.PistonwareLoaderTeardown()
		end
	end)

	local connections = {}
	local function track(connection)
		table.insert(connections, connection)
		return connection
	end

	local screen = Instance.new('ScreenGui')
	screen.Name = 'PistonwareLoader'
	screen.DisplayOrder = 999999999
	screen.IgnoreGuiInset = true
	screen.ResetOnSpawn = false
	local parented = pcall(function()
		screen.Parent = (gethui and gethui()) or cloneref(game:GetService('CoreGui'))
	end)
	if not parented then
		pcall(function()
			screen.Parent = playersService.LocalPlayer:FindFirstChildOfClass('PlayerGui')
		end)
	end

	local window = Instance.new('Frame')
	window.AnchorPoint = Vector2.new(0.5, 0.5)
	window.Position = UDim2.fromScale(0.5, 0.5)
	window.Size = UDim2.fromOffset(windowWidth, baseWindowHeight)
	window.BackgroundColor3 = palette.Window
	window.BorderSizePixel = 0
	window.ClipsDescendants = true
	window.Parent = screen
	local windowCorner = Instance.new('UICorner')
	windowCorner.CornerRadius = UDim.new(0, 10)
	windowCorner.Parent = window
	local windowStroke = Instance.new('UIStroke')
	windowStroke.Color = palette.Border
	windowStroke.Thickness = 1
	windowStroke.Parent = window

	local uiscale = Instance.new('UIScale')
	uiscale.Parent = window
	local camera = workspace.CurrentCamera

	local minimized, maximized = false, false
	local restorePosition = window.Position
	local windowHeight = baseWindowHeight

	local function applyWindowState(animate)
		local viewport = camera and camera.ViewportSize or Vector2.new(windowWidth, windowHeight)
		local width = maximized and (viewport.X / uiscale.Scale) or windowWidth
		local height = maximized and (viewport.Y / uiscale.Scale) or windowHeight
		local size = UDim2.fromOffset(width, minimized and titleBarHeight or height)
		local position = maximized and UDim2.fromScale(0.5, 0.5) or restorePosition
		if animate then
			tweenService:Create(window, TweenInfo.new(0.16, Enum.EasingStyle.Quad), {Size = size, Position = position}):Play()
		else
			window.Size, window.Position = size, position
		end
	end

	local function applyScale()
		local viewport = camera and camera.ViewportSize or Vector2.new(windowWidth, windowHeight)
		if viewport.X <= 0 or viewport.Y <= 0 then return end
		local fit = math.min(viewport.X * 0.94 / windowWidth, viewport.Y * 0.92 / windowHeight)
		local scale = math.min(fit, viewport.Y / 1080)
		if inputService.TouchEnabled and not inputService.KeyboardEnabled then
			scale = math.max(scale, math.min(fit, 0.7))
		end
		uiscale.Scale = math.clamp(scale, 0.25, 1.4)
		applyWindowState(false)
	end
	applyScale()
	if camera then
		track(camera:GetPropertyChangedSignal('ViewportSize'):Connect(applyScale))
	end

	local titlebar = Instance.new('Frame')
	titlebar.Size = UDim2.new(1, 0, 0, titleBarHeight)
	titlebar.BackgroundColor3 = palette.TitleBar
	titlebar.BorderSizePixel = 0
	titlebar.Parent = window
	local titlebarCorner = Instance.new('UICorner')
	titlebarCorner.CornerRadius = UDim.new(0, 10)
	titlebarCorner.Parent = titlebar
	local titlebarFill = Instance.new('Frame')
	titlebarFill.Position = UDim2.new(0, 0, 1, -10)
	titlebarFill.Size = UDim2.new(1, 0, 0, 10)
	titlebarFill.BackgroundColor3 = palette.TitleBar
	titlebarFill.BorderSizePixel = 0
	titlebarFill.Parent = titlebar

	local icon = Instance.new('TextLabel')
	icon.Position = UDim2.fromOffset(10, 10)
	icon.Size = UDim2.fromOffset(24, 24)
	icon.BackgroundColor3 = Color3.fromRGB(22, 22, 22)
	icon.BorderSizePixel = 0
	icon.Text = '>_'
	icon.TextColor3 = palette.Accent
	icon.TextSize = 13
	icon.Font = Enum.Font.Code
	icon.Parent = titlebar
	local iconCorner = Instance.new('UICorner')
	iconCorner.CornerRadius = UDim.new(0, 5)
	iconCorner.Parent = icon

	local title = Instance.new('TextLabel')
	title.BackgroundTransparency = 1
	title.Size = UDim2.new(1, -220, 1, 0)
	title.Position = UDim2.fromOffset(110, 0)
	title.Text = './pistonware-loader'
	title.TextColor3 = palette.Title
	title.TextSize = 18
	title.Font = Enum.Font.Code
	title.Parent = titlebar

	local closed, aborted, finished = false, false, false
	local console

	local function destroy()
		if closed then return end
		closed = true
		for _, connection in connections do
			pcall(function() connection:Disconnect() end)
		end
		table.clear(connections)
		pcall(function() screen:Destroy() end)
		if shared.PistonwareLoaderTeardown == destroy then
			shared.PistonwareLoaderTeardown = nil
		end
		if logger.console == console then
			logger.console = nil
		end
	end

	local function cancel()
		if finished then
			destroy()
			return
		end
		if aborted then return end
		aborted = true
		destroy()
		deleteInstall()
	end

	local function drawGlyph(parent, kind)
		local bars = {}
		local function bar(length, x, y, rotation)
			local piece = Instance.new('Frame')
			piece.AnchorPoint = Vector2.new(0.5, 0.5)
			piece.Position = UDim2.fromOffset(x, y)
			piece.Size = UDim2.fromOffset(length, 2)
			piece.BackgroundColor3 = palette.Glyph
			piece.BorderSizePixel = 0
			piece.Rotation = rotation
			piece.Parent = parent
			local corner = Instance.new('UICorner')
			corner.CornerRadius = UDim.new(0, 1)
			corner.Parent = piece
			table.insert(bars, piece)
		end
		if kind == 'minimize' then
			bar(10, 13.5, 17, 45)
			bar(10, 20.5, 17, -45)
		elseif kind == 'maximize' then
			bar(10, 13.5, 17, -45)
			bar(10, 20.5, 17, 45)
		else
			bar(15, 17, 17, 45)
			bar(15, 17, 17, -45)
		end
		return bars
	end

	local applyChromeVisibility = function() end

	for index, kind in {'minimize', 'maximize', 'close'} do
		local button = Instance.new('TextButton')
		button.AnchorPoint = Vector2.new(1, 0.5)
		button.Position = UDim2.new(1, -14 - (3 - index) * 38, 0.5, 0)
		button.Size = UDim2.fromOffset(34, 34)
		button.BackgroundColor3 = Color3.new(1, 1, 1)
		button.BackgroundTransparency = 1
		button.AutoButtonColor = false
		button.Modal = true
		button.Text = ''
		button.Parent = titlebar
		local corner = Instance.new('UICorner')
		corner.CornerRadius = UDim.new(0, 6)
		corner.Parent = button

		local bars = drawGlyph(button, kind)
		button.MouseEnter:Connect(function()
			button.BackgroundTransparency = 0.9
			for _, piece in bars do
				piece.BackgroundColor3 = kind == 'close' and palette.Error or Color3.new(1, 1, 1)
			end
		end)
		button.MouseLeave:Connect(function()
			button.BackgroundTransparency = 1
			for _, piece in bars do
				piece.BackgroundColor3 = palette.Glyph
			end
		end)

		button.MouseButton1Click:Connect(function()
			if kind == 'close' then
				cancel()
			elseif kind == 'minimize' then
				minimized = not minimized
				applyWindowState(true)
				applyChromeVisibility()
			else
				maximized = not maximized
				minimized = false
				applyWindowState(true)
				applyChromeVisibility()
			end
		end)
	end

	local dragging, dragStart, dragOrigin
	titlebar.InputBegan:Connect(function(input)
		if maximized then return end
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging, dragStart, dragOrigin = true, input.Position, window.Position
			local release
			release = track(input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
					release:Disconnect()
				end
			end))
		end
	end)
	track(inputService.InputChanged:Connect(function(input)
		if not dragging then return end
		if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
			local delta = input.Position - dragStart
			window.Position = UDim2.new(dragOrigin.X.Scale, dragOrigin.X.Offset + delta.X, dragOrigin.Y.Scale, dragOrigin.Y.Offset + delta.Y)
			restorePosition = window.Position
		end
	end))

	local ascii = Instance.new('Frame')
	ascii.BackgroundTransparency = 1
	ascii.Position = UDim2.fromOffset(contentPadding, asciiTop)
	ascii.Size = UDim2.fromOffset(windowWidth - contentPadding * 2, #pistonFace * asciiLineHeight)
	ascii.Parent = window

	local rows = {}
	for index, line in pistonFace do
		local label = Instance.new('TextLabel')
		label.BackgroundTransparency = 1
		label.Position = UDim2.fromOffset(0, (index - 1) * asciiLineHeight)
		label.Size = UDim2.new(1, 0, 0, asciiLineHeight)
		label.RichText = true
		label.Text = asciiRichText(line, index)
		label.TextColor3 = Color3.new(1, 1, 1)
		label.TextSize = asciiTextSize
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextTransparency = 1
		label.Font = Enum.Font.Code
		label.Visible = false
		label.Parent = ascii
		rows[index] = label
	end

	local status = Instance.new('TextLabel')
	status.BackgroundTransparency = 1
	status.Position = UDim2.fromOffset(contentPadding, statusY)
	status.Size = UDim2.new(1, -contentPadding * 2, 0, 28)
	status.RichText = true
	status.TextColor3 = palette.Line
	status.TextSize = 22
	status.TextXAlignment = Enum.TextXAlignment.Left
	status.Font = Enum.Font.Code
	status.Parent = window

	local license = Instance.new('TextLabel')
	license.BackgroundTransparency = 1
	license.Position = UDim2.fromOffset(contentPadding, licenseY)
	license.Size = UDim2.new(1, -contentPadding * 2, 0, 24)
	license.Text = ''
	license.TextColor3 = Color3.fromRGB(158, 158, 158)
	license.TextSize = 17
	license.TextXAlignment = Enum.TextXAlignment.Left
	license.Font = Enum.Font.Code
	license.Parent = window

	local line = Instance.new('TextLabel')
	line.BackgroundTransparency = 1
	line.Position = UDim2.fromOffset(contentPadding, lineY)
	line.Size = UDim2.new(1, -contentPadding * 2, 0, 24)
	line.Text = ''
	line.TextColor3 = palette.Line
	line.TextSize = 17
	line.TextXAlignment = Enum.TextXAlignment.Left
	line.Font = Enum.Font.Code
	line.Parent = window

	local answers = Instance.new('Frame')
	answers.BackgroundTransparency = 1
	answers.Position = UDim2.fromOffset(contentPadding, answersY)
	answers.Size = UDim2.new(1, -contentPadding * 2, 0, 34)
	answers.Visible = false
	answers.Parent = window
	local answersLayout = Instance.new('UIListLayout')
	answersLayout.SortOrder = Enum.SortOrder.LayoutOrder
	answersLayout.FillDirection = Enum.FillDirection.Horizontal
	answersLayout.Padding = UDim.new(0, 12)
	answersLayout.Parent = answers

	local tooltip = Instance.new('TextLabel')
	tooltip.Name = 'Tooltip'
	tooltip.LayoutOrder = 999
	tooltip.AutomaticSize = Enum.AutomaticSize.X
	tooltip.Size = UDim2.fromOffset(0, 34)
	tooltip.BackgroundColor3 = Color3.fromRGB(18, 18, 18)
	tooltip.BorderSizePixel = 0
	tooltip.Visible = false
	tooltip.Text = ''
	tooltip.TextColor3 = palette.Line
	tooltip.TextSize = 15
	tooltip.Font = Enum.Font.Code
	tooltip.Parent = answers
	local tooltipPadding = Instance.new('UIPadding')
	tooltipPadding.PaddingLeft = UDim.new(0, 12)
	tooltipPadding.PaddingRight = UDim.new(0, 12)
	tooltipPadding.Parent = tooltip
	local tooltipCorner = Instance.new('UICorner')
	tooltipCorner.CornerRadius = UDim.new(0, 4)
	tooltipCorner.Parent = tooltip
	local tooltipStroke = Instance.new('UIStroke')
	tooltipStroke.Color = palette.ButtonBorder
	tooltipStroke.Thickness = 1
	tooltipStroke.Parent = tooltip

	local footer = Instance.new('TextLabel')
	footer.AnchorPoint = Vector2.new(0, 1)
	footer.BackgroundTransparency = 1
	footer.Position = UDim2.new(0, contentPadding, 1, -16)
	footer.Size = UDim2.new(1, -contentPadding * 2, 0, 22)
	footer.Text = (inputService.TouchEnabled and not inputService.KeyboardEnabled) and 'Tap [x] to exit' or 'Press [CTRL+C] to exit'
	footer.TextColor3 = palette.Footer
	footer.TextSize = 17
	footer.TextXAlignment = Enum.TextXAlignment.Left
	footer.Font = Enum.Font.Code
	footer.Parent = window

	local optOutButton = Instance.new('TextButton')
	optOutButton.AnchorPoint = Vector2.new(1, 1)
	optOutButton.BackgroundTransparency = 1
	optOutButton.Position = UDim2.new(1, -contentPadding, 1, -16)
	optOutButton.Size = UDim2.fromOffset(0, 22)
	optOutButton.AutomaticSize = Enum.AutomaticSize.X
	optOutButton.AutoButtonColor = false
	optOutButton.Modal = true
	optOutButton.Visible = false
	optOutButton.Text = ''
	optOutButton.TextColor3 = palette.Footer
	optOutButton.TextSize = 17
	optOutButton.TextXAlignment = Enum.TextXAlignment.Right
	optOutButton.Font = Enum.Font.Code
	optOutButton.Parent = window
	optOutButton.MouseEnter:Connect(function()
		optOutButton.TextColor3 = palette.Line
	end)
	optOutButton.MouseLeave:Connect(function()
		optOutButton.TextColor3 = palette.Footer
	end)

	local optOutActive = false
	applyChromeVisibility = function()
		footer.Visible = not minimized
		optOutButton.Visible = optOutActive and not minimized
	end

	track(inputService.InputBegan:Connect(function(input, gameProcessed)
		if gameProcessed then return end
		if input.KeyCode == Enum.KeyCode.C and inputService:IsKeyDown(Enum.KeyCode.LeftControl) then
			cancel()
		end
	end))

	local revealed, revealTarget = 0, 0
	local halted = false
	task.spawn(function()
		while not closed and not halted do
			if revealed < revealTarget then
				revealed += 1
				local row = rows[revealed]
				row.Visible = true
				tweenService:Create(row, TweenInfo.new(0.18), {TextTransparency = 0}):Play()
			end
			task.wait(0.07)
		end
	end)

	local function answerButton(text, width, order)
		local button = Instance.new('TextButton')
		button.LayoutOrder = order
		button.Size = UDim2.fromOffset(width, 34)
		button.BackgroundColor3 = Color3.fromRGB(18, 18, 18)
		button.BorderSizePixel = 0
		button.AutoButtonColor = false
		button.Modal = true
		button.Text = text
		button.TextColor3 = palette.ButtonIdle
		button.TextSize = 17
		button.Font = Enum.Font.Code
		button.Parent = answers
		local corner = Instance.new('UICorner')
		corner.CornerRadius = UDim.new(0, 4)
		corner.Parent = button
		local stroke = Instance.new('UIStroke')
		stroke.Color = palette.ButtonBorder
		stroke.Thickness = 1
		stroke.Parent = button
		button.MouseEnter:Connect(function()
			stroke.Color = palette.Accent
			button.TextColor3 = palette.Accent
		end)
		button.MouseLeave:Connect(function()
			stroke.Color = palette.ButtonBorder
			button.TextColor3 = palette.ButtonIdle
		end)
		return button
	end

	local function clearAnswers()
		for _, child in answers:GetChildren() do
			if child:IsA('TextButton') or child:IsA('TextBox') then
				child:Destroy()
			end
		end
	end

	console = {}

	function console:SetStatus(text, color, chevron)
		status.Text = '<font color="#9E9E9E">'..(chevron == '<' and '&lt;' or '&gt;')..'</font> <font color="'..(color or palette.AccentHex)..'">'..text..'</font>'
	end

	function console:SetLine(text, color)
		line.Text = text
		line.TextColor3 = color or palette.Line
	end

	function console:SetLicense(text)
		license.Text = text or ''
		local shift = license.Text ~= '' and licenseRow or 0
		if baseWindowHeight + shift ~= windowHeight then
			windowHeight = baseWindowHeight + shift
			line.Position = UDim2.fromOffset(contentPadding, lineY + shift)
			answers.Position = UDim2.fromOffset(contentPadding, answersY + shift)
			applyScale()
		end
	end

	function console:SetProgress(alpha)
		local count = math.clamp(math.floor(alpha * #pistonFace + 0.5), 0, #pistonFace)
		revealTarget = math.max(revealTarget, count)
	end

	function console:IsAborted()
		return aborted
	end

	function console:Ask(question, buttons, timeoutSeconds, fallback, optOut)
		if closed then return fallback end
		self:SetLine(question)
		clearAnswers()

		tooltip.Visible = false

		local choice
		local optOutConnections = {}
		if optOut then
			optOutButton.Text = optOut.text
			optOutButton.TextColor3 = palette.Footer
			table.insert(optOutConnections, optOutButton.MouseButton1Click:Connect(function()
				choice = optOut.key
			end))
			if optOut.tooltip then
				table.insert(optOutConnections, optOutButton.MouseEnter:Connect(function()
					tooltip.Text = optOut.tooltip
					tooltip.Visible = true
				end))
				table.insert(optOutConnections, optOutButton.MouseLeave:Connect(function()
					tooltip.Visible = false
				end))
			end
			optOutActive = true
			applyChromeVisibility()
		end
		for index, def in buttons do
			local button = answerButton(def.text, 132, index)
			if def.tooltip then
				button.MouseEnter:Connect(function()
					tooltip.Text = def.tooltip
					tooltip.Visible = true
				end)
				button.MouseLeave:Connect(function()
					tooltip.Visible = false
				end)
			end
			button.MouseButton1Click:Connect(function()
				choice = def.key
			end)
		end
		answers.Visible = true

		local timeout = os.clock() + (timeoutSeconds or 60)
		repeat task.wait() until choice ~= nil or closed or os.clock() > timeout
		answers.Visible = false
		optOutActive = false
		applyChromeVisibility()
		for _, connection in optOutConnections do
			connection:Disconnect()
		end
		clearAnswers()
		tooltip.Visible = false
		self:SetLine('')
		if choice == nil then
			return fallback
		end
		return choice
	end

	function console:AskKey(opts)
		if closed then return nil end
		clearAnswers()
		tooltip.Visible = false

		local function say(message, kind)
			self:SetLine(message or '', kind == 'err' and palette.Error or (kind == 'ok' and palette.Ok or palette.Line))
		end
		say(opts.message, opts.messageKind)

		local previousFooter = footer.Text
		if opts.footer then
			footer.Text = opts.footer
		end

		local box = Instance.new('TextBox')
		box.LayoutOrder = 1
		box.Size = UDim2.fromOffset(260, 34)
		box.BackgroundColor3 = Color3.fromRGB(18, 18, 18)
		box.BorderSizePixel = 0
		box.ClearTextOnFocus = false
		box.Text = ''
		box.PlaceholderText = opts.placeholder or ''
		box.PlaceholderColor3 = palette.Footer
		box.TextColor3 = palette.Line
		box.TextSize = 16
		box.TextXAlignment = Enum.TextXAlignment.Left
		box.Font = Enum.Font.Code
		box.Parent = answers
		local boxCorner = Instance.new('UICorner')
		boxCorner.CornerRadius = UDim.new(0, 4)
		boxCorner.Parent = box
		local boxStroke = Instance.new('UIStroke')
		boxStroke.Color = palette.ButtonBorder
		boxStroke.Thickness = 1
		boxStroke.Parent = box
		local boxPadding = Instance.new('UIPadding')
		boxPadding.PaddingLeft = UDim.new(0, 10)
		boxPadding.PaddingRight = UDim.new(0, 10)
		boxPadding.Parent = box
		box.Focused:Connect(function()
			boxStroke.Color = palette.Accent
		end)
		box.FocusLost:Connect(function()
			boxStroke.Color = palette.ButtonBorder
		end)

		local accepted
		local busy = false
		local function submit()
			if busy or closed or accepted then return end
			busy = true
			local key = trim(box.Text)
			if opts.onSubmit(key, say) then
				accepted = key
			end
			busy = false
		end

		local function hint(button, text)
			if not text then return end
			button.MouseEnter:Connect(function()
				footer.Text = text
			end)
			button.MouseLeave:Connect(function()
				footer.Text = opts.footer or previousFooter
			end)
		end

		local order = 1
		for _, link in opts.links or {} do
			order += 1
			local button = answerButton(link.text, link.width or 105, order)
			hint(button, link.tooltip)
			button.MouseButton1Click:Connect(function()
				link.onClick(say)
			end)
		end

		if opts.onPaste then
			order += 1
			local paste = answerButton(opts.pasteText, 95, order)
			hint(paste, opts.pasteTip)
			paste.MouseButton1Click:Connect(function()
				local text = opts.onPaste(say)
				if text then
					box.Text = text
				end
			end)
		end

		order += 1
		local submitButton = answerButton(opts.submitText, 115, order)
		hint(submitButton, opts.submitTip)
		submitButton.MouseButton1Click:Connect(submit)

		order += 1
		local help = answerButton(opts.helpText, 110, order)
		hint(help, opts.helpTip)
		help.MouseButton1Click:Connect(function()
			opts.onHelp(say)
		end)

		box.FocusLost:Connect(function(enterPressed)
			if enterPressed then
				submit()
			end
		end)

		answers.Visible = true
		repeat task.wait() until accepted or closed

		answers.Visible = false
		clearAnswers()
		footer.Text = previousFooter
		self:SetLine('')
		return accepted
	end

	function console:Finish(message, seconds)
		finished = true
		if closed then return end
		self:SetProgress(1)
		local drawn = os.clock() + 2
		repeat task.wait() until revealed >= #pistonFace or closed or os.clock() > drawn
		task.wait(0.2)
		if closed then return end
		self:SetStatus('DONE')
		seconds = seconds or 5
		local deadline = os.clock() + seconds
		task.spawn(function()
			while not closed do
				local left = math.max(0, math.ceil(deadline - os.clock()))
				self:SetLine(message..' Loader will close in '..left..'s.')
				if left <= 0 then break end
				task.wait(0.2)
			end
			destroy()
		end)
	end

	function console:Halt()
		halted = true
	end

	function console:Fail(err)
		if closed then return end
		self:SetStatus('FAILED', '#E15046')
		line.TextWrapped = true
		line.TextYAlignment = Enum.TextYAlignment.Top
		line.Size = UDim2.new(1, -contentPadding * 2, 0, answersY + 34 - lineY)
		self:SetLine(err, palette.Error)
		self:Halt()
		for index, text in pistonFailedEyes do
			rows[index].Text = asciiRichText(text, index)
		end
		for index = revealed + 1, #rows do
			local row = rows[index]
			row.Visible = true
			tweenService:Create(row, TweenInfo.new(0.18), {TextTransparency = 0}):Play()
		end
		revealed = #rows
	end

	shared.PistonwareLoaderTeardown = destroy

	return console
end

local function createHeadlessConsole()
	local console = {}
	function console:SetStatus() end
	function console:SetLine() end
	function console:SetLicense() end
	function console:SetProgress() end
	function console:Finish() end
	function console:Fail(err)
		pcall(function()
			local text = tostring(err or 'Loader stopped')
			local copied = text:find('(copied to clipboard)', 1, true) ~= nil
			text = text:gsub('%s*%(copied to clipboard%)%s*$', '')
			if #text > 180 then text = text:sub(1, 177)..'...' end
			if copied then text = text..' (copied to clipboard)' end
			game:GetService('StarterGui'):SetCore('SendNotification', {Title = 'Pistonware', Text = text, Duration = 15})
		end)
	end
	function console:Halt() end
	function console:IsAborted() return false end
	function console:Ask(question, buttons, timeoutSeconds, fallback)
		return fallback
	end
	function console:AskKey()
		return nil
	end
	return console
end

local isReload = shared.slinkyreload and true or false

local console
local consoleOk, consoleResult = xpcall(function()
	return isReload and createHeadlessConsole() or createConsole()
end, errorTrace)
if consoleOk then
	console = consoleResult
else
	console = createHeadlessConsole()
	stopExecution(console, 'console.create', consoleResult, consoleResult)
	return
end
logger:bindConsole(console)
logger:info('console.ready', isReload and 'headless console ready' or 'console ready', {reload = isReload})

console:SetStatus('AUTHENTICATING', nil, '<')
console:SetLine('Checking your key...')
console:SetProgress(0.08)

--[[ Key gate bypassed (Upgraded: multi-env script_key + full Luarmor SDK shim + Anti-Kick) ]]
do
	local function authenticate(key)
		script_key = key
		pcall(function() getgenv().script_key = key end)
		pcall(function() _G.script_key = key end)
		pcall(function()
			local fenv = getfenv and getfenv(0)
			if type(fenv) == 'table' then fenv.script_key = key end
		end)
		-- Đẩy script_key vào môi trường global của các chunk compiled bởi loadstring
		pcall(function()
			local pub = loadstring('local k = ...; script_key = k; if _G then _G.script_key = k end')
			if type(pub) == 'function' then
				pub(key)
			end
		end)
		shared.PistonwareKey = key
		shared.PistonwareKeyExpire = -1
		shared.PistonwareAuthenticated = true
	end

	local fakeSdkSource = [[
		local sdk = {
			script_id = '',
			check_key = function(k)
				return {
					code = 'KEY_VALID',
					message = 'Valid',
					data = { auth_expire = -1, note = 'unlocked' }
				}
			end,
			load_script = function()
				return true
			end
		}
		return setmetatable(sdk, {
			__index = function()
				return function() return true end
			end
		})
	]]

	local function isLuarmorSdkUrl(url)
		local u = tostring(url or ''):lower()
		return u:find('sdkapi%-public%.luarmor%.net', 1, false) ~= nil
			or (u:find('luarmor%.net', 1, false) ~= nil and u:find('library%.lua', 1, false) ~= nil)
	end

	local function isAuthKickMessage(msg)
		local m = tostring(msg or ''):lower()
		return m:find('auth error', 1, true) ~= nil
			or m:find('script_key', 1, true) ~= nil
			or m:find('no key found', 1, true) ~= nil
			or m:find('invalid key', 1, true) ~= nil
			or m:find('hwid', 1, true) ~= nil
			or m:find('luarmor', 1, true) ~= nil
	end

	if not shared.PistonwareLuarmorHooked then
		shared.PistonwareLuarmorHooked = true
		local wrap = type(newcclosure) == 'function' and newcclosure or function(fn) return fn end
		local localPlayer = cloneref(game:GetService('Players')).LocalPlayer

		-- 1. Hook __namecall: chặn gọi SDK Luarmor & chặn :Kick() khi lỗi Auth
		if type(hookmetamethod) == 'function' and type(getnamecallmethod) == 'function' then
			pcall(function()
				local oldNamecall
				oldNamecall = hookmetamethod(game, '__namecall', wrap(function(self, ...)
					local method = getnamecallmethod()
					if self == game and (method == 'HttpGet' or method == 'HttpGetAsync') then
						local url = (...)
						if isLuarmorSdkUrl(url) then
							return fakeSdkSource
						end
					elseif method == 'Kick' or method == 'kick' then
						local lp = localPlayer or game:GetService('Players').LocalPlayer
						if self == lp and isAuthKickMessage((...)) then
							warn('[Pistonware Bypass] Đã chặn Auth Kick (:Kick):', ...)
							return nil
						end
					end
					return oldNamecall(self, ...)
				end))
			end)
		end

		-- 2. Hook gọi hàm trực tiếp: game.HttpGet, request/http_request và Player.Kick
		if type(hookfunction) == 'function' then
			pcall(function()
				local oldHttpGet
				oldHttpGet = hookfunction(game.HttpGet, wrap(function(self, url, ...)
					if isLuarmorSdkUrl(url) then
						return fakeSdkSource
					end
					return oldHttpGet(self, url, ...)
				end))
			end)

			pcall(function()
				local lp = localPlayer or game:GetService('Players').LocalPlayer
				if lp and type(lp.Kick) == 'function' then
					local oldKick
					oldKick = hookfunction(lp.Kick, wrap(function(self, msg, ...)
						local currentLp = localPlayer or game:GetService('Players').LocalPlayer
						if self == currentLp and isAuthKickMessage(msg) then
							warn('[Pistonware Bypass] Đã chặn Auth Kick (.Kick):', msg)
							return nil
						end
						return oldKick(self, msg, ...)
					end))
				end
			end)

			local reqCandidates = {
				request,
				http_request,
				httprequest,
				type(syn) == 'table' and syn.request or nil,
				type(http) == 'table' and http.request or nil
			}
			for i = 1, 5 do
				local reqFn = reqCandidates[i]
				if type(reqFn) == 'function' then
					pcall(function()
						local oldReq
						oldReq = hookfunction(reqFn, wrap(function(reqData, ...)
							local targetUrl = type(reqData) == 'table' and (reqData.Url or reqData.url) or tostring(reqData)
							if isLuarmorSdkUrl(targetUrl) then
								return {
									Success = true,
									StatusCode = 200,
									StatusMessage = 'OK',
									Headers = {},
									Body = fakeSdkSource
								}
							end
							return oldReq(reqData, ...)
						end))
					end)
				end
			end
		end
	end

	authenticate('PISTONWARE_UNLOCKED')
	logger:info('key.bypass', 'key gate bypassed locally (multi-env + anti-kick)')

	phase('key gate')
	console:SetStatus('INJECTING')
	if PUBLIC_BUILD then
		console:SetLicense(t('license_lifetime'))
	end
	console:SetLine('Injecting into ROBLOX...')
	console:SetProgress(0.12)
end

do
	local queueTeleport
	local resolved, resolveError = pcall(function()
		local function callable(value)
			if type(value) == 'function' then return true end
			if type(value) ~= 'table' and type(value) ~= 'userdata' then return false end
			local ok, meta = pcall(getmetatable, value)
			return ok and type(meta) == 'table' and rawget(meta, '__call') ~= nil
		end
		local function lookIn(env)
			if type(env) ~= 'table' then return nil end
			for _, name in {'queue_on_teleport', 'queueonteleport', 'queueteleport'} do
				local ok, value = pcall(function() return env[name] end)
				if ok and callable(value) then return value, name end
			end
			for _, library in {'syn', 'fluxus'} do
				local ok, value = pcall(function()
					local tbl = env[library]
					return type(tbl) == 'table' and tbl.queue_on_teleport or nil
				end)
				if ok and callable(value) then return value, library..'.queue_on_teleport' end
			end
			return nil
		end

		local plain = {}
		pcall(function()
			plain = {
				queue_on_teleport = queue_on_teleport,
				queueonteleport = queueonteleport,
				queueteleport = queueteleport,
				syn = syn,
				fluxus = fluxus
			}
		end)
		local genv, renv, readonly
		pcall(function() genv = getgenv() end)
		pcall(function() renv = getrenv() end)
		if type(genv) ~= 'table' then genv = nil end
		if type(renv) ~= 'table' then renv = nil end
		pcall(function() readonly = isreadonly end)
		if type(readonly) ~= 'function' and genv then
			pcall(function() readonly = genv.isreadonly end)
		end

		local found, name = lookIn(plain)
		local foundAs = name
		if not found then
			found, name = lookIn(genv)
			foundAs = name and 'getgenv().'..name
		end
		if not found then
			found, name = lookIn(renv)
			foundAs = name and 'getrenv().'..name
		end
		if not found then return end
		if type(found) ~= 'function' then
			local callableValue = found
			found = function(...)
				return callableValue(...)
			end
		end
		queueTeleport = found

		local function writable(env)
			if type(env) ~= 'table' or (renv and rawequal(env, renv)) then return false end
			local frozenOk, frozen = pcall(table.isfrozen, env)
			if frozenOk and frozen then return false end
			if type(readonly) == 'function' then
				local readOk, isRead = pcall(readonly, env)
				if readOk and isRead then return false end
			end
			return true
		end
		local filled = {}
		local function fill(env, label, reader)
			if not writable(env) then return end
			for _, standard in {'queue_on_teleport', 'queueonteleport'} do
				pcall(function()
					if env[standard] == nil and (reader or env)[standard] == nil then
						env[standard] = found
						table.insert(filled, label..standard)
					end
				end)
			end
		end
		pcall(function()
			if queue_on_teleport == nil then
				queue_on_teleport = found
				table.insert(filled, 'queue_on_teleport')
			end
		end)
		pcall(function()
			if queueonteleport == nil then
				queueonteleport = found
				table.insert(filled, 'queueonteleport')
			end
		end)
		fill(genv, 'getgenv().')

		local compilers = {
			function(source, chunkName)
				return loadstring(source, chunkName)
			end,
			function(source, chunkName)
				local ok, chunk = pcall(loadstring, source, chunkName)
				return ok and chunk or nil
			end
		}
		local function sees(compile)
			local ok, chunk = pcall(compile, 'return queue_on_teleport', 'teleport-check')
			if not ok or type(chunk) ~= 'function' then return nil end
			local ran, value = pcall(chunk)
			return ran and callable(value), chunk
		end
		local publish = 'local found = ...\nlocal names = {}\n'
			..'if queue_on_teleport == nil then queue_on_teleport = found names[#names + 1] = "queue_on_teleport" end\n'
			..'if queueonteleport == nil then queueonteleport = found names[#names + 1] = "queueonteleport" end\n'
			..'return names'
		local checked, unseen = 0, 0
		for _, compile in compilers do
			local seen, probe = sees(compile)
			if seen ~= nil then
				checked += 1
				if not seen then
					local wrote
					pcall(function()
						local ran, names = pcall(compile(publish, 'teleport-publish'), found)
						if ran and type(names) == 'table' and #names > 0 then wrote = names end
					end)
					seen, probe = sees(compile)
					if seen and wrote then
						for _, standard in wrote do
							table.insert(filled, 'chunk globals.'..tostring(standard))
						end
					end
					if seen == false and wrote then
						local envOk, env = pcall(getfenv, probe)
						if envOk and type(env) == 'table' then
							local metaOk, meta = pcall(getmetatable, env)
							if metaOk and type(meta) == 'table' then
								fill(rawget(meta, '__index'), 'chunk env parent.', env)
							end
						end
						seen = sees(compile)
					end
				end
				if not seen then unseen += 1 end
			end
		end

		pistonwareBuffer.print('teleport.lookup', 'teleport queue found as '..foundAs, {
			filled = #filled > 0 and table.concat(filled, ', ')
				or (unseen > 0 and 'none (nothing would take it)' or 'none (nothing was missing)')
		})
		if checked == 0 then
			pistonwareBuffer.warn('teleport.publish', 'no check chunk would compile, so whether main.lua and the game files can see queue_on_teleport is unknown')
		elseif unseen > 0 then
			pistonwareBuffer.warn('teleport.publish', 'a chunk compiled here still cannot see queue_on_teleport, so main.lua and the game files will report no teleport support')
		end
	end)
	if not resolved then
		pistonwareBuffer.error('teleport.lookup', tostring(resolveError))
	end

	local function scrub(text)
		text = tostring(text)
		local key = rawget(shared, 'PistonwareKey')
		if type(key) == 'string' and key ~= '' then
			text = text:gsub((key:gsub('%p', '%%%0')), '<redacted>')
		end
		return text
	end

	local fallbackOk, fallbackError = pcall(function()
		if type(queueTeleport) ~= 'function' then
			pistonwareBuffer.warn('teleport.unsupported', 'this executor has no queue_on_teleport; pistonware will not re-inject after a teleport')
			return
		end
		local previous = rawget(shared, 'PistonwareDevTeleportConnection')
		if previous then
			rawset(shared, 'PistonwareDevTeleportConnection', nil)
			pcall(function() previous:Disconnect() end)
		end
		rawset(shared, 'PistonwareTeleportQueued', nil)
		rawset(shared, 'PistonwareTeleportOwned', nil)

		local body = [==[
shared.slinkyreload = true
local carriedKey = rawget(shared, 'PistonwareKey')
local function crumb(text)
	pcall(function()
		text = tostring(text)
		for _, key in {carriedKey, rawget(shared, 'PistonwareKey')} do
			if type(key) == 'string' and key ~= '' then
				text = text:gsub((key:gsub('%p', '%%%0')), '<redacted>')
			end
		end
		local line = os.date('!%Y-%m-%dT%H:%M:%SZ')..' [loader fallback] '..text..'\n'
		if type(appendfile) == 'function' and isfile('pistonware_teleport.log') then
			appendfile('pistonware_teleport.log', line)
		else
			writefile('pistonware_teleport.log', line)
		end
	end)
end
crumb('queued script started in place '..tostring(game.PlaceId))
pcall(rawset, shared, 'PistonwareSessionRejected', nil)
pcall(rawset, shared, 'PistonwareLoaderBoot', nil)
local chunk, from
do
	local readOk, unlockedCached = pcall(readfile, 'pistonware/loader_unlocked.lua')
	if readOk and type(unlockedCached) == 'string' and unlockedCached ~= '' then
		local compileError
		chunk, compileError = loadstring(unlockedCached, 'loader_unlocked')
		if chunk then
			from = 'pistonware/loader_unlocked.lua'
		else
			crumb('pistonware/loader_unlocked.lua did not compile: '..tostring(compileError))
		end
	end
end
for attempt = 1, (chunk and 0 or 3) do
	local fetched, source = pcall(function()
		return game:HttpGet('https://raw.githubusercontent.com/themagicpiston/pistonware/refs/heads/'..loaderBranch..'/loader.lua', true)
	end)
	if fetched and type(source) == 'string' and source ~= '' and source ~= '404: Not Found' then
		local compileError
		chunk, compileError = loadstring(source, 'loader')
		if chunk then
			from = 'the '..loaderBranch..' branch'
			break
		end
		crumb('the downloaded loader.lua did not compile (attempt '..attempt..'): '..tostring(compileError))
	else
		crumb('loader.lua could not be downloaded (attempt '..attempt..'): '..tostring(source):sub(1, 200))
	end
	if attempt < 3 then task.wait(attempt) end
end
if not chunk then
	local readOk, cached = pcall(readfile, 'pistonware/loader.lua')
	if readOk and type(cached) == 'string' and cached ~= '' then
		local compileError
		chunk, compileError = loadstring(cached, 'loader')
		if chunk then
			from = 'pistonware/loader.lua'
		else
			crumb('pistonware/loader.lua did not compile: '..tostring(compileError))
		end
	else
		crumb('pistonware/loader.lua could not be read')
	end
end
if not chunk then
	crumb('no loader to run; nothing was loaded')
	return
end
crumb('running loader.lua from '..from)
local ran, runError = pcall(chunk)
crumb(ran and 'loader.lua finished' or ('loader.lua errored: '..tostring(runError)))
local hold = shared.PistonwareDodgeHold
if not ran and type(hold) == 'table' and not hold.claimed and type(hold.release) == 'function' then
	pcall(hold.release)
	crumb('released the AutoQueueDodge hold')
end
]==]

		task.spawn(function()
			local ok, err = pcall(function()
				local playersService = cloneref(game:GetService('Players'))
				local deadline = os.clock() + 120
				while not playersService.LocalPlayer and os.clock() < deadline do
					task.wait()
				end
				local localPlayer = playersService.LocalPlayer
				if not localPlayer then
					pistonwareBuffer.warn('teleport.fallback', 'no LocalPlayer; the teleport fallback is not connected')
					return
				end
				local queuedHere, stoodDown = false, false
				local connection = localPlayer.OnTeleport:Connect(function(state)
					if state == Enum.TeleportState.Failed then return end
					task.defer(function()
						if queuedHere then return end
						local standDown
						if rawget(shared, 'PistonwareTeleportQueued') or rawget(shared, 'PistonwareTeleportOwned') then
							standDown = 'main.lua has this teleport; nothing queued here'
						elseif rawget(shared, 'SlinkyIndependent') then
							standDown = 'an independent session; nothing queued here'
						else
							local abortedOk, aborted = pcall(function() return console:IsAborted() end)
							if abortedOk and aborted == true and not loaderStopped then
								standDown = 'the boot was cancelled; nothing queued here'
							end
						end
						if standDown then
							if not stoodDown then
								stoodDown = true
								pistonwareBuffer.print('teleport.fallback', standDown)
							end
							return
						end
						rawset(shared, 'PistonwareTeleportQueued', true)
						local queued, queueError = pcall(function()
							local function quote(value)
								return string.format('%q', tostring(value))
							end
							local lines = {}
							local key = rawget(shared, 'PistonwareKey')
							if type(key) == 'string' and key ~= '' then
								table.insert(lines, 'script_key = '..quote(key))
								table.insert(lines, 'rawset(shared, "PistonwareKey", '..quote(key)..')')
							end
							table.insert(lines, 'shared.PistonwareChannel = '..quote(release.channel))
							local profile = rawget(shared, 'SlinkyCustomProfile')
							if type(profile) ~= 'string' or profile == '' then
								local slinky = rawget(shared, 'slinky')
								profile = type(slinky) == 'table' and slinky.loaded and slinky.profile or nil
							end
							if type(profile) == 'string' and profile ~= '' then
								table.insert(lines, 'shared.SlinkyCustomProfile = '..quote(profile))
							end
							local branch = tostring(release.branch or 'main')
							if not branch:match('^[%w%-_%.]+$') then branch = 'main' end
							table.insert(lines, 'local loaderBranch = '..quote(branch))
							table.insert(lines, body)
							local tokenPath = 'pistonware/teleport_token_'..tostring(localPlayer.UserId)..'.txt'
							local token = tostring(game.JobId)..'-'..tostring(os.clock())..'-'..tostring(math.random(1, 2147483647))
							if pcall(writefile, tokenPath, token) then
								table.insert(lines, 1, 'do local tokenOk, tokenNow = pcall(readfile, '..quote(tokenPath)..')\n'
									..'if tokenOk and tokenNow ~= '..quote(token)..' then return end\n'
									..'pcall(writefile, '..quote(tokenPath)..', "") end')
							end
							queueTeleport(table.concat(lines, '\n'))
						end)
						if queued then
							queuedHere = true
							pistonwareBuffer.print('teleport.queued', 'main.lua did not queue this teleport; queued loader.lua instead')
						else
							rawset(shared, 'PistonwareTeleportQueued', nil)
							pistonwareBuffer.error('teleport.queue', scrub(queueError))
						end
					end)
				end)
				local stale = rawget(shared, 'PistonwareDevTeleportConnection')
				if stale and stale ~= connection then
					pcall(function() stale:Disconnect() end)
				end
				rawset(shared, 'PistonwareDevTeleportConnection', connection)
				pistonwareBuffer.print('teleport.fallback', 'connected; the loader is queued if main.lua does not take a teleport')
			end)
			if not ok then
				pistonwareBuffer.error('teleport.fallback', scrub(err))
			end
		end)
	end)
	if not fallbackOk then
		pcall(pistonwareBuffer.error, 'teleport.fallback', scrub(fallbackError))
	end
end

local foldersOk, foldersError = xpcall(function()
	freshInstall = not isfolder('pistonware')
	for _, folder in {'pistonware', 'pistonware/games', 'pistonware/profiles', 'pistonware/assets', 'pistonware/libraries'} do
		if not isfolder(folder) then
			makefolder(folder)
		end
	end
end, errorTrace)
if not foldersOk then
	stopExecution(console, 'filesystem.setup', foldersError, foldersError)
	return
end
markPistonwareBufferFilesystemReady()
pcall(function()
	if type(writefile) == 'function' and shared.PistonwareUnlockedSource then
		writefile('pistonware/loader_unlocked.lua', shared.PistonwareUnlockedSource)
	end
end)
logger:addFile('pistonware/loader.log')
telemetry:addFile('pistonware/loader_telemetry.jsonl')

local releaseOk, releaseError = resolveRelease()
if not releaseOk then
	stopExecution(console, 'version.resolve', releaseError, errorTrace(releaseError))
	return
end
console:SetLine(('Loading %s (%s)...'):format(release.channel, release.version))

local bootPendingPath
pcall(function()
	local players = cloneref(game:GetService('Players'))
	local deadline = os.clock() + 5
	while not players.LocalPlayer and os.clock() < deadline do
		task.wait()
	end
	if players.LocalPlayer then
		bootPendingPath = 'pistonware/bootpending_'..tostring(players.LocalPlayer.UserId)..'.txt'
	end
end)
local repairing = false
if bootPendingPath then
	pcall(function()
		repairing = isfile(bootPendingPath) and readfile(bootPendingPath) ~= ''
	end)
end
if repairing and release.fromMarker then
	local rawUp = false
	pcall(function()
		local res = httpGet(projectRawUrl('main.lua'), true)
		rawUp = not unusableBody('main.lua', res) and loadstring(res) ~= nil
	end)
	if not rawUp then
		repairing = false
		logger:warn('cache.repair', 'the last boot did not finish, but GitHub is out of reach; a later run repairs')
	end
end
if repairing then
	repairFallback = release.cacheReady == true
	release.repairFallback = repairFallback
	release.cacheReady = false
	pcall(writefile, 'pistonware/filecheck.json', '{}')
	logger:warn('cache.repair', 'the last boot did not finish; fetching every cached file again')
	console:SetLine('Repairing files after an incomplete load...')
end

local updateDone = isDeveloper or (isReload and release.cacheReady)
local cacheReconciled = false
if not updateDone then
	task.spawn(function()
		local updateOk, updateError = xpcall(function()
			return updateCachedFiles(function(completed, total)
				console:SetLine('Updating files ('..completed..'/'..total..')...')
				console:SetProgress(0.4 + 0.06 * (completed / math.max(total, 1)))
			end)
		end, errorTrace)
		if not updateOk then
			stopExecution(console, 'cache.update', updateError, updateError)
		elseif updateError == true then
			cacheReconciled = true
		end
		updateDone = true
	end)
else
	if not isReload then
		task.spawn(fetchRepoTree)
	end
end

do
	local playersService = cloneref(game:GetService('Players'))
	local deadline = os.clock() + 120
	repeat task.wait() until game:IsLoaded() or console:IsAborted() or os.clock() > deadline
	console:SetProgress(0.24)
	repeat task.wait() until playersService.LocalPlayer or console:IsAborted() or os.clock() > deadline
	if shared.slinky then
		task.wait(0.25)
	end
	console:SetProgress(0.4)
end
phase('waiting for ROBLOX')
if console:IsAborted() or loaderStopped then deleteInstall() return end

if not updateDone then
	console:SetLine('Checking for updates...')
	joinBatch(function() return updateDone end, 60)
	console:SetLine('')
	if console:IsAborted() or loaderStopped then deleteInstall() return end
end
phase('update check')
console:SetProgress(0.46)

local function countProfiles()
	local count = 0
	for _, path in listfiles('pistonware/profiles') do
		local name = tostring(path):gsub('\\', '/'):match('[^/]*$')
		if (name:match('%.json$') and name ~= 'settings.json') or name:match('%d%.txt$') then
			count += 1
		end
	end
	return count
end

local firstRunProfiles = false
pcall(function()
	firstRunProfiles = countProfiles() == 0
end)

local syncOptedOut = false
pcall(function()
	syncOptedOut = isfile('pistonware/optout.txt')
end)
local declinedDownload = false
pcall(function()
	if isfile('pistonware/profiles/profilecheck.txt') then
		declinedDownload = trim(readfile('pistonware/profiles/profilecheck.txt')) == 'false'
	end
end)
declinedDownload = declinedDownload or syncOptedOut

local wantsDownload = true
if firstRunProfiles and not declinedDownload then
	console:SetProgress(0.47)
	local ok, res = pcall(function()
		return console:Ask('Would you like to download the latest config?', {
			{text = 'Yes', key = true, tooltip = 'Downloads the Blatant and Legit configs from GitHub'},
			{text = 'No', key = 'no', tooltip = 'Starts on default settings and stops asking on future runs'}
		}, 60, true)
	end)
	if console:IsAborted() then deleteInstall() return end
	wantsDownload = ok and res == true
	if ok and res == 'no' then
		declinedDownload = true
		pcall(writefile, 'pistonware/profiles/profilecheck.txt', 'false')
		pcall(writefile, 'pistonware/optout.txt', 'true')
		syncOptedOut = true
	end
end
console:SetProgress(0.53)

local downloadedConfigs = false
if firstRunProfiles and not declinedDownload and wantsDownload then
	console:SetLine('Downloading configs...')
	local synced = false
	pcall(function()
		local body = fetchProfilesListing()
		if body then
			synced = downloadProfilesListing(body, nil, function(completed, total)
				console:SetLine('Downloading configs ('..completed..'/'..total..')...')
				console:SetProgress(0.53 + 0.2 * (completed / math.max(total, 1)))
			end)
		end
	end)
	if synced then
		pcall(function()
			downloadedConfigs = countProfiles() > 0
		end)
	end
	if downloadedConfigs then
		pcall(function()
			local commit = profilesFingerprint()
			if commit then
				writefile('pistonware/profiles/profilecommit.txt', commit)
			end
		end)
	end
end
if console:IsAborted() then deleteInstall() return end

if not firstRunProfiles and not declinedDownload and not isReload and not syncOptedOut then
	local latestCommit, cachedCommit
	pcall(function()
		latestCommit = profilesFingerprint()
		cachedCommit = isfile('pistonware/profiles/profilecommit.txt') and readfile('pistonware/profiles/profilecommit.txt'):gsub('%s', '') or nil
	end)

	if latestCommit and cachedCommit and #cachedCommit == 40 and cachedCommit:match('^%x+$') then
		pcall(writefile, 'pistonware/profiles/profilecommit.txt', latestCommit)
		cachedCommit = latestCommit
	end

	if latestCommit and latestCommit ~= cachedCommit then
		console:SetProgress(0.6)
		local ok, wantsSync = pcall(function()
			return console:Ask('Would you like to sync to the latest config?', {
				{text = 'Yes', key = true, tooltip = 'Replaces the shipped configs with the newer ones on GitHub'},
				{text = 'No', key = 'no', tooltip = 'Keeps the configs you have and does not ask again'}
			}, 60, false, {text = 'Do not ask me again', key = 'optout', tooltip = 'Keeps the configs you have and never asks again'})
		end)
		if console:IsAborted() then deleteInstall() return end
		if ok and (wantsSync == 'optout' or wantsSync == 'no') then
			pcall(writefile, 'pistonware/optout.txt', 'true')
			syncOptedOut = true
			declinedDownload = true
		end
		if ok and wantsSync == true then
			console:SetLine('Syncing configs...')

			local lastProfile
			pcall(function()
				local live = shared.slinky and shared.slinky.profile
				if type(live) == 'string' and live ~= '' then
					lastProfile = live
					return
				end

				local guipath, key = 'pistonware/profiles/settings.json', 'profile'
				if not isfile(guipath) then
					guipath, key = 'pistonware/profiles/'..game.GameId..'.gui.txt', 'Profile'
				end
				if not isfile(guipath) then return end
				local guidata = cloneref(game:GetService('HttpService')):JSONDecode(readfile(guipath))
				if type(guidata) == 'table' and type(guidata[key]) == 'string' and guidata[key] ~= '' then
					lastProfile = guidata[key]
				end
			end)

			pcall(function()
				if shared.slinky then
					pcall(function() shared.slinky:unload() end)
					shared.slinky = nil
				end
				local body = fetchProfilesListing()
				local treeSha = repoTree and repoTree.sha
				if body and treeSha then
					local synced = downloadProfilesListing(body, treeSha, function(completed, total)
						console:SetLine('Syncing configs ('..completed..'/'..total..')...')
						console:SetProgress(0.6 + 0.13 * (completed / math.max(total, 1)))
					end)
					if synced then
						writefile('pistonware/profiles/profilecommit.txt', latestCommit)
					else
						logger:warn('profiles.sync', 'profile sync did not complete; retrying on the next run')
					end
				end
			end)
			if console:IsAborted() then deleteInstall() return end

			if lastProfile then
				shared.SlinkyCustomProfile = lastProfile
			end
		end
	end
end
phase('config download/sync')
console:SetProgress(0.73)

if downloadedConfigs then
	local ok, choice = pcall(function()
		return console:Ask('Which config would you like to load by default?', {
			{text = 'Blatant', key = 'blatant', tooltip = 'Makes Blatant your default config: everything on, obvious'},
			{text = 'Legit', key = 'legit', tooltip = 'Makes Legit your default config: toned down to look normal'}
		}, 120, nil)
	end)
	if console:IsAborted() then deleteInstall() return end
	if ok and type(choice) == 'string' then
		shared.SlinkyCustomProfile = choice
	end
end

phase('config prompt')
console:SetProgress(0.8)
console:SetLine('Loading pistonware...')
local injecting = true
task.spawn(function()
	local alpha = 0.8
	while injecting and alpha < 0.93 do
		task.wait(0.6)
		if not injecting then break end
		alpha += 0.02
		console:SetProgress(alpha)
	end
end)

if not bootPendingPath then
	pcall(function()
		local player = cloneref(game:GetService('Players')).LocalPlayer
		if player then
			bootPendingPath = 'pistonware/bootpending_'..tostring(player.UserId)..'.txt'
		end
	end)
end
shared.PistonwareBootPending = bootPendingPath
if bootPendingPath then
	pcall(writefile, bootPendingPath, tostring(os.time())..' '..tostring(release.version))
end

local ok, result = xpcall(function()
	local source, chunk = downloadFile('pistonware/main.lua', nil, 'main')
	local compileError
	if not chunk then
		chunk, compileError = loadstring(source, 'main')
	end
	if not chunk then
		error(compileError or 'main.lua did not compile', 0)
	end
	return chunk()
end, errorTrace)
injecting = false
phase('main.lua')
stopHoldingLogs()
shared.slinkyreload = nil
shared.PistonwareLoaderBoot = nil

if console:IsAborted() then
	if shared.slinky then
		pcall(function() shared.slinky:unload() end)
	end
	shared.SlinkyCustomProfile = nil
	deleteInstall()
	return
end

if ok then
	local cacheSound = not cacheWriteFailed and not shared.PistonwareCacheWriteFailed and not shared.PistonwareBootFailed
	if (release.cacheReady or cacheReconciled or isDeveloper) and cacheSound then
		persistReleaseMarker()
	elseif not cacheSound then
		logger:warn('version.marker', 'release marker held back: a cache write did not land or the boot did not finish')
	end
	logger:info('loader.complete', 'injection succeeded', {
		channel = release.channel,
		version = release.version
	})
	console:Finish('Injected successfully.', 5)
	return result
end

local failure = 'Injection failed: '..safeText(result, 3000)
local copied = pcall(function() setclipboard(failure) end)
stopExecution(console, 'main.load', result, result, failure..(copied and '\n\n(copied to clipboard)' or ''))
