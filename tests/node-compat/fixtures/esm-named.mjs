export let counter = 0;
export function increment() {
  counter += 1;
  return counter;
}
export const greeting = 'hello-esm';
export default function defaultFn(x) {
  return x + 100;
}
