export function makeCounter(start = 0) {
  let count = start;
  return {
    inc(step = 1): number {
      count += step;
      return count;
    },
    dec(step = 1): number {
      count -= step;
      return count;
    },
    value(): number {
      return count;
    },
  };
}

export function loopClosures(): number[] {
  const fns: Array<() => number> = [];
  for (let i = 0; i < 5; i++) {
    fns.push(() => i * 10);
  }
  return fns.map((fn) => fn());
}

export function testDestructuringAndSpread() {
  const [first, second = 99, ...restArr] = [10, undefined, 30, 40];
  const merged = [0, ...restArr, 50];

  const source = { a: 1, b: 2, nested: { x: 42 }, extra: "keep" };
  const {
    a,
    nested: { x: nestedX },
    missing = 7,
    ...restObj
  } = source as typeof source & { missing?: number };

  const cloned = { ...restObj, added: true };
  return { first, second, merged, a, nestedX, missing, cloned };
}

export function testOperatorsAndTemplates() {
  const obj: { a?: { b?: () => number; list?: number[] } } = {
    a: { b: () => 123, list: [5, 6, 7] },
  };
  const empty: { a?: { b?: () => number } } = {};

  const v1 = obj.a?.b?.() ?? -1;
  const v2 = empty.a?.b?.() ?? -1;
  const v3 = obj.a?.list?.[2] ?? 0;

  let n: number | null = null;
  n ??= 42;
  let flag = false;
  flag ||= true;
  let truthy = 5;
  truthy &&= 9;

  function tag(strings: TemplateStringsArray, ...vals: unknown[]): string {
    let out = "";
    for (let i = 0; i < strings.length; i++) {
      out += strings[i];
      if (i < vals.length) {
        out += `[${String(vals[i])}]`;
      }
    }
    return out;
  }

  const tagged = tag`sum=${v1}+${v3}`;
  const interp = `v1=${v1},v2=${v2},n=${n}`;
  return { v1, v2, v3, n, flag, truthy, tagged, interp };
}

export function testControlFlowAndExceptions() {
  const trace: string[] = [];

  // try / catch / finally
  try {
    trace.push("try");
    throw new Error("boom");
  } catch (e: unknown) {
    trace.push(`catch:${(e as Error).message}`);
  } finally {
    trace.push("finally");
  }

  // labeled loops with break & continue
  let found = "";
  outer: for (let i = 0; i < 4; i++) {
    for (let j = 0; j < 4; j++) {
      if (j === 1) continue;
      if (i === 2 && j === 2) {
        found = `${i},${j}`;
        break outer;
      }
    }
  }

  // switch with fallthrough
  const switchOut: string[] = [];
  for (const k of [1, 2, 3]) {
    switch (k) {
      case 1:
        switchOut.push("one");
      // intentional fallthrough
      case 2:
        switchOut.push("two-or-one");
        break;
      default:
        switchOut.push("other");
    }
  }

  // for-in
  const keys: string[] = [];
  const rec = { alpha: 1, beta: 2 };
  for (const key in rec) {
    keys.push(key);
  }

  return { trace, found, switchOut, keys };
}
