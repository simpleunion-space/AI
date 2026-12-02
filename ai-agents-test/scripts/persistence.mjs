import fs from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";

export function createOutputStaging(output, temporaryBase, forceLocal = false) {
  const sameDevice = !forceLocal && fs.statSync(output).dev === fs.statSync(temporaryBase).dev;
  const base = sameDevice ? temporaryBase : path.join(output, ".tmp");
  fs.mkdirSync(base, { recursive: true, mode: 0o700 });
  try {
    return fs.mkdtempSync(path.join(base, "output-"));
  } catch (error) {
    if (!sameDevice) removeEmptyDirectory(base);
    throw error;
  }
}

function removeEmptyDirectory(directory) {
  try {
    fs.rmdirSync(directory);
  } catch (error) {
    if (!["ENOENT", "ENOTEMPTY", "EEXIST"].includes(error.code)) throw error;
  }
}

export function removeOutputStaging(output, staging) {
  fs.rmSync(staging, { recursive: true, force: true });
  const localBase = path.join(output, ".tmp");
  if (path.dirname(staging) === localBase) removeEmptyDirectory(localBase);
}

export async function initializeOutputStaging(output, temporaryBase, write) {
  for (const forceLocal of [false, true]) {
    const staging = createOutputStaging(output, temporaryBase, forceLocal);
    try {
      await write(staging);
      return staging;
    } catch (error) {
      removeOutputStaging(output, staging);
      if (forceLocal || error.code !== "EXDEV") throw error;
    }
  }
}

export async function publish(source, destination, remaining = () => Infinity) {
  for (let attempt = 0; ; attempt++) {
    remaining();
    try {
      fs.renameSync(source, destination);
      return;
    } catch (error) {
      if (attempt === 7 || !["EPERM", "EACCES", "EBUSY"].includes(error.code)) throw error;
      // Windows file sharing can temporarily lock a destination being read.
        await delay(Math.min(remaining(), 2000, 40 * 2 ** attempt));
    }
  }
}

export async function atomicWrite(destination, data, staging) {
  const temporary = path.join(staging, `publish-${randomUUID()}`);
  try {
    fs.writeFileSync(temporary, data, { encoding: "utf8", mode: 0o600, flag: "wx" });
    await publish(temporary, destination);
  } finally {
    fs.rmSync(temporary, { force: true });
  }
}

export function writeJson(destination, data, staging) {
  return atomicWrite(destination, JSON.stringify(data, null, 2) + "\n", staging);
}
