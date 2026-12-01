import std/[algorithm, os, strutils]

switch("path", thisDir() / "src")

proc runUnitTests(command = "nim r --outdir:build", flags = "") =
  mkDir "build"
  for path in listFiles("tests").sorted:
    let file = splitFile(path)
    if file.ext == ".nim" and file.name.startsWith("t"):
      exec command & " " & flags & " " & quoteShell(path)

task test, "Run the protocol tests":
  runUnitTests()

task testAll, "Run the protocol tests with ARC, ORC, and atomicArc":
  for mm in ["arc", "orc", "atomicArc"]:
    runUnitTests(flags = "--mm:" & mm)

task testThreadsOff, "Run the protocol tests with threads disabled":
  runUnitTests(flags = "--threads:off")

task testNimony, "Run the headless suites with Nimony":
  mkDir "build/nimony-tests"
  runUnitTests(
    "nimony c -r --path:src --nimcache:build/nimony-cache --outdir:build/nimony-tests"
  )

task testLocal, "Present a Metal frame in a local Siwin window":
  when defined(macosx):
    mkDir "build"
    exec "nim r --outdir:build tests/macos/tpresent.nim"
  else:
    quit "The local Metal display test requires macOS.", 1
