# ansible-setup

Модуль настраивает имя хоста, учётные записи, управляемые разрешения sudo
и SSH-ключи на Debian 12 и Ubuntu 24.04.

На Linux, macOS или Windows с WSL подготовьте Python 3.12 и OpenSSH и заполните
локальный inventory по [примеру](inventories/example/inventory.yaml).
Из каталога `ansible-setup` установите зависимости и проверьте один хост.

```bash
python3.12 -m venv ../.tmp/ansible-venv
source ../.tmp/ansible-venv/bin/activate
python -m pip install --no-deps -r requirements.txt
python -m pip check
ansible-playbook -i inventories/<name>/inventory.yaml playbook.yml --limit <host> --check --diff
```

[Полная инструкция по SSH, sudo и проверкам](../docs/ansible-setup.md)
