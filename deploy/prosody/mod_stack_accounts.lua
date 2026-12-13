-- Private account recovery and operator mail configuration. All mutations
-- run on the Prosody event loop; SMTP itself is handled by the worker.
local st = require "prosody.util.stanza";
local jid = require "prosody.util.jid";
local enc = require "prosody.util.encodings";
local hashes = require "prosody.util.hashes";
local random = require "prosody.util.random";
local json = require "prosody.util.json";
local http = require "prosody.net.http";
local http_server = require "prosody.net.http.server";
local um = require "prosody.core.usermanager";
local host = module.host;
local mode = module:get_option_number("stack_email_mode", 0);
local root = module:get_option_string("stack_root_operator", "admin");
local ns = "urn:xmpp-stack:mail:1";
local settings = module:open_store("stack_email_settings");
local challenges = module:open_store("stack_email_challenges");
local emails = module:open_store("stack_verified_email");
local accounts = module:open_store("accounts");
local tokenauth = module:depends("tokenauth");
local auth_tokens = module:open_store("auth_tokens");
module:depends("http");
module:default_permission("prosody:operator", ":mail");
local function token()
    return (random.bytes(32):gsub(".", function(c) return string.format("%02x", c:byte()); end));
end
local function digest(value) return hashes.sha256(value, true); end
local function string_ok(v, max) return type(v) == "string" and #v > 0 and #v <= max and not v:find("[%z\1-\31\127]"); end
local function password_ok(v) return string_ok(v, 1024) and #v >= 8 and enc.stringprep.saslprep(v) ~= nil; end
local function username(v)
    if not string_ok(v, 255) then return nil; end
    if v:find("@", 1, true) then
        local n, h, r = jid.split(v);
        if h ~= host or r or not n then return nil; end
        v = n;
    end
    local u = enc.stringprep.nodeprep(v, true);
    if not u or u == "" or #u > 255 then return nil; end
    return u;
end
local function email(v)
    if not string_ok(v, 254) then return nil; end
    local localpart, domain = v:match("^([A-Za-z0-9.!#$%%&'*+/=?^_`{|}~-]+)@([A-Za-z0-9.-]+)$");
    if not localpart or #localpart > 64 or localpart:sub(1,1) == "." or localpart:sub(-1) == "." or localpart:find("..",1,true)
        or not domain:find(".",1,true) or domain:find("..",1,true) or domain:sub(1,1) == "." or domain:sub(-1) == "." then return nil; end
    for label in domain:gmatch("[^.]+") do
        if #label > 63 or label:sub(1,1) == "-" or label:sub(-1) == "-" then return nil; end
    end
    return localpart.."@"..domain:lower();
end
local function get_account(u)
    local a, err = accounts:get(u);
    if err then return nil, false; end
    return a, true;
end
local function fingerprint(a)
    if not a or type(a.salt) ~= "string" then return nil; end
    return digest(tostring(a.created or "")..":"..a.salt);
end
local function ordinary(u)
    local r = um.get_user_role(u, host);
    return u ~= root and r and r.name == "prosody:registered";
end
local function verified(u, a)
    local e, err = emails:get(u);
    if err then return nil, false; end
    if type(e) == "table" and a and e.created == a.created and email(e.address) and type(e.revision) == "string" then return e, true; end
    return nil, true;
end
local function load_policy()
    local p, err = settings:get(nil);
    if err then return nil; end
    if p == nil then
        p = { mode=mode, epoch=token(), ready=false, require_email=false, reset=true,
              welcome=true, notify=true, unique=false, verify_ttl=86400, reset_ttl=1800 };
    end
    if type(p) ~= "table" or type(p.epoch) ~= "string" then return nil; end
    if p.mode ~= mode then
        p.mode = mode; p.epoch = token(); p.ready = false;
        if not settings:set(nil, p) then return nil; end
    elseif not settings:get(nil) then
        if not settings:set(nil, p) then return nil; end
    end
    return p;
end
local function enforcement()
    if mode == 0 then return false; end
    local p = load_policy();
    return not p or p.require_email == true;
