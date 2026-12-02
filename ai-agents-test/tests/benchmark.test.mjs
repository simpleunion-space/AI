import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { parseBenchmarkConfig } from "../scripts/benchmark-config.mjs";
import { cliProviderEnvironment, commandFor, requestModelId } from "../scripts/cli-adapters.mjs";
import { makeRedactor, readWorkspace, saveWorkspace } from "../scripts/artifacts.mjs";
import { createDockerClient, dockerEnvironment, isLocalDockerEndpoint } from "../scripts/docker.mjs";
import { renderReport, writeReport } from "../scripts/generate-report.mjs";
import { createOutputStaging, removeOutputStaging } from "../scripts/persistence.mjs";
import { preflightProvider } from "../scripts/preflight.mjs";
import { runProcess } from "../scripts/process.mjs";
import { runBenchmark } from "../scripts/run-benchmark.mjs";

const moduleRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const source = fs.readFileSync(path.join(moduleRoot, "benchmark.json"), "utf8");
const cleanProcess = { cwd: moduleRoot, env: dockerEnvironment(process.env), timeoutMs: 2000, maxBytes: 1024 };

function fixture() {
  const config = JSON.parse(source);
  config.providers = ["openai-compatible", "anthropic-compatible"].map((type, index) => ({
    id: type, type, enabled: true, display_name: type,
    api_key_env: `FIXTURE${index}_API_KEY`, base_url_env: `FIXTURE${index}_BASE_URL`,
    models: [{ id: "fixture-model", target_id: "fixture", context_window: 4096, max_output_tokens: 1024 }]
  }));
  config.runs = config.clis.flatMap((cli) => config.providers.map((provider) => ({
    cli: cli.id, provider: provider.id, model: "fixture-model"
  })));
  return config;
}

test("validates the RouterAI matrix, legacy configs, token fields and paths", () => {
  const standard = parseBenchmarkConfig("\ufeff" + source);
  assert.equal(standard.runs.length, 21);
  assert.deepEqual(standard.providers.map(({ id, type, baseUrl, apiKeyEnv }) => ({ id, type, baseUrl, apiKeyEnv })), [{
    id: "routerai", type: "openai-compatible", baseUrl: "https://routerai.ru/api/v1", apiKeyEnv: "ROUTERAI_API_KEY"
  }]);
  assert.deepEqual(standard.providers[0].models.map(({ id }) => id), [
    "anthropic/claude-haiku-5.5", "openai/gpt-6-luna", "qwen/qwen3.8-omni-flash",
    "qwen/qwen3.8-27b", "deepseek/deepseek-v4.1-flash", "sber/gigachat-4", "sber/gigachat-4-37b"
  ]);
  assert(standard.runs.every(({ provider }) => provider.preflightTokenField === "max_completion_tokens"));
  const models = standard.providers[0].models;
  assert.deepEqual(models.map(({ route }) => route.tag),
    ["anthropic", "openai", "alibaba", "deepinfra", "byteplus", "cloud-ru", "cloud-ru"]);
  assert.deepEqual(models.map(({ contextWindow }) => contextWindow),
    [1000000, 930192, 991808, 262144, 1000000, 1000000, 262000]);
  assert.equal(models[5].route.max_completion_tokens, null);
  assert.equal(models[3].route.max_completion_tokens, 235929);
  assert.equal(models[3].maxOutputTokens, 8192);
  assert.equal(requestModelId(models[3]), "qwen/qwen3.8-27b@provider=deepinfra&allow_fallbacks=false");
  const invalidRoute = JSON.parse(source);
  invalidRoute.providers[0].models[0].route.tag = "anthropic&allow_fallbacks=true";
  assert.throws(() => parseBenchmarkConfig(JSON.stringify(invalidRoute)), /endpoint tag/);
  const cases = [
    [(config) => { config.extra = "unused"; }, /unsupported fields/],
    [(config) => { config.execution.command_timeout_seconds = 2147484; }, /1 to 3600/],
    [(config) => { config.providers[0].api_key_env = "PATH"; }, /API_KEY/],
    [(config) => { config.providers[0].models[0].target_id = "con"; }, /portable/],
    [(config) => { config.providers[0].models[0].id = "invalid model"; }, /characters/],
    [(config) => { delete config.providers[0].models[0].context_window; }, /valid context_window/],
    [(config) => { config.providers[0].models[0].preflight_model_aliases = ["fixture-model"]; }, /distinct alternative/],
    [(config) => { config.providers[0].base_url = "https://test.invalid"; }, /exactly one/],
    [(config) => { delete config.providers[0].base_url_env; }, /exactly one/],
    [(config) => { config.providers[1].preflight_token_field = "max_completion_tokens"; }, /Anthropic requires max_tokens/]
  ];
  for (const [mutate, error] of cases) {
    const config = fixture();
    mutate(config);
    assert.throws(() => parseBenchmarkConfig(JSON.stringify(config)), error);
  }
  const native = fixture();
  native.providers = [{ ...native.providers[0], id: "openrouter", type: "openrouter", api_key_env: "OPENROUTER_API_KEY" }];
  delete native.providers[0].base_url_env;
  native.runs = [{ cli: "crush", provider: "openrouter", model: "fixture-model" }];
  assert.equal(parseBenchmarkConfig(JSON.stringify(native)).runs[0].provider.id, "openrouter");
  native.providers[0].api_key_env = "CUSTOM_API_KEY";
  assert.throws(() => parseBenchmarkConfig(JSON.stringify(native)), /native OpenRouter/);
});

