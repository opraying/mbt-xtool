/**
 * Zero-dependency browser/Node/Bun loader for `xtool_wasm.wasm`
 * (`wasm32-unknown-unknown`, no COOP/COEP or SharedArrayBuffer required).
 */

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8");

/**
 * Instantiate `xtool_wasm` from a URL, `Response`, `ArrayBuffer`, or `Uint8Array`.
 * @param {string | URL | Response | ArrayBuffer | Uint8Array} source
 */
export async function initXtoolWasm(source) {
  let instance;
  if (typeof Response !== "undefined" && source instanceof Response) {
    instance = (await WebAssembly.instantiateStreaming(source, {})).instance;
  } else if (typeof source === "string" || source instanceof URL) {
    const resp = await fetch(source);
    if (typeof WebAssembly.instantiateStreaming === "function") {
      try {
        instance = (await WebAssembly.instantiateStreaming(resp.clone(), {})).instance;
      } catch {
        instance = (await WebAssembly.instantiate(await resp.arrayBuffer(), {})).instance;
      }
    } else {
      instance = (await WebAssembly.instantiate(await resp.arrayBuffer(), {})).instance;
    }
  } else {
    const bytes = source instanceof Uint8Array ? source : new Uint8Array(source);
    instance = (await WebAssembly.instantiate(bytes, {})).instance;
  }

  const exports = instance.exports;
  const memory = exports.memory;

  function readAndFree(ptr, len) {
    const slice = new Uint8Array(memory.buffer, ptr, len);
    const json = textDecoder.decode(slice);
    exports.xtool_wasm_dealloc(ptr, len);
    return JSON.parse(json);
  }

  return {
    capabilities() {
      const lenPtr = exports.xtool_wasm_alloc(4);
      const outPtr = exports.xtool_playground_capabilities(lenPtr);
      const outLen = new DataView(memory.buffer).getUint32(lenPtr, true);
      exports.xtool_wasm_dealloc(lenPtr, 4);
      return readAndFree(outPtr, outLen);
    },

    compile(request) {
      const payload = textEncoder.encode(JSON.stringify(request));
      const reqPtr = exports.xtool_wasm_alloc(payload.length);
      new Uint8Array(memory.buffer, reqPtr, payload.length).set(payload);
      const lenPtr = exports.xtool_wasm_alloc(4);
      const outPtr = exports.xtool_playground_compile(reqPtr, payload.length, lenPtr);
      const outLen = new DataView(memory.buffer).getUint32(lenPtr, true);
      exports.xtool_wasm_dealloc(reqPtr, payload.length);
      exports.xtool_wasm_dealloc(lenPtr, 4);
      return readAndFree(outPtr, outLen);
    },
  };
}
