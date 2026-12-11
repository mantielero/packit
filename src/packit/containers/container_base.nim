## Base container interface.
##
## Containers manage entries and payload storage. Concrete containers
## (like ZIP) implement reading/writing specifics.

import ../types

type
  Container* = ref object of RootObj
    ## Abstract container.
    kind*: ContainerKind

method name*(c: Container): string {.base.} =
  ## Human-readable container name.
  "unknown"

proc newContainerBase*(kind: ContainerKind): Container =
  ## Create a base container (mostly for type scaffolding).
  Container(kind: kind)
