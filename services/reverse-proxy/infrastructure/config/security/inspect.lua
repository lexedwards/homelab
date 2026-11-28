local crowdsec = require "crowdsec"
local ip = ngx.var.remote_addr

local function finish(status, outcome)
    ngx.var.security_outcome = outcome
    return ngx.exit(status)
end

local decision_ok, permitted, decision, decision_error = pcall(crowdsec.allowIp, ip)
if not decision_ok or decision_error then
    return finish(ngx.HTTP_SERVICE_UNAVAILABLE, "lapi_unavailable")
end
if permitted == false and decision == "ban" then
    return finish(ngx.HTTP_FORBIDDEN, "ip_ban")
end
if permitted ~= true then
    return finish(ngx.HTTP_SERVICE_UNAVAILABLE, "lapi_unavailable")
end

local inspection_ok, passed, action, status = pcall(crowdsec.AppSecCheck, ip)
if inspection_ok and passed == true and action == "allow" and status == ngx.HTTP_OK then
    return
end
if inspection_ok and passed == false and action == "ban" and status == ngx.HTTP_FORBIDDEN then
    return finish(ngx.HTTP_FORBIDDEN, "appsec_block")
end
return finish(ngx.HTTP_SERVICE_UNAVAILABLE, "appsec_unavailable")
