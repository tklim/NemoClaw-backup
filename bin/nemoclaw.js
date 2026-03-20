#!/usr/bin/env node
// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

const { execSync, spawnSync } = require("child_process");
const path = require("path");
const fs = require("fs");
const os = require("os");

const { ROOT, SCRIPTS, run, runCapture } = require("./lib/runner");
const {
  ensureApiKey,
  ensureGithubToken,
  getCredential,
  isRepoPrivate,
} = require("./lib/credentials");
const registry = require("./lib/registry");
const nim = require("./lib/nim");
const policies = require("./lib/policies");

// ── Global commands ──────────────────────────────────────────────

const GLOBAL_COMMANDS = new Set([
  "onboard", "list", "deploy", "setup", "setup-spark",
  "start", "stop", "status",
  "help", "--help", "-h",
]);

function getDefaultSandboxName() {
  return registry.getDefault();
}

function captureTrimmed(command) {
  const out = runCapture(command, { ignoreError: true });
  return typeof out === "string" ? out.trim() : "";
}

function getOpenShellPodCreationTimestamp(podName) {
  const containerName = "openshell-cluster-nemoclaw";
  const command = [
    "docker exec",
    containerName,
    "kubectl get pod -n openshell",
    podName,
    "-o jsonpath='{.metadata.creationTimestamp}'",
  ].join(" ");
  return captureTrimmed(command).replace(/^'+|'+$/g, "");
}

function sandboxNeedsReconnectRepairAfterGatewayRestart(sandboxName) {
  if (sandboxName !== "nemoclaw") {
    return false;
  }

  const gatewayCreatedAt = getOpenShellPodCreationTimestamp("openshell-0");
  const sandboxCreatedAt = getOpenShellPodCreationTimestamp(sandboxName);
  if (!gatewayCreatedAt || !sandboxCreatedAt) {
    return false;
  }

  const gatewayMs = Date.parse(gatewayCreatedAt);
  const sandboxMs = Date.parse(sandboxCreatedAt);
  if (!Number.isFinite(gatewayMs) || !Number.isFinite(sandboxMs)) {
    return false;
  }

  // OpenShell 0.0.9 leaves existing sandboxes in a logically "Ready" state
  // across host reboots even when the in-cluster gateway pod is recreated.
  // Those older sandbox runtimes can reject the SSH tunnel handshake from
  // the new gateway. This only signals that reconnect repair may be needed;
  // it must not imply destructive sandbox recreation by default because the
  // sandbox stores OpenClaw state in the container writable layer.
  return gatewayMs > sandboxMs;
}

function allowDestructiveReconnectRepair() {
  return process.env.NEMOCLAW_ALLOW_DESTRUCTIVE_REPAIR === "1";
}

function printReconnectRepairWarning(sandboxName) {
  console.error("");
  console.error(`  Sandbox '${sandboxName}' predates the current OpenShell gateway pod.`);
  console.error("  After host reboot, OpenShell may reject sandbox SSH handshakes until the");
  console.error("  sandbox is recreated. Automatic recreation is disabled by default because");
  console.error("  it would discard /sandbox state such as ~/.openclaw.");
  console.error("");
  console.error("  Non-destructive next step:");
  console.error(`    openshell sandbox connect "${sandboxName}"`);
  console.error("");
  console.error("  If interactive connect still fails and you accept losing sandbox-local state,");
  console.error("  rerun with:");
  console.error(`    NEMOCLAW_ALLOW_DESTRUCTIVE_REPAIR=1 nemoclaw ${sandboxName} connect`);
  console.error("");
}

function tryRawOpenShellConnect(sandboxName) {
  console.log("");
  console.log("  Falling back to raw OpenShell connect to preserve sandbox state...");
  console.log("");
  const result = spawnSync(
    "openshell",
    ["sandbox", "connect", sandboxName],
    { stdio: "inherit" },
  );
  return result.status || 0;
}

function tryKubectlExecConnect(sandboxName) {
  console.log("");
  console.log("  Falling back to direct pod exec to preserve sandbox state...");
  console.log("");
  const result = spawnSync(
    "docker",
    [
      "exec",
      "-it",
      "openshell-cluster-nemoclaw",
      "kubectl",
      "exec",
      "-it",
      "-n",
      "openshell",
      sandboxName,
      "--",
      "/bin/bash",
      "-lc",
      "nemoclaw-start >/tmp/nemoclaw-start.log 2>&1 || true; exec bash -l",
    ],
    { stdio: "inherit" },
  );
  return result.status || 0;
}

