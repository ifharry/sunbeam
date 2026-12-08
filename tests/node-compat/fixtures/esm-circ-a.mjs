import { getB } from './esm-circ-b.mjs';
export let valueA = 'initialA';
export function getA() {
  return valueA;
}
export function setA(v) {
  valueA = v;
}
export function readBFromA() {
  return getB();
}
