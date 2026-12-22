import { SwiftRuntime } from "./JavaScriptKit.mjs";
import { WASI, File, OpenFile, ConsoleStdout } from "./wasi/index.js";

const swift = new SwiftRuntime();
const wasi = new WASI(["ValidatorWeb"], [], [
  new OpenFile(new File([])),
  ConsoleStdout.lineBuffered(line => console.log(line)),
  ConsoleStdout.lineBuffered(line => console.error(line)),
], { debug: false });
const { instance } = await WebAssembly.instantiateStreaming(fetch("./ValidatorWeb.wasm"), {
  javascript_kit: swift.wasmImports,
  wasi_snapshot_preview1: wasi.wasiImport,
});
swift.setInstance(instance);
wasi.initialize(instance);
swift.main();
