import fs from "node:fs";
import path from "node:path";
import { cliProviderEnvironment, cliRuntimeEnvironment, commandFor, writeCliConfiguration, CLI_IDS } from "./cli-adapters.mjs";
import { preflightProvider } from "./preflight.mjs";
import { spawn, spawnSync } from "node:child_process";

const MAX_TASK_BYTES = 64 * 1024;
const WORKSPACE = "/work";
const HOME = "/agent-home";

function cliEnvironment(target, cli = target?.cli.id) {
  return {
    HOME,
    PATH: "/opt/ansible/bin:/usr/local/bin:/usr/bin:/bin",
    XDG_CONFIG_HOME: path.join(HOME, ".config"),
    XDG_CACHE_HOME: path.join(HOME, ".cache"),
    XDG_DATA_HOME: path.join(HOME, ".local", "share"),
    XDG_STATE_HOME: path.join(HOME, ".local", "state"),
    LANG: "C.UTF-8",
    ...cliRuntimeEnvironment(cli),
    ...(target ? cliProviderEnvironment(target, process.env) : {})
  };
}

function runCLI(command, args, env) {
  const child = spawn(command, args, { cwd: WORKSPACE, env, stdio: ["ignore", "inherit", "inherit"] });
  child.once("error", () => { process.exitCode = 127; });
  child.once("close", (code) => { process.exitCode = code ?? 1; });
}

function runtimeDetails() {
  const options = { encoding: "utf8", env: cliEnvironment(), timeout: 5000 };
  const npm = spawnSync("npm", ["--version"], options);
  const dpkg = spawnSync("dpkg-query", ["-W", "-f=${binary:Package}=${Version}\n"], options);
  const controller = spawnSync("python", ["-c", "import ansible, platform; print(platform.python_version()); print(ansible.__version__)"], options);
  if (npm.status !== 0 || dpkg.status !== 0) throw new Error("Could not read runtime dependency versions");
  const sources = "/etc/apt/sources.list.d/debian.sources";
  const snapshots = fs.existsSync(sources)
    ? [...fs.readFileSync(sources, "utf8").matchAll(/^URIs:\s+https:\/\/snapshot\.debian\.org\/archive\/[^/]+\/(\d{8}T\d{6}Z)\//gm)]
        .map((match) => match[1])
    : [];
  return {
    platform: process.platform, architecture: process.arch, node: process.version, npm: npm.stdout.trim(),
    ansible_controller: controller.status === 0 ? controller.stdout.trim().split("\n") : null,
    debian_packages: dpkg.stdout.trim().split("\n").sort(),
    debian_snapshots: [...new Set(snapshots)]
  };
}

async function main() {
  const phase = process.env.BENCHMARK_PHASE;
  fs.mkdirSync(HOME, { recursive: true, mode: 0o700 });
  if (phase === "runtime") {
    console.log(JSON.stringify(runtimeDetails()));
    return;
  }
  if (phase === "version") {
    const cli = process.env.BENCHMARK_CLI;
    if (!CLI_IDS.includes(cli)) throw new Error("Unknown CLI");
    runCLI(cli, ["--version"], cliEnvironment(null, cli));
    return;
  }

  const target = JSON.parse(process.env.BENCHMARK_TARGET);
  if (phase === "preflight") {
    const identity = await preflightProvider(target, process.env);
    process.stdout.write(JSON.stringify({ status: "ok", ...identity }) + "\n");
    return;
  }
  if (phase !== "execution") throw new Error("Unknown benchmark phase");
  const task = fs.readFileSync("/input/task.md");
  if (task.length > MAX_TASK_BYTES || task.includes(0)) throw new Error("Task size or format is invalid");
  const prompt = new TextDecoder("utf-8", { fatal: true }).decode(task);
  const env = cliEnvironment(target);
  writeCliConfiguration(target, HOME);
  const invocation = commandFor(target, prompt);
  runCLI(invocation.command, invocation.args, env);
}

main().catch((error) => {
  process.stderr.write(`Worker failed: ${error.message}\n`);
  process.exitCode = 1;
});
