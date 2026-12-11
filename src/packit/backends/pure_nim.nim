## Pure Nim backend marker.
##
## Phase 1 implementation is pure Nim by default. This module exists to
## anchor backend selection and future backend-specific wiring.

const
  pureNimBackend* = true
  backendName* = "pure-nim"