end
-- The legacy web registration stays intact when enforcement is off. When
-- active, reject direct POSTs as well as redirecting the old form.
module:hook("user-registering", function(event)
    if enforcement() and event.source ~= module.name then
        event.allowed = false;
        event.reason = "Требуется подтверждение электронной почты. Откройте /account/#register.";
    end
end, 1000);
for _, path in ipairs({"/register", "/register/"}) do
    module:hook_object_event(http_server, "GET "..host..path, function(event)
        if enforcement() then event.response.headers.location = "/account/#register"; return 303; end
    end, 100);
end

local function state()
    local s, err = challenges:get(nil);
    if err then return nil; end
    if s == nil then s = { items={}, rates={} }; end
    if type(s) ~= "table" or type(s.items) ~= "table" or type(s.rates) ~= "table" then return nil; end
    local now = os.time();
    for k,v in pairs(s.items) do if v.expires <= now then s.items[k] = nil; end end
    for k,v in pairs(s.rates) do if v.expires <= now then s.rates[k] = nil; end end
    return s;
end
local function save(s) return challenges:set(nil, s); end
local function count(t) local n=0; for _ in pairs(t) do n=n+1; end return n; end
local function rate(s, key, max, ttl)
    local k = digest(key);
    local bucket = s.rates[k];
    if not bucket then
        if count(s.rates) >= 4096 then return false; end
        bucket = { n=0, expires=os.time()+ttl }; s.rates[k]=bucket;
    end
    if bucket.n >= max then return false; end
    bucket.n = bucket.n+1;
    return true;
end
local function request_rate(ip, action, u, mail)
    local s = state(); if not s then return false; end
    local ok = rate(s, "global:"..action, 400, 3600) and rate(s, "ip:"..action..":"..ip, action=="login" and 30 or 12, 3600);
    if u then ok = ok and rate(s, "user:"..action..":"..u, action=="login" and 15 or 4, 3600); end
    if mail then ok = ok and rate(s, "email:"..action..":"..mail:lower(), 8, 3600); end
    return save(s) and ok;
end
local function add_challenge(s, record)
    if count(s.items) >= 1000 then return nil; end
    local raw = token(); local h = digest(raw);
    s.items[h] = record;
    if not save(s) then return nil; end
    return raw, h;
end
local function remove_challenge(h)
    local s = state();
    if s then s.items[h] = nil; save(s); end
end
local function valid_token(t)
    return type(t)=="string" and #t==64 and not t:find("[^0-9a-f]");
end
local function peek(raw, kind)
    if not valid_token(raw) then return nil; end
    local s = state(); if not s then return nil; end
    local h = digest(raw); local r=s.items[h];
    if not r or r.kind~=kind then return nil; end
    return r,s,h;
end
local function consume(s,h)
    s.items[h]=nil;
    return save(s);
end
local function captcha(ip)
    if not request_rate(ip,"captcha") then return nil; end
    local s=state(); if not s then return nil; end
    local a,b = random.bytes(2):byte(1,2);
    a=1+a%9; b=1+b%9;
    local raw=add_challenge(s,{kind="captcha", ip=digest(ip), answer=tostring(a+b), expires=os.time()+300});
    if raw then return {challenge=raw, question=tostring(a).." + "..tostring(b).." = ?"}; end
end
local function check_captcha(d,ip)
    local r,s,h=peek(d.challenge,"captcha");
    if not r or not consume(s,h) then return false; end
    return r.ip==digest(ip) and type(d.answer)=="string" and r.answer==d.answer;
end

-- Asynchronous, bounded service requests. The private token is never exposed.
local service_token;
if mode ~= 0 then
    local f=io.open("/run/mail-service/token","r");
    if f then service_token=f:read("*a"); f:close(); end
    if not valid_token(service_token) then service_token=nil; end
