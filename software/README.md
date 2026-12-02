# software

Подбор и установка программ на Windows x86 и x64 через Windows PowerShell 5.1
или PowerShell 7.

Из каталога `software` создайте локальный манифест и проверьте команды установки.
Снимок [software.yaml](software.yaml) подготовлен для Windows x64.

```powershell
.\resolve.ps1 -OutputPath ..\.tmp\software.local.yaml
.\install.ps1 -InputPath ..\.tmp\software.local.yaml -DryRun
```

Для установки запустите вторую команду от имени администратора, убрав флаг
предварительного просмотра.

[Полная инструкция](../docs/software.md)
