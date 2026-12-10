/* Регулярные выражения: компиляция в Thompson NFA и Pike VM.
 *
 * Программа — массив инструкций; поиск идёт двумя списками потоков с
 * дедупликацией по pc: время O(текст × программа), память O(программа × группы).
 * Бэктрекинга нет, поэтому патологические шаблоны не дают экспоненциального
 * времени. Вся память выделяется один раз при компиляции; поиск не аллоцирует.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_regex.h"
#include "cvnrt_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CVN_RE_MAX_NODES 512
#define CVN_RE_MAX_CLASSES 64
#define CVN_RE_MAX_EMIT_DEPTH 256
#define CVN_RE_MAX_INPUT ((int64_t)INT32_MAX)

/* --------------------------------------------------------------- инструкции */

enum {
  RE_CHAR = 1, /* x = байт, y = next */
  RE_ANY,      /* y = next (любой байт кроме '\n') */
  RE_CLASS,    /* x = индекс класса, y = next */
  RE_BOL,      /* x = next: позиция 0 */
  RE_EOL,      /* x = next: конец текста */
  RE_WORDB,    /* x = next: граница слова */
  RE_NWORDB,   /* x = next: не граница */
  RE_SAVE,     /* x = слот, y = next */
  RE_SPLIT,    /* x, y — ветки, x приоритетнее */
  RE_JMP,      /* x = target */
  RE_MATCH
};

#define CVN_RE_CLASS_BYTES 32

typedef struct {
  uint8_t op;
  uint8_t _pad;
  int16_t x;
  int16_t y;
  int16_t _pad2;
} re_inst;

/* ------------------------------------------------------------------- AST --- */

enum {
  NA_EMPTY = 1,
  NA_CHAR,
  NA_ANY,
  NA_CLASS,
  NA_BOL,
  NA_EOL,
  NA_WORDB,
  NA_NWORDB,
  NA_SEQ,
  NA_ALT,
  NA_STAR,
  NA_PLUS,
  NA_QUEST,
  NA_REPEAT,
  NA_GROUP
};

typedef struct re_node {
  uint8_t kind;
  uint8_t greedy;
  uint8_t ch;
  uint8_t cls;
  int32_t min;
  int32_t max; /* -1 — без ограничения */
  int32_t group; /* номер группы захвата, 0 — без захвата */
  int32_t pos;   /* позиция в шаблоне (для ошибок) */
  struct re_node *a;
  struct re_node *b;
} re_node;

/* ---------------------------------------------------------------- состояние */

typedef struct {
  int32_t *pc;
  int32_t *slots;
  int32_t *stamp;
  int32_t n;
} re_list;

typedef struct {
  cvn_allocator alloc;
  int64_t total;
  int32_t ninst;
  int32_t ngroups;
  int32_t nslots;
  int32_t nclasses;
  int32_t entry;
  int64_t start;
  int64_t end;
  int matched;
  const uint8_t *text;
  int64_t len;
  re_inst *prog;
  uint8_t *classes;
  int32_t *caps;
  re_list list[2];
} re_state;

static cvn_result_ptr regex_error_ptr(int32_t code, uintptr_t payload) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = make_error(code, (int32_t)payload);
  return r;
}

/* ----------------------------------------------------------------- парсер --- */

typedef struct {
  const uint8_t *pat;
  int64_t len;
  int64_t pos;
  int32_t groups;
  int32_t depth;
  int64_t err; /* -1 — ошибок нет */
  re_node *pool;
  int32_t nnodes;
  uint8_t (*class_pool)[CVN_RE_CLASS_BYTES];
  int32_t nclasses;
} re_parser;

static re_node *node_new(re_parser *p, uint8_t kind) {
  re_node *n;
  if (p->nnodes >= CVN_RE_MAX_NODES) {
    if (p->err < 0)
      p->err = p->pos;
    return NULL;
  }
  n = &p->pool[p->nnodes++];
  memset(n, 0, sizeof *n);
  n->kind = kind;
  n->pos = (int32_t)p->pos;
  n->min = 1;
  n->max = 1;
  return n;
}

static int at_end(re_parser *p) { return p->pos >= p->len; }

static int peek(re_parser *p) {
  return at_end(p) ? -1 : (int)p->pat[p->pos];
}

static int match_ch(re_parser *p, int c) {
  if (peek(p) == c) {
    p->pos++;
    return 1;
  }
  return 0;
}

static void set_err(re_parser *p, int64_t at) {
  if (p->err < 0)
    p->err = at;
}

static int is_word_byte(int c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '_';
}

/* Добавляет диапазон в битовую карту класса. */
static void class_add_range(uint8_t *map, int lo, int hi) {
  int c;
  if (lo < 0)
    lo = 0;
  if (hi > 255)
    hi = 255;
  for (c = lo; c <= hi; c++)
    map[c >> 3] |= (uint8_t)(1u << (c & 7));
}

