import { cliBaseUrl, normalizeBaseUrl, requestModelId } from "./cli-adapters.mjs";

const OPENROUTER_BASE_URL = "https://openrouter.ai/api/v1";
const PROMPT = "Reply with exactly OK.";
const MAX_RESPONSE_BYTES = 64 * 1024;

export function providerRequest(target, env) {
  const { provider, model } = target;
  const apiKey = env[provider.apiKeyEnv];
  if (!apiKey?.trim() || /[\r\n]/.test(apiKey)) throw new Error("Missing or invalid provider key");
  const base = provider.type === "openrouter" ? OPENROUTER_BASE_URL : provider.baseUrl ?? env[provider.baseUrlEnv];
  const url = new URL(normalizeBaseUrl(base));
  cliBaseUrl(target, base);
  const anthropic = provider.type === "anthropic-compatible";
  url.pathname = `${url.pathname.replace(/\/+$/, "")}/${anthropic ? "messages" : "chat/completions"}`;
  const headers = anthropic
    ? { "x-api-key": apiKey, "anthropic-version": "2023-06-01" }
    : { "authorization": `Bearer ${apiKey}` };
  headers["content-type"] = "application/json";
  return {
    url,
    anthropic,
    options: {
      method: "POST",
      headers,
      redirect: "error",
      body: JSON.stringify({
        model: requestModelId(model), messages: [{ role: "user", content: PROMPT }],
        [provider.preflightTokenField ?? "max_tokens"]: Math.min(512, model.maxOutputTokens ?? 512), stream: false
      })
    }
  };
}

export function isPreflightOK(data, anthropic) {
  if (anthropic) {
    return data?.stop_reason === "end_turn" && Array.isArray(data.content)
      && data.content.every((part) => part?.type === "text" && typeof part.text === "string")
      && data.content.map((part) => part.text).join("").trim() === "OK";
  }
  if (!Array.isArray(data?.choices) || data.choices.length !== 1) return false;
  const [choice] = data.choices;
  const calls = choice?.message?.tool_calls;
  return choice?.finish_reason === "stop" && typeof choice.message?.content === "string"
    && (calls == null || (Array.isArray(calls) && calls.length === 0)) && choice.message.function_call == null
    && choice.message.content.trim() === "OK";
}

export async function preflightProvider(target, env, fetchRequest = fetch) {
  const { url, anthropic, options } = providerRequest(target, env);
  let response;
  try {
    response = await fetchRequest(url, options);
  } catch {
    throw new Error("Provider request failed");
  }
  if (!response.ok || !response.body) {
    await response.body?.cancel();
    throw new Error(`Provider returned HTTP ${response.status}`);
  }
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > MAX_RESPONSE_BYTES) throw new Error("Provider response exceeded the size limit");
    chunks.push(chunk);
  }
  let data;
  try {
    data = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
  } catch {
    throw new Error("Provider response was not JSON");
  }
  if (!isPreflightOK(data, anthropic)) throw new Error("Provider did not return an unambiguous OK");
  if (data.model == null || data.model === "") return { model_identity: "unverified" };
  if (typeof data.model !== "string"
      || (data.model !== target.model.id && data.model !== requestModelId(target.model)
        && !target.model.preflightModelAliases?.includes(data.model))) {
    throw new Error("Provider returned a different model ID");
  }
  return { model_identity: "verified" };
}