async function recreateDefaultSandboxForReconnect() {
  await ensureApiKey();
  console.log("");
  console.log("  Recreating the NemoClaw sandbox to repair the post-reboot OpenShell SSH handshake...");
  console.log("");
  run(`bash "${SCRIPTS}/setup.sh"`);
}

// ── Commands ─────────────────────────────────────────────────────

async function onboard() {
  const { onboard: runOnboard } = require("./lib/onboard");
  await runOnboard();
}

async function setup() {
  console.log("");
  console.log("  ⚠  `nemoclaw setup` is deprecated. Use `nemoclaw onboard` instead.");
  console.log("     Running legacy setup.sh for backwards compatibility...");
  console.log("");
  await ensureApiKey();
  run(`bash "${SCRIPTS}/setup.sh"`);
}

async function setupSpark() {
  await ensureApiKey();
  run(`sudo -E NVIDIA_API_KEY="${process.env.NVIDIA_API_KEY}" bash "${SCRIPTS}/setup-spark.sh"`);
}

async function deploy(instanceName) {
  if (!instanceName) {
    console.error("  Usage: nemoclaw deploy <instance-name>");
    console.error("");
    console.error("  Examples:");
    console.error("    nemoclaw deploy my-gpu-box");
    console.error("    nemoclaw deploy nemoclaw-prod");
    console.error("    nemoclaw deploy nemoclaw-test");
    process.exit(1);
  }
  await ensureApiKey();
  if (isRepoPrivate("NVIDIA/OpenShell")) {
    await ensureGithubToken();
  }
  const name = instanceName;
  const gpu = process.env.NEMOCLAW_GPU || "a2-highgpu-1g:nvidia-tesla-a100:1";

  console.log("");
  console.log(`  Deploying NemoClaw to Brev instance: ${name}`);
  console.log("");

  try {
    execSync("which brev", { stdio: "ignore" });
  } catch {
    console.error("brev CLI not found. Install: https://brev.nvidia.com");
    process.exit(1);
  }

  let exists = false;
  try {
    const out = execSync("brev ls 2>&1", { encoding: "utf-8" });
    exists = out.includes(name);
  } catch {}

  if (!exists) {
    console.log(`  Creating Brev instance '${name}' (${gpu})...`);
    run(`brev create ${name} --gpu "${gpu}"`);
  } else {
    console.log(`  Brev instance '${name}' already exists.`);
  }

  run(`brev refresh`, { ignoreError: true });

  console.log("  Waiting for SSH...");
  for (let i = 0; i < 60; i++) {
    try {
      execSync(`ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no ${name} 'echo ok' 2>/dev/null`, { encoding: "utf-8", stdio: "pipe" });
      break;
    } catch {
      if (i === 59) {
        console.error(`  Timed out waiting for SSH to ${name}`);
        process.exit(1);
      }
      spawnSync("sleep", ["3"]);
    }
  }

  console.log("  Syncing NemoClaw to VM...");
  run(`ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR ${name} 'mkdir -p /home/ubuntu/nemoclaw'`);
  run(`rsync -az --delete --exclude node_modules --exclude .git --exclude src -e "ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR" "${ROOT}/scripts" "${ROOT}/Dockerfile" "${ROOT}/nemoclaw" "${ROOT}/nemoclaw-blueprint" "${ROOT}/bin" "${ROOT}/package.json" ${name}:/home/ubuntu/nemoclaw/`);

  const envLines = [`NVIDIA_API_KEY=${process.env.NVIDIA_API_KEY}`];
  const ghToken = process.env.GITHUB_TOKEN;
  if (ghToken) envLines.push(`GITHUB_TOKEN=${ghToken}`);
  const tgToken = getCredential("TELEGRAM_BOT_TOKEN");
  if (tgToken) envLines.push(`TELEGRAM_BOT_TOKEN=${tgToken}`);
  const envTmp = path.join(os.tmpdir(), `nemoclaw-env-${Date.now()}`);
  fs.writeFileSync(envTmp, envLines.join("\n") + "\n", { mode: 0o600 });
  run(`scp -q -o StrictHostKeyChecking=no -o LogLevel=ERROR "${envTmp}" ${name}:/home/ubuntu/nemoclaw/.env`);
  fs.unlinkSync(envTmp);

  console.log("  Running setup...");
  run(`ssh -t -o StrictHostKeyChecking=no -o LogLevel=ERROR ${name} 'cd /home/ubuntu/nemoclaw && set -a && . .env && set +a && bash scripts/brev-setup.sh'`);

  if (tgToken) {
    console.log("  Starting services...");
    run(`ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR ${name} 'cd /home/ubuntu/nemoclaw && set -a && . .env && set +a && bash scripts/start-services.sh'`);
  }

  console.log("");
  console.log("  Connecting to sandbox...");
  console.log("");
  run(`ssh -t -o StrictHostKeyChecking=no -o LogLevel=ERROR ${name} 'cd /home/ubuntu/nemoclaw && set -a && . .env && set +a && openshell sandbox connect nemoclaw'`);
}