static void class_add_set(uint8_t *map, const uint8_t *src) {
  int i;
  for (i = 0; i < CVN_RE_CLASS_BYTES; i++)
    map[i] |= src[i];
}

static void class_negate(uint8_t *map) {
  int i;
  for (i = 0; i < CVN_RE_CLASS_BYTES; i++)
    map[i] = (uint8_t)~map[i];
}

static void build_digit_set(uint8_t *map) {
  memset(map, 0, CVN_RE_CLASS_BYTES);
  class_add_range(map, '0', '9');
}

static void build_word_set(uint8_t *map) {
  memset(map, 0, CVN_RE_CLASS_BYTES);
  class_add_range(map, '0', '9');
  class_add_range(map, 'A', 'Z');
  class_add_range(map, 'a', 'z');
  class_add_range(map, '_', '_');
}

static void build_space_set(uint8_t *map) {
  memset(map, 0, CVN_RE_CLASS_BYTES);
  class_add_range(map, '\t', '\r');
  class_add_range(map, ' ', ' ');
}

static int hex_val(int c) {
  if (c >= '0' && c <= '9')
    return c - '0';
  if (c >= 'a' && c <= 'f')
    return c - 'a' + 10;
  if (c >= 'A' && c <= 'F')
    return c - 'A' + 10;
  return -1;
}

/* Читает escape после '\'. Возвращает:
   0 — ошибка, 1 — одиночный байт (*out), 2 — множество (*set), 3 — \b / \B. */
static int parse_escape(re_parser *p, int *out, uint8_t *set, int *is_boundary,
                        int in_class) {
  int c;
  if (at_end(p)) {
    set_err(p, p->pos);
    return 0;
  }
  c = p->pat[p->pos++];
  *is_boundary = 0;
  switch (c) {
    case 'd':
      build_digit_set(set);
      return 2;
    case 'D':
      build_digit_set(set);
      class_negate(set);
      return 2;
    case 'w':
      build_word_set(set);
      return 2;
    case 'W':
      build_word_set(set);
      class_negate(set);
      return 2;
    case 's':
      build_space_set(set);
      return 2;
    case 'S':
      build_space_set(set);
      class_negate(set);
      return 2;
    case 'n':
      *out = '\n';
      return 1;
    case 't':
      *out = '\t';
      return 1;
    case 'r':
      *out = '\r';
      return 1;
    case 'f':
      *out = '\f';
      return 1;
    case 'v':
      *out = '\v';
      return 1;
    case '0':
      *out = 0;
      return 1;
    case 'b':
      if (in_class) {
        *out = 8; /* backspace */
        return 1;
      }
      *is_boundary = 1;
      return 3;
    case 'B':
      if (in_class) {
        set_err(p, p->pos - 1);
        return 0;
      }
      *is_boundary = -1;
      return 3;
    case 'x': {
      int h1 = at_end(p) ? -1 : hex_val(p->pat[p->pos]);
      int h2 = (p->pos + 1 >= p->len) ? -1 : hex_val(p->pat[p->pos + 1]);
      if (h1 < 0 || h2 < 0) {
        set_err(p, p->pos);
        return 0;
      }
      p->pos += 2;
      *out = h1 * 16 + h2;
      return 1;
    }
    default:
      break;
  }
  /* Экранированная пунктуация — литерал; иначе неизвестный escape. */
  if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
    set_err(p, p->pos - 1);
    return 0;
  }
  *out = c;
  return 1;
}

static re_node *parse_alt(re_parser *p);

/* Класс [...] — на входе '[' уже прочитан. */
static re_node *parse_class(re_parser *p, int64_t start) {
  uint8_t map[CVN_RE_CLASS_BYTES];
  int negate = 0;
  int first = 1;
  re_node *n;
  int idx;

  memset(map, 0, sizeof map);
  if (match_ch(p, '^'))
    negate = 1;
  for (;;) {
    int c;
    int lo = -1;
    if (at_end(p)) {
      set_err(p, start);
      return NULL;
    }
    c = peek(p);
    if (c == ']' && !first)
      break;
    first = 0;
    p->pos++;
    if (c == '\\') {
      int byte = 0;
      int boundary = 0;
      uint8_t set[CVN_RE_CLASS_BYTES];
      int kind = parse_escape(p, &byte, set, &boundary, 1);
      if (kind == 0)
        return NULL;
      if (kind == 2) {
        class_add_set(map, set);
        continue;
      }
      lo = byte;
    } else {
      lo = c;
    }
    /* диапазон: lo-'-'-hi, если '-' не последний */
    if (peek(p) == '-' && p->pos + 1 < p->len && p->pat[p->pos + 1] != ']') {
      int hi;
      p->pos++;
      c = (int)p->pat[p->pos++];
      if (c == '\\') {
        int byte = 0;
        int boundary = 0;
        uint8_t set[CVN_RE_CLASS_BYTES];
        int kind = parse_escape(p, &byte, set, &boundary, 1);
        if (kind == 0)
          return NULL;
        if (kind != 1) {
          set_err(p, p->pos - 1);
          return NULL;
        }
        hi = byte;
      } else {
        hi = c;
      }
      if (hi < lo) {
        set_err(p, p->pos - 1);
        return NULL;
      }
      class_add_range(map, lo, hi);
    } else {
      class_add_range(map, lo, lo);
    }
  }
  p->pos++; /* ']' */
  if (negate)
    class_negate(map);
  if (p->nclasses >= CVN_RE_MAX_CLASSES) {
    set_err(p, p->pos);
    return NULL;
  }
  idx = p->nclasses++;
  memcpy(p->class_pool[idx], map, CVN_RE_CLASS_BYTES);
  n = node_new(p, NA_CLASS);
  if (n != NULL)
    n->cls = (uint8_t)idx;
  return n;
}

