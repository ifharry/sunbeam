import { fromB } from "./circular_b.ts";

export const labelA = "ModuleA";

export function callAcrossCircular(): string {
  return `${labelA}->${fromB()}`;
}
