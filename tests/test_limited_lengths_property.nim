## Property test for limitedLengths (plan v3, Task 0).
## Checks the Kraft inequality and decodability for random frequency
## distributions over the real DEFLATE alphabet sizes/bit limits.

import std/random
import ../src/packit/codecs/deflate_dyn

proc checkKraft(lengths: seq[int]): bool =
  ## Kraft: sum(2^(max-l) for used symbols) <= 2^max  (integer form).
  var maxL = 0
  for l in lengths:
    if l > maxL: maxL = l
  if maxL == 0:
    return true
  var sum = 0'i64
  let limit = 1'i64 shl maxL
  for l in lengths:
    if l > 0:
      sum += 1'i64 shl (maxL - l)
      if sum > limit:
        return false
  sum == limit or sum < limit

proc checkDecodable(lengths: seq[int]): bool =
  ## A prefix code exists iff Kraft holds (sufficient for binary trees
  ## when lengths are integers). Also reject overlong codes.
  for l in lengths:
    if l < 0 or l > 15:
      return false
  checkKraft(lengths)

proc runCase(alphabet, maxBits, seed: int) =
  var rng = initRand(seed)
  # Random frequencies, some zeros.
  var freqs = newSeq[int](alphabet)
  for i in 0 ..< alphabet:
    let roll = rng.rand(100)
    if roll < 10:
      freqs[i] = 0
    elif roll < 30:
      freqs[i] = 1 + rng.rand(3)
    else:
      freqs[i] = 1 + rng.rand(10000)
  let lengths = limitedLengths(freqs, maxBits)
  doAssert lengths.len == alphabet
  for i in 0 ..< alphabet:
    if freqs[i] == 0:
      doAssert lengths[i] == 0
    else:
      doAssert lengths[i] > 0
      doAssert lengths[i] <= maxBits
  doAssert checkDecodable(lengths)

block:
  # Real DEFLATE alphabet shapes.
  let cases = [(286, 15), (30, 15), (19, 7)]
  for (alphabet, maxBits) in cases:
    for seed in 0 ..< 200:
      runCase(alphabet, maxBits, seed)
  # Edge cases.
  for (alphabet, maxBits) in cases:
    # All ones.
    var freqs = newSeq[int](alphabet)
    for i in 0 ..< alphabet:
      freqs[i] = 1
    let l1 = limitedLengths(freqs, maxBits)
    doAssert checkDecodable(l1)
    # Single symbol.
    var one = newSeq[int](alphabet)
    one[alphabet div 2] = 42
    let l2 = limitedLengths(one, maxBits)
    doAssert l2[alphabet div 2] == 1
    doAssert checkDecodable(l2)
    # Two symbols.
    var two = newSeq[int](alphabet)
    two[0] = 5
    two[alphabet - 1] = 7
    let l3 = limitedLengths(two, maxBits)
    doAssert l3[0] == 1
    doAssert l3[alphabet - 1] == 1
    doAssert checkDecodable(l3)
  echo "limitedLengths property: OK"