async function start() {
  await ensureApiKey();
  const sandboxName = getDefaultSandboxName();
  if (!sandboxName) {
    console.error("  No default sandbox registered. Run `nemoclaw onboard` first.");
    process.exit(1);
  }
  run(`bash "${SCRIPTS}/start-services.sh" --sandbox "${sandboxName}"`);
}

function stop() {
  const sandboxName = getDefaultSandboxName();
  if (!sandboxName) {
    console.log("");
    console.log("  No default sandbox registered.");
    console.log("");
    return;
  }
  run(`bash "${SCRIPTS}/start-services.sh" --sandbox "${sandboxName}" --stop`);
}

function showStatus() {
  // Show sandbox registry
  const { sandboxes, defaultSandbox } = registry.listSandboxes();
  if (sandboxes.length > 0) {
    console.log("");
    console.log("  Sandboxes:");
    for (const sb of sandboxes) {
      const def = sb.name === defaultSandbox ? " *" : "";
      const model = sb.model ? ` (${sb.model})` : "";
      console.log(`    ${sb.name}${def}${model}`);
    }
    console.log("");
  }

  // Show service status
  if (defaultSandbox) {
    run(`bash "${SCRIPTS}/start-services.sh" --sandbox "${defaultSandbox}" --status`);
  } else {
    run(`bash "${SCRIPTS}/start-services.sh" --status`);
  }
}

function listSandboxes() {
  const { sandboxes, defaultSandbox } = registry.listSandboxes();
  if (sandboxes.length === 0) {
    console.log("");
    console.log("  No sandboxes registered. Run `nemoclaw onboard` to get started.");
    console.log("");
    return;
  }

  console.log("");
  console.log("  Sandboxes:");
  for (const sb of sandboxes) {
    const def = sb.name === defaultSandbox ? " *" : "";
    const model = sb.model || "unknown";
    const provider = sb.provider || "unknown";
    const gpu = sb.gpuEnabled ? "GPU" : "CPU";
    const presets = sb.policies && sb.policies.length > 0 ? sb.policies.join(", ") : "none";
    console.log(`    ${sb.name}${def}`);
    console.log(`      model: ${model}  provider: ${provider}  ${gpu}  policies: ${presets}`);
  }
  console.log("");
  console.log("  * = default sandbox");
  console.log("");
}

// ── Sandbox-scoped actions ───────────────────────────────────────