/* Атом: литерал, '.', класс, группа, якорь. */
static re_node *parse_atom(re_parser *p) {
  int c;
  re_node *n;

  if (at_end(p) || peek(p) == '|' || peek(p) == ')')
    return node_new(p, NA_EMPTY);
  c = (int)p->pat[p->pos];
  switch (c) {
    case '(': {
      uint8_t group = 0;
      int64_t at = p->pos;
      p->pos++;
      if (peek(p) == '?' && p->pos + 1 < p->len) {
        if (p->pat[p->pos + 1] == ':') {
          p->pos += 2;
        } else {
          set_err(p, at);
          return NULL;
        }
      } else {
        if (p->groups >= CVN_RE_MAX_GROUPS) {
          set_err(p, at);
          return NULL;
        }
        p->groups++;
        group = (uint8_t)p->groups;
      }
      if (++p->depth > CVN_RE_MAX_DEPTH) {
        set_err(p, at);
        return NULL;
      }
      n = parse_alt(p);
      p->depth--;
      if (n == NULL)
        return NULL;
      if (!match_ch(p, ')')) {
        set_err(p, at);
        return NULL;
      }
      {
        re_node *g = node_new(p, NA_GROUP);
        if (g == NULL)
          return NULL;
        g->group = group;
        g->a = n;
        return g;
      }
    }
    case '[': {
      int64_t at = p->pos;
      p->pos++;
      if (++p->depth > CVN_RE_MAX_DEPTH) {
        set_err(p, at);
        return NULL;
      }
      n = parse_class(p, at);
      p->depth--;
      return n;
    }
    case '.':
      p->pos++;
      return node_new(p, NA_ANY);
    case '^':
      p->pos++;
      return node_new(p, NA_BOL);
    case '$':
      p->pos++;
      return node_new(p, NA_EOL);
    case '\\': {
      int byte = 0;
      int boundary = 0;
      uint8_t set[CVN_RE_CLASS_BYTES];
      int kind;
      int64_t at = p->pos;
      p->pos++;
      kind = parse_escape(p, &byte, set, &boundary, 0);
      if (kind == 0)
        return NULL;
      if (kind == 2) {
        int idx;
        if (p->nclasses >= CVN_RE_MAX_CLASSES) {
          set_err(p, at);
          return NULL;
        }
        idx = p->nclasses++;
        memcpy(p->class_pool[idx], set, CVN_RE_CLASS_BYTES);
        n = node_new(p, NA_CLASS);
        if (n != NULL)
          n->cls = (uint8_t)idx;
        return n;
      }
      if (kind == 3)
        return node_new(p, boundary > 0 ? NA_WORDB : NA_NWORDB);
      n = node_new(p, NA_CHAR);
      if (n != NULL)
        n->ch = (uint8_t)byte;
      return n;
    }
    case '*':
    case '+':
    case '?':
      set_err(p, p->pos); /* квантификатор без операнда */
      return NULL;
    case '{':
      /* '{' без цифр — литерал */
      if (p->pos + 1 < p->len && p->pat[p->pos + 1] >= '0' &&
          p->pat[p->pos + 1] <= '9') {
        set_err(p, p->pos);
        return NULL;
      }
      p->pos++;
      n = node_new(p, NA_CHAR);
      if (n != NULL)
        n->ch = (uint8_t)'{';
      return n;
    default:
      p->pos++;
      n = node_new(p, NA_CHAR);
      if (n != NULL)
        n->ch = (uint8_t)c;
      return n;
  }
}

static int parse_uint(re_parser *p, int32_t *out) {
  int32_t v = 0;
  int digits = 0;
  while (!at_end(p) && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
    if (v > CVN_RE_MAX_REPEAT)
      v = CVN_RE_MAX_REPEAT + 1;
    else
      v = v * 10 + (int32_t)(p->pat[p->pos] - '0');
    p->pos++;
    digits++;
  }
  *out = v;
  return digits > 0;
}

