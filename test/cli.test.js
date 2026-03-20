// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("child_process");
const path = require("path");

const CLI = path.join(__dirname, "..", "bin", "nemoclaw.js");

function canSpawnNode() {
  const probe = spawnSync(process.execPath, ["-e", "process.exit(0)"], {
    encoding: "utf-8",
    timeout: 5000,
  });
  return probe.error?.code !== "EPERM";
}

function run(args) {
  const parsedArgs = args ? args.split(/\s+/).filter(Boolean) : [];
  const result = spawnSync(process.execPath, [CLI, ...parsedArgs], {
    encoding: "utf-8",
    timeout: 10000,
    env: { ...process.env, HOME: "/tmp/nemoclaw-cli-test-" + Date.now() },
  });
  return {
    code: result.status,
    out: (result.stdout || "") + (result.stderr || ""),
  };
}

describe("CLI dispatch", () => {
  if (!canSpawnNode()) {
    it("skips when subprocess execution is blocked by the environment", { skip: "node subprocesses unavailable" }, () => {});
    return;
  }

  it("help exits 0 and shows sections", () => {
    const r = run("help");
    assert.equal(r.code, 0);
    assert.ok(r.out.includes("Getting Started"), "missing Getting Started section");
    assert.ok(r.out.includes("Sandbox Management"), "missing Sandbox Management section");
    assert.ok(r.out.includes("Policy Presets"), "missing Policy Presets section");
  });

  it("--help exits 0", () => {
    assert.equal(run("--help").code, 0);
  });

  it("-h exits 0", () => {
    assert.equal(run("-h").code, 0);
  });

  it("no args exits 0 (shows help)", () => {
    const r = run("");
    assert.equal(r.code, 0);
    assert.ok(r.out.includes("nemoclaw"));
  });

  it("unknown command exits 1", () => {
    const r = run("boguscmd");
    assert.equal(r.code, 1);
    assert.ok(r.out.includes("Unknown command"));
  });

  it("list exits 0", () => {
    const r = run("list");
    assert.equal(r.code, 0);
    // With empty HOME, should say no sandboxes
    assert.ok(r.out.includes("No sandboxes"));
  });
});
