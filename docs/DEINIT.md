# Унифицированный deinit

Для владеющих значений используется один метод:

```conv
var user = User(name: try concat(a, "Ann", ""), tags: tags)
user.deinit()
```

## Что делает `.deinit()`

- `string` — освобождает backing и обнуляет строку;
- `Buffer` — освобождает backing;
- `Seq[T]` — рекурсивно деинициализирует элементы, освобождает backing,
  обнуляет seq;
- `Option[T]` — при `has` деинициализирует `value`, обнуляет option;
- `object` — рекурсивно обходит поля и обнуляет объект;
- `Allocator` — `arena/fixed/stack/debug` освобождают состояние, `c/page`
  — no-op;
- тип с `{.destructor.}` — вызывает зарегистрированный destructor.

Пример:

```conv
type
  User* = object
    name*: string
    tags*: seq[string]
    nick*: Option[string]

var u = User(...)
u.deinit()
```

Порядок: `nick`, `tags` (элементы, затем backing), `name`, затем объект
обнуляется.

## Пользовательский destructor

```conv
proc deinitCustom*(c: var Custom): void {.destructor.} =
  c.sock.close()
  ...
  c = HttpConn()
```

- первый параметр — `var T`, где `T` — object;
- destructor не может быть generic;
- у типа может быть только один destructor;
- `.deinit()` вызывает его вместо авто-обхода полей;
- destructor должен обнулять/помечать объект, чтобы повторный `.deinit()`
  был безопасен.

Так помечены `HttpConn`, `Router`, `Buffer`, `Channel`, `Db`, `Statement`,
`Allocator`.

## Совместимость

Отдельных публичных функций освобождения больше нет. Единственный
публичный способ — `.deinit()`.

## Ограничения

- `Slice[T]` — невладеющий, `.deinit()` запрещён;
- `ptr T` — невладеющий, `.deinit()` запрещён; используйте `destroy`;
- opaque/importc-объекты без destructor-а нельзя `.deinit()`;
- авто-обход считает поля `string`/`Seq`/`Buffer`/`Option`/вложенные object
  владеющими. Borrowed string/Seq требуют ручного управления или
  пользовательского destructor-а;
- язык не проверяет ownership статически.

## Генерация

Cgen генерирует `cvn_deinit_<type>` для не-opaque объектов без
пользовательского destructor-а и вызывает их из `hiPathDeinit`.