static re_node *parse_quant(re_parser *p) {
  re_node *atom = parse_atom(p);
  int c;
  int greedy = 1;
  re_node *q;

  if (atom == NULL)
    return NULL;
  c = peek(p);
  if (c != '*' && c != '+' && c != '?' && c != '{')
    return atom;
  if (c == '{') {
    int64_t at = p->pos;
    int32_t lo = 0;
    int32_t hi = -1;
    p->pos++;
    if (!parse_uint(p, &lo) || lo > CVN_RE_MAX_REPEAT) {
      set_err(p, at);
      return NULL;
    }
    if (match_ch(p, ',')) {
      if (!match_ch(p, '}')) {
        if (!parse_uint(p, &hi) || hi > CVN_RE_MAX_REPEAT) {
          set_err(p, at);
          return NULL;
        }
        if (hi < lo) {
          set_err(p, at);
          return NULL;
        }
        if (!match_ch(p, '}')) {
          set_err(p, at);
          return NULL;
        }
      }
    } else if (!match_ch(p, '}')) {
      set_err(p, at);
      return NULL;
    }
    if (match_ch(p, '?'))
      greedy = 0;
    q = node_new(p, NA_REPEAT);
    if (q == NULL)
      return NULL;
    q->min = lo;
    q->max = hi;
    q->greedy = (uint8_t)greedy;
    q->a = atom;
    return q;
  }
  p->pos++;
  if (match_ch(p, '?'))
    greedy = 0;
  q = node_new(p, c == '*' ? NA_STAR : (c == '+' ? NA_PLUS : NA_QUEST));
  if (q == NULL)
    return NULL;
  q->greedy = (uint8_t)greedy;
  q->a = atom;
  /* второй квантификатор подряд — ошибка */
  c = peek(p);
  if (c == '*' || c == '+' || c == '?' || c == '{')
    set_err(p, p->pos);
  return q;
}

static re_node *parse_seq(re_parser *p) {
  re_node *items = NULL;
  for (;;) {
    re_node *item;
    int c = peek(p);
    if (c < 0 || c == '|' || c == ')')
      break;
    item = parse_quant(p);
    if (item == NULL)
      return NULL;
    if (items == NULL) {
      items = item;
    } else {
      re_node *seq = node_new(p, NA_SEQ);
      if (seq == NULL)
        return NULL;
      seq->a = items;
      seq->b = item;
      items = seq;
    }
  }
  if (items == NULL)
    items = node_new(p, NA_EMPTY);
  return items;
}

static re_node *parse_alt(re_parser *p) {
  re_node *left = parse_seq(p);
  if (left == NULL)
    return NULL;
  while (match_ch(p, '|')) {
    re_node *right = parse_seq(p);
    re_node *alt;
    if (right == NULL)
      return NULL;
    alt = node_new(p, NA_ALT);
    if (alt == NULL)
      return NULL;
    alt->a = left;
    alt->b = right;
    left = alt;
  }
  return left;
}

/* ------------------------------------------------------------ кодогенерация */

typedef struct {
  re_inst *prog;
  int32_t n;
  int32_t depth;
  int64_t err;
} re_emit;

static int32_t new_inst(re_emit *e, int64_t pos) {
  if (e->n >= CVN_RE_MAX_PROGRAM) {
    if (e->err < 0)
      e->err = pos;
    return -1;
  }
  {
    int32_t idx = e->n++;
    memset(&e->prog[idx], 0, sizeof e->prog[idx]);
    return idx;
  }
}

static int32_t emit_node(re_emit *e, re_node *n, int32_t next);

static int32_t emit_seq(re_emit *e, re_node *n, int32_t next) {
  int32_t b = emit_node(e, n->b, next);
  if (b < 0)
    return -1;
  return emit_node(e, n->a, b);
}

static int32_t emit_repeat(re_emit *e, re_node *n, int32_t next) {
  int32_t cur = next;
  int32_t i;
  int32_t min = n->min;
  int32_t max = n->max;

  if (max < 0) {
    /* min копий, затем a* */
    re_node star;
    memset(&star, 0, sizeof star);
    star.kind = NA_STAR;
    star.greedy = n->greedy;
    star.a = n->a;
    star.pos = n->pos;
    cur = emit_node(e, &star, cur);
    if (cur < 0)
      return -1;
  } else {
    for (i = min; i < max; i++) {
      re_node quest;
      memset(&quest, 0, sizeof quest);
      quest.kind = NA_QUEST;
      quest.greedy = n->greedy;
      quest.a = n->a;
      quest.pos = n->pos;
      cur = emit_node(e, &quest, cur);
      if (cur < 0)
        return -1;
    }
  }
  for (i = 0; i < min; i++) {
    cur = emit_node(e, n->a, cur);
    if (cur < 0)
      return -1;
  }
  return cur;
}

