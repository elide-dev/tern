import { readFileSync } from "node:fs";

/** Build macro: keep the decoder in the Android bundle, without a runtime fetch or a sidecar. */
export function webpDecoder(): string {
  const url = import.meta.resolve("@jsquash/webp/codec/dec/webp_dec.wasm");
  return readFileSync(new URL(url), "base64");
}
