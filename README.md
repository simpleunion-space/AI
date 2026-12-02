# AI automation workspace

Репозиторий содержит самостоятельные модули автоматизации.

| Модуль | Назначение | Инструкции |
| --- | --- | --- |
| `software` | Подбор, проверка и установка Windows-программ по YAML-манифесту. | [Быстрый запуск](software/README.md) · [Подробности](docs/software.md) |
| `ansible-setup` | Настройка имён хостов и системных учётных записей Linux по inventory. | [Быстрый запуск](ansible-setup/README.md) · [Подробности](docs/ansible-setup.md) |
| `ai-agents-test` | Сравнение AI-агентов для программирования в Docker. | [Быстрый запуск](ai-agents-test/README.md) · [Подробности](docs/ai-agents-test.md) |

## Задачи и запросы на слияние

- **GitHub.** Выберите форму «Предложение функции» или «Сообщение об ошибке». GitHub подставляет шаблон запроса на слияние.
- **GitVerse.** Скопируйте Markdown-шаблон задачи или запроса на слияние в описание.
- **GitFlic.** Скопируйте Markdown-шаблон задачи в описание. Чтобы включить автоподстановку для запросов на слияние, откройте **Запросы на слияние → Шаблоны для запросов на слияние** в настройках проекта и вставьте общий шаблон в поле **Шаблон описания**. [Настройки GitFlic](https://docs.gitflic.ru/latest/project/merge_settings/)

- [Предложение функции](docs/issue-templates/Feature.md)
- [Сообщение об ошибке](docs/issue-templates/Bug.md)
- [Запрос на слияние](.github/PULL_REQUEST_TEMPLATE.md)

## Сайт документации

- **GitHub.** В **Settings → Pages** выберите **Deploy from a branch**, ветку `master` и папку `/docs`. [GitHub Pages](https://docs.github.com/en/pages/getting-started-with-github-pages/configuring-a-publishing-source-for-your-github-pages-site#publishing-from-a-branch)
- **GitVerse.** Для публичного репозитория с включённым CI/CD откройте **Настройки → Страницы**. Выберите источник **Ветка**, ветку `master` и папку `/docs`. [GitVerse Pages](https://gitverse.ru/docs/pages/quick-start/)

Задания проверки репозитория запускаются на GitHub. GitVerse использует встроенную сборку Pages.

Для локального просмотра запустите `./tools/pages/preview.ps1` в PowerShell с локальным Docker и откройте `http://127.0.0.1:8000/ai/`. Команды приёмки перечислены в [шаблоне запроса на слияние](.github/PULL_REQUEST_TEMPLATE.md). Проверка `--github-pages` использует версии Jekyll и Kramdown площадки, а чекер ссылок использует отдельно закреплённый Nokogiri.

Подключайте внешние Actions в GitHub и GitVerse CI по официальному тегу старшей версии, например `@v6`. Если такого тега у издателя нет, укажите точный тег выпуска. У внешних Docker-образов указывайте явный тег версии или `:latest`.
