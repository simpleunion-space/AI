#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { atomicWrite, initializeOutputStaging, removeOutputStaging } from "./persistence.mjs";

const temporaryBase = fileURLToPath(new URL("../../.tmp/ai-agents-test/", import.meta.url));

const STATUS = {
  running: "выполняется", passed: "успешно", failed: "ошибка", timeout: "истекло время",
  infrastructure: "ошибка инфраструктуры", cancelled: "отменён",
  output_limit: "превышен лимит вывода", artifact_error: "ошибка экспорта",
  partial: "частичный результат", skipped: "пропущено"
};

function cell(value) {
  return String(value ?? "—").replace(/[\r\n]/g, " ")
    .replace(/[&<>]/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[character])
    .replace(/[\\|`\[\]_*]/g, "\\$&");
}

function status(result) {
  if (!result) return "пропущено или ожидает запуска";
  if (result.timed_out) return STATUS.timeout;
  if (result.status === "skipped" && result.reason === "preflight_failed") return "пропущено по результату preflight цели";
  if (result.status === "skipped" && result.reason === "matrix_preflight_failed") return "пропущено по результату preflight матрицы";
  if (result.status === "skipped" && result.reason === "cli_version_failed") return "версия CLI недоступна";
  if (result.status === "skipped" && result.reason === "matrix_cli_version_failed") return "версия одного из CLI матрицы недоступна";
  return STATUS[result.status] ?? (result.exit_code === 0 ? STATUS.passed : STATUS.failed);
}

function link(name, artifact, exists) {
  if (!artifact) return "—";
  const relative = artifact.replaceAll("\\", "/");
  if (!/^[\w.-]+(?:\/[\w.-]+)*$/.test(relative)
      || relative.split("/").some((part) => part === "." || part === "..") || !exists(relative)) return "—";
  return `[${name}](${relative})`;
}

export function renderReport(run, exists = () => false) {
  const lines = [
    "# Отчёт Docker-прогона AI-агентов", "",
    `Запуск ${cell(run.id ?? run.started_at)}`, "",
    `Итог **${STATUS[run.status] ?? "неизвестно"}**`, ""
  ];
  if (run.error) lines.push(cell(run.error), "");
  for (const [phase, title] of [["preflight", "Проверка доступности"], ["execution", "Выполнение задания"]]) {
    lines.push(`## ${title}`, "", "| CLI | Провайдер | Модель | Маршрут | Контекст / вывод | Статус | Команда | Всего | Лог | Workspace |",
      "|---|---|---|---|---:|---|---:|---:|---|---|");
    for (const target of run.runs) {
      const result = target[phase] ?? (phase === "preflight" ? run.preflight : run.executions)?.[target.id];
      const duration = typeof result?.duration_seconds === "number" ? `${result.duration_seconds.toFixed(1)} с` : "—";
      const command = typeof result?.timings?.command_seconds === "number"
        ? `${result.timings.command_seconds.toFixed(1)} с` : "—";
      const code = Number.isInteger(result?.exit_code) ? ` (${result.exit_code})` : "";
      const identity = result?.model_identity === "unverified" ? " · протокол проверен, модель не подтверждена" : "";
      const workspace = result?.workspace_path
        ?? (phase === "execution" && target.result_directory ? `${target.result_directory}/workspace` : null);
      const limits = target.cli_token_limits;
      const tokens = limits ? limits.context + " / " + limits.output : "—";
      lines.push(`| ${cell(target.cli_name)} | ${cell(target.provider_name)} | ${cell(target.model)} | ${cell(target.route?.tag)} | ${tokens} | ${status(result)}${code}${identity} | ${command} | ${duration} | ${link("лог", result?.log_path, exists)} | ${link("файлы", workspace, exists)} |`);
    }
    lines.push("");
  }
  lines.push("Технический итог отражает работу программы. Качество решения оценивается по созданным артефактам.", "");
  return lines.join("\n");
}

export async function writeReport(resultsRoot, run) {
  const report = renderReport(run, (artifact) => fs.existsSync(path.join(resultsRoot, artifact)));
  fs.mkdirSync(temporaryBase, { recursive: true, mode: 0o700 });
  const staging = await initializeOutputStaging(resultsRoot, temporaryBase,
    (directory) => atomicWrite(path.join(resultsRoot, "report.md"), report, directory));
  removeOutputStaging(resultsRoot, staging);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [runPath, resultsRoot] = process.argv.slice(2);
  if (!runPath || !resultsRoot) {
    console.error("Usage: generate-report.mjs <run.json> <results-root>");
    process.exit(1);
  }
  const run = JSON.parse(fs.readFileSync(runPath, "utf8"));
  await writeReport(path.resolve(resultsRoot), run);
}
