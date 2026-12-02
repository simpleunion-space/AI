import { spawn } from "node:child_process";

export async function runProcess(command, args, { cwd, env, timeoutMs, maxBytes, signal }) {
  if (signal?.aborted) return { status: "cancelled", code: null, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) };
  return new Promise((resolve) => {
    const stdout = [];
    const stderr = [];
    let size = 0;
    let status;
    let child;
    try {
      child = spawn(command, args, { cwd, env, windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
    } catch {
      resolve({ status: "infrastructure", code: null, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) });
      return;
    }

    function stop(reason) {
      if (status) return;
      status = reason;
      child.stdout.destroy();
      child.stderr.destroy();
      child.kill("SIGKILL");
    }
    const onAbort = () => stop("cancelled");
    const timer = setTimeout(() => stop("timeout"), timeoutMs);
    signal?.addEventListener("abort", onAbort, { once: true });
    if (signal?.aborted) onAbort();
    for (const [stream, chunks] of [[child.stdout, stdout], [child.stderr, stderr]]) {
      stream.on("data", (chunk) => {
        size += chunk.length;
        if (size > maxBytes) stop("output_limit");
        else chunks.push(chunk);
      });
    }
    child.once("error", (error) => {
      status ??= "infrastructure";
      if (error.code) stderr.push(Buffer.from(`Could not start child process (${error.code})\n`));
    });
    child.once("close", (code) => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      resolve({
        status: status ?? (code === 0 ? "passed" : "failed"),
        code,
        stdout: Buffer.concat(stdout),
        stderr: Buffer.concat(stderr)
      });
    });
  });
}
