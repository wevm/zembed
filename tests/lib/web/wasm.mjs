/** @module Exercise guest WebAssembly on both cell hosts. */
export function wasm(check) {
  // A module with one exported function: (i32, i32) -> i32, local.get 0, local.get 1, i32.sub.
  check(`const bytes = Uint8Array.fromHex(
      '0061736d0100000001070160027f7f017f030201000707010373756200000a09010700200020016b0b')
    const { instance } = await WebAssembly.instantiate(bytes)
    text([instance.exports.sub(3, 11), WebAssembly.validate(bytes.subarray(0, -1))].join())`,
    '-8,false')
}
