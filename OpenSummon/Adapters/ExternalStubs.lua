local _, OS = ...

-- ==== External Network Stubs ====
-- Disabled-by-default Phase 2 placeholders registered in deterministic UI order.
-- Setting isStub = true keeps AdapterHost.RunFix from running repair steps on
-- placeholder rows while still listing them as "Coming soon." in the Networks UI.

local function registerStub(id, label)
  -- Allocate a fresh descriptor table per stub so AdapterHost state stays isolated.
  OS.AdapterHost.Register({
    id = id,
    label = label,
    enabledDefault = false,
    readOnly = true,
    isStub = true,
    stubNote = "Coming soon.",
  })
end

registerStub("demondash", "Demon Dash")
registerStub("oddjobs", "Odd Jobs")
