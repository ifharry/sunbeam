export function testBuiltins() {
  // RegExp
  const re = /([a-z]+)-(\d+)/g;
  const text = "foo-12 bar-34";
  const matches: string[] = [];
  let m: RegExpExecArray | null;
  while ((m = re.exec(text)) !== null) {
    matches.push(`${m[1]}:${m[2]}`);
  }
  const replaced = "hello world".replace(/world/, "beam");

  // Map & Set
  const map = new Map<string, number>();
  map.set("a", 10);
  map.set("b", 20);
  let mapSum = 0;
  for (const [, v] of map) {
    mapSum += v;
  }

  const set = new Set<number>([1, 2, 2, 3, 4]);
  set.add(5);
  set.delete(1);

  // Date
  const d = new Date(1700000000000);
  const ts = d.getTime();

  // JSON
  const jsonStr = JSON.stringify({ ok: true, nums: [1, 2, 3] });
  const parsed = JSON.parse(jsonStr);

  // BigInt
  const bigA = 9007199254740993n;
  const bigB = 10000000000000000n;
  const bigSum = (bigA + bigB).toString();
  const bigProd = (12345678901234567890n * 2n).toString();

  return {
    matches,
    replaced,
    mapSize: map.size,
    mapSum,
    setValues: [...set],
    ts,
    parsedOk: parsed.ok,
    parsedLen: parsed.nums.length,
    bigSum,
    bigProd,
  };
}

export async function asyncDouble(n: number): Promise<number> {
  const val = await Promise.resolve(n);
  return val * 2;
}

export async function testAsyncAwait() {
  const results = await Promise.all([
    asyncDouble(3),
    asyncDouble(7),
    asyncDouble(11),
  ]);

  let caughtMsg = "";
  try {
    await Promise.reject(new Error("async-fail"));
  } catch (e: unknown) {
    caughtMsg = (e as Error).message;
  }

  return { results, caughtMsg };
}

function* innerGen() {
  yield 20;
  yield 30;
  return 99;
}

export function* outerGen() {
  yield 10;
  const ret: number = yield* innerGen();
  yield ret;
  return "done";
}

export function* accumulatorGen(): Generator<number, number, number> {
  let total = 0;
  const a = yield total;
  total += a;
  const b = yield total;
  total += b;
  return total;
}

export function testGenerators() {
  const seq: number[] = [];
  for (const v of outerGen()) {
    seq.push(v);
  }

  const acc = accumulatorGen();
  const s1 = acc.next();
  const s2 = acc.next(5);
  const s3 = acc.next(7);

  return {
    seq,
    accSteps: [s1.value, s2.value, s3.value, s3.done],
  };
}