test("isolates compatible credentials while keeping native OpenRouter credentials", () => {
  const config = fixture();
  config.providers[0].api_key_env = "APERTIS_API_KEY";
  config.providers[0].base_url_env = "APERTIS_BASE_URL";
  const target = parseBenchmarkConfig(JSON.stringify(config)).runs[0];
  const env = {
    APERTIS_API_KEY: "synthetic-only", APERTIS_BASE_URL: "http://mock.invalid/v1/",
    OPENROUTER_API_KEY: "native-fixture"
  };
  assert.deepEqual(cliProviderEnvironment(target, env), {
    BENCHMARK_PROVIDER_API_KEY: "synthetic-only", BENCHMARK_PROVIDER_BASE_URL: "http://mock.invalid/v1"
  });
  assert.deepEqual(cliProviderEnvironment({ ...target, provider: { type: "openrouter" } }, env), {
    OPENROUTER_API_KEY: "native-fixture"
  });
});

test("keeps a prompt beginning with a hyphen separate from CLI options", () => {
  for (const target of parseBenchmarkConfig(JSON.stringify(fixture())).runs) {
    const invocation = commandFor(target, "-- A literal task argument");
    assert.deepEqual(invocation.args.slice(-2), ["--", "-- A literal task argument"]);
  }
});

test("preflight preserves a pinned route and caps a small model request", async () => {
  const config = JSON.parse(source);
  config.providers[0].models[0].max_output_tokens = 32;
  const target = parseBenchmarkConfig(JSON.stringify(config)).runs[0];
  const result = await preflightProvider(target, { ROUTERAI_API_KEY: "synthetic-only" }, async (_url, options) => {
    const body = JSON.parse(options.body);
    assert.equal(body.model, "anthropic/claude-haiku-5.5@provider=anthropic&allow_fallbacks=false");
    assert.equal(body.max_completion_tokens, 32);
    assert.equal(body.max_tokens, undefined);
    return Response.json({ model: body.model, choices: [{ finish_reason: "stop", message: { content: "OK" } }] });
  });
  assert.equal(result.model_identity, "verified");
});

