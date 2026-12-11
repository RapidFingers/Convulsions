# Nimedia на Convulsions: аудит языка и план портирования

**Статус:** план + аудит. Все утверждения о языке проверены компилятором `cvn 0.30.0`
из `Langs/Convulsions` (пробы — приложение A), все цифры по Nimedia посчитаны по
`Graphics/Nimedia/src`.

**Окружение:** Windows 10/11 x64, gcc 11.1.0 (mingw-w64 x86_64-posix-seh),
`cvn 0.30.0`, рабочее дерево Nimedia в `Graphics/Nimedia`.

**Цель порта:** Nimedia (9 092 строки Nim, 13 модулей, 3 графических бэкенда)
становится библиотекой на Convulsions: `{.profile: system.}`, `{.threads: threads.}`,
сборка `cvn build --lib` → `nimedia.dll`, точки входа — C ABI для хоста
(Nim/C#/C++, как `examples/threads_dll`).

---

## 0. Короткий ответ

**Портировать можно, но не на языке в его нынешнем виде.** Публичный API и команды
(§1.1) переносятся почти один-в-один, если заменить `ref`/исключения на аллокатор и
`!T`. Все три графических бэкенда упирались в отсутствующие возможности FFI.

Главный блокер был один: **в Convulsions нельзя вызвать функцию по указателю**, если её
сигнатура не `proc(...): !void` (`E-UNSUPPORTED: function values пока поддерживают
только !void`). Из него растут все три бэкенда:

* Direct3D 11 — 101 сигнатура COM-методов в `d3d_core.nim` (43 из них — D2D/DWrite/WIC,
  бэкенду не нужны), вызовы через vtable (`comSlot` + `cast[ProcType]`);
* OpenGL — загрузчик `wglGetProcAddress`/`GetProcAddress` + 69 функций;
* Vulkan — `vkGetInstanceProcAddr` + 84 указателя в `VkApi`.

**Реализовано: P0-3 (proc-значения любых сигнатур, `cast[Fn](p)`) и P0-4
(`cast[T]`, побитовая реинтерпретация).**

Второй по важности: **нет `float32`** (только `float64`), а весь GPU-ABI — вершины,
униформы, `D3D11_*`, `Vk*`, GL — на 32-битных float. Без него нельзя ни описать
структуры драйвера, ни передать вершины. **Реализовано (P0-1).**

Дальше по списку (все — проверены, приложение A): нет `array[N, T]` (структуры C с
массивами) — **реализовано (P0-2)**; нет `cast` — **реализовано (P0-4)**; нет `addr`
(out-параметры, поля структур) — **реализовано (P0-5)**; нет прототипа для `importc`
без `header` (а сборка идёт с `-Werror`), нет `set[Enum]`, нет `ref object`/`method`/
наследования, нет исключений, нет модульных `let`/`var`, нет `p[i]`, нет перегрузки
операторов, нет `result`, нет `{.dynlib.}`/`{.stdcall.}`.

**Итоговая оценка:** без доработки языка порт возможен только как «логика на
Convulsions + весь FFI-слой в C» — это ~30 % кода библиотеки уезжает в C-шим
(~1,5–2 тыс. строк C вместо ~2,5 тыс. строк .conv). С доработкой языка (6 пунктов P0,
оценка 12–19 человеко-дней) порт становится обычной миграцией.

**Статус доработок языка (обновление):** **P0-1 (`float32`), P0-2
(`array[N, T]`), P0-3 (function values + вызов по указателю), P0-4
(`cast[T]`) и P0-5 (`addr`/`unsafeAddr` + `ptr`↔`pointer`) реализованы** и
покрыты тестами (`tests/fixtures/types_float32.conv`,
`array_basic.conv`, `array_enum.conv`, `array_edge.conv`, `proc_values.conv`,
`cast_basic.conv`, `addr_basic.conv`, `ffi_procptr.*`, негативы
`array_*`/`cast_*`/`proc_*`/`addr_*`).
Остальные пункты (P0-6, P1, P2) по-прежнему открыты; текст §1–§3
описывает исходный аудит, актуальные ограничения новых возможностей — в §4 и
`docs/LANGUAGE.md` §13.

**Рекомендация.** Две дорожки параллельно: (1) P0-1…P0-6 в Convulsions — без них
бессмысленно начинать бэкенды; (2) в это время M0/M2/M3 на том, что уже есть (типы,
математика, команды, валидация) с C-шимом для структур. Первым бэкендом — Direct3D 11:
он единственный, где `readTexture` даёт машинно-проверяемый кадр, и у него самый
дешёвый FFI-слой (58 proc-типов вместо 84 у Vulkan). Vulkan — только после паритета
D3D11. Если править язык нельзя — делается вариант B (FFI целиком в C), и порт всё
равно доезжает, просто с большим C-хвостом.

---

## 1. Что портируем: инвентарь Nimedia

### 1.1. Слои и объём

| Слой | Файл | Строк | Что делает | Что нужно от языка |
|---|---|---|---|---|
| Публичный API | `gfx/api.nim` | 536 | проверки, создание ресурсов, кадр | `!T`, объекты, аллокатор |
| Команды | `gfx/commands.nim` | 276 | запись кадра в `seq[Command]` | `Seq[object]`, `Mutex` |
| Типы | `gfx/types.nim` | 675 | `Device`, `Texture`, `Pipeline`, enum'ы | `enum`, `set[enum]`, `object`, `importc` |
| Контракт бэкенда | `gfx/backend.nim` | 151 | `BackendDevice` + 24 `method` | наследование + динамическая диспетчеризация |
| Математика | `gfx/math.nim` | 200 | `Vec2/3/4`, `Mat4`, `Quat` | `array[4, array[4, float32]]`, перегрузка операторов |
| Выбор бэкенда | `gfx/backends/backend_select.nim` | 81 | `when defined(...)` | `when defined` |
| Бэкенд D3D11 | `gfx/backends/d3d11/backend.nim` | 1 432 | устройство, ресурсы, cbuffer, HLSL | COM через vtable, `addr`, `cast`, `Table` |
| Привязки D3D11 | `directx/d3d_core.nim` | 1 425 | DXGI/D3D11/D2D/DWrite/WIC | 8 `importc` + 101 proc-тип + `{.dynlib.}` |
| Бэкенд OpenGL | `gfx/backends/opengl/backend.nim` | 783 | контекст, FBO, VAO, UBO | вызов по указателю, «мусорные» адреса |
| Привязки OpenGL | `opengl/opengl_core.nim` | 709 | 69 функций + WGL | загрузка по адресу, `cstring` |
| Бэкенд Vulkan | `gfx/backends/vulkan/backend.nim` | 1 903 | instance/device/swapchain/descriptors | 84 указателя на функции |
| Привязки Vulkan | `vulkan/vulkan_core.nim` | 891 | структуры + загрузка `vulkan-1.dll` | `std/dynlib`, массивы в структурах |
| Точка входа | `nimmedia.nim` | 30 | реэкспорт | `export` (реализован: `import module` + `export from module`) |
| **Итого** | | **9 092** | | |

### 1.2. Что именно использует Nimedia из Nim

Посчитано по `src/**/*.nim`:

| Конструкция | Вхождений | Критично для порта |
|---|---|---|
| `raise` / `except` | 118 / 1 (плюс 4 `try:` и 3 `finally`) | да — вся модель ошибок |
| `method` (динамическая диспетчеризация) | 81 | да — контракт бэкенда |
| `ref object` (GC-владение) | 29 | да — все ресурсы и устройство |
| `ref object of` (наследование) | 20 | да |
| `cast[T](x)` | 173 | да — COM, union, байты |
| `addr` / `unsafeAddr` | 263 / 40 | да — out-параметры, поля структур |
| `array[N, T]` | 36 | да — layout структур C |
| `importc` (+ `dynlib`, `stdcall`) | 45 (+45, +304) | да — весь FFI |
| `float32` | 118 | да — GPU-ABI |
| `newSeq` | 23 | нет (`Seq` есть) |
| `set[Enum]` | 2 | нет (заменяемо) |
| `varargs` / `openArray` / `tuple` | 2 / 3 / 3 | нет (заменяемо) |
| `template` | 4 | нет (заменяемо процедурами) |
| `std/dynlib`, `std/math`, `std/strutils`, `std/locks`, `std/tables`, `std/syncio` | — | частично (`core/*`) |

### 1.3. Внешние зависимости

`d3d11.dll`, `dxgi.dll`, `d3dcompiler_47.dll`, `d2d1.dll`, `dwrite.dll`, `ole32.dll`,
`shlwapi.dll`, `gdi32.dll`, `user32.dll`, `psapi.dll`, `kernel32.dll`, `opengl32.dll`,
`vulkan-1.dll`.

Все 45 импортов объявлены через `{.importc.}`, и каждый — с `{.dynlib.}`
(45 вхождений): Nimedia грузит DLL по имени, а не линкует их статически. Это осознанно:
отсутствие `vulkan-1.dll` или `d3dcompiler_47.dll` должно давать понятную ошибку
времени выполнения, а не отказ загрузки процесса. `{.stdcall.}` встречается 304 раза —
в импортах и в proc-типах COM-методов (одна декларация может упоминать его дважды:
в типе и в обёртке).

---

## 2. Что есть в Convulsions 0.30 (проверено)

Работает и покрывает потребности порта:

* `{.profile: system.}`, C11, один C-файл на модуль, инкрементальная сборка;
* `{.threads: threads.}` — `core/threads/thread` (`start`/`join`/`detach`/`sleepMs`/`selfId`)
  и `core/threads/sync` (`Mutex`, `CondVar`, `Once`, `Semaphore`); fiber-модули в threads
  закрыты (`E-THREADS-CONFLICT`);
* `cvn build --lib` — DLL/so, `main` не нужен, корни кодогенерации — экспорты (`*`)
  входного модуля; `--extra-c` подмешивает C в ту же линковку; сборка проверена
  (пример `examples/threads_dll` → `plugin-dll-ok`, и отдельный опыт: DLL собралась,
  `cvn_m_lib_doubleIt` виден снаружи, вызов из C-хоста вернул `tag=0 ok=42`);
* FFI: `importc` + `header` + `cdecl` + `link`, `var T` → `T*` (out-параметры),
  `pointer`, `ptr T`, `toCString`/`fromCString`, `nullPointer`/`isNull`,
  `ptrCast[T](p)`, `ptrOffset(p, i)`, `ptrAt[T](p, i)`, `ptrSet[T](p, i, v)`,
  `memByte`/`memSetByte`/`memCopy`/`memFill`, `sizeof`/`alignof`/`offsetof`;
* `!T`, `try`, `catch:`, регион `try:`/`catch:`, `{.propagate.}`, `defer`/`errdefer`;
* `float32` (C `float`) и `array[N, T]` — value-тип с раскладкой C-массива
  (`sizeof`/`offsetof` совпадают), литералы `[..]`, `a[i]`, `a.len`, `for x in a`,
  вложенность, `const`-массивы, `array[Enum, T]`; детали и ограничения — §4 P0-1/P0-2;
* function values (`proc(...)`) любых сигнатур, включая `!T`/`void`, поля-`vtable`,
  вызов по указателю `cast[Fn](p)`, callbacks; `cast[T]` — побитовая
  реинтерпретация равных размеров (в т.ч. object↔array для union-ов) — §4 P0-3/P0-4;
* `Seq[T]`, `Slice[T]`, `Buffer`, `Table[K,V]` (в т.ч. `Table[pointer, T]`), `Option[T]`;
* дженерики (мономорфные), `when defined(...)`, `--define`, `--target-os`;
* аллокаторы (`cAllocator` потокобезопасен; `arena`/`fixed`/`stack` — нет),
  `{.destructor.}`, рекурсивный `destroy()` для `Seq`/`object`/`Table`;
* `core/atomic`; `core/panic` (`recover`); `core/fs`, `core/file`, `core/time`, `core/fmt`,
  `core/string`, `core/regex`, `core/json`, `core/log`, `core/mime`, `core/query`,
  `core/html`, `core/base64`, `core/crypto`, `core/random`.

Проверенные рабочие рецепты для FFI (важно для плана):

* **struct-ы объявляются в .conv как обычные `object`** (не `{.importc.}`), поля — в
  порядке C; `sizeof`/`offsetof`/`a.create(T)` работают, `-Wno-incompatible-pointer-types`
  в драйвере снимает несовпадение имён типов;
* **C-прототипы — своим заголовком** (`{.header: "<nimedia_ffi.h>".}`, `--cflags=-I...`);
  тогда C-функция принимает `void*` и работает с нашим layout. Сквозная проверка
  (struct + заголовок + `--extra-c`) собралась и выполнилась успешно;
* `{.link: "name".}` даёт `-lname`; импорт-библиотеки mingw для `d3d11`, `dxgi`, `gdi32`,
  `user32`, `ole32` есть;
* `math.h` подключается через `header` без `-lm` (`sqrt`, `cos`, `sin` работают).

---

## 3. Матрица соответствия: что нужно Nimedia и что есть в языке

Легенда: **да** — работает (проверено), **нет** — отсутствует, **обход** — заменяется
без правки языка, **P0/P1/P2** — требует доработки языка (см. §4).

| Потребность Nimedia | Convulsions 0.30 | Решение |
|---|---|---|
| `float32` (вершины, униформы, структуры API) | **да** (`float`, литералы в ожидаемом типе) | P0-1 реализован |
| `array[N, T]`, `array[Enum, T]` | **да** (value-тип, C-раскладка `T[N]`; enum-индекс — ординалы 0..N-1) | P0-2 реализован |
| Вызов функции по указателю (`cast[Fn](p)`) | **да** (proc-значения любых сигнатур; вызов из переменной/поля/массива/`cast`) | P0-3 реализован |
| `cast[T](x)` — reinterpret | **да** (побитовая реинтерпретация равных размеров; объекты — `_Static_assert`) | P0-4 реализован |
| `addr x` / `&lvalue` | **да** (`addr`/`unsafeAddr` на lvalue → `ptr T`; `cast[ptr T](addr …)`; `ptr`→`pointer` неявно) | P0-5 реализован |
| `importc` без `header` | **нет** (codegen не печатает прототип → `-Werror`) | **P0-6** |
| `{.dynlib: "...".}` | **нет** | **P1-1** (или LoadLibrary + P0-3) |
| `{.stdcall.}` | **нет** | **P1-2** (на x64 не нужен) |
| `ref object of` + `method` | **нет** (`E-PARSE`) | **обход** — явная vtable или `case` |
| GC/`ref`-владение | **нет** | **обход** — аллокатор + `ptr` + `destroy` |
| исключения `raise`/`except` | **нет** | **обход** — `!T` и коды |
| `set[TextureUsage]` | **нет** | **обход** — `distinct uint32` + флаги; или **P2-1** |
| `tuple[a, b: int]` | **нет** | **обход** — свой `object` |
| `enum` со строковыми значениями | **нет** | **обход** — `proc name(k: ApiKind): string` |
| `varargs` / `openArray[T]` | **нет** | **обход** — `Seq[T]`/`Slice[T]` |
| перегрузка операторов (`` `+` ``) | **нет** (`$` и `` ` `` — лекс. ошибка) | **обход** — `addV3(a, b)`; или **P2-2** |
| `result` | **нет** | **обход** — `return` / локальная переменная |
| `$x` для float/enum | **нет** | **обход** — `core/fmt` + ручной формат; или **P1-5** |
| модульные `let`/`var` | **нет** (только `const`) | **обход** — контекст-структура, явная передача |
| `p[i]`, `s[i]`, `s[^1]` | **нет** | **обход** — `ptrOffset(p,i)[]`, `Slice.at(i)`, `bytes()` |
| `null`/`nil` | **нет** | нулевая инициализация, `nullPointer()` |
| замыкания | **нет** | не нужны в threads |
| `ptr T` → `pointer` | только в аргументах вызова | **обход** — поля типизировать `ptr T`, а не `pointer`; `ptrCast` требует `pointer` |
| `a.create(T)` | только для `object` (не для `{.importc.}`, не для scalar) | **обход** — свои `object`; **P1-3** |
| `offsetof` | только для своих `object` (не `{.importc.}`) | **обход** — свои `object` |
| `sizeof` | работает и для `{.importc.}` | — |
| `f().field` (поле результата вызова) | **E-INTERNAL** «не является lvalue» | **P1-4** (баг), обход — промежуточная `let` |
| `proc f(): void` + `return` | **нет** (E-MISSING-RETURN) | обход — `discard 0`/пустое тело |
| `!T`, `try`, `catch:` | **да** | — |
| `Seq`, `Slice`, `Buffer`, `Table`, `Option` | **да** | — |
| `Mutex`, `CondVar`, `Once`, `Semaphore`, потоки | **да** | — |
| `--lib` (DLL/so), `--extra-c` | **да**, только threads | — |
| `when defined(...)`, `--define` | **да** (`--define=d3d11` проверен) | — |

---

## 4. Чего не хватает в Convulsions: что доработать

Приоритеты: **P0** — без этого порт невозможен (или превращается в C-проект);
**P1** — нужно для качества и ABI; **P2** — эргономика, обходится.

Оценки — для инженера, знающего `src/cvnc` (sema/lower/cgen). Тесты — в `tests/`,
пробы из приложения A можно взять как e2e-набор «язык готов».

### P0-1. `float32` — 1–2 дня

**Статус: реализовано.** `float32` — builtin-тип (`tyFloat` с `floatBits = 32`),
C-тип `float`; вещественный литерал принимает ожидаемый `float32` (поле,
аргумент, `let`/`return`, элемент массива, операнд арифметики); явные
`float32(x)`/`float64(x)`; `distinct`/`Seq[float32]` работают. Тесты:
`tests/fixtures/types_float32.conv`. Ограничение: суффикса `1.0f` и
float-формата в `core/fmt` нет (P1-5).

**Зачем:** вершины (stride/offset), униформы std140/HLSL cbuffer, `D3D11_*`,
`Vk*`, GL-структуры. `float64` в структуре драйвера сдвигает все поля и даёт мусор
без единой ошибки — самый дорогой класс багов.

**Что менять:**

* `src/cvnc/sema.nim:149` — зарегистрировать `result["float32"] = floatType(32)`;
* `src/cvnc/cgen.nim:68` — `of tyFloat: (if t.floatBits == 32: "float" else: "double")`
  (сейчас всегда `double`; `types.nim` уже хранит `floatBits` и `floatType(bits)` есть);
* литералы: `sema.nim:1018` (`ckFloat` → `builtins["float64"]`) — добавить правило
  «литерал в ожидаемом `float32`»; `sema.nim:834`, `2265`; суффикс `1.0f`/`'f32`;
* арифметика/сравнения: правило «только одинаковый тип» уже есть — `float32` попадёт
  в него автоматически; проверить `float32(x)`/`float64(x)` (приведение — уже общее);
* `sizeof`/`alignof`/`offsetof` — работают через C-компилятор, дополнительно ничего;
* `core/fmt` — не обязательно на первом шаге (Nimedia печатает float редко).

**Готово, когда:** структура `{ float32, int32, float32 }` имеет `sizeof == 12`;
проба №1 приложения A проходит, а структуры D3D11 совпадают по `sizeof` с C
(`static_assert` в C-шиме).

### P0-2. `array[N, T]` — 3–5 дней

**Статус: реализовано.** `array[N, T]` — value-тип; C-представление —
`struct { T data[N]; }` (sizeof/alignof/offsetof совпадают с C-массивом).
Есть: литерал `[a, b, c]` (точная длина), `a[i]` (чтение/запись),
`a.len`, `for x in a`, `sizeof/alignof/offsetof`, вложенность, алиас
`type M = array[...]`, массив как поле/параметр/возврат, `var`-параметр,
`array[Enum, T]` (ординалы 0..N-1), `const A = [...]`. Тесты:
`tests/fixtures/array_basic.conv`, `array_enum.conv`, `array_edge.conv` +
негативы `array_*`. Ограничения: нет срезов и runtime-bounds-check,
`destroy(arrayValue)`,
автоуничтожения массивов-локальных; `var x: T` без инициализации — открытый
пункт. Передача массива в C как `T*` теперь возможна: `addr a[i]` (P0-5).

**Зачем:** `GUID.Data4: array[8,uint8]`, `D3D11_RASTERIZER_DESC`, `VkPhysicalDeviceProperties`
(`array[256,char]`, `array[504,uint8]`), `array[LiveObjKind,int]`, `array[2, Desc]`,
`array[4, array[4, float32]]` у `Mat4`.

**Что менять:**

* `parser.nim` — тип `array[<expr>, <type>]`, `N` — константное выражение;
* `ast.nim`/`types.nim` — новый kind типа (или `tyArray {len, elem}`); `cgen` — `T name[N]`;
* выражения: литерал `[a, b, c]`, индексация `a[i]` (см. P1-6), `for x in a`,
  `a.len`, `sizeof`/`offsetof`; вложенность; `const`-массивы (`const SupportedSamples = [1,2,4,8,16]`).

**Готово, когда:** `type P = object` с полем `m: array[4, array[4, uint8]]` даёт
`sizeof == 16` и `offsetof(P, m) == 0`; `array[Enum, int]` индексируется членом enum;
литералы и `for` работают.

### P0-3. Function values произвольной сигнатуры + вызов по указателю — 4–6 дней

**Статус: реализовано.** `proc(...)` — C function pointer на top-level
non-generic процедуру любой сигнатуры (`void`, примитивы, `pointer`, `ptr T`,
объекты/массивы по значению, `!T`/`!void`), включая `importc`-процедуры.
Значение получают из имени процедуры, поля/массива и из `pointer` через
`cast[Fn](p)`; вызов — `f(args)`, `vt.op(args)`, `p.op(args)` (поле
`ptr`-объекта), `fns[i](args)`, результат `cast[Fn](...)`. Есть `isNull(f)`,
`f == nullPointer()`, `f == g`; `!T`-возврат работает с `try`/`catch:`.
Callbacks из C в Convulsions — передачей proc-значения в C-параметр proc-типа
(без замыканий, контекст — явный `pointer`). Тесты: `tests/fixtures/proc_values.conv`,
`ffi_procptr.conv` (+ C-шим). Ограничения: нет замыканий/generic proc values,
`{.stdcall.}`/`{.dynlib.}` (x64 — одно соглашение).

**Зачем:** это единственный способ позвать COM-метод Direct3D 11 (vtable), функцию
OpenGL из `wglGetProcAddress` и функцию Vulkan из `vkGetInstanceProcAddr`.
Сейчас разрешено ровно `proc(...): !void`, поэтому через указатель нельзя вызвать
даже `GetTickCount`.

**Что менять:**

* `sema.nim` — снять ограничение «function values только `!void`»: тип-значение
  `proc(...): T`, в т.ч. `ptr`-возврат, `void`, примитивы, `pointer`, структуры по значению;
* `lower.nim`/`cgen.nim` — вызов значения: `(*f)(args)`; `isNull(f)`; `f == nullPointer()`;
* поля объектов такого типа (vtable-структуры, `VkApi`);
* `cast[Fn](p)` (совместно с P0-4) — единственный способ получить значение из `pointer`;
* соглашение о вызовах: на x64 Windows оно одно, поэтому `{.stdcall.}` не обязателен,
  но парсер должен (P1-2) его принимать и игнорировать.

**Готово, когда:** собирается и работает `type Fn = proc(x: int32): int32`,
получение значения из указателя (`cast[Fn](...)`) и вызов; собирается и работает
«vtable»: `ptrAt[pointer](self, 0)` → индекс → вызов; проба №18 приложения A проходит.

### P0-4. `cast[T](x)` — 1–2 дня

**Статус: реализовано.** `cast[T](x)` — **побитовая реинтерпретация** при
совпадении размеров: скаляры/указатели/`proc`/enum/distinct, объекты и
массивы равного размера (union-стиль). Где размер известен статически —
`E-CAST-SIZE`; для объектов/`importc`-типов равенство проверяет
`_Static_assert` в сгенерированном C. Числовое преобразование значения
остаётся `T(x)` (важно: `cast[float32](uint32)` сохраняет биты, а не значение).
Тесты: `tests/fixtures/cast_basic.conv`, негативы `cast_*`. Ограничения:
`cast[void]`/`cast[!T]` запрещены. `cast[T](addr x)` работает — P0-5 реализован.

**Зачем:** 173 места в Nimedia: `cast[pointer](x)`, `cast[ptr D3D11_MESSAGE](addr buffer[0])`,
`cast[int](p)` (проверка «мусорных» адресов GL), `cast[uint32](hr)`, union-ы
(`VkClearValue`: цвет `float32[4]` и `depthStencil`).

**Что менять (как сделано):** узел `cast[T](x)` (`ast.nim`/`parser.nim`),
`sema.nim` — проверка размеров (известные — `E-CAST-SIZE`), `lower.nim` —
`hiReinterpret`, `cgen` — `_Static_assert(sizeof(src) == sizeof(dst))` +
`memset`/`memcpy` (побитовая реинтерпретация; C-каст `(T)(x)` не используется,
т.к. для float↔int он даёт преобразование значения, а не биты).
Отдельно: `cast[T](addr lvalue)` работает с P0-5.

**Готово, когда:** `cast[pointer]`, `cast[uint32](int32)`, `cast[float32](uint32)`,
`cast[ptr T](p)` и обратно.

### P0-5. `addr x` / `ptr T` от lvalue — 2–3 дня

**Статус: реализовано.** `addr x` даёт `ptr T` и работает для переменной, поля
объекта/`ptr`-объекта, элемента массива и `p[]`; `unsafeAddr` — то же без проверки
изменяемости. Адрес временного значения и константы — `E-NOT-ADDRESSABLE`, адрес
`let`/value-параметра — `E-IMMUTABLE`. `cast[ptr T](addr …)` работает (P0-4).
Вторая часть пункта закрыта: `ptr T` → `pointer` расширяется неявно не только в
аргументах вызова, но и в инициализации `let`/`var`, присваивании, `return` и
инициализации поля объекта; обратное по-прежнему только `ptrCast`/`cast`.
Тесты: `tests/fixtures/addr_basic.conv`, негативы `addr_temporary/addr_const/
addr_immutable/addr_pure`. Ограничения (в `docs/LANGUAGE.md` §13): время жизни
адреса не проверяется, `addr` запрещён в `{.pure.}` (адрес — доступ к памяти).

**Зачем:** 303 места: `addr device`, `addr context`, `unsafeAddr v`, `addr buffer[0]`,
`addr verts[0]` (передача данных в `newBuffer`), `addr counters` (psapi), поля структур
в COM-вызовах.

**Что менять (как сделано):** `ast.nim`/`parser.nim` — узел `nkAddr`
(`addr`/`unsafeAddr`); `sema.nim` — `ptrTo(T)` + проверки адресуемости/изменяемости/
константы; `lower.nim` — `lowerAddr` (готовые `hiAddrSlot`/`hiPathAddr`/`hiElemAddr`,
cgen уже печатает `&`); `sameOrCoerce` в init/assign/return/поле для `ptr`→`pointer`.
`unsafeAddr` поддержан как синоним (снимает только проверку изменяемости).

**Готово, когда:** `var d: Desc; take(addr d)`; `newBuffer(..., addr verts[0])`;
`cast[ptr Msg](addr buffer[0])` — все три формы покрыты `addr_basic.conv`.

### P0-6. Прототип для `importc` без `header` — 0,5–1 день

**Зачем:** сейчас `importc` без `header` даёт в сгенерированном C вызов без
объявления; gcc выдаёт `implicit declaration`, а драйвер собирает с `-Werror`
(`driver.nim:342`) → `E-CC-FAILED` с невнятным сообщением. Для D3D11/GL/Vulkan
тащить `windows.h`/`vulkan.h`/`gl.h` в `cvn_types.h` нельзя: конфликты типов и
макросы. Nimedia обходит это `{.dynlib.}`, которого у нас нет.

**Что менять:** `cgen.nim` — печатать `extern`-прототип для каждого `importc`-символа
(в заголовок модуля или отдельный `cvn_ffi.h`), либо новая прагма `{.proto.}`/флаг
`--emit-ffi-prototypes`. Дополнительно: внятная диагностика (`E-FFI-NO-PROTO`) вместо
падения gcc.

**Готово, когда:** проба №32 приложения A (свой `object` + `importc` без `header`)
собирается без заголовка.

### P1-1. `{.dynlib: "<dll>".}` — 1–2 дня

Нужен, если не делать C-шим: D3D11 и GL хотят грузить DLL по имени и по факту
наличия (Nimedia: `d3dcompiler_47.dll` нет в некоторых сборках; `vulkan-1.dll`
может отсутствовать — это должно давать `error.Invalid`, а не сбой загрузки).

Реализация: на старте `LoadLibraryA` + `GetProcAddress` в таблицу, вызов через
P0-3. На POSIX — `dlopen`/`dlsym`. Пока не сделано — `{.link.}` (статический импорт)
плюс `LoadLibrary`/`GetProcAddress` через `importc` и вызов по указателю (P0-3).

### P1-2. `{.stdcall.}` и прочие прагмы вызова — 0,5 дня

`parser.nim`/`sema.nim`: принимать и игнорировать на x64 (одно соглашение);
на 32-битных целях — `__stdcall`. Иначе любой перенос строки из Nimedia — синтаксическая
ошибка.

### P1-3. `a.create(T)` для `{.importc.}`-типов и `offsetof`/`alignof` для них — 1–2 дня

Сейчас `create` требует «object с полями» своего модуля. Для чужих типов (если решим
не переобъявлять структуры, а брать из `windows.h`) это блокер. Минимум: разрешить
`create` для любого object-типа, у которого известен размер (у `{.importc.}` он есть —
`sizeof` работает).

### P1-4. Поле результата вызова (`f().x`) — 0,5–1 день (баг)

`xs.get(0).a` даёт `error[E-INTERNAL]: выражение не является lvalue: nkCall` —
внутренняя ошибка компилятора на корректной программе. Обход — промежуточная `let`,
но это ~десятки мест в порте и плохая диагностика. Нужно: разрешить выбор поля у
rvalue (временное значение) либо внятный `E-...` с рецептом.

### P1-5. Форматирование `float`/`enum` (`$x` или `formatFloat`) — 1 день

Nimedia печатает `$color.r`, `$b.api`, `apiVersion` в логи и отчёты. В Convulsions нет
ни `$`, ни float-формата в `core/fmt` (только целые). Достаточно `formatFloat(a, v, prec)`
+ `floatToStr` в `core/fmt` и `apiName()`/`errorName()` в порте (обход без языка).

### P1-6. Индексация `a[i]` — входит в P0-2 / P2

Для `array` обязательна. Для `Seq`/`string`/`Slice` — не обязательна (`get`/`at`/`ptrAt`),
но в исходниках Nimedia сотни конструкций с `[...]` (≈480 вхождений, вместе с типовыми
`array[...]`/`seq[...]`); при порте это механическая замена на `get(i)`/`at(i)`.
Если делать — `sema.nim` + `cgen` для `Seq`/`Slice`/`string`/`array` и `p[i]` для `ptr`.

### P2-1. `set[Enum]` — 1–2 дня

Два места (`TextureUsage`), заменяется на `distinct uint32` + `hasUsage(u, tuSampled)`,
`usageIn(u, tuSampled)`. Если хочется сохранить API один-в-один — `set[Ordinal]`
32/64-битным битсетом.

### P2-2. Перегрузка операторов — 2–3 дня

`math.nim` — 15 операторов. Без языка: `addV3`/`scaleV3`/`mulMat4` (в порте это
приемлемо, Nimedia-математика — 200 строк). С языком — приятнее и короче.

### P2-3. Модульные `var`/`let` — 1–2 дня

Сейчас верхний уровень модуля — только прагмы/импорты/`type`/`proc`/`const`. Для
графической библиотеки глобальное состояние не нужно (устройство создаёт приложение),
но для отладочных реестров (счётчики `MemoryStats` по умолчанию) удобно. Обход —
поле в `DeviceImpl`.

### P2-4. `varargs` / `openArray` / `tuple` / `result` — 3–4 дня все вместе

`uniformLayout(varargs[string])`, `submit(openArray[CommandBuffer])`,
`processMemory(): tuple[...]`, `result.m[i][j]` в математике. Всё заменяется явно
(`Slice[T]`, `Seq[T]`, объекты, `return`), вреда для API нет — только шум при переносе.

### Сводка по доработкам

| № | Пункт | Приоритет | Оценка | Блокирует |
|---|---|---|---|---|
| P0-1 | `float32` — **реализовано** | P0 | 1–2 д | все бэкенды, вершины, униформы |
| P0-2 | `array[N,T]` — **реализовано** | P0 | 3–5 д | FFI-структуры, `Mat4`, `array[enum,int]` |
| P0-3 | Function values + вызов по указателю — **реализовано** | P0 | 4–6 д | D3D11, OpenGL, Vulkan |
| P0-4 | `cast[T]` — **реализовано** | P0 | 1–2 д | COM, union, байты |
| P0-5 | `addr` + `ptr`↔`pointer` — **реализовано** | P0 | 2–3 д | out-параметры, структуры |
| P0-6 | Прототипы `importc` | P0 | 0,5–1 д | весь FFI без `windows.h` |
| P1-1 | `{.dynlib.}` | P1 | 1–2 д | загрузка GL/VK/D3DCompile |
| P1-2 | `{.stdcall.}` | P1 | 0,5 д | перенос строк как есть |
| P1-3 | `create`/`offsetof` для importc-типов | P1 | 1–2 д | альтернативный FFI-стиль |
| P1-4 | `f().field` (E-INTERNAL) | P1 | 0,5–1 д | эргономика, диагностика |
| P1-5 | формат float/enum | P1 | 1 д | логи, отчёты |
| P2-1 | `set[Enum]` | P2 | 1–2 д | API 1:1 |
| P2-2 | перегрузка операторов | P2 | 2–3 д | `math.conv` |
| P2-3 | модульные `var` | P2 | 1–2 д | отладочные реестры |
| P2-4 | varargs/openArray/tuple/result | P2 | 3–4 д | сигнатуры 1:1 |
| | **P0 итого** | | **12–19 д** | |
| | **P1 итого** | | **4–7 д** | |

---

## 5. Архитектура порта

### 5.1. Замена наследования и `method`

`BackendDevice` (`ref object of RootObj`) + 24 `method` → **таблица указателей на
функции** (после P0-3) либо **`case` по `ApiKind`** (если P0-3 не делается).

Целевой вариант (после P0-3):

```conv
{.profile: system.}
{.threads: threads.}

type
  Backend* = object          # бывший BackendDevice
    api: ApiKind
    info: DeviceInfo
    width: int32
    height: int32
    impl: pointer            # D3DBackend / GlBackend / VkBackend

  BackendVt* = object
    api: ApiKind
    resize: proc (b: ptr Backend; w: int32; h: int32): !void
    beginFrame: proc (b: ptr Backend): !Texture
    frameDepth: proc (b: ptr Backend): !Texture
    endFrame: proc (b: ptr Backend; present: PresentParams): !void
    createBuffer: proc (b: ptr Backend; buffer: ptr Buffer; data: pointer;
                        size: int; usage: BufferUsage): !pointer
    execute: proc (b: ptr Backend; cmd: ptr Command): !void
    shutdown: proc (b: ptr Backend): !void
    # ... остальные 12 операций
```

Резервный вариант (без P0-3): `proc dispatch(b: ptr Backend, cmd: ptr Command): !void`
с `case b.api: of akD3D11: ... of akOpenGL: ...` — одна ветка на команду, ровно та же
цена, что виртуальный вызов в Nim.

Важно: в Nimedia каждый бэкенд ещё и `RootRef`-наследник для `impl` ресурсов
(`D3DBuffer`, `GlTexture`, ...). В порте это просто свои `object` на своём типе
(`D3DBuffer`, `GlBuffer`), а в `Buffer.impl` лежит `pointer` (или `ptr D3DBuffer`).
Приведение — `ptrCast`/`cast`.

### 5.2. Владение и время жизни

| Nimedia | Convulsions |
|---|---|
| `ref object` + GC | `a.create(T)` / `a.free(p)`; владелец — `Device` |
| `device.impl: RootRef` | `device.impl: pointer` (или `ptr Impl`) |
| `seq[RootRef]` в `newPipeline` | `Seq[pointer]` или `Slice[pointer]` на стеке |
| утечка = забытый `destroy` | `defer: ...destroy()` / `defer: a.free(p)`; debug-аллокатор + `--leak-check=fail` |
| `destroy` идемпотентен | `{.destructor.}` с обнулением полей (как `Db`/`Statement` в `core/sqlite`) |

Правило порта: **каждый ресурс (буфер, текстура, шейдер, пайплайн, сэмплер) —
свой `object` с полем `device: ptr Device` + `ptr` на объект API**, а не «голый
`pointer` в хендлере». Так `destroy(res)` может проверить `isNull(res.device)` и
быть идемпотентным, как в Nim.

### 5.3. Ошибки: `raise` → `!T`

118 `raise`-сайтов. Все три бэкенда бросают `GraphicsError` с текстом. В порте:

* внутренний слой — `!T`, все сообщения собираются через `core/fmt`+`concat`, и, поскольку
  в языке нет «текста в ошибке», **диагностика живёт в логе** (`core/log`), а `!T`
  возвращает код;
* коды: `error.Invalid` (проверка аргументов, как `newBuffer: нулевой размер`),
  `error.Io` (отказ драйвера/`HRESULT`/`VkResult`), `error.OutOfMemory` (аллокатор),
  `panic(...)` (нарушение инварианта, которого не должно быть);
* на границе DLL — `int32` код (`cvn_error.code`) + `cvn_rt_report_error`, как в
  `examples/threads_dll/bridge.c`;
* текст ошибки: `panic`/`error` не носят строку — значит на границе ABI отдаём код,
  а текст пишем в лог/stderr. Это отличие от Nimedia (там строка была в исключении)
  и его надо отразить в README порта.

### 5.4. Строки и срезы

* `string` (40 байт, владеющая) — для имён устройств, логов, `ShaderCode.source`;
* `Slice[byte]` — для `binary`-данных без копий (бывшие `ptr char`+`len`):
  вершины, индексы, `data` текстур;
* `Buffer` — там, где нужен владеющий байтовый буфер;
* `cstring`/`toCString` — только на время C-вызова (`toCString` zero-copy).

`UniformEntry.data: seq[float32]` → `Seq[float32]` (после P0-1) или `Slice[byte]`;
`packUniforms` возвращает `Seq[byte]` (владеющий), как сейчас.

### 5.5. CommandBuffer и threads

`Command` — плоский `object` (как сейчас), `CommandBuffer.commands: Seq[Command]`.
**Важно:** `Seq[Command]` при `add` делает поверхностную копию; если `Command` будет
владеть `Seq[byte]` (униформа), копия начнёт делить backing и `destroy()` дважды
освободит память (в языке это описано в §13 LANGUAGE.md). Решение: `Command` хранит
`uniform: Slice[byte]` + владелец в `CommandBuffer.uniforms: Seq[Buffer]`, либо
`uniform` копируется один раз в арену командного буфера.

Многопоточность — ровно как в Nimedia, но без планировщика:

* `Device.execLock: Mutex` (`mutexNew`/`mutexLock`/`mutexUnlock`) — один замок на
  устройство, `submit` держит его на всё исполнение;
* каждый поток пишет свой `CommandBuffer` (никаких замков при записи);
* `start(a, worker, ctxPtr, 0)` + `join` для вспомогательных потоков; `ctx` —
  `ptr` на структуру работы, внутри `ptrCast[T](ctx)`;
* нет TLS API → «контекст текущего потока» передаётся явно (D3D11-контекст держим
  в `Device`, как и в Nimedia — там тоже один context на устройство).

### 5.6. FFI-слой: что в .conv, что в C

Два варианта, выбор зависит от того, делаем ли P0-3/P0-5.

**Вариант A (после P0-3/P0-5): всё в .conv.**

* структуры API — свои `object` в `nimedia/ffi/d3d11.conv` (поле в поле, порядок C,
  `sizeof` сверяется через `static_assert` в C-шиме);
* COM-вызов — `comSlot(self, index)` + вызов через proc-тип значения;
* загрузчики GL/VK — `GetProcAddress` + `cast[Fn](p)` в таблицу.

**Вариант B (без P0-3): FFI-слой целиком в C.**

* `c/nimedia_ffi_d3d11.c`: `nm_d3d_create_device(void**, ...)`, `nm_d3d_ctx_draw(...)`,
  ... — по одной обёртке на используемый COM-метод (в `d3d_core.nim` 101 proc-тип,
  из них 43 — D2D/DWrite/WIC и бэкенду не нужны; реально зовутся 82 хелпера);
* `c/nimedia_ffi_gl.c`: загрузка + типизированные обёртки `nm_gl_draw_arrays(...)`;
* `c/nimedia_ffi_vk.c`: то же для Vulkan;
* `.conv` объявляет `proc nm_...(...)` через `{.importc, cdecl.}` и свой заголовок
  `nimedia_ffi.h` (`--cflags=-Isrc/c`, `--extra-c=...`).

Цена варианта B: ~1,5–2 тыс. строк C, но порт остаётся честным: вся логика кадра,
ресурсов, состояний, скейлинга, валидации, пайплайнов — в .conv, а C-шим — только
переходник по ABI, как `bridge.c` в примере.

### 5.7. Выбор бэкенда при компиляции

Как в Nimedia — `when defined(...)`, но конфиг-файла (`nim.cfg`) нет: флаги в
build-скрипте.

```text
cvn build src/nimedia.conv --lib -o build/nimedia.dll ^
  --define=d3d11 --cflags="-Isrc/c" --extra-c=src/c/nimedia_ffi_d3d11.c
```

`when defined(d3d11)` вместе с `--define=d3d11` проверено; `vulkan`/`opengl` — та же
механика. Значение по умолчанию (`d3d11` на Windows) выставляем в `build.ps1`/`build.sh`.

---

## 6. План по этапам

Оценки — человеко-дни одного инженера, знающего предметную область. «Готово, когда» —
критерий приёмки этапа.

### M0. Каркас порта и инфраструктура — 3–4 д

* Репозиторий/каталог `Graphics/NimediaCvn/` (или ветка в Nimedia): `src/`, `c/`,
  `shaders/`, `tests/`, `build.ps1`, `build.sh`.
* Точка входа `src/nimedia.conv` (реэкспорт), `src/nimedia/types.conv`.
* Скрипт сборки: `--lib`, `--define`, `--cflags`, `--extra-c`, `--leak-check=fail`.
* Smoke: пустая DLL с одним экспортом + C-хост (`LoadLibrary`/`GetProcAddress`/
  `cvn_rt_init`) → «hello from cvn» — как `examples/threads_dll`.
* **Готово:** `build.ps1` собирает `nimedia.dll`, хост печатает версию и вызывает
  `nm_version()`.

### M1. Доработка языка (P0) — 12–19 д

* P0-1…P0-6 в порядке: P0-1 (float32) → P0-2 (array) → P0-4 (cast) → P0-5 (addr) →
  P0-3 (fn values) → P0-6 (прототипы).
* На каждый пункт — unit-тест в `Langs/Convulsions/tests/` + строка в `LANGUAGE.md`
  §3/§13/§14 и в `THREAD_PLAN`/`FFI`-документе.
* Пробы приложения A добавляются как e2e («язык готов к графике»).
* **Готово:** все P0-пробы компилируются и выполняются; `nimble test` зелёный;
  `--dump-ast`/`--emit-c` показывают ожидаемый C.

### M2. Типы и математика — 4–6 д

* `types.conv`: `ApiKind`, `PresentMode`, `TextureFormat`, `TextureUsage` (флаги),
  `VertexFormat/Step/Attribute/Layout`, `PrimitiveTopology`, `CullMode`, `FrontFace`,
  `CompareOp`, `StencilOp/FaceState/State`, `BlendMode`, `FilterMode`, `AddressMode`,
  `SamplerDesc`, `TextureDesc`, `ShaderStage`, `DeviceInfo`, `PipelineDesc`,
  `CommandKind`, `Command`, `BufferKind/Usage`, `Device/Buffer/Texture/Sampler/
  Shader/Pipeline/CommandBuffer`, `MemoryStats`, `VideoMemoryInfo`.
* `math.conv`: `Vec2/3/4`, `Mat4` (column-major, `array[4, array[4, float32]]`),
  `Quat`, `lookAt`, `perspective`, `orthographic`, `rotation`, `transpose`,
  `normalize`, `dot`, `cross`. Вместо операторов — `addV3`, `subV3`, `mulV3S`,
  `mulMat4`, `mulMat4V4` (или P2-2, если делаем).
* `defaultDeviceOptions`, `defaultSamplerDesc`, `defaultClearValue`, `normalizeSamples`,
  `formatBytes`, `isDepthFormat`, `hasStencil`, `rgba`, `colorString`.
* `when defined(windows)` + `psapi` через `importc` (`GetProcessMemoryInfo`),
  `processMemoryBytes` (обход `tuple` → свой `object ProcessMemory`).
* **Готово:** `tests/types_test.conv` проверяет `sizeof`/`offsetof` публичных типов;
  `math_test` сравнивает с эталонными значениями (те же числа, что Nimedia).

### M3. Контракт бэкенда, команды, API — 6–8 д

* `backend.conv`: `Backend`, `BackendVt`, `ShaderCode`, `PresentParams`,
  `describe`, `MemoryStats`-аккумулятор.
* `commands.conv`: `newCommandBuffer`, `clear`, `beginPass`, `resolve`, `endPass`,
  `setViewport`, `setScissor`/`resetScissor`, `bindPipeline`, `bindVertexBuffer`,
  `bindIndexBuffer`, `setUniform`, `setTexture`, `draw`, `drawIndexed`, `submit`
  (один и на `Slice[CommandBuffer]`).
* `api.conv`: `newDevice`, `close`, `resize`, `memoryStats`, `videoMemory`,
  `beginFrame`, `endFrame`, `newBuffer/updateBuffer`, `newTexture/updateTexture/
  readTexture`, `newSampler`, `newShader`/`newVertexShader`/..., `newPipeline`,
  `destroy`, `uniformLayout`, `packUniforms`, `f1..f4`, `m4`.
* Валидация (`requireDevice`, `checkSameDevice`, проверки `newPipeline`) — переносится
  один-в-один, 1:1 по тексту ошибок (для тестов паритета).
* **Готово:** собирается «нулевой» бэкенд-заглушка (`case`-диспетчер), проходят
  тесты валидации (те же коды ошибок на те же неправильные входы).

### M4. Direct3D 11 (первый вертикальный срез) — 12–18 д

* `ffi/d3d11.conv` + (при варианте B) `c/nimedia_ffi_d3d11.c`: `GUID`, `DXGI_*`,
  `D3D11_*`, COM-слоты; `D3D11CreateDevice`, `CreateDXGIFactory1`, `D3DCompile`,
  `QueryVideoMemoryInfo`, `D3DBlobGetBufferPointer/Size`.
  **Объём меньше, чем кажется:** из 101 proc-типа в `d3d_core.nim` 43 — D2D/DWrite/WIC,
  и бэкенд их не вызывает вовсе (`d2d1`, `dwrite`, `wic` в
  `gfx/backends/d3d11/backend.nim` не встречаются). В порт идут ~58 типов и 82
  хелпера, которые бэкенд реально зовёт.
* `backends/d3d11.conv`: устройство+swapchain (`FLIP_DISCARD`!), resize, RTV/DSV,
  `beginFrame`/`endFrame`, буферы (static/dynamic, `Map(DISCARD)` для cbuffer),
  текстуры (SRV/RTV/DSV), сэмплеры, шейдеры (HLSL через `d3dcompiler_47`), пайплайн
  (rasterizer/depth-stencil/blend/input layout), `execute` всех 12 команд,
  MSAA + `ResolveSubresource`, `readTexture` (staging + `Map`), учёт `MemoryStats`
  и `ReportLiveDeviceObjects`, имена объектов (`SetPrivateData`).
* Грабли Nimedia (README §«Грабли») переносятся в комментарии порта: номера
  COM-слотов (16/17 для hull/domain и 60/64 у контекста), `32+N` для патчей,
  `HSSetConstantBuffers`/`DSSetConstantBuffers`, `storeOp = STORE` (Vulkan),
  выравнивание UBO (256 у NVIDIA), `FLIP_DISCARD` вместо `SEQUENTIAL`.
* **Готово:** пример `triangle`/`cube` рисует кадр; `readTexture` даёт ту же картинку,
  что Nimedia (попиксельно, с допуском на драйвер); `--release` и debug собираются;
  `memoryStats` совпадает по счётчикам с Nim-версией; leak-check чистый.

### M5. OpenGL 4.3+ — 8–12 д

* `ffi/gl.conv` + `c/nimedia_ffi_gl.c`: `wglGetProcAddress` с фильтром «мусорных»
  адресов (1, 2, 3, −1), `GetModuleHandleA("opengl32.dll")` + `GetProcAddress` для
  ядра 1.1, `ChoosePixelFormat`/`SetPixelFormat`/`SwapBuffers`, 69 функций,
  `glDebugMessageCallback`.
* `backends/opengl.conv`: контекст WGL, FBO 0, VAO/VBO/IBO, UBO (`glBindBufferRange`,
  выравнивание 256), `std140`, GLSL-шейдеры, `glClipControl` (глубина −1..1),
  `glDrawElementsBaseVertex`/`*Instanced`, `glPatchParameteri` (тесселяция),
  `readPixels`, scissor.
* **Готово:** те же примеры на OpenGL (кроме `readTexture` — в Nimedia это ошибка,
  сохраняем поведение); сравнение кадра с D3D11-бэкендом.

### M6. Vulkan 1.0 — 15–22 д

* `ffi/vulkan.conv` + `c/nimedia_ffi_vk.c`: `vulkan-1.dll` (обязательно через
  `LoadLibrary`: отсутствие DLL — это `error.Invalid`, а не сбой загрузки),
  `vkGetInstanceProcAddr`, 84 указателя, структуры (`VkPhysicalDeviceProperties`
  требует `array`, см. P0-2), `VK_LAYER_KHRONOS_validation` при `debugLayer`.
* `backends/vulkan.conv`: instance/device/queue, swapchain (2 прохода: clear/load),
  depth image (`storeOp = STORE`), command buffers, fences/semaphores, descriptor
  sets (uniform buffer + sampler), pipeline (включая tessellation control/eval),
  `vkCmdResolveImage`, `vkCmdCopyImageToBuffer` для `readTexture`, staging для
  `createTexture` с данными (обязательный copy-командой + wait).
* SPIR-V: `.spv` собирается заранее (`glslangValidator`), как в Nimedia
  (`nimble shaders` → в порте `build.ps1`/`build.sh`).
* **Готово:** те же примеры на Vulkan; валидационный слой молчит; кадр совпадает
  с D3D11.

### M7. Динамическая библиотека: ABI, хост, упаковка — 4–6 д

* `c/bridge.c`: `nimedia_init`/`nimedia_shutdown`, `nimedia_create_device`,
  `nimedia_begin_frame`, `nimedia_submit`, `nimedia_read_texture(out, cap)`,
  `nimedia_last_error` — тонкий слой, ничего не знающий о языке; всё через
  `cvn_recover_call`, чтобы panic не роняла хост.
* Правила границы (из `docs/THREADS.md` §6): один CRT и тулчейн у хоста и DLL;
  `cvn_rt_init` один раз; выгрузка только после `join` всех потоков; память,
  выделенная библиотекой, освобождается библиотекой.
* Политика владения на границе: **буферы выделяет вызывающий** (`out`-параметры +
  размер), библиотека копирует. Это убирает вопрос «чей malloc».
* C-заголовок `include/nimedia.h` (рукописный, стабильный ABI) + Nim-обёртка для
  тестов (`nimmedia_cvn.nim` с `{.importc, dynlib.}`) — на ней же пишутся
  паритетные тесты.
* **Готово:** C-хост и Nim-хост создают устройство, рисуют кадр, читают текстуру,
  закрывают; повторный init/shutdown безопасен; два потока хоста зовут DLL
  одновременно (как `host.c` из примера).

### M8. Приёмка и паритет — 8–12 д

* Портировать примеры: `demo_common`/`pbr_common`/`tv_common` (общая логика) +
  `*_dx11` (HLSL/структуры) на .conv; `leakcheck`.
* Golden-frame: `readTexture` → хеш/RGBA в fixture; сравнение с Nim-версией и между
  бэкендами (попиксельно для D3D11; с допуском для GL/VK).
* Нагрузка: 10k draw call, 1000 кадров, `memoryStats` не растёт; `--leak-check=fail`.
* Многопоточная запись: N потоков × свои `CommandBuffer` → `submit` по очереди,
  счётчики `drawCalls`/`triangles` сходятся.
* Документ `README` порта: отличия API (нет исключений, хендлы, коды ошибок),
  ограничения (нет TLS, нет `readTexture` на GL), как собирать.

### M9. (опционально) Обратный слой

* Convulsions-обёртка «как Nimedia» (синтаксис, операторы) — если нужен исходный
  код примеров без изменений. Не рекомендуется на первом этапе.

### Сводка этапов

| Этап | Оценка | Зависит от | Ключевой риск |
|---|---|---|---|
| M0 каркас | 3–4 д | — | — |
| M1 язык P0 | 12–19 д | — | правки компилятора задевают существующие тесты |
| M2 типы/математика | 4–6 д | M1 (float32, array) | `sizeof` структур API |
| M3 контракт+команды+API | 6–8 д | M2 | ownership униформы |
| M4 D3D11 | 12–18 д | M3, P0-3/P0-5 | COM-слоты, `FLIP_DISCARD`, cbuffer |
| M5 OpenGL | 8–12 д | M4 (паритет) | «мусорные» адреса WGL, GL 4.3 |
| M6 Vulkan | 15–22 д | M4 | swapchain/descriptors/SPIR-V |
| M7 DLL | 4–6 д | M4 | CRT/ABI, выгрузка, паника |
| M8 приёмка | 8–12 д | M4–M7 | паритет кадра |
| **Итого** | **72–107 д** | | |

**Вертикальный срез (рекомендуемый первый релиз):** M0–M4 + часть M7/M8 ≈
**5–7 недель** и даёт работающую `nimedia.dll` с одним бэкендом (D3D11) и C-хостом.

---

## 7. Динамическая библиотека: конкретика

### 7.1. Что уже проверено в этом окружении

* `cvn build plugin.conv --lib --extra-c=bridge.c -o build/plugin.dll --release`
  собирает threads-DLL; `host.exe` вызывает её из двух потоков → `plugin-dll-ok`
  (пример в репозитории, запущен).
* Отдельный опыт: `--lib` без моста, экспорт `proc doubleIt*(n: int): !int`;
  C-хост находит символ `cvn_m_lib_doubleIt` через `GetProcAddress` и получает
  `tag=0 ok=42`. Вывод: **сгенерированные имена экспортируются**, но их схема
  (`cvn_m_<путь-модуля>_<proc>`) зависит от каталога сборки — для стабильного ABI
  нужен мост с фиксированными именами (как в примере).
* `--lib` разрешён только в `{.threads: threads.}` (`E-LIB-THREADS`), `main` не нужен,
  `--extra-c` компилируется в ту же линковку, POSIX — `-fPIC -fvisibility=hidden`.

### 7.2. ABI на границе

| Что | Как в Convulsions | Что делать в порте |
|---|---|---|
| Результат `!T` | `cvn_result_<T>` (`tag` + union) | не отдавать наружу: мост конвертирует в `int`-код + out-параметр |
| Ошибка | `cvn_error` 24 байта (`code`, `payload`, `ctx`) | `int`-код (`CVN_ERR_*`), текст — в лог |
| Строка | `cvn_string` 40 байт (ptr/len/cap/alloc) | отдавать `const char*` + `len`; владение — у вызывающего |
| Инициализация | `cvn_rt_init()` | в `nimedia_init`, ровно один раз до первого вызова |
| Паника | `longjmp`/`cvn_recover_call` | каждый экспорт моста — через `cvn_recover_call` |
| Потоки | `start`/`join`, `Mutex` | хост может звать из своих потоков; выгрузка — после `join` |
| CRT | один тулчейн | mingw-w64; не смешивать msvcrt/ucrt |

### 7.3. Состав поставки

```text
bin/nimedia.dll            # --lib, threads, один бэкенд
include/nimedia.h          # рукописный стабильный C ABI
lib/                       # (опционально) import-библиотека для MSVC
examples/host_c/           # C-хост: init → device → frame → read → shutdown
examples/host_nim/         # Nim-обёртка для паритетных тестов
```

---

## 8. Тесты и приёмка

1. **Язык (M1):** пробы A — как e2e в `Langs/Convulsions/tests/`; плюс `nimble test`.
2. **Структуры (M2):** `sizeof`/`offsetof` наших `object` против `static_assert` в
   C-шиме для каждого используемого `D3D11_*`/`Vk*`/GL-типа — это ловит P0-1/P0-2
   на первом же прогоне.
3. **Валидация (M3):** те же неправильные входы → те же коды/сообщения, что Nimedia.
4. **Кадр (M4–M6):** golden-frame: `readTexture` (D3D11), `glReadPixels` (GL),
   `vkCmdCopyImageToBuffer` (VK) → RGBA → хеш; сверка с Nim-сборкой Nimedia.
5. **Ресурсы:** 1000 create/destroy; `memoryStats` стабилен; `--leak-check=fail`
   выходит 0 (или 3 при намеренной утечке — как задумано).
6. **Потоки:** N потоков пишут свои `CommandBuffer`, один `submit`-поток;
   счётчики сходятся; `host.exe` из примера — два потока хоста.
7. **DLL:** двойной init/shutdown; выгрузка после `join`; два хоста
   (C и Nim) на одном ABI.

---

## 9. Риски и открытые вопросы

| Риск | Влияние | Мера |
|---|---|---|
| P0-3 не будет сделано в срок | весь FFI уезжает в C (вариант B), +1,5–2 тыс. строк C | начать M1 с P0-3/P0-1; держать C-шим как страховку (он нужен и так для `static_assert` структур) |
| `float32`/`array` сделают, но layout не совпадёт | мусор в кадре без ошибки | `static_assert(sizeof/offsetof)` в C-шиме для каждой структуры — обязательный шаг CI |
| `d3dcompiler_47.dll` нет импорт-библиотеки в mingw | HLSL не скомпилируется | грузить через `LoadLibrary`+`GetProcAddress` (P1-1/P0-3) |
| Отсутствие `vulkan-1.dll` | падение вместо `error.Invalid` | только динамическая загрузка, ошибка → `error.Invalid` |
| Компилятор `-Werror` + несовпадение типов | сборка рвётся на пустом месте | P0-6 (прототипы) + `-Wno-incompatible-pointer-types` уже включён |
| `Seq`-копии в `Command` (shallow) | double free | `Command` без владеющих полей; униформы — в арене CB |
| Нет TLS | D3D11-контекст нельзя кэшировать по потоку | один `context` на устройство (как в Nimedia), доступ под `Mutex` |
| Нет исключений | теряется текст ошибки | коды + лог; в тестах сверять коды, не текст |
| Паритет кадра | драйверы дают разный результат | допуск на 1 LSB для GL/VK; попиксельно только D3D11 |
| Объём работ | 72–107 д | вертикальный срез (D3D11) как первый релиз |

Открытые вопросы (нужно решение до M3):

1. Делаем ли P0-3 (иначе API порта навсегда «толще» на C-шим)?
2. Оставляем ли API 1:1 (с `set`, операторами, `tuple`) или адаптируем к языку?
3. Нужен ли Vulkan в первом релизе (он даёт +15–22 д и почти весь риск)?
4. Мост: рукописный `bridge.c` (стабильный ABI) или экспорт `cvn_m_*` (проще, но
   имена зависят от каталога сборки)?
5. Где живёт порт: отдельный репозиторий или каталог `Graphics/NimediaCvn/`?

---

## Приложение A. Протокол экспериментов (воспроизводимо)

Все пробы — программы `.conv` (по 5–25 строк), собирались
`bin/cvn build <файл> -o <exe>` (+ `--lib`, `--define`, `--extra-c`, `--cflags`).
После проверки артефакты удалены. Таблица — сводка; «вердикт» относится к возможности
порта, а не к моей ошибке в пробе (ошибочные пробы перепроверены).

| # | Проверка | Результат |
|---|---|---|
| 1 | `float32` как тип поля | **да** (P0-1; `types_float32.conv`) |
| 2 | `array[N, T]` | **да** (P0-2; `array_basic.conv`, `array_enum.conv`) |
| 3 | `set[Enum]`, литерал `{s1}` | **нет**: `E-PARSE` |
| 4 | `tuple[a, b: int]` | **нет**: `E-PARSE` |
| 5 | `addr x` и `cast[T](x)` | **да** (P0-4/P0-5; `addr_basic.conv`, `cast_basic.conv`) |
| 6 | Индексация `xs[0]`, `p[0]`, `s[0]` | **нет**: `E-UNSUPPORTED: индексация p[i]` |
| 7 | `{.dynlib.}` | **нет**: `E-PRAGMA-UNSUPPORTED` |
| 8 | `{.stdcall.}` + `header` | **нет**: `E-PRAGMA-UNSUPPORTED` |
| 9 | `varargs[int]` | **нет**: `E-UNDEF` |
| 10 | `openArray[int]` | **нет**: `E-UNDEF` |
| 11 | Перегрузка операторов (обратная кавычка) | **нет**: `E-LEX-CHAR: неизвестный символ` |
| 12 | `result` | **нет**: `E-UNDEF: неизвестное имя: result` |
| 13 | `ref object of RootObj` | **нет**: `E-PARSE: ожидался object` |
| 14 | `$1`, `$1.5`, `$enum` | **нет**: `E-LEX-CHAR: $` |
| 15 | `div`, `mod`, `0 .. 3` | **нет**: `E-PARSE` (только `/` `%`, без диапазонов) |
| 16 | `{.importc.}`-структура: `create`/`offsetof` | `create`/`offsetof` — **нет**; `sizeof` — **да** |
| 17 | `let x = try atomicIntNew(...)` на уровне модуля | **нет**: `E-PARSE: ожидалось объявление` |
| 18 | `proc(...): int32` как значение/поле | **да** (P0-3: `proc_values.conv`, `ffi_procptr.conv`) |
| 19 | `s[0]`, `s[^1]` для string | **нет** (обход: `s.bytes().at(i)`) |
| 20 | `O(a: 1, b: 2)`, `O()` | **да** |
| 21 | `const Supported = [1,2,4,8,16]` (массив) | **да** (P0-2: `array_basic.conv`) |
| 22 | `proc f(ctx: pointer): !void` как значение | **да** (top-level, `start`/`join` работают) |
| 23 | `p[]`, `p.x`, `p.x = v` | **да** |
| 24 | `a.create(СвойObject)`, `a.free` | **да** |
| 25 | `ptrCast[T](pointer)`, `ptrOffset`, `ptrAt`/`ptrSet` | **да**, но `ptrCast` требует `pointer`, а `ptr T → pointer` только в аргументах вызова |
| 26 | `Table[pointer, Obj]`, `put`/`get` | **да** (API: `put`, не `set`) |
| 27 | `Seq[Object].set/get/add` | **да**; но `xs.get(0).a` → **E-INTERNAL** (нужна промежуточная `let`) |
| 28 | `for x in Seq`, `for b in Slice[byte]` | **да** |
| 29 | `!T`, `try`, `catch: error.Invalid => ...` | **да** |
| 30 | `when defined(d3d11)` + `--define=d3d11` | **да** |
| 31 | `{.link: "m".}` + `sqrt` без `header` | **нет** — C-ошибка (implicit declaration, см. 32); `header: "<math.h>"` + `link` — **да** |
| 32 | `importc` без `header` (свой struct) | **нет**: `-Werror` на implicit declaration |
| 33 | Свой struct + свой заголовок + `--extra-c` (C-шим) | **да**, сквозной прогон `exit=0` |
| 34 | DLL `--lib` + C-хост `GetProcAddress` | **да** (`tag=0 ok=42`) |
| 35 | `examples/threads_dll` (threads + `--extra-c` + 2 потока хоста) | **да** (`plugin-dll-ok`) |
| 36 | `cvn build --lib` без `{.threads.}` | **нет** (`E-LIB-THREADS`) |
| 37 | `{.header: ...}` на уровне модуля | **да** (до импортов) |
| 38 | `proc f(): void = return` | **нет** (`E-MISSING-RETURN`) — писать `discard 0`/пусто |
| 39 | Имя переменной `addr` | **нет** — `addr` зарезервирован |
| 40 | Несколько параметров через запятую `a, b: int` | **нет** — по одному на параметр |

Проверенные факты о сборке: `cvn 0.30.0`; `gcc 11.1.0` (mingw-w64 x64);
флаги компилятора C: `-std=c11 -Wall -Wextra -Werror -Wno-discarded-qualifiers
-Wno-incompatible-pointer-types` (`src/cvnc/driver.nim:342`).

---

## Приложение B. Карта файлов порта

| Nimedia (Nim) | Порт (.conv) | C-шим (вариант B) |
|---|---|---|
| `src/nimmedia.nim` | `src/nimedia.conv` (вход, реэкспорт) | — |
| `src/gfx/types.nim` | `src/nimedia/types.conv` | — |
| `src/gfx/math.nim` | `src/nimedia/math.conv` | — |
| `src/gfx/backend.nim` | `src/nimedia/backend.conv` | — |
| `src/gfx/api.nim` | `src/nimedia/api.conv` | — |
| `src/gfx/commands.nim` | `src/nimedia/commands.conv` | — |
| `src/gfx/backends/backend_select.nim` | `src/nimedia/backends/select.conv` | — |
| `src/directx/d3d_core.nim` | `src/nimedia/ffi/d3d11.conv` | `c/nimedia_ffi_d3d11.c` |
| `src/gfx/backends/d3d11/backend.nim` | `src/nimedia/backends/d3d11.conv` | — |
| `src/opengl/opengl_core.nim` | `src/nimedia/ffi/gl.conv` | `c/nimedia_ffi_gl.c` |
| `src/gfx/backends/opengl/backend.nim` | `src/nimedia/backends/opengl.conv` | — |
| `src/vulkan/vulkan_core.nim` | `src/nimedia/ffi/vulkan.conv` | `c/nimedia_ffi_vk.c` |
| `src/gfx/backends/vulkan/backend.nim` | `src/nimedia/backends/vulkan.conv` | — |
| — (нового нет) | `src/nimedia/abi.conv` (экспорты) | `c/bridge.c` |
| `examples/*.nim` | `examples/*.conv` | — |
| `nim.cfg`, `config.nims`, `nimmedia.nimble` | `build.ps1`, `build.sh`, `cvn.nimble` | — |

Соглашения порта:

* `{.profile: system.}` — в каждом модуле; `{.threads: threads.}` — только во входном
  (модули без прагмы «общие», их можно импортировать и из fiber);
* ни один модуль порта не импортирует `core/fiber/*` (`E-THREADS-CONFLICT`);
* `ffi/*.conv` — единственное место с `importc`; `backends/*.conv` не знают про C;
* `a: Allocator` передаётся явно (как в stdlib Convulsions), никакого глобального
  аллокатора.

---

## Приложение C. Целевой синтаксис порта (после P0)

Фрагмент «как это будет выглядеть» — не компилировался, показывает стиль:

```conv
{.profile: system.}
{.threads: threads.}

import core/mem
import core/seq
import core/threads/sync
import nimedia/types
import nimedia/backend

type
  D3DBackend = object
    device: pointer          # ID3D11Device*
    context: pointer         # ID3D11DeviceContext*
    swapChain: pointer
    execLock: Mutex
    drawCalls: int32
    live: Table[pointer, LiveObj]

proc d3dCreateBufferImpl(b: ptr Backend; buffer: ptr Buffer;
                         data: pointer; size: int;
                         usage: BufferUsage): !pointer =
  let dev = ptrCast[D3DBackend](b.impl)
  var desc: D3D11_BUFFER_DESC = D3D11_BUFFER_DESC()
  desc.ByteWidth = uint32(size)
  desc.Usage = d3dUsage(usage)
  desc.BindFlags = d3dBindFlags(buffer.kind)
  var init: D3D11_SUBRESOURCE_DATA = D3D11_SUBRESOURCE_DATA()
  init.pSysMem = data
  init.SysMemPitch = 0
  var res: pointer = nullPointer()
  let hr = d3dDeviceCreateBuffer(dev.device, addr desc,
                                 addr init, addr res)   # P0-5: addr
  if hr < 0:
    return fail[pointer](3)
  return res
```

и vtable-контракт (P0-3):

```conv
type
  CreateBufferFn = proc (b: ptr Backend; buffer: ptr Buffer; data: pointer;
                         size: int; usage: BufferUsage): !pointer
  BackendVt = object
    api: ApiKind
    createBuffer: CreateBufferFn
    execute: proc (b: ptr Backend; cmd: ptr Command): !void
```

---

## Приложение D. Что менять в Convulsions: чек-лист для PR

- [x] `float32`: `sema.nim` (builtins + литералы), `cgen.nim` (`cType`), `LANGUAGE.md` §3, тест.
- [x] `array[N,T]`: `parser.nim`, `ast.nim`, `types.nim`, `sema.nim`, `lower.nim`, `cgen.nim`,
      литералы/индексация/`for`/`sizeof`/`offsetof`, `LANGUAGE.md` §3, тесты.
- [x] Function values произвольной сигнатуры: `sema.nim` (ограничение `!void`),
      `lower.nim`/`cgen.nim` (косвенный вызов, `isNull`, сравнение), тест.
- [x] `cast[T]`: `token.nim` (ключевое слово есть), новый AST-узел (`ast.nim`),
      `parser.nim`, `sema.nim:296`, `lower.nim`, `cgen` (`_Static_assert` + `memcpy`), тест.
- [x] `addr`/`unsafeAddr` + `ptr↔pointer` в init/return/assign: `ast.nim`/`parser.nim`
      (`nkAddr`), `sema.nim`, `lower.nim`, `LANGUAGE.md` §4.2, тест `addr_basic.conv`.
- [ ] Прототипы `importc` без `header`: `cgen.nim` (эмиссия в `cvn_types.h`/`cvn_ffi.h`),
      `driver.nim` (диагностика `E-FFI-NO-PROTO`), тест.
- [ ] `f().field`: `sema.nim` (lvalue/rvalue), тест (сейчас `E-INTERNAL`).
- [ ] `{.stdcall.}`/`{.dynlib.}`: `parser.nim`, `sema.nim` (allowed pragmas), `cgen`/`driver`, тест.
- [ ] `create`/`offsetof` для `{.importc.}`-типов: `sema.nim`, тест.
- [ ] `--lib`: `{.exportc: "name".}` + фиксированные имена экспорта (независимые от
      каталога сборки), `docs/THREADS.md` §6, тест с C-хостом.
- [ ] `docs/LANGUAGE.md` §13 — снять пункты, которые закрыли; `docs/FFI.md` — описать
      структуры/`addr`/вызов по указателю/`dynlib`.

---

*Документ описывает состояние на момент проверки, а не намерения. Все строки
«нет»/«да» подтверждены сборкой проб из приложения A; всё, что помечено «P0»,
без правок языка в порте не воспроизводится.*
