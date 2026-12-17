# Обработка ошибок: инструкция

Практическое руководство: какой инструмент выбирать в какой ситуации.
Справочник по синтаксису — [LANGUAGE.md](LANGUAGE.md), раздел 6.

Все примеры ниже — самодостаточные программы: их можно скопировать в `.conv`
и собрать `bin/cvn build`. Фрагменты, которые намеренно не компилируются,
помечены явно.

## 0. Модель за 30 секунд

Ошибка в Convulsions — это **значение**, а не исключение. `!T` — это «либо `T`,
либо код ошибки». Пока результат не развёрнут (`try`), ошибка не всплывает
никуда и не может «пролететь мимо» — компилятор требует обработать результат:

```conv
# Не компилируется намеренно: E-UNHANDLED-RESULT.
proc load(): !int =
  return fail[int](error.Io)

proc broken(): int =
  load()                   # результат !T не обработан
  return 0
```

Отсюда главное правило: **выбор инструмента — это выбор, где ошибка покидает
функцию и кто её обрабатывает**, а не «где её перехватить».

Код ошибки — значение типа `ErrorCode`: одно из 13 канонических имён
(`error.Invalid`, `error.Io`, …). Имя — такое же значение, как число: его можно
хранить, передавать и сравнивать, но `fail` принимает только его.

У ошибки есть происхождение (`file:line` сайта `fail`), необязательное
сообщение-литерал и 32-битная нагрузка `detail` (errno, WinError, смещение).
Всё это доступно в `catch:` через `errorOrigin()`, `errorMessage()`,
`errorDetail()`. Осмысленность ошибки по-прежнему задаёт **место, где её
обработали**, а не только код.

## 1. Четыре инструмента

| Инструмент | Что делает | Когда выбирать |
|---|---|---|
| `try expr` | разворачивает **одну** операцию; при ошибке выходит из функции | операция одна, обрабатывать её здесь нечем — пусть решает вызывающий |
| `expr catch: …` | разворачивает **одну** операцию, но конкретные коды обрабатывает на месте | решение зависит от кода (retry, «не найдено», конец файла) |
| `try:` … `catch:` | зона из **нескольких** операций с одним обработчиком | несколько шагов образуют одну операцию («загрузить конфиг») |
| `{.propagate.}` | всё тело функции — как `try:`: ошибки идут вызывающему | функция — «прозрачный» шаг: логирования/восстановления нет |

Правило выбора коротко:

1. Есть **что решить по коду** → `catch:`.
2. Решать нечего, но операций **несколько** → `try:`-регион.
3. Решать нечего и операция **одна** → `try`.
4. Решать нечего на **всей функции** → `{.propagate.}`.

Линт `--lint` предупреждает о явном `try`, который здесь не нужен:
`W-TRY-REDUNDANT` — в `{.propagate.}`, `W-TRY-NESTED` — в `try:`-регионе,
`W-TRY-SEQUENCE` — две и более подряд инструкции с `try` в обычной
`!T`-функции (их стоит сгруппировать в `try:`-регион и убрать `try` внутри),
`W-TRY-PROPAGATE` — в процедуре есть `try`, но нет реальной обработки ошибок:
пометьте процедуру `{.propagate.}` и уберите `try`/`try:`. `main` не
затрагивается: у него нет вызывающего, ошибки уходят рантайму.

## 2. `try` — одна операция наверх

Самый частый случай. Ошибка означает «я не смог», и пусть вызывающий решает.

```conv
{.profile: system.}
import core/slice
import core/console

# Порт из строки: "8080" -> 8080; кривой ввод — error.Invalid.
proc parsePort(s: string): !int =
  if s.len == 0 or s.len > 5:
    return fail[int](error.Invalid)
  let b = s.bytes()
  var v = 0
  var i = 0
  while i < s.len:
    let c = b.at(i)
    if c < '0' or c > '9':
      return fail[int](error.Invalid)
    v = v * 10 + (int(c) - int('0'))
    i = i + 1
  if v > 65535:
    return fail[int](error.Bounds)
  return v

# Ошибка parsePort уходит из serve без разбора: контекст есть у вызывающего.
# {.propagate.} разворачивает !T сам — ни одного try внутри не нужно.
proc serve(portText: string): !void {.propagate.} =
  let port = parsePort(portText)
  assert(port > 0)
  println("serving")

proc main(): !void =
  let text = "8080"
  serve(text) catch:
    error.Invalid => try println("bad port")
    error.Bounds => try println("port too large")
    else => try println("other failure")
  try println("served")
```

Важно: `try` **возвращает из текущей функции**, а не «прыгает в ближайший
catch». Поэтому `try` в функции без `!T` в результате не компилируется —
некуда возвращать ошибку.

## 3. `catch:` после вызова — решаем по коду