test("sends a bounded tool-free protocol request for every configured pair", async () => {
  for (const target of parseBenchmarkConfig(JSON.stringify(fixture())).runs) {
    const anthropic = target.provider.type === "anthropic-compatible";
    const env = {
      [target.provider.apiKeyEnv]: "fixture-auth",
      [target.provider.baseUrlEnv]: "http://mock.invalid/v1/"
    };
    const valid = anthropic
      ? { stop_reason: "end_turn", content: [{ type: "text", text: "OK" }] }
      : { choices: [{ finish_reason: "stop", message: { content: "OK" } }] };
    const unverified = await preflightProvider(target, env, async (url, options) => {
      assert.equal(url.pathname, anthropic ? "/v1/messages" : "/v1/chat/completions");
      assert.equal(options.headers[anthropic ? "x-api-key" : "authorization"], anthropic ? "fixture-auth" : "Bearer fixture-auth");
      assert.equal(options.redirect, "error");
      const body = JSON.parse(options.body);
      assert.equal(body.model, target.model.id);
      assert.equal(body.tools, undefined);
      assert.equal(body.max_tokens, 512);
      assert.equal(body.max_completion_tokens, undefined);
      return Response.json(valid);
    });
    const answer = (model) => async () => Response.json({ ...valid, model });
    assert.deepEqual(unverified, { model_identity: "unverified" });
    assert.deepEqual(await preflightProvider(target, env, answer(target.model.id)), { model_identity: "verified" });
    await assert.rejects(() => preflightProvider(target, env, answer("different-fixture-model")), /different model ID/);
    await assert.rejects(() => preflightProvider(target, env, answer(123)), /different model ID/);
    const aliasTarget = { ...target, model: { ...target.model, preflightModelAliases: ["fixture-canonical-id"] } };
    assert.deepEqual(await preflightProvider(aliasTarget, env, answer("fixture-canonical-id")), { model_identity: "verified" });
    await assert.rejects(() => preflightProvider(target, env, async () => Response.json({ content: "OK" })), /unambiguous OK/);
    if (!anthropic) {
      await assert.rejects(() => preflightProvider(target, env, async () => Response.json({
        choices: [valid.choices[0], valid.choices[0]]
      })), /unambiguous OK/);
    }
    await assert.rejects(() => preflightProvider(target, env, async () => new Response("x".repeat(70000))), /size limit/);
  }
});

function tarEntry(name, text, type = 48) {
  const header = Buffer.alloc(512);
  const contents = Buffer.from(text);
  header.write(name, 0, "utf8");
  header.write(contents.length.toString(8).padStart(11, "0"), 124, "ascii");
  header.fill(32, 148, 156);
  header[156] = type;
  const checksum = header.reduce((sum, byte) => sum + byte, 0);
  header.write(checksum.toString(8).padStart(6, "0") + "\0 ", 148, "ascii");
  const padded = Buffer.alloc(Math.ceil(contents.length / 512) * 512);
  contents.copy(padded);
  return Buffer.concat([header, padded]);
}

function tar(...entries) {
  return Buffer.concat([...entries, Buffer.alloc(1024)]);
}

test("redacts short and overlapping markers and validates workspace archive entries", () => {
  const redact = makeRedactor(["xy", "xyz-long", "xy.+", 'test"quoted']);
  assert.equal(redact("xyz-long xy xy.+"), "[redacted] [redacted] [redacted]");
  assert.equal(redact(JSON.stringify({ value: 'test"quoted' })), '{"value":"[redacted]"}');
  assert.deepEqual(readWorkspace(tar(tarEntry("./role.yml", "key: xyz-long\n"),
    tarEntry("./.env.local", "a"), tarEntry("./xyz-long.txt", "a")), redact), [
    { name: "role.yml", contents: "key: [redacted]\n" }
  ]);
  assert.throws(() => readWorkspace(tar(tarEntry("link", "", 50)), redact), /links/);
  assert.throws(() => readWorkspace(tar(tarEntry("../invalid.yml", "x")), redact), /unsafe path/);
});

