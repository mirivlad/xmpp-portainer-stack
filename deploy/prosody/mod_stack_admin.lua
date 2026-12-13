-- Restricted management API for the XMPP Stack web panel.
local st = require "prosody.util.stanza";
local jid = require "prosody.util.jid";
local nodeprep = require "prosody.util.encodings".stringprep.nodeprep;
local um = require "prosody.core.usermanager";
local mm = require "prosody.core.modulemanager";
local ns = "urn:xmpp-stack:admin:1";
local host = module.host;
module:default_permission("prosody:operator", ":manage");
module:add_feature(ns);

local function add(out, name, attrs)
    out:tag(name, attrs):up();
end
local function count(t)
    local n = 0;
    for _ in pairs(t or {}) do n = n + 1; end
    return n;
end
local function fail(origin, stanza, condition, message)
    origin.send(st.error_reply(stanza, "cancel", condition, message));
    return true;
end
local function protected(user)
    local role = um.get_user_role(user, host);
    return role and (role.name == "prosody:operator" or role.name == "prosody:admin");
end
local function sessions(user)
    return prosody.hosts[host].sessions[user];
end
local function disconnect(user)
    local u = sessions(user);
    if not u then return; end
    local closing = {};
    for _, s in pairs(u.sessions or {}) do closing[#closing+1] = s; end
    for _, s in ipairs(closing) do s:close({condition = "policy-violation", text = "Session ended by administrator"}); end
end
local function handle(event)
    local origin, stanza = event.origin, event.stanza;
    -- Reject federation, unbound sessions and ordinary local accounts.
    if origin.type ~= "c2s" or origin.host ~= host or not origin.full_jid
        or not origin.secure or not module:may(":manage", event) then
        return fail(origin, stanza, "forbidden", "Local operator permission required");
    end
    local q = stanza.tags[1];
    local action = q.attr.action;
    local out = st.reply(stanza):tag("query", {xmlns=ns, action=action});
    local h = prosody.hosts[host];
    if stanza.attr.type == "get" and action == "overview" then
        local users, online, clients, incoming = 0, 0, 0, 0;
        for _ in um.users(host) do users = users + 1; end
        for _, u in pairs(h.sessions or {}) do
            local n = count(u.sessions);
            if n > 0 then online = online + 1; clients = clients + n; end
        end
        for s in pairs(prosody.incoming_s2s or {}) do
            if s.to_host == host and s.type == "s2sin" then incoming = incoming + 1; end
        end
        add(out, "overview", {host=host, version=tostring(prosody.version or "unknown"),
            uptime=tostring(os.time()-(prosody.start_time or os.time())), users=tostring(users),
            online=tostring(online), clients=tostring(clients), incoming=tostring(incoming),
            outgoing=tostring(count(h.s2sout)), modules=tostring(count(mm.get_modules(host)))});
    elseif stanza.attr.type == "get" and action == "users" then
        for user in um.users(host) do
            local enabled = um.user_is_enabled(user, host);
            local u = sessions(user);
            add(out, "user", {name=user, enabled=enabled == nil and "unknown" or tostring(enabled),
                sessions=tostring(count(u and u.sessions)), protected=tostring(not not protected(user))});
        end
    elseif stanza.attr.type == "get" and action == "connections" then
        for _, u in pairs(h.sessions or {}) do
            for _, s in pairs(u.sessions or {}) do
                add(out, "client", {jid=s.full_jid, secure=tostring(not not s.secure), transport=s.sid and "BOSH" or (s.websocket_request and "WebSocket" or "XMPP")});
            end
        end
        for _, s in pairs(h.s2sout or {}) do
            if s.type == "s2sout" then add(out, "server", {host=s.to_host, direction="out", secure=tostring(not not s.secure)}); end
        end
        for s in pairs(prosody.incoming_s2s or {}) do
            if s.to_host == host and s.type == "s2sin" then add(out, "server", {host=s.from_host, direction="in", secure=tostring(not not s.secure)}); end
        end
    elseif stanza.attr.type == "get" and action == "modules" then
        for _, scope in ipairs({host, "*"}) do
            for name in pairs(mm.get_modules(scope) or {}) do add(out, "module", {name=name, scope=scope}); end
        end
    elseif stanza.attr.type == "get" and action == "rooms" then
        local muc = mm.get_module("conference."..host, "muc");
        if muc and muc.all_rooms then
            for room in muc.all_rooms() do
                add(out, "room", {jid=room.jid, name=room:get_name(), occupants=tostring(count(room._occupants)), persistent=tostring(not not room:get_persistent())});
            end
        end
    elseif stanza.attr.type == "set" and action == "destroy-room" then
        local name = q.attr.room;
        local node, domain, resource = jid.split(name or "");
        if not node or domain ~= "conference."..host or resource or jid.prep(name) ~= name then
            return fail(origin, stanza, "bad-request", "Invalid local room");
        end
        local muc = mm.get_module(domain, "muc");
        local room = muc and muc.get_room_from_jid(name);
        if not room then return fail(origin, stanza, "item-not-found", "Room not found"); end
        if not room:destroy() then return fail(origin, stanza, "not-allowed", "Room destruction refused"); end
    elseif stanza.attr.type == "set" and ({create=true, password=true, disable=true, enable=true, delete=true, disconnect=true})[action] then
        local user = q.attr.user;
        if not user or #user == 0 or #user > 255 or nodeprep(user) ~= user then
            return fail(origin, stanza, "bad-request", "Invalid normalized local username");
        end
        local exists = um.user_exists(user, host);
        local password = q:get_child_text("password", ns);
        if action == "create" or action == "password" then
            if not password or #password < 8 or #password > 1024 then
                return fail(origin, stanza, "bad-request", "Password must be 8–1024 bytes");
            end
        end
        if action == "create" and exists then return fail(origin, stanza, "conflict", "Account already exists"); end
        if action ~= "create" and not exists then return fail(origin, stanza, "item-not-found", "Account not found"); end
        if action ~= "create" and protected(user) then
            return fail(origin, stanza, "forbidden", "Operator accounts are managed outside this panel");
        end
        local ok;
        if action == "create" then ok = um.create_user(user, password, host);
        elseif action == "password" then ok = um.set_password(user, password, host);
        elseif action == "disable" then ok = um.disable_user(user, host); if ok then disconnect(user); end
        elseif action == "enable" then ok = um.enable_user(user, host);
        elseif action == "delete" then ok = um.delete_user(user, host);
        elseif action == "disconnect" then disconnect(user); ok = true; end
        if not ok then return fail(origin, stanza, "internal-server-error", "Account operation failed"); end
        module:log("info", "Operator %s performed %s on %s@%s", jid.bare(origin.full_jid), action, user, host);
    else
        return fail(origin, stanza, "feature-not-implemented", "Unknown operation");
    end
    origin.send(out);
    return true;
end
module:hook("iq/host/"..ns..":query", handle);