Когда исход зависит от кода: «файл кончился» — это не сбой, «нет прав» — сбой,
«попробуй ещё» — третий сценарий.

```conv
{.profile: system.}
import core/console

proc readChunk(): !int =
  return 0                        # 0 = конец данных

proc handle(): !void {.propagate.} =
  var chunks = 0
  while true:
    let n = readChunk() catch:
      error.Eof => 0              # конец файла — это нормальный выход
      error.WouldBlock => 0       # временно нет данных
      else => propagate           # остальное — наверх, без разбора
    if n == 0:
      break
    chunks = chunks + 1
  assert(chunks == 0)
  println("handled")

proc main(): !void {.propagate.} =
  handle()
  println("chunk-loop-ok")
```

Правила ветвей `catch:` для одной операции:

- Ветвь — **выражение** того же типа, что и разворачиваемое `!T`
  (`error.Eof => 0` для `!int`). Блок из нескольких операторов здесь
  запрещён (`E-TYPE`: «ветка catch со значением не может быть блоком»).
- Допустимы управляющие ветви: `break`, `continue`, `return …`,
  `else => propagate`.
- `else` необязателен в `!T`-функции: непокрытые коды уходят наверх.
- В `void`-функции `else` **обязателен** и должен быть дивергентным
  (`panic(...)`), иначе `E-CATCH-COVERAGE`.

```conv
{.profile: system.}
import core/console

proc openDb(): !void =
  discard try fail[int](error.Io)

# Функция без !T обязана покрыть все коды, и else должен быть дивергентным.
proc init(): void =
  openDb() catch:
    error.Io => panic("database is required")
    else => panic("unexpected")

proc main(): !void =
  init()                          # завершится panic с кодом 2
```

## 4. `try:`-регион — несколько шагов, один обработчик

Когда операция составная («прочитать → разобрать → проверить»), повторять
`try` на каждом шаге бессмысленно: обработчик всё равно один. Регион
разворачивает **всё `!T` внутри** сам.

```conv
{.profile: system.}
import core/console

proc parseValue(raw: string): !int =
  if raw.len == 0:
    return fail[int](error.Invalid)
  return 7

proc boot(raw: string): !void {.propagate.} =
  try:
    # Внутри региона `try` не нужен: шаги разворачиваются сами.
    let value = parseValue(raw)
    assert(value > 0)
    let doubled = value * 2
    assert(doubled == 14)
    println("loaded")
  catch:
    error.Invalid => println("empty config")
    else => propagate
  println("after-region")

proc main(): !void {.propagate.} =
  boot("7")
  println("region-ok")
```

Что нужно знать про регион:

- Внутри работают **обычные операторы** (присваивания, `while`, `if`), и
  каждое `!T`-выражение разворачивается в обработчик этого региона.
- Ветви `catch:` здесь — **операторы или блоки**: можно присваивать, печатать,
  вызывать `break`/`continue`/`return`.
- `try` внутри региона лишний, но и не вредный: он уходит в тот же обработчик.
- Нужен `else => propagate`, если не все коды обработаны, а функция `!T`;
  без `else` непокрытые коды всё равно уходят наверх.
- Регион можно использовать как выражение: `let x = try: …`.

## 5. `{.propagate.}` — вся функция прозрачна

Если в функции нет ни одного места, где ошибку нужно обработать иначе, чем
«наверх», — регион на всё тело:

```conv
{.profile: system.}
import core/console

proc connectDb(): !void =
  discard try fail[int](error.Io)

proc ping(): !void =
  discard try fail[int](error.Cancelled)

# Ни логирования, ни восстановления: обе ошибки идут вызывающему.
proc ready(): !void {.propagate.} =
  connectDb()
  ping()

proc main(): !void =
  ready() catch:
    error.Io => try println("db down")
    error.Cancelled => try println("cancelled")
    else => try println("other")
  try println("ready-check-done")
```

`{.propagate.}` — это `try:` на всё тело, поэтому внутри него действуют те же
правила: `!T` разворачивается сам, и **писать `try` не нужно** — ни у вызовов,
ни у `let`/`var`, ни у `discard`, ни у `await`, ни в телах `defer`/`errdefer`.
`await` возвращает `!T` так же, как обычный вызов: `try await` внутри
`{.propagate.}` и `try:`-региона — избыточный `try` (линт `--lint` помечает
`W-TRY-REDUNDANT` / `W-TRY-NESTED`).

### 5.1 Как читать `{.propagate.}`-функцию

Главный риск «прозрачной» функции — **неявные точки выхода ошибки**: вызов
`!T` без `try` и `catch` без `else` уводят ошибку из функции, и по тексту
этого не видно. Компилятор показывает их явно:

