## Run the existing suites while Nimony's standard library has no unittest.

import std/[assertions, syncio]
import lame/private/errors

{.feature: "lenientnils".}
{.feature: "autoclosures".}
{.pragma: untypedTemplate, untyped.}

template suite(name: string, body: untyped) {.untyped.} =
  echo "[Suite] ", name
  block:
    body

template test(name: string, body: untyped) {.untyped.} =
  block:
    proc runTest() =
      echo "  [Test] ", name
      try:
        body
      except LameError as error:
        quit error.msg, 1
      except ErrorCode as error:
        quit $error, 1

    runTest()

template check(condition: untyped) {.untyped.} =
  assert condition

template require(condition: untyped) {.untyped.} =
  assert condition

template expect(errorType: typedesc, body: untyped) {.untyped.} =
  block:
    var caught = false
    try:
      body
    except errorType:
      caught = true
    assert caught
