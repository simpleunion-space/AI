import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import { cliProviderEnvironment, cliRuntimeEnvironment, writeCliConfiguration } from "/app/scripts/cli-adapters.mjs";
import { runProcess } from "/app/scripts/process.mjs";

const model = { id: "fixture-org/fixture-model", contextWindow: 65536, maxOutputTokens: 1024 };
const root = fs.mkdtempSync("/tmp/benchmark-cli-catalogs-");
const attempts = [];
const trapServer = http.createServer((request, response) => {
  attempts.push(request.url);
  response.writeHead(404).end();
});
const catalogSocket = net.createServer((socket) => {
  attempts.push("api.apertis.ai:443");
  socket.destroy();
});
try {
  await new Promise((resolve) => trapServer.listen(0, "127.0.0.1", resolve));
  await new Promise((resolve) => catalogSocket.listen(443, "127.0.0.1", resolve));
  await new Promise((resolve, reject) => {
    const connection = net.connect(443, "api.apertis.ai");
    connection.on("close", resolve);
    connection.on("error", reject);
  });
  assert.deepEqual(attempts.splice(0), ["api.apertis.ai:443"], "Apertis catalog must resolve to the local trap");
  const baseUrl = "http://127.0.0.1:" + trapServer.address().port;
  for (const [cli, args] of [
    ["crush", ["models", model.id]],
    ["opencode", ["models", "--standalone"]],
    ["kilo", ["models", "catalog-fixture"]]
  ]) {
    const home = path.join(root, cli);
    const provider = cli === "crush" ? { id: "openrouter", type: "openrouter" } : {
      id: "catalog-fixture", type: "openai-compatible", displayName: "Catalog fixture",
      apiKeyEnv: "APERTIS_API_KEY", baseUrlEnv: "APERTIS_BASE_URL"
    };
    const target = { cli: { id: cli }, provider, model };
    const credentials = cliProviderEnvironment(target, {
      OPENROUTER_API_KEY: "synthetic-only", APERTIS_API_KEY: "synthetic-only", APERTIS_BASE_URL: baseUrl
    });
    const env = {
      PATH: process.env.PATH, HOME: home,
      ...credentials,
      ...cliRuntimeEnvironment(cli),
      CATWALK_URL: baseUrl, OPENCODE_MODELS_URL: baseUrl, KILO_MODELS_URL: baseUrl
    };
    assert(!Object.keys(credentials).some((name) => name.startsWith("APERTIS_")));
    writeCliConfiguration(target, home);
    if (cli === "crush") {
      const configPath = path.join(home, ".config", "crush", "crushrc");
      assert.match(fs.readFileSync(configPath, "utf8"), /--context-window 65536 --default-max-tokens 1024/);
    }
    const result = await runProcess(cli, args, { cwd: home, env, timeoutMs: 15000, maxBytes: 1024 * 1024 });
    assert.equal(result.status, "passed", result.stderr.toString("utf8"));
    assert(result.stdout.toString("utf8").includes(provider.id + "/" + model.id));
    assert.deepEqual(attempts, [], cli + " contacted a runtime catalog");
  }
  console.log("All pinned CLI loaded their configured models without requesting a catalog.");
} finally {
  await new Promise((resolve) => trapServer.close(resolve));
  await new Promise((resolve) => catalogSocket.close(resolve));
  fs.rmSync(root, { recursive: true, force: true });
}
