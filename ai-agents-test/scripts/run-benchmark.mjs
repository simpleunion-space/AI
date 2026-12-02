#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";
import { createHash, randomUUID } from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import { loadBenchmarkConfig } from "./benchmark-config.mjs";
import { cliTokenLimits, normalizeBaseUrl, requiredEnvironmentNames } from "./cli-adapters.mjs";
import { makeRedactor, readWorkspace, saveWorkspace } from "./artifacts.mjs";
import { createDockerClient } from "./docker.mjs";
import { renderReport } from "./generate-report.mjs";
import { atomicWrite, initializeOutputStaging, removeOutputStaging, writeJson } from "./persistence.mjs";

const moduleRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.dirname(moduleRoot);
const temporaryBase = path.join(repositoryRoot, ".tmp/ai-agents-test");
const MAX_TASK_BYTES = 64 * 1024;

function publicTarget(target, index, redact) {
  return {
    id: String(index + 1).padStart(3, "0"),
    cli: target.cli.id,
    cli_name: redact(target.cli.displayName),
    provider: redact(target.provider.id),
    provider_name: redact(target.provider.displayName),
    provider_type: target.provider.type,
    model: redact(target.model.id),
    model_target_id: redact(target.model.targetId),
    route: target.model.route ? { ...target.model.route, tag: redact(target.model.route.tag) } : null,
    preflight_model_aliases: target.model.preflightModelAliases.map(redact),
    context_window: target.model.contextWindow,
    max_output_tokens: target.model.maxOutputTokens,
    cli_token_limits: cliTokenLimits(target),
    preflight: null,
    execution: null
  };
}

function providerEnvironment(provider, env) {
  const names = requiredEnvironmentNames(provider);
  if (names.some((name) => !env[name]?.trim())) return null;
  return Object.fromEntries(names.map((name) => [name, env[name]]));
}

function readTask(taskPath) {
  let file;
  const buffer = Buffer.alloc(MAX_TASK_BYTES + 1);
  let length = 0;
  try {
    if (!fs.statSync(taskPath).isFile()) throw new Error("Not a regular file");
    file = fs.openSync(taskPath, fs.constants.O_RDONLY | (fs.constants.O_NONBLOCK ?? 0));
    if (!fs.fstatSync(file).isFile()) throw new Error("Not a regular file");
    while (length < buffer.length) {
      const count = fs.readSync(file, buffer, length, buffer.length - length, null);
      if (count === 0) break;
      length += count;
    }
  } catch {
    throw new Error("Task must be a readable regular file");
  } finally {
    if (file !== undefined) fs.closeSync(file);
  }
  const task = buffer.subarray(0, length);
  try {
    if (length <= MAX_TASK_BYTES && !task.includes(0)
        && new TextDecoder("utf-8", { fatal: true }).decode(task).trim()) return task;
  } catch {
    // A fatal UTF-8 decode failure uses the same diagnostic as other invalid task contents.
  }
  throw new Error("Task must be non-empty UTF-8 of at most 64 KiB without NUL");
}

function logText(result, redact) {
  return redact(Buffer.concat([result.stdout, Buffer.from("\n"), result.stderr]).toString("utf8"));
}

function baseUrlRedactions(value) {
  const base = value.trim().replace(/\/+$/, "");
  try {
    const canonical = normalizeBaseUrl(value);
    return [value, base, base.replace(/\/v1$/, ""), canonical, canonical.replace(/\/v1$/, "")];
  } catch {
    return [value, base, base.replace(/\/v1$/, "")];
  }
}

async function checkpoint(output, run, staging) {
  await writeJson(path.join(output, "run.json"), run, staging);
  try {
    await atomicWrite(path.join(output, "report.md"),
      renderReport(run, (artifact) => fs.existsSync(path.join(output, artifact))), staging);
    return true;
  } catch {
    // Keep run.json authoritative if the Markdown view cannot be refreshed.
    return false;
  }
}

function preflightIdentity(stdout) {
  try {
    const data = JSON.parse(stdout.toString("utf8"));
    if (data?.status === "ok" && ["verified", "unverified"].includes(data.model_identity)) {
      return data.model_identity;
    }
  } catch {
    // The pinned worker communicates success as one JSON object.
  }
  return null;
}

function runtimeEnvironment(stdout, redact) {
  const { platform, architecture, node, npm, ansible_controller, debian_packages, debian_snapshots } = JSON.parse(stdout.toString("utf8"));
  return {
    platform: redact(platform), architecture: redact(architecture), node: redact(node), npm: redact(npm),
    ansible_controller: ansible_controller?.map(redact) ?? null,
    debian_packages: debian_packages.map(redact), debian_snapshots: debian_snapshots.map(redact)
  };
}