- **Предупреждение по умолчанию.** `catch` без `else` в `!T`-функции даёт
  `W-CATCH-NO-ELSE` (сборка не падает):
  ```
  warning[W-CATCH-NO-ELSE]: catch без else: непокрытые коды уйдут вызывающему
    --> src/main.conv:12:3
    help: добавьте `else => propagate` или обработайте все коды явно
  ```
  Отключается флагом `--no-warnings`.
- **Отчёт.** `--report-propagate` после успешной сборки печатает все неявные
  сайты, сгруппированные по процедурам:
  ```
  propagation report: 2 implicit exits in 1 procedure
    proc load (src/main.conv:10)
      src/main.conv:12:3  call f() -> !int  (auto-try)
      src/main.conv:15:5  catch without else  (unhandled codes)
  ```
  `--report-propagate=json` печатает то же машинночитаемо
  (`{"sites":[{"file","line","col","proc","kind","callee","result"}]}`) — для
  редактора и CI. Пустой text-отчёт ничего не печатает; пустой JSON —
  `{"sites":[]}`. Отчёт перечисляет только достижимые процедуры; сайты внутри
  `defer`/`errdefer` входят в него (пропагация из очистки — тоже неявный выход).
- **Строгий режим для CI.** `--strict-propagate` превращает каждый сайт отчёта
  в ошибку `E-PROPAGATE-IMPLICIT` (exit 1; в сообщении — до 20 сайтов и
  «ещё N»):
  ```console
  cvn build src/main.conv --strict-propagate           # гейт
  cvn build src/main.conv --report-propagate=json \
      > build/propagation.json                          # машиночитаемый отчёт
  ```
  Соглашение: **граница ошибок — явный `try`/`catch`**; в `{.propagate.}`
  оставляйте только то, что действительно должно уходить вызывающему.

Явные `try expr`, `try:`-блоки и `catch` с `else` сайтами не считаются —
отчёт не шумит на уже обработанных местах.

## 6. Чего авторазворачивание не делает

Авторазворачивание (в регионе и в `{.propagate.}`) не трогает:

| Конструкция | Что писать |
|---|---|
| операнд `try x` | уже явный `try` — двойного разворачивания нет |
| `x catch: …` | уже обработано — перед ним `try` писать нельзя |
| цель `spawn f()` | `spawn` сам возвращает `Task`, ошибка придёт в `await` |
| `return f()` | ошибка возвращается как значение, разворачивать нечего |

`await` — обычное `!T`-выражение: в `{.propagate.}` и `try:`-регионе
разворачивается сам; вне их в обычной `!T`-функции нужен `try await t`.

Особенно частая ошибка — `try` перед выражением со своим `catch`:

```conv
# Не компилируется намеренно: E-TYPE «try применяется только к !T, получен int»
proc readChunk(): !int =
  return 0

proc broken(): !void {.propagate.} =
  try readChunk() catch:
    error.Eof => 0

# Правильно: разворачивает сам catch
proc fixed(): !void {.propagate.} =
  readChunk() catch:
    error.Eof => 0
```

## 7. `defer` и `errdefer`

- `defer:` выполняется при **любом** выходе из функции.
- `errdefer:` — только при выходе с ошибкой.
- Порядок — LIFO (вложенные блоки и записи внутри блока).
- Внутри `defer:`/`errdefer:` можно вызывать `!T`-процедуры: в
  `{.propagate.}`-функции они разворачиваются сами (как и везде в теле), в
  остальных нужен `try`.
- **Ошибка очистки не подменяет исходную.** На выходе с ошибкой функция
  возвращает исходную ошибку: остаток упавшего тела очистки пропускается,
  ошибка очистки печатается в stderr (`cleanup failed: error[Io] at
  stdlib/core/file.conv:123: close failed (original: error[Bounds] at …: out of
  bounds)`), остальные очистки выполняются.
- **На успешном выходе** первая ошибка очистки становится результатом функции:
  успех превращается в ошибку, а не теряется. Остальные ошибки очисток тоже
  печатаются, но результат уже определён первой.
- `defer` нельзя писать внутри `if`/`while`/`for` — выносите на уровень
  процедуры.
- `defer` внутри `try:`-региона действует **на функцию**, а не на выход из
  региона.
- Тело очистки — последовательность вызовов, а не альтернативный выход:
  `return` внутри `defer` запрещён (`E-DEFER-CTRL`), `break`/`continue` —
  `E-LOOP-CONTROL`; локальный `catch` внутри очистки допустим, если ошибка
  обрабатывается на месте.
- `panic` (и `recover`) политику очисток не проходит: это `longjmp`, тела
  `defer` при панике не выполняются, уже начатая цепочка очисток
  прерывается.