test("validates archive layout before exclusions and accepts portable Unicode paths", () => {
  const redact = makeRedactor([]);
  const paxRecord = "path=./Документы/роль.yml\n";
  const archive = tar(tarEntry("./", "", 53), tarEntry("./.git/objects/pack", Buffer.alloc(2 * 1024 * 1024, 97)),
    tarEntry("node_modules/link", "", 50), tarEntry("asset.bin", Buffer.alloc(2 * 1024 * 1024)),
    tarEntry("PaxHeaders.0/file", `${Buffer.byteLength(paxRecord) + 3} ${paxRecord}`, 120),
    tarEntry("placeholder", "текст"));
  assert.deepEqual(readWorkspace(archive, redact), [{ name: "Документы/роль.yml", contents: "текст" }]);
  assert.throws(() => readWorkspace(archive.subarray(0, 2048), redact), /Incomplete workspace archive/);
  assert.throws(() => readWorkspace(tar(tarEntry("Dir/x", "x"), tarEntry("dir/y", "y")), redact), /conflicting/);
  assert.throws(() => readWorkspace(tar(tarEntry("Dir", "", 53), tarEntry("dir", "y")), redact), /conflicting/);
  assert.throws(() => readWorkspace(tar(tarEntry("café/x", "x"), tarEntry("café/y", "y")), redact), /conflicting/);
  assert.throws(() => readWorkspace(tar(tarEntry(".git/../leak", "x")), redact), /unsafe path/);
  assert.throws(() => readWorkspace(tar(tarEntry("PaxHeaders.0/file", "99 path=missing\n", 120)), redact), /metadata/);
});

test("requires local Docker endpoints and shares the phase budget with create and export", async () => {
  const result = (stdout = "") => ({ status: "passed", code: 0, stdout: Buffer.from(stdout), stderr: Buffer.alloc(0) });
  assert(isLocalDockerEndpoint("unix:///var/run/docker.sock"));
  assert(isLocalDockerEndpoint("npipe:////./pipe/dockerDesktopLinuxEngine"));
  for (const endpoint of ["tcp://127.0.0.1:2376", "ssh://example.invalid", "npipe:////server/pipe/docker"]) {
    const remote = createDockerClient({ env: { DOCKER_HOST: endpoint }, runner() { assert.fail("Docker must not contact a remote endpoint"); } });
    await assert.rejects(() => remote.verifyLocalEngine(), /requires a local Docker Engine/);
  }
  let time = 0;
  let contextEndpoint = "unix:///var/run/docker.sock";
  const calls = [];
  const client = createDockerClient({
    env: { DOCKER_CONTEXT: "desktop-linux", DOCKER_HOST: "ssh://example.invalid" },
    network: "none", now: () => time,
    runner(_command, args, options) {
      calls.push([args[0], options.timeoutMs]);
      if (args[0] !== "context") {
        assert.equal(options.env.DOCKER_HOST, "unix:///var/run/docker.sock");
        assert.equal(options.env.DOCKER_CONTEXT, undefined);
      }
      switch (args[0]) {
        case "context": return result(contextEndpoint);
        case "create":
          time += 200;
          assert(args.includes("HTTP_PROXY=") && args.includes("http_proxy="));
          assert.equal(JSON.parse(options.env.BENCHMARK_TARGET).provider.models, undefined);
          break;
        case "start": time += 450; break;
        case "cp": time += 360; break;
        case "rm": time += 70; break;
      }
      return result();
    }
  });
  await client.verifyLocalEngine();
  contextEndpoint = "ssh://other-context.invalid";
  await client.verifyLocalEngine();
  const target = parseBenchmarkConfig(JSON.stringify(fixture())).runs[0];
  target.provider.models = [{ id: "irrelevant" + "x".repeat(220000) }];
  const run = await client.runWorker({ image: "mock", phase: "execution", target, taskPath: "/input.md", timeoutMs: 1000 });
  assert.deepEqual(calls, [["context", 30000], ["create", 1000], ["start", 800], ["cp", 350], ["rm", 30000]]);
  assert.deepEqual(run.timings, { create_seconds: 0.2, command_seconds: 0.45, export_seconds: 0.36, cleanup_seconds: 0.07 });
  assert.equal(run.status, "timeout");
  assert.equal(run.workspacePublished, false);
  const slowCreate = createDockerClient({
    env: {}, now: () => time, runner(_command, args) {
      if (args[0] === "create") time += 2000;
      else assert.equal(args[0], "rm");
      return result();
    }
  });
  assert.equal((await slowCreate.runWorker({ image: "mock", phase: "preflight", timeoutMs: 1000 })).status, "timeout");

  const slowExport = createDockerClient({
    env: {}, now: () => time, runner(_command, args) {
      time += 10;
      return result(args[0]);
    }
  });
  const resultAfterSlowWrite = await slowExport.runWorker({
    image: "mock", phase: "execution", taskPath: "/input.md", timeoutMs: 100,
    exportWorkspace(archive, remaining) {
      assert.equal(archive.toString(), "cp");
      assert.equal(remaining(), 70);
      time += 90;
      remaining();
      assert.fail("A timed-out export must not be published");
    }
  });
  assert.equal(resultAfterSlowWrite.status, "timeout");
  assert.equal(resultAfterSlowWrite.workspacePublished, false);
  assert.equal(resultAfterSlowWrite.timings.export_seconds, 0.1);
});

