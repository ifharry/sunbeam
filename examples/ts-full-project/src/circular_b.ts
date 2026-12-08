import { labelA } from "./circular_a.ts";

export function fromB(): string {
  return `ModuleB(sees:${labelA})`;
}