static int32_t emit_node(re_emit *e, re_node *n, int32_t next) {
  int32_t idx;
  int32_t a;
  int32_t b;

  if (n == NULL)
    return next;
  if (++e->depth > CVN_RE_MAX_EMIT_DEPTH) {
    if (e->err < 0)
      e->err = n->pos;
    e->depth--;
    return -1;
  }
  switch (n->kind) {
    case NA_EMPTY:
      idx = next;
      break;
    case NA_CHAR:
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = RE_CHAR;
        e->prog[idx].x = (int16_t)n->ch;
        e->prog[idx].y = (int16_t)next;
      }
      break;
    case NA_ANY:
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = RE_ANY;
        e->prog[idx].y = (int16_t)next;
      }
      break;
    case NA_CLASS:
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = RE_CLASS;
        e->prog[idx].x = (int16_t)n->cls;
        e->prog[idx].y = (int16_t)next;
      }
      break;
    case NA_BOL:
    case NA_EOL:
    case NA_WORDB:
    case NA_NWORDB:
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = (uint8_t)(n->kind == NA_BOL
                                        ? RE_BOL
                                        : (n->kind == NA_EOL
                                               ? RE_EOL
                                               : (n->kind == NA_WORDB ? RE_WORDB
                                                                      : RE_NWORDB)));
        e->prog[idx].x = (int16_t)next;
      }
      break;
    case NA_SEQ:
      idx = emit_seq(e, n, next);
      break;
    case NA_ALT:
      b = emit_node(e, n->b, next);
      if (b < 0) {
        idx = -1;
        break;
      }
      a = emit_node(e, n->a, next);
      if (a < 0) {
        idx = -1;
        break;
      }
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = RE_SPLIT;
        e->prog[idx].x = (int16_t)a;
        e->prog[idx].y = (int16_t)b;
      }
      break;
    case NA_QUEST:
      b = emit_node(e, n->a, next);
      if (b < 0) {
        idx = -1;
        break;
      }
      idx = new_inst(e, n->pos);
      if (idx >= 0) {
        e->prog[idx].op = RE_SPLIT;
        e->prog[idx].x = (int16_t)(n->greedy ? b : next);
        e->prog[idx].y = (int16_t)(n->greedy ? next : b);
      }
      break;
    case NA_STAR:
      idx = new_inst(e, n->pos);
      if (idx < 0)
        break;
      a = emit_node(e, n->a, idx);
      if (a < 0) {
        idx = -1;
        break;
      }
      e->prog[idx].op = RE_SPLIT;
      e->prog[idx].x = (int16_t)(n->greedy ? a : next);
      e->prog[idx].y = (int16_t)(n->greedy ? next : a);
      break;
    case NA_PLUS:
      idx = new_inst(e, n->pos); /* цикл: тело, затем SPLIT назад */
      if (idx < 0)
        break;
      a = emit_node(e, n->a, idx);
      if (a < 0) {
        idx = -1;
        break;
      }
      e->prog[idx].op = RE_SPLIT;
      e->prog[idx].x = (int16_t)(n->greedy ? a : next);
      e->prog[idx].y = (int16_t)(n->greedy ? next : a);
      idx = a;
      break;
    case NA_REPEAT:
      idx = emit_repeat(e, n, next);
      break;
    case NA_GROUP: {
      int32_t save_end;
      int32_t save_start;
      idx = -1;
      if (n->group == 0) {
        idx = emit_node(e, n->a, next);
        break;
      }
      save_end = new_inst(e, n->pos);
      if (save_end < 0)
        break;
      e->prog[save_end].op = RE_SAVE;
      e->prog[save_end].x = (int16_t)(2 * n->group + 1);
      e->prog[save_end].y = (int16_t)next;
      a = emit_node(e, n->a, save_end);
      if (a < 0)
        break;
      save_start = new_inst(e, n->pos);
      if (save_start < 0)
        break;
      e->prog[save_start].op = RE_SAVE;
      e->prog[save_start].x = (int16_t)(2 * n->group);
      e->prog[save_start].y = (int16_t)a;
      idx = save_start;
      break;
    }
    default:
      idx = -1;
      break;
  }
  e->depth--;
  return idx;
}

/* ----------------------------------------------------------- поиск (Pike VM) */

static void add_thread(re_state *s, re_list *l, int32_t pc,
                       const int32_t *slots, int64_t pos, int32_t stamp,
                       int depth) {
  const re_inst *in;

  if (pc < 0 || pc >= s->ninst || depth > s->ninst)
    return;
  if (l->stamp[pc] == stamp)
    return;
  l->stamp[pc] = stamp;
  in = &s->prog[pc];
  switch (in->op) {
    case RE_JMP:
      add_thread(s, l, in->x, slots, pos, stamp, depth + 1);
      return;
    case RE_SPLIT:
      add_thread(s, l, in->x, slots, pos, stamp, depth + 1);
      add_thread(s, l, in->y, slots, pos, stamp, depth + 1);
      return;
    case RE_SAVE: {
      int32_t tmp[2 * (CVN_RE_MAX_GROUPS + 1)];
      memcpy(tmp, slots, (size_t)s->nslots * sizeof(int32_t));
      tmp[in->x] = (int32_t)pos;
      add_thread(s, l, in->y, tmp, pos, stamp, depth + 1);
      return;
    }
    case RE_BOL:
      if (pos == 0)
        add_thread(s, l, in->x, slots, pos, stamp, depth + 1);
      return;
    case RE_EOL:
      if (pos == s->len)
        add_thread(s, l, in->x, slots, pos, stamp, depth + 1);
      return;
    case RE_WORDB:
    case RE_NWORDB: {
      int before = pos > 0 && is_word_byte(s->text[pos - 1]);
      int here = pos < s->len && is_word_byte(s->text[pos]);
      int boundary = (before != here);
      if ((in->op == RE_WORDB) == boundary)
        add_thread(s, l, in->x, slots, pos, stamp, depth + 1);
      return;
    }
    default:
      break;
  }
  if (l->n >= s->ninst)
    return;
  l->pc[l->n] = pc;
  memcpy(l->slots + (int64_t)l->n * s->nslots, slots,
         (size_t)s->nslots * sizeof(int32_t));
  l->n++;
}