```conv
{.profile: system.}
import core/console

proc boom(): !void =
  discard try fail[int](error.Bounds)

proc work(): !void {.propagate.} =
  defer: println("defer-all")
  errdefer: println("errdefer-error-only")
  boom()

proc fine(): !void {.propagate.} =
  defer: println("defer-fine")
  errdefer: println("never-printed")
  println("body-fine")

proc main(): !void {.propagate.} =
  fine()
  work() catch:
    error.Bounds => println("caught")
    else => propagate
  println("cleanup-demo-ok")
```

Вывод: `body-fine`, `defer-fine`, затем для `work`: `errdefer-error-only`,
`defer-all`, `caught`, `cleanup-demo-ok`.

## 8. Вложенные регионы

Обработчик — всегда **ближайший** регион. `else => propagate` передаёт ошибку
наружу:

```conv
{.profile: system.}
import core/console

proc boom(code: ErrorCode): !void =
  discard try fail[int](code)

proc inner(): !void {.propagate.} =
  try:
    boom(error.Io)
  catch:
    error.Bounds => println("inner-bounds")
    else => propagate          # error.Io уйдёт наружу

proc main(): !void {.propagate.} =
  try:
    inner()
  catch:
    error.Io => println("outer-io")
    else => println("outer-else")
  println("nested-ok")
```

Вывод: `outer-io`, `nested-ok`.

## 9. Коды ошибок и `fail`

`fail[T](code)` создаёт `!T` с кодом `code`; для `!void` — `fail[void](code)`.
`code` — значение типа `ErrorCode`, то есть `error.X`; числовой код не
принимается (`E-FAIL-CODE`). Второй аргумент — необязательный строковый
**литерал** сообщения: `fail[void](error.Io, "config: cannot open")`;
динамическая строка — `E-FAIL-MESSAGE`.

| Код | Имя | Типичное значение |
|---|---|---|
| 1 | `error.OutOfMemory` | не удалось выделить память |
| 2 | `error.NoAllocator` | не задан аллокатор |
| 3 | `error.Invalid` | неверный аргумент, разбор входа, ошибка использования |
| 4 | `error.BadAlignment` | нарушено выравнивание |
| 5 | `error.Bounds` | выход за границы, превышен лимит |
| 6 | `error.Io` | ошибка ввода-вывода |
| 7 | `error.Eof` | конец данных — часто это не сбой |
| 8 | `error.Cancelled` | операция отменена (в т.ч. при shutdown) |
| 9 | `error.Task` | задача завершилась неудачей |
| 10 | `error.Closed` | соединение/файл закрыт |
| 11 | `error.WouldBlock` | временно нельзя, повторите |
| 12 | `error.Timeout` | истёк таймаут операции |
| 13 | `error.Panic` | panic/assert пойманы `recover` либо вернулись из `await` задачи |

Практика:

- Выбирайте код по **смыслу для вызывающего**, а не по буквальному имени:
  «порт больше 65535» — это `Bounds`, «не число» — `Invalid`.
- Имена только канонические: `error.Invalid`. Написание `error.invalid`
  (и `invalidArgument`) — ошибка `E-ERROR-CODE`.
- `error.X` — **значение**, а не только паттерн `catch`: его можно объявить
  (`var code: ErrorCode = error.Io`), передать параметром, вернуть из
  процедуры и сравнить `==`/`!=`. Арифметика над `ErrorCode` запрещена
  (`E-TYPE`).
- Числовые коды больше не принимаются: `fail[int](3)` — ошибка компиляции
  `E-FAIL-CODE` с подсказкой. Свой набор состояний возвращайте обычным
  значением (режим, объект), а `!T` оставьте для настоящих сбоев.
- Программная ошибка (нарушен инвариант, «сюда попасть нельзя») — это
  `panic("…")`: выход с кодом 2, а не значение `!T`.
- **Происхождение и нагрузка.** У ошибки из `fail` есть `origin` — строки
  `file:line` сайта; в любой ветви `catch:` доступны:
  | Функция | Тип | Смысл |
  |---|---|---|
  | `errorDetail()` | `int` | 32-битная нагрузка: errno, WinError, смещение или 0 |
  | `errorMessage()` | `string` | сообщение сайта `fail`, иначе стандартное по коду |
  | `errorOrigin()` | `string` | `file:line` сайта `fail`; пустая строка, если ошибку создал рантайм |

  Вне `catch:` эти функции — `E-UNSUPPORTED`. Строки статические (нулевой
  аллокатор), поэтому `destroy` для них — no-op.
- **Необработанная ошибка** печатается с происхождением:
  `error[Io] at stdlib/core/file.conv:12: open failed`; при ненулевой нагрузке
  добавляется строка `  detail: N`. Ошибка задачи после `await` печатается так
  же (таблица происхождения общая для всех воркеров).
