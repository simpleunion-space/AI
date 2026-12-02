import fs from "node:fs";
import path from "node:path";

export const CLI_IDS = ["opencode", "crush", "kilo"];
export const PROVIDER_TYPES = ["openrouter", "openai-compatible", "anthropic-compatible"];

const COMPATIBLE_API_KEY = "BENCHMARK_PROVIDER_API_KEY";
const COMPATIBLE_BASE_URL = "BENCHMARK_PROVIDER_BASE_URL";

const CLI_ENVIRONMENT = {
  opencode: { OPENCODE_DISABLE_MODELS_FETCH: "1", OPENCODE_DISABLE_AUTOUPDATE: "1", DO_NOT_TRACK: "1" },
  crush: { CRUSH_DISABLE_PROVIDER_AUTO_UPDATE: "1", CRUSH_DISABLE_METRICS: "1" },
  kilo: {
    KILO_DISABLE_MODELS_FETCH: "1", KILO_DISABLE_AUTOUPDATE: "1",
    KILO_DISABLE_LSP_DOWNLOAD: "1", KILO_TELEMETRY_LEVEL: "off"
  }
};

export function cliRuntimeEnvironment(cliId) {
  return CLI_ENVIRONMENT[cliId] ?? {};
}

export function supportsCombination(cliId, providerType) {
  return CLI_IDS.includes(cliId) && PROVIDER_TYPES.includes(providerType);
}

export function requestModelId(model) {
  if (!model.route) return model.id;
  return model.id + "@provider=" + model.route.tag + "&allow_fallbacks=false";
}

export function modelSelector(target) {
  return target.provider.id + "/" + requestModelId(target.model);
}

export function requiredEnvironmentNames(provider) {
  const names = [provider.apiKeyEnv];
  if (provider.baseUrlEnv) names.push(provider.baseUrlEnv);
  return names;
}

export function normalizeBaseUrl(value) {
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new Error("Missing or invalid provider URL");
  }
  if (!["http:", "https:"].includes(url.protocol) || url.username || url.password || /[?#]/.test(url.href)) {
    throw new Error("Provider URL must be an HTTP(S) base URL without credentials, query or fragment");
  }
  return url.href.replace(/\/+$/, "");
}

export function cliBaseUrl(target, baseUrl) {
  const base = normalizeBaseUrl(baseUrl);
  if (target.cli.id === "crush" && target.provider.type === "anthropic-compatible") {
    if (!base.endsWith("/v1")) throw new Error("Crush Anthropic base URL must end in /v1");
    // Crush's Anthropic SDK adds /v1 itself.
    return base.slice(0, -3);
  }
  return base;
}

export function cliProviderEnvironment(target, env) {
  const { provider } = target;
  if (provider.type === "openrouter") return { OPENROUTER_API_KEY: env.OPENROUTER_API_KEY };
  return {
    [COMPATIBLE_API_KEY]: env[provider.apiKeyEnv],
    [COMPATIBLE_BASE_URL]: cliBaseUrl(target, provider.baseUrl ?? env[provider.baseUrlEnv])
  };
}

function quoteShell(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

function compatiblePackage(provider) {
  return provider.type === "openai-compatible"
    ? "@opencode/ai/providers/openai-compatible"
    : "@opencode/ai/providers/anthropic-compatible";
}

export function cliTokenLimits({ model }) {
  if (model.contextWindow === undefined) return null;
  return { context: model.contextWindow, output: model.maxOutputTokens };
}

function openCodeLikeConfig(target) {
  const { provider, model } = target;
  const limit = cliTokenLimits(target);
  const native = provider.type === "openrouter";
  const providerConfig = {
    name: provider.displayName,
    env: [native ? "OPENROUTER_API_KEY" : COMPATIBLE_API_KEY],
    models: { [requestModelId(model)]: limit ? { limit } : {} }
  };

  if (!native) {
    providerConfig.package = compatiblePackage(provider);
    providerConfig.settings = {
      baseURL: `{env:${COMPATIBLE_BASE_URL}}`,
      apiKey: `{env:${COMPATIBLE_API_KEY}}`
    };
  }

  return {
    model: modelSelector(target),
    small_model: modelSelector(target),
    providers: { [provider.id]: providerConfig }
  };
}

function kiloConfig(target) {
  const config = openCodeLikeConfig(target);
  const { provider, model } = target;
  const limit = cliTokenLimits(target);
  const native = provider.type === "openrouter";
  const credentials = native ? {} : {
    npm: provider.type === "openai-compatible" ? "@ai-sdk/openai-compatible" : "@ai-sdk/anthropic",
    options: { baseURL: `{env:${COMPATIBLE_BASE_URL}}`, apiKey: `{env:${COMPATIBLE_API_KEY}}` }
  };
  return {
    model: config.model, small_model: config.small_model,
    autoupdate: false,
    provider: { [provider.id]: { name: provider.displayName, env: [native ? "OPENROUTER_API_KEY" : COMPATIBLE_API_KEY],
      models: { [requestModelId(model)]: { name: model.id, ...(limit ? { limit } : {}) } }, ...credentials } }
  };
}

function writeJson(filePath, value) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, `${JSON.stringify(value, null, 2)}\n`, "utf8");
}

function crushRc(target) {
  const { provider, model } = target;
  const limit = cliTokenLimits(target);
  if (!limit) return "# OpenRouter uses Crush's native provider and OPENROUTER_API_KEY.\n";

  let declaration = `provider add ${quoteShell(provider.id)}`;
  if (provider.type !== "openrouter") {
    const type = provider.type === "openai-compatible" ? "openai-compat" : "anthropic";
    declaration += ` --name ${quoteShell(provider.displayName)} --type ${type} --base-url "$${COMPATIBLE_BASE_URL}" --api-key "$${COMPATIBLE_API_KEY}"`;
  }
  const selector = modelSelector(target);
  return [
    declaration,
    `model add ${quoteShell(selector)} --name ${quoteShell(model.id)} --context-window ${limit.context} --default-max-tokens ${limit.output}`,
    ""
  ].join("\n");
}

export function writeCliConfiguration(target, homePath) {
  if (target.cli.id === "opencode") {
    writeJson(path.join(homePath, ".config", "opencode", "opencode.json"), openCodeLikeConfig(target));
    return;
  }

  if (target.cli.id === "kilo") {
    writeJson(path.join(homePath, ".config", "kilo", "kilo.json"), kiloConfig(target));
    return;
  }

  if (target.cli.id === "crush") {
    const configPath = path.join(homePath, ".config", "crush", "crushrc");
    fs.mkdirSync(path.dirname(configPath), { recursive: true });
    fs.writeFileSync(configPath, crushRc(target), "utf8");
    return;
  }

  throw new Error(`No adapter is registered for CLI '${target.cli.id}'`);
}

export function commandFor(target, prompt) {
  const selector = modelSelector(target);
  switch (target.cli.id) {
    case "opencode":
      return { command: "opencode", args: ["run", "--standalone", "--model", selector, "--auto", "--format", "json", "--", prompt] };
    case "crush":
      return { command: "crush", args: ["run", "--yolo", "--model", selector, "--small-model", selector, "--", prompt] };
    case "kilo":
      return { command: "kilo", args: ["run", "--model", selector, "--auto", "--format", "json", "--", prompt] };
    default:
      throw new Error(`No adapter is registered for CLI '${target.cli.id}'`);
  }
}
