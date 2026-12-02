#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { CLI_IDS, PROVIDER_TYPES, normalizeBaseUrl, supportsCombination } from "./cli-adapters.mjs";

const SAFE_ID = /^[a-z0-9][a-z0-9-]{0,47}$/;
const SAFE_MODEL = /^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,199}$/;
const ROUTERAI_TAG = /^[a-z0-9]+(?:[./-][a-z0-9]+)*$/;
const WINDOWS_DEVICE = /^(?:aux|con|nul|prn|com[0-9]|lpt[0-9])$/;
const MAX_TIMEOUT_SECONDS = 3600;

function fail(message) {
  throw new Error(`Invalid benchmark.json: ${message}`);
}

function requireString(value, name) {
  if (typeof value !== "string" || value.trim() === "" || value.length > 200 || /[\u0000-\u001f\u007f]/.test(value)) {
    fail(`${name} must be a non-empty printable string of at most 200 characters`);
  }
  return value;
}

function requireEnv(value, name, suffix) {
  const env = requireString(value, name);
  if (!/^[A-Z][A-Z0-9_]{0,63}$/.test(env) || !env.endsWith(suffix)) fail(`${name} must match *${suffix}`);
  return env;
}

function fields(value, name, allowed) {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail(`${name} must be an object`);
  if (Object.keys(value).some((key) => !allowed.includes(key))) fail(`${name} contains unsupported fields`);
}

function requireSlug(value, name) {
  const slug = requireString(value, name);
  if (!SAFE_ID.test(slug) || WINDOWS_DEVICE.test(slug)) {
    fail(`${name} must be a portable lowercase identifier of at most 48 characters`);
  }
  return slug;
}

function routerAiRoute(value, provider, name) {
  fields(value, name, ["tag", "context_window", "max_prompt_tokens", "max_completion_tokens"]);
  if (provider.id !== "routerai" || provider.type !== "openai-compatible") fail(name + " is specific to RouterAI");
  const tag = requireString(value.tag, name + ".tag");
  if (!ROUTERAI_TAG.test(tag)) fail(name + ".tag must be a RouterAI endpoint tag");
  const contextWindow = value.context_window;
  if (!Number.isInteger(contextWindow) || contextWindow < 1 || contextWindow > 10000000) {
    fail(name + ".context_window must be a positive number of tokens");
  }
  for (const key of ["max_prompt_tokens", "max_completion_tokens"]) {
    const limit = value[key];
    if (limit != null && (!Number.isInteger(limit) || limit < 1 || limit > contextWindow)) {
      fail(name + "." + key + " must be a positive token limit within the route context or null");
    }
  }
  return {
    tag, context_window: contextWindow, max_prompt_tokens: value.max_prompt_tokens ?? null,
    max_completion_tokens: value.max_completion_tokens ?? null
  };
}

export function loadBenchmarkConfig(configPath) {
  let contents;
  try {
    contents = fs.readFileSync(configPath, "utf8");
  } catch {
    fail("cannot read the configuration file");
  }
  return parseBenchmarkConfig(contents);
}