test("uses a clean Docker environment and preserves timeout and output-limit statuses", async () => {
  assert.deepEqual(dockerEnvironment({ Path: "path", ProgramFiles: "plugins", DOCKER_HOST: "docker", SAMPLE_API_KEY: "hidden" }), {
    Path: "path", ProgramFiles: "plugins", DOCKER_HOST: "docker"
  });
  const timeout = await runProcess(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { ...cleanProcess, timeoutMs: 80 });
  assert.equal(timeout.status, "timeout");
  const large = await runProcess(process.execPath, ["-e", "process.stdout.write('0'.repeat(5000))"], cleanProcess);
  assert.equal(large.status, "output_limit");
  const controller = new AbortController();
  const pending = runProcess(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
    ...cleanProcess, signal: controller.signal
  });
  controller.abort();
  assert.equal((await pending).status, "cancelled");
});

test("reports only saved artifacts and escapes Markdown table cells", () => {
  const run = { status: "failed", runs: [{ cli_name: "<b> |", provider_name: "P", model: "M",
    preflight: { status: "passed", exit_code: 0, log_path: "targets/001/preflight.log", model_identity: "unverified" },
    execution: { status: "timeout", log_path: "targets/001/execution.log" }
  }] };
  const report = renderReport(run, (artifact) => artifact.endsWith("/preflight.log"));
  assert.match(report, /истекло время/);
  assert(report.includes("&lt;b&gt; \\|"));
  assert(report.includes("preflight.log"));
  assert(!report.includes("execution.log"));
  assert(report.includes("протокол проверен, модель не подтверждена"));
});

test("rejects oversized, non-UTF-8 and non-file tasks before using Docker", async (t) => {
  const tempBase = path.resolve(moduleRoot, "../.tmp/ai-agents-test");
  fs.mkdirSync(tempBase, { recursive: true });
  const temporary = fs.mkdtempSync(path.join(tempBase, "unit-task-"));
  t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
  const taskPath = path.join(temporary, "task.md");
  const options = {
    configPath: path.join(moduleRoot, "benchmark.json"), resultsPath: temporary,
    env: { ROUTERAI_API_KEY: "synthetic-only" },
    docker: { async verifyLocalEngine() { assert.fail("Invalid task must fail before contacting Docker"); } }
  };
  for (const body of [Buffer.alloc(64 * 1024 + 1, 97), Buffer.from([255]), null]) {
    if (body) fs.writeFileSync(taskPath, body);
    const result = await runBenchmark({ ...options, taskPath: body ? taskPath : temporary });
    const run = JSON.parse(fs.readFileSync(path.join(result.output, "run.json"), "utf8"));
    assert.equal(result.exitCode, 1);
    assert.equal(run.status, "infrastructure");
    assert.match(run.error, body ? /Task must be non-empty UTF-8/ : /readable regular file/);
  }
});

