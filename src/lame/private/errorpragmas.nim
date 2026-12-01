# Included in modules that propagate a LAME exception. Nim 2 infers the
# exception types. Nimony requires an explicit exception type on each routine.
when defined(nimony):
  import ./errors
  {.pragma: lameRaises, raises: LameError.}
else:
  {.pragma: lameRaises.}
