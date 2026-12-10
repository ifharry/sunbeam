import * as lists from "otp:lists";
import * as maps from "otp:maps";
import * as ets from "otp:ets";
import * as erlang from "otp:erlang";
import * as otpCrypto from "otp:crypto";
import * as otpMath from "otp:math";
import * as otpString from "otp:string";
import * as otpBinary from "otp:binary";
import * as otpJson from "otp:json";
import * as otpTimer from "otp:timer";
import * as otpQueue from "otp:queue";
import * as otpSets from "otp:sets";
import * as otpCalendar from "otp:calendar";
import * as otpRand from "otp:rand";
import * as otpOs from "otp:os";
import * as genServer from "otp:gen_server";
import * as interop from "otp:interop";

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
  // 1. otp:lists — including passing JS closures directly to OTP higher-order functions!
  assertEq(lists.reverse([1, 2, 3, 4]), [4, 3, 2, 1], "lists.reverse");
  assertEq(lists.sort([3, 1, 4, 1, 5, 9]), [1, 1, 3, 4, 5, 9], "lists.sort");
  assertEq(lists.seq(1, 5), [1, 2, 3, 4, 5], "lists.seq");
  assertEq(lists.sum([10, 20, 30]), 60, "lists.sum");

  const mapped = lists.map((x: number) => x * 10, [1, 2, 3, 4]);
  assertEq(mapped, [10, 20, 30, 40], "lists.map with JS closure");

  const filtered = lists.filter((x: number) => x % 2 === 0, [1, 2, 3, 4, 5, 6]);
  assertEq(filtered, [2, 4, 6], "lists.filter with JS closure");

  const folded = lists.foldl((elem: number, acc: number) => acc + elem, 100, [1, 2, 3, 4]);
  assertEq(folded, 110, "lists.foldl with JS closure");

  // 2. otp:maps
  const m1 = maps.put("lang", "sunbeam", maps.put("otp", 29, {}));
  assertEq(maps.get("lang", m1), "sunbeam", "maps.get");
  assertEq(maps.get("otp", m1), 29, "maps.get number");
  const m2 = maps.merge(m1, { fast: true });
  assertEq(maps.get("fast", m2), true, "maps.merge");

  // 3. otp:ets — real OTP ETS table created & queried from TypeScript!
  const tid = ets.new(interop.atom("sunbeam_demo_tab"), [
    interop.atom("set"),
    interop.atom("private"),
  ]);
  ets.insert(tid, interop.tuple("k1", 100));
  ets.insert(tid, interop.tuple("k2", 200));
  const lookupRes = ets.lookup(tid, "k1");
  assertEq(lookupRes.length, 1, "ets.lookup length");
  assertEq(lookupRes[0][0], "k1", "ets.lookup tuple[0]");
  assertEq(lookupRes[0][1], 100, "ets.lookup tuple[1]");
  ets.delete(tid);

  // 4. otp:erlang + otp:interop — spawn a BEAM process with a JS closure and pass messages!
  const selfPid = erlang.self();
  assert(interop.isPid(selfPid), "erlang.self() returns BEAM pid");

  const childPid = erlang.spawn(() => {
    const msg = interop.receive(2000);
    const [fromPid, payload] = msg;
    interop.send(fromPid, interop.tuple(interop.atom("reply"), payload * 2));
  });
  assert(interop.isPid(childPid), "erlang.spawn returns BEAM pid");
  interop.send(childPid, interop.tuple(selfPid, 21));
  const reply = interop.receive(2000);
  assert(interop.isTuple(reply), "receive returns OTP tuple");
  assertEq(String(reply[0]), "reply", "BEAM reply tag");
  assertEq(reply[1], 42, "BEAM reply payload");

  const otpRel = erlang.system_info(interop.atom("otp_release"));
  assert(String(otpRel).length > 0, "erlang.system_info(otp_release)");

  // 5. otp:crypto
  const sha = otpCrypto.hash(interop.atom("sha256"), "sunbeam");
  assert(sha !== undefined && sha !== null, "otp:crypto.hash");
  const randBytes = otpCrypto.strong_rand_bytes(16);
  assert(randBytes !== undefined && randBytes !== null, "otp:crypto.strong_rand_bytes");

  // 6. otp:math
  assertEq(otpMath.sqrt(144), 12, "otp:math.sqrt");
  assert(otpMath.pi() > 3.14 && otpMath.pi() < 3.15, "otp:math.pi");
  assertEq(otpMath.pow(2, 10), 1024, "otp:math.pow");

  // 7. otp:string
  assertEq(otpString.uppercase("sunbeam"), "SUNBEAM", "otp:string.uppercase");
  assertEq(otpString.lowercase("OTP29"), "otp29", "otp:string.lowercase");
  assertEq(otpString.trim("  hello  "), "hello", "otp:string.trim");
  assertEq(otpString.length("hello"), 5, "otp:string.length");

  // 8. otp:binary
  const splitBin = otpBinary.split("a,b,c", ",", [interop.atom("global")]);
  assertEq(splitBin, ["a", "b", "c"], "otp:binary.split");
  assertEq(otpBinary.copy("ab", 3), "ababab", "otp:binary.copy");

  // 9. otp:json (OTP 27+ built-in json module!)
  const decoded = otpJson.decode('{"beam":29,"ok":true}');
  assertEq(decoded.beam, 29, "otp:json.decode number");
  assertEq(decoded.ok, true, "otp:json.decode bool");
  const encoded = erlang.iolist_to_binary(otpJson.encode({ hello: "otp29" }));
  assert(String(encoded).includes("otp29"), "otp:json.encode");

  // 10. otp:timer
  const sleepRes = otpTimer.sleep(5);
  assertEq(String(sleepRes), "ok", "otp:timer.sleep");

  // 11. otp:queue
  let q = otpQueue.new();
  q = otpQueue.in("first", q);
  q = otpQueue.in("second", q);
  assertEq(otpQueue.to_list(q), ["first", "second"], "otp:queue.to_list");
  const outRes = otpQueue.out(q);
  const [valTuple] = outRes;
  assertEq(valTuple[1], "first", "otp:queue.out");

  // 12. otp:sets
  let s = otpSets.new();
  s = otpSets.add_element("a", s);
  s = otpSets.add_element("b", s);
  s = otpSets.add_element("a", s);
  assertEq(otpSets.size(s), 2, "otp:sets.size");
  assertEq(otpSets.is_element("b", s), true, "otp:sets.is_element");

  // 13. otp:calendar
  const utc = otpCalendar.universal_time();
  assert(interop.isTuple(utc) && utc.length === 2, "otp:calendar.universal_time");
  assertEq(otpCalendar.day_of_the_week(2026, 12, 8), 2, "otp:calendar.day_of_the_week");

  // 14. otp:rand
  const r = otpRand.uniform(100);
  assert(r >= 1 && r <= 100, "otp:rand.uniform");

  // 15. otp:os
  const osType = otpOs.type();
  assert(interop.isTuple(osType) && osType.length === 2, "otp:os.type");
  const sysTime = otpOs.system_time(interop.atom("millisecond"));
  assert(sysTime > 1700000000000, "otp:os.system_time");

  // 16. otp:gen_server
  assert(typeof genServer.start_link === "function", "otp:gen_server.start_link exists");
  assert(typeof genServer.call === "function", "otp:gen_server.call exists");
  assert(typeof genServer.cast === "function", "otp:gen_server.cast exists");
  assert(typeof genServer.stop === "function", "otp:gen_server.stop exists");

  // 17. otp:interop.listModules()
  const allMods = interop.listModules();
  assert(Array.isArray(allMods) && allMods.length > 100, "otp:interop.listModules returns OTP modules");

  console.log(`PROOF 3 PASSED: otp-bindings-demo (${allMods.length} OTP modules visible)`);
}

main();