export async function runBenchmark({
  configPath, taskPath, resultsPath, image, network = "bridge", env = process.env, signal, allowPartial = false,
  docker = createDockerClient({ cwd: moduleRoot, env, signal, network })
}) {
  fs.mkdirSync(temporaryBase, { recursive: true });
  const runId = `${new Date().toISOString().replaceAll(":", "-")}-${randomUUID()}`;
  const output = path.join(resultsPath, runId);
  fs.mkdirSync(resultsPath, { recursive: true });
  fs.mkdirSync(output, { mode: 0o700 });
  let temporary;
  let staging;
  let reportAvailable = false;
  const run = {
    schema_version: 2, id: runId, started_at: new Date().toISOString(),
    finished_at: null, status: "running", phase: "setup", allow_partial: allowPartial, tool_versions: {}, runs: []
  };
  const environmentRedactions = Object.entries(env).flatMap(([name, value]) => {
    if (/_API_KEY$/i.test(name)) return [value];
    return /_BASE_URL$/i.test(name) ? baseUrlRedactions(value) : [];
  });
  let redact = makeRedactor(environmentRedactions);
  try {
    staging = await initializeOutputStaging(output, temporaryBase, (directory) => checkpoint(output, run, directory));
    temporary = fs.mkdtempSync(path.join(temporaryBase, "run-"));
    const config = loadBenchmarkConfig(configPath);
    const staticUrls = config.providers.flatMap(({ baseUrl }) => baseUrl ? baseUrlRedactions(baseUrl) : []);
    redact = makeRedactor([...environmentRedactions, ...staticUrls]);
    const targets = config.runs;
    run.runs = targets.map((target, index) => publicTarget(target, index, redact));
    const task = readTask(taskPath);
    const taskSnapshot = path.join(temporary, "task.md");
    if (/[,"\r\n]/.test(taskSnapshot)) throw new Error("Task storage path contains unsupported Docker mount characters");
    fs.writeFileSync(taskSnapshot, task, { mode: 0o600, flag: "wx" });
    const timeoutMs = config.execution.commandTimeoutSeconds * 1000;
    await writeJson(path.join(output, "benchmark-config.snapshot.json"), {
      schema_version: 2, task_file: redact(path.basename(taskPath)),
      task_source: path.resolve(taskPath) === path.join(moduleRoot, config.taskFile) ? "default" : "override",
      task_sha256: createHash("sha256").update(task).digest("hex"),
      execution: { max_parallel: 1, command_timeout_seconds: config.execution.commandTimeoutSeconds, allow_partial: allowPartial },
      runs: run.runs.map(({ preflight, execution, ...target }) => target)
    }, staging);

    if (targets.some(({ provider }) => providerEnvironment(provider, env))) {
      await docker.verifyLocalEngine();
      let imageId;
      if (!image) {
        const iidFile = path.join(temporary, "benchmark.iid");
        const build = await docker.execute(["build", "--iidfile", iidFile, "-f", path.join(moduleRoot, "Dockerfile"), repositoryRoot], {
          timeoutMs: 600000
        });
        await atomicWrite(path.join(output, "build.log"), logText(build, redact), staging);
        if (build.status !== "passed") throw new Error("Could not build benchmark image (see build.log)");
        if (fs.existsSync(iidFile)) imageId = fs.readFileSync(iidFile, "utf8").trim();
      } else {
        const inspected = await docker.execute(["image", "inspect", "--format", "{{.Id}}", "--", image]);
        if (inspected.status === "passed") imageId = inspected.stdout.toString("utf8").trim();
      }
      if (!/^sha256:[a-f0-9]{64}$/.test(imageId ?? "")) {
        throw new Error("Benchmark image is unavailable");
      }
      run.image_id = imageId;
      const runtime = await docker.runWorker({ image: imageId, phase: "runtime", timeoutMs: 30000 });
      if (runtime.cleanupError) throw new Error(`Could not remove runtime container: ${runtime.cleanupError}`);
      // Older user-supplied images may only implement the CLI version phase.
      if (runtime.status === "passed") run.runtime = runtimeEnvironment(runtime.stdout, redact);
    }

    async function runPhase(phase, indexes) {
      run.phase = phase;
      await checkpoint(output, run, staging);
      for (const index of indexes) {
        if (signal?.aborted) return;
        const target = targets[index];
        const info = run.runs[index];
        const relative = `targets/${info.id}`;
        const destination = path.join(output, relative);
        fs.mkdirSync(destination, { recursive: true });
        const startedAt = performance.now();
        const credentials = providerEnvironment(target.provider, env);
        let result;
        if (credentials) {
          result = await docker.runWorker({
            image: run.image_id, phase, target, credentials, taskPath: taskSnapshot, timeoutMs,
            exportWorkspace(archive, remaining) {
              const files = readWorkspace(archive, redact, remaining);
              return saveWorkspace(path.join(destination, "workspace"), files, staging, remaining);
            }
          });
        } else {
          const names = requiredEnvironmentNames(target.provider).filter((name) => !env[name]?.trim());
          result = { status: "failed", code: 78, stdout: Buffer.alloc(0), stderr: Buffer.from(`Missing environment: ${names.join(", ")}`) };
        }
        let status = result.status;
        const workspacePath = result.workspacePublished ? `${relative}/workspace` : null;
        let modelIdentity = null;
        let notes = logText(result, redact);
        if (phase === "preflight" && status === "passed") {
          modelIdentity = preflightIdentity(result.stdout);
          if (!modelIdentity) {
            status = "failed";
            notes += "\nPreflight worker did not report OK.\n";
          }
        }
        if (result.exportError) notes += `\nWorkspace export rejected: ${redact(result.exportError)}\n`;
        if (result.cleanupError) {
          status = "infrastructure";
          notes += `\nCould not remove worker container: ${redact(result.cleanupError)}\n`;
        }
        const log = `${phase}.log`;
        await atomicWrite(path.join(destination, log), notes, staging);
        const resultInfo = {
          status, exit_code: result.code, duration_seconds: (performance.now() - startedAt) / 1000,
          timings: result.timings ?? null,
          log_path: `${relative}/${log}`, workspace_path: workspacePath
        };
        if (phase === "preflight") resultInfo.model_identity = modelIdentity;
        await writeJson(path.join(destination, `${phase}.meta.json`), resultInfo, staging);
        info[phase] = resultInfo;
        await checkpoint(output, run, staging);
        if (result.cleanupError) throw new Error("Could not remove worker container. See the target log.");
      }
    }

    const indexes = Array.from(targets.keys());
    await runPhase("preflight", indexes);
    if (signal?.aborted) {
      run.status = "cancelled";
    } else {
      const ready = new Set(indexes.filter((index) => run.runs[index].preflight?.status === "passed"));
      const preflightAccepted = ready.size === targets.length;
      const unavailable = new Set();
      if (preflightAccepted || allowPartial) {
        run.phase = "versions";
        await checkpoint(output, run, staging);
        for (const cli of new Set([...ready].map((index) => targets[index].cli.id))) {
          if (signal?.aborted) break;
          const version = await docker.runWorker({ image: run.image_id, phase: "version", cli, timeoutMs: 30000 });
          if (version.cleanupError) throw new Error("Could not remove " + cli + " version container: " + version.cleanupError);
          const description = logText(version, redact).trim();
          if (version.status === "passed" && description) {
            run.tool_versions[cli] = description;
          } else {
            unavailable.add(cli);
            run.tool_version_errors ??= {};
            run.tool_version_errors[cli] = { status: version.status, exit_code: version.code, detail: description };
          }
        }
      }
      const allReady = preflightAccepted && unavailable.size === 0;
      const eligible = allReady || allowPartial
        ? new Set([...ready].filter((index) => !unavailable.has(targets[index].cli.id)))
        : new Set();
      for (const index of indexes) {
        if (!eligible.has(index)) {
          const reason = !ready.has(index) ? "preflight_failed"
            : unavailable.has(targets[index].cli.id) ? "cli_version_failed"
            : !preflightAccepted ? "matrix_preflight_failed" : "matrix_cli_version_failed";
          run.runs[index].execution = { status: "skipped", reason };
        }
      }
      if (eligible.size > 0) await runPhase("execution", eligible);
      const successful = eligible.size > 0 && [...eligible].every((index) => run.runs[index].execution?.status === "passed");
      run.status = signal?.aborted ? "cancelled" : successful ? (allReady ? "passed" : "partial") : "failed";
    }
  } catch (error) {
    if (!staging) throw error;
    run.status = signal?.aborted ? "cancelled" : "infrastructure";
    run.error = redact(error.message);
  } finally {
    run.finished_at = new Date().toISOString();
    try {
      if (staging) reportAvailable = await checkpoint(output, run, staging);
    } finally {
      if (temporary) fs.rmSync(temporary, { recursive: true, force: true });
      if (staging) removeOutputStaging(output, staging);
    }
  }
  return { exitCode: run.status === "passed" ? 0 : 1, output, reportAvailable };
}

async function main() {
  const { values } = parseArgs({
    options: {
      config: { type: "string" }, task: { type: "string" }, results: { type: "string" },
      image: { type: "string" }, network: { type: "string" },
      "allow-partial": { type: "boolean" }, help: { type: "boolean", short: "h" }
    }
  });
  if (values.help) {
    console.log("node scripts/run-benchmark.mjs [--config FILE] [--task FILE] [--results DIR] [--allow-partial] [--image IMAGE] [--network NETWORK]");
    return;
  }
  const abort = new AbortController();
  for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => abort.abort());
  const result = await runBenchmark({
    configPath: path.resolve(values.config ?? path.join(moduleRoot, "benchmark.json")),
    taskPath: path.resolve(values.task ?? path.join(moduleRoot, "task.md")),
    resultsPath: path.resolve(values.results ?? path.join(moduleRoot, "results")),
    image: values.image, network: values.network, signal: abort.signal, allowPartial: values["allow-partial"]
  });
  if (result.reportAvailable) console.log(`Benchmark report: ${path.join(result.output, "report.md")}`);
  else console.log(`Benchmark data (report.md could not be refreshed): ${path.join(result.output, "run.json")}`);
  process.exitCode = result.exitCode;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(() => {
    console.error("Could not initialize benchmark. Check command arguments and access to output folders.");
    process.exitCode = 1;
  });
}
