/** Keyboard usages (HID page 7) for the simulator's hardware keyboard. */

export const CONTROL = 0xe0;
export const SHIFT = 0xe1;
export const OPTION = 0xe2;
export const COMMAND = 0xe3;

const KEYS = new Map<string, { usage: number; shift: boolean }>();
const put = (name: string, usage: number, shift = false) => KEYS.set(name, { usage, shift });

for (let i = 0; i < 26; i++) {
  put(String.fromCharCode(97 + i), 0x04 + i);
  put(String.fromCharCode(65 + i), 0x04 + i, true);
}
[..."1234567890"].forEach((digit, i) => put(digit, 0x1e + i));
[..."!@#$%^&*()"].forEach((symbol, i) => put(symbol, 0x1e + i, true));
const PUNCTUATION: [string, string, number][] = [
  ["-", "_", 0x2d], ["=", "+", 0x2e], ["[", "{", 0x2f], ["]", "}", 0x30], ["\\", "|", 0x31],
  [";", ":", 0x33], ["'", '"', 0x34], ["`", "~", 0x35], [",", "<", 0x36], [".", ">", 0x37], ["/", "?", 0x38],
];
for (const [plain, shifted, usage] of PUNCTUATION) {
  put(plain, usage);
  put(shifted, usage, true);
}
for (let i = 1; i <= 12; i++) put(`F${i}`, 0x39 + i);
const NAMED: [string, number][] = [
  ["Enter", 0x28], ["Escape", 0x29], ["Backspace", 0x2a], ["Tab", 0x2b], [" ", 0x2c],
  ["Insert", 0x49], ["Home", 0x4a], ["PageUp", 0x4b], ["Delete", 0x4c], ["End", 0x4d], ["PageDown", 0x4e],
  ["ArrowRight", 0x4f], ["ArrowLeft", 0x50], ["ArrowDown", 0x51], ["ArrowUp", 0x52],
];
for (const [name, usage] of NAMED) put(name, usage);

/** The usage for a W3C key name or typed character, and whether it needs Shift; undefined when the keyboard has no such key. */
export function keyUsage(name: string): { usage: number; shift: boolean } | undefined {
  return KEYS.get(name);
}