end
local pending=0;
local function worker(method,path,data,cb,deadline)
    if mode==0 or not service_token or pending>=16 then cb(nil,503); return; end
    pending=pending+1;
    local done=false;
    local req;
    local function finish(value,code)
        if done then return; end
        done=true; pending=pending-1;
        cb(value,code);
    end
    module:add_timer(deadline or 10,function()
        if not done then
            finish(nil,503);
            if req then pcall(http.destroy_request,req,true); end
        end
    end);
    local options={method=method, headers={Authorization="Bearer "..service_token, ["Content-Type"]="application/json"}, suppress_errors=true};
    if data then options.body=json.encode(data); end
    req=http.request("http://mail:8090/v1/"..path,options,function(body,code)
        if done then return; end
        if code>=200 and code<300 and type(body)=="string" and #body<=131072 then
            local ok,value=pcall(json.decode,body);
            if ok and type(value)=="table" then finish(value,code); return; end
        end
        finish(nil,code or 503);
    end);
end
local function enqueue(kind, to, subject, body, expires, cb)
    worker("POST","jobs",{kind=kind,recipient=to,subject=subject,body=body,expires=expires}, cb or function() end);
end
local function link(kind,raw)
    return "https://"..host.."/account/#"..kind.."="..raw;
end
local function issue(kind,u,to,p,extra,ttl)
    local s=state(); if not s then return nil; end
    if kind=="register" then
        for _,r in pairs(s.items) do
            if r.kind==kind and r.user==u and r.epoch==p.epoch then return nil; end
        end
    else
        for h,r in pairs(s.items) do
            if r.kind==kind and r.user==u then s.items[h]=nil; end
        end
    end
    local r={kind=kind,user=u,address=to,epoch=p.epoch,expires=os.time()+ttl};
    for k,v in pairs(extra or {}) do r[k]=v; end
    local raw,h=add_challenge(s,r);
    if not raw then return nil; end
    local subjects={register="Подтверждение регистрации XMPP",reset="Восстановление пароля XMPP",["email-change"]="Подтверждение адреса XMPP",test="Проверка доставки XMPP"};
    local text=subjects[kind].."\n\nСервер: "..host.."\n";
    if u and u~="" then text=text.."Аккаунт: "..u.."@"..host.."\n"; end
    text=text.."\nОткройте ссылку и подтвердите действие:\n"..link(kind,raw).."\n\nЕсли вы не запрашивали это действие, проигнорируйте письмо.";
    local mailkind=kind=="register" and "verify" or kind;
    enqueue(mailkind,to,subjects[kind],text,r.expires,function(value) if not value then remove_challenge(h); end end);
    return true;
end
local function token_current(r,p)
    return mode~=0 and p and p.ready and r.epoch==p.epoch;
end
local function email_unique(to,u,p)
    if not p.unique then return true; end
    -- The only writer is this module, so this check and the write are
    -- serialized. Never use public vCards or legacy account_details.
    for name in um.users(host) do
        if name~=u then
            local a,ok=get_account(name); if not ok then return false; end
            local e,read_ok=verified(name,a); if not read_ok then return false; end
            if e and e.address:lower()==to:lower() then return false; end
        end
    end
    return true;
end
local function revoke(u)
    local grants,err=auth_tokens:get(u);
    if err then return false; end
    for id in pairs(grants or {}) do if not tokenauth.revoke_grant(u,id) then return false; end end
    return true;
end
local function invalidate_user(u)
    local s=state();
    if not s then return false; end
    for h,r in pairs(s.items) do if r.user==u then s.items[h]=nil; end end
    return save(s);
end
local sessions={};
local function auth_session(raw)
    if not valid_token(raw) then return nil; end
    local h=digest(raw); local r=sessions[h];
    if not r then return nil; end
    local a,ok=get_account(r.user);
    if r.expires<=os.time() or not ok or not a or a.disabled or fingerprint(a)~=r.fp then sessions[h]=nil; return nil; end
    return r.user,a,h;
end
local function invalidate_sessions(u)
    for h,r in pairs(sessions) do if r.user==u then sessions[h]=nil; end end
