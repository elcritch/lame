## Unpredictable string handles for cross-client capabilities.

when defined(nimony):
  import std/crypto/sysrand
else:
  import std/sysrand

proc newOpaqueHandle*(): string =
  var entropy = default(array[16, byte])
  if not urandom(entropy):
    return ""
  const hex = "0123456789abcdef"
  result = newString(entropy.len * 2)
  for i in 0 ..< entropy.len:
    let value = int(entropy[i])
    result[2 * i] = hex[value shr 4]
    result[2 * i + 1] = hex[value and 15]
