# ai-agents-test

Стенд сравнивает OpenCode, Crush и Kilo на одном задании в одноразовых Docker-контейнерах. Docker Compose предоставляет отдельную команду сборки рабочего образа.
Для запуска на Windows нужны PowerShell, Node.js 22 или новее и Docker Desktop с Linux-движком. Штатная матрица использует семь моделей RouterAI и ключ `ROUTERAI_API_KEY`.

Из каталога `ai-agents-test` скопируйте шаблон ключей и заполните локальный файл.

```powershell
Copy-Item .\set-api-keys.ps1.example .\set-api-keys.ps1
# Задайте ROUTERAI_API_KEY в set-api-keys.ps1.
.\run.ps1
```

[Полная инструкция](../docs/ai-agents-test.md)