static int class_test(const re_state *s, int32_t idx, int byte) {
  const uint8_t *map;
  if (idx < 0 || idx >= s->nclasses)
    return 0;
  map = s->classes + (int64_t)idx * CVN_RE_CLASS_BYTES;
  return (map[(byte >> 3) & 31] >> (byte & 7)) & 1;
}

static int re_search(re_state *s, int64_t from) {
  int32_t init_slots[2 * (CVN_RE_MAX_GROUPS + 1)];
  int32_t gen = 1;
  int32_t cur = 0;
  int32_t nxt = 1;
  int matched = 0;
  int64_t pos;

  s->matched = 0;
  s->start = -1;
  s->end = -1;
  if (s->text == NULL || s->len < 0 || s->len > CVN_RE_MAX_INPUT)
    return 0;
  if (from < 0 || from > s->len)
    return 0;
  memset(init_slots, 0xff, sizeof init_slots);
  s->list[0].n = 0;
  s->list[1].n = 0;
  /* Метки посещённости действительны только внутри одного поиска. */
  memset(s->list[0].stamp, -1, (size_t)s->ninst * sizeof(int32_t));
  memset(s->list[1].stamp, -1, (size_t)s->ninst * sizeof(int32_t));
  for (pos = from; pos <= s->len; pos++) {
    re_list *cl = &s->list[cur];
    re_list *nl = &s->list[nxt];
    int32_t j;
    int32_t next_gen = gen + 1;
    nl->n = 0;
    /* Новая попытка с этой позиции: левее — приоритетнее. */
    add_thread(s, cl, s->entry, init_slots, pos, gen, 0);
    for (j = 0; j < cl->n; j++) {
      int32_t pc = cl->pc[j];
      const re_inst *in = &s->prog[pc];
      if (in->op == RE_MATCH) {
        const int32_t *slots = cl->slots + (int64_t)j * s->nslots;
        memcpy(s->caps, slots, (size_t)s->nslots * sizeof(int32_t));
        s->matched = 1;
        matched = 1;
        s->start = slots[0];
        s->end = slots[1];
        break; /* остальные потоки — ниже приоритетом */
      }
      if (pos < s->len) {
        int ok = 0;
        int byte = s->text[pos];
        switch (in->op) {
          case RE_CHAR:
            ok = (byte == in->x);
            break;
          case RE_ANY:
            ok = (byte != '\n');
            break;
          case RE_CLASS:
            ok = class_test(s, in->x, byte);
            break;
          default:
            break;
        }
        if (ok)
          add_thread(s, nl, in->y, cl->slots + (int64_t)j * s->nslots,
                     pos + 1, next_gen, 0);
      }
    }
    cur = nxt;
    nxt = 1 - cur;
    gen = next_gen;
    /* Пустой список не завершает поиск: следующая позиция начинает новую
       попытку. Останавливаемся, только если уже есть совпадение и продолжать
       нечем (более поздние попытки заведомо левее не станут). */
    if (s->list[cur].n == 0 && matched)
      break;
  }
  return matched;
}

/* ------------------------------------------------------- сборка состояния --- */

static void *block_alloc(cvn_allocator a, int64_t size, int64_t *out_size) {
  cvn_result_ptr r = cvn_alloc_aligned(a, size, 8);
  if (r.tag != 0u)
    return NULL;
  if (out_size != NULL)
    *out_size = size;
  return r.u.ok;
}

