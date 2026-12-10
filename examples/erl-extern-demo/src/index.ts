import * as math from "./math_extern.erl";
import * as kv from "./kv_server.erl";

function assert(cond: boolean, msg: string): void {
  if (!cond) {
    throw new Error(`ASSERTION FAILED: ${msg}`);
  }
}

function assertEq(actual: unknown, expected: unknown, msg: string): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`ASSERTION FAILED (${msg}): got ${a}, expected ${e}`);
  }
}

function main() {
  // 1. Call custom Erlang functions with numbers, lists, objects
  assertEq(math.fib(20), 6765, "math_extern.fib(20)");
  assertEq(math.dot_product([1, 2, 3], [4, 5, 6]), 32, "math_extern.dot_product");

  const st = math.stats([10, 20, 30, 40]);
  assertEq(st.count, 4, "math_extern.stats count");
  assertEq(st.sum, 100, "math_extern.stats sum");
  assertEq(st.min, 10, "math_extern.stats min");
  assertEq(st.max, 40, "math_extern.stats max");
  assertEq(st.avg, 25, "math_extern.stats avg");

  const [okTag, desc] = math.describe_user({ name: "alice", score: 99 });
  assertEq(String(okTag), "ok", "math_extern.describe_user tag");
  assertEq(desc, "alice:99", "math_extern.describe_user value");

  // 2. Pass TypeScript callbacks directly into custom .erl externs!
  const twiceRes = math.apply_twice((x: number) => x * 3 + 1, 2);
  assertEq(twiceRes, 22, "math_extern.apply_twice with TS closure");

  const squares = math.transform_list([1, 2, 3, 4, 5], (x: number) => x * x);
  assertEq(squares, [1, 4, 9, 16, 25], "math_extern.transform_list with TS closure");

  // 3. Start and interact with a real OTP gen_server written in .erl!
  const [startOk, pid] = kv.start_link();
  assertEq(String(startOk), "ok", "kv_server.start_link ok");
  assert(pid !== undefined && pid !== null, "kv_server pid returned");

  assertEq(String(kv.put(pid, "compiler", "sunbeam")), "ok", "kv_server.put 1");
  assertEq(String(kv.put(pid, "runtime", "OTP29")), "ok", "kv_server.put 2");
  assertEq(kv.size(pid), 2, "kv_server.size");
  assertEq(kv.keys(pid), ["compiler", "runtime"], "kv_server.keys");

  const [foundTag, foundVal] = kv.get(pid, "compiler");
  assertEq(String(foundTag), "ok", "kv_server.get ok");
  assertEq(foundVal, "sunbeam", "kv_server.get value");

  const missing = kv.get(pid, "nonexistent");
  assertEq(String(missing), "not_found", "kv_server.get missing");

  kv.delete(pid, "runtime");
  assertEq(kv.size(pid), 1, "kv_server.size after delete");

  assertEq(String(kv.stop(pid)), "ok", "kv_server.stop");

  console.log("PROOF 4 PASSED: erl-extern-demo");
}

main();
