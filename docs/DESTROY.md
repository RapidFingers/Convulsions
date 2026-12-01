# Унифицированный destroy

Для владеющих значений используется один метод:

```conv
var user = User(name: try concat(a, "Ann", ""), tags: tags)
user.destroy()
```

## Что делает `.destroy()`

- `string` — освобождает backing и обнуляет строку;
- `Buffer` — освобождает backing;
- `Seq[T]` — разрушает элементы, освобождает backing,
  обнуляет seq; для `Seq[ptr T]` (T — object) элементы тоже разрушаются;
- `Option[T]` — при `has` разрушает `value`, обнуляет option;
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
u.destroy()
```

Порядок: `nick`, `tags` (элементы, затем backing), `name`, затем объект
обнуляется.

## Пользовательский destructor

```conv
proc destroyCustom*(c: var Custom): void {.destructor.} =
  c.sock.close()
  ...
  c = HttpConn()
```

- первый параметр — `var T`, где `T` — object;
- destructor не может быть generic;
- у типа может быть только один destructor;
- `.destroy()` вызывает его вместо авто-обхода полей;
- destructor должен обнулять/помечать объект, чтобы повторный `.destroy()`
  был безопасен.

Так помечены `HttpConn`, `Router`, `Buffer`, `Channel`, `Db`, `Statement`,
`Allocator`.

## Выделения: `a.free(p)`

`destroy` — деструктор значения. Освобождение сырого выделения, созданного
`a.create(T)`, выполняет `a.free(p)`:

```conv
let p = try a.create(Node)
defer: a.free(p)
defer: p[].destroy()      # LIFO: сначала деструктор полей, затем free
```

`a.free(p)` — shallow: он не вызывает деструктор `p[]`. Для `Seq[ptr T]`
деструктор seq делает и то и другое автоматически.

## Совместимость

Отдельного метода `deinit` больше нет. Публичная модель:

- владеющее значение — `.destroy()`;
- выделение `ptr T` — `a.free(p)`;
- `Seq[ptr T]` владеет pointee-элементами; `Slice[ptr T]` — невладеющая view.

## Ограничения

- `Slice[T]` — невладеющий, `.destroy()` запрещён;
- `ptr T` — невладеющий, `.destroy()` запрещён; используйте `a.free(p)`, а
  для полей — `p[].destroy()`;
- opaque/importc-объекты без destructor-а нельзя `.destroy()`;
- авто-обход считает поля `string`/`Seq`/`Buffer`/`Option`/вложенные object
  владеющими. Borrowed string/Seq требуют ручного управления или
  пользовательского destructor-а;
- `Seq[ptr T]` владеет элементами только при `T` — не-opaque object; для
  остальных `ptr` освобождается только backing;
- язык не проверяет ownership статически.

## Генерация

Cgen генерирует `cvn_destroy_<type>` для не-opaque объектов без
пользовательского destructor-а и вызывает их из `hiPathDestroy`.