cvn_result_ptr cvn_regex_compile(cvn_allocator a, cvn_string pattern) {
  re_parser p;
  re_emit e;
  re_node *root;
  int64_t temp_size;
  uint8_t *temp;
  int64_t node_bytes;
  int64_t prog_bytes;
  int64_t class_bytes;
  int64_t off;
  int64_t total;
  int64_t nslots;
  re_state *s;
  int32_t match_idx;
  int32_t save_end;
  int32_t body;
  int32_t save_start;
  cvn_result_ptr out;

  memset(&p, 0, sizeof p);
  memset(&e, 0, sizeof e);
  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return regex_error_ptr(CVN_ERR_NO_ALLOC, 0);
  if (pattern.ptr == NULL || pattern.len < 0 ||
      pattern.len > CVN_RE_MAX_PATTERN)
    return regex_error_ptr(CVN_ERR_INVALID, 0);
  p.pat = (const uint8_t *)pattern.ptr;
  p.len = pattern.len;
  p.pos = 0;
  p.err = -1;
  node_bytes = (int64_t)CVN_RE_MAX_NODES * (int64_t)sizeof(re_node);
  prog_bytes = (int64_t)CVN_RE_MAX_PROGRAM * (int64_t)sizeof(re_inst);
  class_bytes = (int64_t)CVN_RE_MAX_CLASSES * CVN_RE_CLASS_BYTES;
  temp_size = node_bytes + prog_bytes + class_bytes + 64;
  temp = (uint8_t *)block_alloc(a, temp_size, NULL);
  if (temp == NULL)
    return regex_error_ptr(CVN_ERR_OOM, 0);
  p.pool = (re_node *)temp;
  p.class_pool = (uint8_t (*)[CVN_RE_CLASS_BYTES])(temp + node_bytes);
  e.prog = (re_inst *)(temp + node_bytes + class_bytes);
  e.err = -1;

  root = parse_alt(&p);
  if (root == NULL || p.err >= 0) {
    int64_t at = p.err >= 0 ? p.err : p.pos;
    cvn_free_bytes(a, temp, temp_size);
    return regex_error_ptr(CVN_ERR_INVALID, (uintptr_t)(at + 1));
  }
  if (p.groups > CVN_RE_MAX_GROUPS) {
    cvn_free_bytes(a, temp, temp_size);
    return regex_error_ptr(CVN_ERR_INVALID, 1);
  }

  match_idx = new_inst(&e, p.len);
  if (match_idx >= 0)
    e.prog[match_idx].op = RE_MATCH;
  save_end = new_inst(&e, p.len);
  if (save_end >= 0) {
    e.prog[save_end].op = RE_SAVE;
    e.prog[save_end].x = 1;
    e.prog[save_end].y = (int16_t)match_idx;
  }
  body = emit_node(&e, root, save_end);
  if (e.err >= 0)
    body = -1;
  save_start = -1;
  if (body >= 0) {
    save_start = new_inst(&e, 0);
    if (save_start >= 0) {
      e.prog[save_start].op = RE_SAVE;
      e.prog[save_start].x = 0;
      e.prog[save_start].y = (int16_t)body;
    }
  }
  if (save_start < 0) {
    int64_t at = e.err >= 0 ? e.err : p.pos;
    cvn_free_bytes(a, temp, temp_size);
    return regex_error_ptr(CVN_ERR_INVALID, (uintptr_t)(at + 1));
  }

  nslots = 2 * ((int64_t)p.groups + 1);
  off = 0;
  off += (int64_t)sizeof(re_state);
  off = (off + 7) & ~(int64_t)7;
  {
    int64_t prog_off = off;
    int64_t class_off = prog_off + (int64_t)e.n * (int64_t)sizeof(re_inst);
    int64_t caps_off = class_off + (int64_t)p.nclasses * CVN_RE_CLASS_BYTES;
    int64_t lists_off = caps_off + nslots * (int64_t)sizeof(int32_t);
    total = lists_off +
            2 * ((int64_t)e.n * (int64_t)sizeof(int32_t) +
                 (int64_t)e.n * nslots * (int64_t)sizeof(int32_t) +
                 (int64_t)e.n * (int64_t)sizeof(int32_t)) + 8;
    {
      uint8_t *base = (uint8_t *)block_alloc(a, total, NULL);
      if (base == NULL) {
        cvn_free_bytes(a, temp, temp_size);
        return regex_error_ptr(CVN_ERR_OOM, 0);
      }
      s = (re_state *)base;
      memset(s, 0, sizeof *s);
      s->alloc = a;
      s->total = total;
      s->ninst = e.n;
      s->ngroups = p.groups;
      s->nslots = (int32_t)nslots;
      s->nclasses = p.nclasses;
      s->entry = save_start;
      s->start = -1;
      s->end = -1;
      s->prog = (re_inst *)(base + prog_off);
      s->classes = base + class_off;
      s->caps = (int32_t *)(base + caps_off);
      memcpy(s->prog, e.prog, (size_t)e.n * sizeof(re_inst));
      memcpy(s->classes, p.class_pool, (size_t)p.nclasses * CVN_RE_CLASS_BYTES);
      memset(s->caps, 0xff, (size_t)nslots * sizeof(int32_t));
      {
        int64_t cur_off = lists_off;
        int k;
        for (k = 0; k < 2; k++) {
          s->list[k].pc = (int32_t *)(base + cur_off);
          cur_off += (int64_t)e.n * (int64_t)sizeof(int32_t);
          s->list[k].slots = (int32_t *)(base + cur_off);
          cur_off += (int64_t)e.n * nslots * (int64_t)sizeof(int32_t);
          s->list[k].stamp = (int32_t *)(base + cur_off);
          cur_off += (int64_t)e.n * (int64_t)sizeof(int32_t);
          memset(s->list[k].stamp, -1, (size_t)e.n * sizeof(int32_t));
          s->list[k].n = 0;
        }
      }
    }
  }
  cvn_free_bytes(a, temp, temp_size);
  memset(&out, 0, sizeof out);
  out.tag = 0u;
  out.u.ok = s;
  return out;
}

