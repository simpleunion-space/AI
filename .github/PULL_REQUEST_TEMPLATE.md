## Изменения

<!-- Укажите затронутые модули и опишите результат для пользователя. -->

## Связанная задача

<!-- Укажите номер или ссылку на задачу, если она есть. -->

## Проверки

<!-- Укажите результаты проверок затронутых модулей. -->

- [ ] `powershell -NoProfile -File software/tests/run.ps1` и `pwsh -NoProfile -File software/tests/run.ps1`
- [ ] `powershell -NoProfile -File software/tests/run-https.ps1` и `pwsh -NoProfile -File software/tests/run-https.ps1` с Node.js 22 или новее.
- [ ] При изменениях MSI/MSP запустите `software/tests/run-msi-msp.ps1` в одноразовой Windows VM с WiX 3.14.1 по [инструкции](../docs/software.md).
- [ ] `bash ansible-setup/tests/run.sh`
- [ ] `node --test ai-agents-test/tests/*.test.mjs` и `pwsh -NoProfile -File ai-agents-test/tests/offline-smoke.ps1`
- [ ] При изменениях Compose `docker compose --dry-run -f ai-agents-test/compose.yaml up --no-start benchmark` планирует сборку `ai-agents-test:locked`.
- [ ] При изменениях образа или адаптеров выполнены `docker build --platform linux/amd64 --no-cache -f ai-agents-test/Dockerfile .` и аналогичная сборка для `linux/arm64`. В обоих образах прошли `python -m pip check` и проверка версий CLI. Выполнены `npm --prefix ai-agents-test audit --omit=dev` и `pwsh -NoProfile -File ai-agents-test/tests/offline-smoke.ps1 -RealCli`.
- [ ] При изменениях задания или обработки артефактов выполнена `pwsh -NoProfile -File ai-agents-test/tests/workspace-acceptance.ps1`.
- [ ] `ruby tools/check-dependency-versions.rb`, `bash tools/pages/check.sh`, `bash tools/pages/check.sh --github-pages`, `pwsh -NoProfile -File tools/pages/test-preview.ps1` и `actionlint`