end
module:hook_global("user-password-changed",function(e)
    if e.host~=host then return; end
    invalidate_sessions(e.username); invalidate_user(e.username);
    local a=get_account(e.username); local mail=verified(e.username,a);
    local p=load_policy();
    if mode~=0 and p and p.ready and p.notify and mail then
        enqueue("security",mail.address,"Пароль XMPP изменён","Пароль аккаунта "..e.username.."@"..host.." изменён. Если это сделали не вы, обратитесь к администратору.",os.time()+3600);
    end
end,10);
for _,name in ipairs({"user-deleted","user-disabled","user-role-changed"}) do
    module:hook_global(name,function(e)
        if e.host==host then
            invalidate_sessions(e.username); invalidate_user(e.username);
            if name=="user-deleted" then emails:set(e.username,nil); end
        end
    end,10);
end
local function profile(u,a)
    local e,ok=verified(u,a); if not ok then return nil; end
    local p=load_policy(); if not p then return nil; end
    local active={};
    local entry=prosody.hosts[host].sessions[u];
    for resource in pairs(entry and entry.sessions or {}) do active[#active+1]=resource; end
    table.sort(active);
    return {user=u.."@"..host,email=e and e.address or "",verified=e~=nil,
            mail_enabled=mode~=0 and p.ready==true, sessions=active, protected=not ordinary(u)};
end
local function close_resource(u,resource)
    local entry=prosody.hosts[host].sessions[u];
    local session=entry and entry.sessions[resource];
    if not session then return false; end
    session:close({condition="policy-violation",text="Session ended by account owner"});
    return true;
end
local generic={ok=true,message="Если действие доступно, письмо будет отправлено."};
local function action(d,ip)
    local a=d.action;
    if a=="status" then
        local p=load_policy();
        return {ok=true,mode=mode,ready=p and mode~=0 and p.ready==true or false,require_email=enforcement(),reset=p and p.reset==true or false};
    elseif a=="captcha" then
        local c=captcha(ip); return c and {ok=true,captcha=c} or {ok=false,error="too-many-requests"};
    elseif a=="register-start" or a=="reset-start" then
        if not check_captcha(d,ip) then return {ok=false,error="captcha"}; end
        local u=username(d.user); local to=a=="register-start" and email(d.email) or nil;
        if not u or (a=="register-start" and not to) then return {ok=false,error="invalid-input"}; end
        if not request_rate(ip,a,u,to) then return generic; end
        local p=load_policy();
        if mode==0 or not p or not p.ready then return generic; end
        local account,ok=get_account(u);
        if not ok then return generic; end
        if a=="register-start" then
            if account or not email_unique(to,u,p) then return generic; end
            issue("register",u,to,p,{ip=ip},p.verify_ttl);
        elseif p.reset and account and not account.disabled and ordinary(u) then
            local e=verified(u,account);
            if e and request_rate(ip,"reset-mail",nil,e.address) then issue("reset",u,e.address,p,{fp=fingerprint(account),revision=e.revision},p.reset_ttl); end
        end
        return generic;
    elseif a=="register-finish" or a=="reset-finish" then
        if not request_rate(ip,"finish") then return {ok=false,error="too-many-requests"}; end
        if not password_ok(d.password) then return {ok=false,error="invalid-password"}; end
        local kind=a=="register-finish" and "register" or "reset";
        local r,s,h=peek(d.token,kind); local p=load_policy();
        if not r or not token_current(r,p) then return {ok=false,error="invalid-token"}; end
        local account,ok=get_account(r.user);
        if not ok then return {ok=false,error="unavailable"}; end
        if kind=="register" then
            if account or not email_unique(r.address,r.user,p) then return {ok=false,error="invalid-token"}; end
            local ev={username=r.user,host=host,additional={},ip=r.ip,allowed=true,source=module.name};
            module:fire_event("user-registering",ev);
            if not ev.allowed then return {ok=false,error="registration-denied"}; end
            if not consume(s,h) then return {ok=false,error="unavailable"}; end
            if not um.create_user(r.user,d.password,host) then return {ok=false,error="unavailable"}; end
            local created=get_account(r.user);
            if not created or not emails:set(r.user,{address=r.address,created=created.created,revision=token(),verified=os.time()}) then
                um.disable_user(r.user,host); return {ok=false,error="unavailable"};
            end
            module:fire_event("user-registered",{username=r.user,host=host,source=module.name,ip=r.ip});
            if p.welcome then enqueue("welcome",r.address,"Добро пожаловать в XMPP","Ваш JID: "..r.user.."@"..host.."\nСервер: "..host.."\nПорт: 5222 (STARTTLS).",os.time()+3600); end
            return {ok=true,message="Аккаунт создан.",user=r.user.."@"..host};
        end
        local e=verified(r.user,account);
        if not p.reset or not account or account.disabled or not ordinary(r.user) or not e or e.revision~=r.revision or fingerprint(account)~=r.fp then return {ok=false,error="invalid-token"}; end
        if not consume(s,h) or not revoke(r.user) then return {ok=false,error="unavailable"}; end
        if not um.set_password(r.user,d.password,host) then return {ok=false,error="unavailable"}; end
        return {ok=true,message="Пароль изменён. Войдите заново."};
    elseif a=="email-confirm" then
        if not request_rate(ip,"finish") then return {ok=false,error="too-many-requests"}; end
        local r,s,h=peek(d.token,"email-change"); local p=load_policy();
        if not r or not token_current(r,p) then return {ok=false,error="invalid-token"}; end
        local account,ok=get_account(r.user); local old,read_ok=verified(r.user,account);
        if not ok or not read_ok or not account or account.disabled or fingerprint(account)~=r.fp or (old and old.revision or "")~=r.revision or not email_unique(r.address,r.user,p) then return {ok=false,error="invalid-token"}; end
        if not consume(s,h) or not invalidate_user(r.user) then return {ok=false,error="unavailable"}; end
        if not emails:set(r.user,{address=r.address,created=account.created,revision=token(),verified=os.time()}) then return {ok=false,error="unavailable"}; end
        if old and old.address~=r.address then enqueue("security",old.address,"Адрес восстановления изменён","Адрес восстановления аккаунта "..r.user.."@"..host.." изменён. Если это сделали не вы, обратитесь к администратору.",os.time()+3600); end
        return {ok=true,message="Почта подтверждена."};
    elseif a=="test-confirm" then
        if not request_rate(ip,"finish") then return {ok=false,error="too-many-requests"}; end
        local r,s,h=peek(d.token,"test"); local p=load_policy();
        if not r or mode==0 or not p or r.epoch~=p.epoch then return {ok=false,error="invalid-token"}; end
        if not consume(s,h) then return {ok=false,error="unavailable"}; end
        p.ready=true;
        if not settings:set(nil,p) then return {ok=false,error="unavailable"}; end
        return {ok=true,message="Получение тестового письма подтверждено."};
    elseif a=="login" then
        local u=username(d.user);
        if not u or not string_ok(d.password,1024) or not request_rate(ip,"login",u) then return {ok=false,error="login-failed"}; end
        local account,ok=get_account(u);
        if not ok or not account or account.disabled or not um.test_password(u,host,d.password) then return {ok=false,error="login-failed"}; end
        for h,r in pairs(sessions) do if r.expires<=os.time() then sessions[h]=nil; end end
        if count(sessions)>=1000 then return {ok=false,error="too-many-requests"}; end
        local data=profile(u,account); local fp=fingerprint(account);
        if not data or not fp then return {ok=false,error="unavailable"}; end
        local raw=token(); sessions[digest(raw)]={user=u,fp=fp,expires=os.time()+900};
        return {ok=true,session=raw,profile=data};
    end
    local u,account,h=auth_session(d.session);
    if not u then return {ok=false,error="login-required"}; end
    if a=="profile" then local data=profile(u,account); return data and {ok=true,profile=data} or {ok=false,error="unavailable"}; end
    if a=="logout" then sessions[h]=nil; return {ok=true}; end
    if not request_rate(ip,"account-change",u) or not string_ok(d.password,1024) or not um.test_password(u,host,d.password) then return {ok=false,error="login-failed"}; end
    if a=="email-start" then
        local p=load_policy(); local to=email(d.email); local old,read_ok=verified(u,account);
        if mode==0 or not p or not p.ready or not to or not read_ok or not email_unique(to,u,p) then return {ok=false,error="unavailable"}; end
        if not request_rate(ip,"email-start",u,to) then return {ok=false,error="too-many-requests"}; end
        if not issue("email-change",u,to,p,{fp=fingerprint(account),revision=old and old.revision or ""},p.verify_ttl) then return {ok=false,error="unavailable"}; end
        return {ok=true,message="Запрос отправлен. Проверьте новый почтовый ящик."};
    elseif a=="password-change" then
        if not ordinary(u) or not password_ok(d.new_password) then return {ok=false,error="invalid-password"}; end
        if not revoke(u) or not um.set_password(u,d.new_password,host) then return {ok=false,error="unavailable"}; end
        return {ok=true,message="Пароль изменён. Войдите заново."};
    elseif a=="disconnect" then
        if not string_ok(d.resource,1024) or not close_resource(u,d.resource) then return {ok=false,error="unavailable"}; end
        return {ok=true};
    elseif a=="delete" then
        if not ordinary(u) or d.confirm~=u.."@"..host then return {ok=false,error="forbidden"}; end
        if not revoke(u) or not invalidate_user(u) or not um.delete_user(u,host) then return {ok=false,error="unavailable"}; end
        invalidate_sessions(u);
        return {ok=true,message="Аккаунт удалён."};
    end
    return {ok=false,error="invalid-action"};
end
local proxy_token;
do
    local f=io.open("/stack-assets/account-proxy-token","r");
    if f then proxy_token=f:read("*a"); f:close(); end
    if not valid_token(proxy_token) then proxy_token=nil; end
end
local function http_action(event)
    local request,response=event.request,event.response;
    response.headers.content_type="application/json; charset=utf-8";
    response.headers.cache_control="no-store";
    response.headers.referrer_policy="no-referrer";
    local function reply(value) return json.encode(value); end
    local authority=request.headers.host or "";
    local plain=authority:match("^([^:]+):%d+$") or authority;
    local proxy_header=request.headers.x_xmpp_account_proxy;
    local proxy_ok=proxy_token and type(proxy_header)=="string" and hashes.equals(proxy_token,proxy_header);
    local client_ip=request.headers.x_xmpp_account_client_ip;
    if not proxy_ok or request.headers.x_forwarded_proto~="https" or plain~=host or request.headers.origin~="https://"..authority
        or not string_ok(client_ip,64) then
        response.status_code=403; return reply({ok=false,error="forbidden"});
    end
    if type(request.body)~="string" or #request.body>8192 or not (request.headers.content_type or ""):match("^application/json") then
        response.status_code=400; return reply({ok=false,error="invalid-input"});
    end
    local ok,d=pcall(json.decode,request.body);
    if not ok or type(d)~="table" or type(d.action)~="string" then response.status_code=400; return reply({ok=false,error="invalid-input"}); end
    local success,result=pcall(action,d,client_ip);
    if not success then module:log("error","Account operation failed"); response.status_code=503; return reply({ok=false,error="unavailable"}); end
    return reply(result);
end
module:provides("http",{cors=false,route={["POST /action"]=http_action,["GET /health"]=function() return "OK"; end}});

local function fail(origin,stanza,condition,message)
    origin.send(st.error_reply(stanza,"cancel",condition,message)); return true;
end
local config_busy=false;
local function admin(event)
    local origin,stanza=event.origin,event.stanza;
    if origin.type~="c2s" or origin.host~=host or not origin.secure or not origin.full_jid or not module:may(":mail",event) then return fail(origin,stanza,"forbidden","Operator permission required"); end
    local q=stanza.tags[1]; local a=q.attr.action;
    local is_root=origin.username==root;
    local function respond(data)
        local out=st.reply(stanza):tag("query",{xmlns=ns,action=a}):tag("data"):text(json.encode(data)):up():up();
        origin.send(out);
    end
    local p=load_policy(); if not p then return fail(origin,stanza,"service-unavailable","Settings unavailable"); end
    if stanza.attr.type=="get" and a=="status" then
        local data={mode=mode,policy=p,root=is_root};
        -- The epoch is not a credential, but has no UI purpose.
        data.policy.epoch=nil;
        if mode==0 then respond(data); return true; end
        worker("GET","status",nil,function(v) data.worker=v; respond(data); end); return true;
    end
    if not is_root then return fail(origin,stanza,"forbidden","Root operator required"); end
    if stanza.attr.type=="get" and (a=="config" or a=="dns" or a=="dns-check") then
        local path=a=="dns-check" and "dns/check" or a;
        worker("GET",path,nil,function(v) if v then respond(v); else fail(origin,stanza,"service-unavailable","Mail worker unavailable"); end end,25); return true;
    end
    if stanza.attr.type~="set" or mode==0 then return fail(origin,stanza,"not-allowed","Mail disabled or invalid operation"); end
    local password=q:get_child_text("password",ns);
    if not request_rate("operator","mail-admin",root) or not string_ok(password,1024) or not um.test_password(root,host,password) then return fail(origin,stanza,"forbidden","Reauthentication required"); end
    local raw=q:get_child_text("data",ns) or "";
    if #raw>8192 then return fail(origin,stanza,"bad-request","Invalid settings"); end
    local ok,d=pcall(json.decode,raw);
    if not ok or type(d)~="table" then return fail(origin,stanza,"bad-request","Invalid settings"); end
    if a=="config" then
        if config_busy then return fail(origin,stanza,"resource-constraint","Configuration update in progress"); end
        -- Revoke readiness before changing delivery configuration. Failure
        -- never silently relaxes mandatory verification policy.
        p.epoch=token(); p.ready=false;
        if not settings:set(nil,p) then return fail(origin,stanza,"service-unavailable","Settings unavailable"); end
        config_busy=true;
        worker("PUT","config",d,function(v)
            config_busy=false;
            if v then respond(v); else fail(origin,stanza,"bad-request","SMTP configuration rejected or worker unavailable"); end
        end); return true;
    elseif a=="test" then
        if config_busy then return fail(origin,stanza,"resource-constraint","Configuration update in progress"); end
        local to=email(d.email);
        if not to or not request_rate("operator","test-mail",root,to) then return fail(origin,stanza,"resource-constraint","Invalid recipient or limit exceeded"); end
        -- Test link is the only way to activate readiness.
        if not issue("test","",to,p,{},1800) then return fail(origin,stanza,"service-unavailable","Test could not be queued"); end
        respond({ok=true}); return true;
    elseif a=="policy" then
        if not p.ready and (d.require_email==true or d.reset==true) then return fail(origin,stanza,"not-allowed","Confirm receipt of a test email first"); end
        for _,k in ipairs({"require_email","reset","welcome","notify","unique"}) do
            if type(d[k])~="boolean" then return fail(origin,stanza,"bad-request","Invalid policy"); end
            p[k]=d[k];
        end
        for k,minmax in pairs({verify_ttl={3600,172800},reset_ttl={900,3600}}) do
            if type(d[k])~="number" or d[k]%1~=0 or d[k]<minmax[1] or d[k]>minmax[2] then return fail(origin,stanza,"bad-request","Invalid lifetime"); end
            p[k]=d[k];
        end
        p.epoch=token();
        if not settings:set(nil,p) then return fail(origin,stanza,"service-unavailable","Settings unavailable"); end
        respond({ok=true}); return true;
    end
    return fail(origin,stanza,"feature-not-implemented","Unknown operation");
end
module:hook("iq/host/"..ns..":query",admin);
-- Record mode transitions even if no user visits the account page.
if not load_policy() then module:log("error","Account settings unavailable; registration enforcement is fail-closed"); end
