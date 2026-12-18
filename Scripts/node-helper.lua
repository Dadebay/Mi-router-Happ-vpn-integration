#!/usr/bin/lua5.3
-- Rank saved Shadowsocks profiles or verify a local SOCKS listener end to end.
local base = "/etc/happvpn"

local function profile_exists(tag)
    if not tag:match("^ss%-%d+$") then return false end
    local file = io.open(base .. "/profiles/" .. tag .. ".json", "r")
    if not file then return false end
    file:close()
    return true
end

if arg[1] == "rank" then
    local input = io.open("/tmp/happvpn/probe-results.tsv", "r")
    if not input then os.exit(1) end
    local candidates = {}
    local now = os.time()
    for line in input:lines() do
        local tag, alive, delay, measured = line:match("^(ss%-%d+)%s+(%d)%s+(%d+)%s+(%d+)$")
        delay, measured = tonumber(delay), tonumber(measured)
        if tag and alive == "1" and delay and measured
            and delay >= 0 and measured <= now and now - measured <= 2700
            and profile_exists(tag) then
            candidates[#candidates + 1] = { tag = tag, delay = delay }
        end
    end
    input:close()
    table.sort(candidates, function(a, b)
        if a.delay == b.delay then return a.tag < b.tag end
        return a.delay < b.delay
    end)
    for index = 1, #candidates do print(candidates[index].tag) end
    os.exit(#candidates > 0 and 0 or 1)
end

if arg[1] == "line" then
    -- Does the internet line itself work? Exit 1 when no server address (nor 8.8.8.8) takes a TCP
    -- connection: then no server is to blame. All at once, so the answer takes 5 s at most.
    local socket = require("socket")
    local file = assert(io.open("/etc/happvpn/sing-box.json"))
    local hosts, waiting = {["8.8.8.8"] = true}, {}
    for host in file:read("*a"):gmatch('"server":%s*"(%d+%.%d+%.%d+%.%d+)"') do hosts[host] = true end
    file:close()
    for host in pairs(hosts) do
        local client = assert(socket.tcp())
        client:settimeout(0)
        client:connect(host, 443)
        waiting[#waiting + 1] = client
    end
    local deadline = socket.gettime() + 5
    while #waiting > 0 and socket.gettime() < deadline do
        local _, ready = socket.select(nil, waiting, deadline - socket.gettime())
        for _, client in ipairs(ready) do
            if client:getpeername() then os.exit(0) end
            for index, other in ipairs(waiting) do
                if other == client then table.remove(waiting, index) break end
            end
        end
    end
    os.exit(1)
end

if arg[1] ~= "check" and arg[1] ~= "check-ms" and arg[1] ~= "steady" then
    io.stderr:write("usage: node-helper.lua {rank|line|check|check-ms|steady PORT}\n")
    os.exit(2)
end

local port = tonumber(arg[2])
if not port or port < 1 or port > 65535 then os.exit(2) end
local socket = require("socket")
local client = assert(socket.tcp())
client:settimeout(10)
local started = socket.gettime()

local function fetch(host, path)
    assert(client:connect("127.0.0.1", port))
    assert(client:send(string.char(5, 1, 0)))
    assert(client:receive(2) == string.char(5, 0), "SOCKS handshake failed")
    assert(client:send(string.char(5, 1, 0, 3, #host) .. host .. string.char(0, 80)))
    local reply = assert(client:receive(4))
    assert(reply:byte(1) == 5 and reply:byte(2) == 0, "SOCKS connection failed")
    local kind = reply:byte(4)
    if kind == 1 then
        assert(client:receive(6))
    elseif kind == 3 then
        local size = assert(client:receive(1)):byte()
        assert(client:receive(size + 2))
    elseif kind == 4 then
        assert(client:receive(18))
    else
        error("Invalid SOCKS response")
    end
    assert(client:send("GET " .. path .. " HTTP/1.0\r\nHost: " .. host .. "\r\nConnection: close\r\n\r\n"))
    local response, _, partial = client:receive("*a")
    return response or partial or ""
end

if arg[1] == "steady" then
    -- Some servers are fast but close every few connections at once; one miss in 10 disqualifies.
    for attempt = 1, 10 do
        local host = attempt % 2 == 0 and "www.gstatic.com" or "cp.cloudflare.com"
        local ok, response = pcall(fetch, host, "/generate_204")
        client:close()
        if not ok or not response:match("^HTTP/1%.[01] 204") then os.exit(1) end
        client = assert(socket.tcp())
        client:settimeout(10)
    end
    print("steady")
    os.exit(0)
end

local function verify()
    local response = fetch("api.ipify.org", "/")
    assert(response:match("^HTTP/1%.[01] 200"), "IP service did not respond")
    local body = response:match("\r\n\r\n(.*)") or ""
    local ip = body:match("^%s*(%d+%.%d+%.%d+%.%d+)%s*$")
    assert(ip, "Invalid VPN exit address")
    for octet in ip:gmatch("%d+") do assert(tonumber(octet) <= 255) end
    return ip
end

local ok, result = pcall(verify)
client:close()
if not ok then
    io.stderr:write(tostring(result), "\n")
    os.exit(1)
end
if arg[1] == "check-ms" then
    print(result .. "\t" .. math.floor((socket.gettime() - started) * 1000 + 0.5))
else
    print(result)
end