- **Исключение — задача.** `panic` внутри фибры, порождённой `spawn`, не
  завершает процесс: `await` возвращает `error.Panic`, и один сбойный
  обработчик не роняет сервер. В `main` и в C-коде (`cvn_task_spawn*`) паника
  по-прежнему даёт код 2.
- При `panic` (и в `recover`, и в задаче) блоки `defer` **не выполняются**:
  это `longjmp`, а не размотка стека. Всё, что обязано пережить сбой,
  освобождайте явно до опасного вызова.
- Текст сообщения `panicMessage()` — thread-local и надёжен только в том же
  потоке. Для задачи, исполнявшейся на другом воркере, гарантирован код
  `error.Panic`, а не текст.

Сбой задачи не роняет процесс:

```conv
{.profile: system.}
import core/console

proc handler(): !void =
  panic("broken invariant")

proc main(): !void =
  let t = spawn handler()
  (await t) catch:
    error.Panic => try println("request failed, server alive")
    else => propagate
```

`ErrorCode` — не число: числовой литерал компилятор отвергает с подсказкой,
какое имя соответствует коду:

```conv
{.profile: system.}

# Не компилируется намеренно: E-FAIL-CODE — число не является ErrorCode.
proc main(): !void =
  try fail[void](3)
```

### 9.1 Стоимость ошибки и ABI

«Ошибка — значение» не бесплатна, но и не дорога. Замеры (`bench/error_path`,
Windows 10 / i7-8700, gcc 11.1, `--release`, медиана 5 повторов):

| Что | Стоимость |
|---|---|
| `!int`-вызов с разворачиванием `try` | 0.94–1.26 нс |
| ошибка, поймана `catch:` из 1 ветви | 2.35 нс |
| ошибка, поймана `catch:` из 13 ветвей (первая/последняя) | 3.15 / 3.90 нс |
| доля ошибок 1 % в потоке вызовов | не отличается от 0 % (2.35 нс) |
| очистка `defer` (вызов в теле) | ≈ 15 нс на очистку (7 `defer` — 106 нс) |
| ошибка задачи через `spawn`+`await` | ≈ 550 нс |
| `sizeof(cvn_error)` / `!int` / `!string` | 8 / 16 / 48 байт |

Следствия для практики: ошибка в `catch` стоит в разы дороже успешного вызова,
поэтому «на всякий случай» разворачивать и пересоздавать ошибку в горячем цикле
не стоит; очистки линейны по числу `defer`; проброс из задачи — сотни
наносекунд (доминирует планировщик, а не копирование ошибки). Happy path от
доли ошибок не зависит — 1 % ошибок неотличим от 0 % по времени.

Полная методика и проверки (включая отсутствие скрытого `sret` для `!int` на
SysV x86-64) — [`bench/error_path/README.md`](../bench/error_path/README.md).

## 10. Паттерны

### 10.1 Обработчик запроса: разные коды — разные ответы

```conv
{.profile: system.}
import core/console

proc recvReq(): !int =
  return 4

proc handleOne(): !void {.propagate.} =
  let n = recvReq() catch:
    error.Closed => 0            # клиент ушёл — молча закрываем
    error.Cancelled => 0         # отмена при shutdown
    error.Io => panic("5xx: io failure")
    else => panic("unexpected")
  assert(n >= 0)
  println("handled")

proc main(): !void {.propagate.} =
  handleOne()
  println("handler-ok")
```

Ключевая мысль: `catch:` стоит **на границе слоя** (обработчик, main), а
внутренние функции просто «прозрачны» (`{.propagate.}` или `try`). Не ловите
ошибку в каждой функции — иначе контекст теряется и решение принимается
вслепую.

### 10.2 Цикл: `continue`/`break` прямо из ветвей

```conv
{.profile: system.}
import core/console

proc nextItem(): !int =
  return 0

proc loop(): !void {.propagate.} =
  var seen = 0
  while seen < 3:
    let item = nextItem() catch:
      error.WouldBlock => continue   # повторим позже
      error.Eof => break             # данных больше не будет
      else => propagate
    seen = seen + 1
    assert(item == 0)
  println("loop-ok")

proc main(): !void {.propagate.} =
  loop()
  println("loop-demo-ok")
```

### 10.3 Обёртка над чужим API: перевести код в свой

```conv
{.profile: system.}
import core/console

proc foreignCall(code: ErrorCode): !int =
  return fail[int](code)

# Наружу отдаём только те коды, которые вызывающий умеет обрабатывать.
# `return` внутри ветви одной операции не работает (ветвь — выражение),
# поэтому перевод кода делается через регион.
proc loadMapped(): !int {.propagate.} =
  var raw = 0
  try:
    raw = foreignCall(error.Io)       # сюда придёт error.Io
  catch:
    error.Io => return fail[int](error.Invalid)   # для нас это "неверный конфиг"
    else => propagate
  return raw

proc main(): !void {.propagate.} =
  try:
    let cfg = loadMapped()
    assert(cfg == 42)
  catch:
    error.Invalid => println("bad config")
    else => println("other")
  println("wrap-ok")
```