test("checkpoints races safely, masks artifacts, and keeps an unrelated result", async (t) => {
  const tempBase = path.resolve(moduleRoot, "../.tmp/ai-agents-test");
  fs.mkdirSync(tempBase, { recursive: true });
  const temporary = fs.mkdtempSync(path.join(tempBase, "unit-"));
  t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
  const configPath = path.join(temporary, "benchmark.json");
  const taskPath = path.join(temporary, "task.md");
  const resultsPath = path.join(temporary, "results");
  fs.mkdirSync(resultsPath);
  fs.writeFileSync(path.join(resultsPath, "manual.txt"), "keep");
  const rename = fs.renameSync;
  let brieflyLocked = false;
  let crossDevice = false;
  let crossDeviceReport = false;
  let restoreReport = false;
  let blockReport = false;
  t.after(() => { fs.renameSync = rename; });
  fs.renameSync = (from, to) => {
    if (!brieflyLocked && to.endsWith("run.json")) {
      brieflyLocked = true;
      throw Object.assign(new Error("Synthetic sharing lock"), { code: "EPERM" });
    }
    if (!crossDevice && to.endsWith("run.json") && !from.startsWith(resultsPath + path.sep)) {
      crossDevice = true;
      throw Object.assign(new Error("Synthetic cross-device move"), { code: "EXDEV" });
    }
    if (blockReport && to.endsWith("report.md")) {
      throw Object.assign(new Error("Synthetic Markdown publication failure"), { code: "EISDIR" });
    }
    if (restoreReport && to.endsWith("report.md") && !from.startsWith(resultsPath + path.sep)) {
      crossDeviceReport = true;
      throw Object.assign(new Error("Synthetic cross-device report move"), { code: "EXDEV" });
    }
    return rename(from, to);
  };
  const config = fixture();
  config.providers[0].display_name = "Label xyz-long";
  fs.writeFileSync(configPath, JSON.stringify(config));
  fs.writeFileSync(taskPath, "A fixture task");
  const env = {
    FIXTURE0_API_KEY: "xy", FIXTURE0_BASE_URL: "HTTP://MOCK.INVALID:80/one/v1/",
    FIXTURE1_API_KEY: "xyz-long", FIXTURE1_BASE_URL: "http://mock.invalid/two"
  };
  const result = (stdout, extras = {}) => ({ status: "passed", code: 0, stdout: Buffer.from(stdout), stderr: Buffer.alloc(0), ...extras });
  const iidFiles = new Set();
  function fixtureDocker(digit) {
    const iid = "sha256:" + digit.repeat(64);
    return {
      async verifyLocalEngine() {},
      async execute(args) {
        assert.equal(args[0], "build");
        const iidFile = args[args.indexOf("--iidfile") + 1];
        assert(!iidFiles.has(iidFile));
        iidFiles.add(iidFile);
        fs.writeFileSync(iidFile, iid);
        return result("fixture build");
      },
      async runWorker({ image, phase, target, credentials, exportWorkspace }) {
        assert.equal(image, iid);
        if (phase === "runtime") {
          assert.equal(credentials, undefined);
          return result(JSON.stringify({ platform: "linux", architecture: "x64", node: "v22.1.0", npm: "10.1.0",
            debian_packages: ["fixture=1.0"], debian_snapshots: ["20261203T000000Z"] }));
        }
        if (phase === "version") {
          assert.equal(credentials, undefined);
          return result("fixture 1.0");
        }
        assert.deepEqual(Object.keys(credentials), [target.provider.apiKeyEnv, target.provider.baseUrlEnv].filter(Boolean));
        if (phase === "preflight") return result('{"status":"ok","model_identity":"verified"}');
        const content = "xyz-long xy HTTP://MOCK.INVALID:80/one/v1/ http://mock.invalid/one";
        const workspacePublished = await exportWorkspace(tar(tarEntry("task.yml", content)), () => Infinity);
        return result(content, { workspacePublished });
      }
    };
  }
  const options = { configPath, taskPath, resultsPath, env };
  const runs = await Promise.all(["a", "b"].map((digit) => runBenchmark({ ...options, docker: fixtureDocker(digit) })));
  assert(brieflyLocked);
  assert(crossDevice);
  assert.equal(iidFiles.size, 2);
  assert.notEqual(runs[0].output, runs[1].output);
  for (const { output, exitCode } of runs) {
    assert.equal(exitCode, 0);
    const run = JSON.parse(fs.readFileSync(path.join(output, "run.json"), "utf8"));
    assert.equal(run.status, "passed");
    assert.deepEqual(run.runtime.debian_packages, ["fixture=1.0"]);
    assert(!fs.existsSync(path.join(output, ".tmp")));
    assert(run.runs.every((target) => target.preflight.status === "passed" && target.execution.status === "passed"));
    for (const name of ["run.json", "report.md", "benchmark-config.snapshot.json",
      "targets/001/execution.log", "targets/001/workspace/task.yml"]) {
      assert(!/xyz-long|mock\.invalid/i.test(fs.readFileSync(path.join(output, name), "utf8")));
    }
  }
  const rejected = await runBenchmark({ ...options, docker: { ...fixtureDocker("c"), async runWorker({ phase }) {
    assert.notEqual(phase, "execution");
    if (phase === "runtime") return result("", { status: "failed" });
    return result(phase === "version" ? "mock 1.0" : "not OK");
  } } });
  assert.equal(rejected.exitCode, 1);
  assert(!fs.readFileSync(path.join(rejected.output, "report.md"), "utf8").includes("execution.log"));
  assert.equal(fs.readFileSync(path.join(resultsPath, "manual.txt"), "utf8"), "keep");

  blockReport = true;
  const { output, reportAvailable } = await runBenchmark({ ...options, docker: fixtureDocker("d") });
  blockReport = false;
  assert.equal(reportAvailable, false);
  const run = JSON.parse(fs.readFileSync(path.join(output, "run.json"), "utf8"));
  assert.equal(run.status, "passed");
  assert(!fs.existsSync(path.join(output, "report.md")));
  restoreReport = true;
  await writeReport(output, run);
  restoreReport = false;
  assert(crossDeviceReport);
  assert(!fs.existsSync(path.join(output, ".tmp")));
  assert.match(fs.readFileSync(path.join(output, "report.md"), "utf8"), /targets\/001\/execution.log/);

  const alternate = path.join(temporary, "alternate.txt");
  fs.writeFileSync(alternate, "A substitute task");
  config.providers[0].base_url = "https://private-fixture.invalid/v1";
  delete config.providers[0].base_url_env;
  fs.writeFileSync(configPath, JSON.stringify(config));
  let executionStarts = 0;
  const normalDocker = fixtureDocker("e");
  const partialDocker = { ...normalDocker, async runWorker(options) {
    const { phase, target } = options;
    if (phase === "preflight" && target.provider.id === "openai-compatible") {
      return result(`Fixture failed at ${target.provider.baseUrl}`);
    }
    if (phase === "execution") executionStarts++;
    return normalDocker.runWorker(options);
  } };
  const strict = await runBenchmark({ ...options, taskPath: alternate, docker: partialDocker });
  const strictRun = JSON.parse(fs.readFileSync(path.join(strict.output, "run.json"), "utf8"));
  assert.equal(strictRun.status, "failed");
  assert.equal(executionStarts, 0);
  assert(strictRun.runs.filter(({ provider }) => provider === "anthropic-compatible")
    .every(({ execution }) => execution.status === "skipped" && execution.reason === "matrix_preflight_failed"));
  const partial = await runBenchmark({ ...options, taskPath: alternate, allowPartial: true, docker: partialDocker });
  const partialRun = JSON.parse(fs.readFileSync(path.join(partial.output, "run.json"), "utf8"));
  const snapshot = JSON.parse(fs.readFileSync(path.join(partial.output, "benchmark-config.snapshot.json"), "utf8"));
  assert.equal(partial.exitCode, 1);
  assert.equal(partialRun.status, "partial");
  assert.equal(executionStarts, 3);
  assert.equal(snapshot.task_file, "alternate.txt");
  assert.equal(snapshot.task_source, "override");
  assert.equal(snapshot.execution.allow_partial, true);
  assert(!fs.readFileSync(path.join(partial.output, partialRun.runs[0].preflight.log_path), "utf8").includes("private-fixture.invalid"));
  assert(partialRun.runs.filter(({ provider }) => provider === "openai-compatible")
    .every(({ execution }) => execution.status === "skipped" && execution.reason === "preflight_failed"));

  config.runs = config.runs.filter(({ cli, provider }) => (cli === "opencode" && provider === "anthropic-compatible")
    || (cli === "kilo" && provider === "openai-compatible"));
  fs.writeFileSync(configPath, JSON.stringify(config));
  const workingDocker = fixtureDocker("f");
  const probedCli = [];
  const versionDocker = {
    ...workingDocker,
    async runWorker(options) {
      if (options.phase === "version") {
        probedCli.push(options.cli);
        if (options.cli === "kilo") return result("fixture CLI unavailable", { status: "failed", code: 127 });
      }
      return workingDocker.runWorker(options);
    }
  };
  const noKey = await runBenchmark({ ...options, env: { ...env, FIXTURE0_API_KEY: "" }, allowPartial: true, docker: versionDocker });
  const noKeyRun = JSON.parse(fs.readFileSync(path.join(noKey.output, "run.json"), "utf8"));
  assert.deepEqual(probedCli, ["opencode"]);
  assert.equal(noKeyRun.status, "partial");
  const unavailable = await runBenchmark({ ...options, allowPartial: true, docker: versionDocker });
  const unavailableRun = JSON.parse(fs.readFileSync(path.join(unavailable.output, "run.json"), "utf8"));
  assert.equal(unavailableRun.status, "partial");
  assert.equal(unavailableRun.runs.find(({ cli }) => cli === "kilo").execution.reason, "cli_version_failed");
  assert.equal(unavailableRun.tool_version_errors.kilo.exit_code, 127);

  const cleanup = await runBenchmark({ ...options, allowPartial: true, docker: {
    ...fixtureDocker("a"),
    async runWorker({ phase }) {
      if (phase === "runtime") return result("", { status: "failed" });
      if (phase === "version") return result("fixture 1.0");
      assert.equal(phase, "preflight");
      return result("fixture", { cleanupError: "Synthetic Docker cleanup error" });
    }
  } });
  const cleanupRun = JSON.parse(fs.readFileSync(path.join(cleanup.output, "run.json"), "utf8"));
  assert.equal(cleanup.exitCode, 1);
  assert.equal(cleanupRun.status, "infrastructure");
  assert.equal(cleanupRun.runs[0].preflight.status, "infrastructure");
  assert(cleanupRun.runs.slice(1).every(({ preflight }) => preflight === null));
  assert.match(fs.readFileSync(path.join(cleanup.output, cleanupRun.runs[0].preflight.log_path), "utf8"), /Synthetic Docker cleanup error/);
});

