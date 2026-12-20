# cvn-mcp

Минимальный MCP-сервер для агентного цикла Convulsions. Работает через JSON-RPC 2.0
поверх stdio (по одному сообщению в строке) и вызывает установленный `bin/cvn`
(или путь из `CVN_BIN`).

Инструменты: `cvn_check`, `cvn_build`, `cvn_run_observe`, `cvn_snapshot`,
`cvn_memdiff`, `cvn_analyze`, `cvn_bench`, `cvn_explain`.

Запуск:

```console
python tools/cvn-mcp/server.py
```

`cvn_snapshot` принимает `pid` (строка или число), `kind` (`mem|prof|sample|stats`),
необязательные `label`, `reportDir` и `reset` (сброс счётчиков профиля после дампа).

Сервер не интерпретирует артефакты: он возвращает stdout соответствующей команды
`cvn` как содержимое MCP `content` (JSON фиксированной схемы) и выставляет
`isError` по коду возврата.