### 10.4 Очистка при ошибке инициализации

```conv
{.profile: system.}
import core/mem
import core/seq
import core/console

proc openThing(): !void =
  discard try fail[int](error.Io)

# Ресурсы освобождаются в любом случае, откат частичной инициализации — errdefer.
proc start(): !void {.propagate.} =
  var items = newSeq[int](cAllocator(), 0)
  defer: items.destroy()
  errdefer: println("rollback")
  openThing()
  items.add(1)
  println("started")

proc main(): !void =
  start() catch:
    error.Io => try println("start failed")
    else => try println("other")
  try println("cleanup-pattern-ok")
```

## 11. Частые ошибки компилятора

| Сообщение | Причина | Что делать |
|---|---|---|
| `E-UNHANDLED-RESULT: результат !T не обработан` | `!T`-вызов использован как оператор в функции без `!T`/региона/`propagate` | добавить `try`, `catch:` или пометить функцию `{.propagate.}` |
| `E-CATCH-COVERAGE: catch без else в функции без !T` | в `void`-функции не все коды покрыты | `else => panic(...)` или вернуть `!T` |
| `E-TYPE: ветка catch даёт int, ожидался Args` | тип ветви не совпал с типом разворачиваемого `!T` | привести ветви к типу результата |
| `E-TYPE: ветка catch со значением не может быть блоком` | несколько операторов в ветви `catch` у одной операции | вынести в `proc` или использовать `try:`-регион |
| `E-TYPE: try применяется только к !T, получен void` | `try` перед выражением, у которого уже есть `catch:` | убрать `try` |
| `E-UNSUPPORTED: оператор 'await'` | `await` отдельной инструкцией: парсер не начинает инструкцию с `await` | `let v = await t` в `{.propagate.}`/`try:`-регионе; `try await t` в обычной `!T`-функции |
| `E-GENERIC-NOT-GENERIC: 'fail' не является generic-процедурой` | своя процедура с именем `fail` перекрыла builtin | переименовать процедуру |
| `E-FAIL-CODE: fail ожидает ErrorCode (error.X), получен int` | числовой код в `fail` (номер кода больше не принимается) | имя из таблицы §9: `fail[void](error.Invalid)` |
| `E-ERROR-CODE: неизвестный код ошибки: error.X` | опечатка или удалённый алиас (`error.invalid`, `invalidArgument`) | каноническое имя из таблицы §9 (регистр и алиасы не принимаются) |
| `E-FAIL-MESSAGE: сообщение ошибки должно быть строковым литералом` | второй аргумент `fail` — переменная/выражение | литерал: `fail[void](error.Io, "open failed")`; динамический текст логируйте до `fail` |
| `E-UNSUPPORTED: errorMessage() доступна только внутри catch:` | builtin ошибки вне ветви `catch:` | обработайте ошибку: `expr catch: error.X => errorMessage()` |
| `E-ORIGIN-OVERFLOW: таблица происхождения переполнена` | больше 65535 сайтов `fail` в программе | разнесите обёртки по модулям/сократите число уникальных сайтов (запас в ~200× от текущего репозитория) |
| `E-DEFER-CONTROL: defer внутри if/while/for` | `defer` внутри управляющей конструкции | вынести на уровень процедуры |
| `E-PROPAGATE-IMPLICIT: неявный выход ошибки: N сайт(ов)` | `--strict-propagate`, а в функции есть auto-try или `catch` без `else` | добавьте `try`/`catch: … else =>`, либо уберите `--strict-propagate`; список сайтов — в подсказке и в `--report-propagate` |
| `E-CONST-EXPR: значение const должно быть compile-time выражением` | вызов процедуры/неподдержанная операция в `const`, деление на ноль, переполнение `int64` | оставить литералы, арифметику, другие `const`/enum |
| `E-CONST-TYPE: тип const должен быть скаляром или enum` | `const` с типом object/seq/ptr/`!T` | объявлять скаляр или `enum` |
| `E-ENUM-VALUE: значение N не объявлено в enum X` | int-литерал в позиции enum не совпал ни с одним членом; дубль ординала | использовать имя члена/уникальные ординалы |
| `E-CASE-TYPE: case не поддерживает тип T` | селектор `case` — float64/объект/Seq, либо тип паттерна не совпал | брать int/char/bool/string/enum, паттерн того же типа |
| `E-CASE-PATTERN: значение ветки case должно быть константой` | в `of` стоит переменная или вызов `!T` | литерал, `const`, член enum или `T(<константа>)` |
| `E-ARRAY-LEN: длина массива должна быть положительной` | `array[0, T]`, отрицательная длина, не-int или не compile-time длина | литерал, `const` или арифметика констант; `array[4, int]` |
| `E-ARRAY-LIT: элементы литерала должны быть одного типа` | `[1, "x"]` без аннотации или элемент не совпал с типом массива | `let a: array[2, int] = [1, 2]` |
| `E-ARRAY-INDEX: индекс массива должен быть целым` | `a["x"]`, индекс не того enum-типа | int для `array[N, T]`, член enum для `array[Enum, T]` |
| `E-ARRAY-ENUM: array[Enum, T] требует ординалов 0..N-1` | enum с пропусками/стартом не с нуля | сделайте ординалы непрерывными от нуля или `array[N, T]` |
| `E-ARRAY-BOUNDS: индекс N вне диапазона 0..M` | литеральный индекс за границей массива | используйте индекс в пределах длины |
| `E-ARRAY-ELEM: элементами массива не может быть void/!T/Task` | `array[2, void]` | элемент — value-тип |
| `E-CAST-SIZE: cast: размеры не совпадают (N и M байт)` | `cast[T](x)` при разных известных размерах | `cast` — побитовая реинтерпретация; для преобразования значения используйте `T(x)` |
| `E-TYPE: cast в void/!T/... не поддерживается` | `cast[void](x)`, `cast[!int](x)` | разверните `!T` через `try`; для указателей — `cast[pointer](x)` |
| `E-NOT-ADDRESSABLE: addr требует адресуемое выражение` | `addr (1 + 2)`, `addr f()` — временное значение | сохраните значение в переменной и берите `addr` у неё |
| `E-NOT-ADDRESSABLE: у константы нет адреса` | `const C = 5`, затем `addr C` (в т.ч. `addr arr[0]` у const-массива) | адресуемы только значения времени исполнения |
| `E-IMMUTABLE: addr требует изменяемое значение` | `let x = 1`, затем `addr x`; value-параметр или поле `let`-объекта | объявите место `var` или используйте `unsafeAddr x` (запись через него — на ваш риск) |
| `E-NOT-ADDRESSABLE: у процедуры нет адресуемого слота` | `addr someProc` | адрес функции — `cast[pointer](someProc)` |
| `E-UNSUPPORTED: для proc-значений поддержаны только == и !=` | `<`/`>` по function values | сравнивайте на null: `isNull(f)` / `f == nullPointer()` |
| `E-PURE: процедура с {.pure.} не чистая` | alloc/I/O/ptr/`addr`/string/Slice/atomic/spawn или вызов impure-процедуры в теле | убрать эффект или объявить `{.lockfree.}` (с внешней синхронизацией) |
| `E-THREADS-MODE: неизвестный режим потоков` | опечатка в `{.threads: ...}` или старые имена `fiber-sync`/`raw` | `fiber`, `tasks`, `threads`, `off`; `fiber-sync` → `fiber`, `raw` → `threads` |
| `E-THREADS-UNSUPPORTED: режим потоков не реализован` | `tasks`/`off` (threads реализован) | `{.threads: fiber.}` или `{.threads: threads.}` |
| `E-THREADS-CONFLICT: режим модуля не совпал с режимом программы` | режим задаёт входной модуль, а модуль с явной `{.threads.}` объявил другой | не смешивайте режимы: fiber-модули (`core/fiber/net`, `core/fiber/http`, `core/fiber/asyncfile`, …) в threads недоступны, `core/threads/*` — в fiber |
| `E-SPAWN-THREADS: spawn недоступен в threads` | `spawn` в `{.threads: threads.}` | `core/threads/thread`: `start`/`join` |
| `E-AWAIT-THREADS: await недоступен в threads` | `await` в `{.threads: threads.}` | `join` из `core/threads/thread` |
| `E-POOL-THREADS: домены недоступны в threads` | `{.pool.}`/`{.poolsize.}` в `{.threads: threads.}` | домены — механизм fiber-исполнителя; синхронизация — `core/threads/sync` |
| `E-PROFILE-CONFLICT: профиль не поддержан` | `{.profile: kernel.}`/`--profile=kernel` (переименован в `system`) или `user` | пишите `{.profile: system.}` (или уберите прагму) |
| `E-DUP-PRAGMA: повторная прагма {.threads.}` | режим объявлен дважды в модуле | оставить одну прагму |
| `E-POOL: некорректное имя/размер пула` | пустое имя, символ вне латиницы/цифр/`_`, длина > 31, `poolsize` вне 1..63, `poolsize` без `pool` или на процедуре | `{.pool: "db", poolsize: 2.}` у модуля; выбирайте пул на процедуре без размера |
| `E-POOL: неизвестный пул у процедуры` | `{.pool.}` ссылается на домен, который нигде не объявлен | объявите домен прагмой модуля (это защита от опечаток) |
| `E-POOL: имя 'main' зарезервировано` | `{.pool. "main".}` объявлен на модуле | домен `main` существует всегда; объявите другой |
| `E-POOL: суммарный размер дополнительных пулов больше 63` | домены забирают больше воркеров, чем позволяет `CVN_MAX_WORKERS` | уменьшите `poolsize` |
| `E-POOL: пул объявлен с разными размерами` | один домен объявлен в двух модулях с разными `poolsize` | задайте размер в одном месте |
| `E-POOL-XFER: получает буфер, а родитель трогает его до await` | кросс-пуловой `spawn` с параметром-регионом, окно `spawn`→`await` грязное | отдайте буфер и не трогайте его до `await` |
| `E-POOL-XFER: регионы пересекаются с другим сайтом` | два одновременных сайта домена получили один регион | делите буфер через `sub()` |
| `E-POOL-CALL: процедура домена вызывается синхронно из другого домена` | прямой вызов `{.pool.}`-процедуры из чужого домена | вызывайте через `spawn`/`await` |
| `E-CLI: --fiber-workers требует целого числа` | нечисловое/отрицательное значение | целое `N >= 0` (0 = auto) |
| `E-MAIN-MISSING: во входном модуле нет 'proc main'` | обычной сборке нужна точка входа `main(): !void` | добавьте `main` или собирайте библиотеку с `--lib` |
| `E-LIB-THREADS: библиотека только в режиме threads` | `--lib` при `{.threads: fiber.}` | добавьте `{.threads: threads.}`: исполнителю в библиотеке негде запуститься |
| `E-LIB-NO-EXPORTS: библиотеке нечего экспортировать` | `--lib`, но во входном модуле нет `*`-процедур | пометьте `*` процедуры — они станут точками входа ABI |
| `E-DYNLIB: прагма {.dynlib.} требует имя библиотеки` | `{.dynlib.}` без значения, с пустой строкой или NUL в имени | укажите `{.dynlib: "mylib".}`; для опциональной загрузки — `core/dynlib` и `error.Invalid` |
| `E-UNSUPPORTED/E-PURE/E-POOL/E-AUTODESTROY` на `{.dynlib.}` | тело/generic/`{.propagate.}`/`{.pure.}`/`{.pool.}`/`{.autodestroy.}` у динамической процедуры | те же правила, что у `importc`: оставьте объявление без тела и без несовместимых прагм |
| `E-CALLCONV: {.cdecl.} и {.stdcall.} задают разные соглашения вызова` | обе прагмы у одной процедуры | оставьте одну: `{.stdcall.}` нужен только для 32-битного Win32 API |
| `E-CLI: не найден --extra-c файл` | путь в `--extra-c` не существует | путь задаётся относительно текущего каталога |