async function sandboxConnect(sandboxName) {
  const reconnectRepairNeeded = sandboxNeedsReconnectRepairAfterGatewayRestart(sandboxName);
  if (reconnectRepairNeeded && allowDestructiveReconnectRepair()) {
    await recreateDefaultSandboxForReconnect();
  }

  // Ensure port forward is alive before connecting
  run(`openshell forward start --background 18789 "${sandboxName}" 2>/dev/null || true`, { ignoreError: true });
  const sshConfig = runCapture(`openshell sandbox ssh-config "${sandboxName}"`, { ignoreError: true });
  if (!sshConfig) {
    run(`openshell sandbox connect "${sandboxName}"`);
    return;
  }

  const confPath = path.join(os.tmpdir(), `nemoclaw-connect-${sandboxName}-${Date.now()}.ssh`);
  fs.writeFileSync(confPath, sshConfig, { mode: 0o600 });

  // Run the sandbox bootstrap every time before handing control to the user.
  // `nemoclaw-start` is idempotent enough for reconnects and ensures the
  // OpenClaw gateway/token exist before `openclaw tui` is used interactively.
  const remoteCmd = "bash -lc 'nemoclaw-start >/tmp/nemoclaw-start.log 2>&1 || true; exec bash -l'";
  try {
    const result = spawnSync(
      "ssh",
      ["-t", "-F", confPath, `openshell-${sandboxName}`, remoteCmd],
      { stdio: "inherit" },
    );
    if (result.status !== 0) {
      if (result.status === 255 && sandboxName === "nemoclaw" && allowDestructiveReconnectRepair()) {
        await recreateDefaultSandboxForReconnect();
        const retryConfig = runCapture(`openshell sandbox ssh-config "${sandboxName}"`, { ignoreError: true });
        if (retryConfig) {
          fs.writeFileSync(confPath, retryConfig, { mode: 0o600 });
        }
        const retry = spawnSync(
          "ssh",
          ["-t", "-F", confPath, `openshell-${sandboxName}`, remoteCmd],
          { stdio: "inherit" },
        );
        if (retry.status === 0) {
          return;
        }
        console.error(`  Command failed (exit ${retry.status}): ssh -t -F "${confPath}" "openshell-${sandboxName}" ...`);
        process.exit(retry.status || 1);
      }
      if (result.status === 255 && reconnectRepairNeeded && !allowDestructiveReconnectRepair()) {
        const rawStatus = tryRawOpenShellConnect(sandboxName);
        if (rawStatus === 0) {
          return;
        }
        const execStatus = tryKubectlExecConnect(sandboxName);
        if (execStatus === 0) {
          return;
        }
        printReconnectRepairWarning(sandboxName);
      }
      console.error(`  Command failed (exit ${result.status}): ssh -t -F "${confPath}" "openshell-${sandboxName}" ...`);
      process.exit(result.status || 1);
    }
  } finally {
    fs.unlinkSync(confPath);
  }
}

function sandboxStatus(sandboxName) {
  const sb = registry.getSandbox(sandboxName);
  if (sb) {
    console.log("");
    console.log(`  Sandbox: ${sb.name}`);
    console.log(`    Model:    ${sb.model || "unknown"}`);
    console.log(`    Provider: ${sb.provider || "unknown"}`);
    console.log(`    GPU:      ${sb.gpuEnabled ? "yes" : "no"}`);
    console.log(`    Policies: ${(sb.policies || []).join(", ") || "none"}`);
  }

  // openshell info
  run(`openshell sandbox get "${sandboxName}" 2>/dev/null || true`, { ignoreError: true });

  // NIM health
  const nimStat = nim.nimStatus(sandboxName);
  console.log(`    NIM:      ${nimStat.running ? `running (${nimStat.container})` : "not running"}`);
  if (nimStat.running) {
    console.log(`    Healthy:  ${nimStat.healthy ? "yes" : "no"}`);
  }
  console.log("");
}

function sandboxLogs(sandboxName, follow) {
  const followFlag = follow ? " --follow" : "";
  run(`openshell sandbox logs "${sandboxName}"${followFlag}`);
}

async function sandboxPolicyAdd(sandboxName) {
  const allPresets = policies.listPresets();
  const applied = policies.getAppliedPresets(sandboxName);

  console.log("");
  console.log("  Available presets:");
  allPresets.forEach((p) => {
    const marker = applied.includes(p.name) ? "●" : "○";
    console.log(`    ${marker} ${p.name} — ${p.description}`);
  });
  console.log("");

  const { prompt: askPrompt } = require("./lib/credentials");
  const answer = await askPrompt("  Preset to apply: ");
  if (!answer) return;

  const confirm = await askPrompt(`  Apply '${answer}' to sandbox '${sandboxName}'? [Y/n]: `);
  if (confirm.toLowerCase() === "n") return;

  policies.applyPreset(sandboxName, answer);
}

