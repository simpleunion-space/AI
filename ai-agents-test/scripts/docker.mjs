import { randomUUID } from "node:crypto";
import { runProcess } from "./process.mjs";

const CONTROL_TIMEOUT = 30000;
const MAX_LOG_BYTES = 1024 * 1024;
const MAX_ARCHIVE_BYTES = 8 * 1024 * 1024;
const PROXY_NAMES = ["HTTP_PROXY", "HTTPS_PROXY", "FTP_PROXY", "ALL_PROXY", "NO_PROXY"];
const HOST_ENV = new Set([
  "PATH", "PATHEXT", "SYSTEMROOT", "WINDIR", "COMSPEC", "HOME", "USERPROFILE", "APPDATA",
  "LOCALAPPDATA", "PROGRAMDATA", "PROGRAMFILES", "XDG_CONFIG_HOME", "TEMP", "TMP", "TMPDIR",
  "DOCKER_CONFIG", "DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY", "DOCKER_DEFAULT_PLATFORM"
]);

export function dockerEnvironment(env) {
  return Object.fromEntries(Object.entries(env).filter(([key]) => HOST_ENV.has(key.toUpperCase())));
}

export function isLocalDockerEndpoint(endpoint) {
  return /^unix:\/\/\/[^\r\n]+$/.test(endpoint) || /^npipe:\/\/\/\/\.\/pipe\/[^\r\n]+$/i.test(endpoint);
}

function emptyResult(status) {
  return { status, code: null, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) };
}

export function createDockerClient({ cwd, env, signal, network, runner = runProcess, now = () => performance.now() }) {
  let hostEnv = dockerEnvironment(env);
  let endpoint;
  const execute = (args, { timeoutMs = CONTROL_TIMEOUT, maxBytes = MAX_LOG_BYTES, scopedEnv = {}, cleanup = false } = {}) => {
    return runner("docker", args, {
      cwd, env: { ...hostEnv, ...scopedEnv }, signal: cleanup ? undefined : signal, timeoutMs, maxBytes
    });
  };

  async function verifyLocalEngine() {
    if (endpoint) return endpoint;
    const getVariable = (name) => hostEnv[name] ?? (process.platform === "win32"
      ? Object.entries(hostEnv).find(([key]) => key.toUpperCase() === name)?.[1] : undefined);
    let selected = getVariable("DOCKER_CONTEXT") ? null : getVariable("DOCKER_HOST");
    if (!selected) {
      const context = await execute(["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"]);
      if (context.status !== "passed") throw new Error("Could not resolve the Docker context");
      selected = context.stdout.toString("utf8").trim();
    }
    if (!isLocalDockerEndpoint(selected)) throw new Error("Benchmark requires a local Docker Engine via a Unix socket or Windows named pipe");
    const connectionVariables = new Set(["DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"]);
    hostEnv = Object.fromEntries(Object.entries(hostEnv).filter(([key]) => !connectionVariables.has(key.toUpperCase())));
    endpoint = selected;
    hostEnv.DOCKER_HOST = endpoint;
    return endpoint;
  }

  async function runWorker({ image, phase, target, cli, credentials, taskPath, timeoutMs, exportWorkspace }) {
    const deadline = now() + timeoutMs;
    const timings = { create_seconds: null, command_seconds: null, export_seconds: null, cleanup_seconds: null };
    async function step(key, args, options = {}) {
      const started = now();
      const remaining = deadline - started;
      if (signal?.aborted || remaining <= 0) return emptyResult(signal?.aborted ? "cancelled" : "timeout");
      const result = await execute(args, { ...options, timeoutMs: Math.max(1, Math.ceil(remaining)) });
      timings[key] = (now() - started) / 1000;
      if (["passed", "failed"].includes(result.status) && now() >= deadline) return { ...result, status: "timeout" };
      return result;
    }
    const name = `ai-bench-${randomUUID()}`;
    const scopedEnv = { BENCHMARK_PHASE: phase, ...credentials };
    if (target) {
      const { id, type, displayName, apiKeyEnv, baseUrl, baseUrlEnv, preflightTokenField } = target.provider;
      scopedEnv.BENCHMARK_TARGET = JSON.stringify({
        cli: { id: target.cli.id },
        provider: { id, type, displayName, apiKeyEnv, baseUrl, baseUrlEnv, preflightTokenField },
        model: target.model
      });
    }
    if (cli) scopedEnv.BENCHMARK_CLI = cli;
    const args = [
      "create", "--name", name, "--label", "dev.simpleunion.ai-benchmark=worker",
      "--pull", "never", "--init", "--memory", "2g", "--cpus", "2", "--pids-limit", "256",
      "--security-opt", "no-new-privileges=true", "--network", ["version", "runtime"].includes(phase) ? "none" : network
    ];
    for (const key of PROXY_NAMES) args.push("--env", key + "=", "--env", key.toLowerCase() + "=");
    for (const key of Object.keys(scopedEnv)) args.push("--env", key);
    if (phase === "execution") args.push("--mount", `type=bind,source=${taskPath},target=/input/task.md,readonly`);
    args.push(image);
    let result = emptyResult("infrastructure");
    let workspacePublished = false;
    let exportError;
    let cleanupError;
    try {
      const created = await step("create_seconds", args, { scopedEnv });
      if (created.status !== "passed") {
        result = { ...created, status: ["cancelled", "timeout"].includes(created.status) ? created.status : "infrastructure" };
      } else {
        result = await step("command_seconds", ["start", "--attach", name]);
        if (phase === "execution" && ["passed", "failed"].includes(result.status)) {
          const started = now();
          const copied = await step("export_seconds", ["cp", `${name}:/work/.`, "-"], { maxBytes: MAX_ARCHIVE_BYTES });
          if (copied.status === "passed" && exportWorkspace) {
            function remaining() {
              const time = deadline - now();
              if (signal?.aborted || time <= 0) throw new Error("Workspace export interrupted");
              return time;
            }
            try {
              workspacePublished = await exportWorkspace(copied.stdout, remaining);
            } catch (error) {
              result = { ...result, status: signal?.aborted ? "cancelled" : now() >= deadline ? "timeout" : "artifact_error" };
              exportError = error.message;
            }
          } else if (copied.status !== "passed") {
            result = { ...result, status: ["timeout", "cancelled"].includes(copied.status) ? copied.status : "artifact_error" };
            if (copied.status === "output_limit") exportError = "Docker archive exceeds the 8 MiB transport limit";
            else if (result.status === "artifact_error") exportError = "Docker could not copy the workspace";
          }
          timings.export_seconds = (now() - started) / 1000;
        }
      }
    } finally {
      const started = now();
      const removed = await execute(["rm", "--force", name], { cleanup: true });
      timings.cleanup_seconds = (now() - started) / 1000;
      if (removed.status !== "passed" && !removed.stderr.toString("utf8").includes("No such container")) {
        cleanupError = `Could not remove benchmark container '${name}'`;
      }
    }
    return { ...result, workspacePublished, timings, cleanupError, exportError };
  }
  return { execute, runWorker, verifyLocalEngine };
}
