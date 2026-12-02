import http from "node:http";

const marker = "BENCHMARK_FIXTURE_OK";
const fixtureModel = "fixture-org/fixture-model";
const routedModel = fixtureModel + "@provider=fixture&allow_fallbacks=false";
const fixturePrompt = "Create fixture.txt with the supplied fixture contents, then reply with the fixture marker.";
const fixtureContents = "offline tool fixture\n";
const toolCallId = "call_fixture_write";

function streamAnthropic(response, text, tool) {
  const event = (type, fields) => response.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...fields })}\n\n`);
  event("message_start", { message: {
    id: "msg_fixture", type: "message", role: "assistant", content: [], model: fixtureModel,
    stop_reason: null, stop_sequence: null, usage: { input_tokens: 1, output_tokens: 0 }
  } });
  if (tool) {
    event("content_block_start", { index: 0, content_block: { type: "tool_use", id: toolCallId, name: tool.name, input: {} } });
    event("content_block_delta", { index: 0, delta: { type: "input_json_delta", partial_json: JSON.stringify(tool.args) } });
  } else {
    event("content_block_start", { index: 0, content_block: { type: "text", text: "" } });
    event("content_block_delta", { index: 0, delta: { type: "text_delta", text } });
  }
  event("content_block_stop", { index: 0 });
  event("message_delta", { delta: { stop_reason: tool ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 1 } });
  event("message_stop", {});
  response.end();
}

function streamOpenAI(response, text, tool) {
  const event = (choice) => response.write(`data: ${JSON.stringify({
    id: "chatcmpl-fixture", object: "chat.completion.chunk", created: 1, model: fixtureModel,
    choices: [{ index: 0, ...choice }]
  })}\n\n`);
  if (tool) {
    event({
      delta: { role: "assistant", tool_calls: [{ index: 0, id: toolCallId, type: "function",
        function: { name: tool.name, arguments: JSON.stringify(tool.args) } }] }, finish_reason: null
    });
  } else {
    event({ delta: { role: "assistant", content: text }, finish_reason: null });
  }
  event({ delta: {}, finish_reason: tool ? "tool_calls" : "stop" });
  response.end("data: [DONE]\n\n");
}

function fixtureTool(tools) {
  const declarations = tools.map((tool) => ({
    name: tool.name ?? tool.function?.name,
    properties: tool.input_schema?.properties ?? tool.function?.parameters?.properties ?? {}
  }));
  for (const { name, properties } of declarations) {
    if (!["write", "write_file", "Write"].includes(name)) continue;
    const file = ["filePath", "file_path", "path"].find((key) => key in properties);
    if (file && "content" in properties) return { name, args: { [file]: "/work/fixture.txt", content: fixtureContents } };
  }
  for (const { name, properties } of declarations) {
    if (!["bash", "Bash"].includes(name) || !("command" in properties)) continue;
    const args = { command: "printf 'offline tool fixture\\n' > /work/fixture.txt" };
    if ("description" in properties) args.description = "Write the offline fixture file";
    if ("workdir" in properties) args.workdir = "/work";
    if ("timeout" in properties) args.timeout = 10000;
    return { name, args };
  }
  return null;
}

function isToolResult(message) {
  if (message.role === "tool") return message.tool_call_id === toolCallId;
  return Array.isArray(message.content)
    && message.content.some((part) => part.type === "tool_result" && part.tool_use_id === toolCallId && !part.is_error);
}

http.createServer(async (request, response) => {
  if (request.url === "/ready") {
    response.end("ready");
    return;
  }
  const anthropic = request.url === "/v1/messages";
  const mismatchedModel = request.url === "/wrong-model/v1/chat/completions";
  const openai = request.url === "/v1/chat/completions" || mismatchedModel;
  const routeOK = request.method === "POST" && (anthropic || openai);
  const authOK = anthropic
    ? request.headers["x-api-key"] === "q7-fixture-long" && request.headers["anthropic-version"] === "2023-06-01"
    : request.headers.authorization === "Bearer q7";
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  let body;
  try {
    body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {}
  if (!routeOK || !authOK || body?.model !== (anthropic ? fixtureModel : routedModel)) {
    response.writeHead(400).end();
    return;
  }
  if (body.stream === true) {
    const mainRequest = body.messages?.some((message) => message.role === "user" && (
      typeof message.content === "string" ? message.content.trim() === fixturePrompt
        : message.content?.some((part) => part.text?.trim() === fixturePrompt)
    ));
    const limits = [body.max_tokens, body.max_completion_tokens].filter((value) => value !== undefined);
    if (mainRequest && (limits.length !== 1 || limits[0] !== 1024 || !Array.isArray(body.tools) || body.tools.length === 0)) {
      response.writeHead(400, { "Content-Type": "application/json" }).end(JSON.stringify({
        error: { message: `Expected a 1024-token output limit and tools in the task request, got ${limits} tokens and ${body.tools?.length ?? 0} tools` }
      }));
      return;
    }
    const completedTool = body.messages?.some(isToolResult);
    const tool = mainRequest && !completedTool ? fixtureTool(body.tools) : null;
    if (mainRequest && !completedTool && !tool) {
      response.writeHead(400, { "Content-Type": "application/json" }).end(JSON.stringify({
        error: { message: "No supported fixture tool in: " + body.tools.map((entry) => entry.function?.name ?? entry.name).join(", ") }
      }));
      return;
    }
    response.setHeader("Content-Type", "text/event-stream");
    const text = completedTool ? marker : "Fixture metadata";
    if (anthropic) streamAnthropic(response, text, tool);
    else streamOpenAI(response, text, tool);
    return;
  }
  if (body.stream !== false || body.tools !== undefined
      || !["Reply with exactly OK.", "Fixture execution"].includes(body.messages?.[0]?.content)) {
    response.writeHead(400).end();
    return;
  }
  if (body.messages[0].content === "Reply with exactly OK.") {
    const expected = anthropic ? "max_tokens" : "max_completion_tokens";
    const unexpected = anthropic ? "max_completion_tokens" : "max_tokens";
    if (body[expected] !== 512 || body[unexpected] !== undefined) {
      response.writeHead(400).end();
      return;
    }
  }
  response.setHeader("Content-Type", "application/json");
  response.end(JSON.stringify(anthropic
    ? { stop_reason: "end_turn", content: [{ type: "text", text: "OK" }] }
    : { model: mismatchedModel ? "wrong-fixture-model" : fixtureModel,
      choices: [{ finish_reason: "stop", message: { content: "OK" } }] }));
}).listen(8080, "0.0.0.0");