void cvn_regex_free(void *state) {
  re_state *s = (re_state *)state;
  cvn_allocator a;
  int64_t total;
  if (s == NULL)
    return;
  a = s->alloc;
  total = s->total;
  cvn_free_bytes(a, s, total);
}

/* --------------------------------------------------------------- матчинг --- */

bool cvn_regex_search(void *state, cvn_string text, int64_t from) {
  re_state *s = (re_state *)state;
  if (s == NULL)
    return false;
  if (from < 0 || from > text.len)
    return false;
  s->text = (const uint8_t *)text.ptr;
  s->len = text.len;
  if (text.ptr == NULL && text.len > 0)
    return false;
  return re_search(s, from) != 0;
}

bool cvn_regex_matches(void *state, cvn_string text) {
  re_state *s = (re_state *)state;
  if (s == NULL)
    return false;
  if (!cvn_regex_search(state, text, 0))
    return false;
  return s->start == 0 && s->end == text.len;
}

int64_t cvn_regex_start(void *state) {
  re_state *s = (re_state *)state;
  return (s == NULL || !s->matched) ? -1 : s->start;
}

int64_t cvn_regex_end(void *state) {
  re_state *s = (re_state *)state;
  return (s == NULL || !s->matched) ? -1 : s->end;
}

int64_t cvn_regex_group_count(void *state) {
  re_state *s = (re_state *)state;
  return s == NULL ? 0 : s->ngroups;
}

int64_t cvn_regex_group_start(void *state, int64_t i) {
  re_state *s = (re_state *)state;
  if (s == NULL || !s->matched || i < 0 || i > s->ngroups)
    return -1;
  return s->caps[2 * i];
}

int64_t cvn_regex_group_end(void *state, int64_t i) {
  re_state *s = (re_state *)state;
  if (s == NULL || !s->matched || i < 0 || i > s->ngroups)
    return -1;
  return s->caps[2 * i + 1];
}

/* Копия куска текста [from,to) в cvn_string. */
static cvn_result_string copy_range(cvn_allocator a, cvn_string text,
                                    int64_t from, int64_t to) {
  cvn_result_ptr r;
  cvn_string out;
  if (from < 0 || to < from || to > text.len ||
      (text.ptr == NULL && text.len > 0))
    return cvn_error_result(make_error(CVN_ERR_INVALID, 0));
  r = cvn_alloc_aligned(a, to - from + 1, 1);
  if (r.tag != 0u)
    return cvn_error_result(r.u.err);
  if (to > from)
    memcpy(r.u.ok, text.ptr + from, (size_t)(to - from));
  ((char *)r.u.ok)[to - from] = '\0';
  out.ptr = (char *)r.u.ok;
  out.len = to - from;
  out.cap = to - from + 1;
  out.alloc = a;
  {
    cvn_result_string res;
    memset(&res, 0, sizeof res);
    res.tag = 0u;
    res.u.ok = out;
    return res;
  }
}

cvn_result_string cvn_regex_text(cvn_allocator a, void *state,
                                 cvn_string text) {
  re_state *s = (re_state *)state;
  if (s == NULL || !s->matched)
    return cvn_error_result(make_error(CVN_ERR_INVALID, 0));
  return copy_range(a, text, s->start, s->end);
}

cvn_result_string cvn_regex_group_text(cvn_allocator a, void *state,
                                       cvn_string text, int64_t i) {
  re_state *s = (re_state *)state;
  int64_t from;
  int64_t to;
  if (s == NULL || !s->matched || i < 0 || i > s->ngroups)
    return cvn_error_result(make_error(CVN_ERR_INVALID, 0));
  from = s->caps[2 * i];
  to = s->caps[2 * i + 1];
  if (from < 0 || to < from) {
    cvn_result_string empty = {0};
    empty.tag = 0u;
    empty.u.ok = cvn_str_empty;
    return empty;
  }
  return copy_range(a, text, from, to);
}

int64_t cvn_regex_error_at(cvn_allocator a, cvn_string pattern) {
  cvn_result_ptr r;
  if (pattern.ptr == NULL || pattern.len < 0 ||
      pattern.len > CVN_RE_MAX_PATTERN)
    return -2;
  r = cvn_regex_compile(a, pattern);
  if (r.tag == 0u) {
    cvn_regex_free(r.u.ok);
    return -1;
  }
  if (r.u.err.code != CVN_ERR_INVALID)
    return -2;
  return (int64_t)(r.u.err.detail == 0 ? 0 : (int64_t)r.u.err.detail - 1);
}
