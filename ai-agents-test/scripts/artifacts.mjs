import fs from "node:fs";
import path from "node:path";
import { publish } from "./persistence.mjs";

const block = 512;
const MAX_FILE_BYTES = 1024 * 1024;
const MAX_FILES = 256;
const MAX_PAX_BYTES = 16 * 1024;
const FORBIDDEN = /^(?:\.git|\.crush|\.opencode|\.kilo|\.env(?:\..*)?|node_modules|_secrets)$|\.(?:pem|pfx|p12|key|token)$/i;
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function makeRedactor(values) {
  const literals = values.filter(Boolean).flatMap((value) => [value, value.trim()]).filter(Boolean);
  const secrets = [...new Set(literals.flatMap((value) => [value, JSON.stringify(value).slice(1, -1)]))]
    .sort((a, b) => b.length - a.length);
  const pattern = secrets.length > 0
    ? new RegExp(secrets.map((value) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|"), "g")
    : null;
  return (value) => pattern ? String(value).replace(pattern, "[redacted]") : String(value);
}

function tarText(field) {
  const end = field.indexOf(0);
  return decoder.decode(end < 0 ? field : field.subarray(0, end));
}

function tarNumber(field) {
  const text = tarText(field).trim();
  if (!/^[0-7]+$/.test(text)) throw new Error("Unsupported archive numeric field");
  const number = Number.parseInt(text, 8);
  if (!Number.isSafeInteger(number)) throw new Error("Unsupported archive numeric field");
  return number;
}

function headerName(header) {
  const prefix = tarText(header.subarray(345, 500));
  const name = tarText(header.subarray(0, 100));
  return prefix ? `${prefix}/${name}` : name;
}

function paxPath(body) {
  if (body.length > MAX_PAX_BYTES) throw new Error("Archive metadata exceeds the export limit");
  let name;
  for (let offset = 0; offset < body.length;) {
    const space = body.indexOf(32, offset);
    if (space < 0 || space - offset > 6) throw new Error("Invalid archive metadata");
    const digits = body.subarray(offset, space).toString("ascii");
    const end = offset + Number(digits);
    if (!/^[1-9][0-9]*$/.test(digits) || end <= space + 2 || end > body.length || body[end - 1] !== 10) {
      throw new Error("Invalid archive metadata");
    }
    const record = decoder.decode(body.subarray(space + 1, end - 1));
    const equals = record.indexOf("=");
    if (equals <= 0) throw new Error("Invalid archive metadata");
    const field = record.slice(0, equals);
    if (field === "path" && name === undefined) {
      name = record.slice(equals + 1);
    } else if (!/^(?:linkpath|mtime|atime|ctime|uid|gid|uname|gname|SCHILY\.xattr\.[\w.-]+)$/.test(field)) {
      throw new Error("Unsupported archive metadata");
    }
    offset = end;
  }
  return name;
}

function archivePath(name, directory) {
  const relative = name.replace(/^\.\//, "");
  return directory ? relative.replace(/\/$/, "") : relative;
}

function validatePath(relative) {
  if (relative.length > 180 || !relative.split("/").every((part) => {
    return /^[\p{L}\p{M}\p{N}._ -]{1,100}$/u.test(part)
      && !part.endsWith(".") && !part.endsWith(" ")
      && !/^(?:con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(?:\.|$)/i.test(part);
  })) throw new Error("Archive contains an unsafe path");
}

function rememberPath(name, directory, seen) {
  const parts = name.split("/");
  for (let index = 1; index <= parts.length; index++) {
    const prefix = parts.slice(0, index).join("/");
    const key = prefix.normalize("NFC").toUpperCase();
    const type = directory || index < parts.length ? "directory" : "file";
    const previous = seen.get(key);
    if (previous && (previous.name !== prefix || previous.type !== type || type === "file")) {
      throw new Error("Archive contains conflicting names");
    }
    seen.set(key, { name: prefix, type });
  }
}

export function readWorkspace(archive, redact, remaining = () => Infinity) {
  const files = [];
  const seen = new Map();
  let pax;
  let offset = 0;
  while (offset + block <= archive.length) {
    remaining();
    const header = archive.subarray(offset, offset + block);
    if (header.every((byte) => byte === 0)) {
      const end = archive.subarray(offset);
      if (pax || end.length < 2 * block || end.length % block !== 0 || end.some(Boolean)) break;
      return files;
    }
    const checksum = header.reduce((sum, byte, index) => sum + (index >= 148 && index < 156 ? 32 : byte), 0);
    if (checksum !== tarNumber(header.subarray(148, 156))) throw new Error("Invalid archive checksum");
    const size = tarNumber(header.subarray(124, 136));
    const type = header[156];
    const contents = offset + block;
    offset = contents + Math.ceil(size / block) * block;
    if (offset > archive.length) throw new Error("Incomplete workspace archive record");
    const body = archive.subarray(contents, contents + size);
    if (type === 120) {
      if (pax) throw new Error("Unexpected repeated archive metadata");
      pax = { path: paxPath(body) };
      continue;
    }
    const directory = type === 53;
    const name = archivePath(pax?.path ?? headerName(header), directory);
    pax = undefined;
    if (directory && size !== 0) throw new Error("Archive directory contains unexpected data");
    if (directory && (!name || name === ".")) continue;
    const parts = name.split("/");
    if (parts.some((part) => part === "." || part === ".." || !part || /[\\:\0]/.test(part))) {
      throw new Error("Archive contains an unsafe path");
    }
    if (parts.some((part) => FORBIDDEN.test(part)) || redact(name) !== name) continue;
    if (type !== 0 && type !== 48 && !directory) throw new Error("Archive links and special records are not allowed");
    if (directory) {
      validatePath(name);
      rememberPath(name, directory, seen);
      continue;
    }
    let text;
    try {
      if (body.includes(0)) continue;
      text = decoder.decode(body);
    } catch {
      continue;
    }
    validatePath(name);
    rememberPath(name, directory, seen);
    const redacted = redact(text);
    if (size > MAX_FILE_BYTES || Buffer.byteLength(redacted) > MAX_FILE_BYTES || files.length >= MAX_FILES) {
      throw new Error("Archive exceeds the export limit");
    }
    files.push({ name, contents: redacted });
  }
  throw new Error("Incomplete workspace archive");
}

export async function saveWorkspace(destination, files, staging, remaining = () => Infinity) {
  remaining();
  if (files.length === 0) return false;
  const temporary = fs.mkdtempSync(path.join(staging, "workspace-"));
  try {
    for (const file of files) {
      remaining();
      const output = path.join(temporary, ...file.name.split("/"));
      fs.mkdirSync(path.dirname(output), { recursive: true });
      fs.writeFileSync(output, file.contents, { encoding: "utf8", mode: 0o600, flag: "wx" });
    }
    await publish(temporary, destination, remaining);
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
  return true;
}