function sandboxPolicyList(sandboxName) {
  const allPresets = policies.listPresets();
  const applied = policies.getAppliedPresets(sandboxName);

  console.log("");
  console.log(`  Policy presets for sandbox '${sandboxName}':`);
  allPresets.forEach((p) => {
    const marker = applied.includes(p.name) ? "●" : "○";
    console.log(`    ${marker} ${p.name} — ${p.description}`);
  });
  console.log("");
}

function sandboxDestroy(sandboxName) {
  console.log(`  Stopping NIM for '${sandboxName}'...`);
  nim.stopNimContainer(sandboxName);

  console.log(`  Deleting sandbox '${sandboxName}'...`);
  run(`openshell sandbox delete "${sandboxName}" 2>/dev/null || true`, { ignoreError: true });

  registry.removeSandbox(sandboxName);
  console.log(`  ✓ Sandbox '${sandboxName}' destroyed`);
}

// ── Help ─────────────────────────────────────────────────────────

function help() {
  console.log(`
  nemoclaw — NemoClaw CLI

  Getting Started:
    nemoclaw onboard                 Interactive setup wizard (recommended)
    nemoclaw setup                   Legacy setup (deprecated, use onboard)
    nemoclaw setup-spark             Set up on DGX Spark (fixes cgroup v2 + Docker)

  Sandbox Management:
    nemoclaw list                    List all sandboxes
    nemoclaw <name> connect          Connect to a sandbox
    nemoclaw <name> status           Show sandbox status and health
    nemoclaw <name> logs [--follow]  View sandbox logs
    nemoclaw <name> destroy          Stop NIM + delete sandbox

  Policy Presets:
    nemoclaw <name> policy-add       Add a policy preset to a sandbox
    nemoclaw <name> policy-list      List presets (● = applied)

  Deploy:
    nemoclaw deploy <instance>       Deploy to a Brev VM and start services

  Services:
    nemoclaw start                   Start services (Telegram, tunnel)
    nemoclaw stop                    Stop all services
    nemoclaw status                  Show sandbox list and service status

  Credentials are prompted on first use, then saved securely
  in ~/.nemoclaw/credentials.json (mode 600).
`);
}

// ── Dispatch ─────────────────────────────────────────────────────

const [cmd, ...args] = process.argv.slice(2);

(async () => {
  // No command → help
  if (!cmd || cmd === "help" || cmd === "--help" || cmd === "-h") {
    help();
    return;
  }

  // Global commands
  if (GLOBAL_COMMANDS.has(cmd)) {
    switch (cmd) {
      case "onboard":     await onboard(); break;
      case "setup":       await setup(); break;
      case "setup-spark": await setupSpark(); break;
      case "deploy":      await deploy(args[0]); break;
      case "start":       await start(); break;
      case "stop":        stop(); break;
      case "status":      showStatus(); break;
      case "list":        listSandboxes(); break;
      default:            help(); break;
    }
    return;
  }

  // Sandbox-scoped commands: nemoclaw <name> <action>
  const sandbox = registry.getSandbox(cmd);
  if (sandbox) {
    const action = args[0] || "connect";
    const actionArgs = args.slice(1);

    switch (action) {
      case "connect":     await sandboxConnect(cmd); break;
      case "status":      sandboxStatus(cmd); break;
      case "logs":        sandboxLogs(cmd, actionArgs.includes("--follow")); break;
      case "policy-add":  await sandboxPolicyAdd(cmd); break;
      case "policy-list": sandboxPolicyList(cmd); break;
      case "destroy":     sandboxDestroy(cmd); break;
      default:
        console.error(`  Unknown action: ${action}`);
        console.error(`  Valid actions: connect, status, logs, policy-add, policy-list, destroy`);
        process.exit(1);
    }
    return;
  }

  // Unknown command — suggest
  console.error(`  Unknown command: ${cmd}`);
  console.error("");

  // Check if it looks like a sandbox name with missing action
  const allNames = registry.listSandboxes().sandboxes.map((s) => s.name);
  if (allNames.length > 0) {
    console.error(`  Registered sandboxes: ${allNames.join(", ")}`);
    console.error(`  Try: nemoclaw <sandbox-name> connect`);
    console.error("");
  }

  console.error(`  Run 'nemoclaw help' for usage.`);
  process.exit(1);
})();