export function parseBenchmarkConfig(contents) {
  let config;
  try {
    config = JSON.parse(contents.replace(/^\ufeff/, ""));
  } catch {
    fail("malformed JSON");
  }
  fields(config, "root", ["schema_version", "task_file", "execution", "clis", "providers", "runs"]);
  if (config.schema_version !== 1) fail("schema_version must be 1");
  const taskFile = requireString(config.task_file, "task_file");
  if (taskFile !== "task.md" || path.isAbsolute(taskFile) || taskFile.split(/[\\/]+/).includes("..")) {
    fail("task_file must be the module task.md file");
  }
  fields(config.execution, "execution", ["max_parallel", "command_timeout_seconds"]);
  if (config.execution.max_parallel !== 1) fail("execution.max_parallel must be 1 because runs are sequential");
  if (!Number.isInteger(config.execution.command_timeout_seconds) || config.execution.command_timeout_seconds < 1
      || config.execution.command_timeout_seconds > MAX_TIMEOUT_SECONDS) {
    fail(`execution.command_timeout_seconds must be an integer from 1 to ${MAX_TIMEOUT_SECONDS}`);
  }
  if (!Array.isArray(config.clis) || config.clis.length === 0) fail("clis must be a non-empty array");
  if (!Array.isArray(config.providers) || config.providers.length === 0) fail("providers must be a non-empty array");

  const cliIds = new Set();
  const clis = config.clis.map((cli, cliIndex) => {
    const prefix = `clis[${cliIndex}]`;
    fields(cli, prefix, ["id", "display_name", "enabled"]);
    const id = requireString(cli.id, `${prefix}.id`);
    if (!CLI_IDS.includes(id)) fail(`${prefix}.id '${id}' is not registered`);
    if (cliIds.has(id)) fail(`duplicate CLI id '${id}'`);
    cliIds.add(id);
    if (typeof cli.enabled !== "boolean") fail(`${prefix}.enabled must be boolean`);
    return { id, displayName: requireString(cli.display_name, `${prefix}.display_name`), enabled: cli.enabled };
  });

  const providerIds = new Set();
  const targetIds = new Set();
  const providers = config.providers.map((provider, providerIndex) => {
    const prefix = `providers[${providerIndex}]`;
    fields(provider, prefix, ["id", "display_name", "enabled", "type", "api_key_env",
      "base_url", "base_url_env", "preflight_token_field", "models"]);
    const id = requireSlug(provider.id, `${prefix}.id`);
    if (providerIds.has(id)) fail(`duplicate provider id '${id}'`);
    providerIds.add(id);

    const type = requireString(provider.type, `${prefix}.type`);
    if (!PROVIDER_TYPES.includes(type)) fail(`${prefix}.type '${type}' is not registered`);
    const displayName = requireString(provider.display_name, `${prefix}.display_name`);
    if (typeof provider.enabled !== "boolean") fail(`${prefix}.enabled must be boolean`);
    if (!Array.isArray(provider.models)) fail(`${prefix}.models must be an array`);
    if (provider.enabled && provider.models.length === 0) fail(`${prefix}.models must not be empty for an enabled provider`);

    const normalized = { id, type, displayName, enabled: provider.enabled, models: [] };
    normalized.apiKeyEnv = requireEnv(provider.api_key_env, `${prefix}.api_key_env`, "_API_KEY");
    const hasStaticUrl = "base_url" in provider;
    const hasEnvUrl = "base_url_env" in provider;
    if (type === "openrouter") {
      if (id !== "openrouter" || normalized.apiKeyEnv !== "OPENROUTER_API_KEY" || hasStaticUrl || hasEnvUrl) {
        fail(`${prefix} must use the native OpenRouter id and key, without a configurable base URL`);
      }
    } else {
      if (id === "openrouter") fail(`${prefix}.id is reserved for native OpenRouter`);
      if (hasStaticUrl === hasEnvUrl) fail(`${prefix} must specify exactly one of base_url and base_url_env`);
      if (hasStaticUrl) {
        const baseUrl = requireString(provider.base_url, `${prefix}.base_url`);
        try {
          normalized.baseUrl = normalizeBaseUrl(baseUrl);
        } catch (error) {
          fail(`${prefix}.base_url: ${error.message}`);
        }
      } else {
        normalized.baseUrlEnv = requireEnv(provider.base_url_env, `${prefix}.base_url_env`, "_BASE_URL");
      }
    }
    const tokenField = provider.preflight_token_field === undefined ? "max_tokens" : provider.preflight_token_field;
    if (!["max_tokens", "max_completion_tokens"].includes(tokenField)
        || (type === "anthropic-compatible" && tokenField !== "max_tokens")) {
      fail(`${prefix}.preflight_token_field must be max_tokens or max_completion_tokens (Anthropic requires max_tokens)`);
    }
    normalized.preflightTokenField = tokenField;

    const modelIds = new Set();
    provider.models.forEach((model, modelIndex) => {
      const modelPrefix = `${prefix}.models[${modelIndex}]`;
      fields(model, modelPrefix, ["id", "target_id", "context_window", "max_output_tokens", "preflight_model_aliases", "route"]);
      const modelId = requireString(model.id, `${modelPrefix}.id`);
      if (!SAFE_MODEL.test(modelId)) fail(`${modelPrefix}.id has unsupported characters`);
      const targetId = requireSlug(model.target_id, `${modelPrefix}.target_id`);
      let contextWindow = model.context_window;
      let maxOutputTokens = model.max_output_tokens;
      const preflightModelAliases = model.preflight_model_aliases === undefined ? [] : model.preflight_model_aliases;
      if (!Array.isArray(preflightModelAliases) || preflightModelAliases.length > 10
          || preflightModelAliases.some((alias) => typeof alias !== "string" || !SAFE_MODEL.test(alias))
          || new Set([modelId, ...preflightModelAliases]).size !== preflightModelAliases.length + 1) {
        fail(`${modelPrefix}.preflight_model_aliases must contain up to 10 distinct alternative model IDs`);
      }
      if (contextWindow !== undefined || maxOutputTokens !== undefined) {
        if (!Number.isInteger(contextWindow) || contextWindow < 1 || contextWindow > 10000000
            || !Number.isInteger(maxOutputTokens) || maxOutputTokens < 1 || maxOutputTokens > contextWindow) {
          fail(`${modelPrefix} must define valid context_window and max_output_tokens together`);
        }
      }
      const route = model.route === undefined ? undefined : routerAiRoute(model.route, normalized, modelPrefix + ".route");
      if (route) {
        if (contextWindow === undefined) fail(modelPrefix + " requires explicit token limits when setting a route");
        maxOutputTokens = Math.min(maxOutputTokens, route.max_completion_tokens ?? route.context_window);
        contextWindow = Math.min(contextWindow, route.context_window,
          (route.max_prompt_tokens ?? route.context_window) + maxOutputTokens);
        if (maxOutputTokens >= contextWindow) fail(modelPrefix + " must leave room for input tokens");
      }
      if (modelIds.has(modelId)) fail(`duplicate model '${modelId}' for provider '${id}'`);
      if (targetIds.has(`${id}/${targetId}`)) fail(`duplicate target_id '${targetId}' for provider '${id}'`);
      modelIds.add(modelId);
      targetIds.add(`${id}/${targetId}`);
      normalized.models.push({ id: modelId, targetId, contextWindow, maxOutputTokens, preflightModelAliases, route });
    });
    return normalized;
  });

  if (!Array.isArray(config.runs) || config.runs.length === 0) fail("runs must be a non-empty array");
  const cliById = new Map(clis.map((cli) => [cli.id, cli]));
  const providerById = new Map(providers.map((provider) => [provider.id, provider]));
  const runIds = new Set();
  const runs = config.runs.map((run, runIndex) => {
    const prefix = `runs[${runIndex}]`;
    fields(run, prefix, ["cli", "provider", "model"]);
    const cliId = requireString(run.cli, `${prefix}.cli`);
    const providerId = requireString(run.provider, `${prefix}.provider`);
    const modelId = requireString(run.model, `${prefix}.model`);
    const cli = cliById.get(cliId);
    const provider = providerById.get(providerId);
    if (!cli) fail(`${prefix}.cli '${cliId}' is not declared`);
    if (!provider) fail(`${prefix}.provider '${providerId}' is not declared`);
    if (!cli.enabled) fail(`${prefix}.cli '${cliId}' is disabled`);
    if (!provider.enabled) fail(`${prefix}.provider '${providerId}' is disabled`);
    if (!supportsCombination(cliId, provider.type)) fail(`${prefix} has no registered adapter for ${cliId}/${provider.type}`);
    const model = provider.models.find((entry) => entry.id === modelId);
    if (!model) fail(`${prefix}.model '${modelId}' is not declared for provider '${providerId}'`);
    if (cliId === "crush" && provider.type !== "openrouter" && model.contextWindow === undefined) {
      fail(`${prefix} requires context_window and max_output_tokens for a custom Crush model`);
    }
    const id = `${cliId}/${providerId}/${model.targetId}`;
    if (runIds.has(id)) fail(`duplicate run '${id}'`);
    runIds.add(id);
    return { id, cli, provider, model };
  });

  return {
    taskFile,
    execution: { commandTimeoutSeconds: config.execution.command_timeout_seconds },
    clis,
    providers,
    runs
  };
}

export function getRuns(config) {
  return config.runs;
}

function main() {
  const [command, configPath] = process.argv.slice(2);
  if (!command || !configPath) {
    throw new Error("Usage: benchmark-config.mjs <validate|runs> <benchmark.json>");
  }
  const config = loadBenchmarkConfig(configPath);
  if (command === "validate") {
    console.log(`Validated ${config.clis.length} CLI entries, ${config.providers.length} provider entries and ${getRuns(config).length} runs.`);
  } else if (command === "runs") {
    process.stdout.write(`${JSON.stringify(getRuns(config), null, 2)}\n`);
  } else {
    throw new Error(`Unknown command '${command}'`);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    main();
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
