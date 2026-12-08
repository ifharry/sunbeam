import { getA } from './esm-circ-a.mjs';
export let valueB = 'initialB';
export function getB() {
  return valueB;
}
export function readAFromB() {
  return getA();
}
