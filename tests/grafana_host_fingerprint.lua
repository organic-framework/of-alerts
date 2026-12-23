-- One Grafana rule can fire for several hosts at once. Run from the package root: lua5.4 tests/grafana_host_fingerprint.lua
package.path = "./?.lua;" .. package.path
local normalize = require("lib.normalize")
local dedup = require("lib.dedup")

local function grafana(labels, state)
  labels.alertname = "Disk almost full"
  return normalize.normalize("grafana", {
    state = state or "alerting", ruleName = "Disk almost full", ruleUid = "disk-almost-full", folderTitle = "Hosts",
    labels = labels,
  }, { timestamp = 1000 })
end

-- Two hosts firing the same rule are two alerts: the second wakes its owner while the first is still open.
local east, west = grafana({ host = "db-east" }), grafana({ host = "db-west" })
assert(east.fingerprint ~= west.fingerprint, "two hosts must not share a fingerprint")
local first = dedup.evaluate({}, east, { now = 1000 })
assert(first.decision == "open" and first.wakeup == true)
local second = dedup.evaluate(first.state, west, { now = 1060 })
assert(second.decision == "open" and second.wakeup == true, "the second host was " .. tostring(second.decision))

-- The same host again is a duplicate, and its resolve closes its own alert only.
local again = dedup.evaluate(second.state, grafana({ host = "db-east" }), { now = 1120 })
assert(again.decision == "dedup" and again.wakeup == false)
local resolved = dedup.evaluate(again.state, grafana({ host = "db-east" }, "ok"), { now = 1180 })
assert(resolved.state.open[east.fingerprint] == nil, "db-east stays open after its resolve")
assert(resolved.state.open[west.fingerprint] ~= nil, "db-west was closed by db-east's resolve")

-- The host counts also beside a pod, a service or an instance.
for _, name in ipairs({ "pod", "service", "instance" }) do
  local on_east, on_west = { host = "db-east", [name] = "checkout" }, { host = "db-west", [name] = "checkout" }
  assert(grafana(on_east).fingerprint ~= grafana(on_west).fingerprint, "two hosts share a fingerprint beside " .. name)
end
print("GRAFANA HOST FINGERPRINT: PASS")
