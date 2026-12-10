import type { Entity, Result } from "@core/index";
import {
  ok,
  err,
  identity,
  mapResult,
  defaultConfig,
  unwrapNonNull,
  castAsString,
  Direction,
  LogLevel,
  BitMask,
  Geometry,
  Animal,
  Dog,
  makeCounter,
  loopClosures,
  testDestructuringAndSpread,
  testOperatorsAndTemplates,
  testControlFlowAndExceptions,
  testBuiltins,
  testAsyncAwait,
  testGenerators,
} from "@core/index";
import { renderCard } from "@ui/render";
import { callAcrossCircular } from "./circular_a.ts";
import { jsGreet, jsVersion } from "./js_helper.js";
import cjsHelper from "./cjs_helper.cjs";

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

async function main() {
  // 1. Generics, types, satisfies, type assertions
  const entity: Entity = { id: 1, name: "sunbeam" };
  assertEq(identity(entity).name, "sunbeam", "generics identity");
  const r1: Result<number> = mapResult(ok(21), (n) => n * 2);
  assert(r1.ok && r1.value === 42, "Result ok map");
  const r2: Result<number> = mapResult(err("bad"), (n: number) => n * 2);
  assert(!r2.ok && r2.error === "bad", "Result err map");
  assertEq(defaultConfig.mode, "beam", "satisfies object");
  assertEq(unwrapNonNull("present"), "present", "non-null assertion");
  assertEq(castAsString("casted"), "casted", "as cast");

  // 2. Enums, const enums, merged namespaces
  assertEq(Direction.Up, 1, "numeric enum start");
  assertEq(Direction.Right, 4, "numeric enum auto-increment");
  assertEq(Direction[2], "Down", "numeric enum reverse mapping");
  assertEq(LogLevel.Info, "INFO", "string enum");
  assertEq(BitMask.Read | BitMask.Exec, 5, "const enum bitmask");
  assert(Geometry.areaCircle(10) > 314, "namespace function 1");
  assertEq(Geometry.perimeterRect(3, 4), 14, "merged namespace function 2");

  // 3. Classes, inheritance, super, #private, getters/setters, parameter properties
  const dog = new Dog("Rex", "Husky");
  assert(dog instanceof Dog, "instanceof Dog");
  assert(dog instanceof Animal, "instanceof Animal");
  assertEq(dog.tag, "dog", "parameter property readonly");
  assertEq(dog.revealSecret(), "secret:Rex", "private field on base class");
  assertEq(dog.speak(), "Rex makes a sound -> Woof (Husky)", "super.speak override");
  dog.learn("sit");
  dog.learn("fetch");
  assertEq(dog.getTricks(), ["sit", "fetch"], "private field on subclass");
  dog.currentEnergy = 85;
  assertEq(dog.currentEnergy, 85, "getter/setter");
  assert(Animal.getSpeciesCount() >= 1, "static field and method");

  // 4. Closures with shared mutable state & loop captures
  const counter = makeCounter(10);
  assertEq(counter.inc(5), 15, "closure inc");
  assertEq(counter.dec(3), 12, "closure dec");
  assertEq(counter.value(), 12, "closure shared state");
  assertEq(loopClosures(), [0, 10, 20, 30, 40], "let loop closures");

  // 5. Destructuring, spread, optional chaining, nullish coalescing, templates
  const ds = testDestructuringAndSpread();
  assertEq(ds.first, 10, "array destructuring first");
  assertEq(ds.second, 99, "array destructuring default");
  assertEq(ds.merged, [0, 30, 40, 50], "array rest & spread");
  assertEq(ds.a, 1, "object destructuring");
  assertEq(ds.nestedX, 42, "nested destructuring");
  assertEq(ds.missing, 7, "object destructuring default");
  assertEq(ds.cloned.extra, "keep", "object rest/spread");
  assertEq(ds.cloned.added, true, "object spread addition");

  const ops = testOperatorsAndTemplates();
  assertEq(ops.v1, 123, "optional chaining call");
  assertEq(ops.v2, -1, "optional chaining + nullish coalescing");
  assertEq(ops.v3, 7, "optional chaining index");
  assertEq(ops.n, 42, "nullish assignment");
  assertEq(ops.flag, true, "logical OR assignment");
  assertEq(ops.truthy, 9, "logical AND assignment");
  assertEq(ops.tagged, "sum=[123]+[7]", "tagged template literal");
  assertEq(ops.interp, "v1=123,v2=-1,n=42", "template literal");

  // 6. Control flow & exceptions
  const cf = testControlFlowAndExceptions();
  assertEq(cf.trace, ["try", "catch:boom", "finally"], "try/catch/finally");
  assertEq(cf.found, "2,2", "labeled break/continue");
  assertEq(cf.switchOut, ["one", "two-or-one", "two-or-one", "other"], "switch fallthrough");
  assertEq(cf.keys.sort(), ["alpha", "beta"], "for-in keys");

  // 7. Built-ins (RegExp, Map, Set, Date, JSON, BigInt)
  const b = testBuiltins();
  assertEq(b.matches, ["foo:12", "bar:34"], "RegExp exec loop");
  assertEq(b.replaced, "hello beam", "RegExp replace");
  assertEq(b.mapSize, 2, "Map size");
  assertEq(b.mapSum, 30, "Map iteration");
  assertEq(b.setValues, [2, 3, 4, 5], "Set values");
  assertEq(b.ts, 1700000000000, "Date timestamp");
  assertEq(b.parsedOk, true, "JSON parse ok");
  assertEq(b.parsedLen, 3, "JSON parse array");
  assertEq(b.bigSum, "19007199254740993", "BigInt addition");
  assertEq(b.bigProd, "24691357802469135780", "BigInt multiplication");

  // 8. Async/await & Promise.all
  const asyncRes = await testAsyncAwait();
  assertEq(asyncRes.results, [6, 14, 22], "async/await + Promise.all");
  assertEq(asyncRes.caughtMsg, "async-fail", "await rejected promise catch");

  // 9. Generators (yield & yield*)
  const genRes = testGenerators();
  assertEq(genRes.seq, [10, 20, 30, 99], "generator yield & yield*");
  assertEq(genRes.accSteps, [0, 5, 12, true], "generator .next(val)");

  // 10. Circular imports, JS module, CJS module
  assertEq(callAcrossCircular(), "ModuleA->ModuleB(sees:ModuleA)", "circular ESM imports");
  assertEq(jsGreet("OTP29"), "Hello from JS, OTP29!", "plain JS ESM import");
  assertEq(jsVersion, 42, "plain JS export");
  assertEq(cjsHelper.cjsMultiply(6, 7), 42, "CJS default import function");
  assertEq(cjsHelper.cjsTag, "from-cjs", "CJS property");

  // 11. JSX/TSX rendering
  const html = renderCard("Sunbeam", ["fast", "otp29"]);
  assertEq(
    html,
    '<div id="card"><h1>Sunbeam</h1><span class="badge">items:2</span><ul><li>fast</li><li>otp29</li></ul></div>',
    "TSX component rendering"
  );

  console.log("PROOF 1 PASSED: ts-full-project");
}

main().catch((e) => {
  console.error("PROOF 1 FAILED:", e);
  process.exit(1);
});
