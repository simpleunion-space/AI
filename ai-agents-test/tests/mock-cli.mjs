#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const cli = path.basename(process.argv[1]);
if (process.argv[2] === "--version") {
  assert(!Object.keys(process.env).some((name) => /(?:_API_KEY|_BASE_URL)$/.test(name)));
  console.log(`fixture-${cli} 1.0`);
  process.exit(0);
}

const cliArgs = process.argv.slice(2);
const selector = cliArgs[cliArgs.indexOf("--model") + 1];
const delimiter = selector.indexOf("/");
const provider = selector.slice(0, delimiter);
const model = selector.slice(delimiter + 1);
const task = cliArgs[cliArgs.indexOf("--") + 1];
if (task === "Fixture timeout\n") {
  spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
  setInterval(() => {}, 1000);
  await new Promise(() => {});
}
assert.equal(task, "-- literal UTF-8 test task: пример\n");
const configRoot = process.env.XDG_CONFIG_HOME;
let staticBase;
let baseName;
let keyName;
if (cli === "crush") {
  const config = fs.readFileSync(path.join(configRoot, "crush", "crushrc"), "utf8");
  assert(config.includes(`model add '${selector}'`));
  assert(config.includes("--context-window 65536 --default-max-tokens 1024"));
  [, baseName, staticBase, keyName] = config.match(/--base-url (?:"\$([A-Z_]+)"|'([^']+)') --api-key "\$([A-Z_]+)"/);
} else {
  const config = JSON.parse(fs.readFileSync(path.join(configRoot, cli, `${cli}.json`), "utf8"));
  assert.equal(config.model, selector);
  const definition = (cli === "kilo" ? config.provider : config.providers)[provider];
  assert.deepEqual(definition.models[model].limit, { context: 65536, output: 1024 });
  const [sdk, settings] = cli === "kilo" ? [definition.npm, definition.options] : [definition.package, definition.settings];
  const protocol = provider === "fixture-anthropic" ? "anthropic" : "openai-compatible";
  assert.equal(sdk, cli === "kilo" ? `@ai-sdk/${protocol}` :
    `@opencode/ai/providers/${provider === "fixture-anthropic" ? "anthropic-compatible" : protocol}`);
  baseName = settings.baseURL.match(/^\{env:([A-Z_]+)\}$/)?.[1];
  if (!baseName) staticBase = settings.baseURL;
  keyName = settings.apiKey.match(/^\{env:([A-Z_]+)\}$/)[1];
}
assert.equal(baseName, "BENCHMARK_PROVIDER_BASE_URL");
assert.equal(keyName, "BENCHMARK_PROVIDER_API_KEY");
assert.deepEqual(Object.keys(process.env).filter((name) => /(?:_API_KEY|_BASE_URL)$/.test(name)).sort(),
  [baseName, keyName].sort());
assert(!fs.existsSync("/work/role.yml"));
assert(!fs.existsSync("/output"));
const base = staticBase ?? process.env[baseName];
const key = process.env[keyName];
const anthropic = provider === "fixture-anthropic";
assert(anthropic || model.endsWith("@provider=fixture&allow_fallbacks=false"));
const route = anthropic ? (cli === "crush" ? "/v1/messages" : "/messages") : "/chat/completions";
const headers = anthropic
  ? { "x-api-key": key, "anthropic-version": "2023-06-01" }
  : { authorization: `Bearer ${key}` };
const response = await fetch(base + route, {
  method: "POST",
  headers: { ...headers, "content-type": "application/json" },
  body: JSON.stringify({ model, messages: [{ role: "user", content: "Fixture execution" }], max_tokens: 8, stream: false })
});
assert.equal(response.status, 200);
fs.writeFileSync("role.yml", `# Fixture artifact for ${cli}\n# Synthetic marker ${key}\n`);
fs.mkdirSync("Документы");
fs.writeFileSync("Документы/роль.yml", "текст\n");
fs.mkdirSync("node_modules");
fs.symlinkSync("../role.yml", "node_modules/link.yml");
fs.mkdirSync(".git");
fs.writeFileSync(".git/large-ignored.txt", Buffer.alloc(1400000, 97));
console.log(`Fixture ${cli} used synthetic marker ${key}`);
