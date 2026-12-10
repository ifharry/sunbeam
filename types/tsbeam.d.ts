/**
 * Backwards-compatible `"tsbeam"` / `"tsbeam/*"` module aliases re-exporting `"sunbeam"`.
 * New projects should import directly from `"sunbeam"` (see `types/sunbeam.d.ts`).
 */

/// <reference path="./sunbeam.d.ts" />

declare module "tsbeam" {
  export * from "sunbeam";
}

declare module "tsbeam/gen_server" {
  export * from "sunbeam/gen_server";
  export { default } from "sunbeam/gen_server";
}

declare module "tsbeam/supervisor" {
  export * from "sunbeam/supervisor";
  export { default } from "sunbeam/supervisor";
}

declare module "tsbeam/agent" {
  export * from "sunbeam/agent";
  export { default } from "sunbeam/agent";
}

declare module "tsbeam/task" {
  export * from "sunbeam/task";
  export { default } from "sunbeam/task";
}

declare module "tsbeam/ets" {
  export * from "sunbeam/ets";
  export { default } from "sunbeam/ets";
}

declare module "tsbeam/registry" {
  export * from "sunbeam/registry";
  export { default } from "sunbeam/registry";
}

declare module "tsbeam/process" {
  export * from "sunbeam/process";
  export { default } from "sunbeam/process";
}

declare module "tsbeam/cluster" {
  export * from "sunbeam/cluster";
  export { default } from "sunbeam/cluster";
}

declare module "tsbeam/hot_reload" {
  export * from "sunbeam/hot_reload";
  export { default } from "sunbeam/hot_reload";
}

declare module "tsbeam/pubsub" {
  export * from "sunbeam/pubsub";
  export { default } from "sunbeam/pubsub";
}

declare module "tsbeam/cache" {
  export * from "sunbeam/cache";
  export { default } from "sunbeam/cache";
}

declare module "tsbeam/application" {
  export * from "sunbeam/application";
  export { default } from "sunbeam/application";
}
