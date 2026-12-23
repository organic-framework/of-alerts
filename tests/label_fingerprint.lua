-- Every label of an Alertmanager or Grafana alert counts, except what changes at a restart or with the next run.
-- Run from the package root: lua5.4 tests/label_fingerprint.lua
package.path = "./?.lua;" .. package.path
local normalize = require("lib.normalize")
local dedup = require("lib.dedup")

local function alert(source, labels)
  local all = { alertname = "PaymentsNeedAPerson", severity = "critical", service = "payments", team = "store" }
  for name, value in pairs(labels) do all[name] = value end
  return normalize.normalize(source, {
    status = "firing", state = "alerting", ruleName = all.alertname, ruleUid = "payments", labels = all,
  }, { timestamp = 1000 })
end

for _, source in ipairs({ "alertmanager", "grafana" }) do
  local state, now = {}, 1000
  local function wakes(labels)
    now = now + 10
    local result = dedup.evaluate(state, alert(source, labels), { now = now, storm_threshold = 1000 })
    state = result.state
    return result.wakeup
  end

  -- One rule, one constant `service`: each case wakes its owner while the ones before it still fire.
  assert(wakes({ job = "shop-east", page = "refused", page_at = "1000" }))
  assert(wakes({ job = "shop-west", page = "refused", page_at = "1000" }), source .. ": other job")
  assert(wakes({ job = "shop-east", page = "left_over", page_at = "1000" }), source .. ": other page")
  assert(wakes({ job = "shop-east", page = "refused", page_at = "2800" }), source .. ": other page_at")
  assert(wakes({ job = "shop-east", page = "refused", page_at = "1700000000" }), source .. ": a unix time")
  assert(wakes({ job = "shop-east", page = "refused", page_at = "1700000060" }), source .. ": a later unix time")
  assert(not wakes({ job = "shop-east", page = "refused", page_at = "1000" }), source .. ": the first again")

  -- A warning that turns critical wakes, and so does the same rule on another volume or node.
  assert(wakes({ severity = "warning", namespace = "db", persistentvolumeclaim = "data-0" }))
  assert(wakes({ severity = "critical", namespace = "db", persistentvolumeclaim = "data-0" }), source .. ": now critical")
  assert(wakes({ severity = "critical", namespace = "db", persistentvolumeclaim = "data-1" }), source .. ": other volume")
  local exporter = { node = "node-1", pod = "node-exporter-zx2fz", instance = "10.0.0.1:9100" }
  assert(wakes(exporter))
  assert(wakes({ node = "node-2", pod = "node-exporter-k9x2p", instance = "10.0.0.2:9100" }), source .. ": other node")

  -- What a restart or the next run changes is the same alert.
  assert(wakes({ namespace = "shop", pod = "api-59684f744d-dvgv6", instance = "10.1.0.4:8080", uid = "a" }))
  assert(not wakes({ namespace = "shop", pod = "api-7f8a9b0c1d-k9x2p", instance = "10.1.0.9:8080", uid = "b" }),
    source .. ": the next pod")
  assert(wakes({ job_name = "backup-29384756" }))
  assert(not wakes({ job_name = "backup-29384816" }), source .. ": the next run")
  assert(wakes({ job_name = "restore-29384816" }), source .. ": another job")
  assert(wakes({ job_name = "unit tests", run_url = "https://ci.example/runs/1", job_id = "11" }))
  assert(not wakes({ job_name = "unit tests", run_url = "https://ci.example/runs/2", job_id = "12" }),
    source .. ": the same CI job in another run")
end

-- A resolve closes the alert it belongs to, with and without a label for the severity.
for _, source in ipairs({ "alertmanager", "grafana" }) do
  for _, labels in ipairs({ { host = "a" }, { host = "a", severity = "critical" } }) do
    local function send(status, state)
      return normalize.normalize(source, { status = status, state = state, ruleName = "Disk", labels = labels }, { timestamp = 1000 })
    end
    local opened = dedup.evaluate({}, send("firing", "alerting"), { now = 1000 })
    local closed = dedup.evaluate(opened.state, send("resolved", "ok"), { now = 1060 })
    assert(opened.wakeup and closed.decision == "resolve", source .. ": the resolve was " .. closed.decision)
  end
end
-- A prober watches many targets from one pod: each target is an alert of its own.
local function probe(target)
  return alert("alertmanager", { pod = "prober-59684f744d-dvgv6", instance = target }).fingerprint
end
assert(probe("https://shop.example/health") ~= probe("https://pay.example/health"), "two targets of one prober")
assert(probe("10.1.0.4:9115") == probe("10.1.0.9:9115") and probe("[fd00::4]:9115") == probe("[fd00::9]:9115"))

-- Comes and goes twice, then stays. A critical alert wakes each time; a warning is quiet until it stayed for an hour.
for severity, expected in pairs({
  critical = "open+wake resolve open+wake resolve open+wake dedup dedup dedup",
  warning = "open+wake resolve open+wake resolve flap_suppressed dedup open+wake dedup",
}) do
  local state, got = {}, {}
  for i, step in ipairs({ { 0 }, { 60, "resolved" }, { 120 }, { 180, "resolved" }, { 240 }, { 300 }, { 3840 }, { 3900 } }) do
    if i == 7 then state.open[next(state.open)].last_seen = 1000 + 3780 end -- seen each minute in between
    local signal = alert("alertmanager", { severity = severity })
    signal.status = step[2] or "firing"
    local result = dedup.evaluate(state, signal, { now = 1000 + step[1] })
    state, got[i] = result.state, result.decision .. (result.wakeup and "+wake" or "")
  end
  assert(table.concat(got, " ") == expected, severity .. ": " .. table.concat(got, " "))
end

-- In a storm the warnings become one message; a critical alert still wakes its own owner.
local state, wakeups = {}, {}
for i = 1, 8 do
  local severity = (i == 7) and "critical" or "warning"
  local result = dedup.evaluate(state, alert("alertmanager", { page = tostring(i), severity = severity }), { now = 1000 + i })
  state, wakeups[i] = result.state, result.decision .. (result.wakeup and "+wake" or "")
end
assert(table.concat(wakeups, " ") == "open+wake open+wake open+wake open+wake storm+wake storm open+wake storm",
  table.concat(wakeups, " "))
print("LABEL FINGERPRINT: PASS")
