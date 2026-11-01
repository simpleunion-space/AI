# ansible-setup

Ansible-модуль задаёт hostname, если он указан, и настраивает системные
учётные записи по inventory.

В [примере inventory](inventories/example/inventory.yaml) настроены четыре
учётные записи.

| Аккаунт | UID:GID     | Shell     | SSH-ключ | sudo                 | Пароль                                             |
|---------|-------------|-----------|----------|----------------------|----------------------------------------------------|
| setup   | 9999:9999   | /bin/bash | да       | без пароля (NOPASSWD)| не задаётся                                        |
| storage | 20000:20000 | /bin/bash | нет      | нет                  | вход по паролю заблокирован                        |
| service | 10000:10000 | /bin/bash | нет      | нет                  | вход по паролю заблокирован                        |
| user    | 30000:30000 | /bin/bash | да       | обычный (с паролем)  | задаётся локально при наличии `password_plaintext` |

Поле `password_plaintext` допускается только в локальном игнорируемом
inventory. Роль преобразует его в SHA-512 hash с постоянной для пары
хост/аккаунт солью и скрывает задачу из вывода Ansible. Не добавляйте
plaintext-пароли в отслеживаемые файлы.

Для `user` добавьте поле рядом с остальными параметрами аккаунта в
локальном inventory:

```yaml
password_plaintext: <локальный пароль>
```

## Структура

```text
ansible-setup/
├── ansible.cfg
├── requirements.yml
├── playbook.yml
├── requirements.txt        # Python-зависимости control node
├── roles/
│   ├── accounts/          # общая для всех inventory роль
│   │   ├── defaults/main.yml
│   │   └── tasks/main.yml
│   └── system/             # необязательная настройка hostname
│       ├── defaults/main.yml
│       └── tasks/main.yml
└── inventories/
    ├── example/
    │   └── inventory.yaml  # пример в Git
    └── <name>/             # локальный каталог площадки
        ├── inventory.yaml
        └── group_vars/
            └── all.yml     # реальные UID/GID/ключи для этой площадки
```

Новая площадка добавляется как ещё один каталог под `inventories/`.

## Зависимости

```bash
ansible-galaxy collection install -r requirements.yml
python -m pip install -r requirements.txt
```

`requirements.txt` устанавливает `passlib`, необходимый control node для
преобразования `password_plaintext` в SHA-512 hash.

## Запуск

```bash
ansible-playbook -i inventories/<name>/inventory.yaml playbook.yml --check --diff   # сухой прогон
ansible-playbook -i inventories/<name>/inventory.yaml playbook.yml                  # реальный
```

## Локальный inventory и первое подключение

Создайте или используйте локальный `inventories/<name>/inventory.yaml`. Добавьте
разные `ansible_user` и `ansible_password` под каждым host, а чувствительные
значения из `accounts_list`, включая `password_plaintext`, храните только там.
Пример `inventories/example/inventory.yaml` хранится в Git. Рабочие inventory
в отдельных каталогах под `inventories/` Git игнорирует.
