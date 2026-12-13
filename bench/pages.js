// Touch every page before dropping the previous buffer. Repeat the ramp eight times.
let sum = 0
let previous = null
for (let k = 0; k < 64; k++) {
  const bytes = new Uint8Array(((k % 8) + 1) << 20)
  for (let i = 0; i < bytes.length; i += 4096) bytes[i] = 1 + k
  if (previous) sum += previous[previous.length - 4096]
  for (let i = 0; i < bytes.length; i += 4096) sum += bytes[i]
  previous = bytes
}
text(sum)