test("stages on the results volume and discards a workspace if a write fails midway", async (t) => {
  const tempBase = path.resolve(moduleRoot, "../.tmp/ai-agents-test");
  fs.mkdirSync(tempBase, { recursive: true });
  const temporary = fs.mkdtempSync(path.join(tempBase, "unit-"));
  t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
  const output = fs.mkdtempSync(path.join(temporary, "results-"));
  const stat = fs.statSync;
  fs.statSync = (name, ...options) => name === output ? { dev: stat(temporary).dev + 1 } : stat(name, ...options);
  let staging;
  try {
    staging = createOutputStaging(output, temporary);
  } finally {
    fs.statSync = stat;
  }
  assert.equal(path.dirname(staging), path.join(output, ".tmp"));
  const write = fs.writeFileSync;
  fs.writeFileSync = (name, ...args) => {
    if (path.basename(name) === "second.yml") throw new Error("Synthetic storage failure");
    return write(name, ...args);
  };
  const destination = path.join(output, "workspace");
  try {
    await assert.rejects(() => saveWorkspace(destination, [
      { name: "first.yml", contents: "1" },
      { name: "second.yml", contents: "2" }
    ], staging), /storage failure/);
  } finally {
    fs.writeFileSync = write;
  }
  assert(!fs.existsSync(destination));
  assert.deepEqual(fs.readdirSync(staging), []);
  const rename = fs.renameSync;
  let deadline = 100;
  fs.renameSync = () => {
    deadline = 0;
    throw Object.assign(new Error("Synthetic sharing lock"), { code: "EPERM" });
  };
  try {
    await assert.rejects(() => saveWorkspace(destination, [{ name: "test.yml", contents: "1" }], staging, () => {
      if (deadline === 0) throw new Error("Synthetic export deadline");
      return deadline;
    }), /export deadline/);
  } finally {
    fs.renameSync = rename;
  }
  assert(!fs.existsSync(destination));
  assert.deepEqual(fs.readdirSync(staging), []);
  removeOutputStaging(output, staging);
  assert.deepEqual(fs.readdirSync(output), []);
});
