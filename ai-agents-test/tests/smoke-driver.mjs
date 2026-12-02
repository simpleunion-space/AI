import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createDockerClient, dockerEnvironment } from "../scripts/docker.mjs";
import { runProcess } from "../scripts/process.mjs";
import { runBenchmark } from "../scripts/run-benchmark.mjs";

const [directory, image, network, realOption, dockerEndpoint] = process.argv.slice(2);
const realCLI = realOption === "True";
const clis = ["opencode", "crush", "kilo"];
const fixtureModel = "fixture-org/fixture-model";
const providers = ["openai", "anthropic"].map((kind) => ({
  id: kind === "openai" ? "routerai" : "fixture-anthropic", display_name: kind, enabled: true, type: `${kind}-compatible`,
  api_key_env: kind === "openai" ? "APERTIS_API_KEY" : "SMOKE_ANTHROPIC_API_KEY",
  ...(kind === "openai"
    ? { base_url: "http://gateway:8080/v1", preflight_token_field: "max_completion_tokens" }
    : { base_url_env: "SMOKE_ANTHROPIC_BASE_URL" }),
  models: [{
    id: fixtureModel, target_id: "fixture", context_window: 65536, max_output_tokens: 1024,
    ...(kind === "openai" ? { route: { tag: "fixture", context_window: 65536 } } : {})
  }]
}));
const configPath = path.join(directory, "benchmark.json");
const taskPath = path.join(directory, "task.md");
const resultsPath = path.join(directory, "results");
fs.mkdirSync(resultsPath);
fs.writeFileSync(path.join(resultsPath, "preserve-manually.txt"), "keep");
const realTask = "Create fixture.txt with the supplied fixture contents, then reply with the fixture marker.";
fs.writeFileSync(taskPath, realCLI ? realTask + "\n" : "-- literal UTF-8 test task: пример\n");
const config = {
  schema_version: 1, task_file: "task.md", execution: { max_parallel: 1, command_timeout_seconds: 45 },
  clis: clis.map((id) => ({ id, display_name: id, enabled: true })),
  providers,
  runs: clis.flatMap((cli) => providers.map((provider) => ({ cli, provider: provider.id, model: fixtureModel })))
};
fs.writeFileSync(configPath, JSON.stringify(config));