Режимы не смешиваются: fiber-модуль в threads-программе (и наоборот) — конфликт
на импорте, до semantic-анализа. Модули режимов лежат отдельно:
`stdlib/core/fiber/*.conv` (`core/fiber/*`) и `stdlib/core/threads/*.conv`
(`core/threads/*`); остальные модули — общие. Старые имена режимов
`fiber-sync` и `raw` переименованы в `fiber` и `threads` без alias: прагмы
`{.threads: fiber-sync.}` и `{.threads: raw.}` дают `E-THREADS-MODE`
с подсказкой.

```conv
{.threads: threads.}

# Не компилируется намеренно: E-THREADS-CONFLICT — core/fiber/concurrency
# помечен {.threads: fiber.}, а режим программы — threads.
import core/fiber/concurrency
import core/console

proc main(): !void =
  try println("never")
```

## 12. Чек-лист

1. Ошибку обрабатывают **на границе слоя**, а не в каждой функции.
2. Внутри слоя выберите один механизм: `{.propagate.}` на функцию (тогда `try`
   не пишется вообще), `try:`-регион на составную операцию или `try` на
   отдельный вызов.
3. В `{.propagate.}`-функции нет `try` у отдельных выражений, включая
   `try await` (избыточный `try await` помечает `--lint`). `try:`-регион
   остаётся, только если он несёт `catch:`.
4. `catch:` — только там, где код ошибки реально меняет поведение.
5. Каждая ветвь `catch:` должна быть осмысленной: `else => 0` «чтобы
   скомпилировалось» — это проглоченная ошибка.
6. В `!T`-функции `else` можно опустить (непокрытое уйдёт наверх), в
   `void`-функции — нельзя.
7. Свои состояния — значением, свои сбои — существующими кодами;
   `panic` — только для нарушенных инвариантов.
8. Очистка — `defer`; откат частичной инициализации — `errdefer`.
