## One-use activation tokens and the seat events that authorize their creation.

import std/[monotimes, times]
when defined(nimony):
  import std/crypto/sysrand
else:
  import std/sysrand

type
  ActivationTrigger* = object
    serial*: uint32
    deadline*: MonoTime

  ActivationToken = object
    value: string
    deadline: MonoTime

  ActivationTokens* = object
    tokens: seq[ActivationToken]

const MaxTokens = 64

proc newTrigger*(serial: uint32): ActivationTrigger =
  ActivationTrigger(serial: serial, deadline: getMonoTime() + initDuration(seconds = 5))

proc issueToken*(store: var ActivationTokens, authorized: bool): string =
  var entropy = default(array[16, byte])
  if not urandom(entropy):
    return ""
  const hex = "0123456789abcdef"
  result = newString(entropy.len * 2)
  for i in 0 ..< entropy.len:
    let value = int(entropy[i])
    result[2 * i] = hex[value shr 4]
    result[2 * i + 1] = hex[value and 15]
  if authorized:
    let now = getMonoTime()
    for i in countdown(store.tokens.high, 0):
      if store.tokens[i].deadline <= now:
        store.tokens.delete(i)
    if store.tokens.len >= MaxTokens:
      store.tokens.delete(0)
    store.tokens.add ActivationToken(
      value: result, deadline: now + initDuration(seconds = 10)
    )

proc redeemToken*(store: var ActivationTokens, value: string): bool =
  for i in 0 ..< store.tokens.len:
    if store.tokens[i].value == value:
      result = getMonoTime() < store.tokens[i].deadline
      store.tokens.delete(i)
      return
  false
