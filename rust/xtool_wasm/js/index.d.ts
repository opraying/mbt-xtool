export interface PlaygroundCompileRequest {
  entry: string;
  files: Record<string, string>;
  alias?: Record<string, string>;
  jsx?: "solid" | "react-jsx" | "react" | "preserve";
  jsx_module?: string;
  jsx_generate?: "dom" | "universal" | "ssr";
  ext_syntax?: boolean;
  format?: "esm" | "iife";
  global_name?: string;
}

export interface PlaygroundCompileResponse {
  ok: boolean;
  code?: string;
  modules?: Record<string, string>;
  externals?: string[];
  exports?: string[];
  warnings?: string[];
  error?: string;
}

export interface PlaygroundCapabilities {
  ok: boolean;
  target: "wasm32-unknown-unknown";
  oxc_version: string;
  ts_solid: boolean;
  ts_ext: boolean;
  requires_coop_coep: false;
}

export interface XtoolWasmPlayground {
  capabilities(): PlaygroundCapabilities;
  compile(request: PlaygroundCompileRequest): PlaygroundCompileResponse;
}

export function initXtoolWasm(
  source: string | URL | Response | ArrayBuffer | Uint8Array,
): Promise<XtoolWasmPlayground>;
