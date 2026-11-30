# JSON: derive, encode, decode

`core/json` — typed JSON для `kernel`-профиля. Дерева JSON нет: значения
кодируются/декодируются по compile-time metadata.

## Использование

```conv
import core/json

type
  User* = object {.derive: json.}
    name*: string
    age*: int
    tags*: seq[string]

let text = try toJson(user, taskAllocator())
defer: text.deinit()

var copy = try fromJson[User](text, taskAllocator())
defer: deinitJson(copy)
```

- `toJson(x, a): !string` — владеющая строка.
- `fromJson[T](s, a): !T` — T обязателен.
- `deinitJson(x)` — освобождает вложенные string/seq/object.
- `{.derive: json.}` — встроенный derive-провайдер (не произвольные макросы).

## Поддерживаемые типы

- `int`, `bool`, `string`;
- `Option[T]` → `null`/значение;
- `Seq[T]` → массив;
- вложенный `object` с `{.derive: json.}`.

Не поддерживаются: float, `ptr`, `Allocator`, `Slice`, `Buffer`, `Channel`,
`Task`, proc, generic-derived объекты.

## Формат

- Компактный UTF-8 JSON.
- Поля объекта — в порядке объявления.
- `string`: экранируются `"`, `\`, control chars; UTF-8 проходит как есть.
- Decode: `\uXXXX`, surrogate pairs; `\u0000` отклоняется (NUL-инвариант).
- Целые без дробей/экспонент; overflow → `error.Invalid`.
- Unknown fields пропускаются.
- Missing fields → zero (`Option` none, `Seq` empty, string empty).
- Duplicate fields — последнее значение.
- Trailing nonspace → `error.Invalid`.
- Ошибка декодирования очищает частично выделенные поля.

## Метаданные

Cgen генерирует `cvn_json_type` descriptors:

- kind, elem, fields, offsets, size/align;
- object fields через `offsetof`;
- Option — `value_offset`;
- Seq — element size/align.

`runtime/cvnrt_json.c` реализует encode/decode/free. Runtime files: 7.

## Ограничения

- Только non-generic derived objects.
- Нет custom names/skip/default/rename.
- Нет JSON tree/streaming/pretty.
- Нет map/enum/union/float.
- Unknown fields игнорируются, а не диагностируются.
- `deinitJson` обязателен для декодированных string/seq.

## Ошибки

- `error.Invalid` — синтаксис/тип/overflow/trailing;
- `error.OutOfMemory` — аллокатор;
- compile: `E-DERIVE-JSON`, `E-JSON-TYPE`, `E-JSON-DERIVE-REQUIRED`.