const dockerConfig = path.join(directory, "docker-config");
fs.mkdirSync(dockerConfig);
const proxySettings = {
  httpProxy: "http://synthetic:proxy-fixture-secret@proxy.invalid:3128",
  httpsProxy: "http://proxy.invalid:3128",
  ftpProxy: "http://proxy.invalid:3128",
  allProxy: "http://proxy.invalid:3128",
  noProxy: "example.invalid"
};
fs.writeFileSync(path.join(dockerConfig, "config.json"), JSON.stringify({ proxies: { default: proxySettings } }));
const parentEnv = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.toUpperCase() !== "DOCKER_CONTEXT"));
const env = { ...parentEnv, DOCKER_CONFIG: dockerConfig, DOCKER_HOST: dockerEndpoint,
  APERTIS_API_KEY: "q7",
  SMOKE_ANTHROPIC_API_KEY: "q7-fixture-long", SMOKE_ANTHROPIC_BASE_URL: "http://gateway:8080/v1",
  SMOKE_UNUSED_API_KEY: "never-deliver"
};
const proxyNames = ["HTTP_PROXY", "HTTPS_PROXY", "FTP_PROXY", "ALL_PROXY", "NO_PROXY"];
const checkedContainers = new Set();
let verifiedBuild = false;
function client(abort) {
  const phases = new Map();
  return createDockerClient({
    cwd: directory, env, network, signal: abort?.signal,
    async runner(command, args, options) {
      let timer;
      if (abort && args[0] === "start" && phases.get(args.at(-1)) === "execution") {
        timer = setTimeout(() => abort.abort(), 750);
      }
      const result = await runProcess(command, args, options);
      clearTimeout(timer);
      if (args[0] === "build" && args.includes("--iidfile") && result.status === "passed") verifiedBuild = true;
      if (args[0] === "create" && result.status === "passed") {
        const container = result.stdout.toString("utf8").trim();
        phases.set(args[args.indexOf("--name") + 1], options.env.BENCHMARK_PHASE);
        const inspected = await runProcess(command, ["inspect", "--format", "{{json .Config.Env}}", container], options);
        assert.equal(inspected.status, "passed");
        const variables = JSON.parse(inspected.stdout.toString("utf8"));
        for (const name of proxyNames.flatMap((name) => [name, name.toLowerCase()])) {
          assert(variables.includes(name + "="), `Expected empty variable: ${name}`);
        }
        assert(!variables.some((value) => value.includes("proxy.invalid")), "Docker injected the configured fixture proxy");
        checkedContainers.add(container);
      }
      return result;
    }
  });
}
const docker = client();
if (process.platform === "win32") {
  await docker.verifyLocalEngine();
  const buildx = await docker.execute(["buildx", "version"]);
  assert.equal(buildx.status, "passed", "Docker Desktop Buildx is unavailable in the benchmark environment");
}
const options = { configPath, taskPath, resultsPath, image: realCLI ? undefined : image, network, env, docker };
const completed = await Promise.all(Array.from({ length: realCLI ? 1 : 2 }, () => runBenchmark(options)));
if (!realCLI) assert.notEqual(completed[0].output, completed[1].output);
for (const { output, exitCode } of completed) {
  const run = JSON.parse(fs.readFileSync(path.join(output, "run.json"), "utf8"));
  assert.equal(exitCode, 0, `See ${path.join(output, "report.md")}`);
  assert.equal(run.status, "passed");
  assert.equal(run.runtime.platform, "linux");
  if (realCLI) {
    assert(verifiedBuild, "The benchmark did not build its own image with --iidfile");
    const fixtures = path.dirname(fileURLToPath(import.meta.url));
    if (/[,\x22\r\n]/.test(fixtures)) throw new Error("Unsupported Docker mount path for catalog smoke");
    const catalog = await docker.execute(["run", "--rm", "--pull", "never", "--network", "none", "--cap-drop", "ALL",
      "--security-opt", "no-new-privileges", "--add-host", "api.apertis.ai:127.0.0.1",
      "--mount", `type=bind,source=${fixtures},target=/fixtures,readonly`,
      "--entrypoint", "node", run.image_id, "/fixtures/catalog-smoke.mjs"], { timeoutMs: 60000 });
    assert.equal(catalog.status, "passed", catalog.stdout.toString("utf8") + catalog.stderr.toString("utf8"));
    console.log(catalog.stdout.toString("utf8").trim());
    const sources = fs.readFileSync(new URL("../debian.sources", import.meta.url), "utf8");
    const snapshot = sources.match(/\/(\d{8}T\d{6}Z)\//)[1];
    assert(run.runtime.debian_snapshots.includes(snapshot));
    assert.deepEqual(run.runtime.ansible_controller.map((version, index) => index ? version : version.split(".").slice(0, 2).join(".")), ["3.12", "2.20.12"]);
  }
  assert.equal(run.runs.length, 6);
  for (const target of run.runs) {
    assert.equal(target.preflight.status, "passed");
    assert.equal(target.preflight.model_identity, target.provider === "fixture-anthropic" ? "unverified" : "verified");
    assert.equal(target.execution.status, "passed");
    assert.deepEqual(target.cli_token_limits, { context: 65536, output: 1024 });
    const log = fs.readFileSync(path.join(output, target.execution.log_path), "utf8");
    if (realCLI) {
      assert(log.includes("BENCHMARK_FIXTURE_OK"), `Real CLI marker missing: ${target.cli}/${target.provider}`);
      assert.equal(fs.readFileSync(path.join(output, target.execution.workspace_path, "fixture.txt"), "utf8"), "offline tool fixture\n");
    } else {
      const artifact = fs.readFileSync(path.join(output, target.execution.workspace_path, "role.yml"), "utf8");
      assert.equal(fs.readFileSync(path.join(output, target.execution.workspace_path, "Документы", "роль.yml"), "utf8"), "текст\n");
      assert(artifact.includes("[redacted]") && !artifact.includes("q7"));
      assert(log.includes("[redacted]") && !log.includes("q7"));
    }
  }
}
assert.equal(fs.readFileSync(path.join(resultsPath, "preserve-manually.txt"), "utf8"), "keep");
if (!realCLI) {
  config.runs = config.runs.slice(0, 1);
  config.execution.command_timeout_seconds = 5;
  fs.writeFileSync(configPath, JSON.stringify(config));
  fs.writeFileSync(taskPath, "Fixture timeout\n");
  const timedOut = await runBenchmark(options);
  assert.equal(timedOut.exitCode, 1);
  const run = JSON.parse(fs.readFileSync(path.join(timedOut.output, "run.json"), "utf8"));
  assert.equal(run.runs[0].preflight.status, "passed");
  assert.equal(run.runs[0].execution.status, "timeout");

  const controller = new AbortController();
  config.execution.command_timeout_seconds = 30;
  fs.writeFileSync(configPath, JSON.stringify(config));
  const cancelled = await runBenchmark({ ...options, signal: controller.signal, docker: client(controller) });
  assert.equal(cancelled.exitCode, 1);
  const cancelledRun = JSON.parse(fs.readFileSync(path.join(cancelled.output, "run.json"), "utf8"));
  assert.equal(cancelledRun.status, "cancelled");
  assert.equal(cancelledRun.runs[0].execution.status, "cancelled");

  config.providers[0].base_url = "http://gateway:8080/wrong-model/v1";
  config.runs.push({ cli: "opencode", provider: "fixture-anthropic", model: fixtureModel });
  fs.writeFileSync(configPath, JSON.stringify(config));
  fs.writeFileSync(taskPath, "-- literal UTF-8 test task: пример\n");
  const partial = await runBenchmark({ ...options, allowPartial: true });
  assert.equal(partial.exitCode, 1);
  const partialRun = JSON.parse(fs.readFileSync(path.join(partial.output, "run.json"), "utf8"));
  assert.equal(partialRun.status, "partial");
  const [target, available] = partialRun.runs;
  assert.equal(target.preflight.status, "failed");
  assert.deepEqual(target.execution, { status: "skipped", reason: "preflight_failed" });
  assert.match(fs.readFileSync(path.join(partial.output, target.preflight.log_path), "utf8"), /different model ID/);
  assert.equal(available.execution.status, "passed");
}
assert(checkedContainers.size > 0);
const remaining = await runProcess("docker", ["ps", "--all", "--quiet", "--no-trunc",
  "--filter", "label=dev.simpleunion.ai-benchmark=worker"], {
  cwd: directory, env: dockerEnvironment(env), timeoutMs: 30000, maxBytes: 1024 * 1024
});
assert.equal(remaining.status, "passed");
assert(!remaining.stdout.toString("utf8").trim().split(/\s+/).some((container) => checkedContainers.has(container)),
  "A smoke worker container, including a version worker, was not removed");
console.log(realCLI ? "Offline smoke verified all six pinned CLI/provider combinations."
  : "Offline smoke verified concurrent runs, six CLI/provider combinations, Unicode exports, proxy exclusion, timeout, cancellation and partial execution.");
